"""End-to-end run of the single-file executable, copied alone into an empty directory.

    python3 -I scripts/e2e-single-file.py server/build/native/kozo [local|ssh|s3|sync-replay ...]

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
The ordinary-file walk uses only the standard library. `sync-replay` also runs
Chrome with the actual Web app and requires Node and playwright-core.
`sync-reauth` covers the same frozen batch after the browser has lost its cookies.
`sync-s3-head` and `sync-s3-append` run the same flow with a conditional S3
endpoint. `sync-concurrent`, `sync-migrate` and `sync-scale` select concurrency,
migration/restore and the 10,000-note corpus, respectively.
"""

from contextlib import contextmanager, ExitStack
from collections import Counter, deque
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import hmac
import http.client
import http.server
import json
import os
import random
import re
import selectors
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
import zipfile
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


def stop_fixture(process, signum):
    if process.poll() is not None:
        return process.returncode
    identity = subprocess.run(["ps", "-p", str(process.pid), "-o", "pid=,ppid=,uid="],
                              capture_output=True, check=False, text=True).stdout.split()
    if not identity and process.poll() is not None:
        return process.returncode
    if identity != [str(process.pid), str(os.getpid()), str(os.getuid())]:
        fail(f"refusing to stop unverified fixture PID {process.pid}: {identity}")
    process.send_signal(signum)
    status = process.wait(10)
    remaining = subprocess.run(["ps", "-p", str(process.pid), "-o", "pid="],
                               capture_output=True, check=False, text=True).stdout.strip()
    if remaining:
        fail(f"fixture PID {process.pid} still appears after stopping")
    return status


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
    conditional = True
    conditions = {"create": 0, "update": 0, "mismatch": 0}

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
            current = self.objects.get(key)
            only_new = self.headers.get("if-none-match") == "*"
            expected = self.headers.get("if-match")
            if self.conditional:
                present_etag = f'"{hashlib.md5(current[0]).hexdigest()}"' if current else None
                if (only_new and current is not None) or (expected is not None and expected != present_etag):
                    self.conditions["mismatch"] += 1
                    return self.error(412, "PreconditionFailed")
                if only_new:
                    self.conditions["create"] += 1
                if expected is not None:
                    self.conditions["update"] += 1
            self.objects[key] = (body, time.time())
            return self.reply(200, headers={"etag": f'"{hashlib.md5(body).hexdigest()}"'})
        if method == "DELETE":
            self.objects.pop(key, None)
            return self.reply(204)
        if key not in self.objects:
            return self.reply(404) if method == "HEAD" else self.error(404, "NoSuchKey")
        data, mtime = self.objects[key]
        meta = {"last-modified": time.strftime("%a, %d %b %Y %H:%M:%S GMT", time.gmtime(mtime)),
                "etag": f'"{hashlib.md5(data).hexdigest()}"'}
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

    def tool(self, name, arguments, bearer, want_error=False):
        answer = self.json("POST", "/mcp", {"jsonrpc": "2.0", "id": name, "method": "tools/call",
                                          "params": {"name": name, "arguments": arguments}}, bearer=bearer)
        result = answer.get("result", {})
        if not result or bool(result.get("isError")) != want_error:
            fail(f"MCP {name}: {answer}")
        return result.get("structuredContent") or result


def png(width, height):
    """A valid PNG of incompressible pixels (about width * height * 3 bytes)."""
    rng = random.Random(7)
    rows = b"".join(b"\x00" + rng.randbytes(width * 3) for _ in range(height))

    def chunk(kind, payload):
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows, 0)) + chunk(b"IEND", b"")


def make_corpus(destination):
    """Produce the shared native/web fixture without requiring a running Kozo."""
    destination = Path(destination)
    destination.mkdir()
    with tempfile.TemporaryDirectory(prefix="kozo-fixture-video-") as video_work:
        video = Path(video_work, "test.mp4")
        subprocess.run([os.environ.get("KOZO_FIXTURE_FFMPEG", "ffmpeg"), "-nostdin", "-v", "error",
                        "-f", "lavfi", "-i", "testsrc=size=160x120:rate=12:duration=2",
                        "-an", "-c:v", "libx264", "-threads", "1", "-pix_fmt", "yuv420p",
                        "-movflags", "+faststart", str(video)], check=True, timeout=30)
        entries = {}
        for ext, body in (("png", png(128, 96)), ("mp4", video.read_bytes())):
            digest = hashlib.sha256(body).hexdigest()
            entries[ext] = (f"assets/{digest[:2]}/{digest}.{ext}", body)
    manifest = {}
    with zipfile.ZipFile(destination / "workspace.zip", "x", compression=zipfile.ZIP_DEFLATED) as archive:
        def store(path, body):
            manifest[path] = {"size": len(body), "sha256": hashlib.sha256(body).hexdigest()}
            entry = zipfile.ZipInfo(path)
            archive.writestr(entry, body, compress_type=zipfile.ZIP_DEFLATED)

        for i in range(10000):
            title = f"Fixture note {i:05d}"
            content = f"# {title}\r\n\r\n第{i:05d}篇藏在树叶后面。\r\n".encode()
            media = entries.get("png" if i == 0 else "mp4" if i == 9999 else "")
            if media:
                content += f"\r\n![{title}]({media[0]})\r\n".encode()
            store(f"note-{i:05d}.md", content)
        for path, body in entries.values():
            store(path, body)
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"corpus: 10000 notes and 2 original assets, {sum(v['size'] for v in manifest.values())} B", flush=True)


def verify_corpus(manifest_path, input_path):
    manifest = json.loads(Path(manifest_path).read_text(encoding="utf-8"))
    with zipfile.ZipFile(input_path) as archive:
        files = [name for name in archive.namelist() if not name.endswith("/")]
        if len(files) != len(set(files)):
            fail("corpus archive repeats a path")
        header = "kozo-backup/manifest.json"
        records = {name for name in files if re.fullmatch(r"kozo-backup/records/\d+\.json", name)}
        if header in files:
            if json.loads(archive.read(header)) != {"format": "kozo-local-backup", "version": 1}:
                fail("offline backup has an unexpected format")
            documents = {path for path in manifest if path.endswith(".md")}
            seen = set()
            for name in records:
                record = json.loads(archive.read(name))
                if name == "kozo-backup/records/0.json":
                    if record.get("kind") != "archive_state":
                        fail("offline backup has an invalid replica state record")
                    continue
                path = record.get("path")
                if path not in documents or path in seen or record.get("kind") != "doc":
                    fail(f"offline backup contains an unexpected replica record: {name}")
                original = archive.read(path).decode("utf-8")
                if (record.get("local_body") != original or record.get("base_body") != original
                        or record.get("trashed") or record.get("private") or record.get("pending")):
                    fail(f"offline backup changed the original replica record for {path}")
                seen.add(path)
            if seen != documents:
                fail(f"offline backup has {len(seen)} replica records, expected {len(documents)}")
            files = [name for name in files if name != header and name not in records]
        if len(files) != len(manifest) or set(files) != set(manifest):
            fail(f"corpus list differs: {len(files)} ZIP entries, expected {len(manifest)}")
        for path, expected in manifest.items():
            if archive.getinfo(path).file_size != expected["size"]:
                fail(f"corpus size differs: {path}")
            data = archive.read(path)
            if len(data) != expected["size"] or hashlib.sha256(data).hexdigest() != expected["sha256"]:
                fail(f"corpus original differs: {path}")
    ok(f"corpus: {len(manifest)} exact names, byte counts and original SHA-256 values")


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


def github_sign_in(c, label):
    # GitHub sign-in: the redirect carries a state, the callback trades the code.
    status, h, _ = c.request("GET", "/auth/github?return_to=/")
    location = h.get("location", "")
    state = urllib.parse.parse_qs(urllib.parse.urlparse(location).query).get("state", [""])[0]
    if status != 303 or not state:
        fail(f"{label} /auth/github: {status} {location}")
    status, h, body = c.request("GET", "/auth/github/callback?" + urllib.parse.urlencode({"code": "good", "state": state}))
    if status != 303 or "kozo_access" not in c.cookies:
        fail(f"{label} sign-in callback: {status} {body[:300]!r}")
    return c.json("GET", "/api/v1/auth/me")


def walk(port, label, image_side=700):
    c = Client(port)
    web_app(c, label)
    providers = c.json("GET", "/api/v1/auth/providers")
    if providers != {"providers": [{"id": "github", "label": "GitHub", "kind": "oauth", "login_url": "/auth/github"}]}:
        fail(f"{label} auth.providers: {providers}")
    me = github_sign_in(c, label)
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

    # One folder (one directory listing): without KOZO_REDIS_URL the whole tree is the
    # index's alone and the storage is never walked for a request.
    folder = path.rsplit("/", 1)[0] if "/" in path else ""
    listed = c.tool("doc_list", {"workspace_id": ws, "folder": folder, "recursive": False}, secret)
    if path not in json.dumps(listed):
        fail(f"{label} MCP doc_list: {listed}")
    got = c.tool("doc_get", {"workspace_id": ws, "path": path}, secret)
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


@contextmanager
def serving(work, env, label, port=None, crash=False):
    port = port or free_port()
    env = dict(env, KOZO_PORT=str(port))
    log = open(os.path.join(os.path.dirname(work), label.rstrip(":/") + ".log"), "ab")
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
        yield port
        if crash:
            if stop_fixture(proc, signal.SIGKILL) != -signal.SIGKILL:
                fail(f"{label} exited before the crash boundary: {proc.returncode}")
        else:
            if stop_fixture(proc, signal.SIGTERM) != 0:
                fail(f"{label} SIGTERM exit status {proc.returncode}")
            ok(f"{label} SIGTERM stops the server with status 0")
    except BaseException as e:
        why = "" if isinstance(e, SystemExit) else f" after {type(e).__name__}: {e}"
        print(f"--- {label} kozo log tail{why} (kozo status {proc.poll()}) ---\n{server_log()}", flush=True)
        raise
    finally:
        stop_fixture(proc, signal.SIGKILL)
        log.close()


def serve(work, env, label, image_side=700, walker=None):
    with serving(work, env, label) as port:
        (walker or walk)(port, label, image_side)


@contextmanager
def loopback(handler):
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(5)


@contextmanager
def sync_proxy(upstream):
    """Disable SSE and drop one committed write after reading its real reply."""
    class Proxy(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def relay(self):
            self.connection.settimeout(30)
            path = urllib.parse.urlsplit(self.path).path
            if path.endswith("/events"):
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.send_header("cache-control", "no-store")
                self.end_headers()
                try:
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
                    self.server.events_done.wait()
                except OSError:
                    pass
                return
            body = self.rfile.read(int(self.headers.get("content-length", 0)))
            connection = http.client.HTTPConnection("127.0.0.1", upstream, timeout=30)
            outgoing = {k: v for k, v in self.headers.items() if k.lower() not in {"connection", "accept-encoding"}}
            api = path.startswith(("/api/", "/auth/"))
            is_push = self.command == "POST" and path.endswith("/sync/push")
            gated = False
            try:
                with self.server.delivery:
                    if api and self.server.frozen:
                        return
                    if api:
                        self.server.api_requests += 1
                    gated = is_push and self.server.armed
                    if gated:
                        self.server.pushes_in_flight += 1
                connection.request(self.command, self.path, body=body or None, headers=outgoing)
                response = connection.getresponse()
                data = response.read()
                if api and self.server.slow_api:
                    latency, byte_rate = self.server.slow_api
                    time.sleep(latency + (len(body) + len(data)) / byte_rate)
                with self.server.delivery:
                    if path == "/healthz" or api and any(part in path for part in ("/sync/", "/stages", "/auth/")):
                        detail = {}
                        if data and "application/json" in (response.getheader("content-type") or ""):
                            try:
                                reply = json.loads(data)
                            except (json.JSONDecodeError, UnicodeDecodeError):
                                reply = {}
                            detail = {key: reply[key] for key in ("status", "code", "reason", "message")
                                      if isinstance(reply, dict) and isinstance(reply.get(key), str)}
                            if path.endswith("/sync/snapshot") and response.status == 200 and reply.get("status") == "ok":
                                token = json.loads(body).get("page_token", "")
                                self.server.snapshot_pages[token] += 1
                                self.server.snapshot_rows += len(reply["entries"])
                                self.server.snapshot_ids.update({
                                    entry["path"]: entry["object_id"] for entry in reply["entries"]
                                    if entry["kind"] == "doc" and entry.get("path") and entry["deleted_at"] is None
                                })
                                if not reply["next_page_token"]:
                                    self.server.snapshot_done.set()
                        self.server.recent_requests.append((self.command, path, response.status, detail))
                    if is_push and response.status == 200:
                        batch = json.loads(body)
                        key = (batch["replica_id"], batch["batch_id"], batch["digest"])
                        self.server.push_requests[key] += 1
                    if gated:
                        self.server.pushes_in_flight -= 1
                        gated = False
                        self.server.delivery.notify_all()
                        if 200 <= response.status < 300:
                            answer = json.loads(data)
                            if answer.get("status") == "committed" and not self.server.frozen:
                                self.server.lost = (json.loads(body), answer)
                                self.server.frozen = True
                                self.server.dropped.set()
                    elif api and not is_push:
                        # Including requests whose upstream reads started before the commit.
                        self.server.delivery.wait_for(lambda: self.server.frozen or self.server.pushes_in_flight == 0)
                    if api and self.server.frozen:
                        self.connection.shutdown(socket.SHUT_RDWR)
                        return
                    self.send_response(response.status)
                    for k, v in response.getheaders():
                        if k.lower() not in {"transfer-encoding", "connection", "server", "date"}:
                            self.send_header(k, v)
                    self.end_headers()
                    if self.command != "HEAD":
                        self.wfile.write(data)
                        self.server.delivered_bytes += len(data)
                    if (self.server.lost and path.endswith(("/sync/status", "/sync/pull", "/sync/push"))
                            and response.status == 200 and self.recovered_receipt(data)):
                        self.server.recovered.set()
            except (OSError, http.client.HTTPException):
                # A connection can disappear while either endpoint is restarting.
                self.close_connection = True
            finally:
                connection.close()
                if gated:
                    with self.server.delivery:
                        self.server.pushes_in_flight -= 1
                        self.server.delivery.notify_all()

        def recovered_receipt(self, data):
            original = self.server.lost[1]["receipt"]
            reply = json.loads(data)
            receipts = [reply.get("receipt")]
            for commit in reply.get("commits", []):
                receipts.extend(entry["receipt"] for entry in commit["receipts"] if entry["status"] == "committed")
            return any(receipt == original for receipt in receipts)

        do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = relay

    with loopback(Proxy) as proxy:
        proxy.events_done = threading.Event()
        proxy.armed = proxy.frozen = False
        proxy.pushes_in_flight = 0
        proxy.delivered_bytes = 0
        proxy.api_requests = 0
        proxy.slow_api = None
        proxy.snapshot_pages = Counter()
        proxy.snapshot_ids = {}
        proxy.snapshot_rows = 0
        proxy.snapshot_done = threading.Event()
        proxy.push_requests = Counter()
        proxy.recent_requests = deque(maxlen=24)
        proxy.dropped = threading.Event()
        proxy.recovered = threading.Event()
        proxy.delivery = threading.Condition()
        proxy.lost = None
        try:
            yield proxy
        finally:
            proxy.events_done.set()


@contextmanager
def browser(profile, log_file):
    driver = os.path.join(ROOT, "scripts", "e2e-sync-browser.mjs")
    with open(log_file, "ab") as log, subprocess.Popen(
        ["node", driver, profile], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
    ) as process, selectors.DefaultSelector() as ready:
        ready.register(process.stdout, selectors.EVENT_READ)

        def call(action, seconds=55, **args):
            request = json.dumps({"action": action, "args": args}) + "\n"
            try:
                process.stdin.write(request.encode())
                process.stdin.flush()
            except BrokenPipeError:
                fail(f"browser exited before {action}; see {log_file}")
            if not ready.select(timeout=seconds):
                fail(f"browser {action}: no result within {seconds} s; see {log_file}")
            line = process.stdout.readline()
            if not line:
                fail(f"browser exited during {action}; see {log_file}")
            answer = json.loads(line)
            if answer.get("ok") is not True:
                fail(f"browser {action}: {json.dumps(answer, ensure_ascii=False)}; see {log_file}")
            return answer

        try:
            yield call
        finally:
            process.stdin.close()
            try:
                process.wait(15)
            except subprocess.TimeoutExpired:
                stop_fixture(process, signal.SIGKILL)


def sync_workspace(client, name):
    create = {"name": name, "creation_id": uuid.uuid4().hex}
    path = "/api/v1/sync/workspaces"
    workspace = client.json("POST", path, create)["workspace"]
    replay = client.json("POST", path, create)["workspace"]
    if workspace["id"] != replay["id"] or workspace["sync_mode"] != "sync_v1":
        fail("explicit workspace creation did not preserve synchronized mode and identity on retry")
    return workspace["id"]


def workspace_modes(client):
    path = "/api/v1/workspaces"
    plain = client.json("POST", path, {"name": "ordinary-control"})["workspace"]
    if plain["sync_mode"] != "files":
        fail("an unspecified workspace creation did not choose ordinary files")
    error = client.json("POST", f"{path}/{plain['id']}/sync/snapshot", {}, want=409)
    if error.get("code") != "sync_not_enabled":
        fail(f"ordinary space sync error: {error}")
    before = client.json("GET", path)
    status, _, data = client.request("POST", path, {
        "name": "must-not-appear", "sync_mode": "sync_v1", "creation_id": uuid.uuid4().hex,
    })
    if not 400 <= status < 500 or before != client.json("GET", path):
        fail(f"ordinary creation path accepted explicit sync or changed workspace listing: {status} {data[:250]!r}")


def sync_pages(client, base, limit):
    first = client.json("POST", f"{base}/sync/snapshot", {"limit": limit})
    page = first
    tokens = set()
    while True:
        if page["snapshot"] != first["snapshot"]:
            fail("snapshot pagination crossed a published version")
        yield page, first["members_rev"]
        token = page["next_page_token"]
        if token is None:
            return
        if token in tokens:
            fail("snapshot repeated a page token")
        tokens.add(token)
        page = client.json("POST", f"{base}/sync/snapshot",
                           {"limit": limit, "snapshot": first["snapshot"], "page_token": token})


def sync_entry(client, base, path):
    for page, members in sync_pages(client, base, limit=100):
        if path is None:
            return None, page["snapshot"], members
        for entry in page["entries"]:
            if entry.get("path") == path:
                return entry, page["snapshot"], members
    fail(f"snapshot does not contain {path}")


def all_sync_entries(client, base, limit=100):
    entries = {}
    for page, _ in sync_pages(client, base, limit):
        for entry in page["entries"]:
            if entry["kind"] == "asset":
                object_id = f"asset:{entry['sha256']}.{entry['ext']}"
            else:
                object_id = entry["object_id"]
            if object_id in entries:
                fail(f"snapshot repeated object {object_id}")
            entries[object_id] = entry
    return page["snapshot"], entries


def read_sync_body(client, entry):
    spec = entry["body"]
    status, _, body = client.request("GET", spec["url"])
    if status != 200 or len(body) != spec["size"] or hashlib.sha256(body).hexdigest() != spec["sha256"]:
        fail(f"body metadata and served bytes disagree for {entry['path']}: HTTP {status}")
    return body


def check_public(client, token, original):
    status, _, markdown = client.request("GET", f"/s/{token}.md")
    if status != 200 or markdown != original:
        fail(f"public link returned wrong document: HTTP {status} body sha256 {hashlib.sha256(markdown).hexdigest()}")


def check_zip_contents(source, expected):
    with zipfile.ZipFile(source) as archive:
        names = [name for name in archive.namelist() if not name.endswith("/")]
        if sorted(names) != sorted(expected):
            fail(f"{Path(source).name} contains unexpected entries: {names}")
        for path, original in expected.items():
            if archive.read(path) != original:
                fail(f"{Path(source).name} changed {path}")


def batch_digest(operations):
    return hashlib.sha256(json.dumps(operations, ensure_ascii=False, separators=(",", ":")).encode()).hexdigest()


def replay_sync(top, work, env, local=False, reauth=False):
    password = "only for the isolated sync test"
    env = dict(env, KOZO_PASSWORD=password)
    first, second = free_port(), free_port()
    image = png(1024, 1024)
    photo_hash = hashlib.sha256(image).hexdigest()
    picture = os.path.join(top, "phone-photo.png")
    with open(picture, "wb") as f:
        f.write(image)
    raw_block = b"<!-- preserve this raw Markdown\r\nwith original line endings -->\r\n"
    original = b"Friday departure.\n\n" + raw_block
    changed = "Saturday departure."
    original_path, moved_path = "a.md", "archive/a.md"
    second_conflict_path = "second-conflict.md"
    second_base = "Another original note."
    with ExitStack() as cache, sync_proxy(first) as proxy, browser(
        os.path.join(top, "phone"), os.path.join(top, "chrome.log"),
    ) as phone:
        origin = f"http://127.0.0.1:{proxy.server_address[1]}"
        server_env = dict(env, KOZO_PUBLIC_URL=origin)
        if local:
            redis_port, redis_secret = free_port(), uuid.uuid4().hex
            cache.enter_context(serving_redis(top, redis_port, redis_secret))
            server_env["KOZO_REDIS_URL"] = f"redis://:{redis_secret}@127.0.0.1:{redis_port}/0"
        with serving(work, server_env, "sync-a", first, crash=True), serving(work, server_env, "sync-b", second, crash=True):
            agent = Client(second)
            agent.json("POST", "/auth/password", {"password": password})
            if local:
                workspace_modes(agent)
            ws = sync_workspace(agent, "Travel plans")
            base = f"/api/v1/workspaces/{ws}"
            pat = agent.json("POST", "/api/v1/tokens", {"name": "fixture-agent", "scopes": ["read", "write", "share"]})["secret"]

            def mcp(tool, args, cursor, **preconditions):
                sync = dict(preconditions, idempotency_key=uuid.uuid4().hex, cursor=cursor)
                return agent.tool(tool, dict(args, workspace_id=ws, sync=sync), pat)

            _, cursor, members = sync_entry(agent, base, None)
            mcp("folder_create", {"path": "archive"}, cursor,
                object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)
            archive, cursor, members = sync_entry(agent, base, "archive")
            mcp("doc_write", {"path": original_path, "content": original.decode()}, cursor,
                object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)
            before, cursor, members = sync_entry(agent, base, original_path)
            share = mcp("share_create", {"path": original_path}, cursor,
                        object_id=before["object_id"], generation=before["generation"],
                        content_rev=before["content_rev"], members_rev=members, share_rev=before["share_rev"],
                        nonce=uuid.uuid4().hex)["share"]["token"]
            if local and not reauth:
                _, cursor, members = sync_entry(agent, base, None)
                mcp("doc_write", {"path": second_conflict_path, "content": second_base + "\r\n"}, cursor,
                    object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)
            if read_sync_body(agent, before) != original:
                fail("the original Markdown bytes changed during fixture setup")
            check_public(Client(second), share, original)
            status, _, negative = agent.request("PUT", f"{base}/doc", {
                "path": original_path, "content": "old write", "base_rev": before["body"]["sha256"],
            })
            if status != 428 or json.loads(negative).get("code") != "sync_precondition_required":
                fail(f"path-only old write was not rejected with a precondition error: {status} {negative[:250]!r}")
            if read_sync_body(agent, sync_entry(agent, base, original_path)[0]) != original:
                fail("the old request changed document bytes")

            doc_url = f"{origin}/w/{ws}/{original_path}"
            phone("launch", origin=origin)
            phone("signIn", password=password)
            phone("open", url=doc_url)
            phone("waitLine", text="Friday departure.")
            phone("waitWorkspaceReady", name="Travel plans", seconds=95)
            # Login precedes the outage. Establish that this profile can
            # reopen authenticated before testing abrupt process death.
            phone("close")
            phone("launch", origin=doc_url)
            phone("waitAuthenticated")
            phone("waitLine", text="Friday departure.")
            ok("an established profile reopened with its original session")
            if local:
                if redis_command(redis_port, redis_secret, "FLUSHDB") != b"+OK":
                    fail("could not flush the isolated derived Redis state before going offline")
                cache.close()
            phone("offline", enabled=True)
            phone("replaceLine", oldText="Friday departure.", newText=changed)
            phone("pick", file=picture)
            phone("waitPhoto", digest=photo_hash)
            phone("waitText", text="Offline · Saved locally")
            ok(f"offline edit and {len(image)} B original PNG saved through the real Chrome picker")
            phone("crash")
            phone("launch", origin=doc_url, offline=True)
            phone("waitLine", text=changed)
            phone("waitPhoto", digest=photo_hash)
            phone("waitText", text="Offline · Saved locally")
            ok("offline device cold boot reopened the edit and served original PNG bytes from local storage")

            before, cursor, members = sync_entry(agent, base, original_path)
            mcp("doc_move", {"from": original_path, "to": moved_path}, cursor,
                object_id=before["object_id"], generation=before["generation"],
                location_rev=before["location_rev"], parent_id=archive["object_id"],
                members_rev=members, share_rev=before["share_rev"])
            _, cursor, members = sync_entry(agent, base, None)
            mcp("doc_write", {"path": original_path, "content": original.decode()}, cursor,
                object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)
            moved, _, _ = sync_entry(agent, base, moved_path)
            reused, _, _ = sync_entry(agent, base, original_path)
            if (moved["object_id"] != before["object_id"] or reused["object_id"] == moved["object_id"]
                    or moved["body"]["sha256"] != reused["body"]["sha256"]):
                fail("MCP move and old-path reuse did not create two identities with equal bytes")
            check_public(Client(second), share, original)
            proxy.armed = True
            phone("offline", enabled=False)
            if not proxy.dropped.wait(45):
                diagnostic = phone("diagnostics")
                with proxy.delivery:
                    relay = list(proxy.recent_requests)
                fail("the online browser never produced a committed sync.push response to drop\n"
                     f"browser {json.dumps(diagnostic, ensure_ascii=False)}\n"
                     f"upstream {json.dumps(relay, ensure_ascii=False)}")
            request, response = proxy.lost
            operations = request["operations"]
            if not isinstance(operations, list) or batch_digest(operations) != request["digest"]:
                fail("phone did not send the same canonical operation array that it hashed")
            if reauth:
                phone("forgetSessionCookies")
                phone("close")
                phone("launch", origin=doc_url, offline=True)
                phone("assertSignedOutCookies")
            phone("crash")
            ok(f"browser batch {request['batch_id']} digest {request['digest']} committed; "
               "proxy dropped the success and blocked every other API reply")

        with serving(work, server_env, "sync-a", first), serving(work, server_env, "sync-b", second):
            query = {key: request[key] for key in ("replica_id", "batch_id", "digest", "cursor")}
            status = agent.json("POST", f"{base}/sync/status", query)
            replay = agent.json("POST", f"{base}/sync/push", request)
            if status.get("status") != "committed" or response["receipt"] != status["receipt"] or response != replay:
                fail("second instance did not recover the original receipt after restart and replay")
            with proxy.delivery:
                proxy.armed = proxy.frozen = False
                proxy.delivery.notify_all()
            phone("launch", origin=doc_url)
            if reauth:
                phone("signIn", password=password)
                phone("waitAuthenticated")
            phone("open", url=f"{origin}/w/{ws}/{moved_path}")
            phone("waitLine", text=changed)
            phone("waitText", text="Synced")
            if not proxy.recovered.is_set():
                fail("the restarted browser did not receive the original receipt through sync.status, sync.pull or sync.push")
            new, _, _ = sync_entry(agent, base, moved_path)
            old, _, _ = sync_entry(agent, base, original_path)
            if new["object_id"] != moved["object_id"] or old["object_id"] != reused["object_id"]:
                fail("client replay changed a document identity")
            moved_body = read_sync_body(agent, new)
            image_path = f"assets/{photo_hash[:2]}/{photo_hash}.png".encode()
            expected = re.escape(changed.encode() + b"\n\n") + rb"!\[[^\]\r\n]*\]\(" + re.escape(image_path + b")\n\n" + raw_block)
            if not re.fullmatch(expected, moved_body):
                fail(f"moved original differs from the single-line edit plus one image: {moved_body!r}")
            if read_sync_body(agent, old) != original:
                fail("offline replay overwrote the doc that reused the path")
            public = Client(second)
            check_public(public, share, moved_body)
            media_status, headers, raw = public.request("GET", f"/s/{share}/assets/{photo_hash}")
            if media_status != 200 or raw != image or not headers.get("content-type", "").startswith("image/png"):
                fail(f"public media does not match the original PNG bytes: HTTP {media_status}")
            sign_in = " and same-account sign-in" if reauth else ""
            ok(f"after both server restarts{sign_in}: original receipt at {status['receipt']['cursor']['commit_id']}; "
               f"moved {new['object_id']} sha256 {new['body']['sha256']}; "
               f"reused {old['object_id']} sha256 {old['body']['sha256']}; "
               f"public PNG {len(image)} B sha256 {photo_hash}")

            if local:
                cache.enter_context(serving_redis(top, redis_port, redis_secret))
                ok("the original receipt and bytes survived while the flushed Redis was stopped; Redis restarted empty")
            if local and not reauth:
                private = "Private offline Saturday note."
                published = "Sunday departure."
                second_private = "A separate private edit."
                second_published = b"Another published note.\r\n"
                moved_url = f"{origin}/w/{ws}/{moved_path}"
                second_url = f"{origin}/w/{ws}/{second_conflict_path}"
                phone("open", url=second_url)
                phone("waitLine", text=second_base)
                phone("open", url=moved_url)
                phone("waitLine", text=changed)
                phone("offline", enabled=True)
                phone("replaceLine", oldText=changed, newText=private)
                phone("waitText", text="Offline · Saved locally")
                phone("open", url=second_url)
                phone("waitLine", text=second_base)
                phone("replaceLine", oldText=second_base, newText=second_private)
                phone("waitText", text="Offline · Saved locally")
                phone("open", url=moved_url)
                phone("waitLine", text=private)

                remote_bytes = moved_body.replace(changed.encode(), published.encode(), 1)
                for path, content in ((moved_path, remote_bytes), (second_conflict_path, second_published)):
                    current, cursor, members = sync_entry(agent, base, path)
                    mcp("doc_write", {"path": path, "content": content.decode()}, cursor,
                        object_id=current["object_id"], generation=current["generation"],
                        content_rev=current["content_rev"], share_rev=current["share_rev"], members_rev=members)
                phone("offline", enabled=False)
                phone("waitLine", text=published)
                phone("openRecovery", fileName=Path(moved_path).name, anotherFile=second_conflict_path)
                phone("offline", enabled=True)
                recovered_file = Path(top, "recovery.md")
                phone("download", name="Export Markdown", fileName=Path(moved_path).name, file=str(recovered_file))
                expected_copy = moved_body.replace(changed.encode(), private.encode(), 1)
                if recovered_file.read_bytes() != expected_copy:
                    fail("private recovery Markdown did not preserve every byte of the selected draft")
                recovery_zip = os.path.join(top, "recovery.zip")
                phone("download", name="Export recovery ZIP", fileName=Path(moved_path).name, file=recovery_zip)
                asset_path = image_path.decode()
                check_zip_contents(recovery_zip, {Path(moved_path).name: expected_copy, asset_path: image})

                phone("open", url=moved_url)
                phone("waitLine", text=published)
                phone("openDocumentActions")
                document_zip = os.path.join(top, "document.zip")
                phone("download", name="Export as ZIP", startsWith=True, file=document_zip)
                check_zip_contents(document_zip, {moved_path: remote_bytes, asset_path: image})
                phone("offlineAvailability", name="Travel plans")
                library_zip = os.path.join(top, "library.zip")
                phone("download", name="Export workspace ZIP", file=library_zip)
                check_zip_contents(library_zip, {
                    original_path: original, moved_path: remote_bytes, second_conflict_path: second_published,
                    asset_path: image,
                })
                check_public(public, share, remote_bytes)
                if read_sync_body(agent, sync_entry(agent, base, moved_path)[0]) != remote_bytes:
                    fail("the same-line offline edit escaped into the published workspace")
                ok("private recovery Markdown and ZIP matched the selected draft and original PNG; "
                   "the ordinary document ZIP, library ZIP and public link excluded both recovery drafts")

                phone("open", url=f"{origin}/w/{ws}/{moved_path}")
                phone("waitLine", text=published)
                quota = phone("limitStorage", bytes=0)["quota"]
                unsaved = "Retain this edit when local storage is full."
                phone("replaceLine", oldText=published, newText=unsaved)
                phone("waitText", text="Offline · Not saved")
                phone("waitLine", text=unsaved)
                check_public(public, share, remote_bytes)
                ok(f"{quota} kept the edit visible and withheld the local-save acknowledgement")


def sync_s3(top, work, env, mode):
    class Bucket(S3):
        objects, uploads = {}, {}
        stats = {"requests": 0, "bad": 0, "multipart": 0, "copies": 0}
        conditions = {"create": 0, "update": 0, "mismatch": 0}

    with loopback(Bucket) as bucket:
        options = dict(env, KOZO_STORAGE=f"s3://kozo-test/sync-{mode}",
                       KOZO_S3_REGION="auto", KOZO_S3_PATH_STYLE="true",
                       KOZO_S3_ENDPOINT=f"http://127.0.0.1:{bucket.server_address[1]}",
                       AWS_ACCESS_KEY_ID=S3.ACCESS_KEY, AWS_SECRET_ACCESS_KEY=S3.SECRET_KEY)
        plain = dict(options, KOZO_STORAGE=f"s3://kozo-test/plain-{mode}", KOZO_PASSWORD="isolated setup")
        with serving(work, plain, f"s3-no-declaration-{mode}") as port:
            c = Client(port)
            c.json("POST", "/auth/password", {"password": plain["KOZO_PASSWORD"]})
            workspace_modes(c)
            before = c.json("GET", "/api/v1/workspaces")
            status, _, data = c.request("POST", "/api/v1/sync/workspaces", {
                "name": "undeclared", "creation_id": uuid.uuid4().hex,
            })
            if status < 400 or before != c.json("GET", "/api/v1/workspaces"):
                fail(f"s3 {mode}: undeclared endpoint enabled a space: {status} {data[:250]!r}")
        replay_sync(top, work, dict(options, KOZO_S3_PUBLICATION=mode))
        if Bucket.stats["bad"] or Bucket.conditions["create"] == 0 or Bucket.conditions["mismatch"] == 0:
            fail(f"s3 {mode}: conditions were not verified: {Bucket.conditions}, {Bucket.stats}")
        if mode == "head" and Bucket.conditions["update"] == 0:
            fail("s3 head: no successful conditional update")
        ok(f"s3 {mode}: {Bucket.conditions}")

        Bucket.conditional = False
        broken = dict(options, KOZO_STORAGE=f"s3://kozo-test/broken-{mode}",
                      KOZO_S3_PUBLICATION=mode, KOZO_PASSWORD="isolated setup")
        with serving(work, broken, f"s3-missing-condition-{mode}") as port:
            c = Client(port)
            c.json("POST", "/auth/password", {"password": "isolated setup"})
            before = c.json("GET", "/api/v1/workspaces")
            status, _, data = c.request("POST", "/api/v1/sync/workspaces", {
                "name": "unsafe", "creation_id": uuid.uuid4().hex,
            })
            if status < 400 or before != c.json("GET", "/api/v1/workspaces"):
                fail(f"s3 {mode}: deployment ignoring conditions could enable a space: {status} {data[:250]!r}")
        ok(f"s3 {mode}: opt-in could not enable a space when the endpoint ignored conditions")


def offline_cli(work, env, *args, success=True):
    completed = subprocess.run(["./kozo", "sync", *args], cwd=work, env=env,
                               capture_output=True, text=True, timeout=120)
    if (completed.returncode == 0) != success:
        fail(f"kozo sync {args[0]}: {completed.returncode}, {completed.stdout[-1000:]} {completed.stderr[-1000:]}")
    if completed.returncode == 0:
        return json.loads(completed.stdout)


def load_corpus(top):
    corpus = Path(os.environ.get("KOZO_SYNC_CORPUS_DIR", Path(top, "corpus")))
    if not corpus.exists():
        make_corpus(corpus)
    manifest = corpus / "manifest.json"
    package = corpus / "workspace.zip"
    verify_corpus(manifest, package)
    with zipfile.ZipFile(package) as fixture:
        return manifest, {name: fixture.read(name) for name in fixture.namelist()}


def migration_sync(top, work, env, scale=False):
    root = Path(top, "migration-scale" if scale else "migration")
    archive = Path(top, "backup-scale" if scale else "backup")
    restored = Path(top, "restored-scale" if scale else "restored")
    password = "isolated migration"
    env = dict(env, KOZO_PASSWORD=password, KOZO_STORAGE=f"local://{root}")
    shared_path = "note-00000.md" if scale else "shared.md"
    if scale:
        manifest, entries = load_corpus(top)
    else:
        entries = {shared_path: b"Original document.\r\n\r\n<!-- preserve verbatim -->\r\n"}
    original = entries[shared_path]
    with serving(work, env, "migration-files") as port:
        client = Client(port)
        client.json("POST", "/auth/password", {"password": password})
        ws = client.json("POST", "/api/v1/workspaces", {"name": "Migration fixture"})["workspace"]["id"]
        base = f"/api/v1/workspaces/{ws}"
        if not scale:
            client.json("PUT", f"{base}/doc", {"path": shared_path, "content": original.decode()})
            client.json("PUT", f"{base}/doc", {"path": "deleted.md", "content": "Still restorable.\r\n"})
            client.json("DELETE", f"{base}/doc?path=deleted.md")
            token = client.json("POST", f"{base}/shares", {"path": shared_path})["share"]["token"]
            check_public(Client(port), token, original)
    files = root / "workspaces" / ws
    if scale:
        # The safe source is an empty ordinary-file fixture workspace. Populate
        # it as an external editor would, before re-enabling its server.
        for path, content in entries.items():
            destination = files / path
            destination.parent.mkdir(parents=True, exist_ok=True)
            with destination.open("xb") as f:
                f.write(content)
        with serving(work, env, "scale-baseline-share") as port:
            client.port = port
            token = client.json("POST", f"{base}/shares", {"path": shared_path})["share"]["token"]
            check_public(Client(port), token, original)
        probes = (shared_path, "note-09999.md")
    else:
        # An approved plan is only valid for its exact source bytes.
        reserved = files / "checked-source.md"
        plan = offline_cli(work, env, "plan", ws)
        reserved.write_bytes(b"Added after preparing the plan.\n")
        offline_cli(work, env, "migrate", ws, plan["plan_digest"], "--offline", success=False)
        entries[reserved.name] = reserved.read_bytes()
        probes = (shared_path, reserved.name)
    doc_paths = {path for path in entries if path.endswith(".md")}
    plan = offline_cli(work, env, "plan", ws)
    start = time.monotonic()
    initial = offline_cli(work, env, "migrate", ws, plan["plan_digest"], "--offline")
    migrate_ms = (time.monotonic() - start) * 1000
    replay = offline_cli(work, env, "migrate", ws, plan["plan_digest"], "--offline")
    if replay != initial:
        fail("replaying the same migration produced a different published root")

    with serving(work, env, "migration-published") as port:
        client.port = port
        workspace = client.json("GET", base)["workspace"]
        if workspace["sync_mode"] != "sync_v1":
            fail("migration did not atomically activate synchronized mode")
        cursor, listing = all_sync_entries(client, base)
        docs = {obj["path"]: obj for obj in listing.values()
                if obj["kind"] == "doc" and obj["deleted_at"] is None}
        if set(docs) != doc_paths:
            fail(f"migrated snapshot lists {len(docs)} live docs vs {len(doc_paths)} source docs")
        for name in doc_paths:
            content = entries[name]
            metadata = docs[name]["body"]
            if metadata["sha256"] != hashlib.sha256(content).hexdigest() or metadata["size"] != len(content):
                fail(f"migration changed bytes represented by {name}")
        for name in probes:
            if read_sync_body(client, docs[name]) != entries[name]:
                fail(f"migrated original bytes changed for {name}")
        if scale:
            for path, content in entries.items():
                if not path.startswith("assets/"):
                    continue
                asset = listing[f"asset:{Path(path).name}"]
                status, _, data = client.request("GET", asset["url"])
                if status != 200 or data != content:
                    fail(f"migrated media differs for {path}: HTTP {status}")
        else:
            deleted = [obj for obj in listing.values() if obj["kind"] == "doc" and obj["deleted_at"] is not None]
            if len(deleted) != 1 or read_sync_body(client, deleted[0]) != b"Still restorable.\r\n":
                fail("migration did not preserve the trash document bytes")
        for path, content in entries.items():
            if (files / path).read_bytes() != content:
                fail(f"migration modified its source file {path}")
        check_public(Client(port), token, original)
        wrong_cursor = {"epoch": cursor["epoch"], "after": cursor["seq"], "commit_id": "f" * 64}
        fork = client.json("POST", f"{base}/sync/pull", wrong_cursor)
        if fork.get("status") != "forked" or fork.get("commits"):
            fail(f"an invalid cursor could read through divergent history: {fork}")
        client.json("PUT", f"{base}/doc", {"path": shared_path, "content": "legacy mutation"}, want=428)

    offline_cli(work, env, "backup", str(archive), "--offline")
    offline_cli(work, env, "verify-backup", str(archive))
    offline_cli(work, env, "restore", str(archive), str(restored), "--offline")
    with serving(work, dict(env, KOZO_STORAGE=f"local://{restored}"), "migration-restored") as port:
        client.port = port
        item, recovered, _ = sync_entry(client, base, shared_path)
        check_public(Client(port), token, original)
        if item["object_id"] != docs[shared_path]["object_id"] or read_sync_body(client, item) != original:
            fail("the restored storage lost document identity or bytes")
        if recovered["epoch"] == cursor["epoch"] or recovered["seq"] <= cursor["seq"]:
            fail("restoration did not publish a new epoch with a greater sequence")
    proof = "both original assets" if scale else "trash bytes and stale-plan refusal"
    ok(f"migration preserved {len(docs)} live docs, {sum(map(len, entries.values()))} B and public links; "
       f"{proof}, source bytes, fork refusal and backup/restore verified, {migrate_ms:.1f} ms migration")
    if scale:
        scale_browser(top, work, env, ws, "Migration fixture", manifest, entries)


def prepared_scale(top, work, env):
    manifest, entries = load_corpus(top)
    root = Path(top, "prepared-corpus-storage")
    source = Path(os.environ["KOZO_SCALE_STORAGE_ROOT"])
    shutil.copytree(source, root)
    workspace = os.environ["KOZO_SCALE_WORKSPACE"]
    password = os.environ["KOZO_SCALE_PASSWORD"]
    env = dict(env, KOZO_STORAGE=f"local://{root}", KOZO_PASSWORD=password)
    with serving(work, env, "scale-template") as port:
        client = Client(port)
        client.json("POST", "/auth/password", {"password": password})
        info = client.json("GET", f"/api/v1/workspaces/{workspace}")["workspace"]
        if info["id"] != workspace or info["sync_mode"] != "sync_v1":
            fail("the prepared corpus is not the synchronized workspace specified for the test")
    scale_browser(top, work, env, workspace, info["name"], manifest, entries)


def scale_browser(top, work, env, workspace, workspace_name, manifest, corpus):
    port = free_port()
    base = f"/api/v1/workspaces/{workspace}"
    paths = ("note-00000.md", "note-09999.md")
    titles = ("Fixture note 00000", "Fixture note 09999")
    edits = ("Offline first tab", "Offline second tab")
    original_png = next(data for path, data in corpus.items() if path.endswith(".png"))
    original_video = next(data for path, data in corpus.items() if path.endswith(".mp4"))
    video_digest = hashlib.sha256(original_video).hexdigest()
    with sync_proxy(port) as proxy, browser(os.path.join(top, "scale-tabs"), os.path.join(top, "scale-chrome.log")) as phone:
        origin = f"http://127.0.0.1:{proxy.server_address[1]}"
        urls = [f"{origin}/w/{workspace}/{path}" for path in paths]
        server_env = dict(env, KOZO_PUBLIC_URL=origin)
        with serving(work, server_env, "scale-browser", port), serving(work, server_env, "scale-verifier") as replica:
            client = Client(replica)
            client.json("POST", "/auth/password", {"password": env["KOZO_PASSWORD"]})
            first = client.json("POST", f"{base}/sync/snapshot", {"limit": 1})
            expected_inventory = {
                "documents": sum(path.endswith(".md") for path in corpus),
                "assets": sum(path.startswith("assets/") for path in corpus),
                "bytes": sum(map(len, corpus.values())),
            }
            inventory = first.get("inventory") or {}
            if any(inventory.get(key) != expected for key, expected in expected_inventory.items()):
                fail(f"the migrated root has the wrong inventory: {inventory}, expected {expected_inventory}")
            ok(f"production snapshot inventory matched the corpus: {inventory}")
            start = time.monotonic()
            phone("launch", origin=urls[0])
            phone("signIn", password=env["KOZO_PASSWORD"])
            phone("open", url=urls[0], keepCurrent=True)
            try:
                # The app already starts the first snapshot when the workspace is selected.
                # An empty editor during initial hydration is no proof that the controls are ready.
                if not proxy.snapshot_done.wait(180):
                    fail("the browser did not receive the final snapshot page")
                with proxy.delivery:
                    original_ids = {path: proxy.snapshot_ids.get(path) for path in paths}
                if not all(original_ids.values()):
                    fail("the device snapshot did not include the two edited documents")
                ok(f"browser received the final snapshot page after {time.monotonic() - start:.3f} s")
                phone("waitLine", text=f"# {titles[0]}")
                phone("waitWorkspaceReady", name=workspace_name, seconds=260)
            except SystemExit:
                print(f"preparation stopped at {time.monotonic() - start:.3f} s, "
                      f"browser had received {proxy.delivered_bytes} B, "
                      f"{sum(proxy.snapshot_pages.values())} snapshot responses for "
                      f"{len(proxy.snapshot_pages)} distinct page requests and {proxy.snapshot_rows} rows",
                      flush=True)
                raise
            ready_seconds = time.monotonic() - start
            ready_bytes = proxy.delivered_bytes
            ok(f"workspace ready offline in {ready_seconds:.3f} s, browser received {ready_bytes} B")
            phone("close")

            start = time.monotonic()
            phone("launch", origin=urls[0], offline=True)
            phone("waitLine", text=f"# {titles[0]}")
            phone("waitPhoto", digest=hashlib.sha256(original_png).hexdigest())
            ok(f"offline cold launch opened the first document and its original PNG in {time.monotonic() - start:.3f} s")
            start = time.monotonic()
            phone("openTab", url=urls[0], offline=True)
            phone("waitLine", text=f"# {titles[0]}")
            phone("openSearchResult", query="第09999篇藏在树叶后面", title=titles[1],
                  path=f"/w/{workspace}/{paths[1]}", seconds=115)
            phone("waitLine", text=f"# {titles[1]}")
            phone("playVideo", digest=video_digest)
            ok(f"second offline tab searched, opened the unread document and played its original MP4 in "
               f"{time.monotonic() - start:.3f} s; sha256 {video_digest}")
            phone("useTab", index=0)
            offline_zip = os.path.join(top, "offline-scale.zip")
            phone("offlineAvailability", name=workspace_name)
            phone("download", name="Export offline backup", file=offline_zip, deadline=120000, seconds=130)
            verify_corpus(manifest, offline_zip)
            phone("open", url=urls[0])
            for index in (0, 1):
                phone("useTab", index=index)
                phone("replaceLine", oldText=f"# {titles[index]}", newText=f"# {edits[index]}")
                phone("waitText", text="Offline · Saved locally")
            phone("close")

            root = Path(env["KOZO_STORAGE"].removeprefix("local://"))
            bytes_before = sum(path.stat().st_size for path in root.rglob("*") if path.is_file())
            requests_before = proxy.api_requests
            pushes_before = proxy.push_requests.copy()
            proxy.slow_api = (0.250, 128 * 1024)
            start = time.monotonic()
            phone("launch", origin=urls[0])
            phone("waitLine", text=f"# {edits[0]}")
            phone("waitText", text="Synced")
            phone("openTab", url=urls[1])
            phone("waitLine", text=f"# {edits[1]}")
            phone("waitText", text="Synced")
            converge_seconds = time.monotonic() - start
            proxy.slow_api = None
            bytes_after = sum(path.stat().st_size for path in root.rglob("*") if path.is_file())
            _, published = all_sync_entries(client, base)
            edited_bytes = 0
            for path, title, edited in zip(paths, titles, edits):
                current = published.get(original_ids[path])
                if not current or current.get("path") != path:
                    fail(f"the offline edit changed the document identity or position: {path}")
                before = corpus[path]
                # Apart from its new title, the heading keeps its original CRLF
                # boundaries and the rest of the document keeps every byte.
                exact = before.replace(
                    ("# " + title + "\r\n\r\n").encode(),
                    ("# " + edited + "\r\n\r\n").encode(),
                    1,
                )
                if read_sync_body(client, current) != exact:
                    fail(f"tab edit lost original unedited source or media: {path}")
                edited_bytes += len(exact)
            push_counts = sorted((proxy.push_requests - pushes_before).values())
            added = bytes_after - bytes_before
            ok(f"both offline tab edits reached the published view in {converge_seconds:.3f} s; "
               "API requests simulated 250 ms RTT and 128 KiB/s per request; "
               f"{proxy.api_requests - requests_before} browser API requests, push deliveries per batch {push_counts}; "
               f"{added} B growth for {edited_bytes} B of edited Markdown ({added / edited_bytes:.2f}×)")
            scale_workspace_actions(phone, client, origin, workspace, workspace_name, corpus, manifest, offline_zip)


def scale_workspace_actions(phone, client, origin, workspace, workspace_name, corpus, manifest, exported):
    base = f"/api/v1/workspaces/{workspace}"
    original_path = "note-00001.md"
    title = "Fixture note 00001"
    created_text = "Created offline in the full corpus."
    folder = "scale-archive"
    moved_path = f"{folder}/{original_path}"
    original, _, _ = sync_entry(client, base, original_path)
    phone("open", url=f"{origin}/w/{workspace}/{original_path}")
    phone("waitLine", text=f"# {title}")
    phone("offline", enabled=True)
    phone("createFolder", name=folder)
    phone("moveCurrent", folder=folder, path=f"/w/{workspace}/{moved_path}")
    phone("waitLine", text=f"# {title}")
    phone("trashAndRestoreCurrent", title=title)
    phone("openSearchResult", query="第00001篇藏在树叶后面", title=title,
          path=f"/w/{workspace}/{moved_path}", seconds=115)
    phone("waitLine", text=f"# {title}")
    phone("createDocument", text=created_text)
    phone("waitText", text="Offline · Saved locally")
    phone("offline", enabled=False)
    phone("waitText", text="Synced", seconds=90)
    _, entries = all_sync_entries(client, base)
    moved = entries.get(original["object_id"])
    if not moved or moved["path"] != moved_path or moved["generation"] <= original["generation"]:
        fail("offline move and Trash restore did not preserve identity at the new path")
    if any(item.get("path") == original_path for item in entries.values()):
        fail("offline move and Trash restore reused the original path")
    if read_sync_body(client, moved) != corpus[original_path]:
        fail("offline move and Trash restore changed original Markdown bytes")
    created_bytes = (created_text + "\n").encode()
    created_hash = hashlib.sha256(created_bytes).hexdigest()
    matches = [item for item in entries.values() if (item.get("body") or {}).get("sha256") == created_hash]
    if len(matches) != 1 or read_sync_body(client, matches[0]) != created_bytes:
        fail("the offline document was not created exactly once with the edited bytes")
    ok("offline UI creation, folder move, search, Trash and restore published with exact bytes and identity")

    phone("offline", enabled=True)
    phone("restoreBackup", name=workspace_name, file=exported, seconds=255)
    phone("offlineAvailability", name="Restored backup")
    roundtrip = str(Path(exported).with_name("restored-scale.zip"))
    phone("download", name="Export workspace ZIP", file=roundtrip, deadline=120000, seconds=130)
    verify_corpus(manifest, roundtrip)
    ok("the real ZIP chooser restored the offline backup into a separate device workspace with all original bytes")


def concurrent_sync(top, work, env):
    env = dict(env, KOZO_STORAGE=f"local://{top}/concurrency", KOZO_PASSWORD="isolated concurrent writers")
    with serving(work, env, "concurrent-a") as a, serving(work, env, "concurrent-b") as b:
        reader = Client(a)
        reader.json("POST", "/auth/password", {"password": env["KOZO_PASSWORD"]})
        pat = reader.json("POST", "/api/v1/tokens", {"name": "concurrent-agents", "scopes": ["read", "write"]})["secret"]
        ws = sync_workspace(reader, "Concurrent fixture")
        base = f"/api/v1/workspaces/{ws}"
        _, cursor, members = sync_entry(reader, base, None)

        def request(number):
            return {"workspace_id": ws, "path": f"{number}.md", "content": f"Concurrent document {number}.\n",
                    "sync": {"idempotency_key": uuid.uuid4().hex, "cursor": cursor, "object_id": uuid.uuid4().hex,
                             "parent_id": None, "members_rev": members}}

        inputs = [request("one"), request("two")]
        together = threading.Barrier(3, timeout=20)

        def writer(port, args):
            together.wait()
            return Client(port).tool("doc_write", args, pat)

        with ThreadPoolExecutor(max_workers=3) as pool:
            calls = [pool.submit(writer, *arg) for arg in ((a, inputs[0]), (b, inputs[1]), (b, inputs[0]))]
            results = [future.result() for future in calls]
        if results[0] != results[2]:
            fail("the same MCP idempotency key returned different results on replicas")

        final, objects = all_sync_entries(reader, base, limit=1)
        expected = {obj["sync"]["object_id"]: obj for obj in inputs}
        if set(objects) != set(expected):
            fail("competing publications did not retain exactly two distinct document IDs")
        for object_id, obj in objects.items():
            if read_sync_body(reader, obj) != expected[object_id]["content"].encode():
                fail(f"competing publications lost bytes for {obj['path']}")
        if final["seq"] != cursor["seq"] + 2:
            fail(f"two distinct successful writes used {final['seq'] - cursor['seq']} revisions")

        previous = cursor
        consumed = cursor
        token = None
        commits = []
        while True:
            body = {"epoch": consumed["epoch"], "after": consumed["seq"], "commit_id": consumed["commit_id"], "limit": 1}
            if token is not None:
                body.update(through=final, page_token=token)
            page = reader.json("POST", f"{base}/sync/pull", body)
            if page["status"] != "ok" or page["through"] != final:
                fail("a pull page did not use the same upper bound")
            for commit in page["commits"]:
                if commit["cursor"] == previous:
                    continue  # a continued fragment of the same commit
                if commit["parent_commit_id"] != previous["commit_id"] or commit["cursor"]["seq"] != previous["seq"] + 1:
                    fail("pull contains a missing or unordered commit")
                previous = commit["cursor"]
                commits.append(previous)
            consumed = page["cursor"]
            token = page["next_page_token"]
            if token is None:
                break
        if len(commits) != 2 or previous != final or consumed != final:
            fail("pull did not report both competing commits")
        ok("two replicas, three concurrent deliveries, two documents and two contiguous commits")


def access_sync(top, work, env):
    env = dict(env, KOZO_STORAGE=f"local://{top}/access", KOZO_PASSWORD="isolated workspace owner")
    with serving(work, env, "access-a") as a, serving(work, env, "access-b") as b:
        owner, member = Client(b), Client(a)
        owner.json("POST", "/auth/password", {"password": env["KOZO_PASSWORD"]})
        subject = github_sign_in(member, "access-member")["user"]["id"]
        ws = sync_workspace(owner, "Audience fixture")
        base = f"/api/v1/workspaces/{ws}"
        original = "Retain this original.\r\n"

        def guard():
            view = owner.json("POST", f"{base}/sync/snapshot", {"limit": 1})
            return {"cursor": view["snapshot"], "idempotency_key": uuid.uuid4().hex,
                    "if_revision": view["workspace_revision"]}

        def new_invite():
            invite = owner.json("POST", f"{base}/invites", {"role": "member", "sync": guard()})
            joined = member.json("POST", "/api/v1/invites/accept", {"secret": invite["secret"]})["workspace"]
            if joined["id"] != ws or joined["sync_mode"] != "sync_v1":
                fail("invited member could not join the original synchronized workspace")

        new_invite()
        _, cursor, members = sync_entry(owner, base, None)
        owner.json("PUT", f"{base}/doc", {"path": "draft.md", "content": original, "sync": {
            "cursor": cursor, "idempotency_key": uuid.uuid4().hex, "members_rev": members,
            "object_id": uuid.uuid4().hex, "parent_id": None,
        }})
        item, cursor, members = sync_entry(member, base, "draft.md")
        operations = [["edit-before-removal", [], ["doc.write", [item["object_id"], item["generation"]],
                       item["content_rev"], ["inline", "Keep privately after removal.\n"], [members, item["share_rev"]]]]]
        frozen = {"replica_id": uuid.uuid4().hex, "batch_id": 1, "digest": batch_digest(operations), "cursor": cursor,
                  "consumed": 0, "operations": operations}
        owner.json("DELETE", f"{base}/members/{subject}", {"sync": guard()})
        member.json("POST", f"{base}/sync/push", frozen, want=404)
        member.json("POST", f"{base}/sync/snapshot", {}, want=404)
        content = member.request("GET", item["body"]["url"])
        if content[0] != 404:
            fail("the removed member could still open an old snapshot's body")
        new_invite()
        result = member.json("POST", f"{base}/sync/push", frozen)
        if result.get("status") != "rejected" or not result.get("receipt"):
            fail(f"a replay after removal and rejoin silently accepted an obsolete audience: {result}")
        final, _, _ = sync_entry(owner, base, "draft.md")
        if final["object_id"] != item["object_id"] or read_sync_body(owner, final) != original.encode():
            fail("a prior member's change affected the published original after revocation")
        ok("two principals and two instances: revoke fenced a frozen batch and old body, rejoin left an explicit rejection")


def redis_command(port, password, verb):
    # Only called with a Redis process this fixture started on this port.
    with socket.create_connection(("127.0.0.1", port), timeout=2) as sock, sock.makefile("rb") as f:
        secret = password.encode()
        command = verb.encode()
        sock.sendall(b"*2\r\n$4\r\nAUTH\r\n$%d\r\n%s\r\n*1\r\n$%d\r\n%s\r\n"
                     % (len(secret), secret, len(command), command))
        if f.readline() != b"+OK\r\n":
            fail("isolated Redis authentication failed")
        return f.readline().strip()


@contextmanager
def serving_redis(directory, port, password):
    binary = shutil.which("redis-server")
    if not binary:
        fail("sync-redis requires a redis-server binary on PATH")
    with open(os.path.join(directory, "redis-sync.log"), "ab") as log, subprocess.Popen(
        [binary, "--bind", "127.0.0.1", "--port", str(port), "--save", "", "--appendonly", "no",
         "--requirepass", password, "--dir", directory], stdout=log, stderr=subprocess.STDOUT,
    ) as process:
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and process.poll() is None:
                try:
                    if redis_command(port, password, "PING") == b"+PONG":
                        break
                except OSError:
                    pass
                time.sleep(0.05)
            else:
                fail("isolated Redis did not answer PING")
            yield
        finally:
            stop_fixture(process, signal.SIGTERM)


def redis_sync(top, work, env):
    port, secret = free_port(), uuid.uuid4().hex
    env = dict(env, KOZO_STORAGE=f"local://{top}/sync-redis",
               KOZO_REDIS_URL=f"redis://:{secret}@127.0.0.1:{port}/0", KOZO_PASSWORD="isolated Redis sync")
    with ExitStack() as replicas:
        with serving_redis(top, port, secret):
            a = replicas.enter_context(serving(work, env, "redis-a"))
            b = replicas.enter_context(serving(work, env, "redis-b"))
            client = Client(a)
            client.json("POST", "/auth/password", {"password": env["KOZO_PASSWORD"]})
            workspace = sync_workspace(client, "Optional cache")
            base = f"/api/v1/workspaces/{workspace}"

            def write(path, replica):
                client.port = replica
                _, cursor, members = sync_entry(client, base, None)
                object_id = uuid.uuid4().hex
                client.json("PUT", f"{base}/doc", {"path": path, "content": path + "\n", "sync": {
                    "idempotency_key": uuid.uuid4().hex, "cursor": cursor, "object_id": object_id,
                    "parent_id": None, "members_rev": members,
                }})
                return object_id

            live = write("live.md", a)
            if redis_command(port, secret, "FLUSHDB") != b"+OK":
                fail("the isolated derived index did not flush")
        offline = write("without-redis.md", b)
        with serving_redis(top, port, secret):
            restarted = write("after-redis-restarted.md", a)
            for replica in (a, b):
                client.port = replica
                _, entries = all_sync_entries(client, base)
                if set(entries) != {live, offline, restarted}:
                    fail("flushing and restarting Redis changed the published workspace")
                for entry in entries.values():
                    if read_sync_body(client, entry) != (entry["path"] + "\n").encode():
                        fail("Redis loss changed authorized document bytes")
        ok("real Redis flushed, stopped and restarted; both replicas served three original commits and their bytes")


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



def ssh_sync_walk(top, work, env):
    """The SFTP deployment keeps files and can move their exact bytes to a verified volume."""
    import base64
    import io

    with serving(work, env, "ssh") as port:
        walk(port, "ssh://")
        client = Client(port)
        github_sign_in(client, "SSH migration source")
        workspace = client.json("POST", "/api/v1/workspaces", {"name": "SSH migration source"})["workspace"]
        source = f"/api/v1/workspaces/{workspace['id']}"
        if workspace["sync_mode"] != "files":
            fail("SFTP did not create an ordinary-file workspace")
        before = client.json("GET", "/api/v1/workspaces")
        refused = client.json("POST", "/api/v1/sync/workspaces", {
            "name": "SFTP cannot publish this workspace", "creation_id": uuid.uuid4().hex,
        }, want=503)
        if "cannot publish synchronized workspaces" not in json.dumps(refused) or before != client.json("GET", "/api/v1/workspaces"):
            fail(f"SFTP sync denial did not preserve the exact workspace list: {refused}")
        ok("SSH: explicit sync creation returned 503 and left the workspace list identical")

        image = png(17, 19)
        status, _, data = client.request("PUT", f"{source}/assets", image, headers={"content-type": "image/png"})
        if status != 201:
            fail(f"SFTP could not store the migration original: HTTP {status} {data[:300]!r}")
        asset = json.loads(data)
        image_path = asset["path"]
        markdown = {
            "guide.md": b"Separate source document.\r\n",
            "notes/bytes.md": ("\ufeff# Exact source\r\n\r\n" + asset["markdown"] + "\r\n").encode(),
        }
        for path, content in markdown.items():
            client.json("PUT", f"{source}/doc", {"path": path, "content": content.decode()})
        exported = client.json("GET", f"{source}/export/workspace")
        source_zip = base64.b64decode(exported["data_base64"], validate=True)

    expected = {**markdown, image_path: image}
    root = Path(top, "ssh-eligible-volume")
    local = dict(env, KOZO_STORAGE=f"local://{root}")
    with serving(work, local, "ssh-transfer-target-files") as port:
        client = Client(port)
        github_sign_in(client, "eligible transfer target")
        ws = client.json("POST", "/api/v1/workspaces", {"name": "From SSH ordinary files"})["workspace"]["id"]
    with zipfile.ZipFile(io.BytesIO(source_zip)) as archive:
        if sorted(archive.namelist()) != sorted(expected):
            fail(f"SFTP ordinary export had the wrong paths: {archive.namelist()}")
        for path, original in expected.items():
            exported = archive.read(path)
            if exported != original:
                fail(f"SFTP ordinary export changed an original: {path}")
            file = root / "workspaces" / ws / path
            file.parent.mkdir(parents=True, exist_ok=True)
            with file.open("xb") as destination:
                destination.write(exported)

    plan = offline_cli(work, local, "plan", ws)
    offline_cli(work, local, "migrate", ws, plan["plan_digest"], "--offline")
    with serving(work, local, "ssh-transfer-target-synced") as port:
        client.port = port
        base = f"/api/v1/workspaces/{ws}"
        if client.json("GET", base)["workspace"]["sync_mode"] != "sync_v1":
            fail("the ordinary SFTP export did not migrate on the verified local volume")
        cursor, objects = all_sync_entries(client, base)
        live = {row["path"]: row for row in objects.values() if row["kind"] == "doc" and row["deleted_at"] is None}
        if set(live) != set(markdown):
            fail(f"the migrated snapshot has different document paths: {sorted(live)}")
        for path, original in markdown.items():
            if read_sync_body(client, live[path]) != original:
                fail(f"the migration changed an SFTP Markdown original: {path}")
        prepared = client.json("POST", f"{base}/export/snapshot", {"cursor": cursor})
        status, _, package = client.request("GET", prepared["url"])
        if status != 200 or prepared["cursor"] != cursor or len(package) != prepared["size"]:
            fail(f"the fixed-root export disagreed with its download: HTTP {status} {prepared}")

    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        manifest_name = ".kozo-export.jsonl"
        paths = [name for name in archive.namelist() if not name.endswith("/")]
        if sorted(paths) != sorted([*expected, manifest_name]):
            fail(f"the synchronized reverse export had the wrong paths: {paths}")
        header, *entries = map(json.loads, archive.read(manifest_name).splitlines())
        if header != {"format": "kozo-export-v1"}:
            fail(f"the reverse export had an unexpected manifest: {header}")
        files = {row["path"]: row for row in entries if not row["path"].endswith("/")}
        if set(files) != set(expected):
            fail(f"the reverse export manifest had the wrong paths: {sorted(files)}")
        for path, original in expected.items():
            if archive.read(path) != original or files[path] != {
                "path": path, "sha256": hashlib.sha256(original).hexdigest(), "size": len(original),
            }:
                fail(f"the synchronized reverse export changed the data or manifest for {path}")
        ok(f"SSH ordinary export → verified LocalFs migration → fixed-root export: "
           f"{len(markdown)} exact Markdown files and {len(image)} B PNG sha256 {hashlib.sha256(image).hexdigest()}")

def main():
    if sys.argv[1:2] == ["corpus"]:
        make_corpus(sys.argv[2])
        return
    if sys.argv[1:2] == ["verify-corpus"]:
        verify_corpus(sys.argv[2], sys.argv[3])
        return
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
        if any(storage in {"local", "ssh", "s3"} for storage in storages):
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
                ssh_sync_walk(top, work, dict(env, KOZO_SSH_HOST_KEY_FP=fp.stdout.strip()))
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
            elif storage in {"sync-replay", "sync-reauth"}:
                replay_sync(top, work, {"HOME": home, "PATH": "/usr/bin:/bin",
                                       "KOZO_STORAGE": f"local://{top}/sync-storage"}, local=True, reauth=storage == "sync-reauth")
            elif storage in {"sync-s3-head", "sync-s3-append"}:
                sync_s3(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"}, storage.removeprefix("sync-s3-"))
            elif storage == "sync-scale" and os.environ.get("KOZO_SCALE_STORAGE_ROOT"):
                prepared_scale(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"})
            elif storage in {"sync-migrate", "sync-scale"}:
                migration_sync(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"},
                               scale=storage == "sync-scale")
            elif storage == "sync-concurrent":
                concurrent_sync(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"})
            elif storage == "sync-access":
                access_sync(top, work, base_env)
            elif storage == "sync-redis":
                redis_sync(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"})
            else:
                fail(f"unknown storage {storage}")
        if os.listdir(work) != ["kozo"]:
            fail(f"the server wrote beside itself: {os.listdir(work)}")
        print("e2e: all passed", flush=True)
    finally:
        if daemon:
            stop_fixture(daemon, signal.SIGTERM)
        github.shutdown()
        if destination := os.environ.get("KOZO_E2E_LOG_DIR"):
            logs = Path(destination)
            logs.mkdir(parents=True, exist_ok=True)
            for log in Path(top).glob("*.log"):
                shutil.copy2(log, logs / log.name)
            print(f"e2e: raw fixture logs copied to {logs}", flush=True)
        shutil.rmtree(top, ignore_errors=True)


if __name__ == "__main__":
    main()
