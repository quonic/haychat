package vpx

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

REQUIRE_ENV :: "HAYCHAT_REQUIRE_VIDEO_TESTS"

// A library that is not there is reported, not fatal, and leaves nothing loaded.
@(test)
testLoadPathReportsAMissingLibrary :: proc(t: ^testing.T) {
	lib: Library
	assert(!Library_loadPath(&lib, "/nonexistent/libhaychat-video.so"), "expected a failure")
	assert(!lib.loaded && lib.symbols.__handle == nil, "expected nothing loaded")
	message := Library_error(&lib)
	assert(
		strings.has_prefix(message, "Video codec not found (/nonexistent/"),
		fmt.tprintf("expected the path in the error, got %q", message),
	)
	_ = t
}

@(private = "file")
requireLibrary :: proc(t: ^testing.T) -> bool {
	if load() {
		return true
	}
	if os.get_env(REQUIRE_ENV, context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("the video codec is required: %s", loadError()))
	}
	log.warnf("skipping: %s", loadError())
	return false
}

@(private = "file")
CapturedFrame :: struct {
	frames: int,
	size:   int,
	flags:  FrameFlags,
	bytes:  [65536]u8,
}

// Keeps a copy of the last frame (the wrapper's buffer is borrowed for the call).
@(private = "file")
captureFrame :: proc "c" (userdata: rawptr, frame: ^EncodedFrame) {
	captured := (^CapturedFrame)(userdata)
	captured.frames += 1
	captured.flags = frame.flags
	captured.size = copy(captured.bytes[:], frame.data[:frame.size])
}

// The wrapper (HAYCHAT_VIDEO_LIBRARY, set by check.sh) loads, names its libvpx and libyuv,
// refuses a bad configuration with a reason, and encodes a grey picture into a keyframe that
// decodes to the same size. Skipped without it unless HAYCHAT_REQUIRE_VIDEO_TESTS=1.
@(test)
testDefaultLibraryEncodesAndDecodes :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	version := builtVersion()
	assert(
		strings.has_prefix(version, "libvpx "),
		fmt.tprintf("expected the versions, got %q", version),
	)

	errorBuffer: [256]u8
	bad, badError := encoderCreate({kind = .Camera, width = 8, height = 8}, errorBuffer[:])
	assert(bad == nil, "expected an 8x8 encoder to be refused")
	assert(len(badError) > 0, "expected a reason for the refusal")

	WIDTH :: 64
	HEIGHT :: 48
	config := EncoderConfig {
		kind           = .Camera,
		width          = WIDTH,
		height         = HEIGHT,
		fps            = 30,
		targetKbps     = 300,
		temporalLayers = 3,
	}
	encoder, createError := encoderCreate(config, errorBuffer[:])
	assert(encoder != nil, fmt.tprintf("expected an encoder, got %q", createError))
	defer encoderDestroy(encoder)
	pixels: [WIDTH * HEIGHT + 2 * (WIDTH / 2) * (HEIGHT / 2)]u8
	for &pixel in pixels {
		pixel = 128
	}
	image := Image {
		planes  = {
			raw_data(pixels[:]),
			raw_data(pixels[WIDTH * HEIGHT:]),
			raw_data(pixels[WIDTH * HEIGHT + (WIDTH / 2) * (HEIGHT / 2):]),
		},
		strides = {WIDTH, WIDTH / 2, WIDTH / 2},
		width   = WIDTH,
		height  = HEIGHT,
	}
	captured := new(CapturedFrame)
	defer free(captured)
	produced := encoderEncode(encoder, image, 0, false, captureFrame, captured)
	assert(produced == 1, fmt.tprintf("expected one frame, got %d", produced))
	assert(.Keyframe in captured.flags, "expected the first frame to be a keyframe")
	assert(captured.size > 0, "expected encoded bytes")
	keyframe := make([]u8, captured.size)
	defer delete(keyframe)
	copy(keyframe, captured.bytes[:captured.size])

	wrongSize := image
	wrongSize.width = WIDTH / 2
	assert(
		encoderEncode(encoder, wrongSize, 3000, false, captureFrame, captured) < 0,
		"expected a picture of the wrong size to be refused",
	)
	assert(len(encoderError(encoder)) > 0, "expected the refusal's reason")
	assert(!encoderSetBitrate(encoder, 1), "expected 1 kbps to be refused")
	assert(encoderSetBitrate(encoder, 200), "expected 200 kbps to be taken")

	decoder, decoderErrorText := decoderCreate(1, errorBuffer[:])
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText))
	defer decoderDestroy(decoder)
	garbage := [?]u8{1, 2, 3, 4, 5, 6, 7, 8}
	_, garbageResult, _ := decoderDecode(decoder, garbage[:])
	assert(garbageResult == .Error, "expected garbage to fail to decode")
	assert(len(decoderError(decoder)) > 0, "expected the decode error's reason")
	decoded, result, corrupted := decoderDecode(decoder, keyframe)
	assert(result == .Picture && !corrupted, fmt.tprintf("expected a picture, got %v", result))
	assert(
		decoded.width == WIDTH && decoded.height == HEIGHT,
		fmt.tprintf("expected %dx%d, got %dx%d", WIDTH, HEIGHT, decoded.width, decoded.height),
	)
	centre := decoded.planes[0][(HEIGHT / 2) * int(decoded.strides[0]) + WIDTH / 2]
	assert(
		centre >= 124 && centre <= 132,
		fmt.tprintf("expected grey 128 back, got %d", centre),
	)
}
