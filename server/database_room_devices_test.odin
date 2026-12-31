#+private file
package server

import "../common"
import "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "pg"

// Encrypted rooms of accounts with several devices (#86 package MD4, protocol 55, migration 35)
// against a real PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1.

World :: DeviceTestWorld
Account :: DeviceTestAccount
Device :: DeviceTestDevice

// An account and the device that acts for it.
At :: struct {
	account: Account,
	device:  Device,
}

Entry :: struct {
	action:   common.RoomLogAction,
	target:   Account,
	managers: []Account, // Create
	full:     bool, // Create, of a room with Full history
}

// What a member's client has of a room's member log: everything it fetched, checked as it came.
Log :: struct {
	state:   common.RoomLogDeviceState,
	entries: [dynamic][]u8,
	lists:   [dynamic][]u8,
	pages:   int,
}

listHash :: proc(account: Account) -> common.DeviceListHash {
	return account.list == nil ? {} : common.hashDeviceList(account.list)
}

createRoom :: proc(world: World, creator: Account, name: string, full := false) -> int {
	databaseAdminTestGrant(world.conn, creator.id)
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseCreateRoomRequest {
			creatorUserId = creator.id,
			name = name,
			roomType = .ChatAndVoice,
			access = .MemberInvite,
			historyVisibility = full ? .Full : .FromJoin,
			encrypted = true,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomMutationResult)
	assert(response.success && ok && result.changed, response.message)
	return result.room.id
}

// The log as reader's client fetches and checks it, page by page. In the temp allocator.
fetchLog :: proc(world: World, reader: Account, roomID: int) -> (log: Log) {
	log.state = common.RoomLogDeviceState_init(roomID, context.temp_allocator)
	for {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseFetchRoomLogRequest {
				actorUserId = reader.id,
				roomId = roomID,
				afterVersion = log.state.version,
			},
		)
		defer IPC__database_query_response_deinit(response)
		page, ok := response.result.(common.DatabaseFetchRoomLogResult)
		assert(response.success && ok, response.message)
		assert(page.outcome == .Applied, fmt.tprintf("expected the log, got %v", page.outcome))
		log.pages += 1
		applyLog(world, &log, page.entries[:], page.lists[:])
		if !page.hasMore {
			assert(log.state.version == page.headVersion, "expected the whole log")
			return
		}
		assert(len(page.entries) > 0, "expected a page to bring something")
	}
}

applyLog :: proc(world: World, log: ^Log, entries: [][]u8, lists: [][]u8) {
	context.allocator = context.temp_allocator
	for list in lists {
		append(&log.lists, slice.clone(list))
	}
	ctx := common.RoomLogDeviceContext {
		base = {serverIdentityPublicKey = world.serverKey},
		lookupList = proc(userData: rawptr, hash: common.DeviceListHash) -> ([]u8, bool) {
			for list in (^Log)(userData).lists {
				if common.hashDeviceList(list) == hash {
					return list, true
				}
			}
			return nil, false
		},
		listUserData = log,
	}
	for entry in entries {
		_, err := common.RoomLogDeviceState_apply(&log.state, entry, ctx)
		assert(err == .None, fmt.tprintf("expected entry %d valid, got %v", log.state.version, err))
		append(&log.entries, slice.clone(entry))
	}
}

// The next entry of log, signed by actor's device.
signEntry :: proc(world: World, log: Log, actor: At, spec: Entry) -> []u8 {
	entry := common.RoomLogDeviceEntry {
		base = {
			roomID = log.state.roomID,
			version = log.state.version + 1,
			prevHash = log.state.headHash,
			action = spec.action,
			targetUserID = spec.target.id,
			targetIdentityKey = spec.target.key.public,
			actorUserID = actor.account.id,
			actorIdentityKey = actor.account.key.public,
			createdAt = 1_731_600_000,
		},
		actorLists = deviceTestListNames(actor.account),
	}
	#partial switch spec.action {
	case .Create:
		managers := make([]common.RoomLogManager, len(spec.managers), context.temp_allocator)
		lists := make([]common.DeviceListHash, len(spec.managers), context.temp_allocator)
		for manager, index in spec.managers {
			managers[index] = {manager.id, manager.key.public}
			lists[index] = listHash(manager)
		}
		entry.targetList = listHash(spec.target)
		entry.settings = {
			access = .MemberInvite,
			historyVisibility = spec.full ? .Full : .FromJoin,
			creatorJoins = true,
			managers = managers,
		}
		entry.managerLists = lists
	case .Add, .AddManager:
		entry.targetList = listHash(spec.target)
	}
	err := common.signRoomLogDeviceEntry(&entry, world.serverKey, actor.device.key.private)
	assert(err == .None, fmt.tprintf("expected the entry to sign, got %v", err))
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	n, encodeErr := common.encodeRoomLogDeviceEntry(entry, buffer[:])
	assert(encodeErr == .None, fmt.tprintf("expected the entry to encode, got %v", encodeErr))
	return slice.clone(buffer[:n], context.temp_allocator)
}

// The next entry of log as the server writes one itself.
unsignedEntry :: proc(log: Log, spec: Entry) -> []u8 {
	entry := common.RoomLogDeviceEntry {
		base = {
			roomID = log.state.roomID,
			version = log.state.version + 1,
			prevHash = log.state.headHash,
			action = spec.action,
			targetUserID = spec.target.id,
			targetIdentityKey = spec.target.key.public,
			createdAt = 1_731_600_000,
		},
		targetList = listHash(spec.target),
	}
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	n, err := common.encodeRoomLogDeviceEntry(entry, buffer[:])
	assert(err == .None, fmt.tprintf("expected the entry to encode, got %v", err))
	return slice.clone(buffer[:n], context.temp_allocator)
}

// Hands the server an entry in session's name and copies the answer.
append_ :: proc(
	world: World,
	roomID: int,
	session: At,
	entry: []u8,
) -> common.DatabaseAppendRoomLogResult {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseAppendRoomLogRequest {
			actorUserId = session.account.id,
			roomId = roomID,
			entry = entry,
			deviceKey = session.device.key.device,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseAppendRoomLogResult)
	assert(response.success && ok, response.message)
	result.update = copyUpdate(result.update)
	return result
}

copyUpdate :: proc(update: common.RoomLogUpdate) -> common.RoomLogUpdate {
	context.allocator = context.temp_allocator
	copied := update
	copied.entries = common.deviceListsClone(update.entries[:])
	copied.lists = common.deviceListsClone(update.lists[:])
	copied.memberUserIDs = slice.clone_to_dynamic(update.memberUserIDs[:])
	copied.managerUserIDs = slice.clone_to_dynamic(update.managerUserIDs[:])
	return copied
}

// Signs and appends an entry that has to be applied.
change :: proc(
	world: World,
	roomID: int,
	log: Log,
	actor: At,
	spec: Entry,
) -> common.RoomLogUpdate {
	result := append_(world, roomID, actor, signEntry(world, log, actor, spec))
	assert(
		result.outcome == .Applied,
		fmt.tprintf("expected %v applied, got %v %v", spec.action, result.outcome, result.logError),
	)
	return result.update
}

// Stores account's newest list and returns what its rooms' logs got from it.
storeList :: proc(world: World, account: Account) -> []common.RoomLogUpdate {
	lists := make([dynamic][]u8, context.temp_allocator)
	append(&lists, account.list)
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseDevicesRequest {
			action = .Store,
			requesterUserId = account.id,
			accountKey = account.key.public,
			lists = lists,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseDevicesResult)
	assert(
		response.success && ok && result.result == .Stored,
		fmt.tprintf("expected the list stored: %s %v", response.message, result.result),
	)
	return copyUpdates(result.changed.roomUpdates[:])
}

copyUpdates :: proc(updates: []common.RoomLogUpdate) -> []common.RoomLogUpdate {
	copied := make([]common.RoomLogUpdate, len(updates), context.temp_allocator)
	for update, index in updates {
		copied[index] = copyUpdate(update)
	}
	return copied
}

// Moves every entry but the first by so many versions, and back: a damaged log, which the server
// leaves alone.
damage :: proc(world: World, roomID, by: int) {
	devicesTestExec(
		world.conn,
		"UPDATE room_log_entries SET version = version + %d WHERE room_id = %d AND version > 1",
		by,
		roomID,
	)
}

repair :: proc(world: World, seconds := 0) -> (updates: []common.RoomLogUpdate, changed: string) {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseRepairDevicesRequest {
			changedWithinSeconds = seconds,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRepairDevicesResult)
	assert(response.success && ok && !result.incomplete, response.message)
	builder := strings.builder_make(context.temp_allocator)
	for account in result.changes {
		assert(account.stored && len(account.lists) > 0, "expected the account's newest lists")
		fmt.sbprintf(&builder, "%d:%d;", account.userId, len(account.devices))
	}
	return copyUpdates(result.roomUpdates[:]), strings.to_string(builder)
}

// "version action target" of every entry of an update.
describe :: proc(update: common.RoomLogUpdate) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for data, index in update.entries {
		managers: [common.ROOM_LOG_MANAGERS_MAX]common.RoomLogManager
		lists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
		entry, err := common.decodeRoomLogDeviceEntry(data, managers[:], lists[:])
		assert(err == .None, "expected an entry")
		fmt.sbprintf(
			&builder,
			"%s%d %v %d",
			index > 0 ? ", " : "",
			entry.version,
			entry.action,
			entry.targetUserID,
		)
	}
	return strings.to_string(builder)
}

expect :: proc(what, got, expected: string) {
	assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got))
}

// Whether the statements let a device write in the room, which has to be what the log says.
expectWriter :: proc(world: World, log: Log, who: At, expected: bool) {
	device := who.device.key.device
	key := common.encodeBytesToHex(device[:])
	defer delete(key)
	value := databaseAdminTestValue(
		world.conn,
		fmt.tprintf(
			"SELECT %s%d%s%d%sdecode('%s', 'hex')%s::text",
			DATABASE_ROOM_DEVICE_WRITES_OPEN_SQL,
			log.state.roomID,
			DATABASE_ROOM_DEVICE_WRITES_ROOM_SQL,
			who.account.id,
			DATABASE_ROOM_DEVICE_WRITES_ACCOUNT_SQL,
			key,
			DATABASE_ROOM_DEVICE_WRITES_CLOSE_SQL,
		),
	)
	expect("may write", value, expected ? "true" : "false")
	state := log.state
	inLog := common.RoomLogDeviceState_mayWriteAt(
		&state,
		who.account.id,
		device,
		log.state.version,
	)
	assert(inLog == expected, "expected the log to say the same")
}

// The member log learns of devices: when a room is made, when a list is stored, before and after an
// entry, and only what is new.
@(test)
testMemberLogNamesDevicesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "room_log_devices")
	alice, desk := deviceTestAccount(world, "log-alice")
	phone := deviceTestAdd(world, &alice)
	bob, bobs := deviceTestAccount(world, "log-bob")
	carol, carols := deviceTestAccount(world, "log-carol")

	// A Create by a second device. The other manager has no list.
	roomID := createRoom(world, alice, "devices")
	log := Log {
		state = common.RoomLogDeviceState_init(roomID, context.temp_allocator),
	}
	update := change(
		world,
		roomID,
		log,
		{alice, phone},
		{action = .Create, target = alice, managers = {alice, carol}},
	)
	expect("the Create", describe(update), fmt.tprintf("1 Create %d", alice.id))
	assert(
		len(update.lists) == 1 &&
		string(update.lists[0]) == string(alice.list) &&
		update.afterVersion == 0 &&
		slice.equal(update.memberUserIDs[:], []int{alice.id}) &&
		slice.equal(update.managerUserIDs[:], []int{alice.id, carol.id}),
		fmt.tprintf("expected the creator's list and both managers, got %v", update),
	)
	log = fetchLog(world, alice, roomID)
	expectWriter(world, log, {alice, phone}, true)
	expectWriter(world, log, {alice, desk}, true)
	expectWriter(world, log, {carol, carols}, true)
	expectWriter(world, log, {carol, phone}, false)

	// bob comes in with one device and adds another: every one of his rooms hears of it.
	update = change(world, roomID, log, {alice, desk}, {action = .Add, target = bob})
	expect("the Add", describe(update), fmt.tprintf("2 Add %d", bob.id))
	tablet := deviceTestAdd(world, &bob, stored = false)
	updates := storeList(world, bob)
	assert(len(updates) == 1, fmt.tprintf("expected one room told, got %d", len(updates)))
	expect("a new device", describe(updates[0]), fmt.tprintf("3 SetDevices %d", bob.id))
	assert(
		len(updates[0].lists) == 1 &&
		updates[0].afterVersion == 2 &&
		slice.equal(updates[0].memberUserIDs[:], []int{alice.id, bob.id}),
		"expected bob's list, for both members",
	)
	log = fetchLog(world, bob, roomID)
	expectWriter(world, log, {bob, tablet}, true)
	expectWriter(world, log, {bob, bobs}, true)

	// The same devices in a newer list say nothing new, and the server does not ask again.
	bob.entries[1].addedAt -= 1
	deviceTestNextList(world, &bob, stored = false)
	assert(len(storeList(world, bob)) == 0, "expected no entry for a list without news")
	devicesTestExpect(
		world.conn,
		"what the room keeps of lists",
		"4 lists, 2 bytes kept",
		fmt.tprintf(
			"SELECT count(*) + 1 || ' lists, ' || count(list) || ' bytes kept' " +
			"FROM room_log_lists WHERE room_id = %d",
			roomID,
		),
	)

	// An entry by a device that the log does not have, by one that is not the session's, and one
	// that names a list the server lacks. None of them changes the log.
	stranger := deviceTestAdd(world, &alice, stored = false)
	refused := append_(
		world,
		roomID,
		{alice, stranger},
		signEntry(world, log, {alice, stranger}, {action = .Remove, target = bob}),
	)
	assert(
		refused.outcome == .UnknownDevice && len(refused.update.entries) == 0,
		fmt.tprintf("expected an unknown device refused, got %v", refused.outcome),
	)
	refused = append_(
		world,
		roomID,
		{alice, desk},
		signEntry(world, log, {alice, phone}, {action = .Remove, target = bob}),
	)
	assert(
		refused.outcome == .NotAuthorized,
		fmt.tprintf("expected another device's entry refused, got %v", refused.outcome),
	)
	dave, _ := deviceTestAccount(world, "log-dave")
	deviceTestAdd(world, &dave, stored = false)
	refused = append_(
		world,
		roomID,
		{bob, bobs},
		signEntry(world, log, {bob, bobs}, {action = .Add, target = dave}),
	)
	assert(
		refused.outcome == .UnknownList && refused.logError == .UnknownList,
		fmt.tprintf("expected an unknown list refused, got %v", refused.outcome),
	)
	expect("the head", fmt.tprintf("%d", fetchLog(world, bob, roomID).state.version), "3")

	// dave's list arrives, and names a device that he has removed since: the entry with the first
	// list is followed by the news of the second.
	storeList(world, dave)
	first := dave
	dave.entries = slice.clone_to_dynamic(dave.entries[:], context.temp_allocator)
	deviceTestAdd(world, &dave, stored = false)
	storeList(world, dave)
	update = change(world, roomID, log, {bob, bobs}, {action = .Add, target = first})
	expect(
		"an Add with an older list",
		describe(update),
		fmt.tprintf("4 Add %d, 5 SetDevices %d", dave.id, dave.id),
	)
	assert(len(update.lists) == 2, fmt.tprintf("expected both lists, got %d", len(update.lists)))

	// bob takes the tablet out. It may not write any more, but what it wrote before counts.
	log = fetchLog(world, bob, roomID)
	deviceTestRemove(world, &bob, tablet, stored = false)
	updates = storeList(world, bob)
	assert(len(updates) == 1, "expected the room told of the removal")
	expect("a removal", describe(updates[0]), fmt.tprintf("6 SetDevices %d", bob.id))
	log = fetchLog(world, alice, roomID)
	expectWriter(world, log, {bob, tablet}, false)
	expectWriter(world, log, {bob, bobs}, true)
	assert(
		common.RoomLogDeviceState_mayWriteAt(&log.state, bob.id, tablet.key.device, 5) &&
		!common.RoomLogDeviceState_mayWriteAt(&log.state, bob.id, tablet.key.device, 2),
		"expected the tablet to count from 3 to 5",
	)

	// The account key changes in the database. The room goes on with its own copies of the lists.
	devicesTestExec(
		world.conn,
		"UPDATE users SET public_key = sha256('another') WHERE id = %d",
		bob.id,
	)
	update = change(world, roomID, log, {alice, desk}, {action = .Remove, target = dave})
	expect("after a new account key", describe(update), fmt.tprintf("7 Remove %d", dave.id))
}

// What was missed is made up for: a room whose log could not be written when the list came, at the
// next start, at the next entry, and after a truncation.
@(test)
testMemberLogDevicesAreRepairedAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "room_log_repairs")
	alice, desk := deviceTestAccount(world, "repair-alice")
	bob, _ := deviceTestAccount(world, "repair-bob")
	rooms: [2]int
	for &roomID, index in rooms {
		roomID = createRoom(world, alice, fmt.tprintf("repair-%d", index))
		log := Log {
			state = common.RoomLogDeviceState_init(roomID, context.temp_allocator),
		}
		change(
			world,
			roomID,
			log,
			{alice, desk},
			{action = .Create, target = alice, managers = {alice}},
		)
		log = fetchLog(world, alice, roomID)
		change(world, roomID, log, {alice, desk}, {action = .Add, target = bob})
	}
	// The first room is damaged when bob's list comes, so only the second one hears of it.
	damage(world, rooms[0], 100)
	tablet := deviceTestAdd(world, &bob, stored = false)
	updates := storeList(world, bob)
	assert(
		len(updates) == 1 && updates[0].roomId == rooms[1],
		"expected only the intact room told",
	)
	updates, _ = repair(world)
	assert(len(updates) == 0, "expected a damaged room left alone")
	damage(world, rooms[0], -100)
	changed: string
	updates, changed = repair(world)
	assert(
		len(updates) == 1 && updates[0].roomId == rooms[0] && changed == "",
		fmt.tprintf("expected the first room made up for, got %v %q", len(updates), changed),
	)
	expect("the repair", describe(updates[0]), fmt.tprintf("3 SetDevices %d", bob.id))
	updates, _ = repair(world)
	assert(len(updates) == 0, "expected nothing left to do")

	// After a lost connection the accounts whose lists are recent are named as well.
	updates, changed = repair(world, 3600)
	assert(len(updates) == 0, "expected no news for the logs")
	expect("recent lists", changed, fmt.tprintf("%d:2;", bob.id))
	devicesTestExec(
		world.conn,
		"UPDATE user_device_lists SET stored_at = now() - interval '2 hours'",
	)
	_, changed = repair(world, 3600)
	expect("old lists", changed, "")

	// An entry in a room that has missed a list is refused, because the news come first.
	log := fetchLog(world, alice, rooms[0])
	damage(world, rooms[0], 100)
	deviceTestRemove(world, &bob, tablet, stored = false)
	storeList(world, bob)
	damage(world, rooms[0], -100)
	late := append_(
		world,
		rooms[0],
		{alice, desk},
		signEntry(world, log, {alice, desk}, {action = .Remove, target = bob}),
	)
	assert(
		late.outcome == .Conflict,
		fmt.tprintf("expected the entry to come too late, got %v", late.outcome),
	)
	expect("the news", describe(late.update), fmt.tprintf("4 SetDevices %d", bob.id))
	expectWriter(world, fetchLog(world, alice, rooms[0]), {bob, tablet}, false)

	// A truncation to before the devices came brings them back in the same transaction.
	devicesTestExec(
		world.conn,
		"UPDATE room_log_entries SET entry = '\\x02' WHERE room_id = %d AND version = 3",
		rooms[0],
	)
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseRoomLogRepairRequest {
			action = .Truncate,
			actorUserId = alice.id,
			roomId = rooms[0],
			toVersion = 2,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomLogRepairResult)
	assert(
		response.success && ok && result.outcome == .Applied,
		fmt.tprintf("expected the truncation: %s %v", response.message, result.outcome),
	)
	expect("after the truncation", describe(result.update), fmt.tprintf("3 SetDevices %d", bob.id))
	log = fetchLog(world, alice, rooms[0])
	assert(log.state.version == 3, "expected the head at the repair's entry")
	expectWriter(world, log, {bob, tablet}, false)
	devicesTestExpect(
		world.conn,
		"the tablet was never let in",
		"0",
		fmt.tprintf(
			"SELECT count(*) FROM room_log_devices WHERE room_id = %d AND until_version > 0",
			rooms[0],
		),
	)
}

// A long log with large lists comes in pages, each of which can be checked with what came before.
@(test)
testMemberLogPagesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "room_log_pages")
	alice, desk := deviceTestAccount(world, "pages-alice")
	roomID := createRoom(world, alice, "pages")
	log := Log {
		state = common.RoomLogDeviceState_init(roomID, context.temp_allocator),
	}
	create := Entry {
		action   = .Create,
		target   = alice,
		managers = {alice},
	}
	change(world, roomID, log, {alice, desk}, create)
	log = fetchLog(world, alice, roomID)
	// As many devices as an account can ever have, all but the last taken out again. The server
	// would write the same entries; it would only take longer.
	STEPS :: 2 * (common.DEVICES_EVER_MAX - 1) - 1
	for index in 0 ..< STEPS {
		if index % 2 == 0 {
			deviceTestAdd(world, &alice, stored = false)
		} else {
			alice.entries[len(alice.entries) - 1].removedAt = DEVICES_TEST_CREATED + 1000
			deviceTestNextList(world, &alice, stored = false)
		}
		entry := unsignedEntry(log, {action = .SetDevices, target = alice})
		applyLog(world, &log, {entry}, {alice.list})
		hash := listHash(alice)
		devicesTestExec(
			world.conn,
			"WITH entry AS (INSERT INTO room_log_entries (room_id, version, entry) " +
			"VALUES (%d, %d, decode('%s', 'hex'))) INSERT INTO room_log_lists " +
			"(room_id, list_hash, list, version) VALUES (%[0]d, decode('%[3]s', 'hex'), " +
			"decode('%[4]s', 'hex'), %[1]d)",
			roomID,
			log.state.version,
			databaseTempHex(entry),
			databaseTempHex(hash[:]),
			databaseTempHex(alice.list),
		)
	}
	devicesTestExec(
		world.conn,
		"UPDATE rooms SET log_version = %d WHERE id = %d",
		log.state.version,
		roomID,
	)
	updates, _ := repair(world)
	assert(len(updates) == 0, "expected the server to find nothing missing")
	log = fetchLog(world, alice, roomID)
	assert(
		log.state.version == STEPS + 1 && log.pages >= 2 && len(log.lists) == STEPS,
		fmt.tprintf(
			"expected every entry in several pages, each list once: %d in %d, %d lists",
			log.state.version,
			log.pages,
			len(log.lists),
		),
	)
}

// A made-up envelope (the router checks the signatures, not the database) of chain, which is
// owner's, for recipients. sender is who hands it in: the chain's account with any of its devices,
// or else a member who forwards it.
Envelope :: struct {
	roomID, epoch: int,
	chain:         common.ChainID,
	owner:         At,
	sender:        At,
	recipients:    []At,
	logHash:       common.RoomLogHash,
}

Stored :: struct {
	outcome:    common.RoomKeyEnvelopeOutcome,
	id:         int,
	recipients: []common.EnvelopeRecipientDevice,
}

// How many rows a table has. What the server refuses must not be in it.
countRows :: proc(world: World, table: string) -> int {
	query := fmt.tprintf("SELECT count(*)::text FROM %s", table)
	return testInt(databaseAdminTestValue(world.conn, query))
}

expectRows :: proc(world: World, table: string, before: int, isStored: bool) {
	added := countRows(world, table) - before
	assert(
		added == int(isStored),
		fmt.tprintf("%s: stored %v, and there are %d more rows", table, isStored, added),
	)
}

storeKeys :: proc(world: World, envelope: Envelope) -> (stored: Stored) {
	core := [4]u8{3, 8, 7, 6}
	sealed := make([]u8, len(core) + len(envelope.recipients) * common.ENVELOPE_V3_WRAP_SIZE)
	defer delete(sealed)
	copy(sealed, core[:])
	for to, index in envelope.recipients {
		wrap := common.envelopeV3Wrap(sealed[len(core):], index)
		serverTestWrapV3(wrap, to.account.id, to.device.keys.keyID, u8(index))
	}
	forwarder := envelope.sender.account.id
	if forwarder == envelope.owner.account.id {
		forwarder = 0
	}
	signer := deviceTestSigningKey(envelope.sender.account, envelope.sender.device)
	before := countRows(world, "room_key_envelopes")
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseStoreRoomKeyEnvelopeRequest {
			senderId = envelope.owner.account.id,
			roomId = envelope.roomID,
			epoch = envelope.epoch,
			chainId = envelope.chain,
			envelope = sealed,
			forwarderId = forwarder,
			coreLength = len(core),
			logHash = envelope.logHash,
			deviceKey = envelope.owner.device.key.device,
			sessionDeviceKey = envelope.sender.device.key.device,
			signer = common.MessageSigningKey_signer(signer),
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
	assert(response.success && ok, response.message)
	expectRows(world, "room_key_envelopes", before, result.outcome == .Stored)
	return {
		result.outcome,
		result.stored.id,
		slice.clone(result.recipients[:], context.temp_allocator),
	}
}

// What a device fetches: "envelope/position" for each, its own wrap checked.
fetchKeys :: proc(world: World, roomID: int, who: At, held: []Device = nil) -> string {
	reader := common.MessageReaderDevice {
		deviceKey = who.device.key.device,
	}
	reader.heldKeys.allocator = context.temp_allocator
	for device in held {
		append(&reader.heldKeys, device.keys.keyID)
	}
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseFetchRoomKeysRequest {
			userId = who.account.id,
			roomId = roomID,
			reader = reader,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseFetchRoomKeysResult)
	assert(response.success && ok && result.isMember, response.message)
	builder := strings.builder_make(context.temp_allocator)
	for envelope, index in result.envelopes {
		assert(
			len(envelope.wrap) == common.ENVELOPE_V3_WRAP_SIZE &&
			common.envelopeV3WrapUserID(envelope.wrap) == who.account.id &&
			int(envelope.wrap[100]) == int(envelope.wrapPosition) &&
			envelope.logHash != {} &&
			envelope.deviceKey != {} &&
			envelope.signer != {},
			"expected the device's wrap, and everything that is signed about the envelope",
		)
		fmt.sbprintf(
			&builder,
			"%s%d/%d",
			index > 0 ? " " : "",
			envelope.id,
			envelope.wrapPosition,
		)
	}
	return strings.to_string(builder)
}

rejectKeys :: proc(world: World, envelopeID: int, who: At) -> (rejected, deleted: bool) {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseRejectRoomKeyEnvelopeRequest {
			userId = who.account.id,
			envelopeId = envelopeID,
			reader = {deviceKey = who.device.key.device},
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRejectRoomKeyEnvelopeResult)
	assert(response.success && ok, response.message)
	return result.rejected, result.deleted
}

// Two members with two devices each, in an encrypted room whose log knows all of them.
KeysWorld :: struct {
	using world:                World,
	roomID:                     int,
	log:                        Log,
	alice, bob:                 Account,
	desk, phone, bobs, tablet: Device,
}

keysWorld :: proc(t: ^testing.T, label: string) -> (w: KeysWorld) {
	w.world = deviceTestWorld(t, label)
	w.alice, w.desk = deviceTestAccount(w, fmt.tprintf("%s-alice", label))
	w.phone = deviceTestAdd(w, &w.alice)
	w.bob, w.bobs = deviceTestAccount(w, fmt.tprintf("%s-bob", label))
	w.tablet = deviceTestAdd(w, &w.bob)
	w.roomID = createRoom(w, w.alice, label, full = true)
	w.log.state = common.RoomLogDeviceState_init(w.roomID, context.temp_allocator)
	creator := At{w.alice, w.desk}
	entry := Entry {
		action   = .Create,
		target   = w.alice,
		managers = {w.alice},
		full     = true,
	}
	change(w, w.roomID, w.log, creator, entry)
	w.log = fetchLog(w, w.alice, w.roomID)
	change(w, w.roomID, w.log, creator, {action = .Add, target = w.bob})
	w.log = fetchLog(w, w.alice, w.roomID)
	return
}

keysEnvelope :: proc(
	w: KeysWorld,
	chain: common.ChainID,
	owner, sender: At,
	recipients: []At,
) -> Envelope {
	return {
		roomID = w.roomID,
		epoch = w.log.state.version,
		chain = chain,
		owner = owner,
		sender = sender,
		recipients = recipients,
		logHash = w.log.state.headHash,
	}
}

// Room keys go to devices: whose chain it is, who gets which wrap, who has it already, and what one
// device rejects.
@(test)
testRoomKeysPerDeviceAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	w := keysWorld(t, "room_keys_devices")
	desk, phone := At{w.alice, w.desk}, At{w.alice, w.phone}
	bobs, tablet := At{w.bob, w.bobs}, At{w.bob, w.tablet}
	chain := common.ChainID(deviceTestNextID(w))
	other := common.ChainID(deviceTestNextID(w))
	everyone := []At{desk, phone, bobs, tablet}
	outcome :: proc(what: string, got: Stored, expected: common.RoomKeyEnvelopeOutcome) {
		assert(
			got.outcome == expected,
			fmt.tprintf("%s: expected %v, got %v", what, expected, got.outcome),
		)
	}
	// owner's chain, handed in by sender.
	store :: proc(
		w: KeysWorld,
		what: string,
		chain: common.ChainID,
		owner, sender: At,
		recipients: []At,
		expected: common.RoomKeyEnvelopeOutcome = .Stored,
	) -> Stored {
		stored := storeKeys(w, keysEnvelope(w, chain, owner, sender, recipients))
		outcome(what, stored, expected)
		return stored
	}

	envelope := keysEnvelope(w, chain, phone, phone, everyone)
	wrong := envelope
	wrong.logHash[3] ~= 1
	outcome("another log", storeKeys(w, wrong), .StaleEpoch)
	wrong = envelope
	wrong.epoch, wrong.logHash = 1, common.hashRoomLogEntry(w.log.entries[0])
	outcome("a new chain of an old epoch", storeKeys(w, wrong), .StaleEpoch)
	store(w, "the phone's new chain, from the desk", chain, phone, desk, everyone, .OtherDevice)
	ahead := phone
	deviceTestAdd(w, &w.alice, stored = false)
	ahead.account = w.alice
	store(w, "a list that the server lacks", chain, ahead, ahead, everyone, .UnknownSigner)

	stored := storeKeys(w, envelope)
	outcome("the phone's chain", stored, .Stored)
	assert(
		slice.equal(
			stored.recipients,
			[]common.EnvelopeRecipientDevice {
				{w.alice.id, w.desk.key.device, 0},
				{w.alice.id, w.phone.key.device, 1},
				{w.bob.id, w.bobs.key.device, 2},
				{w.bob.id, w.tablet.key.device, 3},
			},
		),
		fmt.tprintf("expected all four devices in wrap order, got %v", stored.recipients),
	)
	for who, index in everyone {
		wrap := fmt.tprintf("%d/%d", stored.id, index)
		expect("a device's wrap", fetchKeys(w, w.roomID, who), wrap)
	}

	// The chain stays the phone's, also when the desk seals it again for somebody.
	store(w, "the same chain as the desk's", chain, desk, desk, {bobs}, .OtherDevice)
	again := store(w, "the phone's chain again, from the desk", chain, phone, desk, {tablet})
	expect("both envelopes", fetchKeys(w, w.roomID, tablet),
		fmt.tprintf("%d/3 %d/0", stored.id, again.id))

	// A forward is stored for the device that lacks the chain, and for no other.
	watch := At{w.bob, {}}
	watch.device = deviceTestAdd(w, &w.bob, stored = false)
	storeList(w, w.bob)
	deviceTestPublish(w, w.bob, watch.device)
	watch.account = w.bob
	log := fetchLog(w, w.alice, w.roomID)
	store(w, "a forward to who has it", chain, phone, bobs, {bobs, tablet}, .AlreadyHeld)
	forward := store(w, "a forward to a new device", chain, phone, bobs, {bobs, tablet, watch})
	assert(
		slice.equal(
			forward.recipients,
			[]common.EnvelopeRecipientDevice{{w.bob.id, watch.device.key.device, 2}},
		),
		fmt.tprintf("expected the watch alone, got %v", forward.recipients),
	)
	expect("the watch", fetchKeys(w, w.roomID, watch), fmt.tprintf("%d/2", forward.id))
	store(w, "a forward of a chain nobody has", other, phone, bobs, {watch}, .StaleEpoch)
	store(w, "a forward with a wrong device", chain, desk, bobs, {watch}, .OtherDevice)

	// One device's reject leaves the others their wraps; the last one takes the account off.
	rejected, deleted := rejectKeys(w, stored.id, tablet)
	assert(rejected && !deleted, "expected the tablet's wrap gone")
	rejected, _ = rejectKeys(w, stored.id, tablet)
	assert(!rejected, "expected nothing left to reject")
	expect("the tablet", fetchKeys(w, w.roomID, tablet), fmt.tprintf("%d/0", again.id))
	expect("bob's other device", fetchKeys(w, w.roomID, bobs), fmt.tprintf("%d/2", stored.id))
	rejected, _ = rejectKeys(w, stored.id, phone)
	assert(!rejected, "expected a device to keep its own chain")
	rejected, deleted = rejectKeys(w, stored.id, desk)
	assert(rejected && !deleted, "expected the desk to reject the phone's chain")
	rejected, deleted = rejectKeys(w, stored.id, bobs)
	assert(rejected && !deleted, "expected bob's last wrap gone")
	devicesTestExpect(
		w.conn,
		"who is left",
		fmt.tprintf("%d", w.alice.id),
		fmt.tprintf(
			"SELECT array_to_string(recipient_user_ids, ',') FROM room_key_envelopes WHERE id = %d",
			stored.id,
		),
	)
	rejected, deleted = rejectKeys(w, forward.id, watch)
	assert(rejected && deleted, "expected the forward gone with its only wrap")

	// A new key: the wrap for the old one is found as long as the device says that it holds it.
	old := w.desk
	fresh := store(w, "the last wrap for the old key", chain, phone, phone, {desk})
	w.desk.keys = serverTestKeys()
	deviceTestPublish(w, desk.account, w.desk, createdAt = 2)
	expect("after a new key", fetchKeys(w, w.roomID, {w.alice, w.desk}), "")
	expect(
		"with the old key",
		fetchKeys(w, w.roomID, {w.alice, w.desk}, {old}),
		fmt.tprintf("%d/0", fresh.id),
	)
	store(w, "a wrap for the old key", chain, phone, phone, {desk}, .OutdatedKeys)

	// Whom a request goes to depends on whose chain it is.
	response := databaseExecuteRequest(
		w.conn,
		common.DatabaseRoomKeyRequestCheckRequest {
			requesterId = w.alice.id,
			roomId = w.roomID,
			epoch = w.log.state.version,
			senderId = w.alice.id,
			chainId = chain,
		},
	)
	defer IPC__database_query_response_deinit(response)
	check := response.result.(common.DatabaseRoomKeyRequestCheckResult)
	assert(
		check.allowed && check.chainDeviceKey == w.phone.key.device,
		fmt.tprintf("expected the phone's chain, got %v", check),
	)

	// A removed device stores nothing any more, whatever the epoch.
	w.log = log
	deviceTestRemove(w, &w.bob, tablet.device, stored = false)
	storeList(w, w.bob)
	w.log = fetchLog(w, w.alice, w.roomID)
	tablet.account = w.bob
	store(w, "a removed device's chain", other, tablet, tablet, {bobs}, .OtherDevice)
}

// A sealed message or edit is stored only on a chain of the device that signed it.
@(test)
testSealedMessagesOnDeviceChainsAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	w := keysWorld(t, "device_chains")
	desk, phone := At{w.alice, w.desk}, At{w.alice, w.phone}
	bobs := At{w.bob, w.bobs}
	phones, desks := common.ChainID(deviceTestNextID(w)), common.ChainID(deviceTestNextID(w))
	for owner, index in ([]At{phone, desk}) {
		chain := index == 0 ? phones : desks
		stored := storeKeys(w, keysEnvelope(w, chain, owner, owner, {desk, phone, bobs}))
		assert(stored.outcome == .Stored, "expected both chains stored")
	}
	post :: proc(w: KeysWorld, who: At, chain: common.ChainID, index := 0) -> (
		common.DatabasePostRoomChatMessageResult,
		int,
		common.ClientMessageID,
	) {
		request := databaseTestPlainRoomPost(w.roomID, who.account.id, "")
		request.signature = {}
		request.sealed = {2, 7, 1}
		request.epoch, request.chainId, request.chainIndex = w.log.state.version, chain, index
		request.deviceKey = who.device.key.device
		request.signer = common.MessageSigningKey_signer(
			deviceTestSigningKey(who.account, who.device),
		)
		before := countRows(w, "chat_messages")
		response := databaseExecuteRequest(w.conn, request)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabasePostRoomChatMessageResult)
		assert(response.success && ok, response.message)
		expectRows(w, "chat_messages", before, result.storedMessage.id > 0)
		verdict := common.DatabasePostRoomChatMessageResult {
			isMember   = result.isMember,
			staleEpoch = result.staleEpoch,
			signer     = result.signer,
			chain      = result.chain,
		}
		return verdict, result.storedMessage.id, request.clientMessageId
	}
	result, message, messageID := post(w, phone, phones)
	assert(message > 0, fmt.tprintf("expected the phone's message stored, got %v", result.chain))
	result, message, _ = post(w, desk, phones, 1)
	assert(
		message == 0 && result.chain == .OtherDevice,
		fmt.tprintf("expected the desk refused on the phone's chain, got %v", result.chain),
	)
	result, message, _ = post(w, desk, common.ChainID(deviceTestNextID(w)))
	assert(
		message == 0 && result.staleEpoch,
		fmt.tprintf("expected a chain nobody has refused, got %v", result.chain),
	)
	// Whoever is not in the room hears that, and not what is wrong with the chain.
	outsider: At
	outsider.account, outsider.device = deviceTestAccount(w, "chains-outsider")
	result, message, _ = post(w, outsider, phones, 1)
	assert(
		message == 0 && !result.isMember && !result.staleEpoch && result.chain == .Ok,
		fmt.tprintf("expected an outsider refused as no member, got %v", result),
	)
	// The same index on two chains is two messages.
	_, message, _ = post(w, desk, desks)
	assert(message > 0, "expected the desk's message stored")

	// A device that alice has, and the room's log not yet.
	damage(w, w.roomID, 100)
	fresh := At{w.alice, deviceTestAdd(w, &w.alice)}
	fresh.account = w.alice
	damage(w, w.roomID, -100)
	freshs := common.ChainID(deviceTestNextID(w))
	stored := storeKeys(w, keysEnvelope(w, freshs, fresh, fresh, {desk}))
	assert(
		stored.outcome == .UnknownDevice,
		fmt.tprintf("expected the new device's chain refused, got %v", stored.outcome),
	)
	result, message, _ = post(w, fresh, phones, 2)
	assert(
		message == 0 && result.chain == .UnknownDevice,
		fmt.tprintf("expected the new device's message refused, got %v", result.chain),
	)

	edit :: proc(
		w: KeysWorld,
		who: At,
		chain: common.ChainID,
		index: int,
		original: common.ClientMessageID,
	) -> common.MessageChangeOutcome {
		messageID := databaseAdminTestValue(
			w.conn,
			fmt.tprintf("SELECT min(id)::text FROM chat_messages WHERE room_id = %d", w.roomID),
		)
		request := common.DatabaseMessageChangeRequest {
			action                  = .EditRoom,
			actorUserId             = who.account.id,
			roomId                  = w.roomID,
			messageId               = testInt(messageID),
			originalClientMessageId = original,
			clientMessageId         = deviceTestNextID(w),
			sealed                  = {2, 9, 1},
			epoch                   = w.log.state.version,
			chainId                 = chain,
			chainIndex              = index,
			deviceKey               = who.device.key.device,
			signer                  = common.MessageSigningKey_signer(
				deviceTestSigningKey(who.account, who.device),
			),
		}
		before := countRows(w, "chat_message_edits")
		response := databaseExecuteRequest(w.conn, request)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseMessageChangeResult)
		assert(response.success && ok, response.message)
		expectRows(w, "chat_message_edits", before, result.outcome == .Applied)
		return result.outcome
	}
	edits := []struct {
		who:      At,
		chain:    common.ChainID,
		expected: common.MessageChangeOutcome,
	} {
		{desk, phones, .OtherDevice},
		{fresh, phones, .UnknownDevice},
		{desk, common.ChainID(deviceTestNextID(w)), .StaleEpoch},
		{desk, desks, .Applied}, // the desk may edit what the phone wrote
	}
	for c, index in edits {
		got := edit(w, c.who, c.chain, 5, messageID)
		assert(
			got == c.expected,
			fmt.tprintf("edit %d: expected %v, got %v", index, c.expected, got),
		)
	}
}

testInt :: proc(text: string) -> int {
	value, ok := strconv.parse_int(text)
	assert(ok, fmt.tprintf("expected a number, got %q", text))
	return value
}

// A database from before: its logs, chains and wraps stay as they are, and still belong to the
// account key's device.
@(test)
testRoomDevicesMigrationKeepsAFilledDatabaseAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := databaseMigrationTestOpen(t, "room_devices_v34")
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:34])
	databaseDefaultRoomTestExec(
		conn,
		"fill the version 34 schema",
		"INSERT INTO users (id, nickname, public_key) VALUES (71, 'old-alice', sha256('alice')), " +
		"(72, 'old-bob', sha256('bob')); " +
		"INSERT INTO rooms (id, name, access, history_visibility, encrypted, log_version) " +
		"VALUES (9, 'old', 3, 2, true, 1); " +
		"INSERT INTO room_members (room_id, user_id) VALUES (9, 71), (9, 72); " +
		"INSERT INTO room_log_entries (room_id, version, entry) VALUES (9, 1, '\\x01'); " +
		"INSERT INTO room_key_envelopes (id, room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, wrap_hashes) VALUES " +
		"(1, 9, 1, 71, decode(repeat('01', 16), 'hex'), '{71,72}', '\\x01aa', NULL), " +
		"(2, 9, 1, 71, decode(repeat('02', 16), 'hex'), '{71,72}', '\\x02aa', NULL), " +
		"(3, 9, 1, 71, decode(repeat('03', 16), 'hex'), '{71,72}', '\\x03aa', " +
		"sha256('') || sha256('')); " +
		"INSERT INTO room_key_envelope_wraps (envelope_id, user_id, wrap, position) VALUES " +
		"(2, 71, decode(repeat('0a', 1144), 'hex'), NULL), " +
		"(2, 72, decode(repeat('0b', 1144), 'hex'), NULL), " +
		"(3, 71, decode(repeat('0c', 1152), 'hex'), 0), " +
		"(3, 72, decode(repeat('0d', 1152), 'hex'), 1)",
	)
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	devicesTestExpect(
		conn,
		"the wraps and the names of their keys",
		"2/71: 2/72: 3/71:0c0c0c0c0c0c0c0c 3/72:0d0d0d0d0d0d0d0d",
		"SELECT string_agg(envelope_id || '/' || user_id || ':' || encode(key_id, 'hex'), ' ' " +
		"ORDER BY envelope_id, user_id) FROM room_key_envelope_wraps",
	)
	devicesTestExpect(
		conn,
		"what is known about the chains",
		"3 envelopes, 0 of a device",
		"SELECT count(*) || ' envelopes, ' || count(device_key) || ' of a device' " +
		"FROM room_key_envelopes",
	)
	fetch :: proc(conn: pg.Conn, userID: int, device: common.DevicePublicKeyBytes) -> string {
		reader := common.MessageReaderDevice {
			deviceKey = device,
		}
		reader.heldKeys.allocator = context.temp_allocator
		append(&reader.heldKeys, common.EncryptionKeyID{0 ..< 8 = 0x0D})
		response := databaseExecuteRequest(
			conn,
			common.DatabaseFetchRoomKeysRequest{userId = userID, roomId = 9, reader = reader},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseFetchRoomKeysResult)
		assert(response.success && ok, response.message)
		builder := strings.builder_make(context.temp_allocator)
		for envelope in result.envelopes {
			assert(
				envelope.logHash == {} &&
				envelope.signer == {} &&
				envelope.deviceKey ==
				common.DevicePublicKeyBytes(sha256Of("alice")),
				"expected the account key as the device, and nothing signed about it",
			)
			fmt.sbprintf(&builder, "%d:%d ", envelope.id, len(envelope.wrap))
		}
		return strings.to_string(builder)
	}
	bob := common.DevicePublicKeyBytes(sha256Of("bob"))
	expect("bob", fetch(conn, 72, bob), "1:0 2:1144 3:1152 ")
	// Another device of bob's gets them too: he may have the key there from a copy of the profile.
	second := common.DevicePublicKeyBytes(sha256Of("second"))
	devicesTestExec(
		conn,
		"INSERT INTO user_devices (user_id, device_key, device_tag) VALUES (72, " +
		"sha256('second'), substring(sha256(sha256('second')) FROM 1 FOR 8))",
	)
	expect("bob's second device", fetch(conn, 72, second), "1:0 2:1144 3:1152 ")
	// It cannot take them from the first one.
	reject :: proc(conn: pg.Conn, device: common.DevicePublicKeyBytes, envelopeID: int) -> bool {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRejectRoomKeyEnvelopeRequest {
				userId = 72,
				envelopeId = envelopeID,
				reader = {deviceKey = device},
			},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseRejectRoomKeyEnvelopeResult)
		assert(response.success && ok, response.message)
		return result.rejected
	}
	for id in ([]int{1, 2}) {
		assert(!reject(conn, second, id), "expected the second device's reject to take nothing")
		assert(reject(conn, bob, id), "expected the first device to reject its wrap")
	}
	expect("bob after his rejects", fetch(conn, 72, bob), "3:1152 ")
}

// Asks for the server's help against target, whom a lost computer of asking let in, and copies the
// answer.
askForHelp :: proc(
	world: World,
	roomID: int,
	asking, target: Account,
	lost: common.LostDevice,
) -> common.DatabaseRemoveAddedByLostResult {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseRemoveAddedByLostRequest {
			actorUserId = asking.id,
			roomId = roomID,
			targetUserId = target.id,
			lost = lost,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRemoveAddedByLostResult)
	assert(response.success && ok, response.message)
	result.memberUserIDs = slice.clone_to_dynamic(
		result.memberUserIDs[:],
		context.temp_allocator,
	)
	result.update = copyUpdate(result.update)
	return result
}

lostSince :: proc(account: Account, device: Device, daysAgo: int) -> common.LostDevice {
	now := time.time_to_unix(time.now())
	since := daysAgo < 0 ? 0 : u64(now - i64(daysAgo) * 86_400)
	lost, ok := common.signLostDevice(
		account.key.private,
		device.key.device,
		since,
		u64(now) * 1_000,
	)
	assert(ok, "expected the word about the lost computer")
	return lost
}

// The server takes somebody out for a member who is no manager only if the member's lost computer
// let them in after the named day (protocol 60, design 8.1, D40). It must not become a way to throw
// out other people.
@(test)
testServerHelpsAgainstLostDeviceAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "lost_device")
	alice, desk := deviceTestAccount(world, "lost-alice")
	bob, bobDesk := deviceTestAccount(world, "lost-bob")
	laptop := deviceTestAdd(world, &bob)
	mallory, _ := deviceTestAccount(world, "lost-mallory")
	dave, _ := deviceTestAccount(world, "lost-dave")
	eve, _ := deviceTestAccount(world, "lost-eve")
	outside, outsideDesk := deviceTestAccount(world, "lost-outside")

	roomID := createRoom(world, alice, "lost")
	log := Log {
		state = common.RoomLogDeviceState_init(roomID, context.temp_allocator),
	}
	by :: proc(world: World, log: ^Log, actor: At, spec: Entry) {
		update := change(world, log.state.roomID, log^, actor, spec)
		applyLog(world, log, update.entries[:], update.lists[:])
	}
	by(world, &log, {alice, desk}, {action = .Create, target = alice, managers = {alice}})
	by(world, &log, {alice, desk}, {action = .Add, target = bob})
	by(world, &log, {bob, laptop}, {action = .Add, target = mallory})
	by(world, &log, {bob, bobDesk}, {action = .Add, target = dave})
	by(world, &log, {bob, laptop}, {action = .Add, target = eve})

	refuse :: proc(
		world: World,
		log: Log,
		asking, target: Account,
		lost: common.LostDevice,
		expected: common.AddedByLostResult,
		what: string,
	) {
		got := askForHelp(world, log.state.roomID, asking, target, lost)
		assert(
			got.result == expected,
			fmt.tprintf("%s: expected %v, got %v", what, expected, got.result),
		)
		assert(
			len(got.update.entries) == 0 && len(got.memberUserIDs) == 0,
			fmt.tprintf("%s: expected nothing written", what),
		)
		after := fetchLog(world, target, log.state.roomID)
		assert(
			after.state.version == log.state.version,
			fmt.tprintf("%s: expected the log as it was", what),
		)
	}
	lost := lostSince(bob, laptop, 10)
	refuse(world, log, bob, mallory, lost, .DeviceNotRemoved, "before the removal")
	deviceTestRemove(world, &bob, laptop, stored = false)
	storeList(world, bob)
	log = fetchLog(world, bob, roomID)

	// Who asks, and with what word.
	unknown := askForHelp(world, roomID + 1_000, bob, mallory, lost).result
	assert(unknown == .NotAllowed, fmt.tprintf("expected no such room, got %v", unknown))
	got := askForHelp(world, roomID, outside, mallory, lostSince(outside, outsideDesk, 10)).result
	assert(got == .NotAllowed, fmt.tprintf("expected no help for a stranger, got %v", got))
	forged := lostSince(outside, laptop, 10)
	refuse(world, log, bob, mallory, forged, .Invalid, "somebody else's word")
	changed := lost
	changed.since -= 5 * 86_400
	refuse(world, log, bob, mallory, changed, .Invalid, "another day than the signed one")
	refuse(world, log, bob, mallory, lostSince(bob, laptop, -1), .DayUnknown, "no day")
	refuse(world, log, alice, bob, lostSince(alice, desk, 10), .RequesterManages, "a manager")

	// Whom it lets go: not one that another computer let in, nor somebody else.
	refuse(world, log, bob, dave, lost, .OtherAdded, "let in by the desk")
	refuse(world, log, bob, alice, lost, .TargetManages, "the manager")
	refuse(world, log, bob, bob, lost, .OtherAdded, "oneself")
	refuse(world, log, dave, mallory, lostSince(dave, laptop, 10), .OtherAdded, "another member")

	// When, by the server's own clock. The entries' own times (2024) say nothing.
	addedAgo :: proc(world: World, roomID, version: int, ago: string) {
		devicesTestExec(
			world.conn,
			"UPDATE room_log_entries SET created_at = now() - interval '%s' " +
			"WHERE room_id = %d AND version = %d",
			ago,
			roomID,
			version,
		)
	}
	addedAgo(world, roomID, 3, "11 days")
	refuse(world, log, bob, mallory, lost, .AddedBefore, "before the named day")
	longAgo := lostSince(bob, laptop, 200)
	addedAgo(world, roomID, 3, "91 days")
	refuse(world, log, bob, mallory, longAgo, .AddedTooLongAgo, "91 days")
	// The removal counts, not the question: a list that says it was there 5 days ago.
	devicesTestExec(
		world.conn,
		"UPDATE user_device_lists SET stored_at = now() - interval '5 days' " +
		"WHERE user_id = %d AND list_hash = decode('%s', 'hex')",
		bob.id,
		hexOfHash(bob.list),
	)
	addedAgo(world, roomID, 3, "94 days")
	// A later list that shows the removal too moves nothing.
	deviceTestAdd(world, &bob, stored = false)
	storeList(world, bob)
	log = fetchLog(world, bob, roomID)
	removal := askForHelp(world, roomID, bob, mallory, longAgo)
	assert(removal.result == .Removed, fmt.tprintf("expected help, got %v", removal.result))
	expect(
		"the server's entry",
		describe(removal.update),
		fmt.tprintf("%d Remove %d", log.state.version + 1, mallory.id),
	)
	members := []int{alice.id, bob.id, dave.id, eve.id}
	assert(
		slice.equal(removal.memberUserIDs[:], members) &&
		slice.equal(removal.update.memberUserIDs[:], members) &&
		slice.equal(removal.update.managerUserIDs[:], []int{alice.id}),
		fmt.tprintf("expected everybody else told, got %v", removal.memberUserIDs),
	)
	log = fetchLog(world, bob, roomID)
	assert(mallory.id not_in log.state.members, "expected mallory gone")
	entry, err := common.decodeRoomLogDeviceEntry(removal.update.entries[0], nil, nil)
	assert(err == .None && entry.actorUserID == 0, "expected the server's own entry")
	again := askForHelp(world, roomID, bob, mallory, longAgo).result
	assert(again == .NotMember, fmt.tprintf("expected it done, got %v", again))

	// Whoever is let in again by somebody else stays: the newest Add counts.
	by(world, &log, {alice, desk}, {action = .Add, target = mallory})
	refuse(world, log, bob, mallory, longAgo, .OtherAdded, "let in again by the manager")
	// A manager stays too, and is another manager's business.
	by(world, &log, {alice, desk}, {action = .AddManager, target = eve})
	refuse(world, log, bob, eve, lost, .TargetManages, "made a manager since")
	by(world, &log, {alice, desk}, {action = .RemoveManager, target = eve})
	assert(
		askForHelp(world, roomID, bob, eve, lost).result == .Removed,
		"expected help against eve, who came with the laptop",
	)

	damage(world, roomID, 1_000)
	damaged := askForHelp(world, roomID, bob, dave, lost).result
	assert(damaged == .Failed, fmt.tprintf("expected a damaged log said, got %v", damaged))
	damaged = askForHelp(world, roomID, outside, dave, lostSince(outside, laptop, 10)).result
	assert(damaged == .NotAllowed, fmt.tprintf("expected no word to a stranger, got %v", damaged))
}

hexOfHash :: proc(list: []u8) -> string {
	hash := common.hashDeviceList(list)
	context.allocator = context.temp_allocator
	return common.encodeBytesToHex(hash[:])
}

// A room from before accounts had several computers: its entries name no device, and the lost one
// is the account key itself, the account's first computer.
@(test)
testServerHelpsInOldRoomAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "lost_device_old")
	alice, desk := deviceTestAccount(world, "old-alice")
	bob, first := deviceTestAccount(world, "old-bob")
	mallory, _ := deviceTestAccount(world, "old-mallory")
	roomID := createRoom(world, alice, "old")
	log := Log {
		state = common.RoomLogDeviceState_init(roomID, context.temp_allocator),
	}
	old :: proc(world: World, log: ^Log, actor: At, spec: Entry) {
		managers := make([]common.RoomLogManager, len(spec.managers), context.temp_allocator)
		for manager, index in spec.managers {
			managers[index] = {manager.id, manager.key.public}
		}
		entry := common.RoomLogEntry {
			roomID = log.state.roomID,
			version = log.state.version + 1,
			prevHash = log.state.headHash,
			action = spec.action,
			targetUserID = spec.target.id,
			targetIdentityKey = spec.target.key.public,
			actorUserID = actor.account.id,
			actorIdentityKey = actor.account.key.public,
			createdAt = 1_731_600_000,
		}
		if spec.action == .Create {
			entry.settings = {
				access            = .MemberInvite,
				historyVisibility = .FromJoin,
				creatorJoins      = true,
				managers          = managers,
			}
		}
		err := common.signRoomLogEntry(&entry, world.serverKey, actor.device.key.private)
		assert(err == .None, fmt.tprintf("expected the entry to sign, got %v", err))
		buffer: [common.ROOM_LOG_ENTRY_MAX_BYTES]u8
		n, encodeErr := common.encodeRoomLogEntry(entry, buffer[:])
		assert(encodeErr == .None, "expected the entry to encode")
		// The server takes no such entry any more, but has those that it took before.
		entries := [][]u8{buffer[:n]}
		context.allocator = context.temp_allocator
		devicesTestExec(
			world.conn,
			"INSERT INTO room_log_entries (room_id, version, entry) VALUES (%d, %d, " +
			"decode('%s', 'hex'))",
			entry.roomID,
			entry.version,
			common.encodeBytesToHex(buffer[:n]),
		)
		devicesTestExec(
			world.conn,
			"UPDATE rooms SET log_version = %d WHERE id = %d",
			entry.version,
			entry.roomID,
		)
		devicesTestExec(
			world.conn,
			"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d) ON CONFLICT DO NOTHING",
			entry.roomID,
			entry.targetUserID,
		)
		applyLog(world, log, entries, nil)
	}
	old(world, &log, {alice, desk}, {action = .Create, target = alice, managers = {alice}})
	old(world, &log, {alice, desk}, {action = .Add, target = bob})
	old(world, &log, {bob, first}, {action = .Add, target = mallory})

	deviceTestAdd(world, &bob, stored = false)
	deviceTestRemove(world, &bob, first, stored = false)
	storeList(world, bob)
	result := askForHelp(world, roomID, bob, mallory, lostSince(bob, first, 1))
	assert(result.result == .Removed, fmt.tprintf("expected help, got %v", result.result))
	log = fetchLog(world, bob, roomID)
	assert(mallory.id not_in log.state.members, "expected mallory gone")
}

sha256Of :: proc(text: string) -> (digest: [32]u8) {
	hash.hash_string_to_buffer(.SHA256, text, digest[:])
	return
}

// How long the server's one database connection is busy with a device list of an account that is in
// BENCH_ROOMS encrypted rooms of BENCH_MEMBERS members (design section 15.1: under 100 ms).
// Skipped unless HAYCHAT_CRYPTO_BENCH=1, like common.testCryptoBench; needs a PostgreSQL as well:
//
//   HAYCHAT_CRYPTO_BENCH=1 HAYCHAT_DATABASE_SQL_TEST=1 odin test server -o:speed \
//       -define:ODIN_TEST_NAMES=server.testRoomDevicesBenchAgainstPostgreSQL
BENCH_ROOMS :: 50
BENCH_MEMBERS :: 30
BENCH_LISTS :: 4

@(test)
testRoomDevicesBenchAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" ||
	   os.get_env("HAYCHAT_CRYPTO_BENCH", context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "room_devices_bench")
	alice, desk := deviceTestAccount(world, "bench-alice")
	members: [BENCH_MEMBERS - 1]Account
	for &member, index in members {
		member, _ = deviceTestAccount(world, fmt.tprintf("bench-%d", index))
	}
	for room in 0 ..< BENCH_ROOMS {
		roomID := createRoom(world, alice, fmt.tprintf("bench-%d", room))
		log := Log {
			state = common.RoomLogDeviceState_init(roomID, context.temp_allocator),
		}
		create := Entry {
			action   = .Create,
			target   = alice,
			managers = {alice},
		}
		update := change(world, roomID, log, {alice, desk}, create)
		applyLog(world, &log, update.entries[:], update.lists[:])
		for member in members {
			add := Entry {
				action = .Add,
				target = member,
			}
			update = change(world, roomID, log, {alice, desk}, add)
			applyLog(world, &log, update.entries[:], update.lists[:])
		}
	}
	for index in 0 ..< BENCH_LISTS {
		deviceTestAdd(world, &alice, stored = false)
		start := time.tick_now()
		updates := storeList(world, alice)
		took := time.duration_milliseconds(time.tick_since(start))
		assert(len(updates) == BENCH_ROOMS, "expected an entry in every room")
		fmt.printfln("| list %d in %d rooms | %.1f ms |", index + 1, BENCH_ROOMS, took)
	}
	start := time.tick_now()
	updates, _ := repair(world)
	took := time.duration_milliseconds(time.tick_since(start))
	assert(len(updates) == 0, "expected nothing left to write")
	fmt.printfln("| repair with nothing to do | %.1f ms |", took)
}
