package server

import "../common"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// Runs the protocol 19 statements against a real PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1
// (dev/live-proof.sh --all and --sql): sealed room messages (only in encrypted rooms, only at
// the room's log version, never a reused client message ID or chain index, byte for byte in
// history), key envelopes (only from members, to members, at the log version or as a re-seal of
// a stored chain), the fetch that returns only envelopes with a wrap for the requester, the
// key request check, and migration 8 from a version 7 database with rows. Each test runs in
// one transaction in a schema of its own that is rolled back. The statements do not look
// inside the sealed bytes (the router checked them), so made-up bytes stand in for them.

@(private = "file")
roomKeysTestRoom :: proc(
	conn: pg.Conn,
	name: string,
	encrypted: bool,
	members: []int,
	historyVisibility := 2,
) -> int {
	value := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"INSERT INTO rooms (name, access, history_visibility, encrypted, log_version) " +
			"VALUES ('%s', 3, %d, %v, %d) RETURNING id::text",
			name,
			historyVisibility,
			encrypted,
			encrypted ? 2 : 0,
		),
	)
	roomID, ok := databaseParseTestInt(value)
	assert(ok, fmt.tprintf("expected room %s created, got %q", name, value))
	for userID in members {
		databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) " +
				"RETURNING user_id::text",
				roomID,
				userID,
			),
		)
	}
	return roomID
}

@(private = "file")
roomKeysTestFill :: proc(fill: u8) -> (id: [16]u8) {
	for index in 0 ..< len(id) {
		id[index] = fill + u8(index)
	}
	return
}

@(private = "file")
roomKeysTestPost :: proc(
	conn: pg.Conn,
	roomID, senderID: int,
	content: string,
	sealed: []u8 = nil,
	clientMessageID := common.ClientMessageID{},
	epoch := 0,
	chainID := common.ChainID{},
	chainIndex := 0,
) -> common.DatabasePostRoomChatMessageResult {
	owned: []u8
	if len(sealed) > 0 {
		owned = make([]u8, len(sealed))
		copy(owned, sealed)
	}
	request := common.DatabasePostRoomChatMessageRequest {
		roomId          = roomID,
		senderId        = senderID,
		content         = strings.clone(content),
		clientMessageId = clientMessageID,
		sealed          = owned,
		epoch           = epoch,
		chainId         = chainID,
		chainIndex      = chainIndex,
	}
	// A plaintext message is signed (protocol 22) and has a client message ID of its own.
	if len(owned) == 0 {
		request.signature = DATABASE_TEST_SIGNATURE
		if !common.clientMessageIDIsSet(request.clientMessageId) {
			request.clientMessageId = databaseTestClientMessageID()
		}
	} else {
		// Protocol 55: a sealed one is on a chain of the sender's that the server has.
		databaseTestStoreChain(conn, roomID, senderID, epoch, chainID)
		request.deviceKey = common.DevicePublicKeyBytes(databaseTestAccountKey(conn, senderID))
		request.signer = databaseTestAccountSigner(conn, senderID)
	}
	defer IPC__database_query_request_deinit(request)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	posted, ok := response.result.(common.DatabasePostRoomChatMessageResult)
	assert(response.success && ok, fmt.tprintf("expected the post to run: %s", response.message))
	result := posted
	result.storedMessage = {
		id              = posted.storedMessage.id,
		clientMessageId = posted.storedMessage.clientMessageId,
	}
	result.recipientUserIDs = nil
	return result
}

@(private = "file")
roomKeysTestStore :: proc(
	conn: pg.Conn,
	roomID, senderID, epoch: int,
	chainID: common.ChainID,
	recipients: []int,
	envelope: []u8,
	forwarderID := 0,
	keyIDs: []common.EncryptionKeyID = nil,
) -> (
	outcome: common.RoomKeyEnvelopeOutcome,
	storedID: int,
) {
	// The core (envelope) and one made-up version 3 wrap per recipient after it, filled with its
	// recipient's low byte and naming keyIDs, or else each recipient's current key.
	wrapsSize := len(recipients) * common.ENVELOPE_V3_WRAP_SIZE
	owned := make([]u8, len(envelope) + wrapsSize)
	copy(owned, envelope)
	for userID, index in recipients {
		keyID := len(keyIDs) > 0 ? keyIDs[index] : databaseTestCurrentKeyID(conn, userID)
		wrap := common.envelopeV3Wrap(owned[len(envelope):], index)
		serverTestWrapV3(wrap, userID, keyID, u8(userID))
	}
	storing := forwarderID > 0 ? forwarderID : senderID
	request := common.DatabaseStoreRoomKeyEnvelopeRequest {
		senderId         = senderID,
		roomId           = roomID,
		epoch            = epoch,
		chainId          = chainID,
		envelope         = owned,
		forwarderId      = forwarderID,
		coreLength       = len(envelope),
		logHash          = databaseTestRoomLogHash(conn, roomID, epoch),
		deviceKey        = common.DevicePublicKeyBytes(databaseTestAccountKey(conn, senderID)),
		sessionDeviceKey = common.DevicePublicKeyBytes(databaseTestAccountKey(conn, storing)),
		signer           = databaseTestAccountSigner(conn, storing),
	}
	defer IPC__database_query_request_deinit(request)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
	assert(response.success && ok, fmt.tprintf("expected the store to run: %s", response.message))
	if result.outcome == .Stored {
		assert(
			string(result.stored.envelope) == string(envelope) &&
			len(result.recipients) == len(recipients) &&
			result.stored.forwarderId == forwarderID &&
			string(result.wraps) == string(owned[len(envelope):]),
			"expected the stored core, its recipients, its forwarder and its wraps back",
		)
	}
	return result.outcome, result.stored.id
}

// The fetched wrap's position and path lead to the root of the wraps as the sender sent them,
// which the test takes from the stored leaf hashes.
@(private = "file")
roomKeysTestPathCheck :: proc(conn: pg.Conn, envelope: common.RoomKeyEnvelope) {
	hashesHex := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT encode(wrap_hashes, 'hex') FROM room_key_envelopes WHERE id = %d",
			envelope.id,
		),
	)
	hashes := make([]u8, len(hashesHex) / 2, context.temp_allocator)
	assert(
		common.decodeHexIntoBuffer(hashesHex, hashes),
		fmt.tprintf("expected envelope %d's leaf hashes", envelope.id),
	)
	tree: common.EnvelopeTree
	assert(common.EnvelopeTree_build(&tree, hashes), "expected a tree of the leaf hashes")
	leaf: [common.ENVELOPE_TREE_HASH_SIZE]u8
	common.envelopeV3LeafHashes(envelope.wrap, leaf[:])
	root, pathOK := common.envelopeTreePathRoot(
		common.EnvelopeTreeHash(leaf),
		int(envelope.wrapPosition),
		len(hashes) / common.ENVELOPE_TREE_HASH_SIZE,
		envelope.wrapPath,
	)
	assert(
		pathOK && root == common.EnvelopeTree_root(&tree),
		fmt.tprintf("expected envelope %d's wrap to lead to its root", envelope.id),
	)
}

// The IDs of the envelopes userID fetches, "id:epoch:sender,…" (":fFORWARDER" after a forward),
// or "refused".
@(private = "file")
roomKeysTestFetch :: proc(conn: pg.Conn, userID, roomID: int, sinceEpoch := 0) -> string {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseFetchRoomKeysRequest {
			userId = userID,
			roomId = roomID,
			sinceEpoch = sinceEpoch,
			reader = databaseTestReader(conn, userID),
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseFetchRoomKeysResult)
	assert(response.success && ok, fmt.tprintf("expected the fetch to run: %s", response.message))
	if !result.isMember {
		return "refused"
	}
	builder := strings.builder_make(context.temp_allocator)
	for envelope, index in result.envelopes {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		fmt.sbprintf(&builder, "%d:%d:%d", envelope.id, envelope.epoch, envelope.senderId)
		if envelope.forwarderId > 0 {
			fmt.sbprintf(&builder, ":f%d", envelope.forwarderId)
		}
		// A row comes with the requester's own wrap only: a version 3 one with its position and
		// path to the root of the envelope's wraps, a version 2 one (":v2") without them. A
		// version 1 row (":v1", no wraps rows) comes with none.
		if len(envelope.wrap) == common.ENVELOPE_V3_WRAP_SIZE {
			assert(
				common.envelopeV3WrapUserID(envelope.wrap) == userID &&
				envelope.wrap[100] == u8(userID),
				fmt.tprintf("expected user %d's own wrap of envelope %d", userID, envelope.id),
			)
			roomKeysTestPathCheck(conn, envelope)
		} else if len(envelope.wrap) == common.ENVELOPE_V2_WRAP_SIZE {
			assert(
				common.envelopeV2WrapUserID(envelope.wrap) == userID &&
				envelope.wrapPosition == 0 &&
				len(envelope.wrapPath) == 0,
				fmt.tprintf("expected user %d's own old wrap of %d", userID, envelope.id),
			)
			strings.write_string(&builder, ":v2")
		} else {
			assert(len(envelope.wrap) == 0, "expected a whole wrap or none")
			strings.write_string(&builder, ":v1")
		}
	}
	return strings.to_string(builder)
}

@(private = "file")
roomKeysTestRequestAllowed :: proc(
	conn: pg.Conn,
	requesterID, roomID, epoch, senderID: int,
	chainID: common.ChainID,
) -> bool {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseRoomKeyRequestCheckRequest {
			requesterId = requesterID,
			roomId = roomID,
			epoch = epoch,
			senderId = senderID,
			chainId = chainID,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomKeyRequestCheckResult)
	assert(response.success && ok, fmt.tprintf("expected the check to run: %s", response.message))
	return result.allowed
}

// The full check result: whether it may go out, whether the room has Full history, and the
// members asked ("id,id", temp).
@(private = "file")
roomKeysTestRequestCheck :: proc(
	conn: pg.Conn,
	requesterID, roomID, epoch, senderID: int,
	chainID: common.ChainID,
) -> (
	allowed: bool,
	fullHistory: bool,
	members: string,
) {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseRoomKeyRequestCheckRequest {
			requesterId = requesterID,
			roomId = roomID,
			epoch = epoch,
			senderId = senderID,
			chainId = chainID,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomKeyRequestCheckResult)
	assert(response.success && ok, fmt.tprintf("expected the check to run: %s", response.message))
	builder := strings.builder_make(context.temp_allocator)
	for userID, index in result.memberUserIDs {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		fmt.sbprintf(&builder, "%d", userID)
	}
	return result.allowed, result.fullHistory, strings.to_string(builder)
}

@(test)
testRoomSenderChainStatementsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "room_keys")
	alice := databaseAdminTestUser(conn, "keys-alice")
	bob := databaseAdminTestUser(conn, "keys-bob")
	carol := databaseAdminTestUser(conn, "keys-carol")
	dave := databaseAdminTestUser(conn, "keys-dave")
	secret := roomKeysTestRoom(conn, "keys-secret", true, {alice, bob})
	plain := roomKeysTestRoom(conn, "keys-plain", false, {alice, bob})
	sealed := []u8{1, 2, 3, 4, 5, 6, 7, 8}
	idOne := common.ClientMessageID(roomKeysTestFill(1))
	idTwo := common.ClientMessageID(roomKeysTestFill(2))
	idThree := common.ClientMessageID(roomKeysTestFill(3))
	chain := common.ChainID(roomKeysTestFill(40))

	// Messages: plaintext is refused in the encrypted room and sealed bytes in the other; a
	// stale epoch and a non-member are refused; the first sealed message at the log version
	// is stored.
	refusedPlain := roomKeysTestPost(conn, secret, alice, "readable")
	assert(refusedPlain.encryptedRoom, "expected plaintext refused in the encrypted room")
	refusedSealed := roomKeysTestPost(conn, plain, alice, "", sealed, idOne, 2, chain, 0)
	assert(refusedSealed.notEncrypted, "expected sealed bytes refused in an unencrypted room")
	stale := roomKeysTestPost(conn, secret, alice, "", sealed, idOne, 1, chain, 0)
	assert(stale.isMember && stale.staleEpoch, "expected epoch 1 refused at log version 2")
	ahead := roomKeysTestPost(conn, secret, alice, "", sealed, idOne, 3, chain, 0)
	assert(ahead.staleEpoch, "expected epoch 3 refused at log version 2")
	outsider := roomKeysTestPost(conn, secret, carol, "", sealed, idOne, 2, chain, 0)
	assert(!outsider.isMember, "expected carol, not a member, refused")
	stored := roomKeysTestPost(conn, secret, alice, "", sealed, idOne, 2, chain, 0)
	assert(
		stored.isMember &&
		!stored.staleEpoch &&
		!stored.duplicate &&
		stored.storedMessage.id > 0 &&
		stored.storedMessage.clientMessageId == idOne,
		fmt.tprintf("expected the sealed message stored, got %v", stored),
	)
	// A reused client message ID, and a reused chain index under a new ID, store nothing.
	again := roomKeysTestPost(conn, secret, alice, "", sealed, idOne, 2, chain, 1)
	assert(again.duplicate, "expected a reused client message ID refused")
	reused := roomKeysTestPost(conn, secret, alice, "", sealed, idTwo, 2, chain, 0)
	assert(reused.duplicate, "expected a reused chain index refused")
	// bob's index 0 of his own chain with the same chain ID is his own, not alice's.
	bobs := roomKeysTestPost(conn, secret, bob, "", sealed, idTwo, 2, chain, 0)
	assert(bobs.storedMessage.id > 0, "expected bob's message stored")
	next := roomKeysTestPost(conn, secret, alice, "", sealed, idThree, 2, chain, 1)
	assert(next.storedMessage.id > 0, "expected alice's next index stored")
	row := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT content || '|' || encode(sealed, 'hex') || '|' || epoch || '|' || " +
			"chain_index FROM chat_messages WHERE id = %d",
			stored.storedMessage.id,
		),
	)
	assert(row == "|0102030405060708|2|0", fmt.tprintf("expected the row as sent, got %q", row))

	// History returns the sealed bytes and the client message ID unchanged.
	{
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRoomHistoryRequest{roomId = secret, userId = bob, limit = 50},
		)
		defer IPC__database_query_response_deinit(response)
		history, ok := response.result.(common.DatabaseRoomHistoryResult)
		assert(response.success && ok && history.isMember, "expected bob's history")
		assert(len(history.messages) == 3, fmt.tprintf("expected 3, got %d", len(history.messages)))
		first := history.messages[0]
		assert(
			first.id == stored.storedMessage.id &&
			first.content == "" &&
			first.clientMessageId == idOne &&
			string(first.sealed) == string(sealed),
			fmt.tprintf("expected the sealed message unchanged in history, got %v", first),
		)
	}
	// Plaintext rows in other rooms carry no sealed bytes, but a client message ID and their
	// sender's signature (protocol 22).
	plainStored := roomKeysTestPost(conn, plain, bob, "hello")
	assert(plainStored.storedMessage.id > 0, "expected a plaintext message stored")
	{
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRoomHistoryRequest{roomId = plain, userId = bob, limit = 50},
		)
		defer IPC__database_query_response_deinit(response)
		history, _ := response.result.(common.DatabaseRoomHistoryResult)
		assert(
			len(history.messages) == 1 &&
			history.messages[0].content == "hello" &&
			history.messages[0].sealed == nil &&
			common.clientMessageIDIsSet(history.messages[0].clientMessageId) &&
			history.messages[0].signature == DATABASE_TEST_SIGNATURE,
			"expected the plaintext message with its ID and signature and no sealed fields",
		)
	}

	// Envelopes: alice's chain to both members at the log version is stored; a wrap for carol,
	// an older or newer epoch for a new chain, a non-member sender and an unencrypted room are
	// refused.
	envelope := []u8{9, 8, 7, 6}
	outcome, first := roomKeysTestStore(conn, secret, alice, 2, chain, {alice, bob}, envelope)
	assert(outcome == .Stored && first > 0, fmt.tprintf("expected stored, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, secret, alice, 2, chain, {alice, carol}, envelope)
	assert(outcome == .WrongRecipients, fmt.tprintf("expected a wrap for carol refused, got %v",
		outcome))
	otherChain := common.ChainID(roomKeysTestFill(41))
	outcome, _ = roomKeysTestStore(conn, secret, alice, 1, otherChain, {alice, bob}, envelope)
	assert(outcome == .StaleEpoch, fmt.tprintf("expected epoch 1 refused, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, secret, alice, 3, otherChain, {alice, bob}, envelope)
	assert(outcome == .StaleEpoch, fmt.tprintf("expected epoch 3 refused, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, secret, carol, 2, otherChain, {alice, bob}, envelope)
	assert(outcome == .NotMember, fmt.tprintf("expected carol refused, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, plain, alice, 2, otherChain, {alice, bob}, envelope)
	assert(outcome == .NotEncrypted, fmt.tprintf("expected the plain room refused, got %v",
		outcome))
	outcome, _ = roomKeysTestStore(conn, 999999, alice, 2, otherChain, {alice}, envelope)
	assert(outcome == .NotMember, fmt.tprintf("expected an unknown room refused, got %v", outcome))

	// The log moves on: a re-seal of the stored epoch 2 chain for bob is accepted, a new chain
	// at epoch 2 is not, and messages at epoch 2 are now stale.
	databaseAdminTestValue(
		conn,
		fmt.tprintf("UPDATE rooms SET log_version = 3 WHERE id = %d RETURNING id::text", secret),
	)
	reseal: int
	outcome, reseal = roomKeysTestStore(conn, secret, alice, 2, chain, {bob}, envelope)
	assert(outcome == .Stored, fmt.tprintf("expected the re-seal stored, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, secret, alice, 2, otherChain, {bob}, envelope)
	assert(outcome == .StaleEpoch, fmt.tprintf("expected an unknown old chain refused, got %v",
		outcome))
	late := roomKeysTestPost(
		conn,
		secret,
		alice,
		"",
		sealed,
		common.ClientMessageID(roomKeysTestFill(4)),
		2,
		chain,
		2,
	)
	assert(late.staleEpoch, "expected an epoch 2 message refused at log version 3")

	// Fetch: each member gets the envelopes with a wrap for it, sinceEpoch filters, carol is
	// refused until a row behind the server's back makes her a member, and then gets nothing.
	expectedBob := fmt.tprintf("%d:2:%d,%d:2:%d", first, alice, reseal, alice)
	got := roomKeysTestFetch(conn, bob, secret)
	assert(got == expectedBob, fmt.tprintf("expected bob's %q, got %q", expectedBob, got))
	expectedAlice := fmt.tprintf("%d:2:%d", first, alice)
	got = roomKeysTestFetch(conn, alice, secret)
	assert(got == expectedAlice, fmt.tprintf("expected alice's %q, got %q", expectedAlice, got))
	got = roomKeysTestFetch(conn, bob, secret, 3)
	assert(got == "", fmt.tprintf("expected nothing from epoch 3, got %q", got))
	got = roomKeysTestFetch(conn, carol, secret)
	assert(got == "refused", fmt.tprintf("expected carol refused, got %q", got))
	databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) RETURNING user_id::text",
			secret,
			carol,
		),
	)
	got = roomKeysTestFetch(conn, carol, secret)
	assert(got == "", fmt.tprintf("expected no envelope for carol, got %q", got))

	// Key requests: allowed for members about a stored chain of a member.
	assert(
		roomKeysTestRequestAllowed(conn, bob, secret, 2, alice, chain),
		"expected bob's request allowed",
	)
	assert(
		!roomKeysTestRequestAllowed(conn, bob, secret, 2, alice, otherChain),
		"expected a request for an unknown chain refused",
	)
	assert(
		!roomKeysTestRequestAllowed(conn, bob, secret, 4, alice, chain),
		"expected a request naming the wrong epoch refused",
	)
	assert(
		!roomKeysTestRequestAllowed(conn, dave, secret, 2, alice, chain),
		"expected dave, not a member, refused",
	)
	assert(
		!roomKeysTestRequestAllowed(conn, bob, plain, 2, alice, chain),
		"expected a request in an unencrypted room refused",
	)
	// Deleting the room takes its envelopes and messages with it.
	databaseAdminTestValue(
		conn,
		fmt.tprintf("DELETE FROM rooms WHERE id = %d RETURNING id::text", secret),
	)
	left := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT ((SELECT count(*) FROM room_key_envelopes WHERE room_id = %d) + " +
			"(SELECT count(*) FROM chat_messages WHERE room_id = %d))::text",
			secret,
			secret,
		),
	)
	assert(left == "0", fmt.tprintf("expected the room's rows gone, got %q", left))
}

@(test)
testRoomSenderChainsMigrationUpgradesVersion7AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "room_keys_v7")

	// A database a version 7 server migrated and used.
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:7])
	databaseDefaultRoomTestExec(conn, "fill version 7 schema", DATABASE_MIGRATION_TEST_RC1_ROWS_SQL)
	databaseDefaultRoomTestExec(
		conn,
		"an encrypted room",
		"UPDATE rooms SET access = 3, history_visibility = 1, encrypted = true, " +
		"log_version = 1 WHERE id = 2",
	)
	before := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	markersBefore := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_MARKERS_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:8])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 7, version = 8},
		fmt.tprintf("expected only migration 8 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:8])
	after := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	assert(
		after == before,
		fmt.tprintf("expected every row intact:\nbefore %q\nafter  %q", before, after),
	)
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_MARKERS_SQL) == markersBefore,
		"expected the read markers intact",
	)
	plain := databaseMigrationTestValue(
		conn,
		"SELECT count(*)::text FROM chat_messages WHERE sealed IS NULL AND " +
		"client_message_id IS NULL AND epoch IS NULL AND chain_id IS NULL " +
		"AND chain_index IS NULL",
	)
	assert(plain == "2", fmt.tprintf("expected both old messages plaintext, got %q", plain))
	empty := databaseMigrationTestValue(conn, "SELECT count(*)::text FROM room_key_envelopes")
	assert(empty == "0", "expected no envelopes yet")
	// The checks hold: a sealed row needs its fields and an empty content, a plaintext row its
	// content, and an envelope a positive epoch.
	probes := [?]string {
		"INSERT INTO chat_messages (room_id, sender_user_id, content, sealed) " +
		"VALUES (2, 1, '', '\\x01')",
		"INSERT INTO chat_messages (room_id, sender_user_id, content) VALUES (2, 1, '')",
		"INSERT INTO chat_messages (room_id, sender_user_id, content, sealed, " +
		"client_message_id, epoch, chain_id, chain_index) VALUES (2, 1, 'text', '\\x01', " +
		"'\\x00112233445566778899aabbccddeeff', 1, '\\x00112233445566778899aabbccddeeff', 0)",
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope) VALUES (2, 0, 1, " +
		"'\\x00112233445566778899aabbccddeeff', '{1}', '\\x01')",
	}
	for probe in probes {
		refused := databaseMigrationTestValue(
			conn,
			fmt.tprintf(
				"DO $$ BEGIN %s; RAISE EXCEPTION 'accepted'; EXCEPTION WHEN check_violation " +
				"THEN NULL; END $$; SELECT 'refused'",
				probe,
			),
		)
		assert(refused == "refused", fmt.tprintf("expected the checks to refuse %q", probe))
	}
	accepted := databaseMigrationTestValue(
		conn,
		"INSERT INTO chat_messages (room_id, sender_user_id, content, sealed, " +
		"client_message_id, epoch, chain_id, chain_index) VALUES (2, 1, '', '\\x01', " +
		"'\\x00112233445566778899aabbccddeeff', 1, '\\x00112233445566778899aabbccddeeff', 0) " +
		"RETURNING 'stored'",
	)
	assert(accepted == "stored", "expected a complete sealed row accepted")
}

@(test)
testRoomSenderChainsMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[7]
	assert(
		migration.version == 8 && migration.name == "room sender chains",
		fmt.tprintf("expected migration 8 to be the room sender chains, got %v", migration),
	)
	for required in ([]string {
			"ADD COLUMN client_message_id BYTEA NULL",
			"ADD COLUMN sealed BYTEA NULL",
			"chat_messages_sender_client_message_id",
			"chat_messages_sender_chain_index",
			"CREATE TABLE room_key_envelopes",
			"room_key_envelopes_by_room_id_and_epoch",
		}) {
		assert(
			strings.contains(migration.sql, required),
			fmt.tprintf("expected migration 8 to contain %q", required),
		)
	}
	assert(
		!strings.contains(migration.sql, "DROP TABLE") &&
		!strings.contains(migration.sql, "DROP COLUMN"),
		"expected migration 8 to drop no table or column",
	)
}

// Protocol 20 (migration 9, design 6.6): forwards are stored only in Full history encrypted
// rooms, from members to members, for a chain already stored, once per recipient; the fetch
// returns them with their forwarder; a key request in a Full history room asks every member.
@(test)
testRoomKeyForwardStatementsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "room_key_forwards")
	alice := databaseAdminTestUser(conn, "fwd-alice")
	bob := databaseAdminTestUser(conn, "fwd-bob")
	carol := databaseAdminTestUser(conn, "fwd-carol")
	dave := databaseAdminTestUser(conn, "fwd-dave")
	erin := databaseAdminTestUser(conn, "fwd-erin")
	full := roomKeysTestRoom(conn, "fwd-full", true, {alice, bob})
	fromJoin := roomKeysTestRoom(conn, "fwd-from-join", true, {alice, bob}, 1)
	plain := roomKeysTestRoom(conn, "fwd-plain", false, {alice, bob})
	chain := common.ChainID(roomKeysTestFill(70))
	envelope := []u8{4, 5, 6}
	for room in ([]int{full, fromJoin}) {
		outcome, _ := roomKeysTestStore(conn, room, alice, 2, chain, {alice, bob}, envelope)
		assert(outcome == .Stored, fmt.tprintf("expected alice's chain stored, got %v", outcome))
	}
	// carol and dave join at epoch 3; erin never does.
	for room in ([]int{full, fromJoin}) {
		databaseAdminTestValue(
			conn,
			fmt.tprintf("UPDATE rooms SET log_version = 3 WHERE id = %d RETURNING id::text", room),
		)
		for userID in ([]int{carol, dave}) {
			databaseAdminTestValue(
				conn,
				fmt.tprintf(
					"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) " +
					"RETURNING user_id::text",
					room,
					userID,
				),
			)
		}
	}

	// bob forwards alice's epoch 2 chain to carol: stored with bob as forwarder.
	forward := []u8{7, 7, 7}
	outcome, forwardID := roomKeysTestStore(conn, full, alice, 2, chain, {carol}, forward, bob)
	assert(outcome == .Stored && forwardID > 0, fmt.tprintf("expected stored, got %v", outcome))
	row := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT sender_user_id || ':' || forwarder_user_id || ':' || " +
			"array_to_string(recipient_user_ids, ',') || ':' || encode(envelope, 'hex') " +
			"FROM room_key_envelopes WHERE id = %d",
			forwardID,
		),
	)
	expectedRow := fmt.tprintf("%d:%d:%d:070707", alice, bob, carol)
	assert(row == expectedRow, fmt.tprintf("expected the forward row %q, got %q", expectedRow, row))
	// The first forward wins: dave's later one, and bob's again, are dropped.
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {carol}, forward, dave)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected dave's forward dropped, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {carol}, forward, bob)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected a repeat dropped, got %v", outcome))
	// bob already holds the chain from alice's distribution: no forward to him either.
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {bob}, forward, dave)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected bob's wrap to count, got %v", outcome))
	// Any member may forward what it holds to a member without it: carol passes it to dave.
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {dave}, forward, carol)
	assert(outcome == .Stored, fmt.tprintf("expected carol's forward to dave, got %v", outcome))

	// Refusals: a From join room, a non-member forwarder or recipient, an unknown chain, an
	// epoch past the log, and an unencrypted room.
	outcome, _ = roomKeysTestStore(conn, fromJoin, alice, 2, chain, {carol}, forward, bob)
	assert(outcome == .NotFullHistory, fmt.tprintf("expected From join refused, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {carol}, forward, erin)
	assert(outcome == .NotMember, fmt.tprintf("expected erin refused, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {erin}, forward, bob)
	assert(outcome == .WrongRecipients, fmt.tprintf("expected a wrap for erin refused, got %v",
		outcome))
	otherChain := common.ChainID(roomKeysTestFill(71))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, otherChain, {carol}, forward, bob)
	assert(outcome == .StaleEpoch, fmt.tprintf("expected an unknown chain refused, got %v",
		outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 4, chain, {carol}, forward, bob)
	assert(outcome == .StaleEpoch, fmt.tprintf("expected epoch 4 refused, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, plain, alice, 2, chain, {carol}, forward, bob)
	assert(outcome == .NotEncrypted, fmt.tprintf("expected the plain room refused, got %v",
		outcome))
	// Forwards are only rows of the Full history room.
	counts := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT count(*) FILTER (WHERE room_id = %d) || '/' || count(*) " +
			"FROM room_key_envelopes WHERE forwarder_user_id IS NOT NULL " +
			"AND room_id IN (%d, %d, %d)",
			full,
			full,
			fromJoin,
			plain,
		),
	)
	assert(counts == "2/2", fmt.tprintf("expected 2 forwards, both in the Full room: %q", counts))

	// carol fetches the forward with its forwarder; bob still sees only the distribution.
	got := roomKeysTestFetch(conn, carol, full)
	expected := fmt.tprintf("%d:2:%d:f%d", forwardID, alice, bob)
	assert(got == expected, fmt.tprintf("expected carol's %q, got %q", expected, got))
	got = roomKeysTestFetch(conn, bob, full)
	assert(!strings.contains(got, ":f"), fmt.tprintf("expected no forward for bob, got %q", got))

	// Key requests: in the Full room every member is asked, even after the sender left, and the
	// requester too (protocol 55: it may have other devices; the router leaves out the one that
	// asks). In the From join room only the sender, who must still be a member.
	allowed, fullHistory, members := roomKeysTestRequestCheck(conn, carol, full, 2, alice, chain)
	expectedMembers := fmt.tprintf("%d,%d,%d,%d", alice, bob, carol, dave)
	assert(
		allowed && fullHistory && members == expectedMembers,
		fmt.tprintf("expected %q asked in the Full room, got %v %v %q",
			expectedMembers, allowed, fullHistory, members),
	)
	allowed, fullHistory, members = roomKeysTestRequestCheck(
		conn,
		carol,
		fromJoin,
		2,
		alice,
		chain,
	)
	assert(allowed && !fullHistory && members == "", "expected only the sender in From join")
	for room in ([]int{full, fromJoin}) {
		databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"DELETE FROM room_members WHERE room_id = %d AND user_id = %d " +
				"RETURNING user_id::text",
				room,
				alice,
			),
		)
	}
	allowed, fullHistory, members = roomKeysTestRequestCheck(conn, carol, full, 2, alice, chain)
	expectedMembers = fmt.tprintf("%d,%d,%d", bob, carol, dave)
	assert(
		allowed && fullHistory && members == expectedMembers,
		fmt.tprintf("expected the others asked after alice left, got %q", members),
	)
	allowed, _, _ = roomKeysTestRequestCheck(conn, carol, fromJoin, 2, alice, chain)
	assert(!allowed, "expected a From join request refused once the sender left")
	allowed, _, members = roomKeysTestRequestCheck(conn, erin, full, 2, alice, chain)
	assert(!allowed && members == "", "expected erin, not a member, refused")
}

@(test)
testRoomKeyForwardsMigrationUpgradesVersion8AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "room_keys_v8")

	// A database a version 8 server migrated and used, with one stored distribution.
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:8])
	databaseDefaultRoomTestExec(conn, "fill version 8 schema", DATABASE_MIGRATION_TEST_RC1_ROWS_SQL)
	databaseDefaultRoomTestExec(
		conn,
		"an encrypted room with an envelope",
		"UPDATE rooms SET access = 3, history_visibility = 2, encrypted = true, " +
		"log_version = 1 WHERE id = 2; " +
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope) VALUES (2, 1, 1, " +
		"'\\x00112233445566778899aabbccddeeff', '{1,2}', '\\x01')",
	)
	before := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:9])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 8, version = 9},
		fmt.tprintf("expected only migration 9 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:9])
	after := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	assert(
		after == before,
		fmt.tprintf("expected every row intact:\nbefore %q\nafter  %q", before, after),
	)
	kept := databaseMigrationTestValue(
		conn,
		"SELECT count(*)::text FROM room_key_envelopes WHERE forwarder_user_id IS NULL",
	)
	assert(kept == "1", fmt.tprintf("expected the old envelope kept as a SenderKey, got %q", kept))
	// The check holds: a forwarder is positive and not the sender, with one recipient.
	probes := [?]string {
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, forwarder_user_id) VALUES (2, 1, 1, " +
		"'\\x00112233445566778899aabbccddeeff', '{2}', '\\x01', 1)",
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, forwarder_user_id) VALUES (2, 1, 1, " +
		"'\\x00112233445566778899aabbccddeeff', '{2,3}', '\\x01', 2)",
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, forwarder_user_id) VALUES (2, 1, 1, " +
		"'\\x00112233445566778899aabbccddeeff', '{2}', '\\x01', 0)",
	}
	for probe in probes {
		refused := databaseMigrationTestValue(
			conn,
			fmt.tprintf(
				"DO $$ BEGIN %s; RAISE EXCEPTION 'accepted'; EXCEPTION WHEN check_violation " +
				"THEN NULL; END $$; SELECT 'refused'",
				probe,
			),
		)
		assert(refused == "refused", fmt.tprintf("expected the check to refuse %q", probe))
	}
	accepted := databaseMigrationTestValue(
		conn,
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, forwarder_user_id) VALUES (2, 1, 1, " +
		"'\\x00112233445566778899aabbccddeeff', '{3}', '\\x01', 2) RETURNING 'stored'",
	)
	assert(accepted == "stored", "expected a forward with one recipient accepted")
}

@(test)
testRoomKeyForwardsMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[8]
	assert(
		migration.version == 9 && migration.name == "room key forwards",
		fmt.tprintf("expected migration 9 to be the room key forwards, got %v", migration),
	)
	assert(
		strings.contains(migration.sql, "ADD COLUMN forwarder_user_id BIGINT NULL") &&
		strings.contains(migration.sql, "room_key_envelopes_forward_check"),
		"expected migration 9 to add the forwarder column and its check",
	)
	assert(
		!strings.contains(migration.sql, "DROP TABLE") &&
		!strings.contains(migration.sql, "DROP COLUMN"),
		"expected migration 9 to drop no table or column",
	)
}

// Protocol 34 (#78): whether userID's reject of envelopeID took it off the wraps, and whether
// that deleted the row.
@(private = "file")
roomKeysTestReject :: proc(conn: pg.Conn, userID, envelopeID: int) -> (rejected, deleted: bool) {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseRejectRoomKeyEnvelopeRequest {
			userId = userID,
			envelopeId = envelopeID,
			reader = databaseTestReader(conn, userID),
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRejectRoomKeyEnvelopeResult)
	assert(response.success && ok, fmt.tprintf("expected the reject to run: %s", response.message))
	return result.rejected, result.deleted
}

// Moves the time of userID's stored encryption key by offset (an SQL interval) from now, so a
// wrap stored in this transaction reads as made before or after the key. The key stays the same,
// as when an account signs its keys again.
@(private = "file")
roomKeysTestKeyChangedAt :: proc(conn: pg.Conn, userID: int, offset: string) {
	databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"UPDATE user_encryption_keys SET updated_at = now() + interval '%s' " +
			"WHERE user_id = %d RETURNING user_id::text",
			offset,
			userID,
		),
	)
}

// A row as protocol 40 to 48 stored it: version 2 wraps, which name no key.
@(private = "file")
roomKeysTestStoreOldWraps :: proc(
	conn: pg.Conn,
	roomID, senderID, epoch: int,
	chainID: common.ChainID,
	recipients: []int,
) -> int {
	chain := chainID
	chainHex := common.encodeBytesToHex(chain[:])
	defer delete(chainHex)
	ids := strings.builder_make(context.temp_allocator)
	for userID, index in recipients {
		if index > 0 {
			strings.write_byte(&ids, ',')
		}
		strings.write_int(&ids, userID)
	}
	value := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
			"recipient_user_ids, envelope) VALUES (%d, %d, %d, decode('%s', 'hex'), " +
			"ARRAY[%s]::bigint[], decode('020201', 'hex')) RETURNING id::text",
			roomID,
			epoch,
			senderID,
			chainHex,
			strings.to_string(ids),
		),
	)
	envelopeID, ok := databaseParseTestInt(value)
	assert(ok, fmt.tprintf("expected the old envelope stored, got %q", value))
	for userID in recipients {
		wrap: [common.ENVELOPE_V2_WRAP_SIZE]u8
		endian.unchecked_put_u64le(wrap[:8], u64(userID))
		wrapHex := common.encodeBytesToHex(wrap[:])
		defer delete(wrapHex)
		databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap) " +
				"VALUES (%d, %d, decode('%s', 'hex')) RETURNING user_id::text",
				envelopeID,
				userID,
				wrapHex,
			),
		)
	}
	return envelopeID
}

// Protocol 34 (#78): a recipient rejects its copy of a forward (the row goes, and the next
// forward is stored) or of a SenderKey envelope with other wraps (only its ID leaves the
// wraps); nobody rejects an envelope without a wrap for it or of its own chain. Which wraps
// block a forward: since protocol 49 those that name a current key of the recipient, however
// often the account signed it again; of older wraps, which name none, those stored since the
// recipient's current key.
@(test)
testRoomKeyRejectAndStaleWrapsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "room_key_rejects")
	alice := databaseAdminTestUser(conn, "rej-alice")
	bob := databaseTestAccount(conn, "rej-bob").userID
	carol := databaseAdminTestUser(conn, "rej-carol")
	dave := databaseAdminTestUser(conn, "rej-dave")
	erin := databaseAdminTestUser(conn, "rej-erin")
	full := roomKeysTestRoom(conn, "rej-full", true, {alice, bob})
	chain := common.ChainID(roomKeysTestFill(90))
	outcome, distributionID := roomKeysTestStore(
		conn,
		full,
		alice,
		2,
		chain,
		{alice, bob},
		[]u8{1, 2, 3},
	)
	assert(outcome == .Stored, fmt.tprintf("expected alice's chain stored, got %v", outcome))
	databaseAdminTestValue(
		conn,
		fmt.tprintf("UPDATE rooms SET log_version = 3 WHERE id = %d RETURNING id::text", full),
	)
	for userID in ([]int{carol, dave}) {
		databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) " +
				"RETURNING user_id::text",
				full,
				userID,
			),
		)
	}

	// bob's bogus forward to carol comes first; dave's good one is dropped.
	bogusID: int
	outcome, bogusID = roomKeysTestStore(conn, full, alice, 2, chain, {carol}, []u8{6, 6, 6}, bob)
	assert(outcome == .Stored, fmt.tprintf("expected bob's forward stored, got %v", outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {carol}, []u8{7, 7, 7}, dave)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected dave's dropped, got %v", outcome))

	// Only carol may reject it: not erin (no member), dave (no wrap) or alice (the sender).
	for userID in ([]int{erin, dave, alice}) {
		rejected, _ := roomKeysTestReject(conn, userID, bogusID)
		assert(!rejected, fmt.tprintf("expected user %d's reject of carol's copy refused", userID))
	}
	rejected, deleted := roomKeysTestReject(conn, carol, 999999)
	assert(!rejected && !deleted, "expected a reject of a missing envelope to change nothing")
	rejected, deleted = roomKeysTestReject(conn, carol, bogusID)
	assert(rejected && deleted, "expected carol's reject to delete her copy")
	rejected, _ = roomKeysTestReject(conn, carol, bogusID)
	assert(!rejected, "expected a second reject of the same copy to change nothing")
	got := roomKeysTestFetch(conn, carol, full)
	assert(got == "", fmt.tprintf("expected carol to fetch nothing after the reject, got %q", got))
	// The next forward is stored now.
	goodID: int
	outcome, goodID = roomKeysTestStore(conn, full, alice, 2, chain, {carol}, []u8{7, 7, 7}, dave)
	assert(outcome == .Stored, fmt.tprintf("expected dave's forward stored now, got %v", outcome))
	got = roomKeysTestFetch(conn, carol, full)
	expected := fmt.tprintf("%d:2:%d:f%d", goodID, alice, dave)
	assert(got == expected, fmt.tprintf("expected carol's %q, got %q", expected, got))

	// A SenderKey envelope (a decision of #78): bob rejects alice's distribution, which keeps
	// alice's wrap; alice cannot reject her own.
	rejected, _ = roomKeysTestReject(conn, alice, distributionID)
	assert(!rejected, "expected alice's reject of her own chain's envelope refused")
	rejected, deleted = roomKeysTestReject(conn, bob, distributionID)
	assert(rejected && !deleted, "expected bob taken off alice's distribution, the row kept")
	wraps := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT array_to_string(recipient_user_ids, ',') FROM room_key_envelopes " +
			"WHERE id = %d",
			distributionID,
		),
	)
	assert(wraps == fmt.tprintf("%d", alice), fmt.tprintf("expected alice's wrap, got %q", wraps))
	got = roomKeysTestFetch(conn, bob, full)
	assert(got == "", fmt.tprintf("expected bob to fetch nothing now, got %q", got))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {bob}, []u8{8, 8, 8}, carol)
	assert(outcome == .Stored, fmt.tprintf("expected carol's forward to bob, got %v", outcome))

	// A wrap for bob's current key is held, also after bob signed the same key again.
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {bob}, []u8{9, 9, 9}, dave)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected bob's current wrap held, got %v",
		outcome))
	roomKeysTestKeyChangedAt(conn, bob, "1 hour")
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {bob}, []u8{9, 9, 9}, dave)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected the same key signed again held, got %v",
		outcome))
	// Once bob has another key, the wrap for the old one is no longer held: a forward to the new
	// key is stored, and a forward that still names the old one is refused by name.
	oldBobKey := databaseTestCurrentKeyID(conn, bob)
	databaseTestPublishKeys(conn, bob, serverTestKeys())
	newBobKey := databaseTestCurrentKeyID(conn, bob)
	assert(newBobKey != oldBobKey, "expected bob's new key to have another name")
	outcome, _ = roomKeysTestStore(
		conn,
		full,
		alice,
		2,
		chain,
		{bob},
		[]u8{9, 9, 9},
		dave,
		{oldBobKey},
	)
	assert(outcome == .OutdatedKeys, fmt.tprintf("expected bob's old key refused, got %v",
		outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {bob}, []u8{9, 9, 9}, dave)
	assert(outcome == .Stored, fmt.tprintf("expected a forward to bob's new key stored, got %v",
		outcome))
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, chain, {bob}, []u8{9, 9, 9}, carol)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected the new key's wrap held, got %v",
		outcome))

	// Wraps from before protocol 49 name no key, so the times decide.
	oldChain := common.ChainID(roomKeysTestFill(91))
	roomKeysTestStoreOldWraps(conn, full, alice, 2, oldChain, {alice, carol})
	roomKeysTestKeyChangedAt(conn, carol, "-1 hour")
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, oldChain, {carol}, []u8{9, 9, 9}, bob)
	assert(outcome == .AlreadyHeld, fmt.tprintf("expected carol's old wrap held, got %v", outcome))
	roomKeysTestKeyChangedAt(conn, carol, "1 hour")
	outcome, _ = roomKeysTestStore(conn, full, alice, 2, oldChain, {carol}, []u8{9, 9, 9}, bob)
	assert(outcome == .Stored, fmt.tprintf("expected carol's stale old wrap ignored, got %v",
		outcome))
}

// The user IDs with a wraps row for envelopeID, "id,id" in ID order.
@(private = "file")
roomKeysTestWrapUsers :: proc(conn: pg.Conn, envelopeID: int) -> string {
	return databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT COALESCE(string_agg(user_id::text, ',' ORDER BY user_id), '') " +
			"FROM room_key_envelope_wraps WHERE envelope_id = %d",
			envelopeID,
		),
	)
}

// The store keeps the core in room_key_envelopes and one wraps row per recipient, in the same
// statement; a fetch gives each recipient the core, its own wrap and that wrap's path; a reject
// deletes the rejecting account's wrap (and the row's wraps with the row); rows stored before
// protocol 49 come as they were stored (version 2 without a path, version 1 without a wrap).
@(test)
testRoomKeyEnvelopeWrapsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "room_key_wraps")
	alice := databaseAdminTestUser(conn, "wraps-alice")
	bob := databaseAdminTestUser(conn, "wraps-bob")
	carol := databaseAdminTestUser(conn, "wraps-carol")
	dave := databaseAdminTestUser(conn, "wraps-dave")
	full := roomKeysTestRoom(conn, "wraps-full", true, {alice, bob, carol})
	chain := common.ChainID(roomKeysTestFill(70))
	core := []u8{0x03, 0x02, 0x01, 9, 9, 9}

	outcome, distributionID := roomKeysTestStore(
		conn,
		full,
		alice,
		2,
		chain,
		{alice, bob, carol},
		core,
	)
	assert(outcome == .Stored, fmt.tprintf("expected the distribution stored, got %v", outcome))
	storedCore := databaseAdminTestValue(
		conn,
		fmt.tprintf("SELECT encode(envelope, 'hex') FROM room_key_envelopes WHERE id = %d",
			distributionID),
	)
	assert(storedCore == "030201090909", fmt.tprintf("expected only the core, got %q", storedCore))
	users := roomKeysTestWrapUsers(conn, distributionID)
	expectedUsers := fmt.tprintf("%d,%d,%d", alice, bob, carol)
	assert(users == expectedUsers, fmt.tprintf("expected %q's wraps, got %q", expectedUsers, users))
	for userID in ([]int{alice, bob, carol}) {
		got := roomKeysTestFetch(conn, userID, full)
		expected := fmt.tprintf("%d:2:%d", distributionID, alice)
		assert(got == expected, fmt.tprintf("expected %q for %d, got %q", expected, userID, got))
	}

	// bob rejects his copy: his wrap goes, the row and the others' wraps stay.
	rejected, deleted := roomKeysTestReject(conn, bob, distributionID)
	assert(rejected && !deleted, "expected bob taken off the distribution")
	users = roomKeysTestWrapUsers(conn, distributionID)
	expectedUsers = fmt.tprintf("%d,%d", alice, carol)
	assert(users == expectedUsers, fmt.tprintf("expected %q's wraps left, got %q", expectedUsers,
		users))

	// A forward to dave (the room's history is Full) and its reject: the row and its wrap go
	// together.
	databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) RETURNING user_id::text",
			full,
			dave,
		),
	)
	forwardID: int
	outcome, forwardID = roomKeysTestStore(conn, full, alice, 2, chain, {dave}, core, carol)
	assert(outcome == .Stored, fmt.tprintf("expected carol's forward stored, got %v", outcome))
	assert(roomKeysTestWrapUsers(conn, forwardID) == fmt.tprintf("%d", dave), "dave's wrap")
	rejected, deleted = roomKeysTestReject(conn, dave, forwardID)
	assert(rejected && deleted, "expected dave's reject to delete the forward")
	assert(roomKeysTestWrapUsers(conn, forwardID) == "", "expected the forward's wrap gone")

	// A version 1 row (a whole envelope, no wraps rows) is fetched without a wrap.
	versionOne := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
			"recipient_user_ids, envelope) VALUES (%d, 1, %d, decode(repeat('71', 16), 'hex'), " +
			"ARRAY[%d]::bigint[], decode('0102', 'hex')) RETURNING id::text",
			full,
			alice,
			carol,
		),
	)
	versionTwo := roomKeysTestStoreOldWraps(
		conn,
		full,
		alice,
		1,
		common.ChainID(roomKeysTestFill(72)),
		{alice, carol},
	)
	got := roomKeysTestFetch(conn, carol, full)
	expected := fmt.tprintf(
		"%d:2:%d,%s:1:%d:v1,%d:1:%d:v2",
		distributionID,
		alice,
		versionOne,
		alice,
		versionTwo,
		alice,
	)
	assert(got == expected, fmt.tprintf("expected %q, got %q", expected, got))

	// A store whose wraps are not whole stores nothing.
	owned := make([]u8, len(core) + common.ENVELOPE_V3_WRAP_SIZE)
	copy(owned, core)
	request := common.DatabaseStoreRoomKeyEnvelopeRequest {
		senderId   = alice,
		roomId     = full,
		epoch      = 2,
		chainId    = chain,
		envelope   = owned,
		coreLength = len(core) - 1,
	}
	defer IPC__database_query_request_deinit(request)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
	assert(response.success && ok && result.outcome == .WrongRecipients,
		"expected the damaged wraps refused")
}

// Migration 22 (#247): a version 21 database's version 1 envelopes stay (no wraps rows), the
// raised size checks take what the old ones took, and the schema validates.
@(test)
testEnvelopeV2MigrationUpgradesVersion21AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "envelope_v21")
	_ = schema

	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:21])
	databaseDefaultRoomTestExec(
		conn,
		"fill version 21 schema",
		DATABASE_MIGRATION_TEST_SIGNED_ROWS_SQL +
		"; UPDATE rooms SET encrypted = true, access = 3, log_version = 1 WHERE id = 2; " +
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope) VALUES (2, 1, 1, decode(repeat('aa', 16), 'hex'), " +
		"ARRAY[1, 2]::bigint[], decode(repeat('01', 8192), 'hex')); " +
		"INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, " +
		"client_message_id, envelope) VALUES (1, 2, '', decode(repeat('05', 16), 'hex'), " +
		"decode(repeat('01', 8192), 'hex'))",
	)
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:22])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 21, version = 22},
		fmt.tprintf("expected only migration 22 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:22])
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL) == kept,
		"expected every account, room and membership intact",
	)
	rows := databaseMigrationTestValue(
		conn,
		"SELECT (SELECT count(*) FROM room_key_envelopes)::text || ',' || " +
		"(SELECT count(*) FROM room_key_envelope_wraps)::text || ',' || " +
		"(SELECT count(*) FROM direct_messages WHERE envelope IS NOT NULL)::text",
	)
	assert(rows == "1,0,1", fmt.tprintf("expected the version 1 rows kept unsplit, got %q", rows))
	// The raised bounds: a 16384-byte direct message envelope and a 12288-byte core fit.
	databaseDefaultRoomTestExec(
		conn,
		"store version 2 sizes",
		"INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, " +
		"client_message_id, envelope) VALUES (2, 1, '', decode(repeat('06', 16), 'hex'), " +
		"decode(repeat('02', 16384), 'hex')); " +
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope) VALUES (2, 1, 1, decode(repeat('bb', 16), 'hex'), " +
		"ARRAY[1]::bigint[], decode(repeat('02', 12288), 'hex'))",
	)
}

@(test)
testEnvelopeV2MigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[21]
	assert(
		migration.version == 22 && migration.name == "envelope v2",
		fmt.tprintf("expected migration 22 to be the envelope v2, got %v", migration),
	)
	assert(
		!strings.contains(migration.sql, "DROP TABLE") &&
		!strings.contains(migration.sql, "DROP COLUMN"),
		"expected migration 22 to drop no table or column",
	)
	for required in ([]string {
			"CREATE TABLE room_key_envelope_wraps",
			fmt.tprintf("octet_length(wrap) = %d", common.ENVELOPE_V2_WRAP_SIZE),
			"BETWEEN 1 AND 16384", // a whole direct message until protocol 54, now its core
			fmt.tprintf("BETWEEN 1 AND %d", common.SEALED_ENVELOPE_CORE_MAX_BYTES),
		}) {
		assert(
			strings.contains(migration.sql, required),
			fmt.tprintf("expected migration 22 to contain %q", required),
		)
	}
	assert(
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "room_key_envelope_wraps table") &&
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "envelope v2 size checks"),
		"expected schema validation to require migration 22's checks",
	)
}
