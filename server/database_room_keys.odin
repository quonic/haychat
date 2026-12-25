package server

import "../common"
import "core:slice"
import "core:strings"
import "pg"

// Sender chains in encrypted rooms (protocol 19, migration 8, e2ee-design.md 6.4): storing and
// fetching SenderKey envelopes, and the check behind a key request. Protocol 20 (migration 9,
// design 6.6): RoomKeyForward envelopes in Full history rooms, stored next to them with their
// forwarder, and key requests that every member of a Full history room is asked. Protocol 55
// (migration 35, #86): wraps, forwards and rejects are for one device each, and every chain belongs
// to one. The router has already checked an envelope's structure and its signature by the session's
// device (router_room_keys.odin); every rule that depends on the room's state is one statement
// here, so a membership or log change between the check and the store cannot slip through.
//
// Nothing here allocates from the temporary allocator.

// The device whose chain an envelope or a message is on, as a bytea expression, NULL while no
// envelope of the chain is stored: OPEN + the room + SENDER + the account + EPOCH + the epoch +
// CHAIN + the chain ID (bytea) + CLOSE. An envelope from before protocol 55 names no device, because
// it is of the account key's.
DATABASE_CHAIN_DEVICE_OPEN_SQL ::
	"(SELECT COALESCE(cd_e.device_key, cd_u.public_key) FROM room_key_envelopes cd_e " +
	"JOIN users cd_u ON cd_u.id = cd_e.sender_user_id WHERE cd_e.room_id = "
DATABASE_CHAIN_DEVICE_SENDER_SQL :: " AND cd_e.sender_user_id = "
DATABASE_CHAIN_DEVICE_EPOCH_SQL :: " AND cd_e.epoch = "
DATABASE_CHAIN_DEVICE_CHAIN_SQL :: " AND cd_e.chain_id = "
DATABASE_CHAIN_DEVICE_CLOSE_SQL :: " ORDER BY cd_e.id LIMIT 1)"

// Whether a sealed room message or edit is on a chain of the device that signed it (protocol 55,
// D42), as the CTE chain(verdict): 'ok', 'unknown_device' (the member log does not have the device
// among those of its account), 'stale_epoch' (the server has no envelope of the chain at that
// epoch, and a sender uses a chain only when it has) or 'other_device'. 'ok' for a plaintext one.
// OPEN + whether it is sealed + SIGNER + the session's device (hex) + WRITES +
// DATABASE_ROOM_DEVICE_WRITES_* + CHAIN + DATABASE_CHAIN_DEVICE_* + CLOSE.
DATABASE_CHAIN_VERDICT_OPEN_SQL ::
	"chain AS (SELECT CASE WHEN NOT cv.sealed THEN 'ok' WHEN NOT cv.writes THEN 'unknown_device' " +
	"WHEN cv.owner IS NULL THEN 'stale_epoch' WHEN cv.owner <> cv.signer THEN 'other_device' " +
	"ELSE 'ok' END AS verdict FROM (SELECT "
DATABASE_CHAIN_VERDICT_SIGNER_SQL :: " AS sealed, decode("
DATABASE_CHAIN_VERDICT_WRITES_SQL :: "::text, 'hex') AS signer, "
DATABASE_CHAIN_VERDICT_CHAIN_SQL :: " AS writes, "
DATABASE_CHAIN_VERDICT_CLOSE_SQL :: " AS owner) cv)"

// $1 room, $2 the chain's sender, $3 epoch, $4 chain ID (hex), $5 the wraps' user IDs (an array
// literal, one per wrap), $6 the envelope's core (hex), $7 the forwarder (0 for a SenderKey
// envelope, which a device of $2 sealed), $8 the wraps (hex), one ENVELOPE_V3_WRAP_SIZE (1152)
// bytes each in $5's order, $9 the key IDs they name (an array literal in the same order), $10 the
// wraps' leaf hashes (hex, common.envelopeV3LeafHashes), $11 the hash of the log's entry (hex), $12
// the device whose chain it is (hex), $13 the session's device (hex) and $14 its signer (hex).
//
// Protocol 40 (migration 22, PQ2): the row keeps the signed core, and each wrap goes into
// room_key_envelope_wraps with its recipient in the same statement. Protocol 49 (migration 27,
// forward secrecy design 7.1): with its position, and the row keeps the leaf hashes, from which a
// fetch computes the wrap's path to the root in the core. Nothing is stored while a wrap names no
// current key of its account.
//
// A SenderKey envelope is stored only when the room is encrypted, the sender is a member, every
// wrap names a member, and the epoch is the room's log version or, for a re-seal answering a
// key request, an older epoch whose chain is already stored. A RoomKeyForward (protocol 20)
// needs the forwarder to be a member, every wrap a member, the room's history Full, an epoch
// whose chain (sender, chain ID) is already stored, and at least one wrap for a key that does not
// hold the chain yet. Protocol 55: only those wraps are stored (the first forward wins for each
// device; later ones are dropped). A key holds the chain when a stored envelope of it has a wrap
// that names the key. An envelope from before protocol 49 names no key, and for it the times decide
// (protocol 34, #78): it counts for the account key's device, the only one there was, when it was
// stored no earlier than that device's current encryption key (user_encryption_keys.updated_at).
//
// Protocol 55 (#86): the session's device may write in the room as its log says now
// (DATABASE_ROOM_DEVICE_WRITES_*), $11 is the entry that the log has at the epoch, and the chain is
// the device's that the envelope says: the session's own for a new one, the stored one otherwise.
// $11 is compared because one member could otherwise make the room fail for everybody: a reader who
// finds another entry under a valid signature takes the server for a liar.
//
// A storing account that was banned while the envelope waited in the queue is no member (a ban
// takes it out of the room only where the member log can be changed).
//
// One row: whether the room exists, its flag, the storing account's membership, its log version,
// the chain's device (hex, '' for a new chain), how many wraps name non-members, the stored row's
// ID, the room's history visibility, whether there is a wrap to store, the wraps that were
// (DATABASE_DEVICE_WRAPS_LIST_SQL's form), the accounts whose keys are outdated, the verdict on the
// signer, whether the device may write, and whether the log's entry is the one that $11 says.
DATABASE_STORE_ROOM_KEY_ENVELOPE_SQL ::
	"WITH " + DATABASE_SIGNER_OPEN_SQL + DATABASE_STORE_ROOM_KEY_ACCOUNT_SQL +
	DATABASE_SIGNER_DEVICE_SQL + "$13" + DATABASE_SIGNER_BYTES_SQL + "$14" +
	DATABASE_SIGNER_CLOSE_SQL + ", " +
	"room AS (SELECT encrypted, log_version, history_visibility FROM rooms " +
	"WHERE id = $1::bigint), " +
	"member AS (SELECT 1 FROM room_members WHERE room_id = $1::bigint " +
	"AND user_id = " + DATABASE_ACTING_ACCOUNT_OPEN_SQL + DATABASE_STORE_ROOM_KEY_ACCOUNT_SQL +
	DATABASE_ACTING_ACCOUNT_CLOSE_SQL + "), " +
	"device AS (SELECT " + DATABASE_ROOM_DEVICE_WRITES_OPEN_SQL + "$1::bigint" +
	DATABASE_ROOM_DEVICE_WRITES_ROOM_SQL + DATABASE_STORE_ROOM_KEY_ACCOUNT_SQL +
	DATABASE_ROOM_DEVICE_WRITES_ACCOUNT_SQL + "decode($13::text, 'hex')" +
	DATABASE_ROOM_DEVICE_WRITES_CLOSE_SQL + " AS writes, " +
	"EXISTS (SELECT 1 FROM room_log_entries WHERE room_id = $1::bigint " +
	"AND version = $3::bigint AND sha256(entry) = decode($11::text, 'hex')) AS same_log, " +
	DATABASE_CHAIN_DEVICE_OPEN_SQL + "$1::bigint" + DATABASE_CHAIN_DEVICE_SENDER_SQL +
	"$2::bigint" + DATABASE_CHAIN_DEVICE_EPOCH_SQL + "$3::bigint" +
	DATABASE_CHAIN_DEVICE_CHAIN_SQL + "decode($4::text, 'hex')" +
	DATABASE_CHAIN_DEVICE_CLOSE_SQL + " AS chain), " +
	DATABASE_WRAPPED_OPEN_SQL + "$5" + DATABASE_WRAPPED_KEYS_SQL + "$9" +
	DATABASE_WRAPPED_CLOSE_SQL + ", " +
	"outdated AS (SELECT DISTINCT user_id FROM wrapped WHERE device_id IS NULL), " +
	DATABASE_STORE_ROOM_KEY_WANTED_SQL +
	DATABASE_STORE_ROOM_KEY_STORE_SQL

// The account that stores the envelope.
@(private = "file")
DATABASE_STORE_ROOM_KEY_ACCOUNT_SQL ::
	"(CASE WHEN $7::bigint > 0 THEN $7::bigint ELSE $2::bigint END)"

// The CTE wanted(ord): the wraps to store, all of a SenderKey envelope and those of a forward whose
// key does not hold the chain.
@(private = "file")
DATABASE_STORE_ROOM_KEY_WANTED_SQL ::
	"wanted AS (SELECT n.ord FROM wrapped n WHERE $7::bigint = 0 OR n.device_id IS NULL " +
	"OR NOT EXISTS (SELECT 1 FROM room_key_envelopes e WHERE e.room_id = $1::bigint " +
	"AND e.sender_user_id = $2::bigint AND e.epoch = $3::bigint " +
	"AND e.chain_id = decode($4::text, 'hex') AND n.user_id = ANY (e.recipient_user_ids) " +
	"AND CASE WHEN e.wrap_hashes IS NOT NULL THEN EXISTS (SELECT 1 " +
	"FROM room_key_envelope_wraps w WHERE w.envelope_id = e.id AND w.user_id = n.user_id " +
	"AND w.key_id = n.key_id) ELSE n.device_key = (SELECT u.public_key FROM users u " +
	"WHERE u.id = n.user_id) AND e.created_at >= (SELECT k.updated_at " +
	"FROM user_encryption_keys k WHERE k.device_id = n.device_id) END)), "

@(private = "file")
DATABASE_STORE_ROOM_KEY_STORE_SQL ::
	"outsiders AS (SELECT count(*) AS n FROM wrapped r " +
	"WHERE NOT EXISTS (SELECT 1 FROM room_members rm WHERE rm.room_id = $1::bigint " +
	"AND rm.user_id = r.user_id)), " +
	"ok AS (SELECT 1 FROM room r CROSS JOIN device d WHERE r.encrypted " +
	"AND EXISTS (SELECT 1 FROM member) AND (SELECT n FROM outsiders) = 0 " +
	"AND NOT EXISTS (SELECT 1 FROM outdated) AND EXISTS (SELECT 1 FROM wanted) " +
	"AND (SELECT verdict FROM signer) = 'known' AND d.writes AND d.same_log " +
	"AND CASE WHEN d.chain IS NULL THEN $7::bigint = 0 AND $3::bigint = r.log_version " +
	"AND $12::text = $13::text ELSE d.chain = decode($12::text, 'hex') " +
	"AND $3::bigint <= r.log_version END " +
	"AND ($7::bigint = 0 OR r.history_visibility = 2)), " +
	"stored AS (INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
	"recipient_user_ids, envelope, forwarder_user_id, wrap_hashes, log_hash, device_key, signer) " +
	"SELECT $1::bigint, $3::bigint, $2::bigint, decode($4::text, 'hex'), " +
	"ARRAY(SELECT DISTINCT u.id FROM unnest($5::bigint[]) AS u(id) ORDER BY u.id), " +
	"decode($6::text, 'hex'), NULLIF($7::bigint, 0), decode($10::text, 'hex'), " +
	"decode($11::text, 'hex'), decode($12::text, 'hex'), decode($14::text, 'hex') " +
	"WHERE EXISTS (SELECT 1 FROM ok) RETURNING id), " +
	"wraps AS (INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap, position) " +
	"SELECT s.id, w.user_id, substring(b.bytes FROM ((w.ord - 1) * 1152 + 1)::integer FOR 1152), " +
	"(w.ord - 1)::smallint FROM stored s CROSS JOIN (SELECT decode($8::text, 'hex') AS bytes) b " +
	"CROSS JOIN wrapped w JOIN wanted USING (ord) RETURNING user_id, position) " +
	"SELECT EXISTS (SELECT 1 FROM room)::text, " +
	"COALESCE((SELECT encrypted FROM room), false)::text, " +
	"EXISTS (SELECT 1 FROM member)::text, " +
	"COALESCE((SELECT log_version FROM room), 0)::text, COALESCE(encode(d.chain, 'hex'), ''), " +
	"(SELECT n FROM outsiders)::text, s.id::text, " +
	"COALESCE((SELECT history_visibility FROM room), 0)::text, " +
	"EXISTS (SELECT 1 FROM wanted)::text, " +
	"COALESCE((SELECT string_agg(w.user_id::text || ':' || encode(w.device_key, 'hex') || ':' || " +
	"i.position::text, ',' ORDER BY w.ord) FROM wraps i JOIN wrapped w " +
	"ON w.ord = i.position + 1), ''), " + DATABASE_OUTDATED_KEYS_LIST_SQL + ", " +
	"(SELECT verdict FROM signer), d.writes::text, d.same_log::text " +
	"FROM device d LEFT JOIN stored s ON true"

// The keys that a device can open wraps with, as the CTE own(device_id, key_id, held, first) after
// the CTE reader (DATABASE_READER_*): its current key (NULL without one), the older ones that it
// says it holds, and whether it is the account key's, for which every wrap from before protocol 49
// was made.
@(private = "file")
DATABASE_ROOM_KEY_OWN_SQL ::
	"own AS (SELECT r.device_id, (SELECT k.key_id FROM user_encryption_keys k " +
	"WHERE k.device_id = r.device_id) AS key_id, r.held, EXISTS (SELECT 1 FROM user_devices d " +
	"JOIN users u ON u.id = d.user_id AND u.public_key = d.device_key WHERE d.id = r.device_id) " +
	"AS first FROM reader r)"

// $1 the requester, $2 the room, $3 sinceEpoch, $4 afterId, $5 the page size plus one, $6 and $7 the
// requester's device and the older keys it holds (DATABASE_READER_*). Members only; only envelopes
// with a wrap for the device, forwards (protocol 20) included with their forwarder (0 for a
// SenderKey envelope), and (protocol 40) the device's own wrap of a version 2 or 3 envelope, NULL
// for a version 1 row; for version 3 also the wrap's position and the row's leaf hashes. A device
// gets the wrap for its current key, or else one for a key it holds; wraps from before protocol 49
// name no key, and every device of the account gets them. One row per envelope, and one with NULL
// envelope columns when there is nothing to send.
DATABASE_FETCH_ROOM_KEYS_SQL ::
	"WITH " + DATABASE_READER_OPEN_SQL + "$1" + DATABASE_READER_DEVICE_SQL + "$6" +
	DATABASE_READER_HELD_SQL + "$7" + DATABASE_READER_CLOSE_SQL + ", " +
	DATABASE_ROOM_KEY_OWN_SQL + ", " +
	"allowed AS (SELECT EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $1::bigint) AS ok) " +
	"SELECT a.ok::text, e.id::text, e.epoch::text, e.sender_user_id::text, " +
	"encode(e.chain_id, 'hex'), encode(e.envelope, 'hex'), " +
	"COALESCE(e.forwarder_user_id, 0)::text, encode(e.wrap, 'hex'), e.position::text, " +
	"encode(e.wrap_hashes, 'hex'), " +
	"COALESCE((SELECT max(id) FROM room_key_envelopes), 0)::text, " +
	"COALESCE(encode(e.log_hash, 'hex'), ''), encode(e.device_key, 'hex'), " +
	"COALESCE(encode(e.signer, 'hex'), '') FROM allowed a " +
	"LEFT JOIN LATERAL (SELECT k.id, k.epoch, k.sender_user_id, k.chain_id, k.envelope, " +
	"k.forwarder_user_id, k.wrap_hashes, k.log_hash, k.signer, w.wrap, w.position, " +
	"COALESCE(k.device_key, (SELECT u.public_key FROM users u WHERE u.id = k.sender_user_id)) " +
	"AS device_key FROM room_key_envelopes k LEFT JOIN LATERAL (" +
	"SELECT kw.wrap, kw.position FROM room_key_envelope_wraps kw CROSS JOIN own o " +
	"WHERE kw.envelope_id = k.id AND kw.user_id = $1::bigint " +
	"AND (kw.key_id = ''::bytea OR kw.key_id = o.key_id OR kw.key_id = ANY (o.held)) " +
	"ORDER BY kw.key_id IS NOT DISTINCT FROM o.key_id DESC, kw.position LIMIT 1) w ON true " +
	"WHERE a.ok AND k.room_id = $2::bigint " +
	"AND k.epoch >= $3::bigint AND k.id > $4::bigint AND $1::bigint = ANY (k.recipient_user_ids) " +
	"AND (w.wrap IS NOT NULL OR substring(k.envelope FROM 1 FOR 1) = '\\x01'::bytea) " +
	"ORDER BY k.id LIMIT $5::bigint) e ON true ORDER BY e.id"

// $1 the requester, $2 the room, $3 the epoch, $4 the chain's sender, $5 the chain ID (hex).
// One row: whether the request may go out (an encrypted room, the requester a member, the chain
// stored, and, unless the room's history is Full, the sender a member), whether the history is
// Full, then the members to ask, comma-separated, and the device whose chain it is (hex). The
// requester's own account is among them since protocol 55: its other devices may have the chain.
DATABASE_ROOM_KEY_REQUEST_CHECK_SQL ::
	"WITH room AS (SELECT history_visibility = 2 AS is_full FROM rooms " +
	"WHERE id = $2::bigint AND encrypted), " +
	"chain AS (SELECT " + DATABASE_CHAIN_DEVICE_OPEN_SQL + "$2::bigint" +
	DATABASE_CHAIN_DEVICE_SENDER_SQL + "$4::bigint" + DATABASE_CHAIN_DEVICE_EPOCH_SQL +
	"$3::bigint" + DATABASE_CHAIN_DEVICE_CHAIN_SQL + "decode($5::text, 'hex')" +
	DATABASE_CHAIN_DEVICE_CLOSE_SQL + " AS device_key), " +
	"base AS (SELECT EXISTS (SELECT 1 FROM room) " +
	"AND EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $1::bigint) AND (SELECT device_key FROM chain) IS NOT NULL AS ok), " +
	"fh AS (SELECT COALESCE((SELECT is_full FROM room), false) AS yes) " +
	"SELECT ((SELECT ok FROM base) AND ((SELECT yes FROM fh) " +
	"OR EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $4::bigint)))::text, " +
	"(SELECT yes FROM fh)::text, " +
	"CASE WHEN (SELECT ok FROM base) AND (SELECT yes FROM fh) THEN " +
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM room_members " +
	"WHERE room_id = $2::bigint), '') ELSE '' END, " +
	"COALESCE(encode((SELECT device_key FROM chain), 'hex'), '')"

// Protocol 34 (#78): $1 the requester, $2 the envelope's ID, $3 and $4 the requester's device and
// the older keys it holds (DATABASE_READER_*). Takes the device's wraps off that envelope when it
// has any and the envelope is of another device's chain. Protocol 55: the wraps of the account's
// other devices stay, and with the last one the account leaves recipient_user_ids; the row goes when
// it was the only recipient (every forward, and a re-seal answering its request). The other
// recipients keep the envelope, and the device no longer fetches it or counts as holding the chain.
// A wrap from before protocol 49 names no key and is the account key's device's to reject, and so
// is a version 1 envelope, which has no wraps rows. Nothing is taken off for a requester who was
// banned while the reject waited in the queue. Protocol 49: the leaf hashes stay, so the other
// recipients' paths still reach the root. One row: whether it was taken off, whether the row went,
// and the envelope's room, epoch, sender and forwarder (0 for a SenderKey envelope).
DATABASE_REJECT_ROOM_KEY_ENVELOPE_SQL ::
	"WITH " + DATABASE_READER_OPEN_SQL + "$1" + DATABASE_READER_DEVICE_SQL + "$3" +
	DATABASE_READER_HELD_SQL + "$4" + DATABASE_READER_CLOSE_SQL + ", " +
	DATABASE_ROOM_KEY_OWN_SQL + ", " +
	"target AS (SELECT e.id, e.room_id, e.epoch, e.sender_user_id, " +
	"COALESCE(e.forwarder_user_id, 0) AS forwarder_user_id, " +
	"cardinality(e.recipient_user_ids) AS recipients, " +
	"substring(e.envelope FROM 1 FOR 1) = '\\x01'::bytea AS whole FROM room_key_envelopes e " +
	"WHERE e.id = $2::bigint AND " + DATABASE_ACTOR_ACCOUNT_SQL +
	" = ANY (e.recipient_user_ids) AND (e.sender_user_id <> $1::bigint " +
	"OR COALESCE(e.device_key, (SELECT u.public_key FROM users u WHERE u.id = $1::bigint)) " +
	"<> decode($3::text, 'hex')) FOR UPDATE), " +
	"mine AS (SELECT w.key_id, (w.key_id = o.key_id OR w.key_id = ANY (o.held) " +
	"OR (w.key_id = ''::bytea AND o.first)) IS TRUE AS rejected FROM target t " +
	"JOIN room_key_envelope_wraps w ON w.envelope_id = t.id AND w.user_id = $1::bigint " +
	"CROSS JOIN own o), " +
	"fate AS (SELECT t.id, t.recipients, (EXISTS (SELECT 1 FROM mine WHERE rejected) " +
	"OR (t.whole AND o.first)) AS rejected, NOT EXISTS (SELECT 1 FROM mine WHERE NOT rejected) " +
	"AS leaves FROM target t CROSS JOIN own o), " +
	"deleted AS (DELETE FROM room_key_envelopes e USING fate f " +
	"WHERE e.id = f.id AND f.rejected AND f.leaves AND f.recipients = 1 RETURNING e.id), " +
	"narrowed AS (UPDATE room_key_envelopes e " +
	"SET recipient_user_ids = array_remove(e.recipient_user_ids, $1::bigint) FROM fate f " +
	"WHERE e.id = f.id AND f.rejected AND f.leaves AND f.recipients > 1 RETURNING e.id), " +
	"unwrapped AS (DELETE FROM room_key_envelope_wraps w USING fate f " +
	"WHERE w.envelope_id = f.id AND w.user_id = $1::bigint AND f.rejected " +
	"AND NOT (f.leaves AND f.recipients = 1) " +
	"AND w.key_id IN (SELECT key_id FROM mine WHERE rejected) RETURNING 1) " +
	"SELECT COALESCE(f.rejected, false)::text, " +
	"EXISTS (SELECT 1 FROM deleted)::text, COALESCE(t.room_id, 0)::text, " +
	"COALESCE(t.epoch, 0)::text, COALESCE(t.sender_user_id, 0)::text, " +
	"COALESCE(t.forwarder_user_id, 0)::text, (SELECT count(*) FROM unwrapped)::text " +
	"FROM (SELECT 1) AS one LEFT JOIN target t ON true LEFT JOIN fate f ON true"

// The verdict column of a statement with the CTE chain.
databaseGetRoomChainVerdict :: proc(result: pg.Result, column: i32) -> common.RoomChainVerdict {
	word := databaseGetText(result, 0, column)
	defer delete(word)
	switch word {
	case "ok":
		return .Ok
	case "unknown_device":
		return .UnknownDevice
	case "other_device":
		return .OtherDevice
	}
	return .Unknown
}

databaseExecuteRejectRoomKeyEnvelope :: proc(
	conn: pg.Conn,
	request: common.DatabaseRejectRoomKeyEnvelopeRequest,
) -> common.DatabaseQueryResponse {
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	envelopeIDParam := databaseIntParam(request.envelopeId)
	defer delete(envelopeIDParam)
	deviceParam, heldParam := databaseReaderParams(request.reader)
	defer delete(deviceParam)
	defer delete(heldParam)
	params := [?][^]byte {
		transmute([^]byte)userIDParam,
		transmute([^]byte)envelopeIDParam,
		transmute([^]byte)deviceParam,
		transmute([^]byte)heldParam,
	}
	result := databaseExecParams(conn, DATABASE_REJECT_ROOM_KEY_ENVELOPE_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	answer := common.DatabaseRejectRoomKeyEnvelopeResult {
		rejected = databaseGetBool(result, 0, 0),
		deleted  = databaseGetBool(result, 0, 1),
	}
	answer.roomId, _ = databaseGetInt(result, 0, 2)
	answer.epoch, _ = databaseGetInt(result, 0, 3)
	answer.senderId, _ = databaseGetInt(result, 0, 4)
	answer.forwarderId, _ = databaseGetInt(result, 0, 5)
	return databaseSuccess(answer)
}

databaseExecuteStoreRoomKeyEnvelope :: proc(
	conn: pg.Conn,
	request: common.DatabaseStoreRoomKeyEnvelopeRequest,
) -> common.DatabaseQueryResponse {
	request := request
	coreLength := clamp(request.coreLength, 0, len(request.envelope))
	core := request.envelope[:coreLength]
	wraps := request.envelope[coreLength:]
	wrapCount := len(wraps) / common.ENVELOPE_V3_WRAP_SIZE
	if len(core) == 0 ||
	   wrapCount == 0 ||
	   wrapCount > common.SEALED_ENVELOPE_MAX_WRAPS ||
	   len(wraps) != wrapCount * common.ENVELOPE_V3_WRAP_SIZE {
		// The router passes only what checkEnvelopeV3Structure accepted.
		return databaseSuccess(
			common.DatabaseStoreRoomKeyEnvelopeResult{outcome = .WrongRecipients},
		)
	}
	// The accounts come from the wraps themselves, like the keys they name.
	recipientsParam, keyIDsParam := databaseWrapKeyParams(wraps)
	leaves: [common.SEALED_ENVELOPE_MAX_WRAPS * common.ENVELOPE_TREE_HASH_SIZE]u8
	leafHashes := leaves[:wrapCount * common.ENVELOPE_TREE_HASH_SIZE]
	common.envelopeV3LeafHashes(wraps, leafHashes)
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.roomId)
	databaseMessageParamsAddInt(&params, request.senderId)
	databaseMessageParamsAddInt(&params, request.epoch)
	databaseMessageParamsAddHex(&params, request.chainId[:])
	databaseMessageParamsAddOwned(&params, recipientsParam)
	databaseMessageParamsAddHex(&params, core)
	databaseMessageParamsAddInt(&params, max(request.forwarderId, 0))
	databaseMessageParamsAddHex(&params, wraps)
	databaseMessageParamsAddOwned(&params, keyIDsParam)
	databaseMessageParamsAddHex(&params, leafHashes)
	databaseMessageParamsAddHex(&params, request.logHash[:])
	databaseMessageParamsAddHex(&params, request.deviceKey[:])
	databaseMessageParamsAddHex(&params, request.sessionDeviceKey[:])
	databaseMessageParamsAddHex(&params, common.messageSignerBytes(&request.signer))
	result := databaseMessageParamsRun(conn, DATABASE_STORE_ROOM_KEY_ENVELOPE_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	outcome := databaseRoomKeyStoreOutcome(result, request)
	storedID, storedOK := databaseGetInt(result, 0, 6)
	if outcome == .Stored && !storedOK {
		// Last, since a client answers it by sealing again.
		if outdated := databaseGetOutdatedUserIDs(result, 10); len(outdated) > 0 {
			return databaseSuccess(
				common.DatabaseStoreRoomKeyEnvelopeResult {
					outcome = .OutdatedKeys,
					outdatedUserIDs = outdated,
				},
			)
		} else {
			delete(outdated)
		}
		return databaseErrorResponse(strings.clone("room key envelope was not stored"))
	}
	if outcome != .Stored {
		return databaseSuccess(common.DatabaseStoreRoomKeyEnvelopeResult{outcome = outcome})
	}
	answer := common.DatabaseStoreRoomKeyEnvelopeResult {
		outcome = .Stored,
		stored = common.RoomKeyEnvelope {
			id = storedID,
			roomId = request.roomId,
			epoch = request.epoch,
			senderId = request.senderId,
			chainId = request.chainId,
			envelope = slice.clone(core),
			forwarderId = max(request.forwarderId, 0),
			logHash = request.logHash,
			deviceKey = request.deviceKey,
			signer = request.signer,
		},
		wraps = slice.clone(wraps),
		recipients = databaseGetEnvelopeRecipients(result, 9),
	}
	if len(answer.recipients) == 0 {
		failed := databaseSuccess(answer)
		IPC__database_query_response_deinit(failed)
		return databaseErrorResponse(strings.clone("room key envelope wraps were not stored"))
	}
	return databaseSuccess(answer)
}

// Why the statement stored nothing, or Stored when nothing but outdated keys can be the reason.
@(private = "file")
databaseRoomKeyStoreOutcome :: proc(
	result: pg.Result,
	request: common.DatabaseStoreRoomKeyEnvelopeRequest,
) -> common.RoomKeyEnvelopeOutcome {
	logVersion, _ := databaseGetInt(result, 0, 3)
	outsiders, _ := databaseGetInt(result, 0, 5)
	historyVisibility, _ := databaseGetInt(result, 0, 7)
	chain: common.DevicePublicKeyBytes
	known := databaseGetHexBytes(result, 0, 4, chain[:])
	forward := request.forwarderId > 0
	switch {
	case !databaseGetBool(result, 0, 0):
		return .NotMember
	case !databaseGetBool(result, 0, 1):
		return .NotEncrypted
	case !databaseGetBool(result, 0, 2):
		return .NotMember
	case outsiders > 0:
		return .WrongRecipients
	case forward && historyVisibility != int(common.RoomHistoryVisibility.Full):
		return .NotFullHistory
	case request.epoch > logVersion || (!known && (forward || request.epoch != logVersion)):
		return .StaleEpoch
	case !databaseGetBool(result, 0, 13):
		return .StaleEpoch
	}
	switch databaseGetMessageSignerVerdict(result, 0, 11) {
	case .Known:
	case .UnknownList:
		return .UnknownSigner
	case .Refused:
		return .OtherDevice
	}
	switch {
	case !databaseGetBool(result, 0, 12):
		return .UnknownDevice
	case request.deviceKey != (known ? chain : request.sessionDeviceKey):
		return .OtherDevice
	case !databaseGetBool(result, 0, 8):
		return .AlreadyHeld
	}
	return .Stored
}

// The stored wraps' devices from a column in the form of DATABASE_DEVICE_WRAPS_LIST_SQL. Owned.
@(private = "file")
databaseGetEnvelopeRecipients :: proc(
	result: pg.Result,
	column: i32,
) -> [dynamic]common.EnvelopeRecipientDevice {
	text := databaseGetText(result, 0, column)
	defer delete(text)
	recipients := make([dynamic]common.EnvelopeRecipientDevice)
	remaining := text
	for entry in strings.split_iterator(&remaining, ",") {
		device, position, _, ok := databaseParseDeviceWrap(entry)
		if !ok {
			continue
		}
		append(
			&recipients,
			common.EnvelopeRecipientDevice {
				userId = device.userId,
				deviceKey = device.deviceKey,
				position = position,
			},
		)
	}
	return recipients
}

databaseExecuteFetchRoomKeys :: proc(
	conn: pg.Conn,
	request: common.DatabaseFetchRoomKeysRequest,
) -> common.DatabaseQueryResponse {
	limit := common.ROOM_KEYS_FETCH_MAX_ENVELOPES
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	sinceParam := databaseIntParam(request.sinceEpoch)
	defer delete(sinceParam)
	afterParam := databaseIntParam(request.afterId)
	defer delete(afterParam)
	limitParam := databaseIntParam(limit + 1)
	defer delete(limitParam)
	deviceParam, heldParam := databaseReaderParams(request.reader)
	defer delete(deviceParam)
	defer delete(heldParam)
	params := [?][^]byte {
		transmute([^]byte)userIDParam,
		transmute([^]byte)roomIDParam,
		transmute([^]byte)sinceParam,
		transmute([^]byte)afterParam,
		transmute([^]byte)limitParam,
		transmute([^]byte)deviceParam,
		transmute([^]byte)heldParam,
	}
	result := databaseExecParams(conn, DATABASE_FETCH_ROOM_KEYS_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	answer := common.DatabaseFetchRoomKeysResult {
		sinceEpoch = request.sinceEpoch,
		afterId    = request.afterId,
		isMember   = databaseGetBool(result, 0, 0),
	}
	if !answer.isMember {
		return databaseSuccess(answer)
	}
	answer.envelopes = make([dynamic]common.RoomKeyEnvelope, 0, limit)
	// Protocol 53: the newest envelope there is, in any room. Never below what was asked after,
	// although a truncated member log can delete the newest ones.
	answer.upTo = max(databaseGetIntOrZero(result, 0, 10), request.afterId)
	for row in 0 ..< pg.n_tuples(result) {
		if pg.get_is_null(result, row, 1) {
			continue
		}
		envelope := common.RoomKeyEnvelope {
			roomId = request.roomId,
		}
		idOK, epochOK, senderOK, forwarderOK: bool
		envelope.id, idOK = databaseGetInt(result, row, 1)
		if int(row) >= limit {
			answer.hasMore = true
			answer.upTo = databaseGetIntOrZero(result, row - 1, 1)
			break
		}
		envelope.epoch, epochOK = databaseGetInt(result, row, 2)
		envelope.senderId, senderOK = databaseGetInt(result, row, 3)
		chainOK := databaseGetHexBytes(result, row, 4, envelope.chainId[:])
		envelope.envelope = databaseGetOwnedHexBytes(result, row, 5)
		envelope.forwarderId, forwarderOK = databaseGetInt(result, row, 6)
		if !pg.get_is_null(result, row, 7) {
			envelope.wrap = databaseGetOwnedHexBytes(result, row, 7)
			envelope.wrapPosition, envelope.wrapPath = databaseGetWrapPath(result, row, 8)
		}
		// Empty for an envelope from before protocol 55.
		databaseGetHexBytes(result, row, 11, envelope.logHash[:])
		deviceOK := databaseGetHexBytes(result, row, 12, envelope.deviceKey[:])
		envelope.signer = databaseGetMessageSigner(result, row, 13)
		if !idOK ||
		   !epochOK ||
		   !senderOK ||
		   !forwarderOK ||
		   !chainOK ||
		   !deviceOK ||
		   len(envelope.envelope) == 0 {
			common.RoomKeyEnvelope_deinit(&envelope)
			continue
		}
		append(&answer.envelopes, envelope)
	}
	return databaseSuccess(answer)
}

// A version 3 wrap's position and its path (owned) to the root in the core, from the wrap's
// position column at first and the envelope's leaf hashes after it. Zero and nil for a version 2
// wrap, which has neither, and for a damaged row, which the recipient then refuses.
@(private = "file")
databaseGetWrapPath :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
) -> (
	position: u16,
	path: []u8,
) {
	if pg.get_is_null(result, row, first) || pg.get_is_null(result, row, first + 1) {
		return 0, nil
	}
	leaves := databaseGetOwnedHexBytes(result, row, first + 1)
	defer delete(leaves)
	stored, storedOK := databaseGetInt(result, row, first)
	tree: common.EnvelopeTree
	if !storedOK ||
	   !common.EnvelopeTree_build(&tree, leaves) ||
	   stored < 0 ||
	   stored >= tree.count {
		return 0, nil
	}
	buffer: [common.ENVELOPE_V3_PATH_MAX_BYTES]u8
	hashes := common.EnvelopeTree_path(&tree, stored, &buffer)
	path = make([]u8, len(hashes))
	copy(path, hashes)
	return u16(stored), path
}

databaseExecuteRoomKeyRequestCheck :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoomKeyRequestCheckRequest,
) -> common.DatabaseQueryResponse {
	chainID := request.chainId
	requesterParam := databaseIntParam(request.requesterId)
	defer delete(requesterParam)
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	epochParam := databaseIntParam(request.epoch)
	defer delete(epochParam)
	senderParam := databaseIntParam(request.senderId)
	defer delete(senderParam)
	chainHex := common.encodeBytesToHex(chainID[:])
	defer delete(chainHex)
	chainParam, _ := strings.clone_to_cstring(chainHex)
	defer delete(chainParam)
	params := [?][^]byte {
		transmute([^]byte)requesterParam,
		transmute([^]byte)roomIDParam,
		transmute([^]byte)epochParam,
		transmute([^]byte)senderParam,
		transmute([^]byte)chainParam,
	}
	result := databaseExecParams(conn, DATABASE_ROOM_KEY_REQUEST_CHECK_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	answer := common.DatabaseRoomKeyRequestCheckResult {
		allowed     = databaseGetBool(result, 0, 0),
		request     = request,
		fullHistory = databaseGetBool(result, 0, 1),
	}
	if answer.allowed && answer.fullHistory {
		members := databaseGetText(result, 0, 2)
		defer delete(members)
		answer.memberUserIDs = databaseParseIDList(members)
	}
	databaseGetHexBytes(result, 0, 3, answer.chainDeviceKey[:])
	return databaseSuccess(answer)
}
