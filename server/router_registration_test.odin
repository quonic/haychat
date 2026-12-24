package server

import "../common"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Registration in the router (protocol 25, #43 G1): the D12 handshake, the registering gate,
// the D13 limits, live completion (D14) and the D17 presence filter. The database is stubbed:
// each test answers the queued DatabaseQuery itself.

// A client that got ServerRegistrationRequired: its active transport and identity key.
RouterRegistrationTestClient :: struct {
	peerID:    u32,
	transport: common.TransportState,
	publicKey: common.IdentityPublicKeyBytes,
}

// Runs ClientHello .. ClientAuthRequest for peerID (registering as given), answers the identity
// statement with needsRegistration, and checks the plaintext ServerRegistrationRequired.
routerRegistrationTestBegin :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	nickname := "applicant",
	registering := true,
	mode := common.RegistrationMode.InviteOnly,
	status := common.RegistrationRequestStatus.None,
	expectRequired := true,
	// #165, #166: answer (owned, handed over) replaces the stubbed needsRegistration result,
	// and disconnectFirst drops the session before the identity statement answers.
	answer: ^common.DatabaseUserIdentityResult = nil,
	disconnectFirst := false,
	// With disconnectFirst: a new connection takes the peer ID before the answer.
	reusePeerID := false,
	// #188: a zeroed key is generated and written back, a set one is signed in with again.
	identityKey: ^common.IdentityPrivateKeyBytes = nil,
) -> RouterRegistrationTestClient {
	if _, ok := h.state.peerSessions[peerID]; !ok {
		h.state.connectedPeers[peerID] = true
		MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
	}
	clientPrivateKey, clientPublicKey, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a client identity key")
	if identityKey != nil {
		if identityKey^ == {} {
			identityKey^ = clientPrivateKey
		} else {
			clientPrivateKey = identityKey^
			clientPublicKey, identityOK = common.identityPublicKeyFromPrivateKey(clientPrivateKey)
			assert(identityOK, "expected the given identity key's public key")
		}
	}
	ephemeralPrivate, ephemeralPublic, ephemeralOK := common.generateKeyExchangeKeyPair()
	assert(ephemeralOK, "expected a client ephemeral key")
	defer ecdh.private_key_clear(&ephemeralPrivate)
	kemPrivate := new(mlkem.Decapsulation_Key)
	defer free(kemPrivate)
	defer mlkem.decapsulation_key_clear(kemPrivate)
	kemPublic, kemOK := common.generateTransportKemKeyPair(kemPrivate)
	assert(kemOK, "expected a client ML-KEM key")

	hello := common.ClientHello {
		version                  = common.protocolVersion,
		nickname                 = nickname,
		clientIdentityPublicKey  = clientPublicKey,
		clientEphemeralPublicKey = ephemeralPublic,
		clientKemPublicKey       = kemPublic,
	}
	helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
	assert(helloOK, "expected ClientHello to encode")
	defer delete(helloBytes)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = helloBytes},
	)
	serverHelloSend := routerPollNetworkSend(h)
	defer delete(serverHelloSend.data)
	serverHelloPacket := routerDecodePacketBytes(serverHelloSend.data)
	defer delete(serverHelloPacket.payload)
	serverHello: common.ServerHello
	assert(cbor.unmarshal(serverHelloPacket.payload, &serverHello) == nil, "expected ServerHello")
	challengeSend := routerPollNetworkSend(h)
	defer delete(challengeSend.data)
	challengePacket := routerDecodePacketBytes(challengeSend.data)
	defer delete(challengePacket.payload)
	challenge: common.ServerAuthChallengePayload
	assert(cbor.unmarshal(challengePacket.payload, &challenge) == nil, "expected a challenge")

	proof := common.buildClientAuthProof(
		challenge.sessionID,
		challenge.challenge,
		nickname,
		clientPublicKey,
		ephemeralPublic,
		kemPublic,
		serverHello.serverIdentityPublicKey,
		serverHello.serverEphemeralPublicKey,
		serverHello.serverKemCiphertext,
	)
	authRequest, signOK := common.signClientAuthRequest(clientPrivateKey, proof)
	assert(signOK, "expected ClientAuthRequest to sign")
	authRequest.registering = registering
	authBytes, authOK := common.buildPacketBytes(.ClientAuthRequest, authRequest)
	assert(authOK, "expected ClientAuthRequest to encode")
	defer delete(authBytes)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = authBytes},
	)

	identityQuery := routerPollDatabaseQuery(h)
	defer IPC__database_query_request_deinit(identityQuery.request)
	identityRequest, identityOK2 := identityQuery.request.(common.DatabaseUserIdentityRequest)
	assert(
		identityOK2 && identityRequest.registering == registering,
		"expected the identity statement to carry registering",
	)
	if disconnectFirst {
		MainRouterState_handlePeerDisconnected(&h.pm, &h.state, peerID)
		if reusePeerID {
			h.state.connectedPeers[peerID] = true
			MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
		}
	}
	result: common.DatabaseUserIdentityResult
	if answer != nil {
		result = answer^
	} else {
		result = {
			needsRegistration = true,
			registrationMode  = mode,
			requestStatus     = status,
			decisionReason    = status == .Declined ? strings.clone("full") : "",
		}
	}
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		identityQuery.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)

	client := RouterRegistrationTestClient {
		peerID    = peerID,
		publicKey = clientPublicKey,
	}
	if !expectRequired {
		return client
	}
	requiredSend := routerPollNetworkSend(h)
	defer delete(requiredSend.data)
	requiredPacket := routerDecodePacketBytes(requiredSend.data)
	defer delete(requiredPacket.payload)
	assert(
		requiredPacket.messageType == .ServerRegistrationRequired,
		fmt.tprintf("expected plaintext ServerRegistrationRequired, got %v", requiredPacket),
	)
	required: common.ServerRegistrationRequiredPayload
	assert(cbor.unmarshal(requiredPacket.payload, &required) == nil, "expected its payload")
	defer common.ServerRegistrationRequiredPayload_deinit(&required)
	assert(
		required.mode == mode && required.status == status && len(required.message) > 0,
		fmt.tprintf("expected the mode and status, got %v", required),
	)

	sharedSecret, secretOK := common.deriveSharedSecret(
		&ephemeralPrivate,
		serverHello.serverEphemeralPublicKey,
	)
	assert(secretOK, "expected a shared secret")
	kemSecret, kemSecretOK := common.transportKemDecapsulate(
		kemPrivate,
		serverHello.serverKemCiphertext,
	)
	assert(kemSecretOK, "expected an ML-KEM shared secret")
	serverProof := common.buildServerHelloProof(
		challenge.sessionID,
		nickname,
		clientPublicKey,
		ephemeralPublic,
		kemPublic,
		serverHello.serverIdentityPublicKey,
		serverHello.serverEphemeralPublicKey,
		serverHello.serverKemCiphertext,
	)
	transcript, transcriptOK := common.deriveHandshakeTranscriptHash(serverProof, proof)
	assert(transcriptOK, "expected a transcript hash")
	keys := common.deriveDirectionalTransportKeys(
		.Client,
		challenge.sessionID,
		kemSecret,
		sharedSecret,
		transcript,
	)
	client.transport = common.TransportState_init(.Client)
	common.TransportState_activate(&client.transport, challenge.sessionID, keys, .Trusted)
	common.DirectionalTransportKeys_wipe(&keys)
	session, _ := MainRouterState_getPeerSession(&h.state, peerID)
	assert(
		session.isRegistering && !session.isAuthenticated,
		"expected the session to be registering",
	)
	return client
}

// Opens the next ServerRegisterResponse for client.
routerRegistrationTestResponse :: proc(
	h: ^RouterTestHarness,
	client: ^RouterRegistrationTestClient,
) -> common.ServerRegisterResponsePayload {
	packet := routerTestOpenInnerPacket(h, &client.transport)
	defer delete(packet.payload)
	assert(
		packet.messageType == .ServerRegisterResponse,
		fmt.tprintf("expected a sealed ServerRegisterResponse, got %v", packet.messageType),
	)
	response: common.ServerRegisterResponsePayload
	assert(cbor.unmarshal(packet.payload, &response) == nil, "expected its payload")
	return response
}

routerRegistrationTestRegister :: proc(
	h: ^RouterTestHarness,
	client: ^RouterRegistrationTestClient,
	code: string,
	reason := "",
) {
	routerTestSendSealed(
		h,
		&client.transport,
		client.peerID,
		.ClientRegister,
		common.ClientRegisterRequest{inviteCode = code, reason = reason},
	)
}

routerRegistrationTestCode :: proc() -> (common.InviteCodeBytes, string) {
	code, ok := common.generateInviteCode()
	assert(ok, "expected a random code")
	return code, common.formatInviteCode(code)
}

// D12: an unknown key on an Invite only server is told to register in plaintext, the
// transport is active on both sides, nothing but ClientRegister and Ping is accepted, and a
// plaintext ClientRegister is refused.
@(test)
testRegistrationHandshakeGatesTheSession :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	client := routerRegistrationTestBegin(&h, 1, registering = false)
	defer common.TransportState_deinit(&client.transport)
	// A Ping is accepted and answered with nothing.
	routerTestSendSealed(&h, &client.transport, 1, .Ping, common.ClientListRoomsPayload{})
	routerTestExpectNoNetworkMessage(&h, "a Ping while registering")
	routerTestExpectNoDatabaseQuery(&h, "a Ping while registering")
	// Anything else ends the session with a sealed protocol error.
	routerTestSendSealed(
		&h,
		&client.transport,
		1,
		.ClientListRooms,
		common.ClientListRoomsPayload{},
	)
	refusal := routerTestOpenInnerPacket(&h, &client.transport)
	defer delete(refusal.payload)
	assert(refusal.messageType == .ServerProtocolError, "expected a sealed protocol error")
	disconnect := routerPollDisconnect(&h)
	assert(disconnect.peerId == 1, "expected the registering session disconnected")
	routerTestExpectNoDatabaseQuery(&h, "an application packet while registering")

	// A plaintext ClientRegister never reaches the database.
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	plain, plainOK := common.buildPacketBytes(
		.ClientRegister,
		common.ClientRegisterRequest{inviteCode = "ABCD"},
	)
	assert(plainOK, "expected the plaintext packet to encode")
	defer delete(plain)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = 2, channel = .Chat, data = plain},
	)
	plainError := routerPollNetworkSend(&h)
	delete(plainError.data)
	assert(routerPollDisconnect(&h).peerId == 2, "expected a plaintext ClientRegister refused")
	routerTestExpectNoDatabaseQuery(&h, "a plaintext ClientRegister")
	assert(
		!MainRouterState_isPlaintextHandshakeResponse(.ServerRegisterResponse) &&
		MainRouterState_isPlaintextHandshakeResponse(.ServerRegistrationRequired),
		"expected ServerRegisterResponse sealed and ServerRegistrationRequired plaintext",
	)
}

// D13: a Created sign-up authenticates the session without a second handshake; the code goes
// to the database only as its hash.
@(test)
testRegistrationCreatedAuthenticatesTheSession :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	client := routerRegistrationTestBegin(&h, 1, nickname = "carol")
	defer common.TransportState_deinit(&client.transport)
	code, text := routerRegistrationTestCode()
	defer delete(text)
	lowered := strings.to_lower(text)
	defer delete(lowered)
	routerRegistrationTestRegister(&h, &client, lowered, "hi")
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	register, registerOK := query.request.(common.DatabaseRegisterRequest)
	assert(
		registerOK &&
		register.hasCode &&
		register.codeHash == common.inviteCodeHash(code) &&
		register.nickname == "carol" &&
		register.reason == "hi" &&
		register.publicKey == client.publicKey,
		fmt.tprintf("expected the sign-up with the code's hash, got %v", query.request),
	)
	// A second ClientRegister while the first is in the database is a violation, not a race.
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Created,
				userId = 77,
				nickname = strings.clone("carol"),
				permissions = {.CreateInvites},
				registrationMode = .InviteOnly,
				isRestricted = true,
			},
		},
	)
	response := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&response)
	assert(
		response.status == .Created &&
		response.auth.userId == 77 &&
		response.auth.nickname == "carol" &&
		response.auth.isRestricted &&
		response.auth.registrationMode == .InviteOnly &&
		.CreateInvites in response.auth.permissions,
		fmt.tprintf("expected Created with the sign-in fields, got %v", response),
	)
	routerPollSessionOpens(&h)
	session, _ := MainRouterState_getPeerSession(&h.state, 1)
	assert(
		session.isAuthenticated && !session.isRegistering && session.authenticatedUserID == 77,
		"expected the session authenticated",
	)
	assert(MainRouterState_userIsRestricted(&h.state, 77), "expected the restricted set updated")

	// The same transport now carries application packets.
	routerTestSendSealed(
		&h,
		&client.transport,
		1,
		.ClientListRooms,
		common.ClientListRoomsPayload{},
	)
	rooms := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(rooms.request)
	_, roomsOK := rooms.request.(common.DatabaseRoomListRequest)
	assert(roomsOK, "expected the room list after Created")
}

// D13: refusals keep the session registering until the fifth, malformed codes never reach the
// database, and a session older than REGISTER_SESSION_SECONDS is ended.
@(test)
testRegistrationAttemptAndTimeLimits :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	client := routerRegistrationTestBegin(&h, 1)
	defer common.TransportState_deinit(&client.transport)
	for attempt in 1 ..= common.REGISTER_ATTEMPTS_MAX {
		routerRegistrationTestRegister(&h, &client, "not-a-code")
		response := routerRegistrationTestResponse(&h, &client)
		defer common.ServerRegisterResponsePayload_deinit(&response)
		assert(
			response.status == .Refused && response.message == common.INVITE_CODE_INVALID_MESSAGE,
			fmt.tprintf("expected attempt %d refused generically, got %v", attempt, response),
		)
		routerTestExpectNoDatabaseQuery(&h, "a malformed code")
	}
	assert(routerPollDisconnect(&h).peerId == 1, "expected the fifth refusal to disconnect")

	// A reason past 500 characters is refused before the database too.
	long := strings.repeat("x", common.REGISTRATION_REASON_MAX_CHARS + 1)
	defer delete(long)
	other := routerRegistrationTestBegin(&h, 2)
	defer common.TransportState_deinit(&other.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &other, text, long)
	tooLong := routerRegistrationTestResponse(&h, &other)
	defer common.ServerRegisterResponsePayload_deinit(&tooLong)
	assert(tooLong.status == .Refused, "expected a long reason refused")
	routerTestExpectNoDatabaseQuery(&h, "a long reason")

	// Time: the sweep ends a session past its ten minutes.
	MainRouterState_expireRegisteringSessions(&h.pm, &h.state, time.tick_now())
	routerTestExpectNoNetworkMessage(&h, "a young registering session")
	later := time.tick_add(time.tick_now(), (common.REGISTER_SESSION_SECONDS + 1) * time.Second)
	MainRouterState_expireRegisteringSessions(&h.pm, &h.state, later)
	expired := routerRegistrationTestResponse(&h, &other)
	defer common.ServerRegisterResponsePayload_deinit(&expired)
	assert(
		expired.status == .Refused && expired.message == common.REGISTRATION_TIMED_OUT_MESSAGE,
		"expected the timed out session told",
	)
	assert(routerPollDisconnect(&h).peerId == 2, "expected the timed out session disconnected")
}

// D13: at most REGISTERING_SESSIONS_MAX sessions register at once.
@(test)
testRegistrationCapsConcurrentSessions :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	for index in 0 ..< common.REGISTERING_SESSIONS_MAX {
		session := RouterPeerSession_init()
		session.isRegistering = true
		session.registeringSince = time.tick_now()
		MainRouterState_setPeerSession(&h.state, u32(1000 + index), session)
	}
	client := routerRegistrationTestBegin(&h, 1, expectRequired = false)
	busy := routerPollNetworkSend(&h)
	defer delete(busy.data)
	packet := routerDecodePacketBytes(busy.data)
	defer delete(packet.payload)
	failure: common.ServerAuthFailurePayload
	assert(cbor.unmarshal(packet.payload, &failure) == nil, "expected an auth failure")
	defer delete(failure.message)
	assert(
		packet.messageType == .ServerAuthFailure &&
		failure.message == common.REGISTRATION_BUSY_MESSAGE,
		fmt.tprintf("expected the busy refusal, got %v %q", packet.messageType, failure.message),
	)
	assert(routerPollDisconnect(&h).peerId == client.peerID, "expected the extra one disconnected")
}

// D14, D18: a pending request reaches approvers with the count, and approving it completes the
// still-connected applicant live through the identity statement.
@(test)
testRegistrationApprovalCompletesTheApplicantLive :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	approverTransport := routerCompleteHandshake(&h, 1, userID = 5, nickname = "approver")
	defer common.TransportState_deinit(&approverTransport)
	if session, ok := &h.state.peerSessions[1]; ok {
		session.permissions = {.ApproveRegistrations}
	}
	client := routerRegistrationTestBegin(
		&h,
		2,
		nickname = "dave",
		mode = .InviteApproval,
	)
	defer common.TransportState_deinit(&client.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &client, text, "I know alice")
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	summary := common.RegistrationRequestSummary {
		id                = 9,
		nickname          = strings.clone("dave"),
		reason            = strings.clone("I know alice"),
		status            = .Pending,
		identityPublicKey = client.publicKey,
	}
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Pending,
				request = summary,
				pendingCount = 1,
			},
		},
	)
	// The approver hears first (the fan-out runs before the applicant's answer).
	updated := routerTestOpenInnerPacket(&h, &approverTransport)
	defer delete(updated.payload)
	assert(updated.messageType == .ServerRegistrationRequestUpdated, "expected the approver told")
	notice: common.ServerRegistrationRequestUpdatedPayload
	assert(cbor.unmarshal(updated.payload, &notice) == nil, "expected the notice payload")
	defer common.ServerRegistrationRequestUpdatedPayload_deinit(&notice)
	assert(notice.pendingCount == 1 && notice.request.id == 9, "expected the count and request")
	pending := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&pending)
	assert(pending.status == .Pending, "expected the applicant to wait")

	// The approver approves.
	routerTestSendSealed(
		&h,
		&approverTransport,
		1,
		.ClientDecideRegistration,
		common.ClientDecideRegistrationPayload{id = 9, approve = true},
	)
	decide := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(decide.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		decide.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegistrationRequestsResult {
				outcome = .Applied,
				request = {
					id = 9,
					nickname = strings.clone("dave"),
					status = .Approved,
					identityPublicKey = client.publicKey,
				},
			},
		},
	)
	result := routerTestOpenInnerPacket(&h, &approverTransport)
	delete(result.payload)
	assert(result.messageType == .ServerAdminActionResult, "expected the approver's answer")
	again := routerTestOpenInnerPacket(&h, &approverTransport)
	delete(again.payload)
	assert(again.messageType == .ServerRegistrationRequestUpdated, "expected the badge update")

	identity := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(identity.request)
	identityRequest, identityOK := identity.request.(common.DatabaseUserIdentityRequest)
	assert(
		identityOK && identityRequest.publicKey == client.publicKey && identityRequest.registering,
		"expected the applicant's identity statement re-run",
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		identity.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseUserIdentityResult {
				userId = 88,
				nickname = strings.clone("dave"),
				registrationMode = .InviteApproval,
			},
		},
	)
	created := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&created)
	assert(created.status == .Created && created.auth.userId == 88, "expected dave completed")
	routerPollSessionOpens(&h)
	presence := routerTestOpenInnerPacket(&h, &approverTransport)
	delete(presence.payload)
	assert(presence.messageType == .ServerUserPresence, "expected dave announced online")
}

// D17: presence about a restricted account reaches unrestricted accounts only after the
// database says they share a room; approvers get it at once.
@(test)
testRestrictedPresenceIsFilteredPerRecipient :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	bob := routerCompleteHandshake(&h, 1, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	carol := routerCompleteHandshake(&h, 2, userID = 3, nickname = "carol")
	defer common.TransportState_deinit(&carol)
	carolOnline := routerTestOpenInnerPacket(&h, &bob)
	delete(carolOnline.payload)
	h.state.connectedPeers[3] = true
	MainRouterState_setPeerSession(&h.state, 3, RouterPeerSession_init())
	approver := routerCompleteHandshake(&h, 3, userID = 4, nickname = "approver")
	defer common.TransportState_deinit(&approver)
	// The approver's presence goes to bob and carol in map order.
	for _ in 0 ..< 2 {
		send := routerPollNetworkSend(&h)
		defer delete(send.data)
		outer := routerDecodePacketBytes(send.data)
		defer delete(outer.payload)
		online, openOK := common.openPacketForSession(send.peerId == 1 ? &bob : &carol, outer)
		assert(openOK, "expected the approver's presence")
		delete(online.payload)
	}
	if session, ok := &h.state.peerSessions[3]; ok {
		session.permissions = {.ApproveRegistrations}
	}

	// erin is restricted: the approver hears at once, bob and carol wait for the database.
	h.state.connectedPeers[4] = true
	MainRouterState_setPeerSession(&h.state, 4, RouterPeerSession_init())
	erin := routerCompleteHandshake(&h, 4, userID = 5, nickname = "erin", isRestricted = true)
	defer common.TransportState_deinit(&erin)
	direct := routerTestOpenInnerPacket(&h, &approver)
	delete(direct.payload)
	assert(direct.messageType == .ServerUserPresence, "expected the approver told at once")
	routerTestExpectNoNetworkMessage(&h, "presence before the database answered")
	check := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(check.request)
	shared, sharedOK := check.request.(common.DatabaseSharedRoomsRequest)
	assert(
		sharedOK && shared.userId == 5 && len(shared.candidateUserIds) == 2,
		fmt.tprintf("expected bob and carol checked, got %v", check.request),
	)
	answer := make([dynamic]int)
	append(&answer, 2)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		check.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseSharedRoomsResult{userIds = answer},
		},
	)
	bobPresence := routerTestOpenInnerPacket(&h, &bob)
	defer delete(bobPresence.payload)
	assert(bobPresence.messageType == .ServerUserPresence, "expected bob, a room mate, told")
	routerTestExpectNoNetworkMessage(&h, "presence to carol, who shares no room")
}

// Answers the router's pending visibility check with userIDs.
@(private = "file")
routerRegistrationTestAnswerVisibility :: proc(
	h: ^RouterTestHarness,
	check: DatabaseQuery,
	userIDs: ..int,
) {
	answer := make([dynamic]int, 0, len(userIDs))
	append(&answer, ..userIDs)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		check.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseSharedRoomsResult{userIds = answer},
		},
	)
}

// #190: ServerUserKeyChanged about an unrestricted account reaches a restricted account only
// after the database says it may fetch the key (the fetch's rule, not shared rooms): erin, who
// has an old conversation with bob, hears of bob's new key; gail, who knows nobody, does not.
@(test)
testKeyChangeReachesRestrictedAccountsThatMayFetchTheKey :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	bob := routerCompleteHandshake(&h, 1, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	erin := routerCompleteHandshake(&h, 2, userID = 5, nickname = "erin", isRestricted = true)
	defer common.TransportState_deinit(&erin)
	// erin's presence to bob waits for a check presence makes by shared rooms; nobody shares one.
	erinPresence := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(erinPresence.request)
	presenceCheck, presenceOK := erinPresence.request.(common.DatabaseSharedRoomsRequest)
	assert(
		presenceOK && presenceCheck.userId == 5 && !presenceCheck.keyRecipients,
		fmt.tprintf("expected a shared rooms check for erin's presence, got %v", presenceCheck),
	)
	routerRegistrationTestAnswerVisibility(&h, erinPresence)
	h.state.connectedPeers[3] = true
	MainRouterState_setPeerSession(&h.state, 3, RouterPeerSession_init())
	gail := routerCompleteHandshake(&h, 3, userID = 6, nickname = "gail", isRestricted = true)
	defer common.TransportState_deinit(&gail)
	gailPresence := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(gailPresence.request)
	routerRegistrationTestAnswerVisibility(&h, gailPresence)
	routerTestExpectNoNetworkMessage(&h, "presence nobody may see")

	bundle := common.UserKeyBundle {
		userId    = 2,
		createdAt = 1_700_000_000,
	}
	bundle.encryptionPublicKey[0] = 7
	MainRouterState_handlePublishEncryptionKeyResult(
		&h.pm,
		&h.state,
		PendingDBRequest{requestType = .PublishEncryptionKey},
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabasePublishEncryptionKeyResult{stored = true, bundle = bundle},
		},
	)
	// bob hears of his own key at once; erin and gail wait for the database.
	own := routerTestOpenInnerPacket(&h, &bob)
	delete(own.payload)
	assert(own.messageType == .ServerUserKeyChanged, "expected bob told of his own key")
	routerTestExpectNoNetworkMessage(&h, "a key change before the database answered")
	check := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(check.request)
	keyCheck, keyCheckOK := check.request.(common.DatabaseSharedRoomsRequest)
	assert(
		keyCheckOK &&
		keyCheck.keyRecipients &&
		keyCheck.userId == 2 &&
		len(keyCheck.candidateUserIds) == 2 &&
		slice.contains(keyCheck.candidateUserIds[:], 5) &&
		slice.contains(keyCheck.candidateUserIds[:], 6),
		fmt.tprintf("expected erin and gail checked by the key fetch's rule, got %v", keyCheck),
	)
	routerRegistrationTestAnswerVisibility(&h, check, 5)
	changed := routerTestOpenInnerPacket(&h, &erin)
	defer delete(changed.payload)
	assert(
		changed.messageType == .ServerUserKeyChanged,
		fmt.tprintf("expected erin told of bob's key, got %v", changed.messageType),
	)
	decoded: common.ServerUserKeyChangedPayload
	assert(cbor.unmarshal(changed.payload, &decoded) == nil, "expected the key change to decode")
	assert(decoded.bundle == bundle, fmt.tprintf("expected bob's bundle, got %v", decoded))
	routerTestExpectNoNetworkMessage(&h, "bob's key to gail, who may not fetch it")
}

// A ClientRegister's answer outlives its peer (approvers still hear of a request), so it must
// never complete another session that got the same peer ID.
@(test)
testRegistrationAnswerIgnoresAReusedPeerID :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	first := routerRegistrationTestBegin(&h, 1)
	defer common.TransportState_deinit(&first.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &first, text)
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	h.state.connectedPeers[1] = true
	MainRouterState_setPeerSession(&h.state, 1, RouterPeerSession_init())
	second := routerRegistrationTestBegin(&h, 1)
	defer common.TransportState_deinit(&second.transport)
	if session, ok := &h.state.peerSessions[1]; ok {
		session.registerInFlight = true
	}
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Created,
				userId = 70,
				nickname = strings.clone("applicant"),
			},
		},
	)
	routerTestExpectNoNetworkMessage(&h, "an answer for another key")
	session, _ := MainRouterState_getPeerSession(&h.state, 1)
	assert(!session.isAuthenticated && session.isRegistering, "expected the new session untouched")
}

// #188: the same key signs up again on the reused peer ID while the first session's
// ClientRegister is still in the database. The first answer is not the new session's: it
// neither answers it nor ends its own ClientRegister, which the second answer settles.
@(test)
testRegistrationAnswerIgnoresTheSameKeyOnAReusedPeerID :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	identityKey: common.IdentityPrivateKeyBytes
	first := routerRegistrationTestBegin(&h, 1, identityKey = &identityKey)
	defer common.TransportState_deinit(&first.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &first, text)
	firstQuery := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(firstQuery.request)
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	h.state.connectedPeers[1] = true
	MainRouterState_setPeerSession(&h.state, 1, RouterPeerSession_init())
	second := routerRegistrationTestBegin(&h, 1, identityKey = &identityKey)
	defer common.TransportState_deinit(&second.transport)
	assert(second.publicKey == first.publicKey, "expected the same key on both sessions")
	routerRegistrationTestRegister(&h, &second, text)
	secondQuery := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(secondQuery.request)

	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		firstQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Created,
				userId = 70,
				nickname = strings.clone("applicant"),
			},
		},
	)
	routerTestExpectNoNetworkMessage(&h, "the first session's answer to the new session")
	session, _ := MainRouterState_getPeerSession(&h.state, 1)
	assert(
		!session.isAuthenticated && session.isRegistering && session.registerInFlight,
		"expected the new session still waiting for its own ClientRegister",
	)

	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		secondQuery.request_id,
		common.DatabaseQueryResponse{success = false},
	)
	response := routerRegistrationTestResponse(&h, &second)
	defer common.ServerRegisterResponsePayload_deinit(&response)
	assert(
		response.status == .Refused,
		fmt.tprintf("expected the new session's own answer, got %v", response),
	)
	session, _ = MainRouterState_getPeerSession(&h.state, 1)
	assert(!session.registerInFlight, "expected the new session's ClientRegister settled")
}

// Opens and drops every queued network message (the fan-outs a test does not look at), each
// with its peer's transport so later messages still open in order.
@(private = "file")
routerRegistrationTestDrainNetwork :: proc(h: ^RouterTestHarness, peers: []RouterTestPeer) {
	for {
		msg, err := IPC_Client_poll(h.networkFd)
		if err != nil {
			return
		}
		if send, isSend := msg.(NetworkSendData); isSend {
			outer := routerDecodePacketBytes(send.data)
			for peer in peers {
				if peer.peerID == send.peerId {
					inner, openOK := common.openPacketForSession(peer.transport, outer)
					assert(openOK, fmt.tprintf("expected peer %d to open its message", peer.peerID))
					delete(inner.payload)
				}
			}
			delete(outer.payload)
		}
		IPC__message_deinit(&msg)
	}
}

// Opens the next message for one of peers, checks it is a ServerUserUpdated about the new
// account userID, and returns the recipient and the summary (owned).
@(private = "file")
routerRegistrationTestUserUpdated :: proc(
	h: ^RouterTestHarness,
	peers: []RouterTestPeer,
	userID: int,
) -> (
	u32,
	common.UserSummary,
) {
	recipient, packet := routerTestReceive(h, peers)
	defer delete(packet.payload)
	assert(
		packet.messageType == .ServerUserUpdated,
		fmt.tprintf("expected ServerUserUpdated before presence, got %v", packet.messageType),
	)
	updated: common.ServerUserUpdatedPayload
	assert(cbor.unmarshal(packet.payload, &updated) == nil, "expected its payload")
	assert(
		updated.user.id == userID,
		fmt.tprintf("expected the summary of %d, got %v", userID, updated.user),
	)
	return recipient, updated.user
}

@(private = "file")
routerRegistrationTestPresence :: proc(
	h: ^RouterTestHarness,
	peers: []RouterTestPeer,
	userID: int,
) -> u32 {
	recipient, packet := routerTestReceive(h, peers)
	defer delete(packet.payload)
	assert(
		packet.messageType == .ServerUserPresence,
		fmt.tprintf("expected ServerUserPresence, got %v", packet.messageType),
	)
	presence: common.ServerUserPresencePayload
	assert(cbor.unmarshal(packet.payload, &presence) == nil, "expected its payload")
	defer delete(presence.nickname)
	assert(presence.userId == userID && presence.isOnline, "expected the new account online")
	return recipient
}

// #102: an account the server just created reaches every session allowed to see it (D17) as a
// full ServerUserUpdated (identity key, roles, restriction) before its presence, and reaches no
// session that may not see it.
@(test)
testNewAccountReachesOthersWithItsFullSummary :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	bob, carol, approver, dave, frank: common.TransportState
	peers := []RouterTestPeer {
		{peerID = 1, transport = &bob},
		{peerID = 2, transport = &carol},
		{peerID = 3, transport = &approver},
		{peerID = 4, transport = &dave},
		{peerID = 5, transport = &frank},
	}
	bob = routerCompleteHandshake(&h, 1, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	carol = routerCompleteHandshake(&h, 2, userID = 3, nickname = "carol")
	defer common.TransportState_deinit(&carol)
	routerRegistrationTestDrainNetwork(&h, peers)
	h.state.connectedPeers[3] = true
	MainRouterState_setPeerSession(&h.state, 3, RouterPeerSession_init())
	approver = routerCompleteHandshake(&h, 3, userID = 4, nickname = "approver")
	defer common.TransportState_deinit(&approver)
	routerRegistrationTestDrainNetwork(&h, peers)
	if session, ok := &h.state.peerSessions[3]; ok {
		session.permissions = {.ApproveRegistrations}
	}

	// A returning account is announced by presence only.
	h.state.connectedPeers[4] = true
	MainRouterState_setPeerSession(&h.state, 4, RouterPeerSession_init())
	dave = routerCompleteHandshake(&h, 4, userID = 9, nickname = "dave")
	defer common.TransportState_deinit(&dave)
	for _ in 0 ..< 3 {
		routerRegistrationTestPresence(&h, peers, 9)
	}
	routerTestExpectNoNetworkMessage(&h, "anything but presence for a returning account")

	// frank is new and unrestricted: everyone hears his full summary, then his presence.
	h.state.connectedPeers[5] = true
	MainRouterState_setPeerSession(&h.state, 5, RouterPeerSession_init())
	frank = routerCompleteHandshake(
		&h,
		5,
		userID = 6,
		nickname = "frank",
		created = true,
		roleIDs = []int{7, 11},
	)
	defer common.TransportState_deinit(&frank)
	frankSession, _ := MainRouterState_getPeerSession(&h.state, 5)
	toldFrank: [4]bool
	for _ in 0 ..< 4 {
		recipient, user := routerRegistrationTestUserUpdated(&h, peers, 6)
		defer common.UserSummary_deinit(&user)
		assert(
			user.nickname == "frank" &&
			user.isOnline &&
			!user.isAdmin &&
			!user.isRestricted &&
			user.encryptionKey == .None &&
			user.identityPublicKey == frankSession.clientIdentityPublicKey &&
			len(user.roleIds) == 2 &&
			user.roleIds[0] == 7 &&
			user.roleIds[1] == 11,
			fmt.tprintf("expected frank's full summary, got %v", user),
		)
		toldFrank[recipient - 1] = true
	}
	assert(toldFrank == {true, true, true, true}, "expected every other session told once")
	for _ in 0 ..< 4 {
		routerRegistrationTestPresence(&h, peers, 6)
	}
	routerTestExpectNoNetworkMessage(&h, "more about frank")
	routerTestExpectNoDatabaseQuery(&h, "a visibility check for an unrestricted account")

	// erin is new and restricted: the approver hears at once; the others only when the
	// database says they share a room, which only bob does.
	h.state.connectedPeers[6] = true
	MainRouterState_setPeerSession(&h.state, 6, RouterPeerSession_init())
	erin := routerCompleteHandshake(
		&h,
		6,
		userID = 5,
		nickname = "erin",
		isRestricted = true,
		created = true,
	)
	defer common.TransportState_deinit(&erin)
	recipient, user := routerRegistrationTestUserUpdated(&h, peers, 5)
	assert(
		recipient == 3 && user.isRestricted && user.isOnline,
		fmt.tprintf("expected the approver told erin is restricted, got %v", user),
	)
	common.UserSummary_deinit(&user)
	assert(routerRegistrationTestPresence(&h, peers, 5) == 3, "expected the approver's presence")
	routerTestExpectNoNetworkMessage(&h, "erin before the database answered")
	for kind in ([]common.MessageType{.ServerUserUpdated, .ServerUserPresence}) {
		check := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(check.request)
		shared, sharedOK := check.request.(common.DatabaseSharedRoomsRequest)
		assert(
			sharedOK && shared.userId == 5 && len(shared.candidateUserIds) == 4,
			fmt.tprintf("expected bob, carol, dave and frank checked, got %v", check.request),
		)
		answer := make([dynamic]int)
		append(&answer, 2)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			check.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseSharedRoomsResult{userIds = answer},
			},
		)
		recipientPeer, packet := routerTestReceive(&h, peers)
		defer delete(packet.payload)
		assert(
			recipientPeer == 1 && packet.messageType == kind,
			fmt.tprintf("expected bob to get %v, got %v", kind, packet.messageType),
		)
		if kind == .ServerUserUpdated {
			updated: common.ServerUserUpdatedPayload
			assert(cbor.unmarshal(packet.payload, &updated) == nil, "expected its payload")
			defer common.UserSummary_deinit(&updated.user)
			assert(updated.user.id == 5 && updated.user.isRestricted, "expected erin restricted")
		}
		routerTestExpectNoNetworkMessage(&h, "erin to the accounts that share no room with her")
	}
}

// #115: an applicant still connected when the approval re-runs its identity statement, whose
// room went away in between, is answered Declined with the server's reason and disconnected;
// approving such a request is refused with its own sentence.
@(test)
testApprovedRequestWhoseRoomWentAwayIsDeclinedLive :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	approverTransport := routerCompleteHandshake(&h, 1, userID = 5, nickname = "approver")
	defer common.TransportState_deinit(&approverTransport)
	if session, ok := &h.state.peerSessions[1]; ok {
		session.permissions = {.ApproveRegistrations}
	}
	client := routerRegistrationTestBegin(&h, 2, nickname = "erin", mode = .InviteApproval)
	defer common.TransportState_deinit(&client.transport)

	// Approving a request whose room is already gone is refused.
	routerTestSendSealed(
		&h,
		&approverTransport,
		1,
		.ClientDecideRegistration,
		common.ClientDecideRegistrationPayload{id = 9, approve = true},
	)
	refusedQuery := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(refusedQuery.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		refusedQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegistrationRequestsResult{outcome = .RoomUnavailable},
		},
	)
	refusal := routerTestOpenInnerPacket(&h, &approverTransport)
	defer delete(refusal.payload)
	refusalPayload: common.ProtocolErrorResponse
	assert(
		refusal.messageType == .ServerProtocolError &&
		cbor.unmarshal(refusal.payload, &refusalPayload) == nil,
		"expected the approval refused",
	)
	defer delete(refusalPayload.message)
	testing.expect_value(
		t,
		refusalPayload.message,
		common.REGISTRATION_ROOM_UNAVAILABLE_MESSAGE,
	)
	routerTestExpectNoDatabaseQuery(&h, "an identity re-run after a refused approval")

	// An approval that went through, with the room gone before the account was made.
	routerTestSendSealed(
		&h,
		&approverTransport,
		1,
		.ClientDecideRegistration,
		common.ClientDecideRegistrationPayload{id = 9, approve = true},
	)
	decide := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(decide.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		decide.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegistrationRequestsResult {
				outcome = .Applied,
				request = {
					id = 9,
					nickname = strings.clone("erin"),
					status = .Approved,
					identityPublicKey = client.publicKey,
				},
			},
		},
	)
	result := routerTestOpenInnerPacket(&h, &approverTransport)
	delete(result.payload)
	assert(result.messageType == .ServerAdminActionResult, "expected the approver's answer")
	badge := routerTestOpenInnerPacket(&h, &approverTransport)
	delete(badge.payload)
	assert(badge.messageType == .ServerRegistrationRequestUpdated, "expected the badge update")

	identity := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(identity.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		identity.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseUserIdentityResult {
				needsRegistration = true,
				registrationMode = .InviteApproval,
				requestStatus = .Declined,
				decisionReason = strings.clone(common.REGISTRATION_ROOM_GONE_REASON),
			},
		},
	)
	declined := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&declined)
	expected := strings.concatenate(
		{common.REGISTRATION_DECLINED_MESSAGE, ": ", common.REGISTRATION_ROOM_GONE_REASON},
	)
	defer delete(expected)
	assert(
		declined.status == .Declined && declined.message == expected,
		fmt.tprintf("expected Declined with the server's reason, got %v", declined),
	)
	disconnect := routerPollDisconnect(&h)
	assert(disconnect.peerId == 2, "expected the applicant disconnected")
	session, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(
		!session.isRegistering && !session.isAuthenticated,
		"expected the session ended, not authenticated",
	)
}

// #166: a sign-in that created an account still announces it when its session dropped before
// the identity statement answered (the request outlives the disconnect), offline and through
// the D17 filter, and never completes a new session that got the same peer ID.
@(test)
testNewAccountIsAnnouncedWhenItsSessionDroppedFirst :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	bob, approver: common.TransportState
	peers := []RouterTestPeer{{peerID = 1, transport = &bob}, {peerID = 3, transport = &approver}}
	bob = routerCompleteHandshake(&h, 1, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	h.state.connectedPeers[3] = true
	MainRouterState_setPeerSession(&h.state, 3, RouterPeerSession_init())
	approver = routerCompleteHandshake(&h, 3, userID = 4, nickname = "approver")
	defer common.TransportState_deinit(&approver)
	routerRegistrationTestDrainNetwork(&h, peers)
	if session, ok := &h.state.peerSessions[3]; ok {
		session.permissions = {.ApproveRegistrations}
	}

	// frank is new and unrestricted; his peer ID goes to a new connection before the answer.
	frankRoles := make([dynamic]int)
	append(&frankRoles, 7)
	frankAnswer := common.DatabaseUserIdentityResult {
		userId   = 6,
		nickname = strings.clone("frank"),
		created  = true,
		roleIds  = frankRoles,
	}
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	frank := routerRegistrationTestBegin(
		&h,
		2,
		nickname = "frank",
		registering = false,
		expectRequired = false,
		answer = &frankAnswer,
		disconnectFirst = true,
		reusePeerID = true,
	)
	told: [2]bool
	for _ in 0 ..< 2 {
		recipient, user := routerRegistrationTestUserUpdated(&h, peers, 6)
		defer common.UserSummary_deinit(&user)
		assert(
			user.nickname == "frank" &&
			!user.isOnline &&
			!user.isRestricted &&
			user.identityPublicKey == frank.publicKey &&
			len(user.roleIds) == 1 &&
			user.roleIds[0] == 7,
			fmt.tprintf("expected frank's full summary, offline, got %v", user),
		)
		told[recipient == 1 ? 0 : 1] = true
	}
	assert(told == {true, true}, "expected bob and the approver told once each")
	routerTestExpectNoNetworkMessage(&h, "presence for an account nobody signed in as")
	routerTestExpectNoDatabaseQuery(&h, "a visibility check for an unrestricted account")
	reused, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(
		!reused.isAuthenticated && reused.authenticatedUserID == 0,
		"expected the session that got the peer ID untouched",
	)

	// erin is new and restricted: the approver hears at once, bob only if the database says
	// they share a room, which it does not.
	erinAnswer := common.DatabaseUserIdentityResult {
		userId       = 5,
		nickname     = strings.clone("erin"),
		isRestricted = true,
		created      = true,
	}
	h.state.connectedPeers[4] = true
	MainRouterState_setPeerSession(&h.state, 4, RouterPeerSession_init())
	routerRegistrationTestBegin(
		&h,
		4,
		nickname = "erin",
		registering = false,
		expectRequired = false,
		answer = &erinAnswer,
		disconnectFirst = true,
	)
	recipient, user := routerRegistrationTestUserUpdated(&h, peers, 5)
	assert(
		recipient == 3 && user.isRestricted && !user.isOnline,
		fmt.tprintf("expected the approver told erin is restricted, got %v", user),
	)
	common.UserSummary_deinit(&user)
	assert(
		MainRouterState_userIsRestricted(&h.state, 5),
		"expected the router to record erin's restriction",
	)
	check := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(check.request)
	shared, sharedOK := check.request.(common.DatabaseSharedRoomsRequest)
	assert(
		sharedOK &&
		shared.userId == 5 &&
		len(shared.candidateUserIds) == 1 &&
		shared.candidateUserIds[0] == 2,
		fmt.tprintf("expected bob checked, got %v", check.request),
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		check.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseSharedRoomsResult{userIds = make([dynamic]int)},
		},
	)
	routerTestExpectNoNetworkMessage(&h, "erin to bob, who shares no room with her")
}

// #166: a sign-up whose applicant left before the register statement answered Created still
// announces the account.
@(test)
testSignUpCreatedAfterTheApplicantLeftIsAnnounced :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	bob := routerCompleteHandshake(&h, 1, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	peers := []RouterTestPeer{{peerID = 1, transport = &bob}}
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	client := routerRegistrationTestBegin(&h, 2, nickname = "gina")
	defer common.TransportState_deinit(&client.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &client, text)
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 2)
	roles := make([dynamic]int)
	append(&roles, 3)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Created,
				userId = 70,
				nickname = strings.clone("gina"),
				roleIds = roles,
			},
		},
	)
	_, user := routerRegistrationTestUserUpdated(&h, peers, 70)
	defer common.UserSummary_deinit(&user)
	assert(
		user.nickname == "gina" &&
		!user.isOnline &&
		user.identityPublicKey == client.publicKey &&
		len(user.roleIds) == 1 &&
		user.roleIds[0] == 3,
		fmt.tprintf("expected gina's summary, offline, got %v", user),
	)
	routerTestExpectNoNetworkMessage(&h, "anything more about gina")
}

// #165: a sign-in whose identity statement declined a stale room-code request (#115) sends the
// declined request to every approver session and to nobody else, like an approver's decline,
// whether or not the applicant is still connected.
@(test)
testServerDeclinedRequestReachesApprovers :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	first, bob, second: common.TransportState
	peers := []RouterTestPeer {
		{peerID = 1, transport = &first},
		{peerID = 2, transport = &bob},
		{peerID = 3, transport = &second},
	}
	first = routerCompleteHandshake(&h, 1, userID = 4, nickname = "approver")
	defer common.TransportState_deinit(&first)
	h.state.connectedPeers[2] = true
	MainRouterState_setPeerSession(&h.state, 2, RouterPeerSession_init())
	bob = routerCompleteHandshake(&h, 2, userID = 2, nickname = "bob")
	defer common.TransportState_deinit(&bob)
	routerRegistrationTestDrainNetwork(&h, peers)
	h.state.connectedPeers[3] = true
	MainRouterState_setPeerSession(&h.state, 3, RouterPeerSession_init())
	second = routerCompleteHandshake(&h, 3, userID = 6, nickname = "admin")
	defer common.TransportState_deinit(&second)
	routerRegistrationTestDrainNetwork(&h, peers)
	for peerID in ([]u32{1, 3}) {
		if session, ok := &h.state.peerSessions[peerID]; ok {
			session.permissions = {.ApproveRegistrations}
		}
	}

	for leaves in ([]bool{false, true}) {
		requestID := leaves ? 12 : 9
		answer := common.DatabaseUserIdentityResult {
			needsRegistration = true,
			registrationMode = .InviteApproval,
			requestStatus = .Declined,
			decisionReason = strings.clone(common.REGISTRATION_ROOM_GONE_REASON),
			declinedRequest = {
				id = requestID,
				nickname = strings.clone("erin"),
				status = .Declined,
				decisionReason = strings.clone(common.REGISTRATION_ROOM_GONE_REASON),
			},
			pendingCount = 2,
		}
		applicantPeer := leaves ? u32(5) : u32(4)
		h.state.connectedPeers[applicantPeer] = true
		MainRouterState_setPeerSession(&h.state, applicantPeer, RouterPeerSession_init())
		applicant := routerRegistrationTestBegin(
			&h,
			applicantPeer,
			nickname = "erin",
			registering = false,
			mode = .InviteApproval,
			status = .Declined,
			expectRequired = false,
			answer = &answer,
			disconnectFirst = leaves,
		)
		_ = applicant
		toldApprovers: [2]bool
		for _ in 0 ..< 2 {
			recipient, packet := routerTestReceive(&h, peers)
			defer delete(packet.payload)
			assert(
				packet.messageType == .ServerRegistrationRequestUpdated,
				fmt.tprintf("expected the declined request, got %v", packet.messageType),
			)
			updated: common.ServerRegistrationRequestUpdatedPayload
			assert(cbor.unmarshal(packet.payload, &updated) == nil, "expected its payload")
			defer common.ServerRegistrationRequestUpdatedPayload_deinit(&updated)
			assert(
				updated.request.id == requestID &&
				updated.request.status == .Declined &&
				updated.request.decisionReason == common.REGISTRATION_ROOM_GONE_REASON &&
				updated.pendingCount == 2,
				fmt.tprintf(
					"expected request %d declined by the server, got %v",
					requestID,
					updated,
				),
			)
			assert(recipient == 1 || recipient == 3, "expected only approvers told")
			toldApprovers[recipient == 1 ? 0 : 1] = true
		}
		assert(toldApprovers == {true, true}, "expected both approver sessions told once")
		if !leaves {
			// The applicant still gets its own plaintext answer.
			requiredSend := routerPollNetworkSend(&h)
			defer delete(requiredSend.data)
			requiredPacket := routerDecodePacketBytes(requiredSend.data)
			defer delete(requiredPacket.payload)
			assert(
				requiredSend.peerId == applicantPeer &&
				requiredPacket.messageType == .ServerRegistrationRequired,
				fmt.tprintf("expected the applicant told, got %v", requiredPacket.messageType),
			)
		}
		routerTestExpectNoNetworkMessage(&h, "the declined request to anyone but approvers")
	}
}

// #104 (D17): restricted erin is a member of invite room 8; an admin edits it to Public, which
// adds bob and carol. erin's sessions and theirs get a fresh ServerUserList, one per session;
// the admin, who was a member already and is not restricted, does not.
@(test)
testRoomMadePublicRefreshesRestrictedUserLists :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	admin := routerCompleteHandshake(&h, 1, userID = 1, nickname = "admin", isAdmin = true)
	defer common.TransportState_deinit(&admin)
	sessions := [?]struct {
		peerID:       u32,
		userID:       int,
		nickname:     string,
		isRestricted: bool,
	} {
		{2, 2, "bob", false},
		{3, 3, "carol", false},
		{4, 5, "erin", true},
		{5, 5, "erin", true},
		{6, 7, "dave", false},
	}
	transports: [len(sessions)]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	peers := make([dynamic]RouterTestPeer, 0, len(sessions) + 1)
	defer delete(peers)
	append(&peers, RouterTestPeer{peerID = 1, transport = &admin})
	for entry, index in sessions {
		append(&peers, RouterTestPeer{peerID = entry.peerID, transport = &transports[index]})
	}
	// Each sign-in's presence (and the visibility checks it asks for) is dropped before the
	// next handshake, which reads the next queued messages.
	for entry, index in sessions {
		h.state.connectedPeers[entry.peerID] = true
		MainRouterState_setPeerSession(&h.state, entry.peerID, RouterPeerSession_init())
		transports[index] = routerCompleteHandshake(
			&h,
			entry.peerID,
			userID = entry.userID,
			nickname = entry.nickname,
			isRestricted = entry.isRestricted,
		)
		routerRegistrationTestDrainNetwork(&h, peers[:])
		for {
			msg, err := IPC_Client_poll(h.databaseFd)
			if err != nil {
				break
			}
			if query, isQuery := msg.(DatabaseQuery); isQuery {
				if pending, found := h.state.pendingDatabaseRequests[query.request_id]; found {
					PendingDBRequest_deinit(pending)
					delete_key(&h.state.pendingDatabaseRequests, query.request_id)
				}
				IPC__database_query_request_deinit(query.request)
			}
		}
	}

	routerTestSendSealed(
		&h,
		&admin,
		1,
		.ClientEditRoom,
		common.ClientEditRoomPayload {
			roomId = 8,
			name = "lounge",
			description = "",
			roomType = .ChatAndVoice,
			access = .Public,
		},
	)
	edit := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(edit.request)
	added := make([dynamic]int)
	append(&added, 2, 3)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		edit.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomMutationResult {
				room = {
					id = 8,
					name = strings.clone("lounge"),
					description = strings.clone(""),
					roomType = .ChatAndVoice,
					access = .Public,
					historyVisibility = .Full,
				},
				changed = true,
				addedUserIDs = added,
			},
		},
	)
	routerRegistrationTestDrainNetwork(&h, peers[:])
	recipients := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(recipients.request)
	members := make([dynamic]int)
	append(&members, 1, 2, 3, 5)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		recipients.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomMemberListResult{userIDs = members, roomFound = true},
		},
	)
	routerRegistrationTestDrainNetwork(&h, peers[:])

	listed: map[u32]int
	defer delete(listed)
	for {
		msg, err := IPC_Client_poll(h.databaseFd)
		if err != nil {
			break
		}
		query, isQuery := msg.(DatabaseQuery)
		if !isQuery {
			continue
		}
		if directory, isDirectory := query.request.(common.DatabaseUserDirectoryRequest);
		   isDirectory {
			pending := h.state.pendingDatabaseRequests[query.request_id]
			listed[pending.peerID] += 1
			session, _ := MainRouterState_getPeerSession(&h.state, pending.peerID)
			assert(
				directory.viewerUserId == session.authenticatedUserID,
				"expected each list built for its own session's account",
			)
		}
		IPC__database_query_request_deinit(query.request)
	}
	assert(
		len(listed) == 4 &&
		listed[2] == 1 &&
		listed[3] == 1 &&
		listed[4] == 1 &&
		listed[5] == 1,
		fmt.tprintf("expected one fresh list for bob, carol and erin's two sessions, got %v", listed),
	)
}

// #164: a room change that revoked codes sends the invite list again to the sessions that may
// list one of them: admins, and the codes' creators while they hold CreateInvites. A change
// that revoked none reads no list, and a list that cannot be read says nothing to a session
// that did not ask.
@(test)
testRoomChangeRefreshesInviteLists :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	// Peer 1 the admin who changes the room, 2 bob, who made a revoked code, 3 carol, who may
	// make codes but made none of these, 4 dave, who made one and lost the permission since.
	nicknames := [?]string{"admin", "bob", "carol", "dave"}
	transports: [len(nicknames)]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	connected: [len(nicknames)]RouterTestPeer
	peers := connected[:]
	for nickname, index in nicknames {
		peerID := u32(index + 1)
		h.state.connectedPeers[peerID] = true
		MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
		transports[index] = routerCompleteHandshake(
			&h,
			peerID,
			userID = index + 1,
			nickname = nickname,
			isAdmin = index == 0,
		)
		connected[index] = {peerID, &transports[index]}
		// The sign-in's presence goes before the next handshake reads its own messages.
		routerRegistrationTestDrainNetwork(&h, peers[:index + 1])
	}
	permissions := []common.ServerPermissions {
		common.SERVER_PERMISSIONS_ALL,
		{.CreateInvites},
		{.CreateInvites},
		{},
	}
	for held, index in permissions {
		if session, ok := &h.state.peerSessions[u32(index + 1)]; ok {
			session.permissions = held
		}
	}

	// Asks for a delete or an edit of room 8 as the admin (the first peer) and answers it with a
	// result that revoked creators' codes. Returns the list reads that followed, by peer.
	change :: proc(
		h: ^RouterTestHarness,
		peers: []RouterTestPeer,
		deletes: bool,
		creators: []int,
	) -> map[u32]u64 {
		if deletes {
			routerTestSendSealed(
				h,
				peers[0].transport,
				1,
				.ClientDeleteRoom,
				common.ClientDeleteRoomPayload{roomId = 8},
			)
		} else {
			routerTestSendSealed(
				h,
				peers[0].transport,
				1,
				.ClientEditRoom,
				common.ClientEditRoomPayload {
					roomId = 8,
					name = "lounge",
					roomType = .ChatAndVoice,
					access = .Public,
				},
			)
		}
		query := routerPollDatabaseQuery(h)
		IPC__database_query_request_deinit(query.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseRoomMutationResult {
					room = {
						id = 8,
						name = strings.clone("lounge"),
						description = strings.clone(""),
						roomType = .ChatAndVoice,
						access = .Public,
						historyVisibility = .Full,
					},
					changed = true,
					revokedInviteCreatorIDs = slice.clone_to_dynamic(creators),
				},
			},
		)
		routerRegistrationTestDrainNetwork(h, peers)
		lists: map[u32]u64
		for {
			msg, err := IPC_Client_poll(h.databaseFd)
			if err != nil {
				break
			}
			read, isQuery := msg.(DatabaseQuery)
			if !isQuery {
				continue
			}
			if invite, isInvite := read.request.(common.DatabaseInviteRequest); isInvite {
				pending := h.state.pendingDatabaseRequests[read.request_id]
				session, _ := MainRouterState_getPeerSession(&h.state, pending.peerID)
				assert(
					invite.action == .List &&
					invite.actorUserId == session.authenticatedUserID &&
					pending.peerID not_in lists,
					fmt.tprintf("expected one list per session as itself, got %v", invite),
				)
				lists[pending.peerID] = read.request_id
			}
			if _, isMembers := read.request.(common.DatabaseRoomMemberListRequest); isMembers {
				// The edit's fan-out to the members: none here.
				MainRouterState_handleDatabaseResult(
					&h.pm,
					&h.state,
					read.request_id,
					common.DatabaseQueryResponse {
						success = true,
						result = common.DatabaseRoomMemberListResult{roomFound = true},
					},
				)
			}
			IPC__database_query_request_deinit(read.request)
		}
		return lists
	}

	for deletes in ([]bool{true, false}) {
		none := change(&h, peers, deletes, {})
		defer delete(none)
		assert(len(none) == 0, "expected no list read when nothing was revoked")

		lists := change(&h, peers, deletes, {2, 4})
		defer delete(lists)
		assert(
			len(lists) == 2 && 1 in lists && 2 in lists,
			fmt.tprintf("expected the admin's and bob's lists read, got %v", lists),
		)
		// bob's arrives; the admin's fails and nothing is said about it.
		invites := make([dynamic]common.InviteSummary)
		append(
			&invites,
			common.InviteSummary {
				id = 9,
				note = strings.clone("for the lounge"),
				createdBy = 2,
				createdByNickname = strings.clone("bob"),
				createdAt = strings.clone("2026-12-24"),
				expiresAt = strings.clone(""),
				revoked = true,
				restricted = true,
			},
		)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			lists[2],
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseInviteResult{outcome = .Applied, invites = invites},
			},
		)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			lists[1],
			common.DatabaseQueryResponse {
				success = false,
				message = strings.clone("connection lost"),
			},
		)
		recipient, packet := routerTestReceive(&h, peers)
		defer delete(packet.payload)
		payload: common.ServerInviteListPayload
		assert(
			recipient == 2 &&
			packet.messageType == .ServerInviteList &&
			cbor.unmarshal(packet.payload, &payload) == nil,
			fmt.tprintf("expected bob's list, got %v for %d", packet.messageType, recipient),
		)
		defer common.ServerInviteListPayload_deinit(&payload)
		assert(
			len(payload.invites) == 1 && payload.invites[0].id == 9 && payload.invites[0].revoked,
			fmt.tprintf("expected the revoked code, got %v", payload.invites),
		)
		routerTestExpectNoNetworkMessage(&h, "expected no error for a list nobody asked for")
	}

	// A permission lost between the change and the read is as quiet, and so is a database that
	// goes away.
	lists := change(&h, peers, true, {2})
	defer delete(lists)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		lists[2],
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseInviteResult{outcome = .NotPermitted},
		},
	)
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "Database service restarted")
	routerTestExpectNoNetworkMessage(&h, "expected no answer for a list nobody asked for")
}
