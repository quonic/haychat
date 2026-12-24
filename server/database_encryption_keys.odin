package server

import "../common"
import "core:fmt"
import "core:strings"
import "pg"

// Account encryption keys (protocol 16, migration 5, e2ee-design.md 3.1-3.2). The router
// verifies a published bundle against the session's identity key before it reaches the
// database, so these statements only store and read bytes. The identity key a bundle belongs
// to is always users.public_key; it is never stored with the bundle.

// Stores a bundle: inserts it, replaces a different one, and leaves an identical one alone
// (no row then). $1 user ID, $2 encryption key (hex), $3 createdAt, $4 signature (hex), and
// (protocol 39, migration 21) $5 the ML-KEM algorithm and $6 its public key (hex). A version 1
// row of the account (no ML-KEM key) is replaced like any different bundle. The row it returns
// says whether it replaced a bundle and carries the stored bundle with the account's identity
// key. A bundle of an account that was banned while it waited in the queue is dropped without a
// word, like an identical one (DATABASE_ACTOR_ACCOUNT_SQL).
DATABASE_PUBLISH_ENCRYPTION_KEY_SQL ::
	"WITH upserted AS (INSERT INTO user_encryption_keys AS k " +
	"(user_id, encryption_public_key, created_at_unix, signature, kem_algorithm, " +
	"kem_public_key) " +
	"SELECT publisher.id, decode($2::text, 'hex'), $3::bigint, decode($4::text, 'hex'), " +
	"$5::smallint, decode($6::text, 'hex') FROM (SELECT " + DATABASE_ACTOR_ACCOUNT_SQL +
	" AS id) publisher WHERE publisher.id IS NOT NULL " +
	"ON CONFLICT (user_id) DO UPDATE SET encryption_public_key = EXCLUDED.encryption_public_key, " +
	"created_at_unix = EXCLUDED.created_at_unix, signature = EXCLUDED.signature, " +
	"kem_algorithm = EXCLUDED.kem_algorithm, kem_public_key = EXCLUDED.kem_public_key, " +
	"updated_at = now() " +
	"WHERE (k.encryption_public_key, k.created_at_unix, k.signature, k.kem_algorithm, " +
	"k.kem_public_key) IS DISTINCT FROM " +
	"(EXCLUDED.encryption_public_key, EXCLUDED.created_at_unix, EXCLUDED.signature, " +
	"EXCLUDED.kem_algorithm, EXCLUDED.kem_public_key) " +
	"RETURNING k.user_id, NOT (k.xmax = 0) AS replaced, k.encryption_public_key, " +
	"k.created_at_unix, k.signature, k.kem_algorithm, k.kem_public_key) " +
	"SELECT up.replaced::text, COALESCE(encode(u.public_key, 'hex'), ''), " +
	"encode(up.encryption_public_key, 'hex'), up.created_at_unix::text, " +
	"up.kem_algorithm::text, encode(up.signature, 'hex'), encode(up.kem_public_key, 'hex') " +
	"FROM upserted up JOIN users u ON u.id = up.user_id"

// The accounts an envelope has a wrap for whose current key it does not name (protocol 49,
// forward secrecy design 7.1, D30), as the CTE outdated(user_id) of the statement that stores the
// envelope, so no message is stored for a key its account has replaced:
//
//   DATABASE_OUTDATED_KEYS_OPEN_SQL + accounts + DATABASE_OUTDATED_KEYS_MIDDLE_SQL + key IDs +
//   DATABASE_OUTDATED_KEYS_CLOSE_SQL
//
// with the two array parameters of databaseWrapKeyParams (both '{}' without an envelope). A wrap
// is right when it names any current key of its account (user_encryption_keys.key_id, which the
// database computes itself, as common.encryptionKeyID does). DATABASE_OUTDATED_KEYS_LIST_SQL is
// the answer's column.
DATABASE_OUTDATED_KEYS_OPEN_SQL :: "outdated AS (SELECT DISTINCT od_w.user_id FROM unnest("
DATABASE_OUTDATED_KEYS_MIDDLE_SQL :: "::bigint[], "
DATABASE_OUTDATED_KEYS_CLOSE_SQL ::
	"::bytea[]) AS od_w(user_id, key_id) WHERE NOT EXISTS (" +
	"SELECT 1 FROM user_encryption_keys od_k " +
	"WHERE od_k.user_id = od_w.user_id AND od_k.key_id = od_w.key_id))"
DATABASE_OUTDATED_KEYS_LIST_SQL ::
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM outdated), '')"

// What the server holds of the bundle of the users row aliased u, as common.EncryptionKeyStatus
// (protocol 43, #260), for UserSummary.encryptionKey: Current for a version 2 bundle (a stored
// row with an ML-KEM key, protocol 39), Outdated for a version 1 row, which ServerUserKeys never
// serves (post-quantum design 4.3, PQ1), and None without a row or an identity key to check one
// against. Its own alias is hk; read the column with databaseGetEncryptionKeyStatus.
DATABASE_ENCRYPTION_KEY_STATUS_SQL ::
	"(CASE WHEN u.public_key IS NULL THEN 0 ELSE COALESCE((SELECT CASE WHEN " +
	"hk.kem_public_key IS NULL THEN 1 ELSE 2 END FROM user_encryption_keys hk " +
	"WHERE hk.user_id = u.id), 0) END)"

// The user IDs a stored room log entry names, read from its bytes (alias ka_e;
// common/e2ee.odin, "RoomLogEntry, format 1", integers little-endian; PostgreSQL's get_byte
// counts from 0): targetUserId, the i64 at byte 50, and actorUserId, the i64 at byte 90. Both
// are 0 where the entry names nobody (a SetAccess's target, a server Remove's actor), which
// never matches an account. An entry too short to hold the ID (only a damaged one: the append
// stores whole entries) reads NULL instead of failing the fetch.
DATABASE_ROOM_LOG_ENTRY_TARGET_USER_ID_SQL ::
	"(CASE WHEN octet_length(ka_e.entry) >= 58 THEN " +
	"get_byte(ka_e.entry, 50)::bigint | (get_byte(ka_e.entry, 51)::bigint << 8) | " +
	"(get_byte(ka_e.entry, 52)::bigint << 16) | (get_byte(ka_e.entry, 53)::bigint << 24) | " +
	"(get_byte(ka_e.entry, 54)::bigint << 32) | (get_byte(ka_e.entry, 55)::bigint << 40) | " +
	"(get_byte(ka_e.entry, 56)::bigint << 48) | (get_byte(ka_e.entry, 57)::bigint << 56)" +
	" END)"
DATABASE_ROOM_LOG_ENTRY_ACTOR_USER_ID_SQL ::
	"(CASE WHEN octet_length(ka_e.entry) >= 98 THEN " +
	"get_byte(ka_e.entry, 90)::bigint | (get_byte(ka_e.entry, 91)::bigint << 8) | " +
	"(get_byte(ka_e.entry, 92)::bigint << 16) | (get_byte(ka_e.entry, 93)::bigint << 24) | " +
	"(get_byte(ka_e.entry, 94)::bigint << 32) | (get_byte(ka_e.entry, 95)::bigint << 40) | " +
	"(get_byte(ka_e.entry, 96)::bigint << 48) | (get_byte(ka_e.entry, 97)::bigint << 56)" +
	" END)"

// The rooms whose member log the server sends the viewer (kv.viewer, inside
// DATABASE_USER_KEY_VISIBLE_*): those it is a member of and those whose log names it as a
// manager (DATABASE_FETCH_ROOM_LOG_SQL lets both fetch). Only encrypted rooms have log rows, so
// the joins below find nothing in the others.
DATABASE_FETCH_USER_KEYS_LOG_ROOMS_SQL ::
	"(SELECT room_id FROM room_members WHERE user_id = kv.viewer " +
	"UNION SELECT room_id FROM room_log_managers WHERE user_id = kv.viewer)"

// Whether a viewer may have the bundle of a subject account (D17, #103), apart from holders of
// ApproveRegistrations, who have every bundle as they see every account in the user list (each
// statement adds that rule itself): itself; a peer it knows (DATABASE_DIRECT_PEER_KNOWN_*: a
// shared room, an admin on either side, neither restricted, or an existing conversation); the
// author of a room message it can read (a member of the room, past the From join cut
// DATABASE_HISTORY_SINCE_*), whose signature it must verify; in an encrypted room whose log it
// reads (the LOG_ROOMS statement above), the actor or target of any log entry and a current log
// manager (the Create's managers still in force; removed ones are RemoveManager targets), since
// a client replays the whole log against pinned identity keys; and the sender or forwarder of a
// room key envelope with a wrap for it in a room it is a member of (what
// DATABASE_FETCH_ROOM_KEYS_SQL returns), whose signature it verifies. Everything after the first
// rule names accounts the server has already shown the viewer, so their keys reveal nothing;
// withholding them would leave readable history unverified, or an encrypted room's log
// unverifiable, on a new device. A scalar boolean, built as
//
//   DATABASE_USER_KEY_VISIBLE_OPEN_SQL + viewer + DATABASE_USER_KEY_VISIBLE_MIDDLE_SQL +
//   subject + DATABASE_USER_KEY_VISIBLE_CLOSE_SQL
//
// where viewer and subject are account ID expressions, which may name outer aliases; its own
// aliases start with kv and ka_. The key fetch (DATABASE_FETCH_USER_KEYS_SQL) and the
// recipients of a key change (DATABASE_KEY_CHANGE_RECIPIENTS_SQL, #190) share it, so whoever
// may fetch a key hears when it changes. Each EXISTS runs over the viewer's rooms, through
// room_members_by_user_id, room_log_managers_by_user_id, the room_log_entries key and
// room_key_envelopes_by_chain or room_key_envelopes_by_room_id_and_epoch.
DATABASE_USER_KEY_VISIBLE_OPEN_SQL ::
	"(SELECT (kv.subject = kv.viewer OR " +
	DATABASE_DIRECT_PEER_KNOWN_OPEN_SQL + "kv.viewer" + DATABASE_DIRECT_PEER_KNOWN_MIDDLE_SQL +
	"kv.subject" + DATABASE_DIRECT_PEER_KNOWN_CLOSE_SQL +
	" OR EXISTS (SELECT 1 FROM room_members ka_m JOIN chat_messages ka_c " +
	"ON ka_c.room_id = ka_m.room_id WHERE ka_m.user_id = kv.viewer " +
	"AND ka_c.sender_user_id = kv.subject AND ka_c.client_message_id IS NOT NULL " +
	"AND ka_c.created_at > COALESCE(" + DATABASE_HISTORY_SINCE_OPEN_SQL + "ka_m.room_id" +
	DATABASE_HISTORY_SINCE_MIDDLE_SQL + "kv.viewer" + DATABASE_HISTORY_SINCE_CLOSE_SQL +
	", '-infinity'::timestamptz)) " +
	"OR EXISTS (SELECT 1 FROM " + DATABASE_FETCH_USER_KEYS_LOG_ROOMS_SQL + " ka_l " +
	"JOIN room_log_entries ka_e ON ka_e.room_id = ka_l.room_id WHERE kv.subject IN (" +
	DATABASE_ROOM_LOG_ENTRY_TARGET_USER_ID_SQL + ", " +
	DATABASE_ROOM_LOG_ENTRY_ACTOR_USER_ID_SQL + ")) " +
	"OR EXISTS (SELECT 1 FROM " + DATABASE_FETCH_USER_KEYS_LOG_ROOMS_SQL + " ka_l " +
	"JOIN room_log_managers ka_g ON ka_g.room_id = ka_l.room_id AND ka_g.user_id = kv.subject) " +
	"OR EXISTS (SELECT 1 FROM room_members ka_km JOIN room_key_envelopes ka_k " +
	"ON ka_k.room_id = ka_km.room_id WHERE ka_km.user_id = kv.viewer " +
	"AND (ka_k.sender_user_id = kv.subject OR ka_k.forwarder_user_id = kv.subject) " +
	"AND kv.viewer = ANY (ka_k.recipient_user_ids))) FROM (SELECT "
DATABASE_USER_KEY_VISIBLE_MIDDLE_SQL :: "::bigint AS viewer, "
DATABASE_USER_KEY_VISIBLE_CLOSE_SQL :: "::bigint AS subject) kv)"

// Whether the requester ($1) may have the bundle of account u.id: every account for holders of
// ApproveRegistrations (admins hold every permission), else DATABASE_USER_KEY_VISIBLE_*.
DATABASE_FETCH_USER_KEYS_VISIBLE_SQL ::
	"(v.sees_all OR " + DATABASE_USER_KEY_VISIBLE_OPEN_SQL + "$1" +
	DATABASE_USER_KEY_VISIBLE_MIDDLE_SQL + "u.id" + DATABASE_USER_KEY_VISIBLE_CLOSE_SQL + ")"

// The stored bundles of the accounts in $2 (a bigint array literal) that the requester $1 may
// see (DATABASE_FETCH_USER_KEYS_VISIBLE_SQL), one row per requested ID in the order asked:
// column 0 the ID, 1 whether the stored bundle is only version 1 (no ML-KEM key; protocol 43,
// #260), then the bundle's identity key, X25519 key, createdAt and ML-KEM algorithm, and the
// columns of the two statements below. An account without an identity key or a bundle, an ID
// with no account and (protocol 25, D17, #103) an account the requester may not see all come
// back with NULL key columns and column 1 false, so the answer lists them alike in
// missingUserIds. A version 1 row has a NULL algorithm, so it never reads as a bundle.
//
// The bundle fetch and the digest fetch (protocol 43, #259) are one statement with different
// last columns, so the digests show nothing about an account a fetch would not.
DATABASE_FETCH_USER_KEYS_SELECT_SQL ::
	"WITH viewer AS (SELECT " + DATABASE_ACTOR_APPROVES_REGISTRATIONS_SQL + " AS sees_all) " +
	"SELECT r.id::text, (k.user_id IS NOT NULL AND k.kem_public_key IS NULL)::text, " +
	"encode(u.public_key, 'hex'), encode(k.encryption_public_key, 'hex'), " +
	"k.created_at_unix::text, k.kem_algorithm::text, "
DATABASE_FETCH_USER_KEYS_FROM_SQL ::
	" FROM unnest($2::bigint[]) WITH ORDINALITY AS r(id, position) CROSS JOIN viewer v " +
	"LEFT JOIN users u ON u.id = r.id AND " + DATABASE_FETCH_USER_KEYS_VISIBLE_SQL + " " +
	"LEFT JOIN user_encryption_keys k ON k.user_id = u.id AND u.public_key IS NOT NULL " +
	"ORDER BY r.position"

// Column 6 the signature, 7 the ML-KEM key.
DATABASE_FETCH_USER_KEYS_SQL ::
	DATABASE_FETCH_USER_KEYS_SELECT_SQL +
	"encode(k.signature, 'hex'), encode(k.kem_public_key, 'hex')" +
	DATABASE_FETCH_USER_KEYS_FROM_SQL

// Column 6 the SHA-256 of the ML-KEM key, hashed here so that 64 keys do not cross the
// connection for their digests.
DATABASE_FETCH_USER_KEY_DIGESTS_SQL ::
	DATABASE_FETCH_USER_KEYS_SELECT_SQL +
	"encode(sha256(k.kem_public_key), 'hex')" +
	DATABASE_FETCH_USER_KEYS_FROM_SQL

// #190: $1 an account whose bundle changed, $2 candidates (bigint array): those that may fetch
// the new bundle, by the fetch's own rule (DATABASE_FETCH_USER_KEYS_VISIBLE_SQL with the
// candidate as requester), so ServerUserKeyChanged reaches exactly the accounts a fetch would
// answer.
DATABASE_KEY_CHANGE_RECIPIENTS_SQL ::
	"SELECT c.id::text FROM unnest($2::bigint[]) c(id) WHERE ((" +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "c.id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	" & " + DATABASE_PERMISSION_APPROVE_REGISTRATIONS_SQL + ") <> 0) OR " +
	DATABASE_USER_KEY_VISIBLE_OPEN_SQL + "c.id" + DATABASE_USER_KEY_VISIBLE_MIDDLE_SQL +
	"$1::bigint" + DATABASE_USER_KEY_VISIBLE_CLOSE_SQL +
	" ORDER BY c.id"

// Decodes a hex column into dst. False for NULL, bad hex, or the wrong length.
databaseGetHexBytes :: proc(result: pg.Result, row: i32, column: i32, dst: []u8) -> bool {
	if pg.get_is_null(result, row, column) {
		return false
	}
	text := databaseGetText(result, row, column)
	// A report's message key comes back through here (#267).
	defer common.wipeAndDeleteString(&text)
	return common.decodeHexIntoBuffer(text, dst)
}

// A users.public_key column read as hex; all zeros when it is NULL, empty or malformed, which
// is what UserSummary carries for an account without an identity key.
databaseGetIdentityPublicKey :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
) -> common.IdentityPublicKeyBytes {
	key: common.IdentityPublicKeyBytes
	if !databaseGetHexBytes(result, row, column, key[:]) {
		return {}
	}
	return key
}

// A DATABASE_ENCRYPTION_KEY_STATUS_SQL column; None when it is missing or not a value it writes.
databaseGetEncryptionKeyStatus :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
) -> common.EncryptionKeyStatus {
	value, ok := databaseGetInt(result, row, column)
	if !ok || value < 0 || value > int(max(common.EncryptionKeyStatus)) {
		return .None
	}
	return common.EncryptionKeyStatus(value)
}

// Reads a bundle from columns identity, encryption key, createdAt, ML-KEM algorithm, signature
// and ML-KEM key starting at first. False when any of them is missing or malformed, a version 1
// row (no ML-KEM key) included.
@(private = "file")
databaseGetUserKeyBundle :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
	userID: int,
) -> (
	common.UserKeyBundle,
	bool,
) {
	bundle := common.UserKeyBundle {
		userId = userID,
	}
	createdAt, createdAtOK := databaseGetInt(result, row, first + 2)
	algorithm, algorithmOK := databaseGetInt(result, row, first + 3)
	if !databaseGetHexBytes(result, row, first, bundle.identityPublicKey[:]) ||
	   !databaseGetHexBytes(result, row, first + 1, bundle.encryptionPublicKey[:]) ||
	   !createdAtOK ||
	   createdAt < 0 ||
	   !databaseGetHexBytes(result, row, first + 4, bundle.signature[:]) ||
	   !algorithmOK ||
	   algorithm != int(common.KEMAlgorithm.MLKEM768) ||
	   !databaseGetHexBytes(result, row, first + 5, bundle.kemPublicKey[:]) {
		return {}, false
	}
	bundle.createdAt = u64(createdAt)
	bundle.kemAlgorithm = .MLKEM768
	return bundle, true
}

// Reads a bundle's digest from columns identity, encryption key, createdAt, ML-KEM algorithm and
// the ML-KEM key's SHA-256 starting at first. False as databaseGetUserKeyBundle.
@(private = "file")
databaseGetUserKeyDigest :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
	userID: int,
) -> (
	common.UserKeyDigest,
	bool,
) {
	identityPublicKey: common.IdentityPublicKeyBytes
	encryptionPublicKey: common.EncryptionPublicKeyBytes
	kemDigest: common.KEMPublicKeyDigest
	createdAt, createdAtOK := databaseGetInt(result, row, first + 2)
	algorithm, algorithmOK := databaseGetInt(result, row, first + 3)
	if !databaseGetHexBytes(result, row, first, identityPublicKey[:]) ||
	   !databaseGetHexBytes(result, row, first + 1, encryptionPublicKey[:]) ||
	   !createdAtOK ||
	   createdAt < 0 ||
	   !algorithmOK ||
	   algorithm != int(common.KEMAlgorithm.MLKEM768) ||
	   !databaseGetHexBytes(result, row, first + 4, kemDigest[:]) {
		return {}, false
	}
	return common.UserKeyDigest {
			userId = userID,
			createdAt = u64(createdAt),
			digest = common.encryptionKeyBundleDigest(
				identityPublicKey,
				encryptionPublicKey,
				.MLKEM768,
				kemDigest,
				u64(createdAt),
			),
		},
		true
}

databaseExecutePublishEncryptionKey :: proc(
	conn: pg.Conn,
	request: common.DatabasePublishEncryptionKeyRequest,
) -> common.DatabaseQueryResponse {
	encryptionKey := request.encryptionPublicKey
	signature := request.signature
	userParam := databaseIntParam(request.userId)
	defer delete(userParam)
	keyHex := common.encodeBytesToHex(encryptionKey[:])
	defer delete(keyHex)
	keyParam := strings.clone_to_cstring(keyHex)
	defer delete(keyParam)
	createdAtParam := fmt.caprintf("%d", request.createdAt)
	defer delete(createdAtParam)
	signatureHex := common.encodeBytesToHex(signature[:])
	defer delete(signatureHex)
	signatureParam := strings.clone_to_cstring(signatureHex)
	defer delete(signatureParam)
	algorithmParam := fmt.caprintf("%d", int(request.kemAlgorithm))
	defer delete(algorithmParam)
	kemKey := request.kemPublicKey
	kemKeyHex := common.encodeBytesToHex(kemKey[:])
	defer delete(kemKeyHex)
	kemKeyParam := strings.clone_to_cstring(kemKeyHex)
	defer delete(kemKeyParam)
	params := [?][^]byte {
		transmute([^]byte)userParam,
		transmute([^]byte)keyParam,
		transmute([^]byte)createdAtParam,
		transmute([^]byte)signatureParam,
		transmute([^]byte)algorithmParam,
		transmute([^]byte)kemKeyParam,
	}
	result := databaseExecParams(conn, DATABASE_PUBLISH_ENCRYPTION_KEY_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}
	if pg.n_tuples(result) == 0 {
		return databaseSuccess(common.DatabasePublishEncryptionKeyResult{})
	}
	bundle, bundleOK := databaseGetUserKeyBundle(result, 0, 1, request.userId)
	if !bundleOK {
		return databaseErrorResponse(strings.clone("database returned an invalid key bundle"))
	}
	return databaseSuccess(
		common.DatabasePublishEncryptionKeyResult {
			stored = true,
			replaced = databaseGetBool(result, 0, 0),
			bundle = bundle,
		},
	)
}

// The bigint array literal for userIDs, "{1,2,3}". The caller frees it.
databaseIntArrayParam :: proc(userIDs: []int) -> cstring {
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	strings.write_byte(&builder, '{')
	for userID, index in userIDs {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		strings.write_int(&builder, userID)
	}
	strings.write_byte(&builder, '}')
	text, _ := strings.clone_to_cstring(strings.to_string(builder))
	return text
}

// The accounts and the key IDs that a version 3 envelope's wraps name (ENVELOPE_V3_WRAP_SIZE bytes
// each, none for an empty wraps), as a bigint and a bytea array literal in wrap order, for
// DATABASE_OUTDATED_KEYS_*. The caller frees both.
databaseWrapKeyParams :: proc(wraps: []u8) -> (userIDs, keyIDs: cstring) {
	users := strings.builder_make()
	defer strings.builder_destroy(&users)
	keys := strings.builder_make()
	defer strings.builder_destroy(&keys)
	strings.write_byte(&users, '{')
	strings.write_byte(&keys, '{')
	for index in 0 ..< len(wraps) / common.ENVELOPE_V3_WRAP_SIZE {
		wrap := common.envelopeV3Wrap(wraps, index)
		if index > 0 {
			strings.write_byte(&users, ',')
			strings.write_byte(&keys, ',')
		}
		strings.write_int(&users, common.envelopeV3WrapUserID(wrap))
		keyID := common.envelopeV3WrapKeyID(wrap)
		keyIDHex := common.encodeBytesToHex(keyID[:])
		defer delete(keyIDHex)
		// bytea's hex input form, with its backslash escaped for the array literal.
		strings.write_string(&keys, `"\\x`)
		strings.write_string(&keys, keyIDHex)
		strings.write_byte(&keys, '"')
	}
	strings.write_byte(&users, '}')
	strings.write_byte(&keys, '}')
	userIDs, _ = strings.clone_to_cstring(strings.to_string(users))
	keyIDs, _ = strings.clone_to_cstring(strings.to_string(keys))
	return
}

// A DATABASE_OUTDATED_KEYS_LIST_SQL column as owned IDs, empty when every wrap was right.
databaseGetOutdatedUserIDs :: proc(result: pg.Result, column: i32) -> [dynamic]int {
	list := databaseGetText(result, 0, column)
	defer delete(list)
	return databaseParseIDList(list)
}

databaseExecuteFetchUserKeys :: proc(
	conn: pg.Conn,
	request: common.DatabaseFetchUserKeysRequest,
) -> common.DatabaseQueryResponse {
	requesterParam := databaseIntParam(request.requesterUserId)
	defer delete(requesterParam)
	idsParam := databaseIntArrayParam(request.userIds[:])
	defer delete(idsParam)
	params := [?][^]byte{transmute([^]byte)requesterParam, transmute([^]byte)idsParam}
	statement: cstring =
		request.digestsOnly ? DATABASE_FETCH_USER_KEY_DIGESTS_SQL : DATABASE_FETCH_USER_KEYS_SQL
	result := databaseExecParams(conn, statement, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}

	rows := pg.n_tuples(result)
	fetched: common.DatabaseFetchUserKeysResult
	if request.digestsOnly {
		reserve(&fetched.digests, int(rows))
	} else {
		reserve(&fetched.keys, int(rows))
	}
	for row in 0 ..< rows {
		userID, userIDOK := databaseGetInt(result, row, 0)
		if !userIDOK {
			continue
		}
		if request.digestsOnly {
			if digest, ok := databaseGetUserKeyDigest(result, row, 2, userID); ok {
				append(&fetched.digests, digest)
				continue
			}
		} else if bundle, ok := databaseGetUserKeyBundle(result, row, 2, userID); ok {
			append(&fetched.keys, bundle)
			continue
		}
		if databaseGetBool(result, row, 1) {
			append(&fetched.outdatedUserIds, userID)
		} else {
			append(&fetched.missingUserIds, userID)
		}
	}
	return databaseSuccess(fetched)
}
