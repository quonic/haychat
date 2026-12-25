package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// Runs protocol 49's named keys (#85, forward secrecy design 7.1) against a real PostgreSQL when
// HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql): the database's name for a key
// is the clients' one; the four statements that store an envelope refuse one whose wrap names no
// current key of its account, name the account and store nothing; a real envelope for many
// members is stored and opens for each with what a fetch returns; and migration 27 on a version
// 25 database with version 1 and 2 envelopes. Each runs in a schema of its own that is rolled
// back.

@(private = "file")
NAMED_KEYS_TEST_SERVER_KEY :: common.IdentityPublicKeyBytes {
	0 = 0x49,
	31 = 0x01,
}

@(private = "file")
namedKeysTestID :: proc(fill: u8) -> (id: common.ClientMessageID) {
	for &value, index in id {
		value = fill + u8(index)
	}
	return
}

@(private = "file")
namedKeysTestCount :: proc(conn: pg.Conn, table: string) -> string {
	return databaseAdminTestValue(conn, fmt.tprintf("SELECT count(*)::text FROM %s", table))
}

// An encrypted room at log version 2 with members.
@(private = "file")
namedKeysTestRoom :: proc(conn: pg.Conn, name: string, members: []ServerTestAccount) -> int {
	value := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"INSERT INTO rooms (name, access, history_visibility, encrypted, log_version) " +
			"VALUES ('%s', 3, 2, true, 2) RETURNING id::text",
			name,
		),
	)
	roomID, ok := databaseParseTestInt(value)
	assert(ok, fmt.tprintf("expected room %s created, got %q", name, value))
	for member in members {
		databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) " +
				"RETURNING user_id::text",
				roomID,
				member.userID,
			),
		)
	}
	return roomID
}

// Seals sender's chain (or forwarder's copy of it, when set) for recipients and stores it. The
// caller frees the response.
@(private = "file")
namedKeysTestStoreChain :: proc(
	conn: pg.Conn,
	roomID, epoch: int,
	chainID: common.ChainID,
	sender: ServerTestAccount,
	recipients: []ServerTestAccount,
	forwarder: ^ServerTestAccount = nil,
) -> common.DatabaseQueryResponse {
	chainKey: common.ChainKey
	chainKey[0] = 7
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n: int
	err: common.E2EEError
	forwarderID := 0
	storing := forwarder == nil ? sender : forwarder^
	binding := common.RoomKeyBinding {
		logHash        = databaseTestRoomLogHash(conn, roomID, epoch),
		chainDeviceKey = common.DevicePublicKeyBytes(sender.identityPublicKey),
	}
	if forwarder == nil {
		sealTo := make([]common.EnvelopeRecipient, len(recipients), context.temp_allocator)
		for recipient, index in recipients {
			sealTo[index] = serverTestRecipient(recipient)
		}
		n, err = common.sealSenderKeyDistribution(
			{
				serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
				roomID = roomID,
				epoch = epoch,
				senderUserID = sender.userID,
				chainID = chainID,
				binding = binding,
			},
			3,
			chainKey,
			sealTo,
			serverTestSigningKey(sender.identityPrivateKey),
			buffer,
		)
	} else {
		forwarderID = forwarder.userID
		n, err = common.sealRoomKeyForward(
			{
				serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
				roomID = roomID,
				epoch = epoch,
				senderUserID = sender.userID,
				chainID = chainID,
				forwarderUserID = forwarderID,
				recipientUserID = recipients[0].userID,
				binding = binding,
			},
			3,
			chainKey,
			{serverTestRecipient(recipients[0])},
			serverTestSigningKey(forwarder.identityPrivateKey),
			buffer,
		)
	}
	assert(err == .None, fmt.tprintf("expected the chain to seal, got %v", err))
	checked, structureErr := common.checkEnvelopeV3Structure(buffer[:n])
	assert(structureErr == .None, fmt.tprintf("expected a valid envelope, got %v", structureErr))
	envelope := make([]u8, n)
	copy(envelope, buffer[:n])
	request := common.DatabaseStoreRoomKeyEnvelopeRequest {
		senderId         = sender.userID,
		roomId           = roomID,
		epoch            = epoch,
		chainId          = chainID,
		envelope         = envelope,
		forwarderId      = forwarderID,
		coreLength       = len(checked.core),
		logHash          = binding.logHash,
		deviceKey        = binding.chainDeviceKey,
		sessionDeviceKey = common.DevicePublicKeyBytes(storing.identityPublicKey),
		signer           = serverTestSigner(storing.identityPrivateKey),
	}
	defer IPC__database_query_request_deinit(request)
	response := databaseExecuteRequest(conn, request)
	_, ok := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
	assert(response.success && ok, fmt.tprintf("expected the store to run: %s", response.message))
	return response
}

// The refusal names exactly accounts (in ID order) and nothing else.
@(private = "file")
namedKeysTestExpectOutdated :: proc(outdated: []int, accounts: []int, what: string) {
	same := len(outdated) == len(accounts)
	for userID, index in accounts {
		same = same && outdated[index] == userID
	}
	assert(same, fmt.tprintf("expected %s to name %v, got %v", what, accounts, outdated))
}

@(test)
testEncryptionKeyNamesAreTheClientsOnesAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "named_key_ids")
	alice := databaseTestAccount(conn, "names-alice")
	names := map[common.EncryptionKeyID]bool{}
	defer delete(names)
	for _ in 0 ..< 5 {
		stored := databaseTestCurrentKeyID(conn, alice.userID)
		assert(
			stored == alice.keys.keyID && !names[stored],
			fmt.tprintf("expected the client's name %x, got %x", alice.keys.keyID, stored),
		)
		names[stored] = true
		// The next bundle keeps the X25519 key and changes the ML-KEM key only, which is enough
		// for another name.
		changed := serverTestKeys()
		changed.encryption = alice.keys.encryption
		changed.keyID = common.encryptionKeyID(
			changed.encryption.publicKey,
			common.kemPublicKeyDigest(changed.kemPublicKey),
		)
		alice.keys = changed
		databaseTestPublishKeys(conn, alice.userID, alice.keys)
	}
	// A version 1 bundle (no ML-KEM key) has no name: nothing can be sealed to it.
	unnamed := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"UPDATE user_encryption_keys SET kem_algorithm = NULL, kem_public_key = NULL " +
			"WHERE user_id = %d RETURNING (key_id IS NULL)::text",
			alice.userID,
		),
	)
	assert(unnamed == "true", fmt.tprintf("expected no name for a version 1 row: %q", unnamed))
}

// Every statement that stores an envelope refuses one with a wrap for a key its account has
// replaced (or never published), names every such account, stores nothing, and takes the same
// message once it is sealed to the current keys.
@(test)
testOutdatedWrapsAreRefusedByNameAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "outdated_wraps")
	alice := databaseTestAccount(conn, "outdated-alice")
	bob := databaseTestAccount(conn, "outdated-bob")
	carol := databaseTestAccount(conn, "outdated-carol")
	room := namedKeysTestRoom(conn, "outdated-room", {alice, bob, carol})

	post :: proc(
		conn: pg.Conn,
		sender, recipient: ServerTestAccount,
		id: common.ClientMessageID,
	) -> common.DatabaseQueryResponse {
		envelope := serverTestDirectEnvelope(
			NAMED_KEYS_TEST_SERVER_KEY,
			sender,
			recipient,
			id,
			"named",
		)
		request := common.DatabasePostDirectMessageRequest {
			senderId                = sender.userID,
			recipientId             = recipient.userID,
			clientMessageId         = id,
			envelope                = envelope,
			serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
			senderIdentityPublicKey = sender.identityPublicKey,
		}
		request = serverTestSignedBy(request, sender.identityPrivateKey)
		defer IPC__database_query_request_deinit(request)
		response := databaseExecuteRequest(conn, request)
		assert(response.success, fmt.tprintf("expected the post to run: %s", response.message))
		return response
	}
	edit :: proc(
		conn: pg.Conn,
		sender, recipient: ServerTestAccount,
		messageID: int,
		original, id: common.ClientMessageID,
	) -> common.DatabaseQueryResponse {
		envelope := serverTestDirectEnvelope(
			NAMED_KEYS_TEST_SERVER_KEY,
			sender,
			recipient,
			id,
			"named, edited",
			original,
		)
		request := common.DatabaseMessageChangeRequest {
			action                  = .EditDirect,
			actorUserId             = sender.userID,
			peerUserId              = recipient.userID,
			messageId               = messageID,
			originalClientMessageId = original,
			clientMessageId         = id,
			sealed                  = envelope,
			serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
			senderIdentityPublicKey = sender.identityPublicKey,
		}
		request = serverTestSignedBy(request, sender.identityPrivateKey)
		defer IPC__database_query_request_deinit(request)
		response := databaseExecuteRequest(conn, request)
		assert(response.success, fmt.tprintf("expected the edit to run: %s", response.message))
		return response
	}

	// What alice's client knew: bob's and carol's keys before they made new ones.
	oldBob, oldCarol, oldAlice := bob, carol, alice
	chain := common.ChainID(namedKeysTestID(40))
	{
		// The chain and a message exist already, for the re-seal, the forward and the edit below.
		response := namedKeysTestStoreChain(conn, room, 2, chain, alice, {alice, bob})
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(result.outcome == .Stored, fmt.tprintf("expected it stored, got %v", result))
	}
	originalID := namedKeysTestID(1)
	messageID: int
	{
		response := post(conn, alice, bob, originalID)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabasePostDirectMessageResult)
		assert(result.outcome == .Stored, fmt.tprintf("expected it stored, got %v", result))
		messageID = result.storedMessage.id
	}
	bob.keys = serverTestKeys()
	databaseTestPublishKeys(conn, bob.userID, bob.keys)
	carol.keys = serverTestKeys()
	databaseTestPublishKeys(conn, carol.userID, carol.keys)

	// A direct message to bob's old key, then to his new one, under the same ID: the refusal
	// used nothing up.
	id := namedKeysTestID(2)
	{
		response := post(conn, alice, oldBob, id)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabasePostDirectMessageResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(result.outdatedUserIDs[:], {bob.userID}, "the message")
	}
	assert(namedKeysTestCount(conn, "direct_messages") == "1", "expected nothing stored")
	{
		response := post(conn, alice, bob, id)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabasePostDirectMessageResult)
		assert(result.outcome == .Stored, fmt.tprintf("expected it stored, got %v", result))
	}

	// An edit likewise.
	editID := namedKeysTestID(3)
	{
		response := edit(conn, alice, oldBob, messageID, originalID, editID)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseMessageChangeResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(result.outdatedUserIDs[:], {bob.userID}, "the edit")
	}
	assert(namedKeysTestCount(conn, "direct_message_edits") == "0", "expected no edit stored")
	{
		response := edit(conn, alice, bob, messageID, originalID, editID)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseMessageChangeResult)
		assert(
			result.outcome == .Applied && len(result.outdatedUserIDs) == 0,
			fmt.tprintf("expected the edit applied, got %v", result),
		)
	}

	// A new chain for three, two of them outdated: both are named.
	newChain := common.ChainID(namedKeysTestID(41))
	envelopes := namedKeysTestCount(conn, "room_key_envelopes")
	{
		response := namedKeysTestStoreChain(
			conn,
			room,
			2,
			newChain,
			alice,
			{alice, oldBob, oldCarol},
		)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(
			result.outdatedUserIDs[:],
			{bob.userID, carol.userID},
			"the chain",
		)
	}
	// alice's chain sealed again for bob, and carol's copy of a forward, to old keys.
	{
		response := namedKeysTestStoreChain(conn, room, 2, chain, alice, {oldBob})
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(result.outdatedUserIDs[:], {bob.userID}, "the re-seal")
	}
	{
		response := namedKeysTestStoreChain(conn, room, 2, chain, alice, {oldCarol}, &bob)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(result.outdatedUserIDs[:], {carol.userID}, "the forward")
	}
	assert(
		namedKeysTestCount(conn, "room_key_envelopes") == envelopes,
		"expected no refused envelope stored",
	)
	// Each goes through with the current keys.
	for recipients, index in ([][]ServerTestAccount{{alice, bob, carol}, {bob}, {carol}}) {
		chainID := index == 0 ? newChain : chain
		forwarder := index == 2 ? &bob : nil
		response := namedKeysTestStoreChain(conn, room, 2, chainID, alice, recipients, forwarder)
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(
			result.outcome == .Stored && len(result.outdatedUserIDs) == 0,
			fmt.tprintf("expected envelope %d stored, got %v", index, result.outcome),
		)
	}

	// The sender's own wrap counts too: alice's other device made a new key.
	alice.keys = serverTestKeys()
	databaseTestPublishKeys(conn, alice.userID, alice.keys)
	{
		response := post(conn, oldAlice, bob, namedKeysTestID(4))
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabasePostDirectMessageResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(result.outdatedUserIDs[:], {alice.userID}, "alice's message")
	}
	// An account whose bundle has no ML-KEM key, and one without a bundle, have no current key.
	for statement in ([]string {
			"UPDATE user_encryption_keys SET kem_algorithm = NULL, kem_public_key = NULL " +
			"WHERE user_id = %d RETURNING user_id::text",
			"DELETE FROM user_encryption_keys WHERE user_id = %d RETURNING user_id::text",
		}) {
		databaseAdminTestValue(conn, fmt.tprintf(statement, bob.userID))
		response := post(conn, alice, bob, namedKeysTestID(5))
		defer IPC__database_query_response_deinit(response)
		result := response.result.(common.DatabasePostDirectMessageResult)
		assert(result.outcome == .OutdatedKeys, fmt.tprintf("expected a refusal, got %v", result))
		namedKeysTestExpectOutdated(result.outdatedUserIDs[:], {bob.userID}, "bob without a key")
	}
}

// The database worker takes a new direct message and an edit only as version 3, like the router
// before it: a validly signed version 2 envelope names no keys.
@(test)
testStoredDirectMessagesNeedNamedKeysAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "envelope_versions")
	alice := databaseTestAccount(conn, "versions-alice")
	bob := databaseTestAccount(conn, "versions-bob")
	id := namedKeysTestID(9)
	aad := common.makeDirectMessageAAD(
		{
			serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
			senderUserID = alice.userID,
			recipientUserID = bob.userID,
			senderIdentityPublicKey = alice.identityPublicKey,
			recipientIdentityPublicKey = bob.identityPublicKey,
			clientMessageID = id,
		},
	)
	plaintext := [4]u8{1, 2, 3, 4}
	recipients := [2]common.EnvelopeRecipient{serverTestRecipient(alice), serverTestRecipient(bob)}
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealEnvelopeV2(
		.DirectMessage,
		aad[:],
		plaintext[:],
		recipients[:],
		alice.identityPrivateKey,
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the old envelope to seal, got %v", err))
	posted := databaseExecuteRequest(
		conn,
		common.DatabasePostDirectMessageRequest {
			senderId = alice.userID,
			recipientId = bob.userID,
			clientMessageId = id,
			envelope = buffer[:n],
			serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
			senderIdentityPublicKey = alice.identityPublicKey,
		},
	)
	defer IPC__database_query_response_deinit(posted)
	post, postOK := posted.result.(common.DatabasePostDirectMessageResult)
	assert(
		postOK && post.outcome == .InvalidEnvelope,
		fmt.tprintf("expected the old message refused, got %v", posted),
	)
	edited := databaseExecuteRequest(
		conn,
		common.DatabaseMessageChangeRequest {
			action = .EditDirect,
			actorUserId = alice.userID,
			peerUserId = bob.userID,
			messageId = 1,
			originalClientMessageId = namedKeysTestID(8),
			clientMessageId = id,
			sealed = buffer[:n],
			serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
			senderIdentityPublicKey = alice.identityPublicKey,
		},
	)
	defer IPC__database_query_response_deinit(edited)
	edit, editOK := edited.result.(common.DatabaseMessageChangeResult)
	assert(
		editOK && edit.outcome == .InvalidEnvelope,
		fmt.tprintf("expected the old edit refused, got %v", edited),
	)
}

// A chain sealed for many members, stored as a core and one row per wrap: each member's fetch
// returns the core, that member's wrap, and a position and path that lead to the signed root, so
// each opens it, and none opens it with somebody else's.
@(test)
testRoomKeyEnvelopeOpensForEveryMemberAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "envelope_v3")
	members: [7]ServerTestAccount
	for &member, index in members {
		member = databaseTestAccount(conn, fmt.tprintf("open-member-%d", index))
	}
	sender := members[3]
	for size in ([]int{1, 2, 5, 7}) {
		room := namedKeysTestRoom(conn, fmt.tprintf("open-%d", size), members[:])
		chainID := common.ChainID(namedKeysTestID(u8(60 + size)))
		response := namedKeysTestStoreChain(conn, room, 2, chainID, sender, members[:size])
		stored := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(stored.outcome == .Stored, fmt.tprintf("expected it stored, got %v", stored.outcome))
		IPC__database_query_response_deinit(response)
		wrapSizes := databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT count(*) || '/' || count(DISTINCT position) || '/' || " +
				"count(*) FILTER (WHERE w.key_id = k.key_id) FROM room_key_envelope_wraps w " +
				"JOIN room_key_envelopes e ON e.id = w.envelope_id " +
				"JOIN user_encryption_keys k ON k.user_id = w.user_id WHERE e.room_id = %d",
				room,
			),
		)
		assert(
			wrapSizes == fmt.tprintf("%d/%d/%d", size, size, size),
			fmt.tprintf("expected %d wraps with positions and current names: %q", size, wrapSizes),
		)
		aadFields := common.RoomKeyAADFields {
			serverIdentityPublicKey = NAMED_KEYS_TEST_SERVER_KEY,
			roomID                  = room,
			epoch                   = 2,
			senderUserID            = sender.userID,
			chainID                 = chainID,
			binding                 = {
				logHash = databaseTestRoomLogHash(conn, room, 2),
				chainDeviceKey = common.DevicePublicKeyBytes(sender.identityPublicKey),
			},
		}
		for member, index in members {
			fetch := databaseExecuteRequest(
				conn,
				common.DatabaseFetchRoomKeysRequest {
					userId = member.userID,
					roomId = room,
					reader = databaseTestReader(conn, member.userID),
				},
			)
			defer IPC__database_query_response_deinit(fetch)
			page := fetch.result.(common.DatabaseFetchRoomKeysResult)
			if index >= size {
				assert(len(page.envelopes) == 0, "expected nothing for a member without a wrap")
				continue
			}
			assert(len(page.envelopes) == 1, "expected the member's envelope")
			envelope := page.envelopes[0]
			open :: proc(
				envelope: common.RoomKeyEnvelope,
				aadFields: common.RoomKeyAADFields,
				sender, member: ServerTestAccount,
			) -> (
				common.SenderKeyDistribution,
				common.E2EEError,
			) {
				signer, signerOK := common.messageSignerKeyOfDevice(
					envelope.signer,
					sender.identityPublicKey,
					envelope.deviceKey,
				)
				assert(signerOK, "expected the envelope to come with its signer")
				return common.openSenderKeyDistribution(
					envelope.envelope,
					aadFields,
					signer,
					member.userID,
					member.keys.encryption,
					common.RoomKeyEnvelope_ownWrap(envelope),
					member.keys.kemDecapsulation,
				)
			}
			distribution, err := open(envelope, aadFields, sender, member)
			assert(
				err == .None && distribution.startIndex == 3 && distribution.chainKey[0] == 7,
				fmt.tprintf("expected member %d of %d to open it, got %v", index, size, err),
			)
			// Another place in the envelope, and somebody else reading this copy, fail.
			moved := envelope
			moved.wrapPosition = u16((index + 1) % size)
			_, movedErr := open(moved, aadFields, sender, member)
			assert(
				size == 1 || movedErr == .BadWrapRoot,
				fmt.tprintf("expected a moved wrap refused, got %v", movedErr),
			)
			_, otherErr := open(envelope, aadFields, sender, members[(index + 1) % len(members)])
			assert(otherErr != .None, "expected somebody else's wrap refused")
		}
	}
}

// Migration 27: a version 26 database's keys get their names, its version 1 and 2 envelopes stay
// byte for byte, and version 3 rows fit next to them.
@(test)
testNamedKeysMigrationUpgradesVersion26AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "named_keys_v25")
	_ = schema

	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:26])
	keys := serverTestKeys()
	publicKeyHex := common.encodeBytesToHex(keys.encryption.publicKey[:])
	defer delete(publicKeyHex)
	kemPublicKeyHex := common.encodeBytesToHex(keys.kemPublicKey[:])
	defer delete(kemPublicKeyHex)
	databaseDefaultRoomTestExec(
		conn,
		"fill version 26 schema",
		fmt.tprintf(
			"%s; UPDATE rooms SET encrypted = true, access = 3, log_version = 1 WHERE id = 2; " +
			"INSERT INTO user_encryption_keys (user_id, encryption_public_key, " +
			"created_at_unix, signature, kem_algorithm, kem_public_key) VALUES " +
			"(1, decode('%s', 'hex'), 1, decode(repeat('bb', 64), 'hex'), 1, " +
			"decode('%s', 'hex')), " +
			"(2, decode(repeat('aa', 32), 'hex'), 1, decode(repeat('bb', 64), 'hex'), " +
			"NULL, NULL); " +
			"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
			"recipient_user_ids, envelope) VALUES (2, 1, 1, decode(repeat('aa', 16), 'hex'), " +
			"ARRAY[1, 2]::bigint[], decode(repeat('01', 300), 'hex')), " +
			"(2, 1, 1, decode(repeat('bb', 16), 'hex'), ARRAY[1, 2]::bigint[], " +
			"decode(repeat('02', 200), 'hex')); " +
			"INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap) VALUES " +
			"(2, 1, decode(repeat('11', 1144), 'hex')), (2, 2, decode(repeat('22', 1144), 'hex'))",
			DATABASE_MIGRATION_TEST_SIGNED_ROWS_SQL,
			publicKeyHex,
			kemPublicKeyHex,
		),
	)
	ENVELOPES_SQL ::
		"SELECT (SELECT string_agg(md5(row(id, room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, forwarder_user_id, created_at)::text), ',' ORDER BY id) " +
		"FROM room_key_envelopes) || '/' || (SELECT string_agg(md5(row(envelope_id, user_id, " +
		"wrap)::text), ',' ORDER BY envelope_id, user_id) FROM room_key_envelope_wraps)"
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	envelopes := databaseMigrationTestValue(conn, ENVELOPES_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:27])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 26, version = 27},
		fmt.tprintf("expected only migration 27 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:27])
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL) == kept &&
		databaseMigrationTestValue(conn, ENVELOPES_SQL) == envelopes,
		"expected every account, room, message, envelope and wrap intact",
	)
	names := databaseMigrationTestValue(
		conn,
		"SELECT string_agg(user_id || ':' || COALESCE(encode(key_id, 'hex'), '-'), ',' " +
		"ORDER BY user_id) FROM user_encryption_keys",
	)
	expectedID := keys.keyID
	expectedHex := common.encodeBytesToHex(expectedID[:])
	defer delete(expectedHex)
	expected := fmt.tprintf("1:%s,2:-", expectedHex)
	assert(names == expected, fmt.tprintf("expected the names %q, got %q", expected, names))
	old := databaseMigrationTestValue(
		conn,
		"SELECT (SELECT count(*) FROM room_key_envelopes WHERE wrap_hashes IS NULL) || '/' || " +
		"(SELECT count(*) FROM room_key_envelope_wraps WHERE position IS NULL AND key_id IS NULL)",
	)
	assert(old == "2/2", fmt.tprintf("expected the old rows without names, got %q", old))

	// A version 3 wrap needs its position, an old one has none, and no other size fits.
	for values in ([]string {
			"decode(repeat('33', 1152), 'hex'), NULL",
			"decode(repeat('33', 1144), 'hex'), 0",
			"decode(repeat('33', 1150), 'hex'), 0",
			"decode(repeat('33', 1152), 'hex'), -1",
		}) {
		refused := databaseMigrationTestValue(
			conn,
			fmt.tprintf(
				"DO $$ BEGIN INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap, " +
				"position) VALUES (1, 1, %s); RAISE EXCEPTION 'accepted'; " +
				"EXCEPTION WHEN check_violation THEN NULL; END $$; SELECT 'refused'",
				values,
			),
		)
		assert(refused == "refused", fmt.tprintf("expected the checks to refuse %q", values))
	}
	accepted := databaseMigrationTestValue(
		conn,
		"INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap, position) VALUES " +
		"(1, 1, decode(repeat('00', 8) || '0102030405060708' || repeat('44', 1136), 'hex'), 0) " +
		"RETURNING encode(key_id, 'hex')",
	)
	assert(
		accepted == "0102030405060708",
		fmt.tprintf("expected the wrap's name read from its bytes, got %q", accepted),
	)
}

@(test)
testNamedKeysMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[26]
	assert(
		migration.version == 27 && migration.name == "named encryption keys",
		fmt.tprintf("expected migration 27 to be the named keys, got %v", migration),
	)
	assert(
		!strings.contains(migration.sql, "DROP TABLE") &&
		!strings.contains(migration.sql, "DROP COLUMN") &&
		!strings.contains(migration.sql, "DELETE") &&
		!strings.contains(migration.sql, "UPDATE"),
		"expected migration 27 to change no row and to drop no table or column",
	)
	for required in ([]string {
			fmt.tprintf("'%s'::bytea", common.ENCRYPTION_KEY_ID_DOMAIN),
			fmt.tprintf("FROM 1 FOR %d", common.ENCRYPTION_KEY_ID_SIZE),
			fmt.tprintf("octet_length(wrap_hashes) %% %d = 0", common.ENVELOPE_TREE_HASH_SIZE),
			fmt.tprintf("octet_length(wrap) = %d", common.ENVELOPE_V3_WRAP_SIZE),
			fmt.tprintf(
				"octet_length(wrap) IN (%d, %d)",
				common.ENVELOPE_V2_WRAP_SIZE,
				common.ENVELOPE_V3_WRAP_SIZE,
			),
		}) {
		assert(
			strings.contains(migration.sql, required),
			fmt.tprintf("expected migration 27 to contain %q", required),
		)
	}
	// The store statement cuts the wraps at the wrap size.
	assert(
		strings.contains(
			DATABASE_STORE_ROOM_KEY_ENVELOPE_SQL,
			fmt.tprintf(
				"* %d + 1)::integer FOR %d",
				common.ENVELOPE_V3_WRAP_SIZE,
				common.ENVELOPE_V3_WRAP_SIZE,
			),
		),
		"expected the store to cut wraps at ENVELOPE_V3_WRAP_SIZE",
	)
	assert(
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "named key columns") &&
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "envelope v3 checks"),
		"expected schema validation to require migration 27's checks",
	)
}
