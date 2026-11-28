#!/usr/bin/env python3
"""Draw the web-app icons: a serif A in the paper colour on the app's accent green.

Full-bleed, so the same file works as a maskable icon (Android crops to a circle or squircle,
iOS rounds the corners itself); the letter sits well inside the central 80% safe zone.

    python3 scripts/make-icons.py     # rewrites Sources/GUI/Resources/icon-{180,192,512}.png
"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

ACCENT, PAPER = "#4E6B5A", "#F7F5F0"
FONT = "/System/Library/Fonts/Supplemental/Georgia.ttf"
OUT = Path(__file__).resolve().parent.parent / "Sources/GUI/Resources"

def icon(size: int) -> Image.Image:
    s = size * 4                                   # draw large, scale down: clean edges
    img = Image.new("RGB", (s, s), ACCENT)
    d = ImageDraw.Draw(img)
    font = ImageFont.truetype(FONT, int(s * 0.60))
    l, t, r, b = d.textbbox((0, 0), "A", font=font)
    d.text(((s - (r - l)) / 2 - l, (s - (b - t)) / 2 - t), "A", font=font, fill=PAPER)
    return img.resize((size, size), Image.LANCZOS)

for size in (180, 192, 512):
    icon(size).save(OUT / f"icon-{size}.png", optimize=True)
    print(f"icon-{size}.png")
