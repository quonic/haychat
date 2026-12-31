#+build linux
package client

// The encoder settings sweep behind the defaults (#212, docs/video-manual-test.md): with
// HAYCHAT_VIDEO_SWEEP=1, each synthetic source is encoded at each cpu-used from 5 to 9 at its
// kind's default bitrate, and the test logs the encoder's CPU time per frame (the process's,
// less what the source costs on its own), the bitrate it reached, the keyframe's size and the
// decoded pictures' luma PSNR against the source (the marks' rows left out).
// testVideoSweepThreads (#236) encodes at the source's rate, as in a call, with 1, 2 and 4
// encoder threads. Both skip without the variable, so CI never runs them.

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../common"
import "vpx"

VIDEO_SWEEP_ENV :: "HAYCHAT_VIDEO_SWEEP"
@(private = "file")
VIDEO_SWEEP_SECONDS :: 6

@(private = "file")
videoSweepCPUSeconds :: proc() -> f64 {
	usage: posix.rusage
	posix.getrusage(.SELF, &usage)
	user := f64(usage.ru_utime.tv_sec) + f64(usage.ru_utime.tv_usec) / 1e6
	system := f64(usage.ru_stime.tv_sec) + f64(usage.ru_stime.tv_usec) / 1e6
	return user + system
}

// A frame's luma as libyuv converts it (YUY2's Y bytes; BGRx through BT.601 limited range).
@(private = "file")
videoSweepLuma :: proc(frame: ^VideoSourceFrame, luma: []u8) {
	for y in 0 ..< frame.height {
		row := frame.planes[0][y * frame.strides[0]:]
		out := luma[y * frame.width:]
		for x in 0 ..< frame.width {
			if frame.format == .YUY2 {
				out[x] = row[2 * x]
			} else {
				b, g, r := int(row[4 * x]), int(row[4 * x + 1]), int(row[4 * x + 2])
				out[x] = u8((66 * r + 129 * g + 25 * b + 128) / 256 + 16)
			}
		}
	}
}

@(private = "file")
VideoSweepEncoded :: struct {
	frames:   [dynamic][]u8,
	bytes:    int,
	keyframe: int,
}

@(private = "file")
videoSweepRecord :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	encoded := (^VideoSweepEncoded)(userdata)
	copied := make([]u8, len(frame.data))
	copy(copied, frame.data)
	append(&encoded.frames, copied)
	encoded.bytes += len(frame.data)
	if .Keyframe in frame.flags && encoded.keyframe == 0 {
		encoded.keyframe = len(frame.data)
	}
}

// The decoded pictures against the source: the reference source steps to each picture's index.
@(private = "file")
VideoSweepCompare :: struct {
	reference:  VideoSource,
	luma:       []u8,
	skipRows:   int,
	squared:    f64,
	samples:    int,
	pictures:   int,
	unreadable: int,
}

@(private = "file")
videoSweepComparePicture :: proc(userdata: rawptr, key: VideoStreamKey, picture: ^VideoPicture) {
	compare := (^VideoSweepCompare)(userdata)
	index, _, ok := videoSyntheticReadPicture(picture)
	if !ok {
		compare.unreadable += 1
		return
	}
	frame: VideoSourceFrame
	for {
		if VideoSource_nextFrame(&compare.reference, &frame, 0) != .Frame {
			return
		}
		if frame.index >= u64(index) {
			break
		}
	}
	videoSweepLuma(&frame, compare.luma)
	for y in compare.skipRows ..< picture.height {
		decoded := picture.planes[0][y * picture.strides[0]:]
		source := compare.luma[y * picture.width:]
		for x in 0 ..< picture.width {
			difference := f64(int(decoded[x]) - int(source[x]))
			compare.squared += difference * difference
		}
		compare.samples += picture.width
	}
	compare.pictures += 1
}

@(test)
testVideoSweepCpuUsed :: proc(t: ^testing.T) {
	if os.get_env(VIDEO_SWEEP_ENV, context.temp_allocator) != "1" {
		return
	}
	if !vpx.load() {
		testing.fail_now(t, fmt.tprintf("the sweep needs the video library: %s", vpx.loadError()))
	}
	Case :: struct {
		spec: string,
		kind: common.VideoStreamKind,
		kbps: int,
	}
	cases := []Case {
		{"synthetic:camera:1280x720@30", .Camera, 1500},
		{"synthetic:camera:1280x720@30", .Camera, 750},
		{"synthetic:screen:1920x1080@15", .Screen, 3000},
		{"synthetic:screen:1920x1080@30", .Screen, 3000},
	}
	for testCase in cases {
		spec, _ := videoParseSourceSpec(testCase.spec)
		frames := VIDEO_SWEEP_SECONDS * spec.fps
		// What the source costs on its own, to take out of the encoder's figure.
		source, _, _ := videoOpenSource(spec, false)
		started := videoSweepCPUSeconds()
		frame: VideoSourceFrame
		for _ in 0 ..< frames {
			_ = VideoSource_nextFrame(&source, &frame, 0)
		}
		sourceCPU := videoSweepCPUSeconds() - started
		VideoSource_close(&source)
		for cpuUsed in 5 ..= 9 {
			encoded: VideoSweepEncoded
			sender: VideoSender
			source, _, _ = videoOpenSource(spec, false)
			config := VideoSenderConfig {
				kind              = testCase.kind,
				targetKbps        = testCase.kbps,
				cpuUsed           = cpuUsed,
				onEncoded         = videoSweepRecord,
				onEncodedUserdata = &encoded,
			}
			assert(VideoSender_open(&sender, config, source), "expected the sender to open")
			started = videoSweepCPUSeconds()
			for _ in 0 ..< frames {
				_ = VideoSender_step(&sender)
			}
			encodeCPU := videoSweepCPUSeconds() - started - sourceCPU
			stats := VideoSender_stats(&sender)
			VideoSender_close(&sender)

			compare := VideoSweepCompare {
				luma = make([]u8, spec.width * spec.height),
			}
			_, blockHeight, _ := videoSyntheticMarkGeometry(spec.width, spec.height)
			compare.skipRows = VIDEO_PATTERN_ROWS * blockHeight
			compare.reference, _, _ = videoOpenSource(spec, false)
			stage: VideoDecoderStage
			key := VideoStreamKey{roomID = 1, userID = 1, kind = testCase.kind}
			assert(VideoDecoderStage_open(&stage, key, nil), "expected the decoder")
			stage.onPicture = videoSweepComparePicture
			stage.onPictureUserdata = &compare
			for data, number in encoded.frames {
				_ = VideoDecoderStage_decode(&stage, data, u64(number), 0)
			}
			VideoDecoderStage_close(&stage)
			VideoSource_close(&compare.reference)
			psnr := 0.0
			if compare.samples > 0 && compare.squared > 0 {
				psnr = 10 * math.log10(255 * 255 / (compare.squared / f64(compare.samples)))
			}
			log.infof(
				"sweep %s at %d kbps, cpu-used %d: encoder CPU %.2f ms/frame (wall %.2f), " +
				"%d of %d frames encoded, %.0f kbps, keyframe %d bytes, luma PSNR %.2f dB " +
				"(%d pictures, %d unreadable)",
				testCase.spec,
				testCase.kbps,
				cpuUsed,
				1000 * encodeCPU / f64(frames),
				f64(stats.encodeTotalUS) / f64(max(stats.framesEncoded, 1)) / 1000,
				stats.framesEncoded,
				frames,
				8 * f64(encoded.bytes) / f64(VIDEO_SWEEP_SECONDS) / 1000,
				encoded.keyframe,
				psnr,
				compare.pictures,
				compare.unreadable,
			)
			for data in encoded.frames {
				delete(data)
			}
			delete(encoded.frames)
			delete(compare.luma)
		}
	}
}

VIDEO_SWEEP_THREADS_SECONDS :: 4

// The machine's CPU time that was not idle, in seconds over all CPUs (/proc/stat counts in
// hundredths), to see what else ran during a measurement.
@(private = "file")
videoSweepMachineBusySeconds :: proc() -> f64 {
	data, err := os.read_entire_file("/proc/stat", context.temp_allocator)
	if err != nil {
		return 0
	}
	line, _, _ := strings.partition(string(data), "\n")
	busy := 0
	for field, index in strings.fields(line, context.temp_allocator) {
		// cpu user nice system idle iowait irq softirq steal; guest time is in user already.
		if index >= 1 && index <= 8 && index != 4 && index != 5 {
			value, _ := strconv.parse_int(field, 10)
			busy += value
		}
	}
	return f64(busy) / 100
}

// Steps through frames at the source's rate, sleeping in between, as the capture thread does.
@(private = "file")
videoSweepWaitForFrame :: proc(started: time.Tick, index, fps: int) {
	due := time.Duration(index) * time.Second / time.Duration(fps)
	if wait := due - time.tick_since(started); wait > 0 {
		time.sleep(wait)
	}
}

// The encode call's wall-clock time without what the sender does with the frame, and the CPU time
// per frame, at the source's rate. Nothing else may be running: "others" is the CPU time of the
// rest of the machine during the run, in percent of one core.
@(test)
testVideoSweepThreads :: proc(t: ^testing.T) {
	if os.get_env(VIDEO_SWEEP_ENV, context.temp_allocator) != "1" {
		return
	}
	if !vpx.load() {
		testing.fail_now(t, fmt.tprintf("the sweep needs the video library: %s", vpx.loadError()))
	}
	Case :: struct {
		spec: string,
		kind: common.VideoStreamKind,
		kbps: int,
	}
	cases := []Case {
		{"synthetic:camera:640x360@30", .Camera, 500},
		{"synthetic:camera:1280x720@30", .Camera, 1500},
		{"synthetic:camera:1920x1080@30", .Camera, 3000},
		{"synthetic:screen:640x360@15", .Screen, 800},
		{"synthetic:screen:1280x720@15", .Screen, 1500},
		{"synthetic:screen:1920x1080@15", .Screen, 3000},
	}
	for testCase in cases {
		spec, _ := videoParseSourceSpec(testCase.spec)
		frames := VIDEO_SWEEP_THREADS_SECONDS * spec.fps
		source, _, _ := videoOpenSource(spec, false)
		cpu := videoSweepCPUSeconds()
		frame: VideoSourceFrame
		started := time.tick_now()
		for index in 0 ..< frames / 2 {
			videoSweepWaitForFrame(started, index, spec.fps)
			_ = VideoSource_nextFrame(&source, &frame, 0)
		}
		sourceCPU := (videoSweepCPUSeconds() - cpu) / f64(frames / 2)
		VideoSource_close(&source)
		for threads in ([?]int{1, 2, 4}) {
			encoded: VideoSweepEncoded
			sender: VideoSender
			source, _, _ = videoOpenSource(spec, false)
			config := VideoSenderConfig {
				kind              = testCase.kind,
				targetKbps        = testCase.kbps,
				threads           = threads,
				onEncoded         = videoSweepRecord,
				onEncodedUserdata = &encoded,
			}
			assert(VideoSender_open(&sender, config, source), "expected the sender to open")
			walls := make([dynamic]f64, context.temp_allocator)
			first := 0.0
			before: u64
			machine := videoSweepMachineBusySeconds()
			cpu = videoSweepCPUSeconds()
			started = time.tick_now()
			for index in 0 ..< frames {
				videoSweepWaitForFrame(started, index, spec.fps)
				_ = VideoSender_step(&sender)
				total := VideoSender_stats(&sender).encodeTotalUS
				if index == 0 {
					first = f64(total) / 1000
				} else {
					append(&walls, f64(total - before) / 1000)
				}
				before = total
			}
			elapsed := time.duration_seconds(time.tick_since(started))
			used := videoSweepCPUSeconds() - cpu
			others := videoSweepMachineBusySeconds() - machine - used
			VideoSender_close(&sender)
			slice.sort(walls[:])
			log.infof(
				"threads %s %d: wall p50 %.2f p95 %.2f max %.2f ms, first frame %.2f ms, " +
				"CPU %.2f ms/frame, %.0f kbps, others %.0f %%",
				testCase.spec,
				threads,
				walls[len(walls) / 2],
				walls[len(walls) * 95 / 100],
				walls[len(walls) - 1],
				first,
				1000 * (used / f64(frames) - sourceCPU),
				8 * f64(encoded.bytes) / f64(VIDEO_SWEEP_THREADS_SECONDS) / 1000,
				100 * others / elapsed,
			)
			for data in encoded.frames {
				delete(data)
			}
			delete(encoded.frames)
		}
	}
}
