#!/usr/bin/env bash
# Kozo for iPhone and iPad to TestFlight: the device app (scripts/build-ios-app.sh --sdk iphoneos), signed for
# distribution with the team's certificate and App Store provisioning profile in a keychain of its own, checked,
# packed as Kozo.ipa and uploaded to App Store Connect; then, unless IOS_TESTFLIGHT_WAIT=0, waited for and added to
# the beta group IOS_TESTFLIGHT_GROUP (default Internal Testers). Run by .github/workflows/ios-testflight.yml.
#
#   scripts/ios-testflight.sh [--app Kozo.app] [--out DIR] [--dry-run]
#
#   --app      a Kozo.app built already (default: built here, --sdk iphoneos)
#   --out      where Kozo.ipa is left (default dist/ios-testflight)
#   --dry-run  everything but App Store Connect: checked, signed, verified and packed, not uploaded
#              (ios/testflight-script-test.sh)
#
# Settings: IOS_TEAM_ID (10 characters), IOS_BUNDLE_ID (default surf.afk.kozo), IOS_ASC_APP_ID (numeric),
# KOZO_VERSION (vYYYY.M.N), KOZO_IOS_BUILD (the build number: new for every upload). Secrets:
#   IOS_DISTRIBUTION_P12_B64, IOS_DISTRIBUTION_P12_PASSWORD   the Apple Distribution certificate and its key
#   IOS_SIGNING_SHA1                                          that certificate's SHA-1 (the identity signed with)
#   IOS_APP_PROFILE_B64                                       the App Store profile of TEAM.BUNDLE_ID
#   ASC_KEY_ID, ASC_ISSUER_ID, ASC_PRIVATE_KEY_B64            an App Store Connect API key (App Manager)
#
# The profile is checked before anything is signed: the team's, for exactly TEAM.BUNDLE_ID (no wildcard), for
# distribution (get-task-allow false, beta-reports-active true), not expired, and holding the signing certificate.
# The keychain and every file made of a secret are removed whatever happens.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_IN=""
OUT="$ROOT/dist/ios-testflight"
DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP_IN="${2:?--app needs a Kozo.app}"; shift 2 ;;
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "ios-testflight: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
SECONDS=0
step() { echo "[${SECONDS}s] $*"; }
die() { echo "ios-testflight: $*" >&2; exit 1; }

# --- the settings and secrets, checked before anything is made of them ------------------------------------------
export IOS_BUNDLE_ID="${IOS_BUNDLE_ID:-surf.afk.kozo}"
NEEDED="IOS_TEAM_ID IOS_DISTRIBUTION_P12_B64 IOS_DISTRIBUTION_P12_PASSWORD IOS_SIGNING_SHA1 IOS_APP_PROFILE_B64"
[ "$DRY" = 1 ] || NEEDED="$NEEDED IOS_ASC_APP_ID ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_B64"
for v in $NEEDED; do
  [ -n "${!v:-}" ] || die "$v is not set"
done
[[ "$IOS_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die "IOS_TEAM_ID is 10 capital letters and digits"
[[ "$IOS_BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "IOS_BUNDLE_ID $IOS_BUNDLE_ID is not a bundle id"
SHA1="$(tr 'a-f' 'A-F' <<< "$IOS_SIGNING_SHA1")"
[[ "$SHA1" =~ ^[0-9A-F]{40}$ ]] || die "IOS_SIGNING_SHA1 is a certificate's SHA-1 (40 hex digits)"
if [ "$DRY" != 1 ]; then
  [[ "$IOS_ASC_APP_ID" =~ ^[0-9]+$ ]] || die "IOS_ASC_APP_ID is App Store Connect's numeric app id"
fi
export KOZO_VERSION="${KOZO_VERSION:-v2026.12.2}"
[[ "$KOZO_VERSION" =~ ^v[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}$ ]] || die "KOZO_VERSION is vYYYY.M.N, not $KOZO_VERSION"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kozo-testflight.XXXXXX")"
chmod 700 "$WORK"
KEYCHAIN="$WORK/signing.keychain-db"
cleanup() {
  security delete-keychain "$KEYCHAIN" > /dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- the profile -----------------------------------------------------------------------------------------------------
step "provisioning profile"
printf '%s' "$IOS_APP_PROFILE_B64" | base64 -d > "$WORK/profile.mobileprovision" 2> /dev/null || die "IOS_APP_PROFILE_B64 is not base64"
security cms -D -i "$WORK/profile.mobileprovision" > "$WORK/profile.plist" 2> /dev/null \
  || die "IOS_APP_PROFILE_B64 is not a provisioning profile"
python3 - "$WORK/profile.plist" "$IOS_TEAM_ID" "$IOS_BUNDLE_ID" "$SHA1" "$WORK/entitlements.plist" <<'PY'
import datetime, fnmatch, hashlib, plistlib, sys

path, team, bundle, sha1, ent_out = sys.argv[1:]
p = plistlib.load(open(path, "rb"))
errors = []
need = lambda ok, msg: ok or errors.append(msg)
need(p.get("TeamIdentifier") == [team], f"the profile is team {p.get('TeamIdentifier')}, not {team}")
ent = p.get("Entitlements", {})
app_id = ent.get("application-identifier", "")
need("*" not in app_id, f"the profile is a wildcard ({app_id}): an App Store profile names the app")
need(app_id == f"{team}.{bundle}", f"the profile is for {app_id}, not {team}.{bundle}")
need(ent.get("get-task-allow") is False, "the profile allows a debugger (get-task-allow): not a distribution profile")
need(ent.get("beta-reports-active") is True, "the profile is not for TestFlight (beta-reports-active)")
need(not p.get("ProvisionedDevices"), "the profile names devices: an ad hoc or development profile, not App Store")
need(not p.get("ProvisionsAllDevices"), "the profile provisions all devices: an enterprise profile, not App Store")
group = f"{team}.{bundle}"
allowed = ent.get("keychain-access-groups", [])
need(any(fnmatch.fnmatchcase(group, a) for a in allowed),
     f"the profile does not allow the keychain group {group} (it allows {allowed})")
exp = p.get("ExpirationDate")
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
need(isinstance(exp, datetime.datetime) and exp > now, f"the profile expired ({exp})")
certs = [hashlib.sha1(c).hexdigest().upper() for c in p.get("DeveloperCertificates", [])]
need(sha1 in certs, f"the profile does not hold the signing certificate {sha1}")
if errors:
    for e in errors:
        print(f"ios-testflight: {e}", file=sys.stderr)
    sys.exit(1)
# What the app is signed with: the least it needs, written out (never the profile's own, whose wildcards such as a
# keychain group of TEAM.* App Store Connect refuses in a signature, ITMS-90046).
plistlib.dump({"application-identifier": group, "com.apple.developer.team-identifier": team,
               "get-task-allow": False, "beta-reports-active": True, "keychain-access-groups": [group]},
              open(ent_out, "wb"))
print(f"  {p.get('Name')}: {app_id}, until {exp:%Y-%m-%d}, {len(certs)} certificate(s)")
PY

# --- the keychain: the certificate and its key, for codesign alone ------------------------------------------------
step "signing keychain"
KC_PASS="$(openssl rand -hex 24)"
printf '%s' "$IOS_DISTRIBUTION_P12_B64" | base64 -d > "$WORK/cert.p12" 2> /dev/null || die "IOS_DISTRIBUTION_P12_B64 is not base64"
security create-keychain -p "$KC_PASS" "$KEYCHAIN"
security set-keychain-settings -lut 3600 "$KEYCHAIN"
security unlock-keychain -p "$KC_PASS" "$KEYCHAIN"
security import "$WORK/cert.p12" -k "$KEYCHAIN" -P "$IOS_DISTRIBUTION_P12_PASSWORD" -T /usr/bin/codesign > /dev/null \
  || die "the certificate could not be imported (IOS_DISTRIBUTION_P12_PASSWORD?)"
rm -f "$WORK/cert.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KEYCHAIN" > /dev/null
# (a runner's codesign finds the identity and its chain through the search list: this keychain added for this run)
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  # shellcheck disable=SC2046
  security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
fi
grep -q "$SHA1" <<< "$(security find-identity -p codesigning "$KEYCHAIN")" \
  || die "the certificate's identity is not $SHA1"

# --- the app ---------------------------------------------------------------------------------------------------------
if [ -z "$APP_IN" ]; then
  step "build (iphoneos)"
  "$ROOT/scripts/build-ios-app.sh" --sdk iphoneos --out "$WORK/build"
  APP_IN="$WORK/build/Kozo.app"
fi
[ -f "$APP_IN/Info.plist" ] || die "no app at $APP_IN"
mkdir -p "$WORK/Payload"
cp -R "$APP_IN" "$WORK/Payload/Kozo.app"
APP="$WORK/Payload/Kozo.app"
BUNDLE_IN="$(plutil -extract CFBundleIdentifier raw -o - "$APP/Info.plist")"
[ "$BUNDLE_IN" = "$IOS_BUNDLE_ID" ] || die "the app is $BUNDLE_IN, not $IOS_BUNDLE_ID (build it with IOS_BUNDLE_ID set)"
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Info.plist")"
BUILD="$(plutil -extract CFBundleVersion raw -o - "$APP/Info.plist")"
step "Kozo $VERSION ($BUILD), $IOS_BUNDLE_ID"

if [ "$DRY" != 1 ]; then
  step "App Store Connect preflight"
  "$ROOT/scripts/ios-testflight-asc.sh" preflight "$VERSION" "$BUILD"
fi

step "codesign"
cp "$WORK/profile.mobileprovision" "$APP/embedded.mobileprovision"
# (Apple's timestamp server, for what is uploaded; a dry run, or the scripts' own tests with IOS_CODESIGN_TIMESTAMP=none,
# sign offline)
TIMESTAMP=--timestamp
if [ "$DRY" = 1 ] || [ "${IOS_CODESIGN_TIMESTAMP:-}" = none ]; then TIMESTAMP=--timestamp=none; fi
codesign --force --sign "$SHA1" --keychain "$KEYCHAIN" --entitlements "$WORK/entitlements.plist" "$TIMESTAMP" \
  --generate-entitlement-der "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --entitlements - --xml "$APP" 2> /dev/null > "$WORK/signed.plist"
python3 - "$WORK/signed.plist" "$IOS_TEAM_ID.$IOS_BUNDLE_ID" <<'PY'
import plistlib, sys
e = plistlib.load(open(sys.argv[1], "rb"))
def values(v):
    if isinstance(v, dict):
        for x in v.values():
            yield from values(x)
    elif isinstance(v, list):
        for x in v:
            yield from values(x)
    else:
        yield v
wild = [v for v in values(e) if isinstance(v, str) and "*" in v]
if e.get("application-identifier") != sys.argv[2] or e.get("get-task-allow") is not False \
        or e.get("keychain-access-groups") != [sys.argv[2]] or wild:
    sys.exit(f"ios-testflight: signed with the wrong entitlements: {e}")
PY

step "Kozo.ipa"
mkdir -p "$OUT"
rm -f "$OUT/Kozo.ipa"
(cd "$WORK" && ditto -c -k --norsrc --keepParent Payload "$OUT/Kozo.ipa")
grep -q " Payload/Kozo.app/embedded.mobileprovision$" <<< "$(unzip -l "$OUT/Kozo.ipa")" || die "Kozo.ipa lacks its profile"
printf '  %s: %s KB\n' "$OUT/Kozo.ipa" "$(( $(stat -f %z "$OUT/Kozo.ipa") / 1024 ))"

if [ "$DRY" = 1 ]; then
  step "dry run: not uploaded"
  exit 0
fi

step "upload (altool)"
mkdir -p "$WORK/private_keys"
printf '%s' "$ASC_PRIVATE_KEY_B64" | base64 -d > "$WORK/private_keys/AuthKey_$ASC_KEY_ID.p8"
# (altool's own words for the API key, as this Xcode's says them: --api-key / --api-issuer without --type since Xcode
# 26, --apiKey / --apiIssuer with --type ios before)
ALTOOL_HELP="$(xcrun altool --help 2>&1 || true)"
if grep -q -- "--api-key" <<< "$ALTOOL_HELP"; then
  ALTOOL_ARGS=(--upload-app -f "$OUT/Kozo.ipa" --api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID")
else
  ALTOOL_ARGS=(--upload-app --type ios -f "$OUT/Kozo.ipa" --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID")
fi
API_PRIVATE_KEYS_DIR="$WORK/private_keys" xcrun altool "${ALTOOL_ARGS[@]}" --output-format normal
rm -rf "$WORK/private_keys"

if [ "${IOS_TESTFLIGHT_WAIT:-1}" = 1 ]; then
  step "processing, then ${IOS_TESTFLIGHT_GROUP:-Internal Testers}"
  "$ROOT/scripts/ios-testflight-asc.sh" distribute "$VERSION" "$BUILD"
fi
step "done: Kozo $VERSION ($BUILD) uploaded"
