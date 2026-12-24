package server

import "../common"
import "core:crypto/ecdh"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// Transport v5 (protocol 38, #245): what the router refuses before a session has keys.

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
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	_, identityPublic, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a client identity key")
	ephemeral, ephemeralPublic, ephemeralOK := common.generateKeyExchangeKeyPair()
	assert(ephemeralOK, "expected a client ephemeral key")
	defer ecdh.private_key_clear(&ephemeral)
	hello := common.ClientHello {
		version                  = common.protocolVersion,
		nickname                 = "router-tester",
		clientDeviceKey          = common.DevicePublicKeyBytes(identityPublic),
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

// The name in a hello has the length of a display name in bytes. What it is as a name is decided
// after the handshake (databaseExecuteUserIdentityResolution).
@(test)
testMainRouterChecksTheLengthOfTheName :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	hello := common.ClientHello {
		version = common.protocolVersion,
	}
	// Past the length, a hello without keys is refused for its key.
	for index in 0 ..< len(hello.clientKemPublicKey) {
		hello.clientKemPublicKey[index] = 0xff
	}
	names := [?][2]string {
		{"", "Invalid nickname length"},
		{"A", "Invalid nickname length"},
		{"Al", "Invalid key exchange key"},
		{"李明", "Invalid key exchange key"},
		{
			strings.repeat("a", common.NICKNAME_MAX_BYTES, context.temp_allocator),
			"Invalid key exchange key",
		},
		{
			strings.repeat("a", common.NICKNAME_MAX_BYTES + 1, context.temp_allocator),
			"Invalid nickname length",
		},
	}
	for name, index in names {
		peerID := u32(index + 1)
		h.state.connectedPeers[peerID] = true
		MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
		hello.nickname = name[0]
		helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
		assert(helloOK, "expected ClientHello to encode")
		defer delete(helloBytes)
		MainRouterState_handleNetworkDataReceived(
			&h.pm,
			&h.state,
			NetworkDataReceived{peerId = peerID, channel = .Chat, data = helloBytes},
		)
		routerHandshakeExpectRefusal(&h, peerID, name[1])
	}
}

// A peer without session keys cannot hand the router more than PRE_AUTH_PACKET_MAX_BYTES; the
// router refuses it before decoding. An authenticated session's packets are not bound by it.
@(test)
testMainRouterBoundsPreAuthPackets :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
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

// A client of another protocol version is told so readably: neither side has keys then, and the
// two may not even agree on how to make them (protocol 46, #290). Older and newer alike.
@(test)
testMainRouterRefusesAnotherVersionReadably :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	versions := []common.ProtocolVersion {
		43, // the last one whose sign-in answer was readable
		common.protocolVersion - 1,
		common.protocolVersion + 1,
	}
	for version, index in versions {
		peerID := u32(index + 1)
		h.state.connectedPeers[peerID] = true
		MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
		hello := common.ClientHello {
			version  = version,
			nickname = "router-tester",
		}
		helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
		assert(helloOK, "expected ClientHello to encode")
		defer delete(helloBytes)
		MainRouterState_handleNetworkDataReceived(
			&h.pm,
			&h.state,
			NetworkDataReceived{peerId = peerID, channel = .Chat, data = helloBytes},
		)
		routerHandshakeExpectRefusal(&h, peerID, "Unsupported protocol version")
	}
}

// The reason of an unencrypted refusal is logged once per connection (protocol 46, #290): the
// client cannot show it. The mark stays through a new ClientHello, so a peer that goes on
// sending cannot flood the log. A sealed refusal and the handshake rate limit's (logged with
// its address at debug level) leave no mark.
@(test)
testMainRouterLogsAnUnsealedRefusalOncePerConnection :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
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
		version  = common.protocolVersion,
		nickname = "router-tester",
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

// A ClientAuthRequest whose signature does not verify is refused readably, because the server
// derives no keys for it, and before the database is asked: the refusal cannot say anything
// about an account.
@(test)
testMainRouterRefusesABadSignatureBeforeItHasKeys :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	peerID := u32(1)
	_, identityPublic, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a client identity key")
	session := RouterPeerSession_init()
	session.clientNickname = strings.clone("router-tester")
	session.clientIdentityPublicKey = identityPublic
	session.transport.phase = .AwaitingChallengeResponse
	MainRouterState_setPeerSession(&h.state, peerID, session)
	authBytes, authOK := common.buildPacketBytes(
		.ClientAuthRequest,
		common.ClientAuthRequestPayload{},
	)
	assert(authOK, "expected ClientAuthRequest to encode")
	defer delete(authBytes)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = authBytes},
	)

	send := routerPollNetworkSend(&h)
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
		failure.message == "invalid client auth signature",
		fmt.tprintf("expected the signature refused, got %q", failure.message),
	)
	assert(routerPollDisconnect(&h).peerId == peerID, "expected the peer disconnected")
	routerTestExpectNoDatabaseQuery(&h, "expected no account looked up for a bad signature")
	stored, _ := MainRouterState_getPeerSession(&h.state, peerID)
	assert(
		!common.TransportState_hasKeys(&stored.transport),
		"expected no keys for a bad signature",
	)
}
