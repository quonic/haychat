#!/usr/bin/env python3
"""Makes the picture decoder's test pictures (#142): picture-decoder/testdata/.

Every picture is drawn here, so the repository contains nobody's photos. NAME.rgba holds the
pixels Pillow reads from NAME.EXT (8-bit RGBA, all pictures of an animation one after the
other), which picture-decoder/decode_test.odin compares with the decoder's own. The files are
committed: the tests need neither Python nor Pillow. Run it again only to add a picture:

    python3 -I dev/tools/picture-testdata.py picture-decoder/testdata

Needs Pillow and numpy (last run with Pillow 12.3.0 and numpy 2.5.5).
"""
import io
import os
import struct
import sys
import zlib

import numpy as np
from PIL import Image, ImageDraw, ImageSequence

WIDTH, HEIGHT = 32, 24
CHECK_COLOUR = (200, 90, 40)
out = sys.argv[1]
os.makedirs(out, exist_ok=True)


def write(name, data):
    with open(os.path.join(out, name), "wb") as file:
        file.write(data)


def expect(name, pictures):
    write(name + ".rgba", b"".join(p.convert("RGBA").tobytes() for p in pictures))


def scene(shift=0):
    """Gradients, a disc and a different colour in every corner, so a turn is noticed."""
    y, x = np.mgrid[0:HEIGHT, 0:WIDTH].astype(np.float64)
    red = 40 + 5 * x + 2 * y
    green = 200 - 6 * y
    blue = 60 + 60 * np.sin((x + y) / 9)
    picture = Image.fromarray(np.clip(np.stack([red, green, blue], -1), 0, 255).astype(np.uint8))
    draw = ImageDraw.Draw(picture)
    draw.ellipse((8 + shift, 5, 20 + shift, 17), fill=(250, 220, 40))
    draw.rectangle((0, 0, 6, 5), fill=(255, 0, 0))
    draw.rectangle((WIDTH - 7, 0, WIDTH, 5), fill=(0, 255, 0))
    draw.rectangle((0, HEIGHT - 6, 6, HEIGHT), fill=(0, 0, 255))
    return picture


def with_alpha(picture):
    alpha = np.linspace(0, 255, WIDTH)[None, :].repeat(HEIGHT, 0).astype(np.uint8)
    picture = picture.convert("RGBA")
    picture.putalpha(Image.fromarray(alpha))
    return picture


def saved(picture, kind, **options):
    file = io.BytesIO()
    picture.save(file, kind, **options)
    return file.getvalue()


# ---- PNG. Pillow writes neither 16-bit colour nor interlaced files, so this does.
def png(width, height, depth, colour_type, rows, interlaced=False, extra=b""):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(
            ">I", zlib.crc32(kind + body))

    head = struct.pack(">IIBBBBB", width, height, depth, colour_type, 0, 0, interlaced)
    data = zlib.compress(b"".join(b"\0" + row for row in rows), 9)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", head) + extra + chunk(b"IDAT", data)
            + chunk(b"IEND", b""))


def png_chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


base = scene()
clear = with_alpha(base)
array = np.asarray(base)
for name, picture in {
    "rgb": base,
    "rgba": clear,
    "gray": base.convert("L"),
    "gray-alpha": clear.convert("LA"),
    "palette": base.quantize(60),
    "bit": base.convert("1"),
}.items():
    write(f"png-{name}.png", saved(picture, "PNG", optimize=True))
    expect(f"png-{name}", [picture])

transparent = base.quantize(16)
write("png-palette-alpha.png", saved(transparent, "PNG", transparency=bytes(range(0, 256, 16))))
expect("png-palette-alpha", [Image.open(os.path.join(out, "png-palette-alpha.png"))])

wide = (array.astype(np.uint16) << 8 | 0x5A).astype(">u2")
write("png-16bit.png", png(WIDTH, HEIGHT, 16, 2, [row.tobytes() for row in wide]))
expect("png-16bit", [base])

key = tuple(int(v) for v in array[0, 0])
write("png-key-colour.png", png(WIDTH, HEIGHT, 8, 2, [row.tobytes() for row in array],
                                extra=png_chunk(b"tRNS", struct.pack(">HHH", *key))))
keyed = np.dstack([array, np.where((array == key).all(-1), 0, 255).astype(np.uint8)])
expect("png-key-colour", [Image.fromarray(keyed)])

passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2),
          (0, 1, 1, 2)]
rows = [row.tobytes() for x, y, dx, dy in passes for row in array[y::dy, x::dx]]
write("png-interlaced.png", png(WIDTH, HEIGHT, 8, 2, rows, interlaced=True))
expect("png-interlaced", [base])

# ---- JPEG
for name, picture, options in [
    ("420", base, {"quality": 90}),
    ("444", base, {"quality": 95, "subsampling": 0}),
    ("progressive", base, {"quality": 90, "progressive": True}),
    ("gray", base.convert("L"), {"quality": 90}),
    ("cmyk", base.convert("CMYK"), {"quality": 95}),
    ("restart", base, {"quality": 90, "restart_marker_blocks": 1}),
]:
    data = saved(picture, "JPEG", **options)
    write(f"jpeg-{name}.jpg", data)
    expect(f"jpeg-{name}", [Image.open(io.BytesIO(data)).convert("RGB")])

# The same scene stored in all eight ways; turned upright they all look alike.
back = {1: None, 2: Image.Transpose.FLIP_LEFT_RIGHT, 3: Image.Transpose.ROTATE_180,
        4: Image.Transpose.FLIP_TOP_BOTTOM, 5: Image.Transpose.TRANSPOSE,
        6: Image.Transpose.ROTATE_90, 7: Image.Transpose.TRANSVERSE,
        8: Image.Transpose.ROTATE_270}
for orientation, turn in back.items():
    exif = Image.Exif()
    exif[0x010F] = "HayChat test"
    exif[0x0112] = orientation
    stored = base if turn is None else base.transpose(turn)
    write(f"jpeg-orientation-{orientation}.jpg",
          saved(stored, "JPEG", quality=95, subsampling=0, exif=exif))
expect("jpeg-orientation", [base])

# ---- GIF
write("gif-still.gif", saved(base.quantize(64), "GIF", interlace=0))
write("gif-interlaced.gif", saved(base.quantize(64), "GIF", interlace=1))
for name in ("gif-still", "gif-interlaced"):
    expect(name, [Image.open(os.path.join(out, name + ".gif"))])


def ghosts(count):
    """Discs that move over a transparent background."""
    pictures = []
    for index in range(count):
        picture = Image.new("RGBA", (WIDTH, HEIGHT))
        ImageDraw.Draw(picture).ellipse(
            (index * 5, index * 2, index * 5 + 11, index * 2 + 11), fill=(255, 40 * index, 0, 255))
        pictures.append(picture)
    return pictures


def holed(picture):
    """Without a transparent colour in a picture, Pillow clears it to the file's background
    colour, where browsers and HayChat clear it to transparent. (It also takes disposal 0 for
    the one before, where they take it for 1, so 0 follows 1 below.)"""
    picture = picture.convert("RGBA")
    picture.paste((0, 0, 0, 0), (12, 9, 16, 13))
    return picture


moving = [scene(shift * 3) for shift in range(4)]
for name, pictures, options in [
    ("keep", moving, {"disposal": 1, "duration": [40, 70, 10, 200]}),
    ("background", ghosts(4), {"disposal": 2, "duration": 80}),
    ("previous", ghosts(4), {"disposal": 3, "duration": 80}),
    ("mixed", [holed(p) for p in moving[:2]] + ghosts(3), {"disposal": [1, 0, 3, 2, 1], "duration": 20}),
]:
    write(f"gif-{name}.gif", saved(pictures[0], "GIF", save_all=True,
                                   append_images=pictures[1:], loop=0, **options))
    expect(f"gif-{name}", [frame.convert("RGBA") for frame in ImageSequence.Iterator(
        Image.open(os.path.join(out, f"gif-{name}.gif")))])

# ---- WebP. The animations show their first picture; the second one's is a part of the canvas.
for name, picture, options in [
    ("lossy", base, {"quality": 90}),
    ("lossless", base, {"lossless": True}),
    ("lossy-alpha", clear, {"quality": 90}),
    ("lossless-alpha", clear, {"lossless": True, "exact": True}),
]:
    data = saved(picture, "WEBP", **options)
    write(f"webp-{name}.webp", data)
    expect(f"webp-{name}", [Image.open(io.BytesIO(data))])
for name, pictures, options in [
    ("animated", moving, {"quality": 90}),
    ("animated-part", ghosts(3)[1:], {"lossless": True, "minimize_size": True}),
]:
    data = saved(pictures[0], "WEBP", save_all=True, append_images=pictures[1:], duration=80,
                 loop=0, **options)
    write(f"webp-{name}.webp", data)
    expect(f"webp-{name}", [Image.open(io.BytesIO(data))])

# ---- Shrinking: png-rgba.png in a box of 13 x 13, averaged with exact fractions of pixels.
target_width, target_height = 13, HEIGHT * 13 // WIDTH


def weights(length, target):
    edges = np.arange(target + 1) * length / target
    pixels = np.arange(length)
    return np.clip(np.minimum(edges[1:, None], pixels + 1) - np.maximum(edges[:-1, None], pixels),
                   0, None)


values = np.asarray(clear).astype(np.float64)
values[..., :3] *= values[..., 3:]
across, down = weights(WIDTH, target_width), weights(HEIGHT, target_height)
small = np.einsum("yi,xj,ijc->yxc", down, across, values)
alpha = small[..., 3:]
small[..., :3] = np.divide(small[..., :3], alpha, out=np.zeros_like(small[..., :3]),
                           where=alpha > 0)
small[..., 3:] = alpha / (across.sum(1)[0] * down.sum(1)[0])
write("shrink.rgba", np.floor(small + 0.5).astype(np.uint8).tobytes())

# ---- The decoder's own four pictures for the client's check.
plain = Image.new("RGB", (8, 8), CHECK_COLOUR)
write("check.png", saved(plain, "PNG", optimize=True))
write("check.jpg", saved(plain, "JPEG", quality=95, subsampling=0, optimize=True))
write("check.gif", saved(plain.quantize(2), "GIF"))
write("check.webp", saved(plain, "WEBP", quality=95))
