package common

import "core:encoding/endian"
import "core:fmt"

// Shared by the tests of several devices per account (#86): device_list_test.odin,
// device_signature_test.odin, room_log_devices_test.odin and device_model_test.odin. The keys are
// those of dev/tools/e2ee-vectors.py: SHA-256 of "haychat-e2ee-test-<name>-identity".

DEVICE_TEST_DAY :: u64(86_400)
DEVICE_TEST_CREATED_AT :: u64(1_763_078_400)
DEVICE_TEST_ALICE_ID :: 7
DEVICE_TEST_BOB_ID :: 9
DEVICE_TEST_CAROL_ID :: 11
DEVICE_TEST_ROOM_ID :: 42

// Two strings with the same device tag (found with a search over 2^32 hashes). They need not be
// Ed25519 keys: a list only compares and hashes its device keys.
DEVICE_TEST_SAME_TAG_A :: "f61ba8e6840e7968686179636861742d746573742d6465766963652d74616721"
DEVICE_TEST_SAME_TAG_B :: "6d90b652d935511e686179636861742d746573742d6465766963652d74616721"

@(private)
DeviceTestKey :: struct {
	private: IdentityPrivateKeyBytes,
	public:  IdentityPublicKeyBytes,
	device:  DevicePublicKeyBytes, // the same bytes as public
}

@(private)
deviceTestLabel :: proc(label: string) -> [32]u8 {
	return hashBytes(transmute([]u8)label)
}

@(private)
deviceTestKey :: proc(name: string) -> DeviceTestKey {
	label := fmt.tprintf("haychat-e2ee-test-%s-identity", name)
	key := DeviceTestKey {
		private = IdentityPrivateKeyBytes(deviceTestLabel(label)),
	}
	ok: bool
	key.public, ok = identityPublicKeyFromPrivateKey(key.private)
	assert(ok, "expected a test key")
	key.device = DevicePublicKeyBytes(key.public)
	return key
}

// A device key that nobody has the private key of, for tests that only merge.
@(private)
deviceTestFakeKey :: proc(number: int) -> DevicePublicKeyBytes {
	return DevicePublicKeyBytes(deviceTestLabel(fmt.tprintf("haychat-test-device-%d", number)))
}

@(private)
deviceTestHex :: proc(text: string) -> []u8 {
	bytes := make([]u8, len(text) / 2, context.temp_allocator)
	assert(decodeHexIntoBuffer(text, bytes), "expected valid hex")
	return bytes
}

@(private)
deviceTestHexKey :: proc(text: string) -> DevicePublicKeyBytes {
	key: DevicePublicKeyBytes
	copy(key[:], deviceTestHex(text))
	return key
}

@(private)
deviceTestExpectHex :: proc(what: string, bytes: []u8, expected: string) {
	assert(
		string(bytes) == string(deviceTestHex(expected)),
		fmt.tprintf("%s: expected %s, got %x", what, expected, bytes),
	)
}

@(private)
deviceTestSort :: proc(entries: []DeviceEntry) {
	for index in 1 ..< len(entries) {
		for at := index; at > 0; at -= 1 {
			if string(entries[at - 1].deviceKey[:]) <= string(entries[at].deviceKey[:]) {
				break
			}
			entries[at - 1], entries[at] = entries[at], entries[at - 1]
		}
	}
}

// A copy of entries in the order of a list (temporary).
@(private)
deviceTestSorted :: proc(entries: ..DeviceEntry) -> []DeviceEntry {
	sorted := make([]DeviceEntry, len(entries), context.temp_allocator)
	copy(sorted, entries)
	deviceTestSort(sorted)
	return sorted
}

// The bytes of a list without its signature, written from the layout in device_list.odin and not
// with its code. It checks nothing, so it also makes the lists that nobody may make (temporary,
// with room for the signature).
@(private)
deviceTestListBody :: proc(
	accountKey: IdentityPublicKeyBytes,
	createdAt: u64,
	entries: []DeviceEntry,
) -> []u8 {
	accountKey := accountKey
	data := make([]u8, 107 + 48 * len(entries), context.temp_allocator)
	data[0] = 1
	copy(data[1:], accountKey[:])
	endian.unchecked_put_u64le(data[33:], createdAt)
	endian.unchecked_put_u16le(data[41:], u16(len(entries)))
	for &entry, index in entries {
		at := 43 + 48 * index
		copy(data[at:], entry.deviceKey[:])
		endian.unchecked_put_u64le(data[at + 32:], entry.addedAt)
		endian.unchecked_put_u64le(data[at + 40:], entry.removedAt)
	}
	return data
}

// deviceTestListBody with a real signature.
@(private)
deviceTestRawList :: proc(
	account: DeviceTestKey,
	createdAt: u64,
	entries: []DeviceEntry,
) -> []u8 {
	data := deviceTestListBody(account.public, createdAt, entries)
	bodySize := len(data) - 64
	signed := make([]u8, 22 + bodySize, context.temp_allocator)
	copy(signed, "haychat-device-list-v1")
	copy(signed[22:], data[:bodySize])
	signature, ok := signBytes(account.private, signed)
	assert(ok, "expected the list to be signed")
	copy(data[bodySize:], signature[:])
	return data
}

// A list made with signDeviceList (temporary); entries may be in any order.
@(private)
deviceTestList :: proc(
	account: DeviceTestKey,
	createdAt: u64,
	entries: ..DeviceEntry,
) -> []u8 {
	buffer := make([]u8, DEVICE_LIST_MAX_BYTES, context.temp_allocator)
	n, err := signDeviceList(account.private, createdAt, deviceTestSorted(..entries), buffer)
	assert(err == .None, fmt.tprintf("expected the list to be signed, got %v", err))
	return buffer[:n]
}

@(private)
deviceTestListName :: proc(list: []u8) -> DeviceListName {
	return deviceListName(hashDeviceList(list))
}

// The names of lists, in ascending order.
@(private)
deviceTestNames :: proc(lists: ..[]u8) -> DeviceListNames {
	names: DeviceListNames
	for list in lists {
		names.names[names.count] = deviceTestListName(list)
		names.count += 1
	}
	for index in 1 ..< names.count {
		for at := index; at > 0; at -= 1 {
			if !deviceListNameIsBefore(names.names[at], names.names[at - 1]) {
				break
			}
			names.names[at - 1], names.names[at] = names.names[at], names.names[at - 1]
		}
	}
	return names
}

@(private)
deviceTestLearn :: proc(known: ^KnownDeviceLists, lists: ..[]u8) {
	for list in lists {
		_, err := KnownDeviceLists_learn(known, list)
		assert(err == .None, fmt.tprintf("expected the list to be learned, got %v", err))
	}
}

// Reproducible random numbers (SplitMix64), so that a failure can be repeated from its seed.
@(private)
DeviceTestRandom :: struct {
	state: u64,
}

@(private)
deviceTestNext :: proc(random: ^DeviceTestRandom) -> u64 {
	random.state += 0x9e3779b97f4a7c15
	value := random.state
	value = (value ~ (value >> 30)) * 0xbf58476d1ce4e5b9
	value = (value ~ (value >> 27)) * 0x94d049bb133111eb
	return value ~ (value >> 31)
}

// 0 to limit - 1.
@(private)
deviceTestBelow :: proc(random: ^DeviceTestRandom, limit: int) -> int {
	assert(limit > 0, "expected something to choose from")
	return int(deviceTestNext(random) % u64(limit))
}

// 0 to 1, without 1.
@(private)
deviceTestFraction :: proc(random: ^DeviceTestRandom) -> f64 {
	return f64(deviceTestNext(random) >> 11) / f64(1 << 53)
}

// Changes data a little (temporary copy): one to three bytes, sometimes also its length. The
// result may be equal to data.
@(private)
deviceTestMutate :: proc(random: ^DeviceTestRandom, data: []u8) -> []u8 {
	length := len(data)
	switch deviceTestBelow(random, 8) {
	case 0:
		length = deviceTestBelow(random, len(data) + 1)
	case 1:
		length += 1 + deviceTestBelow(random, 60)
	}
	changed := make([]u8, length, context.temp_allocator)
	copy(changed, data)
	if length == 0 {
		return changed
	}
	for _ in 0 ..= deviceTestBelow(random, 3) {
		at := deviceTestBelow(random, length)
		switch deviceTestBelow(random, 4) {
		case 0:
			changed[at] = 0
		case 1:
			changed[at] += 1
		case 2:
			changed[at] ~= 1 << uint(deviceTestBelow(random, 8))
		case:
			changed[at] = u8(deviceTestBelow(random, 256))
		}
	}
	return changed
}
