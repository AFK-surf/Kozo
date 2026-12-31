#!/usr/bin/env bash
# Copy the one file scripts/build-server-beamc.sh built ALONE into an empty directory and
# prove that HTTP, the embedded web app, crypto, ssl and zlib work in it, then run the
# end-to-end walk (scripts/e2e-single-file.py) over local:// and s3://.
#
# It runs with an empty environment and a PATH without Erlang, and the engine it reports
# (/proc/self/exe) must be that copy: stock `erl` can never stand in for a beamc failure.
#
#   scripts/smoke-beamc.sh [EXECUTABLE]     # default server/build/native/kozo
#
# KOZO_VERSION: the version it was built with (default: gleam.toml's).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILT="${1:-$ROOT/server/build/native/kozo}"
WORK="$(mktemp -d)"
ISOLATED="$WORK/kozo-isolated-test"
mkdir "$ISOLATED"
cp "$BUILT" "$ISOLATED/kozo"
EXE="$ISOLATED/kozo"
server_pid=""
owned_server() {
  [ -n "$server_pid" ] &&
    [ "$server_pid" -gt 0 ] &&
    [ "$(ps -p "$server_pid" -o ppid= -o uid= | xargs)" = "$$ $(id -u)" ]
}
cleanup() {
  if owned_server; then
    kill -KILL "$server_pid" 2> /dev/null || true
    wait "$server_pid" 2> /dev/null || true
    ps -p "$server_pid" -o pid= >&2 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "FAIL $*" >&2
  if [ -s "$WORK/server.log" ]; then cat "$WORK/server.log" >&2; fi
  exit 1
}

# An array, not a function: `fn &` would put a subshell between $! and the server.
native=(env -i HOME="$WORK" TMPDIR="$WORK" PATH=/usr/bin:/bin)

if [ "$(ls -A "$ISOLATED")" != kozo ]; then fail "the directory holds more than the executable"; fi
if grep -q 'beam\.smp' "$EXE"; then fail "the executable embeds an Erlang VM"; fi
case "$(uname -s)" in
  Linux) deps="$(ldd "$EXE" | awk '{print $1}' | sed 's/\.so.*//' | sort | tr '\n' ' ')" ;;
  Darwin) deps="$(otool -L "$EXE" | tail -n +2 | awk '{print $1}' | tr '\n' ' ')" ;;
  *) deps="" ;;
esac
echo "dynamic libraries: $deps"
case "$deps" in *crypto* | *ssl*) fail "libcrypto is not linked in: $deps" ;; esac

# What a command prints is exactly its output: 100 starts in a row, each with only the version
# on stdout and nothing on stderr (a process that loses a race while OTP boots reports there).
version="${KOZO_VERSION:-v$(sed -n 's/^version = "\(.*\)"$/\1/p' "$ROOT/server/gleam.toml")}"
echo "kozo $version" > "$WORK/version.want"
for run in $(seq 1 100); do
  (cd "$ISOLATED" && "${native[@]}" ./kozo version) > "$WORK/version.out" 2> "$WORK/version.err" \
    || fail "kozo version, run $run: exit $?: $(cat "$WORK/version.out" "$WORK/version.err")"
  if ! cmp -s "$WORK/version.want" "$WORK/version.out" || [ -s "$WORK/version.err" ]; then
    fail "kozo version, run $run: want only 'kozo $version', got stdout: $(cat "$WORK/version.out") stderr: $(cat "$WORK/version.err")"
  fi
done
echo "PASS kozo $version, 100 of 100 starts with nothing else on stdout or stderr"

# The OTP subsystems an AOT build is most likely to break: crypto, ssl, zlib
# perl's alarm is the portable `timeout` (macOS has none).
(cd "$ISOLATED" && "${native[@]}" perl -e 'alarm shift; exec @ARGV or die' 60 ./kozo smoke) | tee "$WORK/smoke.log"
if [ "$(uname -s)" = Linux ] && ! grep -qxF "smoke: engine $(realpath "$EXE")" "$WORK/smoke.log"; then
  fail "the checks did not run in the isolated executable"
fi
if [ "$(grep -c '^PASS ' "$WORK/smoke.log")" != 4 ]; then fail "expected 4 passing checks"; fi

# HTTP
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
(cd "$ISOLATED" && exec "${native[@]}" KOZO_PORT="$port" KOZO_GITHUB_CLIENT_ID=smoke-cid ./kozo serve) > "$WORK/server.log" 2>&1 &
server_pid=$!
base="http://127.0.0.1:$port"
for _ in $(seq 1 100); do
  if curl -fs -o /dev/null "$base/healthz"; then break; fi
  if ! kill -0 "$server_pid" 2> /dev/null; then fail "the server exited during start"; fi
  sleep 0.1
done

check() { # LABEL PYTHON_PREDICATE_OVER_body CURL_ARGS...
  local label="$1" predicate="$2" status
  shift 2
  status="$(curl -sS -m 10 -o "$WORK/body" -w '%{http_code}' "$@")" || fail "$label: no answer"
  if [ "$status" != 200 ]; then fail "$label: HTTP $status"; fi
  python3 -I -c '
import json, sys
body = open(sys.argv[1], encoding="utf-8").read()
sys.exit(0 if eval(sys.argv[2]) else 1)' "$WORK/body" "$predicate" \
    || fail "$label: unexpected body: $(cat "$WORK/body")"
  echo "PASS http $label"
}
check "GET /healthz" 'body == "ok"' "$base/healthz"
# Exercise a second instance of this exact build while the first is live.
# Sequential starts cannot detect wakeups lost to the other process.
(cd "$ISOLATED" && "${native[@]}" perl -e 'alarm shift; exec @ARGV or die' 60 ./kozo version) \
  > "$WORK/version.out" 2> "$WORK/version.err" || fail "kozo version alongside serve: exit $?"
if ! cmp -s "$WORK/version.want" "$WORK/version.out" || [ -s "$WORK/version.err" ]; then
  fail "unexpected version alongside serve: $(cat "$WORK/version.out" "$WORK/version.err")"
fi
echo "PASS kozo version alongside serve"
check "GET /api/v1/openapi.json" \
  '(lambda d: d["openapi"].startswith("3.1") and "/api/v1/system/health" in d["paths"] and "/api/v1/workspaces/{workspace_id}/doc/edit" in d["paths"] and "post" in d["paths"]["/api/v1/sync/workspaces"] and "post" in d["paths"]["/api/v1/sync/tokens"] and "post" not in d["paths"]["/api/v1/workspaces"] and "post" not in d["paths"]["/api/v1/tokens"])(json.loads(body))' \
  "$base/api/v1/openapi.json"
check "POST /mcp tools/list" \
  '(lambda names: all(names.count(name) == 1 for name in ("system_health", "workspace_create", "token_create")) and not {"workspace_create_sync", "token_create_sync"}.intersection(names))([t["name"] for t in json.loads(body)["result"]["tools"]])' \
  -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' "$base/mcp"

# HEAD answers what GET does, without the body.
for path in / /api/v1/openapi.json; do
  length="$(curl -sS -m 10 "$base$path" | wc -c | tr -d ' ')"
  got="$(curl -sS -m 10 -I "$base$path" | tr -d '\r' | awk 'NR == 1 { s = $2 } tolower($1) == "content-length:" { l = $2 } END { print s, l }')"
  if [ "$got" != "200 $length" ]; then fail "HEAD $path: $got, expected 200 $length"; fi
  echo "PASS http HEAD $path: 200 and the GET's length, no body"
done

status="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$base/api/v1/auth/me")" || fail "auth.me: no answer"
if [ "$status" != 401 ]; then fail "anonymous GET /api/v1/auth/me: HTTP $status, expected 401"; fi
echo "PASS http anonymous GET /api/v1/auth/me is 401"
check "GET /api/v1/auth/providers" \
  'json.loads(body) == {"providers": [{"id": "github", "label": "GitHub", "kind": "oauth", "login_url": "/auth/github"}]}' \
  "$base/api/v1/auth/providers"
location="$(curl -sS -m 10 -o /dev/null -w '%{http_code} %{redirect_url}' "$base/auth/github")" || fail "/auth/github: no answer"
case "$location" in
  "303 https://github.com/login/oauth/authorize?"*state=*) echo "PASS http GET /auth/github redirects with a state" ;;
  *) fail "GET /auth/github: $location" ;;
esac
status="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$base/auth/nope")" || fail "/auth/nope: no answer"
if [ "$status" != 404 ]; then fail "GET /auth/nope: HTTP $status, expected 404"; fi
echo "PASS http unknown sign-in provider is 404"
# The streamed routes are answered on the connection itself, outside the op table.
status="$(curl -sS -m 10 -o "$WORK/body" -w '%{http_code}' "$base/s/no-such-share-token-0000000000000")" || fail "share: no answer"
if [ "$status" != 404 ] || ! grep -q "no longer shared" "$WORK/body"; then fail "GET /s/<unknown>: HTTP $status"; fi
echo "PASS http unknown share is the 404 page"
status="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' -X PUT --data-binary 'x' "$base/api/v1/workspaces/ws_NONE/stages/fixture/parts/0")" || fail "upload: no answer"
if [ "$status" != 401 ]; then fail "anonymous PUT assets: HTTP $status, expected 401"; fi
echo "PASS http anonymous asset upload is 401"
# Stateless: the only state is the instance storage (default local://$HOME/.kozo).
if [ ! -s "$WORK/.kozo/.kozo/signing_key.json" ]; then fail "no signing key in the instance storage"; fi
echo "PASS storage signing key created in KOZO_STORAGE"

if ! owned_server; then fail "the server process could not be verified"; fi
kill -TERM "$server_pid"
for _ in $(seq 1 50); do
  if ! kill -0 "$server_pid" 2> /dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$server_pid" 2> /dev/null; then fail "the server ignored SIGTERM for 5 s"; fi
if wait "$server_pid"; then server_pid=""; else fail "SIGTERM exit status $?"; fi
echo "PASS http SIGTERM stops the server with status 0"
if [ "$(ls -A "$ISOLATED")" != kozo ]; then fail "the server wrote beside itself: $(ls -A "$ISOLATED")"; fi

# The whole walk, from another empty directory: web app and fonts, sign-in, documents,
# staged media with Range, a share, a PAT and MCP, over local:// and s3://.
python3 -I "$ROOT/scripts/e2e-single-file.py" "$EXE"
