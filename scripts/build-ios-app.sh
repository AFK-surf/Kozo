#!/usr/bin/env bash
# Kozo.app for iPhone and iPad: Kozo's program (ui/packages/kozo_ios: kozo_core + kozo_ui on Invar's Metal host) built
# natively for arm64, linked with the app's Objective-C bridge (ios/core, ios/app), its fonts, icons and launch color,
# and checked. No Xcode project: pionc, clang, actool and plutil from the command line tools of an installed Xcode.
#
#   scripts/build-ios-app.sh [--sdk iphonesimulator|iphoneos] [--out DIR]
#
#   --sdk iphonesimulator   (default) an ios_sim_arm64 app signed ad hoc, for the iOS Simulator
#                           (xcrun simctl install booted DIR/Kozo.app)
#   --sdk iphoneos          an ios_arm64 app for devices with the build keys App Store Connect checks (DTXcode, DTSDKName,
#                           DTPlatformName, …), unsigned: scripts/ios-testflight.sh signs and uploads it
#   --out DIR               where Kozo.app goes (default dist/ios-<sdk>)
#
#   KOZO_VERSION            vYYYY.M.N (default v2026.12.2): CFBundleShortVersionString YYYY.M.N
#   KOZO_IOS_BUILD          CFBundleVersion (default YYYY·10000 + M·100 + N, as Android's versionCode); TestFlight
#                           needs a new one for every upload of a version
#   IOS_BUNDLE_ID           CFBundleIdentifier (default surf.afk.kozo)
#
# Needs macOS with Xcode (the iOS SDKs), Python 3 and network for the pinned pionc/invar (scripts/fetch-pion.sh) and the
# fonts (google/fonts at a pinned revision, checked by SHA-256: the same files as scripts/build-android-apk.sh's).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK=iphonesimulator
OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --sdk) SDK="${2:?--sdk needs iphonesimulator or iphoneos}"; shift 2 ;;
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "build-ios-app: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$SDK" in
  iphonesimulator) TARGET=ios_sim_arm64 TRIPLE=arm64-apple-ios17.0-simulator PLATFORM=iPhoneSimulator VTOOL_PLATFORM=IOSSIMULATOR ;;
  iphoneos) TARGET=ios_arm64 TRIPLE=arm64-apple-ios17.0 PLATFORM=iPhoneOS VTOOL_PLATFORM=IOS ;;
  *) echo "build-ios-app: --sdk is iphonesimulator or iphoneos, not $SDK" >&2; exit 2 ;;
esac
OUT="${OUT:-$ROOT/dist/ios-$SDK}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
APP="$OUT/Kozo.app"
export KOZO_VERSION="${KOZO_VERSION:-v2026.12.2}"
[[ "$KOZO_VERSION" =~ ^v([0-9]{4})\.([0-9]{1,2})\.([0-9]{1,2})$ ]] || { echo "build-ios-app: KOZO_VERSION is vYYYY.M.N, not $KOZO_VERSION" >&2; exit 2; }
SHORT_VERSION="${KOZO_VERSION#v}"
BUILD="${KOZO_IOS_BUILD:-$(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]} ))}"
[[ "$BUILD" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo "build-ios-app: KOZO_IOS_BUILD is a number (or N.N.N), not $BUILD" >&2; exit 2; }
BUNDLE_ID="${IOS_BUNDLE_ID:-surf.afk.kozo}"
[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "build-ios-app: IOS_BUNDLE_ID $BUNDLE_ID is not a bundle id" >&2; exit 2; }
SECONDS=0
step() { echo "[${SECONDS}s] $*"; }

# --- toolchains ---------------------------------------------------------------------------------------------------
[ "$(uname -s)" = Darwin ] || { echo "build-ios-app: needs macOS with Xcode" >&2; exit 1; }
SDK_PATH="$(xcrun --sdk "$SDK" --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk "$SDK" --show-sdk-version)"
CC="$(xcrun --sdk "$SDK" -f clang)"
XCODE_VERSION="$(xcodebuild -version | sed -n 's/^Xcode //p')"
XCODE_BUILD="$(xcodebuild -version | sed -n 's/^Build version //p')"
step "SDK $SDK $SDK_VERSION, Xcode $XCODE_VERSION ($XCODE_BUILD), $KOZO_VERSION ($BUILD), $BUNDLE_ID"

"$ROOT/scripts/fetch-pion.sh" > /dev/null
# shellcheck source=scripts/pion-env.sh
source "$ROOT/scripts/pion-env.sh"
export PION_CACHE_DIR="${PION_CACHE_DIR:-$HOME/.cache/kozo/cas}"

# Pion's C runtime at the pinned rev, compiled for iOS below (as scripts/build-android-apk.sh fetches it).
NATIVE_CACHE="${KOZO_NATIVE_CACHE:-$HOME/.cache/kozo}"
mkdir -p "$NATIVE_CACHE"
PION_RT_SRC="$NATIVE_CACHE/pion-rt-$PION_REV"
if [ ! -f "$PION_RT_SRC/runtime/pion_rt.c" ]; then
  step "fetching Pion's runtime source ($PION_REV)"
  tmp="$(mktemp -d "$NATIVE_CACHE/.pion-rt.XXXXXX")"
  git -C "$tmp" init -q
  git -C "$tmp" fetch -q --depth 1 --filter=blob:none https://github.com/AFK-surf/pion.git "$PION_REV"
  git -C "$tmp" sparse-checkout set --no-cone /runtime/
  git -C "$tmp" checkout -q --detach FETCH_HEAD
  rm -rf "$PION_RT_SRC"
  mv "$tmp" "$PION_RT_SRC"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kozo-ios.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The system frameworks and libraries Invar's iOS host links (its pion.toml's [link.ios]), read from the pinned
# checkout: the app links exactly what the host needs.
read -r -a LINK_IOS <<< "$(python3 - "$KOZO_INVAR_DIR/packages/host/pion.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
section = text.split("[link.ios]", 1)[1].split("\n[", 1)[0]
def strings(key):
    m = re.search(rf"^{key}\s*=\s*\[(.*?)\]", section, re.S | re.M)
    return re.findall(r'"([^"]+)"', m.group(1)) if m else []
print(" ".join([f"-framework {f}" for f in strings("frameworks")] + [f"-l{l}" for l in strings("libs")]))
PY
)"
[ "${#LINK_IOS[@]}" -gt 10 ] || { echo "build-ios-app: no [link.ios] frameworks in invar's host" >&2; exit 1; }

# --- the fonts: the three presets' Latin faces (variable TTF), SIL OFL 1.1: build-android-apk.sh's, by SHA-256 ----
FONTS_REV=4662aa00aa3cbe69de11428b65ead922c2ab9683 # google/fonts
FONTS="
Inter.ttf inter/Inter%5Bopsz,wght%5D.ttf 29160a80ff49ddcab2c97711247e08b1fab27a484a329ce8b813d820dc559031
SourceSerif4.ttf sourceserif4/SourceSerif4%5Bopsz,wght%5D.ttf 97b2d4da6e3cb494b5a1e66ae176914d852ccabef49e0c02c0df25f3e39aca0b
JetBrainsMono.ttf jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf 48715a42ec242c21e9f02692891e147d022299a52e48d5e413e1a942193ffeda
OFL-Inter.txt inter/OFL.txt 5b9321a4298cfeb6b34354164a1c3afc3db114569984c502b9b35d988fd58c57
OFL-SourceSerif4.txt sourceserif4/OFL.txt 5f94c3fd3a23131a417ab5a0c8452de57e70c3cfb9f604d88241f7065ebf9fd9
OFL-JetBrainsMono.txt jetbrainsmono/OFL.txt b2fe5e8987594e9ffd1d2ca52a2f5d73eb8335243893c5d6254b5ad69269591d
"
FONT_CACHE="$NATIVE_CACHE/android-fonts-v1"
sha256() { shasum -a 256 "$1" | cut -c1-64; }
fonts() {
  mkdir -p "$FONT_CACHE" "$WORK/fonts"
  while read -r name path sha; do
    [ -n "$name" ] || continue
    if [ ! -f "$FONT_CACHE/$name" ] || [ "$(sha256 "$FONT_CACHE/$name")" != "$sha" ]; then
      curl -fsSL --retry 3 -o "$FONT_CACHE/$name.part" "https://raw.githubusercontent.com/google/fonts/$FONTS_REV/ofl/$path"
      got="$(sha256 "$FONT_CACHE/$name.part")"
      [ "$got" = "$sha" ] || { echo "build-ios-app: $name has sha256 $got, want $sha" >&2; return 1; }
      mv "$FONT_CACHE/$name.part" "$FONT_CACHE/$name"
    fi
    cp "$FONT_CACHE/$name" "$WORK/fonts/$name"
  done <<< "$FONTS"
}

# --- the icons and the launch color: ios/Assets.xcassets, its icons drawn from docs/logo.svg (ios/tools) ----------
assets() {
  cp -R "$ROOT/ios/Assets.xcassets" "$WORK/Assets.xcassets"
  xcrun clang -fobjc-arc -O1 -Wall -Werror "$ROOT/ios/tools/make-icons.m" -framework Foundation -framework CoreGraphics \
    -framework ImageIO -framework UniformTypeIdentifiers -o "$WORK/make-icons"
  "$WORK/make-icons" "$WORK/Assets.xcassets/AppIcon.appiconset"
  mkdir -p "$WORK/car"
  xcrun actool --compile "$WORK/car" --platform "$SDK" --minimum-deployment-target 17.0 \
    --target-device iphone --target-device ipad --app-icon AppIcon --include-all-app-icons \
    --output-partial-info-plist "$WORK/assets.plist" --output-format human-readable-text --notices --warnings --errors \
    "$WORK/Assets.xcassets" > "$WORK/actool.log" 2>&1 || { cat "$WORK/actool.log" >&2; return 1; }
  python3 "$ROOT/scripts/order-ios-appearances.py" "$WORK/car/Assets.car"
  xcrun assetutil -Z "$WORK/car/Assets.car"
}

# --- the program and the bridge --------------------------------------------------------------------------------------
program() {
  "$PIONC" build --release --locked --target "$TARGET" --entry-symbol invar_main \
    --emit-staticlib "$WORK/libkozo.a" "$ROOT/ui/packages/kozo_ios" > "$WORK/pionc.log" 2>&1 \
    || { cat "$WORK/pionc.log" >&2; return 1; }
}

bridge() {
  mkdir -p "$WORK/obj"
  "$CC" -isysroot "$SDK_PATH" -target "$TRIPLE" -std=c11 -O2 -ffunction-sections -fdata-sections \
    -c "$PION_RT_SRC/runtime/pion_rt.c" -o "$WORK/obj/pion_rt.o"
  local archive_source
  for archive_source in "$ROOT"/ios/vendor/minizip/*.c; do
    "$CC" -isysroot "$SDK_PATH" -target "$TRIPLE" -O2 -DNOUNCRYPT -DNOCRYPT \
      -c "$archive_source" -o "$WORK/obj/$(basename "$archive_source" .c).o"
  done
  local src pids=()
  for src in "$ROOT"/ios/core/*.m "$ROOT"/ios/app/*.m; do
    "$CC" -isysroot "$SDK_PATH" -target "$TRIPLE" -fobjc-arc -O2 -ffunction-sections -fdata-sections \
      -Wall -Wextra -Wno-unused-parameter -Werror -I"$ROOT/ios/core" -I"$ROOT/ios/app" \
      -c "$src" -o "$WORK/obj/$(basename "$src" .m).o" &
    pids+=("$!")
  done
  local pid
  for pid in "${pids[@]}"; do wait "$pid"; done
}

step "pionc: kozo_ios for $TARGET; the bridge; fonts; icons"
program & prog=$!
bridge & brg=$!
fonts & fnt=$!
assets & ast=$!
wait "$prog"
wait "$brg"
wait "$fnt"
wait "$ast"

step "link and bundle"
rm -rf "$APP"
mkdir -p "$APP/fonts"
# The simulator reads an app's entitlements from its binary (__TEXT,__entitlements, as Xcode's simulator builds carry
# them): without an application-identifier the Keychain answers errSecMissingEntitlement. A device's come from its
# provisioning profile as it is signed (scripts/ios-testflight.sh).
SIM_ENTITLEMENTS=()
if [ "$SDK" = iphonesimulator ]; then
  cat > "$WORK/sim.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>SIMULATOR.$BUNDLE_ID</string>
  <key>keychain-access-groups</key><array><string>SIMULATOR.$BUNDLE_ID</string></array>
</dict></plist>
PLIST
  SIM_ENTITLEMENTS=(-Wl,-sectcreate,__TEXT,__entitlements,"$WORK/sim.entitlements")
fi
# Use one shared objc_msgSend stub. With the fast per-selector stubs, Apple's
# linker can swap two GOT slots for objc_msgSend even on identical inputs.
"$CC" -isysroot "$SDK_PATH" -target "$TRIPLE" -o "$WORK/Kozo" -Wl,-objc_stubs_small \
  "$WORK"/obj/*.o "$WORK/libkozo.a" "${LINK_IOS[@]}" -lsqlite3 -Wl,-dead_strip ${SIM_ENTITLEMENTS[@]+"${SIM_ENTITLEMENTS[@]}"}
xcrun strip -x -o "$APP/Kozo" "$WORK/Kozo"
cp "$WORK"/fonts/*.ttf "$WORK"/fonts/OFL-*.txt "$APP/fonts/"
cp "$WORK"/car/* "$APP/"
printf 'APPL????' > "$APP/PkgInfo"
PLIST="$APP/Info.plist"
cp "$ROOT/ios/Info.plist" "$PLIST"
/usr/libexec/PlistBuddy -c "Merge $WORK/assets.plist" "$PLIST" > /dev/null
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
plutil -replace CFBundleShortVersionString -string "$SHORT_VERSION" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD" "$PLIST"
plutil -replace CFBundleSupportedPlatforms -json "[\"$PLATFORM\"]" "$PLIST"
plutil -replace DTPlatformName -string "$SDK" "$PLIST"
plutil -replace DTPlatformVersion -string "$SDK_VERSION" "$PLIST"
plutil -replace DTSDKName -string "$SDK$SDK_VERSION" "$PLIST"
plutil -replace DTSDKBuild -string "$(xcrun --sdk "$SDK" --show-sdk-build-version)" "$PLIST"
plutil -replace DTPlatformBuild -string "$(xcrun --sdk "$SDK" --show-sdk-build-version)" "$PLIST"
# (Xcode 27.0 is 2700, 16.2.1 is 1621: two digits of major, then minor and patch)
plutil -replace DTXcode -string "$(awk -F. '{printf "%02d%d%d", $1, $2 + 0, $3 + 0}' <<< "$XCODE_VERSION")" "$PLIST"
plutil -replace DTXcodeBuild -string "$XCODE_BUILD" "$PLIST"
plutil -replace DTCompiler -string com.apple.compilers.llvm.clang.1_0 "$PLIST"
plutil -replace BuildMachineOSBuild -string "$(sw_vers -buildVersion)" "$PLIST"
plutil -convert binary1 "$PLIST"
if [ "$SDK" = iphonesimulator ]; then
  codesign --force --sign - --timestamp=none "$APP" 2> /dev/null
  SIGNED="ad hoc"
else
  SIGNED="none (scripts/ios-testflight.sh signs it)"
fi

# --- checked before it is handed out ---------------------------------------------------------------------------------
step "checks"
plutil -lint "$PLIST" > /dev/null
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion DTPlatformName DTSDKName DTXcode MinimumOSVersion; do
  printf '  %-28s %s\n' "$key" "$(plutil -extract "$key" raw -o - "$PLIST")"
done
[ "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw -o - "$PLIST")" = AppIcon ] \
  || { echo "build-ios-app: actool named no AppIcon" >&2; exit 1; }
ARCHS="$(lipo -archs "$APP/Kozo")"
[ "$ARCHS" = arm64 ] || { echo "build-ios-app: Kozo is $ARCHS, want arm64 alone" >&2; exit 1; }
grep -q "platform $VTOOL_PLATFORM" <<< "$(xcrun vtool -show-build "$APP/Kozo")" \
  || { echo "build-ios-app: Kozo is not built for $VTOOL_PLATFORM" >&2; exit 1; }
# Only the system's libraries and frameworks: nothing of this machine's, nothing to embed.
LIBS="$(otool -L "$APP/Kozo" | tail -n +2 | awk '{print $1}')"
while read -r lib; do
  case "$lib" in /System/Library/Frameworks/*|/usr/lib/*) ;; *) echo "build-ios-app: Kozo needs $lib" >&2; exit 1 ;; esac
done <<< "$LIBS"
for f in fonts/Inter.ttf fonts/SourceSerif4.ttf fonts/JetBrainsMono.ttf Assets.car Info.plist PkgInfo; do
  [ -s "$APP/$f" ] || { echo "build-ios-app: $f missing from Kozo.app" >&2; exit 1; }
done
SYMS="$(nm "$WORK/Kozo")"
for sym in _invar_main _KozoBridgeInstall _invar_host_app_calls_utf8 _mb_host_run; do
  grep -q " T $sym\$" <<< "$SYMS" || { echo "build-ios-app: Kozo lacks $sym" >&2; exit 1; }
done
if [ "$SDK" = iphonesimulator ]; then codesign --verify --deep --strict "$APP"; fi
printf '  otool -L: %s system libraries and frameworks, nothing else\n' "$(wc -l <<< "$LIBS" | tr -d ' ')"
printf '  Kozo (Mach-O, %s): %s KB; Kozo.app: %s KB; signature: %s; %ss\n' "$ARCHS" "$(( $(stat -f %z "$APP/Kozo") / 1024 ))" \
  "$(du -sk "$APP" | cut -f1)" "$SIGNED" "$SECONDS"
echo "$APP"
