package server

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// A moderator stops an account's video (protocol 58, #230): router_admin.odin's request and
// video.odin's end and block, with the harnesses of video_router_test.odin and
// router_admin_test.odin. Who may do it is the statement's (database_role_hierarchy_test.odin),
// and the refusals, the limit and the reason are with the kick's in router_admin_test.odin.

VIDEO_STOP_TEST_MODERATOR :: 11
VIDEO_STOP_TEST_TARGET :: 12

// Peer 1 moderates, peers 2 and 3 are two devices of the target, peer 4 is somebody else.
@(private = "file")
videoStopTestClients :: proc() -> [4]RouterVoiceTestClient {
	return {
		{peerID = 1, userID = VIDEO_STOP_TEST_MODERATOR},
		{peerID = 2, userID = VIDEO_STOP_TEST_TARGET},
		{peerID = 3, userID = VIDEO_STOP_TEST_TARGET},
		{peerID = 4, userID = 14},
	}
}

// Signs everyone in, and peers 1, 2 and 4 into the room's voice.
@(private = "file")
videoStopTestSetup :: proc(h: ^RouterTestHarness, clients: []RouterVoiceTestClient) {
	routerVoiceTestConnect(h, clients)
	for index in ([]int{0, 1, 3}) {
		videoRouterTestJoin(h, clients, &clients[index])
		videoRouterTestDiscard(h, clients)
	}
	h.state.video.clockOverride = time.tick_now()
}

// The moderator stops the target's video, and the database agrees. Returns what that sent.
@(private = "file")
videoStopTestStop :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	reason := "",
) -> VideoRouterTestDrain {
	query, request := routerAdminTestSend(
		h,
		&clients[0],
		.ClientAdminStopVideo,
		common.ClientAdminStopVideoPayload{userId = VIDEO_STOP_TEST_TARGET, reason = reason},
	)
	defer IPC__database_query_request_deinit(query.request)
	assert(
		request.action == .StopVideo &&
		request.actorUserId == VIDEO_STOP_TEST_MODERATOR &&
		request.targetUserId == VIDEO_STOP_TEST_TARGET &&
		request.reason == reason,
		fmt.tprintf("expected a video stop, got %v", request),
	)
	routerAdminTestAnswer(
		h,
		query,
		.Applied,
		user = {id = VIDEO_STOP_TEST_TARGET, nickname = "bob"},
	)
	return videoRouterTestDrain(h, clients)
}

// What the moderator was answered.
@(private = "file")
videoStopTestAnswer :: proc(drain: VideoRouterTestDrain) -> string {
	result: common.ServerAdminActionResultPayload
	assert(
		videoRouterTestDecode(drain, 1, .ServerAdminActionResult, &result),
		"expected an answer for the moderator",
	)
	defer common.ServerAdminActionResultPayload_deinit(&result)
	assert(
		result.action == .StopVideo && result.userId == VIDEO_STOP_TEST_TARGET,
		fmt.tprintf("expected the video stop answered, got %v", result),
	)
	return fmt.tprintf("%s", result.message)
}

// A start by client is refused with the minutes left and the stop's reason, 0 minutes for one that
// is accepted.
@(private = "file")
videoStopTestExpectStart :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	client: ^RouterVoiceTestClient,
	minutes: int,
	what: string,
	kind: common.VideoStreamKind = .Camera,
	reason := "",
) {
	videoRouterTestStart(h, client, kind)
	drain := videoRouterTestDrain(h, clients)
	defer VideoRouterTestDrain_deinit(&drain)
	expected := ""
	if minutes > 0 {
		expected = fmt.tprintf(
			"A moderator stopped your video. You can share again in %d %s.%s%s",
			minutes,
			minutes == 1 ? "minute" : "minutes",
			len(reason) > 0 ? " Reason: " : "",
			reason,
		)
	}
	got := videoRouterTestRejection(drain, client.peerID)
	assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got))
}

// Both kinds end, the sender hears why, everyone else's list is right, only the moderator is
// answered; voice goes on. A start is refused until the ten minutes are over, to the second.
@(test)
testVideoStopEndsBothKindsAndBlocksForTenMinutes :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoStopTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoStopTestSetup(&h, clients[:])
	target, other := &clients[1], &clients[3]
	videoRouterTestStartOK(&h, clients[:], target, .Camera)
	videoRouterTestStartOK(&h, clients[:], target, .Screen)
	videoRouterTestStartOK(&h, clients[:], other, .Camera)

	drain := videoStopTestStop(&h, clients[:], "not here")
	defer VideoRouterTestDrain_deinit(&drain)
	message := videoStopTestAnswer(drain)
	assert(message == "bob cannot share video for 10 minutes", message)
	assert(
		videoRouterTestCount(drain, 2, .ServerVideoStreamEnded) == 2,
		"expected both streams' ends told to the sender",
	)
	ended := videoRouterTestEnded(drain, 2)
	assert(
		ended ==
		"A moderator stopped your video. You can share again in 10 minutes. Reason: not here",
		ended,
	)
	for client in clients {
		inVoice := client.peerID != 3
		streams := videoRouterTestStreamCount(drain, client.peerID)
		assert(
			streams == (inVoice ? 1 : -1),
			fmt.tprintf("expected peer %d to see the other stream, got %d", client.peerID, streams),
		)
		if client.peerID != 2 {
			assert(
				videoRouterTestCount(drain, client.peerID, .ServerVideoStreamEnded) == 0,
				"expected the reason only for the sender",
			)
		}
	}
	route, routed := videoRouterTestLastRoute(drain)
	assert(routed && len(route.streams) == 1, "expected the relay to forward only the other one")
	assert(
		MainRouterState_voicePeerIsInRoom(&h.state, 2, VIDEO_ROUTER_TEST_ROOM) &&
		h.state.peerSessions[2].isAuthenticated,
		"expected voice and the session to go on",
	)

	REASON :: "not here"
	videoStopTestExpectStart(&h, clients[:], target, 10, "at once", reason = REASON)
	videoStopTestExpectStart(&h, clients[:], target, 10, "the other kind", .Screen, REASON)
	videoStopTestExpectStart(&h, clients[:], other, 0, "somebody else")
	videoRouterTestAdvance(&h, 8 * time.Minute)
	videoStopTestExpectStart(&h, clients[:], target, 2, "after eight minutes", reason = REASON)
	videoRouterTestAdvance(&h, 2 * time.Minute - time.Second)
	videoStopTestExpectStart(&h, clients[:], target, 1, "a second before", reason = REASON)
	videoRouterTestAdvance(&h, time.Second)
	videoStopTestExpectStart(&h, clients[:], target, 0, "after ten minutes")
	videoStopTestExpectStart(&h, clients[:], target, 0, "and the other kind", .Screen)
}

// Somebody who shares nothing at that moment is stopped all the same, and whoever asked cannot tell
// the difference; the reason comes with the first refusal. A second stop starts the ten minutes
// again, and its reason, or that it has none, replaces the first one's.
@(test)
testVideoStopWithoutAStreamIsTheSame :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoStopTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoStopTestSetup(&h, clients[:])
	target := &clients[1]

	idle := videoStopTestStop(&h, clients[:], "not here")
	defer VideoRouterTestDrain_deinit(&idle)
	assert(
		len(idle.packets) == 1 && len(idle.videoRoutes) == 0,
		fmt.tprintf("expected only the answer, got %v", idle.packets),
	)
	videoStopTestExpectStart(
		&h,
		clients[:],
		target,
		10,
		"after a stop without a stream",
		reason = "not here",
	)

	videoRouterTestAdvance(&h, 6 * time.Minute)
	again := videoStopTestStop(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&again)
	videoRouterTestAdvance(&h, 6 * time.Minute)
	videoStopTestExpectStart(&h, clients[:], target, 4, "after a second stop")

	videoRouterTestAdvance(&h, 4 * time.Minute)
	videoRouterTestStartOK(&h, clients[:], target)
	sharing := videoStopTestStop(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&sharing)
	assert(
		videoStopTestAnswer(idle) == videoStopTestAnswer(sharing),
		"expected the same answer whether there was a stream or not",
	)
	ended := videoRouterTestEnded(sharing, 2)
	assert(ended == "A moderator stopped your video. You can share again in 10 minutes.", ended)
}

// The block is the account's: leaving voice, another room, another device, a new connection, a
// kick and a restart of the network service do not get around it, nor lose its reason.
@(test)
testVideoStopCannotBeWalkedAround :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoStopTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoStopTestSetup(&h, clients[:])
	target, second := &clients[1], &clients[2]
	OTHER_ROOM :: VIDEO_ROUTER_TEST_ROOM + 1

	videoRouterTestStartOK(&h, clients[:], target)
	REASON :: "not here"
	drain := videoStopTestStop(&h, clients[:], REASON)
	VideoRouterTestDrain_deinit(&drain)

	videoRouterTestSend(&h, target, .ClientLeaveVoice, common.ClientLeaveVoicePayload{})
	videoRouterTestJoin(&h, clients[:], target)
	videoRouterTestDiscard(&h, clients[:])
	videoStopTestExpectStart(&h, clients[:], target, 10, "after a new join", reason = REASON)

	videoRouterTestJoin(&h, clients[:], target, roomID = OTHER_ROOM)
	videoRouterTestDiscard(&h, clients[:])
	videoRouterTestStart(&h, target, .Screen, roomID = OTHER_ROOM)
	elsewhere := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&elsewhere)
	assert(
		strings.has_prefix(videoRouterTestRejection(elsewhere, 2), VIDEO_STOPPED_BY_MODERATOR),
		"expected no video in another room",
	)

	// The second device takes voice over.
	videoRouterTestJoin(&h, clients[:], second)
	videoRouterTestDiscard(&h, clients[:])
	videoStopTestExpectStart(&h, clients[:], second, 10, "on another device", reason = REASON)

	// The first one is gone, and the second is kicked: nothing of the account is left here.
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 2)
	_ = MainRouterState_endUserSessions(&h.pm, &h.state, VIDEO_STOP_TEST_TARGET, .Kicked, "")
	MainRouterState_videoReset(&h.state)
	assert(!MainRouterState_isUserOnline(&h.state, VIDEO_STOP_TEST_TARGET), "expected bob gone")
	stop, stopped := h.state.video.stops[VIDEO_STOP_TEST_TARGET]
	assert(
		stopped &&
		stop.reason == REASON &&
		time.tick_diff(MainRouterState_videoNow(&h.state), stop.until) == VIDEO_STOP_BLOCK,
		"expected the block to outlive the sessions",
	)
}

// What a moderator writes cannot take the server's own words apart: they come first and whole, and
// a reason from right to left stays by itself.
@(test)
testVideoStopTextSurvivesItsReason :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoStopTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoStopTestSetup(&h, clients[:])
	SENTENCES :: "A moderator stopped your video. You can share again in 10 minutes."
	longest := strings.repeat("W", common.ADMIN_REASON_MAX_BYTES, context.temp_allocator)
	for reason in ([?][2]string {
			{longest, longest},
			{"%s %d {} %%", "%s %d {} %%"},
			{"אבג 5", "\u2068אבג 5\u2069"},
		}) {
		videoRouterTestStartOK(&h, clients[:], &clients[1])
		drain := videoStopTestStop(&h, clients[:], reason[0])
		defer VideoRouterTestDrain_deinit(&drain)
		ended := videoRouterTestEnded(drain, 2)
		expected := fmt.tprintf("%s Reason: %s", SENTENCES, reason[1])
		assert(ended == expected, fmt.tprintf("expected %q, got %q", expected, ended))
		videoStopTestExpectStart(&h, clients[:], &clients[1], 10, "refused", reason = reason[1])
		videoRouterTestAdvance(&h, VIDEO_STOP_BLOCK)
	}
}

// Only the accounts of the last ten minutes are kept, however many were ever stopped.
@(test)
testVideoStopKeepsOnlyRunningBlocks :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.state.video.clockOverride = time.tick_now()
	for userID in 1 ..= 1000 {
		MainRouterState_videoStopUser(&h.pm, &h.state, userID, "a reason to free")
		assert(
			len(h.state.video.stops) <= common.VIDEO_STOP_BLOCK_MINUTES,
			fmt.tprintf("expected 10 blocks at most, got %d", len(h.state.video.stops)),
		)
		videoRouterTestAdvance(&h, time.Minute)
	}
	assert(
		len(h.state.video.stops) == common.VIDEO_STOP_BLOCK_MINUTES,
		"expected those of the last ten minutes",
	)
}
