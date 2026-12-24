package common

import "core:encoding/cbor"
import "core:fmt"
import "core:testing"

// Messages signed by a device (#86 package MD3): message_signer.odin, direct_message_wraps.odin and
// the message procedures of e2ee.odin with a device's key.

// dev/tools/e2ee-vectors.py, direct_message_devices_vector.
@(private = "file")
KAT_DEVICE_MESSAGE_SIGNER :: "bfb26f0ff67db562057e279c0408ab3da18cf858aec182c4"
@(private = "file")
KAT_DEVICE_MESSAGE_CORE ::
	"0301011718889fbcbb020eced6eb57fae8ba3e35954f6b115b37cb1a5e573d8d13ea7504006b4b90" +
	"04f2a38503c2f8d61b409c7951038282eb0e3cd6b23092156d13651f3e9375237e1a01414646cc9b" +
	"7acca34b899d111b2295e1a57d1ea6eec99779acd4986a8f8cf4f0ddb4c9c50ae4850cd02290e820" +
	"0c878944901001000014dffaae1bf574dc2aa72e7830a76722e1226c9b5477422c7e6a164770326c" +
	"52d5816263147454f16373c525e21f0eff31dd87e6cfd68d0c6ab628c97ad0c96c4833cc8101291d" +
	"e2b009cb04d266308a8ae1fe9bf2dc0e85b26715a4a9ea82b2dae99aff810ee8e018d4ded3d3c6a3" +
	"86189796919080c8122714c0829226da4854242484155b690b0c047b9254bad622141f265c274b01" +
	"cdda5db2f6079941699d72ac801eb38ae449e9c319952d00e3f2975ec57faacd403b8af58abd3fa7" +
	"54db3e3e470aa8679bed11050581a6bda5f1daabd31efa4db31a4985f0c4072708bd529a06105bbc" +
	"657a274065dab26f2c04f00855e6c8a971db684ce9514a3dae5e5e96569149fb7908b05a517970c0" +
	"5bd67dd98f796469313a66e2b9525f903a99c7faee35ea1474ef795a7602318d1b06fa9b67224d6d" +
	"c73b174d46451a2f465c4764cffa5147b055d1a4882c995d0c"
@(private = "file")
KAT_DEVICE_MESSAGE_ENVELOPE_HASH ::
	"8614eadc23222f0ace3fcab716a99ebf1029e228cd25fd1e393fed5d4efb1de2"
@(private = "file")
KAT_DEVICE_MESSAGE_OWN_WRAP_HASH ::
	"548055243b1fe740427fbe84c191abf1915efb76d4c809457f2dfedb7fb48284"

@(private = "file")
SIGNER_TEST_ROOM :: 42

@(private = "file")
signerTestID :: proc(value: u8) -> ClientMessageID {
	return ClientMessageID{0 = value, 15 = 1}
}

@(private = "file")
signerTestServer :: proc() -> IdentityPublicKeyBytes {
	return deviceTestKey("server").public
}

// Every kind of signature that MD3 moves to the device's key: signs one with key and checks it with
// signer. changed alters what is signed, so that nothing may fit.
@(private = "file")
SignerTestKind :: enum {
	RoomMessage,
	RoomFiles,
	RoomEdit,
	RoomDelete,
	SealedRoomMessage,
	DirectMessage,
	DirectFiles,
	DirectEdit,
	DirectDelete,
	DirectEnvelope,
}

@(private = "file")
SignerTestSigned :: struct {
	signature: SignatureBytes,
	sealed:    []u8, // temporary
}

@(private = "file")
signerTestFiles :: proc() -> []AttachmentRef {
	files := make([]AttachmentRef, 1, context.temp_allocator)
	files[0] = AttachmentRef {
		blobId    = {0 = 5},
		size      = 12,
		sha256    = {0 = 6},
		name      = "notes.txt",
		mediaType = "text/plain",
	}
	return files
}

@(private = "file")
signerTestChange :: proc() -> MessageChangeFields {
	return MessageChangeFields {
		serverIdentityPublicKey = signerTestServer(),
		conversationID = SIGNER_TEST_ROOM,
		senderUserID = DEVICE_TEST_ALICE_ID,
		original = signerTestID(1),
		edit = signerTestID(2),
	}
}

@(private = "file")
signerTestRoomFields :: proc() -> PlaintextRoomMessageFields {
	return PlaintextRoomMessageFields {
		serverIdentityPublicKey = signerTestServer(),
		roomID = SIGNER_TEST_ROOM,
		senderUserID = DEVICE_TEST_ALICE_ID,
		clientMessageID = signerTestID(1),
	}
}

@(private = "file")
signerTestDirectFields :: proc() -> PlaintextDirectMessageFields {
	return PlaintextDirectMessageFields {
		serverIdentityPublicKey = signerTestServer(),
		senderUserID = DEVICE_TEST_ALICE_ID,
		recipientUserID = DEVICE_TEST_BOB_ID,
		clientMessageID = signerTestID(1),
	}
}

@(private = "file")
signerTestAAD :: proc() -> DirectMessageAADFields {
	return DirectMessageAADFields {
		serverIdentityPublicKey = signerTestServer(),
		senderUserID = DEVICE_TEST_ALICE_ID,
		recipientUserID = DEVICE_TEST_BOB_ID,
		senderIdentityPublicKey = deviceTestKey("alice").public,
		recipientIdentityPublicKey = deviceTestKey("bob").public,
		clientMessageID = signerTestID(1),
	}
}

@(private = "file")
signerTestRoomContext :: proc() -> RoomMessageContext {
	return RoomMessageContext {
		serverIdentityPublicKey = signerTestServer(),
		roomID = SIGNER_TEST_ROOM,
		senderUserID = DEVICE_TEST_ALICE_ID,
		clientMessageID = signerTestID(1),
	}
}

@(private = "file")
signerTestSign :: proc(kind: SignerTestKind, key: SigningKey) -> (signed: SignerTestSigned) {
	ok := true
	content := "hello"
	switch kind {
	case .RoomMessage:
		signed.signature, ok = signPlaintextRoomMessage(signerTestRoomFields(), content, key)
	case .RoomFiles:
		signed.signature, ok = signPlaintextRoomMessage(
			signerTestRoomFields(),
			content,
			key,
			signerTestFiles(),
		)
	case .RoomEdit:
		signed.signature, ok = signRoomMessageEdit(signerTestChange(), content, key)
	case .RoomDelete:
		signed.signature, ok = signRoomMessageDelete(signerTestChange(), key)
	case .SealedRoomMessage:
		signed.sealed = make([]u8, SEALED_ROOM_MESSAGE_MAX_BYTES, context.temp_allocator)
		header := RoomMessageHeader{epoch = 1, chainID = {0 = 3}, index = 0}
		n, err := sealRoomMessage(
			signerTestRoomContext(),
			header,
			MessageKey{0 = 9},
			transmute([]u8)content,
			key,
			signed.sealed,
		)
		signed.sealed, ok = signed.sealed[:n], err == .None
	case .DirectMessage:
		signed.signature, ok = signPlaintextDirectMessage(signerTestDirectFields(), content, key)
	case .DirectFiles:
		signed.signature, ok = signPlaintextDirectMessage(
			signerTestDirectFields(),
			content,
			key,
			signerTestFiles(),
		)
	case .DirectEdit:
		signed.signature, ok = signDirectMessageEdit(signerTestChange(), content, key)
	case .DirectDelete:
		signed.signature, ok = signDirectMessageDelete(signerTestChange(), key)
	case .DirectEnvelope:
		signed.sealed = make(
			[]u8,
			SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES,
			context.temp_allocator,
		)
		// Not sealDirectMessage, which refuses a key of another account.
		aad := makeDirectMessageAAD(signerTestAAD())
		n, err := sealEnvelopeV3(
			.DirectMessage,
			aad[:],
			transmute([]u8)content,
			{
				testRecipient("alice", DEVICE_TEST_ALICE_ID),
				testRecipient("bob", DEVICE_TEST_BOB_ID),
			},
			key,
			signed.sealed,
		)
		signed.sealed, ok = signed.sealed[:n], err == .None
	}
	assert(ok, fmt.tprintf("%v: expected a signature", kind))
	return signed
}

@(private = "file")
signerTestFits :: proc(kind: SignerTestKind, by: VerifyingKey, signed: SignerTestSigned) -> bool {
	content := "hello"
	signature := signed.signature
	switch kind {
	case .RoomMessage:
		return verifyPlaintextRoomMessage(signerTestRoomFields(), content, by, signature)
	case .RoomFiles:
		files := signerTestFiles()
		return verifyPlaintextRoomMessage(signerTestRoomFields(), content, by, signature, files)
	case .RoomEdit:
		return verifyRoomMessageEdit(signerTestChange(), content, by, signature)
	case .RoomDelete:
		return verifyRoomMessageDelete(signerTestChange(), by, signature)
	case .SealedRoomMessage:
		message, err := decodeSealedRoomMessage(signed.sealed)
		assert(err == .None, "expected the message to decode")
		return verifyRoomMessageSignature(message, signerTestRoomContext(), by) == .None
	case .DirectMessage:
		return verifyPlaintextDirectMessage(signerTestDirectFields(), content, by, signature)
	case .DirectFiles:
		files := signerTestFiles()
		return verifyPlaintextDirectMessage(
			signerTestDirectFields(),
			content,
			by,
			signature,
			files,
		)
	case .DirectEdit:
		return verifyDirectMessageEdit(signerTestChange(), content, by, signature)
	case .DirectDelete:
		return verifyDirectMessageDelete(signerTestChange(), by, signature)
	case .DirectEnvelope:
		return verifyDirectMessageEnvelope(signed.sealed, signerTestAAD(), by) == .None
	}
	return false
}

// Every message, edit and delete, signed by each kind of device, as a reader sees it who knows the
// lists. The same signature under another key, in the other form, with other names or for another
// account never fits.
@(test)
testEveryMessageKindIsSignedByADevice :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	phone, laptop := deviceTestKey("alice-phone"), deviceTestKey("alice-laptop")
	thief := deviceTestKey("thief")
	first := deviceTestList(
		alice,
		100,
		{alice.device, 100, 0},
		{phone.device, 100, 0},
		{laptop.device, 100, 0},
	)
	second := deviceTestList(
		alice,
		200,
		{alice.device, 100, 0},
		{phone.device, 100, 0},
		{laptop.device, 100, 200},
	)
	locked := deviceTestList(
		alice,
		300,
		{alice.device, 100, 300},
		{phone.device, 100, 0},
		{laptop.device, 100, 200},
	)
	one, two, three := deviceTestNames(first), deviceTestNames(second), deviceTestNames(locked)

	check :: proc(
		what: string,
		known: ^KnownDeviceLists,
		signer: MessageSigner,
		signed: SignerTestSigned,
		kind: SignerTestKind,
		expected: DeviceSignatureResult,
	) {
		key, device, result := findMessageSigner(known, signer)
		if result == .Valid {
			fits := signerTestFits(kind, key, signed)
			result = judgeMessageSigner(known, signer, device, fits)
		}
		assert(
			result == expected,
			fmt.tprintf("%v, %s: expected %v, got %v", kind, what, expected, result),
		)
	}

	for kind in SignerTestKind {
		known := KnownDeviceLists_init(alice.public)
		defer KnownDeviceLists_deinit(&known)

		// From before protocol 54: the account key alone, without a signer.
		old := signerTestSign(kind, alice.private)
		check("old", &known, {}, old, kind, .Valid)
		// Since then, for an account without a list.
		plain := MessageSigningKey{alice.private, alice.public, {}}
		plainSigner := MessageSigningKey_signer(plain)
		new := signerTestSign(kind, plain)
		check("without a list", &known, plainSigner, new, kind, .Valid)
		// The two forms are never taken for one another.
		check("old in the wrapper", &known, plainSigner, old, kind, .BadSignature)
		check("wrapped without a signer", &known, {}, new, kind, .BadSignature)
		thiefs := signerTestSign(kind, thief.private)
		check("the thief's", &known, {}, thiefs, kind, .BadSignature)

		byPhone := MessageSigningKey{phone.private, alice.public, one}
		phoneSigner := MessageSigningKey_signer(byPhone)
		fromPhone := signerTestSign(kind, byPhone)
		check("an unknown device", &known, phoneSigner, fromPhone, kind, .UnknownDevice)
		deviceTestLearn(&known, first)
		check("a device", &known, phoneSigner, fromPhone, kind, .Valid)
		// The names are signed with it.
		phoneTag, _, _, _ := MessageSigner_read(phoneSigner)
		moved := makeMessageSigner(phoneTag, two)
		check("other names", &known, moved, fromPhone, kind, .BadSignature)
		laptopSigner := makeMessageSigner(deviceTag(laptop.device), one)
		check("another device's tag", &known, laptopSigner, fromPhone, kind, .BadSignature)
		ahead := MessageSigningKey{phone.private, alice.public, two}
		fromAhead := signerTestSign(kind, ahead)
		aheadSigner := MessageSigningKey_signer(ahead)
		check("a missing list", &known, aheadSigner, fromAhead, kind, .WaitingForLists)

		byLaptop := MessageSigningKey{laptop.private, alice.public, one}
		fromLaptop := signerTestSign(kind, byLaptop)
		check("the laptop", &known, laptopSigner, fromLaptop, kind, .Valid)
		deviceTestLearn(&known, second)
		check("the removed laptop", &known, laptopSigner, fromLaptop, kind, .RemovedDevice)
		check("the missing list came", &known, aheadSigner, fromAhead, kind, .Valid)

		// A locked account: what the account key signed gets a result of its own, in both forms.
		deviceTestLearn(&known, locked)
		check("old, locked", &known, {}, old, kind, .AccountKeyRemoved)
		check("without a list, locked", &known, plainSigner, new, kind, .AccountKeyRemoved)
		late := MessageSigningKey{alice.private, alice.public, three}
		lateSigner := MessageSigningKey_signer(late)
		fromLate := signerTestSign(kind, late)
		check("a locked key names a list", &known, lateSigner, fromLate, kind, .AccountKeyRemoved)
		check("the thief's, locked", &known, {}, thiefs, kind, .BadSignature)
		check("the phone, locked", &known, aheadSigner, fromAhead, kind, .Valid)
	}
}

// What the server checks of a session's message: it has to be signed by the session's own device
// for the session's account.
@(test)
testMessageSignerKeyOfTheSessionsDevice :: proc(t: ^testing.T) {
	_ = t
	alice, phone := deviceTestKey("alice"), deviceTestKey("alice-phone")
	list := deviceTestList(alice, 100, {alice.device, 100, 0}, {phone.device, 100, 0})
	names := deviceTestNames(list)
	other := deviceTestNames(deviceTestList(alice, 200, {alice.device, 100, 0}))
	phoneSigner := makeMessageSigner(deviceTag(phone.device), names)

	key, ok := messageSignerKeyOfDevice(phoneSigner, alice.public, phone.device)
	assert(ok && key.deviceKey == phone.device, "expected the phone's signer")
	assert(key.accountKey == alice.public && key.lists == names, "expected its account and lists")
	_, ok = messageSignerKeyOfDevice(phoneSigner, alice.public, alice.device)
	assert(!ok, "expected another device's signer to be refused")
	_, ok = messageSignerKeyOfDevice({}, alice.public, alice.device)
	assert(!ok, "expected nothing without a signer")
	_, ok = messageSignerKeyOfDevice(
		makeMessageSigner(deviceTag(phone.device), {}),
		alice.public,
		phone.device,
	)
	assert(!ok, "expected a device without a list to be refused")
	_, ok = messageSignerKeyOfDevice(
		makeMessageSigner(deviceTag(alice.device), {}),
		alice.public,
		alice.device,
	)
	assert(ok, "expected the account key without a list")
	unordered := DeviceListNames{count = 2}
	unordered.names[0], unordered.names[1] = names.names[0], other.names[0]
	if deviceListNameIsBefore(unordered.names[0], unordered.names[1]) {
		unordered.names[0], unordered.names[1] = unordered.names[1], unordered.names[0]
	}
	_, ok = messageSignerKeyOfDevice(
		makeMessageSigner(deviceTag(phone.device), unordered),
		alice.public,
		phone.device,
	)
	assert(!ok, "expected names out of order to be refused")
}

// On the wire a signer is a byte string of its length and nothing else is taken for one.
@(test)
testMessageSignerOnTheWire :: proc(t: ^testing.T) {
	_ = t
	names: DeviceListNames
	for count in 0 ..= DEVICE_LISTS_NAMED_MAX {
		names.count = count
		for &name, index in names.names[:count] {
			name = {0 = u8(index + 1)}
		}
		signer := makeMessageSigner({0 = 7}, names)
		message := ClientDeleteRoomMessagePayload{roomId = 3, signer = signer}
		encoded, err := cbor.marshal(message)
		assert(err == nil, "expected the payload to encode")
		defer delete(encoded)
		decoded: ClientDeleteRoomMessagePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the payload to decode")
		assert(decoded == message, fmt.tprintf("%d names: expected it to survive", count))
		tag, lists, isDevice, ok := MessageSigner_read(decoded.signer)
		assert(ok && isDevice && tag == {0 = 7} && lists == names, "expected what was put in")
	}
	none, noneErr := cbor.marshal(ClientDeleteRoomMessagePayload{roomId = 3})
	assert(noneErr == nil, "expected the payload to encode")
	defer delete(none)
	decoded := ClientDeleteRoomMessagePayload{signer = makeMessageSigner({}, {})}
	assert(cbor.unmarshal(none, &decoded) == nil, "expected the payload to decode")
	assert(!messageSignerIsSet(decoded.signer), "expected no signer")
	_, _, isDevice, ok := MessageSigner_read(decoded.signer)
	assert(ok && !isDevice, "expected an old signature")

	// {"signer": 240(h'..')} with every length, and with values that are no byte string.
	Raw :: struct {
		signer: MessageSigner `cbor_tag:"signer"`,
	}
	for length in 0 ..= 120 {
		data := make([dynamic]u8, context.temp_allocator)
		append(&data, 0xa1, 0x66)
		append(&data, "signer")
		append(&data, 0xd8, 240)
		if length < 24 {
			append(&data, 0x40 | u8(length))
		} else {
			append(&data, 0x58, u8(length))
		}
		for _ in 0 ..< length {
			append(&data, 1)
		}
		raw: Raw
		valid := length == 0 || length >= 8 && length <= 72 && (length - 8) % 16 == 0
		err := cbor.unmarshal(string(data[:]), &raw)
		assert(
			(err == nil) == valid,
			fmt.tprintf("%d bytes: expected valid %v, got %v", length, valid, err),
		)
	}
	for value in ([?][]u8{{0x05}, {0x65, 'h', 'e', 'l', 'l', 'o'}, {0x80}, {0xf6}, {0xa0}}) {
		data := make([dynamic]u8, context.temp_allocator)
		append(&data, 0xa1, 0x66)
		append(&data, "signer")
		append(&data, 0xd8, 240)
		append(&data, ..value)
		raw: Raw
		err := cbor.unmarshal(string(data[:]), &raw)
		assert(err != nil, fmt.tprintf("%x: expected it to be refused", value))
	}
	// Without the tag, or behind another, the value sets nothing: not {"length": 200}, not the
	// bytes, and no byte string either.
	for prefix in ([?][]u8{{}, {0xc1}, {0xd8, 200}, {0xd9, 0x03, 0xe9}}) {
		for value in ([?]string {
				"\xa1\x66length\x18\xc8",
				"\xa2\x66length\x08\x65bytes\x81\x07",
				"\xa1\x40\x08",
				"\x82\x08\x81\x07",
				"\x48\x01\x02\x03\x04\x05\x06\x07\x08",
				"\x18\xc8",
			}) {
			data := make([dynamic]u8, context.temp_allocator)
			append(&data, 0xa1, 0x66)
			append(&data, "signer")
			append(&data, ..prefix)
			append(&data, value)
			payload: ClientDeleteRoomMessagePayload
			_ = cbor.unmarshal(string(data[:]), &payload)
			assert(
				payload.signer == {},
				fmt.tprintf("%x: expected no signer, got %v", data[:], payload.signer),
			)
		}
	}
	// The tag before another field's value.
	Other :: struct {
		number: int,
		text:   string,
	}
	for name in ([?]string{"number", "text"}) {
		data := make([dynamic]u8, context.temp_allocator)
		append(&data, 0xa1, 0x60 | u8(len(name)))
		append(&data, name)
		append(&data, 0xd8, 240, 0x48, 1, 2, 3, 4, 5, 6, 7, 8)
		into: Other
		assert(cbor.unmarshal(string(data[:]), &into) != nil, "expected the tag to be refused")
	}
}

// A direct message for five devices on each side: every one opens the core with its own part, no
// other key does, and what the server hands out by position is what the devices need.
@(test)
testDirectMessageForEveryDevice :: proc(t: ^testing.T) {
	_ = t
	alice := deviceTestKey("alice")
	Device :: struct {
		userID: int,
		keys:   EncryptionKeyPair,
		kem:    ^TestKEMKey,
	}
	devices: [2 * DEVICES_ACTIVE_MAX]Device
	recipients: [2 * DEVICES_ACTIVE_MAX]EnvelopeRecipient
	for &device, index in devices {
		userID := index < DEVICES_ACTIVE_MAX ? DEVICE_TEST_ALICE_ID : DEVICE_TEST_BOB_ID
		name := fmt.tprintf("device-%d", index)
		device = Device{userID, testEncryptionKeyPair(name), testKEMKey(name)}
		recipients[index] = {userID, device.keys.publicKey, &device.kem.encapsulation}
	}
	key := MessageSigningKey{alice.private, alice.public, {}}
	signer := VerifyingKey(MessageSignerKey{alice.device, alice.public, {}})
	content := make([]u8, CHAT_MESSAGE_MAX_BYTES, context.temp_allocator)
	for &letter in content {
		letter = 'x'
	}
	files: [ATTACHMENTS_PER_MESSAGE_MAX]SealedAttachment
	longName := make([]u8, ATTACHMENT_NAME_MAX_BYTES, context.temp_allocator)
	for &letter in longName {
		letter = 'n'
	}
	for &file, index in files {
		file = SealedAttachment {
			blobId    = {0 = u8(index + 1)},
			key       = {0 = 1},
			size      = 1,
			name      = string(longName),
			mediaType = "application/octet-stream",
		}
	}
	buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	n, err := sealDirectMessage(
		signerTestAAD(),
		string(content),
		recipients[:],
		key,
		buffer[:],
		files[:],
	)
	assert(err == .None, fmt.tprintf("expected the longest message to seal, got %v", err))
	whole := buffer[:n]
	assert(verifyDirectMessageEnvelope(whole, signerTestAAD(), signer) == .None, "server check")
	assert(verifyDirectMessageEnvelope(whole, signerTestAAD()) == .BadSignature, "no old one")

	envelope, structureErr := checkEnvelopeV3Structure(whole)
	assert(structureErr == .None && envelope.wrapCount == 10, "expected ten wraps")
	core, coreOK := directMessageEvidence(whole)
	assert(coreOK && len(core) == n - 10 * ENVELOPE_V3_WRAP_SIZE, "expected the core")
	assert(verifyDirectMessageEvidence(core, signerTestAAD(), signer) == .None, "evidence")
	for device in devices {
		opened := 0
		for position in 0 ..< envelope.wrapCount {
			part := directMessageWrapAt(envelope.wraps, position, context.temp_allocator)
			assert(len(part) <= DIRECT_MESSAGE_WRAP_MAX_BYTES, "expected the size to fit")
			plaintext, openErr := openDirectMessage(
				core,
				signerTestAAD(),
				device.userID,
				device.keys,
				ownKEMKey = &device.kem.decapsulation,
				own = directMessageOwnWrap(part),
				signer = signer,
			)
			defer SealedDirectMessagePlaintext_deinit(&plaintext)
			#partial switch openErr {
			case .None:
				opened += 1
				assert(plaintext.content == string(content), "expected the text")
			case .UnknownWrapKey, .WrongWrapRecipient:
			case:
				assert(false, fmt.tprintf("expected another device's wrap, got %v", openErr))
			}
			if openErr != .None {
				continue
			}
			// The part belongs to this place in this message.
			moved := make([]u8, len(part), context.temp_allocator)
			copy(moved, part)
			moved[0] ~= 1
			_, openErr = openDirectMessage(
				core,
				signerTestAAD(),
				device.userID,
				device.keys,
				ownKEMKey = &device.kem.decapsulation,
				own = directMessageOwnWrap(moved),
				signer = signer,
			)
			assert(openErr == .BadWrapRoot, fmt.tprintf("moved: got %v", openErr))
			for size in ([?]int{1, 2, 1153, len(part) - 1}) {
				_, openErr = openDirectMessage(
					core,
					signerTestAAD(),
					device.userID,
					device.keys,
					ownKEMKey = &device.kem.decapsulation,
					own = directMessageOwnWrap(part[:size]),
					signer = signer,
				)
				assert(
					openErr == .BadWrapSize || openErr == .BadWrapRoot,
					fmt.tprintf("%d bytes: got %v", size, openErr),
				)
			}
		}
		assert(opened == 1, fmt.tprintf("expected one wrap for the device, got %d", opened))
		_, openErr := openDirectMessage(
			core,
			signerTestAAD(),
			device.userID,
			device.keys,
			ownKEMKey = &device.kem.decapsulation,
			signer = signer,
		)
		assert(openErr == .NoWrapForRecipient, fmt.tprintf("without a part: got %v", openErr))
	}

	// Nobody else may be sealed for, and both sides have to be.
	sets := [?][]EnvelopeRecipient {
		recipients[:DEVICES_ACTIVE_MAX],
		recipients[DEVICES_ACTIVE_MAX:],
		{recipients[0], recipients[9], testRecipient("carol", DEVICE_TEST_CAROL_ID)},
	}
	for set in sets {
		_, err = sealDirectMessage(signerTestAAD(), "hello", set, key, buffer[:])
		assert(err == .WrongRecipients, fmt.tprintf("expected the set refused, got %v", err))
	}
	// A device of another account cannot sign for this one.
	bob := deviceTestKey("bob")
	other := MessageSigningKey{bob.private, bob.public, {}}
	_, err = sealDirectMessage(signerTestAAD(), "hello", recipients[:], other, buffer[:])
	assert(err == .BadSigningKey, fmt.tprintf("expected bob's key refused, got %v", err))
	bobs := VerifyingKey(MessageSignerKey{bob.device, bob.public, {}})
	assert(verifyDirectMessageEnvelope(whole, signerTestAAD(), bobs) == .BadSenderKey, "bob's")
}

// The KAT_DEVICE_MESSAGE vectors: alice's phone writes to two devices of bob's and to her other
// one, every random input from a label. The whole envelope, its signer, and what the server hands
// bob's phone, which opens it.
@(test)
testDirectMessageDevicesVector :: proc(t: ^testing.T) {
	_ = t
	alice, bob := deviceTestKey("alice"), deviceTestKey("bob")
	phone := deviceTestKey("alice-phone")
	clientMessageID := deviceTestLabel("haychat-e2ee-test-dm-client-message-id")
	fields := DirectMessageAADFields {
		serverIdentityPublicKey    = signerTestServer(),
		senderUserID               = DEVICE_TEST_ALICE_ID,
		recipientUserID            = DEVICE_TEST_BOB_ID,
		senderIdentityPublicKey    = alice.public,
		recipientIdentityPublicKey = bob.public,
	}
	copy(fields.clientMessageID[:], clientMessageID[:])

	expectedSigner := deviceTestHex(KAT_DEVICE_MESSAGE_SIGNER)
	signer, signerOK := messageSignerFromBytes(expectedSigner)
	assert(signerOK, "expected the vector's signer")
	tag, lists, isDevice, readOK := MessageSigner_read(signer)
	assert(readOK && isDevice && tag == deviceTag(phone.device), "expected alice's phone")
	assert(lists.count == 1, "expected one list")
	signingKey := MessageSigningKey{phone.private, alice.public, lists}
	made := MessageSigningKey_signer(signingKey)
	deviceTestExpectHex("signer", messageSignerBytes(&made), KAT_DEVICE_MESSAGE_SIGNER)

	randomness: EnvelopeV2Randomness
	defer EnvelopeV2Randomness_wipe(&randomness)
	randomness.messageKey = MessageKey(deviceTestLabel("haychat-e2ee-test-dm-devices-message-key"))
	randomness.ephemeralPrivateKey = EncryptionPrivateKeyBytes(
		deviceTestLabel("haychat-e2ee-test-dm-devices-ephemeral"),
	)
	nonce := deviceTestLabel("haychat-e2ee-test-dm-devices-nonce")
	copy(randomness.nonce[:], nonce[:])
	for index in 0 ..< 4 {
		randomness.kem[index] = KEMEncapsulationRandomness(
			deviceTestLabel(fmt.tprintf("haychat-e2ee-test-dm-devices-kem-%d", index)),
		)
	}
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, encodeOK := encodeSealedDirectMessagePlaintext("hello, bob", plaintext[:])
	assert(encodeOK, "expected the plaintext to encode")
	aad := makeDirectMessageAAD(fields)
	buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	n, err := sealEnvelopeV3WithRandomness(
		.DirectMessage,
		aad[:],
		plaintext[:length],
		{
			testRecipient("bob-phone", DEVICE_TEST_BOB_ID),
			testRecipient("alice", DEVICE_TEST_ALICE_ID),
			testRecipient("bob", DEVICE_TEST_BOB_ID),
			testRecipient("alice-phone", DEVICE_TEST_ALICE_ID),
		},
		signingKey,
		&randomness,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the vector to seal, got %v", err))
	whole := buffer[:n]
	core, coreOK := directMessageEvidence(whole)
	assert(coreOK, "expected the core")
	deviceTestExpectHex("core", core, KAT_DEVICE_MESSAGE_CORE)
	hash := hashBytes(whole)
	deviceTestExpectHex("envelope", hash[:], KAT_DEVICE_MESSAGE_ENVELOPE_HASH)

	signedBy := VerifyingKey(MessageSignerKey{phone.device, alice.public, lists})
	keys, kem := testEncryptionKeyPair("bob-phone"), testKEMKey("bob-phone")
	keyID := encryptionKeyID(keys.publicKey, hashBytes(kem.publicKey[:]))
	opened := 0
	for position in 0 ..< 4 {
		wrap := whole[len(core) + position * ENVELOPE_V3_WRAP_SIZE:][:ENVELOPE_V3_WRAP_SIZE]
		if string(wrap[8:16]) != string(keyID[:]) {
			continue
		}
		own := directMessageWrapAt(whole[len(core):], position, context.temp_allocator)
		ownHash := hashBytes(own)
		deviceTestExpectHex("own wrap", ownHash[:], KAT_DEVICE_MESSAGE_OWN_WRAP_HASH)
		text, openErr := openDirectMessage(
			core,
			fields,
			DEVICE_TEST_BOB_ID,
			keys,
			ownKEMKey = &kem.decapsulation,
			own = directMessageOwnWrap(own),
			signer = signedBy,
		)
		assert(openErr == .None, fmt.tprintf("expected bob's phone to open it, got %v", openErr))
		assert(text.content == "hello, bob", "expected the text")
		SealedDirectMessagePlaintext_deinit(&text)
		opened += 1
	}
	assert(opened == 1, fmt.tprintf("expected one wrap for bob's phone, got %d", opened))
}
