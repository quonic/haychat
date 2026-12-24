package server

import "../common"
import "core:strings"
import "pg"

// What became of a message, an edit or another such change whose answer was lost with the database
// connection (#329, router_unknown_outcomes.odin). The router asks once the worker has a new
// session. That session holds the server lock, so the one that ran the statement has ended: what it
// stored is there now, and nothing comes after. These statements only read. Nothing is ever run
// again.
//
// A message is found by its sender and client message ID, which no other message or edit of that
// sender may have. An edit has a client message ID of its own. A delete leaves its tombstone, and
// so does an admin's removal of a file (DATABASE_ATTACHMENT_REMOVAL_OUTCOME_SQL). The registration
// mode is what it is now.

// The columns both statements share with their history statement come first, so that the same
// procedures read them. $1 is who asked, $2 the room or the other side of a direct conversation, $3
// the message that was edited or deleted (0 for a new one), $4 the client message ID (hex) of the
// new message or of the edit (a delete has none).
//
// Nobody learns more here than the statement whose answer was lost would have said. A new message
// is looked for among those of $1, a direct one's edit or delete among those $1 sent, and a room's
// is found only for who made it or could make it: for everybody else there is no such message. So
// an answer that something was applied names what $1 did, also when $1 may not do it any more.

// Column 0, in front of these: whether $1 made the edit, or the delete. 1 to 22:
// databaseGetStoredChatMessage's. From DATABASE_STORED_CHAT_MESSAGE_COLUMNS_END on: the accounts
// that may read the message, as for an edit, the files a delete removed (hex), those of them that
// are held for a report (#316, as the delete said, unless the hold is over by now), and twice a
// change number with the one before it for each of those accounts (protocol 53,
// database_message_sync.odin; 0 in an unencrypted room): of the message, or of its tombstone, and
// of its latest edit.
@(private = "file")
DATABASE_ROOM_OUTCOME_SQL ::
	", c.id::text, c.sender_user_id::text, c.created_at::text, c.content, su.nickname, " +
	"COALESCE(encode(c.client_message_id, 'hex'), ''), " +
	"COALESCE(encode(c.sealed, 'hex'), ''), COALESCE(encode(c.signature, 'hex'), ''), " +
	"COALESCE(encode(c.signer, 'hex'), ''), " +
	"CASE WHEN c.deleted_at IS NULL THEN " +
	DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL + "chat_message_id = c.id" +
	DATABASE_MESSAGE_ATTACHMENTS_CLOSE_SQL + " ELSE '' END, " +
	DATABASE_MESSAGE_EDIT_COLUMNS_SQL + ", COALESCE(encode(le.sealed, 'hex'), ''), " +
	"COALESCE(readers.ids, ''), " + DATABASE_OUTCOME_REMOVED_FILES_OPEN_SQL + "chat_message_id" +
	DATABASE_OUTCOME_REMOVED_FILES_CLOSE_SQL + ", " +
	DATABASE_OUTCOME_HELD_FILES_OPEN_SQL + "chat_message_id" +
	DATABASE_OUTCOME_REMOVED_FILES_CLOSE_SQL + ", " +
	"CASE WHEN r.encrypted THEN c.change_id ELSE 0 END::text, " +
	"COALESCE(readers.before_message, ''), " +
	"CASE WHEN r.encrypted THEN COALESCE(ln.change_id, 0) ELSE 0 END::text, " +
	"COALESCE(readers.before_edit, '')" +
	" FROM chat_messages c JOIN users su ON su.id = c.sender_user_id " +
	"JOIN rooms r ON r.id = c.room_id " +
	DATABASE_ROOM_MESSAGE_EDITS_JOIN_OPEN_SQL + "c.id" +
	DATABASE_ROOM_MESSAGE_EDITS_JOIN_MIDDLE_SQL + "c.id" + DATABASE_MESSAGE_EDITS_JOIN_CLOSE_SQL +
	"LEFT JOIN chat_message_edits ln ON ln.id = le.id LEFT JOIN LATERAL (" +
	"SELECT string_agg(rm.user_id::text, ',' ORDER BY rm.user_id) AS ids, " +
	"string_agg((CASE WHEN r.encrypted THEN " + DATABASE_MEMBER_CHANGE_OPEN_SQL +
	"AND lc_m.change_id < c.change_id " + DATABASE_MEMBER_CHANGE_MIDDLE_SQL +
	"AND lc_e.change_id < c.change_id " + DATABASE_MEMBER_CHANGE_CLOSE_SQL +
	" ELSE 0 END)::text, ',' ORDER BY rm.user_id) AS before_message, " +
	"string_agg((CASE WHEN r.encrypted THEN " + DATABASE_MEMBER_CHANGE_OPEN_SQL +
	"AND lc_m.change_id < ln.change_id " + DATABASE_MEMBER_CHANGE_MIDDLE_SQL +
	"AND lc_e.change_id < ln.change_id " + DATABASE_MEMBER_CHANGE_CLOSE_SQL +
	" ELSE 0 END)::text, ',' ORDER BY rm.user_id) AS before_edit " +
	"FROM room_members rm WHERE rm.room_id = c.room_id AND c.created_at > COALESCE(" +
	DATABASE_HISTORY_SINCE_OPEN_SQL + "rm.room_id" + DATABASE_HISTORY_SINCE_MIDDLE_SQL +
	"rm.user_id" + DATABASE_HISTORY_SINCE_CLOSE_SQL + DATABASE_MESSAGE_READABLE_CLOSE_SQL +
	") readers ON true WHERE c.room_id = $2::bigint AND "

// 1 to 22: databaseGetStoredDirectMessage's. From DATABASE_STORED_DIRECT_MESSAGE_COLUMNS_END on:
// the files a delete removed and those of them that are held, the same two change numbers, each
// with the one before it (0 for a message or an edit that is not encrypted; a tombstone always has
// one), and the sealed bytes, of the message and of its edit, without anybody's own wrap. The
// readers are the two sides, and each of their devices gets its own wrap (protocol 54): the last
// columns have all of the message's (DATABASE_STORED_DEVICE_WRAPS_*), and all of its edit's.
@(private = "file")
DATABASE_DIRECT_OUTCOME_SQL ::
	", c.id::text, c.sender_user_id::text, c.recipient_user_id::text, c.created_at::text, " +
	"c.content, su.nickname, ru.nickname, COALESCE(encode(c.client_message_id, 'hex'), ''), " +
	"COALESCE(encode(c.signature, 'hex'), ''), COALESCE(encode(c.signer, 'hex'), ''), " +
	DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL + "direct_message_id = c.id" +
	DATABASE_MESSAGE_ATTACHMENTS_CLOSE_SQL + ", " + DATABASE_MESSAGE_EDIT_COLUMNS_SQL + ", " +
	DATABASE_OUTCOME_REMOVED_FILES_OPEN_SQL + "direct_message_id" +
	DATABASE_OUTCOME_REMOVED_FILES_CLOSE_SQL + ", " +
	DATABASE_OUTCOME_HELD_FILES_OPEN_SQL + "direct_message_id" +
	DATABASE_OUTCOME_REMOVED_FILES_CLOSE_SQL + ", items.message::text, " +
	DATABASE_OUTCOME_DIRECT_BEFORE_OPEN_SQL + "items.message" +
	DATABASE_OUTCOME_DIRECT_BEFORE_CLOSE_SQL + ", items.edit::text, " +
	DATABASE_OUTCOME_DIRECT_BEFORE_OPEN_SQL + "items.edit" +
	DATABASE_OUTCOME_DIRECT_BEFORE_CLOSE_SQL + ", " +
	"COALESCE(encode(c.envelope, 'hex'), ''), '', COALESCE(encode(le.sealed, 'hex'), ''), '', " +
	DATABASE_STORED_DEVICE_WRAPS_OPEN_SQL + "c.wrap_hashes" +
	DATABASE_STORED_DEVICE_WRAPS_MESSAGE_SQL + "c.id" + DATABASE_STORED_DEVICE_WRAPS_CLOSE_SQL +
	", " + DATABASE_STORED_DEVICE_WRAPS_OPEN_SQL + "le.wrap_hashes" +
	DATABASE_STORED_DEVICE_WRAPS_EDIT_SQL + "le.id" + DATABASE_STORED_DEVICE_WRAPS_CLOSE_SQL +
	" FROM direct_messages c JOIN users su ON su.id = c.sender_user_id " +
	"JOIN users ru ON ru.id = c.recipient_user_id " +
	DATABASE_DIRECT_MESSAGE_EDITS_JOIN_OPEN_SQL + "c.id" +
	DATABASE_DIRECT_MESSAGE_EDITS_JOIN_MIDDLE_SQL + "c.id" +
	DATABASE_MESSAGE_EDITS_JOIN_CLOSE_SQL +
	"LEFT JOIN direct_message_edits ln ON ln.id = le.id CROSS JOIN LATERAL (SELECT " +
	"CASE WHEN c.envelope IS NOT NULL OR c.deleted_at IS NOT NULL THEN c.change_id ELSE 0 END " +
	"AS message, CASE WHEN ln.envelope IS NOT NULL THEN ln.change_id ELSE 0 END AS edit) items " +
	"WHERE c.sender_user_id = $1::bigint AND c.recipient_user_id = $2::bigint AND "

// OPEN + a change number + CLOSE: the newest item of the conversation before it; nothing comes
// before 0.
@(private = "file")
DATABASE_OUTCOME_DIRECT_BEFORE_OPEN_SQL ::
	DATABASE_DIRECT_LAST_CHANGE_OPEN_SQL + "$1" + DATABASE_DIRECT_LAST_CHANGE_MIDDLE_SQL + "$2" +
	DATABASE_DIRECT_CHANGE_BEFORE_SQL
@(private = "file")
DATABASE_OUTCOME_DIRECT_BEFORE_CLOSE_SQL :: DATABASE_DIRECT_CHANGE_BEFORE_CLOSE_SQL + "::text"

@(private = "file")
DATABASE_OUTCOME_REMOVED_FILES_OPEN_SQL ::
	"COALESCE((SELECT string_agg(encode(a.blob_id, 'hex'), ',') FROM attachments a " +
	"WHERE a.state = 3 AND a.removal_kind = " +
	DATABASE_ATTACHMENT_REMOVAL_MESSAGE_DELETED_SQL + " AND a."
// Not a file that its sender removed before the delete, which is held for that removal (#316).
@(private = "file")
DATABASE_OUTCOME_HELD_FILES_OPEN_SQL ::
	"COALESCE((SELECT string_agg(encode(a.blob_id, 'hex'), ',') FROM attachments a " +
	"WHERE " + DATABASE_ATTACHMENT_HELD_SQL + " AND a.removal_kind = " +
	DATABASE_ATTACHMENT_REMOVAL_MESSAGE_DELETED_SQL + " AND a."
@(private = "file")
DATABASE_OUTCOME_REMOVED_FILES_CLOSE_SQL :: " = c.id), '')"

// Whether $1 made edit $4 of the message, or deleted it.
@(private = "file")
DATABASE_OUTCOME_ROOM_EDITED_SQL ::
	"EXISTS (SELECT 1 FROM chat_message_edits k WHERE k.message_id = c.id " +
	"AND k.sender_user_id = $1::bigint AND k.client_message_id = decode($4::text, 'hex'))"
@(private = "file")
DATABASE_OUTCOME_DIRECT_EDITED_SQL ::
	"EXISTS (SELECT 1 FROM direct_message_edits k WHERE k.message_id = c.id " +
	"AND k.sender_user_id = $1::bigint AND k.client_message_id = decode($4::text, 'hex'))"
@(private = "file")
DATABASE_OUTCOME_DELETED_SQL :: "COALESCE(c.deleted_by_user_id = $1::bigint, false)"

// The new message $4 of $1, which has no ID to ask with.
@(private = "file")
DATABASE_OUTCOME_POSTED_SQL ::
	"c.sender_user_id = $1::bigint AND c.client_message_id = decode($4::text, 'hex') " +
	"AND $3::bigint = 0"

// The author, as long as a member who can read the message: DATABASE_EDIT_ROOM_MESSAGE_SQL and
// DATABASE_DELETE_ROOM_MESSAGE_SQL find it for nobody else.
@(private = "file")
DATABASE_OUTCOME_ROOM_AUTHOR_SQL ::
	"EXISTS (SELECT 1 FROM target t, member WHERE t.readable AND t.sender_user_id = $1::bigint)"
// Whoever may delete other people's messages, as DATABASE_DELETE_ROOM_MESSAGE_SQL decides it.
@(private = "file")
DATABASE_OUTCOME_ROOM_MODERATOR_SQL ::
	"EXISTS (SELECT 1 FROM target t, moderator m " +
	"WHERE m.ok AND (m.admin OR t.readable) AND t.below)"

DATABASE_ROOM_POST_OUTCOME_SQL ::
	"SELECT false" + DATABASE_ROOM_OUTCOME_SQL + DATABASE_OUTCOME_POSTED_SQL
DATABASE_ROOM_EDIT_OUTCOME_SQL ::
	"WITH " + DATABASE_ROOM_MESSAGE_DELETER_SQL + " SELECT " + DATABASE_OUTCOME_ROOM_EDITED_SQL +
	DATABASE_ROOM_OUTCOME_SQL + "c.id = $3::bigint AND (" + DATABASE_OUTCOME_ROOM_EDITED_SQL +
	" OR " + DATABASE_OUTCOME_ROOM_AUTHOR_SQL + ")"
DATABASE_ROOM_DELETE_OUTCOME_SQL ::
	"WITH " + DATABASE_ROOM_MESSAGE_DELETER_SQL + " SELECT " + DATABASE_OUTCOME_DELETED_SQL +
	DATABASE_ROOM_OUTCOME_SQL + "c.id = $3::bigint AND (" +
	DATABASE_OUTCOME_DELETED_SQL + " OR " + DATABASE_OUTCOME_ROOM_AUTHOR_SQL + " OR " +
	DATABASE_OUTCOME_ROOM_MODERATOR_SQL + ")"
DATABASE_DIRECT_POST_OUTCOME_SQL ::
	"SELECT false" + DATABASE_DIRECT_OUTCOME_SQL + DATABASE_OUTCOME_POSTED_SQL
DATABASE_DIRECT_EDIT_OUTCOME_SQL ::
	"SELECT " + DATABASE_OUTCOME_DIRECT_EDITED_SQL + DATABASE_DIRECT_OUTCOME_SQL +
	"c.id = $3::bigint"
DATABASE_DIRECT_DELETE_OUTCOME_SQL ::
	"SELECT " + DATABASE_OUTCOME_DELETED_SQL + DATABASE_DIRECT_OUTCOME_SQL +
	"c.id = $3::bigint"

databaseExecuteUnknownOutcome :: proc(
	conn: pg.Conn,
	request: common.DatabaseUnknownOutcomeRequest,
) -> common.DatabaseQueryResponse {
	#partial switch request.kind {
	case .RemoveFile:
		return databaseExecuteAttachmentRemovalOutcome(conn, request.actorUserId, request.blobId)
	case .RegistrationMode:
		return databaseExecuteRegistrationModeOutcome(
			conn,
			request.actorUserId,
			request.registrationMode,
		)
	}
	clientMessageID := request.clientMessageId
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	statement: cstring
	switch request.kind {
	case .PostRoom:
		statement = DATABASE_ROOM_POST_OUTCOME_SQL
	case .EditRoom:
		statement = DATABASE_ROOM_EDIT_OUTCOME_SQL
	case .DeleteRoom:
		statement = DATABASE_ROOM_DELETE_OUTCOME_SQL
	case .PostDirect:
		statement = DATABASE_DIRECT_POST_OUTCOME_SQL
	case .EditDirect:
		statement = DATABASE_DIRECT_EDIT_OUTCOME_SQL
	case .DeleteDirect:
		statement = DATABASE_DIRECT_DELETE_OUTCOME_SQL
	case .RemoveFile, .RegistrationMode:
	}
	direct := unknownOutcomeKindIsDirect(request.kind)
	databaseMessageParamsAddInt(&params, request.actorUserId)
	databaseMessageParamsAddInt(&params, direct ? request.peerUserId : request.roomId)
	databaseMessageParamsAddInt(&params, request.messageId)
	if request.kind != .DeleteRoom && request.kind != .DeleteDirect {
		databaseMessageParamsAddHex(&params, clientMessageID[:])
	}
	result := databaseMessageParamsRun(conn, statement, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}
	if direct {
		return databaseDirectOutcome(result, request)
	}
	return databaseRoomOutcome(result, request)
}

unknownOutcomeKindIsDirect :: proc(kind: common.UnknownOutcomeKind) -> bool {
	return kind == .PostDirect || kind == .EditDirect || kind == .DeleteDirect
}

// A column of account IDs or change numbers, separated by commas (owned).
@(private = "file")
databaseGetIDList :: proc(result: pg.Result, column: i32) -> [dynamic]int {
	text := databaseGetText(result, 0, column)
	defer delete(text)
	return databaseParseIDList(text)
}

@(private = "file")
databaseGetMessageChange :: proc(result: pg.Result, first: i32) -> common.MessageChange {
	return {
		id = databaseGetIntOrZero(result, 0, first),
		previousId = databaseGetIntOrZero(result, 0, first + 1),
	}
}

@(private = "file")
databaseRoomOutcome :: proc(
	result: pg.Result,
	request: common.DatabaseUnknownOutcomeRequest,
) -> common.DatabaseQueryResponse {
	READERS :: DATABASE_STORED_CHAT_MESSAGE_COLUMNS_END
	REMOVED_FILES :: READERS + 1
	HELD_FILES :: READERS + 2
	MESSAGE_CHANGE :: READERS + 3
	EDIT_CHANGE :: READERS + 5
	message: common.StoredChatMessage
	found := false
	if pg.n_tuples(result) == 1 {
		message, found = databaseGetStoredChatMessage(result, 0, request.roomId)
	}
	if request.kind == .PostRoom {
		posted := common.DatabasePostRoomChatMessageResult {
			isMember      = true,
			notStored     = !found,
			storedMessage = message,
		}
		if found {
			posted.recipientUserIDs = databaseGetIDList(result, READERS)
			posted.changeId = databaseGetIntOrZero(result, 0, MESSAGE_CHANGE)
			posted.previousChangeIds = databaseGetIDList(result, MESSAGE_CHANGE + 1)
			if message.editCount > 0 {
				posted.editChangeId = databaseGetIntOrZero(result, 0, EDIT_CHANGE)
				posted.previousEditChangeIds = databaseGetIDList(result, EDIT_CHANGE + 1)
			}
		}
		return databaseSuccess(posted)
	}
	defer IPC__stored_chat_message_deinit(message)
	changed := common.DatabaseMessageChangeResult {
		senderId = message.senderId,
	}
	changed.outcome = databaseChangeOutcome(
		found,
		message.deleted,
		found && databaseGetBool(result, 0, 0),
	)
	if changed.outcome != .Applied {
		return databaseSuccess(changed)
	}
	changed.readerUserIds = databaseGetIDList(result, READERS)
	numbers := i32(EDIT_CHANGE)
	if request.kind == .EditRoom {
		changed.editCount = message.editCount
		changed.edit, message.lastEdit = message.lastEdit, {}
	} else {
		numbers = MESSAGE_CHANGE
		changed.deletion, message.deletion = message.deletion, {}
		changed.removedBlobs = databaseParseBlobIDList(result, REMOVED_FILES)
		changed.heldBlobs = databaseParseBlobIDList(result, HELD_FILES)
	}
	databaseMessageChangeNumbers(result, numbers, &changed)
	return databaseSuccess(changed)
}

@(private = "file")
databaseDirectOutcome :: proc(
	result: pg.Result,
	request: common.DatabaseUnknownOutcomeRequest,
) -> common.DatabaseQueryResponse {
	REMOVED_FILES :: DATABASE_STORED_DIRECT_MESSAGE_COLUMNS_END
	HELD_FILES :: REMOVED_FILES + 1
	MESSAGE_CHANGE :: REMOVED_FILES + 2
	EDIT_CHANGE :: REMOVED_FILES + 4
	SEALED :: REMOVED_FILES + 6
	WRAPS :: SEALED + 2 * DATABASE_DIRECT_SEALED_COLUMN_COUNT
	EDIT_WRAPS :: WRAPS + DATABASE_STORED_DEVICE_WRAPS_COLUMN_COUNT
	message: common.StoredDirectMessage
	found := false
	if pg.n_tuples(result) == 1 {
		message, found = databaseGetStoredDirectMessage(result, 0, SEALED)
	}
	if request.kind == .PostDirect {
		posted := common.DatabasePostDirectMessageResult {
			outcome       = found ? .Stored : .NotStored,
			storedMessage = message,
		}
		if found {
			posted.change = databaseGetMessageChange(result, MESSAGE_CHANGE)
			posted.editChange = databaseGetMessageChange(result, EDIT_CHANGE)
			posted.wraps = databaseGetStoredDeviceWraps(result, WRAPS)
			posted.editWraps = databaseGetStoredDeviceWraps(result, EDIT_WRAPS)
		}
		return databaseSuccess(posted)
	}
	defer IPC__stored_direct_message_deinit(message)
	changed := common.DatabaseMessageChangeResult {
		senderId    = message.senderId,
		recipientId = message.recipientId,
	}
	changed.outcome = databaseChangeOutcome(
		found,
		message.deleted,
		found && databaseGetBool(result, 0, 0),
	)
	if changed.outcome != .Applied {
		return databaseSuccess(changed)
	}
	changed.readerUserIds = databaseDirectReaders(message.senderId, message.recipientId)
	numbers := i32(EDIT_CHANGE)
	if request.kind == .EditDirect {
		changed.editCount = message.editCount
		changed.edit, message.lastEdit = message.lastEdit, {}
		changed.wraps = databaseGetStoredDeviceWraps(result, EDIT_WRAPS)
	} else {
		numbers = MESSAGE_CHANGE
		changed.deletion, message.deletion = message.deletion, {}
		changed.removedBlobs = databaseParseBlobIDList(result, REMOVED_FILES)
		changed.heldBlobs = databaseParseBlobIDList(result, HELD_FILES)
	}
	databaseDirectChangeNumbers(result, numbers, &changed)
	return databaseSuccess(changed)
}

// Whether the edit or the delete was applied. What readers are told is the message's latest edit:
// after the one that was lost there may have been others. An edit of a message that was deleted
// since is gone with it, and a delete that came after somebody else's changed nothing: that one's
// readers have heard of it.
@(private = "file")
databaseChangeOutcome :: proc(found, deleted, applied: bool) -> common.MessageChangeOutcome {
	switch {
	case !found:
		return .NotFound
	case applied:
		return .Applied
	case deleted:
		return .Deleted
	}
	return .NotApplied
}
