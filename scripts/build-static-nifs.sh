#!/usr/bin/env bash
# OTP's crypto and asn1rt_nif NIF libraries, built from the pinned OTP source as one static
# archive for the single-file executable (beamc finds their `<name>_nif_init` in it when it is
# given with --link-extra: no registration code), OTP's standard_error made to start in order,
# and (until beamc v2026.12.9) OTP's inet_udp/inet6_udp sending to a connected socket's peer.
#
#   scripts/build-static-nifs.sh OUT_DIR
#     OUT_DIR/libkozo_nifs.a             crypto + asn1rt_nif, -DSTATIC_ERLANG_NIF
#     OUT_DIR/beams/standard_error.beam
#     OUT_DIR/beams/inet_udp.beam        temporary (beamc v2026.12.8 on Linux): see below
#     OUT_DIR/beams/inet6_udp.beam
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
mkdir -p "$OUT/obj" "$OUT/beams"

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
for pid in "${pids[@]}"; do
  wait "$pid"
done
"$AR" rcs "$OUT/libkozo_nifs.a" "$OUT"/obj/*.o


# standard_error's supervisor returns before the process it spawned has registered its name.
# kernel_sup goes on to user_drv, whose io:setopts(standard_error, _) then finds no such
# process, and its crash report lands on stdout (no logger handler is up yet). Seen with
# beamc v2026.12.8 on Linux (1 in ~5 starts in CI), not on macOS. Return only once the name
# is registered; a source that does not hold the old text exactly once fails the build.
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

# TEMPORARY: remove this patch once beamc v2026.12.9 (inet_drv passing NULL/0 to sendto(2)
# for a connected UDP socket's {any, 0}) is pinned. gen_udp:send/2 on a connected socket
# (inet_res's DNS queries) is prim_inet:sendto(S, {any, 0}, [], Data); beamc v2026.12.8's
# inet_drv hands 0.0.0.0:0 to sendto(2), which Linux refuses with EINVAL, so every name
# lookup on Linux ends in nxdomain (an S3/R2 endpoint never connects). On Linux, send to the
# socket's peer instead. scripts/e2e-single-file.py resolves its S3 endpoint over UDP DNS.
for mod in inet_udp inet6_udp; do
  python3 -I - "$SRC/lib/kernel/src/$mod.erl" "$OUT/obj/$mod.erl" <<'PY'
import sys
source, out = sys.argv[1:]
old = """send(S, Data) ->
    prim_inet:sendto(S, {any, 0}, [], Data).
"""
new = """send(S, Data) ->
    case os:type() of
        {unix, linux} ->
            case prim_inet:peername(S) of
                {ok, {IP, Port}} -> prim_inet:sendto(S, {IP, Port}, [], Data);
                _ -> prim_inet:sendto(S, {any, 0}, [], Data)
            end;
        _ ->
            prim_inet:sendto(S, {any, 0}, [], Data)
    end.
"""
text = open(source, encoding="utf-8").read()
if text.count(old) != 1:
    sys.exit(f"build-static-nifs: expected exactly one match in {source} of:\n{old}")
open(out, "w", encoding="utf-8").write(text.replace(old, new))
PY
  erlc +deterministic -I "$SRC/lib/kernel/src" -I "$SRC/lib/kernel/include" -o "$OUT/beams" "$OUT/obj/$mod.erl"
done
echo "static nifs $OUT"
