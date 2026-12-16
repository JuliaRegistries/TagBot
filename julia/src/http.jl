struct Response
    status::Int
    body::String
    headers::Vector{Pair{String,String}}
end

"Get a header by its lowercase name."
function header(r::Response, name::String)
    for (k, v) in r.headers
        lowercase(k) == name && return v
    end
    return ""
end

function on_body(data::Ptr{UInt8}, size::Csize_t, n::Csize_t, buffer::Ptr{Cvoid})::Csize_t
    bytes = unsafe_pointer_to_objref(buffer)::Vector{UInt8}
    append!(bytes, unsafe_wrap(Array, data, Int(size * n)))
    return size * n
end

"A connection that is kept open between requests."
mutable struct Connection
    handle::Ptr{Cvoid}
end

const CONNECTION = Connection(C_NULL)

first_env(names::String...) =
    (for n in names; v = get(ENV, n, ""); isempty(v) || return v; end; "")

# Missing from LibCURL.jl.
const CURLOPT_AWS_SIGV4 = UInt32(10305)

"""
Send one request, without retrying. With an `aws_scope` like "region:service", it is signed
with the credentials that AWS Lambda provides.
"""
function send(method::String, url::String, headers::Vector{String}, body::String;
              ca_file::String="", verify::Bool=true, aws_scope::String="",
              stall_timeout::Int=60)
    if CONNECTION.handle == C_NULL
        CONNECTION.handle = curl_easy_init()
    end
    curl = CONNECTION.handle
    curl_easy_reset(curl)
    out, raw_headers = UInt8[], UInt8[]
    error_text = zeros(UInt8, CURL_ERROR_SIZE)
    slist = Ptr{Cvoid}(C_NULL)
    for h in headers
        slist = curl_slist_append(slist, h)
    end
    if !isempty(aws_scope)
        token = get(ENV, "AWS_SESSION_TOKEN", "")
        isempty(token) || (slist = curl_slist_append(slist, "X-Amz-Security-Token: " * token))
        credentials =
            string(get(ENV, "AWS_ACCESS_KEY_ID", ""), ":", get(ENV, "AWS_SECRET_ACCESS_KEY", ""))
        curl_easy_setopt(curl, CURLOPT_AWS_SIGV4, "aws:amz:" * aws_scope)
        curl_easy_setopt(curl, CURLOPT_USERPWD, credentials)
    end
    status = Ref{Clong}(0)
    ca = ca_file
    if isempty(ca)
        ca = first_env("REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "SSL_CERT_FILE")
    end
    if isempty(ca) && isfile("/etc/ssl/certs/ca-certificates.crt")
        ca = "/etc/ssl/certs/ca-certificates.crt"
    end
    callback = @cfunction(on_body, Csize_t, (Ptr{UInt8}, Csize_t, Csize_t, Ptr{Cvoid}))
    GC.@preserve out raw_headers error_text body begin
        curl_easy_setopt(curl, CURLOPT_URL, url)
        curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method)
        curl_easy_setopt(curl, CURLOPT_HTTPHEADER, slist)
        curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, Clong(1))
        curl_easy_setopt(curl, CURLOPT_MAXREDIRS, Clong(10))
        curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, Clong(15))
        # Give up on stalled transfers, but not on long ones.
        curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT, Clong(1))
        curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME, Clong(stall_timeout))
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, Clong(1))
        curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "")
        curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, pointer(error_text))
        isempty(ca) || curl_easy_setopt(curl, CURLOPT_CAINFO, ca)
        verify || curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, Clong(0))
        verify || curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, Clong(0))
        if !isempty(body)
            curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, Clong(sizeof(body)))
            curl_easy_setopt(curl, CURLOPT_POSTFIELDS, pointer(body))
        end
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, callback)
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, pointer_from_objref(out))
        curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, callback)
        curl_easy_setopt(curl, CURLOPT_HEADERDATA, pointer_from_objref(raw_headers))
        code = curl_easy_perform(curl)
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, status)
        failure = code == 0 ? "" : unsafe_string(pointer(error_text))
    end
    curl_slist_free_all(slist)
    if code != 0
        throw(NetworkError("$method request failed: curl error $(Int(code)): $failure"))
    end
    return Response(Int(status[]), String(out), parse_headers(String(raw_headers)))
end

"Parse the headers of the last response, as those of redirects come first."
function parse_headers(raw::String)
    headers = Pair{String,String}[]
    for line in eachsplit(raw, "\r\n")
        startswith(line, "HTTP/") && empty!(headers)
        i = findfirst(':', line)
        i === nothing && continue
        push!(headers, String(line[1:prevind(line, i)]) => String(strip(line[(i + 1):end])))
    end
    return headers
end

function is_secondary_rate_limit(message::String)
    m = lowercase(message)
    return startswith(m, "you have exceeded a secondary rate limit") ||
           endswith(m, "please retry your request again later.") ||
           endswith(m, "please wait a few minutes before you try again.")
end

"How long to wait before repeating a request, or `nothing` if that is of no use."
function retry_delay(r::Response, message::String, attempt::Int)::Union{Float64,Nothing}
    backoff = min(0.1 * 2.0^(attempt - 1), 5.0)
    if r.status in (403, 413, 429, 503)
        after = tryparse(Float64, header(r, "retry-after"))
        after === nothing || return max(after, 0.0)
    end
    r.status >= 500 && return backoff
    r.status in (403, 429) || return nothing
    if startswith(lowercase(message), "api rate limit exceeded")
        reset = tryparse(Float64, header(r, "x-ratelimit-reset"))
        return reset === nothing ? backoff : max(reset - time() + 1, backoff)
    end
    return is_secondary_rate_limit(message) ? 60.0 : nothing
end

const MAX_ATTEMPTS = 11

"Send a request, repeating it after server errors and when rate limited."
function send_with_retries(method::String, url::String, headers::Vector{String},
                           body::String; ca_file::String="", verify::Bool=true,
                           aws_scope::String="")
    attempt = 1
    while true
        r = try
            send(method, url, headers, body; ca_file, verify, aws_scope)
        catch e
            e isa NetworkError || rethrow()
            attempt < MAX_ATTEMPTS || rethrow()
            log_debug(string(e.message, "; trying again"))
            sleep(min(0.1 * 2.0^(attempt - 1), 5.0))
            attempt += 1
            continue
        end
        (200 <= r.status < 300) && return r
        delay = retry_delay(r, text(parse_or_nothing(r.body), "message"), attempt)
        if delay === nothing || attempt >= MAX_ATTEMPTS
            r.status >= 500 &&
                throw(NetworkError("$method request gave too many $(r.status) errors"))
            return r
        end
        log_debug(string(method, " request gave ", r.status, "; trying again in ",
                         seconds(delay)))
        delay >= 10 &&
            log_info(string("Rate limited, waiting ", round(Int, delay), " seconds"))
        sleep(delay)
        attempt += 1
    end
end

function parse_or_nothing(s::String)::Any
    isempty(s) && return nothing
    try
        return parse_json(s)
    catch
        return nothing
    end
end

function is_unreserved(c::UInt8)
    return UInt8('a') <= c <= UInt8('z') || UInt8('A') <= c <= UInt8('Z') ||
           UInt8('0') <= c <= UInt8('9') ||
           c in (UInt8('-'), UInt8('_'), UInt8('.'), UInt8('~'))
end

"Percent-encode, leaving the characters of `safe` alone."
function url_encode(s::String, safe::String="")
    io = IOBuffer()
    for c in codeunits(s)
        if is_unreserved(c) || c in codeunits(safe)
            write(io, c)
        else
            print(io, '%', uppercase(string(c; base=16, pad=2)))
        end
    end
    return String(take!(io))
end
