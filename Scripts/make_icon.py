#!/usr/bin/env python3
"""Generate the ImmiCloud app icon.

macOS 26/27 look: a white squircle plate, a Photos-style colour fan, and a centred
*flat* blue glass cloud sitting on top of it. The cloud is a solid, deep blue pane
with a single light rim — no gloss, no gradient, no specular — and it casts one soft
shadow down and to the right (45°), which is what makes it read as floating above the
wheel rather than printed on it.

Everything is drawn at 3x and downsampled, which keeps edges smooth without numpy.
Writes the full 16–1024 iconset into Assets.xcassets and a 1024 preview in /tmp.
"""

import colorsys

from PIL import Image, ImageChops, ImageDraw, ImageFilter

S = 3072                      # supersampled canvas (3x of 1024)
K = S / 1024.0                # design space -> canvas scale
OUT = "ImmiCloud/Assets.xcassets/AppIcon.appiconset"

CLOUD_WIDTH = 0.585           # fraction of the icon width
FAN_RADIUS = 580              # design units: bigger than the plate, so the wheel
                              # is the background and the squircle clips it

# Flat glass palette — a lighter, airier blue than the first release: the cloud sits
# on a saturated fan, and lifting its value (and dropping its opacity a touch) keeps
# the silhouette readable without turning it into a grey slab.
CLOUD_FILL = (22, 86, 198)
CLOUD_ALPHA = 212             # still lets a hint of the fan through, but reads solid
RIM_LIGHT = (154, 198, 255)
SHADOW_COLOR = (12, 32, 82)


def sc(v):
    return int(round(v * K))


def odd(v):
    """Rank filters require an odd kernel size."""
    v = int(v)
    return v if v % 2 == 1 else v + 1


def squircle_mask(inset, exponent=5.0):
    """True squircle (superellipse) — Apple's continuous corner, not a rounded rect."""
    n = 512                                     # coarse grid, then smooth upscale
    mask = Image.new("L", (n, n), 0)
    d = ImageDraw.Draw(mask)
    a = b = n / 2.0
    for y in range(n):
        yy = (y + 0.5 - n / 2.0) / b
        if abs(yy) >= 1:
            continue
        extent = a * (1.0 - abs(yy) ** exponent) ** (1.0 / exponent)
        d.line([(n / 2.0 - extent, y + 0.5), (n / 2.0 + extent, y + 0.5)], fill=255)
    mask = mask.resize((S, S), Image.LANCZOS)
    if inset:
        inner = S - 2 * sc(inset)
        shrunk = mask.resize((inner, inner), Image.LANCZOS)
        mask = Image.new("L", (S, S), 0)
        mask.paste(shrunk, (sc(inset), sc(inset)))
    return mask


def vertical_gradient(size, top, bottom):
    grad = Image.new("RGB", (1, size), top)
    d = ImageDraw.Draw(grad)
    for y in range(size):
        t = y / max(1, size - 1)
        d.point((0, y), tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return grad.resize((size, size))


def make_fan():
    """Photos-style colour fan, rendered as a *liquid glass* disc.

    Vivid translucent petals sit under a glass layer: a refracted band at the rim, a
    broad specular sweep across the upper half, a cool inner shade along the bottom and
    a bright rim highlight. Without the glass layer the disc reads as flat confetti.
    """
    cx = cy = S / 2
    r = sc(FAN_RADIUS)
    bbox = [cx - r, cy - r, cx + r, cy + r]

    disc = Image.new("L", (S, S), 0)
    ImageDraw.Draw(disc).ellipse(bbox, fill=255)
    clear = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # 1. petals — flat, saturated, translucent: same material as the cloud, no gloss
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    petals = 12
    step = 360.0 / petals
    overlap = 0.0            # panes butt exactly; the seam line draws the joint
    starts = []
    for i in range(petals):
        hue = (0.97 + i / petals) % 1.0          # start at magenta-red, sweep the wheel
        rgb = colorsys.hsv_to_rgb(hue, 0.72, 1.0)
        color = tuple(int(c * 255) for c in rgb) + (198,)
        start = i * step - 90 - overlap / 2
        starts.append(start)
        d.pieslice(bbox, start, start + step + overlap, fill=color)

    # 2. pane edges: one thin light line per seam, like the single rim on the cloud
    seams = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ds = ImageDraw.Draw(seams)
    for start in starts:
        ds.arc(bbox, start, start + 0.9, fill=(255, 255, 255, 182), width=sc(3))
    layer = Image.alpha_composite(layer, seams)

    # 3. one light rim around the disc — flat, no bevel, no inner shade, no specular
    ring = ImageChops.subtract(disc, disc.filter(ImageFilter.MinFilter(odd(sc(6)))))
    ring_layer = Image.new("RGBA", (S, S), (172, 208, 255, 0))
    ring_layer.putalpha(ring.point(lambda v: int(v * 0.60)))
    layer = Image.alpha_composite(layer, ring_layer)

    return layer.filter(ImageFilter.GaussianBlur(sc(0.6)))


def cloud_mask():
    """Cloud silhouette on its own canvas, then cropped and re-centred exactly."""
    m = Image.new("L", (S, S), 0)
    d = ImageDraw.Draw(m)
    d.ellipse([sc(318), sc(300), sc(706), sc(688)], fill=255)     # main puff
    d.ellipse([sc(196), sc(430), sc(470), sc(704)], fill=255)     # left puff
    d.ellipse([sc(560), sc(430), sc(824), sc(694)], fill=255)     # right puff
    d.rounded_rectangle([sc(236), sc(516), sc(786), sc(716)], radius=sc(96), fill=255)
    d.ellipse([sc(236), sc(560), sc(430), sc(754)], fill=255)     # left shoulder
    d.ellipse([sc(600), sc(560), sc(794), sc(754)], fill=255)     # right shoulder

    bbox = m.getbbox()
    cropped = m.crop(bbox)
    target_w = sc(CLOUD_WIDTH * 1024)
    scale = target_w / cropped.width
    cropped = cropped.resize((target_w, max(1, int(cropped.height * scale))), Image.LANCZOS)
    canvas = Image.new("L", (S, S), 0)
    canvas.paste(cropped, ((S - cropped.width) // 2, (S - cropped.height) // 2))
    return canvas


def shadow(mask, dx, dy, blur, alpha):
    """Flat drop shadow, offset down-and-right (45°) to lift the cloud off the plate."""
    shifted = Image.new("L", (S, S), 0)
    shifted.paste(mask, (sc(dx), sc(dy)))
    layer = Image.new("RGBA", (S, S), SHADOW_COLOR + (0,))
    layer.putalpha(shifted.filter(ImageFilter.GaussianBlur(sc(blur)))
                         .point(lambda v: int(v * alpha)))
    return layer


def make_cloud(mask):
    """Flat blue glass: one solid fill plus a single light rim. No gradients at all."""
    alpha = mask.point(lambda v: int(v * CLOUD_ALPHA / 255.0))
    body = Image.new("RGBA", (S, S), CLOUD_FILL + (0,))
    body.putalpha(alpha)

    # Uniform inner rim — a pane of glass has one edge, not a highlight and a shadow.
    rim = ImageChops.subtract(mask, mask.filter(ImageFilter.MinFilter(odd(sc(7)))))
    rim = rim.filter(ImageFilter.GaussianBlur(sc(1.0)))
    rim_layer = Image.new("RGBA", (S, S), RIM_LIGHT + (0,))
    rim_layer.putalpha(rim.point(lambda v: int(v * 0.62)))
    return Image.alpha_composite(body, rim_layer)


def main():
    shape = squircle_mask(62)

    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # white glass plate
    plate = vertical_gradient(S, (255, 255, 255), (241, 246, 254)).convert("RGBA")
    plate.putalpha(shape)
    canvas = Image.alpha_composite(canvas, plate)

    # soft sheen inside the plate
    sheen = Image.new("L", (S, S), 0)
    ImageDraw.Draw(sheen).ellipse([sc(90), sc(-140), sc(940), sc(420)], fill=90)
    sheen = Image.composite(sheen.filter(ImageFilter.GaussianBlur(sc(90))),
                            Image.new("L", (S, S), 0), shape)
    sheen_layer = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    sheen_layer.putalpha(sheen)
    canvas = Image.alpha_composite(canvas, sheen_layer)

    # colour fan is now the background: full bleed, clipped to the squircle
    fan = make_fan()
    fan.putalpha(ImageChops.multiply(fan.getchannel("A"), shape))
    canvas = Image.alpha_composite(canvas, fan)

    mask = cloud_mask()
    # One wide soft shadow plus a tight contact shadow, both at 45° down-right.
    canvas = Image.alpha_composite(canvas, shadow(mask, 64, 64, 30, 0.26))
    canvas = Image.alpha_composite(canvas, shadow(mask, 22, 22, 9, 0.34))
    canvas = Image.alpha_composite(canvas, make_cloud(mask))

    # thin glass edge on the plate
    edge = ImageChops.subtract(shape, shape.filter(ImageFilter.MinFilter(odd(sc(3)))))
    edge_layer = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    edge_layer.putalpha(edge.filter(ImageFilter.GaussianBlur(sc(0.8))).point(lambda v: int(v * 0.60)))
    canvas = Image.alpha_composite(canvas, edge_layer)

    master = canvas.resize((1024, 1024), Image.LANCZOS)
    sizes = {
        "icon_16x16.png": 16, "icon_16x16@2x.png": 32,
        "icon_32x32.png": 32, "icon_32x32@2x.png": 64,
        "icon_128x128.png": 128, "icon_128x128@2x.png": 256,
        "icon_256x256.png": 256, "icon_256x256@2x.png": 512,
        "icon_512x512.png": 512, "icon_512x512@2x.png": 1024,
    }
    for name, size in sizes.items():
        master.resize((size, size), Image.LANCZOS).save(f"{OUT}/{name}")
    master.save("/tmp/immicloud-icon-1024.png")
    print("wrote", OUT, "and /tmp/immicloud-icon-1024.png")


if __name__ == "__main__":
    main()
