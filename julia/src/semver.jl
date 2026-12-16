"A version number, ordered as Semantic Versioning specifies."
struct SemVer
    major::Int
    minor::Int
    patch::Int
    prerelease::String
    build::String
end

function parse_semver(s::AbstractString)::Union{SemVer,Nothing}
    m = match(
        r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-((?:0|[1-9][0-9]*|[0-9]*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9]*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$",
        s,
    )
    m === nothing && return nothing
    n(i) = tryparse(Int, something(m[i]))
    major, minor, patch = n(1), n(2), n(3)
    (major === nothing || minor === nothing || patch === nothing) && return nothing
    optional(x) = x === nothing ? "" : String(x)
    return SemVer(major, minor, patch, optional(m[4]), optional(m[5]))
end

is_full_release(v::SemVer) = isempty(v.prerelease) && isempty(v.build)

function compare_prerelease(a::String, b::String)
    a == b && return 0
    isempty(a) && return 1
    isempty(b) && return -1
    x, y = split(a, '.'), split(b, '.')
    for i in 1:min(length(x), length(y))
        m, n = tryparse(Int, x[i]), tryparse(Int, y[i])
        c = if m !== nothing && n !== nothing
            cmp(m, n)
        elseif m === nothing && n === nothing
            cmp(x[i], y[i])
        else
            m === nothing ? 1 : -1
        end
        c == 0 || return c
    end
    return cmp(length(x), length(y))
end

function Base.isless(a::SemVer, b::SemVer)
    x, y = (a.major, a.minor, a.patch), (b.major, b.minor, b.patch)
    return x == y ? compare_prerelease(a.prerelease, b.prerelease) < 0 : x < y
end

"Order versions like registries do, where build metadata counts too: 1.0.0, 1.0.0+1, 1.0.0+2."
function precedes(a::SemVer, b::SemVer)
    (a < b || b < a) && return a < b
    (isempty(a.build) || isempty(b.build)) && return isempty(a.build) && !isempty(b.build)
    return compare_prerelease(a.build, b.build) < 0
end

function Base.string(v::SemVer)
    pre = isempty(v.prerelease) ? "" : "-" * v.prerelease
    build = isempty(v.build) ? "" : "+" * v.build
    return string(v.major, ".", v.minor, ".", v.patch, pre, build)
end

strip_v(version::String) = String(chopprefix(version, "v"))
