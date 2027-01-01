package client

import "../common"
import "core:bytes"
import "core:encoding/endian"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"

// What this computer has to say to the account's others, made from the key stores and the config,
// and the file that remembers what they have (own_messages.odin):
//
// - Contacts of every server: the pin, whether it is verified, and the newest device lists. A
//   contact with more lists than fit into one item is told in several.
// - The heads of the encrypted rooms' member logs that this computer has checked.
// - The names that the user gave to devices here. Those that other computers told are theirs to
//   pass on (ConfigToldName).
// - The account key behind the passphrase, once this computer has it in no other form.
// - The computers that the user called lost, and what the user answered here about the rooms.

// How long after a change the key stores are looked through. A sign-in and a page of keys change
// many contacts one after the other. Every computer in a room checks the same new entry, and the
// first that says so saves the others from saying it.
OWN_CONTACTS_DELAY_MS :: 2_000
OWN_HEADS_DELAY_MS :: 30_000
@(private = "file")
OWN_HEADS_JITTER_MS :: 30_000

// A key store or a name changed.
State_ownFactsChanged :: proc(state: ^State) {
	own := &state.ownMessages
	if !own.isLoaded {
		return // everything is looked through then
	}
	nowMS := State_e2eeNowMS(state)
	if own.contactsMS == 0 {
		own.contactsMS = nowMS + OWN_CONTACTS_DELAY_MS
	}
	if own.headsMS == 0 {
		jitter := i64(rand.float64() * OWN_HEADS_JITTER_MS)
		own.headsMS = nowMS + OWN_HEADS_DELAY_MS + jitter
	}
}

// Looks through what has changed and waited long enough.
State_ownFactsTick :: proc(state: ^State) {
	own := &state.ownMessages
	nowMS := State_e2eeNowMS(state)
	if own.contactsMS != 0 && nowMS >= own.contactsMS {
		State_retellContacts(state)
	}
	if own.headsMS != 0 && nowMS >= own.headsMS {
		State_retellHeads(state)
	}
	State_retellLockedKey(state)
	State_retellLost(state)
}

// The user's word about each lost computer, by itself, and with the answers about the rooms of each
// server. What was answered on another computer is that one's to pass on. heardFrom as for
// OwnMessages_retellEnd.
State_retellLost :: proc(state: ^State, heardFrom: Maybe(common.DevicePublicKeyBytes) = nil) {
	own := &state.ownMessages
	if own.knowsLost {
		return
	}
	own.knowsLost = true
	retelling := OwnMessages_retell(own, {.RemovedDeviceAnswers})
	buffer: [OWN_TOLD_MAX_BYTES]u8
	known := State_ownDeviceLists(state)
	for lost in State_lostDevices(state) {
		lost := lost
		word, _ := common.encodeLostAnswers(lost, {}, nil, buffer[:])
		subject := ownDigest(.RemovedDeviceAnswers, lost.deviceKey[:])
		OwnMessages_tell(own, &retelling, .RemovedDeviceAnswers, subject, word)
		current := common.KnownDeviceLists_currentDevice(known, lost.deviceKey)
		for &e2ee in state.e2ee {
			answers := KeyStore_lostAnswersToTell(e2ee.store, current)
			serverKey, rest := e2ee.store.serverPublicKey, answers[:]
			for part := 0; len(rest) > 0; part += 1 {
				content, count := common.encodeLostAnswers(lost, serverKey, rest, buffer[:])
				if content == nil || count == 0 {
					break
				}
				rest = rest[count:]
				subject = ownDigest(
					.RemovedDeviceAnswers,
					lost.deviceKey[:],
					serverKey[:],
					ownNumber(part),
				)
				OwnMessages_tell(own, &retelling, .RemovedDeviceAnswers, subject, content)
			}
		}
	}
	OwnMessages_retellEnd(state, retelling, heardFrom)
}

// The locked account key (account_passphrase.odin). A computer tells it only once the clear key has
// left its config.json. So whoever gets it hears that as well (ConfigLockedKeyDevice.confirmed_at),
// and every computer that takes a copy tells it in its turn.
//
// It is made from account.dat, which has it on the disk before anybody is told, and is not queued:
// so own-messages.dat never has a second copy, which would be left there for a thief after the
// passphrase was changed. A computer that was away gets the newest one only, as of everything.
@(private = "file")
State_retellLockedKey :: proc(state: ^State) {
	own := &state.ownMessages
	locked := Config_isLocked(state.config) ? state.config.lockedKey : LockedAccountKey{}
	if own.knowsKey && own.lockedKey == locked {
		return
	}
	own.lockedKey, own.knowsKey = locked, true
	retelling := OwnMessages_retell(own, {.LockedAccountKey})
	if locked != {} {
		subject := ownDigest(.LockedAccountKey)
		OwnMessages_tell(own, &retelling, .LockedAccountKey, subject, locked[:])
	}
	OwnMessages_retellEnd(state, retelling)
}

// Contacts and names. heardFrom as for OwnMessages_retellEnd.
State_retellContacts :: proc(
	state: ^State,
	heardFrom: Maybe(common.DevicePublicKeyBytes) = nil,
) {
	own := &state.ownMessages
	own.contactsMS = 0
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	retelling := OwnMessages_retell(own, {.Contact, .DeviceName})
	for &e2ee in state.e2ee {
		for pin in e2ee.store.pins {
			if pin.known.accountKey != accountKey {
				ownTellContact(own, &retelling, pin, e2ee.store.serverPublicKey)
			}
		}
	}
	buffer: [common.OWN_DEVICE_NAME_FIXED_SIZE + common.OWN_DEVICE_NAME_MAX_BYTES]u8
	known := State_ownDeviceLists(state)
	for device in state.config.own_devices {
		named := common.OwnDeviceName {
			namedAt = device.named_at,
			name    = device.name,
		}
		if len(device.name) == 0 ||
		   !common.decodeHexIntoBuffer(device.device_key, named.deviceKey[:]) ||
		   !deviceIsListed(known.devices[:], named.deviceKey) {
			continue
		}
		// A computer that has another key now is told by that, and by the name that it has since.
		current := common.KnownDeviceLists_currentDevice(known, named.deviceKey)
		if current != named.deviceKey && Config_ownDeviceIndex(state.config, current) >= 0 {
			continue
		}
		named.deviceKey = current
		if content := common.encodeOwnDeviceName(named, buffer[:]); content != nil {
			subject := ownDigest(.DeviceName, named.deviceKey[:])
			OwnMessages_tell(own, &retelling, .DeviceName, subject, content)
		}
	}
	OwnMessages_retellEnd(state, retelling, heardFrom)
}

deviceIsListed :: proc(
	devices: []common.DeviceEntry,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	for device in devices {
		if device.deviceKey == deviceKey {
			return true
		}
	}
	return false
}

@(private = "file")
ownTellContact :: proc(
	own: ^OwnMessages,
	retelling: ^OwnRetelling,
	pin: KeyPin,
	serverKey: common.IdentityPublicKeyBytes,
) {
	contact := KeyPin_ownContact(pin, serverKey)
	newest := make([dynamic]common.KnownDeviceList, 0, 4, context.temp_allocator)
	for list in pin.known.lists {
		if list.isNewest {
			append(&newest, list)
		}
	}
	// In an order that does not depend on how they came.
	slice.sort_by(newest[:], proc(a, b: common.KnownDeviceList) -> bool {
		a, b := a, b
		return bytes.compare(a.hash[:], b.hash[:]) < 0
	})
	lists := make([dynamic][]u8, 0, len(newest), context.temp_allocator)
	for list in newest {
		append(&lists, list.data)
	}
	serverKey, rest := serverKey, lists[:]
	buffer: [OWN_TOLD_MAX_BYTES]u8
	for part := 0; part == 0 || len(rest) > 0; part += 1 {
		content, listed := common.encodeOwnContact(contact, rest, buffer[:])
		if content == nil || (listed == 0 && len(rest) > 0) {
			return
		}
		rest = rest[listed:]
		OwnMessages_tell(
			own,
			retelling,
			.Contact,
			ownDigest(.Contact, serverKey[:], ownNumber(pin.userID), ownNumber(part)),
			content,
		)
	}
}

@(private = "file")
ownNumber :: proc(value: int) -> []u8 {
	data := make([]u8, 8, context.temp_allocator)
	endian.unchecked_put_u64le(data, u64(value))
	return data
}

@(private = "file")
State_retellHeads :: proc(state: ^State) {
	own := &state.ownMessages
	own.headsMS = 0
	for e2ee in state.e2ee {
		for room in e2ee.store.rooms {
			head := common.OwnRoomHead{e2ee.store.serverPublicKey, room.roomID, room.head}
			buffer: [common.OWN_ROOM_HEAD_SIZE]u8
			content := common.encodeOwnRoomHead(head, buffer[:])
			subject := ownHeadSubject(head)
			if heard, ok := own.heardHeads[subject];
			   ok && content != nil && heard.digest == ownDigest(.RoomHead, content) {
				State_ownHeadHeard(state, subject, content)
			}
		}
	}
	retelling := OwnMessages_retell(own, {.RoomHead})
	for &e2ee in state.e2ee {
		for room in e2ee.store.rooms {
			head := common.OwnRoomHead{e2ee.store.serverPublicKey, room.roomID, room.head}
			buffer: [common.OWN_ROOM_HEAD_SIZE]u8
			if content := common.encodeOwnRoomHead(head, buffer[:]); content != nil {
				subject := ownHeadSubject(head)
				OwnMessages_tell(own, &retelling, .RoomHead, subject, content)
			}
		}
	}
	OwnMessages_retellEnd(state, retelling)
}

// This computer has checked the same head as another one that named it: whoever that one can tell
// is not told again.
State_ownHeadHeard :: proc(state: ^State, subject: OwnDigest, content: []u8) {
	own := &state.ownMessages
	heard := own.heardHeads[subject]
	// Everything else stays as it is.
	retelling := OwnMessages_retell(own, {.RoomHead})
	for &told in own.told {
		told.seen = true
	}
	OwnMessages_tell(own, &retelling, .RoomHead, subject, content)
	OwnMessages_retellEnd(state, retelling, heard.from)
}

ownHeadSubject :: proc(head: common.OwnRoomHead) -> OwnDigest {
	head := head
	return ownDigest(.RoomHead, head.serverIdentityPublicKey[:], ownNumber(head.roomID))
}

// ── The file ─────────────────────────────────────────────────────
//
// Integers are little-endian.
//
//   0   4   "HCOM"
//   4   1   version = 1
//   5   32  this computer's device key
//   37  8   the kinds of items that the build knew that wrote it, one bit each
//   45  8   the highest number
//   53  -   u32 n, n servers: 32 key
//       -   u32 n, n devices: 32 key, 8 askedAt, 8 everythingAt, 1 isDue
//       -   u32 n, n routes: 32 server, 32 device, 8 told (news), 8 told (urgent), 8 set,
//             4 nextPart
//       -   u32 n, n entries: 1 kind, 1 flags (1 queued, 2 once), 16 subject, 16 digest, 8 number,
//             and if queued: 8 queuedAt, u32 m, m device keys, u32 length, the content
//   end-32  SHA-256 of all before

@(private = "file")
OWN_MESSAGES_MAGIC :: "HCOM"
@(private = "file")
OWN_MESSAGES_VERSION :: 1
// More of anything means that the file is damaged. The most entries is far above what an account's
// contacts and rooms are.
@(private = "file")
OWN_MESSAGES_COUNT_MAX :: 1_000_000

// The state, with its file read the first time and whenever this computer has another device key.
// False without a device key. Only a file that is not there, or is damaged, is begun anew. Also
// false while there is one that cannot be read, because another program has it open, say: then
// nothing is told or taken in, the servers keep what the others sent, and it is tried again.
State_ownMessages :: proc(state: ^State) -> (own: ^OwnMessages, ok: bool) {
	own = &state.ownMessages
	deviceKey := Config_deviceKey(state.config) or_return
	if own.isLoaded &&
	   (own.deviceKey == deviceKey || OwnMessages_followOwnKey(own, state, deviceKey)) {
		return own, true
	}
	nowMS := State_e2eeNowMS(state)
	if nowMS < own.readNextMS {
		return nil, false
	}
	path := ""
	data: []u8
	fileState := StartFileState.Missing
	if len(state.keyStoreDir) > 0 {
		separator := "\\" when ODIN_OS == .Windows else "/"
		path = strings.concatenate({state.keyStoreDir, separator, OWN_MESSAGES_FILE_NAME})
		err: os.Error
		data, fileState, err = startFileRead(path, waits = false)
		if fileState == .InUse || fileState == .Failed {
			if own.readNextMS == 0 {
				fmt.println("[Warning] The account's other computers have to wait:", path, err)
			}
			own.readNextMS = nowMS + OWN_MESSAGES_READ_AGAIN_MS
			delete(path)
			return nil, false
		}
	}
	// The sessions go on: they are the servers' and not the file's.
	sessions := own.sessions
	own.sessions = nil
	OwnMessages_deinit(own)
	isKnown := false
	if fileState == .Read {
		isKnown =
			OwnMessages_decode(own, data) &&
			(own.deviceKey == deviceKey || OwnMessages_followOwnKey(own, state, deviceKey))
		delete(data)
		if !isKnown {
			fmt.println("[Info] The account's other computers are told everything again")
		}
	}
	if !isKnown {
		OwnMessages_deinit(own)
		own.deviceKey = deviceKey
		own.kinds = OWN_KINDS_KNOWN
		own.isChanged = true
	}
	own.path = path
	own.sessions = sessions
	own.isLoaded = true
	own.contactsMS, own.headsMS = nowMS, nowMS
	return own, true
}

// Writes the file. In memory only it needs none. Nobody can make a queued item again, so with one
// in it every write is flushed: the file that takes the place of the flushed one could be lost too.
// After a failure the periodic work leaves the disk
// alone for a while, longer each time.
State_ownMessagesSave :: proc(state: ^State) -> bool {
	own := &state.ownMessages
	own.savedMS = State_e2eeNowMS(state)
	own.isChanged = true
	if len(own.path) > 0 {
		options: FileWriteOptions
		for told in own.told {
			if told.isQueued {
				options = {.Flush}
			}
		}
		data := OwnMessages_encode(own)
		defer delete(data)
		if ok, reason := keyStoreWriteFile(own.path, data, options); !ok {
			fmt.println("[Warning] Could not note what the other computers were told:", reason)
			own.saveWaitMS = clamp(
				2 * own.saveWaitMS,
				OWN_MESSAGES_WAIT_MIN_MS,
				OWN_MESSAGES_WAIT_MAX_MS,
			)
			own.saveNextMS = own.savedMS + own.saveWaitMS
			return false
		}
	}
	own.isChanged = false
	own.saveNextMS, own.saveWaitMS = 0, 0
	return true
}

@(private = "file")
OwnMessages_encode :: proc(own: ^OwnMessages) -> []u8 {
	put :: proc(data: ^[dynamic]u8, value: u64, size := 8) {
		buffer: [8]u8
		endian.unchecked_put_u64le(buffer[:], value)
		append(data, ..buffer[:size])
	}
	data := make([dynamic]u8, 0, 1024 + 64 * len(own.told))
	append(&data, OWN_MESSAGES_MAGIC)
	append(&data, OWN_MESSAGES_VERSION)
	append(&data, ..own.deviceKey[:])
	put(&data, transmute(u64)own.kinds)
	put(&data, own.number)
	put(&data, u64(len(own.servers)), 4)
	for &server in own.servers {
		append(&data, ..server[:])
	}
	put(&data, u64(len(own.devices)), 4)
	for &device in own.devices {
		append(&data, ..device.deviceKey[:])
		put(&data, device.askedAt)
		put(&data, u64(device.everythingAt))
		put(&data, u64(device.isDue), 1)
	}
	put(&data, u64(len(own.routes)), 4)
	for &route in own.routes {
		append(&data, ..route.serverKey[:])
		append(&data, ..route.deviceKey[:])
		put(&data, route.told[.News])
		put(&data, route.told[.Urgent])
		put(&data, route.set)
		put(&data, u64(route.nextPart), 4)
	}
	put(&data, u64(len(own.told)), 4)
	for &told in own.told {
		put(&data, u64(told.kind), 1)
		put(&data, u64(told.isQueued) | u64(told.once) << 1, 1)
		append(&data, ..told.subject[:])
		append(&data, ..told.digest[:])
		put(&data, told.number)
		if told.isQueued {
			put(&data, u64(told.queuedAt))
			put(&data, u64(len(told.devices)), 4)
			for &deviceKey in told.devices {
				append(&data, ..deviceKey[:])
			}
			put(&data, u64(len(told.content)), 4)
			append(&data, ..told.content)
		}
	}
	hash := common.hashBytes(data[:])
	append(&data, ..hash[:])
	return data[:]
}

// Fills own, which is empty. False if any of it does not fit.
@(private = "file")
OwnMessages_decode :: proc(own: ^OwnMessages, data: []u8) -> bool {
	Reader :: struct {
		rest:   []u8,
		failed: bool,
	}
	take :: proc(reader: ^Reader, count: int) -> []u8 {
		if reader.failed || count > len(reader.rest) {
			reader.failed = true
			return nil
		}
		taken := reader.rest[:count]
		reader.rest = reader.rest[count:]
		return taken
	}
	get :: proc(reader: ^Reader, size := 8) -> u64 {
		buffer: [8]u8
		copy(buffer[:], take(reader, size))
		return endian.unchecked_get_u64le(buffer[:])
	}
	count :: proc(reader: ^Reader, most := OWN_MESSAGES_COUNT_MAX) -> int {
		value := int(get(reader, 4))
		reader.failed ||= value > most
		return reader.failed ? 0 : value
	}
	end := len(data) - common.FINGERPRINT_SIZE
	if end < 0 {
		return false
	}
	hash := common.hashBytes(data[:end])
	if !slice.equal(hash[:], data[end:]) {
		return false
	}
	reader := Reader {
		rest = data[:end],
	}
	if string(take(&reader, len(OWN_MESSAGES_MAGIC))) != OWN_MESSAGES_MAGIC ||
	   get(&reader, 1) != OWN_MESSAGES_VERSION {
		return false
	}
	copy(own.deviceKey[:], take(&reader, len(own.deviceKey)))
	own.kinds = transmute(bit_set[common.OwnItemKind;u64])get(&reader)
	own.number = get(&reader)
	// Read before each loop: a loop would read its end again every time.
	servers := count(&reader)
	for _ in 0 ..< servers {
		server: common.IdentityPublicKeyBytes
		copy(server[:], take(&reader, len(server)))
		append(&own.servers, server)
	}
	devices := count(&reader)
	for _ in 0 ..< devices {
		device: OwnPeerDevice
		copy(device.deviceKey[:], take(&reader, len(device.deviceKey)))
		device.askedAt = get(&reader)
		device.everythingAt = i64(get(&reader))
		device.isDue = get(&reader, 1) != 0
		append(&own.devices, device)
	}
	routes := count(&reader)
	for _ in 0 ..< routes {
		route: OwnRoute
		copy(route.serverKey[:], take(&reader, len(route.serverKey)))
		copy(route.deviceKey[:], take(&reader, len(route.deviceKey)))
		route.told[.News] = get(&reader)
		route.told[.Urgent] = get(&reader)
		route.set = get(&reader)
		route.nextPart = int(get(&reader, 4))
		append(&own.routes, route)
	}
	entries := count(&reader)
	for _ in 0 ..< entries {
		told := OwnTold {
			kind = common.OwnItemKind(get(&reader, 1)),
		}
		flags := get(&reader, 1)
		told.isQueued, told.once = flags & 1 != 0, flags & 2 != 0
		copy(told.subject[:], take(&reader, len(told.subject)))
		copy(told.digest[:], take(&reader, len(told.digest)))
		told.number = get(&reader)
		if told.isQueued {
			told.queuedAt = i64(get(&reader))
			isFor := count(&reader, common.OWN_DEVICE_RECIPIENTS_MAX)
			for _ in 0 ..< isFor {
				deviceKey: common.DevicePublicKeyBytes
				copy(deviceKey[:], take(&reader, len(deviceKey)))
				append(&told.devices, deviceKey)
			}
			told.content = slice.clone(take(&reader, count(&reader, OWN_TOLD_MAX_BYTES)))
		}
		append(&own.told, told)
		if reader.failed {
			return false
		}
	}
	return !reader.failed && len(reader.rest) == 0
}
