"A known failure, which is the user's to solve and is never reported to us."
struct Abort <: Exception
    message::String
end

"The package or registry files can't be used."
struct InvalidProject <: Exception
    message::String
end

"A request was answered with an error status."
struct HostError <: Exception
    status::Int
    body::String
    message::String
    headers::Vector{Pair{String,String}}
end

"A request got no usable answer."
struct NetworkError <: Exception
    message::String
end

"Errors that users can fix, which are not reported."
const ExpectedError = Union{Abort,InvalidProject,UnsupportedError}

function describe(@nospecialize(e::Any))::String
    e isa Abort && return e.message
    e isa InvalidProject && return e.message
    e isa NetworkError && return e.message
    e isa TemplateError && return e.message
    e isa UnsupportedError &&
        return "The changelog template uses $(e.feature), which TagBot does not support"
    if e isa HostError
        prefix = isempty(e.message) ? "" : e.message * ": "
        return string(prefix, e.status, " ", e.body)
    end
    if e isa Union{ErrorException,ArgumentError,OverflowError}
        message = e.msg
        return message isa String ? message : "unknown error"
    end
    if e isa KeyError
        key = e.key
        return "key not found: " * (key isa String ? key : "?")
    end
    e isa BoundsError && return "index out of bounds"
    e isa SystemError && return string(e.prefix, ": ", Libc.strerror(e.errnum))
    e isa Base.IOError && return e.msg
    e isa TypeError && return string("unexpected type in ", e.func)
    e isa InexactError && return string("inexact conversion in ", e.func)
    return string(nameof(typeof(e)))
end

struct Symbols
    addresses::Vector{UInt}
    sizes::Vector{UInt}
    names::Vector{String}
end

"""
Read the addresses, sizes and names of this program's functions. Compiled programs have no debug
information, so the build lists them in a file next to the program.
"""
function read_symbols()
    symbols = Symbols(UInt[], UInt[], String[])
    path = joinpath(Sys.BINDIR, "tagbot.sym")
    isfile(path) || return symbols
    for line in eachsplit(read(path, String), '\n')
        m = match(r"^([0-9a-f]+) ([0-9a-f]+) [tT] julia_(.+)_\d+$", line)
        m === nothing && continue
        push!(symbols.addresses, parse(UInt, something(m[1]); base=16))
        push!(symbols.sizes, parse(UInt, something(m[2]); base=16))
        push!(symbols.names, String(something(m[3])))
    end
    return symbols
end

"The functions that the error being handled passed through, innermost first."
function failed_functions()
    symbols = read_symbols()
    names = String[]
    isempty(symbols.names) && return names
    for address in catch_backtrace()
        address isa Ptr{Nothing} || continue
        # File name, base address, symbol name and symbol address
        found = Ref((C_NULL, C_NULL, C_NULL, C_NULL))
        @ccall(dladdr(address::Ptr{Cvoid}, found::Ptr{Cvoid})::Cint) == 0 && continue
        file, base, _, _ = found[]
        file == C_NULL && continue
        basename(unsafe_string(Ptr{UInt8}(file))) == "tagbot" || continue
        # These are the addresses that calls return to, which can be after the function's end.
        offset = UInt(address) - UInt(base) - 1
        i = searchsortedlast(symbols.addresses, offset)
        (i == 0 || offset - symbols.addresses[i] >= symbols.sizes[i]) && continue
        name = symbols.names[i]
        name == "main" && break
        (isempty(names) || names[end] != name) && push!(names, name)
    end
    return names
end

"Describe the error that is being handled, for logs and error reports."
function trace_of(@nospecialize(e::Any))
    io = IOBuffer()
    println(io, "Traceback (TagBot.jl, innermost first)")
    for name in failed_functions()
        println(io, "  in ", name)
    end
    print(io, nameof(typeof(e)), ": ", describe(e))
    return String(take!(io))
end
