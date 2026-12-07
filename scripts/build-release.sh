#!/usr/bin/env bash
# One release binary: the single-file executable for TARGET, built and then checked.
#
#   scripts/build-release.sh TARGET OUT_FILE
#
#   linux-x86_64 | linux-aarch64 | macos-aarch64   built on that host; checked by running it
#       alone in an empty directory (scripts/smoke-beamc.sh: smoke + end-to-end walk)
#   openbsd-x86_64 | openbsd-aarch64               cross-built on Linux against the pinned
#       OpenBSD 8.0 sysroot (scripts/openbsd-sysroot.sh) with clang (KOZO_CLANG; clang <= 19
#       crashes on the NIFs for aarch64, 21 does not) and an LLD that knows -z nobtcfi
#       (KOZO_LLD, default: the one in Rust's toolchain); checked with llvm-readelf
#
# Passes KOZO_WEB_DIR and KOZO_VERSION through to scripts/build-server-beamc.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:?usage: build-release.sh TARGET OUT_FILE}"
OUT="${2:?usage: build-release.sh TARGET OUT_FILE}"
mkdir -p "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
export KOZO_OUT="$OUT"

host="$(uname -s)-$(uname -m)"
native() { # TARGET HOST...
  local want="$1" h
  shift
  for h in "$@"; do
    if [ "$host" = "$h" ]; then return 0; fi
  done
  echo "build-release: $want is built on its own host, not on $host" >&2
  exit 1
}

case "$TARGET" in
  linux-x86_64 | linux-aarch64 | macos-aarch64)
    case "$TARGET" in
      linux-x86_64) native "$TARGET" Linux-x86_64 ;;
      linux-aarch64) native "$TARGET" Linux-aarch64 Linux-arm64 ;;
      macos-aarch64)
        native "$TARGET" Darwin-arm64
        # Homebrew's OpenSSL 3, linked in statically.
        openssl="$(brew --prefix openssl@3)"
        export KOZO_LIBCRYPTO="$openssl/lib/libcrypto.a" KOZO_OPENSSL_INCLUDE="$openssl/include" ;;
    esac
    "$ROOT/scripts/build-server-beamc.sh"
    "$ROOT/scripts/smoke-beamc.sh" "$OUT"
    ;;

  openbsd-x86_64 | openbsd-aarch64)
    case "$TARGET" in
      openbsd-x86_64) arch=amd64 triple=x86_64-unknown-openbsd machine=X86-64 ;;
      openbsd-aarch64) arch=arm64 triple=aarch64-unknown-openbsd machine=AArch64 ;;
    esac
    sysroot="$("$ROOT/scripts/openbsd-sysroot.sh" "$arch")"
    if [ -z "${KOZO_LLD:-}" ]; then
      rust_bin="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | awk '/^host:/ { print $2 }')/bin"
      KOZO_LLD="$rust_bin/gcc-ld/ld.lld"
      if [ ! -x "$KOZO_LLD" ]; then KOZO_LLD="$rust_bin/rust-lld"; fi
    fi
    export KOZO_OPENBSD_TRIPLE="$triple" KOZO_SYSROOT="$sysroot" KOZO_LLD
    export KOZO_TARGET="$TARGET" KOZO_LINKER="$ROOT/scripts/openbsd-cc.sh"
    # The static NIFs against OpenBSD's LibreSSL; libcrypto.a from the comp set.
    export CC="$ROOT/scripts/openbsd-cc.sh" AR="${AR:-llvm-ar}" KOZO_NIF_CFLAGS=""
    export KOZO_LIBCRYPTO="$sysroot/usr/lib/libcrypto.a"
    "$ROOT/scripts/build-server-beamc.sh"

    readelf="${READELF:-llvm-readelf}"
    headers="$("$readelf" -hl "$OUT")"
    check() { # LABEL GREP_PATTERN
      if ! grep -qE "$2" <<< "$headers"; then
        echo "build-release: $TARGET: $1 missing" >&2
        echo "$headers" >&2
        exit 1
      fi
      echo "PASS $TARGET $1"
    }
    check "ELF for OpenBSD $machine" "Machine: +.*$machine"
    check "loader /usr/libexec/ld.so" "Requesting program interpreter: /usr/libexec/ld.so"
    check "PT_OPENBSD_NOBTCFI" "OPENBSD_NOBTCFI|0x65a3dbe7"
    needed="$("$readelf" -d "$OUT" | awk '/NEEDED/ { print $NF }' | tr -d '[]' | tr '\n' ' ')"
    echo "dynamic libraries: $needed"
    case "$needed" in *crypto* | *ssl*) echo "build-release: libcrypto is not linked in" >&2; exit 1 ;; esac
    # Linked in, not loaded from disk: the crypto and asn1 NIFs (strings only their C has)
    # and LibreSSL itself.
    for marker in "Bad digest type" "alloc_binary_failed" "LibreSSL"; do
      if ! grep -qaF "$marker" "$OUT"; then
        echo "build-release: $TARGET: '$marker' is not in the executable" >&2
        exit 1
      fi
    done
    echo "PASS $TARGET static crypto/asn1 NIFs and LibreSSL are in the executable"
    ;;

  *)
    echo "build-release: unknown target $TARGET" >&2
    exit 2
    ;;
esac
ls -l "$OUT"
