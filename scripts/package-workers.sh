#!/usr/bin/env bash
# kozo-workers.tar.gz, the Workers form of a release: one directory `kozo-workers/` that
# `npm ci && npx wrangler deploy` deploys with no Gleam, OTP or beamc (docs/workers-deploy.md
# "Release"). Nothing of the tests goes in: no host/test-entry.ts, no [env.test].
#
#   scripts/package-workers.sh OUT.tar.gz            # after scripts/build-workers.sh
#   scripts/package-workers.sh --check OUT.tar.gz    # unpack in an empty directory with only
#                                                    # Node on PATH: npm ci, wrangler dev, sign
#                                                    # in, write and read a document
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$ROOT/workers"

check() {
  local tarball node_dir port log status
  tarball="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
  dir="$(mktemp -d)"
  pid=""
  trap 'if [ -n "$pid" ]; then kill -TERM "$pid" 2> /dev/null || true; wait "$pid" 2> /dev/null || true; fi; rm -rf "$dir"' EXIT
  tar -C "$dir" -xzf "$tarball"
  cd "$dir/kozo-workers"
  if grep -rIl -e __test -e test-entry --exclude-dir=web --exclude-dir=beamc-wasm --exclude-dir=node_modules . ; then
    echo "package-workers: test code in the package (above)" >&2
    exit 1
  fi
  # Node alone (node, npm, npx linked into a directory of their own): no gleam, erl or beamc
  # to fall back on.
  node_dir="$dir/bin"
  mkdir "$node_dir"
  for tool in node npm npx; do ln -s "$(command -v "$tool")" "$node_dir/$tool"; done
  for tool in gleam erl escript beamc; do
    if PATH="$node_dir:/usr/bin:/bin" command -v "$tool" > /dev/null; then
      echo "package-workers: $tool is on the check's PATH" >&2
      exit 1
    fi
  done
  export PATH="$node_dir:/usr/bin:/bin"
  npm ci --no-audit --no-fund --loglevel=error
  port="$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
  log="$dir/wrangler.log"
  # As in the smoke test, have workerd allocate its inspector port at bind time.
  WRANGLER_SEND_METRICS=false CI=1 node node_modules/wrangler/wrangler-dist/cli.js dev --local --ip 127.0.0.1 --port "$port" --inspector-port 0 \
    --persist-to "$dir/state" --show-interactive-dev-session=false --var KOZO_PASSWORD:pw \
    --var KOZO_PUBLIC_URL:http://localhost > "$log" 2>&1 &
  pid=$!
  status=0
  KOZO_CHECK_BASE="http://127.0.0.1:$port" node --input-type=module -e '
    const base = process.env.KOZO_CHECK_BASE;
    const until = Date.now() + 90_000;
    for (;;) {
      try { const r = await fetch(`${base}/healthz`); if (r.status === 200 && (await r.text()) === "ok") break; } catch {}
      if (Date.now() > until) throw new Error("no /healthz in 90 s");
      await new Promise(r => setTimeout(r, 500));
    }
    const page = await fetch(`${base}/`);
    if (page.status !== 200) throw new Error(`/: ${page.status}`);
    await page.arrayBuffer();
    const login = await fetch(`${base}/auth/password`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ password: "pw" }) });
    if (login.status !== 200) throw new Error(`sign-in: ${login.status} ${await login.text()}`);
    const cookie = login.headers.getSetCookie().map(c => c.split(";")[0]).join("; ");
    const json = async (method, path, body) => {
      const r = await fetch(base + path, { method, headers: { cookie, "content-type": "application/json" }, body: body && JSON.stringify(body) });
      const t = await r.text();
      if (r.status !== 200) throw new Error(`${method} ${path}: ${r.status} ${t}`);
      return JSON.parse(t);
    };
    const { workspaces } = await json("GET", "/api/v1/workspaces");
    if (workspaces.length !== 1 || workspaces[0].sync_mode !== "sync_v1") {
      throw new Error("first sign-in did not create the default synchronized workspace");
    }
    const { workspace } = await json("POST", "/api/v1/sync/workspaces", {
      name: "check", creation_id: crypto.randomUUID(),
    });
    const ws = `/api/v1/workspaces/${workspace.id}`;
    const view = await json("POST", `${ws}/sync/snapshot`, {});
    await json("PUT", `${ws}/doc`, {
      path: "hello.md", content: "# Hello\n\nFrom the release package.\n",
      sync: { cursor: view.snapshot, members_rev: view.members_rev,
        idempotency_key: crypto.randomUUID(), object_id: crypto.randomUUID(), parent_id: null },
    });
    const doc = await json("GET", `${ws}/doc?path=hello.md`);
    if (!JSON.stringify(doc).includes("From the release package.")) throw new Error(`read back: ${JSON.stringify(doc)}`);
    const reset = await fetch(`${base}/__test/reset`, { method: "POST" });
    if (reset.status === 204) throw new Error("/__test/reset reached a test entry");
    console.log(`package-workers: checked: healthz, the web app, sign-in, a document written and read back; /__test/reset ${reset.status}`);
  ' || status=$?
  if [ "$status" != 0 ]; then tail -40 "$log" >&2; fi
  return "$status"
}

if [ "${1:-}" = --check ]; then
  check "${2:?usage: package-workers.sh --check OUT.tar.gz}"
  exit
fi

OUT="${1:?usage: package-workers.sh OUT.tar.gz}"
for f in build/kozo.wasm build/web/index.html build/beamc-wasm/package.json; do
  [ -f "$W/$f" ] || { echo "package-workers: no workers/$f (run scripts/build-workers.sh)" >&2; exit 1; }
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
stage="$tmp/kozo-workers"
mkdir -p "$stage/host" "$stage/build"
cp "$W/host/index.ts" "$W/host/continent.ts" "$W/host/r2-driver.ts" "$stage/host/"
cp "$W/build/kozo.wasm" "$stage/build/"
cp -R "$W/build/web" "$W/build/beamc-wasm" "$stage/build/"
cp "$W/release/README.md" "$stage/"
cp "$ROOT/LICENSE" "$stage/"

# wrangler.toml up to its test environment, which is always last.
python3 -I - "$W/wrangler.toml" "$stage/wrangler.toml" <<'PY'
import sys
source, out = sys.argv[1:]
text = open(source, encoding="utf-8").read()
cut = text.index("\n# Tests only")
production = text[:cut].rstrip() + "\n"
if any(word in production for word in ("env.test", "test-entry")):
    sys.exit("package-workers: the production part of wrangler.toml mentions tests")
open(out, "w", encoding="utf-8").write(production)
PY

# What the deploy needs, at the versions workers/package-lock.json pins.
python3 -I - "$W/package.json" "$stage/package.json" "$(cat "$W/build/version.txt")" <<'PY'
import json, sys
source, out, version = sys.argv[1:]
pkg = json.load(open(source, encoding="utf-8"))
json.dump({
    "name": "kozo-workers",
    "version": version.lstrip("v"),
    "private": True,
    "type": "module",
    "description": "Kozo on Cloudflare Workers, ready to deploy (README.md)",
    "scripts": {"deploy": "wrangler deploy", "dev": "wrangler dev"},
    "dependencies": {"@beamc/wasm": pkg["dependencies"]["@beamc/wasm"], "wrangler": pkg["devDependencies"]["wrangler"]},
}, open(out, "w", encoding="utf-8"), indent=2)
open(out, "a").write("\n")
PY
cp "$W/package-lock.json" "$stage/"
(cd "$stage" && npm install --package-lock-only --ignore-scripts --no-audit --no-fund --loglevel=error)

mkdir -p "$(dirname "$OUT")"
# tarfile visits children in sorted order. Keep staging metadata and the
# destination filename out of both the tar members and the gzip header.
python3 -I - "$stage" "$OUT" <<'PY'
import gzip, sys, tarfile

def canonical(info):
    info.uid = info.gid = info.mtime = 0
    info.uname = info.gname = ""
    info.mode = 0o755 if info.isdir() or info.mode & 0o111 else 0o644
    return info

with open(sys.argv[2], "wb") as output:
    with gzip.GzipFile(filename="", mode="wb", fileobj=output, mtime=0, compresslevel=6) as gz:
        with tarfile.open(fileobj=gz, mode="w|") as archive:
            archive.add(sys.argv[1], arcname="kozo-workers", filter=canonical)
PY
echo "package-workers: $OUT $(wc -c < "$OUT" | tr -d ' ') bytes ($(du -sk "$stage" | cut -f1) KB unpacked)"
