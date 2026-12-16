#!/usr/bin/env python3
"""Draw the Stremio Downloader app icon and write AppIcon.icns.

Run with: uv run --with pillow python3 make_icon.py
"""

import pathlib
import subprocess

from PIL import Image, ImageDraw, ImageFilter

S = 1024
ROOT = pathlib.Path(__file__).resolve().parent


def rounded_mask(box, radius):
    mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(mask).rounded_rectangle(box, radius=radius, fill=255)
    return mask


def draw_icon():
    image = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([100, 112, 924, 936], radius=190, fill=(20, 10, 60, 120))
    shadow = shadow.filter(ImageFilter.GaussianBlur(22))
    image.alpha_composite(shadow)

    top, bottom = (124, 92, 255), (73, 40, 214)
    gradient = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    gd = ImageDraw.Draw(gradient)
    for y in range(100, 925):
        t = (y - 100) / (924 - 100)
        color = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)) + (255,)
        gd.line([(100, y), (924, y)], fill=color)

    mask = rounded_mask([100, 100, 924, 924], 186)
    body = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    body.paste(gradient, (0, 0), mask)

    highlight = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(highlight).ellipse([-140, -300, 760, 400], fill=(255, 255, 255, 44))
    highlight = highlight.filter(ImageFilter.GaussianBlur(80))
    body.alpha_composite(Image.composite(highlight, Image.new("RGBA", (S, S), (0, 0, 0, 0)), mask))
    image.alpha_composite(body)

    ImageDraw.Draw(image).rounded_rectangle([100, 100, 924, 924], radius=186, outline=(255, 255, 255, 46), width=4)

    scale = 4
    glyph = Image.new("RGBA", (S * scale, S * scale), (0, 0, 0, 0))
    pen = ImageDraw.Draw(glyph)

    def stroke(p1, p2, width):
        pen.line([(p1[0] * scale, p1[1] * scale), (p2[0] * scale, p2[1] * scale)], fill=(255, 255, 255, 255), width=width * scale)
        for x, y in (p1, p2):
            r = width / 2
            pen.ellipse([(x - r) * scale, (y - r) * scale, (x + r) * scale, (y + r) * scale], fill=(255, 255, 255, 255))

    stroke((512, 292), (512, 560), 78)
    stroke((386, 462), (512, 588), 78)
    stroke((638, 462), (512, 588), 78)
    stroke((344, 636), (344, 712), 78)
    stroke((344, 712), (680, 712), 78)
    stroke((680, 712), (680, 636), 78)

    glyph = glyph.resize((S, S), Image.LANCZOS)
    image.alpha_composite(glyph)
    return image


def main():
    icon = draw_icon()
    icon.save(ROOT / "AppIcon-1024.png")

    iconset = ROOT / "AppIcon.iconset"
    iconset.mkdir(exist_ok=True)
    sizes = {
        "icon_16x16.png": 16,
        "icon_16x16@2x.png": 32,
        "icon_32x32.png": 32,
        "icon_32x32@2x.png": 64,
        "icon_128x128.png": 128,
        "icon_128x128@2x.png": 256,
        "icon_256x256.png": 256,
        "icon_256x256@2x.png": 512,
        "icon_512x512.png": 512,
        "icon_512x512@2x.png": 1024,
    }
    for name, size in sizes.items():
        icon.resize((size, size), Image.LANCZOS).save(iconset / name)

    subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(ROOT / "AppIcon.icns")], check=True)
    print("Wrote", ROOT / "AppIcon.icns")


if __name__ == "__main__":
    main()
