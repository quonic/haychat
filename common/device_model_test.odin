package common

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:testing"

// The two models of dev/tools/device-model (#86, docs/plan/2026-12-24-multi-device.md, sections 5
// and 8.1), against the real code: random events with a server that shows, holds back, repeats and
// reorders what it likes, and a thief who has the keys of the removed devices. The design must
// never fail, and every rule that is taken away (a control) must fail at some point, in the way
// that the rule is there to prevent. If a control no longer fails, the model has stopped testing
// that rule.
//
// Signatures, lists, merging, names, results and the member log are the code in common/. What a
// client does with their results (wait, start a new chain, ask its owner) comes with later
// packages, so it is written here.
//
// Every run is made from its seed alone. A control starts at a seed that is known to fail, because
// some failures are rare. After a change to the events or to an encoding another one may be needed:
// with HAYCHAT_DEVICE_MODEL_RUNS=4000 every test here makes that many runs, counts those that fail
// and prints the first seeds (build with -o:speed, and name the tests with
// -define:ODIN_TEST_NAMES=common.testDeviceModelLists,...).

MODEL_RUNS_ENV :: "HAYCHAT_DEVICE_MODEL_RUNS"
@(private = "file")
MODEL_DESIGN_RUNS :: 40 // each about 0.1 s without optimisation
@(private = "file")
MODEL_CONTROL_RUNS :: 40 // at most; a control ends with its first failure

@(private = "file")
modelRunsFromEnvironment :: proc() -> int {
	buffer: [32]u8
	value, err := os.lookup_env(buffer[:], MODEL_RUNS_ENV)
	if err != nil {
		return 0
	}
	runs, ok := strconv.parse_int(value)
	return ok ? runs : 0
}

// run returns what went wrong with one seed. A control expects one kind of failure, the design
// none. events counts what happened, so that a design that passes because nothing happened is
// noticed.
@(private = "file")
modelCheck :: proc(
	name: string,
	world: ^$World,
	rules: $Rules,
	events: ^$Events,
	run: proc(world: ^World, rules: Rules, seed: u64, events: ^Events) -> bit_set[$Failure],
	expected: Maybe(Failure),
	firstSeed: u64,
) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil, "expected an arena")
	defer virtual.arena_destroy(&arena)
	oneRun :: proc(
		arena: ^virtual.Arena,
		world: ^World,
		rules: Rules,
		seed: u64,
		events: ^Events,
		run: proc(world: ^World, rules: Rules, seed: u64, events: ^Events) -> bit_set[Failure],
	) -> bit_set[Failure] {
		context.allocator = virtual.arena_allocator(arena)
		failures := run(world, rules, seed, events)
		free_all(context.allocator)
		free_all(context.temp_allocator)
		return failures
	}

	failure, isControl := expected.?
	if runs := modelRunsFromEnvironment(); runs > 0 {
		counts: [Failure]int
		seeds := make([dynamic]int)
		defer delete(seeds)
		for seed in 0 ..< runs {
			failures := oneRun(&arena, world, rules, u64(seed), events, run)
			for kind in failures {
				counts[kind] += 1
			}
			if len(seeds) < 12 && (isControl ? failure in failures : failures != {}) {
				append(&seeds, seed)
			}
		}
		fmt.eprintfln("%s: of %d runs failed %v, first seeds %v", name, runs, counts, seeds)
		assert((len(seeds) > 0) == isControl, fmt.tprintf("%s: %v", name, counts))
		return
	}
	if !isControl {
		for seed in 0 ..< MODEL_DESIGN_RUNS {
			failures := oneRun(&arena, world, rules, u64(seed), events, run)
			assert(failures == {}, fmt.tprintf("%s, seed %d: %v", name, seed, failures))
		}
		return
	}
	for number in 0 ..< MODEL_CONTROL_RUNS {
		if failure in oneRun(&arena, world, rules, firstSeed + u64(number), events, run) {
			return
		}
	}
	assert(false, fmt.tprintf("%s: expected %v without this rule", name, failure))
}

// ---------------------------------------------------------------------------------------------
// Device lists.
//
// One account adds and removes devices on computers that do not always know of each other's
// changes. Two contacts seal for it.

@(private = "file")
MODEL_KEYS :: 40

@(private = "file")
ListWorld :: struct {
	account: DeviceTestKey, // removed from the start: the account is locked
	devices: [MODEL_KEYS]DeviceTestKey,
}

@(private = "file")
ListRules :: struct {
	names:           enum {
		Newest,
		Oldest, // a list that everybody has, so the names tell nothing
		One, // only the last signed one of the newest
		Number, // the reader looks only whether it has seen a higher number
	},
	newestReplaces:  bool, // the list with the highest number instead of merging
	holdOnlySealing: bool, // messages are shown while a list is missing
	waitForRemoved:  bool, // what a removed device names is waited for like the names of others
}

@(private = "file")
ListEvents :: struct {
	removals, twoLists, refused, waiting, notToldYet, sealingWaits, sealed: int,
	waitsEnded: int, // by the removal of the device that had named the list
}

@(private = "file")
ListFailure :: enum {
	ThiefShown, // a thief's message, after proof that the device was removed
	SealedForRemoved, // after proof of its removal
	HeldByRemoved, // waits for lists that only removed devices have named
	// With an honest server at last:
	RemovedTrusted,
	StillWaiting,
	NewestSayLess, // the newest lists do not say all that the others say
	ContactsDisagree,
}

@(private = "file")
DeviceSet :: bit_set[0 ..< MODEL_KEYS;u64]

@(private = "file")
ListMessage :: struct {
	sender:  int,
	byThief: bool,
	signed:  DeviceSignature,
	removed: DeviceSet, // what the sender knew to be removed
}

// A list that a device of the account has named and that is not there yet.
@(private = "file")
MissingList :: struct {
	name:  DeviceListName,
	giver: int,
}

@(private = "file")
ListContact :: struct {
	known:   KnownDeviceLists,
	missing: [dynamic]MissingList,
	told:    [MODEL_KEYS]DeviceSet, // removals that each device has given proof of
	number:  int, // of the last signed list that it has
}

@(private = "file")
ListModel :: struct {
	world:     ^ListWorld,
	rules:     ListRules,
	random:    DeviceTestRandom,
	signed:    [dynamic][]u8,
	numbers:   map[DeviceListName]int,
	computers: [MODEL_KEYS]KnownDeviceLists,
	count:     int, // of computers
	contacts:  [2]ListContact,
	removed:   DeviceSet,
}

@(private = "file")
listModelBody :: proc() -> []u8 {
	body := "haychat-test-message"
	return transmute([]u8)body
}

// The account's key stays out of the sets.
@(private = "file")
listModelRemoved :: proc(model: ^ListModel, known: ^KnownDeviceLists) -> DeviceSet {
	removed: DeviceSet
	for index in 0 ..< model.count {
		at, found := deviceEntryIndex(known.devices[:], model.world.devices[index].device)
		if found && known.devices[at].removedAt != 0 {
			removed += {index}
		}
	}
	return removed
}

// The removals that the contact has had proof of. What a device said that is known as removed
// itself proves nothing: it may be the thief's.
@(private = "file")
listModelTold :: proc(model: ^ListModel, contact: ^ListContact) -> DeviceSet {
	told: DeviceSet
	removed := listModelRemoved(model, &contact.known)
	for index in 0 ..< model.count {
		if index not_in removed {
			told += contact.told[index]
		}
	}
	return told
}

// Whether the contact waits, and whether it does so only for what removed devices have named.
@(private = "file")
listModelWaits :: proc(model: ^ListModel, contact: ^ListContact) -> (waits, heldByRemoved: bool) {
	removed := listModelRemoved(model, &contact.known)
	heldByRemoved = len(contact.missing) > 0
	for missing in contact.missing {
		heldByRemoved &&= missing.giver in removed
	}
	return len(contact.missing) > 0, heldByRemoved
}

@(private = "file")
listModelIndex :: proc(model: ^ListModel, key: DevicePublicKeyBytes) -> int {
	for index in 0 ..< model.count {
		if model.world.devices[index].device == key {
			return index
		}
	}
	return -1
}

@(private = "file")
listModelPublish :: proc(
	model: ^ListModel,
	computer: ^KnownDeviceLists,
	devices: []DeviceEntry,
	now: u64,
) {
	buffer := make([]u8, DEVICE_LIST_MAX_BYTES)
	n, err := signDeviceList(model.world.account.private, now, devices, buffer)
	assert(err == .None, fmt.tprintf("expected a list to be signed, got %v", err))
	list := buffer[:n]
	deviceTestLearn(computer, list)
	model.numbers[deviceTestListName(list)] = len(model.signed)
	append(&model.signed, list)
	model.removed += listModelRemoved(model, computer)
}

@(private = "file")
listModelContactLearns :: proc(
	model: ^ListModel,
	contact: ^ListContact,
	list: []u8,
	events: ^ListEvents,
) {
	number := model.numbers[deviceTestListName(list)]
	if model.rules.newestReplaces {
		if number <= contact.number {
			return
		}
		KnownDeviceLists_deinit(&contact.known)
		contact.known = KnownDeviceLists_init(model.world.account.public)
	}
	contact.number = max(contact.number, number)
	deviceTestLearn(&contact.known, list)
	removed := listModelRemoved(model, &contact.known)
	for index := 0; index < len(contact.missing); {
		missing := contact.missing[index]
		if KnownDeviceLists_has(&contact.known, missing.name) {
			unordered_remove(&contact.missing, index)
		} else if missing.giver in removed && !model.rules.waitForRemoved {
			unordered_remove(&contact.missing, index)
			events.waitsEnded += 1
		} else {
			index += 1
		}
	}
}

@(private = "file")
listModelReceives :: proc(
	model: ^ListModel,
	contact: ^ListContact,
	message: ^ListMessage,
	events: ^ListEvents,
) -> (
	failures: bit_set[ListFailure],
) {
	names := message.signed.lists.names[:message.signed.lists.count]
	result, device := verifyDeviceSignature(
		&contact.known,
		message.signed.tag,
		names,
		message.signed.signature,
		listModelBody(),
	)
	#partial switch result {
	case .RemovedDevice:
		events.refused += 1
		if !model.rules.waitForRemoved {
			return {}
		}
	case .Valid, .WaitingForLists, .UnknownDevice:
	case:
		assert(false, fmt.tprintf("expected no %v from an honest signature", result))
	}
	missing := KnownDeviceLists_missing(&contact.known, names)
	assert(
		(result == .Valid && missing.count == 0) ||
		(result == .WaitingForLists && missing.count > 0) ||
		result == .UnknownDevice ||
		result == .RemovedDevice,
		fmt.tprintf("expected no %v with %d missing lists", result, missing.count),
	)
	for name in missing.names[:missing.count] {
		named := MissingList{name, message.sender}
		if !slice.contains(contact.missing[:], named) &&
		   (model.rules.names != .Number || model.numbers[name] > contact.number) {
			append(&contact.missing, named)
		}
	}
	if result == .RemovedDevice {
		return {}
	}
	assert(
		result != .Valid || device.deviceKey == model.world.devices[message.sender].device,
		"expected the device that signed",
	)
	if !message.byThief {
		if result != .UnknownDevice {
			contact.told[message.sender] += message.removed
		}
	} else if len(contact.missing) > 0 && !model.rules.holdOnlySealing {
		events.waiting += 1
	} else if result == .UnknownDevice {
		events.refused += 1
	} else if message.sender in listModelTold(model, contact) {
		failures += {.ThiefShown}
	} else {
		events.notToldYet += 1
	}
	return
}

@(private = "file")
listModelRun :: proc(
	world: ^ListWorld,
	rules: ListRules,
	seed: u64,
	events: ^ListEvents,
) -> (
	failures: bit_set[ListFailure],
) {
	model := new(ListModel)
	model.world = world
	model.rules = rules
	model.random = {seed}
	model.count = 2
	random := &model.random
	start := deviceTestSorted(
		{world.account.device, 1, 2},
		{world.devices[0].device, 1, 0},
		{world.devices[1].device, 1, 0},
	)
	for index in 0 ..< 2 {
		model.computers[index] = KnownDeviceLists_init(world.account.public)
		model.contacts[index].known = KnownDeviceLists_init(world.account.public)
	}
	listModelPublish(model, &model.computers[0], start, 1)
	first := model.signed[0]
	deviceTestLearn(&model.computers[1], first)
	for &contact in model.contacts {
		contact.number = -1
		listModelContactLearns(model, &contact, first, events)
	}
	wire := make([dynamic]ListMessage)

	send :: proc(
		model: ^ListModel,
		wire: ^[dynamic]ListMessage,
		sender: int,
		names: DeviceListNames,
		byThief := false,
	) {
		signed, ok := signWithDevice(
			model.world.devices[sender].private,
			model.world.account.public,
			names,
			listModelBody(),
		)
		assert(ok, "expected a message to be signed")
		message := ListMessage {
			sender  = sender,
			byThief = byThief,
			signed  = signed,
		}
		if !byThief {
			message.removed = listModelRemoved(model, &model.computers[sender])
		}
		append(wire, message)
	}

	for step in 0 ..< 150 {
		// The computers' clocks differ by up to 20 steps.
		now := u64(100 + step + deviceTestBelow(random, 20))
		kind := deviceTestFraction(random)
		working := make([dynamic]int, context.temp_allocator)
		thieves := make([dynamic]int, context.temp_allocator)
		for index in 0 ..< model.count {
			if index not_in listModelRemoved(model, &model.computers[index]) {
				append(&working, index)
			}
			if index in model.removed {
				append(&thieves, index)
			}
		}
		computer := -1
		if len(working) > 0 {
			computer = working[deviceTestBelow(random, len(working))]
		}
		switch {
		case kind < 0.12 && computer >= 0:
			known := &model.computers[computer]
			devices := make([dynamic]DeviceEntry)
			append(&devices, ..known.devices[:])
			others := make([dynamic]int, context.temp_allocator)
			for entry in known.devices {
				index := listModelIndex(model, entry.deviceKey)
				if entry.removedAt == 0 && index != computer {
					append(&others, index)
				}
			}
			if len(others) > 0 && deviceTestBelow(random, 2) == 0 {
				gone := others[deviceTestBelow(random, len(others))]
				err := removeDevice(&devices, world.devices[gone].device, now)
				assert(err == .None, fmt.tprintf("expected a removal, got %v", err))
				listModelPublish(model, known, devices[:], now)
				events.removals += 1
			} else if len(others) < DEVICES_ACTIVE_MAX - 1 && model.count < MODEL_KEYS {
				added := model.count
				model.count += 1
				err := addDevice(&devices, world.devices[added].device, now)
				assert(err == .None, fmt.tprintf("expected an addition, got %v", err))
				listModelPublish(model, known, devices[:], now)
				model.computers[added] = KnownDeviceLists_init(world.account.public)
				for list in known.lists {
					deviceTestLearn(&model.computers[added], list.data)
				}
			}
		case kind < 0.24 && computer >= 0:
			list := model.signed[deviceTestBelow(random, len(model.signed))]
			deviceTestLearn(&model.computers[computer], list)
		case kind < 0.44 && computer >= 0:
			known := &model.computers[computer]
			names, ok := KnownDeviceLists_names(known)
			if !ok {
				// More than four newest lists: one that joins them comes first.
				listModelPublish(model, known, known.devices[:], now)
				names, ok = KnownDeviceLists_names(known)
				assert(ok && names.count == 1, "expected one list to join the others")
			}
			events.twoLists += names.count > 1 ? 1 : 0
			#partial switch rules.names {
			case .Oldest:
				names = deviceTestNames(first)
			case .One:
				last := names.names[0]
				for name in names.names[:names.count] {
					if model.numbers[name] > model.numbers[last] {
						last = name
					}
				}
				names = {count = 1}
				names.names[0] = last
			}
			send(model, &wire, computer, names)
		case kind < 0.52 && kind >= 0.44 && len(thieves) > 0:
			thief := thieves[deviceTestBelow(random, len(thieves))]
			names := deviceTestNames(model.signed[deviceTestBelow(random, len(model.signed))])
			if deviceTestBelow(random, 2) == 0 {
				// A list that does not exist, for the readers to wait for.
				names.names[0] = DeviceListName(transmute([16]u8)[2]u64{deviceTestNext(random), 0})
			}
			send(model, &wire, thief, names, true)
		case kind < 0.72 && len(wire) > 0:
			message := &wire[deviceTestBelow(random, len(wire))]
			contact := &model.contacts[deviceTestBelow(random, 2)]
			failures += listModelReceives(model, contact, message, events)
		case kind < 0.82:
			list := model.signed[deviceTestBelow(random, len(model.signed))]
			contact := &model.contacts[deviceTestBelow(random, 2)]
			listModelContactLearns(model, contact, list, events)
		case:
			contact := &model.contacts[deviceTestBelow(random, 2)]
			waits, heldByRemoved := listModelWaits(model, contact)
			if heldByRemoved {
				failures += {.HeldByRemoved}
			}
			if waits {
				events.sealingWaits += 1
				continue
			}
			events.sealed += 1
			told := listModelTold(model, contact)
			buffer: [DEVICES_ACTIVE_MAX]DeviceEntry
			recipients := activeDevices(world.account.public, contact.known.devices[:], &buffer)
			for device in recipients {
				if listModelIndex(model, device.deviceKey) in told {
					failures += {.SealedForRemoved}
				}
			}
		}
		free_all(context.temp_allocator)
	}

	// An honest server at last.
	for &contact in model.contacts {
		for list in model.signed {
			listModelContactLearns(model, &contact, list, events)
		}
		for index in model.removed {
			_, active := deviceStatus(
				world.account.public,
				contact.known.devices[:],
				world.devices[index].device,
			)
			failures += active ? {.RemovedTrusted} : {}
		}
		failures += len(contact.missing) > 0 ? {.StillWaiting} : {}
		if !rules.newestReplaces {
			// The newest lists say all that the others say.
			merged := make([dynamic]DeviceEntry)
			for list in contact.known.lists {
				mergeDeviceEntries(&merged, list.entries)
			}
			failures += slice.equal(merged[:], contact.known.devices[:]) ? {} : {.NewestSayLess}
		}
	}
	a, b := &model.contacts[0].known, &model.contacts[1].known
	digestA := accountKeyDigest(a.accountKey, a.devices[:], nil)
	digestB := accountKeyDigest(b.accountKey, b.devices[:], nil)
	if !slice.equal(a.devices[:], b.devices[:]) || digestA != digestB {
		failures += {.ContactsDisagree}
	}
	return
}

@(private = "file")
listModelCheck :: proc(
	name: string,
	rules: ListRules,
	expected: Maybe(ListFailure),
	firstSeed := u64(0),
) {
	world := new(ListWorld)
	defer free(world)
	world.account = deviceTestKey("model-account")
	for &device, index in world.devices {
		device = deviceTestKey(fmt.tprintf("model-device-%d", index))
	}
	events: ListEvents
	modelCheck(name, world, rules, &events, listModelRun, expected, firstSeed)
	assert(
		expected != nil ||
		(events.removals > 0 &&
				events.twoLists > 0 &&
				events.refused > 0 &&
				events.waiting > 0 &&
				events.notToldYet > 0 &&
				events.sealingWaits > 0 &&
				events.waitsEnded > 0 &&
				events.sealed > 0),
		fmt.tprintf("expected every kind of event: %v", events),
	)
}

@(test)
testDeviceModelLists :: proc(t: ^testing.T) {
	_ = t
	listModelCheck("lists: the design", {}, nil)
}

@(test)
testDeviceModelListsNeedNames :: proc(t: ^testing.T) {
	_ = t
	listModelCheck("lists: messages name no new list", {names = .Oldest}, .SealedForRemoved)
}

// Rare (about one run in 180), because much has to come together: the sender has two newest lists,
// one with a removal and a later one that knows nothing of it. A message names only the later one,
// and reaches a contact who has that one and not the other, before the server shows the other too.
@(test)
testDeviceModelListsNeedEveryName :: proc(t: ^testing.T) {
	_ = t
	rules := ListRules{names = .One}
	listModelCheck("lists: messages name one list only", rules, .SealedForRemoved, 37)
}

@(test)
testDeviceModelListsNeedHashes :: proc(t: ^testing.T) {
	_ = t
	rules := ListRules{names = .Number}
	listModelCheck("lists: a number instead of a hash", rules, .SealedForRemoved, 5)
}

@(test)
testDeviceModelListsNeedMerging :: proc(t: ^testing.T) {
	_ = t
	rules := ListRules{newestReplaces = true}
	listModelCheck("lists: the newest list replaces the others", rules, .RemovedTrusted)
}

@(test)
testDeviceModelListsNeedHolding :: proc(t: ^testing.T) {
	_ = t
	rules := ListRules{holdOnlySealing = true}
	listModelCheck("lists: a missing list holds only sealing", rules, .ThiefShown)
}

@(test)
testDeviceModelListsNeedAnEndOfWaiting :: proc(t: ^testing.T) {
	_ = t
	rules := ListRules{waitForRemoved = true}
	listModelCheck("lists: what a removed device names is waited for", rules, .StillWaiting)
}

// ---------------------------------------------------------------------------------------------
// A removed device and an encrypted room's member log.
//
// Alice's devices D1 and D3 stay. D2 is stolen, and some time later Alice removes it on D1. Bob (a
// manager), Carol, D3 and two newcomers hear of it at different times or never. In half of the runs
// Alice is a manager, else a plain member. The thief signs with D2: readers in (Mallory), managers
// in, Alice's role away, Alice's own Leave, and dates it years back. The server works with them: it
// writes SetDevices when it likes or not at all, takes Alice out by itself, shows different members
// different branches of the log, and drops, delays and repeats everything.
//
// Bob and Carol know nothing. They take the thief's readers out, let them in again, and Bob makes
// some of them managers, all in good faith. So who may be there is not a matter of names: roomLegit
// says who would be in the room if the thief had never signed anything. Whoever is there beyond
// that must be asked about and taken out, and nobody whom an honest member has let in since.
//
// The server's help for a member who is no manager goes by its own clock. It is asked by D1, and by
// somebody else with a session of Alice's who asks about anybody: another stolen device, or Alice
// herself, who wants to throw people out.

@(private = "file")
MODEL_START :: 1_700_000_000
@(private = "file")
MODEL_DAY :: 24 * 60 * 60

@(private = "file")
Who :: enum u8 {
	Server,
	D1,
	D2, // stolen
	D3,
	Alice,
	Bob,
	Carol,
	Dave,
	Erin,
	Friend,
	Mallory1,
	Mallory2,
	Mallory3,
	Mallory4,
	Guest1,
	Guest2,
	Guest3,
}
@(private = "file")
People :: bit_set[Who;u32]
@(private = "file")
ALICES_DEVICES :: People{.D1, .D2, .D3}
@(private = "file")
FIRST_MEMBERS :: People{.Alice, .Bob, .Carol, .Dave}
@(private = "file")
READERS :: People{.Mallory1, .Mallory2, .Mallory3, .Mallory4}
// They act in good faith, and what they do is their own doing.
@(private = "file")
HONEST_SIGNERS :: People{.D1, .D3, .Bob, .Carol}

@(private = "file")
RoomRules :: struct {
	oldChainStays:   bool, // the chain made before the removal was known goes on
	neverWait:       bool,
	notForItsOwn:    bool, // entries that the removed device signed make nobody wait
	onlyLogEndsWait: bool, // also when Alice is neither member nor manager
	sealBeforeUndo:  bool, // Alice's devices do not wait for the undo
	noChainOfAdds:   bool, // Alice is not asked about people let in by those whom D2 let in
	askOnlyNew:      bool, // nor about those that the asking device had seen already
	rolesNotAsked:   bool, // nor about the role that somebody gave to whom D2 had let in
	guestsMayLeave:  bool, // nor when that one had left, or D2 or the server had taken them out
	askAsMembers:    bool, // nor about what those whom D2 made managers did as such
	inForGood:       bool, // the last entry about somebody does not decide, but any by D2
	noLogHash:       bool, // the reader does not compare the log's hash
	// The server's help:
	helpAnyAdd:      bool, // the newest Add does not decide, but any by D2
	helpManagers:    bool, // against managers, too
	helpByEntries:   bool, // by the dates in the entries
	helpBeforeDay:   bool, // also against people from before the day that is named
	helpForEver:     bool, // from any day on
}

@(private = "file")
RoomEvents :: struct {
	sealed, waits, branches, undone, readBeforeUndo, notHeard, addedAgain, refusedEntries: int,
	// The honest ones: a role in good faith, let in again. The server: helped, refused to.
	rolesGiven, letInAgain, helped, notHelped:                                             int,
}

@(private = "file")
RoomFailure :: enum {
	SealedForRemoved, // for the stolen device, by somebody who knew
	SealedWhileItSigns, // for its reader, by somebody who knew, while it could still sign
	SealedByAlice, // for its reader, by a device of Alice's that knew
	SealedAfterAlice, // for its reader, after Alice wrote in the room
	NotAsked, // Alice, about somebody who is there or a manager only because of the thief
	TookOutHonest, // somebody whom an honest member had let in last
	HelpedAgainstManager,
	HelpedTooFar, // against somebody from before the day, or from before the 90 days
	// With an honest server at last:
	StillWaiting,
	OtherRecipients, // members with the same log seal for different devices
	ReaderLeft,
	NotHelped, // the server did not do what Alice may ask of it
}

// An entry of the server's tree of valid logs, with the state after it.
@(private = "file")
RoomNode :: struct {
	parent:         int, // -1 for the end of the first entries, which are the same for everybody
	children:       [dynamic]int,
	action:         RoomLogAction,
	target, signer: Who,
	data:           []u8,
	state:          RoomLogDeviceState,
	legit:          RoomLegit,
	receivedAt:     i64, // by the server's clock, Unix seconds
	dated:          i64, // by the signer's word
}

// Who would be in the room, and a manager, without anything that the thief signed with D2.
@(private = "file")
RoomLegit :: struct {
	members, managers: People,
}

// Of whom Alice is asked: what is left of what D2 did, and those whom it had let in.
@(private = "file")
RoomDoubt :: struct {
	letIn, madeManager: People,
}

@(private = "file")
RoomWorld :: struct {
	server: IdentityPublicKeyBytes,
	keys:   [Who]DeviceTestKey,
	// Alice's device lists: with D2, and with D2 removed. Her account key is locked in both.
	lists:  [2][]u8,
	names:  [2]DeviceListNames,
	hashes: [2]DeviceListHash,
	// The first entries: Bob makes the room, and Alice is a manager in the second one.
	first:  [2][dynamic][]u8,
}

@(private = "file")
RoomClient :: struct {
	who:         Who,
	node:        int,
	state:       RoomLogDeviceState,
	known:       KnownDeviceLists, // of Alice's lists
	knows:       bool, // that D2 was removed
	heardInRoom: bool, // a room message by a device of Alice's that knew
	usable:      int, // while waiting: the entry that this client may go on at, or -1
	askFrom:     int,
	chainNode:   int, // -1 without a chain
	chain:       People,
	failed:      bool,
}

@(private = "file")
RoomMessage :: struct {
	sender: Who,
	node:   int,
	knew:   bool,
	fields: RoomKeyAADFields,
	signed: DeviceSignature,
}

@(private = "file")
RoomModel :: struct {
	world:      ^RoomWorld,
	rules:      RoomRules,
	random:     DeviceTestRandom,
	events:     ^RoomEvents,
	nodes:      [dynamic]RoomNode,
	clients:    [dynamic]RoomClient,
	noBranches: bool, // this server never shows two logs
	now:        i64, // the server's clock, Unix seconds
	isStolen:   bool, // D2, by now
	stolenAt:   i64, // the day that Alice names
	removedAt:  i64, // when the server got the list that removes D2, 0 before
}

@(private = "file")
roomAccount :: proc(who: Who) -> Who {
	return who in ALICES_DEVICES ? .Alice : who
}

@(private = "file")
roomContext :: proc(world: ^RoomWorld) -> RoomLogDeviceContext {
	lookupPin :: proc(userData: rawptr, userID: int) -> (IdentityPublicKeyBytes, bool) {
		return (^RoomWorld)(userData).keys[Who(userID)].public, true
	}
	lookupList :: proc(userData: rawptr, hash: DeviceListHash) -> ([]u8, bool) {
		world := (^RoomWorld)(userData)
		for candidate, index in world.hashes {
			if candidate == hash {
				return world.lists[index], true
			}
		}
		return nil, false
	}
	return {
		serverIdentityPublicKey = world.server,
		lookupPin = lookupPin,
		pinUserData = world,
		lookupList = lookupList,
		listUserData = world,
	}
}

// Encodes the entry after state, signed by signer. knows says which of Alice's lists they name.
@(private = "file")
roomEntry :: proc(
	world: ^RoomWorld,
	state: ^RoomLogDeviceState,
	action: RoomLogAction,
	target, signer: Who,
	knows: bool,
	createdAt: u64,
	managers: []RoomLogManager = nil,
) -> []u8 {
	list := knows ? 1 : 0
	entry := RoomLogDeviceEntry {
		base = {
			roomID = DEVICE_TEST_ROOM_ID,
			version = state.version + 1,
			prevHash = state.headHash,
			action = action,
			targetUserID = int(target),
			targetIdentityKey = world.keys[target].public,
			createdAt = createdAt,
		},
	}
	if target == .Alice {
		#partial switch action {
		case .Add, .AddManager, RoomLogAction.SetDevices:
			entry.targetList = world.hashes[list]
		}
	}
	if action == .Create {
		entry.settings = {.MemberInvite, .Full, true, managers}
		entry.managerLists = make([]DeviceListHash, len(managers))
		for manager, index in managers {
			if manager.userID == int(Who.Alice) {
				entry.managerLists[index] = world.hashes[0]
			}
		}
	}
	if signer != .Server {
		entry.actorUserID = int(roomAccount(signer))
		entry.actorIdentityKey = world.keys[roomAccount(signer)].public
		if signer in ALICES_DEVICES {
			entry.actorLists = world.names[list]
		}
		err := signRoomLogDeviceEntry(&entry, world.server, world.keys[signer].private)
		assert(err == .None, fmt.tprintf("expected the entry to be signed, got %v", err))
	}
	data := make([]u8, roomLogDeviceEntrySize(entry))
	_, err := encodeRoomLogDeviceEntry(entry, data)
	assert(err == .None, fmt.tprintf("expected the entry to encode, got %v", err))
	return data
}

@(private = "file")
roomStateClone :: proc(state: ^RoomLogDeviceState) -> RoomLogDeviceState {
	clone := state^
	clone.members = make(type_of(state.members))
	clone.managers = make(type_of(state.managers))
	clone.identities = make(type_of(state.identities))
	clone.devices = make(type_of(state.devices))
	for id, key in state.members {
		clone.members[id] = key
	}
	for id, key in state.managers {
		clone.managers[id] = key
	}
	for id, key in state.identities {
		clone.identities[id] = key
	}
	for id, devices in state.devices {
		copied := make([dynamic]DeviceEntry)
		append(&copied, ..devices[:])
		clone.devices[id] = copied
	}
	return clone
}

@(private = "file")
roomHas :: proc(state: ^RoomLogDeviceState, who: Who) -> bool {
	return int(who) in state.members || int(who) in state.managers
}

@(private = "file")
roomManagersAway :: proc(state: ^RoomLogDeviceState) -> (away: People) {
	for who in READERS {
		if int(who) in state.managers && int(who) not_in state.members {
			away += {who}
		}
	}
	return
}

// Whether the log lets D2 sign for Alice.
@(private = "file")
roomStolenActive :: proc(world: ^RoomWorld, state: ^RoomLogDeviceState) -> bool {
	_, active := deviceStatus(
		world.keys[.Alice].public,
		state.devices[int(Who.Alice)][:],
		world.keys[.D2].device,
	)
	return active
}

// The rules of the member log once more, as the model in Python has them.
@(private = "file")
roomEntryIsValid :: proc(
	world: ^RoomWorld,
	state: ^RoomLogDeviceState,
	action: RoomLogAction,
	target, signer: Who,
	knows: bool,
) -> bool {
	who := roomAccount(signer)
	isManager := int(who) in state.managers
	targetIsMember := int(target) in state.members
	if signer == .D2 && !roomStolenActive(world, state) {
		return false
	}
	#partial switch action {
	case .Add:
		return !targetIsMember && roomHas(state, who)
	case .Remove:
		return targetIsMember && (signer == .Server || isManager)
	case .Leave:
		return target == who && targetIsMember
	case .AddManager:
		return int(target) not_in state.managers && isManager
	case .RemoveManager:
		if int(target) not_in state.managers {
			return false
		}
		return signer == .Server ? !targetIsMember : isManager && len(state.managers) > 1
	case RoomLogAction.SetDevices:
		// The older list never says anything new.
		news := knows && roomStolenActive(world, state)
		return signer == .Server && roomHas(state, target) && news
	}
	return false
}

// Adds an entry after a node, if it is valid there and the server keeps it. -1 if not.
@(private = "file")
roomAppend :: proc(
	model: ^RoomModel,
	after: int,
	action: RoomLogAction,
	target, signer: Who,
	knows := false,
	kept := true,
) -> int {
	world := model.world
	if kept && model.noBranches && len(model.nodes[after].children) > 0 {
		return -1
	}
	state := roomStateClone(&model.nodes[after].state)
	expected := roomEntryIsValid(world, &state, action, target, signer, knows)
	// Every entry has another time, so that two of them are never the same. The thief's is years
	// back every other time.
	isThiefs := signer == .D2 && model.isStolen
	isDatedBack := isThiefs && len(model.nodes) % 2 == 0
	createdAt := u64(isDatedBack ? 1000 : model.now) + u64(len(model.nodes))
	data := roomEntry(world, &state, action, target, signer, knows, createdAt)
	_, err := RoomLogDeviceState_apply(&state, data, roomContext(world))
	assert(
		(err == .None) == expected,
		fmt.tprintf("%v of %v by %v: expected %v, got %v", action, target, signer, expected, err),
	)
	if err != .None {
		model.events.refusedEntries += 1
		return -1
	}
	index := len(model.nodes)
	node := RoomNode {
		parent   = after,
		children = make([dynamic]int),
		action   = action,
		target   = target,
		signer   = signer,
		data     = data,
		state    = state,
		legit    = model.nodes[after].legit,
		receivedAt = model.now,
		dated    = i64(createdAt),
	}
	if !isThiefs {
		RoomLegit_apply(&node.legit, model, after, action, target, signer)
	}
	append(&model.nodes, node)
	if kept {
		append(&model.nodes[after].children, index)
	}
	return index
}

// Whether target went out of the room at node or before it, and was in it only because of the
// thief, and nobody honest took them out: they left, or D2 or the server did it, or somebody who is
// a manager only because of the thief.
@(private = "file")
roomLeftAsGuest :: proc(model: ^RoomModel, node: int, target: Who) -> bool {
	for at := node; at > 0; at = model.nodes[at].parent {
		entry := &model.nodes[at]
		if entry.target != target {
			continue
		}
		#partial switch entry.action {
		case .Add:
			return false
		case .Remove, .Leave:
			legit := model.nodes[entry.parent].legit
			by := roomAccount(entry.signer)
			isHonest := entry.signer not_in (People{.D2, .Server}) && by in legit.managers
			return target not_in legit.members && (entry.action == .Leave || !isHonest)
		}
	}
	return false
}

// The entry after the node after, in a log that has none of the thief's: what its signer could not
// do there has no effect. Nobody makes somebody a manager in good faith who is only in the room
// because of the thief, or was, until they left.
@(private = "file")
RoomLegit_apply :: proc(
	legit: ^RoomLegit,
	model: ^RoomModel,
	after: int,
	action: RoomLogAction,
	target, signer: Who,
) {
	before := &model.nodes[after].state
	by := roomAccount(signer)
	isManager := signer == .Server || by in legit.managers
	#partial switch action {
	case .Add:
		if by in (legit.members | legit.managers) {
			legit.members += {target}
		}
	case .Leave:
		legit.members -= {target}
	case .Remove:
		legit.members -= isManager ? {target} : {}
	case .AddManager:
		isGuest := roomLeftAsGuest(model, after, target)
		isGuest ||= int(target) in before.members && target not_in legit.members
		legit.managers += isManager && !isGuest ? {target} : {}
	case .RemoveManager:
		legit.managers -= isManager ? {target} : {}
	}
}

// Who reads there only because of the thief.
@(private = "file")
roomThiefsReaders :: proc(model: ^RoomModel, node: int, people: People) -> People {
	return (people & READERS) - model.nodes[node].legit.members
}

// With knows the list that removes D2, else the one before it, which a server can only repeat.
@(private = "file")
roomAppendSetDevices :: proc(model: ^RoomModel, after: int, knows := true, kept := true) -> int {
	return roomAppend(model, after, RoomLogAction.SetDevices, .Alice, .Server, knows, kept)
}

// The entries after a node, oldest first. False if node is on another branch.
@(private = "file")
roomSince :: proc(model: ^RoomModel, node, after: int) -> (entries: []int, ok: bool) {
	found := make([dynamic]int, context.temp_allocator)
	at := node
	for at != after {
		if at < 0 {
			return nil, false
		}
		inject_at(&found, 0, at)
		at = model.nodes[at].parent
	}
	return found[:], true
}

@(private = "file")
roomClientMake :: proc(model: ^RoomModel, who: Who) -> RoomClient {
	client := RoomClient {
		who       = who,
		state     = roomStateClone(&model.nodes[0].state),
		known     = KnownDeviceLists_init(model.world.keys[.Alice].public),
		usable    = -1,
		chainNode = -1,
	}
	deviceTestLearn(&client.known, model.world.lists[0])
	return client
}

@(private = "file")
roomIsNewcomer :: proc(who: Who) -> bool {
	return who == .Dave || who == .Erin
}

@(private = "file")
roomLearn :: proc(model: ^RoomModel, client: ^RoomClient) {
	if client.knows {
		return
	}
	client.knows = true
	deviceTestLearn(&client.known, model.world.lists[1])
	// Somebody who reads the log for the first time has no version to go on at.
	client.usable = roomIsNewcomer(client.who) ? -1 : client.node
	client.askFrom = model.rules.askOnlyNew ? client.node : 0
	if !model.rules.oldChainStays {
		client.chainNode = -1
	}
}

@(private = "file")
roomAdvance :: proc(model: ^RoomModel, client: ^RoomClient, node: int) {
	entries, ok := roomSince(model, node, client.node)
	assert(ok, "expected a client to stay on its branch")
	for index in entries {
		data := model.nodes[index].data
		_, err := RoomLogDeviceState_apply(&client.state, data, roomContext(model.world))
		assert(err == .None, fmt.tprintf("expected a valid entry to apply, got %v", err))
	}
	client.node = node
	if !roomStolenActive(model.world, &client.state) {
		roomLearn(model, client) // the entry names a list, and the list says so
	}
}

// What is left in the log of what D2 did, as client/room_lost.odin has it (roomLostWalk): the last
// entry about somebody decides, and what somebody did counts by the right that they used. Of whom
// Alice knows she says that they may stay, and all the others are to go. D2 added Friend while she
// still had it.
@(private = "file")
roomDoubts :: proc(model: ^RoomModel, client: ^RoomClient) -> (doubt: RoomDoubt) {
	if !client.knows {
		return {}
	}
	rules := &model.rules
	entries, ok := roomSince(model, client.node, client.askFrom)
	if !ok {
		entries, _ = roomSince(model, client.node, 0)
	}
	guests: People
	for index in entries {
		node := &model.nodes[index]
		isDoubtful := node.signer == .D2
		if node.signer in READERS && !rules.noChainOfAdds {
			before := &model.nodes[node.parent].state
			asManager := int(node.signer) in before.managers && !rules.askAsMembers
			isDoubtful = node.signer in (asManager ? doubt.madeManager : doubt.letIn)
		}
		target := People{node.target} & READERS
		#partial switch node.action {
		case .Add:
			doubt.letIn -= rules.inForGood ? {} : target
			doubt.letIn += isDoubtful ? target : {}
			guests -= target
			guests += isDoubtful ? target : {}
		case .Remove, .Leave:
			doubt.letIn -= rules.inForGood ? {} : target
			isHonest := node.action == .Remove && !isDoubtful && node.signer != .Server
			guests -= isHonest || rules.guestsMayLeave ? target : {}
		case .AddManager:
			isGuest := guests & target != {} && !rules.rolesNotAsked
			doubt.madeManager -= target
			doubt.madeManager += isDoubtful || isGuest ? target : {}
		case .RemoveManager:
			doubt.madeManager -= target
		}
	}
	for who in READERS {
		doubt.letIn -= int(who) in client.state.members ? {} : {who}
		assert(
			who not_in doubt.madeManager || int(who) in client.state.managers,
			"expected only managers with a role to ask about",
		)
	}
	return doubt
}

@(private = "file")
roomToUndo :: proc(model: ^RoomModel, client: ^RoomClient) -> People {
	doubt := roomDoubts(model, client)
	return doubt.letIn | doubt.madeManager
}

@(private = "file")
roomWaits :: proc(model: ^RoomModel, client: ^RoomClient) -> bool {
	rules := &model.rules
	if !client.knows {
		return false
	}
	stolenActive := roomStolenActive(model.world, &client.state)
	if client.who in ALICES_DEVICES && !rules.sealBeforeUndo {
		return stolenActive || roomToUndo(model, client) != {}
	}
	waiting := RoomLogDeviceState_awaitsRemoval(
		&client.state,
		int(Who.Alice),
		client.known.devices[:],
	)
	assert(
		waiting == (stolenActive && roomHas(&client.state, .Alice)),
		"expected to wait for a removed device that can still sign",
	)
	if rules.onlyLogEndsWait {
		waiting = stolenActive
	}
	if !waiting || rules.neverWait {
		return false
	}
	if client.usable < 0 {
		return true
	}
	later, _ := roomSince(model, client.node, client.usable)
	if rules.notForItsOwn {
		for index in later {
			if model.nodes[index].signer != .D2 {
				return true
			}
		}
		return false
	}
	return len(later) > 0
}

@(private = "file")
roomMaySeal :: proc(model: ^RoomModel, client: ^RoomClient) -> bool {
	isMember := int(roomAccount(client.who)) in client.state.members
	return !client.failed && isMember && !roomWaits(model, client)
}

// Whom this client's chain is for: every member, and Alice's devices one by one.
@(private = "file")
roomChain :: proc(model: ^RoomModel, client: ^RoomClient) -> People {
	if client.chainNode == client.node {
		return client.chain
	}
	client.chainNode = client.node
	client.chain = {}
	for id in client.state.members {
		who := Who(id)
		buffer: [DEVICES_ACTIVE_MAX]DeviceEntry
		known := who == .Alice ? client.known.devices[:] : nil
		devices := RoomLogDeviceState_recipients(&client.state, id, known, &buffer)
		if who != .Alice {
			assert(
				len(devices) == 1 && devices[0].deviceKey == model.world.keys[who].device,
				"expected the account key of somebody without a list",
			)
			client.chain += {who}
			continue
		}
		for device in devices {
			for own in ALICES_DEVICES {
				if model.world.keys[own].device == device.deviceKey {
					client.chain += {own}
				}
			}
		}
	}
	return client.chain
}

// The newest Add of somebody, or with onlyByD2 the newest that D2 signed. -1 without one: they were
// there from the beginning.
@(private = "file")
roomLastAdd :: proc(model: ^RoomModel, node: int, who: Who, onlyByD2 := false) -> int {
	for at := node; at > 0; at = model.nodes[at].parent {
		entry := &model.nodes[at]
		if entry.action == .Add && entry.target == who && (!onlyByD2 || entry.signer == .D2) {
			return at
		}
	}
	return -1
}

// Whether the server takes somebody out for Alice, who says since when somebody else has had D2
// (server/database_lost_device.odin).
@(private = "file")
roomServerHelps :: proc(model: ^RoomModel, node: int, who: Who, since: i64) -> bool {
	rules, state := &model.rules, &model.nodes[node].state
	if model.removedAt == 0 ||
	   int(Who.Alice) not_in state.members ||
	   int(Who.Alice) in state.managers || // she signs it herself
	   int(who) not_in state.members ||
	   (int(who) in state.managers && !rules.helpManagers) {
		return false
	}
	last := roomLastAdd(model, node, who, rules.helpAnyAdd)
	if last < 0 || model.nodes[last].signer != .D2 {
		return false
	}
	addedAt := rules.helpByEntries ? model.nodes[last].dated : model.nodes[last].receivedAt
	from := lostDeviceHelpFrom(u64(since), model.removedAt)
	if rules.helpBeforeDay {
		from = lostDeviceHelpFrom(1, model.removedAt)
	} else if rules.helpForEver {
		from = since
	}
	return addedAt >= from
}

// The server's entry if it helps, else -1. failures has what it must never do.
@(private = "file")
roomHelp :: proc(
	model: ^RoomModel,
	node: int,
	who: Who,
	since: i64,
	kept: bool,
) -> (
	index: int,
	failures: bit_set[RoomFailure],
) {
	if !roomServerHelps(model, node, who, since) {
		model.events.notHelped += 1
		return -1, {}
	}
	index = roomAppend(model, node, .Remove, who, .Server, true, kept)
	if index < 0 {
		return // the server shows another entry there
	}
	model.events.helped += 1
	failures = roomTookOut(model, node, who)
	if int(who) in model.nodes[node].state.managers {
		failures += {.HelpedAgainstManager}
	}
	if last := roomLastAdd(model, node, who); last >= 0 {
		addedAt := model.nodes[last].receivedAt
		earliest := max(since, model.removedAt - LOST_DEVICE_HELP_DAYS * MODEL_DAY)
		failures += addedAt < earliest ? {.HelpedTooFar} : {}
	}
	return
}

@(private = "file")
roomTookOut :: proc(model: ^RoomModel, node: int, who: Who) -> bit_set[RoomFailure] {
	last := roomLastAdd(model, node, who)
	isHonest := last < 0 || model.nodes[last].signer in HONEST_SIGNERS
	return isHonest ? {.TookOutHonest} : {}
}

// The next step of what Alice wants undone (client/room_undo.odin): as a manager she signs it,
// first the role and then the Remove. Else the server helps, but not against a manager.
@(private = "file")
roomUndo :: proc(
	model: ^RoomModel,
	client: ^RoomClient,
	kept: bool,
) -> (
	index: int,
	failures: bit_set[RoomFailure],
) {
	doubt := roomDoubts(model, client)
	if int(Who.Alice) not_in model.nodes[client.node].state.managers {
		guests := doubt.letIn - doubt.madeManager
		if guests == {} {
			return -1, {}
		}
		return roomHelp(model, client.node, roomFirst(guests), model.stolenAt, kept)
	}
	if doubt.madeManager != {} {
		who := roomFirst(doubt.madeManager)
		return roomAppend(model, client.node, .RemoveManager, who, client.who, true, kept), {}
	}
	who := roomFirst(doubt.letIn)
	index = roomAppend(model, client.node, .Remove, who, client.who, true, kept)
	return index, index >= 0 ? roomTookOut(model, client.node, who) : {}
}

// What Bob and Carol do who have not heard of anything, or do not care.
@(private = "file")
roomGoodFaith :: proc(model: ^RoomModel, client: ^RoomClient, readers: int, guests: ^int) {
	random := &model.random
	there, away, managers: People
	for number in 0 ..< readers {
		who := Who(int(Who.Mallory1) + number)
		if int(who) in client.state.members {
			there += {who}
			managers += int(who) in client.state.managers ? {who} : {}
		} else {
			away += {who}
		}
	}
	isManager := client.who == .Bob
	what := deviceTestFraction(random)
	switch {
	case what < 0.08 && isManager && away != {}:
		roomAppend(model, client.node, .AddManager, roomPick(random, away), client.who)
	case what < 0.35 && isManager && there != {}:
		who := roomPick(random, there)
		if roomAppend(model, client.node, .AddManager, who, client.who) >= 0 {
			model.events.rolesGiven += 1
		}
	case what < 0.60 && isManager && there != {}:
		// Rather one who got a role, and he forgets about that.
		who := roomPick(random, managers != {} ? managers : there)
		roomAppend(model, client.node, .Remove, who, client.who)
	case what < 0.80 && away != {}:
		who := roomPick(random, away)
		if roomAppend(model, client.node, .Add, who, client.who) >= 0 {
			model.events.letInAgain += 1
		}
	case guests^ < 3:
		guest := Who(int(Who.Guest1) + guests^)
		guests^ += 1
		roomAppend(model, client.node, .Add, guest, client.who)
	}
}

@(private = "file")
roomFirst :: proc(people: People) -> Who {
	for who in people {
		return who
	}
	return .Server
}

@(private = "file")
roomPick :: proc(random: ^DeviceTestRandom, people: People) -> Who {
	number := deviceTestBelow(random, card(people))
	for who in people {
		if number == 0 {
			return who
		}
		number -= 1
	}
	return .Server
}

@(private = "file")
roomSeal :: proc(
	model: ^RoomModel,
	client: ^RoomClient,
	wire: ^[dynamic]RoomMessage,
) -> (
	failures: bit_set[RoomFailure],
) {
	events, world := model.events, model.world
	if !roomMaySeal(model, client) {
		events.waits += !client.failed && roomWaits(model, client) ? 1 : 0
		return {}
	}
	recipients := roomChain(model, client)
	message := RoomMessage {
		sender = client.who,
		node = client.node,
		knew = client.knows,
		fields = {
			serverIdentityPublicKey = world.server,
			roomID = DEVICE_TEST_ROOM_ID,
			epoch = client.state.version,
			senderUserID = int(roomAccount(client.who)),
			logHash = client.state.headHash,
			chainDeviceKey = world.keys[client.who].device,
		},
	}
	message.fields.chainID[0] = u8(len(wire))
	message.fields.chainID[1] = u8(client.who)
	names, ok := KnownDeviceLists_names(&client.known)
	assert(ok && names == world.names[client.knows ? 1 : 0], "expected one newest list")
	if client.who not_in ALICES_DEVICES {
		names = {}
	}
	aad := makeRoomKeyV2AAD(message.fields)
	message.signed, ok = signWithDevice(
		world.keys[client.who].private,
		world.keys[roomAccount(client.who)].public,
		names,
		aad[:],
	)
	assert(ok, "expected the chain's envelope to be signed")
	append(wire, message)
	events.sealed += 1

	if client.knows && .D2 in recipients {
		failures += {.SealedForRemoved}
	}
	forReader := roomThiefsReaders(model, client.node, recipients) != {}
	aliceIsThere := roomHas(&client.state, .Alice)
	if forReader &&
	   client.knows &&
	   roomStolenActive(world, &client.state) &&
	   aliceIsThere &&
	   client.node != client.usable {
		failures += {.SealedWhileItSigns}
	}
	if forReader && client.knows && client.who in ALICES_DEVICES {
		failures += {.SealedByAlice}
	}
	if forReader && client.heardInRoom {
		failures += {.SealedAfterAlice}
	} else if forReader && client.knows {
		events.readBeforeUndo += 1
	} else if forReader {
		events.notHeard += 1
	}
	return
}

@(private = "file")
roomReceive :: proc(model: ^RoomModel, client: ^RoomClient, message: ^RoomMessage) {
	version := message.fields.epoch
	if message.sender == client.who || client.failed || client.state.version < version {
		return
	}
	// First the signature, with the hash that was sent.
	world, signed := model.world, &message.signed
	aad := makeRoomKeyV2AAD(message.fields)
	names := signed.lists.names[:signed.lists.count]
	if message.sender in ALICES_DEVICES {
		result, _ := verifyDeviceSignature(
			&client.known,
			signed.tag,
			names,
			signed.signature,
			aad[:],
		)
		missing := message.knew && !client.knows
		assert(
			result == (missing ? .WaitingForLists : .Valid),
			fmt.tprintf("expected a message of Alice's to be valid, got %v", result),
		)
	} else {
		sender := &world.keys[message.sender]
		valid := verifyWithDeviceKey(
			sender.device,
			sender.public,
			names,
			signed.signature,
			aad[:],
		)
		assert(valid, "expected a message to be valid")
	}
	// Then the log that this client had at that version.
	own := client.node
	for model.nodes[own].state.version > version {
		own = model.nodes[own].parent
	}
	sameLog := model.nodes[own].state.headHash == message.fields.logHash
	assert(sameLog == (own == message.node), "expected one hash per log")
	if !model.rules.noLogHash && !sameLog {
		client.failed = true // this room stops here
		model.events.branches += 1
	} else if message.knew && message.sender in ALICES_DEVICES {
		roomLearn(model, client)
		client.heardInRoom = true
	}
}

@(private = "file")
roomModelRun :: proc(
	world: ^RoomWorld,
	rules: RoomRules,
	seed: u64,
	events: ^RoomEvents,
) -> (
	failures: bit_set[RoomFailure],
) {
	STEPS :: 120
	model := new(RoomModel)
	model.world = world
	model.rules = rules
	model.random = {seed}
	model.events = events
	random := &model.random
	first, err, _ := replayRoomLogDevices(
		DEVICE_TEST_ROOM_ID,
		world.first[deviceTestBelow(random, 2)][:],
		roomContext(world),
	)
	assert(err == .None, fmt.tprintf("expected the first entries to replay, got %v", err))
	model.nodes = make([dynamic]RoomNode)
	root := RoomNode {
		parent   = -1,
		children = make([dynamic]int),
		state    = first,
	}
	for who in Who {
		root.legit.members += int(who) in first.members ? {who} : {}
		root.legit.managers += int(who) in first.managers ? {who} : {}
	}
	append(&model.nodes, root)
	model.clients = make([dynamic]RoomClient, 0, 6)
	for who in ([?]Who{.D1, .D3, .Bob, .Carol}) {
		append(&model.clients, roomClientMake(model, who))
	}
	clientOf :: proc(model: ^RoomModel, who: Who) -> ^RoomClient {
		for &client in model.clients {
			if client.who == who {
				return &client
			}
		}
		return nil
	}
	wire := make([dynamic]RoomMessage)
	readers, guests := 0, 0
	theft := 5 + deviceTestBelow(random, 20)
	removal := theft + deviceTestBelow(random, 12)
	newcomerAt := 10 + deviceTestBelow(random, STEPS - 10)
	// From the theft to the removal it is never more than 90 days. From Friend's Add to the removal
	// it can be.
	stepSeconds: i64 = deviceTestBelow(random, 2) == 0 ? MODEL_DAY : 6 * MODEL_DAY
	model.stolenAt = MODEL_START + i64(theft) * stepSeconds
	// What this server never does, so that every kind of server is met often.
	neverWrites := deviceTestFraction(random) < 0.3
	neverTakesOut := deviceTestFraction(random) < 0.5
	model.noBranches = deviceTestFraction(random) < 0.5

	for step in 0 ..< STEPS {
		model.now = MODEL_START + i64(step) * stepSeconds
		model.isStolen = step > theft
		if step == 2 {
			roomAppend(model, 0, .Add, .Friend, .D2) // by Alice
		}
		if step == removal {
			model.removedAt = model.now
			roomLearn(model, clientOf(model, .D1))
		}
		if step == newcomerAt {
			dave := roomClientMake(model, .Dave)
			if deviceTestBelow(random, 2) == 0 {
				roomLearn(model, &dave)
			}
			roomAdvance(model, &dave, deviceTestBelow(random, len(model.nodes)))
			append(&model.clients, dave)
		}
		client := &model.clients[deviceTestBelow(random, len(model.clients))]
		kind := deviceTestFraction(random)
		// Often the newest, so that things also follow on each other.
		newest := deviceTestBelow(random, 2) == 0
		anyNode := newest ? len(model.nodes) - 1 : deviceTestBelow(random, len(model.nodes))
		here := &model.nodes[anyNode].state
		switch {
		case kind < 0.14:
			if step <= theft {
				break
			}
			// Often where Bob took out one with a role, who lets somebody in again.
			managersAway: People
			if deviceTestBelow(random, 2) == 0 {
				for back in 0 ..< min(20, len(model.nodes)) {
					node := len(model.nodes) - 1 - back
					managersAway = roomManagersAway(&model.nodes[node].state)
					if managersAway != {} {
						anyNode, here = node, &model.nodes[node].state
						break
					}
				}
			}
			thieves := People{.D2}
			away: People
			for number in 0 ..< readers {
				who := Who(int(Who.Mallory1) + number)
				if roomHas(here, who) {
					thieves += {who}
				}
				if int(who) not_in here.members {
					away += {who}
				}
			}
			thief := roomPick(random, thieves)
			what := deviceTestFraction(random)
			if managersAway != {} {
				thief = roomPick(random, managersAway)
				what *= 0.55
			}
			if what < 0.40 && readers < 4 {
				reader := Who(int(Who.Mallory1) + readers)
				readers += 1
				roomAppend(model, anyNode, .Add, reader, thief)
			} else if what < 0.55 && away != {} {
				// Also herself.
				roomAppend(model, anyNode, .Add, roomPick(random, away), thief)
			} else if what < 0.70 && thieves != {.D2} {
				manager := roomPick(random, thieves - {.D2})
				roomAppend(model, anyNode, .AddManager, manager, thief)
			} else if what < 0.76 {
				roomAppend(model, anyNode, .RemoveManager, .Alice, thief)
			} else if what < 0.80 && thieves != {.D2} {
				// By themselves, or by D2: who left is not taken out.
				reader := roomPick(random, thieves - {.D2})
				if thief == .D2 {
					roomAppend(model, anyNode, .Remove, reader, .D2)
				} else {
					roomAppend(model, anyNode, .Leave, reader, reader)
				}
			} else if what < 0.90 {
				roomAppend(model, anyNode, .Leave, .Alice, .D2)
			} else if thief != .D2 {
				roomAppend(model, anyNode, .Remove, .Alice, thief)
			}
		case kind < 0.22:
			if step > removal && !neverWrites {
				roomAppendSetDevices(model, anyNode, deviceTestBelow(random, 5) > 0)
			}
		case kind < 0.24:
			if step > theft && !neverTakesOut {
				if roomAppend(model, anyNode, .Remove, .Alice, .Server) < 0 {
					roomAppend(model, anyNode, .RemoveManager, .Alice, .Server)
				}
			}
		case kind < 0.27 && step > removal:
			// Somebody with a session of Alice's, about anybody. The day may be made up.
			everybody: People
			for who in Who {
				everybody += int(who) in here.members ? {who} : {}
			}
			if everybody & READERS != {} && deviceTestBelow(random, 3) > 0 {
				everybody &= READERS
			}
			since := deviceTestBelow(random, 2) == 0 ? 1 : model.stolenAt
			_, failed := roomHelp(model, anyNode, roomPick(random, everybody), since, true)
			failures += failed
		case kind < 0.36:
			member := clientOf(model, deviceTestBelow(random, 3) == 0 ? .Carol : .Bob)
			if member.who == .Bob && int(Who.Alice) not_in member.state.members {
				// Bob names the newest list that he knows.
				roomAppend(model, member.node, .Add, .Alice, .Bob, member.knows)
			} else {
				roomGoodFaith(model, member, readers, &guests)
			}
		case kind < 0.42 && client.who in ALICES_DEVICES && roomToUndo(model, client) != {}:
			_, failed := roomUndo(model, client, true)
			failures += failed
		case kind < 0.62 && len(model.nodes[client.node].children) > 0:
			next := model.nodes[client.node].children[:]
			roomAdvance(model, client, next[deviceTestBelow(random, len(next))])
		case kind < 0.66 && step > removal:
			roomLearn(model, client) // through a direct message, a call or another server
		case kind < 0.82:
			failures += roomSeal(model, client, &wire)
		case len(wire) > 0:
			roomReceive(model, client, &wire[deviceTestBelow(random, len(wire))])
		}
		free_all(context.temp_allocator)
	}

	// Whatever branch D1 gets to see, at any version.
	reader := roomClientMake(model, .D1)
	reader.knows, reader.askFrom = true, 0
	for &node, index in model.nodes {
		reader.node, reader.state = index, node.state
		doubt := roomDoubts(model, &reader)
		for who in READERS {
			isThere := int(who) in node.state.members && who not_in node.legit.members
			hasRole := int(who) in node.state.managers && who not_in node.legit.managers
			if (isThere && who not_in doubt.letIn) || (hasRole && who not_in doubt.madeManager) {
				failures += {.NotAsked}
			}
		}
	}

	// The server turns honest on the branch that D1 follows: everybody gets the list and the log.
	log := clientOf(model, .D1).node
	if index := roomAppendSetDevices(model, log, kept = false); index >= 0 {
		log = index
	}
	append(&model.clients, roomClientMake(model, .Erin))
	for index := 0; index < len(model.clients); {
		client := &model.clients[index]
		_, sameBranch := roomSince(model, log, client.node)
		if client.failed || !sameBranch {
			ordered_remove(&model.clients, index) // the room stops there
			continue
		}
		roomLearn(model, client)
		roomAdvance(model, client, log)
		// Alice's own devices may still have to wait for an undo, nobody else for anything.
		if client.who not_in ALICES_DEVICES {
			failures += roomWaits(model, client) ? {.StillWaiting} : {}
		}
		index += 1
	}
	// Then everything is repaired: by D1, or the server for her, else by Bob, the other manager.
	repairer := roomClientMake(model, .D1)
	roomLearn(model, &repairer)
	roomAdvance(model, &repairer, log)
	repairer.askFrom = 0
	for {
		doubt := roomDoubts(model, &repairer)
		if doubt == {} {
			break
		}
		index, failed := roomUndo(model, &repairer, false)
		failures += failed
		state := &model.nodes[log].state
		guests := doubt.letIn - doubt.madeManager
		if index < 0 && guests != {} && int(Who.Alice) in state.members {
			// A manager who is not asked about has the role from an honest one: that is for Bob.
			who := roomFirst(guests)
			byD2 := model.nodes[roomLastAdd(model, log, who)].signer == .D2
			failures += byD2 && int(who) not_in state.managers ? {.NotHelped} : {}
		}
		if index < 0 && doubt.madeManager != {} {
			who := roomFirst(doubt.madeManager)
			index = roomAppend(model, log, .RemoveManager, who, .Bob, true, false)
		} else if index < 0 {
			who := roomFirst(doubt.letIn)
			index = roomAppend(model, log, .Remove, who, .Bob, true, false)
			failures += roomTookOut(model, log, who)
		}
		assert(index >= 0, "expected Bob to be able to take anybody out")
		events.undone += 1
		log = index
		roomAdvance(model, &repairer, log)
	}
	if int(Who.Alice) not_in model.nodes[log].state.members {
		events.addedAgain += 1
		log = roomAppend(model, log, .Add, .Alice, .Bob, true, false)
		assert(log >= 0, "expected Bob to add Alice")
	}
	views, viewCount := People{}, 0
	for &client in model.clients {
		roomAdvance(model, &client, log)
		failures += roomWaits(model, &client) ? {.StillWaiting} : {}
		if !roomMaySeal(model, &client) {
			continue
		}
		view := roomChain(model, &client)
		failures += viewCount > 0 && view != views ? {.OtherRecipients} : {}
		failures += roomThiefsReaders(model, log, view) != {} ? {.ReaderLeft} : {}
		views = view
		viewCount += 1
	}

	// Somebody who gets the whole log now is told the same by it.
	whole := make([dynamic][]u8)
	for data in roomFirstEntries(model) {
		append(&whole, data)
	}
	entries, _ := roomSince(model, log, 0)
	for index in entries {
		append(&whole, model.nodes[index].data)
	}
	state, replayErr, _ := replayRoomLogDevices(
		DEVICE_TEST_ROOM_ID,
		whole[:],
		roomContext(world),
	)
	assert(replayErr == .None, fmt.tprintf("expected the whole log to replay, got %v", replayErr))
	last := &model.nodes[log].state
	assert(RoomLogState_head(state) == RoomLogState_head(last^), "expected the same head")
	assert(
		slice.equal(state.devices[int(Who.Alice)][:], last.devices[int(Who.Alice)][:]),
		"expected the same devices",
	)
	return
}

@(private = "file")
roomFirstEntries :: proc(model: ^RoomModel) -> [][]u8 {
	for first in model.world.first {
		if hashRoomLogEntry(first[len(first) - 1]) == model.nodes[0].state.headHash {
			return first[:]
		}
	}
	return nil
}

@(private = "file")
roomModelCheck :: proc(
	name: string,
	rules: RoomRules,
	expected: Maybe(RoomFailure),
	firstSeed := u64(0),
) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil, "expected an arena")
	defer virtual.arena_destroy(&arena)
	world := new(RoomWorld, virtual.arena_allocator(&arena))
	{
		context.allocator = virtual.arena_allocator(&arena)
		world.server = deviceTestKey("server").public
		for &key, who in world.keys {
			key = deviceTestKey(fmt.tprintf("model-%v", who))
		}
		alice := world.keys[.Alice]
		for &list, index in world.lists {
			made := deviceTestList(
				alice,
				u64(100 + index),
				{alice.device, 1, 2},
				{world.keys[.D1].device, 1, 0},
				{world.keys[.D2].device, 1, index == 0 ? 0 : 100},
				{world.keys[.D3].device, 1, 0},
			)
			list = slice.clone(made)
			world.names[index] = deviceTestNames(list)
			world.hashes[index] = hashDeviceList(list)
		}
		for &entries, index in world.first {
			entries = make([dynamic][]u8)
			state := RoomLogDeviceState_init(DEVICE_TEST_ROOM_ID)
			managers := make([]RoomLogManager, 1 + index)
			managers[0] = {int(Who.Bob), world.keys[.Bob].public}
			if index == 1 {
				managers[1] = {int(Who.Alice), alice.public}
			}
			for target in ([?]Who{.Bob, .Alice, .Carol, .Dave}) {
				action := target == .Bob ? RoomLogAction.Create : .Add
				data := roomEntry(world, &state, action, target, .Bob, false, 1, managers)
				_, err := RoomLogDeviceState_apply(&state, data, roomContext(world))
				assert(err == .None, fmt.tprintf("%v of %v: %v", action, target, err))
				append(&entries, data)
			}
		}
	}
	events: RoomEvents
	modelCheck(name, world, rules, &events, roomModelRun, expected, firstSeed)
	assert(
		expected != nil ||
		(events.sealed > 0 &&
				events.waits > 0 &&
				events.branches > 0 &&
				events.undone > 0 &&
				events.readBeforeUndo > 0 &&
				events.notHeard > 0 &&
				events.addedAgain > 0 &&
				events.refusedEntries > 0 &&
				events.rolesGiven > 0 &&
				events.letInAgain > 0 &&
				events.helped > 0 &&
				events.notHelped > 0),
		fmt.tprintf("expected every kind of event: %v", events),
	)
}

@(test)
testDeviceModelRooms :: proc(t: ^testing.T) {
	_ = t
	roomModelCheck("rooms: the design", {}, nil)
}

@(test)
testDeviceModelRoomsNeedNewChain :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{oldChainStays = true}
	roomModelCheck("rooms: the old chain stays in use", rules, .SealedForRemoved, 3)
}

@(test)
testDeviceModelRoomsNeedWaiting :: proc(t: ^testing.T) {
	_ = t
	roomModelCheck("rooms: no waiting", {neverWait = true}, .SealedWhileItSigns, 4)
}

@(test)
testDeviceModelRoomsNeedWaitingForItsOwn :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{notForItsOwn = true}
	roomModelCheck("rooms: no waiting for the removed device's own", rules, .SealedWhileItSigns, 16)
}

@(test)
testDeviceModelRoomsNeedAnEndWithoutTheLog :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{onlyLogEndsWait = true}
	roomModelCheck("rooms: the wait ends only with the log", rules, .StillWaiting, 22)
}

@(test)
testDeviceModelRoomsNeedUndoFirst :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{sealBeforeUndo = true}
	roomModelCheck("rooms: Alice's devices seal before the undo", rules, .SealedByAlice, 1)
}

@(test)
testDeviceModelRoomsNeedTheChainOfAdds :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{noChainOfAdds = true}
	roomModelCheck("rooms: only those whom D2 let in itself", rules, .NotAsked)
}

@(test)
testDeviceModelRoomsNeedEveryQuestion :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{askOnlyNew = true}
	roomModelCheck("rooms: only what the device had not seen", rules, .SealedByAlice, 1)
}

// A role in good faith: Bob makes Mallory a manager, who lets others in as one, or herself again.
@(test)
testDeviceModelRoomsNeedTheRolesOfGuests :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{rolesNotAsked = true}
	roomModelCheck("rooms: a guest's role is not asked about", rules, .NotAsked)
}

// Mallory leaves by herself, and Bob gives her a role after that.
@(test)
testDeviceModelRoomsNeedTheRolesOfThoseWhoLeft :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{guestsMayLeave = true}
	roomModelCheck("rooms: whom D2 let in and who left is no guest", rules, .NotAsked, 197)
}

@(test)
testDeviceModelRoomsNeedTheRightThatWasUsed :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{askAsMembers = true}
	roomModelCheck("rooms: a manager by D2 counts only as a member", rules, .NotAsked, 47)
}

// Bob lets Mallory in again who was taken out, and Alice's devices would never let that be.
@(test)
testDeviceModelRoomsNeedTheLastEntry :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{inForGood = true}
	roomModelCheck("rooms: whom D2 let in stays its guest", rules, .TookOutHonest, 120)
}

@(test)
testDeviceModelRoomsNeedTheNewestAdd :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{helpAnyAdd = true}
	roomModelCheck("rooms: help against any Add by D2", rules, .TookOutHonest, 539)
}

@(test)
testDeviceModelRoomsNeedHelpWithoutManagers :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{helpManagers = true}
	roomModelCheck("rooms: help against managers", rules, .HelpedAgainstManager, 212)
}

@(test)
testDeviceModelRoomsNeedTheServersClock :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{helpByEntries = true}
	roomModelCheck("rooms: help by the dates in the entries", rules, .NotHelped, 4)
}

@(test)
testDeviceModelRoomsNeedTheDay :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{helpBeforeDay = true}
	roomModelCheck("rooms: help from before the day", rules, .HelpedTooFar, 2)
}

@(test)
testDeviceModelRoomsNeedThe90Days :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{helpForEver = true}
	roomModelCheck("rooms: help from any day on", rules, .HelpedTooFar, 220)
}

@(test)
testDeviceModelRoomsNeedTheLogHash :: proc(t: ^testing.T) {
	_ = t
	rules := RoomRules{noLogHash = true}
	roomModelCheck("rooms: nobody compares the log's hash", rules, .SealedAfterAlice, 85)
}
