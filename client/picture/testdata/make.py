#!/usr/bin/env python3
"""Makes the picture files in this directory (HayChat's own, free of any licence).

Needs Pillow, ImageMagick with WebP, and ffmpeg with libwebp. The tests use the committed files:
run this only to change them, and look at the result before committing it. Every detail that must
not survive holds the word SECRET, so a test can look for it. NAME.clean.EXT is what cleaning
NAME.EXT must give, put together here from what the encoder wrote, without HayChat's code.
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


def profile():
    return ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()


def segment(code, data):
    return bytes([0xFF, code]) + struct.pack(">H", len(data) + 2) + data


def write(name, data):
    with open(os.path.join(HERE, name), "wb") as file:
        file.write(data)
    print(f"{name}: {len(data)} bytes")


def clean(name):
    return name.replace(".", ".clean.")


def jpeg(name, orientation, order, trailer, **options):
    out = io.BytesIO()
    picture().save(out, "JPEG", quality=85, icc_profile=profile(), **options)
    data = out.getvalue()
    # SOI and JFIF stay in front; the rest of the details follow the way phones write them.
    head = 2 + 2 + struct.unpack(">H", data[4:6])[0]
    details = segment(0xE1, b"Exif\0\0" + exif(orientation, order))
    details += segment(0xE1, b"http://ns.adobe.com/xap/1.0/\0" + XMP)
    details += segment(0xE2, b"MPF\0II*\0\x08\0\0\0SECRET list of further pictures")
    details += segment(0xED, IPTC) + segment(0xFE, b"SECRET comment")
    write(name, data[:head] + details + data[head:] + trailer)
    turn = segment(0xE1, b"Exif\0\0" + turned(orientation))
    write(clean(name), data[:head] + turn + data[head:])


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png(name, orientation, save):
    out = io.BytesIO()
    save(out)
    data = out.getvalue()
    details = chunk(b"eXIf", exif(orientation, ">"))
    details += chunk(b"tEXt", b"Comment\0SECRET text")
    details += chunk(b"tIME", b"\x07\xea\x0c\x18\x0a\x0b\x0c")
    details += chunk(b"zTXt", b"Raw profile type exif\0\0" + zlib.compress(b"SECRET"))
    details += chunk(b"iTXt", b"XML:com.adobe.xmp\0\0\0\0\0" + XMP)
    details += chunk(b"prVt", b"SECRET private chunk")
    # After the header, and texts once more before the end.
    end = chunk(b"tEXt", b"Author\0SECRET name") + data[-12:]
    write(name, data[:33] + details + data[33:-12] + end + b"SECRET after the end")
    write(clean(name), data[:33] + chunk(b"eXIf", turned(orientation)) + data[33:])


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
    colours = b"\x21\xff\x0bICCRGBG1012" + runs(profile())
    details += colours
    details += b"\x21\xff\x0bMGKIPTC0000" + runs(IPTC)
    details += b"\x21\x01\x0c" + b"\0" * 12 + runs(b"SECRET plain text")
    write("animated.gif", data[:table] + details + data[table:] + b"SECRET after the end")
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
    write(clean(name), riff(data, webp_chunk(b"EXIF", turned(orientation)), 0x08))


def webp():
    with tempfile.TemporaryDirectory() as directory_name:
        path = lambda name: os.path.join(directory_name, name)
        magick = lambda *arguments: subprocess.run(["magick", *arguments], check=True)
        picture(0, "RGBA").save(path("still.png"))
        with open(path("profile.icc"), "wb") as file:
            file.write(profile())
        colours = ("-profile", path("profile.icc"))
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


jpeg("photo.jpg", 6, "<", b"SECRET video of a motion photo" * 3)
jpeg("progressive.jpg", 3, ">", b"", progressive=True, restart_marker_rows=1)
png(
    "photo.png",
    8,
    lambda out: picture(0, "RGBA").save(out, "PNG", icc_profile=profile(), dpi=(300, 300)),
)
png(
    "animated.png",
    2,
    lambda out: picture().save(
        out, "PNG", save_all=True, append_images=[picture(60), picture(120)], duration=100, loop=0
    ),
)
gif()
webp()
