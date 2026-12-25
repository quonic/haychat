package common

import crypto_hash "core:crypto/hash"
import "core:crypto/mlkem"

// What a device signs (#86, docs/plan/2026-12-24-multi-device.md, sections 5.4 to 5.6). Key bundles
// use it since protocol 50 (MD2), messages and the envelopes of direct messages since protocol 54
// (MD3, message_signer.odin).
//
// The wrapper. A device signs exactly the bytes that an identity key signs today, with one prefix:
//
//   "haychat-device-sig-v1" || account public key (32) || n u8, 0..DEVICE_LISTS_NAMED_MAX
//     || n * the names of the sender's newest device lists (16 each), in ascending order
//     || the bytes signed today, their own label first
//
//   Next to the signature travel the device's tag and the names. A reader who has not seen a named
//   list learns from it that there is one, so a server cannot hide a removal from anybody who has
//   heard from the account since. What a removed device names counts for nothing: whoever has its
//   key could name lists that do not exist, and the readers would wait for them for ever. n = 0 is
//   for accounts without a list: valid only from the account key itself, and only while the reader
//   knows no list that removes its entry.
//
// Encryption key bundle, version 3 (one per device): the wrapper over
//
//   "haychat-e2ee-encryption-key-v3" || serverIdentityPublicKey (32) || encryptionPublicKey (32)
//     || kemAlgorithm (1) || SHA-256(kemPublicKey) (32) || createdAtUnixSeconds (u64)
//
//   135 bytes. It names the ML-KEM key by its hash, which is all a pin keeps of it. Account, device
//   and lists are covered by the wrapper.
//
// Encryption key digest, version 2 (one per account): what a client compares at sign-in instead of
// fetching every bundle. It proves nothing. SHA-256 over
//
//   "haychat-e2ee-key-digest-v2" || account public key (32)
//     || n u16 || n * device entry (48, as in a device list), the merged ones by device key
//     || m u8  || m * encryptionKeyBundleDigest (32) of each device that counts and has a bundle,
//                 by device key; the bundle's identityPublicKey in it is the device's key
//
// The additional data of key envelopes, version 2 (section 18.2, D35, D42): the fields of version 1
// under new labels, then logHash (32), the hash of the member log entry at the envelope's epoch,
// and for room keys the key of the device whose chain it is (32). A reader checks the signature
// with the hash that was sent and only then compares it with its own log, so it can tell another
// log from a damaged envelope.
//
//   "haychat-room-key-v2"          155 bytes (RoomKeyAADFields)
//   "haychat-room-key-forward-v2"  179 bytes (RoomKeyForwardAADFields)
//   "haychat-voice-key-v2"         136 bytes (VoiceKeyAADFields)

DEVICE_SIGNATURE_DOMAIN :: "haychat-device-sig-v1"
ENCRYPTION_KEY_BUNDLE_V3_DOMAIN :: "haychat-e2ee-encryption-key-v3"
ENCRYPTION_KEY_DIGEST_V2_DOMAIN :: "haychat-e2ee-key-digest-v2"
ROOM_KEY_V2_AAD_DOMAIN :: "haychat-room-key-v2"
ROOM_KEY_FORWARD_V2_AAD_DOMAIN :: "haychat-room-key-forward-v2"
VOICE_KEY_V2_AAD_DOMAIN :: "haychat-voice-key-v2"

DEVICE_SIGNATURE_PREFIX_MAX_BYTES :: len(DEVICE_SIGNATURE_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE +
	1 + DEVICE_LISTS_NAMED_MAX * DEVICE_LIST_NAME_SIZE
// The most that is signed today: a domain, an AAD and an envelope core (E2EE_SIGNED_BYTES_MAX).
DEVICE_SIGNED_BYTES_MAX :: DEVICE_SIGNATURE_PREFIX_MAX_BYTES + 32 + E2EE_AAD_MAX_BYTES +
	SEALED_ENVELOPE_CORE_MAX_BYTES

// The names in one signature: names[:count], ascending (KnownDeviceLists_names).
DeviceListNames :: struct {
	names: [DEVICE_LISTS_NAMED_MAX]DeviceListName,
	count: int,
}

// What travels next to a device's signature.
DeviceSignature :: struct {
	tag:       DeviceTag,
	lists:     DeviceListNames,
	signature: SignatureBytes,
}

// The results of verifyDeviceSignature. They are checked in this order, and the first that applies
// is the result.
DeviceSignatureResult :: enum u8 {
	// More than DEVICE_LISTS_NAMED_MAX names, or not in ascending order. Refused.
	BadFormat,
	// No list named, and the key is not the account key. Refused.
	NoListAllowed,
	// The tag fits no device of the merged lists. If a named list is missing
	// (KnownDeviceLists_missing), the caller fetches it and checks again; if it is still so then,
	// or if none was missing, refused.
	UnknownDevice,
	// Refused.
	BadSignature,
	// The signature fits and is the account key's own, but a known list has removed the account
	// key's entry: the account is locked, and its computers sign with other keys now (section 4.2).
	// Everything from before the lock is signed like this, so it is shown, and only a quiet note
	// says that such a signature proves less. New messages are refused. Bundles are too.
	AccountKeyRemoved,
	// The signature fits, but the device was removed: refused if new, marked if old (section 5.5).
	// This is final, whatever lists it names, so nobody fetches them or waits for them. A wait that
	// has begun ends when every device that gave the name is known to be removed.
	RemovedDevice,
	// The signature fits, but a named list is missing (KnownDeviceLists_missing): nothing goes to
	// or from the account until it is there (section 5.5).
	WaitingForLists,
	Valid,
}

// The names must be ascending, without repeats and at most DEVICE_LISTS_NAMED_MAX.
deviceListNamesAreValid :: proc(names: []DeviceListName) -> bool {
	if len(names) > DEVICE_LISTS_NAMED_MAX {
		return false
	}
	for index in 1 ..< len(names) {
		if !deviceListNameIsBefore(names[index - 1], names[index]) {
			return false
		}
	}
	return true
}

// Signs with a device's key for its account. parts together are the bytes signed today, their own
// label first. False if the names are not valid, if there are none and the device's key is not the
// account key, or if parts are longer than anything signed today.
signWithDevice :: proc(
	devicePrivateKey: IdentityPrivateKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	lists: DeviceListNames,
	parts: ..[]u8,
) -> (
	signed: DeviceSignature,
	ok: bool,
) {
	lists := lists
	deviceKey := identityPublicKeyFromPrivateKey(devicePrivateKey) or_return
	if lists.count < 0 ||
	   lists.count > DEVICE_LISTS_NAMED_MAX ||
	   !deviceListNamesAreValid(lists.names[:lists.count]) ||
	   (lists.count == 0 && deviceKey != accountKey) {
		return {}, false
	}
	buffer: [DEVICE_SIGNED_BYTES_MAX]u8
	body := makeDeviceSignedBytes(accountKey, lists.names[:lists.count], parts, buffer[:]) or_return
	signed.signature = signBytes(devicePrivateKey, body) or_return
	signed.tag = deviceTag(DevicePublicKeyBytes(deviceKey))
	signed.lists = lists
	return signed, true
}

// Checks a signature that names its device by tag against what the reader knows of the account.
// device is the one that signed, from BadSignature on.
verifyDeviceSignature :: proc(
	known: ^KnownDeviceLists,
	tag: DeviceTag,
	names: []DeviceListName,
	signature: SignatureBytes,
	parts: ..[]u8,
) -> (
	result: DeviceSignatureResult,
	device: DeviceEntry,
) {
	device, result = findSigningDevice(known, tag, names)
	if result != .Valid {
		return result, device
	}
	if !verifyWithDeviceKey(device.deviceKey, known.accountKey, names, signature, ..parts) {
		return .BadSignature, device
	}
	return judgeSigningDevice(known, device, names), device
}

// The first half of verifyDeviceSignature: the device whose signature has to fit, with Valid, or
// what is wrong already.
findSigningDevice :: proc(
	known: ^KnownDeviceLists,
	tag: DeviceTag,
	names: []DeviceListName,
) -> (
	device: DeviceEntry,
	result: DeviceSignatureResult,
) {
	if !deviceListNamesAreValid(names) {
		return {}, .BadFormat
	}
	found: bool
	device, found = findDeviceByTag(known.accountKey, known.devices[:], tag)
	if len(names) == 0 &&
	   (!found || IdentityPublicKeyBytes(device.deviceKey) != known.accountKey) {
		// Only the account key itself, and not another device that has its tag and comes before it.
		return {}, .NoListAllowed
	}
	if !found {
		return {}, .UnknownDevice
	}
	return device, .Valid
}

// The second half: the signature by device fits.
judgeSigningDevice :: proc(
	known: ^KnownDeviceLists,
	device: DeviceEntry,
	names: []DeviceListName,
) -> DeviceSignatureResult {
	if device.removedAt != 0 {
		isAccountKey := IdentityPublicKeyBytes(device.deviceKey) == known.accountKey
		return isAccountKey ? .AccountKeyRemoved : .RemovedDevice
	}
	if KnownDeviceLists_missing(known, names).count > 0 {
		return .WaitingForLists
	}
	return .Valid
}

// The signature alone, by a device key that the caller already has.
verifyWithDeviceKey :: proc(
	deviceKey: DevicePublicKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	names: []DeviceListName,
	signature: SignatureBytes,
	parts: ..[]u8,
) -> bool {
	buffer: [DEVICE_SIGNED_BYTES_MAX]u8
	body, ok := makeDeviceSignedBytes(accountKey, names, parts, buffer[:])
	return ok && verifySignature(IdentityPublicKeyBytes(deviceKey), body, signature)
}

@(private = "file")
makeDeviceSignedBytes :: proc(
	accountKey: IdentityPublicKeyBytes,
	names: []DeviceListName,
	parts: [][]u8,
	buffer: []u8,
) -> (
	body: []u8,
	ok: bool,
) {
	total := DEVICE_SIGNATURE_PREFIX_MAX_BYTES
	for part in parts {
		total += len(part)
	}
	if total > len(buffer) || !deviceListNamesAreValid(names) {
		return nil, false
	}
	accountKey := accountKey
	writer := e2eeWriter(buffer)
	e2eeWriteString(&writer, DEVICE_SIGNATURE_DOMAIN)
	e2eeWriteBytes(&writer, accountKey[:])
	e2eeWriteU8(&writer, u8(len(names)))
	for name in names {
		name := name
		e2eeWriteBytes(&writer, name[:])
	}
	for part in parts {
		e2eeWriteBytes(&writer, part)
	}
	return buffer[:writer.offset], true
}

// ---------------------------------------------------------------------------------------------
// Encryption key bundle, version 3.

DEVICE_KEY_BUNDLE_SIGNED_SIZE :: len(ENCRYPTION_KEY_BUNDLE_V3_DOMAIN) +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE + ENCRYPTION_PUBLIC_KEY_SIZE + 1 + KEM_PUBLIC_KEY_DIGEST_SIZE + 8
DeviceKeyBundleSignedBytes :: [DEVICE_KEY_BUNDLE_SIGNED_SIZE]u8

// One device's encryption keys. The account and the server are not fields: the reader knows them.
DeviceKeyBundle :: struct {
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemAlgorithm:        KEMAlgorithm,
	kemPublicKey:        KEMPublicKeyBytes,
	createdAt:           u64,
	signed:              DeviceSignature,
}

// The bytes inside the wrapper. They need no ML-KEM key, only its hash, so a client can check a
// stored signature again from its pin.
makeDeviceKeyBundleSignedBytes :: proc(
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemAlgorithm: KEMAlgorithm,
	kemDigest: KEMPublicKeyDigest,
	createdAt: u64,
) -> DeviceKeyBundleSignedBytes {
	serverCopy := serverIdentityPublicKey
	encryptionCopy := encryptionPublicKey
	kemDigestCopy := kemDigest
	signed: DeviceKeyBundleSignedBytes
	writer := e2eeWriter(signed[:])
	e2eeWriteString(&writer, ENCRYPTION_KEY_BUNDLE_V3_DOMAIN)
	e2eeWriteBytes(&writer, serverCopy[:])
	e2eeWriteBytes(&writer, encryptionCopy[:])
	e2eeWriteU8(&writer, u8(kemAlgorithm))
	e2eeWriteBytes(&writer, kemDigestCopy[:])
	e2eeWriteU64(&writer, createdAt)
	return signed
}

// Signs a device's bundle for one server. Both keys are checked first, as in
// signEncryptionKeyBundle.
signDeviceKeyBundle :: proc(
	devicePrivateKey: IdentityPrivateKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	lists: DeviceListNames,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemPublicKey: KEMPublicKeyBytes,
	createdAt: u64,
) -> (
	bundle: DeviceKeyBundle,
	err: EncryptionKeyBundleError,
) {
	bundle = DeviceKeyBundle {
		encryptionPublicKey = encryptionPublicKey,
		kemAlgorithm        = .MLKEM768,
		kemPublicKey        = kemPublicKey,
		createdAt           = createdAt,
	}
	if keyErr := checkDeviceKeyBundleKeys(&bundle); keyErr != .None {
		return {}, keyErr
	}
	body := makeDeviceKeyBundleSignedBytes(
		serverIdentityPublicKey,
		encryptionPublicKey,
		.MLKEM768,
		kemPublicKeyDigest(kemPublicKey),
		createdAt,
	)
	signed, ok := signWithDevice(devicePrivateKey, accountKey, lists, body[:])
	if !ok {
		return {}, .SigningFailed
	}
	bundle.signed = signed
	return bundle, .None
}

// signDeviceKeyBundle with the ML-KEM key that a profile's seed makes.
signDeviceKeyBundleFromSeed :: proc(
	devicePrivateKey: IdentityPrivateKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	lists: DeviceListNames,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemSeed: KEMSeedBytes,
	createdAt: u64,
) -> (
	DeviceKeyBundle,
	EncryptionKeyBundleError,
) {
	decapsulationKey: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&decapsulationKey)
	kemPublicKey, ok := kemKeyPairFromSeed(kemSeed, &decapsulationKey)
	if !ok {
		return {}, .BadKEMPublicKey
	}
	return signDeviceKeyBundle(
		devicePrivateKey,
		accountKey,
		lists,
		serverIdentityPublicKey,
		encryptionPublicKey,
		kemPublicKey,
		createdAt,
	)
}

// Checks the keys and then the signature. Without an error of the keys, result says what the
// signature is worth. Valid alone is not enough to seal to the bundle, because a sixth active
// device can sign as well: the device also has to be one of activeDevices, and after a removal
// KnownDeviceLists_coverRemovals has to hold for the lists that the bundle names.
checkDeviceKeyBundle :: proc(
	bundle: ^DeviceKeyBundle,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	known: ^KnownDeviceLists,
) -> (
	result: DeviceSignatureResult,
	device: DeviceEntry,
	err: EncryptionKeyBundleError,
) {
	checkDeviceKeyBundleKeys(bundle) or_return
	lists := &bundle.signed.lists
	if lists.count < 0 || lists.count > DEVICE_LISTS_NAMED_MAX {
		return .BadFormat, {}, .BadSignature
	}
	body := makeDeviceKeyBundleSignedBytes(
		serverIdentityPublicKey,
		bundle.encryptionPublicKey,
		bundle.kemAlgorithm,
		kemPublicKeyDigest(bundle.kemPublicKey),
		bundle.createdAt,
	)
	result, device = verifyDeviceSignature(
		known,
		bundle.signed.tag,
		lists.names[:lists.count],
		bundle.signed.signature,
		body[:],
	)
	#partial switch result {
	case .BadFormat, .NoListAllowed, .BadSignature:
		return result, device, .BadSignature
	}
	return result, device, .None
}

// Checks a bundle that has to be of one device, whose key the reader has: the server for the device
// of a session. Whether that device counts and whether the lists are known is not looked at.
checkDeviceKeyBundleOf :: proc(
	bundle: ^DeviceKeyBundle,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	accountKey: IdentityPublicKeyBytes,
	deviceKey: DevicePublicKeyBytes,
) -> EncryptionKeyBundleError {
	checkDeviceKeyBundleKeys(bundle) or_return
	lists := &bundle.signed.lists
	if bundle.signed.tag != deviceTag(deviceKey) ||
	   lists.count < 0 ||
	   lists.count > DEVICE_LISTS_NAMED_MAX ||
	   (lists.count == 0 && IdentityPublicKeyBytes(deviceKey) != accountKey) {
		return .BadSignature
	}
	body := makeDeviceKeyBundleSignedBytes(
		serverIdentityPublicKey,
		bundle.encryptionPublicKey,
		bundle.kemAlgorithm,
		kemPublicKeyDigest(bundle.kemPublicKey),
		bundle.createdAt,
	)
	valid := verifyWithDeviceKey(
		deviceKey,
		accountKey,
		lists.names[:lists.count],
		bundle.signed.signature,
		body[:],
	)
	return valid ? .None : .BadSignature
}

@(private = "file")
checkDeviceKeyBundleKeys :: proc(bundle: ^DeviceKeyBundle) -> EncryptionKeyBundleError {
	if !encryptionPublicKeyIsValid(bundle.encryptionPublicKey) {
		return .BadEncryptionKey
	}
	if bundle.kemAlgorithm != .MLKEM768 {
		return .UnsupportedKEMAlgorithm
	}
	if !kemPublicKeyIsValid(bundle.kemAlgorithm, bundle.kemPublicKey) {
		return .BadKEMPublicKey
	}
	return .None
}

// ---------------------------------------------------------------------------------------------
// Encryption key digest, version 2.

// One device's bundle in the account's digest: encryptionKeyBundleDigest with the device's key in
// the place of the identity key.
DeviceBundleDigest :: struct {
	deviceKey: DevicePublicKeyBytes,
	digest:    EncryptionKeyBundleDigest,
}

// The digest of everything a client keeps of an account: its merged devices and the bundles of
// those that count. bundles may be in any order and may hold others, which are left out.
accountKeyDigest :: proc(
	accountKey: IdentityPublicKeyBytes,
	devices: []DeviceEntry,
	bundles: []DeviceBundleDigest,
) -> EncryptionKeyBundleDigest {
	assert(len(devices) <= DEVICES_EVER_MAX, "more devices than an account can have")
	accountKey := accountKey
	input: [len(ENCRYPTION_KEY_DIGEST_V2_DOMAIN) +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE +
	2 +
	DEVICES_EVER_MAX * DEVICE_ENTRY_SIZE +
	1 +
	DEVICES_ACTIVE_MAX * size_of(EncryptionKeyBundleDigest)]u8
	writer := e2eeWriter(input[:])
	e2eeWriteString(&writer, ENCRYPTION_KEY_DIGEST_V2_DOMAIN)
	e2eeWriteBytes(&writer, accountKey[:])
	e2eeWriteU16(&writer, u16(len(devices)))
	for device in devices {
		writeDeviceEntry(&writer, device)
	}
	countOffset := writer.offset
	e2eeWriteU8(&writer, 0)
	activeBuffer: [DEVICES_ACTIVE_MAX]DeviceEntry
	for device in activeDevices(accountKey, devices, &activeBuffer) {
		for bundle in bundles {
			if bundle.deviceKey == device.deviceKey {
				digest := bundle.digest
				e2eeWriteBytes(&writer, digest[:])
				input[countOffset] += 1
				break
			}
		}
	}
	digest: EncryptionKeyBundleDigest
	crypto_hash.hash_bytes_to_buffer(.SHA256, input[:writer.offset], digest[:])
	return digest
}

// ---------------------------------------------------------------------------------------------
// The additional data of key envelopes, version 2.

ROOM_KEY_V2_AAD_SIZE :: ROOM_KEY_AAD_SIZE + ROOM_LOG_HASH_SIZE + AUTH_IDENTITY_PUBLIC_KEY_SIZE
ROOM_KEY_FORWARD_V2_AAD_SIZE :: ROOM_KEY_FORWARD_AAD_SIZE + ROOM_LOG_HASH_SIZE +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE
VOICE_KEY_V2_AAD_SIZE :: VOICE_KEY_AAD_SIZE + ROOM_LOG_HASH_SIZE
RoomKeyV2AAD :: [ROOM_KEY_V2_AAD_SIZE]u8
RoomKeyForwardV2AAD :: [ROOM_KEY_FORWARD_V2_AAD_SIZE]u8
VoiceKeyV2AAD :: [VOICE_KEY_V2_AAD_SIZE]u8

#assert(ROOM_KEY_FORWARD_V2_AAD_SIZE <= E2EE_AAD_MAX_BYTES)

makeRoomKeyV2AAD :: proc(fields: RoomKeyAADFields) -> (aad: RoomKeyV2AAD) {
	fields := fields
	older := makeRoomKeyAAD(fields)
	writeKeyAADV2(
		aad[:],
		ROOM_KEY_V2_AAD_DOMAIN,
		older[len(ROOM_KEY_AAD_DOMAIN):],
		fields.logHash[:],
		fields.chainDeviceKey[:],
	)
	return aad
}

makeRoomKeyForwardV2AAD :: proc(fields: RoomKeyForwardAADFields) -> (aad: RoomKeyForwardV2AAD) {
	fields := fields
	older := makeRoomKeyForwardAAD(fields)
	writeKeyAADV2(
		aad[:],
		ROOM_KEY_FORWARD_V2_AAD_DOMAIN,
		older[len(ROOM_KEY_FORWARD_AAD_DOMAIN):],
		fields.logHash[:],
		fields.chainDeviceKey[:],
	)
	return aad
}

makeVoiceKeyV2AAD :: proc(fields: VoiceKeyAADFields) -> (aad: VoiceKeyV2AAD) {
	fields := fields
	older := makeVoiceKeyAAD(fields)
	writeKeyAADV2(
		aad[:],
		VOICE_KEY_V2_AAD_DOMAIN,
		older[len(VOICE_KEY_AAD_DOMAIN):],
		fields.logHash[:],
	)
	return aad
}

// The additional data of a key envelope in the form that its fields say: version 2 if they name a
// log entry, otherwise the one from before protocol 55. Nobody can pass one off as the other, since
// the labels differ. For new envelopes the server takes only version 2, and so do clients for voice
// keys, which nobody stores.
writeRoomKeyAAD :: proc(fields: RoomKeyAADFields, buffer: ^E2EEAADBuffer) -> []u8 {
	if fields.logHash == {} {
		aad := makeRoomKeyAAD(fields)
		return buffer[:copy(buffer[:], aad[:])]
	}
	aad := makeRoomKeyV2AAD(fields)
	return buffer[:copy(buffer[:], aad[:])]
}

writeRoomKeyForwardAAD :: proc(
	fields: RoomKeyForwardAADFields,
	buffer: ^E2EEAADBuffer,
) -> []u8 {
	if fields.logHash == {} {
		aad := makeRoomKeyForwardAAD(fields)
		return buffer[:copy(buffer[:], aad[:])]
	}
	aad := makeRoomKeyForwardV2AAD(fields)
	return buffer[:copy(buffer[:], aad[:])]
}

writeVoiceKeyAAD :: proc(fields: VoiceKeyAADFields, buffer: ^E2EEAADBuffer) -> []u8 {
	if fields.logHash == {} {
		aad := makeVoiceKeyAAD(fields)
		return buffer[:copy(buffer[:], aad[:])]
	}
	aad := makeVoiceKeyV2AAD(fields)
	return buffer[:copy(buffer[:], aad[:])]
}

// domain || the fields of version 1 || what is new.
@(private = "file")
writeKeyAADV2 :: proc(aad: []u8, domain: string, fields: []u8, added: ..[]u8) {
	writer := e2eeWriter(aad)
	e2eeWriteString(&writer, domain)
	e2eeWriteBytes(&writer, fields)
	for bytes in added {
		e2eeWriteBytes(&writer, bytes)
	}
	assert(writer.offset == len(aad), "key envelope AAD size mismatch")
}
