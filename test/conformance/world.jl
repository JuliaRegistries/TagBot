# A fake GitHub (or GitLab) backed by real Git repositories on disk. TagBot runs against it
# as a black box, so any implementation can be tested.

const HOST = "github.test"
const WEB = "https://$HOST"
# Less than the 100 of GitHub, to test several pages with few items.
const MAX_PAGE = 20
const UUID = "abcdef01-1111-4222-8333-444455556666"

const Dic = Dict{String,Any}

"A bare repository with a work tree to make commits in."
struct Repo
    name::String
    branch::String
    private::Bool
    bare::String
    work::String
    pulls::Vector{Dic}
    issues::Vector{Dic}
    releases::Vector{Dic}
    labels::Vector{String}
end

function Repo(root::String, name::String, branch::String, private::Bool)
    bare, work = joinpath(root, "remotes", "$name.git"), joinpath(root, "work", name)
    r = Repo(name, branch, private, bare, work, [], [], [], [])
    mkpath(work)
    git(r, "init", "-q", "--bare", "-b", branch, bare)
    git(r, "init", "-q", "-b", branch)
    git(r, "remote", "add", "origin", bare)
    return r
end

function git_command(r::Repo, directory::String, args, date::String,
                     email::String="author@example.com")
    env = [
        "PATH" => ENV["PATH"],
        "HOME" => r.work,
        "GIT_CONFIG_NOSYSTEM" => "1",
        "GIT_AUTHOR_NAME" => "Author",
        "GIT_AUTHOR_EMAIL" => "author@example.com",
        "GIT_COMMITTER_NAME" => "Author",
        "GIT_COMMITTER_EMAIL" => email,
        "GIT_AUTHOR_DATE" => date,
        "GIT_COMMITTER_DATE" => date,
    ]
    return setenv(`git -C $directory $args`, env)
end

git(r::Repo, args::String...; date::String="2024-01-01T00:00:00Z",
    email::String="author@example.com") =
    String(strip(read(git_command(r, r.work, args, date, email), String)))

"Run a Git command in the bare repository, or return `nothing` if it fails."
function show_raw(r::Repo, args::String...)
    out = IOBuffer()
    cmd = git_command(r, r.bare, args, "")
    ok = success(pipeline(cmd; stdout=out, stderr=devnull))
    return ok ? String(take!(out)) : nothing
end

function show(r::Repo, args::String...)
    out = show_raw(r, args...)
    return out === nothing ? nothing : String(strip(out))
end

"Write files, then commit and push everything."
function commit(r::Repo, date::String, message::String="Change", files::Pair...)
    for (path, content) in files
        write_file(r, path, content)
    end
    return commit_all(r, date, message)
end

function write_file(r::Repo, path::String, content::String)
    dest = joinpath(r.work, path)
    mkpath(dirname(dest))
    write(dest, content)
end

function commit_all(r::Repo, date::String, message::String)
    git(r, "add", "--all")
    git(r, "commit", "-q", "--allow-empty", "-m", message; date)
    push(r)
    return git(r, "rev-parse", "HEAD")
end

push(r::Repo) = git(r, "push", "-q", "origin", "HEAD", "--tags")
tree(r::Repo, rev::String="HEAD"; subdir::String="") = git(r, "rev-parse", "$rev:$subdir")

mutable struct Failing
    const method::String
    const path::Regex
    const status::Int
    const body::Any
    times::Int
end

"All server-side state of one scenario."
struct World
    root::String
    gitlab::Bool
    api::String
    server::Sockets.TCPServer
    repos::Vector{Pair{String,Repo}}
    users::Dict{String,String}
    writes::Vector{Dic}
    reads::Vector{String}
    reports::Vector{Dic}
    # Which token was used for which repository.
    tokens::Dict{String,Vector{String}}
    failures::Vector{Failing}
    # Names and UUIDs of the registered packages, by path.
    packages::Vector{Pair{String,NTuple{2,String}}}
    # Workflow runs by repository and ID, and events for the web service.
    runs::Dict{String,Dic}
    events::Vector{Any}
end

cert(w::World) = joinpath(w.root, "cert.pem")
key(w::World) = joinpath(w.root, "key.pem")

function World(root::String; gitlab::Bool=false)
    port, server = listenany(ip"127.0.0.1", 20000 + rand(0:20000))
    w = World(root, gitlab, "http://127.0.0.1:$(Int(port))", server, [], Dict(), [], [], [],
              Dict(), [], [], Dict(), [])
    run(pipeline(`openssl req -x509 -newkey rsa:2048 -nodes -days 2
        -subj /CN=julia-tagbot.com -addext subjectAltName=DNS:julia-tagbot.com
        -keyout $(key(w)) -out $(cert(w))`; stdout=devnull, stderr=devnull))
    errormonitor(@async while isopen(server)
        connection = try
            accept(server)
        catch
            break
        end
        @async try
            serve(w, connection)
        catch e
            e isa Union{EOFError,Base.IOError} ||
                @error "The fake server failed" exception = (e, catch_backtrace())
        finally
            close(connection)
        end
    end)
    return w
end

function Base.close(w::World)
    close(w.server)
    agents = joinpath(w.root, "agents")
    isfile(agents) || return nothing
    for m in eachmatch(r"SSH_AGENT_PID=(\d+)", read(agents, String))
        ccall(:kill, Cint, (Cint, Cint), parse(Cint, m[1]), Base.SIGTERM)
    end
end

function repo!(w::World, name::String; branch::String="main", private::Bool=false)
    r = Repo(w.root, name, branch, private)
    push!(w.repos, name => r)
    return r
end

function find_repo(w::World, name)
    i = findfirst(p -> p.first == name, w.repos)
    return i === nothing ? nothing : w.repos[i].second
end

fail!(w::World, method::String, path::Regex, status::Int, body, times::Int=typemax(Int)) =
    push!(w.failures, Failing(method, path, status, body, times))

"Write a package and its `version => tree` pairs to a registry."
function register(
    w::World, registry::Repo, versions::Vector; name::String="Foo", uuid::String=UUID,
    url::String="$WEB/Owner/Foo.jl.git", yanked::Vector{String}=String[],
)
    path = "$(name[1])/$name"
    i = findfirst(p -> p.first == path, w.packages)
    i === nothing ? push!(w.packages, path => (name, uuid)) :
        (w.packages[i] = path => (name, uuid))
    packages = join(["$u = { name = \"$n\", path = \"$p\" }" for (p, (n, u)) in w.packages], '\n')
    write_file(registry, "Registry.toml", "name = \"General\"\n\n[packages]\n$packages\n")
    write_file(registry, "$path/Package.toml",
               "name = \"$name\"\nuuid = \"$uuid\"\nrepo = \"$url\"\n")
    entry(v, t) = "[\"$v\"]\ngit-tree-sha1 = \"$t\"\n" * (v in yanked ? "yanked = true\n" : "")
    write_file(registry, "$path/Versions.toml", join([entry(v, t) for (v, t) in versions], '\n'))
    commit_all(registry, "2024-01-01T00:00:00Z", "Register")
end

"Add the pull request that registered a version of Foo."
function registry_pr(registry::Repo, version::String, commit::String;
                     notes::String="", branch::String="")
    digest = bytes2hex(sha256("$WEB/Owner/Foo.jl.git"))[1:10]
    body = "- Registering package: Foo\n- Version: v$version\n" *
           "- Commit: $commit\n- Reviewed by: @someone\n"
    isempty(branch) || (body *= "- Branch: $branch\n")
    isempty(notes) ||
        (body *= "<!-- BEGIN RELEASE NOTES -->$notes<!-- END RELEASE NOTES -->\n")
    push!(registry.pulls, Dic(
        "number" => length(registry.pulls) + 1,
        "title" => "New version: Foo v$version",
        "body" => body,
        "head" => "registrator-foo-$(UUID[1:8])-v$version-$digest",
        "base" => "main",
        "merged_at" => "2024-01-01T00:00:00Z",
        "closed_at" => "2024-01-01T00:00:00Z",
    ))
end

# GitHub's JSON representations

user_json(w::World, login) = Dic(
    "login" => login,
    "html_url" => "$WEB/$login",
    "url" => "$(w.api)/users/$login",
    "type" => login == "Copilot" || endswith(login, "[bot]") ? "Bot" : "User",
)

repo_json(w::World, r::Repo) = Dic(
    "name" => split(r.name, '/')[2],
    "full_name" => r.name,
    "private" => r.private,
    "default_branch" => r.branch,
    "html_url" => "$WEB/$(r.name)",
    "ssh_url" => "git@$HOST:$(r.name).git",
    "url" => "$(w.api)/repos/$(r.name)",
    "owner" => user_json(w, split(r.name, '/')[1]),
)

optional_user(w::World, login) = login === nothing ? nothing : user_json(w, login)

function issue_json(w::World, r::Repo, i::Dic; full::Bool=false)
    url = "$(w.api)/repos/$(r.name)"
    is_pull = haskey(i, "base")
    number = i["number"]
    out = Dic(
        "number" => number,
        "title" => i["title"],
        "body" => get(i, "body", nothing),
        "state" => get(i, "closed_at", nothing) === nothing ? "open" : "closed",
        "labels" => [Dic("name" => n) for n in get(i, "labels", [])],
        "user" => optional_user(w, get(i, "user", nothing)),
        "closed_at" => get(i, "closed_at", nothing),
        "html_url" => "$WEB/$(r.name)/$(is_pull ? "pull" : "issues")/$number",
        "url" => "$url/issues/$number",
    )
    is_pull && (out["pull_request"] =
        Dic("url" => "$url/pulls/$number", "merged_at" => get(i, "merged_at", nothing)))
    full && (out["closed_by"] = optional_user(w, get(i, "closer", nothing)))
    return out
end

function pull_json(w::World, r::Repo, i::Dic; full::Bool=false)
    out = issue_json(w, r, i)
    delete!(out, "pull_request")
    out["url"] = "$(w.api)/repos/$(r.name)/pulls/$(i["number"])"
    out["merged_at"] = get(i, "merged_at", nothing)
    out["base"] = Dic("ref" => i["base"])
    out["head"] = Dic("ref" => get(i, "head", "topic"))
    if full
        out["merged"] = out["merged_at"] !== nothing
        out["merged_by"] = optional_user(w, get(i, "merger", nothing))
        out["changed_files"] = length(get(i, "files", []))
    end
    return out
end

# Requests. Those that the fake server doesn't know get status 418, which fails the test.

const MISSING = (404, Dic("message" => "Not Found"))

function take_failure(w::World, method, path)
    i = findfirst(f -> f.method == method && occursin(f.path, path) && f.times > 0, w.failures)
    i === nothing && return nothing
    w.failures[i].times -= 1
    return w.failures[i].status, w.failures[i].body
end

function route(w::World, method, path, query, body)
    failure = take_failure(w, method, path)
    failure === nothing || return failure
    startswith(path, "/api/v4/") &&
        return route_gitlab(w, method, chopprefix(path, "/api/v4"), query, body)
    if path == "/rate_limit"
        core = Dic("limit" => 5000, "remaining" => 4999, "reset" => 1700000000, "used" => 1)
        return 200, Dic("resources" => Dic("core" => core, "search" => core), "rate" => core)
    end
    path == "/search/issues" && return search(w, query["q"])
    if (m = match(r"^/users/([^/]+)$", path)) !== nothing
        login = unquote(m[1])
        haskey(w.users, login) || return MISSING
        return 200, merge(user_json(w, login), Dic("name" => w.users[login]))
    end
    if (m = match(r"^/repos/([^/]+/[^/]+)/actions/runs/(\d+)$", path)) !== nothing
        return haskey(w.runs, path) ? (200, w.runs[path]) : MISSING
    end
    m = match(r"^/repos/([^/]+/[^/]+)(/.*)?$", path)
    r = m === nothing ? nothing : find_repo(w, m[1])
    r === nothing && return MISSING
    return route_repo(w, r, method, unquote(something(m[2], "")), query, body)
end

function search(w::World, q::String)
    m = match(r"^repo:(\S+) is:closed closed:(\S+)\.\.(\S+)$", q)
    m === nothing && error("unexpected search: $q")
    r = find_repo(w, m[1])
    closed(i) = (d = get(i, "closed_at", nothing);
                 d !== nothing && m[2] <= rstrip(d, 'Z') <= m[3])
    items = [issue_json(w, r, i)
             for i in sort([r.issues; r.pulls]; by=i -> i["number"]) if closed(i)]
    return 200, Dic("total_count" => length(items), "items" => items)
end

"Base64 with line breaks, as GitHub sends it."
encode_lines(data) = join([join(c) * "\n" for c in Iterators.partition(base64encode(data), 76)])

function route_repo(w::World, r::Repo, method, path, query, body)
    method == "GET" || return write_repo(w, r, method, path, body)
    path == "" && return 200, repo_json(w, r)
    if (m = match(r"^/contents/(.+)$", path)) !== nothing
        rev = get(query, "ref", r.branch)
        data = show_raw(r, "cat-file", "blob", "$rev:$(m[1])")
        sha = show(r, "rev-parse", "$rev:$(m[1])")
        (data === nothing || sha === nothing) && return MISSING
        # GitHub leaves out the content of files over 1 MB.
        big = m[1] == "Registry.toml"
        return 200, Dic(
            "path" => m[1],
            "type" => "file",
            "sha" => sha,
            "encoding" => big ? "none" : "base64",
            "content" => big ? "" : encode_lines(data),
            "url" => "$(w.api)/repos/$(r.name)/contents/$(m[1])",
        )
    end
    if (m = match(r"^/git/blobs/(\w+)$", path)) !== nothing
        data = show_raw(r, "cat-file", "blob", String(m[1]))
        data === nothing && return MISSING
        return 200, Dic("sha" => m[1], "encoding" => "base64", "content" => encode_lines(data))
    end
    if startswith(path, "/git/matching-refs/tags")
        format = "--format=%(refname) %(objecttype) %(objectname)"
        refs = something(show(r, "for-each-ref", format, "refs/tags"), "")
        rows = split.(split(refs, '\n'; keepempty=false))
        return 200, [Dic("ref" => a, "object" => Dic("type" => b, "sha" => c))
                     for (a, b, c) in rows]
    end
    if (m = match(r"^/git/refs?/(tags/.+)$", path)) !== nothing
        sha = show(r, "rev-parse", "--verify", "refs/$(m[1])")
        sha === nothing && return MISSING
        return 200, Dic("ref" => "refs/$(m[1])", "object" => Dic("type" => "commit", "sha" => sha))
    end
    if (m = match(r"^/git/tags/(\w+)$", path)) !== nothing
        sha = show(r, "rev-parse", "$(m[1])^{commit}")
        sha === nothing && return MISSING
        email, date, message = split(show(
            r, "for-each-ref", "--points-at=$sha", "--count=1",
            "--format=%(taggeremail:trim)%09%(taggerdate:iso-strict)%09%(contents)",
            "refs/tags",
        ), '\t'; limit=3)
        return 200, Dic("sha" => m[1], "message" => message,
                        "tagger" => Dic("email" => email, "date" => date),
                        "object" => Dic("type" => "commit", "sha" => sha))
    end
    if (m = match(r"^/commits/(\w+)$", path)) !== nothing
        log = show(r, "log", "-1", "--format=%H %T %aI", String(m[1]))
        log === nothing && return 422, Dic("message" => "No commit found for SHA: $(m[1])")
        sha, tree, date = split(log)
        commit = Dic("tree" => Dic("sha" => tree), "author" => Dic("name" => "A", "date" => date))
        return 200, Dic("sha" => sha, "commit" => commit)
    end
    if (m = match(r"^/branches/(.+)$", path)) !== nothing
        sha = show(r, "rev-parse", "--verify", "refs/heads/$(m[1])")
        sha === nothing && return 404, Dic("message" => "Branch not found")
        return 200, Dic("name" => m[1], "commit" => Dic("sha" => sha))
    end
    path == "/releases" && return 200, r.releases
    if (m = match(r"^/releases/tags/(.+)$", path)) !== nothing
        i = findfirst(x -> x["tag_name"] == m[1], r.releases)
        return i === nothing ? MISSING : (200, r.releases[i])
    end
    state = get(query, "state", "open")
    if path == "/pulls"
        pulls = [pull_json(w, r, p) for p in r.pulls]
        if haskey(query, "head")
            head = last(split(query["head"], ':'; limit=2))
            filter!(p -> p["head"]["ref"] == head, pulls)
        end
        haskey(query, "base") && filter!(p -> p["base"]["ref"] == query["base"], pulls)
        return 200, filter(p -> state in ("all", p["state"]), pulls)
    end
    if (m = match(r"^/pulls/(\d+)(/files)?$", path)) !== nothing
        i = findfirst(p -> p["number"] == parse(Int, m[1]), r.pulls)
        i === nothing && return MISSING
        pull = r.pulls[i]
        m[2] === nothing && return 200, pull_json(w, r, pull; full=true)
        return 200, [Dic("filename" => f) for f in get(pull, "files", [])]
    end
    if path == "/issues"
        items = [issue_json(w, r, i) for i in [r.issues; r.pulls]]
        filter!(i -> state in ("all", i["state"]), items)
        return 200, sort(items; by=i -> -i["number"])
    end
    if (m = match(r"^/issues/(\d+)(/comments)?$", path)) !== nothing
        items = [r.issues; r.pulls]
        i = findfirst(i -> i["number"] == parse(Int, m[1]), items)
        i === nothing && return MISSING
        m[2] === nothing && return 200, issue_json(w, r, items[i]; full=true)
        return 200, [Dic("body" => c) for c in get(items[i], "comments", [])]
    end
    if (m = match(r"^/labels/(.+)$", path)) !== nothing
        return m[1] in r.labels ? (200, Dic("name" => m[1])) : MISSING
    end
    error("unexpected request: GET $path")
end

function write_repo(w::World, r::Repo, method, path, body)
    url = "$(w.api)/repos/$(r.name)"
    html = "$WEB/$(r.name)"
    if method == "POST" && path == "/releases"
        if any(x -> x["tag_name"] == body["tag_name"], r.releases)
            errors = [Dic("resource" => "Release", "code" => "already_exists")]
            return 422, Dic("message" => "Validation Failed", "errors" => errors)
        end
        return 201, Dic("id" => 1, "tag_name" => body["tag_name"], "url" => "$url/r/1")
    end
    method == "POST" && path == "/dispatches" && return 204, nothing
    method == "POST" && path in ("/pulls", "/issues", "/labels") &&
        return 201, Dic("number" => 99, "html_url" => "$html$path/99", "url" => "$url$path/99")
    method == "POST" && occursin(r"^/issues/\d+/comments$", path) && return 201, Dic("id" => 1)
    if method == "PATCH" && (m = match(r"^/issues/(\d+)$", path)) !== nothing
        return 200, Dic("number" => parse(Int, m[1]), "html_url" => "$html/issues/$(m[1])")
    end
    error("unexpected request: $method $path")
end

function route_gitlab(w::World, method, path, query, body)
    missing = 404, Dic("message" => "404 Not found")
    m = match(r"^/projects/([^/]+)(/.*)?$", path)
    m === nothing && return missing
    id = unquote(m[1])
    r = find_repo(w, id)
    if r === nothing
        # Follow-up requests use the numeric project ID.
        all(isdigit, id) || return missing
        r = w.repos[parse(Int, id)].second
    end
    sub = unquote(something(m[2], ""))
    method == "GET" || return 201, Dic("tag_name" => get(body, "tag_name", nothing), "iid" => 1)
    sub == "" && return 200, Dic(
        "id" => findfirst(p -> p.second === r, w.repos),
        "default_branch" => r.branch,
        "path_with_namespace" => r.name,
        "namespace" => Dic("path" => split(r.name, '/')[1]),
        "visibility" => r.private ? "private" : "public",
        "web_url" => "https://gitlab.test/$(r.name)",
        "ssh_url_to_repo" => "git@gitlab.test:$(r.name).git",
    )
    f = match(r"^/repository/files/(.+)$", sub)
    f === nothing && error("unexpected GitLab request: GET $sub")
    data = show_raw(r, "cat-file", "blob", "$(query["ref"]):$(f[1])")
    data === nothing && return missing
    return 200, Dic("file_path" => f[1], "content" => base64encode(data), "encoding" => "base64")
end

"What AWS Lambda offers to a function, and the two AWS services that the web service uses."
function route_aws(w::World, method, path, headers)
    failure = take_failure(w, method, path)
    failure === nothing || return failure
    if path == "/2018-06-01/runtime/invocation/next"
        # Without another event, the program ends.
        isempty(w.events) && return 500, nothing
        return 200, popfirst!(w.events)
    end
    startswith(path, "/2018-06-01/runtime/invocation/") && return 202, nothing
    service = path == "/" ? "ssm" : "lambda"
    signature = Regex("^AWS4-HMAC-SHA256 Credential=key-id/\\d{8}/us-east-1/$service/" *
                      "aws4_request, *SignedHeaders=.*x-amz-security-token.*, *Signature=\\w{64}\$")
    occursin(signature, get(headers, "authorization", "")) || error("bad signature for $path")
    get(headers, "x-amz-security-token", "") == "session" || error("no session token")
    if service == "lambda"
        headers["x-amz-invocation-type"] == "Event" || error("not an event")
        return 202, nothing
    end
    headers["x-amz-target"] == "AmazonSSM.GetParameter" || error("unexpected SSM action")
    return 200, Dic("Parameter" => Dic("Value" => "reports-token"))
end

is_aws(method, path) =
    startswith(path, "/2018-06-01/") || startswith(path, "/2015-03-31/") ||
    (method == "POST" && path == "/")

# HTTP

unquote(s::AbstractString) = String(transcode(UInt8, replace(
    transcode(String, codeunits(s)), r"(?:%[0-9A-Fa-f]{2})+" =>
        x -> String(hex2bytes(replace(x, "%" => ""))))))

function parse_query(s::AbstractString)
    pairs = [split(p, '='; limit=2) for p in split(s, '&'; keepempty=false)]
    return Dict{String,String}(unquote(k) => unquote(replace(v, '+' => ' ')) for (k, v) in pairs)
end

"Read a request, or return `nothing` at the end of the connection."
function read_request(io::IO)
    line = readline(io)
    isempty(line) && return nothing
    method, target = split(line)
    headers = Dict{String,String}()
    while !isempty((line = readline(io);))
        k, v = split(line, ':'; limit=2)
        headers[lowercase(k)] = strip(v)
    end
    lowercase(get(headers, "expect", "")) == "100-continue" &&
        write(io, "HTTP/1.1 100 Continue\r\n\r\n")
    raw = String(read(io, parse(Int, get(headers, "content-length", "0"))))
    return (; method=String(method), target=String(target), headers,
            body=isempty(raw) ? nothing : JSON.parse(raw; dicttype=Dic))
end

function respond(io::IO, status::Int, headers::Vector, body::String)
    head = ["HTTP/1.1 $status Status"; ["$k: $v" for (k, v) in headers];
            "Content-Length: $(sizeof(body))"]
    write(io, join(head, "\r\n"), "\r\n\r\n", body)
end

"Stand in for the error reporting service, the only proxied host."
function serve_report(w::World, connection, target::String)
    if target != "julia-tagbot.com:443"
        push!(w.reports, Dic("unexpected host" => target))
        return respond(connection, 403, [], "")
    end
    write(connection, "HTTP/1.1 200 OK\r\n\r\n")
    ssl = MbedTLS.SSLContext()
    MbedTLS.setup!(ssl, MbedTLS.SSLConfig(cert(w), key(w)))
    MbedTLS.associate!(ssl, connection)
    MbedTLS.handshake!(ssl)
    request = read_request(ssl)
    push!(w.reports, Dic("request" => [request.method, request.target], "body" => request.body))
    respond(ssl, 200, ["Content-Type" => "application/json", "Connection" => "close"],
            "{\"status\": \"Submitted error report\"}")
    close(ssl)
end

function serve(w::World, connection)
    while (request = read_request(connection)) !== nothing
        request.method == "CONNECT" && return serve_report(w, connection, request.target)
        handle(w, connection, request)
    end
end

function handle(w::World, connection, request)
    (; method, target, headers, body) = request
    path, search = [split(target, '?'; limit=2); ""]
    query = parse_query(search)
    aws = is_aws(method, path)
    method == "GET" && !aws && push!(w.reads, target)
    m = match(r"^/repos/([^/]+/[^/?]+)", path)
    if m !== nothing
        auth = get(headers, "authorization", get(headers, "private-token", "none"))
        used = get!(w.tokens, m[1], String[])
        token = String(last(split(auth)))
        token in used || push!(used, token)
    end
    status, data = try
        aws ? route_aws(w, method, path, headers) : route(w, method, path, query, body)
    catch e
        418, Dic("message" => sprint(showerror, e))
    end
    if method != "GET" || status == 418
        push!(w.writes, Dic("method" => method, "path" => unquote(path), "body" => body,
                            "status" => status))
    end
    html = data isa String
    out = ["Content-Type" => html ? "text/html" : "application/json"]
    aws && push!(out, "Lambda-Runtime-Aws-Request-Id" => "request-$(length(w.events))")
    items = data isa Dic ? get(data, "items", nothing) : data
    if !aws && items isa Vector
        per = min(parse(Int, get(query, "per_page", "30")), MAX_PAGE)
        page = parse(Int, get(query, "page", "1"))
        chunk = items[((page - 1) * per + 1):min(page * per, end)]
        if page * per < length(items)
            base = replace(target, r"[?&]page=\d+" => "")
            link = string(w.api, base, '?' in base ? '&' : '?', "page=", page + 1)
            push!(out, "Link" => "<$link>; rel=\"next\"", "X-Next-Page" => string(page + 1))
        end
        data = data isa Dic ? merge(data, Dic("items" => chunk)) : chunk
    end
    respond(connection, status, out,
            data === nothing ? "" : html ? data : JSON.json(data))
end
