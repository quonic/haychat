package picture

// The one EXIF entry HayChat looks at, and a cleaned picture keeps: how the picture is to be
// turned.
//
// The client that cleans and sends a picture, the one that receives it and the picture decoder must
// agree on it, or the size in a message would not be the picture's. So there is one rule, which
// goes by the file's bytes alone:
//
// The first EXIF block that asks for a turn (an orientation from 2 to 8) counts. Blocks are looked
// for
//   - in JPEG before the first scan;
//   - in PNG before the pixels (IDAT): the third edition of the format allows eXIf only there;
//   - in WebP anywhere in a file that begins with VP8X, so also at its end, which is the usual
//     place. The flag in VP8X that announces the block does not matter;
//   - never in GIF, which has none.
// What comes after the first part that is not built as the format says does not count.
//
// header.odin follows it, and planClean keeps just that block, so a picture is turned the same way
// before and after it was cleaned. Some programs also look for a block behind a JPEG's first scan
// or a PNG's first pixels. HayChat does not, but planClean keeps one there for them when it is the
// file's first. After another block it goes: they went by the first one, and would now turn a
// picture they did not turn before.

@(private)
EXIF_TAG_ORIENTATION :: 0x0112
@(private)
EXIF_TYPE_SHORT :: 3
@(private)
EXIF_MINIMAL_BYTES :: 26

// An EXIF block (in TIFF form) with only the orientation: byte order, 42, the first directory at
// 8, one entry, no further directory.
@(private)
exifMinimal :: proc(orientation: u8) -> [EXIF_MINIMAL_BYTES]u8 {
	return {
		0 = 'M',
		1 = 'M',
		3 = 42,
		7 = 8,
		9 = 1,
		10 = EXIF_TAG_ORIENTATION >> 8,
		11 = EXIF_TAG_ORIENTATION & 0xFF,
		13 = EXIF_TYPE_SHORT,
		17 = 1,
		19 = orientation,
	}
}

// The orientation (1 to 8) of the EXIF block of length bytes at offset, or 0 when it has none that
// can be read. Like the viewers, it reads the first directory only and takes the type EXIF
// prescribes only: another one would turn a picture they do not turn.
@(private)
exifOrientation :: proc(reader: ^Reader, offset, length: u64) -> u8 {
	if length < 8 {
		return 0
	}
	head, headOK := Reader_bytes(reader, offset, 8)
	if !headOK {
		return 0
	}
	little: bool
	switch string(head[:4]) {
	case "II*\x00":
		little = true
	case "MM\x00*":
	case:
		return 0
	}
	u16At :: proc(data: []u8, little: bool) -> u16 {
		return little ? littleU16(data) : bigU16(data)
	}
	u32At :: proc(data: []u8, little: bool) -> u32 {
		return little ? littleU32(data) : bigU32(data)
	}
	directory := u64(u32At(head[4:], little))
	if directory > length - 2 {
		return 0
	}
	countBytes, countOK := Reader_bytes(reader, offset + directory, 2)
	if !countOK {
		return 0
	}
	count := u64(u16At(countBytes, little))
	position := directory + 2
	for _ in 0 ..< count {
		if length - position < 12 {
			return 0
		}
		entry, entryOK := Reader_bytes(reader, offset + position, 12)
		if !entryOK {
			return 0
		}
		if u16At(entry, little) == EXIF_TAG_ORIENTATION {
			value := u16At(entry[8:], little)
			if u16At(entry[2:], little) == EXIF_TYPE_SHORT &&
			   u32At(entry[4:], little) == 1 &&
			   value <= 8 {
				return u8(value)
			}
			return 0
		}
		position += 12
	}
	return 0
}

// Where the EXIF block (in TIFF form) of a JPEG's segment is, if it has one.
@(private)
jpegExif :: proc(segment: JPEGSegment) -> (offset, length: u64, ok: bool) {
	NAME_BYTES :: 6
	if segment.code != JPEG_CODE_APP1 ||
	   !hasText(segment.data, "Exif\x00") ||
	   len(segment.data) <= NAME_BYTES {
		return 0, 0, false
	}
	return segment.dataStart + NAME_BYTES, u64(len(segment.data) - NAME_BYTES), true
}

// The same for a WebP's EXIF chunk. The name in front belongs to JPEG only, but some programs write
// it here too.
@(private)
webpExif :: proc(reader: ^Reader, chunk: WebPChunk) -> (offset, length: u64) {
	NAME :: "Exif\x00\x00"
	name, _ := Reader_bytes(reader, chunk.dataStart, int(min(chunk.length, len(NAME))))
	if hasText(name, NAME) {
		return chunk.dataStart + len(NAME), chunk.length - len(NAME)
	}
	return chunk.dataStart, chunk.length
}
