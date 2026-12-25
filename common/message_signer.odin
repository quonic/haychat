package common

import "core:encoding/cbor"

// Who signed a message (#86 package MD3, docs/plan/2026-12-24-multi-device.md, section 5.4).
//
// Since protocol 54 the device that writes signs every message, every edit and every author's
// delete, in rooms and in direct messages: the bytes that the account's identity key signed until
// then, in the wrapper of device_signature.odin. A MessageSigner travels and is stored next to the
// signature and says how to check it:
//
//   nothing                             from before protocol 54: the account key signed the bytes
//                                       themselves, without the wrapper
//   deviceTag (8) || n * name (16 each) the wrapper, with n = 0..DEVICE_LISTS_NAMED_MAX names of
//                                       the device lists the sender knew
//
// It is not part of what is signed, but nobody can change it unnoticed: the names are in the
// wrapper, a changed tag names another key, and without a signer the signed bytes are different.
//
// The server takes nothing new without one. Room keys, voice keys and member log entries keep the
// account key's signature until MD4.

MESSAGE_SIGNER_MAX_BYTES :: DEVICE_TAG_SIZE + DEVICE_LISTS_NAMED_MAX * DEVICE_LIST_NAME_SIZE

// A value without allocations, so that payloads can be copied as they are. Read it only with
// MessageSigner_read or messageSignerBytes. On the wire it is a byte string of its length (the
// struct tag `cbor_tag:"signer"`), so a message without a list costs 18 bytes. Its fields have no
// names there (`cbor:"-"`): a map in the byte string's place would set them unchecked.
MessageSigner :: struct {
	length: u8 `cbor:"-"`,
	bytes:  [MESSAGE_SIGNER_MAX_BYTES]u8 `cbor:"-"`,
}

// The signer that goes with signatures by key.
MessageSigningKey_signer :: proc(key: MessageSigningKey) -> (signer: MessageSigner) {
	deviceKey, ok := identityPublicKeyFromPrivateKey(key.privateKey)
	if !ok || key.lists.count < 0 || key.lists.count > DEVICE_LISTS_NAMED_MAX {
		return {}
	}
	return makeMessageSigner(deviceTag(DevicePublicKeyBytes(deviceKey)), key.lists)
}

makeMessageSigner :: proc(tag: DeviceTag, lists: DeviceListNames) -> (signer: MessageSigner) {
	tag, lists := tag, lists
	copy(signer.bytes[:DEVICE_TAG_SIZE], tag[:])
	offset := DEVICE_TAG_SIZE
	for &name in lists.names[:clamp(lists.count, 0, DEVICE_LISTS_NAMED_MAX)] {
		copy(signer.bytes[offset:], name[:])
		offset += DEVICE_LIST_NAME_SIZE
	}
	signer.length = u8(offset)
	return signer
}

// The bytes of the wire and of the database: none for a signature from before protocol 54.
messageSignerBytes :: proc(signer: ^MessageSigner) -> []u8 {
	return signer.bytes[:min(int(signer.length), MESSAGE_SIGNER_MAX_BYTES)]
}

// False for a length that no signer has. The names are not looked at.
messageSignerFromBytes :: proc(data: []u8) -> (signer: MessageSigner, ok: bool) {
	if !messageSignerLengthIsValid(len(data)) {
		return {}, false
	}
	copy(signer.bytes[:], data)
	signer.length = u8(len(data))
	return signer, true
}

@(private = "file")
messageSignerLengthIsValid :: proc(length: int) -> bool {
	if length == 0 {
		return true
	}
	names := length - DEVICE_TAG_SIZE
	return names >= 0 && length <= MESSAGE_SIGNER_MAX_BYTES && names % DEVICE_LIST_NAME_SIZE == 0
}

// The device's tag and the lists it names. isDevice is false for a signature from before protocol
// 54, which has neither. ok is false for a value that says nothing at all.
MessageSigner_read :: proc(
	signer: MessageSigner,
) -> (
	tag: DeviceTag,
	lists: DeviceListNames,
	isDevice: bool,
	ok: bool,
) {
	signer := signer
	length := int(signer.length)
	if !messageSignerLengthIsValid(length) {
		return {}, {}, false, false
	}
	if length == 0 {
		return {}, {}, false, true
	}
	copy(tag[:], signer.bytes[:DEVICE_TAG_SIZE])
	lists.count = (length - DEVICE_TAG_SIZE) / DEVICE_LIST_NAME_SIZE
	for &name, index in lists.names[:lists.count] {
		copy(name[:], signer.bytes[DEVICE_TAG_SIZE + index * DEVICE_LIST_NAME_SIZE:])
	}
	return tag, lists, true, true
}

messageSignerIsSet :: proc(signer: MessageSigner) -> bool {
	return signer.length != 0
}

// ---------------------------------------------------------------------------------------------
// Signing and checking keys.

// The key of the device that writes, for its account, with the newest device lists that it knows
// of that account (KnownDeviceLists_names; none for an account without a list, whose only device
// is the account key).
MessageSigningKey :: struct {
	privateKey: IdentityPrivateKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	lists:      DeviceListNames,
}

// What signs: a device in the wrapper, or an identity key alone, as before protocol 54 (room keys,
// voice keys, member log entries, and the tests' old messages).
SigningKey :: union #no_nil {
	IdentityPrivateKeyBytes,
	MessageSigningKey,
}

// The device whose signature is looked for, and the lists it has to have named.
MessageSignerKey :: struct {
	deviceKey:  DevicePublicKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	lists:      DeviceListNames,
}

// Whose signature is looked for: a device's in the wrapper, or an identity key's own.
VerifyingKey :: union #no_nil {
	IdentityPublicKeyBytes,
	MessageSignerKey,
}

// The account that a signature by key speaks for.
VerifyingKey_account :: proc(key: VerifyingKey) -> IdentityPublicKeyBytes {
	switch by in key {
	case IdentityPublicKeyBytes:
		return by
	case MessageSignerKey:
		return by.accountKey
	}
	return {}
}

// The public key that the account of key signs with, or false for a key that is none.
SigningKey_account :: proc(key: SigningKey) -> (account: IdentityPublicKeyBytes, ok: bool) {
	switch by in key {
	case IdentityPrivateKeyBytes:
		return identityPublicKeyFromPrivateKey(by)
	case MessageSigningKey:
		return by.accountKey, by.accountKey != {}
	}
	return {}, false
}

// The key to check a message of a session with, for the server: the session's device signed it, in
// the wrapper and for its account. False when the signer names another device, or no list although
// the device is not the account key. Whether the server has the lists it names, and whether an
// account that has lists named none, is the database's to say (DATABASE_SIGNER_*).
messageSignerKeyOfDevice :: proc(
	signer: MessageSigner,
	accountKey: IdentityPublicKeyBytes,
	deviceKey: DevicePublicKeyBytes,
) -> (
	key: MessageSignerKey,
	ok: bool,
) {
	tag, lists, isDevice := MessageSigner_read(signer) or_return
	if !isDevice || tag != deviceTag(deviceKey) || !DeviceListNames_areValid(lists) {
		return {}, false
	}
	if lists.count == 0 && IdentityPublicKeyBytes(deviceKey) != accountKey {
		return {}, false
	}
	return MessageSignerKey{deviceKey = deviceKey, accountKey = accountKey, lists = lists}, true
}

DeviceListNames_areValid :: proc(lists: DeviceListNames) -> bool {
	lists := lists
	return(
		lists.count >= 0 &&
		lists.count <= DEVICE_LISTS_NAMED_MAX &&
		deviceListNamesAreValid(lists.names[:lists.count]) \
	)
}

// A reader checks a message in three steps, because every kind of message has a procedure of its
// own for the second one:
//
//   key, device, result := findMessageSigner(&known, signer)
//   if result == .Valid {
//       fits := verifyPlaintextRoomMessage(.., key, ..)
//       result = judgeMessageSigner(&known, signer, device, fits)
//   }
//
// known is what the reader knows of the account that the message is said to come from: its pin.
// findMessageSigner says whose signature the message must have. Any result but Valid is final, as
// described at DeviceSignatureResult.
findMessageSigner :: proc(
	known: ^KnownDeviceLists,
	signer: MessageSigner,
) -> (
	key: VerifyingKey,
	device: DeviceEntry,
	result: DeviceSignatureResult,
) {
	tag, lists, isDevice, ok := MessageSigner_read(signer)
	if !ok {
		return {}, {}, .BadFormat
	}
	if !isDevice {
		return known.accountKey, KnownDeviceLists_accountDevice(known), .Valid
	}
	device, result = findSigningDevice(known, tag, lists.names[:lists.count])
	if result != .Valid {
		return {}, device, result
	}
	return MessageSignerKey {
			deviceKey = device.deviceKey,
			accountKey = known.accountKey,
			lists = lists,
		},
		device,
		.Valid
}

// What a message is worth, once its signature was checked with findMessageSigner's key.
judgeMessageSigner :: proc(
	known: ^KnownDeviceLists,
	signer: MessageSigner,
	device: DeviceEntry,
	signatureFits: bool,
) -> DeviceSignatureResult {
	if !signatureFits {
		return .BadSignature
	}
	_, lists, _, _ := MessageSigner_read(signer)
	return judgeSigningDevice(known, device, lists.names[:lists.count])
}

// ---------------------------------------------------------------------------------------------
// On the wire.

// A number that IANA's registry of CBOR tags had not given to anybody in December 2026 (202 to 255
// were free), and that fits into one byte after the tag's own.
MESSAGE_SIGNER_CBOR_TAG :: 240
MESSAGE_SIGNER_CBOR_NAME :: "signer"

@(private = "file", init)
registerMessageSigner :: proc "contextless" () {
	cbor.tag_register_number(
		{nil, unmarshalMessageSigner, marshalMessageSigner},
		MESSAGE_SIGNER_CBOR_TAG,
		MESSAGE_SIGNER_CBOR_NAME,
	)
}

@(private = "file")
marshalMessageSigner :: proc(
	_: ^cbor.Tag_Implementation,
	encoder: cbor.Encoder,
	value: any,
) -> cbor.Marshal_Error {
	signer, ok := value.(MessageSigner)
	if !ok {
		return .Bad_Tag_Value
	}
	cbor._encode_u8(encoder.writer, MESSAGE_SIGNER_CBOR_TAG, .Tag) or_return
	return cbor.err_conv(cbor._encode_bytes(encoder, messageSignerBytes(&signer)))
}

// Refuses a length that no signer has, and with it the packet. The tag can stand before any value
// that somebody sends, so the field's type is checked too.
@(private = "file")
unmarshalMessageSigner :: proc(
	_: ^cbor.Tag_Implementation,
	decoder: cbor.Decoder,
	_: cbor.Tag_Number,
	value: any,
) -> cbor.Unmarshal_Error {
	if value.id != typeid_of(MessageSigner) {
		return .Bad_Tag_Value
	}
	header := cbor._decode_header(decoder.reader) or_return
	major, additional := cbor._header_split(header)
	if major != .Bytes {
		return .Bad_Tag_Value
	}
	data := cbor.err_conv(
		cbor._decode_bytes(decoder, additional, .Bytes, context.temp_allocator),
	) or_return
	defer delete(data, context.temp_allocator)
	signer, ok := messageSignerFromBytes(data)
	if !ok {
		return .Bad_Tag_Value
	}
	(cast(^MessageSigner)value.data)^ = signer
	return nil
}
