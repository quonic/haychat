package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// What config.json has of the account's devices (#86, docs/plan/2026-12-24-multi-device.md,
// sections 5.4 and 10): this computer's own key, the account's newest device lists, and the
// encryption keys that this computer had before.
//
// They are in one file with the keys in use because they change together, and a file is written as
// a whole or not at all: a profile that was cut off in the middle has either all of the step or
// none of it. No procedure here writes anything. The caller works on a clone, saves that, and only
// then uses it (State_changeDevices). After an error the clone may have changed.
//
// - Every account has a list from its first start with protocol 57 on (Config_ensureDeviceList).
// - The encryption key in use was made after every removal that device_lists has (section 10.5).
//   Whatever takes in a list with a new removal replaces the key in the same step
//   (Config_learnDeviceLists). So no bundle that names a removal can have a key from before it.
// - An encryption key that was in use once is kept, for opening only (older_encryption_keys).
//   Nothing deletes one before the weekly key change (#85 F4) can say when it is not needed.
// - The account key signs the lists and nothing else. In a locked account it is there only while
//   the user has given the passphrase (config_account.odin); all the rest works without it.

// A key that this computer had before. The seed is as in Config.encryption_kem_seed. Both secret.
ConfigOlderKey :: struct {
	private_key: string,
	kem_seed:    string,
	created_at:  u64,
}

// A device of this account that the user knows of. One that is on the account's list and not here
// was added by somebody else, and the user is told.
ConfigOwnDevice :: struct {
	device_key: string, // hex
	// What the user calls it, given on this computer, and when that was: Unix milliseconds, 0 if it
	// is not known. "" without a name.
	name:       string `json:"name,omitempty"`,
	named_at:   u64 `json:"named_at,omitempty"`,
	// The user does not use it any more. It is removed from the account once this computer has what
	// was sent to it (State_removeGoneTick), and only then this is false again.
	gone:       bool,
	// Then the signed list that removes it, in hex, when the account key is locked: it was signed
	// while the account key was there (Config_signRemovals). "" when it can be signed at that time,
	// or when the user has to give the passphrase for it.
	removal:    string `json:"removal,omitempty"`,
}

// A name that was given to a device on another computer of the account, told_by, and when this one
// heard it. Which one is shown: Config_deviceNameFrom.
ConfigToldName :: struct {
	device_key: string, // hex
	told_by:    string, // hex
	name:       string,
	named_at:   u64 `json:"named_at,omitempty"`,
	told_at:    u64 `json:"told_at,omitempty"`, // Unix milliseconds, by this computer's clock
}

// A key backup that this computer wrote. Whoever has the file and its passphrase has the account,
// so the user has to be told of them once the account gets another passphrase (#86 MD6).
ConfigKeyBackup :: struct {
	path:      string,
	made_at:   u64, // Unix seconds
	// The time in the locked key that the file has. 0: it has the account key behind a passphrase
	// that was given only to the file (versions 1 to 3).
	locked_at: u64 `json:"locked_at,omitempty"`,
}

// Only the newest are kept.
KEY_BACKUPS_NOTED_MAX :: 50

ConfigOlderKey_deinit :: proc(key: ^ConfigOlderKey) {
	common.wipeAndDeleteString(&key.private_key)
	common.wipeAndDeleteString(&key.kem_seed)
	key^ = {}
}

// The parts of the config that are about devices. next's go into config, and config's old ones into
// next, whose Config_deinit frees them. Nothing else of config changes, so what points into the
// rest of it stays valid.
Config_swapDevices :: proc(config, next: ^Config) {
	swap :: proc(a, b: ^$T) {
		a^, b^ = b^, a^
	}
	swap(&config.device_private_key, &next.device_private_key)
	swap(&config.device, &next.device)
	swap(&config.device_lists, &next.device_lists)
	swap(&config.own_devices, &next.own_devices)
	swap(&config.account_key_successor, &next.account_key_successor)
	swap(&config.told_device_names, &next.told_device_names)
	swap(&config.lost_devices, &next.lost_devices)
	swap(&config.older_encryption_keys, &next.older_encryption_keys)
	swap(&config.openingKeys, &next.openingKeys)
	swap(&config.encryption_private_key, &next.encryption_private_key)
	swap(&config.encryption_public_key, &next.encryption_public_key)
	swap(&config.encryption_key_signature, &next.encryption_key_signature)
	swap(&config.encryption_key_created_at, &next.encryption_key_created_at)
	swap(&config.encryption_kem_seed, &next.encryption_kem_seed)
	swap(&config.kem, &next.kem)
	swap(&config.private_key, &next.private_key)
	swap(&config.account_key_locked, &next.account_key_locked)
	swap(&config.lockedKey, &next.lockedKey)
	swap(&config.locked_key_devices, &next.locked_key_devices)
	swap(&config.offered_locked_key, &next.offered_locked_key)
	swap(&config.offered_key_refused_at, &next.offered_key_refused_at)
}

// Copies them into clone, which has none of them. For Config_clone.
Config_cloneDevices :: proc(clone: ^Config, config: Config) {
	clone.device_private_key = strings.clone(config.device_private_key)
	clone.device = config.device
	clone.device_lists = make([dynamic]string, 0, len(config.device_lists))
	for list in config.device_lists {
		append(&clone.device_lists, strings.clone(list))
	}
	clone.account_key_successor = strings.clone(config.account_key_successor)
	clone.own_devices = make([dynamic]ConfigOwnDevice, 0, len(config.own_devices))
	for device in config.own_devices {
		append(
			&clone.own_devices,
			ConfigOwnDevice {
				device_key = strings.clone(device.device_key),
				name = strings.clone(device.name),
				named_at = device.named_at,
				gone = device.gone,
				removal = strings.clone(device.removal),
			},
		)
	}
	clone.told_device_names = make([dynamic]ConfigToldName, 0, len(config.told_device_names))
	for told in config.told_device_names {
		append(
			&clone.told_device_names,
			ConfigToldName {
				device_key = strings.clone(told.device_key),
				told_by = strings.clone(told.told_by),
				name = strings.clone(told.name),
				named_at = told.named_at,
				told_at = told.told_at,
			},
		)
	}
	clone.lost_devices = make([dynamic]string, 0, len(config.lost_devices))
	for lost in config.lost_devices {
		append(&clone.lost_devices, strings.clone(lost))
	}
	clone.key_backups = make([dynamic]ConfigKeyBackup, 0, len(config.key_backups))
	for backup in config.key_backups {
		copied := backup
		copied.path = strings.clone(backup.path)
		append(&clone.key_backups, copied)
	}
	clone.account_key_locked = config.account_key_locked
	clone.lockedKey = config.lockedKey
	clone.openedKey = config.openedKey
	clone.locked_key_devices = make(
		[dynamic]ConfigLockedKeyDevice,
		0,
		len(config.locked_key_devices),
	)
	for device in config.locked_key_devices {
		copied := device
		copied.device_key = strings.clone(device.device_key)
		append(&clone.locked_key_devices, copied)
	}
	clone.offered_locked_key = strings.clone(config.offered_locked_key)
	clone.offered_key_refused_at = config.offered_key_refused_at
	clone.older_encryption_keys = make(
		[dynamic]ConfigOlderKey,
		0,
		len(config.older_encryption_keys),
	)
	for key in config.older_encryption_keys {
		append(
			&clone.older_encryption_keys,
			ConfigOlderKey {
				private_key = strings.clone(key.private_key),
				kem_seed = strings.clone(key.kem_seed),
				created_at = key.created_at,
			},
		)
	}
	clone.openingKeys = make([dynamic]common.OpeningKey, 0, len(config.openingKeys))
	for key in config.openingKeys {
		copied := key
		copied.kemKey = new(mlkem.Decapsulation_Key)
		copied.kemKey^ = key.kemKey^
		append(&clone.openingKeys, copied)
	}
}

// Wipes and frees them. For Config_deinit, and for a config that gets another account.
Config_deinitDevices :: proc(config: ^Config) {
	common.wipeAndDeleteString(&config.device_private_key)
	ConfigDevice_wipe(&config.device)
	for list in config.device_lists {
		delete(list)
	}
	delete(config.device_lists)
	config.device_lists = nil
	for device in config.own_devices {
		delete(device.device_key)
		delete(device.name)
		delete(device.removal)
	}
	delete(config.own_devices)
	config.own_devices = nil
	delete(config.account_key_successor)
	config.account_key_successor = ""
	config.account_key_locked = false
	config.lockedKey = {}
	crypto.zero_explicit(&config.openedKey, size_of(config.openedKey))
	for device in config.locked_key_devices {
		delete(device.device_key)
	}
	delete(config.locked_key_devices)
	config.locked_key_devices = nil
	Config_forgetOfferedKey(config)
	for told in config.told_device_names {
		delete(told.device_key)
		delete(told.told_by)
		delete(told.name)
	}
	delete(config.told_device_names)
	config.told_device_names = nil
	for lost in config.lost_devices {
		delete(lost)
	}
	delete(config.lost_devices)
	config.lost_devices = nil
	for backup in config.key_backups {
		delete(backup.path)
	}
	delete(config.key_backups)
	config.key_backups = nil
	for &key in config.older_encryption_keys {
		ConfigOlderKey_deinit(&key)
	}
	delete(config.older_encryption_keys)
	config.older_encryption_keys = nil
	configOpeningKeysFree(&config.openingKeys)
}

@(private = "file")
configOpeningKeysFree :: proc(keys: ^[dynamic]common.OpeningKey) {
	for &key in keys {
		configDecapsulationKeyFree(key.kemKey)
		common.OpeningKey_wipe(&key)
	}
	delete(keys^)
	keys^ = nil
}

@(private = "file")
configDecapsulationKeyFree :: proc(key: ^mlkem.Decapsulation_Key) {
	crypto.zero_explicit(key, size_of(mlkem.Decapsulation_Key))
	free(key)
}

// ── The keys in memory ───────────────────────────────────────────

// Fills the parts of the config that are only in memory: this device's key and the older keys,
// expanded once. The name of the entry that is not a key, "" when all are. For configCheckKeys, so
// a client never starts without a key that its file has.
Config_loadDeviceKeys :: proc(config: ^Config) -> (invalid: string) {
	if len(config.device_private_key) > 0 {
		privateKey, ok := common.identityPrivateKeyFromHex(config.device_private_key)
		defer crypto.zero_explicit(&privateKey, size_of(privateKey))
		publicKey: common.IdentityPublicKeyBytes
		if ok {
			publicKey, ok = common.identityPublicKeyFromPrivateKey(privateKey)
		}
		if !ok {
			return "device_private_key"
		}
		config.device = {true, privateKey, common.DevicePublicKeyBytes(publicKey)}
	}
	configOpeningKeysFree(&config.openingKeys)
	for key in config.older_encryption_keys {
		opening, ok := ConfigOlderKey_expand(key)
		if !ok {
			return "older_encryption_keys"
		}
		append(&config.openingKeys, opening)
	}
	return ""
}

// The caller frees kemKey and wipes the result.
@(private = "file")
ConfigOlderKey_expand :: proc(key: ConfigOlderKey) -> (opening: common.OpeningKey, ok: bool) {
	privateKey: common.EncryptionPrivateKeyBytes
	seed: common.KEMSeedBytes
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !common.decodeHexIntoBuffer(key.private_key, privateKey[:]) ||
	   !common.decodeHexIntoBuffer(key.kem_seed, seed[:]) {
		return {}, false
	}
	kemKey := new(mlkem.Decapsulation_Key)
	if _, expanded := common.kemKeyPairFromSeed(seed, kemKey); !expanded {
		free(kemKey)
		return {}, false
	}
	keyPair := common.encryptionKeyPairFromPrivateKey(privateKey)
	defer common.EncryptionKeyPair_wipe(&keyPair)
	return common.makeOpeningKey(keyPair, kemKey), true
}

// The names of the older keys, newest first and at most HELD_KEYS_MAX: what the server is told, so
// that it hands out the wraps that are for them. In the temporary allocator.
Config_heldKeys :: proc(config: Config) -> [dynamic]common.EncryptionKeyID {
	names := make([dynamic]common.EncryptionKeyID, context.temp_allocator)
	#reverse for key in config.openingKeys {
		if len(names) == common.HELD_KEYS_MAX {
			break
		}
		append(&names, key.id)
	}
	return names
}

// ── Older encryption keys ────────────────────────────────────────

// Adds a key for opening only, unless it is there or is the one in use. The strings are cloned.
// False when it is not a key.
Config_keepOlderKey :: proc(config: ^Config, key: ConfigOlderKey) -> bool {
	opening, ok := ConfigOlderKey_expand(key)
	defer common.OpeningKey_wipe(&opening)
	if !ok {
		return false
	}
	known := opening.id == Config_encryptionKeyID(config^)
	for other in config.openingKeys {
		known ||= other.id == opening.id
	}
	if known {
		configDecapsulationKeyFree(opening.kemKey)
		return true
	}
	append(&config.openingKeys, opening)
	append(
		&config.older_encryption_keys,
		ConfigOlderKey {
			private_key = strings.clone(key.private_key),
			kem_seed = strings.clone(key.kem_seed),
			created_at = key.created_at,
		},
	)
	return true
}

// Gives the profile a new encryption key, newer than the one it has, and keeps that one for
// opening. False when no key can be made. As with everything below, the config may have changed
// after an error: work on a clone.
Config_replaceEncryptionKey :: proc(config: ^Config) -> bool {
	previous := ConfigOlderKey {
		private_key = config.encryption_private_key,
		kem_seed    = config.encryption_kem_seed,
		created_at  = config.encryption_key_created_at,
	}
	defer ConfigOlderKey_deinit(&previous)
	config.encryption_private_key = ""
	config.encryption_kem_seed = ""
	delete(config.encryption_public_key)
	config.encryption_public_key = ""
	delete(config.encryption_key_signature)
	config.encryption_key_signature = ""
	if len(previous.private_key) > 0 && !Config_keepOlderKey(config, previous) {
		return false
	}
	return ensureEncryptionKey(config)
}

// ── Device lists ─────────────────────────────────────────────────

// The account's lists that the config has, for changing them. known is owned (allocator). ok is
// false when one is not a list that this account's key signed; that says nothing about the others,
// which known has.
Config_deviceLists :: proc(
	config: Config,
	allocator := context.allocator,
) -> (
	known: common.KnownDeviceLists,
	ok: bool,
) {
	accountKey, keyOK := common.identityPublicKeyFromHex(config.public_key)
	known = common.KnownDeviceLists_init(accountKey, allocator)
	ok = keyOK
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	for text in config.device_lists {
		size := len(text) / 2
		if size > len(buffer) || !common.decodeHexIntoBuffer(text, buffer[:size]) {
			ok = false
			continue
		}
		if _, err := common.KnownDeviceLists_learn(&known, buffer[:size]); err != .None {
			ok = false
		}
	}
	// Which device goes on in the account key's place was decided when the first of them came.
	readAccountKeySuccessor(&known, config.account_key_successor)
	return known, ok
}

// The key that a computer has now which had deviceKey once (common.KnownDeviceLists_currentDevice).
Config_currentDevice :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> common.DevicePublicKeyBytes {
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	return common.KnownDeviceLists_currentDevice(&known, deviceKey)
}

// The lists as they travel, in the temporary allocator.
Config_deviceListBytes :: proc(config: Config) -> [dynamic][]u8 {
	lists := make([dynamic][]u8, 0, len(config.device_lists), context.temp_allocator)
	for text in config.device_lists {
		list := make([]u8, len(text) / 2, context.temp_allocator)
		if common.decodeHexIntoBuffer(text, list) {
			append(&lists, list)
		}
	}
	return lists
}

// Whether each of lists is just one that the profile has.
Config_hasDeviceLists :: proc(config: Config, lists: [][]u8) -> bool {
	own := Config_deviceListBytes(config)
	for list in lists {
		found := false
		for other in own {
			found ||= slice.equal(list, other)
		}
		if !found {
			return false
		}
	}
	return true
}

// Whether the account is on as many computers as it can be, so that one has to go before another
// can be added.
Config_isFull :: proc(config: Config) -> bool {
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := common.activeDevices(known.accountKey, known.devices[:], &buffer)
	return len(active) >= common.DEVICES_ACTIVE_MAX
}

@(private = "file")
devicesHaveRemoval :: proc(
	devices: []common.DeviceEntry,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	for device in devices {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0
		}
	}
	return false
}

// Puts the newest of known's lists into the config. If a signature could not name them all, a new
// list joins them first. While the account key is locked that has to wait for the passphrase
// (Config_listsNeedJoining). changed is false when the config had just these.
@(private = "file")
Config_setDeviceLists :: proc(
	config: ^Config,
	known: ^common.KnownDeviceLists,
	now: u64,
) -> (
	changed: bool,
	err: common.DeviceListError,
) {
	if _, namesFit := common.KnownDeviceLists_names(known);
	   !namesFit && Config_canSignLists(config^) {
		Config_signDeviceList(config^, known, now) or_return
	}
	lists := make([dynamic]string, 0, len(config.device_lists))
	for list in known.lists {
		if !list.isNewest {
			continue
		}
		text := common.encodeBytesToHex(list.data)
		changed ||= !slice.contains(config.device_lists[:], text)
		append(&lists, text)
	}
	changed ||= len(lists) != len(config.device_lists)
	for list in config.device_lists {
		delete(list)
	}
	delete(config.device_lists)
	config.device_lists = lists
	successor := accountKeySuccessorText(known)
	if successor == config.account_key_successor {
		delete(successor)
		return changed, .None
	}
	delete(config.account_key_successor)
	config.account_key_successor = successor
	Config_toldNamesFollow(config)
	return true, .None
}

// Signs known's devices as the account's next list and takes it in. It says all that the others
// say, so it is the only newest one.
@(private = "file")
Config_signDeviceList :: proc(
	config: Config,
	known: ^common.KnownDeviceLists,
	now: u64,
) -> common.DeviceListError {
	accountKey, ok := Config_accountPrivateKey(config)
	defer crypto.zero_explicit(&accountKey, size_of(accountKey))
	if !ok {
		return .BadSigningKey
	}
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size := common.signDeviceList(accountKey, now, known.devices[:], buffer[:]) or_return
	_, err := common.KnownDeviceLists_learn(known, buffer[:size])
	return err
}

// One list that says what all the newest ones say.
Config_joinDeviceLists :: proc(config: ^Config, now: u64) -> common.DeviceListError {
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	Config_signDeviceList(config^, &known, now) or_return
	Config_setDeviceLists(config, &known, now) or_return
	return .None
}

// Gives an account without a device list its first one (section 5.4), and puts this device on the
// lists if they do not have it. Returns whether the config changed and should be saved.
//
// An account without a list has not been used since protocol 57. Nothing asks for one yet: the
// first protocol version that is released at least 90 days after the first release with 57 may
// (D31).
Config_ensureDeviceList :: proc(config: ^Config, now: u64) -> bool {
	deviceKey, keyOK := Config_deviceKey(config^)
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	if !keyOK {
		return false
	}
	isListed := false
	for device in known.devices {
		isListed ||= device.deviceKey == deviceKey
	}
	if isListed {
		return false
	}
	if !Config_canSignLists(config^) {
		fmt.println("[Warning] This computer is not on the account's device lists that are here")
		return false
	}
	if err := Config_listDevice(config, &known, deviceKey, nil, now, now); err != .None {
		fmt.println("[Error] The account's device list cannot be signed:", err)
		return false
	}
	Config_knowDevice(config, deviceKey)
	return true
}

// Signs a list that has deviceKey since addedAt, and has removed as removed now. An account's first
// list has the account key too, which the user knows of.
Config_listDevice :: proc(
	config: ^Config,
	known: ^common.KnownDeviceLists,
	deviceKey: common.DevicePublicKeyBytes,
	removed: []common.DevicePublicKeyBytes,
	now, addedAt: u64,
) -> common.DeviceListError {
	accountDevice := common.DevicePublicKeyBytes(known.accountKey)
	if len(known.devices) == 0 {
		common.addDevice(&known.devices, accountDevice, now) or_return
		Config_knowDevice(config, accountDevice)
	}
	// The last active device cannot be removed, and a sixth cannot be added.
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := common.activeDevices(known.accountKey, known.devices[:], &buffer)
	addsFirst := len(active) < common.DEVICES_ACTIVE_MAX && deviceKey != accountDevice
	if addsFirst {
		common.addDevice(&known.devices, deviceKey, addedAt) or_return
	}
	for gone in removed {
		err := common.removeDevice(&known.devices, gone, now)
		if err != .None && err != .AlreadyRemoved {
			return err
		}
	}
	if !addsFirst && deviceKey != accountDevice {
		common.addDevice(&known.devices, deviceKey, addedAt) or_return
	}
	Config_signDeviceList(config^, known, now) or_return
	Config_setDeviceLists(config, known, now) or_return
	return .None
}

// What a list that came from a server, a contact or a file has changed.
DeviceListsLearned :: struct {
	changed: bool, // the config, which has to be saved
	newKey:  bool, // a device was removed, so this one has a new encryption key
}

// Takes in lists of this account. After a removal that the profile did not know, of any device but
// the account key's own, this device gets a new encryption key in the same step, unless the caller
// replaces it anyway (replacesKey). Lists that the account key did not sign are left out. ok is
// false when the key or a list cannot be made.
Config_learnDeviceLists :: proc(
	config: ^Config,
	lists: [][]u8,
	now: u64,
	replacesKey := false,
) -> (
	learned: DeviceListsLearned,
	ok: bool,
) {
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	previous := slice.clone(known.devices[:], context.temp_allocator)
	for list in lists {
		common.KnownDeviceLists_learn(&known, list)
	}
	ownDevice, _ := Config_deviceKey(config^)
	for device in known.devices {
		learned.newKey ||=
			!replacesKey &&
			device.removedAt != 0 &&
			device.deviceKey != ownDevice &&
			device.deviceKey != common.DevicePublicKeyBytes(known.accountKey) &&
			!devicesHaveRemoval(previous, device.deviceKey)
	}
	if learned.newKey && !Config_replaceEncryptionKey(config) {
		return {}, false
	}
	changed, err := Config_setDeviceLists(config, &known, now)
	learned.changed = changed || learned.newKey
	return learned, err == .None
}

// Makes this computer a device of its own: a new key to sign with, a new encryption key, and a
// list with it. What it had before stays for opening. removed are devices that the user said are
// no longer in use; they make room. The servers still know the old key, so the caller connects
// again. Whether the user knows of it is the caller's to say (Config_knowDevice).
Config_becomeDevice :: proc(
	config: ^Config,
	now: u64,
	removed: []common.DevicePublicKeyBytes = nil,
) -> common.DeviceListError {
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	privateKey, publicKey, keyOK := common.generateIdentityKeyPair()
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	if !keyOK {
		return .BadSigningKey
	}
	deviceKey := common.DevicePublicKeyBytes(publicKey)
	// In the place of the computer with the account key it is another one, and not that one with a
	// new key (common.deviceAfterAccountKey). The same for a copy that hears of the account's
	// passphrase in the second in which it was set.
	accountDevice := common.DevicePublicKeyBytes(known.accountKey)
	addedAt := slice.contains(removed, accountDevice) ? now + 1 : now
	for device in known.devices {
		if device.deviceKey == accountDevice && device.removedAt == addedAt {
			addedAt += 1
		}
	}
	Config_listDevice(config, &known, deviceKey, removed, now, addedAt) or_return
	Config_setDeviceKey(config, privateKey, deviceKey)
	// Signed with the new key.
	return Config_replaceEncryptionKey(config) ? .None : .BadSigningKey
}

Config_setDeviceKey :: proc(
	config: ^Config,
	privateKey: common.IdentityPrivateKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
) {
	common.wipeAndDeleteString(&config.device_private_key)
	config.device_private_key = common.identityPrivateKeyToHex(privateKey)
	config.device = {true, privateKey, deviceKey}
}

// Takes a device off the account's list. This one gets a new encryption key with it, as after
// every removal.
Config_removeDevice :: proc(
	config: ^Config,
	deviceKey: common.DevicePublicKeyBytes,
	now: u64,
) -> common.DeviceListError {
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	at := common.deviceRemovalTime(known.accountKey, known.devices[:], deviceKey, now)
	common.removeDevice(&known.devices, deviceKey, at) or_return
	if !Config_replaceEncryptionKey(config) {
		return .BadSigningKey
	}
	Config_signDeviceList(config^, &known, now) or_return
	Config_setDeviceLists(config, &known, now) or_return
	return .None
}

// ── What the user knows of them ──────────────────────────────────

// Where the device is in own_devices, or -1.
Config_ownDeviceIndex :: proc(config: Config, deviceKey: common.DevicePublicKeyBytes) -> int {
	for device, index in config.own_devices {
		known: common.DevicePublicKeyBytes
		if common.decodeHexIntoBuffer(device.device_key, known[:]) && known == deviceKey {
			return index
		}
	}
	return -1
}

// The user does not use the device any more: it is to be removed.
Config_setDeviceGone :: proc(config: ^Config, deviceKey: common.DevicePublicKeyBytes) {
	Config_knowDevice(config, deviceKey)
	device := &config.own_devices[Config_ownDeviceIndex(config^, deviceKey)]
	device.gone = true
	delete(device.removal)
	device.removal = ""
}

// The computer that goes by deviceKey now is off the account's list, or was never on it: nothing is
// left to do for a mark that means it.
Config_goneIsDone :: proc(config: ^Config, deviceKey: common.DevicePublicKeyBytes) {
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	for &device in config.own_devices {
		marked: common.DevicePublicKeyBytes
		if device.gone &&
		   common.decodeHexIntoBuffer(device.device_key, marked[:]) &&
		   common.KnownDeviceLists_currentDevice(&known, marked) == deviceKey {
			device.gone = false
			delete(device.removal)
			device.removal = ""
		}
	}
}

// Notes that the user knows of the device. Returns whether that is new. One that goes on in the
// account key's place keeps the name that the user gave it here before.
Config_knowDevice :: proc(config: ^Config, deviceKey: common.DevicePublicKeyBytes) -> bool {
	if Config_ownDeviceIndex(config^, deviceKey) >= 0 {
		return false
	}
	key := deviceKey
	device := ConfigOwnDevice {
		device_key = common.encodeBytesToHex(key[:]),
	}
	if index := Config_deviceNamedIndex(config^, deviceKey); index >= 0 {
		device.name = strings.clone(config.own_devices[index].name)
		device.named_at = config.own_devices[index].named_at
	}
	append(&config.own_devices, device)
	return true
}

// The key that the computer has now which had deviceKey once, by account_key_successor: a computer
// that went by the account key has another one since the account got its passphrase.
@(private = "file")
configDeviceNow :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> common.DevicePublicKeyBytes {
	successor: common.DevicePublicKeyBytes
	if configIsDevice(config.public_key, deviceKey) &&
	   common.decodeHexIntoBuffer(config.account_key_successor, successor[:]) {
		return successor
	}
	return deviceKey
}

// Where the name is in own_devices that was given here to the device, or -1. One that has the
// account key's place still goes by the name of that, until the user knows of the new key.
Config_deviceNamedIndex :: proc(config: Config, deviceKey: common.DevicePublicKeyBytes) -> int {
	index := Config_ownDeviceIndex(config, deviceKey)
	if index < 0 && configIsDevice(config.account_key_successor, deviceKey) {
		accountKey: common.DevicePublicKeyBytes
		if common.decodeHexIntoBuffer(config.public_key, accountKey[:]) {
			index = Config_ownDeviceIndex(config, accountKey)
		}
	}
	return index
}

// Notes a key backup that was written to path with a locked key from lockedAt. One that it replaced
// there is gone.
Config_noteKeyBackup :: proc(config: ^Config, path: string, now, lockedAt: u64) {
	backups := &config.key_backups
	oldest := len(backups) >= KEY_BACKUPS_NOTED_MAX ? 0 : -1
	for backup, index in backups {
		if backup.path == path {
			oldest = index
		}
	}
	if oldest >= 0 {
		delete(backups[oldest].path)
		ordered_remove(backups, oldest)
	}
	append(backups, ConfigKeyBackup{strings.clone(path), now, lockedAt})
}

DEVICE_NAME_MAX_BYTES :: 64

// Why text cannot be the name of a computer, for the user (static), or "".
deviceNameProblem :: proc(text: string) -> string {
	if len(text) > DEVICE_NAME_MAX_BYTES {
		return "This name is too long."
	}
	for character in text {
		if character < 0x20 || character == 0x7f || character == utf8.RUNE_ERROR {
			return "This name has characters that a name cannot have."
		}
	}
	return ""
}

// Gives the device a name on this computer, or none, at now (Unix milliseconds, 0 if it is not
// known). Returns whether anything changed.
Config_nameDevice :: proc(
	config: ^Config,
	deviceKey: common.DevicePublicKeyBytes,
	name: string,
	now := u64(0),
) -> bool {
	isNew := Config_knowDevice(config, deviceKey)
	device := &config.own_devices[Config_ownDeviceIndex(config^, deviceKey)]
	if device.name == name {
		return isNew
	}
	delete(device.name)
	device.name = strings.clone(name)
	device.named_at = now
	return true
}

// Takes a name that the device from gave to deviceKey, if it is newer than the last one from there:
// a server can hand an old message out again. deviceKey is on the account's list, now is in Unix
// milliseconds. Returns whether anything changed. Both devices are noted by the keys that they have
// now.
Config_learnDeviceName :: proc(
	config: ^Config,
	deviceKey, from: common.DevicePublicKeyBytes,
	name: string,
	namedAt, now: u64,
) -> bool {
	if len(name) == 0 || len(deviceNameProblem(name)) > 0 {
		return false
	}
	deviceKey, from := configDeviceNow(config^, deviceKey), configDeviceNow(config^, from)
	for &told in config.told_device_names {
		if configIsDevice(told.device_key, deviceKey) && configIsDevice(told.told_by, from) {
			if namedAt <= told.named_at {
				return false
			}
			delete(told.name)
			told.name = strings.clone(name)
			told.named_at, told.told_at = namedAt, now
			return true
		}
	}
	append(
		&config.told_device_names,
		ConfigToldName {
			device_key = common.encodeBytesToHex(deviceKey[:]),
			told_by = common.encodeBytesToHex(from[:]),
			name = strings.clone(name),
			named_at = namedAt,
			told_at = now,
		},
	)
	return true
}

// account_key_successor is new: what others call that computer, and what it calls them, goes by its
// new key from now on.
@(private = "file")
Config_toldNamesFollow :: proc(config: ^Config) {
	previous := config.told_device_names
	config.told_device_names = make([dynamic]ConfigToldName, 0, len(previous))
	for told in previous {
		deviceKey, from: common.DevicePublicKeyBytes
		if common.decodeHexIntoBuffer(told.device_key, deviceKey[:]) &&
		   common.decodeHexIntoBuffer(told.told_by, from[:]) {
			// Of two for one computer the newer one stays.
			Config_learnDeviceName(
				config,
				deviceKey,
				from,
				told.name,
				told.named_at,
				told.told_at,
			)
		}
		delete(told.device_key)
		delete(told.told_by)
		delete(told.name)
	}
	delete(previous)
}

// This profile was a copy of from's, whose names came with it. While that computer is on the list
// they are its word: it may change them, and tells the others itself. Once it is gone they count as
// given here. now is in Unix milliseconds.
Config_namesCameFrom :: proc(config: ^Config, from: common.DevicePublicKeyBytes, now: u64) {
	from := configDeviceNow(config^, from)
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	isActive := false
	for device in known.devices {
		isActive ||= device.deviceKey == from && device.removedAt == 0
	}
	if !isActive {
		return
	}
	for &device in config.own_devices {
		deviceKey: common.DevicePublicKeyBytes
		if len(device.name) > 0 && common.decodeHexIntoBuffer(device.device_key, deviceKey[:]) {
			Config_learnDeviceName(config, deviceKey, from, device.name, device.named_at, now)
			delete(device.name)
			device.name, device.named_at = "", 0
		}
	}
}

@(private = "file")
configIsDevice :: proc(text: string, deviceKey: common.DevicePublicKeyBytes) -> bool {
	known: common.DevicePublicKeyBytes
	return common.decodeHexIntoBuffer(text, known[:]) && known == deviceKey
}

// What the user calls the device, or "", and the computer that said so if the name was not given
// here. Borrowed.
//
// A stolen computer must not make the user remove the wrong one. So a name that was given here goes
// first, and then the one that the device gave itself: nobody else can take that away from it. Of
// the others the newest counts, and none is newer than the moment when it was heard: a computer
// can say any time.
Config_deviceNameFrom :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	name: string,
	from: Maybe(common.DevicePublicKeyBytes),
) {
	if index := Config_deviceNamedIndex(config, deviceKey); index >= 0 {
		if given := config.own_devices[index].name; len(given) > 0 {
			return given, nil
		}
	}
	newest: u64
	for told in config.told_device_names {
		teller: common.DevicePublicKeyBytes
		if !configIsDevice(told.device_key, deviceKey) ||
		   !common.decodeHexIntoBuffer(told.told_by, teller[:]) {
			continue
		}
		if teller == deviceKey {
			return told.name, teller
		}
		if at := min(told.named_at, told.told_at); from == nil || at > newest {
			name, from, newest = told.name, teller, at
		}
	}
	return
}

Config_deviceName :: proc(config: Config, deviceKey: common.DevicePublicKeyBytes) -> string {
	name, _ := Config_deviceNameFrom(config, deviceKey)
	return name
}
