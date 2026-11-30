package client

import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"
import "../common"
import "vpx"

// The synthetic sources (#212) and the latency histogram of synthetic sinks.

@(private = "file")
videoSyntheticTestRequireLibrary :: proc(t: ^testing.T) -> bool {
	if vpx.load() {
		return true
	}
	if os.get_env(VIDEO_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("the video codec is required: %s", vpx.loadError()))
	}
	log.warnf("skipping: %s", vpx.loadError())
	return false
}

// A frame's luma as the encoder will see it: YUY2's Y bytes, or BGRx through BT.601 limited
// range as libyuv converts it.
@(private = "file")
videoSyntheticTestLuma :: proc(frame: ^VideoSourceFrame) -> []u8 {
	luma := make([]u8, frame.width * frame.height, context.temp_allocator)
	for y in 0 ..< frame.height {
		row := frame.planes[0][y * frame.strides[0]:]
		for x in 0 ..< frame.width {
			value: int
			if frame.format == .YUY2 {
				value = int(row[2 * x])
			} else {
				b, g, r := int(row[4 * x]), int(row[4 * x + 1]), int(row[4 * x + 2])
				value = (66 * r + 129 * g + 25 * b + 128) / 256 + 16
			}
			luma[y * frame.width + x] = u8(value)
		}
	}
	return luma
}

@(test)
testVideoSyntheticParsesSpecs :: proc(t: ^testing.T) {
	spec, ok := videoParseSourceSpec("synthetic:camera")
	assert(ok, "expected synthetic:camera to parse")
	assert(
		spec.kind == .SyntheticCamera &&
		spec.width == 1280 &&
		spec.height == 720 &&
		spec.fps == 30,
		fmt.tprintf("expected 1280x720@30 by default, got %v", spec),
	)
	spec, ok = videoParseSourceSpec("synthetic:screen")
	assert(
		ok && spec.kind == .SyntheticScreen && spec.width == 1920 && spec.height == 1080,
		fmt.tprintf("expected 1920x1080 for a synthetic screen, got %v", spec),
	)
	spec, ok = videoParseSourceSpec("synthetic:screen:1920x1080@15")
	assert(ok && spec.fps == 15, fmt.tprintf("expected 15 fps, got %v", spec))
	spec, ok = videoParseSourceSpec("synthetic:camera:640x360")
	assert(
		ok && spec.width == 640 && spec.height == 360 && spec.fps == 30,
		fmt.tprintf("expected 640x360@30, got %v", spec),
	)
	for bad in ([]string {
			"synthetic",
			"synthetic:",
			"synthetic:window",
			"synthetic:camera:",
			"synthetic:camera:641x360",
			"synthetic:camera:200x120",
			"synthetic:screen:1920x1080@0",
		}) {
		_, badOK := videoParseSourceSpec(bad)
		assert(!badOK, fmt.tprintf("expected %q refused", bad))
	}
}

// Both sources write the frame index and a capture time near now into their marks, deliver
// their real sources' formats, and change from frame to frame the way their content should.
@(test)
testVideoSyntheticSourcesCarryIndexAndCaptureTime :: proc(t: ^testing.T) {
	Case :: struct {
		spec:   string,
		format: vpx.PixelFormat,
	}
	cases := []Case{{"synthetic:camera:640x360", .YUY2}, {"synthetic:screen:960x540@8", .BGRX}}
	for testCase in cases {
		spec, specOK := videoParseSourceSpec(testCase.spec)
		assert(specOK, "expected the spec")
		source, ok, errorText := videoOpenSource(spec, false)
		assert(ok, fmt.tprintf("expected %s to open, got %q", testCase.spec, errorText))
		defer VideoSource_close(&source)
		previous: []u8
		for index in 0 ..< 6 {
			frame: VideoSourceFrame
			before := videoSyntheticClockUS()
			assert(VideoSource_nextFrame(&source, &frame, 100) == .Frame, "expected a frame")
			after := videoSyntheticClockUS()
			assert(frame.format == testCase.format, fmt.tprintf("expected %v", testCase.format))
			assert(frame.width == spec.width && frame.height == spec.height, "expected its size")
			assert(frame.index == u64(index), "expected the index to count from 0")
			luma := videoSyntheticTestLuma(&frame)
			number, captureUS, readOK := videoSyntheticReadMarks(
				raw_data(luma),
				frame.width,
				frame.width,
				frame.height,
			)
			assert(readOK, fmt.tprintf("expected %s's marks at %d", testCase.spec, index))
			assert(number == u32(index), fmt.tprintf("expected index %d, read %d", index, number))
			assert(
				captureUS - before <= after - before,
				fmt.tprintf("expected a capture time in %d..%d, got %d", before, after, captureUS),
			)
			if previous != nil && testCase.format == .YUY2 {
				// Grain and the moving person change most of a camera picture.
				changed := 0
				for value, at in luma {
					if value != previous[at] {
						changed += 1
					}
				}
				assert(
					changed > len(luma) / 2,
					fmt.tprintf("expected most of the camera picture to change, %d did", changed),
				)
			}
			previous = luma
		}
	}
}

// The screen's terminal scrolls on the clock: at 8 fps a line every second frame, and the
// rest of the desktop stays as it was.
@(test)
testVideoSyntheticScreenScrollsItsTerminal :: proc(t: ^testing.T) {
	spec, _ := videoParseSourceSpec("synthetic:screen:960x540@8")
	source, ok, _ := videoOpenSource(spec, false)
	assert(ok, "expected the screen source")
	defer VideoSource_close(&source)
	frames: [3][]u8
	for &copied in frames {
		frame: VideoSourceFrame
		assert(VideoSource_nextFrame(&source, &frame, 100) == .Frame, "expected a frame")
		copied = make([]u8, frame.strides[0] * frame.height, context.temp_allocator)
		copy(copied, frame.planes[0][:len(copied)])
	}
	stride := spec.width * 4
	// The terminal is the top right; the marks are the top left and change every frame.
	terminalRows := [2]int{spec.height * 20 / 100, spec.height * 55 / 100}
	columns := [2]int{spec.width * 62 / 100, spec.width * 96 / 100}
	assert(
		videoSyntheticTestDiffers(frames[1], frames[2], stride, terminalRows, columns),
		"expected the terminal to scroll by the third frame",
	)
	documentRows := [2]int{spec.height * 65 / 100, spec.height * 88 / 100}
	assert(
		!videoSyntheticTestDiffers(frames[0], frames[2], stride, documentRows, columns),
		"expected the document window unchanged",
	)
}

@(private = "file")
videoSyntheticTestDiffers :: proc(a, b: []u8, stride: int, rows, columns: [2]int) -> bool {
	for y in rows[0] ..< rows[1] {
		for x in 4 * columns[0] ..< 4 * columns[1] {
			if a[y * stride + x] != b[y * stride + x] {
				return true
			}
		}
	}
	return false
}

// Through VP9 at the sizes and rates the measurements use, the marks survive: every decoded
// picture reads back with its index.
@(test)
testVideoSyntheticMarksSurviveVP9 :: proc(t: ^testing.T) {
	if !videoSyntheticTestRequireLibrary(t) {
		return
	}
	Case :: struct {
		spec: string,
		kind: common.VideoStreamKind,
		kbps: int,
	}
	cases := []Case {
		{"synthetic:camera:1280x720@30", .Camera, 1500},
		{"synthetic:screen:1920x1080@15", .Screen, 3000},
	}
	FRAMES :: 24
	for testCase in cases {
		spec, _ := videoParseSourceSpec(testCase.spec)
		source, ok, errorText := videoOpenSource(spec, false)
		assert(ok, fmt.tprintf("expected %s, got %q", testCase.spec, errorText))
		read: VideoSyntheticTestRead
		loopback: VideoLoopback
		key := VideoStreamKey{roomID = 1, userID = 1, kind = testCase.kind}
		config := VideoSenderConfig{kind = testCase.kind, targetKbps = testCase.kbps}
		assert(VideoLoopback_open(&loopback, config, source, nil, key), "expected the loopback")
		loopback.decoder.onPicture = videoSyntheticTestReadPicture
		loopback.decoder.onPictureUserdata = &read
		for _ in 0 ..< FRAMES {
			_ = VideoLoopback_step(&loopback)
		}
		stats := VideoSender_stats(&loopback.sender)
		log.infof(
			"%s at %d kbps: encode %.2f ms/frame, convert %.2f ms/frame, %d bytes encoded",
			testCase.spec,
			testCase.kbps,
			f64(stats.encodeTotalUS) / FRAMES / 1000,
			f64(stats.convertTotalUS) / FRAMES / 1000,
			stats.bytesEncoded,
		)
		VideoLoopback_close(&loopback)
		assert(
			read.unreadable == 0,
			fmt.tprintf("expected every picture readable, %d were not", read.unreadable),
		)
		assert(
			read.count == FRAMES,
			fmt.tprintf("expected %d pictures, read %d", FRAMES, read.count),
		)
		assert(read.outOfOrder == 0, "expected the indexes in order")
	}
}

@(private = "file")
VideoSyntheticTestRead :: struct {
	count:      int,
	unreadable: int,
	outOfOrder: int,
	last:       i64,
}

@(private = "file")
videoSyntheticTestReadPicture :: proc(
	userdata: rawptr,
	key: VideoStreamKey,
	picture: ^VideoPicture,
) {
	read := (^VideoSyntheticTestRead)(userdata)
	index, _, ok := videoSyntheticReadPicture(picture)
	if !ok {
		read.unreadable += 1
		return
	}
	if read.count > 0 && i64(index) != read.last + 1 {
		read.outOfOrder += 1
	}
	read.last = i64(index)
	read.count += 1
}

@(test)
testVideoLatencyHistogramPercentiles :: proc(t: ^testing.T) {
	histogram: VideoLatencyHistogram
	assert(videoLatencyPercentileUS(&histogram, 0.5) == 0, "expected 0 without samples")
	// 1..100 ms, one sample each.
	for ms in 1 ..= 100 {
		VideoLatencyHistogram_add(&histogram, u32(ms * 1000 - 100))
	}
	p50 := videoLatencyPercentileUS(&histogram, 0.5)
	p95 := videoLatencyPercentileUS(&histogram, 0.95)
	assert(p50 == 50_000, fmt.tprintf("expected p50 50 ms (bucket edge), got %d us", p50))
	assert(p95 == 95_000, fmt.tprintf("expected p95 95 ms, got %d us", p95))
	assert(histogram.maxUS == 99_900, fmt.tprintf("expected max 99.9 ms, got %d", histogram.maxUS))
	assert(
		videoLatencyPercentileUS(&histogram, 1) == 99_900,
		"expected p100 to be the largest sample, not its bucket's edge",
	)
	// Beyond the last bucket: counted there, the maximum kept exactly.
	VideoLatencyHistogram_add(&histogram, 5_000_000)
	assert(histogram.buckets[VIDEO_LATENCY_BUCKETS - 1] == 1, "expected the overflow bucket")
	assert(histogram.maxUS == 5_000_000, "expected the maximum")
	assert(histogram.count == 101, "expected 101 samples")
}
