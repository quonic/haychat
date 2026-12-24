package picture_decoder

// WebP through libwebp: on Linux the system's, loaded before the lock-down (webp_linux.odin), on
// Windows a part of the program (webp_windows_amd64.odin). The other formats do without it.
// HayChat's own header reader (client/picture) has read the size and found the first picture of
// an animated file.

import "../client/picture"
import "core:c"
import "core:dynlib"

// Field names are the C names without the "WebP" prefix, for dynlib.initialize_symbols.
WebP :: struct {
	DecodeRGBAInto:    proc "c" (
		data: [^]u8,
		size: c.size_t,
		output: [^]u8,
		outputSize: c.size_t,
		stride: c.int,
	) -> [^]u8,
	GetDecoderVersion: proc "c" () -> c.int,
	__handle:          dynlib.Library,
}

WebP_isLoaded :: proc(webp: ^WebP) -> bool {
	return webp.DecodeRGBAInto != nil
}

WebP_decode :: proc(
	webp: ^WebP,
	file: []u8,
	header: picture.Header,
) -> (
	pixels: Pixels,
	ok: bool,
) {
	pixels = {
		width    = header.width,
		height   = header.height,
		channels = 4,
		depth    = 8,
	}
	pixels.bytes = make([]u8, header.width * header.height * 4)
	if pixels.bytes == nil {
		return pixels, false
	}
	data := file
	target := pixels.bytes
	// An animated file's first picture is a rectangle of the canvas, and a file of its own to
	// libwebp, which writes no further than that rectangle's own size.
	if frame := header.webPFirstFrame; frame.length > 0 {
		data = picture.bytesAt(file, frame.start, frame.length) or_return
		target = target[(frame.y * header.width + frame.x) * 4:]
	}
	written := webp.DecodeRGBAInto(
		raw_data(data),
		len(data),
		raw_data(target),
		len(target),
		c.int(header.width * 4),
	)
	return pixels, written != nil
}
