#!/usr/bin/env bash
# App Store Connect's API for scripts/ios-testflight.sh: a JWT of the team's API key (ES256, 20 minutes), and
#
#   scripts/ios-testflight-asc.sh preflight VERSION BUILD   the app IOS_ASC_APP_ID exists, its bundle id is IOS_BUNDLE_ID,
#                                                          build BUILD of VERSION is not uploaded yet and, unless
#                                                          IOS_TESTFLIGHT_WAIT=0, the beta group is there (and,
#                                                          for an external one, what Beta App Review asks for)
#   scripts/ios-testflight-asc.sh distribute VERSION BUILD  waits (up to IOS_TESTFLIGHT_WAIT_MINUTES, default 30) until
#                                                          App Store Connect has processed that build, then adds it to
#                                                          the beta group IOS_TESTFLIGHT_GROUP (default Internal Testers) and,
#                                                          when that is an external group, submits it to Beta App Review
#   scripts/ios-testflight-asc.sh token                    the JWT alone (scripts' own tests)
#
# Needs ASC_KEY_ID, ASC_ISSUER_ID, ASC_PRIVATE_KEY_B64 (the .p8 key, base64), IOS_ASC_APP_ID and IOS_BUNDLE_ID;
# python3 and openssl. ASC_API_BASE (default https://api.appstoreconnect.apple.com) is for the scripts' tests alone.
set -euo pipefail

for v in ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_B64 IOS_ASC_APP_ID IOS_BUNDLE_ID; do
  [ -n "${!v:-}" ] || { echo "ios-testflight-asc: $v is not set" >&2; exit 2; }
done
[[ "$ASC_KEY_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "ios-testflight-asc: ASC_KEY_ID is 10 letters and digits" >&2; exit 2; }
[[ "$ASC_ISSUER_ID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
  || { echo "ios-testflight-asc: ASC_ISSUER_ID is a UUID" >&2; exit 2; }
[[ "$IOS_ASC_APP_ID" =~ ^[0-9]+$ ]] || { echo "ios-testflight-asc: IOS_ASC_APP_ID is App Store Connect's numeric app id" >&2; exit 2; }

KEYDIR="$(mktemp -d "${TMPDIR:-/tmp}/kozo-asc.XXXXXX")"
trap 'rm -rf "$KEYDIR"' EXIT
chmod 700 "$KEYDIR"
printf '%s' "$ASC_PRIVATE_KEY_B64" | base64 -d > "$KEYDIR/key.p8" 2> /dev/null \
  || { echo "ios-testflight-asc: ASC_PRIVATE_KEY_B64 is not base64" >&2; exit 2; }
openssl pkey -in "$KEYDIR/key.p8" -noout 2> /dev/null || { echo "ios-testflight-asc: ASC_PRIVATE_KEY_B64 is not a private key" >&2; exit 2; }

# (not exec: the trap removes the key once python is done)
KEY="$KEYDIR/key.p8" python3 - "$@" <<'PY'
import base64, json, os, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

BASE = os.environ.get("ASC_API_BASE", "https://api.appstoreconnect.apple.com").rstrip("/")
APP, BUNDLE = os.environ["IOS_ASC_APP_ID"], os.environ["IOS_BUNDLE_ID"]


def fail(msg):
    print(f"ios-testflight-asc: {msg}", file=sys.stderr)
    sys.exit(1)


def b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def der_to_raw(der):
    """An ECDSA signature as openssl writes it (DER SEQUENCE of two INTEGERs) as JWS's r || s, 32 bytes each."""
    def read_len(i):
        n = der[i]
        if n < 0x80:
            return n, i + 1
        k = n & 0x7F
        return int.from_bytes(der[i + 1:i + 1 + k], "big"), i + 1 + k
    assert der[0] == 0x30
    _, i = read_len(1)
    out = b""
    for _ in range(2):
        assert der[i] == 0x02
        n, i = read_len(i + 1)
        out += der[i:i + n].lstrip(b"\x00").rjust(32, b"\x00")
        i += n
    return out


def token():
    head = {"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}
    now = int(time.time())
    body = {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"}
    signing = f"{b64url(json.dumps(head, separators=(',', ':')).encode())}.{b64url(json.dumps(body, separators=(',', ':')).encode())}"
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["KEY"]], input=signing.encode(),
                         capture_output=True, check=True).stdout
    return f"{signing}.{b64url(der_to_raw(der))}"


def api(method, path, query=None, body=None):
    url = BASE + path + ("?" + urllib.parse.urlencode(query) if query else "")
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None)
    req.add_header("Authorization", "Bearer " + token())
    if body is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw.decode(errors="replace")}


def builds(version, build, missing_ok=False):
    st, got = api("GET", "/v1/builds", {"filter[app]": APP, "filter[version]": build,
                                       "filter[preReleaseVersion.version]": version, "limit": "10"})
    if st == 404 and missing_ok:
        return None  # (a build just processed is not always there yet for every endpoint: asked again)
    if st != 200:
        fail(f"builds of app {APP}: HTTP {st} {got}")
    return got.get("data", [])


def beta_group():
    name = os.environ.get("IOS_TESTFLIGHT_GROUP", "Internal Testers")
    # (/v1/apps/{id}/betaGroups takes no filter: it answers 400)
    st, got = api("GET", "/v1/betaGroups", {"filter[app]": APP, "filter[name]": name, "limit": "5"})
    if st != 200:
        fail(f"beta groups of app {APP}: HTTP {st} {got}")
    groups = [g for g in got.get("data", []) if g.get("attributes", {}).get("name") == name]
    if not groups:
        fail(f"no beta group {name!r} in app {APP}")
    if len(groups) != 1:
        fail(f"{len(groups)} beta groups are named {name!r} in app {APP}: which one is not clear")
    return groups[0]


def external(group):
    return group["attributes"].get("isInternalGroup") is not True


def review_information():
    """What Beta App Review asks for, filled in by hand in App Store Connect: the names of what is missing, no values."""
    st, got = api("GET", f"/v1/apps/{APP}/betaAppReviewDetail")
    if st != 200:
        fail(f"the Beta App Review information of app {APP}: HTTP {st} {got}")
    review = (got.get("data") or {}).get("attributes", {})
    wanted = ["contactFirstName", "contactLastName", "contactPhone", "contactEmail"]
    if review.get("demoAccountRequired"):
        wanted += ["demoAccountName", "demoAccountPassword"]
    missing = [k for k in wanted if not review.get(k)]
    st, got = api("GET", f"/v1/apps/{APP}/betaAppLocalizations", {"limit": "200"})
    if st != 200:
        fail(f"the test information of app {APP}: HTTP {st} {got}")
    texts = got.get("data", [])
    missing += [f"{k} ({t['attributes'].get('locale')})" for t in texts for k in ("description", "feedbackEmail")
                if not t["attributes"].get(k)]
    if not texts:
        missing += ["description", "feedbackEmail"]
    if missing:
        fail(f"an external beta group needs TestFlight's test information; missing: {', '.join(missing)}")


def preflight(version, build):
    st, got = api("GET", f"/v1/apps/{APP}")
    if st != 200:
        fail(f"app {APP}: HTTP {st} (the key may not see it, or it does not exist)")
    bundle = got.get("data", {}).get("attributes", {}).get("bundleId")
    if bundle != BUNDLE:
        fail(f"app {APP} is {bundle!r}, not {BUNDLE!r}")
    if builds(version, build):
        fail(f"build {build} of {version} is uploaded already: set another KOZO_IOS_BUILD")
    if os.environ.get("IOS_TESTFLIGHT_WAIT", "1") == "1":
        # (what distribute needs is known before the upload, not after)
        if external(beta_group()):
            review_information()
    print(f"preflight: app {APP} is {BUNDLE}; build {build} of {version} is new")


def distribute(version, build):
    minutes = float(os.environ.get("IOS_TESTFLIGHT_WAIT_MINUTES", "30"))
    poll = float(os.environ.get("IOS_TESTFLIGHT_POLL_SECONDS", "30"))
    until = time.time() + minutes * 60
    while True:
        found = builds(version, build, missing_ok=True)
        state = found[0]["attributes"].get("processingState") if found else None
        if state == "VALID":
            build_id = found[0]["id"]
            break
        if state in ("FAILED", "INVALID"):
            fail(f"App Store Connect processed build {build} as {state}")
        if time.time() > until:
            fail(f"build {build} is still {state or 'not seen'} after {minutes:g} minutes")
        print(f"waiting for build {build}: {state or 'not seen yet'}", flush=True)
        time.sleep(poll)
    group = beta_group()
    name = group["attributes"]["name"]
    # (App Store Connect refuses, with a 422, to add a build to an internal group that gets every build)
    if group["attributes"].get("hasAccessToAllBuilds") is True:
        print(f"build {build} of {version} is processed and in {name!r} (the group gets every build)")
        return
    # (a build processed a moment ago may still be unknown to the group's endpoint: 404 asked again, a while)
    tries = int(os.environ.get("IOS_TESTFLIGHT_ADD_TRIES", "10"))
    for attempt in range(tries):
        st, got = api("POST", f"/v1/betaGroups/{group['id']}/relationships/builds",
                      body={"data": [{"type": "builds", "id": build_id}]})
        if st != 404 or attempt == tries - 1:
            break
        print(f"build {build} not known to {name!r} yet (404): again", flush=True)
        time.sleep(poll * (attempt + 1))
    if st not in (200, 201, 204):
        fail(f"adding build {build} to {name!r}: HTTP {st} {got}")
    if external(group):
        st, got = api("POST", "/v1/betaAppReviewSubmissions", body={"data": {
            "type": "betaAppReviewSubmissions", "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
        if st != 201:
            fail(f"build {build} is in {name!r} but not submitted to Beta App Review: HTTP {st} {got}")
        print(f"build {build} of {version} is in {name!r} and submitted to Beta App Review: its testers have it once approved")
        return
    print(f"build {build} of {version} is processed and in {name!r}")


cmd = sys.argv[1:] or ["?"]
if cmd[0] == "token" and len(cmd) == 1:
    print(token())
elif cmd[0] in ("preflight", "distribute") and len(cmd) == 3:
    (preflight if cmd[0] == "preflight" else distribute)(cmd[1], cmd[2])
else:
    fail("usage: ios-testflight-asc.sh preflight|distribute VERSION BUILD | token")
PY
