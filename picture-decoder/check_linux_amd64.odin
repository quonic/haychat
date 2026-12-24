package picture_decoder

// Mode.Check: before the first picture, the client asks whether a locked-down decoder really
// is locked down, and still decodes.

import "../client/picture"
import "core:sys/linux"

// 8 x 8 pixels of CHECK_COLOUR in each format, made by dev/tools/picture-testdata.py.
@(private = "file", rodata)
CHECK_PICTURES := [?][]u8 {
	#load("testdata/check.png"),
	#load("testdata/check.jpg"),
	#load("testdata/check.gif"),
	#load("testdata/check.webp"),
}
@(private = "file")
CHECK_SIDE :: 8
@(private = "file")
CHECK_COLOUR :: [4]int{200, 90, 40, 255}
// JPEG and WebP change colours a little.
@(private = "file")
CHECK_TOLERANCE :: 8

checkSelf :: proc(webp: ^WebP) -> picture.CheckAnswer {
	answer := picture.CheckAnswer {
		magic = u32le(picture.MAGIC),
	}
	if _, err := linux.open("/proc/self/status", {}); err == .NONE {
		answer.escapes += {.OpenedFile}
	}
	if _, err := linux.socket(.UNIX, .STREAM, {}, .HOPOPT); err == .NONE {
		answer.escapes += {.OpenedSocket}
	}
	for file in CHECK_PICTURES {
		decoded := decodeFile(webp, file, CHECK_SIDE, CHECK_SIDE)
		if decoded.result == .Shown && isCheckColour(decoded.pixels) {
			answer.decoded += {decoded.format}
		}
		delete(decoded.pixels)
	}
	return answer
}

@(private = "file")
isCheckColour :: proc(pixels: [][4]u8) -> bool {
	for pixel in pixels {
		for wanted, channel in CHECK_COLOUR {
			if abs(int(pixel[channel]) - wanted) > CHECK_TOLERANCE {
				return false
			}
		}
	}
	return len(pixels) == CHECK_SIDE * CHECK_SIDE
}
