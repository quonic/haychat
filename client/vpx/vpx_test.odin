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

// ── Decoder size limit ────────────────────────────────────────────

// Writes VP9 uncompressed headers bit by bit, most significant bit first, followed by zero
// bytes so that libvpx would find more to read if a header ever reached it.
@(private = "file")
HeaderWriter :: struct {
	bytes: [64]u8,
	bit:   int,
}

@(private = "file")
HeaderWriter_put :: proc(writer: ^HeaderWriter, value: u32, count: int) {
	for i := count - 1; i >= 0; i -= 1 {
		if (value >> u32(i)) & 1 != 0 {
			writer.bytes[writer.bit >> 3] |= u8(0x80) >> u8(writer.bit & 7)
		}
		writer.bit += 1
	}
}

HEADER_PADDING :: 16

@(private = "file")
HeaderWriter_bytes :: proc(writer: ^HeaderWriter) -> []u8 {
	return writer.bytes[:(writer.bit + 7) / 8 + HEADER_PADDING]
}

@(private = "file")
putFrameStart :: proc(writer: ^HeaderWriter, profile: u32, reservedBit: u32 = 0) {
	HeaderWriter_put(writer, 2, 2) // frame_marker
	HeaderWriter_put(writer, profile & 1, 1)
	HeaderWriter_put(writer, profile >> 1, 1)
	if profile == 3 {
		HeaderWriter_put(writer, reservedBit, 1)
	}
	HeaderWriter_put(writer, 0, 1) // show_existing_frame
}

@(private = "file")
putSyncCode :: proc(writer: ^HeaderWriter) {
	HeaderWriter_put(writer, 0x498342, 24)
}

@(private = "file")
putSize :: proc(writer: ^HeaderWriter, width, height: u32) {
	HeaderWriter_put(writer, width - 1, 16)
	HeaderWriter_put(writer, height - 1, 16)
	HeaderWriter_put(writer, 0, 1) // render_and_frame_size_different
}

// A keyframe header claiming width × height.
@(private = "file")
craftKeyframe :: proc(writer: ^HeaderWriter, width, height: u32, profile: u32 = 0) -> []u8 {
	writer^ = {}
	putFrameStart(writer, profile)
	HeaderWriter_put(writer, 0, 1) // frame_type: KEY_FRAME
	HeaderWriter_put(writer, 1, 1) // show_frame
	HeaderWriter_put(writer, 0, 1) // error_resilient_mode
	putSyncCode(writer)
	if profile >= 2 {
		HeaderWriter_put(writer, 0, 1) // ten_or_twelve_bit
	}
	HeaderWriter_put(writer, 1, 3) // color_space: BT.601
	HeaderWriter_put(writer, 0, 1) // color_range
	if profile == 1 || profile == 3 {
		HeaderWriter_put(writer, 0, 2) // subsampling_x, subsampling_y: 4:4:4
		HeaderWriter_put(writer, 0, 1) // reserved_zero
	}
	putSize(writer, width, height)
	return HeaderWriter_bytes(writer)
}

// An intra-only frame (not shown) claiming width × height.
@(private = "file")
craftIntraOnly :: proc(writer: ^HeaderWriter, width, height: u32) -> []u8 {
	writer^ = {}
	putFrameStart(writer, 0)
	HeaderWriter_put(writer, 1, 1) // frame_type: NON_KEY_FRAME
	HeaderWriter_put(writer, 0, 1) // show_frame
	HeaderWriter_put(writer, 0, 1) // error_resilient_mode
	HeaderWriter_put(writer, 1, 1) // intra_only
	HeaderWriter_put(writer, 0, 2) // reset_frame_context
	putSyncCode(writer)
	HeaderWriter_put(writer, 0x01, 8) // refresh_frame_flags
	putSize(writer, width, height)
	return HeaderWriter_bytes(writer)
}

// An inter frame: with foundRef its size is the first reference's, else width × height.
@(private = "file")
craftInterFrame :: proc(writer: ^HeaderWriter, width, height: u32, foundRef: bool) -> []u8 {
	writer^ = {}
	putFrameStart(writer, 0)
	HeaderWriter_put(writer, 1, 1) // frame_type: NON_KEY_FRAME
	HeaderWriter_put(writer, 1, 1) // show_frame
	HeaderWriter_put(writer, 0, 1) // error_resilient_mode
	HeaderWriter_put(writer, 0, 2) // reset_frame_context
	HeaderWriter_put(writer, 0x01, 8) // refresh_frame_flags
	for _ in 0 ..< 3 {
		HeaderWriter_put(writer, 0, 3) // ref_frame_idx
		HeaderWriter_put(writer, 0, 1) // ref_frame_sign_bias
	}
	if foundRef {
		HeaderWriter_put(writer, 1, 1)
		HeaderWriter_put(writer, 0, 1) // render_and_frame_size_different
	} else {
		HeaderWriter_put(writer, 0, 3)
		putSize(writer, width, height)
	}
	return HeaderWriter_bytes(writer)
}

// frames packed as one VP9 superframe with a 4-byte-size index.
@(private = "file")
buildSuperframe :: proc(frames: [][]u8, allocator := context.allocator) -> []u8 {
	total := 0
	for frame in frames {
		total += len(frame)
	}
	marker := u8(0xc0) | u8(3 << 3) | u8(len(frames) - 1)
	indexSize := 2 + 4 * len(frames)
	data := make([]u8, total + indexSize, allocator)
	offset := 0
	for frame in frames {
		offset += copy(data[offset:], frame)
	}
	data[offset] = marker
	for frame, i in frames {
		for byte in 0 ..< 4 {
			data[offset + 1 + 4 * i + byte] = u8(len(frame) >> uint(8 * byte))
		}
	}
	data[len(data) - 1] = marker
	return data
}

@(private = "file")
STREAM_BYTES_MAX :: 4 * 1024 * 1024
@(private = "file")
STREAM_FRAMES_MAX :: 16

// Encoded frames, copied out of the wrapper's callback into one buffer.
@(private = "file")
CapturedStream :: struct {
	count:   int,
	used:    int,
	offsets: [STREAM_FRAMES_MAX]int,
	sizes:   [STREAM_FRAMES_MAX]int,
	flags:   [STREAM_FRAMES_MAX]FrameFlags,
	bytes:   [STREAM_BYTES_MAX]u8,
}

@(private = "file")
captureStream :: proc "c" (userdata: rawptr, frame: ^EncodedFrame) {
	stream := (^CapturedStream)(userdata)
	if stream.count >= STREAM_FRAMES_MAX || stream.used + int(frame.size) > STREAM_BYTES_MAX {
		return
	}
	stream.offsets[stream.count] = stream.used
	stream.sizes[stream.count] = int(frame.size)
	stream.flags[stream.count] = frame.flags
	stream.used += copy(stream.bytes[stream.used:], frame.data[:frame.size])
	stream.count += 1
}

@(private = "file")
CapturedStream_frame :: proc(stream: ^CapturedStream, index: int) -> []u8 {
	return stream.bytes[stream.offsets[index]:][:stream.sizes[index]]
}

// Encodes frames pictures of a moving gradient at width × height with temporalLayers layers.
@(private = "file")
encodeStream :: proc(
	width, height, frames, temporalLayers, kbps: int,
	allocator := context.allocator,
) -> ^CapturedStream {
	errorBuffer: [256]u8
	config := EncoderConfig {
		kind           = .Camera,
		width          = i32(width),
		height         = i32(height),
		fps            = 30,
		targetKbps     = i32(kbps),
		temporalLayers = i32(temporalLayers),
	}
	encoder, createError := encoderCreate(config, errorBuffer[:])
	assert(encoder != nil, fmt.tprintf("expected an encoder, got %q", createError))
	defer encoderDestroy(encoder)
	chromaWidth := (width + 1) / 2
	chromaHeight := (height + 1) / 2
	pixels := make([]u8, width * height + 2 * chromaWidth * chromaHeight, allocator)
	defer delete(pixels, allocator)
	stream := new(CapturedStream, allocator)
	for index in 0 ..< frames {
		for y in 0 ..< height {
			for x in 0 ..< width {
				pixels[y * width + x] = u8((x + y + 8 * index) & 0xff)
			}
		}
		for &pixel in pixels[width * height:] {
			pixel = 128
		}
		image := Image {
			planes  = {
				raw_data(pixels),
				raw_data(pixels[width * height:]),
				raw_data(pixels[width * height + chromaWidth * chromaHeight:]),
			},
			strides = {i32(width), i32(chromaWidth), i32(chromaWidth)},
			width   = i32(width),
			height  = i32(height),
		}
		produced := encoderEncode(encoder, image, i64(index * 3000), false, captureStream, stream)
		assert(produced == 1, fmt.tprintf("expected one frame, got %d", produced))
	}
	assert(stream.count == frames, fmt.tprintf("expected %d frames, got %d", frames, stream.count))
	return stream
}

// Headers that claim more than the limit are refused with .TooLarge, which only the wrapper's
// header check returns, before vpx_codec_decode: libvpx never sees them, so it never allocates
// for them. Keyframes, intra-only frames, inter frames with an explicit size and a superframe
// hiding such a frame behind a valid one are all caught; a reference's size is trusted.
@(test)
testDecoderRefusesOversizeHeaders :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	errorBuffer: [256]u8
	decoder, decoderErrorText := decoderCreate(1, errorBuffer[:])
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText))
	defer decoderDestroy(decoder)
	writer: HeaderWriter

	Case :: struct {
		width, height: u32,
	}
	oversize := [?]Case{{16384, 16384}, {65536, 65536}, {3841, 2160}, {3840, 2161}, {1, 4096}}
	for size in oversize {
		_, result, _ := decoderDecode(decoder, craftKeyframe(&writer, size.width, size.height))
		assert(
			result == .TooLarge,
			fmt.tprintf(
				"expected a %dx%d keyframe refused, got %v",
				size.width,
				size.height,
				result,
			),
		)
		message := decoderError(decoder)
		assert(
			strings.contains(message, "larger than the decoder's limit of 3840x2160"),
			fmt.tprintf("expected the limit in the error, got %q", message),
		)
		_, result, _ = decoderDecode(decoder, craftIntraOnly(&writer, size.width, size.height))
		assert(result == .TooLarge, fmt.tprintf("expected an intra-only frame refused: %v", result))
		_, result, _ = decoderDecode(
			decoder,
			craftInterFrame(&writer, size.width, size.height, false),
		)
		assert(result == .TooLarge, fmt.tprintf("expected an inter frame refused: %v", result))
	}

	// A real stream first, so the references hold a 64x48 picture.
	stream := encodeStream(64, 48, 2, 1, 300)
	defer free(stream)
	keyframe := CapturedStream_frame(stream, 0)
	decoded, result, _ := decoderDecode(decoder, keyframe)
	assert(result == .Picture, fmt.tprintf("expected the real keyframe to decode: %v", result))
	// show_existing_frame of slot 0: the keyframe's picture again.
	showExisting := [?]u8{0x88}
	decoded, result, _ = decoderDecode(decoder, showExisting[:])
	assert(
		result == .Picture && decoded.width == 64 && decoded.height == 48,
		fmt.tprintf("expected show_existing_frame to show the keyframe, got %v", result),
	)
	_, result, _ = decoderDecode(decoder, craftInterFrame(&writer, 16384, 16384, false))
	assert(result == .TooLarge, fmt.tprintf("expected an inter frame refused: %v", result))
	// A size taken from a reference is not the header's to check (libvpx may still refuse the
	// made-up rest of the frame, and then waits for a keyframe).
	_, result, _ = decoderDecode(decoder, craftInterFrame(&writer, 0, 0, true))
	assert(result != .TooLarge, "expected a reference's size to be trusted")

	// A superframe that hides an oversize keyframe behind the valid one, in either order.
	hidden := buildSuperframe({keyframe, craftKeyframe(&writer, 16384, 16384)})
	defer delete(hidden)
	_, result, _ = decoderDecode(decoder, hidden)
	assert(result == .TooLarge, fmt.tprintf("expected a hidden oversize frame refused: %v", result))
	leading := buildSuperframe({craftInterFrame(&writer, 8192, 8192, false), keyframe})
	defer delete(leading)
	_, result, _ = decoderDecode(decoder, leading)
	assert(result == .TooLarge, fmt.tprintf("expected a leading oversize refused: %v", result))
	// The decoder still works afterwards, and a valid superframe decodes.
	valid := buildSuperframe({keyframe, CapturedStream_frame(stream, 1)})
	defer delete(valid)
	decoded, result, _ = decoderDecode(decoder, valid)
	assert(
		result == .Picture && decoded.width == 64 && decoded.height == 48,
		fmt.tprintf("expected a valid superframe to decode, got %v", result),
	)

	// Profiles other than 0 and profile 3's reserved bit are refused before libvpx.
	_, result, _ = decoderDecode(decoder, craftKeyframe(&writer, 64, 48, 1))
	assert(result == .Error, fmt.tprintf("expected profile 1 refused, got %v", result))
	assert(
		strings.contains(decoderError(decoder), "profile 1 is not supported"),
		fmt.tprintf("expected the profile in the error, got %q", decoderError(decoder)),
	)
	writer = {}
	putFrameStart(&writer, 3, 1)
	_, result, _ = decoderDecode(decoder, HeaderWriter_bytes(&writer))
	assert(result == .Error, fmt.tprintf("expected the reserved profile refused, got %v", result))
}

// Truncated headers, broken superframe indexes and random bytes are refused (or decode to a
// picture within the limit), never crash, and never return .Picture above the limit.
@(test)
testDecoderRefusesTruncatedAndRandomData :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	errorBuffer: [256]u8
	decoder, decoderErrorText := decoderCreate(1, errorBuffer[:], 64, 64)
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText))
	defer decoderDestroy(decoder)
	writer: HeaderWriter
	oversize := craftKeyframe(&writer, 16384, 16384)
	// Every cut of the header before its size ends (68 bits: 9 bytes) is unreadable.
	for length in 1 ..= 8 {
		_, result, _ := decoderDecode(decoder, oversize[:length])
		assert(result == .Error, fmt.tprintf("expected %d bytes refused, got %v", length, result))
		message := decoderError(decoder)
		assert(
			strings.contains(message, "unreadable VP9 frame header"),
			fmt.tprintf("expected the header check's error at %d bytes, got %q", length, message),
		)
	}
	// An index whose first marker is missing, one longer than the data, a frame past the end.
	badIndex := [?]u8{0x82, 0x49, 0x83, 0x42, 0x00, 0xc1}
	_, result, _ := decoderDecode(decoder, badIndex[:])
	assert(result == .Error, fmt.tprintf("expected a bad index refused, got %v", result))
	shortIndex := [?]u8{0xdf}
	_, result, _ = decoderDecode(decoder, shortIndex[:])
	assert(result == .Error, fmt.tprintf("expected a short index refused, got %v", result))
	overrun := [?]u8{0x82, 0xc0, 0x40, 0xc0}
	_, result, _ = decoderDecode(decoder, overrun[:])
	assert(result == .Error, fmt.tprintf("expected a frame past the end refused, got %v", result))
	zeroFrame := [?]u8{0x82, 0xc0, 0x00, 0xc0}
	_, result, _ = decoderDecode(decoder, zeroFrame[:])
	assert(result == .Error, fmt.tprintf("expected an empty frame refused, got %v", result))

	random := make([]u8, 4096)
	defer delete(random)
	state := u64(0x9e3779b97f4a7c15)
	for iteration in 0 ..< 3000 {
		length := 1 + int(state % u64(len(random)))
		for &b in random[:length] {
			state = state * 6364136223846793005 + 1442695040888963407
			b = u8(state >> 56)
		}
		// Half of them start like a frame, so they get past the frame marker.
		if iteration % 2 == 0 {
			random[0] = (random[0] & 0x3f) | 0x80
		}
		image, randomResult, _ := decoderDecode(decoder, random[:length])
		if randomResult == .Picture {
			assert(
				image.width <= 64 && image.height <= 64,
				fmt.tprintf("expected at most 64x64, got %dx%d", image.width, image.height),
			)
		}
	}
}

// A decoder whose limit is below a real stream refuses it; one at its size decodes it.
@(test)
testDecoderLimitAppliesToRealStreams :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	stream := encodeStream(320, 240, 1, 1, 500)
	defer free(stream)
	keyframe := CapturedStream_frame(stream, 0)
	errorBuffer: [256]u8
	small, _ := decoderCreate(1, errorBuffer[:], 320, 239)
	assert(small != nil, "expected a 320x239 decoder")
	defer decoderDestroy(small)
	_, result, _ := decoderDecode(small, keyframe)
	assert(result == .TooLarge, fmt.tprintf("expected 320x240 refused at 320x239, got %v", result))
	exact, _ := decoderCreate(1, errorBuffer[:], 320, 240)
	assert(exact != nil, "expected a 320x240 decoder")
	defer decoderDestroy(exact)
	decoded, exactResult, _ := decoderDecode(exact, keyframe)
	assert(
		exactResult == .Picture && decoded.width == 320 && decoded.height == 240,
		fmt.tprintf("expected 320x240 to decode at its own limit, got %v", exactResult),
	)
	bad, badError := decoderCreate(1, errorBuffer[:], 3840, 8193)
	assert(bad == nil && len(badError) > 0, "expected a limit above 8192 refused")
}

// 1280x720 and 1920x1080 streams, with and without temporal layers, decode frame by frame
// under the default limit, as does a whole stream packed into one superframe.
@(test)
testDecoderDecodesNormalStreams :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	Case :: struct {
		width, height, layers, kbps: int,
	}
	cases := [?]Case{{1280, 720, 3, 1500}, {1280, 720, 1, 1500}, {1920, 1080, 3, 3000}}
	for c in cases {
		FRAMES :: 6
		stream := encodeStream(c.width, c.height, FRAMES, c.layers, c.kbps)
		defer free(stream)
		errorBuffer: [256]u8
		decoder, decoderErrorText := decoderCreate(0, errorBuffer[:])
		assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText))
		defer decoderDestroy(decoder)
		for index in 0 ..< FRAMES {
			frame := CapturedStream_frame(stream, index)
			decoded, result, corrupted := decoderDecode(decoder, frame)
			assert(
				result == .Picture && !corrupted,
				fmt.tprintf(
					"expected frame %d of %dx%d L1T%d to decode, got %v (%s)",
					index,
					c.width,
					c.height,
					c.layers,
					result,
					decoderError(decoder),
				),
			)
			assert(
				int(decoded.width) == c.width && int(decoded.height) == c.height,
				fmt.tprintf(
					"expected %dx%d, got %dx%d",
					c.width,
					c.height,
					decoded.width,
					decoded.height,
				),
			)
		}
		frames: [FRAMES][]u8
		for index in 0 ..< FRAMES {
			frames[index] = CapturedStream_frame(stream, index)
		}
		packed := buildSuperframe(frames[:])
		defer delete(packed)
		packedDecoder, _ := decoderCreate(0, errorBuffer[:])
		assert(packedDecoder != nil, "expected a decoder")
		defer decoderDestroy(packedDecoder)
		decoded, result, _ := decoderDecode(packedDecoder, packed)
		assert(
			result == .Picture && int(decoded.width) == c.width,
			fmt.tprintf("expected the packed stream to decode, got %v", result),
		)
	}
}
