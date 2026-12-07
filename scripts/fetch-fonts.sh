#!/usr/bin/env bash
# The three self-hosted font presets for the web build (AGENTS.md §1.6: no external font CDN), fetched once at pinned
# versions with their SHA-256 checked, and laid out with the CSS that serves them under the faces kozo.js registers:
#
#   sans   face 1  Inter                + Noto Sans SC  (CJK slices; the system's PingFang SC is tried first)
#   serif  face 8  Source Serif 4       + Noto Serif SC (Source Han Serif) slices
#   mono   face 3  JetBrains Mono       + Noto Sans SC  slices
#
# All variable fonts (one file per slice serves every weight), SIL OFL 1.1, from the Fontsource packages on the npm
# registry. About 15 MB downloaded; the CJK slices are each fetched by a browser only when their characters show.
#
#   scripts/fetch-fonts.sh         # -> ${KOZO_FONTS_DIR:-~/.cache/kozo/fonts-v1}/fonts/{*.woff2,kozo-fonts.css,LICENSES}
set -euo pipefail

FONTS_DIR="${KOZO_FONTS_DIR:-$HOME/.cache/kozo/fonts-v1}"
if [ -f "$FONTS_DIR/fonts/kozo-fonts.css" ]; then
  echo "fonts $FONTS_DIR"
  exit 0
fi

# package version sha256
PACKAGES="
inter 5.3.1 4dd25405e92ba54d85757ab625583db6ceedecb32ea3a7acf5638a170a08934e
source-serif-4 5.3.2 6b6db345f62d6ea1fa123f170825cf59c1cfb581f385968cd0fe288de1cb3c65
jetbrains-mono 5.3.1 a442a795416f8cc3f9e85505f6651a10776c0963cba949ec3dfceefb66f2ccae
noto-sans-sc 5.3.2 e678bc56cf30395c0977ff45269f59d8d1552cdedce7606c5af1362bd38af8d1
noto-serif-sc 5.3.2 c417e09f4f9b8b4aa08558cd39c8eab4ea0a998fe63da62fa414347004d431a3
"

mkdir -p "$(dirname "$FONTS_DIR")"
tmp="$(mktemp -d "$(dirname "$FONTS_DIR")/.fonts.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

pids=()
while read -r name version sha; do
  [ -n "$name" ] || continue
  curl -fsSL --retry 3 -o "$tmp/$name.tgz" \
    "https://registry.npmjs.org/@fontsource-variable/$name/-/$name-$version.tgz" &
  pids+=("$!")
done <<< "$PACKAGES"
for pid in "${pids[@]}"; do
  wait "$pid"
done
while read -r name version sha; do
  [ -n "$name" ] || continue
  if command -v sha256sum > /dev/null; then
    got="$(sha256sum "$tmp/$name.tgz" | cut -c1-64)"
  else
    got="$(shasum -a 256 "$tmp/$name.tgz" | cut -c1-64)"
  fi
  if [ "$got" != "$sha" ]; then
    echo "fetch-fonts: $name $version has sha256 $got, want $sha" >&2
    exit 1
  fi
  mkdir -p "$tmp/$name"
  tar xzf "$tmp/$name.tgz" -C "$tmp/$name"
done <<< "$PACKAGES"

python3 -I "$(dirname "${BASH_SOURCE[0]}")/fonts-css.py" "$tmp" "$tmp/dist/fonts"
rm -rf "$FONTS_DIR"
mkdir -p "$FONTS_DIR"
mv "$tmp/dist/fonts" "$FONTS_DIR/fonts"
echo "fonts $FONTS_DIR ($(du -sh "$FONTS_DIR" | cut -f1))"
