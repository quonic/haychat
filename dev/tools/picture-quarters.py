#!/usr/bin/env python3
"""Pictures the live proofs can recognise again (#142); the standard library only.

    picture-quarters.py make WIDTHxHEIGHT FILE.png
        A PNG of four quarters: red and green on top, blue and nothing (transparent) below.
    picture-quarters.py claim WIDTHxHEIGHT IN.png OUT.png
        The same file, whose header states another size.
    picture-quarters.py pixels FILE.bmp X,Y...
        The colours at these points of a screenshot, as RRGGBB, in one line.
    picture-quarters.py sha256 WIDTHxHEIGHT
        The SHA-256 of the pixels of `make` (R, G, B, alpha; row after row).
"""
import hashlib
import struct
import sys
import zlib

RED, GREEN, BLUE, NOTHING = b"\xff\0\0\xff", b"\0\xff\0\xff", b"\0\0\xff\xff", b"\0\0\0\0"


def size_of(text):
    width, height = (int(side) for side in text.split("x"))
    return width, height


def rows(width, height):
    left, right = width // 2, width - width // 2
    top = RED * left + GREEN * right
    bottom = BLUE * left + NOTHING * right
    return [top] * (height // 2) + [bottom] * (height - height // 2)


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def png(width, height):
    data = zlib.compress(b"".join(b"\0" + row for row in rows(width, height)), 9)
    head = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", head) + chunk(b"IDAT", data) + chunk(b"IEND", b"")


def claim(file, width, height):
    # The signature and the chunk's length take 12 bytes. IHDR is 13 long, then its checksum.
    assert file[12:16] == b"IHDR"
    return file[:8] + chunk(b"IHDR", struct.pack(">II", width, height) + file[24:29]) + file[33:]


def pixels(file, points):
    start, = struct.unpack_from("<I", file, 10)
    width, height, _, bits = struct.unpack_from("<iiHH", file, 18)
    size = bits // 8
    assert size in (3, 4), "a screenshot has 24 or 32 bits a pixel"
    row_bytes = (width * size + 3) // 4 * 4
    for x, y in points:
        assert 0 <= x < width and 0 <= y < abs(height), "outside the screenshot"
        row = height - 1 - y if height > 0 else y
        blue, green, red = file[start + row * row_bytes + x * size:][:3]
        yield "%02x%02x%02x" % (red, green, blue)


def main(command, *arguments):
    if command == "make":
        with open(arguments[1], "wb") as out:
            out.write(png(*size_of(arguments[0])))
    elif command == "claim":
        with open(arguments[1], "rb") as source, open(arguments[2], "wb") as out:
            out.write(claim(source.read(), *size_of(arguments[0])))
    elif command == "sha256":
        print(hashlib.sha256(b"".join(rows(*size_of(arguments[0])))).hexdigest())
    elif command == "pixels":
        name, *places = arguments
        with open(name, "rb") as source:
            points = [tuple(int(float(side)) for side in place.split(",")) for place in places]
            print(*pixels(source.read(), points))
    else:
        sys.exit(__doc__)


if len(sys.argv) < 3:
    sys.exit(__doc__)
main(*sys.argv[1:])
