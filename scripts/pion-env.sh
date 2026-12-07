# Source this: the UI toolchain installed by scripts/fetch-pion.sh.
export PION_REV=f0af12c6fd32d3848a4ccf926959dbb005a2091e
export INVAR_REV=29e8a0989b62a2fc130de3f995cd25f7fb91f62b
export KOZO_PION_DIR="${KOZO_PION_DIR:-$HOME/.cache/kozo/pion-$PION_REV}"
export KOZO_INVAR_DIR="${KOZO_INVAR_DIR:-$HOME/.cache/kozo/invar-$INVAR_REV}"
export PIONC="$KOZO_PION_DIR/out/pionc2"
export PION_QBE="$KOZO_PION_DIR/out/qbe"
export PION_RT_LIB="$KOZO_PION_DIR/out/libpionrt.a"
export PION_WASM_RT="$KOZO_PION_DIR/runtime/pion_wasm_rt.mjs"
export INVAR_ROOT="$KOZO_INVAR_DIR"
