# Source this: the UI toolchain installed by scripts/fetch-pion.sh.
export PION_REV=47991b90fcee067447c6a115c15d9e007bdbd326
export INVAR_REV=2cd945cfd4c8a951eccafe1a1f37641c0a59b484
export KOZO_PION_DIR="${KOZO_PION_DIR:-$HOME/.cache/kozo/pion-$PION_REV}"
export KOZO_INVAR_DIR="${KOZO_INVAR_DIR:-$HOME/.cache/kozo/invar-$INVAR_REV}"
export PIONC="$KOZO_PION_DIR/out/pionc2"
export PION_QBE="$KOZO_PION_DIR/out/qbe"
export PION_RT_LIB="$KOZO_PION_DIR/out/libpionrt.a"
export PION_WASM_RT="$KOZO_PION_DIR/runtime/pion_wasm_rt.mjs"
export INVAR_ROOT="$KOZO_INVAR_DIR"
