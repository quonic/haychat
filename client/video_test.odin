package client

import "core:fmt"
import "core:log"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../common"
import "vpx"

VIDEO_TEST_REQUIRE_ENV :: "HAYCHAT_REQUIRE_VIDEO_TESTS"

// The codec tests need libhaychat-video (HAYCHAT_VIDEO_LIBRARY, set by check.sh). They skip
// with a warning without it, unless HAYCHAT_REQUIRE_VIDEO_TESTS=1 (check.sh) makes that a
// failure, so CI never skips them.
@(private = "file")
videoTestRequireLibrary :: proc(t: ^testing.T) -> bool {
	if vpx.load() {
		return true
	}
	if os.get_env(VIDEO_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("the video codec is required: %s", vpx.loadError()))
	}
	log.warnf("skipping: %s", vpx.loadError())
	return false
}

// ── Specs and pure helpers ────────────────────────────────────────

@(test)
testVideoParseSourceSpec :: proc(t: ^testing.T) {
	spec, ok := videoParseSourceSpec("pattern")
	assert(ok && spec.kind == .Pattern, "expected the default pattern")
	assert(
		spec.width == 1280 && spec.height == 720 && spec.fps == 30,
		fmt.tprintf("expected 1280x720@30, got %v", spec),
	)
	spec, ok = videoParseSourceSpec("pattern:640x360")
	assert(ok && spec.width == 640 && spec.height == 360 && spec.fps == 30, "expected 640x360@30")
	spec, ok = videoParseSourceSpec("pattern:320x240@15")
	assert(ok && spec.width == 320 && spec.height == 240 && spec.fps == 15, "expected 320x240@15")
	spec, ok = videoParseSourceSpec("file:176x144@10:/tmp/a:b.yuv")
	assert(ok && spec.kind == .File, "expected a file spec")
	assert(
		spec.width == 176 && spec.height == 144 && spec.fps == 10 && spec.path == "/tmp/a:b.yuv",
		fmt.tprintf("expected 176x144@10 and the path with its colon, got %v", spec),
	)
	spec, ok = videoParseSourceSpec("file:64x64:clip.yuv")
	assert(ok && spec.fps == 30 && spec.path == "clip.yuv", "expected the default frame rate")
	bad := [?]string {
		"",
		"pattern:",
		"pattern:640",
		"pattern:8x8",
		"pattern:640x360@0",
		"pattern:640x360@500",
		"pattern:640x360@",
		"pattern:9000x360",
		"file:",
		"file:/tmp/x.yuv",
		"file:64x64:",
		"file:64x64",
	}
	for text in bad {
		_, badOK := videoParseSourceSpec(text)
		assert(!badOK, fmt.tprintf("expected %q to be refused", text))
	}
	_ = t
}

@(test)
testVideoFitSizeAndRateLimiter :: proc(t: ^testing.T) {
	width, height := videoFitSize(1920, 1080, 1280, 720)
	assert(width == 1280 && height == 720, fmt.tprintf("expected 1280x720, got %dx%d", width,
		height))
	width, height = videoFitSize(1920, 1200, 1280, 720)
	assert(width == 1152 && height == 720, fmt.tprintf("expected 1152x720, got %dx%d", width,
		height))
	width, height = videoFitSize(641, 481, 0, 0)
	assert(width == 640 && height == 480, fmt.tprintf("expected even 640x480, got %dx%d", width,
		height))
	width, height = videoFitSize(320, 240, 1280, 720)
	assert(width == 320 && height == 240, "expected a small source to stay as it is")

	// A 30 fps source limited to 15 fps keeps every other frame; to 10 fps every third.
	limiter: VideoRateLimiter
	kept := 0
	for index in 0 ..< 30 {
		if VideoRateLimiter_accept(&limiter, i64(index) * 3000, 15) {
			kept += 1
		}
	}
	assert(kept == 15, fmt.tprintf("expected 15 of 30 frames at 15 fps, got %d", kept))
	limiter = {}
	kept = 0
	for index in 0 ..< 30 {
		if VideoRateLimiter_accept(&limiter, i64(index) * 3000, 10) {
			kept += 1
		}
	}
	assert(kept == 10, fmt.tprintf("expected 10 of 30 frames at 10 fps, got %d", kept))
	limiter = {}
	kept = 0
	for index in 0 ..< 30 {
		// A jittery 30 fps source at a 30 fps limit keeps every frame.
		jitter := i64(index % 2 == 0 ? 300 : -300)
		if VideoRateLimiter_accept(&limiter, i64(index) * 3000 + jitter, 30) {
			kept += 1
		}
	}
	assert(kept == 30, fmt.tprintf("expected every jittered frame kept, got %d", kept))
	_ = t
}

// The frame number survives a round trip through the picture at several sizes, odd ones too.
@(test)
testVideoPatternWritesAndReadsFrameNumbers :: proc(t: ^testing.T) {
	sizes := [?][2]int{{1280, 720}, {320, 240}, {161, 121}, {64, 48}}
	numbers := [?]u32{0, 1, 2, 255, 65535, 123456789, max(u32)}
	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	for size in sizes {
		assert(VideoPicture_resize(&picture, size[0], size[1]), "expected the picture")
		for number in numbers {
			videoPatternDraw(&picture, number)
			read, ok := videoPatternReadPicture(&picture)
			assert(
				ok && read == number,
				fmt.tprintf("expected %d back at %v, got %d (ok %v)", number, size, read, ok),
			)
		}
	}
	// A plain grey picture carries no number.
	assert(VideoPicture_resize(&picture, 320, 240), "expected the picture")
	for &byte in picture.buffer {
		byte = 128
	}
	_, ok := videoPatternReadPicture(&picture)
	assert(!ok, "expected a grey picture to carry no frame number")
	_ = t
}

@(test)
testVideoPatternSourceCountsFrames :: proc(t: ^testing.T) {
	source, ok, errorText := videoOpenPatternSource(96, 64, 30, false)
	assert(ok, fmt.tprintf("expected a pattern source, got %q", errorText))
	defer VideoSource_close(&source)
	for expected in 0 ..< 5 {
		frame: VideoSourceFrame
		assert(VideoSource_nextFrame(&source, &frame, 0) == .Frame, "expected a frame")
		assert(frame.index == u64(expected), "expected frame indices from 0")
		assert(
			frame.timestamp == i64(expected) * 3000,
			fmt.tprintf("expected 90 kHz timestamps, got %d", frame.timestamp),
		)
		number, read := videoPatternReadFrameNumber(frame.planes[0], frame.strides[0], 96, 64)
		assert(read && number == u32(expected), "expected the index drawn into the frame")
	}
	_, badOK, _ := videoOpenPatternSource(8, 8, 30, false)
	assert(!badOK, "expected an 8x8 pattern to be refused")
	_ = t
}

// A raw I420 file of three pattern frames loops: indices go on, pictures repeat.
@(test)
testVideoFileSourceLoops :: proc(t: ^testing.T) {
	WIDTH :: 64
	HEIGHT :: 48
	tempRoot, tempErr := os.temp_directory(context.temp_allocator)
	assert(tempErr == nil, "expected a temp directory")
	path := fmt.tprintf("%s/haychat-video-file-%d.yuv", tempRoot, os.get_pid())
	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	assert(VideoPicture_resize(&picture, WIDTH, HEIGHT), "expected the picture")
	contents := make([dynamic]u8)
	defer delete(contents)
	for number in 0 ..< 3 {
		videoPatternDraw(&picture, u32(number))
		append(&contents, ..picture.buffer[:videoI420Size(WIDTH, HEIGHT)])
	}
	// A partial fourth frame is ignored.
	append(&contents, ..picture.buffer[:100])
	assert(os.write_entire_file(path, contents[:]) == nil, "expected the file written")
	defer os.remove(path)

	spec, specOK := videoParseSourceSpec(fmt.tprintf("file:%dx%d@30:%s", WIDTH, HEIGHT, path))
	assert(specOK, "expected the file spec")
	source, ok, errorText := videoOpenSource(spec, false)
	assert(ok, fmt.tprintf("expected the file source, got %q", errorText))
	defer VideoSource_close(&source)
	for index in 0 ..< 7 {
		frame: VideoSourceFrame
		assert(VideoSource_nextFrame(&source, &frame, 0) == .Frame, "expected a frame")
		number, read := videoPatternReadFrameNumber(
			frame.planes[0],
			frame.strides[0],
			WIDTH,
			HEIGHT,
		)
		assert(
			read && number == u32(index % 3),
			fmt.tprintf("expected frame %d of the loop, got %d", index % 3, number),
		)
		assert(frame.index == u64(index), "expected the index to keep counting")
	}
	_, missingOK, _ := videoOpenFileSource("/nonexistent/clip.yuv", WIDTH, HEIGHT, 30, false)
	assert(!missingOK, "expected a missing file to be refused")
	_, smallOK, _ := videoOpenFileSource(path, 1280, 720, 30, false)
	assert(!smallOK, "expected a file without a whole frame of that size to be refused")
	_ = t
}

// ── Frame store ───────────────────────────────────────────────────

@(private = "file")
VideoTestWake :: struct {
	count: int,
}

@(private = "file")
videoTestCountWake :: proc(userdata: rawptr) {
	wake := (^VideoTestWake)(userdata)
	sync.atomic_add(&wake.count, 1)
}

@(private = "file")
videoTestFill :: proc(picture: ^VideoPicture, value: u64) {
	for &byte in picture.buffer[:videoI420Size(picture.width, picture.height)] {
		byte = u8(value)
	}
	picture.frameNumber = value
}

@(test)
testVideoFrameStorePublishesAndCoalescesWakes :: proc(t: ^testing.T) {
	store: VideoFrameStore
	VideoFrameStore_init(&store)
	defer VideoFrameStore_destroy(&store)
	wake: VideoTestWake
	VideoFrameStore_setWake(&store, videoTestCountWake, &wake)
	key := VideoStreamKey{serverID = 1, roomID = 7, userID = 3, kind = .Camera}
	writer := VideoFrameStore_openWriter(&store, key)
	assert(writer != nil, "expected a writer")
	assert(VideoFrameStore_openWriter(&store, key) == nil, "expected one writer per stream")
	other := key
	other.kind = .Screen
	screen := VideoFrameStore_openWriter(&store, other)
	assert(screen != nil, "expected the screen to be its own stream")
	keys := VideoFrameStore_keys(&store, context.temp_allocator)
	assert(len(keys) == 2, fmt.tprintf("expected two streams, got %d", len(keys)))

	reader := VideoFrameStore_acquire(&store, key)
	assert(reader != nil, "expected the reader to find the stream")
	picture, version := VideoFrameSlot_latest(reader)
	assert(picture == nil && version == 0, "expected nothing before the first publish")

	for value in 1 ..= 3 {
		back := VideoFrameSlot_backPicture(writer, 32, 16)
		videoTestFill(back, u64(value))
		VideoFrameSlot_publish(writer)
	}
	assert(wake.count == 1, fmt.tprintf("expected one wake for three publishes, got %d",
		wake.count))
	picture, version = VideoFrameSlot_latest(reader)
	assert(picture != nil && version == 3, fmt.tprintf("expected version 3, got %d", version))
	assert(picture.frameNumber == 3 && picture.buffer[0] == 3, "expected the newest picture")
	// Reading again without a publish keeps the same picture.
	again, againVersion := VideoFrameSlot_latest(reader)
	assert(again == picture && againVersion == 3, "expected the same picture again")

	assert(VideoFrameStore_takeWake(&store), "expected a pending wake")
	assert(!VideoFrameStore_takeWake(&store), "expected the wake taken")
	back := VideoFrameSlot_backPicture(writer, 64, 32)
	videoTestFill(back, 4)
	VideoFrameSlot_publish(writer)
	assert(wake.count == 2, "expected a new wake after it was taken")
	picture, version = VideoFrameSlot_latest(reader)
	assert(version == 4 && picture.width == 64 && picture.buffer[0] == 4, "expected the resize")

	// Closing the writer takes the stream out of the store; the reader keeps its picture.
	VideoFrameStore_closeWriter(writer)
	assert(VideoFrameStore_acquire(&store, key) == nil, "expected the stream gone")
	assert(VideoFrameSlot_isClosed(reader), "expected the reader to see the close")
	picture, version = VideoFrameSlot_latest(reader)
	assert(picture != nil && picture.buffer[0] == 4, "expected the last picture to stay readable")
	VideoFrameSlot_release(reader)
	VideoFrameStore_closeWriter(screen)
	_ = t
}

@(private = "file")
VideoStoreRace :: struct {
	writer:   ^VideoFrameSlot,
	frames:   int,
	finished: bool,
}

@(private = "file")
videoTestStoreWriter :: proc(data: rawptr) {
	race := (^VideoStoreRace)(data)
	for value in 1 ..= race.frames {
		// Sizes change now and then, so the reader also sees resized pictures.
		width := 16 + (value / 100) % 4 * 16
		back := VideoFrameSlot_backPicture(race.writer, width, 12)
		videoTestFill(back, u64(value))
		VideoFrameSlot_publish(race.writer)
	}
	sync.atomic_store(&race.finished, true)
}

// One writer thread publishes as fast as it can while the reader takes pictures: every
// picture the reader holds is whole (every byte the same frame) and versions never go back.
@(test)
testVideoFrameStoreWriterNeverTearsAReadersPicture :: proc(t: ^testing.T) {
	store: VideoFrameStore
	VideoFrameStore_init(&store)
	defer VideoFrameStore_destroy(&store)
	key := VideoStreamKey{serverID = 0, roomID = 1, userID = 2, kind = .Screen}
	race := VideoStoreRace {
		writer = VideoFrameStore_openWriter(&store, key),
		frames = 20000,
	}
	reader := VideoFrameStore_acquire(&store, key)
	writerThread := thread.create_and_start_with_data(&race, videoTestStoreWriter, context)
	lastVersion: u64
	lastFrame: u64
	reads := 0
	for {
		finished := sync.atomic_load(&race.finished)
		picture, version := VideoFrameSlot_latest(reader)
		if picture != nil {
			assert(version >= lastVersion, "expected versions never to go back")
			assert(picture.frameNumber >= lastFrame, "expected frames never to go back")
			expected := u8(picture.frameNumber)
			for byte in picture.buffer[:videoI420Size(picture.width, picture.height)] {
				assert(byte == expected, "expected a whole picture, not a torn one")
			}
			lastVersion = version
			lastFrame = picture.frameNumber
			reads += 1
		}
		if finished {
			break
		}
	}
	thread.join(writerThread)
	thread.destroy(writerThread)
	picture, version := VideoFrameSlot_latest(reader)
	assert(
		version == u64(race.frames) && picture.frameNumber == u64(race.frames),
		fmt.tprintf("expected the last frame at the end, got %d", picture.frameNumber),
	)
	assert(reads > 0, "expected the reader to read")
	VideoFrameSlot_release(reader)
	VideoFrameStore_closeWriter(race.writer)
	_ = t
}

// ── Codec through the engine ──────────────────────────────────────

@(private = "file")
VideoTestEncoded :: struct {
	frames:      [dynamic]VideoTestEncodedFrame,
	keyframeAt:  int,
}

@(private = "file")
VideoTestEncodedFrame :: struct {
	frameNumber: u32,
	flags:       vpx.FrameFlags,
	temporalID:  int,
	size:        int,
	width:       int,
	height:      int,
}

@(private = "file")
videoTestRecordEncoded :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	record := (^VideoTestEncoded)(userdata)
	append(
		&record.frames,
		VideoTestEncodedFrame {
			frameNumber = frame.frameNumber,
			flags = frame.flags,
			temporalID = frame.temporalID,
			size = len(frame.data),
			width = frame.width,
			height = frame.height,
		},
	)
}

@(private = "file")
VideoTestDecoded :: struct {
	numbers:     [dynamic]u32,
	unreadable:  int,
	lastWidth:   int,
	lastHeight:  int,
}

@(private = "file")
videoTestReadDecoded :: proc(userdata: rawptr, key: VideoStreamKey, picture: ^VideoPicture) {
	decoded := (^VideoTestDecoded)(userdata)
	number, ok := videoPatternReadPicture(picture)
	if ok {
		append(&decoded.numbers, number)
	} else {
		decoded.unreadable += 1
	}
	decoded.lastWidth = picture.width
	decoded.lastHeight = picture.height
}

// Opens a loopback on an unpaced pattern, decoding into the decoded record (no store).
@(private = "file")
videoTestOpenLoopback :: proc(
	loopback: ^VideoLoopback,
	encoded: ^VideoTestEncoded,
	decoded: ^VideoTestDecoded,
	width, height, kbps: int,
	kind := common.VideoStreamKind.Camera,
	threads := 2,
	temporalLayers := 0,
) -> bool {
	source, ok, errorText := videoOpenPatternSource(width, height, 30, false)
	if !ok {
		log.errorf("pattern source: %s", errorText)
		return false
	}
	config := VideoSenderConfig {
		kind              = kind,
		targetKbps        = kbps,
		threads           = threads,
		temporalLayers    = temporalLayers,
		onEncoded         = videoTestRecordEncoded,
		onEncodedUserdata = encoded,
	}
	key := VideoStreamKey{roomID = 1, userID = 1, kind = kind}
	if !VideoLoopback_open(loopback, config, source, nil, key) {
		log.errorf("loopback: %s", VideoSender_lastError(&loopback.sender))
		return false
	}
	loopback.decoder.onPicture = videoTestReadDecoded
	loopback.decoder.onPictureUserdata = decoded
	return true
}

// The encoder's layer of every frame is the one the receiver's tracker expects, for each layer
// count a stream may announce (#233).
@(test)
testVideoEncoderLayersMatchTheTracker :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	for layers in 1 ..= common.VIDEO_TEMPORAL_LAYERS_MAX {
		encoded: VideoTestEncoded
		decoded: VideoTestDecoded
		defer delete(encoded.frames)
		defer delete(decoded.numbers)
		loopback: VideoLoopback
		opened := videoTestOpenLoopback(
			&loopback,
			&encoded,
			&decoded,
			160,
			120,
			200,
			temporalLayers = layers,
		)
		assert(opened, "expected the loopback")
		defer VideoLoopback_close(&loopback)
		for _ in 0 ..< 12 {
			result := VideoLoopback_step(&loopback)
			assert(result == .Encoded, fmt.tprintf("expected a frame encoded, got %v", result))
		}
		assert(len(encoded.frames) == 12, "expected every frame encoded")
		for frame, index in encoded.frames {
			assert(
				frame.temporalID == videoTemporalLayer(i64(index), layers),
				fmt.tprintf("%d layers: frame %d is layer %d", layers, index, frame.temporalID),
			)
		}
	}
}

// The pattern goes through VP9 and back: every decoded picture carries its source's frame
// number, in order, and the temporal layers follow L1T3 (0, 2, 1, 2) with the sync and
// discardable flags of design 7.1.
@(test)
testVideoLoopbackRoundTripKeepsFrameNumbersAndL1T3 :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	encoded: VideoTestEncoded
	decoded: VideoTestDecoded
	defer delete(encoded.frames)
	defer delete(decoded.numbers)
	loopback: VideoLoopback
	assert(
		videoTestOpenLoopback(&loopback, &encoded, &decoded, 320, 240, 600),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	FRAMES :: 48
	for _ in 0 ..< FRAMES {
		result := VideoLoopback_step(&loopback)
		assert(result == .Encoded, fmt.tprintf("expected a frame encoded, got %v", result))
	}
	assert(len(encoded.frames) == FRAMES, "expected one encoded frame per captured frame")
	assert(loopback.decodeErrors == 0, "expected no decode errors")
	assert(
		decoded.unreadable == 0,
		fmt.tprintf("expected every picture readable, %d were not", decoded.unreadable),
	)
	assert(len(decoded.numbers) == FRAMES, "expected every frame decoded")
	for number, index in decoded.numbers {
		assert(number == u32(index), fmt.tprintf("expected frame %d, read %d", index, number))
	}
	pattern := [4]int{0, 2, 1, 2}
	for frame, index in encoded.frames {
		assert(frame.frameNumber == u32(index), "expected frame numbers from 0")
		if index == 0 {
			assert(.Keyframe in frame.flags, "expected the first frame to be a keyframe")
			assert(.LayerSync in frame.flags, "expected the keyframe to be a sync point")
			continue
		}
		assert(.Keyframe not_in frame.flags, fmt.tprintf("expected frame %d not a keyframe", index))
		assert(
			frame.temporalID == pattern[index % 4],
			fmt.tprintf(
				"expected layer %d at %d, got %d",
				pattern[index % 4],
				index,
				frame.temporalID,
			),
		)
		switch index % 4 {
		case 0:
			assert(frame.flags == {}, "expected a plain base frame")
		case 1:
			assert(frame.flags == {.LayerSync, .Discardable}, "expected TL2 sync, discardable")
		case 2:
			assert(frame.flags == {.LayerSync}, "expected TL1 sync")
		case 3:
			assert(frame.flags == {.Discardable}, "expected TL2 discardable")
		}
	}
	stats := VideoSender_stats(&loopback.sender)
	assert(stats.framesEncoded == FRAMES && stats.keyframes == 1, "expected one keyframe")
	assert(stats.width == 320 && stats.height == 240, "expected the source's size")
	assert(loopback.decoder.stats.framesDecoded == FRAMES, "expected the decoder's count")
}

// What a viewer on a lower layer gets (the relay drops the layers above it) still decodes:
// the base layer alone is every fourth frame, base and middle every second.
@(test)
testVideoLoopbackDecodesLowerTemporalLayersAlone :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	for maxLayer in 0 ..< 2 {
		encoded: VideoTestEncoded
		decoded: VideoTestDecoded
		loopback: VideoLoopback
		assert(
			videoTestOpenLoopback(&loopback, &encoded, &decoded, 256, 144, 400),
			"expected the loopback",
		)
		loopback.maxTemporalLayer = maxLayer
		for _ in 0 ..< 40 {
			_ = VideoLoopback_step(&loopback)
		}
		step := maxLayer == 0 ? 4 : 2
		assert(loopback.decodeErrors == 0, "expected the lower layers to decode alone")
		assert(
			len(decoded.numbers) == 40 / step,
			fmt.tprintf(
				"expected %d frames at layer %d, got %d",
				40 / step,
				maxLayer,
				len(decoded.numbers),
			),
		)
		for number, index in decoded.numbers {
			assert(
				number == u32(index * step),
				fmt.tprintf(
					"expected frame %d at layer %d, read %d",
					index * step,
					maxLayer,
					number,
				),
			)
		}
		VideoLoopback_close(&loopback)
		delete(encoded.frames)
		delete(decoded.numbers)
	}
}

// A keyframe request makes the next frame a keyframe and starts the layer period again.
@(test)
testVideoSenderForcedKeyframeRestartsTheLayerPeriod :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	encoded: VideoTestEncoded
	decoded: VideoTestDecoded
	defer delete(encoded.frames)
	defer delete(decoded.numbers)
	loopback: VideoLoopback
	assert(
		videoTestOpenLoopback(&loopback, &encoded, &decoded, 320, 180, 500),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	for _ in 0 ..< 10 {
		_ = VideoLoopback_step(&loopback)
	}
	VideoSender_requestKeyframe(&loopback.sender)
	for _ in 0 ..< 6 {
		_ = VideoLoopback_step(&loopback)
	}
	assert(len(encoded.frames) == 16, "expected 16 frames")
	keyframes := 0
	for frame in encoded.frames {
		if .Keyframe in frame.flags {
			keyframes += 1
		}
	}
	assert(keyframes == 2, fmt.tprintf("expected two keyframes, got %d", keyframes))
	assert(.Keyframe in encoded.frames[10].flags, "expected frame 10 to be the forced keyframe")
	assert(encoded.frames[11].temporalID == 2, "expected the period to start again after it")
	assert(encoded.frames[12].temporalID == 1, "expected TL1 two frames after the keyframe")
	assert(len(decoded.numbers) == 16 && decoded.numbers[15] == 15, "expected every frame decoded")
	assert(VideoSender_stats(&loopback.sender).keyframes == 2, "expected the keyframe count")
}

// A lower target bitrate, set while the sender runs, makes the frames smaller.
@(test)
testVideoSenderLiveBitrateChangeLowersOutput :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	encoded: VideoTestEncoded
	decoded: VideoTestDecoded
	defer delete(encoded.frames)
	defer delete(decoded.numbers)
	loopback: VideoLoopback
	assert(
		videoTestOpenLoopback(&loopback, &encoded, &decoded, 640, 360, 2500),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	average :: proc(frames: []VideoTestEncodedFrame) -> int {
		total := 0
		for frame in frames {
			total += frame.size
		}
		return total / len(frames)
	}
	for _ in 0 ..< 90 {
		_ = VideoLoopback_step(&loopback)
	}
	high := average(encoded.frames[60:90])
	VideoSender_setTargetKbps(&loopback.sender, 100)
	for _ in 0 ..< 120 {
		_ = VideoLoopback_step(&loopback)
	}
	low := average(encoded.frames[180:210])
	log.infof("video bitrate: %d bytes/frame at 2500 kbps, %d at 100 kbps", high, low)
	assert(low * 2 < high, fmt.tprintf("expected 100 kbps well below 2500: %d vs %d", low, high))
	assert(VideoSender_stats(&loopback.sender).targetKbps == 100, "expected the new target")
	assert(loopback.decodeErrors == 0, "expected no decode errors across the change")
	assert(len(decoded.numbers) == 210, "expected every frame still readable")
}

@(private = "file")
VIDEO_TEST_DELIVERY_TIME :: 60 * time.Millisecond

@(private = "file")
videoTestDeliverSlowly :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	_ = userdata
	_ = frame
	time.sleep(VIDEO_TEST_DELIVERY_TIME)
}

// The encode time is the encoder's: in a call onEncoded waits for the pacer inside the encode
// call, which is no work of the encoder (#236).
@(test)
testVideoSenderEncodeTimeLeavesTheDeliveryOut :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	source, ok, errorText := videoOpenPatternSource(160, 120, 30, false)
	assert(ok, fmt.tprintf("pattern source: %s", errorText))
	sender: VideoSender
	config := VideoSenderConfig {
		kind       = .Camera,
		targetKbps = 200,
		threads    = 1,
		onEncoded  = videoTestDeliverSlowly,
	}
	assert(VideoSender_open(&sender, config, source), "expected the sender to open")
	defer VideoSender_close(&sender)
	FRAMES :: 5
	started := time.tick_now()
	for _ in 0 ..< FRAMES {
		assert(VideoSender_step(&sender) == .Encoded, "expected a frame encoded")
	}
	elapsedUS := u64(time.duration_microseconds(time.tick_since(started)))
	deliveredUS := u64(time.duration_microseconds(FRAMES * VIDEO_TEST_DELIVERY_TIME))
	stats := VideoSender_stats(&sender)
	assert(stats.encodeTotalUS > 0 && stats.encodeMaxUS > 0, "expected the encodes counted")
	assert(
		stats.encodeTotalUS + deliveredUS <= elapsedUS,
		fmt.tprintf("%d us of %d us are counted as encoding", stats.encodeTotalUS, elapsedUS),
	)
}

@(private = "file")
videoTestKeepStamp :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	append((^[dynamic]u32)(userdata), frame.timestamp)
}

// A shared screen's time stamps count from the start of the video session, whenever the source
// started, as those of its sound do (#226). A camera's are the source's own.
@(test)
testVideoSenderCountsFromTheSessionsStart :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	AGO :: 5 * time.Second
	for originNS in ([2]i64{0, time.tick_now()._nsec - i64(AGO)}) {
		source, ok, errorText := videoOpenPatternSource(160, 120, 15, false)
		testing.expect(t, ok, errorText)
		stamps: [dynamic]u32
		defer delete(stamps)
		sender: VideoSender
		config := VideoSenderConfig {
			kind              = .Screen,
			targetKbps        = 200,
			threads           = 1,
			originNS          = originNS,
			onEncoded         = videoTestKeepStamp,
			onEncodedUserdata = &stamps,
		}
		testing.expect(t, VideoSender_open(&sender, config, source), "the sender did not open")
		for _ in 0 ..< 3 {
			testing.expect_value(t, VideoSender_step(&sender), VideoStepResult.Encoded)
		}
		VideoSender_close(&sender)
		testing.expect_value(t, len(stamps), 3)
		least, most: i64
		if originNS != 0 {
			least = videoTicksFromNS(i64(AGO))
			most = videoTicksFromNS(time.tick_now()._nsec - originNS)
		}
		first := i64(stamps[0])
		testing.expectf(t, first >= least && first <= most, "%d is no %d..%d", first, least, most)
		for stamp, index in stamps {
			later := i64(index) * common.VIDEO_TIMESTAMP_RATE / 15
			testing.expect_value(t, i64(stamp), first + later)
		}
	}
}

// A cap below the source size scales before encoding (keeping the aspect ratio), live too:
// the new size restarts the encoder with a keyframe.
@(test)
testVideoSenderScalesToTheCaps :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	encoded: VideoTestEncoded
	decoded: VideoTestDecoded
	defer delete(encoded.frames)
	defer delete(decoded.numbers)
	loopback: VideoLoopback
	assert(
		videoTestOpenLoopback(&loopback, &encoded, &decoded, 640, 360, 800),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	VideoSender_setLimits(&loopback.sender, 320, 320, 0)
	for _ in 0 ..< 5 {
		_ = VideoLoopback_step(&loopback)
	}
	assert(
		decoded.lastWidth == 320 && decoded.lastHeight == 180,
		fmt.tprintf("expected 320x180, got %dx%d", decoded.lastWidth, decoded.lastHeight),
	)
	VideoSender_setLimits(&loopback.sender, 0, 0, 0)
	for _ in 0 ..< 3 {
		_ = VideoLoopback_step(&loopback)
	}
	assert(decoded.lastWidth == 640 && decoded.lastHeight == 360, "expected the full size back")
	assert(.Keyframe in encoded.frames[5].flags, "expected a keyframe at the new size")
	assert(decoded.unreadable == 0 && len(decoded.numbers) == 8, "expected every frame readable")
	// A 15 fps cap on the 30 fps source keeps every other frame.
	VideoSender_setLimits(&loopback.sender, 0, 0, 15)
	limited := 0
	for _ in 0 ..< 10 {
		if VideoLoopback_step(&loopback) == .RateLimited {
			limited += 1
		}
	}
	assert(limited == 5, fmt.tprintf("expected 5 of 10 frames limited, got %d", limited))
}

// Paused, the sender captures but does not encode; the first frame after a pause is a
// keyframe.
@(test)
testVideoSenderPauseSkipsEncodingAndResumesWithAKeyframe :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	encoded: VideoTestEncoded
	decoded: VideoTestDecoded
	defer delete(encoded.frames)
	defer delete(decoded.numbers)
	loopback: VideoLoopback
	assert(
		videoTestOpenLoopback(&loopback, &encoded, &decoded, 160, 120, 200),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	for _ in 0 ..< 3 {
		_ = VideoLoopback_step(&loopback)
	}
	VideoSender_setPaused(&loopback.sender, true)
	for _ in 0 ..< 4 {
		assert(VideoLoopback_step(&loopback) == .Paused, "expected paused frames")
	}
	VideoSender_setPaused(&loopback.sender, false)
	assert(VideoLoopback_step(&loopback) == .Encoded, "expected encoding again")
	assert(len(encoded.frames) == 4, "expected nothing encoded while paused")
	assert(.Keyframe in encoded.frames[3].flags, "expected a keyframe after the pause")
	assert(decoded.numbers[3] == 7, "expected the source to have kept counting")
	assert(VideoSender_stats(&loopback.sender).framesPaused == 4, "expected the paused count")
}

// The threads: a paced pattern runs through capture, mailbox, encode and decode into the frame
// store, which wakes its reader; the self view lands under its own key.
@(test)
testVideoLoopbackThreadsPublishIntoTheFrameStore :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	store: VideoFrameStore
	VideoFrameStore_init(&store)
	defer VideoFrameStore_destroy(&store)
	wake: VideoTestWake
	VideoFrameStore_setWake(&store, videoTestCountWake, &wake)
	source, ok, errorText := videoOpenPatternSource(320, 240, 60, true)
	assert(ok, fmt.tprintf("expected a paced pattern, got %q", errorText))
	remote := VideoStreamKey{serverID = 0, roomID = 5, userID = 9, kind = .Camera}
	selfView := VideoStreamKey{serverID = 0, roomID = 5, userID = 1, kind = .Camera}
	config := VideoSenderConfig {
		kind         = .Camera,
		targetKbps   = 500,
		previewStore = &store,
		previewKey   = selfView,
	}
	loopback: VideoLoopback
	assert(VideoLoopback_open(&loopback, config, source, &store, remote), "expected the loopback")
	defer VideoLoopback_close(&loopback)
	assert(VideoLoopback_start(&loopback), "expected the threads")
	reader := VideoFrameStore_acquire(&store, remote)
	assert(reader != nil, "expected the decoded stream in the store")
	defer VideoFrameSlot_release(reader)
	deadline := time.tick_now()
	lastNumber: u32
	lastVersion: u64
	seen := 0
	for time.tick_since(deadline) < 3 * time.Second && seen < 10 {
		// The self view's publishes wake the store too, so a wake may bring nothing new here.
		if !VideoFrameStore_takeWake(&store) {
			time.sleep(5 * time.Millisecond)
			continue
		}
		picture, version := VideoFrameSlot_latest(reader)
		if picture == nil || version == lastVersion {
			continue
		}
		lastVersion = version
		number, read := videoPatternReadPicture(picture)
		assert(read, "expected a readable decoded picture")
		assert(seen == 0 || number > lastNumber, "expected frame numbers to increase")
		lastNumber = number
		seen += 1
	}
	VideoLoopback_stop(&loopback)
	assert(seen >= 10, fmt.tprintf("expected 10 pictures within 3 s, saw %d", seen))
	assert(sync.atomic_load(&wake.count) >= 1, "expected the store to wake its reader")
	preview := VideoFrameStore_acquire(&store, selfView)
	assert(preview != nil, "expected the self view in the store")
	picture, _ := VideoFrameSlot_latest(preview)
	assert(picture != nil && picture.width == 320, "expected a self view picture")
	VideoFrameSlot_release(preview)
	stats := VideoSender_stats(&loopback.sender)
	assert(stats.framesEncoded >= 10 && stats.encodeErrors == 0, "expected frames encoded")
}

// A decode stage refuses a stream above its size limit before libvpx reads it: nothing reaches
// the frame store, the outcome is TooLarge (not an error that would ask for a keyframe), and a
// stream within the limit decodes in the same stage afterwards.
@(test)
testVideoDecoderStageKeepsOversizePicturesOutOfTheStore :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	store: VideoFrameStore
	VideoFrameStore_init(&store)
	defer VideoFrameStore_destroy(&store)
	source, ok, errorText := videoOpenPatternSource(640, 480, 30, false)
	assert(ok, fmt.tprintf("expected a pattern, got %q", errorText))
	key := VideoStreamKey{serverID = 0, roomID = 3, userID = 4, kind = .Screen}
	loopback: VideoLoopback
	config := VideoSenderConfig {
		kind       = .Screen,
		targetKbps = 800,
	}
	assert(VideoLoopback_open(&loopback, config, source, nil, key), "expected the loopback")
	defer VideoLoopback_close(&loopback)
	// The loopback's decoder again, with a limit below the stream and the store as its output.
	VideoDecoderStage_close(&loopback.decoder)
	assert(
		VideoDecoderStage_open(&loopback.decoder, key, &store, maxWidth = 320, maxHeight = 240),
		"expected a limited decoder stage",
	)
	reader := VideoFrameStore_acquire(&store, key)
	assert(reader != nil, "expected the stream's slot")
	defer VideoFrameSlot_release(reader)
	FRAMES :: 4
	for _ in 0 ..< FRAMES {
		result := VideoLoopback_step(&loopback)
		assert(result == .Encoded, fmt.tprintf("expected a frame encoded, got %v", result))
		assert(
			loopback.lastOutcome == .TooLarge,
			fmt.tprintf("expected 640x480 refused at 320x240, got %v", loopback.lastOutcome),
		)
	}
	stats := loopback.decoder.stats
	assert(
		stats.tooLarge == FRAMES && stats.framesDecoded == 0 && stats.errors == 0,
		fmt.tprintf("expected %d refusals and nothing decoded, got %v", FRAMES, stats),
	)
	picture, version := VideoFrameSlot_latest(reader)
	assert(picture == nil && version == 0, "expected nothing published to the store")
	assert(
		len(VideoDecoderStage_lastError(&loopback.decoder)) > 0,
		"expected the refusal's reason",
	)

	// Within the limit the same stage decodes and publishes (the next frame is a keyframe).
	VideoSender_setLimits(&loopback.sender, 320, 240, 0)
	VideoSender_requestKeyframe(&loopback.sender)
	for _ in 0 ..< FRAMES {
		_ = VideoLoopback_step(&loopback)
	}
	assert(
		loopback.lastOutcome == .Picture,
		fmt.tprintf("expected 320x240 to decode, got %v", loopback.lastOutcome),
	)
	picture, version = VideoFrameSlot_latest(reader)
	assert(
		picture != nil && version > 0 && picture.width == 320 && picture.height == 240,
		"expected a 320x240 picture in the store",
	)
}

// ── Conversion ────────────────────────────────────────────────────

// Each source format converts to the BT.601 limited-range value of a known colour, at the
// same size and scaled to half (box filter), with padded strides.
@(test)
testVideoConvertEachFormatToI420 :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	WIDTH :: 64
	HEIGHT :: 32
	STRIDE :: WIDTH * 4 + 16
	// Pure red: Y 82, U 90, V 240 (BT.601 limited, libyuv's rounding within 2).
	packed := make([]u8, STRIDE * HEIGHT)
	defer delete(packed)
	scratch := make([]u8, vpx.convertScratchSize(WIDTH, HEIGHT))
	defer delete(scratch)
	destination: VideoPicture
	defer VideoPicture_destroy(&destination)
	check :: proc(picture: ^VideoPicture, y, u, v: int, what: string) {
		near :: proc(value: u8, expected: int) -> bool {
			return abs(int(value) - expected) <= 3
		}
		centreY := picture.planes[0][(picture.height / 2) * picture.strides[0] + picture.width / 2]
		centreU := picture.planes[1][(picture.height / 4) * picture.strides[1] + picture.width / 4]
		centreV := picture.planes[2][(picture.height / 4) * picture.strides[2] + picture.width / 4]
		assert(
			near(centreY, y) && near(centreU, u) && near(centreV, v),
			fmt.tprintf(
				"%s: expected YUV %d %d %d, got %d %d %d",
				what,
				y,
				u,
				v,
				centreY,
				centreU,
				centreV,
			),
		)
	}
	formats := [?]vpx.PixelFormat{.BGRA, .BGRX, .RGBA, .RGBX}
	for format in formats {
		for row in 0 ..< HEIGHT {
			for column in 0 ..< WIDTH {
				pixel := packed[row * STRIDE + column * 4:]
				switch format {
				case .BGRA, .BGRX:
					pixel[0], pixel[1], pixel[2], pixel[3] = 0, 0, 255, 255
				case .RGBA, .RGBX:
					pixel[0], pixel[1], pixel[2], pixel[3] = 255, 0, 0, 255
				case .I420, .NV12, .YUY2:
				}
			}
		}
		source := vpx.SourceImage {
			format  = format,
			width   = WIDTH,
			height  = HEIGHT,
			planes  = {raw_data(packed), nil, nil},
			strides = {STRIDE, 0, 0},
		}
		for scale in 1 ..= 2 {
			assert(VideoPicture_resize(&destination, WIDTH / scale, HEIGHT / scale), "picture")
			ok := vpx.convertToI420(source, VideoPicture_buffer(&destination), scratch)
			assert(ok, fmt.tprintf("expected %v to convert at 1/%d", format, scale))
			check(&destination, 82, 90, 240, fmt.tprintf("%v at 1/%d", format, scale))
		}
	}
	// YUY2 (Y0 U Y1 V) and NV12 (Y, then interleaved UV) of Y 100, U 60, V 200.
	for row in 0 ..< HEIGHT {
		for pair in 0 ..< WIDTH / 2 {
			pixel := packed[row * STRIDE + pair * 4:]
			pixel[0], pixel[1], pixel[2], pixel[3] = 100, 60, 100, 200
		}
	}
	yuy2 := vpx.SourceImage {
		format  = .YUY2,
		width   = WIDTH,
		height  = HEIGHT,
		planes  = {raw_data(packed), nil, nil},
		strides = {STRIDE, 0, 0},
	}
	nv12 := make([]u8, WIDTH * HEIGHT + WIDTH * HEIGHT / 2)
	defer delete(nv12)
	for index in 0 ..< WIDTH * HEIGHT {
		nv12[index] = 100
	}
	for index := WIDTH * HEIGHT; index < len(nv12); index += 2 {
		nv12[index], nv12[index + 1] = 60, 200
	}
	nv12Source := vpx.SourceImage {
		format  = .NV12,
		width   = WIDTH,
		height  = HEIGHT,
		planes  = {raw_data(nv12), raw_data(nv12[WIDTH * HEIGHT:]), nil},
		strides = {WIDTH, WIDTH, 0},
	}
	i420 := make([]u8, videoI420Size(WIDTH, HEIGHT))
	defer delete(i420)
	for index in 0 ..< len(i420) {
		i420[index] = index < WIDTH * HEIGHT ? 100 : (index < WIDTH * HEIGHT * 5 / 4 ? 60 : 200)
	}
	i420Source := vpx.SourceImage {
		format  = .I420,
		width   = WIDTH,
		height  = HEIGHT,
		planes  = {
			raw_data(i420),
			raw_data(i420[WIDTH * HEIGHT:]),
			raw_data(i420[WIDTH * HEIGHT * 5 / 4:]),
		},
		strides = {WIDTH, WIDTH / 2, WIDTH / 2},
	}
	for source in ([?]vpx.SourceImage{yuy2, nv12Source, i420Source}) {
		for scale in 1 ..= 2 {
			assert(VideoPicture_resize(&destination, WIDTH / scale, HEIGHT / scale), "picture")
			// I420 scales without scratch.
			sourceScratch := source.format == .I420 ? nil : scratch
			ok := vpx.convertToI420(source, VideoPicture_buffer(&destination), sourceScratch)
			assert(ok, fmt.tprintf("expected %v to convert at 1/%d", source.format, scale))
			check(&destination, 100, 60, 200, fmt.tprintf("%v at 1/%d", source.format, scale))
		}
	}
	// Refusals: no scratch for a scaled packed source, a short stride.
	assert(VideoPicture_resize(&destination, WIDTH / 2, HEIGHT / 2), "picture")
	assert(
		!vpx.convertToI420(yuy2, VideoPicture_buffer(&destination), nil),
		"expected a scaled conversion without scratch to be refused",
	)
	short := yuy2
	short.strides[0] = WIDTH
	assert(
		!vpx.convertToI420(short, VideoPicture_buffer(&destination), scratch),
		"expected a stride shorter than a row to be refused",
	)
}

// The pattern survives scaling: a 1280x720 frame boxed down to 320x180 reads the same number.
@(test)
testVideoPatternSurvivesScaling :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	large: VideoPicture
	small: VideoPicture
	defer VideoPicture_destroy(&large)
	defer VideoPicture_destroy(&small)
	assert(VideoPicture_resize(&large, 1280, 720), "picture")
	assert(VideoPicture_resize(&small, 320, 180), "picture")
	videoPatternDraw(&large, 987654)
	image := VideoPicture_image(&large)
	source := vpx.SourceImage {
		format  = .I420,
		width   = image.width,
		height  = image.height,
		planes  = image.planes,
		strides = image.strides,
	}
	assert(vpx.convertToI420(source, VideoPicture_buffer(&small), nil), "expected the scale")
	number, ok := videoPatternReadPicture(&small)
	assert(ok && number == 987654, fmt.tprintf("expected 987654 back, got %d", number))
}

// ── Timing ──────────────────────────────────────────────────────

// A source with camera-like detail for the timing test, through the source interface: the
// pattern with a moving gradient and per-frame grain below its number grid.
@(private = "file")
VideoTestDetailSource :: struct {
	pattern: VideoSource,
	picture: VideoPicture,
}

@(private = "file")
videoTestDetailNextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoTestDetailSource)(data)
	result := VideoSource_nextFrame(&state.pattern, frame, timeoutMS)
	if result != .Frame {
		return result
	}
	picture := &state.picture
	_ = VideoPicture_resize(picture, frame.width, frame.height)
	size := videoI420Size(frame.width, frame.height)
	copy(picture.buffer[:size], frame.planes[0][:size])
	seed := u32(frame.index) * 2654435761
	for y in frame.height / 2 ..< frame.height {
		row := picture.planes[0][y * picture.strides[0]:]
		for x in 0 ..< frame.width {
			seed = seed * 1664525 + 1013904223
			gradient := (x + 2 * y + int(frame.index) * 6) % 160
			row[x] = u8(48 + gradient + int(seed >> 27))
		}
	}
	frame.planes = {
		raw_data(picture.planes[0]),
		raw_data(picture.planes[1]),
		raw_data(picture.planes[2]),
	}
	return .Frame
}

@(private = "file")
videoTestDetailClose :: proc(data: rawptr) {
	state := (^VideoTestDetailSource)(data)
	VideoSource_close(&state.pattern)
	VideoPicture_destroy(&state.picture)
	free(state)
}

// Encode and decode time per frame at 1280x720 (camera, 1500 kbps) and 1920x1080 (screen,
// 3000 kbps), the design's default caps, for the plain pattern and for the detailed source,
// logged for the PR and the manual test notes; no limit is asserted, since machines differ.
@(test)
testVideoReportEncodeAndDecodeTimes :: proc(t: ^testing.T) {
	if !videoTestRequireLibrary(t) {
		return
	}
	Case :: struct {
		width, height, kbps: int,
		kind:                common.VideoStreamKind,
		detail:              bool,
	}
	cases := [?]Case {
		{1280, 720, 1500, .Camera, false},
		{1280, 720, 1500, .Camera, true},
		{1920, 1080, 3000, .Screen, false},
		{1920, 1080, 3000, .Screen, true},
	}
	FRAMES :: 60
	for testCase in cases {
		pattern, ok, errorText := videoOpenPatternSource(testCase.width, testCase.height, 30, false)
		assert(ok, fmt.tprintf("expected a pattern source, got %q", errorText))
		source := pattern
		if testCase.detail {
			state := new(VideoTestDetailSource)
			state.pattern = pattern
			source = {
				data      = state,
				nextFrame = videoTestDetailNextFrame,
				close     = videoTestDetailClose,
				width     = pattern.width,
				height    = pattern.height,
				fps       = pattern.fps,
			}
		}
		encoded: VideoTestEncoded
		decoded: VideoTestDecoded
		config := VideoSenderConfig {
			kind              = testCase.kind,
			targetKbps        = testCase.kbps,
			onEncoded         = videoTestRecordEncoded,
			onEncodedUserdata = &encoded,
		}
		loopback: VideoLoopback
		key := VideoStreamKey{roomID = 1, userID = 1, kind = testCase.kind}
		assert(VideoLoopback_open(&loopback, config, source, nil, key), "expected the loopback")
		loopback.decoder.onPicture = videoTestReadDecoded
		loopback.decoder.onPictureUserdata = &decoded
		for _ in 0 ..< FRAMES {
			_ = VideoLoopback_step(&loopback)
		}
		stats := VideoSender_stats(&loopback.sender)
		decoder := loopback.decoder.stats
		bytes := 0
		for frame in encoded.frames {
			bytes += frame.size
		}
		log.infof(
			"video timing %dx%d %v %s at %d kbps: encode %.2f ms/frame (max %.2f), " +
			"decode %.2f ms/frame (max %.2f), convert %.2f ms/frame, %d bytes/frame, " +
			"keyframe %d bytes",
			testCase.width,
			testCase.height,
			testCase.kind,
			testCase.detail ? "detailed" : "pattern",
			testCase.kbps,
			f64(stats.encodeTotalUS) / FRAMES / 1000,
			f64(stats.encodeMaxUS) / 1000,
			f64(decoder.decodeTotalUS) / FRAMES / 1000,
			f64(decoder.decodeMaxUS) / 1000,
			f64(stats.convertTotalUS) / FRAMES / 1000,
			bytes / FRAMES,
			encoded.frames[0].size,
		)
		assert(len(decoded.numbers) == FRAMES, "expected every frame decoded and readable")
		VideoLoopback_close(&loopback)
		delete(encoded.frames)
		delete(decoded.numbers)
	}
}
