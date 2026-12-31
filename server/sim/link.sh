#!/usr/bin/env bash
# link.sh OUT.wasm: the native server and OTP in one WebAssembly module. With LIMITS=small, some limits of the storage
# engine are smaller than in a release (limits.escript).
# Needs `gleam export erlang-shipment`'s output in server/build, OTP 29, wasm-ld, and BEAMC, the program `bin/beamc` of
# the release that scripts/fetch-beamc.sh installs.
set -euo pipefail
linker=$(command -v wasm-ld) || { echo "link.sh: no wasm-ld on PATH" >&2; exit 1; }
out=$(realpath -m "$1")
cd "$(dirname "$0")/.."
work=build/sim
rm -rf "$work/priv" "$work/stand-ins"
mkdir -p "$work/priv" "$work/stand-ins"
erlc +deterministic -o "$work/stand-ins" sim/erl/*.erl
if [[ ${LIMITS:-} == small ]]; then escript sim/limits.escript build/prod/erlang/kozo/_gleam_artefacts "$work/stand-ins"; fi
escript release.escript build/erlang-shipment "$work/stand-ins" "$work/release"
inputs=()
while IFS= read -r beam || [[ -n $beam ]]; do inputs+=("$beam"); done < "$work/release/inputs.txt"
echo '<!doctype html>' > "$work/priv/index.html"
"$BEAMC" --target wasm32-unknown-unknown --emit exe --linker "$linker" --entry kozo_boot:main/1 \
    --tree-shake --keep-module "$(cat "$work/release/keep.txt")" --embed kozo/priv="$work/priv" \
    --cache-dir "$work/cache" -o "$out" "${inputs[@]}"
