package common

// Direct messages for several devices (#86 package MD3, protocol 54,
// docs/plan/2026-12-24-multi-device.md, section 7.2).
//
// A sealed direct message goes up whole: the core and one wrap for every active device of both
// accounts, the sender's own included. The server stores the core and the wraps apart, and hands
// each device the core with that device's own wrap, live and in every page. A message from before
// protocol 54 is stored and handed out in one piece, without that part.
//
// Whom a message is sealed for is the sender's decision alone, from device lists that it checked
// itself. The server compares the wraps with the keys that it has of both accounts' active devices.
// If one is missing or outdated, it stores nothing and says whose (ServerSealRefused); the sender
// fetches the keys, checks them as always and seals again. A key that it leaves out on purpose, for
// instance of a device whose removal it knows and the server does not, it names in the request
// (leftOutKeys), and the server takes the message without it. The names are not stored and nobody
// else hears of them.

// One device's part of a sealed direct message or edit, as it travels: the position of its wrap in
// the envelope (u16, little-endian), the wrap (ENVELOPE_V3_WRAP_SIZE) and the hashes from there to
// the root in the core. Empty for a message in one piece, and for one that has no wrap for this
// device: it was written before the device had a key here, or its sender left the device out.
DIRECT_MESSAGE_WRAP_MAX_BYTES :: 2 + ENVELOPE_V3_WRAP_SIZE + ENVELOPE_V3_PATH_MAX_BYTES

// As the opening procedures take it (borrowed). They refuse one that is too short or too long.
directMessageOwnWrap :: proc(data: []u8) -> EnvelopeRecipientWrap {
	if len(data) == 0 {
		return {}
	}
	if len(data) < 2 + ENVELOPE_V3_WRAP_SIZE {
		return {wrap = data} // no wrap has this size
	}
	return EnvelopeRecipientWrap {
		wrap = data[2:][:ENVELOPE_V3_WRAP_SIZE],
		position = int(data[0]) | int(data[1]) << 8,
		path = data[2 + ENVELOPE_V3_WRAP_SIZE:],
	}
}

// The part (owned) of the device whose wrap is at position in a whole version 3 envelope's wraps,
// nil without such a wrap.
directMessageWrapAt :: proc(
	wraps: []u8,
	position: int,
	allocator := context.allocator,
) -> []u8 {
	count := len(wraps) / ENVELOPE_V3_WRAP_SIZE
	if count == 0 || count > SEALED_ENVELOPE_MAX_WRAPS || position < 0 || position >= count {
		return nil
	}
	leaves: [SEALED_ENVELOPE_MAX_WRAPS * ENVELOPE_TREE_HASH_SIZE]u8
	hashes := leaves[:count * ENVELOPE_TREE_HASH_SIZE]
	envelopeV3LeafHashes(wraps[:count * ENVELOPE_V3_WRAP_SIZE], hashes)
	wrap := wraps[position * ENVELOPE_V3_WRAP_SIZE:][:ENVELOPE_V3_WRAP_SIZE]
	return directMessageWrapFromHashes(wrap, position, hashes, allocator)
}

// The same from what the server stores: the wrap and all of the envelope's leaf hashes.
directMessageWrapFromHashes :: proc(
	wrap: []u8,
	position: int,
	hashes: []u8,
	allocator := context.allocator,
) -> []u8 {
	tree: EnvelopeTree
	if len(wrap) != ENVELOPE_V3_WRAP_SIZE ||
	   !EnvelopeTree_build(&tree, hashes) ||
	   position < 0 ||
	   position >= tree.count {
		return nil
	}
	buffer: [ENVELOPE_V3_PATH_MAX_BYTES]u8
	path := EnvelopeTree_path(&tree, position, &buffer)
	data := make([]u8, 2 + len(wrap) + len(path), allocator)
	data[0], data[1] = u8(position), u8(position >> 8)
	copy(data[2:], wrap)
	copy(data[2 + len(wrap):], path)
	return data
}

// The most keys that a sealed direct message can leave out: those of every active device of both
// accounts.
DIRECT_MESSAGE_LEFT_OUT_KEYS_MAX :: 2 * DEVICES_ACTIVE_MAX

// ClientHeldKeys: the names of older encryption keys of this account that the device still has and
// opens messages with, for instance from a key backup. For a message that has no wrap for the
// device itself the server then hands it one that was made for such a key. It replaces what the
// session sent before, is good until the session ends, and has no answer. A wrap is of no use
// without the key, so claiming one gives nothing away.
ClientHeldKeysPayload :: struct {
	keyIds: [dynamic]EncryptionKeyID,
}

ClientHeldKeysPayload_deinit :: proc(payload: ^ClientHeldKeysPayload) {
	delete(payload.keyIds)
	payload.keyIds = nil
}

// A device keeps every older key. It gets a new one when another device of the account is removed
// or when it becomes a device itself, so an account can have no more of them than this. A client
// that has more, from two profiles that became one, names the newest.
HELD_KEYS_MAX :: 2 * DEVICES_EVER_MAX

HELD_KEYS_INVALID_MESSAGE :: "Invalid list of older encryption keys"

// The refusal of a message, an edit or a delete whose signature names a device list that the server
// does not have, or names none although the server knows some of the account. The client asks for
// its own account's keys again, which brings the lists that it lacks and says which ones it has to
// upload, and gives the message back to its draft (State_ownListsRefused).
MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE :: "Unknown device list"

// What the database says of the device and the lists in a signature: DATABASE_SIGNER_* in the
// server.
MessageSignerVerdict :: enum u8 {
	Known,
	// A list is named that the server does not have, or none although the account has some: the
	// device and the server have to tell each other first.
	UnknownList,
	// The device does not count (any more).
	Refused,
}

// ── Database IPC (server router ↔ database worker) ───────────────────────────────────────

// The device that a page is for: its key, and the older keys it holds (owned).
MessageReaderDevice :: struct {
	deviceKey: DevicePublicKeyBytes,
	heldKeys:  [dynamic]EncryptionKeyID,
}

MessageReaderDevice_deinit :: proc(reader: ^MessageReaderDevice) {
	delete(reader.heldKeys)
	reader.heldKeys = nil
}

// What one device of one of the two accounts gets of a stored message or edit (ownWrap, owned).
DirectMessageDeviceWrap :: struct {
	userId:    int,
	deviceKey: DevicePublicKeyBytes,
	ownWrap:   []u8,
}

DirectMessageDeviceWraps_deinit :: proc(wraps: ^[dynamic]DirectMessageDeviceWrap) {
	for wrap in wraps {
		delete(wrap.ownWrap)
	}
	delete(wraps^)
	wraps^ = nil
}

// The device's part (borrowed), nil when it has none.
directMessageWrapOf :: proc(
	wraps: []DirectMessageDeviceWrap,
	userID: int,
	deviceKey: DevicePublicKeyBytes,
) -> []u8 {
	for wrap in wraps {
		if wrap.userId == userID && wrap.deviceKey == deviceKey {
			return wrap.ownWrap
		}
	}
	return nil
}
