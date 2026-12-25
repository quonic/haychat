package server

import "../common"
import "core:crypto/mlkem"
import "core:encoding/endian"
import "core:fmt"
import "core:strconv"
import "pg"

// Keys and wraps for the server's envelope tests. Since protocol 49 every envelope a client
// seals is version 3: each wrap names its recipient's key, and the statements that store an
// envelope compare the names with user_encryption_keys.

// One account's encryption keys, the ML-KEM halves from the temporary allocator.
ServerTestKeys :: struct {
	encryption:       common.EncryptionKeyPair,
	kemDecapsulation: ^mlkem.Decapsulation_Key,
	kemEncapsulation: ^mlkem.Encapsulation_Key,
	kemPublicKey:     common.KEMPublicKeyBytes,
	keyID:            common.EncryptionKeyID,
}

serverTestKeys :: proc() -> (keys: ServerTestKeys) {
	encryptionOK: bool
	keys.encryption, encryptionOK = common.generateEncryptionKeyPair()
	assert(encryptionOK, "expected an X25519 key")
	seed, seedOK := common.generateKEMSeed()
	assert(seedOK, "expected an ML-KEM seed")
	keys.kemDecapsulation = new(mlkem.Decapsulation_Key, context.temp_allocator)
	keyOK: bool
	keys.kemPublicKey, keyOK = common.kemKeyPairFromSeed(seed, keys.kemDecapsulation)
	assert(keyOK, "expected an ML-KEM key")
	keys.kemEncapsulation = new(mlkem.Encapsulation_Key, context.temp_allocator)
	mlkem.encapsulation_key_set_decaps(keys.kemEncapsulation, keys.kemDecapsulation)
	keys.keyID = common.encryptionKeyID(
		keys.encryption.publicKey,
		common.kemPublicKeyDigest(keys.kemPublicKey),
	)
	return
}

// A fresh ML-KEM key to seal to, for envelopes nobody opens.
serverTestKEMKey :: proc() -> ^mlkem.Encapsulation_Key {
	return serverTestKeys().kemEncapsulation
}

// userID's account key; an account without one gets a made-up one, and with it the device that its
// encryption key belongs to. All zero for an account that does not exist.
databaseTestAccountKey :: proc(
	conn: pg.Conn,
	userID: int,
) -> (
	accountKey: common.IdentityPublicKeyBytes,
) {
	value := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"WITH keyed AS (UPDATE users SET public_key = " +
			"COALESCE(public_key, sha256(('identity ' || id)::bytea)) WHERE id = %d " +
			"RETURNING public_key) SELECT COALESCE((SELECT encode(public_key, 'hex') " +
			"FROM keyed), '')",
			userID,
		),
	)
	if value == "" {
		return
	}
	assert(
		len(value) == 2 * len(accountKey) && common.decodeHexIntoBuffer(value, accountKey[:]),
		fmt.tprintf("expected user %d's account key, got %q", userID, value),
	)
	return
}

// Publishes keys for userID, a second later than the ones it has (the signature is made up: the
// router checks it, not the database).
databaseTestPublishKeys :: proc(conn: pg.Conn, userID: int, keys: ServerTestKeys) {
	accountKey := databaseTestAccountKey(conn, userID)
	createdAt := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT (COALESCE(max(created_at_unix), 1700000000) + 1)::text " +
			"FROM user_encryption_keys WHERE user_id = %d",
			userID,
		),
	)
	seconds, secondsOK := strconv.parse_u64(createdAt)
	assert(secondsOK, fmt.tprintf("expected a time, got %q", createdAt))
	response := databaseExecuteRequest(
		conn,
		common.DatabasePublishEncryptionKeyRequest {
			deviceKey = common.DevicePublicKeyBytes(accountKey),
			bundle = {
				userId = userID,
				identityPublicKey = accountKey,
				encryptionPublicKey = keys.encryption.publicKey,
				kemAlgorithm = .MLKEM768,
				kemPublicKey = keys.kemPublicKey,
				createdAt = seconds,
				signature = DATABASE_TEST_SIGNATURE,
				bundleVersion = common.KEY_BUNDLE_VERSION_DEVICE,
			},
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabasePublishEncryptionKeyResult)
	assert(
		response.success && ok && result.stored,
		fmt.tprintf("expected user %d's keys stored: %s", userID, response.message),
	)
}

// The name of userID's current key as the database computed it; an account without a key gets a
// made-up one first, an hour old. All zero for an account that does not exist.
databaseTestCurrentKeyID :: proc(conn: pg.Conn, userID: int) -> (keyID: common.EncryptionKeyID) {
	databaseTestAccountKey(conn, userID)
	value := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"WITH made AS (INSERT INTO user_encryption_keys (device_id, user_id, " +
			"encryption_public_key, created_at_unix, signature, kem_algorithm, kem_public_key, " +
			"updated_at) SELECT d.id, d.user_id, sha256(d.user_id::text::bytea), 1, " +
			"decode(repeat('22', 64), 'hex'), 1, " +
			"decode(repeat('33', 1184), 'hex'), now() - interval '1 hour' FROM user_devices d " +
			"WHERE d.user_id = %d ON CONFLICT (device_id) DO NOTHING RETURNING key_id) " +
			"SELECT COALESCE((SELECT encode(key_id, 'hex') FROM made), (SELECT " +
			"encode(key_id, 'hex') FROM user_encryption_keys WHERE user_id = %d), '')",
			userID,
			userID,
		),
	)
	if value == "" {
		return
	}
	assert(
		len(value) == 2 * len(keyID) && common.decodeHexIntoBuffer(value, keyID[:]),
		fmt.tprintf("expected an 8-byte name, got %q", value),
	)
	return
}

// A made-up version 3 wrap for the store statements, which read only its first 16 bytes: the
// account, the key's name, and fill in the rest.
serverTestWrapV3 :: proc(wrap: []u8, userID: int, keyID: common.EncryptionKeyID, fill: u8) {
	assert(len(wrap) == common.ENVELOPE_V3_WRAP_SIZE, "expected room for one wrap")
	for &value in wrap {
		value = fill
	}
	endian.unchecked_put_u64le(wrap[:8], u64(userID))
	name := keyID
	copy(wrap[8:16], name[:])
}

// What the only device of an account without device lists signs messages with (protocol 54): the
// account's own key, in the wrapper.
serverTestSigningKey :: proc(key: common.IdentityPrivateKeyBytes) -> common.MessageSigningKey {
	publicKey, ok := common.identityPublicKeyFromPrivateKey(key)
	assert(ok, "expected the test key's public key")
	return {privateKey = key, accountKey = publicKey}
}

serverTestSigner :: proc(key: common.IdentityPrivateKeyBytes) -> common.MessageSigner {
	return common.MessageSigningKey_signer(serverTestSigningKey(key))
}

// request with the signer of the device whose key signed its message, as the router fills it in.
serverTestSignedBy :: proc(request: $T, key: common.IdentityPrivateKeyBytes) -> T {
	request := request
	signingKey := serverTestSigningKey(key)
	request.deviceKey = common.DevicePublicKeyBytes(signingKey.accountKey)
	request.signer = common.MessageSigningKey_signer(signingKey)
	return request
}

// One account with real keys, so its envelopes verify and open.
ServerTestAccount :: struct {
	userID:             int,
	identityPrivateKey: common.IdentityPrivateKeyBytes,
	identityPublicKey:  common.IdentityPublicKeyBytes,
	keys:               ServerTestKeys,
}

serverTestAccount :: proc() -> (account: ServerTestAccount) {
	identityOK: bool
	account.identityPrivateKey, account.identityPublicKey, identityOK =
		common.generateIdentityKeyPair()
	assert(identityOK, "expected an identity key")
	account.keys = serverTestKeys()
	return
}

// An account signed in as nickname whose keys the database knows.
databaseTestAccount :: proc(conn: pg.Conn, nickname: string) -> ServerTestAccount {
	account := serverTestAccount()
	identity := databaseIdentityTestResolve(conn, nickname, account.identityPublicKey)
	delete(identity.previousNickname)
	account.userID = identity.userId
	databaseTestPublishKeys(conn, account.userID, account.keys)
	return account
}

serverTestRecipient :: proc(account: ServerTestAccount) -> common.EnvelopeRecipient {
	return {account.userID, account.keys.encryption.publicKey, account.keys.kemEncapsulation}
}

// Seals content from sender to recipient on serverKey, as a new message or an edit of replaces.
// The caller frees the envelope.
serverTestDirectEnvelope :: proc(
	serverKey: common.IdentityPublicKeyBytes,
	sender, recipient: ServerTestAccount,
	clientMessageID: common.ClientMessageID,
	content: string,
	replaces: Maybe(common.ClientMessageID) = nil,
) -> []u8 {
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealDirectMessage(
		common.DirectMessageAADFields {
			serverIdentityPublicKey = serverKey,
			senderUserID = sender.userID,
			recipientUserID = recipient.userID,
			senderIdentityPublicKey = sender.identityPublicKey,
			recipientIdentityPublicKey = recipient.identityPublicKey,
			clientMessageID = clientMessageID,
		},
		content,
		{
			{sender.userID, sender.keys.encryption.publicKey, sender.keys.kemEncapsulation},
			{
				recipient.userID,
				recipient.keys.encryption.publicKey,
				recipient.keys.kemEncapsulation,
			},
		},
		serverTestSigningKey(sender.identityPrivateKey),
		buffer,
		replaces = replaces,
	)
	assert(err == .None, fmt.tprintf("expected sealing to succeed, got %v", err))
	envelope := make([]u8, n)
	copy(envelope, buffer[:n])
	return envelope
}

// Frees what a posted direct message's result owns.
serverTestPostedFree :: proc(result: common.DatabasePostDirectMessageResult) {
	IPC__database_query_response_deinit(common.DatabaseQueryResponse{result = result})
}

// Whether part (as a device gets it) is a wrap of envelope for userID, and the right one of its
// keys when keyID is given.
serverTestWrapIsOf :: proc(
	part: []u8,
	envelope: []u8,
	userID: int,
	keyID: common.EncryptionKeyID = {},
) -> bool {
	checked, err := common.checkEnvelopeV3Structure(envelope)
	assert(err == .None, fmt.tprintf("expected a whole envelope, got %v", err))
	own := common.directMessageOwnWrap(part)
	if len(own.wrap) != common.ENVELOPE_V3_WRAP_SIZE || own.position >= checked.wrapCount {
		return false
	}
	wrap := checked.wraps[own.position * common.ENVELOPE_V3_WRAP_SIZE:][:len(own.wrap)]
	owner, _ := endian.get_u64(own.wrap[:8], .Little)
	name := keyID
	return(
		string(own.wrap) == string(wrap) &&
		int(owner) == userID &&
		(keyID == {} || string(own.wrap[8:][:len(name)]) == string(name[:])) \
	)
}

// The hash of a room's member log entry at epoch, which an envelope names (protocol 55). A room that
// a test inserted without a log gets made-up entries up to its version. An epoch without an entry
// has a made-up hash.
databaseTestRoomLogHash :: proc(conn: pg.Conn, roomID, epoch: int) -> (hash: common.RoomLogHash) {
	databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"WITH made AS (INSERT INTO room_log_entries (room_id, version, entry) " +
			"SELECT r.id, v, ('entry ' || r.id || ' ' || v)::bytea FROM rooms r, " +
			"generate_series(1, r.log_version) v WHERE r.id = %d ON CONFLICT DO NOTHING " +
			"RETURNING 1) SELECT count(*)::text FROM made",
			roomID,
		),
	)
	value := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT encode(COALESCE((SELECT sha256(entry) FROM room_log_entries " +
			"WHERE room_id = %d AND version = %d), sha256('no entry')), 'hex')",
			roomID,
			epoch,
		),
	)
	assert(common.decodeHexIntoBuffer(value, hash[:]), fmt.tprintf("expected a hash: %q", value))
	return
}

// The device that reads for an account whose only device is its account key.
databaseTestReader :: proc(conn: pg.Conn, userID: int) -> common.MessageReaderDevice {
	return {deviceKey = common.DevicePublicKeyBytes(databaseTestAccountKey(conn, userID))}
}

// The signer of an account's messages whose only device is its account key.
databaseTestAccountSigner :: proc(conn: pg.Conn, userID: int) -> common.MessageSigner {
	return common.MessageSigningKey_signer({accountKey = databaseTestAccountKey(conn, userID)})
}

// request, a sealed room message or edit by an account whose only device is its account key, as the
// statements take it: with its signer, and on a chain that the server has. A request that already
// names its device keeps it.
databaseTestOnChain :: proc(conn: pg.Conn, request: $T) -> T {
	request := request
	when T == common.DatabasePostRoomChatMessageRequest {
		userID := request.senderId
	} else {
		userID := request.actorUserId
	}
	databaseTestStoreChain(conn, request.roomId, userID, request.epoch, request.chainId)
	if request.deviceKey == {} {
		request.deviceKey = common.DevicePublicKeyBytes(databaseTestAccountKey(conn, userID))
		request.signer = databaseTestAccountSigner(conn, userID)
	}
	return request
}

// Stores an envelope of a chain of senderID's account key, unless there is one, as before protocol
// 55: the server takes a sealed message only on a chain that it has. A fetch leaves it out, because
// it is a core without wraps.
databaseTestStoreChain :: proc(
	conn: pg.Conn,
	roomID, senderID, epoch: int,
	chainID: common.ChainID,
) {
	databaseTestAccountKey(conn, senderID)
	chain := chainID
	chainHex := common.encodeBytesToHex(chain[:])
	defer delete(chainHex)
	databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"WITH made AS (INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, " +
			"chain_id, recipient_user_ids, envelope) SELECT %d, %d, %d, decode('%s', 'hex'), " +
			"ARRAY[%[2]d]::bigint[], '\\x03' WHERE NOT EXISTS (SELECT 1 " +
			"FROM room_key_envelopes WHERE room_id = %[0]d AND epoch = %[1]d " +
			"AND sender_user_id = %[2]d AND chain_id = decode('%[3]s', 'hex')) RETURNING 1) " +
			"SELECT count(*)::text FROM made",
			roomID,
			epoch,
			senderID,
			chainHex,
		),
	)
}

// The hash that the tests' member logs have at version, where no database is there to have one.
serverTestLogHash :: proc(version: int) -> (hash: common.RoomLogHash) {
	hash[0], hash[31] = u8(version), 0x10
	return
}

serverTestLogHead :: proc(version: int) -> common.RoomLogHead {
	return {version = version, hash = serverTestLogHash(version)}
}
