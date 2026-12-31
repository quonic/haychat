package server

import "../common"
import "core:bytes"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"

// Protocol 46 (#290): from the moment a session has its keys everything the server says to it
// is sealed, the answer to its sign-in first. These tests read what the router hands the
// network thread, which is what goes on the wire.

// One session seen from the wire: the client's end of its transport, and how many control
// packets went each way. Both counters start at 0 with the keys, and only the receiver's strict
// check (TransportState_checkReceiveSequence) lets a packet through, so a packet that opens
// here proves its number was neither used before nor skipped.
@(private = "file")
SignInWire :: struct {
	h:          ^RouterTestHarness,
	peerID:     u32,
	transport:  common.TransportState,
	fromServer: u64,
	fromClient: u64,
	// The size of the last packet from the server, as it went out.
	lastSize:   int,
}

@(private = "file")
signInWireBegin :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	nickname: string,
	registering := false,
) -> SignInWire {
	h.state.connectedPeers[peerID] = true
	MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
	signIn := routerTestSignIn(h, peerID, nickname, registering)
	return SignInWire{h = h, peerID = peerID, transport = signIn.transport}
}

// Answers the queued identity statement (result is handed over).
@(private = "file")
signInWireAnswerIdentity :: proc(
	h: ^RouterTestHarness,
	result: common.DatabaseUserIdentityResult,
) {
	query := routerPollDatabaseQuery(h)
	defer IPC__database_query_request_deinit(query.request)
	_, isIdentity := query.request.(common.DatabaseUserIdentityRequest)
	assert(isIdentity, "expected the identity statement")
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
}

// Reads the server's next packet to the client: it must be an EncryptedPacket with the next
// sequence number, hold none of hidden readable, and open to messageType. The caller frees the
// payload.
@(private = "file")
signInWireExpect :: proc(
	wire: ^SignInWire,
	messageType: common.MessageType,
	hidden: []string = nil,
) -> common.Packet {
	send := routerPollNetworkSend(wire.h)
	defer delete(send.data)
	assert(send.peerId == wire.peerID, "expected the packet for this peer")
	wire.lastSize = len(send.data)
	// The field names a readable payload would show, and what this one carries. (Not "message":
	// the envelope around a sealed packet has a "messageType".)
	names := []string{"userId", "isAdmin", "nickname", "registrationMode", "status"}
	for text in names {
		assert(
			!bytes.contains(send.data, transmute([]u8)text),
			fmt.tprintf("expected %v not to show the field %q", messageType, text),
		)
	}
	for text in hidden {
		assert(
			!bytes.contains(send.data, transmute([]u8)text),
			fmt.tprintf("expected %v not to show %q on the wire", messageType, text),
		)
	}
	outer := routerDecodePacketBytes(send.data)
	defer delete(outer.payload)
	assert(
		outer.messageType == .EncryptedPacket,
		fmt.tprintf("expected %v sealed, got a readable %v", messageType, outer.messageType),
	)
	envelope: common.EncryptedPacket
	assert(cbor.unmarshal(outer.payload, &envelope) == nil, "expected the sealed envelope")
	defer delete(envelope.ciphertext)
	assert(
		envelope.sequence == wire.fromServer,
		fmt.tprintf(
			"expected %v with sequence %d, got %d",
			messageType,
			wire.fromServer,
			envelope.sequence,
		),
	)
	inner, openOK := common.openPacketForSession(&wire.transport, outer)
	assert(openOK, fmt.tprintf("expected the client to open %v", messageType))
	assert(
		inner.messageType == messageType,
		fmt.tprintf("expected %v, got %v", messageType, inner.messageType),
	)
	wire.fromServer += 1
	return inner
}

// Seals one message as the client and hands it to the router, which must take its number.
@(private = "file")
signInWireSend :: proc(wire: ^SignInWire, messageType: common.MessageType, payload: any) {
	assert(
		wire.transport.controlSend.nextSequence == wire.fromClient,
		"expected the client's counter to match what it sent",
	)
	routerTestSendSealed(wire.h, &wire.transport, wire.peerID, messageType, payload)
	wire.fromClient += 1
	session, ok := MainRouterState_getPeerSession(&wire.h.state, wire.peerID)
	assert(
		ok && session.transport.controlReceive.nextSequence == wire.fromClient,
		fmt.tprintf("expected the server to have opened %d packets", wire.fromClient),
	)
}

// The server's stored counter equals what it sent: no copy of the session written back later
// has rewound it.
@(private = "file")
signInWireExpectCounters :: proc(wire: ^SignInWire) {
	session, ok := MainRouterState_getPeerSession(&wire.h.state, wire.peerID)
	assert(ok, "expected the session")
	assert(
		session.transport.controlSend.nextSequence == wire.fromServer &&
		session.transport.controlReceive.nextSequence == wire.fromClient,
		fmt.tprintf(
			"expected the counters %d and %d, got %d and %d",
			wire.fromServer,
			wire.fromClient,
			session.transport.controlSend.nextSequence,
			session.transport.controlReceive.nextSequence,
		),
	)
}

// Signed in: ServerAuthSuccess is the server's packet 0, the client's first request its packet
// 0, and the answer the server's packet 1.
@(test)
testSignInAnswerIsSealedAndCountsFromZero :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	wire := signInWireBegin(&h, 1, "alice-asks")
	defer common.TransportState_deinit(&wire.transport)
	signInWireAnswerIdentity(
		&h,
		{userId = 42, isAdmin = true, nickname = strings.clone("alice-account")},
	)
	success := signInWireExpect(&wire, .ServerAuthSuccess, {"alice-account"})
	delete(success.payload)
	routerPollSessionOpens(&h)
	signInWireExpectCounters(&wire)

	signInWireSend(&wire, .ClientListRooms, common.ClientListRoomsPayload{})
	rooms := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(rooms.request)
	MainRouterState_sendProtocolError(&h.pm, &h.state, 1, "second")
	second := signInWireExpect(&wire, .ServerProtocolError, {"second"})
	delete(second.payload)
	signInWireExpectCounters(&wire)
}

// Registration required, refused once, then registered in the same session: one counter for
// the whole sign-up and the signed-in session after it.
@(test)
testSignUpAnswersAreSealedAndKeepCounting :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	wire := signInWireBegin(&h, 1, "carol", registering = true)
	defer common.TransportState_deinit(&wire.transport)
	signInWireAnswerIdentity(&h, {needsRegistration = true, registrationMode = .InviteOnly})
	required := signInWireExpect(
		&wire,
		.ServerRegistrationRequired,
		{common.REGISTRATION_REQUIRED_MESSAGE},
	)
	delete(required.payload)

	signInWireSend(
		&wire,
		.ClientRegister,
		common.ClientRegisterRequest{inviteCode = "not-a-code"},
	)
	refused := signInWireExpect(
		&wire,
		.ServerRegisterResponse,
		{common.INVITE_CODE_INVALID_MESSAGE},
	)
	delete(refused.payload)
	signInWireExpectCounters(&wire)

	code: common.InviteCodeBytes
	code[0] = 7
	text := common.formatInviteCode(code)
	defer delete(text)
	signInWireSend(&wire, .ClientRegister, common.ClientRegisterRequest{inviteCode = text})
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Created,
				userId = 77,
				nickname = strings.clone("carol-account"),
			},
		},
	)
	created := signInWireExpect(&wire, .ServerRegisterResponse, {"carol-account"})
	delete(created.payload)
	routerPollSessionOpens(&h)
	signInWireSend(&wire, .ClientListRooms, common.ClientListRoomsPayload{})
	rooms := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(rooms.request)
	signInWireExpectCounters(&wire)
}

// Registration required, the request pending, then approved live through a second identity
// statement: the session signs in without a new handshake and without starting over.
@(test)
testLiveApprovalKeepsCounting :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	wire := signInWireBegin(&h, 1, "dave", registering = true)
	defer common.TransportState_deinit(&wire.transport)
	signInWireAnswerIdentity(&h, {needsRegistration = true, registrationMode = .InviteApproval})
	required := signInWireExpect(&wire, .ServerRegistrationRequired)
	delete(required.payload)

	code: common.InviteCodeBytes
	code[0] = 9
	text := common.formatInviteCode(code)
	defer delete(text)
	signInWireSend(
		&wire,
		.ClientRegister,
		common.ClientRegisterRequest{inviteCode = text, reason = "let me in"},
	)
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	session, _ := MainRouterState_getPeerSession(&h.state, 1)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Pending,
				request = {
					id = 9,
					status = .Pending,
					identityPublicKey = session.clientIdentityPublicKey,
				},
				pendingCount = 1,
			},
		},
	)
	pending := signInWireExpect(&wire, .ServerRegisterResponse)
	delete(pending.payload)
	// A keepalive while it waits takes a number of its own.
	signInWireSend(&wire, .Ping, common.ClientListRoomsPayload{})

	MainRouterState_settleRegisteringApplicants(
		&h.pm,
		&h.state,
		{
			id = 9,
			status = .Approved,
			identityPublicKey = session.clientIdentityPublicKey,
		},
	)
	signInWireAnswerIdentity(&h, {userId = 78, nickname = strings.clone("dave")})
	created := signInWireExpect(&wire, .ServerRegisterResponse)
	delete(created.payload)
	routerPollSessionOpens(&h)
	signInWireSend(&wire, .ClientListRooms, common.ClientListRoomsPayload{})
	rooms := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(rooms.request)
	signInWireExpectCounters(&wire)
}

// Refused and banned sign-ins: the reason is the server's packet 0, sealed. After it the
// session is over: whatever the client still sends is answered by nothing at all, neither
// sealed nor readable.
@(test)
testRefusedSignInsAreSealedAndThenSilent :: proc(t: ^testing.T) {
	routerTestLock(t)

	Refusal :: struct {
		banned:   bool,
		reason:   string,
		expected: string,
	}
	longest := strings.repeat("r", common.ADMIN_REASON_MAX_BYTES, context.temp_allocator)
	refusals := []Refusal {
		{false, "", "user identity is unavailable"},
		{true, "", SERVER_BANNED_MESSAGE},
		{true, "sold-the-llama", "This account is banned from this server: sold-the-llama"},
		{true, longest, fmt.tprintf("This account is banned from this server: %s", longest)},
	}
	// Protocol 56 (#290): neither a ban nor the length of its reason shows in the packet's size.
	refusedSize := 0
	for refusal in refusals {
		h := routerTestHarness_init()
		defer routerTestHarness_deinit(&h)
		wire := signInWireBegin(&h, 1, "mallory")
		defer common.TransportState_deinit(&wire.transport)
		signInWireAnswerIdentity(
			&h,
			{
				userId = refusal.banned ? 43 : 0,
				banned = refusal.banned,
				banReason = strings.clone(refusal.reason),
			},
		)
		packet := signInWireExpect(
			&wire,
			.ServerAuthFailure,
			{"banned", "sold-the-llama", "unavailable"},
		)
		defer delete(packet.payload)
		if refusedSize == 0 {
			refusedSize = wire.lastSize
		}
		assert(
			wire.lastSize == refusedSize,
			fmt.tprintf(
				"expected every refusal in %d bytes, got %d for %q",
				refusedSize,
				wire.lastSize,
				refusal.expected,
			),
		)
		failure: common.ServerAuthFailurePayload
		assert(cbor.unmarshal(packet.payload, &failure) == nil, "expected the failure payload")
		defer delete(failure.message)
		assert(
			failure.message == refusal.expected,
			fmt.tprintf("expected %q, got %q", refusal.expected, failure.message),
		)
		assert(routerPollDisconnect(&h).peerId == 1, "expected the peer disconnected")

		routerTestSendSealed(&h, &wire.transport, 1, .Ping, common.ClientListRoomsPayload{})
		assert(
			routerPollDisconnect(&h).peerId == 1,
			"expected nothing but another disconnect for a session that is over",
		)
		routerTestExpectNoNetworkMessage(&h, "expected no words after the refusal")
		signInWireExpectCounters(&wire)
	}
}

// The form follows from the session, whatever the message: every message type is sealed for a
// session with keys, signed in or not; nothing goes to a session that ended; and a session
// without keys gets only the handshake's messages.
@(test)
testPacketFormFollowsTheSession :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	wire := signInWireBegin(&h, 1, "alice")
	defer common.TransportState_deinit(&wire.transport)
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	withoutKeys := u32(2)
	h.state.connectedPeers[withoutKeys] = true
	MainRouterState_setPeerSession(&h.state, withoutKeys, RouterPeerSession_init())

	payload := common.ServerAuthFailurePayload{message = "any"}
	readable := 0
	for messageType in common.MessageType {
		assert(
			MainRouterState_sendPeerMessage(&h.pm, &h.state, 1, messageType, payload),
			fmt.tprintf("expected %v sent to a session with keys", messageType),
		)
		sealed := signInWireExpect(&wire, messageType)
		delete(sealed.payload)

		#partial switch messageType {
		case .ServerHello, .ServerAuthFailure, .ServerProtocolError:
			assert(
				MainRouterState_sendPeerMessage(&h.pm, &h.state, withoutKeys, messageType, payload),
				fmt.tprintf("expected %v sent during the handshake", messageType),
			)
			send := routerPollNetworkSend(&h)
			defer delete(send.data)
			packet := routerDecodePacketBytes(send.data)
			defer delete(packet.payload)
			assert(packet.messageType == messageType, "expected the handshake message readable")
			readable += 1
		case:
			assert(
				!MainRouterState_isHandshakeMessage(messageType),
				fmt.tprintf("expected %v never allowed out readable", messageType),
			)
		}
	}
	// Each refused packet logs a line, so only the ones that used to go out readable are sent.
	for messageType in ([]common.MessageType{.ServerAuthSuccess, .ServerRegistrationRequired}) {
		assert(
			!MainRouterState_sendPeerMessage(&h.pm, &h.state, withoutKeys, messageType, payload),
			fmt.tprintf("expected %v never sent readable", messageType),
		)
	}
	routerTestExpectNoNetworkMessage(&h, "expected nothing sent without keys")
	assert(readable == 3, "expected exactly the handshake's three messages readable")
	signInWireExpectCounters(&wire)

	// Ended: the keys are still there, and nothing goes out in either form.
	if session, ok := &h.state.peerSessions[1]; ok {
		session.transport.phase = .Failed
	}
	assert(
		!MainRouterState_sendPeerMessage(&h.pm, &h.state, 1, .ServerAuthFailure, payload),
		"expected nothing sent to a session that ended",
	)
	// Marked signed in or registering without keys: a bug, never a readable packet.
	for registering in ([]bool{false, true}) {
		if session, ok := &h.state.peerSessions[withoutKeys]; ok {
			session.isRegistering = registering
			session.isAuthenticated = !registering
		}
		assert(
			!MainRouterState_sendPeerMessage(
				&h.pm,
				&h.state,
				withoutKeys,
				.ServerProtocolError,
				payload,
			),
			"expected nothing sent to a session that lost its keys",
		)
	}
	routerTestExpectNoNetworkMessage(&h, "expected nothing sent")
	if session, ok := &h.state.peerSessions[withoutKeys]; ok {
		session.isRegistering = false
	}
}
