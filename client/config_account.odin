package client

import "../common"
import "core:bytes"
import "core:crypto"
import "core:strings"

// The account key in the profile (#86 MD6, docs/plan/2026-12-24-multi-device.md 4.2). Until the
// account has a passphrase it is in config.json in the clear, on every computer. Afterwards it is
// on each of them only in its locked form (account_lock.odin), in account.dat (account_file.odin).
//
// Locking takes these steps, each written before the next begins, and a client that ends anywhere
// in between goes on at its next start without the passphrase (State_accountLockTick):
//
//   1. account.dat gets the locked key, which was opened once with the passphrase. From here on
//      the account has its passphrase. The steps below only take what is not needed any more away.
//   2. Config_leaveAccountKey: a computer that uses the account key as its own gets another one,
//      and signs a list with that in the account key's place.
//   3. A server has that list: this computer has signed in with its own key.
//   4. Config_dropAccountKey: the account key leaves config.json.
//
// Nothing here writes anything, as in config_devices.odin: the caller works on a clone.

// What another computer of the account has of the locked account key.
ConfigLockedKeyDevice :: struct {
	device_key:   string, // hex
	// The lockedAt of the last copy that came from it, 0 for none. A computer sends its copy only
	// once its account key is gone from config.json, so with that it is known to have no other.
	confirmed_at: u64 `json:"confirmed_at,omitempty"`,
}

// ── The account key ──────────────────────────────────────────────

// Whether the account key is here only in its locked form, so that the passphrase is needed for
// everything that is signed with it: the account's device lists.
Config_isLocked :: proc(config: Config) -> bool {
	return len(config.private_key) == 0 && len(config.public_key) > 0
}

// Whether the account has a passphrase. While it is being locked the key is still here too.
Config_hasPassphrase :: proc(config: Config) -> bool {
	return config.lockedKey != {} || Config_isLocked(config)
}

// The account key, from config.json or, in a locked account, the one that the user has just opened.
// The caller wipes it.
Config_accountPrivateKey :: proc(
	config: Config,
) -> (
	privateKey: common.IdentityPrivateKeyBytes,
	ok: bool,
) {
	if len(config.private_key) > 0 {
		return common.identityPrivateKeyFromHex(config.private_key)
	}
	return config.openedKey, config.openedKey != {}
}

Config_canSignLists :: proc(config: Config) -> bool {
	return len(config.private_key) > 0 || config.openedKey != {}
}

// Takes the account key that the user has opened, for one action. The caller wipes it with
// Config_closeAccountKey right after.
Config_openAccountKey :: proc(config: ^Config, privateKey: ^common.IdentityPrivateKeyBytes) {
	config.openedKey = privateKey^
}

Config_closeAccountKey :: proc(config: ^Config) {
	crypto.zero_explicit(&config.openedKey, size_of(config.openedKey))
}

// Whether locked can take the place of the copy that the profile has: a valid one of this
// account, and one that counts for more.
Config_isNewLockedKey :: proc(config: Config, locked: LockedAccountKey) -> bool {
	accountKey, ok := common.identityPublicKeyFromHex(config.public_key)
	return(
		ok &&
		lockedKeyCountsMore(locked, config.lockedKey) &&
		lockedAccountKeyIsValid(locked, accountKey) \
	)
}

// Which of two copies all computers of the account keep: the later one. Never the other way round,
// or somebody with an old copy could bring its passphrase back. Two passphrases can be set on two
// computers in the same second. Then the greater bytes decide, which is as good as any rule that
// comes out the same everywhere, whichever copy a computer had first.
lockedKeyCountsMore :: proc(locked, other: LockedAccountKey) -> bool {
	locked, other := locked, other
	lockedAt, otherAt := LockedAccountKey_lockedAt(locked), LockedAccountKey_lockedAt(other)
	if lockedAt != otherAt {
		return lockedAt > otherAt
	}
	return bytes.compare(locked[:], other[:]) > 0
}

// locked takes the place of the copy that the profile has (Config_isNewLockedKey). Of two from the
// same second the other computers and the key backups may have the one that lost, and the marks go
// by the time: until those computers say that they have this one, they have an older one, and the
// files are older ones too.
Config_setLockedKey :: proc(config: ^Config, locked: LockedAccountKey) {
	lockedAt := LockedAccountKey_lockedAt(locked)
	if lockedAt == LockedAccountKey_lockedAt(config.lockedKey) {
		for &device in config.locked_key_devices {
			device.confirmed_at = min(device.confirmed_at, lockedAt - 1)
		}
		for &backup in config.key_backups {
			backup.locked_at = min(backup.locked_at, lockedAt - 1)
		}
	}
	config.lockedKey = locked
}

// When the next copy says that it was made: now, or with a clock that is behind one second after
// the copy that it replaces, and after the one that waits for an answer or was refused: the other
// computers may have that one, and the next one has to count for more there too. Only somebody with
// the account key can date a copy at the last second. The next one has the same then, and the bytes
// decide between the two.
Config_nextLockedAt :: proc(config: Config, now: u64) -> u64 {
	offered, _ := Config_offeredKey(config)
	lockedAt := max(
		LockedAccountKey_lockedAt(config.lockedKey),
		LockedAccountKey_lockedAt(offered),
	)
	return min(max(now, lockedAt + 1), LOCKED_ACCOUNT_KEY_LAST_AT)
}

// ── Locking ──────────────────────────────────────────────────────

// This computer uses the account key as its own no longer: it gets another one, and a list with
// that in the account key's place. Its encryption keys stay: for everybody else it is the same
// computer. Only when somebody has removed the account key from the lists before, this computer is
// a copy of the one that goes on with those keys, and becomes a device like any other copy.
Config_leaveAccountKey :: proc(config: ^Config, now: u64) -> common.DeviceListError {
	if config.device.isSet {
		return .None
	}
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	accountDevice := common.DevicePublicKeyBytes(known.accountKey)
	addedAt := now
	for device in known.devices {
		if device.deviceKey == accountDevice {
			if device.removedAt != 0 {
				return Config_becomeDevice(config, now)
			}
			addedAt = device.addedAt
		}
	}
	privateKey, publicKey, keyOK := common.generateIdentityKeyPair()
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	if !keyOK {
		return .BadSigningKey
	}
	deviceKey := common.DevicePublicKeyBytes(publicKey)
	// One second for both, which no other device was added in, and not before the account key was
	// added: by that the new device is told as the same computer (common.deviceAfterAccountKey).
	at := max(now, addedAt)
	at = common.deviceRemovalTime(known.accountKey, known.devices[:], accountDevice, at)
	known.successor = deviceKey
	Config_listDevice(config, &known, deviceKey, {accountDevice}, at, at) or_return
	Config_setDeviceKey(config, privateKey, deviceKey)
	Config_knowDevice(config, deviceKey)
	return .None
}

// ── The device in the account key's place ────────────────────────

// Nothing goes on in the account key's place: the user removed the computer that went by it, or it
// cannot be told which one it is.
ACCOUNT_KEY_SUCCESSOR_NONE :: "none"

// Which device goes on in the account key's place (common.KnownDeviceLists.successor), as
// config.json has it for this account and the key store for everybody else. It has to be kept,
// because the lists do not say it any more once somebody with the account key has signed another
// one. "" while the account key is not removed, else the device key in hex or
// ACCOUNT_KEY_SUCCESSOR_NONE. The caller owns it.
accountKeySuccessorText :: proc(known: ^common.KnownDeviceLists) -> string {
	switch {
	case !common.KnownDeviceLists_accountKeyIsRemoved(known):
		return ""
	case known.successor == {}:
		return strings.clone(ACCOUNT_KEY_SUCCESSOR_NONE)
	}
	return common.encodeBytesToHex(known.successor[:])
}

// Puts it into known, whose devices are there already. A file without it is from a client that did
// not know of a passphrase: what the entries say now is then what counts from here on. False when
// text is none of the three; the entries decide then too.
readAccountKeySuccessor :: proc(known: ^common.KnownDeviceLists, text: string) -> bool {
	known.successor = {}
	if text == ACCOUNT_KEY_SUCCESSOR_NONE ||
	   !common.KnownDeviceLists_accountKeyIsRemoved(known) {
		return true
	}
	deviceKey: common.DevicePublicKeyBytes
	if common.decodeHexIntoBuffer(text, deviceKey[:]) {
		known.successor = deviceKey
		return true
	}
	if after, _, found := common.deviceAfterAccountKey(known.accountKey, known.devices[:]); found {
		known.successor = after.deviceKey
	}
	return len(text) == 0
}

// No device goes on in the account key's place, for all that this profile can say.
Config_forgetAccountKeySuccessor :: proc(config: ^Config) {
	if len(config.account_key_successor) > 0 {
		delete(config.account_key_successor)
		config.account_key_successor = strings.clone(ACCOUNT_KEY_SUCCESSOR_NONE)
	}
}

// Takes the account key out of config.json. What is going to be signed without the user, the
// removal of a computer that is gone, is signed now. False, and the config may have changed, when
// that does not work, or when this computer would be left without a key or without the locked copy.
Config_dropAccountKey :: proc(config: ^Config, now: u64) -> bool {
	if !config.device.isSet || config.lockedKey == {} || !Config_signRemovals(config, now) {
		return false
	}
	common.wipeAndDeleteString(&config.private_key)
	config.account_key_locked = true
	return true
}

// Signs the lists that remove the computers that are gone (ConfigOwnDevice.gone), each to be used
// once this computer has what was sent to it. Lists join, so whatever happens to the account's list
// until then, they still say what they say. A computer that this one hears of later, because it has
// another key than the one that is marked, needs the passphrase (OwnDeviceNoticeKind.Gone).
Config_signRemovals :: proc(config: ^Config, now: u64) -> bool {
	for &device in config.own_devices {
		deviceKey: common.DevicePublicKeyBytes
		if !device.gone || !common.decodeHexIntoBuffer(device.device_key, deviceKey[:]) {
			continue
		}
		known, _ := Config_deviceLists(config^)
		defer common.KnownDeviceLists_deinit(&known)
		buffer: [common.DEVICE_LIST_MAX_BYTES]u8
		current := common.KnownDeviceLists_currentDevice(&known, deviceKey)
		at := common.deviceRemovalTime(known.accountKey, known.devices[:], current, now)
		if common.removeDevice(&known.devices, current, at) != .None {
			continue // Removed already, or it cannot be
		}
		accountKey, ok := Config_accountPrivateKey(config^)
		defer crypto.zero_explicit(&accountKey, size_of(accountKey))
		if !ok {
			return false
		}
		size, err := common.signDeviceList(accountKey, now, known.devices[:], buffer[:])
		if err != .None {
			return false
		}
		delete(device.removal)
		device.removal = common.encodeBytesToHex(buffer[:size])
	}
	return true
}

// The list of Config_signRemovals that removes deviceKey, or "". Borrowed.
Config_signedRemoval :: proc(config: Config, deviceKey: common.DevicePublicKeyBytes) -> string {
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
	for device in config.own_devices {
		size := len(device.removal) / 2
		if size == 0 ||
		   size > len(buffer) ||
		   !common.decodeHexIntoBuffer(device.removal, buffer[:size]) {
			continue
		}
		list, _ := common.decodeDeviceList(buffer[:size], entries[:])
		for entry in list.entries {
			if entry.deviceKey == deviceKey && entry.removedAt != 0 {
				return device.removal
			}
		}
	}
	return ""
}

// Takes in a list of Config_signRemovals, with the new encryption key that a removal brings.
Config_takeRemoval :: proc(config: ^Config, removal: string, now: u64) -> common.DeviceListError {
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size := len(removal) / 2
	if size > len(buffer) || !common.decodeHexIntoBuffer(removal, buffer[:size]) {
		return .Truncated
	}
	accountKey, _ := common.identityPublicKeyFromHex(config.public_key)
	entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
	common.verifyDeviceList(buffer[:size], accountKey, entries[:]) or_return
	if _, ok := Config_learnDeviceLists(config, {buffer[:size]}, now); !ok {
		return .BadSigningKey
	}
	return .None
}

// Whether the account has more newest lists than a signature can name. Until they are joined this
// computer signs nothing that names lists, so it neither writes nor publishes (plan 5.4).
Config_listsNeedJoining :: proc(config: Config) -> bool {
	return len(config.device_lists) > common.DEVICE_LISTS_NAMED_MAX
}

// The same, and the account key that joins them is not here: the user has to give the passphrase.
Config_listsWaitForPassphrase :: proc(config: Config) -> bool {
	return Config_listsNeedJoining(config) && !Config_canSignLists(config)
}

// ── What the other computers have ────────────────────────────────

Config_lockedKeyDeviceIndex :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> int {
	for device, index in config.locked_key_devices {
		known: common.DevicePublicKeyBytes
		if common.decodeHexIntoBuffer(device.device_key, known[:]) && known == deviceKey {
			return index
		}
	}
	return -1
}

// The entry of a device, made if there is none. Valid until the next one is made.
Config_lockedKeyDevice :: proc(
	config: ^Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> ^ConfigLockedKeyDevice {
	index := Config_lockedKeyDeviceIndex(config^, deviceKey)
	if index < 0 {
		key := deviceKey
		index = len(config.locked_key_devices)
		append(
			&config.locked_key_devices,
			ConfigLockedKeyDevice{device_key = common.encodeBytesToHex(key[:])},
		)
	}
	return &config.locked_key_devices[index]
}

// Since when a computer of the account has the account key only locked, as far as this one knows:
// lockedAt of the newest locked key that it has, or 0.
Config_deviceLockedAt :: proc(config: Config, deviceKey: common.DevicePublicKeyBytes) -> u64 {
	if own, ok := Config_deviceKey(config); ok && own == deviceKey {
		return Config_isLocked(config) ? LockedAccountKey_lockedAt(config.lockedKey) : 0
	}
	index := Config_lockedKeyDeviceIndex(config, deviceKey)
	return index < 0 ? 0 : config.locked_key_devices[index].confirmed_at
}

// What this computer knows of another one's account key.
DeviceKeyProtection :: enum u8 {
	Protected, // It has the copy that this one has, and nothing else
	OlderPassphrase, // It has only a locked copy, but one from before the passphrase was changed
	// Only a locked copy too, and a later one than this computer has: it waits for the user's
	// answer here, or they have said that it was not them (offered_key.odin).
	OtherPassphrase,
	Unprotected, // As far as is known it still has the key in the clear
}

Config_deviceKeyProtection :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> DeviceKeyProtection {
	confirmedAt := Config_deviceLockedAt(config, deviceKey)
	lockedAt := LockedAccountKey_lockedAt(config.lockedKey)
	switch {
	case confirmedAt == 0:
		return .Unprotected
	case confirmedAt < lockedAt:
		return .OlderPassphrase
	case confirmedAt > lockedAt:
		return .OtherPassphrase
	}
	return .Protected
}

// How long after the account's first passphrase the computer that set it has a key of its own at
// the latest: at once, or a minute later when the config could not be written
// (State_accountLockTick).
@(private = "file")
ACCOUNT_KEY_LEFT_WITHIN_SECONDS :: 2 * 60

// Whether a computer that was removed surely has the account key in the clear, whatever happens to
// the passphrase later. known has the account's lists, and hearsAll says whether every server has
// told its own: a restored key backup can be older than some of them.
//
// The first computer has it for as long as it goes by the account key: before the clear key goes
// from there, a server has another key of that computer on its list (State_accountLockTick).
//
// Any other one has it when it was removed before the account had a passphrase. The locked key
// alone does not say that: its time is that of the last change, and with the first passphrase the
// computer may have got the key only locked. But the first computer gets a key of its own as soon
// as it has the locked key, and the lists say when. So a locked key from just before then is the
// account's first one. When the first computer was not running then or is gone, or its user said
// only later that it was them (offered_key.odin), or the passphrase was changed since, nobody can
// tell, and this is false.
Config_removedWithOpenKey :: proc(
	config: Config,
	known: ^common.KnownDeviceLists,
	deviceKey: common.DevicePublicKeyBytes,
	hearsAll: bool,
) -> bool {
	lockedAt := LockedAccountKey_lockedAt(config.lockedKey)
	removedAt: u64
	for device in known.devices {
		if device.deviceKey == deviceKey {
			removedAt = device.removedAt
		}
	}
	if removedAt == 0 {
		return false
	}
	// In the same second it cannot have heard of the passphrase either.
	isBefore := removedAt <= lockedAt
	if deviceKey == common.DevicePublicKeyBytes(known.accountKey) {
		return(
			(isBefore || hearsAll) &&
			!common.accountKeyWasReplaced(known.accountKey, known.devices[:]) \
		)
	}
	_, account, isReplaced := common.KnownDeviceLists_deviceAfterAccountKey(known)
	return(
		isBefore &&
		isReplaced &&
		account.removedAt >= lockedAt &&
		account.removedAt - lockedAt <= ACCOUNT_KEY_LEFT_WITHIN_SECONDS \
	)
}
