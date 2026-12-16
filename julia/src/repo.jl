"The settings of a run."
Base.@kwdef struct Config
    repo::String
    registry::String
    github::String
    github_api::String
    token::String
    registry_token::String = ""
    registry_ssh::String = ""
    changelog::String
    changelog_ignore::Vector{String}
    changelog_format::String
    user::String
    email::String
    branch::String = ""
    subdir::String = ""
    tag_prefix::String = ""
    draft::Bool = false
    release::Bool = true
end

"A merged pull request in the registry."
struct RegistryPull
    number::Int
    body::String
end

"""
The state of a run. The caches are `nothing` until they are filled, as most runs find
nothing to do and should make as few requests as possible.
"""
mutable struct Repo
    const config::Config
    const url::String
    const hostname::String
    const remote::RemoteRepo
    const registry::RemoteRepo
    const git::Git
    const template::Union{Template,Nothing}
    const ignored_labels::Set{String}
    registry_clone::String
    registry_uses_git::Bool
    project::Union{Dict{String,Any},Nothing}
    registry_path::String
    registry_url::String
    versions::Union{Dict{String,Any},Nothing}
    registry_pulls::Union{Dict{String,RegistryPull},Nothing}
    # Commits of lightweight tags, and tag objects of annotated ones.
    tags::Union{Dict{String,String},Nothing}
    const annotated::Set{String}
    tag_order::Vector{String}
    commits_by_tree::Union{Dict{String,String},Nothing}
    commits_by_subdir_tree::Union{Dict{String,String},Nothing}
    releases::Union{Vector{Obj},Nothing}
    closed_items::Union{Vector{Obj},Nothing}
    closed_range::Tuple{DateTime,DateTime}
    const touches_subdir::Dict{Int,Bool}
    issue_url::String
end

with_scheme(url::String) = occursin("://", url) ? url : "https://" * url

function hostname(url::String)
    m = match(r"^[^:]+://(?:[^/@]*@)?([^/:]+)", url)
    return m === nothing ? "" : lowercase(String(something(m[1])))
end

"Reduce a label to what is compared, so that `wont-fix` and `Wont Fix` are the same."
slug(s::String) = replace(lowercase(s), r"[\s_-]" => "")

function Repo(c::Config)
    c.draft && !c.release && throw(Abort("`draft: true` requires `release: true`"))
    url = with_scheme(c.github)
    api = String(rstrip(with_scheme(c.github_api), '/'))
    gitlab = occursin("gitlab", hostname(url)) || occursin("gitlab", hostname(api))
    if gitlab && c.release
        throw(Abort("Releases are not supported on GitLab. Set `release: false` to " *
                    "only create tags."))
    end
    host = Host(api, c.token, gitlab)
    registry_host =
        isempty(c.registry_token) ? host : Host(api, c.registry_token, gitlab)
    registry = RemoteRepo(registry_host, c.registry, nothing)
    uses_git = false
    try
        info(registry)
    catch e
        (e isa HostError && e.status == 404) || rethrow()
        # A private registry that the token can't read, so SSH is needed.
        isempty(c.registry_ssh) && throw(Abort("Registry $(c.registry) is not accessible"))
        log_debug("Will access registry via Git clone")
        uses_git = true
    end
    uses_template = c.release && c.changelog_format == "custom"
    template = uses_template ? Template(c.changelog; trim_blocks=true) : nothing
    git = Git(hostname(url), c.repo, c.token, c.user, c.email)
    return Repo(
        c, url, hostname(url), RemoteRepo(host, c.repo, nothing), registry, git, template,
        Set{String}(slug(s) for s in c.changelog_ignore), "", uses_git, nothing, "", "",
        nothing, nothing, nothing, Set{String}(), String[], nothing, nothing, nothing,
        nothing, (EPOCH, EPOCH), Dict{Int,Bool}(), "",
    )
end

is_gitlab(r::Repo) = r.remote.host.gitlab

sanitize(r::Repo, s::String) =
    sanitize(r.config.registry_token, sanitize(r.config.token, s))

"The normalized subdirectory of the package, or an empty string for the root."
function subdir(r::Repo)
    path = r.config.subdir
    isempty(path) && return ""
    path = String(rstrip(normpath(path), '/'))
    return path == "." ? "" : path
end

function parse_toml(s::String, what::String)::Dict{String,Any}
    data = TOML.tryparse(s)
    data isa Dict{String,Any} && return data
    throw(InvalidProject("Failed to parse $what"))
end

"Get a value from the package's project file, or `nothing`."
function project_value(r::Repo, key::String)::Union{String,Nothing}
    project = r.project
    if project === nothing
        for name in ("Project.toml", "JuliaProject.toml")
            contents = read_file(r.remote, joinpath(r.config.subdir, name))
            contents === nothing && continue
            project = r.project = parse_toml(contents, name)
            break
        end
    end
    project === nothing && throw(InvalidProject("Project file was not found"))
    value = get(project, key, nothing)
    return value isa String ? value : nothing
end

function package_name(r::Repo)
    name = project_value(r, "name")
    return name === nothing ? throw(KeyError("name")) : name
end

function tag_prefix(r::Repo)
    prefix = r.config.tag_prefix
    prefix == "NO_PREFIX" && return "v"
    isempty(prefix) || return prefix * "-v"
    return isempty(r.config.subdir) ? "v" : package_name(r) * "-v"
end

version_tag(r::Repo, version::String) = tag_prefix(r) * strip_v(version)

"Parse the version of a tag, if it is one of this package."
function tagged_version(r::Repo, tag::String)
    prefix = tag_prefix(r)
    startswith(tag, prefix) || return nothing
    return parse_semver(chopprefix(tag, prefix))
end

"Get all tags. Those of annotated tags are resolved to commits when needed."
function tags(r::Repo)::Dict{String,String}
    cached = r.tags
    cached === nothing || return cached
    found = Dict{String,String}()
    r.tags = found
    if is_gitlab(r)
        for name in lines(git(r.git, "tag", "--list"))
            found[name] = git(r.git, "rev-parse", "$name^{commit}")
            push!(r.tag_order, name)
        end
        return found
    end
    log_debug("Building tags cache (fetching all tags)")
    attempts = 3
    for attempt in 1:attempts
        try
            each_item(r.remote.host, api_path(r.remote, "/git/matching-refs/tags/")) do ref
                name = String(chopprefix(text(ref, "ref"), "refs/tags/"))
                object = field(ref, "object")
                haskey(found, name) || push!(r.tag_order, name)
                found[name] = text(object, "sha")
                text(object, "type") == "tag" && push!(r.annotated, name)
                return false
            end
            break
        catch e
            e isa Union{HostError,NetworkError} || rethrow()
            if attempt == attempts
                log_error("Could not build tags cache after $attempts attempts: " *
                          "$(describe(e)). All versions will be treated as new.")
            else
                wait = 2^(attempt - 1)
                log_warning("Failed to fetch tags (attempt $attempt/$attempts): " *
                            "$(describe(e)). Retrying in $(wait)s...")
                sleep(wait)
            end
        end
    end
    log_debug("Tags cache built with $(length(found)) tags")
    return found
end

function commit_of_tag(r::Repo, tag::String)
    all = tags(r)
    haskey(all, tag) || return ""
    if tag in r.annotated
        path = api_path(r.remote, "/git/tags/" * all[tag])
        all[tag] = text(get_json(r.remote.host, path), "object", "sha")
        delete!(r.annotated, tag)
    end
    return all[tag]
end

"""
The highest version tag of the package below the given one, ignoring prereleases. For a
backport such as v1.1.1, this is v1.1.0 even if v2.0.0 exists.
"""
function previous_version_tag(r::Repo, tag::String)::Union{String,Nothing}
    current = tagged_version(r, tag)
    current === nothing && throw(ArgumentError("$tag is not a version tag"))
    best, best_tag = nothing, nothing
    for name in (tags(r); r.tag_order)
        v = tagged_version(r, name)
        (v === nothing || !is_full_release(v) || !(v < current)) && continue
        if best === nothing || best < v
            best, best_tag = v, name
        end
    end
    return best_tag
end

"""
The branches other than the default one that contain a commit, or none if the default
branch contains it: that is a regular release, whatever other branches there are.
"""
function branches_of_commit(r::Repo, sha::String)
    out = try_git(r.git, "branch", "-r", "--contains", sha)
    out === nothing && return String[]
    branches = String[String(strip(b)) for b in lines(out) if !occursin(" -> ", b)]
    "origin/" * default_branch(r.remote) in branches && return String[]
    return String[String(chopprefix(b, "origin/")) for b in branches]
end

"""
The author date of a commit. Registered commits may have disappeared from all branches, but
GitHub usually still has them.
"""
function commit_date(r::Repo, sha::String)
    date = parse_date(git(r.git, "log", "-1", "--ignore-missing", "--format=%aI", sha))
    if date === nothing && !is_gitlab(r)
        try
            data = get_json(r.remote.host, api_path(r.remote, "/commits/" * sha))
            date = parse_date(text(object(data, "commit"), "author", "date"))
        catch e
            e isa HostError || rethrow()
        end
    end
    date === nothing || return date
    log_warning("Failed to read commit author date for $sha. Falling back to current time.")
    return now(UTC)
end
