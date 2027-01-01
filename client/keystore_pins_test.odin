package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// What a server's answer with this bundle alone would leave of an account, without the ML-KEM key
// in memory.
testKeyPin :: proc(bundle: common.UserKeyBundle, verified := false) -> KeyPin {
	pin := KeyPin_init(bundle.userId, bundle.identityPublicKey, 1_731_600_000)
	pin.verified = verified
	pinned := KeyPinBundle {
		deviceKey           = common.DevicePublicKeyBytes(bundle.identityPublicKey),
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt           = bundle.createdAt,
		kemAlgorithm        = bundle.kemAlgorithm,
	}
	if bundle.kemAlgorithm != .None {
		pinned.kemDigest = common.kemPublicKeyDigest(bundle.kemPublicKey)
	}
	append(&pin.bundles, pinned)
	return pin
}

// Everything that the key store keeps of a pin, to compare two of them. Temporary.
testKeyPinText :: proc(pin: ^KeyPin) -> string {
	store := KeyStore {
		loaded = true,
		pins   = make([dynamic]KeyPin, 0, 1, context.temp_allocator),
	}
	append(&store.pins, pin^)
	data, ok := keyStoreEncode(store)
	assert(ok, "expected the pin to encode")
	defer delete(data)
	return strings.clone(string(data), context.temp_allocator)
}

// The account's pin goes, as if this client had never heard of its key.
testRemovePin :: proc(store: ^KeyStore, userID: int) {
	if index := KeyStore_pinIndex(store^, userID); index >= 0 {
		KeyPin_deinit(&store.pins[index])
		ordered_remove(&store.pins, index)
	}
}

@(private = "file")
expectAnswer :: proc(what: string, answer, expected: KeyPinAnswer) {
	assert(answer == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, answer))
}

@(private = "file")
expectSealingTo :: proc(what: string, pin: ^KeyPin, bundle: common.UserKeyBundle) {
	sealing := KeyPin_sealingBundle(pin)
	assert(
		sealing != nil && sealing.encryptionPublicKey == bundle.encryptionPublicKey,
		fmt.tprintf("%s: expected another bundle to seal to, got %v", what, sealing),
	)
	assert(sealing.kemKey != nil, fmt.tprintf("%s: expected its ML-KEM key in memory", what))
}

@(private = "file")
expectNothingToSealTo :: proc(what: string, pin: ^KeyPin) {
	sealing := KeyPin_sealingBundle(pin)
	assert(sealing == nil, fmt.tprintf("%s: expected no bundle to seal to, got %v", what, sealing))
}

// One account from its first bundle over a second device to that device's removal.
@(test)
testKeyPinFollowsTheDevicesOfAnAccount :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	_, otherServerKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	pin.verified = true
	defer KeyPin_deinit(&pin)

	alone := testBundleOf(bob, bob.first, serverKey, 2_000)
	answer := KeyPin_takeKeys(&pin, serverKey, {alone}, nil, true)
	expectAnswer("the first bundle", answer, {changed = true, heard = true})
	expectSealingTo("the first bundle", &pin, alone)
	answer = KeyPin_takeKeys(&pin, serverKey, {alone}, nil, true)
	expectAnswer("the same again", answer, {})

	elsewhere := testBundleOf(bob, bob.first, otherServerKey, 9_000)
	answer = KeyPin_takeKeys(&pin, serverKey, {elsewhere}, nil, false)
	expectAnswer("a bundle signed for another server", answer, {refused = true})

	// A phone comes. Its bundle needs the list that has it.
	phone := TestDeviceAccount_add(&bob, 3_000)
	both := TestDeviceAccount_list(bob, 3_000)
	ofPhone := testBundleOf(bob, phone, serverKey, 3_100, both)
	answer = KeyPin_takeKeys(&pin, serverKey, {ofPhone}, nil, false)
	expectAnswer("an unknown device", answer, {unknownDevice = true})
	assert(len(pin.bundles) == 1, "expected nothing pinned of an unknown device")
	answer = KeyPin_takeKeys(&pin, serverKey, {ofPhone, alone}, {both}, true)
	expectAnswer("a new device", answer, {learned = true, changed = true})
	assert(len(pin.bundles) == 2 && pin.verified, "expected both devices pinned, still verified")
	// No removal is known, so a bundle from before the list is as good as before.
	expectSealingTo("two devices", &pin, alone)
	assert(
		KeyPin_matchesDigest(pin, testAccountDigest(bob, bob.devices[:], ofPhone, alone)),
		"expected the digest of both devices to match",
	)
	assert(
		!KeyPin_matchesDigest(pin, testAccountDigest(bob, bob.devices[:], alone)) &&
		!KeyPin_matchesDigest(pin, testAccountDigest(bob, nil, alone)),
		"expected a digest without the phone, or without the list, not to match",
	)

	// An answer without the first device's bundle: the phone's is what can be sealed to.
	answer = KeyPin_takeKeys(&pin, serverKey, {ofPhone}, {both}, true)
	expectAnswer("an answer without the first device", answer, {})
	expectSealingTo("an answer without the first device", &pin, ofPhone)
	// And the other way round: which of the two is looked at first depends on their keys.
	KeyPin_takeKeys(&pin, serverKey, {alone}, nil, true)
	expectSealingTo("an answer without the phone", &pin, alone)
	KeyPin_takeKeys(&pin, serverKey, {ofPhone}, nil, false)
	expectSealingTo("the phone's bundle again", &pin, alone)

	// The phone is removed. Bundles whose signature does not name the removal are not used.
	TestDeviceAccount_remove(&bob, phone, 4_000)
	removal := TestDeviceAccount_list(bob, 4_000)
	answer = KeyPin_takeKeys(&pin, serverKey, nil, {removal}, false)
	expectAnswer("a removal", answer, {learned = true, changed = true})
	assert(
		len(pin.bundles) == 1 && KeyPin_bundle(&pin, phone.key) == nil,
		"expected the removed device's keys gone",
	)
	expectNothingToSealTo("after a removal", &pin)
	answer = KeyPin_takeKeys(&pin, serverKey, {ofPhone}, {both}, false)
	expectAnswer("the removed device's bundle again", answer, {})
	expectNothingToSealTo("the removed device's bundle again", &pin)
	again := testBundleOfKeys(bob, bob.first, serverKey, alone, 4_100, removal)
	answer = KeyPin_takeKeys(&pin, serverKey, {again}, nil, false)
	expectAnswer("the first device's keys signed again", answer, {changed = true})
	expectSealingTo("the first device's keys signed again", &pin, alone)
	assert(pin.verified, "expected the account still verified")

	// An older list does not bring the device back.
	answer = KeyPin_takeKeys(&pin, serverKey, {ofPhone}, {both}, true)
	expectAnswer("the older list again", answer, {})
	assert(KeyPin_bundle(&pin, phone.key) == nil, "expected a removal to be final")
}

// Every device's keys only go forward, and one device's time says nothing about another's.
@(test)
testKeyPinRefusesOlderKeysOfEveryDevice :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	list := TestDeviceAccount_list(bob, 1_500)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&pin)

	ofPhone := testBundleOf(bob, phone, serverKey, 9_000, list)
	computer := testBundleOf(bob, bob.first, serverKey, 5_000, list)
	answer := KeyPin_takeKeys(&pin, serverKey, {ofPhone, computer}, {list}, true)
	expectAnswer("both devices", answer, {learned = true, changed = true, heard = true})

	for createdAt in ([2]u64{4_999, 5_000}) {
		older := testBundleOf(bob, bob.first, serverKey, createdAt, list)
		answer = KeyPin_takeKeys(&pin, serverKey, {older}, nil, false)
		expectAnswer("other keys that are not newer", answer, {refused = true})
		expectSealingTo("other keys that are not newer", &pin, computer)
	}
	// The rest of an answer counts, whatever is wrong with one bundle.
	older := testBundleOf(bob, phone, serverKey, 8_000, list)
	renewed := testBundleOf(bob, bob.first, serverKey, 5_001, list)
	answer = KeyPin_takeKeys(&pin, serverKey, {older, renewed}, nil, false)
	expectAnswer("one older and one newer", answer, {refused = true, changed = true})
	expectSealingTo("one older and one newer", &pin, renewed)
	assert(
		KeyPin_bundle(&pin, phone.key).encryptionPublicKey == ofPhone.encryptionPublicKey,
		"expected the phone's newer keys to stay",
	)

	// The same keys, signed at another time: the newest time counts, so that nothing from in
	// between can come back.
	signedLater := testBundleOfKeys(bob, bob.first, serverKey, renewed, 7_000, list)
	answer = KeyPin_takeKeys(&pin, serverKey, {signedLater}, nil, false)
	expectAnswer("the same keys signed later", answer, {changed = true})
	answer = KeyPin_takeKeys(&pin, serverKey, {renewed}, nil, false)
	expectAnswer("the same keys signed earlier", answer, {})
	between := testBundleOf(bob, bob.first, serverKey, 6_000, list)
	answer = KeyPin_takeKeys(&pin, serverKey, {between}, nil, false)
	expectAnswer("other keys from in between", answer, {refused = true})
	assert(
		KeyPin_bundle(&pin, bob.first.key).createdAt == 7_000,
		"expected the newest time to stay",
	)
}

// Two signatures of the same keys with one time (a device that signed again within a second): the
// one that covers the known removals stays, in whatever order they come.
@(test)
testKeyPinKeepsTheSignatureThatMayBeUsed :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	TestDeviceAccount_remove(&bob, phone, 1_600)
	removal := TestDeviceAccount_list(bob, 1_600)
	before := testBundleOf(bob, bob.first, serverKey, 2_000, both)
	after := testBundleOfKeys(bob, bob.first, serverKey, before, 2_000, removal)
	for order in ([2][2]common.UserKeyBundle{{before, after}, {after, before}}) {
		pin := KeyPin_init(2, TestDeviceAccount_key(bob))
		defer KeyPin_deinit(&pin)
		KeyPin_takeKeys(&pin, serverKey, nil, {both, removal}, false)
		for bundle in order {
			KeyPin_takeKeys(&pin, serverKey, {bundle}, {both}, false)
		}
		expectSealingTo("the same keys and time", &pin, after)
	}
}

// A list that a device names and that is not here is waited for, until it comes or the device
// turns out to be removed.
@(test)
testKeyPinWaitsForNamedLists :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	tablet := TestDeviceAccount_add(&bob, 1_600)
	three := TestDeviceAccount_list(bob, 1_600)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&pin)
	first := testBundleOf(bob, bob.first, serverKey, 1_550, both)
	KeyPin_takeKeys(&pin, serverKey, {first}, {both}, true)

	// The server keeps the newer list back, but the phone's signature names it.
	ofPhone := testBundleOf(bob, phone, serverKey, 1_700, three)
	answer := KeyPin_takeKeys(&pin, serverKey, {first, ofPhone}, {both}, true)
	expectAnswer("a list that is kept back", answer, {changed = true})
	names := KeyPin_awaitedNames(pin)
	assert(
		len(names) == 1 && names[0] == testListName(three) && len(pin.bundles) == 1,
		fmt.tprintf("expected one awaited list and no keys of the phone, got %v", pin.awaited),
	)
	answer = KeyPin_takeKeys(&pin, serverKey, {first, ofPhone}, {both}, true)
	expectAnswer("the same answer again", answer, {})

	clone := KeyPin_clone(pin)
	defer KeyPin_deinit(&clone)
	assert(testKeyPinText(&clone) == testKeyPinText(&pin), "expected a clone to be the same")
	answer = KeyPin_takeKeys(&clone, serverKey, nil, {three}, false)
	expectAnswer("the list", answer, {learned = true, changed = true})
	assert(len(clone.awaited) == 0, "expected the wait over with the list")
	answer = KeyPin_takeKeys(&clone, serverKey, {first, ofPhone}, {three}, true)
	expectAnswer("the bundle that waited", answer, {changed = true})
	assert(len(clone.bundles) == 2, "expected the phone's keys pinned")

	// Another computer removes the phone, which may have named a list that does not exist.
	withoutTablet := testDeviceAccount(2)
	withoutTablet.first = bob.first
	clear(&withoutTablet.devices)
	for entry in bob.devices {
		if entry.deviceKey != tablet.key {
			append(&withoutTablet.devices, entry)
		}
	}
	TestDeviceAccount_remove(&withoutTablet, phone, 1_800)
	removal := TestDeviceAccount_list(withoutTablet, 1_800)
	answer = KeyPin_takeKeys(&pin, serverKey, nil, {removal}, false)
	expectAnswer("the phone's removal", answer, {learned = true, changed = true})
	assert(len(pin.awaited) == 0, "expected nothing awaited for a removed device")
	answer = KeyPin_takeKeys(&pin, serverKey, {ofPhone}, nil, false)
	expectAnswer("the removed device's bundle", answer, {})
	assert(len(pin.awaited) == 0, "expected a removed device's names not to count")
}

// One device cannot make this client wait for any number of lists, nor one bundle for the same
// twice.
@(test)
testKeyPinAwaitsAFewListsPerDevice :: proc(t: ^testing.T) {
	_ = t
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&pin)
	for index in 0 ..< KEY_PIN_AWAITED_PER_DEVICE_MAX + 3 {
		name := common.DeviceListName{0 = 1, 1 = u8(index)}
		added := KeyPin_awaitLists(&pin, phone.key, {name, name})
		assert(
			added == (index < KEY_PIN_AWAITED_PER_DEVICE_MAX),
			fmt.tprintf("expected %d awaited lists at most", KEY_PIN_AWAITED_PER_DEVICE_MAX),
		)
	}
	assert(len(pin.awaited) == KEY_PIN_AWAITED_PER_DEVICE_MAX, "expected every name once")
	// Another device has its own share, and names that both wait for are asked for once.
	shared := pin.awaited[0].name
	assert(KeyPin_awaitLists(&pin, bob.first.key, {shared}), "expected another device's wait")
	names := KeyPin_awaitedNames(pin)
	assert(
		len(names) == min(KEY_PIN_AWAITED_PER_DEVICE_MAX, common.DEVICE_LISTS_SERVED_MAX),
		fmt.tprintf("expected each name asked for once, got %d", len(names)),
	)
}

// Version 2 bundles sign nothing about lists, so what a server writes there is not believed.
@(test)
testKeyPinIgnoresTheListsOfAVersion2Bundle :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	TestDeviceAccount_remove(&bob, phone, 1_600)
	removal := TestDeviceAccount_list(bob, 1_600)
	peer := E2EETestPeer {
		userID     = 2,
		privateKey = bob.first.privateKey,
	}
	bundle := e2eeTestBundle(peer, 1_700)
	bundle.deviceLists = testListNames(removal)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&pin)
	answer := KeyPin_takeKeys(&pin, serverKey, {bundle}, nil, true)
	expectAnswer("a version 2 bundle", answer, {changed = true, heard = true})
	expectSealingTo("a version 2 bundle", &pin, bundle)
	// Without the ML-KEM key, as pinned before protocol 39, no digest says that nothing is new.
	digestOf :: proc(pin: KeyPin) -> common.UserKeyDigest {
		only := pin.bundles[0]
		ofDevice := common.DeviceBundleDigest {
			deviceKey = only.deviceKey,
			digest = common.encryptionKeyBundleDigest(
				pin.known.accountKey,
				only.encryptionPublicKey,
				only.kemAlgorithm,
				only.kemDigest,
				only.createdAt,
			),
		}
		return {
			userId = pin.userID,
			digest = common.accountKeyDigest(pin.known.accountKey, nil, {ofDevice}),
		}
	}
	assert(KeyPin_matchesDigest(pin, digestOf(pin)), "expected the pin's own digest to match")
	withoutKEM := KeyPin_clone(pin)
	defer KeyPin_deinit(&withoutKEM)
	withoutKEM.bundles[0].kemAlgorithm = .None
	withoutKEM.bundles[0].kemDigest = {}
	assert(
		!KeyPin_matchesDigest(withoutKEM, digestOf(withoutKEM)),
		"expected no digest to match a pin without an ML-KEM key",
	)
	answer = KeyPin_takeKeys(&pin, serverKey, {bundle}, {removal}, true)
	expectAnswer("the same with a list", answer, {learned = true, changed = true})
	expectNothingToSealTo("a removal that the signature does not name", &pin)
}

// Lists that a device has not: from another account, damaged, or signed by somebody else.
@(test)
testKeyPinRefusesForeignLists :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob, carol := testDeviceAccount(2), testDeviceAccount(3)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&pin)
	damaged := TestDeviceAccount_list(bob, 1_000)
	damaged[len(damaged) - 1] ~= 1
	good := testBundleOf(bob, bob.first, serverKey, 2_000)
	for list in ([3][]u8{TestDeviceAccount_list(carol, 1_000), damaged, {}}) {
		answer := KeyPin_takeKeys(&pin, serverKey, nil, {list}, false)
		expectAnswer("a foreign list", answer, {refused = true})
	}
	answer := KeyPin_takeKeys(&pin, serverKey, {good}, {damaged}, true)
	expectAnswer("a good bundle beside a damaged list", answer, {refused = true, changed = true})
	assert(len(pin.known.lists) == 0 && len(pin.known.devices) == 0, "expected no list learned")
	carols := KeyPin_init(3, TestDeviceAccount_key(carol))
	defer KeyPin_deinit(&carols)
	answer = KeyPin_takeKeys(&carols, serverKey, {good}, nil, true)
	expectAnswer("another account's bundle", answer, {refused = true})
}

// Everything about an account's devices survives the file, and with it the wait for a list.
@(test)
testKeyStoreKeepsDeviceListsAndWaits :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	tablet := TestDeviceAccount_add(&bob, 1_600)
	three := TestDeviceAccount_list(bob, 1_600)
	TestDeviceAccount_remove(&bob, tablet, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	TestDeviceAccount_add(&bob, 1_800)
	keptBack := TestDeviceAccount_list(bob, 1_800)

	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
		signInNumber    = common.SIGN_IN_NUMBER_MAX,
		signedInName    = strings.clone("Älex \"A\""),
	}
	defer KeyStore_deinit(&store)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob), 1_731_600_000)
	pin.verified = true
	first := testBundleOf(bob, bob.first, serverKey, max(u64), removal)
	ofPhone := testBundleOf(bob, phone, serverKey, 1_650, both)
	KeyPin_takeKeys(&pin, serverKey, {first, ofPhone}, {both, three, removal}, true)
	// both is named by the phone's bundle and so stays in full, three is only a name.
	assert(
		len(pin.known.lists) == 2 && len(pin.known.older) == 1 && len(pin.bundles) == 2,
		fmt.tprintf(
			"expected 2 lists, 1 name and 2 bundles, got %d, %d and %d",
			len(pin.known.lists),
			len(pin.known.older),
			len(pin.bundles),
		),
	)
	waits := testBundleOfKeys(bob, phone, serverKey, ofPhone, 1_900, keptBack)
	KeyPin_takeKeys(&pin, serverKey, {waits}, nil, false)
	assert(len(pin.awaited) == 1, "expected the kept back list awaited")
	KeyStore_setPin(&store, pin)

	data, ok := keyStoreEncode(store)
	assert(ok, "expected the store to encode")
	defer delete(data)
	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	assert(parsed.writable, fmt.tprintf("expected a writable store, got %q", parsed.loadError))
	assert(
		parsed.signInNumber == store.signInNumber && parsed.signedInName == store.signedInName,
		fmt.tprintf(
			"expected the sign-in back, got %d %q",
			parsed.signInNumber,
			parsed.signedInName,
		),
	)
	read, _ := KeyStore_pin(&parsed, 2)
	kept, _ := KeyStore_pin(&store, 2)
	assert(testKeyPinText(read) == testKeyPinText(kept), "expected the same pin back")
	assert(
		slice.equal(read.known.devices[:], kept.known.devices[:]) &&
		KeyPin_deviceIsKnownRemoved(read^, tablet.key),
		"expected the merged devices back, with the removal",
	)
	assert(
		KeyPin_bundle(read, bob.first.key).createdAt == max(u64),
		"expected the largest time back",
	)

	// The pin works on as before: the wait ends with the list, and older keys are refused.
	first = testBundleOfKeys(bob, bob.first, serverKey, first, max(u64), removal)
	answer := KeyPin_takeKeys(read, serverKey, {first, waits}, {both, keptBack}, true)
	expectAnswer("the list after a restart", answer, {learned = true, changed = true})
	assert(len(read.awaited) == 0, "expected the wait over")
	expectSealingTo("after a restart", read, first)
}

KeyPin_deviceIsKnownRemoved :: proc(pin: KeyPin, key: common.DevicePublicKeyBytes) -> bool {
	for device in pin.known.devices {
		if device.deviceKey == key {
			return device.removedAt != 0
		}
	}
	return false
}

// A damaged entry of any kind makes the store read-only, and the other accounts' pins stay.
@(test)
testKeyStoreRefusesDamagedDeviceEntries :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob, carol := testDeviceAccount(2), testDeviceAccount(3)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	TestDeviceAccount_add(&bob, 1_800)
	keptBack := TestDeviceAccount_list(bob, 1_800)
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	carols := KeyPin_init(3, TestDeviceAccount_key(carol))
	KeyPin_takeKeys(
		&carols,
		serverKey,
		{testBundleOf(carol, carol.first, serverKey, 1_000)},
		nil,
		true,
	)
	KeyStore_setPin(&store, carols)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	KeyPin_takeKeys(
		&pin,
		serverKey,
		{
			testBundleOf(bob, bob.first, serverKey, 1_600, both),
			testBundleOf(bob, phone, serverKey, 1_900, keptBack),
		},
		{both},
		true,
	)
	assert(len(pin.bundles) == 1 && len(pin.awaited) == 1, "expected a bundle and a wait")
	KeyStore_setPin(&store, pin)
	data, ok := keyStoreEncode(store)
	assert(ok, "expected the store to encode")
	defer delete(data)

	hex :: proc(bytes: []u8) -> string {
		text := common.encodeBytesToHex(bytes)
		defer delete(text)
		return strings.clone(text, context.temp_allocator)
	}
	listHex := hex(both)
	name, awaitedName := testListName(both), testListName(keptBack)
	nameHex, awaitedHex := hex(name[:]), hex(awaitedName[:])
	phoneKey := phone.key
	carolsList := hex(TestDeviceAccount_list(carol, 1_000))
	at := strings.index(string(data), `"created_at": 1600`)
	assert(at > 0, "expected the time of bob's bundle in the file")
	bundleStart := strings.last_index(string(data[:at]), "{")
	bundle := string(data[bundleStart:at + strings.index(string(data[at:]), "}") + 1])
	noAlgorithm, _ := strings.replace(
		bundle,
		`"kem_algorithm"`,
		`"kem_algorithm_was"`,
		1,
		context.temp_allocator,
	)
	Case :: struct {
		label, old, new: string,
	}
	cases := [?]Case {
		{"a list cut short", listHex, listHex[:len(listHex) - 2]},
		{"a list that is no hex", listHex, "zz"},
		{"another account's list", listHex, carolsList},
		{"half a device", `"devices": "`, `"devices": "00`},
		{"half a name", nameHex, nameHex[2:]},
		{"an awaited list without a name", awaitedHex, ""},
		{
			"an awaited list of half a device",
			fmt.tprintf(`"device_key": "%s"`, hex(phoneKey[:])),
			`"device_key": "00"`,
		},
		{"an ML-KEM digest without its algorithm", bundle, noAlgorithm},
		{"two bundles of one device", bundle, fmt.tprintf("%s, %s", bundle, bundle)},
	}
	for testCase in cases {
		text, _ := strings.replace(
			string(data),
			testCase.old,
			testCase.new,
			1,
			context.temp_allocator,
		)
		assert(text != string(data), fmt.tprintf("expected %s in the file", testCase.label))
		parsed := keyStoreParse(transmute([]u8)text, serverKey)
		defer KeyStore_deinit(&parsed)
		assert(
			!parsed.writable && len(parsed.loadError) > 0,
			fmt.tprintf("expected %s to make the store read-only", testCase.label),
		)
		assert(
			len(parsed.pins) == 1 && parsed.pins[0].userID == 3,
			fmt.tprintf("expected carol's pin beside %s, got %v", testCase.label, parsed.pins),
		)
	}
}

// A list that a pinned bundle names stays in full, also when a newer one is learned from another
// server right after a restart: without it nothing could be sealed until it was fetched again.
@(test)
testKeyStoreKeepsNamedListsInFull :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	lost := TestDeviceAccount_add(&bob, 1_500)
	TestDeviceAccount_remove(&bob, lost, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	first := testBundleOf(bob, bob.first, serverKey, 1_800, removal)
	KeyPin_takeKeys(&pin, serverKey, {first}, {removal}, true)
	KeyStore_setPin(&store, pin)
	data, ok := keyStoreEncode(store)
	assert(ok, "expected the store to encode")
	defer delete(data)
	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	read, _ := KeyStore_pin(&parsed, 2)

	TestDeviceAccount_add(&bob, 1_900)
	there := KeyPin_init(9, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&there)
	KeyPin_takeKeys(&there, serverKey, nil, {TestDeviceAccount_list(bob, 1_900)}, false)
	assert(KeyPin_learnFrom(read, there), "expected the newer list learned")
	assert(len(read.known.lists) == 2, "expected both lists in full")
	assert(KeyPin_sealingBundle(read) != nil, "expected the pinned bundle to cover the removal")
}

// The files of the formats before 7 had one bundle for each account.
@(test)
testKeyStoreReadsTheOldFormats :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	bundle := e2eeTestBundle(E2EETestPeer{userID = 2, privateKey = bob.first.privateKey}, 1_234)
	kemDigest := common.kemPublicKeyDigest(bundle.kemPublicKey)
	accountKey := TestDeviceAccount_key(bob)
	hex :: proc(bytes: []u8) -> string {
		text := common.encodeBytesToHex(bytes)
		defer delete(text)
		return strings.clone(text, context.temp_allocator)
	}
	for format in 1 ..= 6 {
		kem := ""
		if format >= 5 {
			kem = fmt.tprintf(`, "kem_algorithm": 1, "kem_public_key_sha256": "%s"`,
				hex(kemDigest[:]))
		}
		text := fmt.tprintf(
			`{{"format": %d, "server_public_key": "%s", "users": [{{"user_id": 2, ` +
			`"identity_public_key": "%s", "encryption_public_key": "%s", ` +
			`"encryption_key_created_at": 1234, "verified": true, "first_seen": 7%s}}]}}`,
			format,
			hex(serverKey[:]),
			hex(accountKey[:]),
			hex(bundle.encryptionPublicKey[:]),
			kem,
		)
		store := keyStoreParse(transmute([]u8)text, serverKey)
		defer KeyStore_deinit(&store)
		assert(
			store.writable && len(store.pins) == 1,
			fmt.tprintf("expected format %d to load, got %q", format, store.loadError),
		)
		pin := &store.pins[0]
		assert(
			pin.verified && pin.firstSeen == 7 && pin.known.accountKey == accountKey &&
			len(pin.bundles) == 1 &&
			pin.bundles[0].deviceKey == bob.first.key &&
			pin.bundles[0].createdAt == 1_234 &&
			pin.bundles[0].kemAlgorithm == (format >= 5 ? .MLKEM768 : .None) &&
			pin.bundles[0].kemDigest == (format >= 5 ? kemDigest : {}),
			fmt.tprintf("expected format %d's pin, got %v", format, pin^),
		)
		assert(
			store.signInNumber == 0 && store.signedInName == "",
			"expected no sign-in in an old store",
		)
		answer := KeyPin_takeKeys(pin, serverKey, {bundle}, nil, true)
		// Formats up to 4 lack the ML-KEM key, so the bundle that has it must be newer.
		expected := format >= 5 ? KeyPinAnswer{heard = true} : KeyPinAnswer{refused = true}
		expectAnswer(fmt.tprintf("format %d's bundle", format), answer, expected)
	}
}

// Another server's pin of the same account passes its lists on, but not its keys: those are signed
// for that server.
@(test)
testKeyPinLearnsFromAnotherServersPin :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	_, otherServerKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	here := KeyPin_init(2, TestDeviceAccount_key(bob))
	there := KeyPin_init(9, TestDeviceAccount_key(bob))
	defer KeyPin_deinit(&here)
	defer KeyPin_deinit(&there)
	first := testBundleOf(bob, bob.first, serverKey, 1_600, both)
	ofPhone := testBundleOf(bob, phone, serverKey, 1_600, both)
	KeyPin_takeKeys(&here, serverKey, {first, ofPhone}, {both}, true)
	KeyPin_awaitLists(&here, bob.first.key, {{0 = 7}})

	TestDeviceAccount_remove(&bob, phone, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	there9 := testBundleOf(bob, bob.first, otherServerKey, 1_800, removal)
	there9.userId = 9
	KeyPin_takeKeys(&there, otherServerKey, {there9}, {removal}, true)

	// An older list says nothing new of the devices, but its name is known from then on.
	assert(KeyPin_learnFrom(&there, here), "expected the older list's name learned")
	assert(!KeyPin_learnFrom(&there, here), "expected nothing new in the older list")
	expectSealingTo("an older list learned elsewhere", &there, there9)
	assert(KeyPin_learnFrom(&here, there), "expected the removal learned")
	assert(!KeyPin_learnFrom(&here, there), "expected nothing new the second time")
	assert(
		len(here.bundles) == 1 && here.bundles[0].encryptionPublicKey == first.encryptionPublicKey,
		"expected the phone's keys gone, and none of the other server's",
	)
	expectNothingToSealTo("after a removal learned elsewhere", &here)
	assert(len(here.awaited) == 1, "expected the wait for another list to go on")
}

// A pin takes in all that another one of the same account on the same server knows (#367): the
// devices of both, of each device the later keys, and the lists that go with them.
@(test)
testKeyPinCatchesUpWithAnotherPin :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	tablet := TestDeviceAccount_add(&bob, 1_550)
	three := TestDeviceAccount_list(bob, 1_550)
	keysOf :: proc(pin: ^KeyPin, device: TestDevice) -> common.EncryptionPublicKeyBytes {
		bundle := KeyPin_bundle(pin, device.key)
		return bundle != nil ? bundle.encryptionPublicKey : {}
	}

	// Each pin has later keys of one device, keys of the same time of another, and one of them a
	// device that the other has not heard of.
	firstHere := testBundleOf(bob, bob.first, serverKey, 1_600, both)
	firstThere := testBundleOf(bob, bob.first, serverKey, 1_700, three)
	phoneHere := testBundleOf(bob, phone, serverKey, 1_800, both)
	phoneThere := testBundleOf(bob, phone, serverKey, 1_650, three)
	ofTablet := testBundleOf(bob, tablet, serverKey, 1_660, three)
	here := KeyPin_init(2, TestDeviceAccount_key(bob), 7)
	there := KeyPin_init(2, TestDeviceAccount_key(bob), 9)
	defer KeyPin_deinit(&here)
	defer KeyPin_deinit(&there)
	there.verified = true
	KeyPin_takeKeys(&here, serverKey, {firstHere, phoneHere}, {both}, true)
	KeyPin_takeKeys(&there, serverKey, {firstThere, phoneThere, ofTablet}, {both, three}, true)
	for reversed in ([]bool{false, true}) {
		pin := KeyPin_clone(reversed ? there : here)
		defer KeyPin_deinit(&pin)
		KeyPin_catchUp(&pin, reversed ? here : there)
		assert(
			len(pin.bundles) == 3 &&
			keysOf(&pin, bob.first) == firstThere.encryptionPublicKey &&
			keysOf(&pin, phone) == phoneHere.encryptionPublicKey &&
			keysOf(&pin, tablet) == ofTablet.encryptionPublicKey,
			fmt.tprintf("reversed %v: expected each device's later keys, got %v", reversed, pin),
		)
		assert(
			len(pin.known.devices) == 3 &&
			pin.verified == reversed &&
			pin.firstSeen == (reversed ? 9 : 7),
			fmt.tprintf("reversed %v: expected three devices, got %v", reversed, pin),
		)
		after := testKeyPinText(&pin)
		KeyPin_catchUp(&pin, here)
		KeyPin_catchUp(&pin, there)
		assert(testKeyPinText(&pin) == after, "expected nothing new the second time")
	}
	{
		sameTime := testBundleOf(bob, phone, serverKey, 1_800, three)
		other := KeyPin_init(2, TestDeviceAccount_key(bob))
		defer KeyPin_deinit(&other)
		KeyPin_takeKeys(&other, serverKey, {sameTime}, {three}, true)
		pin := KeyPin_clone(here)
		defer KeyPin_deinit(&pin)
		KeyPin_catchUp(&pin, other)
		assert(
			keysOf(&pin, phone) == phoneHere.encryptionPublicKey,
			"expected this pin's keys to stay with the same time",
		)
	}

	// The phone is removed. Only one of the pins knows, and has the first computer's keys with it.
	// The list that these keys name is not newest any more, and without it in full nothing could be
	// sealed to them.
	TestDeviceAccount_remove(&bob, phone, 1_900)
	removal := TestDeviceAccount_list(bob, 1_900)
	TestDeviceAccount_add(&bob, 1_950)
	newest := TestDeviceAccount_list(bob, 1_950)
	afterwards := testBundleOf(bob, bob.first, serverKey, 1_910, removal)
	KeyPin_takeKeys(&there, serverKey, {afterwards}, {removal, newest}, false)
	KeyPin_awaitLists(&there, bob.first.key, {{0 = 7}})
	KeyPin_awaitLists(&here, tablet.key, {{0 = 8}})
	KeyPin_awaitLists(&here, phone.key, {{0 = 9}})
	for reversed in ([]bool{false, true}) {
		pin := KeyPin_clone(reversed ? there : here)
		defer KeyPin_deinit(&pin)
		KeyPin_catchUp(&pin, reversed ? here : there)
		sealing := KeyPin_sealingBundle(&pin)
		assert(
			KeyPin_deviceIsKnownRemoved(pin, phone.key) && KeyPin_bundle(&pin, phone.key) == nil,
			fmt.tprintf("reversed %v: expected the phone's keys gone, got %v", reversed, pin),
		)
		assert(
			sealing != nil && sealing.encryptionPublicKey == afterwards.encryptionPublicKey,
			fmt.tprintf("reversed %v: expected the keys after the removal", reversed),
		)
		names := KeyPin_awaitedNames(pin)
		assert(
			len(names) == 2 &&
			common.deviceListNamesHave(names[:], {0 = 7}) &&
			common.deviceListNamesHave(names[:], {0 = 8}),
			fmt.tprintf("reversed %v: expected both lists awaited, got %v", reversed, names),
		)
	}

	// The other pin's devices count before any list. The keys of a device that is new here name a
	// list that is not newest any more, and it stays in full all the same. And a removal counts
	// even if no list that the other one still has says it (KnownDeviceLists).
	{
		tabletAfterwards := testBundleOf(bob, tablet, serverKey, 1_920, removal)
		other := KeyPin_init(2, TestDeviceAccount_key(bob))
		defer KeyPin_deinit(&other)
		KeyPin_takeKeys(&other, serverKey, {tabletAfterwards}, {removal, newest}, true)
		pin := KeyPin_clone(here)
		defer KeyPin_deinit(&pin)
		KeyPin_catchUp(&pin, other)
		sealing := KeyPin_sealingBundle(&pin)
		assert(
			sealing != nil &&
			sealing.encryptionPublicKey == tabletAfterwards.encryptionPublicKey,
			fmt.tprintf("expected the new tablet's keys to be of use, got %v", sealing),
		)
		for &device in other.known.devices {
			if device.deviceKey == tablet.key {
				device.removedAt = 1_990
			}
		}
		KeyPin_catchUp(&pin, other)
		assert(
			KeyPin_deviceIsKnownRemoved(pin, tablet.key) &&
			KeyPin_bundle(&pin, tablet.key) == nil,
			fmt.tprintf("expected the tablet removed without a list, got %v", pin.known.devices),
		)
	}

	// A list that the other pin has ends the wait for it.
	{
		waiting := KeyPin_clone(here)
		defer KeyPin_deinit(&waiting)
		clear(&waiting.awaited)
		KeyPin_awaitLists(&waiting, bob.first.key, {testListName(three)})
		assert(len(waiting.awaited) == 1, "expected a list awaited")
		has := KeyPin_init(2, TestDeviceAccount_key(bob))
		defer KeyPin_deinit(&has)
		KeyPin_takeKeys(&has, serverKey, nil, {three}, false)
		KeyPin_catchUp(&waiting, has)
		assert(len(waiting.awaited) == 0, "expected the wait over")
	}
}
