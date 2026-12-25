package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:time"
import "pg"

// Devices in the member logs of encrypted rooms (#86 package MD4, protocol 55, migration 35,
// docs/plan/2026-12-24-multi-device.md, section 8.1).
//
// Whoever writes to a room's log does it with a RoomLogWork, inside a transaction that holds the
// room's row: RoomLogWork_load reads the log and the device lists it names and replays them,
// RoomLogWork_write applies one entry to the state and to the tables, and RoomLogWork_takeUpdate
// hands everything that was written to the router, which sends it out in one message.
//
// RoomLogWork_addDevices is how the server tells a room about devices: for every list that it has
// of a member or manager, and that the log has not been compared with, it writes an unsigned
// SetDevices if the list says something new, and in any case remembers that it looked
// (room_log_lists). It runs when a list is stored (databaseRoomLogDevicesChanged), before and after
// every other entry, after a truncation, at every start and after a lost database connection
// (databaseExecuteRepairDevices). So a list that one of them missed, because another connection
// held the room, comes in with the next.
//
// A room keeps its own copy of every list that its log names: without it the log could not be
// replayed any more once the account's key is changed in the database, which deletes its lists.

// The lists that the log of room $1 names.
DATABASE_ROOM_LOG_LISTS_SQL ::
	"SELECT encode(list, 'hex') FROM room_log_lists " +
	"WHERE room_id = $1::bigint AND list IS NOT NULL"

// The newest lists of the accounts $2 that room $1's log has not been compared with.
DATABASE_ROOM_LOG_NEW_LISTS_SQL ::
	"SELECT l.user_id::text, encode(l.list, 'hex') FROM user_device_lists l " +
	"WHERE l.user_id = ANY ($2::bigint[]) AND l.newest AND NOT EXISTS (" +
	"SELECT 1 FROM room_log_lists g WHERE g.room_id = $1::bigint AND g.list_hash = l.list_hash) " +
	"ORDER BY l.user_id, l.stored_at, l.list_hash"

// Of the accounts $1, the lists with the hashes $2.
DATABASE_ROOM_LOG_FIND_LISTS_SQL ::
	"SELECT encode(l.list, 'hex') FROM user_device_lists l " +
	"WHERE l.user_id = ANY ($1::bigint[]) AND encode(l.list_hash, 'hex') = ANY ($2::text[])"

// $3 the list, or '' for one that was compared at version $4 and said nothing new. The version of a
// list that is named only after it was compared is that of the entry that names it.
DATABASE_ROOM_LOG_STORE_LIST_SQL ::
	"INSERT INTO room_log_lists AS g (room_id, list_hash, list, version) VALUES ($1::bigint, " +
	"decode($2::text, 'hex'), NULLIF(decode($3::text, 'hex'), ''::bytea), $4::bigint) " +
	"ON CONFLICT (room_id, list_hash) DO UPDATE SET list = EXCLUDED.list, " +
	"version = EXCLUDED.version WHERE g.list IS NULL AND EXCLUDED.list IS NOT NULL"

// $3 the keys, $4 the first versions and $5 the last ones (0: none yet) of account $2's spans.
DATABASE_ROOM_LOG_STORE_DEVICES_SQL ::
	"INSERT INTO room_log_devices AS d (room_id, user_id, device_key, from_version, " +
	"until_version) SELECT $1::bigint, $2::bigint, decode(s.key, 'hex'), s.first, " +
	"NULLIF(s.until, 0) FROM unnest($3::text[], $4::bigint[], $5::bigint[]) " +
	"AS s(key, first, until) ON CONFLICT (room_id, user_id, device_key, from_version) " +
	"DO UPDATE SET until_version = EXCLUDED.until_version " +
	"WHERE d.until_version IS DISTINCT FROM EXCLUDED.until_version"

// The encrypted rooms with a list that their log has not been compared with.
DATABASE_ROOM_LOG_MISSING_DEVICES_SQL ::
	"SELECT r.id::text FROM rooms r WHERE r.encrypted AND r.log_version > 0 AND EXISTS (" +
	"SELECT 1 FROM user_device_lists l WHERE l.newest AND l.user_id IN (" +
	"SELECT user_id FROM room_members WHERE room_id = r.id " +
	"UNION SELECT user_id FROM room_log_managers WHERE room_id = r.id) " +
	"AND NOT EXISTS (SELECT 1 FROM room_log_lists g " +
	"WHERE g.room_id = r.id AND g.list_hash = l.list_hash)) ORDER BY r.id"

// The accounts with a list that was stored in the last $1 seconds.
DATABASE_DEVICE_LISTS_SINCE_SQL ::
	"SELECT DISTINCT l.user_id::text, encode(u.public_key, 'hex') FROM user_device_lists l " +
	"JOIN users u ON u.id = l.user_id AND u.public_key IS NOT NULL " +
	"WHERE l.stored_at >= now() - make_interval(secs => $1::bigint)"

// Whether a device may sign for an account in a room now, as the member log says it: OPEN + the
// room + ROOM + the account + ACCOUNT + the device key + CLOSE. The log names no device of an
// account without a row in room_log_devices, which then has its account key only.
DATABASE_ROOM_DEVICE_WRITES_OPEN_SQL ::
	"(SELECT COALESCE((SELECT bool_or(d.device_key = w.device_key AND d.until_version IS NULL) " +
	"FROM room_log_devices d WHERE d.room_id = w.room_id AND d.user_id = w.user_id), " +
	"w.device_key = (SELECT u.public_key FROM users u WHERE u.id = w.user_id), false) " +
	"FROM (SELECT "
DATABASE_ROOM_DEVICE_WRITES_ROOM_SQL :: " AS room_id, "
DATABASE_ROOM_DEVICE_WRITES_ACCOUNT_SQL :: " AS user_id, "
DATABASE_ROOM_DEVICE_WRITES_CLOSE_SQL :: " AS device_key) AS w)"

// Device lists by hash, all owned.
RoomLogLists :: map[common.DeviceListHash][]u8

RoomLogLists_deinit :: proc(lists: ^RoomLogLists) {
	for _, list in lists {
		delete(list)
	}
	delete(lists^)
	lists^ = nil
}

// A common.RoomLogListLookup for a ^RoomLogLists.
roomLogListsLookup :: proc(
	userData: rawptr,
	hash: common.DeviceListHash,
) -> (
	data: []u8,
	found: bool,
) {
	return (^RoomLogLists)(userData)[hash]
}

// Reads the lists that a query returns in column 0 into lists.
@(private = "file")
databaseRoomLogReadLists :: proc(
	conn: pg.Conn,
	query: cstring,
	values: []string,
	lists: ^RoomLogLists,
) -> bool {
	result := databaseRoomLogQuery(conn, query, values)
	if result == nil {
		return false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	for row in 0 ..< pg.n_tuples(result) {
		list := databaseGetOwnedHexBytes(result, row, 0)
		if list == nil {
			continue // the replay misses it
		}
		hash := common.hashDeviceList(list)
		if hash in lists {
			delete(list)
			continue
		}
		lists[hash] = list
	}
	return true
}

// The lists that a room's log names. The caller frees lists, also when this fails.
databaseRoomLogLoadLists :: proc(conn: pg.Conn, roomID: int, lists: ^RoomLogLists) -> bool {
	return databaseRoomLogReadLists(
		conn,
		DATABASE_ROOM_LOG_LISTS_SQL,
		{fmt.tprintf("%d", roomID)},
		lists,
	)
}

// A room's member log that somebody writes to, see above. Free it with RoomLogWork_deinit.
RoomLogWork :: struct {
	conn:                    pg.Conn,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	roomID:                  int,
	state:                   common.RoomLogDeviceState,
	lists:                   RoomLogLists, // what the log names, and what the next entry may
	update:                  common.RoomLogUpdate, // the entries written, and their lists
}

RoomLogWork_deinit :: proc(work: ^RoomLogWork) {
	common.RoomLogDeviceState_deinit(&work.state)
	RoomLogLists_deinit(&work.lists)
	common.RoomLogUpdate_deinit(&work.update)
	work^ = {}
}

// Begins to write to the log that state is the replay of. It takes state and lists.
RoomLogWork_init :: proc(
	conn: pg.Conn,
	roomID: int,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	state: common.RoomLogDeviceState,
	lists: RoomLogLists,
) -> RoomLogWork {
	return RoomLogWork {
		conn = conn,
		serverIdentityPublicKey = serverIdentityPublicKey,
		roomID = roomID,
		state = state,
		lists = lists,
		update = {roomId = roomID, afterVersion = state.version},
	}
}

// Replays the stored log of a room whose row the caller has locked and read. damaged is true when
// it does not replay or its head is not the room's log_version. Nothing to free unless ok and not
// damaged.
RoomLogWork_load :: proc(
	conn: pg.Conn,
	roomID: int,
	logVersion: int,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
) -> (
	work: RoomLogWork,
	ok: bool,
	damaged: bool,
) {
	entries, loadOK, loadDamaged := databaseRoomLogLoadEntries(conn, roomID)
	defer common.deviceListsDelete(&entries)
	if !loadOK {
		return {}, false, false
	}
	lists: RoomLogLists
	if !databaseRoomLogLoadLists(conn, roomID, &lists) {
		RoomLogLists_deinit(&lists)
		return {}, false, false
	}
	state: common.RoomLogDeviceState
	damaged = loadDamaged || len(entries) != logVersion
	if !damaged && len(entries) == 0 {
		state = common.RoomLogDeviceState_init(roomID)
	} else if !damaged {
		ctx := common.RoomLogDeviceContext {
			base = {serverIdentityPublicKey = serverIdentityPublicKey},
			lookupList = roomLogListsLookup,
			listUserData = &lists,
		}
		err: common.RoomLogError
		state, err, _ = common.replayRoomLogDevices(roomID, entries[:], ctx)
		damaged = err != .None
	}
	if damaged {
		RoomLogLists_deinit(&lists)
		// Protocol 35 (#196): say which version to truncate to.
		databaseRoomLogReportDamage(conn, roomID, logVersion, serverIdentityPublicKey)
		return {}, true, true
	}
	return RoomLogWork_init(conn, roomID, serverIdentityPublicKey, state, lists), true, false
}

// What everybody has to hear of what was written: nothing if there are no entries. The caller frees
// it.
RoomLogWork_takeUpdate :: proc(work: ^RoomLogWork) -> (update: common.RoomLogUpdate) {
	update = work.update
	work.update = {
		roomId       = work.roomID,
		afterVersion = work.state.version,
	}
	if len(update.entries) == 0 {
		return
	}
	update.memberUserIDs = roomLogSortedUserIDs(work.state.members)
	update.managerUserIDs = roomLogSortedUserIDs(work.state.managers)
	return
}

// Applies data as the next entry of the log and stores it, with what follows from it. pins are the
// accounts' keys that the entry has to name (nil for the server's own entries). err is the log's
// refusal, after which nothing has changed, and ok false a database error, after which the caller's
// transaction rolls back.
RoomLogWork_write :: proc(
	work: ^RoomLogWork,
	data: []u8,
	pins: common.RoomLogContext = {},
) -> (
	entry: common.RoomLogDeviceEntry,
	membershipChanged: bool,
	err: common.RoomLogError,
	ok: bool,
) {
	entry, err = common.RoomLogDeviceState_apply(
		&work.state,
		data,
		RoomLogWork_context(work, pins),
	)
	if err != .None {
		return {}, false, err, true
	}
	stored := databaseRoomLogStore(work.conn, work.roomID, entry.base, data, &work.state.base)
	if !stored.ok {
		return {}, false, .None, false
	}
	membershipChanged = stored.membershipChanged
	named := make([dynamic]common.DeviceListHash)
	defer delete(named)
	common.roomLogEntryLists(data, &named, proc(userData: rawptr, hash: common.DeviceListHash) {
		append((^[dynamic]common.DeviceListHash)(userData), hash)
	})
	for hash in named {
		list := work.lists[hash]
		if !RoomLogWork_recordList(work, hash, list) {
			return {}, false, .None, false
		}
		sent := false
		for other in work.update.lists {
			sent ||= common.hashDeviceList(other) == hash
		}
		if !sent {
			append(&work.update.lists, slice.clone(list))
		}
	}
	for userID in work.state.spans {
		// Only Create names lists of several accounts.
		if len(named) > 0 && (entry.action == .Create || userID == entry.targetUserID) {
			if !databaseRoomLogStoreSpans(work, userID) {
				return {}, false, .None, false
			}
		}
	}
	append(&work.update.entries, slice.clone(data))
	return entry, membershipChanged, .None, true
}

RoomLogWork_context :: proc(
	work: ^RoomLogWork,
	pins: common.RoomLogContext,
) -> common.RoomLogDeviceContext {
	ctx := common.RoomLogDeviceContext {
		base         = pins,
		lookupList   = roomLogListsLookup,
		listUserData = &work.lists,
	}
	ctx.serverIdentityPublicKey = work.serverIdentityPublicKey
	return ctx
}

// Notes that the log at its version has been compared with a list. list is nil unless an entry
// names it.
@(private = "file")
RoomLogWork_recordList :: proc(
	work: ^RoomLogWork,
	hash: common.DeviceListHash,
	list: []u8 = nil,
) -> bool {
	hash := hash
	hashHex, listHex := databaseHexParam(hash[:]), databaseHexParam(list)
	defer delete(hashHex)
	defer delete(listHex)
	return databaseRoomLogCommand(
		work.conn,
		DATABASE_ROOM_LOG_STORE_LIST_SQL,
		{
			fmt.tprintf("%d", work.roomID),
			hashHex,
			listHex,
			fmt.tprintf("%d", work.state.version),
		},
	)
}

@(private = "file")
databaseRoomLogStoreSpans :: proc(work: ^RoomLogWork, userID: int) -> bool {
	keys := make([dynamic]string, context.temp_allocator)
	first := make([dynamic]string, context.temp_allocator)
	until := make([dynamic]string, context.temp_allocator)
	for span in work.state.spans[userID] {
		span := span
		append(&keys, databaseTempHex(span.deviceKey[:]))
		append(&first, fmt.tprintf("%d", span.from))
		append(&until, fmt.tprintf("%d", span.until))
	}
	return databaseRoomLogCommand(
		work.conn,
		DATABASE_ROOM_LOG_STORE_DEVICES_SQL,
		{
			fmt.tprintf("%d", work.roomID),
			fmt.tprintf("%d", userID),
			databaseTextArray(keys[:], context.temp_allocator),
			databaseTextArray(first[:], context.temp_allocator),
			databaseTextArray(until[:], context.temp_allocator),
		},
	)
}

// Writes one of the server's own unsigned entries: Remove, RemoveManager or SetDevices.
RoomLogWork_writeServerEntry :: proc(
	work: ^RoomLogWork,
	action: common.RoomLogAction,
	targetUserID: int,
	targetKey: common.IdentityPublicKeyBytes,
	targetList := common.DeviceListHash{},
) -> (
	err: common.RoomLogError,
	ok: bool,
) {
	entry := common.RoomLogDeviceEntry {
		base = {
			roomID = work.roomID,
			version = work.state.version + 1,
			prevHash = work.state.headHash,
			action = action,
			targetUserID = targetUserID,
			targetIdentityKey = targetKey,
			createdAt = u64(max(time.time_to_unix(time.now()), 0)),
		},
		targetList = targetList,
	}
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MIN_BYTES]u8
	n: int
	n, err = common.encodeRoomLogDeviceEntry(entry, buffer[:])
	if err != .None {
		return err, true
	}
	_, _, err, ok = RoomLogWork_write(work, buffer[:n])
	return
}

// Looks up the lists that an entry names among those of the accounts it names, for the entry to be
// checked with. What is not there is an UnknownList then.
RoomLogWork_findLists :: proc(work: ^RoomLogWork, data: []u8, userIDs: []int) -> bool {
	Missing :: struct {
		work:   ^RoomLogWork,
		hashes: [dynamic]string,
	}
	missing := Missing{work, make([dynamic]string, context.temp_allocator)}
	common.roomLogEntryLists(data, &missing, proc(userData: rawptr, hash: common.DeviceListHash) {
		missing := (^Missing)(userData)
		hash := hash
		if hash not_in missing.work.lists {
			append(&missing.hashes, databaseTempHex(hash[:]))
		}
	})
	if len(missing.hashes) == 0 {
		return true
	}
	users := databaseRoomLogIDArray(userIDs)
	defer delete(users)
	return databaseRoomLogReadLists(
		work.conn,
		DATABASE_ROOM_LOG_FIND_LISTS_SQL,
		{users, databaseTextArray(missing.hashes[:], context.temp_allocator)},
		&work.lists,
	)
}

// Writes a SetDevices for every list of a member's or manager's that says something new to the log.
// One round is enough: what says nothing new to a log says nothing new to a longer one either.
RoomLogWork_addDevices :: proc(work: ^RoomLogWork) -> bool {
	userIDs := roomLogSortedUserIDs(work.state.members)
	defer delete(userIDs)
	for userID in work.state.managers {
		if userID not_in work.state.members {
			append(&userIDs, userID)
		}
	}
	if len(userIDs) == 0 {
		return true
	}
	users := databaseRoomLogIDArray(userIDs[:])
	defer delete(users)
	result := databaseRoomLogQuery(
		work.conn,
		DATABASE_ROOM_LOG_NEW_LISTS_SQL,
		{fmt.tprintf("%d", work.roomID), users},
	)
	if result == nil {
		return false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	for row in 0 ..< pg.n_tuples(result) {
		userID, _ := databaseGetInt(result, row, 0)
		data := databaseGetOwnedHexBytes(result, row, 1)
		defer delete(data)
		accountKey := work.state.identities[userID]
		buffer: [common.DEVICES_EVER_MAX]common.DeviceEntry
		list, err := common.verifyDeviceList(data, accountKey, buffer[:])
		if err != .None {
			// Of another key than the log names: the account's key was changed in the database, and
			// the room knows the old one until somebody removes and adds the account again. The
			// same list is valid then, so it is not recorded as compared, although every start
			// looks at the room again.
			continue
		}
		hash := common.hashDeviceList(data)
		if !common.RoomLogDeviceState_needsList(&work.state, userID, list.entries) {
			RoomLogWork_recordList(work, hash) or_return
			continue
		}
		if hash not_in work.lists {
			work.lists[hash] = slice.clone(data)
		}
		refused := RoomLogWork_writeServerEntry(
			work,
			.SetDevices,
			userID,
			accountKey,
			hash,
		) or_return
		if refused != .None {
			// No rule refuses a list that was checked and has news for a member. It is not recorded
			// either: the log lacks what it says, and the line below comes again at every start.
			fmt.eprintfln(
				"[RoomLog] Room %d's member log refuses the devices of user %d: %v",
				work.roomID,
				userID,
				refused,
			)
		}
	}
	return true
}

// Tells the logs of roomIDs about devices, each room in a savepoint of the caller's transaction or
// in a transaction of its own. A room that another connection holds, or whose log is damaged, is
// left as it is. What was written is appended to updates.
@(private = "file")
databaseRoomLogAddDevices :: proc(
	conn: pg.Conn,
	roomIDs: []int,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	updates: ^[dynamic]common.RoomLogUpdate,
) -> bool {
	for roomID in roomIDs {
		transaction := databaseRoomLogBegin(conn) or_return
		update, skipped, ok := databaseRoomLogAddRoomDevices(conn, roomID, serverIdentityPublicKey)
		if !ok {
			databaseRoomLogRollback(conn, transaction)
			return false
		}
		if skipped {
			fmt.eprintfln(
				"[RoomLog] Room %d's member log could not be told about devices; the next entry " +
				"or the next start of the server does it",
				roomID,
			)
			databaseRoomLogRollback(conn, transaction)
			continue
		}
		if !databaseRoomLogCommit(conn, transaction) {
			common.RoomLogUpdate_deinit(&update)
			databaseRoomLogRollback(conn, transaction)
			return false
		}
		if len(update.entries) > 0 {
			append(updates, update)
		} else {
			common.RoomLogUpdate_deinit(&update)
		}
	}
	return true
}

@(private = "file")
databaseRoomLogAddRoomDevices :: proc(
	conn: pg.Conn,
	roomID: int,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
) -> (
	update: common.RoomLogUpdate,
	skipped: bool,
	ok: bool,
) {
	room, lockOK, locked := databaseRoomLogLock(conn, 0, roomID, noWait = true)
	if !lockOK || locked {
		return {}, locked, lockOK
	}
	if !room.found || !room.encrypted {
		return {}, false, true
	}
	work, loadOK, damaged := RoomLogWork_load(
		conn,
		roomID,
		room.logVersion,
		serverIdentityPublicKey,
	)
	if !loadOK || damaged {
		return {}, damaged, loadOK
	}
	defer RoomLogWork_deinit(&work)
	if !RoomLogWork_addDevices(&work) {
		return {}, false, false
	}
	return RoomLogWork_takeUpdate(&work), false, true
}

// Lists of an account were stored in the caller's transaction: tells its encrypted rooms.
databaseRoomLogDevicesChanged :: proc(
	conn: pg.Conn,
	userID: int,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	updates: ^[dynamic]common.RoomLogUpdate,
) -> bool {
	roomIDs := databaseRoomLogReadIDs(
		conn,
		DATABASE_ROOM_LOG_ACCOUNT_ROOMS_SQL,
		{fmt.tprintf("%d", userID)},
	) or_return
	defer delete(roomIDs)
	return databaseRoomLogAddDevices(conn, roomIDs[:], serverIdentityPublicKey, updates)
}

// The IDs in column 0. Nothing to free unless ok.
@(private)
databaseRoomLogReadIDs :: proc(
	conn: pg.Conn,
	query: cstring,
	values: []string,
) -> (
	ids: [dynamic]int,
	ok: bool,
) {
	result := databaseRoomLogQuery(conn, query, values)
	if result == nil {
		return nil, false
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return nil, false
	}
	ids = make([dynamic]int, 0, int(pg.n_tuples(result)))
	for row in 0 ..< pg.n_tuples(result) {
		append(&ids, databaseGetIntOrZero(result, row, 0))
	}
	return ids, true
}

// What a start does, and a new database connection after one was lost
// (common.DatabaseRepairDevicesRequest).
databaseExecuteRepairDevices :: proc(
	conn: pg.Conn,
	request: common.DatabaseRepairDevicesRequest,
) -> common.DatabaseQueryResponse {
	result: common.DatabaseRepairDevicesResult
	if !databaseRepairDevices(conn, request, &result) {
		if len(result.roomUpdates) == 0 {
			common.DatabaseRepairDevicesResult_deinit(&result)
			return databaseConnectionError(conn)
		}
		// The rooms that are done are done, and their members have to hear of it.
		result.incomplete = true
	}
	return databaseSuccess(result)
}

@(private = "file")
databaseRepairDevices :: proc(
	conn: pg.Conn,
	request: common.DatabaseRepairDevicesRequest,
	result: ^common.DatabaseRepairDevicesResult,
) -> bool {
	if request.changedWithinSeconds > 0 {
		rows := databaseRoomLogQuery(
			conn,
			DATABASE_DEVICE_LISTS_SINCE_SQL,
			{fmt.tprintf("%d", request.changedWithinSeconds)},
		)
		if rows == nil {
			return false
		}
		defer pg.clear(rows)
		if pg.result_status(rows) != .Tuples_OK {
			return false
		}
		for row in 0 ..< pg.n_tuples(rows) {
			accountKey: common.IdentityPublicKeyBytes
			if !databaseGetHexBytes(rows, row, 1, accountKey[:]) {
				continue
			}
			userID, _ := databaseGetInt(rows, row, 0)
			known, loadOK := databaseLoadKnownLists(conn, userID, accountKey)
			defer DatabaseKnownLists_deinit(&known)
			if !loadOK {
				return false
			}
			change := common.DatabaseDevicesChange {
				stored     = true,
				userId     = userID,
				accountKey = accountKey,
				lists      = databaseNewestLists(&known.known),
			}
			append(&change.devices, ..known.known.devices[:])
			append(&result.changes, change)
		}
	}
	roomIDs := databaseRoomLogReadIDs(conn, DATABASE_ROOM_LOG_MISSING_DEVICES_SQL, {}) or_return
	defer delete(roomIDs)
	return databaseRoomLogAddDevices(
		conn,
		roomIDs[:],
		request.serverIdentityPublicKey,
		&result.roomUpdates,
	)
}
