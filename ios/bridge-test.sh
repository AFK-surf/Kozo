#!/usr/bin/env bash
# The iOS bridge's Foundation half (ios/core: no UIKit) and its tests against a loopback HTTP stub of Kozo
# (ios/tests/KozoBridgeTests.m): clang + Foundation on the Mac, no simulator, a few seconds. The same cases as
# android/bridge-test.sh, and the iOS bridge's own (video reads, invite links).
#
#   ios/bridge-test.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/kozo-ios-bridge.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
for src in "$HERE"/vendor/minizip/*.c; do
  xcrun clang -O1 -mmacosx-version-min=13.0 -DNOUNCRYPT -DNOCRYPT -c "$src" -o "$OUT/$(basename "$src" .c).o"
done
xcrun clang -fobjc-arc -O1 -Wall -Wextra -Wno-unused-parameter -Werror -mmacosx-version-min=13.0 \
  -I"$HERE/core" "$HERE"/core/*.m "$HERE/tests/KozoBridgeTests.m" \
  "$OUT"/*.o -framework Foundation -framework Security -lsqlite3 -lz -o "$OUT/kozo-bridge-test"
"$OUT/kozo-bridge-test"
