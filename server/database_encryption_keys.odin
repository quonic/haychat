package server

import "../common"
import "core:fmt"
import "core:strings"
import "pg"

// Account encryption keys (protocol 16, migration 5, e2ee-design.md 3.1-3.2; one per device since
// protocol 50, migration 28, #86). The router verifies the signature of a published bundle with
// the session's device key before it reaches the database. The account key a bundle belongs to is
// always users.public_key and the device key user_devices.device_key; neither is stored with the
// bundle.

// Stores a bundle of device $7 of account $1: inserts it, replaces a different one, and leaves an
// identical one alone. $2 encryption key (hex), $3 createdAt, $4 signature (hex), $5 the ML-KEM
// algorithm and $6 its public key (hex), $8 the bundle version and $9 the names of its lists
// (hex). updated_at is when the device got these keys, and does not move for a new signature alone:
// DATABASE_ROOM_KEY_HELD_* asks whether a wrap is for the current keys.
//
// One row: whether another device of the account has the encryption key and whether the device has
// other keys that are not older (either way nothing is stored), whether the bundle was stored, and
// whether it replaced one. Every stored bundle is of a device that counts
// (databaseDropOutdatedBundles), so a removed device's key does not stand in the way.
//
// Not older is the clients' own rule (no rollback, e2ee-design.md 3.4): contacts who have the
// newer keys would refuse the older ones, and nobody could write to the device. Another device of
// the account may bring a bundle too, and must not bring back an old one. The same keys with an
// older signature change nothing: two copies of a profile sign them at different times. A stored
// bundle without an ML-KEM key (from before protocol 39) is served to nobody and stands in nobody's
// way, whatever its time.
// A bundle of an account that was banned while it waited in the queue is dropped without a word,
// like an identical one (DATABASE_ACTOR_ACCOUNT_SQL).
DATABASE_PUBLISH_ENCRYPTION_KEY_SQL ::
	"WITH other AS (SELECT 1 FROM user_encryption_keys o JOIN user_devices od " +
	"ON od.id = o.device_id WHERE o.user_id = $1::bigint " +
	"AND o.encryption_public_key = decode($2::text, 'hex') " +
	"AND od.device_key <> decode($7::text, 'hex')), " +
	"newer AS (SELECT 1 FROM user_encryption_keys n JOIN user_devices nd ON nd.id = n.device_id " +
	"WHERE n.user_id = $1::bigint AND nd.device_key = decode($7::text, 'hex') " +
	"AND n.kem_public_key IS NOT NULL AND n.created_at_unix >= $3::bigint " +
	"AND (n.encryption_public_key, n.kem_public_key) " +
	"IS DISTINCT FROM (decode($2::text, 'hex'), decode($6::text, 'hex'))), " +
	"upserted AS (INSERT INTO user_encryption_keys AS k " +
	"(device_id, user_id, encryption_public_key, created_at_unix, signature, kem_algorithm, " +
	"kem_public_key, bundle_version, device_lists) " +
	"SELECT d.id, d.user_id, decode($2::text, 'hex'), $3::bigint, decode($4::text, 'hex'), " +
	"$5::smallint, decode($6::text, 'hex'), $8::smallint, decode($9::text, 'hex') " +
	"FROM user_devices d WHERE d.user_id = " + DATABASE_ACTOR_ACCOUNT_SQL +
	" AND d.device_key = decode($7::text, 'hex') AND NOT EXISTS (SELECT 1 FROM other) " +
	"AND NOT EXISTS (SELECT 1 FROM newer) " +
	"ON CONFLICT (device_id) DO UPDATE SET " +
	"encryption_public_key = EXCLUDED.encryption_public_key, " +
	"created_at_unix = EXCLUDED.created_at_unix, signature = EXCLUDED.signature, " +
	"kem_algorithm = EXCLUDED.kem_algorithm, kem_public_key = EXCLUDED.kem_public_key, " +
	"bundle_version = EXCLUDED.bundle_version, device_lists = EXCLUDED.device_lists, " +
	"updated_at = CASE WHEN (k.encryption_public_key, k.kem_public_key) IS DISTINCT FROM " +
	"(EXCLUDED.encryption_public_key, EXCLUDED.kem_public_key) THEN now() ELSE k.updated_at END " +
	"WHERE (k.encryption_public_key, k.created_at_unix, k.signature, k.kem_algorithm, " +
	"k.kem_public_key, k.bundle_version, k.device_lists) IS DISTINCT FROM " +
	"(EXCLUDED.encryption_public_key, EXCLUDED.created_at_unix, EXCLUDED.signature, " +
	"EXCLUDED.kem_algorithm, EXCLUDED.kem_public_key, EXCLUDED.bundle_version, " +
	"EXCLUDED.device_lists) AND (EXCLUDED.created_at_unix >= k.created_at_unix " +
	"OR EXCLUDED.bundle_version > k.bundle_version) " +
	"RETURNING NOT (k.xmax = 0) AS replaced) " +
	"SELECT EXISTS (SELECT 1 FROM other)::text, EXISTS (SELECT 1 FROM newer)::text, " +
	"EXISTS (SELECT 1 FROM upserted)::text, " +
	"COALESCE((SELECT replaced FROM upserted), false)::text"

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

// What the server holds of the bundles of the users row aliased u, as common.EncryptionKeyStatus
// (protocol 43, #260), for UserSummary.encryptionKey: Current with a bundle of any device that has
// an ML-KEM key (protocol 39), Outdated with only one without, which ServerUserKeys never
// serves (post-quantum design 4.3, PQ1), and None without a row or an identity key to check one
// against. Its own alias is hk; read the column with databaseGetEncryptionKeyStatus.
DATABASE_ENCRYPTION_KEY_STATUS_SQL ::
	"(CASE WHEN u.public_key IS NULL THEN 0 ELSE COALESCE((SELECT max(CASE WHEN " +
	"hk.kem_public_key IS NULL THEN 1 ELSE 2 END) FROM user_encryption_keys hk " +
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

// Whether requester $1 may have the keys and device lists of account $2, one row if so.
DATABASE_MAY_HAVE_KEYS_SQL ::
	"WITH viewer AS (SELECT " + DATABASE_ACTOR_APPROVES_REGISTRATIONS_SQL + " AS sees_all) " +
	"SELECT 1 FROM viewer v JOIN users u ON u.id = $2::bigint AND " +
	DATABASE_FETCH_USER_KEYS_VISIBLE_SQL

// The devices and stored bundles of the accounts in $2 (a bigint array literal) that the requester
// $1 may see (DATABASE_FETCH_USER_KEYS_VISIBLE_SQL): one row per device, the accounts in the order
// asked and their devices by key, and one row for an account that has none. Columns: 0 the ID, 1
// the account key, the device's 2 key, 3 added_at and 4 removed_at (as in DATABASE_DEVICES_SQL),
// and its bundle's 5 X25519 key, 6 createdAt, 7 ML-KEM algorithm, 8 version and 9 list names, then
// the columns of the two statements below. An account without an identity key, an ID with no
// account and (protocol 25, D17, #103) an account the requester may not see all come back as one
// row with only the ID, so the answer lists them alike in missingUserIds. A version 1 row
// (protocol 43, #260) has a key and a NULL algorithm.
//
// The bundle fetch and the digest fetch (protocol 43, #259) are one statement with different
// last columns, so the digests show nothing about an account a fetch would not.
DATABASE_FETCH_USER_KEYS_SELECT_SQL ::
	"WITH viewer AS (SELECT " + DATABASE_ACTOR_APPROVES_REGISTRATIONS_SQL + " AS sees_all) " +
	"SELECT r.id::text, encode(u.public_key, 'hex'), encode(d.device_key, 'hex'), " +
	"d.added_at::text, d.removed_at::text, encode(k.encryption_public_key, 'hex'), " +
	"k.created_at_unix::text, k.kem_algorithm::text, k.bundle_version::text, " +
	"encode(k.device_lists, 'hex'), "
DATABASE_FETCH_USER_KEYS_FROM_SQL ::
	" FROM unnest($2::bigint[]) WITH ORDINALITY AS r(id, position) CROSS JOIN viewer v " +
	"LEFT JOIN users u ON u.id = r.id AND u.public_key IS NOT NULL AND " +
	DATABASE_FETCH_USER_KEYS_VISIBLE_SQL + " LEFT JOIN user_devices d ON d.user_id = u.id " +
	"LEFT JOIN user_encryption_keys k ON k.device_id = d.id " +
	"ORDER BY r.position, d.device_key"

// Column 10 the signature, 11 the ML-KEM key.
DATABASE_FETCH_USER_KEYS_SQL ::
	DATABASE_FETCH_USER_KEYS_SELECT_SQL +
	"encode(k.signature, 'hex'), encode(k.kem_public_key, 'hex')" +
	DATABASE_FETCH_USER_KEYS_FROM_SQL

// Column 10 the SHA-256 of the ML-KEM key, hashed here so that 64 keys do not cross the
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

// Reads a row's bundle (DATABASE_FETCH_USER_KEYS_SQL). False when there is none or anything of it
// is malformed; a version 1 row has no ML-KEM key.
@(private = "file")
databaseGetUserKeyBundle :: proc(
	result: pg.Result,
	row: i32,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	common.UserKeyBundle,
	bool,
) {
	bundle := common.UserKeyBundle {
		userId            = userID,
		identityPublicKey = accountKey,
	}
	createdAt, createdAtOK := databaseGetInt(result, row, 6)
	algorithm, algorithmOK := databaseGetInt(result, row, 7)
	version, versionOK := databaseGetInt(result, row, 8)
	names, namesOK := databaseGetDeviceListNames(result, row, 9)
	if !databaseGetHexBytes(result, row, 5, bundle.encryptionPublicKey[:]) ||
	   !createdAtOK ||
	   createdAt < 0 ||
	   !algorithmOK ||
	   algorithm != int(common.KEMAlgorithm.MLKEM768) ||
	   !versionOK ||
	   !namesOK ||
	   !databaseGetHexBytes(result, row, 10, bundle.signature[:]) ||
	   !databaseGetHexBytes(result, row, 11, bundle.kemPublicKey[:]) {
		return {}, false
	}
	bundle.createdAt = u64(createdAt)
	bundle.kemAlgorithm = .MLKEM768
	bundle.bundleVersion = u8(version)
	if bundle.bundleVersion == common.KEY_BUNDLE_VERSION_DEVICE {
		bundle.deviceTag = common.deviceTag(deviceKey)
		bundle.deviceLists = names
	}
	return bundle, true
}

// Reads the digest of a row's bundle (DATABASE_FETCH_USER_KEY_DIGESTS_SQL). False as
// databaseGetUserKeyBundle.
@(private = "file")
databaseGetDeviceBundleDigest :: proc(
	result: pg.Result,
	row: i32,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	common.DeviceBundleDigest,
	bool,
) {
	encryptionPublicKey: common.EncryptionPublicKeyBytes
	kemDigest: common.KEMPublicKeyDigest
	createdAt, createdAtOK := databaseGetInt(result, row, 6)
	algorithm, algorithmOK := databaseGetInt(result, row, 7)
	if !databaseGetHexBytes(result, row, 5, encryptionPublicKey[:]) ||
	   !createdAtOK ||
	   createdAt < 0 ||
	   !algorithmOK ||
	   algorithm != int(common.KEMAlgorithm.MLKEM768) ||
	   !databaseGetHexBytes(result, row, 10, kemDigest[:]) {
		return {}, false
	}
	return common.DeviceBundleDigest {
			deviceKey = deviceKey,
			digest = common.encryptionKeyBundleDigest(
				common.IdentityPublicKeyBytes(deviceKey),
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
	published, ok := databasePublishBundle(conn, request)
	if !ok {
		return databaseConnectionError(conn)
	}
	return databaseSuccess(published)
}

// Whether the bundle may be stored (EncryptionKeyRefusal), and then stores it. ok is false if the
// database failed.
databasePublishBundle :: proc(
	conn: pg.Conn,
	request: common.DatabasePublishEncryptionKeyRequest,
) -> (
	published: common.DatabasePublishEncryptionKeyResult,
	ok: bool,
) {
	bundle := request.bundle
	stored, loadOK := databaseLoadKnownLists(conn, bundle.userId, bundle.identityPublicKey)
	defer DatabaseKnownLists_deinit(&stored)
	if !loadOK {
		return {}, false
	}
	status := common.signInDeviceStatus(
		bundle.identityPublicKey,
		stored.known.devices[:],
		request.deviceKey,
	)
	if status != .Accepted {
		published.refusal = .NotADevice
		return published, true
	}
	names := bundle.deviceLists.names[:bundle.deviceLists.count]
	namesOK := (len(names) == 0) == (len(stored.known.lists) == 0)
	if !namesOK ||
	   common.KnownDeviceLists_missing(&stored.known, names).count > 0 ||
	   !common.KnownDeviceLists_coverRemovals(&stored.known, names) {
		published.refusal = .Lists
		return published, true
	}

	deviceKey := request.deviceKey
	keyHex := databaseHexParam(bundle.encryptionPublicKey[:])
	defer delete(keyHex)
	signatureHex := databaseHexParam(bundle.signature[:])
	defer delete(signatureHex)
	kemKeyHex := databaseHexParam(bundle.kemPublicKey[:])
	defer delete(kemKeyHex)
	deviceHex := databaseHexParam(deviceKey[:])
	defer delete(deviceHex)
	namesHex := databaseDeviceListNamesHex(bundle.deviceLists)
	defer delete(namesHex)
	result := databaseRoomLogQuery(
		conn,
		DATABASE_PUBLISH_ENCRYPTION_KEY_SQL,
		{
			fmt.tprintf("%d", bundle.userId),
			keyHex,
			fmt.tprintf("%d", bundle.createdAt),
			signatureHex,
			fmt.tprintf("%d", int(bundle.kemAlgorithm)),
			kemKeyHex,
			deviceHex,
			fmt.tprintf("%d", bundle.bundleVersion),
			namesHex,
		},
	)
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return {}, false
	}
	if databaseGetBool(result, 0, 0) {
		published.refusal = .OtherDevice
	} else if databaseGetBool(result, 0, 1) {
		published.refusal = .Older
	} else if databaseGetBool(result, 0, 2) {
		published.stored = true
		published.replaced = databaseGetBool(result, 0, 3)
		published.bundle = bundle
	}
	return published, true
}

// Whether requester may have the keys and device lists of an account.
databaseMayHaveKeysOf :: proc(
	conn: pg.Conn,
	requesterUserID: int,
	userID: int,
) -> (
	may: bool,
	ok: bool,
) {
	result := databaseRoomLogQuery(
		conn,
		DATABASE_MAY_HAVE_KEYS_SQL,
		{fmt.tprintf("%d", requesterUserID), fmt.tprintf("%d", userID)},
	)
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false, false
	}
	return pg.n_tuples(result) == 1, true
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
	withLists := make([dynamic]int)
	defer delete(withLists)
	for first := i32(0); first < rows; {
		userID, _ := databaseGetInt(result, first, 0)
		next := first + 1
		for next < rows {
			if other, _ := databaseGetInt(result, next, 0); other != userID {
				break
			}
			next += 1
		}
		if databaseAppendAccountKeys(result, first, next, userID, request.digestsOnly, &fetched) {
			append(&withLists, userID)
		}
		first = next
	}
	if !request.digestsOnly &&
	   len(withLists) > 0 &&
	   !databaseAppendKeyLists(conn, withLists[:], &fetched) {
		common.DatabaseFetchUserKeysResult_deinit(&fetched)
		return databaseConnectionError(conn)
	}
	return databaseSuccess(fetched)
}

// One account of the fetch, the rows first ..< next. Only the bundles of the devices that count are
// served, so an answer has at most DEVICES_ACTIVE_MAX of an account. An account that has lists has
// a digest without any bundle too: its lists are part of what a client keeps. Returns whether it
// has lists.
@(private = "file")
databaseAppendAccountKeys :: proc(
	result: pg.Result,
	first: i32,
	next: i32,
	userID: int,
	digestsOnly: bool,
	fetched: ^common.DatabaseFetchUserKeysResult,
) -> (
	hasLists: bool,
) {
	accountKey: common.IdentityPublicKeyBytes
	if !databaseGetHexBytes(result, first, 1, accountKey[:]) {
		append(&fetched.missingUserIds, userID)
		return false
	}
	devices: [common.DEVICES_EVER_MAX]common.DeviceEntry
	count := 0
	for row in first ..< next {
		device: common.DeviceEntry
		addedOK, removedOK: bool
		device.addedAt, addedOK = databaseGetU64(result, row, 3)
		device.removedAt, removedOK = databaseGetU64(result, row, 4)
		if databaseGetHexBytes(result, row, 2, device.deviceKey[:]) &&
		   addedOK &&
		   removedOK &&
		   device.addedAt > 0 &&
		   count < len(devices) {
			devices[count] = device
			count += 1
		}
	}
	digests: [common.DEVICES_ACTIVE_MAX]common.DeviceBundleDigest
	bundleCount := 0
	outdated := false
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for active in common.activeDevices(accountKey, devices[:count], &buffer) {
		for row in first ..< next {
			deviceKey: common.DevicePublicKeyBytes
			if !databaseGetHexBytes(result, row, 2, deviceKey[:]) ||
			   deviceKey != active.deviceKey {
				continue
			}
			if digestsOnly {
				if digest, ok := databaseGetDeviceBundleDigest(result, row, deviceKey); ok {
					digests[bundleCount] = digest
					bundleCount += 1
				} else {
					outdated ||= !pg.get_is_null(result, row, 5)
				}
			} else if bundle, ok := databaseGetUserKeyBundle(
				result,
				row,
				userID,
				accountKey,
				deviceKey,
			); ok {
				append(&fetched.keys, bundle)
				bundleCount += 1
			} else {
				outdated ||= !pg.get_is_null(result, row, 5)
			}
			break
		}
	}
	if digestsOnly && (bundleCount > 0 || count > 0) {
		append(
			&fetched.digests,
			common.UserKeyDigest {
				userId = userID,
				digest = common.accountKeyDigest(
					accountKey,
					devices[:count],
					digests[:bundleCount],
				),
			},
		)
	} else if bundleCount == 0 {
		append(outdated ? &fetched.outdatedUserIds : &fetched.missingUserIds, userID)
	}
	return count > 0
}

// The lists of ServerUserKeys: per account those its served bundles name first, and then its newest
// ones, at most DEVICE_LISTS_SERVED_MAX.
@(private = "file")
databaseAppendKeyLists :: proc(
	conn: pg.Conn,
	userIDs: []int,
	fetched: ^common.DatabaseFetchUserKeysResult,
) -> bool {
	idsParam := databaseIntArrayParam(userIDs)
	defer delete(idsParam)
	result := databaseRoomLogQuery(conn, DATABASE_USER_KEY_LISTS_SQL, {string(idsParam)})
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	lastID, count := 0, 0
	for row in 0 ..< pg.n_tuples(result) {
		userID, _ := databaseGetInt(result, row, 0)
		if userID != lastID {
			lastID, count = userID, 0
		}
		if count == common.DEVICE_LISTS_SERVED_MAX {
			continue
		}
		if list := databaseGetOwnedHexBytes(result, row, 1); list != nil {
			append(&fetched.deviceLists, common.UserDeviceList{userId = userID, list = list})
			count += 1
		}
	}
	return true
}
