"""
Creates tags, releases and changelogs for Julia packages when they are registered.

The package is compiled with `juliac --trim`, so every call must be resolvable at
compile time. Values of unknown type (`Any`) come from JSON, TOML and templates, and
are narrowed with `isa` before use.
"""
module TagBot

using Dates
using JSON: JSON
using JinjaTemplates: JinjaTemplates, LazyValue, Mapping, Template, TemplateError,
                      UnsupportedError, render_values
using LibCURL
using Printf: @sprintf
using SHA: sha256
using TOML: TOML

const VERSION_STRING = string(pkgversion(@__MODULE__))
const TAGBOT_WEB = "https://julia-tagbot.com"

include("errors.jl")
include("logging.jl")
include("values.jl")
include("process.jl")
include("http.jl")
include("host.jl")
include("semver.jl")
include("git.jl")
include("repo.jl")
include("registry.jl")
include("changelog.jl")
include("conventional.jl")
include("keys.jl")
include("release.jl")
include("report.jl")
include("action.jl")
include("local.jl")
include("web.jl")

function (@main)(args::Vector{String})
    # The container has always been usable as `python -m tagbot.action`, which its
    # `python` command forwards to this program.
    if length(args) >= 2 && args[1] == "-m"
        args[2] == "tagbot.local" && return local_main(args[3:end])
        args[2] == "tagbot.action" && return action_main()
    elseif isempty(args)
        return action_main()
    elseif args[1] == "local"
        return local_main(args[2:end])
    elseif args[1] == "web"
        return web_main()
    end
    println(Core.stderr, "usage: tagbot [local [options]]")
    return 2
end

end
