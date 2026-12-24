package picture_decoder

// From a picture's file to the pixels the client gets (#142): the format's decoder, shrinking
// to the client's box and the EXIF orientation. Nothing here knows about the process around
// it (main_linux_amd64.odin), so the tests and the fuzzer call it directly.

import "../client/picture"
import "core:image"
import "core:image/jpeg"
import "core:image/png"
import "core:slice"

// A decoded picture as its decoder left it, to save the memory of a second copy.
Pixels :: struct {
	bytes:         []u8,
	width, height: int,
	channels:      int, // 1 gray, 2 gray and alpha, 3 colour, 4 colour and alpha
	depth:         int, // 8 or 16 bits for each channel
	// Four channels of ink as printers' JPEG files have them, stored as "how much is left".
	cmyk:          bool,
}

Decoded :: struct {
	result:     picture.AnswerResult,
	format:     picture.Format,
	animated:   bool,
	realWidth:  int,
	realHeight: int,
	width:      int,
	height:     int,
	pixels:     [][4]u8, // width * height, for .Shown only; the caller deletes them
}

// Mode.Show from the file to the finished picture.
decodeFile :: proc(webp: ^WebP, file: []u8, boxWidth, boxHeight: int) -> (decoded: Decoded) {
	header, headerOK := picture.readHeader(file)
	decoded.format = header.format
	if !headerOK {
		decoded.result = .NotAPicture
		return
	}
	if !picture.Header_isWithinLimits(header, .Show) {
		decoded.result = .TooLarge
		return
	}
	if header.format == .WebP && !WebP_isLoaded(webp) {
		decoded.result = .MissingLibrary
		return
	}
	pixels, animated, ok := decodePixels(webp, file, header)
	defer delete(pixels.bytes)
	// A decoder that sees another size than the header reader is reading something else.
	if !ok || pixels.width != header.width || pixels.height != header.height {
		decoded.result = .Failed
		return
	}
	decoded.animated = animated
	decoded.realWidth, decoded.realHeight = picture.Header_shownSize(header)
	decoded.width, decoded.height = picture.fitInBox(
		decoded.realWidth,
		decoded.realHeight,
		boxWidth,
		boxHeight,
	)
	upright := make([][4]u8, decoded.width * decoded.height)
	// Shrunk as it is stored, then turned: the small picture is the cheaper one to turn.
	stored := upright
	turned := header.orientation != 1
	if turned {
		stored = make([][4]u8, len(upright))
	}
	defer if turned {
		delete(stored)
	}
	storedWidth, storedHeight := decoded.width, decoded.height
	if picture.Orientation_swapsSides(header.orientation) {
		storedWidth, storedHeight = storedHeight, storedWidth
	}
	shrinker: Shrinker
	defer Shrinker_close(&shrinker)
	hasMemory := Shrinker_open(&shrinker, pixels.width, pixels.height, storedWidth, storedHeight)
	if !hasMemory || upright == nil || stored == nil {
		delete(upright)
		decoded.result = .Failed
		return
	}
	Shrinker_shrink(&shrinker, pixels, stored)
	if turned {
		turnUpright(stored, storedWidth, storedHeight, header.orientation, upright)
	}
	decoded.pixels = upright
	decoded.result = .Shown
	return
}

// The whole picture, or an animation's first. animated is true for a GIF Mode.Play can play.
@(private = "file")
decodePixels :: proc(
	webp: ^WebP,
	file: []u8,
	header: picture.Header,
) -> (
	pixels: Pixels,
	animated: bool,
	ok: bool,
) {
	loaded: ^image.Image
	err: image.Error
	switch header.format {
	case .PNG:
		// Chunks that are there twice or in the wrong place are skipped, as other programs do.
		loaded, err = png.load_from_bytes(file, {.ignore_duplicate_chunks})
	case .JPEG:
		loaded, err = jpeg.load_from_bytes(file, {.do_not_expand_grayscale})
	case .GIF:
		gif: GIF
		if !GIF_open(&gif, file, header.width, header.height) ||
		   !GIF_findPicture(&gif) ||
		   !GIF_drawPicture(&gif) {
			GIF_close(&gif)
			return
		}
		animated = GIF_findPicture(&gif) && picture.Header_isWithinLimits(header, .Play)
		delete(gif.beforeDrawn)
		return GIF_pixels(&gif), animated, true
	case .WebP:
		pixels, ok = WebP_decode(webp, file, header)
		return pixels, false, ok
	case .None:
		return
	}
	if err != nil || loaded == nil {
		return
	}
	pixels = {
		bytes    = loaded.pixels[:],
		width    = loaded.width,
		height   = loaded.height,
		channels = loaded.channels,
		depth    = loaded.depth,
	}
	if header.format == .JPEG {
		// Only ink has four channels in a JPEG.
		pixels.cmyk = pixels.channels == 4
	}
	// The pixels are pixels.bytes now; what else hangs on the picture is a few bytes.
	bytes := pixels.width * pixels.height * pixels.channels * pixels.depth / 8
	ok = (pixels.depth == 8 || pixels.depth == 16) && len(pixels.bytes) == bytes
	return pixels, false, ok
}

// The canvas, borrowed from the GIF.
GIF_pixels :: proc(gif: ^GIF) -> Pixels {
	return {
		bytes = slice.to_bytes(gif.canvas),
		width = gif.width,
		height = gif.height,
		channels = 4,
		depth = 8,
	}
}
