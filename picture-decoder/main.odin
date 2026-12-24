#+build linux amd64, windows amd64
package picture_decoder

// haychat-picture-decoder: shows the client one picture and ends (#142). The client starts it
// with `show`, `play` or `check` and, on Linux, its own process ID (client/picturehost); the
// blocks they exchange over standard input and output are in client/picture. It is locked down
// before it reads anything: on Linux it does that itself, on Windows the client has done most of
// it (lockdown_*.odin). What it leaves allocated ends with it.
//
// Each system's part is in lockdown_*.odin, process_*.odin, webp_*.odin and check_*.odin. On
// Windows nothing here may bring core:os with it: that needs libraries which do not load.

import "../client/picture"
import "core:mem"
import "core:slice"

EXIT_USAGE :: 2
EXIT_NO_REQUEST :: 4
EXIT_NO_CLIENT :: 5

// Only for tests of the client's check: a decoder that never locks itself down. check.sh
// keeps it out of release builds, which it knows by the mark.
NO_LOCKDOWN :: #config(HAYCHAT_TEST_PICTURE_NO_LOCKDOWN, false)
NO_LOCKDOWN_MARK :: "HAYCHAT_TEST_PICTURE_NO_LOCKDOWN\n"

main :: proc() {
	exitProcess(run(programArguments()))
}

@(private = "file")
run :: proc(arguments: []string) -> int {
	mode, modeOK := modeOfArguments(arguments)
	when TEST_ATTEMPTS {
		if !modeOK {
			return testWithoutPicture(arguments)
		}
	}
	if !modeOK {
		showUsage(
			"haychat-picture-decoder decodes pictures for the HayChat client, which starts it\n",
		)
		return EXIT_USAGE
	}

	if !prepareProcess(arguments[2:]) {
		return EXIT_NO_CLIENT
	}
	webp: WebP
	loadWebP(&webp)
	webpVersion := WebP_isLoaded(&webp) ? u32(webp.GetDecoderVersion()) : 0
	if !lockDown(picture.MODE_MEMORY_BYTES[mode]) {
		return picture.EXIT_NOT_LOCKED_DOWN
	}

	if mode == .Check {
		answer := checkSelf(&webp)
		answer.webpVersion = u32le(webpVersion)
		_ = writeAll(mem.ptr_to_bytes(&answer))
		waitForEnd()
		return 0
	}

	request: picture.Request
	if !readAll(mem.ptr_to_bytes(&request)) {
		return EXIT_NO_REQUEST
	}
	if !picture.Request_isValid(request) {
		// A client of another version: our version in the answer tells it so.
		_ = writeAnswer({result = .Failed})
		return EXIT_NO_REQUEST
	}
	file := make([]u8, int(request.fileLength))
	if file == nil {
		_ = writeAnswer({result = .Failed})
		return EXIT_NO_REQUEST
	}
	fileRead := 0
	when TEST_ATTEMPTS {
		fileRead = min(len(file), ATTEMPT_BYTES)
		if readAll(file[:fileRead]) {
			testAttempt(file)
		}
	}
	if !readAll(file[fileRead:]) {
		return EXIT_NO_REQUEST
	}
	boxWidth, boxHeight := int(request.boxWidth), int(request.boxHeight)
	if mode == .Play {
		play(file, boxWidth, boxHeight)
	} else {
		decoded := decodeFile(&webp, file, boxWidth, boxHeight)
		if writeAnswer(decoded) && decoded.result == .Shown {
			_ = writeAll(slice.to_bytes(decoded.pixels))
		}
	}
	waitForEnd()
	return 0
}

@(private = "file")
modeOfArguments :: proc(arguments: []string) -> (mode: picture.Mode, ok: bool) {
	if len(arguments) != ARGUMENT_COUNT {
		return
	}
	for argument, candidate in picture.MODE_ARGUMENTS {
		if string(argument) == arguments[1] {
			return candidate, true
		}
	}
	return
}

writeAnswer :: proc(decoded: Decoded) -> bool {
	answer := picture.Answer {
		magic      = u32le(picture.MAGIC),
		result     = u8(decoded.result),
		format     = u8(decoded.format),
		animated   = u8(decoded.animated),
		realWidth  = u16le(decoded.realWidth),
		realHeight = u16le(decoded.realHeight),
		width      = u16le(decoded.width),
		height     = u16le(decoded.height),
	}
	return writeAll(mem.ptr_to_bytes(&answer))
}

// Sends a GIF's pictures over and over until the client ends this process. The full pipe is
// what makes it wait, so it is never more than a picture or two ahead.
@(private = "file")
play :: proc(file: []u8, boxWidth, boxHeight: int) {
	header, headerOK := picture.readHeader(file)
	gif: GIF
	refusal := Decoded {
		format = header.format,
		result = .Failed,
	}
	if headerOK && !picture.Header_isWithinLimits(header, .Play) {
		refusal.result = .TooLarge
	}
	if !headerOK ||
	   refusal.result == .TooLarge ||
	   header.format != .GIF ||
	   !GIF_open(&gif, file, header.width, header.height) ||
	   !GIF_findPicture(&gif) {
		_ = writeAnswer(refusal)
		return
	}
	width, height := picture.fitInBox(header.width, header.height, boxWidth, boxHeight)
	target := make([][4]u8, width * height)
	shrinker: Shrinker
	if target == nil || !Shrinker_open(&shrinker, header.width, header.height, width, height) {
		_ = writeAnswer(refusal)
		return
	}
	answered := writeAnswer(
		{
			result = .Shown,
			format = .GIF,
			animated = true,
			realWidth = header.width,
			realHeight = header.height,
			width = width,
			height = height,
		},
	)
	if !answered {
		return
	}
	delayMS := 0
	for {
		drawn := 0
		for GIF_findPicture(&gif) && GIF_drawPicture(&gif) {
			drawn += 1
			delayMS += gif.delayMS
			if delayMS < picture.ANIMATION_BEAT_MS {
				continue // joined with the next one
			}
			Shrinker_shrink(&shrinker, GIF_pixels(&gif), target)
			frame := picture.Frame{u16le(min(delayMS, int(max(u16))))}
			if !writeAll(mem.ptr_to_bytes(&frame)) || !writeAll(slice.to_bytes(target)) {
				return
			}
			delayMS = 0
		}
		if drawn == 0 {
			return
		}
		GIF_rewind(&gif)
	}
}

readAll :: proc(bytes: []u8) -> bool {
	bytes := bytes
	for len(bytes) > 0 {
		count := readInput(bytes) or_return
		bytes = bytes[count:]
	}
	return true
}

writeAll :: proc(bytes: []u8) -> bool {
	bytes := bytes
	for len(bytes) > 0 {
		count := writeOutput(bytes) or_return
		bytes = bytes[count:]
	}
	return true
}

// The client ends every decoder itself and keeps the input open until then, so that it can
// still read how much memory a finished one used. This returns only when the client is gone.
@(private = "file")
waitForEnd :: proc() {
	byte: [1]u8
	_ = readAll(byte[:])
}
