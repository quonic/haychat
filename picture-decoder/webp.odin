package picture_decoder

// WebP through the system's libwebp, loaded at run time before the lock-down, so the decoder
// neither links it nor needs it for the other formats. HayChat's own header reader
// (client/picture) has read the size and found the first picture of an animated file.

import "../client/picture"
import "core:c"
import "core:dynlib"

WEBP_LIBRARY_ENV :: "HAYCHAT_WEBP_LIBRARY"
WEBP_LIBRARY_NAME :: "libwebp.so.7"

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

@(private = "file")
WEBP_SYMBOLS :: 2

// path is HAYCHAT_WEBP_LIBRARY or "". False leaves webp empty: the other formats still work.
WebP_load :: proc(webp: ^WebP, path: string) -> bool {
	name := path != "" ? path : WEBP_LIBRARY_NAME
	count, ok := dynlib.initialize_symbols(webp, name, "WebP")
	if !ok || count != WEBP_SYMBOLS {
		webp^ = {}
		return false
	}
	return true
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
