package client

import "../common"
import "core:crypto/mlkem"
import "core:slice"

// What this profile pinned of one account on one server (e2ee-design.md 3.4, and since protocol 50
// docs/plan/2026-12-24-multi-device.md, 5.6): its account key, whether the user compared safety
// numbers, what is known of its device lists, and the encryption keys of each of its devices.
//
// - "Verified" belongs to the account key. Only that key can add a device, and only a device on its
//   lists can sign an encryption key. So neither a new device nor a new encryption key takes it
//   away, and no notice is shown for one.
// - Every bundle is judged against the one that is pinned for the same device: other keys with a
//   createdAt that is not newer are refused, so a server cannot bring back a key from before a
//   change.
// - A removal is final. It drops the device's keys, and the other devices' keys are used only once
//   their signatures name lists that contain the removal (common.KnownDeviceLists_coverRemovals).
// - Whoever learns of a list that is not here yet waits for it, also after a restart, and nothing
//   is sealed to the account meanwhile (KeyPin.awaited).
// - This account has a pin like any other as soon as it has a device list (State_ownPin): that is
//   where its own other devices and their keys are.

// How many lists one device can make this client wait for. An account has a few newest lists at a
// time, so only a device that names lists which do not exist gets there.
KEY_PIN_AWAITED_PER_DEVICE_MAX :: common.DEVICE_LISTS_SERVED_MAX

// One device's encryption keys.
KeyPinBundle :: struct {
	deviceKey:           common.DevicePublicKeyBytes,
	encryptionPublicKey: common.EncryptionPublicKeyBytes,
	createdAt:           u64,
	// Protocol 39: the ML-KEM key's algorithm and SHA-256 digest. None for a bundle from before it,
	// which has no digest.
	kemAlgorithm:        common.KEMAlgorithm,
	kemDigest:           common.KEMPublicKeyDigest,
	// The lists that the bundle's signature names.
	lists:               common.DeviceListNames,
	// In memory only, and owned: the ML-KEM key itself, parsed once from a fetched bundle whose key
	// hashes to kemDigest. Nil until then, also after a start. Whoever seals to the account fetches
	// it first (blockReason Pending).
	kemKey:              ^mlkem.Encapsulation_Key,
	// In memory only: the server's last complete answer did not have a bundle of this device,
	// for instance because its key is from before a removal. It would refuse what is sealed to
	// one, so the device gets nothing until it is there again.
	notServed:           bool,
}

// A list that a device named and that is not here. The wait for a name ends when the list is here,
// or when every device that named it is known to be removed (section 5.5).
KeyPinAwaitedList :: struct {
	name:      common.DeviceListName,
	deviceKey: common.DevicePublicKeyBytes,
}

// The lists are owned (KeyPin_deinit). known.accountKey is the pinned account key.
KeyPin :: struct {
	userID:       int,
	verified:     bool, // The numbers were compared on this computer; see KeyPin_isVerified
	firstSeen:    i64, // Unix seconds
	// When the key backup was made that this pin came with, 0 without one or once something that
	// the account signed later has come. Until then the user is told that this computer may not
	// know of a device that was removed since (State_contactHeard).
	restoredFrom: i64,
	// The user accepted this account key here in place of another one. The account's other devices
	// are told, so that none of them takes it for the first key it hears of.
	keyChanged:   bool,
	// Until when the server has said all that it knows of the account, 0 for never, and which
	// devices this computer heard of although they are dated from before that
	// (keystore_pin_heard.odin).
	heardAt:      i64, // Unix seconds
	heardLate:    [dynamic]KeyPinHeardLate,
	// Where the line stands about the device that took the account key's place, 0 for none
	// (KeyPin_noteReplaced).
	replacedAt:   i64, // Unix seconds
	// In memory only: it said so in this session, and tells of every change since.
	isCurrent:    bool,
	// What the account's other devices said of this account key (keystore_pin_sources.odin).
	sources:      [dynamic]KeyPinSource,
	known:        common.KnownDeviceLists,
	bundles:      [dynamic]KeyPinBundle, // one per device at most
	awaited:      [dynamic]KeyPinAwaitedList,
}

KeyPin_init :: proc(
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
	firstSeen: i64 = 0,
) -> KeyPin {
	return KeyPin {
		userID = userID,
		firstSeen = firstSeen,
		known = common.KnownDeviceLists_init(accountKey),
	}
}

KeyPin_deinit :: proc(pin: ^KeyPin) {
	KeyPin_forgetKEMKeys(pin)
	common.KnownDeviceLists_deinit(&pin.known)
	delete(pin.sources)
	delete(pin.heardLate)
	delete(pin.bundles)
	delete(pin.awaited)
	pin^ = {}
}

// A copy without what is in memory only.
KeyPin_clone :: proc(pin: KeyPin) -> KeyPin {
	clone := pin
	clone.known = common.KnownDeviceLists_clone(pin.known)
	clone.sources = make([dynamic]KeyPinSource, 0, len(pin.sources))
	append(&clone.sources, ..pin.sources[:])
	clone.heardLate = make([dynamic]KeyPinHeardLate, 0, len(pin.heardLate))
	append(&clone.heardLate, ..pin.heardLate[:])
	clone.isCurrent = false
	clone.bundles = make([dynamic]KeyPinBundle, 0, len(pin.bundles))
	for bundle in pin.bundles {
		copied := bundle
		copied.kemKey = nil
		append(&clone.bundles, copied)
	}
	clone.awaited = make([dynamic]KeyPinAwaitedList, 0, len(pin.awaited))
	append(&clone.awaited, ..pin.awaited[:])
	return clone
}

// What a restart does to the ML-KEM keys: only their digests stay. They are public keys, so there
// is nothing to wipe.
KeyPin_forgetKEMKeys :: proc(pin: ^KeyPin) {
	for &bundle in pin.bundles {
		KeyPinBundle_forgetKEMKey(&bundle)
	}
}

@(private = "file")
KeyPinBundle_forgetKEMKey :: proc(bundle: ^KeyPinBundle) {
	free(bundle.kemKey)
	bundle.kemKey = nil
}

// The pinned keys of one device, or nil. Valid until the pin's bundles change.
KeyPin_bundle :: proc(pin: ^KeyPin, deviceKey: common.DevicePublicKeyBytes) -> ^KeyPinBundle {
	for &bundle in pin.bundles {
		if bundle.deviceKey == deviceKey {
			return &bundle
		}
	}
	return nil
}

// Whether the account is known to have published an ML-KEM key: a bundle with one is pinned, or the
// account has a device list, which is newer still.
KeyPin_hasKEM :: proc(pin: KeyPin) -> bool {
	for bundle in pin.bundles {
		if bundle.kemAlgorithm != .None {
			return true
		}
	}
	return len(pin.known.devices) > 0
}

// The bundles that a direct message for the account is sealed to, one for each device that counts
// (common.activeDevices) and in their order, as far as there is one that may be used: it covers
// every removal that is known, and the server has it. A device without one gets no wrap: what is
// written meanwhile stays closed there. They point into the pin.
KeyPin_sealingBundles :: proc(
	pin: ^KeyPin,
	buffer: ^[common.DEVICES_ACTIVE_MAX]^KeyPinBundle,
) -> []^KeyPinBundle {
	count := 0
	devices: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.activeDevices(pin.known.accountKey, pin.known.devices[:], &devices) {
		if bundle := KeyPin_usableBundle(pin, device.deviceKey); bundle != nil {
			buffer[count] = bundle
			count += 1
		}
	}
	return buffer[:count]
}

// The bundle of a device that counts, when it may be used, or nil.
KeyPin_usableBundle :: proc(
	pin: ^KeyPin,
	deviceKey: common.DevicePublicKeyBytes,
) -> ^KeyPinBundle {
	bundle := KeyPin_bundle(pin, deviceKey)
	if bundle == nil || bundle.notServed || !KeyPin_covers(pin, bundle.lists) {
		return nil
	}
	return bundle
}

// Whether the account removed a device and none of the others has published a key since (#86,
// section 10.5): whoever removed it did not write with this account's keys, or the server hides
// them. The account key's own entry does not count, as in KeyPin_covers.
KeyPin_awaitsNewKey :: proc(pin: ^KeyPin) -> bool {
	removed := false
	for device in pin.known.devices {
		removed ||=
			device.removedAt != 0 &&
			device.deviceKey != common.DevicePublicKeyBytes(pin.known.accountKey)
	}
	return removed && KeyPin_sealingBundle(pin) == nil
}

// The bundle that stands for the account where one is enough, or nil if there is none that may be
// used: whether anything can be sealed to the account, and what is shown of its keys. Of several
// the first device's, those whose ML-KEM key is in memory before the others. What is sealed goes to
// every device (KeyPin_sealingBundles, State_roomKeyRecipients).
KeyPin_sealingBundle :: proc(pin: ^KeyPin) -> (found: ^KeyPinBundle) {
	foundDevice: common.DeviceEntry
	devices: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.activeDevices(pin.known.accountKey, pin.known.devices[:], &devices) {
		bundle := KeyPin_usableBundle(pin, device.deviceKey)
		if bundle == nil {
			continue
		}
		loaded := bundle.kemKey != nil
		if found == nil ||
		   (loaded && found.kemKey == nil) ||
		   (loaded == (found.kemKey != nil) && common.deviceEntryIsBefore(device, foundDevice)) {
			found = bundle
			foundDevice = device
		}
	}
	return found
}

// Whether there is a bundle to seal to, and the ML-KEM keys of all of them are in memory.
KeyPin_sealingKeysLoaded :: proc(pin: ^KeyPin) -> bool {
	buffer: [common.DEVICES_ACTIVE_MAX]^KeyPinBundle
	bundles := KeyPin_sealingBundles(pin, &buffer)
	for bundle in bundles {
		if bundle.kemKey == nil {
			return false
		}
	}
	return len(bundles) > 0
}

// The server has every bundle that is pinned: its digest says so.
KeyPin_allServed :: proc(pin: ^KeyPin) {
	for &bundle in pin.bundles {
		bundle.notServed = false
	}
}

// The name of a pinned bundle's encryption key, as a wrap sealed to it carries it. Zero for one
// without an ML-KEM key.
KeyPinBundle_keyID :: proc(bundle: ^KeyPinBundle) -> common.EncryptionKeyID {
	if bundle.kemAlgorithm == .None {
		return {}
	}
	return common.encryptionKeyID(bundle.encryptionPublicKey, bundle.kemDigest)
}

// Whether digest, from ServerUserKeyDigests (protocol 43, #259), is that of an account of which the
// server knows exactly what is pinned: the same merged devices, with the same bundles
// (common.accountKeyDigest). It covers createdAt, so the same keys signed again are fetched once.
// Always false with a bundle from before protocol 39, which has no ML-KEM digest to compare.
KeyPin_matchesDigest :: proc(pin: KeyPin, digest: common.UserKeyDigest) -> bool {
	bundles := make([dynamic]common.DeviceBundleDigest, 0, len(pin.bundles), context.temp_allocator)
	for bundle in pin.bundles {
		if bundle.kemAlgorithm == .None {
			return false
		}
		append(
			&bundles,
			common.DeviceBundleDigest {
				deviceKey = bundle.deviceKey,
				digest = common.encryptionKeyBundleDigest(
					common.IdentityPublicKeyBytes(bundle.deviceKey),
					bundle.encryptionPublicKey,
					bundle.kemAlgorithm,
					bundle.kemDigest,
					bundle.createdAt,
				),
			},
		)
	}
	return len(bundles) > 0 &&
		digest.digest ==
			common.accountKeyDigest(pin.known.accountKey, pin.known.devices[:], bundles[:])
}

// What a bundle whose signature is good means against the one pinned for its device (pure).
E2EEBundleVerdict :: enum u8 {
	New, // None is pinned for the device
	Same, // The pinned keys, perhaps signed again
	Renewed, // Newer keys of the device
	Rollback, // Other keys than the pinned ones, not newer: refused
}

e2eeEvaluateBundle :: proc(
	pinned: ^KeyPinBundle,
	bundle: common.UserKeyBundle,
) -> E2EEBundleVerdict {
	if pinned == nil {
		return .New
	}
	if bundle.encryptionPublicKey == pinned.encryptionPublicKey &&
	   bundle.kemAlgorithm == pinned.kemAlgorithm &&
	   common.kemPublicKeyDigest(bundle.kemPublicKey) == pinned.kemDigest {
		return .Same
	}
	return bundle.createdAt > pinned.createdAt ? .Renewed : .Rollback
}

// What came of one answer about an account.
KeyPinAnswer :: struct {
	// A list or a bundle failed a check, or a bundle was older than the pinned one. The rest of the
	// answer counts all the same: a removal is final, whoever sends it.
	refused:       bool,
	// A bundle is by a device that no known list has.
	unknownDevice: bool,
	learned:       bool, // a list that was not known
	changed:       bool, // the pin has to be saved
	heard:         bool, // KeyPin.heardAt changed, which can be saved later
}

// Takes in what a server says about the pin's account: bundles, whose identityPublicKey has to be
// the pinned account key, and device lists. complete says that these are all the bundles that the
// server has of the account, so the ML-KEM key of any other device is not used until the server has
// its bundle again. fromElsewhere says that the lists are not from the pin's own server, which can
// have ended its session before: then heardAt counts, as in KeyPin_learnFrom.
KeyPin_takeKeys :: proc(
	pin: ^KeyPin,
	serverKey: common.IdentityPublicKeyBytes,
	bundles: []common.UserKeyBundle,
	lists: [][]u8,
	complete: bool,
	fromElsewhere := false,
) -> (
	answer: KeyPinAnswer,
) {
	// Before the lists are learned: otherwise those that a bundle names but that are no longer
	// newest are dropped at once (KnownDeviceLists_hold).
	before := KeyPin_listsInFull(pin^)
	knew := common.KnownDeviceLists_accountKeyIsRemoved(&pin.known)
	devicesBefore := slice.clone(pin.known.devices[:], context.temp_allocator)
	KeyPin_holdLists(pin, bundles)
	for list in lists {
		isNew, err := common.KnownDeviceLists_learn(&pin.known, list)
		if err != .None {
			answer.refused = true
			continue
		}
		answer.learned ||= isNew
	}
	if answer.learned {
		isLive := pin.isCurrent && !fromElsewhere
		known := isLive ? e2eeNowUnix() : pin.heardAt
		KeyPin_noteHeardLate(pin, devicesBefore, known)
		KeyPin_noteReplaced(pin, knew, known)
	}
	served := make([dynamic]common.DevicePublicKeyBytes, 0, len(bundles), context.temp_allocator)
	for &bundle in bundles {
		result, device, err := common.checkUserKeyBundle(&bundle, serverKey, &pin.known)
		if err != .None {
			answer.refused = true
			continue
		}
		switch result {
		case .Valid:
			verdict, changed := KeyPin_takeBundle(pin, device.deviceKey, bundle)
			answer.refused ||= verdict == .Rollback
			answer.changed ||= changed
			append(&served, device.deviceKey)
		case .WaitingForLists:
			names := keyPinBundleLists(bundle)
			answer.changed |= KeyPin_awaitLists(pin, device.deviceKey, names.names[:names.count])
		case .UnknownDevice:
			answer.unknownDevice = true
		case .RemovedDevice, .AccountKeyRemoved:
		// The server has not heard of the removal, or says so. It gets the list
		// (State_e2eeSendDeviceLists), and the bundle is worth nothing.
		case .BadFormat, .NoListAllowed, .BadSignature:
			answer.refused = true
		}
	}
	if complete {
		for &bundle in pin.bundles {
			if !keyPinDevicesHave(served[:], bundle.deviceKey) {
				KeyPinBundle_forgetKEMKey(&bundle)
				// A refused bundle keeps the whole account from being sealed to, until a good
				// answer comes. What the server has of the others is known only then.
				bundle.notServed = !answer.refused
			}
		}
	}
	answer.changed |= KeyPin_settle(pin)
	// A list whose name was known may be here in full again, because a bundle names it.
	answer.changed ||= answer.learned || !slice.equal(before[:], KeyPin_listsInFull(pin^)[:])
	if complete && !answer.refused && !answer.unknownDevice && len(pin.awaited) == 0 {
		answer.heard = KeyPin_heardWhole(pin)
	}
	return answer
}

// Takes in the lists of another pin of the same account, made on another server: they are signed by
// the account key, which is the same everywhere. Whether that said anything new.
KeyPin_learnFrom :: proc(pin: ^KeyPin, other: KeyPin) -> (learned: bool) {
	other := other
	knew := common.KnownDeviceLists_accountKeyIsRemoved(&pin.known)
	devicesBefore := slice.clone(pin.known.devices[:], context.temp_allocator)
	for list in other.known.lists {
		if !list.isNewest ||
		   common.KnownDeviceLists_has(&pin.known, common.deviceListName(list.hash)) {
			continue
		}
		isNew, err := common.KnownDeviceLists_learn(&pin.known, list.data)
		learned ||= isNew && err == .None
	}
	if learned {
		common.KnownDeviceLists_followSuccessor(&pin.known, knew, &other.known)
		KeyPin_noteHeardLate(pin, devicesBefore, pin.heardAt, other.heardLate[:])
		KeyPin_noteReplaced(pin, knew, pin.heardAt, &other)
		KeyPin_settle(pin)
	}
	return learned
}

// Takes in all that another pin of the same account on the same server knows, when a key backup is
// restored over a profile that has pins of its own (keyBackupKeepPins). Nothing that either of them
// knows is forgotten, so the server cannot go back to an earlier state of the account:
//
// - The devices of both. A removal is final and drops the device's keys, also when the server says
//   nothing of it.
// - Of each device the keys that were signed later. Of two with the same time this pin's stay.
// - The lists that the keys name, in full, and the wait for those that either one lacks.
// - When the account was last heard of in full: the later time, as the pin has both parts now.
//
// The user ID, the mark "verified", what other devices said, and the other times stay this pin's.
KeyPin_catchUp :: proc(pin: ^KeyPin, other: KeyPin) {
	other := other
	knew := common.KnownDeviceLists_accountKeyIsRemoved(&pin.known)
	devicesBefore := slice.clone(pin.known.devices[:], context.temp_allocator)
	// Everything before the lists: which of them stay in full depends on the devices that count and
	// on their keys (KeyPin_holdLists).
	common.mergeDeviceEntries(&pin.known.devices, other.known.devices[:])
	common.KnownDeviceLists_followSuccessor(&pin.known, knew, &other.known)
	for bundle in other.bundles {
		pinned := KeyPin_bundle(pin, bundle.deviceKey)
		if pinned == nil {
			append(&pin.bundles, KeyPinBundle{})
			pinned = &pin.bundles[len(pin.bundles) - 1]
		} else if bundle.createdAt <= pinned.createdAt {
			continue
		}
		KeyPinBundle_forgetKEMKey(pinned)
		pinned^ = bundle
		pinned.kemKey = nil // the other pin's
	}
	KeyPin_holdLists(pin, nil)
	for list in other.known.lists {
		common.KnownDeviceLists_learn(&pin.known, list.data)
	}
	KeyPin_noteHeardLate(pin, devicesBefore, pin.heardAt, other.heardLate[:])
	KeyPin_noteReplaced(pin, knew, pin.heardAt, &other)
	pin.heardAt = max(pin.heardAt, other.heardAt)
	for awaited in other.awaited {
		KeyPin_awaitLists(pin, awaited.deviceKey, {awaited.name})
	}
	KeyPin_settle(pin)
}

// Waits for the lists with these names, which deviceKey signed for. Names of known lists are left
// out. The device must not be a removed one: what that names counts for nothing. Whether there is
// something new to wait for.
KeyPin_awaitLists :: proc(
	pin: ^KeyPin,
	deviceKey: common.DevicePublicKeyBytes,
	names: []common.DeviceListName,
) -> (
	added: bool,
) {
	for name in names {
		ofDevice := 0
		known := common.KnownDeviceLists_has(&pin.known, name)
		for awaited in pin.awaited {
			if awaited.deviceKey == deviceKey {
				ofDevice += 1
				known ||= awaited.name == name
			}
		}
		if !known && ofDevice < KEY_PIN_AWAITED_PER_DEVICE_MAX {
			append(&pin.awaited, KeyPinAwaitedList{name = name, deviceKey = deviceKey})
			added = true
		}
	}
	return added
}

// The different names of awaited lists, as many as one request takes.
KeyPin_awaitedNames :: proc(
	pin: KeyPin,
	allocator := context.temp_allocator,
) -> [dynamic]common.DeviceListName {
	names := make([dynamic]common.DeviceListName, 0, common.DEVICE_LISTS_SERVED_MAX, allocator)
	for awaited in pin.awaited {
		if len(names) < common.DEVICE_LISTS_SERVED_MAX &&
		   !common.deviceListNamesHave(names[:], awaited.name) {
			append(&names, awaited.name)
		}
	}
	return names
}

// After lists were learned or bundles taken in: drops the keys of removed devices and the waits
// that are over, and keeps in full the lists that the bundles name. Whether something was dropped.
@(private = "file")
KeyPin_settle :: proc(pin: ^KeyPin) -> (dropped: bool) {
	for index := len(pin.bundles) - 1; index >= 0; index -= 1 {
		if KeyPin_deviceIsRemoved(pin^, pin.bundles[index].deviceKey) {
			KeyPinBundle_forgetKEMKey(&pin.bundles[index])
			ordered_remove(&pin.bundles, index)
			dropped = true
		}
	}
	for index := len(pin.awaited) - 1; index >= 0; index -= 1 {
		awaited := pin.awaited[index]
		if KeyPin_deviceIsRemoved(pin^, awaited.deviceKey) ||
		   common.KnownDeviceLists_has(&pin.known, awaited.name) {
			ordered_remove(&pin.awaited, index)
			dropped = true
		}
	}
	KeyPin_holdLists(pin, nil)
	return dropped
}

@(private = "file")
KeyPin_deviceIsRemoved :: proc(pin: KeyPin, deviceKey: common.DevicePublicKeyBytes) -> bool {
	for device in pin.known.devices {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0
		}
	}
	return false
}

// Keeps in full the lists that the given bundles name, and those of the pinned bundles of the
// devices that count.
@(private = "file")
KeyPin_holdLists :: proc(pin: ^KeyPin, bundles: []common.UserKeyBundle) {
	names := make([dynamic]common.DeviceListName, 0, 8, context.temp_allocator)
	for bundle in bundles {
		lists := keyPinBundleLists(bundle)
		append(&names, ..lists.names[:lists.count])
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.activeDevices(pin.known.accountKey, pin.known.devices[:], &buffer) {
		if bundle := KeyPin_bundle(pin, device.deviceKey); bundle != nil {
			append(&names, ..bundle.lists.names[:bundle.lists.count])
		}
	}
	common.KnownDeviceLists_hold(&pin.known, names[:])
}

// The hashes of the lists that are here in full, in their order. Temporary.
@(private = "file")
KeyPin_listsInFull :: proc(pin: KeyPin) -> [dynamic]common.DeviceListHash {
	hashes := make(
		[dynamic]common.DeviceListHash,
		0,
		len(pin.known.lists),
		context.temp_allocator,
	)
	for list in pin.known.lists {
		append(&hashes, list.hash)
	}
	return hashes
}

// Pins a bundle whose signature is good for its device, unless it is a rollback. changed says
// whether the pin has to be saved.
@(private = "file")
KeyPin_takeBundle :: proc(
	pin: ^KeyPin,
	deviceKey: common.DevicePublicKeyBytes,
	bundle: common.UserKeyBundle,
) -> (
	verdict: E2EEBundleVerdict,
	changed: bool,
) {
	bundle := bundle
	pinned := KeyPin_bundle(pin, deviceKey)
	verdict = e2eeEvaluateBundle(pinned, bundle)
	switch verdict {
	case .Rollback:
		return verdict, false
	case .New:
		// Room for exactly one more: a pin rarely has a second bundle.
		reserve(&pin.bundles, len(pin.bundles) + 1)
		append(&pin.bundles, KeyPinBundle{deviceKey = deviceKey})
		pinned = &pin.bundles[len(pin.bundles) - 1]
		KeyPinBundle_set(pinned, bundle)
		changed = true
	case .Renewed:
		KeyPinBundle_forgetKEMKey(pinned)
		KeyPinBundle_set(pinned, bundle)
		changed = true
	case .Same:
		// Signed again, for instance after a key backup was restored, or because the device knows
		// more lists. The account's digest covers createdAt, so with the old one every sign-in
		// would fetch the bundle again. Of two with the same time the one that may be used stays.
		// An older signature does not lower the time, although the same goes for it (after a
		// server's database was restored): then the keys that the device had between the two would
		// count as newer, and the server could bring them back.
		lists := keyPinBundleLists(bundle)
		if bundle.createdAt > pinned.createdAt ||
		   (bundle.createdAt == pinned.createdAt &&
				   lists != pinned.lists &&
				   (KeyPin_covers(pin, lists) || !KeyPin_covers(pin, pinned.lists))) {
			pinned.createdAt = bundle.createdAt
			pinned.lists = lists
			changed = true
		}
	}
	pinned.notServed = false
	if pinned.kemKey == nil {
		key := new(mlkem.Encapsulation_Key)
		if common.kemPublicKeyParse(bundle.kemAlgorithm, bundle.kemPublicKey, key) {
			pinned.kemKey = key
		} else {
			free(key)
		}
	}
	return verdict, changed
}

@(private = "file")
KeyPin_covers :: proc(pin: ^KeyPin, lists: common.DeviceListNames) -> bool {
	lists := lists
	return common.KnownDeviceLists_coverRemovals(&pin.known, lists.names[:lists.count])
}

@(private = "file")
KeyPinBundle_set :: proc(pinned: ^KeyPinBundle, bundle: common.UserKeyBundle) {
	pinned.encryptionPublicKey = bundle.encryptionPublicKey
	pinned.createdAt = bundle.createdAt
	pinned.kemAlgorithm = bundle.kemAlgorithm
	pinned.kemDigest = common.kemPublicKeyDigest(bundle.kemPublicKey)
	pinned.lists = keyPinBundleLists(bundle)
}

// The lists that a bundle's signature names. None in version 2, whose signature says nothing of
// them, whatever the server wrote there.
@(private = "file")
keyPinBundleLists :: proc(bundle: common.UserKeyBundle) -> (lists: common.DeviceListNames) {
	if bundle.bundleVersion != common.KEY_BUNDLE_VERSION_DEVICE {
		return {}
	}
	lists.count = clamp(bundle.deviceLists.count, 0, common.DEVICE_LISTS_NAMED_MAX)
	for index in 0 ..< lists.count {
		lists.names[index] = bundle.deviceLists.names[index]
	}
	return lists
}

@(private = "file")
keyPinDevicesHave :: proc(
	devices: []common.DevicePublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	for device in devices {
		if device == deviceKey {
			return true
		}
	}
	return false
}
