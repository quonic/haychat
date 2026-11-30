package common

import "core:fmt"
import "core:testing"

// The server's limits on video control payloads (video_protocol.odin, V-B).

@(test)
testVideoStartPayloadShape :: proc(t: ^testing.T) {
	_ = t
	valid := ClientVideoStartPayload {
		roomId         = 3,
		kind           = .Screen,
		codec          = .VP9,
		width          = 1920,
		height         = 1080,
		fps            = 30,
		temporalLayers = 3,
	}
	assert(videoStartPayloadIsValid(valid), "expected a 1080p30 L1T3 screen start valid")
	edges := valid
	edges.width = VIDEO_START_DIMENSION_MAX
	edges.height = 1
	edges.fps = VIDEO_START_FPS_MAX
	edges.temporalLayers = 1
	assert(videoStartPayloadIsValid(edges), "expected the bounds themselves valid")

	with :: proc(
		base: ClientVideoStartPayload,
		roomId := 3,
		kind := VideoStreamKind.Camera,
		codec := VideoCodec.VP9,
		width := 640,
		height := 360,
		fps := 30,
		temporalLayers := 1,
	) -> ClientVideoStartPayload {
		payload := base
		payload.roomId = roomId
		payload.kind = kind
		payload.codec = codec
		payload.width = width
		payload.height = height
		payload.fps = fps
		payload.temporalLayers = temporalLayers
		return payload
	}
	assert(videoStartPayloadIsValid(with(valid)), "expected the helper's defaults valid")
	invalid := [?]ClientVideoStartPayload {
		with(valid, roomId = 0),
		with(valid, kind = VideoStreamKind(2)),
		with(valid, codec = VideoCodec(0)),
		with(valid, width = 0),
		with(valid, height = VIDEO_START_DIMENSION_MAX + 1),
		with(valid, fps = 0),
		with(valid, fps = VIDEO_START_FPS_MAX + 1),
		with(valid, temporalLayers = 0),
		with(valid, temporalLayers = VIDEO_TEMPORAL_LAYERS_MAX + 1),
	}
	for payload in invalid {
		assert(!videoStartPayloadIsValid(payload), fmt.tprintf("expected %v invalid", payload))
	}
}

@(test)
testVideoClampSizeKeepsTheAspectRatio :: proc(t: ^testing.T) {
	_ = t
	Case :: struct {
		width, height, maxWidth, maxHeight, wantWidth, wantHeight: int,
	}
	cases := [?]Case {
		{1280, 720, 1280, 720, 1280, 720}, // fits: unchanged
		{641, 361, 1280, 720, 641, 361}, // fits, odd: unchanged
		{3840, 2160, 1280, 720, 1280, 720},
		{1920, 1200, 1280, 720, 1152, 720}, // 16:10 into 16:9: the height binds
		{2560, 1080, 1920, 1080, 1920, 810}, // ultrawide: the width binds
		{1001, 1001, 160, 120, 120, 120}, // rounded down to even sides
		{8192, 3, 160, 120, 160, 2}, // never below 2
	}
	for c in cases {
		width, height := videoClampSize(c.width, c.height, c.maxWidth, c.maxHeight)
		assert(
			width == c.wantWidth && height == c.wantHeight,
			fmt.tprintf(
				"expected %v to clamp to %dx%d, got %dx%d",
				c,
				c.wantWidth,
				c.wantHeight,
				width,
				height,
			),
		)
	}
}

@(test)
testVideoKindFloorsAndQualities :: proc(t: ^testing.T) {
	_ = t
	settings := VIDEO_SETTINGS_DEFAULT
	assert(
		videoKindMinKbps(.Camera, settings.camera) == VIDEO_CAMERA_MIN_KBPS &&
		videoKindMinKbps(.Screen, settings.screen) == VIDEO_SCREEN_MIN_KBPS,
		"expected the design's floors",
	)
	low := VideoKindLimits{maxKbps = 100, maxWidth = 640, maxHeight = 360, maxFps = 15}
	assert(videoKindMinKbps(.Screen, low) == 100, "expected a floor never above the cap")
	assert(
		!videoQualityForwards(.Off) &&
		!videoQualityForwards(.Paused) &&
		videoQualityForwards(.Low) &&
		videoQualityForwards(.Full) &&
		videoQualityIsKnown(.Full) &&
		!videoQualityIsKnown(VideoQuality(4)),
		"expected Low and Full to forward and only the four qualities known",
	)
}
