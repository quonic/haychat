package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:sync"
import "core:testing"
import "core:time"

// Router tests for the video control plane (video.odin, protocol 36, video design 1, 3, 4 and
// 5.1). They reuse the voice test harness (router_voice_test.odin): clients sign in, join a
// room's voice through a stubbed membership check, and the tests drain everything the router
// queued for the network thread, opening each packet with its recipient's transport. The router
// clock is fixed (VideoRouterState.clockOverride) so rate limits and the allocator's tick run
// exactly when a test says.

VIDEO_ROUTER_TEST_ROOM :: 5

VideoRouterTestDrain :: struct {
	packets:     [dynamic]RouterVoiceTestPacket,
	videoRoutes: [dynamic]NetworkVideoRoute, // owned
	voiceRoutes: int,
}

VideoRouterTestDrain_deinit :: proc(drain: ^VideoRouterTestDrain) {
	for entry in drain.packets {
		delete(entry.packet.payload)
	}
	for &route in drain.videoRoutes {
		msg: Message = route
		IPC__message_deinit(&msg)
	}
	delete(drain.packets)
	delete(drain.videoRoutes)
}

videoRouterTestDrain :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
) -> VideoRouterTestDrain {
	drain: VideoRouterTestDrain
	for {
		msg, err := IPC_Client_poll(h.networkFd)
		if err != nil {
			break
		}
		#partial switch &m in msg {
		case NetworkSendData:
			client := routerVoiceTestFindClient(clients, m.peerId)
			assert(client != nil, fmt.tprintf("expected no packet for peer %d", m.peerId))
			outer := routerDecodePacketBytes(m.data)
			inner, openOK := common.openPacketForSession(&client.transport, outer)
			delete(outer.payload)
			assert(openOK, fmt.tprintf("expected peer %d to open its packet", m.peerId))
			append(&drain.packets, RouterVoiceTestPacket{peerID = m.peerId, packet = inner})
			IPC__message_deinit(&msg)
		case NetworkVideoRoute:
			append(&drain.videoRoutes, m)
		case NetworkVoiceRoute:
			drain.voiceRoutes += 1
			IPC__message_deinit(&msg)
		case NetworkVoiceReset:
		case:
			assert(false, fmt.tprintf("expected no other network message, got %v", msg))
		}
	}
	return drain
}

videoRouterTestDiscard :: proc(h: ^RouterTestHarness, clients: []RouterVoiceTestClient) {
	drain := videoRouterTestDrain(h, clients)
	VideoRouterTestDrain_deinit(&drain)
}

videoRouterTestCount :: proc(
	drain: VideoRouterTestDrain,
	peerID: u32,
	messageType: common.MessageType,
) -> int {
	count := 0
	for entry in drain.packets {
		if entry.peerID == peerID && entry.packet.messageType == messageType {
			count += 1
		}
	}
	return count
}

// Decodes the last messageType packet peerID got into out; false when there was none.
videoRouterTestDecode :: proc(
	drain: VideoRouterTestDrain,
	peerID: u32,
	messageType: common.MessageType,
	out: ^$T,
) -> bool {
	for index := len(drain.packets) - 1; index >= 0; index -= 1 {
		entry := drain.packets[index]
		if entry.peerID == peerID && entry.packet.messageType == messageType {
			err := cbor.unmarshal(entry.packet.payload, out, temp_allocator = context.allocator)
			assert(err == nil, fmt.tprintf("expected %v to decode: %v", messageType, err))
			return true
		}
	}
	return false
}

// The index of peerID's first messageType packet, -1 for none.
videoRouterTestIndex :: proc(
	drain: VideoRouterTestDrain,
	peerID: u32,
	messageType: common.MessageType,
) -> int {
	for entry, index in drain.packets {
		if entry.peerID == peerID && entry.packet.messageType == messageType {
			return index
		}
	}
	return -1
}

videoRouterTestLastRoute :: proc(drain: VideoRouterTestDrain) -> (NetworkVideoRoute, bool) {
	if len(drain.videoRoutes) == 0 {
		return {}, false
	}
	return drain.videoRoutes[len(drain.videoRoutes) - 1], true
}

// Answers the pending membership check like routerVoiceTestAnswerMemberCheck, with the
// joiner's room permissions and the room's encryption.
videoRouterTestAnswer :: proc(
	h: ^RouterTestHarness,
	roomID: int,
	memberUserIDs: []int,
	permissions: common.RoomPermissions,
	encrypted := false,
) {
	query := routerPollDatabaseQuery(h)
	defer IPC__database_query_request_deinit(query.request)
	_, ok := query.request.(common.DatabaseRoomMemberListRequest)
	assert(ok, fmt.tprintf("expected a member check, got %v", query.request))
	userIDs := make([dynamic]int, 0, len(memberUserIDs))
	append(&userIDs, ..memberUserIDs)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomMemberListResult {
				userIDs = userIDs,
				roomFound = true,
				roomType = .ChatAndVoice,
				permissions = permissions,
				encrypted = encrypted,
				logVersion = 1 if encrypted else 0,
			},
		},
	)
}

videoRouterTestJoin :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	client: ^RouterVoiceTestClient,
	roomID := VIDEO_ROUTER_TEST_ROOM,
	permissions := common.ROOM_PERMISSIONS_DEFAULT,
	encrypted := false,
) {
	members := make([dynamic]int, 0, len(clients), context.temp_allocator)
	for other in clients {
		append(&members, other.userID)
	}
	routerVoiceTestSendJoin(h, client, roomID)
	videoRouterTestAnswer(h, roomID, members[:], permissions, encrypted)
}

// Connects every client and joins each to the room's voice, discarding what that sends.
videoRouterTestSetup :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	encrypted := false,
) {
	routerVoiceTestConnect(h, clients)
	for &client in clients {
		videoRouterTestJoin(h, clients, &client, encrypted = encrypted)
		videoRouterTestDiscard(h, clients)
	}
	h.state.video.clockOverride = time.tick_now()
}

videoRouterTestAdvance :: proc(h: ^RouterTestHarness, duration: time.Duration) {
	h.state.video.clockOverride._nsec += i64(duration)
}

videoRouterTestStart :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	kind: common.VideoStreamKind = .Camera,
	width := 1280,
	height := 720,
	fps := 30,
	temporalLayers := 3,
	roomID := VIDEO_ROUTER_TEST_ROOM,
) {
	session, ok := common.generateVideoStreamSessionID()
	assert(ok, "expected a stream session ID")
	routerTestSendSealed(
		h,
		&client.transport,
		client.peerID,
		.ClientVideoStart,
		common.ClientVideoStartPayload {
			roomId = roomID,
			kind = kind,
			streamSessionId = session,
			codec = .VP9,
			width = width,
			height = height,
			fps = fps,
			temporalLayers = temporalLayers,
		},
	)
}

videoRouterTestSend :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	messageType: common.MessageType,
	payload: any,
) {
	routerTestSendSealed(h, &client.transport, client.peerID, messageType, payload)
}

// The reason of the last ServerVideoStartRejected peerID got, "" for none.
videoRouterTestRejection :: proc(drain: VideoRouterTestDrain, peerID: u32) -> string {
	rejected: common.ServerVideoStartRejectedPayload
	if !videoRouterTestDecode(drain, peerID, .ServerVideoStartRejected, &rejected) {
		return ""
	}
	defer common.ServerVideoStartRejectedPayload_deinit(&rejected)
	return fmt.tprintf("%s", rejected.reason)
}

videoRouterTestEnded :: proc(drain: VideoRouterTestDrain, peerID: u32) -> string {
	ended: common.ServerVideoStreamEndedPayload
	if !videoRouterTestDecode(drain, peerID, .ServerVideoStreamEnded, &ended) {
		return ""
	}
	defer common.ServerVideoStreamEndedPayload_deinit(&ended)
	return fmt.tprintf("%s", ended.reason)
}

// The number of streams in the last ServerVideoStreams peerID got, -1 for none.
videoRouterTestStreamCount :: proc(drain: VideoRouterTestDrain, peerID: u32) -> int {
	streams: common.ServerVideoStreamsPayload
	if !videoRouterTestDecode(drain, peerID, .ServerVideoStreams, &streams) {
		return -1
	}
	defer common.ServerVideoStreamsPayload_deinit(&streams)
	return len(streams.streams)
}

videoRouterTestBitrate :: proc(
	drain: VideoRouterTestDrain,
	peerID: u32,
) -> (
	common.ServerVideoBitratePayload,
	bool,
) {
	bitrate: common.ServerVideoBitratePayload
	ok := videoRouterTestDecode(drain, peerID, .ServerVideoBitrate, &bitrate)
	return bitrate, ok
}

// Starts kind for client and asserts it was accepted.
videoRouterTestStartOK :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	client: ^RouterVoiceTestClient,
	kind: common.VideoStreamKind = .Camera,
) {
	videoRouterTestStart(h, client, kind)
	drain := videoRouterTestDrain(h, clients)
	defer VideoRouterTestDrain_deinit(&drain)
	reason := videoRouterTestRejection(drain, client.peerID)
	assert(reason == "", fmt.tprintf("expected the %v start accepted, got %q", kind, reason))
	assert(
		videoRouterTestCount(drain, client.peerID, .ServerVideoBitrate) == 1,
		"expected the sender's first ServerVideoBitrate",
	)
}

@(private = "file")
videoRouterTestClients :: proc() -> [3]RouterVoiceTestClient {
	return {{peerID = 1, userID = 11}, {peerID = 2, userID = 12}, {peerID = 3, userID = 13}}
}

@(private = "file")
videoRouterTestUsedSlots :: proc(h: ^RouterTestHarness) -> int {
	used := 0
	for slot in h.state.video.slotUsed {
		if slot {
			used += 1
		}
	}
	return used
}

// Design 1 step 2: every check, in its order, each refused with its own reason.
@(test)
testVideoRouterStartChecksInDesignOrder :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	// A and B in the room's voice; C signed in but not in voice.
	routerVoiceTestConnect(&h, clients[:])
	for index in 0 ..< 2 {
		videoRouterTestJoin(&h, clients[:], &clients[index])
		videoRouterTestDiscard(&h, clients[:])
	}
	h.state.video.clockOverride = time.tick_now()
	a, b, c := &clients[0], &clients[1], &clients[2]

	expect :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		client: ^RouterVoiceTestClient,
		kind: common.VideoStreamKind,
		reason: string,
		fps := 30,
	) {
		videoRouterTestStart(h, client, kind, fps = fps)
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		got := videoRouterTestRejection(drain, client.peerID)
		assert(got == reason, fmt.tprintf("expected %q, got %q", reason, got))
		assert(
			len(drain.packets) == 1 && len(drain.videoRoutes) == 0,
			"expected only the refusal, to the sender only",
		)
	}

	expect(&h, clients[:], c, .Camera, VIDEO_REJECT_NOT_IN_VOICE)
	expect(&h, clients[:], a, .Camera, VIDEO_REJECT_INVALID, fps = 0)
	voiceRoom := &h.state.voiceRooms[VIDEO_ROUTER_TEST_ROOM]
	voiceRoom.roomType = .Chat
	expect(&h, clients[:], a, .Camera, VIDEO_REJECT_TEXT_ONLY)
	voiceRoom.roomType = .ChatAndVoice
	h.pm.config.videoEnabled = false
	expect(&h, clients[:], a, .Camera, VIDEO_REJECT_DISABLED)
	h.pm.config.videoEnabled = true
	// The kind's switch comes before the room bit.
	h.state.video.settings.cameraEnabled = false
	voiceRoom.participants[0].permissions -= {.ShareCamera}
	expect(&h, clients[:], a, .Camera, VIDEO_REJECT_CAMERA_OFF)
	h.state.video.settings.cameraEnabled = true
	expect(&h, clients[:], a, .Camera, VIDEO_REJECT_NO_CAMERA_PERMISSION)
	h.state.video.settings.screenEnabled = false
	expect(&h, clients[:], a, .Screen, VIDEO_REJECT_SCREEN_OFF)
	h.state.video.settings.screenEnabled = true
	voiceRoom.participants[0].permissions -= {.ShareScreen}
	expect(&h, clients[:], a, .Screen, VIDEO_REJECT_NO_SCREEN_PERMISSION)
	voiceRoom.participants[0].permissions += {.ShareCamera, .ShareScreen}

	// One stream per room: B is refused, A replacing its own camera is not.
	h.state.video.settings.maxStreamsPerRoom = 1
	videoRouterTestStartOK(&h, clients[:], a)
	expect(&h, clients[:], b, .Camera, VIDEO_REJECT_ROOM_FULL)
	expect(&h, clients[:], a, .Screen, VIDEO_REJECT_ROOM_FULL)
	videoRouterTestStartOK(&h, clients[:], a)
	assert(
		len(h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams) == 1 &&
		videoRouterTestUsedSlots(&h) == 1,
		"expected the restart to replace A's camera",
	)
	h.state.video.settings.maxStreamsPerRoom = 10
	h.state.video.settings.maxStreamsPerServer = 1
	expect(&h, clients[:], b, .Camera, VIDEO_REJECT_SERVER_FULL)
	h.state.video.settings.maxStreamsPerServer = 0
	expect(&h, clients[:], b, .Camera, VIDEO_REJECT_SERVER_FULL)
	h.state.video.settings.maxStreamsPerServer = 32

	// The bandwidth floor: A's camera at its floor (150) to B, plus B's at its floor to A, is
	// 300 kbps, over a 200 kbps budget.
	h.state.video.settings.maxTotalKbps = 200
	expect(&h, clients[:], b, .Camera, VIDEO_REJECT_BANDWIDTH)
	h.state.video.settings.maxTotalKbps = 300
	videoRouterTestStartOK(&h, clients[:], b)
	assert(
		h.state.video.stats.startsRejected == 13,
		fmt.tprintf("expected 13 refusals, got %d", h.state.video.stats.startsRejected),
	)
}

// Design 1 step 3 and V5: the sender hears its first target and the clamped caps, every
// participant the stream list, the relay a route with every other participant at Low; a later
// joiner gets the list after its participant list and asks the camera for a keyframe.
@(test)
testVideoRouterStartAnnouncesClampsAndRoutes :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [4]RouterVoiceTestClient {
		{peerID = 1, userID = 11},
		{peerID = 2, userID = 12},
		{peerID = 3, userID = 13},
		{peerID = 4, userID = 14},
	}
	defer routerVoiceTestDisconnectAll(clients[:])
	routerVoiceTestConnect(&h, clients[:])
	for index in 0 ..< 3 {
		videoRouterTestJoin(&h, clients[:], &clients[index])
		videoRouterTestDiscard(&h, clients[:])
	}
	h.state.video.clockOverride = time.tick_now()

	videoRouterTestStart(&h, &clients[0], .Camera, width = 3840, height = 2160, fps = 60)
	drain := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&drain)
	bitrate, bitrateOK := videoRouterTestBitrate(drain, 1)
	assert(
		bitrateOK &&
		bitrate.roomId == VIDEO_ROUTER_TEST_ROOM &&
		bitrate.kind == .Camera &&
		bitrate.targetKbps == 1500 &&
		bitrate.maxWidth == 1280 &&
		bitrate.maxHeight == 720 &&
		bitrate.maxFps == 30 &&
		!bitrate.paused,
		fmt.tprintf("expected the camera's first target and caps, got %v", bitrate),
	)
	assert(
		videoRouterTestIndex(drain, 1, .ServerVideoBitrate) <
		videoRouterTestIndex(drain, 1, .ServerVideoStreams),
		"expected the target before the stream list",
	)
	for peerID in u32(1) ..= 3 {
		streams: common.ServerVideoStreamsPayload
		assert(
			videoRouterTestDecode(drain, peerID, .ServerVideoStreams, &streams),
			fmt.tprintf("expected peer %d to get the stream list", peerID),
		)
		defer common.ServerVideoStreamsPayload_deinit(&streams)
		assert(
			len(streams.streams) == 1 &&
			streams.streams[0].userId == 11 &&
			streams.streams[0].kind == .Camera &&
			streams.streams[0].codec == .VP9 &&
			streams.streams[0].width == 1280 &&
			streams.streams[0].height == 720 &&
			streams.streams[0].fps == 30 &&
			streams.streams[0].startedAt > 0,
			fmt.tprintf("expected A's camera clamped to 1280x720 at 30, got %v", streams.streams),
		)
	}
	assert(videoRouterTestCount(drain, 4, .ServerVideoStreams) == 0, "expected nothing for D")
	route, routeOK := videoRouterTestLastRoute(drain)
	assert(
		routeOK &&
		len(drain.videoRoutes) == 1 &&
		route.roomId == VIDEO_ROUTER_TEST_ROOM &&
		!route.encrypted &&
		len(route.members) == 3 &&
		len(route.streams) == 1 &&
		route.streams[0].senderPeerId == 1 &&
		route.streams[0].senderUserId == 11 &&
		route.streams[0].maxBytesPerSecond == 1500 * 1000 / 8 * 3 / 2 &&
		len(route.viewers) == 2 &&
		route.viewers[0].peerId == 2 &&
		route.viewers[0].maxTemporalLayer == 0 &&
		route.viewers[1].peerId == 3 &&
		route.viewers[1].maxTemporalLayer == 0,
		fmt.tprintf("expected one route with B and C at Low, got %v", drain.videoRoutes),
	)

	// D joins: its participant list first, then the streams; A is asked for a keyframe.
	videoRouterTestJoin(&h, clients[:], &clients[3])
	joined := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&joined)
	participants := videoRouterTestIndex(joined, 4, .ServerVoiceParticipants)
	streamsAt := videoRouterTestIndex(joined, 4, .ServerVideoStreams)
	assert(
		participants >= 0 && streamsAt > participants,
		"expected the joiner's stream list right after its participant list",
	)
	assert(
		videoRouterTestCount(joined, 1, .ServerVideoKeyframeRequest) == 1 &&
		videoRouterTestCount(joined, 2, .ServerVideoStreams) == 0,
		"expected a keyframe request for the new viewer and no list for the others",
	)
	route, routeOK = videoRouterTestLastRoute(joined)
	assert(
		routeOK && len(route.members) == 4 && len(route.viewers) == 3,
		"expected D in the route",
	)
}

// Design 3 and V5: a screen flows only once someone watches it; Paused forwards nothing; the
// sender is asked for a keyframe when a viewer starts and is told when it may stop encoding.
@(test)
testVideoRouterSubscriptionsPauseAndWatch :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	a, b := &clients[0], &clients[1]

	videoRouterTestStart(&h, a, .Screen)
	{
		drain := videoRouterTestDrain(&h, clients[:2])
		defer VideoRouterTestDrain_deinit(&drain)
		bitrate, _ := videoRouterTestBitrate(drain, 1)
		route, _ := videoRouterTestLastRoute(drain)
		assert(
			bitrate.paused && bitrate.targetKbps == 3000 && bitrate.maxWidth == 1920,
			fmt.tprintf("expected the screen paused until watched, got %v", bitrate),
		)
		assert(len(route.streams) == 1 && len(route.viewers) == 0, "expected nobody forwarded")
	}

	subscribe :: proc(
		h: ^RouterTestHarness,
		b: ^RouterVoiceTestClient,
		kind: common.VideoStreamKind,
		quality: common.VideoQuality,
	) {
		videoRouterTestSend(
			h,
			b,
			.ClientVideoSubscribe,
			common.ClientVideoSubscribePayload {
				roomId = VIDEO_ROUTER_TEST_ROOM,
				userId = 11,
				kind = kind,
				quality = quality,
			},
		)
	}
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	subscribe(&h, b, .Screen, .Full)
	{
		drain := videoRouterTestDrain(&h, clients[:2])
		defer VideoRouterTestDrain_deinit(&drain)
		bitrate, bitrateOK := videoRouterTestBitrate(drain, 1)
		route, _ := videoRouterTestLastRoute(drain)
		keyframe: common.ServerVideoKeyframeRequestPayload
		assert(
			videoRouterTestDecode(drain, 1, .ServerVideoKeyframeRequest, &keyframe) &&
			keyframe.kind == .Screen,
			"expected the watch to ask A for a screen keyframe",
		)
		assert(bitrateOK && !bitrate.paused, "expected A told to encode")
		assert(
			len(route.viewers) == 1 &&
			route.viewers[0].peerId == 2 &&
			route.viewers[0].maxTemporalLayer == 2,
			fmt.tprintf("expected B at every layer, got %v", route.viewers),
		)
	}

	// Paused forwards nothing and lets the sender stop encoding.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	subscribe(&h, b, .Screen, .Paused)
	{
		drain := videoRouterTestDrain(&h, clients[:2])
		defer VideoRouterTestDrain_deinit(&drain)
		bitrate, _ := videoRouterTestBitrate(drain, 1)
		route, _ := videoRouterTestLastRoute(drain)
		assert(bitrate.paused && len(route.viewers) == 0, "expected the screen paused again")
	}
	// Back to Low within 500 ms of the last target: the keyframe request goes at once (the
	// last one was 600 ms ago), the target waits for the tick.
	videoRouterTestAdvance(&h, 100 * time.Millisecond)
	subscribe(&h, b, .Screen, .Low)
	{
		drain := videoRouterTestDrain(&h, clients[:2])
		defer VideoRouterTestDrain_deinit(&drain)
		route, _ := videoRouterTestLastRoute(drain)
		assert(
			videoRouterTestCount(drain, 1, .ServerVideoKeyframeRequest) == 1 &&
			videoRouterTestCount(drain, 1, .ServerVideoBitrate) == 0,
			"expected a keyframe request now and the target held back",
		)
		assert(
			len(route.viewers) == 1 && route.viewers[0].maxTemporalLayer == 0,
			"expected B at the base layer for Low",
		)
	}
	videoRouterTestAdvance(&h, 450 * time.Millisecond)
	MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
	{
		drain := videoRouterTestDrain(&h, clients[:2])
		defer VideoRouterTestDrain_deinit(&drain)
		bitrate, bitrateOK := videoRouterTestBitrate(drain, 1)
		assert(bitrateOK && !bitrate.paused, "expected the held target sent once allowed")
	}
	// A subscription to one's own stream, to a stream that does not exist, or with a bad
	// quality changes nothing; the bad quality is a protocol error.
	subscribe(&h, a, .Screen, .Full)
	subscribe(&h, b, .Camera, .Full)
	videoRouterTestSend(
		&h,
		b,
		.ClientVideoSubscribe,
		common.ClientVideoSubscribePayload {
			roomId = VIDEO_ROUTER_TEST_ROOM,
			userId = 11,
			kind = .Screen,
			quality = common.VideoQuality(9),
		},
	)
	{
		drain := videoRouterTestDrain(&h, clients[:2])
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			len(drain.packets) == 1 &&
			drain.packets[0].packet.messageType == .ServerProtocolError &&
			len(drain.videoRoutes) == 0,
			"expected only the protocol error",
		)
	}
}

// Design 1 step 5: every way a stream ends, who hears ServerVideoStreamEnded and why.
@(test)
testVideoRouterStreamsEnd :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	// Peer 7 is A's account on another device, connected but not in voice until the end.
	clients := [3]RouterVoiceTestClient {
		{peerID = 1, userID = 11},
		{peerID = 2, userID = 12},
		{peerID = 7, userID = 11},
	}
	defer routerVoiceTestDisconnectAll(clients[:])
	routerVoiceTestConnect(&h, clients[:])
	for index in 0 ..< 2 {
		videoRouterTestJoin(&h, clients[:2], &clients[index])
		videoRouterTestDiscard(&h, clients[:])
	}
	h.state.video.clockOverride = time.tick_now()
	a, b := &clients[0], &clients[1]
	two := clients[:]

	ended :: proc(h: ^RouterTestHarness, clients: []RouterVoiceTestClient, reason: string) {
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		got := videoRouterTestEnded(drain, 1)
		assert(got == reason, fmt.tprintf("expected A told %q, got %q", reason, got))
		assert(
			videoRouterTestCount(drain, 2, .ServerVideoStreamEnded) == 0,
			"expected only the sender told",
		)
		assert(
			videoRouterTestStreamCount(drain, 2) <= 0,
			"expected B's list empty, or no list when B left voice too",
		)
		route, routeOK := videoRouterTestLastRoute(drain)
		assert(routeOK && len(route.members) == 0, "expected the room's route removed")
		assert(
			VIDEO_ROUTER_TEST_ROOM not_in h.state.video.rooms && videoRouterTestUsedSlots(h) == 0,
			"expected the room's video state and slot freed",
		)
	}
	rejoin :: proc(h: ^RouterTestHarness, clients: []RouterVoiceTestClient) {
		videoRouterTestJoin(h, clients[:2], &clients[0])
		videoRouterTestDiscard(h, clients)
		videoRouterTestStartOK(h, clients, &clients[0])
	}

	// A stop the sender asked for: no ServerVideoStreamEnded.
	videoRouterTestStartOK(&h, two, a)
	videoRouterTestSend(
		&h,
		a,
		.ClientVideoStop,
		common.ClientVideoStopPayload{roomId = VIDEO_ROUTER_TEST_ROOM, kind = .Camera},
	)
	ended(&h, two, "")
	// Leaving voice.
	videoRouterTestStartOK(&h, two, a)
	routerVoiceTestLeave(&h, a)
	ended(&h, two, VIDEO_ENDED_LEFT_VOICE)
	// Losing the room bit through a room list (protocol 24 grants).
	rejoin(&h, two)
	summaries := [?]common.RoomSummary {
		{
			id = VIDEO_ROUTER_TEST_ROOM,
			myPermissions = common.ROOM_PERMISSIONS_DEFAULT - {.ShareCamera},
		},
	}
	MainRouterState_voiceUpdateSpeakPermissions(&h.pm, &h.state, 11, summaries[:])
	ended(&h, two, VIDEO_ENDED_NO_CAMERA_PERMISSION)
	summaries[0].myPermissions = common.ROOM_PERMISSIONS_DEFAULT
	MainRouterState_voiceUpdateSpeakPermissions(&h.pm, &h.state, 11, summaries[:])
	videoRouterTestDiscard(&h, two)
	// An admin turning cameras off (V21); everyone hears the new settings.
	videoRouterTestStartOK(&h, two, a)
	settings := h.state.video.settings
	settings.cameraEnabled = false
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	{
		drain := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			videoRouterTestEnded(drain, 1) == VIDEO_REJECT_CAMERA_OFF &&
			videoRouterTestCount(drain, 1, .ServerVideoSettings) == 1 &&
			videoRouterTestCount(drain, 2, .ServerVideoSettings) == 1 &&
			videoRouterTestStreamCount(drain, 2) == 0,
			"expected the camera ended and the settings to everyone",
		)
	}
	settings.cameraEnabled = true
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	videoRouterTestDiscard(&h, two)
	// A text-only edit.
	videoRouterTestStartOK(&h, two, a)
	MainRouterState_voiceDisableRoom(&h.pm, &h.state, VIDEO_ROUTER_TEST_ROOM, VOICE_LEFT_TEXT_ONLY)
	ended(&h, two, VOICE_LEFT_TEXT_ONLY)
	// A member removal.
	rejoin(&h, two)
	videoRouterTestJoin(&h, clients[:2], b)
	videoRouterTestDiscard(&h, two)
	MainRouterState_voiceEvictUser(
		&h.pm,
		&h.state,
		VIDEO_ROUTER_TEST_ROOM,
		11,
		VOICE_LEFT_REMOVED_FROM_ROOM,
	)
	ended(&h, two, VOICE_LEFT_REMOVED_FROM_ROOM)
	// A room deletion: no stream list, the room is gone.
	rejoin(&h, two)
	MainRouterState_voiceEvictRoom(&h.pm, &h.state, VIDEO_ROUTER_TEST_ROOM, VOICE_LEFT_ROOM_DELETED)
	ended(&h, two, VOICE_LEFT_ROOM_DELETED)
	// A disconnect: the departing session is sent nothing.
	videoRouterTestJoin(&h, clients[:2], b)
	videoRouterTestDiscard(&h, two)
	rejoin(&h, two)
	MainRouterState_voiceLeave(&h.pm, &h.state, 1, skipSelf = true)
	{
		drain := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			videoRouterTestCount(drain, 1, .ServerVideoStreamEnded) == 0 &&
			videoRouterTestStreamCount(drain, 2) == 0,
			"expected B told and the departing A sent nothing",
		)
	}
	// Taken over by the account's other device.
	rejoin(&h, two)
	videoRouterTestJoin(&h, clients[:2], &clients[2])
	{
		drain := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			videoRouterTestEnded(drain, 1) == VOICE_LEFT_JOINED_ON_OTHER_DEVICE &&
			videoRouterTestStreamCount(drain, 2) == 0,
			"expected the replaced session's stream ended",
		)
	}
	assert(
		h.state.video.stats.streamsEnded == 9,
		fmt.tprintf("expected every end counted, got %d", h.state.video.stats.streamsEnded),
	)
}

// Design 3: a stream's keyframe requests reach its sender at most once per 500 ms (one waits
// for the interval), and a viewer may ask four times a second.
@(test)
testVideoRouterKeyframeRequestsCoalesceAndLimit :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	two := clients[:2]
	videoRouterTestStartOK(&h, two, &clients[0])

	request := common.ClientVideoKeyframeRequestPayload {
		roomId = VIDEO_ROUTER_TEST_ROOM,
		userId = 11,
		kind   = .Camera,
	}
	for _ in 0 ..< 6 {
		videoRouterTestSend(&h, &clients[1], .ClientVideoKeyframeRequest, request)
	}
	// The sender asking for its own stream's keyframe is ignored.
	own := request
	videoRouterTestSend(&h, &clients[0], .ClientVideoKeyframeRequest, own)
	{
		drain := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			videoRouterTestCount(drain, 1, .ServerVideoKeyframeRequest) == 1,
			"expected one request forwarded",
		)
	}
	assert(
		h.state.video.stats.keyframeRequestsForwarded == 1 &&
		h.state.video.stats.keyframeRequestsDropped == 5,
		fmt.tprintf("expected 1 forwarded and 5 dropped, got %v", h.state.video.stats),
	)
	videoRouterTestAdvance(&h, 300 * time.Millisecond)
	MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
	videoRouterTestAdvance(&h, 300 * time.Millisecond)
	MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
	{
		drain := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			videoRouterTestCount(drain, 1, .ServerVideoKeyframeRequest) == 1,
			"expected the waiting request sent once the interval passed",
		)
	}
	// A new second: B may ask again.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	videoRouterTestSend(&h, &clients[1], .ClientVideoKeyframeRequest, request)
	drain := videoRouterTestDrain(&h, two)
	defer VideoRouterTestDrain_deinit(&drain)
	assert(
		videoRouterTestCount(drain, 1, .ServerVideoKeyframeRequest) == 1,
		"expected a request in the next second forwarded",
	)
}

// Design 4.4: receiver reports move a Full viewer's temporal layer, at most one report a second
// counts, and Low always means the base layer.
@(test)
testVideoRouterReceiverReportsChooseLayers :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	two := clients[:2]
	videoRouterTestStartOK(&h, two, &clients[0])
	videoRouterTestSend(
		&h,
		&clients[1],
		.ClientVideoSubscribe,
		common.ClientVideoSubscribePayload {
			roomId = VIDEO_ROUTER_TEST_ROOM,
			userId = 11,
			kind = .Camera,
			quality = .Full,
		},
	)
	videoRouterTestDiscard(&h, two)

	report :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		received, lost: int,
	) -> (
		layer: int,
		routes: int,
	) {
		videoRouterTestAdvance(h, time.Second)
		entries := make([dynamic]common.VideoReceiverReportEntry, 0, 1)
		defer delete(entries)
		append(
			&entries,
			common.VideoReceiverReportEntry {
				userId = 11,
				kind = .Camera,
				framesComplete = 30,
				fragmentsReceived = received,
				fragmentsLost = lost,
				bytes = 100_000,
				intervalMs = 1000,
			},
		)
		videoRouterTestSend(
			h,
			&clients[1],
			.ClientVideoReceiverReport,
			common.ClientVideoReceiverReportPayload {
				roomId = VIDEO_ROUTER_TEST_ROOM,
				entries = entries,
			},
		)
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		route, ok := videoRouterTestLastRoute(drain)
		layer = -1
		if ok {
			layer = int(route.viewers[0].maxTemporalLayer)
		}
		return layer, len(drain.videoRoutes)
	}
	b := &clients[1]
	layer, routes := report(&h, two, 80, 20) // 20% lost
	assert(routes == 0, "expected one report alone to change nothing")
	layer, routes = report(&h, two, 80, 20)
	assert(layer == 1 && routes == 1, fmt.tprintf("expected layer 1, got %d", layer))
	layer, routes = report(&h, two, 80, 20)
	assert(routes == 0, "expected the lower layer given a chance")
	layer, routes = report(&h, two, 80, 20)
	assert(layer == 0, fmt.tprintf("expected the base layer, got %d", layer))
	for _ in 0 ..< 3 {
		layer, routes = report(&h, two, 80, 20)
		assert(routes == 0, "expected no route when the layer is already the base")
	}
	// Three reports without loss push the lossy ones out, the first of them still counted with
	// two and the second with one (13% and 6%).
	for second in 1 ..= 7 {
		layer, routes = report(&h, two, 100, 0)
		if second < 7 {
			assert(routes == 0, fmt.tprintf("expected no change after %d good seconds", second))
		}
	}
	assert(layer == 1 && routes == 1, fmt.tprintf("expected layer 1 after 7 s, got %d", layer))
	for _ in 0 ..< 10 {
		layer, routes = report(&h, two, 92, 8)
		assert(routes == 0, "expected no change between 6% and 10%")
	}

	// A report sooner than 900 ms after the last one is ignored.
	videoRouterTestAdvance(&h, -500 * time.Millisecond)
	layer, routes = report(&h, two, 10, 10)
	assert(
		routes == 0 && h.state.video.stats.reportsIgnored == 1,
		"expected the early report ignored",
	)
	// Too many entries is a protocol error.
	entries := make(
		[dynamic]common.VideoReceiverReportEntry,
		common.VIDEO_RECEIVER_REPORT_ENTRIES_MAX + 1,
	)
	defer delete(entries)
	for &entry in entries {
		entry = {userId = 11, kind = .Camera, intervalMs = 1000}
	}
	videoRouterTestSend(
		&h,
		b,
		.ClientVideoReceiverReport,
		common.ClientVideoReceiverReportPayload{roomId = VIDEO_ROUTER_TEST_ROOM, entries = entries},
	)
	drain := videoRouterTestDrain(&h, two)
	defer VideoRouterTestDrain_deinit(&drain)
	assert(
		videoRouterTestCount(drain, 2, .ServerProtocolError) == 1,
		"expected an oversized report refused",
	)
}

// #223: the loss that chooses layers is the network's, before repairs. Video that is whole thanks
// to them still loses a layer over a bad link, while a few percent lost for good costs none, and
// neither does a second with bad luck at a steady 5 %.
@(test)
testVideoRouterFragmentLossChoosesLayers :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	two := clients[:2]
	videoRouterTestStartOK(&h, two, &clients[0])
	videoRouterTestSend(
		&h,
		&clients[1],
		.ClientVideoSubscribe,
		common.ClientVideoSubscribePayload {
			roomId = VIDEO_ROUTER_TEST_ROOM,
			userId = 11,
			kind = .Camera,
			quality = .Full,
		},
	)
	videoRouterTestDiscard(&h, two)

	report :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		entry: common.VideoReceiverReportEntry,
	) -> (
		layer: u8,
		lossPercent: int,
		refused: bool,
	) {
		videoRouterTestAdvance(h, time.Second)
		entry := entry
		entry.userId = 11
		entry.intervalMs = 1000
		payload := common.ClientVideoReceiverReportPayload {
			roomId = VIDEO_ROUTER_TEST_ROOM,
		}
		defer common.ClientVideoReceiverReportPayload_deinit(&payload)
		append(&payload.entries, entry)
		videoRouterTestSend(h, &clients[1], .ClientVideoReceiverReport, payload)
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		viewer := h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0].viewers[0]
		return viewer.maxLayer,
			viewer.lossPercent,
			videoRouterTestCount(drain, 2, .ServerProtocolError) == 1
	}
	// Every frame was decoded, but only thanks to repairs: 5 % lost keeps the layer.
	repaired := common.VideoReceiverReportEntry {
		framesComplete    = 30,
		fragmentsReceived = 171,
		fragmentsLost     = 9,
	}
	layer, loss, _ := report(&h, two, repaired)
	assert(layer == 2 && loss == 5, fmt.tprintf("expected layer 2 at 5 %%, got %d %d", layer, loss))
	_, _, _ = report(&h, two, repaired)
	repaired.fragmentsReceived = 158
	repaired.fragmentsLost = 22
	layer, loss, _ = report(&h, two, repaired)
	assert(layer == 2 && loss == 7, fmt.tprintf("expected one bad second borne, got %d", layer))
	// Another worse one lowers it, although no frame was lost.
	repaired.fragmentsReceived = 144
	repaired.fragmentsLost = 36
	layer, loss, _ = report(&h, two, repaired)
	assert(layer == 1 && loss == 12, fmt.tprintf("expected layer 1, got %d (%d)", layer, loss))
	// 8 % brings nothing back, however many frames are whole; 4 % does.
	repaired.fragmentsReceived = 166
	repaired.fragmentsLost = 14
	for _ in 0 ..< 7 {
		layer, _, _ = report(&h, two, repaired)
	}
	assert(layer == 1, fmt.tprintf("expected the layer held at 8 %%, got %d", layer))
	repaired.fragmentsReceived = 173
	repaired.fragmentsLost = 7
	for _ in 0 ..< 7 {
		layer, loss, _ = report(&h, two, repaired)
	}
	assert(layer == 2 && loss == 3, fmt.tprintf("expected the layer back, got %d", layer))
	// Frames lost for good, a top layer's on a long round trip, are no reason to stop sending
	// the ones that arrive.
	few := common.VideoReceiverReportEntry {
		framesComplete    = 25,
		framesLost        = 5,
		fragmentsReceived = 175,
		fragmentsLost     = 5,
	}
	for _ in 0 ..< 4 {
		layer, _, _ = report(&h, two, few)
	}
	assert(layer == 2, "expected frames lost to change no layer")
	// Seconds in which nothing at all arrived but gaps.
	for _ in 0 ..< 8 {
		layer, loss, _ = report(&h, two, {fragmentsLost = 30})
	}
	assert(layer == 0 && loss == 100, fmt.tprintf("expected the base layer, got %d", layer))
	// Counts nobody can have.
	bad := [?]common.VideoReceiverReportEntry {
		{framesComplete = 30, fragmentsLost = -1},
		{framesComplete = 30, fragmentsReceived = -1},
		{framesComplete = 30, fragmentsLost = max(int)},
		{framesComplete = max(int)},
	}
	for entry in bad {
		refused: bool
		_, loss, refused = report(&h, two, entry)
		assert(refused && loss == 100, fmt.tprintf("expected %v refused", entry))
	}
	// A viewer that looks away and back starts over: it is not held to the loss of a link it may
	// have left, which would also keep room for its repairs in the budget.
	for quality in ([?]common.VideoQuality{.Paused, .Full}) {
		videoRouterTestSend(
			&h,
			&clients[1],
			.ClientVideoSubscribe,
			common.ClientVideoSubscribePayload {
				roomId = VIDEO_ROUTER_TEST_ROOM,
				userId = 11,
				kind = .Camera,
				quality = quality,
			},
		)
		videoRouterTestDiscard(&h, two)
	}
	viewer := h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0].viewers[0]
	assert(
		viewer.quality == .Full && viewer.maxLayer == 2 && viewer.lossPercent == 0,
		fmt.tprintf("expected the viewer to start over, got %v", viewer),
	)
}

// #223: the allocator leaves room in the budget for the repairs a lossy viewer needs, so the
// relay, which never sends repairs over it, can send them; the relay hears the budget with every
// route, and a changed one at once.
@(test)
testVideoRouterBudgetsForRepairs :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	settings := h.state.video.settings
	settings.maxTotalKbps = 3000
	h.state.video.settings = settings
	videoRouterTestStart(&h, &clients[0])
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		route, ok := videoRouterTestLastRoute(drain)
		assert(
			ok && route.maxTotalKbps == 3000,
			fmt.tprintf("expected the budget in the route, got %d", route.maxTotalKbps),
		)
	}
	allocate :: proc(h: ^RouterTestHarness, clients: []RouterVoiceTestClient) -> int {
		videoRouterTestAdvance(h, time.Second)
		MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
		videoRouterTestDiscard(h, clients)
		return h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0].targetKbps
	}
	stream := &h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0]
	target := allocate(&h, clients[:])
	assert(target == 1500, fmt.tprintf("expected two copies of 1500 to fit, got %d", target))
	// One viewer at 20 % loss needs 1.25 copies: 3000 / 2.25.
	stream.viewers[0].lossPercent = 20
	target = allocate(&h, clients[:])
	assert(target == 1333, fmt.tprintf("expected 1333, got %d", target))
	load := MainRouterState_videoLoad(&h.state)
	assert(
		load.allocatedKbps <= 3000 && load.allocatedKbps > 2990 && load.demandKbps == 3375,
		fmt.tprintf("expected the repairs in the admin's load, got %v", load),
	)
	// Nobody takes more than twice its share by reporting more.
	stream.viewers[0].lossPercent = 100
	target = allocate(&h, clients[:])
	assert(target == 1000, fmt.tprintf("expected the plan capped at 50 %%, got %d", target))
	// Without a budget nothing is scaled.
	videoRouterTestAdvance(&h, time.Second)
	settings.maxTotalKbps = 0
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		route, ok := videoRouterTestLastRoute(drain)
		assert(ok && route.maxTotalKbps == 0, "expected the relay to hear of no budget")
	}
	// A budget that changes no target reaches the relay too.
	videoRouterTestAdvance(&h, time.Second)
	settings.maxTotalKbps = 90_000
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	drain := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&drain)
	route, ok := videoRouterTestLastRoute(drain)
	assert(ok && route.maxTotalKbps == 90_000, "expected the relay to hear the new budget")
}

// #232: the sender hears what the relay dropped, as totals of this run, at most once a second and
// only when a count rose.
@(test)
testVideoRouterTellsTheSenderOfDrops :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	two := clients[:2]
	videoRouterTestStartOK(&h, two, &clients[0])
	stream := &h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0]
	slot := &videoRelayPublishedStreams[stream.statsSlot]
	defer slot^ = {}
	counters := VideoRelayStreamCounters {
		generation = stream.statsGeneration,
	}
	// One second with these counters published; the drops the sender hears, if any.
	second :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		slot: ^VideoRelayStreamCounters,
		counters: ^VideoRelayStreamCounters,
	) -> (
		payload: common.ServerVideoDropsPayload,
		count: int,
	) {
		counters.fragmentsIn += 100
		VideoRelayStreamCounters_publish(slot, counters^)
		videoRouterTestAdvance(h, time.Second)
		MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		count = videoRouterTestCount(drain, 1, .ServerVideoDrops)
		assert(
			videoRouterTestCount(drain, 2, .ServerVideoDrops) == 0,
			"expected only the sender to hear of drops",
		)
		if count > 0 {
			assert(
				videoRouterTestDecode(drain, 1, .ServerVideoDrops, &payload),
				"expected ServerVideoDrops to decode",
			)
		}
		return
	}
	_, count := second(&h, two, slot, &counters)
	assert(count == 0, "expected silence while nothing is dropped")

	counters.streamDrops[.StreamRateLimited] = 5
	counters.sessionDrops[.RateLimited] = 40
	counters.sessionDrops[.ByteLimited] = 2
	payload: common.ServerVideoDropsPayload
	payload, count = second(&h, two, slot, &counters)
	defer common.ServerVideoDropsPayload_deinit(&payload)
	assert(
		count == 1 &&
		common.videoDropsPayloadIsValid(payload) &&
		payload.roomId == VIDEO_ROUTER_TEST_ROOM &&
		payload.kind == .Camera &&
		payload.streamSessionId == stream.streamSessionID &&
		len(payload.streamDrops) == 1 &&
		payload.streamDrops[0] == {.StreamRateLimited, 5} &&
		len(payload.sessionDrops) == 2 &&
		payload.sessionDrops[0] == {.RateLimited, 40} &&
		payload.sessionDrops[1] == {.ByteLimited, 2},
		fmt.tprintf("expected the drops by reason, got %v", payload),
	)
	_, count = second(&h, two, slot, &counters)
	assert(count == 0, "expected nothing said twice")
	counters.sessionDrops[.RateLimited] = 41
	next: common.ServerVideoDropsPayload
	next, count = second(&h, two, slot, &counters)
	defer common.ServerVideoDropsPayload_deinit(&next)
	assert(
		count == 1 && next.sessionDrops[0] == {.RateLimited, 41} && len(next.streamDrops) == 1,
		fmt.tprintf("expected totals, not differences, got %v", next),
	)
	assert(h.state.video.stats.dropReportsSent == 2, "expected two messages counted")
}

// Design 4.3 step 3: streams with viewers are scaled by one factor to fit the budget, never
// below their floors; a stream nobody watches is paused.
@(test)
testVideoRouterAllocatorScalesToTheBudget :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	h.state.video.settings.maxTotalKbps = 3000

	// A's camera to B and C at 1500 is exactly the budget.
	videoRouterTestStartOK(&h, clients[:], &clients[0])
	assert(
		h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0].targetKbps == 1500,
		"expected one camera at its cap",
	)
	// B's camera doubles egress: both at 750.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	videoRouterTestStart(&h, &clients[1])
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		bitrateA, okA := videoRouterTestBitrate(drain, 1)
		bitrateB, okB := videoRouterTestBitrate(drain, 2)
		assert(
			okA && okB && bitrateA.targetKbps == 750 && bitrateB.targetKbps == 750,
			fmt.tprintf("expected both scaled to 750, got %v and %v", bitrateA, bitrateB),
		)
		route, _ := videoRouterTestLastRoute(drain)
		assert(
			route.streams[0].maxBytesPerSecond == 750 * 1000 / 8 * 3 / 2,
			"expected the relay's byte cap to follow the target",
		)
	}
	// A budget below the floors: both at 150.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	settings := h.state.video.settings
	settings.maxTotalKbps = 400
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		bitrateA, _ := videoRouterTestBitrate(drain, 1)
		bitrateB, _ := videoRouterTestBitrate(drain, 2)
		assert(
			bitrateA.targetKbps == common.VIDEO_CAMERA_MIN_KBPS &&
			bitrateB.targetKbps == common.VIDEO_CAMERA_MIN_KBPS,
			fmt.tprintf("expected both at the floor, got %v and %v", bitrateA, bitrateB),
		)
	}
	// 1000 kbps for four forwarded copies: both at 250, above the floor.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	settings.maxTotalKbps = 1000
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	videoRouterTestDiscard(&h, clients[:])
	room := h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM]
	assert(
		room.streams[0].targetKbps == 250 && room.streams[1].targetKbps == 250,
		fmt.tprintf(
			"expected both at 250, got %d and %d",
			room.streams[0].targetKbps,
			room.streams[1].targetKbps,
		),
	)
	// #238: scaling that lowers a target by less than 10% reaches the senders too, or together
	// they would exceed the budget; a rise that small is still held back.
	expectTargets :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		settings: common.VideoSettings,
		target: int,
		sent: bool,
	) {
		videoRouterTestAdvance(h, 600 * time.Millisecond)
		MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		for peerID in u32(1) ..= 2 {
			bitrate, ok := videoRouterTestBitrate(drain, peerID)
			assert(
				ok == sent && (!sent || bitrate.targetKbps == target),
				fmt.tprintf(
					"peer %d: expected target %d sent %v, got %v (%v)",
					peerID,
					target,
					sent,
					bitrate,
					ok,
				),
			)
		}
		for stream in h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams {
			assert(
				stream.targetKbps == target,
				fmt.tprintf("expected the target %d, got %d", target, stream.targetKbps),
			)
		}
		if route, routeOK := videoRouterTestLastRoute(drain); sent {
			assert(
				routeOK && route.streams[0].maxBytesPerSecond == target * 1000 / 8 * 3 / 2,
				"expected the relay's byte cap to follow a small cut",
			)
		}
	}
	settings.maxTotalKbps = 6000
	expectTargets(&h, clients[:], settings, 1500, sent = true)
	settings.maxTotalKbps = 5600 // -6.7%
	expectTargets(&h, clients[:], settings, 1400, sent = true)
	settings.maxTotalKbps = 5800 // +3.6%
	expectTargets(&h, clients[:], settings, 1450, sent = false)
	settings.maxTotalKbps = 5592 // 1398, 0.1% below what the senders were told
	expectTargets(&h, clients[:], settings, 1398, sent = true)
	// Nobody watching A: paused.
	for index in 1 ..= 2 {
		videoRouterTestAdvance(&h, 600 * time.Millisecond)
		videoRouterTestSend(
			&h,
			&clients[index],
			.ClientVideoSubscribe,
			common.ClientVideoSubscribePayload {
				roomId = VIDEO_ROUTER_TEST_ROOM,
				userId = 11,
				kind = .Camera,
				quality = .Off,
			},
		)
	}
	drain := videoRouterTestDrain(&h, clients[:])
	defer VideoRouterTestDrain_deinit(&drain)
	bitrate, _ := videoRouterTestBitrate(drain, 1)
	assert(bitrate.paused, fmt.tprintf("expected A paused without viewers, got %v", bitrate))
}

// Design 4.3 steps 2 and 5: the relay's loss counters move a stream's ceiling, and without the
// budget's scaling a sender hears only changes of more than 10%, at most twice a second.
@(test)
testVideoRouterLossCeilingAndHysteresis :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	two := clients[:2]
	videoRouterTestStartOK(&h, two, &clients[0])
	stream := &h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0]
	slot := &videoRelayPublishedStreams[stream.statsSlot]
	defer slot^ = {}

	counters := VideoRelayStreamCounters {
		generation = stream.statsGeneration,
	}
	second :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		slot: ^VideoRelayStreamCounters,
		counters: ^VideoRelayStreamCounters,
		received, lost: u64,
	) -> (
		common.ServerVideoBitratePayload,
		bool,
	) {
		counters.fragmentsIn += received
		counters.fragmentsLost += lost
		VideoRelayStreamCounters_publish(slot, counters^)
		videoRouterTestAdvance(h, time.Second)
		MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
		drain := videoRouterTestDrain(h, clients)
		defer VideoRouterTestDrain_deinit(&drain)
		return videoRouterTestBitrate(drain, 1)
	}
	_, sent := second(&h, two, slot, &counters, 1000, 0)
	assert(!sent, "expected nothing for a clean second")
	// 150 of 2050 fragments lost over two seconds is over 5%: the ceiling falls by 15%.
	bitrate, sentNow := second(&h, two, slot, &counters, 900, 150)
	assert(
		sentNow && bitrate.targetKbps == 1275,
		fmt.tprintf("expected 1500 * 0.85, got %v", bitrate),
	)
	// Five clean seconds raise it 5%, a change too small to send (hysteresis).
	for _ in 0 ..< 5 {
		_, sent = second(&h, two, slot, &counters, 1000, 0)
		assert(!sent, "expected a 5% rise held back")
	}
	stream = &h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0]
	assert(
		stream.ceilingKbps == 1338 && stream.targetKbps == 1338 && stream.sentTargetKbps == 1275,
		fmt.tprintf("expected the ceiling raised to 1338, got %v", stream.ceilingKbps),
	)
	// A lower cap reaches the sender at once; a second change within 500 ms waits.
	settings := h.state.video.settings
	settings.camera.maxKbps = 1000
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	settings.camera.maxKbps = 500
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	{
		drain := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&drain)
		bitrate, _ = videoRouterTestBitrate(drain, 1)
		assert(
			videoRouterTestCount(drain, 1, .ServerVideoBitrate) == 1 && bitrate.targetKbps == 1000,
			fmt.tprintf("expected only the first cap sent, got %v", bitrate),
		)
	}
	videoRouterTestAdvance(&h, 500 * time.Millisecond)
	MainRouterState_videoTick(&h.pm, &h.state, MainRouterState_videoNow(&h.state))
	drain := videoRouterTestDrain(&h, two)
	defer VideoRouterTestDrain_deinit(&drain)
	bitrate, _ = videoRouterTestBitrate(drain, 1)
	assert(bitrate.targetKbps == 500, fmt.tprintf("expected the held cap sent, got %v", bitrate))
	// The cap raised again brings back the loss ceiling at once, not 5% per five seconds (#212).
	videoRouterTestAdvance(&h, 500 * time.Millisecond)
	settings.camera.maxKbps = 1500
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	{
		raised := videoRouterTestDrain(&h, two)
		defer VideoRouterTestDrain_deinit(&raised)
		bitrate, _ = videoRouterTestBitrate(raised, 1)
		assert(
			bitrate.targetKbps == 1338,
			fmt.tprintf("expected the loss ceiling 1338 back at once, got %v", bitrate),
		)
	}
	// Loss under a lower cap falls from what the stream may send, not from the ceiling above it.
	videoRouterTestAdvance(&h, 500 * time.Millisecond)
	settings.camera.maxKbps = 800
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	_, _ = second(&h, two, slot, &counters, 1000, 0)
	bitrate, sentNow = second(&h, two, slot, &counters, 900, 150)
	stream = &h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0]
	assert(
		stream.ceilingKbps == 680 && sentNow && bitrate.targetKbps == 680,
		fmt.tprintf("expected 800 * 0.85 under the cap, got %d (%v)", stream.ceilingKbps, bitrate),
	)
}

// ClientAdminSetVideoSettings: the shape checked by the router, the admin by the statement, then
// the result to the admin and the settings to everyone; the startup load; ServerAuthSuccess.
@(test)
testVideoRouterAdminSettings :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [4]RouterVoiceTestClient {
		{peerID = 1, userID = 11},
		{peerID = 2, userID = 12},
		{peerID = 3, userID = 13},
		{peerID = 4, userID = 14},
	}
	defer routerVoiceTestDisconnectAll(clients[:])
	routerVoiceTestConnect(&h, clients[:3])
	admin := &clients[0]

	bad := common.VIDEO_SETTINGS_DEFAULT
	bad.camera.maxFps = 61
	videoRouterTestSend(
		&h,
		admin,
		.ClientAdminSetVideoSettings,
		common.ClientAdminSetVideoSettingsPayload{settings = bad},
	)
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		refusal: common.ProtocolErrorResponse
		assert(
			videoRouterTestDecode(drain, 1, .ServerProtocolError, &refusal),
			"expected out-of-range settings refused",
		)
		defer delete(refusal.message)
		assert(refusal.message == VIDEO_SETTINGS_INVALID_MESSAGE, "expected the settings message")
	}

	wanted := common.VIDEO_SETTINGS_DEFAULT
	wanted.screenEnabled = false
	wanted.maxStreamsPerRoom = 4
	answer :: proc(
		h: ^RouterTestHarness,
		expected: common.VideoSettings,
		result: common.DatabaseVideoSettingsResult,
	) {
		query := routerPollDatabaseQuery(h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabaseVideoSettingsRequest)
		assert(
			ok && request.set && request.actorUserId == 11 && request.settings == expected,
			fmt.tprintf("expected the admin's settings in the statement, got %v", query.request),
		)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse{success = true, result = result},
		)
	}
	payload := common.ClientAdminSetVideoSettingsPayload {
		settings = wanted,
	}
	videoRouterTestSend(&h, admin, .ClientAdminSetVideoSettings, payload)
	answer(&h, wanted, {allowed = false})
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		refusal: common.ProtocolErrorResponse
		refused := videoRouterTestDecode(drain, 1, .ServerProtocolError, &refusal)
		assert(refused, "expected a refusal")
		defer delete(refusal.message)
		assert(refusal.message == "Admin permission required", "expected the admin refusal")
		assert(h.state.video.settings == common.VIDEO_SETTINGS_DEFAULT, "expected nothing changed")
	}
	videoRouterTestSend(&h, admin, .ClientAdminSetVideoSettings, payload)
	answer(&h, wanted, {allowed = true, changed = true, found = true, settings = wanted})
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		result: common.ServerAdminActionResultPayload
		assert(
			videoRouterTestDecode(drain, 1, .ServerAdminActionResult, &result),
			"expected the admin's result",
		)
		defer common.ServerAdminActionResultPayload_deinit(&result)
		assert(result.action == .SetVideoSettings, "expected SetVideoSettings")
		for peerID in u32(1) ..= 3 {
			announced: common.ServerVideoSettingsPayload
			assert(
				videoRouterTestDecode(drain, peerID, .ServerVideoSettings, &announced) &&
				announced.settings == wanted,
				fmt.tprintf("expected peer %d told the new settings", peerID),
			)
		}
	}
	assert(h.state.video.settings == wanted, "expected the router to keep the new settings")
	// The next sign-in carries them (routerCompleteHandshake checks ServerAuthSuccess.video).
	h.state.connectedPeers[4] = true
	clients[3].transport = routerCompleteHandshake(&h, 4, 14, "video-late")
	videoRouterTestDiscard(&h, clients[:])

	// Kept settings tell nobody but the admin.
	videoRouterTestSend(&h, admin, .ClientAdminSetVideoSettings, payload)
	answer(&h, wanted, {allowed = true, changed = false, found = true, settings = wanted})
	{
		drain := videoRouterTestDrain(&h, clients[:])
		defer VideoRouterTestDrain_deinit(&drain)
		assert(
			len(drain.packets) == 1 &&
			drain.packets[0].packet.messageType == .ServerAdminActionResult,
			"expected only the admin's result for an unchanged row",
		)
	}

	// The startup load: a stored row replaces the defaults, a missing one keeps them.
	h.state.video.settings = common.VIDEO_SETTINGS_DEFAULT
	MainRouterState_handleLoadVideoSettingsResult(
		&h.pm,
		&h.state,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseVideoSettingsResult {
				allowed = true,
				found = true,
				settings = wanted,
			},
		},
	)
	assert(
		h.state.video.settings == wanted && h.state.video.settingsLoaded,
		"expected the stored settings loaded",
	)
	h.state.video.settings = common.VIDEO_SETTINGS_DEFAULT
	MainRouterState_handleLoadVideoSettingsResult(
		&h.pm,
		&h.state,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseVideoSettingsResult{allowed = true, found = false},
		},
	)
	assert(h.state.video.settings == common.VIDEO_SETTINGS_DEFAULT, "expected the defaults kept")
}

// A channel 3 datagram that reaches the router anyway is counted and dropped quietly.
@(test)
testVideoRouterCountsStrayVideoDatagrams :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clientTransport := routerCompleteHandshake(&h, 1)
	defer common.TransportState_deinit(&clientTransport)
	datagram := make([]u8, 40)
	defer delete(datagram)
	datagram[0] = common.VIDEO_DATAGRAM_KIND_FRAGMENT
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = 1, channel = .Video, data = datagram},
	)
	routerTestExpectNoNetworkMessage(&h, "expected a channel 3 datagram to be dropped quietly")
	session, ok := MainRouterState_getPeerSession(&h.state, 1)
	assert(ok && session.isAuthenticated, "expected the session to stay up")
	assert(h.state.unexpectedVideoDatagrams == 1, "expected the stray datagram counted")
}

// The network drain hands a video route to its handler and frees it.
@(test)
testNetworkDrainHandsVideoRoutesToTheRelay :: proc(t: ^testing.T) {
	_ = t
	mainFd, networkFd := networkTestInitNetworkIPC("video_route_drain_test_network")
	defer networkTestResetIPCState()
	_ = mainFd
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)

	route := NetworkVideoRoute {
		roomId  = 3,
		members = make([]u32, 1),
		streams = make([]NetworkVideoRouteStream, 1),
	}
	route.members[0] = 1
	route.streams[0] = videoRelayTestStream(1, 101)
	mainCtx := IPC_Server_Context{}
	IPC_Server_send(&mainCtx, networkFd, route)
	assert(IPC__route_to(.Main, route) == .Network, "expected the route to go to the network")
	handlers := NetworkIPCHandlers {
		userData = &relay,
		videoRoute = proc(userData: rawptr, msg: NetworkVideoRoute) {
			VideoRelay_applyRoute(cast(^VideoRelay)userData, msg)
		},
	}
	result := networkDrainIPC(networkFd, handlers)
	assert(result.processed == 1, fmt.tprintf("expected one command, got %v", result))
	room, ok := relay.rooms[3]
	assert(ok && len(room.streams) == 1 && relay.peers[1].roomId == 3, "expected the route applied")
}

// A network service restart drops every stream without a message, frees the slots and keeps
// the settings, and the next stream takes a new generation, so it never reads the old relay's
// counters as its own.
@(test)
testVideoRouterResetKeepsSettingsAndGenerations :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:2])
	videoRouterTestStartOK(&h, clients[:2], &clients[0])
	generation := h.state.video.rooms[VIDEO_ROUTER_TEST_ROOM].streams[0].statsGeneration
	h.state.video.settings.maxStreamsPerRoom = 3
	h.state.video.settingsLoaded = true

	MainRouterState_voiceReset(&h.pm, &h.state)
	videoRouterTestDiscard(&h, clients[:2])
	assert(
		len(h.state.video.rooms) == 0 &&
		videoRouterTestUsedSlots(&h) == 0 &&
		h.state.video.settings.maxStreamsPerRoom == 3 &&
		h.state.video.settingsLoaded &&
		h.state.video.nextGeneration > generation,
		"expected the streams gone and the settings and generations kept",
	)
}

// Asks for the video load as client and returns the answer, or the refusal's message.
@(private = "file")
videoRouterTestLoad :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	client: ^RouterVoiceTestClient,
) -> (
	load: common.VideoLoad,
	answered: bool,
	refusal: string,
) {
	videoRouterTestSend(h, client, .ClientAdminVideoLoad, common.ClientAdminVideoLoadPayload{})
	drain := videoRouterTestDrain(h, clients)
	defer VideoRouterTestDrain_deinit(&drain)
	payload: common.ServerAdminVideoLoadPayload
	if videoRouterTestDecode(drain, client.peerID, .ServerAdminVideoLoad, &payload) {
		return payload.load, true, ""
	}
	failure: common.ProtocolErrorResponse
	if videoRouterTestDecode(drain, client.peerID, .ServerProtocolError, &failure) {
		refusal = fmt.tprintf("%s", failure.message)
		delete(failure.message)
	}
	return {}, false, refusal
}

// Protocol 37 (#237): ClientAdminVideoLoad answers admins only, with the streams, the viewers,
// the allocator's egress before and after the budget, and the relay's measured egress.
@(test)
testVideoRouterAdminVideoLoad :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := videoRouterTestClients()
	defer routerVoiceTestDisconnectAll(clients[:])
	videoRouterTestSetup(&h, clients[:])
	h.state.video.settings.maxTotalKbps = 3000
	admin := &clients[0]
	if session, ok := &h.state.peerSessions[admin.peerID]; ok {
		session.permissions = common.SERVER_PERMISSIONS_ALL
	}
	// Every permission a role other than admin may hold is still not enough.
	if session, ok := &h.state.peerSessions[clients[1].peerID]; ok {
		session.permissions = common.SERVER_PERMISSIONS_ASSIGNABLE
	}

	{
		_, answered, refusal := videoRouterTestLoad(&h, clients[:], &clients[1])
		assert(
			!answered && refusal == "Admin permission required",
			fmt.tprintf("expected a non-admin refused, got %v %q", answered, refusal),
		)
	}
	{
		load, answered, _ := videoRouterTestLoad(&h, clients[:], admin)
		assert(
			answered && load == common.VideoLoad{maxTotalKbps = 3000},
			fmt.tprintf("expected an idle load against the budget, got %v", load),
		)
	}

	// A's camera to B and C at its 1500 cap: exactly the budget, nothing scaled.
	videoRouterTestStartOK(&h, clients[:], &clients[0])
	{
		load, _, _ := videoRouterTestLoad(&h, clients[:], admin)
		expected := common.VideoLoad {
			rooms         = 1,
			cameraStreams = 1,
			viewers       = 2,
			maxTotalKbps  = 3000,
			demandKbps    = 3000,
			allocatedKbps = 3000,
		}
		assert(load == expected, fmt.tprintf("expected %v, got %v", expected, load))
		assert(common.videoLoadIsValid(load), "expected the load to be valid")
	}

	// B's camera doubles the demand: both scaled to 750, neither at its floor.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	videoRouterTestStartOK(&h, clients[:], &clients[1])
	// B's screen nobody watches yet: paused, outside the egress.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	videoRouterTestStartOK(&h, clients[:], &clients[1], .Screen)
	{
		load, _, _ := videoRouterTestLoad(&h, clients[:], admin)
		expected := common.VideoLoad {
			rooms         = 1,
			cameraStreams = 2,
			screenStreams = 1,
			pausedStreams = 1,
			viewers       = 4,
			maxTotalKbps  = 3000,
			demandKbps    = 6000,
			allocatedKbps = 3000,
			scaledStreams = 2,
		}
		assert(load == expected, fmt.tprintf("expected %v, got %v", expected, load))
		assert(common.videoLoadIsValid(load), "expected the load to be valid")
	}

	// A budget below the floors: both cameras held at theirs.
	videoRouterTestAdvance(&h, 600 * time.Millisecond)
	settings := h.state.video.settings
	settings.maxTotalKbps = 400
	MainRouterState_videoApplySettings(&h.pm, &h.state, settings)
	videoRouterTestDiscard(&h, clients[:])
	{
		load, _, _ := videoRouterTestLoad(&h, clients[:], admin)
		assert(
			load.scaledStreams == 2 &&
			load.floorStreams == 2 &&
			load.maxTotalKbps == 400 &&
			load.allocatedKbps == 4 * common.VIDEO_CAMERA_MIN_KBPS,
			fmt.tprintf("expected both cameras at their floors, got %v", load),
		)
		assert(common.videoLoadIsValid(load), "expected the load to be valid")
	}

	// The relay's egress: the first reading is the baseline, then bytes a second, and a counter
	// that went back (a new relay) starts again.
	now := h.state.video.clockOverride
	MainRouterState_videoMeasureEgress(&h.state, 1_000_000, now)
	assert(h.state.video.measuredKbps == 0, "expected the first measurement to be a baseline")
	now._nsec += i64(time.Second)
	MainRouterState_videoMeasureEgress(&h.state, 1_250_000, now)
	{
		load, _, _ := videoRouterTestLoad(&h, clients[:], admin)
		assert(
			load.measuredKbps == 2000,
			fmt.tprintf("expected 250000 bytes in a second as 2000 kbps, got %v", load),
		)
	}
	now._nsec += i64(2 * time.Second)
	MainRouterState_videoMeasureEgress(&h.state, 1_750_000, now)
	assert(
		h.state.video.measuredKbps == 2000,
		fmt.tprintf("expected the rate over two seconds, got %d", h.state.video.measuredKbps),
	)
	now._nsec += i64(time.Second)
	MainRouterState_videoMeasureEgress(&h.state, 10, now)
	assert(h.state.video.measuredKbps == 0, "expected a counter that went back to restart")
}
