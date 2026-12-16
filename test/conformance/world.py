"""A fake GitHub (or GitLab) backed by real Git repositories on disk.

TagBot runs against it as a black box, so any implementation can be tested.
"""

import base64
import hashlib
import json
import os
import re
import signal
import ssl
import subprocess
import threading

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qs, unquote, urlsplit

HOST = "github.test"
WEB = f"https://{HOST}"
# Less than the 100 of GitHub, to test several pages with few items.
MAX_PAGE = 20
UUID = "abcdef01-1111-4222-8333-444455556666"


class Repo:
    """A bare repository with a work tree to make commits in."""

    def __init__(self, root: Path, name: str, branch: str, private: bool) -> None:
        self.name = name
        self.branch = branch
        self.private = private
        self.bare = root / "remotes" / f"{name}.git"
        self.work = root / "work" / name
        self.pulls: List[Dict[str, Any]] = []
        self.issues: List[Dict[str, Any]] = []
        self.releases: List[Dict[str, Any]] = []
        self.labels: List[str] = []
        self.work.mkdir(parents=True)
        self.git("init", "-q", "--bare", "-b", branch, str(self.bare))
        self.git("init", "-q", "-b", branch)
        self.git("remote", "add", "origin", str(self.bare))

    def git(self, *args: str, date: str = "2024-01-01T00:00:00Z") -> str:
        proc = self.run(self.work, args, date)
        proc.check_returncode()
        return proc.stdout.decode().strip()

    def run(
        self, directory: Path, args: Tuple[str, ...], date: str = ""
    ) -> "subprocess.CompletedProcess[bytes]":
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.work),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Author",
            "GIT_AUTHOR_EMAIL": "author@example.com",
            "GIT_COMMITTER_NAME": "Author",
            "GIT_COMMITTER_EMAIL": "author@example.com",
            "GIT_AUTHOR_DATE": date,
            "GIT_COMMITTER_DATE": date,
        }
        cmd = ["git", "-C", str(directory), *args]
        return subprocess.run(cmd, env=env, capture_output=True)

    def show(self, *args: str) -> Optional[bytes]:
        """Run a Git command in the bare repository, or return None if it fails."""
        proc = self.run(self.bare, args)
        return proc.stdout if proc.returncode == 0 else None

    def commit(
        self,
        date: str,
        message: str = "Change",
        files: Optional[Dict[str, str]] = None,
    ) -> str:
        """Write files, then commit and push everything."""
        for path, content in (files or {}).items():
            self.write(path, content)
        return self.commit_all(date, message)

    def write(self, path: str, content: str) -> None:
        dest = self.work / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(content)

    def commit_all(self, date: str, message: str) -> str:
        self.git("add", "--all")
        self.git("commit", "-q", "--allow-empty", "-m", message, date=date)
        self.push()
        return self.git("rev-parse", "HEAD")

    def push(self) -> None:
        self.git("push", "-q", "origin", "HEAD", "--tags")

    def tree(self, rev: str = "HEAD", subdir: str = "") -> str:
        return self.git("rev-parse", f"{rev}:{subdir}")


class World:
    """All server-side state of one scenario."""

    def __init__(self, root: Path, gitlab: bool = False) -> None:
        self.root = root
        self.gitlab = gitlab
        self.repos: Dict[str, Repo] = {}
        self.users: Dict[str, str] = {}
        self.writes: List[Dict[str, Any]] = []
        self.reads: List[str] = []
        self.reports: List[Any] = []
        # Which token was used for which repository.
        self.tokens: Dict[str, List[str]] = {}
        # (method, path regex, status, body, remaining count)
        self.failures: List[List[Any]] = []
        self.versions: Dict[str, Dict[str, Any]] = {}
        self.cert = root / "cert.pem"
        self.key = root / "key.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes"]
            + ["-days", "2", "-subj", "/CN=julia-tagbot.com"]
            + ["-addext", "subjectAltName=DNS:julia-tagbot.com"]
            + ["-keyout", str(self.key), "-out", str(self.cert)],
            check=True,
            capture_output=True,
        )
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _handler(self))
        self.server.daemon_threads = True
        self.api = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        agents = self.root / "agents"
        if agents.exists():
            for pid in re.findall(r"SSH_AGENT_PID=(\d+)", agents.read_text()):
                os.kill(int(pid), signal.SIGTERM)

    def repo(self, name: str, branch: str = "main", private: bool = False) -> Repo:
        self.repos[name] = Repo(self.root, name, branch, private)
        return self.repos[name]

    def fail(
        self, method: str, path: str, status: int, body: Any, times: int = 10**6
    ) -> None:
        self.failures.append([method, path, status, body, times])

    def register(
        self,
        registry: Repo,
        versions: Dict[str, str],
        name: str = "Foo",
        uuid: str = UUID,
        url: str = f"{WEB}/Owner/Foo.jl.git",
        yanked: Tuple[str, ...] = (),
    ) -> None:
        """Write a package and its version => tree mapping to a registry."""
        path = f"{name[0]}/{name}"
        self.versions[path] = {"name": name, "uuid": uuid}
        packages = "\n".join(
            f'{p["uuid"]} = {{ name = "{p["name"]}", path = "{k}" }}'
            for k, p in self.versions.items()
        )
        registry.write("Registry.toml", f'name = "General"\n\n[packages]\n{packages}\n')
        registry.write(
            f"{path}/Package.toml",
            f'name = "{name}"\nuuid = "{uuid}"\nrepo = "{url}"\n',
        )
        registry.write(
            f"{path}/Versions.toml",
            "\n".join(
                f'["{v}"]\ngit-tree-sha1 = "{t}"\n'
                + ("yanked = true\n" if v in yanked else "")
                for v, t in versions.items()
            ),
        )
        registry.commit_all("2024-01-01T00:00:00Z", "Register")

    def registry_pr(
        self,
        registry: Repo,
        version: str,
        commit: str,
        notes: Optional[str] = None,
        branch: Optional[str] = None,
        name: str = "Foo",
        uuid: str = UUID,
        url: str = f"{WEB}/Owner/Foo.jl.git",
    ) -> None:
        digest = hashlib.sha256(url.encode()).hexdigest()[:10]
        body = f"- Registering package: {name}\n- Version: v{version}\n"
        body += f"- Commit: {commit}\n- Reviewed by: @someone\n"
        if branch:
            body += f"- Branch: {branch}\n"
        if notes is not None:
            body += f"<!-- BEGIN RELEASE NOTES -->{notes}<!-- END RELEASE NOTES -->\n"
        number = len(registry.pulls) + 1
        registry.pulls.append(
            {
                "number": number,
                "title": f"New version: {name} v{version}",
                "body": body,
                "head": f"registrator-{name.lower()}-{uuid[:8]}-v{version}-{digest}",
                "base": "main",
                "merged_at": "2024-01-01T00:00:00Z",
                "closed_at": "2024-01-01T00:00:00Z",
            }
        )

    # GitHub's JSON representations.

    def user_json(self, login: str) -> Dict[str, Any]:
        kind = "Bot" if login == "Copilot" or login.endswith("[bot]") else "User"
        return {
            "login": login,
            "html_url": f"{WEB}/{login}",
            "url": f"{self.api}/users/{login}",
            "type": kind,
        }

    def repo_json(self, r: Repo) -> Dict[str, Any]:
        return {
            "name": r.name.split("/")[1],
            "full_name": r.name,
            "private": r.private,
            "default_branch": r.branch,
            "html_url": f"{WEB}/{r.name}",
            "ssh_url": f"git@{HOST}:{r.name}.git",
            "url": f"{self.api}/repos/{r.name}",
            "owner": self.user_json(r.name.split("/")[0]),
        }

    def issue_json(self, r: Repo, i: Dict[str, Any], full: bool) -> Dict[str, Any]:
        url = f"{self.api}/repos/{r.name}"
        is_pull = "base" in i
        kind = "pull" if is_pull else "issues"
        out = {
            "number": i["number"],
            "title": i["title"],
            "body": i.get("body"),
            "state": "closed" if i.get("closed_at") else "open",
            "labels": [{"name": n} for n in i.get("labels", [])],
            "user": self.user_json(i["user"]) if i.get("user") else None,
            "closed_at": i.get("closed_at"),
            "html_url": f"{WEB}/{r.name}/{kind}/{i['number']}",
            "url": f"{url}/issues/{i['number']}",
        }
        if is_pull:
            out["pull_request"] = {
                "url": f"{url}/pulls/{i['number']}",
                "merged_at": i.get("merged_at"),
            }
        if full:
            closer = i.get("closer")
            out["closed_by"] = self.user_json(closer) if closer else None
        return out

    def pull_json(self, r: Repo, i: Dict[str, Any], full: bool) -> Dict[str, Any]:
        out = self.issue_json(r, i, False)
        del out["pull_request"]
        out["url"] = f"{self.api}/repos/{r.name}/pulls/{i['number']}"
        out["merged_at"] = i.get("merged_at")
        out["base"] = {"ref": i["base"]}
        out["head"] = {"ref": i.get("head", "topic")}
        if full:
            merger = i.get("merger")
            out["merged"] = bool(i.get("merged_at"))
            out["merged_by"] = self.user_json(merger) if merger else None
            out["changed_files"] = len(i.get("files", []))
        return out

    def route(
        self, method: str, path: str, query: Dict[str, str], body: Any
    ) -> Tuple[int, Any]:
        for f in self.failures:
            if f[0] == method and re.search(f[1], path) and f[4] > 0:
                f[4] -= 1
                return f[2], f[3]
        if path.startswith("/api/v4/"):
            return self.route_gitlab(method, path.removeprefix("/api/v4"), query, body)
        if path == "/rate_limit":
            core = {"limit": 5000, "remaining": 4999, "reset": 1700000000, "used": 1}
            return 200, {"resources": {"core": core, "search": core}, "rate": core}
        if path == "/search/issues":
            return self.search(query["q"])
        if m := re.fullmatch(r"/users/([^/]+)", path):
            login = unquote(m[1])
            if login not in self.users:
                return 404, {"message": "Not Found"}
            return 200, {**self.user_json(login), "name": self.users[login]}
        m = re.fullmatch(r"/repos/([^/]+/[^/]+)(/.*)?", path)
        r = self.repos.get(m[1]) if m else None
        if m is None or r is None:
            return 404, {"message": "Not Found"}
        return self.route_repo(r, method, unquote(m[2] or ""), query, body)

    def search(self, q: str) -> Tuple[int, Any]:
        m = re.fullmatch(r"repo:(\S+) is:closed closed:(\S+)\.\.(\S+)", q)
        assert m, f"unexpected search: {q}"
        r = self.repos[m[1]]
        items = [
            self.issue_json(r, i, False)
            for i in sorted(r.issues + r.pulls, key=lambda i: i["number"])
            if i.get("closed_at") and m[2] <= i["closed_at"].rstrip("Z") <= m[3]
        ]
        return 200, {"total_count": len(items), "items": items}

    def route_repo(
        self, r: Repo, method: str, path: str, query: Dict[str, str], body: Any
    ) -> Tuple[int, Any]:
        missing = 404, {"message": "Not Found"}
        if method != "GET":
            return self.write_repo(r, method, path, body)
        if path == "":
            return 200, self.repo_json(r)
        if m := re.fullmatch(r"/contents/(.+)", path):
            rev = query.get("ref", r.branch)
            data = r.show("cat-file", "blob", f"{rev}:{m[1]}")
            sha = r.show("rev-parse", f"{rev}:{m[1]}")
            if data is None or sha is None:
                return missing
            big = m[1] == "Registry.toml"
            return 200, {
                "path": m[1],
                "type": "file",
                "sha": sha.decode().strip(),
                # GitHub leaves out the content of files over 1 MB.
                "encoding": "none" if big else "base64",
                "content": "" if big else base64.encodebytes(data).decode(),
                "url": f"{self.api}/repos/{r.name}/contents/{m[1]}",
            }
        if m := re.fullmatch(r"/git/blobs/(\w+)", path):
            data = r.show("cat-file", "blob", m[1])
            if data is None:
                return missing
            content = base64.encodebytes(data).decode()
            return 200, {"sha": m[1], "encoding": "base64", "content": content}
        if path.startswith("/git/matching-refs/tags"):
            fmt = "%(refname) %(objecttype) %(objectname)"
            refs = (
                r.show("for-each-ref", f"--format={fmt}", "refs/tags") or b""
            ).decode()
            rows = [line.split() for line in refs.splitlines()]
            return 200, [
                {"ref": a, "object": {"type": b, "sha": c}} for a, b, c in rows
            ]
        if m := re.fullmatch(r"/git/(?:ref|refs)/(tags/.+)", path):
            sha = r.show("rev-parse", "--verify", f"refs/{m[1]}")
            if sha is None:
                return missing
            obj = {"type": "commit", "sha": sha.decode().strip()}
            return 200, {"ref": f"refs/{m[1]}", "object": obj}
        if m := re.fullmatch(r"/git/tags/(\w+)", path):
            sha = r.show("rev-parse", f"{m[1]}^{{commit}}")
            if sha is None:
                return missing
            obj = {"type": "commit", "sha": sha.decode().strip()}
            return 200, {"sha": m[1], "object": obj}
        if m := re.fullmatch(r"/commits/(\w+)", path):
            log = r.show("log", "-1", "--format=%H %T %aI", m[1])
            if log is None:
                return 422, {"message": f"No commit found for SHA: {m[1]}"}
            sha_, tree, date = log.decode().split()
            commit = {"tree": {"sha": tree}, "author": {"name": "A", "date": date}}
            return 200, {"sha": sha_, "commit": commit}
        if m := re.fullmatch(r"/branches/(.+)", path):
            sha = r.show("rev-parse", "--verify", f"refs/heads/{m[1]}")
            if sha is None:
                return 404, {"message": "Branch not found"}
            return 200, {"name": m[1], "commit": {"sha": sha.decode().strip()}}
        if path == "/releases":
            return 200, r.releases
        if m := re.fullmatch(r"/releases/tags/(.+)", path):
            found = [x for x in r.releases if x["tag_name"] == m[1]]
            return (200, found[0]) if found else missing
        if path == "/pulls":
            pulls = [self.pull_json(r, p, False) for p in r.pulls]
            if "head" in query:
                head = query["head"].split(":", 1)[-1]
                pulls = [p for p in pulls if p["head"]["ref"] == head]
            if "base" in query:
                pulls = [p for p in pulls if p["base"]["ref"] == query["base"]]
            state = query.get("state", "open")
            return 200, [p for p in pulls if state in ("all", p["state"])]
        if m := re.fullmatch(r"/pulls/(\d+)(/files)?", path):
            pull = next((p for p in r.pulls if p["number"] == int(m[1])), None)
            if pull is None:
                return missing
            if m[2]:
                return 200, [{"filename": f} for f in pull.get("files", [])]
            return 200, self.pull_json(r, pull, True)
        if path == "/issues":
            items = [self.issue_json(r, i, False) for i in r.issues + r.pulls]
            state = query.get("state", "open")
            items = [i for i in items if state in ("all", i["state"])]
            return 200, sorted(items, key=lambda i: -i["number"])
        if m := re.fullmatch(r"/issues/(\d+)", path):
            issue = next(
                (i for i in r.issues + r.pulls if i["number"] == int(m[1])), None
            )
            return (200, self.issue_json(r, issue, True)) if issue else missing
        if m := re.fullmatch(r"/labels/(.+)", path):
            return (200, {"name": m[1]}) if m[1] in r.labels else missing
        raise AssertionError(f"unexpected request: GET {path}")

    def write_repo(self, r: Repo, method: str, path: str, body: Any) -> Tuple[int, Any]:
        url = f"{self.api}/repos/{r.name}"
        if method == "POST" and path == "/releases":
            if any(x["tag_name"] == body["tag_name"] for x in r.releases):
                errors = [{"resource": "Release", "code": "already_exists"}]
                return 422, {"message": "Validation Failed", "errors": errors}
            return 201, {"id": 1, "tag_name": body["tag_name"], "url": f"{url}/r/1"}
        if method == "POST" and path == "/dispatches":
            return 204, None
        if method == "POST" and path in ("/pulls", "/issues", "/labels"):
            kind = path[1:]
            html = f"{WEB}/{r.name}/{kind}/99"
            return 201, {"number": 99, "html_url": html, "url": f"{url}/{kind}/99"}
        if method == "PATCH" and (m := re.fullmatch(r"/issues/(\d+)", path)):
            html = f"{WEB}/{r.name}/issues/{m[1]}"
            return 200, {"number": int(m[1]), "html_url": html}
        raise AssertionError(f"unexpected request: {method} {path}")

    def route_gitlab(
        self, method: str, path: str, query: Dict[str, str], body: Any
    ) -> Tuple[int, Any]:
        missing = 404, {"message": "404 Not found"}
        m = re.fullmatch(r"/projects/([^/]+)(/.*)?", path)
        r = self.repos.get(unquote(m[1])) if m else None
        if m is None or r is None:
            # Follow-up requests use the numeric project ID.
            names = list(self.repos)
            if m and m[1].isdigit():
                r = self.repos[names[int(m[1]) - 1]]
            else:
                return missing
        assert m
        sub = unquote(m[2] or "")
        if method != "GET":
            return 201, {"tag_name": (body or {}).get("tag_name"), "iid": 1}
        if sub == "":
            return 200, {
                "id": list(self.repos).index(r.name) + 1,
                "default_branch": r.branch,
                "path_with_namespace": r.name,
                "namespace": {"path": r.name.split("/")[0]},
                "visibility": "private" if r.private else "public",
                "web_url": f"https://gitlab.test/{r.name}",
                "ssh_url_to_repo": f"git@gitlab.test:{r.name}.git",
            }
        if f := re.fullmatch(r"/repository/files/(.+)", sub):
            data = r.show("cat-file", "blob", f"{query['ref']}:{f[1]}")
            if data is None:
                return missing
            content = base64.b64encode(data).decode()
            return 200, {"file_path": f[1], "content": content, "encoding": "base64"}
        raise AssertionError(f"unexpected GitLab request: GET {sub}")


def _handler(world: World) -> type:
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args: object) -> None:
            pass

        def do_CONNECT(self) -> None:
            """Stand in for the error reporting service, the only proxied host."""
            self.close_connection = True
            if self.path != "julia-tagbot.com:443":
                world.reports.append({"unexpected host": self.path})
                self.send_error(403)
                return
            self.send_response(200)
            self.end_headers()
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(world.cert, world.key)
            with ctx.wrap_socket(self.connection, server_side=True) as sock:
                f = sock.makefile("rwb")
                request = f.readline().decode().split()[:2]
                headers = {}
                while line := f.readline().strip():
                    k, v = line.decode().split(":", 1)
                    headers[k.lower()] = v.strip()
                body = json.loads(f.read(int(headers["content-length"])))
                world.reports.append({"request": request, "body": body})
                out = b'{"status": "Submitted error report"}'
                head = f"HTTP/1.1 200 OK\r\nContent-Length: {len(out)}\r\n"
                head += "Content-Type: application/json\r\nConnection: close\r\n\r\n"
                f.write(head.encode() + out)
                f.flush()

        def handle_any(self) -> None:
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length)
            body = json.loads(raw) if raw else None
            url = urlsplit(self.path)
            query = {k: v[0] for k, v in parse_qs(url.query).items()}
            if self.command == "GET":
                world.reads.append(self.path)
            auth = self.headers.get("Authorization") or self.headers.get(
                "Private-Token", "none"
            )
            if m := re.match(r"/repos/([^/]+/[^/?]+)", url.path):
                used = world.tokens.setdefault(m[1], [])
                if auth.split()[-1] not in used:
                    used.append(auth.split()[-1])
            try:
                status, data = world.route(self.command, url.path, query, body)
            except AssertionError as e:
                status, data = 418, {"message": str(e)}
            if self.command != "GET" or status == 418:
                entry = {"method": self.command, "path": unquote(url.path)}
                world.writes.append({**entry, "body": body, "status": status})
            headers = {}
            items = data.get("items") if isinstance(data, dict) else data
            if isinstance(items, list):
                per = min(int(query.get("per_page", 30)), MAX_PAGE)
                page = int(query.get("page", 1))
                start = (page - 1) * per
                chunk = items[start:][:per]
                if page * per < len(items):
                    base = re.sub(r"[?&]page=\d+", "", self.path)
                    sep = "&" if "?" in base else "?"
                    link = f"{world.api}{base}{sep}page={page + 1}"
                    headers["Link"] = f'<{link}>; rel="next"'
                    headers["X-Next-Page"] = str(page + 1)
                data = {**data, "items": chunk} if isinstance(data, dict) else chunk
            html = isinstance(data, str)
            out = b"" if data is None else (data if html else json.dumps(data)).encode()
            self.send_response(status)
            self.send_header(
                "Content-Type", "text/html" if html else "application/json"
            )
            self.send_header("Content-Length", str(len(out)))
            for k, v in headers.items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(out)

        do_GET = do_POST = do_PATCH = do_PUT = do_DELETE = handle_any

    return Handler
