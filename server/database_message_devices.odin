package server

import "../common"
import "core:strconv"
import "core:strings"
import "pg"

// Messages and devices (#86 package MD3, protocol 54, migration 34,
// docs/plan/2026-12-24-multi-device.md, sections 5.4 and 7.2): the parts that the statements of
// room messages, direct messages, edits, deletes and pages share.
//
// - Who signed: every message, edit and author's delete is stored with its common.MessageSigner.
//   The router checked the signature with the session's device key. Whether that device and the
//   lists it names are the account's is asked in the statement that stores the message, so a
//   device that is removed meanwhile stores nothing.
// - Whom a direct message is sealed for: the core stays in the message's row, and every wrap goes
//   into a row of its own with the device it was made for. A page hands a device the core with its
//   own wrap (DATABASE_DIRECT_SEALED_*, database_direct_messages.odin), and from the envelope's
//   leaf hashes the worker computes the path to the root.
//
// Aliases start with sg and dk.

// The verdict on a signer, as the CTE signer(verdict): 'known', 'unknown_device_list' or
// 'device_refused' (common.MessageSignerVerdict):
//
//   DATABASE_SIGNER_OPEN_SQL + account + DATABASE_SIGNER_DEVICE_SQL + device key +
//   DATABASE_SIGNER_BYTES_SQL + signer + DATABASE_SIGNER_CLOSE_SQL
//
// the last two as hex. A signer without a list is for an account that has none: one that says so
// although the account has some does not know them, and is told the same as one that names a list
// the server does not have. An empty signer is no question at all: the moderation delete has none,
// and everything else without one was refused by the router (common.messageSignerKeyOfDevice).
DATABASE_SIGNER_OPEN_SQL ::
	"signer AS (SELECT CASE WHEN sg.bytes = ''::bytea THEN 'known' " +
	"WHEN NOT EXISTS (SELECT 1 FROM user_devices sg_d WHERE sg_d.user_id = sg.account " +
	"AND sg_d.device_key = sg.device_key AND sg_d.removed_at = 0) THEN 'device_refused' " +
	"WHEN (octet_length(sg.bytes) = 8 AND EXISTS (SELECT 1 FROM user_device_lists sg_l " +
	"WHERE sg_l.user_id = sg.account)) OR EXISTS (SELECT 1 " +
	"FROM generate_series(9, octet_length(sg.bytes), 16) AS sg_n(at) WHERE NOT EXISTS (" +
	"SELECT 1 FROM user_device_lists sg_l WHERE sg_l.user_id = sg.account " +
	"AND substring(sg_l.list_hash FROM 1 FOR 16) = substring(sg.bytes FROM sg_n.at FOR 16))) " +
	"THEN 'unknown_device_list' ELSE 'known' END AS verdict FROM (SELECT "
DATABASE_SIGNER_DEVICE_SQL :: "::bigint AS account, decode("
DATABASE_SIGNER_BYTES_SQL :: "::text, 'hex') AS device_key, decode("
DATABASE_SIGNER_CLOSE_SQL :: "::text, 'hex') AS bytes) sg)"

// The same as a branch of the CASE that decides an edit or a delete, after every branch that says
// something about the message.
DATABASE_SIGNER_OUTCOME_SQL ::
	"WHEN (SELECT verdict FROM signer) <> 'known' THEN (SELECT verdict FROM signer) "

// The wraps of a sealed envelope with the device that each is for, as the CTE
// wrapped(ord, user_id, key_id, device_id, device_key), one row per wrap: OPEN + accounts + KEYS +
// key IDs + CLOSE, with the two arrays of databaseWrapKeyParams. device_id and device_key are NULL
// for a wrap that names no current key of one of the account's active devices.
DATABASE_WRAPPED_OPEN_SQL ::
	"wrapped AS (SELECT dk_w.ord, dk_w.user_id, dk_w.key_id, dk_d.id AS device_id, " +
	"dk_d.device_key FROM unnest("
DATABASE_WRAPPED_KEYS_SQL :: "::bigint[], "
DATABASE_WRAPPED_CLOSE_SQL ::
	"::bytea[]) WITH ORDINALITY AS dk_w(user_id, key_id, ord) " +
	"LEFT JOIN (user_encryption_keys dk_k JOIN user_devices dk_d ON dk_d.id = dk_k.device_id " +
	"AND dk_d.removed_at = 0) ON dk_k.user_id = dk_w.user_id AND dk_k.key_id = dk_w.key_id)"

// Whether the wraps of a sealed direct message or edit are the right ones, as the CTEs wrapped
// (above) and outdated(user_id), the accounts that the sender has to fetch the keys of
// (common.ServerSealRefusedPayload):
//
//   DATABASE_DEVICE_WRAPS_OPEN_SQL + accounts + DATABASE_DEVICE_WRAPS_KEYS_SQL + key IDs +
//   DATABASE_DEVICE_WRAPS_LEFT_OUT_SQL + keys left out + DATABASE_DEVICE_WRAPS_SENDER_SQL +
//   sender + DATABASE_DEVICE_WRAPS_RECIPIENT_SQL + recipient + DATABASE_DEVICE_WRAPS_CLOSE_SQL
//
// with the arrays of databaseWrapKeyParams and databaseKeyIDArrayParam, all '{}' for a plaintext
// message, for which both CTEs are empty. An account is outdated when a wrap names no current key
// of one of its active devices, or when such a device has a key without a wrap that the sender did
// not leave out by name. The names of the keys left out are not stored: whom a message is sealed
// for is the sender's decision, and this check only finds the devices it did not know of.
DATABASE_DEVICE_WRAPS_OPEN_SQL :: DATABASE_WRAPPED_OPEN_SQL
DATABASE_DEVICE_WRAPS_KEYS_SQL :: DATABASE_WRAPPED_KEYS_SQL
DATABASE_DEVICE_WRAPS_LEFT_OUT_SQL ::
	DATABASE_WRAPPED_CLOSE_SQL + ", outdated AS (" +
	"SELECT dk_w.user_id FROM wrapped dk_w WHERE dk_w.device_id IS NULL " +
	"UNION SELECT dk_k.user_id FROM user_encryption_keys dk_k " +
	"JOIN user_devices dk_d ON dk_d.id = dk_k.device_id AND dk_d.removed_at = 0 " +
	"WHERE EXISTS (SELECT 1 FROM wrapped) AND dk_k.key_id IS NOT NULL " +
	"AND NOT EXISTS (SELECT 1 FROM wrapped dk_w WHERE dk_w.device_id = dk_k.device_id) " +
	"AND dk_k.key_id <> ALL ("
DATABASE_DEVICE_WRAPS_SENDER_SQL :: "::bytea[]) AND dk_k.user_id IN ("
DATABASE_DEVICE_WRAPS_RECIPIENT_SQL :: "::bigint, "
DATABASE_DEVICE_WRAPS_CLOSE_SQL :: "::bigint))"

// The wraps that the statement stored, for the router, which hands each connected device its own
// (databaseGetDeviceWraps): "account:device key:position,...".
DATABASE_DEVICE_WRAPS_LIST_SQL ::
	"COALESCE((SELECT string_agg(user_id::text || ':' || encode(device_key, 'hex') || ':' || " +
	"(ord - 1)::text, ',' ORDER BY ord) FROM wrapped WHERE device_id IS NOT NULL), '')"

// The wraps of a direct message, or of an edit, that was stored earlier, for one that is announced
// from the database alone (database_unknown_outcomes.odin). Two columns, read by
// databaseGetStoredDeviceWraps: OPEN + wrap_hashes + MESSAGE (or EDIT) + the row's ID + CLOSE. The
// second is as above, with the wrap: "account:device key:position:wrap,...". Both are '' for a
// plaintext one and for a tombstone.
DATABASE_STORED_DEVICE_WRAPS_OPEN_SQL :: "COALESCE(encode("
DATABASE_STORED_DEVICE_WRAPS_MESSAGE_SQL ::
	DATABASE_STORED_DEVICE_WRAPS_SQL + "direct_message_wraps sw_w JOIN user_devices sw_d " +
	"ON sw_d.id = sw_w.device_id WHERE sw_w.message_id = "
DATABASE_STORED_DEVICE_WRAPS_EDIT_SQL ::
	DATABASE_STORED_DEVICE_WRAPS_SQL + "direct_message_edit_wraps sw_w JOIN user_devices sw_d " +
	"ON sw_d.id = sw_w.device_id WHERE sw_w.edit_id = "
DATABASE_STORED_DEVICE_WRAPS_CLOSE_SQL :: "), '')"
DATABASE_STORED_DEVICE_WRAPS_COLUMN_COUNT :: 2
@(private = "file")
DATABASE_STORED_DEVICE_WRAPS_SQL ::
	", 'hex'), ''), COALESCE((SELECT string_agg(sw_d.user_id::text || ':' || " +
	"encode(sw_d.device_key, 'hex') || ':' || sw_w.position::text || ':' || " +
	"encode(sw_w.wrap, 'hex'), ',' ORDER BY sw_w.position) FROM "

// Stores the wraps of a new direct message, or of an edit, whose row the CTE stored returns, as a
// CTE of its own: OPEN + the wraps (hex, ENVELOPE_V3_WRAP_SIZE bytes each, in wrapped's order) +
// CLOSE.
DATABASE_DIRECT_WRAPS_STORE_OPEN_SQL ::
	"wraps AS (INSERT INTO direct_message_wraps (message_id, " + DATABASE_WRAPS_STORE_SQL
DATABASE_DIRECT_EDIT_WRAPS_STORE_OPEN_SQL ::
	"wraps AS (INSERT INTO direct_message_edit_wraps (edit_id, " + DATABASE_WRAPS_STORE_SQL
@(private = "file")
DATABASE_WRAPS_STORE_SQL ::
	"device_id, position, wrap) SELECT s.id, w.device_id, (w.ord - 1)::smallint, " +
	"substring(decode("
DATABASE_WRAPS_STORE_CLOSE_SQL ::
	"::text, 'hex') FROM ((w.ord - 1) * 1152 + 1)::integer FOR 1152) " +
	"FROM stored s CROSS JOIN wrapped w)"

// The two parameters of DATABASE_READER_*. The caller frees both.
databaseReaderParams :: proc(reader: common.MessageReaderDevice) -> (deviceKey, held: cstring) {
	key := reader.deviceKey
	return databaseHexCString(key == {} ? nil : key[:]), databaseKeyIDArrayParam(reader.heldKeys[:])
}

// A signer column (hex, '' for none). A malformed one, which the table refuses, reads as none, so
// the client looks for the account key's own signature and finds that it does not fit.
databaseGetMessageSigner :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
) -> common.MessageSigner {
	data := databaseGetOwnedHexBytes(result, row, column)
	defer delete(data)
	signer, _ := common.messageSignerFromBytes(data)
	return signer
}

// The verdict column of a statement with the CTE signer.
databaseGetMessageSignerVerdict :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
) -> common.MessageSignerVerdict {
	word := databaseGetText(result, row, column)
	defer delete(word)
	switch word {
	case "known":
		return .Known
	case "unknown_device_list":
		return .UnknownList
	}
	return .Refused
}

// "{...}" of key IDs as a bytea array literal. The caller frees it.
databaseKeyIDArrayParam :: proc(keyIDs: []common.EncryptionKeyID) -> cstring {
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	strings.write_byte(&builder, '{')
	for keyID, index in keyIDs {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		databaseWriteKeyID(&builder, keyID)
	}
	strings.write_byte(&builder, '}')
	text, _ := strings.clone_to_cstring(strings.to_string(builder))
	return text
}

// One element of such a literal: bytea's hex input form, with its backslash escaped.
databaseWriteKeyID :: proc(builder: ^strings.Builder, keyID: common.EncryptionKeyID) {
	keyID := keyID
	text := common.encodeBytesToHex(keyID[:])
	defer delete(text)
	strings.write_string(builder, `"\\x`)
	strings.write_string(builder, text)
	strings.write_byte(builder, '"')
}

// A sealed direct message or edit as the statement stores it, in pieces that borrow the envelope;
// all empty for a plaintext one.
DatabaseDirectEnvelope :: struct {
	core:       []u8,
	wraps:      []u8,
	hashes:     []u8,
	hashBuffer: [common.SEALED_ENVELOPE_MAX_WRAPS * common.ENVELOPE_TREE_HASH_SIZE]u8,
}

// Fills parts in place, since its hashes point into it. envelope is empty or was accepted by
// common.checkEnvelopeV3Structure.
databaseSplitDirectEnvelope :: proc(envelope: []u8, parts: ^DatabaseDirectEnvelope) {
	checked, err := common.checkEnvelopeV3Structure(envelope)
	if err != .None {
		return
	}
	parts.wraps = checked.wraps
	parts.core = envelope[:len(envelope) - len(checked.wraps)]
	parts.hashes = parts.hashBuffer[:checked.wrapCount * common.ENVELOPE_TREE_HASH_SIZE]
	common.envelopeV3LeafHashes(parts.wraps, parts.hashes)
}

// What each device gets of the message that was just stored, from the statement's
// DATABASE_DEVICE_WRAPS_LIST_SQL column. Owned.
databaseGetDeviceWraps :: proc(
	result: pg.Result,
	column: i32,
	parts: ^DatabaseDirectEnvelope,
) -> [dynamic]common.DirectMessageDeviceWrap {
	if len(parts.wraps) == 0 {
		return nil
	}
	text := databaseGetText(result, 0, column)
	defer delete(text)
	devices := make([dynamic]common.DirectMessageDeviceWrap)
	remaining := text
	for entry in strings.split_iterator(&remaining, ",") {
		device, position, _, ok := databaseParseDeviceWrap(entry)
		if !ok || position >= len(parts.wraps) / common.ENVELOPE_V3_WRAP_SIZE {
			continue
		}
		device.ownWrap = common.directMessageWrapFromHashes(
			common.envelopeV3Wrap(parts.wraps, position),
			position,
			parts.hashes,
		)
		append(&devices, device)
	}
	return devices
}

// The same for one that was stored earlier, from the two columns of DATABASE_STORED_DEVICE_WRAPS_*
// starting at first. Owned.
databaseGetStoredDeviceWraps :: proc(
	result: pg.Result,
	first: i32,
) -> [dynamic]common.DirectMessageDeviceWrap {
	hashes := databaseGetOwnedHexBytes(result, 0, first)
	defer delete(hashes)
	if len(hashes) == 0 {
		return nil
	}
	text := databaseGetText(result, 0, first + 1)
	defer delete(text)
	devices := make([dynamic]common.DirectMessageDeviceWrap)
	remaining := text
	for entry in strings.split_iterator(&remaining, ",") {
		wrap: [common.ENVELOPE_V3_WRAP_SIZE]u8
		device, position, wrapText, ok := databaseParseDeviceWrap(entry)
		if !ok || !common.decodeHexIntoBuffer(wrapText, wrap[:]) {
			continue
		}
		device.ownWrap = common.directMessageWrapFromHashes(wrap[:], position, hashes)
		append(&devices, device)
	}
	return devices
}

// One entry of either list, without its ownWrap; rest is what follows the position (borrowed).
databaseParseDeviceWrap :: proc(
	entry: string,
) -> (
	device: common.DirectMessageDeviceWrap,
	position: int,
	rest: string,
	ok: bool,
) {
	rest = entry
	userText, _ := strings.split_iterator(&rest, ":")
	keyText, _ := strings.split_iterator(&rest, ":")
	positionText, _ := strings.split_iterator(&rest, ":")
	device.userId = strconv.parse_int(userText, 10) or_return
	position = strconv.parse_int(positionText, 10) or_return
	ok = position >= 0 && common.decodeHexIntoBuffer(keyText, device.deviceKey[:])
	return
}
