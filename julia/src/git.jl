"Access to a local clone, which is made on first use."
mutable struct Git
    const hostname::String
    const repo::String
    const token::String
    const user::String
    const email::String
    sign::Bool
    default_branch::String
    directory::String
end

Git(hostname::String, repo::String, token::String, user::String, email::String) =
    Git(hostname, repo, token, user, email, false, "", "")

sanitize(token::String, s::String) = isempty(token) ? s : replace(s, token => "***")

function clone_directory(g::Git)
    if isempty(g.directory)
        url = "https://oauth2:$(g.token)@$(g.hostname)/$(g.repo)"
        dest = mktempdir(; prefix="tagbot_repo_", cleanup=false)
        run_git(g, ["git", "clone", url, dest])
        g.directory = dest
    end
    return g.directory
end

"Advice for common failures, or an empty string."
function failure_hint(detail::String)
    s = lowercase(detail)
    if occursin("permission to", s) && occursin("denied", s)
        return "use a PAT with contents:write or a deploy key"
    elseif occursin("workflow", s) && (occursin("refusing", s) || occursin("permission", s))
        return "provide workflow scope or avoid workflow changes"
    elseif occursin("publickey", s)
        return "configure SSH deploy key or switch to https with PAT"
    elseif occursin("bad credentials", s) || occursin("authentication failed", s)
        return "token is invalid or lacks access"
    end
    return ""
end

function run_git(g::Git, args::Vector{String})
    command = sanitize(g.token, join(args, " "))
    log_debug("Running '$command'")
    r = run_program(args)
    out = String(strip(r.out))
    r.code == 0 && return out
    err = String(strip(r.err))
    isempty(out) || log_error("stdout: " * sanitize(g.token, out))
    isempty(err) || log_error("stderr: " * sanitize(g.token, err))
    detail = isempty(err) ? out : err
    message = "Git command '$command' failed"
    isempty(detail) || (message *= ": " * sanitize(g.token, detail))
    hint = failure_hint(detail)
    isempty(hint) || (message *= " ($hint)")
    throw(Abort(message))
end

"Run a Git command in a directory, which defaults to the clone of the package."
git(g::Git, args::String...; dir::String="") = git(g, String[a for a in args]; dir)
git(g::Git, args::Vector{String}; dir::String="") =
    run_git(g, ["git"; "-C"; isempty(dir) ? clone_directory(g) : dir; args])

"Run a Git command that may fail, giving `nothing` if it does."
function try_git(g::Git, args::Vector{String})::Union{String,Nothing}
    try
        return git(g, args)
    catch e
        e isa Abort || rethrow()
        return nothing
    end
end

try_git(g::Git, args::String...) = try_git(g, String[a for a in args])
succeeds(g::Git, args::String...) = try_git(g, args...) !== nothing

lines(s::String) = String[String(l) for l in eachsplit(s, '\n'; keepempty=false)]

function default_branch(g::Git; dir::String="")
    isempty(dir) && !isempty(g.default_branch) && return g.default_branch
    m = match(r"HEAD branch:(.+)", git(g, "remote", "show", "origin"; dir))
    if m === nothing
        log_warning("Looking up default branch name failed, assuming master")
        branch = "master"
    else
        branch = String(strip(something(m[1])))
    end
    isempty(dir) && (g.default_branch = branch)
    return branch
end

function remote_tag_exists(g::Git, tag::String)
    found = try_git(g, "ls-remote", "--tags", "origin", "refs/tags/$tag")
    return found !== nothing && !isempty(found)
end

"Create and push an annotated tag, unless it exists already."
function create_tag(g::Git, tag::String, sha::String, message::String)
    git(g, "config", "user.name", g.user)
    git(g, "config", "user.email", g.email)
    if remote_tag_exists(g, tag)
        log_info("Tag $tag already exists on remote, skipping tag creation")
        return nothing
    end
    if g.sign
        git(g, "tag", "--sign", "-m", message, tag, sha)
    else
        git(g, "tag", "-m", message, tag, sha)
    end
    try
        git(g, "push", "origin", tag)
    catch
        log_error(
            "Failed to push tag $tag. If this is due to workflow file changes in the " *
            "tagged commit, use an SSH deploy key (see README) or manually run: " *
            "git tag -a $tag $sha -m '$tag' && git push origin $tag",
        )
        rethrow()
    end
    return nothing
end

"""
Check out a remote branch, so that a local one exists, and return to the default one.
Gives `false` if there is no such branch.
"""
function fetch_branch(g::Git, branch::String)
    succeeds(g, "checkout", branch) || return false
    git(g, "checkout", default_branch(g))
    return true
end

is_merged(g::Git, branch::String) =
    git(g, "rev-parse", branch) in lines(git(g, "log", default_branch(g), "--format=%H"))

can_fast_forward(g::Git, branch::String) =
    succeeds(g, "merge-base", "--is-ancestor", default_branch(g), branch)

function merge_and_delete_branch(g::Git, branch::String)
    git(g, "checkout", default_branch(g))
    git(g, "merge", branch)
    git(g, "push", "origin", default_branch(g))
    git(g, "push", "-d", "origin", branch)
    return nothing
end

"The commit date that a tag points to."
function time_of_tag(g::Git, tag::String)
    s = git(g, "log", "-1", "--format=%cI", "$tag^{commit}")
    date = parse_date(s)
    date === nothing || return date
    log_warning("Could not parse git date '$s', using current UTC")
    return now(UTC)
end

"The commit dates of all tags."
function times_of_tags(g::Git)
    format = "%(refname:short)%09%(committerdate:iso-strict)%09%(*committerdate:iso-strict)"
    times = Dict{String,DateTime}()
    for line in lines(git(g, "for-each-ref", "--format=$format", "refs/tags"))
        parts = split(line, '\t')
        length(parts) < 2 && continue
        # Only annotated tags have a third part, the date of the tagged commit.
        third = length(parts) > 2 ? String(parts[3]) : ""
        date = parse_date(isempty(third) ? String(parts[2]) : third)
        date === nothing || (times[String(parts[1])] = date)
    end
    return times
end
