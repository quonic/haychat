#+test
package picture_decoder

// Files the tests put together themselves, byte by byte.

import "core:hash"

appendPNGChunk :: proc(file: ^[dynamic]u8, kind: string, data: []u8) {
	appendBig(file, u32(len(data)))
	start := len(file)
	append(file, kind)
	append(file, ..data)
	appendBig(file, hash.crc32(file[start:]))
}

@(private = "file")
appendBig :: proc(file: ^[dynamic]u8, value: u32) {
	append(file, u8(value >> 24), u8(value >> 16), u8(value >> 8), u8(value))
}

@(private = "file")
appendLittle :: proc(file: ^[dynamic]u8, value: u16) {
	append(file, u8(value), u8(value >> 8))
}

// The header, with a palette of black and white.
appendGIFStart :: proc(file: ^[dynamic]u8, width, height: u16) {
	append(file, "GIF89a")
	appendLittle(file, width)
	appendLittle(file, height)
	append(file, 0x80, 0, 0, 0, 0, 0, 255, 255, 255)
}

// A picture whose data holds one white pixel, whatever size it claims.
appendGIFPicture :: proc(file: ^[dynamic]u8, x, y, width, height: u16) {
	append(file, 0x2c)
	appendLittle(file, x)
	appendLittle(file, y)
	appendLittle(file, width)
	appendLittle(file, height)
	append(file, 0) // no palette of its own
	append(file, 2, 2, 0x4c, 0x01, 0) // codes: clear, 1, end
}
