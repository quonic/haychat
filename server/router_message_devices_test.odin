package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"

// Messages of an account with several devices in the router (#86 package MD3, protocol 54): which
// key a session's messages have to be signed with, and which wrap each session gets. What the
// database decides is in database_message_devices_test.odin.

// A session that signed in with a key of its own, which only a server that takes device lists
// lets in (DEVICE_LISTS_ENABLED), so the test puts the key into the session.
@(private = "file")
RouterTestDevice :: struct {
	peerID:    u32,
	transport: common.TransportState,
	signing:   common.MessageSigningKey,
	device:    common.DevicePublicKeyBytes,
}

@(private = "file")
routerTestDevice :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	userID: int,
	account: DevicesTestKey,
	key: DevicesTestKey,
	lists: common.DeviceListNames,
	peers: []RouterTestPeer,
) -> (
	device: RouterTestDevice,
) {
	h.state.connectedPeers[peerID] = true
	device.peerID = peerID
	device.transport = routerCompleteHandshake(h, peerID, userID)
	device.signing = {key.private, account.public, lists}
	device.device = key.device
	session := &h.state.peerSessions[peerID]
	session.clientIdentityPublicKey = account.public
	session.clientDeviceKey = key.device
	return
}

@(private = "file")
routerTestRoomMessage :: proc(
	h: ^RouterTestHarness,
	key: common.SigningKey,
	signer: common.MessageSigner,
	fill: u8,
) -> common.ClientChatMessagePayload {
	id: common.ClientMessageID
	id[0], id[15] = fill, 0xA5
	content := "from a device"
	signature, ok := common.signPlaintextRoomMessage(
		{h.state.serverIdentityPublicKey, 7, 42, id},
		content,
		key,
	)
	assert(ok, "expected the message signed")
	return {
		roomId = 7,
		content = content,
		clientMessageId = id,
		signature = signature,
		signer = signer,
	}
}

// Only the session's own device signs for it, in the wrapper with the lists that it names. The
// account's key is no way around that, although it is the account's.
@(test)
testMainRouterChecksMessagesWithTheSessionsDevice :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	account, phone, other := devicesTestKey(), devicesTestKey(), devicesTestKey()
	lists := common.DeviceListNames {
		count = 1,
		names = {0 = {0 = 1, 15 = 9}},
	}
	device := routerTestDevice(&h, 1, 42, account, phone, lists, nil)
	peers := [?]RouterTestPeer{{1, &device.transport}}
	signer := common.MessageSigningKey_signer(device.signing)

	good := routerTestRoomMessage(&h, device.signing, signer, 1)
	routerTestSendSealed(&h, &device.transport, 1, .ClientChatMessage, good)
	{
		query := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabasePostRoomChatMessageRequest)
		assert(
			ok && request.deviceKey == phone.device && request.signer == signer,
			fmt.tprintf("expected the message with its device and lists, got %v", request),
		)
	}

	accountKey := common.MessageSigningKey{account.private, account.public, lists}
	otherKey := common.MessageSigningKey{other.private, account.public, lists}
	noLists := common.MessageSigningKey{account.private, account.public, {}}
	olderLists := lists
	olderLists.names[0][15] = 8
	tagOnly := common.makeMessageSigner(common.deviceTag(phone.device), {})
	otherLists := common.makeMessageSigner(common.deviceTag(phone.device), olderLists)
	refused := [?]struct {
		what:    string,
		payload: common.ClientChatMessagePayload,
	} {
		{
			"the account key's own signature, as before protocol 54",
			routerTestRoomMessage(&h, account.private, {}, 2),
		},
		{
			"the account key as a device",
			routerTestRoomMessage(
				&h,
				accountKey,
				common.MessageSigningKey_signer(accountKey),
				3,
			),
		},
		{
			"the account key without a list",
			routerTestRoomMessage(&h, noLists, common.MessageSigningKey_signer(noLists), 4),
		},
		{
			"another device",
			routerTestRoomMessage(&h, otherKey, common.MessageSigningKey_signer(otherKey), 5),
		},
		{
			"another device under the session's tag",
			routerTestRoomMessage(&h, otherKey, signer, 6),
		},
		{"the device's bytes without a signer", routerTestRoomMessage(&h, phone.private, {}, 7)},
		{"a signature without the wrapper", routerTestRoomMessage(&h, phone.private, signer, 8)},
		{"other lists than signed", routerTestRoomMessage(&h, device.signing, otherLists, 9)},
		{"no lists although signed", routerTestRoomMessage(&h, device.signing, tagOnly, 10)},
	}
	for test in refused {
		routerTestSendSealed(&h, &device.transport, 1, .ClientChatMessage, test.payload)
		routerTestExpectNoDatabaseQuery(&h, test.what)
		routerTestExpectProtocolError(
			&h,
			peers[:],
			common.ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE,
			test.payload.clientMessageId,
		)
	}
}

@(private = "file")
routerTestWrap :: proc(fill: u8, allocator := context.allocator) -> []u8 {
	wrap := make([]u8, 3, allocator)
	wrap[0], wrap[1], wrap[2] = fill, fill, fill
	return wrap
}

@(private = "file")
routerTestDeviceWraps :: proc(
	devices: []RouterTestDevice,
	users: []int,
	fill: u8,
) -> [dynamic]common.DirectMessageDeviceWrap {
	wraps := make([dynamic]common.DirectMessageDeviceWrap)
	for device, index in devices {
		append(
			&wraps,
			common.DirectMessageDeviceWrap {
				userId = users[index],
				deviceKey = device.device,
				ownWrap = routerTestWrap(fill + u8(index)),
			},
		)
	}
	return wraps
}

// A stored message and an edit go to every session of both accounts, each with the wrap of its own
// device, and with none when the message was not sealed for it.
@(test)
testMainRouterGivesEachSessionItsOwnWrap :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	// Two devices of alice (42) and two of bob (43); the message is for all but bob's second.
	alice, bob := devicesTestKey(), devicesTestKey()
	users := [4]int{42, 42, 43, 43}
	devices: [4]RouterTestDevice
	peers: [4]RouterTestPeer
	for &device, index in devices {
		account := index < 2 ? alice : bob
		peerID := u32(index + 1)
		key := index % 2 == 0 ? account : devicesTestKey()
		device = routerTestDevice(&h, peerID, users[index], account, key, {}, peers[:index])
		peers[index] = {peerID, &device.transport}
		for {
			// The presence notices of a new account.
			response, pollErr := IPC_Client_poll(h.networkEndpoint)
			if pollErr != nil {
				break
			}
			routerTestDiscard(&h, peers[:index + 1], response)
		}
	}

	id: common.ClientMessageID
	id[0] = 77
	signer := common.MessageSigningKey_signer(devices[0].signing)
	stored := common.DatabasePostDirectMessageResult {
		outcome = .Stored,
		storedMessage = {
			id = 90,
			senderId = 42,
			senderNickname = strings.clone("alice"),
			recipientId = 43,
			recipientNickname = strings.clone("bob"),
			timestamp = strings.clone("2026-12-24 10:00:00+00"),
			clientMessageId = id,
			envelope = routerTestWrap(200),
			signer = signer,
		},
		wraps = routerTestDeviceWraps(devices[:3], users[:3], 1),
	}
	envelope := serverTestRouterEnvelope(&h, devices[0].signing, 42, 43, id)
	routerTestSendSealed(
		&h,
		&devices[0].transport,
		1,
		.ClientSealedDirectMessage,
		common.ClientSealedDirectMessagePayload {
			recipientUserId = 43,
			clientMessageId = id,
			envelope = envelope,
			signer = signer,
		},
	)
	query := routerPollDatabaseQuery(&h)
	request, requestOK := query.request.(common.DatabasePostDirectMessageRequest)
	assert(
		requestOK && request.deviceKey == devices[0].device && request.signer == signer,
		fmt.tprintf("expected the envelope with its signer, got %v", query.request),
	)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = stored},
	)
	for _ in 0 ..< 4 {
		peerID, packet := routerTestReceive(&h, peers[:])
		defer delete(packet.payload)
		payload: common.ServerSealedDirectMessagePayload
		assert(
			packet.messageType == .ServerSealedDirectMessage &&
			cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil,
			fmt.tprintf("expected the message, got %v", packet.messageType),
		)
		defer common.ServerSealedDirectMessagePayload_deinit(&payload)
		expected := peerID == 4 ? nil : routerTestWrap(u8(peerID), context.temp_allocator)
		assert(
			string(payload.ownWrap) == string(expected) &&
			string(payload.envelope) == string(routerTestWrap(200, context.temp_allocator)) &&
			payload.signer == signer,
			fmt.tprintf("expected session %d's own wrap, got %v", peerID, payload),
		)
	}
	routerTestExpectNoNetworkMessage(&h, "expected one copy for each session")

	// The same with an edit.
	changed := common.DatabaseMessageChangeResult {
		outcome  = .Applied,
		senderId = 42,
		wraps    = routerTestDeviceWraps(devices[1:], users[1:], 50),
	}
	append(&changed.readerUserIds, 42, 43)
	defer common.DatabaseMessageChangeResult_deinit(&changed)
	MainRouterState_sendDirectMessageEdited(
		&h.pm,
		&h.state,
		changed,
		{
			senderId = 42,
			recipientId = 43,
			messageId = 90,
			editCount = 1,
			edit = {id = 5, sealed = routerTestWrap(201, context.temp_allocator), signer = signer},
		},
	)
	for _ in 0 ..< 4 {
		peerID, packet := routerTestReceive(&h, peers[:])
		defer delete(packet.payload)
		payload: common.ServerDirectMessageEditedPayload
		assert(
			packet.messageType == .ServerDirectMessageEdited &&
			cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil,
			fmt.tprintf("expected the edit, got %v", packet.messageType),
		)
		defer common.ServerDirectMessageEditedPayload_deinit(&payload)
		expected :=
			peerID == 1 ? nil : routerTestWrap(u8(50 + peerID - 2), context.temp_allocator)
		assert(
			string(payload.edit.ownWrap) == string(expected) && payload.edit.signer == signer,
			fmt.tprintf("expected session %d's own wrap of the edit, got %v", peerID, payload),
		)
	}
	routerTestExpectNoNetworkMessage(&h, "expected one copy of the edit for each session")
}

@(private = "file")
routerTestDiscard :: proc(
	h: ^RouterTestHarness,
	peers: []RouterTestPeer,
	message: Message,
) {
	send, isSend := message.(NetworkSendData)
	assert(isSend, fmt.tprintf("expected only packets to skip, got %v", message))
	defer delete(send.data)
	outer := routerDecodePacketBytes(send.data)
	defer delete(outer.payload)
	for peer in peers {
		if peer.peerID == send.peerId {
			// Opened, so that the peer's counter stays in step.
			inner, ok := common.openPacketForSession(peer.transport, outer)
			assert(ok, "expected the peer to open what is skipped")
			delete(inner.payload)
		}
	}
}

@(private = "file")
serverTestRouterEnvelope :: proc(
	h: ^RouterTestHarness,
	signing: common.MessageSigningKey,
	senderID, recipientID: int,
	id: common.ClientMessageID,
) -> []u8 {
	recipient := devicesTestKey()
	first, second := serverTestKeys(), serverTestKeys()
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealDirectMessage(
		common.DirectMessageAADFields {
			serverIdentityPublicKey = h.state.serverIdentityPublicKey,
			senderUserID = senderID,
			recipientUserID = recipientID,
			senderIdentityPublicKey = signing.accountKey,
			recipientIdentityPublicKey = recipient.public,
			clientMessageID = id,
		},
		"sealed",
		{
			{senderID, first.encryption.publicKey, first.kemEncapsulation},
			{recipientID, second.encryption.publicKey, second.kemEncapsulation},
		},
		signing,
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	return buffer[:n]
}

// What a session says of the older keys it holds goes with its requests for pages, replaces what
// it said before and is never more than HELD_KEYS_MAX; and no more keys can be left out of a
// message than two accounts have.
@(test)
testMainRouterKeepsHeldKeysOfASession :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.state.connectedPeers[2] = true
	privateKey: common.IdentityPrivateKeyBytes
	transport := routerCompleteHandshake(&h, 1, 42, identityPrivateKeyOut = &privateKey)
	peers := [?]RouterTestPeer{{1, &transport}}

	expectReader :: proc(
		h: ^RouterTestHarness,
		transport: ^common.TransportState,
		held: []common.EncryptionKeyID,
		what: string,
	) {
		routerTestSendSealed(
			h,
			transport,
			1,
			.ClientFetchDirectHistory,
			common.ClientFetchDirectHistoryPayload{peerUserId = 43, limit = 10},
		)
		query := routerPollDatabaseQuery(h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabaseDirectHistoryRequest)
		assert(ok, fmt.tprintf("%s: expected a history request", what))
		same := len(request.reader.heldKeys) == len(held)
		for key, index in held {
			same &&= same && request.reader.heldKeys[index] == key
		}
		assert(
			same && request.reader.deviceKey == h.state.peerSessions[1].clientDeviceKey,
			fmt.tprintf("%s: expected %v, got %v", what, held, request.reader),
		)
	}
	keys :: proc(count: int, fill: u8) -> common.ClientHeldKeysPayload {
		list := make([dynamic]common.EncryptionKeyID, context.temp_allocator)
		for index in 0 ..< count {
			append(&list, common.EncryptionKeyID{0 = fill, 7 = u8(index)})
		}
		return {keyIds = list}
	}

	expectReader(&h, &transport, nil, "nothing said")
	full := keys(common.HELD_KEYS_MAX, 1)
	routerTestSendSealed(&h, &transport, 1, .ClientHeldKeys, full)
	routerTestExpectNoNetworkMessage(&h, "expected no answer")
	expectReader(&h, &transport, full.keyIds[:], "the most keys")
	routerTestSendSealed(
		&h,
		&transport,
		1,
		.ClientHeldKeys,
		keys(common.HELD_KEYS_MAX + 1, 2),
	)
	routerTestExpectProtocolError(&h, peers[:], common.HELD_KEYS_INVALID_MESSAGE)
	expectReader(&h, &transport, full.keyIds[:], "after too many")
	fewer := keys(2, 3)
	routerTestSendSealed(&h, &transport, 1, .ClientHeldKeys, fewer)
	expectReader(&h, &transport, fewer.keyIds[:], "replaced")
	routerTestSendSealed(&h, &transport, 1, .ClientHeldKeys, keys(0, 0))
	expectReader(&h, &transport, nil, "taken back")

	// The names of keys left out go to the database, up to the most that two accounts have.
	account, accountOK := common.identityPublicKeyFromPrivateKey(privateKey)
	assert(accountOK, "expected the account's key")
	signing := common.MessageSigningKey{privateKey, account, {}}
	for count in ([3]int {
			1,
			common.DIRECT_MESSAGE_LEFT_OUT_KEYS_MAX,
			common.DIRECT_MESSAGE_LEFT_OUT_KEYS_MAX + 1,
		}) {
		id: common.ClientMessageID
		id[0] = u8(count)
		leftOut := keys(count, 9)
		routerTestSendSealed(
			&h,
			&transport,
			1,
			.ClientSealedDirectMessage,
			common.ClientSealedDirectMessagePayload {
				recipientUserId = 43,
				clientMessageId = id,
				envelope = serverTestRouterEnvelope(&h, signing, 42, 43, id),
				signer = common.MessageSigningKey_signer(signing),
				leftOutKeys = leftOut.keyIds,
			},
		)
		if count > common.DIRECT_MESSAGE_LEFT_OUT_KEYS_MAX {
			routerTestExpectNoDatabaseQuery(&h, "expected too many left out to stay here")
			routerTestExpectProtocolError(
				&h,
				peers[:],
				common.SEALED_DIRECT_MESSAGE_INVALID_MESSAGE,
				id,
			)
			continue
		}
		query := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabasePostDirectMessageRequest)
		assert(
			ok &&
			len(request.leftOutKeys) == count &&
			request.leftOutKeys[count - 1] == leftOut.keyIds[count - 1],
			fmt.tprintf("expected %d keys left out, got %v", count, request.leftOutKeys),
		)
	}
}
