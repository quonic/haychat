#+build linux
package client

// How large real keyframes are (#284, docs/video-manual-test.md): with HAYCHAT_VIDEO_KEYFRAMES=1
// each source is encoded for VIDEO_KEYFRAME_SECONDS at the bitrates an admin may allow, with a
// keyframe asked for every 1.5 s as viewers that lost frames do, and the test logs the
// keyframes' sizes against the target's average frame and the most the relay's cache needs for
// them (server/video_relay_cache.odin). It skips without the variable, so CI never runs it.
//
// The target's average frame is the target divided by the frame rate, whatever the encoder really
// used. A frame over common.VIDEO_FRAME_MAX_BYTES is never sent, so the cache needs nothing for it.

import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"
import "../common"
import "vpx"

VIDEO_KEYFRAMES_ENV :: "HAYCHAT_VIDEO_KEYFRAMES"
@(private = "file")
VIDEO_KEYFRAME_SECONDS :: 6
// How long the relay keeps fragments (VIDEO_RELAY_CACHE_MAX_AGE_NANOS).
@(private = "file")
VIDEO_KEYFRAME_RELAY_MS :: 300

@(private = "file")
VideoKeyframeFrame :: struct {
	bytes:    int,
	keyframe: bool,
}

@(private = "file")
videoKeyframeRecord :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	frames := (^[dynamic]VideoKeyframeFrame)(userdata)
	append(frames, VideoKeyframeFrame{len(frame.data), .Keyframe in frame.flags})
}

// The most bytes of relayed fragments (their headers included) that are at most
// VIDEO_KEYFRAME_RELAY_MS old at once, with nothing from before the newest keyframe.
@(private = "file")
videoKeyframeCacheNeed :: proc(frames: []VideoKeyframeFrame, fps: int) -> (most: int) {
	kept := VIDEO_KEYFRAME_RELAY_MS * fps / 1000 + 1
	for _, end in frames {
		need := 0
		for index := end; index >= 0 && index > end - kept; index -= 1 {
			frame := frames[index]
			if frame.bytes > common.VIDEO_FRAME_MAX_BYTES {
				continue
			}
			fragments := (frame.bytes + common.VIDEO_FRAGMENT_PAYLOAD_MAX - 1) /
				common.VIDEO_FRAGMENT_PAYLOAD_MAX
			need += frame.bytes + fragments * common.SERVER_VIDEO_FRAGMENT_HEADER_SIZE
			if frame.keyframe {
				break
			}
		}
		most = max(most, need)
	}
	return most
}

@(test)
testVideoKeyframeSizes :: proc(t: ^testing.T) {
	if os.get_env(VIDEO_KEYFRAMES_ENV, context.temp_allocator) != "1" {
		return
	}
	if !vpx.load() {
		testing.fail_now(t, fmt.tprintf("this needs the video library: %s", vpx.loadError()))
	}
	Case :: struct {
		size: string,
		kbps: int,
	}
	cases := []Case {
		{"1280x720@30", 3000},
		{"1920x1080@30", 3000},
		{"1920x1080@30", 8000},
		{"2560x1440@30", 8000},
		{"2560x1440@30", 20000},
		{"2560x1440@60", 20000},
		{"3840x2160@30", 20000},
		{"3840x2160@30", 50000},
		{"3840x2160@60", 50000},
	}
	for kind in common.VideoStreamKind {
		kindName := "screen" if kind == .Screen else "camera"
		for testCase in cases {
			spec, _ := videoParseSourceSpec(
				fmt.tprintf("synthetic:%s:%s", kindName, testCase.size),
			)
			source, _, _ := videoOpenSource(spec, false)
			frames: [dynamic]VideoKeyframeFrame
			defer delete(frames)
			sender: VideoSender
			config := VideoSenderConfig {
				kind              = kind,
				targetKbps        = testCase.kbps,
				onEncoded         = videoKeyframeRecord,
				onEncodedUserdata = &frames,
			}
			assert(VideoSender_open(&sender, config, source), "expected the sender to open")
			for index in 0 ..< VIDEO_KEYFRAME_SECONDS * spec.fps {
				if index % (spec.fps * 3 / 2) == 0 {
					VideoSender_requestKeyframe(&sender)
				}
				_ = VideoSender_step(&sender)
			}
			VideoSender_close(&sender)

			averageFrame := f64(testCase.kbps) * 1000 / 8 / f64(spec.fps)
			bytes, largest, laterSum, laterCount, largestOther, tooLarge: int
			for frame, index in frames {
				bytes += frame.bytes
				tooLarge += int(frame.bytes > common.VIDEO_FRAME_MAX_BYTES)
				if frame.keyframe {
					largest = max(largest, frame.bytes)
					if index > 0 {
						laterSum += frame.bytes
						laterCount += 1
					}
				} else {
					largestOther = max(largestOther, frame.bytes)
				}
			}
			log.infof(
				"| %s %s | %d | %.0f | %.0f | %.0f | %.0f | %.1f | %d | %.1f | %.0f | %d |",
				kindName,
				testCase.size,
				testCase.kbps / 1000,
				8 * f64(bytes) / VIDEO_KEYFRAME_SECONDS / 1000,
				f64(frames[0].bytes) / 1000,
				f64(laterSum) / f64(max(laterCount, 1)) / 1000,
				f64(largest) / 1000,
				f64(largest) / averageFrame,
				(largest + common.VIDEO_FRAGMENT_PAYLOAD_MAX - 1) /
				common.VIDEO_FRAGMENT_PAYLOAD_MAX,
				f64(largestOther) / averageFrame,
				f64(videoKeyframeCacheNeed(frames[:], spec.fps)) / 1024,
				tooLarge,
			)
		}
	}
}
