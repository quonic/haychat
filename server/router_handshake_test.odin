package server

import "../common"
import "core:crypto/ecdh"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// The handshake (protocol 56, #290): what the router refuses before a session has keys, and what it
// makes of the identity that it opens.

// Reads the next message to the peer as a plaintext ServerProtocolError with this message,
// followed by the peer's disconnect.
@(private = "file")
routerHandshakeExpectRefusal :: proc(h: ^RouterTestHarness, peerID: u32, expected: string) {
	send := routerPollNetworkSend(h)
	defer delete(send.data)
	packet := routerDecodePacketBytes(send.data)
	defer delete(packet.payload)
	assert(
		packet.messageType == .ServerProtocolError,
		fmt.tprintf("expected a plaintext ServerProtocolError, got %v", packet.messageType),
	)
	payload: common.ProtocolErrorResponse
	assert(cbor.unmarshal(packet.payload, &payload) == nil, "expected the error payload")
	defer delete(payload.message)
	assert(
		payload.message == expected,
		fmt.tprintf("expected the refusal %q, got %q", expected, payload.message),
	)
	disconnect := routerPollDisconnect(h)
	assert(
		disconnect.peerId == peerID,
		fmt.tprintf("expected peer %d to be disconnected, got %d", peerID, disconnect.peerId),
	)
}

// A hello whose ML-KEM key fails FIPS 203's modulus check is refused before ServerHello.
@(test)
testMainRouterRefusesMalformedKemKey :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	ephemeral, ephemeralPublic, ephemeralOK := common.generateKeyExchangeKeyPair()
	assert(ephemeralOK, "expected a client ephemeral key")
	defer ecdh.private_key_clear(&ephemeral)
	hello := common.ClientHello {
		version                  = common.protocolVersion,
		clientEphemeralPublicKey = ephemeralPublic,
	}
	for index in 0 ..< len(hello.clientKemPublicKey) {
		hello.clientKemPublicKey[index] = 0xff
	}
	helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
	assert(helloOK, "expected ClientHello to encode")
	defer delete(helloBytes)

	peerID := u32(1)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = helloBytes},
	)
	routerHandshakeExpectRefusal(&h, peerID, "Invalid key exchange key")
	session, _ := MainRouterState_getPeerSession(&h.state, peerID)
	assert(
		session.transport.phase == .Failed && !session.isAuthenticated,
		fmt.tprintf("expected the session to have failed, got phase %v", session.transport.phase),
	)
}

// The name has the length of a display name in bytes. What it is as a name is decided by the
// database (databaseExecuteUserIdentityResolution). The refusal is sealed: the name is only known
// once the keys are (protocol 56).
@(test)
testMainRouterChecksTheLengthOfTheName :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	Name :: struct {
		text:     string,
		accepted: bool,
	}
	names := [?]Name {
		{"", false},
		{"A", false},
		{"Al", true},
		{"李明", true},
		{strings.repeat("a", common.NICKNAME_MAX_BYTES, context.temp_allocator), true},
		{strings.repeat("a", common.NICKNAME_MAX_BYTES + 1, context.temp_allocator), false},
	}
	for name, index in names {
		peerID := u32(index + 1)
		h.state.connectedPeers[peerID] = true
		MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
		signIn := routerTestSignIn(&h, peerID, name.text, expectRefused = !name.accepted)
		defer common.TransportState_deinit(&signIn.transport)
		if name.accepted {
			query := routerPollDatabaseQuery(&h)
			defer IPC__database_query_request_deinit(query.request)
			identity, isIdentity := query.request.(common.DatabaseUserIdentityRequest)
			assert(
				isIdentity && identity.nickname == name.text,
				fmt.tprintf("expected the name %q asked for, got %v", name.text, query.request),
			)
			continue
		}
		send := routerPollNetworkSend(&h)
		defer delete(send.data)
		packet, opened := common.openPacketForSession(
			&signIn.transport,
			routerHandshakeKeepPacket(send.data),
		)
		assert(opened, fmt.tprintf("expected a sealed refusal for %q", name.text))
		defer delete(packet.payload)
		refusal: common.ProtocolErrorResponse
		assert(cbor.unmarshal(packet.payload, &refusal) == nil, "expected the error payload")
		defer delete(refusal.message)
		assert(
			packet.messageType == .ServerProtocolError &&
			refusal.message == "Invalid nickname length",
			fmt.tprintf("expected %q refused, got %v", name.text, refusal),
		)
		assert(routerPollDisconnect(&h).peerId == peerID, "expected the peer disconnected")
		routerTestExpectNoDatabaseQuery(&h, "expected no account looked up for this name")
	}
}

// Decodes a packet whose payload lives as long as the test.
@(private = "file")
routerHandshakeKeepPacket :: proc(data: []u8) -> (packet: common.Packet) {
	assert(
		cbor.unmarshal(data, &packet, allocator = context.temp_allocator) == nil,
		"expected a packet",
	)
	return packet
}

// A peer without session keys cannot hand the router more than PRE_AUTH_PACKET_MAX_BYTES; the
// router refuses it before decoding. An authenticated session's packets are not bound by it.
@(test)
testMainRouterBoundsPreAuthPackets :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	oversized := make([]u8, common.PRE_AUTH_PACKET_MAX_BYTES + 1)
	defer delete(oversized)
	peerID := u32(1)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = oversized},
	)
	routerHandshakeExpectRefusal(&h, peerID, "Handshake packet too large")

	// A peer the router has never seen is held to the same bound.
	unknownPeerID := u32(7)
	h.state.connectedPeers[unknownPeerID] = true
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = unknownPeerID, channel = .Chat, data = oversized},
	)
	routerHandshakeExpectRefusal(&h, unknownPeerID, "Handshake packet too large")

	// After the handshake the same bytes reach the decoder (and fail as CBOR there).
	authenticatedPeerID := u32(2)
	h.state.connectedPeers[authenticatedPeerID] = true
	MainRouterState_setPeerSession(&h.state, authenticatedPeerID, RouterPeerSession_init())
	clientTransport := routerCompleteHandshake(&h, authenticatedPeerID)
	defer common.TransportState_deinit(&clientTransport)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = authenticatedPeerID, channel = .Chat, data = oversized},
	)
	routerHandshakeExpectRefusalSealed(&h, authenticatedPeerID)
}

// The authenticated session's refusal is sealed; only its type and the disconnect matter here.
@(private = "file")
routerHandshakeExpectRefusalSealed :: proc(h: ^RouterTestHarness, peerID: u32) {
	send := routerPollNetworkSend(h)
	defer delete(send.data)
	packet := routerDecodePacketBytes(send.data)
	defer delete(packet.payload)
	assert(
		packet.messageType == .EncryptedPacket,
		fmt.tprintf("expected a sealed refusal after auth, got %v", packet.messageType),
	)
	disconnect := routerPollDisconnect(h)
	assert(
		disconnect.peerId == peerID,
		fmt.tprintf("expected peer %d to be disconnected, got %d", peerID, disconnect.peerId),
	)
}

// Hands the router a hello and expects "Unsupported protocol version" and a disconnect.
@(private = "file")
routerHandshakeExpectVersionRefusal :: proc(h: ^RouterTestHarness, peerID: u32, hello: $T) {
	h.state.connectedPeers[peerID] = true
	MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
	helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
	assert(helloOK, "expected ClientHello to encode")
	defer delete(helloBytes)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = helloBytes},
	)
	routerHandshakeExpectRefusal(h, peerID, "Unsupported protocol version")
}

// A client of another protocol version is told so readably: neither side has keys then, and the
// two may not even agree on how to make them (protocol 46, #290). Older and newer alike, whatever
// else is in their hello.
@(test)
testMainRouterRefusesAnotherVersionReadably :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	for version, index in ([2]common.ProtocolVersion{
		common.protocolVersion - 1,
		common.protocolVersion + 1,
	}) {
		routerHandshakeExpectVersionRefusal(
			&h,
			u32(index + 1),
			common.ClientHello{version = version},
		)
	}

	// Protocol 55's hello, with a real ML-KEM key's length (testHelloVersionsAreReadAcrossVersions
	// in common compares these fields with the bytes of that version).
	routerHandshakeExpectVersionRefusal(
		&h,
		3,
		struct {
			version:                  u32,
			nickname:                 string,
			clientDeviceKey:          [32]u8,
			clientEphemeralPublicKey: [32]u8,
			clientKemPublicKey:       [1184]u8,
		} {
			version = 55,
			nickname = "router-tester",
			clientDeviceKey = 1,
			clientEphemeralPublicKey = 2,
			clientKemPublicKey = 3,
		},
	)
	// The last version whose sign-in answer was readable; it named the key differently.
	routerHandshakeExpectVersionRefusal(
		&h,
		4,
		struct {
			version:                 u32,
			nickname:                string,
			clientIdentityPublicKey: [32]u8,
		}{version = 43, nickname = "router-tester", clientIdentityPublicKey = 1},
	)
	// One that nobody has written yet, whose keys have another type and size: that must not hide
	// from its client that it is the version.
	routerHandshakeExpectVersionRefusal(
		&h,
		5,
		struct {
			version:                  u32,
			clientEphemeralPublicKey: string,
			clientKemPublicKey:       [1568]u8,
			suites:                   [3]int,
		}{version = common.protocolVersion + 7, clientEphemeralPublicKey = "x448"},
	)
}

// The reason of an unencrypted refusal is logged once per connection (protocol 46, #290): the
// client cannot show it. The mark stays through a new ClientHello, so a peer that goes on
// sending cannot flood the log. A sealed refusal and the handshake rate limit's (logged with
// its address at debug level) leave no mark.
@(test)
testMainRouterLogsAnUnsealedRefusalOncePerConnection :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	marked :: proc(h: ^RouterTestHarness, peerID: u32) -> bool {
		session, ok := MainRouterState_getPeerSession(&h.state, peerID)
		assert(ok, "expected the peer's session")
		return session.unsealedRefusalLogged
	}
	peerID := u32(1)
	h.state.connectedPeers[peerID] = true
	MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
	MainRouterState_sendAuthFailure(
		&h.pm,
		&h.state,
		peerID,
		common.HANDSHAKE_ADDRESS_RATE_MESSAGE,
	)
	routerTestDropNetworkSend(&h)
	assert(!marked(&h, peerID), "expected the rate limit's refusal left to its own log line")

	// A packet that is no CBOR, twice, then a hello the server refuses for its key: the client
	// is answered each time, the log only the first.
	garbage := []u8{0xff}
	for _ in 0 ..< 2 {
		MainRouterState_handleNetworkDataReceived(
			&h.pm,
			&h.state,
			NetworkDataReceived{peerId = peerID, channel = .Chat, data = garbage},
		)
		routerHandshakeExpectRefusal(&h, peerID, "Invalid CBOR packet")
		assert(marked(&h, peerID), "expected the refusal marked as logged")
	}
	hello := common.ClientHello {
		version = common.protocolVersion,
	}
	hello.clientKemPublicKey = 0xff
	helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
	assert(helloOK, "expected ClientHello to encode")
	defer delete(helloBytes)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = helloBytes},
	)
	routerHandshakeExpectRefusal(&h, peerID, "Invalid key exchange key")
	assert(marked(&h, peerID), "expected the mark to outlive a new ClientHello")

	// Sealed: the client shows the reason itself.
	signedInPeerID := u32(2)
	h.state.connectedPeers[signedInPeerID] = true
	MainRouterState_setPeerSession(&h.state, signedInPeerID, RouterPeerSession_init())
	clientTransport := routerCompleteHandshake(&h, signedInPeerID)
	defer common.TransportState_deinit(&clientTransport)
	MainRouterState_sendProtocolError(&h.pm, &h.state, signedInPeerID, "Not a room member")
	routerTestDropNetworkSend(&h)
	assert(!marked(&h, signedInPeerID), "expected a sealed refusal not logged")
}

@(private = "file")
routerTestDropNetworkSend :: proc(h: ^RouterTestHarness) {
	send := routerPollNetworkSend(h)
	delete(send.data)
}

// Reads a readable ServerAuthFailure with this message, the disconnect after it, and nothing for
// the database; the session is left without keys and without a second try.
@(private = "file")
routerHandshakeExpectAuthFailure :: proc(h: ^RouterTestHarness, peerID: u32, expected: string) {
	send := routerPollNetworkSend(h)
	defer delete(send.data)
	packet := routerDecodePacketBytes(send.data)
	defer delete(packet.payload)
	assert(
		packet.messageType == .ServerAuthFailure,
		fmt.tprintf("expected a readable ServerAuthFailure, got %v", packet.messageType),
	)
	failure: common.ServerAuthFailurePayload
	assert(cbor.unmarshal(packet.payload, &failure) == nil, "expected the failure payload")
	defer delete(failure.message)
	assert(
		failure.message == expected,
		fmt.tprintf("expected the refusal %q, got %q", expected, failure.message),
	)
	assert(routerPollDisconnect(h).peerId == peerID, "expected the peer disconnected")
	routerTestExpectNoDatabaseQuery(h, "expected no account looked up")
	stored := h.state.peerSessions[peerID]
	zero: common.ServerHandshake
	assert(
		!common.TransportState_hasKeys(&stored.transport) &&
		stored.transport.phase == .Failed &&
		stored.handshake == zero &&
		stored.clientNickname == "" &&
		stored.clientIdentityPublicKey == {} &&
		stored.clientDeviceKey == {},
		"expected no keys, no handshake and nobody's name from a refused identity",
	)
}

// A ClientAuthRequest that does not open, or whose device did not sign it, is refused readably,
// because the session has no keys, and before the database is asked: the refusal cannot say
// anything about an account. It is also the only one a hello gets.
@(test)
testMainRouterRefusesABadIdentityBeforeItHasKeys :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	private, public, identityOK := common.generateIdentityKeyPair()
	otherPrivate, _, otherOK := common.generateIdentityKeyPair()
	assert(identityOK && otherOK, "expected client identity keys")
	identity := common.ClientIdentityPayload {
		nickname = "router-tester",
		clientDeviceKey = common.DevicePublicKeyBytes(public),
		claims = {accountKey = public},
	}

	connect :: proc(h: ^RouterTestHarness, peerID: u32) -> ^RouterTestHello {
		h.state.connectedPeers[peerID] = true
		MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
		return routerTestHello(h, peerID)
	}

	// Somebody without the session's keys.
	client := connect(&h, 1)
	defer RouterTestHello_delete(client)
	routerTestSendAuthRequest(&h, 1, {})
	routerHandshakeExpectAuthFailure(&h, 1, "the client's identity does not open")
	// The good one comes too late: it would open, had there not been a first.
	late := routerTestSendIdentity(&h, 1, client, private, identity)
	defer common.TransportState_deinit(&late)
	routerHandshakeExpectRefusal(&h, 1, "Unexpected ClientAuthRequest")
	routerTestExpectNoDatabaseQuery(&h, "expected no second try for a hello")

	// The keys are right and the device is somebody else's.
	thief := connect(&h, 2)
	defer RouterTestHello_delete(thief)
	thiefTransport := routerTestSendIdentity(&h, 2, thief, otherPrivate, identity)
	defer common.TransportState_deinit(&thiefTransport)
	routerHandshakeExpectAuthFailure(&h, 2, "invalid client auth signature")

	// A recorded sign-in, to a new connection that repeats its hello: the server's half is new.
	recorded := connect(&h, 3)
	defer RouterTestHello_delete(recorded)
	hello := recorded.hello
	request, keys, sealOK := common.answerServerHello(
		recorded.verified,
		&recorded.ephemeral,
		&recorded.kem,
		private,
		identity,
	)
	assert(sealOK, "expected the client to seal its identity")
	common.DirectionalTransportKeys_wipe(&keys)
	h.state.connectedPeers[4] = true
	MainRouterState_setPeerSession(&h.state, 4, RouterPeerSession_init())
	helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
	assert(helloOK, "expected ClientHello to encode")
	defer delete(helloBytes)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = 4, channel = .Chat, data = helloBytes},
	)
	routerTestDropNetworkSend(&h)
	routerTestSendAuthRequest(&h, 4, request)
	routerHandshakeExpectAuthFailure(&h, 4, "the client's identity does not open")
}

// Until the client says who it is, the session is nobody's, and nothing the server keeps for it
// could say more. Afterwards nothing of the handshake is left.
@(test)
testMainRouterKnowsNobodyBeforeTheIdentity :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.state.connectedPeers[1] = true
	MainRouterState_setPeerSession(&h.state, 1, RouterPeerSession_init())
	client := routerTestHello(&h, 1)
	defer RouterTestHello_delete(client)
	private, public, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a client identity key")

	before := h.state.peerSessions[1]
	zero: common.ServerHandshake
	assert(
		before.transport.phase == .AwaitingClientIdentity &&
		before.handshake != zero &&
		before.clientNickname == "" &&
		before.clientDeviceKey == {} &&
		before.clientIdentityPublicKey == {},
		"expected nobody's name before the identity",
	)
	transport := routerTestSendIdentity(
		&h,
		1,
		client,
		private,
		common.ClientIdentityPayload {
			nickname = "router-tester",
			clientDeviceKey = common.DevicePublicKeyBytes(public),
			claims = {accountKey = public},
		},
	)
	defer common.TransportState_deinit(&transport)
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	after := h.state.peerSessions[1]
	assert(
		after.handshake == zero &&
		after.clientNickname == "router-tester" &&
		after.clientIdentityPublicKey == public,
		"expected the identity in the session and nothing of the handshake",
	)
}

// #419: a connection has HAYCHAT_SIGN_IN_SECONDS to sign in, whatever it does with them. A new
// ClientHello does not start them again.
@(test)
testMainRouterEndsConnectionsThatDoNotSignIn :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	limit := h.pm.config.signInLimit

	// 1 says nothing, 2 stops after its second hello.
	connected: [2]time.Tick
	for index in 0 ..< len(connected) {
		peerID := u32(index + 1)
		assert(
			mainLoopHandleMessage(&h.pm, &h.state, NetworkPeerConnected{peerId = peerID}),
			"expected the loop to go on",
		)
		session, _ := MainRouterState_getPeerSession(&h.state, peerID)
		connected[index] = session.connectedAt
		assert(connected[index] != {}, "expected the connection's time to run")
	}
	for _ in 0 ..< 2 {
		if session, ok := &h.state.peerSessions[2]; ok {
			session.transport.phase = .Failed // the router takes another hello after a failure only
		}
		hello := routerTestHello(&h, 2)
		RouterTestHello_delete(hello)
	}
	session, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(session.connectedAt == connected[1], "expected a hello not to restart the time")

	MainRouterState_expireSignIns(&h.pm, &h.state, time.tick_add(connected[0], limit - 1))
	routerTestExpectNoNetworkMessage(&h, "a connection that still has time")
	MainRouterState_expireSignIns(&h.pm, &h.state, time.tick_add(connected[0], limit))
	routerHandshakeExpectTimedOut(&h, 1)
	MainRouterState_expireSignIns(&h.pm, &h.state, time.tick_add(connected[1], limit))
	routerHandshakeExpectTimedOut(&h, 2)
	MainRouterState_expireSignIns(&h.pm, &h.state, time.tick_add(connected[1], 2 * limit))
	routerTestExpectNoNetworkMessage(&h, "connections that were told already")
}

// Reads the refusal of a session that has no keys: a plaintext ServerAuthFailure, then the
// disconnect.
@(private = "file")
routerHandshakeExpectTimedOut :: proc(h: ^RouterTestHarness, peerID: u32) {
	send := routerPollNetworkSend(h)
	defer delete(send.data)
	packet := routerDecodePacketBytes(send.data)
	defer delete(packet.payload)
	failure: common.ServerAuthFailurePayload
	assert(
		send.peerId == peerID &&
		packet.messageType == .ServerAuthFailure &&
		cbor.unmarshal(packet.payload, &failure) == nil,
		fmt.tprintf("expected peer %d refused, got %v to %d", peerID, packet, send.peerId),
	)
	defer delete(failure.message)
	assert(
		failure.message == common.SIGN_IN_TIMED_OUT_MESSAGE,
		fmt.tprintf("expected the time named, got %q", failure.message),
	)
	assert(routerPollDisconnect(h).peerId == peerID, "expected the peer disconnected")
}

// #419: the time ends for a sign-in that waits for the database too. An answer that comes later
// signs nobody in, and an account that it created is announced all the same (#166).
@(test)
testMainRouterEndsSignInsThatWaitForTheDatabase :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	bob := routerCompleteHandshake(&h, 1, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	routerRegistrationTestDrainNetwork(&h, []RouterTestPeer{{peerID = 1, transport = &bob}})

	mainLoopHandleMessage(&h.pm, &h.state, NetworkPeerConnected{peerId = 2})
	signIn := routerTestSignIn(&h, 2, "frank")
	defer common.TransportState_deinit(&signIn.transport)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	session, _ := MainRouterState_getPeerSession(&h.state, 2)
	MainRouterState_expireSignIns(
		&h.pm,
		&h.state,
		time.tick_add(session.connectedAt, h.pm.config.signInLimit),
	)
	refusal := routerTestOpenInnerPacket(&h, &signIn.transport)
	defer delete(refusal.payload)
	assert(refusal.messageType == .ServerAuthFailure, "expected a sealed refusal")
	assert(routerPollDisconnect(&h).peerId == 2, "expected the peer disconnected")

	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseUserIdentityResult {
				userId = 6,
				nickname = strings.clone("frank"),
				created = true,
				device = {historyId = routerTestHistoryID()},
			},
		},
	)
	late, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(
		!late.isAuthenticated && late.transport.phase == .Failed,
		"expected the late answer to sign nobody in",
	)
	news := routerTestOpenInnerPacket(&h, &bob)
	defer delete(news.payload)
	assert(
		news.messageType == .ServerUserUpdated,
		fmt.tprintf("expected bob to hear of the new account, got %v", news.messageType),
	)
	routerTestExpectNoNetworkMessage(&h, "anything to the session that is over")
}

// #419: a sign-up form and device lists have a time of their own, and a member needs none.
@(test)
testMainRouterSignInTimeLeavesOthersAlone :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.signUpLimit = 30 * time.Second
	now := time.tick_now()

	member, registering, bringing :=
		RouterPeerSession_init(), RouterPeerSession_init(), RouterPeerSession_init()
	member.isAuthenticated = true
	registering.isRegistering, registering.registeringSince = true, now
	bringing.isBringingLists, bringing.bringingListsSince = true, now
	for session, index in ([]RouterPeerSession{member, registering, bringing}) {
		stored := session
		stored.connectedAt = now
		MainRouterState_setPeerSession(&h.state, u32(index + 1), stored)
	}
	MainRouterState_expireSignIns(&h.pm, &h.state, time.tick_add(now, time.Hour))
	routerTestExpectNoNetworkMessage(&h, "sessions that the time is not for")

	// HAYCHAT_SIGN_UP_SECONDS is the form's.
	MainRouterState_expireRegisteringSessions(
		&h.pm,
		&h.state,
		time.tick_add(now, 30 * time.Second - 1),
	)
	assert(MainRouterState_registeringSessionCount(&h.state) == 2, "expected the form to have time")
	MainRouterState_expireRegisteringSessions(&h.pm, &h.state, time.tick_add(now, 30 * time.Second))
	assert(MainRouterState_registeringSessionCount(&h.state) == 1, "expected the form's time over")
}
