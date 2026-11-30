#+build linux
package client

// The encoder settings sweep behind the defaults (#212, docs/video-manual-test.md): with
// HAYCHAT_VIDEO_SWEEP=1, each synthetic source is encoded at each cpu-used from 5 to 9 at its
// kind's default bitrate, and the test logs the encoder's CPU time per frame (the process's,
// less what the source costs on its own), the bitrate it reached, the keyframe's size and the
// decoded pictures' luma PSNR against the source (the marks' rows left out). It skips without
// the variable, so CI never runs it.

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:sys/posix"
import "core:testing"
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
