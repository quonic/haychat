package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:slice"
import "core:strings"

// Computers of the account that were lost or stolen (#86 package MD6,
// docs/plan/2026-12-24-multi-device.md, sections 8.1, 11.4, 12 and 12.2). The user's word that one
// was, and since when, is common.LostDevice, signed by the account key.
//
// - The word is made while the account key is open for the removal, and is in config.json with the
//   list that removes the computer: one write, so neither is there without the other
//   (Config_removeLostDevice). The account's other computers get it as a message
//   (own_messages_facts.odin), and so does every server that is to help in a room
//   (room_undo.odin).
// - What the lost computer had said is taken back here: the names that it gave to computers
//   (Config_takeBackNames), and in every key store what it said of contacts (KeyStore_takeBack). If
//   the user named a day, only what arrived from then on. What is taken back stays so: what comes
//   later with the lost computer among those who passed it on is not taken in
//   (State_receiveOwnContact), and a message by itself is not read any more.
// - Every key store has the words too that were used on it (KeyStore.lostDevices). So a store that
//   was not at hand when the word came is dealt with when it is read, a client that ends in between
//   goes on, and a key backup, which has the stores, has the words with them.
//
// A word is never taken back. A later one about the same computer can name another day, and then
// that counts from there on. It does not bring back what is gone.
//
// A word has no effect until the account's lists have its computer as removed (Config_lostDevices).
// It can come before the list does, or a server can keep that back. Until then the computer is one
// of the account's like any other, and what it said stands.

// More of them than an account can have had computers are damage.
LOST_DEVICES_MAX :: common.DEVICES_EVER_MAX

@(private = "file")
lostDeviceFromHex :: proc(
	text: string,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	lost: common.LostDevice,
	ok: bool,
) {
	data: [common.LOST_DEVICE_SIZE]u8
	common.decodeHexIntoBuffer(text, data[:]) or_return
	lost = common.decodeLostDevice(data[:]) or_return
	return lost, common.verifyLostDevice(lost, accountKey)
}

lostDeviceToHex :: proc(lost: common.LostDevice) -> string {
	data := common.encodeLostDevice(lost)
	return common.encodeBytesToHex(data[:])
}

// The lost computers that the config knows of and that are off the account's list. An entry that
// this account did not sign is left out. known has the account's own devices. The caller frees the
// result.
@(private = "file")
Config_lostDevicesOf :: proc(
	config: Config,
	known: ^common.KnownDeviceLists,
	allocator := context.allocator,
) -> [dynamic]common.LostDevice {
	accountKey, _ := common.identityPublicKeyFromHex(config.public_key)
	lost := make([dynamic]common.LostDevice, 0, len(config.lost_devices), allocator)
	for text in config.lost_devices {
		if word, ok := lostDeviceFromHex(text, accountKey); ok && lostDeviceIsRemoved(known, word) {
			append(&lost, word)
		}
	}
	return lost
}

Config_lostDevices :: proc(
	config: Config,
	allocator := context.allocator,
) -> [dynamic]common.LostDevice {
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	return Config_lostDevicesOf(config, &known, allocator)
}

// By the key that the computer has now: the account key is off the list too when the account got a
// passphrase, and its computer goes on.
@(private = "file")
lostDeviceIsRemoved :: proc(known: ^common.KnownDeviceLists, lost: common.LostDevice) -> bool {
	current := common.KnownDeviceLists_currentDevice(known, lost.deviceKey)
	for device in known.devices {
		if device.deviceKey == current {
			return device.removedAt != 0
		}
	}
	return false
}

// Takes in the user's word about a lost computer, if the account signed it and it counts more than
// the one that is here, and takes back the names that the computer gave, once it is off the list.
// Returns whether anything changed. As with everything about devices the caller works on a clone
// (config_devices.odin).
Config_learnLostDevice :: proc(config: ^Config, lost: common.LostDevice) -> (changed: bool) {
	accountKey := common.identityPublicKeyFromHex(config.public_key) or_return
	if !common.verifyLostDevice(lost, accountKey) {
		return false
	}
	#reverse for text, index in config.lost_devices {
		known, ok := lostDeviceFromHex(text, accountKey)
		if ok && known.deviceKey != lost.deviceKey {
			continue
		}
		if ok && !common.LostDevice_countsMore(lost, known) {
			return false
		}
		delete(text)
		ordered_remove(&config.lost_devices, index)
	}
	if len(config.lost_devices) >= LOST_DEVICES_MAX {
		return false
	}
	append(&config.lost_devices, lostDeviceToHex(lost))
	Config_takeBackAllNames(config)
	return true
}

// Whether what arrived at (Unix seconds, 0 for an unknown time) is what the lost computer can have
// said when somebody else had it.
lostDeviceCanHaveSaid :: proc(lost: common.LostDevice, at: i64) -> bool {
	return lost.since == 0 || at <= 0 || u64(at) >= lost.since
}

// Takes back the names that the lost computers gave. Done again when the lists change, or when a
// restored file has brought names: the second time changes nothing.
Config_takeBackAllNames :: proc(config: ^Config) {
	if len(config.lost_devices) == 0 {
		return
	}
	lostDevices := Config_lostDevices(config^)
	defer delete(lostDevices)
	for lost in lostDevices {
		Config_takeBackNames(config, lost)
	}
}

@(private = "file")
Config_takeBackNames :: proc(config: ^Config, lost: common.LostDevice) {
	lostNow := Config_currentDevice(config^, lost.deviceKey)
	#reverse for told, index in config.told_device_names {
		teller: common.DevicePublicKeyBytes
		if !common.decodeHexIntoBuffer(told.told_by, teller[:]) ||
		   Config_currentDevice(config^, teller) != lostNow ||
		   !lostDeviceCanHaveSaid(lost, i64(told.told_at / 1_000)) {
			continue
		}
		delete(told.device_key)
		delete(told.told_by)
		delete(told.name)
		ordered_remove(&config.told_device_names, index)
	}
}

// Takes a device off the account's list because it was lost or stolen, or says that of one that is
// off it already. since: from when on somebody else may have had it (Unix seconds), 0 if the user
// does not know. The account key has to be open. nowMS is in Unix milliseconds.
//
// The caller works on a clone, and drops it after an error.
Config_removeLostDevice :: proc(
	config: ^Config,
	deviceKey: common.DevicePublicKeyBytes,
	since, nowMS: u64,
) -> common.DeviceListError {
	err := Config_removeDevice(config, deviceKey, nowMS / 1_000)
	if err != .None && err != .AlreadyRemoved {
		return err
	}
	Config_callDeviceLost(config, deviceKey, since, nowMS) or_return
	return err
}

// The newest word in config about the computer that goes by deviceKey now, also if it has no effect
// yet.
Config_lostWord :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	lost: common.LostDevice,
	found: bool,
) {
	accountKey, _ := common.identityPublicKeyFromHex(config.public_key)
	current := Config_currentDevice(config, deviceKey)
	for text in config.lost_devices {
		word, ok := lostDeviceFromHex(text, accountKey)
		if ok &&
		   Config_currentDevice(config, word.deviceKey) == current &&
		   (!found || common.LostDevice_countsMore(word, lost)) {
			lost, found = word, true
		}
	}
	return
}

// The user's word about a computer that is off the list, signed with the open account key. Later
// than the one that is there, as it is the user's newest: that one can be from a computer whose
// clock is ahead, and would count until the clock here has caught up.
//
// The user has just picked the computer by the name that was shown, so it keeps that name, also if
// it had only given it to itself, unless another one that is left has the same.
Config_callDeviceLost :: proc(
	config: ^Config,
	deviceKey: common.DevicePublicKeyBytes,
	since, nowMS: u64,
) -> common.DeviceListError {
	accountKey, ok := Config_accountPrivateKey(config^)
	defer crypto.zero_explicit(&accountKey, size_of(accountKey))
	if !ok {
		return .BadSigningKey
	}
	saidAt := nowMS
	if known, isKnown := Config_lostWord(config^, deviceKey); isKnown {
		saidAt = max(saidAt, min(known.saidAt, max(u64) - 1) + 1)
	}
	lost, signed := common.signLostDevice(accountKey, deviceKey, since, saidAt)
	if !signed {
		return .BadSigningKey
	}
	name := strings.clone(Config_deviceName(config^, deviceKey), context.temp_allocator)
	Config_learnLostDevice(config, lost)
	if len(name) > 0 &&
	   len(Config_deviceName(config^, deviceKey)) == 0 &&
	   !Config_otherIsNamed(config^, deviceKey, name) {
		Config_nameDevice(config, deviceKey, name, nowMS)
	}
	return .None
}

@(private = "file")
Config_otherIsNamed :: proc(
	config: Config,
	deviceKey: common.DevicePublicKeyBytes,
	name: string,
) -> bool {
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	for device in known.devices {
		if device.deviceKey != deviceKey &&
		   device.removedAt == 0 &&
		   Config_deviceName(config, device.deviceKey) == name {
			return true
		}
	}
	return false
}

// ── In the running client ────────────────────────────────────────

// The lost computers of this account, checked. Borrowed, until the config's change or the lists do.
State_lostDevices :: proc(state: ^State) -> []common.LostDevice {
	known := State_ownDeviceLists(state) // with other lists it forgets the lost ones as well
	own := &state.ownDevices
	if !slice.equal(own.lostSource[:], state.config.lost_devices[:]) {
		OwnDevices_forgetLost(own)
		for text in state.config.lost_devices {
			append(&own.lostSource, strings.clone(text))
		}
		own.lost = Config_lostDevicesOf(state.config, known)
	}
	return own.lost[:]
}

OwnDevices_forgetLost :: proc(own: ^OwnDevices) {
	for text in own.lostSource {
		delete(text)
	}
	delete(own.lostSource)
	own.lostSource = nil
	delete(own.lost)
	own.lost = nil
}

// The user's word about the computer that goes by deviceKey now, if it was lost.
State_lostDevice :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	lost: common.LostDevice,
	found: bool,
) {
	known := State_ownDeviceLists(state)
	current := common.KnownDeviceLists_currentDevice(known, deviceKey)
	for word in State_lostDevices(state) {
		if common.KnownDeviceLists_currentDevice(known, word.deviceKey) == current &&
		   (!found || common.LostDevice_countsMore(word, lost)) {
			lost, found = word, true
		}
	}
	return
}

// Whether one of deviceKeys was lost, so that what they passed on does not count.
State_anyIsLost :: proc(state: ^State, deviceKeys: []common.DevicePublicKeyBytes) -> bool {
	for deviceKey in deviceKeys {
		if _, isLost := State_lostDevice(state, deviceKey); isLost {
			return true
		}
	}
	return false
}

// Takes in what the user said on another computer. False when it could not be stored.
State_learnLostDevice :: proc(state: ^State, lost: common.LostDevice) -> bool {
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	return !Config_learnLostDevice(&next, lost) || State_changeDevices(state, &next)
}

// Takes a computer that was lost or stolen off the account's list (section 12). since: from when on
// somebody else may have had it (Unix seconds), 0 if the user does not know. Locked without the
// open account key (State_useAccountKey). As with State_removeDevice it is done as well when
// another computer has removed it meanwhile.
State_removeLostDevice :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
	since: u64,
) -> DeviceChange {
	if own, ok := Config_deviceKey(state.config); !ok || own == deviceKey {
		return .NotPossible
	}
	if !Config_canSignLists(state.config) {
		return .Locked
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	err := Config_removeLostDevice(&next, deviceKey, since, ownNowMS())
	if err != .None && err != .AlreadyRemoved {
		return deviceChangeOf(err)
	}
	if word, _ := Config_lostWord(next, deviceKey); err != .None && word.since != since {
		return .NotPossible // The word was all that there was to do, and it does not count.
	}
	Config_goneIsDone(&next, deviceKey)
	if !State_changeDevices(state, &next) {
		return .NotSaved
	}
	fmt.println("[Info] A computer of the account was removed because it was lost")
	if err == .None {
		State_shareOwnChange(state)
	}
	return .Done
}

// The config knows of another lost computer, or one that it knew of is off the list now
// (State_changeDevices): what that one said is taken back from every key store.
// A store that is not there yet has its turn when it is read (State_e2eeEnsureStore), and one that
// cannot be written, or that the client did not get to, at the next start.
State_lostDevicesChanged :: proc(state: ^State) {
	state.ownMessages.knowsLost = false
	State_e2eeLoadStores(state)
	for &e2ee in state.e2ee {
		if State_takeBackLost(state, &e2ee) {
			State_e2eeSaveStore(state, &e2ee)
			State_directKeysChanged(state, e2ee.serverID)
		}
	}
}

// Takes back in one key store what the lost computers said. Returns whether it has to be saved. For
// a store that this build only reads it is done in memory.
State_takeBackLost :: proc(state: ^State, e2ee: ^ServerE2EEState) -> (changed: bool) {
	if !e2ee.store.loaded ||
	   !KeyStore_takeBack(
			   &e2ee.store,
			   State_ownDeviceLists(state),
			   State_lostDevices(state),
			   e2eeNowUnix(),
		   ) {
		return false
	}
	State_roomLostChanged(state)
	return e2ee.store.writable
}
