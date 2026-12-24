package picture

// Reads the parts a picture file is made of, for PNG, JPEG, GIF and WebP, without decoding it.
//   - clean.odin leaves out what a photo says about where, when and with what it was taken (#287).
//   - header.odin reads a picture's size and how it is turned (#142).
//   - parts.odin has the steps from one part of a file to the next, which both of them take, and
//     exif.odin the one rule for how a picture is turned.
//   - blocks.odin is what the client and the picture decoder say to each other, and the limits.
// Like client/ui, this package must not import HayChat types.
//
// The files are chosen by the user but can come from anywhere, so nothing in them is trusted:
//   - No code indexes a file. Reader_bytes returns the bytes at a place, or that they are not
//     there, and everything goes through it.
//   - A length read from a file is compared with what is left before it is added to anything, and
//     never decides how much memory is allocated.
//   - Every loop moves forward by at least one byte of the file.

import "core:bytes"

// The numbers are on the pipe to the picture decoder (blocks.odin).
Format :: enum u8 {
	None = 0,
	PNG  = 1,
	JPEG = 2,
	GIF  = 3,
	WebP = 4,
}
Formats :: distinct bit_set[Format;u8]

// How many of a file's first bytes formatOf needs to know every format.
SIGNATURE_BYTES :: 12

@(private)
PNG_SIGNATURE := [8]u8{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}

// The format of the file that begins with head, whatever its name says.
formatOf :: proc(head: []u8) -> Format {
	switch {
	case bytes.has_prefix(head, PNG_SIGNATURE[:]):
		return .PNG
	case bytes.has_prefix(head, []u8{0xFF, 0xD8, 0xFF}):
		return .JPEG
	case hasText(head, "GIF87a"), hasText(head, "GIF89a"):
		return .GIF
	case hasText(head, "RIFF") && len(head) >= 12 && string(head[8:12]) == "WEBP":
		return .WebP
	}
	return .None
}

// Where a file's bytes come from. readAt fills the whole buffer or returns false.
Source :: struct {
	size:   u64,
	data:   rawptr,
	readAt: proc(data: rawptr, buffer: []u8, offset: u64) -> bool,
}

// A source over bytes in memory. file must outlive it.
sourceFromBytes :: proc(file: ^[]u8) -> Source {
	readAt :: proc(data: rawptr, buffer: []u8, offset: u64) -> bool {
		file := (^[]u8)(data)^
		if offset > u64(len(file)) || u64(len(buffer)) > u64(len(file)) - offset {
			return false
		}
		copy(buffer, file[int(offset):])
		return true
	}
	return Source{size = u64(len(file)), data = file, readAt = readAt}
}

// The most Reader_bytes returns at once.
@(private)
READER_WINDOW_BYTES :: 64 * 1024

@(private)
Reader :: struct {
	source: Source,
	window: []u8, // owned
	start:  u64, // where window begins in the file
	length: int, // how much of window is filled
	failed: bool, // the source could not be read, as opposed to a file that ends early
}

@(private)
Reader_init :: proc(reader: ^Reader, source: Source, allocator := context.allocator) {
	reader^ = Reader {
		source = source,
		window = make([]u8, READER_WINDOW_BYTES, allocator),
	}
}

// A reader of a file that is in memory already: the file is the window. Nothing to free.
@(private)
readerOfBytes :: proc(file: []u8) -> Reader {
	return Reader{source = {size = u64(len(file))}, window = file, length = len(file)}
}

@(private)
Reader_deinit :: proc(reader: ^Reader, allocator := context.allocator) {
	delete(reader.window, allocator)
	reader^ = {}
}

// The count bytes at offset, or false when the file does not have them. They are valid until the
// next call.
@(private)
Reader_bytes :: proc(reader: ^Reader, offset: u64, count: int) -> (found: []u8, ok: bool) {
	size := reader.source.size
	if reader.failed ||
	   count < 0 ||
	   count > len(reader.window) ||
	   offset > size ||
	   u64(count) > size - offset {
		return nil, false
	}
	if offset < reader.start || offset - reader.start + u64(count) > u64(reader.length) {
		length := int(min(u64(len(reader.window)), size - offset))
		reader.start = offset
		reader.length = 0
		if !reader.source.readAt(reader.source.data, reader.window[:length], offset) {
			reader.failed = true
			return nil, false
		}
		reader.length = length
	}
	first := int(offset - reader.start)
	return reader.window[first:first + count], true
}

// The bytes from offset on, as many as are at hand but at least one, or false at the file's end.
@(private)
Reader_some :: proc(reader: ^Reader, offset: u64) -> (found: []u8, ok: bool) {
	_ = Reader_bytes(reader, offset, 1) or_return
	return reader.window[int(offset - reader.start):reader.length], true
}

@(private)
hasText :: proc(data: []u8, text: string) -> bool {
	return len(data) >= len(text) && string(data[:len(text)]) == text
}

@(private)
bigU16 :: proc(data: []u8) -> u16 {
	return u16(data[0]) << 8 | u16(data[1])
}

@(private)
bigU32 :: proc(data: []u8) -> u32 {
	return u32(data[0]) << 24 | u32(data[1]) << 16 | u32(data[2]) << 8 | u32(data[3])
}

@(private)
littleU16 :: proc(data: []u8) -> u16 {
	return u16(data[1]) << 8 | u16(data[0])
}

@(private)
littleU24 :: proc(data: []u8) -> u32 {
	return u32(data[2]) << 16 | u32(data[1]) << 8 | u32(data[0])
}

@(private)
littleU32 :: proc(data: []u8) -> u32 {
	return u32(data[3]) << 24 | u32(data[2]) << 16 | u32(data[1]) << 8 | u32(data[0])
}

@(private)
putBigU32 :: proc(data: []u8, value: u32) {
	data[0] = u8(value >> 24)
	data[1] = u8(value >> 16)
	data[2] = u8(value >> 8)
	data[3] = u8(value)
}

@(private)
putLittleU32 :: proc(data: []u8, value: u32) {
	data[0] = u8(value)
	data[1] = u8(value >> 8)
	data[2] = u8(value >> 16)
	data[3] = u8(value >> 24)
}
