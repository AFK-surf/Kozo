#!/usr/bin/env bash
# Install the UI toolchain at the revisions AGENTS.md pins: pionc (bootstrapped from its
# seed, about 30 s the first time) and an invar checkout for the `invar` CLI and web host.
#
#   scripts/fetch-pion.sh      # -> ${KOZO_PION_DIR:-~/.cache/kozo/pion-<rev>}
#                              #    ${KOZO_INVAR_DIR:-~/.cache/kozo/invar-<rev>}
#   source scripts/pion-env.sh # -> PIONC, PION_QBE, PION_RT_LIB, PION_WASM_RT, INVAR_ROOT
set -euo pipefail

# shellcheck source=scripts/pion-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/pion-env.sh"

checkout() { # REPO REV DIR
  git init -q "$3"
  git -C "$3" fetch -q --depth 1 "https://github.com/AFK-surf/$1.git" "$2"
  git -C "$3" checkout -q --detach FETCH_HEAD
}

# Each install is built beside its destination and moved into place complete.
staging() { mkdir -p "$(dirname "$1")" && mktemp -d "$(dirname "$1")/.fetch.XXXXXX"; }
tmp_pion="" tmp_invar="" invar_pid=""
cleanup() {
  if [ -n "$invar_pid" ]; then
    kill -TERM "$invar_pid" 2>/dev/null || true
    wait "$invar_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp_pion" "$tmp_invar"
}
trap cleanup EXIT

if [ ! -f "$INVAR_ROOT/scripts/invar" ]; then
  tmp_invar="$(staging "$KOZO_INVAR_DIR")"
  (
    checkout invar "$INVAR_REV" "$tmp_invar"
    rm -rf "$KOZO_INVAR_DIR"
    mv "$tmp_invar" "$KOZO_INVAR_DIR"
  ) &
  invar_pid=$!
fi

if [ ! -x "$PIONC" ]; then
  tmp_pion="$(staging "$KOZO_PION_DIR")"
  checkout pion "$PION_REV" "$tmp_pion/src"
  sh "$tmp_pion/src/scripts/build-release.sh" > "$tmp_pion/build.log" 2>&1 || {
    tail -40 "$tmp_pion/build.log" >&2
    exit 1
  }
  mkdir -p "$tmp_pion/dist/out" "$tmp_pion/dist/runtime"
  cp "$tmp_pion/src/out/pionc_release" "$tmp_pion/dist/out/pionc2"
  cp "$tmp_pion/src/out/qbe" "$tmp_pion/src/out/libpionrt.a" "$tmp_pion/dist/out/"
  cp "$tmp_pion"/src/runtime/pion_wasm_rt*.mjs "$tmp_pion/dist/runtime/"
  rm -rf "$KOZO_PION_DIR"
  mv "$tmp_pion/dist" "$KOZO_PION_DIR"
fi
"$PIONC" --version

if [ -n "$invar_pid" ]; then
  wait "$invar_pid"
  invar_pid=""
fi
echo "invar $INVAR_REV"
