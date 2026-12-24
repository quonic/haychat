#!/usr/bin/env python3
"""Checks with other programs' code that cleaning a colour profile changes no colour (#302).

    odin build dev/tools/picture-fuzz -out:/tmp/picture-fuzz
    dev/tools/picture-profile-check.py /tmp/picture-fuzz FILE_OR_DIRECTORY...

Not part of the tests: it needs Pillow with LittleCMS and NumPy, and real profiles, most of which
nobody may pass on. A good collection is the directory "profiles" of
https://skia.googlesource.com/skcms. Takes .icc and .icm files, and pictures with a profile.

Puts each profile into a JPEG, a PNG, a WebP and a GIF file (as many of them as can hold it),
has HayChat remove the details, and takes the profile out again with Pillow or, for GIF, by hand.
Then LittleCMS converts the same colours with the old and the new one, in both directions and with
every intent: the results must be the same to the last bit. Nothing that LittleCMS finds in the old
profile as a name, a date or a copyright line may be left.
"""

import io
import os
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

import numpy
from PIL import Image, ImageCms

MODES = {b"RGB ": "RGB", b"CMYK": "CMYK", b"GRAY": "L", b"Lab ": "LAB"}
SUFFIXES = (".icc", ".icm")


def colours(mode):
    """Every corner, the greys and 30,000 colours in between."""
    count = len(Image.new(mode, (1, 1)).tobytes())
    corners = numpy.indices((2,) * count).reshape(count, -1).T * 255
    greys = numpy.repeat(numpy.arange(256)[:, None], count, axis=1)
    between = numpy.random.default_rng(302).integers(0, 256, (30000, count))
    data = numpy.concatenate([corners, greys, between]).astype(numpy.uint8)
    return Image.frombytes(mode, (len(data), 1), data.tobytes())


def convert(profile, mode):
    """What LittleCMS makes of the colours: bytes, or the error, for each direction and intent."""
    lab = ImageCms.createProfile("LAB")
    results = {}
    for intent in range(4):
        for direction in ("from", "to"):
            try:
                own = ImageCms.ImageCmsProfile(io.BytesIO(profile))
                pair, modes = ((own, lab), (mode, "LAB"))
                if direction == "to":
                    pair, modes = ((lab, own), ("LAB", mode))
                for flags in (0, ImageCms.Flags.BLACKPOINTCOMPENSATION):
                    transform = ImageCms.buildTransform(
                        *pair, *modes, renderingIntent=intent, flags=flags
                    )
                    given = colours(modes[0])
                    converted = Image.new(modes[1], given.size)
                    # applyTransform would also write the profile again, which fails for some.
                    transform.transform.apply(given.getim(), converted.getim())
                    results[intent, direction, int(flags)] = converted.tobytes()
            except ImageCms.PyCMSError as error:
                results[intent, direction] = str(error)
    return results


def gif_with(profile):
    out = io.BytesIO()
    Image.new("P", (4, 4)).save(out, "GIF")
    data = out.getvalue()
    table = 13 + (3 << ((data[10] & 7) + 1) if data[10] & 0x80 else 0)
    runs = b"".join(
        bytes([len(profile[at : at + 255])]) + profile[at : at + 255]
        for at in range(0, len(profile), 255)
    )
    return b"GIF89a" + data[6:table] + b"\x21\xff\x0bICCRGBG1012" + runs + b"\0" + data[table:]


def gif_profile(data):
    at = data.index(b"ICCRGBG1012") + 11
    profile = b""
    while data[at]:
        profile += data[at + 1 : at + 1 + data[at]]
        at += 1 + data[at]
    return profile


def pictures(profile, mode):
    """(format, file) for each format that can hold the profile."""
    kinds = {"JPEG": mode if mode in ("RGB", "CMYK", "L") else "RGB"}
    if mode in ("RGB", "L"):
        kinds["PNG"] = mode
    kinds["WEBP"] = "RGB"
    for kind, picture_mode in kinds.items():
        out = io.BytesIO()
        Image.new(picture_mode, (4, 4)).save(out, kind, icc_profile=profile)
        yield kind, out.getvalue()
    yield "GIF", gif_with(profile)


TEXTS = (
    "profile_description", "copyright", "manufacturer", "model", "viewing_condition", "target",
    "screening_description", "header_manufacturer", "header_model",
)


def names(profile):
    """What LittleCMS reads from a profile besides colours."""
    try:
        opened = ImageCms.ImageCmsProfile(io.BytesIO(profile)).profile
    except OSError:
        return set()
    found = set()
    for name in TEXTS:
        try:
            # The last two are four bytes, zeros for none.
            text = (getattr(opened, name) or "").strip(" \0")
        except ValueError:  # Bytes that Pillow cannot make a text of.
            continue
        if len(text) > 3:
            found.add(text)
    return found


def check(cleaner, name, profile, directory):
    mode = MODES.get(profile[16:20])
    if len(profile) < 132 or mode is None:
        return f"-  {name}: not a kind LittleCMS converts here"
    size = struct.unpack(">I", profile[:4])[0]
    cleaned = {}
    for kind, data in pictures(profile, mode):
        path = os.path.join(directory, f"{abs(hash(name))}.{kind}")
        with open(path, "wb") as file:
            file.write(data)
        run = subprocess.run([cleaner, "clean", path, path + ".clean"], capture_output=True)
        os.remove(path)
        if run.returncode != 0:
            reason = run.stderr.decode().strip().rsplit(": ", 1)[-1]
            cleaned[kind] = f"refused ({reason})"
            continue
        with open(path + ".clean", "rb") as file:
            data = file.read()
        os.remove(path + ".clean")
        if kind == "GIF":
            cleaned[kind] = gif_profile(data)
        else:
            cleaned[kind] = Image.open(io.BytesIO(data)).info.get("icc_profile")
    if len(set(cleaned.values())) != 1:
        return f"!! {name}: not the same in all formats: {[*cleaned]}"
    after = next(iter(cleaned.values()))
    if isinstance(after, str):
        return f"?  {name}: {after}"
    if len(after) != len(profile):
        return f"!! {name}: {len(profile)} bytes became {len(after)}"
    before = convert(profile, mode)
    if convert(after, mode) != before:
        return f"!! {name}: other colours"
    converted = sum(isinstance(result, bytes) for result in before.values())
    for text in names(profile):
        if text.encode() in after or text.encode("utf-16-be") in after:
            return f"!! {name}: {text!r} is still there"
    if names(after):
        return f"!! {name}: says {names(after)}"
    changed = sum(a != b for a, b in zip(profile, after))
    line = f"ok {name}: {len(cleaned)} formats, {converted} conversions, {changed} bytes changed"
    if size != len(profile):
        line += f", {len(profile) - size} bytes behind it"
    return line


def profiles(paths):
    for path in paths:
        files = [path]
        if os.path.isdir(path):
            files = sorted(
                os.path.join(at, name) for at, _, names in os.walk(path) for name in names
            )
        for file in files:
            if file.lower().endswith(SUFFIXES):
                with open(file, "rb") as opened:
                    yield file, opened.read()
            elif not os.path.isdir(path) or file.lower().endswith((".jpg", ".png", ".webp")):
                try:
                    profile = Image.open(file).info.get("icc_profile")
                except OSError:
                    continue
                if profile:
                    yield file, profile


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as directory, ThreadPoolExecutor(4) as pool:
        found = {}
        for name, profile in profiles(sys.argv[2:]):
            found.setdefault(profile, name)
        lines = [
            *pool.map(
                lambda item: check(sys.argv[1], item[1], item[0], directory), found.items()
            )
        ]
    print("\n".join(lines))
    kinds = [line[:2].strip() for line in lines]
    print(f"{kinds.count('ok')} the same, {kinds.count('?')} refused, {kinds.count('-')} left out, "
          f"{kinds.count('!!')} WRONG")
    sys.exit(1 if "!!" in kinds else 0)


main()
