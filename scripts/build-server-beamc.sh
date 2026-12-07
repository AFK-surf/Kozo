#!/usr/bin/env bash
# Compile the Gleam server and the OTP applications it uses into one native executable
# with the pinned beamc release.
#
#   scripts/build-server-beamc.sh     # -> server/build/native/kozo [serve|smoke|version]
#
# server/build/native is a self-contained release: the beamc-linked `kozo.exe`, the .boot
# script, the NIF libraries and .app/.beam files OTP reads at start, two ERTS helper
# programs, and no Erlang VM. Needs gleam, rebar3 and Erlang/OTP 29 on PATH to build.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BEAMC_HOME="${BEAMC_CACHE_DIR:-$HOME/.cache/kozo/beamc-v2026.12.7}"
export BEAMC_CACHE_DIR="$BEAMC_HOME"
OUT="$ROOT/server/build/native"

"$ROOT/scripts/fetch-beamc.sh"
(cd "$ROOT/server" && gleam export erlang-shipment > /dev/null)

rm -rf "$OUT"
escript "$ROOT/server/release.escript" "$ROOT/server/build/erlang-shipment" "$OUT"
preloaded="$(erl -noshell -eval 'io:put_chars(filename:join(code:lib_dir(erts), "ebin")), halt().')"

"$BEAMC_HOME/bin/beamc" --emit exe --entry init:boot/1 \
  --tree-shake --keep-boot "$OUT/releases/kozo.boot" \
  --cache-dir "${BEAMC_OBJECT_CACHE:-$ROOT/server/build/beamc-cache}" \
  -o "$OUT/kozo.exe" \
  "$preloaded"/*.beam "$OUT"/lib/*/ebin/*.beam

cat > "$OUT/kozo" <<'LAUNCHER'
#!/bin/sh
# Boot the release around kozo.exe, wherever the directory was put.
root="$(cd "$(dirname "$0")" && pwd)"
export BEAMRT_RELEASE_ROOT="$root"
exec "$root/kozo.exe" -- -root "$root" -bindir "$root/erts/bin" -boot "$root/releases/kozo" \
  -mode embedded -noshell -s kozo main -extra "$@"
LAUNCHER
chmod +x "$OUT/kozo"
ls -l "$OUT/kozo.exe"
