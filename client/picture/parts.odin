package picture

// The step from one part of a file to the next, for the formats that clean.odin and header.odin
// both walk along. There is only one for each, so that the file one of them cleans and the file the
// other measures never fall apart into different parts.

// ── JPEG ─────────────────────────────────────────────────────────

@(private)
JPEG_CODE_END :: 0xD9
@(private)
JPEG_CODE_SCAN :: 0xDA
@(private)
JPEG_CODE_APP1 :: 0xE1
@(private)
JPEG_CODE_APP2 :: 0xE2

@(private)
JPEGSegment :: struct {
	code:      u8,
	start:     u64, // its first 0xFF; there may be several before the code
	dataStart: u64,
	end:       u64,
	// What follows the length, valid until the reader's next call. Nothing for JPEG_CODE_END.
	data:      []u8,
}

// Not ok when the file has no whole segment there, or one that has no length or no place outside a
// scan's data (0x00, 0x01, a restart, a second start).
@(private)
jpegSegmentAt :: proc(reader: ^Reader, start: u64) -> (segment: JPEGSegment, ok: bool) {
	position := start
	code := u8(0xFF)
	for code == 0xFF {
		marker := Reader_bytes(reader, position, 1) or_return
		if position == start && marker[0] != 0xFF {
			return {}, false
		}
		code = marker[0]
		position += 1
	}
	switch code {
	case JPEG_CODE_END:
		return {code = code, start = start, dataStart = position, end = position}, true
	case 0x00 ..= 0x01, 0xD0 ..= 0xD8:
		return {}, false
	}
	lengthBytes := Reader_bytes(reader, position, 2) or_return
	length := int(bigU16(lengthBytes)) // counts itself
	if length < 2 {
		return {}, false
	}
	// Smaller than the reader's window.
	whole := Reader_bytes(reader, position, length) or_return
	segment = {
		code      = code,
		start     = start,
		dataStart = position + 2,
		end       = position + u64(length),
		data      = whole[2:],
	}
	return segment, true
}

// ── PNG ──────────────────────────────────────────────────────────

@(private)
PNGChunk :: struct {
	kind:      [4]u8,
	start:     u64,
	dataStart: u64,
	length:    u64, // of the data; a checksum of four bytes follows them
	end:       u64,
}

// Not ok when the file has no whole chunk there, when its type is not one, and when IHDR is
// anywhere but at the start or something else is there.
@(private)
pngChunkAt :: proc(reader: ^Reader, start: u64) -> (chunk: PNGChunk, ok: bool) {
	head := Reader_bytes(reader, start, 8) or_return
	length := u64(bigU32(head))
	copy(chunk.kind[:], head[4:])
	if length > 0x7FFF_FFFF || length + 12 > reader.source.size - start {
		return {}, false
	}
	for letter in chunk.kind {
		if (letter | 0x20) < 'a' || (letter | 0x20) > 'z' {
			return {}, false
		}
	}
	if (start == len(PNG_SIGNATURE)) != (string(chunk.kind[:]) == "IHDR") {
		return {}, false
	}
	chunk.start = start
	chunk.dataStart = start + 8
	chunk.length = length
	chunk.end = start + length + 12
	return chunk, true
}

// ── WebP ─────────────────────────────────────────────────────────

@(private)
WEBP_HEADER_BYTES :: 12

@(private)
WebPChunk :: struct {
	kind:      [4]u8,
	start:     u64,
	dataStart: u64,
	length:    u64, // of the data
	end:       u64, // after the zero byte that follows data of odd length, which may be missing
}

// Where the file says it ends. Not ok when it has fewer bytes.
@(private)
webpEnd :: proc(reader: ^Reader) -> (end: u64, ok: bool) {
	head := Reader_bytes(reader, 0, WEBP_HEADER_BYTES) or_return
	end = u64(littleU32(head[4:])) + 8
	return end, end <= reader.source.size
}

// The chunk at start in a list of them that goes to limit, the end of the file or of a frame.
@(private)
webpChunkAt :: proc(reader: ^Reader, start, limit: u64) -> (chunk: WebPChunk, ok: bool) {
	if start > limit || limit - start < 8 {
		return {}, false
	}
	head := Reader_bytes(reader, start, 8) or_return
	length := u64(littleU32(head[4:]))
	if length > limit - start - 8 {
		return {}, false
	}
	copy(chunk.kind[:], head)
	chunk.start = start
	chunk.dataStart = start + 8
	chunk.length = length
	chunk.end = start + 8 + length + length & 1
	return chunk, true
}
