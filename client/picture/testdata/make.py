#!/usr/bin/env python3
"""Makes the picture files in this directory (HayChat's own, free of any licence).

Needs Pillow, ImageMagick with WebP, and ffmpeg with libwebp. The tests use the committed files:
run this only to change them, and look at the result before committing it. Every detail that must
not survive holds the word SECRET, so a test can look for it. NAME.clean.EXT is what cleaning
NAME.EXT must give, put together here from what the encoder wrote, without HayChat's code.

The colour profiles come first: make-profiles.sh says where screen.icc, monitor.icc, camera.icc and
display-p3.icc are from. dev/tools/picture-profile-check.py compares the colours they give before
and after cleaning.
"""

import io
import os
import struct
import subprocess
import tempfile
import zlib

from PIL import Image, ImageCms, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
WIDTH, HEIGHT = 24, 16


def picture(shift=0, mode="RGB"):
    """A picture without any symmetry, so a wrong turn shows."""
    image = Image.new(mode, (WIDTH, HEIGHT))
    for x in range(WIDTH):
        for y in range(HEIGHT):
            value = ((x * 10 + shift) % 256, y * 15, (x * y + shift) % 256, 255 - x * 8)
            image.putpixel((x, y), value[: len(mode)])
    ImageDraw.Draw(image).rectangle((1, 1, 5, 3), fill="white")
    return image


def directory(entries, start, order, following=0):
    """One TIFF directory at start: entries of (tag, type, count, value or bytes)."""
    entries = sorted(entries)
    data_start = start + 2 + 12 * len(entries) + 4
    out, data = struct.pack(order + "H", len(entries)), b""
    for tag, kind, count, value in entries:
        out += struct.pack(order + "HHI", tag, kind, count)
        if isinstance(value, bytes) and len(value) > 4:
            out += struct.pack(order + "I", data_start + len(data))
            data += value + b"\0" * (len(value) % 2)
        elif isinstance(value, bytes):
            out += value.ljust(4, b"\0")
        elif kind == 3:
            out += struct.pack(order + "HH", value, 0)
        else:
            out += struct.pack(order + "I", value)
    return out + struct.pack(order + "I", following) + data


def text(tag, value):
    value = value.encode() + b"\0"
    return (tag, 2, len(value), value)


def exif(orientation, order="<", thumbnail=True):
    """What a phone writes: camera, serial number, time, place, maker notes and a thumbnail."""
    small = io.BytesIO()
    picture(3).resize((8, 6)).save(small, "JPEG", comment="SECRET thumbnail comment")
    place = [
        (0, 1, 4, bytes([2, 3, 0, 0])),
        (1, 2, 2, b"N\0"),
        (2, 5, 3, struct.pack(order + "6I", 52, 1, 31, 1, 12, 1)),
        (3, 2, 2, b"E\0"),
        (4, 5, 3, struct.pack(order + "6I", 13, 1, 24, 1, 18, 1)),
        text(29, "SECRET:12:24"),
    ]
    camera = [
        text(0x9003, "SECRET:12:24 10:11:12"),
        (0x927C, 7, 40, b"SECRET maker note, serial 0123456789 abc"),
        text(0xA431, "SECRET-SERIAL-42"),
    ]
    main = [
        text(0x010F, "SECRET Phones"),
        text(0x0110, "SECRET Model 9"),
        (0x0112, 3, 1, orientation),
        text(0x0132, "SECRET:12:24 10:11:12"),
    ]
    # The offsets of the other directories are known once the first one's size is.
    size = len(directory(main + [(0x8769, 4, 1, 0), (0x8825, 4, 1, 0)], 8, order))
    camera_at = 8 + size
    camera_data = directory(camera, camera_at, order)
    place_at = camera_at + len(camera_data)
    place_data = directory(place, place_at, order)
    small_at = place_at + len(place_data)
    small_entries = [(0x0103, 3, 1, 6), (0x0201, 4, 1, 0), (0x0202, 4, 1, len(small.getvalue()))]
    small_data = b""
    if thumbnail:
        bytes_at = small_at + len(directory(small_entries, small_at, order))
        small_entries[1] = (0x0201, 4, 1, bytes_at)
        small_data = directory(small_entries, small_at, order) + small.getvalue()
    first = directory(
        main + [(0x8769, 4, 1, camera_at), (0x8825, 4, 1, place_at)],
        8,
        order,
        small_at if thumbnail else 0,
    )
    head = (b"II*\0" if order == "<" else b"MM\0*") + struct.pack(order + "I", 8)
    return head + first + camera_data + place_data + small_data


def turned(orientation):
    """The only EXIF a cleaned picture has."""
    return b"MM\0*\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0" + bytes([orientation]) + b"\0" * 6


XMP = (
    b'<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/">'
    b'<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description '
    b'xmlns:exif="http://ns.adobe.com/exif/1.0/" exif:GPSLatitude="SECRET 52,31.2N"/>'
    b"</rdf:RDF></x:xmpmeta><?xpacket end='w'?>"
)
IPTC = b"Photoshop 3.0\x008BIM\x04\x04\0\0\0\0\0\x14\x1c\x02\x5a\0\x0fSECRET Location"


def profile(name):
    with open(os.path.join(HERE, name), "rb") as file:
        return file.read()


# The tags of the profiles here that colours are computed from.
COLOUR_TAGS = "wtpt chad arts rXYZ gXYZ bXYZ rTRC gTRC bTRC A2B0 B2A0".split()


def clean_profile(data):
    """What has to be left of a profile: as long as before, with the colours where they were."""
    out = bytearray(len(data))
    # The length, the version, the kind of device with the colour spaces, and the signature.
    for start, end in ((0, 4), (8, 10), (12, 24), (36, 40)):
        out[start:end] = data[start:end]
    out[67] = data[67]  # the way of converting
    out[68:80] = struct.pack(">3I", 0xF6D6, 0x10000, 0xD32D)  # D50
    out[24:36] = struct.pack(">6H", 2000, 6, 1, 0, 0, 0)
    new = data[8] == 4
    translation = b"mluc" + bytes(4) + struct.pack(">II", 1, 12) + b"enUS"
    translation += struct.pack(">II", 6, 28) + "icc".encode("utf-16-be")
    count = struct.unpack(">I", data[128:132])[0]
    out[128:132] = data[128:132]
    colours = []
    for index in range(count):
        at = 132 + 12 * index
        name, (start, length) = data[at : at + 4], struct.unpack(">II", data[at + 4 : at + 12])
        content = b"text\0\0\0\0"
        if name.decode() in COLOUR_TAGS:
            colours.append((start, length))
            content = b""
        elif name == b"desc" and new:
            content = translation
        elif name == b"desc":
            content = b"desc" + bytes(4) + struct.pack(">I", 4) + b"icc\0"
        elif name == b"cprt":
            content = translation if new else b"text\0\0\0\0icc\0"
        else:
            name = b"no%02d" % index
        out[at : at + 12] = name + data[at + 4 : at + 12]
        assert len(content) <= length
        out[start : start + length] = content.ljust(length, b"\0")
    # Last, because the description of display-p3.icc lies partly under them.
    for start, length in colours:
        out[start : start + length] = data[start : start + length]
    return bytes(out)


def segment(code, data):
    return bytes([0xFF, code]) + struct.pack(">H", len(data) + 2) + data


def write(name, data):
    with open(os.path.join(HERE, name), "wb") as file:
        file.write(data)
    print(f"{name}: {len(data)} bytes")


def clean(name):
    return name.replace(".", ".clean.")


def jpeg_profile(content, order):
    """The segments of a profile, as many as order has numbers, written in that order."""
    size = -(-len(content) // len(order))
    parts = [content[index * size : (index + 1) * size] for index in range(len(order))]
    return b"".join(
        segment(0xE2, b"ICC_PROFILE\0" + bytes([number, len(order)]) + parts[number - 1])
        for number in order
    )


def jpeg(name, orientation, order, trailer, colours, profile_order, **options):
    out = io.BytesIO()
    picture().save(out, "JPEG", quality=85, **options)
    data = out.getvalue()
    # SOI and JFIF stay in front; the rest of the details follow the way phones write them.
    head = 2 + 2 + struct.unpack(">H", data[4:6])[0]
    details = segment(0xE1, b"Exif\0\0" + exif(orientation, order))
    details += segment(0xE1, b"http://ns.adobe.com/xap/1.0/\0" + XMP)
    details += segment(0xE2, b"MPF\0II*\0\x08\0\0\0SECRET list of further pictures")
    details += segment(0xED, IPTC) + segment(0xFE, b"SECRET comment")
    kept = jpeg_profile(profile(colours), profile_order)
    write(name, data[:head] + details + kept + data[head:] + trailer)
    turn = segment(0xE1, b"Exif\0\0" + turned(orientation))
    kept = jpeg_profile(clean_profile(profile(colours)), profile_order)
    write(clean(name), data[:head] + turn + kept + data[head:])


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png(name, orientation, colours, save):
    out = io.BytesIO()
    save(out)
    data = out.getvalue()
    before = after = b""
    if colours:
        before = chunk(b"iCCP", b"SECRET screen\0\0" + zlib.compress(profile(colours), 9))
        # The new one is not compressed.
        after = chunk(b"iCCP", b"icc\0\0" + zlib.compress(clean_profile(profile(colours)), 0))
    details = chunk(b"eXIf", exif(orientation, ">"))
    details += chunk(b"tEXt", b"Comment\0SECRET text")
    details += chunk(b"tIME", b"\x07\xea\x0c\x18\x0a\x0b\x0c")
    details += chunk(b"zTXt", b"Raw profile type exif\0\0" + zlib.compress(b"SECRET"))
    details += chunk(b"iTXt", b"XML:com.adobe.xmp\0\0\0\0\0" + XMP)
    details += chunk(b"prVt", b"SECRET private chunk")
    # After the header, and texts once more before the end.
    end = chunk(b"tEXt", b"Author\0SECRET name") + data[-12:]
    write(name, data[:33] + details + before + data[33:-12] + end + b"SECRET after the end")
    write(clean(name), data[:33] + chunk(b"eXIf", turned(orientation)) + after + data[33:])


def gif():
    frames = [picture(shift).quantize(32) for shift in (0, 60, 120)]
    for frame in frames:
        frame.info["transparency"] = 3
    out = io.BytesIO()
    frames[0].save(
        out, "GIF", save_all=True, append_images=frames[1:], duration=80, loop=0, disposal=2,
        transparency=3, optimize=False,
    )
    data = out.getvalue()
    table = 13 + (3 << ((data[10] & 7) + 1) if data[10] & 0x80 else 0)

    def runs(content):
        parts = [content[index : index + 255] for index in range(0, len(content), 255)]
        return b"".join(bytes([len(part)]) + part for part in parts) + b"\0"

    details = b"\x21\xfe" + runs(b"SECRET comment " * 30)
    tail = b"\x01" + bytes(range(255, -1, -1)) + b"\0"
    details += b"\x21\xff\x0bXMP DataXMP" + XMP + tail
    colours = b"\x21\xff\x0bICCRGBG1012"
    details += colours + runs(profile("screen.icc"))
    details += b"\x21\xff\x0bMGKIPTC0000" + runs(IPTC)
    details += b"\x21\x01\x0c" + b"\0" * 12 + runs(b"SECRET plain text")
    write("animated.gif", data[:table] + details + data[table:] + b"SECRET after the end")
    colours += runs(clean_profile(profile("screen.icc")))
    write(clean("animated.gif"), data[:table] + colours + data[table:])


def webp_chunk(kind, data):
    return kind + struct.pack("<I", len(data)) + data + b"\0" * (len(data) % 2)


def riff(data, details, flags):
    """Puts details at the end of an extended WebP file."""
    data = bytearray(data[: 8 + struct.unpack("<I", data[4:8])[0]] + details)
    assert data[12:16] == b"VP8X"
    data[20] |= flags
    data[4:8] = struct.pack("<I", len(data) - 8)
    return bytes(data)


def webp_pair(name, path, orientation):
    with open(path, "rb") as file:
        data = file.read()
    details = webp_chunk(b"EXIF", exif(orientation)) + webp_chunk(b"XMP ", XMP)
    details += webp_chunk(b"SECR", b"SECRET unknown chunk")
    write(name, riff(data, details, 0x0C) + b"SECRET after the end")
    srgb = profile("srgb.icc")
    assert (srgb in data) == (name == "photo.webp")
    data = data.replace(srgb, clean_profile(srgb))
    write(clean(name), riff(data, webp_chunk(b"EXIF", turned(orientation)), 0x08))


def webp():
    with tempfile.TemporaryDirectory() as directory_name:
        path = lambda name: os.path.join(directory_name, name)
        magick = lambda *arguments: subprocess.run(["magick", *arguments], check=True)
        picture(0, "RGBA").save(path("still.png"))
        colours = ("-profile", os.path.join(HERE, "srgb.icc"))
        magick(path("still.png"), *colours, "-quality", "80", path("still.webp"))
        picture().save(path("plain.png"))
        magick(path("plain.png"), "-define", "webp:lossless=true", path("plain.webp"))
        for index, shift in enumerate((0, 60, 120)):
            picture(shift).save(path(f"frame{index}.png"))
        subprocess.run(
            ["ffmpeg", "-v", "error", "-framerate", "10", "-i", path("frame%d.png"), "-c:v",
             "libwebp_anim", "-loop", "0", "-y", path("animated.webp")],
            check=True,
        )
        webp_pair("photo.webp", path("still.webp"), 5)
        webp_pair("animated.webp", path("animated.webp"), 7)
        # A simple file as it comes, without details: cleaning must change nothing.
        write("plain.webp", open(path("plain.webp"), "rb").read())


def profiles():
    # It holds the time it was made, so it is made only once.
    if not os.path.exists(os.path.join(HERE, "srgb.icc")):
        srgb = ImageCms.createProfile("sRGB")
        write("srgb.icc", ImageCms.ImageCmsProfile(srgb).tobytes())
    for name in ("screen", "monitor", "camera", "display-p3", "srgb"):
        write(f"{name}.clean.icc", clean_profile(profile(f"{name}.icc")))


profiles()
jpeg("photo.jpg", 6, "<", b"SECRET video of a motion photo" * 3, "screen.icc", [1])
# Its profile is split, and the parts are not in order.
jpeg(
    "progressive.jpg", 3, ">", b"", "screen.icc", [2, 3, 1],
    progressive=True, restart_marker_rows=1,
)
png(
    "photo.png",
    8,
    "screen.icc",
    lambda out: picture(0, "RGBA").save(out, "PNG", dpi=(300, 300)),
)
png(
    "animated.png",
    2,
    None,
    lambda out: picture().save(
        out, "PNG", save_all=True, append_images=[picture(60), picture(120)], duration=100, loop=0
    ),
)
gif()
webp()
