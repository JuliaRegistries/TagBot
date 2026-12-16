"""The situations TagBot is tested in. Each runs it once and returns a record."""

import base64
import subprocess

from typing import Any, Callable, Dict, List, Optional, Tuple

from .runner import TOKEN, run_action, run_local
from .world import UUID, WEB, Repo, World

Result = Dict[str, Any]
SCENARIOS: Dict[str, Callable[[World], Result]] = {}

FULL_TEMPLATE = """\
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


def scenario(f: Callable[[World], Result]) -> Callable[[World], Result]:
    SCENARIOS[f.__name__] = f
    return f


def project(name: str = "Foo", uuid: str = UUID, version: str = "1.0.0") -> str:
    return f'name = "{name}"\nuuid = "{uuid}"\nversion = "{version}"\n'


def item(number: int, closed: Optional[str], title: str = "", **kw: Any) -> Any:
    title = title or f"Title {number}"
    return {"number": number, "title": title, "closed_at": closed, "user": "alice"} | kw


def pull(number: int, merged: Optional[str], title: str = "", **kw: Any) -> Any:
    out = item(number, merged, title, base="main", merged_at=merged, merger="bob")
    return out | kw


def setup(
    world: World, versions: int = 2, tagged: int = 1, private: bool = False
) -> Tuple[Repo, Repo, List[str]]:
    """A package with versions 0.1.0, 0.2.0, ..., of which the first are tagged."""
    world.users = {"alice": "Alice A.", "bob": "", "carol": "Carol Ünïcode"}
    repo = world.repo("Owner/Foo.jl", private=private)
    registry = world.repo("JuliaRegistries/General")
    shas, trees = [], {}
    for i in range(1, versions + 1):
        repo.commit(f"2024-0{i}-01T11:00:00Z", f"Work {i}", {"src/Foo.jl": f"# {i}\n"})
        sha = repo.commit(
            f"2024-0{i}-01T12:00:00Z",
            f"Version 0.{i}.0",
            {"Project.toml": project(version=f"0.{i}.0")},
        )
        shas.append(sha)
        trees[f"0.{i}.0"] = repo.tree(sha)
        if i <= tagged:
            tag(repo, f"v0.{i}.0", sha)
    world.register(registry, trees)
    return repo, registry, shas


def tag(repo: Repo, name: str, sha: str, release: bool = True) -> None:
    date = repo.git("log", "-1", "--format=%cI", sha)
    repo.git("tag", "-a", "-m", name, name, sha, date=date)
    repo.push()
    if release:
        repo.releases.append({"tag_name": name, "created_at": date, "name": name})


def add_items(repo: Repo) -> None:
    """Issues and pull requests around the second version's time range."""
    repo.pulls += [
        pull(1, "2023-12-30T00:00:00Z", "Before the first version"),
        pull(2, "2024-01-10T00:00:00Z", 'Add *things* & <stuff> "quoted" 🎉'),
        pull(3, None, "Closed unmerged", closed_at="2024-01-11T00:00:00Z"),
        pull(4, "2024-01-12T00:00:00Z", "Skipped", labels=["Skip-Changelog"]),
        pull(5, "2024-01-13T00:00:00Z", "By a bot", user="Copilot", labels=["a", "b"]),
        pull(6, "2024-02-01T12:00:30Z", "Just after the commit", user="carol"),
        pull(7, "2024-02-01T12:05:00Z", "Too late"),
        pull(8, None, "Still open"),
    ]
    repo.issues += [
        item(20, "2024-01-15T00:00:00Z", "A bug", labels=["bug"], closer="carol"),
        item(21, "2024-01-16T00:00:00Z", "Question", labels=["question"]),
        item(22, "2024-01-17T00:00:00Z", "Plain", body="Body\nlines", closer="bob"),
        item(23, "2024-03-17T00:00:00Z", "Later"),
        item(24, None, "Open"),
    ]


@scenario
def release_default(world: World) -> Result:
    repo, registry, shas = setup(world)
    add_items(repo)
    world.registry_pr(registry, "0.2.0", shas[1], "\n`````\n## Notes\n\n- `x`\n`````\n")
    return run_action(world, {})


@scenario
def release_full_template(world: World) -> Result:
    repo, registry, shas = setup(world)
    add_items(repo)
    world.registry_pr(registry, "0.2.0", shas[1], "\n> Old style\n> notes\n")
    return run_action(world, {"changelog": FULL_TEMPLATE})


@scenario
def release_many_items(world: World) -> Result:
    repo, _, _ = setup(world)
    repo.pulls += [pull(n, "2024-01-10T00:00:00Z") for n in range(1, 26)]
    repo.issues += [item(n, "2024-01-11T00:00:00Z") for n in range(31, 41)]
    return run_action(world, {})


@scenario
def first_release(world: World) -> Result:
    repo, _, _ = setup(world, versions=1, tagged=0)
    add_items(repo)
    return run_action(world, {})


@scenario
def changelog_ignore(world: World) -> Result:
    repo, _, _ = setup(world)
    add_items(repo)
    return run_action(world, {"changelog_ignore": "BUG,a"})


@scenario
def backfill(world: World) -> Result:
    repo, _, shas = setup(world, versions=4, tagged=0)
    add_items(repo)
    tag(repo, "v0.2.0", shas[1])
    return run_action(world, {})


@scenario
def backfill_older_than_existing(world: World) -> Result:
    repo, _, shas = setup(world, versions=3, tagged=1)
    tag(repo, "v0.3.0", shas[2], release=False)
    return run_action(world, {})


@scenario
def previous_tag_without_release(world: World) -> Result:
    repo, _, shas = setup(world, versions=2, tagged=0)
    add_items(repo)
    tag(repo, "v0.1.0", shas[0], release=False)
    return run_action(world, {})


@scenario
def not_registered(world: World) -> Result:
    setup(world)
    world.versions.clear()
    registry = world.repos["JuliaRegistries/General"]
    world.register(registry, {}, name="Bar", uuid=UUID[::-1])
    return run_action(world, {})


@scenario
def registered_elsewhere(world: World) -> Result:
    _, registry, _ = setup(world)
    world.register(registry, {}, url=f"{WEB}/Other/Foo.jl.git")
    return run_action(world, {})


@scenario
def no_project(world: World) -> Result:
    repo, _, _ = setup(world)
    repo.git("rm", "-q", "Project.toml")
    repo.commit_all("2024-05-01T00:00:00Z", "Remove")
    return run_action(world, {})


@scenario
def invalid_project(world: World) -> Result:
    repo, _, _ = setup(world)
    repo.commit("2024-05-01T00:00:00Z", "Break", {"Project.toml": "name = \n"})
    return run_action(world, {})


@scenario
def julia_project_toml_and_cases(world: World) -> Result:
    repo, registry, _ = setup(world)
    repo.git("rm", "-q", "Project.toml")
    text = project(uuid=UUID.upper())
    sha = repo.commit("2024-05-01T00:00:00Z", "Rename", {"JuliaProject.toml": text})
    url = f"{WEB}/oWNER/fOO.jl"
    world.register(registry, {"1.0.0": repo.tree(sha)}, url=url)
    return run_action(world, {})


@scenario
def no_new_versions(world: World) -> Result:
    setup(world, tagged=2)
    return run_action(world, {})


@scenario
def no_token(world: World) -> Result:
    setup(world)
    return run_action(world, {"token": ""})


@scenario
def event_inputs(world: World) -> Result:
    setup(world)
    event = {"inputs": {"changelog": "From event", "draft": "", "user": "U"}}
    env = {"GITHUB_EVENT_NAME": "schedule"}
    return run_action(world, {"changelog": "x", "email": "e@x"}, event, env)


@scenario
def invalid_changelog_format(world: World) -> Result:
    setup(world)
    return run_action(world, {"changelog_format": "Fancy"})


@scenario
def registry_inaccessible(world: World) -> Result:
    setup(world)
    return run_action(world, {"registry": "Private/Registry"})


@scenario
def registry_token(world: World) -> Result:
    setup(world)
    return run_action(world, {"registry_token": "registry-token"})


@scenario
def registry_ssh(world: World) -> Result:
    repo, registry, _ = setup(world)
    world.fail("GET", "^/repos/JuliaRegistries/General$", 404, {"message": "Not Found"})
    return run_action(world, {"registry_ssh": ssh_key(world)})


@scenario
def yanked(world: World) -> Result:
    repo, registry, shas = setup(world)
    trees = {f"0.{i + 1}.0": repo.tree(s) for i, s in enumerate(shas)}
    world.register(registry, trees, yanked=("0.2.0",))
    return run_action(world, {})


@scenario
def tree_not_found(world: World) -> Result:
    repo, registry, shas = setup(world)
    world.register(registry, {"0.2.0": "0" * 40, "0.3.0": "1" * 40})
    world.registry_pr(registry, "0.2.0", shas[1])
    return run_action(world, {})


@scenario
def commit_only_in_registry_pr(world: World) -> Result:
    """Only one of the new versions has a commit that is still on a branch."""
    unreachable_commit(world)
    return run_action(world, {"changelog": "x"})


@scenario
def commit_only_in_registry_pr_draft(world: World) -> Result:
    unreachable_commit(world)
    return run_action(world, {"draft": "true"})


def unreachable_commit(world: World) -> None:
    repo, registry, shas = setup(world, tagged=1)
    repo.git("checkout", "-q", "--detach")
    repo.write("src/Foo.jl", "# unreachable\n")
    repo.git("add", "--all")
    repo.git("commit", "-q", "-m", "Gone", date="2024-03-01T00:00:00Z")
    sha = repo.git("rev-parse", "HEAD")
    repo.git("push", "-q", "origin", "HEAD:refs/pull/1/head")
    world.register(registry, {"0.2.0": repo.tree(shas[1]), "0.3.0": repo.tree(sha)})
    world.registry_pr(registry, "0.3.0", sha)


@scenario
def prerelease_and_build_versions(world: World) -> Result:
    repo, registry, shas = setup(world, versions=3, tagged=1)
    trees = [repo.tree(s) for s in shas]
    world.register(
        registry,
        {"0.10.0": trees[2], "0.2.0-rc.1": trees[1], "0.1.0": trees[0]},
    )
    return run_action(world, {})


def release_branch(world: World, merged: bool, diverged: bool) -> Repo:
    repo, _, _ = setup(world)
    repo.git("checkout", "-q", "-b", "release-0.2.0")
    if not merged:
        repo.commit("2024-02-02T00:00:00Z", "On branch", {"a": "a"})
    repo.push()
    repo.git("checkout", "-q", "main")
    if diverged:
        repo.commit("2024-02-03T00:00:00Z", "On main", {"b": "b"})
    return repo


@scenario
def branches_missing(world: World) -> Result:
    setup(world)
    return run_action(world, {"branches": "true"})


@scenario
def branches_merged(world: World) -> Result:
    release_branch(world, merged=True, diverged=False)
    return run_action(world, {"branches": "true"})


@scenario
def branches_fast_forward(world: World) -> Result:
    release_branch(world, merged=False, diverged=False)
    return run_action(world, {"branches": "true"})


@scenario
def branches_pull_request(world: World) -> Result:
    release_branch(world, merged=False, diverged=True)
    return run_action(world, {"branches": "true"})


@scenario
def branches_existing_pull_request(world: World) -> Result:
    repo = release_branch(world, merged=False, diverged=True)
    repo.pulls.append(pull(1, None, head="release-0.2.0"))
    return run_action(world, {"branches": "true"})


def backport(world: World) -> Tuple[Repo, Repo, str]:
    """0.1.1 is released from its own branch, after 0.2.0."""
    repo, registry, shas = setup(world, tagged=2)
    repo.git("checkout", "-q", "-b", "backports", shas[0])
    text = project(version="0.1.1")
    sha = repo.commit("2024-03-01T00:00:00Z", "Fix", {"Project.toml": text})
    repo.git("checkout", "-q", "main")
    world.register(registry, {"0.1.1": repo.tree(sha)})
    repo.pulls += [
        pull(1, "2024-01-20T00:00:00Z", "Early backport", base="backports"),
        pull(2, "2024-02-20T00:00:00Z", "On main"),
        pull(3, "2024-02-21T00:00:00Z", "Backport", base="backports"),
    ]
    repo.issues += [item(5, "2024-01-21T00:00:00Z"), item(6, "2024-02-22T00:00:00Z")]
    return repo, registry, sha


@scenario
def backport_default(world: World) -> Result:
    backport(world)
    return run_action(world, {})


@scenario
def backport_full_template(world: World) -> Result:
    backport(world)
    return run_action(world, {"changelog": FULL_TEMPLATE, "branch": "backports"})


@scenario
def branch_from_registry_pr(world: World) -> Result:
    _, registry, sha = backport(world)
    world.registry_pr(registry, "0.1.1", sha, branch="backports")
    return run_action(world, {"changelog": "x"})


@scenario
def release_branch_preferred(world: World) -> Result:
    """The release commit and a later commit elsewhere have the same tree."""
    repo, _, shas = setup(world)
    repo.git("checkout", "-q", "-b", "release")
    repo.push()
    repo.git("checkout", "-q", "main")
    repo.commit("2024-03-01T00:00:00Z", "Same tree")
    return run_action(world, {"branch": "release", "changelog": "x"})


@scenario
def release_branch_not_found(world: World) -> Result:
    setup(world)
    return run_action(world, {"branch": "missing", "changelog": "x"})


@scenario
def format_github(world: World) -> Result:
    setup(world)
    return run_action(world, {"changelog_format": "github"})


def conventional_commits(repo: Repo, registry: Repo, world: World) -> None:
    for i, message in enumerate(
        [
            "feat(api)!: new API",
            "fix: a bug | with pipe",
            "perf!: faster",
            "docs: words",
            "unknown: type",
            "Not conventional",
            "chore: BREAKING CHANGE here",
            "FEAT: capitals",
        ]
    ):
        repo.commit(f"2024-03-0{i + 1}T00:00:00Z", message, {"n": str(i)})
    trees = {"0.2.0": repo.tree("v0.2.0"), "0.3.0": repo.tree()}
    world.register(registry, trees)


@scenario
def format_conventional(world: World) -> Result:
    repo, registry, _ = setup(world, tagged=2)
    conventional_commits(repo, registry, world)
    return run_action(world, {"changelog_format": "conventional"})


@scenario
def format_conventional_first(world: World) -> Result:
    setup(world, versions=1, tagged=0)
    return run_action(world, {"changelog_format": "conventional"})


@scenario
def tag_only(world: World) -> Result:
    setup(world, versions=3)
    return run_action(world, {"release": "false"})


@scenario
def draft(world: World) -> Result:
    setup(world)
    return run_action(world, {"draft": "yes"})


@scenario
def draft_without_release(world: World) -> Result:
    setup(world)
    return run_action(world, {"draft": "true", "release": "no"})


@scenario
def release_in_list(world: World) -> Result:
    repo, _, _ = setup(world)
    repo.releases.append({"tag_name": "v0.2.0", "created_at": "2024-02-02T00:00:00Z"})
    return run_action(world, {})


@scenario
def release_already_exists(world: World) -> Result:
    setup(world)
    errors = [{"resource": "Release", "code": "already_exists", "field": "tag_name"}]
    body = {"message": "Validation Failed", "errors": errors}
    world.fail("POST", "/releases$", 422, body)
    return run_action(world, {"changelog": "x"})


@scenario
def release_forbidden(world: World) -> Result:
    setup(world, versions=3)
    body = {"message": "Resource not accessible by integration"}
    world.fail("POST", "/releases$", 403, body)
    return run_action(world, {"changelog": "x"})


@scenario
def release_forbidden_existing_issue(world: World) -> Result:
    repo, _, _ = setup(world)
    title = "TagBot: Manual intervention needed for releases"
    repo.issues.append(item(7, None, title))
    body = {"message": "Resource not accessible by integration"}
    world.fail("POST", "/releases$", 403, body)
    return run_action(world, {"changelog": "x"})


@scenario
def release_bad_credentials(world: World) -> Result:
    setup(world)
    world.fail("POST", "/releases$", 401, {"message": "Bad credentials"})
    return run_action(world, {"changelog": "x"})


@scenario
def release_validation_failed(world: World) -> Result:
    setup(world)
    world.fail("POST", "/releases$", 422, {"message": "Validation Failed"})
    return run_action(world, {"changelog": "x"})


def reject_push(repo: Repo, message: str) -> None:
    hook = repo.bare / "hooks" / "pre-receive"
    hook.parent.mkdir(exist_ok=True)
    hook.write_text(f'#!/bin/sh\necho "{message}" >&2\nexit 1\n')
    hook.chmod(0o755)


WORKFLOW_ERROR = (
    "refusing to allow a GitHub App to create or update workflow "
    "\\`.github/workflows/CI.yml\\` without \\`workflows\\` permission"
)


@scenario
def push_rejected_workflow(world: World) -> Result:
    repo, _, _ = setup(world)
    reject_push(repo, WORKFLOW_ERROR)
    return run_action(world, {"changelog": "x"})


@scenario
def push_rejected_tag_only(world: World) -> Result:
    repo, _, _ = setup(world)
    repo.labels.append("tagbot-manual")
    reject_push(repo, "Permission to Owner/Foo.jl denied to github-actions[bot]. 403")
    return run_action(world, {"release": "false"})


@scenario
def push_rejected_no_issue_permission(world: World) -> Result:
    repo, _, _ = setup(world)
    reject_push(repo, "git@github.com: Permission denied (publickey).")
    body = {"message": "Resource not accessible by integration"}
    world.fail("POST", "/(issues|labels)$", 403, body)
    return run_action(world, {"changelog": "x"})


@scenario
def tag_exists_on_remote_only(world: World) -> Result:
    """The tag appears after the tags were listed."""
    repo, _, shas = setup(world)
    tag(repo, "v0.2.0", shas[1], release=False)
    world.fail("GET", "/git/matching-refs/", 200, [])
    return run_action(world, {"changelog": "x"})


@scenario
def tag_list_fails(world: World) -> Result:
    setup(world)
    body = {"message": "Gone"}
    world.fail("GET", "/git/matching-refs/", 410, body)
    return run_action(world, {"changelog": "x"})


@scenario
def search_fails(world: World) -> Result:
    repo, _, _ = setup(world)
    add_items(repo)
    world.fail("GET", "^/search/issues", 422, {"message": "Validation Failed"})
    return run_action(world, {})


@scenario
def transient_server_errors(world: World) -> Result:
    setup(world)
    world.fail("GET", "/contents/Project.toml", 502, {"message": "Server Error"}, 2)
    world.fail("POST", "/releases$", 500, {"message": "Server Error"}, 2)
    return run_action(world, {"changelog": "x"})


@scenario
def server_error(world: World) -> Result:
    setup(world)
    world.fail("GET", "/contents/Project.toml", 503, {"message": "Unavailable"})
    return run_action(world, {})


@scenario
def html_error_page(world: World) -> Result:
    setup(world)
    world.fail("GET", "/contents/Project.toml", 400, "<html>Bad request</html>")
    return run_action(world, {})


@scenario
def bad_credentials(world: World) -> Result:
    setup(world)
    world.fail("GET", ".", 401, {"message": "Bad credentials"})
    return run_action(world, {})


@scenario
def forbidden(world: World) -> Result:
    setup(world)
    world.fail("GET", "/contents/Project.toml", 403, {"message": "Nope"})
    return run_action(world, {})


@scenario
def resource_not_accessible(world: World) -> Result:
    setup(world)
    body = {"message": "Resource not accessible by integration"}
    world.fail("GET", "/contents/Project.toml", 403, body)
    return run_action(world, {})


@scenario
def rate_limited_once(world: World) -> Result:
    setup(world)
    body = {"message": "API rate limit exceeded for installation"}
    world.fail("GET", "/contents/Project.toml", 403, body, 1)
    return run_action(world, {"changelog": "x"})


@scenario
def unexpected_error(world: World) -> Result:
    _, registry, _ = setup(world)
    registry.write("F/Foo/Versions.toml", '["1.0.0"]\nyanked = true\n')
    registry.commit_all("2024-05-02T00:00:00Z", "Break")
    return run_action(world, {})


@scenario
def unexpected_error_private(world: World) -> Result:
    _, registry, _ = setup(world, private=True)
    registry.write("F/Foo/Versions.toml", '["1.0.0"]\nyanked = true\n')
    registry.commit_all("2024-05-02T00:00:00Z", "Break")
    return run_action(world, {})


@scenario
def registry_pulls_forbidden(world: World) -> Result:
    setup(world)
    path = "^/repos/JuliaRegistries/General/pulls"
    world.fail("GET", path, 403, {"message": "Resource not accessible"})
    return run_action(world, {})


@scenario
def dispatch(world: World) -> Result:
    setup(world, versions=3)
    return run_action(world, {"dispatch": "true", "changelog": "x"})


@scenario
def dispatch_rejected(world: World) -> Result:
    setup(world)
    world.fail("POST", "/dispatches$", 422, {"message": "Validation Failed"})
    return run_action(world, {"dispatch": "true", "changelog": "x"})


@scenario
def template_error(world: World) -> Result:
    setup(world)
    return run_action(world, {"changelog": "{% if %}"})


def subdir(world: World, root: bool) -> Tuple[Repo, Repo, List[str]]:
    """A package in lib/Foo, next to another one or at the repository root."""
    world.users = {"alice": "Alice", "bob": ""}
    repo = world.repo("Owner/Foo.jl")
    registry = world.repo("JuliaRegistries/General")
    if root:
        repo.write("Project.toml", project("Root", UUID[::-1]))
    shas, trees = [], {}
    for i in (1, 2):
        repo.write("lib/Foo/Project.toml", project(version=f"0.{i}.0"))
        shas.append(repo.commit_all(f"2024-0{i}-01T00:00:00Z", f"feat: {i}"))
        trees[f"0.{i}.0"] = repo.tree(subdir="lib/Foo")
        repo.commit(f"2024-0{i}-02T00:00:00Z", "fix: elsewhere", {"other": str(i)})
    world.register(registry, trees)
    tag(repo, "Foo-v0.1.0", shas[0])
    repo.pulls += [
        pull(1, "2024-01-10T00:00:00Z", "Touches", files=["a", "lib/Foo/b"]),
        pull(2, "2024-01-11T00:00:00Z", "Does not", files=["lib/Foobar/b"]),
    ]
    repo.issues.append(item(3, "2024-01-12T00:00:00Z"))
    return repo, registry, shas


@scenario
def subdir_default(world: World) -> Result:
    subdir(world, root=False)
    return run_action(world, {"subdir": "lib/Foo"})


@scenario
def subdir_root_package(world: World) -> Result:
    _, registry, shas = subdir(world, root=True)
    world.registry_pr(registry, "0.2.0", shas[1], "\n`````\nNotes\n`````\n")
    return run_action(world, {"subdir": "lib/Foo"})


@scenario
def subdir_registered_commit(world: World) -> Result:
    """The registered commit is a later one with the same subdirectory tree."""
    repo, registry, _ = subdir(world, root=False)
    world.registry_pr(registry, "0.2.0", repo.git("rev-parse", "HEAD"))
    return run_action(world, {"subdir": "lib/Foo", "changelog": "x"})


@scenario
def subdir_registered_commit_gone(world: World) -> Result:
    _, registry, _ = subdir(world, root=False)
    world.registry_pr(registry, "0.2.0", "0" * 40)
    return run_action(world, {"subdir": "lib/Foo", "changelog": "x"})


@scenario
def subdir_conventional(world: World) -> Result:
    subdir(world, root=False)
    inputs = {"subdir": "lib/Foo", "changelog_format": "conventional"}
    return run_action(world, inputs)


@scenario
def subdir_moved(world: World) -> Result:
    """0.1.0 was registered and tagged before the package moved."""
    repo, registry, shas = setup(world, versions=1)
    (repo.work / "lib").mkdir()
    for path in ("Project.toml", "src"):
        repo.git("mv", path, f"lib/{path}")
    repo.write("lib/Project.toml", project(version="0.2.0"))
    repo.commit_all("2024-02-01T00:00:00Z", "Move")
    trees = {"0.1.0": repo.tree(shas[0]), "0.2.0": repo.tree(subdir="lib")}
    world.register(registry, trees)
    return run_action(world, {"subdir": "lib", "changelog": "x"})


@scenario
def subdir_release_branch(world: World) -> Result:
    repo, registry, _ = subdir(world, root=False)
    repo.git("checkout", "-q", "-b", "release-Foo-0.3.0")
    repo.write("lib/Foo/Project.toml", project(version="0.3.0"))
    repo.commit_all("2024-03-01T00:00:00Z", "0.3.0")
    world.register(registry, {"0.3.0": repo.tree(subdir="lib/Foo")})
    repo.git("checkout", "-q", "main")
    inputs = {"subdir": "lib/Foo", "branches": "true", "changelog": "x"}
    return run_action(world, inputs)


@scenario
def tag_prefix(world: World) -> Result:
    repo, _, shas = setup(world)
    return run_action(world, {"tag_prefix": "Pre"})


@scenario
def tag_prefix_disabled(world: World) -> Result:
    subdir(world, root=False)
    return run_action(world, {"subdir": "lib/Foo", "tag_prefix": "NO_PREFIX"})


def ssh_key(world: World, password: str = "") -> str:
    path = world.root / "id"
    cmd = ["ssh-keygen", "-q", "-t", "ed25519", "-N", password, "-f", str(path)]
    subprocess.run(cmd, check=True)
    return path.read_text()


@scenario
def ssh(world: World) -> Result:
    setup(world)
    return run_action(world, {"ssh": ssh_key(world), "changelog": "x"})


@scenario
def ssh_base64_password(world: World) -> Result:
    setup(world)
    key = base64.b64encode(ssh_key(world, "pass word").encode()).decode()
    inputs = {"ssh": key, "ssh_password": "pass word", "changelog": "x"}
    return run_action(world, inputs)


@scenario
def ssh_invalid(world: World) -> Result:
    setup(world)
    return run_action(world, {"ssh": "ssh-ed25519 AAAA!", "changelog": "x"})


@scenario
def ssh_public_key_base64(world: World) -> Result:
    setup(world)
    key = base64.b64encode(b"ssh-ed25519 AAAA").decode()
    return run_action(world, {"ssh": key, "changelog": "x"})


def gpg_key(world: World, password: str = "") -> str:
    home = world.root / "keygen"
    home.mkdir(mode=0o700)
    gpg = ["gpg", "--homedir", str(home), "--batch", "--pinentry-mode", "loopback"]
    gpg += ["--passphrase", password]
    quick = ["--quick-generate-key", "TagBot <t@example.com>", "ed25519", "sign"]
    subprocess.run([*gpg, *quick], check=True, capture_output=True)
    export = [*gpg, "--armor", "--export-secret-keys"]
    return subprocess.run(export, check=True, capture_output=True, text=True).stdout


@scenario
def gpg(world: World) -> Result:
    setup(world)
    return run_action(world, {"gpg": gpg_key(world), "changelog": "x"})


@scenario
def gpg_password(world: World) -> Result:
    setup(world, versions=3)
    key = base64.b64encode(gpg_key(world, "secret phrase").encode()).decode()
    inputs = {"gpg": key, "gpg_password": "secret phrase", "changelog": "x"}
    return run_action(world, inputs)


@scenario
def gpg_wrong_password(world: World) -> Result:
    setup(world)
    inputs = {"gpg": gpg_key(world, "right"), "gpg_password": "wrong"}
    return run_action(world, {**inputs, "changelog": "x"})


@scenario
def gitlab_tag_only(world: World) -> Result:
    _, registry, _ = setup(world)
    world.register(registry, _trees(world), url="https://gitlab.test/Owner/Foo.jl.git")
    return run_action(world, {"release": "false"})


def _trees(world: World) -> Dict[str, str]:
    repo = world.repos["Owner/Foo.jl"]
    return {"0.2.0": repo.tree()}


@scenario
def local_release(world: World) -> Result:
    repo, _, _ = setup(world)
    add_items(repo)
    args = ["--repo", "Owner/Foo.jl", "--version", "0.2.0", "--token", TOKEN]
    return run_local(world, args)


@scenario
def local_prompts(world: World) -> Result:
    setup(world)
    args = ["--token", TOKEN, "--no-release", "--changelog=x"]
    return run_local(world, args, "Owner/Foo.jl\nv0.2.0\n")


@scenario
def local_unknown_version(world: World) -> Result:
    setup(world)
    args = ["--repo=Owner/Foo.jl", "--version=9.9.9", f"--token={TOKEN}"]
    return run_local(world, args)


@scenario
def local_subdir_draft(world: World) -> Result:
    subdir(world, root=False)
    args = ["--repo", "Owner/Foo.jl", "--version", "0.2.0", "--token", TOKEN]
    return run_local(world, [*args, "--subdir", "lib/Foo", "--draft"])
