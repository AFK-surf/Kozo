#!/usr/bin/env bash
# Kozo under load, the Workers build in local workerd against the native binary on the same
# machine (workers/test/bench.mjs, whose header lists what it measures). Not part of CI.
#
#   scripts/bench-workers.sh --quick [bench.mjs options]   # about five minutes
#
# Builds what is missing (scripts/build-workers.sh, scripts/build-server-beamc.sh). workerd is
# `wrangler dev --env test` (local R2 is SQLite in the same process): the numbers compare the
# two on one machine, they are not Cloudflare's.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -f "$ROOT/workers/build/kozo.wasm" ] || "$ROOT/scripts/build-workers.sh"
[ -x "$ROOT/server/build/native/kozo" ] || "$ROOT/scripts/build-server-beamc.sh"
cd "$ROOT/workers"
[ -d node_modules ] || npm ci --no-audit --no-fund --loglevel=error
echo "machine: $(uname -sm), $(sysctl -n machdep.cpu.brand_string 2> /dev/null || grep -m1 'model name' /proc/cpuinfo | cut -d: -f2), load $(uptime | sed 's/.*load averages*: //')"
node test/bench.mjs --native "$ROOT/server/build/native/kozo" --out "${KOZO_BENCH_OUT:-$ROOT/workers/build/bench.json}" "$@"
