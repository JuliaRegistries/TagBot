# The web service, julia-tagbot.com. It runs as two AWS Lambda functions: one answers HTTP
# requests, and passes error reports on to the other, which opens issues for them.

struct HTMLPage
    status::Int
    title::String
    content::String
end

const NOT_FOUND = HTMLPage(404, "Not Found", "Sorry, this page doesn't exist.")
const METHOD_NOT_ALLOWED = HTMLPage(
    405, "Method Not Allowed", "Sorry, this method is not allowed for this URL."
)

http_response(status::Int, type::String, body::String) =
    obj("statusCode" => status, "headers" => obj("Content-Type" => type), "body" => body)

json_response(status::Int, body::Obj) = http_response(status, "application/json", json(body))

html_response(p::HTMLPage) = http_response(p.status, "text/html; charset=utf-8", """
    <!DOCTYPE HTML>

    <html>
      <head>
        <meta charset="utf-8">
        <title>$(p.title) | TagBot</title>
      </head>

      <body>
        <p>$(p.content)</p>
      </body>
    </html>
    """)

function wants_json(event::Obj)
    for (name, value) in object(event, "headers")
        lowercase(name) == "content-type" && value isa String &&
            return occursin(r"^application/([\w.-]+\+)?json\b"i, value)
    end
    return false
end

error_response(event::Obj, p::HTMLPage, message::String) =
    wants_json(event) ? json_response(p.status, obj("error" => message)) : html_response(p)

function home_page()
    commit = first(get(ENV, "TAGBOT_COMMIT", "unknown"), 8)
    return HTMLPage(200, "Home", "TagBot $VERSION_STRING ($commit)")
end

const REQUIRED_FIELDS = ["image", "repo", "run", "stacktrace"]
const OPTIONAL_FIELDS = ["version", "manual_intervention_url"]

function submit_report(event::Obj)
    body = parse_or_nothing(text(event, "body"))
    report = Obj()
    for key in REQUIRED_FIELDS
        field(body, key) isa String ||
            return json_response(400, obj("error" => "Invalid report"))
        report[key] = text(body, key)
    end
    for key in OPTIONAL_FIELDS
        isempty(text(body, key)) || (report[key] = text(body, key))
    end
    name = url_encode(get(ENV, "REPORTS_FUNCTION", ""))
    aws_request("lambda", "/2015-03-31/functions/$name/invocations",
                ["X-Amz-Invocation-Type: Event"], report)
    return json_response(200, obj("status" => "Submitted error report"))
end

function answer_request(event::Obj)
    method, path = text(event, "httpMethod"), text(event, "path")
    if path == "/"
        method in ("GET", "HEAD") && return html_response(home_page())
    elseif path == "/report"
        method == "POST" && return submit_report(event)
    else
        return error_response(event, NOT_FOUND, "Not found")
    end
    return error_response(event, METHOD_NOT_ALLOWED, "Method not allowed")
end

function handle_request(event::Obj, id::String)
    response = try
        answer_request(event)
    catch e
        web_log(trace_of(e))
        if wants_json(event)
            json_response(500, obj("error" => "Internal server error", "request_id" => id))
        else
            issues = "https://github.com/$(get(ENV, "TAGBOT_REPO", ""))/issues"
            html_response(HTMLPage(500, "Error", """
                Sorry, there has been an internal server error. You may want to report it \
                <a href="$issues">on GitHub</a>, with the error ID <kbd>$id</kbd>. Please \
                be sure to check for any existing issues!"""))
        end
    end
    web_log(string(id, " - ", text(event, "httpMethod"), " ", text(event, "path"), ": ",
                   int(response, "statusCode")))
    return response
end

# Error reports

"The repository for error reports."
function issues_repo()
    name = get(ENV, "GITHUB_TOKEN_PARAM", "/tagbot/github-token")
    response = aws_request(
        "ssm", "/",
        ["X-Amz-Target: AmazonSSM.GetParameter", "Content-Type: application/x-amz-json-1.1"],
        obj("Name" => name, "WithDecryption" => true),
    )
    token = text(object(parse_json(response.body), "Parameter"), "Value")
    api = get(ENV, "GITHUB_API_URL", "https://api.github.com")
    return RemoteRepo(Host(api, token, false), get(ENV, "TAGBOT_ISSUES_REPO", ""), nothing)
end

# TagBot sends reports while it is running, so a genuine report's run isn't completed yet.
const ACTIVE_STATUSES = ["queued", "in_progress", "requested", "waiting", "pending"]

"""
Check that a report comes from a workflow run of its repository that is still active. Anyone
can send reports, so those that can't be confirmed are rejected. TagBot doesn't report
errors of private repositories, whose runs are not visible here.
"""
function is_genuine(host::Host, repo::String, run::String)
    m = match(r"^https://github\.com/([^/]+/[^/]+)/actions/runs/(\d+)", run)
    same(name) = !isempty(name) && lowercase(name) == lowercase(repo)
    (m !== nothing && same(String(something(m[1])))) || return false
    path = api_path(RemoteRepo(host, url_encode(repo, "/"), nothing), "/actions/runs/")
    data = try
        get_json(host, path * String(something(m[2])))
    catch e
        web_log("Could not verify the workflow run: " * describe(e))
        return false
    end
    return same(text(object(data, "repository"), "full_name")) &&
           text(data, "status") in ACTIVE_STATUSES
end

"The number of changed, added or removed characters between two strings."
function edit_distance(a::String, b::String)
    x, y = collect(a), collect(b)
    row = collect(0:length(y))
    for i in eachindex(x)
        diagonal, row[1] = row[1], i
        for j in eachindex(y)
            cost = min(row[j] + 1, row[j + 1] + 1, diagonal + (x[i] != y[j]))
            diagonal, row[j + 1] = row[j + 1], cost
        end
    end
    return row[end]
end

"Whether two stack traces are of the same error."
function is_duplicate(a::String, b::String)
    difference = abs(length(a) - length(b))
    difference > 50 && return false
    size = min(length(a), length(b)) + difference / 2
    return edit_distance(lowercase(a), lowercase(b)) / size < 0.1
end

"Find a report of the same error that was updated in the last 60 days."
function find_duplicate(issues::RemoteRepo, trace::String)::Union{Obj,Nothing}
    found = Ref{Union{Obj,Nothing}}(nothing)
    since = url_encode(date_string(unix2datetime(floor(time())) - Day(60)) * "Z")
    each_item(issues.host, api_path(issues, "/issues?state=all&since=$since")) do issue
        m = match(r"```py\n(.*)\n```"s, text(issue, "body"))
        (m !== nothing && is_duplicate(trace, String(something(m[1])))) || return false
        found[] = issue
        return true
    end
    return found[]
end

function already_reported(issues::RemoteRepo, issue::Obj, repo::String)
    target = "Repo: $repo"
    occursin(target, text(issue, "body")) && return true
    found = Ref(false)
    path = api_path(issues, "/issues/$(int(issue, "number"))/comments")
    each_item(issues.host, path) do comment
        return found[] = occursin(target, text(comment, "body"))
    end
    return found[]
end

function report_body(report::Obj, closed_duplicate::String="")
    lines = [
        "Repo: " * text(report, "repo"),
        "Run URL: " * text(report, "run"),
        "Image ID: " * text(report, "image"),
    ]
    add(label, value) = isempty(value) || push!(lines, label * ": " * value)
    add("TagBot version", text(report, "version"))
    add("Manual intervention issue", text(report, "manual_intervention_url"))
    add("Found a closed duplicate", closed_duplicate)
    push!(lines, string("Stacktrace:\n```py\n", text(report, "stacktrace"), "\n```\n"))
    return join(lines, "\n")
end

function handle_report(issues::RemoteRepo, report::Obj)
    web_log("Report: " * json(report; indent=2))
    host, repo = issues.host, text(report, "repo")
    if !is_genuine(host, repo, text(report, "run"))
        web_log("Rejecting unverifiable report for $repo")
        return nothing
    end
    duplicate = find_duplicate(issues, text(report, "stacktrace"))
    closed = ""
    if duplicate !== nothing
        number = int(duplicate, "number")
        if text(duplicate, "state") == "open"
            if already_reported(issues, duplicate, repo)
                web_log("Already reported in #$number")
            else
                body = "Probably duplicate error:\n" * report_body(report)
                path = api_path(issues, "/issues/$number/comments")
                request(host, "POST", path, obj("body" => body))
                web_log("Commented on duplicate #$number")
            end
            return nothing
        end
        closed = text(duplicate, "html_url")
    end
    title = "Automatic error report from $repo"
    response = request(host, "POST", api_path(issues, "/issues"),
                       obj("title" => title, "body" => report_body(report, closed)))
    web_log("Created issue: " * text(parse_json(response.body), "html_url"))
    return nothing
end

# AWS

web_log(message::String) = println(Core.stdout, message)

function aws_request(service::String, path::String, headers::Vector{String}, body::Obj)
    region = get(ENV, "AWS_REGION", "us-east-1")
    endpoint = get(ENV, "AWS_ENDPOINT_URL", "https://$service.$region.amazonaws.com")
    r = send_with_retries("POST", endpoint * path, headers, json(body);
                          aws_scope="$region:$service")
    200 <= r.status < 300 || raise(r)
    return r
end

"""
Wait for events and handle them, as described in
https://docs.aws.amazon.com/lambda/latest/dg/runtimes-api.html.
"""
function web_main()
    server = get(ENV, "AWS_LAMBDA_RUNTIME_API", "")
    api = "http://$server/2018-06-01/runtime/invocation/"
    issues = nothing
    while true
        next = send("GET", api * "next", String[], ""; stall_timeout=0)
        next.status == 200 || return 1
        id = header(next, "lambda-runtime-aws-request-id")
        answer, body = "/response", Obj()
        try
            event = parse_json(next.body)::Obj
            if get(ENV, "_HANDLER", "") == "reports"
                issues === nothing && (issues = issues_repo())
                handle_report(issues, event)
            else
                body = handle_request(event, id)
            end
        catch e
            web_log(trace_of(e))
            answer, body = "/error", obj("errorMessage" => describe(e), "errorType" => "Error")
        end
        send("POST", api * id * answer, String[], json(body))
    end
end
