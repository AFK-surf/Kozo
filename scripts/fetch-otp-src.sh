#!/usr/bin/env bash
# The parts of the pinned OTP source the single-file executable builds from: the crypto and
# asn1 NIF sources (linked in statically), their Erlang modules and kernel's. Fetched once, checked
# against a pinned SHA-256, and kept unpacked; prints the directory.
#
#   scripts/fetch-otp-src.sh      # -> ${KOZO_OTP_SRC_DIR:-~/.cache/kozo/otp-src-29.1.2}
set -euo pipefail

VERSION=29.1.2
SHA256=c79966661e35fe4aff8ec003db63682e3b33b10b672220d51bf93c0a9244b049
DEST="${KOZO_OTP_SRC_DIR:-$HOME/.cache/kozo/otp-src-$VERSION}"
PARTS=(lib/crypto/c_src lib/crypto/src lib/asn1/c_src lib/asn1/src lib/kernel/src)

# The marker names what was unpacked: a directory from before a part was added is refetched.
if [ -f "$DEST/.complete" ] && [ "$(cat "$DEST/.complete")" = "${PARTS[*]}" ]; then
  echo "$DEST"
  exit 0
fi

mkdir -p "$(dirname "$DEST")"
tmp="$(mktemp -d "$(dirname "$DEST")/.otp-src.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
curl --fail --silent --show-error --location --retry 5 --retry-all-errors --connect-timeout 10 \
  -o "$tmp/otp.tar.gz" "https://github.com/erlang/otp/releases/download/OTP-$VERSION/otp_src_$VERSION.tar.gz"
if command -v sha256sum > /dev/null; then
  got="$(sha256sum "$tmp/otp.tar.gz" | cut -c1-64)"
else
  got="$(shasum -a 256 "$tmp/otp.tar.gz" | cut -c1-64)"
fi
if [ "$got" != "$SHA256" ]; then
  echo "fetch-otp-src: otp_src_$VERSION.tar.gz has sha256 $got, want $SHA256" >&2
  exit 1
fi
mkdir "$tmp/src"
tar -xzf "$tmp/otp.tar.gz" -C "$tmp/src" --strip-components 1 "${PARTS[@]/#/otp_src_$VERSION/}"
echo "${PARTS[*]}" > "$tmp/src/.complete"
rm -rf "$DEST"
mv "$tmp/src" "$DEST"
echo "$DEST"
