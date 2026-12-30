#!/usr/bin/env bash
# kozo-android.apk: Kozo's program (ui/packages/kozo_android: kozo_core + kozo_ui on Invar) built natively for
# arm64-v8a (phones) and x86_64 (emulators), in Invar's Android host with Kozo's bridge (android/), signed and checked.
#
#   scripts/build-android-apk.sh [OUT.apk]        # default dist/kozo-android.apk
#
# Needs an Android SDK (ANDROID_HOME or ANDROID_SDK_ROOT: build-tools, platforms;android-36, an NDK r27+), a JDK 17+
# (JAVA_HOME) and network for the pinned pionc/invar (scripts/fetch-pion.sh), Gradle's dependencies and the fonts.
#
#   KOZO_VERSION                     vYYYY.M.N (default v2026.12.2): versionName, versionCode YYYY·10000 + M·100 + N
#   KOZO_ANDROID_KEYSTORE_BASE64     a release keystore (PKCS12 or JKS), base64; with KOZO_ANDROID_KEYSTORE_PASSWORD,
#   KOZO_ANDROID_KEY_ALIAS           KOZO_ANDROID_KEY_ALIAS and KOZO_ANDROID_KEY_PASSWORD (default: the store's)
#
# Without a release keystore the APK is signed with android/kozo-selfhosted.jks, which is public (in this repository):
# every such build installs over the one before it, and none claims to be anyone's.
#
# The program is linked here, not by `pionc --emit-cdylib`: pionc's shared-library link (pinned rev) passes no
# --gc-sections, which keeps dead code referring to a generic instance it never emits (an undefined symbol that fails
# System.loadLibrary). `--emit-staticlib` + the NDK's clang with --gc-sections and -z defs (no undefined symbol can
# remain) makes a library that loads, and half the size.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/dist/kozo-android.apk}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
export KOZO_VERSION="${KOZO_VERSION:-v2026.12.2}"
SECONDS=0
step() { echo "[${SECONDS}s] $*"; }

# --- toolchains ---------------------------------------------------------------------------------------------------
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/android-sdk}}"
[ -d "$SDK" ] || { echo "build-android-apk: no Android SDK (set ANDROID_HOME)" >&2; exit 1; }
BT="$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)"
NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [ -z "$NDK" ] || [ ! -d "$NDK" ]; then NDK="$(ls -d "$SDK"/ndk/* 2>/dev/null | sort -V | tail -1)"; fi
[ -n "$NDK" ] && [ -d "$NDK" ] || { echo "build-android-apk: no NDK under $SDK/ndk (set ANDROID_NDK_HOME)" >&2; exit 1; }
LLVM="$(ls -d "$NDK"/toolchains/llvm/prebuilt/* | head -1)/bin"
export ANDROID_HOME="$SDK" ANDROID_NDK_HOME="$NDK"
if [ -n "${JAVA_HOME:-}" ]; then export PATH="$JAVA_HOME/bin:$PATH"; fi # (apksigner runs `java`)
JAVA_BIN="${JAVA_HOME:+$JAVA_HOME/bin/}java"
"$JAVA_BIN" -version > /dev/null 2>&1 || { echo "build-android-apk: no JDK (set JAVA_HOME)" >&2; exit 1; }
step "SDK $SDK, build-tools $(basename "$BT"), NDK $(basename "$NDK"), $KOZO_VERSION"

"$ROOT/scripts/fetch-pion.sh" > /dev/null
# shellcheck source=scripts/pion-env.sh
source "$ROOT/scripts/pion-env.sh"
export PION_CACHE_DIR="${PION_CACHE_DIR:-$HOME/.cache/kozo/cas}"
export KOZO_INVAR_DIR

# Pion's C runtime at the pinned rev, compiled for Android below (pionc builds a cross runtime only when it links).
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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kozo-apk.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# --- the fonts: the three presets' Latin faces (variable TTF: Android reads no WOFF2), SIL OFL 1.1 ----------------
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
mkdir -p "$FONT_CACHE" "$WORK/assets/fonts"
fonts() {
  while read -r name path sha; do
    [ -n "$name" ] || continue
    if [ ! -f "$FONT_CACHE/$name" ] || [ "$(sha256sum "$FONT_CACHE/$name" | cut -c1-64)" != "$sha" ]; then
      curl -fsSL --retry 3 -o "$FONT_CACHE/$name.part" "https://raw.githubusercontent.com/google/fonts/$FONTS_REV/ofl/$path"
      got="$(sha256sum "$FONT_CACHE/$name.part" | cut -c1-64)"
      [ "$got" = "$sha" ] || { echo "build-android-apk: $name has sha256 $got, want $sha" >&2; return 1; }
      mv "$FONT_CACHE/$name.part" "$FONT_CACHE/$name"
    fi
    cp "$FONT_CACHE/$name" "$WORK/assets/fonts/$name"
  done <<< "$FONTS"
}

# --- the program, one library an ABI ------------------------------------------------------------------------------
native() { # ABI PION_TARGET CLANG_TRIPLE
  local abi="$1" target="$2" triple="$3" dir="$WORK/native/$1"
  local cc="$LLVM/${triple}26-clang"
  mkdir -p "$dir" "$WORK/jniLibs/$abi"
  "$PIONC" build --release --locked --target "$target" --entry-symbol invar_main \
    --emit-staticlib "$dir/libkozo.a" "$ROOT/ui/packages/kozo_android" > "$dir/pionc.log" 2>&1 \
    || { cat "$dir/pionc.log" >&2; return 1; }
  "$cc" -std=c11 -O2 -fPIC -ffunction-sections -fdata-sections -fno-semantic-interposition \
    -c "$PION_RT_SRC/runtime/pion_rt.c" -o "$dir/pion_rt.o"
  "$cc" -shared -o "$dir/libinvar_android.so" \
    -Wl,--whole-archive "$dir/libkozo.a" -Wl,--no-whole-archive "$dir/pion_rt.o" \
    -Wl,--gc-sections -Wl,-z,defs -Wl,-Bsymbolic -Wl,--build-id=sha1 -Wl,-z,max-page-size=16384 \
    -lEGL -lGLESv3 -landroid -llog -ljnigraphics -ldl -lz -lm
  "$LLVM/llvm-strip" --strip-unneeded -o "$WORK/jniLibs/$abi/libinvar_android.so" "$dir/libinvar_android.so"
}

step "pionc: kozo_android for arm64-v8a and x86_64; fonts"
native arm64-v8a android_arm64 aarch64-linux-android & arm=$!
native x86_64 android_x64 x86_64-linux-android & x64=$!
fonts & fnt=$!
wait "$arm"
wait "$x64"
wait "$fnt"

# --- the APK ---------------------------------------------------------------------------------------------------------
step "gradle: assembleRelease"
(cd "$ROOT/android" && ./gradlew --no-daemon --max-workers=3 -q :app:assembleRelease \
  -Pkozo.invarDir="$KOZO_INVAR_DIR" -Pkozo.jniLibs="$WORK/jniLibs" -Pkozo.assets="$WORK/assets")
UNSIGNED="$ROOT/android/app/build/outputs/apk/release/app-release-unsigned.apk"
[ -f "$UNSIGNED" ] || { echo "build-android-apk: no $UNSIGNED" >&2; exit 1; }

step "zipalign (16 KB pages for the .so) and apksigner (v2 + v3)"
"$BT/zipalign" -f -P 16 4 "$UNSIGNED" "$WORK/aligned.apk"
if [ -n "${KOZO_ANDROID_KEYSTORE_BASE64:-}" ]; then
  printf '%s' "$KOZO_ANDROID_KEYSTORE_BASE64" | base64 -d > "$WORK/release.keystore"
  KS="$WORK/release.keystore"
  KS_PASS="${KOZO_ANDROID_KEYSTORE_PASSWORD:?set KOZO_ANDROID_KEYSTORE_PASSWORD}"
  KEY_ALIAS="${KOZO_ANDROID_KEY_ALIAS:?set KOZO_ANDROID_KEY_ALIAS}"
  KEY_PASS="${KOZO_ANDROID_KEY_PASSWORD:-$KS_PASS}"
  SIGNED_WITH="the release keystore"
else
  KS="$ROOT/android/kozo-selfhosted.jks" KS_PASS=kozo-selfhosted KEY_ALIAS=kozo KEY_PASS=kozo-selfhosted
  SIGNED_WITH="android/kozo-selfhosted.jks (public, self-hosted builds)"
fi
mkdir -p "$(dirname "$OUT")"
KS_PASS="$KS_PASS" KEY_PASS="$KEY_PASS" "$BT/apksigner" sign --ks "$KS" --ks-key-alias "$KEY_ALIAS" \
  --ks-pass env:KS_PASS --key-pass env:KEY_PASS \
  --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true \
  --out "$OUT" "$WORK/aligned.apk"
rm -f "$OUT.idsig"

# --- checked before it is handed out ---------------------------------------------------------------------------------
step "checks"
"$BT/apksigner" verify --verbose --print-certs "$OUT" 2> /dev/null | grep -E '^(Verified using|Signer #1 certificate (DN|SHA-256))'
VERIFIED="$("$BT/apksigner" verify --verbose "$OUT" 2> /dev/null)"
grep -q 'Verified using v2 scheme (APK Signature Scheme v2): true' <<< "$VERIFIED"
grep -q 'Verified using v3 scheme (APK Signature Scheme v3): true' <<< "$VERIFIED"
"$BT/zipalign" -c -P 16 4 "$OUT"
BADGING="$("$BT/aapt2" dump badging "$OUT")"
echo "$BADGING" | grep -E "^(package|minSdkVersion|targetSdkVersion|application-label|native-code|launchable-activity)"
grep -q "^package: name='surf.afk.kozo' versionCode='[0-9]*' versionName='${KOZO_VERSION#v}'" <<< "$BADGING"
grep -q "^minSdkVersion:'26'" <<< "$BADGING"
grep -q "^targetSdkVersion:'35'" <<< "$BADGING"
grep -q "^native-code: 'arm64-v8a' 'x86_64'" <<< "$BADGING"
LISTING="$(unzip -l "$OUT")"
for f in lib/arm64-v8a/libinvar_android.so lib/x86_64/libinvar_android.so classes.dex \
  assets/fonts/Inter.ttf assets/fonts/SourceSerif4.ttf assets/fonts/JetBrainsMono.ttf; do
  grep -q " $f\$" <<< "$LISTING" || { echo "build-android-apk: $f missing from the APK" >&2; exit 1; }
done
# Each library needs only the NDK's system libraries; every symbol it uses is defined there (linked -z defs).
ALLOWED=" libEGL.so libGLESv3.so libandroid.so liblog.so libjnigraphics.so libdl.so libz.so libm.so libc.so "
for abi in arm64-v8a x86_64; do
  so="$WORK/jniLibs/$abi/libinvar_android.so"
  needed="$("$LLVM/llvm-readelf" -d "$so" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' ')"
  for lib in $needed; do
    case "$ALLOWED" in *" $lib "*) ;; *) echo "build-android-apk: $abi needs $lib" >&2; exit 1 ;; esac
  done
  exported="$("$LLVM/llvm-nm" -D --defined-only "$so")"
  for sym in JNI_OnLoad invar_main Java_surf_afk_kozo_Bridge_nativeInstall; do
    grep -q " $sym\$" <<< "$exported" || { echo "build-android-apk: $abi lacks $sym" >&2; exit 1; }
  done
  printf '  %-10s %8s KB  NEEDED %s\n' "$abi" "$(( $(wc -c < "$so") / 1024 ))" "$needed"
done
printf '  %s: %s KB (%s), signed with %s, %ss\n' "$(basename "$OUT")" "$(( $(wc -c < "$OUT") / 1024 ))" \
  "$KOZO_VERSION" "$SIGNED_WITH" "$SECONDS"
