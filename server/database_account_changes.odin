package server

import "../common"
import "core:slice"
import "core:strings"
import "pg"

// Accounts and roles changed in the database rather than through the router (#75): an
// operator's SQL that gives or takes a role (deploy/sql/make-admin.sql), edits or deletes one,
// bans or unbans an account, or renames it or locks its name. The change notifications of
// migration 23 (database_notifications.odin) name the rows, the router asks for them here, and
// router_known_accounts.odin tells the clients what a client-made change would have told them.
//
// SQL changes only the rows it names, while the router's own actions also change what follows
// from them. databaseExecuteAccountChanges completes the change in one transaction before the
// router announces it:
//
// - Role rooms (protocol 24): each account joins every Role room one of its roles gives access
//   to and leaves the others, as DATABASE_SET_USER_ROLES_SQL does for one account.
// - Encrypted rooms (protocol 32, 33): an account that is banned, and that the router did not
//   count as banned, leaves them as it does after a client's ban (databaseRoomLogRemoveBanned).
//
// Both find nothing to do when the change was the router's own or was applied before, so a
// repeated notification changes nothing.
//
// Reading at startup (databaseExecuteKnownAccounts) completes nothing: what was changed while
// no server was running is taken as it is.

// Every account, for the router's first read and each resync; DATABASE_LIST_ROLES_SQL reads the
// roles. A change that lands between the two is notified like any other: the listener is
// listening before each resync.
DATABASE_KNOWN_ACCOUNTS_SQL ::
	"SELECT u.id::text, u.nickname, u.nickname_locked::text, (u.banned_at IS NOT NULL)::text, " +
	"COALESCE((SELECT string_agg(usr.role_id::text, ',' ORDER BY usr.role_id) " +
	"FROM user_server_roles usr WHERE usr.user_id = u.id), ''), " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "u.id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	"::text FROM users u ORDER BY u.id"

// The roles of $1 (a bigint array literal) that exist.
DATABASE_CHANGED_ROLES_SQL ::
	"SELECT " + DATABASE_ROLE_COLUMNS_SQL + " FROM server_roles r " +
	"WHERE r.id = ANY($1::bigint[]) ORDER BY r.position, r.id"

// $1 the accounts, $2 the roles whose holders count too. Brings their Role room memberships in
// line with their roles and returns what it changed (DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL).
// A deleted role's former holders are in $1: the cascade of their user_server_roles rows
// notified them.
DATABASE_RECONCILE_ROLE_ROOMS_SQL ::
	"WITH scope AS (SELECT u.id FROM users u WHERE u.id = ANY($1::bigint[]) " +
	"OR u.id IN (SELECT user_id FROM user_server_roles WHERE role_id = ANY($2::bigint[]))), " +
	"role_rooms AS (SELECT r.id AS room_id, s.id AS user_id, " +
	"EXISTS (SELECT 1 FROM room_access_roles ar JOIN user_server_roles h " +
	"ON h.role_id = ar.role_id WHERE ar.room_id = r.id AND h.user_id = s.id) AS holds, " +
	"EXISTS (SELECT 1 FROM room_members m WHERE m.room_id = r.id AND m.user_id = s.id) " +
	"AS is_member FROM rooms r CROSS JOIN scope s WHERE r.access = 4), " +
	"changes AS (SELECT room_id, user_id, holds AS joined FROM role_rooms " +
	"WHERE holds <> is_member), " +
	"joined_rooms AS (INSERT INTO room_members (room_id, user_id) " +
	"SELECT room_id, user_id FROM changes WHERE joined ON CONFLICT DO NOTHING), " +
	"left_rooms AS (DELETE FROM room_members m USING changes c " +
	"WHERE m.room_id = c.room_id AND m.user_id = c.user_id AND NOT c.joined), " +
	"unmarked AS (DELETE FROM room_read_markers k USING changes c " +
	"WHERE k.room_id = c.room_id AND k.user_id = c.user_id AND NOT c.joined) " +
	"SELECT " + DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL

// The same accounts as they are now, by ID: the admin statements' columns
// (databaseGetAdminUserRow) and the ban reason (column 13).
DATABASE_CHANGED_ACCOUNTS_SQL ::
	"WITH target AS (" + DATABASE_CHANGED_ACCOUNT_SQL + "WHERE u.id = ANY($1::bigint[]) " +
	"OR u.id IN (SELECT user_id FROM user_server_roles WHERE role_id = ANY($2::bigint[]))) " +
	"SELECT " + DATABASE_CHANGED_ACCOUNT_COLUMNS_SQL + ", t.ban_reason " +
	"FROM target t ORDER BY t.id"

databaseExecuteKnownAccounts :: proc(conn: pg.Conn) -> common.DatabaseQueryResponse {
	accounts := databaseExecParams(conn, DATABASE_KNOWN_ACCOUNTS_SQL, nil)
	if accounts == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(accounts)
	if pg.result_status(accounts) != .Tuples_OK {
		return databaseResultError(&accounts)
	}
	roles := databaseExecParams(conn, DATABASE_LIST_ROLES_SQL, nil)
	if roles == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(roles)
	if pg.result_status(roles) != .Tuples_OK {
		return databaseResultError(&roles)
	}

	known := common.DatabaseKnownAccountsResult {
		accounts = make([dynamic]common.DatabaseAccountState, 0, pg.n_tuples(accounts)),
		roles    = make([dynamic]common.RoleSummary, 0, pg.n_tuples(roles)),
	}
	for row in 0 ..< pg.n_tuples(accounts) {
		userID, userIDOK := databaseGetInt(accounts, row, 0)
		if !userIDOK {
			continue
		}
		roleIDs := databaseGetText(accounts, row, 4)
		defer delete(roleIDs)
		mask, _ := databaseGetInt(accounts, row, 5)
		append(
			&known.accounts,
			common.DatabaseAccountState {
				userId = userID,
				nickname = databaseGetText(accounts, row, 1),
				nicknameLocked = databaseGetBool(accounts, row, 2),
				isBanned = databaseGetBool(accounts, row, 3),
				roleIds = databaseParseIDList(roleIDs),
				permissions = common.serverPermissionsFromMask(i64(mask)),
			},
		)
	}
	databaseAppendRoleSummaries(roles, &known.roles)
	return databaseSuccess(known)
}

databaseExecuteAccountChanges :: proc(
	conn: pg.Conn,
	request: common.DatabaseAccountChangesRequest,
) -> common.DatabaseQueryResponse {
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	changes: common.DatabaseAccountChangesResult
	failure, failed := databaseReadAccountChanges(conn, request, &changes)
	if !failed && !databaseRoomLogCommit(conn, transaction) {
		failure, failed = databaseConnectionError(conn), true
	}
	if failed {
		databaseRoomLogRollback(conn, transaction)
		IPC__account_changes_result_deinit(changes)
		return failure
	}
	return databaseSuccess(changes)
}

// The statements of databaseExecuteAccountChanges, inside its transaction. changes owns
// whatever was read, also when failed.
@(private = "file")
databaseReadAccountChanges :: proc(
	conn: pg.Conn,
	request: common.DatabaseAccountChangesRequest,
	changes: ^common.DatabaseAccountChangesResult,
) -> (
	failure: common.DatabaseQueryResponse,
	failed: bool,
) {
	userIDsParam := databaseIntArrayParam(request.userIds[:])
	defer delete(userIDsParam)
	roleIDsParam := databaseIntArrayParam(request.roleIds[:])
	defer delete(roleIDsParam)
	params := [2][^]byte{transmute([^]byte)userIDsParam, transmute([^]byte)roleIDsParam}

	roles := databaseExecParams(conn, DATABASE_CHANGED_ROLES_SQL, params[1:])
	if roles == nil {
		return databaseConnectionError(conn), true
	}
	defer pg.clear(roles)
	if pg.result_status(roles) != .Tuples_OK {
		return databaseResultError(&roles), true
	}
	databaseAppendRoleSummaries(roles, &changes.roles)
	for roleID in request.roleIds {
		exists := false
		for role in changes.roles {
			exists ||= role.id == roleID
		}
		if !exists {
			append(&changes.deletedRoleIds, roleID)
		}
	}

	reconciled := databaseExecParams(conn, DATABASE_RECONCILE_ROLE_ROOMS_SQL, params[:])
	if reconciled == nil {
		return databaseConnectionError(conn), true
	}
	defer pg.clear(reconciled)
	if pg.result_status(reconciled) != .Tuples_OK || pg.n_tuples(reconciled) != 1 {
		return databaseResultError(&reconciled), true
	}
	memberships := databaseGetText(reconciled, 0, 0)
	defer delete(memberships)
	databaseParseRoleRoomChanges(memberships, &changes.membershipChanges)

	accounts := databaseExecParams(conn, DATABASE_CHANGED_ACCOUNTS_SQL, params[:])
	if accounts == nil {
		return databaseConnectionError(conn), true
	}
	defer pg.clear(accounts)
	if pg.result_status(accounts) != .Tuples_OK {
		return databaseResultError(&accounts), true
	}
	for row in 0 ..< pg.n_tuples(accounts) {
		account, accountOK := databaseGetAdminUserRow(accounts, row, false)
		if !accountOK {
			return databaseErrorResponse(strings.clone("database returned an invalid user ID")),
				true
		}
		append(
			&changes.accounts,
			common.DatabaseAccountChange {
				account = account,
				banReason = databaseGetText(accounts, row, 13),
			},
		)
	}

	for &change in changes.accounts {
		userID := change.account.user.id
		if !change.account.user.isBanned || slice.contains(request.bannedUserIds[:], userID) {
			continue
		}
		failure, failed = databaseRoomLogRemoveBanned(
			conn,
			common.DatabaseAdminUserRequest {
				action = .Ban,
				targetUserId = userID,
				serverIdentityPublicKey = request.serverIdentityPublicKey,
			},
			&change.account,
			asOperator = true,
		)
		if failed {
			return
		}
	}
	return {}, false
}

@(private = "file")
databaseAppendRoleSummaries :: proc(
	result: pg.Result,
	roles: ^[dynamic]common.RoleSummary,
) {
	for row in 0 ..< pg.n_tuples(result) {
		if role, ok := databaseGetRoleSummary(result, row, 0); ok {
			append(roles, role)
		}
	}
}
