const DEFAULT_IGNORED_LABELS = [
    "changelog skip", "duplicate", "exclude from changelog", "invalid", "no changelog",
    "question", "skip changelog", "wont fix",
]

function list_releases(r::Repo)::Vector{Obj}
    cached = r.releases
    cached === nothing || return cached
    found = Obj[]
    each_item(r.remote.host, api_path(r.remote, "/releases")) do release
        push!(found, release)
        return false
    end
    return r.releases = found
end

"When the release of a tag was created, or the commit date of a tag without a release."
function release_date(r::Repo, tag::String)
    release = nothing
    releases = r.releases
    if releases === nothing
        release = find_json(r.remote.host, api_path(r.remote, "/releases/tags/" * url_encode(tag)))
    else
        for x in releases
            text(x, "tag_name") == tag && !flag(x, "draft") && (release = x; break)
        end
    end
    date = parse_date(text(release, "created_at"))
    return date === nothing ? time_of_tag(r.git, tag) : date
end

"The commit date of the last release of a lower version before a date."
function previous_release_date(r::Repo, tag::String, before::DateTime)
    current = tagged_version(r, tag)
    latest = EPOCH
    for (name, date) in times_of_tags(r.git)
        v = tagged_version(r, name)
        (v === nothing || !is_full_release(v) || !(v < current)) && continue
        latest < date < before && (latest = date)
    end
    return latest
end

"Whether the same package has a tag with a higher version."
function has_higher_version(r::Repo, tag::String)
    pattern = r"^(.*?)[-v]?(\d+\.\d+\.\d+(?:\.\d+)*)(?:[-+].+)?$"
    m = match(pattern, tag)
    m === nothing && return false
    current = parse_semver(something(m[2]))
    current === nothing && return false
    for other in keys(tags(r))
        n = match(pattern, other)
        (n === nothing || n[1] != m[1]) && continue
        v = parse_semver(something(n[2]))
        v === nothing || !(current < v) || return true
    end
    return false
end

is_ignored(r::Repo, item::Obj) =
    any(l -> slug(text(l, "name")) in r.ignored_labels, objects(field(item, "labels")))

fetch_pull(r::RemoteRepo, number::Int) =
    get_json(r.host, api_path(r, "/pulls/$number"))

"Whether an item of a list of issues is a merged pull request."
function is_merged_pull(r::Repo, item::Obj)
    pull = field(item, "pull_request")
    pull isa Obj && haskey(pull, "merged_at") && return !isempty(text(pull, "merged_at"))
    return flag(fetch_pull(r.remote, int(item, "number")), "merged")
end

is_pull(item::Obj) = field(item, "pull_request") isa Obj

function wanted_item(r::Repo, item::Obj, start::DateTime, stop::DateTime)
    closed = parse_date(text(item, "closed_at"))
    closed === nothing && return false
    start < closed <= stop || return false
    is_ignored(r, item) && return false
    return !is_pull(item) || is_merged_pull(r, item)
end

"Get the issues and pull requests that were closed in a period, oldest first."
function closed_items(r::Repo, start::DateTime, stop::DateTime)::Vector{Obj}
    cached = r.closed_items
    cached === nothing || r.closed_range != (start, stop) || return cached
    items = Obj[]
    function collect_items(path::String)
        each_item(r.remote.host, path) do item
            wanted_item(r, item, start, stop) && push!(items, item)
            return false
        end
    end
    query = string(
        "repo:", r.remote.name, " is:closed closed:", date_string(start), "..",
        date_string(stop),
    )
    log_debug("Searching issues/PRs with query: $query")
    try
        collect_items("/search/issues?sort=created&order=asc&q=" * url_encode(query))
    catch e
        e isa Union{HostError,NetworkError} || rethrow()
        log_warning("Search API failed, falling back to issues API: $(describe(e))")
        empty!(items)
        since = url_encode(date_string(start) * "Z")
        collect_items(api_path(r.remote, "/issues?state=closed&since=$since"))
        reverse!(items)
    end
    r.closed_range = (start, stop)
    return r.closed_items = items
end

"Whether a pull request changed files in the package's subdirectory."
function touches_subdir(r::Repo, number::Int)
    haskey(r.touches_subdir, number) && return r.touches_subdir[number]
    prefix = subdir(r) * "/"
    touches, count = Ref(false), Ref(0)
    each_item(r.remote.host, api_path(r.remote, "/pulls/$number/files")) do file
        count[] += 1
        touches[] = startswith(text(file, "filename"), prefix) ||
                    startswith(text(file, "previous_filename"), prefix)
        return touches[]
    end
    # GitHub lists at most 3000 files of a pull request.
    if !touches[] && count[] >= 3000 &&
       int(fetch_pull(r.remote, number), "changed_files") > 3000
        log_warning("Pull request #$number changes too many files to tell whether it " *
                    "touches $(subdir(r)); including it")
        touches[] = true
    end
    return r.touches_subdir[number] = touches[]
end

"Get the release notes that were written when registering a version."
function custom_release_notes(r::Repo, tag::String)::Union{String,Nothing}
    pull = registry_pull(r, "v" * String(chopprefix(tag, tag_prefix(r))))
    if pull === nothing
        log_warning("No registry pull request was found for this version")
        return nothing
    end
    m = match(
        r"<!-- BEGIN RELEASE NOTES -->\n`````(.*)`````\n<!-- END RELEASE NOTES -->"s,
        pull.body,
    )
    m === nothing || return String(strip(something(m[1])))
    # Older pull requests have them as a block quote.
    m = match(r"<!-- BEGIN RELEASE NOTES -->(.*)<!-- END RELEASE NOTES -->"s, pull.body)
    m === nothing && return nothing
    quoted_lines = split(replace(something(m[1]), "\r\n" => "\n"), '\n')
    return String(strip(join([chop(l; head=2, tail=0) for l in quoted_lines], "\n")))
end

"Get the pull requests that were merged into one of the given branches."
function pulls_into(r::Repo, branches::Vector{String}, pulls::Vector{Obj})
    if length(pulls) <= length(branches)
        return filter(pulls) do pull
            base = object(fetch_pull(r.remote, int(pull, "number")), "base")
            return text(base, "ref") in branches
        end
    end
    numbers = Set{Int}()
    for branch in branches
        path = api_path(r.remote, "/pulls?state=closed&base=" * url_encode(branch))
        each_item(r.remote.host, path) do pull
            push!(numbers, int(pull, "number"))
            return false
        end
    end
    return filter(p -> int(p, "number") in numbers, pulls)
end

# Data for templates

"An attribute that costs a request, which is only made if a template uses it."
mutable struct Lazy <: LazyValue
    const kind::Symbol
    const key::String
    const repo::RemoteRepo
    done::Bool
    value::Any
end
Lazy(kind::Symbol, key::String, repo::RemoteRepo) = Lazy(kind, key, repo, false, nothing)

function JinjaTemplates.load(l::Lazy)
    if !l.done
        l.value = fetch_lazy(l)
        l.done = true
    end
    return l.value
end

function template_user(user::Obj, repo::RemoteRepo)
    data = Mapping()
    login = text(user, "login")
    isempty(login) && return data
    # The user of the Copilot bot can't be requested.
    copilot = login == "Copilot" && text(user, "type") == "Bot"
    data["name"] = copilot ? "Copilot" : Lazy(:user_name, login, repo)
    data["url"] = text(user, "html_url")
    data["username"] = login
    return data
end

function fetch_lazy(l::Lazy)::Any
    host = l.repo.host
    if l.kind === :user_name
        return get!(host.names, l.key) do
            name = text(get_json(host, "/users/" * url_encode(l.key)), "name")
            return isempty(name) ? l.key : name
        end
    elseif l.kind === :merger
        pull = get_json(host, api_path(l.repo, "/pulls/" * l.key))
        return template_user(object(pull, "merged_by"), l.repo)
    end
    issue = get_json(host, api_path(l.repo, "/issues/" * l.key))
    return template_user(object(issue, "closed_by"), l.repo)
end

function template_item(item::Obj, repo::RemoteRepo)
    pull = is_pull(item)
    number = int(item, "number")
    data = Mapping()
    data["author"] = template_user(object(item, "user"), repo)
    data["body"] = field(item, "body")
    data["labels"] = Any[text(l, "name") for l in objects(field(item, "labels"))]
    data[pull ? "merger" : "closer"] =
        Lazy(pull ? :merger : :closer, string(number), repo)
    data["number"] = number
    data["title"] = text(item, "title")
    data["url"] = text(item, "html_url")
    return data
end

function changelog_data(r::Repo, tag::String, sha::String)
    date = commit_date(r, sha)
    stop = date + Minute(1)
    previous = previous_version_tag(r, tag)
    start = previous === nothing ? EPOCH : release_date(r, previous)
    branches = branches_of_commit(r, sha)
    if isempty(branches)
        items = closed_items(r, start, stop)
        issues = filter(!is_pull, items)
        pulls = filter(is_pull, items)
    else
        # For a backport, list the pull requests that were merged into its branch since
        # the previous version, even if a higher one was released in between. Issues have
        # no branch, so list those closed since the last release of a lower version.
        log_debug("Backport release branches: $(join(branches, ", "))")
        issues = filter(!is_pull, closed_items(r, previous_release_date(r, tag, date), stop))
        pulls = pulls_into(r, branches, filter(is_pull, closed_items(r, start, stop)))
    end
    if !isempty(subdir(r))
        # Issues can't be attributed to a subpackage, so they are left out.
        pulls = filter(p -> touches_subdir(r, int(p, "number")), pulls)
        issues = Obj[]
    end
    url = html_url(r.remote)
    data = Mapping()
    data["compare_url"] = previous === nothing ? nothing : "$url/compare/$previous...$tag"
    data["custom"] = custom_release_notes(r, tag)
    data["backport"] = !isempty(branches) && has_higher_version(r, tag)
    data["issues"] = Any[template_item(i, r.remote) for i in issues]
    data["package"] = package_name(r)
    data["previous_release"] = previous
    data["pulls"] = Any[template_item(p, r.remote) for p in pulls]
    data["sha"] = sha
    data["version"] = tag
    data["version_url"] = "$url/tree/$tag"
    data["yanked"] = is_yanked(r, "v" * String(chopprefix(tag, tag_prefix(r))))
    return data
end

function custom_changelog(r::Repo, template::Template, tag::String, sha::String)
    log_info("Generating changelog for version $tag ($sha)")
    data = changelog_data(r, tag, sha)
    log_debug("Changelog data: " * json(data; indent=2))
    return String(strip(render_values(template, data)))
end
