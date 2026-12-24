#!/usr/bin/python3
"""Exercise the test-only credential backend through real Git HTTPS push requests.

Usage: /usr/bin/python3 Tests/managed-push.py .build/managed/bin/gitpick
The paired binaries must be compiled with the disposable vault enabled.
No service, Git configuration, account or keychain from the user's home is needed.
"""
import base64
import contextlib
import http.server
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlsplit
from uuid import uuid4

GIT = "/usr/bin/git"
PROJECT = "/team/app.git"


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def run(home, env, *args, expect_failure=False, forbidden=()):
    proc = subprocess.run(args, cwd=home, env=env, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=30)
    check(not any(s in proc.stdout + proc.stderr for s in forbidden),
          "A credential appeared in command output")
    if expect_failure:
        check(proc.returncode != 0, "Git accepted a push without a valid credential")
    elif proc.returncode != 0:
        raise AssertionError(f"{Path(args[0]).name} {args[1]} failed: {proc.stderr}")
    return proc.stdout.strip()


def make_tls(home, env):
    # Trust this disposable server certificate only in the test Git process.
    cfg = home / "tls.cnf"
    cfg.write_text("""[req]
prompt = no
distinguished_name = subject
x509_extensions = extensions
[subject]
CN = localhost
[extensions]
subjectAltName = DNS:localhost,IP:127.0.0.1
basicConstraints = critical,CA:true
keyUsage = digitalSignature,keyEncipherment,keyCertSign
extendedKeyUsage = serverAuth
""")
    cert = home / "server.pem"
    key = home / "server.key"
    run(home, env, "/usr/bin/openssl", "req", "-config", str(cfg), "-newkey",
        "rsa:2048", "-nodes", "-x509", "-days", "1", "-out", str(cert), "-keyout", str(key))
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    env["GIT_SSL_CAINFO"] = str(cert)
    return ctx


@contextlib.contextmanager
def server(home, env, credentials):
    # The platform identifies the user by token; a matching username alone
    # must never be enough to satisfy this test.
    owners = {value: user for user, value in credentials.items()}
    calls = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def handle_git(self):
            url = urlsplit(self.path)
            if url.path not in (PROJECT + "/info/refs", PROJECT + "/git-receive-pack"):
                self.send_error(404)
                return
            auth = self.headers.get("Authorization", "")
            user = who = None
            if auth:
                check(auth.startswith("Basic "), "Unexpected authentication type")
                user, secret = base64.b64decode(auth[6:]).decode().split(":", 1)
                who = owners.get(secret)
            calls.append((self.command, user, who))
            if who is None:
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="GitPick-Test"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

            length = int(self.headers.get("Content-Length", "0"))
            cgi = dict(env, GIT_PROJECT_ROOT=str(home / "remote"), GIT_HTTP_EXPORT_ALL="1",
                       REMOTE_USER=who, REMOTE_ADDR="127.0.0.1", PATH_INFO=url.path,
                       REQUEST_METHOD=self.command, QUERY_STRING=url.query,
                       HTTP_GIT_PROTOCOL=self.headers.get("Git-Protocol", ""),
                       CONTENT_TYPE=self.headers.get("Content-Type", ""), CONTENT_LENGTH=str(length))
            response = subprocess.run([GIT, "http-backend"], cwd=home, env=cgi,
                                      input=self.rfile.read(length), capture_output=True, timeout=15)
            check(response.returncode == 0, "Git HTTP backend exited with an error")
            head, body = response.stdout.split(b"\r\n\r\n", 1)
            headers = dict(line.split(": ", 1) for line in head.decode().splitlines())
            self.send_response(int(headers.pop("Status", "200 OK").split()[0]))
            for name, value in headers.items():
                if name.lower() != "content-length":
                    self.send_header(name, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        do_GET = do_POST = handle_git

    tls = make_tls(home, env)
    with http.server.HTTPServer(("127.0.0.1", 0), Handler) as httpd:
        httpd.socket = tls.wrap_socket(httpd.socket, server_side=True)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"localhost:{httpd.server_port}", calls
        finally:
            httpd.shutdown()
            thread.join()


def exercise(home, cli):
    # Work with a private copy so the missing-helper case cannot touch a build.
    tools = home / "GitPick test binaries"
    tools.mkdir()
    helper = tools / "git-credential-gitpick"
    shutil.copy2(cli.with_name(helper.name), helper)
    cli = Path(shutil.copy2(cli, tools / "gitpick"))
    library = home / "accounts.json"
    env = dict(PATH="/usr/bin:/bin", HOME=str(home), TMPDIR=str(home),
               XDG_CONFIG_HOME=str(home), GIT_CONFIG_GLOBAL=str(home / "gitconfig"),
               GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0", GITPICK_LIBRARY=str(library))
    remote = home / "remote" / PROJECT[1:]
    run(home, env, GIT, "init", "--bare", "-q", "-b", "main", str(remote))
    for name in ("old-helper", "askpass"):
        script = home / name
        script.write_text(f'#!/bin/sh\necho called >> "$HOME/{name}.called"\nexit 1\n')
        script.chmod(0o700)
    env["GIT_ASKPASS"] = env["SSH_ASKPASS"] = str(home / "askpass")
    run(home, env, GIT, "config", "--global", "credential.helper", str(home / "old-helper"))
    # Positive control: these hooks really do run for unmanaged credentials.
    control = subprocess.run([GIT, "credential", "fill"], cwd=home, env=env, capture_output=True,
                             input=b"protocol=https\nhost=localhost\n\n", timeout=15)
    check(control.returncode != 0, "The empty fixture should not have any credentials")
    for name in ("old-helper", "askpass"):
        marker = home / (name + ".called")
        check(marker.exists(), f"Positive control did not reach {name}")
        marker.unlink()

    tokens = {name: "fake-" + uuid4().hex for name in ("work", "personal")}
    expired = "rejected-" + uuid4().hex
    forbidden = list(tokens.values()) + [expired]
    secret_files = {}
    primary, secondary = home / "first" / "app", home / "second" / "app"

    def command(repo, *args, **kwargs):
        result = run(repo, env, *args, forbidden=forbidden, **kwargs)
        check(not list(home.glob("*.called")), "Previous helper or IDE askpass was invoked")
        for f in (library, repo / ".git" / "config"):
            if f.exists():
                check(not any(s in f.read_text() for s in forbidden), "Plaintext credential in " + f.name)
        return result

    with server(home, env, tokens) as (host, calls):
        accounts = []
        for user, secret in tokens.items():
            owner, ref = str(uuid4()).upper(), str(uuid4()).upper()
            accounts.append(dict(id=owner, label=user, name=user, email=user + "@example.invalid",
                                 sshKey="", httpsUser=user, host=host, method="https",
                                 credential=dict(id=ref, accountID=owner, host=host, username=user)))
            secret_files[user] = home / (ref + ".fake")
            secret_files[user].write_text(secret)
        library.write_text(json.dumps({"accounts": accounts}))
        url = "https://" + host + PROJECT
        command(home, GIT, "config", "--global", f"credential.{url}.helper", str(home / "old-helper"))
        for repo in (primary, secondary):
            command(home, GIT, "init", "-q", "-b", "main", str(repo))
            command(repo, GIT, "remote", "add", "origin", url)

        def push(repo, expected):
            branch = "refs/heads/" + repo.parent.name
            command(repo, GIT, "commit", "--allow-empty", "-qm", "test " + expected)
            calls.clear()
            command(repo, GIT, "push", "-q", "origin", "HEAD:" + branch)
            authenticated = [(u, w) for _, u, w in calls]
            check(any(m == "POST" for m, _, _ in calls), "No receive-pack request")
            check(set(authenticated) == {(expected, expected)}, "Wrong HTTPS identity")
            author = command(remote, GIT, "log", "-1", "--format=%an %ae %cn %ce", branch)
            identity = expected + " " + expected + "@example.invalid"
            check(author == identity + " " + identity, "Wrong author or committer at remote")
            check(command(repo, GIT, "remote", "get-url", "--push", "origin") == url,
                  "Switching users must not rewrite the remote")

        command(primary, cli, "bind", "work")
        push(primary, "work")
        # libcurl can otherwise take the first credential from ~/.netrc. A
        # username match alone does not prove that the token belongs to work.
        netrc = home / ".netrc"
        for name in ("personal", "work"):
            netrc.write_text(f"machine localhost login {name} password {tokens['personal']}\n")
            push(primary, "work")
        netrc.unlink()
        command(secondary, cli, "bind", "personal")
        push(secondary, "personal")
        push(primary, "work")
        command(primary, cli, "use", "personal")
        push(primary, "personal")
        command(primary, cli, "preferred")
        push(primary, "work")
        push(secondary, "personal")

        branch = "refs/heads/first"
        before = command(remote, GIT, "rev-parse", branch)
        command(primary, GIT, "commit", "--allow-empty", "-qm", "blocked")

        def rejected(remote_name="origin", expired_token=False, clear_helpers=False):
            calls.clear()
            options = ["-c", "credential.helper="] if clear_helpers else []
            command(primary, GIT, *options, "push", "-q", remote_name, "HEAD:" + branch, expect_failure=True)
            check(not any(who is not None for _, _, who in calls), "Fell back to another token")
            if expired_token:
                check({u for _, u, _ in calls if u} == {"work"}, "Missing server-side token rejection")
            else:
                check(not calls, "Git tried to connect without a valid local credential")
            check(command(remote, GIT, "rev-parse", branch) == before, "Rejected push changed the branch")

        # Some IDEs clear the configured helper and install an askpass process.
        # This must fail before asking for a replacement or consulting .netrc.
        rejected(clear_helpers=True)
        netrc.write_text(f"machine localhost login personal password {tokens['personal']}\n")
        rejected(clear_helpers=True)
        netrc.unlink()
        # Even a renamed remote at the same URL is a changed binding.
        command(primary, GIT, "remote", "rename", "origin", "other")
        rejected("other")
        command(primary, GIT, "remote", "rename", "other", "origin")
        hidden = helper.rename(tools / "temporarily-unavailable")
        rejected()
        hidden.rename(helper)
        secret_files["work"].unlink()
        rejected()
        secret_files["work"].write_text(expired)
        rejected(expired_token=True)
        push(secondary, "personal")
        print("HTTPS loopback passed: two identities, two checkouts, real push, no credential fallback")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    binary = Path(sys.argv[1]).resolve(strict=True)
    fixture = Path(__file__).resolve().parents[1] / ".build/managed/bin/gitpick"
    check(binary == fixture, "Use Tests/build-managed.sh to build the test-only binaries")
    check(binary.with_name("git-credential-gitpick").is_file(), "Missing paired test helper")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="GitPick-https-", dir="/private/tmp") as tmp:
        exercise(Path(tmp), binary)
