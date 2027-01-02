package server

import "../common"
import "core:strings"
import "pg"

// Admin actions on accounts (protocol 14, migration 3): grant or revoke the admin role, rename
// an account and lock its name, kick, and ban or unban. Each action is one statement that
// checks whether the requester may take it, applies the action's guards (D6 of the 2026-11-14
// plan), makes the change and writes its moderation_log row (database_moderation.odin), so
// nothing can change between the checks and the write. A refusal changes nothing and names its
// reason in the first column.
//
// Since protocol 47 (#113) kick, ban and unban, and rename are for holders of KickMembers,
// BanMembers and RenameMembers too, who reach only accounts they outrank
// (DATABASE_OUTRANKS_*). Stopping an account's video (protocol 58, #230) is the kick's statement
// with another log entry. Granting and revoking admin, and restricting, stay with admins.
//
// The guards, in the order they are checked:
//
// - not_admin (the admin role, restricting): the requester ($1) does not hold the admin role.
// - not_permitted (rename, kick, ban): the requester lacks the action's permission.
// - unknown_user: no account has the target ID ($2), or the requester may not see it (D17,
//   DATABASE_ACTOR_SEES_*; never so for an admin).
// - last_admin (role revoke): the target is the only admin. Since the requester must be an
//   admin and may not revoke their own role, this can only be the sole admin revoking
//   themselves; it is checked before `self` so that case says why.
// - self (role revoke, kick, ban; rename by someone who is not an admin): the requester is the
//   target. An admin may rename themselves.
// - outranked (rename, kick, ban): the requester is not an admin and does not rank strictly
//   above the target. An unban needs the rank too: it gives the account back its roles.
// - admin_target (kick, ban): the target holds the admin role; revoke it first.
// - reason_required (ban): the requester is not an admin and gives no reason. The router sends
//   the reason normalized (common.reasonNormalized), so a blank one is ''.
// - banned_target (role grant): the target is banned; unban it first.
// - nickname_taken (rename): another account holds the new nickname. A rename that races
//   another account taking the name fails on users.nickname UNIQUE instead.
//
// The database worker runs one statement at a time on one connection, so two admins revoking
// each other are applied one after the other: the second one is no longer an admin and is
// refused with not_admin, and the server always keeps an admin.
//
// Every statement returns one row: outcome, whether a row changed, and the target's ID,
// nickname, nickname lock, admin flag, and ban flag after the action, its nickname before it,
// and (protocol 16) its identity key in hex ('' without one) and whether it has published an
// encryption key bundle. The target columns are NULL for unknown_user and not_admin of a
// missing target. Protocol 23 (#95) adds two more: the target's role IDs after the action
// (comma separated) and its effective permission mask after it (database_roles.odin), and
// protocol 25 one: whether the target is restricted after it.
//
// Protocol 32 (#72): a ban (banned true, also of an account already banned) is a transaction:
// DATABASE_ADMIN_BAN_SQL decides and applies first, and only when it applied does
// databaseRoomLogRemoveBanned (database_room_log.odin) write the server's unsigned Remove of the
// account into every encrypted room it is a member of. A room whose log cannot change is
// reported, not a reason to refuse the ban. An unban is still the one statement and adds the
// account back to no room.

@(private = "file")
DATABASE_ADMIN_ACTOR_AND_TARGET_SQL ::
	"WITH actor AS (SELECT " + DATABASE_ACTOR_IS_ADMIN_SQL + " AS ok, " +
	DATABASE_ACTOR_PERMISSIONS_SQL + " AS mask, " + DATABASE_ACTOR_SEES_OPEN_SQL + "$2" +
	DATABASE_ACTOR_SEES_CLOSE_SQL + " AS sees, " + DATABASE_OUTRANKS_OPEN_SQL + "$1" +
	DATABASE_OUTRANKS_TARGET_SQL + "$2" + DATABASE_OUTRANKS_CLOSE_SQL + " AS outranks), " +
	"target AS (SELECT u.id, u.nickname, u.nickname_locked, u.banned_at IS NOT NULL AS banned, " +
	"u.restricted, COALESCE(encode(u.public_key, 'hex'), '') AS public_key_hex, " +
	DATABASE_ENCRYPTION_KEY_STATUS_SQL + " AS key_status, " +
	"EXISTS (SELECT 1 FROM user_server_roles usr JOIN server_roles sr ON sr.id = usr.role_id " +
	"WHERE usr.user_id = u.id AND sr.name = 'admin') AS is_admin, " +
	"COALESCE((SELECT string_agg(usr.role_id::text, ',' ORDER BY usr.role_id) " +
	"FROM user_server_roles usr WHERE usr.user_id = u.id), '') AS role_ids, " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "u.id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	" AS permissions, " +
	// What a grant or a revoke of admin leaves: the roles with or without admin, and the mask
	// of the other roles.
	"COALESCE((SELECT string_agg(x.id::text, ',' ORDER BY x.id) FROM (" +
	"SELECT usr.role_id AS id FROM user_server_roles usr WHERE usr.user_id = u.id " +
	"UNION SELECT sr.id FROM server_roles sr WHERE sr.name = 'admin') x), '') " +
	"AS role_ids_granted, " +
	"COALESCE((SELECT string_agg(usr.role_id::text, ',' ORDER BY usr.role_id) " +
	"FROM user_server_roles usr JOIN server_roles sr ON sr.id = usr.role_id " +
	"WHERE usr.user_id = u.id AND sr.name <> 'admin'), '') AS role_ids_revoked, " +
	"COALESCE((SELECT bit_or(sr.permissions) FROM user_server_roles usr " +
	"JOIN server_roles sr ON sr.id = usr.role_id " +
	"WHERE usr.user_id = u.id AND sr.name <> 'admin'), 0)::bigint AS permissions_revoked " +
	"FROM users u WHERE u.id = $2::bigint), "

// $3 is true to grant the role and false to revoke it.
DATABASE_ADMIN_SET_ROLE_SQL ::
	DATABASE_ADMIN_ACTOR_AND_TARGET_SQL +
	"admins AS (SELECT count(*) AS n FROM user_server_roles usr " +
	"JOIN server_roles sr ON sr.id = usr.role_id WHERE sr.name = 'admin'), " +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT ok FROM actor) THEN 'not_admin' " +
	"WHEN NOT EXISTS (SELECT 1 FROM target) THEN 'unknown_user' " +
	"WHEN NOT $3::boolean AND (SELECT is_admin FROM target) " +
	"AND (SELECT n FROM admins) <= 1 THEN 'last_admin' " +
	"WHEN NOT $3::boolean AND $1::bigint = $2::bigint THEN 'self' " +
	"WHEN $3::boolean AND (SELECT banned FROM target) THEN 'banned_target' " +
	"ELSE 'applied' END AS outcome), " +
	"granted AS (INSERT INTO user_server_roles (user_id, role_id) " +
	"SELECT $2::bigint, sr.id FROM server_roles sr, decision d " +
	"WHERE sr.name = 'admin' AND d.outcome = 'applied' AND $3::boolean " +
	"ON CONFLICT DO NOTHING RETURNING user_id), " +
	"revoked AS (DELETE FROM user_server_roles usr USING server_roles sr, decision d " +
	"WHERE usr.role_id = sr.id AND sr.name = 'admin' AND usr.user_id = $2::bigint " +
	"AND d.outcome = 'applied' AND NOT $3::boolean RETURNING usr.user_id), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, " +
	"target_user_id, target_name, permissions_before, permissions_after) " +
	"SELECT CASE WHEN $3::boolean THEN " + DATABASE_MODERATION_GRANT_ADMIN_SQL + " ELSE " +
	DATABASE_MODERATION_REVOKE_ADMIN_SQL + " END, " + DATABASE_MODERATION_ACTOR_SQL +
	", t.id, t.nickname, t.permissions, CASE WHEN $3::boolean THEN -1 " +
	"ELSE t.permissions_revoked END FROM target t WHERE EXISTS (SELECT 1 FROM granted) " +
	"OR EXISTS (SELECT 1 FROM revoked)) " +
	"SELECT d.outcome, (EXISTS (SELECT 1 FROM granted) OR EXISTS (SELECT 1 FROM revoked))::text, " +
	"t.id::text, t.nickname, t.nickname_locked::text, " +
	"(CASE WHEN d.outcome = 'applied' THEN $3::boolean ELSE t.is_admin END)::text, " +
	"t.banned::text, t.nickname, " +
	"COALESCE(t.public_key_hex, ''), COALESCE(t.key_status, 0)::text, " +
	"CASE WHEN d.outcome <> 'applied' THEN t.role_ids WHEN $3::boolean " +
	"THEN t.role_ids_granted ELSE t.role_ids_revoked END, " +
	"(CASE WHEN d.outcome <> 'applied' THEN t.permissions WHEN $3::boolean THEN -1::bigint " +
	"ELSE t.permissions_revoked END)::text, COALESCE(t.restricted, false)::text " +
	"FROM decision d LEFT JOIN target t ON true"

// $3 is the new nickname, or '' to keep it; $4 is the new lock; $5 is the pattern of the
// characters that names are compared without (DATABASE_NAME_KEY_OPEN_SQL, #304). The name an
// account has already is not compared: locking it changes nobody's name.
DATABASE_ADMIN_RENAME_SQL ::
	DATABASE_ADMIN_ACTOR_AND_TARGET_SQL +
	"taken AS (SELECT 1 FROM users WHERE $3::text <> '' AND id <> $2::bigint " +
	"AND NOT EXISTS (SELECT 1 FROM target WHERE target.nickname = $3::text) AND " +
	DATABASE_NAME_KEY_OPEN_SQL + "nickname" + DATABASE_NAME_KEY_PATTERN_SQL + "$5" +
	DATABASE_NAME_KEY_CLOSE_SQL + " = " + DATABASE_NAME_KEY_OPEN_SQL + "$3" +
	DATABASE_NAME_KEY_PATTERN_SQL + "$5" + DATABASE_NAME_KEY_CLOSE_SQL + "), " +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT (mask & " + DATABASE_PERMISSION_RENAME_MEMBERS_SQL +
	") <> 0 FROM actor) THEN 'not_permitted' " +
	"WHEN NOT EXISTS (SELECT 1 FROM target) OR NOT (SELECT sees FROM actor) " +
	"THEN 'unknown_user' " +
	"WHEN $1::bigint = $2::bigint AND NOT (SELECT ok FROM actor) THEN 'self' " +
	"WHEN NOT (SELECT outranks FROM actor) THEN 'outranked' " +
	"WHEN EXISTS (SELECT 1 FROM taken) THEN 'nickname_taken' " +
	"ELSE 'applied' END AS outcome), " +
	"updated AS (UPDATE users SET nickname = COALESCE(NULLIF($3::text, ''), users.nickname), " +
	"nickname_locked = $4::boolean FROM decision d " +
	"WHERE users.id = $2::bigint AND d.outcome = 'applied' " +
	"AND (users.nickname_locked <> $4::boolean " +
	"OR ($3::text <> '' AND users.nickname <> $3::text)) " +
	"RETURNING users.nickname::text AS nickname, users.nickname_locked), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, " +
	"target_user_id, target_name, new_name, name_locked) SELECT " +
	DATABASE_MODERATION_RENAME_SQL + ", " + DATABASE_MODERATION_ACTOR_SQL + ", t.id, " +
	"t.nickname, CASE WHEN n.nickname <> t.nickname THEN n.nickname ELSE '' END, " +
	"n.nickname_locked FROM target t, updated n) " +
	"SELECT d.outcome, EXISTS (SELECT 1 FROM updated)::text, t.id::text, " +
	"COALESCE((SELECT nickname FROM updated), t.nickname), " +
	"COALESCE((SELECT nickname_locked FROM updated), t.nickname_locked)::text, " +
	"t.is_admin::text, t.banned::text, t.nickname, " +
	"COALESCE(t.public_key_hex, ''), COALESCE(t.key_status, 0)::text, " +
	"t.role_ids, t.permissions::text, COALESCE(t.restricted, false)::text " +
	"FROM decision d LEFT JOIN target t ON true"

// Changes nothing but the log: the router ends the target's sessions, or its video (protocol 58,
// #230), when the guards pass. $3 is the reason. Built as
//
//   DATABASE_ADMIN_KICK_OPEN_SQL + the entry's action + DATABASE_ADMIN_KICK_CLOSE_SQL
//
// so that who may kick an account, and nobody else, may stop its video.
@(private = "file")
DATABASE_ADMIN_KICK_OPEN_SQL ::
	DATABASE_ADMIN_ACTOR_AND_TARGET_SQL +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT (mask & " + DATABASE_PERMISSION_KICK_MEMBERS_SQL +
	") <> 0 FROM actor) THEN 'not_permitted' " +
	"WHEN NOT EXISTS (SELECT 1 FROM target) OR NOT (SELECT sees FROM actor) " +
	"THEN 'unknown_user' " +
	"WHEN $1::bigint = $2::bigint THEN 'self' " +
	"WHEN NOT (SELECT outranks FROM actor) THEN 'outranked' " +
	"WHEN (SELECT is_admin FROM target) THEN 'admin_target' " +
	"ELSE 'applied' END AS outcome), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, " +
	"target_user_id, target_name, reason) SELECT "
@(private = "file")
DATABASE_ADMIN_KICK_CLOSE_SQL ::
	", " + DATABASE_MODERATION_ACTOR_SQL +
	", t.id, t.nickname, $3::text FROM target t, decision d " +
	"WHERE d.outcome = 'applied') " +
	"SELECT d.outcome, 'false', t.id::text, t.nickname, t.nickname_locked::text, " +
	"t.is_admin::text, t.banned::text, t.nickname, " +
	"COALESCE(t.public_key_hex, ''), COALESCE(t.key_status, 0)::text, " +
	"t.role_ids, t.permissions::text, COALESCE(t.restricted, false)::text " +
	"FROM decision d LEFT JOIN target t ON true"

DATABASE_ADMIN_KICK_SQL ::
	DATABASE_ADMIN_KICK_OPEN_SQL + DATABASE_MODERATION_KICK_SQL + DATABASE_ADMIN_KICK_CLOSE_SQL
DATABASE_ADMIN_STOP_VIDEO_SQL ::
	DATABASE_ADMIN_KICK_OPEN_SQL + DATABASE_MODERATION_STOP_VIDEO_SQL +
	DATABASE_ADMIN_KICK_CLOSE_SQL

// $3 is true to ban and false to unban; $4 is the reason: a ban's is kept while banned and
// logged, an unban's only logged. Banning a banned account again keeps banned_at, replaces the
// reason and is logged; unbanning an account that is not banned does nothing and is not.
DATABASE_ADMIN_BAN_SQL ::
	DATABASE_ADMIN_ACTOR_AND_TARGET_SQL +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT (mask & " + DATABASE_PERMISSION_BAN_MEMBERS_SQL +
	") <> 0 FROM actor) THEN 'not_permitted' " +
	"WHEN NOT EXISTS (SELECT 1 FROM target) OR NOT (SELECT sees FROM actor) " +
	"THEN 'unknown_user' " +
	"WHEN $1::bigint = $2::bigint AND ($3::boolean OR NOT (SELECT ok FROM actor)) " +
	"THEN 'self' " +
	"WHEN NOT (SELECT outranks FROM actor) THEN 'outranked' " +
	"WHEN $3::boolean AND (SELECT is_admin FROM target) THEN 'admin_target' " +
	"WHEN $3::boolean AND $4::text = '' AND NOT (SELECT ok FROM actor) " +
	"THEN 'reason_required' " +
	"ELSE 'applied' END AS outcome), " +
	"updated AS (UPDATE users SET banned_at = CASE WHEN $3::boolean " +
	"THEN COALESCE(users.banned_at, CURRENT_TIMESTAMP) ELSE NULL END, " +
	"ban_reason = CASE WHEN $3::boolean THEN $4::text ELSE '' END FROM decision d " +
	"WHERE users.id = $2::bigint AND d.outcome = 'applied' " +
	"AND ((users.banned_at IS NULL) = $3::boolean " +
	"OR ($3::boolean AND users.ban_reason <> $4::text)) " +
	"RETURNING users.banned_at IS NOT NULL AS banned), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, " +
	"target_user_id, target_name, reason) SELECT CASE WHEN $3::boolean THEN " +
	DATABASE_MODERATION_BAN_SQL + " ELSE " + DATABASE_MODERATION_UNBAN_SQL + " END, " +
	DATABASE_MODERATION_ACTOR_SQL + ", t.id, t.nickname, $4::text FROM target t, decision d " +
	"WHERE d.outcome = 'applied' AND ($3::boolean OR EXISTS (SELECT 1 FROM updated))) " +
	"SELECT d.outcome, EXISTS (SELECT 1 FROM updated)::text, t.id::text, t.nickname, " +
	"t.nickname_locked::text, t.is_admin::text, " +
	"COALESCE((SELECT banned FROM updated), t.banned)::text, t.nickname, " +
	"COALESCE(t.public_key_hex, ''), COALESCE(t.key_status, 0)::text, " +
	"t.role_ids, t.permissions::text, COALESCE(t.restricted, false)::text " +
	"FROM decision d LEFT JOIN target t ON true"

// Protocol 25 (#43, D11): $3 is true to restrict the account and false to lift it. Admins
// cannot be restricted (admin_target). Lifting adds the account to every Public room in the
// same statement (column 13, the room IDs); setting it removes no membership.
DATABASE_ADMIN_SET_RESTRICTED_SQL ::
	DATABASE_ADMIN_ACTOR_AND_TARGET_SQL +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT ok FROM actor) THEN 'not_admin' " +
	"WHEN NOT EXISTS (SELECT 1 FROM target) THEN 'unknown_user' " +
	"WHEN $3::boolean AND (SELECT is_admin FROM target) THEN 'admin_target' " +
	"ELSE 'applied' END AS outcome), " +
	"updated AS (UPDATE users SET restricted = $3::boolean FROM decision d " +
	"WHERE users.id = $2::bigint AND d.outcome = 'applied' " +
	"AND users.restricted <> $3::boolean RETURNING users.id), " +
	"joined AS (INSERT INTO room_members (room_id, user_id) " +
	"SELECT r.id, updated.id FROM rooms r CROSS JOIN updated " +
	"WHERE r.access = 1 AND NOT $3::boolean ON CONFLICT DO NOTHING RETURNING room_id), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, " +
	"target_user_id, target_name) SELECT CASE WHEN $3::boolean THEN " +
	DATABASE_MODERATION_RESTRICT_SQL + " ELSE " + DATABASE_MODERATION_UNRESTRICT_SQL +
	" END, " + DATABASE_MODERATION_ACTOR_SQL + ", t.id, t.nickname FROM target t, updated) " +
	"SELECT d.outcome, EXISTS (SELECT 1 FROM updated)::text, t.id::text, t.nickname, " +
	"t.nickname_locked::text, t.is_admin::text, t.banned::text, t.nickname, " +
	"COALESCE(t.public_key_hex, ''), COALESCE(t.key_status, 0)::text, " +
	"t.role_ids, t.permissions::text, " +
	"(CASE WHEN d.outcome = 'applied' THEN $3::boolean ELSE t.restricted END)::text, " +
	"COALESCE((SELECT string_agg(room_id::text, ',' ORDER BY room_id) FROM joined), '') " +
	"FROM decision d LEFT JOIN target t ON true"

databaseAdminOutcomeFromText :: proc(text: string) -> (common.DatabaseAdminOutcome, bool) {
	switch text {
	case "applied":
		return .Applied, true
	case "not_admin":
		return .NotAdmin, true
	case "unknown_user":
		return .UnknownUser, true
	case "self":
		return .SelfTarget, true
	case "admin_target":
		return .AdminTarget, true
	case "last_admin":
		return .LastAdmin, true
	case "nickname_taken":
		return .NicknameTaken, true
	case "banned_target":
		return .BannedTarget, true
	case "not_permitted":
		return .NotPermitted, true
	case "outranked":
		return .Outranked, true
	case "reason_required":
		return .ReasonRequired, true
	case "same_account":
		return .SameAccount, true
	case "already_replaced":
		return .AlreadyReplaced, true
	}
	return .NotAdmin, false
}

databaseExecuteAdminUser :: proc(
	conn: pg.Conn,
	request: common.DatabaseAdminUserRequest,
) -> common.DatabaseQueryResponse {
	if request.action == .Ban && request.banned {
		return databaseExecuteAdminBan(conn, request)
	}
	return databaseRunAdminUserStatement(conn, request)
}

// A ban and its removals from encrypted rooms in one transaction (a savepoint inside the SQL
// tests' own). The statement's guards decide first; a refusal or a database error rolls back
// and changes nothing.
@(private = "file")
databaseExecuteAdminBan :: proc(
	conn: pg.Conn,
	request: common.DatabaseAdminUserRequest,
) -> common.DatabaseQueryResponse {
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	response := databaseRunAdminUserStatement(conn, request)
	result, isResult := response.result.(common.DatabaseAdminUserResult)
	if !response.success || !isResult || result.outcome != .Applied {
		databaseRoomLogRollback(conn, transaction)
		return response
	}
	failure, failed := databaseRoomLogRemoveBanned(conn, request, &result)
	if failed {
		databaseRoomLogRollback(conn, transaction)
		IPC__admin_user_result_deinit(result)
		return failure
	}
	if !databaseRoomLogCommit(conn, transaction) {
		IPC__admin_user_result_deinit(result)
		return databaseRoomLogRollbackFailed(conn, transaction)
	}
	return databaseSuccess(result)
}

// The one statement of an admin action on an account.
@(private = "file")
databaseRunAdminUserStatement :: proc(
	conn: pg.Conn,
	request: common.DatabaseAdminUserRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	targetParam := databaseIntParam(request.targetUserId)
	defer delete(targetParam)

	query: cstring
	flag: bool
	text: string
	#partial switch request.action {
	case .SetRole:
		query = DATABASE_ADMIN_SET_ROLE_SQL
		flag = request.isAdmin
	case .Rename:
		query = DATABASE_ADMIN_RENAME_SQL
		text = request.nickname
		flag = request.locked
	case .Kick:
		query = DATABASE_ADMIN_KICK_SQL
		text = request.reason
	case .StopVideo:
		query = DATABASE_ADMIN_STOP_VIDEO_SQL
		text = request.reason
	case .Ban:
		query = DATABASE_ADMIN_BAN_SQL
		flag = request.banned
		text = request.reason
	case .SetRestricted:
		query = DATABASE_ADMIN_SET_RESTRICTED_SQL
		flag = request.restricted
	case:
		// Role actions are DatabaseRoleRequests (database_roles.odin).
		return databaseErrorResponse(strings.clone("not an account admin action"))
	}
	flagParam := strings.clone_to_cstring(flag ? "true" : "false")
	defer delete(flagParam)
	textParam := strings.clone_to_cstring(text)
	defer delete(textParam)
	hiddenPattern := common.nameHiddenPattern()
	defer delete(hiddenPattern)

	// Every statement takes $1 and $2; the others take the flag and the text in the order
	// their SQL names them.
	params := make([dynamic][^]byte, 0, 5)
	defer delete(params)
	append(&params, transmute([^]byte)actorParam, transmute([^]byte)targetParam)
	#partial switch request.action {
	case .SetRole:
		append(&params, transmute([^]byte)flagParam)
	case .Rename:
		append(
			&params,
			transmute([^]byte)textParam,
			transmute([^]byte)flagParam,
			transmute([^]byte)hiddenPattern,
		)
	case .Kick, .StopVideo:
		append(&params, transmute([^]byte)textParam)
	case .Ban:
		append(&params, transmute([^]byte)flagParam, transmute([^]byte)textParam)
	case .SetRestricted:
		append(&params, transmute([^]byte)flagParam)
	}

	result := databaseExecParams(conn, query, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}

	outcomeText := databaseGetText(result, 0, 0)
	defer delete(outcomeText)
	outcome, outcomeOK := databaseAdminOutcomeFromText(outcomeText)
	if !outcomeOK {
		return databaseErrorResponse(strings.clone("database returned an unknown admin outcome"))
	}
	if outcome != .Applied {
		return databaseSuccess(common.DatabaseAdminUserResult{outcome = outcome})
	}
	adminResult, rowOK := databaseGetAdminUserRow(result, 0, request.action == .SetRestricted)
	if !rowOK {
		return databaseErrorResponse(strings.clone("database returned an invalid user ID"))
	}
	return databaseSuccess(adminResult)
}

// An Applied row of the admin statements (columns 1..12, see the file comment, and with
// addedRooms column 13, the Public rooms a lifted restriction joined) as an owned result.
// DATABASE_RESTRICTED_CHANGES_SQL (#116) returns the same columns. false for a row without a
// valid user ID, with nothing allocated.
databaseGetAdminUserRow :: proc(
	result: pg.Result,
	row: i32,
	addedRooms: bool,
) -> (
	common.DatabaseAdminUserResult,
	bool,
) {
	userID, userIDOK := databaseGetInt(result, row, 2)
	if !userIDOK {
		return {}, false
	}
	adminResult := common.DatabaseAdminUserResult {
		outcome = .Applied,
		changed = databaseGetBool(result, row, 1),
	}
	roleIDs := databaseGetText(result, row, 10)
	defer delete(roleIDs)
	mask, _ := databaseGetInt(result, row, 11)
	adminResult.user = common.UserSummary {
		id               = userID,
		nickname         = databaseGetText(result, row, 3),
		isAdmin          = databaseGetBool(result, row, 5),
		isBanned         = databaseGetBool(result, row, 6),
		encryptionKey    = databaseGetEncryptionKeyStatus(result, row, 9),
		roleIds          = databaseParseIDList(roleIDs),
		isRestricted     = databaseGetBool(result, row, 12),
	}
	adminResult.user.identityPublicKey = databaseGetIdentityPublicKey(result, row, 8)
	if addedRooms {
		added := databaseGetText(result, row, 13)
		defer delete(added)
		adminResult.addedRoomIDs = databaseParseIDList(added)
	}
	adminResult.permissions = common.serverPermissionsFromMask(i64(mask))
	adminResult.nicknameLocked = databaseGetBool(result, row, 4)
	adminResult.previousNickname = databaseGetText(result, row, 7)
	return adminResult, true
}
