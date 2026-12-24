package vpx

// Frames that are too large to send (#351): a frame larger than MAX_FRAME_BYTES is encoded
// again, coarser, and a picture that changes all the time does not make that the rule. The
// pictures are the hardest ones: a screen full of small text, another one, and noise.
//
// HAYCHAT_VIDEO_FRAME_LIMIT=1 with testMeasureFrameLimit prints what it costs. Point
// HAYCHAT_VIDEO_LIBRARY at a wrapper built before #351 for the numbers without it.

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

MEASURE_ENV :: "HAYCHAT_VIDEO_FRAME_LIMIT"

HEADER :: #load("native/haychat_video.h", string)

// The number a "#define NAME NUMBER" in the wrapper's header has.
@(private = "file")
headerNumber :: proc(name: string) -> int {
	header := HEADER
	define := fmt.tprintf("#define %s ", name)
	start := strings.index(header, define)
	assert(start >= 0, fmt.tprintf("expected %s in haychat_video.h", name))
	rest := header[start + len(define):]
	line := strings.trim_space(rest[:strings.index_byte(rest, '\n')])
	value, ok := strconv.parse_int(line)
	assert(ok, fmt.tprintf("expected a number for %s, got %q", name, line))
	return value
}

// The C header and this binding keep the same numbers. client/video_engine.odin asserts that
// MAX_FRAME_BYTES is what a sealed frame may hold, so together they tie the wrapper to the
// sender and the receiver.
@(test)
testNumbersMatchTheHeader :: proc(t: ^testing.T) {
	Case :: struct {
		name:  string,
		value: int,
	}
	cases := [?]Case {
		{"HCV_ABI_VERSION", ABI_VERSION},
		{"HCV_MAX_TEMPORAL_LAYERS", MAX_TEMPORAL_LAYERS},
		{"HCV_MAX_FRAME_BYTES", MAX_FRAME_BYTES},
		{"HCV_MAX_ENCODES_PER_FRAME", MAX_ENCODES_PER_FRAME},
	}
	for entry in cases {
		found := headerNumber(entry.name)
		assert(
			found == entry.value,
			fmt.tprintf("expected %s = %d, got %d", entry.name, entry.value, found),
		)
	}
	_ = t
}

// ── Pictures ──────────────────────────────────────────────────────

@(private = "file")
Content :: enum {
	// A screen full of 7x13 text; each page is another one.
	Text,
	// Every byte from 0 to 255: no picture is harder.
	Noise,
	// Noise that a coarse quantizer hardly sees.
	FaintNoise,
}

@(private = "file")
TestPicture :: struct {
	image:  Image,
	pixels: []u8,
	random: u64,
}

@(private = "file")
TestPicture_make :: proc(width, height: int) -> TestPicture {
	luma := width * height
	chromaWidth := (width + 1) / 2
	chroma := chromaWidth * ((height + 1) / 2)
	pixels := make([]u8, luma + 2 * chroma)
	return {
		image = {
			planes = {
				raw_data(pixels),
				raw_data(pixels[luma:]),
				raw_data(pixels[luma + chroma:]),
			},
			strides = {i32(width), i32(chromaWidth), i32(chromaWidth)},
			width = i32(width),
			height = i32(height),
		},
		pixels = pixels,
		random = 88172645463325252,
	}
}

@(private = "file")
TestPicture_random :: proc(picture: ^TestPicture) -> u64 {
	picture.random ~= picture.random << 13
	picture.random ~= picture.random >> 7
	picture.random ~= picture.random << 17
	return picture.random
}

// Draws the next picture of this content, a different one each time.
@(private = "file")
TestPicture_draw :: proc(picture: ^TestPicture, content: Content) {
	#no_bounds_check switch content {
	case .Noise:
		words := (cast([^]u64)raw_data(picture.pixels))[:len(picture.pixels) / size_of(u64)]
		for &word in words {
			word = TestPicture_random(picture)
		}
	case .FaintNoise:
		words := (cast([^]u64)raw_data(picture.pixels))[:len(picture.pixels) / size_of(u64)]
		for &word in words {
			// Every byte from 0x60 to 0x9f.
			word = 0x6060606060606060 + TestPicture_random(picture) & 0x3f3f3f3f3f3f3f3f
		}
	case .Text:
		GLYPHS :: 96
		CELL_WIDTH :: 7
		CELL_HEIGHT :: 13
		glyphs: [GLYPHS][CELL_HEIGHT][CELL_WIDTH]u8
		for &glyph in glyphs {
			for &row in glyph {
				row = 235
			}
			// A letter is four strokes, across or down.
			for _ in 0 ..< 4 {
				random := TestPicture_random(picture)
				x := 1 + int(random >> 8) % 5
				y := 2 + int(random >> 16) % 8
				if random & 1 == 0 {
					for column in 1 ..< CELL_WIDTH - 1 {
						glyph[y][column] = 30
					}
				} else {
					for row in y ..< min(y + 6, CELL_HEIGHT - 2) {
						glyph[row][x] = 30
					}
				}
			}
		}
		width := int(picture.image.width)
		height := int(picture.image.height)
		for &pixel in picture.pixels[:width * height] {
			pixel = 235
		}
		for &pixel in picture.pixels[width * height:] {
			pixel = 128
		}
		for y := 0; y + CELL_HEIGHT <= height; y += CELL_HEIGHT {
			for x := 0; x + CELL_WIDTH <= width; x += CELL_WIDTH {
				// Some cells are spaces.
				letter := int(TestPicture_random(picture) >> 32) % 110
				if letter >= GLYPHS {
					continue
				}
				for &row, index in glyphs[letter] {
					copy(picture.pixels[(y + index) * width + x:][:CELL_WIDTH], row[:])
				}
			}
		}
	}
}

// Draws another picture in the upper rows only.
@(private = "file")
TestPicture_redraw :: proc(picture: ^TestPicture, content: Content, rows: int) {
	width := int(picture.image.width)
	luma := width * int(picture.image.height)
	chroma := (len(picture.pixels) - luma) / 2
	before := make([]u8, len(picture.pixels))
	defer delete(before)
	copy(before, picture.pixels)
	TestPicture_draw(picture, content)
	keptLuma := width * rows
	keptChroma := int(picture.image.strides[1]) * (rows / 2)
	copy(picture.pixels[keptLuma:luma], before[keptLuma:luma])
	for start in ([?]int{luma, luma + chroma}) {
		kept := start + keptChroma
		copy(picture.pixels[kept:start + chroma], before[kept:start + chroma])
	}
}

// The last frame that came out. Its bytes are kept only when they are within the limit.
@(private = "file")
LimitedFrame :: struct {
	size:       int,
	flags:      FrameFlags,
	temporalID: int,
	encodes:    int,
	bytes:      [MAX_FRAME_BYTES]u8,
}

@(private = "file")
captureLimitedFrame :: proc "c" (userdata: rawptr, frame: ^EncodedFrame) {
	captured := (^LimitedFrame)(userdata)
	captured.size = int(frame.size)
	captured.flags = frame.flags
	captured.temporalID = int(frame.temporalID)
	captured.encodes = int(frame.encodes)
	if captured.size <= MAX_FRAME_BYTES {
		copy(captured.bytes[:], frame.data[:frame.size])
	}
}

@(private = "file")
LimitTest :: struct {
	encoder: ^Encoder,
	picture: TestPicture,
	frame:   ^LimitedFrame,
	pts:     i64,
	step:    i64,
}

@(private = "file")
LimitTest_open :: proc(width, height, fps, kbps: int) -> (test: LimitTest) {
	errorBuffer: [256]u8
	createError: string
	test.encoder, createError = encoderCreate(
		{
			kind = .Screen,
			width = i32(width),
			height = i32(height),
			fps = i32(fps),
			targetKbps = i32(kbps),
			temporalLayers = 3,
		},
		errorBuffer[:],
	)
	assert(test.encoder != nil, fmt.tprintf("expected an encoder, got %q", createError))
	test.picture = TestPicture_make(width, height)
	test.frame = new(LimitedFrame)
	test.step = 90000 / i64(fps)
	return
}

@(private = "file")
LimitTest_close :: proc(test: ^LimitTest) {
	encoderDestroy(test.encoder)
	delete(test.picture.pixels)
	free(test.frame)
}

// Encodes the picture as it is and returns how long that took.
@(private = "file")
LimitTest_encode :: proc(test: ^LimitTest, forceKeyframe := false) -> time.Duration {
	started := time.tick_now()
	produced := encoderEncode(
		test.encoder,
		test.picture.image,
		test.pts,
		forceKeyframe,
		captureLimitedFrame,
		test.frame,
	)
	elapsed := time.tick_since(started)
	assert(
		produced == 1,
		fmt.tprintf("expected one frame, got %d (%s)", produced, encoderError(test.encoder)),
	)
	test.pts += test.step
	return elapsed
}

// ── Tests ─────────────────────────────────────────────────────────

// How far the decoded luma is from the picture's, on average.
@(private = "file")
lumaError :: proc(picture, decoded: Image) -> f64 {
	width := int(picture.width)
	total := 0
	rows := 0
	// Every seventh row is plenty.
	#no_bounds_check for y := 0; y < int(picture.height); y += 7 {
		source := picture.planes[0][y * int(picture.strides[0]):][:width]
		shown := decoded.planes[0][y * int(decoded.strides[0]):][:width]
		for x in 0 ..< width {
			total += abs(int(source[x]) - int(shown[x]))
		}
		rows += 1
	}
	return f64(total) / f64(rows * width)
}

// A 3840x2160 screen full of text at a high bitrate: the first keyframe, and the one that a new
// page turns into, can both be sent; the page that stays gets sharp without another one that is
// too large; and a decoder shows them all.
@(test)
testTextPagesFitTheFrameLimit :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	FPS :: 10
	test := LimitTest_open(3840, 2160, FPS, 50000)
	defer LimitTest_close(&test)
	errorBuffer: [256]u8
	decoder, decoderErrorText := decoderCreate(0, errorBuffer[:])
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText))
	defer decoderDestroy(decoder)

	// The first page stays for two and a half seconds, the second is only the change to it.
	pageFrames := [?]int{FPS * 5 / 2, 5}
	for frames, page in pageFrames {
		TestPicture_draw(&test.picture, .Text)
		firstError, lastError: f64
		for index in 0 ..< frames {
			LimitTest_encode(&test)
			frame := test.frame
			assert(
				frame.size <= MAX_FRAME_BYTES,
				fmt.tprintf("page %d, frame %d has %d bytes", page, index, frame.size),
			)
			if index == 0 {
				assert(
					frame.encodes > 1 && frame.encodes <= MAX_ENCODES_PER_FRAME,
					fmt.tprintf("page %d was encoded %d times", page, frame.encodes),
				)
				assert(
					frame.flags == {.Keyframe, .LayerSync},
					fmt.tprintf("expected a keyframe for page %d, got %v", page, frame.flags),
				)
			} else {
				assert(
					frame.encodes == 1 && .Keyframe not_in frame.flags,
					fmt.tprintf("frame %d: %d encodes, %v", index, frame.encodes, frame.flags),
				)
			}
			// The layer period starts again at each keyframe.
			layers := [?]int{0, 2, 1, 2}
			assert(
				frame.temporalID == layers[index % 4],
				fmt.tprintf("frame %d is in layer %d", index, frame.temporalID),
			)
			decoded, result, corrupted := decoderDecode(decoder, frame.bytes[:frame.size])
			assert(
				result == .Picture && !corrupted && decoded.width == 3840,
				fmt.tprintf("page %d, frame %d: %v, %v", page, index, result, corrupted),
			)
			if index == 0 {
				firstError = lumaError(test.picture.image, decoded)
			} else if index == frames - 1 {
				lastError = lumaError(test.picture.image, decoded)
			}
		}
		log.infof("page %d: mean error %.1f, then %.1f", page, firstError, lastError)
		if page == 0 {
			// About half in the end; without sharpening it stays within a tenth.
			assert(
				lastError < firstError * 0.7,
				fmt.tprintf(
					"expected a sharper page: error %.1f, then %.1f",
					firstError,
					lastError,
				),
			)
		}
	}
}

// Frames of a 3840x2160 screen that are far apart, or not always as far.
@(private = "file")
SlowCase :: struct {
	content:     Content,
	// Milliseconds from each frame to the next, over and over.
	gaps:        []i64,
	frames:      int,
	// This frame has another picture, in its upper changedRows rows (0: none has).
	changeAt:    int,
	changeTo:    Content,
	changedRows: int,
	// The most the last picture's error may be of the first one's.
	sharper:     f64,
}

// No frame is too large, only the first one and the change are encoded again (the change once),
// and the picture gets sharper.
@(private = "file")
checkSlowFrames :: proc(entry: SlowCase, kbps := 50000, loc := #caller_location) {
	test := LimitTest_open(3840, 2160, 30, kbps)
	defer LimitTest_close(&test)
	errorBuffer: [256]u8
	decoder, decoderErrorText := decoderCreate(0, errorBuffer[:])
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText), loc)
	defer decoderDestroy(decoder)

	TestPicture_draw(&test.picture, entry.content)
	encodes := make([]int, entry.frames)
	defer delete(encodes)
	firstError, lastError: f64
	for index in 0 ..< entry.frames {
		changed := index > 0 && index == entry.changeAt
		if changed {
			TestPicture_redraw(&test.picture, entry.changeTo, entry.changedRows)
		}
		test.step = entry.gaps[index % len(entry.gaps)] * 90
		LimitTest_encode(&test)
		frame := test.frame
		encodes[index] = frame.encodes
		assert(
			frame.size <= MAX_FRAME_BYTES,
			fmt.tprintf("frame %d has %d bytes", index, frame.size),
			loc,
		)
		assert(
			index == 0 || frame.encodes <= (changed ? 2 : 1),
			fmt.tprintf("frame %d: encodes %v", index, encodes[:index + 1]),
			loc,
		)
		decoded, result, corrupted := decoderDecode(decoder, frame.bytes[:frame.size])
		assert(
			result == .Picture && !corrupted,
			fmt.tprintf("frame %d: %v, %v", index, result, corrupted),
			loc,
		)
		if .Discardable not_in frame.flags {
			rows := pictureRowsDiffering(encoderLastPicture(test.encoder), decoded)
			assert(
				rows == 0,
				fmt.tprintf("frame %d: %d rows are not what the encoder has", index, rows),
				loc,
			)
		}
		if index == 0 {
			firstError = lumaError(test.picture.image, decoded)
		} else if index == entry.frames - 1 {
			lastError = lumaError(test.picture.image, decoded)
		}
	}
	log.infof("encodes %v, mean error %.1f, then %.1f", encodes, firstError, lastError)
	assert(
		lastError < firstError * entry.sharper,
		fmt.tprintf("expected a sharper picture: error %.1f, then %.1f", firstError, lastError),
		loc,
	)
}

// An unchanged Windows desktop is a frame every 500 ms (VIDEO_DXGI_IDLE_REPEAT_MS).
@(test)
testStillTextSharpensAtTwoFrames :: proc(t: ^testing.T) {
	if requireLibrary(t) {
		// With small steps that learn nothing it would still be at 0.6 or more.
		checkSlowFrames({content = .Text, gaps = {500}, frames = 10, sharper = 0.55})
	}
}

@(test)
testStillNoiseSharpensAtTwoFrames :: proc(t: ^testing.T) {
	if requireLibrary(t) {
		checkSlowFrames({content = .Noise, gaps = {500}, frames = 14, sharper = 0.7})
	}
}

@(test)
testStillTextSharpensAtAnyPace :: proc(t: ^testing.T) {
	if requireLibrary(t) {
		gaps := [?]i64{33, 33, 33, 500, 500, 1000, 5000, 17, 17}
		checkSlowFrames({content = .Text, gaps = gaps[:], frames = 14, sharper = 0.7})
	}
}

// Detail that cost nothing so far costs a lot from some quantizer on, so what the frames before
// cost is not enough to go by.
@(test)
testFaintNoiseSharpensStepByStep :: proc(t: ^testing.T) {
	if requireLibrary(t) {
		checkSlowFrames(
			{
				content = .Text,
				gaps = {1000},
				frames = 18,
				changeAt = 1,
				changeTo = .FaintNoise,
				changedRows = 2160,
				sharper = 1,
			},
			kbps = 100000,
		)
	}
}

@(test)
testAnotherPageIsEncodedAgainOnce :: proc(t: ^testing.T) {
	if requireLibrary(t) {
		checkSlowFrames(
			{
				content = .Text,
				gaps = {500},
				frames = 12,
				changeAt = 9,
				changedRows = 2160,
				sharper = 1,
			},
		)
	}
}

// The part that changed would be small enough at the ordinary coarsest quantizer, but the whole
// page, which the keyframe needs, is not.
@(test)
testHalfAPageIsEncodedAgainOnce :: proc(t: ^testing.T) {
	if requireLibrary(t) {
		checkSlowFrames(
			{
				content = .Text,
				gaps = {500},
				frames = 12,
				changeAt = 9,
				changedRows = 1300,
				sharper = 1,
			},
		)
	}
}

// A viewer asks for a keyframe right after a page that was encoded twice, once in place of a frame
// that updates nothing and once of one that does: the encoder and a decoder stay in step (#384).
@(test)
testKeyframeAfterASecondEncodeStaysInStep :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	test := LimitTest_open(3840, 2160, 2, 50000)
	defer LimitTest_close(&test)
	errorBuffer: [256]u8
	decoder, decoderErrorText := decoderCreate(0, errorBuffer[:])
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText))
	defer decoderDestroy(decoder)
	// By then the first page is so sharp that another one is too large.
	for position in ([?]int{9, 10}) {
		TestPicture_draw(&test.picture, .Text)
		for index in 0 ..= position + 3 {
			if index == position {
				TestPicture_draw(&test.picture, .Text)
			}
			LimitTest_encode(&test, forceKeyframe = index == 0 || index == position + 1)
			frame := test.frame
			assert(
				index != position || frame.encodes == 2,
				fmt.tprintf("position %d: %d encodes", position, frame.encodes),
			)
			decoded, result, corrupted := decoderDecode(decoder, frame.bytes[:frame.size])
			assert(
				result == .Picture && !corrupted,
				fmt.tprintf("position %d, frame %d: %v", position, index, result),
			)
			if .Discardable in frame.flags {
				continue
			}
			rows := pictureRowsDiffering(encoderLastPicture(test.encoder), decoded)
			assert(
				rows == 0,
				fmt.tprintf(
					"position %d, frame %d: %d rows are not what the encoder has",
					position,
					index,
					rows,
				),
			)
		}
	}
}

// Once the frames are as fine as usual again, a frame that is too large is tried with the
// ordinary coarsest quantizer first, whatever was needed before: a page of text at 2560x1440 is
// 0.6 MB that way, and half of that with the next one.
@(test)
testTheOrdinaryQuantizersComeBack :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	test := LimitTest_open(2560, 1440, 10, 100000)
	defer LimitTest_close(&test)
	TestPicture_draw(&test.picture, .Noise)
	LimitTest_encode(&test)
	noiseBytes := test.frame.size
	assert(
		test.frame.encodes > 1 && noiseBytes < MAX_FRAME_BYTES * 6 / 10,
		fmt.tprintf("noise: %d encodes, %d bytes", test.frame.encodes, noiseBytes),
	)
	TestPicture_draw(&test.picture, .Text)
	// The base layer gets finer by one or two quantizers in four frames by itself.
	for _ in 0 ..< 140 {
		LimitTest_encode(&test)
	}
	LimitTest_encode(&test, forceKeyframe = true)
	log.infof("%d bytes of noise, then %d encodes, %d bytes", noiseBytes, test.frame.encodes,
		test.frame.size)
	assert(
		test.frame.encodes == 2 &&
		test.frame.size > MAX_FRAME_BYTES * 45 / 100 &&
		test.frame.size <= MAX_FRAME_BYTES,
		fmt.tprintf("a page: %d encodes, %d bytes", test.frame.encodes, test.frame.size),
	)
}

// A 3840x2160 picture that is new noise every time, the worst there is, for two seconds: nothing
// too large comes out, and few pictures are encoded again.
@(test)
testChangingNoiseIsRarelyEncodedAgain :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	FPS :: 20
	FRAMES :: 2 * FPS
	test := LimitTest_open(3840, 2160, FPS, 50000)
	defer LimitTest_close(&test)
	again: [FRAMES]int
	total := 0
	for index in 0 ..< FRAMES {
		TestPicture_draw(&test.picture, .Noise)
		LimitTest_encode(&test)
		assert(
			test.frame.size <= MAX_FRAME_BYTES,
			fmt.tprintf("frame %d has %d bytes", index, test.frame.size),
		)
		assert(
			test.frame.encodes <= MAX_ENCODES_PER_FRAME,
			fmt.tprintf("frame %d was encoded %d times", index, test.frame.encodes),
		)
		again[index] = test.frame.encodes - 1
		total += again[index]
	}
	log.infof("encoded again: %v", again)
	assert(again[0] > 0, "expected the first keyframe to be too large at first")
	// What haychat_video.c promises for any picture (sharpen).
	for start in 0 ..= FRAMES - FPS / 2 {
		inHalfASecond := 0
		for count in again[start:][:FPS / 2] {
			inHalfASecond += count
		}
		assert(
			inHalfASecond <= MAX_ENCODES_PER_FRAME,
			fmt.tprintf("%d encodes more in half a second from frame %d", inHalfASecond, start),
		)
	}
	// Each one is a keyframe. Without the coarser quantizers for a while it would be three.
	assert(
		total - again[0] <= 2,
		fmt.tprintf("expected few encodes more after the first picture, got %v", again),
	)
}

// ── Measurement ───────────────────────────────────────────────────

// Prints, for each picture size and rate: the first keyframe, then two seconds of a picture that
// is a new one every time. Run it alone and with -o:speed.
@(test)
testMeasureFrameLimit :: proc(t: ^testing.T) {
	if os.get_env(MEASURE_ENV, context.temp_allocator) != "1" || !requireLibrary(t) {
		return
	}
	testing.set_fail_timeout(t, 10 * time.Minute)
	Case :: struct {
		width, height, fps, kbps: int,
	}
	cases := [?]Case {
		{3840, 2160, 60, 50000},
		{3840, 2160, 30, 50000},
		{2560, 1440, 60, 50000},
		{1920, 1080, 60, 50000},
	}
	log.infof("%s", builtVersion())
	log.info("| Screen | Picture | First keyframe | Frames too large | Encoded again |" +
		" Mean encode | Longest | Bitrate |")
	for entry in cases {
		for content in ([?]Content{.Text, .Noise}) {
			test := LimitTest_open(entry.width, entry.height, entry.fps, entry.kbps)
			defer LimitTest_close(&test)
			TestPicture_draw(&test.picture, content)
			first := LimitTest_encode(&test)
			firstBytes := test.frame.size
			firstEncodes := test.frame.encodes
			frames := 2 * entry.fps
			tooLarge, again, bytes := 0, 0, 0
			total, longest: time.Duration
			for _ in 0 ..< frames {
				TestPicture_draw(&test.picture, content)
				elapsed := LimitTest_encode(&test)
				total += elapsed
				longest = max(longest, elapsed)
				bytes += test.frame.size
				tooLarge += test.frame.size > MAX_FRAME_BYTES ? 1 : 0
				again += max(test.frame.encodes - 1, 0)
			}
			log.infof(
				"| %dx%d, %d fps, %d Mbit/s | %v | %.2f MB, %d encodes, %.0f ms | %d of %d |" +
				" %d | %.0f ms | %.0f ms | %.0f Mbit/s |",
				entry.width,
				entry.height,
				entry.fps,
				entry.kbps / 1000,
				content,
				f64(firstBytes) / 1e6,
				firstEncodes,
				time.duration_milliseconds(first),
				tooLarge,
				frames,
				again,
				time.duration_milliseconds(total) / f64(frames),
				time.duration_milliseconds(longest),
				f64(bytes) * 8 / 2 / 1e6,
			)
		}
	}
}
