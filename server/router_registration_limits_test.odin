package server

import "../common"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import ENet "vendor:ENet"

// Per-address sign-up and handshake limits (#105, #258, router_registration_limits.odin). The
// router test harness zeroes ServerConfig, which turns every per-address limit off; each test
// sets the ones it checks. Two addresses: one goes over the limit, the other is not affected.

@(private = "file")
LIMITS_TEST_ADDRESS_A :: [4]u8{192, 0, 2, 10}
@(private = "file")
LIMITS_TEST_ADDRESS_B :: [4]u8{198, 51, 100, 20}

// Makes peerID a connected session from octets, as NetworkPeerConnected does.
@(private = "file")
routerLimitsTestConnect :: proc(h: ^RouterTestHarness, peerID: u32, octets: [4]u8) {
	address := registrationAddressFromENet(ENet.Address{host = transmute(u32)octets})
	h.state.connectedPeers[peerID] = true
	if session, ok := &h.state.peerSessions[peerID]; ok {
		session.peerAddress = address
		return
	}
	session := RouterPeerSession_init()
	session.peerAddress = address
	MainRouterState_setPeerSession(&h.state, peerID, session)
}

// Reads the ServerAuthFailure that refused peerID and its disconnect: sealed for a session that
// has keys (transport, the client's end), readable before that.
@(private = "file")
routerLimitsTestExpectAuthFailure :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	message: string,
	transport: ^common.TransportState = nil,
) {
	packet: common.Packet
	if transport != nil {
		packet = routerTestOpenInnerPacket(h, transport)
	} else {
		send := routerPollNetworkSend(h)
		defer delete(send.data)
		packet = routerDecodePacketBytes(send.data)
	}
	defer delete(packet.payload)
	failure: common.ServerAuthFailurePayload
	assert(cbor.unmarshal(packet.payload, &failure) == nil, "expected an auth failure payload")
	defer delete(failure.message)
	assert(
		packet.messageType == .ServerAuthFailure && failure.message == message,
		fmt.tprintf("expected ServerAuthFailure %q, got %v %q", message, packet.messageType,
			failure.message),
	)
	assert(routerPollDisconnect(h).peerId == peerID, "expected the refused session disconnected")
}

// Sends a code that does not parse and expects the answer, which never reaches the database.
@(private = "file")
routerLimitsTestBadCode :: proc(
	h: ^RouterTestHarness,
	client: ^RouterRegistrationTestClient,
	expected: string,
) {
	routerRegistrationTestRegister(h, client, "not-a-code")
	response := routerRegistrationTestResponse(h, client)
	defer common.ServerRegisterResponsePayload_deinit(&response)
	assert(
		response.status == .Refused && response.message == expected,
		fmt.tprintf("expected Refused %q, got %v", expected, response),
	)
	routerTestExpectNoDatabaseQuery(h, "a refused ClientRegister")
}

// IPv4 and IPv4-mapped IPv6 are one address; other IPv6 addresses group by /64.
@(test)
testRegistrationAddressNormalisesIPv4MappedAndGroupsIPv6 :: proc(t: ^testing.T) {
	_ = t
	ipv4 := registrationAddressFromENet(ENet.Address{host = transmute(u32)LIMITS_TEST_ADDRESS_A})
	mapped := registrationAddressFromIPv6(
		{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 0, 2, 10},
	)
	assert(ipv4 == mapped, fmt.tprintf("expected ::ffff:192.0.2.10 as 192.0.2.10, got %v", mapped))
	buffer: [64]u8
	text := registrationAddressText(ipv4, buffer[:])
	assert(text == "192.0.2.10", fmt.tprintf("expected the dotted address, got %q", text))
	other := registrationAddressFromIPv4(LIMITS_TEST_ADDRESS_B)
	assert(ipv4 != other, "expected two IPv4 addresses kept apart")

	// 2001:db8:1:2::1 and 2001:db8:1:2:ffff::9 share a /64; 2001:db8:1:3::1 does not.
	first := registrationAddressFromIPv6(
		{0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0, 0, 0, 0, 0, 0, 0, 1},
	)
	sameNetwork := registrationAddressFromIPv6(
		{0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0xff, 0xff, 0, 0, 0, 0, 0, 9},
	)
	nextNetwork := registrationAddressFromIPv6(
		{0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 3, 0, 0, 0, 0, 0, 0, 0, 1},
	)
	assert(first == sameNetwork, "expected one /64 to be one address")
	assert(first != nextNetwork, "expected another /64 to be another address")
	text = registrationAddressText(first, buffer[:])
	assert(text == "2001:db8:1:2::/64", fmt.tprintf("expected the /64, got %q", text))
	// An address that only looks mapped in its last bytes is an ordinary IPv6 one.
	notMapped := registrationAddressFromIPv6(
		{0x20, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 0, 2, 10},
	)
	assert(notMapped != ipv4, "expected a non-mapped prefix not taken for IPv4")
}

// One address may hold only its share of the registering sessions; another is not affected.
@(test)
testRegistrationAddressShareOfRegisteringSessions :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.registrationIPSessions = 2

	routerLimitsTestConnect(&h, 1, LIMITS_TEST_ADDRESS_A)
	first := routerRegistrationTestBegin(&h, 1)
	defer common.TransportState_deinit(&first.transport)
	routerLimitsTestConnect(&h, 2, LIMITS_TEST_ADDRESS_A)
	second := routerRegistrationTestBegin(&h, 2)
	defer common.TransportState_deinit(&second.transport)
	routerLimitsTestConnect(&h, 3, LIMITS_TEST_ADDRESS_A)
	third := routerRegistrationTestBegin(&h, 3, expectRequired = false)
	routerLimitsTestExpectAuthFailure(
		&h,
		third.peerID,
		common.REGISTRATION_ADDRESS_BUSY_MESSAGE,
		&third.transport,
	)
	session, _ := MainRouterState_getPeerSession(&h.state, 3)
	assert(!session.isRegistering, "expected the third session from one address not registering")

	routerLimitsTestConnect(&h, 4, LIMITS_TEST_ADDRESS_B)
	other := routerRegistrationTestBegin(&h, 4)
	defer common.TransportState_deinit(&other.transport)

	// A session that ends frees its place in the share.
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	routerLimitsTestConnect(&h, 5, LIMITS_TEST_ADDRESS_A)
	again := routerRegistrationTestBegin(&h, 5)
	defer common.TransportState_deinit(&again.transport)
}

// Starting to sign up and every ClientRegister take a token from the address's bucket; an
// empty bucket refuses both, refusals take nothing, another address keeps its own bucket, and
// the bucket refills with time.
@(test)
testRegistrationAddressAttemptBucket :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.registrationIPAttemptsBurst = 3
	h.pm.config.registrationIPAttemptsPerMinute = 1

	routerLimitsTestConnect(&h, 1, LIMITS_TEST_ADDRESS_A)
	client := routerRegistrationTestBegin(&h, 1)
	defer common.TransportState_deinit(&client.transport)
	routerLimitsTestBadCode(&h, &client, common.INVITE_CODE_INVALID_MESSAGE)
	routerLimitsTestBadCode(&h, &client, common.INVITE_CODE_INVALID_MESSAGE)
	// The bucket is empty: the next ClientRegister is refused before the code is read.
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &client, text, "hello")
	limited := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&limited)
	assert(
		limited.status == .Refused &&
		limited.message == common.REGISTRATION_ADDRESS_RATE_MESSAGE,
		fmt.tprintf("expected the attempt refused for the address, got %v", limited),
	)
	routerTestExpectNoDatabaseQuery(&h, "a ClientRegister past the address's attempts")
	still, _ := MainRouterState_getPeerSession(&h.state, 1)
	assert(still.isRegistering, "expected the limited session to stay registering")

	// A new session from the same address cannot start signing up.
	routerLimitsTestConnect(&h, 2, LIMITS_TEST_ADDRESS_A)
	refused := routerRegistrationTestBegin(&h, 2, expectRequired = false)
	routerLimitsTestExpectAuthFailure(
		&h,
		refused.peerID,
		common.REGISTRATION_ADDRESS_RATE_MESSAGE,
		&refused.transport,
	)

	// Another address starts and registers as usual.
	routerLimitsTestConnect(&h, 3, LIMITS_TEST_ADDRESS_B)
	other := routerRegistrationTestBegin(&h, 3)
	defer common.TransportState_deinit(&other.transport)
	routerLimitsTestBadCode(&h, &other, common.INVITE_CODE_INVALID_MESSAGE)

	// Refusals took nothing, and a minute brings one token back (1 per minute).
	limits := registrationLimitsFromConfig(h.pm.config)
	addressA := registrationAddressFromIPv4(LIMITS_TEST_ADDRESS_A)
	entry, tracked := h.state.registrationAddresses[addressA]
	assert(tracked && entry.attemptTokens < 1, "expected address A's bucket empty")
	later := time.tick_add(time.tick_now(), 61 * time.Second)
	assert(
		MainRouterState_registrationTakeAttempt(&h.state, limits, addressA, later),
		"expected a token back after a minute",
	)
	assert(
		!MainRouterState_registrationTakeAttempt(&h.state, limits, addressA, later),
		"expected only one token back after a minute",
	)
}

// In Invite + approval mode one address may make only so many sign-up requests in an hour; an
// answer that made no request gives its token back, another address is not affected, and the
// limit does not apply outside that mode.
@(test)
testRegistrationAddressRequestBucket :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.registrationIPRequestsPerHour = 1
	addressB := registrationAddressFromIPv4(LIMITS_TEST_ADDRESS_B)

	routerLimitsTestConnect(&h, 1, LIMITS_TEST_ADDRESS_A)
	first := routerRegistrationTestBegin(&h, 1, mode = .InviteApproval)
	defer common.TransportState_deinit(&first.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &first, text, "a friend sent me")
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult {
				outcome = .Pending,
				request = common.RegistrationRequestSummary {
					id = 9,
					nickname = strings.clone("applicant"),
					reason = strings.clone("a friend sent me"),
					status = .Pending,
				},
				pendingCount = 1,
			},
		},
	)
	pending := routerRegistrationTestResponse(&h, &first)
	defer common.ServerRegisterResponsePayload_deinit(&pending)
	assert(pending.status == .Pending, "expected the first request to wait")

	// A second request from the same address within the hour is refused before the database.
	routerLimitsTestConnect(&h, 2, LIMITS_TEST_ADDRESS_A)
	second := routerRegistrationTestBegin(&h, 2, mode = .InviteApproval)
	defer common.TransportState_deinit(&second.transport)
	routerRegistrationTestRegister(&h, &second, text, "me too")
	limited := routerRegistrationTestResponse(&h, &second)
	defer common.ServerRegisterResponsePayload_deinit(&limited)
	assert(
		limited.status == .Refused &&
		limited.message == common.REGISTRATION_ADDRESS_REQUESTS_MESSAGE,
		fmt.tprintf("expected the request refused for the address, got %v", limited),
	)
	routerTestExpectNoDatabaseQuery(&h, "a request past the address's limit")

	// Outside Invite + approval mode the same address still reaches the database.
	routerLimitsTestConnect(&h, 3, LIMITS_TEST_ADDRESS_A)
	inviteOnly := routerRegistrationTestBegin(&h, 3, mode = .InviteOnly)
	defer common.TransportState_deinit(&inviteOnly.transport)
	routerRegistrationTestRegister(&h, &inviteOnly, text)
	inviteQuery := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(inviteQuery.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		inviteQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult{outcome = .InvalidCode},
		},
	)
	invalid := routerRegistrationTestResponse(&h, &inviteOnly)
	defer common.ServerRegisterResponsePayload_deinit(&invalid)
	assert(invalid.message == common.INVITE_CODE_INVALID_MESSAGE, "expected the usual refusal")

	// Another address makes its request; an answer that made none gives the token back.
	routerLimitsTestConnect(&h, 4, LIMITS_TEST_ADDRESS_B)
	other := routerRegistrationTestBegin(&h, 4, mode = .InviteApproval)
	defer common.TransportState_deinit(&other.transport)
	routerRegistrationTestRegister(&h, &other, text, "hello")
	otherQuery := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(otherQuery.request)
	reservedEntry := h.state.registrationAddresses[addressB]
	assert(reservedEntry.requestTokens < 1, "expected address B's token reserved in flight")
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		otherQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRegisterResult{outcome = .InvalidCode},
		},
	)
	otherInvalid := routerRegistrationTestResponse(&h, &other)
	defer common.ServerRegisterResponsePayload_deinit(&otherInvalid)
	assert(
		otherInvalid.message == common.INVITE_CODE_INVALID_MESSAGE,
		"expected address B's answer from the database",
	)
	refunded := h.state.registrationAddresses[addressB]
	assert(refunded.requestTokens >= 1, "expected address B's token given back")
}

// The table forgets addresses whose buckets are full again and never grows past its cap.
@(test)
testRegistrationAddressTableIsBounded :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.registrationIPAttemptsBurst = 2
	h.pm.config.registrationIPAttemptsPerMinute = 60
	limits := registrationLimitsFromConfig(h.pm.config)

	now := time.tick_now()
	for index in 0 ..< REGISTRATION_ADDRESS_TABLE_MAX + 10 {
		octets := [4]u8{10, u8(index >> 16), u8(index >> 8), u8(index)}
		address := registrationAddressFromIPv4(octets)
		// Each address a nanosecond after the last, so the oldest is the first.
		at := time.tick_add(now, time.Duration(index))
		assert(
			MainRouterState_registrationTakeAttempt(&h.state, limits, address, at),
			"expected a new address to start with tokens",
		)
		assert(
			len(h.state.registrationAddresses) <= REGISTRATION_ADDRESS_TABLE_MAX,
			fmt.tprintf("expected at most %d addresses, got %d", REGISTRATION_ADDRESS_TABLE_MAX,
				len(h.state.registrationAddresses)),
		)
	}
	// The newest address is tracked; the oldest was forgotten for it.
	newest := registrationAddressFromIPv4({10, 0, 0x10, 0x09})
	oldest := registrationAddressFromIPv4({10, 0, 0, 0})
	_, newestTracked := h.state.registrationAddresses[newest]
	_, oldestTracked := h.state.registrationAddresses[oldest]
	assert(newestTracked && !oldestTracked, "expected the oldest address evicted, not the newest")

	// Not yet refilled: nothing is pruned. Two seconds later every bucket is full and all go.
	MainRouterState_pruneRegistrationAddresses(
		&h.state,
		limits,
		time.tick_add(now, REGISTRATION_ADDRESS_TABLE_MAX + 10),
	)
	assert(
		len(h.state.registrationAddresses) == REGISTRATION_ADDRESS_TABLE_MAX,
		"expected used addresses kept",
	)
	MainRouterState_pruneRegistrationAddresses(
		&h.state,
		limits,
		time.tick_add(now, 2 * time.Second),
	)
	assert(len(h.state.registrationAddresses) == 0, "expected idle addresses forgotten")
}

// A ClientRegister whose database request fails (MainRouterState_failPendingDatabaseRequests)
// made no sign-up request, so the address gets its reserved request token back.
@(test)
testRegistrationAddressRequestTokenReturnsOnDatabaseFailure :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.registrationIPRequestsPerHour = 1
	address := registrationAddressFromIPv4(LIMITS_TEST_ADDRESS_A)

	routerLimitsTestConnect(&h, 1, LIMITS_TEST_ADDRESS_A)
	client := routerRegistrationTestBegin(&h, 1, mode = .InviteApproval)
	defer common.TransportState_deinit(&client.transport)
	_, text := routerRegistrationTestCode()
	defer delete(text)
	routerRegistrationTestRegister(&h, &client, text, "a friend sent me")
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
	reserved := h.state.registrationAddresses[address]
	assert(reserved.requestTokens < 1, "expected the token reserved while in flight")

	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "Database unavailable")
	refused := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&refused)
	assert(refused.status == .Refused, fmt.tprintf("expected Refused, got %v", refused))
	refunded := h.state.registrationAddresses[address]
	assert(
		refunded.requestTokens >= 1,
		fmt.tprintf("expected the token back, got %v", refunded.requestTokens),
	)
}

// A ClientHello packet with fresh keys; kemKeyIsValid false gives it an ML-KEM key that fails
// the modulus check. The caller frees it.
@(private = "file")
routerLimitsTestHelloBytes :: proc(kemKeyIsValid := true) -> []u8 {
	_, identityPublic, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a client identity key")
	ephemeralPrivate, ephemeralPublic, ephemeralOK := common.generateKeyExchangeKeyPair()
	assert(ephemeralOK, "expected a client ephemeral key")
	defer ecdh.private_key_clear(&ephemeralPrivate)
	hello := common.ClientHello {
		version                  = common.protocolVersion,
		nickname                 = "limits-tester",
		clientDeviceKey          = common.DevicePublicKeyBytes(identityPublic),
		clientEphemeralPublicKey = ephemeralPublic,
	}
	if kemKeyIsValid {
		kemPrivate := new(mlkem.Decapsulation_Key)
		defer free(kemPrivate)
		defer mlkem.decapsulation_key_clear(kemPrivate)
		kemOK: bool
		hello.clientKemPublicKey, kemOK = common.generateTransportKemKeyPair(kemPrivate)
		assert(kemOK, "expected a client ML-KEM key")
	} else {
		for index in 0 ..< len(hello.clientKemPublicKey) {
			hello.clientKemPublicKey[index] = 0xff
		}
	}
	helloBytes, helloOK := common.buildPacketBytes(.ClientHello, hello)
	assert(helloOK, "expected ClientHello to encode")
	return helloBytes
}

// Connects peerID from octets and hands the router one handshake packet from it.
@(private = "file")
routerLimitsTestSendHandshake :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	octets: [4]u8,
	packetBytes: []u8,
) {
	routerLimitsTestConnect(h, peerID, octets)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = packetBytes},
	)
}

// Connects peerID from octets, sends a good ClientHello and expects ServerHello and the
// challenge.
@(private = "file")
routerLimitsTestExpectHandshake :: proc(h: ^RouterTestHarness, peerID: u32, octets: [4]u8) {
	helloBytes := routerLimitsTestHelloBytes()
	defer delete(helloBytes)
	routerLimitsTestSendHandshake(h, peerID, octets, helloBytes)
	for expected in ([]common.MessageType{.ServerHello, .ServerAuthChallenge}) {
		send := routerPollNetworkSend(h)
		defer delete(send.data)
		packet := routerDecodePacketBytes(send.data)
		defer delete(packet.payload)
		assert(
			send.peerId == peerID && packet.messageType == expected,
			fmt.tprintf("expected %v for peer %d, got %v for %d", expected, peerID,
				packet.messageType, send.peerId),
		)
	}
}

// Moves address's last refill into the past, as if time had gone by since.
@(private = "file")
routerLimitsTestAge :: proc(
	h: ^RouterTestHarness,
	address: RegistrationAddress,
	by: time.Duration,
) {
	entry, ok := &h.state.registrationAddresses[address]
	assert(ok, "expected the address tracked")
	entry.refilledAt = time.tick_add(entry.refilledAt, -by)
}

// #258: a burst of hellos from one address is cut off while another address still connects,
// refusals take nothing, and the same address connects again once a token is back.
@(test)
testHandshakeAddressBucket :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	// One a minute, so no token comes back while the test runs.
	h.pm.config.handshakeIPBurst = 3
	h.pm.config.handshakeIPPerMinute = 1
	addressA := registrationAddressFromIPv4(LIMITS_TEST_ADDRESS_A)

	for peerID in u32(1) ..= 3 {
		routerLimitsTestExpectHandshake(&h, peerID, LIMITS_TEST_ADDRESS_A)
	}
	helloBytes := routerLimitsTestHelloBytes()
	defer delete(helloBytes)
	for peerID in u32(4) ..= 5 {
		routerLimitsTestSendHandshake(&h, peerID, LIMITS_TEST_ADDRESS_A, helloBytes)
		routerLimitsTestExpectAuthFailure(&h, peerID, common.HANDSHAKE_ADDRESS_RATE_MESSAGE)
		session, _ := MainRouterState_getPeerSession(&h.state, peerID)
		assert(
			session.transport.phase == .Failed && session.sessionID == {},
			fmt.tprintf("expected no handshake for peer %d, got %v", peerID,
				session.transport.phase),
		)
	}

	routerLimitsTestExpectHandshake(&h, 6, LIMITS_TEST_ADDRESS_B)

	// The two refusals took nothing: a minute later exactly one more hello gets in.
	routerLimitsTestAge(&h, addressA, 61 * time.Second)
	routerLimitsTestExpectHandshake(&h, 7, LIMITS_TEST_ADDRESS_A)
	routerLimitsTestSendHandshake(&h, 8, LIMITS_TEST_ADDRESS_A, helloBytes)
	routerLimitsTestExpectAuthFailure(&h, 8, common.HANDSHAKE_ADDRESS_RATE_MESSAGE)
	routerTestExpectNoDatabaseQuery(&h, "expected no hello to reach the database")
}

// #258: the limiter decides before it reads the hello, so nothing in it changes the answer: a
// payload that does not decode and a key that would fail its modulus check are refused for the
// address, not for what they carry. With a token each gets its own refusal, and costs it.
@(test)
testHandshakeAddressLimitDecidesBeforeReadingTheHello :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.handshakeIPBurst = 2
	h.pm.config.handshakeIPPerMinute = 1

	badKey := routerLimitsTestHelloBytes(kemKeyIsValid = false)
	defer delete(badKey)
	undecodable := routerEncodePacketBytes(
		common.Packet{messageType = .ClientHello, payload = {0xff, 0xff, 0xff}},
	)
	defer delete(undecodable)
	hellos := [][]u8{badKey, undecodable}
	refusals := []string{"Invalid key exchange key", "Invalid ClientHello payload"}

	for hello, index in hellos {
		peerID := u32(index + 1)
		routerLimitsTestSendHandshake(&h, peerID, LIMITS_TEST_ADDRESS_A, hello)
		send := routerPollNetworkSend(&h)
		defer delete(send.data)
		packet := routerDecodePacketBytes(send.data)
		defer delete(packet.payload)
		payload: common.ProtocolErrorResponse
		assert(cbor.unmarshal(packet.payload, &payload) == nil, "expected the error payload")
		defer delete(payload.message)
		assert(
			packet.messageType == .ServerProtocolError && payload.message == refusals[index],
			fmt.tprintf("expected %q with a token, got %q", refusals[index], payload.message),
		)
		assert(routerPollDisconnect(&h).peerId == peerID, "expected the peer disconnected")
	}
	for hello, index in hellos {
		peerID := u32(index + 3)
		routerLimitsTestSendHandshake(&h, peerID, LIMITS_TEST_ADDRESS_A, hello)
		routerLimitsTestExpectAuthFailure(&h, peerID, common.HANDSHAKE_ADDRESS_RATE_MESSAGE)
	}
}

// #258: a burst or a refill of 0 turns the handshake limit off, and then no address is tracked.
@(test)
testHandshakeAddressLimitOff :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	peerID := u32(1)
	for off in ([][2]int{{0, 1}, {1, 0}, {0, 0}}) {
		h.pm.config.handshakeIPBurst = off[0]
		h.pm.config.handshakeIPPerMinute = off[1]
		for _ in 0 ..< 3 {
			routerLimitsTestExpectHandshake(&h, peerID, LIMITS_TEST_ADDRESS_A)
			peerID += 1
		}
	}
	assert(len(h.state.registrationAddresses) == 0, "expected no address tracked with no limit")
}

// #258: handshakes and sign-ups share an address's entry but not its tokens, and the entry is
// kept until every bucket is full again.
@(test)
testHandshakeAddressBucketSharesTheTable :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.handshakeIPBurst = 2
	h.pm.config.handshakeIPPerMinute = 60
	h.pm.config.registrationIPAttemptsBurst = 2
	h.pm.config.registrationIPAttemptsPerMinute = 1
	limits := registrationLimitsFromConfig(h.pm.config)
	address := registrationAddressFromIPv4(LIMITS_TEST_ADDRESS_A)
	routerLimitsTestConnect(&h, 1, LIMITS_TEST_ADDRESS_A)

	now := time.tick_now()
	for _ in 0 ..< 2 {
		assert(
			MainRouterState_handshakeAddressAdmits(&h.pm, &h.state, 1, now),
			"expected a handshake token",
		)
	}
	assert(
		!MainRouterState_handshakeAddressAdmits(&h.pm, &h.state, 1, now),
		"expected the handshake bucket empty",
	)
	assert(
		MainRouterState_registrationTakeAttempt(&h.state, limits, address, now),
		"expected the sign-up tokens left alone by handshakes",
	)
	assert(len(h.state.registrationAddresses) == 1, "expected one entry for the address")

	// After three seconds the handshakes are back and the sign-up attempt is not.
	later := time.tick_add(now, 3 * time.Second)
	MainRouterState_pruneRegistrationAddresses(&h.state, limits, later)
	entry, tracked := h.state.registrationAddresses[address]
	assert(
		tracked && entry.handshakeTokens == 2 && entry.attemptTokens < 2,
		fmt.tprintf("expected the entry kept for its sign-up attempt, got %v", entry),
	)
	MainRouterState_pruneRegistrationAddresses(
		&h.state,
		limits,
		time.tick_add(now, 61 * time.Second),
	)
	assert(len(h.state.registrationAddresses) == 0, "expected the idle address forgotten")

	// With only the handshake limit on, an address that used a token stays until it is back.
	h.pm.config.registrationIPAttemptsBurst = 0
	limits = registrationLimitsFromConfig(h.pm.config)
	assert(
		MainRouterState_handshakeAddressAdmits(&h.pm, &h.state, 1, now),
		"expected a new entry to start full",
	)
	MainRouterState_pruneRegistrationAddresses(&h.state, limits, now)
	assert(len(h.state.registrationAddresses) == 1, "expected the used address kept")
	MainRouterState_pruneRegistrationAddresses(&h.state, limits, later)
	assert(len(h.state.registrationAddresses) == 0, "expected the refilled address forgotten")
}
