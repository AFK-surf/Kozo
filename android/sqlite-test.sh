#!/usr/bin/env bash
# Android-system test, using an explicitly selected disposable emulator.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${ANDROID_HOME:?}" "${ANDROID_SERIAL:?}" "${KOZO_ANDROID_PLATFORM:?}" "${KOZO_ANDROID_BUILD_TOOLS:?}"
SDK="${ANDROID_HOME}"
ADB=("$SDK/platform-tools/adb" -s "$ANDROID_SERIAL")
JAVAC="${JAVA_HOME:+$JAVA_HOME/bin/}javac"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/kozo-android-sqlite.XXXXXX")"
REMOTE="/data/local/tmp/$(basename "$OUT")"
cleanup() {
  "${ADB[@]}" shell rm -rf "$REMOTE" || :
  rm -rf "$OUT"
}
trap cleanup EXIT
mkdir "$OUT/classes"
SRC="$HERE/app/src/main/java/surf/afk/kozo"
"$JAVAC" -encoding UTF-8 --release 17 -classpath "$SDK/platforms/$KOZO_ANDROID_PLATFORM/android.jar" -d "$OUT/classes" \
  "$SRC/net/"*.java "$SRC/SqliteLocalStore.java" "$HERE/tests/SQLiteReplicaTest.java"
find "$OUT/classes" -name '*.class' -print > "$OUT/classpaths"
"$SDK/build-tools/$KOZO_ANDROID_BUILD_TOOLS/d8" --lib "$SDK/platforms/$KOZO_ANDROID_PLATFORM/android.jar" --min-api 35 \
  --output "$OUT/test.zip" @"$OUT/classpaths"
"${ADB[@]}" shell mkdir "$REMOTE"
"${ADB[@]}" push "$OUT/test.zip" "$REMOTE/test.zip"
for step in write verify archive quota; do
  case "$step" in
    quota|archive) folder="$step" ;;
    *) folder=store ;;
  esac
  if ! "${ADB[@]}" shell "CLASSPATH=$REMOTE/test.zip app_process -Xmx192m /system/bin surf.afk.kozo.SQLiteReplicaTest $REMOTE/$folder $step"; then
    "${ADB[@]}" logcat -b crash -d -t 30 -s AndroidRuntime '*:S' || :
    exit 1
  fi
done
