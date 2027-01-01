"""End-to-end run of the single-file executable, copied alone into an empty directory.

    python3 -I scripts/e2e-single-file.py server/build/native/kozo [local|s3|sync-migration|sync-upgrade-s3|sync-replay ...]

For each storage (default: local and S3) it starts `kozo serve` from that directory with an
empty environment and walks what a person and an agent do: the embedded web app and
fonts, GitHub sign-in (against a stand-in GitHub on loopback), a workspace, doc.write and
doc.edit, a streamed media upload read back with Range, a public share page and its
Markdown, a write arriving on the event stream, a personal access token and MCP doc.list /
doc.get.

`s3` runs a loopback S3 here (path-style, region `auto` as Cloudflare R2) that checks
every request's SigV4 signature itself, points KOZO_STORAGE=s3://kozo-test/prefix at it
with the standard AWS_* credentials and 5 MiB parts, and uploads an image larger than a
part so that it travels as a multipart upload. Its endpoint is a name, s3.kozo.test, that
only a loopback UDP DNS server here answers (ERL_INETRC names it as the one nameserver):
the run fails unless kozo asked it over UDP, as it asks a real resolver for R2's name.
The storage walk uses only the standard library. `sync-replay` also runs
Chrome with the actual Web app and requires Node and playwright-core.
`sync-reauth` covers the same frozen batch after the browser has lost its cookies.
`sync-s3-head` and `sync-s3-append` run the same flow with a conditional S3
endpoint. `sync-concurrent`, `sync-migration` and `sync-scale` select concurrency,
migration/restore and the 10,000-note corpus, respectively.
`sync-online-backup` and `sync-online-backup-scale` exercise the native snapshot
CLI, real restic and a fresh restore on Linux. Set KOZO_E2E_ONLINE_FIXTURE to
the output directory of `baseline-storage-fixture` or `baseline-corpus`,
KOZO_E2E_RESTIC to a verified restic executable and KOZO_E2E_CROSS_DEVICE_DIR
to a writable directory on a different filesystem from TMPDIR. Scale runs
also use KOZO_SYNC_CORPUS_DIR to locate the corpus ZIP and its manifest.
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
import math
import os
import random
import re
import resource
import selectors
import shutil
import signal
import socket
import stat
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
        fields = urllib.parse.parse_qs(self.rfile.read(length).decode())
        code = fields.get("code", [""])[0]
        if self.path == "/login/oauth/access_token" and code in {"good", "guest"}:
            self.reply(200, {"access_token": f"gho_e2e_{code}", "token_type": "bearer"})
        else:
            self.reply(200, {"error": "bad_verification_code"})

    def do_GET(self):
        incoming = urllib.parse.urlsplit(self.path)
        if incoming.path == "/login/oauth/authorize":
            query = urllib.parse.parse_qs(incoming.query)
            callback = urllib.parse.urlsplit(query.get("redirect_uri", [""])[0])
            state = query.get("state", [""])[0]
            if (callback.scheme != "http" or callback.hostname != "127.0.0.1"
                    or callback.path != "/auth/github/callback" or callback.query or not state):
                return self.reply(400, {"message": "Invalid fixture authorization request"})
            redirect = callback._replace(query=urllib.parse.urlencode({"code": "good", "state": state}))
            self.send_response(303)
            self.send_header("location", redirect.geturl())
            self.end_headers()
            return
        account = {
            "Bearer gho_e2e_good": (4242, "lin", "Lin"),
            "Bearer gho_e2e_guest": (4243, "mei", "Mei"),
        }.get(self.headers.get("authorization"))
        if account is None:
            return self.reply(401, {"message": "Bad credentials"})
        user_id, login, name = account
        email = f"{login}@example.com"
        if self.path == "/api/user":
            return self.reply(200, {"id": user_id, "login": login, "name": name, "email": email})
        if self.path == "/api/user/emails":
            return self.reply(200, [{"email": email, "primary": True, "verified": True}])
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
            fail(f"MCP {name} returned an unexpected result")
        return result.get("structuredContent") or result


def put_upload(ticket, content, *, port=None, want=200):
    """Use a fresh client without cookies or a PAT. Never log a signed URL."""
    url = urllib.parse.urlsplit(ticket["url"])
    if ticket["method"] != "PUT" or url.scheme != "http" or url.hostname != "127.0.0.1" or not url.port:
        fail("MCP did not return a loopback PUT URL")
    status, _, data = Client(port or url.port).request("PUT", url.path + "?" + url.query, content)
    if status != want:
        fail(f"MCP upload: HTTP {status}, want {want}")
    return json.loads(data) if status == 200 else None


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


def github_sign_in(c, label, code="good"):
    # GitHub sign-in: the redirect carries a state, the callback trades the code.
    status, h, _ = c.request("GET", "/auth/github?return_to=/")
    location = h.get("location", "")
    state = urllib.parse.parse_qs(urllib.parse.urlparse(location).query).get("state", [""])[0]
    if status != 303 or not state:
        fail(f"{label} /auth/github: {status} {location}")
    status, h, body = c.request("GET", "/auth/github/callback?" + urllib.parse.urlencode({"code": code, "state": state}))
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
    ws = sync_workspace(c, "E2E")
    base = f"/api/v1/workspaces/{ws}"
    path = "notes/paper-and-ink.md"
    _, cursor, members = sync_entry(c, base, None)
    c.json("POST", f"{base}/folders", {"path": "notes",
           "sync": sync_guard(cursor, object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)})
    folder, cursor, members = sync_entry(c, base, "notes")
    c.json("PUT", f"{base}/doc", {"path": path, "content": "# Paper and ink\n\nFirst draft.\n",
           "sync": sync_guard(cursor, object_id=uuid.uuid4().hex, parent_id=folder["object_id"],
                              members_rev=members)})
    doc, cursor, members = sync_entry(c, base, path)
    c.json("POST", f"{base}/doc/edit", {
        "path": path, "edits": [{"old_text": "First draft.", "new_text": "纸与墨，第二稿。"}],
        "sync": sync_guard(cursor, **content_guard(doc, members)),
    })
    image = png(image_side, image_side)
    image_hash, image_path = stage_asset(c, base, image)
    status, h, part = c.request("GET", f"{base}/assets/{image_hash}", headers={"range": "bytes=1000-1999"})
    if status != 206 or part != image[1000:2000] or not h.get("content-range", "").startswith("bytes 1000-1999/"):
        fail(f"{label} asset Range: {status} {h.get('content-range')}")
    doc, cursor, members = sync_entry(c, base, path)
    content = f"# Paper and ink\n\n纸与墨，第二稿。\n\n![]({image_path})\n"
    c.json("PUT", f"{base}/doc", {"path": path, "content": content,
           "sync": sync_guard(cursor, **content_guard(doc, members))})
    doc, cursor, members = sync_entry(c, base, path)
    if read_sync_body(c, doc) != content.encode():
        fail(f"{label} committed document does not match its written bytes")
    ok(f"{label} workspace {ws}: doc.write, doc.edit, {len(image)} B PNG staged and published, Range 206 read back")
    share = c.json("POST", f"{base}/shares", {"path": path,
                   "sync": sync_guard(cursor, nonce=uuid.uuid4().hex, **content_guard(doc, members))})["share"]
    status, h, page = c.request("GET", f"/s/{share['token']}")
    if status != 200 or b'<link rel="stylesheet" href="/fonts/kozo-fonts.css">' not in page or "纸与墨".encode() not in page:
        fail(f"{label} share page: {status} {page[:400]!r}")
    if re.search(rb'<link[^>]+href="https?:', page) or re.search(rb'<script[^>]+src=', page):
        fail(f"{label} share page loads something from elsewhere")
    status, h, md = c.request("GET", f"/s/{share['token']}.md")
    if status != 200 or md != content.encode():
        fail(f"{label} share markdown: {status} {md[:200]!r}")
    ok(f"{label} public share /s/{share['token'][:6]}…: page with /fonts/kozo-fonts.css, .md is the file")
    # Events wake clients, which read the published document through the same snapshot.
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
    _, cursor, members = sync_entry(c, base, None)
    c.json("PUT", f"{base}/doc", {"path": "notes/live.md", "content": "live\n",
           "sync": sync_guard(cursor, object_id=uuid.uuid4().hex, parent_id=folder["object_id"],
                              members_rev=members)})
    read_until(lambda text: any(name == "workspace.changed" for name, _ in frames(text)))
    events.close()
    if read_sync_body(c, sync_entry(c, base, "notes/live.md")[0]) != b"live\n":
        fail(f"{label} event did not lead to the durable edit")
    ok(f"{label} events: keepalive, then workspace.changed and durable catch-up")
    secret = issue_token(c, "agent", ["read", "write"])

    folder = path.rsplit("/", 1)[0] if "/" in path else ""
    listed = c.tool("doc_list", {"workspace_id": ws, "folder": folder, "recursive": False}, secret)
    if path not in json.dumps(listed):
        fail(f"{label} MCP doc_list: {listed}")
    got = c.tool("doc_get", {"workspace_id": ws, "path": path}, secret)
    if got["doc"]["content"].encode() != content.encode():
        fail(f"{label} MCP doc_get: {got}")
    picture = png(37, 21)
    _, cursor, members = sync_entry(c, base, None)
    photo = c.tool("asset_upload", {"workspace_id": ws, "sync": sync_guard(cursor, members_rev=members)}, secret)
    put_upload(photo, b"not an image", want=400)
    media = put_upload(photo, picture)
    if put_upload(photo, picture) != media or media["markdown"] != f"![]({media['path']})":
        fail(f"{label} repeated image PUT changed the result")
    status, _, fetched = c.request("GET", f"{base}/assets/{media['hash']}", bearer=secret)
    if status != 200 or fetched != picture:
        fail(f"{label} uploaded image bytes differ")
    raw = f"笔记。\r\n{media['markdown']}\r\n".encode()
    _, cursor, members = sync_entry(c, base, None)
    ticket = c.tool("doc_write_upload", {"workspace_id": ws, "path": "upload.md",
                    "sync": sync_guard(cursor, object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)}, secret)
    receipt = put_upload(ticket, raw)
    if receipt["status"] != "committed" or put_upload(ticket, raw) != receipt:
        fail(f"{label} MCP upload did not replay the original receipt")
    if read_sync_body(c, sync_entry(c, base, "upload.md")[0]) != raw:
        fail(f"{label} MCP upload changed the Markdown bytes")
    ok(f"{label} PAT + MCP doc_list / doc_get / raw upload and retry")
    return c, base, {"upload.md": raw, path: content.encode(), "notes/live.md": b"live\n",
                     image_path: image, media["path"]: picture}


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
def loopback(handler, port=0):
    with http.server.ThreadingHTTPServer(("127.0.0.1", port), handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(5)


@contextmanager
def sync_proxy(upstream, port=0):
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
                    if is_push:
                        self.server.push_attempts += 1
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
                        self.server.delivery.notify_all()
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

    with loopback(Proxy, port) as proxy:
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
        proxy.push_attempts = 0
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


def check_only_sync_creation(client):
    path = "/api/v1/workspaces"
    before = client.json("GET", path)
    status, _, data = client.request("POST", path, {"name": "must-not-appear"})
    if status < 400 or before != client.json("GET", path):
        fail(f"the retired creation endpoint changed the workspace list: {status} {data[:250]!r}")


def issue_token(client, name, scopes):
    request = {"name": name, "scopes": scopes, "operation_id": uuid.uuid4().hex}
    issued = client.json("POST", "/api/v1/sync/tokens", request)
    if client.request("POST", "/api/v1/sync/tokens", request)[0] != 409:
        fail("repeating a completed issuance did not return a conflict")
    status = client.json("GET", f"/api/v1/tokens/status?operation_id={request['operation_id']}")
    if status["token"] != issued["token"] or "secret" in status:
        fail("token issuance did not preserve the original receipt without repeating its secret")
    return issued["secret"]


def sync_guard(cursor, **preconditions):
    return dict(preconditions, idempotency_key=uuid.uuid4().hex, cursor=cursor)


def content_guard(doc, members_rev):
    return {"object_id": doc["object_id"], "generation": doc["generation"], "content_rev": doc["content_rev"],
            "share_rev": doc["share_rev"], "members_rev": members_rev}


def stage_asset(client, base, image):
    digest, upload = hashlib.sha256(image).hexdigest(), uuid.uuid4().hex
    _, cursor, members = sync_entry(client, base, None)
    media = f"{base}/stages"
    stage = client.json("POST", media, {"upload_id": upload, "kind": "asset", "sha256": digest,
                                       "size": len(image), "members_rev": members})
    part_bytes = stage["part_bytes"]
    for offset in range(0, len(image), part_bytes):
        part = image[offset:offset + part_bytes]
        status, _, body = client.request("PUT", f"{media}/{upload}/parts/{offset}", body=part,
                                          headers={"content-type": "application/octet-stream"})
        if status != 200 or json.loads(body)["next_offset"] != offset + len(part):
            fail(f"asset stage did not persist part at byte {offset}: HTTP {status} {body[:250]!r}")
    sealed = client.json("POST", f"{media}/{upload}/seal", {})
    if not sealed["sealed"] or sealed["ext"] != "png":
        fail(f"the PNG did not seal with its original type: {sealed}")
    operations = [[upload, [], ["asset.publish", upload, digest, "png", None, [members, 0]]]]
    published = client.json("POST", f"{base}/sync/push", {
        "replica_id": uuid.uuid4().hex, "batch_id": 1, "digest": batch_digest(operations), "cursor": cursor,
        "consumed": 0, "operations": operations,
    })
    if published.get("status") != "committed":
        fail(f"the sealed asset did not publish: {published}")
    return digest, f"assets/{digest[:2]}/{digest}.png"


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


def legacy_fixture(destination, work, env, record_browser_drafts=True):
    """Capture a real released server's storage and browser profile for the upgrade."""
    destination = Path(destination).resolve()
    destination.mkdir()
    origin_port = free_port()
    origin = f"http://127.0.0.1:{origin_port}"
    password = "only for the isolated upgrade test"
    config = dict(env, KOZO_STORAGE=f"local://{destination / 'storage'}",
                  KOZO_PASSWORD=password, KOZO_PUBLIC_URL=origin)
    old_text = "Original upgrade fixture."
    draft_text = "未上行旧稿 stays with its author."
    path = "shared.md"
    deleted_content = "Still restorable.\r\n"
    image = png(128, 96)
    with serving(work, config, "upgrade-old", origin_port) as port:
        owner = Client(port)
        owner_id = owner.json("POST", "/auth/password", {"password": password})["user"]["id"]
        personal, = owner.json("GET", "/api/v1/workspaces")["workspaces"]
        if personal["sync_mode"] != "files":
            fail(f"wrong fixture baseline: the first sign-in creates {personal['sync_mode']}")
        personal_base = f"/api/v1/workspaces/{personal['id']}"
        personal_content = "Private original.\r\n"
        owner.json("PUT", f"{personal_base}/doc", {"path": "private.md", "content": personal_content})
        workspace = owner.json("POST", "/api/v1/workspaces", {"name": "Upgrade fixture"})["workspace"]
        if workspace["sync_mode"] != "files":
            fail("wrong fixture baseline: the new workspace is not in the old file format")
        ws = workspace["id"]
        base = f"/api/v1/workspaces/{ws}"
        member = Client(port)
        member_id = github_sign_in(member, "fixture member")["user"]["id"]
        invite = owner.json("POST", f"{base}/invites", {"role": "member"})["secret"]
        joined = member.json("POST", "/api/v1/invites/accept", {"secret": invite})["workspace"]
        if joined["id"] != ws or joined["role"] != "member":
            fail(f"the fixture member did not join the workspace: {joined}")
        member.json("GET", personal_base, want=404)
        pending = owner.json("POST", f"{base}/invites", {"role": "admin"})
        owner.json("POST", f"{base}/folders", {"path": "empty"})
        status, _, raw_asset = owner.request("PUT", f"{base}/assets", body=image,
                                             headers={"content-type": "image/png"})
        if status != 201:
            fail(f"fixture asset: HTTP {status} {raw_asset[:250]!r}")
        asset = json.loads(raw_asset)
        original = old_text + "\r\n\r\n<!-- Preserve this CRLF block. -->\r\n\r\n" + asset["markdown"] + "\r\n"
        owner.json("PUT", f"{base}/doc", {"path": path, "content": original})
        owner.json("PUT", f"{base}/doc", {"path": "deleted.md", "content": deleted_content})
        owner.json("DELETE", f"{base}/doc?path=deleted.md")
        share = owner.json("POST", f"{base}/shares", {"path": path})["share"]["token"]
        check_public(Client(port), share, original.encode())
        status, _, fetched = member.request("GET", f"{base}/assets/{asset['hash']}")
        if status != 200 or fetched != image:
            fail(f"fixture member cannot read the original attachment: HTTP {status}")

        synced = sync_workspace(owner, "Already synchronized")
        synced_base = f"/api/v1/workspaces/{synced}"
        _, cursor, members_rev = sync_entry(owner, synced_base, None)
        synced_content = "Already synchronized.\r\n"
        owner.json("PUT", f"{synced_base}/doc", {
            "path": "already.md", "content": synced_content,
            "sync": {"idempotency_key": uuid.uuid4().hex, "cursor": cursor,
                     "object_id": uuid.uuid4().hex, "parent_id": None, "members_rev": members_rev},
        })
        synced_entry, synced_cursor, _ = sync_entry(owner, synced_base, "already.md")
        if read_sync_body(owner, synced_entry) != synced_content.encode():
            fail("fixture existing synchronized document bytes differ")

        doc_url = f"{origin}/w/{ws}/{path}"
        def record_draft(profile, edit, github=False):
            with browser(str(destination / profile), str(destination / (profile + ".log"))) as phone:
                phone("launch", origin=origin)
                if github:
                    if phone("signInGitHub")["user"] != member_id:
                        fail("the old browser did not sign in as the invited GitHub member")
                else:
                    phone("signIn", password=password)
                phone("open", url=doc_url)
                phone("waitLine", text=old_text)
                phone("offline", enabled=True)
                phone("replaceLine", oldText=old_text, newText=edit)
                draft = phone("legacyDraft", workspace=ws, path=path, text=edit)["draft"]
                phone("close")
            if draft["base_body"] != original or draft["local_body"] != original.replace(old_text, edit):
                fail(f"the old browser {profile} did not durably keep the exact draft and base bytes")
            return draft["local_body"]

        draft = member_draft = ""
        if record_browser_drafts:
            draft = record_draft("profile", draft_text)
            member_draft = record_draft("member-profile", "撤权前旧设备的私稿。", github=True)
        check_public(Client(port), share, original.encode())

    (destination / "original.png").write_bytes(image)
    fixture = {
        "origin": origin, "port": origin_port, "password": password,
        "owner": owner_id, "member": member_id, "personal": personal["id"], "workspace": ws,
        "path": path, "original": original, "personal_content": personal_content,
        "deleted_content": deleted_content, "asset": asset["hash"], "share": share, "invite": pending["invite"]["id"],
        "invite_secret": pending["secret"],
        "synced": synced, "synced_entry": synced_entry["object_id"], "synced_cursor": synced_cursor,
        "synced_content": synced_content, "draft": draft, "member_draft": member_draft,
    }
    (destination / "fixture.json").write_text(json.dumps(fixture, ensure_ascii=False, indent=2) + "\n")
    summary = (f"released fixture: memberships, personal and shared libraries, public Markdown, "
               f"{len(image)} B original, trash, pending invitation, previous sync head")
    if record_browser_drafts:
        summary += f", {len(draft.encode())} B unpublished Web draft and {len(member_draft.encode())} B member draft"
    ok(summary)
    return fixture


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
                check_only_sync_creation(agent)
            ws = sync_workspace(agent, "Travel plans")
            base = f"/api/v1/workspaces/{ws}"
            pat = issue_token(agent, "fixture-agent", ["read", "write", "share"])

            def mcp(tool, args, cursor, **preconditions):
                sync = dict(preconditions, idempotency_key=uuid.uuid4().hex, cursor=cursor)
                return agent.tool(tool, dict(args, workspace_id=ws, sync=sync), pat)

            def write(path, content, cursor, **preconditions):
                ticket = mcp("doc_write_upload", {"path": path}, cursor, **preconditions)
                return put_upload(ticket, content)

            _, cursor, members = sync_entry(agent, base, None)
            mcp("folder_create", {"path": "archive"}, cursor,
                object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)
            archive, cursor, members = sync_entry(agent, base, "archive")
            write(original_path, original, cursor,
                object_id=uuid.uuid4().hex, parent_id=None, members_rev=members)
            before, cursor, members = sync_entry(agent, base, original_path)
            share = mcp("share_create", {"path": original_path}, cursor,
                        object_id=before["object_id"], generation=before["generation"],
                        content_rev=before["content_rev"], members_rev=members, share_rev=before["share_rev"],
                        nonce=uuid.uuid4().hex)["share"]["token"]
            if local and not reauth:
                _, cursor, members = sync_entry(agent, base, None)
                write(second_conflict_path, (second_base + "\r\n").encode(), cursor,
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
            write(original_path, original, cursor,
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
                    write(path, content, cursor,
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
        verified = dict(options, KOZO_STORAGE=f"s3://kozo-test/verified-{mode}", KOZO_PASSWORD="isolated setup")
        with serving(work, verified, f"s3-auto-verified-{mode}") as port:
            c = Client(port)
            c.json("POST", "/auth/password", {"password": verified["KOZO_PASSWORD"]})
            check_only_sync_creation(c)
            auto_ws = sync_workspace(c, "Automatically verified")
            sync_entry(c, f"/api/v1/workspaces/{auto_ws}", None)
        replay_sync(top, work, dict(options, KOZO_S3_PUBLICATION=mode))
        if Bucket.stats["bad"] or Bucket.conditions["create"] == 0 or Bucket.conditions["mismatch"] == 0:
            fail(f"s3 {mode}: conditions were not verified: {Bucket.conditions}, {Bucket.stats}")
        if mode == "head" and Bucket.conditions["update"] == 0:
            fail("s3 head: no successful conditional update")
        ok(f"s3 {mode}: {Bucket.conditions}")

        Bucket.conditional = False
        broken = dict(options, KOZO_STORAGE=f"s3://kozo-test/broken-{mode}",
                      KOZO_S3_PUBLICATION=mode, KOZO_PASSWORD="isolated setup")
        result = subprocess.run(["./kozo", "serve"], cwd=work, env=dict(broken, KOZO_PORT=str(free_port())),
                                capture_output=True, text=True, timeout=25)
        if result.returncode == 0 or "condition" not in (result.stdout + result.stderr).lower():
            fail(f"s3 {mode}: ignored conditions did not fail startup: {result.stdout} {result.stderr}")
        if any(key.startswith(f"broken-{mode}/.kozo/workspaces/") for key in Bucket.objects):
            fail(f"s3 {mode}: an endpoint ignoring conditions wrote a workspace")
        ok(f"s3 {mode}: startup auto-probe rejected an endpoint ignoring conditions")


def offline_cli(work, env, *args):
    completed = subprocess.run(["./kozo", "sync", *args], cwd=work, env=env,
                               capture_output=True, text=True, timeout=120)
    if completed.returncode != 0:
        fail(f"kozo sync {args[0]}: {completed.returncode}, {completed.stdout[-1000:]} {completed.stderr[-1000:]}")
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


def legacy_corpus(destination, work, env):
    destination = Path(destination).resolve()
    destination.mkdir()
    root = destination / "storage"
    config = {"HOME": env["HOME"], "PATH": env["PATH"], "KOZO_STORAGE": f"local://{root}"}
    manifest, entries = load_corpus(destination)
    first, last = "note-00000.md", "note-09999.md"
    name = "Migration fixture"
    with serving(work, config, "scale-legacy-create") as port:
        owner = Client(port)
        password = (root / ".kozo" / "password").read_text().strip()
        owner.json("POST", "/auth/password", {"password": password})
        library = owner.json("POST", "/api/v1/workspaces", {"name": name})["workspace"]
        if library["sync_mode"] != "files":
            fail("scale corpus must start in the released file format")
    workspace = library["id"]
    storage = root / "workspaces" / workspace
    for path, content in entries.items():
        file = storage / path
        file.parent.mkdir(parents=True, exist_ok=True)
        with file.open("xb") as out:
            out.write(content)
    with serving(work, config, "scale-legacy-read") as port:
        owner.port = port
        base = f"/api/v1/workspaces/{workspace}"
        for path in (first, last):
            read = owner.json("GET", f"{base}/doc?path={path}")["doc"]
            if read["content"].encode() != entries[path]:
                fail(f"released corpus could not read original {path}")
        token = owner.json("POST", f"{base}/shares", {"path": first})["share"]["token"]
        check_public(Client(port), token, entries[first])
        images = {path: hashlib.sha256(content).hexdigest() for path, content in entries.items()
                  if path.startswith("assets/")}
        for path, digest in images.items():
            status, _, body = owner.request("GET", f"{base}/assets/{digest}")
            if status != 200 or body != entries[path]:
                fail(f"released corpus could not stream its original {path}: HTTP {status}")
    fixture = {"workspace": workspace, "name": name, "first": first, "last": last,
               "assets": images, "share": token}
    (destination / "fixture.json").write_text(json.dumps(fixture, indent=2) + "\n")
    ok(f"released corpus: {len(entries) - len(images)} notes and {len(images)} original assets")
    return fixture, manifest, entries


def baseline_work(top):
    executable = os.environ.get("KOZO_E2E_BASELINE")
    if not executable:
        fail("upgrade scenarios require KOZO_E2E_BASELINE pointing at released Kozo v2026.12.20")
    work = Path(top, "released")
    work.mkdir(exist_ok=True)
    binary = work / "kozo"
    if not binary.exists():
        shutil.copy2(executable, binary)
        version = subprocess.check_output([str(binary), "version"], text=True, timeout=10)
        if version != "kozo v2026.12.20\n":
            fail(f"upgrade baseline must be the v2026.12.20 release: {version!r}")
    return work


def s3_storage_upgrade(top, work, env, checkpoint):
    label = "s3"
    old = baseline_work(top)
    config = dict(env, KOZO_PASSWORD="isolated remote upgrade")
    image = png(128, 96)
    with serving(old, config, f"{label}-released") as port:
        owner = Client(port)
        owner.json("POST", "/auth/password", {"password": config["KOZO_PASSWORD"]})
        ws = owner.json("POST", "/api/v1/workspaces", {"name": "Remote upgrade fixture"})["workspace"]
        if ws["sync_mode"] != "files":
            fail(f"{label} did not create a released legacy workspace")
        base = f"/api/v1/workspaces/{ws['id']}"
        status, _, data = owner.request("PUT", f"{base}/assets", image, headers={"content-type": "image/png"})
        if status != 201:
            fail(f"{label} released image upload failed: HTTP {status} {data[:250]!r}")
        asset = json.loads(data)
        original = ("\ufeff# Remote fixture\r\n\r\n" + asset["markdown"] + "\r\n").encode()
        owner.json("PUT", f"{base}/doc", {"path": "notes/source.md", "content": original.decode()})
        share = owner.json("POST", f"{base}/shares", {"path": "notes/source.md"})["share"]["token"]
        check_public(Client(port), share, original)
    checkpoint.workspace = ws["id"]
    config["KOZO_S3_PUBLICATION"] = "append"
    try:
        with serving(work, config, f"{label}-crashed-after-checkpoint", crash=True) as port:
            owner.port = port
            owner.json("POST", f"{base}/sync/snapshot", {}, want=503)
            if not checkpoint.persisted.wait(35):
                fail("no actual migration batch was durably staged before the S3 crash")
    finally:
        checkpoint.released.set()
    ok("S3 migration persisted its first append checkpoint and lost the response before the replica was killed")
    with serving(work, config, f"{label}-upgrade-a") as a, serving(work, config, f"{label}-upgrade-b") as b:
        owner.port = a
        second = Client(b)
        second.cookies = owner.cookies.copy()
        with ThreadPoolExecutor(max_workers=2) as parallel:
            workspaces = [parallel.submit(await_upgrade, c, "POST", f"{base}/sync/snapshot", {})
                          for c in (owner, second)]
            heads = [json.loads(result.result())["snapshot"] for result in workspaces]
        first, cursor, _ = sync_entry(owner, base, "notes/source.md")
        if heads != [cursor, cursor] or sync_entry(second, base, "notes/source.md")[:2] != (first, cursor):
            fail(f"{label} two replicas diverged during the same legacy conversion")
        if read_sync_body(second, first) != original:
            fail(f"{label} the original Markdown bytes changed")
        public = Client(b)
        check_public(public, share, original)
        status, _, stored = public.request("GET", f"/s/{share}/assets/{asset['hash']}")
        if status != 200 or stored != image:
            fail(f"{label} the original public attachment changed: HTTP {status}")
    with serving(work, config, f"{label}-upgrade-restarted") as port:
        owner.port = port
        reopened, latest, _ = sync_entry(owner, base, "notes/source.md")
        if latest != cursor or reopened["object_id"] != first["object_id"]:
            fail(f"{label} restarting the upgraded store republished its original identity or root")
    ok(f"{label} upgraded the same backend in place on two replicas, retaining exact Markdown, media, share and root")


def await_upgrade(client, method, path, body=None, deadline=45):
    end = time.monotonic() + deadline
    while True:
        status, headers, data = client.request(method, path, body)
        if status == 200:
            return data
        if status != 503 or headers.get("retry-after") != "1" or time.monotonic() >= end:
            fail(f"{method} {path} did not complete an automatic upgrade: {status} {data[:400]!r}")
        if "application/json" in headers.get("content-type", "") and json.loads(data).get("code") != "workspace_upgrading":
            fail(f"{method} {path}: a 503 was not the workspace upgrade response: {data[:400]!r}")
        time.sleep(1)


def rejected_storage(top, work):
    sandbox = Path(top, "unsupported-storage")
    home, source, archive = (sandbox / name for name in ("home", "source", "backup"))
    home.mkdir(parents=True)
    source.mkdir()
    marker = source / "original.md"
    marker.write_bytes(b"Existing source bytes.\r\n")
    expected = {"home", "source", "source/original.md"}
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "KOZO_PORT": str(free_port())}
    for uri in ("ssh://fixture@127.0.0.1:9/notes", "unknown://127.0.0.1/notes"):
        cases = [
            (["serve"], uri),
            (["sync", "backup", str(archive), "--offline"], uri),
            (["sync", "backup", uri, "--offline"], f"local://{source}"),
        ]
        for args, storage in cases:
            result = subprocess.run(["./kozo", *args], cwd=work, env=dict(env, KOZO_STORAGE=storage),
                                    capture_output=True, text=True, timeout=10)
            message = result.stdout + result.stderr
            if result.returncode == 0 or "KOZO_STORAGE must be local:///path or s3://" not in message:
                fail(f"{args[0]} did not explicitly reject {uri}: {result.returncode}, {message!r}")
            if ({str(path.relative_to(sandbox)) for path in sandbox.rglob("*")} != expected
                    or marker.read_bytes() != b"Existing source bytes.\r\n"):
                fail(f"{args[0]} left a storage or backup side effect after rejecting {uri}")
            label = "serve" if args[0] == "serve" else f"sync backup ({'source' if storage == uri else 'destination'})"
            ok(f"{label} rejected {uri.partition('://')[0]}: exit {result.returncode}, no empty library or backup")


@contextmanager
def restored_backup(work, env, archive, restored, label):
    offline_cli(work, env, "restore", str(archive), str(restored), "--offline")
    with serving(work, dict(env, KOZO_STORAGE=f"local://{restored}"), label) as port:
        yield port


def backup_roundtrip(top, work, env, client, base, path, original, token, identity, cursor):
    archive, restored = (Path(top, name) for name in ("upgrade-backup", "upgrade-restored"))
    offline_cli(work, env, "backup", str(archive), "--offline")
    offline_cli(work, env, "verify-backup", str(archive))
    with restored_backup(work, env, archive, restored, "upgrade-restored") as port:
        client.port = port
        item, recovered, _ = sync_entry(client, base, path)
        check_public(Client(port), token, original)
        if item["object_id"] != identity or read_sync_body(client, item) != original:
            fail("the restored storage lost document identity or bytes")
        if recovered["epoch"] == cursor["epoch"] or recovered["seq"] <= cursor["seq"]:
            fail("restoration did not publish a new epoch with a greater sequence")


def pinned_head(data, workspace):
    record = json.loads((data / ".kozo" / "workspaces" / f"{workspace}.json").read_text())
    namespace = record.get("entity", record)["namespace"]
    head = data / "workspaces" / workspace / ".kozo" / "sync" / namespace / "head"
    return json.loads(head.read_text())["cursor"]


def online_writer(client, workspace, identity, images, start, stop, ready, archive):
    base = f"/api/v1/workspaces/{workspace}"
    path = "online.md"
    replica = uuid.uuid4().hex
    records = []
    start.wait()
    if stop.is_set():
        return records
    while not stop.is_set():
        item, cursor, members = sync_entry(client, base, path)
        asset, media_path = images[len(records) % len(images)]
        body = f"Publication {cursor['seq'] + 1}.\r\n\r\n![]({media_path})\r\n"
        operations = [[uuid.uuid4().hex, [], ["doc.write", [identity, item["generation"]],
                       item["content_rev"], ["inline", body], [members, item["share_rev"]]]]]
        request = {"replica_id": replica, "batch_id": len(records) + 1, "digest": batch_digest(operations),
                   "cursor": cursor, "consumed": 0, "operations": operations}
        before = time.monotonic_ns()
        result = client.json("POST", f"{base}/sync/push", request)
        after = time.monotonic_ns()
        if result["status"] != "committed" or result["receipt"]["cursor"]["seq"] != cursor["seq"] + 1:
            fail(f"online writer did not publish one successor in {workspace}: {result}")
        records.append({"before": before, "after": after, "public": archive.exists(),
                        "body": body, "asset": asset, "request": request, "receipt": result["receipt"]})
        if len(records) == 50:
            ready.set()
    return records


def online_archived_blocks(root, archive):
    seen = set()
    unique = linked = allocated = 0
    for path in [archive, *archive.rglob("*")]:
        info = path.lstat()
        identity = (info.st_dev, info.st_ino)
        if identity in seen:
            continue
        seen.add(identity)
        if path.is_relative_to(archive / "data"):
            original = root / path.relative_to(archive / "data")
            if path.is_file() and original.exists() and os.path.samestat(info, original.stat()):
                linked += 1
                continue
        unique += path.is_file()
        allocated += info.st_blocks * 512
    return {"linked_files": linked, "new_files": unique, "retained_extra_bytes": allocated}


def online_capture(top, work, env, root, archive, writers, can_link):
    def p99(records):
        values = sorted((one["after"] - one["before"]) / 1_000_000 for one in records)
        return values[math.ceil(len(values) * .99) - 1]

    def free_bytes():
        disk = os.statvfs(archive.parent)
        return disk.f_bavail * disk.f_frsize

    def sample_disk():
        while not finished.wait(.025):
            samples.append(free_bytes())
            for stage in archive.parent.glob(".kozo-snapshot-*"):
                try:
                    mode = stat.S_IMODE(stage.stat().st_mode)
                except FileNotFoundError:
                    continue
                if not archive.exists():
                    staging_modes.add(mode)
            if archive.exists() and not (archive / "backup.json").is_file():
                fail("online snapshot exposed the final directory before the completion manifest")

    start, stop, finished = (threading.Event() for _ in range(3))
    ready = [threading.Event() for _ in writers]
    source_stats = {(ws, digest): path.stat() for ws, _, _, media in writers
                    for digest, (_, _, path) in media.items()}
    samples = []
    staging_modes = set()
    with ThreadPoolExecutor(max_workers=len(writers) + 1) as pool:
        runs = [pool.submit(online_writer, client, ws, identity,
                            [(key, media[key][0]) for key in media], start, stop, event, archive)
                for (ws, client, identity, media), event in zip(writers, ready, strict=True)]
        for run, event in zip(runs, ready, strict=True):
            run.add_done_callback(lambda _, ready=event: ready.set())
        start.set()
        try:
            for run, event in zip(runs, ready, strict=True):
                if not event.wait(60):
                    fail("online writer did not complete 50 baseline publications within a minute")
                if run.done():
                    run.result()
            if archive.exists():
                fail("online snapshot destination was already present before capture")
            samples.append(free_bytes())
            initial_io = resource.getrusage(resource.RUSAGE_CHILDREN)
            capture_begin = time.monotonic_ns()
            disk_run = pool.submit(sample_disk)
            capture = offline_cli(work, env, "snapshot", str(archive))
            capture_end = time.monotonic_ns()
            ending_io = resource.getrusage(resource.RUSAGE_CHILDREN)
            samples.append(free_bytes())
        finally:
            stop.set()
            finished.set()
        disk_run.result()
        trace = [run.result() for run in runs]

    if capture["status"] != "created" or stat.S_IMODE(archive.stat().st_mode) != 0o700:
        fail("completed online snapshot did not publish a private 0700 archive")
    if staging_modes != {0o700} or list(archive.parent.glob(".kozo-snapshot-*")):
        fail(f"expected one private staging directory before atomic publication, observed modes {staging_modes}")
    ok(f"{archive.name}: stage was 0700 with final path absent, final directory appeared complete at 0700")
    (Path(top) / f"{archive.name}-capture.log").write_text(json.dumps(capture, indent=2) + "\n")
    archive_index = {item["id"]: item for item in capture["workspaces"]}
    points = {}
    for (ws, _, _, media), writes in zip(writers, trace, strict=True):
        pinned = pinned_head(archive / "data", ws)
        if archive_index[ws]["cursor"] != pinned:
            fail(f"snapshot report and frozen head differ in {ws}")
        by_commit = {record["receipt"]["cursor"]["commit_id"]: record for record in writes}
        points[ws] = by_commit[pinned["commit_id"]]
        later = [record for record in writes if record["after"] < capture_end and not record["public"]
                 and record["receipt"]["cursor"]["seq"] > pinned["seq"]]
        if not later:
            fail(f"workspace {ws} had no acknowledged successor after its pinned commit and before archive publication")
        ok(f"{archive.name}: {ws} pinned seq {pinned['seq']}, {len(later)} acknowledged successors before publish")
        for digest, (_, body, source) in media.items():
            dest = archive / "data" / source.relative_to(root)
            earlier, current, copied = source_stats[ws, digest], source.stat(), dest.stat()
            if (not os.path.samestat(earlier, current) or earlier.st_mode != current.st_mode
                    or os.path.samestat(earlier, copied) != can_link
                    or copied.st_dev == earlier.st_dev and not can_link
                    or can_link and copied.st_mode != earlier.st_mode
                    or dest.read_bytes() != body):
                fail(f"{archive.name}: immutable media bytes, inode or mode differ from expected")
            ok(f"{archive.name}: asset {digest} source {current.st_dev}/{current.st_ino} "
               f"{stat.S_IMODE(current.st_mode):04o}, archive {copied.st_dev}/{copied.st_ino} "
               f"{stat.S_IMODE(copied.st_mode):04o}")
    baseline = [record for writes in trace for record in writes if record["after"] <= capture_begin]
    concurrent = [record for writes in trace for record in writes
                  if capture_begin <= record["before"] and record["after"] <= capture_end]
    if not concurrent:
        fail(f"{archive.name}: no complete publication requests within snapshot measurement window")
    samples_by_phase = {"baseline_ms": [(r["after"] - r["before"]) / 1e6 for r in baseline],
                        "during_ms": [(r["after"] - r["before"]) / 1e6 for r in concurrent]}
    (Path(top) / f"{archive.name}-latency.log").write_text(json.dumps(samples_by_phase) + "\n")
    print(json.dumps({
        "archive": archive.name, "snapshot_ms": (capture_end - capture_begin) / 1e6,
        "baseline_samples": len(baseline), "baseline_p99_ms": p99(baseline),
        "during_samples": len(concurrent), "during_p99_ms": p99(concurrent),
        "p99_change_percent": 100 * (p99(concurrent) / p99(baseline) - 1),
        "snapshot_fs_input_bytes": (ending_io.ru_inblock - initial_io.ru_inblock) * 512,
        "snapshot_fs_output_bytes": (ending_io.ru_oublock - initial_io.ru_oublock) * 512,
        "sampled_filesystem_peak_extra_bytes": samples[0] - min(samples),
        "filesystem_samples": len(samples),
        **online_archived_blocks(root, archive),
    }), flush=True)
    return capture, points


def online_restic(top, env, archive, repo, restic, password):
    with password.open("x") as file:
        file.write(uuid.uuid4().hex)
    password.chmod(0o600)
    restic = [restic, "--repo", str(repo), "--password-file", str(password), "--no-cache"]

    def run(label, *args, cwd=top):
        started = time.monotonic()
        result = subprocess.run([*restic, *args], cwd=cwd, env=env, capture_output=True,
                                text=True, timeout=120)
        elapsed = time.monotonic() - started
        (Path(top) / f"{archive.name}-restic-{label}.log").write_text(result.stdout + result.stderr)
        if result.returncode != 0:
            fail(f"restic {label}: exit {result.returncode}: {result.stdout[-1000:]} {result.stderr[-1000:]}")
        print(f"{archive.name} restic {label} took {elapsed:.3f} s", flush=True)
        return result.stdout

    run("init", "init")
    output = run("backup", "backup", "--json", "--tag", "kozo", archive.name, cwd=archive.parent)
    summaries = [line for line in map(json.loads, output.splitlines()) if line["message_type"] == "summary"]
    if len(summaries) != 1 or not re.fullmatch(r"[0-9a-f]{64}", summaries[0].get("snapshot_id", "")):
        fail("restic backup did not return one full snapshot ID")
    summary = summaries[0]
    print(f"{archive.name} restic {json.dumps(summary)}", flush=True)
    run("check", "check", "--read-data")
    return run, summary["snapshot_id"]


def verify_online_writer(client, data, ws, identity, media, share, point):
    base = f"/api/v1/workspaces/{ws}"
    item, cursor, _ = sync_entry(client, base, "online.md")
    pinned = point["receipt"]["cursor"]
    body = point["body"].encode()
    asset = point["asset"]
    if (item["object_id"] != identity or read_sync_body(client, item) != body
            or cursor["epoch"] == pinned["epoch"] or cursor["seq"] != pinned["seq"] + 1):
        fail(f"restored {ws} lost its pinned publication or did not rotate its epoch")
    check_public(Client(client.port), share, body)
    status, _, attachment = Client(client.port).request("GET", f"/s/{share}/assets/{asset}")
    if status != 200 or attachment != media[asset][1]:
        fail(f"restored Markdown and attachment did not match its pinned publication in {ws}: HTTP {status}")
    request = point["request"]
    query = {key: request[key] for key in ("replica_id", "batch_id", "digest", "cursor")}
    receipt = client.json("POST", f"{base}/sync/status", query)
    replay = client.json("POST", f"{base}/sync/push", request)
    if receipt["receipt"] != point["receipt"] or replay != receipt:
        fail(f"original publication receipt did not survive restore in {ws}")
    history = client.json("POST", f"{base}/sync/pull",
                          {"epoch": pinned["epoch"], "after": pinned["seq"], "commit_id": pinned["commit_id"]})
    edges = [(commit["parent_commit_id"], commit["cursor"]) for commit in history.get("commits", [])]
    if (history.get("status") != "ok" or history["through"] != cursor or history["cursor"] != cursor
            or history["next_page_token"] is not None or edges != [(pinned["commit_id"], cursor)]):
        fail(f"restored workspace {ws} does not continue from the pinned commit into its new epoch")
    if pinned_head(data, ws) != cursor:
        fail(f"receipt replay altered the restored head in {ws}")


def online_backup(top, work, env, scale, can_link):
    top = Path(top)
    prefix = "scale" if scale else "small"
    archive_name = "archive-hardlink" if can_link else "archive-copy"
    label = f"{prefix}-{archive_name}"
    scenario = top / label
    home = scenario / "home"
    home.mkdir(mode=0o700, parents=True)
    restic = Path(os.environ["KOZO_E2E_RESTIC"]).resolve(strict=True)
    fixture_path = Path(os.environ["KOZO_E2E_ONLINE_FIXTURE"]).resolve(strict=True)
    cross_device = Path(os.environ["KOZO_E2E_CROSS_DEVICE_DIR"]).resolve(strict=True)
    clean = {"HOME": str(home), "PATH": env["PATH"]}
    fixture = json.loads((fixture_path / "fixture.json").read_text())
    root = scenario / "live-source"
    shutil.copytree(fixture_path / "storage", root)
    password_file = root / ".kozo" / "password"
    password = password_file.read_text().strip() if scale else fixture["password"]
    if not password_file.exists():
        password_file.write_text(password + "\n")
        password_file.chmod(0o600)
    old_ws = fixture["workspace"]
    old_base = f"/api/v1/workspaces/{old_ws}"
    old_source = root / "workspaces" / old_ws
    old_path = fixture["first"] if scale else fixture["path"]
    if scale:
        _, corpus = load_corpus(top)
    else:
        corpus = {old_path: fixture["original"].encode(), fixture["asset"]: (fixture_path / "original.png").read_bytes()}
    original = corpus[old_path]
    live_env = dict({} if scale else env, **clean, KOZO_STORAGE=f"local://{root}",
                    KOZO_PASSWORD=password)
    same = scenario / "same-device"
    same.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="kozo-online-", dir=cross_device) as cross_name:
        cross = Path(cross_name)
        if root.stat().st_dev != same.stat().st_dev or cross.stat().st_dev == root.stat().st_dev:
            fail("online backup requires one same-device and one separate-device archive parent")
        archive = (same if can_link else cross) / archive_name
        repository = (cross if can_link else same) / "restic-repo"
        with serving(work, live_env, f"{label}-online-a") as a, serving(work, live_env, f"{label}-online-b") as b:
            owner, writer_b = Client(a), Client(b)
            owner_id = owner.json("POST", "/auth/password", {"password": password})["user"]["id"]
            writer_b.cookies = owner.cookies.copy()
            if not scale:
                member = Client(b)
                member_id = github_sign_in(member, "online backup legacy member")["user"]["id"]
                if member_id != fixture["member"]:
                    fail("legacy fixture member did not sign in with its original identity")
            old_record = root / ".kozo" / "workspaces" / f"{old_ws}.json"
            old_registry = old_record.read_bytes()
            await_upgrade(owner, "POST", f"{old_base}/sync/snapshot", {}, **({"deadline": 210} if scale else {}))
            if old_record.read_bytes() == old_registry:
                fail("the old fixture did not convert before its online snapshot")
            old_cursor, old_inventory = all_sync_entries(owner, old_base)
            original_ids = {entry["path"]: entry["object_id"] for entry in old_inventory.values()
                            if entry["kind"] == "doc"}
            check_public(Client(a), fixture["share"], original)
            writers, shares = [], {}
            images = [png(1100, 1100), png(1101, 1100)]
            for number, client in enumerate((owner, writer_b), start=1):
                ws = sync_workspace(client, f"Online backup writer {number}")
                base = f"/api/v1/workspaces/{ws}"
                media = {}
                for image in images:
                    asset, path = stage_asset(client, base, image)
                    source = root / "workspaces" / ws / ".kozo" / "sync-media" / path
                    source.chmod(0o640)
                    media[asset] = (path, image, source)
                _, cursor, members = sync_entry(client, base, None)
                identity = uuid.uuid4().hex
                client.json("PUT", f"{base}/doc", {"path": "online.md", "content": "Initial publication.\r\n",
                            "sync": sync_guard(cursor, object_id=identity, parent_id=None, members_rev=members)})
                item, cursor, members = sync_entry(client, base, "online.md")
                shares[ws] = client.json("POST", f"{base}/shares", {"path": "online.md",
                                        "sync": sync_guard(cursor, nonce=uuid.uuid4().hex,
                                                           **content_guard(item, members))})["share"]["token"]
                writers.append((ws, client, identity, media))
            capture, points = online_capture(top, work, live_env, root, archive, writers, can_link)
            if offline_cli(work, clean, "verify-backup", str(archive)) != capture["backup"]:
                fail("Kozo verify-backup disagrees with the online archive manifest")
            if (archive / "data" / old_source.relative_to(root) / old_path).read_bytes() != original:
                fail("online snapshot lost the already-converted workspace's frozen source")
            if not scale:
                legacy = next(item for item in capture["workspaces"] if item["id"] == fixture["personal"])
                current = next(item for item in capture["workspaces"] if item["id"] == fixture["synced"])
                if legacy["status"] != "legacy" or current["cursor"] != fixture["synced_cursor"]:
                    fail("capture did not keep the original untouched legacy and already-synchronized registrations")
            restic_run, snapshot_id = online_restic(
                top, clean, archive, repository, str(restic), scenario / "restic-password",
            )
        detached = root.with_name("detached-source")
        root.rename(detached)
        shutil.rmtree(detached)
        shutil.rmtree(archive)
        if root.exists() or detached.exists() or archive.exists():
            fail("the original source or intermediate archive remains accessible")
        ok(f"{archive.name}: stopped both live instances, moved and removed their source and intermediate archive")
        download = scenario / "download"
        restic_run("restore", "restore", snapshot_id, "--target", str(download))
        recovered_archive = download / archive.name
        if offline_cli(work, clean, "verify-backup", str(recovered_archive)) != capture["backup"]:
            fail("restic restore did not return the exact approved Kozo manifest")
        restored = scenario / "restored"
        with restored_backup(work, clean, recovered_archive, restored, f"{label}-recovered") as port:
            client = Client(port)
            if client.json("POST", "/auth/password", {"password": password})["user"]["id"] != owner_id:
                fail("restored instance did not preserve the original owner")
            for ws, _, identity, media in writers:
                verify_online_writer(client, restored, ws, identity, media, shares[ws], points[ws])
            verify_online_legacy(client, restored, fixture, corpus, original_ids, old_cursor, scale,
                                 None if scale else member.cookies)
        ok(f"{archive.name}: exact restic ID {snapshot_id} restored without the original storage")
    shutil.rmtree(scenario)


def verify_online_legacy(client, restored, fixture, corpus, original_ids, old_cursor, scale, member_cookies):
    ws = fixture["workspace"]
    base = f"/api/v1/workspaces/{ws}"
    path = fixture["first"] if scale else fixture["path"]
    check_public(Client(client.port), fixture["share"], corpus[path])
    cursor, inventory = all_sync_entries(client, base)
    docs = {entry["path"]: entry for entry in inventory.values() if entry["kind"] == "doc"}
    if (cursor["epoch"] == old_cursor["epoch"] or cursor["seq"] != old_cursor["seq"] + 1
            or {name: item["object_id"] for name, item in docs.items()} != original_ids):
        fail("old converted workspace did not preserve the original identity with a new epoch")
    if scale:
        expected = {name for name in corpus if name.endswith(".md")}
        if set(docs) != expected:
            fail("restored corpus did not contain exactly 10,000 Markdown paths")
        for name, content in corpus.items():
            if (restored / "workspaces" / ws / name).read_bytes() != content:
                fail(f"restored frozen source differs at {name}")
            if name not in docs:
                media = inventory[f"asset:{Path(name).name}"]
                status, _, read = client.request("GET", media["url"])
                if status != 200 or read != content:
                    fail(f"restored original asset {name} differed: HTTP {status}")
        verify_snapshot_export(client, base, corpus, cursor=cursor)
        ok(f"verified all {len(corpus)} frozen files and published payloads, original IDs and restored epoch")
        return
    if read_sync_body(client, docs[path]) != corpus[path]:
        fail("restored converted workspace lost original Markdown")
    asset = fixture["asset"]
    media_status, _, media = Client(client.port).request("GET", f"/s/{fixture['share']}/assets/{asset}")
    if media_status != 200 or media != corpus[asset]:
        fail("restored public share lost the old workspace's original image")
    members = Client(client.port)
    members.cookies = member_cookies.copy()
    if members.json("GET", base)["workspace"]["role"] != "member":
        fail("restored workspace lost its original member")
    personal = f"/api/v1/workspaces/{fixture['personal']}"
    members.json("GET", personal, want=404)
    await_upgrade(client, "POST", f"{personal}/sync/snapshot", {})
    if read_sync_body(client, sync_entry(client, personal, "private.md")[0]) != fixture["personal_content"].encode():
        fail("restored unconverted personal workspace lost its original note")
    old = f"/api/v1/workspaces/{fixture['synced']}"
    item = sync_entry(client, old, "already.md")[0]
    if item["object_id"] != fixture["synced_entry"] or read_sync_body(client, item) != fixture["synced_content"].encode():
        fail("restored synchronized workspace did not preserve the original identity or bytes")
    trash = [item for item in docs.values() if item["deleted_at"] is not None]
    invites = client.json("GET", f"{base}/invites")["invites"]
    if (len(trash) != 1 or read_sync_body(client, trash[0]) != fixture["deleted_content"].encode()
            or fixture["invite"] not in {item["id"] for item in invites}):
        fail("restored workspace lost original trash or pending membership invitation")
    ok("restored mixed legacy and synchronized libraries, membership, pending invitation, trash and original IDs")


def assert_redis_does_not_upgrade(top, work, env, root, workspace):
    port, password = free_port(), uuid.uuid4().hex
    indexed_workspaces = "kozo:idx:v1:workspaces"
    registration = root / ".kozo" / "workspaces" / f"{workspace}.json"
    before = registration.read_bytes()
    with serving_redis(top, port, password):
        if redis_command(port, password, "SADD", indexed_workspaces, workspace) != b":1":
            fail("could not register the released workspace in the Redis fixture")
        with redis_connection(port, password) as (redis, replies):
            redis.sendall(redis_request("MONITOR"))
            if replies.readline() != b"+OK\r\n":
                fail("could not observe fixture Redis commands")
            redis.settimeout(8)
            watched = b'"SMEMBERS" "' + indexed_workspaces.encode() + b'"'
            config = dict(env, KOZO_REDIS_URL=f"redis://:{password}@127.0.0.1:{port}/0",
                          KOZO_REDIS_RECONCILE_SECONDS="1")
            with serving(work, config, "upgrade-redis-patrol"):
                sweeps = 0
                while sweeps < 2:
                    line = replies.readline()
                    if not line:
                        fail("Redis disconnected before it recorded a periodic sweep")
                    if watched in line:
                        sweeps += 1
                if registration.read_bytes() != before:
                    fail("the background Redis patrol attempted to migrate a legacy workspace")
    ok("two observed Redis patrols over an older indexed workspace left its registration byte-identical")


def assert_private_legacy_draft(phone, top, name, path, expected, output):
    phone("openRecovery", workspace=name, fileName=path)
    recovery = str(Path(top, output))
    phone("download", name="Export Markdown", fileName=path, file=recovery)
    if Path(recovery).read_bytes() != expected.encode():
        fail("the old browser's private recovery did not preserve the original draft bytes")


def restore_revoked_draft(phone, top, workspace, path, original, original_workspace, personal):
    personal_workspace = personal["id"]
    phone("waitWorkspaceReady", name=personal["name"], workspace=personal_workspace, close=True, seconds=125)
    recovery = phone("openRevokedRecovery", workspace=workspace, workspaceId=original_workspace,
                     personalWorkspace=personal_workspace)
    personal_url = recovery["url"]
    if urllib.parse.urlsplit(personal_url).path != f"/w/{personal_workspace}":
        fail("the revoked browser did not switch to an authorized workspace")
    exported = Path(top, "revoked-member-drafts.zip")
    phone("download", name="Export private drafts ZIP", fileName=recovery["archiveLabel"], file=str(exported))
    with zipfile.ZipFile(exported) as archive:
        manifest = json.loads(archive.read("kozo-backup/manifest.json"))
        records = [json.loads(archive.read(name)) for name in archive.namelist()
                   if name.startswith("kozo-backup/records/") and name.endswith(".json")]
    if (manifest != {"format": "kozo-local-backup", "version": 1}
            or len(records) != 1 or records[0]["path"] != path or records[0]["private"] is not True
            or records[0]["local_body"].encode() != original
            or records[0]["base_body"] != "" or records[0]["pending"] != []):
        fail("the revoked device's private archive did not contain exactly its own unsent draft")
    ok("the revoked old OAuth device exported only its exact unpublished Markdown with empty base and pending")

    phone("offline", enabled=True)
    restored_url = phone("restoreBackup", file=str(exported), seconds=140)["url"]
    restored_path = urllib.parse.urlsplit(restored_url).path.split("/")
    if (restored_path[:2] != ["", "w"] or len(restored_path) < 3
            or restored_path[2] in {"", original_workspace, personal_workspace}):
        fail("the private archive did not restore to a new workspace on this device")
    file_name = Path(path).name
    old_line = original.splitlines()[0]
    new_line = "Revoked draft continued offline."
    phone("openRestoredPrivateDraft", fileName=file_name)
    phone("waitLine", text=old_line.decode())
    phone("replaceLine", oldText=old_line.decode(), newText=new_line)
    phone("waitText", text="Offline · Saved locally")
    phone("close")
    phone("launch", origin=restored_url, offline=True)
    phone("openRestoredPrivateDraft", fileName=file_name)
    phone("waitLine", text=new_line)
    phone("openRestoredPrivateDraft", fileName=file_name, leaveOpen=True)
    saved = Path(top, "revoked-member-continued.md")
    phone("download", name="Export Markdown", fileName=file_name, file=str(saved))
    if saved.read_bytes() != original.replace(old_line, new_line.encode(), 1):
        fail("offline restore, continued editing and cold reopen changed the recovery Markdown")
    phone("offline", enabled=False)
    phone("waitAuthenticated")
    ok("the standard offline backup chooser and private editor durably restored and continued the unpublished draft")


def migration_sync(top, work, env, scale=False):
    old = baseline_work(top)
    destination = Path(top, "upgrade-original")
    if scale:
        migration_scale(top, work, env, destination, old)
        return
    captured = os.environ.get("KOZO_E2E_LEGACY_FIXTURE")
    if captured:
        shutil.copytree(captured, destination)
        fixture = json.loads((destination / "fixture.json").read_text())
    else:
        fixture = legacy_fixture(destination, old, env)
    ws, share, path = (fixture[field] for field in ("workspace", "share", "path"))
    root = destination / "storage"
    base, personal = (f"/api/v1/workspaces/{fixture[field]}" for field in ("workspace", "personal"))
    published = fixture["original"].encode()
    original_image = (destination / "original.png").read_bytes()
    config = dict(env, KOZO_PASSWORD=fixture["password"], KOZO_STORAGE=f"local://{root}",
                  KOZO_PUBLIC_URL=fixture["origin"])
    registry = root / ".kozo" / "workspaces" / f"{ws}.json"
    old_registry = registry.read_bytes()
    files = root / "workspaces" / ws
    originals = {file.relative_to(files): file.read_bytes() for file in files.rglob("*") if file.is_file()}
    assert_redis_does_not_upgrade(top, work, config, root, ws)
    first, second = free_port(), free_port()
    origin = fixture["origin"]
    doc_url = f"{origin}/w/{ws}/{path}"
    new_line = "The upgraded browser edited this offline."
    expected = published.replace(published.splitlines()[0], new_line.encode(), 1)
    with sync_proxy(first, fixture["port"]) as proxy, browser(
        str(destination / "profile"), str(destination / "upgrade-chrome.log"),
    ) as phone:
        with serving(work, config, "upgrade-a", first, crash=True), serving(work, config, "upgrade-b", second, crash=True):
            owner = Client(second)
            if owner.json("POST", "/auth/password", {"password": config["KOZO_PASSWORD"]})["user"]["id"] != fixture["owner"]:
                fail("the upgraded library no longer signs in as the original owner")
            listed = owner.json("GET", "/api/v1/workspaces")["workspaces"]
            if ws not in {item["id"] for item in listed} or registry.read_bytes() != old_registry:
                fail("listing either lost the legacy workspace or upgraded it before first access")
            public = Client(first)
            public.json("POST", f"{base}/sync/snapshot", {}, want=401)
            if public.request("GET", "/s/invalid-fixture-token")[0] != 404:
                fail("a nonexistent public link did not return 404")
            if registry.read_bytes() != old_registry:
                fail("an unauthorized request migrated the old library")
            html_path = f"/s/{share}"
            status, headers, page = public.request("GET", html_path)
            if status != 503 or headers.get("retry-after") != "1" or b"refresh" not in page.lower():
                fail(f"the original public URL did not refresh on a temporary 503: HTTP {status} {page[:250]!r}")
            with ThreadPoolExecutor(max_workers=2) as parallel:
                public_ready = parallel.submit(await_upgrade, public, "GET", html_path)
                snapshot = json.loads(await_upgrade(owner, "POST", f"{base}/sync/snapshot", {}))
                if b"Original upgrade fixture" not in public_ready.result():
                    fail("the same original public HTML link did not recover its document")
            check_public(public, share, published)
            item, initial, members_rev = sync_entry(owner, base, path)
            if initial != snapshot["snapshot"] or read_sync_body(owner, item) != published:
                fail("two instances did not converge on the original published document")
            owner_on_a = Client(first)
            owner_on_a.cookies = owner.cookies.copy()
            if sync_entry(owner_on_a, base, path)[:2] != (item, initial):
                fail("the competing instance observed a different upgraded identity or root")
            ok("the original public link returned 503 with automatic refresh and recovered on the same published root as both replicas")
            if owner.json("GET", base)["workspace"]["sync_mode"] != "sync_v1":
                fail("the original ID did not become the single published format")
            member = Client(second)
            if github_sign_in(member, "upgraded member")["user"]["id"] != fixture["member"]:
                fail("migration changed the original member identity")
            if member.json("GET", base)["workspace"]["role"] != "member":
                fail("migration changed the member's ACL")
            member.json("GET", personal, want=404)
            await_upgrade(owner, "POST", f"{personal}/sync/snapshot", {})
            if read_sync_body(owner, sync_entry(owner, personal, "private.md")[0]) != fixture["personal_content"].encode():
                fail("the personal library lost its original note")
            invites = owner.json("GET", f"{base}/invites")["invites"]
            if fixture["invite"] not in {item["id"] for item in invites}:
                fail("the original pending invite was lost")
            guest = Client(second)
            github_sign_in(guest, "old invitation guest", code="guest")
            accepted = guest.json("POST", "/api/v1/invites/accept", {"secret": fixture["invite_secret"]})["workspace"]
            if accepted["id"] != ws or accepted["role"] != "admin":
                fail("the original pending invitation no longer grants its intended role")
            synced_base = f"/api/v1/workspaces/{fixture['synced']}"
            existing, already, _ = sync_entry(owner, synced_base, "already.md")
            if (already != fixture["synced_cursor"] or existing["object_id"] != fixture["synced_entry"]
                    or read_sync_body(owner, existing) != fixture["synced_content"].encode()):
                fail("first access republished the previously synchronized library")
            _, inventory = all_sync_entries(owner, base)
            deleted = [entry for entry in inventory.values() if entry["kind"] == "doc" and entry["deleted_at"] is not None]
            if len(deleted) != 1 or read_sync_body(owner, deleted[0]) != fixture["deleted_content"].encode():
                fail("migration lost the trash document bytes")
            if sync_entry(owner, base, "empty")[0]["kind"] != "folder":
                fail("migration lost the empty folder")
            status, _, image = public.request("GET", f"/s/{share}/assets/{fixture['asset']}")
            if status != 200 or image != original_image:
                fail(f"the public original media changed after moving to the published root: {status}")
            for relative, data in originals.items():
                if (files / relative).read_bytes() != data:
                    fail(f"automatic migration changed its retained source file: {relative}")
            fork = owner.json("POST", f"{base}/sync/pull", {**initial, "after": initial["seq"], "commit_id": "f" * 64})
            if fork.get("status") != "forked" or fork.get("commits"):
                fail(f"an invalid cursor read through divergent history: {fork}")
            owner.json("PUT", f"{base}/doc", {"path": path, "content": "old write"}, want=428)
            _, current, members_rev = sync_entry(owner, base, None)
            owner.json("DELETE", f"{base}/members/{fixture['member']}", {
                "sync": sync_guard(current, if_revision=members_rev),
            })
            member.json("POST", f"{base}/sync/snapshot", {}, want=404)
            ok("personal and existing synced libraries, original invitation and membership, trash, empty folder, "
               "public original image, retained source and stale-write refusal verified")

            phone("launch", origin=doc_url)
            phone("waitAuthenticated")
            phone("waitWorkspaceReady", name="Upgrade fixture", seconds=95)
            phone("open", url=doc_url)
            assert_private_legacy_draft(phone, top, "Upgrade fixture", path, fixture["draft"], "old-owner-draft.md")
            check_public(public, share, published)
            ok("the upgraded browser automatically prepared the original library and exported its private old draft verbatim")
            phone("open", url=doc_url)
            phone("waitLine", text=published.splitlines()[0].decode())
            phone("offline", enabled=True)
            phone("replaceLine", oldText=published.splitlines()[0].decode(), newText=new_line)
            phone("waitText", text="Offline · Saved locally")
            phone("waitPhoto", digest=fixture["asset"])
            phone("crash")
            phone("launch", origin=doc_url, offline=True)
            phone("waitLine", text=new_line)
            phone("waitPhoto", digest=fixture["asset"])
            proxy.armed = True
            phone("offline", enabled=False)
            if not proxy.dropped.wait(45):
                diagnostic = phone("diagnostics")
                with proxy.delivery:
                    relay = list(proxy.recent_requests)
                fail("the upgraded browser did not commit its offline edit\n"
                     f"browser {json.dumps(diagnostic, ensure_ascii=False)}\n"
                     f"upstream {json.dumps(relay, ensure_ascii=False)}")
            request, response = proxy.lost
            phone("crash")
            ok(f"cold Web restart read the offline edit and original media, then batch {request['batch_id']} "
               "committed and the proxy dropped its successful reply")

        with serving(work, config, "upgrade-a-restarted", first), serving(work, config, "upgrade-b-restarted", second):
            query = {key: request[key] for key in ("replica_id", "batch_id", "digest", "cursor")}
            receipt = owner.json("POST", f"{base}/sync/status", query)
            if receipt.get("receipt") != response["receipt"] or owner.json("POST", f"{base}/sync/push", request) != response:
                fail("the exact offline batch outcome was lost or duplicated across restarts")
            saved, cursor, _ = sync_entry(owner, base, path)
            if saved["object_id"] != item["object_id"] or read_sync_body(owner, saved) != expected:
                fail("the other instance lost the offline edit, Markdown bytes or stable ID")
            check_public(Client(second), share, expected)
            with proxy.delivery:
                proxy.armed = proxy.frozen = False
                proxy.delivery.notify_all()
            phone("launch", origin=doc_url)
            phone("waitLine", text=new_line)
            phone("waitText", text="Synced")
            if not proxy.recovered.is_set():
                fail("the restarted browser did not recover the original receipt")
            ok("the browser and both fresh instances recovered the original receipt and exact published edit")
            remaining = member.json("GET", "/api/v1/workspaces")["workspaces"]
            if len(remaining) != 1 or remaining[0]["id"] == ws:
                fail("the revoked member did not retain exactly their own personal workspace")
            member_id = remaining[0]["id"]
            member_base = f"/api/v1/workspaces/{member_id}"
            await_upgrade(member, "POST", f"{member_base}/sync/snapshot", {})
            member_cursor = sync_entry(member, member_base, None)[1]
            pushes_before = proxy.push_attempts
            with browser(str(destination / "member-profile"), str(destination / "revoked-chrome.log")) as removed:
                removed("launch", origin=doc_url)
                removed("waitAuthenticated")
                restore_revoked_draft(removed, top, "Upgrade fixture", path, fixture["member_draft"].encode(), ws, remaining[0])
            if (sync_entry(owner, base, path)[1] != cursor or sync_entry(member, member_base, None)[1] != member_cursor
                    or proxy.push_attempts != pushes_before):
                fail("reopening and continuing the revoked draft attempted to push or alter a published workspace")
            member.json("POST", f"{base}/sync/snapshot", {}, want=404)
            check_public(Client(second), share, expected)
    backup_roundtrip(top, work, config, owner, base, path, expected, share, item["object_id"], cursor)
    ok("automatic original-library upgrade, 503 recovery, Redis isolation, private owner and revoked drafts, "
       "offline cold restart, lost reply and exact bytes on two fresh instances")


def migration_scale(top, work, env, destination, old):
    captured = os.environ.get("KOZO_E2E_LEGACY_FIXTURE")
    if captured:
        shutil.copytree(captured, destination)
        fixture = json.loads((destination / "fixture.json").read_text())
        if not (destination / "corpus" / "manifest.json").is_file():
            fail("the captured old corpus has no original manifest")
        manifest, entries = load_corpus(destination)
    else:
        fixture, manifest, entries = legacy_corpus(destination, old, env)
    root = destination / "storage"
    ws, share, first, last = (fixture[name] for name in ("workspace", "share", "first", "last"))
    password = (root / ".kozo" / "password").read_text().strip()
    config = {"HOME": env["HOME"], "PATH": env["PATH"], "KOZO_STORAGE": f"local://{root}", "KOZO_PASSWORD": password}
    start = time.monotonic()
    with serving(work, config, "scale-automatic-upgrade") as port:
        owner = Client(port)
        owner.json("POST", "/auth/password", {"password": password})
        base = f"/api/v1/workspaces/{ws}"
        await_upgrade(owner, "POST", f"{base}/sync/snapshot", {}, deadline=210)
        migrated_ms = (time.monotonic() - start) * 1000
        cursor, listing = all_sync_entries(owner, base)
        docs = {entry["path"]: entry for entry in listing.values() if entry["kind"] == "doc"}
        if set(docs) != {path for path in entries if path.endswith(".md")}:
            fail("the migrated corpus has missing or extra Markdown paths")
        source = root / "workspaces" / ws
        for path, content in entries.items():
            if (source / path).read_bytes() != content:
                fail(f"the upgrade changed source bytes for {path}")
            digest = hashlib.sha256(content).hexdigest()
            if path in docs:
                body = docs[path]["body"]
                if body["sha256"] != digest or body["size"] != len(content):
                    fail(f"an upgraded note changed at {path}")
            else:
                asset = listing[f"asset:{Path(path).name}"]
                status, _, bytes_read = owner.request("GET", asset["url"])
                if status != 200 or bytes_read != content:
                    fail(f"an upgraded original asset changed at {path}")
        for path in (first, last):
            if read_sync_body(owner, docs[path]) != entries[path]:
                fail(f"the migrated body differs at {path}")
        check_public(Client(port), share, entries[first])
    backup_roundtrip(top, work, config, owner, base, first, entries[first], share, docs[first]["object_id"], cursor)
    ok(f"automatic corpus upgrade: {len(docs)} notes, both original assets, {migrated_ms:.1f} ms to first snapshot")
    scale_browser(top, work, config, ws, fixture["name"], manifest, entries)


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


def await_scale_publication(proxy, check, error):
    deadline = time.monotonic() + 35
    while True:
        with proxy.delivery:
            observed_pushes = proxy.push_requests.copy()
        published, observed = check()
        if published:
            return
        with proxy.delivery:
            if not proxy.delivery.wait_for(lambda: proxy.push_requests != observed_pushes,
                                           timeout=max(0, deadline - time.monotonic())):
                fail(f"{error}: {observed}")


def await_scale_renames(proxy, client, workspace_api, paths):
    def check():
        statuses = {path: client.request("GET", f"{workspace_api}/doc?path={path}")[0] for path in paths}
        return all(status == 404 for status in statuses.values()), statuses

    await_scale_publication(proxy, check, "the first reopened tab did not publish both offline renames")


def scale_browser(top, work, env, workspace, workspace_name, manifest, corpus):
    port = free_port()
    base = f"/api/v1/workspaces/{workspace}"
    paths = ("note-00000.md", "note-09999.md")
    titles = ("Fixture note 00000", "Fixture note 09999")
    edits = ("Offline first tab", "Offline second tab")
    renamed_stems = ("offline-first-tab", "offline-second-tab")
    edited = {
        path: corpus[path].replace((f"# {title}\r\n").encode(), (f"# {edit}\r\n").encode(), 1)
        for path, title, edit in zip(paths, titles, edits)
    }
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

            phone("launch", origin=urls[0], offline=True)
            phone("waitLine", text=f"# {edits[0]}")
            ok(f"offline cold restart retained the first tab's edit to {paths[0]}")
            root = Path(env["KOZO_STORAGE"].removeprefix("local://"))
            bytes_before = sum(path.stat().st_size for path in root.rglob("*") if path.is_file())
            requests_before = proxy.api_requests
            pushes_before = proxy.push_requests.copy()
            proxy.slow_api = (0.250, 128 * 1024)
            start = time.monotonic()
            phone("offline", enabled=False)
            phone("waitText", text="Synced")
            await_scale_renames(proxy, client, base, paths)
            converge_seconds = time.monotonic() - start
            proxy.slow_api = None
            bytes_after = sum(path.stat().st_size for path in root.rglob("*") if path.is_file())
            requests = proxy.api_requests - requests_before
            _, published = all_sync_entries(client, base)
            relocated = {}
            for path, stem in zip(paths, renamed_stems):
                identity = original_ids[path]
                current = published.get(identity)
                suffix = f"-{identity[:8]}" if re.fullmatch(r"[0-9a-f]{8}", identity[:8]) else ""
                renamed = f"{stem}{suffix}.md"
                if not current or current.get("path") != renamed:
                    fail(f"original identity {identity} of {path} should be at {renamed}, "
                         f"found {current and current.get('path')}")
                relocated[path] = current["path"]
                ok(f"automatic rename preserved stable identity {identity}: {path} → {current['path']}")
            for path in paths:
                body = read_sync_body(client, published[original_ids[path]])
                if body != edited[path]:
                    expected_hash = hashlib.sha256(edited[path]).hexdigest()
                    fail(f"tab edit changed original source bytes: {path}; "
                         f"expected {len(edited[path])} B SHA-256 {expected_hash}, "
                         f"got {len(body)} B SHA-256 {hashlib.sha256(body).hexdigest()}")
            phone("openTab", url=f"{origin}/w/{workspace}/{urllib.parse.quote(relocated[paths[1]])}")
            phone("waitLine", text=f"# {edits[1]}")
            phone("waitText", text="Synced")
            edited_bytes = sum(map(len, edited.values()))
            push_counts = sorted((proxy.push_requests - pushes_before).values())
            added = bytes_after - bytes_before
            ok(f"the first reopened tab published both offline edits in {converge_seconds:.3f} s; "
               "API requests simulated 250 ms RTT and 128 KiB/s per request; "
               f"{requests} browser API requests, push deliveries per batch {push_counts}; "
               f"{added} B growth for {edited_bytes} B of edited Markdown ({added / edited_bytes:.2f}×)")
            scale_workspace_actions(phone, proxy, client, origin, workspace, workspace_name, corpus, manifest, offline_zip)


def scale_workspace_actions(phone, proxy, client, origin, workspace, workspace_name, corpus, manifest, exported):
    base = f"/api/v1/workspaces/{workspace}"
    original_path = "note-00001.md"
    title = "Fixture note 00001"
    created_text = "Created offline in the full corpus."
    folder = "scale-archive"
    moved_path = f"{folder}/{original_path}"
    original, before, _ = sync_entry(client, base, original_path)
    created_bytes = (created_text + "\n").encode()
    created_hash = hashlib.sha256(created_bytes).hexdigest()

    def check():
        page = client.json("POST", f"{base}/sync/pull", {
            "epoch": before["epoch"], "after": before["seq"], "commit_id": before["commit_id"], "limit": 100,
        })
        if page["status"] != "ok" or page["next_page_token"] is not None:
            fail(f"could not read the isolated workspace changes from sequence {before['seq']}")
        latest = {entry["object_id"]: entry for commit in page["commits"]
                  for entry in commit["changes"] if "object_id" in entry}
        moved = latest.get(original["object_id"], {})
        restored = (moved.get("path") == moved_path and moved["deleted_at"] is None
                    and moved["generation"] > original["generation"])
        created = [entry["path"] for entry in latest.values() if entry["kind"] == "doc"
                   and entry["deleted_at"] is None and (entry.get("body") or {}).get("sha256") == created_hash]
        return restored and bool(created), {
            "seq": page["cursor"]["seq"], "moved_path": moved.get("path"),
            "generation": moved.get("generation"), "deleted_at": moved.get("deleted_at"), "created": created,
        }

    phone("open", url=f"{origin}/w/{workspace}/{original_path}")
    phone("waitLine", text=f"# {title}")
    phone("offline", enabled=True)
    phone("createFolder", name=folder)
    phone("moveCurrent", folder=folder, path=f"/w/{workspace}/{moved_path}")
    phone("waitLine", text=f"# {title}")
    phone("trashCurrent")
    phone("restoreFromTrash", fileName=Path(moved_path).stem)
    phone("openSearchResult", query="第00001篇藏在树叶后面", title=title,
          path=f"/w/{workspace}/{moved_path}", seconds=115)
    phone("waitLine", text=f"# {title}")
    phone("createDocument", text=created_text)
    phone("waitText", text="Offline · Saved locally")
    phone("offline", enabled=False)
    phone("waitText", text="Synced", seconds=90)
    await_scale_publication(proxy, check, "the offline move, Trash restore and new document did not publish")
    _, entries = all_sync_entries(client, base)
    moved = entries.get(original["object_id"])
    if not moved or moved["path"] != moved_path or moved["generation"] <= original["generation"]:
        fail("offline move and Trash restore did not preserve identity at the new path")
    if any(item.get("path") == original_path for item in entries.values()):
        fail("offline move and Trash restore reused the original path")
    if read_sync_body(client, moved) != corpus[original_path]:
        fail("offline move and Trash restore changed original Markdown bytes")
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
        pat = issue_token(reader, "concurrent-agents", ["read", "write"])
        ws = sync_workspace(reader, "Concurrent fixture")
        base = f"/api/v1/workspaces/{ws}"
        _, cursor, members = sync_entry(reader, base, None)

        def request(number):
            return {"workspace_id": ws, "path": f"{number}.md", "content": f"Concurrent document {number}.\n",
                    "sync": {"idempotency_key": uuid.uuid4().hex, "cursor": cursor, "object_id": uuid.uuid4().hex,
                             "parent_id": None, "members_rev": members}}

        inputs = [request("one"), request("two")]
        together = threading.Barrier(3, timeout=20)

        tickets = [reader.tool("doc_write_upload", {k: v for k, v in args.items() if k != "content"}, pat)
                   for args in inputs]

        def writer(port, index):
            together.wait()
            return put_upload(tickets[index], inputs[index]["content"].encode(), port=port)

        with ThreadPoolExecutor(max_workers=3) as pool:
            calls = [pool.submit(writer, *arg) for arg in ((a, 0), (b, 1), (b, 0))]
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
                    "if_revision": view["members_rev"]}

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
        ticket = member.tool("sync_push_upload", dict(workspace_id=ws, **{
            k: v for k, v in frozen.items() if k != "operations"}), None)
        owner.json("DELETE", f"{base}/members/{subject}", {"sync": guard()})
        put_upload(ticket, json.dumps(operations).encode(), port=b, want=404)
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


def redis_request(*args):
    parts = [arg.encode() for arg in args]
    return f"*{len(parts)}\r\n".encode() + b"".join(
        b"$%d\r\n%s\r\n" % (len(part), part) for part in parts
    )


@contextmanager
def redis_connection(port, password):
    # The supplied port belongs to this fixture's Redis.
    with socket.create_connection(("127.0.0.1", port), timeout=2) as sock, sock.makefile("rb") as f:
        sock.sendall(redis_request("AUTH", password))
        if f.readline() != b"+OK\r\n":
            fail("isolated Redis authentication failed")
        yield sock, f


def redis_command(port, password, *args):
    with redis_connection(port, password) as (sock, f):
        sock.sendall(redis_request(*args))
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


def verify_snapshot_export(client, base, expected, cursor=None):
    import io

    if cursor is None:
        cursor, _ = all_sync_entries(client, base)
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
        ok(f"fixed-root export: {len(expected)} exact files and original media")

def main():
    if sys.argv[1:2] == ["corpus"]:
        make_corpus(sys.argv[2])
        return
    if sys.argv[1:2] == ["verify-corpus"]:
        verify_corpus(sys.argv[2], sys.argv[3])
        return
    fixture_only = sys.argv[1] in {"baseline-fixture", "baseline-storage-fixture", "baseline-corpus"}
    exe = os.path.abspath(sys.argv[2] if fixture_only else sys.argv[1])
    storages = [] if fixture_only else (sys.argv[2:] or ["local", "s3"])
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
    try:
        print(f"e2e: {exe} alone in {work}", flush=True)
        if sys.argv[1] in {"baseline-fixture", "baseline-storage-fixture"}:
            legacy_fixture(sys.argv[3], work, base_env, record_browser_drafts=sys.argv[1] == "baseline-fixture")
        if sys.argv[1] == "baseline-corpus":
            legacy_corpus(sys.argv[3], work, base_env)
        if any(storage in {"local", "s3"} for storage in storages):
            rejected_storage(top, work)
            zero = f"{top}/zero-config-storage"
            zero_env = {"HOME": home, "PATH": "/usr/bin:/bin", "KOZO_STORAGE": f"local://{zero}"}
            serve(work, zero_env, "zero-config", walker=lambda port, label, _: password_walk(port, label, zero))
            if "generated a password in" not in open(f"{top}/zero-config.log", errors="replace").read():
                fail("zero-config: no notice of the generated .kozo/password")
        for storage in storages:
            if storage == "local":
                env = dict(base_env, KOZO_STORAGE=f"local://{top}/local-storage")
                with serving(work, env, "local://") as port:
                    verify_snapshot_export(*walk(port, "local://"))
            elif storage in {"s3", "sync-upgrade-s3"}:
                class Bucket(S3):
                    objects, uploads = {}, {}
                    stats = {"requests": 0, "bad": 0, "multipart": 0, "copies": 0}
                    conditions = {"create": 0, "update": 0, "mismatch": 0}
                    persisted, released = threading.Event(), threading.Event()
                    workspace = None

                    def reply(self, status, body=b"", headers=None, head=False):
                        path = urllib.parse.urlsplit(self.path).path
                        if (self.workspace and self.command == "PUT" and status == 200
                                and f"/workspaces/{self.workspace}/.kozo/sync/" in path
                                and path.endswith("/migration/slots/2") and not self.persisted.is_set()):
                            self.persisted.set()
                            self.released.wait(45)
                            self.close_connection = True
                            return
                        super().reply(status, body, headers, head)

                s3 = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Bucket)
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
                Bucket.stats["bad"] = 0
                # 1500 x 1500 PNG: about 6.4 MiB, more than one 5 MiB part.
                if storage == "sync-upgrade-s3":
                    s3_storage_upgrade(top, work, env, Bucket)
                else:
                    serve(work, env, "s3://", image_side=1500)
                keys = sorted(Bucket.objects)
                if not any(k.startswith("kozo/e2e/.kozo/signing_key.json") for k in keys):
                    fail(f"s3:// wrote no signing key under the prefix: {keys[:10]}")
                if any(not k.startswith("kozo/e2e/") or "/.uploads/" in k for k in keys):
                    fail(f"s3:// left keys outside the prefix or staging objects: {keys}")
                stats = Bucket.stats
                if stats["bad"] or Bucket.uploads or (storage == "s3" and (stats["multipart"] < 1 or stats["copies"] < 1)):
                    fail(f"s3:// loopback: {stats}, open uploads {len(Bucket.uploads)}")
                ok(f"s3:// {stats['requests']} SigV4 requests all verified, {len(keys)} objects under "
                   f"kozo/e2e/, {stats['multipart']} multipart upload(s) completed and copied, none left open")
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
            elif storage in {"sync-migration", "sync-scale"}:
                migration_sync(top, work, base_env,
                               scale=storage == "sync-scale")
            elif storage in {"sync-online-backup", "sync-online-backup-scale"}:
                for can_link in (True, False):
                    online_backup(top, work, base_env, scale=storage.endswith("-scale"), can_link=can_link)
            elif storage == "sync-concurrent":
                concurrent_sync(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"})
            elif storage == "sync-access":
                access_sync(top, work, base_env)
            elif storage == "sync-redis":
                redis_sync(top, work, {"HOME": home, "PATH": "/usr/bin:/bin"})
            elif storage == "reject-storage":
                rejected_storage(top, work)
            else:
                fail(f"unknown storage {storage}")
        if os.listdir(work) != ["kozo"]:
            fail(f"the server wrote beside itself: {os.listdir(work)}")
        print("e2e: all passed", flush=True)
    finally:
        github.shutdown()
        if destination := os.environ.get("KOZO_E2E_LOG_DIR"):
            logs = Path(destination)
            logs.mkdir(parents=True, exist_ok=True)
            for log in Path(top).glob("*.log"):
                shutil.copy2(log, logs / log.name)
            for log in Path(top, "upgrade-original").glob("*.log"):
                shutil.copy2(log, logs / log.name)
            print(f"e2e: raw fixture logs copied to {logs}", flush=True)
        shutil.rmtree(top, ignore_errors=True)


if __name__ == "__main__":
    main()
