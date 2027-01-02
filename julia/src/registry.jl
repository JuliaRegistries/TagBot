"Get a file from the registry, or `nothing` if it does not exist."
function registry_file(r::Repo, path::String)::Union{String,Nothing}
    r.registry_uses_git || return read_file(r.registry, path)
    file = joinpath(registry_clone(r), path)
    return isfile(file) ? read(file, String) : nothing
end

function registry_clone(r::Repo)
    if isempty(r.registry_clone)
        dir = mktempdir(; prefix="tagbot_registry_", cleanup=false)
        run_git(r.git, ["git", "init", dir])
        configure_ssh(r, r.config.registry_ssh, "", dir)
        url = "git@$(r.hostname):$(r.config.registry).git"
        git(r.git, "remote", "add", "origin", url; dir)
        git(r.git, "fetch", "--depth=1", "origin"; dir)
        git(r.git, "checkout", default_branch(r.git; dir); dir)
        r.registry_clone = dir
    end
    return r.registry_clone
end

"The package's directory in the registry, or an empty string if it is not registered."
function registry_path(r::Repo)
    isempty(r.registry_path) || return r.registry_path
    uuid = project_value(r, "uuid")
    uuid === nothing && throw(InvalidProject("Project file has no UUID"))
    contents = registry_file(r, "Registry.toml")
    contents === nothing && throw(ErrorException("Registry.toml was not found"))
    data = TOML.tryparse(contents)
    if !(data isa Dict{String,Any})
        log_warning("Failed to parse Registry.toml (malformed TOML). " *
                    "This may indicate a structural issue with the registry file.")
        return ""
    end
    if !haskey(data, "packages")
        log_warning("Registry.toml is missing the 'packages' key. " *
                    "This may indicate a structural issue with the registry file.")
        return ""
    end
    uuid = lowercase(uuid)
    for (key, package) in table(data, "packages")
        if lowercase(key) == uuid && package isa Dict{String,Any}
            path = get(package, "path", nothing)
            path isa String && (r.registry_path = path)
        end
    end
    return r.registry_path
end

"The repository URL that is recorded in the registry."
function registry_url(r::Repo)
    if isempty(r.registry_url)
        contents = registry_file(r, registry_path(r) * "/Package.toml")
        contents === nothing && throw(InvalidProject("Package.toml was not found"))
        url = get(parse_toml(contents, "Package.toml"), "repo", nothing)
        url isa String || throw(InvalidProject("Package.toml is missing the 'repo' key"))
        r.registry_url = url
    end
    return r.registry_url
end

"Whether the repository is the one that the registry has for its package."
function is_registered(r::Repo)
    try
        isempty(registry_path(r)) && return false
    catch e
        e isa InvalidProject || rethrow()
        log_debug(e.message)
        return false
    end
    url = lowercase(registry_url(r))
    i = findfirst(r.hostname * (occursin('@', url) ? ":" : "/"), url)
    i === nothing && return false
    path = chopsuffix(SubString(url, nextind(url, last(i))), ".git")
    return path == lowercase(r.remote.name)
end

"The package's entry for each version in the registry."
function registry_versions(r::Repo)::Dict{String,Any}
    cached = r.versions
    cached === nothing || return cached
    path = registry_path(r)
    contents = isempty(path) ? nothing : registry_file(r, path * "/Versions.toml")
    if contents === nothing
        log_debug("Versions.toml was not found")
        return Dict{String,Any}()
    end
    return r.versions = parse_toml(contents, "Versions.toml")
end

function version_tree(r::Repo, version::String)
    tree = get(table(registry_versions(r), version), "git-tree-sha1", nothing)
    return tree isa String ? tree : throw(KeyError("git-tree-sha1"))
end

function is_yanked(r::Repo, version::String)
    return get(table(registry_versions(r), strip_v(version)), "yanked", false) === true
end

const MAX_PULLS = Ref(300)

"The merged pull requests of the registry that were updated last, by their branch."
function registry_pulls(r::Repo)::Dict{String,RegistryPull}
    cached = r.registry_pulls
    cached === nothing || return cached
    log_debug("Building registry PR cache (fetching up to $(MAX_PULLS[]) PRs)")
    found = Dict{String,RegistryPull}()
    path = api_path(r.registry, "/pulls?state=closed&sort=updated&direction=desc")
    count = Ref(0)
    try
        each_item(r.registry.host, path) do pull
            count[] += 1
            METRICS.prs_checked += 1
            if count[] >= MAX_PULLS[]
                log_info("PR cache built with $(length(found)) merged PRs " *
                         "(stopped at $(MAX_PULLS[]) PR limit)")
                return true
            end
            if !isempty(text(pull, "merged_at"))
                branch = text(pull, "head", "ref")
                found[branch] = RegistryPull(int(pull, "number"), text(pull, "body"))
            end
            return false
        end
    catch e
        # A registry token may be allowed to read files but not pull requests.
        e isa HostError || rethrow()
        e.status in (403, 404) || rethrow()
        log_warning("Could not list registry pull requests ($(e.status))")
    end
    return r.registry_pulls = found
end

"The pull request that registered a version, if it is known."
function registry_pull(r::Repo, version::String)::Union{RegistryPull,Nothing}
    (r.registry_uses_git || is_gitlab(r)) && return nothing
    uuid = project_value(r, "uuid")
    uuid === nothing && throw(KeyError("uuid"))
    hash = bytes2hex(sha256(registry_url(r)))
    # The format that Registrator uses, see RegistryTools.jl.
    branch = string(
        "registrator-", lowercase(package_name(r)), "-", first(lowercase(uuid), 8), "-",
        version, "-", first(hash, 10),
    )
    log_debug("Looking for PR from branch $branch")
    return get(registry_pulls(r), branch, nothing)
end

"The branch that a version was registered from, if Registrator was told one."
function branch_from_registry_pull(r::Repo, version::String)
    pull = registry_pull(r, version)
    pull === nothing && return ""
    m = match(r"^-\s*Branch:\s*(.+)$"m, pull.body)
    return m === nothing ? "" : String(strip(something(m[1])))
end

function release_branch(r::Repo, version::String)
    branch = try
        branch_from_registry_pull(r, version)
    catch e
        log_debug("Skipping registry PR branch lookup: $(describe(e))")
        ""
    end
    isempty(branch) || return branch
    return isempty(r.config.branch) ? default_branch(r.remote) : r.config.branch
end

"The tree of the package's subdirectory in a commit, or an empty string."
function subdir_tree(r::Repo, sha::String)
    out = try_git(
        r.git, "rev-parse", "--verify", "--quiet", "$sha:$(r.config.subdir)"
    )
    return something(out, "")
end

function commit_from_registry_pull(r::Repo, version::String, tree::String)
    pull = registry_pull(r, version)
    if pull === nothing
        log_info("Did not find registry PR")
        return ""
    end
    m = match(r"- Commit: ([a-f0-9]{32,40})", pull.body)
    if m === nothing
        log_info("Registry PR body did not match")
        return ""
    end
    sha = String(something(m[1]))
    if isempty(r.config.subdir)
        data = get_json(r.remote.host, api_path(r.remote, "/commits/" * sha))
        text(field(data, "commit"), "tree", "sha") == tree && return text(data, "sha")
    else
        # Look in the clone, as that is where the commit gets tagged.
        found = try_git(r.git, "rev-parse", "--verify", "--quiet", "$sha^{commit}")
        if found === nothing
            log_info("Commit from registry PR is not in the repository")
            return ""
        end
        # The registered tree is that of the root for versions from before the package
        # moved into the subdirectory.
        if git(r.git, "rev-parse", "$found^{tree}") == tree || subdir_tree(r, found) == tree
            return found
        end
    end
    log_warning("Tree SHA of commit from registry PR does not match")
    return ""
end

"""
Commits by the tree of the repository's root. Of several commits with the same tree, the
most recent is used, preferring the configured release branch.
"""
function commits_by_tree(r::Repo)::Dict{String,String}
    cached = r.commits_by_tree
    cached === nothing || return cached
    log_debug("Building tree→commit cache")
    found = Dict{String,String}()
    revisions = ["--all"]
    if !isempty(r.config.branch)
        branch = "origin/" * r.config.branch
        if succeeds(r.git, "rev-parse", "--verify", "--quiet", branch)
            pushfirst!(revisions, branch)
        else
            log_warning("Release branch $branch not found")
        end
    end
    for revision in revisions
        out = try
            git(r.git, "log", revision, "--format=%H %T")
        catch e
            e isa Abort || rethrow()
            log_warning("Failed to read $revision for tree→commit cache: $(describe(e))")
            continue
        end
        for line in lines(out)
            sha, tree = split(line, ' ')
            get!(found, String(tree), String(sha))
        end
    end
    return r.commits_by_tree = found
end

"""
Commits by the tree of the package's subdirectory. Most commits leave it untouched, so a
tree maps to the earliest commit that has it, which usually is the one that was registered.
The release branch is searched first, along its first parents, so that a merged change maps
to the commit where that branch took it.
"""
function commits_by_subdir_tree(r::Repo)::Dict{String,String}
    cached = r.commits_by_subdir_tree
    cached === nothing || return cached
    log_debug("Building subdir tree→commit cache")
    found = Dict{String,String}()
    inspected = Set{String}()
    # Without --full-history, a merge that kept its first parent's version of the
    # subdirectory would hide the commits from its other parents.
    revisions = [("--all", "--full-history")]
    branch = isempty(r.config.branch) ? default_branch(r.remote) : r.config.branch
    if succeeds(r.git, "rev-parse", "--verify", "--quiet", "origin/" * branch)
        pushfirst!(revisions, ("origin/" * branch, "--first-parent"))
    end
    for (revision, option) in revisions
        out = try_git(r.git, "log", revision, option, "--format=%H", "--", r.config.subdir)
        if out === nothing
            log_warning("Failed to read $revision for subdir cache")
            continue
        end
        for sha in Iterators.reverse(lines(out))
            sha in inspected && continue
            push!(inspected, sha)
            tree = subdir_tree(r, sha)
            isempty(tree) || get!(found, tree, sha)
        end
    end
    return r.commits_by_subdir_tree = found
end

"Find the commit with a registered tree in the history."
function commit_of_tree(r::Repo, tree::String)
    isempty(r.config.subdir) && return get(commits_by_tree(r), tree, "")
    in_subdir = get(commits_by_subdir_tree(r), tree, "")
    at_root = get(commits_by_tree(r), tree, "")
    if !isempty(in_subdir) && !isempty(at_root)
        # The package moved into the subdirectory without changes, so either commit may
        # be the wrong one. Only the registry's pull request can tell.
        log_debug("Tree $tree matches both subdir and root trees")
        return ""
    end
    return isempty(in_subdir) ? at_root : in_subdir
end

"Find the registered commit of a version that has no tag yet."
function commit_of_version(r::Repo, version::String, tree::String)
    if isempty(r.config.subdir)
        sha = commit_of_tree(r, tree)
        isempty(sha) || return sha
        log_debug("No matching tree for $version, falling back to registry PR")
        return commit_from_registry_pull(r, version, tree)
    end
    # Many commits share a subdirectory's tree, so the registry's record is better.
    sha = commit_from_registry_pull(r, version, tree)
    return isempty(sha) ? commit_of_tree(r, tree) : sha
end

const RELEASE_RETRY_PERIOD = Day(30)

"""
Whether a tag was recently made by TagBot, to get a release. Tags that were made without
one have their own name as the message.
"""
function expects_release(tag::String, email::String, data::Obj)
    date = parse_date(text(data, "tagger", "date"))
    (date === nothing || date < now(UTC) - RELEASE_RETRY_PERIOD) && return false
    text(data, "tagger", "email") == email || return false
    # GitHub includes the signature.
    message = first(eachsplit(text(data, "message"), "-----BEGIN PGP SIGNATURE-----"))
    return strip(message) != tag
end

"""
Find the commits of versions whose tag was pushed by an earlier run that could not create
the release. This starts at the highest version and stops at the first tag that is not a
recent one of TagBot, so most runs only make one request.
"""
function unreleased_versions(r::Repo, versions::Vector{String})
    found = Dict{String,String}()
    (r.config.release && !r.config.draft) || return found
    for v in Iterators.reverse(versions)
        tag = version_tag(r, v)
        haskey(tags(r), tag) || continue
        tag in r.annotated || break
        data = get_json(r.remote.host, api_path(r.remote, "/git/tags/" * tags(r)[tag]))
        (data isa Obj && expects_release(tag, r.config.email, data)) || break
        release = api_path(r.remote, "/releases/tags/" * url_encode(tag))
        # Only the list has draft releases.
        (find_json(r.remote.host, release) !== nothing || release_exists(r, tag)) && continue
        log_info("Tag $tag has no release, trying again to create it")
        found[v] = text(data, "object", "sha")
    end
    return found
end

"Find registered versions to release, as version and commit in ascending order."
function new_versions(r::Repo)
    start = time()
    registered = Tuple{SemVer,String}[]
    for version in keys(registry_versions(r))
        v = parse_semver(version)
        v === nothing && throw(ArgumentError("$version is not valid SemVer string"))
        push!(registered, (v, version))
    end
    sort!(registered; lt=(a, b) -> precedes(a[1], b[1]))
    trees = Tuple{String,String}[(v, version_tree(r, v)) for (_, v) in registered]
    log_info("Found $(length(registered)) total versions in registry")
    METRICS.versions_checked += length(registered)
    unreleased = unreleased_versions(r, String[v for (v, _) in trees])
    found = Tuple{String,String}[]
    for (v, tree) in trees
        version = "v" * v
        tag = version_tag(r, version)
        if haskey(tags(r), tag)
            haskey(unreleased, v) && push!(found, (version, unreleased[v]))
            continue
        end
        sha = commit_of_version(r, version, tree)
        if isempty(sha)
            log_debug("Skipping $version: no matching tree or registry PR found")
            continue
        end
        # A version from before the package moved into a subdirectory may already have a
        # tag without prefix. It was registered with the root's tree; otherwise such a
        # tag belongs to a package at the root.
        if tag != version && commit_of_tag(r, version) == sha &&
           git(r.git, "rev-parse", "$sha^{tree}") == tree
            log_info("Skipping $version: commit $sha is already tagged as $version")
            continue
        end
        push!(found, (version, sha))
    end
    log_info("Version check complete: $(length(found)) new versions found " *
             "(checked $(length(registered)) total versions in $(seconds(time() - start)))")
    return found
end
