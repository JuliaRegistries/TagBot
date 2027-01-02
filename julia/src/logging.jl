# Workflow commands are only understood by GitHub Actions. Elsewhere, only problems are
# shown, on stderr.
in_actions() = get(ENV, "GITHUB_ACTIONS", "") == "true"

function escape_command(s::String)
    return replace(s, "%" => "%25", "\n" => "%0A", "\r" => "%0D")
end

function log_command(level::String, message::String)
    if in_actions()
        println(Core.stdout, "::", level, " ::", escape_command(message))
    elseif level != "debug"
        println(Core.stderr, uppercase(level), " | ", message)
    end
    return nothing
end

log_debug(message::String) = log_command("debug", message)
log_warning(message::String) = log_command("warning", message)
log_error(message::String) = log_command("error", message)
log_info(message::String) = (in_actions() && println(Core.stdout, message); nothing)

mutable struct Metrics
    start::Float64
    api_calls::Int
    prs_checked::Int
    versions_checked::Int
end
const METRICS = Metrics(0.0, 0, 0, 0)

seconds(t::Float64) = string(fixed(t, 2), "s")

function log_metrics()
    log_info(
        string(
            "Performance: ", METRICS.api_calls, " API calls, ",
            METRICS.prs_checked, " PRs checked, ",
            METRICS.versions_checked, " versions processed, ",
            seconds(time() - METRICS.start), " elapsed",
        ),
    )
end
