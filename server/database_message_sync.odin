package server

import "../common"
import "core:fmt"
import "core:strings"
import "pg"

// Message sync (protocol 53, #85, migration 31, docs/plan/2026-12-24-forward-secrecy.md section 6).
//
// What a sync hands out are items: the messages of encrypted rooms and the encrypted direct
// messages, each of their edits, and the tombstones of both (a direct tombstone no longer says
// whether its message was encrypted, so it counts). An item is known by its change_id.
//
// - The order. A number is given under an advisory lock that is held until the commit
//   (haychat_next_message_change), so whoever sees a number sees every smaller one too, also when
//   an operator's SQL writes at the same time. The newest number is asked for in a statement of its
//   own, before the one that reads (databaseNewestMessageChange): that one's snapshot then has
//   everything up to it. Never the other way round, and never in one statement: a client would
//   step over what was committed in between.
// - Who may know. Every number that is told to somebody is one of an item they may read: in a From
//   join room only items of messages from after they joined, and an edit or a delete of an older
//   message does not exist for them, not even as "something changed". upTo is the exception: it is
//   the counter of the whole server, as message IDs are.
// - Both direct requests know exactly the conversations of the history
//   (DATABASE_DIRECT_PEER_KNOWN_*), so whatever ServerChangedDirects names can be fetched. If one
//   of them became narrower, a client could never finish.

DATABASE_NEWEST_MESSAGE_CHANGE_SQL :: "SELECT haychat_newest_message_change()::text"

// The newest item of encrypted room r that its member rm may read; 0 for none. For any statement
// with those two aliases. joined_change_id is below everything a From join member may see, so the
// search ends there and not at the beginning of the room.
DATABASE_MEMBER_LAST_CHANGE_SQL ::
	DATABASE_MEMBER_CHANGE_OPEN_SQL +
	DATABASE_MEMBER_CHANGE_MIDDLE_SQL +
	DATABASE_MEMBER_CHANGE_CLOSE_SQL

// The same for the newest item before a number, also when newer ones are there: OPEN +
// "AND lc_m.change_id < <the number> " + MIDDLE + "AND lc_e.change_id < <the number> " + CLOSE.
DATABASE_MEMBER_CHANGE_OPEN_SQL ::
	"COALESCE((SELECT max(lc.change_id) FROM (" +
	"(SELECT lc_m.change_id FROM chat_messages lc_m WHERE lc_m.room_id = r.id " +
	"AND lc_m.change_id > rm.joined_change_id " +
	"AND (r.history_visibility <> 1 OR lc_m.created_at > rm.joined_at) "
DATABASE_MEMBER_CHANGE_MIDDLE_SQL ::
	"ORDER BY lc_m.change_id DESC LIMIT 1) UNION ALL " +
	"(SELECT lc_e.change_id FROM chat_message_edits lc_e " +
	"JOIN chat_messages lc_o ON lc_o.id = lc_e.message_id WHERE lc_e.room_id = r.id " +
	"AND lc_e.change_id > rm.joined_change_id " +
	"AND (r.history_visibility <> 1 OR lc_o.created_at > rm.joined_at) "
DATABASE_MEMBER_CHANGE_CLOSE_SQL :: "ORDER BY lc_e.change_id DESC LIMIT 1)) lc), 0)"

// RoomSummary.lastChangeId, with the same two aliases.
DATABASE_ROOM_LAST_CHANGE_SQL ::
	"(CASE WHEN r.encrypted THEN " + DATABASE_MEMBER_LAST_CHANGE_SQL + " ELSE 0 END)"

// MessageChange.previousId for every member of a room, for the statements that store a message, an
// edit or a delete: OPEN + the room's ID + CLOSE is the CTE previous(user_id, change_id), with 0
// for an unencrypted room. The snapshot is from before the change, which is what makes it the
// previous one. The room's newest item is looked up once; only a member who may not read that one
// needs a search of its own.
DATABASE_PREVIOUS_CHANGES_OPEN_SQL ::
	"newest AS MATERIALIZED (SELECT n.change_id, n.created_at FROM rooms r CROSS JOIN LATERAL (" +
	"(SELECT m.change_id, m.created_at FROM chat_messages m WHERE m.room_id = r.id " +
	"ORDER BY m.change_id DESC LIMIT 1) UNION ALL " +
	"(SELECT e.change_id, o.created_at FROM chat_message_edits e " +
	"JOIN chat_messages o ON o.id = e.message_id WHERE e.room_id = r.id " +
	"ORDER BY e.change_id DESC LIMIT 1) ORDER BY change_id DESC LIMIT 1) n " +
	"WHERE r.encrypted AND r.id = "
DATABASE_PREVIOUS_CHANGES_CLOSE_SQL ::
	"), previous AS (SELECT rm.user_id, COALESCE((SELECT CASE " +
	"WHEN r.history_visibility <> 1 OR n.created_at > rm.joined_at THEN n.change_id " +
	"ELSE " + DATABASE_MEMBER_LAST_CHANGE_SQL + " END FROM newest n), 0) AS change_id " +
	"FROM room_members rm JOIN rooms r ON r.id = rm.room_id WHERE rm.room_id = "
DATABASE_PREVIOUS_CHANGES_END_SQL :: ")"

// The newest item of the direct conversation between two accounts, 0 for none: OPEN + one + MIDDLE
// + the other + CLOSE, both account ID expressions, which may name outer aliases; its own start
// with dc_. Four short looks into direct_messages_by_pair_and_change and
// direct_message_edits_by_pair_and_change, whose conditions it repeats.
DATABASE_DIRECT_LAST_CHANGE_OPEN_SQL :: "(SELECT COALESCE(max(dc.change_id), 0) FROM (SELECT "
DATABASE_DIRECT_LAST_CHANGE_MIDDLE_SQL :: "::bigint AS a, "
DATABASE_DIRECT_LAST_CHANGE_CLOSE_SQL ::
	"::bigint AS b, 9223372036854775807 AS below" + DATABASE_DIRECT_CHANGE_LOOKS_SQL

// The newest item of the same conversation before a number, also when newer ones are there: OPEN +
// one + MIDDLE + the other + BEFORE + the number + BEFORE_CLOSE.
DATABASE_DIRECT_CHANGE_BEFORE_SQL :: "::bigint AS b, "
DATABASE_DIRECT_CHANGE_BEFORE_CLOSE_SQL :: "::bigint AS below" + DATABASE_DIRECT_CHANGE_LOOKS_SQL

@(private = "file")
DATABASE_DIRECT_CHANGE_LOOKS_SQL ::
	") dc_ids CROSS JOIN LATERAL (" +
	"(SELECT dc_m.change_id FROM direct_messages dc_m WHERE dc_m.sender_user_id = dc_ids.a " +
	"AND dc_m.recipient_user_id = dc_ids.b " +
	"AND (dc_m.envelope IS NOT NULL OR dc_m.deleted_at IS NOT NULL) " +
	"AND dc_m.change_id < dc_ids.below " +
	"ORDER BY dc_m.change_id DESC LIMIT 1) UNION ALL " +
	"(SELECT dc_m.change_id FROM direct_messages dc_m WHERE dc_m.sender_user_id = dc_ids.b " +
	"AND dc_m.recipient_user_id = dc_ids.a " +
	"AND (dc_m.envelope IS NOT NULL OR dc_m.deleted_at IS NOT NULL) " +
	"AND dc_m.change_id < dc_ids.below " +
	"ORDER BY dc_m.change_id DESC LIMIT 1) UNION ALL " +
	"(SELECT dc_e.change_id FROM direct_message_edits dc_e WHERE dc_e.sender_user_id = dc_ids.a " +
	"AND dc_e.recipient_user_id = dc_ids.b AND dc_e.envelope IS NOT NULL " +
	"AND dc_e.change_id < dc_ids.below ORDER BY dc_e.change_id DESC LIMIT 1) UNION ALL " +
	"(SELECT dc_e.change_id FROM direct_message_edits dc_e WHERE dc_e.sender_user_id = dc_ids.b " +
	"AND dc_e.recipient_user_id = dc_ids.a AND dc_e.envelope IS NOT NULL " +
	"AND dc_e.change_id < dc_ids.below ORDER BY dc_e.change_id DESC LIMIT 1)) dc)"

// The columns of one item, from a message m and an edit e: change number, common.SyncedItemKind,
// the message's ID, sender, client message ID and time, a tombstone's time and signature, an
// edit's ID, client message ID and time, and who signed the item: the message, the edit or the
// delete. The sealed bytes of the message or edit follow them: a direct message's through
// DATABASE_DIRECT_SEALED_*, once for a message and once for an edit, whose wraps are in tables of
// their own.
@(private = "file")
DATABASE_SYNC_MESSAGE_COLUMNS_SQL ::
	"m.change_id, CASE WHEN m.deleted_at IS NULL THEN 1 ELSE 3 END AS kind, m.id, " +
	"m.sender_user_id, m.client_message_id, m.created_at, " +
	"CASE WHEN m.deleted_at IS NULL THEN m.signer ELSE m.delete_signer END AS signer"
@(private = "file")
DATABASE_SYNC_TOMBSTONE_COLUMNS_SQL ::
	", m.deleted_at, m.delete_signature, NULL::bigint AS edit_id, " +
	"NULL::bytea AS edit_message_id, NULL::timestamptz AS edited_at"
@(private = "file")
DATABASE_SYNC_EDIT_COLUMNS_SQL ::
	"e.change_id, 2 AS kind, m.id, m.sender_user_id, m.client_message_id, m.created_at, e.signer"
@(private = "file")
DATABASE_SYNC_EDITED_COLUMNS_SQL ::
	", NULL::timestamptz AS deleted_at, NULL::bytea AS delete_signature, e.id AS edit_id, " +
	"e.client_message_id AS edit_message_id, e.created_at AS edited_at"
@(private = "file")
DATABASE_SYNC_ANSWER_COLUMNS_SQL ::
	"COALESCE((SELECT encode(history_id, 'hex') FROM server_settings WHERE id = 1), ''), " +
	"p.ok::text, i.change_id::text, i.kind::text, i.id::text, i.sender_user_id::text, " +
	"COALESCE(encode(i.client_message_id, 'hex'), ''), i.created_at::text, " +
	"COALESCE(i.deleted_at::text, ''), " +
	"COALESCE(encode(i.delete_signature, 'hex'), ''), COALESCE(i.edit_id, 0)::text, " +
	"COALESCE(encode(i.edit_message_id, 'hex'), ''), COALESCE(i.edited_at::text, ''), " +
	"COALESCE(encode(i.signer, 'hex'), ''), "

// One page of room $2 for $1: what is above $3, at most $4 items (one more than the page, to see
// whether there is more), ascending. The first two columns are on every row: the history's name
// and whether $1 is a member of an encrypted room $2; the rest is NULL without an item. The From
// join cut is the history page's (DATABASE_HISTORY_SINCE_*), and an edit is behind it with its
// message. The room is a parameter and the rest of the place are single values, not a join: only
// so PostgreSQL reads the two indexes in their order and stops after the page.
@(private = "file")
DATABASE_SYNC_ROOM_PLACE_SQL ::
	"(SELECT EXISTS (SELECT 1 FROM place)) AND ((SELECT since FROM place) IS NULL " +
	"OR m.created_at > (SELECT since FROM place)) "
DATABASE_SYNC_ROOM_SQL ::
	"WITH place AS MATERIALIZED (" +
	"SELECT GREATEST(rm.joined_change_id, $3::bigint) AS after, " +
	DATABASE_HISTORY_SINCE_OPEN_SQL + "r.id" + DATABASE_HISTORY_SINCE_MIDDLE_SQL + "rm.user_id" +
	DATABASE_HISTORY_SINCE_CLOSE_SQL + " AS since FROM room_members rm " +
	"JOIN rooms r ON r.id = rm.room_id " +
	"WHERE rm.user_id = $1::bigint AND rm.room_id = $2::bigint AND r.encrypted) " +
	"SELECT " + DATABASE_SYNC_ANSWER_COLUMNS_SQL + "COALESCE(encode(i.sealed, 'hex'), '')" +
	" FROM (SELECT EXISTS (SELECT 1 FROM place) AS ok) p LEFT JOIN LATERAL (SELECT * FROM (" +
	"(SELECT " + DATABASE_SYNC_MESSAGE_COLUMNS_SQL + ", m.sealed" +
	DATABASE_SYNC_TOMBSTONE_COLUMNS_SQL + " FROM chat_messages m WHERE m.room_id = $2::bigint " +
	"AND m.change_id > (SELECT after FROM place) AND " + DATABASE_SYNC_ROOM_PLACE_SQL +
	"ORDER BY m.change_id LIMIT $4::bigint) UNION ALL " +
	"(SELECT " + DATABASE_SYNC_EDIT_COLUMNS_SQL + ", e.sealed" + DATABASE_SYNC_EDITED_COLUMNS_SQL +
	" FROM chat_message_edits e JOIN chat_messages m ON m.id = e.message_id " +
	"WHERE e.room_id = $2::bigint AND e.change_id > (SELECT after FROM place) AND " +
	DATABASE_SYNC_ROOM_PLACE_SQL +
	"ORDER BY e.change_id LIMIT $4::bigint)) both_kinds ORDER BY change_id LIMIT $4::bigint) i " +
	"ON true ORDER BY i.change_id"

// One direction of a direct conversation, for DATABASE_SYNC_DIRECT_SQL: messages and edits that
// FROM sent to TO.
@(private = "file")
DATABASE_SYNC_DIRECT_MESSAGES_SQL ::
	"(SELECT " + DATABASE_SYNC_MESSAGE_COLUMNS_SQL + ", m.envelope AS sealed, m.wrap_hashes" +
	DATABASE_SYNC_TOMBSTONE_COLUMNS_SQL + " FROM direct_messages m WHERE p.ok " +
	"AND (m.envelope IS NOT NULL OR m.deleted_at IS NOT NULL) AND m.change_id > $3::bigint " +
	"AND m.sender_user_id = "
@(private = "file")
DATABASE_SYNC_DIRECT_EDITS_SQL ::
	"(SELECT " + DATABASE_SYNC_EDIT_COLUMNS_SQL + ", e.envelope AS sealed, e.wrap_hashes" +
	DATABASE_SYNC_EDITED_COLUMNS_SQL + " FROM direct_message_edits e " +
	"JOIN direct_messages m ON m.id = e.message_id WHERE p.ok AND e.envelope IS NOT NULL " +
	"AND e.change_id > $3::bigint AND e.sender_user_id = "

// The same page of the direct conversation between $1 and $2, for the device with the key $5 that
// says it holds the older keys $6 (DATABASE_READER_*).
DATABASE_SYNC_DIRECT_SQL ::
	"WITH " + DATABASE_READER_OPEN_SQL + "$1" + DATABASE_READER_DEVICE_SQL + "$5" +
	DATABASE_READER_HELD_SQL + "$6" + DATABASE_READER_CLOSE_SQL + " " +
	"SELECT " + DATABASE_SYNC_ANSWER_COLUMNS_SQL + DATABASE_DIRECT_SEALED_OPEN_SQL +
	"CASE WHEN i.kind = 1 THEN i.sealed END" + DATABASE_DIRECT_SEALED_HASHES_SQL +
	"i.wrap_hashes" + DATABASE_DIRECT_SEALED_MESSAGE_SQL + "CASE WHEN i.kind = 1 THEN i.id END" +
	DATABASE_DIRECT_SEALED_CLOSE_SQL + ", " + DATABASE_DIRECT_SEALED_OPEN_SQL +
	"CASE WHEN i.kind = 2 THEN i.sealed END" + DATABASE_DIRECT_SEALED_HASHES_SQL +
	"i.wrap_hashes" + DATABASE_DIRECT_SEALED_EDIT_SQL + "i.edit_id" +
	DATABASE_DIRECT_SEALED_CLOSE_SQL + " FROM (SELECT (EXISTS (SELECT 1 FROM users " +
	"WHERE id = $2::bigint AND id <> $1::bigint) AND " + DATABASE_DIRECT_PEER_KNOWN_OPEN_SQL +
	"$1" + DATABASE_DIRECT_PEER_KNOWN_MIDDLE_SQL + "$2" + DATABASE_DIRECT_PEER_KNOWN_CLOSE_SQL +
	") AS ok) p LEFT JOIN LATERAL (SELECT * FROM (" +
	DATABASE_SYNC_DIRECT_MESSAGES_SQL + "$1::bigint AND m.recipient_user_id = $2::bigint " +
	"ORDER BY m.change_id LIMIT $4::bigint) UNION ALL " +
	DATABASE_SYNC_DIRECT_MESSAGES_SQL + "$2::bigint AND m.recipient_user_id = $1::bigint " +
	"ORDER BY m.change_id LIMIT $4::bigint) UNION ALL " +
	DATABASE_SYNC_DIRECT_EDITS_SQL + "$1::bigint AND e.recipient_user_id = $2::bigint " +
	"ORDER BY e.change_id LIMIT $4::bigint) UNION ALL " +
	DATABASE_SYNC_DIRECT_EDITS_SQL + "$2::bigint AND e.recipient_user_id = $1::bigint " +
	"ORDER BY e.change_id LIMIT $4::bigint)) both_sides ORDER BY change_id LIMIT $4::bigint) i " +
	"ON true ORDER BY i.change_id"

// The direct conversations of $1 with an item above $2, ascending by their newest item, at most $3
// (one more than the page). It looks up the peers one after the other in the two indexes by pair,
// and each one's newest item: the cost is that of the conversations, not of the messages, also for
// a client that asks from 0. The first column is on every row: the history's name.
DATABASE_CHANGED_DIRECTS_SQL ::
	"WITH RECURSIVE sent(peer) AS ((SELECT recipient_user_id FROM direct_messages " +
	"WHERE sender_user_id = $1::bigint ORDER BY recipient_user_id LIMIT 1) UNION ALL " +
	"SELECT (SELECT d.recipient_user_id FROM direct_messages d " +
	"WHERE d.sender_user_id = $1::bigint AND d.recipient_user_id > s.peer " +
	"ORDER BY d.recipient_user_id LIMIT 1) FROM sent s WHERE s.peer IS NOT NULL), " +
	"received(peer) AS ((SELECT sender_user_id FROM direct_messages " +
	"WHERE recipient_user_id = $1::bigint ORDER BY sender_user_id LIMIT 1) UNION ALL " +
	"SELECT (SELECT d.sender_user_id FROM direct_messages d " +
	"WHERE d.recipient_user_id = $1::bigint AND d.sender_user_id > s.peer " +
	"ORDER BY d.sender_user_id LIMIT 1) FROM received s WHERE s.peer IS NOT NULL), " +
	"peers AS (SELECT peer FROM sent WHERE peer IS NOT NULL " +
	"UNION SELECT peer FROM received WHERE peer IS NOT NULL), " +
	"changed AS (SELECT peer, " + DATABASE_DIRECT_LAST_CHANGE_OPEN_SQL + "$1" +
	DATABASE_DIRECT_LAST_CHANGE_MIDDLE_SQL + "peer" + DATABASE_DIRECT_LAST_CHANGE_CLOSE_SQL +
	" AS change_id FROM peers) " +
	"SELECT COALESCE((SELECT encode(history_id, 'hex') FROM server_settings WHERE id = 1), ''), " +
	"c.peer::text, c.change_id::text FROM (SELECT 1) one LEFT JOIN LATERAL (" +
	"SELECT peer, change_id FROM changed WHERE change_id > $2::bigint " +
	"ORDER BY change_id LIMIT $3::bigint) c ON true ORDER BY c.change_id"

// The marks of device $2 (its key as hex) of account $1, for history $3: $4 the rooms with $5
// their change numbers and $6 their envelope IDs, $7 the direct peers with $8 their change numbers
// (all bigint arrays, no conversation twice). Nothing is stored for another history, an unknown or
// removed device, or a banned account, and no mark above the newest number, of a room that is not
// encrypted or that the account is not in, or of an account without a conversation. An envelope ID
// above the newest envelope there is becomes that one's. It is no reason to ignore the mark: a
// truncated member log can delete the newest envelopes, which the device had. A mark replaces the
// one before, also when it is lower (common.SyncMark). One that says what is stored already writes
// nothing, so updated_at is when the mark last changed, not when the device was last heard of. One
// row: how many were written.
DATABASE_STORE_SYNC_MARKS_SQL ::
	"WITH device AS (SELECT d.id, d.user_id FROM user_devices d " +
	"WHERE d.user_id = " + DATABASE_ACTOR_ACCOUNT_SQL +
	" AND d.device_key = decode($2::text, 'hex') AND d.removed_at = 0 " +
	"AND EXISTS (SELECT 1 FROM server_settings WHERE history_id = decode($3::text, 'hex'))), " +
	"newest AS (SELECT CASE WHEN is_called THEN last_value ELSE 0 END AS change_id " +
	"FROM message_changes), " +
	"newest_envelope AS (SELECT COALESCE(max(id), 0) AS id FROM room_key_envelopes), " +
	"rooms_stored AS (INSERT INTO room_sync_marks AS k (device_id, room_id, change_id, " +
	"envelope_id) SELECT d.id, a.room_id, a.change_id, " +
	"LEAST(a.envelope_id, (SELECT id FROM newest_envelope)) FROM device d CROSS JOIN " +
	"unnest($4::bigint[], $5::bigint[], $6::bigint[]) AS a(room_id, change_id, envelope_id) " +
	"JOIN room_members rm ON rm.room_id = a.room_id AND rm.user_id = d.user_id " +
	"JOIN rooms r ON r.id = a.room_id AND r.encrypted " +
	"JOIN newest n ON a.change_id <= n.change_id " +
	"ON CONFLICT (device_id, room_id) DO UPDATE SET change_id = EXCLUDED.change_id, " +
	"envelope_id = EXCLUDED.envelope_id, updated_at = now() " +
	"WHERE (k.change_id, k.envelope_id) <> (EXCLUDED.change_id, EXCLUDED.envelope_id) " +
	"RETURNING 1), " +
	"directs_stored AS (INSERT INTO direct_sync_marks AS k (device_id, peer_user_id, change_id) " +
	"SELECT d.id, a.peer_user_id, a.change_id FROM device d CROSS JOIN " +
	"unnest($7::bigint[], $8::bigint[]) AS a(peer_user_id, change_id) " +
	"JOIN newest n ON a.change_id <= n.change_id " +
	"WHERE EXISTS (SELECT 1 FROM direct_messages m WHERE m.sender_user_id = d.user_id " +
	"AND m.recipient_user_id = a.peer_user_id) OR EXISTS (SELECT 1 FROM direct_messages m " +
	"WHERE m.sender_user_id = a.peer_user_id AND m.recipient_user_id = d.user_id) " +
	"ON CONFLICT (device_id, peer_user_id) DO UPDATE SET change_id = EXCLUDED.change_id, " +
	"updated_at = now() WHERE k.change_id <> EXCLUDED.change_id RETURNING 1) " +
	"SELECT ((SELECT count(*) FROM rooms_stored) + (SELECT count(*) FROM directs_stored))::text"

// The number up to which the caller's next statement sees every item. It waits for a transaction
// that has taken a number and not ended yet, which can only be an operator's SQL.
databaseNewestMessageChange :: proc(
	conn: pg.Conn,
) -> (
	newest: int,
	failed: common.DatabaseQueryResponse,
	ok: bool,
) {
	result := databaseExec(conn, DATABASE_NEWEST_MESSAGE_CHANGE_SQL)
	if result == nil {
		return 0, databaseConnectionError(conn), false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return 0, databaseResultError(&result), false
	}
	number, numberOK := databaseGetInt(result, 0, 0)
	if !numberOK {
		return 0, databaseSyncError("The database gave no newest change number"), false
	}
	return number, {}, true
}

// What a sync could not read, for the operator. The client is told that its question failed, and
// nothing about why.
@(private = "file")
databaseSyncError :: proc(format: string, args: ..any) -> common.DatabaseQueryResponse {
	line := fmt.aprintf(format, ..args)
	fmt.eprintfln("[Sync] %s", line)
	return databaseErrorResponse(line)
}

@(private = "file")
databaseGetHistoryID :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
) -> (
	historyID: common.HistoryID,
	ok: bool,
) {
	if !databaseGetHexBytes(result, row, column, historyID[:]) || historyID == {} {
		return {}, false
	}
	return historyID, true
}

databaseExecuteSyncMessages :: proc(
	conn: pg.Conn,
	request: common.DatabaseSyncMessagesRequest,
) -> common.DatabaseQueryResponse {
	newest, failed, newestOK := databaseNewestMessageChange(conn)
	if !newestOK {
		return failed
	}
	wanted := request.request
	limit := clamp(wanted.limit, 1, common.SYNC_PAGE_MAX_ITEMS)
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.userId)
	databaseMessageParamsAddInt(&params, wanted.roomId > 0 ? wanted.roomId : wanted.peerUserId)
	databaseMessageParamsAddInt(&params, wanted.afterChangeId)
	databaseMessageParamsAddInt(&params, limit + 1)
	query: cstring = DATABASE_SYNC_ROOM_SQL
	if wanted.roomId == 0 {
		query = DATABASE_SYNC_DIRECT_SQL
		deviceParam, heldParam := databaseReaderParams(request.reader)
		databaseMessageParamsAddOwned(&params, deviceParam)
		databaseMessageParamsAddOwned(&params, heldParam)
	}
	result := databaseMessageParamsRun(conn, query, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	rows := pg.n_tuples(result)
	if pg.result_status(result) != .Tuples_OK || rows < 1 {
		return databaseResultError(&result)
	}
	historyID, historyOK := databaseGetHistoryID(result, 0, 0)
	if !historyOK {
		return databaseSyncError("The server settings have no history ID")
	}
	answer := common.ServerSyncedMessagesPayload {
		roomId        = wanted.roomId,
		peerUserId    = wanted.peerUserId,
		afterChangeId = wanted.afterChangeId,
		historyId     = historyID,
	}
	if !databaseGetBool(result, 0, 1) {
		answer.refused = true
		return databaseSuccess(common.DatabaseSyncMessagesResult{answer = answer})
	}
	answer.upTo = newest
	answer.items = make([dynamic]common.SyncedItem, 0, min(int(rows), limit))
	for row in 0 ..< rows {
		if pg.get_is_null(result, row, 2) {
			break
		}
		if len(answer.items) == limit {
			answer.hasMore = true
			break
		}
		item, itemOK := databaseGetSyncedItem(result, row, wanted.roomId > 0)
		if !itemOK {
			// Never skipped: the client would take it for something it has.
			changeID := item.changeId
			common.SyncedItem_deinit(&item)
			common.ServerSyncedMessagesPayload_deinit(&answer)
			if wanted.roomId > 0 {
				return databaseSyncError(
					"Change %d of room %d cannot be read; its members cannot sync the room",
					changeID,
					wanted.roomId,
				)
			}
			return databaseSyncError(
				"Change %d of the direct conversation of users %d and %d cannot be read; " +
				"they cannot sync it",
				changeID,
				request.userId,
				wanted.peerUserId,
			)
		}
		append(&answer.items, item)
	}
	if len(answer.items) > 0 {
		last := answer.items[len(answer.items) - 1].changeId
		// Something may have been stored since newest was read; the page then has it, and
		// everything before it too.
		answer.upTo = answer.hasMore ? last : max(newest, last)
	}
	return databaseSuccess(common.DatabaseSyncMessagesResult{answer = answer})
}

// One row's item (owned) from DATABASE_SYNC_ANSWER_COLUMNS_SQL and the sealed bytes after them, of
// a room or of a direct conversation, also when not ok.
@(private = "file")
databaseGetSyncedItem :: proc(
	result: pg.Result,
	row: i32,
	room: bool,
) -> (
	item: common.SyncedItem,
	ok: bool,
) {
	changeOK, kindOK, messageOK, senderOK: bool
	kind: int
	item.changeId, changeOK = databaseGetInt(result, row, 2)
	kind, kindOK = databaseGetInt(result, row, 3)
	item.messageId, messageOK = databaseGetInt(result, row, 4)
	item.senderId, senderOK = databaseGetInt(result, row, 5)
	item.timestamp = databaseGetText(result, row, 7)
	if !databaseGetHexBytes(result, row, 6, item.clientMessageId[:]) {
		// A tombstone from before every message had one.
		item.clientMessageId = {}
	}
	if !changeOK || !kindOK || !messageOK || !senderOK {
		return item, false
	}
	signer := databaseGetMessageSigner(result, row, 13)
	SEALED_FIRST :: 14
	switch kind {
	case int(common.SyncedItemKind.Message):
		item.kind = .Message
		item.signer = signer
		if room {
			item.sealed = databaseGetOwnedHexBytes(result, row, SEALED_FIRST)
		} else {
			item.sealed, item.ownWrap = databaseGetDirectSealed(result, row, SEALED_FIRST)
		}
		return item, len(item.sealed) > 0
	case int(common.SyncedItemKind.Edit):
		item.kind = .Edit
		item.edit.id = databaseGetIntOrZero(result, row, 10)
		item.edit.timestamp = databaseGetText(result, row, 12)
		item.edit.signer = signer
		if room {
			item.edit.sealed = databaseGetOwnedHexBytes(result, row, SEALED_FIRST)
		} else {
			item.edit.sealed, item.edit.ownWrap = databaseGetDirectSealed(
				result,
				row,
				SEALED_FIRST + DATABASE_DIRECT_SEALED_COLUMN_COUNT,
			)
		}
		// Not in the return itself: item is copied there before the call fills it (Odin
		// dev-2026-12a).
		idOK := databaseGetHexBytes(result, row, 11, item.edit.clientMessageId[:])
		return item, idOK && item.edit.id > 0 && len(item.edit.sealed) > 0
	case int(common.SyncedItemKind.Tombstone):
		item.kind = .Tombstone
		item.deletion.deletedAt = databaseGetText(result, row, 8)
		if !databaseGetHexBytes(result, row, 9, item.deletion.signature[:]) {
			item.deletion.signature = {}
		}
		item.deletion.signer = signer
		return item, true
	}
	return item, false
}

databaseExecuteChangedDirects :: proc(
	conn: pg.Conn,
	request: common.DatabaseChangedDirectsRequest,
) -> common.DatabaseQueryResponse {
	newest, failed, newestOK := databaseNewestMessageChange(conn)
	if !newestOK {
		return failed
	}
	limit := clamp(request.limit, 1, common.CHANGED_DIRECTS_MAX)
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.userId)
	databaseMessageParamsAddInt(&params, request.afterChangeId)
	databaseMessageParamsAddInt(&params, limit + 1)
	result := databaseMessageParamsRun(conn, DATABASE_CHANGED_DIRECTS_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	rows := pg.n_tuples(result)
	if pg.result_status(result) != .Tuples_OK || rows < 1 {
		return databaseResultError(&result)
	}
	historyID, historyOK := databaseGetHistoryID(result, 0, 0)
	if !historyOK {
		return databaseSyncError("The server settings have no history ID")
	}
	answer := common.ServerChangedDirectsPayload {
		afterChangeId = request.afterChangeId,
		historyId     = historyID,
		upTo          = newest,
		entries       = make([dynamic]common.ChangedDirect, 0, min(int(rows), limit)),
	}
	for row in 0 ..< rows {
		if pg.get_is_null(result, row, 1) {
			break
		}
		if len(answer.entries) == limit {
			answer.hasMore = true
			break
		}
		peerID, peerOK := databaseGetInt(result, row, 1)
		changeID, changeOK := databaseGetInt(result, row, 2)
		if !peerOK || !changeOK {
			common.ServerChangedDirectsPayload_deinit(&answer)
			return databaseSyncError(
				"A changed direct conversation of user %d cannot be read (user %d, change %d)",
				request.userId,
				peerID,
				changeID,
			)
		}
		append(&answer.entries, common.ChangedDirect{peerID, changeID})
	}
	if len(answer.entries) > 0 {
		last := answer.entries[len(answer.entries) - 1].lastChangeId
		answer.upTo = answer.hasMore ? last : max(newest, last)
	}
	return databaseSuccess(common.DatabaseChangedDirectsResult{answer = answer})
}

databaseExecuteSyncMarks :: proc(
	conn: pg.Conn,
	request: common.DatabaseSyncMarksRequest,
) -> common.DatabaseQueryResponse {
	// Bigint arrays as text: the rooms with their two numbers, the peers with theirs.
	columns: [5]strings.Builder
	for &column in columns {
		column = strings.builder_make()
		strings.write_byte(&column, '{')
	}
	defer for &column in columns {
		strings.builder_destroy(&column)
	}
	add :: proc(column: ^strings.Builder, value: int) {
		if strings.builder_len(column^) > 1 {
			strings.write_byte(column, ',')
		}
		fmt.sbprint(column, value)
	}
	for mark in request.marks {
		if mark.roomId > 0 {
			add(&columns[0], mark.roomId)
			add(&columns[1], mark.changeId)
			add(&columns[2], mark.envelopeId)
		} else {
			add(&columns[3], mark.peerUserId)
			add(&columns[4], mark.changeId)
		}
	}
	deviceKey := request.deviceKey
	historyID := request.historyId
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.userId)
	databaseMessageParamsAddHex(&params, deviceKey[:])
	databaseMessageParamsAddHex(&params, historyID[:])
	for &column in columns {
		strings.write_byte(&column, '}')
		databaseMessageParamsAdd(&params, strings.to_string(column))
	}
	result := databaseMessageParamsRun(conn, DATABASE_STORE_SYNC_MARKS_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	return databaseSuccess(
		common.DatabaseSyncMarksResult{stored = databaseGetIntOrZero(result, 0, 0)},
	)
}
