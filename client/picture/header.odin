package picture

// The size of a picture, read from its file before any decoder sees it and before anything is
// allocated for it: that is what stops a small file that claims to be huge.
//
// It never indexes the file directly. Everything goes through bytesAt, which answers "not
// there" for a place outside the file, so no file can end the program that reads it.

Orientation :: distinct int // EXIF's 1..8; 1 is upright

Header :: struct {
	format:         Format,
	// As stored; Header_shownSize applies the orientation.
	width:          int,
	height:         int,
	orientation:    Orientation,
	// JPEG and lossy WebP, which may have PHOTO_PIXELS_MAX pixels.
	photo:          bool,
	// An animated WebP: where its first picture is in the file, and on the canvas.
	webPFirstFrame: WebPFrame,
}

WebPFrame :: struct {
	start, length: int, // 0, 0 when the WebP is not animated
	x, y:          int,
	width, height: int,
}

// The length bytes at offset, or not ok when the file does not have them all.
bytesAt :: proc(file: []u8, offset, length: int) -> (bytes: []u8, ok: bool) {
	if offset < 0 || length < 0 || offset > len(file) || length > len(file) - offset {
		return nil, false
	}
	return file[offset:][:length], true
}

@(private = "file")
textAt :: proc(file: []u8, offset: int, text: string) -> bool {
	bytes, ok := bytesAt(file, offset, len(text))
	return ok && string(bytes) == text
}

// count (1 to 4) bytes as a number, the lowest first or the highest first.
@(private = "file")
littleAt :: proc(file: []u8, offset, count: int) -> (value: int, ok: bool) {
	bytes := bytesAt(file, offset, count) or_return
	#reverse for part in bytes {
		value = value << 8 | int(part)
	}
	return value, true
}

@(private = "file")
bigAt :: proc(file: []u8, offset, count: int) -> (value: int, ok: bool) {
	bytes := bytesAt(file, offset, count) or_return
	for part in bytes {
		value = value << 8 | int(part)
	}
	return value, true
}

// The format by the first bytes alone. A name or a media type never decides it.
formatOf :: proc(file: []u8) -> Format {
	switch {
	case textAt(file, 0, "\x89PNG\r\n\x1a\n"):
		return .PNG
	case textAt(file, 0, "\xff\xd8\xff"):
		return .JPEG
	case textAt(file, 0, "GIF87a"), textAt(file, 0, "GIF89a"):
		return .GIF
	case textAt(file, 0, "RIFF") && textAt(file, 8, "WEBP"):
		return .WebP
	}
	return .Unknown
}

// ok is false for a file that is none of the four formats, that ends before its size, or that
// is a JPEG of a kind HayChat does not decode. The size may still be over every limit
// (Header_isWithinLimits).
readHeader :: proc(file: []u8) -> (header: Header, ok: bool) {
	header.format = formatOf(file)
	header.orientation = 1
	switch header.format {
	case .Unknown:
		return header, false
	case .PNG:
		if !textAt(file, 12, "IHDR") {
			return header, false
		}
		header.width = bigAt(file, 16, 4) or_return
		header.height = bigAt(file, 20, 4) or_return
	case .GIF:
		header.width = littleAt(file, 6, 2) or_return
		header.height = littleAt(file, 8, 2) or_return
	case .JPEG:
		readJPEGHeader(file, &header) or_return
	case .WebP:
		readWebPHeader(file, &header) or_return
	}
	return header, header.width > 0 && header.height > 0
}

// Whether the sides are swapped when the picture is turned upright.
Orientation_swapsSides :: proc(orientation: Orientation) -> bool {
	return orientation >= 5
}

Header_shownSize :: proc(header: Header) -> (width, height: int) {
	if Orientation_swapsSides(header.orientation) {
		return header.height, header.width
	}
	return header.width, header.height
}

Header_isWithinLimits :: proc(header: Header, mode: Mode) -> bool {
	if header.width > SIDE_MAX || header.height > SIDE_MAX {
		return false
	}
	pixelsMax := header.photo ? PHOTO_PIXELS_MAX : PIXELS_MAX
	if mode == .Play {
		pixelsMax = PLAYING_PIXELS_MAX
	}
	return header.width * header.height <= pixelsMax
}

// Walks the segments up to the frame header. Only baseline, extended and progressive files
// pass, the ones cameras and programs write. Odin's decoder reads lossless, arithmetic-coded
// and hierarchical files too, in code that nobody needs here. A file with the hierarchical
// marker (DHP) is refused because only there does Odin accept a second frame header, which
// this would not see.
@(private = "file")
readJPEGHeader :: proc(file: []u8, header: ^Header) -> (ok: bool) {
	offset := 2
	orientationKnown := false
	for {
		marker := bigAt(file, offset, 2) or_return
		if marker == 0xffff {
			offset += 1 // a fill byte
			continue
		}
		switch marker {
		case 0xff01, 0xffd0 ..= 0xffd7:
			offset += 2 // markers without a segment
			continue
		case 0xffc0, 0xffc1, 0xffc2:
			header.height = bigAt(file, offset + 5, 2) or_return
			header.width = bigAt(file, offset + 7, 2) or_return
			header.photo = true
			return true
		case 0xff02 ..= 0xffbf, 0xffc4, 0xffdb ..= 0xffdd, 0xffe0 ..= 0xfffe:
			// A segment to skip: tables, comments, a program's own data.
		case:
			return false // another kind of frame, no frame before the first scan, or no marker
		}
		length := bigAt(file, offset + 2, 2) or_return
		if length < 2 {
			return false
		}
		if marker == 0xffe1 && !orientationKnown {
			segment := bytesAt(file, offset + 4, length - 2) or_return
			header.orientation, orientationKnown = readEXIFOrientation(segment)
		}
		offset += 2 + length
	}
}

// The orientation from an APP1 segment: "Exif", then a small TIFF file whose first list holds
// it under tag 0x0112. Not found is 1, upright.
@(private = "file")
readEXIFOrientation :: proc(segment: []u8) -> (orientation: Orientation, found: bool) {
	if !textAt(segment, 0, "Exif\x00\x00") {
		return 1, false
	}
	tiff := segment[6:]
	number := littleAt
	if textAt(tiff, 0, "MM\x00\x2a") {
		number = bigAt
	} else if !textAt(tiff, 0, "II\x2a\x00") {
		return 1, false
	}
	list, listOK := number(tiff, 4, 4)
	count, countOK := number(tiff, list, 2)
	if !listOK || !countOK {
		return 1, false
	}
	for index in 0 ..< count {
		entry := list + 2 + index * 12
		tag, tagOK := number(tiff, entry, 2)
		if !tagOK {
			return 1, false
		}
		if tag == 0x0112 {
			value, valueOK := number(tiff, entry + 8, 2)
			if !valueOK || value < 1 || value > 8 {
				return 1, false
			}
			return Orientation(value), true
		}
	}
	return 1, false
}

// The simple forms hold one VP8 (lossy) or VP8L (lossless) chunk. The extended form (VP8X)
// has a canvas and more chunks. An animated file shows its first picture (ANMF), whose
// place this finds, so that libwebp decodes it like a still one.
@(private = "file")
readWebPHeader :: proc(file: []u8, header: ^Header) -> (ok: bool) {
	if !textAt(file, 12, "VP8X") {
		header.width, header.height, header.photo = readWebPImage(file, 12, len(file)) or_return
		return true
	}
	flags := littleAt(file, 20, 1) or_return
	header.width = (littleAt(file, 24, 3) or_return) + 1
	header.height = (littleAt(file, 27, 3) or_return) + 1
	animated := flags & 2 != 0
	offset := 12
	for {
		length := littleAt(file, offset + 4, 4) or_return
		body := offset + 8
		_ = bytesAt(file, body, length) or_return
		if animated && textAt(file, offset, "ANMF") {
			frame: WebPFrame
			frame.x = (littleAt(file, body, 3) or_return) * 2
			frame.y = (littleAt(file, body + 3, 3) or_return) * 2
			frame.width = (littleAt(file, body + 6, 3) or_return) + 1
			frame.height = (littleAt(file, body + 9, 3) or_return) + 1
			frame.start = body + 16
			frame.length = length - 16
			if frame.length <= 0 ||
			   frame.x + frame.width > header.width ||
			   frame.y + frame.height > header.height {
				return false
			}
			width, height: int
			width, height, header.photo = readWebPImage(
				file,
				frame.start,
				frame.start + frame.length,
			) or_return
			header.webPFirstFrame = frame
			return width == frame.width && height == frame.height
		}
		if !animated &&
		   (textAt(file, offset, "ALPH") ||
				   textAt(file, offset, "VP8 ") ||
				   textAt(file, offset, "VP8L")) {
			width, height: int
			width, height, header.photo = readWebPImage(file, offset, len(file)) or_return
			return width == header.width && height == header.height
		}
		offset = body + length + length & 1
	}
}

// The size in the VP8 or VP8L chunk at offset, after the ALPH chunk a lossy picture with
// transparency has.
@(private = "file")
readWebPImage :: proc(file: []u8, offset, end: int) -> (width, height: int, lossy: bool, ok: bool) {
	offset := offset
	image := bytesAt(file, 0, end) or_return
	if textAt(image, offset, "ALPH") {
		length := littleAt(image, offset + 4, 4) or_return
		offset += 8 + length + length & 1
	}
	switch {
	case textAt(image, offset, "VP8 ") && textAt(image, offset + 11, "\x9d\x01\x2a"):
		// Two bits above each 14-bit number ask for a scaling nobody applies.
		width = (littleAt(image, offset + 14, 2) or_return) & 0x3fff
		height = (littleAt(image, offset + 16, 2) or_return) & 0x3fff
		return width, height, true, true
	case textAt(image, offset, "VP8L") && textAt(image, offset + 8, "\x2f"):
		bits := littleAt(image, offset + 9, 4) or_return
		return bits & 0x3fff + 1, bits >> 14 & 0x3fff + 1, false, true
	}
	return 0, 0, false, false
}
