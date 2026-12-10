"""End-to-end run of the single-file executable, copied alone into an empty directory.

    python3 -I scripts/e2e-single-file.py server/build/native/kozo [local|ssh|s3 ...]

For each storage (default: all three) it starts `kozo serve` from that directory with an
empty environment and walks what a person and an agent do: the embedded web app and
fonts, GitHub sign-in (against a stand-in GitHub on loopback), a workspace, doc.write and
doc.edit, a streamed media upload read back with Range, a public share page and its
Markdown, a write arriving on the event stream, a personal access token and MCP doc.list /
doc.get.

`ssh` runs an OpenSSH sshd as this user on a loopback port (sshd and ssh-keygen must be
installed) and points KOZO_STORAGE at it, pinned with `kozo ssh-fingerprint`.
`s3` runs a loopback S3 here (path-style, region `auto` as Cloudflare R2) that checks
every request's SigV4 signature itself, points KOZO_STORAGE=s3://kozo-test/prefix at it
with the standard AWS_* credentials and 5 MiB parts, and uploads an image larger than a
part so that it travels as a multipart upload. Its endpoint is a name, s3.kozo.test, that
only a loopback UDP DNS server here answers (ERL_INETRC names it as the one nameserver):
the run fails unless kozo asked it over UDP, as it asks a real resolver for R2's name.
Standard library only.
"""

import hashlib
import hmac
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


class Dns:
    """A UDP DNS server on loopback: `name` is 127.0.0.1 (A), has no other records, and
    every other name is NXDOMAIN. Counts the queries for `name` by type."""

    def __init__(self, name):
        self.name = name
        self.queries = {}
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                packet, peer = self.sock.recvfrom(4096)
            except OSError:
                return
            try:
                reply = self.answer(packet)
            except (IndexError, struct.error, UnicodeDecodeError):
                continue
            self.sock.sendto(reply, peer)

    def answer(self, packet):
        ident, _flags, qdcount = struct.unpack(">HHH", packet[:6])
        if qdcount != 1:
            raise IndexError("one question only")
        labels, i = [], 12
        while packet[i]:
            labels.append(packet[i + 1:i + 1 + packet[i]].decode("ascii"))
            i += 1 + packet[i]
        qtype, _qclass = struct.unpack(">HH", packet[i + 1:i + 5])
        question = packet[12:i + 5]
        name = ".".join(labels).lower()
        answers = b""
        rcode = 3  # NXDOMAIN
        if name == self.name:
            self.queries[qtype] = self.queries.get(qtype, 0) + 1
            rcode = 0
            if qtype == 1:  # A, TTL 0: every lookup asks again
                answers = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 0, 4) + bytes([127, 0, 0, 1])
        flags = 0x8180 | rcode  # response, recursion desired + available
        header = struct.pack(">HHHHHH", ident, flags, 1, 1 if answers else 0, 0, 0)
        return header + question + answers

    def close(self):
        self.sock.close()


class S3(http.server.BaseHTTPRequestHandler):
    """Path-style S3 in memory: objects, Range, ListObjectsV2, CopyObject, multipart.

    Every request must carry a valid SigV4 signature (recomputed here from the raw
    request) for ACCESS_KEY / SECRET_KEY in region `auto`, else 403."""

    protocol_version = "HTTP/1.1"
    BUCKET, ACCESS_KEY, SECRET_KEY = "kozo-test", "AKIDE2EEXAMPLE", "e2e/secret+KEY/EXAMPLE"
    lock = threading.Lock()
    objects = {}  # key -> (bytes, mtime)
    uploads = {}  # upload id -> (key, {part number: bytes})
    stats = {"requests": 0, "bad": 0, "multipart": 0, "copies": 0}

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=None, head=False):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("content-length", str(len(body) if not head else (headers or {}).get("x-size", 0)))
        self.end_headers()
        if not head:
            self.wfile.write(body)

    def error(self, status, code):
        self.reply(status, f"<Error><Code>{code}</Code><Message>{code}</Message></Error>".encode())

    def verified(self, body):
        q = lambda s, safe: urllib.parse.quote(s, safe=safe)
        auth = self.headers.get("authorization", "")
        m = re.fullmatch(r"AWS4-HMAC-SHA256 Credential=([^/]+)/(\d{8})/auto/s3/aws4_request, "
                         r"SignedHeaders=([^,]+), Signature=([0-9a-f]{64})", auth)
        if not m or m.group(1) != self.ACCESS_KEY:
            return False
        date, signed, signature = m.group(2), m.group(3).split(";"), m.group(4)
        payload = self.headers.get("x-amz-content-sha256", "")
        amz_date = self.headers.get("x-amz-date", "")
        if payload != hashlib.sha256(body).hexdigest() or not amz_date.startswith(date):
            return False
        if not {"host", "x-amz-date", "x-amz-content-sha256"} <= set(signed):
            return False
        path, _, raw_query = self.path.partition("?")
        query = sorted((q(k, "-_.~"), q(v, "-_.~"))
                       for k, v in urllib.parse.parse_qsl(raw_query, keep_blank_values=True))
        canonical = "\n".join([
            self.command, q(urllib.parse.unquote(path), "/-_.~"),
            "&".join(f"{k}={v}" for k, v in query),
            "".join(f"{h}:{' '.join(self.headers.get(h, '').split())}\n" for h in signed),
            ";".join(signed), payload])
        scope = f"{date}/auto/s3/aws4_request"
        to_sign = f"AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{hashlib.sha256(canonical.encode()).hexdigest()}"
        key = ("AWS4" + self.SECRET_KEY).encode()
        for part in (date, "auto", "s3", "aws4_request"):
            key = hmac.new(key, part.encode(), hashlib.sha256).digest()
        return hmac.compare_digest(hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest(), signature)

    def handle_one(self):
        body = self.rfile.read(int(self.headers.get("content-length", "0") or 0))
        with self.lock:
            self.stats["requests"] += 1
            if not self.verified(body):
                self.stats["bad"] += 1
                return self.error(403, "SignatureDoesNotMatch")
        path, _, raw_query = self.path.partition("?")
        query = dict(urllib.parse.parse_qsl(raw_query, keep_blank_values=True))
        bucket, _, key = urllib.parse.unquote(path)[1:].partition("/")
        if bucket != self.BUCKET:
            return self.error(404, "NoSuchBucket")
        with self.lock:
            if not key:
                return self.list(query)
            return self.object(key, query, body)

    def list(self, query):
        prefix, delim = query.get("prefix", ""), query.get("delimiter", "")
        names = {}
        for key, (data, mtime) in self.objects.items():
            if not key.startswith(prefix):
                continue
            cut = key.find(delim, len(prefix)) if delim else -1
            if cut >= 0:
                names[key[:cut + 1]] = None
            else:
                names[key] = (data, mtime)
        after = bytes.fromhex(query.get("continuation-token", "")).decode()
        rest = [n for n in sorted(names) if n > after]
        page, more = rest[:min(int(query.get("max-keys", "1000")), 3)], rest[3:]
        esc = lambda s: s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        out = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListBucketResult>",
               f"<IsTruncated>{'true' if more else 'false'}</IsTruncated>"]
        for n in page:
            if names[n] is None:
                out.append(f"<CommonPrefixes><Prefix>{esc(n)}</Prefix></CommonPrefixes>")
            else:
                data, mtime = names[n]
                stamp = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(mtime))
                out.append(f"<Contents><Key>{esc(n)}</Key><LastModified>{stamp}</LastModified>"
                           f"<Size>{len(data)}</Size></Contents>")
        if more:
            out.append(f"<NextContinuationToken>{page[-1].encode().hex()}</NextContinuationToken>")
        out.append("</ListBucketResult>")
        self.reply(200, "".join(out).encode())

    def object(self, key, query, body):
        method = self.command
        if method == "POST" and "uploads" in query:
            upload = os.urandom(8).hex()
            self.uploads[upload] = (key, {})
            return self.reply(200, f"<InitiateMultipartUploadResult><UploadId>{upload}</UploadId>"
                                   f"</InitiateMultipartUploadResult>".encode())
        if method == "POST" and "uploadId" in query:
            target, parts = self.uploads.pop(query["uploadId"])
            numbers = [int(n) for n in re.findall(rb"<PartNumber>(\d+)</PartNumber>", body)]
            if target != key or numbers != list(range(1, len(parts) + 1)):
                return self.error(400, "InvalidPart")
            self.objects[key] = (b"".join(parts[n] for n in numbers), time.time())
            self.stats["multipart"] += 1
            return self.reply(200, b"<CompleteMultipartUploadResult></CompleteMultipartUploadResult>")
        if method == "PUT" and "uploadId" in query:
            self.uploads[query["uploadId"]][1][int(query["partNumber"])] = body
            return self.reply(200, headers={"etag": f'"{hashlib.md5(body).hexdigest()}"'})
        if method == "DELETE" and "uploadId" in query:
            self.uploads.pop(query["uploadId"], None)
            return self.reply(204)
        if method == "PUT" and self.headers.get("x-amz-copy-source"):
            source = urllib.parse.unquote(self.headers["x-amz-copy-source"])
            found = self.objects.get(source.removeprefix(f"/{self.BUCKET}/"))
            if found is None:
                return self.error(404, "NoSuchKey")
            self.objects[key] = (found[0], time.time())
            self.stats["copies"] += 1
            return self.reply(200, b"<CopyObjectResult></CopyObjectResult>")
        if method == "PUT":
            self.objects[key] = (body, time.time())
            return self.reply(200, headers={"etag": f'"{hashlib.md5(body).hexdigest()}"'})
        if method == "DELETE":
            self.objects.pop(key, None)
            return self.reply(204)
        if key not in self.objects:
            return self.reply(404) if method == "HEAD" else self.error(404, "NoSuchKey")
        data, mtime = self.objects[key]
        meta = {"last-modified": time.strftime("%a, %d %b %Y %H:%M:%S GMT", time.gmtime(mtime))}
        if method == "HEAD":
            return self.reply(200, headers=dict(meta, **{"x-size": len(data)}), head=True)
        m = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("range", ""))
        if not m:
            return self.reply(200, data, meta)
        start, end = int(m.group(1)), min(int(m.group(2)), len(data) - 1)
        if start >= len(data):
            return self.error(416, "InvalidRange")
        self.reply(206, data[start:end + 1], dict(meta, **{"content-range": f"bytes {start}-{end}/{len(data)}"}))

    do_GET = do_PUT = do_HEAD = do_DELETE = do_POST = handle_one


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


def walk(port, label, image_side=700):
    c = Client(port)
    web_app(c, label)
    providers = c.json("GET", "/api/v1/auth/providers")
    if providers != {"providers": [{"id": "github", "label": "GitHub", "kind": "oauth", "login_url": "/auth/github"}]}:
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
    image = png(image_side, image_side)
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
    # Events: the stream opens with a keepalive, then a write arrives on it as doc.changed.
    events = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    events.request("GET", f"{base}/events", headers={
        "accept": "text/event-stream", "cookie": "; ".join(f"{k}={v}" for k, v in c.cookies.items())})
    stream = events.getresponse()
    if stream.status != 200 or stream.getheader("content-type") != "text/event-stream":
        fail(f"{label} events: {stream.status} {stream.getheader('content-type')}")

    def frames(text):
        for frame in text.split("\n\n")[:-1]:  # the last one may be cut short
            fields = dict(line.split(": ", 1) for line in frame.split("\n") if ": " in line)
            if "event" in fields and "data" in fields:
                yield fields["event"], json.loads(fields["data"])

    def read_until(found):
        text, deadline = "", time.monotonic() + 10
        while not found(text):
            try:
                chunk = stream.read1(65536) if time.monotonic() < deadline else b""
            except TimeoutError:
                chunk = b""
            if not chunk:
                fail(f"{label} events: not seen in 10 s; got {text[-300:]!r}")
            text += chunk.decode()

    read_until(lambda text: ": keepalive" in text)
    c.json("PUT", f"{base}/doc", {"path": "notes/live.md", "content": "live\n"})
    read_until(lambda text: ("doc.changed", "notes/live.md") in
               [(name, data.get("path")) for name, data in frames(text) if isinstance(data, dict)])
    events.close()
    ok(f"{label} events: keepalive, then doc.changed for a write")
    secret = c.json("POST", "/api/v1/tokens", {"name": "agent", "scopes": ["read"]})["secret"]

    def tool(name, arguments):
        answer = c.json("POST", "/mcp", {"jsonrpc": "2.0", "id": name, "method": "tools/call",
                                         "params": {"name": name, "arguments": arguments}}, bearer=secret)
        if "result" not in answer or answer["result"].get("isError"):
            fail(f"{label} MCP {name}: {answer}")
        return answer["result"]["structuredContent"]

    # One folder (one directory listing): without KOZO_REDIS_URL the whole tree is the
    # index's alone and the storage is never walked for a request.
    folder = path.rsplit("/", 1)[0] if "/" in path else ""
    listed = tool("doc_list", {"workspace_id": ws, "folder": folder, "recursive": False})
    if path not in json.dumps(listed):
        fail(f"{label} MCP doc_list: {listed}")
    got = tool("doc_get", {"workspace_id": ws, "path": path})
    if got["doc"]["content"] != doc["content"]:
        fail(f"{label} MCP doc_get: {got}")
    ok(f"{label} PAT + MCP doc_list / doc_get")


def password_walk(port, label, storage_dir):
    """Zero configuration: no provider and no KOZO_PASSWORD, so the first start made
    `.kozo/password` (plain text) and password sign-in is the way in."""
    with open(os.path.join(storage_dir, ".kozo", "password"), "rb") as f:
        stored = f.read()
    secret = stored.decode().rstrip("\r\n")
    if not stored.endswith(b"\n") or len(secret) < 16 or re.search(r"[\s{}\"]", secret):
        fail(f"{label} .kozo/password is not one plain password line: {stored!r}")
    c = Client(port)
    providers = c.json("GET", "/api/v1/auth/providers")
    if providers != {"providers": [{"id": "password", "label": "Password", "kind": "password",
                                    "login_url": "/auth/password"}]}:
        fail(f"{label} auth.providers: {providers}")
    c.json("POST", "/auth/password", {"password": secret + "x"}, want=401)
    if "kozo_access" in c.cookies:
        fail(f"{label} a wrong password set cookies")
    user = c.json("POST", "/auth/password", {"password": secret})["user"]
    if "kozo_access" not in c.cookies or "kozo_refresh" not in c.cookies:
        fail(f"{label} password sign-in set no cookie pair: {c.cookies}")
    me = c.json("GET", "/api/v1/auth/me")["user"]
    if me["id"] != user["id"] or [i["provider"] for i in me["identities"]] != ["password"]:
        fail(f"{label} auth.me after password sign-in: {me}")
    ok(f"{label} zero config: .kozo/password generated, wrong password 401, "
       f"right one signs {me['id'][:8]}… in, auth.me 200")


def serve(work, env, label, image_side=700, walker=None):
    port = free_port()
    env = dict(env, KOZO_PORT=str(port))
    log = open(os.path.join(os.path.dirname(work), label.rstrip(":/") + ".log"), "wb")
    proc = subprocess.Popen(["./kozo", "serve"], cwd=work, env=env, stdout=log, stderr=subprocess.STDOUT)
    def server_log():
        log.flush()
        with open(log.name, "rb") as f:
            return f.read()[-4000:].decode(errors="replace")

    try:
        # Ready means GET /healthz answers 200: a bare TCP connect only proves the
        # listen socket exists, and closing it at once hands an acceptor an empty EOF.
        ready = None
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and proc.poll() is None:
            try:
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
                conn.request("GET", "/healthz")
                ready = conn.getresponse().status
                conn.close()
                if ready == 200:
                    break
            except (OSError, http.client.HTTPException):
                ready = None
            time.sleep(0.05)
        if proc.poll() is not None:
            fail(f"{label} kozo serve exited with status {proc.returncode} before /healthz answered")
        if ready != 200:
            fail(f"{label} GET /healthz not 200 within 15s (last: {ready})")
        (walker or walk)(port, label, image_side)
        proc.terminate()
        if proc.wait(10) != 0:
            fail(f"{label} SIGTERM exit status {proc.returncode}")
        ok(f"{label} SIGTERM stops the server with status 0")
    except BaseException as e:
        why = "" if isinstance(e, SystemExit) else f" after {type(e).__name__}: {e}"
        print(f"--- {label} kozo log tail{why} (kozo status {proc.poll()}) ---\n{server_log()}", flush=True)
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
    storages = sys.argv[2:] or ["local", "ssh", "s3"]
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
        zero = f"{top}/zero-config-storage"
        zero_env = {"HOME": home, "PATH": "/usr/bin:/bin", "KOZO_STORAGE": f"local://{zero}"}
        serve(work, zero_env, "zero-config", walker=lambda port, label, _: password_walk(port, label, zero))
        if "generated a password in" not in open(f"{top}/zero-config.log", errors="replace").read():
            fail("zero-config: no notice of the generated .kozo/password")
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
            elif storage == "s3":
                s3 = http.server.ThreadingHTTPServer(("127.0.0.1", 0), S3)
                threading.Thread(target=s3.serve_forever, daemon=True).start()
                # The endpoint is a name only the loopback DNS server knows, asked over a
                # connected UDP socket (beamc >= v2026.12.9 sends it to the socket's peer).
                dns = Dns("s3.kozo.test")
                inetrc = os.path.join(top, "inetrc")
                no_resolv_conf = os.path.join(top, "resolv.conf")
                open(no_resolv_conf, "w").close()
                with open(inetrc, "w") as f:
                    # resolv_conf first: setting it replaces the nameservers named before it.
                    f.write(f"{{resolv_conf, {json.dumps(no_resolv_conf)}}}.\n"
                            f"{{nameserver, {{127,0,0,1}}, {dns.port}}}.\n{{lookup, [file, dns]}}.\n")
                env = dict(base_env, KOZO_STORAGE="s3://kozo-test/kozo/e2e", ERL_INETRC=inetrc,
                           KOZO_S3_ENDPOINT=f"http://s3.kozo.test:{s3.server_address[1]}",
                           AWS_ACCESS_KEY_ID=S3.ACCESS_KEY, AWS_SECRET_ACCESS_KEY=S3.SECRET_KEY,
                           KOZO_S3_PART_SIZE=str(5 * 1024 * 1024))
                # A wrong secret stops the start.
                bad = subprocess.run(["./kozo", "serve"], cwd=work, capture_output=True, text=True, timeout=30,
                                     env=dict(env, AWS_SECRET_ACCESS_KEY="wrong", KOZO_PORT=str(free_port())))
                if bad.returncode == 0 or "SignatureDoesNotMatch" not in bad.stdout + bad.stderr:
                    fail(f"s3:// with a wrong secret: {bad.returncode} {bad.stdout[-500:]} {bad.stderr[-500:]}")
                ok("s3:// with a wrong secret stops the start (SignatureDoesNotMatch)")
                S3.stats["bad"] = 0
                # 1500 x 1500 PNG: about 6.4 MiB, more than one 5 MiB part.
                serve(work, env, "s3://", image_side=1500)
                keys = sorted(S3.objects)
                if not any(k.startswith("kozo/e2e/.kozo/signing_key.json") for k in keys):
                    fail(f"s3:// wrote no signing key under the prefix: {keys[:10]}")
                if any(not k.startswith("kozo/e2e/") or "/.uploads/" in k for k in keys):
                    fail(f"s3:// left keys outside the prefix or staging objects: {keys}")
                if S3.stats["bad"] or S3.uploads or S3.stats["multipart"] < 1 or S3.stats["copies"] < 1:
                    fail(f"s3:// loopback: {S3.stats}, open uploads {len(S3.uploads)}")
                ok(f"s3:// {S3.stats['requests']} SigV4 requests all verified, {len(keys)} objects under "
                   f"kozo/e2e/, {S3.stats['multipart']} multipart upload(s) completed and copied, none left open")
                if dns.queries.get(1, 0) < 1:
                    fail(f"s3:// endpoint s3.kozo.test was not resolved over UDP DNS: {dns.queries}")
                ok(f"s3:// endpoint s3.kozo.test resolved by kozo over UDP DNS "
                   f"({dns.queries.get(1, 0)} A queries, queries by type {dns.queries})")
                dns.close()
                s3.shutdown()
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
