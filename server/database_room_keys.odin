package server

import "../common"
import "core:strings"
import "pg"

// Sender chains in encrypted rooms (protocol 19, migration 8, e2ee-design.md 6.4): storing and
// fetching SenderKey envelopes, and the check behind a key request. Protocol 20 (migration 9,
// design 6.6): RoomKeyForward envelopes in Full history rooms, stored next to them with their
// forwarder, and key requests that every member of a Full history room is asked. The router
// has already checked an envelope's structure and its signature against the sender's (or
// forwarder's) identity key (router_room_keys.odin); every rule that depends on the room's
// state is one statement here, so a membership or log change between the check and the store
// cannot slip through.
//
// Nothing here allocates from the temporary allocator.

// $1 room, $2 the chain's sender, $3 epoch, $4 chain ID (hex), $5 the wraps' user IDs (an array
// literal, one per wrap), $6 the envelope's core (hex), $7 the forwarder (0 for a SenderKey
// envelope, which $2 sealed), $8 the wraps (hex), one ENVELOPE_V3_WRAP_SIZE (1152) bytes each in
// $5's order, $9 the key IDs they name (an array literal in the same order), $10 the wraps' leaf
// hashes (hex, common.envelopeV3LeafHashes).
//
// Protocol 40 (migration 22, PQ2): the row keeps the signed core, and each wrap goes into
// room_key_envelope_wraps with its recipient in the same statement. Protocol 49 (migration 27,
// forward secrecy design 7.1): with its position, and the row keeps the leaf hashes, from which a
// fetch computes the wrap's path to the root in the core. Nothing is stored while a wrap names no
// current key of its account (DATABASE_OUTDATED_KEYS_*).
//
// A SenderKey envelope is stored only when the room is encrypted, the sender is a member, every
// wrap names a member, and the epoch is the room's log version or, for a re-seal answering a
// key request, an older epoch whose chain is already stored. A RoomKeyForward (protocol 20)
// needs the forwarder to be a member, every wrap a member, the room's history Full, an epoch
// whose chain (sender, chain ID) is already stored, and at least one wrap for a key that does not
// hold the chain yet (the first forward wins; later ones are dropped). A key holds the chain when
// a stored envelope of it has a wrap that names the key and the key is still current, so a wrap
// for a key its account has replaced no longer blocks a forward. A wrap from before protocol 49
// names no key, and for it the times decide (protocol 34, #78): it counts when it was stored no
// earlier than the recipient's current encryption key (user_encryption_keys.updated_at), and
// always for a recipient without a stored key.
//
// A storing account that was banned while the envelope waited in the queue is no member (a ban
// takes it out of the room only where the member log can be changed).
//
// One row: whether the room exists, its flag, the storing account's membership, its log version,
// whether the chain is known, how many wraps name non-members, the stored row's ID, the room's
// history visibility, whether every wrap's key already holds the chain, how many wraps were
// stored, and the accounts whose keys are outdated.
DATABASE_STORE_ROOM_KEY_ENVELOPE_SQL ::
	"WITH room AS (SELECT encrypted, log_version, history_visibility FROM rooms " +
	"WHERE id = $1::bigint), " +
	"member AS (SELECT 1 FROM room_members WHERE room_id = $1::bigint " +
	"AND user_id = " + DATABASE_ACTING_ACCOUNT_OPEN_SQL +
	"CASE WHEN $7::bigint > 0 THEN $7::bigint ELSE $2::bigint END" +
	DATABASE_ACTING_ACCOUNT_CLOSE_SQL + "), " +
	"known AS (SELECT 1 FROM room_key_envelopes WHERE room_id = $1::bigint " +
	"AND sender_user_id = $2::bigint AND epoch = $3::bigint " +
	"AND chain_id = decode($4::text, 'hex') LIMIT 1), " +
	DATABASE_OUTDATED_KEYS_OPEN_SQL + "$5" + DATABASE_OUTDATED_KEYS_MIDDLE_SQL + "$9" +
	DATABASE_OUTDATED_KEYS_CLOSE_SQL + ", " +
	"held AS (SELECT 1 WHERE $7::bigint > 0 AND NOT EXISTS (" +
	"SELECT 1 FROM unnest($5::bigint[], $9::bytea[]) AS n(user_id, key_id) WHERE NOT EXISTS (" +
	"SELECT 1 FROM room_key_envelopes e LEFT JOIN room_key_envelope_wraps w " +
	"ON w.envelope_id = e.id AND w.user_id = n.user_id WHERE e.room_id = $1::bigint " +
	"AND e.sender_user_id = $2::bigint AND e.epoch = $3::bigint " +
	"AND e.chain_id = decode($4::text, 'hex') AND n.user_id = ANY (e.recipient_user_ids) " +
	"AND CASE WHEN w.key_id IS NOT NULL THEN w.key_id = n.key_id " +
	"AND NOT EXISTS (SELECT 1 FROM outdated o WHERE o.user_id = n.user_id) " +
	"ELSE e.created_at >= COALESCE((SELECT max(k.updated_at) FROM user_encryption_keys k " +
	"WHERE k.user_id = n.user_id), '-infinity'::timestamptz) END))), " +
	"outsiders AS (SELECT count(*) AS n FROM unnest($5::bigint[]) AS r(user_id) " +
	"WHERE NOT EXISTS (SELECT 1 FROM room_members rm WHERE rm.room_id = $1::bigint " +
	"AND rm.user_id = r.user_id)), " +
	"ok AS (SELECT 1 FROM room WHERE encrypted AND EXISTS (SELECT 1 FROM member) " +
	"AND (SELECT n FROM outsiders) = 0 AND NOT EXISTS (SELECT 1 FROM outdated) " +
	"AND (($7::bigint = 0 " +
	"AND ($3::bigint = log_version OR ($3::bigint < log_version " +
	"AND EXISTS (SELECT 1 FROM known)))) OR ($7::bigint > 0 AND history_visibility = 2 " +
	"AND $3::bigint <= log_version AND EXISTS (SELECT 1 FROM known) " +
	"AND NOT EXISTS (SELECT 1 FROM held)))), " +
	"stored AS (INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
	"recipient_user_ids, envelope, forwarder_user_id, wrap_hashes) SELECT $1::bigint, " +
	"$3::bigint, $2::bigint, decode($4::text, 'hex'), " +
	"ARRAY(SELECT DISTINCT u.id FROM unnest($5::bigint[]) AS u(id) ORDER BY u.id), " +
	"decode($6::text, 'hex'), NULLIF($7::bigint, 0), decode($10::text, 'hex') " +
	"WHERE EXISTS (SELECT 1 FROM ok) RETURNING id), " +
	"wraps AS (INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap, position) " +
	"SELECT s.id, r.user_id, substring(decode($8::text, 'hex') " +
	"FROM ((r.ord - 1) * 1152 + 1)::int FOR 1152), (r.ord - 1)::smallint FROM stored s, " +
	"unnest($5::bigint[]) WITH ORDINALITY AS r(user_id, ord) RETURNING 1) " +
	"SELECT EXISTS (SELECT 1 FROM room)::text, " +
	"COALESCE((SELECT encrypted FROM room), false)::text, " +
	"EXISTS (SELECT 1 FROM member)::text, " +
	"COALESCE((SELECT log_version FROM room), 0)::text, " +
	"EXISTS (SELECT 1 FROM known)::text, (SELECT n FROM outsiders)::text, s.id::text, " +
	"COALESCE((SELECT history_visibility FROM room), 0)::text, " +
	"EXISTS (SELECT 1 FROM held)::text, (SELECT count(*) FROM wraps)::text, " +
	DATABASE_OUTDATED_KEYS_LIST_SQL +
	" FROM (SELECT 1) AS one LEFT JOIN stored s ON true"

// $1 the requester, $2 the room, $3 sinceEpoch, $4 afterId, $5 the page size plus one. Members
// only; only envelopes with a wrap for the requester, forwards (protocol 20) included with
// their forwarder (0 for a SenderKey envelope), and (protocol 40) the requester's own wrap of a
// version 2 or 3 envelope, NULL for a version 1 row; for version 3 also the wrap's position and
// the row's leaf hashes. One row per wrap for the requester (one per account today), and one with
// NULL envelope columns when there is nothing to send.
DATABASE_FETCH_ROOM_KEYS_SQL ::
	"WITH allowed AS (SELECT EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $1::bigint) AS ok) " +
	"SELECT a.ok::text, e.id::text, e.epoch::text, e.sender_user_id::text, " +
	"encode(e.chain_id, 'hex'), encode(e.envelope, 'hex'), " +
	"COALESCE(e.forwarder_user_id, 0)::text, encode(w.wrap, 'hex'), w.position::text, " +
	"encode(e.wrap_hashes, 'hex'), " +
	"COALESCE((SELECT max(id) FROM room_key_envelopes), 0)::text FROM allowed a " +
	"LEFT JOIN LATERAL (SELECT id, epoch, sender_user_id, chain_id, envelope, " +
	"forwarder_user_id, wrap_hashes FROM room_key_envelopes WHERE a.ok AND room_id = $2::bigint " +
	"AND epoch >= $3::bigint AND id > $4::bigint AND $1::bigint = ANY (recipient_user_ids) " +
	"ORDER BY id LIMIT $5::bigint) e ON true " +
	"LEFT JOIN room_key_envelope_wraps w ON w.envelope_id = e.id AND w.user_id = $1::bigint " +
	"ORDER BY e.id, w.position"

// $1 the requester, $2 the room, $3 the epoch, $4 the chain's sender, $5 the chain ID (hex).
// One row: whether the request may go out (an encrypted room, the requester a member, the chain
// stored, and, unless the room's history is Full, the sender a member), whether the history is
// Full, and then the members to ask: every member but the requester, comma-separated.
DATABASE_ROOM_KEY_REQUEST_CHECK_SQL ::
	"WITH room AS (SELECT history_visibility = 2 AS is_full FROM rooms " +
	"WHERE id = $2::bigint AND encrypted), " +
	"base AS (SELECT EXISTS (SELECT 1 FROM room) " +
	"AND EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $1::bigint) " +
	"AND EXISTS (SELECT 1 FROM room_key_envelopes WHERE room_id = $2::bigint " +
	"AND sender_user_id = $4::bigint AND epoch = $3::bigint " +
	"AND chain_id = decode($5::text, 'hex')) AS ok), " +
	"fh AS (SELECT COALESCE((SELECT is_full FROM room), false) AS yes) " +
	"SELECT ((SELECT ok FROM base) AND ((SELECT yes FROM fh) " +
	"OR EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $4::bigint)))::text, " +
	"(SELECT yes FROM fh)::text, " +
	"CASE WHEN (SELECT ok FROM base) AND (SELECT yes FROM fh) THEN " +
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM room_members " +
	"WHERE room_id = $2::bigint AND user_id <> $1::bigint), '') ELSE '' END"

// Protocol 34 (#78): $1 the requester, $2 the envelope's ID. Takes the requester off the wraps
// of that envelope when it has one for the requester and is of a chain someone else sent: the
// row is deleted when the requester was its only recipient (every forward, and a re-seal
// answering its request), otherwise only its user ID leaves recipient_user_ids, so the other
// recipients keep the envelope and the requester no longer fetches it or counts as holding the
// chain. Protocol 40 (migration 22): its wrap row goes with it (with the row, by the cascade).
// Nothing is taken off for a requester who was banned while the reject waited in the queue.
// Protocol 49: the leaf hashes stay, so the other recipients' paths still reach the root. One
// row: whether it was taken off, whether the row went, and the envelope's room, epoch, sender and
// forwarder (0 for a SenderKey envelope).
DATABASE_REJECT_ROOM_KEY_ENVELOPE_SQL ::
	"WITH target AS (SELECT id, room_id, epoch, sender_user_id, " +
	"COALESCE(forwarder_user_id, 0) AS forwarder_user_id, " +
	"cardinality(recipient_user_ids) AS recipients FROM room_key_envelopes " +
	"WHERE id = $2::bigint AND " + DATABASE_ACTOR_ACCOUNT_SQL +
	" = ANY (recipient_user_ids) " +
	"AND sender_user_id <> $1::bigint FOR UPDATE), " +
	"deleted AS (DELETE FROM room_key_envelopes e USING target t " +
	"WHERE e.id = t.id AND t.recipients = 1 RETURNING e.id), " +
	"narrowed AS (UPDATE room_key_envelopes e " +
	"SET recipient_user_ids = array_remove(e.recipient_user_ids, $1::bigint) FROM target t " +
	"WHERE e.id = t.id AND t.recipients > 1 RETURNING e.id), " +
	"unwrapped AS (DELETE FROM room_key_envelope_wraps w USING target t " +
	"WHERE w.envelope_id = t.id AND w.user_id = $1::bigint AND t.recipients > 1 " +
	"RETURNING 1) " +
	"SELECT (EXISTS (SELECT 1 FROM deleted) OR EXISTS (SELECT 1 FROM narrowed))::text, " +
	"EXISTS (SELECT 1 FROM deleted)::text, COALESCE(t.room_id, 0)::text, " +
	"COALESCE(t.epoch, 0)::text, COALESCE(t.sender_user_id, 0)::text, " +
	"COALESCE(t.forwarder_user_id, 0)::text, (SELECT count(*) FROM unwrapped)::text " +
	"FROM (SELECT 1) AS one LEFT JOIN target t ON true"

databaseExecuteRejectRoomKeyEnvelope :: proc(
	conn: pg.Conn,
	request: common.DatabaseRejectRoomKeyEnvelopeRequest,
) -> common.DatabaseQueryResponse {
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	envelopeIDParam := databaseIntParam(request.envelopeId)
	defer delete(envelopeIDParam)
	params := [?][^]byte{transmute([^]byte)userIDParam, transmute([^]byte)envelopeIDParam}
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
	chainID := request.chainId
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	senderIDParam := databaseIntParam(request.senderId)
	defer delete(senderIDParam)
	epochParam := databaseIntParam(request.epoch)
	defer delete(epochParam)
	chainHex := common.encodeBytesToHex(chainID[:])
	defer delete(chainHex)
	chainParam, _ := strings.clone_to_cstring(chainHex)
	defer delete(chainParam)
	coreLength := clamp(request.coreLength, 0, len(request.envelope))
	core := request.envelope[:coreLength]
	wraps := request.envelope[coreLength:]
	wrapCount := len(wraps) / common.ENVELOPE_V3_WRAP_SIZE
	if len(core) == 0 ||
	   wrapCount == 0 ||
	   wrapCount > common.SEALED_ENVELOPE_MAX_WRAPS ||
	   len(wraps) != wrapCount * common.ENVELOPE_V3_WRAP_SIZE ||
	   len(request.recipientUserIDs) != wrapCount {
		// The router passes only what checkEnvelopeV3Structure accepted.
		return databaseSuccess(
			common.DatabaseStoreRoomKeyEnvelopeResult{outcome = .WrongRecipients},
		)
	}
	// The accounts come from the wraps themselves, like the keys they name.
	recipientsParam, keyIDsParam := databaseWrapKeyParams(wraps)
	defer delete(recipientsParam)
	defer delete(keyIDsParam)
	leaves: [common.SEALED_ENVELOPE_MAX_WRAPS * common.ENVELOPE_TREE_HASH_SIZE]u8
	leafHashes := leaves[:wrapCount * common.ENVELOPE_TREE_HASH_SIZE]
	common.envelopeV3LeafHashes(wraps, leafHashes)
	leafHashesHex := common.encodeBytesToHex(leafHashes)
	defer delete(leafHashesHex)
	leafHashesParam, _ := strings.clone_to_cstring(leafHashesHex)
	defer delete(leafHashesParam)
	envelopeHex := common.encodeBytesToHex(core)
	defer delete(envelopeHex)
	envelopeParam, _ := strings.clone_to_cstring(envelopeHex)
	defer delete(envelopeParam)
	forwarderParam := databaseIntParam(max(request.forwarderId, 0))
	defer delete(forwarderParam)
	wrapsHex := common.encodeBytesToHex(wraps)
	defer delete(wrapsHex)
	wrapsParam, _ := strings.clone_to_cstring(wrapsHex)
	defer delete(wrapsParam)
	params := [?][^]byte {
		transmute([^]byte)roomIDParam,
		transmute([^]byte)senderIDParam,
		transmute([^]byte)epochParam,
		transmute([^]byte)chainParam,
		transmute([^]byte)recipientsParam,
		transmute([^]byte)envelopeParam,
		transmute([^]byte)forwarderParam,
		transmute([^]byte)wrapsParam,
		transmute([^]byte)keyIDsParam,
		transmute([^]byte)leafHashesParam,
	}
	result := databaseExecParams(conn, DATABASE_STORE_ROOM_KEY_ENVELOPE_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	outcome := common.RoomKeyEnvelopeOutcome.Stored
	logVersion, _ := databaseGetInt(result, 0, 3)
	outsiders, _ := databaseGetInt(result, 0, 5)
	historyVisibility, _ := databaseGetInt(result, 0, 7)
	known := databaseGetBool(result, 0, 4)
	forward := request.forwarderId > 0
	switch {
	case !databaseGetBool(result, 0, 0):
		outcome = .NotMember
	case !databaseGetBool(result, 0, 1):
		outcome = .NotEncrypted
	case !databaseGetBool(result, 0, 2):
		outcome = .NotMember
	case outsiders > 0:
		outcome = .WrongRecipients
	case forward && historyVisibility != int(common.RoomHistoryVisibility.Full):
		outcome = .NotFullHistory
	case forward && (!known || request.epoch > logVersion):
		outcome = .StaleEpoch
	case forward && databaseGetBool(result, 0, 8):
		outcome = .AlreadyHeld
	case request.epoch != logVersion && !known:
		outcome = .StaleEpoch
	case request.epoch > logVersion:
		outcome = .StaleEpoch
	}
	if outcome == .Stored {
		// Last, since a client answers it by sealing again.
		outdated := databaseGetOutdatedUserIDs(result, 10)
		if len(outdated) > 0 {
			return databaseSuccess(
				common.DatabaseStoreRoomKeyEnvelopeResult {
					outcome = .OutdatedKeys,
					outdatedUserIDs = outdated,
				},
			)
		}
		delete(outdated)
	}
	storedID, storedOK := databaseGetInt(result, 0, 6)
	if outcome != .Stored || !storedOK {
		if outcome == .Stored {
			outcome = .StaleEpoch
		}
		return databaseSuccess(common.DatabaseStoreRoomKeyEnvelopeResult{outcome = outcome})
	}
	storedWraps, _ := databaseGetInt(result, 0, 9)
	if storedWraps != wrapCount {
		return databaseErrorResponse(strings.clone("room key envelope wraps were not stored"))
	}
	envelope := make([]u8, len(core))
	copy(envelope, core)
	wrapsCopy := make([]u8, len(wraps))
	copy(wrapsCopy, wraps)
	recipients := make([dynamic]int, 0, len(request.recipientUserIDs))
	append(&recipients, ..request.recipientUserIDs[:])
	return databaseSuccess(
		common.DatabaseStoreRoomKeyEnvelopeResult {
			outcome = .Stored,
			stored = common.RoomKeyEnvelope {
				id = storedID,
				roomId = request.roomId,
				epoch = request.epoch,
				senderId = request.senderId,
				chainId = request.chainId,
				envelope = envelope,
				forwarderId = max(request.forwarderId, 0),
			},
			recipientUserIDs = recipients,
			wraps = wrapsCopy,
		},
	)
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
	params := [?][^]byte {
		transmute([^]byte)userIDParam,
		transmute([^]byte)roomIDParam,
		transmute([^]byte)sinceParam,
		transmute([^]byte)afterParam,
		transmute([^]byte)limitParam,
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
	envelopes := 0
	lastID := 0
	for row in 0 ..< pg.n_tuples(result) {
		if pg.get_is_null(result, row, 1) {
			continue
		}
		envelope := common.RoomKeyEnvelope {
			roomId = request.roomId,
		}
		idOK, epochOK, senderOK, forwarderOK: bool
		envelope.id, idOK = databaseGetInt(result, row, 1)
		// The page counts envelopes, so all of one's rows are in the same page.
		previousID := lastID
		if envelopes == 0 || envelope.id != lastID {
			envelopes += 1
			lastID = envelope.id
		}
		if envelopes > limit {
			answer.hasMore = true
			answer.upTo = previousID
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
		if !idOK ||
		   !epochOK ||
		   !senderOK ||
		   !forwarderOK ||
		   !chainOK ||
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
	return databaseSuccess(answer)
}
