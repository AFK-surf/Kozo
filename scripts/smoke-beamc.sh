#!/usr/bin/env bash
# Run the executable built by scripts/build-server-beamc.sh and prove that HTTP, crypto,
# ssh_sftp and ssl work in it.
#
# It runs with an empty environment and a PATH without Erlang, and the engine it reports
# (/proc/self/exe) must be kozo.exe: stock `erl` can never stand in for a beamc failure.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/server/build/native"
WORK="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill -KILL "$server_pid" 2> /dev/null || true; fi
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

if [ -n "$(find "$OUT" -name 'beam.smp*')" ]; then fail "the release contains an Erlang VM"; fi

# crypto, ssh_sftp, ssl, the stateless control plane and documents over OtpSsh
"${native[@]}" timeout 60 "$OUT/kozo" smoke | tee "$WORK/smoke.log"
if [ "$(uname -s)" = Linux ] && ! grep -qxF "smoke: engine $(realpath "$OUT/kozo.exe")" "$WORK/smoke.log"; then
  fail "the checks did not run in kozo.exe"
fi
if [ "$(grep -c '^PASS ' "$WORK/smoke.log")" != 5 ]; then fail "expected 5 passing checks"; fi

# HTTP
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
"${native[@]}" KOZO_PORT="$port" KOZO_GITHUB_CLIENT_ID=smoke-cid "$OUT/kozo" serve > "$WORK/server.log" 2>&1 &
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
check "GET /api/v1/openapi.json" \
  '(lambda d: d["openapi"].startswith("3.1") and "/api/v1/system/health" in d["paths"] and "/api/v1/workspaces/{workspace_id}/doc/edit" in d["paths"])(json.loads(body))' \
  "$base/api/v1/openapi.json"
check "POST /mcp tools/list" \
  '[t["name"] for t in json.loads(body)["result"]["tools"]].count("system_health") == 1' \
  -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' "$base/mcp"

status="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$base/api/v1/auth/me")" || fail "auth.me: no answer"
if [ "$status" != 401 ]; then fail "anonymous GET /api/v1/auth/me: HTTP $status, expected 401"; fi
echo "PASS http anonymous GET /api/v1/auth/me is 401"
check "GET /api/v1/auth/providers" \
  'json.loads(body) == {"providers": [{"id": "github", "label": "GitHub", "login_url": "/auth/github"}]}' \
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
status="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' -X PUT --data-binary 'x' "$base/api/v1/workspaces/ws_NONE/assets")" || fail "upload: no answer"
if [ "$status" != 401 ]; then fail "anonymous PUT assets: HTTP $status, expected 401"; fi
echo "PASS http anonymous asset upload is 401"
# Stateless: the only state is the instance storage (default local://$HOME/.kozo).
if [ ! -s "$WORK/.kozo/.kozo/signing_key.json" ]; then fail "no signing key in the instance storage"; fi
echo "PASS storage signing key created in KOZO_STORAGE"

kill -TERM "$server_pid"
for _ in $(seq 1 50); do
  if ! kill -0 "$server_pid" 2> /dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$server_pid" 2> /dev/null; then fail "the server ignored SIGTERM for 5 s"; fi
if wait "$server_pid"; then server_pid=""; else fail "SIGTERM exit status $?"; fi
echo "PASS http SIGTERM stops the server with status 0"
