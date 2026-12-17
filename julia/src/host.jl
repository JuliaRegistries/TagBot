"A GitHub or GitLab server, accessed with a token."
mutable struct Host
    api::String
    token::String
    gitlab::Bool
    last_write::Float64
    # Display names by login.
    names::Dict{String,String}
end

Host(api::String, token::String, gitlab::Bool) =
    Host(api, token, gitlab, 0.0, Dict{String,String}())

function raise(r::Response)
    data = parse_or_nothing(r.body)
    message = text(data, "message")
    lower = lowercase(message)
    hidden = (r.status == 401 && lower == "bad credentials") ||
             (r.status == 404 && lower == "not found") ||
             (r.status == 403 && startswith(lower, "api rate limit exceeded"))
    # An error page in HTML is kept as it is.
    body = data === nothing ? json(r.body) : json(data)
    throw(HostError(r.status, body, hidden ? "" : message, r.headers))
end

function gitlab_tls()
    ca = first_env("GITLAB_CA_BUNDLE", "GITLAB_CA_FILE")
    setting = strip(get(ENV, "GITLAB_SSL_VERIFY", ""))
    lowercase(setting) in ("0", "false", "no", "n") && return ca, false
    if !isempty(setting) && !(lowercase(setting) in ("1", "true", "yes", "y"))
        ca = String(setting)
    end
    return ca, true
end

function request(h::Host, method::String, path::String, body::Union{Obj,Nothing}=nothing)::Response
    url = startswith(path, "http") ? path : h.api * path
    headers = ["User-Agent: TagBot", "Content-Type: application/json"]
    ca, verify = "", true
    if h.gitlab
        push!(headers, "Private-Token: " * h.token)
        ca, verify = gitlab_tls()
    else
        push!(headers, "Authorization: token " * h.token)
        push!(headers, "Accept: application/vnd.github+json")
        push!(headers, "X-GitHub-Api-Version: 2022-11-28")
    end
    if method != "GET"
        # GitHub asks for a second between requests that change something.
        sleep(max(0.0, h.last_write + 1 - time()))
    end
    METRICS.api_calls += 1
    payload = body === nothing ? "" : json(body)
    r = send_with_retries(method, url, headers, payload; ca_file=ca, verify)
    method == "GET" || (h.last_write = time())
    200 <= r.status < 300 || raise(r)
    return r
end

get_json(h::Host, path::String)::Any = parse_json(request(h, "GET", path).body)

"Get a value, or `nothing` if it does not exist."
function find_json(h::Host, path::String)::Any
    try
        return get_json(h, path)
    catch e
        e isa HostError && e.status == 404 && return nothing
        rethrow()
    end
end

"The address of the next page of a list, or an empty string."
function next_page(r::Response)
    m = match(r"<([^>]+)>;\s*rel=\"next\"", header(r, "link"))
    return m === nothing ? "" : String(something(m[1]))
end

"""
    each_item(f, host, path)

Call `f` for each object of a list, fetching pages as needed, until it returns `true`.
"""
function each_item(f::F, h::Host, path::String) where {F}
    url = string(path, occursin('?', path) ? "&" : "?", "per_page=100")
    while !isempty(url)
        r = request(h, "GET", url)
        data = parse_json(r.body)
        items = objects(data isa Obj ? field(data, "items") : data)
        for item in items
            f(item)::Bool && return nothing
        end
        url = next_page(r)
    end
    return nothing
end

"A repository on a server. Its details are only fetched when they are needed."
mutable struct RemoteRepo
    host::Host
    name::String
    info::Union{Obj,Nothing}
end

function api_path(r::RemoteRepo, rest::String="")
    r.host.gitlab && return string("/api/v4/projects/", url_encode(r.name), rest)
    return string("/repos/", r.name, rest)
end

function info(r::RemoteRepo)::Obj
    i = r.info
    i === nothing || return i
    data = get_json(r.host, api_path(r))
    data isa Obj || throw(NetworkError("Unexpected response for repository $(r.name)"))
    return r.info = data
end

default_branch(r::RemoteRepo) = text(info(r), "default_branch")
html_url(r::RemoteRepo) = text(info(r), r.host.gitlab ? "web_url" : "html_url")
ssh_url(r::RemoteRepo) = text(info(r), r.host.gitlab ? "ssh_url_to_repo" : "ssh_url")
is_private(r::RemoteRepo) =
    r.host.gitlab ? text(info(r), "visibility") != "public" : flag(info(r), "private")

"Get the contents of a file on the default branch, or `nothing` if it does not exist."
function read_file(r::RemoteRepo, path::String)::Union{String,Nothing}
    if r.host.gitlab
        ref = url_encode(default_branch(r))
        file = api_path(r, "/repository/files/$(url_encode(path))?ref=$ref")
        data = find_json(r.host, file)
    else
        data = find_json(r.host, api_path(r, "/contents/" * url_encode(path, "/")))
        # The contents of large files have to be requested separately.
        if data !== nothing && text(data, "encoding") != "base64"
            data = get_json(r.host, api_path(r, "/git/blobs/" * text(data, "sha")))
        end
    end
    data === nothing && return nothing
    contents = base64_decode(text(data, "content"))
    contents === nothing && throw(InvalidProject("$path is not valid UTF-8"))
    return contents
end
