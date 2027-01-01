#!/usr/bin/env bash
# Compile the Gleam server, the OTP applications it uses, the static crypto/asn1 NIFs and
# the web app into ONE native executable with the pinned beamc release.
#
#   scripts/build-server-beamc.sh          # -> server/build/native/kozo [serve|smoke|version]
#
# The executable is the whole release: no .boot, .app, .beam, NIF library, ERTS helper or
# web file sits beside it (the web app is kozo's priv directory, carried inside with
# `beamc --embed`), and it can be copied anywhere on its own. Needs gleam and
# Erlang/OTP 29 on PATH, a C compiler and OpenSSL's static libcrypto.
#
# Environment:
#   KOZO_WEB_DIR          a finished scripts/build-web.sh output to embed (default: build it
#                         into server/build/web, which needs scripts/fetch-pion.sh and fonts)
#   KOZO_TARGET           beamc target (default: this host); a cross target also needs
#   KOZO_SYSROOT          its sysroot, KOZO_LINKER, CC + KOZO_NIF_CFLAGS for the NIFs, and
#   KOZO_LIBCRYPTO        the target's libcrypto (default: the C compiler's libcrypto.a)
#   KOZO_OPENSSL_INCLUDE  the target's OpenSSL/LibreSSL headers
#   KOZO_VERSION          what `kozo version` prints, vYYYY.M.N (default: gleam.toml's version)
#   KOZO_OUT              output file (default server/build/native/kozo)
#   KOZO_ERLANG_SHIPMENT  read-only export from this run of scripts/build-release-many.sh
set -euo pipefail
# Also macOS /bin/bash 3.2: no mapfile; an empty array is expanded as ${a[@]+"${a[@]}"}.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BEAMC_HOME="${BEAMC_CACHE_DIR:-$HOME/.cache/kozo/beamc-v2026.12.31}"
export BEAMC_CACHE_DIR="$BEAMC_HOME"
# Keep absolute source paths out of the BEAM files passed to beamc.
export ERL_COMPILER_OPTIONS='[deterministic]'
WORK="$ROOT/server/build/native-work${KOZO_TARGET:+-$KOZO_TARGET}"
OUT="${KOZO_OUT:-$ROOT/server/build/native/kozo}"
link_out="$OUT"
if [ "$(uname -s)" = Darwin ] && [ -z "${KOZO_TARGET:-}" ]; then
  # Match the native bridge baseline. Apple's linker derives its ad hoc
  # identifier from the basename, so give beamc a stable output name.
  export MACOSX_DEPLOYMENT_TARGET=13.0
  link_out="$WORK/kozo"
fi
SECONDS=0
step() { echo "[build ${SECONDS}s] $*"; }

"$ROOT/scripts/fetch-beamc.sh" > /dev/null
rm -rf "$WORK"
mkdir -p "$WORK" "$(dirname "$OUT")"

# The web app, its fonts and the static NIFs build alongside the Gleam export.
web_dir="${KOZO_WEB_DIR:-}"
web_pid=""
if [ -z "$web_dir" ]; then
  web_dir="$ROOT/server/build/web"
  rm -rf "$web_dir"
  mkdir -p "$web_dir"
  ("$ROOT/scripts/fetch-pion.sh" > /dev/null && "$ROOT/scripts/fetch-fonts.sh" > /dev/null \
    && "$ROOT/scripts/build-web.sh" "$web_dir" > /dev/null) &
  web_pid=$!
fi
"$ROOT/scripts/build-static-nifs.sh" "$WORK/nifs" > /dev/null &
nifs_pid=$!
shipment="${KOZO_ERLANG_SHIPMENT:-}"
if [ -z "$shipment" ]; then
  (cd "$ROOT/server" && gleam export erlang-shipment > /dev/null)
  shipment="$ROOT/server/build/erlang-shipment"
  step "gleam export"
fi
wait "$nifs_pid"
escript "$ROOT/server/release.escript" "$shipment" "$WORK/nifs/beams" "$WORK/release"
step "release inputs"

if [ -n "$web_pid" ]; then wait "$web_pid"; fi
if [ -n "${KOZO_WEB_READY_FILE:-}" ]; then
  web_failed_file="${KOZO_WEB_READY_FILE%.ready}.failed"
  if [ ! -f "$KOZO_WEB_READY_FILE" ]; then
    step "waiting for web build ($KOZO_WEB_READY_FILE)"
    until [ -f "$KOZO_WEB_READY_FILE" ]; do
      if [ -f "$web_failed_file" ]; then
        echo "build-server-beamc: web build failed ($web_failed_file)" >&2
        exit 1
      fi
      sleep 0.2
    done
  fi
fi
[ -f "$web_dir/index.html" ] || { echo "build-server-beamc: $web_dir has no index.html" >&2; exit 1; }

libcrypto="${KOZO_LIBCRYPTO:-$(${CC:-cc} ${KOZO_NIF_CFLAGS:-} -print-file-name=libcrypto.a)}"
if [ ! -f "$libcrypto" ]; then
  echo "build-server-beamc: no libcrypto.a (got '$libcrypto'): install OpenSSL's static library or set KOZO_LIBCRYPTO" >&2
  exit 1
fi
# A distribution's libcrypto.a may be built with compression: link those libraries in too.
crypto_libs=("$libcrypto")
if [ -z "${KOZO_LIBCRYPTO:-}" ]; then
  undefined="$(nm -u "$libcrypto" 2> /dev/null || true)"
  for pair in ZSTD_:zstd deflate:z BrotliEncoder:brotlienc BrotliDecoder:brotlidec Brotli:brotlicommon \
    jent_:jitterentropy; do
    if grep -q " U ${pair%%:*}" <<< "$undefined"; then
      lib="$(${CC:-cc} ${KOZO_NIF_CFLAGS:-} -print-file-name="lib${pair#*:}.a")"
      if [ ! -f "$lib" ]; then
        echo "build-server-beamc: $libcrypto needs lib${pair#*:}.a, which is not installed" >&2
        exit 1
      fi
      crypto_libs+=("$lib")
    fi
  done
fi
link_extra=()
for lib in "${crypto_libs[@]}"; do link_extra+=(--link-extra "$lib"); done
target_args=()
if [ -n "${KOZO_TARGET:-}" ]; then target_args+=(--target "$KOZO_TARGET"); fi
if [ -n "${KOZO_SYSROOT:-}" ]; then target_args+=(--sysroot "$KOZO_SYSROOT"); fi
if [ -n "${KOZO_LINKER:-}" ]; then target_args+=(--linker "$KOZO_LINKER"); fi
inputs=()
while IFS= read -r input || [ -n "$input" ]; do inputs+=("$input"); done < "$WORK/release/inputs.txt"
"$BEAMC_HOME/bin/beamc" --emit exe --entry kozo_boot:main/1 ${target_args[@]+"${target_args[@]}"} \
  --tree-shake --keep-module "$(cat "$WORK/release/keep.txt")" \
  --embed kozo/priv="$web_dir" \
  --link-extra "$WORK/nifs/libkozo_nifs.a" \
  "${link_extra[@]}" \
  --cache-dir "${BEAMC_OBJECT_CACHE:-$ROOT/server/build/beamc-cache}" \
  -o "$link_out" "${inputs[@]}"
if [ "$link_out" != "$OUT" ]; then mv -f "$link_out" "$OUT"; fi
step "beamc"
ls -l "$OUT"
