#!/usr/bin/env bash
# The web app: ui/packages/kozo_web built to wasm32 by `invar web build` (which checks every import of the .wasm is
# provided), with Kozo's page side (kozo.js) and its self-hosted fonts (scripts/fetch-fonts.sh) beside it.
#
#   scripts/build-web.sh OUT_DIR       # needs scripts/fetch-pion.sh and scripts/fetch-fonts.sh run first
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:?usage: build-web.sh OUT_DIR}"
# shellcheck source=scripts/pion-env.sh
source "$ROOT/scripts/pion-env.sh"
FONTS_DIR="${KOZO_FONTS_DIR:-$HOME/.cache/kozo/fonts-v1}"
if [ ! -f "$FONTS_DIR/fonts/kozo-fonts.css" ]; then
  echo "build-web: no fonts in $FONTS_DIR: run scripts/fetch-fonts.sh" >&2
  exit 1
fi

# Keep the stock CI build independent of tools discovered on PATH or in ~/.moon.
# An explicit optimizer path makes that tool an additional build input.
if [ -z "${PION_WASM_OPT:-}" ]; then export PION_NO_WASM_OPT=1; fi
js=--no-minify-js
if [ -n "${INVAR_ESBUILD:-}" ]; then js=--minify-js; fi
python3 "$INVAR_ROOT/scripts/invar" web build "$js" --json --title Kozo --pkg "$ROOT/ui/packages/kozo_web" --out "$OUT" \
  > "$OUT.build.json" || { cat "$OUT.build.json" >&2; exit 1; }
python3 -I - "$OUT.build.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
missing = r.get("imports_missing")
if not r.get("ok") or missing is None or len(missing) > 0:
    print(json.dumps(r, indent=1)[:4000], file=sys.stderr)
    sys.exit(1)
print(f"wasm {r['raw_bytes']} B ({r['brotli_bytes']} B brotli), {r['imports_total']} imports, 0 missing")
PY
rm -f "$OUT.build.json"

cp "$ROOT/ui/packages/kozo_web/web/kozo.js" "$ROOT/ui/packages/kozo_web/web/sw.js" "$ROOT/ui/packages/kozo_web/web/favicon.svg" "$OUT/"
rm -rf "$OUT/fonts"
cp -R "$FONTS_DIR/fonts" "$OUT/fonts"
# kozo.js runs right after host.js, before the program starts.
python3 -I - "$OUT/index.html" <<'PY'
import re, sys
p = sys.argv[1]
html = open(p, encoding="utf-8").read()
if '<head>' not in html:
    sys.exit("build-web: index.html has no <head> tag")
# Remove any placeholder data-URI favicon emitted by the host HTML template so only /favicon.svg remains.
html = re.sub(r'<link\s+[^>]*rel=["\']icon["\'][^>]*href=["\']data:,["\'][^>]*/?>', '', html, flags=re.IGNORECASE)
html = html.replace('<head>', '<head><base href="/"><link rel="icon" type="image/svg+xml" href="/favicon.svg">', 1)
tag = '<script defer src="./host.js"></script>'
if tag not in html:
    sys.exit("build-web: index.html has no host.js tag")
html = html.replace(tag, tag + '<script defer src="./kozo.js"></script>', 1)
open(p, "w", encoding="utf-8").write(html)
PY
echo "web $OUT"
