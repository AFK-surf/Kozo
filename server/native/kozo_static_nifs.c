/*
 * The OTP NIF libraries the single-file `kozo` executable links in (crypto and asn1rt_nif,
 * built from OTP's own sources with -DSTATIC_ERLANG_NIF by scripts/build-static-nifs.sh).
 *
 * Registered before main: beamrt's erlang:load_nif/2 looks a module up among the
 * registered static libraries first and never opens a file for it.
 */
#include <erl_nif.h>
#include <stdio.h>
#include <stdlib.h>

ErlNifEntry *crypto_nif_init(void);
ErlNifEntry *asn1rt_nif_nif_init(void);
int beamrt_register_static_nif(ErlNifEntry *(*init)(void));

__attribute__((constructor)) static void kozo_register_static_nifs(void) {
    if (beamrt_register_static_nif(crypto_nif_init) != 0
        || beamrt_register_static_nif(asn1rt_nif_nif_init) != 0) {
        fputs("kozo: cannot register the static NIF libraries\n", stderr);
        abort();
    }
}
