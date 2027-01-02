package server

import "../common"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "pg"

// Somebody's new account in the place of their old one (protocol 62, migration 40, #467). What it
// does and why: common/replace_account.odin.
//
// It is one transaction of several statements, because the old account leaves its encrypted rooms
// in between (databaseRoomLogRemoveBanned). The two accounts' rows are locked before anything is
// decided, and every statement comes from the one database connection, so nothing that the
// decision rests on changes before the end. A refusal or an error rolls all of it back. So does
// the question (confirmed false), whose answer is read from the finished change first: the two
// cannot disagree.
//
// The refusals, in the order they are checked:
//
// - not_admin: the requester ($1) does not hold the admin role. No other role is enough.
// - same_account: both IDs name one account.
// - unknown_user: one of the two does not exist.
// - self: the old account is the requester's own. It would be banned in the middle of it, and
//   since the requester stays an admin, the server always keeps one.
// - already_replaced: the old account has a new one: it is banned, and the log has a ReplaceAccount
//   entry about it since then. A ban of a banned account keeps the time (DATABASE_ADMIN_BAN_SQL),
//   and after an unban the entry does not count any more.
// - banned_target: the new account is banned.
//
// The new account may be the requester's own, and the old one may be banned already or an admin.

// Locks the two accounts $1 and $2, those that exist.
@(private = "file")
DATABASE_REPLACE_LOCK_SQL ::
	"SELECT id FROM users WHERE id IN ($1::bigint, $2::bigint) ORDER BY id FOR UPDATE"

// $1 the requester, $2 the old account, $3 the new one. Always one row: the outcome, the old
// account's name, whether it is banned, what the new one that it has already is called, and how
// many invite codes it made that still work (the conditions of DATABASE_REGISTER_SQL).
@(private = "file")
DATABASE_REPLACE_DECIDE_SQL ::
	"SELECT CASE WHEN NOT " + DATABASE_ACTOR_IS_ADMIN_SQL + " THEN 'not_admin' " +
	"WHEN $2::bigint = $3::bigint THEN 'same_account' " +
	"WHEN o.id IS NULL OR n.id IS NULL THEN 'unknown_user' " +
	"WHEN $1::bigint = $2::bigint THEN 'self' " +
	"WHEN l.id IS NOT NULL THEN 'already_replaced' " +
	"WHEN n.banned_at IS NOT NULL THEN 'banned_target' " +
	"ELSE 'applied' END, COALESCE(o.nickname, ''), (o.banned_at IS NOT NULL)::text, " +
	"COALESCE((SELECT s.nickname FROM users s WHERE s.id = l.new_user_id), ''), " +
	"(SELECT count(*) FROM invites i WHERE i.created_by_user_id = $2::bigint " +
	"AND i.revoked_at IS NULL AND (i.expires_at IS NULL OR i.expires_at > CURRENT_TIMESTAMP) " +
	"AND (i.max_uses IS NULL OR i.uses < i.max_uses) " +
	"AND (NOT i.restricted OR EXISTS (SELECT 1 FROM rooms r WHERE r.id = i.room_id " +
	"AND r.access IN (2, 3) AND NOT r.encrypted)))::text " +
	"FROM (SELECT 1) x LEFT JOIN users o ON o.id = $2::bigint " +
	"LEFT JOIN users n ON n.id = $3::bigint " +
	"LEFT JOIN LATERAL (SELECT e.id, e.new_user_id FROM moderation_log e " +
	"WHERE e.target_user_id = o.id AND e.action = " + DATABASE_MODERATION_REPLACE_ACCOUNT_SQL +
	" AND e.created_at >= o.banned_at ORDER BY e.id DESC LIMIT 1) l ON true"

// Whether $1 looks like the name of another account than $2 (#304). $3 is the pattern of the
// characters that names are compared without.
@(private = "file")
DATABASE_REPLACE_NAME_TAKEN_SQL ::
	"SELECT EXISTS (SELECT 1 FROM users WHERE id <> $2::bigint AND " +
	DATABASE_NAME_KEY_OPEN_SQL + "nickname" + DATABASE_NAME_KEY_PATTERN_SQL + "$3" +
	DATABASE_NAME_KEY_CLOSE_SQL + " = " + DATABASE_NAME_KEY_OPEN_SQL + "$1" +
	DATABASE_NAME_KEY_PATTERN_SQL + "$3" + DATABASE_NAME_KEY_CLOSE_SQL + ")::text"

// The one entry of the moderation log, before anything changes; its end is filled in by
// DATABASE_REPLACE_LOG_END_SQL. $4 is the old account's new name.
@(private = "file")
DATABASE_REPLACE_LOG_SQL ::
	"INSERT INTO moderation_log (action, actor_user_id, actor_name, target_user_id, " +
	"target_name, new_name, reason, new_user_id, new_user_name, permissions_before) SELECT " +
	DATABASE_MODERATION_REPLACE_ACCOUNT_SQL + ", " + DATABASE_MODERATION_ACTOR_SQL +
	", o.id, o.nickname, $4::text, '', n.id, n.nickname, " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "n.id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	" FROM users o, users n WHERE o.id = $2::bigint AND n.id = $3::bigint RETURNING id::text"

// Bans $1 with the reason $3, under the name $2. A ban from before keeps its time.
@(private = "file")
DATABASE_REPLACE_OLD_SQL ::
	"UPDATE users SET nickname = $2::text, banned_at = COALESCE(banned_at, CURRENT_TIMESTAMP), " +
	"ban_reason = $3::text WHERE id = $1::bigint RETURNING nickname_locked::text, restricted::text"

// Gives $2 every role of $1 that it has not, and returns their IDs and names.
@(private = "file")
DATABASE_REPLACE_ROLES_SQL ::
	"WITH added AS (INSERT INTO user_server_roles (user_id, role_id) " +
	"SELECT $2::bigint, h.role_id FROM user_server_roles h WHERE h.user_id = $1::bigint " +
	"ON CONFLICT DO NOTHING RETURNING role_id) " +
	"SELECT COALESCE(string_agg(r.id::text, ',' ORDER BY r.id) FILTER (WHERE NOT r.builtin), ''), " +
	"COALESCE(bool_or(r.builtin), false)::text, " +
	"COALESCE(string_agg(r.name, ', ' ORDER BY r.position), '') " +
	"FROM added a JOIN server_roles r ON r.id = a.role_id"

@(private = "file")
DATABASE_REPLACE_REVOKE_ADMIN_SQL ::
	"DELETE FROM user_server_roles h USING server_roles r " +
	"WHERE h.user_id = $1::bigint AND r.id = h.role_id AND r.builtin"

// $1 takes the name $2, and the old account's lock $3 and restriction $4. Its own lock stays: an
// admin set it. An admin is never restricted. Returns the restriction before and after.
@(private = "file")
DATABASE_REPLACE_NEW_SQL ::
	"WITH before AS (SELECT restricted FROM users WHERE id = $1::bigint) " +
	"UPDATE users u SET nickname = $2::text, nickname_locked = u.nickname_locked OR $3::boolean, " +
	"restricted = $4::boolean AND NOT EXISTS (SELECT 1 FROM user_server_roles h " +
	"JOIN server_roles r ON r.id = h.role_id WHERE h.user_id = u.id AND r.builtin) " +
	"FROM before b WHERE u.id = $1::bigint RETURNING b.restricted::text, u.restricted::text"

// The rooms of $1 for $2, except encrypted ones and Role rooms, which follow from the roles
// (DATABASE_RECONCILE_ROLE_ROOMS_SQL). With $3 (its restriction is lifted) also every Public room,
// as DATABASE_ADMIN_SET_RESTRICTED_SQL does. Joined now, as somebody whom a member adds. Returns
// the Public ones' IDs, which nobody but the account hears of, and the others with their members.
@(private = "file")
DATABASE_REPLACE_ROOMS_SQL ::
	"WITH joined AS (INSERT INTO room_members (room_id, user_id) " +
	"SELECT r.id, $2::bigint FROM rooms r WHERE NOT r.encrypted AND r.access <> 4 " +
	"AND ((r.access = 1 AND $3::boolean) OR EXISTS (SELECT 1 FROM room_members m " +
	"WHERE m.room_id = r.id AND m.user_id = $1::bigint)) " +
	"ON CONFLICT DO NOTHING RETURNING room_id), " +
	"changes AS (SELECT j.room_id, $2::bigint AS user_id, true AS joined " +
	"FROM joined j JOIN rooms r ON r.id = j.room_id WHERE r.access <> 1) " +
	"SELECT COALESCE((SELECT string_agg(j.room_id::text, ',' ORDER BY j.room_id) " +
	"FROM joined j JOIN rooms r ON r.id = j.room_id WHERE r.access = 1), ''), " +
	DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL

// The end of entry $1: what the new account $2 got, the roles' names $3 and $4 rooms.
@(private = "file")
DATABASE_REPLACE_LOG_END_SQL ::
	"UPDATE moderation_log SET roles_added = $3::text, rooms_added = $4::integer, " +
	"name_locked = (SELECT nickname_locked FROM users WHERE id = $2::bigint), " +
	"permissions_after = " + DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "$2::bigint" +
	DATABASE_SERVER_PERMISSIONS_CLOSE_SQL + " WHERE id = $1::bigint"

// Of the encrypted rooms $3 (bigint array), those that $2 is not in, with whom the new account can
// ask: the managers in the log who are not banned, every member in a Member invite room that has
// one left, and whether $1 (the requester) can do it.
@(private = "file")
DATABASE_REPLACE_ENCRYPTED_ROOMS_SQL ::
	"WITH managers AS (SELECT m.room_id, m.user_id FROM room_log_managers m " +
	"JOIN users u ON u.id = m.user_id WHERE u.banned_at IS NULL), " +
	"inviters AS (SELECT m.room_id, m.user_id FROM room_members m " +
	"JOIN rooms r ON r.id = m.room_id AND r.access = 2 " +
	"JOIN users u ON u.id = m.user_id WHERE u.banned_at IS NULL) " +
	"SELECT r.id::text, r.name, COALESCE((SELECT string_agg(m.user_id::text, ',' " +
	"ORDER BY m.user_id) FROM managers m WHERE m.room_id = r.id), ''), " +
	"EXISTS (SELECT 1 FROM inviters i WHERE i.room_id = r.id)::text, " +
	"EXISTS (SELECT 1 FROM (TABLE managers UNION ALL TABLE inviters) c " +
	"WHERE c.room_id = r.id AND c.user_id = $1::bigint)::text " +
	"FROM rooms r WHERE r.encrypted AND r.id = ANY($3::bigint[]) AND NOT EXISTS (" +
	"SELECT 1 FROM room_members m WHERE m.room_id = r.id AND m.user_id = $2::bigint) " +
	"ORDER BY r.name, r.id"

databaseExecuteReplaceAccount :: proc(
	conn: pg.Conn,
	request: common.DatabaseReplaceAccountRequest,
) -> common.DatabaseQueryResponse {
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	result: common.DatabaseReplaceAccountResult
	failure, failed := databaseReplaceAccountInTransaction(conn, request, &result)
	if failed {
		databaseRoomLogRollback(conn, transaction)
		IPC__replace_account_result_deinit(result)
		return failure
	}
	if result.outcome != .Applied || !request.confirmed {
		databaseRoomLogRollback(conn, transaction)
		return databaseSuccess(result)
	}
	if !databaseRoomLogCommit(conn, transaction) {
		IPC__replace_account_result_deinit(result)
		return databaseRoomLogRollbackFailed(conn, transaction)
	}
	return databaseSuccess(result)
}

// The steps, in the caller's transaction. result owns what was read, also when failed.
@(private = "file")
databaseReplaceAccountInTransaction :: proc(
	conn: pg.Conn,
	request: common.DatabaseReplaceAccountRequest,
	result: ^common.DatabaseReplaceAccountResult,
) -> (
	failure: common.DatabaseQueryResponse,
	failed: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	actorText := fmt.tprint(request.actorUserId)
	oldText := fmt.tprint(request.oldUserId)
	newText := fmt.tprint(request.newUserId)

	// Without either account there is nothing to lock, and the next step says so.
	locked := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_LOCK_SQL,
		{oldText, newText},
		&failure,
		canBeEmpty = true,
	)
	if locked == nil {
		return failure, true
	}
	pg.clear(locked)

	decided := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_DECIDE_SQL,
		{actorText, oldText, newText},
		&failure,
	)
	if decided == nil {
		return failure, true
	}
	defer pg.clear(decided)
	outcomeText := databaseReplaceText(decided, 0)
	outcome, outcomeOK := databaseAdminOutcomeFromText(outcomeText)
	if !outcomeOK {
		return databaseErrorResponse(strings.clone("database returned an unknown outcome")), true
	}
	result.outcome = outcome
	answer := &result.answer
	if outcome == .AlreadyReplaced {
		answer.name = databaseGetText(decided, 0, 3)
	}
	if outcome != .Applied {
		return {}, false
	}

	answer.oldUserId = request.oldUserId
	answer.newUserId = request.newUserId
	answer.confirmed = request.confirmed
	answer.name = databaseGetText(decided, 0, 1)
	answer.wasBanned = databaseGetBool(decided, 0, 2)
	answer.inviteCodes = databaseGetIntOrZero(decided, 0, 4)
	oldName, nameFound, nameFailure, nameFailed := databaseFreeOldName(
		conn,
		answer.name,
		request.oldUserId,
	)
	if nameFailed {
		return nameFailure, true
	}
	if !nameFound {
		result.outcome = .NicknameTaken
		return {}, false
	}
	answer.oldName = oldName

	entry := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_LOG_SQL,
		{actorText, oldText, newText, oldName},
		&failure,
	)
	if entry == nil {
		return failure, true
	}
	defer pg.clear(entry)
	entryText := databaseReplaceText(entry, 0)

	old := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_OLD_SQL,
		{oldText, oldName, common.REPLACED_ACCOUNT_BAN_REASON},
		&failure,
	)
	if old == nil {
		return failure, true
	}
	defer pg.clear(old)

	removals: common.DatabaseAdminUserResult
	defer IPC__admin_user_result_deinit(removals)
	removalFailure, removalFailed := databaseRoomLogRemoveBanned(
		conn,
		common.DatabaseAdminUserRequest {
			action = .Ban,
			actorUserId = request.actorUserId,
			targetUserId = request.oldUserId,
			banned = true,
			serverIdentityPublicKey = request.serverIdentityPublicKey,
		},
		&removals,
	)
	if removalFailed {
		return removalFailure, true
	}

	roles := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_ROLES_SQL,
		{oldText, newText},
		&failure,
	)
	if roles == nil {
		return failure, true
	}
	defer pg.clear(roles)
	answer.roleIds = databaseParseIDList(databaseReplaceText(roles, 0))
	answer.becomesAdmin = databaseGetBool(roles, 0, 1)
	if !databaseReplaceRun(conn, DATABASE_REPLACE_REVOKE_ADMIN_SQL, {oldText}, &failure) {
		return failure, true
	}

	renamed := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_NEW_SQL,
		{newText, answer.name, databaseReplaceText(old, 0), databaseReplaceText(old, 1)},
		&failure,
	)
	if renamed == nil {
		return failure, true
	}
	defer pg.clear(renamed)
	answer.isRestricted = databaseGetBool(renamed, 0, 1)
	answer.restrictedChanged = databaseGetBool(renamed, 0, 0) != answer.isRestricted

	rooms := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_ROOMS_SQL,
		{oldText, newText, answer.restrictedChanged && !answer.isRestricted ? "true" : "false"},
		&failure,
	)
	if rooms == nil {
		return failure, true
	}
	defer pg.clear(rooms)
	publicRoomIDs := databaseParseIDList(databaseReplaceText(rooms, 0))
	defer delete(publicRoomIDs)
	changes := &result.changes
	databaseParseRoleRoomChanges(databaseReplaceText(rooms, 1), &changes.membershipChanges)

	// Both accounts: the old one may have been in a Role room as an admin.
	bothIDs := fmt.tprintf("{{%s,%s}}", oldText, newText)
	roleRooms := databaseReplaceStep(
		conn,
		DATABASE_RECONCILE_ROLE_ROOMS_SQL,
		{bothIDs, "{}"},
		&failure,
	)
	if roleRooms == nil {
		return failure, true
	}
	defer pg.clear(roleRooms)
	databaseParseRoleRoomChanges(databaseReplaceText(roleRooms, 0), &changes.membershipChanges)
	answer.roomsAdded = len(publicRoomIDs)
	for change in changes.membershipChanges {
		if change.joined && change.userId == request.newUserId {
			answer.roomsAdded += 1
		}
	}

	if !databaseReplaceRun(
		conn,
		DATABASE_REPLACE_LOG_END_SQL,
		{entryText, newText, databaseReplaceText(roles, 2), fmt.tprint(answer.roomsAdded)},
		&failure,
	) {
		return failure, true
	}

	encryptedIDs := make([dynamic]int, context.temp_allocator)
	for removal in removals.banRemovals {
		append(&encryptedIDs, removal.update.roomId)
	}
	append(&encryptedIDs, ..removals.failedRoomIDs[:])
	append(&answer.failedRoomIds, ..removals.failedRoomIDs[:])
	encryptedText := databaseRoomLogIDArray(encryptedIDs[:])
	defer delete(encryptedText)
	encrypted := databaseReplaceStep(
		conn,
		DATABASE_REPLACE_ENCRYPTED_ROOMS_SQL,
		{actorText, newText, encryptedText},
		&failure,
		canBeEmpty = true,
	)
	if encrypted == nil {
		return failure, true
	}
	defer pg.clear(encrypted)
	for row in 0 ..< pg.n_tuples(encrypted) {
		append(
			&answer.encryptedRooms,
			common.AdminReplacedAccountRoom {
				roomId = databaseGetIntOrZero(encrypted, row, 0),
				name = databaseGetText(encrypted, row, 1),
				managerIds = databaseParseIDList(databaseReplaceText(encrypted, 2, row)),
				membersCanAdd = databaseGetBool(encrypted, row, 3),
				youCanAdd = databaseGetBool(encrypted, row, 4),
			},
		)
	}

	return databaseReadReplacedAccounts(
		conn,
		request,
		bothIDs,
		publicRoomIDs[:],
		&removals,
		changes,
	)
}

// The two accounts as they are now, the old one first, for the router. Takes removals' rooms over.
@(private = "file")
databaseReadReplacedAccounts :: proc(
	conn: pg.Conn,
	request: common.DatabaseReplaceAccountRequest,
	bothIDs: string,
	publicRoomIDs: []int,
	removals: ^common.DatabaseAdminUserResult,
	changes: ^common.DatabaseAccountChangesResult,
) -> (
	failure: common.DatabaseQueryResponse,
	failed: bool,
) {
	accounts := databaseReplaceStep(
		conn,
		DATABASE_CHANGED_ACCOUNTS_SQL,
		{bothIDs, "{}"},
		&failure,
	)
	if accounts == nil {
		return failure, true
	}
	defer pg.clear(accounts)
	for userID in ([2]int{request.oldUserId, request.newUserId}) {
		for row in 0 ..< pg.n_tuples(accounts) {
			if databaseGetIntOrZero(accounts, row, 2) != userID {
				continue
			}
			account, accountOK := databaseGetAdminUserRow(accounts, row, false)
			if !accountOK {
				break
			}
			if userID == request.oldUserId {
				account.banRemovals, removals.banRemovals = removals.banRemovals, nil
				account.failedRoomIDs, removals.failedRoomIDs = removals.failedRoomIDs, nil
			} else {
				append(&account.addedRoomIDs, ..publicRoomIDs)
			}
			append(
				&changes.accounts,
				common.DatabaseAccountChange {
					account = account,
					banReason = databaseGetText(accounts, row, 13),
				},
			)
		}
	}
	if len(changes.accounts) != 2 {
		return databaseErrorResponse(strings.clone("database lost one of two accounts")), true
	}
	return {}, false
}

// One step's rows, which the caller clears. nil after an error, which is in failure then.
@(private = "file")
databaseReplaceStep :: proc(
	conn: pg.Conn,
	query: cstring,
	values: []string,
	failure: ^common.DatabaseQueryResponse,
	canBeEmpty := false,
) -> pg.Result {
	result := databaseRoomLogQuery(conn, query, values)
	if result == nil {
		failure^ = databaseConnectionError(conn)
		return nil
	}
	if pg.result_status(result) == .Tuples_OK && (canBeEmpty || pg.n_tuples(result) > 0) {
		return result
	}
	failure^ = databaseResultError(&result)
	pg.clear(result)
	return nil
}

// A step that returns no rows.
@(private = "file")
databaseReplaceRun :: proc(
	conn: pg.Conn,
	query: cstring,
	values: []string,
	failure: ^common.DatabaseQueryResponse,
) -> bool {
	result := databaseRoomLogQuery(conn, query, values)
	if result == nil {
		failure^ = databaseConnectionError(conn)
		return false
	}
	defer pg.clear(result)
	if pg.result_status(result) == .Command_OK {
		return true
	}
	failure^ = databaseResultError(&result)
	return false
}

// Temporary.
@(private = "file")
databaseReplaceText :: proc(result: pg.Result, column: i32, row: i32 = 0) -> string {
	text := databaseGetText(result, row, column)
	defer delete(text)
	return strings.clone(text, context.temp_allocator)
}

// What the old account of somebody called name is called from then on: "bob (old)", "bob (old 2)"
// when somebody has that, and so on. Owned.
@(private = "file")
databaseFreeOldName :: proc(
	conn: pg.Conn,
	name: string,
	oldUserID: int,
) -> (
	oldName: string,
	found: bool,
	failure: common.DatabaseQueryResponse,
	failed: bool,
) {
	OLD_NAMES_MAX :: 99
	pattern := string(common.nameHiddenPattern(context.temp_allocator))
	for number in 1 ..= OLD_NAMES_MAX {
		candidate := oldAccountName(name, oldUserID, number)
		taken := databaseReplaceStep(
			conn,
			DATABASE_REPLACE_NAME_TAKEN_SQL,
			{candidate, fmt.tprint(oldUserID), pattern},
			&failure,
		)
		if taken == nil {
			return "", false, failure, true
		}
		isTaken := databaseGetBool(taken, 0, 0)
		pg.clear(taken)
		if !isTaken {
			return strings.clone(candidate), true, {}, false
		}
	}
	return "", false, {}, false
}

// Temporary. A name that is too long loses its end, and one of which nothing is left that may be a
// name becomes the account's number.
oldAccountName :: proc(name: string, userID, number: int) -> string {
	suffix := number == 1 ? " (old)" : fmt.tprintf(" (old %d)", number)
	base := common.nameCleaned(name)
	room := common.NICKNAME_MAX_BYTES - len(suffix)
	if len(base) > room {
		end := room
		for end > 0 && !utf8.rune_start(base[end]) {
			end -= 1
		}
		base = common.nameCleaned(base[:end])
	}
	if result := fmt.tprintf("%s%s", base, suffix); len(base) > 0 && common.nicknameIsValid(result) {
		return result
	}
	return fmt.tprintf("account %d%s", userID, suffix)
}
