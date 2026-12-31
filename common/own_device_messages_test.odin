package common

import "core:fmt"
import "core:testing"

// Messages between the devices of one account (#86 package MD6): own_device_messages.odin.

// dev/tools/e2ee-vectors.py, own_device_vector.
@(private = "file")
KAT_OWN_DEVICE_AAD ::
	"686179636861742d6f776e2d6465766963652d7631bbf324b19315c060c0eeda3cfd001a3c80d529" +
	"e2dfb89fadc5156a993b996cc65b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f" +
	"4152719245d3be9547333ed2c9a39590d000166b65da46dcb3bb49f0105e19d2bed4025096"
@(private = "file")
KAT_OWN_DEVICE_PLAINTEXT ::
	"010568a97f9a010000010b0088776655443322110200010208000468a97f9a01000003380105bbf3" +
	"24b19315c060c0eeda3cfd001a3c80d529e2dfb89fadc5156a993b996cc609000000000000008239" +
	"ea235e73ae3ce85bcdc1916819cfe43516e89d9d2d4f2afb64f4350fb5f3017f121db6e189d07ba1" +
	"15bbbd208ceae5d2cc9ccf9ac98eecde97b87efa42ca7c01cb00018239ea235e73ae3ce85bcdc191" +
	"6819cfe43516e89d9d2d4f2afb64f4350fb5f380c2176900000000020071cc16fa643f2626db252e" +
	"40c780afda5dfa036c6ed6fc2233e2bafc568301dd80c217690000000000000000000000008239ea" +
	"235e73ae3ce85bcdc1916819cfe43516e89d9d2d4f2afb64f4350fb5f30071166900000000000000" +
	"0000000000642896951a4d74e7451e29b16a3f81f210bc790547647eddc609f61d114611bcdc6900" +
	"087c62ccbd5fa561af4831c1ade56bacc35699dcfdaa7b1e4883c61002045000bbf324b19315c060" +
	"c0eeda3cfd001a3c80d529e2dfb89fadc5156a993b996cc62a000000000000000300000000000000" +
	"676a620dae47e56cfbbc21f2756f54b3a12ecc3797f655c018990d1e685cbe90052e005b371a06b0" +
	"c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f41527192450068a97f9a0100004bc3bc6368" +
	"65c80700746f20636f6d65"
@(private = "file")
KAT_OWN_DEVICE_ENVELOPE_HASH ::
	"f7e80076d8ea80f55a7a0f96251c193e55c3747d47f85b165558c1aa19d3e737"

// Everything a reader makes of a plaintext, so that no change of a byte can go unnoticed by the
// typed decoders: how many items, and how many of them say something valid.
@(private = "file")
OwnTestRead :: struct {
	items: int,
	valid: int,
	lists: int,
}

@(private = "file")
ownTestRead :: proc(plaintext: []u8) -> (read: OwnTestRead, err: E2EEError) {
	items := readOwnItems(plaintext) or_return
	for item in OwnItems_next(&items) {
		read.items += 1
		ok: bool
		switch item.kind {
		case .SetPart:
			_, ok = decodeOwnSetPart(item.content)
		case .SendEverything:
			_, ok = decodeOwnSendEverything(item.content)
		case .Contact:
			contact: OwnContact
			contact, ok = decodeOwnContact(item.content)
			for _ in OwnContact_nextList(&contact) {
				read.lists += 1
			}
		case .RoomHead:
			_, ok = decodeOwnRoomHead(item.content)
		case .DeviceName:
			_, ok = decodeOwnDeviceName(item.content)
		case .RemovedDeviceAnswers:
			_, ok = decodeLostAnswers(item.content)
		case .LockedAccountKey:
		}
		read.valid += ok ? 1 : 0
	}
	return read, .None
}

@(private = "file")
ownTestFields :: proc() -> OwnDeviceAADFields {
	return OwnDeviceAADFields {
		serverIdentityPublicKey = deviceTestKey("server").public,
		accountKey = deviceTestKey("alice").public,
		deviceKey = deviceTestKey("alice-phone").device,
	}
}

// The list that names alice's phone as one of her devices, as the vectors have it.
@(private = "file")
ownTestLists :: proc() -> DeviceListNames {
	return deviceTestNames(
		deviceTestList(
			deviceTestKey("alice"),
			DEVICE_TEST_CREATED_AT + 3 * DEVICE_TEST_DAY,
			{deviceTestKey("alice").device, DEVICE_TEST_CREATED_AT, 0},
			{
				deviceTestKey("alice-phone").device,
				DEVICE_TEST_CREATED_AT + DEVICE_TEST_DAY,
				0,
			},
			{
				deviceTestKey("alice-laptop").device,
				DEVICE_TEST_CREATED_AT + 2 * DEVICE_TEST_DAY,
				DEVICE_TEST_CREATED_AT + 3 * DEVICE_TEST_DAY,
			},
		),
	)
}

@(private = "file")
ownTestSigningKey :: proc() -> MessageSigningKey {
	return {deviceTestKey("alice-phone").private, deviceTestKey("alice").public, ownTestLists()}
}

@(private = "file")
ownTestSigner :: proc() -> VerifyingKey {
	return MessageSignerKey {
		deviceTestKey("alice-phone").device,
		deviceTestKey("alice").public,
		ownTestLists(),
	}
}

// The items of the vector, in its order.
@(private = "file")
ownTestPlaintext :: proc(buffer: []u8) -> []u8 {
	account, bob := deviceTestKey("alice"), deviceTestKey("bob")
	saidAt := DEVICE_TEST_CREATED_AT * 1000 + 5
	bobsList := deviceTestList(
		bob,
		DEVICE_TEST_CREATED_AT + DEVICE_TEST_DAY,
		{bob.device, DEVICE_TEST_CREATED_AT, 0},
		{deviceTestKey("bob-phone").device, DEVICE_TEST_CREATED_AT + DEVICE_TEST_DAY, 0},
	)
	contact := OwnContact {
		flags = {.Verified, .NotConfirmed},
		serverIdentityPublicKey = deviceTestKey("server").public,
		userID = DEVICE_TEST_BOB_ID,
		accountKey = bob.public,
		viaCount = 1,
	}
	contact.via[0] = deviceTestKey("alice-laptop").device
	head := OwnRoomHead {
		serverIdentityPublicKey = deviceTestKey("server").public,
		roomID = DEVICE_TEST_ROOM_ID,
		head = {3, RoomLogHash(deviceTestLabel("haychat-e2ee-test-log-hash"))},
	}
	named := OwnDeviceName{account.device, DEVICE_TEST_CREATED_AT * 1000, "Küche"}

	part, asked, contactBuffer, headBuffer, nameBuffer: [1024]u8
	contactContent, listed := encodeOwnContact(contact, {bobsList}, contactBuffer[:])
	assert(listed == 1, "expected bob's list in the item")
	writer := ownItemsWriter(buffer, saidAt)
	items := [?]OwnItem {
		{.SetPart, encodeOwnSetPart({0x1122334455667788, 2, true}, part[:])},
		{.SendEverything, encodeOwnSendEverything(DEVICE_TEST_CREATED_AT * 1000 + 4, asked[:])},
		{.Contact, contactContent},
		{.RoomHead, encodeOwnRoomHead(head, headBuffer[:])},
		{.DeviceName, encodeOwnDeviceName(named, nameBuffer[:])},
		{OwnItemKind(200), transmute([]u8)string("to come")},
	}
	for item in items {
		assert(OwnItemsWriter_add(&writer, item), "expected the item to fit")
	}
	return OwnItemsWriter_plaintext(writer)
}

// The layout and the whole envelope against dev/tools/e2ee-vectors.py, and what each of the two
// other devices reads in it.
@(test)
testOwnDeviceMessageVector :: proc(t: ^testing.T) {
	_ = t
	fields := ownTestFields()
	aad := makeOwnDeviceAAD(fields)
	deviceTestExpectHex("additional data", aad[:], KAT_OWN_DEVICE_AAD)
	plainBuffer: [OWN_DEVICE_PLAINTEXT_MAX_BYTES]u8
	plaintext := ownTestPlaintext(plainBuffer[:])
	deviceTestExpectHex("plaintext", plaintext, KAT_OWN_DEVICE_PLAINTEXT)

	randomness: EnvelopeV2Randomness
	defer EnvelopeV2Randomness_wipe(&randomness)
	randomness.messageKey = MessageKey(deviceTestLabel("haychat-e2ee-test-own-device-message-key"))
	randomness.ephemeralPrivateKey = EncryptionPrivateKeyBytes(
		deviceTestLabel("haychat-e2ee-test-own-device-ephemeral"),
	)
	nonce := deviceTestLabel("haychat-e2ee-test-own-device-nonce")
	copy(randomness.nonce[:], nonce[:])
	for index in 0 ..< 2 {
		randomness.kem[index] = KEMEncapsulationRandomness(
			deviceTestLabel(fmt.tprintf("haychat-e2ee-test-own-device-kem-%d", index)),
		)
	}
	recipients := []EnvelopeRecipient {
		testRecipient("alice", DEVICE_TEST_ALICE_ID),
		testRecipient("bob", DEVICE_TEST_ALICE_ID),
	}
	sealed: [SEALED_ENVELOPE_CORE_MAX_BYTES + 2 * ENVELOPE_V3_WRAP_SIZE]u8
	n, err := sealEnvelopeV3WithRandomness(
		.OwnDevice,
		aad[:],
		plaintext,
		recipients,
		ownTestSigningKey(),
		&randomness,
		sealed[:],
	)
	assert(err == .None, fmt.tprintf("expected the vector to seal, got %v", err))
	hash := hashBytes(sealed[:n])
	deviceTestExpectHex("envelope", hash[:], KAT_OWN_DEVICE_ENVELOPE_HASH)

	envelope, structureErr := checkEnvelopeV3Structure(sealed[:n])
	assert(structureErr == .None, "expected a whole envelope")
	assert(
		verifyOwnDeviceEnvelope(envelope, fields, ownTestSigner(), DEVICE_TEST_ALICE_ID) == .None,
		"expected the server's check to pass",
	)
	for name in ([?]string{"alice", "bob"}) {
		keys, kem := testEncryptionKeyPair(name), testKEMKey(name)
		keyID := encryptionKeyID(keys.publicKey, hashBytes(kem.publicKey[:]))
		for position in 0 ..< 2 {
			if envelopeV3WrapKeyID(envelopeV3Wrap(envelope.wraps, position)) != keyID {
				continue
			}
			own := directMessageWrapAt(envelope.wraps, position, context.temp_allocator)
			buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
			opened, openErr := openOwnDeviceMessage(
				envelope.core,
				fields,
				ownTestSigner(),
				DEVICE_TEST_ALICE_ID,
				keys,
				directMessageOwnWrap(own),
				&kem.decapsulation,
				buffer[:],
			)
			assert(openErr == .None, fmt.tprintf("expected %s to open it, got %v", name, openErr))
			assert(string(opened) == string(plaintext), "expected the items")
		}
	}
}

// What the vector's items say, and that a reader goes on behind one of a kind it does not know.
@(test)
testOwnDeviceItemsAreRead :: proc(t: ^testing.T) {
	_ = t
	plaintext := deviceTestHex(KAT_OWN_DEVICE_PLAINTEXT)
	items, err := readOwnItems(plaintext)
	assert(err == .None, fmt.tprintf("expected the items, got %v", err))
	assert(items.saidAt == DEVICE_TEST_CREATED_AT * 1000 + 5, "expected the time")

	item, _ := OwnItems_next(&items)
	part, partOK := decodeOwnSetPart(item.content)
	assert(partOK && part == {0x1122334455667788, 2, true}, "expected the last of three parts")
	item, _ = OwnItems_next(&items)
	askedAt, asked := decodeOwnSendEverything(item.content)
	assert(
		item.kind == .SendEverything && asked && askedAt == DEVICE_TEST_CREATED_AT * 1000 + 4,
		"expected the request",
	)

	item, _ = OwnItems_next(&items)
	contact, contactOK := decodeOwnContact(item.content)
	assert(contactOK && item.kind == .Contact, "expected bob")
	assert(contact.flags == {.Verified, .NotConfirmed}, "expected the flags")
	assert(contact.userID == DEVICE_TEST_BOB_ID, "expected bob's user ID")
	assert(contact.accountKey == deviceTestKey("bob").public, "expected bob's account key")
	assert(
		contact.viaCount == 1 && contact.via[0] == deviceTestKey("alice-laptop").device,
		"expected the laptop's word",
	)
	list, listOK := OwnContact_nextList(&contact)
	known := KnownDeviceLists_init(deviceTestKey("bob").public)
	defer KnownDeviceLists_deinit(&known)
	assert(listOK, "expected bob's list")
	deviceTestLearn(&known, list)
	_, listOK = OwnContact_nextList(&contact)
	assert(!listOK && len(known.devices) == 2, "expected one list with two devices")

	item, _ = OwnItems_next(&items)
	room, roomOK := decodeOwnRoomHead(item.content)
	assert(roomOK && room.roomID == DEVICE_TEST_ROOM_ID && room.head.version == 3, "the head")
	item, _ = OwnItems_next(&items)
	named, namedOK := decodeOwnDeviceName(item.content)
	assert(namedOK && named.name == "Küche", "expected the name")
	assert(named.namedAt == DEVICE_TEST_CREATED_AT * 1000, "expected when it was named")
	item, _ = OwnItems_next(&items)
	assert(u8(item.kind) == 200 && string(item.content) == "to come", "expected the later kind")
	_, more := OwnItems_next(&items)
	assert(!more, "expected no more")
}

// A plaintext that ends anywhere else says nothing at all, except where an item ends.
@(test)
testOwnDeviceItemsWithAPartCutOff :: proc(t: ^testing.T) {
	_ = t
	plaintext := deviceTestHex(KAT_OWN_DEVICE_PLAINTEXT)
	ends: [dynamic]int
	defer delete(ends)
	items, _ := readOwnItems(plaintext)
	for _ in OwnItems_next(&items) {
		append(&ends, len(plaintext) - len(items.rest))
	}
	assert(len(ends) == 6 && ends[5] == len(plaintext), "expected six items")
	for length in 0 ..< len(plaintext) {
		read, err := ownTestRead(plaintext[:length])
		isEnd := false
		for end, index in ends {
			if end == length {
				isEnd = read.items == index + 1
			}
		}
		assert(
			(err == .None) == isEnd,
			fmt.tprintf("expected %d bytes to say nothing, got %v", length, read),
		)
	}
	longer: [OWN_DEVICE_PLAINTEXT_MAX_BYTES]u8
	n := copy(longer[:], plaintext)
	_, err := ownTestRead(longer[:n + 1])
	assert(err == .BadPlaintext, "expected a byte too many to be refused")
}

// Every byte changed: the readers stay inside the plaintext (the tests run with bounds checks), and
// a message whose items do not add up says nothing.
@(test)
testOwnDeviceItemsWithAChangedByte :: proc(t: ^testing.T) {
	_ = t
	original := deviceTestHex(KAT_OWN_DEVICE_PLAINTEXT)
	changed := make([]u8, len(original), context.temp_allocator)
	for at in 0 ..< len(original) {
		for value in ([?]u8{0, 1, 0x7f, 0x80, 0xff, original[at] ~ 1, original[at] ~ 0x80}) {
			copy(changed, original)
			changed[at] = value
			read, err := ownTestRead(changed)
			assert(
				err == .None || read == {},
				fmt.tprintf("expected nothing of a broken message, got %v", read),
			)
		}
	}
	random := DeviceTestRandom{59}
	for _ in 0 ..< 20_000 {
		_, _ = ownTestRead(deviceTestMutate(&random, original))
		free_all(context.temp_allocator)
		original = deviceTestHex(KAT_OWN_DEVICE_PLAINTEXT)
	}
}

// Values that no encoder writes are refused, and none is written.
@(test)
testOwnDeviceContentsHaveOneEncoding :: proc(t: ^testing.T) {
	_ = t
	buffer: [OWN_ITEM_MAX_BYTES]u8
	for part in ([?]OwnSetPart{{1, -1, false}, {1, 0x10000, true}}) {
		assert(encodeOwnSetPart(part, buffer[:]) == nil, fmt.tprintf("took %v", part))
	}
	raw: [OWN_SET_PART_SIZE]u8
	raw[OWN_SET_PART_SIZE - 1] = 2
	_, ok := decodeOwnSetPart(raw[:])
	assert(!ok, "expected only 0 and 1 to say whether it is the last part")

	server := deviceTestKey("server").public
	for head in ([?]RoomLogHead{{0, {0 = 1}}, {-1, {0 = 1}}, {1, {}}}) {
		assert(encodeOwnRoomHead({server, 1, head}, buffer[:]) == nil, fmt.tprintf("took %v", head))
	}
	device := deviceTestKey("alice").device
	long := "0123456789012345678901234567890123456789012345678901234567890123x"
	for name in ([?]string{"", long, "\xff"}) {
		assert(encodeOwnDeviceName({device, 1, name}, buffer[:]) == nil, "expected no such name")
	}
	assert(len(encodeOwnDeviceName({device, 1, long[:64]}, buffer[:])) == 104, "a name's length")

	contact := OwnContact{serverIdentityPublicKey = server, accountKey = server}
	content, _ := encodeOwnContact(contact, nil, buffer[:])
	assert(content == nil, "expected no contact without a user ID")
	contact.userID = 1
	contact.viaCount = OWN_CONTACT_VIA_MAX + 1
	content, _ = encodeOwnContact(contact, nil, buffer[:])
	assert(content == nil, "expected no contact with too many devices")
	contact.viaCount = 0
	content, _ = encodeOwnContact(contact, nil, buffer[:])
	assert(len(content) == OWN_CONTACT_FIXED_SIZE, "expected the shortest contact")
	content[0] = 8
	_, ok = decodeOwnContact(content)
	assert(!ok, "expected an unknown flag to be refused")
	content[0] = 0
	content[len(content) - 1] = 1
	_, ok = decodeOwnContact(content)
	assert(!ok, "expected a missing list to be noticed")
}

// A contact with more lists than fit is told in several items, and even the longest list with every
// device named fits into one.
@(test)
testOwnContactWithManyLists :: proc(t: ^testing.T) {
	_ = t
	bob := deviceTestKey("bob")
	entries: [DEVICES_EVER_MAX]DeviceEntry
	entries[0] = {bob.device, DEVICE_TEST_CREATED_AT, 0}
	for index in 1 ..< DEVICES_EVER_MAX {
		entries[index] = {
			deviceTestFakeKey(index),
			DEVICE_TEST_CREATED_AT,
			DEVICE_TEST_CREATED_AT + 1,
		}
	}
	list := deviceTestList(bob, DEVICE_TEST_CREATED_AT, ..entries[:])
	assert(len(list) == DEVICE_LIST_MAX_BYTES, "expected the longest list")
	contact := OwnContact {
		serverIdentityPublicKey = deviceTestKey("server").public,
		userID = DEVICE_TEST_BOB_ID,
		accountKey = bob.public,
		viaCount = OWN_CONTACT_VIA_MAX,
	}
	lists := [][]u8{list, list, list, list, list}
	plaintext: [OWN_DEVICE_PLAINTEXT_MAX_BYTES]u8
	buffer: [OWN_ITEM_MAX_BYTES]u8
	messages := 0
	for len(lists) > 0 {
		content, listed := encodeOwnContact(contact, lists, buffer[:])
		assert(listed > 0, "expected every item to have at least one list")
		read, ok := decodeOwnContact(content)
		assert(ok && read.listCount == listed && read.viaCount == 8, "expected the contact")
		writer := ownItemsWriter(plaintext[:], 1)
		assert(OwnItemsWriter_add(&writer, {.Contact, content}), "expected the item to fit")
		again := OwnItemsWriter_add(&writer, {.Contact, content})
		assert(again == (listed == 1), "expected a second one only next to a small one")
		lists = lists[listed:]
		messages += 1
	}
	assert(messages == 3, fmt.tprintf("expected two lists in each item, got %d", messages))
}

// What the server and a reader refuse of a sealed one.
@(test)
testOwnDeviceMessageRefusals :: proc(t: ^testing.T) {
	_ = t
	fields := ownTestFields()
	plainBuffer: [OWN_DEVICE_PLAINTEXT_MAX_BYTES]u8
	plaintext := ownTestPlaintext(plainBuffer[:])
	sealed: [SEALED_ENVELOPE_CORE_MAX_BYTES + 5 * ENVELOPE_V3_WRAP_SIZE]u8
	alice := testRecipient("alice", DEVICE_TEST_ALICE_ID)
	stranger := testRecipient("bob", DEVICE_TEST_BOB_ID)
	key := ownTestSigningKey()

	_, err := sealOwnDeviceMessage(fields, plaintext, {alice, stranger}, key, sealed[:])
	assert(err == .WrongRecipients, fmt.tprintf("sealed for another account: %v", err))
	five := [5]EnvelopeRecipient{0 ..< 5 = alice}
	_, err = sealOwnDeviceMessage(fields, plaintext, five[:], key, sealed[:])
	assert(err == .BadWrapCount, fmt.tprintf("sealed for five others: %v", err))
	_, err = sealOwnDeviceMessage(fields, plaintext[:len(plaintext) - 1], {alice}, key, sealed[:])
	assert(err == .BadPlaintext, fmt.tprintf("sealed a broken message: %v", err))
	_, err = sealOwnDeviceMessage(fields, plaintext, nil, key, sealed[:])
	assert(err == .NoRecipients, fmt.tprintf("sealed for nobody: %v", err))

	aad := makeOwnDeviceAAD(fields)
	check :: proc(data: []u8, fields: OwnDeviceAADFields) -> E2EEError {
		envelope := checkEnvelopeV3Structure(data) or_return
		return verifyOwnDeviceEnvelope(envelope, fields, ownTestSigner(), DEVICE_TEST_ALICE_ID)
	}
	n: int
	n, err = sealEnvelopeV3(.OwnDevice, aad[:], plaintext, {alice, stranger}, key, sealed[:])
	assert(err == .None, "expected a client that breaks the rule to seal it")
	assert(check(sealed[:n], fields) == .WrongRecipients, "expected bob's wrap to be refused")
	n, _ = sealEnvelopeV3(.SenderKey, aad[:], plaintext, {alice}, key, sealed[:])
	assert(check(sealed[:n], fields) == .WrongKind, "expected another kind to be refused")

	n, err = sealOwnDeviceMessage(fields, plaintext, {alice}, key, sealed[:])
	assert(err == .None, fmt.tprintf("expected the message to be sealed, got %v", err))
	assert(check(sealed[:n], fields) == .None, "expected the server to take it")
	others := [3]OwnDeviceAADFields{fields, fields, fields}
	others[0].serverIdentityPublicKey[0] ~= 1
	others[1].accountKey[0] ~= 1
	others[2].deviceKey[0] ~= 1
	envelope, _ := checkEnvelopeV3Structure(sealed[:n])
	keys, kem := testEncryptionKeyPair("alice"), testKEMKey("alice")
	own := directMessageWrapAt(envelope.wraps, 0, context.temp_allocator)
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	for other in others {
		assert(check(sealed[:n], other) == .BadSignature, "expected another place to be refused")
		_, openErr := openOwnDeviceMessage(
			envelope.core,
			other,
			ownTestSigner(),
			DEVICE_TEST_ALICE_ID,
			keys,
			directMessageOwnWrap(own),
			&kem.decapsulation,
			buffer[:],
		)
		assert(openErr == .BadSignature, fmt.tprintf("opened it elsewhere: %v", openErr))
	}
	// A message that this device has no wrap for: the server gave it to the wrong one.
	bobsKeys, bobsKEM := testEncryptionKeyPair("bob"), testKEMKey("bob")
	_, openErr := openOwnDeviceMessage(
		envelope.core,
		fields,
		ownTestSigner(),
		DEVICE_TEST_ALICE_ID,
		bobsKeys,
		directMessageOwnWrap(own),
		&bobsKEM.decapsulation,
		buffer[:],
	)
	assert(openErr == .UnknownWrapKey, fmt.tprintf("opened another device's wrap: %v", openErr))
}
