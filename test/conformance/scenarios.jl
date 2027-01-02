# The situations TagBot is tested in. Each runs it once and returns a record.

const SCENARIOS = Dict{String,Function}()
scenario(f::Function, name::String) = SCENARIOS[name] = f

const FULL_TEMPLATE = """
{{ package }}|{{ version }}|{{ previous_release }}|{{ sha }}|{{ backport }}|{{ yanked }}
{{ version_url }} {{ compare_url }}
{% for p in pulls %}
PR {{ p.number }} {{ p.title }} by {{ p.author.name }} <{{ p.author.url }}> \
merged by {{ p.merger.username }}/{{ p.merger.name }} {{ p.labels | join(",") }} \
{{ p.body }} {{ p.url }}
{% endfor %}
{% for i in issues if "bug" in i.labels %}
Bug {{ i.number }} {{ i.title }} by {{ i.author.name }} closed by \
{{ i.closer.name }} {{ i.body }} {{ i.url }}
{% else %}
No bugs
{% endfor %}
{{ custom }}
"""

project(; name="Foo", uuid=UUID, version="1.0.0") =
    "name = \"$name\"\nuuid = \"$uuid\"\nversion = \"$version\"\n"

item(number::Int, closed, title::String="Title $number"; kw...) = Dic(
    "number" => number, "title" => title, "closed_at" => closed, "user" => "alice",
    (string(k) => v for (k, v) in kw)...,
)

pull(number::Int, merged, title::String="Title $number"; kw...) =
    item(number, merged, title; base="main", merged_at=merged, merger="bob", kw...)

"A package with versions 0.1.0, 0.2.0, ..., of which the first are tagged."
function setup(w::World; versions::Int=2, tagged::Int=1, private::Bool=false)
    merge!(w.users, Dict("alice" => "Alice A.", "bob" => "", "carol" => "Carol Ünïcode"))
    repo = repo!(w, "Owner/Foo.jl"; private)
    registry = repo!(w, "JuliaRegistries/General")
    shas, trees = String[], Pair[]
    for i in 1:versions
        commit(repo, "2024-0$i-01T11:00:00Z", "Work $i", "src/Foo.jl" => "# $i\n")
        sha = commit(repo, "2024-0$i-01T12:00:00Z", "Version 0.$i.0",
                     "Project.toml" => project(version="0.$i.0"))
        push!(shas, sha)
        push!(trees, "0.$i.0" => tree(repo, sha))
        i <= tagged && tag(repo, "v0.$i.0", sha)
    end
    register(w, registry, trees)
    return repo, registry, shas
end

"Make a tag like an earlier run of TagBot that could not create the release."
function unreleased_tag(repo::Repo, name::String, sha::String; message::String="Notes")
    git(repo, "tag", "-a", "-m", message, name, sha;
        date="$(round(Int, time())) +0000", email=DEFAULTS["email"])
    push(repo)
end

function tag(repo::Repo, name::String, sha::String; release::Bool=true)
    date = git(repo, "log", "-1", "--format=%cI", sha)
    git(repo, "tag", "-a", "-m", name, name, sha; date)
    push(repo)
    release && push!(repo.releases, Dic("tag_name" => name, "created_at" => date, "name" => name))
end

"Issues and pull requests around the second version's time range."
function add_items(repo::Repo)
    push!(
        repo.pulls,
        pull(1, "2023-12-30T00:00:00Z", "Before the first version"),
        pull(2, "2024-01-10T00:00:00Z", "Add *things* & <stuff> \"quoted\" 🎉"),
        pull(3, nothing, "Closed unmerged"; closed_at="2024-01-11T00:00:00Z"),
        pull(4, "2024-01-12T00:00:00Z", "Skipped"; labels=["Skip-Changelog"]),
        pull(5, "2024-01-13T00:00:00Z", "By a bot"; user="Copilot", labels=["a", "b"]),
        pull(6, "2024-02-01T12:00:30Z", "Just after the commit"; user="carol"),
        pull(7, "2024-02-01T12:05:00Z", "Too late"),
        pull(8, nothing, "Still open"),
    )
    push!(
        repo.issues,
        item(20, "2024-01-15T00:00:00Z", "A bug"; labels=["bug"], closer="carol"),
        item(21, "2024-01-16T00:00:00Z", "Question"; labels=["question"]),
        item(22, "2024-01-17T00:00:00Z", "Plain"; body="Body\nlines", closer="bob"),
        item(23, "2024-03-17T00:00:00Z", "Later"),
        item(24, nothing, "Open"),
    )
end

scenario("release_default") do w
    repo, registry, shas = setup(w)
    add_items(repo)
    registry_pr(registry, "0.2.0", shas[2]; notes="\n`````\n## Notes\n\n- `x`\n`````\n")
    run_action(w)
end

scenario("release_full_template") do w
    repo, registry, shas = setup(w)
    add_items(repo)
    registry_pr(registry, "0.2.0", shas[2]; notes="\n> Old style\r\n> notes\n")
    run_action(w, "changelog" => FULL_TEMPLATE)
end

scenario("release_many_items") do w
    repo, = setup(w)
    append!(repo.pulls, [pull(n, "2024-01-10T00:00:00Z") for n in 1:25])
    append!(repo.issues, [item(n, "2024-01-11T00:00:00Z") for n in 31:40])
    run_action(w)
end

scenario("first_release") do w
    repo, = setup(w; versions=1, tagged=0)
    add_items(repo)
    run_action(w)
end

scenario("changelog_ignore") do w
    repo, = setup(w)
    add_items(repo)
    run_action(w, "changelog_ignore" => "BUG,a")
end

scenario("backfill") do w
    repo, _, shas = setup(w; versions=4, tagged=0)
    add_items(repo)
    tag(repo, "v0.2.0", shas[2])
    run_action(w)
end

scenario("backfill_older_than_existing") do w
    repo, _, shas = setup(w; versions=3)
    tag(repo, "v0.3.0", shas[3]; release=false)
    run_action(w)
end

scenario("previous_tag_without_release") do w
    repo, _, shas = setup(w; tagged=0)
    add_items(repo)
    tag(repo, "v0.1.0", shas[1]; release=false)
    run_action(w)
end

scenario("not_registered") do w
    _, registry, = setup(w)
    empty!(w.packages)
    register(w, registry, []; name="Bar", uuid=reverse(UUID))
    run_action(w)
end

scenario("registered_elsewhere") do w
    _, registry, = setup(w)
    register(w, registry, []; url="$WEB/Other/Foo.jl.git")
    run_action(w)
end

scenario("no_project") do w
    repo, = setup(w)
    git(repo, "rm", "-q", "Project.toml")
    commit_all(repo, "2024-05-01T00:00:00Z", "Remove")
    run_action(w)
end

scenario("invalid_project") do w
    repo, = setup(w)
    commit(repo, "2024-05-01T00:00:00Z", "Break", "Project.toml" => "name = \n")
    run_action(w)
end

scenario("julia_project_toml_and_cases") do w
    repo, registry, = setup(w)
    git(repo, "rm", "-q", "Project.toml")
    sha = commit(repo, "2024-05-01T00:00:00Z", "Rename",
                 "JuliaProject.toml" => project(uuid=uppercase(UUID)))
    register(w, registry, ["1.0.0" => tree(repo, sha)]; url="$WEB/oWNER/fOO.jl")
    run_action(w)
end

scenario("no_new_versions") do w
    setup(w; tagged=2)
    run_action(w)
end

scenario("no_token") do w
    setup(w)
    run_action(w, "token" => "")
end

scenario("event_inputs") do w
    setup(w)
    inputs = Dic("changelog" => "From event", "draft" => "", "user" => "U")
    run_action(w, "changelog" => "x", "email" => "e@x"; event=Dic("inputs" => inputs),
               env=Dict("GITHUB_EVENT_NAME" => "schedule"))
end

scenario("invalid_changelog_format") do w
    setup(w)
    run_action(w, "changelog_format" => "Fancy")
end

scenario("registry_inaccessible") do w
    setup(w)
    run_action(w, "registry" => "Private/Registry")
end

scenario("registry_token") do w
    setup(w)
    run_action(w, "registry_token" => "registry-token")
end

scenario("registry_ssh") do w
    setup(w)
    fail!(w, "GET", r"^/repos/JuliaRegistries/General$", 404, Dic("message" => "Not Found"))
    run_action(w, "registry_ssh" => ssh_key(w))
end

scenario("yanked") do w
    repo, registry, shas = setup(w)
    trees = ["0.$i.0" => tree(repo, sha) for (i, sha) in enumerate(shas)]
    register(w, registry, trees; yanked=["0.2.0"])
    run_action(w)
end

scenario("tree_not_found") do w
    _, registry, shas = setup(w)
    register(w, registry, ["0.2.0" => "0"^40, "0.3.0" => "1"^40])
    registry_pr(registry, "0.2.0", shas[2])
    run_action(w)
end

"Only one of the new versions has a commit that is still on a branch."
function unreachable_commit(w::World)
    repo, registry, shas = setup(w)
    git(repo, "checkout", "-q", "--detach")
    write_file(repo, "src/Foo.jl", "# unreachable\n")
    git(repo, "add", "--all")
    git(repo, "commit", "-q", "-m", "Gone"; date="2024-03-01T00:00:00Z")
    sha = git(repo, "rev-parse", "HEAD")
    git(repo, "push", "-q", "origin", "HEAD:refs/pull/1/head")
    register(w, registry, ["0.2.0" => tree(repo, shas[2]), "0.3.0" => tree(repo, sha)])
    registry_pr(registry, "0.3.0", sha)
end

scenario("commit_only_in_registry_pr") do w
    unreachable_commit(w)
    run_action(w, "changelog" => "x")
end

scenario("commit_only_in_registry_pr_draft") do w
    unreachable_commit(w)
    run_action(w, "draft" => "true")
end

scenario("prerelease_and_build_versions") do w
    repo, registry, shas = setup(w; versions=3)
    a, b, c = [tree(repo, sha) for sha in shas]
    register(w, registry, ["0.10.0" => c, "0.2.0-rc.1" => b, "0.1.0" => a])
    run_action(w)
end

function release_branch(w::World; merged::Bool, diverged::Bool)
    repo, = setup(w)
    git(repo, "checkout", "-q", "-b", "release-0.2.0")
    merged || commit(repo, "2024-02-02T00:00:00Z", "On branch", "a" => "a")
    push(repo)
    git(repo, "checkout", "-q", "main")
    diverged && commit(repo, "2024-02-03T00:00:00Z", "On main", "b" => "b")
    return repo
end

scenario("branches_missing") do w
    setup(w)
    run_action(w, "branches" => "true")
end

scenario("branches_merged") do w
    release_branch(w; merged=true, diverged=false)
    run_action(w, "branches" => "true")
end

scenario("branches_fast_forward") do w
    release_branch(w; merged=false, diverged=false)
    run_action(w, "branches" => "true")
end

scenario("branches_pull_request") do w
    release_branch(w; merged=false, diverged=true)
    run_action(w, "branches" => "true")
end

scenario("branches_existing_pull_request") do w
    repo = release_branch(w; merged=false, diverged=true)
    push!(repo.pulls, pull(1, nothing; head="release-0.2.0"))
    run_action(w, "branches" => "true")
end

"0.1.1 is released from its own branch, after 0.2.0."
function backport(w::World)
    repo, registry, shas = setup(w; tagged=2)
    git(repo, "checkout", "-q", "-b", "backports", shas[1])
    sha = commit(repo, "2024-03-01T00:00:00Z", "Fix", "Project.toml" => project(version="0.1.1"))
    git(repo, "checkout", "-q", "main")
    register(w, registry, ["0.1.1" => tree(repo, sha)])
    push!(
        repo.pulls,
        pull(1, "2024-01-20T00:00:00Z", "Early backport"; base="backports"),
        pull(2, "2024-02-20T00:00:00Z", "On main"),
        pull(3, "2024-02-21T00:00:00Z", "Backport"; base="backports"),
    )
    push!(repo.issues, item(5, "2024-01-21T00:00:00Z"), item(6, "2024-02-22T00:00:00Z"))
    return registry, sha
end

scenario("backport_default") do w
    backport(w)
    run_action(w)
end

scenario("backport_full_template") do w
    backport(w)
    run_action(w, "changelog" => FULL_TEMPLATE, "branch" => "backports")
end

scenario("branch_from_registry_pr") do w
    registry, sha = backport(w)
    registry_pr(registry, "0.1.1", sha; branch="backports")
    run_action(w, "changelog" => "x")
end

# The release commit and a later commit elsewhere have the same tree.
scenario("release_branch_preferred") do w
    repo, = setup(w)
    git(repo, "checkout", "-q", "-b", "release")
    push(repo)
    git(repo, "checkout", "-q", "main")
    commit(repo, "2024-03-01T00:00:00Z", "Same tree")
    run_action(w, "branch" => "release", "changelog" => "x")
end

scenario("release_branch_not_found") do w
    setup(w)
    run_action(w, "branch" => "missing", "changelog" => "x")
end

scenario("format_github") do w
    setup(w)
    run_action(w, "changelog_format" => "github")
end

scenario("format_conventional") do w
    repo, registry, = setup(w; tagged=2)
    messages = [
        "feat(api)!: new API",
        "fix: a bug | with pipe",
        "perf!: faster",
        "docs: words",
        "unknown: type",
        "Not conventional",
        "chore: BREAKING CHANGE here",
        "FEAT: capitals",
    ]
    for (i, message) in enumerate(messages)
        commit(repo, "2024-03-0$(i)T00:00:00Z", message, "n" => string(i - 1))
    end
    register(w, registry, ["0.2.0" => tree(repo, "v0.2.0"), "0.3.0" => tree(repo)])
    run_action(w, "changelog_format" => "conventional")
end

scenario("format_conventional_first") do w
    setup(w; versions=1, tagged=0)
    run_action(w, "changelog_format" => "conventional")
end

scenario("tag_only") do w
    setup(w; versions=3)
    run_action(w, "release" => "false")
end

scenario("draft") do w
    setup(w)
    run_action(w, "draft" => "yes")
end

scenario("draft_without_release") do w
    setup(w)
    run_action(w, "draft" => "true", "release" => "no")
end

scenario("release_in_list") do w
    repo, = setup(w)
    push!(repo.releases, Dic("tag_name" => "v0.2.0", "created_at" => "2024-02-02T00:00:00Z"))
    run_action(w)
end

const NOT_ACCESSIBLE = Dic("message" => "Resource not accessible by integration")
const VALIDATION_FAILED = Dic("message" => "Validation Failed")

scenario("release_already_exists") do w
    setup(w)
    errors = [Dic("resource" => "Release", "code" => "already_exists", "field" => "tag_name")]
    fail!(w, "POST", r"/releases$", 422, merge(VALIDATION_FAILED, Dic("errors" => errors)))
    run_action(w, "changelog" => "x")
end

scenario("release_forbidden") do w
    setup(w; versions=3)
    fail!(w, "POST", r"/releases$", 403, NOT_ACCESSIBLE)
    run_action(w, "changelog" => "x")
end

scenario("release_forbidden_existing_issue") do w
    repo, = setup(w)
    push!(repo.issues, item(7, nothing, "TagBot: Manual intervention needed for releases"))
    fail!(w, "POST", r"/releases$", 403, NOT_ACCESSIBLE)
    run_action(w, "changelog" => "x")
end

scenario("release_forbidden_issues_unavailable") do w
    setup(w)
    fail!(w, "POST", r"/releases$", 403, NOT_ACCESSIBLE)
    fail!(w, "GET", r"^/repos/Owner/Foo.jl/issues$", 503, Dic("message" => "Unavailable"))
    run_action(w, "changelog" => "x")
end

scenario("release_refused_before") do w
    repo, _, shas = setup(w; versions=3)
    unreleased_tag(repo, "v0.2.0", shas[2])
    run_action(w, "changelog" => "x")
end

# A tag that was made with `release: false` must not get a release later.
scenario("tag_only_before") do w
    repo, _, shas = setup(w)
    unreleased_tag(repo, "v0.2.0", shas[2]; message="v0.2.0")
    run_action(w)
end

scenario("release_bad_credentials") do w
    setup(w)
    fail!(w, "POST", r"/releases$", 401, Dic("message" => "Bad credentials"))
    run_action(w, "changelog" => "x")
end

scenario("release_validation_failed") do w
    setup(w)
    fail!(w, "POST", r"/releases$", 422, VALIDATION_FAILED)
    run_action(w, "changelog" => "x")
end

function reject_push(repo::Repo, message::String)
    hook = joinpath(mkpath(joinpath(repo.bare, "hooks")), "pre-receive")
    write(hook, "#!/bin/sh\necho \"$message\" >&2\nexit 1\n")
    chmod(hook, 0o755)
end

scenario("push_rejected_workflow") do w
    repo, = setup(w)
    reject_push(repo, "refusing to allow a GitHub App to create or update workflow " *
                      "\\`.github/workflows/CI.yml\\` without \\`workflows\\` permission")
    run_action(w, "changelog" => "x")
end

scenario("push_rejected_tag_only") do w
    repo, = setup(w)
    push!(repo.labels, "tagbot-manual")
    reject_push(repo, "Permission to Owner/Foo.jl denied to github-actions[bot]. 403")
    run_action(w, "release" => "false")
end

scenario("push_rejected_no_issue_permission") do w
    repo, = setup(w)
    reject_push(repo, "git@github.com: Permission denied (publickey).")
    fail!(w, "POST", r"/(issues|labels)$", 403, NOT_ACCESSIBLE)
    run_action(w, "changelog" => "x")
end

# The tag appears after the tags were listed.
scenario("tag_exists_on_remote_only") do w
    repo, _, shas = setup(w)
    tag(repo, "v0.2.0", shas[2]; release=false)
    fail!(w, "GET", r"/git/matching-refs/", 200, [])
    run_action(w, "changelog" => "x")
end

scenario("tag_list_fails") do w
    setup(w)
    fail!(w, "GET", r"/git/matching-refs/", 410, Dic("message" => "Gone"))
    run_action(w, "changelog" => "x")
end

scenario("search_fails") do w
    repo, = setup(w)
    add_items(repo)
    fail!(w, "GET", r"^/search/issues", 422, VALIDATION_FAILED)
    run_action(w)
end

scenario("transient_server_errors") do w
    setup(w)
    fail!(w, "GET", r"/contents/Project.toml", 502, Dic("message" => "Server Error"), 2)
    fail!(w, "POST", r"/releases$", 500, Dic("message" => "Server Error"), 2)
    run_action(w, "changelog" => "x")
end

scenario("server_error") do w
    setup(w)
    fail!(w, "GET", r"/contents/Project.toml", 503, Dic("message" => "Unavailable"))
    run_action(w)
end

scenario("html_error_page") do w
    setup(w)
    fail!(w, "GET", r"/contents/Project.toml", 400, "<html>Bad request</html>")
    run_action(w)
end

scenario("bad_credentials") do w
    setup(w)
    fail!(w, "GET", r".", 401, Dic("message" => "Bad credentials"))
    run_action(w)
end

scenario("forbidden") do w
    setup(w)
    fail!(w, "GET", r"/contents/Project.toml", 403, Dic("message" => "Nope"))
    run_action(w)
end

scenario("resource_not_accessible") do w
    setup(w)
    fail!(w, "GET", r"/contents/Project.toml", 403, NOT_ACCESSIBLE)
    run_action(w)
end

scenario("rate_limited_once") do w
    setup(w)
    body = Dic("message" => "API rate limit exceeded for installation")
    fail!(w, "GET", r"/contents/Project.toml", 403, body, 1)
    run_action(w, "changelog" => "x")
end

function break_registry(registry::Repo)
    write_file(registry, "F/Foo/Versions.toml", "[\"1.0.0\"]\nyanked = true\n")
    commit_all(registry, "2024-05-02T00:00:00Z", "Break")
end

scenario("unexpected_error") do w
    _, registry, = setup(w)
    break_registry(registry)
    run_action(w)
end

scenario("unexpected_error_private") do w
    _, registry, = setup(w; private=true)
    break_registry(registry)
    run_action(w)
end

scenario("registry_pulls_forbidden") do w
    setup(w)
    body = Dic("message" => "Resource not accessible")
    fail!(w, "GET", r"^/repos/JuliaRegistries/General/pulls", 403, body)
    run_action(w)
end

# The release notes must not be lost if only the first attempt fails.
scenario("registry_pulls_fail_once") do w
    _, registry, shas = setup(w)
    registry_pr(registry, "0.2.0", shas[2]; notes="\n`````\n## Notes\n`````\n")
    fail!(w, "GET", r"^/repos/JuliaRegistries/General/pulls", 410, Dic("message" => "Gone"), 1)
    run_action(w)
end

scenario("dispatch") do w
    setup(w; versions=3)
    run_action(w, "dispatch" => "true", "changelog" => "x")
end

scenario("dispatch_rejected") do w
    setup(w)
    fail!(w, "POST", r"/dispatches$", 422, VALIDATION_FAILED)
    run_action(w, "dispatch" => "true", "changelog" => "x")
end

scenario("template_error") do w
    setup(w)
    run_action(w, "changelog" => "{% if %}")
end

"A package in lib/Foo, next to another one or at the repository root."
function subdir(w::World; root::Bool=false)
    merge!(w.users, Dict("alice" => "Alice", "bob" => ""))
    repo, registry = repo!(w, "Owner/Foo.jl"), repo!(w, "JuliaRegistries/General")
    root && write_file(repo, "Project.toml", project(name="Root", uuid=reverse(UUID)))
    shas, trees = String[], Pair[]
    for i in 1:2
        write_file(repo, "lib/Foo/Project.toml", project(version="0.$i.0"))
        push!(shas, commit_all(repo, "2024-0$i-01T00:00:00Z", "feat: $i"))
        push!(trees, "0.$i.0" => tree(repo; subdir="lib/Foo"))
        commit(repo, "2024-0$i-02T00:00:00Z", "fix: elsewhere", "other" => string(i))
    end
    register(w, registry, trees)
    tag(repo, "Foo-v0.1.0", shas[1])
    push!(
        repo.pulls,
        pull(1, "2024-01-10T00:00:00Z", "Touches"; files=["a", "lib/Foo/b"]),
        pull(2, "2024-01-11T00:00:00Z", "Does not"; files=["lib/Foobar/b"]),
    )
    push!(repo.issues, item(3, "2024-01-12T00:00:00Z"))
    return repo, registry, shas
end

scenario("subdir_default") do w
    subdir(w)
    run_action(w, "subdir" => "lib/Foo")
end

scenario("subdir_root_package") do w
    _, registry, shas = subdir(w; root=true)
    registry_pr(registry, "0.2.0", shas[2]; notes="\n`````\nNotes\n`````\n")
    run_action(w, "subdir" => "lib/Foo")
end

# The registered commit is a later one with the same subdirectory tree.
scenario("subdir_registered_commit") do w
    repo, registry, = subdir(w)
    registry_pr(registry, "0.2.0", git(repo, "rev-parse", "HEAD"))
    run_action(w, "subdir" => "lib/Foo", "changelog" => "x")
end

scenario("subdir_registered_commit_gone") do w
    _, registry, = subdir(w)
    registry_pr(registry, "0.2.0", "0"^40)
    run_action(w, "subdir" => "lib/Foo", "changelog" => "x")
end

scenario("subdir_conventional") do w
    subdir(w)
    run_action(w, "subdir" => "lib/Foo", "changelog_format" => "conventional")
end

# 0.1.0 was registered and tagged before the package moved.
scenario("subdir_moved") do w
    repo, registry, shas = setup(w; versions=1)
    mkdir(joinpath(repo.work, "lib"))
    for path in ("Project.toml", "src")
        git(repo, "mv", path, "lib/$path")
    end
    write_file(repo, "lib/Project.toml", project(version="0.2.0"))
    commit_all(repo, "2024-02-01T00:00:00Z", "Move")
    register(w, registry, ["0.1.0" => tree(repo, shas[1]), "0.2.0" => tree(repo; subdir="lib")])
    run_action(w, "subdir" => "lib", "changelog" => "x")
end

scenario("subdir_release_branch") do w
    repo, registry, = subdir(w)
    git(repo, "checkout", "-q", "-b", "release-Foo-0.3.0")
    write_file(repo, "lib/Foo/Project.toml", project(version="0.3.0"))
    commit_all(repo, "2024-03-01T00:00:00Z", "0.3.0")
    register(w, registry, ["0.3.0" => tree(repo; subdir="lib/Foo")])
    git(repo, "checkout", "-q", "main")
    run_action(w, "subdir" => "lib/Foo", "branches" => "true", "changelog" => "x")
end

scenario("tag_prefix") do w
    setup(w)
    run_action(w, "tag_prefix" => "Pre")
end

scenario("tag_prefix_disabled") do w
    subdir(w)
    run_action(w, "subdir" => "lib/Foo", "tag_prefix" => "NO_PREFIX")
end

function ssh_key(w::World, password::String="")
    path = joinpath(w.root, "id")
    run(`ssh-keygen -q -t ed25519 -N $password -f $path`)
    return read(path, String)
end

scenario("ssh") do w
    setup(w)
    run_action(w, "ssh" => ssh_key(w), "changelog" => "x")
end

scenario("ssh_base64_password") do w
    setup(w)
    key = base64encode(ssh_key(w, "pass word"))
    run_action(w, "ssh" => key, "ssh_password" => "pass word", "changelog" => "x")
end

scenario("ssh_invalid") do w
    setup(w)
    run_action(w, "ssh" => "ssh-ed25519 AAAA!", "changelog" => "x")
end

scenario("ssh_public_key_base64") do w
    setup(w)
    run_action(w, "ssh" => base64encode("ssh-ed25519 AAAA"), "changelog" => "x")
end

function gpg_key(w::World, password::String="")
    home = joinpath(w.root, "keygen")
    mkdir(home; mode=0o700)
    gpg = `gpg --homedir $home --batch --pinentry-mode loopback --passphrase $password`
    quick = `$gpg --quick-generate-key "TagBot <t@example.com>" ed25519 sign`
    run(pipeline(quick; stdout=devnull, stderr=devnull))
    return read(pipeline(`$gpg --armor --export-secret-keys`; stderr=devnull), String)
end

scenario("gpg") do w
    setup(w)
    run_action(w, "gpg" => gpg_key(w), "changelog" => "x")
end

scenario("gpg_password") do w
    setup(w; versions=3)
    key = base64encode(gpg_key(w, "secret phrase"))
    run_action(w, "gpg" => key, "gpg_password" => "secret phrase", "changelog" => "x")
end

scenario("gpg_wrong_password") do w
    setup(w)
    run_action(w, "gpg" => gpg_key(w, "right"), "gpg_password" => "wrong", "changelog" => "x")
end

scenario("gitlab_tag_only") do w
    repo, registry, = setup(w)
    register(w, registry, ["0.2.0" => tree(repo)]; url="https://gitlab.test/Owner/Foo.jl.git")
    run_action(w, "release" => "false")
end

scenario("local_release") do w
    repo, = setup(w)
    add_items(repo)
    run_local(w, ["--repo", "Owner/Foo.jl", "--version", "0.2.0", "--token", TOKEN])
end

scenario("local_prompts") do w
    setup(w)
    args = ["--token", TOKEN, "--no-release", "--changelog=x"]
    run_local(w, args; stdin="Owner/Foo.jl\nv0.2.0\n")
end

scenario("local_unknown_version") do w
    setup(w)
    run_local(w, ["--repo=Owner/Foo.jl", "--version=9.9.9", "--token=$TOKEN"])
end

scenario("local_subdir_draft") do w
    subdir(w)
    args = ["--repo", "Owner/Foo.jl", "--version", "0.2.0", "--token", TOKEN]
    run_local(w, [args; "--subdir"; "lib/Foo"; "--draft"])
end

# The web service

http_event(method::String, path::String; body=nothing, type::String="text/html") = Dic(
    "httpMethod" => method, "path" => path, "body" => body,
    "headers" => Dic("Content-Type" => type), "queryStringParameters" => nothing,
)

scenario("web_pages") do w
    json = "application/json"
    run_web(
        w, "api", http_event("GET", "/"), http_event("GET", "/nope"),
        http_event("GET", "/nope"; type=json), http_event("GET", "/report"),
        http_event("GET", "/report"; type=json), http_event("POST", "/report"; type=json),
        http_event("POST", "/report"; type=json, body="{\"image\": 1}"),
    )
end

const RUN_PATH = "/repos/Owner/Foo.jl/actions/runs/123"

report(; kw...) = Dic(
    "image" => "img", "repo" => "Owner/Foo.jl", "stacktrace" => "Traceback:\n  in foo\nError: é",
    "run" => "https://github.com/Owner/Foo.jl/actions/runs/123",
    (string(k) => v for (k, v) in kw)...,
)

scenario("web_submit_report") do w
    body = report(version="1.2.3", extra="dropped")
    run_web(w, "api", http_event("POST", "/report"; type="application/json",
                                 body=JSON.json(body)))
end

# The API function's own errors have to give an answer too.
scenario("web_submit_report_fails") do w
    fail!(w, "POST", r"/invocations$", 403, Dic("message" => "Forbidden"))
    body = JSON.json(report())
    run_web(w, "api", http_event("POST", "/report"; type="application/json", body),
            http_event("POST", "/report"; body))
end

function reports_repo(w::World; status::String="in_progress", name::String="Owner/Foo.jl")
    w.runs[RUN_PATH] = Dic("status" => status, "repository" => Dic("full_name" => name))
    return repo!(w, "Owner/Reports")
end

scenario("web_new_report") do w
    repo = reports_repo(w)
    push!(repo.issues, item(1, nothing; body="```py\nSomething else entirely\n```"),
          item(2, nothing))
    run_web(w, "reports", report(version="1.2.3", manual_intervention_url="https://x.test/1"))
end

scenario("web_duplicate_report") do w
    repo = reports_repo(w)
    trace = "```py\nTraceback:\n  in fooo\nError: é\n```\n"
    push!(repo.issues, item(1, nothing; body="Repo: Other/Bar.jl\n$trace"))
    run_web(w, "reports", report())
end

scenario("web_duplicate_already_reported") do w
    repo = reports_repo(w)
    trace = "```py\n$(report()["stacktrace"])\n```\n"
    push!(repo.issues, item(1, nothing; body="Repo: Other/Bar.jl\n$trace",
                            comments=["Hi", "Repo: Owner/Foo.jl"]))
    run_web(w, "reports", report())
end

scenario("web_closed_duplicate") do w
    repo = reports_repo(w)
    push!(repo.issues, item(1, "2024-01-01T00:00:00Z"; body="```py\n$(report()["stacktrace"])\n```"))
    run_web(w, "reports", report())
end

scenario("web_rejected_reports") do w
    reports_repo(w; status="completed")
    other = "/repos/Owner/Other.jl/actions/runs/1"
    w.runs[other] = Dic("status" => "queued", "repository" => Dic("full_name" => "Evil/Repo"))
    url = "https://github.com"
    run_web(
        w, "reports", report(), report(run=""), report(run="https://example.com"),
        report(repo="Owner/Bar.jl"),
        report(run="$url/Owner/Foo.jl/actions/runs/404"),
        report(repo="Owner/Other.jl", run="$url/Owner/Other.jl/actions/runs/1"),
    )
end

scenario("web_reports_github_fails") do w
    reports_repo(w)
    fail!(w, "POST", r"/issues$", 403, NOT_ACCESSIBLE)
    run_web(w, "reports", report())
end
