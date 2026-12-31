package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "pg"

// Devices and their lists (#86, protocol 50, migration 28,
// docs/plan/2026-12-24-multi-device.md, sections 5.3 and 6).
//
// The signed lists in user_device_lists are the truth. user_devices is what they say when merged
// (common.KnownDeviceLists), for the server's statements: whoever changes one changes the other in
// the same transaction. The rules are common's (KnownDeviceLists_admit, signInDeviceStatus), so
// that the server and the clients cannot disagree. The worker runs one request at a time and is
// the only writer (#74), so the statements of one request see each other's results.
//
// Every signature was checked before a request comes here: a list's and a bundle's by the router.
//
// A ban keeps no list out: it is the account key that says it, whoever brings it, and since direct
// messages to a banned account are still encrypted, its contacts must hear of a removed device.
// Everything else that a banned account asks for here changes nothing (DATABASE_ACTOR_ACCOUNT_SQL).

DATABASE_FIND_ACCOUNT_SQL ::
	"SELECT id::text FROM users WHERE public_key = decode($1::text, 'hex')"

// The merged devices of account $1. The first device of an account without a list is implied
// (added_at 0) and is left out, as in KnownDeviceLists.devices.
DATABASE_DEVICES_SQL ::
	"SELECT encode(device_key, 'hex'), added_at::text, removed_at::text FROM user_devices " +
	"WHERE user_id = $1::bigint AND added_at > 0 ORDER BY device_key"

DATABASE_DEVICE_LISTS_SQL ::
	"SELECT encode(list, 'hex'), newest::text FROM user_device_lists " +
	"WHERE user_id = $1::bigint ORDER BY stored_at, list_hash"

DATABASE_STORE_DEVICE_LIST_SQL ::
	"INSERT INTO user_device_lists (user_id, list_hash, list, newest) " +
	"VALUES ($1::bigint, decode($2::text, 'hex'), decode($3::text, 'hex'), false) " +
	"ON CONFLICT (user_id, list_hash) DO UPDATE SET list = EXCLUDED.list"

// $2 the hashes of the newest lists.
DATABASE_MARK_NEWEST_DEVICE_LISTS_SQL ::
	"UPDATE user_device_lists SET newest = NOT newest WHERE user_id = $1::bigint " +
	"AND newest <> (encode(list_hash, 'hex') = ANY ($2::text[]))"

// $2 the keys, $3 and $4 their times, of all merged devices. A device that is new here starts
// without a sign-in number. The keys come from valid lists, which never drop one, so no row is
// left over.
DATABASE_STORE_DEVICES_SQL ::
	"INSERT INTO user_devices AS d (user_id, device_key, device_tag, added_at, removed_at) " +
	"SELECT $1::bigint, n.key, substring(sha256(n.key) FROM 1 FOR 8), n.added_at, n.removed_at " +
	"FROM (SELECT decode(key, 'hex') AS key, added_at, removed_at " +
	"FROM unnest($2::text[], $3::numeric[], $4::numeric[]) AS a(key, added_at, removed_at)) n " +
	"ON CONFLICT (user_id, device_key) DO UPDATE SET added_at = EXCLUDED.added_at, " +
	"removed_at = EXCLUDED.removed_at " +
	"WHERE (d.added_at, d.removed_at) IS DISTINCT FROM (EXCLUDED.added_at, EXCLUDED.removed_at)"

DATABASE_DEVICE_BUNDLE_LISTS_SQL ::
	"SELECT k.device_id::text, encode(d.device_key, 'hex'), encode(k.device_lists, 'hex') " +
	"FROM user_encryption_keys k JOIN user_devices d ON d.id = k.device_id " +
	"WHERE k.user_id = $1::bigint"

DATABASE_DELETE_DEVICE_BUNDLE_SQL ::
	"DELETE FROM user_encryption_keys WHERE device_id = $1::bigint"

// The next sign-in number of device $2 of account $1 (common.SignInDevice), and the names of the
// account's newest lists. Protocol 53: and the name of the database's history
// (ServerAuthSuccess.historyId), read at every sign-in so that a new one needs no restart.
DATABASE_DEVICE_SIGN_IN_SQL ::
	"UPDATE user_devices d SET sign_in_given = " +
	"LEAST(GREATEST(d.sign_in_given, d.sign_in_confirmed) + 1, $3::bigint), " +
	"last_seen_on = (now() AT TIME ZONE 'UTC')::date " +
	"WHERE d.user_id = $1::bigint AND d.device_key = decode($2::text, 'hex') " +
	"RETURNING d.sign_in_given::text, d.sign_in_confirmed::text, " +
	"COALESCE((SELECT string_agg(encode(substring(l.list_hash FROM 1 FOR 16), 'hex'), '' " +
	"ORDER BY l.list_hash) FROM user_device_lists l WHERE l.user_id = d.user_id AND l.newest), " +
	"''), COALESCE((SELECT encode(history_id, 'hex') FROM server_settings WHERE id = 1), '')"

// Protocol 57: device $2 of account $1 has left.
DATABASE_DEVICE_LEFT_SQL ::
	"UPDATE user_devices SET last_seen_on = (now() AT TIME ZONE 'UTC')::date " +
	"WHERE user_id = $1::bigint AND device_key = decode($2::text, 'hex')"

DATABASE_SEEN_DEVICES_SQL ::
	"SELECT encode(device_key, 'hex'), COALESCE(last_seen_on - DATE '1970-01-01', 0)::text " +
	"FROM user_devices WHERE user_id = $1::bigint AND removed_at = 0 ORDER BY device_key"

DATABASE_CONFIRM_SIGN_IN_SQL ::
	"UPDATE user_devices SET sign_in_confirmed = $3::bigint, " +
	"sign_in_given = GREATEST(sign_in_given, $3::bigint) " +
	"WHERE user_id = " + DATABASE_ACTOR_ACCOUNT_SQL + " AND device_key = decode($2::text, 'hex') " +
	"AND sign_in_confirmed < $3::bigint"

// The lists of account $2 with the names in $3, if requester $1 may have the account's keys.
DATABASE_FETCH_DEVICE_LISTS_SQL ::
	"WITH viewer AS (SELECT " + DATABASE_ACTOR_APPROVES_REGISTRATIONS_SQL + " AS sees_all) " +
	"SELECT encode(l.list, 'hex') FROM viewer v JOIN users u ON u.id = $2::bigint " +
	"AND " + DATABASE_FETCH_USER_KEYS_VISIBLE_SQL + " LEFT JOIN user_device_lists l " +
	"ON l.user_id = u.id AND encode(substring(l.list_hash FROM 1 FOR 16), 'hex') " +
	"= ANY ($3::text[]) ORDER BY l.stored_at, l.list_hash"

// ServerUserKeys.deviceLists: of the accounts $1 (which the requester may see) the lists that a
// stored bundle names, and then the newest ones.
DATABASE_USER_KEY_LISTS_SQL ::
	"SELECT l.user_id::text, encode(l.list, 'hex') FROM user_device_lists l CROSS JOIN LATERAL " +
	"(SELECT EXISTS (SELECT 1 FROM user_encryption_keys k " +
	"CROSS JOIN generate_series(1, octet_length(k.device_lists), 16) AS at(byte) " +
	"WHERE k.user_id = l.user_id AND substring(k.device_lists FROM at.byte FOR 16) " +
	"= substring(l.list_hash FROM 1 FOR 16)) AS named) n " +
	"WHERE l.user_id = ANY ($1::bigint[]) AND (l.newest OR n.named) " +
	"ORDER BY l.user_id, n.named DESC, l.stored_at, l.list_hash"

// What the server has of an account's lists, all of them in full. storedCount is their number.
DatabaseKnownLists :: struct {
	known:       common.KnownDeviceLists,
	storedCount: int,
}

DatabaseKnownLists_deinit :: proc(lists: ^DatabaseKnownLists) {
	common.KnownDeviceLists_deinit(&lists.known)
}

@(private)
databaseHexParam :: proc(bytes: []u8) -> string {
	return common.encodeBytesToHex(bytes)
}

// "{a,b}" of values that need no quoting: hex and numbers. The caller frees it.
@(private)
databaseTextArray :: proc(values: []string, allocator := context.allocator) -> string {
	joined := strings.join(values, ",", context.temp_allocator)
	return strings.concatenate({"{", joined, "}"}, allocator)
}

@(private)
databaseGetU64 :: proc(result: pg.Result, row: i32, column: i32) -> (value: u64, ok: bool) {
	text := databaseGetText(result, row, column)
	defer delete(text)
	return strconv.parse_u64_of_base(text, 10)
}

// The account with this key; 0 if there is none.
databaseFindAccount :: proc(
	conn: pg.Conn,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	userID: int,
	ok: bool,
) {
	accountKey := accountKey
	keyHex := databaseHexParam(accountKey[:])
	defer delete(keyHex)
	result := databaseRoomLogQuery(conn, DATABASE_FIND_ACCOUNT_SQL, {keyHex})
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return 0, false
	}
	if pg.n_tuples(result) == 1 {
		userID, _ = databaseGetInt(result, 0, 0)
	}
	return userID, true
}

databaseLoadDevices :: proc(
	conn: pg.Conn,
	userID: int,
	devices: ^[dynamic]common.DeviceEntry,
) -> bool {
	userParam := fmt.tprintf("%d", userID)
	result := databaseRoomLogQuery(conn, DATABASE_DEVICES_SQL, {userParam})
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	clear(devices)
	for row in 0 ..< pg.n_tuples(result) {
		device: common.DeviceEntry
		addedOK, removedOK: bool
		device.addedAt, addedOK = databaseGetU64(result, row, 1)
		device.removedAt, removedOK = databaseGetU64(result, row, 2)
		if !databaseGetHexBytes(result, row, 0, device.deviceKey[:]) || !addedOK || !removedOK {
			return false
		}
		append(devices, device)
	}
	return true
}

// When each device of the account was here last. Empty for an account with one, whom nobody has to
// tell. The caller frees seen, also when this fails.
@(private = "file")
databaseLoadSeenDevices :: proc(
	conn: pg.Conn,
	userID: int,
	seen: ^[dynamic]common.AccountDevice,
) -> bool {
	result := databaseRoomLogQuery(conn, DATABASE_SEEN_DEVICES_SQL, {fmt.tprintf("%d", userID)})
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	if pg.n_tuples(result) < 2 {
		return true
	}
	for row in 0 ..< pg.n_tuples(result) {
		device: common.AccountDevice
		day, dayOK := databaseGetU64(result, row, 1)
		if !databaseGetHexBytes(result, row, 0, device.deviceKey[:]) || !dayOK {
			return false
		}
		device.lastSeenDay = int(day)
		append(seen, device)
	}
	return true
}

// The caller frees lists, also when this fails.
databaseLoadKnownLists :: proc(
	conn: pg.Conn,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	lists: DatabaseKnownLists,
	ok: bool,
) {
	lists.known = common.KnownDeviceLists_init(accountKey)
	if !databaseLoadDevices(conn, userID, &lists.known.devices) {
		return lists, false
	}
	if len(lists.known.devices) == 0 {
		return lists, true
	}
	userParam := fmt.tprintf("%d", userID)
	result := databaseRoomLogQuery(conn, DATABASE_DEVICE_LISTS_SQL, {userParam})
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return lists, false
	}
	for row in 0 ..< pg.n_tuples(result) {
		lists.storedCount += 1
		data := databaseGetOwnedHexBytes(result, row, 0)
		buffer: [common.DEVICES_EVER_MAX]common.DeviceEntry
		list, err := common.decodeDeviceList(data, buffer[:])
		if err != .None {
			// Somebody changed it in the database. It counts for nothing, and a client that has the
			// real one brings it back (DATABASE_STORE_DEVICE_LIST_SQL).
			fmt.eprintfln("[Database] Device list of user %d does not decode: %v", userID, err)
			delete(data)
			continue
		}
		entries := make([]common.DeviceEntry, len(list.entries))
		copy(entries, list.entries)
		append(
			&lists.known.lists,
			common.KnownDeviceList {
				hash = common.hashDeviceList(data),
				data = data,
				entries = entries,
				isNewest = databaseGetBool(result, row, 1),
			},
		)
	}
	return lists, true
}

// Copies of the newest lists that are not in without, at most DEVICE_LISTS_SERVED_MAX: first those
// that remove removed, if it is set, because a client checks a refusal with them.
databaseNewestLists :: proc(
	known: ^common.KnownDeviceLists,
	without: [][]u8 = nil,
	removed := common.DevicePublicKeyBytes{},
) -> [dynamic][]u8 {
	removes :: proc(entries: []common.DeviceEntry, device: common.DevicePublicKeyBytes) -> bool {
		for entry in entries {
			if entry.deviceKey == device && entry.removedAt != 0 {
				return true
			}
		}
		return false
	}
	lists := make([dynamic][]u8)
	for first in ([2]bool{true, false}) {
		for list in known.lists {
			if !list.isNewest ||
			   removes(list.entries, removed) != first ||
			   len(lists) >= common.DEVICE_LISTS_SERVED_MAX {
				continue
			}
			had := false
			for other in without {
				had ||= common.hashDeviceList(other) == list.hash
			}
			if !had {
				append(&lists, slice.clone(list.data))
			}
		}
	}
	return lists
}

// Stores the lists of an account that say something new (KnownDeviceLists_admit), and what follows
// from them for its devices, its key bundles and (protocol 55) the member logs of its encrypted
// rooms. change is set if something was stored. For the caller's transaction, which it rolls back
// when this fails.
@(private = "file")
databaseStoreLists :: proc(
	conn: pg.Conn,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
	lists: [][]u8,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	change: ^common.DatabaseDevicesChange,
) -> (
	result: common.DeviceListsResult,
	ok: bool,
) {
	stored, loadOK := databaseLoadKnownLists(conn, userID, accountKey)
	defer DatabaseKnownLists_deinit(&stored)
	if !loadOK {
		return .Unknown, false
	}
	userParam := fmt.tprintf("%d", userID)
	result = .NothingNew
	for list in lists {
		switch common.KnownDeviceLists_admit(&stored.known, list, stored.storedCount) {
		case .NothingNew:
			continue
		case .Full:
			if result == .NothingNew {
				result = .Full
			}
			continue
		case .Store:
		}
		if _, err := common.KnownDeviceLists_learn(&stored.known, list); err != .None {
			// The router checked it. Nothing has changed.
			continue
		}
		hash := common.hashDeviceList(list)
		hashHex, listHex := databaseHexParam(hash[:]), databaseHexParam(list)
		defer delete(hashHex)
		defer delete(listHex)
		databaseRoomLogCommand(
			conn,
			DATABASE_STORE_DEVICE_LIST_SQL,
			{userParam, hashHex, listHex},
		) or_return
		stored.storedCount += 1
		result = .Stored
	}
	if result != .Stored {
		return result, true
	}

	newest := make([dynamic]string, context.temp_allocator)
	for list in stored.known.lists {
		if list.isNewest {
			hash := list.hash
			append(&newest, databaseTempHex(hash[:]))
		}
	}
	newestParam := databaseTextArray(newest[:])
	defer delete(newestParam)
	databaseRoomLogCommand(
		conn,
		DATABASE_MARK_NEWEST_DEVICE_LISTS_SQL,
		{userParam, newestParam},
	) or_return

	keys := make([dynamic]string, context.temp_allocator)
	added := make([dynamic]string, context.temp_allocator)
	removed := make([dynamic]string, context.temp_allocator)
	for device in stored.known.devices {
		device := device
		append(&keys, databaseTempHex(device.deviceKey[:]))
		append(&added, fmt.tprintf("%d", device.addedAt))
		append(&removed, fmt.tprintf("%d", device.removedAt))
	}
	keysParam, addedParam := databaseTextArray(keys[:]), databaseTextArray(added[:])
	removedParam := databaseTextArray(removed[:])
	defer delete(keysParam)
	defer delete(addedParam)
	defer delete(removedParam)
	databaseRoomLogCommand(
		conn,
		DATABASE_STORE_DEVICES_SQL,
		{userParam, keysParam, addedParam, removedParam},
	) or_return
	databaseDropRemovedOwnMessages(conn, userID) or_return
	droppedBundles := databaseDropOutdatedBundles(conn, userID, accountKey) or_return

	common.DatabaseDevicesChange_deinit(change)
	change^ = {
		stored         = true,
		userId         = userID,
		accountKey     = accountKey,
		lists          = databaseNewestLists(&stored.known),
		droppedBundles = droppedBundles,
	}
	append(&change.devices, ..stored.known.devices[:])
	databaseRoomLogDevicesChanged(
		conn,
		userID,
		serverIdentityPublicKey,
		&change.roomUpdates,
	) or_return
	return .Stored, true
}

@(private)
databaseTempHex :: proc(bytes: []u8) -> string {
	context.allocator = context.temp_allocator
	return common.encodeBytesToHex(bytes)
}

// The key bundle of a device that no longer counts goes at once, and so does one that names no list
// with every removal (section 10.5): its key can be known to the removed device. Its own device
// makes a new key when it hears of the removal.
@(private = "file")
databaseDropOutdatedBundles :: proc(
	conn: pg.Conn,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	dropped: bool,
	ok: bool,
) {
	// Loaded again, because learning a list drops the older ones that a bundle may name.
	stored, loadOK := databaseLoadKnownLists(conn, userID, accountKey)
	defer DatabaseKnownLists_deinit(&stored)
	if !loadOK {
		return false, false
	}
	userParam := fmt.tprintf("%d", userID)
	result := databaseRoomLogQuery(conn, DATABASE_DEVICE_BUNDLE_LISTS_SQL, {userParam})
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false, false
	}
	for row in 0 ..< pg.n_tuples(result) {
		deviceKey: common.DevicePublicKeyBytes
		if !databaseGetHexBytes(result, row, 1, deviceKey[:]) {
			return dropped, false
		}
		names, _ := databaseGetDeviceListNames(result, row, 2)
		status := common.signInDeviceStatus(accountKey, stored.known.devices[:], deviceKey)
		if status == .Accepted &&
		   common.KnownDeviceLists_coverRemovals(&stored.known, names.names[:names.count]) {
			continue
		}
		deviceParam := databaseGetText(result, row, 0)
		defer delete(deviceParam)
		databaseRoomLogCommand(conn, DATABASE_DELETE_DEVICE_BUNDLE_SQL, {deviceParam}) or_return
		dropped = true
	}
	return dropped, true
}

// A user_encryption_keys.device_lists column read as hex. False if a bundle cannot have such names.
databaseGetDeviceListNames :: proc(
	result: pg.Result,
	row: i32,
	column: i32,
) -> (
	names: common.DeviceListNames,
	ok: bool,
) {
	bytes := databaseGetOwnedHexBytes(result, row, column)
	defer delete(bytes)
	if len(bytes) % common.DEVICE_LIST_NAME_SIZE != 0 ||
	   len(bytes) > common.DEVICE_LISTS_NAMED_MAX * common.DEVICE_LIST_NAME_SIZE {
		return {}, false
	}
	names.count = len(bytes) / common.DEVICE_LIST_NAME_SIZE
	for index in 0 ..< names.count {
		copy(names.names[index][:], bytes[index * common.DEVICE_LIST_NAME_SIZE:])
	}
	return names, true
}

databaseDeviceListNamesHex :: proc(names: common.DeviceListNames) -> string {
	names := names
	bytes: [common.DEVICE_LISTS_NAMED_MAX * common.DEVICE_LIST_NAME_SIZE]u8
	for index in 0 ..< names.count {
		copy(bytes[index * common.DEVICE_LIST_NAME_SIZE:], names.names[index][:])
	}
	return common.encodeBytesToHex(bytes[:names.count * common.DEVICE_LIST_NAME_SIZE])
}

// ---------------------------------------------------------------------------------------------
// Signing in.

// ClientAuthRequest: the device first, then the account (databaseExecuteUserIdentityResolution).
// What an unknown device hears does not depend on whether there is an account
// (common.DatabaseDeviceStatus.NotListed). With lists everything is one transaction.
databaseExecuteUserIdentity :: proc(
	conn: pg.Conn,
	request: common.DatabaseUserIdentityRequest,
) -> common.DatabaseQueryResponse {
	device: common.DatabaseSignInDevice
	response: common.DatabaseQueryResponse
	if len(request.deviceLists) == 0 {
		response, _ = databaseSignIn(conn, request, &device)
	} else if transaction, beginOK := databaseRoomLogBegin(conn); !beginOK {
		response = databaseConnectionError(conn)
	} else {
		keep: bool
		response, keep = databaseSignIn(conn, request, &device)
		if !keep {
			databaseRoomLogRollback(conn, transaction)
		} else if !databaseRoomLogCommit(conn, transaction) {
			IPC__database_query_response_deinit(response)
			response = databaseConnectionError(conn)
			databaseRoomLogRollback(conn, transaction)
		}
	}
	identity, identityOK := &response.result.(common.DatabaseUserIdentityResult)
	if !response.success || !identityOK {
		common.DatabaseSignInDevice_deinit(&device)
		// Clients try again by themselves then (MainRouterState_identityFailureMessage).
		response.passing = databaseErrorIsPassing(string(databaseRefusedSQLState[:]))
		return response
	}
	identity.device = device
	return response
}

// keep is false if nothing of it may stay: after a failure, and for an account that was made for a
// device that turns out not to be one of its devices.
@(private = "file")
databaseSignIn :: proc(
	conn: pg.Conn,
	request: common.DatabaseUserIdentityRequest,
	device: ^common.DatabaseSignInDevice,
) -> (
	response: common.DatabaseQueryResponse,
	keep: bool,
) {
	userID, findOK := databaseFindAccount(conn, request.publicKey)
	if !findOK ||
	   !databaseCheckSignInDevice(
			   conn,
			   userID,
			   request.publicKey,
			   request.deviceKey,
			   request.deviceLists[:],
			   request.serverIdentityPublicKey,
			   device,
		   ) {
		return databaseConnectionError(conn), false
	}
	if device.status != .Accepted {
		return databaseSuccess(common.DatabaseUserIdentityResult{}), true
	}
	response = databaseExecuteUserIdentityResolution(conn, request)
	identity, identityOK := response.result.(common.DatabaseUserIdentityResult)
	if !response.success || !identityOK || identity.userId <= 0 || identity.banned {
		return response, response.success
	}
	if !databaseCompleteSignIn(
		conn,
		identity.userId,
		request.publicKey,
		request.deviceKey,
		userID == 0 ? request.deviceLists[:] : nil,
		request.serverIdentityPublicKey,
		device,
	) {
		failure := databaseConnectionError(conn)
		IPC__database_query_response_deinit(response)
		return failure, false
	}
	if device.status != .Accepted {
		IPC__database_query_response_deinit(response)
		return databaseSuccess(common.DatabaseUserIdentityResult{}), false
	}
	return response, true
}

// Whether the device may sign in to the account userID (0: there is none), after storing the lists
// that the session brought. They are stored also for a device that is not let in: the account key
// signed them, so they are as good as from anybody else (ClientStoreDeviceLists), and a removal in
// them counts from now on.
//
// Without an account there is nothing to store them with, and they only say whether the device can
// belong to the key that wants one. databaseCompleteSignIn decides once they are stored.
@(private = "file")
databaseCheckSignInDevice :: proc(
	conn: pg.Conn,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
	lists: [][]u8,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	device: ^common.DatabaseSignInDevice,
) -> bool {
	if userID == 0 {
		known := common.KnownDeviceLists_init(accountKey)
		defer common.KnownDeviceLists_deinit(&known)
		for list in lists {
			_, _ = common.KnownDeviceLists_learn(&known, list)
		}
		status := common.signInDeviceStatus(accountKey, known.devices[:], deviceKey)
		device.status = status == .Accepted ? .Accepted : .NotListed
		return true
	}
	if len(lists) > 0 {
		_ = databaseStoreLists(
			conn,
			userID,
			accountKey,
			lists,
			serverIdentityPublicKey,
			&device.changed,
		) or_return
	}
	devices := make([dynamic]common.DeviceEntry)
	defer delete(devices)
	databaseLoadDevices(conn, userID, &devices) or_return
	device.status = common.signInDeviceStatus(accountKey, devices[:], deviceKey)
	if device.status == .Removed || device.status == .TooMany {
		stored, loadOK := databaseLoadKnownLists(conn, userID, accountKey)
		defer DatabaseKnownLists_deinit(&stored)
		if !loadOK {
			return false
		}
		device.lists = databaseNewestLists(&stored.known, removed = deviceKey)
	}
	return true
}

// The account exists: stores the lists of a new one, and counts the sign-in. The stored lists have
// the last word on the device (device.status), because of several that somebody brings not all may
// be stored (KnownDeviceLists_admit). If it is not Accepted, nothing of the account may stay.
databaseCompleteSignIn :: proc(
	conn: pg.Conn,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
	lists: [][]u8,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	device: ^common.DatabaseSignInDevice,
) -> bool {
	if len(lists) > 0 {
		_ = databaseStoreLists(
			conn,
			userID,
			accountKey,
			lists,
			serverIdentityPublicKey,
			&device.changed,
		) or_return
		devices := make([dynamic]common.DeviceEntry)
		defer delete(devices)
		databaseLoadDevices(conn, userID, &devices) or_return
		if common.signInDeviceStatus(accountKey, devices[:], deviceKey) != .Accepted {
			common.DatabaseDevicesChange_deinit(&device.changed)
			device.status = .NotListed
			return true
		}
	}
	deviceKey := deviceKey
	deviceHex := databaseHexParam(deviceKey[:])
	defer delete(deviceHex)
	result := databaseRoomLogQuery(
		conn,
		DATABASE_DEVICE_SIGN_IN_SQL,
		{fmt.tprintf("%d", userID), deviceHex, fmt.tprintf("%d", common.SIGN_IN_NUMBER_MAX)},
	)
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return false
	}
	if pg.n_tuples(result) != 1 {
		// Only a client can miss the numbers, and only until its next sign-in.
		fmt.eprintfln("[Database] User %d has no row for the device that signed in", userID)
		return true
	}
	device.signIn.number, _ = databaseGetU64(result, 0, 0)
	device.signIn.confirmed, _ = databaseGetU64(result, 0, 1)
	databaseGetHexBytes(result, 0, 3, device.historyId[:])
	names := databaseGetOwnedHexBytes(result, 0, 2)
	defer delete(names)
	for offset := 0;
	    offset + common.DEVICE_LIST_NAME_SIZE <= len(names);
	    offset += common.DEVICE_LIST_NAME_SIZE {
		name: common.DeviceListName
		copy(name[:], names[offset:])
		append(&device.signIn.listNames, name)
	}
	return databaseLoadSeenDevices(conn, userID, &device.seen)
}

// ClientRegister with a device: as databaseExecuteUserIdentity. The device was in when the session
// began to register, and an account that appeared since makes the statement answer HasAccount.
databaseExecuteRegisterDevice :: proc(
	conn: pg.Conn,
	request: common.DatabaseRegisterRequest,
) -> common.DatabaseQueryResponse {
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	response := databaseExecuteRegister(conn, request)
	keep := response.success
	registered, registeredOK := &response.result.(common.DatabaseRegisterResult)
	if response.success && registeredOK && registered.outcome == .Created {
		if !databaseCompleteSignIn(
			conn,
			registered.userId,
			request.publicKey,
			request.deviceKey,
			request.deviceLists[:],
			request.serverIdentityPublicKey,
			&registered.device,
		) {
			failure := databaseConnectionError(conn)
			IPC__database_query_response_deinit(response)
			response = failure
			keep = false
		} else if registered.device.status != .Accepted {
			// The invite code is as it was, too.
			IPC__database_query_response_deinit(response)
			response = databaseSuccess(
				common.DatabaseRegisterResult{outcome = .DeviceNotListed},
			)
			keep = false
		}
	}
	if !keep {
		databaseRoomLogRollback(conn, transaction)
	} else if !databaseRoomLogCommit(conn, transaction) {
		IPC__database_query_response_deinit(response)
		response = databaseConnectionError(conn)
		databaseRoomLogRollback(conn, transaction)
	}
	return response
}

// ---------------------------------------------------------------------------------------------
// ClientStoreDeviceLists, ClientFetchDeviceLists, ClientConfirmSignIn, and a device that left.

databaseExecuteDevices :: proc(
	conn: pg.Conn,
	request: common.DatabaseDevicesRequest,
) -> common.DatabaseQueryResponse {
	result := common.DatabaseDevicesResult {
		action = request.action,
	}
	ok: bool
	switch request.action {
	case .ConfirmSignIn:
		deviceKey := request.deviceKey
		deviceHex := databaseHexParam(deviceKey[:])
		defer delete(deviceHex)
		number := fmt.tprintf("%d", min(request.number, common.SIGN_IN_NUMBER_MAX))
		ok = databaseRoomLogCommand(
			conn,
			DATABASE_CONFIRM_SIGN_IN_SQL,
			{fmt.tprintf("%d", request.requesterUserId), deviceHex, number},
		)
	case .Left:
		deviceKey := request.deviceKey
		deviceHex := databaseHexParam(deviceKey[:])
		defer delete(deviceHex)
		result.userId = request.requesterUserId
		ok =
			databaseRoomLogCommand(
				conn,
				DATABASE_DEVICE_LEFT_SQL,
				{fmt.tprintf("%d", request.requesterUserId), deviceHex},
			) &&
			databaseLoadSeenDevices(conn, request.requesterUserId, &result.seen)
	case .Fetch:
		ok = databaseFetchLists(conn, request, &result)
	case .Store:
		transaction, beginOK := databaseRoomLogBegin(conn)
		if !beginOK {
			return databaseConnectionError(conn)
		}
		ok = databaseStoreListsAndBundle(conn, request, &result)
		if ok {
			ok = databaseRoomLogCommit(conn, transaction)
		}
		if !ok {
			failure := databaseConnectionError(conn)
			databaseRoomLogRollback(conn, transaction)
			common.DatabaseDevicesResult_deinit(&result)
			return failure
		}
	}
	if !ok {
		common.DatabaseDevicesResult_deinit(&result)
		return databaseConnectionError(conn)
	}
	return databaseSuccess(result)
}

@(private = "file")
databaseFetchLists :: proc(
	conn: pg.Conn,
	request: common.DatabaseDevicesRequest,
	result: ^common.DatabaseDevicesResult,
) -> bool {
	names := make([dynamic]string, context.temp_allocator)
	for name in request.names {
		name := name
		append(&names, databaseTempHex(name[:]))
	}
	namesParam := databaseTextArray(names[:])
	defer delete(namesParam)
	rows := databaseRoomLogQuery(
		conn,
		DATABASE_FETCH_DEVICE_LISTS_SQL,
		{
			fmt.tprintf("%d", request.requesterUserId),
			fmt.tprintf("%d", request.userId),
			namesParam,
		},
	)
	defer pg.clear(rows)
	if pg.result_status(rows) != .Tuples_OK {
		return false
	}
	if pg.n_tuples(rows) == 0 {
		result.result = .Unknown
		return true
	}
	result.userId = request.userId
	result.result = .Fetched
	for row in 0 ..< pg.n_tuples(rows) {
		if list := databaseGetOwnedHexBytes(rows, row, 0); list != nil {
			append(&result.lists, list)
		}
	}
	return true
}

// The lists first and then the bundle: the bundle's device may be one that these lists bring.
@(private = "file")
databaseStoreListsAndBundle :: proc(
	conn: pg.Conn,
	request: common.DatabaseDevicesRequest,
	result: ^common.DatabaseDevicesResult,
) -> bool {
	userID := databaseFindAccount(conn, request.accountKey) or_return
	if userID != 0 && userID != request.requesterUserId {
		if !(databaseMayHaveKeysOf(conn, request.requesterUserId, userID) or_return) {
			userID = 0
		}
	}
	if userID == 0 {
		result.result = .Unknown
		return true
	}
	result.userId = userID
	result.result = databaseStoreLists(
		conn,
		userID,
		request.accountKey,
		request.lists[:],
		request.serverIdentityPublicKey,
		&result.changed,
	) or_return
	if request.hasBundle && userID == request.requesterUserId {
		result.published = databasePublishBundle(
			conn,
			common.DatabasePublishEncryptionKeyRequest {
				deviceKey = request.deviceKey,
				bundle = request.bundle,
			},
		) or_return
	}
	stored, loadOK := databaseLoadKnownLists(conn, userID, request.accountKey)
	defer DatabaseKnownLists_deinit(&stored)
	result.lists = databaseNewestLists(&stored.known, without = request.lists[:])
	return loadOK
}
