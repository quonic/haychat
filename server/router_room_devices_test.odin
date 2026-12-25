#+private file
package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"

// Rooms, room keys and voice keys of accounts with several devices in the router (#86 package MD4,
// protocol 55), with stubbed database results; the statements run in
// database_room_devices_test.odin. A server that takes no device lists lets no second device in, so
// the tests put the devices into their sessions.

ROOM_DEVICES_TEST_ROOM :: 9
ROOM_DEVICES_TEST_EPOCH :: 3
// Accounts that are in the room and not signed in, from this one on.
ROOM_DEVICES_TEST_AWAY :: 1000

RoomTestDevice :: struct {
	userID:  int,
	signing: common.MessageSigningKey,
	device:  common.DevicePublicKeyBytes,
	keys:    ServerTestKeys,
}

RoomDevicesTest :: struct {
	h:       RouterTestHarness,
	clients: [dynamic]RouterVoiceTestClient,
	devices: [dynamic]RoomTestDevice, // of clients, in the same order
}

roomDevicesTestDeinit :: proc(test: ^RoomDevicesTest) {
	routerVoiceTestDisconnectAll(test.clients[:])
	delete(test.clients)
	delete(test.devices)
	routerTestHarness_deinit(&test.h)
}

roomDevicesTestDevice :: proc(userID: int, account: DevicesTestKey) -> RoomTestDevice {
	key := devicesTestKey()
	lists := common.DeviceListNames {
		count = 1,
		names = {0 = {0 = u8(userID), 15 = 9}},
	}
	return {userID, {key.private, account.public, lists}, key.device, serverTestKeys()}
}

// Signs device in as the next peer, from 1 on.
roomDevicesTestConnect :: proc(test: ^RoomDevicesTest, device: RoomTestDevice) -> u32 {
	peerID := u32(len(test.clients) + 1)
	test.h.state.connectedPeers[peerID] = true
	append(&test.clients, RouterVoiceTestClient{peerID = peerID, userID = device.userID})
	append(&test.devices, device)
	test.clients[peerID - 1].transport = routerCompleteHandshake(&test.h, peerID, device.userID)
	session := &test.h.state.peerSessions[peerID]
	session.clientIdentityPublicKey = device.signing.accountKey
	session.clientDeviceKey = device.device
	session.encryptionKeyID = device.keys.keyID
	roomDevicesTestForget(test)
	return peerID
}

// alice's phone (1) and desk (2), bob's phone (3) and desk (4), and carol (5).
roomDevicesTestInit :: proc(test: ^RoomDevicesTest) {
	test.h = routerTestHarness_init()
	alice, bob, carol := devicesTestKey(), devicesTestKey(), devicesTestKey()
	roomDevicesTestConnect(test, roomDevicesTestDevice(42, alice))
	roomDevicesTestConnect(test, roomDevicesTestDevice(42, alice))
	roomDevicesTestConnect(test, roomDevicesTestDevice(43, bob))
	roomDevicesTestConnect(test, roomDevicesTestDevice(43, bob))
	roomDevicesTestConnect(test, roomDevicesTestDevice(44, carol))
}

roomDevicesTestForget :: proc(test: ^RoomDevicesTest) {
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	RouterVoiceTestDrain_deinit(&drain)
}

// The peers that drain has a message of this type for, in ascending order.
roomDevicesTestPeers :: proc(
	drain: RouterVoiceTestDrain,
	messageType: common.MessageType,
) -> []u32 {
	peers := make([dynamic]u32, context.temp_allocator)
	for entry in drain.packets {
		if entry.packet.messageType == messageType {
			append(&peers, entry.peerID)
		}
	}
	slice.sort(peers[:])
	return peers[:]
}

// Expects that nothing but messages of this type went out, to exactly these peers.
roomDevicesTestExpectPeers :: proc(
	test: ^RoomDevicesTest,
	what: string,
	messageType: common.MessageType,
	peers: ..u32,
) {
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	got := roomDevicesTestPeers(drain, messageType)
	assert(
		slice.equal(got, peers) && len(drain.packets) == len(peers),
		fmt.tprintf("%s: expected %v for %v only, got it for %v", what, messageType, peers, got),
	)
}

roomDevicesTestSend :: proc(
	test: ^RoomDevicesTest,
	peerID: u32,
	messageType: common.MessageType,
	payload: $T,
) {
	routerTestSendSealed(
		&test.h,
		&test.clients[peerID - 1].transport,
		peerID,
		messageType,
		payload,
	)
}

// A refusal for peerID, and nothing else.
roomDevicesTestExpectError :: proc(
	test: ^RoomDevicesTest,
	what: string,
	peerID: u32,
	message: string,
) {
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(len(drain.packets) == 1, fmt.tprintf("%s: expected one answer", what))
	refusal := routerAdminTestDecode(
		&drain,
		peerID,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	defer delete(refusal.message)
	assert(
		refusal.message == message,
		fmt.tprintf("%s: expected %q, got %q", what, message, refusal.message),
	)
}

// Wraps for these devices and for count that are not signed in, each an account of its own.
roomDevicesTestRecipients :: proc(
	count: int,
	devices: ..RoomTestDevice,
) -> []common.EnvelopeRecipient {
	recipients := make([dynamic]common.EnvelopeRecipient, context.temp_allocator)
	for device in devices {
		append(
			&recipients,
			common.EnvelopeRecipient {
				device.userID,
				device.keys.encryption.publicKey,
				device.keys.kemEncapsulation,
			},
		)
	}
	away := serverTestKeys()
	for index in 0 ..< count {
		append(
			&recipients,
			common.EnvelopeRecipient {
				ROOM_DEVICES_TEST_AWAY + index,
				away.encryption.publicKey,
				away.kemEncapsulation,
			},
		)
	}
	return recipients[:]
}

// The first packet's core and leaf hashes and the wraps of a sealed envelope, which they borrow.
roomDevicesTestSplit :: proc(envelope: []u8) -> (core, leafHashes, wraps: []u8) {
	decoded, err := common.checkEnvelopeV3Structure(envelope)
	assert(err == .None, fmt.tprintf("expected a valid envelope, got %v", err))
	leafHashes = make(
		[]u8,
		decoded.wrapCount * common.ENVELOPE_TREE_HASH_SIZE,
		context.temp_allocator,
	)
	common.envelopeV3LeafHashes(decoded.wraps, leafHashes)
	return decoded.core, leafHashes, decoded.wraps
}

roomDevicesTestSendWraps :: proc(test: ^RoomDevicesTest, peerID: u32, wraps: []u8, from, to: int) {
	size := common.ENVELOPE_V3_WRAP_SIZE
	roomDevicesTestSend(
		test,
		peerID,
		.ClientEnvelopeWraps,
		common.ClientEnvelopeWrapsPayload {
			position = u16(from),
			wraps = wraps[from * size:to * size],
		},
	)
}

// Who is asked for a chain: in a From join room the device that made it, or while it is away its
// account's others; in a Full history room everybody. Never the device that asks, but another one
// of its account.
@(test)
testRoomKeyRequestsReachDevicesThatHaveTheChain :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	away := devicesTestKey().device
	alicePhone := test.devices[0].device

	cases := [?]struct {
		what:        string,
		asking:      u32,
		senderID:    int,
		chainDevice: common.DevicePublicKeyBytes,
		full:        bool,
		allowed:     bool,
		asked:       []u32,
	} {
		{"bob for the phone's chain", 3, 42, alicePhone, false, true, {1}},
		{"bob while the device is away", 3, 42, away, false, true, {1, 2}},
		{"alice's desk for her phone's chain", 2, 42, alicePhone, false, true, {1}},
		{"alice's desk while her phone is away", 2, 42, away, false, true, {1}},
		{"alice's phone for its own chain", 1, 42, alicePhone, false, true, {2}},
		{"bob in a Full history room", 3, 42, alicePhone, true, true, {1, 2, 4}},
		{"a request that the database refused", 3, 42, alicePhone, false, false, {}},
	}
	for expected in cases {
		requesterID := test.clients[expected.asking - 1].userID
		chain := common.ClientRequestRoomKeyPayload {
			roomId   = ROOM_DEVICES_TEST_ROOM,
			epoch    = ROOM_DEVICES_TEST_EPOCH,
			senderId = expected.senderID,
			chainId  = {0 = 5},
		}
		roomDevicesTestSend(&test, expected.asking, .ClientRequestRoomKey, chain)
		query := routerPollDatabaseQuery(&test.h)
		request, ok := query.request.(common.DatabaseRoomKeyRequestCheckRequest)
		assert(
			ok && request.requesterId == requesterID && request.senderId == expected.senderID,
			fmt.tprintf("%s: expected the request checked, got %v", expected.what, request),
		)
		result := common.DatabaseRoomKeyRequestCheckResult {
			allowed        = expected.allowed,
			request        = request,
			fullHistory    = expected.full,
			chainDeviceKey = expected.chainDevice,
		}
		// carol is no member.
		append(&result.memberUserIDs, 42, 43)
		MainRouterState_handleDatabaseResult(
			&test.h.pm,
			&test.h.state,
			query.request_id,
			common.DatabaseQueryResponse{success = true, result = result},
		)
		drain := routerVoiceTestDrain(&test.h, test.clients[:])
		defer RouterVoiceTestDrain_deinit(&drain)
		got := roomDevicesTestPeers(drain, .ServerRoomKeyRequest)
		assert(
			slice.equal(got, expected.asked) && len(drain.packets) == len(got),
			fmt.tprintf("%s: expected %v asked, got %v", expected.what, expected.asked, got),
		)
		for peerID in got {
			passed := routerAdminTestDecode(
				&drain,
				peerID,
				.ServerRoomKeyRequest,
				common.ServerRoomKeyRequestPayload,
			)
			assert(
				passed.requesterId == requesterID &&
				passed.senderId == expected.senderID &&
				passed.chainId == chain.chainId &&
				passed.deviceKey == test.devices[expected.asking - 1].device,
				fmt.tprintf("%s: expected the device that asks, got %v", expected.what, passed),
			)
		}
	}
}

roomDevicesTestChain :: proc(
	test: ^RoomDevicesTest,
	peerID: u32,
	fill: u8,
	recipients: []common.EnvelopeRecipient,
) -> common.ClientRoomKeyEnvelopePayload {
	device := test.devices[peerID - 1]
	payload := common.ClientRoomKeyEnvelopePayload {
		roomId    = ROOM_DEVICES_TEST_ROOM,
		epoch     = ROOM_DEVICES_TEST_EPOCH,
		chainId   = {0 = fill, 15 = 1},
		logHash   = serverTestLogHash(ROOM_DEVICES_TEST_EPOCH),
		deviceKey = device.device,
		signer    = common.MessageSigningKey_signer(device.signing),
	}
	chainKey: common.ChainKey
	chainKey[0] = fill
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealSenderKeyDistribution(
		common.RoomKeyAADFields {
			serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
			roomID = payload.roomId,
			epoch = payload.epoch,
			senderUserID = device.userID,
			chainID = payload.chainId,
			binding = {logHash = payload.logHash, chainDeviceKey = payload.deviceKey},
		},
		0,
		chainKey,
		recipients,
		device.signing,
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the chain to seal, got %v", err))
	payload.envelope = buffer[:n]
	return payload
}

// A large envelope of a chain is stored once every wrap is there, whatever the order they come in,
// and what is wrong with an upload ends it.
@(test)
testRoomKeysComeInParts :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	bob := test.devices[2]

	expectStored :: proc(
		test: ^RoomDevicesTest,
		what: string,
		payload: common.ClientRoomKeyEnvelopePayload,
	) {
		roomDevicesTestExpectPeers(test, what, .ServerProtocolError)
		query := routerPollDatabaseQuery(&test.h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabaseStoreRoomKeyEnvelopeRequest)
		core, _, _ := roomDevicesTestSplit(payload.envelope)
		assert(
			ok &&
			string(request.envelope) == string(payload.envelope) &&
			request.coreLength == len(core) &&
			request.senderId == 42 &&
			request.forwarderId == 0 &&
			request.chainId == payload.chainId &&
			request.epoch == payload.epoch &&
			request.logHash == payload.logHash &&
			request.deviceKey == payload.deviceKey &&
			request.sessionDeviceKey == test.devices[0].device &&
			request.signer == payload.signer,
			fmt.tprintf("%s: expected the whole envelope stored as it was sealed", what),
		)
		MainRouterState_handleDatabaseResult(
			&test.h.pm,
			&test.h.state,
			query.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseStoreRoomKeyEnvelopeResult{outcome = .AlreadyHeld},
			},
		)
	}
	begin :: proc(
		test: ^RoomDevicesTest,
		payload: common.ClientRoomKeyEnvelopePayload,
	) -> (
		wraps: []u8,
	) {
		first := payload
		first.envelope, first.leafHashes, wraps = roomDevicesTestSplit(payload.envelope)
		roomDevicesTestSend(test, 1, .ClientRoomKeyEnvelope, first)
		return
	}
	invalid := common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE

	// Three packets, the last one first and the first one twice.
	chain := roomDevicesTestChain(&test, 1, 1, roomDevicesTestRecipients(59, bob))
	wraps := begin(&test, chain)
	roomDevicesTestSendWraps(&test, 1, wraps, 56, 60)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	routerTestExpectNoDatabaseQuery(&test.h, "expected nothing stored before every wrap is there")
	roomDevicesTestSendWraps(&test, 1, wraps, 28, 56)
	expectStored(&test, "in parts", chain)
	// Nobody waits for these any more.
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	roomDevicesTestExpectPeers(&test, "after the last wrap", .ServerProtocolError)

	// What one packet can carry comes whole, and more must not hold up everything behind it.
	most := roomDevicesTestChain(&test, 1, 2, roomDevicesTestRecipients(27, bob))
	roomDevicesTestSend(&test, 1, .ClientRoomKeyEnvelope, most)
	expectStored(&test, "28 wraps", most)
	tooLarge := roomDevicesTestChain(&test, 1, 3, roomDevicesTestRecipients(28, bob))
	roomDevicesTestSend(&test, 1, .ClientRoomKeyEnvelope, tooLarge)
	roomDevicesTestExpectError(&test, "29 wraps in one packet", 1, invalid)

	// A wrap that is not where the core has it ends the upload, and the rest is dropped silently.
	begin(&test, chain)
	size := common.ENVELOPE_V3_WRAP_SIZE
	roomDevicesTestSend(
		&test,
		1,
		.ClientEnvelopeWraps,
		common.ClientEnvelopeWrapsPayload{position = 1, wraps = wraps[:size]},
	)
	roomDevicesTestExpectError(&test, "a wrap in another place", 1, invalid)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	roomDevicesTestExpectPeers(&test, "wraps after a refusal", .ServerProtocolError)

	// Half a wrap, and more than the envelope has.
	begin(&test, chain)
	roomDevicesTestSend(
		&test,
		1,
		.ClientEnvelopeWraps,
		common.ClientEnvelopeWrapsPayload{wraps = wraps[:size / 2]},
	)
	roomDevicesTestExpectError(&test, "half a wrap", 1, invalid)
	begin(&test, chain)
	roomDevicesTestSend(
		&test,
		1,
		.ClientEnvelopeWraps,
		common.ClientEnvelopeWrapsPayload{position = 59, wraps = wraps[58 * size:60 * size]},
	)
	roomDevicesTestExpectError(&test, "wraps past the end", 1, invalid)

	// A new first packet ends the upload before it, also when it is refused.
	begin(&test, chain)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	other := roomDevicesTestChain(&test, 1, 4, roomDevicesTestRecipients(39, bob))
	otherWraps := begin(&test, other)
	roomDevicesTestSendWraps(&test, 1, otherWraps, 0, 28)
	roomDevicesTestSendWraps(&test, 1, otherWraps, 28, 40)
	expectStored(&test, "the later upload", other)
	begin(&test, chain)
	forged := other
	forged.epoch += 1
	begin(&test, forged)
	roomDevicesTestExpectError(&test, "a first packet with a bad signature", 1, invalid)
	assert(
		test.h.state.peerSessions[1].upload.kind == .None,
		"expected the upload before a refused one over",
	)
	forward := chain
	forward.senderId = 44
	begin(&test, forward)
	roomDevicesTestExpectError(&test, "a forward in parts", 1, invalid)
	wrongHashes := chain
	wrongHashes.envelope, wrongHashes.leafHashes, _ = roomDevicesTestSplit(chain.envelope)
	wrongHashes.leafHashes[5] ~= 1
	roomDevicesTestSend(&test, 1, .ClientRoomKeyEnvelope, wrongHashes)
	roomDevicesTestExpectError(&test, "leaf hashes that are not signed", 1, invalid)

	// Uploads belong to their session, one that stands still ends, and one goes with its session.
	begin(&test, chain)
	roomDevicesTestSendWraps(&test, 2, wraps, 0, 28)
	phone := &test.h.state.peerSessions[1]
	upload := &phone.upload
	MainRouterState_expireEnvelopeUploads(&test.h.state, time.tick_add(upload.lastAt, 29e9))
	assert(
		upload.kind == .RoomKey && upload.parts.missing == 60,
		"expected the phone's upload to wait for its own wraps",
	)
	MainRouterState_expireEnvelopeUploads(&test.h.state, time.tick_add(upload.lastAt, 30e9))
	assert(upload.kind == .None, "expected an upload that stands still dropped")
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	begin(&test, chain)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	MainRouterState_handlePeerDisconnected(&test.h.pm, &test.h.state, 1)
	routerTestExpectNoDatabaseQuery(&test.h, "expected nothing stored of any of these")
}

// A stored envelope goes to the devices that the database names, each with the wrap for its own
// key. Another device of the same account gets that device's wrap neither instead nor as well.
@(test)
testRoomKeyGoesToEachDeviceWithItsOwnWrap :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	recipients := roomDevicesTestRecipients(0, ..test.devices[:4])
	payload := roomDevicesTestChain(&test, 1, 1, recipients)
	roomDevicesTestSend(&test, 1, .ClientRoomKeyEnvelope, payload)
	query := routerPollDatabaseQuery(&test.h)
	defer IPC__database_query_request_deinit(query.request)
	core, _, wraps := roomDevicesTestSplit(payload.envelope)
	// All of alice's and bob's devices but bob's desk, which has the chain already.
	stored := common.DatabaseStoreRoomKeyEnvelopeResult {
		outcome = .Stored,
		stored = {
			id = 5,
			roomId = payload.roomId,
			epoch = payload.epoch,
			senderId = 42,
			chainId = payload.chainId,
			envelope = slice.clone(core),
		},
		wraps = slice.clone(wraps),
	}
	positions: [3]int
	for position in 0 ..< 4 {
		keyID := common.envelopeV3WrapKeyID(common.envelopeV3Wrap(wraps, position))
		for device, index in test.devices[:3] {
			if device.keys.keyID == keyID {
				positions[index] = position
				append(
					&stored.recipients,
					common.EnvelopeRecipientDevice{device.userID, device.device, position},
				)
			}
		}
	}
	assert(len(stored.recipients) == 3, "expected a wrap for each of the devices")
	MainRouterState_handleDatabaseResult(
		&test.h.pm,
		&test.h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = stored},
	)
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	peers := roomDevicesTestPeers(drain, .ServerRoomKeyEnvelope)
	assert(
		slice.equal(peers, []u32{1, 2, 3}) && len(drain.packets) == 3,
		fmt.tprintf("expected one envelope for each of three devices, got them for %v", peers),
	)
	for position, index in positions {
		got := routerAdminTestDecode(
			&drain,
			u32(index + 1),
			.ServerRoomKeyEnvelope,
			common.ServerRoomKeyEnvelopePayload,
		)
		defer common.ServerRoomKeyEnvelopePayload_deinit(&got)
		assert(
			int(got.envelope.wrapPosition) == position &&
			string(got.envelope.wrap) == string(common.envelopeV3Wrap(wraps, position)),
			fmt.tprintf("expected peer %d to get the wrap for its own key", index + 1),
		)
	}
}

roomDevicesTestJoin :: proc(test: ^RoomDevicesTest, peerID: u32) {
	routerVoiceTestSendJoin(&test.h, &test.clients[peerID - 1], ROOM_DEVICES_TEST_ROOM)
	query := routerPollDatabaseQuery(&test.h)
	defer IPC__database_query_request_deinit(query.request)
	userIDs := make([dynamic]int)
	append(&userIDs, 42, 43, 44)
	MainRouterState_handleDatabaseResult(
		&test.h.pm,
		&test.h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomMemberListResult {
				userIDs = userIDs,
				roomFound = true,
				roomType = .ChatAndVoice,
				encrypted = true,
				logHead = serverTestLogHead(ROOM_DEVICES_TEST_EPOCH),
				permissions = common.ROOM_PERMISSIONS_DEFAULT,
			},
		},
	)
}

roomDevicesTestVoiceKey :: proc(
	test: ^RoomDevicesTest,
	peerID: u32,
	generation: u32,
	recipients: []common.EnvelopeRecipient,
) -> (
	payload: common.ClientVoiceKeyPayload,
	fields: common.VoiceKeyAADFields,
) {
	device := test.devices[peerID - 1]
	payload = common.ClientVoiceKeyPayload {
		roomId         = ROOM_DEVICES_TEST_ROOM,
		epoch          = ROOM_DEVICES_TEST_EPOCH,
		voiceSessionId = {0 = 7},
		generation     = generation,
		createdAt      = 1_763_078_400,
		logHash        = serverTestLogHash(ROOM_DEVICES_TEST_EPOCH),
		signer         = common.MessageSigningKey_signer(device.signing),
	}
	fields = common.VoiceKeyAADFields {
		serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
		roomID                  = payload.roomId,
		epoch                   = payload.epoch,
		senderUserID            = device.userID,
		voiceSessionID          = payload.voiceSessionId,
		generation              = generation,
		createdAtUnix           = payload.createdAt,
		logHash                 = payload.logHash,
	}
	voiceKey: common.VoiceKey
	voiceKey[0] = u8(generation)
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealVoiceKey(fields, voiceKey, recipients, device.signing, buffer)
	assert(err == .None, fmt.tprintf("expected the voice key to seal, got %v", err))
	payload.envelope = buffer[:n]
	return
}

// The voice key that drain has for peerID opens with its device's keys, or err says why not.
roomDevicesTestOpenVoiceKey :: proc(
	test: ^RoomDevicesTest,
	what: string,
	drain: ^RouterVoiceTestDrain,
	peerID: u32,
	fields: common.VoiceKeyAADFields,
	expected := common.E2EEError.None,
) {
	payload := routerAdminTestDecode(drain, peerID, .ServerVoiceKey, common.ServerVoiceKeyPayload)
	defer common.ServerVoiceKeyPayload_deinit(&payload)
	speaker, own := test.devices[0], test.devices[peerID - 1]
	signer, ok := common.messageSignerKeyOfDevice(
		payload.signer,
		speaker.signing.accountKey,
		speaker.device,
	)
	assert(ok && payload.logHash == fields.logHash, "expected the speaker's device and the log")
	voiceKey, err := common.openVoiceKey(
		payload.envelope,
		fields,
		signer,
		own.userID,
		own.keys.encryption,
		{payload.wrap, int(payload.wrapPosition), payload.wrapPath},
		own.keys.kemDecapsulation,
	)
	assert(
		err == expected && (err != .None || voiceKey[0] == u8(fields.generation)),
		fmt.tprintf("%s: expected %v from peer %d's wrap, got %v", what, expected, peerID, err),
	)
}

// A large voice key reaches each device in the call with its own wrap as soon as that is there, and
// whoever joins later gets it from the router.
@(test)
testVoiceKeysComeInParts :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	bobPhone, bobDesk, carol := test.devices[2], test.devices[3], test.devices[4]
	roomDevicesTestJoin(&test, 1)
	roomDevicesTestJoin(&test, 4)
	roomDevicesTestForget(&test)

	// The wraps are ordered by account: bob's two, then carol's, then those of who is away.
	recipients := roomDevicesTestRecipients(57, bobPhone, bobDesk, carol)
	payload, fields := roomDevicesTestVoiceKey(&test, 1, 1, recipients)
	first := payload
	wraps: []u8
	first.envelope, first.leafHashes, wraps = roomDevicesTestSplit(payload.envelope)
	roomDevicesTestSend(&test, 1, .ClientVoiceKey, first)
	roomDevicesTestSendWraps(&test, 1, wraps, 28, 56)
	roomDevicesTestExpectPeers(&test, "before bob's wrap", .ServerVoiceKey)

	// Only bob's desk is in the call. A packet that comes twice is passed on once.
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 2)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 2)
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	assert(
		slice.equal(roomDevicesTestPeers(drain, .ServerVoiceKey), []u32{4}) &&
		len(drain.packets) == 1,
		"expected the key for bob's desk once",
	)
	roomDevicesTestOpenVoiceKey(&test, "as it comes", &drain, 4, fields)
	RouterVoiceTestDrain_deinit(&drain)

	// carol joins while her wrap is on its way, and gets the key when it comes.
	roomDevicesTestJoin(&test, 5)
	drain = routerVoiceTestDrain(&test.h, test.clients[:])
	assert(
		len(roomDevicesTestPeers(drain, .ServerVoiceKey)) == 0,
		"expected no key without a wrap while more are to come",
	)
	RouterVoiceTestDrain_deinit(&drain)
	roomDevicesTestSendWraps(&test, 1, wraps, 2, 28)
	drain = routerVoiceTestDrain(&test.h, test.clients[:])
	assert(
		slice.equal(roomDevicesTestPeers(drain, .ServerVoiceKey), []u32{5}),
		"expected the key for carol with her wrap",
	)
	roomDevicesTestOpenVoiceKey(&test, "after joining", &drain, 5, fields)
	RouterVoiceTestDrain_deinit(&drain)
	roomDevicesTestSendWraps(&test, 1, wraps, 56, 60)
	roomDevicesTestExpectPeers(&test, "the last wraps", .ServerVoiceKey)
	assert(
		test.h.state.peerSessions[1].upload.kind == .None,
		"expected the upload over with its last wrap",
	)

	// bob moves the call to his phone, which has a wrap of its own among those kept.
	roomDevicesTestJoin(&test, 3)
	drain = routerVoiceTestDrain(&test.h, test.clients[:])
	roomDevicesTestOpenVoiceKey(&test, "bob's phone", &drain, 3, fields)
	RouterVoiceTestDrain_deinit(&drain)

	// Its key changed since: the wrap for one that it says it holds, and without that any of bob's.
	session := &test.h.state.peerSessions[3]
	session.encryptionKeyID = {0 = 1}
	session.heldKeys[0], session.heldKeyCount = bobPhone.keys.keyID, 1
	MainRouterState_voiceSendStoredKeys(&test.h.pm, &test.h.state, ROOM_DEVICES_TEST_ROOM, 3)
	drain = routerVoiceTestDrain(&test.h, test.clients[:])
	roomDevicesTestOpenVoiceKey(&test, "a held key", &drain, 3, fields)
	RouterVoiceTestDrain_deinit(&drain)
	test.devices[2].keys = serverTestKeys()
	session.heldKeyCount = 0
	MainRouterState_voiceSendStoredKeys(&test.h.pm, &test.h.state, ROOM_DEVICES_TEST_ROOM, 3)
	drain = routerVoiceTestDrain(&test.h, test.clients[:])
	roomDevicesTestOpenVoiceKey(
		&test,
		"no key that it has",
		&drain,
		3,
		fields,
		.UnknownWrapKey,
	)
	RouterVoiceTestDrain_deinit(&drain)

	// Wraps for the speaker's own account are refused, whole or in parts.
	own := roomDevicesTestRecipients(0, test.devices[1])
	forged, _ := roomDevicesTestVoiceKey(&test, 1, 2, roomDevicesTestRecipients(1))
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	ownFields := fields
	ownFields.generation = 2
	aad: common.E2EEAADBuffer
	n, err := common.sealEnvelopeV3(
		.VoiceKey,
		common.writeVoiceKeyAAD(ownFields, &aad),
		[]u8{1, 2, 3},
		own,
		test.devices[0].signing,
		buffer,
	)
	assert(err == .None, "expected the envelope sealed")
	forged.envelope, forged.leafHashes, wraps = roomDevicesTestSplit(buffer[:n])
	roomDevicesTestSend(&test, 1, .ClientVoiceKey, forged)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 1)
	roomDevicesTestExpectError(
		&test,
		"a wrap for the speaker's desk",
		1,
		common.VOICE_KEY_INVALID_MESSAGE,
	)

	// A speaker who leaves takes the key along; what is left of its upload is dropped.
	next, _ := roomDevicesTestVoiceKey(&test, 1, 3, recipients)
	first = next
	first.envelope, first.leafHashes, wraps = roomDevicesTestSplit(next.envelope)
	roomDevicesTestSend(&test, 1, .ClientVoiceKey, first)
	routerVoiceTestLeave(&test.h, &test.clients[0])
	roomDevicesTestForget(&test)
	roomDevicesTestSendWraps(&test, 1, wraps, 0, 28)
	roomDevicesTestExpectPeers(&test, "after the speaker left", .ServerVoiceKey)
}

// The router keeps so many wraps and no more: those of devices that are not signed in go first,
// then those of devices that are not in the call.
@(test)
testVoiceKeyWrapsAreDropped :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	bobPhone, bobDesk, carol := test.devices[2], test.devices[3], test.devices[4]
	roomDevicesTestJoin(&test, 1)
	roomDevicesTestJoin(&test, 4)
	roomDevicesTestForget(&test)
	payload, fields := roomDevicesTestVoiceKey(
		&test,
		1,
		1,
		roomDevicesTestRecipients(17, bobPhone, bobDesk, carol),
	)
	roomDevicesTestSend(&test, 1, .ClientVoiceKey, payload)
	roomDevicesTestForget(&test)

	state := &test.h.state
	owners :: proc(state: ^MainRouterState) -> [4]int {
		counts: [4]int // bob's, carol's, of who is away, and all
		for wrap in state.voiceRooms[ROOM_DEVICES_TEST_ROOM].keys[0].wraps {
			counts[wrap.userID == 43 ? 0 : wrap.userID == 44 ? 1 : 2] += 1
			counts[3] += 1
		}
		return counts
	}
	assert(MainRouterState_voiceMakeRoomForWraps(state, 5, 25), "expected room for five more")
	assert(owners(state) == {2, 1, 17, 20}, "expected every wrap kept while there is room")
	assert(MainRouterState_voiceMakeRoomForWraps(state, 5, 24), "expected room made for five")
	assert(owners(state) == {2, 1, 0, 3}, "expected the wraps of who is not signed in dropped")
	// Not again within a second.
	assert(!MainRouterState_voiceMakeRoomForWraps(state, 1, 3), "expected no room within a second")
	assert(owners(state) == {2, 1, 0, 3}, "expected nothing dropped within a second")
	state.voiceWrapsDroppedAt = {}
	assert(MainRouterState_voiceMakeRoomForWraps(state, 1, 3), "expected room made for one")
	assert(owners(state) == {1, 0, 0, 1}, "expected only bob's desk's wrap, which is in the call")
	state.voiceWrapsDroppedAt = {}
	assert(!MainRouterState_voiceMakeRoomForWraps(state, 1, 1), "expected no room in the call")
	assert(owners(state)[3] == 1, "expected the wraps of the call kept")

	// carol joins and hears of the key without a wrap, so that she asks the speaker for one.
	roomDevicesTestJoin(&test, 5)
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	roomDevicesTestOpenVoiceKey(&test, "dropped", &drain, 5, fields, .NoWrapForRecipient)
}

// A stored bundle, also one that was there before, is the key of every session of its device and of
// no other.
@(test)
testBundleNamesTheKeyOfItsDevicesSessions :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	again := roomDevicesTestConnect(&test, test.devices[0])
	for _, &session in test.h.state.peerSessions {
		session.encryptionKeyID = {}
	}
	keys := test.devices[0].keys
	published := common.DatabasePublishEncryptionKeyResult {
		bundle = {
			userId = 42,
			deviceTag = common.deviceTag(test.devices[0].device),
			encryptionPublicKey = keys.encryption.publicKey,
			kemPublicKey = keys.kemPublicKey,
		},
	}
	refused := published
	refused.refusal = .Older
	MainRouterState_noteEncryptionKey(&test.h.state, refused)
	MainRouterState_noteEncryptionKey(&test.h.state, {})
	for peerID, session in test.h.state.peerSessions {
		assert(session.encryptionKeyID == {}, fmt.tprintf("expected no key for peer %d", peerID))
	}
	MainRouterState_noteEncryptionKey(&test.h.state, published)
	for peerID, session in test.h.state.peerSessions {
		expected := peerID == 1 || peerID == again ? keys.keyID : common.EncryptionKeyID{}
		got := session.encryptionKeyID
		assert(got == expected, fmt.tprintf("peer %d: expected %v, got %v", peerID, expected, got))
	}
}

// size bytes that are no entry of a member log.
roomDevicesTestBytes :: proc(fill: u8, size := 210) -> []u8 {
	bytes := make([]u8, size)
	slice.fill(bytes, fill)
	return bytes
}

roomDevicesTestAppend :: proc(test: ^RoomDevicesTest, peerID: u32) -> u64 {
	entry := roomDevicesTestBytes(1)
	defer delete(entry)
	roomDevicesTestSend(
		test,
		peerID,
		.ClientAppendRoomLog,
		common.ClientAppendRoomLogPayload{roomId = ROOM_DEVICES_TEST_ROOM, entry = entry},
	)
	query := routerPollDatabaseQuery(&test.h)
	defer IPC__database_query_request_deinit(query.request)
	request, ok := query.request.(common.DatabaseAppendRoomLogRequest)
	assert(
		ok && request.deviceKey == test.devices[peerID - 1].device,
		"expected the append with the session's device",
	)
	return u64(query.request_id)
}

// What the server wrote while it answered an append reaches the members also when the append is
// refused or whoever asked is gone: they may be waiting for it. Whoever is refused gets it only as
// a member or manager: it names a member and their devices.
@(test)
testMemberLogUpdatesReachTheMembersWithoutTheRequester :: proc(t: ^testing.T) {
	routerTestLock(t)
	for refused in ([?]bool{false, true}) {
		for gone in ([?]bool{false, true}) {
			test: RoomDevicesTest
			roomDevicesTestInit(&test)
			defer roomDevicesTestDeinit(&test)
			what := fmt.tprintf("refused %v, gone %v", refused, gone)
			requestID := roomDevicesTestAppend(&test, 5)
			if gone {
				MainRouterState_handlePeerDisconnected(&test.h.pm, &test.h.state, 5)
				roomDevicesTestForget(&test)
			}
			MainRouterState_handleDatabaseResult(
				&test.h.pm,
				&test.h.state,
				auto_cast requestID,
				common.DatabaseQueryResponse {
					success = true,
					result = common.DatabaseAppendRoomLogResult {
						outcome = refused ? .Conflict : .Applied,
						action = .Add,
						update = routerRoomLogTestUpdate(
							ROOM_DEVICES_TEST_ROOM,
							3,
							{42, 43},
							{},
							roomDevicesTestBytes(2),
							roomDevicesTestBytes(3),
						),
						version = 5,
					},
				},
			)
			drain := routerVoiceTestDrain(&test.h, test.clients[:])
			defer RouterVoiceTestDrain_deinit(&drain)
			peers := roomDevicesTestPeers(drain, .ServerRoomLog)
			expected := refused || gone ? []u32{1, 2, 3, 4} : []u32{1, 2, 3, 4, 5}
			assert(
				slice.equal(peers, expected),
				fmt.tprintf("%s: expected the log for %v, got %v", what, expected, peers),
			)
			errors := roomDevicesTestPeers(drain, .ServerProtocolError)
			wanted := refused && !gone ? []u32{5} : []u32{}
			assert(
				slice.equal(errors, wanted),
				fmt.tprintf("%s: expected refusals for %v, got %v", what, wanted, errors),
			)
			assert(
				test.h.state.roomLogHeads[ROOM_DEVICES_TEST_ROOM].version == 5,
				"expected voice keys to need the new head",
			)
		}
	}
}

// An update that is too large for a page ends early and says so; the head is the log's all the
// same.
@(test)
testMemberLogUpdateEndsWithAPage :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	half := common.ROOM_LOG_PAGE_BYTES / 2 + 1
	last := roomDevicesTestBytes(4, half)
	head := common.hashRoomLogEntry(last)
	update := routerRoomLogTestUpdate(
		ROOM_DEVICES_TEST_ROOM,
		3,
		{42},
		{},
		roomDevicesTestBytes(2, half),
		roomDevicesTestBytes(3, half),
		last,
	)
	defer common.RoomLogUpdate_deinit(&update)
	MainRouterState_sendRoomLogUpdate(&test.h.pm, &test.h.state, update)
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	log := routerAdminTestDecode(&drain, 1, .ServerRoomLog, common.ServerRoomLogPayload)
	defer common.ServerRoomLogPayload_deinit(&log)
	assert(
		len(log.entries) == 2 && log.afterVersion == 3 && log.headVersion == 6 && log.hasMore,
		fmt.tprintf(
			"expected two entries, the head 6 and more to fetch, got %d, %d, %v",
			len(log.entries),
			log.headVersion,
			log.hasMore,
		),
	)
	assert(
		test.h.state.roomLogHeads[ROOM_DEVICES_TEST_ROOM] == {version = 6, hash = head},
		"expected voice keys to need the last entry",
	)
}

// After a lost database connection the router finds device lists whose answers were lost with it:
// sessions of removed devices end, and everybody hears of the account.
@(test)
testRepairDevicesAfterALostConnection :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RoomDevicesTest
	roomDevicesTestInit(&test)
	defer roomDevicesTestDeinit(&test)
	state := &test.h.state

	expectRequest :: proc(test: ^RoomDevicesTest, withinSeconds: int) -> u64 {
		query := routerPollDatabaseQuery(&test.h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabaseRepairDevicesRequest)
		assert(
			ok &&
			request.serverIdentityPublicKey == test.h.state.serverIdentityPublicKey &&
			request.changedWithinSeconds >= withinSeconds &&
			request.changedWithinSeconds <= withinSeconds + 60,
			fmt.tprintf("expected the lists of %d seconds, got %v", withinSeconds, request),
		)
		return u64(query.request_id)
	}
	answer :: proc(
		test: ^RoomDevicesTest,
		requestID: u64,
		result: common.DatabaseRepairDevicesResult,
	) {
		MainRouterState_handleDatabaseResult(
			&test.h.pm,
			&test.h.state,
			auto_cast requestID,
			common.DatabaseQueryResponse{success = true, result = result},
		)
	}

	// At a start no answer can be lost: only the logs are looked at.
	MainRouterState_repairDevices(&test.h.pm, state)
	answer(&test, expectRequest(&test, 0), {})
	roomDevicesTestExpectPeers(&test, "a start with nothing to do", .ServerRoomLog)

	state.databaseLostAt = time.tick_add(time.tick_now(), -100 * time.Second)
	MainRouterState_repairDevices(&test.h.pm, state)
	requestID := expectRequest(&test, DEVICES_LOST_ANSWER_SECONDS + 100)
	// The database fails on the way: what it wrote goes out, and the rest is asked for again.
	partial: common.DatabaseRepairDevicesResult
	partial.incomplete = true
	append(
		&partial.roomUpdates,
		routerRoomLogTestUpdate(ROOM_DEVICES_TEST_ROOM, 3, {42, 43}, {}, roomDevicesTestBytes(2)),
	)
	answer(&test, requestID, partial)
	roomDevicesTestExpectPeers(&test, "a pass that failed", .ServerRoomLog, 1, 2, 3, 4)
	assert(state.databaseLostAt != {}, "expected the outage remembered until a pass worked")

	// alice removed her desk while the answer was lost.
	created := DEVICES_TEST_CREATED
	change := common.DatabaseDevicesChange {
		stored     = true,
		userId     = 42,
		accountKey = test.devices[0].signing.accountKey,
	}
	append(
		&change.devices,
		common.DeviceEntry{test.devices[0].device, created, 0},
		common.DeviceEntry{test.devices[1].device, created, created + 5},
	)
	append(&change.lists, slice.clone([]u8{1, 2, 3}))
	whole: common.DatabaseRepairDevicesResult
	append(&whole.changes, change)
	MainRouterState_repairDevices(&test.h.pm, state)
	answer(&test, expectRequest(&test, DEVICES_LOST_ANSWER_SECONDS + 100), whole)
	drain := routerVoiceTestDrain(&test.h, test.clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	refusal := routerAdminTestDecode(
		&drain,
		2,
		.ServerDeviceRefused,
		common.ServerDeviceRefusedPayload,
	)
	defer common.ServerDeviceRefusedPayload_deinit(&refusal)
	assert(
		refusal.refusal == .Removed && slice.equal(drain.disconnects[:], []u32{2}),
		fmt.tprintf("expected only alice's desk gone, got %v", drain.disconnects),
	)
	told := roomDevicesTestPeers(drain, .ServerUserDevicesChanged)
	assert(
		slice.equal(told, []u32{1, 3, 4, 5}),
		fmt.tprintf("expected everybody else told of alice's devices, got %v", told),
	)
	assert(state.databaseLostAt == {}, "expected the outage over")
}
