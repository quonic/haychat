package common

import "core:encoding/cbor"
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
		with(valid, kind = VideoStreamKind(3)),
		with(valid, codec = .Opus),
		with(valid, kind = .Screen, codec = .Opus),
		with(valid, kind = .ScreenSound),
		with(valid, kind = .ScreenSound, codec = .Opus),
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

// The sound of a shared screen (#226): no size, no frame rate, one layer, Opus.
@(test)
testVideoSoundStartPayloadShape :: proc(t: ^testing.T) {
	_ = t
	valid := ClientVideoStartPayload {
		roomId         = 3,
		kind           = .ScreenSound,
		codec          = .Opus,
		temporalLayers = 1,
	}
	assert(videoStartPayloadIsValid(valid), "expected the sound start valid")
	for index in 0 ..< 7 {
		invalid := valid
		switch index {
		case 0:
			invalid.roomId = 0
		case 1:
			invalid.codec = .VP9
		case 2:
			invalid.width = 1
		case 3:
			invalid.height = 1
		case 4:
			invalid.fps = 1
		case 5:
			invalid.temporalLayers = 0
		case 6:
			invalid.temporalLayers = 2
		}
		assert(!videoStartPayloadIsValid(invalid), fmt.tprintf("expected %v refused", invalid))
	}
	for quality in VideoQuality {
		assert(
			videoQualityIsValidFor(.ScreenSound, quality) == (quality == .Off || quality == .Full),
			fmt.tprintf("expected sound at Off and Full only, got %v wrong", quality),
		)
		assert(
			videoQualityIsValidFor(.Camera, quality) && videoQualityIsValidFor(.Screen, quality),
			fmt.tprintf("expected pictures at %v", quality),
		)
	}
	assert(!videoQualityIsValidFor(.Screen, VideoQuality(4)), "expected an unknown one refused")
	assert(
		!videoQualityIsValidFor(VideoStreamKind(3), .Full),
		"expected an unknown kind refused",
	)
	assert(VIDEO_SOUND_HEADERS_KBPS == 27, "expected 67 bytes, 50 times a second")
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

// What each kind's helpers answer. Every number differs, so a kind that took another's shows.
@(test)
testVideoKindHelpers :: proc(t: ^testing.T) {
	_ = t
	settings := VIDEO_SETTINGS_DEFAULT
	settings.camera = {maxKbps = 1001, maxWidth = 1002, maxHeight = 1003, maxFps = 11}
	settings.screen = {maxKbps = 2001, maxWidth = 2002, maxHeight = 2003, maxFps = 21}
	settings.screenSoundMaxKbps = 201
	assert(videoSettingsLimitsFor(settings, .Camera) == settings.camera, "the camera's limits")
	assert(videoSettingsLimitsFor(settings, .Screen) == settings.screen, "the screen's limits")
	sound := videoSettingsLimitsFor(settings, .ScreenSound)
	assert(sound == {maxKbps = 201}, fmt.tprintf("expected a bitrate only, got %v", sound))

	for on in ([2]bool{false, true}) {
		settings.cameraEnabled, settings.screenEnabled = on, !on
		settings.screenSoundEnabled = on
		assert(videoSettingsKindEnabled(settings, .Camera) == on, "the camera's switch")
		assert(videoSettingsKindEnabled(settings, .Screen) == !on, "the screen's switch")
		assert(videoSettingsKindEnabled(settings, .ScreenSound) == on, "the sound's switch")
	}

	assert(videoStreamKindPermission(.Camera) == .ShareCamera, "the camera's permission")
	assert(videoStreamKindPermission(.Screen) == .ShareScreen, "the screen's permission")
	assert(videoStreamKindPermission(.ScreenSound) == .ShareScreen, "the sound's permission")

	assert(videoKindMinKbps(.Camera, settings.camera) == VIDEO_CAMERA_MIN_KBPS, "its floor")
	assert(videoKindMinKbps(.Screen, settings.screen) == VIDEO_SCREEN_MIN_KBPS, "its floor")
	assert(videoKindMinKbps(.ScreenSound, sound) == 201, "expected sound never scaled down")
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

// Protocol 37 (#237): the load survives CBOR, and only a consistent one is valid.
@(test)
testVideoLoadRoundTripAndValidation :: proc(t: ^testing.T) {
	_ = t
	load := VideoLoad {
		rooms         = 2,
		cameraStreams = 3,
		screenStreams = 1,
		pausedStreams = 1,
		viewers       = 7,
		maxTotalKbps  = 5000,
		demandKbps    = 9000,
		allocatedKbps = 5000,
		scaledStreams = 3,
		floorStreams  = 1,
		measuredKbps  = 4870,
	}
	assert(videoLoadIsValid(load), "expected a consistent load to be valid")
	encoded, err := cbor.marshal(ServerAdminVideoLoadPayload{load = load})
	assert(err == nil, "expected ServerAdminVideoLoad to encode")
	defer delete(encoded)
	decoded: ServerAdminVideoLoadPayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerAdminVideoLoad to decode")
	assert(decoded.load == load, "expected the load back")
	request, requestErr := cbor.marshal(ClientAdminVideoLoadPayload{})
	assert(requestErr == nil, "expected ClientAdminVideoLoad to encode")
	defer delete(request)
	empty: ClientAdminVideoLoadPayload
	assert(cbor.unmarshal(request, &empty) == nil, "expected ClientAdminVideoLoad to decode")
	assert(videoLoadIsValid({}), "expected an idle server's load to be valid")

	invalid := [?]VideoLoad {
		{cameraStreams = -1},
		{measuredKbps = -1},
		{rooms = 1},
		{cameraStreams = 1, pausedStreams = 2},
		{cameraStreams = 2, pausedStreams = 1, scaledStreams = 2},
		{cameraStreams = 1, scaledStreams = 1, floorStreams = 2},
		{cameraStreams = 1, demandKbps = 100, allocatedKbps = 200},
	}
	for candidate, index in invalid {
		assert(
			!videoLoadIsValid(candidate),
			fmt.tprintf("expected invalid load %d to be refused: %v", index, candidate),
		)
	}
}

// Protocol 44 (#232, #223): the drops and the report's fragment counts survive CBOR, and only
// drops a server would send are valid.
@(test)
testVideoDropsAndReportRoundTrip :: proc(t: ^testing.T) {
	_ = t
	payload := ServerVideoDropsPayload {
		roomId          = 3,
		kind            = .Screen,
		streamSessionId = {0 = 7, 15 = 9},
	}
	append(&payload.streamDrops, VideoDropCount{.StreamRateLimited, 12})
	append(&payload.sessionDrops, VideoDropCount{.RateLimited, 300}, VideoDropCount{.BadTag, 1})
	defer ServerVideoDropsPayload_deinit(&payload)
	assert(videoDropsPayloadIsValid(payload), "expected the drops to be valid")
	encoded, err := cbor.marshal(payload)
	assert(err == nil, "expected ServerVideoDrops to encode")
	defer delete(encoded)
	decoded: ServerVideoDropsPayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerVideoDrops to decode")
	defer ServerVideoDropsPayload_deinit(&decoded)
	assert(
		decoded.roomId == 3 &&
		decoded.kind == .Screen &&
		decoded.streamSessionId == payload.streamSessionId &&
		len(decoded.streamDrops) == 1 &&
		decoded.streamDrops[0] == payload.streamDrops[0] &&
		len(decoded.sessionDrops) == 2 &&
		decoded.sessionDrops[1] == payload.sessionDrops[1],
		fmt.tprintf("expected the drops back, got %v", decoded),
	)

	invalid := decoded
	invalid.roomId = 0
	assert(!videoDropsPayloadIsValid(invalid), "expected drops without a room refused")
	invalid = decoded
	invalid.kind = VideoStreamKind(4)
	assert(!videoDropsPayloadIsValid(invalid), "expected drops of an unknown kind refused")
	for bad in ([?]VideoDropCount {
			{.RateLimited, 0},
			{.RateLimited, -1},
			{VideoDropReason(len(VideoDropReason)), 1},
			{.BadTag, 5}, // listed twice
		}) {
		decoded.sessionDrops[0] = bad
		assert(!videoDropsPayloadIsValid(decoded), fmt.tprintf("expected %v refused", bad))
	}

	report := ClientVideoReceiverReportPayload {
		roomId = 3,
	}
	entry := VideoReceiverReportEntry {
		userId            = 4,
		kind              = .Camera,
		framesComplete    = 29,
		framesLost        = 1,
		bytes             = 180_000,
		intervalMs        = 1000,
		fragmentsReceived = 160,
		fragmentsLost     = 9,
	}
	append(&report.entries, entry)
	defer ClientVideoReceiverReportPayload_deinit(&report)
	encodedReport, reportErr := cbor.marshal(report)
	assert(reportErr == nil, "expected the report to encode")
	defer delete(encodedReport)
	decodedReport: ClientVideoReceiverReportPayload
	assert(cbor.unmarshal(encodedReport, &decodedReport) == nil, "expected it to decode")
	defer ClientVideoReceiverReportPayload_deinit(&decodedReport)
	assert(
		len(decodedReport.entries) == 1 && decodedReport.entries[0] == entry,
		"expected the report's entry back",
	)
}
