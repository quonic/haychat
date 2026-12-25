package common

import "core:fmt"
import "core:testing"

// Vectors from dev/tools/e2ee-vectors.py (room_log_devices_vectors): a log with every action.
@(private = "file")
KAT_ROOM_LOG_V2_CREATE ::
	"022a0000000000000001000000000000000000000000000000000000000000000000000000000000" +
	"0000000000000000000107000000000000005b371a06b0c9f8eff82e469f49f4b411a66b81d55c34" +
	"69ac3b305f415271924507000000000000005b371a06b0c9f8eff82e469f49f4b411a66b81d55c34" +
	"69ac3b305f41527192450071166900000000d3be9547333ed2c9a39590d000166b65da46dcb3bb49" +
	"f0105e19d2bed40250960174d44362f66f3c7d006c677824949f2374d44362f66f3c7d006c677824" +
	"949f233fb50b8340aa7971621b7c93786c60a301030201020007000000000000005b371a06b0c9f8" +
	"eff82e469f49f4b411a66b81d55c3469ac3b305f415271924574d44362f66f3c7d006c677824949f" +
	"233fb50b8340aa7971621b7c93786c60a30b00000000000000f3701ca445177867d3c23f38bee0cd" +
	"bc521f156fefee4e63df3d4416cbc265580000000000000000000000000000000000000000000000" +
	"000000000000000000cedc50c0626a45176d36f09aad757020143961725c93d3dc6de9cb946e3624" +
	"1c65e316c4df726863fddbee84db08d4e74d78fbe40d2c1758dd3616c17e7e9607"
@(private = "file")
KAT_ROOM_LOG_V2_SET_DEVICES ::
	"022a000000000000000300000000000000da286ff8620acaf2e2dde6c8f11ff61d8c355103c80e7d" +
	"d879e88b091d091dcc0807000000000000005b371a06b0c9f8eff82e469f49f4b411a66b81d55c34" +
	"69ac3b305f4152719245000000000000000000000000000000000000000000000000000000000000" +
	"00000000000000000000027116690000000000000000000000000000000000000000000000000000" +
	"0000000000000000000000057e279c0408ab3da18cf858aec182c45c6d32b91cd9282c21d33fb407" +
	"aeb4e800000000000000000000000000000000000000000000000000000000000000000000000000" +
	"00000000000000000000000000000000000000000000000000000000"
@(private = "file")
KAT_ROOM_LOG_V2_HASHES := [?]string {
	"316fa0331053c92ced8f8e70788ee027a7af15949aa23af53bed96b1b73a5ee8",
	"da286ff8620acaf2e2dde6c8f11ff61d8c355103c80e7dd879e88b091d091dcc",
	"91352b9874999778ec8110803d63a5b3bbc18fcf87239caf0195a3f24cee08db",
	"f81395351fddc57c2421430c3a2732efd3c98c6829cb5f21928dc77fa92ab963",
	"79d9e24e1c428e98ef43c5e27f4538994974ff2a08fdf502249a12cf7b836389",
	"85b372eaeb7828c67804390746cca0e6a677751572796db11adb92feb03b8d09",
	"f5e4139c081f0162b4024744131cb3e86b38213ea3db457b3abe7334b9dc1375",
	"dbcf474e3ea35424d537013ab4bdf0116d16468e11b31aadd5d0bfeb88141cb3",
}

// A log under construction. Everything in it is allocated with the temporary allocator, apart
// from state.
@(private = "file")
TestLog :: struct {
	state:   RoomLogDeviceState,
	entries: [dynamic][]u8,
	pins:    map[int]IdentityPublicKeyBytes,
	lists:   map[DeviceListHash][]u8, // what the lookup finds
}

@(private = "file")
Person :: struct {
	id:      int,
	account: DeviceTestKey,
	device:  DeviceTestKey, // signs
	list:    []u8, // named as the newest one; nil without
}

@(private = "file")
SERVER :: Person{}

@(private = "file")
testLogMake :: proc() -> TestLog {
	return TestLog {
		state = RoomLogDeviceState_init(DEVICE_TEST_ROOM_ID),
		entries = make([dynamic][]u8, context.temp_allocator),
		pins = make(map[int]IdentityPublicKeyBytes, context.temp_allocator),
		lists = make(map[DeviceListHash][]u8, context.temp_allocator),
	}
}

@(private = "file")
testLogContext :: proc(log: ^TestLog) -> RoomLogDeviceContext {
	lookupPin :: proc(userData: rawptr, userID: int) -> (IdentityPublicKeyBytes, bool) {
		pin, found := (^TestLog)(userData).pins[userID]
		return pin, found
	}
	lookupList :: proc(userData: rawptr, hash: DeviceListHash) -> ([]u8, bool) {
		list, found := (^TestLog)(userData).lists[hash]
		return list, found
	}
	return RoomLogDeviceContext {
		serverIdentityPublicKey = deviceTestKey("server").public,
		lookupPin = lookupPin,
		pinUserData = log,
		lookupList = lookupList,
		listUserData = log,
	}
}

// Someone whose only device is their account key.
@(private = "file")
personOf :: proc(name: string, id: int) -> Person {
	key := deviceTestKey(name)
	return {id = id, account = key, device = key}
}

// Someone who uses the device deviceName and knows list.
@(private = "file")
personWith :: proc(log: ^TestLog, name: string, id: int, deviceName: string, list: []u8) -> Person {
	log.lists[hashDeviceList(list)] = list
	return {id = id, account = deviceTestKey(name), device = deviceTestKey(deviceName), list = list}
}

// The next entry of log as an honest client or server would write it, not signed yet.
@(private = "file")
nextEntry :: proc(
	log: ^TestLog,
	action: RoomLogAction,
	target, actor: Person,
) -> RoomLogDeviceEntry {
	entry := RoomLogDeviceEntry {
		base = {
			roomID = DEVICE_TEST_ROOM_ID,
			version = log.state.version + 1,
			prevHash = log.state.headHash,
			action = action,
			targetUserID = target.id,
			targetIdentityKey = target.account.public,
			actorUserID = actor.id,
			actorIdentityKey = actor.account.public,
			createdAt = DEVICE_TEST_CREATED_AT + u64(log.state.version),
		},
	}
	if actor.id != 0 && actor.list != nil {
		entry.actorLists = deviceTestNames(actor.list)
	}
	#partial switch action {
	case .Create, .Add, .AddManager, RoomLogAction.SetDevices:
		if target.list != nil {
			entry.targetList = hashDeviceList(target.list)
		}
	case .SetAccess:
		entry.settings = {
			access            = .MemberInvite,
			historyVisibility = log.state.historyVisibility,
		}
	}
	return entry
}

// Gives a Create its managers.
@(private = "file")
setManagers :: proc(entry: ^RoomLogDeviceEntry, access: RoomLogAccess, people: ..Person) {
	managers := make([]RoomLogManager, len(people), context.temp_allocator)
	lists := make([]DeviceListHash, len(people), context.temp_allocator)
	for person, index in people {
		managers[index] = {person.id, person.account.public}
		if person.list != nil {
			lists[index] = hashDeviceList(person.list)
		}
	}
	entry.settings = {
		access            = access,
		historyVisibility = .Full,
		creatorJoins      = true,
		managers          = managers,
	}
	entry.managerLists = lists
}

@(private = "file")
encoded :: proc(entry: RoomLogDeviceEntry) -> []u8 {
	data := make([]u8, ROOM_LOG_DEVICE_ENTRY_MAX_BYTES, context.temp_allocator)
	n, err := encodeRoomLogDeviceEntry(entry, data)
	assert(err == .None, fmt.tprintf("expected the entry to encode, got %v", err))
	return data[:n]
}

// Signs with the actor's device unless the actor is the server, and encodes. It does not use
// signRoomLogDeviceEntry, so that it also signs what nobody may sign.
@(private = "file")
signedBy :: proc(entry: RoomLogDeviceEntry, actor: Person) -> []u8 {
	entry := entry
	if actor.id == 0 {
		return encoded(entry)
	}
	entry.actorDeviceKey = actor.device.device
	data := encoded(entry)
	accountKey := entry.actorIdentityKey
	serverKey := deviceTestKey("server").public
	buffer := make([]u8, 256 + len(data), context.temp_allocator)
	writer := e2eeWriter(buffer)
	e2eeWriteString(&writer, "haychat-device-sig-v1")
	e2eeWriteBytes(&writer, accountKey[:])
	e2eeWriteU8(&writer, u8(entry.actorLists.count))
	for &name in entry.actorLists.names[:entry.actorLists.count] {
		e2eeWriteBytes(&writer, name[:])
	}
	e2eeWriteString(&writer, "haychat-room-log-v2")
	e2eeWriteBytes(&writer, serverKey[:])
	e2eeWriteBytes(&writer, data[:len(data) - 64])
	signature, ok := signBytes(actor.device.private, buffer[:writer.offset])
	assert(ok, "expected a signature")
	copy(data[len(data) - 64:], signature[:])
	return data
}

@(private = "file")
apply :: proc(log: ^TestLog, data: []u8) -> RoomLogError {
	before := RoomLogState_head(log.state)
	_, validateErr := RoomLogDeviceState_validate(&log.state, data, testLogContext(log))
	assert(RoomLogState_head(log.state) == before, "expected validating to change nothing")
	_, err := RoomLogDeviceState_apply(&log.state, data, testLogContext(log))
	assert(err == validateErr, fmt.tprintf("applying: %v, validating: %v", err, validateErr))
	if err != .None {
		assert(RoomLogState_head(log.state) == before, "expected a refusal to change nothing")
		return err
	}
	append(&log.entries, data)
	return .None
}

@(private = "file")
try :: proc(log: ^TestLog, action: RoomLogAction, target, actor: Person) -> RoomLogError {
	return apply(log, signedBy(nextEntry(log, action, target, actor), actor))
}

@(private = "file")
expect :: proc(what: string, err, expected: RoomLogError) {
	assert(err == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, err))
}

@(private = "file")
isActive :: proc(log: ^TestLog, person: Person, device: DeviceTestKey) -> bool {
	_, active := deviceStatus(person.account.public, log.state.devices[person.id][:], device.device)
	return active
}

@(private = "file")
Cast :: struct {
	alice:       Person, // her phone, with the laptop still there
	aliceLaptop: Person,
	aliceOwn:    Person, // her account key's device
	aliceNow:    Person, // her phone, after the laptop was removed
	bob:         Person, // his phone
	carol:       Person, // no list
	dave:        Person,
}

@(private = "file")
castMake :: proc(log: ^TestLog) -> Cast {
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	laptop := deviceTestKey("alice-laptop")
	bob, bobPhone := deviceTestKey("bob"), deviceTestKey("bob-phone")
	created, day := DEVICE_TEST_CREATED_AT, DEVICE_TEST_DAY
	oldList := deviceTestList(
		alice,
		created + 2 * day,
		{alice.device, created, 0},
		{phone.device, created + day, 0},
		{laptop.device, created + 2 * day, 0},
	)
	newList := deviceTestList(
		alice,
		created + 3 * day,
		{alice.device, created, 0},
		{phone.device, created + day, 0},
		{laptop.device, created + 2 * day, created + 3 * day},
	)
	bobList := deviceTestList(
		bob,
		created + day,
		{bob.device, created, 0},
		{bobPhone.device, created + day, 0},
	)
	return Cast {
		alice = personWith(log, "alice", DEVICE_TEST_ALICE_ID, "alice-phone", oldList),
		aliceLaptop = personWith(log, "alice", DEVICE_TEST_ALICE_ID, "alice-laptop", oldList),
		aliceOwn = personWith(log, "alice", DEVICE_TEST_ALICE_ID, "alice", oldList),
		aliceNow = personWith(log, "alice", DEVICE_TEST_ALICE_ID, "alice-phone", newList),
		bob = personWith(log, "bob", DEVICE_TEST_BOB_ID, "bob-phone", bobList),
		carol = personOf("carol", DEVICE_TEST_CAROL_ID),
		dave = personOf("dave", 13),
	}
}

@(private = "file")
createRoom :: proc(log: ^TestLog, creator: Person, access: RoomLogAccess, managers: ..Person) {
	entry := nextEntry(log, .Create, creator, creator)
	setManagers(&entry, access, ..managers)
	expect("the Create", apply(log, signedBy(entry, creator)), .None)
}

@(test)
testRoomLogDevicesVector :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, now, bob, carol := cast_.alice, cast_.aliceNow, cast_.bob, cast_.carol

	steps := [?]struct {
		action: RoomLogAction,
		target: Person,
		actor:  Person,
	} {
		{.Create, alice, alice},
		{.Add, bob, alice},
		{RoomLogAction.SetDevices, now, SERVER},
		{.AddManager, bob, carol},
		{.RemoveManager, carol, now},
		{.SetAccess, {}, now},
		{.Remove, bob, SERVER},
		{.Leave, now, now},
	}
	for step, index in steps {
		entry := nextEntry(&log, step.action, step.target, step.actor)
		if step.action == .Create {
			setManagers(&entry, .AdminInvite, alice, carol)
		}
		if step.actor.id != 0 {
			err := signRoomLogDeviceEntry(
				&entry,
				deviceTestKey("server").public,
				step.actor.device.private,
			)
			assert(err == .None, fmt.tprintf("step %d: signing: %v", index, err))
		}
		data := encoded(entry)
		if index == 0 {
			deviceTestExpectHex("Create", data, KAT_ROOM_LOG_V2_CREATE)
		} else if index == 2 {
			deviceTestExpectHex("SetDevices", data, KAT_ROOM_LOG_V2_SET_DEVICES)
		}
		hash := hashRoomLogEntry(data)
		deviceTestExpectHex(fmt.tprintf("step %d", index), hash[:], KAT_ROOM_LOG_V2_HASHES[index])
		expect(fmt.tprintf("step %d", index), apply(&log, data), .None)
		assert(log.state.headHash == hash && log.state.version == index + 1, "expected the head")
	}
	state := &log.state
	assert(len(state.members) == 0, "expected nobody left")
	assert(len(state.managers) == 2 && DEVICE_TEST_BOB_ID in state.managers, "expected bob to stay")
	assert(state.access == .MemberInvite, "expected the new access")
	assert(isActive(&log, alice, alice.device), "expected the phone")
	assert(!isActive(&log, alice, cast_.aliceLaptop.device), "expected no laptop")

	// The whole log again.
	replayed, err, _ := replayRoomLogDevices(
		DEVICE_TEST_ROOM_ID,
		log.entries[:],
		testLogContext(&log),
		RoomLogState_head(state^),
	)
	expect("the replay", err, .None)
	assert(RoomLogState_head(replayed) == RoomLogState_head(state^), "expected the same head")
	assert(len(replayed.devices[DEVICE_TEST_ALICE_ID]) == 3, "expected alice's devices")
	RoomLogDeviceState_deinit(&replayed)
	fork := RoomLogHead{version = 3, hash = state.headHash}
	index: int
	_, err, index = replayRoomLogDevices(
		DEVICE_TEST_ROOM_ID,
		log.entries[:],
		testLogContext(&log),
		fork,
	)
	expect("another head at version 3", err, .Fork)
	assert(index == 2, "expected the third entry to be named")
	fork.version = 9
	_, err, _ = replayRoomLogDevices(
		DEVICE_TEST_ROOM_ID,
		log.entries[:],
		testLogContext(&log),
		fork,
	)
	expect("a log that got shorter", err, .Rollback)
	_, err, _ = replayRoomLogDevices(DEVICE_TEST_ROOM_ID, nil, testLogContext(&log))
	expect("no log", err, .EmptyLog)
}

@(test)
testRoomLogDevicesChangedBytes :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, now, bob, carol := cast_.alice, cast_.aliceNow, cast_.bob, cast_.carol

	create := nextEntry(&log, .Create, alice, alice)
	setManagers(&create, .AdminInvite, alice, carol)
	changeEveryByte(&log, "Create", signedBy(create, alice), true)
	changeEveryByte(&log, "Add", signedBy(nextEntry(&log, .Add, bob, alice), alice), true)
	entry := nextEntry(&log, RoomLogAction.SetDevices, now, SERVER)
	changeEveryByte(&log, "SetDevices", encoded(entry), false)

	changeEveryByte :: proc(log: ^TestLog, what: string, data: []u8, signed: bool) {
		for index in 0 ..< len(data) {
			data[index] ~= 1 << uint(index % 8)
			_, err := RoomLogDeviceState_validate(&log.state, data, testLogContext(log))
			data[index] ~= 1 << uint(index % 8)
			// Nobody signs the server's entries, so their time can be anything. The hash in the
			// next entry covers it.
			if !signed && index >= 130 && index < 138 {
				expect("the time of the server's entry", err, .None)
				continue
			}
			assert(err != .None, fmt.tprintf("%s, byte %d changed: expected an error", what, index))
		}
		expect(what, apply(log, data), .None)
	}
}

// The devices that count for an entry are those that the log named before it.
@(test)
testRoomLogDevicesWhoMaySign :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, now, laptop := cast_.alice, cast_.aliceNow, cast_.aliceLaptop
	bob, carol, dave := cast_.bob, cast_.carol, cast_.dave
	SET_DEVICES :: RoomLogAction.SetDevices

	createRoom(&log, alice, .MemberInvite, alice, carol)
	expect("every device of alice's", try(&log, .Add, bob, laptop), .None)
	expect("her account key, too", try(&log, .Remove, bob, cast_.aliceOwn), .None)
	expect("bob again", try(&log, .Add, bob, alice), .None)
	expect("bob's phone", try(&log, .Add, dave, bob), .None)

	// Dave has no list: only the account key signs, also if dave says there is a list.
	stranger := dave
	stranger.device = deviceTestKey("dave-phone")
	entry := nextEntry(&log, .Leave, dave, stranger)
	expect("no list named", apply(&log, signedBy(entry, stranger)), .NoListAllowed)
	davesList := deviceTestList(
		dave.account,
		5,
		{dave.account.device, 1, 0},
		{stranger.device.device, 5, 0},
	)
	stranger = personWith(&log, "dave", dave.id, "dave-phone", davesList)
	entry = nextEntry(&log, .Leave, stranger, stranger)
	expect("a list that the log lacks", apply(&log, signedBy(entry, stranger)), .UnknownDevice)
	expect("the server adds it", try(&log, SET_DEVICES, stranger, SERVER), .None)
	expect("the account key without a list", try(&log, .Leave, dave, dave), .None)
	// The devices stay known after a Leave, and the Add names a list again or none.
	expect("dave comes back", try(&log, .Add, dave, alice), .None)
	expect("the phone still counts", try(&log, .Leave, stranger, stranger), .None)

	// A name in the entry that nobody has does not decide anything (section 18.2).
	ahead := now
	ahead.list = deviceTestList(alice.account, 9, {alice.account.device, 1, 0})
	expect("a list that nobody has", try(&log, .Add, dave, ahead), .None)

	// The laptop counts until the log names the list that removes it.
	expect("the laptop adds a manager", try(&log, .AddManager, bob, laptop), .None)
	expect("alice's new list", try(&log, SET_DEVICES, now, SERVER), .None)
	expect("the laptop after that", try(&log, .Remove, bob, laptop), .RemovedDevice)
	expect("the phone", try(&log, .Remove, dave, now), .None)
	// An Add that names the older list again brings nothing back.
	expect("alice leaves", try(&log, .Leave, now, now), .None)
	expect("an Add with the older list", try(&log, .Add, alice, bob), .None)
	expect("the laptop again", try(&log, .Leave, alice, laptop), .RemovedDevice)

	// SetDevices is for members and managers.
	expect("alice leaves again", try(&log, .Leave, now, now), .None)
	noPhone := now
	noPhone.list = deviceTestList(
		alice.account,
		DEVICE_TEST_CREATED_AT + 4 * DEVICE_TEST_DAY,
		{alice.account.device, DEVICE_TEST_CREATED_AT, 0},
		{alice.device.device, DEVICE_TEST_CREATED_AT, DEVICE_TEST_CREATED_AT + 4 * DEVICE_TEST_DAY},
	)
	log.lists[hashDeviceList(noPhone.list)] = noPhone.list
	expect("a manager who is no member", try(&log, SET_DEVICES, noPhone, SERVER), .None)
	expect("her role goes", try(&log, .RemoveManager, now, SERVER), .None)
	expect("neither of the two", try(&log, SET_DEVICES, noPhone, SERVER), .NotMember)
}

// Every entry starts an epoch, so a SetDevices has to say something new: nobody can repeat one.
@(test)
testRoomLogDevicesOnlyNews :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, now, carol := cast_.alice, cast_.aliceNow, cast_.carol
	account, phone := alice.account.device, alice.device.device
	laptop, tablet := cast_.aliceLaptop.device.device, deviceTestFakeKey(1)
	created, day := DEVICE_TEST_CREATED_AT, DEVICE_TEST_DAY
	removed := created + 3 * day

	// What the server asks before it writes one is the same as what every reader checks.
	set :: proc(
		log: ^TestLog,
		what: string,
		person: Person,
		expected: RoomLogError,
		entries: ..DeviceEntry,
	) {
		person := person
		person.list = deviceTestList(person.account, DEVICE_TEST_CREATED_AT, ..entries)
		log.lists[hashDeviceList(person.list)] = person.list
		sorted := deviceTestSorted(..entries)
		needed := RoomLogDeviceState_needsList(&log.state, person.id, sorted)
		assert(needed == (expected == .None), fmt.tprintf("%s: needed: %v", what, needed))
		expect(what, try(log, RoomLogAction.SetDevices, person, SERVER), expected)
		needed = RoomLogDeviceState_needsList(&log.state, person.id, sorted)
		assert(!needed, fmt.tprintf("%s: expected nothing left to say", what))
	}
	createRoom(&log, alice, .MemberInvite, alice)
	expect("carol", try(&log, .Add, carol, alice), .None)
	own, phoneOn := DeviceEntry{account, created, 0}, DeviceEntry{phone, created + day, 0}
	laptopOn := DeviceEntry{laptop, created + 2 * day, 0}
	laptopOff := DeviceEntry{laptop, created + 2 * day, removed}

	set(&log, "the list of the Create", alice, .NoDeviceChange, own, phoneOn, laptopOn)
	set(&log, "a part of it", alice, .NoDeviceChange, own, laptopOn)
	// Alice removes the laptop on the phone and on another computer, each with a list of its own.
	// The first one makes the entry. The second has nothing to add, whichever time is earlier, and
	// the removal is there all the same.
	set(&log, "the first removal", alice, .None, own, phoneOn, laptopOff)
	assert(!isActive(&log, alice, cast_.aliceLaptop.device), "expected no laptop")
	earlier := DeviceEntry{laptop, created, removed - 60}
	set(&log, "the second, a minute earlier", alice, .NoDeviceChange, own, phoneOn, earlier)
	later := DeviceEntry{laptop, created + 2 * day, removed + 60}
	set(&log, "the second, a minute later", alice, .NoDeviceChange, own, phoneOn, later)
	set(&log, "the list from before it", alice, .NoDeviceChange, own, phoneOn, laptopOn)
	known := log.state.devices[alice.id][:]
	index, _ := deviceEntryIndex(known, laptop)
	assert(known[index].removedAt == removed, "expected a refused entry to change nothing")
	// Something new next to what is known.
	set(&log, "a tablet", alice, .None, own, laptopOn, {tablet, created + 4 * day, 0})
	set(&log, "one that came and went", alice, .None, own, {deviceTestFakeKey(2), 1, 2})
	// The account key of a locked account.
	set(&log, "the lock", alice, .None, {account, created, removed}, phoneOn)
	set(&log, "the lock once more", alice, .NoDeviceChange, {account, created, created}, phoneOn)

	// Without a list the account key is the only device, and a list that says so is no news.
	carolOwn := DeviceEntry{carol.account.device, 5, 0}
	set(&log, "carol's first list", carol, .NoDeviceChange, carolOwn)
	assert(carol.id not_in log.state.devices, "expected no devices of carol's in the log")
	set(&log, "carol's phone", carol, .None, carolOwn, {deviceTestFakeKey(3), 6, 0})
	// A Create, an Add and an AddManager say something new by themselves.
	expect("carol, a manager", try(&log, .AddManager, carol, alice), .None)

	// An account with 64 devices: further ones do not exist, and removals still count.
	entries := make([dynamic]DeviceEntry, context.temp_allocator)
	for number in 0 ..< DEVICES_EVER_MAX - 2 {
		append(&entries, DeviceEntry{deviceTestFakeKey(100 + number), 10, 20})
	}
	append(&entries, carolOwn)
	set(&log, "carol's 64 devices", carol, .None, ..entries[:])
	assert(len(log.state.devices[carol.id]) == DEVICES_EVER_MAX, "expected 64 devices")
	more := DeviceEntry{deviceTestFakeKey(200), 10, 0}
	set(&log, "a further device", carol, .NoDeviceChange, carolOwn, more)
	set(&log, "a removal", carol, .None, carolOwn, more, {deviceTestFakeKey(3), 6, 30})

	// The people it is for: nothing is needed for somebody who is not there.
	news := deviceTestSorted(own, {deviceTestFakeKey(4), 1, 0})
	assert(RoomLogDeviceState_needsList(&log.state, now.id, news), "expected news for alice")
	expect("alice's role goes", try(&log, .RemoveManager, alice, carol), .None)
	assert(RoomLogDeviceState_needsList(&log.state, now.id, news), "expected news for a member")
	expect("alice leaves", try(&log, .Leave, alice, alice), .None)
	assert(!RoomLogDeviceState_needsList(&log.state, now.id, news), "expected nobody to need it")
}

// Create names a list for each of the other managers, too: their devices sign from then on.
@(test)
testRoomLogDevicesManagersOfCreate :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, bob, carol, dave := cast_.alice, cast_.bob, cast_.carol, cast_.dave
	entry := nextEntry(&log, .Create, alice, alice)
	setManagers(&entry, .AdminInvite, alice, bob, carol)
	create := signedBy(entry, alice)
	hash := hashDeviceList(bob.list)

	delete_key(&log.lists, hash)
	expect("bob's list is not there", apply(&log, create), .UnknownList)
	log.lists[hash] = alice.list
	expect("bob's list is another one", apply(&log, create), .BadList)
	log.lists[hash] = bob.list
	bobWithHers := bob
	bobWithHers.list = alice.list
	setManagers(&entry, .AdminInvite, alice, bobWithHers)
	expect("alice's list for bob", apply(&log, signedBy(entry, alice)), .BadList)
	expect("the Create", apply(&log, create), .None)

	assert(isActive(&log, bob, bob.device), "expected bob's phone")
	assert(len(log.state.devices[bob.id]) == 2, "expected both devices of bob's")
	assert(carol.id not_in log.state.devices, "expected nothing for carol, who has no list")
	expect("bob's phone lets dave in", try(&log, .Add, dave, bob), .None)
	thief := bob
	thief.device = deviceTestKey("alice-laptop")
	expect("a device that bob does not have", try(&log, .Remove, dave, thief), .UnknownDevice)
	expect("carol's account key", try(&log, .Remove, dave, carol), .None)
}

// The people whom the log lets in and the devices a chain key is sealed for.
@(test)
testRoomLogDevicesRecipients :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, now, bob, carol := cast_.alice, cast_.aliceNow, cast_.bob, cast_.carol
	buffer: [DEVICES_ACTIVE_MAX]DeviceEntry
	state := &log.state
	createRoom(&log, alice, .AdminInvite, alice, carol)
	assert(
		len(RoomLogDeviceState_recipients(state, carol.id, nil, &buffer)) == 0,
		"expected nothing for a manager who is no member",
	)
	assert(try(&log, .Add, carol, carol) == .None, "expected carol to join")
	recipients := RoomLogDeviceState_recipients(state, carol.id, nil, &buffer)
	assert(
		len(recipients) == 1 && recipients[0].deviceKey == carol.account.device,
		"expected the account key without a list",
	)
	recipients = RoomLogDeviceState_recipients(state, alice.id, nil, &buffer)
	assert(len(recipients) == 3, "expected alice's three devices")

	// A reader who has heard of the removal leaves the laptop out, but the log still shows it.
	known := KnownDeviceLists_init(alice.account.public)
	defer KnownDeviceLists_deinit(&known)
	deviceTestLearn(&known, alice.list)
	awaits := RoomLogDeviceState_awaitsRemoval
	assert(!awaits(state, alice.id, known.devices[:]), "expected nothing to wait for")
	deviceTestLearn(&known, now.list)
	recipients = RoomLogDeviceState_recipients(state, alice.id, known.devices[:], &buffer)
	assert(len(recipients) == 2, "expected the laptop to be left out")
	for device in recipients {
		assert(device.deviceKey != cast_.aliceLaptop.device.device, "expected no laptop")
	}
	assert(awaits(state, alice.id, known.devices[:]), "expected to wait for the log")
	assert(!awaits(state, alice.id, nil), "expected others not to wait")
	assert(!awaits(state, bob.id, known.devices[:]), "expected nothing for an account not there")

	// Also while alice is only a manager, and no longer when she is neither.
	expect("alice leaves", try(&log, .Leave, alice, alice), .None)
	assert(awaits(state, alice.id, known.devices[:]), "expected to wait for a manager")
	expect("her role goes", try(&log, .RemoveManager, alice, SERVER), .None)
	assert(!awaits(state, alice.id, known.devices[:]), "expected no wait for somebody gone")
	expect("she comes back", try(&log, .Add, alice, carol), .None)
	assert(awaits(state, alice.id, known.devices[:]), "expected to wait again")
	expect("SetDevices", try(&log, RoomLogAction.SetDevices, now, SERVER), .None)
	assert(!awaits(state, alice.id, known.devices[:]), "expected the wait to end")
	recipients = RoomLogDeviceState_recipients(state, alice.id, nil, &buffer)
	assert(len(recipients) == 2, "expected two devices for everybody")
	// A device the log knows and this reader does not is a recipient.
	recipients = RoomLogDeviceState_recipients(state, alice.id, []DeviceEntry{}, &buffer)
	assert(len(recipients) == 2, "expected the log to decide")
}

// Which device could write at which epoch: from the entry that names it to the one that names its
// removal, whatever comes later.
@(test)
testRoomLogDevicesByEpoch :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, bob, carol := cast_.alice, cast_.bob, cast_.carol
	phone, laptop := alice.device.device, cast_.aliceLaptop.device.device
	may :: proc(log: ^TestLog, userID: int, key: DevicePublicKeyBytes, versions: ..int) {
		state := &log.state
		for epoch in 0 ..= state.version + 1 {
			expected := false
			for version in versions {
				expected ||= epoch == version
			}
			// Whoever knows only the tag of a signature gets the same answer.
			assert(
				RoomLogDeviceState_mayWriteAt(state, userID, key, epoch) == expected &&
				RoomLogDeviceState_tagMayWriteAt(state, userID, deviceTag(key), epoch) == expected,
				fmt.tprintf("expected %v for epoch %d of %d", expected, epoch, state.version),
			)
		}
	}
	createRoom(&log, carol, .MemberInvite, carol) // 1
	may(&log, carol.id, carol.account.device, 1)
	may(&log, carol.id, phone)
	may(&log, alice.id, alice.account.device)
	expect("Add", try(&log, .Add, bob, carol), .None) // 2
	expect("Add", try(&log, .Add, alice, carol), .None) // 3
	expect("the laptop's entry", try(&log, .Add, cast_.dave, cast_.aliceLaptop), .None) // 4
	may(&log, alice.id, alice.account.device, 1, 2, 3, 4)
	may(&log, alice.id, phone, 3, 4)
	may(&log, alice.id, laptop, 3, 4)
	expect("SetDevices", try(&log, .SetDevices, cast_.aliceNow, SERVER), .None) // 5
	expect("Remove", try(&log, .Remove, alice, carol), .None) // 6
	expect("Add", try(&log, .Add, cast_.aliceNow, carol), .None) // 7
	may(&log, alice.id, phone, 3, 4, 5, 6, 7)
	may(&log, alice.id, laptop, 3, 4)
	may(&log, carol.id, carol.account.device, 1, 2, 3, 4, 5, 6, 7)
	may(&log, bob.id, bob.device.device, 2, 3, 4, 5, 6, 7)
	may(&log, bob.id, phone)
}

// A room from before: entries of format 1, then of format 2, and never back.
@(test)
testRoomLogDevicesAfterFormat1 :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, bob, carol, dave := cast_.aliceOwn, cast_.bob, cast_.carol, cast_.dave

	older :: proc(log: ^TestLog, action: RoomLogAction, target, actor: Person) -> []u8 {
		entry := RoomLogEntry {
			roomID            = DEVICE_TEST_ROOM_ID,
			version           = log.state.version + 1,
			prevHash          = log.state.headHash,
			action            = action,
			targetUserID      = target.id,
			targetIdentityKey = target.account.public,
			actorUserID       = actor.id,
			createdAt         = DEVICE_TEST_CREATED_AT,
		}
		if action == .Create {
			managers := make([]RoomLogManager, 1, context.temp_allocator)
			managers[0] = {target.id, target.account.public}
			entry.settings = {.AdminInvite, .FromJoin, true, managers}
		}
		if actor.id != 0 {
			err := signRoomLogEntry(&entry, deviceTestKey("server").public, actor.account.private)
			assert(err == .None, fmt.tprintf("expected the older entry to be signed: %v", err))
		}
		data := make([]u8, ROOM_LOG_ENTRY_MAX_BYTES, context.temp_allocator)
		n, err := encodeRoomLogEntry(entry, data)
		assert(err == .None, fmt.tprintf("expected the older entry to encode: %v", err))
		return data[:n]
	}
	expect("Create, format 1", apply(&log, older(&log, .Create, alice, alice)), .None)
	expect("Add, format 1", apply(&log, older(&log, .Add, bob, alice)), .None)
	expect("Add, format 1", apply(&log, older(&log, .Add, dave, alice)), .None)
	expect("Remove by the server, format 1", apply(&log, older(&log, .Remove, dave, SERVER)), .None)
	entry, err := RoomLogDeviceState_validate(
		&log.state,
		older(&log, .Add, dave, alice),
		testLogContext(&log),
	)
	assert(err == .None && entry.actorDeviceKey == alice.account.device, "expected the account key")

	// Format 1's own code reads this log the same.
	plain, plainErr, _ := replayRoomLog(
		DEVICE_TEST_ROOM_ID,
		log.entries[:],
		testLogContext(&log).base,
	)
	assert(plainErr == .None, "expected a log of format 1")
	assert(RoomLogState_head(plain) == RoomLogState_head(log.state), "expected the same head")
	RoomLogState_deinit(&plain)

	// The log has named no list, so only the account key signs.
	expect("alice's phone", try(&log, .Add, dave, cast_.alice), .UnknownDevice)
	last := older(&log, .Add, dave, alice)
	expect("alice's account key", try(&log, .Add, carol, alice), .None)
	expect("format 1 after it, as it was", apply(&log, last), .FormatNotAllowed)
	last = older(&log, .Add, dave, alice)
	expect("format 1 after it, as the next", apply(&log, last), .FormatNotAllowed)
	set := RoomLogAction.SetDevices
	expect("alice's list", try(&log, set, cast_.alice, SERVER), .None)
	expect("alice's phone now", try(&log, .Add, dave, cast_.alice), .None)
	for version in 1 ..= log.state.version {
		phone := RoomLogDeviceState_mayWriteAt(
			&log.state,
			alice.id,
			cast_.alice.device.device,
			version,
		)
		assert(phone == (version >= 6), "expected the phone from the entry on that names it")
	}

	replayed, replayErr, _ := replayRoomLogDevices(
		DEVICE_TEST_ROOM_ID,
		log.entries[:],
		testLogContext(&log),
	)
	expect("the replay of both formats", replayErr, .None)
	assert(RoomLogState_head(replayed) == RoomLogState_head(log.state), "expected the same head")
	RoomLogDeviceState_deinit(&replayed)
	// Clients before protocol 55 refuse format 2.
	_, plainErr, _ = replayRoomLog(
		DEVICE_TEST_ROOM_ID,
		log.entries[:],
		testLogContext(&log).base,
	)
	expect("format 1's code", plainErr, .UnsupportedFormat)
}

// Every error that a format 2 entry can get, by name. Those of the encoding first.
@(test)
testRoomLogDevicesRefusals :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, now, laptop := cast_.alice, cast_.aliceNow, cast_.aliceLaptop
	bob, carol, dave := cast_.bob, cast_.carol, cast_.dave
	SET_DEVICES :: RoomLogAction.SetDevices
	seen: bit_set[RoomLogError;u64]
	refused :: proc(
		seen: ^bit_set[RoomLogError;u64],
		what: string,
		err, expected: RoomLogError,
	) {
		expect(what, err, expected)
		seen^ += {expected}
	}
	tryBytes :: proc(log: ^TestLog, data: []u8, offset: int, value: u8) -> RoomLogError {
		changed := make([]u8, len(data), context.temp_allocator)
		copy(changed, data)
		changed[offset] = value
		return apply(log, changed)
	}

	// The first entry.
	refused(&seen, "an Add first", try(&log, .Add, bob, alice), .FirstEntryNotCreate)
	create := nextEntry(&log, .Create, alice, alice)
	setManagers(&create, .AdminInvite, alice, carol)
	entry := create
	entry.targetList = hashDeviceList(now.list)
	entry.managerLists = {hashDeviceList(alice.list), {}}
	_, err := encodeRoomLogDeviceEntry(entry, make([]u8, 9000, context.temp_allocator))
	refused(&seen, "two lists for the creator", err, .BadTargetList)
	entry = create
	setManagers(&entry, .AdminInvite, carol)
	err = apply(&log, signedBy(entry, alice))
	refused(&seen, "no role for the creator", err, .CreatorNotManager)
	entry = create
	entry.targetUserID, entry.targetIdentityKey = bob.id, bob.account.public
	entry.targetList = hashDeviceList(bob.list)
	refused(&seen, "bob's room, alice's phone", apply(&log, signedBy(entry, alice)), .UnknownDevice)
	bobs := bob
	entry.actorIdentityKey = alice.account.public
	entry.targetList = {}
	own := cast_.aliceOwn
	entry.targetIdentityKey = alice.account.public
	refused(&seen, "a Create for another", apply(&log, signedBy(entry, own)), .CreatorNotTarget)
	entry = create
	entry.targetList = {}
	entry.managerLists = {{}, {}}
	refused(&seen, "no list for the creator", apply(&log, signedBy(entry, alice)), .UnknownDevice)
	entry = create
	entry.targetList = hashDeviceList(now.list)
	entry.managerLists = {entry.targetList, {}}
	refused(&seen, "a removed creator", apply(&log, signedBy(entry, laptop)), .RemovedDevice)

	createData := signedBy(create, alice)
	for length in 0 ..< len(createData) {
		_, err = RoomLogDeviceState_validate(&log.state, createData[:length], testLogContext(&log))
		assert(err != .None, fmt.tprintf("%d bytes: expected an error", length))
	}
	refused(&seen, "a short Create", apply(&log, createData[:300]), .Truncated)
	longer := make([]u8, len(createData) + 1, context.temp_allocator)
	copy(longer, createData)
	refused(&seen, "a long Create", apply(&log, longer), .TrailingBytes)
	huge := make([]u8, ROOM_LOG_DEVICE_ENTRY_MAX_BYTES + 1, context.temp_allocator)
	huge[0] = 2
	refused(&seen, "too large", apply(&log, huge), .TooLarge)
	settings := ROOM_LOG_DEVICE_ENTRY_FIXED_SIZE + 16
	refused(&seen, "format 3", tryBytes(&log, createData, 0, 3), .UnsupportedFormat)
	refused(&seen, "action 0", tryBytes(&log, createData, 49, 0), .UnknownAction)
	refused(&seen, "action 9", tryBytes(&log, createData, 49, 9), .UnknownAction)
	refused(&seen, "room 0", tryBytes(&log, createData, 1, 0), .BadRoomID)
	refused(&seen, "room 43", tryBytes(&log, createData, 1, 43), .WrongRoom)
	refused(&seen, "version 0", tryBytes(&log, createData, 9, 0), .BadVersion)
	refused(&seen, "version 2", tryBytes(&log, createData, 9, 2), .VersionNotNext)
	refused(&seen, "a hash before it", tryBytes(&log, createData, 17, 1), .BadPrevHash)
	refused(&seen, "a negative actor", tryBytes(&log, createData, 97, 0x80), .BadUserID)
	refused(&seen, "five names", tryBytes(&log, createData, 170, 5), .BadListNames)
	refused(&seen, "settings 2", tryBytes(&log, createData, settings - 1, 2), .BadSettings)
	refused(&seen, "no settings", tryBytes(&log, createData, settings - 1, 0), .BadSettings)
	refused(&seen, "access 1", tryBytes(&log, createData, settings, 1), .BadAccess)
	refused(&seen, "history 0", tryBytes(&log, createData, settings + 1, 0), .BadHistoryVisibility)
	refused(&seen, "creatorJoins 2", tryBytes(&log, createData, settings + 2, 2), .BadSettings)
	refused(&seen, "3 managers", tryBytes(&log, createData, settings + 3, 3), .Truncated)
	refused(&seen, "1 manager", tryBytes(&log, createData, settings + 3, 1), .TrailingBytes)
	refused(&seen, "258", tryBytes(&log, createData, settings + 4, 1), .TooManyManagers)
	refused(
		&seen,
		"alice twice",
		tryBytes(&log, createData, settings + 5 + 72, DEVICE_TEST_ALICE_ID),
		.DuplicateManager,
	)
	last := len(createData) - 1
	refused(&seen, "a changed signature", tryBytes(&log, createData, last, 1), .BadSignature)
	managers: [ROOM_LOG_MANAGERS_MAX]RoomLogManager
	managerLists: [ROOM_LOG_MANAGERS_MAX]DeviceListHash
	_, err = decodeRoomLogDeviceEntry(createData, managers[:1], managerLists[:])
	refused(&seen, "a small buffer", err, .BufferTooSmall)
	_, err = decodeRoomLogDeviceEntry(createData, managers[:], managerLists[:1])
	refused(&seen, "a small buffer", err, .BufferTooSmall)
	_, err = encodeRoomLogDeviceEntry(create, huge[:len(createData) - 1])
	refused(&seen, "a small buffer", err, .BufferTooSmall)
	entry = create
	entry.managerLists = entry.managerLists[:1]
	_, err = encodeRoomLogDeviceEntry(entry, huge)
	refused(&seen, "a manager without a list hash", err, .BadSettings)

	// The lists that an entry names.
	hidden := log.lists[create.targetList]
	delete_key(&log.lists, create.targetList)
	refused(&seen, "a list that is not there", apply(&log, createData), .UnknownList)
	log.lists[create.targetList] = now.list
	refused(&seen, "a list with another hash", apply(&log, createData), .BadList)
	log.lists[create.targetList] = hidden
	noLookup := testLogContext(&log)
	noLookup.lookupList = nil
	_, err = RoomLogDeviceState_validate(&log.state, createData, noLookup)
	refused(&seen, "no lists at all", err, .UnknownList)
	expect("the Create", apply(&log, createData), .None)

	entry = nextEntry(&log, .Create, alice, alice)
	setManagers(&entry, .AdminInvite, alice)
	refused(&seen, "a second Create", apply(&log, signedBy(entry, alice)), .UnexpectedCreate)
	entry = nextEntry(&log, .Add, bob, alice)
	entry.targetList = hashDeviceList(alice.list)
	refused(&seen, "alice's list for bob", apply(&log, signedBy(entry, alice)), .BadList)
	unsigned := deviceTestListBody(bob.account.public, 1, {{bob.account.device, 1, 0}})
	entry.targetList = hashDeviceList(unsigned)
	log.lists[entry.targetList] = unsigned
	refused(&seen, "a list without a signature", apply(&log, signedBy(entry, alice)), .BadList)

	// Names, target lists and who may sign what.
	entry = nextEntry(&log, .Add, bob, alice)
	entry.actorLists = deviceTestNames(alice.list, now.list)
	names := &entry.actorLists.names
	names[0], names[1] = names[1], names[0]
	_, err = encodeRoomLogDeviceEntry(entry, huge)
	refused(&seen, "names out of order", err, .BadListNames)
	entry.actorLists.count = 5
	_, err = encodeRoomLogDeviceEntry(entry, huge)
	refused(&seen, "five names", err, .BadListNames)
	entry = nextEntry(&log, .Remove, carol, alice)
	entry.targetList = hashDeviceList(alice.list)
	_, err = encodeRoomLogDeviceEntry(entry, huge)
	refused(&seen, "a list in a Remove", err, .BadTargetList)
	entry = nextEntry(&log, SET_DEVICES, carol, SERVER)
	_, err = encodeRoomLogDeviceEntry(entry, huge)
	refused(&seen, "SetDevices without a list", err, .BadTargetList)
	entry = nextEntry(&log, SET_DEVICES, now, alice)
	refused(&seen, "a signed SetDevices", apply(&log, signedBy(entry, alice)), .SignedSetDevices)
	server := deviceTestKey("server").public
	err = signRoomLogDeviceEntry(&entry, server, alice.device.private)
	refused(&seen, "signing SetDevices", err, .SignedSetDevices)
	entry = nextEntry(&log, .Remove, bob, SERVER)
	err = signRoomLogDeviceEntry(&entry, server, alice.device.private)
	refused(&seen, "signing without an actor", err, .Unsigned)
	entry = nextEntry(&log, .Add, bob, alice)
	entry.actorLists = {}
	err = signRoomLogDeviceEntry(&entry, server, alice.device.private)
	refused(&seen, "signing without a list", err, .NoListAllowed)
	refused(&seen, "a device without a list", apply(&log, signedBy(entry, alice)), .NoListAllowed)
	for action in ([?]RoomLogAction{.Add, .AddManager, .Leave, .SetAccess}) {
		target := action == .SetAccess ? Person{} : bob
		what := fmt.tprintf("%v by the server", action)
		refused(&seen, what, try(&log, action, target, SERVER), .Unsigned)
	}
	expect("bob", try(&log, .Add, bob, alice), .None)
	for part in 0 ..< 4 {
		entry = nextEntry(&log, SET_DEVICES, now, SERVER)
		switch part {
		case 0:
			entry.actorIdentityKey[0] = 1
		case 1:
			entry.actorDeviceKey[0] = 1
		case 2:
			entry.actorLists = deviceTestNames(now.list)
		case 3:
			entry.signature[63] = 1
		}
		what := fmt.tprintf("SetDevices with something of an actor's (%d)", part)
		refused(&seen, what, apply(&log, encoded(entry)), .MalformedUnsigned)
	}

	// Keys.
	log.pins[dave.id] = bob.account.public
	refused(&seen, "dave's pin", try(&log, .Add, dave, alice), .PinMismatch)
	delete_key(&log.pins, dave.id)
	bobs.account = dave.account
	bobs.list = nil
	refused(&seen, "bob with another key", try(&log, .Add, bobs, alice), .IdentityKeyMismatch)
	bobs = now
	bobs.id = bob.id
	err = try(&log, SET_DEVICES, bobs, SERVER)
	refused(&seen, "bob's number with alice's key and list", err, .IdentityKeyMismatch)

	// The rules of format 1.
	refused(&seen, "bob, no manager", try(&log, .Add, dave, bob), .NotAuthorized)
	refused(&seen, "bob is there", try(&log, .Add, bob, alice), .AlreadyMember)
	refused(&seen, "dave is not", try(&log, .Remove, dave, alice), .NotMember)
	daveWithList := dave
	daveWithList.list = bob.list
	err = try(&log, SET_DEVICES, daveWithList, SERVER)
	refused(&seen, "SetDevices for dave", err, .NotMember)
	err = try(&log, SET_DEVICES, alice, SERVER)
	refused(&seen, "a SetDevices that says nothing new", err, .NoDeviceChange)
	refused(&seen, "carol is a manager", try(&log, .AddManager, carol, alice), .AlreadyManager)
	refused(&seen, "bob is none", try(&log, .RemoveManager, bob, alice), .NotManager)
	refused(&seen, "alice for bob", try(&log, .Leave, bob, alice), .LeaveNotSelf)
	refused(
		&seen,
		"alice is still a member",
		try(&log, .RemoveManager, alice, SERVER),
		.ManagerStillMember,
	)
	expect("carol's role goes", try(&log, .RemoveManager, carol, alice), .None)
	refused(&seen, "the last manager", try(&log, .RemoveManager, alice, alice), .LastManager)
	entry = nextEntry(&log, .SetAccess, {}, alice)
	entry.settings.historyVisibility = .FromJoin
	err = apply(&log, signedBy(entry, alice))
	refused(&seen, "another history", err, .HistoryVisibilityChanged)
	entry = nextEntry(&log, .SetAccess, {}, alice)
	entry.targetUserID = bob.id
	_, err = encodeRoomLogDeviceEntry(entry, huge)
	refused(&seen, "SetAccess with a target", err, .BadTarget)
	for number := 100; len(log.state.members) < ENCRYPTED_ROOM_MEMBERS_MAX; number += 1 {
		// Not through the log, which would take a while.
		log.state.members[number] = {}
	}
	refused(&seen, "a full room", try(&log, .Add, dave, alice), .RoomFull)

	// All of them, apart from those that are tested elsewhere or cannot happen: a 32-byte private
	// key always signs, an actor's key that is no Ed25519 key signs nothing (BadSignature or
	// UnknownDevice come first), and the replay of a whole log has its own three.
	for candidate in RoomLogError {
		#partial switch candidate {
		case .None, .BadSigningKey, .BadActorKey, .EmptyLog, .Fork, .Rollback, .FormatNotAllowed:
			assert(candidate not_in seen, fmt.tprintf("expected no case for %v", candidate))
		case:
			assert(candidate in seen, fmt.tprintf("expected a case for %v", candidate))
		}
	}
}

@(test)
testRoomLogDevicesSizes :: proc(t: ^testing.T) {
	_ = t
	assert(ROOM_LOG_DEVICE_ENTRY_FIXED_SIZE == 204, "expected the layout")
	assert(ROOM_LOG_DEVICE_ENTRY_MIN_BYTES == 268, "expected the smallest entry")
	assert(ROOM_LOG_DEVICE_ENTRY_MAX_BYTES == 7537, "expected the largest entry")
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice := cast_.alice
	assert(len(encoded(nextEntry(&log, .Remove, alice, SERVER))) == 268, "a server's Remove")
	assert(len(encoded(nextEntry(&log, .Add, cast_.bob, alice))) == 284, "an Add with one list")

	// The largest: 100 managers and four names.
	people: [ROOM_LOG_MANAGERS_MAX]Person
	for &person, index in people {
		person.id = 1000 + index
		person.account.public = IdentityPublicKeyBytes(deviceTestFakeKey(index))
	}
	people[0] = alice
	entry := nextEntry(&log, .Create, alice, alice)
	setManagers(&entry, .AdminInvite, ..people[:])
	entry.actorLists.count = 4
	for &name, index in entry.actorLists.names {
		name[0] = u8(index)
	}
	data := signedBy(entry, alice)
	assert(len(data) == 7537, fmt.tprintf("expected 7,537 bytes, got %d", len(data)))
	expect("the largest entry", apply(&log, data), .None)
	assert(len(log.state.managers) == 100, "expected every manager")
}

// A page of the log has the lists that its entries need, each once, and ends with the entry that
// makes it too large. The names of the actor's lists bring none: the log does not need them.
@(test)
testRoomLogDevicesPage :: proc(t: ^testing.T) {
	_ = t
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	// What is in a list makes no difference here.
	small := make([]u8, 1000, context.temp_allocator)
	middle := make([]u8, 60_000, context.temp_allocator)
	large := make([]u8, 80_000, context.temp_allocator)
	unnamed := []u8{1}
	alice := personWith(&log, "alice", 7, "phone", small)
	bob := personWith(&log, "bob", 8, "bob's phone", small)
	carol := personWith(&log, "carol", 9, "carol's phone", middle)
	dave := personWith(&log, "dave", 10, "dave's phone", large)
	entries := [][]u8 {
		signedBy(nextEntry(&log, .Add, bob, alice), alice),
		signedBy(nextEntry(&log, .Add, carol, alice), alice),
		signedBy(nextEntry(&log, .Add, dave, alice), alice),
		signedBy(nextEntry(&log, .Add, bob, dave), dave),
	}
	check :: proc(what: string, entries, lists: [][]u8, expectedCount: int, sizes: ..int) {
		count, named := roomLogPage(entries, lists)
		defer delete(named)
		same := count == expectedCount && len(named) == len(sizes)
		for size, index in sizes {
			same = same && len(named[index]) == size
		}
		assert(same, fmt.tprintf("%s: got %d entries and %d lists", what, count, len(named)))
	}
	lists := [][]u8{large, unnamed, middle, small}
	check("up to the one that is too large", entries, lists, 3, 1000, 60_000, 80_000)
	check("the rest", entries[3:], lists, 1, 1000)
	check("a list that the server does not have", entries[:2], {small}, 2, 1000)
	check("no entries", nil, lists, 0)
	// One entry goes out whatever its lists weigh, so that a reader gets on.
	huge := make([]u8, ROOM_LOG_PAGE_BYTES + 1, context.temp_allocator)
	erin := personWith(&log, "erin", 11, "erin's phone", huge)
	first := signedBy(nextEntry(&log, .Add, erin, alice), alice)
	check("more than a page at once", {first, entries[0]}, {small, huge}, 1, len(huge))
}

@(test)
testRoomLogDevicesRandomMutations :: proc(t: ^testing.T) {
	_ = t
	random := DeviceTestRandom{0x109}
	log := testLogMake()
	defer RoomLogDeviceState_deinit(&log.state)
	cast_ := castMake(&log)
	alice, bob, carol := cast_.alice, cast_.bob, cast_.carol
	create := nextEntry(&log, .Create, alice, alice)
	setManagers(&create, .MemberInvite, alice, carol)
	createData := signedBy(create, alice)
	expect("the Create", apply(&log, createData), .None)
	entries := [?][]u8 {
		createData,
		signedBy(nextEntry(&log, .Add, bob, alice), alice),
		signedBy(nextEntry(&log, .SetAccess, {}, alice), alice),
		signedBy(nextEntry(&log, .Leave, alice, alice), alice),
		encoded(nextEntry(&log, .Remove, bob, SERVER)),
		encoded(nextEntry(&log, RoomLogAction.SetDevices, cast_.aliceNow, SERVER)),
	}
	fresh := testLogMake()
	defer RoomLogDeviceState_deinit(&fresh.state)
	fresh.lists = log.lists
	decodedCount, serverCount := 0, 0
	managers: [ROOM_LOG_MANAGERS_MAX]RoomLogManager
	lists: [ROOM_LOG_MANAGERS_MAX]DeviceListHash
	buffer: [ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	for step in 0 ..< 30_000 {
		at := step % len(entries)
		changed := deviceTestMutate(&random, entries[at])
		if string(changed) == string(entries[at]) {
			continue
		}
		entry, err := decodeRoomLogDeviceEntry(changed, managers[:], lists[:])
		if err != .None {
			continue
		}
		// Whatever decodes has this one encoding.
		decodedCount += 1
		n, encodeErr := encodeRoomLogDeviceEntry(entry, buffer[:])
		assert(
			encodeErr == .None && string(buffer[:n]) == string(changed),
			fmt.tprintf("step %d: expected one encoding, got %v", step, encodeErr),
		)
		if entry.actorUserID != 0 && step % 5 != 0 {
			continue // checking a signature takes longer than all the rest
		}
		// Nothing that somebody signed is valid after a change. The server's entries are valid if
		// they still say something that the server may say.
		target := at == 0 ? &fresh : &log
		_, err = RoomLogDeviceState_validate(&target.state, changed, testLogContext(target))
		if entry.actorUserID != 0 {
			assert(err != .None, fmt.tprintf("step %d: expected a changed entry refused", step))
		} else if err == .None {
			serverCount += 1
		}
	}
	assert(decodedCount > 5000, fmt.tprintf("expected many to decode, got %d", decodedCount))
	assert(serverCount > 20, fmt.tprintf("expected some of the server's, got %d", serverCount))
}
