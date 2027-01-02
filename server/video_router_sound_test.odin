package server

import "../common"
import "core:fmt"
import "core:testing"
import "core:time"

// The sound of a shared screen in the router (protocol 61, #226,
// docs/plan/2027-01-02-shared-sound.md 3). The harness is video_router_test.odin's.

@(private = "file")
soundTestClients :: proc() -> [3]RouterVoiceTestClient {
	return {{peerID = 1, userID = 11}, {peerID = 2, userID = 12}, {peerID = 3, userID = 13}}
}

@(private = "file")
soundTestStreams :: proc(h: ^RouterTestHarness) -> string {
	text := ""
	room, ok := h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM]
	if !ok {
		return text
	}
	for stream in room.streams {
		text = fmt.tprintf("%s%d:%v ", text, stream.senderUserID, stream.kind)
	}
	return text
}

// Starts sound for client and returns why it was refused, "" when it runs.
@(private = "file")
soundTestStart :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	client: ^RouterVoiceTestClient,
	kind: common.VideoStreamKind = .ScreenSound,
) -> string {
	videoRouterTestStart(h, client, kind)
	drain := videoRouterTestDrain(h, clients)
	defer VideoRouterTestDrain_deinit(&drain)
	return videoRouterTestRejection(drain, client.peerID)
}

@(private = "file")
soundTestSubscribe :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	quality: common.VideoQuality,
	userID := 11,
	kind: common.VideoStreamKind = .ScreenSound,
) {
	videoRouterTestSend(
		h,
		client,
		.ClientVideoSubscribe,
		common.ClientVideoSubscribePayload {
			roomId = VIDEO_ROUTER_TEST_ROOM,
			userId = userID,
			kind = kind,
			quality = quality,
		},
	)
}

// Sound passes a screen's checks, needs the sender's own screen, and has a switch of its own.
@(test)
testVideoSoundStartNeedsItsScreen :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	a, b := &clients[0], &clients[1]

	testing.expect_value(t, soundTestStart(&h, clients[:], a), VIDEO_REJECT_NO_SCREEN)
	// Neither a camera of one's own nor somebody else's screen is enough.
	videoRouterTestStartOK(&h, clients[:], a, .Camera)
	videoRouterTestStartOK(&h, clients[:], b, .Screen)
	testing.expect_value(t, soundTestStart(&h, clients[:], a), VIDEO_REJECT_NO_SCREEN)
	videoRouterTestStartOK(&h, clients[:], a, .Screen)
	h.state.video.settings.screenSoundEnabled = false
	testing.expect_value(t, soundTestStart(&h, clients[:], a), VIDEO_REJECT_SOUND_OFF)
	h.state.video.settings.screenSoundEnabled = true
	participant := &(&h.state.voiceRooms[VIDEO_ROUTER_TEST_ROOM]).participants[0]
	participant.permissions -= {.ShareScreen}
	testing.expect_value(t, soundTestStart(&h, clients[:], a), VIDEO_REJECT_NO_SCREEN_PERMISSION)
	participant.permissions += {.ShareScreen}
	testing.expect_value(t, soundTestStreams(&h), "11:Camera 12:Screen 11:Screen ")
	videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
	testing.expect_value(t, soundTestStreams(&h), "11:Camera 12:Screen 11:Screen 11:ScreenSound ")
	// Sound of 1280 x 720 or as VP9 is refused, as a picture with Opus is.
	session, _ := common.generateVideoStreamSessionID()
	good := common.ClientVideoStartPayload {
		roomId          = VIDEO_ROUTER_TEST_ROOM,
		kind            = .ScreenSound,
		streamSessionId = session,
		codec           = .Opus,
		temporalLayers  = 1,
	}
	bad := [?]common.ClientVideoStartPayload{good, good, good}
	bad[0].codec = .VP9
	bad[1].width, bad[1].height, bad[1].fps = 1280, 720, 30
	bad[2].kind = .Screen
	for payload in bad {
		videoRouterTestSend(&h, a, .ClientVideoStart, payload)
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		testing.expect_value(t, videoRouterTestRejection(drain, 1), VIDEO_REJECT_INVALID)
	}
}

// Sound comes on top of the stream limits, and takes no place from a picture (S13).
@(test)
testVideoSoundIsOutsideTheStreamLimits :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	a, b := &clients[0], &clients[1]
	limits := [?]^int {
		&h.state.video.settings.maxStreamsPerRoom,
		&h.state.video.settings.maxStreamsPerServer,
	}
	reasons := [?]string{VIDEO_REJECT_ROOM_FULL, VIDEO_REJECT_SERVER_FULL}
	videoRouterTestStartOK(&h, clients[:], a, .Screen)
	for limit, index in limits {
		before := limit^
		limit^ = 1
		// The room is full, and the sound still starts.
		videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
		testing.expect_value(t, soundTestStart(&h, clients[:], b, .Camera), reasons[index])
		// One more picture fits although two streams run.
		limit^ = 2
		videoRouterTestStartOK(&h, clients[:], b, .Camera)
		videoRouterTestSend(
			&h,
			b,
			.ClientVideoStop,
			common.ClientVideoStopPayload{roomId = VIDEO_ROUTER_TEST_ROOM, kind = .Camera},
		)
		videoRouterTestDiscard(&h, clients[:])
		limit^ = before
	}
}

// Whatever ends the screen ends its sound, for the same reason, and the sender hears of both. The
// sound alone ends by its stop and by its switch.
@(test)
testVideoSoundEndsWithItsScreen :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	a, b := &clients[0], &clients[1]
	// B's streams are around A's in the list, and stay.
	videoRouterTestStartOK(&h, clients[:], b, .Camera)
	both :: proc(h: ^RouterTestHarness, clients: []RouterVoiceTestClient) {
		videoRouterTestStartOK(h, clients, &clients[0], .Screen)
		videoRouterTestStartOK(h, clients, &clients[0], .Camera)
		videoRouterTestStartOK(h, clients, &clients[0], .ScreenSound)
	}
	both(&h, clients[:])
	// The kinds that ServerVideoStreamEnded told A, in order, all for reason.
	expect :: proc(
		t: ^testing.T,
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		reason: string,
		kinds: string,
		left: string,
		loc := #caller_location,
	) {
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		told := ""
		for entry in drain.packets {
			if entry.packet.messageType != .ServerVideoStreamEnded {
				continue
			}
			testing.expect_value(t, entry.peerID, 1, loc)
			one := VideoRouterTestDrain{}
			defer delete(one.packets)
			append(&one.packets, entry)
			ended: common.ServerVideoStreamEndedPayload
			assert(videoRouterTestDecode(one, 1, .ServerVideoStreamEnded, &ended), "decode")
			defer common.ServerVideoStreamEndedPayload_deinit(&ended)
			testing.expect_value(t, ended.reason, reason, loc)
			told = fmt.tprintf("%s%v ", told, ended.kind)
		}
		testing.expect_value(t, told, kinds, loc)
		testing.expect_value(t, soundTestStreams(h), left, loc)
	}
	stop :: proc(
		h: ^RouterTestHarness,
		client: ^RouterVoiceTestClient,
		kind: common.VideoStreamKind,
	) {
		videoRouterTestSend(
			h,
			client,
			.ClientVideoStop,
			common.ClientVideoStopPayload{roomId = VIDEO_ROUTER_TEST_ROOM, kind = kind},
		)
	}
	// Stops that A asked for: the sound's leaves the screen, the screen's takes the sound along.
	stop(&h, a, .ScreenSound)
	expect(t, &h, clients[:], "", "", "12:Camera 11:Screen 11:Camera ")
	videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
	stop(&h, a, .Camera)
	expect(t, &h, clients[:], "", "", "12:Camera 11:Screen 11:ScreenSound ")
	stop(&h, a, .Screen)
	expect(t, &h, clients[:], "", "", "12:Camera ")

	// Its switch ends the sound alone, the screen's both.
	both(&h, clients[:])
	settings := h.state.video.settings
	settings.screenSoundEnabled = false
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	expect(
		t,
		&h,
		clients[:],
		VIDEO_REJECT_SOUND_OFF,
		"ScreenSound ",
		"12:Camera 11:Screen 11:Camera ",
	)
	settings.screenSoundEnabled = true
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
	settings.screenEnabled = false
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	expect(
		t,
		&h,
		clients[:],
		VIDEO_REJECT_SCREEN_OFF,
		"ScreenSound Screen ",
		"12:Camera 11:Camera ",
	)
	settings.screenEnabled = true
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	videoRouterTestDiscard(&h, clients[:])

	// The permission.
	both(&h, clients[:])
	summaries := [?]common.RoomSummary {
		{
			id = VIDEO_ROUTER_TEST_ROOM,
			myPermissions = common.ROOM_PERMISSIONS_DEFAULT - {.ShareScreen},
		},
	}
	MainRouterState_voiceUpdateSpeakPermissions(&h.pm, &h.state, 11, summaries[:])
	expect(
		t,
		&h,
		clients[:],
		VIDEO_ENDED_NO_SCREEN_PERMISSION,
		"ScreenSound Screen ",
		"12:Camera 11:Camera ",
	)
	summaries[0].myPermissions = common.ROOM_PERMISSIONS_DEFAULT
	MainRouterState_voiceUpdateSpeakPermissions(&h.pm, &h.state, 11, summaries[:])
	videoRouterTestDiscard(&h, clients[:])

	// Leaving the room's voice ends all three.
	both(&h, clients[:])
	routerVoiceTestLeave(&h, a)
	drain := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&drain)
	testing.expect_value(t, videoRouterTestCount(drain, 1, .ServerVideoStreamEnded), 3)
	testing.expect_value(t, soundTestStreams(&h), "12:Camera ")
}

// A new screen start replaces the old screen and with it the old sound, which starts again after.
@(test)
testVideoSoundEndsWhenItsScreenIsReplaced :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	a := &clients[0]
	videoRouterTestStartOK(&h, clients[:], a, .Screen)
	videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
	videoRouterTestStartOK(&h, clients[:], a, .Screen)
	testing.expect_value(t, soundTestStreams(&h), "11:Screen ")
	videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
	// A new sound replaces only the old one.
	videoRouterTestStartOK(&h, clients[:], a, .ScreenSound)
	testing.expect_value(t, soundTestStreams(&h), "11:Screen 11:ScreenSound ")
}

// Nobody gets sound without asking, also not who joins later. Who asks gets it, at Full only, and
// nobody asks the sender for a keyframe.
@(test)
testVideoSoundStartsAtOffForEverybody :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	routerVoiceTestConnect(&h, clients[:])
	for index in 0 ..< 2 {
		videoRouterTestJoin(&h, clients[:], &clients[index])
		videoRouterTestDiscard(&h, clients[:])
	}
	h.state.video.clockOverride = time.tick_now()
	videoRouterTestStartOK(&h, clients[:], &clients[0], .Screen)
	videoRouterTestStartOK(&h, clients[:], &clients[0], .ScreenSound)
	videoRouterTestJoin(&h, clients[:], &clients[2])
	videoRouterTestDiscard(&h, clients[:])
	qualities :: proc(h: ^RouterTestHarness) -> string {
		text := ""
		for viewer in h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[1].viewers {
			text = fmt.tprintf("%s%d:%v ", text, viewer.peerID, viewer.quality)
		}
		return text
	}
	testing.expect_value(t, qualities(&h), "2:Off 3:Off ")
	// The list names the sound with no size, so nothing may divide by it.
	videoRouterTestAdvance(&h, time.Second)
	soundTestSubscribe(&h, &clients[1], .Full)
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		route, ok := videoRouterTestLastRoute(drain)
		if testing.expect(t, ok && len(route.viewers) == 1, "expected a route with one viewer") {
			testing.expect_value(t, route.viewers[0].peerId, 2)
			testing.expect_value(t, route.viewers[0].stream, 1)
			testing.expect_value(t, route.viewers[0].maxTemporalLayer, 0)
			testing.expect_value(t, route.streams[1].codec, common.VideoCodec.Opus)
			testing.expect_value(t, route.streams[1].maxBytesPerSecond, 24_000)
		}
		testing.expect_value(t, videoRouterTestCount(drain, 1, .ServerVideoKeyframeRequest), 0)
	}
	testing.expect_value(t, qualities(&h), "2:Full 3:Off ")
	// Low and Paused are a picture's, and so is a keyframe.
	for quality in ([]common.VideoQuality{.Low, .Paused}) {
		soundTestSubscribe(&h, &clients[1], quality)
	}
	videoRouterTestSend(
		&h,
		&clients[1],
		.ClientVideoKeyframeRequest,
		common.ClientVideoKeyframeRequestPayload {
			roomId = VIDEO_ROUTER_TEST_ROOM,
			userId = 11,
			kind = .ScreenSound,
		},
	)
	drain := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&drain)
	testing.expect_value(t, videoRouterTestCount(drain, 2, .ServerProtocolError), 3)
	testing.expect_value(t, len(drain.packets), 3)
	testing.expect_value(t, qualities(&h), "2:Full 3:Off ")
}

// The budget pays for the sound first, with its headers, and only the pictures share what is left.
// Each listener costs 128 + 27 kbps. The load has it in what it costs, and in no count.
@(test)
testVideoSoundIsNeverScaled :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	videoRouterTestStartOK(&h, clients[:], &clients[0], .Screen)
	videoRouterTestStartOK(&h, clients[:], &clients[0], .ScreenSound)
	for &client in clients[1:] {
		videoRouterTestAdvance(&h, time.Second)
		soundTestSubscribe(&h, &client, .Full, kind = .Screen)
		soundTestSubscribe(&h, &client, .Full)
	}
	Case :: struct {
		total, screen, allocated, scaled, floor: int,
	}
	cases := [?]Case {
		{0, 3000, 6310, 0, 0},
		{6310, 3000, 6310, 0, 0},
		{6000, 2845, 6000, 1, 0},
		{1310, 500, 1310, 1, 0}, // the last that fits
		// Under the floors everything stays at them.
		{300, common.VIDEO_SCREEN_MIN_KBPS, 2 * common.VIDEO_SCREEN_MIN_KBPS + 310, 1, 1},
	}
	for item in cases {
		videoRouterTestAdvance(&h, time.Second)
		settings := h.state.video.settings
		settings.maxTotalKbps = item.total
		MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
		videoRouterTestDiscard(&h, clients[:])
		streams := h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[:]
		testing.expect_value(t, streams[0].targetKbps, item.screen)
		testing.expect_value(t, streams[1].targetKbps, 128)
		load := MainRouterState_videoLoad(&h.state)
		testing.expect_value(
			t,
			load,
			common.VideoLoad {
				rooms = 1,
				screenStreams = 1,
				viewers = 2,
				maxTotalKbps = item.total,
				demandKbps = 6310,
				allocatedKbps = item.allocated,
				scaledStreams = item.scaled,
				floorStreams = item.floor,
			},
		)
		testing.expect(t, common.videoLoadIsValid(load), "expected a valid load")
	}
}

// A start is refused when the floors do not fit, and a sound's floor is all of it, headers
// included, for everybody who could listen.
@(test)
testVideoSoundStartNeedsItsBandwidth :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := soundTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	a := &clients[0]
	videoRouterTestStartOK(&h, clients[:], a, .Screen) // nobody watches: no floor yet
	h.state.video.settings.maxTotalKbps = 2 * (128 + 27) - 1
	testing.expect_value(t, soundTestStart(&h, clients[:], a), VIDEO_REJECT_BANDWIDTH)
	h.state.video.settings.maxTotalKbps = 2 * (128 + 27)
	testing.expect_value(t, soundTestStart(&h, clients[:], a), "")
	// Nobody listens: it takes nothing. Two do: the next start finds their part gone.
	h.state.video.settings.maxTotalKbps = 2 * (128 + 27) + 2 * common.VIDEO_CAMERA_MIN_KBPS - 1
	for &client in clients[1:] {
		videoRouterTestAdvance(&h, time.Second)
		soundTestSubscribe(&h, &client, .Full)
	}
	videoRouterTestDiscard(&h, clients[:])
	testing.expect_value(
		t,
		soundTestStart(&h, clients[:], &clients[1], .Camera),
		VIDEO_REJECT_BANDWIDTH,
	)
	// A screen start takes the sound of the one it replaces off the sum.
	h.state.video.settings.maxTotalKbps = 2 * common.VIDEO_SCREEN_MIN_KBPS
	testing.expect_value(t, soundTestStart(&h, clients[:], a, .Screen), "")
}
