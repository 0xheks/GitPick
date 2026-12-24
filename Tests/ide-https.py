#!/usr/bin/python3
"""Start a manual IDE acceptance fixture. Build Tests/build-managed.sh first.

The command prints the worktree and a private qa utility. Use qa build-ui
to build a fixture UI in that directory. Open it and switch the test account
there, or use qa use work. Run qa prepare IDEA-work, then commit and push in
the IDE. Repeat for personal and the other IDE. qa summary checks each push
against the selected identity. qa status shows the full audit. qa stop shuts
down HTTPS. No system trust store or production profile is changed.
"""
import base64
import datetime
import http.server
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import unquote, urlsplit
from uuid import uuid4

HERE = Path(__file__).resolve().parent
fixture = runpy.run_path(str(HERE / "managed-push.py"))
GIT, PROJECT = fixture["GIT"], fixture["PROJECT"]
run, make_tls = fixture["run"], fixture["make_tls"]
REPO = "GitPick-IDE-QA"


def environment(root):
    return dict(PATH="/usr/bin:/bin", HOME=str(root), TMPDIR=str(root),
                XDG_CONFIG_HOME=str(root), GIT_CONFIG_GLOBAL="/dev/null",
                GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")


def git(repo, env, *args):
    return run(repo, env, GIT, *args)


def audit(root, record):
    record["utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    with (root / "events.jsonl").open("a") as events:
        events.write(json.dumps(record, ensure_ascii=False) + "\n")


def handler(root, env, owners):
    remote = root / "remote" / PROJECT[1:]

    def head():
        proc = subprocess.run([GIT, "rev-parse", "--verify", "refs/heads/main"],
                              cwd=remote, env=env, capture_output=True, text=True, timeout=10)
        return proc.stdout.strip() if proc.returncode == 0 else None

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def handle_git(self):
            url = urlsplit(self.path)
            if url.path not in (PROJECT + "/info/refs", PROJECT + "/git-receive-pack",
                                PROJECT + "/git-upload-pack"):
                self.send_error(404)
                return
            auth = self.headers.get("Authorization", "")
            user = owner = None
            if auth.startswith("Basic "):
                try:
                    user, secret = base64.b64decode(auth[6:]).decode().split(":", 1)
                    owner = owners.get(secret)
                except ValueError:
                    pass
            if owner is None:
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="GitPick-IDE-fixture"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > 1024 * 1024 or self.headers.get("Transfer-Encoding"):
                self.send_error(413)
                return
            request = dict(env, GIT_PROJECT_ROOT=str(root / "remote"), GIT_HTTP_EXPORT_ALL="1",
                           REMOTE_USER=owner, REMOTE_ADDR="127.0.0.1", PATH_INFO=url.path,
                           REQUEST_METHOD=self.command, QUERY_STRING=url.query,
                           HTTP_GIT_PROTOCOL=self.headers.get("Git-Protocol", ""),
                           CONTENT_TYPE=self.headers.get("Content-Type", ""), CONTENT_LENGTH=str(length))
            push = self.command == "POST" and url.path == PROJECT + "/git-receive-pack"
            before = head() if push else None
            response = subprocess.run([GIT, "http-backend"], cwd=root, env=request,
                                      input=self.rfile.read(length), capture_output=True, timeout=15)
            if response.returncode != 0:
                self.send_error(500)
                return
            if push:
                after = head()
                commits = []
                if before != after and after:
                    span = [before + ".." + after] if before else [after]
                    history = git(remote, env, "log", "--reverse",
                                  "--format=%H%x00%s%x00%an <%ae>%x00%cn <%ce>%x00%cI", *span)
                    for line in history.splitlines():
                        commits.append(dict(zip(["sha", "subject", "author", "committer", "committed"],
                                                line.split("\0"))))
                audit(root, dict(action="push", before=before, after=after,
                                 username=user if user in owners.values() else "<other>",
                                 tokenOwner=owner, commits=commits))
            head_block, body = response.stdout.split(b"\r\n\r\n", 1)
            headers = dict(line.split(": ", 1) for line in head_block.decode().splitlines())
            self.send_response(int(headers.pop("Status", "200 OK").split()[0]))
            for key, value in headers.items():
                if key.lower() != "content-length":
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        do_GET = do_POST = handle_git
    return Handler


def summary(root):
    expected = "work"
    pending = "fixture baseline"
    work_available = True
    previous = None
    failed = False
    print("UTC | commit | topic | selected | HTTPS username | token owner | author | committer | result")
    for row in (root / "events.jsonl").read_text().splitlines():
        event = json.loads(row)
        if event["action"] == "test-vault":
            work_available = event["workAvailable"]
        elif event["action"] == "prepare":
            if pending is not None:
                sys.exit(f"Missing push for {pending}")
            expected = event.get("selected", expected)
            pending = event["label"]
        elif event["action"] == "switch":
            expected = event["selected"]
        elif event["action"] == "push":
            target = expected + " <" + expected + "@example.invalid>"
            ok = (event["tokenOwner"] == event["username"] == expected
                  and previous == event["before"] and len(event["commits"]) == 1
                  and (expected != "work" or work_available))
            previous = event["after"]
            for commit in event["commits"]:
                ok = (ok and commit["committer"] == commit["author"] == target
                      and event["after"] == commit["sha"] and pending == commit["subject"])
                print(" | ".join([event["utc"], commit["sha"][:12], commit["subject"],
                                  expected, event["username"], event["tokenOwner"], commit["author"],
                                  commit["committer"], "PASS" if ok else "CHECK"]))
            failed = failed or not ok
            pending = None
    if failed:
        sys.exit("Expected one commit per push with matching identities. Inspect qa status.")
    if pending is not None:
        sys.exit(f"Missing push for {pending}")


def set_work_available(root, available):
    """Temporarily hide only the fixture's work token. Never read the token."""
    if selection(root, "work") != "work" or (root / "stop").exists():
        sys.exit("Select work in the running fixture first.")
    profiles = json.loads((root / "accounts.json").read_text())["accounts"]
    files = {a["label"]: root / (a["credential"]["id"] + ".fake") for a in profiles}
    work, personal = files["work"], files["personal"]
    paused = work.with_suffix(".paused.fake")
    source, target = (paused, work) if available else (work, paused)
    if (work.parent != root or personal.parent != root or not personal.is_file()
            or not source.is_file() or target.exists()):
        sys.exit("Unexpected test vault state. No changes made.")
    source.rename(target)
    audit(root, dict(action="test-vault", workAvailable=work.is_file(),
                     personalAvailable=personal.is_file()))


def selection(root, label):
    library = json.loads((root / "accounts.json").read_text())
    repo = (root / REPO).resolve()
    matched = [project for project in library["projects"]
               if Path(unquote(urlsplit(project["root"]).path)).resolve() == repo]
    if len(matched) != 1:
        sys.exit("The IDE fixture does not have exactly one repository registration.")
    ref = ((matched[0].get("lastApplied") or {}).get("httpsBinding") or {}).get("credential")
    if not ref or ref.get("username") not in ("work", "personal"):
        sys.exit("Apply a managed test account before preparing the next change.")
    selected = ref["username"]
    if not any(a.get("credential") == ref and a["id"] == ref["accountID"]
               for a in library["accounts"]):
        sys.exit("The bound test account has changed. Apply the account again.")
    expected = set(re.findall(r"(?<![a-z0-9])(work|personal)(?![a-z0-9])", label.lower()))
    if expected and expected != {selected}:
        sys.exit(f"Label expects {sorted(expected)}, but GitPick selected {selected}. No changes made.")
    return selected


def build_ui(root):
    """Build an ad-hoc signed app with the same disposable vault and paths as the test CLI."""
    if not re.fullmatch(r"/private/tmp/gitpick-ide-[a-z0-9_]+", str(root)):
        sys.exit("Use the qa utility printed by Tests/ide-https.py.")
    helper = root / "tools/git-credential-gitpick"
    library = root / "accounts.json"
    if not helper.is_file() or not library.is_file() or (root / "stop").exists():
        sys.exit("Start the IDE test fixture first.")
    name = "GitPick-IDE-QA"
    bundle = root / (name + ".app")
    if bundle.exists():
        sys.exit(f"{bundle} already exists. Start a fresh fixture to rebuild.")
    project = HERE.parent
    sources = project / "Sources"
    info = plistlib.loads((project / "Tools/Info.plist").read_bytes())
    identifier = "dev.gitpick.ide-qa." + root.name.replace("_", "-")
    info.update(CFBundleIdentifier=identifier, CFBundleDisplayName=name, CFBundleName=name,
                CFBundleExecutable=name)
    with tempfile.TemporaryDirectory(prefix="ui-build-", dir=root) as tmp:
        stage = Path(tmp)
        app = stage / bundle.name
        contents = app / "Contents"
        binary = contents / "MacOS" / name
        binary.parent.mkdir(parents=True)
        icon = project / "GitPick.app/Contents/Resources/AppIcon.icns"
        if icon.is_file():
            (contents / "Resources").mkdir()
            shutil.copy2(icon, contents / "Resources/AppIcon.icns")
        else:
            info.pop("CFBundleIconFile", None)
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))

        main = (sources / "GitPick.swift").read_text()
        code = (sources / "ManagedHTTPS.swift").read_text()
        start = code.index("    static var executable: URL {")
        end = code.index("\n    }", start) + len("\n    }")
        if main.count("= Session()") != 1 or main.count('Window("GitPick",') != 1:
            sys.exit("Review the test-only Session initializer before rebuilding.")
        main = main.replace("= Session()", f'= Session(file: URL(fileURLWithPath: "{library}"))')
        main = main.replace('Window("GitPick",', 'Window("GitPick · IDE QA",')
        # Match the path the CLI writes to Git's helper marker, including /private/tmp -> /tmp.
        code = (code[:start] + '    static var executable: URL {\n'
                + f'        URL(fileURLWithPath: "{helper}").resolvingSymlinksInPath()\n'
                + '    }' + code[end:])
        (stage / "GitPick.swift").write_text(main)
        (stage / "ManagedHTTPS.swift").write_text(code)
        inputs = [path for path in sorted(sources.glob("*.swift"))
                  if path.name not in ("GitPick.swift", "ManagedHTTPS.swift", "HTTPSVault.swift")]
        inputs.extend([stage / "GitPick.swift", stage / "ManagedHTTPS.swift", HERE / "FixtureVault.swift"])
        subprocess.run(["/usr/bin/swiftc", "-swift-version", "5", "-parse-as-library",
                        "-D", "GITPICK_TESTING", "-target", os.uname().machine + "-apple-macosx14.0",
                        "-module-cache-path", project / ".build/cache", *inputs, "-o", binary], check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--identifier",
                        identifier, app], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", app], check=True)
        app.rename(bundle)
    print(bundle)


def control(root, args):
    repo = root / REPO
    env = environment(root)
    cli = root / "tools/gitpick"
    env["GITPICK_LIBRARY"] = str(root / "accounts.json")
    if args == ["build-ui"]:
        build_ui(root)
    elif args == ["stop"]:
        (root / "stop").touch()
    elif args == ["summary"]:
        summary(root)
    elif args in (["pause-work"], ["resume-work"]):
        set_work_available(root, args == ["resume-work"])
    elif len(args) == 2 and args[0] == "use" and args[1] in ("work", "personal"):
        print(run(repo, env, cli, "use", args[1]))
        audit(root, dict(action="switch", selected=args[1]))
    elif len(args) == 2 and args[0] == "prepare":
        current = selection(root, args[1])
        with (repo / "identity.txt").open("a") as identity:
            identity.write(args[1] + "\n")
        audit(root, dict(action="prepare", label=args[1], selected=current))
        print("GitPick selected", current)
        print(git(repo, env, "status", "-sb"))
    elif args == ["status"]:
        print(run(repo, env, cli, "status"))
        print(git(repo, env, "status", "-sb"))
        print(git(repo, env, "log", "-1", "--format=%h %s | %an <%ae> | %cn <%ce>"))
        print((root / "events.jsonl").read_text(), end="")
    else:
        sys.exit("qa build-ui / qa use work|personal / qa prepare LABEL / qa pause-work / "
                 "qa resume-work / qa status / qa summary / qa stop")


def start():
    binaries = HERE.parent / ".build/managed/bin"
    if not (binaries / "git-credential-gitpick").is_file():
        sys.exit("Run Tests/build-managed.sh first")
    root = Path(tempfile.mkdtemp(prefix="gitpick-ide-", dir="/private/tmp"))
    env = environment(root)
    accounts_file = root / "accounts.json"
    tools = root / "tools"
    tools.mkdir()
    cli = Path(shutil.copy2(binaries / "gitpick", tools / "gitpick"))
    actual = Path(shutil.copy2(binaries / "git-credential-gitpick", tools / "fixture-helper"))
    helper = tools / "git-credential-gitpick"
    helper.write_text("#!/bin/sh\nexport GITPICK_LIBRARY=" + shlex.quote(str(accounts_file))
                      + "\nexec " + shlex.quote(str(actual)) + ' "$@"\n')
    helper.chmod(0o700)
    utility = root / "qa"
    utility.write_text("#!/bin/sh\nexec /usr/bin/python3 " + shlex.quote(str(Path(__file__).resolve()))
                       + " --control " + shlex.quote(str(root)) + ' "$@"\n')
    utility.chmod(0o700)
    remote = root / "remote" / PROJECT[1:]
    repo = root / REPO
    git(root, env, "init", "--bare", "-q", "-b", "main", str(remote))
    git(root, env, "init", "-q", "-b", "main", str(repo))
    owners = {"fake-" + uuid4().hex: user for user in ("work", "personal")}
    try:
        server = http.server.HTTPServer(("127.0.0.1", 0), handler(root, env, owners))
    except OSError:
        shutil.rmtree(root)
        raise
    with server as httpd:
        tls = make_tls(root, env)
        del env["GIT_SSL_CAINFO"]
        httpd.socket = tls.wrap_socket(httpd.socket, server_side=True)
        host = "localhost:" + str(httpd.server_port)
        url = "https://" + host + PROJECT
        profiles = []
        for secret, user in owners.items():
            uid, ref = str(uuid4()).upper(), str(uuid4()).upper()
            profiles.append(dict(id=uid, label=user, name=user, email=user + "@example.invalid",
                                 sshKey="", host=host, method="https", httpsUser=user,
                                 credential=dict(id=ref, accountID=uid, host=host, username=user)))
            (root / (ref + ".fake")).write_text(secret)
        accounts_file.write_text(json.dumps({"accounts": profiles}))
        git(repo, env, "remote", "add", "origin", url)
        for key, value in [("http." + url + ".sslCAInfo", str(root / "server.pem")),
                           ("http." + url + ".sslVerify", "true"), ("http." + url + ".proxy", ""),
                           ("commit.gpgSign", "false"), ("core.hooksPath", "/dev/null"),
                           ("core.fsmonitor", "false")]:
            git(repo, env, "config", "--local", key, value)
        (repo / ".git/info/exclude").write_text(".idea/\n.vscode/\n*.iml\n.DS_Store\n")
        (repo / "identity.txt").write_text("GitPick IDE QA\n")
        print(json.dumps(dict(root=str(root), repo=str(repo), qa=str(utility),
                              pid=os.getpid(), url=url)), flush=True)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            run(repo, dict(env, GITPICK_LIBRARY=str(accounts_file)), cli, "bind", "work")
            git(repo, env, "add", "identity.txt")
            git(repo, env, "commit", "-qm", "fixture baseline")
            git(repo, env, "push", "-qu", "origin", "main")
            git(repo, env, "fetch", "-q", "origin")
            if git(remote, env, "rev-parse", "main") != git(repo, env, "rev-parse", "HEAD"):
                sys.exit("Baseline failed")
            print("READY", flush=True)
            end = time.monotonic() + 4 * 60 * 60
            while time.monotonic() < end and not (root / "stop").exists():
                time.sleep(0.5)
        finally:
            httpd.shutdown()
            thread.join()
            for path in [root / "server.key", *root.glob("*.fake")]:
                if path.exists():
                    path.unlink()


if __name__ == "__main__":
    os.umask(0o077)
    if len(sys.argv) > 2 and sys.argv[1] == "--control":
        control(Path(sys.argv[2]), sys.argv[3:])
    elif len(sys.argv) == 1:
        start()
    else:
        sys.exit(__doc__)
