package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:testing"
import "core:time"

// Router tests for protocol 49 (#85, forward secrecy design 7.1): what the router answers when the
// database finds a wrap for a key its account has replaced (the statements are tested in
// database_named_keys_test.odin), and an account's allowance for publishing keys.

@(private = "file")
sealRefusedTestID :: proc(fill: u8) -> (id: [16]u8) {
	for &value, index in id {
		value = fill + u8(index)
	}
	return
}

// The database refuses the pending query for accounts 42 and 43; the refusal reaches only the
// asking session and says exactly expected.
@(private = "file")
sealRefusedTestExpect :: proc(
	h: ^RouterTestHarness,
	peers: []RouterTestPeer,
	expected: common.ServerSealRefusedPayload,
	what: string,
) {
	query := routerPollDatabaseQuery(h)
	outdated := make([dynamic]int)
	append(&outdated, 42, 43)
	response := common.DatabaseQueryResponse {
		success = true,
	}
	#partial switch request in query.request {
	case common.DatabasePostDirectMessageRequest:
		response.result = common.DatabasePostDirectMessageResult {
			outcome         = .OutdatedKeys,
			outdatedUserIDs = outdated,
		}
	case common.DatabaseMessageChangeRequest:
		response.result = common.DatabaseMessageChangeResult {
			outcome         = .OutdatedKeys,
			outdatedUserIDs = outdated,
		}
	case common.DatabaseStoreRoomKeyEnvelopeRequest:
		response.result = common.DatabaseStoreRoomKeyEnvelopeResult {
			outcome         = .OutdatedKeys,
			outdatedUserIDs = outdated,
		}
	case:
		assert(false, fmt.tprintf("expected %s to reach the database: %v", what, query.request))
	}
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(&h.pm, &h.state, query.request_id, response)
	peerID, packet := routerTestReceive(h, peers)
	defer delete(packet.payload)
	assert(
		peerID == 1 && packet.messageType == .ServerSealRefused,
		fmt.tprintf("expected %s refused, got %v for %d", what, packet.messageType, peerID),
	)
	refused: common.ServerSealRefusedPayload
	assert(
		cbor.unmarshal(packet.payload, &refused, temp_allocator = context.allocator) == nil,
		"expected the refusal to decode",
	)
	defer common.ServerSealRefusedPayload_deinit(&refused)
	assert(
		common.sealRefusedPayloadIsValid(refused) &&
		refused.clientMessageId == expected.clientMessageId &&
		refused.roomId == expected.roomId &&
		refused.epoch == expected.epoch &&
		refused.chainId == expected.chainId &&
		len(refused.userIds) == 2 &&
		refused.userIds[0] == 42 &&
		refused.userIds[1] == 43,
		fmt.tprintf("expected %s to be named as %v, got %v", what, expected, refused),
	)
	routerTestExpectNoNetworkMessage(h, "expected the refusal alone")
}

@(test)
testRouterNamesWhatARefusedSealWas :: proc(t: ^testing.T) {
	routerTestLock(t)
	defer free_all(context.temp_allocator)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	alice, bob := serverTestAccount(), serverTestAccount()
	alice.userID, bob.userID = 42, 43
	transports: [2]common.TransportState
	h.state.connectedPeers[1] = true
	h.state.connectedPeers[2] = true
	transports[0] = routerCompleteHandshake(
		&h,
		1,
		alice.userID,
		identityPrivateKeyOut = &alice.identityPrivateKey,
	)
	publicOK: bool
	alice.identityPublicKey, publicOK = common.identityPublicKeyFromPrivateKey(
		alice.identityPrivateKey,
	)
	assert(publicOK, "expected alice's public key")
	transports[1] = routerCompleteHandshake(&h, 2, bob.userID)
	peers := [?]RouterTestPeer{{1, &transports[0]}, {2, &transports[1]}}
	routerTestSkipPresence(&h, peers[:])

	// A direct message, by its client message ID.
	id := common.ClientMessageID(sealRefusedTestID(1))
	envelope := serverTestDirectEnvelope(h.state.serverIdentityPublicKey, alice, bob, id, "hi")
	defer delete(envelope)
	routerTestSendSealed(
		&h,
		&transports[0],
		1,
		.ClientSealedDirectMessage,
		common.ClientSealedDirectMessagePayload {
			recipientUserId = bob.userID,
			clientMessageId = id,
			envelope = envelope,
			signer = serverTestSigner(alice.identityPrivateKey),
		},
	)
	sealRefusedTestExpect(&h, peers[:], {clientMessageId = id}, "the message")

	// A direct message's edit, by the edit's own ID and not the original's.
	editID := common.ClientMessageID(sealRefusedTestID(2))
	edit := serverTestDirectEnvelope(
		h.state.serverIdentityPublicKey,
		alice,
		bob,
		editID,
		"hi again",
		id,
	)
	defer delete(edit)
	routerTestSendSealed(
		&h,
		&transports[0],
		1,
		.ClientEditDirectMessage,
		common.ClientEditDirectMessagePayload {
			peerUserId = bob.userID,
			messageId = 800,
			originalClientMessageId = id,
			clientMessageId = editID,
			envelope = edit,
			signer = serverTestSigner(alice.identityPrivateKey),
		},
	)
	sealRefusedTestExpect(&h, peers[:], {clientMessageId = editID}, "the edit")

	// A room key envelope and a forward of bob's chain, by room, epoch and chain.
	chainID := common.ChainID(sealRefusedTestID(3))
	recipients := [2]common.EnvelopeRecipient{serverTestRecipient(alice), serverTestRecipient(bob)}
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealSenderKeyDistribution(
		{
			serverIdentityPublicKey = h.state.serverIdentityPublicKey,
			roomID = 9,
			epoch = 4,
			senderUserID = alice.userID,
			chainID = chainID,
			binding = {
				serverTestLogHash(4),
				common.DevicePublicKeyBytes(alice.identityPublicKey),
			},
		},
		0,
		common.ChainKey{0 = 1},
		recipients[:],
		serverTestSigningKey(alice.identityPrivateKey),
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the chain to seal, got %v", err))
	routerTestSendSealed(
		&h,
		&transports[0],
		1,
		.ClientRoomKeyEnvelope,
		common.ClientRoomKeyEnvelopePayload {
			roomId = 9,
			epoch = 4,
			chainId = chainID,
			envelope = buffer[:n],
			logHash = serverTestLogHash(4),
			deviceKey = common.DevicePublicKeyBytes(alice.identityPublicKey),
			signer = serverTestSigner(alice.identityPrivateKey),
		},
	)
	expected := common.ServerSealRefusedPayload {
		roomId  = 9,
		epoch   = 4,
		chainId = chainID,
	}
	sealRefusedTestExpect(&h, peers[:], expected, "the chain")
	carol := serverTestAccount()
	carol.userID = 44
	n, err = common.sealRoomKeyForward(
		{
			serverIdentityPublicKey = h.state.serverIdentityPublicKey,
			roomID = 9,
			epoch = 4,
			senderUserID = bob.userID,
			chainID = chainID,
			forwarderUserID = alice.userID,
			recipientUserID = carol.userID,
			binding = {
				serverTestLogHash(4),
				common.DevicePublicKeyBytes(bob.identityPublicKey),
			},
		},
		0,
		common.ChainKey{0 = 1},
		{serverTestRecipient(carol)},
		serverTestSigningKey(alice.identityPrivateKey),
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the forward to seal, got %v", err))
	routerTestSendSealed(
		&h,
		&transports[0],
		1,
		.ClientRoomKeyEnvelope,
		common.ClientRoomKeyEnvelopePayload {
			roomId = 9,
			epoch = 4,
			chainId = chainID,
			envelope = buffer[:n],
			senderId = bob.userID,
			logHash = serverTestLogHash(4),
			deviceKey = common.DevicePublicKeyBytes(bob.identityPublicKey),
			signer = serverTestSigner(alice.identityPrivateKey),
		},
	)
	sealRefusedTestExpect(&h, peers[:], expected, "the forward")
}

@(private = "file")
keyChangesTestBundle :: proc(fill: u8) -> common.UserKeyBundle {
	bundle := common.UserKeyBundle {
		createdAt    = 1_700_000_000,
		kemAlgorithm = .MLKEM768,
	}
	bundle.encryptionPublicKey[0] = fill
	return bundle
}

// A device changes its keys common.ENCRYPTION_KEY_CHANGES_MAX times at once and then once a minute;
// publishing the same bundle again is free, and accounts do not share an allowance (nor do the
// devices of one: testKeyChangesAreCountedPerDevice).
@(test)
testEncryptionKeyChangeAllowance :: proc(t: ^testing.T) {
	_ = t
	state: MainRouterState
	defer delete(state.encryptionKeyChanges)
	take :: proc(state: ^MainRouterState, userID: int, fill: u8, now: time.Tick) -> bool {
		taken, ok := MainRouterState_takeEncryptionKeyChange(
			state,
			{userID = userID},
			keyChangesTestBundle(fill),
			now,
		)
		assert(ok || taken == {}, "expected a refused change to cost nothing")
		MainRouterState_settleEncryptionKeyChange(state, taken, stored = ok)
		return ok
	}
	start := time.tick_now()
	later :: proc(start: time.Tick, seconds: int) -> time.Tick {
		return time.tick_add(start, time.Duration(seconds) * time.Second)
	}
	for fill in 0 ..< common.ENCRYPTION_KEY_CHANGES_MAX {
		assert(take(&state, 1, u8(fill), start), fmt.tprintf("expected change %d taken", fill))
	}
	last := u8(common.ENCRYPTION_KEY_CHANGES_MAX - 1)
	assert(!take(&state, 1, 100, start), "expected the change past the allowance refused")
	for _ in 0 ..< 3 {
		assert(take(&state, 1, last, start), "expected the same bundle again free")
	}
	assert(take(&state, 2, 100, start), "expected another account's allowance untouched")

	// One comes back each minute, from when the allowance was last full: not a second earlier.
	retry := common.ENCRYPTION_KEY_RETRY_SECONDS
	assert(!take(&state, 1, 100, later(start, retry - 1)), "expected nothing back yet")
	assert(take(&state, 1, 100, later(start, retry)), "expected one back after a minute")
	assert(!take(&state, 1, 101, later(start, retry + 1)), "expected only one back")
	assert(!take(&state, 1, 101, later(start, 2 * retry - 1)), "expected the next not early")
	assert(take(&state, 1, 101, later(start, 2 * retry)), "expected the next a minute later")

	// A long pause fills it, and no more than that.
	day := later(start, 24 * 60 * 60)
	for fill in 0 ..< common.ENCRYPTION_KEY_CHANGES_MAX {
		assert(take(&state, 1, u8(fill), day), fmt.tprintf("expected change %d taken", fill))
	}
	assert(!take(&state, 1, 100, day), "expected a full allowance and not more")

	// The same keys under another signature are a change: everybody would hear of it.
	signedAgain := keyChangesTestBundle(100)
	signedAgain.signature[0] = 1
	first := take(&state, 3, 100, start)
	_, again := MainRouterState_takeEncryptionKeyChange(&state, {userID = 3}, signedAgain, start)
	assert(
		first &&
		again &&
		state.encryptionKeyChanges[{userID = 3}].left == common.ENCRYPTION_KEY_CHANGES_MAX - 2,
		"expected another signature to cost a change",
	)
}
