package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:sync"
import "core:testing"

// Protocol 36 (#89, V-A): the video wire exists but nothing sends or relays video yet. These
// tests pin what V-A does: the video halves move to the network thread at auth success, the
// router keeps no copy, ServerAuthSuccess carries the default settings, the video control
// messages are unsupported, and the VideoRelay wipes every key it held.

@(test)
testVideoRouterAuthSuccessHandsTheVideoHalvesToTheNetworkThread :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	videoOpen: NetworkVideoSessionOpen
	defer common.ChannelSendState_wipe(&videoOpen.send)
	defer common.VideoReceiveState_wipe(&videoOpen.receive)
	clientTransport := routerCompleteHandshake(&h, 1, 42, videoOpen = &videoOpen)
	defer common.TransportState_deinit(&clientTransport)

	// routerCompleteHandshake asserted that the router's copy is zero. The halves that went to
	// the network thread are the server side of the client's video keys, in both directions.
	session, _ := MainRouterState_getPeerSession(&h.state, 1)
	assert(videoOpen.sessionID == session.sessionID, "expected the session's ID")
	assert(videoOpen.userId == 42, "expected the session's account")
	plaintext := []u8{1, 2, 3, 4, 5}
	sealed: [64]u8
	opened: [64]u8
	n, sealOK := common.sealVideoDatagram(
		&videoOpen.send,
		videoOpen.sessionID,
		plaintext,
		sealed[:],
	)
	assert(sealOK, "expected the relay's video send half to seal")
	m, result := common.openVideoDatagram(
		&clientTransport.videoReceive,
		clientTransport.sessionID,
		sealed[:n],
		opened[:],
	)
	assert(result == .Ok && string(opened[:m]) == string(plaintext), "expected the client to open")

	n, sealOK = common.sealVideoDatagram(
		&clientTransport.videoSend,
		clientTransport.sessionID,
		plaintext,
		sealed[:],
	)
	assert(sealOK, "expected the client to seal video")
	m, result = common.openVideoDatagram(
		&videoOpen.receive,
		videoOpen.sessionID,
		sealed[:n],
		opened[:],
	)
	assert(result == .Ok && string(opened[:m]) == string(plaintext), "expected the relay to open")
	// A voice datagram never opens with the video halves.
	n, sealOK = common.sealVoiceDatagram(
		&clientTransport.voiceSend,
		clientTransport.sessionID,
		plaintext,
		sealed[:],
	)
	assert(sealOK, "expected the client to seal voice")
	_, result = common.openVideoDatagram(
		&videoOpen.receive,
		videoOpen.sessionID,
		sealed[:n],
		opened[:],
	)
	assert(result == .Malformed, fmt.tprintf("expected voice refused as video, got %v", result))
}

// V-A reserves the client video messages: each is refused like any message without a handler,
// the session stays up, and a channel 3 datagram is dropped without a protocol violation.
@(test)
testVideoRouterControlMessagesAreUnsupportedForNow :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	peerID := u32(1)
	clientTransport := routerCompleteHandshake(&h, peerID)
	defer common.TransportState_deinit(&clientTransport)

	Request :: struct {
		messageType: common.MessageType,
		payload:     any,
	}
	requests := [?]Request {
		{.ClientVideoStart, common.ClientVideoStartPayload{roomId = 1, codec = .VP9}},
		{.ClientVideoStop, common.ClientVideoStopPayload{roomId = 1}},
		{.ClientVideoSubscribe, common.ClientVideoSubscribePayload{roomId = 1, userId = 2}},
		{.ClientVideoKeyframeRequest, common.ClientVideoKeyframeRequestPayload{roomId = 1}},
		{.ClientVideoReceiverReport, common.ClientVideoReceiverReportPayload{roomId = 1}},
		{
			.ClientAdminSetVideoSettings,
			common.ClientAdminSetVideoSettingsPayload{settings = common.VIDEO_SETTINGS_DEFAULT},
		},
	}
	for request in requests {
		routerTestSendSealed(&h, &clientTransport, peerID, request.messageType, request.payload)
		response := routerTestOpenInnerPacket(&h, &clientTransport)
		defer delete(response.payload)
		assert(
			response.messageType == .ServerProtocolError,
			fmt.tprintf(
				"expected ServerProtocolError for %v, got %v",
				request.messageType,
				response.messageType,
			),
		)
		refusal: common.ProtocolErrorResponse
		assert(cbor.unmarshal(response.payload, &refusal) == nil, "expected the refusal to decode")
		defer delete(refusal.message)
		assert(
			refusal.message == "Unsupported message type",
			fmt.tprintf("expected %v unsupported, got %q", request.messageType, refusal.message),
		)
	}

	datagram := make([]u8, 40)
	defer delete(datagram)
	datagram[0] = common.VIDEO_DATAGRAM_KIND_FRAGMENT
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Video, data = datagram},
	)
	routerTestExpectNoNetworkMessage(&h, "expected a channel 3 datagram to be dropped quietly")
	session, ok := MainRouterState_getPeerSession(&h.state, peerID)
	assert(ok && session.isAuthenticated, "expected the session to stay up")
}

@(test)
testVideoRouterAuthSuccessCarriesTheDefaultSettings :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	assert(
		MainRouterState_videoSettings(&h.state) == common.VIDEO_SETTINGS_DEFAULT,
		"expected the router to announce V12's defaults until V-B stores settings",
	)
	clientTransport := routerCompleteHandshake(&h, 1)
	defer common.TransportState_deinit(&clientTransport)
}

@(private = "file")
videoTestSessionOpen :: proc(peerID: u32) -> NetworkVideoSessionOpen {
	return NetworkVideoSessionOpen {
		peerId = peerID,
		userId = 42,
		send = common.ChannelSendState{key = 0xAB, nextSequence = 3, active = true},
		receive = common.VideoReceiveState{key = 0xCD, active = true},
	}
}

@(test)
testVideoRelayTakesAndWipesTheKeys :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	VideoRelay_init(&relay)
	defer VideoRelay_deinit(&relay)

	msg := videoTestSessionOpen(5)
	VideoRelay_openSession(&relay, &msg)
	zeroSend: common.ChannelSendState
	zeroReceive: common.VideoReceiveState
	assert(msg.send == zeroSend && msg.receive == zeroReceive, "expected the message wiped")
	peer, ok := relay.peers[5]
	assert(ok && peer.send.key[0] == 0xAB && peer.receive.key[0] == 0xCD, "expected the keys held")
	assert(peer.userId == 42 && VideoRelay_hasPeer(&relay, 5), "expected the peer's account")

	// A second open replaces the first; a removal and a reset forget peers.
	again := videoTestSessionOpen(5)
	again.send.key[0] = 0xEE
	VideoRelay_openSession(&relay, &again)
	assert(len(relay.peers) == 1 && relay.peers[5].send.key[0] == 0xEE, "expected one peer")
	VideoRelay_removePeer(&relay, 5)
	assert(!VideoRelay_hasPeer(&relay, 5), "expected the removal to forget the peer")
	VideoRelay_removePeer(&relay, 9) // unknown: nothing happens
	other := videoTestSessionOpen(6)
	VideoRelay_openSession(&relay, &other)
	VideoRelay_reset(&relay)
	assert(len(relay.peers) == 0, "expected the reset to forget every peer")
}

@(test)
testIPCMessageDeinitWipesVideoSessionKeys :: proc(t: ^testing.T) {
	_ = t
	msg: Message = videoTestSessionOpen(1)
	payload := &msg.(NetworkVideoSessionOpen)
	IPC__message_deinit(&msg)
	zeroSend: common.ChannelSendState
	zeroReceive: common.VideoReceiveState
	assert(
		payload.send == zeroSend && payload.receive == zeroReceive,
		"expected IPC__message_deinit to wipe both video halves in place",
	)
	assert(
		IPC__route_to(.Main, videoTestSessionOpen(1)) == .Network,
		"expected NetworkVideoSessionOpen routed to the network thread",
	)
}

// The drain hands a video session open to its handler and wipes the queued copy afterwards.
@(test)
testNetworkDrainHandsVideoSessionsToTheRelay :: proc(t: ^testing.T) {
	_ = t
	mainFd, networkFd := networkTestInitNetworkIPC("video_relay_drain_test_network")
	defer networkTestResetIPCState()
	_ = mainFd

	relay: VideoRelay
	VideoRelay_init(&relay)
	defer VideoRelay_deinit(&relay)
	mainCtx := IPC_Server_Context{}
	IPC_Server_send(&mainCtx, networkFd, videoTestSessionOpen(5))
	handlers := NetworkIPCHandlers {
		userData = &relay,
		videoSessionOpen = proc(userData: rawptr, msg: ^NetworkVideoSessionOpen) {
			VideoRelay_openSession(cast(^VideoRelay)userData, msg)
		},
	}
	result := networkDrainIPC(networkFd, handlers)
	assert(result.processed == 1, fmt.tprintf("expected one command, got %v", result))
	peer, ok := relay.peers[5]
	assert(ok && peer.send.key[0] == 0xAB, "expected the relay to hold the video send key")
	networkQueue := &ipcState.network_queue
	for &item in networkQueue.items {
		bytes := ([^]u8)(rawptr(&item))[:size_of(item)]
		for b in bytes {
			assert(b != 0xAB && b != 0xCD, "expected popped slots to hold no key bytes")
		}
	}

	// Without a handler the keys are wiped all the same.
	IPC_Server_send(&mainCtx, networkFd, videoTestSessionOpen(6))
	result = networkDrainIPC(networkFd, NetworkIPCHandlers{})
	assert(result.processed == 1, "expected the second command popped")
	for &item in networkQueue.items {
		bytes := ([^]u8)(rawptr(&item))[:size_of(item)]
		for b in bytes {
			assert(b != 0xAB && b != 0xCD, "expected an unhandled open to leave no key bytes")
		}
	}
}
