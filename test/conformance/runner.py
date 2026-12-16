"""Runs TagBot as a black box against a `World` and records what it did."""

import json
import os
import re
import shlex
import subprocess
import sys

from pathlib import Path
from typing import Any, Dict, List, Optional

import yaml

from .world import World

HERE = Path(__file__).parent
ROOT = HERE.parent.parent
# The program that is run as `<python> -m tagbot.action`.
PYTHON = shlex.split(os.getenv("TAGBOT_PYTHON", sys.executable))
TOKEN = "gh-token"
# Log lines that depend on the implementation or on the time: response headers, rate
# limits, and the parts between chained tracebacks.
UNCOMPARED = (
    r"HTTPHeaderDict|\{'|Response headers|GitHub API rate limit"
    r"|urllib3\.|During handling of the above|The above exception"
)

with (ROOT / "action.yml").open() as f:
    DEFAULTS = {
        k: (
            json.dumps(v["default"])
            if v["default"] in (True, False)
            else str(v["default"])
        )
        for k, v in yaml.safe_load(f)["inputs"].items()
        if "default" in v
    }


def environment(world: World) -> Dict[str, str]:
    home = world.root / "home"
    tmp = world.root / "tmp"
    home.mkdir(exist_ok=True)
    tmp.mkdir(exist_ok=True)
    host = "gitlab.test" if world.gitlab else "github.test"
    remotes = world.root / "remotes"
    (home / ".gitconfig").write_text(
        f'[url "file://{remotes}/"]\n\tinsteadOf = https://oauth2:{TOKEN}@{host}/\n'
        "[advice]\n\tdetachedHead = false\n"
    )
    return {
        "PATH": f"{HERE / 'bin'}:{os.environ['PATH']}",
        "HOME": str(home),
        "TMPDIR": str(tmp),
        "LANG": "C.UTF-8",
        "PYTHONPATH": str(ROOT),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_COMMITTER_DATE": "2024-06-01T00:00:00Z",
        "TAGBOT_TEST_ROOT": str(world.root),
        "https_proxy": world.api,
        "no_proxy": "127.0.0.1",
        "REQUESTS_CA_BUNDLE": str(world.cert),
        "SSL_CERT_FILE": str(world.cert),
        "HOSTNAME": "container",
    }


def run_action(
    world: World,
    inputs: Dict[str, str],
    event: Optional[Dict[str, Any]] = None,
    env: Optional[Dict[str, str]] = None,
) -> Dict[str, Any]:
    """Run the action with the given inputs on top of the action's defaults."""
    values = {
        **DEFAULTS,
        "token": TOKEN,
        "github": "gitlab.test" if world.gitlab else "github.test",
        "github_api": world.api,
        "dispatch_delay": "0",
        **inputs,
    }
    event_path = world.root / "event.json"
    event_path.write_text(json.dumps(event or {}))
    full = {
        **environment(world),
        "GITHUB_ACTIONS": "true",
        "GITHUB_EVENT_NAME": "issue_comment",
        "GITHUB_EVENT_PATH": str(event_path),
        "GITHUB_REPOSITORY": "Owner/Foo.jl",
        "GITHUB_RUN_ID": "1234",
        **{f"INPUT_{k.upper()}": v for k, v in values.items()},
        **(env or {}),
    }
    return _run(world, ["-m", "tagbot.action"], full)


def run_local(world: World, args: List[str], stdin: str = "") -> Dict[str, Any]:
    """Run the command line interface."""
    api = ["--github", "github.test", "--github-api", world.api]
    return _run(world, ["-m", "tagbot.local", *api, *args], environment(world), stdin)


def _run(
    world: World, args: List[str], env: Dict[str, str], stdin: str = ""
) -> Dict[str, Any]:
    proc = subprocess.run(
        [*PYTHON, *args],
        env=env,
        cwd=world.root,
        input=stdin,
        capture_output=True,
        text=True,
        timeout=300,
    )
    result = {
        "exit": proc.returncode,
        "log": _log(world, proc.stdout),
        "repos": {name: _refs(world, name) for name in world.repos},
        "writes": world.writes,
        "reports": [_report(r) for r in world.reports],
        "tokens": world.tokens,
        "reads": len(world.reads),
    }
    ssh_log = world.root / "ssh.log"
    if ssh_log.exists():
        result["ssh"] = sorted(set(ssh_log.read_text().split()))
    clean: Dict[str, Any] = json.loads(_normalize(world, json.dumps(result)))
    clean["raw"] = proc.stdout + proc.stderr
    return clean


def _normalize(world: World, s: str) -> str:
    s = s.replace(world.api, "http://API").replace(str(world.root), "ROOT")
    s = re.sub(r"tagbot_(repo|registry|key|hosts|gpg)_\w+", r"tagbot_\1_X", s)
    s = re.sub(r"\b[0-9A-F]{40}\b", "FINGERPRINT", s)
    s = re.sub(r" Decoding error: [^\"]*", "", s)
    return re.sub(r"\d+\.\d\ds", "N.NNs", s)


def _log(world: World, out: str) -> List[str]:
    """Keep what users see: no debug messages, traces or request statistics."""
    lines = []
    in_trace = False
    for line in out.splitlines():
        if line.startswith("Traceback "):
            in_trace = True
            if lines[-1:] != ["<trace>"]:
                lines.append("<trace>")
        elif in_trace and (line.startswith(("::", "Response (")) or line == ""):
            in_trace = False
        line = re.sub(r"%0ATraceback .*", "<trace>", line)
        if in_trace or not line or line.startswith(("::debug", "Performance:")):
            continue
        if re.match(UNCOMPARED, line):
            continue
        lines.append(line)
    return lines


def _report(report: Dict[str, Any]) -> Dict[str, Any]:
    if "body" in report:
        body = {**report["body"]}
        # The trace differs between implementations, but must exist.
        body["stacktrace"] = bool(body["stacktrace"])
        body["version"] = bool(body["version"])
        return {**report, "body": body}
    return report


def _refs(world: World, name: str) -> Dict[str, Any]:
    """Describe the branches and tags of a remote repository."""
    repo = world.repos[name]
    fmt = "%(refname)"
    names = (repo.show("for-each-ref", f"--format={fmt}") or b"").decode().split()
    out: Dict[str, Any] = {}
    for ref in names:
        commit = (repo.show("rev-parse", f"{ref}^{{commit}}") or b"").decode().strip()
        kind = (repo.show("cat-file", "-t", ref) or b"").decode().strip()
        if kind != "tag":
            out[ref] = commit
            continue
        content = (repo.show("cat-file", "tag", ref) or b"").decode()
        header, _, message = content.partition("\n\n")
        message, signature, _ = message.partition("-----BEGIN PGP SIGNATURE-----")
        tagger = re.search(r"^tagger (.*)$", header, re.MULTILINE)
        out[ref] = {
            "commit": commit,
            "tagger": tagger[1] if tagger else None,
            "message": message,
            "signed": bool(signature),
        }
    return out
