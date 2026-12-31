#!/usr/bin/env bash
# The Workers build in real workerd (`wrangler dev --env test`: local R2 and Durable
# Objects; nothing reaches Cloudflare): sign-in (stand-in GitHub, password), refresh
# rotation, documents, ZIP export/import and the op body limit, media uploads under, at and
# over one multipart part read back by Range, an upload the client abandons, public share,
# MCP, event streams (live, Last-Event-ID resync), the six
# continents' objects, a VM or object that ends coming back on the next request, a request in
# an object that fails answered 503, and the in-flight limit.
#
#   scripts/smoke-workers.sh          # builds with scripts/build-workers.sh unless KOZO_WORKERS_BUILT=1
#   KOZO_WORKERS_UPGRADE_FROM=/old/kozo/workers scripts/smoke-workers.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "${KOZO_WORKERS_BUILT:-}" != 1 ]; then "$ROOT/scripts/build-workers.sh"; fi
cd "$ROOT/workers"
[ -f build/kozo.wasm ] || { echo "smoke-workers: no workers/build/kozo.wasm" >&2; exit 1; }
# @beamc/wasm is the pinned beamc release's package (build/beamc-wasm), so install after the build.
npm ci --no-audit --no-fund --loglevel=error
node test/smoke.mjs
if [ -n "${KOZO_WORKERS_UPGRADE_FROM:-}" ]; then
  node "$ROOT/scripts/e2e-sync-workers.mjs" --upgrade "$KOZO_WORKERS_UPGRADE_FROM"
fi
