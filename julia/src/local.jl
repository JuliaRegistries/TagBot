# Compiling needs a copy of the file in the package, as juliac only sees that.
const ACTION_FILE = let copy = joinpath(@__DIR__, "..", "action.yml")
    isfile(copy) ? copy : joinpath(@__DIR__, "..", "..", "action.yml")
end
include_dependency(ACTION_FILE)

"Read the default value of one of the action's inputs, when TagBot is compiled."
function input_default(name::String)
    inputs = read(ACTION_FILE, String)
    m = match(Regex("^  $name:\\n(?:    .*\\n|\\n)*?    default: (.*)\\n((?:      .*\\n|\\n)*)", "m"),
              inputs)
    m === nothing && error("input $name has no default")
    m[1] == "|" || return String(strip(m[1], '"'))
    block = [chopprefix(line, "      ") for line in split(m[2], '\n')]
    return rstrip(join(block, '\n'), '\n') * "\n"
end

const DEFAULTS = (;
    github=input_default("github"), github_api=input_default("github_api"),
    registry=input_default("registry"), changelog=input_default("changelog"),
    user=input_default("user"), email=input_default("email"),
)

const LOCAL_USAGE = """
Usage: python -m tagbot.local [OPTIONS]

Options:
  --repo TEXT               Repo to tag
  --version TEXT            Version to tag
  --token TEXT              GitHub API token
  --github TEXT             GitHub URL
  --github-api TEXT         GitHub API URL
  --changelog TEXT          Changelog template
  --registry TEXT           Registry to search
  --draft                   Create a draft release
  --subdir TEXT             Subdirectory path in repo
  --tag-prefix TEXT         Prefix for version tag
  --release / --no-release  Create a GitHub release for the tag
  --help                    Show this message and exit.
"""

const LOCAL_OPTIONS = [
    "repo", "version", "token", "github", "github-api", "changelog", "registry", "subdir",
    "tag-prefix",
]
const LOCAL_FLAGS = ["draft", "release", "no-release"]

function read_line()
    line = UInt8[]
    byte = Ref{UInt8}(0)
    while true
        n = @ccall read(0::Cint, byte::Ptr{UInt8}, 1::Csize_t)::Cssize_t
        if n == 1
            byte[] == UInt8('\n') && return String(strip(String(line)))
            push!(line, byte[])
        elseif n == -1 && Libc.errno() in (Libc.EAGAIN, Libc.EINTR)
            sleep(0.01) # the other end of a non-blocking pipe has not written yet
        else
            break
        end
    end
    isempty(line) && throw(Abort("Aborted!"))
    return String(strip(String(line)))
end

function ask(label::String, hidden::Bool)
    value = ""
    while isempty(value)
        if hidden
            answer = @ccall getpass("$label: "::Cstring)::Ptr{UInt8}
            answer == C_NULL && throw(Abort("Aborted!"))
            value = unsafe_string(answer)
        else
            print(Core.stdout, label, ": ")
            value = read_line()
        end
    end
    return value
end

"Parse options, giving `nothing` after printing why if that is not possible."
function parse_options(args::Vector{String})
    options = Dict{String,String}()
    i = 1
    while i <= length(args)
        m = match(r"^--([a-z-]+)(?:=(.*))?$"s, args[i])
        name = m === nothing ? "" : String(something(m[1]))
        value = m === nothing ? nothing : m[2]
        i += 1
        if name == "help"
            print(Core.stdout, LOCAL_USAGE)
            return nothing
        elseif name in LOCAL_FLAGS && value === nothing
            options[chopprefix(name, "no-")] = startswith(name, "no-") ? "false" : "true"
        elseif name in LOCAL_OPTIONS && (value !== nothing || i <= length(args))
            if value === nothing
                value = args[i]
                i += 1
            end
            options[name] = String(value)
        else
            throw(Abort("Invalid option: $(args[i - 1])\n\n" * LOCAL_USAGE))
        end
    end
    return options
end

function release_version(options::Dict{String,String})
    required(name, label, hidden=false) =
        haskey(options, name) ? options[name] : ask(label, hidden)
    name = required("repo", "Repo")
    version = "v" * strip_v(required("version", "Version"))
    r = Repo(Config(;
        repo=name,
        registry=get(options, "registry", DEFAULTS.registry),
        github=get(options, "github", DEFAULTS.github),
        github_api=get(options, "github-api", DEFAULTS.github_api),
        token=required("token", "Token", true),
        changelog=get(options, "changelog", DEFAULTS.changelog),
        changelog_ignore=String[],
        changelog_format="custom",
        user=DEFAULTS.user,
        email=DEFAULTS.email,
        subdir=get(options, "subdir", ""),
        tag_prefix=get(options, "tag-prefix", ""),
        draft=get(options, "draft", "false") == "true",
        release=get(options, "release", "true") == "true",
    ))
    sha = ""
    if isempty(registry_path(r))
        log_error("Package is not registered")
    elseif !haskey(registry_versions(r), strip_v(version))
        log_error("Version $(strip_v(version)) is not registered")
    else
        sha = commit_of_tree(r, version_tree(r, strip_v(version)))
    end
    if isempty(sha)
        println(Core.stdout, "Commit for $version was not found")
    else
        create_release(r, version, sha, true)
    end
    return nothing
end

function local_main(args::Vector{String})
    try
        options = parse_options(args)
        options === nothing || release_version(options)
        return 0
    catch e
        log_error(describe(e))
        return 1
    end
end
