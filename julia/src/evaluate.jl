# Evaluation of templates. Types and results follow Python's.

@nospecialize

const FILTERS = [
    "abs", "attr", "batch", "capitalize", "center", "count", "d", "default", "dictsort", "e",
    "escape", "first", "float", "forceescape", "format", "groupby", "indent", "int", "items", "join", "last",
    "length", "list", "lower", "map", "max", "min", "reject", "rejectattr", "replace",
    "reverse", "round", "safe", "select", "selectattr", "slice", "sort", "string",
    "striptags", "sum", "title",
    "tojson", "trim", "truncate", "unique", "upper", "urlencode", "wordcount",
]
const UNSUPPORTED_FILTERS = [
    "filesizeformat", "pprint", "random", "urlize", "wordwrap", "xmlattr",
]
const TESTS = [
    "==", "!=", "<", "<=", ">", ">=",
    "boolean", "defined", "divisibleby", "eq", "equalto", "even", "false", "float", "ge",
    "greaterthan", "gt", "in", "integer", "iterable", "le", "lessthan", "lower", "lt",
    "mapping", "ne", "none", "number", "odd", "sameas", "sequence", "string", "true",
    "undefined", "upper",
]

mutable struct Scopes
    stack::Vector{Dict{String,Any}}
    depth::Int
end

"Values passed to a filter, macro or method."
struct Arguments
    positional::Vector{Any}
    named::Obj
end

"Get an argument by position or name."
function argument(a::Arguments, i::Int, name::String, default::Any=nothing)::Any
    i <= length(a.positional) && return a.positional[i]
    return haskey(a.named, name) ? a.named[name] : default
end

render_error(message::String) = throw(TemplateError(message))

function check_filter(name::String)
    name in UNSUPPORTED_FILTERS && unsupported("the filter '$name'")
    name in FILTERS || render_error("No filter named '$name'.")
    return nothing
end

function render(t::Template, data::Obj)
    globals = Dict{String,Any}()
    for (k, v) in data
        globals[k] = v
    end
    io = IOBuffer()
    execute(io, t.body, Scopes([globals], 0))
    return String(take!(io))
end

function lookup(s::Scopes, name::String)::Any
    for scope in Iterators.reverse(s.stack)
        haskey(scope, name) && return resolve(scope[name])
    end
    name in ("cycler", "dict", "joiner", "namespace", "range") && return GlobalFunction(name)
    return Undefined(name)
end

@specialize
function with_scope(f::F, s::Scopes, scope::Dict{String,Any}) where {F}
    push!(s.stack, scope)
    try
        return f()
    finally
        pop!(s.stack)
    end
end
@nospecialize

function execute(io::IOBuffer, n::Node, s::Scopes)::Nothing
    if n.kind === :body
        for a in n.args
            execute(io, a, s)
        end
    elseif n.kind === :data
        print(io, n.text)
    elseif n.kind === :print
        print(io, to_string(evaluate(n.args[1], s)))
    elseif n.kind === :if
        if truthy(evaluate(n.args[1], s))
            execute(io, n.args[2], s)
        elseif length(n.args) == 3
            execute(io, n.args[3], s)
        end
    elseif n.kind === :for
        execute_for(io, n, s)
    elseif n.kind === :set
        assign(s, n, evaluate(n.args[1], s))
    elseif n.kind === :set_block
        assign(s, n, filtered_block(n, s))
    elseif n.kind === :filter_block
        print(io, to_string(filtered_block(n, s)))
    elseif n.kind === :with
        scope = Dict{String,Any}()
        for (name, a) in zip(n.names, n.args[2:end])
            scope[name] = evaluate(a, s)
        end
        with_scope(() -> execute(io, n.args[1], s), s, scope)
    elseif n.kind === :macro
        defaults = Any[evaluate(a, s) for a in n.args[2:end]]
        s.stack[end][n.text] = Macro(n.text, n.names[2:end], defaults, n.args[1])
    end
    return nothing
end

function capture(n::Node, s::Scopes)
    io = IOBuffer()
    with_scope(() -> execute(io, n, s), s, Dict{String,Any}())
    return String(take!(io))
end

"Render the body of a `set` or `filter` block and apply its filters."
function filtered_block(n::Node, s::Scopes)::Any
    return apply_chain(n.args[1], capture(n.args[2], s), s)
end

function apply_chain(f::Node, input::Any, s::Scopes)::Any
    f.kind === :filter || return input
    inner = apply_chain(f.args[1], input, s)
    return apply_filter(f.text, inner, arguments(f, s), s)
end

function assign(s::Scopes, n::Node, value::Any)
    if !isempty(n.text)
        target = lookup(s, n.names[1])
        target isa Namespace ||
            render_error("cannot assign attribute on non-namespace object")
        target.values[n.text] = value
    else
        bind!(s.stack[end], n.names, value)
    end
    return nothing
end

function bind!(scope::Dict{String,Any}, names::Vector{String}, value::Any)
    if length(names) == 1
        scope[names[1]] = value
        return nothing
    end
    items = iterate_value(value)
    length(items) == length(names) ||
        render_error("expected $(length(names)) values to unpack, got $(length(items))")
    for (name, item) in zip(names, items)
        scope[name] = item
    end
    return nothing
end

struct LoopCycle
    index::Int
end

"The `changed` method of a loop, with the arguments of the last call."
mutable struct LoopChanged
    last::Union{Vector{Any},Nothing}
end

mutable struct Joiner
    separator::String
    used::Bool
end

mutable struct Cycler
    items::Vector{Any}
    index::Int
end

function execute_for(io::IOBuffer, n::Node, s::Scopes)
    items = Any[]
    for item in iterate_value(evaluate(n.args[1], s))
        scope = Dict{String,Any}()
        bind!(scope, n.names, item)
        keep = with_scope(() -> truthy(evaluate(n.args[2], s)), s, scope)
        keep && push!(items, item)
    end
    count = length(items)
    if count == 0
        with_scope(() -> execute(io, n.args[4], s), s, Dict{String,Any}())
        return nothing
    end
    changed = LoopChanged(nothing)
    for (i, item) in enumerate(items)
        loop = Obj()
        loop["index"], loop["index0"] = i, i - 1
        loop["revindex"], loop["revindex0"] = count - i + 1, count - i
        loop["first"], loop["last"] = i == 1, i == count
        loop["length"] = count
        loop["depth"], loop["depth0"] = 1, 0
        loop["previtem"] = i == 1 ? Undefined("previtem") : items[i - 1]
        loop["nextitem"] = i == count ? Undefined("nextitem") : items[i + 1]
        loop["cycle"] = LoopCycle(i)
        loop["changed"] = changed
        scope = Dict{String,Any}("loop" => loop)
        bind!(scope, n.names, item)
        with_scope(() -> execute(io, n.args[3], s), s, scope)
    end
    return nothing
end

function evaluate(n::Node, s::Scopes)::Any
    k = n.kind
    k === :literal && return n.value
    k === :name && return lookup(s, n.text)
    k === :missing && return Undefined("the inline if-expression")
    k === :attr && return get_attribute(evaluate(n.args[1], s), n.text)
    k === :item && return get_item(evaluate(n.args[1], s), evaluate(n.args[2], s))
    k === :tuple && return TemplateTuple(Any[evaluate(a, s) for a in n.args])
    k === :list && return Any[evaluate(a, s) for a in n.args]
    k === :not && return !truthy(evaluate(n.args[1], s))
    k === :filter &&
        return apply_filter(n.text, evaluate(n.args[1], s), arguments(n, s), s)
    k === :test && return apply_test(
        n.text, evaluate(n.args[1], s), Any[evaluate(a, s) for a in n.args[2:end]]
    )
    k === :binary &&
        return binary(n.text, evaluate(n.args[1], s), evaluate(n.args[2], s))
    if k === :conditional
        return evaluate(truthy(evaluate(n.args[1], s)) ? n.args[2] : n.args[3], s)
    elseif k === :or || k === :and
        left = evaluate(n.args[1], s)
        return truthy(left) == (k === :or) ? left : evaluate(n.args[2], s)
    elseif k === :compare
        left = evaluate(n.args[1], s)
        for (i, op) in enumerate(n.names)
            right = evaluate(n.args[i + 1], s)
            compare(op, left, right) || return false
            left = right
        end
        return true
    elseif k === :unary
        v = number(evaluate(n.args[1], s), n.text)
        n.text == "+" && return v
        return v isa Int64 ? -v : v isa Float64 ? -v : nothing
    elseif k === :dict
        o = Obj()
        for i in 1:2:length(n.args)
            o[to_string(evaluate(n.args[i], s))] = evaluate(n.args[i + 1], s)
        end
        return o
    elseif k === :slice
        bounds = Any[evaluate(a, s) for a in n.args[2:4]]
        return slice(evaluate(n.args[1], s), bounds)
    elseif k === :call
        return call(evaluate(n.args[1], s), arguments(n, s), s)
    end
    render_error("invalid expression")
end

"Evaluate the arguments of a call or filter, which follow the first child."
function arguments(n::Node, s::Scopes)
    positional, named = Any[], Obj()
    count = length(n.args) - 1 - length(n.names)
    for i in 1:(length(n.args) - 1)
        value = evaluate(n.args[i + 1], s)
        i <= count ? push!(positional, value) : (named[n.names[i - count]] = value)
    end
    return Arguments(positional, named)
end

# Values

function truthy(v::Any)::Bool
    v = resolve(v)
    v isa Bool && return v
    (v === nothing || v isa Undefined) && return false
    v isa Int64 && return v != 0
    v isa Float64 && return v != 0
    v isa String && return !isempty(v)
    v isa Vector{Any} && return !isempty(v)
    v isa TemplateTuple && return !isempty(v.items)
    v isa Obj && return !isempty(v)
    return true
end

function to_string(v::Any)::String
    v = resolve(v)
    v isa String && return v
    v isa Undefined && return ""
    return representation(v)
end

join_strings(items::Vector{String}, separator::String) = join(items, separator)

"Format a value like Python's `repr`."
function representation(v::Any)::String
    v = resolve(v)
    v === nothing && return "None"
    v isa Bool && return v ? "True" : "False"
    v isa Int64 && return string(v)
    v isa Float64 && return float_string(v)
    v isa String && return quoted(v)
    v isa Undefined && return "Undefined"
    v isa Vector{Any} &&
        return "[" * join_strings(String[representation(x) for x in v], ", ") * "]"
    if v isa TemplateTuple
        items = String[representation(x) for x in v.items]
        return "(" * join_strings(items, ", ") * (length(items) == 1 ? ",)" : ")")
    end
    if v isa Obj
        items = String[quoted(k) * ": " * representation(x) for (k, x) in v]
        return "{" * join_strings(items, ", ") * "}"
    end
    unsupported("the text of a function or namespace")
end

function quoted(s::String)
    q = occursin('\'', s) && !occursin('"', s) ? '"' : '\''
    io = IOBuffer()
    print(io, q)
    for c in s
        if c == q || c == '\\'
            print(io, '\\', c)
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif c < ' ' || c == '\x7f'
            print(io, "\\x", string(UInt32(c); base=16, pad=2))
        else
            print(io, c)
        end
    end
    print(io, q)
    return String(take!(io))
end

characters(s::String) = Any[string(c) for c in s]

function iterate_value(v::Any)::Vector{Any}
    v = resolve(v)
    v isa Vector{Any} && return v
    v isa TemplateTuple && return v.items
    v isa Undefined && return Any[]
    v isa Obj && return Any[k for k in keys(v)]
    v isa String && return characters(v)
    render_error("$(type_name(v)) object is not iterable")
end

function type_name(v::Any)::String
    v === nothing && return "'NoneType'"
    v isa Bool && return "'bool'"
    v isa Int64 && return "'int'"
    v isa Float64 && return "'float'"
    v isa String && return "'str'"
    v isa Vector{Any} && return "'list'"
    v isa TemplateTuple && return "'tuple'"
    v isa Obj && return "'dict'"
    v isa Undefined && render_error("'$(v.name)' is undefined")
    return "'object'"
end

function number(v::Any, op::String)::Union{Int64,Float64}
    v isa Bool && return Int64(v)
    v isa Int64 && return v
    v isa Float64 && return v
    render_error("unsupported operand type for $op: $(type_name(v))")
end

is_number(v::Any) = v isa Int64 || v isa Float64 || v isa Bool

function equal(a::Any, b::Any)::Bool
    a, b = resolve(a), resolve(b)
    if is_number(a) && is_number(b)
        return number_compare(number(a, "=="), number(b, "==")) == 0
    end
    a === nothing && return b === nothing
    a isa String && return b isa String && a == b
    a isa Undefined && return b isa Undefined
    if a isa Vector{Any} || a isa TemplateTuple
        (a isa Vector{Any} ? b isa Vector{Any} : b isa TemplateTuple) || return false
        x, y = iterate_value(a), iterate_value(b)
        length(x) == length(y) || return false
        for i in eachindex(x)
            equal(x[i], y[i]) || return false
        end
        return true
    end
    if a isa Obj && b isa Obj
        length(a) == length(b) || return false
        for (k, v) in a
            haskey(b, k) && equal(v, b[k]) || return false
        end
        return true
    end
    return false
end

function number_compare(a::Union{Int64,Float64}, b::Union{Int64,Float64})::Int
    if a isa Int64
        b isa Int64 && return cmp(a, b)
        return cmp(Float64(a), b)
    end
    return cmp(a, b isa Int64 ? Float64(b) : b)
end

"Compare two values, giving a negative number, zero or a positive number."
function order(a::Any, b::Any, op::String)::Int
    a, b = resolve(a), resolve(b)
    is_number(a) && is_number(b) &&
        return number_compare(number(a, op), number(b, op))
    a isa String && b isa String && return cmp(a, b)
    if (a isa Vector{Any} && b isa Vector{Any}) ||
       (a isa TemplateTuple && b isa TemplateTuple)
        x, y = iterate_value(a), iterate_value(b)
        for i in 1:min(length(x), length(y))
            equal(x[i], y[i]) || return order(x[i], y[i], op)
        end
        return cmp(length(x), length(y))
    end
    render_error(
        "'$op' not supported between instances of $(type_name(a)) and $(type_name(b))"
    )
end

function contains(container::Any, v::Any)::Bool
    container = resolve(container)
    if container isa String
        v isa String && return occursin(v, container)
        render_error("'in <string>' requires string as left operand, not $(type_name(v))")
    end
    container isa Obj && return v isa String && haskey(container, v)
    for item in iterate_value(container)
        equal(item, v) && return true
    end
    return false
end

function compare(op::String, a::Any, b::Any)::Bool
    op == "==" && return equal(a, b)
    op == "!=" && return !equal(a, b)
    op == "in" && return contains(b, a)
    op == "not in" && return !contains(b, a)
    c = order(a, b, op)
    op == "<" && return c < 0
    op == "<=" && return c <= 0
    op == ">" && return c > 0
    return c >= 0
end

function binary(op::String, a::Any, b::Any)::Any
    op == "~" && return to_string(a) * to_string(b)
    if op == "+"
        a isa String && b isa String && return a * b
        a isa Vector{Any} && b isa Vector{Any} && return append!(copy(a), b)
        a isa TemplateTuple && b isa TemplateTuple &&
            return TemplateTuple(append!(copy(a.items), b.items))
    elseif op == "*"
        a isa String && b isa Int64 && return repeat(a, max(b, 0))
        a isa Int64 && b isa String && return repeat(b, max(a, 0))
    elseif op == "%" && a isa String
        return percent_format(a, b isa TemplateTuple ? b.items : Any[b])
    end
    x, y = number(a, op), number(b, op)
    if x isa Int64 && y isa Int64
        op in ("/", "//", "%") && y == 0 && render_error("division by zero")
        op == "+" && return x + y
        op == "-" && return x - y
        op == "*" && return x * y
        op == "//" && return fld(x, y)
        op == "%" && return mod(x, y)
        op == "**" && y >= 0 && return x^y
    end
    p, q = Float64(x), Float64(y)
    op in ("/", "//", "%") && q == 0 && render_error("float division by zero")
    op == "+" && return p + q
    op == "-" && return p - q
    op == "*" && return p * q
    op == "/" && return p / q
    op == "//" && return fld(p, q)
    op == "%" && return mod(p, q)
    return p^q
end

"Fill in the placeholders of Python's `str.format`, without format specifications."
function brace_format(format::String, a::Arguments)
    io = IOBuffer()
    used = 0
    pos = 1
    for m in eachmatch(r"\{\{|\}\}|\{([^{}]*)\}", format)
        print(io, SubString(format, pos, prevind(format, m.offset)))
        pos = m.offset + ncodeunits(m.match)
        field = m[1]
        if field === nothing
            print(io, first(m.match))
            continue
        end
        occursin(r"^\w*$", field) || unsupported("the format '{$field}'")
        key = String(field)
        index = tryparse(Int, key)
        if isempty(key) || index !== nothing
            used += 1
            i = index === nothing ? used : index + 1
            i <= length(a.positional) || render_error("Replacement index out of range")
            print(io, to_string(a.positional[i]))
        else
            haskey(a.named, key) || render_error("'$key' is missing for the format")
            print(io, to_string(a.named[key]))
        end
    end
    print(io, SubString(format, pos))
    return String(take!(io))
end

"Format with `%s`, `%d` and `%f`, which may have flags, a width and a precision."
function percent_format(format::String, values::Vector{Any})
    io = IOBuffer()
    used = 0
    pos = 1
    for m in eachmatch(r"%([-+0]*)(\d*)(?:\.(\d+))?([a-zA-Z%])", format)
        print(io, SubString(format, pos, prevind(format, m.offset)))
        pos = m.offset + ncodeunits(m.match)
        flags, width = something(m[1]), something(m[2])
        precision = m[3]
        kind = m[4]
        if kind == "%"
            print(io, '%')
            continue
        end
        used += 1
        used <= length(values) || render_error("not enough arguments for format string")
        v = resolve(values[used])
        if kind == "s"
            s = to_string(v)
            precision === nothing || (s = String(first(s, parse(Int, precision))))
        elseif kind == "d"
            x = number(v, "%d")
            s = x isa Int64 ? string(x) : fixed(trunc(x), 0)
        elseif kind == "f"
            digits = precision === nothing ? 6 : parse(Int, precision)
            s = fixed(Float64(number(v, "%f")), digits)
        else
            unsupported("the '%$kind' format")
        end
        sign = ""
        if kind != "s"
            startswith(s, '-') && ((sign, s) = ("-", String(chop(s; head=1, tail=0))))
            isempty(sign) && '+' in flags && (sign = "+")
        end
        fill = max((isempty(width) ? 0 : parse(Int, width)) - length(sign) - length(s), 0)
        if '-' in flags
            print(io, sign, s, " "^fill)
        elseif '0' in flags && kind != "s"
            print(io, sign, "0"^fill, s)
        else
            print(io, " "^fill, sign, s)
        end
    end
    used == length(values) ||
        render_error("not all arguments converted during string formatting")
    print(io, SubString(format, pos))
    return String(take!(io))
end

const STRING_METHODS = [
    "capitalize", "casefold", "count", "endswith", "find", "format", "isdigit", "join",
    "lower", "lstrip",
    "partition", "removeprefix", "removesuffix", "replace", "rsplit", "rstrip", "split",
    "splitlines", "startswith", "strip", "title", "upper",
]
const UNSUPPORTED_STRING_METHODS = [
    "center", "encode", "expandtabs", "format_map", "index", "isalnum", "isalpha",
    "isascii", "isdecimal", "isidentifier", "islower", "isnumeric", "isprintable",
    "isspace", "istitle", "isupper", "ljust", "maketrans", "rfind", "rindex", "rjust",
    "rpartition", "swapcase", "translate", "zfill",
]
const LIST_METHODS = ["append", "count", "extend", "index", "insert", "pop", "reverse"]
const DICT_METHODS = ["get", "items", "keys", "update", "values"]

function get_attribute(v::Any, name::String)::Any
    if v isa Obj
        # Methods of dictionaries win over keys when accessed as attributes.
        name in DICT_METHODS && return Method(v, name)
        return haskey(v, name) ? resolve(v[name]) : missing_attribute(v, name)
    elseif v isa Namespace
        return haskey(v.values, name) ? resolve(v.values[name]) : Undefined(name)
    elseif v isa Undefined
        render_error("'$(v.name)' is undefined")
    elseif v isa String && name in STRING_METHODS
        return Method(v, name)
    elseif v isa String && name in UNSUPPORTED_STRING_METHODS
        unsupported("the string method '$name'")
    elseif v isa Cycler
        name == "current" && return v.items[v.index]
        name in ("next", "reset") && return Method(v, name)
    elseif v isa Vector{Any} && name in LIST_METHODS
        return Method(v, name)
    elseif v isa TemplateTuple && length(v.items) == 2 && name in ("grouper", "list")
        # The groups made by the `groupby` filter.
        return v.items[name == "grouper" ? 1 : 2]
    end
    return missing_attribute(v, name)
end

missing_attribute(v::Any, name::String) =
    Undefined("$(strip(type_name(v), '\'')) object' has no attribute '$name")

function get_item(v::Any, key::Any)::Any
    v isa Undefined && render_error("'$(v.name)' is undefined")
    if key isa Int64 && (v isa Vector{Any} || v isa TemplateTuple || v isa String)
        items = iterate_value(v)
        i = key < 0 ? length(items) + key + 1 : key + 1
        return 1 <= i <= length(items) ? resolve(items[i]) : Undefined(string(key))
    end
    key isa String || return Undefined(to_string(key))
    if v isa Obj && haskey(v, key)
        return resolve(v[key])
    end
    return get_attribute(v, key)
end

function slice(v::Any, bounds::Vector{Any})::Any
    for b in bounds
        (b === nothing || b isa Int64) || render_error("slice indices must be integers")
    end
    items = iterate_value(v)
    n = length(items)
    step = (b = bounds[3]; b isa Int64 ? b : 1)
    step == 0 && render_error("slice step cannot be zero")
    function position(b::Any, default::Int)::Int
        b isa Int64 || return default
        b = b < 0 ? b + n : b
        return step > 0 ? clamp(b, 0, n) : clamp(b, -1, n - 1)
    end
    start = position(bounds[1], step > 0 ? 0 : n - 1)
    stop = position(bounds[2], step > 0 ? n : -1)
    out = Any[]
    i = start
    while step > 0 ? i < stop : i > stop
        push!(out, items[i + 1])
        i += step
    end
    v isa String && return join_strings(String[to_string(x) for x in out], "")
    return v isa TemplateTuple ? TemplateTuple(out) : out
end

# Calls

function call(f::Any, a::Arguments, s::Scopes)::Any
    f isa Macro && return call_macro(f, a, s)
    f isa Method && return call_method(f.object, f.name, a)
    if f isa LoopCycle
        isempty(a.positional) && render_error("no items for cycling given")
        return a.positional[mod1(f.index, length(a.positional))]
    elseif f isa LoopChanged
        last = f.last
        last !== nothing && equal(last, a.positional) && return false
        f.last = a.positional
        return true
    elseif f isa Joiner
        f.used && return f.separator
        f.used = true
        return ""
    elseif f isa GlobalFunction
        f.name == "range" && return make_range(a)
        f.name == "joiner" && return Joiner(string_argument(a, 1, "sep", ", "), false)
        if f.name == "cycler"
            isempty(a.positional) && render_error("at least one item has to be provided")
            return Cycler(a.positional, 1)
        end
        values = Obj()
        for p in a.positional, (k, v) in (p isa Obj ? p : Obj())
            values[k] = v
        end
        for (k, v) in a.named
            values[k] = v
        end
        return f.name == "namespace" ? Namespace(values) : values
    end
    render_error("$(type_name(f)) object is not callable")
end

function make_range(a::Arguments)
    n = Int[(x = number(v, "range"); x isa Int64 ? x : 0) for v in a.positional]
    1 <= length(n) <= 3 || render_error("range expected 1 to 3 arguments")
    start = length(n) == 1 ? 0 : n[1]
    stop = length(n) == 1 ? n[1] : n[2]
    step = length(n) == 3 ? n[3] : 1
    step == 0 && render_error("range() arg 3 must not be zero")
    length(start:step:(stop - sign(step))) > 100_000 && render_error("range too long")
    return Any[i for i in start:step:(stop - sign(step))]
end

function call_macro(m::Macro, a::Arguments, s::Scopes)
    scope = Dict{String,Any}()
    required = length(m.params) - length(m.defaults)
    length(a.positional) <= length(m.params) || render_error(
        "macro '$(m.name)' takes not more than $(length(m.params)) argument(s)"
    )
    for (i, name) in enumerate(m.params)
        default = i > required ? m.defaults[i - required] : Undefined(name)
        scope[name] = argument(a, i, name, default)
    end
    s.depth += 1
    s.depth > 100 && render_error("macros are nested too deeply")
    # Macros see global variables, but not those of their caller.
    inner = Scopes([s.stack[1], scope], s.depth)
    io = IOBuffer()
    execute(io, m.body, inner)
    s.depth -= 1
    return String(take!(io))
end

function string_argument(a::Arguments, i::Int, name::String, default::String)::String
    v = argument(a, i, name)
    v === nothing && return default
    v isa String && return v
    render_error("expected a string for '$name', got $(type_name(v))")
end

function int_argument(a::Arguments, i::Int, name::String, default::Int)::Int
    v = argument(a, i, name)
    v === nothing && return default
    x = number(v, name)
    return x isa Int64 ? x : trunc(Int64, x)
end

function call_method(v::Any, name::String, a::Arguments)::Any
    v isa String && return string_method(v, name, a)
    v isa Vector{Any} && return list_method(v, name, a)
    v isa Obj && return dict_method(v, name, a)
    if v isa Cycler
        item = v.items[v.index]
        v.index = name == "reset" ? 1 : mod1(v.index + 1, length(v.items))
        return name == "reset" ? nothing : item
    end
    render_error("cannot call '$name'")
end

strings(items::Vector{SubString{String}}) = Any[String(x) for x in items]

function strip_characters(s::String, characters::String, left::Bool, right::Bool)
    drop(c::Char) = isempty(characters) ? isspace(c) : c in characters
    left && (s = String(lstrip(drop, s)))
    right && (s = String(rstrip(drop, s)))
    return s
end

function has_affix(s::String, v::Any, at_start::Bool)::Bool
    for x in (v isa String ? Any[v] : iterate_value(v))
        x isa String || render_error("expected a string, got $(type_name(x))")
        (at_start ? startswith(s, x) : endswith(s, x)) && return true
    end
    return false
end

function split_string(s::String, separator::String, limit::Int, from_right::Bool)
    n = limit < 0 ? 0 : limit + 1
    if isempty(separator)
        s = strip_characters(s, "", !from_right || n == 0, from_right || n == 0)
        isempty(strip(s)) && return Any[]
        n == 0 && return strings(split(s))
        from_right && unsupported("rsplit without a separator")
        return strings(split(s, r"\s+"; limit=n))
    end
    from_right && n > 0 && return strings(rsplit(s, separator; limit=n))
    return strings(split(s, separator; limit=n))
end

capitalized(s::String) = uppercase(first(s, 1)) * lowercase(chop(s; head=1, tail=0))

function string_method(s::String, name::String, a::Arguments)::Any
    name == "lower" && return lowercase(s)
    name == "casefold" && return replace(lowercase(s), "ß" => "ss")
    name == "upper" && return uppercase(s)
    name == "capitalize" && return String(capitalized(s))
    name == "title" && return title_case(s, false)
    name == "format" && return brace_format(s, a)
    name == "splitlines" && return split_lines(s)
    name == "isdigit" && return !isempty(s) && all(isdigit, s)
    name == "strip" &&
        return strip_characters(s, string_argument(a, 1, "chars", ""), true, true)
    name == "lstrip" &&
        return strip_characters(s, string_argument(a, 1, "chars", ""), true, false)
    name == "rstrip" &&
        return strip_characters(s, string_argument(a, 1, "chars", ""), false, true)
    name == "startswith" && return has_affix(s, argument(a, 1, "prefix"), true)
    name == "endswith" && return has_affix(s, argument(a, 1, "suffix"), false)
    if name == "split" || name == "rsplit"
        separator = string_argument(a, 1, "sep", "")
        return split_string(
            s, separator, int_argument(a, 2, "maxsplit", -1), name == "rsplit"
        )
    elseif name == "replace"
        old = string_argument(a, 1, "old", "")
        return replace_string(
            s, old, string_argument(a, 2, "new", ""), int_argument(a, 3, "count", -1)
        )
    elseif name == "join"
        items = iterate_value(argument(a, 1, "iterable"))
        return join_strings(String[to_string(x) for x in items], s)
    end
    arg = string_argument(a, 1, "sub", "")
    if name == "removeprefix"
        return String(chopprefix(s, arg))
    elseif name == "removesuffix"
        return String(chopsuffix(s, arg))
    elseif name == "count"
        return count(arg, s)
    elseif name == "find"
        r = findfirst(arg, s)
        return r === nothing ? -1 : length(s, 1, first(r)) - 1
    elseif name == "partition"
        r = findfirst(arg, s)
        r === nothing && return TemplateTuple(Any[s, "", ""])
        before = String(SubString(s, 1, prevind(s, first(r))))
        return TemplateTuple(Any[before, arg, String(SubString(s, nextind(s, last(r))))])
    end
    render_error("no method '$name' on strings")
end

function replace_string(s::String, old::String, new::String, limit::Int)
    limit == 0 && return s
    return limit < 0 ? replace(s, old => new) : replace(s, old => new; count=limit)
end

function split_lines(s::String)
    isempty(s) && return Any[]
    lines = strings(split(replace(s, "\r\n" => "\n", "\r" => "\n"), "\n"))
    endswith(s, '\n') && pop!(lines)
    return lines
end

"Capitalize words. The filter only splits at some characters, the method at any symbol."
function title_case(s::String, filter::Bool)
    io = IOBuffer()
    start = true
    for c in s
        print(io, start ? uppercase(c) : lowercase(c))
        start = filter ? (isspace(c) || c in "-({[<") : !isletter(c)
    end
    return String(take!(io))
end

function list_method(v::Vector{Any}, name::String, a::Arguments)::Any
    if name == "append"
        push!(v, argument(a, 1, "object"))
    elseif name == "extend"
        append!(v, iterate_value(argument(a, 1, "iterable")))
    elseif name == "insert"
        insert!(v, clamp(int_argument(a, 1, "index", 0), 0, length(v)) + 1,
                argument(a, 2, "object"))
    elseif name == "reverse"
        reverse!(v)
    elseif name == "pop"
        isempty(v) && render_error("pop from empty list")
        i = int_argument(a, 1, "index", -1)
        i = i < 0 ? length(v) + i + 1 : i + 1
        1 <= i <= length(v) || render_error("pop index out of range")
        x = v[i]
        deleteat!(v, i)
        return x
    else
        x = argument(a, 1, "value")
        matches = Int[]
        for (i, y) in enumerate(v)
            equal(y, x) && push!(matches, i)
        end
        name == "count" && return length(matches)
        isempty(matches) && render_error("value is not in list")
        return matches[1] - 1
    end
    return nothing
end

pairs_of(v::Obj) = Any[TemplateTuple(Any[k, x]) for (k, x) in v]

function dict_method(v::Obj, name::String, a::Arguments)::Any
    name == "items" && return pairs_of(v)
    name == "keys" && return Any[k for k in keys(v)]
    name == "values" && return Any[resolve(x) for (_, x) in v]
    if name == "get"
        key = argument(a, 1, "key")
        key isa String && haskey(v, key) && return resolve(v[key])
        return argument(a, 2, "default")
    end
    other = argument(a, 1, "other")
    other isa Obj && for (k, x) in other
        v[k] = x
    end
    for (k, x) in a.named
        v[k] = x
    end
    return nothing
end

# Filters and tests

"Get a possibly dotted attribute, as used by filters such as `map` and `sort`."
function attribute_path(v::Any, path::Any)::Any
    path isa Int64 && return get_item(v, path)
    path === nothing && return v
    for part in eachsplit(to_string(path), '.')
        key = String(part)
        index = tryparse(Int64, key)
        v = index === nothing ? get_item(v, key) : get_item(v, index)
    end
    return v
end

fold_case(v::Any)::Any = (v = resolve(v); v isa String ? lowercase(v) : v)

"Sort by keys, keeping the order of equal ones."
function sort_by(items::Vector{Any}, keys::Vector{Any}, reversed::Bool)
    indices = Int[]
    for i in eachindex(items)
        pos = length(indices)
        while pos > 0
            c = order(keys[i], keys[indices[pos]], "<")
            (reversed ? c > 0 : c < 0) || break
            pos -= 1
        end
        insert!(indices, pos + 1, i)
    end
    return Any[items[i] for i in indices]
end

function sort_filter(items::Vector{Any}, a::Arguments, first::Int)
    attribute = argument(a, first + 2, "attribute")
    sensitive = truthy(argument(a, first + 1, "case_sensitive", false))
    attributes = attribute === nothing ? Any[nothing] :
                 Any[String(x) for x in eachsplit(to_string(attribute), ',')]
    sort_keys = Any[]
    for item in items
        key = Any[attribute_path(item, x) for x in attributes]
        push!(sort_keys, sensitive ? key : Any[fold_case(x) for x in key])
    end
    return sort_by(items, sort_keys, truthy(argument(a, first, "reverse", false)))
end

function join_filter(v::Any, a::Arguments)
    items = iterate_value(v)
    attribute = argument(a, 2, "attribute")
    separator = to_string(argument(a, 1, "d", ""))
    return join_strings(
        String[to_string(attribute_path(x, attribute)) for x in items], separator
    )
end

function extreme(v::Any, a::Arguments, sign::Int)::Any
    items = iterate_value(v)
    isempty(items) && return Undefined("No aggregated item, sequence was empty.")
    attribute = argument(a, 2, "attribute")
    sensitive = truthy(argument(a, 1, "case_sensitive", false))
    key(x) = (k = attribute_path(x, attribute); sensitive ? k : fold_case(k))
    best = items[1]
    for x in items
        sign * order(key(x), key(best), "<") > 0 && (best = x)
    end
    return resolve(best)
end

function html_escape(s::String)
    return replace(
        s, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "'" => "&#39;", "\"" => "&#34;"
    )
end

function strip_tags(s::String)
    s = replace(replace(s, r"<!--.*?-->"s => ""), r"<.*?>"s => "")
    s = join_strings(String[String(x) for x in split(s)], " ")
    return replace(
        s, "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&#39;" => "'",
        "&#34;" => "\"", "&nbsp;" => "\u00a0", "&amp;" => "&",
    )
end

function truncate_filter(s::String, a::Arguments)
    limit = int_argument(a, 1, "length", 255)
    ending = string_argument(a, 3, "end", "...")
    leeway = int_argument(a, 4, "leeway", 5)
    length(s) <= limit + leeway && return s
    cut = String(first(s, limit - length(ending)))
    if !truthy(argument(a, 2, "killwords", false))
        cut = String(first(rsplit(cut, " "; limit=2)))
    end
    return cut * ending
end

function indent_filter(s::String, a::Arguments)
    width = argument(a, 1, "width", 4)
    prefix = width isa String ? width : " "^int_argument(a, 1, "width", 4)
    indent_first = truthy(argument(a, 2, "first", false))
    blank = truthy(argument(a, 3, "blank", false))
    lines = split(s, '\n')
    io = IOBuffer()
    for (i, line) in enumerate(lines)
        i > 1 && print(io, '\n')
        i == 1 ? (indent_first && print(io, prefix)) :
        ((blank || !isempty(line)) && print(io, prefix))
        print(io, line)
    end
    return String(take!(io))
end

function round_filter(v::Any, a::Arguments)
    x = Float64(number(v, "round"))
    scale = 10.0^int_argument(a, 1, "precision", 0)
    method = string_argument(a, 2, "method", "common")
    method == "ceil" && return ceil(x * scale) / scale
    method == "floor" && return floor(x * scale) / scale
    return round(x * scale) / scale
end

"Whether `select`, `reject` and their variants for attributes match an item."
function selects(item::Any, a::Arguments, attribute::Bool)::Bool
    skip = attribute ? 1 : 0
    attribute && (item = attribute_path(item, argument(a, 1, "attribute")))
    length(a.positional) <= skip && return truthy(item)
    test = to_string(a.positional[skip + 1])
    test in TESTS || render_error("No test named '$test'.")
    return apply_test(test, item, a.positional[(skip + 2):end])
end

function map_filter(v::Any, a::Arguments, s::Scopes)
    out = Any[]
    for item in iterate_value(v)
        if haskey(a.named, "attribute")
            x = attribute_path(item, a.named["attribute"])
            if x isa Undefined && haskey(a.named, "default")
                x = a.named["default"]
            end
        else
            isempty(a.positional) && render_error("map requires a filter argument")
            name = to_string(a.positional[1])
            check_filter(name)
            x = apply_filter(name, resolve(item), Arguments(a.positional[2:end], a.named), s)
        end
        push!(out, x)
    end
    return out
end

function groupby_filter(v::Any, a::Arguments)
    items = iterate_value(v)
    attribute = argument(a, 1, "attribute")
    default = argument(a, 2, "default")
    sensitive = truthy(argument(a, 3, "case_sensitive", false))
    function key(x::Any)::Any
        k = attribute_path(x, attribute)
        return k isa Undefined && default !== nothing ? default : k
    end
    folded(x::Any)::Any = sensitive ? key(x) : fold_case(key(x))
    out = Any[]
    current = Any[]
    last_key = nothing
    for x in sort_by(items, Any[folded(x) for x in items], false)
        if isempty(current) || !equal(folded(x), last_key)
            current = Any[]
            push!(out, TemplateTuple(Any[key(x), current]))
            last_key = folded(x)
        end
        push!(current, x)
    end
    return out
end

function batch_filter(items::Vector{Any}, a::Arguments)
    size = int_argument(a, 1, "linecount", 0)
    size > 0 || render_error("batch needs a positive number")
    filler = argument(a, 2, "fill_with")
    out = Any[]
    for i in 1:size:length(items)
        row = items[i:min(i + size - 1, end)]
        while filler !== nothing && length(row) < size
            push!(row, filler)
        end
        push!(out, row)
    end
    return out
end

function slice_filter(items::Vector{Any}, a::Arguments)
    count = int_argument(a, 1, "slices", 0)
    count > 0 || render_error("slice needs a positive number")
    filler = argument(a, 2, "fill_with")
    size, longer = divrem(length(items), count)
    out = Any[]
    pos = 0
    for i in 1:count
        stop = pos + size + (i <= longer ? 1 : 0)
        part = items[(pos + 1):stop]
        filler !== nothing && i > longer && push!(part, filler)
        push!(out, part)
        pos = stop
    end
    return out
end

function length_of(v::Any)::Int
    v isa String && return length(v)
    v isa Undefined && return 0
    return length(iterate_value(v))
end

function to_int(v::Any, default::Any)::Any
    v isa Bool && return Int64(v)
    v isa Int64 && return v
    v isa Float64 && return isfinite(v) ? trunc(Int64, v) : default
    if v isa String
        i = tryparse(Int64, strip(v))
        i === nothing || return i
        f = tryparse(Float64, strip(v))
        f === nothing || return trunc(Int64, f)
    end
    return default
end

function to_float(v::Any, default::Any)::Any
    is_number(v) && return Float64(number(v, "float"))
    v isa String || return default
    f = tryparse(Float64, strip(v))
    return f === nothing ? default : f
end

function unique_filter(v::Any, a::Arguments)
    sensitive = truthy(argument(a, 1, "case_sensitive", false))
    attribute = argument(a, 2, "attribute")
    seen, out = Any[], Any[]
    for x in iterate_value(v)
        key = attribute_path(x, attribute)
        sensitive || (key = fold_case(key))
        contains(seen, key) && continue
        push!(seen, key)
        push!(out, x)
    end
    return out
end

function sum_filter(v::Any, a::Arguments)::Any
    total = argument(a, 2, "start", 0)
    for x in iterate_value(v)
        total = binary("+", total, attribute_path(x, argument(a, 1, "attribute")))
    end
    return total
end

function apply_filter(name::String, v::Any, a::Arguments, s::Scopes)::Any
    # Filters on values
    if name == "default" || name == "d"
        absent = v isa Undefined || (truthy(argument(a, 2, "boolean", false)) && !truthy(v))
        return absent ? argument(a, 1, "default_value", "") : v
    end
    name in ("length", "count") && return length_of(v)
    name == "string" && return to_string(v)
    name == "int" && return to_int(v, argument(a, 1, "default", 0))
    name == "float" && return to_float(v, argument(a, 1, "default", 0.0))
    name == "tojson" && return replace(
        json(v; indent=int_argument(a, 1, "indent", 0)),
        "<" => "\\u003c", ">" => "\\u003e", "&" => "\\u0026", "'" => "\\u0027",
    )
    name == "round" && return round_filter(v, a)
    if name == "abs"
        x = number(v, "abs")
        return x isa Int64 ? abs(x) : abs(x)
    end
    name == "attr" && return get_attribute(v, string_argument(a, 1, "name", ""))
    # Filters on strings
    if name in ("trim", "lower", "upper", "title", "capitalize", "replace", "escape", "e",
                "safe", "truncate", "indent", "urlencode", "center", "wordcount",
                "forceescape", "format", "striptags")
        return string_filter(name, to_string(v), a)
    end
    # Filters on sequences
    name == "join" && return join_filter(v, a)
    name == "map" && return map_filter(v, a, s)
    name == "sort" && return sort_filter(iterate_value(v), a, 1)
    name == "unique" && return unique_filter(v, a)
    name == "groupby" && return groupby_filter(v, a)
    name == "max" && return extreme(v, a, 1)
    name == "min" && return extreme(v, a, -1)
    name == "sum" && return sum_filter(v, a)
    name == "batch" && return batch_filter(iterate_value(v), a)
    name == "slice" && return slice_filter(iterate_value(v), a)
    if name == "items"
        v isa Undefined && return Any[]
        v isa Obj && return pairs_of(v)
        render_error("Can only get item pairs from a mapping.")
    elseif name == "dictsort"
        v isa Obj || render_error("dictsort needs a mapping")
        items = pairs_of(v)
        i = string_argument(a, 2, "by", "key") == "value" ? 1 : 0
        sort_keys = Any[fold_case(get_item(x, i)) for x in items]
        return sort_by(items, sort_keys, truthy(argument(a, 3, "reverse", false)))
    elseif name == "reverse"
        v isa String && return reverse(v)
        return reverse(iterate_value(v))
    end
    items = iterate_value(v)
    name == "list" && return copy(items)
    if name == "first" || name == "last"
        isempty(items) && return Undefined("No $name item, sequence was empty.")
        return resolve(name == "first" ? items[1] : items[end])
    end
    wanted = startswith(name, "select")
    by_attribute = endswith(name, "attr")
    return Any[x for x in items if selects(resolve(x), a, by_attribute) == wanted]
end

function string_filter(name::String, v::String, a::Arguments)::Any
    name == "trim" &&
        return strip_characters(v, string_argument(a, 1, "chars", ""), true, true)
    name == "lower" && return lowercase(v)
    name == "upper" && return uppercase(v)
    name == "title" && return title_case(v, true)
    name == "capitalize" && return String(capitalized(v))
    name == "replace" && return replace_string(
        v, string_argument(a, 1, "old", ""), string_argument(a, 2, "new", ""),
        int_argument(a, 3, "count", -1),
    )
    name in ("escape", "e", "forceescape") && return html_escape(v)
    name == "striptags" && return strip_tags(v)
    if name == "format"
        isempty(a.named) || unsupported("the filter 'format' with named values")
        return percent_format(v, a.positional)
    end
    name == "truncate" && return truncate_filter(v, a)
    name == "indent" && return indent_filter(v, a)
    name == "urlencode" && return url_encode(v, "/")
    name == "wordcount" && return length(collect(eachmatch(r"\w+", v)))
    if name == "center"
        space = max(int_argument(a, 1, "width", 80) - length(v), 0)
        # Python puts the odd space on the left if the width is odd.
        left = space ÷ 2 + (space & int_argument(a, 1, "width", 80) & 1)
        return " "^left * v * " "^(space - left)
    end
    return v
end

function apply_test(name::String, v::Any, args::Vector{Any})::Bool
    name == "defined" && return !(v isa Undefined)
    name == "undefined" && return v isa Undefined
    name == "none" && return v === nothing
    name == "true" && return v === true
    name == "false" && return v === false
    name == "boolean" && return v isa Bool
    name == "string" && return v isa String
    name == "number" && return is_number(v)
    name == "integer" && return v isa Int64
    name == "float" && return v isa Float64
    name == "mapping" && return v isa Obj
    name in ("iterable", "sequence") &&
        return v isa Union{String,Vector{Any},TemplateTuple,Obj,Undefined}
    name == "lower" && return (t = to_string(v); t == lowercase(t) && t != uppercase(t))
    name == "upper" && return (t = to_string(v); t == uppercase(t) && t != lowercase(t))
    name == "even" && return equal(binary("%", v, 2), 0)
    name == "odd" && return equal(binary("%", v, 2), 1)
    isempty(args) && render_error("test '$name' needs an argument")
    name == "divisibleby" && return equal(binary("%", v, args[1]), 0)
    name == "in" && return contains(args[1], v)
    name in ("==", "!=", "<", "<=", ">", ">=") && return compare(name, v, args[1])
    name in ("eq", "equalto", "sameas") && return equal(v, args[1])
    name == "ne" && return !equal(v, args[1])
    op = name in ("lt", "lessthan") ? "<" :
         name in ("gt", "greaterthan") ? ">" : name == "le" ? "<=" : ">="
    return compare(op, v, args[1])
end

@specialize
