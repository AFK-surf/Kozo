#!/usr/bin/env bash
# Build Kozo for Cloudflare Workers (docs/workers-deploy.md) with the pinned beamc release:
#
#   workers/build/kozo.wasm      the server as a wasm32-unknown-unknown reactor
#   workers/build/web/           the web app, served by Workers Static Assets
#   workers/build/beamc-wasm/    the release's @beamc/wasm package (the host side)
#   workers/build/report.txt     sizes and modules
#
# The reactor gets the Gleam business core (server/, through workers/'s Gleam package) and
# only what the Workers host can run: no `kernel` at all, no mist/wisp/glisten/gramps/hpack,
# ssl, inets, public_key, asn1 or crypto's .beam (the runtime has a crypto subset).
# Its inputs are those packages' modules, OTP's stdlib, erts' zlib.beam, beamc's own
# beamc_wasm_* modules and Kozo's `logger` and `error_logger` (workers/erlang/), tree-shaken from
# kozo_workers:main/0. Never builds beamc; needs gleam, OTP 29 and a `wasm-ld` (KOZO_WASM_LD, else
# `wasm-ld` or `wasm-ld-<N>` on PATH, else rustc's).
#
# Environment:
#   KOZO_WEB_DIR           a finished scripts/build-web.sh output (default: server/build/web
#                          when it has index.html, else the stand-in server/priv)
#   KOZO_VERSION           what the server reports (default: server/gleam.toml's version)
#   KOZO_WASM_MAX_MEMORY   the reactor's linear memory limit in bytes (default 96 MiB, below
#                          the Workers isolate's 128 MB with room for the JavaScript heap)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BEAMC_HOME="${BEAMC_CACHE_DIR:-$HOME/.cache/kozo/beamc-v2026.12.35}"
export BEAMC_CACHE_DIR="$BEAMC_HOME"
# Keep absolute source paths out of the BEAM files passed to beamc.
export ERL_COMPILER_OPTIONS='[deterministic]'
W="$ROOT/workers"
OUT="$W/build"
WORK="$OUT/work"
SECONDS=0
step() { echo "[workers ${SECONDS}s] $*"; }

"$ROOT/scripts/fetch-beamc.sh" > /dev/null
rm -rf "$WORK" "$OUT/kozo.wasm" "$OUT/web" "$OUT/beamc-wasm"
mkdir -p "$WORK/ebin"

# The Gleam package pins the server's own versions of every package they share.
python3 - "$ROOT/server/manifest.toml" "$W/manifest.toml" <<'PY'
import re, sys
def versions(path):
    text = open(path).read()
    return dict(re.findall(r'\{ name = "([^"]+)", version = "([^"]+)"', text))
server, workers = versions(sys.argv[1]), versions(sys.argv[2])
bad = [f"{n}: server {server[n]}, workers {workers[n]}" for n in server if n in workers and server[n] != workers[n]]
if bad:
    sys.exit("build-workers: workers/manifest.toml differs from server/manifest.toml:\n  " + "\n  ".join(bad))
PY

(cd "$W" && gleam export erlang-shipment > /dev/null)
step "gleam export"

wasm_ld="${KOZO_WASM_LD:-}"
if [ -z "$wasm_ld" ]; then
  wasm_ld="$(command -v wasm-ld || true)"
  if [ -z "$wasm_ld" ]; then
    wasm_ld="$(compgen -c wasm-ld- 2> /dev/null | sort -V | tail -n 1 || true)"
    [ -n "$wasm_ld" ] && wasm_ld="$(command -v "$wasm_ld")"
  fi
  if [ -z "$wasm_ld" ] && command -v rustc > /dev/null; then
    candidate="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin/gcc-ld/wasm-ld"
    [ -x "$candidate" ] && wasm_ld="$candidate"
  fi
fi
[ -n "$wasm_ld" ] || { echo "build-workers: no wasm-ld (install lld or set KOZO_WASM_LD)" >&2; exit 1; }

shipment="$W/build/erlang-shipment"
otp_lib="$(erl -noshell -eval 'io:format("~s", [code:lib_dir()]), halt().')"
stdlib_ebin="$(ls -d "$otp_lib"/stdlib-*/ebin | head -n 1)"
erts_ebin="$(erl -noshell -eval 'io:format("~s", [code:lib_dir(erts)]), halt().')/ebin"
erlc -o "$WORK/ebin" "$W/erlang/logger.erl" "$W/erlang/error_logger.erl"
version="${KOZO_VERSION:-v$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/server/gleam.toml")}"
case "$version" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "build-workers: bad KOZO_VERSION $version" >&2; exit 1 ;; esac
# What the server reports (kozo/version): the Workers build has no application controller.
printf -- '-module(kozo_workers_build).\n-export([version/0]).\nversion() -> <<"%s">>.\n' "$version" \
  > "$WORK/kozo_workers_build.erl"
erlc -o "$WORK/ebin" "$WORK/kozo_workers_build.erl"

inputs="$WORK/inputs.txt"
{
  for pkg in kozo_workers kozo gleam_stdlib gleam_erlang gleam_otp gleam_json gleam_http gleam_crypto envoy \
             crypto_kit utc_time redis_resp sse mcp_protocol; do
    # The local filesystem NIF's on_load would try to load a native library.
    ls "$shipment/$pkg/ebin/"*.beam | grep -v '/kozo_localfs_nif\.beam$'
  done
  ls "$BEAMC_HOME/share/beamc/wasm/erlang/ebin/"*.beam
  # stdlib's zstd loads a NIF the runtime does not have (its on_load would stop the start).
  ls "$stdlib_ebin/"*.beam | grep -v '/zstd\.beam$'
  echo "$erts_ebin/zlib.beam"
  echo "$WORK/ebin/logger.beam"
  echo "$WORK/ebin/error_logger.beam"
  echo "$WORK/ebin/kozo_workers_build.beam"
} > "$inputs"
# No kernel: so no standard_error module either, and the runtime provides its own.
if grep -q -e '/standard_error\.beam$' -e '/kernel-[^/]*/' "$inputs"; then
  echo "build-workers: a kernel module is an input (standard_error is the runtime's here)" >&2
  exit 1
fi
step "inputs: $(wc -l < "$inputs" | tr -d ' ') modules"

inputs_list=()
while IFS= read -r input || [ -n "$input" ]; do inputs_list+=("$input"); done < "$inputs"
BEAMC_WASM_MAX_MEMORY="${KOZO_WASM_MAX_MEMORY:-100663296}" \
  "$BEAMC_HOME/bin/beamc" --target wasm32-unknown-unknown --emit exe --entry kozo_workers:main/0 \
  --runtime "$BEAMC_HOME/lib/beamc/wasm32-unknown-unknown/libbeamrt.a" --linker "$wasm_ld" \
  --tree-shake --cache-dir "${BEAMC_OBJECT_CACHE:-$OUT/beamc-cache}" \
  -o "$OUT/kozo.wasm" "${inputs_list[@]}" 2>&1 | tee "$WORK/beamc.txt"
[ -f "$OUT/kozo.wasm" ] || { echo "build-workers: beamc wrote no kozo.wasm" >&2; exit 1; }
step "beamc"

web_dir="${KOZO_WEB_DIR:-}"
if [ -z "$web_dir" ]; then
  if [ -f "$ROOT/server/build/web/index.html" ]; then web_dir="$ROOT/server/build/web"; else web_dir="$ROOT/server/priv"; fi
fi
cp -R "$web_dir" "$OUT/web"
cp "$W/headers" "$OUT/web/_headers"
cp -R "$BEAMC_HOME/share/beamc/wasm/js" "$OUT/beamc-wasm"
printf '%s\n' "$version" > "$OUT/version.txt"

raw=$(wc -c < "$OUT/kozo.wasm" | tr -d ' ')
gz=$(gzip -9 -c "$OUT/kozo.wasm" | wc -c | tr -d ' ')
{
  echo "kozo.wasm $version, beamc $("$BEAMC_HOME/bin/beamc" --version | cut -d' ' -f2)"
  awk -v r="$raw" -v g="$gz" 'BEGIN { printf "size: %.2f MB uncompressed (%d bytes), %.2f MB gzip -9 (%d bytes)\n", r/1048576, r, g/1048576, g }'
  grep -E '^beamc: (tree-shook|compiled|wrote)' "$WORK/beamc.txt" || true
  grep -E '^beamc: .*crypto' "$WORK/beamc.txt" || true
  echo "web: $(find "$OUT/web" -type f | wc -l | tr -d ' ') files, $(du -sk "$OUT/web" | cut -f1) KB (Static Assets, not in the reactor)"
} > "$OUT/report.txt"
cat "$OUT/report.txt"
step "done"
