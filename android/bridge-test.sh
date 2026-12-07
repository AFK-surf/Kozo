#!/usr/bin/env bash
# The Android bridge's pure-Java half (app/src/main/java/surf/afk/kozo/net) and its tests against a loopback HTTP stub
# of Kozo: plain javac + java (JDK 17+), no Android SDK or Gradle, a few seconds.
#
#   android/bridge-test.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/kozo-bridge.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
JAVAC="${JAVA_HOME:+$JAVA_HOME/bin/}javac"
JAVA="${JAVA_HOME:+$JAVA_HOME/bin/}java"
"$JAVAC" -nowarn -encoding UTF-8 --release 17 -d "$OUT" \
  "$HERE"/app/src/main/java/surf/afk/kozo/net/*.java "$HERE"/app/src/test/java/surf/afk/kozo/net/*.java
# -Xmx32m: a 48 MB upload passes only if it is streamed, never held whole
"$JAVA" -Xmx32m -cp "$OUT" surf.afk.kozo.net.BridgeTest
