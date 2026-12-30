# Source this: the UI toolchain installed by scripts/fetch-pion.sh.
export PION_REV=bd95f04ff3d3b18c559818f0c5d970dbc53e2a5b
export INVAR_REV=8367d69dc36aa4a6c2f13edca7b0c91799634261
export KOZO_PION_DIR="${KOZO_PION_DIR:-$HOME/.cache/kozo/pion-$PION_REV}"
export KOZO_INVAR_DIR="${KOZO_INVAR_DIR:-$HOME/.cache/kozo/invar-$INVAR_REV}"
export PIONC="$KOZO_PION_DIR/out/pionc2"
export PION_QBE="$KOZO_PION_DIR/out/qbe"
export PION_RT_LIB="$KOZO_PION_DIR/out/libpionrt.a"
export PION_WASM_RT="$KOZO_PION_DIR/runtime/pion_wasm_rt.mjs"
export INVAR_ROOT="$KOZO_INVAR_DIR"
