#!/usr/bin/env bash
# clang as an OpenBSD cross C compiler and linker driver (beamc --linker, the static NIFs):
#
#   KOZO_OPENBSD_TRIPLE=x86_64-unknown-openbsd KOZO_SYSROOT=... KOZO_LLD=... scripts/openbsd-cc.sh ARGS...
#
# Links with an LLD new enough for -z nobtcfi (PT_OPENBSD_NOBTCFI) and --no-execute-only:
# beamc's generated .text holds jump tables, which OpenBSD's default execute-only and BTI/IBT
# enforcement would refuse (beamc docs/CROSS_COMPILATION.md).
# Route the runtime's futex calls through server/native/openbsd_futex.c until
# the pinned runtime marks its own thread synchronization process-private.
set -euo pipefail
: "${KOZO_OPENBSD_TRIPLE:?}" "${KOZO_SYSROOT:?}" "${KOZO_LLD:?}"
exec "${KOZO_CLANG:-clang}" \
  --target="$KOZO_OPENBSD_TRIPLE" \
  --sysroot="$KOZO_SYSROOT" \
  --ld-path="$KOZO_LLD" \
  -B"$KOZO_SYSROOT/usr/lib" \
  -L"$KOZO_SYSROOT/usr/lib" \
  -Wl,-z,nobtcfi \
  -Wl,--no-execute-only \
  -Wl,--wrap=futex \
  "$@"
