package common

import crypto_hash "core:crypto/hash"
import "core:fmt"
import "core:strings"
import "core:testing"

// Vectors from dev/tools/e2ee-vectors.py (device_signature_vectors, key_aad_v2_vectors).
@(private = "file")
KAT_DEVICE_SIGNATURE_0 ::
	"d157f48096662b3462d88f2257b330729d473e4b57d601301d97582ed65419f0aca63be6a23f8c74" +
	"3166cafe076428ce3c443e2206ac9240f6d3674aa9bdf709"
@(private = "file")
KAT_DEVICE_SIGNATURE_1 ::
	"26c37b25dfeb57243c20a51c08023ea92505a0dd5c42cae5777a0899efcdc9b497658fcf9dee6a9b" +
	"b253276c6fcbdd3d203b1df4fdf8a87d56750610a7593f00"
@(private = "file")
KAT_DEVICE_SIGNATURE_4 ::
	"e1ae75febf08bee2afe65a32ceb949a813a3c88a87c9c70e5512cc4ac9a39f2df0bfce9483353437" +
	"e03f129313b9fe51da44dad54c9363c68ba8931b7f802a0e"
@(private = "file")
KAT_DEVICE_BUNDLE ::
	"bfc4c34537e41bad266642e0ca94b4639a77caab8acbd0a384a981fcd83eaa518c476dbbf93bcb60" +
	"15bde02d356ef74e1e097183662822e21bc2308b6d34d10d"
@(private = "file")
KAT_DEVICE_KEY_DIGEST :: "18057bc35b2bc0bf2cb631cae12921ef312820e9dcd9a46ccde7fc163abdf665"
@(private = "file")
KAT_ROOM_KEY_V2_AAD ::
	"686179636861742d726f6f6d2d6b65792d7632bbf324b19315c060c0eeda3cfd001a3c80d529e2df" +
	"b89fadc5156a993b996cc62a00000000000000030000000000000007000000000000009896c8d696" +
	"0bef7816ab5b42c5bc9427676a620dae47e56cfbbc21f2756f54b3a12ecc3797f655c018990d1e68" +
	"5cbe90d3be9547333ed2c9a39590d000166b65da46dcb3bb49f0105e19d2bed4025096"
@(private = "file")
KAT_ROOM_KEY_FORWARD_V2_AAD ::
	"686179636861742d726f6f6d2d6b65792d666f72776172642d7632bbf324b19315c060c0eeda3cfd" +
	"001a3c80d529e2dfb89fadc5156a993b996cc62a0000000000000003000000000000000700000000" +
	"0000009896c8d6960bef7816ab5b42c5bc942709000000000000000b00000000000000676a620dae" +
	"47e56cfbbc21f2756f54b3a12ecc3797f655c018990d1e685cbe90d3be9547333ed2c9a39590d000" +
	"166b65da46dcb3bb49f0105e19d2bed4025096"
@(private = "file")
KAT_VOICE_KEY_V2_AAD ::
	"686179636861742d766f6963652d6b65792d7632bbf324b19315c060c0eeda3cfd001a3c80d529e2" +
	"dfb89fadc5156a993b996cc62a00000000000000030000000000000007000000000000004788cfd8" +
	"08d5097c9ec6b98729af9885070000000071166900000000676a620dae47e56cfbbc21f2756f54b3" +
	"a12ecc3797f655c018990d1e685cbe90"

// alice's list of the vectors: her account key, a phone and a removed laptop.
@(private = "file")
aliceList :: proc() -> []u8 {
	created := DEVICE_TEST_CREATED_AT
	day := DEVICE_TEST_DAY
	return deviceTestList(
		deviceTestKey("alice"),
		created + 3 * day,
		{deviceTestKey("alice").device, created, 0},
		{deviceTestKey("alice-phone").device, created + day, 0},
		{deviceTestKey("alice-laptop").device, created + 2 * day, created + 3 * day},
	)
}

// The bytes that alice signs today for the room message of KAT_ROOM_PLAIN_SIGNATURE.
@(private = "file")
roomMessageBody :: proc() -> []u8 {
	serverKey := deviceTestKey("server").public
	messageID := deviceTestLabel("haychat-e2ee-test-room-plain-client-message-id")
	body := make([]u8, 128, context.temp_allocator)
	writer := e2eeWriter(body)
	e2eeWriteString(&writer, "haychat-room-plain-v1")
	e2eeWriteBytes(&writer, serverKey[:])
	e2eeWriteInt(&writer, DEVICE_TEST_ROOM_ID)
	e2eeWriteInt(&writer, DEVICE_TEST_ALICE_ID)
	e2eeWriteBytes(&writer, messageID[:16])
	e2eeWriteString(&writer, "room hello")
	return body[:writer.offset]
}

// The same pattern as test_kem_public_key in the script: valid by its encoding, not a real key.
@(private)
testKEMPublicKey :: proc() -> KEMPublicKeyBytes {
	key: KEMPublicKeyBytes
	for index in 0 ..< 1152 {
		key[index] = u8(index % 13)
	}
	rho := deviceTestLabel("haychat-e2ee-test-kem-rho")
	copy(key[1152:], rho[:])
	return key
}

@(private)
testEncryptionPublicKey :: proc(name: string) -> EncryptionPublicKeyBytes {
	label := fmt.tprintf("haychat-e2ee-test-%s-encryption", name)
	private := EncryptionPrivateKeyBytes(deviceTestLabel(label))
	return encryptionKeyPairFromPrivateKey(private).publicKey
}

@(test)
testDeviceSignatureVectors :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	body := roomMessageBody()
	list := aliceList()

	// Without a list, by the account key.
	signed, ok := signWithDevice(alice.private, alice.public, {}, body)
	assert(ok, "expected the account key to sign without a list")
	deviceTestExpectHex("0 lists", signed.signature[:], KAT_DEVICE_SIGNATURE_0)
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	result, device := verifyDeviceSignature(&known, signed.tag, nil, signed.signature, body)
	assert(result == .Valid && device.deviceKey == alice.device, "expected the account key")

	// With one list, by the phone. The body in several parts gives the same bytes.
	names := deviceTestNames(list)
	first, second, third := body[:21], body[21:50], body[50:]
	signed, ok = signWithDevice(phone.private, alice.public, names, first, second, third)
	assert(ok, "expected the phone to sign")
	assert(signed.tag == deviceTag(phone.device) && signed.lists == names, "expected its fields")
	deviceTestExpectHex("1 list", signed.signature[:], KAT_DEVICE_SIGNATURE_1)
	deviceTestLearn(&known, list)
	one := names.names[:1]
	result, device = verifyDeviceSignature(&known, signed.tag, one, signed.signature, body)
	assert(result == .Valid && device.deviceKey == phone.device, "expected the phone")

	// With four.
	four := DeviceListNames{count = 4}
	for &name, index in four.names {
		label := deviceTestLabel(fmt.tprintf("haychat-e2ee-test-device-list-%d", index))
		copy(name[:], label[:])
	}
	for index in 1 ..< 4 {
		for at := index; at > 0 && deviceListNameIsBefore(four.names[at], four.names[at - 1]); {
			four.names[at - 1], four.names[at] = four.names[at], four.names[at - 1]
			at -= 1
		}
	}
	signed, ok = signWithDevice(phone.private, alice.public, four, body)
	assert(ok, "expected the phone to sign with four lists")
	deviceTestExpectHex("4 lists", signed.signature[:], KAT_DEVICE_SIGNATURE_4)

	// A device's signature is none of today's, and the other way round, also with the same key.
	signed, _ = signWithDevice(alice.private, alice.public, {}, body)
	assert(!verifySignature(alice.public, body, signed.signature), "expected no old signature")
	old, _ := signBytes(alice.private, body)
	result, _ = verifyDeviceSignature(&known, deviceTag(alice.device), nil, old, body)
	assert(result == .BadSignature, "expected an old signature to be none of a device")
}

@(test)
testDeviceSignatureChangedBytes :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	body := roomMessageBody()
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	list := aliceList()
	deviceTestLearn(&known, list)
	names := deviceTestNames(list)
	signed, ok := signWithDevice(phone.private, alice.public, names, body)
	assert(ok, "expected the phone to sign")

	// Tag, names, signature and body, one byte each.
	total := DEVICE_TAG_SIZE + DEVICE_LIST_NAME_SIZE + AUTH_SIGNATURE_SIZE + len(body)
	for index in 0 ..< total {
		changed := signed
		at := index
		flip := u8(1) << uint(index % 8)
		expected := DeviceSignatureResult.BadSignature
		if at < DEVICE_TAG_SIZE {
			changed.tag[at] ~= flip
			expected = .UnknownDevice
		} else if at -= DEVICE_TAG_SIZE; at < DEVICE_LIST_NAME_SIZE {
			changed.lists.names[0][at] ~= flip
		} else if at -= DEVICE_LIST_NAME_SIZE; at < AUTH_SIGNATURE_SIZE {
			changed.signature[at] ~= flip
		} else {
			body[at - AUTH_SIGNATURE_SIZE] ~= flip
		}
		result, _ := verifyDeviceSignature(
			&known,
			changed.tag,
			changed.lists.names[:1],
			changed.signature,
			body,
		)
		if at >= AUTH_SIGNATURE_SIZE {
			body[at - AUTH_SIGNATURE_SIZE] ~= flip
		}
		assert(result == expected, fmt.tprintf("byte %d changed: %v", index, result))
	}
	// A name more or less, the account key's tag, another account.
	result, _ := verifyDeviceSignature(&known, signed.tag, nil, signed.signature, body)
	assert(result == .NoListAllowed, fmt.tprintf("expected no list not to do, got %v", result))
	two := []DeviceListName{{}, names.names[0]}
	result, _ = verifyDeviceSignature(&known, signed.tag, two, signed.signature, body)
	assert(result == .BadSignature, "expected a further name to be noticed")
	tag := deviceTag(alice.device)
	result, _ = verifyDeviceSignature(&known, tag, names.names[:1], signed.signature, body)
	assert(result == .BadSignature, "expected another device not to have signed it")
	bob := deviceTestKey("bob")
	assert(
		!verifyWithDeviceKey(phone.device, bob.public, names.names[:1], signed.signature, body),
		"expected the account to be signed too",
	)
	assert(
		verifyWithDeviceKey(phone.device, alice.public, names.names[:1], signed.signature, body),
		"expected the signature itself to be valid",
	)
}

// Every result, and which of several comes first.
@(test)
testDeviceSignatureResults :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	laptop, thief := deviceTestKey("alice-laptop"), deviceTestKey("bob")
	body := roomMessageBody()
	own := DeviceEntry{alice.device, 100, 0}
	start := deviceTestList(alice, 200, own, {phone.device, 200, 0}, {laptop.device, 200, 0})
	noLaptop := deviceTestList(
		alice,
		300,
		own,
		{phone.device, 200, 0},
		{laptop.device, 200, 300},
	)
	locked := deviceTestList(
		alice,
		400,
		{alice.device, 100, 400},
		{phone.device, 200, 0},
		{laptop.device, 200, 300},
	)

	seen: bit_set[DeviceSignatureResult]
	check :: proc(
		seen: ^bit_set[DeviceSignatureResult],
		what: string,
		known: ^KnownDeviceLists,
		signer: DeviceTestKey,
		names: DeviceListNames,
		expected: DeviceSignatureResult,
		spoil := false,
	) {
		names := names
		body := roomMessageBody()
		buffer: [DEVICE_SIGNED_BYTES_MAX]u8
		// Signed without signWithDevice, which would refuse some of these.
		writer := e2eeWriter(buffer[:])
		e2eeWriteString(&writer, "haychat-device-sig-v1")
		e2eeWriteBytes(&writer, known.accountKey[:])
		e2eeWriteU8(&writer, u8(names.count))
		for &name in names.names[:names.count] {
			e2eeWriteBytes(&writer, name[:])
		}
		e2eeWriteBytes(&writer, body)
		signature, _ := signBytes(signer.private, buffer[:writer.offset])
		if spoil {
			signature[0] ~= 1
		}
		tag := deviceTag(signer.device)
		result, device := verifyDeviceSignature(
			known,
			tag,
			names.names[:names.count],
			signature,
			body,
		)
		assert(result == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, result))
		assert(
			(result < .BadSignature) == (device == {}) &&
			(device == {} || device.deviceKey == signer.device),
			fmt.tprintf("%s: expected the device from BadSignature on", what),
		)
		seen^ += {result}
	}

	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	one, two := deviceTestNames(start), deviceTestNames(start, noLaptop)
	check(&seen, "account key, no list anywhere", &known, alice, {}, .Valid)
	check(&seen, "a bad signature, no list", &known, alice, {}, .BadSignature, true)
	check(&seen, "another key without a list", &known, phone, {}, .NoListAllowed)
	check(&seen, "a device on a list the reader lacks", &known, phone, one, .UnknownDevice)
	check(&seen, "account key, a list the reader lacks", &known, alice, one, .WaitingForLists)
	check(&seen, "the same with a bad signature", &known, alice, one, .BadSignature, true)

	deviceTestLearn(&known, start)
	check(&seen, "a known device", &known, phone, one, .Valid)
	check(&seen, "the laptop before its removal", &known, laptop, one, .Valid)
	check(&seen, "one of two lists is missing", &known, phone, two, .WaitingForLists)
	check(&seen, "a stranger", &known, thief, one, .UnknownDevice)
	check(&seen, "a stranger without a list", &known, thief, {}, .NoListAllowed)
	check(&seen, "a device that names no list", &known, phone, {}, .NoListAllowed)
	check(&seen, "the account key, no list named", &known, alice, {}, .Valid)

	// A removal is final: a list that is missing, or that whoever has the laptop made up, changes
	// nothing, and nobody waits for it.
	madeUp := DeviceListNames{count = 2}
	madeUp.names[1] = {0 = 0xff}
	check(&seen, "the phone names made-up lists", &known, phone, madeUp, .WaitingForLists)
	check(&seen, "the laptop does, before its removal", &known, laptop, madeUp, .WaitingForLists)
	deviceTestLearn(&known, noLaptop)
	check(&seen, "the laptop with its old list", &known, laptop, one, .RemovedDevice)
	check(&seen, "the same with a bad signature", &known, laptop, one, .BadSignature, true)
	ahead := deviceTestNames(start, locked)
	check(&seen, "removed and a list missing", &known, laptop, ahead, .RemovedDevice)
	check(&seen, "removed and lists that do not exist", &known, laptop, madeUp, .RemovedDevice)
	check(&seen, "the phone with an old list", &known, phone, one, .Valid)

	deviceTestLearn(&known, locked)
	// The account key's own entry is another matter: everything from before the lock has it.
	check(&seen, "a locked account key without a list", &known, alice, {}, .AccountKeyRemoved)
	check(&seen, "a locked account key with one", &known, alice, one, .AccountKeyRemoved)
	check(&seen, "a locked account key, a made-up one", &known, alice, madeUp, .AccountKeyRemoved)
	check(&seen, "the same with a bad signature", &known, alice, {}, .BadSignature, true)

	// Names that are out of order, repeated or too many are refused before anything else.
	bad := two
	bad.names[0], bad.names[1] = bad.names[1], bad.names[0]
	check(&seen, "names out of order", &known, phone, bad, .BadFormat)
	bad.names[0] = bad.names[1]
	check(&seen, "a name twice", &known, thief, bad, .BadFormat, true)
	five: [5]DeviceListName
	for &name, index in five {
		name[0] = u8(index)
	}
	assert(deviceListNamesAreValid(five[:4]) && !deviceListNamesAreValid(five[:]), "at most four")
	result, _ := verifyDeviceSignature(&known, deviceTag(phone.device), five[:], {}, body)
	assert(result == .BadFormat, "expected five names to be refused")

	for candidate in DeviceSignatureResult {
		assert(candidate in seen, fmt.tprintf("expected a case for %v", candidate))
	}
	assert(DeviceSignatureResult{} != .Valid, "expected a forgotten result not to be Valid")
}

// Without a list the account key signs, and no other device that has its tag. Such a pair takes
// much computing and the account key, so the devices are put there by hand.
@(test)
testDeviceSignatureWithoutAListIsTheAccountKeys :: proc(t: ^testing.T) {
	_ = t
	accountDevice := deviceTestHexKey(DEVICE_TEST_SAME_TAG_A)
	other := deviceTestHexKey(DEVICE_TEST_SAME_TAG_B)
	known := KnownDeviceLists_init(IdentityPublicKeyBytes(accountDevice))
	defer KnownDeviceLists_deinit(&known)
	tag := deviceTag(accountDevice)
	assert(tag == deviceTag(other), "expected one tag")
	body := roomMessageBody()
	// These are no keys that anybody could sign with, so the most to expect is BadSignature.
	expect :: proc(what: string, result, expected: DeviceSignatureResult) {
		assert(result == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, result))
	}
	result, _ := verifyDeviceSignature(&known, tag, nil, {}, body)
	expect("no list known", result, .BadSignature)
	append(&known.devices, ..deviceTestSorted({accountDevice, 100, 0}, {other, 200, 0}))
	result, _ = verifyDeviceSignature(&known, tag, nil, {}, body)
	expect("the account key comes first", result, .BadSignature)
	clear(&known.devices)
	append(&known.devices, ..deviceTestSorted({accountDevice, 200, 0}, {other, 100, 0}))
	result, _ = verifyDeviceSignature(&known, tag, nil, {}, body)
	expect("the other device comes first", result, .NoListAllowed)
	names := [1]DeviceListName{}
	device: DeviceEntry
	result, device = verifyDeviceSignature(&known, tag, names[:], {}, body)
	expect("with a list", result, .BadSignature)
	assert(device.deviceKey == other, "expected the tag to mean the first of the two")
}

@(test)
testSignWithDeviceRefusals :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	body := roomMessageBody()
	ok: bool
	_, ok = signWithDevice(phone.private, alice.public, {}, body)
	assert(!ok, "expected a device not to sign without a list")
	for count in ([?]int{-1, 5}) {
		_, ok = signWithDevice(phone.private, alice.public, {count = count}, body)
		assert(!ok, fmt.tprintf("expected %d names to be refused", count))
	}
	_, ok = signWithDevice(phone.private, alice.public, {count = 2}, body)
	assert(!ok, "expected a name twice to be refused")
	names := deviceTestNames(aliceList())
	assert(DEVICE_SIGNATURE_PREFIX_MAX_BYTES == 118, "expected the layout")
	assert(DEVICE_SIGNED_BYTES_MAX == 118 + 32 + 256 + 12 * 1024, "expected the largest input")
	long := make([]u8, DEVICE_SIGNED_BYTES_MAX - 118 + 1, context.temp_allocator)
	_, ok = signWithDevice(phone.private, alice.public, names, long)
	assert(!ok, "expected too many bytes to be refused")
	signed: DeviceSignature
	signed, ok = signWithDevice(phone.private, alice.public, names, long[1:])
	assert(ok, "expected the most that is signed today to be signed")
	assert(
		verifyWithDeviceKey(
			phone.device,
			alice.public,
			names.names[:1],
			signed.signature,
			long[1:],
		),
		"expected it to verify",
	)
	assert(
		!verifyWithDeviceKey(phone.device, alice.public, names.names[:1], signed.signature, long),
		"expected too many bytes not to verify",
	)
}

@(test)
testDeviceKeyBundle :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	server := deviceTestKey("server")
	encryptionKey := testEncryptionPublicKey("alice")
	list := aliceList()
	names := deviceTestNames(list)
	kemKey := testKEMPublicKey()
	assert(DEVICE_KEY_BUNDLE_SIGNED_SIZE == 135, "expected the layout")
	bundle, err := signDeviceKeyBundle(
		phone.private,
		alice.public,
		names,
		server.public,
		encryptionKey,
		kemKey,
		DEVICE_TEST_CREATED_AT,
	)
	assert(err == .None, fmt.tprintf("expected the bundle to be signed, got %v", err))
	deviceTestExpectHex("bundle", bundle.signed.signature[:], KAT_DEVICE_BUNDLE)

	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	result, device, checkErr := checkDeviceKeyBundle(&bundle, server.public, &known)
	assert(result == .UnknownDevice && checkErr == .None, "expected the list to be missing first")
	deviceTestLearn(&known, list)
	result, device, checkErr = checkDeviceKeyBundle(&bundle, server.public, &known)
	assert(result == .Valid && checkErr == .None, fmt.tprintf("expected Valid, got %v", result))
	assert(device.deviceKey == phone.device, "expected the phone")

	// Every field is signed.
	expect :: proc(
		what: string,
		bundle: DeviceKeyBundle,
		serverKey: IdentityPublicKeyBytes,
		known: ^KnownDeviceLists,
		expected: EncryptionKeyBundleError,
	) {
		bundle := bundle
		result, _, err := checkDeviceKeyBundle(&bundle, serverKey, known)
		assert(err == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, err))
		assert(result != .Valid, fmt.tprintf("%s: expected no Valid", what))
	}
	expect("another server", bundle, alice.public, &known, .BadSignature)
	changed := bundle
	changed.encryptionPublicKey = testEncryptionPublicKey("bob")
	expect("another X25519 key", changed, server.public, &known, .BadSignature)
	changed = bundle
	changed.kemPublicKey[0] ~= 1
	expect("another ML-KEM key", changed, server.public, &known, .BadSignature)
	changed = bundle
	changed.createdAt += 1
	expect("another time", changed, server.public, &known, .BadSignature)
	changed = bundle
	changed.signed.lists = {}
	expect("no list", changed, server.public, &known, .BadSignature)
	for count in ([?]int{-1, 5}) {
		changed.signed.lists.count = count
		expect("a wrong count", changed, server.public, &known, .BadSignature)
	}
	// Bad keys, however well signed.
	changed = bundle
	changed.encryptionPublicKey = {}
	expect("a zero X25519 key", changed, server.public, &known, .BadEncryptionKey)
	changed = bundle
	changed.kemAlgorithm = .None
	expect("no KEM algorithm", changed, server.public, &known, .UnsupportedKEMAlgorithm)
	changed = bundle
	changed.kemPublicKey[0], changed.kemPublicKey[1] = 0xff, 0xff
	expect("a bad ML-KEM key", changed, server.public, &known, .BadKEMPublicKey)

	// The signer checks the same.
	_, err = signDeviceKeyBundle(phone.private, alice.public, names, server.public, {}, kemKey, 1)
	assert(err == .BadEncryptionKey, "expected a zero X25519 key to be refused")
	_, err = signDeviceKeyBundle(
		phone.private,
		alice.public,
		names,
		server.public,
		encryptionKey,
		changed.kemPublicKey,
		1,
	)
	assert(err == .BadKEMPublicKey, "expected a bad ML-KEM key to be refused")
	_, err = signDeviceKeyBundle(
		phone.private,
		alice.public,
		{},
		server.public,
		encryptionKey,
		kemKey,
		1,
	)
	assert(err == .SigningFailed, "expected a device without a list to be refused")

	// A changed byte at every position of what is signed.
	body := makeDeviceKeyBundleSignedBytes(
		server.public,
		encryptionKey,
		.MLKEM768,
		kemPublicKeyDigest(kemKey),
		DEVICE_TEST_CREATED_AT,
	)
	signature := bundle.signed.signature
	assert(
		verifyWithDeviceKey(phone.device, alice.public, names.names[:1], signature, body[:]),
		"expected the bytes that the bundle signs",
	)
	for index in 0 ..< len(body) {
		body[index] ~= 1 << uint(index % 8)
		valid := verifyWithDeviceKey(
			phone.device,
			alice.public,
			names.names[:1],
			signature,
			body[:],
		)
		body[index] ~= 1 << uint(index % 8)
		assert(!valid, fmt.tprintf("byte %d changed: expected no valid signature", index))
	}

	// After the phone is removed its bundle is worth nothing.
	created := DEVICE_TEST_CREATED_AT
	deviceTestLearn(
		&known,
		deviceTestList(
			alice,
			created + 9 * DEVICE_TEST_DAY,
			{alice.device, created, 0},
			{phone.device, created + DEVICE_TEST_DAY, created + 9 * DEVICE_TEST_DAY},
		),
	)
	result, _, checkErr = checkDeviceKeyBundle(&bundle, server.public, &known)
	assert(result == .RemovedDevice && checkErr == .None, "expected a removed device")
}

@(test)
testAccountKeyDigest :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	laptop := deviceTestKey("alice-laptop")
	kemDigest := kemPublicKeyDigest(testKEMPublicKey())
	digestOf :: proc(
		device: DevicePublicKeyBytes,
		name: string,
		kemDigest: KEMPublicKeyDigest,
		createdAt := DEVICE_TEST_CREATED_AT,
	) -> DeviceBundleDigest {
		return {
			deviceKey = device,
			digest = encryptionKeyBundleDigest(
				IdentityPublicKeyBytes(device),
				testEncryptionPublicKey(name),
				.MLKEM768,
				kemDigest,
				createdAt,
			),
		}
	}
	known := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&known)
	deviceTestLearn(&known, aliceList())
	devices := known.devices[:]
	own := digestOf(alice.device, "bob", kemDigest)
	phones := digestOf(phone.device, "alice", kemDigest)
	removed := digestOf(laptop.device, "carol", kemDigest)
	digest := accountKeyDigest(alice.public, devices, {own, phones})
	deviceTestExpectHex("digest", digest[:], KAT_DEVICE_KEY_DIGEST)

	// The order of the bundles and those of removed or unknown devices make no difference.
	others := []DeviceBundleDigest{removed, phones, digestOf(deviceTestFakeKey(1), "bob", {}), own}
	assert(accountKeyDigest(alice.public, devices, others) == digest, "expected the same digest")

	// Whatever a client has to fetch does.
	renewed := digestOf(phone.device, "alice", kemDigest, DEVICE_TEST_CREATED_AT + 1)
	different := [?]EncryptionKeyBundleDigest {
		accountKeyDigest(alice.public, devices, {own}),
		accountKeyDigest(alice.public, devices, {phones}),
		accountKeyDigest(alice.public, devices, {own, renewed}),
		accountKeyDigest(alice.public, devices[:2], {own, phones}),
		accountKeyDigest(phone.public, devices, {own, phones}),
		accountKeyDigest(alice.public, nil, {own}),
	}
	for other, index in different {
		assert(other != digest, fmt.tprintf("case %d: expected another digest", index))
		for earlier in different[:index] {
			assert(other != earlier, "expected every case to have a digest of its own")
		}
	}

	// Two sides that know the same devices from different lists agree.
	created, day := DEVICE_TEST_CREATED_AT, DEVICE_TEST_DAY
	other := KnownDeviceLists_init(alice.public)
	defer KnownDeviceLists_deinit(&other)
	deviceTestLearn(
		&other,
		deviceTestList(
			alice,
			created + 5 * day,
			{alice.device, created, 0},
			{laptop.device, created + 2 * day, created + 3 * day},
		),
		deviceTestList(
			alice,
			created + 6 * day,
			{alice.device, created, 0},
			{phone.device, created + day, 0},
		),
	)
	assert(
		accountKeyDigest(alice.public, other.devices[:], {own, phones}) == digest,
		"expected the same digest from other lists",
	)

	// The largest: 64 devices, five with a bundle. Written again from the layout.
	full: [DEVICES_EVER_MAX]DeviceEntry
	for &entry, index in full {
		entry = {deviceTestFakeKey(index), 100 + u64(index), 0}
	}
	deviceTestSort(full[:])
	bundles: [DEVICES_EVER_MAX]DeviceBundleDigest
	for &bundle, index in bundles {
		bundle = {full[index].deviceKey, EncryptionKeyBundleDigest(deviceTestLabel("x"))}
		bundle.digest[0] = u8(index)
	}
	input: [26 + 32 + 2 + 64 * 48 + 1 + 5 * 32]u8
	accountKey := alice.public
	writer := e2eeWriter(input[:])
	e2eeWriteString(&writer, "haychat-e2ee-key-digest-v2")
	e2eeWriteBytes(&writer, accountKey[:])
	e2eeWriteU16(&writer, 64)
	for entry in full {
		writeDeviceEntry(&writer, entry)
	}
	e2eeWriteU8(&writer, 5)
	for &bundle, index in bundles {
		if full[index].addedAt < 105 {
			e2eeWriteBytes(&writer, bundle.digest[:])
		}
	}
	assert(writer.offset == 3293, "expected the largest input")
	expected: EncryptionKeyBundleDigest
	crypto_hash.hash_bytes_to_buffer(.SHA256, input[:], expected[:])
	assert(accountKeyDigest(alice.public, full[:], bundles[:]) == expected, "expected the layout")
}

@(test)
testKeyEnvelopeV2AADs :: proc(t: ^testing.T) {
	_ = t
	server := deviceTestKey("server").public
	logHash := RoomLogHash(deviceTestLabel("haychat-e2ee-test-log-hash"))
	chainLabel := deviceTestLabel("haychat-e2ee-test-chain-id")
	sessionLabel := deviceTestLabel("haychat-e2ee-test-voice-session")
	roomKey := RoomKeyAADFields {
		serverIdentityPublicKey = server,
		roomID                  = DEVICE_TEST_ROOM_ID,
		epoch                   = 3,
		senderUserID            = DEVICE_TEST_ALICE_ID,
	}
	copy(roomKey.chainID[:], chainLabel[:])
	forward := RoomKeyForwardAADFields {
		serverIdentityPublicKey = server,
		roomID                  = DEVICE_TEST_ROOM_ID,
		epoch                   = 3,
		senderUserID            = DEVICE_TEST_ALICE_ID,
		chainID                 = roomKey.chainID,
		forwarderUserID         = DEVICE_TEST_BOB_ID,
		recipientUserID         = DEVICE_TEST_CAROL_ID,
	}
	voice := VoiceKeyAADFields {
		serverIdentityPublicKey = server,
		roomID                  = DEVICE_TEST_ROOM_ID,
		epoch                   = 3,
		senderUserID            = DEVICE_TEST_ALICE_ID,
		generation              = 7,
		createdAtUnix           = i64(DEVICE_TEST_CREATED_AT),
	}
	copy(voice.voiceSessionID[:], sessionLabel[:])
	assert(ROOM_KEY_V2_AAD_SIZE == 155, "room key AAD")
	assert(ROOM_KEY_FORWARD_V2_AAD_SIZE == 179, "forward AAD")
	assert(VOICE_KEY_V2_AAD_SIZE == 136, "voice key AAD")

	// Without a log entry the envelope is one from before protocol 55.
	buffer: E2EEAADBuffer
	olderRoom, olderForward := makeRoomKeyAAD(roomKey), makeRoomKeyForwardAAD(forward)
	olderVoice := makeVoiceKeyAAD(voice)
	same := bytesCompare(writeRoomKeyAAD(roomKey, &buffer), olderRoom[:]) == 0
	same &&= bytesCompare(writeRoomKeyForwardAAD(forward, &buffer), olderForward[:]) == 0
	same &&= bytesCompare(writeVoiceKeyAAD(voice, &buffer), olderVoice[:]) == 0
	assert(same, "expected the older labels")

	roomKey.binding = {logHash, deviceTestKey("alice-phone").device}
	forward.binding = roomKey.binding
	voice.logHash = logHash
	deviceTestExpectHex("room key", writeRoomKeyAAD(roomKey, &buffer), KAT_ROOM_KEY_V2_AAD)
	deviceTestExpectHex(
		"forward",
		writeRoomKeyForwardAAD(forward, &buffer),
		KAT_ROOM_KEY_FORWARD_V2_AAD,
	)
	deviceTestExpectHex("voice key", writeVoiceKeyAAD(voice, &buffer), KAT_VOICE_KEY_V2_AAD)
	for change in 0 ..< 2 {
		otherRoom, otherForward, otherVoice := roomKey, forward, voice
		if change == 0 {
			otherRoom.logHash[31] ~= 1
			otherForward.logHash[31] ~= 1
			otherVoice.logHash[31] ~= 1
			differs := makeVoiceKeyV2AAD(otherVoice) != makeVoiceKeyV2AAD(voice)
			assert(differs, "expected the hash to count")
		} else {
			otherRoom.chainDeviceKey[31] ~= 1
			otherForward.chainDeviceKey[31] ~= 1
		}
		differs := makeRoomKeyV2AAD(otherRoom) != makeRoomKeyV2AAD(roomKey)
		differs &&= makeRoomKeyForwardV2AAD(otherForward) != makeRoomKeyForwardV2AAD(forward)
		assert(differs, "expected the hash and the chain's device to count")
	}
}

// No label is the beginning of another, so no signed or hashed input can be read as one of
// another kind.
@(test)
testDeviceLabels :: proc(t: ^testing.T) {
	_ = t
	labels := [?]string {
		// New.
		DEVICE_LIST_DOMAIN,
		DEVICE_LIST_HASH_DOMAIN,
		DEVICE_SIGNATURE_DOMAIN,
		ENCRYPTION_KEY_BUNDLE_V3_DOMAIN,
		ENCRYPTION_KEY_DIGEST_V2_DOMAIN,
		ROOM_KEY_V2_AAD_DOMAIN,
		ROOM_KEY_FORWARD_V2_AAD_DOMAIN,
		VOICE_KEY_V2_AAD_DOMAIN,
		ROOM_LOG_DEVICE_SIGNATURE_DOMAIN,
		OWN_DEVICE_AAD_DOMAIN,
		// Those that are private to e2ee.odin or message_edits.odin, or older.
		"haychat-e2ee-encryption-key-v1",
		"haychat-e2ee-encryption-key-v2",
		"haychat-e2ee-key-digest-v1",
		"haychat-e2ee-envelope-v1",
		"haychat-e2ee-envelope-v2",
		"haychat-e2ee-wrap-v1",
		"haychat-e2ee-wrap-v2",
		"haychat-dm-v1",
		"haychat-dm-plain-v1",
		"haychat-dm-plain-v2",
		"haychat-dm-plain-v3",
		"haychat-dm-edit-v1",
		"haychat-dm-delete-v1",
		"haychat-room-v1",
		"haychat-room-plain-v1",
		"haychat-room-plain-v2",
		"haychat-room-plain-v3",
		"haychat-room-edit-v1",
		"haychat-room-delete-v1",
		"haychat-room-key-v1",
		"haychat-room-key-forward-v1",
		"haychat-room-message-v1",
		"haychat-room-log-v1",
		"haychat-voice-key-v1",
	}
	for label, index in labels {
		for other, otherIndex in labels {
			assert(
				index == otherIndex || !strings.has_prefix(other, label),
				fmt.tprintf("%s begins like %s", other, label),
			)
		}
	}
}
