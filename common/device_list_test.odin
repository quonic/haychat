package common

import "core:fmt"
import "core:slice"
import "core:testing"

// Vectors from dev/tools/e2ee-vectors.py (device_list_vectors).
@(private = "file")
KAT_DEVICE_LIST ::
	"015b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f415271924580651a69000000" +
	"0003005b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f41527192450071166900" +
	"00000000000000000000007f121db6e189d07ba115bbbd208ceae5d2cc9ccf9ac98eecde97b87efa" +
	"42ca7c001419690000000080651a6900000000d3be9547333ed2c9a39590d000166b65da46dcb3bb" +
	"49f0105e19d2bed402509680c21769000000000000000000000000648f7fec364a870871fce35456" +
	"a6cb2188ff7cefdc6fb30fa1a8dced14c80bbbd398491e96461ecd3b23c04d60b5d62b03fe2dc1d4" +
	"621b9d3d74f20b1a3d5606"
@(private = "file")
KAT_DEVICE_LIST_HASH :: "057e279c0408ab3da18cf858aec182c45c6d32b91cd9282c21d33fb407aeb4e8"
@(private = "file")
KAT_DEVICE_TAG :: "bfb26f0ff67db562"

@(private = "file")
decodeErrorOf :: proc(data: []u8) -> DeviceListError {
	entries: [DEVICES_EVER_MAX]DeviceEntry
	_, err := decodeDeviceList(data, entries[:])
	return err
}

@(private = "file")
verifyErrorOf :: proc(data: []u8, accountKey: IdentityPublicKeyBytes) -> DeviceListError {
	entries: [DEVICES_EVER_MAX]DeviceEntry
	_, err := verifyDeviceList(data, accountKey, entries[:])
	return err
}

@(private = "file")
entriesEqual :: proc(a, b: []DeviceEntry) -> bool {
	if len(a) != len(b) {
		return false
	}
	for entry, index in a {
		if entry != b[index] {
			return false
		}
	}
	return true
}

// alice's list of the vectors: her account key, a phone and a removed laptop.
@(private = "file")
vectorEntries :: proc() -> []DeviceEntry {
	created := DEVICE_TEST_CREATED_AT
	day := DEVICE_TEST_DAY
	return deviceTestSorted(
		DeviceEntry{deviceTestKey("alice").device, created, 0},
		DeviceEntry{deviceTestKey("alice-phone").device, created + day, 0},
		DeviceEntry{deviceTestKey("alice-laptop").device, created + 2 * day, created + 3 * day},
	)
}

// count made-up devices with the account key among them, all added at created + their number.
@(private = "file")
manyEntries :: proc(account: DeviceTestKey, count: int, created: u64) -> []DeviceEntry {
	entries := make([]DeviceEntry, count, context.temp_allocator)
	entries[0] = {account.device, created, 0}
	for index in 1 ..< count {
		entries[index] = {deviceTestFakeKey(index), created + u64(index), 0}
	}
	deviceTestSort(entries)
	return entries
}

@(test)
testDeviceListVector :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	entries := vectorEntries()
	createdAt := DEVICE_TEST_CREATED_AT + 3 * DEVICE_TEST_DAY
	buffer: [DEVICE_LIST_MAX_BYTES]u8
	n, err := signDeviceList(alice.private, createdAt, entries, buffer[:])
	assert(err == .None, fmt.tprintf("expected the list to be signed, got %v", err))
	list := buffer[:n]
	deviceTestExpectHex("list", list, KAT_DEVICE_LIST)
	hash := hashDeviceList(list)
	deviceTestExpectHex("hash", hash[:], KAT_DEVICE_LIST_HASH)
	name := deviceListName(hash)
	assert(string(name[:]) == string(hash[:16]), "the name is the first half of the hash")
	tag := deviceTag(deviceTestKey("alice-phone").device)
	deviceTestExpectHex("tag", tag[:], KAT_DEVICE_TAG)

	decodedEntries: [DEVICES_EVER_MAX]DeviceEntry
	decoded, verifyErr := verifyDeviceList(list, alice.public, decodedEntries[:])
	assert(verifyErr == .None, fmt.tprintf("expected the list to verify, got %v", verifyErr))
	assert(decoded.accountKey == alice.public, "expected alice's account key")
	assert(decoded.createdAt == createdAt, "expected the time back")
	assert(entriesEqual(decoded.entries, entries), "expected the entries back")

	// A changed byte at every position.
	for index in 0 ..< len(list) {
		list[index] ~= 1 << uint(index % 8)
		known := KnownDeviceLists_init(alice.public)
		_, learnErr := KnownDeviceLists_learn(&known, list)
		assert(learnErr != .None, fmt.tprintf("byte %d changed: expected an error", index))
		assert(
			len(known.devices) == 0 && len(known.lists) == 0 && len(known.older) == 0,
			fmt.tprintf("byte %d changed: expected nothing to be learned", index),
		)
		KnownDeviceLists_deinit(&known)
		list[index] ~= 1 << uint(index % 8)
	}
}

// Lists that are signed by the right key but break a rule.
@(test)
testDeviceListRefusals :: proc(t: ^testing.T) {
	_ = t
	alice, bob := deviceTestKey("alice"), deviceTestKey("bob")
	created := DEVICE_TEST_CREATED_AT
	own := DeviceEntry{alice.device, created, 0}
	first := DeviceEntry{deviceTestFakeKey(1), created + 1, 0}
	second := DeviceEntry{deviceTestFakeKey(2), created + 2, 0}
	sameTagA := DeviceEntry{deviceTestHexKey(DEVICE_TEST_SAME_TAG_A), created + 1, 0}
	sameTagB := DeviceEntry{deviceTestHexKey(DEVICE_TEST_SAME_TAG_B), created + 2, 0}
	assert(deviceTag(sameTagA.deviceKey) == deviceTag(sameTagB.deviceKey), "expected one tag")
	assert(sameTagA.deviceKey != sameTagB.deviceKey, "expected two keys")

	with :: proc(entry: DeviceEntry, addedAt, removedAt: u64) -> DeviceEntry {
		return {entry.deviceKey, addedAt, removedAt}
	}
	swapped := deviceTestSorted(own, first, second)
	swapped[0], swapped[1] = swapped[1], swapped[0]
	twice := []DeviceEntry{own, own}
	cases := [?]struct {
		what:    string,
		entries: []DeviceEntry,
		err:     DeviceListError,
	} {
		{"no entry", {}, .BadCount},
		{"65 entries", manyEntries(alice, 65, created), .BadCount},
		{"two entries swapped", swapped, .BadOrder},
		{"a device twice", twice, .BadOrder},
		{"addedAt 0", deviceTestSorted(own, with(first, 0, 0)), .BadAddedAt},
		{
			"removed before added",
			deviceTestSorted(own, with(first, created, created - 1)),
			.BadRemovedAt,
		},
		{"no account key", deviceTestSorted(first, second), .NoAccountEntry},
		{
			"no active device",
			deviceTestSorted(with(own, created, created), with(first, created, created + 9)),
			.NoActiveDevice,
		},
		{"two equal tags", deviceTestSorted(own, sameTagA, sameTagB), .DuplicateTag},
		{
			"two equal tags, one removed",
			deviceTestSorted(own, sameTagA, with(sameTagB, created + 2, created + 3)),
			.DuplicateTag,
		},
	}
	buffer: [DEVICE_LIST_MAX_BYTES]u8
	for testCase in cases {
		_, err := signDeviceList(alice.private, created, testCase.entries, buffer[:])
		assert(err == testCase.err, fmt.tprintf("%s, signing: %v", testCase.what, err))
		data := deviceTestRawList(alice, created, testCase.entries)
		err = decodeErrorOf(data)
		assert(err == testCase.err, fmt.tprintf("%s, decoding: %v", testCase.what, err))
		err = verifyErrorOf(data, alice.public)
		assert(err == testCase.err, fmt.tprintf("%s, verifying: %v", testCase.what, err))
	}

	// What is allowed: removed in the second of the addition, two devices of one second, a locked
	// account key.
	allowed := [?][]DeviceEntry {
		{own},
		deviceTestSorted(own, with(first, created, created)),
		deviceTestSorted(own, with(first, created, 0), with(second, created, 0)),
		deviceTestSorted(with(own, created, created + 5), first),
	}
	for entries in allowed {
		data := deviceTestRawList(alice, 0, entries)
		assert(verifyErrorOf(data, alice.public) == .None, "expected an allowed list to verify")
	}

	// Lengths, format, account and signature.
	entries := deviceTestSorted(own, first, second)
	data := deviceTestRawList(alice, created, entries)
	for length in 0 ..< len(data) {
		err := decodeErrorOf(data[:length])
		assert(err == .Truncated, fmt.tprintf("expected %d bytes to be Truncated: %v", length, err))
	}
	longer := make([]u8, len(data) + 1, context.temp_allocator)
	copy(longer, data)
	assert(decodeErrorOf(longer) == .TrailingBytes, "expected a further byte to be refused")
	for format in ([?]u8{0, 2, 255}) {
		data[0] = format
		assert(decodeErrorOf(data) == .UnsupportedFormat, "expected another format to be refused")
	}
	data[0] = 1
	short: [2]DeviceEntry
	_, err := decodeDeviceList(data, short[:])
	assert(err == .BufferTooSmall, "expected a small buffer of entries to be refused")
	_, err = signDeviceList(alice.private, created, entries, buffer[:len(data) - 1])
	assert(err == .BufferTooSmall, "expected a small buffer of bytes to be refused")
	assert(verifyErrorOf(data, bob.public) == .WrongAccount, "expected another account refused")

	// Bob signs a list that says it is alice's, and one with his own signature for hers.
	forged := deviceTestListBody(alice.public, created, entries)
	copy(forged, data[:len(data) - 64])
	bobEntries := deviceTestSorted({bob.device, created, 0}, first, second)
	bobs := deviceTestRawList(bob, created, bobEntries)
	copy(forged[len(forged) - 64:], bobs[len(bobs) - 64:])
	assert(verifyErrorOf(forged, alice.public) == .BadSignature, "expected a forgery refused")

	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	huge := make([]u8, DEVICE_LIST_MAX_BYTES + 1, context.temp_allocator)
	_, err = KnownDeviceLists_learn(&known, huge)
	assert(err == .TrailingBytes, "expected too many bytes to be refused before hashing them")
}

@(test)
testDeviceListSizes :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	assert(DEVICES_ACTIVE_MAX == 5 && DEVICES_EVER_MAX == 64, "expected the decided limits")
	assert(DEVICE_LISTS_NAMED_MAX == 4 && DEVICE_LISTS_KNOWN_MAX == 256, "expected the limits")
	assert(DEVICE_LIST_FIXED_SIZE == 107 && DEVICE_ENTRY_SIZE == 48, "expected the layout")
	assert(DEVICE_LIST_MAX_BYTES == 3179, "expected 3,179 bytes for 64 devices")
	sizes := [?][2]int{{1, 155}, {3, 251}, {5, 347}, {64, 3179}}
	buffer: [DEVICE_LIST_MAX_BYTES]u8
	for size in sizes {
		entries := manyEntries(alice, size[0], DEVICE_TEST_CREATED_AT)
		n, err := signDeviceList(alice.private, 1, entries, buffer[:])
		assert(err == .None, fmt.tprintf("%d devices: %v", size[0], err))
		assert(n == size[1], fmt.tprintf("expected %d bytes, got %d", size[1], n))
		assert(deviceListSize(size[0]) == n, "expected deviceListSize to agree")
		assert(verifyErrorOf(buffer[:n], alice.public) == .None, "expected the list to verify")
	}
}

@(test)
testDeviceListRandomMutations :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	random := DeviceTestRandom{0x86}
	decodedCount := 0
	for round in 0 ..< 40 {
		entries := manyEntries(alice, 1 + deviceTestBelow(&random, 7), DEVICE_TEST_CREATED_AT)
		for &entry in entries[1:] {
			if deviceTestBelow(&random, 3) == 0 {
				entry.removedAt = entry.addedAt + u64(deviceTestBelow(&random, 1000))
			}
		}
		entries[0].removedAt = 0
		data := deviceTestRawList(alice, deviceTestNext(&random), entries)
		assert(verifyErrorOf(data, alice.public) == .None, "expected the list itself to verify")
		for step in 0 ..< 400 {
			changed := deviceTestMutate(&random, data)
			buffer: [DEVICES_EVER_MAX]DeviceEntry
			list, err := decodeDeviceList(changed, buffer[:])
			if err != .None {
				continue
			}
			// Whatever decodes has this one encoding.
			decodedCount += 1
			again := deviceTestListBody(list.accountKey, list.createdAt, list.entries)
			copy(again[len(again) - 64:], list.signature[:])
			assert(
				string(again) == string(changed),
				fmt.tprintf("round %d, step %d: expected one encoding", round, step),
			)
			if step < 60 && string(changed) != string(data) {
				err = verifyErrorOf(changed, alice.public)
				assert(
					err == .BadSignature || err == .WrongAccount,
					fmt.tprintf("round %d, step %d: %v", round, step, err),
				)
			}
		}
		free_all(context.temp_allocator)
	}
	assert(decodedCount > 1000, "expected many changed lists to decode")
}

// ---------------------------------------------------------------------------------------------
// Merging.

// What merging has to give, written without the code under test: a map per field.
@(private = "file")
expectedMerge :: proc(lists: [][]DeviceEntry) -> []DeviceEntry {
	added := make(map[DevicePublicKeyBytes]u64, context.temp_allocator)
	removed := make(map[DevicePublicKeyBytes]u64, context.temp_allocator)
	for list in lists {
		for entry in list {
			time, found := added[entry.deviceKey]
			added[entry.deviceKey] = found ? min(time, entry.addedAt) : entry.addedAt
			if entry.removedAt != 0 {
				time, found = removed[entry.deviceKey]
				removed[entry.deviceKey] = found ? min(time, entry.removedAt) : entry.removedAt
			}
		}
	}
	entries := make([dynamic]DeviceEntry, context.temp_allocator)
	for key, time in added {
		append(&entries, DeviceEntry{key, time, removed[key]})
	}
	deviceTestSort(entries[:])
	return entries[:]
}

@(test)
testMergeDeviceEntriesInEveryOrder :: proc(t: ^testing.T) {
	_ = t
	random := DeviceTestRandom{1}
	LISTS :: 4
	orders := make([dynamic][LISTS]int)
	defer delete(orders)
	for a in 0 ..< LISTS {
		for b in 0 ..< LISTS {
			for c in 0 ..< LISTS {
				d := 6 - a - b - c
				if a != b && a != c && b != c {
					append(&orders, [LISTS]int{a, b, c, d})
				}
			}
		}
	}
	assert(len(orders) == 24, "expected every order of four lists")
	for round in 0 ..< 60 {
		lists: [LISTS][]DeviceEntry
		for &list in lists {
			entries := make([dynamic]DeviceEntry, context.temp_allocator)
			for number in 0 ..< 16 {
				if deviceTestBelow(&random, 3) != 0 {
					// Few different times, so that equal ones are frequent.
					entry := DeviceEntry{deviceTestFakeKey(number), 1, 0}
					entry.addedAt += u64(deviceTestBelow(&random, 4))
					if deviceTestBelow(&random, 3) == 0 {
						entry.removedAt = entry.addedAt + u64(deviceTestBelow(&random, 4))
					}
					append(&entries, entry)
				}
			}
			deviceTestSort(entries[:])
			list = entries[:]
		}
		expected := expectedMerge(lists[:])
		for order in orders {
			merged := make([dynamic]DeviceEntry)
			defer delete(merged)
			for index in order {
				mergeDeviceEntries(&merged, lists[index])
				// Merging a list twice changes nothing.
				before := len(merged)
				mergeDeviceEntries(&merged, lists[index])
				assert(len(merged) == before, "expected no new device")
				assert(deviceEntriesContain(merged[:], lists[index]), "expected the list's say")
			}
			assert(
				entriesEqual(merged[:], expected),
				fmt.tprintf("round %d, order %v: expected the same result", round, order),
			)
		}
		free_all(context.temp_allocator)
	}
}

@(test)
testMergeDeviceEntriesOverTheLimit :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	merged := make([dynamic]DeviceEntry)
	defer delete(merged)
	mergeDeviceEntries(&merged, manyEntries(alice, 62, 1000))
	assert(len(merged) == 62, "expected 62 devices")

	// Another list knows five of these, removes one, and has four that are new. The first two by
	// the time they were added are taken, and the removal counts.
	entries := make([dynamic]DeviceEntry, context.temp_allocator)
	for number in 1 ..= 5 {
		append(&entries, DeviceEntry{deviceTestFakeKey(number), 1000 + u64(number), 0})
	}
	entries[2].removedAt = 5000
	late := [?]u64{4000, 2000, 3000, 2000}
	for addedAt, index in late {
		append(&entries, DeviceEntry{deviceTestFakeKey(100 + index), addedAt, 0})
	}
	append(&entries, DeviceEntry{alice.device, 1000, 0})
	deviceTestSort(entries[:])
	mergeDeviceEntries(&merged, entries[:])
	assert(len(merged) == 64, "expected no more than 64 devices")
	for index in 0 ..< 4 {
		_, found := deviceEntryIndex(merged[:], deviceTestFakeKey(100 + index))
		assert(found == (late[index] == 2000), fmt.tprintf("late device %d: %v", index, found))
	}
	removed, found := deviceEntryIndex(merged[:], deviceTestFakeKey(3))
	assert(found && merged[removed].removedAt == 5000, "expected the removal to count")
	for index in 1 ..< len(merged) {
		assert(
			string(merged[index - 1].deviceKey[:]) < string(merged[index].deviceKey[:]),
			"expected the order of the keys",
		)
	}

	// Full: only removals are taken.
	mergeDeviceEntries(&merged, []DeviceEntry{{deviceTestFakeKey(200), 1, 0}})
	assert(len(merged) == 64, "expected no 65th device")
	mergeDeviceEntries(&merged, []DeviceEntry{{deviceTestFakeKey(4), 1004, 6000}})
	removed, found = deviceEntryIndex(merged[:], deviceTestFakeKey(4))
	assert(found && merged[removed].removedAt == 6000, "expected a removal in a full set to count")
}

@(test)
testActiveDevices :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	buffer: [DEVICES_ACTIVE_MAX]DeviceEntry

	// Without a list the account key is the only device.
	active := activeDevices(alice.public, nil, &buffer)
	assert(len(active) == 1 && active[0].deviceKey == alice.device, "expected the account key")
	known, isActive := deviceStatus(alice.public, nil, alice.device)
	assert(known && isActive, "expected the account key to be active")
	known, isActive = deviceStatus(alice.public, nil, deviceTestFakeKey(1))
	assert(!known && !isActive, "expected another key to be unknown")

	// Seven active ones and one removed: the first five by (addedAt, device key) count. Of three
	// that were added in the same second only two still fit.
	merged := make([dynamic]DeviceEntry)
	defer delete(merged)
	sameSecond := [3]DeviceEntry{}
	for &entry, index in sameSecond {
		entry = {deviceTestFakeKey(10 + index), 500, 0}
	}
	deviceTestSort(sameSecond[:])
	mergeDeviceEntries(
		&merged,
		deviceTestSorted(
			{alice.device, 100, 0},
			{deviceTestFakeKey(1), 300, 0},
			{deviceTestFakeKey(2), 200, 0},
			{deviceTestFakeKey(3), 900, 0},
			{deviceTestFakeKey(4), 50, 60},
			sameSecond[0],
			sameSecond[1],
			sameSecond[2],
		),
	)
	active = activeDevices(alice.public, merged[:], &buffer)
	expected := deviceTestSorted(
		{alice.device, 100, 0},
		{deviceTestFakeKey(1), 300, 0},
		{deviceTestFakeKey(2), 200, 0},
		sameSecond[0],
		sameSecond[1],
	)
	assert(entriesEqual(active, expected), fmt.tprintf("expected the first five, got %v", active))
	// A sixth one can still sign, a removed one cannot.
	known, isActive = deviceStatus(alice.public, merged[:], sameSecond[2].deviceKey)
	assert(known && isActive, "expected the sixth device to be active")
	known, isActive = deviceStatus(alice.public, merged[:], deviceTestFakeKey(4))
	assert(known && !isActive, "expected the removed device to be known and not active")

	// Two lists can each have one of two devices with the same tag. Only the first counts, also
	// after it was removed.
	a := deviceTestHexKey(DEVICE_TEST_SAME_TAG_A)
	b := deviceTestHexKey(DEVICE_TEST_SAME_TAG_B)
	for removedAt in ([?]u64{0, 40}) {
		clear(&merged)
		mergeDeviceEntries(&merged, deviceTestSorted({alice.device, 10, 0}, {a, 30, removedAt}))
		mergeDeviceEntries(&merged, deviceTestSorted({alice.device, 10, 0}, {b, 20, 0}))
		device, found := findDeviceByTag(alice.public, merged[:], deviceTag(a))
		assert(found && device.deviceKey == b, "expected the device that was added first")
		known, isActive = deviceStatus(alice.public, merged[:], a)
		assert(known && !isActive, "expected the second device of a tag not to count")
		active = activeDevices(alice.public, merged[:], &buffer)
		assert(len(active) == 2, fmt.tprintf("expected two devices to count, got %v", active))

		clear(&merged)
		mergeDeviceEntries(&merged, deviceTestSorted({alice.device, 10, 0}, {a, 15, removedAt}))
		mergeDeviceEntries(&merged, deviceTestSorted({alice.device, 10, 0}, {b, 20, 0}))
		known, isActive = deviceStatus(alice.public, merged[:], b)
		assert(known && !isActive, "expected the second device of a tag not to count")
		active = activeDevices(alice.public, merged[:], &buffer)
		assert(len(active) == (removedAt == 0 ? 2 : 1), "expected the first one's removal to stay")
	}
}

@(test)
testAddAndRemoveDevice :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	devices := make([dynamic]DeviceEntry)
	defer delete(devices)
	first := deviceTestFakeKey(1)
	assert(addDevice(&devices, alice.device, 0) == .BadAddedAt, "expected a clock at 0 refused")
	assert(addDevice(&devices, alice.device, 100) == .None, "expected the account key")
	assert(removeDevice(&devices, alice.device, 101) == .LastDevice, "expected the last to stay")
	assert(removeDevice(&devices, first, 101) == .UnknownDevice, "expected an unknown device")
	assert(addDevice(&devices, first, 200) == .None, "expected a second device")
	assert(addDevice(&devices, first, 201) == .DeviceExists, "expected it only once")
	// This computer's clock is behind the one that added the device.
	assert(removeDevice(&devices, first, 150) == .None, "expected the removal")
	index, _ := deviceEntryIndex(devices[:], first)
	assert(devices[index].removedAt == 200, "expected a removal not before the addition")
	assert(removeDevice(&devices, first, 300) == .AlreadyRemoved, "expected one removal")
	assert(addDevice(&devices, first, 300) == .DeviceExists, "expected a removed one to stay so")

	a := deviceTestHexKey(DEVICE_TEST_SAME_TAG_A)
	b := deviceTestHexKey(DEVICE_TEST_SAME_TAG_B)
	assert(addDevice(&devices, a, 300) == .None, "expected a device")
	assert(addDevice(&devices, b, 301) == .DuplicateTag, "expected its tag only once")
	for number in 2 ..= 4 {
		assert(addDevice(&devices, deviceTestFakeKey(number), 400) == .None, "expected five")
	}
	assert(addDevice(&devices, deviceTestFakeKey(5), 400) == .TooManyActive, "expected no sixth")
	// Locking the account: with five devices the account key goes first.
	assert(removeDevice(&devices, alice.device, 500) == .None, "expected the account key to go")
	assert(addDevice(&devices, deviceTestFakeKey(5), 500) == .None, "expected its place free")

	// Every state on the way can be signed and read, up to 64 devices.
	buffer: [DEVICE_LIST_MAX_BYTES]u8
	for number := 6; len(devices) < DEVICES_EVER_MAX; number += 1 {
		assert(removeDevice(&devices, deviceTestFakeKey(number - 1), 600) == .None, "removal")
		assert(addDevice(&devices, deviceTestFakeKey(number), 600) == .None, "addition")
		n, err := signDeviceList(alice.private, 600, devices[:], buffer[:])
		assert(err == .None, fmt.tprintf("%d devices: %v", len(devices), err))
		assert(decodeErrorOf(buffer[:n]) == .None, "expected the list to decode")
	}
	assert(removeDevice(&devices, a, 700) == .None, "expected room for an active one")
	assert(addDevice(&devices, deviceTestFakeKey(99), 700) == .TooManyDevices, "expected no 65th")
}

// ---------------------------------------------------------------------------------------------
// KnownDeviceLists.

@(test)
testKnownDeviceLists :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	own := DeviceEntry{alice.device, 100, 0}
	phone := DeviceEntry{deviceTestFakeKey(1), 200, 0}
	laptop := DeviceEntry{deviceTestFakeKey(2), 300, 0}
	tablet := DeviceEntry{deviceTestFakeKey(3), 300, 0}
	phoneRemoved := DeviceEntry{phone.deviceKey, 200, 400}

	start := deviceTestList(alice, 200, own, phone)
	withLaptop := deviceTestList(alice, 300, own, phone, laptop)
	withTablet := deviceTestList(alice, 300, own, phone, tablet)
	withoutPhone := deviceTestList(alice, 400, own, phoneRemoved, tablet)
	joined := deviceTestList(alice, 500, own, phoneRemoved, laptop, tablet)

	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	names, ok := KnownDeviceLists_names(&known)
	assert(ok && names.count == 0, "expected no names without a list")
	assert(KnownDeviceLists_logList(&known) == {}, "expected no list for the log")
	assert(KnownDeviceLists_coverRemovals(&known, nil), "expected no removal without a list")

	isNew, err := KnownDeviceLists_learn(&known, start)
	assert(isNew && err == .None, "expected a new list")
	isNew, err = KnownDeviceLists_learn(&known, start)
	assert(!isNew && err == .None, "expected the same list to be known")
	deviceTestLearn(&known, withLaptop, withTablet)
	names, ok = KnownDeviceLists_names(&known)
	assert(ok && names == deviceTestNames(withLaptop, withTablet), "expected both newest lists")
	assert(len(known.devices) == 4, "expected the devices of both")
	assert(len(known.lists) == 2 && len(known.older) == 1, "expected one older list")
	isNew, err = KnownDeviceLists_learn(&known, start)
	assert(!isNew && err == .None, "expected an older list to be known by its name")
	names, _ = KnownDeviceLists_names(&known)
	assert(names.count == 2 && len(known.lists) == 2, "expected it not to come back")

	// A removal is final, whatever is learned afterwards.
	deviceTestLearn(&known, withoutPhone)
	names, _ = KnownDeviceLists_names(&known)
	assert(names == deviceTestNames(withLaptop, withoutPhone), "expected the removal to be newest")
	isNew, _ = KnownDeviceLists_learn(&known, withTablet)
	assert(!isNew, "expected the older list to be known")
	_, isActive := deviceStatus(alice.public, known.devices[:], phone.deviceKey)
	assert(!isActive, "expected the phone to stay removed")
	deviceTestLearn(&known, joined)
	names, _ = KnownDeviceLists_names(&known)
	assert(names == deviceTestNames(joined), "expected one list that says everything")
	assert(KnownDeviceLists_logList(&known) == hashDeviceList(joined), "expected it for the log")
	for list in ([?][]u8{start, withLaptop, withTablet, withoutPhone, joined}) {
		assert(KnownDeviceLists_has(&known, deviceTestListName(list)), "expected its name")
	}
	assert(!KnownDeviceLists_has(&known, {}), "expected no other name")
	both := deviceTestNames(start, joined)
	asked := [4]DeviceListName{{15 = 1}, {15 = 2}, both.names[0], both.names[1]}
	assert(deviceListNamesAreValid(asked[:]), "expected ascending names")
	missing := KnownDeviceLists_missing(&known, asked[:])
	assert(missing.count == 2, fmt.tprintf("expected two to be missing, got %d", missing.count))
	assert(
		missing.names[0] == asked[0] && missing.names[1] == asked[1],
		"expected the missing ones in their order",
	)
	missing = KnownDeviceLists_missing(&known, asked[2:])
	assert(missing.count == 0, "expected older and newest lists not to be missing")
	missing = KnownDeviceLists_missing(&known, nil)
	assert(missing.count == 0, "expected nothing to be missing without a name")

	// Learned from the end: the older ones are only names at once.
	late := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&late)
	deviceTestLearn(&late, joined, withLaptop, start)
	assert(len(late.lists) == 1 && len(late.older) == 2, "expected only one list in full")
	assert(entriesEqual(late.devices[:], known.devices[:]), "expected the same devices")

	// Two lists that say the same: the one with the smaller hash is newest, in both orders.
	again := deviceTestList(alice, 501, own, phoneRemoved, laptop, tablet)
	smaller, larger := joined, again
	firstHash, secondHash := hashDeviceList(joined), hashDeviceList(again)
	if string(secondHash[:]) < string(firstHash[:]) {
		smaller, larger = again, joined
	}
	for order in ([?][2][]u8{{smaller, larger}, {larger, smaller}}) {
		both := KnownDeviceLists_init(alice.public)
		deviceTestLearn(&both, order[0], order[1])
		names, _ = KnownDeviceLists_names(&both)
		assert(names == deviceTestNames(smaller), "expected the smaller hash")
		KnownDeviceLists_deinit(&both)
	}
}

// The newest list that the creator of a room names has to have their device as an active one.
@(test)
testKnownDeviceListsForTheLog :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	own := DeviceEntry{alice.device, 100, 0}
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	lists: [3][]u8
	smallest: DeviceListHash
	for &list, index in lists {
		list = deviceTestList(alice, 200, own, {deviceTestFakeKey(index), 200, 0})
		deviceTestLearn(&known, list)
		hash := hashDeviceList(list)
		if smallest == {} || string(hash[:]) < string(smallest[:]) {
			smallest = hash
		}
	}
	assert(KnownDeviceLists_logList(&known) == smallest, "expected the smallest hash")
	assert(KnownDeviceLists_logList(&known, alice.device) == smallest, "expected the smallest hash")
	for list, index in lists {
		hash := KnownDeviceLists_logList(&known, deviceTestFakeKey(index))
		assert(hash == hashDeviceList(list), "expected the list with the creator's device")
	}
	assert(KnownDeviceLists_logList(&known, deviceTestFakeKey(9)) == {}, "expected none")

	// One list has the device, and another newest one removes it: the first is not named for it.
	removal := deviceTestList(alice, 300, own, {deviceTestFakeKey(0), 200, 300})
	deviceTestLearn(&known, removal)
	assert(KnownDeviceLists_logList(&known, deviceTestFakeKey(0)) == {}, "expected none")
}

@(test)
testKnownDeviceListsLimits :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	own := DeviceEntry{alice.device, 100, 0}

	// Four newest lists can be named, five cannot: a list that joins them has to come first.
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	names: DeviceListNames
	ok: bool
	for number in 0 ..< 5 {
		device := DeviceEntry{deviceTestFakeKey(number), 200, 0}
		deviceTestLearn(&known, deviceTestList(alice, 200, own, device))
		names, ok = KnownDeviceLists_names(&known)
		assert(ok == (number < 4), fmt.tprintf("%d newest lists: %v", number + 1, ok))
		assert(!ok || names.count == number + 1, "expected every newest list")
		assert(!ok || deviceListNamesAreValid(names.names[:names.count]), "expected their order")
	}
	deviceTestLearn(&known, deviceTestList(alice, 300, ..known.devices[:]))
	names, ok = KnownDeviceLists_names(&known)
	assert(ok && names.count == 1, "expected one list after joining them")

	// Of the lists that are no longer newest, the names of the last 256 stay.
	chain := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&chain)
	firstNames: [3]DeviceListName
	for number in 0 ..< DEVICE_LISTS_KNOWN_MAX + 3 {
		// Each contains the one before: the phone was added a second earlier.
		phone := DeviceEntry{deviceTestFakeKey(1), 1000 - u64(number), 0}
		list := deviceTestList(alice, 200, own, phone)
		deviceTestLearn(&chain, list)
		if number < len(firstNames) {
			firstNames[number] = deviceTestListName(list)
		}
	}
	assert(len(chain.lists) == 1, "expected one newest list")
	assert(len(chain.older) == DEVICE_LISTS_KNOWN_MAX, "expected 256 names")
	assert(!KnownDeviceLists_has(&chain, firstNames[0]), "expected the oldest to be forgotten")
	assert(!KnownDeviceLists_has(&chain, firstNames[1]), "expected the second to be forgotten")
	assert(KnownDeviceLists_has(&chain, firstNames[2]), "expected the third to be known")

	// Whoever has the account key can sign any number of lists that do not contain each other. At
	// most 256 are kept in full, and what the others say counts all the same.
	flood := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&flood)
	for number in 0 ..< DEVICE_LISTS_KNOWN_MAX + 2 {
		phone := DeviceEntry{deviceTestFakeKey(1), 1000 + u64(number), 0}
		laptop := DeviceEntry{deviceTestFakeKey(2), 9000 - u64(number), 0}
		if number == DEVICE_LISTS_KNOWN_MAX + 1 {
			laptop.removedAt = 9999
		}
		deviceTestLearn(&flood, deviceTestList(alice, 200, own, phone, laptop))
	}
	assert(len(flood.lists) == DEVICE_LISTS_KNOWN_MAX, "expected at most 256 lists in full")
	assert(len(flood.older) == 2, "expected the names of the others")
	_, isActive := deviceStatus(alice.public, flood.devices[:], deviceTestFakeKey(2))
	assert(!isActive, "expected the last list's removal to count")
}

// Section 10.5: whoever knows of a removal uses another device's key bundle only if the lists that
// it names have the removal.
@(test)
testKnownDeviceListsCoverRemovals :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	own := DeviceEntry{alice.device, 100, 0}
	ownRemoved := DeviceEntry{alice.device, 100, 700}
	phone := DeviceEntry{deviceTestFakeKey(1), 200, 0}
	laptop := DeviceEntry{deviceTestFakeKey(2), 200, 0}
	tablet := DeviceEntry{deviceTestFakeKey(3), 200, 0}
	phoneRemoved := DeviceEntry{phone.deviceKey, 200, 400}
	laptopRemoved := DeviceEntry{laptop.deviceKey, 200, 400}
	start := deviceTestList(alice, 200, own, phone, laptop, tablet)
	noPhone := deviceTestList(alice, 400, own, phoneRemoved, laptop, tablet)
	noLaptop := deviceTestList(alice, 400, own, phone, laptopRemoved, tablet)
	neither := deviceTestList(alice, 500, own, phoneRemoved, laptopRemoved, tablet)

	covers :: proc(known: ^KnownDeviceLists, lists: ..[]u8) -> bool {
		names := deviceTestNames(..lists)
		return KnownDeviceLists_coverRemovals(known, names.names[:names.count])
	}
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	deviceTestLearn(&known, start)
	assert(covers(&known, start) && covers(&known), "expected nothing to cover")
	deviceTestLearn(&known, noPhone)
	assert(!covers(&known, start), "expected a bundle from before the removal not to do")
	assert(covers(&known, noPhone), "expected the list with the removal to do")
	deviceTestLearn(&known, noLaptop)
	assert(!covers(&known, noPhone) && !covers(&known, noLaptop), "expected one to be missing")
	assert(covers(&known, noPhone, noLaptop), "expected both together to do")

	// The names of the current bundles keep their lists in full when a newer one contains them.
	held := deviceTestNames(noPhone, noLaptop)
	KnownDeviceLists_hold(&known, held.names[:held.count])
	deviceTestLearn(&known, neither)
	names, _ := KnownDeviceLists_names(&known)
	assert(names == deviceTestNames(neither), "expected one newest list")
	assert(covers(&known, neither) && covers(&known, noPhone, noLaptop), "expected both to do")
	assert(!covers(&known, noPhone), "expected one to be missing")
	KnownDeviceLists_hold(&known, nil)
	assert(len(known.lists) == 1, "expected only the newest in full")
	assert(!covers(&known, noPhone, noLaptop), "expected a list that is only a name not to do")
	KnownDeviceLists_hold(&known, held.names[:held.count])
	deviceTestLearn(&known, noPhone, noLaptop)
	assert(len(known.lists) == 3 && covers(&known, noPhone, noLaptop), "expected them to be back")
	names, _ = KnownDeviceLists_names(&known)
	assert(names == deviceTestNames(neither), "expected them not to be newest")

	// Bundles and lists that come together: hold first. The other way round the list is only a name
	// by then, and has to be fetched again.
	for holdFirst in ([?]bool{true, false}) {
		late := KnownDeviceLists_init(alice.public)
		deviceTestLearn(&late, neither)
		if holdFirst {
			KnownDeviceLists_hold(&late, held.names[:held.count])
		}
		deviceTestLearn(&late, noPhone, noLaptop)
		KnownDeviceLists_hold(&late, held.names[:held.count])
		assert(
			covers(&late, noPhone, noLaptop) == holdFirst,
			fmt.tprintf("hold first: %v, expected the same of the lists", holdFirst),
		)
		KnownDeviceLists_deinit(&late)
	}

	// At most 20 are held: what five bundles with four names each can name. A name twice is one.
	assert(DEVICE_LISTS_HELD_MAX == 20, "expected five devices with four lists each")
	many: [30]DeviceListName
	for &name, index in many {
		name[0] = u8(index / 2)
	}
	KnownDeviceLists_hold(&known, many[:])
	assert(len(known.held) == 15, "expected every name once")
	for &name, index in many {
		name[0] = u8(index)
	}
	KnownDeviceLists_hold(&known, many[:])
	assert(len(known.held) == DEVICE_LISTS_HELD_MAX, "expected no more than 20")
	assert(known.held[0] == many[0] && known.held[19] == many[19], "expected the first ones")

	// Locking the account removes the account key, and that needs no new bundles.
	held = deviceTestNames(neither)
	KnownDeviceLists_hold(&known, held.names[:held.count])
	locked := deviceTestList(alice, 700, ownRemoved, phoneRemoved, laptopRemoved, tablet)
	deviceTestLearn(&known, locked)
	assert(covers(&known, neither), "expected the account key's own removal to be left out")
}

// A few computers change one account's devices without always knowing of each other. Whoever
// has seen the same lists, in whatever order, knows the same.
@(test)
testKnownDeviceListsRandomOrder :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	random := DeviceTestRandom{3}
	for round in 0 ..< 12 {
		lists := make([dynamic][]u8, context.temp_allocator)
		computers: [3]KnownDeviceLists
		start := deviceTestList(alice, 1, {alice.device, 1, 0}, {deviceTestFakeKey(0), 1, 0})
		append(&lists, start)
		for &computer in computers {
			computer = KnownDeviceLists_init(alice.public)
			deviceTestLearn(&computer, start)
		}
		for step in 1 ..= 14 {
			computer := &computers[deviceTestBelow(&random, len(computers))]
			if deviceTestBelow(&random, 3) == 0 {
				deviceTestLearn(computer, lists[deviceTestBelow(&random, len(lists))])
				continue
			}
			now := u64(10 + step + deviceTestBelow(&random, 5))
			devices := make([dynamic]DeviceEntry, context.temp_allocator)
			append(&devices, ..computer.devices[:])
			if deviceTestBelow(&random, 2) == 0 {
				addDevice(&devices, deviceTestFakeKey(step), now)
			} else {
				at := deviceTestBelow(&random, len(devices))
				removeDevice(&devices, devices[at].deviceKey, now)
			}
			list := deviceTestList(alice, now, ..devices[:])
			deviceTestLearn(computer, list)
			append(&lists, list)
		}
		for &computer in computers {
			for index := len(lists) - 1; index > 0; index -= 1 {
				other := deviceTestBelow(&random, index + 1)
				lists[index], lists[other] = lists[other], lists[index]
			}
			deviceTestLearn(&computer, ..lists[:])
			names, ok := KnownDeviceLists_names(&computer)
			expected, expectedOK := KnownDeviceLists_names(&computers[0])
			assert(
				names == expected && ok == expectedOK &&
				entriesEqual(computer.devices[:], computers[0].devices[:]),
				fmt.tprintf("round %d: expected the same from every order", round),
			)
			// The newest lists together say all that the known ones say.
			merged := make([dynamic]DeviceEntry, context.temp_allocator)
			for list in computer.lists {
				mergeDeviceEntries(&merged, list.entries)
			}
			assert(entriesEqual(merged[:], computer.devices[:]), "expected the newest to say all")
		}
		for &computer in computers {
			KnownDeviceLists_deinit(&computer)
		}
		free_all(context.temp_allocator)
	}
}

// The same known lists, in the same order.
@(private = "file")
knownListsEqual :: proc(a, b: KnownDeviceLists) -> bool {
	if a.accountKey != b.accountKey ||
	   !entriesEqual(a.devices[:], b.devices[:]) ||
	   len(a.lists) != len(b.lists) ||
	   !slice.equal(a.older[:], b.older[:]) ||
	   !slice.equal(a.held[:], b.held[:]) {
		return false
	}
	for list, index in a.lists {
		other := b.lists[index]
		if list.hash != other.hash ||
		   list.isNewest != other.isNewest ||
		   !slice.equal(list.data, other.data) ||
		   !entriesEqual(list.entries, other.entries) {
			return false
		}
	}
	return true
}

// What a client does with its key store: the parts of known, stored and read again.
@(private = "file")
restoreKnownLists :: proc(known: KnownDeviceLists) -> (restored: KnownDeviceLists, ok: bool) {
	buffer: [DEVICES_EVER_MAX * DEVICE_ENTRY_SIZE]u8
	bytes := encodeDeviceEntries(known.devices[:], buffer[:])
	entries: [DEVICES_EVER_MAX]DeviceEntry
	devices := decodeDeviceEntries(bytes, entries[:]) or_return
	lists := make([dynamic][]u8, context.temp_allocator)
	for list in known.lists {
		append(&lists, list.data)
	}
	return KnownDeviceLists_restore(
		known.accountKey,
		devices,
		lists[:],
		known.older[:],
		known.held[:],
	)
}

// Known lists that are stored and read again after every step go on like those that stay in memory,
// and so does a copy.
@(test)
testKnownDeviceListsRestore :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	random := DeviceTestRandom{7}
	for round in 0 ..< 8 {
		lists := make([dynamic][]u8, context.temp_allocator)
		known, stored := KnownDeviceLists_init(alice.public), KnownDeviceLists_init(alice.public)
		append(&lists, deviceTestList(alice, 1, {alice.device, 1, 0}))
		for step in 0 ..= 12 {
			if step > 0 {
				// From a random earlier list, so that some do not know of each other.
				base := lists[deviceTestBelow(&random, len(lists))]
				buffer: [DEVICES_EVER_MAX]DeviceEntry
				list, _ := decodeDeviceList(base, buffer[:])
				devices := make([dynamic]DeviceEntry, context.temp_allocator)
				append(&devices, ..list.entries)
				now := u64(10 + step)
				if deviceTestBelow(&random, 3) > 0 {
					addDevice(&devices, deviceTestFakeKey(step), now)
				} else {
					at := deviceTestBelow(&random, len(devices))
					removeDevice(&devices, devices[at].deviceKey, now)
				}
				append(&lists, deviceTestList(alice, now, ..devices[:]))
			}
			learned := lists[deviceTestBelow(&random, len(lists))]
			names := deviceTestNames(lists[deviceTestBelow(&random, len(lists))])
			for reader in ([]^KnownDeviceLists{&known, &stored}) {
				if step % 3 == 0 {
					KnownDeviceLists_hold(reader, names.names[:names.count])
				}
				deviceTestLearn(reader, learned)
			}
			restored, ok := restoreKnownLists(stored)
			assert(ok, fmt.tprintf("round %d, step %d: expected them back", round, step))
			KnownDeviceLists_deinit(&stored)
			stored = restored
			copied := KnownDeviceLists_clone(known)
			assert(
				knownListsEqual(known, stored) && knownListsEqual(known, copied),
				fmt.tprintf("round %d, step %d: expected the same lists", round, step),
			)
			KnownDeviceLists_deinit(&copied)
		}
		KnownDeviceLists_deinit(&known)
		KnownDeviceLists_deinit(&stored)
		free_all(context.temp_allocator)
	}
}

// Parts that do not fit together are refused, and a removal that is only in the devices or only in
// a list is not forgotten.
@(test)
testKnownDeviceListsRestoreRefusals :: proc(t: ^testing.T) {
	_ = t
	alice, bob := deviceTestKey("alice"), deviceTestKey("bob")
	own := DeviceEntry{alice.device, 100, 0}
	phone := DeviceEntry{deviceTestFakeKey(1), 200, 0}
	phoneRemoved := DeviceEntry{phone.deviceKey, 200, 400}
	devices := deviceTestSorted(own, phone)
	removed := deviceTestSorted(own, phoneRemoved)
	swapped := []DeviceEntry{devices[1], devices[0]}
	list := deviceTestList(alice, 200, own, phone)
	withoutPhone := deviceTestList(alice, 400, own, phoneRemoved)
	names := make([]DeviceListName, DEVICE_LISTS_KNOWN_MAX + 1, context.temp_allocator)
	cases := [?]struct {
		what:        string,
		devices:     []DeviceEntry,
		lists:       [][]u8,
		older, held: []DeviceListName,
		ok:          bool,
	} {
		{"nothing", nil, nil, nil, nil, true},
		{"devices and their list", devices, {list}, nil, nil, true},
		{"devices alone", devices, nil, nil, nil, true},
		{"a list without devices", nil, {list}, nil, nil, false},
		{"a name without devices", nil, nil, names[:1], nil, false},
		{"devices in the wrong order", swapped, {list}, nil, nil, false},
		{"devices without the account key", {phone}, nil, nil, nil, false},
		{"a device from nowhere", deviceTestSorted(own, {phone.deviceKey, 0, 0}), nil, nil, nil,
			false},
		{"a removal before the device", deviceTestSorted(own, {phone.deviceKey, 200, 100}), nil,
			nil, nil, false},
		{"another account's list", devices, {deviceTestList(bob, 1, {bob.device, 1, 0})}, nil, nil,
			false},
		{"a list that is cut off", devices, {list[:len(list) - 1]}, nil, nil, false},
		{"too many names", devices, {list}, names, nil, false},
		{"too many held names", devices, {list}, nil, names[:DEVICE_LISTS_HELD_MAX + 1], false},
	}
	for c in cases {
		known, ok := KnownDeviceLists_restore(alice.public, c.devices, c.lists, c.older, c.held)
		assert(ok == c.ok, fmt.tprintf("%s: expected %v, got %v", c.what, c.ok, ok))
		assert(ok || len(known.devices) == 0, "expected nothing left of what was refused")
		if ok {
			KnownDeviceLists_deinit(&known)
		}
	}
	for parts in ([2]struct {
			devices: []DeviceEntry,
			list:    []u8,
		}{{removed, list}, {devices, withoutPhone}}) {
		known, ok := KnownDeviceLists_restore(alice.public, parts.devices, {parts.list}, nil, nil)
		assert(ok && entriesEqual(known.devices[:], removed), "expected the phone removed")
		KnownDeviceLists_deinit(&known)
	}
	buffer: [DEVICES_EVER_MAX * DEVICE_ENTRY_SIZE]u8
	bytes := encodeDeviceEntries(devices, buffer[:])
	entries: [DEVICES_EVER_MAX]DeviceEntry
	_, ok := decodeDeviceEntries(bytes[:len(bytes) - 1], entries[:])
	assert(!ok, "expected half an entry refused")
	_, ok = decodeDeviceEntries(bytes, entries[:1])
	assert(!ok, "expected more entries than there is room for refused")
}

// What a server stores of the lists that anybody may bring (section 5.3).
@(test)
testKnownDeviceListsAdmit :: proc(t: ^testing.T) {
	_ = t
	alice, bob := deviceTestKey("alice"), deviceTestKey("bob")
	phone := deviceTestKey("alice-phone")
	created := DEVICE_TEST_CREATED_AT
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	expect :: proc(
		what: string,
		known: ^KnownDeviceLists,
		list: []u8,
		storedCount: int,
		expected: DeviceListVerdict,
	) {
		verdict := KnownDeviceLists_admit(known, list, storedCount)
		assert(verdict == expected, fmt.tprintf("%s: got %v", what, verdict))
	}

	expect("no list at all", &known, {}, 0, .NothingNew)
	bobs := deviceTestList(bob, created, {bob.device, created, 0})
	expect("another account's list", &known, bobs, 0, .NothingNew)
	first := deviceTestList(alice, created, {alice.device, created, 0})
	expect("the first list", &known, first, 0, .Store)
	expect("the first list at the limit", &known, first, DEVICE_LISTS_KNOWN_MAX, .Full)
	deviceTestLearn(&known, first)
	expect("a known list", &known, first, 1, .NothingNew)

	own := DeviceEntry{alice.device, created, 0}
	mobile := DeviceEntry{phone.device, created + 1, 0}
	second := deviceTestList(alice, created + 1, own, mobile)
	expect("a list with a new device", &known, second, 1, .Store)
	deviceTestLearn(&known, second)
	expect("a list that a newer one replaced", &known, first, 2, .NothingNew)
	later := deviceTestList(alice, created + 9, {alice.device, created + 5, 0}, mobile)
	expect("a list with later times", &known, later, 2, .NothingNew)

	// A removal goes past both limits.
	locked := deviceTestList(alice, created + 2, {alice.device, created, created + 2}, mobile)
	expect("a removal at the limit", &known, locked, DEVICE_LISTS_KNOWN_MAX, .Store)
	expect("a removal beyond the limit", &known, locked, 10 * DEVICE_LISTS_KNOWN_MAX, .Store)
	deviceTestLearn(&known, locked)
	expect("the same removal again", &known, locked, 3, .NothingNew)

	// 64 devices, and one more.
	full := manyEntries(alice, DEVICES_EVER_MAX, created)
	all := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&all)
	for &entry in full {
		entry.removedAt = entry.deviceKey == alice.device ? 0 : entry.addedAt
	}
	deviceTestLearn(&all, deviceTestList(alice, created, ..full))
	extra := DeviceEntry{deviceTestFakeKey(DEVICES_EVER_MAX), created + 99, 0}
	expect("a 65th device", &all, deviceTestList(alice, created, own, extra), 1, .Full)
	expect(
		"a 65th device with a removal",
		&all,
		deviceTestList(alice, created, {alice.device, created, created + 1}, extra),
		1,
		.Store,
	)
}

// The computer that used the account key goes on with a key of its own when the account gets a
// passphrase (#86 MD6). That it is the same computer is told by the two times alone, so no removal
// by a user may be dated like it.
@(test)
testTheDeviceAfterTheAccountKey :: proc(t: ^testing.T) {
	accountKey := IdentityPublicKeyBytes{0 = 9}
	first := DevicePublicKeyBytes(accountKey)
	next, phone := DevicePublicKeyBytes{0 = 3}, DevicePublicKeyBytes{0 = 20}
	devices: [dynamic]DeviceEntry
	defer delete(devices)
	expect :: proc(
		t: ^testing.T,
		accountKey: IdentityPublicKeyBytes,
		devices: []DeviceEntry,
		expected: Maybe(DevicePublicKeyBytes),
		loc := #caller_location,
	) {
		device, account, found := deviceAfterAccountKey(accountKey, devices)
		key, isExpected := expected.?
		testing.expect_value(t, found, isExpected, loc = loc)
		testing.expect(t, device.deviceKey == key, "expected the other device", loc = loc)
		testing.expect_value(t, account.removedAt, found ? 500 : 0, loc = loc)
	}
	expect(t, accountKey, nil, nil)
	addDevice(&devices, first, 100)
	addDevice(&devices, phone, 200)
	expect(t, accountKey, devices[:], nil)

	addDevice(&devices, next, 500)
	expect(t, accountKey, devices[:], nil)
	removeDevice(&devices, first, 500)
	expect(t, accountKey, devices[:], next)
	testing.expect(t, accountKeyWasReplaced(accountKey, devices[:]), "expected it replaced")

	// Somebody with the account key adds one of their own in the same second: neither is told as
	// the user's computer, so contacts and the user see both.
	addDevice(&devices, DevicePublicKeyBytes{0 = 1}, 500)
	expect(t, accountKey, devices[:], nil)
	testing.expect(t, accountKeyWasReplaced(accountKey, devices[:]), "expected it replaced")
	ordered_remove(&devices, 0)

	// Also when it was removed itself since then.
	removeDevice(&devices, next, 900)
	expect(t, accountKey, devices[:], next)

	// A removal by a user is never in a second in which another device was added.
	clear(&devices)
	addDevice(&devices, first, 100)
	addDevice(&devices, phone, 500)
	addDevice(&devices, next, 501)
	testing.expect_value(t, deviceRemovalTime(accountKey, devices[:], first, 499), 499)
	testing.expect_value(t, deviceRemovalTime(accountKey, devices[:], first, 500), 502)
	testing.expect_value(t, deviceRemovalTime(accountKey, devices[:], first, 501), 502)
	// Only the account key's says anything.
	testing.expect_value(t, deviceRemovalTime(accountKey, devices[:], phone, 501), 501)
	removeDevice(&devices, first, deviceRemovalTime(accountKey, devices[:], first, 500))
	expect(t, accountKey, devices[:], nil)
	testing.expect(t, !accountKeyWasReplaced(accountKey, devices[:]), "expected a removal")
}

// Which device goes on in the account key's place is what the first list with the removal says. A
// thief who has the account key can date the removal back, to a second in which it adds a device of
// its own, and can sign all of that in one list. Whoever knew better goes on knowing it.
@(test)
testTheDeviceAfterTheAccountKeyIsDecidedOnce :: proc(t: ^testing.T) {
	alice := deviceTestKey("alice")
	desktop, phone, stranger :=
		deviceTestFakeKey(1), deviceTestFakeKey(2), deviceTestFakeKey(3)
	expect :: proc(
		t: ^testing.T,
		known: ^KnownDeviceLists,
		expected: DevicePublicKeyBytes,
		what: string,
		loc := #caller_location,
	) {
		device, account, found := KnownDeviceLists_deviceAfterAccountKey(known)
		testing.expectf(t, found == (expected != {}), "%s: found is %v", what, found, loc = loc)
		testing.expectf(t, device.deviceKey == expected, "%s: another device", what, loc = loc)
		testing.expectf(t, found == (account.removedAt != 0), "%s: account", what, loc = loc)
		// A restart, and a copy.
		copied := KnownDeviceLists_clone(known^)
		defer KnownDeviceLists_deinit(&copied)
		testing.expectf(t, copied.successor == known.successor, "%s: the copy", what, loc = loc)
	}

	first := deviceTestList(alice, 100, {alice.device, 100, 0}, {phone, 200, 0})
	passphrase := deviceTestList(
		alice,
		500,
		{alice.device, 100, 500},
		{phone, 200, 0},
		{desktop, 500, 0},
	)
	forged := deviceTestList(alice, 600, {alice.device, 100, 300}, {stranger, 300, 0})
	joined := deviceTestList(
		alice,
		700,
		{alice.device, 100, 300},
		{phone, 200, 0},
		{desktop, 500, 0},
		{stranger, 300, 0},
	)

	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	expect(t, &known, {}, "nothing")
	deviceTestLearn(&known, first)
	expect(t, &known, {}, "two computers")
	testing.expect_value(t, KnownDeviceLists_deviceKnownSince(&known, desktop), 0)
	deviceTestLearn(&known, passphrase)
	expect(t, &known, desktop, "the passphrase")
	deviceTestLearn(&known, forged)
	expect(t, &known, desktop, "a list that is dated back")
	deviceTestLearn(&known, joined)
	expect(t, &known, desktop, "one that joins them")
	testing.expect_value(t, KnownDeviceLists_deviceKnownSince(&known, desktop), 100)
	testing.expect_value(t, KnownDeviceLists_deviceKnownSince(&known, phone), 200)
	testing.expect_value(t, KnownDeviceLists_deviceKnownSince(&known, stranger), 300)

	// Another reader who hears of the removal by what this one has gets the same, and one who knew
	// something else keeps that.
	other := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&other)
	knew := KnownDeviceLists_accountKeyIsRemoved(&other)
	deviceTestLearn(&other, joined)
	expect(t, &other, stranger, "the joined list alone")
	KnownDeviceLists_followSuccessor(&other, knew, &known)
	expect(t, &other, desktop, "with what the first one knows")
	other.successor = {}
	KnownDeviceLists_followSuccessor(&other, true, &known)
	expect(t, &other, {}, "somebody who knew of none")

	// The user removed the computer that had the account key. Nothing takes its place later.
	removed := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&removed)
	gone := deviceTestList(alice, 600, {alice.device, 100, 600}, {phone, 200, 0})
	deviceTestLearn(&removed, gone)
	expect(t, &removed, {}, "a removal")
	late := deviceTestList(alice, 700, {alice.device, 100, 600}, {stranger, 600, 0})
	deviceTestLearn(&removed, late)
	expect(t, &removed, {}, "a device of that second, later")

	// A computer that was there before is not the one with a new key.
	dated := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&dated)
	deviceTestLearn(&dated, first)
	deviceTestLearn(
		&dated,
		deviceTestList(alice, 600, {alice.device, 100, 200}, {phone, 200, 0}),
	)
	expect(t, &dated, {}, "a computer that was known")
}
