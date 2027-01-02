package server

import "../common"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "pg"

DATABASE_CONNECT_TIMEOUT_SECONDS :: 5

DatabaseConnectDBProc :: #type proc "cdecl" (conninfo: cstring) -> pg.Conn
DatabaseConnectionStatusProc :: #type proc "cdecl" (conn: pg.Conn) -> pg.Connection_Status
DatabaseConnectionErrorProc :: #type proc "cdecl" (conn: pg.Conn) -> cstring
DatabaseConnectionFinishProc :: #type proc "cdecl" (conn: pg.Conn)

// What the moderation log says of an admin account claimed with HAYCHAT_ADMIN_PUBLIC_KEY.
DATABASE_ADMIN_KEY_CLAIM_REASON :: "signed in with HAYCHAT_ADMIN_PUBLIC_KEY"

// `claimed_admin` of the statement below, on its own: one more concatenation there is more than the
// compiler nests.
@(private = "file")
DATABASE_CLAIMED_ADMIN_CTE_SQL ::
	"claimed_admin AS (INSERT INTO moderation_log (action, target_user_id, target_name, " +
	"reason, permissions_after) SELECT " + DATABASE_MODERATION_GRANT_ADMIN_SQL +
	", inserted.id, $1::text, '" + DATABASE_ADMIN_KEY_CLAIM_REASON + "', -1 FROM inserted " +
	"WHERE EXISTS (SELECT 1 FROM user_server_roles usr JOIN server_roles sr " +
	"ON sr.id = usr.role_id WHERE usr.user_id = inserted.id AND sr.builtin)), "

// The same of `logged_roles`: the roles an approved request's code gave the account (#303).
@(private = "file")
DATABASE_IDENTITY_INVITE_ROLES_CTE_SQL ::
	DATABASE_MODERATION_INVITE_ROLES_OPEN_SQL + "$1::text" +
	DATABASE_MODERATION_INVITE_ROLES_CODE_SQL + "(SELECT invite_id FROM approved)" +
	DATABASE_MODERATION_INVITE_ROLES_CLOSE_SQL

// What a display name is compared by, so that two people have not the same name to the eye (#304):
// without the characters that show nothing (the pattern is common.nameHiddenPattern), with
// letters, spaces and widths that are written in several ways written in one (NFKC), and in lower
// case. Letters of two scripts that look alike (Latin and Cyrillic a) stay different.
//
// The lower case is PostgreSQL's own (pg_c_utf8, new in version 17), not the database's: with
// LOCALE 'C' only a to z have one, and a Turkish one makes a dotless i of I.
//
// Built as OPEN + the name + PATTERN + the pattern's parameter + CLOSE. Names from before may be
// alike by this rule, so no index asks for it: each statement does that gives somebody a new name.
DATABASE_NAME_KEY_OPEN_SQL :: "lower(normalize(regexp_replace("
DATABASE_NAME_KEY_PATTERN_SQL :: "::text, "
DATABASE_NAME_KEY_CLOSE_SQL :: "::text, '', 'g'), NFKC) COLLATE \"pg_c_utf8\")"

// The identity statement's `existing`, below. Making the key of every name takes a tenth of a
// second with 100,000 accounts, so it is done only for a sign-in that could give an account a new
// name.
@(private = "file")
DATABASE_EXISTING_NAME_CTE_SQL ::
	"existing AS (SELECT id, nickname FROM users WHERE $1::text <> '' " +
	"AND ((SELECT ok FROM may_create) OR EXISTS (SELECT 1 FROM by_key)) " +
	"AND NOT EXISTS (SELECT 1 FROM by_key WHERE nickname = $1 OR nickname_locked OR banned " +
	"OR NOT $6::boolean) " +
	"AND id NOT IN (SELECT id FROM by_key) AND " + DATABASE_NAME_KEY_OPEN_SQL + "nickname" +
	DATABASE_NAME_KEY_PATTERN_SQL + "$8" + DATABASE_NAME_KEY_CLOSE_SQL + " = " +
	DATABASE_NAME_KEY_OPEN_SQL + "$1" + DATABASE_NAME_KEY_PATTERN_SQL + "$8" +
	DATABASE_NAME_KEY_CLOSE_SQL + "), "

// Binds a client identity key to a nickname. The key is the identity; the nickname is the
// account's current display name. One statement, so the checks and the write cannot race:
//
// - The key owns an account (`by_key`) under this nickname: resolve to it.
// - The key owns an account under another nickname: without $6 it keeps its own (protocol 50,
//   #86: ClientSignInClaims.renameAccount). With $6 `renamed` renames it when no other account
//   holds the new nickname, and returns no row (a refused login) when one does.
// - The key owns no account: `inserted` creates one, or claims the nickname's keyless account.
//   A keyless account can be claimed only when it holds no server roles; privileged keyless
//   accounts (such as the seeded admin) can only be claimed by HAYCHAT_ADMIN_PUBLIC_KEY ($3).
//   A nickname bound to another key is refused.
//
// #304: $1 is the name without what does not show (common.nameCleaned), '' when no display name is
// left of it, and $7 the name as the client sent it. `existing` is every other account whose name
// looks the same (DATABASE_NAME_KEY_OPEN_SQL, $8), so a new name must differ from all of them; an
// account that signs in under the name it has is not compared, and neither is a claim of a keyless
// account by exactly its name, which makes no new one. A name from before the rule becomes its
// cleaned one at the next sign-in with $6, so once its user changes it or asks for it, or stays
// when there is none or somebody else has it: nobody is locked out by a name they already had.
//
// Whoever claims an account that holds the admin role is an admin from then on, which nobody
// gave them in a client: `claimed_admin` writes it to the moderation log as an operator's grant
// (protocol 47, #113). It happens once, since the account has a key after it.
//
// An account created by this statement joins every Public room (protocol 15) in the same
// statement, so it can chat as soon as it authenticates; invite rooms take only whom a member
// or an admin adds. `existing` reads the snapshot from
// before the write, so only a brand-new nickname joins; a rename, a returning account, or a
// claimed account keeps whatever membership it had. The membership insert reads from
// `inserted`, which is empty when the key already owns an account or the identity is not
// claimable, so a refused login joins nothing.
//
// The final select also reports whether the resolved account holds the `admin` server role,
// for ServerAuthSuccess.isAdmin. user_server_roles is not written here, so the statement's
// snapshot is current: a claimed seeded admin reads true, a brand-new account false.
//
// Admin actions (migration 3, protocol 14): a key whose account has nickname_locked set (an
// admin renamed it) is never renamed here; it resolves to its account under the locked name,
// whatever the client asked for. A banned account is never renamed either, and resolves with
// its ban, which the router turns into a refused sign-in. users is not written for either, and
// a claimed keyless account's lock and ban come from the statement's snapshot, so they read
// right too.
//
// Registration (protocol 25, migration 13, #43 G1): a key without an account gets one only
// when `may_create` holds: it is HAYCHAT_ADMIN_PUBLIC_KEY ($3, D15: never restricted, never
// pending, in every mode), it has an approved sign-up request (D14: the account takes the
// request's code's roles, which `logged_roles` writes to the moderation log by the code's maker
// (#303), its restriction and its room, and Role rooms of those roles, and the
// request is deleted), or the server is Open and the client did not ask to register ($4).
// Otherwise nothing is written and the needs_registration column is true, which the router
// answers with ServerRegistrationRequired (the key's request status and a decline's reason in
// the last columns). Claiming a keyless account by nickname needs `may_create` too. A
// restricted account (D11) never joins Public rooms here; the approved code's room joins only
// while it is still an unencrypted invite room.
//
// #115: an approved request whose code is restricted to a room that is gone or no longer an
// unencrypted Member or Admin invite room does not count (outside HAYCHAT_ADMIN_PUBLIC_KEY), so
// no restricted account without rooms is created. When nothing else lets the key in, `stale`
// declines that request with the server's reason ($5, common.REGISTRATION_ROOM_GONE_REASON) and
// the status and reason columns report the decline, which the router answers like an
// approver's (D16). #165: the last columns are that declined request (NULL otherwise) and the
// pending count, so the router tells approvers of the decline as it does of an approver's.
//
// The statement always returns exactly one row; the account columns are NULL when the identity
// did not resolve. A key that owns an account resolves to it whatever the mode and $4 say.
//
// Columns: user ID, whether this was a rename, the nickname before the rename, whether the
// account is an admin, its nickname after this login, whether that nickname is locked, whether
// the account is banned, the ban reason, (protocol 23) the account's effective server
// permission mask (database_roles.odin; for a new account also its code's roles' bits, which
// the subquery's snapshot does not see), and (protocol 25) needs_registration, the
// registration mode, the key's request status (0 none), a decline's reason and whether the
// account is restricted, (protocol 27, D18) the account's stored attachment bytes, and (#102)
// whether this sign-in created (or claimed) the account and then its role IDs (comma
// separated, empty unless created), and (#165) the request `stale` declined in
// DATABASE_REQUEST_COLUMNS_SQL order and the pending count (0 without a decline).
DATABASE_RESOLVE_USER_IDENTITY_SQL ::
	"WITH settings AS (SELECT COALESCE((SELECT registration_mode FROM server_settings " +
	"WHERE id = 1), 1) AS mode), " +
	"by_key AS (SELECT id, nickname, nickname_locked, banned_at IS NOT NULL AS banned, " +
	"restricted FROM users WHERE public_key = decode($2, 'hex')), " +
	"admin_key AS (SELECT ($3::text <> '' AND decode($2, 'hex') = decode(NULLIF($3::text, ''), " +
	"'hex')) AS ok), " +
	"request AS (SELECT rr.id, rr.status, rr.decision_reason, rr.invite_id " +
	"FROM registration_requests rr WHERE rr.public_key = decode($2, 'hex') " +
	"AND NOT EXISTS (SELECT 1 FROM by_key)), " +
	"approved AS (SELECT q.id, q.invite_id, i.room_id, " +
	"(i.restricted AND NOT (SELECT ok FROM admin_key)) AS restricted " +
	"FROM request q JOIN invites i ON i.id = q.invite_id WHERE q.status = 2 " +
	// #115: a room code's request counts only while its room is still an unencrypted invite
	// room (the admin key's account is never restricted, so its room does not matter).
	"AND (NOT i.restricted OR (SELECT ok FROM admin_key) OR EXISTS (SELECT 1 FROM rooms r " +
	"WHERE r.id = i.room_id AND r.access IN (2, 3) AND NOT r.encrypted))), " +
	"may_create AS (SELECT ((SELECT ok FROM admin_key) OR EXISTS (SELECT 1 FROM approved) " +
	"OR ((SELECT mode FROM settings) = 1 AND NOT $4::boolean)) AS ok), " +
	// #115: otherwise the approved request is declined by the server with reason $5.
	"stale AS (UPDATE registration_requests rr SET status = 3, decided_by_user_id = NULL, " +
	"decision_reason = $5::text, decided_at = CURRENT_TIMESTAMP FROM request q " +
	"WHERE rr.id = q.id AND q.status = 2 AND NOT EXISTS (SELECT 1 FROM approved) " +
	"AND NOT (SELECT ok FROM may_create) RETURNING rr.*), " +
	DATABASE_EXISTING_NAME_CTE_SQL +
	"renamed AS (" +
	"UPDATE users SET nickname = $1 FROM by_key " +
	"WHERE users.id = by_key.id AND by_key.nickname <> $1 AND $6::boolean " +
	"AND $1::text <> '' " +
	"AND NOT by_key.nickname_locked AND NOT by_key.banned " +
	"AND NOT EXISTS (SELECT 1 FROM existing) " +
	"RETURNING users.id, by_key.nickname::text AS previous_nickname, by_key.restricted), " +
	"inserted AS (" +
	"INSERT INTO users (nickname, public_key, restricted, invite_id) " +
	"SELECT $1, decode($2, 'hex'), COALESCE((SELECT restricted FROM approved), false), " +
	"(SELECT invite_id FROM approved) " +
	"WHERE NOT EXISTS (SELECT 1 FROM by_key) AND (SELECT ok FROM may_create) " +
	"AND $1::text <> '' AND (EXISTS (SELECT 1 FROM existing WHERE nickname = $1) " +
	"OR NOT EXISTS (SELECT 1 FROM existing)) " +
	"ON CONFLICT (nickname) DO UPDATE SET public_key = EXCLUDED.public_key, " +
	"restricted = users.restricted OR EXCLUDED.restricted, " +
	"invite_id = COALESCE(users.invite_id, EXCLUDED.invite_id) " +
	"WHERE users.public_key = EXCLUDED.public_key OR (users.public_key IS NULL AND (" +
	"NOT EXISTS (SELECT 1 FROM user_server_roles usr WHERE usr.user_id = users.id) " +
	"OR EXCLUDED.public_key = decode(NULLIF($3, ''), 'hex'))) " +
	"RETURNING id, restricted), " + DATABASE_CLAIMED_ADMIN_CTE_SQL +
	"granted AS (INSERT INTO user_server_roles (user_id, role_id) " +
	"SELECT inserted.id, ir.role_id FROM inserted CROSS JOIN approved " +
	"JOIN invite_roles ir ON ir.invite_id = approved.invite_id " +
	"JOIN server_roles sr ON sr.id = ir.role_id AND NOT sr.builtin ON CONFLICT DO NOTHING " +
	"RETURNING user_id, role_id), " + DATABASE_IDENTITY_INVITE_ROLES_CTE_SQL +
	"joined AS (" +
	"INSERT INTO room_members (room_id, user_id) " +
	"SELECT r.id, inserted.id FROM rooms r CROSS JOIN inserted " +
	"WHERE r.access = 1 AND NOT inserted.restricted AND NOT EXISTS (SELECT 1 FROM existing) " +
	"OR (r.id = (SELECT room_id FROM approved) AND r.access IN (2, 3) AND NOT r.encrypted) " +
	"OR (r.access = 4 AND EXISTS (SELECT 1 FROM room_access_roles ar " +
	"JOIN invite_roles ir ON ir.role_id = ar.role_id " +
	"JOIN approved a ON a.invite_id = ir.invite_id WHERE ar.room_id = r.id)) " +
	"ON CONFLICT DO NOTHING), " +
	"completed AS (DELETE FROM registration_requests rr USING inserted " +
	"WHERE rr.public_key = decode($2, 'hex')), " +
	"resolved AS (" +
	"SELECT id, false AS is_rename, ''::text AS previous_nickname, nickname::text, " +
	"restricted, 0::bigint AS granted, false AS is_new " +
	"FROM by_key WHERE nickname = $1 OR nickname_locked OR banned OR NOT $6::boolean " +
	"OR ((nickname = $7 OR $1::text = '') AND NOT EXISTS (SELECT 1 FROM renamed)) " +
	"UNION ALL SELECT id, true, previous_nickname, $1::text, restricted, 0, false FROM renamed " +
	"UNION ALL SELECT id, false, '', $1::text, restricted, " +
	"COALESCE((SELECT bit_or(sr.permissions) FROM approved a " +
	"JOIN invite_roles ir ON ir.invite_id = a.invite_id " +
	"JOIN server_roles sr ON sr.id = ir.role_id AND NOT sr.builtin), 0)::bigint, true " +
	"FROM inserted) " +
	"SELECT resolved.id::text, is_rename::text, previous_nickname, EXISTS (" +
	"SELECT 1 FROM user_server_roles usr JOIN server_roles sr ON sr.id = usr.role_id " +
	"WHERE usr.user_id = resolved.id AND sr.name = 'admin')::text, resolved.nickname, " +
	"COALESCE(u.nickname_locked, false)::text, (u.banned_at IS NOT NULL)::text, " +
	"COALESCE(u.ban_reason, ''), (" +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "resolved.id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	" | resolved.granted)::text, " +
	"(resolved.id IS NULL AND NOT EXISTS (SELECT 1 FROM by_key) " +
	"AND NOT (SELECT ok FROM may_create))::text, (SELECT mode FROM settings)::text, " +
	"(CASE WHEN EXISTS (SELECT 1 FROM stale) THEN 3 " +
	"ELSE COALESCE((SELECT status FROM request), 0) END)::text, " +
	"(CASE WHEN EXISTS (SELECT 1 FROM stale) THEN $5::text " +
	"ELSE COALESCE((SELECT decision_reason FROM request), '') END), " +
	"COALESCE(resolved.restricted, false)::text, " +
	"COALESCE((SELECT sum(ua.size) FROM attachments ua WHERE ua.owner_user_id = resolved.id " +
	"AND ua.state <> 3), 0)::text, COALESCE(resolved.is_new, false)::text, " +
	// #102: a new account's roles: a claimed account's own (the snapshot) and its code's.
	"COALESCE((SELECT string_agg(x.role_id::text, ',' ORDER BY x.role_id) FROM (" +
	"SELECT usr.role_id FROM user_server_roles usr WHERE usr.user_id = resolved.id " +
	"UNION SELECT ir.role_id FROM approved a JOIN invite_roles ir ON ir.invite_id = a.invite_id " +
	"JOIN server_roles sr ON sr.id = ir.role_id AND NOT sr.builtin) x WHERE resolved.is_new), " +
	"''), " +
	// #165: the request `stale` declined, for the approvers.
	DATABASE_REQUEST_COLUMNS_SQL + ", (CASE WHEN rr.id IS NULL THEN 0 ELSE (SELECT count(*) " +
	"FROM registration_requests WHERE status = 1) END)::text " +
	"FROM (SELECT 1) one LEFT JOIN resolved ON true LEFT JOIN users u ON u.id = resolved.id " +
	"LEFT JOIN stale rr ON true LEFT JOIN invites i ON i.id = rr.invite_id"

// Creates the default room on a server that has none, so a fresh server is usable without
// loading a fixture. Rooms are open, so every existing account joins it, except restricted
// accounts (protocol 25, D11). On an empty table
// the identity column hands out ID 1, which clients select first as common.GENERAL_ROOM_ID.
// Once any room exists this does nothing, so an admin who renamed or deleted #general keeps
// that choice. ON CONFLICT covers a second server racing the first on the same database.
DATABASE_ENSURE_DEFAULT_ROOM_SQL ::
	"WITH created_room AS (" +
	"INSERT INTO rooms (name, description) " +
	"SELECT 'general', 'General discussion' WHERE NOT EXISTS (SELECT 1 FROM rooms) " +
	"ON CONFLICT DO NOTHING RETURNING id), " +
	"all_members AS (" +
	"INSERT INTO room_members (room_id, user_id) " +
	"SELECT created_room.id, users.id FROM created_room CROSS JOIN users " +
	"WHERE NOT users.restricted ON CONFLICT DO NOTHING) " +
	"SELECT id::text FROM created_room"

// Runs DATABASE_ENSURE_DEFAULT_ROOM_SQL. Returns the created room's ID, or 0 when rooms
// already existed. The caller frees a non-empty error.
databaseEnsureDefaultRoom :: proc(conn: pg.Conn) -> (int, string) {
	result := databaseExec(conn, DATABASE_ENSURE_DEFAULT_ROOM_SQL)
	if result == nil {
		return 0, fmt.aprintf(
			"default room creation failed: %s",
			cloneCStringOrEmpty(pg.error_message(conn)),
		)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return 0, fmt.aprintf(
			"default room creation failed: %s",
			cloneCStringOrEmpty(pg.result_error_message(result)),
		)
	}
	if pg.n_tuples(result) == 0 {
		return 0, ""
	}
	roomID, roomIDOK := databaseGetInt(result, 0, 0)
	if !roomIDOK {
		return 0, strings.clone("default room creation returned an invalid room ID")
	}
	return roomID, ""
}

cloneCStringOrEmpty :: proc(value: cstring) -> string {
	if value == nil {
		return ""
	}
	text, err := strings.clone_from_cstring(value)
	if err != nil {
		return ""
	}
	return text
}

// Takes ownership of message, which must be heap allocated because the router frees it.
databaseErrorResponse :: proc(message: string) -> common.DatabaseQueryResponse {
	return common.DatabaseQueryResponse{success = false, message = message}
}

// A step that failed and left no result to ask. With the connection lost, the worker answers in
// its place (databaseWorkerAnswer). While it stands, PostgreSQL refused a statement, and libpq's
// text of it goes on with the detail: only its first line is kept.
databaseConnectionError :: proc(conn: pg.Conn) -> common.DatabaseQueryResponse {
	whole := string(pg.error_message(conn))
	if pg.status(conn) != .Ok {
		return databaseErrorResponse(strings.clone(whole))
	}
	first, _, _ := strings.partition(whole, "\n")
	return databaseStatementFailed(first)
}

// The SQLSTATE of RAISE EXCEPTION. Only the schema's own functions use it, for a sentence that
// is meant for whoever asked (haychat_next_role_position: no place below the lowest role).
DATABASE_RAISED_SQLSTATE :: "P0001"

databaseResultError :: proc(result: ^pg.Result) -> common.DatabaseQueryResponse {
	if string(pg.result_error_field(result^, .SQL_State)) == DATABASE_RAISED_SQLSTATE {
		sentence := pg.result_error_field(result^, .Message_Primary)
		return databaseErrorResponse(cloneCStringOrEmpty(sentence))
	}
	text := databaseResultErrorText(result^)
	defer delete(text)
	return databaseStatementFailed(text, databaseResultIsAnswer(result^))
}

// Whether PostgreSQL refused the statement: all it says has an SQLSTATE. Without one these are
// libpq's own words for no answer ("server closed the connection unexpectedly"), its last result
// also when PostgreSQL ended the session and said so.
@(private = "file")
databaseResultIsAnswer :: proc(result: pg.Result) -> bool {
	return pg.result_error_field(result, .SQL_State) != nil
}

// What clients are told of a statement that failed. PostgreSQL's own words help nobody who is
// not the operator, and say things about the server.
DATABASE_STATEMENT_FAILED_MESSAGE ::
	"The server could not do this because of an error in its database; its log says which"

// This thread's lines about errors that pass by themselves (databaseErrorIsPassing), by SQLSTATE,
// so that a full disk does not hide a limit of the operator's. One more takes the place of the
// line that was written longest ago.
@(thread_local)
databasePassingErrorLines: [8]struct {
	sqlState: [5]u8,
	repeats:  LogRepeats,
}

// Whether to log now that PostgreSQL refused a statement with sqlState, and how many of these were
// left out before. Clients come back by themselves after an error that passes, and one that does
// not pass after all (a full disk) would be logged for each of their tries. Every other error is.
databaseStatementFailureLine :: proc(
	sqlState: [5]u8,
	now: time.Tick,
) -> (
	leftOut: int,
	write: bool,
) {
	sqlState := sqlState
	if !databaseErrorIsPassing(string(sqlState[:])) {
		return 0, true
	}
	oldest := &databasePassingErrorLines[0]
	for &line in databasePassingErrorLines {
		if line.sqlState == sqlState {
			return LogRepeats_next(&line.repeats, now)
		}
		if time.tick_diff(line.repeats.written, oldest.repeats.written) > 0 {
			oldest = &line
		}
	}
	oldest^ = {
		sqlState = sqlState,
	}
	return LogRepeats_next(&oldest.repeats, now)
}

// Logs why (borrowed) and answers without it. answered: PostgreSQL refused the statement. Without
// an answer the connection is lost as a rule, which the worker then says too
// (databaseWorkerConnectionLost), and nothing was wrong with the statement.
@(private = "file")
databaseStatementFailed :: proc(why: string, answered := true) -> common.DatabaseQueryResponse {
	sqlState := answered ? databaseRefusedSQLState : [5]u8{}
	leftOut, write := databaseStatementFailureLine(sqlState, time.tick_now())
	if write {
		line := databaseErrorLine(why)
		defer delete(line)
		what := answered ? "A statement failed" : "A statement got no answer"
		logAfterRepeats(leftOut, "[Database] %s: %s", what, line)
	}
	return databaseErrorResponse(strings.clone(DATABASE_STATEMENT_FAILED_MESSAGE))
}

// What PostgreSQL said to a statement it refused: its one line, the SQLSTATE and the constraint.
// Never its detail, which for a refused row is the row: a message's text, a report's key, the
// reason somebody gave with a sign-up. This text goes to the log. The caller frees it.
databaseResultErrorText :: proc(result: pg.Result) -> string {
	primary := pg.result_error_field(result, .Message_Primary)
	if primary == nil {
		// libpq's own words, for a statement PostgreSQL did not answer: they know of no row.
		return cloneCStringOrEmpty(pg.result_error_message(result))
	}
	state := pg.result_error_field(result, .SQL_State)
	constraint := pg.result_error_field(result, .Constraint_Name)
	if constraint == nil {
		return fmt.aprintf("%s (SQLSTATE %s)", primary, state)
	}
	return fmt.aprintf("%s (SQLSTATE %s, constraint %s)", primary, state, constraint)
}

databaseSuccess :: proc(result: common.DatabaseQueryResult) -> common.DatabaseQueryResponse {
	return common.DatabaseQueryResponse{success = true, result = result}
}

// Formats an integer query parameter. The caller frees the result.
databaseIntParam :: proc(value: int) -> cstring {
	return fmt.caprintf("%d", value)
}

databaseGetText :: proc(result: pg.Result, row: i32, column: i32) -> string {
	return cloneCStringOrEmpty(cstring(pg.get_value(result, row, column)))
}

databaseGetInt :: proc(result: pg.Result, row: i32, column: i32) -> (int, bool) {
	if pg.get_is_null(result, row, column) {
		return 0, false
	}
	text := databaseGetText(result, row, column)
	defer delete(text)
	value, ok := strconv.parse_int(text)
	return value, ok
}

databaseGetIntOrZero :: proc(result: pg.Result, row: i32, column: i32) -> int {
	value, _ := databaseGetInt(result, row, column)
	return value
}

databaseGetBool :: proc(result: pg.Result, row: i32, column: i32) -> bool {
	text := databaseGetText(result, row, column)
	defer delete(text)
	// libpq's text format renders booleans as "t"/"f"; a ::text cast yields "true"/"false".
	return text == "t" || text == "true"
}

// Reads a rooms.access column. Its check allows only the three modes; anything else means a
// broken row, which reads as Admin invite, the mode that lets the fewest people in.
databaseGetRoomAccess :: proc(result: pg.Result, row: i32, column: i32) -> common.RoomAccess {
	value, ok := databaseGetInt(result, row, column)
	access := common.RoomAccess(value)
	if !ok || !common.roomAccessIsSupported(access) {
		return .AdminInvite
	}
	return access
}

// Reads a rooms.history_visibility column next to its access column, as the history new
// members read: Full for a Public room (common.roomEffectiveHistoryVisibility). A broken value
// reads as From join, the one that shows the least.
databaseGetRoomHistoryVisibility :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
	access: common.RoomAccess,
) -> common.RoomHistoryVisibility {
	value, ok := databaseGetInt(result, row, column)
	visibility := common.RoomHistoryVisibility(value)
	if !ok || !common.roomHistoryVisibilityIsSupported(visibility) {
		visibility = .FromJoin
	}
	return common.roomEffectiveHistoryVisibility(access, visibility)
}

// Reads a room's columns in the order id, name, description, room_type, access,
// history_visibility, encrypted, log_version (protocol 18) starting at first. The strings are
// owned by the caller.
databaseGetRoomSummary :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
) -> (
	room: common.RoomSummary,
	ok: bool,
) {
	room.id, ok = databaseGetInt(result, row, first)
	if !ok {
		return {}, false
	}
	room.name = databaseGetText(result, row, first + 1)
	room.description = databaseGetText(result, row, first + 2)
	room.roomType = databaseGetRoomType(result, row, first + 3)
	room.access = databaseGetRoomAccess(result, row, first + 4)
	room.historyVisibility = databaseGetRoomHistoryVisibility(
		result,
		row,
		first + 5,
		room.access,
	)
	room.encrypted = databaseGetBool(result, row, first + 6)
	room.logVersion, _ = databaseGetInt(result, row, first + 7)
	return room, true
}

// The columns databaseGetRoomSummary reads, for a rooms row aliased r.
DATABASE_ROOM_SUMMARY_COLUMNS_SQL ::
	"r.id::text, r.name, r.description, r.room_type::text, r.access::text, " +
	"r.history_visibility::text, r.encrypted::text, r.log_version::text"


// Reads a rooms.room_type column. The column's check allows only the supported types, so
// anything else means a broken row; it reads as ChatAndVoice, what rooms were before types.
databaseGetRoomType :: proc(result: pg.Result, row: i32, column: i32) -> common.RoomType {
	value, ok := databaseGetInt(result, row, column)
	roomType := common.RoomType(value)
	if !ok || !common.roomTypeIsSupported(roomType) {
		return .ChatAndVoice
	}
	return roomType
}

// Parses a comma-separated list of IDs produced by string_agg.
databaseParseIDList :: proc(text: string) -> [dynamic]int {
	ids := make([dynamic]int)
	remaining := text
	for part in strings.split_iterator(&remaining, ",") {
		if id, ok := strconv.parse_int(part); ok {
			append(&ids, id)
		}
	}
	return ids
}

databaseExecuteUserIdentityResolution :: proc(
	conn: pg.Conn,
	request: common.DatabaseUserIdentityRequest,
) -> common.DatabaseQueryResponse {
	cleanedNickname := common.nameCleaned(request.nickname, context.allocator)
	defer delete(cleanedNickname)
	nickname := common.nicknameIsValid(cleanedNickname) ? cleanedNickname : ""
	nicknameCString, _ := strings.clone_to_cstring(nickname)
	defer delete(nicknameCString)
	// PostgreSQL takes only UTF-8, and has no name that is not.
	sentNickname := utf8.valid_string(request.nickname) ? request.nickname : ""
	sentNicknameCString, _ := strings.clone_to_cstring(sentNickname)
	defer delete(sentNicknameCString)
	hiddenPattern := common.nameHiddenPattern()
	defer delete(hiddenPattern)
	publicKeyHex := common.identityPublicKeyToHex(request.publicKey)
	defer delete(publicKeyHex)
	publicKeyHexCString, _ := strings.clone_to_cstring(publicKeyHex)
	defer delete(publicKeyHexCString)
	// An empty $3 means no admin key is configured, so privileged accounts stay unclaimable.
	adminPublicKeyHex: string
	if request.hasAdminPublicKey {
		adminPublicKeyHex = common.identityPublicKeyToHex(request.adminPublicKey)
	}
	defer if request.hasAdminPublicKey do delete(adminPublicKeyHex)
	adminPublicKeyHexCString, _ := strings.clone_to_cstring(adminPublicKeyHex)
	defer delete(adminPublicKeyHexCString)
	registeringCString: cstring = request.registering ? "true" : "false"
	staleReasonCString: cstring = common.REGISTRATION_ROOM_GONE_REASON
	renameCString: cstring = request.renameAccount ? "true" : "false"
	params := [?][^]byte {
		transmute([^]byte)nicknameCString,
		transmute([^]byte)publicKeyHexCString,
		transmute([^]byte)adminPublicKeyHexCString,
		transmute([^]byte)registeringCString,
		transmute([^]byte)staleReasonCString,
		transmute([^]byte)renameCString,
		transmute([^]byte)sentNicknameCString,
		transmute([^]byte)hiddenPattern,
	}
	result := databaseExecParams(conn, DATABASE_RESOLVE_USER_IDENTITY_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}

	// A NULL user ID means the nickname is bound to a different account, is not claimable, or
	// (needsRegistration) the key must sign up first.
	identity: common.DatabaseUserIdentityResult
	if pg.n_tuples(result) == 1 {
		identity.userId, _ = databaseGetInt(result, 0, 0)
		identity.renamed = databaseGetBool(result, 0, 1)
		if identity.renamed {
			identity.previousNickname = databaseGetText(result, 0, 2)
		}
		identity.isAdmin = databaseGetBool(result, 0, 3)
		identity.nickname = databaseGetText(result, 0, 4)
		identity.nicknameLocked = databaseGetBool(result, 0, 5)
		identity.banned = databaseGetBool(result, 0, 6)
		if identity.banned {
			identity.banReason = databaseGetText(result, 0, 7)
		}
		mask, _ := databaseGetInt(result, 0, 8)
		identity.permissions = common.serverPermissionsFromMask(i64(mask))
		identity.needsRegistration = databaseGetBool(result, 0, 9)
		identity.registrationMode = databaseGetRegistrationMode(result, 0, 10)
		identity.requestStatus = databaseGetRegistrationRequestStatus(result, 0, 11)
		if identity.requestStatus == .Declined {
			identity.decisionReason = databaseGetText(result, 0, 12)
		}
		identity.isRestricted = databaseGetBool(result, 0, 13)
		if used, usedOK := databaseGetInt(result, 0, 14); usedOK && used > 0 {
			identity.attachmentUsedBytes = u64(used)
		}
		identity.created = identity.userId > 0 && databaseGetBool(result, 0, 15)
		if identity.created {
			roleIDs := databaseGetText(result, 0, 16)
			defer delete(roleIDs)
			identity.roleIds = databaseParseIDList(roleIDs)
		}
		if declined, declinedOK := databaseGetRegistrationRequest(result, 0, 17); declinedOK {
			identity.declinedRequest = declined
			identity.pendingCount, _ = databaseGetInt(
				result,
				0,
				17 + DATABASE_REQUEST_COLUMN_COUNT,
			)
		}
		if identity.userId <= 0 {
			// Only a resolved account's columns mean anything.
			delete(identity.nickname)
			identity.nickname = ""
			identity.userId = 0
		}
	}
	return databaseSuccess(identity)
}

// The requester's rooms with their read state. Unread follows the rules of migration 2
// (database_migrations.odin): messages from others above the marker, or, without a marker,
// created after the requester joined the room. Each branch walks one index range,
// chat_messages_by_room_id_and_id or chat_messages_by_room_id_and_created_at, and stops after
// common.UNREAD_COUNT_CAP rows ($2); the branch that does not apply is skipped by its one-time
// filter on the marker.
//
// Protocol 24: the eleventh column is the requester's permissions in the room
// (database_room_permissions.odin), RoomSummary.myPermissions. Protocol 53: the last one is
// RoomSummary.lastChangeId (database_message_sync.odin).
DATABASE_LIST_ROOMS_FOR_USER_SQL ::
	"SELECT r.id::text, r.name, r.description, " +
	"COALESCE(m.last_read_message_id, 0)::text, unread.n::text, r.room_type::text, " +
	"r.access::text, r.history_visibility::text, r.encrypted::text, r.log_version::text, " +
	DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "$1" + DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "r.id" +
	DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + "::text, " + DATABASE_ROOM_LAST_CHANGE_SQL + "::text " +
	DATABASE_ROOMS_WITH_UNREAD_SQL +
	"ORDER BY r.name"

// The requester's ($1) rooms r with their marker m and unread count unread.n (capped at $2;
// protocol 30, D13: deleted messages never count): the unread rule itself, which the read
// marker migration tests run on schemas older than the room list's other columns.
DATABASE_ROOMS_WITH_UNREAD_SQL ::
	"FROM rooms r JOIN room_members rm ON rm.room_id = r.id AND rm.user_id = $1::bigint " +
	"LEFT JOIN room_read_markers m ON m.user_id = rm.user_id AND m.room_id = r.id " +
	"CROSS JOIN LATERAL (SELECT count(*) AS n FROM (" +
	"SELECT 1 FROM chat_messages cm WHERE m.user_id IS NOT NULL AND cm.room_id = r.id " +
	"AND cm.id > m.last_read_message_id AND cm.sender_user_id <> rm.user_id " +
	DATABASE_UNREAD_ROOM_NOT_DELETED_SQL +
	"UNION ALL " +
	"SELECT 1 FROM chat_messages cm WHERE m.user_id IS NULL AND cm.room_id = r.id " +
	"AND cm.created_at > rm.joined_at AND cm.sender_user_id <> rm.user_id " +
	DATABASE_UNREAD_ROOM_NOT_DELETED_SQL +
	"LIMIT $2::bigint) capped) unread "

databaseExecuteListRoomsForUser :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoomListRequest,
) -> common.DatabaseQueryResponse {
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	capParam := databaseIntParam(common.UNREAD_COUNT_CAP)
	defer delete(capParam)
	params := [?][^]byte{transmute([^]byte)userIDParam, transmute([^]byte)capParam}
	result := databaseExecParams(conn, DATABASE_LIST_ROOMS_FOR_USER_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}

	rooms := make([dynamic]common.RoomSummary)
	for row in 0 ..< pg.n_tuples(result) {
		roomID, roomIDOK := databaseGetInt(result, row, 0)
		if !roomIDOK {
			continue
		}
		lastRead, _ := databaseGetInt(result, row, 3)
		unread, _ := databaseGetInt(result, row, 4)
		access := databaseGetRoomAccess(result, row, 6)
		append(
			&rooms,
			common.RoomSummary {
				id = roomID,
				name = databaseGetText(result, row, 1),
				description = databaseGetText(result, row, 2),
				lastReadMessageId = lastRead,
				unreadCount = unread,
				roomType = databaseGetRoomType(result, row, 5),
				access = access,
				historyVisibility = databaseGetRoomHistoryVisibility(result, row, 7, access),
				encrypted = databaseGetBool(result, row, 8),
				logVersion = databaseGetIntOrZero(result, row, 9),
				myPermissions = common.roomPermissionsFromMask(
					i64(databaseGetIntOrZero(result, row, 10)),
				),
				lastChangeId = databaseGetIntOrZero(result, row, 11),
			},
		)
	}
	return databaseSuccess(common.DatabaseRoomListResult{rooms = rooms})
}

// The room's type and members: one row per member, or one row with a NULL member for a room
// without members, and no row for a room that does not exist. The last columns are the room's
// encrypted flag (protocol 18) and its member log version (protocol 21: the epoch voice keys
// must name). Protocol 24: then $2's permissions in the room (0 for no account), whose
// SpeakInVoice decides whether the relay forwards a joiner's frames. Protocol 55: and the hash of
// the log's newest entry, which voice keys name too.
DATABASE_LIST_ROOM_MEMBERS_SQL ::
	"SELECT r.room_type::text, rm.user_id::text, r.encrypted::text, r.log_version::text, " +
	DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "$2" + DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "r.id" +
	DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + "::text, " +
	"COALESCE((SELECT encode(sha256(e.entry), 'hex') " +
	"FROM room_log_entries e WHERE e.room_id = r.id AND e.version = r.log_version), '') " +
	"FROM rooms r LEFT JOIN room_members rm ON rm.room_id = r.id WHERE r.id = $1"

databaseExecuteListRoomMemberUserIDs :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoomMemberListRequest,
) -> common.DatabaseQueryResponse {
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	params := [?][^]byte{transmute([^]byte)roomIDParam, transmute([^]byte)userIDParam}
	result := databaseExecParams(conn, DATABASE_LIST_ROOM_MEMBERS_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}

	members := common.DatabaseRoomMemberListResult {
		userIDs = make([dynamic]int),
	}
	for row in 0 ..< pg.n_tuples(result) {
		if row == 0 {
			members.roomFound = true
			members.roomType = databaseGetRoomType(result, row, 0)
			members.encrypted = databaseGetBool(result, row, 2)
			members.logHead.version, _ = databaseGetInt(result, row, 3)
			databaseGetHexBytes(result, row, 5, members.logHead.hash[:])
			mask, _ := databaseGetInt(result, row, 4)
			members.permissions = common.roomPermissionsFromMask(i64(mask))
		}
		if userID, ok := databaseGetInt(result, row, 1); ok {
			append(&members.userIDs, userID)
		}
	}
	return databaseSuccess(members)
}

// One statement checks membership and the room type (a voice-only room takes no chat, protocol
// 14), stores the message only for members of a room with chat, and lists the room's
// recipients and the sender's nickname from the same snapshot.
//
// Protocol 19: a plaintext message ($4 '') is stored only in an unencrypted room and a sealed
// one ($4 the SealedRoomMessage as hex) only in an encrypted room whose log version is the
// message's epoch ($6), with its chain ID ($7) and index ($8). Both carry their client message
// ID ($5); a plaintext message also its signature ($9, protocol 22), which the router checked.
// The unique indexes on (sender, client message ID) and (sender, chain ID, index) make a reused
// one store nothing (ON CONFLICT DO NOTHING). It always returns exactly one row: membership,
// the message ID and time, recipients, nickname, whether chat is allowed, whether the room is
// encrypted, and its log version.
//
// Protocol 24: the sender must hold SendMessages in the room (database_room_permissions.odin),
// plaintext or sealed; the ninth column says whether it does.
//
// Protocol 27 (attachments plan D1, D11, D20): $10..$16 list the message's attachments
// (databaseAttachmentBindParams; all '' for none). A message with attachments needs AttachFiles
// in the room too (tenth column) and every listed blob must qualify (bind_ok, the eleventh
// column: the sender's, Ready, unbound, uploaded to this room, encrypted exactly when the
// message is sealed, with the size and, for plaintext, the hash the message names); the insert
// stores the count and the bound CTE binds the blobs to the new message, all in this statement.
//
// Protocol 30 (#76): a client message ID or chain index the sender already used for an edit,
// also one since deleted (#155, DATABASE_USED_ROOM_EDITS_SQL), stores nothing either, like one
// used for a message: a duplicate.
//
// Protocol 53: columns 12 and 13 are the message's change number and, for each recipient, the
// one before it (DATABASE_PREVIOUS_CHANGES_*); 0 in an unencrypted room.
//
// Protocol 54: $17 is the session's device key and $18 the signer it named (DATABASE_SIGNER_*);
// the fourteenth column is the verdict on them, and nothing is stored unless it is 'known'.
// Protocol 55: the last column says whether a sealed message is on its device's chain
// (DATABASE_CHAIN_VERDICT_*), and nothing is stored unless it is 'ok'.
DATABASE_POST_ROOM_CHAT_MESSAGE_SQL ::
	"WITH " + DATABASE_SIGNER_OPEN_SQL + "$2" + DATABASE_SIGNER_DEVICE_SQL + "$17" +
	DATABASE_SIGNER_BYTES_SQL + "$18" + DATABASE_SIGNER_CLOSE_SQL + ", " +
	DATABASE_POST_ROOM_CHAIN_SQL + ", " +
	"member AS (SELECT 1 FROM room_members WHERE room_id = $1 AND user_id = $2), " +
	"perms AS (SELECT " + DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "$2" +
	DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "$1" + DATABASE_ROOM_PERMISSIONS_CLOSE_SQL +
	" AS mask), " +
	"may_send AS (SELECT ((mask & " + DATABASE_ROOM_PERMISSION_SEND_MESSAGES_SQL +
	") <> 0) AS ok FROM perms), " +
	"room AS (SELECT room_type, encrypted, log_version FROM rooms WHERE id = $1), " +
	"chat AS (SELECT 1 FROM room WHERE room_type IN (1, 3) AND encrypted = ($4::text <> '') " +
	"AND (NOT encrypted OR log_version = $6::bigint)), " +
	DATABASE_ATTACHMENT_BIND_INPUT_OPEN_SQL + "$10" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL +
	"$11" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$12" +
	DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$13" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL +
	"$14" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$15" +
	DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$16" + DATABASE_ATTACHMENT_BIND_INPUT_CLOSE_SQL +
	"may_attach AS (SELECT (NOT EXISTS (SELECT 1 FROM bind_in) OR (mask & " +
	DATABASE_ROOM_PERMISSION_ATTACH_FILES_SQL + ") <> 0) AS ok FROM perms), " +
	DATABASE_ATTACHMENT_BIND_CHECK_OPEN_SQL + "$2" + DATABASE_ATTACHMENT_BIND_CHECK_SEALED_SQL +
	"$4::text <> ''" + DATABASE_ATTACHMENT_BIND_CHECK_CONVERSATION_SQL +
	"a.room_id IS DISTINCT FROM $1::bigint" + DATABASE_ATTACHMENT_BIND_CHECK_CLOSE_SQL +
	"stored AS (INSERT INTO chat_messages (room_id, sender_user_id, content, sealed, " +
	"client_message_id, epoch, chain_id, chain_index, signature, attachment_count, signer) " +
	"SELECT $1, $2, $3, " +
	"CASE WHEN $4::text = '' THEN NULL ELSE decode($4::text, 'hex') END, " +
	"decode($5::text, 'hex'), " +
	"CASE WHEN $4::text = '' THEN NULL ELSE $6::bigint END, " +
	"CASE WHEN $4::text = '' THEN NULL ELSE decode($7::text, 'hex') END, " +
	"CASE WHEN $4::text = '' THEN NULL ELSE $8::integer END, " +
	"CASE WHEN $4::text = '' THEN decode($9::text, 'hex') ELSE NULL END, " +
	"(SELECT count(*) FROM bind_in)::smallint, decode(NULLIF($18::text, ''), 'hex') " +
	"WHERE EXISTS (SELECT 1 FROM member) AND EXISTS (SELECT 1 FROM chat) " +
	"AND (SELECT verdict FROM signer) = 'known' AND (SELECT verdict FROM chain) = 'ok' " +
	"AND (SELECT ok FROM may_send) " +
	"AND (SELECT ok FROM may_attach) " +
	"AND (SELECT ok FROM bind_ok) AND NOT EXISTS (SELECT 1 FROM " +
	DATABASE_USED_ROOM_EDITS_SQL + " e " +
	"WHERE e.sender_user_id = $2 AND (e.client_message_id = decode($5::text, 'hex') " +
	"OR ($4::text <> '' AND e.chain_id = decode($7::text, 'hex') " +
	"AND e.chain_index = $8::integer))) ON CONFLICT DO NOTHING " +
	"RETURNING id, created_at, change_id), " +
	DATABASE_PREVIOUS_CHANGES_OPEN_SQL + "$1" + DATABASE_PREVIOUS_CHANGES_CLOSE_SQL + "$1" +
	DATABASE_PREVIOUS_CHANGES_END_SQL + ", " +
	DATABASE_ATTACHMENT_BIND_UPDATE_OPEN_SQL + "chat_message_id" +
	DATABASE_ATTACHMENT_BIND_UPDATE_CLOSE_SQL +
	"SELECT EXISTS (SELECT 1 FROM member), s.id::text, s.created_at::text, " +
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM previous), ''), " +
	"COALESCE((SELECT nickname FROM users WHERE id = $2), ''), " +
	"COALESCE((SELECT room_type IN (1, 3) FROM room), false), " +
	"COALESCE((SELECT encrypted FROM room), false), " +
	"COALESCE((SELECT log_version FROM room), 0)::text, (SELECT ok FROM may_send)::text, " +
	"(SELECT ok FROM may_attach)::text, (SELECT ok FROM bind_ok)::text, " +
	"CASE WHEN (SELECT encrypted FROM room) THEN s.change_id ELSE 0 END::text, " +
	"COALESCE((SELECT string_agg(change_id::text, ',' ORDER BY user_id) FROM previous), ''), " +
	"(SELECT verdict FROM signer), (SELECT verdict FROM chain) " +
	"FROM (SELECT 1) AS one LEFT JOIN stored s ON true"

@(private = "file")
DATABASE_POST_ROOM_CHAIN_SQL ::
	DATABASE_CHAIN_VERDICT_OPEN_SQL + "$4::text <> ''" + DATABASE_CHAIN_VERDICT_SIGNER_SQL +
	"$17" + DATABASE_CHAIN_VERDICT_WRITES_SQL +
	DATABASE_ROOM_DEVICE_WRITES_OPEN_SQL + "$1::bigint" + DATABASE_ROOM_DEVICE_WRITES_ROOM_SQL +
	"$2::bigint" + DATABASE_ROOM_DEVICE_WRITES_ACCOUNT_SQL + "decode($17::text, 'hex')" +
	DATABASE_ROOM_DEVICE_WRITES_CLOSE_SQL + DATABASE_CHAIN_VERDICT_CHAIN_SQL +
	DATABASE_CHAIN_DEVICE_OPEN_SQL + "$1::bigint" + DATABASE_CHAIN_DEVICE_SENDER_SQL +
	"$2::bigint" + DATABASE_CHAIN_DEVICE_EPOCH_SQL + "$6::bigint" +
	DATABASE_CHAIN_DEVICE_CHAIN_SQL + "decode($7::text, 'hex')" + DATABASE_CHAIN_DEVICE_CLOSE_SQL +
	DATABASE_CHAIN_VERDICT_CLOSE_SQL

databaseExecutePostRoomChatMessage :: proc(
	conn: pg.Conn,
	request: common.DatabasePostRoomChatMessageRequest,
) -> common.DatabaseQueryResponse {
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	senderIDParam := databaseIntParam(request.senderId)
	defer delete(senderIDParam)
	contentCString, _ := strings.clone_to_cstring(request.content)
	defer common.wipeAndDeleteCString(&contentCString)
	sealedHex := ""
	chainIDHex := ""
	sealed := len(request.sealed) > 0
	if sealed {
		chainID := request.chainId
		sealedHex = common.encodeBytesToHex(request.sealed)
		chainIDHex = common.encodeBytesToHex(chainID[:])
	}
	defer if sealed {
		delete(sealedHex)
		delete(chainIDHex)
	}
	clientMessageID := request.clientMessageId
	clientMessageIDHex := common.encodeBytesToHex(clientMessageID[:])
	defer delete(clientMessageIDHex)
	signature := request.signature
	signatureHex := common.encodeBytesToHex(signature[:])
	defer delete(signatureHex)
	signatureParam, _ := strings.clone_to_cstring(signatureHex)
	defer delete(signatureParam)
	sealedParam, _ := strings.clone_to_cstring(sealedHex)
	defer delete(sealedParam)
	clientMessageIDParam, _ := strings.clone_to_cstring(clientMessageIDHex)
	defer delete(clientMessageIDParam)
	epochParam := databaseIntParam(request.epoch)
	defer delete(epochParam)
	chainIDParam, _ := strings.clone_to_cstring(chainIDHex)
	defer delete(chainIDParam)
	chainIndexParam := databaseIntParam(request.chainIndex)
	defer delete(chainIndexParam)
	bindParams := databaseAttachmentBindParams(request.attachments[:], sealed)
	defer for param in bindParams {
		delete(param)
	}
	deviceKey, signer := request.deviceKey, request.signer
	deviceKeyParam := databaseHexCString(deviceKey[:])
	defer delete(deviceKeyParam)
	signerParam := databaseHexCString(common.messageSignerBytes(&signer))
	defer delete(signerParam)
	params := [?][^]byte {
		transmute([^]byte)roomIDParam,
		transmute([^]byte)senderIDParam,
		transmute([^]byte)contentCString,
		transmute([^]byte)sealedParam,
		transmute([^]byte)clientMessageIDParam,
		transmute([^]byte)epochParam,
		transmute([^]byte)chainIDParam,
		transmute([^]byte)chainIndexParam,
		transmute([^]byte)signatureParam,
		transmute([^]byte)bindParams[0],
		transmute([^]byte)bindParams[1],
		transmute([^]byte)bindParams[2],
		transmute([^]byte)bindParams[3],
		transmute([^]byte)bindParams[4],
		transmute([^]byte)bindParams[5],
		transmute([^]byte)bindParams[6],
		transmute([^]byte)deviceKeyParam,
		transmute([^]byte)signerParam,
	}
	result := databaseExecParams(conn, DATABASE_POST_ROOM_CHAT_MESSAGE_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}

	if !databaseGetBool(result, 0, 0) {
		return databaseSuccess(common.DatabasePostRoomChatMessageResult{isMember = false})
	}
	if !databaseGetBool(result, 0, 5) {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, chatDisabled = true},
		)
	}
	if !databaseGetBool(result, 0, 8) {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, sendDenied = true},
		)
	}
	encrypted := databaseGetBool(result, 0, 6)
	if encrypted && !sealed {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, encryptedRoom = true},
		)
	}
	if !encrypted && sealed {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, notEncrypted = true},
		)
	}
	if logVersion, _ := databaseGetInt(result, 0, 7); sealed && logVersion != request.epoch {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, staleEpoch = true},
		)
	}
	if !databaseGetBool(result, 0, 9) {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, attachDenied = true},
		)
	}
	if !databaseGetBool(result, 0, 10) {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, attachmentsRefused = true},
		)
	}
	if verdict := databaseGetMessageSignerVerdict(result, 0, 13); verdict != .Known {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, signer = verdict},
		)
	}
	if verdict := databaseGetRoomChainVerdict(result, 14); verdict != .Ok {
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult {
				isMember = true,
				staleEpoch = verdict == .Unknown,
				chain = verdict,
			},
		)
	}
	if pg.get_is_null(result, 0, 1) {
		// Every check passed and nothing was inserted: a unique index refused it.
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, duplicate = true},
		)
	}
	messageID, messageIDOK := databaseGetInt(result, 0, 1)
	if !messageIDOK {
		return databaseErrorResponse(strings.clone("database returned invalid message ID"))
	}
	recipientsText := databaseGetText(result, 0, 3)
	defer delete(recipientsText)
	previousText := databaseGetText(result, 0, 12)
	defer delete(previousText)
	storedSealed: []u8
	if sealed {
		storedSealed = make([]u8, len(request.sealed))
		copy(storedSealed, request.sealed)
	}
	return databaseSuccess(
		common.DatabasePostRoomChatMessageResult {
			isMember = true,
			storedMessage = {
				id = messageID,
				senderId = request.senderId,
				senderNickname = databaseGetText(result, 0, 4),
				roomId = request.roomId,
				timestamp = databaseGetText(result, 0, 2),
				content = strings.clone(request.content),
				clientMessageId = request.clientMessageId,
				sealed = storedSealed,
				signature = sealed ? {} : request.signature,
				signer = request.signer,
				// Bound as listed: the statement checked each size (and plaintext hash).
				attachments = common.AttachmentRefs_clone(request.attachments[:]),
			},
			recipientUserIDs = databaseParseIDList(recipientsText),
			changeId = databaseGetIntOrZero(result, 0, 11),
			previousChangeIds = databaseParseIDList(previousText),
		},
	)
}

// The From join cut (protocol 15), shared by the room history statement and the attachment
// download check (D10): the time after which an account reads a room's messages, or NULL when
// it reads all of them (a Public or Full history room) or is not a member. A message is in the
// account's history when the account is a member and the message was created after the cut.
// OPEN + "<room ID expression>" + MIDDLE + "<account ID expression>" + CLOSE; aliases start
// with hs_.
DATABASE_HISTORY_SINCE_OPEN_SQL ::
	"(SELECT hs_rm.joined_at FROM room_members hs_rm JOIN rooms hs_r ON hs_r.id = hs_rm.room_id " +
	"WHERE hs_rm.room_id = ("
DATABASE_HISTORY_SINCE_MIDDLE_SQL :: ") AND hs_rm.user_id = ("
DATABASE_HISTORY_SINCE_CLOSE_SQL :: ") AND hs_r.access <> 1 AND hs_r.history_visibility = 1)"

// Returns the membership flag on every row, with message columns NULL when the requester is
// not a member or the page is empty. Fetches one extra row to detect older messages. The
// sender's current nickname is joined in so clients can label history without a user lookup.
//
// From join history (protocol 15): in a non-public room whose history_visibility is From join,
// a member reads only messages created after their room_members.joined_at (`since`), the same
// cut the unread count uses, so someone removed and added again starts over from the second
// addition. `first_visible` is the first such message's ID, found through
// chat_messages_by_room_id_and_created_at, so a page that reaches the cut stops there instead
// of scanning every older message; the created_at test stays as the rule itself.
//
// Protocol 27: column 9 is the message's attachments (DATABASE_MESSAGE_ATTACHMENTS_*). Protocol
// 30 (#76): the eleven columns after it are the edit count, the latest edit and the tombstone
// (DATABASE_MESSAGE_EDIT_COLUMNS_SQL), and after them the edit's sealed bytes; a deleted message
// lists no attachments. Protocol 53: with $5 the sealed bytes of the message and of its edit are
// left out, and the column after them says that there are some. Protocol 54: the last column is the
// message's signer.
DATABASE_GET_ROOM_HISTORY_SQL ::
	"WITH member AS (SELECT EXISTS (SELECT 1 FROM room_members " +
	"WHERE room_id = $1 AND user_id = $2) AS ok, " +
	DATABASE_HISTORY_SINCE_OPEN_SQL + "$1::bigint" + DATABASE_HISTORY_SINCE_MIDDLE_SQL +
	"$2::bigint" + DATABASE_HISTORY_SINCE_CLOSE_SQL + " AS since), " +
	"first_visible AS (SELECT CASE WHEN m.since IS NULL THEN 0 ELSE COALESCE((" +
	"SELECT cm.id FROM chat_messages cm WHERE cm.room_id = $1 AND cm.created_at > m.since " +
	"ORDER BY cm.created_at, cm.id LIMIT 1), 9223372036854775807) END AS id FROM member m) " +
	"SELECT m.ok, c.id::text, c.sender_user_id::text, c.created_at::text, c.content, " +
	"c.nickname, COALESCE(encode(c.client_message_id, 'hex'), ''), " +
	"CASE WHEN $5::boolean THEN '' ELSE COALESCE(encode(c.sealed, 'hex'), '') END, " +
	"COALESCE(encode(c.signature, 'hex'), ''), COALESCE(encode(c.signer, 'hex'), ''), " +
	"CASE WHEN me.deleted_at IS NULL THEN " +
	DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL + "chat_message_id = c.id" +
	DATABASE_MESSAGE_ATTACHMENTS_CLOSE_SQL + " ELSE '' END, " +
	DATABASE_MESSAGE_EDIT_COLUMNS_SQL + ", CASE WHEN $5::boolean THEN '' " +
	"ELSE COALESCE(encode(le.sealed, 'hex'), '') END, (c.sealed IS NOT NULL)::text " +
	"FROM member m CROSS JOIN first_visible f LEFT JOIN LATERAL (" +
	"SELECT cm.id, cm.sender_user_id, cm.created_at, cm.content, u.nickname, " +
	"cm.client_message_id, cm.sealed, cm.signature, cm.signer " +
	"FROM chat_messages cm JOIN users u ON u.id = cm.sender_user_id " +
	"WHERE m.ok AND cm.room_id = $1 AND ($3::bigint = 0 OR cm.id < $3::bigint) " +
	"AND cm.id >= f.id AND (m.since IS NULL OR cm.created_at > m.since) " +
	"ORDER BY cm.id DESC LIMIT $4) c ON true " +
	DATABASE_ROOM_MESSAGE_EDITS_JOIN_OPEN_SQL + "c.id" +
	DATABASE_ROOM_MESSAGE_EDITS_JOIN_MIDDLE_SQL + "c.id" + DATABASE_MESSAGE_EDITS_JOIN_CLOSE_SQL +
	"ORDER BY c.id DESC"

// bytes as a statement's parameter, '' for none. The caller frees it.
databaseHexCString :: proc(bytes: []u8) -> cstring {
	text := common.encodeBytesToHex(bytes)
	defer delete(text)
	param, _ := strings.clone_to_cstring(text)
	return param
}

// A hex column as owned bytes, nil for NULL, '' or malformed hex.
databaseGetOwnedHexBytes :: proc(result: pg.Result, row: i32, column: i32) -> []u8 {
	if pg.get_is_null(result, row, column) {
		return nil
	}
	text := databaseGetText(result, row, column)
	defer delete(text)
	if len(text) == 0 || len(text) % 2 != 0 {
		return nil
	}
	bytes := make([]u8, len(text) / 2)
	if !common.decodeHexIntoBuffer(text, bytes) {
		delete(bytes)
		return nil
	}
	return bytes
}

// The first column behind those of databaseGetStoredChatMessage.
DATABASE_STORED_CHAT_MESSAGE_COLUMNS_END :: 12 + DATABASE_MESSAGE_EDIT_COLUMN_COUNT

// A message of roomId (owned) from columns 1 to 22 of DATABASE_GET_ROOM_HISTORY_SQL.
// DATABASE_ROOM_OUTCOME_SQL has them in the same places.
databaseGetStoredChatMessage :: proc(
	result: pg.Result,
	row: i32,
	roomID: int,
) -> (
	message: common.StoredChatMessage,
	ok: bool,
) {
	messageID := databaseGetInt(result, row, 1) or_return
	senderID := databaseGetInt(result, row, 2) or_return
	message = common.StoredChatMessage {
		id             = messageID,
		senderId       = senderID,
		senderNickname = databaseGetText(result, row, 5),
		roomId         = roomID,
		timestamp      = databaseGetText(result, row, 3),
		content        = databaseGetText(result, row, 4),
	}
	// The client message ID, a sealed message's bytes (protocol 19) and a plaintext message's
	// signature (protocol 22); malformed reads as none, which clients refuse.
	if !databaseGetHexBytes(result, row, 6, message.clientMessageId[:]) {
		message.clientMessageId = {}
	}
	message.sealed = databaseGetOwnedHexBytes(result, row, 7)
	if !databaseGetHexBytes(result, row, 8, message.signature[:]) {
		message.signature = {}
	}
	message.signer = databaseGetMessageSigner(result, row, 9)
	attachmentsText := databaseGetText(result, row, 10)
	message.attachments = databaseParseAttachmentRefs(attachmentsText)
	delete(attachmentsText)
	message.editCount, message.lastEdit, message.deleted, message.deletion =
		databaseGetMessageEditColumns(result, row, 11)
	if message.lastEdit.id > 0 {
		message.lastEdit.sealed =
			databaseGetOwnedHexBytes(result, row, 11 + DATABASE_MESSAGE_EDIT_COLUMN_COUNT)
	}
	return message, true
}

databaseExecuteGetRoomHistory :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoomHistoryRequest,
) -> common.DatabaseQueryResponse {
	limit := request.limit
	if limit < 1 || limit > 50 {
		limit = 50
	}
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	beforeMessageIDParam := databaseIntParam(request.beforeMessageID)
	defer delete(beforeMessageIDParam)
	limitParam := databaseIntParam(limit + 1)
	defer delete(limitParam)
	omitSealedParam: cstring = request.omitSealed ? "true" : "false"
	params := [?][^]byte {
		transmute([^]byte)roomIDParam,
		transmute([^]byte)userIDParam,
		transmute([^]byte)beforeMessageIDParam,
		transmute([^]byte)limitParam,
		transmute([^]byte)omitSealedParam,
	}
	result := databaseExecParams(conn, DATABASE_GET_ROOM_HISTORY_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	if !databaseGetBool(result, 0, 0) {
		return databaseSuccess(common.DatabaseRoomHistoryResult{isMember = false})
	}

	// Rows arrive newest first; drop the probe row and return the page oldest first.
	rowCount := 0
	for row in 0 ..< pg.n_tuples(result) {
		if !pg.get_is_null(result, row, 1) {
			rowCount += 1
		}
	}
	messageCount := min(rowCount, limit)
	messages := make([dynamic]common.StoredChatMessage, 0, messageCount)
	for offset in 0 ..< messageCount {
		row := i32(messageCount - offset - 1)
		if message, ok := databaseGetStoredChatMessage(result, row, request.roomId); ok {
			message.sealedOmitted =
				request.omitSealed &&
				databaseGetBool(result, row, DATABASE_STORED_CHAT_MESSAGE_COLUMNS_END)
			append(&messages, message)
		}
	}
	return databaseSuccess(
		common.DatabaseRoomHistoryResult {
			isMember = true,
			messages = messages,
			hasOlder = rowCount > limit,
		},
	)
}

// A new Public room ($5 = 1) includes every account but restricted ones (protocol 25, D11), the
// creator among them, and stores Full history whatever $6 says; an invite room includes only the
// creator, and only when $7 (creatorJoins) is true. An encrypted room ($8, protocol 18; never
// Public, which the router and rooms_encrypted_access refuse) starts with no members: its log's
// Create entry adds the creator. The database worker runs one statement at a time on one
// connection, so an account created concurrently either sees this room or is seen by it. The last
// column says whether the creator is a member.
//
// Protocol 23 (#95): the creator must hold ManageRooms, checked in this statement; without it
// nothing is created and the statement returns one row whose first column is NULL and whose
// last says 'not_permitted'. A creation returns 'applied' there.
//
// Protocol 24 (#96): a Role room ($5 = 4) stores its access roles ($9, a bigint array; never
// the built-in role, else 'unknown_role' and nothing is created) and includes exactly their
// holders, whatever $7 says. Column 10 lists the members a Role room got, and column 11 is the
// creator's permissions in the new room (the default everyone grant when a member, plus what
// ManageRooms, ManageRoomMembers and ManageMessages imply), which ServerCreateRoom carries: the
// room is not in the statement's snapshot, so the shared subquery cannot read it.
DATABASE_CREATE_ROOM_SQL ::
	"WITH permitted AS (SELECT " + DATABASE_ACTOR_MANAGES_ROOMS_SQL + " AS ok), " +
	"bad_roles AS (SELECT 1 FROM unnest($9::bigint[]) w(role_id) LEFT JOIN server_roles r " +
	"ON r.id = w.role_id WHERE r.id IS NULL OR r.builtin), " +
	"created_room AS (" +
	"INSERT INTO rooms (name, description, created_by_user_id, room_type, access, " +
	"history_visibility, encrypted) SELECT $2, $3, $1, $4::smallint, $5::smallint, " +
	"CASE WHEN $5::smallint = 1 THEN 2 ELSE $6::smallint END, $8::boolean " +
	"FROM permitted WHERE ok AND NOT EXISTS (SELECT 1 FROM bad_roles) " +
	"RETURNING id, name, description, room_type, access, history_visibility, encrypted, " +
	"log_version" +
	"), access_roles AS (INSERT INTO room_access_roles (room_id, role_id) " +
	"SELECT created_room.id, w.role_id FROM created_room " +
	"CROSS JOIN unnest($9::bigint[]) w(role_id) WHERE created_room.access = 4 " +
	"ON CONFLICT DO NOTHING), " +
	"members AS (" +
	"INSERT INTO room_members (room_id, user_id) " +
	"SELECT created_room.id, users.id FROM created_room CROSS JOIN users " +
	"WHERE NOT created_room.encrypted AND (created_room.access = 1 AND NOT users.restricted " +
	"OR (created_room.access IN (2, 3) AND users.id = $1::bigint AND $7::boolean) " +
	"OR (created_room.access = 4 AND EXISTS (SELECT 1 FROM user_server_roles h " +
	"WHERE h.user_id = users.id AND h.role_id = ANY($9::bigint[])))) " +
	"ON CONFLICT DO NOTHING RETURNING user_id" +
	") SELECT id::text, name, description, room_type::text, access::text, " +
	"history_visibility::text, encrypted::text, log_version::text, " +
	"EXISTS (SELECT 1 FROM members WHERE user_id = $1::bigint)::text, " +
	"CASE WHEN NOT (SELECT ok FROM permitted) THEN 'not_permitted' " +
	"WHEN EXISTS (SELECT 1 FROM bad_roles) THEN 'unknown_role' ELSE 'applied' END, " +
	"CASE WHEN access = 4 THEN COALESCE((SELECT string_agg(user_id::text, ',' " +
	"ORDER BY user_id) FROM members), '') ELSE '' END, " +
	"(SELECT CASE WHEN p.mask = -1 THEN -1 ELSE " + DATABASE_ROOM_PERMISSION_EDIT_ROOM_SQL +
	" | CASE WHEN (p.mask & " + DATABASE_PERMISSION_MANAGE_ROOM_MEMBERS_SQL + ") <> 0 THEN " +
	DATABASE_ROOM_PERMISSION_MANAGE_MEMBERS_SQL + " ELSE 0 END | CASE WHEN (p.mask & " +
	DATABASE_PERMISSION_MANAGE_MESSAGES_SQL + ") <> 0 THEN " +
	DATABASE_ROOM_PERMISSION_MANAGE_MESSAGES_SQL + " ELSE 0 END | CASE WHEN EXISTS (" +
	"SELECT 1 FROM members WHERE user_id = $1::bigint) THEN " +
	DATABASE_ROOM_PERMISSIONS_DEFAULT_SQL + " ELSE 0 END END " +
	"FROM (SELECT " + DATABASE_ACTOR_PERMISSIONS_SQL + " AS mask) p)::text " +
	"FROM (SELECT 1) AS one LEFT JOIN created_room ON true"

databaseExecuteCreateRoom :: proc(
	conn: pg.Conn,
	request: common.DatabaseCreateRoomRequest,
) -> common.DatabaseQueryResponse {
	creatorUserIDParam := databaseIntParam(request.creatorUserId)
	defer delete(creatorUserIDParam)
	nameCString, _ := strings.clone_to_cstring(request.name)
	defer delete(nameCString)
	descriptionCString, _ := strings.clone_to_cstring(request.description)
	defer delete(descriptionCString)
	roomTypeParam := databaseIntParam(int(request.roomType))
	defer delete(roomTypeParam)
	accessParam := databaseIntParam(int(request.access))
	defer delete(accessParam)
	historyParam := databaseIntParam(int(request.historyVisibility))
	defer delete(historyParam)
	joinsParam := strings.clone_to_cstring(request.creatorJoins ? "true" : "false")
	defer delete(joinsParam)
	encryptedParam := strings.clone_to_cstring(request.encrypted ? "true" : "false")
	defer delete(encryptedParam)
	accessRolesParam := databaseIntArrayParam(request.accessRoleIds[:])
	defer delete(accessRolesParam)
	params := [?][^]byte {
		transmute([^]byte)creatorUserIDParam,
		transmute([^]byte)nameCString,
		transmute([^]byte)descriptionCString,
		transmute([^]byte)roomTypeParam,
		transmute([^]byte)accessParam,
		transmute([^]byte)historyParam,
		transmute([^]byte)joinsParam,
		transmute([^]byte)encryptedParam,
		transmute([^]byte)accessRolesParam,
	}
	result := databaseExecParams(conn, DATABASE_CREATE_ROOM_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}

	outcome := databaseGetText(result, 0, 9)
	defer delete(outcome)
	if outcome == "not_permitted" {
		return databaseSuccess(common.DatabaseRoomMutationResult{notPermitted = true})
	}
	if outcome == "unknown_role" {
		return databaseSuccess(common.DatabaseRoomMutationResult{refusal = .UnknownAccessRole})
	}
	room, roomOK := databaseGetRoomSummary(result, 0, 0)
	if !roomOK {
		return databaseErrorResponse(strings.clone("database returned invalid room ID"))
	}
	added := databaseGetText(result, 0, 10)
	defer delete(added)
	creatorMask, _ := databaseGetInt(result, 0, 11)
	room.myPermissions = common.roomPermissionsFromMask(i64(creatorMask))
	return databaseSuccess(
		common.DatabaseRoomMutationResult {
			changed = true,
			room = room,
			isMember = databaseGetBool(result, 0, 8),
			addedUserIDs = databaseParseIDList(added),
		},
	)
}

// Switching a room to Public ($5 = 1) adds every account but restricted ones (protocol 25, D11) in
// the same statement; column 8 lists the accounts it added. Switching away from Public keeps every
// member. The history setting never changes. Protocol 18: the edit applies only when $6 is the
// room's encrypted flag and, for an encrypted room, $5 its access (an encrypted room's access
// changes through a signed SetAccess log entry). It always returns one row; columns 9 and 10 are
// the room's flag and access before the edit (NULL for no such room), so a refusal can say why.
//
// Protocol 23 (#95): $7 is the requester, who must hold ManageRooms; column 11 says whether it
// does, and without it nothing changes.
//
// Protocol 24 (#96): $8 is the access roles (an ascending bigint array, empty unless $5 is 4).
// Without ManageRooms, the room's EditRoom is enough when $5 and $8 are the room's own access
// and access roles (only the name, description and type change). An access role that is
// unknown or built in changes nothing (column 13). The access roles become $8, and a Role
// room's members become exactly their holders: column 8 lists who joined (for a switch to
// Public too) and column 12 who left, whose read markers go as on a protocol 15 removal. A
// switch away from Role keeps the members.
//
// #164: a room code works only for a Member or Admin invite room (DATABASE_REGISTER_SQL), so an
// edit that leaves the room Public or Role revokes the room's codes for good: turning it back
// into an invite room later does not bring them back. Column 14 says who made them
// (DATABASE_REVOKED_INVITE_CREATORS_SQL).
DATABASE_EDIT_ROOM_SQL ::
	"WITH actor AS (SELECT " + DATABASE_SERVER_PERMISSIONS_OPEN_SQL +
	DATABASE_ACTING_ACCOUNT_OPEN_SQL + "$7" + DATABASE_ACTING_ACCOUNT_CLOSE_SQL +
	DATABASE_SERVER_PERMISSIONS_CLOSE_SQL + " AS server_mask, " +
	DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "$7" + DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "$1" +
	DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + " AS room_mask), " +
	"current AS (SELECT encrypted, access, COALESCE((SELECT array_agg(ar.role_id " +
	"ORDER BY ar.role_id) FROM room_access_roles ar WHERE ar.room_id = $1), " +
	"'{}'::bigint[]) AS access_roles FROM rooms WHERE id = $1), " +
	"permitted AS (SELECT ((a.server_mask & " + DATABASE_PERMISSION_MANAGE_ROOMS_SQL +
	") <> 0 OR ((a.room_mask & " + DATABASE_ROOM_PERMISSION_EDIT_ROOM_SQL + ") <> 0 " +
	"AND EXISTS (SELECT 1 FROM current c WHERE c.access = $5::smallint " +
	"AND c.access_roles = $8::bigint[]))) AS ok FROM actor a), " +
	"bad_roles AS (SELECT 1 FROM unnest($8::bigint[]) w(role_id) LEFT JOIN server_roles r " +
	"ON r.id = w.role_id WHERE r.id IS NULL OR r.builtin), " +
	"updated AS (UPDATE rooms SET name = $2, description = $3, " +
	"room_type = $4::smallint, access = $5::smallint WHERE id = $1 " +
	"AND (SELECT ok FROM permitted) AND NOT EXISTS (SELECT 1 FROM bad_roles) " +
	"AND encrypted = $6::boolean AND (NOT encrypted OR access = $5::smallint) " +
	"RETURNING id, name, description, room_type, access, history_visibility, encrypted, " +
	"log_version), " +
	"roles_removed AS (DELETE FROM room_access_roles ar USING updated u " +
	"WHERE ar.room_id = u.id AND NOT (ar.role_id = ANY($8::bigint[]))), " +
	"roles_added AS (INSERT INTO room_access_roles (room_id, role_id) " +
	"SELECT u.id, w.role_id FROM updated u CROSS JOIN unnest($8::bigint[]) w(role_id) " +
	"ON CONFLICT DO NOTHING), " +
	"holders AS (SELECT DISTINCT h.user_id FROM user_server_roles h " +
	"WHERE h.role_id = ANY($8::bigint[])), " +
	"added AS (INSERT INTO room_members (room_id, user_id) " +
	"SELECT updated.id, users.id FROM updated CROSS JOIN users " +
	"WHERE updated.access = 1 AND NOT users.restricted " +
	"OR (updated.access = 4 AND users.id IN (SELECT user_id FROM holders)) " +
	"ON CONFLICT DO NOTHING RETURNING user_id), " +
	"removed AS (DELETE FROM room_members m USING updated u WHERE m.room_id = u.id " +
	"AND u.access = 4 AND m.user_id NOT IN (SELECT user_id FROM holders) RETURNING m.user_id), " +
	"unmarked AS (DELETE FROM room_read_markers k USING removed r " +
	"WHERE k.room_id = $1 AND k.user_id = r.user_id), " +
	"revoked AS (" +
	DATABASE_REVOKE_ROOM_INVITES_SQL +
	"FROM updated u WHERE invites.room_id = u.id AND u.access IN (1, 4) " +
	DATABASE_REVOKE_ROOM_INVITES_RETURNING_SQL +
	") " +
	"SELECT u.id::text, u.name, u.description, u.room_type::text, u.access::text, " +
	"u.history_visibility::text, u.encrypted::text, u.log_version::text, " +
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM added), ''), " +
	"(SELECT encrypted FROM current)::text, (SELECT access FROM current)::text, " +
	"(SELECT ok FROM permitted)::text, " +
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM removed), ''), " +
	"EXISTS (SELECT 1 FROM bad_roles)::text, " +
	DATABASE_REVOKED_INVITE_CREATORS_SQL +
	" FROM (SELECT 1) AS one LEFT JOIN updated u ON true"

databaseExecuteEditRoom :: proc(
	conn: pg.Conn,
	request: common.DatabaseEditRoomRequest,
) -> common.DatabaseQueryResponse {
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	nameCString, _ := strings.clone_to_cstring(request.name)
	defer delete(nameCString)
	descriptionCString, _ := strings.clone_to_cstring(request.description)
	defer delete(descriptionCString)
	roomTypeParam := databaseIntParam(int(request.roomType))
	defer delete(roomTypeParam)
	accessParam := databaseIntParam(int(request.access))
	defer delete(accessParam)
	encryptedParam := strings.clone_to_cstring(request.encrypted ? "true" : "false")
	defer delete(encryptedParam)
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	accessRolesParam := databaseIntArrayParam(request.accessRoleIds[:])
	defer delete(accessRolesParam)
	params := [?][^]byte {
		transmute([^]byte)roomIDParam,
		transmute([^]byte)nameCString,
		transmute([^]byte)descriptionCString,
		transmute([^]byte)roomTypeParam,
		transmute([^]byte)accessParam,
		transmute([^]byte)encryptedParam,
		transmute([^]byte)actorParam,
		transmute([^]byte)accessRolesParam,
	}
	result := databaseExecParams(conn, DATABASE_EDIT_ROOM_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}

	if !databaseGetBool(result, 0, 11) {
		return databaseSuccess(common.DatabaseRoomMutationResult{notPermitted = true})
	}
	mutation := common.DatabaseRoomMutationResult {
		changed = !pg.get_is_null(result, 0, 0),
	}
	if mutation.changed {
		mutation.room, _ = databaseGetRoomSummary(result, 0, 0)
		mutation.room.id = request.roomId
		added := databaseGetText(result, 0, 8)
		defer delete(added)
		mutation.addedUserIDs = databaseParseIDList(added)
		removed := databaseGetText(result, 0, 12)
		defer delete(removed)
		mutation.removedUserIDs = databaseParseIDList(removed)
		creators := databaseGetText(result, 0, 14)
		defer delete(creators)
		mutation.revokedInviteCreatorIDs = databaseParseIDList(creators)
	} else if databaseGetBool(result, 0, 13) {
		mutation.refusal = .UnknownAccessRole
	} else if !pg.get_is_null(result, 0, 9) {
		// The room exists, so the encryption rules refused the edit.
		if databaseGetBool(result, 0, 9) != request.encrypted {
			mutation.refusal = .EncryptionFlag
		} else {
			mutation.refusal = .EncryptedAccess
		}
	}
	return databaseSuccess(mutation)
}

// Protocol 23 (#95): $1 is the requester, who must hold ManageRooms, and $2 the room. One row:
// whether the requester may, whether a room was deleted, and the room's members before the
// delete (comma separated), which the router tells. The snapshot is read before the delete
// cascades the memberships away.
//
// #164: the room's codes are revoked with it, and column 3 says who made them
// (DATABASE_REVOKED_INVITE_CREATORS_SQL). invites.room_id is ON DELETE SET NULL, which runs
// after the statement, so the revoke still finds the codes by their room and the foreign key
// then clears it on the revoked rows.
DATABASE_DELETE_ROOM_SQL ::
	"WITH permitted AS (SELECT " + DATABASE_ACTOR_MANAGES_ROOMS_SQL + " AS ok), " +
	"members AS (SELECT user_id FROM room_members WHERE room_id = $2::bigint), " +
	"deleted AS (DELETE FROM rooms WHERE id = $2::bigint AND (SELECT ok FROM permitted) " +
	"RETURNING id), " +
	"revoked AS (" +
	DATABASE_REVOKE_ROOM_INVITES_SQL +
	"FROM deleted d WHERE invites.room_id = d.id " +
	DATABASE_REVOKE_ROOM_INVITES_RETURNING_SQL +
	") " +
	"SELECT (SELECT ok FROM permitted)::text, EXISTS (SELECT 1 FROM deleted)::text, " +
	"COALESCE((SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM members), ''), " +
	DATABASE_REVOKED_INVITE_CREATORS_SQL

databaseExecuteDeleteRoom :: proc(
	conn: pg.Conn,
	request: common.DatabaseDeleteRoomRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	roomIDParam := databaseIntParam(request.roomId)
	defer delete(roomIDParam)
	params := [?][^]byte{transmute([^]byte)actorParam, transmute([^]byte)roomIDParam}
	result := databaseExecParams(conn, DATABASE_DELETE_ROOM_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	if !databaseGetBool(result, 0, 0) {
		return databaseSuccess(common.DatabaseRoomMutationResult{notPermitted = true})
	}
	mutation := common.DatabaseRoomMutationResult {
		changed = databaseGetBool(result, 0, 1),
	}
	if mutation.changed {
		members := databaseGetText(result, 0, 2)
		defer delete(members)
		mutation.memberUserIDs = databaseParseIDList(members)
		creators := databaseGetText(result, 0, 3)
		defer delete(creators)
		mutation.revokedInviteCreatorIDs = databaseParseIDList(creators)
	}
	return databaseSuccess(mutation)
}

databaseExecuteRequest :: proc(
	conn: pg.Conn,
	request: common.DatabaseQueryRequest,
) -> common.DatabaseQueryResponse {
	// The worker never frees its temporary memory, and no response is in it.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	databaseRefusedSQLState = {}
	switch r in request {
	case common.DatabaseOwnDevicesRequest:
		return databaseExecuteOwnDevices(conn, r)
	case common.DatabaseRemoveAddedByLostRequest:
		return databaseExecuteRemoveAddedByLost(conn, r)
	case common.DatabaseReplaceAccountRequest:
		return databaseExecuteReplaceAccount(conn, r)
	case common.DatabaseUserIdentityRequest:
		return databaseExecuteUserIdentity(conn, r)
	case common.DatabaseRoomListRequest:
		return databaseExecuteListRoomsForUser(conn, r)
	case common.DatabaseRoomMemberListRequest:
		return databaseExecuteListRoomMemberUserIDs(conn, r)
	case common.DatabasePostRoomChatMessageRequest:
		return databaseExecutePostRoomChatMessage(conn, r)
	case common.DatabaseRoomHistoryRequest:
		return databaseExecuteGetRoomHistory(conn, r)
	case common.DatabaseCreateRoomRequest:
		return databaseExecuteCreateRoom(conn, r)
	case common.DatabaseEditRoomRequest:
		return databaseExecuteEditRoom(conn, r)
	case common.DatabaseDeleteRoomRequest:
		return databaseExecuteDeleteRoom(conn, r)
	case common.DatabaseRoomMemberActionRequest:
		return databaseExecuteRoomMemberAction(conn, r)
	case common.DatabaseAdminRoomListRequest:
		return databaseExecuteAdminRoomList(conn, r)
	case common.DatabasePostDirectMessageRequest:
		return databaseExecutePostDirectMessage(conn, r)
	case common.DatabaseDirectHistoryRequest:
		return databaseExecuteGetDirectHistory(conn, r)
	case common.DatabaseDirectConversationListRequest:
		return databaseExecuteListDirectConversations(conn, r)
	case common.DatabaseUserDirectoryRequest:
		return databaseExecuteListUsers(conn, r)
	case common.DatabaseMarkReadRequest:
		return databaseExecuteMarkRead(conn, r)
	case common.DatabaseAdminUserRequest:
		return databaseExecuteAdminUser(conn, r)
	case common.DatabasePublishEncryptionKeyRequest:
		return databaseExecutePublishEncryptionKey(conn, r)
	case common.DatabaseFetchUserKeysRequest:
		return databaseExecuteFetchUserKeys(conn, r)
	case common.DatabaseAppendRoomLogRequest:
		return databaseExecuteAppendRoomLog(conn, r)
	case common.DatabaseFetchRoomLogRequest:
		return databaseExecuteFetchRoomLog(conn, r)
	case common.DatabaseStoreRoomKeyEnvelopeRequest:
		return databaseExecuteStoreRoomKeyEnvelope(conn, r)
	case common.DatabaseFetchRoomKeysRequest:
		return databaseExecuteFetchRoomKeys(conn, r)
	case common.DatabaseRejectRoomKeyEnvelopeRequest:
		return databaseExecuteRejectRoomKeyEnvelope(conn, r)
	case common.DatabaseRoleRequest:
		return databaseExecuteRoleRequest(conn, r)
	case common.DatabaseRoomPermissionsRequest:
		return databaseExecuteRoomPermissions(conn, r)
	case common.DatabaseRoomKeyRequestCheckRequest:
		return databaseExecuteRoomKeyRequestCheck(conn, r)
	case common.DatabaseRegisterRequest:
		return databaseExecuteRegisterDevice(conn, r)
	case common.DatabaseSyncMessagesRequest:
		return databaseExecuteSyncMessages(conn, r)
	case common.DatabaseChangedDirectsRequest:
		return databaseExecuteChangedDirects(conn, r)
	case common.DatabaseSyncMarksRequest:
		return databaseExecuteSyncMarks(conn, r)
	case common.DatabaseDevicesRequest:
		return databaseExecuteDevices(conn, r)
	case common.DatabaseInviteRequest:
		return databaseExecuteInviteRequest(conn, r)
	case common.DatabaseRegistrationRequestsRequest:
		return databaseExecuteRegistrationRequests(conn, r)
	case common.DatabaseRegistrationModeRequest:
		return databaseExecuteRegistrationMode(conn, r)
	case common.DatabaseSharedRoomsRequest:
		return databaseExecuteSharedRooms(conn, r)
	case common.DatabaseRestrictedUsersRequest:
		return databaseExecuteRestrictedUsers(conn)
	case common.DatabaseRestrictedChangesRequest:
		return databaseExecuteRestrictedChanges(conn, r)
	case common.DatabaseRepairDevicesRequest:
		return databaseExecuteRepairDevices(conn, r)
	case common.DatabaseKnownAccountsRequest:
		return databaseExecuteKnownAccounts(conn)
	case common.DatabaseAccountChangesRequest:
		return databaseExecuteAccountChanges(conn, r)
	case common.DatabaseAttachmentRequest:
		return databaseExecuteAttachmentRequest(conn, r)
	case common.DatabaseMessageChangeRequest:
		return databaseExecuteMessageChange(conn, r)
	case common.DatabaseUnknownOutcomeRequest:
		return databaseExecuteUnknownOutcome(conn, r)
	case common.DatabaseReportMessageRequest:
		return databaseExecuteReportMessage(conn, r)
	case common.DatabaseListMessageReportsRequest:
		return databaseExecuteListMessageReports(conn, r)
	case common.DatabaseCloseMessageReportRequest:
		return databaseExecuteCloseMessageReport(conn, r)
	case common.DatabaseSweepMessageReportsRequest:
		return databaseExecuteSweepMessageReports(conn)
	case common.DatabaseRoomLogRepairRequest:
		return databaseExecuteRoomLogRepair(conn, r)
	case common.DatabaseModerationRequest:
		return databaseExecuteModerationRequest(conn, r)
	case common.DatabaseVideoSettingsRequest:
		return databaseExecuteVideoSettings(conn, r)
	case nil:
		return databaseErrorResponse(strings.clone("missing database query"))
	}
	return databaseErrorResponse(strings.clone("missing database query"))
}

databaseRuntimeConninfo :: proc(config: ServerConfig) -> cstring {
	return fmt.caprintf(
		"host=%s port=%d user=%s password=%s dbname=%s connect_timeout=%d %s",
		config.databaseURL,
		config.databasePort,
		config.databaseUser,
		config.databasePass,
		config.databaseName,
		DATABASE_CONNECT_TIMEOUT_SECONDS,
		DATABASE_CONNECTION_OPTIONS,
	)
}

databaseOpenRuntimeConnectionWithHooks :: proc(
	config: ServerConfig,
	connectdbProc: DatabaseConnectDBProc,
	statusProc: DatabaseConnectionStatusProc,
	errorMessageProc: DatabaseConnectionErrorProc,
	finishProc: DatabaseConnectionFinishProc,
) -> (
	pg.Conn,
	string,
) {
	conninfo := databaseRuntimeConninfo(config)
	defer delete(conninfo)

	conn := connectdbProc(conninfo)
	if conn != nil && statusProc(conn) == .Ok {
		return conn, ""
	}

	detail := ""
	if conn != nil {
		detail = cloneCStringOrEmpty(errorMessageProc(conn))
		finishProc(conn)
	}
	if len(detail) == 0 {
		detail = strings.clone("unknown PostgreSQL connection error")
	}

	err := fmt.aprintf(
		"database connection failed for %s@%s:%d/%s: %s",
		config.databaseUser,
		config.databaseURL,
		config.databasePort,
		config.databaseName,
		detail,
	)
	delete(detail)
	return nil, err
}

databaseOpenRuntimeConnection :: proc(config: ServerConfig) -> (pg.Conn, string) {
	return databaseOpenRuntimeConnectionWithHooks(
		config,
		pg.connectdb,
		pg.status,
		pg.error_message,
		pg.finish,
	)
}

DATABASE_IDLE_WAIT :: 100 * time.Millisecond

// Database process entry point
// Runs the database queries from the main thread on one PostgreSQL connection
// (database_connection.odin), one at a time and in order.
databaseServerLoop :: proc(pm: ^ProcessManager) {
	fmt.printfln("[Database] Database server loop started (PID: %d)", os.get_pid())
	databaseEndpoint, ipcInitErr := IPC_Client_init(&pm.config.databaseContext)
	if ipcInitErr != nil {
		fmt.eprintfln("[Database] Failed to initialize coordinator endpoint: %s", ipcInitErr)
		return
	}
	pm.config.databaseEndpoint = databaseEndpoint
	defer IPC_Client_deinit(&pm.config.databaseContext)

	// A failed start, a taken server lock or a refused migration included, becomes a [Startup]
	// error in main.
	worker := DatabaseWorker_init(pm.config, databaseEndpoint)
	defer DatabaseWorker_deinit(&worker)
	if startupErr := databaseWorkerStart(&worker, &pm.shouldShutdown); len(startupErr) > 0 {
		sendErr := IPC_Client_send(
			pm.config.databaseEndpoint,
			DatabaseStartupFailed{error = startupErr},
		)
		if sendErr != nil {
			fmt.eprintfln("[Database] %s", startupErr)
			delete(startupErr)
		}
		return
	}

	readyErr := IPC_Client_send(pm.config.databaseEndpoint, DatabaseStartupReady{})
	if readyErr != nil {
		fmt.eprintfln("[Database] Failed to report startup readiness")
		return
	}

	// #116: changes made in the database (database_notifications.odin), on a connection and a
	// thread of their own so they never delay a query. After readiness, so the migration has
	// created the triggers; stopped before this worker returns, so a restart starts a new one.
	changeListener := databaseChangeListenerStart(
		databaseListenerConninfo(pm.config^),
		pm.config.databaseEndpoint,
		pm.config.databaseStatementLimit,
	)
	defer databaseChangeListenerStop(changeListener)

	running := true
	for running {
		message, err := IPC_Client_poll(pm.config.databaseEndpoint)
		if err != nil {
			// Notices a connection that went away while nobody asked for anything (#276).
			databaseWorkerTick(&worker)
			// Shutdown and restart arrive as messages, so a long wait is safe.
			IPC_Client_wait(pm.config.databaseEndpoint, DATABASE_IDLE_WAIT)
			continue
		}

		#partial switch msg in message {
		case DatabaseQuery:
			response := databaseWorkerAnswer(&worker, msg.request)
			IPC_Client_send(
				pm.config.databaseEndpoint,
				DatabaseQueryResult{request_id = msg.request_id, response = response},
			)
		case ProcessShutdown:
			fmt.printfln("[Database] Received shutdown signal")
			running = false
		case ProcessRestart:
			fmt.printfln("[Database] Received restart signal")
			running = false
		case Wake:
		// No-op, just wake up to check for shutdown/restart signals
		case:
			fmt.eprintfln("[Database] Received unsupported message type")
		}
	}

	fmt.printfln("[Database] Process shutting down")
}
