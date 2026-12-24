package picture

// The one EXIF entry a cleaned picture keeps: how the picture is to be turned.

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
		return little ? u16(data[1]) << 8 | u16(data[0]) : bigU16(data)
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
