# Source this: the UI toolchain installed by scripts/fetch-pion.sh.
export PION_REV=33d76ffc08f60e7fc7859516120a521518950dd9
export INVAR_REV=70ecfdc9379a2a8e27b2802b0a64b747f36bb07f
export KOZO_PION_DIR="${KOZO_PION_DIR:-$HOME/.cache/kozo/pion-$PION_REV}"
export KOZO_INVAR_DIR="${KOZO_INVAR_DIR:-$HOME/.cache/kozo/invar-$INVAR_REV}"
export PIONC="$KOZO_PION_DIR/out/pionc2"
export PION_QBE="$KOZO_PION_DIR/out/qbe"
export PION_RT_LIB="$KOZO_PION_DIR/out/libpionrt.a"
export PION_WASM_RT="$KOZO_PION_DIR/runtime/pion_wasm_rt.mjs"
export INVAR_ROOT="$KOZO_INVAR_DIR"
