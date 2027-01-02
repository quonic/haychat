package server

import "../common"
import "pg"

// The moderation log and the bans (protocol 47, migration 25, #113; common/moderation.odin).
//
// moderation_log has one row per action on an account or a role. The statement that makes the
// change writes it, in the CTE called `logged` of database_admin.odin and database_roles.odin,
// so that no action can go through without its entry; a refusal writes nothing, and so does a
// request that changes nothing, except a kick, a video stop and a ban, which always do something
// to the account's sessions. The helpers in deploy/sql write theirs with a NULL actor. Any new
// action on accounts or roles must log itself the same way. The statements that make an account
// from an invite code log the roles it gives (protocol 51, #303,
// DATABASE_MODERATION_INVITE_ROLES_*).
//
// Two reads, both in pages: the log, or one person's part of it, for admins, and the bans there
// are for whoever may lift them.

// The common.ModerationAction values as SQL literals, pinned by
// testModerationActionLiteralsMatchTheEnum.
DATABASE_MODERATION_GRANT_ADMIN_SQL :: "1"
DATABASE_MODERATION_REVOKE_ADMIN_SQL :: "2"
DATABASE_MODERATION_RENAME_SQL :: "3"
DATABASE_MODERATION_KICK_SQL :: "4"
DATABASE_MODERATION_BAN_SQL :: "5"
DATABASE_MODERATION_UNBAN_SQL :: "6"
DATABASE_MODERATION_RESTRICT_SQL :: "7"
DATABASE_MODERATION_UNRESTRICT_SQL :: "8"
DATABASE_MODERATION_CREATE_ROLE_SQL :: "9"
DATABASE_MODERATION_EDIT_ROLE_SQL :: "10"
DATABASE_MODERATION_DELETE_ROLE_SQL :: "11"
DATABASE_MODERATION_MOVE_ROLE_SQL :: "12"
DATABASE_MODERATION_SET_ROLES_SQL :: "13"
DATABASE_MODERATION_INVITE_ROLES_SQL :: "14"
DATABASE_MODERATION_STOP_VIDEO_SQL :: "15"
DATABASE_MODERATION_REPLACE_ACCOUNT_SQL :: "16"

// The entries that ban their target: a ban, and (protocol 61, #467) a new account in its place.
DATABASE_MODERATION_BANS_SQL ::
	"(" + DATABASE_MODERATION_BAN_SQL + ", " + DATABASE_MODERATION_REPLACE_ACCOUNT_SQL + ")"

// The requester ($1) as actor_user_id and actor_name.
DATABASE_MODERATION_ACTOR_SQL ::
	"$1::bigint, COALESCE((SELECT logged_actor.nickname FROM users logged_actor " +
	"WHERE logged_actor.id = $1::bigint), '')"

// The entry for the roles that a new account got from its invite code, a CTE that follows
// `inserted` (the account's id) and `granted` (user_id and role_id of the roles it did not have),
// built as
//
//   DATABASE_MODERATION_INVITE_ROLES_OPEN_SQL + name + DATABASE_MODERATION_INVITE_ROLES_CODE_SQL +
//   code + DATABASE_MODERATION_INVITE_ROLES_CLOSE_SQL
//
// where name is the account's and code the invite's ID, both scalar. The actor is whoever made the
// code, NULL for one made in SQL. A code without roles, or whose roles are all gone, writes
// nothing. The permissions before are those of the snapshot: none, unless the account was a
// keyless one that this key claimed.
DATABASE_MODERATION_INVITE_ROLES_OPEN_SQL ::
	"logged_roles AS (INSERT INTO moderation_log (action, target_user_id, target_name, " +
	"actor_user_id, actor_name, permissions_before, permissions_after, roles_added) SELECT " +
	DATABASE_MODERATION_INVITE_ROLES_SQL + ", x.user_id, "
DATABASE_MODERATION_INVITE_ROLES_CODE_SQL ::
	", maker.id, COALESCE(maker.nickname, ''), x.before, x.before | x.mask, x.names FROM (" +
	"SELECT g.user_id, bit_or(r.permissions) AS mask, " +
	"string_agg(r.name, ', ' ORDER BY r.position) AS names, " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "g.user_id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	" AS before FROM granted g JOIN server_roles r ON r.id = g.role_id GROUP BY g.user_id) x " +
	"LEFT JOIN invites made ON made.id = "
DATABASE_MODERATION_INVITE_ROLES_CLOSE_SQL ::
	" LEFT JOIN users maker ON maker.id = made.created_by_user_id), "

// A page of the log for an admin ($1; DATABASE_ACTOR_IS_ADMIN_SQL in the statement): at most $3
// rows with an ID below $2 (0 for the newest), newest first, of those about account $4 and by
// account $5 (0 for anybody, protocol 51, #303). An entry of a replaced account (protocol 61) is
// about the new one too. moderation_log_by_target, moderation_log_by_new_user and
// moderation_log_by_actor serve one person's page. Always one row at least: the first
// column says whether the requester is an admin, and the rest are NULL when there is no entry
// (or no admin). The masks are the stored ones, -1 for an admin's account.
DATABASE_MODERATION_LOG_SQL ::
	"WITH actor AS (SELECT " + DATABASE_ACTOR_IS_ADMIN_SQL + " AS ok) " +
	"SELECT a.ok::text, l.id::text, l.action::text, l.created_at::text, " +
	"COALESCE(l.actor_user_id, 0)::text, l.actor_name, COALESCE(l.target_user_id, 0)::text, " +
	"l.target_name, COALESCE(l.role_id, 0)::text, l.role_name, l.new_name, " +
	"l.name_locked::text, l.reason, l.permissions_before::text, l.permissions_after::text, " +
	"l.roles_added, l.roles_removed, l.place_before::text, l.place_after::text, " +
	"l.rooms_failed, COALESCE(l.new_user_id, 0)::text, l.new_user_name, l.rooms_added::text " +
	"FROM actor a LEFT JOIN LATERAL (SELECT * FROM moderation_log x " +
	"WHERE a.ok AND ($2::bigint = 0 OR x.id < $2::bigint) " +
	"AND ($4::bigint = 0 OR x.target_user_id = $4::bigint OR x.new_user_id = $4::bigint) " +
	"AND ($5::bigint = 0 OR x.actor_user_id = $5::bigint) ORDER BY x.id DESC " +
	"LIMIT $3::integer) l ON true ORDER BY l.id DESC NULLS LAST"

// Adds the encrypted rooms $2 (bigint array) that still list the banned account $1, by the names
// they have, to the newest entry of its ban, if it has one. The ban's statement cannot know them:
// databaseRoomLogRemoveBanned runs this after it, in its transaction.
DATABASE_MODERATION_BAN_ROOMS_FAILED_SQL ::
	"UPDATE moderation_log l SET rooms_failed = (SELECT COALESCE(string_agg(r.name, ', ' " +
	"ORDER BY r.id), '') FROM rooms r WHERE r.id = ANY($2::bigint[])) WHERE l.id = (" +
	"SELECT x.id FROM moderation_log x JOIN users u ON u.id = x.target_user_id " +
	"WHERE x.target_user_id = $1::bigint AND x.action IN " + DATABASE_MODERATION_BANS_SQL +
	" AND x.created_at >= u.banned_at ORDER BY x.id DESC LIMIT 1)"

// The banned accounts the requester ($1) may see, for a holder of BanMembers: at most $2 with an
// ID below $3 (0 for the first page), the highest ID first (common.ServerAdminBansPayload says
// why). Who banned the account is the newest Ban entry since banned_at (a second ban keeps the
// time and replaces the reason); a ban made in SQL has none. Always one row at least, like the
// page above. Columns: allowed, the account, the reason, when, who and their name.
DATABASE_LIST_BANS_SQL ::
	"WITH actor AS (SELECT ((" + DATABASE_ACTOR_PERMISSIONS_SQL + " & " +
	DATABASE_PERMISSION_BAN_MEMBERS_SQL + ") <> 0) AS ok) " +
	"SELECT a.ok::text, b.id::text, b.ban_reason, b.banned_at::text, " +
	"COALESCE(l.actor_user_id, 0)::text, COALESCE(l.actor_name, '') " +
	"FROM actor a LEFT JOIN LATERAL (SELECT u.id, u.ban_reason, u.banned_at FROM users u " +
	"WHERE a.ok AND u.banned_at IS NOT NULL AND ($3::bigint = 0 OR u.id < $3::bigint) AND " +
	DATABASE_ACTOR_SEES_OPEN_SQL + "u.id" + DATABASE_ACTOR_SEES_CLOSE_SQL +
	" ORDER BY u.id DESC LIMIT $2::integer) b " +
	"ON true LEFT JOIN LATERAL (SELECT x.actor_user_id, x.actor_name FROM moderation_log x " +
	"WHERE x.target_user_id = b.id AND x.action IN " + DATABASE_MODERATION_BANS_SQL +
	" AND x.created_at >= b.banned_at ORDER BY x.id DESC LIMIT 1) l ON true " +
	"ORDER BY b.id DESC NULLS LAST"

// The newest accounts whose day is known, for an admin ($1): at most $2 (protocol 61, #467). Always
// one row at least, like the pages above. Columns: allowed, the account, and when it was made.
DATABASE_NEW_ACCOUNTS_SQL ::
	"WITH actor AS (SELECT " + DATABASE_ACTOR_IS_ADMIN_SQL + " AS ok) " +
	"SELECT a.ok::text, n.id::text, n.created_at::text FROM actor a LEFT JOIN LATERAL (" +
	"SELECT u.id, u.created_at FROM users u WHERE a.ok AND u.created_at IS NOT NULL " +
	"ORDER BY u.id DESC LIMIT $2::integer) n ON true ORDER BY n.id DESC NULLS LAST"

databaseExecuteModerationRequest :: proc(
	conn: pg.Conn,
	request: common.DatabaseModerationRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	most: int
	switch request.action {
	case .Log:
		most = common.MODERATION_LOG_PAGE_MAX
	case .Bans:
		most = common.ADMIN_BANS_PAGE_MAX
	case .NewAccounts:
		most = common.ADMIN_NEW_ACCOUNTS_MAX
	}
	limit := request.limit > 0 ? min(request.limit, most) : most
	// One row more than asked for tells whether there are older ones.
	limitParam := databaseIntParam(limit + 1)
	defer delete(limitParam)
	beforeParam := databaseIntParam(max(request.beforeId, 0))
	defer delete(beforeParam)

	result: pg.Result
	switch request.action {
	case .Log:
		targetParam := databaseIntParam(max(request.filter.targetUserId, 0))
		defer delete(targetParam)
		byParam := databaseIntParam(max(request.filter.actorUserId, 0))
		defer delete(byParam)
		params := [?][^]byte {
			transmute([^]byte)actorParam,
			transmute([^]byte)beforeParam,
			transmute([^]byte)limitParam,
			transmute([^]byte)targetParam,
			transmute([^]byte)byParam,
		}
		result = databaseExecParams(conn, DATABASE_MODERATION_LOG_SQL, params[:])
	case .Bans:
		params := [?][^]byte {
			transmute([^]byte)actorParam,
			transmute([^]byte)limitParam,
			transmute([^]byte)beforeParam,
		}
		result = databaseExecParams(conn, DATABASE_LIST_BANS_SQL, params[:])
	case .NewAccounts:
		params := [?][^]byte{transmute([^]byte)actorParam, transmute([^]byte)limitParam}
		result = databaseExecParams(conn, DATABASE_NEW_ACCOUNTS_SQL, params[:])
	}
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	moderation := common.DatabaseModerationResult {
		permitted = databaseGetBool(result, 0, 0),
	}
	if !moderation.permitted {
		return databaseSuccess(moderation)
	}
	rows := pg.n_tuples(result)
	if pg.get_is_null(result, 0, 1) {
		rows = 0
	}
	if int(rows) > limit {
		rows = i32(limit)
		moderation.hasMore = true
	}
	switch request.action {
	case .Log:
		moderation.entries = make([dynamic]common.ModerationLogEntry, 0, int(rows))
		for row in 0 ..< rows {
			append(&moderation.entries, databaseGetModerationLogEntry(result, row))
		}
	case .Bans:
		moderation.bans = make([dynamic]common.AdminBan, 0, int(rows))
		for row in 0 ..< rows {
			append(
				&moderation.bans,
				common.AdminBan {
					userId = databaseGetIntOrZero(result, row, 1),
					reason = databaseGetText(result, row, 2),
					bannedAt = databaseGetText(result, row, 3),
					bannedByUserId = databaseGetIntOrZero(result, row, 4),
					bannedByName = databaseGetText(result, row, 5),
				},
			)
		}
	case .NewAccounts:
		moderation.newAccounts = make([dynamic]common.AdminNewAccount, 0, int(rows))
		for row in 0 ..< rows {
			append(
				&moderation.newAccounts,
				common.AdminNewAccount {
					userId = databaseGetIntOrZero(result, row, 1),
					createdAt = databaseGetText(result, row, 2),
				},
			)
		}
	}
	return databaseSuccess(moderation)
}

// One entry in DATABASE_MODERATION_LOG_SQL's column order. Owned strings.
@(private = "file")
databaseGetModerationLogEntry :: proc(
	result: pg.Result,
	row: i32,
) -> common.ModerationLogEntry {
	action := databaseGetIntOrZero(result, row, 2)
	return common.ModerationLogEntry {
		id = databaseGetIntOrZero(result, row, 1),
		action = action > 0 && action <= 255 ? common.ModerationAction(action) : .Unknown,
		createdAt = databaseGetText(result, row, 3),
		actorUserId = databaseGetIntOrZero(result, row, 4),
		actorName = databaseGetText(result, row, 5),
		targetUserId = databaseGetIntOrZero(result, row, 6),
		targetName = databaseGetText(result, row, 7),
		roleId = databaseGetIntOrZero(result, row, 8),
		roleName = databaseGetText(result, row, 9),
		newName = databaseGetText(result, row, 10),
		nameLocked = databaseGetBool(result, row, 11),
		reason = databaseGetText(result, row, 12),
		permissionsBefore = common.serverPermissionsFromMask(
			i64(databaseGetIntOrZero(result, row, 13)),
		),
		permissionsAfter = common.serverPermissionsFromMask(
			i64(databaseGetIntOrZero(result, row, 14)),
		),
		rolesAdded = databaseGetText(result, row, 15),
		rolesRemoved = databaseGetText(result, row, 16),
		placeBefore = databaseGetIntOrZero(result, row, 17),
		placeAfter = databaseGetIntOrZero(result, row, 18),
		roomsFailed = databaseGetText(result, row, 19),
		newUserId = databaseGetIntOrZero(result, row, 20),
		newUserName = databaseGetText(result, row, 21),
		roomsAdded = databaseGetIntOrZero(result, row, 22),
	}
}
