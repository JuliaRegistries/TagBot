"A version that could not be released."
struct Failure
    version::String
    sha::String
    message::String
end

const ISSUE_TITLE = "TagBot: Manual intervention needed for releases"
const README_URL = "https://github.com/JuliaRegistries/TagBot"
# Advice for issues. Text made of constants only has to be put together here, as the
# calls that do so can't be compiled with --trim.
const USE_OTHER_TOKEN =
    "Use a [Personal Access Token with `workflow` scope](https://docs.github.com/en/" *
    "authentication/keeping-your-account-and-data-secure/" *
    "managing-your-personal-access-tokens) or an [SSH deploy " *
    "key]($README_URL#ssh-deploy-key) instead of `GITHUB_TOKEN`"
const ADD_DEPLOY_KEY =
    "Add the TagBot public key to this repository's deploy keys — " *
    "see [SSH deploy key setup]($README_URL#ssh-deploy-key)"
const SEE_TROUBLESHOOTING =
    "See [TagBot troubleshooting]($README_URL#commits-that-modify-workflow-files) " *
    "for details"

function run_url(r::Repo)
    run = get(ENV, "GITHUB_RUN_ID", "")
    return html_url(r.remote) * "/actions" * (isempty(run) ? "" : "/runs/" * run)
end

"Open an issue that tells how to release versions by hand, or update the existing one."
function create_manual_issue(r::Repo, failures::Vector{Failure})
    host = r.remote.host
    existing = Ref(Obj())
    try
        each_item(host, api_path(r.remote, "/issues")) do issue
            occursin("TagBot: Manual intervention", text(issue, "title")) || return false
            existing[] = issue
            return true
        end
    catch e
        e isa HostError || rethrow()
        log_debug("Could not check for existing issues: $(describe(e))")
    end
    body = manual_issue_body(r, failures)
    number, url = int(existing[], "number"), text(existing[], "html_url")
    if number != 0
        try
            request(host, "PATCH", api_path(r.remote, "/issues/$number"),
                    obj("body" => body))
            log_info("Updated existing manual intervention issue: $url")
            r.issue_url = url
        catch e
            e isa HostError || rethrow()
            log_warning("Could not update manual intervention issue: $(describe(e))")
        end
        return nothing
    end
    try
        issue = request(host, "POST", api_path(r.remote, "/issues"),
                        obj("title" => ISSUE_TITLE, "body" => body, "labels" => Any["tagbot-manual"]))
        r.issue_url = text(parse_json(issue.body), "html_url")
        log_info("Created issue for manual intervention: $(r.issue_url)")
    catch e
        e isa HostError || rethrow()
        log_warning("""
            Could not create issue for manual intervention: $(describe(e))
            To fix permission issues, check your repository settings:
            1. Go to Settings > Actions > General > Workflow permissions
            2. Select 'Read and write permissions'
            Or see: $README_URL#troubleshooting""")
    end
    return nothing
end

function manual_command(r::Repo, f::Failure)
    tag = version_tag(r, f.version)
    command = "git tag -a $tag $(f.sha) -m '$tag' && git push origin $tag"
    r.config.release || return command
    tag_exists = try
        find_json(r.remote.host, api_path(r.remote, "/git/ref/tags/" * url_encode(tag))) !==
        nothing
    catch e
        e isa Union{HostError,NetworkError} || rethrow()
        false
    end
    tag_exists && return "gh release create $tag --generate-notes"
    return "$command && gh release create $tag --target $(f.sha) --generate-notes"
end

function manual_issue_body(r::Repo, failures::Vector{Failure})
    commands = join([manual_command(r, f) for f in failures], "\n")
    versions = join(
        ["- [ ] `$(version_tag(r, f.version))` at commit `$(first(f.sha, 8))`"
         for f in failures],
        "\n",
    )
    # GitHub writes "`workflows` permission".
    errors = replace(join([f.message for f in failures], " "), "`" => "")
    workflow = occursin("workflows permission", errors)
    causes, prevention = String[], String[]
    if workflow
        push!(causes, "The tagged commit modifies a workflow file " *
                      "(`.github/workflows/`), which `GITHUB_TOKEN` cannot push without " *
                      "the `workflows` permission")
        push!(prevention, USE_OTHER_TOKEN)
    end
    if occursin("Permission denied (publickey)", errors)
        push!(causes, "The SSH deploy key is not configured or not added to this " *
                      "repository's deploy keys (Settings → Deploy keys)")
        push!(prevention, ADD_DEPLOY_KEY)
    end
    if occursin("denied to github-actions", errors) ||
       (occursin("403", errors) && !workflow)
        push!(causes, "The `GITHUB_TOKEN` lacks `contents: write` permission to push tags")
        push!(prevention, "Add `permissions: contents: write` to your TagBot workflow, " *
                          "or use a PAT/deploy key")
    end
    if isempty(causes)
        push!(causes, "A network or API error occurred",
              "The commits modify workflow files, which `GITHUB_TOKEN` cannot push")
        push!(prevention, SEE_TROUBLESHOOTING)
    end
    bullets(items) = join(["- " * x for x in items], "\n")
    release = r.config.release
    what = release ? "releases" : "tags"
    action = release ? "release" : "tagging"
    parts = String[
        "TagBot could not automatically create $what for the following versions.",
        "**Likely cause(s):**\n" * bullets(causes),
        "## Versions needing manual $action",
        versions,
        "## How to fix",
        "Run these commands locally:",
        "```bash\n$commands\n```",
        "## Prevent this in the future",
        bullets(prevention),
        "---\n*This issue was automatically created by TagBot. " *
        "([Run logs]($(run_url(r))))*\n",
    ]
    release && insert!(parts, 8, "Or create releases manually via the GitHub UI.")
    return join(parts, "\n\n")
end

"Send an unexpected error to TagBot's maintainers, unless the repository is private."
function report_error(r::Repo, trace::String)
    try
        if is_private(r.remote) || !in_actions()
            log_debug("Not reporting")
            return nothing
        end
    catch e
        e isa HostError || rethrow()
        log_debug("Could not determine repository privacy; skipping error reporting")
        return nothing
    end
    log_debug("Reporting error")
    data = obj(
        "image" => "Unknown", "repo" => r.remote.name, "run" => run_url(r),
        "stacktrace" => trace, "version" => VERSION_STRING,
    )
    isempty(r.issue_url) || (data["manual_intervention_url"] = r.issue_url)
    headers = ["User-Agent: TagBot", "Content-Type: application/json"]
    response = send("POST", TAGBOT_WEB * "/report", headers, json(data))
    output = json(parse_or_nothing(response.body); indent=2)
    log_info("Response ($(response.status)): $output")
    return nothing
end

function log_rate_limit(r::Repo)
    try
        data = get_json(r.remote.host, "/rate_limit")
        core = field(field(data, "resources"), "core")
        reset = date_string(unix2datetime(int(core, "reset")))
        log_info("GitHub API rate limit: $(int(core, "remaining"))/$(int(core, "limit")) " *
                 "remaining (reset at $reset)")
    catch e
        log_debug("Could not check rate limit: $(describe(e))")
    end
    return nothing
end

"""
    handle_error(r, e, trace) -> Bool

Explain an error to the user, and report it if it may be ours. Gives `true` if it means that
the run has failed, rather than that the next one may succeed.
"""
function handle_error(r::Repo, @nospecialize(e::Any), trace::String)
    trace = sanitize(r, trace)
    e isa Union{Abort,InvalidProject} && return false
    if e isa NetworkError
        log_warning("TagBot encountered a likely transient HTTP exception")
        log_info(trace)
        return false
    end
    internal = true
    if e isa HostError
        log_info("Response headers: " * join([k * ": " * v for (k, v) in e.headers], ", "))
        if e.status == 429
            log_warning("GitHub returned a 429 error code")
            log_info(trace)
            return false
        elseif e.status == 400 && occursin("<html", e.body)
            # GitHub's front end gives such pages, not the API, and only for a while.
            log_warning("GitHub returned a 400 error page")
            log_info(trace)
            return false
        elseif e.status == 401
            log_error("GitHub returned 401 Bad credentials. Verify that your token is " *
                      "valid and has access to the repository and registry.")
            return true
        elseif e.status == 403
            log_rate_limit(r)
            if is_not_accessible(e)
                log_warning("GitHub returned 403 Resource not accessible by " *
                            "integration; skipping internal error reporting for this " *
                            "known permissions scenario.")
                return true
            end
            log_error("GitHub returned a 403 error. This may indicate: 1. Rate limiting " *
                      "- check the rate limit status above, 2. Insufficient permissions " *
                      "- verify your token & repo access, 3. Resource not accessible - " *
                      "see setup documentation")
            internal = false
        end
    end
    internal && log_error("TagBot experienced an unexpected internal failure")
    log_info(trace)
    try
        report_error(r, trace)
    catch e2
        log_error("Issue reporting failed")
        log_info(describe(e2))
    end
    return true
end
