"Merge a version's release branch, or open a pull request if it has diverged."
function handle_release_branch(r::Repo, version::String)
    branch = "release-" * String(chop(tag_prefix(r))) * strip_v(version)
    if !fetch_branch(r.git, branch)
        log_info("Release branch $branch does not exist")
    elseif is_merged(r.git, branch)
        log_info("Release branch $branch is already merged")
    elseif can_fast_forward(r.git, branch)
        log_info("Release branch can be fast-forwarded")
        merge_and_delete_branch(r.git, branch)
    elseif has_pull(r, branch)
        log_info("Release branch already has a PR")
    else
        log_info("Release branch cannot be fast-forwarded, creating pull request")
        title = "Merge release branch for $(version_tag(r, version))"
        create_pull(r.remote, title, branch)
    end
    return nothing
end

function has_pull(r::Repo, branch::String)
    if is_gitlab(r)
        query = "/merge_requests?source_branch=" * url_encode(branch)
    else
        owner = first(eachsplit(r.remote.name, '/'))
        query = "/pulls?head=" * url_encode("$owner:$branch")
    end
    return !isempty(objects(get_json(r.remote.host, api_path(r.remote, query))))
end

function create_pull(r::RemoteRepo, title::String, branch::String)
    base = default_branch(r)
    if r.host.gitlab
        body = obj("title" => title, "source_branch" => branch, "target_branch" => base)
        request(r.host, "POST", api_path(r, "/merge_requests"), body)
    else
        body = obj("title" => title, "body" => "", "head" => branch, "base" => base)
        request(r.host, "POST", api_path(r, "/pulls"), body)
    end
    return nothing
end

"""
Find the version whose release should be marked as the latest one: that of the most recent
commit, unless there already is a tag with a higher version.
"""
function latest_version(r::Repo, versions::Vector{Tuple{String,String}})
    highest = maximum(something(parse_semver(strip_v(v))) for (v, _) in versions)
    for tag in keys(tags(r))
        v = tagged_version(r, tag)
        if v !== nothing && highest < v
            log_info("Existing tag v$(string(v)) is newer than all new versions; " *
                     "no new release will be marked as latest")
            return ""
        end
    end
    latest, latest_date = "", DateTime(0)
    for (version, sha) in versions
        date = commit_date(r, sha)
        if isempty(latest) || date > latest_date
            latest, latest_date = version, date
        end
    end
    log_info("Version $latest has the most recent commit, will be marked as latest")
    return latest
end

"Whether the repository's root holds a package, rather than nothing or an environment."
function root_is_package(r::Repo, sha::String)
    files = lines(git(r.git, "ls-tree", "--name-only", sha, "--", "Project.toml",
                      "JuliaProject.toml"))
    # Julia prefers JuliaProject.toml over Project.toml.
    for name in ("JuliaProject.toml", "Project.toml")
        name in files || continue
        project = TOML.tryparse(git(r.git, "show", "$sha:$name"))
        return project isa Dict{String,Any} && haskey(project, "name") &&
               haskey(project, "uuid")
    end
    return false
end

function release_exists(r::Repo, tag::String)
    try
        return any(x -> text(x, "tag_name") == tag, list_releases(r))
    catch e
        e isa HostError || rethrow()
        log_warning("Could not check for existing releases: $(describe(e))")
        return false
    end
end

is_not_accessible(e::HostError) =
    e.status == 403 && occursin("resource not accessible", lowercase(e.body))

"Create a version's tag and, unless disabled, its release."
function create_release(r::Repo, version::String, sha::String, is_latest::Bool)
    tag = version_tag(r, version)
    if !r.config.release
        log_info("Creating tag $tag at $sha without a release")
        create_tag(r.git, tag, sha, tag)
        return nothing
    end
    branch = release_branch(r, version)
    path = api_path(r.remote, "/branches/" * url_encode(branch, "/"))
    head = text(get_json(r.remote.host, path), "commit", "sha")
    # With a branch as the target, the release page shows how many commits it has got
    # since the release.
    target = head == sha ? branch : sha
    log_debug("Release $tag target: $target")
    if release_exists(r, tag)
        log_info("Release for tag $tag already exists, skipping")
        return nothing
    end
    notes = release_notes(r, tag, sha)
    if !r.config.draft
        # The API only creates tags for commits at the head of a branch, so use Git. See
        # https://github.com/JuliaRegistries/TagBot/issues/239#issuecomment-2246021651
        create_tag(r.git, tag, sha, notes)
        # Later versions of this run look up their predecessor.
        haskey(tags(r), tag) || push!(r.tag_order, tag)
        tags(r)[tag] = sha
    end
    log_info("Creating GitHub release $tag at $sha")
    if is_latest && !isempty(r.config.subdir) && root_is_package(r, sha)
        log_info("Not marking $tag as latest: the root is a package")
        is_latest = false
    end
    body = obj(
        "tag_name" => tag, "name" => tag, "body" => notes, "target_commitish" => target,
        "draft" => r.config.draft, "prerelease" => false,
        "generate_release_notes" => r.config.changelog_format == "github",
        "make_latest" => is_latest ? "true" : "false",
    )
    try
        request(r.remote.host, "POST", api_path(r.remote, "/releases"), body)
    catch e
        e isa HostError || rethrow()
        if e.status == 422 && occursin(r"already[_ ]exists", e.body)
            log_info("Release for tag $tag already exists, skipping")
            return nothing
        elseif is_not_accessible(e)
            log_error("Release creation blocked: token lacks required permissions. Use a " *
                      "PAT with contents:write (and workflows if tagging workflow " *
                      "changes).")
        elseif e.status == 401
            log_error("Release creation failed: bad credentials. Refresh the token or " *
                      "use a PAT with repo scope.")
        end
        rethrow()
    end
    log_info("GitHub release $tag created successfully")
    return nothing
end

function release_notes(r::Repo, tag::String, sha::String)
    if r.config.changelog_format == "github"
        log_info("Using GitHub auto-generated release notes")
        return ""
    end
    template = r.template
    template === nothing && return conventional_changelog(r, tag, sha)
    return custom_changelog(r, template, tag, sha)
end
