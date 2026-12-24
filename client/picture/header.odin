package picture

// The size of a picture and how it is turned, read from its file before any decoder sees it and
// before anything is allocated for it: that is what stops a small file that claims to be huge.
//
// Like clean.odin it takes every byte from the Reader and every step from parts.odin, so no file
// can end the program that reads it.

Orientation :: distinct u8 // EXIF's 1..8; 1 is upright

Header :: struct {
	format:         Format,
	// As stored; Header_shownSize applies the orientation.
	width:          int,
	height:         int,
	orientation:    Orientation, // by the rule in exif.odin
	// How many pixels a picture of this kind may have to be shown.
	pixelsMax:      int,
	// An animated WebP: where its first picture is in the file, and on the canvas.
	webPFirstFrame: WebPFrame,
}

WebPFrame :: struct {
	start, length: int, // 0, 0 when the WebP is not animated
	x, y:          int,
	width, height: int,
}

// The length bytes at offset, or not ok when the file does not have them all. For the decoders,
// which have the whole file in memory.
bytesAt :: proc(file: []u8, offset, length: int) -> (bytes: []u8, ok: bool) {
	if offset < 0 || length < 0 || offset > len(file) || length > len(file) - offset {
		return nil, false
	}
	return file[offset:][:length], true
}

// ok is false for a file that is none of the four formats, that ends before its size, or that
// is a JPEG of a kind HayChat does not decode. The size may still be over every limit
// (Header_isWithinLimits).
readHeader :: proc(file: []u8) -> (header: Header, ok: bool) {
	reader := readerOfBytes(file)
	return readHeaderFrom(&reader)
}

// The size at which the picture that source reads is shown, for a file that is only on the disk. ok
// is false as in readHeader.
shownSizeFrom :: proc(
	source: Source,
	allocator := context.allocator,
) -> (
	width, height: int,
	ok: bool,
) {
	reader: Reader
	Reader_init(&reader, source, allocator)
	defer Reader_deinit(&reader, allocator)
	header := readHeaderFrom(&reader) or_return
	width, height = Header_shownSize(header)
	return width, height, true
}

@(private)
readHeaderFrom :: proc(reader: ^Reader) -> (header: Header, ok: bool) {
	head := Reader_bytes(reader, 0, int(min(reader.source.size, SIGNATURE_BYTES))) or_return
	header.format = formatOf(head)
	header.orientation = 1
	header.pixelsMax = PIXELS_MAX
	switch header.format {
	case .None:
		return header, false
	case .PNG:
		readPNGHeader(reader, &header) or_return
	case .GIF:
		size := Reader_bytes(reader, 6, 4) or_return
		header.width = int(littleU16(size))
		header.height = int(littleU16(size[2:]))
	case .JPEG:
		readJPEGHeader(reader, &header) or_return
	case .WebP:
		readWebPHeader(reader, &header) or_return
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

// Whether no picture of this size can be shown, whatever its format. For a size that only its
// sender stated; the decoder goes by the file's own header and by its format's limit.
sizeIsOverLimits :: proc(width, height: int) -> bool {
	return width > SIDE_MAX || height > SIDE_MAX || width * height > PHOTO_PIXELS_MAX
}

Header_isWithinLimits :: proc(header: Header, mode: Mode) -> bool {
	if header.width > SIDE_MAX || header.height > SIDE_MAX {
		return false
	}
	pixelsMax := mode == .Play ? PLAYING_PIXELS_MAX : header.pixelsMax
	return header.width * header.height <= pixelsMax
}

// Takes the turn an EXIF block asks for, unless an earlier one asked.
@(private = "file")
Header_takeTurn :: proc(header: ^Header, reader: ^Reader, offset, length: u64) {
	if header.orientation == 1 {
		header.orientation = Orientation(max(1, exifOrientation(reader, offset, length)))
	}
}

@(private = "file")
readPNGHeader :: proc(reader: ^Reader, header: ^Header) -> (ok: bool) {
	first := pngChunkAt(reader, len(PNG_SIGNATURE)) or_return // IHDR
	fields := Reader_bytes(reader, first.dataStart, 9) or_return
	header.width = int(bigU32(fields))
	header.height = int(bigU32(fields[4:]))
	if fields[8] > 8 {
		header.pixelsMax = DEEP_PIXELS_MAX
	}
	for position := first.end; header.orientation == 1; {
		chunk := pngChunkAt(reader, position) or_break
		position = chunk.end
		switch string(chunk.kind[:]) {
		case "eXIf":
			Header_takeTurn(header, reader, chunk.dataStart, chunk.length)
		case "IDAT", "IEND":
			return true
		}
	}
	return true
}

// Walks the segments up to the first scan. Only baseline, extended and progressive files pass,
// the ones cameras and programs write. Odin's decoder reads lossless, arithmetic-coded and
// hierarchical files too, in code that nobody needs here. A file with the hierarchical marker
// (DHP) is refused because only there does Odin accept a second frame header, which this would
// not see.
@(private = "file")
readJPEGHeader :: proc(reader: ^Reader, header: ^Header) -> (ok: bool) {
	sawFrame := false
	position := u64(2)
	for {
		segment := jpegSegmentAt(reader, position) or_return
		position = segment.end
		switch segment.code {
		case 0xC0, 0xC1, 0xC2:
			if sawFrame || len(segment.data) < 6 {
				return false
			}
			sawFrame = true
			bits, components := segment.data[0], segment.data[5]
			header.height = int(bigU16(segment.data[1:]))
			header.width = int(bigU16(segment.data[3:]))
			switch {
			case bits > 8:
				header.pixelsMax = DEEP_PIXELS_MAX
			case components <= 3:
				header.pixelsMax = PHOTO_PIXELS_MAX
			}
		case JPEG_CODE_SCAN:
			return sawFrame
		case JPEG_CODE_APP1:
			if offset, length, isExif := jpegExif(segment); isExif {
				Header_takeTurn(header, reader, offset, length)
			}
		case 0x02 ..= 0xBF, 0xC4, 0xDB ..= 0xDD, 0xE0, 0xE2 ..= 0xFE:
			// Tables, comments, a program's own data.
		case:
			return false // another kind of frame, or the end before a scan
		}
	}
}

// The simple forms hold one VP8 (lossy) or VP8L (lossless) chunk. The extended form (VP8X)
// has a canvas and more chunks. An animated file shows its first picture (ANMF), whose
// place this finds, so that libwebp decodes it like a still one.
@(private = "file")
readWebPHeader :: proc(reader: ^Reader, header: ^Header) -> (ok: bool) {
	end := webpEnd(reader) or_return
	first := webpChunkAt(reader, WEBP_HEADER_BYTES, end) or_return
	if string(first.kind[:]) != "VP8X" {
		header.width, header.height = readWebPImage(reader, first.start, end, header) or_return
		return true
	}
	if first.length != 10 {
		return false
	}
	fields := Reader_bytes(reader, first.dataStart, 10) or_return
	animated := fields[0] & 2 != 0
	header.width = int(littleU24(fields[4:])) + 1
	header.height = int(littleU24(fields[7:])) + 1
	sawImage := false
	for position := first.end; position < end; {
		chunk := webpChunkAt(reader, position, end) or_break
		position = chunk.end
		switch string(chunk.kind[:]) {
		case "ANMF":
			if animated && !sawImage {
				readWebPFrame(reader, chunk, header) or_return
				sawImage = true
			}
		case "ALPH", "VP8 ", "VP8L":
			if !animated && !sawImage {
				width, height := readWebPImage(reader, chunk.start, end, header) or_return
				if width != header.width || height != header.height {
					return false
				}
				sawImage = true
			}
		case "EXIF":
			offset, length := webpExif(reader, chunk)
			Header_takeTurn(header, reader, offset, length)
		}
	}
	return sawImage
}

// Where an animation's picture is on the canvas, then the picture.
@(private = "file")
readWebPFrame :: proc(reader: ^Reader, chunk: WebPChunk, header: ^Header) -> (ok: bool) {
	FIELDS_BYTES :: 16
	if chunk.length <= FIELDS_BYTES {
		return false
	}
	fields := Reader_bytes(reader, chunk.dataStart, FIELDS_BYTES) or_return
	frame := WebPFrame {
		start  = int(chunk.dataStart) + FIELDS_BYTES,
		length = int(chunk.length) - FIELDS_BYTES,
		x      = int(littleU24(fields)) * 2,
		y      = int(littleU24(fields[3:])) * 2,
		width  = int(littleU24(fields[6:])) + 1,
		height = int(littleU24(fields[9:])) + 1,
	}
	if frame.x + frame.width > header.width || frame.y + frame.height > header.height {
		return false
	}
	width, height := readWebPImage(
		reader,
		u64(frame.start),
		u64(frame.start + frame.length),
		header,
	) or_return
	header.webPFirstFrame = frame
	return width == frame.width && height == frame.height
}

// The size in the VP8 or VP8L chunk at start, after the ALPH chunk a lossy picture with
// transparency has. It also says which limit the picture has.
@(private = "file")
readWebPImage :: proc(
	reader: ^Reader,
	start, end: u64,
	header: ^Header,
) -> (
	width, height: int,
	ok: bool,
) {
	chunk := webpChunkAt(reader, start, end) or_return
	if string(chunk.kind[:]) == "ALPH" {
		chunk = webpChunkAt(reader, chunk.end, end) or_return
	}
	switch string(chunk.kind[:]) {
	case "VP8 ":
		if chunk.length < 10 {
			return 0, 0, false
		}
		data := Reader_bytes(reader, chunk.dataStart, 10) or_return
		if !hasText(data[3:], "\x9d\x01\x2a") {
			return 0, 0, false
		}
		header.pixelsMax = PHOTO_PIXELS_MAX
		// Two bits above each 14-bit number ask for a scaling nobody applies.
		return int(littleU16(data[6:]) & 0x3fff), int(littleU16(data[8:]) & 0x3fff), true
	case "VP8L":
		if chunk.length < 5 {
			return 0, 0, false
		}
		data := Reader_bytes(reader, chunk.dataStart, 5) or_return
		if data[0] != 0x2f {
			return 0, 0, false
		}
		bits := littleU32(data[1:])
		return int(bits & 0x3fff) + 1, int(bits >> 14 & 0x3fff) + 1, true
	}
	return 0, 0, false
}
