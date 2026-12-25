package client

import "../common"
import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:crypto/hkdf"
import "core:encoding/endian"
import "core:slice"

// The message cache's byte layouts (#85, docs/plan/2026-12-24-forward-secrecy.md 4.2 and 4.3), as
// pure procedures on buffers. message_cache_file.odin reads and writes the files,
// message_cache_worker.odin owns them, message_cache_state.odin connects them to State. The
// layouts are fixed by known-answer vectors (dev/tools/e2ee-vectors.py); integers are
// little-endian.
//
// storage.key, 48 bytes: "HCSTORKY", version 1, seven zero bytes, the storage key.
//
// A cache file, cache/<server fingerprint>/r<roomID>.hcmsgs or d<peerUserID>.hcmsgs, is a header
// and records:
//
//   Header, 176 bytes
//     0   8   "HCMSGLOG"
//     8   1   version = 1
//     9   1   keySource: 1 = the profile's storage key
//     10  1   conversation: 1 = room, 2 = direct
//     11  5   zero
//     16  8   this account's user ID
//     24  8   room ID, or the other account's user ID
//     32  32  server identity key
//     64  16  fileID, random
//     80  16  replacesFileID: the file this one was rewritten from, or zero. After a second
//             rewrite before the key store was told of the first, still the one it was told of
//     96  8   replacesSequence: that file's last sequence when it was rewritten
//     104 24  nonce
//     128 48  XChaCha20-Poly1305(cacheWrapKey, nonce, fileKey,
//                                AAD = "haychat-message-cache-v1" || bytes 0..104)
//
//   Record, 60 bytes and its body
//     0   4   "HCR1"
//     4   4   bodyLength, tag included
//     8   1   kind
//     9   3   zero
//     12  8   sequence, 0, 1, 2, ...
//     20  24  nonce, random
//     44  n   XChaCha20-Poly1305(fileKey, nonce, body,
//                                AAD = "haychat-message-cache-record-v1" || fileID || sequence
//                                      || kind || bodyLength), then the 16-byte tag
//
//   cacheWrapKey = HKDF-SHA256(ikm = storage key, salt = none,
//                              info = "haychat-message-cache-key-v1" || server identity key)
//   fileKey      = 32 random bytes, new for every file and every rewrite of one
//
// The bodies are at MessageCacheMessage, MessageCacheRemoval and MessageCacheCursor. A reader skips
// record kinds and evidence kinds it does not know; a change that older builds must not skip gets a
// new version in the header, and they leave the file alone.

STORAGE_KEY_FILE_NAME :: "storage.key"
STORAGE_KEY_FILE_SIZE :: 48
STORAGE_KEY_MAGIC :: "HCSTORKY"
STORAGE_KEY_VERSION :: 1

MESSAGE_CACHE_MAGIC :: "HCMSGLOG"
MESSAGE_CACHE_VERSION :: 1
MESSAGE_CACHE_KEY_SOURCE_STORAGE :: 1
MESSAGE_CACHE_HEADER_SIZE :: 176
// The part of it that is not sealed, which a key backup repeats (key_backup_messages.odin).
MESSAGE_CACHE_HEADER_FIELDS_SIZE :: 104
MESSAGE_CACHE_RECORD_MAGIC :: "HCR1"
// What precedes a record's sealed body, and that plus the tag.
MESSAGE_CACHE_RECORD_HEADER_SIZE :: 44
MESSAGE_CACHE_RECORD_OVERHEAD :: MESSAGE_CACHE_RECORD_HEADER_SIZE + MESSAGE_CACHE_TAG_SIZE

@(private = "file")
MESSAGE_CACHE_TAG_SIZE :: 16
@(private = "file")
MESSAGE_CACHE_NONCE_SIZE :: 24
@(private = "file")
MESSAGE_CACHE_WRAP_INFO :: "haychat-message-cache-key-v1"
@(private = "file")
MESSAGE_CACHE_HEADER_DOMAIN :: "haychat-message-cache-v1"
@(private = "file")
MESSAGE_CACHE_RECORD_DOMAIN :: "haychat-message-cache-record-v1"
@(private = "file")
MESSAGE_CACHE_HEADER_NONCE_OFFSET :: MESSAGE_CACHE_HEADER_FIELDS_SIZE

StorageKey :: distinct [32]u8
MessageCacheFileKey :: distinct [32]u8
MessageCacheFileID :: distinct [16]u8
MessageCacheNonce :: distinct [MESSAGE_CACHE_NONCE_SIZE]u8

MessageCacheConversationKind :: enum u8 {
	Room   = 1,
	Direct = 2,
}

// Written into records: never renumber.
MessageCacheRecordKind :: enum u8 {
	Message = 1,
	Edit    = 2,
	Removed = 3,
	Cursor  = 4, // How far the file is complete (message_sync.odin)
}

MessageCacheEvidenceKind :: enum u8 {
	RoomMessage = 1,
	DirectV1    = 2, // A whole version 1 envelope
	DirectCore  = 3, // The signed core of a version 2 or 3 envelope
	// Signed by a device in the wrapper of common/device_signature.odin (#86, protocol 54): the
	// device and the lists that the signature names come first (MessageCacheMessage).
	RoomDevice   = 4, // Then as RoomMessage
	DirectDevice = 5, // Then as DirectCore
	// 6 is kept for the forward secrecy of direct messages (design 4.3).
}

MessageCacheRemover :: enum u8 {
	Author   = 1, // Deleted by the author, signature verified: erased at once
	Server   = 2, // The server's word: hidden, erased after MESSAGE_CACHE_HOLD
	Relisted = 3, // The server lists a message again that was only hidden: shown again
}

// ── storage.key ──────────────────────────────────────────────────

storageKeyEncode :: proc(key: StorageKey) -> (data: [STORAGE_KEY_FILE_SIZE]u8) {
	key := key
	copy(data[:], STORAGE_KEY_MAGIC)
	data[8] = STORAGE_KEY_VERSION
	copy(data[16:], key[:])
	return
}

StorageKeyProblem :: enum u8 {
	None,
	Damaged, // Not a storage key file
	Newer, // A version this build does not know: left alone
}

storageKeyDecode :: proc(data: []u8) -> (key: StorageKey, problem: StorageKeyProblem) {
	if len(data) < 16 || string(data[:8]) != STORAGE_KEY_MAGIC {
		return {}, .Damaged
	}
	if data[8] > STORAGE_KEY_VERSION {
		return {}, .Newer
	}
	if len(data) != STORAGE_KEY_FILE_SIZE || data[8] != STORAGE_KEY_VERSION {
		return {}, .Damaged
	}
	copy(key[:], data[16:])
	if key == {} {
		// A file of the right size whose contents a crash lost.
		return {}, .Damaged
	}
	return key, .None
}

// ── Header ───────────────────────────────────────────────────────

MessageCacheHeader :: struct {
	conversation:     MessageCacheConversationKind,
	accountUserID:    int,
	conversationID:   int, // The room, or the other account's user ID
	serverKey:        common.IdentityPublicKeyBytes,
	fileID:           MessageCacheFileID,
	replacesFileID:   MessageCacheFileID,
	replacesSequence: u64,
}

messageCacheWrapKey :: proc(
	storageKey: StorageKey,
	serverKey: common.IdentityPublicKeyBytes,
) -> (
	wrapKey: [32]u8,
) {
	storageKey, serverKey := storageKey, serverKey
	defer crypto.zero_explicit(&storageKey, size_of(storageKey))
	info: [len(MESSAGE_CACHE_WRAP_INFO) + size_of(serverKey)]u8
	copy(info[:], MESSAGE_CACHE_WRAP_INFO)
	copy(info[len(MESSAGE_CACHE_WRAP_INFO):], serverKey[:])
	hkdf.extract_and_expand(.SHA256, nil, storageKey[:], info[:], wrapKey[:])
	return
}

@(private = "file")
messageCacheHeaderAAD :: proc(
	header: []u8,
) -> (
	aad: [len(MESSAGE_CACHE_HEADER_DOMAIN) + MESSAGE_CACHE_HEADER_NONCE_OFFSET]u8,
) {
	copy(aad[:], MESSAGE_CACHE_HEADER_DOMAIN)
	copy(aad[len(MESSAGE_CACHE_HEADER_DOMAIN):], header[:MESSAGE_CACHE_HEADER_NONCE_OFFSET])
	return
}

// Writes what a header says in the clear into data, which is zeroed.
messageCacheWriteHeaderFields :: proc(header: MessageCacheHeader, data: []u8) {
	header := header
	copy(data, MESSAGE_CACHE_MAGIC)
	data[8] = MESSAGE_CACHE_VERSION
	data[9] = MESSAGE_CACHE_KEY_SOURCE_STORAGE
	data[10] = u8(header.conversation)
	endian.unchecked_put_u64le(data[16:], u64(header.accountUserID))
	endian.unchecked_put_u64le(data[24:], u64(header.conversationID))
	copy(data[32:], header.serverKey[:])
	copy(data[64:], header.fileID[:])
	copy(data[80:], header.replacesFileID[:])
	endian.unchecked_put_u64le(data[96:], header.replacesSequence)
}

// Reads them; nothing vouches for them yet.
messageCacheReadHeaderFields :: proc(
	data: []u8,
) -> (
	header: MessageCacheHeader,
	problem: MessageCacheHeaderProblem,
) {
	if len(data) < 16 || string(data[:8]) != MESSAGE_CACHE_MAGIC {
		return {}, .Damaged
	}
	if data[8] > MESSAGE_CACHE_VERSION ||
	   (data[8] == MESSAGE_CACHE_VERSION && data[9] > MESSAGE_CACHE_KEY_SOURCE_STORAGE) {
		return {}, .Newer
	}
	if len(data) < MESSAGE_CACHE_HEADER_FIELDS_SIZE ||
	   data[8] != MESSAGE_CACHE_VERSION ||
	   data[9] != MESSAGE_CACHE_KEY_SOURCE_STORAGE {
		return {}, .Damaged
	}
	header.conversation = MessageCacheConversationKind(data[10])
	header.accountUserID = int(endian.unchecked_get_u64le(data[16:]))
	header.conversationID = int(endian.unchecked_get_u64le(data[24:]))
	copy(header.serverKey[:], data[32:64])
	copy(header.fileID[:], data[64:80])
	copy(header.replacesFileID[:], data[80:96])
	header.replacesSequence = endian.unchecked_get_u64le(data[96:])
	return header, .None
}

// nonce must be random and never used before with this storage key.
messageCacheEncodeHeader :: proc(
	header: MessageCacheHeader,
	storageKey: StorageKey,
	fileKey: MessageCacheFileKey,
	nonce: MessageCacheNonce,
) -> (
	data: [MESSAGE_CACHE_HEADER_SIZE]u8,
) {
	fileKey, nonce := fileKey, nonce
	defer crypto.zero_explicit(&fileKey, size_of(fileKey))
	messageCacheWriteHeaderFields(header, data[:])
	copy(data[MESSAGE_CACHE_HEADER_NONCE_OFFSET:], nonce[:])
	wrapKey := messageCacheWrapKey(storageKey, header.serverKey)
	defer crypto.zero_explicit(&wrapKey, size_of(wrapKey))
	aad := messageCacheHeaderAAD(data[:])
	messageCacheSeal(wrapKey[:], nonce[:], aad[:], fileKey[:], data[128:])
	return
}

MessageCacheHeaderProblem :: enum u8 {
	None,
	Newer, // A version or key source this build does not know: the file is left alone
	Damaged, // Not a cache file, or too short
	WrongKey, // Not sealed with this profile's storage key, or changed
}

messageCacheDecodeHeader :: proc(
	data: []u8,
	storageKey: StorageKey,
) -> (
	header: MessageCacheHeader,
	fileKey: MessageCacheFileKey,
	problem: MessageCacheHeaderProblem,
) {
	header, problem = messageCacheReadHeaderFields(data)
	if problem == .None && len(data) < MESSAGE_CACHE_HEADER_SIZE {
		problem = .Damaged
	}
	if problem != .None {
		return {}, {}, problem
	}
	wrapKey := messageCacheWrapKey(storageKey, header.serverKey)
	defer crypto.zero_explicit(&wrapKey, size_of(wrapKey))
	aad := messageCacheHeaderAAD(data)
	nonce := data[MESSAGE_CACHE_HEADER_NONCE_OFFSET:128]
	if !messageCacheUnseal(wrapKey[:], nonce, aad[:], data[128:176], fileKey[:]) {
		return {}, {}, .WrongKey
	}
	return header, fileKey, .None
}

// ── Records ──────────────────────────────────────────────────────

// The clear part of a record.
MessageCacheRecordHeader :: struct {
	kind:       u8, // Not the enum: newer builds may have more
	sequence:   u64,
	bodyLength: int, // The sealed body with its tag
}

// Reads a record's clear part, which says nothing yet about whether the record is good. False
// when data does not begin with one.
messageCacheReadRecordHeader :: proc(data: []u8) -> (header: MessageCacheRecordHeader, ok: bool) {
	if len(data) < MESSAGE_CACHE_RECORD_HEADER_SIZE ||
	   string(data[:4]) != MESSAGE_CACHE_RECORD_MAGIC {
		return {}, false
	}
	header.bodyLength = int(endian.unchecked_get_u32le(data[4:]))
	header.kind = data[8]
	header.sequence = endian.unchecked_get_u64le(data[12:])
	return header, header.bodyLength >= MESSAGE_CACHE_TAG_SIZE
}

@(private = "file")
messageCacheRecordAAD :: proc(
	fileID: MessageCacheFileID,
	header: MessageCacheRecordHeader,
) -> (
	aad: [len(MESSAGE_CACHE_RECORD_DOMAIN) + 16 + 8 + 1 + 4]u8,
) {
	fileID := fileID
	DOMAIN :: len(MESSAGE_CACHE_RECORD_DOMAIN)
	copy(aad[:], MESSAGE_CACHE_RECORD_DOMAIN)
	copy(aad[DOMAIN:], fileID[:])
	endian.unchecked_put_u64le(aad[DOMAIN + 16:], header.sequence)
	aad[DOMAIN + 24] = header.kind
	endian.unchecked_put_u32le(aad[DOMAIN + 25:], u32(header.bodyLength))
	return
}

// Appends a sealed record to out. nonce must be random.
messageCacheAppendRecord :: proc(
	out: ^[dynamic]u8,
	fileKey: MessageCacheFileKey,
	fileID: MessageCacheFileID,
	sequence: u64,
	kind: u8,
	body: []u8,
	nonce: MessageCacheNonce,
) {
	fileKey, nonce := fileKey, nonce
	defer crypto.zero_explicit(&fileKey, size_of(fileKey))
	header := MessageCacheRecordHeader {
		kind       = kind,
		sequence   = sequence,
		bodyLength = len(body) + MESSAGE_CACHE_TAG_SIZE,
	}
	start := len(out)
	resize(out, start + MESSAGE_CACHE_RECORD_HEADER_SIZE + header.bodyLength)
	record := out[start:]
	copy(record, MESSAGE_CACHE_RECORD_MAGIC)
	endian.unchecked_put_u32le(record[4:], u32(header.bodyLength))
	record[8] = kind
	record[9], record[10], record[11] = 0, 0, 0
	endian.unchecked_put_u64le(record[12:], sequence)
	copy(record[20:], nonce[:])
	aad := messageCacheRecordAAD(fileID, header)
	messageCacheSeal(fileKey[:], nonce[:], aad[:], body, record[MESSAGE_CACHE_RECORD_HEADER_SIZE:])
}

// Opens the record that is exactly data. body, a slice of dst, holds message keys: the caller
// wipes it. dst needs header.bodyLength bytes.
messageCacheOpenRecord :: proc(
	data: []u8,
	fileKey: MessageCacheFileKey,
	fileID: MessageCacheFileID,
	dst: []u8,
) -> (
	body: []u8,
	ok: bool,
) {
	header := messageCacheReadRecordHeader(data) or_return
	if len(data) != MESSAGE_CACHE_RECORD_HEADER_SIZE + header.bodyLength {
		return nil, false
	}
	fileKey := fileKey
	defer crypto.zero_explicit(&fileKey, size_of(fileKey))
	aad := messageCacheRecordAAD(fileID, header)
	body = dst[:header.bodyLength - MESSAGE_CACHE_TAG_SIZE]
	sealed := data[MESSAGE_CACHE_RECORD_HEADER_SIZE:]
	if !messageCacheUnseal(fileKey[:], data[20:44], aad[:], sealed, body) {
		return nil, false
	}
	return body, true
}

// Whether a record was erased: its nonce and body are zeros.
messageCacheRecordIsZeroed :: proc(data: []u8) -> bool {
	for value in data[20:] {
		if value != 0 {
			return false
		}
	}
	return true
}

// Writes the sealed form of plaintext and its tag into dst, which has exactly that size.
@(private = "file")
messageCacheSeal :: proc(key, nonce, aad, plaintext, dst: []u8) {
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key)
	defer chacha20poly1305.reset(&ctx)
	sealed, tag := dst[:len(plaintext)], dst[len(plaintext):]
	chacha20poly1305.seal(&ctx, sealed, tag, nonce, aad, plaintext)
}

@(private = "file")
messageCacheUnseal :: proc(key, nonce, aad, sealed, dst: []u8) -> bool {
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key)
	defer chacha20poly1305.reset(&ctx)
	split := len(sealed) - MESSAGE_CACHE_TAG_SIZE
	return chacha20poly1305.open(&ctx, dst, nonce, aad, sealed[:split], sealed[split:])
}

// ── Bodies ───────────────────────────────────────────────────────

// A verified message or edit. The body of a message (kind 1):
//
//   0   8   message ID          |
//   8   8   sender's user ID    | as the server first gave them
//   16  8   time, Unix µs       |
//   24  16  client message ID
//   40  32  the identity key its signature was verified with
//   72  1   evidence (MessageCacheEvidenceKind)
//   73  32  message key
//   105 4   length
//   109 n   evidence; for direct messages the recipient's identity key (32) comes first, because
//           the signature covers it
//
// The evidence of a message that a device signed, kinds 4 and 5, begins with:
//
//   0   32  the device's key; the identity key at offset 40 is then the account's
//   32  1   h, the number of device lists that the signature names, and MESSAGE_CACHE_DEVICE_MARK
//   33  16h their names
//
// and of an edit (kind 2):
//
//   0   105 as above, with the edit's own ID, time and client message ID
//   105 8   the original's message ID
//   113 16  the original's client message ID
//   129 4   length
//   133 n   evidence, as above
MessageCacheMessage :: struct {
	isEdit:                  bool,
	messageID:               int,
	senderUserID:            int,
	timeUS:                  i64, // 0 when the server's time could not be read
	clientMessageID:         common.ClientMessageID,
	identityKey:             common.IdentityPublicKeyBytes,
	evidenceKind:            MessageCacheEvidenceKind,
	messageKey:              common.MessageKey,
	originalMessageID:       int, // Edits
	originalClientMessageID: common.ClientMessageID, // Edits
	recipientIdentityKey:    common.IdentityPublicKeyBytes, // Direct messages
	// Kinds 4 and 5. isMarked: this computer first saw it when the device had been removed.
	deviceKey:               common.DevicePublicKeyBytes,
	lists:                   common.DeviceListNames,
	isMarked:                bool,
	evidence:                []u8, // Borrowed
}

// In the byte with the number of lists.
MESSAGE_CACHE_DEVICE_MARK :: 0x80

messageCacheEvidenceIsDirect :: proc(kind: MessageCacheEvidenceKind) -> bool {
	return kind == .DirectV1 || kind == .DirectCore || kind == .DirectDevice
}

messageCacheEvidenceIsByDevice :: proc(kind: MessageCacheEvidenceKind) -> bool {
	return kind == .RoomDevice || kind == .DirectDevice
}

// Sets who signed message, whose evidence and its kind (1 to 3) are set.
MessageCacheMessage_setSigner :: proc(
	message: ^MessageCacheMessage,
	signedBy: common.VerifyingKey,
	isMarked: bool,
) {
	device, isDevice := signedBy.(common.MessageSignerKey)
	if !isDevice {
		return
	}
	message.deviceKey = device.deviceKey
	message.lists = device.lists
	message.isMarked = isMarked
	message.evidenceKind = message.evidenceKind == .RoomMessage ? .RoomDevice : .DirectDevice
}

// Whose signature the evidence has to have.
MessageCacheMessage_signer :: proc(message: MessageCacheMessage) -> common.VerifyingKey {
	if !messageCacheEvidenceIsByDevice(message.evidenceKind) {
		return message.identityKey
	}
	return common.MessageSignerKey {
		deviceKey  = message.deviceKey,
		accountKey = message.identityKey,
		lists      = message.lists,
	}
}

@(private = "file")
MESSAGE_CACHE_MESSAGE_FIXED_SIZE :: 109
@(private = "file")
MESSAGE_CACHE_EDIT_FIXED_SIZE :: 133

// Appends message's body to out. It holds the message key: the caller wipes out.
messageCacheAppendMessageBody :: proc(out: ^[dynamic]u8, message: MessageCacheMessage) {
	message := message
	defer crypto.zero_explicit(&message.messageKey, size_of(message.messageKey))
	fixed: [MESSAGE_CACHE_EDIT_FIXED_SIZE]u8
	defer crypto.zero_explicit(&fixed, size_of(fixed))
	endian.unchecked_put_u64le(fixed[0:], u64(message.messageID))
	endian.unchecked_put_u64le(fixed[8:], u64(message.senderUserID))
	endian.unchecked_put_u64le(fixed[16:], u64(message.timeUS))
	copy(fixed[24:], message.clientMessageID[:])
	copy(fixed[40:], message.identityKey[:])
	fixed[72] = u8(message.evidenceKind)
	copy(fixed[73:], message.messageKey[:])
	offset := 105
	if message.isEdit {
		endian.unchecked_put_u64le(fixed[105:], u64(message.originalMessageID))
		copy(fixed[113:], message.originalClientMessageID[:])
		offset = 129
	}
	isDirect := messageCacheEvidenceIsDirect(message.evidenceKind)
	isByDevice := messageCacheEvidenceIsByDevice(message.evidenceKind)
	length := len(message.evidence)
	if isDirect {
		length += size_of(message.recipientIdentityKey)
	}
	if isByDevice {
		length += size_of(message.deviceKey) + 1
		length += message.lists.count * size_of(message.lists.names[0])
	}
	endian.unchecked_put_u32le(fixed[offset:], u32(length))
	append(out, ..fixed[:offset + 4])
	if isByDevice {
		append(out, ..message.deviceKey[:])
		append(out, u8(message.lists.count) | (message.isMarked ? MESSAGE_CACHE_DEVICE_MARK : 0))
		for &name in message.lists.names[:message.lists.count] {
			append(out, ..name[:])
		}
	}
	if isDirect {
		append(out, ..message.recipientIdentityKey[:])
	}
	append(out, ..message.evidence)
}

// Reads a message's or an edit's body; evidence borrows it. False for a body this build cannot
// read, which then belongs to a newer one: also an evidence kind it does not know, with the
// fields before the evidence filled in.
messageCacheReadMessageBody :: proc(
	body: []u8,
	isEdit: bool,
) -> (
	message: MessageCacheMessage,
	ok: bool,
) {
	fixedSize := isEdit ? MESSAGE_CACHE_EDIT_FIXED_SIZE : MESSAGE_CACHE_MESSAGE_FIXED_SIZE
	if len(body) < fixedSize {
		return {}, false
	}
	message.isEdit = isEdit
	message.messageID = int(endian.unchecked_get_u64le(body[0:]))
	message.senderUserID = int(endian.unchecked_get_u64le(body[8:]))
	message.timeUS = i64(endian.unchecked_get_u64le(body[16:]))
	copy(message.clientMessageID[:], body[24:40])
	copy(message.identityKey[:], body[40:72])
	if isEdit {
		message.originalMessageID = int(endian.unchecked_get_u64le(body[105:]))
		copy(message.originalClientMessageID[:], body[113:129])
	}
	message.evidenceKind = MessageCacheEvidenceKind(body[72])
	switch message.evidenceKind {
	case .RoomMessage, .DirectV1, .DirectCore, .RoomDevice, .DirectDevice:
	case:
		return message, false
	}
	evidence := body[fixedSize:]
	if int(endian.unchecked_get_u32le(body[fixedSize - 4:])) != len(evidence) {
		return message, false
	}
	if messageCacheEvidenceIsByDevice(message.evidenceKind) {
		evidence, ok = messageCacheReadSigner(&message, evidence)
		if !ok {
			return message, false
		}
	}
	if messageCacheEvidenceIsDirect(message.evidenceKind) {
		if len(evidence) < size_of(message.recipientIdentityKey) {
			return message, false
		}
		copy(message.recipientIdentityKey[:], evidence)
		evidence = evidence[size_of(message.recipientIdentityKey):]
	}
	copy(message.messageKey[:], body[73:105])
	message.evidence = evidence
	return message, true
}

@(private = "file")
messageCacheReadSigner :: proc(
	message: ^MessageCacheMessage,
	evidence: []u8,
) -> (
	rest: []u8,
	ok: bool,
) {
	FIXED :: size_of(common.DevicePublicKeyBytes) + 1
	if len(evidence) < FIXED {
		return nil, false
	}
	copy(message.deviceKey[:], evidence)
	message.isMarked = evidence[FIXED - 1] & MESSAGE_CACHE_DEVICE_MARK != 0
	message.lists.count = int(evidence[FIXED - 1] & ~u8(MESSAGE_CACHE_DEVICE_MARK))
	rest = evidence[FIXED:]
	if message.lists.count > common.DEVICE_LISTS_NAMED_MAX ||
	   len(rest) < message.lists.count * size_of(message.lists.names[0]) {
		return nil, false
	}
	for &name in message.lists.names[:message.lists.count] {
		copy(name[:], rest)
		rest = rest[size_of(name):]
	}
	return rest, true
}

// A message that was deleted, or whose deletion was taken back (MessageCacheRemover.Relisted). The
// body of a Removed record (kind 3):
//
//   0   8   message ID
//   8   8   sender's user ID
//   16  16  client message ID
//   32  1   who (MessageCacheRemover)
//   33  8   when this client learned of it, Unix µs
//   41  64  the delete's signature, or zero
//   105 2   e = number of edits
//   107 2   r = number of erased records; 0 while the message is only hidden
//   109 16e the edits' client message IDs
//   ..  8r  the sequences of the erased records
//
// The last Removed record of a message counts. After a rewrite there is nothing left to erase and
// r is 0: a removed message whose own record is not in the file is erased, not hidden.
MessageCacheRemoval :: struct {
	messageID:       int,
	senderUserID:    int,
	clientMessageID: common.ClientMessageID,
	who:             MessageCacheRemover,
	learnedAtUS:     i64,
	signature:       common.SignatureBytes,
	editIDs:         []common.ClientMessageID,
	erasedSequences: []u64,
}

@(private = "file")
MESSAGE_CACHE_REMOVAL_FIXED_SIZE :: 109
// How many edits and erased records one Removed record can name. The server allows 100 edits.
MESSAGE_CACHE_REMOVAL_LIST_MAX :: int(max(u16))

messageCacheAppendRemovalBody :: proc(out: ^[dynamic]u8, removal: MessageCacheRemoval) {
	removal := removal
	assert(len(removal.editIDs) <= MESSAGE_CACHE_REMOVAL_LIST_MAX)
	assert(len(removal.erasedSequences) <= MESSAGE_CACHE_REMOVAL_LIST_MAX)
	fixed: [MESSAGE_CACHE_REMOVAL_FIXED_SIZE]u8
	endian.unchecked_put_u64le(fixed[0:], u64(removal.messageID))
	endian.unchecked_put_u64le(fixed[8:], u64(removal.senderUserID))
	copy(fixed[16:], removal.clientMessageID[:])
	fixed[32] = u8(removal.who)
	endian.unchecked_put_u64le(fixed[33:], u64(removal.learnedAtUS))
	copy(fixed[41:], removal.signature[:])
	endian.unchecked_put_u16le(fixed[105:], u16(len(removal.editIDs)))
	endian.unchecked_put_u16le(fixed[107:], u16(len(removal.erasedSequences)))
	append(out, ..fixed[:])
	for &editID in removal.editIDs {
		append(out, ..editID[:])
	}
	for sequence in removal.erasedSequences {
		encoded: [8]u8
		endian.unchecked_put_u64le(encoded[:], sequence)
		append(out, ..encoded[:])
	}
}

// Reads a Removed record's body. The lists are allocated (allocator).
messageCacheReadRemovalBody :: proc(
	body: []u8,
	allocator := context.temp_allocator,
) -> (
	removal: MessageCacheRemoval,
	ok: bool,
) {
	if len(body) < MESSAGE_CACHE_REMOVAL_FIXED_SIZE {
		return {}, false
	}
	removal.messageID = int(endian.unchecked_get_u64le(body[0:]))
	removal.senderUserID = int(endian.unchecked_get_u64le(body[8:]))
	copy(removal.clientMessageID[:], body[16:32])
	removal.who = MessageCacheRemover(body[32])
	switch removal.who {
	case .Author, .Server, .Relisted:
	case:
		return {}, false
	}
	removal.learnedAtUS = i64(endian.unchecked_get_u64le(body[33:]))
	copy(removal.signature[:], body[41:105])
	editCount := int(endian.unchecked_get_u16le(body[105:]))
	erasedCount := int(endian.unchecked_get_u16le(body[107:]))
	rest := body[MESSAGE_CACHE_REMOVAL_FIXED_SIZE:]
	if len(rest) != 16 * editCount + 8 * erasedCount {
		return {}, false
	}
	removal.editIDs = make([]common.ClientMessageID, editCount, allocator)
	for &editID, index in removal.editIDs {
		copy(editID[:], rest[16 * index:][:16])
	}
	rest = rest[16 * editCount:]
	removal.erasedSequences = make([]u64, erasedCount, allocator)
	for &sequence, index in removal.erasedSequences {
		sequence = endian.unchecked_get_u64le(rest[8 * index:])
	}
	return removal, true
}

// How far the file is complete (design 6.3): the client is finished with every item of the
// conversation up to changeID, except for what it left behind. The body of a cursor record
// (kind 4):
//
//   0   16  historyID, which the numbers belong to
//   16  16  fileID, of the file this was written for
//   32  8   change number of the cursor
//   40  4   p = number of entries left behind
//   44  4   q = number of chains that moved since the last cursor record; 0 before F3
//   48  44p sender's user ID (8), epoch (8), chain ID (16), first change number (8), count (4);
//           sender, epoch and chain are zero in a direct conversation, and in a room for the entry
//           that stands for every chain there was no room for (MESSAGE_CACHE_LEFT_BEHIND_MAX)
//   ..  36q sender's user ID (8), epoch (8), chain ID (16), next index (4)
//
// It comes after what it covers, in the same append, and the last one counts. In a file with
// another ID it says nothing: a build from before cursors, which finds a damaged part and writes
// the file anew without it, copies the record as one of a kind that it does not know.
MessageCacheCursor :: struct {
	historyID:  common.HistoryID,
	changeID:   int,
	leftBehind: []MessageCacheLeftBehind,
}

// Items of one sender chain that this device gave up on, although a key that comes late might
// open them. Every one is at or below the cursor.
MessageCacheLeftBehind :: struct {
	senderUserID:  int,
	epoch:         int,
	chainID:       common.ChainID,
	firstChangeID: int,
	count:         int,
}

// Chains with an entry of their own; one more stands for all others.
MESSAGE_CACHE_LEFT_BEHIND_MAX :: 1000

@(private = "file")
MESSAGE_CACHE_CURSOR_FIXED_SIZE :: 48
@(private = "file")
MESSAGE_CACHE_LEFT_BEHIND_SIZE :: 44
@(private = "file")
MESSAGE_CACHE_CHAIN_INDEX_SIZE :: 36

messageCacheAppendCursorBody :: proc(
	out: ^[dynamic]u8,
	cursor: MessageCacheCursor,
	fileID: MessageCacheFileID,
) {
	historyID, fileID := cursor.historyID, fileID
	fixed: [MESSAGE_CACHE_CURSOR_FIXED_SIZE]u8
	copy(fixed[:], historyID[:])
	copy(fixed[16:], fileID[:])
	endian.unchecked_put_u64le(fixed[32:], u64(cursor.changeID))
	endian.unchecked_put_u32le(fixed[40:], u32(len(cursor.leftBehind)))
	append(out, ..fixed[:])
	for entry in cursor.leftBehind {
		entry := entry
		encoded: [MESSAGE_CACHE_LEFT_BEHIND_SIZE]u8
		endian.unchecked_put_u64le(encoded[0:], u64(entry.senderUserID))
		endian.unchecked_put_u64le(encoded[8:], u64(entry.epoch))
		copy(encoded[16:], entry.chainID[:])
		endian.unchecked_put_u64le(encoded[32:], u64(entry.firstChangeID))
		endian.unchecked_put_u32le(encoded[40:], u32(min(entry.count, int(max(u32)))))
		append(out, ..encoded[:])
	}
}

// Reads a cursor record's body in the file fileID; the list is allocated (allocator). False for one
// that was written for another file, or says something it cannot mean, which is as good as none.
messageCacheReadCursorBody :: proc(
	body: []u8,
	fileID: MessageCacheFileID,
	allocator := context.temp_allocator,
) -> (
	cursor: MessageCacheCursor,
	ok: bool,
) {
	fileID := fileID
	if len(body) < MESSAGE_CACHE_CURSOR_FIXED_SIZE || !slice.equal(body[16:32], fileID[:]) {
		return {}, false
	}
	copy(cursor.historyID[:], body[:16])
	changeID := endian.unchecked_get_u64le(body[32:])
	leftBehind := int(endian.unchecked_get_u32le(body[40:]))
	chains := int(endian.unchecked_get_u32le(body[44:]))
	rest := body[MESSAGE_CACHE_CURSOR_FIXED_SIZE:]
	if changeID > u64(max(int)) ||
	   len(rest) !=
		   leftBehind * MESSAGE_CACHE_LEFT_BEHIND_SIZE + chains * MESSAGE_CACHE_CHAIN_INDEX_SIZE {
		return {}, false
	}
	cursor.changeID = int(changeID)
	entries := make([]MessageCacheLeftBehind, leftBehind, allocator)
	for &entry, index in entries {
		encoded := rest[index * MESSAGE_CACHE_LEFT_BEHIND_SIZE:]
		entry.senderUserID = int(endian.unchecked_get_u64le(encoded[0:]))
		entry.epoch = int(endian.unchecked_get_u64le(encoded[8:]))
		copy(entry.chainID[:], encoded[16:32])
		entry.firstChangeID = int(endian.unchecked_get_u64le(encoded[32:]))
		entry.count = int(endian.unchecked_get_u32le(encoded[40:]))
		if entry.firstChangeID <= 0 || entry.firstChangeID > cursor.changeID || entry.count == 0 {
			delete(entries, allocator)
			return {}, false
		}
	}
	cursor.leftBehind = entries
	return cursor, true
}

// What the server may be told: everything up to here that this device will ever read is on its
// disk. That stops in front of the first item left behind, which a late key may still open.
messageCacheCursorMark :: proc(cursor: MessageCacheCursor) -> int {
	mark := cursor.changeID
	for entry in cursor.leftBehind {
		mark = min(mark, entry.firstChangeID - 1)
	}
	return mark
}
