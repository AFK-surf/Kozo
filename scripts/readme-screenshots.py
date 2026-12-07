#!/usr/bin/env python3
"""Compose docs/screenshots/*.png from the offscreen pictures of ui/packages/kozo_shots.

    source scripts/pion-env.sh
    KOZO_SHOTS_OUT=/tmp/shots $PIONC run ui/packages/kozo_shots
    python3 scripts/readme-screenshots.py /tmp/shots docs/screenshots

Needs Pillow. Labels use the system UI font (macOS SF, else DejaVu Sans).
"""
import os
import sys

from PIL import Image, ImageDraw, ImageFilter, ImageFont

SRC, OUT = sys.argv[1], sys.argv[2]
BG = (233, 230, 224)          # warm neutral desk behind the papers
LABEL = (110, 104, 96)


def font(size):
    for path in ("/System/Library/Fonts/SFNS.ttf",
                 "/System/Library/Fonts/HelveticaNeue.ttc",
                 "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"):
        if os.path.exists(path):
            return ImageFont.truetype(path, size)
    return ImageFont.load_default()


def load(name, box=None, scale=1.0):
    im = Image.open(os.path.join(SRC, name + ".png")).convert("RGB")
    if box:
        im = im.crop(box)
    if scale != 1.0:
        im = im.resize((round(im.width * scale), round(im.height * scale)), Image.LANCZOS)
    return im


def mask(size, radius):
    m = Image.new("L", size, 0)
    ImageDraw.Draw(m).rounded_rectangle((0, 0, size[0] - 1, size[1] - 1), radius, fill=255)
    return m


def place(canvas, im, xy, radius, border=None):
    """A rounded panel with a soft two-layer shadow and a hairline edge."""
    x, y = xy
    w, h = im.size
    for blur, dy, alpha in ((48, 18, 46), (6, 2, 30)):
        sh = Image.new("L", canvas.size, 0)
        ImageDraw.Draw(sh).rounded_rectangle((x, y + dy, x + w, y + h + dy), radius, fill=alpha)
        sh = sh.filter(ImageFilter.GaussianBlur(blur))
        canvas.paste((40, 32, 24), (0, 0), sh)
    canvas.paste(im, (x, y), mask(im.size, radius))
    ImageDraw.Draw(canvas).rounded_rectangle((x, y, x + w - 1, y + h - 1), radius, outline=border, width=2)


def label(canvas, text, cx, y, size=30):
    d = ImageDraw.Draw(canvas)
    f = font(size)
    w = d.textlength(text, font=f)
    d.text((cx - w / 2, y), text, font=f, fill=LABEL)


def row(panels, names, radius, margin, gap, label_h, border):
    w = margin * 2 + sum(p.width for p in panels) + gap * (len(panels) - 1)
    h = margin * 2 + max(p.height for p in panels) + label_h
    canvas = Image.new("RGB", (w, h), BG)
    x = margin
    for p, n in zip(panels, names):
        place(canvas, p, (x, margin), radius, border)
        if n:
            label(canvas, n, x + p.width / 2, margin + p.height + 34)
        x += p.width + gap
    return canvas


def save(im, name):
    path = os.path.join(OUT, name)
    im.save(path, optimize=True)
    print(f"{name}: {im.width}x{im.height}, {os.path.getsize(path) / 1024:.0f} KB")


os.makedirs(OUT, exist_ok=True)

# hero: the whole desktop window, from the top capsules to the end of the code block.
hero = load("readme-hero", (0, 0, 2880, 1910), 0.78)
c = Image.new("RGB", (hero.width + 128, hero.height + 140), BG)
place(c, hero, (64, 56), 26, (214, 210, 202))
save(c, "hero.png")

# papers: the writing column on each paper, each with a different font.
col = (600, 170, 2280, 1910)
papers = [load(n, col, 0.5) for n in ("readme-hero", "readme-Sepia-Sans", "readme-Dark-Mono")]
save(row(papers, ["Light  ·  Serif", "Sepia  ·  Sans", "Dark  ·  Mono"], 22, 72, 52, 72,
         (214, 210, 202)), "papers.png")

# overlays: the workspace drawer and the API token sheet with its MCP configuration.
over = [load("readme-drawer", (0, 0, 1760, 2120), 0.56), load("readme-tokens", (560, 0, 2320, 2120), 0.56)]
save(row(over, ["Workspace drawer", "API tokens  ·  MCP"], 22, 72, 52, 72, (214, 210, 202)),
     "overlays.png")

# mobile: sign-in to a server, the paper, the token sheet; 390 pt phones.
phones = [load(n, None, 0.68) for n in ("readme-phone-password", "phone-Light", "phone-tokens")]
save(row(phones, ["Server & password", "Writing", "API tokens"], 54, 72, 64, 72, (205, 200, 192)),
     "mobile.png")
