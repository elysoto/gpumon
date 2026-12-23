#!/usr/bin/env python3
"""Draws the GPU monitor icon: gpumon.ico (shortcut + favicon) and icon-256.png (taskbar).

Run in WSL (needs Pillow):  python3 make_icon.py
Drawn at 1024 px and scaled down per size, so small sizes stay crisp. Colours match the
page's graph (blue = use, orange = VRAM).
"""
from pathlib import Path

from PIL import Image, ImageDraw

HERE = Path(__file__).resolve().parent
S = 1024


def draw():
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle((32, 32, S - 32, S - 32), radius=200, fill=(29, 33, 38, 255),
                        outline=(58, 66, 76, 255), width=16)
    # VRAM bars
    base = 820
    for x, h in ((210, 230), (390, 340), (570, 280), (750, 400)):
        d.rounded_rectangle((x - 62, base - h, x + 62, base), radius=26, fill=(240, 160, 75, 255))
    # use line on top
    pts = [(170, 560), (330, 430), (470, 500), (640, 270), (860, 210)]
    d.line(pts, fill=(29, 33, 38, 255), width=110, joint="curve")   # dark outline, separates line from bars
    d.line(pts, fill=(91, 147, 245, 255), width=64, joint="curve")
    for x, y in (pts[0], pts[-1]):
        d.ellipse((x - 32, y - 32, x + 32, y + 32), fill=(91, 147, 245, 255))
    return img


def main():
    img = draw()
    img.resize((256, 256), Image.LANCZOS).save(HERE / "icon-256.png")
    sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
    frames = [img.resize((n, n), Image.LANCZOS) for n in sizes]
    frames[-1].save(HERE / "gpumon.ico", sizes=[(n, n) for n in sizes], append_images=frames[:-1])


if __name__ == "__main__":
    main()
