struct ConventionalCommit
    message::String
    hash::String
    author::String
end

const CONVENTIONAL_SECTIONS = [
    "breaking" => "Breaking Changes",
    "feat" => "Features",
    "fix" => "Bug Fixes",
    "perf" => "Performance Improvements",
    "refactor" => "Code Refactoring",
    "docs" => "Documentation",
    "test" => "Tests",
    "build" => "Build System",
    "ci" => "CI/CD",
    "style" => "Code Style",
    "chore" => "Chores",
    "revert" => "Reverts",
    "other" => "Other Changes",
]

"The sections that a commit is listed in. Breaking changes are also listed by type."
function conventional_types(message::String)
    types = String[]
    if occursin("BREAKING CHANGE", message) || occursin(r"^\w+!:", message)
        push!(types, "breaking")
    end
    m = match(r"^(\w+)(\(.+\))?(!)?: (.+)$", message)
    type = m === nothing ? "other" : lowercase(something(m[1]))
    known = any(s -> s.first == type, CONVENTIONAL_SECTIONS)
    push!(types, known ? type : "other")
    return types
end

function conventional_changelog(r::Repo, tag::String, sha::String)
    previous = previous_version_tag(r, tag)
    log_info("Generating conventional commits changelog")
    range = previous === nothing ? sha : "$previous..$sha"
    args = ["log", range, "--format=%s|%h|%an", "--no-merges"]
    isempty(subdir(r)) || append!(args, ["--", subdir(r)])
    out = try_git(r.git, args)
    if out === nothing
        log_warning("Could not get commits for conventional changelog")
        return "## $tag\n\nRelease created.\n"
    end
    sections = Dict{String,Vector{ConventionalCommit}}()
    for line in lines(out)
        # The message can contain separators too.
        parts = rsplit(line, '|'; limit=3)
        length(parts) == 3 || continue
        commit = ConventionalCommit(String(parts[1]), String(parts[2]), String(parts[3]))
        for type in conventional_types(commit.message)
            push!(get!(Vector{ConventionalCommit}, sections, type), commit)
        end
    end
    url = "$(r.url)/$(r.remote.name)"
    io = IOBuffer()
    print(io, "## ", tag, "\n\n")
    for (type, title) in CONVENTIONAL_SECTIONS
        commits = get(sections, type, nothing)
        commits === nothing && continue
        print(io, "### ", title, "\n\n")
        for c in commits
            print(io, "- ", c.message, " ([`", c.hash, "`](", url, "/commit/", c.hash,
                  ")) - ", c.author, "\n")
        end
        print(io, "\n")
    end
    if isempty(sections)
        print(io, previous === nothing ? "Initial release.\n" :
                  "No new commits since the previous release.\n")
    end
    if previous !== nothing
        print(io, "**Full Changelog**: ", url, "/compare/", previous, "...", tag, "\n")
    end
    return String(take!(io))
end
