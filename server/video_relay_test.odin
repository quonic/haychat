package server

import "../common"
import "core:fmt"
import "core:testing"
import "core:time"

// VideoRelay tests (protocol 36, video design 5.2). The relay's send and clock are injected, so
// these run without ENet: the sink records every datagram the relay hands out and the clock moves
// only when a test says so. Each test peer gets real video keys from a real handshake key
// schedule, and a test opens what a viewer got with that viewer's own client receive state, as a
// client would. The scripted senders here stand in for the client's video engine (V-D).

VideoRelayTestSent :: struct {
	peerId: u32,
	length: int,
	data:   [common.VIDEO_DATAGRAM_MAX_SIZE]u8,
}

VideoRelayTestSink :: struct {
	sent:      [dynamic]VideoRelayTestSent,
	nowNanos:  i64,
	failSends: bool,
	// The benchmark counts instead of copying.
	countOnly: bool,
	count:     int,
}

videoRelayTestSend :: proc(userData: rawptr, peerId: u32, datagram: []u8) -> bool {
	sink := cast(^VideoRelayTestSink)userData
	if sink.failSends {
		return false
	}
	if sink.countOnly {
		sink.count += 1
		return true
	}
	entry := VideoRelayTestSent {
		peerId = peerId,
		length = len(datagram),
	}
	copy(entry.data[:], datagram)
	append(&sink.sent, entry)
	return true
}

videoRelayTestClock :: proc(userData: rawptr) -> i64 {
	sink := cast(^VideoRelayTestSink)userData
	return sink.nowNanos
}

// The client side of one relay peer.
VideoRelayTestClient :: struct {
	peerId:    u32,
	userId:    int,
	sessionID: common.SessionID,
	transport: common.TransportState,
}

VideoRelayTestClient_deinit :: proc(client: ^VideoRelayTestClient) {
	common.TransportState_deinit(&client.transport)
}

videoRelayTestInit :: proc(
	relay: ^VideoRelay,
	sink: ^VideoRelayTestSink,
	maxPacketsPerSecond := 100_000,
	maxKbpsPerSession := 1_000_000,
) {
	VideoRelay_init(
		relay,
		VideoRelayConfig {
			maxPacketsPerSecond = maxPacketsPerSecond,
			maxKbpsPerSession = maxKbpsPerSession,
		},
		videoRelayTestSend,
		videoRelayTestClock,
		sink,
	)
}

videoRelayTestDeinit :: proc(relay: ^VideoRelay, sink: ^VideoRelayTestSink) {
	VideoRelay_deinit(relay)
	delete(sink.sent)
}

// Derives a matching server and client key set, hands the server's video halves to the relay as
// the router would, and returns the client side.
videoRelayTestOpenPeer :: proc(
	relay: ^VideoRelay,
	peerId: u32,
	userId: int,
) -> VideoRelayTestClient {
	sessionID, sessionOK := common.generateSessionID()
	assert(sessionOK, "expected a session ID")
	sharedSecret: common.SharedSecretBytes
	transcriptHash: common.FingerprintBytes
	assert(common.generateRandomBytes(sharedSecret[:]), "expected a shared secret")
	assert(common.generateRandomBytes(transcriptHash[:]), "expected a transcript hash")
	serverKeys := common.deriveDirectionalTransportKeys(
		.Server,
		sessionID,
		{},
		sharedSecret,
		transcriptHash,
	)
	clientKeys := common.deriveDirectionalTransportKeys(
		.Client,
		sessionID,
		{},
		sharedSecret,
		transcriptHash,
	)
	defer common.DirectionalTransportKeys_wipe(&serverKeys)
	defer common.DirectionalTransportKeys_wipe(&clientKeys)

	server := common.TransportState_init(.Server)
	common.TransportState_activate(&server, sessionID, serverKeys, .Trusted)
	defer common.TransportState_deinit(&server)
	client := VideoRelayTestClient {
		peerId    = peerId,
		userId    = userId,
		sessionID = sessionID,
		transport = common.TransportState_init(.Client),
	}
	common.TransportState_activate(&client.transport, sessionID, clientKeys, .Trusted)

	send, receive := common.TransportState_takeVideoState(&server)
	msg := NetworkVideoSessionOpen {
		peerId    = peerId,
		userId    = userId,
		sessionID = sessionID,
		send      = send,
		receive   = receive,
	}
	common.ChannelSendState_wipe(&send)
	common.VideoReceiveState_wipe(&receive)
	VideoRelay_openSession(relay, &msg)
	return client
}

VIDEO_RELAY_TEST_ROOM :: 7
VIDEO_RELAY_TEST_SESSION_A := common.VideoStreamSessionID{1 = 0xA1}
VIDEO_RELAY_TEST_SESSION_B := common.VideoStreamSessionID{1 = 0xB2}

VideoRelayTestFrame :: struct {
	frame:    u32,
	index:    u16,
	count:    u16,
	flags:    u8,
	layer:    u8,
	kind:     common.VideoStreamKind,
	codec:    common.VideoCodec,
	roomId:   u32,
	// The payload's first byte and length (default 0x55 and 100 bytes).
	first:    u8,
	length:   int,
}

// Seals one ClientVideoFragment as client would send it, into dst; returns the datagram.
videoRelayTestSeal :: proc(
	client: ^VideoRelayTestClient,
	spec: VideoRelayTestFrame,
	dst: []u8,
) -> []u8 {
	payload: [common.VIDEO_FRAGMENT_PAYLOAD_MAX]u8
	length := spec.length if spec.length > 0 else 100
	for index in 0 ..< length {
		payload[index] = u8(index)
	}
	payload[0] = spec.first if spec.first != 0 else 0x55
	plaintext: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	n, ok := common.encodeClientVideoFragment(
		common.ClientVideoFragment {
			roomId = spec.roomId if spec.roomId != 0 else VIDEO_RELAY_TEST_ROOM,
			kind = spec.kind,
			flags = spec.flags,
			layer = spec.layer,
			codec = spec.codec if spec.codec != common.VideoCodec(0) else .VP9,
			frameNumber = spec.frame,
			fragmentIndex = spec.index,
			fragmentCount = spec.count if spec.count != 0 else 1,
			timestamp = spec.frame * 3000,
			payload = payload[:length],
		},
		plaintext[:],
	)
	assert(ok, fmt.tprintf("expected the test fragment %v to encode", spec))
	sealed, sealOK := common.sealVideoDatagram(
		&client.transport.videoSend,
		client.sessionID,
		plaintext[:n],
		dst,
	)
	assert(sealOK, "expected the test client to seal video")
	return dst[:sealed]
}

videoRelayTestSend1 :: proc(
	relay: ^VideoRelay,
	client: ^VideoRelayTestClient,
	spec: VideoRelayTestFrame,
) {
	buffer: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	VideoRelay_handleDatagram(relay, client.peerId, videoRelayTestSeal(client, spec, buffer[:]))
}

// What one viewer received, opened with its own keys, in order; the sink is drained of them.
VideoRelayTestReceived :: struct {
	frame:        u32,
	index:        u16,
	senderUserId: u32,
	kind:         common.VideoStreamKind,
	layer:        u8,
	flags:        u8,
	first:        u8,
	length:       int,
}

videoRelayTestTake :: proc(
	sink: ^VideoRelayTestSink,
	client: ^VideoRelayTestClient,
) -> [dynamic]VideoRelayTestReceived {
	received := make([dynamic]VideoRelayTestReceived, context.temp_allocator)
	for index := 0; index < len(sink.sent); index += 1 {
		entry := &sink.sent[index]
		if entry.peerId != client.peerId {
			continue
		}
		opened: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
		n, result := common.openVideoDatagram(
			&client.transport.videoReceive,
			client.sessionID,
			entry.data[:entry.length],
			opened[:],
		)
		assert(
			result == .Ok,
			fmt.tprintf("expected peer %d to open, got %v", client.peerId, result),
		)
		fragment, decoded := common.decodeServerVideoFragment(opened[:n])
		assert(decoded == .Ok, fmt.tprintf("expected a server fragment, got %v", decoded))
		append(
			&received,
			VideoRelayTestReceived {
				frame = fragment.frameNumber,
				index = fragment.fragmentIndex,
				senderUserId = fragment.senderUserId,
				kind = fragment.kind,
				layer = fragment.layer,
				flags = fragment.flags,
				first = fragment.payload[0],
				length = len(fragment.payload),
			},
		)
		ordered_remove(&sink.sent, index)
		index -= 1
	}
	return received
}

videoRelayTestFrames :: proc(received: []VideoRelayTestReceived) -> string {
	text := ""
	for entry, index in received {
		text = fmt.tprintf("%s%s%d.%d", text, index > 0 ? "," : "", entry.frame, entry.index)
	}
	return text
}

VideoRelayTestViewer :: struct {
	peerId: u32,
	layer:  u8,
	stream: int,
}

// Applies a route for VIDEO_RELAY_TEST_ROOM: members, one camera stream per sender in senders
// (slot = index), and viewers.
videoRelayTestRoute :: proc(
	relay: ^VideoRelay,
	members: []u32,
	senders: []NetworkVideoRouteStream,
	viewers: []VideoRelayTestViewer,
	encrypted := false,
	maxTotalKbps := 0,
) {
	route := NetworkVideoRoute {
		roomId       = VIDEO_RELAY_TEST_ROOM,
		encrypted    = encrypted,
		maxTotalKbps = maxTotalKbps,
		members      = make([]u32, len(members)),
		streams      = make([]NetworkVideoRouteStream, len(senders)),
		viewers      = make([]NetworkVideoRouteViewer, len(viewers)),
	}
	copy(route.members, members)
	copy(route.streams, senders)
	for viewer, index in viewers {
		route.viewers[index] = NetworkVideoRouteViewer {
			stream           = viewer.stream,
			peerId           = viewer.peerId,
			maxTemporalLayer = viewer.layer,
		}
	}
	VideoRelay_applyRoute(relay, route)
	delete(route.members)
	delete(route.streams)
	delete(route.viewers)
}

videoRelayTestStream :: proc(
	senderPeerId: u32,
	senderUserId: int,
	kind: common.VideoStreamKind = .Camera,
	session := VIDEO_RELAY_TEST_SESSION_A,
	maxBytesPerSecond := 10_000_000,
	slot := 0,
	generation: u64 = 1,
	codec: common.VideoCodec = .VP9,
) -> NetworkVideoRouteStream {
	return NetworkVideoRouteStream {
		senderPeerId = senderPeerId,
		senderUserId = senderUserId,
		kind = kind,
		codec = codec,
		streamSessionId = session,
		maxBytesPerSecond = maxBytesPerSecond,
		statsSlot = slot,
		statsGeneration = generation,
	}
}

VRT_KEY :: common.VIDEO_FRAGMENT_FLAG_KEYFRAME
VRT_SYNC :: common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
VRT_SEALED :: common.VIDEO_FRAGMENT_FLAG_SEALED

// A sender's fragments go to the viewers in the route and nobody else: not the sender, not a
// member who does not watch, with every header field kept and the sender's account added.
@(test)
testVideoRelayForwardsToViewersOnlyAndNeverEchoes :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)
	c := videoRelayTestOpenPeer(&relay, 3, 103)
	defer VideoRelayTestClient_deinit(&c)

	// The router never lists the sender as a viewer; the relay refuses it anyway.
	videoRelayTestRoute(
		&relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101)},
		{{peerId = 2, layer = 2}, {peerId = 1, layer = 2}},
	)
	for index in u16(0) ..< 3 {
		videoRelayTestSend1(
			&relay,
			&a,
			{frame = 0, index = index, count = 3, flags = VRT_KEY, first = 0x10 + u8(index)},
		)
	}
	got := videoRelayTestTake(&sink, &b)
	assert(
		videoRelayTestFrames(got[:]) == "0.0,0.1,0.2",
		fmt.tprintf("expected B to get frame 0 whole, got %s", videoRelayTestFrames(got[:])),
	)
	for entry, index in got {
		assert(
			entry.senderUserId == 101 &&
			entry.kind == .Camera &&
			entry.flags == VRT_KEY &&
			entry.first == 0x10 + u8(index) &&
			entry.length == 100,
			fmt.tprintf("expected the sender's fragment with its account added, got %v", entry),
		)
	}
	assert(len(sink.sent) == 0, fmt.tprintf("expected nothing for A or C, got %d", len(sink.sent)))
	assert(
		relay.stats.fragmentsAccepted == 3 && relay.stats.datagramsOut == 3,
		fmt.tprintf("expected 3 accepted and 3 sent, got %v", relay.stats),
	)
}

// Design 3: a viewer gets nothing until a keyframe begins, a viewer listed in the middle of a
// frame gets none of that frame, a route that keeps the stream run keeps the gate open, and a
// new run (a restarted stream) gates every viewer again.
@(test)
testVideoRelayGatesOnKeyframesAndNeverForwardsPartFrames :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)
	c := videoRelayTestOpenPeer(&relay, 3, 103)
	defer VideoRelayTestClient_deinit(&c)

	videoRelayTestRoute(&relay, {1, 2, 3}, {videoRelayTestStream(1, 101)}, {{peerId = 2}})
	videoRelayTestSend1(&relay, &a, {frame = 0}) // a delta frame: B waits
	videoRelayTestSend1(&relay, &a, {frame = 1, index = 0, count = 3, flags = VRT_KEY})
	// C starts watching in the middle of keyframe 1: it gets none of it.
	videoRelayTestRoute(
		&relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101)},
		{{peerId = 2}, {peerId = 3}},
	)
	videoRelayTestSend1(&relay, &a, {frame = 1, index = 1, count = 3, flags = VRT_KEY})
	videoRelayTestSend1(&relay, &a, {frame = 1, index = 2, count = 3, flags = VRT_KEY})
	videoRelayTestSend1(&relay, &a, {frame = 2}) // a delta frame: B yes, C still gated
	videoRelayTestSend1(&relay, &a, {frame = 3, flags = VRT_KEY})
	videoRelayTestSend1(&relay, &a, {frame = 4})
	gotB := videoRelayTestTake(&sink, &b)
	gotC := videoRelayTestTake(&sink, &c)
	assert(
		videoRelayTestFrames(gotB[:]) == "1.0,1.1,1.2,2.0,3.0,4.0",
		fmt.tprintf("expected B from keyframe 1 on, got %s", videoRelayTestFrames(gotB[:])),
	)
	assert(
		videoRelayTestFrames(gotC[:]) == "3.0,4.0",
		fmt.tprintf("expected C from keyframe 3 on, got %s", videoRelayTestFrames(gotC[:])),
	)

	// A restarted stream (a new run) gates both viewers again.
	videoRelayTestRoute(
		&relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101, session = VIDEO_RELAY_TEST_SESSION_B)},
		{{peerId = 2}, {peerId = 3}},
	)
	videoRelayTestSend1(&relay, &a, {frame = 0})
	videoRelayTestSend1(&relay, &a, {frame = 1, flags = VRT_KEY})
	gotB = videoRelayTestTake(&sink, &b)
	gotC = videoRelayTestTake(&sink, &c)
	assert(
		videoRelayTestFrames(gotB[:]) == "1.0" && videoRelayTestFrames(gotC[:]) == "1.0",
		fmt.tprintf(
			"expected the new run from its keyframe, got B %s C %s",
			videoRelayTestFrames(gotB[:]),
			videoRelayTestFrames(gotC[:]),
		),
	)
	// A viewer taken out and put back (Paused, then watching again) waits for a keyframe too.
	videoRelayTestRoute(
		&relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101, session = VIDEO_RELAY_TEST_SESSION_B)},
		{{peerId = 3}},
	)
	videoRelayTestRoute(
		&relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101, session = VIDEO_RELAY_TEST_SESSION_B)},
		{{peerId = 2}, {peerId = 3}},
	)
	videoRelayTestSend1(&relay, &a, {frame = 2})
	gotB = videoRelayTestTake(&sink, &b)
	gotC = videoRelayTestTake(&sink, &c)
	assert(
		len(gotB) == 0 && videoRelayTestFrames(gotC[:]) == "2.0",
		"expected the resumed viewer gated and the other one kept",
	)
	assert(relay.stats.gateSkips > 0, "expected the gate skips counted")
}

// Design 3 and 4.4: Low gets the base layer only; a viewer moves up only at a LAYER_SYNC frame
// and down at once; a keyframe opens every allowed layer.
@(test)
testVideoRelayFiltersTemporalLayers :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)

	route :: proc(relay: ^VideoRelay, layer: u8) {
		videoRelayTestRoute(
			relay,
			{1, 2},
			{videoRelayTestStream(1, 101)},
			{{peerId = 2, layer = layer}},
		)
	}
	// L1T3 order: T0 T2 T1 T2 T0 ...
	route(&relay, 0)
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY, layer = 0})
	videoRelayTestSend1(&relay, &a, {frame = 1, layer = 2, flags = VRT_SYNC})
	videoRelayTestSend1(&relay, &a, {frame = 2, layer = 1, flags = VRT_SYNC})
	videoRelayTestSend1(&relay, &a, {frame = 3, layer = 2})
	videoRelayTestSend1(&relay, &a, {frame = 4, layer = 0})
	got := videoRelayTestTake(&sink, &b)
	assert(
		videoRelayTestFrames(got[:]) == "0.0,4.0",
		fmt.tprintf("expected only the base layer at Low, got %s", videoRelayTestFrames(got[:])),
	)

	// Up to layer 2: only at a LAYER_SYNC frame of the higher layer.
	route(&relay, 2)
	videoRelayTestSend1(&relay, &a, {frame = 5, layer = 2}) // not a sync frame
	videoRelayTestSend1(&relay, &a, {frame = 6, layer = 1, flags = VRT_SYNC}) // up to 1
	videoRelayTestSend1(&relay, &a, {frame = 7, layer = 2}) // still not a sync frame
	videoRelayTestSend1(&relay, &a, {frame = 8, layer = 0})
	videoRelayTestSend1(&relay, &a, {frame = 9, layer = 2, flags = VRT_SYNC}) // up to 2
	videoRelayTestSend1(&relay, &a, {frame = 10, layer = 1})
	videoRelayTestSend1(&relay, &a, {frame = 11, layer = 2})
	got = videoRelayTestTake(&sink, &b)
	assert(
		videoRelayTestFrames(got[:]) == "6.0,8.0,9.0,10.0,11.0",
		fmt.tprintf("expected layers opened at sync frames, got %s", videoRelayTestFrames(got[:])),
	)

	// Down to 0 takes effect at once; a keyframe then brings back every allowed layer.
	route(&relay, 0)
	videoRelayTestSend1(&relay, &a, {frame = 12, layer = 2})
	videoRelayTestSend1(&relay, &a, {frame = 13, layer = 1})
	videoRelayTestSend1(&relay, &a, {frame = 14, layer = 0})
	route(&relay, 1)
	videoRelayTestSend1(&relay, &a, {frame = 15, flags = VRT_KEY, layer = 0})
	videoRelayTestSend1(&relay, &a, {frame = 16, layer = 1})
	videoRelayTestSend1(&relay, &a, {frame = 17, layer = 2, flags = VRT_SYNC})
	got = videoRelayTestTake(&sink, &b)
	assert(
		videoRelayTestFrames(got[:]) == "14.0,15.0,16.0",
		fmt.tprintf("expected base, then layer 1 after a key: %s", videoRelayTestFrames(got[:])),
	)
	assert(relay.stats.layerSkips > 0, "expected the layer skips counted")
}

// Design 5.2 step 4, both ways.
@(test)
testVideoRelaySealedRule :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)

	videoRelayTestRoute(
		&relay,
		{1, 2},
		{videoRelayTestStream(1, 101)},
		{{peerId = 2}},
		encrypted = true,
	)
	version := common.VIDEO_E2EE_VERSION
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY, first = version}) // unsealed
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY | VRT_SEALED, first = 0x77})
	assert(
		relay.stats.drops[.NotSealed] == 2,
		fmt.tprintf("expected both refused as not sealed, got %v", relay.stats.drops),
	)
	videoRelayTestSend1(
		&relay,
		&a,
		{frame = 1, count = 2, flags = VRT_KEY | VRT_SEALED, first = version},
	)
	// Only a first fragment starts with the version byte.
	videoRelayTestSend1(
		&relay,
		&a,
		{frame = 1, index = 1, count = 2, flags = VRT_KEY | VRT_SEALED, first = 0x77},
	)
	got := videoRelayTestTake(&sink, &b)
	assert(
		videoRelayTestFrames(got[:]) == "1.0,1.1" && got[0].flags == VRT_KEY | VRT_SEALED,
		fmt.tprintf("expected the sealed frame forwarded, got %s", videoRelayTestFrames(got[:])),
	)

	// A plaintext room refuses VRT_SEALED.
	videoRelayTestRoute(&relay, {1, 2}, {videoRelayTestStream(1, 101)}, {{peerId = 2}})
	videoRelayTestSend1(&relay, &a, {frame = 2, flags = VRT_KEY | VRT_SEALED, first = version})
	videoRelayTestSend1(&relay, &a, {frame = 3, flags = VRT_KEY, first = version})
	got = videoRelayTestTake(&sink, &b)
	assert(
		relay.stats.drops[.UnexpectedSeal] == 1 && videoRelayTestFrames(got[:]) == "3.0",
		fmt.tprintf("expected SEALED refused in a plaintext room, got %v", relay.stats.drops),
	)
}

// Design 5.2 steps 1 to 3: every drop by reason, none of which reaches a viewer.
@(test)
testVideoRelayDropsWhatItCannotRoute :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)
	outsider := videoRelayTestOpenPeer(&relay, 9, 109)
	defer VideoRelayTestClient_deinit(&outsider)

	buffer: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	datagram := videoRelayTestSeal(&a, {frame = 0, flags = VRT_KEY}, buffer[:])
	VideoRelay_handleDatagram(&relay, 42, datagram)
	assert(relay.stats.drops[.UnknownPeer] == 1, "expected an unknown peer counted")
	videoRelayTestSend1(&relay, &outsider, {frame = 0, flags = VRT_KEY})
	assert(relay.stats.drops[.NotInRoom] == 1, "expected a peer without a route counted")

	videoRelayTestRoute(
		&relay,
		{1, 2},
		{videoRelayTestStream(1, 101, codec = common.VideoCodec(2))},
		{{peerId = 2}},
	)
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY})
	assert(relay.stats.drops[.WrongCodec] == 1, "expected the stream's codec enforced")
	videoRelayTestRoute(&relay, {1, 2}, {videoRelayTestStream(1, 101)}, {{peerId = 2}})
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY, roomId = 8})
	assert(relay.stats.drops[.WrongRoom] == 1, "expected another room's fragment refused")
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY, kind = .Screen})
	assert(relay.stats.drops[.NoStream] == 1, "expected a kind without a stream refused")
	videoRelayTestSend1(&relay, &b, {frame = 0, flags = VRT_KEY})
	assert(relay.stats.drops[.NoStream] == 2, "expected a viewer's own fragment refused")

	// A datagram replayed, one tampered with, and one that does not decode.
	datagram = videoRelayTestSeal(&a, {frame = 0, flags = VRT_KEY}, buffer[:])
	VideoRelay_handleDatagram(&relay, 1, datagram)
	VideoRelay_handleDatagram(&relay, 1, datagram)
	assert(relay.stats.drops[.Replayed] == 1, "expected a replay counted")
	datagram = videoRelayTestSeal(&a, {frame = 1}, buffer[:])
	datagram[len(datagram) - 1] ~= 0xFF
	VideoRelay_handleDatagram(&relay, 1, datagram)
	assert(relay.stats.drops[.BadTag] == 1, "expected a forgery counted")
	short := [?]u8{common.VIDEO_DATAGRAM_KIND_FRAGMENT, 1, 2}
	VideoRelay_handleDatagram(&relay, 1, short[:])
	assert(relay.stats.drops[.Malformed] == 1, "expected a short datagram counted")
	voice: [64]u8
	n, voiceOK := common.sealVoiceDatagram(&a.transport.voiceSend, a.sessionID, {1, 2, 3}, voice[:])
	assert(voiceOK, "expected a voice datagram")
	VideoRelay_handleDatagram(&relay, 1, voice[:n])
	assert(relay.stats.drops[.Malformed] == 2, "expected a voice datagram refused as video")
	tiny: [8]u8
	plain: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	sealedLength, sealOK := common.sealVideoDatagram(
		&a.transport.videoSend,
		a.sessionID,
		tiny[:],
		plain[:],
	)
	assert(sealOK, "expected the short plaintext to seal")
	VideoRelay_handleDatagram(&relay, 1, plain[:sealedLength])
	assert(relay.stats.drops[.MalformedFragment] == 1, "expected a truncated fragment counted")

	got := videoRelayTestTake(&sink, &b)
	assert(
		videoRelayTestFrames(got[:]) == "0.0",
		fmt.tprintf("expected only the one good fragment, got %s", videoRelayTestFrames(got[:])),
	)
}

// Design 4.2 and 4.3: the per-peer packet and byte buckets (one second's burst) and the
// per-stream byte bucket, each refilled over time.
@(test)
testVideoRelayBuckets :: proc(t: ^testing.T) {
	_ = t
	{
		relay: VideoRelay
		sink: VideoRelayTestSink
		videoRelayTestInit(&relay, &sink, maxPacketsPerSecond = 100)
		defer videoRelayTestDeinit(&relay, &sink)
		a := videoRelayTestOpenPeer(&relay, 1, 101)
		defer VideoRelayTestClient_deinit(&a)
		b := videoRelayTestOpenPeer(&relay, 2, 102)
		defer VideoRelayTestClient_deinit(&b)
		videoRelayTestRoute(&relay, {1, 2}, {videoRelayTestStream(1, 101)}, {{peerId = 2}})
		for frame in u32(0) ..< 150 {
			videoRelayTestSend1(&relay, &a, {frame = frame, flags = VRT_KEY})
		}
		assert(
			relay.stats.fragmentsAccepted == 100 && relay.stats.drops[.RateLimited] == 50,
			fmt.tprintf("expected a burst of 100 packets, got %v", relay.stats),
		)
		sink.nowNanos += i64(100 * time.Millisecond)
		for frame in u32(150) ..< 170 {
			videoRelayTestSend1(&relay, &a, {frame = frame, flags = VRT_KEY})
		}
		assert(
			relay.stats.fragmentsAccepted == 110,
			fmt.tprintf("expected 10 more after 100 ms, got %v", relay.stats.fragmentsAccepted),
		)
	}
	{
		relay: VideoRelay
		sink: VideoRelayTestSink
		// 500 kbps: 62500 bytes a second, about 50 full datagrams.
		videoRelayTestInit(&relay, &sink, maxKbpsPerSession = 500)
		defer videoRelayTestDeinit(&relay, &sink)
		a := videoRelayTestOpenPeer(&relay, 1, 101)
		defer VideoRelayTestClient_deinit(&a)
		b := videoRelayTestOpenPeer(&relay, 2, 102)
		defer VideoRelayTestClient_deinit(&b)
		videoRelayTestRoute(&relay, {1, 2}, {videoRelayTestStream(1, 101)}, {{peerId = 2}})
		for frame in u32(0) ..< 100 {
			videoRelayTestSend1(&relay, &a, {frame = frame, flags = VRT_KEY, length = 1200})
		}
		datagramBytes := common.VIDEO_DATAGRAM_OVERHEAD + common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE
		expected := u64(62500 / datagramBytes)
		assert(
			relay.stats.fragmentsAccepted == expected &&
			relay.stats.drops[.ByteLimited] == 100 - expected,
			fmt.tprintf("expected %d datagrams in the byte burst, got %v", expected, relay.stats),
		)
	}
	{
		relay: VideoRelay
		sink: VideoRelayTestSink
		videoRelayTestInit(&relay, &sink)
		defer videoRelayTestDeinit(&relay, &sink)
		a := videoRelayTestOpenPeer(&relay, 1, 101)
		defer VideoRelayTestClient_deinit(&a)
		b := videoRelayTestOpenPeer(&relay, 2, 102)
		defer VideoRelayTestClient_deinit(&b)
		videoRelayTestRoute(
			&relay,
			{1, 2},
			{videoRelayTestStream(1, 101, maxBytesPerSecond = 10_000)},
			{{peerId = 2}},
		)
		for frame in u32(0) ..< 10 {
			videoRelayTestSend1(&relay, &a, {frame = frame, flags = VRT_KEY, length = 1200})
		}
		assert(
			relay.stats.fragmentsAccepted == 8 && relay.stats.drops[.StreamRateLimited] == 2,
			fmt.tprintf("expected 8 payloads of 1200 bytes in 10000, got %v", relay.stats),
		)
		// A route that keeps the stream run keeps its bucket.
		videoRelayTestRoute(
			&relay,
			{1, 2},
			{videoRelayTestStream(1, 101, maxBytesPerSecond = 10_000)},
			{{peerId = 2}},
		)
		videoRelayTestSend1(&relay, &a, {frame = 10, flags = VRT_KEY, length = 1200})
		assert(relay.stats.drops[.StreamRateLimited] == 3, "expected the bucket kept")
		sink.nowNanos += i64(time.Second)
		videoRelayTestSend1(&relay, &a, {frame = 11, flags = VRT_KEY, length = 1200})
		assert(relay.stats.fragmentsAccepted == 9, "expected the bucket refilled after a second")
	}
}

// removePeer, as on a disconnect before the router hears of it: a viewer gets nothing more and a
// sender's stream leaves the route.
@(test)
testVideoRelayRemovedPeers :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)
	c := videoRelayTestOpenPeer(&relay, 3, 103)
	defer VideoRelayTestClient_deinit(&c)

	videoRelayTestRoute(
		&relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101), videoRelayTestStream(3, 103, slot = 1)},
		{{peerId = 2}, {peerId = 3}, {peerId = 1, stream = 1}, {peerId = 2, stream = 1}},
	)
	VideoRelay_removePeer(&relay, 2)
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY})
	gotB := videoRelayTestTake(&sink, &b)
	gotC := videoRelayTestTake(&sink, &c)
	assert(len(gotB) == 0 && len(gotC) == 1, "expected only C to get A's frame")

	VideoRelay_removePeer(&relay, 3)
	videoRelayTestSend1(&relay, &a, {frame = 1, flags = VRT_KEY})
	assert(len(sink.sent) == 0, "expected nobody left to watch")
	assert(!VideoRelay_hasPeer(&relay, 3), "expected C's keys gone")
	room := relay.rooms[VIDEO_RELAY_TEST_ROOM]
	assert(
		len(room.members) == 1 && len(room.streams) == 1 && len(room.streams[0].viewers) == 0,
		"expected C's stream and both viewers out of the route",
	)
	VideoRelay_removePeer(&relay, 1)
	assert(
		VIDEO_RELAY_TEST_ROOM not_in relay.rooms,
		"expected the route dropped with its last member",
	)
}

// Design 4.3 step 2: lost fragments are counted from gaps in frameNumber and fragmentIndex and
// published to the stream's slot under its generation.
@(test)
testVideoRelayCountsIngressLoss :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)

	slot := VIDEO_RELAY_STREAM_SLOTS - 1
	videoRelayTestRoute(
		&relay,
		{1, 2},
		{videoRelayTestStream(1, 101, slot = slot, generation = 77)},
		{{peerId = 2}},
	)
	send :: proc(relay: ^VideoRelay, a: ^VideoRelayTestClient, frame: u32, index, count: u16) {
		spec := VideoRelayTestFrame {
			frame = frame,
			index = index,
			count = count,
			flags = VRT_KEY,
		}
		videoRelayTestSend1(relay, a, spec)
	}
	send(&relay, &a, 0, 0, 3)
	send(&relay, &a, 0, 1, 3)
	send(&relay, &a, 0, 2, 3)
	send(&relay, &a, 1, 0, 3) // fragment 1 of frame 1 never arrives
	send(&relay, &a, 1, 2, 3)
	send(&relay, &a, 2, 1, 2)
	send(&relay, &a, 1, 1, 3) // ...until now, late but still counted as received
	send(&relay, &a, 2, 0, 2)
	send(&relay, &a, 5, 0, 1) // frames 3 and 4 never arrive
	send(&relay, &a, 6, 0, 1)
	send(&relay, &a, 7, 0, 1)
	VideoRelay_publishStats(&relay, &videoRelayPublishedStats, &videoRelayPublishedStreams)
	counters, ok := VideoRelayStreamCounters_load(&videoRelayPublishedStreams[slot], 77)
	assert(ok, "expected the slot to hold generation 77")
	assert(
		counters.fragmentsIn == 11 && counters.fragmentsLost == 2 && counters.bytesIn == 1100,
		fmt.tprintf("expected 11 in and 2 frames lost, got %v", counters),
	)
	_, stale := VideoRelayStreamCounters_load(&videoRelayPublishedStreams[slot], 76)
	assert(!stale, "expected another generation's read refused")
	// Frame 1's middle fragment arrived after frame 2 began and still reached B: each frame's
	// forwarding is decided at its first fragment and kept for the rest.
	got := videoRelayTestTake(&sink, &b)
	assert(len(got) == 11, fmt.tprintf("expected every fragment forwarded, got %d", len(got)))
	videoRelayPublishedStreams[slot] = {}
}

// Design 14 asks V-B to measure the relay: one sender, ten viewers, full-size fragments, every
// datagram opened once and resealed per viewer. The rate is printed for the PR; the assertion is
// only a floor far below it, so a slow CI machine does not fail it.
@(test)
testVideoRelayThroughputBenchmark :: proc(t: ^testing.T) {
	_ = t
	VIEWERS :: 10
	DATAGRAMS :: 4000
	relay: VideoRelay
	sink := VideoRelayTestSink {
		countOnly = true,
	}
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	clients: [VIEWERS + 1]VideoRelayTestClient
	members: [VIEWERS + 1]u32
	viewers: [VIEWERS]VideoRelayTestViewer
	for index in 0 ..= VIEWERS {
		clients[index] = videoRelayTestOpenPeer(&relay, u32(index + 1), 100 + index)
		members[index] = u32(index + 1)
		if index > 0 {
			viewers[index - 1] = {peerId = u32(index + 1), layer = 2}
		}
	}
	defer for &client in clients {
		VideoRelayTestClient_deinit(&client)
	}
	videoRelayTestRoute(&relay, members[:], {videoRelayTestStream(1, 100)}, viewers[:])

	// Seal everything first, so the timing covers only the relay.
	datagrams := make([][common.VIDEO_DATAGRAM_MAX_SIZE]u8, DATAGRAMS)
	defer delete(datagrams)
	lengths := make([]int, DATAGRAMS)
	defer delete(lengths)
	for index in 0 ..< DATAGRAMS {
		frame := u32(index / 10)
		datagram := videoRelayTestSeal(
			&clients[0],
			{
				frame = frame,
				index = u16(index % 10),
				count = 10,
				flags = VRT_KEY,
				length = common.VIDEO_FRAGMENT_PAYLOAD_MAX,
			},
			datagrams[index][:],
		)
		lengths[index] = len(datagram)
	}
	start := time.tick_now()
	for index in 0 ..< DATAGRAMS {
		VideoRelay_handleDatagram(&relay, 1, datagrams[index][:lengths[index]])
	}
	elapsed := time.tick_since(start)
	assert(
		sink.count == DATAGRAMS * VIEWERS,
		fmt.tprintf("expected %d resealed, got %d", DATAGRAMS * VIEWERS, sink.count),
	)
	seconds := time.duration_seconds(elapsed)
	rate := f64(sink.count) / seconds
	megabits := rate * f64(common.VIDEO_DATAGRAM_MAX_SIZE) * 8 / 1e6
	fmt.printfln(
		"[VideoRelayBenchmark] %d datagrams in, %d resealed to %d viewers in %.3f s: " +
		"%.0f datagrams/s resealed (%.0f Mbit/s of full-size fragments)",
		DATAGRAMS,
		sink.count,
		VIEWERS,
		seconds,
		rate,
		megabits,
	)
	assert(rate > 5_000, fmt.tprintf("expected over 5000 datagrams/s, got %.0f", rate))
}
