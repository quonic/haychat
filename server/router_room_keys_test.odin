package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// Router tests for sender chains in encrypted rooms (protocol 19, router_room_keys.odin and the
// sealed path of MainRouterState_handleClientChatMessage) with stubbed database results; the
// statements run against PostgreSQL in database_room_keys_test.odin. alice is user 42 (peer
// 1), bob 43 (peer 2) and carol 44 (peer 3), each with a real identity key.

@(private = "file")
RouterRoomKeysTest :: struct {
	h:          RouterTestHarness,
	keys:       [3]common.IdentityPrivateKeyBytes,
	transports: [3]common.TransportState,
	peers:      [3]RouterTestPeer,
}

@(private = "file")
routerRoomKeysTestInit :: proc(test: ^RouterRoomKeysTest) {
	test.h = routerTestHarness_init()
	for index in 0 ..< 3 {
		peerID := u32(index + 1)
		test.h.state.connectedPeers[peerID] = true
	}
	for index in 0 ..< 3 {
		peerID := u32(index + 1)
		test.transports[index] = routerCompleteHandshake(
			&test.h,
			peerID,
			42 + index,
			identityPrivateKeyOut = &test.keys[index],
		)
		test.peers[index] = RouterTestPeer{peerID, &test.transports[index]}
		// Every earlier session hears that this one came online.
		for _ in 0 ..< index {
			routerTestSkipPresence(&test.h, test.peers[:index + 1])
		}
	}
	routerTestExpectNoNetworkMessage(&test.h, "expected only presence notices so far")
}

@(private = "file")
routerRoomKeysTestDeinit :: proc(test: ^RouterRoomKeysTest) {
	routerTestHarness_deinit(&test.h)
}

@(private = "file")
routerRoomKeysTestFill :: proc(fill: u8) -> (id: [16]u8) {
	for index in 0 ..< len(id) {
		id[index] = fill + u8(index)
	}
	return
}

// A sealed room message by senderKey for (room, senderID); the caller frees it.
@(private = "file")
routerRoomKeysTestMessage :: proc(
	test: ^RouterRoomKeysTest,
	senderKey: common.IdentityPrivateKeyBytes,
	roomID, senderID: int,
	clientMessageID: common.ClientMessageID,
	header: common.RoomMessageHeader,
	version := common.SEALED_ROOM_MESSAGE_VERSION,
) -> []u8 {
	messageKey: common.MessageKey
	messageKey[0] = 1
	plaintext: [64]u8
	n, ok := common.encodeSealedDirectMessagePlaintext("hello", plaintext[:])
	assert(ok, "expected the plaintext to encode")
	buffer: [common.SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	seal := common.sealRoomMessage
	if version == common.SEALED_ROOM_MESSAGE_V1_VERSION {
		seal = common.sealRoomMessageV1
	}
	size, err := seal(
		common.RoomMessageContext {
			serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
			roomID = roomID,
			senderUserID = senderID,
			clientMessageID = clientMessageID,
		},
		header,
		messageKey,
		plaintext[:n],
		serverTestSigningKey(senderKey),
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	sealed := make([]u8, size)
	copy(sealed, buffer[:size])
	return sealed
}

// What an envelope of a chain names: the log's entry at the epoch, and the device whose chain it
// is.
@(private = "file")
routerRoomKeysTestBinding :: proc(
	epoch: int,
	chainKey: common.IdentityPrivateKeyBytes,
) -> common.RoomKeyBinding {
	return {
		logHash        = serverTestLogHash(epoch),
		chainDeviceKey = common.DevicePublicKeyBytes(serverTestSigningKey(chainKey).accountKey),
	}
}

// The payload of an envelope sealed by the device with signingKey, of the chain of the one with
// chainKey, or of its own.
@(private = "file")
routerRoomKeysTestPayload :: proc(
	roomID, epoch: int,
	chainID: common.ChainID,
	envelope: []u8,
	signingKey: common.IdentityPrivateKeyBytes,
	chainKey: Maybe(common.IdentityPrivateKeyBytes) = nil,
	senderID := 0,
) -> common.ClientRoomKeyEnvelopePayload {
	binding := routerRoomKeysTestBinding(epoch, chainKey.? or_else signingKey)
	return {
		roomId    = roomID,
		epoch     = epoch,
		chainId   = chainID,
		envelope  = envelope,
		senderId  = senderID,
		logHash   = binding.logHash,
		deviceKey = binding.chainDeviceKey,
		signer    = serverTestSigner(signingKey),
	}
}

// A SenderKey envelope by senderKey for (room, epoch, senderID, chain) with wraps for
// recipients; the caller frees it.
@(private = "file")
routerRoomKeysTestEnvelope :: proc(
	test: ^RouterRoomKeysTest,
	senderKey: common.IdentityPrivateKeyBytes,
	roomID, epoch, senderID: int,
	chainID: common.ChainID,
	recipients: []int,
	kind := common.EnvelopeKind.SenderKey,
) -> []u8 {
	wraps := make([]common.EnvelopeRecipient, len(recipients))
	defer delete(wraps)
	for userID, index in recipients {
		keyPair, ok := common.generateEncryptionKeyPair()
		assert(ok, "expected a recipient key")
		wraps[index] = {userID, keyPair.publicKey, serverTestKEMKey()}
	}
	fields := common.RoomKeyAADFields {
		serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
		roomID                  = roomID,
		epoch                   = epoch,
		senderUserID            = senderID,
		chainID                 = chainID,
		binding                 = routerRoomKeysTestBinding(epoch, senderKey),
	}
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n: int
	err: common.E2EEError
	signingKey := serverTestSigningKey(senderKey)
	if kind == .SenderKey {
		chainKey: common.ChainKey
		chainKey[0] = 9
		n, err = common.sealSenderKeyDistribution(fields, 0, chainKey, wraps, signingKey, buffer[:])
	} else {
		aadBuffer: common.E2EEAADBuffer
		aad := common.writeRoomKeyAAD(fields, &aadBuffer)
		plaintext := [4]u8{1, 2, 3, 4}
		n, err = common.sealEnvelopeV3(kind, aad, plaintext[:], wraps, signingKey, buffer[:])
	}
	assert(err == .None, fmt.tprintf("expected the envelope to seal, got %v", err))
	envelope := make([]u8, n)
	copy(envelope, buffer[:n])
	return envelope
}

// A SenderKey envelope of a version before protocol 49, validly signed, as no client seals it any
// more; the caller frees it.
@(private = "file")
routerRoomKeysTestOldEnvelope :: proc(
	test: ^RouterRoomKeysTest,
	senderKey: common.IdentityPrivateKeyBytes,
	roomID, epoch, senderID: int,
	chainID: common.ChainID,
	recipients: []int,
	version: u8,
) -> []u8 {
	wraps := make([]common.EnvelopeRecipient, len(recipients))
	defer delete(wraps)
	for userID, index in recipients {
		keyPair, ok := common.generateEncryptionKeyPair()
		assert(ok, "expected a recipient key")
		wraps[index] = {userID, keyPair.publicKey, serverTestKEMKey()}
	}
	aad := common.makeRoomKeyAAD(
		common.RoomKeyAADFields {
			serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
			roomID = roomID,
			epoch = epoch,
			senderUserID = senderID,
			chainID = chainID,
		},
	)
	plaintext: [common.SENDER_KEY_DISTRIBUTION_SIZE]u8
	_, encodeErr := common.encodeSenderKeyDistribution(
		{roomID = roomID, epoch = epoch, chainID = chainID},
		plaintext[:],
	)
	assert(encodeErr == .None, "expected the distribution to encode")
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n: int
	err: common.E2EEError
	if version == common.SEALED_ENVELOPE_VERSION {
		n, err = common.sealEnvelope(.SenderKey, aad[:], plaintext[:], wraps, senderKey, buffer)
	} else {
		n, err = common.sealEnvelopeV2(.SenderKey, aad[:], plaintext[:], wraps, senderKey, buffer)
	}
	assert(err == .None, fmt.tprintf("expected the old envelope to seal, got %v", err))
	envelope := make([]u8, n)
	copy(envelope, buffer[:n])
	return envelope
}

@(test)
testRoomChainsRouterSealedMessageIsCheckedAndFannedOutByteForByte :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RouterRoomKeysTest
	routerRoomKeysTestInit(&test)
	defer routerRoomKeysTestDeinit(&test)
	h := &test.h

	clientMessageID := common.ClientMessageID(routerRoomKeysTestFill(7))
	chainID := common.ChainID(routerRoomKeysTestFill(30))
	header := common.RoomMessageHeader {
		epoch   = 3,
		chainID = chainID,
		index   = 5,
	}
	sealed := routerRoomKeysTestMessage(&test, test.keys[0], 9, 42, clientMessageID, header)
	defer delete(sealed)
	signer := serverTestSigner(test.keys[0])
	routerTestSendSealed(
		h,
		&test.transports[0],
		1,
		.ClientChatMessage,
		common.ClientChatMessagePayload {
			roomId = 9,
			clientMessageId = clientMessageID,
			sealed = sealed,
			signer = signer,
		},
	)
	query := routerPollDatabaseQuery(h)
	request, requestOK := query.request.(common.DatabasePostRoomChatMessageRequest)
	assert(
		requestOK &&
		request.roomId == 9 &&
		request.senderId == 42 &&
		request.content == "" &&
		string(request.sealed) == string(sealed) &&
		request.clientMessageId == clientMessageID &&
		request.epoch == 3 &&
		request.chainId == chainID &&
		request.chainIndex == 5 &&
		request.signer == signer &&
		request.deviceKey == h.state.peerSessions[1].clientDeviceKey,
		fmt.tprintf("expected the sealed message with its chain position, got %v", request),
	)
	IPC__database_query_request_deinit(query.request)
	stored := make([]u8, len(sealed))
	copy(stored, sealed)
	recipients := make([dynamic]int)
	append(&recipients, 42, 43)
	previous := make([dynamic]int)
	append(&previous, 38, 0) // bob joined after what 38 was
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabasePostRoomChatMessageResult {
				isMember = true,
				storedMessage = {
					id = 70,
					senderId = 42,
					senderNickname = strings.clone("alice"),
					roomId = 9,
					timestamp = strings.clone("2026-11-14 10:00:00+00"),
					content = strings.clone(""),
					clientMessageId = clientMessageID,
					sealed = stored,
					signer = signer,
				},
				recipientUserIDs = recipients,
				changeId = 41,
				previousChangeIds = previous,
			},
		},
	)
	seen := map[u32]bool{}
	defer delete(seen)
	for _ in 0 ..< 2 {
		peerID, packet := routerTestReceive(h, test.peers[:])
		defer delete(packet.payload)
		assert(packet.messageType == .ServerChatMessage, "expected ServerChatMessage")
		payload: common.ServerChatMessagePayload
		assert(
			cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil,
			"expected the chat message to decode",
		)
		defer common.ServerChatMessagePayload_deinit(&payload)
		assert(
			payload.id == 70 &&
			payload.content == "" &&
			payload.clientMessageId == clientMessageID &&
			string(payload.sealed) == string(sealed),
			fmt.tprintf("expected the sealed bytes exactly as sent, got %v", payload),
		)
		// Protocol 53: the number, and what this account can read before it.
		assert(
			payload.change == {id = 41, previousId = peerID == 1 ? 38 : 0},
			fmt.tprintf("expected peer %d's change numbers, got %v", peerID, payload.change),
		)
		seen[peerID] = true
	}
	assert(seen[1] && seen[2] && !seen[3], "expected the members' sessions only")
	routerTestExpectNoNetworkMessage(h, "expected one copy per member session")

	// What the router can check stays local: a message signed by bob's key for alice, one for
	// another room or client message ID than it was sealed for, no client message ID, content
	// next to sealed bytes, garbage, a truncated message, and version 1, which commits to no key
	// (protocol 49).
	forged := routerRoomKeysTestMessage(&test, test.keys[1], 9, 42, clientMessageID, header)
	defer delete(forged)
	versionOne := routerRoomKeysTestMessage(
		&test,
		test.keys[0],
		9,
		42,
		clientMessageID,
		header,
		common.SEALED_ROOM_MESSAGE_V1_VERSION,
	)
	defer delete(versionOne)
	garbage := make([]u8, 200)
	defer delete(garbage)
	otherID := common.ClientMessageID(routerRoomKeysTestFill(90))
	cases := [?]common.ClientChatMessagePayload {
		{roomId = 9, clientMessageId = clientMessageID, sealed = forged},
		{roomId = 8, clientMessageId = clientMessageID, sealed = sealed},
		{roomId = 9, clientMessageId = otherID, sealed = sealed},
		{roomId = 9, sealed = sealed},
		{roomId = 9, content = "plain", clientMessageId = clientMessageID, sealed = sealed},
		{roomId = 9, clientMessageId = clientMessageID, sealed = garbage},
		{roomId = 9, clientMessageId = clientMessageID, sealed = versionOne},
		{roomId = 9, clientMessageId = clientMessageID, sealed = sealed[:len(sealed) - 1]},
		{roomId = 9, clientMessageId = clientMessageID, sealed = sealed},
	}
	for refused, index in cases {
		refused := refused
		// Only the one thing is wrong with each: the last names no signer, as before protocol 54.
		refused.signer = index < len(cases) - 1 ? signer : {}
		routerTestSendSealed(h, &test.transports[0], 1, .ClientChatMessage, refused)
		routerTestExpectProtocolError(
			h,
			test.peers[:],
			common.SEALED_ROOM_MESSAGE_INVALID_MESSAGE,
			refused.clientMessageId,
		)
		routerTestExpectNoDatabaseQuery(h, "expected an invalid sealed message to stay local")
	}

	// What only the database decides comes back as its sentence, and nothing fans out.
	outcomes := [?]struct {
		result:   common.DatabasePostRoomChatMessageResult,
		expected: string,
	} {
		{{isMember = true, staleEpoch = true}, common.ROOM_KEY_OUT_OF_DATE_MESSAGE},
		{{isMember = true, duplicate = true}, common.ROOM_MESSAGE_DUPLICATE_MESSAGE},
		{{isMember = true, signer = .UnknownList}, common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE},
		{{isMember = true, signer = .Refused}, common.ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE},
		{{isMember = true, notEncrypted = true}, common.SEALED_ROOM_MESSAGE_NOT_ENCRYPTED_MESSAGE},
		{{isMember = true, encryptedRoom = true}, common.ENCRYPTED_ROOM_CHAT_MESSAGE},
		{{isMember = false}, "Not a room member"},
	}
	for refused in outcomes {
		routerTestSendSealed(
			h,
			&test.transports[0],
			1,
			.ClientChatMessage,
			common.ClientChatMessagePayload {
				roomId = 9,
				clientMessageId = clientMessageID,
				sealed = sealed,
				signer = signer,
			},
		)
		refusedQuery := routerPollDatabaseQuery(h)
		IPC__database_query_request_deinit(refusedQuery.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			refusedQuery.request_id,
			common.DatabaseQueryResponse{success = true, result = refused.result},
		)
		routerTestExpectProtocolError(h, test.peers[:], refused.expected, clientMessageID)
		routerTestExpectNoNetworkMessage(h, "expected a refused message to fan out nothing")
	}
}

// A RoomKeyForward envelope (protocol 20) signed by forwarderKey under the forward AAD for
// (room, epoch, senderID's chain, forwarderID, aadRecipient), with a wrap for each of
// recipients; the caller frees it.
@(private = "file")
routerRoomKeysTestForward :: proc(
	test: ^RouterRoomKeysTest,
	forwarderKey: common.IdentityPrivateKeyBytes,
	roomID, epoch, senderID: int,
	chainID: common.ChainID,
	forwarderID, aadRecipient: int,
	recipients: []int,
	kind := common.EnvelopeKind.RoomKeyForward,
	chainKey: Maybe(common.IdentityPrivateKeyBytes) = nil,
) -> []u8 {
	wraps := make([]common.EnvelopeRecipient, len(recipients))
	defer delete(wraps)
	for userID, index in recipients {
		keyPair, ok := common.generateEncryptionKeyPair()
		assert(ok, "expected a recipient key")
		wraps[index] = {userID, keyPair.publicKey, serverTestKEMKey()}
	}
	aadBuffer: common.E2EEAADBuffer
	aad := common.writeRoomKeyForwardAAD(
		common.RoomKeyForwardAADFields {
			serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
			roomID = roomID,
			epoch = epoch,
			senderUserID = senderID,
			chainID = chainID,
			forwarderUserID = forwarderID,
			recipientUserID = aadRecipient,
			// Everybody here forwards alice's chain, unless a test says whose.
			binding = routerRoomKeysTestBinding(epoch, chainKey.? or_else test.keys[0]),
		},
		&aadBuffer,
	)
	plaintext: [common.SENDER_KEY_DISTRIBUTION_SIZE]u8
	_, encodeErr := common.encodeSenderKeyDistribution(
		{roomID = roomID, epoch = epoch, chainID = chainID},
		plaintext[:],
	)
	assert(encodeErr == .None, "expected the forward plaintext to encode")
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	signingKey := serverTestSigningKey(forwarderKey)
	n, err := common.sealEnvelopeV3(kind, aad, plaintext[:], wraps, signingKey, buffer[:])
	assert(err == .None, fmt.tprintf("expected the forward to seal, got %v", err))
	envelope := make([]u8, n)
	copy(envelope, buffer[:n])
	return envelope
}

@(test)
testRoomChainsRouterKeyEnvelopeGoesToItsWrapsOnly :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RouterRoomKeysTest
	routerRoomKeysTestInit(&test)
	defer routerRoomKeysTestDeinit(&test)
	h := &test.h

	chainID := common.ChainID(routerRoomKeysTestFill(40))
	envelope := routerRoomKeysTestEnvelope(&test, test.keys[0], 9, 2, 42, chainID, {42, 43})
	defer delete(envelope)
	routerTestSendSealed(
		h,
		&test.transports[0],
		1,
		.ClientRoomKeyEnvelope,
		routerRoomKeysTestPayload(9, 2, chainID, envelope, test.keys[0]),
	)
	query := routerPollDatabaseQuery(h)
	request, requestOK := query.request.(common.DatabaseStoreRoomKeyEnvelopeRequest)
	assert(
		requestOK &&
		request.senderId == 42 &&
		request.roomId == 9 &&
		request.epoch == 2 &&
		request.chainId == chainID &&
		string(request.envelope) == string(envelope) &&
		request.logHash == serverTestLogHash(2) &&
		request.deviceKey == h.state.peerSessions[1].clientDeviceKey &&
		request.sessionDeviceKey == request.deviceKey &&
		request.signer == serverTestSigner(test.keys[0]),
		fmt.tprintf("expected the envelope as sent, got %v", request),
	)
	// The core's length, so the database stores the core and each wrap apart.
	decoded, structureErr := common.checkEnvelopeV3Structure(envelope)
	assert(structureErr == .None, "expected a valid version 3 envelope")
	core, envelopeWraps := decoded.core, decoded.wraps
	assert(request.coreLength == len(core), "expected the request to carry the core's length")
	IPC__database_query_request_deinit(query.request)
	stored := make([]u8, len(core))
	copy(stored, core)
	storedWraps := make([]u8, len(envelopeWraps))
	copy(storedWraps, envelopeWraps)
	recipients := make([dynamic]common.EnvelopeRecipientDevice)
	append(
		&recipients,
		common.EnvelopeRecipientDevice{42, h.state.peerSessions[1].clientDeviceKey, 0},
		common.EnvelopeRecipientDevice{43, h.state.peerSessions[2].clientDeviceKey, 1},
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseStoreRoomKeyEnvelopeResult {
				outcome = .Stored,
				stored = {
					id = 5,
					roomId = 9,
					epoch = 2,
					senderId = 42,
					chainId = chainID,
					envelope = stored,
				},
				recipients = recipients,
				wraps = storedWraps,
			},
		},
	)
	seen := map[u32]bool{}
	defer delete(seen)
	for _ in 0 ..< 2 {
		peerID, packet := routerTestReceive(h, test.peers[:])
		defer delete(packet.payload)
		assert(packet.messageType == .ServerRoomKeyEnvelope, "expected ServerRoomKeyEnvelope")
		payload: common.ServerRoomKeyEnvelopePayload
		assert(
			cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil,
			"expected the envelope to decode",
		)
		defer common.ServerRoomKeyEnvelopePayload_deinit(&payload)
		got := payload.envelope
		assert(
			got.id == 5 &&
			got.senderId == 42 &&
			got.epoch == 2 &&
			got.chainId == chainID &&
			string(got.envelope) == string(core),
			fmt.tprintf("expected the core exactly as sent, got %v", got),
		)
		// Each recipient gets its own wrap and no other (peer 1 is 42, peer 2 is 43), and where
		// it is under the core's root: of two wraps, the other one's hash.
		position := int(peerID) - 1
		ownWrap := common.envelopeV3Wrap(envelopeWraps, position)
		otherHash: [common.ENVELOPE_TREE_HASH_SIZE]u8
		common.envelopeV3LeafHashes(
			common.envelopeV3Wrap(envelopeWraps, 1 - position),
			otherHash[:],
		)
		assert(
			string(got.wrap) == string(ownWrap) &&
			common.envelopeV3WrapUserID(got.wrap) == 41 + int(peerID) &&
			int(got.wrapPosition) == position &&
			string(got.wrapPath) == string(otherHash[:]),
			fmt.tprintf("expected peer %d to get only its own wrap and its path", peerID),
		)
		seen[peerID] = true
	}
	assert(seen[1] && seen[2] && !seen[3], "expected only the wraps' accounts")
	routerTestExpectNoNetworkMessage(h, "expected one copy per recipient session")

	// Signed by another key, sealed for another epoch, room or chain than claimed, of another
	// kind, or garbage: refused before the database.
	forged := routerRoomKeysTestEnvelope(&test, test.keys[1], 9, 2, 42, chainID, {42, 43})
	defer delete(forged)
	directKind := routerRoomKeysTestEnvelope(
		&test,
		test.keys[0],
		9,
		2,
		42,
		chainID,
		{42, 43},
		.DirectMessage,
	)
	defer delete(directKind)
	otherChain := common.ChainID(routerRoomKeysTestFill(41))
	garbage := make([]u8, 300)
	defer delete(garbage)
	// The versions before protocol 49, and a wrap that is no longer under the core's root.
	versionOne := routerRoomKeysTestOldEnvelope(
		&test,
		test.keys[0],
		9,
		2,
		42,
		chainID,
		{42, 43},
		common.SEALED_ENVELOPE_VERSION,
	)
	defer delete(versionOne)
	versionTwo := routerRoomKeysTestOldEnvelope(
		&test,
		test.keys[0],
		9,
		2,
		42,
		chainID,
		{42, 43},
		common.SEALED_ENVELOPE_V2_VERSION,
	)
	defer delete(versionTwo)
	tamperedWrap := make([]u8, len(envelope))
	defer delete(tamperedWrap)
	copy(tamperedWrap, envelope)
	tamperedWrap[len(tamperedWrap) - 1] ~= 1
	cases := [?]common.ClientRoomKeyEnvelopePayload {
		{roomId = 9, epoch = 2, chainId = chainID, envelope = versionOne},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = versionTwo},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = tamperedWrap},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = forged},
		{roomId = 9, epoch = 3, chainId = chainID, envelope = envelope},
		{roomId = 8, epoch = 2, chainId = chainID, envelope = envelope},
		{roomId = 9, epoch = 2, chainId = otherChain, envelope = envelope},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = directKind},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = garbage},
		{roomId = 9, epoch = 0, chainId = chainID, envelope = envelope},
	}
	for refused in cases {
		// Only the one thing is wrong with each.
		payload := routerRoomKeysTestPayload(
			refused.roomId,
			refused.epoch,
			refused.chainId,
			refused.envelope,
			test.keys[0],
		)
		routerTestSendSealed(h, &test.transports[0], 1, .ClientRoomKeyEnvelope, payload)
		routerTestExpectProtocolError(h, test.peers[:], common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE)
		routerTestExpectNoDatabaseQuery(h, "expected an invalid envelope to stay local")
	}

	// bob forwarding alice's envelope as his own fails her signature too.
	routerTestSendSealed(
		h,
		&test.transports[1],
		2,
		.ClientRoomKeyEnvelope,
		routerRoomKeysTestPayload(9, 2, chainID, envelope, test.keys[1]),
	)
	routerTestExpectProtocolError(h, test.peers[:], common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE)
	routerTestExpectNoDatabaseQuery(h, "expected a replayed envelope to stay local")

	// The database's refusals become sentences.
	outcomes := [?]struct {
		outcome:  common.RoomKeyEnvelopeOutcome,
		expected: string,
	} {
		{.StaleEpoch, common.ROOM_KEY_OUT_OF_DATE_MESSAGE},
		{.WrongRecipients, common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE},
		{.NotMember, "Not a room member"},
		{.NotEncrypted, common.ROOM_LOG_NOT_ENCRYPTED_MESSAGE},
		{.OtherDevice, common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE},
		{.UnknownDevice, common.ROOM_DEVICE_UNKNOWN_MESSAGE},
		{.UnknownSigner, common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE},
	}
	for refused in outcomes {
		routerTestSendSealed(
			h,
			&test.transports[0],
			1,
			.ClientRoomKeyEnvelope,
			routerRoomKeysTestPayload(9, 2, chainID, envelope, test.keys[0]),
		)
		refusedQuery := routerPollDatabaseQuery(h)
		IPC__database_query_request_deinit(refusedQuery.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			refusedQuery.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseStoreRoomKeyEnvelopeResult{outcome = refused.outcome},
			},
		)
		routerTestExpectProtocolError(h, test.peers[:], refused.expected)
		routerTestExpectNoNetworkMessage(h, "expected a refused envelope to fan out nothing")
	}
}

@(test)
testRoomChainsRouterFetchAndKeyRequests :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RouterRoomKeysTest
	routerRoomKeysTestInit(&test)
	defer routerRoomKeysTestDeinit(&test)
	h := &test.h
	chainID := common.ChainID(routerRoomKeysTestFill(50))

	// A fetch asks for the requester's own envelopes and is answered to it alone.
	routerTestSendSealed(
		h,
		&test.transports[1],
		2,
		.ClientFetchRoomKeys,
		common.ClientFetchRoomKeysPayload{roomId = 9, sinceEpoch = 1, afterId = 4},
	)
	fetchQuery := routerPollDatabaseQuery(h)
	fetch, fetchOK := fetchQuery.request.(common.DatabaseFetchRoomKeysRequest)
	assert(
		fetchOK &&
		fetch.userId == 43 &&
		fetch.roomId == 9 &&
		fetch.sinceEpoch == 1 &&
		fetch.afterId == 4,
		fmt.tprintf("expected bob's fetch, got %v", fetch),
	)
	envelopes := make([dynamic]common.RoomKeyEnvelope)
	stored := make([]u8, 3)
	stored[0] = 1
	append(
		&envelopes,
		common.RoomKeyEnvelope {
			id = 6,
			roomId = 9,
			epoch = 2,
			senderId = 42,
			chainId = chainID,
			envelope = stored,
		},
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		fetchQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseFetchRoomKeysResult {
				sinceEpoch = 1,
				afterId = 4,
				isMember = true,
				envelopes = envelopes,
				hasMore = true,
				upTo = 6,
			},
		},
	)
	peerID, packet := routerTestReceive(h, test.peers[:])
	{
		defer delete(packet.payload)
		assert(peerID == 2 && packet.messageType == .ServerRoomKeys, "expected bob's answer")
		page: common.ServerRoomKeysPayload
		assert(
			cbor.unmarshal(packet.payload, &page, temp_allocator = context.allocator) == nil,
			"expected the page to decode",
		)
		defer common.ServerRoomKeysPayload_deinit(&page)
		assert(
			page.roomId == 9 &&
			page.sinceEpoch == 1 &&
			page.afterId == 4 &&
			page.hasMore &&
			page.upTo == 6 &&
			len(page.envelopes) == 1 &&
			page.envelopes[0].id == 6 &&
			page.envelopes[0].chainId == chainID,
			fmt.tprintf("expected the page as stored, got %v", page),
		)
	}
	routerTestExpectNoNetworkMessage(h, "expected the page for bob only")
	routerTestSendSealed(
		h,
		&test.transports[2],
		3,
		.ClientFetchRoomKeys,
		common.ClientFetchRoomKeysPayload{roomId = 9},
	)
	outsiderQuery := routerPollDatabaseQuery(h)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		outsiderQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseFetchRoomKeysResult{isMember = false},
		},
	)
	routerTestExpectProtocolError(h, test.peers[:], "Not a room member")

	// bob asks alice to re-seal her chain: the check runs, and an allowed request reaches
	// alice's session only, naming bob.
	routerTestSendSealed(
		h,
		&test.transports[1],
		2,
		.ClientRequestRoomKey,
		common.ClientRequestRoomKeyPayload {
			roomId = 9,
			epoch = 2,
			senderId = 42,
			chainId = chainID,
		},
	)
	checkQuery := routerPollDatabaseQuery(h)
	check, checkOK := checkQuery.request.(common.DatabaseRoomKeyRequestCheckRequest)
	assert(
		checkOK &&
		check.requesterId == 43 &&
		check.roomId == 9 &&
		check.epoch == 2 &&
		check.senderId == 42 &&
		check.chainId == chainID,
		fmt.tprintf("expected bob's request checked, got %v", check),
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		checkQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomKeyRequestCheckResult {
				allowed = true,
				request = check,
				chainDeviceKey = h.state.peerSessions[1].clientDeviceKey,
			},
		},
	)
	requestPeer, requestPacket := routerTestReceive(h, test.peers[:])
	{
		defer delete(requestPacket.payload)
		assert(
			requestPeer == 1 && requestPacket.messageType == .ServerRoomKeyRequest,
			"expected the request relayed to alice",
		)
		relayed: common.ServerRoomKeyRequestPayload
		assert(
			cbor.unmarshal(requestPacket.payload, &relayed, temp_allocator = context.allocator) ==
			nil,
			"expected the request to decode",
		)
		assert(
			relayed.roomId == 9 &&
			relayed.epoch == 2 &&
			relayed.chainId == chainID &&
			relayed.requesterId == 43 &&
			relayed.deviceKey == h.state.peerSessions[2].clientDeviceKey &&
			relayed.senderId == 42,
			fmt.tprintf("expected bob's request as asked, got %v", relayed),
		)
	}
	routerTestExpectNoNetworkMessage(h, "expected the request for alice only")

	// A refused check answers nobody.
	routerTestSendSealed(
		h,
		&test.transports[1],
		2,
		.ClientRequestRoomKey,
		common.ClientRequestRoomKeyPayload {
			roomId = 9,
			epoch = 2,
			senderId = 42,
			chainId = chainID,
		},
	)
	deniedQuery := routerPollDatabaseQuery(h)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		deniedQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomKeyRequestCheckResult{allowed = false, request = check},
		},
	)
	routerTestExpectNoNetworkMessage(h, "expected a refused key request to reach nobody")
}

// Protocol 20 (design 6.6): bob forwards alice's chain to carol. The router checks the forward
// against bob's session key and the forward AAD, the database decides the room's rules, the
// stored forward reaches carol alone, a duplicate is dropped silently, and a Full history
// room's key request reaches every member the check names.
@(test)
testRoomChainsRouterForwardsAndFullHistoryRequests :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RouterRoomKeysTest
	routerRoomKeysTestInit(&test)
	defer routerRoomKeysTestDeinit(&test)
	h := &test.h
	chainID := common.ChainID(routerRoomKeysTestFill(60))

	forward := routerRoomKeysTestForward(&test, test.keys[1], 9, 2, 42, chainID, 43, 44, {44})
	defer delete(forward)
	routerTestSendSealed(
		h,
		&test.transports[1],
		2,
		.ClientRoomKeyEnvelope,
		routerRoomKeysTestPayload(9, 2, chainID, forward, test.keys[1], test.keys[0], 42),
	)
	query := routerPollDatabaseQuery(h)
	request, requestOK := query.request.(common.DatabaseStoreRoomKeyEnvelopeRequest)
	assert(
		requestOK &&
		request.senderId == 42 &&
		request.forwarderId == 43 &&
		request.roomId == 9 &&
		request.epoch == 2 &&
		request.chainId == chainID &&
		string(request.envelope) == string(forward) &&
		request.logHash == serverTestLogHash(2) &&
		request.deviceKey == h.state.peerSessions[1].clientDeviceKey &&
		request.sessionDeviceKey == h.state.peerSessions[2].clientDeviceKey &&
		request.signer == serverTestSigner(test.keys[1]),
		fmt.tprintf("expected bob's forward of alice's chain to carol, got %v", request),
	)
	IPC__database_query_request_deinit(query.request)
	decoded, structureErr := common.checkEnvelopeV3Structure(forward)
	assert(structureErr == .None, "expected a valid version 3 envelope")
	core := decoded.core
	stored := make([]u8, len(core))
	copy(stored, core)
	storedWraps := make([]u8, len(decoded.wraps))
	copy(storedWraps, decoded.wraps)
	recipients := make([dynamic]common.EnvelopeRecipientDevice)
	append(
		&recipients,
		common.EnvelopeRecipientDevice{44, h.state.peerSessions[3].clientDeviceKey, 0},
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseStoreRoomKeyEnvelopeResult {
				outcome = .Stored,
				stored = {
					id = 7,
					roomId = 9,
					epoch = 2,
					senderId = 42,
					chainId = chainID,
					envelope = stored,
					forwarderId = 43,
				},
				recipients = recipients,
				wraps = storedWraps,
			},
		},
	)
	peerID, packet := routerTestReceive(h, test.peers[:])
	{
		defer delete(packet.payload)
		assert(peerID == 3 && packet.messageType == .ServerRoomKeyEnvelope, "expected carol's")
		payload: common.ServerRoomKeyEnvelopePayload
		assert(
			cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil,
			"expected the forward to decode",
		)
		defer common.ServerRoomKeyEnvelopePayload_deinit(&payload)
		got := payload.envelope
		assert(
			got.id == 7 &&
			got.senderId == 42 &&
			got.forwarderId == 43 &&
			string(got.envelope) == string(core) &&
			string(got.wrap) == string(decoded.wraps) &&
			got.wrapPosition == 0 &&
			len(got.wrapPath) == 0,
			fmt.tprintf("expected the forward exactly as sent, with its forwarder, got %v", got),
		)
	}
	routerTestExpectNoNetworkMessage(h, "expected the forward for carol only")

	// The database's verdicts: a duplicate is dropped without a word, a From join room refuses.
	verdicts := [?]struct {
		outcome:  common.RoomKeyEnvelopeOutcome,
		expected: string,
	} {
		{.AlreadyHeld, ""},
		{.NotFullHistory, common.ROOM_KEY_FORWARD_NOT_ALLOWED_MESSAGE},
		{.StaleEpoch, common.ROOM_KEY_OUT_OF_DATE_MESSAGE},
	}
	for verdict in verdicts {
		routerTestSendSealed(
			h,
			&test.transports[1],
			2,
			.ClientRoomKeyEnvelope,
			routerRoomKeysTestPayload(9, 2, chainID, forward, test.keys[1], test.keys[0], 42),
		)
		verdictQuery := routerPollDatabaseQuery(h)
		IPC__database_query_request_deinit(verdictQuery.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			verdictQuery.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseStoreRoomKeyEnvelopeResult{outcome = verdict.outcome},
			},
		)
		if len(verdict.expected) > 0 {
			routerTestExpectProtocolError(h, test.peers[:], verdict.expected)
		}
		routerTestExpectNoNetworkMessage(h, "expected a forward not stored to reach nobody")
	}

	// Refused before the database: carol's signature claimed by bob, a forward naming another
	// chain sender, recipient, epoch or chain than it was sealed for, two wraps, a SenderKey
	// envelope sent as a forward, the forward sent as bob's own SenderKey envelope, and bob
	// "forwarding" with himself as the sender.
	byCarol := routerRoomKeysTestForward(&test, test.keys[2], 9, 2, 42, chainID, 43, 44, {44})
	defer delete(byCarol)
	otherRecipient := routerRoomKeysTestForward(
		&test,
		test.keys[1],
		9,
		2,
		42,
		chainID,
		43,
		42,
		{44},
	)
	defer delete(otherRecipient)
	twoWraps := routerRoomKeysTestForward(
		&test,
		test.keys[1],
		9,
		2,
		42,
		chainID,
		43,
		44,
		{44, 42},
	)
	defer delete(twoWraps)
	senderKey := routerRoomKeysTestEnvelope(&test, test.keys[1], 9, 2, 43, chainID, {44})
	defer delete(senderKey)
	otherChain := common.ChainID(routerRoomKeysTestFill(61))
	cases := [?]common.ClientRoomKeyEnvelopePayload {
		{roomId = 9, epoch = 2, chainId = chainID, envelope = byCarol, senderId = 42},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = forward, senderId = 44},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = otherRecipient, senderId = 42},
		{roomId = 9, epoch = 3, chainId = chainID, envelope = forward, senderId = 42},
		{roomId = 9, epoch = 2, chainId = otherChain, envelope = forward, senderId = 42},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = twoWraps, senderId = 42},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = senderKey, senderId = 42},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = forward},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = forward, senderId = 43},
		{roomId = 9, epoch = 2, chainId = chainID, envelope = forward, senderId = -1},
	}
	for refused, index in cases {
		payload := routerRoomKeysTestPayload(
			refused.roomId,
			refused.epoch,
			refused.chainId,
			refused.envelope,
			test.keys[1],
			refused.senderId == 0 ? test.keys[1] : test.keys[0],
			refused.senderId,
		)
		routerTestSendSealed(h, &test.transports[1], 2, .ClientRoomKeyEnvelope, payload)
		routerTestExpectProtocolError(h, test.peers[:], common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE)
		routerTestExpectNoDatabaseQuery(
			h,
			fmt.tprintf("expected invalid forward %d to stay local", index),
		)
	}

	// carol asks for alice's chain in a Full history room: alice and bob are asked, not carol.
	routerTestSendSealed(
		h,
		&test.transports[2],
		3,
		.ClientRequestRoomKey,
		common.ClientRequestRoomKeyPayload {
			roomId = 9,
			epoch = 2,
			senderId = 42,
			chainId = chainID,
		},
	)
	checkQuery := routerPollDatabaseQuery(h)
	check, checkOK := checkQuery.request.(common.DatabaseRoomKeyRequestCheckRequest)
	assert(checkOK && check.requesterId == 44, "expected carol's request checked")
	members := make([dynamic]int)
	append(&members, 42, 43, 44)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		checkQuery.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRoomKeyRequestCheckResult {
				allowed = true,
				request = check,
				fullHistory = true,
				memberUserIDs = members,
			},
		},
	)
	asked := map[u32]bool{}
	defer delete(asked)
	for _ in 0 ..< 2 {
		requestPeer, requestPacket := routerTestReceive(h, test.peers[:])
		defer delete(requestPacket.payload)
		assert(requestPacket.messageType == .ServerRoomKeyRequest, "expected a key request")
		relayed: common.ServerRoomKeyRequestPayload
		assert(
			cbor.unmarshal(requestPacket.payload, &relayed, temp_allocator = context.allocator) ==
			nil,
			"expected the request to decode",
		)
		assert(
			relayed.requesterId == 44 && relayed.senderId == 42 && relayed.chainId == chainID,
			fmt.tprintf("expected carol's request for alice's chain, got %v", relayed),
		)
		asked[requestPeer] = true
	}
	assert(asked[1] && asked[2] && !asked[3], "expected alice and bob asked, not carol")
	routerTestExpectNoNetworkMessage(h, "expected one request per member session")
}

// Protocol 34 (#78): a reject goes to the database as the session's account, is never answered,
// and is refused past ROOM_KEY_REJECTS_PER_MINUTE in a minute; a bad ID is refused.
@(test)
testRoomChainsRouterRejectEnvelopeIsTheSessionsAndLimited :: proc(t: ^testing.T) {
	routerTestLock(t)
	test: RouterRoomKeysTest
	routerRoomKeysTestInit(&test)
	defer routerRoomKeysTestDeinit(&test)
	h := &test.h

	routerTestSendSealed(
		h,
		&test.transports[2],
		3,
		.ClientRejectRoomKeyEnvelope,
		common.ClientRejectRoomKeyEnvelopePayload{envelopeId = 0},
	)
	routerTestExpectProtocolError(h, test.peers[:], common.ROOM_KEY_REQUEST_INVALID_MESSAGE)
	routerTestExpectNoDatabaseQuery(h, "expected no statement for envelope 0")

	for index in 0 ..< common.ROOM_KEY_REJECTS_PER_MINUTE {
		routerTestSendSealed(
			h,
			&test.transports[2],
			3,
			.ClientRejectRoomKeyEnvelope,
			common.ClientRejectRoomKeyEnvelopePayload{envelopeId = 70 + index},
		)
		query := routerPollDatabaseQuery(h)
		reject, ok := query.request.(common.DatabaseRejectRoomKeyEnvelopeRequest)
		assert(
			ok && reject.userId == 44 && reject.envelopeId == 70 + index,
			fmt.tprintf("expected carol's reject of envelope %d, got %v", 70 + index, reject),
		)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseRejectRoomKeyEnvelopeResult {
					rejected = true,
					deleted = true,
					roomId = 9,
					epoch = 2,
					senderId = 42,
					forwarderId = 43,
				},
			},
		)
		IPC__database_query_request_deinit(query.request)
		routerTestExpectNoNetworkMessage(h, "expected a reject never to be answered")
	}
	routerTestSendSealed(
		h,
		&test.transports[2],
		3,
		.ClientRejectRoomKeyEnvelope,
		common.ClientRejectRoomKeyEnvelopePayload{envelopeId = 99},
	)
	routerTestExpectProtocolError(h, test.peers[:], common.ROOM_KEY_REJECT_LIMIT_MESSAGE)
	routerTestExpectNoDatabaseQuery(h, "expected no statement past the limit")
	// The limit is the session's: bob still may.
	routerTestSendSealed(
		h,
		&test.transports[1],
		2,
		.ClientRejectRoomKeyEnvelope,
		common.ClientRejectRoomKeyEnvelopePayload{envelopeId = 99},
	)
	query := routerPollDatabaseQuery(h)
	reject, ok := query.request.(common.DatabaseRejectRoomKeyEnvelopeRequest)
	assert(ok && reject.userId == 43, fmt.tprintf("expected bob's reject, got %v", reject))
	IPC__database_query_request_deinit(query.request)
}

// The limit's window: a new minute starts the count again.
@(test)
testRoomKeyRejectLimitWindow :: proc(t: ^testing.T) {
	_ = t
	session: RouterPeerSession
	start := time.tick_now()
	for _ in 0 ..< common.ROOM_KEY_REJECTS_PER_MINUTE {
		assert(MainRouterState_takeRoomKeyReject(&session, start), "expected a reject allowed")
	}
	assert(
		!MainRouterState_takeRoomKeyReject(&session, start),
		"expected the minute's last reject refused",
	)
	later := time.Tick{start._nsec + i64(time.Minute)}
	assert(
		MainRouterState_takeRoomKeyReject(&session, later),
		"expected a reject allowed a minute later",
	)
	assert(session.roomKeyRejects == 1, fmt.tprintf("expected 1, got %d", session.roomKeyRejects))
}
