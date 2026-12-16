# A renderer for the part of the Jinja2 template language that makes sense in changelogs.
# Templates are written by users, so results have to match Jinja2 with `trim_blocks`.

"A name or attribute that does not exist."
struct Undefined
    name::String
end

"An attribute that costs a request, which is only made if a template uses it."
mutable struct Lazy
    const kind::Symbol
    const key::String
    const repo::RemoteRepo
    done::Bool
    value::Any
end
Lazy(kind::Symbol, key::String, repo::RemoteRepo) = Lazy(kind, key, repo, false, nothing)

function resolve(v::Any)::Any
    v isa Lazy || return v
    if !v.done
        v.value = fetch_lazy(v)
        v.done = true
    end
    return v.value
end

struct Token
    # :data, :name, :int, :float, :string, :op, or the start or end of a tag
    kind::Symbol
    text::String
    line::Int
end

"A part of a parsed template. The meaning of the fields depends on `kind`."
struct Node
    kind::Symbol
    text::String
    value::Any
    args::Vector{Node}
    names::Vector{String}
end
Node(kind::Symbol, text::String, args::Vector{Node}=Node[]) =
    Node(kind, text, nothing, args, String[])
literal(v::Any) = Node(:literal, "", v, Node[], String[])

"A macro, with the number of parameters that have no default value."
struct Macro
    name::String
    params::Vector{String}
    defaults::Vector{Any}
    body::Node
end

"A method of a value, such as `title.split`."
struct Method
    object::Any
    name::String
end

struct GlobalFunction
    name::String
end

struct Namespace
    values::Obj
end

struct TemplateTuple
    items::Vector{Any}
end

struct Template
    body::Node
end

unsupported(what::String) =
    throw(Abort("The changelog template uses $what, which TagBot does not support"))

# Lexer

const OPERATORS = [
    "//", "**", "==", "!=", ">=", "<=", "+", "-", "/", "*", "%", "~", "[", "]", "(", ")",
    "{", "}", ">", "<", "=", ".", ":", "|", ",", ";",
]

function tokenize(source::String)
    s = replace(source, "\r\n" => "\n", "\r" => "\n")
    # Like Jinja2, drop a single trailing newline.
    endswith(s, '\n') && (s = String(chop(s)))
    tokens = Token[]
    pos = 1
    line = 1
    n = ncodeunits(s)
    while pos <= n
        m = match(r"\{[%{#]", s, pos)
        stop = m === nothing ? n + 1 : m.offset
        data = String(SubString(s, pos, prevind(s, stop)))
        if m === nothing
            isempty(data) || push!(tokens, Token(:data, data, line))
            break
        end
        kind = s[stop + 1]
        pos = stop + 2
        marker = pos <= n ? s[pos] : ' '
        if marker == '-'
            data = String(rstrip(data))
            pos += 1
        elseif marker == '+'
            pos += 1
        end
        isempty(data) || push!(tokens, Token(:data, data, line))
        line = 1 + count(==('\n'), SubString(s, 1, prevind(s, stop)))
        if kind == '#'
            close = match(r"([-+]?)#\}", s, pos)
            close === nothing && throw(TemplateError("Missing end of comment tag"))
            pos = skip_after_block(s, close.offset + ncodeunits(close.match),
                                   String(something(close[1])))
        elseif (raw = raw_block(s, pos, kind)) !== nothing
            isempty(raw[1]) || push!(tokens, Token(:data, raw[1], line))
            pos = raw[2]
        else
            pos = tokenize_tag!(tokens, s, pos, kind == '%', line)
        end
    end
    return tokens
end

"Skip what a closing `-%}` or `%}` takes with it."
function skip_after_block(s::String, pos::Int, marker::String)
    if marker == "-"
        while pos <= ncodeunits(s) && isspace(s[pos])
            pos = nextind(s, pos)
        end
    elseif marker != "+" && pos <= ncodeunits(s) && s[pos] == '\n'
        pos += 1
    end
    return pos
end

function raw_block(s::String, pos::Int, kind::Char)::Union{Tuple{String,Int},Nothing}
    kind == '%' || return nothing
    m = match(r"\G\s*raw\s*(-?)%\}", s, pos)
    m === nothing && return nothing
    start = m.offset + ncodeunits(m.match)
    close = match(r"\{%([-+]?)\s*endraw\s*([-+]?)%\}", s, start)
    close === nothing && throw(TemplateError("Missing end of raw directive"))
    data = SubString(s, start, prevind(s, close.offset))
    m[1] == "-" && (data = lstrip(data))
    close[1] == "-" && (data = rstrip(data))
    stop = close.offset + ncodeunits(close.match)
    return String(data), skip_after_block(s, stop, String(something(close[2])))
end

function tokenize_tag!(tokens::Vector{Token}, s::String, pos::Int, block::Bool, line::Int)
    push!(tokens, Token(block ? :block_start : :var_start, "", line))
    closing = block ? "%}" : "}}"
    depth = 0
    while true
        m = match(r"\G\s+", s, pos)
        m === nothing || (pos += ncodeunits(m.match))
        pos > ncodeunits(s) && throw(TemplateError("unexpected end of template"))
        rest = SubString(s, pos)
        if depth == 0
            for marker in ("", "-", "+")
                if startswith(rest, marker * closing)
                    push!(tokens, Token(block ? :block_end : :var_end, "", line))
                    pos += ncodeunits(marker) + 2
                    block && return skip_after_block(s, pos, marker)
                    return marker == "-" ? skip_after_block(s, pos, marker) : pos
                end
            end
        end
        if (m = match(r"\G[^\W\d]\w*", s, pos)) !== nothing
            push!(tokens, Token(:name, String(m.match), line))
        elseif (m = match(r"\G\d[\d_]*(?:\.\d+(?:[eE][-+]?\d+)?|[eE][-+]?\d+)", s, pos)) !==
               nothing
            push!(tokens, Token(:float, replace(String(m.match), "_" => ""), line))
        elseif (m = match(r"\G\d[\d_]*", s, pos)) !== nothing
            push!(tokens, Token(:int, replace(String(m.match), "_" => ""), line))
        elseif (m = match(r"\G(?:'(?:[^'\\]|\\.)*'|\"(?:[^\"\\]|\\.)*\")"s, s, pos)) !==
               nothing
            inner = String(chop(m.match; head=1, tail=1))
            push!(tokens, Token(:string, unescape(inner), line))
        else
            op = ""
            for candidate in OPERATORS
                if startswith(rest, candidate)
                    op = candidate
                    break
                end
            end
            isempty(op) && throw(TemplateError("unexpected char '$(first(rest))'"))
            op in ("(", "[", "{") && (depth += 1)
            op in (")", "]", "}") && (depth -= 1)
            push!(tokens, Token(:op, op, line))
            pos += ncodeunits(op)
            continue
        end
        pos += ncodeunits(m.match)
    end
end

"Process the escape sequences of a string literal."
function unescape(s::String)
    occursin('\\', s) || return s
    io = IOBuffer()
    i = 1
    while i <= ncodeunits(s)
        c = s[i]
        i = nextind(s, i)
        if c != '\\' || i > ncodeunits(s)
            print(io, c)
            continue
        end
        e = s[i]
        i = nextind(s, i)
        digits = e == 'x' ? 2 : e == 'u' ? 4 : e == 'U' ? 8 : 0
        if e == 'n'
            print(io, '\n')
        elseif e == 't'
            print(io, '\t')
        elseif e == 'r'
            print(io, '\r')
        elseif e == '\n'
            continue
        elseif e in ('\\', '\'', '"')
            print(io, e)
        elseif digits > 0 && i + digits - 1 <= ncodeunits(s)
            code = tryparse(UInt32, SubString(s, i, i + digits - 1); base=16)
            code === nothing && throw(TemplateError("invalid escape in string"))
            print(io, Char(code))
            i += digits
        else
            print(io, '\\', e)
        end
    end
    return String(take!(io))
end

# Parser

mutable struct Parser
    const tokens::Vector{Token}
    pos::Int
end

const END_TOKEN = Token(:eof, "end of template", 0)
peek(p::Parser, k::Int=0) =
    p.pos + k <= length(p.tokens) ? p.tokens[p.pos + k] : END_TOKEN
advance!(p::Parser) = (t = peek(p); p.pos += 1; t)
at(p::Parser, kind::Symbol, text::String) =
    (t = peek(p); t.kind === kind && t.text == text)
accept!(p::Parser, kind::Symbol, text::String) =
    at(p, kind, text) ? (p.pos += 1; true) : false

syntax_error(t::Token, wanted::String) =
    throw(TemplateError("line $(t.line): expected $wanted, got '$(t.text)'"))
expect!(p::Parser, op::String) = accept!(p, :op, op) || syntax_error(peek(p), "'$op'")
function expect_name!(p::Parser)
    t = advance!(p)
    t.kind === :name || syntax_error(t, "a name")
    return t.text
end
function end_block!(p::Parser)
    t = advance!(p)
    t.kind === :block_end || syntax_error(t, "end of statement block")
    return nothing
end

function parse_template(source::String)
    p = Parser(tokenize(source), 1)
    body = parse_body!(p, String[])
    return Template(body)
end

"Parse up to a tag with one of the given names, whose name is left as the next token."
function parse_body!(p::Parser, stops::Vector{String})
    nodes = Node[]
    while true
        t = peek(p)
        if t.kind === :eof
            isempty(stops) || throw(TemplateError("Unexpected end of template"))
            break
        end
        p.pos += 1
        if t.kind === :data
            push!(nodes, Node(:data, t.text))
        elseif t.kind === :var_start
            push!(nodes, Node(:print, "", [parse_tuple!(p)]))
            t = advance!(p)
            t.kind === :var_end || syntax_error(t, "end of print statement")
        else
            t = peek(p)
            t.kind === :name || syntax_error(t, "a tag name")
            t.text in stops && break
            p.pos += 1
            push!(nodes, parse_statement!(p, t))
        end
    end
    return Node(:body, "", nodes)
end

function parse_statement!(p::Parser, t::Token)
    t.text == "if" && return parse_if!(p)
    t.text == "for" && return parse_for!(p)
    t.text == "set" && return parse_set!(p)
    t.text == "macro" && return parse_macro!(p)
    t.text == "with" && return parse_with!(p)
    t.text == "filter" && return parse_filter_block!(p)
    if t.text in ("include", "import", "from", "extends", "block", "call", "trans", "do",
                  "autoescape", "break", "continue", "debug")
        unsupported("the '$(t.text)' tag")
    end
    throw(TemplateError("line $(t.line): Encountered unknown tag '$(t.text)'"))
end

function finish!(p::Parser)
    p.pos += 1
    end_block!(p)
end

function parse_if!(p::Parser)
    cond = parse_expr!(p)
    end_block!(p)
    body = parse_body!(p, ["elif", "else", "endif"])
    if accept!(p, :name, "elif")
        return Node(:if, "", [cond, body, parse_if!(p)])
    elseif accept!(p, :name, "else")
        end_block!(p)
        other = parse_body!(p, ["endif"])
        finish!(p)
        return Node(:if, "", [cond, body, other])
    end
    finish!(p)
    return Node(:if, "", [cond, body])
end

function parse_targets!(p::Parser)
    parens = accept!(p, :op, "(")
    names = [expect_name!(p)]
    while accept!(p, :op, ",")
        peek(p).kind === :name || break
        at(p, :name, "in") && break
        push!(names, expect_name!(p))
    end
    parens && expect!(p, ")")
    return names
end

function parse_for!(p::Parser)
    names = parse_targets!(p)
    accept!(p, :name, "in") || syntax_error(peek(p), "'in'")
    iter = parse_tuple!(p; conditional=false)
    cond = accept!(p, :name, "if") ? parse_expr!(p) : literal(true)
    at(p, :name, "recursive") && unsupported("recursive loops")
    end_block!(p)
    body = parse_body!(p, ["else", "endfor"])
    other = Node(:body, "")
    if accept!(p, :name, "else")
        end_block!(p)
        other = parse_body!(p, ["endfor"])
    end
    finish!(p)
    return Node(:for, "", nothing, [iter, cond, body, other], names)
end

function parse_set!(p::Parser)
    names = parse_targets!(p)
    attribute = accept!(p, :op, ".") ? expect_name!(p) : ""
    if accept!(p, :op, "=")
        value = parse_tuple!(p)
        end_block!(p)
        return Node(:set, attribute, nothing, [value], names)
    end
    filters = literal(nothing)
    while accept!(p, :op, "|")
        filters = parse_filter!(p, filters)
    end
    end_block!(p)
    body = parse_body!(p, ["endset"])
    finish!(p)
    return Node(:set_block, attribute, nothing, [filters, body], names)
end

function parse_macro!(p::Parser)
    name = expect_name!(p)
    expect!(p, "(")
    params, defaults = [name], Node[]
    while !accept!(p, :op, ")")
        length(params) > 1 && expect!(p, ",")
        push!(params, expect_name!(p))
        if accept!(p, :op, "=")
            push!(defaults, parse_expr!(p))
        elseif !isempty(defaults)
            syntax_error(peek(p), "a default value")
        end
    end
    end_block!(p)
    body = parse_body!(p, ["endmacro"])
    p.pos += 1
    accept!(p, :name, name)
    end_block!(p)
    return Node(:macro, name, nothing, pushfirst!(defaults, body), params)
end

function parse_with!(p::Parser)
    names, values = String[], Node[]
    while peek(p).kind !== :block_end
        isempty(names) || expect!(p, ",")
        push!(names, expect_name!(p))
        expect!(p, "=")
        push!(values, parse_expr!(p))
    end
    end_block!(p)
    body = parse_body!(p, ["endwith"])
    finish!(p)
    return Node(:with, "", nothing, pushfirst!(values, body), names)
end

function parse_filter_block!(p::Parser)
    filters = parse_filter!(p, literal(nothing))
    while accept!(p, :op, "|")
        filters = parse_filter!(p, filters)
    end
    end_block!(p)
    body = parse_body!(p, ["endfilter"])
    finish!(p)
    return Node(:filter_block, "", [filters, body])
end

"Parse an expression, or several separated by commas as a tuple."
function parse_tuple!(p::Parser; conditional::Bool=true)
    first = conditional ? parse_expr!(p) : parse_or!(p)
    at(p, :op, ",") || return first
    items = [first]
    while accept!(p, :op, ",")
        t = peek(p)
        (t.kind in (:block_end, :var_end) || t.text in (")", "=")) && break
        push!(items, conditional ? parse_expr!(p) : parse_or!(p))
    end
    return Node(:tuple, "", items)
end

function parse_expr!(p::Parser)
    value = parse_or!(p)
    while accept!(p, :name, "if")
        cond = parse_or!(p)
        other = accept!(p, :name, "else") ? parse_expr!(p) : Node(:missing, "")
        value = Node(:conditional, "", [cond, value, other])
    end
    return value
end

function parse_or!(p::Parser)
    left = parse_and!(p)
    while accept!(p, :name, "or")
        left = Node(:or, "", [left, parse_and!(p)])
    end
    return left
end

function parse_and!(p::Parser)
    left = parse_not!(p)
    while accept!(p, :name, "and")
        left = Node(:and, "", [left, parse_not!(p)])
    end
    return left
end

parse_not!(p::Parser) =
    accept!(p, :name, "not") ? Node(:not, "", [parse_not!(p)]) : parse_compare!(p)

function parse_compare!(p::Parser)
    operands, operators = [parse_binary!(p, 1)], String[]
    while true
        t = peek(p)
        if t.kind === :op && t.text in ("==", "!=", "<", "<=", ">", ">=")
            p.pos += 1
            push!(operators, t.text)
        elseif accept!(p, :name, "in")
            push!(operators, "in")
        elseif at(p, :name, "not") && peek(p, 1).text == "in"
            p.pos += 2
            push!(operators, "not in")
        else
            break
        end
        push!(operands, parse_binary!(p, 1))
    end
    isempty(operators) && return operands[1]
    return Node(:compare, "", nothing, operands, operators)
end

const BINARY_OPERATORS = [["+", "-"], ["~"], ["*", "/", "//", "%"], ["**"]]

function parse_binary!(p::Parser, level::Int)
    level > length(BINARY_OPERATORS) && return parse_unary!(p, true)
    left = parse_binary!(p, level + 1)
    while peek(p).kind === :op && peek(p).text in BINARY_OPERATORS[level]
        op = advance!(p).text
        left = Node(:binary, op, [left, parse_binary!(p, level + 1)])
    end
    return left
end

function parse_unary!(p::Parser, filters::Bool)
    t = peek(p)
    if t.kind === :op && t.text in ("-", "+")
        p.pos += 1
        node = Node(:unary, t.text, [parse_unary!(p, false)])
    else
        node = parse_postfix!(p, parse_primary!(p))
    end
    return filters ? parse_filters!(p, node) : node
end

function parse_primary!(p::Parser)
    t = advance!(p)
    if t.kind === :name
        t.text in ("true", "True") && return literal(true)
        t.text in ("false", "False") && return literal(false)
        t.text in ("none", "None") && return literal(nothing)
        return Node(:name, t.text)
    elseif t.kind === :string
        s = t.text
        while peek(p).kind === :string
            s *= advance!(p).text
        end
        return literal(s)
    elseif t.kind === :int
        return literal(parse(Int64, t.text))
    elseif t.kind === :float
        return literal(parse(Float64, t.text))
    elseif t.text == "("
        accept!(p, :op, ")") && return Node(:tuple, "")
        value = parse_tuple!(p)
        expect!(p, ")")
        return value
    elseif t.text == "["
        return Node(:list, "", parse_items!(p, "]"))
    elseif t.text == "{"
        items = Node[]
        while !accept!(p, :op, "}")
            isempty(items) || expect!(p, ",")
            accept!(p, :op, "}") && break
            push!(items, parse_expr!(p))
            expect!(p, ":")
            push!(items, parse_expr!(p))
        end
        return Node(:dict, "", items)
    end
    syntax_error(t, "an expression")
end

function parse_items!(p::Parser, close::String)
    items = Node[]
    while !accept!(p, :op, close)
        isempty(items) || expect!(p, ",")
        accept!(p, :op, close) && break
        push!(items, parse_expr!(p))
    end
    return items
end

"Parse call arguments. The names of keyword arguments follow the positional ones."
function parse_call!(p::Parser)
    args, names = Node[], String[]
    while !accept!(p, :op, ")")
        isempty(args) || expect!(p, ",")
        accept!(p, :op, ")") && break
        (at(p, :op, "*") || at(p, :op, "**")) && unsupported("argument unpacking")
        if peek(p).kind === :name && peek(p, 1).kind === :op && peek(p, 1).text == "="
            push!(names, expect_name!(p))
            p.pos += 1
        end
        push!(args, parse_expr!(p))
    end
    return args, names
end

function parse_postfix!(p::Parser, node::Node)
    while true
        if accept!(p, :op, ".")
            t = advance!(p)
            if t.kind === :int
                node = Node(:item, "", [node, literal(parse(Int64, t.text))])
            else
                t.kind === :name || syntax_error(t, "a name or number")
                node = Node(:attr, t.text, [node])
            end
        elseif accept!(p, :op, "[")
            node = parse_subscript!(p, node)
        elseif accept!(p, :op, "(")
            args, names = parse_call!(p)
            node = Node(:call, "", nothing, pushfirst!(args, node), names)
        else
            return node
        end
    end
end

function parse_subscript!(p::Parser, node::Node)
    parts = Node[]
    colons = 0
    while !accept!(p, :op, "]")
        if accept!(p, :op, ":")
            colons += 1
            length(parts) < colons && push!(parts, literal(nothing))
        else
            push!(parts, parse_expr!(p))
        end
    end
    if colons == 0
        length(parts) == 1 || syntax_error(peek(p), "a subscript")
        return Node(:item, "", [node, parts[1]])
    end
    while length(parts) < 3
        push!(parts, literal(nothing))
    end
    return Node(:slice, "", pushfirst!(parts, node))
end

function parse_filter!(p::Parser, node::Node)
    name = expect_name!(p)
    args, names = accept!(p, :op, "(") ? parse_call!(p) : (Node[], String[])
    check_filter(name)
    return Node(:filter, name, nothing, pushfirst!(args, node), names)
end

function parse_filters!(p::Parser, node::Node)
    while true
        if accept!(p, :op, "|")
            node = parse_filter!(p, node)
        elseif accept!(p, :name, "is")
            negated = accept!(p, :name, "not")
            name = expect_name!(p)
            args = [node]
            t = peek(p)
            if accept!(p, :op, "(")
                append!(args, parse_call!(p)[1])
            elseif t.kind in (:string, :int, :float) || (t.kind === :op && t.text == "[") ||
                   (t.kind === :name && !(t.text in ("else", "or", "and", "is", "if")))
                push!(args, parse_postfix!(p, parse_primary!(p)))
            end
            name in TESTS || throw(TemplateError("No test named '$name'."))
            node = Node(:test, name, args)
            negated && (node = Node(:not, "", [node]))
        else
            return node
        end
    end
end

include("evaluate.jl")
