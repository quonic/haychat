package client

import "../common"
import crypto_hash "core:crypto/hash"
import "core:slice"
import "core:time"

// What this account's computers tell each other (#86 package MD6, protocol 59,
// docs/plan/2026-12-24-multi-device.md, sections 11.4 and 12.2). This file knows what there is to
// say and who has it. own_messages_send.odin sends it, own_messages_receive.odin takes in what the
// others say, and common/own_device_messages.odin has the items.
//
// - What there is to say is made from the key stores, the config and account.dat
//   (own_messages_facts.odin), or it was queued (State_queueOwnItem). Every entry has a number. A
//   change gives the entry a new, higher one.
// - Of each other device on each server there is a cursor: the server has stored for it everything
//   up to that number. So what is still to be sent needs no list of its own, nothing is sent before
//   it is on this computer's disk, and an entry that changed twice while there was no connection
//   goes out once.
// - A device without a cursor is new. It gets everything, in parts that say so (SetPart).
// - Everything goes through every server that both devices are on, because one of them may hold it
//   back. Taking it twice does nothing.
// - What another device said is passed on to those that it cannot reach itself. Once it is removed,
//   its messages are gone, and everybody who is left tells the others everything once more.
// - An account with one computer has no cursor, no file and sends nothing.
//
// The file, own-messages.dat among the key stores, has the numbers, the cursors and what was
// queued. What was made from the key stores is in there as a hash only. Without the file, or with
// one that does not read, everything is told again. That does no harm, and so the file is written
// after what it speaks of, and flushed only while something that was queued is in it. It belongs to
// one computer: a profile that was copied or restored starts a new one, and one whose computer got
// another key with the account's passphrase goes on with it (OwnMessages_followOwnKey).

OWN_MESSAGES_FILE_NAME :: "own-messages.dat"
OWN_MESSAGES_SAVE_INTERVAL_MS :: 1_000
OWN_MESSAGES_READ_AGAIN_MS :: 2_000

// Room for the part of a set beside every item.
@(private = "file")
OWN_SET_PART_ITEM_SIZE :: common.OWN_ITEM_HEADER_SIZE + common.OWN_SET_PART_SIZE
OWN_TOLD_MAX_BYTES :: common.OWN_ITEM_MAX_BYTES - OWN_SET_PART_ITEM_SIZE

// How long something that is only for the devices of that moment waits for one of them. The server
// keeps a message no longer either.
OWN_QUEUED_ONCE_SECONDS :: common.OWN_DEVICE_MESSAGE_DAYS_MAX * 24 * 60 * 60

// A device may ask for everything again this often.
OWN_EVERYTHING_INTERVAL_SECONDS :: 60 * 60
// How long a computer that hears of the account's passphrase waits for the locked key by itself.
OWN_KEY_PATIENCE_MS :: 60_000
// How long a computer that asked the others for the locked key does not do so again. The servers
// keep the question that long for a computer that is off.
OWN_KEY_ASK_SECONDS :: common.OWN_DEVICE_MESSAGE_DAYS_MAX * 24 * 60 * 60

// The kinds of items that this build understands. One that is new after an update may have been
// skipped before it, so the others are asked for everything again.
OWN_KINDS_KNOWN :: bit_set[common.OwnItemKind;u64] {
	.SetPart,
	.SendEverything,
	.Contact,
	.RoomHead,
	.DeviceName,
	.LockedAccountKey,
	.RemovedDeviceAnswers,
}

OwnDigest :: distinct [16]u8

// Urgent items have their own messages and cursors: the server keeps room for them
// (common/own_device_protocol.odin).
OwnMessageLane :: enum u8 {
	News,
	Urgent,
}

// Something the others are to have.
OwnTold :: struct {
	kind:     common.OwnItemKind,
	subject:  OwnDigest, // what it is about: one entry for each
	digest:   OwnDigest, // of the content
	number:   u64,
	// Owned. nil for one from the file that was made from the key stores, until it is made again.
	content:  []u8,
	// State_queueOwnItem's, which the file has in full.
	isQueued: bool,
	once:     bool,
	queuedAt: i64, // Unix seconds
	// Whom it is for; none: all of them, also one that is added later.
	devices:  [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.DevicePublicKeyBytes,
	// OwnMessages_retell.
	seen:     bool,
}

// What the server serverKey has for the device deviceKey.
OwnRoute :: struct {
	serverKey: common.IdentityPublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
	told:      [OwnMessageLane]u64,
	// While the device is getting everything: the set's name, else 0, and the next part.
	set:       u64,
	nextPart:  int,
	// In memory only: the server has no room for it until then (State_e2eeNowMS).
	fullUntil: [OwnMessageLane]i64,
}

// What is remembered of a device whichever server it is on.
OwnPeerDevice :: struct {
	deviceKey:    common.DevicePublicKeyBytes,
	// When it last asked for everything, by its own clock, and when it was last told everything
	// (Unix seconds).
	askedAt:      u64,
	everythingAt: i64,
	// It asked again too soon.
	isDue:        bool,
}

OwnMessages :: struct {
	isLoaded:   bool,
	path:       string, // owned; empty: in memory only
	// The file is there and could not be read: when it is tried again. 0: that has not happened.
	readNextMS: i64,
	// From here on in the file.
	deviceKey:  common.DevicePublicKeyBytes,
	kinds:      bit_set[common.OwnItemKind;u64],
	number:     u64, // the highest one given
	servers:    [dynamic]common.IdentityPublicKeyBytes, // that this computer is on
	told:       [dynamic]OwnTold, // by number
	devices:    [dynamic]OwnPeerDevice,
	routes:     [dynamic]OwnRoute,
	// The file does not have all of this yet, and when it was last written.
	isChanged:  bool,
	savedMS:    i64,
	// The disk did not take it: when it is tried again, and the pause before that.
	saveNextMS: i64,
	saveWaitMS: i64,
	// When the key stores and the config are looked through for something new; 0: nothing changed.
	contactsMS: i64,
	headsMS:    i64,
	// The locked account key that the others are told, zero for none, and whether that was looked
	// at since the file was read (State_retellLockedKey).
	lockedKey:  LockedAccountKey,
	knowsKey:   bool,
	// The others are told of the lost computers and of the answers about them as they are now. That
	// is looked at when the file was read, and after each change (State_retellLost).
	knowsLost:  bool,
	// Those that came with the messages that are being read (State_takeHeardKeys).
	heardKeys:  [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]OwnHeardKey,
	// The account has a passphrase and this computer no locked key: when it asks the others for it
	// (0: it lacks none), and whether it did in this run.
	askForKeyMS: i64,
	askedForKey: bool,
	// Room heads that other devices named, by room: what is the same here is not told back.
	heardHeads: map[OwnDigest]OwnHeardHead,
	// What came of each device's sets in this run.
	sets:       [dynamic]OwnSetRead,
	nextMS:     i64, // State_ownMessagesTick
	sessions:   [dynamic]OwnMessageSession,
}

OwnTold_deinit :: proc(told: ^OwnTold) {
	delete(told.content)
	told^ = {}
}

OwnMessages_deinit :: proc(own: ^OwnMessages) {
	for &told in own.told {
		OwnTold_deinit(&told)
	}
	for &session in own.sessions {
		OwnMessageSession_deinit(&session)
	}
	delete(own.path)
	delete(own.servers)
	delete(own.told)
	delete(own.devices)
	delete(own.routes)
	delete(own.heardHeads)
	delete(own.sets)
	delete(own.sessions)
	own^ = {}
}

// ── What there is to say ─────────────────────────────────────────

// Hands an item to the account's other devices: to those in devices, or without any to all of them,
// also to one that is added later. subject says what the item is about: it takes the place of an
// earlier one of the same kind and subject. once: it is for the devices of this moment, and
// forgotten when they all have it, at the latest after a month. It is kept over a restart, and goes
// out through every server that both computers are on.
//
// False when it could not be stored. Nothing is sent then, and the caller may try again. The
// receiving side is State_receiveOwnItem.
State_queueOwnItem :: proc(
	state: ^State,
	item: common.OwnItem,
	subject: []u8,
	devices: []common.DevicePublicKeyBytes = nil,
	once := false,
) -> bool {
	own := State_ownMessages(state) or_return
	if len(item.content) > OWN_TOLD_MAX_BYTES ||
	   len(devices) > common.OWN_DEVICE_RECIPIENTS_MAX {
		return false
	}
	told := OwnTold {
		kind     = item.kind,
		subject  = ownDigest(item.kind, subject),
		digest   = ownDigest(item.kind, item.content),
		isQueued = true,
		once     = once,
		queuedAt = e2eeNowUnix(),
	}
	append(&told.devices, ..devices)
	if once && len(devices) == 0 {
		others: [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.DevicePublicKeyBytes
		State_ownOtherDevices(state, &others)
		if len(others) == 0 {
			return true
		}
		told.devices = others
	}
	before: OwnTold
	place := -1
	for &other, index in own.told {
		if other.kind != item.kind || other.subject != told.subject {
			continue
		}
		if other.isQueued && other.digest == told.digest && !once &&
		   slice.equal(other.devices[:], told.devices[:]) {
			return true
		}
		before, place = other, index
		ordered_remove(&own.told, index)
		break
	}
	told.content = slice.clone(item.content)
	own.number += 1
	told.number = own.number
	append(&own.told, told)
	wasChanged := own.isChanged
	if !State_ownMessagesSave(state) {
		// What is not on the disk is not sent. What it was to replace is there, and still counts.
		OwnTold_deinit(&told)
		pop(&own.told)
		own.number -= 1
		if place >= 0 {
			inject_at(&own.told, place, before)
		}
		own.isChanged = wasChanged
		return false
	}
	OwnTold_deinit(&before)
	own.nextMS = 0
	return true
}

ownDigest :: proc(kind: common.OwnItemKind, parts: ..[]u8) -> (digest: OwnDigest) {
	state: crypto_hash.Context
	crypto_hash.init(&state, .SHA256)
	crypto_hash.update(&state, {u8(kind)})
	for part in parts {
		crypto_hash.update(&state, part)
	}
	hash: [32]u8
	crypto_hash.final(&state, hash[:])
	copy(digest[:], hash[:])
	return
}

OwnTold_lane :: proc(told: OwnTold) -> OwnMessageLane {
	return common.OwnItemKind_isUrgent(told.kind) ? .Urgent : .News
}

@(private = "file")
OwnTold_isFor :: proc(told: ^OwnTold, deviceKey: common.DevicePublicKeyBytes) -> bool {
	return len(told.devices) == 0 || slice.contains(told.devices[:], deviceKey)
}

// Begins a new state of everything that was made from the key stores or the config and is one of
// kinds: OwnMessages_tell each of it, then OwnMessages_retellEnd.
OwnMessages_retell :: proc(
	own: ^OwnMessages,
	kinds: bit_set[common.OwnItemKind;u64],
) -> OwnRetelling {
	retelling := OwnRetelling {
		kinds  = kinds,
		number = own.number,
		places = make(map[OwnDigest]int, context.temp_allocator),
	}
	for &told, index in own.told {
		if !told.isQueued && told.kind in kinds {
			told.seen = false
			retelling.places[told.subject] = index
		}
	}
	return retelling
}

OwnRetelling :: struct {
	kinds:  bit_set[common.OwnItemKind;u64],
	number: u64, // the highest before it
	places: map[OwnDigest]int, // in told, by subject
}

OwnMessages_tell :: proc(
	own: ^OwnMessages,
	retelling: ^OwnRetelling,
	kind: common.OwnItemKind,
	subject: OwnDigest,
	content: []u8,
) {
	digest := ownDigest(kind, content)
	index, isKnown := retelling.places[subject]
	if !isKnown {
		append(&own.told, OwnTold{kind = kind, subject = subject})
		index = len(own.told) - 1
		retelling.places[subject] = index
	}
	told := &own.told[index]
	told.seen = true
	if isKnown && told.digest == digest {
		if told.content == nil {
			told.content = slice.clone(content)
		}
		return
	}
	delete(told.content)
	told.content = slice.clone(content)
	told.digest = digest
	own.number += 1
	told.number = own.number
}

// Drops what is not so any more. heardFrom: what is new came from this device, and whoever it can
// tell itself is not told it once more (State_ownDeviceReaches).
OwnMessages_retellEnd :: proc(
	state: ^State,
	retelling: OwnRetelling,
	heardFrom: Maybe(common.DevicePublicKeyBytes) = nil,
) {
	own := &state.ownMessages
	#reverse for &told, index in own.told {
		if !told.isQueued && told.kind in retelling.kinds && !told.seen {
			OwnTold_deinit(&told)
			ordered_remove(&own.told, index)
			own.isChanged = true
		}
	}
	if own.number == retelling.number {
		return
	}
	own.isChanged = true
	own.nextMS = 0
	if from, isHeard := heardFrom.?; isHeard {
		// What is retold together goes the same way.
		lane := OwnMessageLane.News
		for kind in retelling.kinds {
			lane = common.OwnItemKind_isUrgent(kind) ? .Urgent : lane
		}
		for &route in own.routes {
			if !OwnMessages_lacks(own, route, lane, retelling.number) &&
			   State_ownDeviceReaches(state, from, route.deviceKey) {
				route.told[lane] = own.number
			}
		}
	}
	slice.sort_by(own.told[:], proc(a, b: OwnTold) -> bool {
		return a.number < b.number
	})
}

// Whether there is something in the lane that the server does not have for the route's device yet,
// numbered up to upTo.
OwnMessages_lacks :: proc(
	own: ^OwnMessages,
	route: OwnRoute,
	lane: OwnMessageLane,
	upTo := max(u64),
) -> bool {
	if route.set != 0 && lane == .News {
		return true // its last part is still to come
	}
	for &told in own.told {
		if told.number > route.told[lane] &&
		   told.number <= upTo &&
		   OwnTold_lane(told) == lane &&
		   OwnTold_isFor(&told, route.deviceKey) {
			return true
		}
	}
	return false
}

// Writes what the route's device lacks in the lane into items, as much as fits, and as part of a
// set the part. told is the route's cursor once the server has the message. isLast: nothing of the
// lane is left then.
OwnMessages_fill :: proc(
	own: ^OwnMessages,
	route: OwnRoute,
	lane: OwnMessageLane,
	items: ^common.OwnItemsWriter,
) -> (
	upTo: u64,
	isLast: bool,
) {
	upTo = route.told[lane]
	isSet := lane == .News && route.set != 0
	buffer := items.buffer
	if isSet {
		items.buffer = buffer[:len(buffer) - OWN_SET_PART_ITEM_SIZE]
	}
	isLast = true
	for &told in own.told {
		if told.number <= upTo || OwnTold_lane(told) != lane {
			continue
		}
		if OwnTold_isFor(&told, route.deviceKey) &&
		   !common.OwnItemsWriter_add(items, {told.kind, told.content}) {
			isLast = false
			break
		}
		upTo = told.number
	}
	items.buffer = buffer
	if isSet {
		content: [common.OWN_SET_PART_SIZE]u8
		part := common.OwnSetPart {
			set    = route.set,
			index  = route.nextPart,
			isLast = isLast,
		}
		common.OwnItemsWriter_add(items, {.SetPart, common.encodeOwnSetPart(part, content[:])})
	}
	return upTo, isLast
}

// Whether two devices get the same from OwnMessages_fill up to the number upTo.
OwnMessages_lackTheSame :: proc(
	own: ^OwnMessages,
	a, b: OwnRoute,
	lane: OwnMessageLane,
	upTo: u64,
) -> bool {
	if a.set != 0 || b.set != 0 || a.told[lane] != b.told[lane] {
		return false
	}
	for &told in own.told {
		if told.number > a.told[lane] &&
		   told.number <= upTo &&
		   OwnTold_lane(told) == lane &&
		   OwnTold_isFor(&told, a.deviceKey) != OwnTold_isFor(&told, b.deviceKey) {
			return false
		}
	}
	return true
}

// ── Devices ──────────────────────────────────────────────────────

// The route to a device that counts, made when it is new. Valid until the next one is made.
OwnMessages_route :: proc(
	own: ^OwnMessages,
	serverKey: common.IdentityPublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
) -> ^OwnRoute {
	for &route in own.routes {
		if route.serverKey == serverKey && route.deviceKey == deviceKey {
			return &route
		}
	}
	append(&own.routes, OwnRoute{serverKey = serverKey, deviceKey = deviceKey})
	route := &own.routes[len(own.routes) - 1]
	OwnRoute_restart(route)
	device := OwnMessages_device(own, deviceKey)
	device.everythingAt = e2eeNowUnix()
	own.isChanged = true
	return route
}

// The device gets everything through this route, whatever it had.
OwnRoute_restart :: proc(route: ^OwnRoute) {
	route.told = {}
	route.nextPart = 0
	name: [8]u8
	for route.set = 0; route.set == 0; route.set = transmute(u64)name {
		if !common.generateRandomBytes(name[:]) {
			// The name only has to be another one than the last.
			name = transmute([8]u8)time.time_to_unix_nano(time.now())
		}
	}
}

OwnMessages_device :: proc(
	own: ^OwnMessages,
	deviceKey: common.DevicePublicKeyBytes,
) -> ^OwnPeerDevice {
	for &device in own.devices {
		if device.deviceKey == deviceKey {
			return &device
		}
	}
	append(&own.devices, OwnPeerDevice{deviceKey = deviceKey})
	return &own.devices[len(own.devices) - 1]
}

// A device asked for everything at askedAt, by its clock. The same request comes through every
// server. One that asks again within the hour gets it when that is over.
OwnMessages_everythingAsked :: proc(
	own: ^OwnMessages,
	deviceKey: common.DevicePublicKeyBytes,
	askedAt: u64,
) {
	device := OwnMessages_device(own, deviceKey)
	if askedAt <= device.askedAt {
		return
	}
	device.askedAt = askedAt
	device.isDue = true
	own.isChanged = true
	own.nextMS = 0
}

@(private = "file")
OwnMessages_startDueSets :: proc(own: ^OwnMessages) {
	now := e2eeNowUnix()
	for &device in own.devices {
		// A clock that was set back does not hold it up for longer.
		since := now - device.everythingAt
		if !device.isDue || (since >= 0 && since < OWN_EVERYTHING_INTERVAL_SECONDS) {
			continue
		}
		OwnMessages_tellEverything(own, &device)
	}
}

@(private = "file")
OwnMessages_tellEverything :: proc(own: ^OwnMessages, device: ^OwnPeerDevice) {
	device.isDue = false
	device.everythingAt = e2eeNowUnix()
	own.isChanged = true
	for &route in own.routes {
		if route.deviceKey == device.deviceKey {
			OwnRoute_restart(&route)
		}
	}
}

// Forgets devices that were removed, routes to those that do not count any more, servers that are
// not in the profile, and what was said to everybody that it was for. Asks for everything when this
// computer is on another server than before, or knows new kinds of items: what the others said of
// them was not kept. The same when it lacks the locked account key, because they all have it
// (State_lacksLockedKey).
State_ownMessagesTidy :: proc(state: ^State) {
	own := &state.ownMessages
	servers := make([dynamic]common.IdentityPublicKeyBytes, 0, 8, context.temp_allocator)
	for e2ee in state.e2ee {
		if e2ee.store.loaded {
			append(&servers, e2ee.store.serverPublicKey)
		}
	}
	isNew := own.kinds < OWN_KINDS_KNOWN
	for server in servers {
		isNew ||= len(own.servers) > 0 && !slice.contains(own.servers[:], server)
	}
	lacksKey := State_lacksLockedKey(state)
	if !slice.equal(own.servers[:], servers[:]) || isNew || lacksKey {
		if (!isNew && !lacksKey) || State_askForEverything(state) {
			clear(&own.servers)
			append(&own.servers, ..servers[:])
			own.kinds = OWN_KINDS_KNOWN
			own.isChanged = true
			if lacksKey {
				own.askedForKey = true
				state.config.passphrase_seek_after = e2eeNowUnix() + OWN_KEY_ASK_SECONDS
				State_saveConfig(state)
			}
		}
	}
	OwnMessages_startDueSets(own)
	OwnMessages_tidy(state, servers[:])
}

// Whether to ask the others for the locked account key now, once in a run. account.dat was lost. Or
// the lists say that the account has a passphrase, and this computer still has none after a while:
// its folder was put back from before the passphrase, and the others do not know that. The lists
// say the same when another device took the first computer's place before there were passphrases.
// Then nobody has a locked key, so in that case this waits OWN_KEY_ASK_SECONDS between two
// questions, also over a restart.
@(private = "file")
State_lacksLockedKey :: proc(state: ^State) -> bool {
	own := &state.ownMessages
	known := State_ownDeviceLists(state)
	account := common.DevicePublicKeyBytes(known.accountKey)
	isReplaced := common.KnownDeviceLists_currentDevice(known, account) != account
	isLocked := Config_isLocked(state.config)
	// The one that waits for the user's answer, or was refused, is what the others have.
	_, answer := Config_offeredKey(state.config)
	isOffered := answer != .None && !isLocked
	if state.config.lockedKey != {} || isOffered || !(isLocked || isReplaced) {
		own.askForKeyMS = 0
		return false
	}
	nowMS := State_e2eeNowMS(state)
	if own.askForKeyMS == 0 {
		// The lists come before the locked key when the passphrase was just set.
		own.askForKeyMS = nowMS + (isLocked ? 0 : OWN_KEY_PATIENCE_MS)
	}
	if own.askedForKey || nowMS < own.askForKeyMS {
		return false
	}
	// A date that is further away is from a clock that was wrong.
	wait := state.config.passphrase_seek_after - e2eeNowUnix()
	return isLocked || wait <= 0 || wait > OWN_KEY_ASK_SECONDS
}

// This computer went by the account key, and has the key deviceKey in its place since the account
// got its passphrase: it goes on with what it had to say. False when own is another computer's.
//
// The routes begin anew. With the account key's entry the servers have deleted what it had sent and
// nobody had fetched, and which messages those were is not known here. So every other computer is
// told everything once more, which happens once to an account.
OwnMessages_followOwnKey :: proc(
	own: ^OwnMessages,
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	known := State_ownDeviceLists(state)
	if common.KnownDeviceLists_currentDevice(known, own.deviceKey) != deviceKey {
		return false
	}
	own.deviceKey = deviceKey
	clear(&own.routes)
	for &session in own.sessions {
		session.sending = {} // the answer is about what is deleted now
	}
	own.isChanged = true
	own.nextMS = 0
	return true
}

// The same for another computer that went by the account key. What it had told is not gone with the
// key, because it tells everybody everything itself (OwnMessages_followOwnKey). So the others that
// are left do not have to.
@(private = "file")
OwnMessages_followAccountKey :: proc(own: ^OwnMessages, known: ^common.KnownDeviceLists) {
	account := common.DevicePublicKeyBytes(known.accountKey)
	current := common.KnownDeviceLists_currentDevice(known, account)
	if current == account || current == own.deviceKey {
		return
	}
	#reverse for &device, index in own.devices {
		if device.deviceKey != account {
			continue
		}
		isThere := false
		for other in own.devices {
			isThere ||= other.deviceKey == current
		}
		if isThere {
			unordered_remove(&own.devices, index)
		} else {
			device.deviceKey = current
		}
		own.isChanged = true
	}
	for &told in own.told {
		if index, isFor := slice.linear_search(told.devices[:], account); isFor {
			told.devices[index] = current
			own.isChanged = true
		}
	}
}

@(private = "file")
OwnMessages_tidy :: proc(state: ^State, servers: []common.IdentityPublicKeyBytes) {
	own := &state.ownMessages
	OwnMessages_followAccountKey(own, State_ownDeviceLists(state))
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := State_activeDevices(state, &buffer)
	isActive :: proc(active: []common.DeviceEntry, key: common.DevicePublicKeyBytes) -> bool {
		for device in active {
			if device.deviceKey == key {
				return true
			}
		}
		return false
	}
	#reverse for route, index in own.routes {
		if !isActive(active, route.deviceKey) || !slice.contains(servers, route.serverKey) {
			unordered_remove(&own.routes, index)
			own.isChanged = true
		}
	}
	isRemoved := false
	listed := State_ownDeviceLists(state).devices
	#reverse for device, index in own.devices {
		if isActive(active, device.deviceKey) {
			continue
		}
		// One that is on the list and only does not count, because there are more than five, stays
		// until it is removed.
		isForgotten := true
		for entry in listed {
			if entry.deviceKey == device.deviceKey {
				isForgotten = entry.removedAt != 0
				isRemoved ||= isForgotten
			}
		}
		if isForgotten {
			unordered_remove(&own.devices, index)
			own.isChanged = true
		}
	}
	if isRemoved {
		// What it told this computer was not passed on to those that it reached itself, and the
		// server has deleted what it had sent them.
		for &device in own.devices {
			OwnMessages_tellEverything(own, &device)
		}
	}
	now := e2eeNowUnix()
	#reverse for &told, index in own.told {
		if !told.once {
			continue
		}
		isTold := true
		for deviceKey in told.devices {
			reached := false
			for route in own.routes {
				if route.deviceKey == deviceKey {
					reached = true
					isTold &&= route.told[OwnTold_lane(told)] >= told.number
				}
			}
			isTold &&= reached || !isActive(active, deviceKey)
		}
		if isTold || abs(now - told.queuedAt) > OWN_QUEUED_ONCE_SECONDS {
			OwnTold_deinit(&told)
			ordered_remove(&own.told, index)
			own.isChanged = true
		}
	}
}

// The account's other devices that count, as this computer knows it.
State_ownOtherDevices :: proc(
	state: ^State,
	others: ^[dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.DevicePublicKeyBytes,
) {
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	ownKey, _ := Config_deviceKey(state.config)
	for device in State_activeDevices(state, &buffer) {
		if device.deviceKey != ownKey && len(others) < cap(others) {
			append(others, device.deviceKey)
		}
	}
}

// Whether both devices are on one server that this computer is on too: then they talk without it.
State_ownDeviceReaches :: proc(state: ^State, from, to: common.DevicePublicKeyBytes) -> bool {
	if from == to {
		return true
	}
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	for &e2ee in state.e2ee {
		pin := KeyStore_pinOfAccount(&e2ee.store, accountKey)
		if pin != nil &&
		   KeyPin_usableBundle(pin, from) != nil &&
		   KeyPin_usableBundle(pin, to) != nil {
			return true
		}
	}
	return false
}

// Asks the account's other devices for all that they have to say, because this one may lack some
// of it. False when the question could not be stored, and while the disk is left alone for that.
State_askForEverything :: proc(state: ^State) -> bool {
	if State_e2eeNowMS(state) < state.ownMessages.saveNextMS {
		return false
	}
	content: [common.OWN_SEND_EVERYTHING_SIZE]u8
	return State_queueOwnItem(
		state,
		{.SendEverything, common.encodeOwnSendEverything(ownNowMS(), content[:])},
		nil,
		once = true,
	)
}

ownNowMS :: proc() -> u64 {
	return u64(max(time.time_to_unix_nano(time.now()) / 1_000_000, 0))
}
