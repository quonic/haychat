package vpx

// The encoder and the decoders must stay in step (#384): what the encoder predicts later frames
// from has to be what the decoders show, pixel for pixel. When it is not, every later frame corrects
// a picture that no viewer has, and nothing notices until the next keyframe.

import "core:dynlib"
import "core:fmt"
import "core:mem"
import "core:testing"

// The encoder's own copy of the frame that it put out last; not for a discardable one
// (hcv_encoder_last_picture). The client has no use for it, so Symbols does not have it.
@(private)
encoderLastPicture :: proc(encoder: ^Encoder, loc := #caller_location) -> (picture: Image) {
	result: i32
	picture, result = encoderTryLastPicture(encoder, loc)
	assert(result == 0, fmt.tprintf("expected a picture, got %d", result), loc)
	return
}

@(private = "file")
encoderTryLastPicture :: proc(
	encoder: ^Encoder,
	loc := #caller_location,
) -> (
	picture: Image,
	result: i32,
) {
	address, found := dynlib.symbol_address(
		defaultLibrary.symbols.__handle,
		"hcv_encoder_last_picture",
	)
	assert(found, "expected the wrapper to have hcv_encoder_last_picture", loc)
	lastPicture := (proc "c" (encoder: ^Encoder, out: ^Image) -> i32)(address)
	result = lastPicture(encoder, &picture)
	return
}

// How many rows of the two pictures differ, in all three planes.
@(private)
pictureRowsDiffering :: proc(a, b: Image, loc := #caller_location) -> (rows: int) {
	assert(
		a.width == b.width && a.height == b.height,
		fmt.tprintf("expected %dx%d, got %dx%d", a.width, a.height, b.width, b.height),
		loc,
	)
	for plane in 0 ..< 3 {
		width, height := int(a.width), int(a.height)
		if plane > 0 {
			width, height = (width + 1) / 2, (height + 1) / 2
		}
		for y in 0 ..< height {
			rowA := a.planes[plane][y * int(a.strides[plane]):][:width]
			rowB := b.planes[plane][y * int(b.strides[plane]):][:width]
			if mem.compare(rowA, rowB) != 0 {
				rows += 1
			}
		}
	}
	return
}

@(private = "file")
StepCase :: struct {
	kind:     Kind,
	layers:   int,
	// The place in the layer period that the forced keyframe takes, and where in it the
	// bitrate and the size change later.
	position: int,
}

@(private = "file")
StepTest :: struct {
	using entry: StepCase,
	encoder:     ^Encoder,
	decoder:     ^Decoder,
	pixels:      []u8,
	random:      u32,
	frames:      int,
	compared:    int,
	frame:       struct {
		flags: FrameFlags,
		size:  int,
		bytes: [1 << 18]u8,
	},
}

// Encodes the next frames of a moving pattern with fresh noise in it and compares each with what a
// decoder makes of it.
@(private = "file")
StepTest_encode :: proc(
	test: ^StepTest,
	width, height, frames: int,
	what: string,
	forceKeyframe := false,
	loc := #caller_location,
) {
	chromaWidth, chromaHeight := (width + 1) / 2, (height + 1) / 2
	luma := width * height
	chroma := chromaWidth * chromaHeight
	image := Image {
		planes  = {
			raw_data(test.pixels),
			raw_data(test.pixels[luma:]),
			raw_data(test.pixels[luma + chroma:]),
		},
		strides = {i32(width), i32(chromaWidth), i32(chromaWidth)},
		width   = i32(width),
		height  = i32(height),
	}
	for index in 0 ..< frames {
		#no_bounds_check for y in 0 ..< height {
			for x in 0 ..< width {
				test.random ~= test.random << 13
				test.random ~= test.random >> 17
				test.random ~= test.random << 5
				square := ((x + 3 * test.frames) / 40 + y / 30) & 1
				test.pixels[y * width + x] = u8(90 + 60 * square + int(test.random % 24))
			}
		}
		for &pixel, position in test.pixels[luma:][:2 * chroma] {
			pixel = u8(100 + (position + 5 * test.frames) % 56)
		}
		produced := encoderEncode(
			test.encoder,
			image,
			i64(test.frames) * 3000,
			forceKeyframe && index == 0,
			proc "c" (userdata: rawptr, frame: ^EncodedFrame) {
				captured := (^StepTest)(userdata)
				captured.frame.flags = frame.flags
				captured.frame.size = copy(captured.frame.bytes[:], frame.data[:frame.size])
			},
			test,
		)
		assert(produced == 1, encoderError(test.encoder), loc)
		test.frames += 1
		frame := &test.frame
		assert(frame.size < len(frame.bytes), "expected a frame that fits the buffer", loc)
		assert(
			!forceKeyframe || index > 0 || .Keyframe in frame.flags,
			"expected a keyframe",
			loc,
		)
		decoded, result, corrupted := decoderDecode(test.decoder, frame.bytes[:frame.size])
		assert(result == .Picture && !corrupted, decoderError(test.decoder), loc)
		if .Discardable in frame.flags {
			continue
		}
		test.compared += 1
		rows := pictureRowsDiffering(encoderLastPicture(test.encoder), decoded)
		assert(
			rows == 0,
			fmt.tprintf(
				"%v, position %d, %s, frame %d (%v): %d rows are not what the encoder has",
				test.entry.kind,
				test.position,
				what,
				index,
				frame.flags,
				rows,
			),
			loc,
		)
	}
}

// A keyframe that a viewer asked for comes at any place in the layer period; so do a new bitrate
// and a new size (which starts the encoder again).
@(test)
testEncoderStaysInStepWithDecoders :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	WIDTH :: 640
	HEIGHT :: 360
	for kind in Kind {
		for layers in 1 ..= MAX_TEMPORAL_LAYERS {
			// L1T1, L1T2 and L1T3 repeat after 1, 2 and 4 frames.
			for position in 0 ..< (1 << uint(layers - 1)) {
				test := new(StepTest)
				defer free(test)
				test.entry = {kind, layers, position}
				test.random = 2463534242
				test.pixels = make([]u8, WIDTH * HEIGHT * 3 / 2)
				defer delete(test.pixels)
				config := EncoderConfig {
					kind           = kind,
					width          = WIDTH,
					height         = HEIGHT,
					fps            = 30,
					targetKbps     = 800,
					temporalLayers = i32(layers),
				}
				errorBuffer: [256]u8
				errorText: string
				test.encoder, errorText = encoderCreate(config, errorBuffer[:])
				assert(test.encoder != nil, errorText)
				defer encoderDestroy(test.encoder)
				picture, result := encoderTryLastPicture(test.encoder)
				assert(
					result == -1 && picture == {},
					fmt.tprintf("expected no picture before the first, got %d", result),
				)
				test.decoder, errorText = decoderCreate(1, errorBuffer[:])
				assert(test.decoder != nil, errorText)
				defer decoderDestroy(test.decoder)

				StepTest_encode(test, WIDTH, HEIGHT, 4 + position, "the start")
				StepTest_encode(test, WIDTH, HEIGHT, 8 + position, "a forced keyframe", true)
				assert(encoderSetBitrate(test.encoder, 3000), encoderError(test.encoder))
				StepTest_encode(test, WIDTH, HEIGHT, 8 + position, "a new bitrate")
				config.width, config.height, config.targetKbps = 426, 240, 1200
				assert(encoderReconfigure(test.encoder, config), encoderError(test.encoder))
				StepTest_encode(test, 426, 240, 4 + position, "a new size")
				StepTest_encode(test, 426, 240, 5, "a keyframe after the new size", true)
				assert(
					test.compared >= test.frames / 2,
					fmt.tprintf("compared %d of %d frames", test.compared, test.frames),
				)
			}
		}
	}
}
