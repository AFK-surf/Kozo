#!/usr/bin/env bash
# CI lanes run in parallel on one runner and fail fast:
#
#   server: gleam format, build, test (index_test also on a real Redis)
#   native: the single-file executable (beamc, static crypto NIFs, the ui lane's web build embedded);
#           its smoke + end-to-end walk alone in an empty dir. Enabled whenever server is enabled.
#   workers: the Workers build (scripts/build-workers.sh: Gleam export of workers/, beamc to
#           wasm32), its end-to-end smoke test in real workerd (scripts/smoke-workers.sh) and
#           the release package deployed as it ships (scripts/package-workers.sh --check)
#   ui:     pionc fmt, check, test; the folder tree's 10,000-document bench (< 20 ms); the editor's and the
#           drawer's frame budgets (scripts/check-frame-bench.py); golden corpus; kozo.js's own test (node); wasm32 web build with fonts; zero `Glass::liquid`; the Android
#           entry checked for android_arm64 and the Android bridge's pure-Java tests (android/bridge-test.sh)
#
# Each lane is a fresh `bash -euo pipefail` that writes its exit code to an rc file. The
# parent waits for whichever finishes first and on a failure kills the other's process tree.
#
#   bash scripts/ci-lanes.sh                      # all; needs gleam, rebar3, OTP 29 and node on PATH
#   bash scripts/ci-lanes.sh server|workers|ui    # one group of checks
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANE_DIR="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/kozo-ci-lanes-$$"

step() { echo "[${SECONDS}s] $*"; "$@"; }

server_lane() {
  cd "$ROOT"
  # A real Redis for index_test (KOZO_TEST_REDIS_URL): every index test runs on it, behind
  # a proxy that injects faults (server/test/kozo_redis_mock.erl).
  step real_redis kozo-ci-redis 6390 > "$LANE_DIR/redis.log" 2>&1 &
  local redis=$!
  cd server
  step gleam format --check src test
  step gleam build --warnings-as-errors
  if ! wait "$redis"; then cat "$LANE_DIR/redis.log"; return 1; fi
  echo "[${SECONDS}s] Redis ready"
  # Required: index_test fails instead of skipping its real-Redis tests, and searches there.
  export KOZO_TEST_REDIS_URL="redis://127.0.0.1:6390" KOZO_TEST_REDIS_REQUIRED=1
  step gleam test
  stop_redis kozo-ci-redis
}

native_lane() {
  cd "$ROOT"
  step scripts/fetch-otp-src.sh
  # Gleam's export writes build/prod and erlang-shipment while tests use build/dev.
  # Gleam locks the shared packages directory when resolving and downloading dependencies.
  # Wait for the UI lane's web build only when the native build is ready to embed it.
  if [ -n "${KOZO_LANE_WEB:-}" ]; then
    export KOZO_WEB_DIR="$KOZO_LANE_WEB"
    export KOZO_WEB_READY_FILE="$KOZO_LANE_WEB.ready"
  fi
  step scripts/build-server-beamc.sh
  step scripts/smoke-beamc.sh
}

# A real Redis (name, port on 127.0.0.1), nothing saved: the official `redis:8.12.2` image, pinned by digest
# (its query engine runs the full-text search too). No Docker is a failure, not a skip.
real_redis() {
  local name=$1 port=$2 password=${3:-}
  stop_redis "$name"
  timeout 60 docker run -d --rm --name "$name" -p "127.0.0.1:$port:6379" \
    redis:8.12.2@sha256:ff2d5c1a874e9405c678240a9ba675906e78947d50cd564d34bcf6ba4c6125da --save '' --appendonly no \
    ${password:+--requirepass "$password"} > /dev/null
  local reply
  for _ in $(seq 1 100); do
    if { exec 3<> "/dev/tcp/127.0.0.1/$port"; } 2> /dev/null; then
      printf 'PING\r\n' >&3
      reply=""
      if ! read -r -t 1 reply <&3; then reply=""; fi
      exec 3>&-
      # Up: PONG, or (with a password) the refusal of a PING without AUTH.
      case "${reply%$'\r'}" in "+PONG" | "-NOAUTH"*) return 0 ;; esac
    fi
    sleep 0.1
  done
  echo "no Redis answered on 127.0.0.1:$port" >&2
  return 1
}

stop_redis() {
  docker rm -f "$1" > /dev/null 2>/dev/null || true
}

workers_lane() {
  cd "$ROOT"
  # wasm-ld links the reactor: the runner's LLVM has it, else lld from apt.
  if ! command -v wasm-ld > /dev/null && ! compgen -c wasm-ld- > /dev/null; then
    step sudo apt-get install -y -qq lld > /dev/null
  fi
  # A Redis of its own (the server lane stops its one): the objects' index and events.
  # With a password: the objects' AUTH handshake runs, and a wrong one is refused.
  step real_redis kozo-ci-redis-workers 6391 kozo-ci-pw > "$LANE_DIR/redis-workers.log" 2>&1 &
  local redis=$!
  step scripts/build-workers.sh
  if ! wait "$redis"; then cat "$LANE_DIR/redis-workers.log"; return 1; fi
  KOZO_WORKERS_BUILT=1 KOZO_TEST_REDIS_URL="redis://:kozo-ci-pw@127.0.0.1:6391" KOZO_TEST_REDIS_REQUIRED=1 \
    step scripts/smoke-workers.sh
  stop_redis kozo-ci-redis-workers
  # The production entry and wrangler.toml as a release ships them (the smoke test runs the test entry).
  step scripts/package-workers.sh workers/build/kozo-workers.tar.gz
  step scripts/package-workers.sh --check workers/build/kozo-workers.tar.gz
}

ui_lane() {
  cd "$ROOT"
  if grep -rn "Glass::liquid" ui/; then
    echo "Glass::liquid outside invar: use an lg component (AGENTS.md §1.6)" >&2
    return 1
  fi
  step scripts/fetch-fonts.sh &
  local fonts=$!
  step android/bridge-test.sh > "$LANE_DIR/bridge.log" 2>&1 &
  local bridge=$!
  step scripts/fetch-pion.sh
  source scripts/pion-env.sh
  export PION_CACHE_DIR="${PION_CACHE_DIR:-$HOME/.cache/kozo/cas}"
  local pkg fmt_pids=() pid
  for pkg in kozo_core kozo_golden kozo_ui kozo_shots kozo_web kozo_android kozo_ios; do
    step "$PIONC" fmt --check "ui/packages/$pkg" &
    fmt_pids+=("$!")
  done
  for pid in "${fmt_pids[@]}"; do
    wait "$pid"
  done
  wait "$fonts"
  # Build the wasm32 web app first with uncontended CPUs so server_lane receives web.ready
  # right after gleam export/NIFs instead of waiting behind competing native builds, and so
  # kozo_web check --target wasm32 never races build-web.sh on the same package/CAS.
  if step scripts/build-web.sh "$LANE_DIR/web"; then
    touch "$LANE_DIR/web.ready"
  else
    touch "$LANE_DIR/web.failed"
    return 1
  fi
  for pkg in kozo_core kozo_golden kozo_ui kozo_shots; do
    step "$PIONC" check --locked "ui/packages/$pkg"
  done
  step "$PIONC" check --locked --target wasm32 ui/packages/kozo_web
  step "$PIONC" check --locked --target android_arm64 ui/packages/kozo_android
  step "$PIONC" check --locked --target ios_arm64 ui/packages/kozo_ios
  # The editor at 200 blocks and the drawer at 10,000 documents: the least of 5 samples of each frame bench, under its
  # budget. Its own build is most of its time: run beside the tests below (matching scripts/check-frame-bench.py's
  # parallel-with-tests calibration), checked after them.
  ("$PIONC" bench --json --iters 1 --samples 5 --filter frame ui/packages/kozo_ui > "$LANE_DIR/frame-bench.json") &
  local frames=$!
  step "$PIONC" test --locked --only-pkg ui/packages/kozo_core
  # The folder tree at 10,000 documents: one smoke sample of each bench, under 20 ms.
  echo "[${SECONDS}s] pionc bench --filter tree ui/packages/kozo_core"
  "$PIONC" bench --json --iters 1 --samples 1 --filter tree ui/packages/kozo_core > "$LANE_DIR/tree-bench.json"
  step python3 scripts/check-tree-bench.py "$LANE_DIR/tree-bench.json" 20
  step "$PIONC" test --locked --only-pkg ui/packages/kozo_ui
  echo "[${SECONDS}s] waiting for the frame bench"
  wait "$frames"
  step python3 scripts/check-frame-bench.py "$LANE_DIR/frame-bench.json"
  step "$PIONC" run ui/packages/kozo_golden -- spec/markdown-golden
  step node ui/packages/kozo_web/test/kozo_js_test.mjs
  if ! wait "$bridge"; then cat "$LANE_DIR/bridge.log"; return 1; fi
  tail -1 "$LANE_DIR/bridge.log"
}

# Terminate a process and all its descendants (children first, by parent PID).
kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do
    kill_tree "$child"
  done
  kill -TERM "$1" 2>/dev/null || true
}

lane_main() {
  SECONDS=0
  # The server lane's Redis container goes however the lane ends; TERM (a cancel) ends it through here too.
  trap 'rc=$?; if [ "$LANE_NAME" = server ]; then stop_redis kozo-ci-redis; fi; if [ "$LANE_NAME" = workers ]; then stop_redis kozo-ci-redis-workers; fi; echo "$rc" > "$LANE_DIR/$LANE_NAME.rc"; echo "$LANE_NAME ${SECONDS}s rc=$rc" > "$LANE_DIR/$LANE_NAME.timing"' EXIT
  trap 'exit 143' TERM
  "$1"
}

# run_lanes NAME FUNCTION ENABLED [NAME FUNCTION ENABLED ...]
# Every FUNCTION and everything it uses must be exported (export -f) for the lane's bash.
run_lanes() {
  export ROOT LANE_DIR
  export -f lane_main step
  rm -rf "$LANE_DIR"
  mkdir -p "$LANE_DIR"
  declare -A lane_of=()
  local name fn enabled
  while [ "$#" -gt 0 ]; do
    name="$1" fn="$2" enabled="$3"
    shift 3
    if [ "$enabled" != "true" ]; then
      echo "skipped" > "$LANE_DIR/$name.status"
      continue
    fi
    # A fresh `bash -euo pipefail` per lane: errexit can never be switched off by
    # the caller's context (an `if`, `||` or `&&` around this script or function).
    LANE_NAME="$name" bash -euo pipefail -c 'lane_main "$0"' "$fn" > "$LANE_DIR/$name.log" 2>&1 &
    lane_of[$!]="$name"
  done

  local fail=0 done_pid st rc pid
  while [ "${#lane_of[@]}" -gt 0 ]; do
    if wait -n -p done_pid "${!lane_of[@]}"; then st=0; else st=$?; fi
    name="${lane_of[$done_pid]}"
    unset "lane_of[$done_pid]"
    rc="$(cat "$LANE_DIR/$name.rc" 2>/dev/null || echo missing)"
    if [ "$st" -eq 0 ] && [ "$rc" = "0" ]; then
      echo "passed" > "$LANE_DIR/$name.status"
      continue
    fi
    echo "failed" > "$LANE_DIR/$name.status"
    echo "::error title=${name} lane failed::wait status ${st}, rc file ${rc}"
    fail=1
    for pid in "${!lane_of[@]}"; do
      echo "cancelled" > "$LANE_DIR/${lane_of[$pid]}.status"
      kill_tree "$pid"
    done
    for pid in "${!lane_of[@]}"; do
      wait "$pid" 2>/dev/null || true
    done
    lane_of=()
  done

  for f in "$LANE_DIR"/*.status; do
    name="$(basename "$f" .status)"
    echo "::group::${name} lane: $(cat "$f")"
    if [ -f "$LANE_DIR/$name.log" ]; then cat "$LANE_DIR/$name.log"; fi
    if [ -f "$LANE_DIR/$name.timing" ]; then cat "$LANE_DIR/$name.timing"; fi
    echo "::endgroup::"
  done
  return "$fail"
}

export -f server_lane native_lane workers_lane ui_lane real_redis stop_redis
only="${1:-}"
case "$only" in
  "" | server | workers | ui) ;;
  *) echo "usage: ci-lanes.sh [server|workers|ui]" >&2; exit 2 ;;
esac
server=true workers=true ui=true
if [ -n "$only" ]; then
  server=false workers=false ui=false
  declare "$only=true"
fi
if [ "$server" = true ] && [ "$ui" = true ]; then export KOZO_LANE_WEB="$LANE_DIR/web"; fi
# Install beamc once before the native and Workers builds can use the same toolchain directory.
if [ "$server" = true ] || [ "$workers" = true ]; then
  step "$ROOT/scripts/fetch-beamc.sh"
fi
run_lanes server server_lane "$server" native native_lane "$server" workers workers_lane "$workers" ui ui_lane "$ui"
