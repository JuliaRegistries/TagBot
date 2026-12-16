"The type of JSON objects, which keeps insertion order."
const Obj = JSON.Object{String,Any}

function obj(pairs::Pair{String}...)
    o = Obj()
    foreach(p -> o[p.first] = p.second, pairs)
    return o
end

parse_json(s::String)::Any = JSON.parse(s)

# Calls with arguments of type `Any` can only be resolved if the methods are compiled once
# for all types.
@nospecialize

# Accessors for nested values, where anything missing or of another type gives an empty
# result. GitHub uses `null` for empty fields.
field(o::Any, key::String)::Any = o isa Obj ? get(o, key, nothing) : nothing
text(o::Any, key::String)::String = (v = field(o, key); v isa String ? v : "")
text(o::Any, a::String, b::String)::String = text(field(o, a), b)
int(o::Any, key::String)::Int = (v = field(o, key); v isa Int64 ? v : 0)
flag(o::Any, key::String)::Bool = (v = field(o, key); v isa Bool && v)
object(o::Any, key::String)::Obj = (v = field(o, key); v isa Obj ? v : Obj())
objects(o::Any)::Vector{Obj} =
    o isa Vector{Any} ? Obj[x for x in o if x isa Obj] : Obj[]

table(d::Dict{String,Any}, key::String)::Dict{String,Any} =
    (v = get(d, key, nothing); v isa Dict{String,Any} ? v : Dict{String,Any}())

"Format a number with a fixed number of decimals."
function fixed(x::Float64, digits::Int)
    isfinite(x) || return isnan(x) ? "nan" : x > 0 ? "inf" : "-inf"
    scaled = round(Int128, abs(x) * 10.0^digits)
    s = lpad(string(scaled), digits + 1, '0')
    sign = signbit(x) ? "-" : ""
    digits == 0 && return sign * s
    return string(sign, s[1:(end - digits)], ".", s[(end - digits + 1):end])
end

"Format a float as Python does."
function float_string(x::Float64)
    isnan(x) && return "nan"
    isinf(x) && return x > 0 ? "inf" : "-inf"
    isinteger(x) && abs(x) < 1e16 && return string(round(Int64, x), ".0")
    s = string(x)
    if 1e-4 <= abs(x) < 1e-3 || 1e6 <= abs(x) < 1e16
        # Julia switches to exponents earlier than Python.
        digits = 0
        while digits < 20 && parse(Float64, fixed(x, digits)) != x
            digits += 1
        end
        return fixed(x, digits)
    end
    m = match(r"^(-?)(\d)\.(\d+)e(-?)(\d+)$", s)
    m === nothing && return s
    mantissa = m[3] == "0" ? string(m[2]) : string(m[2], ".", m[3])
    sign = m[4] == "-" ? "-" : "+"
    return string(m[1], mantissa, "e", sign, lpad(string(m[5]), 2, '0'))
end

function write_json_string(io::IOBuffer, s::String)
    print(io, '"')
    for c in s
        if c == '"' || c == '\\'
            print(io, '\\', c)
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif !isvalid(c)
            print(io, "\\ufffd")
        elseif ' ' <= c <= '~'
            print(io, c)
        else
            n = UInt32(c)
            if n > 0xffff
                n -= 0x10000
                print(io, "\\u", string(0xd800 + (n >> 10); base=16))
                print(io, "\\u", string(0xdc00 + (n & 0x3ff); base=16))
            else
                print(io, "\\u", string(n; base=16, pad=4))
            end
        end
    end
    print(io, '"')
    return nothing
end

function write_json(io::IOBuffer, v::Any, indent::Int, level::Int)
    newline(l) = indent > 0 && print(io, '\n', ' '^(indent * l))
    comma = indent > 0 ? "," : ", "
    if v isa Lazy && !v.done
        print(io, "\"(not needed)\"")
        return nothing
    end
    v = resolve(v)
    if v === nothing || v isa Undefined
        print(io, "null")
    elseif v isa Bool
        print(io, v ? "true" : "false")
    elseif v isa Int64
        print(io, string(v))
    elseif v isa Float64
        print(io, float_string(v))
    elseif v isa String
        write_json_string(io, v)
    elseif v isa Vector{Any}
        isempty(v) && return print(io, "[]")
        print(io, '[')
        for (i, x) in enumerate(v)
            i > 1 && print(io, comma)
            newline(level + 1)
            write_json(io, x, indent, level + 1)
        end
        newline(level)
        print(io, ']')
    elseif v isa Obj
        isempty(v) && return print(io, "{}")
        print(io, '{')
        first = true
        for (k, x) in v
            first || print(io, comma)
            first = false
            newline(level + 1)
            write_json_string(io, k)
            print(io, ": ")
            write_json(io, x, indent, level + 1)
        end
        newline(level)
        print(io, '}')
    else
        print(io, "null")
    end
    return nothing
end

"Write JSON in the layout of Python's `json.dumps`."
function json(v::Any; indent::Int=0)
    io = IOBuffer()
    write_json(io, v, indent, 0)
    return String(take!(io))
end

@specialize

"Decode Base64, ignoring whitespace. Gives `nothing` for invalid input."
function base64_decode(s::String)::Union{String,Nothing}
    out = UInt8[]
    buffer = UInt32(0)
    bits = 0
    count = 0
    padding = 0
    for c in codeunits(s)
        if UInt8('A') <= c <= UInt8('Z')
            n = c - UInt8('A')
        elseif UInt8('a') <= c <= UInt8('z')
            n = c - UInt8('a') + 0x1a
        elseif UInt8('0') <= c <= UInt8('9')
            n = c - UInt8('0') + 0x34
        elseif c == UInt8('+')
            n = 0x3e
        elseif c == UInt8('/')
            n = 0x3f
        else
            # Like in Python, other characters are ignored.
            padding += c == UInt8('=')
            continue
        end
        count += 1
        buffer = (buffer << 6) | UInt32(n)
        bits += 6
        if bits >= 8
            bits -= 8
            push!(out, (buffer >> bits) % UInt8)
        end
    end
    count % 4 == 1 && return nothing
    padding < mod(-count, 4) && return nothing
    decoded = String(out)
    return isvalid(decoded) ? decoded : nothing
end

# Dates

const EPOCH = DateTime(1970)

"Parse an ISO 8601 date with any UTC offset, as used by both GitHub and Git."
function parse_date(s::String)::Union{DateTime,Nothing}
    m = match(
        r"^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(?:\.\d+)? ?(?:Z|([+-])(\d\d):?(\d\d))?$",
        s,
    )
    m === nothing && return nothing
    n(i) = (x = m[i]; x === nothing ? 0 : parse(Int, x))
    date = DateTime(n(1), n(2), n(3), n(4), n(5), n(6))
    offset = Minute(60 * n(8) + n(9))
    return m[7] == "-" ? date + offset : date - offset
end

function date_string(d::DateTime)
    pad(x) = lpad(string(x), 2, '0')
    return string(
        lpad(string(year(d)), 4, '0'), "-", pad(month(d)), "-", pad(day(d)), "T",
        pad(hour(d)), ":", pad(minute(d)), ":", pad(second(d)),
    )
end
