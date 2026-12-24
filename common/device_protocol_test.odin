package common

import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:testing"

// The numbers on the wire (protocol 50). Never renumber them; new values go at the end.
@(test)
testDeviceEnumWireValuesArePinned :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(DeviceRefusal.NotListed) == 0 &&
		int(DeviceRefusal.Removed) == 1 &&
		int(DeviceRefusal.TooManyDevices) == 2 &&
		int(DeviceRefusal.NotSupported) == 3 &&
		len(DeviceRefusal) == 4,
		"expected NotListed 0, Removed 1, TooManyDevices 2 and NotSupported 3",
	)
	assert(
		int(DeviceListsResult.Fetched) == 0 &&
		int(DeviceListsResult.Stored) == 1 &&
		int(DeviceListsResult.NothingNew) == 2 &&
		int(DeviceListsResult.Full) == 3 &&
		int(DeviceListsResult.Unknown) == 4 &&
		len(DeviceListsResult) == 5,
		"expected Fetched 0, Stored 1, NothingNew 2, Full 3 and Unknown 4",
	)
	assert(
		KEY_BUNDLE_VERSION_ACCOUNT == 2 && KEY_BUNDLE_VERSION_DEVICE == 3,
		"expected the bundle versions 2 and 3",
	)
	// A newer server's value gets a sentence too.
	for value in 0 ..= 4 {
		text := deviceRefusalMessage(DeviceRefusal(value))
		assert(len(text) > 0, fmt.tprintf("expected a sentence for the refusal %d", value))
	}
}

@(test)
testDevicePayloadsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	created := DEVICE_TEST_CREATED_AT
	list := deviceTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0})
	name := deviceTestListName(list)
	lists := make([dynamic][]u8, context.temp_allocator)
	append(&lists, list, list)
	names := make([dynamic]DeviceListName, context.temp_allocator)
	append(&names, name, DeviceListName{0 = 9})

	{
		sent := ClientStoreDeviceListsPayload {
			lists = lists,
			bundle = {userId = 7, bundleVersion = 3, deviceTag = {0 = 5}},
			hasBundle = true,
		}
		sent.bundle.deviceLists = deviceTestNames(list)
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ClientStoreDeviceLists to encode")
		defer delete(encoded)
		// The lists travel as byte strings.
		assert(len(encoded) < 2 * len(list) + 1700, fmt.tprintf("got %d bytes", len(encoded)))
		decoded: ClientStoreDeviceListsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ClientStoreDeviceListsPayload_deinit(&decoded)
		assert(
			len(decoded.lists) == 2 &&
			string(decoded.lists[1]) == string(list) &&
			decoded.bundle == sent.bundle &&
			decoded.hasBundle,
			"expected both lists and the bundle back",
		)
	}
	{
		encoded, err := cbor.marshal(ClientFetchDeviceListsPayload{userId = 7, names = names})
		assert(err == nil, "expected ClientFetchDeviceLists to encode")
		defer delete(encoded)
		decoded: ClientFetchDeviceListsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ClientFetchDeviceListsPayload_deinit(&decoded)
		assert(
			decoded.userId == 7 && len(decoded.names) == 2 && decoded.names[0] == name,
			"expected the account and the names back",
		)
	}
	{
		encoded, err := cbor.marshal(
			ServerDeviceListsPayload{userId = 7, result = .NothingNew, lists = lists},
		)
		assert(err == nil, "expected ServerDeviceLists to encode")
		defer delete(encoded)
		decoded: ServerDeviceListsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ServerDeviceListsPayload_deinit(&decoded)
		assert(
			decoded.result == .NothingNew && string(decoded.lists[0]) == string(list),
			"expected the result and the lists back",
		)
	}
	{
		encoded, err := cbor.marshal(ServerDeviceRefusedPayload{refusal = .Removed, lists = lists})
		assert(err == nil, "expected ServerDeviceRefused to encode")
		defer delete(encoded)
		decoded: ServerDeviceRefusedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ServerDeviceRefusedPayload_deinit(&decoded)
		assert(
			decoded.refusal == .Removed && string(decoded.lists[1]) == string(list),
			"expected the refusal and the lists back",
		)
	}
	{
		device := SignInDevice {
			listNames = names,
			number    = SIGN_IN_NUMBER_MAX,
			confirmed = SIGN_IN_NUMBER_MAX - 1,
		}
		encoded, err := cbor.marshal(ServerAuthSuccessPayload{userId = 7, device = device})
		assert(err == nil, "expected ServerAuthSuccess to encode")
		defer delete(encoded)
		decoded: ServerAuthSuccessPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ServerAuthSuccessPayload_deinit(&decoded)
		assert(
			decoded.device.number == SIGN_IN_NUMBER_MAX &&
			decoded.device.confirmed == SIGN_IN_NUMBER_MAX - 1 &&
			len(decoded.device.listNames) == 2 &&
			decoded.device.listNames[0] == name,
			"expected the device's numbers and names back",
		)
	}
	{
		deviceLists := make([dynamic]UserDeviceList, context.temp_allocator)
		append(&deviceLists, UserDeviceList{userId = 7, list = list})
		encoded, err := cbor.marshal(ServerUserKeysPayload{deviceLists = deviceLists})
		assert(err == nil, "expected ServerUserKeys to encode")
		defer delete(encoded)
		decoded: ServerUserKeysPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ServerUserKeysPayload_deinit(&decoded)
		assert(
			len(decoded.deviceLists) == 1 &&
			decoded.deviceLists[0].userId == 7 &&
			string(decoded.deviceLists[0].list) == string(list),
			"expected the account's list back",
		)
	}
}

// A client from before protocol 50 still hears that it speaks another version: its hello decodes,
// although it names the key differently.
@(test)
testOldClientHelloStillDecodes :: proc(t: ^testing.T) {
	_ = t
	OldClientHello :: struct {
		version:                  ProtocolVersion,
		nickname:                 string,
		clientIdentityPublicKey:  IdentityPublicKeyBytes,
		clientEphemeralPublicKey: KeyExchangePublicKeyBytes,
		clientKemPublicKey:       TransportKemPublicKeyBytes,
	}
	old := OldClientHello {
		version                 = 46,
		nickname                = "hayseed",
		clientIdentityPublicKey = {0 = 7},
	}
	encoded, err := cbor.marshal(old)
	assert(err == nil, "expected the old hello to encode")
	defer delete(encoded)
	decoded: ClientHello
	decodeErr := cbor.unmarshal(encoded, &decoded)
	defer delete(decoded.nickname)
	assert(
		decodeErr == nil && decoded.version == 46,
		fmt.tprintf("expected version 46 to be read, got %v and %v", decoded.version, decodeErr),
	)
}

@(test)
testSignInNumberToConfirm :: proc(t: ^testing.T) {
	_ = t
	Case :: struct {
		what:      string,
		number:    u64,
		confirmed: u64,
		stored:    u64,
		expected:  u64,
		isCopy:    bool,
	}
	cases := [?]Case {
		{"the first sign-in ever", 1, 0, 0, 1, false},
		{"the ordinary next one", 6, 5, 5, 6, false},
		{"a crash before the last number was stored", 7, 5, 5, 7, false},
		{"a crash after it was stored and before it was confirmed", 7, 5, 6, 7, false},
		{"a profile that lost its number", 9, 8, 0, 9, false},
		{"another copy was here", 9, 8, 5, 0, true},
		{"the copy that signs in next, after this one confirmed nothing", 10, 8, 8, 10, false},
		{"a restored server that gives lower numbers", 3, 2, 40, 41, false},
		{"a new server database", 1, 0, 40, 41, false},
		{"a server at the end of the numbers", SIGN_IN_NUMBER_MAX, 5, 5, SIGN_IN_NUMBER_MAX, false},
		{"a server that claims too much", max(u64), 0, 5, SIGN_IN_NUMBER_MAX, false},
		{"a client at the end of the numbers", 3, 2, SIGN_IN_NUMBER_MAX, SIGN_IN_NUMBER_MAX, false},
	}
	for c in cases {
		given := SignInDevice {
			number    = c.number,
			confirmed = c.confirmed,
		}
		number, isCopy := signInNumberToConfirm(given, c.stored)
		assert(
			number == c.expected && isCopy == c.isCopy,
			fmt.tprintf("%s: got %d and %v", c.what, number, isCopy),
		)
	}
}

@(test)
testDeviceListsAccount :: proc(t: ^testing.T) {
	_ = t
	alice, bob := deviceTestKey("alice"), deviceTestKey("bob")
	phone := deviceTestKey("alice-phone")
	created := DEVICE_TEST_CREATED_AT
	first := deviceTestList(alice, created, {alice.device, created, 0})
	second := deviceTestList(
		alice,
		created + 1,
		{alice.device, created, 0},
		{phone.device, created + 1, 0},
	)
	bobs := deviceTestList(bob, created, {bob.device, created, 0})

	accountKey, ok := deviceListsAccount({first, second})
	assert(ok && accountKey == alice.public, "expected alice's lists")
	_, ok = deviceListsAccount({})
	assert(!ok, "expected no lists to be refused")
	_, ok = deviceListsAccount({first, first, first, first, second})
	assert(!ok, "expected more than four lists to be refused")
	_, ok = deviceListsAccount({first, bobs})
	assert(!ok, "expected the lists of two accounts to be refused")
	_, ok = deviceListsAccount({bobs[:len(bobs) - 1]})
	assert(!ok, "expected a short list to be refused")
	forged := make([]u8, len(second), context.temp_allocator)
	copy(forged, second)
	forged[len(forged) - 1] ~= 1
	_, ok = deviceListsAccount({first, forged})
	assert(!ok, "expected a forged signature to be refused")
	// Names alice's account and is signed by bob.
	stolen := make([]u8, len(bobs), context.temp_allocator)
	copy(stolen, bobs)
	copy(stolen[1:33], alice.public[:])
	_, ok = deviceListsAccount({stolen})
	assert(!ok, "expected a list that another key signed to be refused")
}

@(test)
testCheckUserKeyBundle :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	server, other := deviceTestKey("server"), deviceTestKey("other-server")
	encryptionKey := testEncryptionPublicKey("alice")
	created := DEVICE_TEST_CREATED_AT
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)

	account, err := signEncryptionKeyBundle(
		alice.private,
		encryptionKey,
		testKEMPublicKey(),
		created,
	)
	assert(err == .None, "expected a version 2 bundle")
	version2 := UserKeyBundle_fromEncryptionKeyBundle(account, 7)
	result, device, checkErr := checkUserKeyBundle(&version2, server.public, &known)
	assert(
		result == .Valid && checkErr == .None && device.deviceKey == alice.device,
		fmt.tprintf("expected a version 2 bundle to be the account key's, got %v", result),
	)
	changed := version2
	changed.createdAt += 1
	_, _, checkErr = checkUserKeyBundle(&changed, server.public, &known)
	assert(checkErr != .None, "expected a changed version 2 bundle to be refused")

	list := deviceTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0})
	names := deviceTestNames(list)
	signed: DeviceKeyBundle
	signed, err = signDeviceKeyBundle(
		phone.private,
		alice.public,
		names,
		server.public,
		encryptionKey,
		testKEMPublicKey(),
		created,
	)
	assert(err == .None, "expected a version 3 bundle")
	version3 := UserKeyBundle_fromDeviceKeyBundle(signed, alice.public, 7)
	assert(
		UserKeyBundle_toDeviceKeyBundle(version3) == signed,
		"expected the version 3 bundle to survive the way to the wire and back",
	)
	result, _, checkErr = checkUserKeyBundle(&version3, server.public, &known)
	assert(result == .UnknownDevice, "expected the phone to be unknown without the list")
	deviceTestLearn(&known, list)
	result, device, checkErr = checkUserKeyBundle(&version3, server.public, &known)
	assert(
		result == .Valid && checkErr == .None && device.deviceKey == phone.device,
		fmt.tprintf("expected the phone's bundle, got %v", result),
	)
	_, _, checkErr = checkUserKeyBundle(&version3, other.public, &known)
	assert(checkErr != .None, "expected a bundle for another server to be refused")

	// Neither version passes for the other, and an unknown one never passes.
	for version in ([?]u8{0, 1, 4}) {
		changed = version3
		changed.bundleVersion = version
		_, _, checkErr = checkUserKeyBundle(&changed, server.public, &known)
		assert(checkErr != .None, fmt.tprintf("expected version %d to be refused", version))
	}
	changed = version3
	changed.bundleVersion = KEY_BUNDLE_VERSION_ACCOUNT
	_, _, checkErr = checkUserKeyBundle(&changed, server.public, &known)
	assert(checkErr != .None, "expected a version 3 signature not to pass as version 2")
	changed = version2
	changed.bundleVersion = KEY_BUNDLE_VERSION_DEVICE
	changed.deviceTag = deviceTag(alice.device)
	_, _, checkErr = checkUserKeyBundle(&changed, server.public, &known)
	assert(checkErr != .None, "expected a version 2 signature not to pass as version 3")
	changed = version3
	changed.identityPublicKey = phone.public
	_, _, checkErr = checkUserKeyBundle(&changed, server.public, &known)
	assert(checkErr != .None, "expected another account key than the known one to be refused")
	for count in ([?]int{-1, DEVICE_LISTS_NAMED_MAX + 1, max(int)}) {
		changed = version3
		changed.deviceLists.count = count
		_, _, checkErr = checkUserKeyBundle(&changed, server.public, &known)
		assert(checkErr != .None, fmt.tprintf("expected %d names to be refused", count))
	}

	// Once a list removes the account key, a version 2 bundle is a removed device's.
	deviceTestLearn(
		&known,
		deviceTestList(
			alice,
			created + 2,
			{alice.device, created, created + 2},
			{phone.device, created, 0},
		),
	)
	result, _, _ = checkUserKeyBundle(&version2, server.public, &known)
	assert(result == .RemovedDevice, fmt.tprintf("expected a removed device, got %v", result))
}

// Four lists of the largest size, which is what a session that is asked for its lists may send in
// one packet, fit into the largest packet the server decodes from it.
@(test)
testDeviceListSignInPacketFits :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	created := DEVICE_TEST_CREATED_AT
	entries := make([]DeviceEntry, DEVICES_EVER_MAX, context.temp_allocator)
	entries[0] = {alice.device, created, 0}
	for index in 1 ..< len(entries) {
		entries[index] = {deviceTestFakeKey(index), created, created}
	}
	list := deviceTestList(alice, created, ..entries)
	assert(len(list) == DEVICE_LIST_MAX_BYTES, "expected a list of the largest size")
	lists := make([dynamic][]u8, context.temp_allocator)
	for _ in 0 ..< DEVICE_LISTS_PER_PACKET_MAX {
		append(&lists, list)
	}
	inner, ok := buildPacketBytes(
		.ClientStoreDeviceLists,
		ClientStoreDeviceListsPayload{lists = lists},
	)
	assert(ok, "expected ClientStoreDeviceLists to encode")
	defer delete(inner)
	// Sealing adds a tag, a counter and another packet around it, far less than 512 bytes.
	assert(
		len(inner) + 512 <= DEVICE_LIST_SIGN_IN_PACKET_MAX_BYTES,
		fmt.tprintf("expected the packet to fit, got %d bytes", len(inner)),
	)
}

@(test)
testSignInDeviceStatus :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	created := DEVICE_TEST_CREATED_AT
	expect :: proc(
		what: string,
		merged: []DeviceEntry,
		key: DevicePublicKeyBytes,
		expected: DatabaseDeviceStatus,
	) {
		status := signInDeviceStatus(deviceTestKey("alice").public, merged, key)
		assert(status == expected, fmt.tprintf("%s: got %v", what, status))
	}
	expect("the account key without a list", {}, alice.device, .Accepted)
	expect("another key without a list", {}, phone.device, .NotListed)
	two := deviceTestSorted({alice.device, created, 0}, {phone.device, created + 1, 0})
	expect("the account key with a phone", two, alice.device, .Accepted)
	expect("the phone", two, phone.device, .Accepted)
	expect("a stranger", two, deviceTestFakeKey(1), .NotListed)
	locked := deviceTestSorted({alice.device, created, created + 2}, {phone.device, created + 1, 0})
	expect("the account key of a locked account", locked, alice.device, .Removed)
	expect("the new device of a locked account", locked, phone.device, .Accepted)
	elsewhere := deviceTestSorted({phone.device, created, 0})
	expect("an account key that no list has", elsewhere, alice.device, .NotListed)

	// The first five by the time they were added, and the sixth when one of them is removed.
	many := deviceTestSorted(
		{alice.device, created, 0},
		{deviceTestFakeKey(1), created + 1, 0},
		{deviceTestFakeKey(2), created + 2, 0},
		{deviceTestFakeKey(3), created + 3, 0},
		{deviceTestFakeKey(4), created + 4, 0},
		{phone.device, created + 5, 0},
	)
	expect("the fifth device", many, deviceTestFakeKey(4), .Accepted)
	expect("the sixth device", many, phone.device, .TooMany)
	for &entry in many {
		if entry.deviceKey == deviceTestFakeKey(2) {
			entry.removedAt = created + 6
		}
	}
	expect("the sixth device after a removal", many, phone.device, .Accepted)
	expect("the removed device", many, deviceTestFakeKey(2), .Removed)

	// Of two devices with one tag only the first counts.
	first := deviceTestHexKey(DEVICE_TEST_SAME_TAG_A)
	second := deviceTestHexKey(DEVICE_TEST_SAME_TAG_B)
	tags := deviceTestSorted(
		{alice.device, created, 0},
		{first, created + 1, 0},
		{second, created + 2, 0},
	)
	expect("the first of two with one tag", tags, first, .Accepted)
	expect("the second of two with one tag", tags, second, .TooMany)
}

@(test)
testCheckDeviceKeyBundleOf :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	server, other := deviceTestKey("server"), deviceTestKey("other-server")
	encryptionKey := testEncryptionPublicKey("alice")
	seed := KEMSeedBytes{0 = 7}
	created := DEVICE_TEST_CREATED_AT
	list := deviceTestList(alice, created, {alice.device, created, 0}, {phone.device, created, 0})
	names := deviceTestNames(list)

	own, err := signDeviceKeyBundleFromSeed(
		alice.private,
		alice.public,
		{},
		server.public,
		encryptionKey,
		seed,
		created,
	)
	assert(err == .None, fmt.tprintf("expected alice's bundle, got %v", err))
	decapsulationKey := new(mlkem.Decapsulation_Key, context.temp_allocator)
	kemPublicKey, kemOK := kemKeyPairFromSeed(seed, decapsulationKey)
	assert(kemOK && own.kemPublicKey == kemPublicKey, "expected the ML-KEM key that the seed makes")
	err = checkDeviceKeyBundleOf(&own, server.public, alice.public, alice.device)
	assert(err == .None, fmt.tprintf("expected alice's own bundle to be valid, got %v", err))

	phones, phoneErr := signDeviceKeyBundleFromSeed(
		phone.private,
		alice.public,
		names,
		server.public,
		encryptionKey,
		seed,
		created,
	)
	assert(phoneErr == .None, "expected the phone's bundle")
	err = checkDeviceKeyBundleOf(&phones, server.public, alice.public, phone.device)
	assert(err == .None, fmt.tprintf("expected the phone's bundle to be valid, got %v", err))

	refuse :: proc(
		what: string,
		bundle: DeviceKeyBundle,
		server, account: IdentityPublicKeyBytes,
		device: DevicePublicKeyBytes,
	) {
		bundle := bundle
		err := checkDeviceKeyBundleOf(&bundle, server, account, device)
		assert(err != .None, fmt.tprintf("%s: expected it refused", what))
	}
	refuse("for another server", phones, other.public, alice.public, phone.device)
	refuse("of another account", phones, server.public, phone.public, phone.device)
	refuse("of another device", phones, server.public, alice.public, alice.device)
	changed := phones
	changed.signed.tag = deviceTag(alice.device)
	refuse("with another device's tag", changed, server.public, alice.public, alice.device)
	refuse("with a tag not the signer's", changed, server.public, alice.public, phone.device)
	changed = phones
	changed.signed.lists = {}
	refuse("without its lists", changed, server.public, alice.public, phone.device)
	changed = phones
	changed.signed.lists.names[0][0] ~= 1
	refuse("with another list", changed, server.public, alice.public, phone.device)
	for count in ([?]int{-1, DEVICE_LISTS_NAMED_MAX + 1, max(int)}) {
		changed = phones
		changed.signed.lists.count = count
		what := fmt.tprintf("with %d names", count)
		refuse(what, changed, server.public, alice.public, phone.device)
	}
	changed = phones
	changed.createdAt += 1
	refuse("with another time", changed, server.public, alice.public, phone.device)
	changed = phones
	changed.encryptionPublicKey = {}
	refuse("with a zero key", changed, server.public, alice.public, phone.device)

	// A device that is not the account key has to name a list.
	unlisted, unlistedErr := signDeviceKeyBundleFromSeed(
		phone.private,
		alice.public,
		{},
		server.public,
		encryptionKey,
		seed,
		created,
	)
	if unlistedErr == .None {
		refuse("a phone without a list", unlisted, server.public, alice.public, phone.device)
	}
}
