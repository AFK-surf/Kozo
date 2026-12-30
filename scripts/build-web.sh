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

web="$ROOT/ui/packages/kozo_web/web"
cp "$web/kozo.js" "$web/sw.js" "$web/local_disk.js" "$web/local_files.js" "$web/favicon.svg" "$OUT/"
mkdir -p "$OUT/vendor"
cp "$web/vendor/"* "$OUT/vendor/"
rm -rf "$OUT/fonts"
cp -R "$FONTS_DIR/fonts" "$OUT/fonts"
# kozo.js runs right after host.js, before the program starts.
python3 -I - "$OUT" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
index = root / "index.html"
html = index.read_text(encoding="utf-8")
if '<head>' not in html:
    sys.exit("build-web: index.html has no <head> tag")
# Remove any placeholder data-URI favicon emitted by the host HTML template so only /favicon.svg remains.
html = re.sub(r'<link\s+[^>]*rel=["\']icon["\'][^>]*href=["\']data:,["\'][^>]*/?>', '', html, flags=re.IGNORECASE)
charset = '' if re.search(r'<meta\s+charset=["\']?utf-8', html, re.IGNORECASE) else '<meta charset="utf-8">'
html = html.replace('<head>', '<head>' + charset + '<base href="/"><link rel="icon" type="image/svg+xml" href="/favicon.svg">', 1)
tag = '<script defer src="./host.js"></script>'
if tag not in html:
    sys.exit("build-web: index.html has no host.js tag")
helpers = ["vendor/sha256.js", "vendor/zip-core.min.js", "local_disk.js", "local_files.js", "kozo.js"]
html = html.replace(tag, tag + "".join(f'<script defer src="./{src}"></script>' for src in helpers), 1)
files = []
for asset in sorted(root.rglob("*")):
    if asset.is_file() and asset.suffix in {".js", ".mjs", ".css", ".wasm", ".woff2", ".svg", ".png", ".ico"}:
        files.append({"path": "/" + asset.relative_to(root).as_posix(),
                      "sha256": hashlib.sha256(asset.read_bytes()).hexdigest()})
# Hash every static dependency and the page template before inserting the
# build ID. The manifest then lists the final page hash as well.
build = hashlib.sha256(json.dumps(files).encode() + html.encode()).hexdigest()
html = html.replace("<head>", f'<head><meta name="kozo-build" content="{build}"><meta name="referrer" content="no-referrer">', 1)
index.write_text(html, encoding="utf-8")
files.append({"path": "/", "sha256": hashlib.sha256(html.encode()).hexdigest()})
(root / "offline-shell.json").write_text(json.dumps({"build": build, "files": files}), encoding="utf-8")
PY
echo "web $OUT"
