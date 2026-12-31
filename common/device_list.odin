package common

import "base:runtime"
import crypto_hash "core:crypto/hash"
import "core:encoding/endian"

// Device lists: several devices per account (#86, docs/plan/2026-12-24-multi-device.md, section 5).
//
// The account is its identity key, here called the account key. Each of its devices has an
// Ed25519 key of its own (the first device's is the account key itself), and the account key
// signs lists of them. There is no version number: a reader merges every valid list it has seen,
// and a removal in any of them is final.
//
// Conventions are those of common/e2ee.odin: little-endian integers, fixed fields, no trailing
// bytes, so that every list has exactly one encoding.
//
// Device list, format 1: DEVICE_LIST_FIXED_SIZE + 48 * n bytes.
//
//   0       1    format = 1
//   1       32   account public key
//   33      8    createdAt u64, Unix seconds (shown to people, never used for a decision)
//   41      2    n u16, the number of entries, 1..DEVICES_EVER_MAX
//   43      48n  entries, in ascending order of their device key:
//                  0   32  device public key
//                  32  8   addedAt u64, Unix seconds, not 0
//                  40  8   removedAt u64, Unix seconds; 0 = active; else not before addedAt
//   43+48n  64   signature: Ed25519(account key, "haychat-device-list-v1" || bytes [0, 43+48n))
//
//   Valid only with an entry for the account key, at least one active entry and no two devices
//   with the same tag. An entry is never dropped: a dropped removal would be a forgotten one.
//
// Hash:  SHA-256("haychat-device-list-hash-v1" || the whole list, signature included). The member
//        log of a room names a list by all 32 bytes, everything else by the first 16 (its name).
// Tag:   the first 8 bytes of SHA-256(device public key); names the device in signatures.

// The limits (decided by the maintainer on 2026-12-24). Changing one changes what is valid, so it
// needs a new protocol version, and SEALED_ENVELOPE_MAX_WRAPS has to fit a full room.
DEVICES_ACTIVE_MAX :: 5
DEVICES_EVER_MAX :: 64

// The most lists one signature names: more than two independent changes at once are rare.
DEVICE_LISTS_NAMED_MAX :: 4
// How many lists that are no longer newest a reader remembers by name, and the most newest lists
// it keeps in full. The server stores no more than this for an account either.
DEVICE_LISTS_KNOWN_MAX :: 256
// The most lists that KnownDeviceLists_hold keeps: those that the bundles of all active devices
// name.
DEVICE_LISTS_HELD_MAX :: DEVICES_ACTIVE_MAX * DEVICE_LISTS_NAMED_MAX

DEVICE_LIST_FORMAT :: u8(1)
DEVICE_LIST_HEADER_SIZE :: 1 + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 2
DEVICE_ENTRY_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8
DEVICE_LIST_FIXED_SIZE :: DEVICE_LIST_HEADER_SIZE + AUTH_SIGNATURE_SIZE
DEVICE_LIST_MAX_BYTES :: DEVICE_LIST_FIXED_SIZE + DEVICES_EVER_MAX * DEVICE_ENTRY_SIZE
DEVICE_LIST_HASH_SIZE :: 32
DEVICE_LIST_NAME_SIZE :: 16
DEVICE_TAG_SIZE :: 8

DEVICE_LIST_DOMAIN :: "haychat-device-list-v1"
DEVICE_LIST_HASH_DOMAIN :: "haychat-device-list-hash-v1"

#assert(DEVICES_ACTIVE_MAX <= DEVICES_EVER_MAX)
// A refused sign-in carries the list that removed the device.
#assert(DEVICE_LIST_MAX_BYTES < PRE_AUTH_PACKET_MAX_BYTES)

// A device's Ed25519 key. Its own type, so that it is not mistaken for the account's: the two are
// the same bytes only for an account's first device.
DevicePublicKeyBytes :: distinct [AUTH_IDENTITY_PUBLIC_KEY_SIZE]u8
DeviceTag :: distinct [DEVICE_TAG_SIZE]u8
DeviceListHash :: distinct [DEVICE_LIST_HASH_SIZE]u8
DeviceListName :: distinct [DEVICE_LIST_NAME_SIZE]u8

DeviceEntry :: struct {
	deviceKey: DevicePublicKeyBytes,
	addedAt:   u64,
	removedAt: u64, // 0 while active
}

DeviceList :: struct {
	accountKey: IdentityPublicKeyBytes,
	createdAt:  u64,
	// Borrowed: the caller's slice when signing, the decoder's buffer when decoding.
	entries:    []DeviceEntry,
	signature:  SignatureBytes,
}

DeviceListError :: enum u8 {
	None,
	// Structure.
	BufferTooSmall,
	Truncated,
	TrailingBytes,
	UnsupportedFormat,
	BadCount, // no entry, or more than DEVICES_EVER_MAX
	BadOrder, // the device keys are not ascending, or one is there twice
	BadAddedAt, // 0
	BadRemovedAt, // before addedAt
	NoAccountEntry, // no entry for the account key
	NoActiveDevice,
	DuplicateTag, // two devices with one tag
	// Signature.
	WrongAccount, // another account's list
	BadSignature,
	BadSigningKey, // signDeviceList: not the account's private key
	// Changing a set of devices (addDevice, removeDevice).
	DeviceExists, // a device key that was ever on a list cannot be added again
	UnknownDevice,
	AlreadyRemoved,
	LastDevice, // the last active device cannot be removed
	TooManyActive, // a further device over DEVICES_ACTIVE_MAX
	TooManyDevices, // a further device over DEVICES_EVER_MAX
}

deviceTag :: proc(deviceKey: DevicePublicKeyBytes) -> DeviceTag {
	deviceKey := deviceKey
	hash := hashBytes(deviceKey[:])
	tag: DeviceTag
	copy(tag[:], hash[:DEVICE_TAG_SIZE])
	return tag
}

hashDeviceList :: proc(data: []u8) -> DeviceListHash {
	hash: DeviceListHash
	ctx: crypto_hash.Context
	crypto_hash.init(&ctx, .SHA256)
	domain := DEVICE_LIST_HASH_DOMAIN
	crypto_hash.update(&ctx, transmute([]u8)domain)
	crypto_hash.update(&ctx, data)
	crypto_hash.final(&ctx, hash[:])
	return hash
}

deviceListName :: proc(hash: DeviceListHash) -> DeviceListName {
	hash := hash
	name: DeviceListName
	copy(name[:], hash[:DEVICE_LIST_NAME_SIZE])
	return name
}

deviceListSize :: proc(entryCount: int) -> int {
	return DEVICE_LIST_FIXED_SIZE + entryCount * DEVICE_ENTRY_SIZE
}

// Signs a list of entries (ascending by device key) with the account's private key and writes it
// into dst. Refuses what a reader would refuse. More than DEVICES_ACTIVE_MAX active devices are
// allowed here: two computers may each have added one, and removing one of them must work.
signDeviceList :: proc(
	accountPrivateKey: IdentityPrivateKeyBytes,
	createdAt: u64,
	entries: []DeviceEntry,
	dst: []u8,
) -> (
	n: int,
	err: DeviceListError,
) {
	accountKey, keyOK := identityPublicKeyFromPrivateKey(accountPrivateKey)
	if !keyOK {
		return 0, .BadSigningKey
	}
	checkDeviceEntries(accountKey, entries) or_return
	total := deviceListSize(len(entries))
	if len(dst) < total {
		return 0, .BufferTooSmall
	}
	writer := e2eeWriter(dst[:total])
	e2eeWriteU8(&writer, DEVICE_LIST_FORMAT)
	e2eeWriteBytes(&writer, accountKey[:])
	e2eeWriteU64(&writer, createdAt)
	e2eeWriteU16(&writer, u16(len(entries)))
	for entry in entries {
		writeDeviceEntry(&writer, entry)
	}
	signature, signOK := signDeviceListBytes(accountPrivateKey, dst[:writer.offset])
	if !signOK {
		return 0, .BadSigningKey
	}
	e2eeWriteBytes(&writer, signature[:])
	return total, .None
}

// Decodes a list and checks its structure, but not its signature. entries receives the entries
// (DEVICES_EVER_MAX always suffice), and the result's are a slice of it.
decodeDeviceList :: proc(
	data: []u8,
	entries: []DeviceEntry,
) -> (
	list: DeviceList,
	err: DeviceListError,
) {
	if len(data) < DEVICE_LIST_FIXED_SIZE {
		return {}, .Truncated
	}
	if data[0] != DEVICE_LIST_FORMAT {
		return {}, .UnsupportedFormat
	}
	reader := e2eeReader(data)
	reader.offset = 1
	copy(list.accountKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	list.createdAt = e2eeReadU64(&reader)
	count := int(endian.unchecked_get_u16le(e2eeReadBytes(&reader, 2)))
	if count == 0 || count > DEVICES_EVER_MAX {
		return {}, .BadCount
	}
	if len(data) < deviceListSize(count) {
		return {}, .Truncated
	}
	if len(data) > deviceListSize(count) {
		return {}, .TrailingBytes
	}
	if len(entries) < count {
		return {}, .BufferTooSmall
	}
	for &entry in entries[:count] {
		entry = readDeviceEntry(&reader)
	}
	copy(list.signature[:], e2eeReadBytes(&reader, AUTH_SIGNATURE_SIZE))
	checkDeviceEntries(list.accountKey, entries[:count]) or_return
	list.entries = entries[:count]
	return list, .None
}

// decodeDeviceList, and the list is accountKey's own and signed by it.
verifyDeviceList :: proc(
	data: []u8,
	accountKey: IdentityPublicKeyBytes,
	entries: []DeviceEntry,
) -> (
	list: DeviceList,
	err: DeviceListError,
) {
	decoded := decodeDeviceList(data, entries) or_return
	if decoded.accountKey != accountKey {
		return {}, .WrongAccount
	}
	signed: [len(DEVICE_LIST_DOMAIN) + DEVICE_LIST_MAX_BYTES]u8
	writer := e2eeWriter(signed[:])
	e2eeWriteString(&writer, DEVICE_LIST_DOMAIN)
	e2eeWriteBytes(&writer, data[:len(data) - AUTH_SIGNATURE_SIZE])
	if !verifySignature(accountKey, signed[:writer.offset], decoded.signature) {
		return {}, .BadSignature
	}
	return decoded, .None
}

// ---------------------------------------------------------------------------------------------
// Merged devices.
//
// The merged result of every list a reader knows is a slice of entries in ascending order of the
// device key, with at most DEVICES_EVER_MAX of them. Empty means that no list is known: then the
// account key is the account's only device.

// Whether a comes before b in the order that decides which devices count: by addedAt, then by
// device key.
deviceEntryIsBefore :: proc(a, b: DeviceEntry) -> bool {
	if a.addedAt != b.addedAt {
		return a.addedAt < b.addedAt
	}
	a, b := a, b
	return bytesCompare(a.deviceKey[:], b.deviceKey[:]) < 0
}

// Adds a verified list's entries to merged. A device exists if any list has it, it is removed if
// any list says so, and each time is the earliest that any list has. The order of merging does
// not matter up to DEVICES_EVER_MAX devices. What a list has beyond them (only the holder of the
// account key can sign such lists) does not exist for this reader: of the new devices the first by
// deviceEntryIsBefore are taken, and the removals of known ones always.
mergeDeviceEntries :: proc(merged: ^[dynamic]DeviceEntry, entries: []DeviceEntry) {
	unknown: [DEVICES_EVER_MAX]DeviceEntry
	unknownCount := 0
	for entry in entries {
		index, found := deviceEntryIndex(merged[:], entry.deviceKey)
		if found {
			known := &merged[index]
			known.addedAt = min(known.addedAt, entry.addedAt)
			known.removedAt = earliestRemoval(known.removedAt, entry.removedAt)
		} else {
			assert(unknownCount < len(unknown), "more entries than a device list can have")
			unknown[unknownCount] = entry
			unknownCount += 1
		}
	}
	for len(merged) < DEVICES_EVER_MAX && unknownCount > 0 {
		first := 0
		for index in 1 ..< unknownCount {
			if deviceEntryIsBefore(unknown[index], unknown[first]) {
				first = index
			}
		}
		position, _ := deviceEntryIndex(merged[:], unknown[first].deviceKey)
		inject_at(merged, position, unknown[first])
		unknownCount -= 1
		unknown[first] = unknown[unknownCount]
	}
}

// The devices that count: not removed, and with the first DEVICES_ACTIVE_MAX of them by
// deviceEntryIsBefore. Of two devices with one tag only the first counts, and the other is as good
// as removed. In ascending order of the device key, in the front of buffer.
activeDevices :: proc(
	accountKey: IdentityPublicKeyBytes,
	merged: []DeviceEntry,
	buffer: ^[DEVICES_ACTIVE_MAX]DeviceEntry,
) -> []DeviceEntry {
	if len(merged) == 0 {
		buffer[0] = accountKeyDevice(accountKey)
		return buffer[:1]
	}
	tags: [DEVICES_EVER_MAX]DeviceTag
	deviceTags(merged, &tags)
	count := 0
	for entry, index in merged {
		if !deviceIsActiveAt(merged, tags[:len(merged)], index) {
			continue
		}
		before := 0
		for other, otherIndex in merged {
			if otherIndex != index &&
			   deviceEntryIsBefore(other, entry) &&
			   deviceIsActiveAt(merged, tags[:len(merged)], otherIndex) {
				before += 1
			}
		}
		if before < DEVICES_ACTIVE_MAX {
			buffer[count] = entry
			count += 1
		}
	}
	return buffer[:count]
}

// The device that tag names: of two with the same tag the first by deviceEntryIsBefore.
findDeviceByTag :: proc(
	accountKey: IdentityPublicKeyBytes,
	merged: []DeviceEntry,
	tag: DeviceTag,
) -> (
	device: DeviceEntry,
	found: bool,
) {
	if len(merged) == 0 {
		device = accountKeyDevice(accountKey)
		return device, deviceTag(device.deviceKey) == tag
	}
	for entry in merged {
		if deviceTag(entry.deviceKey) == tag && (!found || deviceEntryIsBefore(entry, device)) {
			device = entry
			found = true
		}
	}
	return device, found
}

// The account key's own entry in the merged lists. Without a list it is the only device.
KnownDeviceLists_accountDevice :: proc(known: ^KnownDeviceLists) -> DeviceEntry {
	accountDevice := DevicePublicKeyBytes(known.accountKey)
	if index, found := deviceEntryIndex(known.devices[:], accountDevice); found {
		return known.devices[index]
	}
	return accountKeyDevice(known.accountKey)
}

// Whether deviceKey is one of the account's devices, and whether it may still sign for it. A sixth
// active device may: only sealing and signing in are limited to the devices that count.
deviceStatus :: proc(
	accountKey: IdentityPublicKeyBytes,
	merged: []DeviceEntry,
	deviceKey: DevicePublicKeyBytes,
) -> (
	known: bool,
	active: bool,
) {
	device, found := findDeviceByTag(accountKey, merged, deviceTag(deviceKey))
	if found && device.deviceKey == deviceKey {
		return true, device.removedAt == 0
	}
	_, found = deviceEntryIndex(merged, deviceKey)
	return found, false
}

// Adds a new device to a merged set, for the next list to sign (into an empty set: the account key,
// for the account's first list). now is this computer's clock. Locking an account puts a new device
// in the place of the account key: with DEVICES_ACTIVE_MAX active devices removeDevice comes first,
// with one active device addDevice.
addDevice :: proc(
	devices: ^[dynamic]DeviceEntry,
	deviceKey: DevicePublicKeyBytes,
	now: u64,
) -> DeviceListError {
	if now == 0 {
		return .BadAddedAt
	}
	position, found := deviceEntryIndex(devices[:], deviceKey)
	if found {
		return .DeviceExists
	}
	if len(devices) >= DEVICES_EVER_MAX {
		return .TooManyDevices
	}
	active := 0
	tag := deviceTag(deviceKey)
	for entry in devices {
		if deviceTag(entry.deviceKey) == tag {
			return .DuplicateTag
		}
		active += entry.removedAt == 0 ? 1 : 0
	}
	if active >= DEVICES_ACTIVE_MAX {
		return .TooManyActive
	}
	inject_at(devices, position, DeviceEntry{deviceKey = deviceKey, addedAt = now})
	return .None
}

// Marks a device of a merged set as removed, for the next list to sign. A clock that is behind
// the one that added the device does not matter: the removal is then dated like the addition.
removeDevice :: proc(
	devices: ^[dynamic]DeviceEntry,
	deviceKey: DevicePublicKeyBytes,
	now: u64,
) -> DeviceListError {
	position, found := deviceEntryIndex(devices[:], deviceKey)
	if !found {
		return .UnknownDevice
	}
	device := &devices[position]
	if device.removedAt != 0 {
		return .AlreadyRemoved
	}
	active := 0
	for entry in devices {
		active += entry.removedAt == 0 ? 1 : 0
	}
	if active == 1 {
		return .LastDevice
	}
	device.removedAt = max(now, device.addedAt)
	return .None
}

// The device that took the account key's place when the account got its passphrase (#86 MD6), by
// these entries alone: the computer that used the account key as its own goes on with a new one,
// and nothing else changes. One list adds the new device and removes the account key, both at the
// same second, and that is how it is told from a removal by the user (accountKeyWasReplaced). found
// is false for an account without such a list, and when there is more than one device of that
// second.
//
// Entries say it only to somebody who hears of the removal for the first time. Whoever has the
// account key can sign a later list that dates the removal back, to a second in which it adds a
// device of its own. So a reader keeps what it was told first (KnownDeviceLists.successor), and
// asks KnownDeviceLists_deviceAfterAccountKey.
deviceAfterAccountKey :: proc(
	accountKey: IdentityPublicKeyBytes,
	devices: []DeviceEntry,
) -> (
	device: DeviceEntry,
	account: DeviceEntry,
	found: bool,
) {
	position, isListed := deviceEntryIndex(devices, DevicePublicKeyBytes(accountKey))
	if !isListed || devices[position].removedAt == 0 {
		return {}, {}, false
	}
	account = devices[position]
	for entry, index in devices {
		if index != position && entry.addedAt == account.removedAt {
			if found {
				return {}, {}, false
			}
			device, found = entry, true
		}
	}
	return device, found ? account : {}, found
}

// Whether the account key is no computer's any more because the account has a passphrase, and not
// because the user removed the computer that used it.
accountKeyWasReplaced :: proc(accountKey: IdentityPublicKeyBytes, devices: []DeviceEntry) -> bool {
	position, isListed := deviceEntryIndex(devices, DevicePublicKeyBytes(accountKey))
	if !isListed || devices[position].removedAt == 0 {
		return false
	}
	for entry, index in devices {
		if index != position && entry.addedAt == devices[position].removedAt {
			return true
		}
	}
	return false
}


// When a removal of deviceKey is dated: now, but never in the second in which another device was
// added when it is the account key, or that one would look like its new key
// (deviceAfterAccountKey).
deviceRemovalTime :: proc(
	accountKey: IdentityPublicKeyBytes,
	devices: []DeviceEntry,
	deviceKey: DevicePublicKeyBytes,
	now: u64,
) -> u64 {
	at := now
	if deviceKey != DevicePublicKeyBytes(accountKey) {
		return at
	}
	for again := true; again; {
		again = false
		for device in devices {
			if device.addedAt == at && device.deviceKey != deviceKey {
				at += 1
				again = true
			}
		}
	}
	return at
}

// Whether a says everything b says: every device of b, added no later, and where b has a removal,
// removed no later.
deviceEntriesContain :: proc(a, b: []DeviceEntry) -> bool {
	for entry in b {
		index, found := deviceEntryIndex(a, entry.deviceKey)
		if !found || a[index].addedAt > entry.addedAt {
			return false
		}
		if entry.removedAt != 0 &&
		   (a[index].removedAt == 0 || a[index].removedAt > entry.removedAt) {
			return false
		}
	}
	return true
}

// Whether a list with these entries says something new about an account's devices to somebody who
// has merged: a device that merged lacks, or a removal that it lacks. Other times alone are nothing
// new, nor is, without any list, one that has only the account key. For one account and one merged
// set this happens at most 2 * DEVICES_EVER_MAX times.
deviceEntriesAreNews :: proc(
	accountKey: IdentityPublicKeyBytes,
	merged: []DeviceEntry,
	entries: []DeviceEntry,
) -> bool {
	implied := [1]DeviceEntry{accountKeyDevice(accountKey)}
	known := len(merged) > 0 ? merged : implied[:]
	for entry in entries {
		index, found := deviceEntryIndex(known, entry.deviceKey)
		// A device over the limit does not exist for whoever has merged (mergeDeviceEntries).
		if !found && len(merged) < DEVICES_EVER_MAX {
			return true
		}
		if found && known[index].removedAt == 0 && entry.removedAt != 0 {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------------------------
// The lists a reader knows of one account.

KnownDeviceList :: struct {
	hash:     DeviceListHash,
	data:     []u8, // owned
	entries:  []DeviceEntry, // owned
	isNewest: bool, // else kept only because it is in KnownDeviceLists.held
}

// What a client (or the server) knows of an account's lists: their merged result, the newest ones
// in full, and the names of the others. A list is newest if no other known one contains it
// (deviceEntriesContain); if two contain each other, the one with the smaller hash is. The newest
// lists together say all that the known ones say, up to DEVICES_EVER_MAX devices and
// DEVICE_LISTS_KNOWN_MAX newest lists.
//
// Whoever stores this (package MD2: the key store) stores devices as well and never makes it again
// from the newest lists. Above either limit those lists do not give all of it back: above 64
// devices the result depends on the order in which the lists came, and of more than 256 newest
// lists only 256 are kept. A removal could be forgotten that way. Only the holder of the account
// key can get an account there.
KnownDeviceLists :: struct {
	accountKey: IdentityPublicKeyBytes,
	devices:    [dynamic]DeviceEntry, // merged
	lists:      [dynamic]KnownDeviceList, // the newest and the held ones
	older:      [dynamic]DeviceListName, // the last DEVICE_LISTS_KNOWN_MAX others, oldest first
	held:       [dynamic]DeviceListName, // KnownDeviceLists_hold
	// The device that goes on in the account key's place, decided by the first list that says that
	// the account key is removed, and never again (KnownDeviceLists_deviceAfterAccountKey). Zero
	// while the account key is not removed, and when that list says of no device that it is one.
	successor:  DevicePublicKeyBytes,
}

KnownDeviceLists_init :: proc(
	accountKey: IdentityPublicKeyBytes,
	allocator := context.allocator,
) -> KnownDeviceLists {
	return KnownDeviceLists {
		accountKey = accountKey,
		devices = make([dynamic]DeviceEntry, allocator),
		lists = make([dynamic]KnownDeviceList, allocator),
		older = make([dynamic]DeviceListName, allocator),
		held = make([dynamic]DeviceListName, allocator),
	}
}

KnownDeviceLists_deinit :: proc(known: ^KnownDeviceLists) {
	allocator := known.lists.allocator
	for list in known.lists {
		delete(list.data, allocator)
		delete(list.entries, allocator)
	}
	delete(known.lists)
	delete(known.devices)
	delete(known.older)
	delete(known.held)
	known^ = {}
}

// Makes KnownDeviceLists again from what a client has stored: the merged devices, the lists that it
// had in full, and the names of the others and of the held ones, oldest first. devices counts and
// is not made again from the lists (see above); what a list says goes in on top, so a damaged file
// loses no removal that is still in it. False, and nothing to free, if the parts do not fit
// together. The signatures were checked when the lists were learned and are not checked again:
// whoever can write the client's own files could change the pinned account key as well.
KnownDeviceLists_restore :: proc(
	accountKey: IdentityPublicKeyBytes,
	devices: []DeviceEntry,
	lists: [][]u8,
	older, held: []DeviceListName,
	allocator := context.allocator,
) -> (
	known: KnownDeviceLists,
	ok: bool,
) {
	known = KnownDeviceLists_init(accountKey, allocator)
	if len(devices) == 0 {
		return known, len(lists) == 0 && len(older) == 0 && len(held) == 0
	}
	if !mergedDevicesAreValid(accountKey, devices) ||
	   len(older) > DEVICE_LISTS_KNOWN_MAX ||
	   len(held) > DEVICE_LISTS_HELD_MAX ||
	   len(lists) > DEVICE_LISTS_KNOWN_MAX + DEVICE_LISTS_HELD_MAX {
		return known, false
	}
	append(&known.devices, ..devices)
	append(&known.older, ..older)
	append(&known.held, ..held)
	buffer: [DEVICES_EVER_MAX]DeviceEntry
	for data in lists {
		list, err := decodeDeviceList(data, buffer[:])
		hash := hashDeviceList(data)
		if err != .None || list.accountKey != accountKey {
			KnownDeviceLists_deinit(&known)
			return known, false
		}
		mergeDeviceEntries(&known.devices, list.entries)
		append(&known.lists, makeKnownDeviceList(hash, data, list.entries, allocator))
	}
	for &list, index in known.lists {
		list.isNewest = true
		for other, otherIndex in known.lists {
			if otherIndex != index && deviceListComesAfter(other, list) {
				list.isNewest = false
			}
		}
	}
	return known, true
}

KnownDeviceLists_clone :: proc(
	known: KnownDeviceLists,
	allocator := context.allocator,
) -> KnownDeviceLists {
	clone := KnownDeviceLists_init(known.accountKey, allocator)
	clone.successor = known.successor
	append(&clone.devices, ..known.devices[:])
	append(&clone.older, ..known.older[:])
	append(&clone.held, ..known.held[:])
	reserve(&clone.lists, len(known.lists))
	for list in known.lists {
		copied := makeKnownDeviceList(list.hash, list.data, list.entries, allocator)
		copied.isNewest = list.isNewest
		append(&clone.lists, copied)
	}
	return clone
}

// Takes in a list from anybody: only the account key can have signed it. isNew is false for a list
// that was known (one whose name has been forgotten counts as new). After an error nothing has
// changed.
KnownDeviceLists_learn :: proc(
	known: ^KnownDeviceLists,
	data: []u8,
) -> (
	isNew: bool,
	err: DeviceListError,
) {
	if len(data) > DEVICE_LIST_MAX_BYTES {
		return false, .TrailingBytes
	}
	hash := hashDeviceList(data)
	for list in known.lists {
		if list.hash == hash {
			return false, .None
		}
	}
	buffer: [DEVICES_EVER_MAX]DeviceEntry
	list := verifyDeviceList(data, known.accountKey, buffer[:]) or_return
	isNew = !KnownDeviceLists_has(known, deviceListName(hash))
	if !KnownDeviceLists_accountKeyIsRemoved(known) {
		// A device that was there before is no computer that just got another key.
		after, _, found := deviceAfterAccountKey(known.accountKey, list.entries)
		_, wasKnown := deviceEntryIndex(known.devices[:], after.deviceKey)
		known.successor = found && !wasKnown ? after.deviceKey : {}
	}
	mergeDeviceEntries(&known.devices, list.entries)

	isNewest, newestCount := KnownDeviceLists_wouldBeNewest(known, hash, list.entries)
	// Only the holder of the account key can make so many lists of which none contains another.
	// What they say counts all the same.
	if newestCount >= DEVICE_LISTS_KNOWN_MAX {
		isNewest = false
	}
	if isNewest {
		for &other in known.lists {
			if other.isNewest && deviceEntriesContain(list.entries, other.entries) {
				other.isNewest = false
			}
		}
	}
	added := makeKnownDeviceList(hash, data, list.entries, known.lists.allocator)
	added.isNewest = isNewest
	append(&known.lists, added)
	KnownDeviceLists_prune(known)
	return isNew, .None
}

KnownDeviceLists_accountKeyIsRemoved :: proc(known: ^KnownDeviceLists) -> bool {
	return KnownDeviceLists_accountDevice(known).removedAt != 0
}

// Takes over from another reader of the same account which device goes on in the account key's
// place, when known heard of the account key's removal only with what that one knows. knew is
// whether it had heard of it before (KnownDeviceLists_accountKeyIsRemoved).
KnownDeviceLists_followSuccessor :: proc(
	known: ^KnownDeviceLists,
	knew: bool,
	other: ^KnownDeviceLists,
) {
	if !knew && KnownDeviceLists_accountKeyIsRemoved(other) {
		known.successor = other.successor
	}
}

// The device that goes on in the account key's place, with the account key's own entry: for
// everybody it is the computer that was there before, with another key. found is false when there
// is none, or when nobody can tell (deviceAfterAccountKey).
KnownDeviceLists_deviceAfterAccountKey :: proc(
	known: ^KnownDeviceLists,
) -> (
	device: DeviceEntry,
	account: DeviceEntry,
	found: bool,
) {
	if known.successor == {} {
		return {}, {}, false
	}
	index := deviceEntryIndex(known.devices[:], known.successor) or_return
	return known.devices[index], KnownDeviceLists_accountDevice(known), true
}

// The key that a computer has now which had deviceKey once. A note or a key backup from before the
// account had its passphrase names the account key for a computer that has another one since.
KnownDeviceLists_currentDevice :: proc(
	known: ^KnownDeviceLists,
	deviceKey: DevicePublicKeyBytes,
) -> DevicePublicKeyBytes {
	if deviceKey == DevicePublicKeyBytes(known.accountKey) {
		if device, _, found := KnownDeviceLists_deviceAfterAccountKey(known); found {
			return device.deviceKey
		}
	}
	return deviceKey
}

// Since when the account has the computer that goes by deviceKey now: a computer that got a new key
// in the account key's place has been there for longer than its key. 0 for one that is not listed.
KnownDeviceLists_deviceKnownSince :: proc(
	known: ^KnownDeviceLists,
	deviceKey: DevicePublicKeyBytes,
) -> u64 {
	if device, account, found := KnownDeviceLists_deviceAfterAccountKey(known);
	   found && device.deviceKey == deviceKey {
		return account.addedAt
	}
	index, isListed := deviceEntryIndex(known.devices[:], deviceKey)
	return isListed ? known.devices[index].addedAt : 0
}

// What a server does with a list that somebody brings (section 5.3).
DeviceListVerdict :: enum u8 {
	Store,
	NothingNew,
	// The account has DEVICE_LISTS_KNOWN_MAX lists or would have more than DEVICES_EVER_MAX
	// devices.
	Full,
}

// Decides about a valid list of this account, before KnownDeviceLists_learn takes it in.
// storedCount is the number of lists that the server has of the account. One that removes an active
// device is always stored: no limit may keep a removal out.
KnownDeviceLists_admit :: proc(
	known: ^KnownDeviceLists,
	data: []u8,
	storedCount: int,
) -> DeviceListVerdict {
	buffer: [DEVICES_EVER_MAX]DeviceEntry
	list, err := decodeDeviceList(data, buffer[:])
	if err != .None || list.accountKey != known.accountKey {
		return .NothingNew
	}
	implied := [1]DeviceEntry{accountKeyDevice(known.accountKey)}
	devices := len(known.devices) > 0 ? known.devices[:] : implied[:]
	total := len(devices)
	for entry in list.entries {
		index, found := deviceEntryIndex(devices, entry.deviceKey)
		if !found {
			total += 1
		} else if entry.removedAt != 0 && devices[index].removedAt == 0 {
			return .Store
		}
	}
	hash := hashDeviceList(data)
	if KnownDeviceLists_has(known, deviceListName(hash)) {
		return .NothingNew
	}
	if isNewest, _ := KnownDeviceLists_wouldBeNewest(known, hash, list.entries); !isNewest {
		return .NothingNew
	}
	if total > DEVICES_EVER_MAX || storedCount >= DEVICE_LISTS_KNOWN_MAX {
		return .Full
	}
	return .Store
}

// Which of the lists that a signature names are not known, to be fetched. names have to be valid
// (deviceListNamesAreValid), and the result is in the same order.
KnownDeviceLists_missing :: proc(
	known: ^KnownDeviceLists,
	names: []DeviceListName,
) -> (
	missing: DeviceListNames,
) {
	assert(len(names) <= DEVICE_LISTS_NAMED_MAX, "more names than a signature can have")
	for name in names {
		if !KnownDeviceLists_has(known, name) {
			missing.names[missing.count] = name
			missing.count += 1
		}
	}
	return missing
}

// Whether the list with this name is or was known.
KnownDeviceLists_has :: proc(known: ^KnownDeviceLists, name: DeviceListName) -> bool {
	for list in known.lists {
		if deviceListName(list.hash) == name {
			return true
		}
	}
	for older in known.older {
		if older == name {
			return true
		}
	}
	return false
}

// The names of the newest lists, ascending: what a signature of this account's device names. False
// if there are more than DEVICE_LISTS_NAMED_MAX: then a new list has to join them first.
KnownDeviceLists_names :: proc(known: ^KnownDeviceLists) -> (names: DeviceListNames, ok: bool) {
	for list in known.lists {
		if !list.isNewest {
			continue
		}
		if names.count == DEVICE_LISTS_NAMED_MAX {
			return {}, false
		}
		name := deviceListName(list.hash)
		index := names.count
		for index > 0 && deviceListNameIsBefore(name, names.names[index - 1]) {
			names.names[index] = names.names[index - 1]
			index -= 1
		}
		names.names[index] = name
		names.count += 1
	}
	return names, true
}

// The list that a member log entry names for this account: the newest one with the smallest hash.
// The creator of a room passes its own device, which has to be active in the list it names,
// because nothing else in the log says yet that it is one. Zero without a list.
KnownDeviceLists_logList :: proc(
	known: ^KnownDeviceLists,
	creator := DevicePublicKeyBytes{},
) -> DeviceListHash {
	found := DeviceListHash{}
	for list in known.lists {
		if !list.isNewest {
			continue
		}
		if creator != {} {
			index, listed := deviceEntryIndex(list.entries, creator)
			if !listed || list.entries[index].removedAt != 0 {
				continue
			}
		}
		if found == {} || deviceListHashIsBefore(list.hash, found) {
			found = list.hash
		}
	}
	return found
}

// Says which lists to keep in full even when they are no longer newest: those that the account's
// current key bundles name (section 10.5), all of them at once, in place of the earlier ones. Names
// after the first DEVICE_LISTS_HELD_MAX different ones are ignored, and their lists contain nothing
// for KnownDeviceLists_coverRemovals. The bundles of the devices that count never have more. Pass
// only those (activeDevices): the names of a sixth device, or of a removed one, could push out the
// names of a device that counts, and nobody could encrypt for that one after a removal.
//
// When bundles and lists come together, this comes before KnownDeviceLists_learn. Otherwise a named
// list that is no longer newest is dropped as it is learned, only its name stays, and
// KnownDeviceLists_coverRemovals says no until the list has been fetched again.
KnownDeviceLists_hold :: proc(known: ^KnownDeviceLists, names: []DeviceListName) {
	clear(&known.held)
	for name in names {
		if len(known.held) < DEVICE_LISTS_HELD_MAX && !deviceListNamesHave(known.held[:], name) {
			append(&known.held, name)
		}
	}
	KnownDeviceLists_prune(known)
}

// Whether the lists with these names together contain every removal that is known (section 10.5).
// Whoever knows of a removal uses a key bundle of the account's other devices only if this holds
// for the lists its signature names. A list that is not there in full contains nothing. The
// account key's own entry is left out: it is removed when the account is locked, and whoever has
// that key could sign lists of their own anyway.
KnownDeviceLists_coverRemovals :: proc(
	known: ^KnownDeviceLists,
	names: []DeviceListName,
) -> bool {
	for device in known.devices {
		if device.removedAt == 0 || IdentityPublicKeyBytes(device.deviceKey) == known.accountKey {
			continue
		}
		covered := false
		for list in known.lists {
			if !deviceListNamesHave(names, deviceListName(list.hash)) {
				continue
			}
			index, found := deviceEntryIndex(list.entries, device.deviceKey)
			if found && list.entries[index].removedAt != 0 {
				covered = true
				break
			}
		}
		if !covered {
			return false
		}
	}
	return true
}

@(private = "file")
makeKnownDeviceList :: proc(
	hash: DeviceListHash,
	data: []u8,
	entries: []DeviceEntry,
	allocator: runtime.Allocator,
) -> KnownDeviceList {
	list := KnownDeviceList {
		hash    = hash,
		data    = make([]u8, len(data), allocator),
		entries = make([]DeviceEntry, len(entries), allocator),
	}
	copy(list.data, data)
	copy(list.entries, entries)
	return list
}

// Whether list is not newest because of other: other contains it, and if they contain each other,
// has the smaller hash.
@(private = "file")
deviceListComesAfter :: proc(other, list: KnownDeviceList) -> bool {
	return deviceEntriesContain(other.entries, list.entries) &&
		(!deviceEntriesContain(list.entries, other.entries) ||
				deviceListHashIsBefore(other.hash, list.hash))
}

// Whether no newest list contains one with these entries, and how many newest ones there are.
@(private = "file")
KnownDeviceLists_wouldBeNewest :: proc(
	known: ^KnownDeviceLists,
	hash: DeviceListHash,
	entries: []DeviceEntry,
) -> (
	isNewest: bool,
	newestCount: int,
) {
	isNewest = true
	for other in known.lists {
		if !other.isNewest {
			continue
		}
		newestCount += 1
		if deviceListComesAfter(other, KnownDeviceList{hash = hash, entries = entries}) {
			isNewest = false
		}
	}
	return isNewest, newestCount
}

// Keeps only the names of the lists that are neither newest nor held.
@(private = "file")
KnownDeviceLists_prune :: proc(known: ^KnownDeviceLists) {
	allocator := known.lists.allocator
	for index := 0; index < len(known.lists); {
		list := known.lists[index]
		name := deviceListName(list.hash)
		if list.isNewest || deviceListNamesHave(known.held[:], name) {
			index += 1
			continue
		}
		delete(list.data, allocator)
		delete(list.entries, allocator)
		ordered_remove(&known.lists, index)
		if deviceListNamesHave(known.older[:], name) {
			continue
		}
		if len(known.older) >= DEVICE_LISTS_KNOWN_MAX {
			ordered_remove(&known.older, 0)
		}
		append(&known.older, name)
	}
}

// ---------------------------------------------------------------------------------------------
// Internals.

@(private)
deviceListNameIsBefore :: proc(a, b: DeviceListName) -> bool {
	a, b := a, b
	return bytesCompare(a[:], b[:]) < 0
}

@(private = "file")
deviceListHashIsBefore :: proc(a, b: DeviceListHash) -> bool {
	a, b := a, b
	return bytesCompare(a[:], b[:]) < 0
}

deviceListNamesHave :: proc(names: []DeviceListName, name: DeviceListName) -> bool {
	for candidate in names {
		if candidate == name {
			return true
		}
	}
	return false
}

// The device of an account without a list.
accountKeyDevice :: proc(accountKey: IdentityPublicKeyBytes) -> DeviceEntry {
	return DeviceEntry{deviceKey = DevicePublicKeyBytes(accountKey)}
}

// Where deviceKey is in entries (ascending by device key), or where it would go.
@(private)
deviceEntryIndex :: proc(
	entries: []DeviceEntry,
	deviceKey: DevicePublicKeyBytes,
) -> (
	index: int,
	found: bool,
) {
	deviceKey := deviceKey
	low, high := 0, len(entries)
	for low < high {
		middle := (low + high) / 2
		order := bytesCompare(entries[middle].deviceKey[:], deviceKey[:])
		if order == 0 {
			return middle, true
		}
		if order < 0 {
			low = middle + 1
		} else {
			high = middle
		}
	}
	return low, false
}

@(private = "file")
earliestRemoval :: proc(a, b: u64) -> u64 {
	if a == 0 || b == 0 {
		return max(a, b)
	}
	return min(a, b)
}

@(private = "file")
deviceTags :: proc(entries: []DeviceEntry, tags: ^[DEVICES_EVER_MAX]DeviceTag) {
	for entry, index in entries {
		tags[index] = deviceTag(entry.deviceKey)
	}
}

// Not removed, and no device before it has its tag.
@(private = "file")
deviceIsActiveAt :: proc(entries: []DeviceEntry, tags: []DeviceTag, index: int) -> bool {
	if entries[index].removedAt != 0 {
		return false
	}
	for other, otherIndex in entries {
		if otherIndex != index &&
		   tags[otherIndex] == tags[index] &&
		   deviceEntryIsBefore(other, entries[index]) {
			return false
		}
	}
	return true
}

// Whether entries can be what mergeDeviceEntries made for the account. Unlike a list's they may
// have two devices with one tag, or no active one.
@(private = "file")
mergedDevicesAreValid :: proc(accountKey: IdentityPublicKeyBytes, entries: []DeviceEntry) -> bool {
	if len(entries) > DEVICES_EVER_MAX {
		return false
	}
	for &entry, index in entries {
		if entry.addedAt == 0 ||
		   (entry.removedAt != 0 && entry.removedAt < entry.addedAt) ||
		   (index > 0 &&
				   bytesCompare(entries[index - 1].deviceKey[:], entry.deviceKey[:]) >= 0) {
			return false
		}
	}
	_, hasAccountKey := deviceEntryIndex(entries, DevicePublicKeyBytes(accountKey))
	return hasAccountKey
}

// Merged devices as bytes, for a client's own files: each as in a list, one after another.
encodeDeviceEntries :: proc(entries: []DeviceEntry, dst: []u8) -> []u8 {
	writer := e2eeWriter(dst[:len(entries) * DEVICE_ENTRY_SIZE])
	for entry in entries {
		writeDeviceEntry(&writer, entry)
	}
	return dst[:writer.offset]
}

// The reverse. False if data has not a whole number of entries, or more than entries can take.
// Nothing else is checked (KnownDeviceLists_restore does that).
decodeDeviceEntries :: proc(
	data: []u8,
	entries: []DeviceEntry,
) -> (
	decoded: []DeviceEntry,
	ok: bool,
) {
	count := len(data) / DEVICE_ENTRY_SIZE
	if len(data) % DEVICE_ENTRY_SIZE != 0 || count > len(entries) {
		return nil, false
	}
	reader := e2eeReader(data)
	for &entry in entries[:count] {
		entry = readDeviceEntry(&reader)
	}
	return entries[:count], true
}

@(private = "file")
readDeviceEntry :: proc(reader: ^E2EEReader) -> (entry: DeviceEntry) {
	copy(entry.deviceKey[:], e2eeReadBytes(reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	entry.addedAt = e2eeReadU64(reader)
	entry.removedAt = e2eeReadU64(reader)
	return entry
}

@(private)
writeDeviceEntry :: proc(writer: ^E2EEWriter, entry: DeviceEntry) {
	entry := entry
	e2eeWriteBytes(writer, entry.deviceKey[:])
	e2eeWriteU64(writer, entry.addedAt)
	e2eeWriteU64(writer, entry.removedAt)
}

// The rules for a list's entries, shared by signing and decoding.
@(private = "file")
checkDeviceEntries :: proc(
	accountKey: IdentityPublicKeyBytes,
	entries: []DeviceEntry,
) -> DeviceListError {
	if len(entries) == 0 || len(entries) > DEVICES_EVER_MAX {
		return .BadCount
	}
	hasAccountKey, hasActive := false, false
	tags: [DEVICES_EVER_MAX]DeviceTag
	for &entry, index in entries {
		if index > 0 &&
		   bytesCompare(entries[index - 1].deviceKey[:], entry.deviceKey[:]) >= 0 {
			return .BadOrder
		}
		if entry.addedAt == 0 {
			return .BadAddedAt
		}
		if entry.removedAt != 0 && entry.removedAt < entry.addedAt {
			return .BadRemovedAt
		}
		hasAccountKey |= IdentityPublicKeyBytes(entry.deviceKey) == accountKey
		hasActive |= entry.removedAt == 0
	}
	if !hasAccountKey {
		return .NoAccountEntry
	}
	if !hasActive {
		return .NoActiveDevice
	}
	deviceTags(entries, &tags)
	for tag, index in tags[:len(entries)] {
		for other in tags[:index] {
			if other == tag {
				return .DuplicateTag
			}
		}
	}
	return .None
}

@(private = "file")
signDeviceListBytes :: proc(
	accountPrivateKey: IdentityPrivateKeyBytes,
	body: []u8,
) -> (
	SignatureBytes,
	bool,
) {
	signed: [len(DEVICE_LIST_DOMAIN) + DEVICE_LIST_MAX_BYTES]u8
	writer := e2eeWriter(signed[:])
	e2eeWriteString(&writer, DEVICE_LIST_DOMAIN)
	e2eeWriteBytes(&writer, body)
	return signBytes(accountPrivateKey, signed[:writer.offset])
}
