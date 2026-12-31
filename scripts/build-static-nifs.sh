#!/usr/bin/env bash
# OTP's crypto and asn1rt_nif libraries and Kozo's directory lock, built as one static
# archive for the single-file executable (beamc finds their `<name>_nif_init` in it when it is
# given with --link-extra: no registration code) and OTP's standard_error made to start in order.
#
#   scripts/build-static-nifs.sh OUT_DIR
#     OUT_DIR/libkozo_nifs.a             crypto + asn1rt_nif + directory lock + OpenBSD futex wrapper
#     OUT_DIR/beams/standard_error.beam
#   scripts/build-static-nifs.sh --localfs [OUT_DIR]
#     Build only Kozo's shared directory lock for stock OTP and print the load_nif path
#     (without .so). Default OUT_DIR: server/build/localfs.
#
# Environment: CC (default cc) with KOZO_NIF_CFLAGS (a cross target's --target/--sysroot),
# AR (default ar), KOZO_OPENSSL_INCLUDE (OpenSSL or LibreSSL headers, if not on the default
# include path). Needs Erlang/OTP 29 on PATH (its erl_nif.h and erlc).
set -euo pipefail
# Also macOS /bin/bash 3.2: an empty array is expanded as ${a[@]+"${a[@]}"} under set -u.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:?usage: build-static-nifs.sh OUT_DIR | --localfs [OUT_DIR]}"
CC="${CC:-cc}"
read -r -a target_flags <<< "${KOZO_NIF_CFLAGS:-}"
ERTS_INCLUDE="$(erl -noshell -eval 'io:put_chars(filename:join(code:root_dir(), "usr/include")), halt().')"

compile_localfs() {
  "$CC" ${target_flags[@]+"${target_flags[@]}"} "$@" "$ROOT/server/native/kozo_localfs_nif.c"
}

if [[ "$MODE" == --localfs ]]; then
  out_dir="${2:-$ROOT/server/build/localfs}"
  mkdir -p "$out_dir"
  library="$(cd "$out_dir" && pwd)/kozo_localfs_nif"
  tmp="$(mktemp "$library.XXXXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  shared=(-shared)
  if [[ "$(uname -s)" == Darwin ]]; then
    shared=(-dynamiclib -undefined dynamic_lookup)
  fi
  compile_localfs -O2 -fPIC -D_GNU_SOURCE -I"$ERTS_INCLUDE" "${shared[@]}" -o "$tmp"
  mv -f "$tmp" "$library.so"
  printf '%s\n' "$library"
  exit 0
fi

OUT="$MODE"
SRC="$("$ROOT/scripts/fetch-otp-src.sh")"
AR="${AR:-ar}"

rm -rf "$OUT"
mkdir -p "$OUT/obj" "$OUT/beams"

# What lib/crypto/configure decides for OpenSSL 3 and LibreSSL (both have CRYPTO_memcmp).
cflags=(-O2 -fPIC -D_GNU_SOURCE -DSTATIC_ERLANG_NIF -DDISABLE_EVP_DH=0 -DDISABLE_EVP_HMAC=0
  -DHAVE_OPENSSL_CRYPTO_MEMCMP -Wno-deprecated-declarations -I"$ERTS_INCLUDE"
  "-ffile-prefix-map=$SRC=otp")
if [ -n "${KOZO_OPENSSL_INCLUDE:-}" ]; then cflags+=(-I"$KOZO_OPENSSL_INCLUDE"); fi

# lib/crypto/c_src/Makefile.in: CRYPTO_OBJS + CALLBACK_OBJS (one library when static).
crypto=(crypto dh digest dss ec ecdh eddsa engine evp fips hash hmac info mac math pkey rand rsa
  srp hash_equals pbkdf2_hmac aead aes algorithms api_ng atoms bn cipher cmac common
  crypto_callback)
pids=()
objects=("$OUT/obj/asn1_erl_nif.o" "$OUT/obj/kozo_localfs_nif.o")
if [[ "${KOZO_TARGET:-}" == openbsd-* ]]; then
  objects+=("$OUT/obj/openbsd_futex.o")
  "$CC" ${target_flags[@]+"${target_flags[@]}"} "${cflags[@]}" -c -o "$OUT/obj/openbsd_futex.o" "$ROOT/server/native/openbsd_futex.c"
fi
for name in "${crypto[@]}"; do
  objects+=("$OUT/obj/crypto_$name.o")
  "$CC" ${target_flags[@]+"${target_flags[@]}"} "${cflags[@]}" -c -o "$OUT/obj/crypto_$name.o" "$SRC/lib/crypto/c_src/$name.c" &
  pids+=("$!")
done
"$CC" ${target_flags[@]+"${target_flags[@]}"} "${cflags[@]}" -c -o "$OUT/obj/asn1_erl_nif.o" "$SRC/lib/asn1/c_src/asn1_erl_nif.c" &
pids+=("$!")
compile_localfs "${cflags[@]}" -c -o "$OUT/obj/kozo_localfs_nif.o" &
pids+=("$!")
for pid in "${pids[@]}"; do
  wait "$pid"
done
# Apple ar uses ZERO_AR_DATE, GNU and LLVM ar accept D.
flags=rcsD
if [[ $(uname -s) == Darwin ]]; then flags=rcs; fi
ZERO_AR_DATE=1 "$AR" "$flags" "$OUT/libkozo_nifs.a" "${objects[@]}"

# standard_error's supervisor returns before the process it spawned has registered its name.
# kernel_sup goes on to user_drv, whose io:setopts(standard_error, _) then finds no such
# process, and its crash report lands on stdout (no logger handler is up yet). Seen with
# beamc v2026.12.9 on Linux (1 in ~5 starts in CI), not on macOS. Return only once the name
# is registered; a source that does not hold the old text exactly once fails the build.
# Still needed with a runtime that provides standard_error: beamc provides one only to a
# program that does not link OTP's standard_error module, and this one links kernel's.
python3 -I - "$SRC/lib/kernel/src/standard_error.erl" "$OUT/obj/standard_error.erl" <<'PY'
import sys
source, out = sys.argv[1:]
old = """start() ->
    spawn(fun server/0).

server() ->
    process_flag(trap_exit, true),
    register(?NAME, self()),
"""
new = """start() ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() -> server(Parent) end),
    receive
        {?NAME, Pid, ready} ->
            erlang:demonitor(Ref, [flush]),
            Pid;
        {'DOWN', Ref, process, Pid, Reason} ->
            exit(Reason)
    end.

server(Parent) ->
    process_flag(trap_exit, true),
    register(?NAME, self()),
    Parent ! {?NAME, self(), ready},
"""
text = open(source, encoding="utf-8").read()
if text.count(old) != 1:
    sys.exit(f"build-static-nifs: expected exactly one match in {source} of:\n{old}")
open(out, "w", encoding="utf-8").write(text.replace(old, new))
PY
erlc +deterministic -o "$OUT/beams" "$OUT/obj/standard_error.erl"

echo "static nifs $OUT"
