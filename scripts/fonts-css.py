"""Lays out the fetched Fontsource packages (scripts/fetch-fonts.sh) as Kozo's fonts directory: the woff2 files it
uses, their licences, and kozo-fonts.css serving each under the face family host.js draws that preset with
(`mbface<N>`, plus `mbface<N>n`: the CJK slices again with OpenType pwid, for CJK punctuation among Latin).

    python3 -I scripts/fonts-css.py <packages dir> <out dir>
"""
import os
import re
import shutil
import sys

src, out = sys.argv[1], sys.argv[2]
os.makedirs(os.path.join(out, "LICENSES"), exist_ok=True)

# (package, css files, subsets kept or None for all, faces)
PLAN = [
    ("inter", ["wght.css", "wght-italic.css"], {"latin", "latin-ext"}, [1]),
    ("source-serif-4", ["wght.css", "wght-italic.css"], {"latin", "latin-ext"}, [8]),
    ("jetbrains-mono", ["wght.css", "wght-italic.css"], {"latin", "latin-ext"}, [3]),
    ("noto-sans-sc", ["wght.css"], None, [1, 3]),
    ("noto-serif-sc", ["wght.css"], None, [8]),
]
CJK = {"noto-sans-sc", "noto-serif-sc"}

block_re = re.compile(r"/\* (?P<name>[^*]+?) \*/\s*@font-face\s*{(?P<body>[^}]*)}", re.S)
rules = []
files = 0
for pkg, sheets, subsets, faces in PLAN:
    root = os.path.join(src, pkg, "package")
    shutil.copy2(os.path.join(root, "LICENSE"), os.path.join(out, "LICENSES", f"{pkg}.txt"))
    for sheet in sheets:
        text = open(os.path.join(root, sheet), encoding="utf-8").read()
        for m in block_re.finditer(text):
            body = m.group("body")
            url = re.search(r"url\(\./files/([^)]+)\)", body).group(1)
            subset = re.sub(rf"^{re.escape(pkg)}-(.*)-wght-(normal|italic)\.woff2$", r"\1", url)
            if subsets is not None and subset not in subsets:
                continue
            style = re.search(r"font-style:\s*(\w+)", body).group(1)
            rng = re.search(r"unicode-range:\s*([^;]+);", body)
            shutil.copy2(os.path.join(root, "files", url), os.path.join(out, url))
            files += 1
            for face in faces:
                fams = [f"mbface{face}"] + ([f"mbface{face}n"] if pkg in CJK else [])
                for fam in fams:
                    feats = '\n  font-feature-settings: "pwid" 1;' if fam.endswith("n") else ""
                    rules.append(
                        f"@font-face {{\n  font-family: '{fam}';\n  font-style: {style};\n  font-display: swap;\n"
                        f"  font-weight: 100 900;\n  src: url(./{url}) format('woff2');{feats}\n"
                        + (f"  unicode-range: {rng.group(1).strip()};\n" if rng else "")
                        + "}\n"
                    )

with open(os.path.join(out, "kozo-fonts.css"), "w", encoding="utf-8") as f:
    f.write("/* Made by scripts/fonts-css.py: Kozo's self-hosted faces (SIL OFL 1.1, see LICENSES/). */\n")
    f.write("\n".join(rules))
print(f"{files} files, {len(rules)} @font-face rules")
