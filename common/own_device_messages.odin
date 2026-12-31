package common

import "core:crypto/mlkem"
import "core:unicode/utf8"

// Messages between the computers of one account (#86 package MD6, protocol 59,
// docs/plan/2026-12-24-multi-device.md, sections 11.4 and 12.2).
//
// One is a version 3 envelope of kind OwnDevice with a wrap for each of the account's other devices
// that it is for, all under the account's user ID on that server, signed by the device that sends
// it in the wrapper of device_signature.odin. The server stores it until each of those devices has
// confirmed it, for at most OWN_DEVICE_MESSAGE_DAYS_MAX days. Nobody else ever gets it.
//
// AAD:
//
//   "haychat-own-device-v1" || serverIdentityPublicKey (32) || accountKey (32) || deviceKey (32)
//
//   117 bytes, with the device that sends it. The server it goes through is in it, so no other one
//   can pass it on. What the message says does not depend on that server: a computer tells the
//   others the same things through every server that both are on.
//
// Plaintext, at most OWN_DEVICE_PLAINTEXT_MAX_BYTES (integers are little-endian):
//
//   0   1   version = 1
//   1   8   saidAt u64, Unix milliseconds on the sending device
//   9   -   items, at least one, to the end of the plaintext:
//             0   1   kind (OwnItemKind, not 0)
//             1   2   n, the length of the content (u16)
//             3   n   the content
//
//   Every item stands for itself: a reader takes each one alone and in any order, takes one that
//   it had before again without harm, and skips one of a kind that it does not know. So a new kind
//   needs no new protocol version. A message may wait for weeks on the server, so a client that
//   learns new kinds with an update asks the others for everything again (SendEverything).
//
// Contents, each with exactly one encoding:
//
//   SetPart          0  8   the set's name, random (u64)
//                    8  2   which part of it this message is, from 0 (u16)
//                    10 1   1 for the last part, otherwise 0
//   SendEverything   0  8   when the sending device asked, Unix milliseconds (u64): the request
//                             that comes through two servers is one
//   Contact          0  1   flags: 1 verified, 2 the key replaced another one, 4 not yet confirmed
//                    1  32  the server's identity key
//                    33 8   the contact's user ID there (i64)
//                    41 32  the contact's account key
//                    73 1   v, how many devices the pin or the mark came from (at most
//                             OWN_CONTACT_VIA_MAX; 0 when both are the sending device's own)
//                    74 32v their keys
//                       1   m, how many device lists follow
//                       -   m times: 2 length (u16), the list (common/device_list.odin)
//   RoomHead         0  32  the server's identity key
//                    32 8   the room (i64)
//                    40 8   the version (i64)
//                    48 32  the hash of the log's entry of that version
//   DeviceName       0  32  the device
//                    32 8   when it was named, Unix milliseconds (0: not known)
//                    40 -   the name, UTF-8
//   LockedAccountKey       the 176 bytes of client/account_lock.odin
//   RemovedDeviceAnswers   the user's word that a device was lost, and the answers about it
//                          (common/lost_device.odin)

OWN_DEVICE_AAD_DOMAIN :: "haychat-own-device-v1"
OWN_DEVICE_AAD_SIZE :: len(OWN_DEVICE_AAD_DOMAIN) + 3 * AUTH_IDENTITY_PUBLIC_KEY_SIZE

// The other devices of an account.
OWN_DEVICE_RECIPIENTS_MAX :: DEVICES_ACTIVE_MAX - 1

OWN_DEVICE_PLAINTEXT_VERSION :: u8(1)
OWN_DEVICE_PLAINTEXT_HEADER_SIZE :: 1 + 8
// What fits into one envelope once it is padded.
OWN_DEVICE_PLAINTEXT_MAX_BYTES :: SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES - E2EE_TAG_SIZE - 1
OWN_ITEM_HEADER_SIZE :: 1 + 2
OWN_ITEM_MAX_BYTES :: OWN_DEVICE_PLAINTEXT_MAX_BYTES - OWN_DEVICE_PLAINTEXT_HEADER_SIZE -
	OWN_ITEM_HEADER_SIZE

// The most devices that a contact's item names. A pin or a mark normally comes from one.
OWN_CONTACT_VIA_MAX :: 8
OWN_CONTACT_FIXED_SIZE :: 1 + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + AUTH_IDENTITY_PUBLIC_KEY_SIZE +
	1 + 1
OWN_ROOM_HEAD_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 + 32
OWN_SET_PART_SIZE :: 8 + 2 + 1
OWN_SEND_EVERYTHING_SIZE :: 8
OWN_DEVICE_NAME_FIXED_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8
OWN_DEVICE_NAME_MAX_BYTES :: 64

#assert(OWN_DEVICE_AAD_SIZE <= E2EE_AAD_MAX_BYTES)
// The longest list fits into a contact's item.
#assert(
	OWN_CONTACT_FIXED_SIZE + OWN_CONTACT_VIA_MAX * AUTH_IDENTITY_PUBLIC_KEY_SIZE + 2 +
		DEVICE_LIST_MAX_BYTES <=
	OWN_ITEM_MAX_BYTES,
)

// What an item says. The numbers are on the wire and stay. A new kind goes to the end, and a client
// that does not know it skips it.
OwnItemKind :: enum u8 {
	// This message is one part of everything that the sending device had to say. A computer that
	// was just set up from a backup waits for all parts (section 10.4).
	SetPart              = 1,
	// The sending device missed something, or is new on a server: tell it everything again.
	SendEverything       = 2,
	// A contact: the pin, whether it is verified, and the contact's newest device lists.
	Contact              = 3,
	// How far the sending device has checked a room's member log.
	RoomHead             = 4,
	// What the user calls one of the account's devices.
	DeviceName           = 5,
	// The account key locked with the passphrase (section 4.2), by a device that has it in no other
	// form.
	LockedAccountKey     = 6,
	// The user's word that a removed device was lost or stolen, and since when, with the answers
	// about what it did in the encrypted rooms of one server (section 8.1). Protocol 60.
	RemovedDeviceAnswers = 7,
}

OwnDeviceAAD :: [OWN_DEVICE_AAD_SIZE]u8

OwnDeviceAADFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	accountKey:              IdentityPublicKeyBytes,
	deviceKey:               DevicePublicKeyBytes, // the device that sends the message
}

makeOwnDeviceAAD :: proc(fields: OwnDeviceAADFields) -> OwnDeviceAAD {
	fields := fields
	aad: OwnDeviceAAD
	writer := e2eeWriter(aad[:])
	e2eeWriteString(&writer, OWN_DEVICE_AAD_DOMAIN)
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteBytes(&writer, fields.accountKey[:])
	e2eeWriteBytes(&writer, fields.deviceKey[:])
	return aad
}

// ---------------------------------------------------------------------------------------------
// The envelope.

// Seals items for the account's other devices. recipients all have the account's user ID, and are
// devices that KeyPin_sealingBundles lets the caller seal for. dst has to hold
// sealedEnvelopeV3Size(len(plaintext), len(recipients)) bytes.
sealOwnDeviceMessage :: proc(
	fields: OwnDeviceAADFields,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	signingKey: MessageSigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	checkOwnDeviceRecipients(fields, plaintext, recipients) or_return
	aad := makeOwnDeviceAAD(fields)
	return sealEnvelopeV3(.OwnDevice, aad[:], plaintext, recipients, signingKey, dst)
}

@(private)
checkOwnDeviceRecipients :: proc(
	fields: OwnDeviceAADFields,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
) -> E2EEError {
	if _, err := readOwnItems(plaintext); err != .None {
		return err
	}
	if len(recipients) > OWN_DEVICE_RECIPIENTS_MAX {
		return .BadWrapCount
	}
	for recipient in recipients {
		if recipient.userID != recipients[0].userID {
			return .WrongRecipients
		}
	}
	return .None
}

// Checks a decoded envelope without opening it, as the server does: the kind, the number of wraps,
// the signature by the device that sends it, and for a whole envelope that every wrap is for
// userID, the sender's own account. Whether the keys that the wraps name are those of the account's
// other devices only the database knows.
verifyOwnDeviceEnvelope :: proc(
	envelope: SealedEnvelope,
	fields: OwnDeviceAADFields,
	signer: VerifyingKey,
	userID: int,
) -> E2EEError {
	if envelope.version != SEALED_ENVELOPE_V3_VERSION {
		return .UnsupportedVersion
	}
	if envelope.kind != .OwnDevice {
		return .WrongKind
	}
	if envelope.wrapCount > OWN_DEVICE_RECIPIENTS_MAX {
		return .BadWrapCount
	}
	if len(envelope.wraps) > 0 {
		for index in 0 ..< envelope.wrapCount {
			if SealedEnvelope_recipientUserID(envelope, index) != userID {
				return .WrongRecipients
			}
		}
	}
	aad := makeOwnDeviceAAD(fields)
	return verifySealedEnvelopeSignature(envelope, aad[:], signer)
}

// Opens what the server handed this device: the core and its own wrap (directMessageOwnWrap). The
// plaintext goes into dst (OWN_DEVICE_PLAINTEXT_MAX_BYTES plus the padding,
// SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES always suffices) and is one that readOwnItems takes. The
// caller has found the signer with findMessageSigner and judges it with judgeMessageSigner.
openOwnDeviceMessage :: proc(
	core: []u8,
	fields: OwnDeviceAADFields,
	signer: VerifyingKey,
	ownUserID: int,
	ownKeyPair: EncryptionKeyPair,
	own: EnvelopeRecipientWrap,
	ownKEMKey: ^mlkem.Decapsulation_Key,
	dst: []u8,
	olderKeys: []OpeningKey = nil,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	envelope := decodeSealedEnvelope(core) or_return
	verifyOwnDeviceEnvelope(envelope, fields, signer, ownUserID) or_return
	aad := makeOwnDeviceAAD(fields)
	plaintext = openEnvelope(
		core,
		.OwnDevice,
		aad[:],
		signer,
		ownUserID,
		ownKeyPair,
		dst,
		own,
		ownKEMKey,
		olderKeys,
	) or_return
	_, err = readOwnItems(plaintext)
	return plaintext, err
}

// ---------------------------------------------------------------------------------------------
// Items.

OwnItem :: struct {
	kind:    OwnItemKind,
	content: []u8, // borrowed
}

OwnItemsWriter :: struct {
	buffer: []u8, // OWN_DEVICE_PLAINTEXT_MAX_BYTES
	length: int,
}

// Begins the plaintext of a message in buffer.
ownItemsWriter :: proc(buffer: []u8, saidAt: u64) -> OwnItemsWriter {
	writer := e2eeWriter(buffer)
	e2eeWriteU8(&writer, OWN_DEVICE_PLAINTEXT_VERSION)
	e2eeWriteU64(&writer, saidAt)
	return {
		buffer = buffer[:min(len(buffer), OWN_DEVICE_PLAINTEXT_MAX_BYTES)],
		length = writer.offset,
	}
}

// False, and nothing is written, if the item does not fit into this message any more.
OwnItemsWriter_add :: proc(items: ^OwnItemsWriter, item: OwnItem) -> bool {
	if len(item.content) > OWN_ITEM_MAX_BYTES ||
	   items.length + OWN_ITEM_HEADER_SIZE + len(item.content) > len(items.buffer) {
		return false
	}
	writer := e2eeWriter(items.buffer)
	writer.offset = items.length
	e2eeWriteU8(&writer, u8(item.kind))
	e2eeWriteU16(&writer, u16(len(item.content)))
	e2eeWriteBytes(&writer, item.content)
	items.length = writer.offset
	return true
}

OwnItemsWriter_plaintext :: proc(items: OwnItemsWriter) -> []u8 {
	return items.buffer[:items.length]
}

OwnItems :: struct {
	saidAt: u64,
	rest:   []u8, // borrowed
}

// Checks a whole plaintext before anything of it is used: a message with a part cut off says
// nothing at all. Read the items with OwnItems_next.
readOwnItems :: proc(plaintext: []u8) -> (items: OwnItems, err: E2EEError) {
	reader := e2eeReader(plaintext)
	version := e2eeReadU8(&reader)
	items.saidAt = e2eeReadU64(&reader)
	if reader.failed || version != OWN_DEVICE_PLAINTEXT_VERSION {
		return {}, .BadPlaintext
	}
	items.rest = plaintext[reader.offset:]
	if len(items.rest) == 0 || len(plaintext) > OWN_DEVICE_PLAINTEXT_MAX_BYTES {
		return {}, .BadPlaintext
	}
	check := items
	for len(check.rest) > 0 {
		if _, ok := OwnItems_next(&check); !ok {
			return {}, .BadPlaintext
		}
	}
	return items, .None
}

// The next item, false at the end. Its kind may be one that OwnItemKind does not have.
OwnItems_next :: proc(items: ^OwnItems) -> (item: OwnItem, ok: bool) {
	if len(items.rest) < OWN_ITEM_HEADER_SIZE || items.rest[0] == 0 {
		return {}, false
	}
	length := int(items.rest[1]) | int(items.rest[2]) << 8
	if len(items.rest) < OWN_ITEM_HEADER_SIZE + length {
		return {}, false
	}
	item = {
		kind    = OwnItemKind(items.rest[0]),
		content = items.rest[OWN_ITEM_HEADER_SIZE:][:length],
	}
	items.rest = items.rest[OWN_ITEM_HEADER_SIZE + length:]
	return item, true
}

// ---------------------------------------------------------------------------------------------
// The contents. Every encode writes into dst and returns what it wrote, nil if dst is too small or
// a field cannot be told; every decode takes exactly what encode writes.

// How many parts a set has is not known before the last one: what there is to say can grow while
// the parts wait for their turn.
OwnSetPart :: struct {
	set:    u64,
	index:  int, // 0..65535
	isLast: bool,
}

encodeOwnSetPart :: proc(part: OwnSetPart, dst: []u8) -> []u8 {
	if len(dst) < OWN_SET_PART_SIZE || part.index < 0 || part.index > 0xffff {
		return nil
	}
	writer := e2eeWriter(dst)
	e2eeWriteU64(&writer, part.set)
	e2eeWriteU16(&writer, u16(part.index))
	e2eeWriteU8(&writer, u8(part.isLast))
	return dst[:writer.offset]
}

decodeOwnSetPart :: proc(content: []u8) -> (part: OwnSetPart, ok: bool) {
	if len(content) != OWN_SET_PART_SIZE || content[OWN_SET_PART_SIZE - 1] > 1 {
		return {}, false
	}
	reader := e2eeReader(content)
	part.set = e2eeReadU64(&reader)
	part.index = int(e2eeReadU8(&reader)) | int(e2eeReadU8(&reader)) << 8
	part.isLast = e2eeReadU8(&reader) == 1
	return part, true
}

encodeOwnSendEverything :: proc(askedAt: u64, dst: []u8) -> []u8 {
	if len(dst) < OWN_SEND_EVERYTHING_SIZE {
		return nil
	}
	writer := e2eeWriter(dst)
	e2eeWriteU64(&writer, askedAt)
	return dst[:writer.offset]
}

decodeOwnSendEverything :: proc(content: []u8) -> (askedAt: u64, ok: bool) {
	if len(content) != OWN_SEND_EVERYTHING_SIZE {
		return 0, false
	}
	reader := e2eeReader(content)
	return e2eeReadU64(&reader), true
}

OwnContactFlag :: enum u8 {
	// The contact's numbers were compared for this account key.
	Verified,
	// This account key took the place of another one on the sending device, because the user
	// accepted the change there. The others do not pin it: each computer asks for itself.
	KeyChanged,
	// The sending device was set up from a backup and has not heard from the contact since.
	NotConfirmed,
}
OwnContactFlags :: bit_set[OwnContactFlag;u8]

@(private = "file")
OWN_CONTACT_FLAGS_ALL :: OwnContactFlags{.Verified, .KeyChanged, .NotConfirmed}

OwnContact :: struct {
	flags:                   OwnContactFlags,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	userID:                  int,
	accountKey:              IdentityPublicKeyBytes,
	// Whose word the pin or the mark is besides the sending device's: via[:viaCount].
	via:                     [OWN_CONTACT_VIA_MAX]DevicePublicKeyBytes,
	viaCount:                int,
	// Read with OwnContact_nextList; to encode, the lists are given apart.
	listCount:               int,
	lists:                   []u8, // borrowed
}

// Writes the contact with as many of lists as fit (each at most DEVICE_LIST_MAX_BYTES, so at least
// one). listed says how many: a contact with more is told in several items.
encodeOwnContact :: proc(
	contact: OwnContact,
	lists: [][]u8,
	dst: []u8,
) -> (
	content: []u8,
	listed: int,
) {
	contact := contact
	room := min(len(dst), OWN_ITEM_MAX_BYTES)
	length := OWN_CONTACT_FIXED_SIZE + contact.viaCount * AUTH_IDENTITY_PUBLIC_KEY_SIZE
	if contact.userID <= 0 ||
	   contact.viaCount < 0 ||
	   contact.viaCount > OWN_CONTACT_VIA_MAX ||
	   length > room {
		return nil, 0
	}
	for list in lists {
		if listed == int(max(u8)) || length + 2 + len(list) > room {
			break
		}
		length += 2 + len(list)
		listed += 1
	}
	writer := e2eeWriter(dst)
	e2eeWriteU8(&writer, transmute(u8)contact.flags)
	e2eeWriteBytes(&writer, contact.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, contact.userID)
	e2eeWriteBytes(&writer, contact.accountKey[:])
	e2eeWriteU8(&writer, u8(contact.viaCount))
	for &deviceKey in contact.via[:contact.viaCount] {
		e2eeWriteBytes(&writer, deviceKey[:])
	}
	e2eeWriteU8(&writer, u8(listed))
	for list in lists[:listed] {
		e2eeWriteU16(&writer, u16(len(list)))
		e2eeWriteBytes(&writer, list)
	}
	assert(writer.offset == length, "own-device contact size mismatch")
	return dst[:length], listed
}

// contact.lists borrows content. The lists themselves are not looked at.
decodeOwnContact :: proc(content: []u8) -> (contact: OwnContact, ok: bool) {
	reader := e2eeReader(content)
	contact.flags = transmute(OwnContactFlags)e2eeReadU8(&reader)
	copy(contact.serverIdentityPublicKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	contact.userID = e2eeReadInt(&reader)
	copy(contact.accountKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	contact.viaCount = int(e2eeReadU8(&reader))
	if contact.viaCount > OWN_CONTACT_VIA_MAX {
		return {}, false
	}
	for &deviceKey in contact.via[:contact.viaCount] {
		copy(deviceKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	}
	contact.listCount = int(e2eeReadU8(&reader))
	if reader.failed || contact.userID <= 0 || contact.flags - OWN_CONTACT_FLAGS_ALL != {} {
		return {}, false
	}
	contact.lists = content[reader.offset:]
	rest := contact
	for rest.listCount > 0 {
		OwnContact_nextList(&rest) or_return
	}
	return contact, len(rest.lists) == 0
}

// The next list (borrowed), false when there is none left.
OwnContact_nextList :: proc(contact: ^OwnContact) -> (list: []u8, ok: bool) {
	if contact.listCount <= 0 || len(contact.lists) < 2 {
		return nil, false
	}
	length := int(contact.lists[0]) | int(contact.lists[1]) << 8
	if length > DEVICE_LIST_MAX_BYTES || len(contact.lists) < 2 + length {
		return nil, false
	}
	list = contact.lists[2:][:length]
	contact.lists = contact.lists[2 + length:]
	contact.listCount -= 1
	return list, true
}

OwnRoomHead :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	head:                    RoomLogHead,
}

encodeOwnRoomHead :: proc(room: OwnRoomHead, dst: []u8) -> []u8 {
	if len(dst) < OWN_ROOM_HEAD_SIZE || !OwnRoomHead_isValid(room) {
		return nil
	}
	room := room
	writer := e2eeWriter(dst)
	e2eeWriteBytes(&writer, room.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, room.roomID)
	e2eeWriteInt(&writer, room.head.version)
	e2eeWriteBytes(&writer, room.head.hash[:])
	return dst[:writer.offset]
}

decodeOwnRoomHead :: proc(content: []u8) -> (room: OwnRoomHead, ok: bool) {
	if len(content) != OWN_ROOM_HEAD_SIZE {
		return {}, false
	}
	reader := e2eeReader(content)
	copy(room.serverIdentityPublicKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	room.roomID = e2eeReadInt(&reader)
	room.head.version = e2eeReadInt(&reader)
	copy(room.head.hash[:], e2eeReadBytes(&reader, len(room.head.hash)))
	return room, OwnRoomHead_isValid(room)
}

// A head without a hash is that of a room that the device refuses, which it keeps to itself.
@(private = "file")
OwnRoomHead_isValid :: proc(room: OwnRoomHead) -> bool {
	return room.roomID > 0 && room.head.version > 0 && room.head.hash != {}
}

OwnDeviceName :: struct {
	deviceKey: DevicePublicKeyBytes,
	namedAt:   u64, // Unix milliseconds, 0 if not known
	name:      string, // borrowed
}

encodeOwnDeviceName :: proc(named: OwnDeviceName, dst: []u8) -> []u8 {
	length := OWN_DEVICE_NAME_FIXED_SIZE + len(named.name)
	if len(dst) < length || !OwnDeviceName_isValid(named) {
		return nil
	}
	named := named
	writer := e2eeWriter(dst)
	e2eeWriteBytes(&writer, named.deviceKey[:])
	e2eeWriteU64(&writer, named.namedAt)
	e2eeWriteString(&writer, named.name)
	return dst[:length]
}

decodeOwnDeviceName :: proc(content: []u8) -> (named: OwnDeviceName, ok: bool) {
	reader := e2eeReader(content)
	copy(named.deviceKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	named.namedAt = e2eeReadU64(&reader)
	if reader.failed {
		return {}, false
	}
	named.name = string(content[reader.offset:])
	return named, OwnDeviceName_isValid(named)
}

// Whether it may be shown is the client's to say (deviceNameProblem).
@(private = "file")
OwnDeviceName_isValid :: proc(named: OwnDeviceName) -> bool {
	return(
		len(named.name) > 0 &&
		len(named.name) <= OWN_DEVICE_NAME_MAX_BYTES &&
		utf8.valid_string(named.name) \
	)
}
