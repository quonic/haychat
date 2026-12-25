package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "pg"

// Encrypted rooms' member logs (protocol 18, migration 7, e2ee-design.md 6.1, 6.2).
//
// An append is one transaction on the database worker's connection:
//
// 1. Lock the room row (FOR UPDATE) and read its flag, head version, mode, creator and the
//    requester's ManageRooms and ManageRoomMembers permissions (protocol 23) and membership.
// 2. Replay every stored entry with common.replayRoomLogDevices (no pins: the server has none), so
//    the state it validates against is the log's, never room_members. A stored log that does not
//    replay, or whose head is not rooms.log_version, refuses every append (Damaged).
// 3. Protocol 55 (#86): write a SetDevices for every device list that the log lacks something of
//    (database_room_log_devices.odin). They stay whatever becomes of the entry, which is refused
//    with Conflict because of them.
// 4. Validate the new entry with RoomLogDeviceState_validate. The server's "pins" are the accounts'
//    users.public_key: every identity key an entry names must be the named account's own key,
//    and an account without one cannot be named. Then check the server's own rules of design 5.1
//    on top (below).
// 5. Store the entry, move rooms.log_version, apply it to room_members (and room_log_managers,
//    and rooms.access for SetAccess), do 3 once more for the accounts it let in, and commit.
//
// The server's rules: every signed entry's actor is the requester, with the session's device
// (protocol 55). Create needs ManageRooms
// (protocol 23; the admin role before it) and the room's creator, on a room at version 0, with
// the room's own access and history. Add needs ManageMembers in the room (protocol 24: the
// server's ManageRoomMembers, an admin, or a member's room grant;
// database_room_permissions.odin), or membership of a Member invite room (room_members).
// SetAccess needs ManageRooms. A Remove signed by a manager, a
// Leave, and the manager changes need nothing beyond the log's rules. Unsigned entries come
// only from the server itself (databaseExecuteServerRoomLogRemove, for a ClientRemoveRoomMember
// of an account holding ManageRoomMembers, and protocol 32's ban, databaseRoomLogRemoveBanned,
// which runs the same removal for every encrypted room the banned account is a member of and,
// since protocol 33 (#195), then removes it as a manager with an unsigned RemoveManager).
//
// Replaying on every append costs one signature check per stored entry; a room's log grows by
// one entry per membership change, so this stays small next to the round trip. Nothing here
// allocates from the temporary allocator.

// $1 the requester, $2 the room. No row for a room that does not exist.
DATABASE_ROOM_LOG_LOCK_SQL ::
	"SELECT r.encrypted::text, r.log_version::text, r.access::text, " +
	"r.history_visibility::text, COALESCE(r.created_by_user_id, 0)::text, " +
	"(" + DATABASE_ACTOR_MANAGES_ROOMS_SQL + ")::text, " +
	"EXISTS (SELECT 1 FROM room_members rm WHERE rm.room_id = r.id " +
	"AND rm.user_id = " + DATABASE_ACTOR_ACCOUNT_SQL + ")::text, " +
	"((" + DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "$1" + DATABASE_ROOM_PERMISSIONS_ROOM_SQL +
	"r.id" + DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + " & " +
	DATABASE_ROOM_PERMISSION_MANAGE_MEMBERS_SQL + ") <> 0)::text " +
	"FROM rooms r WHERE r.id = $2::bigint FOR UPDATE"

// A ban's lock (protocol 32, #72) does not wait: a room another connection holds is reported
// to the admin instead of holding up the database worker. Nor does the one for a stored device list
// (protocol 55).
DATABASE_ROOM_LOG_LOCK_NOWAIT_SQL :: DATABASE_ROOM_LOG_LOCK_SQL + " NOWAIT"

// $1 an account: the encrypted rooms it is a member or (protocol 33, #195) a log manager of, in
// the order in which a ban or a stored device list locks them.
DATABASE_ROOM_LOG_ACCOUNT_ROOMS_SQL ::
	"SELECT r.id::text FROM rooms r WHERE r.encrypted AND (" +
	"EXISTS (SELECT 1 FROM room_members rm WHERE rm.room_id = r.id " +
	"AND rm.user_id = $1::bigint) OR " +
	"EXISTS (SELECT 1 FROM room_log_managers m WHERE m.room_id = r.id " +
	"AND m.user_id = $1::bigint)) ORDER BY r.id"

// PostgreSQL's lock_not_available, what a NOWAIT lock of a held row fails with.
DATABASE_LOCK_NOT_AVAILABLE_SQLSTATE :: "55P03"

// Ordered by the column itself: the output column of the same name is text.
DATABASE_ROOM_LOG_ENTRIES_SQL ::
	"SELECT e.version::text, encode(e.entry, 'hex') FROM room_log_entries e " +
	"WHERE e.room_id = $1::bigint ORDER BY e.version"

// The identity keys of the accounts in $1 (a Postgres array literal); accounts without a key
// are left out, like unknown ones.
DATABASE_ROOM_LOG_KEYS_SQL ::
	"SELECT id::text, encode(public_key, 'hex'), restricted::text FROM users " +
	"WHERE id = ANY($1::bigint[]) AND public_key IS NOT NULL"

DATABASE_ROOM_LOG_INSERT_SQL ::
	"INSERT INTO room_log_entries (room_id, version, entry) " +
	"VALUES ($1::bigint, $2::bigint, decode($3::text, 'hex'))"

// $3 is the room's access after the entry (unchanged unless the entry is a SetAccess).
DATABASE_ROOM_LOG_HEAD_SQL ::
	"UPDATE rooms SET log_version = $2::bigint, access = $3::smallint WHERE id = $1::bigint"

DATABASE_ROOM_LOG_ADD_MEMBER_SQL ::
	"INSERT INTO room_members (room_id, user_id) VALUES ($1::bigint, $2::bigint) " +
	"ON CONFLICT DO NOTHING RETURNING user_id::text"

// Like a protocol 15 removal, the read marker goes too, so someone added again starts over.
DATABASE_ROOM_LOG_REMOVE_MEMBER_SQL ::
	"WITH changed AS (DELETE FROM room_members WHERE room_id = $1::bigint " +
	"AND user_id = $2::bigint RETURNING user_id), " +
	"unmarked AS (DELETE FROM room_read_markers WHERE room_id = $1::bigint " +
	"AND user_id = $2::bigint AND EXISTS (SELECT 1 FROM changed)) " +
	"SELECT user_id::text FROM changed"

// Makes room_log_managers the set $2 (a Postgres array literal).
DATABASE_ROOM_LOG_SET_MANAGERS_SQL ::
	"WITH wanted AS (SELECT unnest($2::bigint[]) AS user_id), " +
	"removed AS (DELETE FROM room_log_managers m WHERE m.room_id = $1::bigint " +
	"AND m.user_id NOT IN (SELECT user_id FROM wanted)) " +
	"INSERT INTO room_log_managers (room_id, user_id) SELECT $1::bigint, w.user_id " +
	"FROM wanted w JOIN users u ON u.id = w.user_id ON CONFLICT DO NOTHING"

// $1 the requester, $2 the room, $3 afterVersion, $4 the page size plus one. Members, managers
// and accounts holding ManageRooms or ManageRoomMembers (protocol 23) may read; anyone else,
// and every request for a room that does not exist, reads as not allowed. One row with NULL
// entry columns when there is nothing to send.
DATABASE_FETCH_ROOM_LOG_SQL ::
	"WITH room AS (SELECT id, encrypted, log_version FROM rooms WHERE id = $2::bigint), " +
	"allowed AS (SELECT EXISTS (SELECT 1 FROM room) AND (" +
	"" + DATABASE_ACTOR_MANAGES_ROOMS_SQL + " OR " + DATABASE_ACTOR_MANAGES_ROOM_MEMBERS_SQL +
	" " +
	"OR EXISTS (SELECT 1 FROM room_members WHERE room_id = $2::bigint " +
	"AND user_id = $1::bigint) " +
	"OR EXISTS (SELECT 1 FROM room_log_managers WHERE room_id = $2::bigint " +
	"AND user_id = $1::bigint)) AS ok) " +
	"SELECT (SELECT ok FROM allowed)::text, " +
	"COALESCE((SELECT encrypted FROM room), false)::text, " +
	"COALESCE((SELECT log_version FROM room), 0)::text, e.version::text, " +
	"encode(e.entry, 'hex') FROM (SELECT 1) AS one LEFT JOIN LATERAL (" +
	"SELECT version, entry FROM room_log_entries WHERE room_id = $2::bigint " +
	"AND version > $3::bigint AND (SELECT ok FROM allowed) " +
	"ORDER BY version LIMIT $4::bigint) e ON true ORDER BY e.version"

// What the lock statement read.
@(private)
RoomLogLockedRoom :: struct {
	found:             bool,
	encrypted:         bool,
	logVersion:        int,
	access:            common.RoomAccess,
	historyVisibility: common.RoomHistoryVisibility,
	createdBy:         int,
	actorManagesRooms:   bool,
	actorIsMember:       bool,
	actorManagesMembers: bool,
}

// The accounts' identity keys, the server's stand-in for pins during validation.
@(private = "file")
RoomLogKeyTable :: struct {
	keys:       map[int]common.IdentityPublicKeyBytes,
	// Protocol 25 (D11): the named accounts that are restricted.
	restricted: map[int]bool,
}

// A named account without a key reports a zero pin, so any key the entry names mismatches.
@(private = "file")
roomLogKeyTableLookup :: proc(
	userData: rawptr,
	userID: int,
) -> (
	identityKey: common.IdentityPublicKeyBytes,
	pinned: bool,
) {
	table := (^RoomLogKeyTable)(userData)
	key, found := table.keys[userID]
	if !found {
		return {}, true
	}
	return key, true
}

@(private)
databaseRoomLogExec :: proc(conn: pg.Conn, query: cstring) -> bool {
	result := databaseExec(conn, query)
	if result == nil {
		return false
	}
	defer pg.clear(result)
	return pg.result_status(result) == .Command_OK
}

// A transaction of its own, or a savepoint inside the caller's (the SQL tests run every test
// in one transaction they roll back; a ban, database_admin.odin, uses it for its own).
RoomLogTransaction :: struct {
	nested: bool,
}

databaseRoomLogBegin :: proc(conn: pg.Conn) -> (transaction: RoomLogTransaction, ok: bool) {
	transaction.nested = pg.transaction_status(conn) == .In_Trans
	if transaction.nested {
		return transaction, databaseRoomLogExec(conn, "SAVEPOINT haychat_room_log")
	}
	return transaction, databaseRoomLogExec(conn, "BEGIN")
}

databaseRoomLogCommit :: proc(conn: pg.Conn, transaction: RoomLogTransaction) -> bool {
	if transaction.nested {
		return databaseRoomLogExec(conn, "RELEASE SAVEPOINT haychat_room_log")
	}
	return databaseRoomLogExec(conn, "COMMIT")
}

databaseRoomLogRollback :: proc(conn: pg.Conn, transaction: RoomLogTransaction) {
	if transaction.nested {
		_ = databaseRoomLogExec(conn, "ROLLBACK TO SAVEPOINT haychat_room_log")
		_ = databaseRoomLogExec(conn, "RELEASE SAVEPOINT haychat_room_log")
		return
	}
	_ = databaseRoomLogExec(conn, "ROLLBACK")
}

// Rolls back because the last step failed, and answers with why. It is read before the rollback:
// that one succeeds, which empties libpq's error, and neither the log nor the client would be told
// anything.
databaseRoomLogRollbackFailed :: proc(
	conn: pg.Conn,
	transaction: RoomLogTransaction,
) -> common.DatabaseQueryResponse {
	failure := databaseConnectionError(conn)
	databaseRoomLogRollback(conn, transaction)
	return failure
}

// Runs a statement with text parameters. The caller clears a non-nil result.
@(private)
databaseRoomLogQuery :: proc(conn: pg.Conn, query: cstring, values: []string) -> pg.Result {
	params := make([][^]byte, len(values))
	defer delete(params)
	cstrings := make([]cstring, len(values))
	defer {
		for value in cstrings {
			delete(value)
		}
		delete(cstrings)
	}
	for value, index in values {
		cstrings[index] = strings.clone_to_cstring(value)
		params[index] = transmute([^]byte)cstrings[index]
	}
	return databaseExecParams(conn, query, params)
}

// A Postgres array literal of ids, "{1,2,3}". The caller frees it.
@(private)
databaseRoomLogIDArray :: proc(ids: []int) -> string {
	builder := strings.builder_make()
	strings.write_byte(&builder, '{')
	for id, index in ids {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		strings.write_int(&builder, id)
	}
	strings.write_byte(&builder, '}')
	return strings.to_string(builder)
}

// Locks roomID's row and reads it. With noWait a row another connection holds is not waited
// for: locked is true (ok too, nothing found), and the caller's transaction is aborted until it
// rolls back to a savepoint.
@(private)
databaseRoomLogLock :: proc(
	conn: pg.Conn,
	actorUserID, roomID: int,
	noWait := false,
) -> (
	room: RoomLogLockedRoom,
	ok: bool,
	locked: bool,
) {
	actorText := fmt.aprintf("%d", actorUserID)
	defer delete(actorText)
	roomText := fmt.aprintf("%d", roomID)
	defer delete(roomText)
	query: cstring = noWait ? DATABASE_ROOM_LOG_LOCK_NOWAIT_SQL : DATABASE_ROOM_LOG_LOCK_SQL
	result := databaseRoomLogQuery(conn, query, {actorText, roomText})
	if result == nil {
		return {}, false, false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		state := string(pg.result_error_field(result, .SQL_State))
		if noWait && state == DATABASE_LOCK_NOT_AVAILABLE_SQLSTATE {
			databaseRefusedSQLState = {} // the request goes on without this room
			return {}, true, true
		}
		return {}, false, false
	}
	if pg.n_tuples(result) == 0 {
		return {}, true, false
	}
	room.found = true
	room.encrypted = databaseGetBool(result, 0, 0)
	room.logVersion = databaseGetIntOrZero(result, 0, 1)
	room.access = databaseGetRoomAccess(result, 0, 2)
	visibility := common.RoomHistoryVisibility(databaseGetIntOrZero(result, 0, 3))
	if !common.roomHistoryVisibilityIsSupported(visibility) {
		visibility = .FromJoin
	}
	room.historyVisibility = visibility
	room.createdBy = databaseGetIntOrZero(result, 0, 4)
	room.actorManagesRooms = databaseGetBool(result, 0, 5)
	room.actorIsMember = databaseGetBool(result, 0, 6)
	room.actorManagesMembers = databaseGetBool(result, 0, 7)
	return room, true, false
}

// The stored entries of roomID in version order (owned; free with common.deviceListsDelete). ok is
// false for a query failure; damaged is true for a row that is not hex or a version that is not the
// next.
@(private)
databaseRoomLogLoadEntries :: proc(
	conn: pg.Conn,
	roomID: int,
) -> (
	entries: [dynamic][]u8,
	ok: bool,
	damaged: bool,
) {
	roomText := fmt.aprintf("%d", roomID)
	defer delete(roomText)
	result := databaseRoomLogQuery(conn, DATABASE_ROOM_LOG_ENTRIES_SQL, {roomText})
	if result == nil {
		return nil, false, false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return nil, false, false
	}
	entries = make([dynamic][]u8, 0, int(pg.n_tuples(result)))
	for row in 0 ..< pg.n_tuples(result) {
		version := databaseGetIntOrZero(result, row, 0)
		entry, entryOK := databaseRoomLogHexBytes(result, row, 1)
		if !entryOK || version != len(entries) + 1 {
			delete(entry)
			return entries, true, true
		}
		append(&entries, entry)
	}
	return entries, true, false
}

@(private)
databaseRoomLogHexBytes :: proc(result: pg.Result, row, column: i32) -> ([]u8, bool) {
	text := databaseGetText(result, row, column)
	defer delete(text)
	if len(text) == 0 || len(text) % 2 != 0 {
		return nil, false
	}
	bytes := make([]u8, len(text) / 2)
	if !common.decodeHexIntoBuffer(text, bytes) {
		delete(bytes)
		return nil, false
	}
	return bytes, true
}

// Reads the identity keys of userIDs into table.keys.
@(private = "file")
databaseRoomLogLoadKeys :: proc(conn: pg.Conn, userIDs: []int, table: ^RoomLogKeyTable) -> bool {
	idArray := databaseRoomLogIDArray(userIDs)
	defer delete(idArray)
	result := databaseRoomLogQuery(conn, DATABASE_ROOM_LOG_KEYS_SQL, {idArray})
	if result == nil {
		return false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	for row in 0 ..< pg.n_tuples(result) {
		userID, idOK := databaseGetInt(result, row, 0)
		key: common.IdentityPublicKeyBytes
		if idOK && databaseGetHexBytes(result, row, 1, key[:]) {
			table.keys[userID] = key
			if databaseGetBool(result, row, 2) {
				table.restricted[userID] = true
			}
		}
	}
	return true
}

// The sorted keys of a log state's member or manager map, owned.
@(private)
roomLogSortedUserIDs :: proc(users: map[int]common.IdentityPublicKeyBytes) -> [dynamic]int {
	ids := make([dynamic]int, 0, len(users))
	for userID in users {
		append(&ids, userID)
	}
	for index in 1 ..< len(ids) {
		for cursor := index; cursor > 0 && ids[cursor - 1] > ids[cursor]; cursor -= 1 {
			ids[cursor - 1], ids[cursor] = ids[cursor], ids[cursor - 1]
		}
	}
	return ids
}

// What storing an applied entry changed.
@(private)
RoomLogStored :: struct {
	ok:                bool,
	membershipChanged: bool,
}

// Stores entry (already applied to state, which is the state after it) and applies it to the
// room's tables. Runs inside the caller's transaction, as a part of RoomLogWork_write.
@(private)
databaseRoomLogStore :: proc(
	conn: pg.Conn,
	roomID: int,
	entry: common.RoomLogEntry,
	data: []u8,
	state: ^common.RoomLogState,
) -> (
	stored: RoomLogStored,
) {
	roomText := fmt.aprintf("%d", roomID)
	defer delete(roomText)
	versionText := fmt.aprintf("%d", entry.version)
	defer delete(versionText)
	entryHex := common.encodeBytesToHex(data)
	defer delete(entryHex)
	insertValues := []string{roomText, versionText, entryHex}
	if !databaseRoomLogCommand(conn, DATABASE_ROOM_LOG_INSERT_SQL, insertValues) {
		return
	}
	accessText := fmt.aprintf("%d", int(state.access))
	defer delete(accessText)
	headValues := []string{roomText, versionText, accessText}
	if !databaseRoomLogCommand(conn, DATABASE_ROOM_LOG_HEAD_SQL, headValues) {
		return
	}

	memberID := 0
	adding := false
	#partial switch entry.action {
	case .Create:
		if entry.settings.creatorJoins {
			memberID = entry.actorUserID
			adding = true
		}
	case .Add:
		memberID = entry.targetUserID
		adding = true
	case .Remove, .Leave:
		memberID = entry.targetUserID
	}
	if memberID > 0 {
		memberText := fmt.aprintf("%d", memberID)
		defer delete(memberText)
		query: cstring = DATABASE_ROOM_LOG_REMOVE_MEMBER_SQL
		if adding {
			query = DATABASE_ROOM_LOG_ADD_MEMBER_SQL
		}
		result := databaseRoomLogQuery(conn, query, {roomText, memberText})
		if result == nil {
			return
		}
		statusOK := pg.result_status(result) == .Tuples_OK
		stored.membershipChanged = statusOK && pg.n_tuples(result) > 0
		pg.clear(result)
		if !statusOK {
			return
		}
	}

	if entry.action == .Create || entry.action == .AddManager || entry.action == .RemoveManager {
		managers := roomLogSortedUserIDs(state.managers)
		defer delete(managers)
		managerArray := databaseRoomLogIDArray(managers[:])
		defer delete(managerArray)
		result := databaseRoomLogQuery(
			conn,
			DATABASE_ROOM_LOG_SET_MANAGERS_SQL,
			{roomText, managerArray},
		)
		if result == nil {
			return
		}
		statusOK := pg.result_status(result) == .Command_OK
		pg.clear(result)
		if !statusOK {
			return
		}
	}
	stored.ok = true
	return
}

@(private)
databaseRoomLogCommand :: proc(conn: pg.Conn, query: cstring, values: []string) -> bool {
	result := databaseRoomLogQuery(conn, query, values)
	if result == nil {
		return false
	}
	defer pg.clear(result)
	return pg.result_status(result) == .Command_OK
}

// Which outcome a log rule's refusal is.
roomLogAppendOutcomeFor :: proc(err: common.RoomLogError) -> common.RoomLogAppendOutcome {
	#partial switch err {
	case .None:
		return .Applied
	case .VersionNotNext, .BadPrevHash:
		return .Conflict
	case .NotAuthorized, .Unsigned, .MalformedUnsigned:
		return .NotAuthorized
	case .RoomFull:
		return .RoomFull
	case .UnknownList:
		return .UnknownList
	case .UnknownDevice, .RemovedDevice:
		return .UnknownDevice
	}
	return .Invalid
}

// The server's own rules (design 5.1) for a signed entry the log's rules accepted.
roomLogServerAllows :: proc(
	room: RoomLogLockedRoomView,
	actorUserID: int,
	entry: common.RoomLogEntry,
) -> common.RoomLogAppendOutcome {
	if entry.actorUserID != actorUserID {
		return .NotAuthorized
	}
	#partial switch entry.action {
	case .Create:
		if !room.actorManagesRooms || room.createdBy != actorUserID {
			return .NotAuthorized
		}
		if int(entry.settings.access) != int(room.access) ||
		   int(entry.settings.historyVisibility) != int(room.historyVisibility) {
			return .Invalid
		}
	case .Add:
		if !room.actorManagesMembers && !(room.access == .MemberInvite && room.actorIsMember) {
			return .NotAuthorized
		}
		// Protocol 25 (D11): only member managers add a restricted account.
		if room.targetRestricted && !room.actorManagesMembers {
			return .NotAuthorized
		}
	case .SetAccess:
		if !room.actorManagesRooms {
			return .NotAuthorized
		}
	}
	return .Applied
}

// The parts of the locked room the server's rules read, for roomLogServerAllows (and its test).
RoomLogLockedRoomView :: struct {
	access:              common.RoomAccess,
	historyVisibility:   common.RoomHistoryVisibility,
	createdBy:           int,
	actorManagesRooms:   bool,
	actorIsMember:       bool,
	actorManagesMembers: bool,
	targetRestricted:    bool,
}

databaseExecuteAppendRoomLog :: proc(
	conn: pg.Conn,
	request: common.DatabaseAppendRoomLogRequest,
) -> common.DatabaseQueryResponse {
	if len(request.entry) == 0 || len(request.entry) > common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES {
		return databaseSuccess(
			common.DatabaseAppendRoomLogResult{outcome = .Invalid, logError = .TooLarge},
		)
	}
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	result, ok := databaseAppendRoomLogInTransaction(conn, request)
	if !ok || !databaseRoomLogCommit(conn, transaction) {
		common.RoomLogUpdate_deinit(&result.update)
		return databaseRoomLogRollbackFailed(conn, transaction)
	}
	return databaseSuccess(result)
}

// Everything between BEGIN and COMMIT. Not ok after a database error; otherwise result says what
// happened, and what was written stays, also when the entry was refused.
@(private = "file")
databaseAppendRoomLogInTransaction :: proc(
	conn: pg.Conn,
	request: common.DatabaseAppendRoomLogRequest,
) -> (
	result: common.DatabaseAppendRoomLogResult,
	ok: bool,
) {
	room, lockOK, _ := databaseRoomLogLock(conn, request.actorUserId, request.roomId)
	if !lockOK {
		return {}, false
	}
	if !room.found {
		return {outcome = .NotMember}, true
	}
	if !room.encrypted {
		return {outcome = .NotEncrypted}, true
	}
	work, loadOK, damaged := RoomLogWork_load(
		conn,
		request.roomId,
		room.logVersion,
		request.serverIdentityPublicKey,
	)
	if !loadOK || damaged {
		return {outcome = .Damaged}, loadOK
	}
	defer RoomLogWork_deinit(&work)
	RoomLogWork_addDevices(&work) or_return
	databaseAppendEntry(&work, room, request, &result) or_return
	if result.outcome == .Applied {
		RoomLogWork_addDevices(&work) or_return
	}
	result.update = RoomLogWork_takeUpdate(&work)
	return result, true
}

// The entry itself: result is everything but the update.
@(private = "file")
databaseAppendEntry :: proc(
	work: ^RoomLogWork,
	room: RoomLogLockedRoom,
	request: common.DatabaseAppendRoomLogRequest,
	result: ^common.DatabaseAppendRoomLogResult,
) -> (
	ok: bool,
) {
	// The accounts the entry names, so their keys can stand in for pins.
	managers: [common.ROOM_LOG_MANAGERS_MAX]common.RoomLogManager
	managerLists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
	decoded, decodeErr := common.decodeRoomLogDeviceEntry(
		request.entry,
		managers[:],
		managerLists[:],
	)
	if decodeErr != .None {
		result^ = {outcome = .Invalid, logError = decodeErr}
		return true
	}
	named := make([dynamic]int, 0, len(decoded.settings.managers) + 2)
	defer delete(named)
	if decoded.actorUserID > 0 {
		append(&named, decoded.actorUserID)
	}
	if decoded.targetUserID > 0 {
		append(&named, decoded.targetUserID)
	}
	for manager in decoded.settings.managers {
		append(&named, manager.userID)
	}
	table := RoomLogKeyTable {
		keys       = make(map[int]common.IdentityPublicKeyBytes),
		restricted = make(map[int]bool),
	}
	defer delete(table.keys)
	defer delete(table.restricted)
	if len(named) > 0 {
		databaseRoomLogLoadKeys(work.conn, named[:], &table) or_return
		RoomLogWork_findLists(work, request.entry, named[:]) or_return
	}
	pins := common.RoomLogContext {
		lookupPin   = roomLogKeyTableLookup,
		pinUserData = &table,
	}
	entry, validateErr := common.RoomLogDeviceState_validate(
		&work.state,
		request.entry,
		RoomLogWork_context(work, pins),
	)
	if validateErr != .None {
		result^ = {outcome = roomLogAppendOutcomeFor(validateErr), logError = validateErr}
		return true
	}
	if entry.actorDeviceKey != request.deviceKey {
		result.outcome = .NotAuthorized
		return true
	}
	view := RoomLogLockedRoomView {
		access              = room.access,
		historyVisibility   = room.historyVisibility,
		createdBy           = room.createdBy,
		actorManagesRooms   = room.actorManagesRooms,
		actorIsMember       = room.actorIsMember,
		actorManagesMembers = room.actorManagesMembers,
		targetRestricted    = table.restricted[decoded.targetUserID],
	}
	allowed := roomLogServerAllows(view, request.actorUserId, entry.base)
	if allowed != .Applied {
		result.outcome = allowed
		return true
	}
	written, membershipChanged, writeErr := RoomLogWork_write(work, request.entry, pins) or_return
	if writeErr != .None {
		result^ = {outcome = roomLogAppendOutcomeFor(writeErr), logError = writeErr}
		return true
	}
	result^ = {
		outcome           = .Applied,
		version           = written.version,
		action            = written.action,
		targetUserId      = written.action == .Create ? written.actorUserID : written.targetUserID,
		membershipChanged = membershipChanged,
		access            = common.RoomAccess(int(work.state.access)),
	}
	return true
}

// An admin's ClientRemoveRoomMember on an encrypted room (design 6.2): the server writes the
// log's unsigned Remove entry itself and applies it, in one transaction. Removing someone who
// is not a member of the verified log changes nothing.
databaseExecuteServerRoomLogRemove :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoomMemberActionRequest,
) -> common.DatabaseQueryResponse {
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	removal, _, ok := databaseServerRoomLogRemoveInTransaction(conn, request)
	if ok && (removal.outcome != .Applied || !removal.changed) {
		databaseRoomLogRollback(conn, transaction)
		return databaseSuccess(removal.result)
	}
	if !ok || !databaseRoomLogCommit(conn, transaction) {
		RoomLogRemoval_deinit(&removal)
		return databaseRoomLogRollbackFailed(conn, transaction)
	}
	return databaseSuccess(removal.result)
}

// wasMember and wasManager: the account was one and is none any more.
@(private = "file")
RoomLogRemoval :: struct {
	using result: common.DatabaseRoomMemberActionResult,
	wasMember:    bool,
	wasManager:   bool,
}

@(private = "file")
RoomLogRemoval_deinit :: proc(removal: ^RoomLogRemoval) {
	delete(removal.memberUserIDs)
	common.RoomLogUpdate_deinit(&removal.update)
	removal^ = {}
}

// The removal inside the caller's transaction, which is over after a database error (not ok). Before
// it the log gets the devices that it lacks (protocol 55). locked (only with noWait) means another
// connection holds the room: nothing changed, and the transaction is aborted until the caller
// rolls back to a savepoint.
//
// With asManager (a ban, protocol 33, #195), a target the verified log names as a manager
// is then removed as one too: the server's unsigned RemoveManager, after the Remove when it is
// also a member, even when it is the last manager. changed is set for either entry.
//
// decided (a ban) skips the requester's permission: the ban's own statement, or whoever wrote it
// to the database (#75), has decided already. Since protocol 47 (#113) a ban's requester need
// not manage the members of any room.
@(private = "file")
databaseServerRoomLogRemoveInTransaction :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoomMemberActionRequest,
	noWait := false,
	asManager := false,
	decided := false,
) -> (
	removal: RoomLogRemoval,
	locked: bool,
	ok: bool,
) {
	room, lockOK, roomLocked := databaseRoomLogLock(
		conn,
		request.actorUserId,
		request.roomId,
		noWait,
	)
	if !lockOK || roomLocked {
		return {}, roomLocked, lockOK
	}
	// The same order of refusals as an unencrypted removal.
	if !room.actorManagesMembers && !decided {
		removal.outcome = .AdminRequired
		return removal, false, true
	}
	if !room.found {
		removal.outcome = .UnknownRoom
		return removal, false, true
	}
	if !databaseRoomLogUserExists(conn, request.targetUserId) {
		removal.outcome = .UnknownUser
		return removal, false, true
	}
	work, loadOK, damaged := RoomLogWork_load(
		conn,
		request.roomId,
		room.logVersion,
		request.serverIdentityPublicKey,
	)
	if !loadOK || damaged {
		removal.outcome = .LogDamaged
		return removal, false, loadOK
	}
	defer RoomLogWork_deinit(&work)
	removal.outcome = .Applied
	removal.access = room.access
	targetKey, isMember := work.state.members[request.targetUserId]
	managerKey, isManager := work.state.managers[request.targetUserId]
	if !isMember && !(isManager && asManager) {
		return removal, false, true
	}
	if !RoomLogWork_addDevices(&work) {
		return removal, false, false
	}
	refused: common.RoomLogError
	if isMember {
		refused, ok = RoomLogWork_writeServerEntry(
			&work,
			.Remove,
			request.targetUserId,
			targetKey,
		)
		if !ok {
			return removal, false, false
		}
	}
	if isManager && asManager && refused == .None {
		refused, ok = RoomLogWork_writeServerEntry(
			&work,
			.RemoveManager,
			request.targetUserId,
			managerKey,
		)
		if !ok {
			return removal, false, false
		}
	}
	if refused != .None {
		// The caller rolls back what was written before.
		return {result = {outcome = .LogDamaged}}, false, true
	}
	removal.changed = true
	removal.wasMember = isMember
	removal.wasManager = isManager && asManager
	removal.memberUserIDs = roomLogSortedUserIDs(work.state.members)
	removal.update = RoomLogWork_takeUpdate(&work)
	return removal, false, true
}

// A ban (protocol 32, #72), inside the ban's transaction after DATABASE_ADMIN_BAN_SQL applied:
// the server's unsigned Remove of targetUserID in every encrypted room room_members lists it
// in, exactly as an admin's ClientRemoveRoomMember writes it, and (protocol 33, #195) then its
// unsigned RemoveManager in every encrypted room whose log names it as a manager
// (room_log_managers lists it), also the last one, one savepoint per room. A room
// whose stored log does not replay (LogDamaged), that another connection holds locked (the lock
// does not wait), or that refuses the removal otherwise is left as it was and listed in
// result.failedRoomIDs: the ban still applies. A room whose verified log does not name the
// account (a row added behind the log) changes nothing and is not listed. Each removal goes to
// result.banRemovals for the router's fan-out. failed with failure only for a database error,
// after which the caller rolls the whole ban back. Whether the ban may be made is decided before:
// request.actorUserId need not manage any of the rooms (protocol 47), and is 0 for a ban made in
// the database (#75, database_account_changes.odin).
databaseRoomLogRemoveBanned :: proc(
	conn: pg.Conn,
	request: common.DatabaseAdminUserRequest,
	result: ^common.DatabaseAdminUserResult,
) -> (
	failure: common.DatabaseQueryResponse,
	failed: bool,
) {
	targetText := fmt.aprintf("%d", request.targetUserId)
	defer delete(targetText)
	roomIDs, roomsOK := databaseRoomLogReadIDs(
		conn,
		DATABASE_ROOM_LOG_ACCOUNT_ROOMS_SQL,
		{targetText},
	)
	if !roomsOK {
		return databaseConnectionError(conn), true
	}
	defer delete(roomIDs)

	for roomID in roomIDs {
		if !databaseRoomLogExec(conn, "SAVEPOINT haychat_ban_room") {
			return databaseConnectionError(conn), true
		}
		removal, locked, removalOK := databaseServerRoomLogRemoveInTransaction(
			conn,
			common.DatabaseRoomMemberActionRequest {
				action = .Remove,
				actorUserId = request.actorUserId,
				roomId = roomID,
				targetUserId = request.targetUserId,
				serverIdentityPublicKey = request.serverIdentityPublicKey,
			},
			noWait = true,
			asManager = true,
			decided = true,
		)
		defer RoomLogRemoval_deinit(&removal)
		if !removalOK {
			return databaseConnectionError(conn), true
		}
		applied := !locked && removal.outcome == .Applied
		if !applied || !removal.changed {
			// Nothing of this room's is kept: a locked room's error aborted the transaction,
			// and the other refusals wrote nothing that is needed.
			rolledBack :=
				databaseRoomLogExec(conn, "ROLLBACK TO SAVEPOINT haychat_ban_room") &&
				databaseRoomLogExec(conn, "RELEASE SAVEPOINT haychat_ban_room")
			if !rolledBack {
				return databaseConnectionError(conn), true
			}
			// A room deleted since the list was read needs nothing.
			if !applied && removal.outcome != .UnknownRoom {
				append(&result.failedRoomIDs, roomID)
			}
			continue
		}
		if !databaseRoomLogExec(conn, "RELEASE SAVEPOINT haychat_ban_room") {
			return databaseConnectionError(conn), true
		}
		append(
			&result.banRemovals,
			common.DatabaseBanRoomRemoval {
				wasMember = removal.wasMember,
				wasManager = removal.wasManager,
				update = removal.update,
			},
		)
		removal.update = {}
	}
	// #113: an admin reads in the moderation log which rooms still list the account, whoever
	// banned it.
	if len(result.failedRoomIDs) > 0 {
		failedText := databaseRoomLogIDArray(result.failedRoomIDs[:])
		defer delete(failedText)
		noted := databaseRoomLogQuery(
			conn,
			DATABASE_MODERATION_BAN_ROOMS_FAILED_SQL,
			{targetText, failedText},
		)
		if noted == nil {
			return databaseConnectionError(conn), true
		}
		defer pg.clear(noted)
		if pg.result_status(noted) != .Command_OK {
			return databaseResultError(&noted), true
		}
	}
	return {}, false
}

@(private = "file")
databaseRoomLogUserExists :: proc(conn: pg.Conn, userID: int) -> bool {
	userText := fmt.aprintf("%d", userID)
	defer delete(userText)
	result := databaseRoomLogQuery(
		conn,
		"SELECT 1 FROM users WHERE id = $1::bigint",
		{userText},
	)
	if result == nil {
		return false
	}
	defer pg.clear(result)
	return pg.result_status(result) == .Tuples_OK && pg.n_tuples(result) == 1
}

// Whether roomID is encrypted, for routing a removal; false for a room that does not exist.
databaseRoomIsEncrypted :: proc(conn: pg.Conn, roomID: int) -> (encrypted: bool, ok: bool) {
	roomText := fmt.aprintf("%d", roomID)
	defer delete(roomText)
	result := databaseRoomLogQuery(
		conn,
		"SELECT encrypted::text FROM rooms WHERE id = $1::bigint",
		{roomText},
	)
	if result == nil {
		return false, false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false, false
	}
	if pg.n_tuples(result) == 0 {
		return false, true
	}
	return databaseGetBool(result, 0, 0), true
}

databaseExecuteFetchRoomLog :: proc(
	conn: pg.Conn,
	request: common.DatabaseFetchRoomLogRequest,
) -> common.DatabaseQueryResponse {
	actorText := fmt.aprintf("%d", request.actorUserId)
	defer delete(actorText)
	roomText := fmt.aprintf("%d", request.roomId)
	defer delete(roomText)
	afterText := fmt.aprintf("%d", max(request.afterVersion, 0))
	defer delete(afterText)
	limitText := fmt.aprintf("%d", common.ROOM_LOG_FETCH_MAX_ENTRIES + 1)
	defer delete(limitText)
	result := databaseRoomLogQuery(
		conn,
		DATABASE_FETCH_ROOM_LOG_SQL,
		{actorText, roomText, afterText, limitText},
	)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	if !databaseGetBool(result, 0, 0) {
		return databaseSuccess(common.DatabaseFetchRoomLogResult{outcome = .NotMember})
	}
	if !databaseGetBool(result, 0, 1) {
		return databaseSuccess(common.DatabaseFetchRoomLogResult{outcome = .NotEncrypted})
	}
	fetched := common.DatabaseFetchRoomLogResult {
		outcome     = .Applied,
		headVersion = databaseGetIntOrZero(result, 0, 2),
		entries     = make([dynamic][]u8),
	}
	for row in 0 ..< pg.n_tuples(result) {
		if pg.get_is_null(result, row, 3) {
			continue
		}
		if len(fetched.entries) == common.ROOM_LOG_FETCH_MAX_ENTRIES {
			fetched.hasMore = true
			break
		}
		entry, entryOK := databaseRoomLogHexBytes(result, row, 4)
		if !entryOK {
			// A row that is not an entry ends the page; the client's replay refuses the gap.
			break
		}
		append(&fetched.entries, entry)
	}
	// Protocol 55: with the lists that the entries name, a page may have to end earlier.
	lists: RoomLogLists
	defer RoomLogLists_deinit(&lists)
	if !databaseRoomLogLoadLists(conn, request.roomId, &lists) {
		common.deviceListsDelete(&fetched.entries)
		return databaseConnectionError(conn)
	}
	stored := make([dynamic][]u8, 0, len(lists))
	defer delete(stored)
	for _, list in lists {
		append(&stored, list)
	}
	count, named := common.roomLogPage(fetched.entries[:], stored[:])
	defer delete(named)
	for list in named {
		append(&fetched.lists, slice.clone(list))
	}
	for len(fetched.entries) > count {
		delete(pop(&fetched.entries))
		fetched.hasMore = true
	}
	return databaseSuccess(fetched)
}
