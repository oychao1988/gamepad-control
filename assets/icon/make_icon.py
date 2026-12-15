#!/usr/bin/env python3
"""Generate the macOS app icon for 手柄鼠标控制.

Draws a dark squircle icon with a white game controller and a mint cursor,
renders a 1024px master PNG, then exports AppIcon.icns via iconutil.

Usage: python3 assets/icon/make_icon.py
"""
from __future__ import annotations

import math
import os
import shutil
import subprocess
import tempfile

import numpy as np
from PIL import Image, ImageChops, ImageDraw, ImageFilter

BASE = 1024
SS = 3                       # supersampling factor
N = BASE * SS
OUT_DIR = os.path.dirname(os.path.abspath(__file__))

MINT = (92, 235, 199)
DARK = (12, 22, 26)


def px(v: float) -> int:
    return int(round(v * SS))


def bezier(p0, p1, p2, p3, n=56):
    pts = []
    for i in range(n + 1):
        t = i / n
        mt = 1 - t
        x = mt**3 * p0[0] + 3 * mt * mt * t * p1[0] + 3 * mt * t * t * p2[0] + t**3 * p3[0]
        y = mt**3 * p0[1] + 3 * mt * mt * t * p1[1] + 3 * mt * t * t * p2[1] + t**3 * p3[1]
        pts.append((x, y))
    return pts


def squircle_mask(inset: float = 0) -> Image.Image:
    m = Image.new("L", (N, N), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle(
        (px(100 + inset), px(100 + inset), px(924 - inset), px(924 - inset)),
        radius=px(186 - inset),
        fill=255,
    )
    return m


def gradient(top, bot, y0: float = 0, y1: float | None = None) -> Image.Image:
    """Vertical RGBA gradient, interpolating from y0 to y1 (icon-space coords)."""
    if y1 is None:
        y1 = BASE
    yy = np.arange(N, dtype=np.float32) / SS
    a = np.clip((yy - y0) / (y1 - y0), 0, 1)[:, None, None]
    arr = np.array(top, np.float32) * (1 - a) + np.array(bot, np.float32) * a
    arr = np.repeat(arr, N, axis=1)
    return Image.fromarray(arr.astype(np.uint8), "RGB").convert("RGBA")


def background() -> Image.Image:
    y, x = np.mgrid[0:N, 0:N].astype(np.float32)
    u = x / (N - 1)
    v = y / (N - 1)

    # Diagonal dark gradient: teal-charcoal at top-left to near-black bottom-right.
    t = np.clip(0.10 + 0.90 * (0.45 * u + 0.55 * v), 0, 1)
    c0 = np.array([20, 40, 44], np.float32)
    c1 = np.array([6, 10, 14], np.float32)
    img = c0 * (1 - t[..., None]) + c1 * t[..., None]

    # Mint glow upper-left.
    g1 = np.exp(-(((u - 0.20) ** 2 + (v - 0.14) ** 2) / (2 * 0.34**2)))
    img += g1[..., None] * np.array([20, 120, 102], np.float32) * 0.95
    # Cool blue glow lower-right.
    g2 = np.exp(-(((u - 0.88) ** 2 + (v - 0.92) ** 2) / (2 * 0.42**2)))
    img += g2[..., None] * np.array([18, 34, 78], np.float32) * 0.75

    # Vignette.
    d = np.sqrt((u - 0.5) ** 2 + (v - 0.5) ** 2)
    img *= (1 - 0.55 * np.clip((d - 0.22) / 0.52, 0, 1) ** 1.7)[..., None]

    # Dither to avoid banding after downsampling.
    rng = np.random.default_rng(7)
    img += rng.normal(0, 0.7, img.shape)
    return Image.fromarray(np.clip(img, 0, 255).astype(np.uint8), "RGB").convert("RGBA")


def controller_mask() -> Image.Image:
    """Union of a rounded pad body and two tilted grip ellipses, smoothed."""
    m = Image.new("L", (N, N), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle(
        (px(236), px(472), px(704), px(662)), radius=px(104), fill=255
    )
    for cx, angle in ((302, -22), (638, 22)):
        pts = []
        ca, sa = math.cos(math.radians(angle)), math.sin(math.radians(angle))
        for i in range(96):
            t = 2 * math.pi * i / 96
            ex, ey = 92 * math.cos(t), 120 * math.sin(t)
            x = cx + ex * ca - ey * sa
            y = 648 + ex * sa + ey * ca
            pts.append((px(x), px(y)))
        d.polygon(pts, fill=255)
    # Round the concave junctions between body and grips.
    m = m.filter(ImageFilter.GaussianBlur(px(10)))
    return m.point(lambda v: 255 if v >= 128 else 0)


def mask_to_layer(mask: Image.Image, color) -> Image.Image:
    layer = Image.new("RGBA", (N, N), color + (0,))
    layer.putalpha(mask)
    return layer


def masked(layer: Image.Image, mask: Image.Image) -> Image.Image:
    a = ImageChops.multiply(layer.getchannel("A"), mask)
    out = layer.copy()
    out.putalpha(a)
    return out


def draw_icon() -> Image.Image:
    canvas = background()
    content = squircle_mask()

    # --- Faint concentric rings behind the glyph for depth ---
    rings = Image.new("L", (N, N), 0)
    dr = ImageDraw.Draw(rings)
    for r, w, a in ((330, 2.2, 20), (392, 1.6, 12)):
        dr.ellipse(
            (px(470 - r), px(560 - r), px(470 + r), px(560 + r)),
            outline=a,
            width=max(1, px(w)),
        )
    rings = rings.filter(ImageFilter.GaussianBlur(px(1.2)))
    canvas = Image.alpha_composite(canvas, mask_to_layer(rings, MINT))

    # --- Controller silhouette ---
    ctrl_mask = controller_mask()

    # Soft drop shadow.
    shadow = Image.new("L", (N, N), 0)
    shadow.paste(ctrl_mask, (0, px(22)))
    shadow = shadow.filter(ImageFilter.GaussianBlur(px(20)))
    shadow = shadow.point(lambda v: int(v * 0.55))
    canvas = Image.alpha_composite(canvas, mask_to_layer(shadow, (0, 0, 0)))

    # White-to-silver vertical gradient body.
    body = gradient((255, 255, 255), (190, 207, 216), 450, 780)
    body.putalpha(ctrl_mask)
    # Slight top-to-bottom darkening near the bottom edge for volume.
    shade = Image.new("L", (N, N), 0)
    sd = ImageDraw.Draw(shade)
    for i in range(180 * SS):
        yy = N - i
        if 0 <= yy < N:
            alpha = int(38 * (i / (180 * SS)) ** 1.5)
            sd.line((0, yy, N, yy), fill=alpha)
    shade = ImageChops.multiply(shade, ctrl_mask)
    body = Image.alpha_composite(body, mask_to_layer(shade, (8, 20, 26)))
    canvas = Image.alpha_composite(canvas, body)

    # Thin rim highlight along the silhouette edge.
    eroded = ctrl_mask.filter(ImageFilter.MinFilter(9))
    rim = ImageChops.subtract(ctrl_mask, eroded)
    rim = rim.filter(ImageFilter.GaussianBlur(px(1.6))).point(lambda v: int(v * 0.55))
    canvas = Image.alpha_composite(canvas, mask_to_layer(rim, (255, 255, 255)))

    # --- Controller features (clipped to the body) ---
    features = Image.new("L", (N, N), 0)
    fd = ImageDraw.Draw(features)

    def circle(cx, cy, r, fill=255):
        fd.ellipse((px(cx - r), px(cy - r), px(cx + r), px(cy + r)), fill=fill)

    def rounded(x0, y0, x1, y1, r, fill=255):
        fd.rounded_rectangle((px(x0), px(y0), px(x1), px(y1)), radius=px(r), fill=fill)

    # Sticks: dark discs, mint ring + center dot.
    for sx in (345, 595):
        circle(sx, 536, 42)

    # D-pad.
    rounded(345 - 44, 628 - 13, 345 + 44, 628 + 13, 9)
    rounded(345 - 13, 628 - 44, 345 + 13, 628 + 44, 9)

    # Menu pill buttons.
    rounded(446, 580, 472, 590, 5, fill=190)
    rounded(492, 580, 518, 590, 5, fill=190)

    features = masked(mask_to_layer(features, (13, 24, 28)), ctrl_mask)
    canvas = Image.alpha_composite(canvas, features)

    # Mint accents on the sticks.
    accents = Image.new("L", (N, N), 0)
    ad = ImageDraw.Draw(accents)
    for sx in (345, 595):
        ad.ellipse(
            (px(sx - 27), px(536 - 27), px(sx + 27), px(536 + 27)),
            outline=255,
            width=max(1, px(4.5)),
        )
        ad.ellipse(
            (px(sx - 7), px(536 - 7), px(sx + 7), px(536 + 7)),
            fill=255,
        )
    accents = masked(mask_to_layer(accents, MINT), ctrl_mask)
    canvas = Image.alpha_composite(canvas, accents)

    # Face buttons: small colored dots in a diamond (Y/B/A/X).
    btn_colors = {
        (595, 596): (242, 211, 90),   # Y
        (627, 628): (255, 106, 106),  # B
        (595, 660): (102, 227, 126),  # A
        (563, 628): (106, 168, 255),  # X
    }
    for (bx, by), col in btn_colors.items():
        bmask = Image.new("L", (N, N), 0)
        ImageDraw.Draw(bmask).ellipse(
            (px(bx - 13), px(by - 13), px(bx + 13), px(by + 13)), fill=255
        )
        bmask = ImageChops.multiply(bmask, ctrl_mask)
        canvas = Image.alpha_composite(canvas, mask_to_layer(bmask, col))

    # --- Cursor ---
    cursor_pts = [(0, 0), (0, 168), (44, 130), (76, 196), (104, 182), (72, 116), (124, 116)]
    scale = 1.24
    ox, oy = 700, 240
    cpoly = [(px(ox + x * scale), px(oy + y * scale)) for x, y in cursor_pts]

    cmask = Image.new("L", (N, N), 0)
    ImageDraw.Draw(cmask).polygon(cpoly, fill=255)

    # Mint glow behind the cursor.
    glow = cmask.filter(ImageFilter.GaussianBlur(px(26)))
    glow = glow.point(lambda v: int(v * 0.38))
    canvas = Image.alpha_composite(canvas, mask_to_layer(glow, MINT))

    # Shadow.
    cshadow = Image.new("L", (N, N), 0)
    cshadow.paste(cmask, (0, px(18)))
    cshadow = cshadow.filter(ImageFilter.GaussianBlur(px(16)))
    cshadow = cshadow.point(lambda v: int(v * 0.6))
    canvas = Image.alpha_composite(canvas, mask_to_layer(cshadow, (0, 0, 0)))

    # Cursor fill with mint gradient.
    cfill = gradient((183, 255, 236), (48, 205, 177), 280, 540)
    cfill.putalpha(cmask)
    canvas = Image.alpha_composite(canvas, cfill)

    # Dark outline.
    outline = Image.new("L", (N, N), 0)
    ImageDraw.Draw(outline).line(cpoly + [cpoly[0]], fill=235, width=max(1, px(6)))
    canvas = Image.alpha_composite(canvas, mask_to_layer(outline, (8, 18, 22)))

    # --- Inner rim highlight of the squircle ---
    inner = squircle_mask(inset=5)
    edge = ImageChops.subtract(content, inner)
    edge = edge.filter(ImageFilter.GaussianBlur(px(1.0))).point(lambda v: int(v * 0.32))
    canvas = Image.alpha_composite(canvas, mask_to_layer(edge, (255, 255, 255)))

    # Clip everything to the squircle (transparent corners).
    canvas.putalpha(ImageChops.multiply(canvas.getchannel("A"), content))
    return canvas.resize((BASE, BASE), Image.LANCZOS)


def save(master: Image.Image):
    png_path = os.path.join(OUT_DIR, "icon-1024.png")
    master.save(png_path)

    iconset = os.path.join(OUT_DIR, "AppIcon.iconset")
    if os.path.isdir(iconset):
        shutil.rmtree(iconset)
    os.makedirs(iconset)
    specs = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
    ]
    for name, size in specs:
        master.resize((size, size), Image.LANCZOS).save(os.path.join(iconset, name))

    icns = os.path.join(OUT_DIR, "AppIcon.icns")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", icns], check=True)
    print(f"wrote {png_path}")
    print(f"wrote {icns}")
    # Keep the .iconset for inspection? Remove it to keep the repo tidy.
    shutil.rmtree(iconset)


if __name__ == "__main__":
    save(draw_icon())
