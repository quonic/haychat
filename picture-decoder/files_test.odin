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

// A picture of one white colour with every pixel it claims, packed as small as the format allows:
// each code's run is one longer than the one before, up to 4091 pixels in 12 bits.
appendGIFWhitePicture :: proc(file: ^[dynamic]u8, x, y, width, height: u16, interlaced: bool) {
	append(file, 0x2c)
	for value in ([?]u16{x, y, width, height}) {
		appendLittle(file, value)
	}
	append(file, interlaced ? 0x40 : 0)
	SMALLEST :: 2
	append(file, SMALLEST)
	data: [dynamic]u8
	defer delete(data)
	bits, bitCount: uint
	codeBits := uint(SMALLEST + 1)
	put :: proc(data: ^[dynamic]u8, bits, bitCount: ^uint, code: int, codeBits: uint) {
		bits^ |= uint(code) << bitCount^
		bitCount^ += codeBits
		for bitCount^ >= 8 {
			append(data, u8(bits^))
			bits^ >>= 8
			bitCount^ -= 8
		}
	}
	put(&data, &bits, &bitCount, 1 << SMALLEST, codeBits) // clear
	put(&data, &bits, &bitCount, 1, codeBits)
	nextCode := 1 << SMALLEST + 2
	run := 1
	for pixels := 1; pixels < int(width) * int(height); pixels += run {
		put(&data, &bits, &bitCount, min(nextCode, GIF_CODES_MAX - 1), codeBits)
		if nextCode < GIF_CODES_MAX {
			run += 1
			nextCode += 1
			if nextCode == 1 << codeBits && codeBits < GIF_CODE_BITS_MAX {
				codeBits += 1
			}
		}
	}
	put(&data, &bits, &bitCount, 1 << SMALLEST + 1, codeBits) // end
	append(&data, u8(bits))
	for rest := data[:]; len(rest) > 0; {
		block := rest[:min(len(rest), 255)]
		append(file, u8(len(block)))
		append(file, ..block)
		rest = rest[len(block):]
	}
	append(file, 0)
}

// An EXIF block (in TIFF form) with only the orientation.
exifWith :: proc(orientation: u8) -> [26]u8 {
	return {
		0 = 'I', 1 = 'I', 2 = 42, 4 = 8, 8 = 1, 10 = 0x12, 11 = 0x01, 12 = 3, 14 = 1,
		18 = orientation,
	}
}

// A simple WebP file in the form that can hold EXIF, at its end.
webPWithEXIF :: proc(file: []u8, width, height, orientation: u8) -> []u8 {
	result: [dynamic]u8
	append(&result, "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x08\x00\x00\x00")
	append(&result, width - 1, 0, 0, height - 1, 0, 0)
	append(&result, ..file[12:])
	append(&result, "EXIF\x1a\x00\x00\x00")
	exif := exifWith(orientation)
	append(&result, ..exif[:])
	length := len(result) - 8
	for index in 0 ..< 4 {
		result[4 + index] = u8(length >> uint(index * 8))
	}
	return result[:]
}
