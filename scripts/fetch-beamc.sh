#!/usr/bin/env bash
# Install the pinned beamc release (compiler + runtime archives) and print its version.
# Never builds beamc from source.
#
#   scripts/fetch-beamc.sh            # -> ${BEAMC_CACHE_DIR:-~/.cache/kozo/beamc-v2026.12.25}/bin/beamc
#   scripts/fetch-beamc.sh --simulation  # the release that server/sim needs, for nothing else
#
# Both archives are checked against the release's SHA256SUMS.txt, whose own hash is pinned
# here, before anything is unpacked. An existing complete install is reused.
set -euo pipefail

VERSION=v2026.12.25
SUMS_SHA256=2a0556706841848e9bcb7c14a48f14cd42b32a9f33a0417e0252ed77fd2c349e
if [ "${1:-}" = --simulation ]; then
  # The first release with sockets, crypto and a seeded scheduler in WebAssembly.
  SIMULATION_VERSION=v2026.12.26
  VERSION="$SIMULATION_VERSION"
  SUMS_SHA256=110aa4f6df116fc58460b9b6e3c76255057cfea625323c406a9b8292cb1420ee
fi
BASE_URL="https://github.com/AFK-surf/beamc/releases/download/$VERSION"
DEST="${BEAMC_CACHE_DIR:-$HOME/.cache/kozo/beamc-$VERSION}"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform=linux-x86_64 ;;
  Linux-aarch64 | Linux-arm64) platform=linux-aarch64 ;;
  Darwin-arm64) platform=macos-aarch64 ;;
  *) echo "fetch-beamc: no beamc release for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac

# Written last, so an interrupted install is never taken for a complete one.
marker="$DEST/.installed-$platform"
if [ -f "$marker" ] && [ "$(cat "$marker")" = "$SUMS_SHA256" ]; then
  "$DEST/bin/beamc" --version
  exit 0
fi

sha256() {
  if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

verify() { # FILE EXPECTED
  local actual
  actual="$(sha256 "$1")"
  if [ "$actual" != "$2" ]; then
    echo "fetch-beamc: sha256 mismatch for $(basename "$1"): expected $2, got $actual" >&2
    exit 1
  fi
}

mkdir -p "$(dirname "$DEST")"
tmp="$(mktemp -d "$(dirname "$DEST")/.beamc-fetch.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

download() { # a stalled connection is dropped and retried
  curl --fail --silent --show-error --location --retry 5 --retry-all-errors \
    --connect-timeout 10 --speed-limit 10000 --speed-time 10 -o "$tmp/$1" "$BASE_URL/$1"
}

compiler="beamc-$VERSION-$platform.tar.gz"
runtimes="beamc-$VERSION-runtimes.tar.gz"
download SHA256SUMS.txt
verify "$tmp/SHA256SUMS.txt" "$SUMS_SHA256"
download "$compiler" & compiler_pid=$!
download "$runtimes"
wait "$compiler_pid"
for archive in "$compiler" "$runtimes"; do
  expected="$(awk -v name="$archive" '$2 == name { print $1 }' "$tmp/SHA256SUMS.txt")"
  verify "$tmp/$archive" "${expected:-missing from SHA256SUMS.txt}"
done

mkdir "$tmp/install"
tar -xzf "$tmp/$compiler" -C "$tmp/install" --strip-components 1
tar -xzf "$tmp/$runtimes" -C "$tmp/install"
"$tmp/install/bin/beamc" --version
echo "$SUMS_SHA256" > "$tmp/install/$(basename "$marker")"
rm -rf "$DEST"
mv "$tmp/install" "$DEST"
