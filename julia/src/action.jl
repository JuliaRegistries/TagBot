const CRON_WARNING = """
Your TagBot workflow should be updated to use issue comment triggers instead of cron.
See this Discourse thread for more information: https://discourse.julialang.org/t/ann-required-updates-to-tagbot-yml/49249
"""

"The inputs of a manually triggered workflow, which override the action's."
function event_inputs()
    path = get(ENV, "GITHUB_EVENT_PATH", "")
    isempty(path) && return Obj()
    return object(parse_json(read(path, String)), "inputs")
end

function input(event::Obj, name::String, default::String="")
    value = field(event, name)
    value isa String && !isempty(value) && return value
    value isa Bool && return value ? "true" : "false"
    return get(ENV, "INPUT_" * uppercase(name), default)
end

function read_config(event::Obj)
    format = lowercase(input(event, "changelog_format", "custom"))
    if !(format in ("custom", "github", "conventional"))
        log_warning("Invalid changelog_format '$format', using 'custom'. " *
                    "Valid formats: custom, github, conventional")
        format = "custom"
    end
    ignored = input(event, "changelog_ignore")
    return Config(;
        repo=get(ENV, "GITHUB_REPOSITORY", ""),
        registry=input(event, "registry"),
        github=input(event, "github"),
        github_api=input(event, "github_api"),
        token=input(event, "token"),
        registry_token=input(event, "registry_token"),
        registry_ssh=input(event, "registry_ssh"),
        changelog=input(event, "changelog"),
        changelog_ignore=isempty(ignored) ? DEFAULT_IGNORED_LABELS :
                         String[String(x) for x in eachsplit(ignored, ',')],
        changelog_format=format,
        user=input(event, "user"),
        email=input(event, "email"),
        branch=input(event, "branch"),
        subdir=input(event, "subdir"),
        tag_prefix=input(event, "tag_prefix"),
        draft=lowercase(input(event, "draft")) in ("true", "yes"),
        release=!(lowercase(input(event, "release", "true")) in ("false", "no")),
    )
end

function dispatch(r::Repo, versions::Vector{Tuple{String,String}}, event::Obj)
    minutes = tryparse(Int, input(event, "dispatch_delay"))
    minutes === nothing && throw(Abort("`dispatch_delay` must be a number of minutes"))
    if is_gitlab(r)
        log_warning("create_repository_dispatch is not supported on GitLab; skipping")
    else
        payload = Obj()
        for (version, sha) in versions
            payload[version] = sha
        end
        try
            request(r.remote.host, "POST", api_path(r.remote, "/dispatches"),
                    obj("event_type" => "TagBot", "client_payload" => payload))
        catch e
            e isa HostError || rethrow()
            e.status == 403 && rethrow()
            # For example, GitHub accepts at most 10 versions.
            log_warning("Could not create the dispatch event")
        end
    end
    log_info("Waiting $minutes minutes for any dispatch handlers")
    sleep(60 * minutes)
    return nothing
end

needs_manual_release(f::Failure) =
    occursin("workflow", lowercase(f.message)) ||
    occursin("Resource not accessible", f.message) || occursin("Git command", f.message)

"Release all new versions, and give the exit code."
function run_action(r::Repo, event::Obj)
    if !is_registered(r)
        log_info("This package is not registered, skipping")
        log_info("If this repository is not going to be registered, then remove TagBot")
        return 0
    end
    versions = new_versions(r)
    if isempty(versions)
        log_info("No new versions to release")
        return 0
    end
    input(event, "dispatch", "false") == "true" && dispatch(r, versions, event)
    ssh, gpg = input(event, "ssh"), input(event, "gpg")
    isempty(ssh) || configure_ssh(r, ssh, input(event, "ssh_password"))
    isempty(gpg) || configure_gpg(r, gpg, input(event, "gpg_password"))
    latest = r.config.release ? latest_version(r, versions) : ""
    released, failures = String[], Failure[]
    for (version, sha) in versions
        log_info("Processing version $version ($sha)")
        try
            input(event, "branches", "false") == "true" && handle_release_branch(r, version)
            if r.config.release && version != latest
                log_info("Version $version will not be marked as latest release")
            end
            create_release(r, version, sha, version == latest)
            push!(released, version)
            log_info("Successfully released $version")
        catch e
            log_error("Failed to process version $version: $(describe(e))")
            push!(failures, Failure(version, sha, describe(e)))
            handle_error(r, e, trace_of(e))
        end
    end
    isempty(released) ||
        log_info("Successfully released versions: $(join(released, ", "))")
    if !isempty(failures)
        names = join([f.version for f in failures], ", ")
        log_error("Failed to release versions: $names")
        manual = filter(needs_manual_release, failures)
        try
            isempty(manual) || is_gitlab(r) || create_manual_issue(r, manual)
        catch e
            # The run has failed already, which this must not hide.
            e isa Union{HostError,NetworkError} || rethrow()
            log_warning("Could not create issue for manual intervention: $(describe(e))")
        end
    end
    log_metrics()
    return isempty(failures) ? 0 : 1
end

function action_main()
    METRICS.start = time()
    limit = tryparse(Int, get(ENV, "TAGBOT_MAX_PRS_TO_CHECK", ""))
    limit === nothing || (MAX_PULLS[] = limit)
    repo = nothing
    try
        get(ENV, "GITHUB_EVENT_NAME", "") == "schedule" && log_warning(CRON_WARNING)
        event = event_inputs()
        if isempty(input(event, "token"))
            log_error("No GitHub API token supplied")
            return 1
        end
        repo = Repo(read_config(event))
        return run_action(repo, event)
    catch e
        if e isa ExpectedError
            log_error(describe(e))
            return 1
        elseif repo === nothing
            # These have never made a run fail.
            log_error("An unexpected, unreportable error occurred\n" * trace_of(e))
            return 0
        end
        return handle_error(repo, e, trace_of(e)) ? 1 : 0
    end
end
