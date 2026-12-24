package server

import "../common"
import "pg"

// The moderation log and the bans (protocol 46, migration 25, #113; common/moderation.odin).
//
// moderation_log has one row per action on an account or a role. The statement that makes the
// change writes it, in the CTE called `logged` of database_admin.odin and database_roles.odin,
// so that no action can go through without its entry; a refusal writes nothing, and so does a
// request that changes nothing, except a kick and a ban, which always do something to the
// account's sessions. The helpers in deploy/sql write theirs with a NULL actor. Any new action
// on accounts or roles must log itself the same way.
//
// Two reads: a page of the log for admins, and the bans there are for whoever may lift them.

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

// The requester ($1) as actor_user_id and actor_name.
DATABASE_MODERATION_ACTOR_SQL ::
	"$1::bigint, COALESCE((SELECT logged_actor.nickname FROM users logged_actor " +
	"WHERE logged_actor.id = $1::bigint), '')"

// A page of the log for an admin ($1; DATABASE_ACTOR_IS_ADMIN_SQL in the statement): at most $3
// rows with an ID below $2 (0 for the newest), newest first. Always one row at least: the first
// column says whether the requester is an admin, and the rest are NULL when there is no entry
// (or no admin). The masks are the stored ones, -1 for an admin's account.
DATABASE_MODERATION_LOG_SQL ::
	"WITH actor AS (SELECT " + DATABASE_ACTOR_IS_ADMIN_SQL + " AS ok) " +
	"SELECT a.ok::text, l.id::text, l.action::text, l.created_at::text, " +
	"COALESCE(l.actor_user_id, 0)::text, l.actor_name, COALESCE(l.target_user_id, 0)::text, " +
	"l.target_name, COALESCE(l.role_id, 0)::text, l.role_name, l.new_name, " +
	"l.name_locked::text, l.reason, l.permissions_before::text, l.permissions_after::text, " +
	"l.roles_added, l.roles_removed, l.place_before::text, l.place_after::text, " +
	"l.rooms_failed " +
	"FROM actor a LEFT JOIN LATERAL (SELECT * FROM moderation_log x " +
	"WHERE a.ok AND ($2::bigint = 0 OR x.id < $2::bigint) ORDER BY x.id DESC " +
	"LIMIT $3::integer) l ON true ORDER BY l.id DESC NULLS LAST"

// Adds the encrypted rooms $2 (bigint array) that still list the banned account $1, by the names
// they have, to the newest entry of its ban, if it has one. The ban's statement cannot know them:
// databaseRoomLogRemoveBanned runs this after it, in its transaction.
DATABASE_MODERATION_BAN_ROOMS_FAILED_SQL ::
	"UPDATE moderation_log l SET rooms_failed = (SELECT COALESCE(string_agg(r.name, ', ' " +
	"ORDER BY r.id), '') FROM rooms r WHERE r.id = ANY($2::bigint[])) WHERE l.id = (" +
	"SELECT x.id FROM moderation_log x JOIN users u ON u.id = x.target_user_id " +
	"WHERE x.target_user_id = $1::bigint AND x.action = " + DATABASE_MODERATION_BAN_SQL +
	" AND x.created_at >= u.banned_at ORDER BY x.id DESC LIMIT 1)"

// The banned accounts the requester ($1) may see, for a holder of BanMembers: at most $2, the
// newest ban first. Who banned the account is the newest Ban entry since banned_at (a second ban
// keeps the time and replaces the reason); a ban made in SQL has none. Always one row at least,
// like the page above. Columns: allowed, the account, the reason, when, who and their name.
DATABASE_LIST_BANS_SQL ::
	"WITH actor AS (SELECT ((" + DATABASE_ACTOR_PERMISSIONS_SQL + " & " +
	DATABASE_PERMISSION_BAN_MEMBERS_SQL + ") <> 0) AS ok) " +
	"SELECT a.ok::text, b.id::text, b.ban_reason, b.banned_at::text, " +
	"COALESCE(l.actor_user_id, 0)::text, COALESCE(l.actor_name, '') " +
	"FROM actor a LEFT JOIN LATERAL (SELECT u.id, u.ban_reason, u.banned_at FROM users u " +
	"WHERE a.ok AND u.banned_at IS NOT NULL AND " + DATABASE_ACTOR_SEES_OPEN_SQL + "u.id" +
	DATABASE_ACTOR_SEES_CLOSE_SQL + " ORDER BY u.banned_at DESC, u.id DESC LIMIT $2::integer) b " +
	"ON true LEFT JOIN LATERAL (SELECT x.actor_user_id, x.actor_name FROM moderation_log x " +
	"WHERE x.target_user_id = b.id AND x.action = " + DATABASE_MODERATION_BAN_SQL +
	" AND x.created_at >= b.banned_at ORDER BY x.id DESC LIMIT 1) l ON true " +
	"ORDER BY b.banned_at DESC NULLS LAST, b.id DESC"

databaseExecuteModerationRequest :: proc(
	conn: pg.Conn,
	request: common.DatabaseModerationRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	most := request.action == .Log ? common.MODERATION_LOG_PAGE_MAX : common.ADMIN_BANS_MAX
	limit := request.limit > 0 ? min(request.limit, most) : most
	// One row more than asked for tells whether there are older ones.
	limitParam := databaseIntParam(limit + 1)
	defer delete(limitParam)
	beforeParam := databaseIntParam(max(request.beforeId, 0))
	defer delete(beforeParam)

	result: pg.Result
	switch request.action {
	case .Log:
		params := [?][^]byte {
			transmute([^]byte)actorParam,
			transmute([^]byte)beforeParam,
			transmute([^]byte)limitParam,
		}
		result = databaseExecParams(conn, DATABASE_MODERATION_LOG_SQL, params[:])
	case .Bans:
		params := [?][^]byte{transmute([^]byte)actorParam, transmute([^]byte)limitParam}
		result = databaseExecParams(conn, DATABASE_LIST_BANS_SQL, params[:])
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
	}
}
