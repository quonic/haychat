#+private file
package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"

// Messages between the computers of one account in the router (#86 package MD6, protocol 59). What
// the database decides is in database_own_devices_test.odin.

// How clients come to these keys is no part of these tests: whom a wrap is for, the router reads
// from the wrap, and it cannot open one.
sealFor :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	userIDs: []int,
	signing: Maybe(common.MessageSigningKey) = nil,
	sender: Maybe(common.DevicePublicKeyBytes) = nil,
) -> (
	payload: common.ClientOwnDeviceMessagePayload,
) {
	account := h.state.peerSessions[client.peerID].clientIdentityPublicKey
	device := h.state.peerSessions[client.peerID].clientDeviceKey
	key := signing.? or_else common.MessageSigningKey{client.identityKey, account, {}}
	buffer := make([]u8, common.OWN_DEVICE_ENVELOPE_MAX_BYTES, context.temp_allocator)
	plaintext: [64]u8
	items := common.ownItemsWriter(plaintext[:], 1_800_000_000_000)
	content: [common.OWN_SEND_EVERYTHING_SIZE]u8
	common.OwnItemsWriter_add(
		&items,
		{.SendEverything, common.encodeOwnSendEverything(1, content[:])},
	)
	recipients := make([]common.EnvelopeRecipient, len(userIDs), context.temp_allocator)
	for userID, index in userIDs {
		keys := serverTestKeys()
		recipients[index] = {userID, keys.encryption.publicKey, keys.kemEncapsulation}
	}
	// sealOwnDeviceMessage refuses to seal for several accounts, so this goes past it.
	aad := common.makeOwnDeviceAAD(
		{h.state.serverIdentityPublicKey, account, sender.? or_else device},
	)
	n, err := common.sealEnvelopeV3(
		.OwnDevice,
		aad[:],
		common.OwnItemsWriter_plaintext(items),
		recipients,
		key,
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	return {
		number = 77,
		envelope = buffer[:n],
		signer = common.MessageSigningKey_signer(key),
	}
}

send :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	messageType: common.MessageType,
	payload: any,
) {
	routerTestSendSealed(h, &client.transport, client.peerID, messageType, payload)
}

expectResult :: proc(
	h: ^RouterTestHarness,
	clients: []RouterVoiceTestClient,
	peerID: u32,
	expected: common.OwnDeviceMessageResult,
	what: string,
) {
	drain := routerVoiceTestDrain(h, clients)
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(len(drain.packets) == 1, fmt.tprintf("%s: got %d packets", what, len(drain.packets)))
	result := routerAdminTestDecode(
		&drain,
		peerID,
		.ServerOwnDeviceMessageResult,
		common.ServerOwnDeviceMessageResultPayload,
	)
	defer common.ServerOwnDeviceMessageResultPayload_deinit(&result)
	assert(
		result.number == 77 && result.result == expected,
		fmt.tprintf("%s: expected %v, got %v", what, expected, result.result),
	)
}

expectStoreQuery :: proc(h: ^RouterTestHarness) -> DatabaseQuery {
	query := routerPollDatabaseQuery(h)
	request, ok := query.request.(common.DatabaseOwnDevicesRequest)
	assert(ok && request.action == .Store, fmt.tprintf("expected a message, got %v", query.request))
	return query
}

// A stored message for the devices of these sessions, as the database hands it back.
storedFor :: proc(
	h: ^RouterTestHarness,
	userID: int,
	peerIDs: ..u32,
) -> common.DatabaseOwnDevicesResult {
	result := common.DatabaseOwnDevicesResult {
		action = .Store,
		result = .Stored,
		id     = 5,
		core   = slice.clone([]u8{1, 2, 3}),
	}
	for peerID in peerIDs {
		append(
			&result.recipients,
			common.DirectMessageDeviceWrap {
				userId = userID,
				deviceKey = h.state.peerSessions[peerID].clientDeviceKey,
				ownWrap = slice.clone([]u8{u8(peerID)}),
			},
		)
	}
	return result
}

@(test)
testOwnDeviceMessageReachesTheAccountsDevices :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient {
		{peerID = 1, userID = 42},
		{peerID = 2, userID = 42},
		{peerID = 3, userID = 42},
		{peerID = 4, userID = 7},
	}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])

	send(&h, &clients[0], .ClientOwnDeviceMessage, sealFor(&h, &clients[0], {42, 42}))
	query := expectStoreQuery(&h)
	request := query.request.(common.DatabaseOwnDevicesRequest)
	assert(
		request.userId == 42 &&
		request.deviceKey == h.state.peerSessions[1].clientDeviceKey &&
		!request.urgent &&
		common.messageSignerIsSet(request.signer),
		"expected the message with the session's own device",
	)
	// For the second device, not for the third, although that is online too.
	routerDevicesTestAnswer(&h, query, storedFor(&h, 42, 2))
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(len(drain.packets) == 2, "expected an answer and one device that gets the message")
	result := routerAdminTestDecode(
		&drain,
		1,
		.ServerOwnDeviceMessageResult,
		common.ServerOwnDeviceMessageResultPayload,
	)
	defer common.ServerOwnDeviceMessageResultPayload_deinit(&result)
	assert(result.number == 77 && result.result == .Stored, "expected it stored")
	got := routerAdminTestDecode(
		&drain,
		2,
		.ServerOwnDeviceMessages,
		common.ServerOwnDeviceMessagesPayload,
	)
	defer common.ServerOwnDeviceMessagesPayload_deinit(&got)
	assert(
		len(got.messages) == 1 && !got.isPage && !got.missed && got.messages[0].id == 5 &&
		slice.equal(got.messages[0].envelope, []u8{1, 2, 3}) &&
		slice.equal(got.messages[0].ownWrap, []u8{2}),
		"expected the core with the device's own part",
	)

	// A sender that is gone by then: the others get it all the same.
	send(&h, &clients[0], .ClientOwnDeviceMessage, sealFor(&h, &clients[0], {42}))
	pending := expectStoreQuery(&h)
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	routerDevicesTestAnswer(&h, pending, storedFor(&h, 42, 3))
	after := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&after)
	late := routerAdminTestDecode(
		&after,
		3,
		.ServerOwnDeviceMessages,
		common.ServerOwnDeviceMessagesPayload,
	)
	defer common.ServerOwnDeviceMessagesPayload_deinit(&late)
	assert(len(late.messages) == 1, "expected the message of the device that left")
}

@(test)
testOwnDeviceMessagesAreChecked :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient{{peerID = 1, userID = 42}, {peerID = 2, userID = 42}}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	client := &clients[0]
	account := h.state.peerSessions[1].clientIdentityPublicKey

	refuse :: proc(
		h: ^RouterTestHarness,
		clients: []RouterVoiceTestClient,
		payload: common.ClientOwnDeviceMessagePayload,
		what: string,
	) {
		send(h, &clients[0], .ClientOwnDeviceMessage, payload)
		routerTestExpectNoDatabaseQuery(h, what)
		expectResult(h, clients, 1, .Invalid, what)
	}
	refuse(&h, clients[:], sealFor(&h, client, {7}), "for another account")
	refuse(&h, clients[:], sealFor(&h, client, {42, 7}), "for another account too")
	refuse(&h, clients[:], sealFor(&h, client, {42, 42, 42, 42, 42}), "for five devices")
	other := devicesTestKey()
	lists := common.DeviceListNames {
		count = 1,
		names = {0 = {0 = 1, 15 = 9}},
	}
	refuse(
		&h,
		clients[:],
		sealFor(&h, client, {42}, common.MessageSigningKey{other.private, account, lists}),
		"signed by another device",
	)
	refuse(&h, clients[:], sealFor(&h, client, {42}, sender = other.device), "for another sender")
	{
		changed := sealFor(&h, client, {42})
		changed.envelope[len(changed.envelope) - 1] ~= 1
		refuse(&h, clients[:], changed, "with a changed wrap")
	}
	{
		unsigned := sealFor(&h, client, {42})
		unsigned.signer = {}
		refuse(&h, clients[:], unsigned, "without a signer")
	}
	refuse(&h, clients[:], {number = 77}, "without an envelope")
	{
		// What one device may send to another is no direct message, and the other way round.
		sealed := sealFor(&h, client, {42})
		direct := common.ClientSealedDirectMessagePayload {
			recipientUserId = 7,
			clientMessageId = {0 = 1},
			envelope        = sealed.envelope,
			signer          = sealed.signer,
		}
		send(&h, client, .ClientSealedDirectMessage, direct)
		routerTestExpectNoDatabaseQuery(&h, "expected no direct message of another kind")
		drain := routerVoiceTestDrain(&h, clients[:])
		RouterVoiceTestDrain_deinit(&drain)
	}

	// An outage and an answer that got lost: the sender tries again.
	send(&h, client, .ClientOwnDeviceMessage, sealFor(&h, client, {42}))
	lost := expectStoreQuery(&h)
	IPC__database_query_request_deinit(lost.request)
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "database restarting")
	expectResult(&h, clients[:], 1, .Failed, "a lost answer")
	send(&h, client, .ClientOwnDeviceMessage, sealFor(&h, client, {42}))
	refused := expectStoreQuery(&h)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		refused.request_id,
		common.DatabaseQueryResponse{success = false},
	)
	IPC__database_query_request_deinit(refused.request)
	expectResult(&h, clients[:], 1, .Failed, "a failed statement")

	// The answer names the devices without room.
	send(&h, client, .ClientOwnDeviceMessage, sealFor(&h, client, {42}))
	full := common.DatabaseOwnDevicesResult {
		action = .Store,
		result = .MailboxFull,
	}
	append(&full.full, h.state.peerSessions[2].clientDeviceKey)
	routerDevicesTestAnswer(&h, expectStoreQuery(&h), full)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	result := routerAdminTestDecode(
		&drain,
		1,
		.ServerOwnDeviceMessageResult,
		common.ServerOwnDeviceMessageResultPayload,
	)
	defer common.ServerOwnDeviceMessageResultPayload_deinit(&result)
	assert(
		len(drain.packets) == 1 &&
		result.result == .MailboxFull &&
		len(result.full) == 1 &&
		result.full[0] == h.state.peerSessions[2].clientDeviceKey,
		"expected the device without room, and nothing for it",
	)
}

@(test)
testOwnDeviceMessagesAreFetchedAndConfirmed :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient{{peerID = 1, userID = 42}, {peerID = 2, userID = 42}}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	device := h.state.peerSessions[1].clientDeviceKey

	send(
		&h,
		&clients[0],
		.ClientFetchOwnDeviceMessages,
		common.ClientFetchOwnDeviceMessagesPayload{afterId = 12},
	)
	query := routerPollDatabaseQuery(&h)
	request, ok := query.request.(common.DatabaseOwnDevicesRequest)
	assert(
		ok && request.action == .Fetch && request.afterId == 12 && request.userId == 42 &&
		request.deviceKey == device,
		fmt.tprintf("expected the session's own messages asked for, got %v", query.request),
	)
	answer := common.DatabaseOwnDevicesResult {
		action  = .Fetch,
		hasMore = true,
		missed  = true,
	}
	append(&answer.messages, common.OwnDeviceMessage{id = 13, envelope = slice.clone([]u8{9})})
	routerDevicesTestAnswer(&h, query, answer)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	page := routerAdminTestDecode(
		&drain,
		1,
		.ServerOwnDeviceMessages,
		common.ServerOwnDeviceMessagesPayload,
	)
	defer common.ServerOwnDeviceMessagesPayload_deinit(&page)
	assert(
		len(drain.packets) == 1 && page.isPage && page.hasMore && page.missed &&
		len(page.messages) == 1 && page.messages[0].id == 13,
		"expected the page for the device that asked",
	)

	ids := make([dynamic]int, common.OWN_DEVICE_CONFIRMED_MAX, context.temp_allocator)
	confirmation := common.ClientConfirmOwnDeviceMessagesPayload{ids = ids, missed = true}
	send(&h, &clients[0], .ClientConfirmOwnDeviceMessages, confirmation)
	confirmed := routerPollDatabaseQuery(&h)
	request, ok = confirmed.request.(common.DatabaseOwnDevicesRequest)
	assert(
		ok && request.action == .Confirm && request.missed &&
		len(request.ids) == len(ids) && request.deviceKey == device,
		"expected the confirmation of the session's own device",
	)
	routerDevicesTestAnswer(&h, confirmed, common.DatabaseOwnDevicesResult{action = .Confirm})
	routerTestExpectNoNetworkMessage(&h, "expected no answer to a confirmation")

	// Neither has an answer when the database has none.
	all := common.ClientFetchOwnDeviceMessagesPayload{}
	send(&h, &clients[0], .ClientFetchOwnDeviceMessages, all)
	lost := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(lost.request)
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "database restarting")
	routerTestExpectNoNetworkMessage(&h, "expected no answer")

	peers := [?]RouterTestPeer{{1, &clients[0].transport}}
	append(&ids, 1)
	for payload in ([?]common.ClientConfirmOwnDeviceMessagesPayload{{ids = ids}, {}}) {
		send(&h, &clients[0], .ClientConfirmOwnDeviceMessages, payload)
		routerTestExpectNoDatabaseQuery(&h, "expected too many, or nothing, to stay here")
		routerTestExpectProtocolError(&h, peers[:], common.OWN_DEVICE_REQUEST_INVALID_MESSAGE)
	}
	send(
		&h,
		&clients[0],
		.ClientFetchOwnDeviceMessages,
		common.ClientFetchOwnDeviceMessagesPayload{afterId = -1},
	)
	routerTestExpectNoDatabaseQuery(&h, "expected no such ID")
	routerTestExpectProtocolError(&h, peers[:], common.OWN_DEVICE_REQUEST_INVALID_MESSAGE)
}

// Each session has its own limits, and what waits is not kept from anybody by them.
@(test)
testOwnDeviceMessagesAreLimited :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient{{peerID = 1, userID = 42}, {peerID = 2, userID = 42}}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])

	message := sealFor(&h, &clients[0], {42})
	session := &h.state.peerSessions[1]
	later := time.tick_add(time.tick_now(), time.Hour) // so that nothing comes back meanwhile
	session.ownDeviceMessages = {common.OWN_DEVICE_MESSAGES_BURST, later}
	send(&h, &clients[0], .ClientOwnDeviceMessage, message)
	routerTestExpectNoDatabaseQuery(&h, "expected the message to come too fast")
	expectResult(&h, clients[:], 1, .TooFast, "too fast")

	session.ownDeviceRequests = {common.OWN_DEVICE_REQUESTS_BURST, later}
	fetch := common.ClientFetchOwnDeviceMessagesPayload{}
	send(&h, &clients[0], .ClientFetchOwnDeviceMessages, fetch)
	routerTestExpectNoDatabaseQuery(&h, "expected the question to come too fast")
	routerTestExpectNoNetworkMessage(&h, "expected no word about it")
	send(&h, &clients[1], .ClientFetchOwnDeviceMessages, fetch)
	other := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(other.request)
}

@(test)
testOwnDeviceMessagesNeedASignIn :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.state.connectedPeers[1] = true
	for handler in ([?]proc(_: ^ProcessManager, _: ^MainRouterState, _: u32, _: []u8) {
			MainRouterState_handleClientOwnDeviceMessage,
			MainRouterState_handleClientFetchOwnDeviceMessages,
			MainRouterState_handleClientConfirmOwnDeviceMessages,
		}) {
		payload, err := cbor.marshal(common.ClientFetchOwnDeviceMessagesPayload{})
		assert(err == nil, "expected the payload to encode")
		defer delete(payload)
		handler(&h.pm, &h.state, 1, payload)
		routerTestExpectNoDatabaseQuery(&h, "expected nothing for a session that is not signed in")
	}
}

// Old messages go at the start and then every hour, and at once again after a full pass.
@(test)
testOwnDeviceMessagesExpireHourly :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	start := time.tick_now()
	expectPass :: proc(h: ^RouterTestHarness, expired: int) {
		query := routerPollDatabaseQuery(h)
		request, ok := query.request.(common.DatabaseOwnDevicesRequest)
		assert(ok && request.action == .Expire, fmt.tprintf("got %v", query.request))
		routerDevicesTestAnswer(
			h,
			query,
			common.DatabaseOwnDevicesResult{action = .Expire, expired = expired},
		)
	}
	h.state.databaseDisconnected = true
	MainRouterState_ownDevicesTick(&h.pm, &h.state, start)
	routerTestExpectNoDatabaseQuery(&h, "expected no pass without a database")
	h.state.databaseDisconnected = false
	MainRouterState_ownDevicesTick(&h.pm, &h.state, start)
	expectPass(&h, 3)
	MainRouterState_ownDevicesTick(&h.pm, &h.state, time.tick_add(start, 59 * time.Minute))
	routerTestExpectNoDatabaseQuery(&h, "expected no pass before the hour")
	MainRouterState_ownDevicesTick(&h.pm, &h.state, time.tick_add(start, time.Hour))
	expectPass(&h, DATABASE_OWN_DEVICES_EXPIRE_MAX)
	MainRouterState_ownDevicesTick(&h.pm, &h.state, time.tick_now())
	expectPass(&h, 0)
	routerTestExpectNoNetworkMessage(&h, "expected nobody to hear of it")
}
