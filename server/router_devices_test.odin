package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"

// Devices in the router (#86, protocol 50, router_devices.odin), with stubbed database results;
// the statements run in database_devices_test.odin. What needs DEVICE_LISTS_ENABLED does nothing in
// a normal build: check.sh runs these tests again in one with the gate open.

ROUTER_DEVICES_TEST_USER :: 61

// The device's end of a session.
@(private = "file")
RouterDevicesTestSession :: struct {
	peerID:    u32,
	transport: common.TransportState,
	query:     DatabaseQuery, // the identity statement, not answered yet
}

// Runs the handshake of one of the account's devices up to the identity statement.
@(private = "file")
routerDevicesTestBegin :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	account, device: DevicesTestKey,
	registering := false,
	renameAccount := false,
) -> RouterDevicesTestSession {
	accountPrivate, devicePrivate := account.private, device.private
	h.state.connectedPeers[peerID] = true
	MainRouterState_setPeerSession(&h.state, peerID, RouterPeerSession_init())
	signIn := routerTestSignIn(
		h,
		peerID,
		"dev-alice",
		registering,
		&accountPrivate,
		&devicePrivate,
		renameAccount,
	)
	return {peerID = peerID, transport = signIn.transport, query = routerPollDatabaseQuery(h)}
}

@(private = "file")
routerDevicesTestAnswer :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	result: common.DatabaseQueryResult,
) {
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
	IPC__database_query_request_deinit(query.request)
}

// The identity statement does not accept the device. lists (borrowed) are the account's newest.
@(private = "file")
routerDevicesTestRefuse :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	status: common.DatabaseDeviceStatus,
	lists: ..[]u8,
) {
	routerDevicesTestAnswer(
		h,
		query,
		common.DatabaseUserIdentityResult {
			device = {status = status, lists = common.deviceListsClone(lists)},
		},
	)
}

// Signs the device in as userID and drops what the router sends about it.
@(private = "file")
routerDevicesTestConnect :: proc(
	h: ^RouterTestHarness,
	clients: ^[dynamic]RouterVoiceTestClient,
	peerID: u32,
	userID: int,
	account, device: DevicesTestKey,
) {
	session := routerDevicesTestBegin(h, peerID, account, device)
	routerDevicesTestAnswer(
		h,
		session.query,
		common.DatabaseUserIdentityResult {
			userId = userID,
			nickname = fmt.aprintf("dev-%d", userID),
			device = {signIn = {number = 1}},
		},
	)
	append(
		clients,
		RouterVoiceTestClient {
			peerID = peerID,
			userID = userID,
			transport = session.transport,
			identityKey = device.private,
		},
	)
	packet := routerTestOpenInnerPacket(h, &clients[len(clients) - 1].transport)
	defer delete(packet.payload)
	assert(packet.messageType == .ServerAuthSuccess, "expected the device to sign in")
	routerPollSessionOpens(h)
	drain := routerVoiceTestDrain(h, clients[:])
	RouterVoiceTestDrain_deinit(&drain)
}

// Opens the next packet to the session, which has to be of this type.
@(private = "file")
routerDevicesTestExpect :: proc(
	h: ^RouterTestHarness,
	what: string,
	transport: ^common.TransportState,
	messageType: common.MessageType,
	$T: typeid,
) -> T {
	packet := routerTestOpenInnerPacket(h, transport)
	defer delete(packet.payload)
	assert(
		packet.messageType == messageType,
		fmt.tprintf("%s: expected a sealed %v, got %v", what, messageType, packet.messageType),
	)
	value: T
	assert(
		cbor.unmarshal(packet.payload, &value) == nil,
		fmt.tprintf("%s: expected its payload", what),
	)
	return value
}

// The last answer to a device that cannot sign in, and the disconnect.
@(private = "file")
routerDevicesTestExpectRefusal :: proc(
	h: ^RouterTestHarness,
	what: string,
	session: ^RouterDevicesTestSession,
	refusal: common.DeviceRefusal,
	lists: ..[]u8,
) {
	answer := routerDevicesTestExpect(
		h,
		what,
		&session.transport,
		.ServerDeviceRefused,
		common.ServerDeviceRefusedPayload,
	)
	defer common.ServerDeviceRefusedPayload_deinit(&answer)
	assert(
		answer.refusal == refusal && len(answer.lists) == len(lists),
		fmt.tprintf("%s: got %v with %d lists", what, answer.refusal, len(answer.lists)),
	)
	for list, index in lists {
		assert(string(answer.lists[index]) == string(list), fmt.tprintf("%s: other list", what))
	}
	assert(routerPollDisconnect(h).peerId == session.peerID, "expected the disconnect")
	routerTestExpectNoNetworkMessage(h, what)
	peer := h.state.peerSessions[session.peerID]
	assert(
		!peer.isAuthenticated && !peer.isBringingLists && peer.transport.phase == .Failed,
		fmt.tprintf("%s: expected the session to be over", what),
	)
}

// A protocol violation: a sealed error and the disconnect.
@(private = "file")
routerDevicesTestExpectViolation :: proc(
	h: ^RouterTestHarness,
	what: string,
	session: ^RouterDevicesTestSession,
	message := "",
) {
	answer := routerDevicesTestExpect(
		h,
		what,
		&session.transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	defer delete(answer.message)
	assert(
		len(message) == 0 || answer.message == message,
		fmt.tprintf("%s: got %q", what, answer.message),
	)
	assert(routerPollDisconnect(h).peerId == session.peerID, "expected the disconnect")
	routerTestExpectNoDatabaseQuery(h, what)
}

@(private = "file")
routerDevicesTestSendLists :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	transport: ^common.TransportState,
	lists: ..[]u8,
) {
	routerTestSendSealed(
		h,
		transport,
		peerID,
		.ClientStoreDeviceLists,
		common.ClientStoreDeviceListsPayload{lists = devicesTestLists(..lists)},
	)
}

// A bundle of the device with new keys, which names the lists.
@(private = "file")
routerDevicesTestSignBundle :: proc(
	h: ^RouterTestHarness,
	account, device: DevicesTestKey,
	createdAt: u64,
	lists: ..[]u8,
) -> common.UserKeyBundle {
	keyPair, keyOK := common.generateEncryptionKeyPair()
	assert(keyOK, "expected an encryption key pair")
	defer common.EncryptionKeyPair_wipe(&keyPair)
	seed, seedOK := common.generateKEMSeed()
	assert(seedOK, "expected an ML-KEM seed")
	bundle, err := common.signDeviceKeyBundleFromSeed(
		device.private,
		account.public,
		devicesTestNames(..lists),
		h.state.serverIdentityPublicKey,
		keyPair.publicKey,
		seed,
		createdAt,
	)
	assert(err == .None, fmt.tprintf("expected the bundle to be signed, got %v", err))
	return common.UserKeyBundle_fromDeviceKeyBundle(bundle, account.public, 999)
}

// Lets the session send another DEVICE_LIST_PACKETS_PER_MINUTE lists.
@(private = "file")
routerDevicesTestNewMinute :: proc(h: ^RouterTestHarness, peerID: u32) {
	session := &h.state.peerSessions[peerID]
	session.deviceListPackets = 0
}

// A normal build takes no second device and no list, whatever is signed.
@(test)
testDeviceGateIsClosed :: proc(t: ^testing.T) {
	if common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, phone := devicesTestKey(), devicesTestKey()
	accountPrivate, phonePrivate := alice.private, phone.private

	signIn := routerTestSignIn(
		&h,
		1,
		identityKey = &accountPrivate,
		deviceKey = &phonePrivate,
		expectRefused = true,
	)
	routerTestExpectNoDatabaseQuery(&h, "another device key in a normal build")
	session := RouterDevicesTestSession{peerID = 1, transport = signIn.transport}
	defer common.TransportState_deinit(&session.transport)
	routerDevicesTestExpectRefusal(&h, "another device key", &session, .NotSupported)

	clients := make([dynamic]RouterVoiceTestClient)
	defer delete(clients)
	defer routerVoiceTestDisconnectAll(clients[:])
	routerDevicesTestConnect(&h, &clients, 2, ROUTER_DEVICES_TEST_USER, alice, alice)
	created := DEVICES_TEST_CREATED
	routerDevicesTestSendLists(
		&h,
		2,
		&clients[0].transport,
		devicesTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0}),
	)
	routerTestExpectNoDatabaseQuery(&h, "a device list in a normal build")
	answer := routerDevicesTestExpect(
		&h,
		"a device list",
		&clients[0].transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	defer delete(answer.message)
	assert(
		answer.message == common.DEVICE_LISTS_NOT_SUPPORTED_MESSAGE,
		fmt.tprintf("expected the list to be refused, got %q", answer.message),
	)
}

// The claims reach the identity statement, and the device's numbers and names the client.
@(test)
testSignInNamesItsDevice :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice := devicesTestKey()

	for rename, index in ([?]bool{false, true}) {
		session := routerDevicesTestBegin(
			&h,
			u32(index + 1),
			alice,
			alice,
			registering = !rename,
			renameAccount = rename,
		)
		defer common.TransportState_deinit(&session.transport)
		request := session.query.request.(common.DatabaseUserIdentityRequest)
		assert(
			request.publicKey == alice.public &&
			request.deviceKey == alice.device &&
			request.renameAccount == rename &&
			request.registering == !rename &&
			len(request.deviceLists) == 0,
			fmt.tprintf("expected the claims in the statement, got %v", request),
		)
		names := make([dynamic]common.DeviceListName)
		append(&names, common.DeviceListName{0 = 7})
		routerDevicesTestAnswer(
			&h,
			session.query,
			common.DatabaseUserIdentityResult {
				userId = ROUTER_DEVICES_TEST_USER,
				nickname = fmt.aprintf("dev-alice"),
				device = {signIn = {number = 9, confirmed = 8, listNames = names}},
			},
		)
		success := routerDevicesTestExpect(
			&h,
			"the sign-in",
			&session.transport,
			.ServerAuthSuccess,
			common.ServerAuthSuccessPayload,
		)
		defer common.ServerAuthSuccessPayload_deinit(&success)
		assert(
			success.device.number == 9 &&
			success.device.confirmed == 8 &&
			len(success.device.listNames) == 1 &&
			success.device.listNames[0] == {0 = 7},
			fmt.tprintf("expected the device's numbers and names, got %v", success.device),
		)
		routerPollSessionOpens(&h)
	}
}

// ClientConfirmSignIn: the session's own device, any number in range, and no answer.
@(test)
testConfirmSignIn :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice := devicesTestKey()
	clients := make([dynamic]RouterVoiceTestClient)
	defer delete(clients)
	defer routerVoiceTestDisconnectAll(clients[:])
	routerDevicesTestConnect(&h, &clients, 1, ROUTER_DEVICES_TEST_USER, alice, alice)

	refused :: proc(
		h: ^RouterTestHarness,
		client: ^RouterVoiceTestClient,
		what: string,
		number: u64,
	) {
		routerTestSendSealed(
			h,
			&client.transport,
			1,
			.ClientConfirmSignIn,
			common.ClientConfirmSignInPayload{number = number},
		)
		routerTestExpectNoDatabaseQuery(h, what)
		answer := routerDevicesTestExpect(
			h,
			what,
			&client.transport,
			.ServerProtocolError,
			common.ProtocolErrorResponse,
		)
		defer delete(answer.message)
		assert(
			answer.message == common.SIGN_IN_NUMBER_INVALID_MESSAGE,
			fmt.tprintf("%s: got %q", what, answer.message),
		)
	}
	for number in ([?]u64{0, common.SIGN_IN_NUMBER_MAX + 1, max(u64)}) {
		refused(&h, &clients[0], "a number out of range", number)
	}
	for success in ([?]bool{true, false}) {
		routerTestSendSealed(
			&h,
			&clients[0].transport,
			1,
			.ClientConfirmSignIn,
			common.ClientConfirmSignInPayload{number = common.SIGN_IN_NUMBER_MAX},
		)
		query := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(query.request)
		request := query.request.(common.DatabaseDevicesRequest)
		assert(
			request.action == .ConfirmSignIn &&
			request.requesterUserId == ROUTER_DEVICES_TEST_USER &&
			request.deviceKey == alice.device &&
			request.number == common.SIGN_IN_NUMBER_MAX,
			fmt.tprintf("expected the session's device and number, got %v", request),
		)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse {
				success = success,
				result = common.DatabaseDevicesResult{action = .ConfirmSignIn},
			},
		)
		routerTestExpectNoNetworkMessage(&h, "a confirmation, stored or not")
		// A sign-in has one number, so a second confirmation is not worth a statement.
		refused(&h, &clients[0], "a second confirmation", 1)
		session := &h.state.peerSessions[1]
		session.signInConfirmed = false
	}
	// Not even when the database service goes before it answers.
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientConfirmSignIn,
		common.ClientConfirmSignInPayload{number = 1},
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "database restarting")
	routerTestExpectNoNetworkMessage(&h, "a confirmation without a database")
}

// A device that the server does not know may bring the lists, three times, and only that.
@(test)
testSignInBringsDeviceLists :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, bob, phone := devicesTestKey(), devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	own := common.DeviceEntry{alice.device, created, 0}
	list := devicesTestList(alice, created, own, {phone.device, created, 0})
	short := devicesTestList(alice, created, own)

	begin :: proc(
		h: ^RouterTestHarness,
		peerID: u32,
		account, device: DevicesTestKey,
	) -> RouterDevicesTestSession {
		session := routerDevicesTestBegin(h, peerID, account, device)
		routerDevicesTestRefuse(h, session.query, .NotListed)
		_ = routerDevicesTestExpect(
			h,
			"an unknown device",
			&session.transport,
			.ServerDeviceListRequired,
			common.ServerDeviceListRequiredPayload,
		)
		peer := h.state.peerSessions[peerID]
		assert(peer.isBringingLists && !peer.isAuthenticated, "expected the session to wait")
		return session
	}

	// Two packets of lists, all of which reach the statement, and the second is enough.
	first := begin(&h, 1, alice, phone)
	defer common.TransportState_deinit(&first.transport)
	routerTestSendSealed(&h, &first.transport, 1, .Ping, common.ClientListRoomsPayload{})
	routerTestExpectNoNetworkMessage(&h, "a Ping")
	routerDevicesTestSendLists(&h, 1, &first.transport, short)
	query := routerPollDatabaseQuery(&h)
	request := query.request.(common.DatabaseUserIdentityRequest)
	assert(
		request.publicKey == alice.public &&
		request.deviceKey == phone.device &&
		len(request.deviceLists) == 1 &&
		string(request.deviceLists[0]) == string(short),
		"expected the statement again with the list",
	)
	routerDevicesTestRefuse(&h, query, .NotListed)
	_ = routerDevicesTestExpect(
		&h,
		"lists that are not enough",
		&first.transport,
		.ServerDeviceListRequired,
		common.ServerDeviceListRequiredPayload,
	)
	routerDevicesTestSendLists(&h, 1, &first.transport, list)
	query = routerPollDatabaseQuery(&h)
	request = query.request.(common.DatabaseUserIdentityRequest)
	assert(len(request.deviceLists) == 2, "expected both packets' lists")
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseUserIdentityResult {
			userId = ROUTER_DEVICES_TEST_USER,
			nickname = fmt.aprintf("dev-alice"),
		},
	)
	success := routerDevicesTestExpect(
		&h,
		"enough lists",
		&first.transport,
		.ServerAuthSuccess,
		common.ServerAuthSuccessPayload,
	)
	common.ServerAuthSuccessPayload_deinit(&success)
	routerPollSessionOpens(&h)
	peer := h.state.peerSessions[1]
	assert(
		peer.isAuthenticated && !peer.isBringingLists && len(peer.deviceLists) == 0,
		"expected the device signed in and the lists gone",
	)

	// The third packet is the last.
	second := begin(&h, 2, bob, phone)
	defer common.TransportState_deinit(&second.transport)
	bobs := devicesTestList(bob, created, {bob.device, created, 0})
	for packet in 1 ..= common.DEVICE_LIST_SIGN_IN_PACKETS_MAX {
		routerDevicesTestSendLists(&h, 2, &second.transport, bobs, bobs, bobs, bobs)
		routerDevicesTestRefuse(&h, routerPollDatabaseQuery(&h), .NotListed)
		if packet < common.DEVICE_LIST_SIGN_IN_PACKETS_MAX {
			_ = routerDevicesTestExpect(
				&h,
				"another try",
				&second.transport,
				.ServerDeviceListRequired,
				common.ServerDeviceListRequiredPayload,
			)
		}
	}
	routerDevicesTestExpectRefusal(&h, "the last try", &second, .NotListed)

	// Whatever is not a packet of this account's lists ends the session.
	Send :: proc(h: ^RouterTestHarness, session: ^RouterDevicesTestSession, list, bobs: []u8)
	violations := [?]struct {
		what: string,
		send: Send,
	} {
		{
			"no list",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				routerDevicesTestSendLists(h, s.peerID, &s.transport)
			},
		},
		{
			"five lists",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				routerDevicesTestSendLists(h, s.peerID, &s.transport, list, list, list, list, list)
			},
		},
		{
			"another account's list",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				routerDevicesTestSendLists(h, s.peerID, &s.transport, bobs)
			},
		},
		{
			"a forged list",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				list[len(list) - 1] ~= 1
				routerDevicesTestSendLists(h, s.peerID, &s.transport, list)
				list[len(list) - 1] ~= 1
			},
		},
		{
			"a bundle",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				routerTestSendSealed(
					h,
					&s.transport,
					s.peerID,
					.ClientStoreDeviceLists,
					common.ClientStoreDeviceListsPayload {
						lists = devicesTestLists(list),
						hasBundle = true,
					},
				)
			},
		},
		{
			"another packet",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				routerTestSendSealed(
					h,
					&s.transport,
					s.peerID,
					.ClientListRooms,
					common.ClientListRoomsPayload{},
				)
			},
		},
		{
			"a readable packet",
			proc(h: ^RouterTestHarness, s: ^RouterDevicesTestSession, list, bobs: []u8) {
				data, ok := common.buildPacketBytes(
					.ClientStoreDeviceLists,
					common.ClientStoreDeviceListsPayload{lists = devicesTestLists(list)},
				)
				assert(ok, "expected the packet to encode")
				defer delete(data)
				MainRouterState_handleNetworkDataReceived(
					&h.pm,
					&h.state,
					NetworkDataReceived{peerId = s.peerID, channel = .Chat, data = data},
				)
			},
		},
	}
	for violation, index in violations {
		session := begin(&h, u32(10 + index), alice, phone)
		defer common.TransportState_deinit(&session.transport)
		violation.send(&h, &session, list, bobs)
		routerDevicesTestExpectViolation(&h, violation.what, &session)
	}
	// Two packets without waiting for the answer to the first.
	hasty := begin(&h, 30, alice, phone)
	defer common.TransportState_deinit(&hasty.transport)
	routerDevicesTestSendLists(&h, 30, &hasty.transport, short)
	pending := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(pending.request)
	routerDevicesTestSendLists(&h, 30, &hasty.transport, list)
	routerDevicesTestExpectViolation(&h, "a second packet at once", &hasty)
	assert(MainRouterState_registeringSessionCount(&h.state) == 0, "expected nobody to wait")
}

// The packets of a session that brings lists may be larger than a handshake's, up to four of the
// largest lists, and no other session's before it has signed in.
@(test)
testDeviceListPacketSizes :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, phone := devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	entries := make([]common.DeviceEntry, common.DEVICES_EVER_MAX, context.temp_allocator)
	entries[0] = {alice.device, created, 0}
	for index in 1 ..< len(entries) {
		entries[index] = {devicesTestKey().device, created, created}
	}
	largest := devicesTestList(alice, created, ..entries)

	session := routerDevicesTestBegin(&h, 1, alice, phone)
	defer common.TransportState_deinit(&session.transport)
	routerDevicesTestRefuse(&h, session.query, .NotListed)
	_ = routerDevicesTestExpect(
		&h,
		"an unknown device",
		&session.transport,
		.ServerDeviceListRequired,
		common.ServerDeviceListRequiredPayload,
	)
	routerDevicesTestSendLists(&h, 1, &session.transport, largest, largest, largest, largest)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	assert(
		len(query.request.(common.DatabaseUserIdentityRequest).deviceLists) == 4,
		"expected the four largest lists to arrive",
	)
	oversized := make([]u8, common.DEVICE_LIST_SIGN_IN_PACKET_MAX_BYTES + 1)
	defer delete(oversized)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = 1, channel = .Chat, data = oversized},
	)
	TOO_LARGE :: "Handshake packet too large"
	routerDevicesTestExpectViolation(&h, "a larger packet", &session, TOO_LARGE)

	// While the identity statement runs for the first time, the handshake's limit is in force.
	waiting := routerDevicesTestBegin(&h, 2, alice, phone)
	defer common.TransportState_deinit(&waiting.transport)
	defer IPC__database_query_request_deinit(waiting.query.request)
	routerDevicesTestSendLists(&h, 2, &waiting.transport, largest, largest, largest, largest)
	routerDevicesTestExpectViolation(&h, "lists that nobody asked for", &waiting, TOO_LARGE)
}

// Sessions that bring lists count like registering ones, and have a minute.
@(test)
testBringingDeviceListsIsLimited :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.registrationIPSessions = 1
	alice, phone := devicesTestKey(), devicesTestKey()

	first := routerDevicesTestBegin(&h, 1, alice, phone)
	defer common.TransportState_deinit(&first.transport)
	routerDevicesTestRefuse(&h, first.query, .NotListed)
	_ = routerDevicesTestExpect(
		&h,
		"the first session",
		&first.transport,
		.ServerDeviceListRequired,
		common.ServerDeviceListRequiredPayload,
	)
	assert(MainRouterState_registeringSessionCount(&h.state) == 1, "expected it to count")
	second := routerDevicesTestBegin(&h, 2, alice, phone)
	defer common.TransportState_deinit(&second.transport)
	routerDevicesTestRefuse(&h, second.query, .NotListed)
	failure := routerDevicesTestExpect(
		&h,
		"a second session of the same address",
		&second.transport,
		.ServerAuthFailure,
		common.ServerAuthFailurePayload,
	)
	delete(failure.message)
	assert(routerPollDisconnect(&h).peerId == 2, "expected the second session disconnected")

	since := h.state.peerSessions[1].bringingListsSince
	limit := common.DEVICE_LIST_SIGN_IN_SECONDS * time.Second
	MainRouterState_expireBringingLists(&h.pm, &h.state, time.tick_add(since, limit - 1))
	routerTestExpectNoNetworkMessage(&h, "a session that still has time")
	MainRouterState_expireBringingLists(&h.pm, &h.state, time.tick_add(since, limit))
	routerDevicesTestExpectRefusal(&h, "a session without time", &first, .NotListed)
	MainRouterState_expireBringingLists(&h.pm, &h.state, time.tick_add(since, 2 * limit))
	routerTestExpectNoNetworkMessage(&h, "a session that is over")
}

// A removed or a sixth device hears so, with the lists that say it.
@(test)
testSignInRefusesDevicesThatDoNotCount :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, phone := devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	list := devicesTestList(alice, created, {alice.device, created, 0})
	statuses := [?]struct {
		status:  common.DatabaseDeviceStatus,
		refusal: common.DeviceRefusal,
	}{{.Removed, .Removed}, {.TooMany, .TooManyDevices}}
	for expected, index in statuses {
		session := routerDevicesTestBegin(&h, u32(index + 1), alice, phone)
		defer common.TransportState_deinit(&session.transport)
		routerDevicesTestRefuse(&h, session.query, expected.status, list, list)
		routerDevicesTestExpectRefusal(
			&h,
			fmt.tprint(expected.status),
			&session,
			expected.refusal,
			list,
			list,
		)
	}
}

// The lists that a session brought go into the account that it registers.
@(test)
testRegistrationKeepsTheDeviceLists :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, phone := devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	list := devicesTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0})

	session := routerDevicesTestBegin(&h, 1, alice, phone, registering = true)
	defer common.TransportState_deinit(&session.transport)
	routerDevicesTestRefuse(&h, session.query, .NotListed)
	_ = routerDevicesTestExpect(
		&h,
		"an unknown device",
		&session.transport,
		.ServerDeviceListRequired,
		common.ServerDeviceListRequiredPayload,
	)
	routerDevicesTestSendLists(&h, 1, &session.transport, list)
	query := routerPollDatabaseQuery(&h)
	assert(
		query.request.(common.DatabaseUserIdentityRequest).registering,
		"expected the statement to know that the client asked to register",
	)
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseUserIdentityResult{needsRegistration = true, registrationMode = .InviteOnly},
	)
	required := routerDevicesTestExpect(
		&h,
		"a new account",
		&session.transport,
		.ServerRegistrationRequired,
		common.ServerRegistrationRequiredPayload,
	)
	common.ServerRegistrationRequiredPayload_deinit(&required)
	peer := h.state.peerSessions[1]
	assert(
		peer.isRegistering && !peer.isBringingLists && len(peer.deviceLists) == 1,
		"expected the session to register and to keep its lists",
	)
	// Another session whose device was fine without an account, and is not once there is one, made
	// by another device while this one waited for an approval. It is not asked for lists again.
	late := routerDevicesTestBegin(&h, 2, alice, phone, registering = true)
	defer common.TransportState_deinit(&late.transport)
	routerDevicesTestAnswer(
		&h,
		late.query,
		common.DatabaseUserIdentityResult{needsRegistration = true, registrationMode = .InviteOnly},
	)
	required = routerDevicesTestExpect(
		&h,
		"another new account",
		&late.transport,
		.ServerRegistrationRequired,
		common.ServerRegistrationRequiredPayload,
	)
	common.ServerRegistrationRequiredPayload_deinit(&required)
	assert(h.state.peerSessions[2].isRegistering, "expected the second session to register")
	MainRouterState_askForAccount(&h.pm, &h.state, 2, true)
	routerDevicesTestRefuse(&h, routerPollDatabaseQuery(&h), .NotListed)
	routerDevicesTestExpectRefusal(&h, "a registering session", &late, .NotListed)

	_, code := routerRegistrationTestCode()
	defer delete(code)
	// The stored lists do not have the device, so there is no account (databaseCompleteSignIn).
	third := routerDevicesTestBegin(&h, 3, alice, phone, registering = true)
	defer common.TransportState_deinit(&third.transport)
	routerDevicesTestAnswer(
		&h,
		third.query,
		common.DatabaseUserIdentityResult{needsRegistration = true, registrationMode = .InviteOnly},
	)
	required = routerDevicesTestExpect(
		&h,
		"a third new account",
		&third.transport,
		.ServerRegistrationRequired,
		common.ServerRegistrationRequiredPayload,
	)
	common.ServerRegistrationRequiredPayload_deinit(&required)
	client := RouterRegistrationTestClient{peerID = 3, transport = third.transport}
	routerRegistrationTestRegister(&h, &client, code)
	routerDevicesTestAnswer(
		&h,
		routerPollDatabaseQuery(&h),
		common.DatabaseRegisterResult{outcome = .DeviceNotListed},
	)
	third.transport = client.transport
	routerDevicesTestExpectRefusal(&h, "a sign-up without the device", &third, .NotListed)

	client = {peerID = 1, transport = session.transport}
	routerRegistrationTestRegister(&h, &client, code)
	query = routerPollDatabaseQuery(&h)
	request := query.request.(common.DatabaseRegisterRequest)
	assert(
		request.deviceKey == phone.device &&
		len(request.deviceLists) == 1 &&
		string(request.deviceLists[0]) == string(list),
		"expected the device and its list with the sign-up",
	)
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseRegisterResult {
			outcome = .Created,
			userId = ROUTER_DEVICES_TEST_USER,
			nickname = fmt.aprintf("dev-alice"),
			device = {signIn = {number = 1}},
		},
	)
	response := routerRegistrationTestResponse(&h, &client)
	defer common.ServerRegisterResponsePayload_deinit(&response)
	assert(
		response.status == .Created && response.auth.device.number == 1,
		fmt.tprintf("expected the account and the device's number, got %v", response.auth.device),
	)
	session.transport = client.transport
}

// ClientStoreDeviceLists and ClientFetchDeviceLists of a signed-in session.
@(test)
testStoreAndFetchDeviceLists :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, bob, phone := devicesTestKey(), devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	clients := make([dynamic]RouterVoiceTestClient)
	defer delete(clients)
	defer routerVoiceTestDisconnectAll(clients[:])
	routerDevicesTestConnect(&h, &clients, 1, ROUTER_DEVICES_TEST_USER, alice, alice)
	transport := &clients[0].transport
	list := devicesTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0})
	bobs := devicesTestList(bob, created, {bob.device, created, 0})

	expectError :: proc(
		h: ^RouterTestHarness,
		what: string,
		transport: ^common.TransportState,
		message: string,
	) {
		answer := routerDevicesTestExpect(
			h,
			what,
			transport,
			.ServerProtocolError,
			common.ProtocolErrorResponse,
		)
		defer delete(answer.message)
		assert(answer.message == message, fmt.tprintf("%s: got %q", what, answer.message))
		routerTestExpectNoDatabaseQuery(h, what)
	}

	// Anybody's lists, and the answer.
	routerDevicesTestSendLists(&h, 1, transport, bobs)
	query := routerPollDatabaseQuery(&h)
	request := query.request.(common.DatabaseDevicesRequest)
	assert(
		request.action == .Store &&
		request.requesterUserId == ROUTER_DEVICES_TEST_USER &&
		request.accountKey == bob.public &&
		len(request.lists) == 1 &&
		!request.hasBundle,
		"expected bob's list under bob's key",
	)
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseDevicesResult {
			action = .Store,
			userId = 7,
			result = .NothingNew,
			lists = common.deviceListsClone({list}),
		},
	)
	answer := routerDevicesTestExpect(
		&h,
		"a stored list",
		transport,
		.ServerDeviceLists,
		common.ServerDeviceListsPayload,
	)
	assert(
		answer.userId == 7 && answer.result == .NothingNew && len(answer.lists) == 1,
		"expected the result and the lists that the client lacks",
	)
	common.ServerDeviceListsPayload_deinit(&answer)
	routerDevicesTestSendLists(&h, 1, transport, list, bobs)
	expectError(&h, "two accounts' lists", transport, common.DEVICE_LISTS_INVALID_MESSAGE)
	routerDevicesTestSendLists(&h, 1, transport)
	expectError(&h, "no list", transport, common.DEVICE_LISTS_INVALID_MESSAGE)

	// Ten packets a minute, the refused ones too.
	for _ in 3 ..< common.DEVICE_LIST_PACKETS_PER_MINUTE {
		routerDevicesTestSendLists(&h, 1, transport)
		expectError(&h, "no list", transport, common.DEVICE_LISTS_INVALID_MESSAGE)
	}
	routerDevicesTestSendLists(&h, 1, transport, list)
	expectError(&h, "an eleventh packet", transport, common.DEVICE_LISTS_RATE_MESSAGE)
	session := &h.state.peerSessions[1]
	session.deviceListWindow = time.tick_add(session.deviceListWindow, -time.Minute)
	routerDevicesTestSendLists(&h, 1, transport, list)
	query = routerPollDatabaseQuery(&h)
	assert(
		query.request.(common.DatabaseDevicesRequest).accountKey == alice.public,
		"expected the next minute's packet",
	)
	// The database failed: the client hears that, and nobody else anything.
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = false},
	)
	IPC__database_query_request_deinit(query.request)
	failure := routerDevicesTestExpect(
		&h,
		"a failed database",
		transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	delete(failure.message)
	routerTestExpectNoNetworkMessage(&h, "a failed database")

	fetch :: proc(
		h: ^RouterTestHarness,
		transport: ^common.TransportState,
		userID: int,
		count: int,
	) {
		names := make([dynamic]common.DeviceListName, count, context.temp_allocator)
		routerTestSendSealed(
			h,
			transport,
			1,
			.ClientFetchDeviceLists,
			common.ClientFetchDeviceListsPayload{userId = userID, names = names},
		)
	}
	for bad in ([?][2]int{{0, 1}, {-1, 1}, {7, 0}, {7, common.DEVICE_LISTS_SERVED_MAX + 1}}) {
		fetch(&h, transport, bad[0], bad[1])
		expectError(&h, "a bad fetch", transport, common.DEVICE_LISTS_INVALID_MESSAGE)
	}
	fetch(&h, transport, 7, common.DEVICE_LISTS_SERVED_MAX)
	query = routerPollDatabaseQuery(&h)
	request = query.request.(common.DatabaseDevicesRequest)
	assert(
		request.action == .Fetch &&
		request.requesterUserId == ROUTER_DEVICES_TEST_USER &&
		request.userId == 7 &&
		len(request.names) == common.DEVICE_LISTS_SERVED_MAX,
		"expected the fetch",
	)
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseDevicesResult{action = .Fetch, result = .Unknown},
	)
	answer = routerDevicesTestExpect(
		&h,
		"a fetch",
		transport,
		.ServerDeviceLists,
		common.ServerDeviceListsPayload,
	)
	assert(answer.result == .Unknown && answer.userId == 0, "expected no such account")

	// So many fetches at once, the refused ones too, and then one a second.
	session = &h.state.peerSessions[1]
	assert(session.deviceListFetches.spent >= 4, "expected every fetch to count")
	session.deviceListFetches = {spent = common.DEVICE_LIST_FETCHES_BURST, at = time.tick_now()}
	session.deviceListFetches.at = time.tick_add(session.deviceListFetches.at, time.Hour)
	fetch(&h, transport, 7, 1)
	expectError(&h, "a fetch too many", transport, common.DEVICE_LISTS_RATE_MESSAGE)
	session.deviceListFetches.at = time.tick_add(time.tick_now(), -time.Second)
	fetch(&h, transport, 7, 1)
	query = routerPollDatabaseQuery(&h)
	assert(
		query.request.(common.DatabaseDevicesRequest).action == .Fetch,
		"expected a fetch after a second",
	)
	IPC__database_query_request_deinit(query.request)
}

// The bundle that comes with the lists: only the session's own account's, of a device that is
// active in those lists, which have to have the ones it names. Whether it names enough of them is
// the database's to say (databasePublishBundle).
@(test)
testStoreDeviceListsWithABundle :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, bob, fresh := devicesTestKey(), devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	clients := make([dynamic]RouterVoiceTestClient)
	defer delete(clients)
	defer routerVoiceTestDisconnectAll(clients[:])
	routerDevicesTestConnect(&h, &clients, 1, ROUTER_DEVICES_TEST_USER, alice, alice)
	routerDevicesTestConnect(&h, &clients, 2, 7, bob, bob)
	transport := &clients[0].transport
	before := devicesTestList(alice, created, {alice.device, created, 0})
	locked := devicesTestList(
		alice,
		created + 1,
		{alice.device, created, created + 1},
		{fresh.device, created + 1, 0},
	)

	sign :: proc(
		h: ^RouterTestHarness,
		account, device: DevicesTestKey,
		lists: ..[]u8,
	) -> common.UserKeyBundle {
		return routerDevicesTestSignBundle(h, account, device, DEVICES_TEST_CREATED, ..lists)
	}
	send :: proc(
		h: ^RouterTestHarness,
		client: ^RouterVoiceTestClient,
		bundle: common.UserKeyBundle,
		lists: ..[]u8,
	) {
		routerDevicesTestNewMinute(h, client.peerID)
		routerTestSendSealed(
			h,
			&client.transport,
			client.peerID,
			.ClientStoreDeviceLists,
			common.ClientStoreDeviceListsPayload {
				lists = devicesTestLists(..lists),
				bundle = bundle,
				hasBundle = true,
			},
		)
	}
	good := sign(&h, alice, fresh, locked)
	refused :: proc(h: ^RouterTestHarness, what: string, client: ^RouterVoiceTestClient) {
		answer := routerDevicesTestExpect(
			h,
			what,
			&client.transport,
			.ServerProtocolError,
			common.ProtocolErrorResponse,
		)
		defer delete(answer.message)
		assert(
			answer.message == common.DEVICE_LISTS_INVALID_MESSAGE,
			fmt.tprintf("%s: got %q", what, answer.message),
		)
		routerTestExpectNoDatabaseQuery(h, what)
	}
	send(&h, &clients[1], good, locked)
	refused(&h, "another account's bundle", &clients[1])
	send(&h, &clients[0], good, before)
	refused(&h, "a bundle that names a list which is not there", &clients[0])
	send(&h, &clients[0], sign(&h, alice, alice, locked), locked)
	refused(&h, "a removed device's bundle", &clients[0])
	changed := good
	changed.createdAt += 1
	send(&h, &clients[0], changed, locked)
	refused(&h, "a changed bundle", &clients[0])
	changed = good
	changed.createdAt = max(u64)
	send(&h, &clients[0], changed, locked)
	refused(&h, "a bundle from the end of time", &clients[0])
	// Before protocol 50 the account key signed it for every server. This one is right for that
	// version, so only the version is wrong.
	accountBundle, accountErr := common.signEncryptionKeyBundle(
		alice.private,
		good.encryptionPublicKey,
		good.kemPublicKey,
		good.createdAt,
	)
	assert(accountErr == .None, "expected a bundle of version 2")
	changed = good
	changed.bundleVersion = common.KEY_BUNDLE_VERSION_ACCOUNT
	changed.signature = accountBundle.signature
	changed.deviceTag, changed.deviceLists = {}, {}
	{
		known := common.KnownDeviceLists_init(alice.public)
		defer common.KnownDeviceLists_deinit(&known)
		result, _, err := common.checkUserKeyBundle(
			&changed,
			h.state.serverIdentityPublicKey,
			&known,
		)
		assert(result == .Valid && err == .None, "expected only the version to be wrong")
	}
	send(&h, &clients[0], changed, before)
	refused(&h, "a bundle of version 2", &clients[0])
	for count in ([?]int{-1, common.DEVICE_LISTS_NAMED_MAX + 1, max(int)}) {
		changed = good
		changed.deviceLists.count = count
		send(&h, &clients[0], changed, locked)
		refused(&h, fmt.tprintf("a bundle with %d names", count), &clients[0])
	}

	// A list that a later one in the packet replaces is still one that the bundle may name.
	both := sign(&h, alice, fresh, before, locked)
	send(&h, &clients[0], both, before, locked)
	query := routerPollDatabaseQuery(&h)
	request := query.request.(common.DatabaseDevicesRequest)
	both.userId = ROUTER_DEVICES_TEST_USER
	assert(
		request.hasBundle && request.deviceKey == fresh.device && request.bundle == both,
		"expected the bundle as the session's own account's",
	)
	// The lists were stored and the bundle was not: the client hears both.
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseDevicesResult {
			action = .Store,
			userId = ROUTER_DEVICES_TEST_USER,
			result = .Stored,
			published = {refusal = .OtherDevice},
		},
	)
	answer := routerDevicesTestExpect(
		&h,
		"the lists",
		transport,
		.ServerDeviceLists,
		common.ServerDeviceListsPayload,
	)
	assert(answer.result == .Stored, "expected the lists stored")
	refusal := routerDevicesTestExpect(
		&h,
		"the bundle",
		transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	defer delete(refusal.message)
	assert(
		refusal.message == common.ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE,
		fmt.tprintf("expected the reason, got %q", refusal.message),
	)
}

// Both ways to publish a bundle count for its device's one allowance, whoever sends it, and what
// the server asked for or did not store costs nothing.
@(test)
testKeyChangesAreCountedPerDevice :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, phone := devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	clients := make([dynamic]RouterVoiceTestClient)
	defer delete(clients)
	defer routerVoiceTestDisconnectAll(clients[:])
	routerDevicesTestConnect(&h, &clients, 1, ROUTER_DEVICES_TEST_USER, alice, alice)
	routerDevicesTestConnect(&h, &clients, 2, ROUTER_DEVICES_TEST_USER, alice, phone)
	list := devicesTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0})
	alices := EncryptionKeyDevice{ROUTER_DEVICES_TEST_USER, alice.device}
	phones := EncryptionKeyDevice{ROUTER_DEVICES_TEST_USER, phone.device}

	left :: proc(h: ^RouterTestHarness, device: EncryptionKeyDevice) -> int {
		return h.state.encryptionKeyChanges[device].left
	}
	// client sends the bundle, alone or with the list, and the database stores it or not.
	publish :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		client: int,
		bundle: common.UserKeyBundle,
		list: []u8,
		stored := true,
	) {
		if list != nil {
			routerDevicesTestNewMinute(h, clients[client].peerID)
			routerTestSendSealed(
				h,
				&clients[client].transport,
				clients[client].peerID,
				.ClientStoreDeviceLists,
				common.ClientStoreDeviceListsPayload {
					lists = devicesTestLists(list),
					bundle = bundle,
					hasBundle = true,
				},
			)
		} else {
			routerTestSendSealed(
				h,
				&clients[client].transport,
				clients[client].peerID,
				.ClientPublishEncryptionKey,
				common.ClientPublishEncryptionKeyPayload {
					encryptionPublicKey = bundle.encryptionPublicKey,
					createdAt = bundle.createdAt,
					signature = bundle.signature,
					kemAlgorithm = bundle.kemAlgorithm,
					kemPublicKey = bundle.kemPublicKey,
					deviceLists = bundle.deviceLists,
				},
			)
		}
		query := routerPollDatabaseQuery(h)
		published := common.DatabasePublishEncryptionKeyResult {
			refusal = stored ? .None : .Older,
			stored  = stored,
			bundle  = bundle,
		}
		if list != nil {
			assert(
				query.request.(common.DatabaseDevicesRequest).hasBundle,
				"expected the bundle with the list",
			)
			routerDevicesTestAnswer(
				h,
				query,
				common.DatabaseDevicesResult {
					action = .Store,
					userId = ROUTER_DEVICES_TEST_USER,
					result = .NothingNew,
					published = published,
				},
			)
		} else {
			routerDevicesTestAnswer(h, query, published)
		}
		drain := routerVoiceTestDrain(h, clients)
		RouterVoiceTestDrain_deinit(&drain)
	}
	bundles: [4]common.UserKeyBundle
	for &bundle, index in bundles {
		bundle = routerDevicesTestSignBundle(&h, alice, phone, created + u64(index), list)
	}

	MAX :: common.ENCRYPTION_KEY_CHANGES_MAX
	publish(&h, clients[:], 1, bundles[0], nil)
	assert(left(&h, phones) == MAX - 1, "expected the phone's own publish to count")
	publish(&h, clients[:], 0, bundles[1], list)
	assert(
		left(&h, phones) == MAX - 2 && alices not_in h.state.encryptionKeyChanges,
		"expected the same allowance for a bundle that alice's first device sends",
	)
	publish(&h, clients[:], 0, bundles[1], list)
	assert(left(&h, phones) == MAX - 2, "expected the same bundle again to cost nothing")
	// Nor do the phone's old bundles, which the database refuses, whoever sends them how often.
	for _ in 0 ..< MAX {
		publish(&h, clients[:], 0, bundles[0], list, stored = false)
		publish(&h, clients[:], 1, bundles[2], nil, stored = false)
	}
	assert(left(&h, phones) == MAX - 2, "expected what is not stored to cost nothing")
	publish(&h, clients[:], 1, bundles[2], nil)
	assert(left(&h, phones) == MAX - 3, "expected a refused bundle to count once it is stored")

	// Without a change left the bundle waits, and the list does not.
	changes := &h.state.encryptionKeyChanges[phones]
	changes.left = 0
	routerDevicesTestNewMinute(&h, 1)
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientStoreDeviceLists,
		common.ClientStoreDeviceListsPayload {
			lists = devicesTestLists(list),
			bundle = bundles[3],
			hasBundle = true,
		},
	)
	refusal := routerDevicesTestExpect(
		&h,
		"a change too many",
		&clients[0].transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	assert(
		refusal.message == common.ENCRYPTION_KEY_RATE_MESSAGE,
		fmt.tprintf("expected the limit, got %q", refusal.message),
	)
	delete(refusal.message)
	query := routerPollDatabaseQuery(&h)
	request := query.request.(common.DatabaseDevicesRequest)
	assert(
		request.action == .Store && len(request.lists) == 1 && !request.hasBundle,
		"expected the list without the bundle",
	)
	// The list removes a device, and the bundles of the others went: each has to publish again,
	// and may.
	change := common.DatabaseDevicesChange {
		stored         = true,
		userId         = ROUTER_DEVICES_TEST_USER,
		accountKey     = alice.public,
		droppedBundles = true,
	}
	append(
		&change.devices,
		common.DeviceEntry{alice.device, created, 0},
		common.DeviceEntry{phone.device, created, 0},
	)
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseDevicesResult {
			action = .Store,
			userId = ROUTER_DEVICES_TEST_USER,
			result = .Stored,
			changed = change,
		},
	)
	drain := routerVoiceTestDrain(&h, clients[:])
	RouterVoiceTestDrain_deinit(&drain)
	assert(left(&h, phones) == 1, "expected a change for the publish that a removal forces")
	publish(&h, clients[:], 1, bundles[3], nil)
	assert(left(&h, phones) == 0, "expected that publish")

	// A database that does not answer stores nothing either.
	changes = &h.state.encryptionKeyChanges[phones]
	changes.left = 1
	routerTestSendSealed(
		&h,
		&clients[1].transport,
		2,
		.ClientPublishEncryptionKey,
		common.ClientPublishEncryptionKeyPayload {
			encryptionPublicKey = bundles[2].encryptionPublicKey,
			createdAt = bundles[2].createdAt,
			signature = bundles[2].signature,
			kemAlgorithm = bundles[2].kemAlgorithm,
			kemPublicKey = bundles[2].kemPublicKey,
			deviceLists = bundles[2].deviceLists,
		},
	)
	query = routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	assert(left(&h, phones) == 0, "expected the change to be taken while the database works")
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "database restarting")
	assert(left(&h, phones) == 1, "expected the change back")
	drain = routerVoiceTestDrain(&h, clients[:])
	RouterVoiceTestDrain_deinit(&drain)
}

// Protocol 57: the devices of an account hear which of them are online and when each was here last,
// whenever one comes or goes. Nobody else does, and an account with one device costs nothing.
@(test)
testAccountDevicesHearOfEachOther :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient {
		{peerID = 1, userID = 42},
		{peerID = 2, userID = 42},
		{peerID = 3, userID = 7},
	}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	laptop := h.state.peerSessions[1].clientDeviceKey
	desk := h.state.peerSessions[2].clientDeviceKey
	phone := devicesTestKey().device
	assert(laptop != desk, "expected two devices")

	alone := make([dynamic]common.AccountDevice, context.temp_allocator)
	append(&alone, common.AccountDevice{deviceKey = laptop, lastSeenDay = 20_000})
	MainRouterState_tellAccountDevices(&h.pm, &h.state, 42, alone)
	quiet := routerVoiceTestDrain(&h, clients[:])
	assert(len(quiet.packets) == 0, "expected nothing for an account with one device")
	RouterVoiceTestDrain_deinit(&quiet)
	MainRouterState_noteDeviceLeft(&h.pm, &h.state, h.state.peerSessions[1])
	routerTestExpectNoDatabaseQuery(&h, "expected no write for an account with one device")

	seen := make([dynamic]common.AccountDevice, context.temp_allocator)
	append(&seen, common.AccountDevice{deviceKey = laptop, lastSeenDay = 20_000})
	append(&seen, common.AccountDevice{deviceKey = desk, lastSeenDay = 20_001})
	append(&seen, common.AccountDevice{deviceKey = phone, lastSeenDay = 19_000})
	MainRouterState_tellAccountDevices(&h.pm, &h.state, 42, seen)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(len(drain.packets) == 2, "expected both devices of the account told, and nobody else")
	for peerID in ([]u32{1, 2}) {
		told := routerAdminTestDecode(
			&drain,
			peerID,
			.ServerAccountDevices,
			common.ServerAccountDevicesPayload,
		)
		defer common.ServerAccountDevicesPayload_deinit(&told)
		expected := []common.AccountDevice {
			{laptop, 20_000, true},
			{desk, 20_001, true},
			{phone, 19_000, false},
		}
		assert(slice.equal(told.devices[:], expected), fmt.tprintf("got %v", told.devices))
	}

	// One leaves: the database writes down the day, and the other one hears of it.
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	query := routerPollDatabaseQuery(&h)
	request, isDevices := query.request.(common.DatabaseDevicesRequest)
	assert(
		isDevices && request.action == .Left && request.requesterUserId == 42 &&
		request.deviceKey == laptop,
		fmt.tprintf("expected the device that left, got %v", query.request),
	)
	routerDevicesTestAnswer(
		&h,
		query,
		common.DatabaseDevicesResult {
			action = .Left,
			userId = 42,
			seen = slice.clone_to_dynamic(
				[]common.AccountDevice {
					{deviceKey = laptop, lastSeenDay = 20_002},
					{deviceKey = desk},
				},
			),
		},
	)
	after := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&after)
	told := routerAdminTestDecode(
		&after,
		2,
		.ServerAccountDevices,
		common.ServerAccountDevicesPayload,
	)
	defer common.ServerAccountDevicesPayload_deinit(&told)
	assert(
		slice.equal(
			told.devices[:],
			[]common.AccountDevice{{laptop, 20_002, false}, {desk, 0, true}},
		),
		fmt.tprintf("expected the laptop to be gone, got %v", told.devices),
	)

	// A database that does not answer costs nobody anything.
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 2)
	lost := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(lost.request)
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "database restarting")
	last := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&last)
	for entry in last.packets {
		assert(entry.packet.messageType != .ServerProtocolError, "expected no error for anybody")
	}
}

// A stored list ends the sessions of the devices that no longer count, tells everybody who may see
// the account, and does both when the session that brought it is gone.
@(test)
testStoredDeviceListEndsSessions :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	routerTestLock(t)
	alice, bob := devicesTestKey(), devicesTestKey()
	phone, desk := devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	entries := [3]common.DeviceEntry {
		{alice.device, created, created + 3},
		{phone.device, created + 1, 0},
		{desk.device, created + 2, 0},
	}
	locked := devicesTestList(alice, created + 3, ..entries[:])
	for disconnectFirst in ([?]bool{false, true}) {
		h := routerTestHarness_init()
		defer routerTestHarness_deinit(&h)
		clients := make([dynamic]RouterVoiceTestClient)
		defer delete(clients)
		defer routerVoiceTestDisconnectAll(clients[:])
		routerDevicesTestConnect(&h, &clients, 1, ROUTER_DEVICES_TEST_USER, alice, alice)
		routerDevicesTestConnect(&h, &clients, 2, ROUTER_DEVICES_TEST_USER, alice, phone)
		routerDevicesTestConnect(&h, &clients, 3, ROUTER_DEVICES_TEST_USER, alice, desk)
		routerDevicesTestConnect(&h, &clients, 4, 7, bob, bob)

		routerDevicesTestSendLists(&h, 2, &clients[1].transport, locked)
		query := routerPollDatabaseQuery(&h)
		if disconnectFirst {
			MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 2)
			gone := routerVoiceTestDrain(&h, clients[:])
			RouterVoiceTestDrain_deinit(&gone)
		}
		devices := make([dynamic]common.DeviceEntry)
		append(&devices, ..entries[:])
		routerDevicesTestAnswer(
			&h,
			query,
			common.DatabaseDevicesResult {
				action = .Store,
				userId = ROUTER_DEVICES_TEST_USER,
				result = .Stored,
				changed = {
					stored = true,
					userId = ROUTER_DEVICES_TEST_USER,
					accountKey = alice.public,
					devices = devices,
					lists = common.deviceListsClone({locked}),
				},
			},
		)
		drain := routerVoiceTestDrain(&h, clients[:])
		defer RouterVoiceTestDrain_deinit(&drain)
		refused := routerAdminTestDecode(
			&drain,
			1,
			.ServerDeviceRefused,
			common.ServerDeviceRefusedPayload,
		)
		defer common.ServerDeviceRefusedPayload_deinit(&refused)
		assert(
			refused.refusal == .Removed &&
			len(refused.lists) == 1 &&
			string(refused.lists[0]) == string(locked),
			"expected the removed device to hear with which list",
		)
		assert(
			len(drain.disconnects) == 1 && drain.disconnects[0] == 1,
			fmt.tprintf("expected only the removed device gone, got %v", drain.disconnects),
		)
		assert(!h.state.peerSessions[1].isAuthenticated, "expected its session to be over")
		told := [5]int{}
		answered, offline := 0, 0
		for entry in drain.packets {
			#partial switch entry.packet.messageType {
			case .ServerUserDevicesChanged:
				told[entry.peerID] += 1
			case .ServerDeviceLists:
				answered += 1
			case .ServerUserPresence:
				offline += 1
			}
		}
		expected := [5]int{0, 0, disconnectFirst ? 0 : 1, 1, 1}
		assert(told == expected, fmt.tprintf("expected everybody told once, got %v", told))
		assert(answered == (disconnectFirst ? 0 : 1), "expected an answer to who asked")
		assert(offline == 0, "expected the account to stay online with its other devices")
	}
}
