# Runs the image's `python` command, which stands for TagBot, against a `World`.

const ROOT = dirname(dirname(@__DIR__))
const TOKEN = "gh-token"
# Log lines that depend on the implementation or on the time: response headers, rate
# limits, and the parts between chained tracebacks.
const UNCOMPARED = r"^(HTTPHeaderDict|\{'|Response headers|GitHub API rate limit|urllib3\.|During handling of the above|The above exception)"

const DEFAULTS = Dict{String,String}(
    k => string(v["default"])
    for (k, v) in YAML.load_file(joinpath(ROOT, "action.yml"))["inputs"] if haskey(v, "default")
)

function environment(w::World)
    home, tmp = mkpath(joinpath(w.root, "home")), mkpath(joinpath(w.root, "tmp"))
    host = w.gitlab ? "gitlab.test" : "github.test"
    write(joinpath(home, ".gitconfig"), """
        [url "file://$(w.root)/remotes/"]
        \tinsteadOf = https://oauth2:$TOKEN@$host/
        [advice]
        \tdetachedHead = false
        """)
    return Dict(
        "PATH" => "$(joinpath(@__DIR__, "bin")):$(ENV["PATH"])",
        "HOME" => home,
        "TMPDIR" => tmp,
        "LANG" => "C.UTF-8",
        "GIT_CONFIG_NOSYSTEM" => "1",
        "GIT_COMMITTER_DATE" => "2024-06-01T00:00:00Z",
        "TAGBOT_TEST_ROOT" => w.root,
        "https_proxy" => w.api,
        "no_proxy" => "127.0.0.1",
        "REQUESTS_CA_BUNDLE" => cert(w),
        "SSL_CERT_FILE" => cert(w),
        "HOSTNAME" => "container",
    )
end

"Run the action with the given inputs on top of the action's defaults."
function run_action(w::World, inputs::Pair...; event=Dic(), env=Dict{String,String}())
    values = merge(DEFAULTS, Dict(
        "token" => TOKEN,
        "github" => w.gitlab ? "gitlab.test" : "github.test",
        "github_api" => w.api,
        "dispatch_delay" => "0",
        inputs...,
    ))
    event_path = joinpath(w.root, "event.json")
    write(event_path, JSON.json(event))
    full = merge(
        environment(w),
        Dict(
            "GITHUB_ACTIONS" => "true",
            "GITHUB_EVENT_NAME" => "issue_comment",
            "GITHUB_EVENT_PATH" => event_path,
            "GITHUB_REPOSITORY" => "Owner/Foo.jl",
            "GITHUB_RUN_ID" => "1234",
        ),
        Dict("INPUT_" * uppercase(k) => v for (k, v) in values),
        env,
    )
    return run_tagbot(w, `python -m tagbot.action`, full)
end

"Run the command line interface."
run_local(w::World, args; stdin::String="") = run_tagbot(
    w, `python -m tagbot.local --github github.test --github-api $(w.api) $args`,
    environment(w), stdin,
)

"Run a function of the web service for each of the events."
function run_web(w::World, handler::String, events...)
    append!(w.events, events)
    env = merge(environment(w), Dict(
        "_HANDLER" => handler,
        "AWS_LAMBDA_RUNTIME_API" => chopprefix(w.api, "http://"),
        "AWS_ENDPOINT_URL" => w.api,
        "AWS_ACCESS_KEY_ID" => "key-id",
        "AWS_SECRET_ACCESS_KEY" => "secret",
        "AWS_SESSION_TOKEN" => "session",
        "GITHUB_API_URL" => w.api,
        "REPORTS_FUNCTION" => "Reports",
        "TAGBOT_COMMIT" => "0123456789",
        "TAGBOT_REPO" => "JuliaRegistries/TagBot",
        "TAGBOT_ISSUES_REPO" => "Owner/Reports",
    ))
    return run_tagbot(w, `tagbot web`, env)
end

function run_tagbot(w::World, cmd::Cmd, env::Dict, stdin::String="")
    out, err = IOBuffer(), IOBuffer()
    process = run(pipeline(
        ignorestatus(setenv(`timeout 300 $cmd`, env; dir=w.root));
        stdin=IOBuffer(stdin), stdout=out, stderr=err,
    ))
    stdout = String(take!(out))
    result = Dic(
        "exit" => process.exitcode,
        "log" => visible_log(stdout),
        "repos" => Dic(name => refs(r) for (name, r) in w.repos),
        "writes" => w.writes,
        "reports" => map(comparable_report, w.reports),
        "tokens" => w.tokens,
        "reads" => length(w.reads),
    )
    ssh_log = joinpath(w.root, "ssh.log")
    isfile(ssh_log) && (result["ssh"] = sort(unique(readlines(ssh_log))))
    clean = JSON.parse(normalize(w, JSON.json(result)); dicttype=Dic)
    return clean, stdout * String(take!(err))
end

normalize(w::World, s::String) = replace(
    replace(s, w.api => "http://API", w.root => "ROOT"),
    r"tagbot_(repo|registry|key|hosts|gpg)_\w+" => s"tagbot_\1_X",
    r"\b[0-9A-F]{40}\b" => "FINGERPRINT",
    r" Decoding error: [^\"]*" => "",
    r"\d+\.\d\ds" => "N.NNs",
    r"TagBot \d+\.\d+\.\d+ " => "TagBot X.Y.Z ",
)

"Keep what users see: no debug messages, traces or request statistics."
function visible_log(out::String)
    lines = String[]
    in_trace = false
    for line in eachline(IOBuffer(out))
        if startswith(line, "Traceback ")
            in_trace = true
            isempty(lines) || last(lines) != "<trace>" ? push!(lines, "<trace>") : nothing
        elseif in_trace && (isempty(line) || startswith(line, "::") || startswith(line, "Response ("))
            in_trace = false
        end
        line = replace(line, r"%0ATraceback .*" => "<trace>")
        (in_trace || isempty(line)) && continue
        any(p -> startswith(line, p), ("::debug", "Performance:")) && continue
        occursin(UNCOMPARED, line) || push!(lines, line)
    end
    return lines
end

function comparable_report(report::Dic)
    haskey(report, "body") || return report
    # The trace differs between implementations, but must exist.
    body = merge(report["body"], Dic(
        k => !isempty(something(report["body"][k], "")) for k in ("stacktrace", "version")
    ))
    return merge(report, Dic("body" => body))
end

"Replace the time of a tag that the test made with the current time."
hide_recent(tagger) = replace(tagger, r"\d{10}" => t -> parse(Int, t) > time() - 86400 ? "NOW" : t)

"Describe the branches and tags of a remote repository."
function refs(r::Repo)
    out = Dic()
    for ref in split(something(show(r, "for-each-ref", "--format=%(refname)"), ""))
        commit = something(show(r, "rev-parse", "$ref^{commit}"), "")
        if show(r, "cat-file", "-t", String(ref)) != "tag"
            out[ref] = commit
            continue
        end
        header, message = split(show_raw(r, "cat-file", "tag", String(ref)), "\n\n"; limit=2)
        message, signature... = split(message, "-----BEGIN PGP SIGNATURE-----"; limit=2)
        tagger = match(r"^tagger (.*)$"m, header)
        out[ref] = Dic(
            "commit" => commit,
            "tagger" => tagger === nothing ? nothing : hide_recent(tagger[1]),
            "message" => message,
            "signed" => !isempty(signature) && !isempty(signature[1]),
        )
    end
    return out
end
