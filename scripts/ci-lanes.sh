#!/usr/bin/env bash
# The three CI lanes, in parallel on one runner, fail-fast:
#
#   server: gleam format, build, test; the single-file executable (beamc, static crypto NIFs,
#           the ui lane's web build embedded); its smoke + end-to-end walk alone in an empty dir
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
#   bash scripts/ci-lanes.sh server|workers|ui    # one
#   bash scripts/ci-lanes.sh --self-test
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANE_DIR="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/kozo-ci-lanes-$$"

step() { echo "[${SECONDS}s] $*"; "$@"; }

server_lane() {
  cd "$ROOT"
  step scripts/fetch-beamc.sh &
  local beamc=$!
  step scripts/fetch-otp-src.sh &
  local otp_src=$!
  cd server
  step gleam format --check src test
  step gleam build --warnings-as-errors
  step gleam test
  wait "$beamc"
  wait "$otp_src"
  cd "$ROOT"
  # With both lanes, let build-server-beamc.sh run gleam export, static NIFs and
  # release inputs right away, waiting for the ui lane's web build only before beamc --embed.
  if [ -n "${KOZO_LANE_WEB:-}" ]; then
    export KOZO_WEB_DIR="$KOZO_LANE_WEB"
    export KOZO_WEB_READY_FILE="$KOZO_LANE_WEB.ready"
  fi
  step scripts/build-server-beamc.sh
  step scripts/smoke-beamc.sh
}

workers_lane() {
  cd "$ROOT"
  step scripts/fetch-beamc.sh
  # wasm-ld links the reactor: the runner's LLVM has it, else lld from apt.
  if ! command -v wasm-ld > /dev/null && ! compgen -c wasm-ld- > /dev/null; then
    step sudo apt-get install -y -qq lld > /dev/null
  fi
  step scripts/build-workers.sh
  KOZO_WORKERS_BUILT=1 step scripts/smoke-workers.sh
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
  step python3 scripts/check-android-deps.py "$ROOT/android/invar/build.gradle.kts" "$INVAR_ROOT/scripts/fetch-android-compile-jars.py"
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
  trap 'rc=$?; echo "$rc" > "$LANE_DIR/$LANE_NAME.rc"; echo "$LANE_NAME ${SECONDS}s rc=$rc" > "$LANE_DIR/$LANE_NAME.timing"' EXIT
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

self_test() {
  local failures=0 start elapsed
  pass_fast() { echo ok; }
  pass_slow() { sleep 1; echo ok; }
  fail_fast() { echo boom >&2; false; echo "unreachable"; }
  hang() { sleep 30; }
  fail_in_pipe() { false | cat; }
  export -f pass_fast pass_slow fail_fast hang fail_in_pipe
  check() {
    local label="$1" want="$2"
    shift 2
    local got=0
    if ( run_lanes "$@" ) > "$LANE_DIR.selftest.log" 2>&1; then got=0; else got=1; fi
    if [ "$got" = "$want" ]; then echo "PASS $label"; else echo "FAIL $label (exit $got, want $want)"; cat "$LANE_DIR.selftest.log"; failures=$((failures + 1)); fi
  }
  check "both lanes pass" 0 server pass_fast true ui pass_slow true
  check "skipped lanes pass" 0 server pass_fast false ui pass_fast false
  check "set -e inside a lane fails it" 1 server fail_fast true ui pass_fast true
  check "pipefail inside a lane fails it" 1 server pass_fast true ui fail_in_pipe true
  start=$(date +%s)
  check "first failure cancels a hanging lane" 1 server hang true ui fail_fast true
  elapsed=$(( $(date +%s) - start ))
  if [ "$elapsed" -le 10 ]; then echo "PASS fail-fast took ${elapsed}s"; else echo "FAIL fail-fast took ${elapsed}s"; failures=$((failures + 1)); fi
  if grep -q unreachable "$LANE_DIR.selftest.log"; then echo "FAIL lane continued after an error"; failures=$((failures + 1)); fi
  rm -rf "$LANE_DIR" "$LANE_DIR.selftest.log"
  echo "ci-lanes self-test: $([ "$failures" -eq 0 ] && echo ok || echo FAILED)"
  return "$failures"
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit $?
fi

export -f server_lane workers_lane ui_lane
only="${1:-}"
case "$only" in
  "" | server | workers | ui) ;;
  *) echo "usage: ci-lanes.sh [server|workers|ui|--self-test]" >&2; exit 2 ;;
esac
server=true workers=true ui=true
if [ -n "$only" ]; then
  server=false workers=false ui=false
  declare "$only=true"
fi
if [ "$server" = true ] && [ "$ui" = true ]; then export KOZO_LANE_WEB="$LANE_DIR/web"; fi
run_lanes server server_lane "$server" workers workers_lane "$workers" ui ui_lane "$ui"
