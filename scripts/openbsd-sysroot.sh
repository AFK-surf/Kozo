#!/usr/bin/env bash
# An OpenBSD 8.0 sysroot for cross-linking the single-file executable: the base and comp sets
# of one architecture (SHA-256 pinned, as AFK-surf/beamc's release workflow pins them), with
# usr/lib, usr/include and the dynamic loader. Prints the directory.
#
#   scripts/openbsd-sysroot.sh amd64|arm64    # -> ${KOZO_OPENBSD_DIR:-~/.cache/kozo/openbsd-8.0}/<arch>
set -euo pipefail

ARCH="${1:?usage: openbsd-sysroot.sh amd64|arm64}"
RELEASE=8.0
case "$ARCH" in
  amd64)
    BASE_SHA256=ec4957f6fd81756412265a6d2f394268d61927c953ef0677a8a2b7dc1cd6afd2
    COMP_SHA256=96b7bc6fbc1343383e643601a9a6bb25753cd3207add4e9a124f27dd44565b8f ;;
  arm64)
    BASE_SHA256=92cfeda3da21d14f10f0687d194a3a6ec99fbf89140f927369e37f917ca35ed9
    COMP_SHA256=7552eaf6ee6c607a3fb174e0a77efcd40aa6c62540884069cf2dffc7b8c0c10d ;;
  *) echo "openbsd-sysroot: no pinned sets for $ARCH" >&2; exit 2 ;;
esac
ROOT_DIR="${KOZO_OPENBSD_DIR:-$HOME/.cache/kozo/openbsd-$RELEASE}"
DEST="$ROOT_DIR/$ARCH"
if [ -f "$DEST/.complete" ]; then
  echo "$DEST"
  exit 0
fi

mkdir -p "$ROOT_DIR"
tmp="$(mktemp -d "$ROOT_DIR/.sysroot.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
sets="${KOZO_OPENBSD_SETS:-$tmp}" # a directory already holding <arch>-base80.tgz / -comp80.tgz
for set in base comp; do
  file="$sets/$ARCH-${set}${RELEASE/./}.tgz"
  if [ ! -f "$file" ]; then
    file="$tmp/$ARCH-${set}.tgz"
    curl --fail --silent --show-error --location --retry 5 --retry-all-errors --connect-timeout 10 \
      -o "$file" "https://cdn.openbsd.org/pub/OpenBSD/$RELEASE/$ARCH/${set}${RELEASE/./}.tgz"
  fi
  want="$([ "$set" = base ] && echo "$BASE_SHA256" || echo "$COMP_SHA256")"
  got="$(sha256sum "$file" | cut -c1-64)"
  if [ "$got" != "$want" ]; then
    echo "openbsd-sysroot: $ARCH ${set}${RELEASE/./}.tgz has sha256 $got, want $want" >&2
    exit 1
  fi
  mkdir -p "$tmp/root"
  if [ "$set" = base ]; then
    tar -xzf "$file" -C "$tmp/root" ./usr/lib ./usr/libexec/ld.so
  else
    tar -xzf "$file" -C "$tmp/root" ./usr/lib ./usr/include
  fi
done
# OpenBSD installs versioned DSOs only: -lc, -lm, -lpthread need their unversioned names.
for lib in $(printf '%s\n' "$tmp"/root/usr/lib/lib*.so.[0-9]* | sort -V); do
  base="$(basename "$lib")"
  ln -sf "$base" "$tmp/root/usr/lib/${base%%.so.*}.so"
done
touch "$tmp/root/.complete"
rm -rf "$DEST"
mv "$tmp/root" "$DEST"
echo "$DEST"
