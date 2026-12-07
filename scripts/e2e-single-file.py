"""End-to-end run of the single-file executable, copied alone into an empty directory.

    python3 -I scripts/e2e-single-file.py server/build/native/kozo [local|ssh ...]

For each storage (default: both) it starts `kozo serve` from that directory with an
empty environment and walks what a person and an agent do: the embedded web app and
fonts, GitHub sign-in (against a stand-in GitHub on loopback), a workspace, doc.write and
doc.edit, a streamed media upload read back with Range, a public share page and its
Markdown, a personal access token and MCP doc.list / doc.get.

`ssh` runs an OpenSSH sshd as this user on a loopback port (sshd and ssh-keygen must be
installed) and points KOZO_STORAGE at it, pinned with `kozo ssh-fingerprint`.
Standard library only.
"""

import http.client
import http.server
import json
import os
import random
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def fail(message):
    print(f"FAIL {message}", flush=True)
    sys.exit(1)


def ok(message):
    print(f"PASS {message}", flush=True)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class GitHub(http.server.BaseHTTPRequestHandler):
    """The token endpoint and the user API of a GitHub OAuth app."""

    def log_message(self, *args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        body = self.rfile.read(length).decode()
        if self.path == "/login/oauth/access_token" and "code=good" in body:
            self.reply(200, {"access_token": "gho_e2e", "token_type": "bearer"})
        else:
            self.reply(200, {"error": "bad_verification_code"})

    def do_GET(self):
        if self.headers.get("authorization") != "Bearer gho_e2e":
            return self.reply(401, {"message": "Bad credentials"})
        if self.path == "/api/user":
            return self.reply(200, {"id": 4242, "login": "lin", "name": "Lin", "email": "lin@example.com"})
        if self.path == "/api/user/emails":
            return self.reply(200, [{"email": "lin@example.com", "primary": True, "verified": True}])
        self.reply(404, {})


class Client:
    """HTTP to the server with a cookie jar (the cookies are Secure, sent here over loopback)."""

    def __init__(self, port):
        self.port = port
        self.cookies = {}

    def request(self, method, path, body=None, headers=None, bearer=None):
        headers = dict(headers or {})
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
            headers.setdefault("content-type", "application/json")
        if bearer:
            headers["authorization"] = f"Bearer {bearer}"
        elif self.cookies:
            headers["cookie"] = "; ".join(f"{k}={v}" for k, v in self.cookies.items())
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        conn.request(method, path, body=body, headers=headers)
        resp = conn.getresponse()
        data = resp.read()
        for header, value in resp.getheaders():
            if header.lower() == "set-cookie":
                name, _, rest = value.partition("=")
                cookie = rest.split(";", 1)[0]
                if cookie:
                    self.cookies[name] = cookie
                else:
                    self.cookies.pop(name, None)
        conn.close()
        return resp.status, {k.lower(): v for k, v in resp.getheaders()}, data

    def json(self, method, path, body=None, want=200, bearer=None):
        status, _, data = self.request(method, path, body, bearer=bearer)
        if status != want:
            fail(f"{method} {path}: HTTP {status}, want {want}: {data[:400]!r}")
        return json.loads(data) if data else None


def png(width, height):
    """A valid PNG of incompressible pixels (about width * height * 3 bytes)."""
    rng = random.Random(7)
    rows = b"".join(b"\x00" + rng.randbytes(width * 3) for _ in range(height))

    def chunk(kind, payload):
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows, 0)) + chunk(b"IEND", b"")


def web_app(c, label):
    status, h, index = c.request("GET", "/")
    if status != 200 or h.get("content-type") != "text/html; charset=utf-8" or b"kozo.js" not in index:
        fail(f"{label} GET /: {status} {h.get('content-type')}")
    status, h, wasm = c.request("GET", "/kozo_web.wasm")
    if status != 200 or h.get("content-type") != "application/wasm" or wasm[:4] != b"\0asm":
        fail(f"{label} GET /kozo_web.wasm: {status} {h.get('content-type')}")
    status, h, css = c.request("GET", "/fonts/kozo-fonts.css")
    if status != 200 or "immutable" not in h.get("cache-control", "") or b"@font-face" not in css:
        fail(f"{label} GET /fonts/kozo-fonts.css: {status} {h}")
    fonts = sorted(set(m.decode() for m in re.findall(rb"url\(\./([^)]+\.woff2)\)", css)))
    font = random.Random(time.time_ns()).choice(fonts)
    status, h, woff = c.request("GET", f"/fonts/{font}")
    if status != 200 or h.get("content-type") != "font/woff2" or woff[:4] != b"wOF2":
        fail(f"{label} GET /fonts/{font}: {status} {h.get('content-type')}")
    if h.get("cache-control") != "public, max-age=31536000, immutable":
        fail(f"{label} /fonts/{font} cache-control {h.get('cache-control')}")
    status, h2, body = c.request("GET", f"/fonts/{font}", headers={"if-none-match": h["etag"]})
    if status != 304 or body or h2.get("etag") != h["etag"]:
        fail(f"{label} If-None-Match on /fonts/{font}: {status}")
    status, h, page = c.request("GET", "/w/somewhere/in/the/app")
    if status != 200 or page != index:
        fail(f"{label} app page fallback: {status}")
    ok(f"{label} web app: index, wasm {len(wasm)} B, {len(fonts)} font files, "
       f"{font} {len(woff)} B immutable + 304, app pages fall back to index")


def walk(port, label):
    c = Client(port)
    web_app(c, label)
    providers = c.json("GET", "/api/v1/auth/providers")
    if providers != {"providers": [{"id": "github", "label": "GitHub", "login_url": "/auth/github"}]}:
        fail(f"{label} auth.providers: {providers}")
    # GitHub sign-in: the redirect carries a state, the callback trades the code.
    status, h, _ = c.request("GET", "/auth/github?return_to=/")
    location = h.get("location", "")
    state = urllib.parse.parse_qs(urllib.parse.urlparse(location).query).get("state", [""])[0]
    if status != 303 or not state:
        fail(f"{label} /auth/github: {status} {location}")
    status, h, body = c.request("GET", "/auth/github/callback?" + urllib.parse.urlencode({"code": "good", "state": state}))
    if status != 303 or "kozo_access" not in c.cookies:
        fail(f"{label} sign-in callback: {status} {body[:300]!r}")
    me = c.json("GET", "/api/v1/auth/me")
    ok(f"{label} signed in with GitHub as {me['user']['name']}")
    ws = c.json("POST", "/api/v1/workspaces", {"name": "E2E"})["workspace"]["id"]
    base = f"/api/v1/workspaces/{ws}"
    path = "notes/paper-and-ink.md"
    doc = c.json("PUT", f"{base}/doc", {"path": path, "content": "# Paper and ink\n\nFirst draft.\n"})["doc"]
    doc = c.json("POST", f"{base}/doc/edit", {"path": path, "base_rev": doc["rev"],
                                              "edits": [{"old_text": "First draft.", "new_text": "纸与墨，第二稿。"}]})["doc"]
    # Raw media: a streamed upload, read back whole and by Range.
    image = png(700, 700)
    status, _, body = c.request("PUT", f"{base}/assets", body=image, headers={"content-type": "image/png"})
    if status != 201:
        fail(f"{label} asset upload: {status} {body[:300]!r}")
    asset = json.loads(body)
    status, h, part = c.request("GET", f"{base}/assets/{asset['hash']}", headers={"range": "bytes=1000-1999"})
    if status != 206 or part != image[1000:2000] or not h.get("content-range", "").startswith("bytes 1000-1999/"):
        fail(f"{label} asset Range: {status} {h.get('content-range')}")
    doc = c.json("PUT", f"{base}/doc", {"path": path, "base_rev": doc["rev"],
                                        "content": f"# Paper and ink\n\n纸与墨，第二稿。\n\n{asset['markdown']}\n"})["doc"]
    ok(f"{label} workspace {ws}: doc.write, doc.edit, {len(image)} B PNG streamed up, Range 206 read back")
    share = c.json("POST", f"{base}/shares", {"path": path})["share"]
    status, h, page = c.request("GET", f"/s/{share['token']}")
    if status != 200 or b'<link rel="stylesheet" href="/fonts/kozo-fonts.css">' not in page or "纸与墨".encode() not in page:
        fail(f"{label} share page: {status} {page[:400]!r}")
    if re.search(rb'<link[^>]+href="https?:', page) or re.search(rb'<script[^>]+src=', page):
        fail(f"{label} share page loads something from elsewhere")
    status, h, md = c.request("GET", f"/s/{share['token']}.md")
    if status != 200 or md.decode() != doc["content"]:
        fail(f"{label} share markdown: {status} {md[:200]!r}")
    ok(f"{label} public share /s/{share['token'][:6]}…: page with /fonts/kozo-fonts.css, .md is the file")
    secret = c.json("POST", "/api/v1/tokens", {"name": "agent", "scopes": ["read"]})["secret"]

    def tool(name, arguments):
        answer = c.json("POST", "/mcp", {"jsonrpc": "2.0", "id": name, "method": "tools/call",
                                         "params": {"name": name, "arguments": arguments}}, bearer=secret)
        if "result" not in answer or answer["result"].get("isError"):
            fail(f"{label} MCP {name}: {answer}")
        return answer["result"]["structuredContent"]

    listed = tool("doc_list", {"workspace_id": ws})
    if path not in json.dumps(listed):
        fail(f"{label} MCP doc_list: {listed}")
    got = tool("doc_get", {"workspace_id": ws, "path": path})
    if got["doc"]["content"] != doc["content"]:
        fail(f"{label} MCP doc_get: {got}")
    ok(f"{label} PAT + MCP doc_list / doc_get")


def serve(work, env, label):
    port = free_port()
    env = dict(env, KOZO_PORT=str(port))
    log = open(os.path.join(os.path.dirname(work), label.rstrip(":/") + ".log"), "wb")
    proc = subprocess.Popen(["./kozo", "serve"], cwd=work, env=env, stdout=log, stderr=subprocess.STDOUT)
    try:
        for _ in range(200):
            if proc.poll() is not None:
                break
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    break
            except OSError:
                time.sleep(0.05)
        if proc.poll() is not None:
            log.close()
            fail(f"{label} kozo serve exited: {open(log.name, 'rb').read()[-2000:]!r}")
        walk(port, label)
        proc.terminate()
        if proc.wait(10) != 0:
            fail(f"{label} SIGTERM exit status {proc.returncode}")
        ok(f"{label} SIGTERM stops the server with status 0")
    except SystemExit:
        log.close()
        sys.stdout.write(open(log.name, "rb").read()[-3000:].decode(errors="replace"))
        raise
    finally:
        if proc.poll() is None:
            proc.kill()


def sshd(work, home):
    """An OpenSSH server as this user, publickey only, SFTP: what rsync.net-like hosts offer."""
    sshd_bin = shutil.which("sshd") or next((p for p in ("/usr/sbin/sshd", "/usr/bin/sshd") if os.path.exists(p)), None)
    if not sshd_bin or not shutil.which("ssh-keygen"):
        fail("ssh: needs sshd and ssh-keygen")
    d = os.path.join(work, "..", "sshd")
    os.makedirs(d)
    for name in ("host", "user"):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", os.path.join(d, name)], check=True)
    shutil.copy(os.path.join(d, "user.pub"), os.path.join(d, "authorized_keys"))
    port = free_port()
    config = os.path.join(d, "sshd_config")
    with open(config, "w") as f:
        f.write(f"""Port {port}
ListenAddress 127.0.0.1
HostKey {d}/host
PidFile {d}/sshd.pid
AuthorizedKeysFile {d}/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp internal-sftp
""")
    proc = subprocess.Popen([sshd_bin, "-D", "-e", "-f", config], stdout=subprocess.DEVNULL, stderr=open(os.path.join(d, "sshd.log"), "wb"))
    for _ in range(100):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                break
        except OSError:
            time.sleep(0.05)
    return proc, port, os.path.join(d, "user")


def main():
    exe = os.path.abspath(sys.argv[1])
    storages = sys.argv[2:] or ["local", "ssh"]
    top = tempfile.mkdtemp(prefix="kozo-e2e-")
    work = os.path.join(top, "kozo-isolated-test")
    os.makedirs(work)
    shutil.copy2(exe, os.path.join(work, "kozo"))
    if os.listdir(work) != ["kozo"]:
        fail("the directory is not just the executable")
    github = http.server.ThreadingHTTPServer(("127.0.0.1", 0), GitHub)
    threading.Thread(target=github.serve_forever, daemon=True).start()
    gh = f"http://127.0.0.1:{github.server_address[1]}"
    home = os.path.join(top, "home")
    os.makedirs(home)
    base_env = {
        "HOME": home, "PATH": "/usr/bin:/bin",
        "KOZO_GITHUB_CLIENT_ID": "e2e-cid", "KOZO_GITHUB_CLIENT_SECRET": "e2e-secret",
        "KOZO_GITHUB_AUTHORIZE_URL": f"{gh}/login/oauth/authorize",
        "KOZO_GITHUB_TOKEN_URL": f"{gh}/login/oauth/access_token",
        "KOZO_GITHUB_API_URL": f"{gh}/api",
    }
    daemon = None
    try:
        print(f"e2e: {exe} alone in {work}", flush=True)
        for storage in storages:
            if storage == "local":
                serve(work, dict(base_env, KOZO_STORAGE=f"local://{top}/local-storage"), "local://")
            elif storage == "ssh":
                daemon, port, key = sshd(work, home)
                user = os.environ.get("USER") or subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
                env = dict(base_env, KOZO_STORAGE=f"ssh://{user}@127.0.0.1:{port}{top}/ssh-storage", KOZO_SSH_KEY_FILE=key)
                os.makedirs(f"{top}/ssh-storage")
                fp = subprocess.run(["./kozo", "ssh-fingerprint"], cwd=work, env=env, capture_output=True, text=True, timeout=30)
                if fp.returncode != 0 or not fp.stdout.startswith("SHA256:") or fp.stderr:
                    fail(f"kozo ssh-fingerprint: {fp.returncode} {fp.stdout} {fp.stderr}")
                want = subprocess.run(["ssh-keygen", "-lf", os.path.join(os.path.dirname(key), "host.pub")],
                                      capture_output=True, text=True).stdout.split()[1]
                if fp.stdout.strip() != want:
                    fail(f"kozo ssh-fingerprint {fp.stdout.strip()} != ssh-keygen {want}")
                ok(f"kozo ssh-fingerprint matches ssh-keygen ({want[:16]}…)")
                serve(work, dict(env, KOZO_SSH_HOST_KEY_FP=fp.stdout.strip()), "ssh://")
                if not os.path.exists(f"{top}/ssh-storage/.kozo/signing_key.json"):
                    fail("ssh:// wrote nothing to the storage")
            else:
                fail(f"unknown storage {storage}")
        if os.listdir(work) != ["kozo"]:
            fail(f"the server wrote beside itself: {os.listdir(work)}")
        print("e2e: all passed", flush=True)
    finally:
        if daemon:
            daemon.terminate()
        github.shutdown()
        shutil.rmtree(top, ignore_errors=True)


main()
