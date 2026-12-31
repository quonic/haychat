#+feature dynamic-literals
package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Protocol 46 (#290): once the challenge derived the session's keys, the client takes the
// answer to its sign-in only sealed with them. What still arrives unencrypted is believed only
// as far as a dropped connection.

// The text of refusals that stop a client until the user acts. None of them may come from an
// unencrypted packet.
@(private = "file")
SIGN_IN_TEST_FINAL_MESSAGES :: []string {
	SERVER_BANNED_MESSAGE,
	SERVER_BANNED_MESSAGE + ": go to evil.example to appeal",
	SERVER_IDENTITY_UNAVAILABLE_MESSAGE,
	SERVER_KEY_CHANGED_MESSAGE,
	CLIENT_KICKED_MESSAGE,
	CLIENT_INVALID_NICKNAME_MESSAGE,
	CLIENT_INVALID_IDENTITY_MESSAGE,
	CLIENT_REGISTRATION_ENDED_MESSAGE,
	common.REGISTRATION_PENDING_MESSAGE,
	common.REGISTRATION_DECLINED_MESSAGE,
	common.ACCOUNT_CHECK_FAILED_MESSAGE,
}

@(private = "file")
SignInTestSession :: struct {
	config:    Config,
	transport: ClientServerTransport,
	// The server's end, once the client has its keys.
	server:    common.TransportState,
}

// A client that has reached phase: ClientHelloSent, ServerHelloSent or AwaitingAuthResult.
@(private = "file")
signInTestSession_init :: proc(
	session: ^SignInTestSession,
	phase := common.HandshakePhase.AwaitingAuthResult,
) {
	session.config = testConfigWithServers(
		{Server{id = 4801, name = "Sealed", host = "localhost", port = 1}},
	)
	message: string
	ok: bool
	session.transport, message, ok = ClientServerTransport_init(
		session.config.servers[0],
		session.config,
	)
	assert(ok, message)
	serverPrivateKey, serverPublicKey, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a server identity key")
	#partial switch phase {
	case .ClientHelloSent, .ServerHelloSent:
		helloBytes, helloOK := ClientServerTransport_beginHandshake(&session.transport)
		delete(helloBytes)
		assert(helloOK, "expected a ClientHello")
		if phase == .ServerHelloSent {
			_, ephemeral, _ := common.generateKeyExchangeKeyPair()
			sessionID, _ := common.generateSessionID()
			bytes, bytesOK := buildServerHelloPacketBytes(
				&session.transport,
				serverPrivateKey,
				serverPublicKey,
				ephemeral,
				sessionID,
			)
			assert(bytesOK, "expected a ServerHello")
			defer delete(bytes)
			_, handled := ClientServerTransport_handleIncomingPacket(&session.transport, bytes)
			assert(handled, "expected ServerHello accepted")
		}
	case .AwaitingAuthResult:
		session.server, ok = testHandshakeUntilAuthRequest(
			&session.transport,
			serverPrivateKey,
			serverPublicKey,
		)
		assert(ok, "expected the handshake to reach ClientAuthRequest")
	case:
		assert(false, "expected a phase of the handshake")
	}
	assert(
		session.transport.transport.phase == phase,
		fmt.tprintf("expected phase %v, got %v", phase, session.transport.transport.phase),
	)
	session.transport.connection.status = .Handshaking
}

@(private = "file")
signInTestSession_deinit :: proc(session: ^SignInTestSession) {
	common.TransportState_deinit(&session.server)
	ClientServerTransport_deinit(&session.transport)
	Config_deinit(&session.config)
}

@(private = "file")
signInTestDeliver :: proc(
	session: ^SignInTestSession,
	messageType: common.MessageType,
	payload: any,
	sealed := true,
) -> (
	ClientTransportResult,
	bool,
) {
	packetBytes: []u8
	if sealed {
		packetBytes = testSealedServerPacket(&session.server, messageType, payload)
	} else {
		ok: bool
		packetBytes, ok = common.buildPacketBytes(messageType, payload)
		assert(ok, "expected the packet to encode")
	}
	defer delete(packetBytes)
	return ClientServerTransport_handleIncomingPacket(&session.transport, packetBytes)
}

// What the connect state machine makes of the failed transport. The caller frees the event.
@(private = "file")
signInTestFailureEvent :: proc(session: ^SignInTestSession) -> ClientTransportRuntimeEvent {
	event, _ := ClientServerTransport_connectFailed(
		&session.transport,
		time.tick_now(),
		session.transport.lastError,
	)
	return event
}

// Seals one message as the client does and opens it at the server's end, whose strict counter
// takes it only if it carries the next number.
@(private = "file")
signInTestExpectClientPacket :: proc(
	t: ^testing.T,
	session: ^SignInTestSession,
	messageType: common.MessageType,
	sequence: u64,
) {
	packetBytes, ok := ClientServerTransport_buildEncryptedPacketBytes(
		&session.transport,
		messageType,
		common.ClientListRoomsPayload{},
	)
	defer delete(packetBytes)
	testing.expectf(t, ok, "expected the client to seal %v", messageType)
	outer: common.Packet
	assert(cbor.unmarshal(packetBytes, &outer) == nil, "expected a packet")
	defer delete(outer.payload)
	envelope: common.EncryptedPacket
	assert(cbor.unmarshal(outer.payload, &envelope) == nil, "expected the sealed envelope")
	delete(envelope.ciphertext)
	inner, openOK := common.openPacketForSession(&session.server, outer)
	defer delete(inner.payload)
	testing.expectf(
		t,
		openOK && inner.messageType == messageType && envelope.sequence == sequence,
		"expected the server to open %v with sequence %d, got %d (opened %v)",
		messageType,
		sequence,
		envelope.sequence,
		openOK,
	)
}

@(test)
testSealedAuthSuccessIsPacketZeroOfBothCounters :: proc(t: ^testing.T) {
	session: SignInTestSession
	signInTestSession_init(&session)
	defer signInTestSession_deinit(&session)
	transport := &session.transport
	testing.expect(
		t,
		!common.TransportState_canEncrypt(&transport.transport),
		"expected the client to seal nothing before the server answered",
	)

	_, ok := signInTestDeliver(
		&session,
		.ServerAuthSuccess,
		common.ServerAuthSuccessPayload{userId = 12, nickname = "alice", isAdmin = true},
	)
	testing.expect(
		t,
		ok &&
		transport.transport.phase == .Established &&
		transport.authenticatedUserID == 12 &&
		transport.authenticatedIsAdmin &&
		transport.authenticatedNickname == "alice" &&
		!transport.pendingKeysReady,
		"expected the sealed answer to sign the client in",
	)
	testing.expect(
		t,
		transport.transport.controlReceive.nextSequence == 1 &&
		transport.transport.controlSend.nextSequence == 0,
		"expected the answer to be the server's packet 0 and the client to have sent none",
	)
	signInTestExpectClientPacket(t, &session, .ClientListRooms, 0)
	signInTestExpectClientPacket(t, &session, .ClientUserList, 1)

	// The next server packet is number 1, through the runtime handler.
	event := testDeliverServerControl(
		transport,
		&session.server,
		.ServerProtocolError,
		common.ProtocolErrorResponse{message = "later"},
	)
	defer ClientTransportRuntimeEvent_deinit(&event)
	testing.expect(
		t,
		event.message == "later" && transport.transport.controlReceive.nextSequence == 2,
		"expected the counter to go on from the answer",
	)
}

// Registration required, then registered in the same session, at once or after an approval:
// the counters go on, and nothing activates the keys a second time.
@(test)
testSealedRegistrationKeepsCounting :: proc(t: ^testing.T) {
	for approvedLive in ([]bool{false, true}) {
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		transport := &session.transport

		result, ok := signInTestDeliver(
			&session,
			.ServerRegistrationRequired,
			common.ServerRegistrationRequiredPayload{mode = .InviteApproval, message = "code?"},
		)
		defer common.ServerRegistrationRequiredPayload_deinit(&result.registration)
		testing.expect(t, ok && result.hasRegistration, "expected the sealed notice accepted")
		transport.connection.status = .Registering
		signInTestExpectClientPacket(t, &session, .ClientRegister, 0)

		statuses := []common.RegisterStatus{.Created}
		if approvedLive {
			statuses = {.Pending, .Created}
		}
		for status, index in statuses {
			event, eventOK := testDeliverRegistering(
				transport,
				&session.server,
				.ServerRegisterResponse,
				common.ServerRegisterResponsePayload{status = status, auth = {userId = 31}},
			)
			defer ClientTransportRuntimeEvent_deinit(&event)
			testing.expectf(
				t,
				eventOK && transport.transport.controlReceive.nextSequence == u64(index + 2),
				"expected %v as the server's packet %d",
				status,
				index + 1,
			)
		}
		testing.expect(
			t,
			transport.connection.status == .Established && transport.authenticatedUserID == 31,
			"expected the sign-up to connect",
		)
		signInTestExpectClientPacket(t, &session, .ClientListRooms, 1)
	}
}

// A sealed refusal comes from the server, so its text decides as before: a ban or a name in use
// waits for the user, a busy server is tried again.
@(test)
testSealedRefusalIsBelieved :: proc(t: ^testing.T) {
	cases := []struct {
		message:   string,
		kind:      ClientConnectFailureKind,
		retryable: bool,
	} {
		{SERVER_BANNED_MESSAGE + ": spam", .Banned, false},
		{SERVER_IDENTITY_UNAVAILABLE_MESSAGE, .NameUnavailable, false},
		{common.ACCOUNT_CHECK_FAILED_MESSAGE, .AccountCheckFailed, false},
		{common.REGISTRATION_BUSY_MESSAGE, .RegistrationBusy, true},
	}
	for c in cases {
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		_, ok := signInTestDeliver(
			&session,
			.ServerAuthFailure,
			common.ServerAuthFailurePayload{message = c.message},
		)
		testing.expect(t, !ok, "expected the refusal to end the attempt")
		event := signInTestFailureEvent(&session)
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			event.message == c.message &&
			event.failureKind == c.kind &&
			event.retryable == c.retryable,
			"expected %q as %v (retryable %v), got %q as %v (%v)",
			c.message,
			c.kind,
			c.retryable,
			event.message,
			event.failureKind,
			event.retryable,
		)
	}
}

// Protocol 50 (#86): a refused device waits for the user, whatever the reason, and so does a client
// asked for device lists, which it does not have.
@(test)
testSealedDeviceRefusalWaitsForTheUser :: proc(t: ^testing.T) {
	expectRefused :: proc(
		t: ^testing.T,
		messageType: common.MessageType,
		payload: any,
		message: string,
	) {
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		_, ok := signInTestDeliver(&session, messageType, payload)
		event := signInTestFailureEvent(&session)
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			!ok &&
			event.message == message &&
			event.failureKind == .DeviceRefused &&
			!event.retryable,
			"expected %v to end the attempt with %q, got %q as %v",
			messageType,
			message,
			event.message,
			event.failureKind,
		)
		// Why, and the lists that show it, go to whoever checks them.
		if refused, isRefusal := payload.(common.ServerDeviceRefusedPayload); isRefusal {
			testing.expect_value(t, event.deviceRefusal, refused.refusal)
			testing.expect_value(t, len(event.deviceLists), len(refused.lists))
			testing.expect_value(t, session.transport.refusal.lists == nil, true)
		}
	}
	list := [1]u8{1}
	for refusal in common.DeviceRefusal {
		lists := make([dynamic][]u8)
		defer delete(lists)
		append(&lists, list[:])
		expectRefused(
			t,
			.ServerDeviceRefused,
			common.ServerDeviceRefusedPayload{refusal = refusal, lists = lists},
			common.deviceRefusalMessage(refusal),
		)
	}
	expectRefused(
		t,
		.ServerDeviceListRequired,
		common.ServerDeviceListRequiredPayload{},
		common.deviceRefusalMessage(.NotListed),
	)
}

// #86: a device that the server does not know gives it the account's lists, once, and then gets
// another answer to the same sign-in.
@(test)
testSignInBringsTheDeviceLists :: proc(t: ^testing.T) {
	Answer :: enum {
		AuthSuccess,
		AskedAgain,
		Refused,
	}
	for answer in Answer {
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		transport := &session.transport
		append(&session.config.device_lists, strings.clone("0102"), strings.clone("03"))
		ClientServerTransport_setDeviceLists(transport, session.config)

		question := common.ServerDeviceListRequiredPayload{}
		result, ok := signInTestDeliver(&session, .ServerDeviceListRequired, question)
		defer delete(result.responsePacketBytes)
		testing.expect(t, ok && result.bringsLists && result.hasResponse, "expected the lists")
		outer: common.Packet
		assert(cbor.unmarshal(result.responsePacketBytes, &outer) == nil, "expected a packet")
		defer delete(outer.payload)
		inner, openOK := common.openPacketForSession(&session.server, outer)
		defer delete(inner.payload)
		testing.expect(t, openOK && inner.messageType == .ClientStoreDeviceLists, "sealed lists")
		brought: common.ClientStoreDeviceListsPayload
		defer common.ClientStoreDeviceListsPayload_deinit(&brought)
		testing.expect(
			t,
			cbor.unmarshal(inner.payload, &brought) == nil &&
			len(brought.lists) == 2 &&
			slice.equal(brought.lists[0], []u8{1, 2}) &&
			slice.equal(brought.lists[1], []u8{3}) &&
			!brought.hasBundle,
			"expected both lists and no bundle",
		)

		switch answer {
		case .AuthSuccess:
			success := common.ServerAuthSuccessPayload{userId = 12, nickname = "alice"}
			_, ok = signInTestDeliver(&session, .ServerAuthSuccess, success)
			testing.expect(
				t,
				ok && !transport.bringsLists && transport.authenticatedUserID == 12,
				"expected the device signed in",
			)
		case .AskedAgain:
			_, ok = signInTestDeliver(&session, .ServerDeviceListRequired, question)
			testing.expect(t, !ok, "expected no second try")
			testing.expect_value(
				t,
				transport.lastError,
				common.deviceRefusalMessage(.NotListed),
			)
		case .Refused:
			refused := common.ServerDeviceRefusedPayload{refusal = .TooManyDevices}
			_, ok = signInTestDeliver(&session, .ServerDeviceRefused, refused)
			testing.expect(t, !ok, "expected the refusal")
			testing.expect_value(
				t,
				transport.refusal.refusal,
				common.DeviceRefusal.TooManyDevices,
			)
		}
	}
}

// Protocol 50 (#86): the device signs whether the account should get the display name that it signs
// in with, and stops asking once a sign-in went through. A refused one asks again.
@(test)
testSignInAsksForTheRenameUntilItWentThrough :: proc(t: ^testing.T) {
	serverPrivateKey, serverPublicKey, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a server identity key")
	config := testConfigWithServers(
		{Server{id = 4803, name = "Renames", host = "localhost", port = 1}},
	)
	defer Config_deinit(&config)
	// signIn leaves the client registering, one answer away from being signed in.
	signIn :: proc(
		transport: ^ClientServerTransport,
		privateKey: common.IdentityPrivateKeyBytes,
		publicKey: common.IdentityPublicKeyBytes,
	) -> (
		server: common.TransportState,
		claims: common.ClientSignInClaims,
	) {
		handshakeOK: bool
		server, handshakeOK = testHandshakeUntilAuthRequest(
			transport,
			privateKey,
			publicKey,
			&claims,
		)
		assert(handshakeOK, "expected the handshake to reach ClientAuthRequest")
		required := testSealedServerPacket(
			&server,
			.ServerRegistrationRequired,
			common.ServerRegistrationRequiredPayload{mode = .InviteOnly, message = "code?"},
		)
		defer delete(required)
		result, handled := ClientServerTransport_handleIncomingPacket(transport, required)
		assert(handled && result.hasRegistration, "expected the registration notice")
		common.ServerRegistrationRequiredPayload_deinit(&result.registration)
		return
	}
	for ask in ([]bool{false, true}) {
		transport, message, ok := ClientServerTransport_init(config.servers[0], config)
		assert(ok, message)
		defer ClientServerTransport_deinit(&transport)
		testing.expect(t, !transport.renameAccount, "expected no rename unless somebody asks")
		transport.renameAccount = ask
		server, claims := signIn(&transport, serverPrivateKey, serverPublicKey)
		defer common.TransportState_deinit(&server)
		testing.expectf(
			t,
			claims.renameAccount == ask &&
			claims.accountKey == transport.clientIdentityPublicKey,
			"expected renameAccount %v signed, got %v",
			ask,
			claims.renameAccount,
		)
		refused, _ := testDeliverRegistering(
			&transport,
			&server,
			.ServerRegisterResponse,
			common.ServerRegisterResponsePayload{status = .Refused, message = "no"},
		)
		ClientTransportRuntimeEvent_deinit(&refused)
		testing.expect(
			t,
			transport.renameAccount == ask,
			"expected the wish kept while nobody is signed in",
		)
		created, _ := testDeliverRegistering(
			&transport,
			&server,
			.ServerRegisterResponse,
			common.ServerRegisterResponsePayload {
				status = .Created,
				message = "ok",
				auth = {userId = 9, nickname = "someone", message = "ok"},
			},
		)
		defer ClientTransportRuntimeEvent_deinit(&created)
		testing.expectf(
			t,
			created.kind == .Connected &&
			created.signedInName == transport.nickname &&
			!transport.renameAccount,
			"expected the sign-in to end the wish, got %v as %q",
			created.kind,
			created.signedInName,
		)
	}
}

// A server that was removed and added again is not pinned, so which key store is its own shows only
// in the handshake. The name in it decides whether the rename is asked for all the same.
@(test)
testRenameIsAskedForOnAServerThatIsNotPinned :: proc(t: ^testing.T) {
	serverPrivateKey, serverPublicKey, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a server identity key")
	config := testConfigWithServers(
		{Server{id = 4804, name = "Again", host = "localhost", port = 1}},
	)
	defer Config_deinit(&config)
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverPublicKey))
	defer delete(fingerprint)

	Case :: struct {
		signedInName: string, // "" for a server where this profile has never been
		ask:          bool,
	}
	for entry in ([]Case{{"", false}, {config.display_name, false}, {"an older name", true}}) {
		dir := configTestCreateTempDir("haychat-rename-test")
		defer configTestRemovePathIfExists(dir)
		if len(entry.signedInName) > 0 {
			store := keyStoreLoad(keyStorePath(dir, fingerprint), serverPublicKey)
			defer KeyStore_deinit(&store)
			store.signedInName = strings.clone(entry.signedInName)
			saved, reason := KeyStore_save(&store)
			assert(saved, reason)
		}
		transport, message, ok := ClientServerTransport_init(config.servers[0], config)
		assert(ok, message)
		defer ClientServerTransport_deinit(&transport)
		transport.keyStoreDir = strings.clone(dir)
		claims: common.ClientSignInClaims
		server, handshakeOK := testHandshakeUntilAuthRequest(
			&transport,
			serverPrivateKey,
			serverPublicKey,
			&claims,
		)
		defer common.TransportState_deinit(&server)
		assert(handshakeOK, "expected the handshake to reach ClientAuthRequest")
		testing.expectf(
			t,
			claims.renameAccount == entry.ask,
			"last signed in as %q: expected renameAccount %v, got %v",
			entry.signedInName,
			entry.ask,
			claims.renameAccount,
		)
	}
}

// An unencrypted ServerAuthSuccess or ServerRegistrationRequired is not the server's: the
// attempt ends, nothing in it is taken, and the client tries again.
@(test)
testUnsealedSignInAnswerIsRefused :: proc(t: ^testing.T) {
	Answer :: struct {
		messageType: common.MessageType,
		payload:     any,
	}
	answers := []Answer {
		{.ServerAuthSuccess, common.ServerAuthSuccessPayload{userId = 1, isAdmin = true}},
		{
			.ServerRegistrationRequired,
			common.ServerRegistrationRequiredPayload{mode = .InviteOnly, message = "code?"},
		},
	}
	for answer in answers {
		for phase in ([]common.HandshakePhase{
			.ClientHelloSent,
			.ServerHelloSent,
			.AwaitingAuthResult,
		}) {
			session: SignInTestSession
			signInTestSession_init(&session, phase)
			defer signInTestSession_deinit(&session)
			result, ok := signInTestDeliver(
				&session,
				answer.messageType,
				answer.payload,
				sealed = false,
			)
			testing.expectf(
				t,
				!ok &&
				!result.hasRegistration &&
				session.transport.transport.phase == .Failed &&
				session.transport.authenticatedUserID == 0 &&
				!session.transport.pendingKeysReady &&
				!common.TransportState_hasKeys(&session.transport.transport),
				"expected an unencrypted %v refused in phase %v",
				answer.messageType,
				phase,
			)
			event := signInTestFailureEvent(&session)
			defer ClientTransportRuntimeEvent_deinit(&event)
			testing.expect(
				t,
				event.retryable && event.message == UNSEALED_SIGN_IN_ANSWER_MESSAGE,
				"expected the client to try again",
			)
		}
	}
}

// An unencrypted refusal can come from anyone on the network. Whatever it says and whenever it
// comes, its text is not shown and the client tries again with its usual back-off, exactly as
// after a dropped connection.
@(test)
testUnsealedRefusalIsNeverFinal :: proc(t: ^testing.T) {
	phases := []common.HandshakePhase{.ClientHelloSent, .ServerHelloSent, .AwaitingAuthResult}
	for phase in phases {
		messages := make([dynamic]string, context.temp_allocator)
		append(&messages, ..SIGN_IN_TEST_FINAL_MESSAGES)
		append(&messages, "", "invalid client auth signature", "visit evil.example")
		if phase != .ClientHelloSent {
			// A server that sent ServerHello has accepted the version.
			append(&messages, SERVER_UNSUPPORTED_VERSION_MESSAGE)
		}
		for message in messages {
			for messageType in ([]common.MessageType{.ServerAuthFailure, .ServerProtocolError}) {
				session: SignInTestSession
				signInTestSession_init(&session, phase)
				defer signInTestSession_deinit(&session)
				payload: any = common.ServerAuthFailurePayload{message = message}
				if messageType == .ServerProtocolError {
					payload = common.ProtocolErrorResponse{message = message}
				}
				_, ok := signInTestDeliver(&session, messageType, payload, sealed = false)
				event := signInTestFailureEvent(&session)
				defer ClientTransportRuntimeEvent_deinit(&event)
				testing.expectf(
					t,
					!ok &&
					event.retryable &&
					event.failureKind == .Other &&
					event.message == UNSEALED_REFUSAL_MESSAGE &&
					session.transport.connection.status == .Disconnected,
					"expected an unencrypted %v %q in phase %v retried in the client's own " +
					"words, got %q as %v",
					messageType,
					message,
					phase,
					event.message,
					event.failureKind,
				)
			}
		}
	}
}

// The two refusals an honest server sends before any keys exist stay understandable: another
// protocol version (from an older or a newer server alike) and too many handshakes from this
// address. Neither stops the client, because anybody can send them: the version waits the
// longest back-off, once, and does not count as more than one failed attempt.
@(test)
testUnsealedVersionAndRateRefusalsStayReadable :: proc(t: ^testing.T) {
	cases := []struct {
		messageType: common.MessageType,
		message:     string,
		kind:        ClientConnectFailureKind,
		wait:        time.Duration, // less the jitter
	} {
		{
			.ServerProtocolError,
			SERVER_UNSUPPORTED_VERSION_MESSAGE,
			.ProtocolMismatch,
			RECONNECT_MAX_DELAY,
		},
		{
			.ServerAuthFailure,
			common.HANDSHAKE_ADDRESS_RATE_MESSAGE,
			.Other,
			RECONNECT_BASE_DELAY,
		},
	}
	for c in cases {
		session: SignInTestSession
		signInTestSession_init(&session, .ClientHelloSent)
		defer signInTestSession_deinit(&session)
		payload: any = common.ServerAuthFailurePayload{message = c.message}
		if c.messageType == .ServerProtocolError {
			payload = common.ProtocolErrorResponse{message = c.message}
		}
		signInTestDeliver(&session, c.messageType, payload, sealed = false)
		now := time.tick_now()
		event, _ := ClientServerTransport_connectFailed(
			&session.transport,
			now,
			session.transport.lastError,
		)
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			event.message == c.message && event.failureKind == c.kind && event.retryable,
			"expected %q as %v and retried, got %q as %v",
			c.message,
			c.kind,
			event.message,
			event.failureKind,
		)
		connection := &session.transport.connection
		wait := time.tick_diff(now, event.retryAt)
		testing.expectf(
			t,
			connection.status == .Disconnected &&
			connection.failedAttempts == 1 &&
			wait <= c.wait &&
			f64(wait) >= f64(c.wait) * (1 - RECONNECT_JITTER_FRACTION),
			"expected the next attempt after %q in about %v, got %v",
			c.message,
			c.wait,
			wait,
		)
	}
}

// The banner says that the versions differ and when the client tries again, not that it gave up.
@(test)
testVersionMismatchBannerCountsDown :: proc(t: ^testing.T) {
	config := testConfigWithServers(
		{Server{id = 4802, name = "Other version", host = "localhost", port = 1}},
	)
	defer Config_deinit(&config)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	now := time.tick_now()
	event := ClientTransportRuntimeEvent {
		kind        = .ConnectFailed,
		serverID    = 4802,
		message     = strings.clone(SERVER_UNSUPPORTED_VERSION_MESSAGE),
		failureKind = .ProtocolMismatch,
		retryable   = true,
		retryAt     = time.tick_add(now, RECONNECT_MAX_DELAY),
	}
	defer ClientTransportRuntimeEvent_deinit(&event)
	State_connectionFailed(&state, &event)
	banner := buildConnectionBanner(&state, now)
	testing.expectf(
		t,
		banner.text ==
			"Could not connect to Other version: This client and the server speak different " +
			"protocol versions. Update the client or the server so they match. " +
			"Reconnecting in 30 s" &&
		banner.showRetry,
		"expected the banner to explain the versions and count down, got %q",
		banner.text,
	)
}

// Packet 0 of a session is the answer to the sign-in. Any other type, even a sealed one from
// the server itself, ends the attempt: nothing is signed in or registering by it.
@(test)
testSealedAnswerOfAnotherTypeIsRefused :: proc(t: ^testing.T) {
	for messageType in common.MessageType {
		#partial switch messageType {
		case .ServerAuthSuccess,
		     .ServerRegistrationRequired,
		     .ServerAuthFailure,
		     .ServerDeviceListRequired,
		     .ServerDeviceRefused,
		     .ServerProtocolError:
			continue
		}
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		// The type most like an answer carries what would sign the client in.
		payload: any = common.ServerAuthSuccessPayload{userId = 9, message = "ok"}
		if messageType == .ServerRegisterResponse {
			payload = common.ServerRegisterResponsePayload {
				status = .Created,
				message = "ok",
				auth = {userId = 9, message = "ok"},
			}
		}
		result, ok := signInTestDeliver(&session, messageType, payload)
		event := signInTestFailureEvent(&session)
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			!ok &&
			!result.hasRegistration &&
			session.transport.authenticatedUserID == 0 &&
			!common.TransportState_canEncrypt(&session.transport.transport) &&
			event.retryable &&
			event.failureKind == .Other &&
			event.message == fmt.tprintf("unexpected answer to the sign-in: %v", messageType),
			"expected a sealed %v refused as the answer to a sign-in, got %q as %v",
			messageType,
			event.message,
			event.failureKind,
		)
		free_all(context.temp_allocator)
	}
}

// A sealed answer that does not open with the session's keys (made up, or not the first of
// its session) ends the attempt, which is tried again.
@(test)
testSealedAnswerThatDoesNotOpenIsRetried :: proc(t: ^testing.T) {
	for wrongKey in ([]bool{false, true}) {
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		if wrongKey {
			session.server.controlSend.key[0] ~= 1
		} else {
			session.server.controlSend.nextSequence = 1
		}
		_, ok := signInTestDeliver(
			&session,
			.ServerAuthFailure,
			common.ServerAuthFailurePayload{message = SERVER_BANNED_MESSAGE},
		)
		event := signInTestFailureEvent(&session)
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			!ok && event.retryable && !strings.contains(event.message, "banned"),
			"expected the answer refused and retried, got %q",
			event.message,
		)
	}
	// Nothing sealed can arrive before the client has keys.
	session: SignInTestSession
	signInTestSession_init(&session, .ServerHelloSent)
	defer signInTestSession_deinit(&session)
	packetBytes, encodeOK := common.buildPacketBytes(.EncryptedPacket, common.EncryptedPacket{})
	assert(encodeOK, "expected the packet to encode")
	defer delete(packetBytes)
	_, ok := ClientServerTransport_handleIncomingPacket(&session.transport, packetBytes)
	testing.expect(
		t,
		!ok && !common.TransportState_hasKeys(&session.transport.transport),
		"expected a sealed packet without keys to end the attempt",
	)
}

// After the sign-in too, an unencrypted error is not the server's: it ends the session like any
// other packet that does not belong there, and its text is not shown.
@(test)
testUnsealedErrorAfterTheSignInIsNotShown :: proc(t: ^testing.T) {
	forged, encodeOK := common.buildPacketBytes(
		.ServerProtocolError,
		common.ProtocolErrorResponse{message = "visit evil.example"},
	)
	assert(encodeOK, "expected the packet to encode")
	defer delete(forged)

	for registering in ([]bool{false, true}) {
		session: SignInTestSession
		signInTestSession_init(&session)
		defer signInTestSession_deinit(&session)
		transport := &session.transport
		event: ClientTransportRuntimeEvent
		ok: bool
		if registering {
			result, requiredOK := signInTestDeliver(
				&session,
				.ServerRegistrationRequired,
				common.ServerRegistrationRequiredPayload{mode = .InviteOnly},
			)
			assert(requiredOK, "expected the sealed notice accepted")
			common.ServerRegistrationRequiredPayload_deinit(&result.registration)
			transport.connection.status = .Registering
			event, ok = ClientServerTransport_handleRegisteringPacketBytes(transport, {}, forged)
		} else {
			_, successOK := signInTestDeliver(
				&session,
				.ServerAuthSuccess,
				common.ServerAuthSuccessPayload{userId = 12},
			)
			assert(successOK, "expected the sealed answer accepted")
			transport.connection.status = .Established
			event, ok = ClientServerTransport_handleRuntimePacketBytes(transport, forged)
		}
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			ok &&
			!strings.contains(event.message, "evil") &&
			!strings.contains(transport.lastError, "evil") &&
			transport.transport.phase == .Failed,
			"expected the session ended without the packet's text, got %q",
			event.message,
		)
	}
}
