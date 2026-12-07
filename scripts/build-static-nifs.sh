#!/usr/bin/env bash
# OTP's crypto and asn1rt_nif NIF libraries, built from the pinned OTP source as static
# objects for the single-file executable, and the OTP modules it replaces: those two made to
# start without an application directory on disk, standard_error made to start in order.
#
#   scripts/build-static-nifs.sh OUT_DIR
#     OUT_DIR/link/kozo_static_nifs.o    registers both libraries with beamrt before main
#     OUT_DIR/link/libkozo_nifs.a        crypto + asn1rt_nif, -DSTATIC_ERLANG_NIF
#     OUT_DIR/beams/{crypto,asn1rt_nif,standard_error}.beam
#
# Environment: CC (default cc) with KOZO_NIF_CFLAGS (a cross target's --target/--sysroot),
# AR (default ar), KOZO_OPENSSL_INCLUDE (OpenSSL or LibreSSL headers, if not on the default
# include path). Needs Erlang/OTP 29 on PATH (its erl_nif.h and erlc).
set -euo pipefail
# Also macOS /bin/bash 3.2: an empty array is expanded as ${a[@]+"${a[@]}"} under set -u.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:?usage: build-static-nifs.sh OUT_DIR}"
SRC="$("$ROOT/scripts/fetch-otp-src.sh")"
CC="${CC:-cc}"
AR="${AR:-ar}"
read -r -a target_flags <<< "${KOZO_NIF_CFLAGS:-}"
ERTS_INCLUDE="$(erl -noshell -eval 'io:put_chars(filename:join(code:root_dir(), "usr/include")), halt().')"

rm -rf "$OUT"
mkdir -p "$OUT/obj" "$OUT/link" "$OUT/beams"

# What lib/crypto/configure decides for OpenSSL 3 and LibreSSL (both have CRYPTO_memcmp).
cflags=(-O2 -fPIC -D_GNU_SOURCE -DSTATIC_ERLANG_NIF -DDISABLE_EVP_DH=0 -DDISABLE_EVP_HMAC=0
  -DHAVE_OPENSSL_CRYPTO_MEMCMP -Wno-deprecated-declarations -I"$ERTS_INCLUDE")
if [ -n "${KOZO_OPENSSL_INCLUDE:-}" ]; then cflags+=(-I"$KOZO_OPENSSL_INCLUDE"); fi

# lib/crypto/c_src/Makefile.in: CRYPTO_OBJS + CALLBACK_OBJS (one library when static).
crypto=(crypto dh digest dss ec ecdh eddsa engine evp fips hash hmac info mac math pkey rand rsa
  srp hash_equals pbkdf2_hmac aead aes algorithms api_ng atoms bn cipher cmac common
  crypto_callback)
pids=()
for name in "${crypto[@]}"; do
  "$CC" ${target_flags[@]+"${target_flags[@]}"} "${cflags[@]}" -c -o "$OUT/obj/crypto_$name.o" "$SRC/lib/crypto/c_src/$name.c" &
  pids+=("$!")
done
"$CC" ${target_flags[@]+"${target_flags[@]}"} "${cflags[@]}" -c -o "$OUT/obj/asn1_erl_nif.o" "$SRC/lib/asn1/c_src/asn1_erl_nif.c" &
pids+=("$!")
"$CC" ${target_flags[@]+"${target_flags[@]}"} "${cflags[@]}" -c -o "$OUT/link/kozo_static_nifs.o" "$ROOT/server/native/kozo_static_nifs.c" &
pids+=("$!")
for pid in "${pids[@]}"; do
  wait "$pid"
done
"$AR" rcs "$OUT/link/libkozo_nifs.a" "$OUT"/obj/*.o

# OTP modules with one exact change each. A source that does not hold the old text exactly
# once fails the build.
patch_module() { # SOURCE OLD NEW
  python3 -I - "$SRC/$1" "$2" "$3" "$OUT/obj/$(basename "$1")" <<'PY'
import sys
source, old, new, out = sys.argv[1:]
text = open(source, encoding="utf-8").read()
if text.count(old) != 1:
    sys.exit(f"build-static-nifs: expected exactly one match in {source} of:\n{old}")
open(out, "w", encoding="utf-8").write(text.replace(old, new))
PY
}

# crypto and asn1rt_nif join code:priv_dir/1 into the library path before erlang:load_nif/2,
# which then finds the static library by module name. With no application directory on disk,
# priv_dir is {error, bad_name}: give them a path instead (it is never opened).
for module in crypto:lib/crypto/src/crypto.erl asn1:lib/asn1/src/asn1rt_nif.erl; do
  app="${module%%:*}"
  patch_module "${module#*:}" "PrivDir = code:priv_dir($app)," \
    "PrivDir = case code:priv_dir($app) of {error, _} -> \"/kozo-static-nif\"; Dir -> Dir end,"
done

# standard_error's supervisor returns before the process it spawned has registered its name.
# kernel_sup goes on to user_drv, whose io:setopts(standard_error, _) then finds no such
# process, and its crash report lands on stdout (no logger handler is up yet). Return only
# once the name is registered.
patch_module lib/kernel/src/standard_error.erl \
'start() ->
    spawn(fun server/0).

server() ->
    process_flag(trap_exit, true),
    register(?NAME, self()),
' \
'start() ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() -> server(Parent) end),
    receive
        {?NAME, Pid, ready} ->
            erlang:demonitor(Ref, [flush]),
            Pid;
        {'"'DOWN'"', Ref, process, Pid, Reason} ->
            exit(Reason)
    end.

server(Parent) ->
    process_flag(trap_exit, true),
    register(?NAME, self()),
    Parent ! {?NAME, self(), ready},
'
erlc +deterministic -o "$OUT/beams" "$OUT/obj/crypto.erl" "$OUT/obj/asn1rt_nif.erl" "$OUT/obj/standard_error.erl"
echo "static nifs $OUT"
