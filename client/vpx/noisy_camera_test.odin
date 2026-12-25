package vpx

// The noise of a camera in poor light (#393). It is new in every picture, so it can take several
// times the target even at the coarsest quantizer of an ordinary frame. Then the frames must get
// coarser until they fit, and only then: a camera without much noise, and a screen, are encoded as
// if that did not exist.

import "core:dynlib"
import "core:fmt"
import "core:log"
import "core:testing"

// The coarsest quantizer of an ordinary frame (HCV_QUANTIZER_MAX).
@(private = "file")
ORDINARY_COARSEST :: 52

// The quantizer of the last frame, 0 to 63 (hcv_encoder_last_quantizer, for tests only).
@(private)
encoderLastQuantizer :: proc(encoder: ^Encoder, loc := #caller_location) -> int {
	address, found := dynlib.symbol_address(
		defaultLibrary.symbols.__handle,
		"hcv_encoder_last_quantizer",
	)
	assert(found, "expected the wrapper to have hcv_encoder_last_quantizer", loc)
	lastQuantizer := (proc "c" (encoder: ^Encoder) -> i32)(address)
	quantizer := int(lastQuantizer(encoder))
	assert(quantizer >= 0, fmt.tprintf("expected a quantizer, got %d", quantizer), loc)
	return quantizer
}

// Noise repeats after this many pixels both ways; each picture takes it from another place.
@(private = "file")
NOISE_SIZE :: 256

@(private = "file")
CameraTest :: struct {
	using test: LimitTest,
	decoder:    ^Decoder,
	noise:      [NOISE_SIZE * NOISE_SIZE]i8,
	drawn:      int,
}

@(private = "file")
CameraTest_open :: proc(
	camera: ^CameraTest,
	width, height, fps, kbps: int,
	kind := Kind.Camera,
	loc := #caller_location,
) {
	camera.test = LimitTest_open(width, height, fps, kbps, kind)
	errorBuffer: [256]u8
	errorText: string
	camera.decoder, errorText = decoderCreate(0, errorBuffer[:])
	assert(camera.decoder != nil, fmt.tprintf("expected a decoder, got %q", errorText), loc)
	// Neighbouring pixels share some of it, as after a camera's own processing. Its deviation is
	// 16 of 255.
	white: [NOISE_SIZE * NOISE_SIZE]i32
	for &sample in white {
		random := TestPicture_random(&camera.picture)
		for shift in ([?]uint{8, 16, 24, 32}) {
			sample += i32(random >> shift & 0xff)
		}
		sample -= 4 * 255 / 2
	}
	for y in 0 ..< NOISE_SIZE {
		for x in 0 ..< NOISE_SIZE {
			sum: i32
			for dy in 0 ..< 3 {
				row := (y + dy) % NOISE_SIZE * NOISE_SIZE
				for dx in 0 ..< 3 {
					sum += white[row + (x + dx) % NOISE_SIZE]
				}
			}
			camera.noise[y * NOISE_SIZE + x] = i8(clamp(sum / 28, -127, 127))
		}
	}
	luma := width * height
	for &pixel in camera.picture.pixels[luma:] {
		pixel = 128
	}
}

@(private = "file")
CameraTest_close :: proc(camera: ^CameraTest) {
	decoderDestroy(camera.decoder)
	LimitTest_close(&camera.test)
}

// The next picture: shelves, and somebody who moves a little in front of them. sixteenths is how
// much of the noise there is.
@(private = "file")
CameraTest_draw :: proc(camera: ^CameraTest, sixteenths: int) {
	width := int(camera.picture.image.width)
	height := int(camera.picture.image.height)
	random := TestPicture_random(&camera.picture)
	noiseX := int(random >> 8) % NOISE_SIZE
	noiseY := int(random >> 24) % NOISE_SIZE
	// Back and forth by a sixteenth of the width in four seconds.
	step := camera.drawn % 120
	centerX := width / 2 + (step < 60 ? step - 30 : 90 - step) * width / 960
	camera.drawn += 1
	#no_bounds_check for y in 0 ..< height {
		row := camera.picture.pixels[y * width:][:width]
		noise := camera.noise[(y + noiseY) % NOISE_SIZE * NOISE_SIZE:][:NOISE_SIZE]
		shelf := y * 5 / height * height / 5
		for &pixel, x in row {
			value := 70 + x * 40 / width + (x * 24 / width) % 3 * 12
			if y - shelf < height / 40 {
				value -= 35
			}
			dx := (x - centerX) * 7 / 4
			dy := y - height * 3 / 5
			if dx * dx + dy * dy < height * height / 10 {
				value = 150 - dx * 40 / height - dy * 25 / height
			}
			if sixteenths > 0 {
				value += int(noise[(x + noiseX) % NOISE_SIZE]) * sixteenths / 16
			}
			pixel = u8(clamp(value, 0, 255))
		}
	}
}

// Encodes the picture and returns its quantizer. A viewer shows what the encoder refers to.
@(private = "file")
CameraTest_encode :: proc(
	camera: ^CameraTest,
	forceKeyframe := false,
	loc := #caller_location,
) -> int {
	LimitTest_encode(&camera.test, forceKeyframe)
	frame := camera.frame
	assert(frame.size <= MAX_FRAME_BYTES, fmt.tprintf("a frame has %d bytes", frame.size), loc)
	decoded, result, corrupted := decoderDecode(camera.decoder, frame.bytes[:frame.size])
	assert(
		result == .Picture && !corrupted,
		fmt.tprintf("expected a picture, got %v, %v", result, corrupted),
		loc,
	)
	if .Discardable not_in frame.flags {
		rows := pictureRowsDiffering(encoderLastPicture(camera.encoder), decoded)
		assert(rows == 0, fmt.tprintf("%d rows are not what the encoder has", rows), loc)
	}
	return encoderLastQuantizer(camera.encoder)
}

// 640x360 at 150 kbit/s with noise that takes six times that at the ordinary quantizers.
@(test)
testNoisyCameraHoldsItsBitrate :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	FPS :: 30
	KBPS :: 150
	camera := new(CameraTest)
	defer free(camera)
	CameraTest_open(camera, 640, 360, FPS, KBPS)
	defer CameraTest_close(camera)
	secondKbps: [4]int
	quantizer: int
	for &kbps in secondKbps {
		bytes := 0
		for _ in 0 ..< FPS {
			CameraTest_draw(camera, 16)
			quantizer = CameraTest_encode(camera)
			bytes += camera.frame.size
		}
		kbps = bytes * 8 / 1000
	}
	log.infof("%v kbit/s, then quantizer %d", secondKbps, quantizer)
	assert(
		quantizer > ORDINARY_COARSEST,
		fmt.tprintf("expected coarser frames, got quantizer %d", quantizer),
	)
	// In the first second it falls behind: that is how it is noticed.
	for kbps in secondKbps[1:] {
		assert(
			kbps > KBPS * 8 / 10 && kbps < KBPS * 12 / 10,
			fmt.tprintf("expected about %d kbit/s, got %v", KBPS, secondKbps),
		)
	}
}

// Without much noise nothing changes: no frame is coarser than an ordinary one, not even a
// keyframe or while the bitrate is a little above the target.
@(test)
testQuietCameraKeepsItsQuantizers :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	Case :: struct {
		width, height, noise, frames: int,
	}
	cases := [?]Case{{640, 360, 0, 100}, {640, 360, 4, 100}, {1280, 720, 0, 50}, {1280, 720, 1, 50}}
	camera := new(CameraTest)
	defer free(camera)
	for entry in cases {
		camera^ = {}
		CameraTest_open(camera, entry.width, entry.height, 30, 150)
		defer CameraTest_close(camera)
		coarsest := 0
		for index in 0 ..< entry.frames {
			CameraTest_draw(camera, entry.noise)
			quantizer := CameraTest_encode(camera, forceKeyframe = index == entry.frames - 5)
			coarsest = max(coarsest, quantizer)
		}
		// The keyframes are that coarse, or the test would show nothing.
		assert(
			coarsest == ORDINARY_COARSEST,
			fmt.tprintf("%v: expected at most %d, got %d", entry, ORDINARY_COARSEST, coarsest),
		)
	}
}

// Text in quantizer 63 cannot be read, so a screen may take more than its target instead.
@(test)
testNoisyScreenKeepsItsQuantizers :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	camera := new(CameraTest)
	defer free(camera)
	CameraTest_open(camera, 640, 360, 30, 150, .Screen)
	defer CameraTest_close(camera)
	for index in 0 ..< 60 {
		CameraTest_draw(camera, 16)
		quantizer := CameraTest_encode(camera)
		assert(
			quantizer <= ORDINARY_COARSEST,
			fmt.tprintf("frame %d has quantizer %d", index, quantizer),
		)
	}
}

// The client encodes the next picture when the last one is sent, at one and a half times the
// target. Where that is what sets the pace, a frame may be worth seconds, and libvpx makes the next
// one even larger, since there are so few. It must not stay like that.
@(test)
testHeldBackCameraRecovers :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	FPS :: 30
	KBPS :: 150
	SECONDS :: 11
	camera := new(CameraTest)
	defer free(camera)
	CameraTest_open(camera, 1280, 720, FPS, KBPS)
	defer CameraTest_close(camera)
	pictures: [SECONDS]int
	for camera.pts < SECONDS * 90000 {
		pictures[camera.pts / 90000] += 1
		CameraTest_draw(camera, 16)
		// Set below, from the frame's size.
		camera.step = 0
		CameraTest_encode(camera)
		camera.pts += max(90000 / FPS, i64(camera.frame.size) * 8 * 90 / (KBPS * 3 / 2))
	}
	log.infof("%v pictures a second", pictures)
	// Two a second at the ordinary quantizers.
	for count in pictures[SECONDS - 3:] {
		assert(count >= 10, fmt.tprintf("expected more pictures a second, got %v", pictures))
	}
}

// After noise that is too much even for the coarsest quantizer, the camera is an ordinary one again
// within seconds, however long the noise was.
@(test)
testTheNoiseIsForgotten :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	camera := new(CameraTest)
	defer free(camera)
	CameraTest_open(camera, 640, 360, 30, 60)
	defer CameraTest_close(camera)
	quantizer: int
	for _ in 0 ..< 150 {
		CameraTest_draw(camera, 16)
		quantizer = CameraTest_encode(camera)
	}
	assert(quantizer == 63, fmt.tprintf("expected quantizer 63 for the noise, got %d", quantizer))
	for _ in 0 ..< 180 {
		CameraTest_draw(camera, 0)
		CameraTest_encode(camera)
	}
	// A keyframe at this bitrate is as coarse as it may be.
	CameraTest_draw(camera, 0)
	quantizer = CameraTest_encode(camera, forceKeyframe = true)
	assert(
		quantizer == ORDINARY_COARSEST,
		fmt.tprintf("expected quantizer %d, got %d", ORDINARY_COARSEST, quantizer),
	)
}

// The limit of a frame's size (#351) holds for a camera that is behind too: a frame above the
// ordinary quantizers that is too large is encoded again at a coarser one still.
@(test)
testTooLargeFrameOfABehindCamera :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	test := LimitTest_open(3840, 2160, 30, 10000, .Camera)
	defer LimitTest_close(&test)
	for &pixel in test.picture.pixels {
		pixel = 128
	}
	LimitTest_encode(&test)
	TestPicture_redraw(&test.picture, .Noise, 400)
	LimitTest_encode(&test)
	assert(
		test.frame.encodes == 1 && encoderLastQuantizer(test.encoder) <= ORDINARY_COARSEST,
		"expected an ordinary frame",
	)
	// Now that frame is worth a second, half a second more than a camera may be behind.
	kbps := test.frame.size * 8 / 1000
	assert(encoderSetBitrate(test.encoder, kbps), "expected a new bitrate")
	LimitTest_encode(&test)
	// Until that one is paid for too.
	test.pts += i64(test.frame.size) * 8 * 90 / i64(kbps)
	behind := encoderLastQuantizer(test.encoder)
	assert(
		behind > ORDINARY_COARSEST && behind < 60,
		fmt.tprintf("expected a quantizer between the two, got %d", behind),
	)
	TestPicture_draw(&test.picture, .Noise)
	LimitTest_encode(&test)
	frame := test.frame
	coarser := encoderLastQuantizer(test.encoder)
	log.infof("quantizer %d, then %d encodes, %d", behind, frame.encodes, coarser)
	assert(
		frame.encodes > 1 && frame.encodes <= MAX_ENCODES_PER_FRAME,
		fmt.tprintf("expected it to be encoded again, got %d encodes", frame.encodes),
	)
	assert(
		frame.size <= MAX_FRAME_BYTES && coarser >= 60,
		fmt.tprintf("%d bytes at quantizer %d", frame.size, coarser),
	)
}
