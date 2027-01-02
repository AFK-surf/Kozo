#!/usr/bin/env bash
# scripts/ios-testflight.sh and scripts/ios-testflight-asc.sh, offline: a self-signed stand-in for the team's
# distribution certificate, App Store profiles made from it (one right, and one for each thing the script must refuse),
# a stub app, a fake App Store Connect on the loopback and a fake `xcrun altool`. Nothing reaches Apple; every key
# and certificate here is made for the run and gone after it.
#
#   ios/testflight-script-test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/kozo-tf-test.XXXXXX")"
SERVER_PID=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$T"' EXIT
OSSL=/usr/bin/openssl  # (LibreSSL: PKCS#12 the Keychain imports)
[ -x "$OSSL" ] || OSSL=openssl
passed=0 failed=0
ok() { passed=$((passed + 1)); printf 'ok   %s\n' "$1"; }
bad() { failed=$((failed + 1)); printf 'FAIL %s\n' "$1"; }

TEAM=ABCDE12345
BUNDLE=surf.afk.kozo
mkdir -p "$T/tmp" "$T/bin"

# --- a stand-in distribution certificate, and profiles of it -------------------------------------------------------
"$OSSL" req -x509 -newkey rsa:2048 -nodes -days 30 -keyout "$T/key.pem" -out "$T/cert.pem" \
  -subj "/CN=Apple Distribution: Lin Example ($TEAM)/OU=$TEAM/O=Lin Example" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" 2> /dev/null
"$OSSL" pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -name "Apple Distribution: Lin Example" \
  -passout pass:p12-pass -out "$T/cert.p12"
"$OSSL" x509 -in "$T/cert.pem" -outform DER -out "$T/cert.der"
SHA1="$("$OSSL" x509 -in "$T/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
# another certificate, for a profile that does not hold the signing one
"$OSSL" req -x509 -newkey rsa:2048 -nodes -days 30 -keyout "$T/other.key" -out "$T/other.pem" -subj "/CN=Other" 2> /dev/null
"$OSSL" x509 -in "$T/other.pem" -outform DER -out "$T/other.der"

profile() { # NAME [key=value overrides as JSON]
  local over="${2:-}"
  [ -n "$over" ] || over='{}'
  python3 - "$T" "$1" "$TEAM" "$BUNDLE" "$over" <<'PY'
import datetime, json, plistlib, sys
t, name, team, bundle, over = sys.argv[1:]
over = json.loads(over)
ent = {"application-identifier": f"{team}.{bundle}", "com.apple.developer.team-identifier": team,
       "get-task-allow": False, "beta-reports-active": True, "keychain-access-groups": [f"{team}.*"]}
ent.update(over.get("ent", {}))
p = {"Name": f"Kozo App Store ({name})", "TeamIdentifier": over.get("team", [team]), "Entitlements": ent,
     "ExpirationDate": datetime.datetime.utcnow() + datetime.timedelta(days=over.get("days", 30)),
     "DeveloperCertificates": [open(f"{t}/{over.get('cert', 'cert')}.der", "rb").read()]}
if "devices" in over:
    p["ProvisionedDevices"] = over["devices"]
if over.get("all_devices"):
    p["ProvisionsAllDevices"] = True
plistlib.dump(p, open(f"{t}/{name}.plist", "wb"))
PY
  "$OSSL" smime -sign -nodetach -binary -outform DER -signer "$T/cert.pem" -inkey "$T/key.pem" \
    -in "$T/$1.plist" -out "$T/$1.mobileprovision"
}
profile good
profile team '{"team": ["ZZZZZ99999"]}'
profile wildcard '{"ent": {"application-identifier": "ABCDE12345.*"}}'
profile other_app '{"ent": {"application-identifier": "ABCDE12345.surf.afk.other"}}'
profile debug '{"ent": {"get-task-allow": true}}'
profile nobeta '{"ent": {"beta-reports-active": false}}'
profile expired '{"days": -1}'
profile adhoc '{"devices": ["00008110-000000000000001E"]}'
profile othercert '{"cert": "other"}'
profile enterprise '{"all_devices": true}'
profile nokeychain '{"ent": {"keychain-access-groups": ["ZZZZZ99999.*"]}}'

# --- a stub app: Kozo's Info.plist and an executable of the Mac's (codesign signs it as any bundle) ---------------
mkdir -p "$T/Kozo.app"
printf 'int main(void) { return 0; }\n' > "$T/main.c"
xcrun clang -o "$T/Kozo.app/Kozo" "$T/main.c"
cp "$ROOT/ios/Info.plist" "$T/Kozo.app/Info.plist"
plutil -replace CFBundleVersion -string 20261299 "$T/Kozo.app/Info.plist"

b64() { base64 < "$1" | tr -d '\n'; }
export IOS_TEAM_ID="$TEAM" IOS_BUNDLE_ID="$BUNDLE" IOS_SIGNING_SHA1="$SHA1" IOS_DISTRIBUTION_P12_PASSWORD=p12-pass
export IOS_DISTRIBUTION_P12_B64="$(b64 "$T/cert.p12")" IOS_APP_PROFILE_B64="$(b64 "$T/good.mobileprovision")"
export TMPDIR="$T/tmp"

leftovers() { [ -z "$(ls -A "$T/tmp")" ]; }

run() { # LABEL WANT(0|fail) STDERR-NEEDLE [env assignments...] -- [script args...]
  local label="$1" want="$2" needle="$3"
  shift 3
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  local rc=0
  env ${envs[@]+"${envs[@]}"} "$ROOT/scripts/ios-testflight.sh" "$@" > "$T/out.log" 2> "$T/err.log" || rc=$?
  if [ "$want" = 0 ] && [ "$rc" = 0 ] && leftovers; then
    ok "$label"
  elif [ "$want" = fail ] && [ "$rc" != 0 ] && grep -q -- "$needle" "$T/err.log" && leftovers; then
    ok "$label"
  else
    bad "$label (exit $rc; left: $(ls -A "$T/tmp" | tr '\n' ' '))"
    sed 's/^/    /' "$T/err.log" | tail -8
  fi
}

# The signed app's entitlements are the least it needs, written out: no wildcard of the profile's (its group TEAM.*).
least_entitlements() {
  codesign -d --entitlements - --xml "$1" 2> /dev/null > "$T/signed.plist" || return 1
  python3 - "$T/signed.plist" "$TEAM" "$BUNDLE" <<'PY'
import plistlib, sys
e = plistlib.load(open(sys.argv[1], "rb"))
team, bundle = sys.argv[2], sys.argv[3]
want = {"application-identifier": f"{team}.{bundle}", "com.apple.developer.team-identifier": team,
        "get-task-allow": False, "beta-reports-active": True, "keychain-access-groups": [f"{team}.{bundle}"]}
sys.exit(0 if e == want and "*" not in repr(e) else f"signed with {e}")
PY
}

# --- a dry run: checked, signed, verified, packed -----------------------------------------------------------------
run "dry run: signed with the distribution identity, its profile embedded, Kozo.ipa made, nothing left" 0 "" \
  -- --dry-run --app "$T/Kozo.app" --out "$T/out"
mkdir -p "$T/unzip"
if [ -f "$T/out/Kozo.ipa" ] && (cd "$T/unzip" && unzip -q "$T/out/Kozo.ipa") \
  && codesign --verify --deep --strict "$T/unzip/Payload/Kozo.app" 2> /dev/null \
  && grep -q "Authority=Apple Distribution: Lin Example ($TEAM)" <<< "$(codesign -dvv "$T/unzip/Payload/Kozo.app" 2>&1)" \
  && least_entitlements "$T/unzip/Payload/Kozo.app" \
  && cmp -s "$T/unzip/Payload/Kozo.app/embedded.mobileprovision" "$T/good.mobileprovision"; then
  ok "Kozo.ipa: Payload/Kozo.app verifies (--deep --strict), the least entitlements (no *), the App Store profile"
else
  bad "Kozo.ipa: Payload/Kozo.app verifies (--deep --strict), the least entitlements (no *), the App Store profile"
fi
rm -rf "$T/out" "$T/unzip"

# --- what it must refuse, each before anything is uploaded, nothing left behind ---------------------------------
run "refused: no team" fail "IOS_TEAM_ID is not set" IOS_TEAM_ID= -- --dry-run --app "$T/Kozo.app" --out "$T/out"
run "refused: a team id that is none" fail "IOS_TEAM_ID is 10" IOS_TEAM_ID=abc -- --dry-run --app "$T/Kozo.app" --out "$T/out"
run "refused: a SHA-1 that is none" fail "IOS_SIGNING_SHA1 is" IOS_SIGNING_SHA1=xyz -- --dry-run --app "$T/Kozo.app" --out "$T/out"
run "refused: no App Store Connect key for an upload" fail "ASC_KEY_ID is not set" IOS_ASC_APP_ID=1234567890 \
  -- --app "$T/Kozo.app" --out "$T/out"
for case in "team:the profile is team" "wildcard:wildcard" "other_app:not ABCDE12345.surf.afk.kozo" \
  "debug:get-task-allow" "nobeta:beta-reports-active" "expired:expired" "adhoc:names devices" \
  "othercert:does not hold the signing certificate" "enterprise:enterprise profile" \
  "nokeychain:does not allow the keychain group"; do
  name="${case%%:*}"
  run "refused: profile $name" fail "${case#*:}" IOS_APP_PROFILE_B64="$(b64 "$T/$name.mobileprovision")" \
    -- --dry-run --app "$T/Kozo.app" --out "$T/out"
done
run "refused: a profile that is not one" fail "not a provisioning profile" IOS_APP_PROFILE_B64="$(printf 'x' | base64)" \
  -- --dry-run --app "$T/Kozo.app" --out "$T/out"
run "refused: the certificate's password wrong" fail "could not be imported" IOS_DISTRIBUTION_P12_PASSWORD=nope \
  -- --dry-run --app "$T/Kozo.app" --out "$T/out"
run "refused: an app of another bundle id" fail "the app is surf.afk.kozo, not surf.afk.other" IOS_BUNDLE_ID=surf.afk.other \
  IOS_APP_PROFILE_B64="$(b64 "$T/other_app.mobileprovision")" -- --dry-run --app "$T/Kozo.app" --out "$T/out"

# --- App Store Connect, faked on the loopback -----------------------------------------------------------------------
"$OSSL" ecparam -name prime256v1 -genkey -noout -out "$T/asc.pem"
"$OSSL" pkcs8 -topk8 -nocrypt -in "$T/asc.pem" -out "$T/asc.p8"
"$OSSL" ec -in "$T/asc.pem" -pubout -out "$T/asc.pub" 2> /dev/null
cat > "$T/fake_asc.py" <<'PY'
import base64, json, os, subprocess, sys, tempfile, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

state = {"uploaded": [], "polls": 0, "added": [], "bad_tokens": 0}
pub, port_file, log = sys.argv[1], sys.argv[2], sys.argv[3]


def unb64(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def verified(tok):
    """The JWT's ES256 signature checked with the key's public half (r || s back to DER for openssl)."""
    try:
        head, body, sig = tok.split(".")
        raw = unb64(sig)
        def der_int(b):
            b = b.lstrip(b"\0")
            if b[0] & 0x80:
                b = b"\0" + b
            return b"\x02" + bytes([len(b)]) + b
        seq = der_int(raw[:32]) + der_int(raw[32:])
        der = b"\x30" + bytes([len(seq)]) + seq
        with tempfile.NamedTemporaryFile(delete=False) as f:
            f.write(der)
        ok = subprocess.run(["openssl", "dgst", "-sha256", "-verify", pub, "-signature", f.name],
                            input=f"{head}.{body}".encode(), capture_output=True).returncode == 0
        os.unlink(f.name)
        h, c = json.loads(unb64(head)), json.loads(unb64(body))
        return ok and h["alg"] == "ES256" and h["kid"] == "ABCDEF1234" and c["aud"] == "appstoreconnect-v1" \
            and c["iss"] == "11111111-2222-3333-4444-555555555555" and c["exp"] - c["iat"] <= 1200
    except Exception:
        return False


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def authed(self):
        tok = self.headers.get("Authorization", "")[7:]
        if not verified(tok):
            state["bad_tokens"] += 1
            self.send(401, {"errors": [{"status": "401"}]})
            return False
        return True

    def do_GET(self):
        if not self.authed():
            return
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/v1/apps/1234567890":
            return self.send(200, {"data": {"id": "1234567890", "attributes": {"bundleId": "surf.afk.kozo"}}})
        if u.path == "/v1/apps/555":  # (nothing filled in for Beta App Review)
            return self.send(200, {"data": {"id": "555", "attributes": {"bundleId": "surf.afk.kozo"}}})
        if u.path in ("/v1/apps/1234567890/betaAppReviewDetail", "/v1/apps/555/betaAppReviewDetail"):
            full = "555" not in u.path
            return self.send(200, {"data": {"attributes": {"contactFirstName": "Lin", "demoAccountRequired": False, **(
                {"contactLastName": "Wu", "contactPhone": "+1", "contactEmail": "lin@example.com"} if full else {})}}})
        if u.path in ("/v1/apps/1234567890/betaAppLocalizations", "/v1/apps/555/betaAppLocalizations"):
            return self.send(200, {"data": [{"attributes": {"locale": "en-US", "description": "Notes", "feedbackEmail":
                None if "555" in u.path else "lin@example.com"}}]})
        if u.path == "/v1/apps/999":
            return self.send(200, {"data": {"id": "999", "attributes": {"bundleId": "surf.afk.other"}}})
        if u.path == "/v1/builds":
            if q.get("filter[version]") == "20260001":
                return self.send(200, {"data": [{"id": "b0", "attributes": {"processingState": "VALID"}}]})
            if q.get("filter[version]") in state["uploaded"]:
                state["polls"] += 1
                st = "PROCESSING" if state["polls"] < 2 else "VALID"
                return self.send(200, {"data": [{"id": "b1", "attributes": {"processingState": st}}]})
            return self.send(200, {"data": []})
        if u.path == "/v1/apps/1234567890/betaGroups" and any(k.startswith("filter") for k in q):
            return self.send(400, {"errors": [{"code": "PARAMETER_ERROR.ILLEGAL"}]})  # (as App Store Connect)
        if u.path == "/v1/betaGroups" and q.get("filter[app]") in ("1234567890", "555"):
            name = q.get("filter[name]")
            groups = {"Internal Testers": [("g1", True)], "Public": [("g2", False)], "Twins": [("g3", True), ("g4", True)],
                      "Everyone": [("g5", True)]}
            return self.send(200, {"data": [{"id": i, "attributes": {"name": name, "isInternalGroup": internal,
                                                                     "hasAccessToAllBuilds": i == "g5"}}
                                            for i, internal in groups.get(name, [])]})
        self.send(404, {})

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(n))
        if self.path != "/uploaded" and not self.authed():
            return
        if self.path == "/v1/betaGroups/g1/relationships/builds":
            # (as App Store Connect a moment after processing: the build not known to the group yet, once)
            state["refused_once"] = state.get("refused_once", 0) + 1
            if state["refused_once"] % 2 == 1:
                open(log, "w").write(json.dumps(state))
                return self.send(404, {"errors": [{"detail": "There is no resource of type 'builds'"}]})
            state["added"] += [d["id"] for d in body["data"]]
            open(log, "w").write(json.dumps(state))
            return self.send(204, {})
        if self.path == "/v1/betaGroups/g2/relationships/builds":
            state["external"] = [d["id"] for d in body["data"]]
            return self.send(204, {})
        if self.path == "/v1/betaAppReviewSubmissions":
            asked = body["data"]["relationships"]["build"]["data"]
            ready = asked["type"] == "builds" and [asked["id"]] == state.get("external")
            return self.send(201 if ready else 422, {"data": {}})
        if self.path == "/v1/betaGroups/g5/relationships/builds":
            return self.send(422, {"errors": [{"code": "ENTITY_UNPROCESSABLE", "detail": "Cannot add internal group to a build."}]})
        if self.path == "/uploaded":  # (the fake altool says what it uploaded)
            state["uploaded"].append(body["build"])
            open(log, "w").write(json.dumps(state))
            return self.send(200, {})
        self.send(404, {})


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 "$T/fake_asc.py" "$T/asc.pub" "$T/port" "$T/asc-state.json" & SERVER_PID=$!
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
ASC="http://127.0.0.1:$(cat "$T/port")"
export ASC_API_BASE="$ASC" ASC_KEY_ID=ABCDEF1234 ASC_ISSUER_ID=11111111-2222-3333-4444-555555555555
export ASC_PRIVATE_KEY_B64="$(b64 "$T/asc.p8")" IOS_ASC_APP_ID=1234567890 IOS_TESTFLIGHT_POLL_SECONDS=0.1

asc() { # LABEL WANT NEEDLE ARGS...
  local label="$1" want="$2" needle="$3" rc=0
  shift 3
  "$ROOT/scripts/ios-testflight-asc.sh" "$@" > "$T/out.log" 2> "$T/err.log" || rc=$?
  if { [ "$want" = 0 ] && [ "$rc" = 0 ] && grep -q -- "$needle" "$T/out.log"; } \
    || { [ "$want" = fail ] && [ "$rc" != 0 ] && grep -q -- "$needle" "$T/err.log"; }; then
    if leftovers; then ok "$label"; else bad "$label (key left behind)"; fi
  else
    bad "$label (exit $rc)"
    tail -4 "$T/err.log" | sed 's/^/    /'
  fi
}
asc "asc: preflight, the app's bundle id and a new build (an ES256 JWT the fake checks)" 0 "is new" preflight 2026.12.2 20261299
IOS_ASC_APP_ID=999 asc "asc: preflight refuses an app of another bundle id" fail "is 'surf.afk.other'" preflight 2026.12.2 20261299
asc "asc: preflight refuses a build number uploaded already" fail "uploaded already" preflight 2026.12.2 20260001
IOS_TESTFLIGHT_GROUP=Nobody asc "asc: preflight refuses a beta group that is not there" fail "no beta group 'Nobody'" \
  preflight 2026.12.2 20261299
IOS_TESTFLIGHT_GROUP=Public asc "asc: preflight takes an external group whose test information is filled in" 0 "is new" \
  preflight 2026.12.2 20261299
IOS_ASC_APP_ID=555 IOS_TESTFLIGHT_GROUP=Public asc "asc: preflight names what Beta App Review lacks" fail \
  "missing: contactLastName, contactPhone, contactEmail, feedbackEmail (en-US)" preflight 2026.12.2 20261299
IOS_ASC_APP_ID=555 asc "asc: preflight asks an internal group for none of it" 0 "is new" preflight 2026.12.2 20261299
IOS_TESTFLIGHT_WAIT=0 IOS_TESTFLIGHT_GROUP=Nobody asc "asc: preflight needs no beta group for an upload alone" 0 "is new" \
  preflight 2026.12.2 20261299
IOS_TESTFLIGHT_GROUP=Nobody asc "asc: distribute refuses a beta group that is not there" fail "no beta group 'Nobody'" \
  distribute 2026.12.2 20260001
IOS_TESTFLIGHT_GROUP=Public asc "asc: distribute submits an external group's build to Beta App Review" 0 "submitted to Beta App Review" \
  distribute 2026.12.2 20260001
IOS_TESTFLIGHT_GROUP=Twins asc "asc: distribute refuses a group name that is not one group's" fail "2 beta groups" \
  distribute 2026.12.2 20260001
asc "asc: distribute adds the build after the group's 404 a moment after processing" 0 "in 'Internal Testers'" \
  distribute 2026.12.2 20260001
IOS_TESTFLIGHT_GROUP=Everyone asc "asc: distribute adds nothing to a group that gets every build" 0 "gets every build" \
  distribute 2026.12.2 20260001
ASC_KEY_ID=bad asc "asc: a key id that is none" fail "ASC_KEY_ID is 10" token
ASC_PRIVATE_KEY_B64="$(printf 'no key' | base64)" asc "asc: a private key that is none" fail "not a private key" token
curl -s --noproxy '*' -X POST -H 'Content-Type: application/json' -d '{"build":"probe"}' "$ASC/uploaded" > /dev/null
if grep -q '"bad_tokens": 0' "$T/asc-state.json"; then
  ok "asc: every token the fake was sent verified with the key's public half"
else
  bad "asc: every token the fake was sent verified with the key's public half"
fi

# --- the whole upload: preflight, signed, packed, uploaded (a fake altool), processed, in Internal Testers --------
cat > "$T/bin/xcrun" <<SH
#!/usr/bin/env bash
if [ "\$1" = altool ] && [ "\$2" = --help ]; then
  # (this Xcode's altool, or an older one's: the words for the API key differ)
  if [ "\$FAKE_ALTOOL" = old ]; then echo "  --apiKey <api_key> --apiIssuer <issuer_id>  -t, --type {ios}"; else echo "  --api-key <string>  --api-issuer <id>"; fi
  exit 0
fi
if [ "\$1" = altool ]; then
  args="\$*"
  if [ "\$FAKE_ALTOOL" = old ]; then want="--upload-app --type ios -f *\\/Kozo.ipa --apiKey ABCDEF1234 --apiIssuer 11111111-2222-3333-4444-555555555555 --output-format normal"
  else want="--upload-app -f *\\/Kozo.ipa --api-key ABCDEF1234 --api-issuer 11111111-2222-3333-4444-555555555555 --output-format normal"; fi
  [[ "\$args" == altool\ \$want ]] || { echo "altool: \$args" >&2; exit 9; }
  [ -s "\$API_PRIVATE_KEYS_DIR/AuthKey_ABCDEF1234.p8" ] || { echo "altool: no key" >&2; exit 9; }
  ipa="\$(sed 's/.* -f \\([^ ]*\\) .*/\\1/' <<< "\$args")"
  build="\$(unzip -p "\$ipa" Payload/Kozo.app/Info.plist | plutil -extract CFBundleVersion raw -o - -)"
  curl -s --noproxy '*' -X POST -H 'Content-Type: application/json' -d "{\\"build\\":\\"\$build\\"}" "$ASC/uploaded" > /dev/null
  echo "No errors uploading \$build"
  exit 0
fi
exec /usr/bin/xcrun "\$@"
SH
chmod +x "$T/bin/xcrun"
for form in new old; do
  build=$([ "$form" = new ] && echo 20261299 || echo 20261298)
  plutil -replace CFBundleVersion -string "$build" "$T/Kozo.app/Info.plist"
  run "upload ($form altool): preflight, signed, Kozo.ipa uploaded with the API key, processed, in Internal Testers" 0 "" \
    PATH="$T/bin:$PATH" IOS_CODESIGN_TIMESTAMP=none FAKE_ALTOOL="$form" -- --app "$T/Kozo.app" --out "$T/out"
  if grep -q "No errors uploading $build" "$T/out.log" && grep -q "\"$build\"" "$T/asc-state.json"; then
    ok "upload ($form altool): build $build uploaded with that altool's own arguments"
  else
    bad "upload ($form altool): build $build uploaded with that altool's own arguments ($(cat "$T/asc-state.json"))"
  fi
done
if grep -q '"added": \["b0", "b1", "b1"\]' "$T/asc-state.json"; then
  ok "upload: the builds App Store Connect processed are the ones added to Internal Testers"
else
  bad "upload: the builds App Store Connect processed are the ones added to Internal Testers ($(cat "$T/asc-state.json"))"
fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
