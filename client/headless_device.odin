package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"

// The harness's part in several devices for an account (#86; docs/testing-harness.md "Devices"):
// what Settings → Devices and the questions about this computer do, by the same procedures
// (device_changes.odin). Only device-add is the harness's own: it writes the profile that a copy
// of this one becomes on another computer (section 10.2 of docs/plan/2026-12-24-multi-device.md),
// so that a proof has several computers without waiting for each to notice that it is a copy.

HeadlessDeviceJSON :: struct {
	key:         string,
	addedAt:     u64,
	removedAt:   u64, // 0 while active
	self:        bool, // This computer
	online:      bool, // By what the servers say, like lastSeenDay (State_deviceSeen)
	lastSeenDay: int,
}

HeadlessDevicesJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	userID:   int,
	devices:  []HeadlessDeviceJSON,
}

HeadlessDeviceChangeJSON :: struct {
	ok:        bool,
	cmd:       string,
	key:       string,
	directory: string `json:"directory,omitempty"`,
}

HeadlessDeviceStatusJSON :: struct {
	ok:            bool,
	cmd:           string,
	key:           string, // This computer's
	isAccountKey:  bool,
	standing:      string, // "active", "removed" or "no_room"
	copyQuestion:  bool, // It asks whether a copy of its profile is in use
	choosing:      bool, // It asks which of five computers is not used any more
	olderKeys:     int, // Encryption keys that only open what was sent to them
	encryptionKey: string,
}

HEADLESS_DEVICE_STANDING_NAMES := [OwnDeviceStanding]string {
	.Active  = "active",
	.Removed = "removed",
	.NoRoom  = "no_room",
}

// False, with an answer to the command, in a build in which an account has one device.
@(private = "file")
headlessDevicesAreOn :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) -> bool {
	when !common.DEVICE_LISTS_ENABLED {
		headlessWriteError(harness, command.name, "an account has one device in this build")
	}
	return common.DEVICE_LISTS_ENABLED
}

@(private = "file")
headlessDeviceHex :: proc(key: common.DevicePublicKeyBytes) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for value in key {
		fmt.sbprintf(&builder, "%02x", value)
	}
	return strings.to_string(builder)
}

@(private = "file")
headlessDeviceEntry :: proc(
	state: ^State,
	device: common.DeviceEntry,
	ownKey: common.DevicePublicKeyBytes,
) -> HeadlessDeviceJSON {
	seen := State_deviceSeen(state, device.deviceKey)
	return {
		headlessDeviceHex(device.deviceKey),
		device.addedAt,
		device.removedAt,
		device.deviceKey == ownKey,
		seen.isOnline,
		seen.lastSeenDay,
	}
}

headlessCommandDeviceList :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.selected_server_id
	userID := State_selfUserID(state, serverID)
	if command.argCount > 0 {
		ok: bool
		if userID, ok = headlessParseNumber(command.args[0]); !ok || userID == 0 {
			headlessWriteError(harness, command.name, "usage: device-list [USER_ID]")
			return
		}
	}
	known, hasAccount := State_accountDevices(state, serverID, userID).?
	if !hasAccount {
		headlessWriteError(harness, command.name, "nothing is known of this account")
		return
	}
	ownKey, _ := Config_deviceKey(state.config)
	devices := make([dynamic]HeadlessDeviceJSON, context.temp_allocator)
	if len(known.devices) == 0 {
		account := common.accountKeyDevice(known.accountKey)
		append(&devices, headlessDeviceEntry(state, account, ownKey))
	}
	for device in known.devices {
		append(&devices, headlessDeviceEntry(state, device, ownKey))
	}
	headlessWriteJSON(
		harness,
		HeadlessDevicesJSON{true, command.name, serverID, userID, devices[:]},
	)
}

headlessCommandDeviceStatus :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	ownKey, _ := Config_deviceKey(state.config)
	headlessWriteJSON(
		harness,
		HeadlessDeviceStatusJSON {
			ok = true,
			cmd = command.name,
			key = headlessDeviceHex(ownKey),
			isAccountKey = !state.config.device.isSet,
			standing = HEADLESS_DEVICE_STANDING_NAMES[State_ownDeviceStanding(state)],
			copyQuestion = state.ownDevices.copyServerID != 0,
			choosing = state.ownDevices.choosing,
			olderKeys = len(state.config.older_encryption_keys),
			encryptionKey = state.config.encryption_public_key,
		},
	)
}

headlessCommandDeviceAdd :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	if !headlessDevicesAreOn(harness, command) {
		return
	}
	key, errorText := State_writeCopyAsDevice(&harness.state, command.args[0])
	if len(errorText) > 0 {
		headlessWriteError(harness, command.name, errorText)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), command.args[0]},
	)
}

// Writes into dir, which is what XDG_CONFIG_HOME/haychat is for the client that will use it, the
// profile that a copy of this one is after it became a device of its own: the account, its
// servers and new keys, with this computer's for opening what was sent to it. The list with it is
// kept here too, and goes to the servers.
State_writeCopyAsDevice :: proc(
	state: ^State,
	dir: string,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	errorText: string,
) {
	if os.exists(dir) {
		return {}, "the directory is there already"
	}
	copied := Config_clone(state.config)
	defer Config_deinit(&copied)
	if err := Config_becomeDevice(&copied, deviceNow()); err != .None {
		return {}, fmt.tprintf("the device cannot be added: %v", err)
	}
	deviceKey, _ = Config_deviceKey(copied)
	Config_knowDevice(&copied, deviceKey)
	if os.make_directory_all(dir) != nil ||
	   !writeConfigFile(fmt.tprintf("%s/config.json", dir), copied, {.Flush}) {
		return {}, "the profile cannot be written"
	}
	lists := Config_deviceListBytes(copied)
	if !State_keepOwnLists(state, lists[:]) {
		return {}, DEVICE_CHANGE_NOT_SAVED_TEXT
	}
	State_shareOwnChange(state)
	return deviceKey, ""
}

// The active device whose key starts with prefix.
@(private = "file")
headlessFindDevice :: proc(
	state: ^State,
	prefix: string,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	errorText: string,
) {
	count := 0
	for device in State_ownDeviceLists(state).devices {
		if device.removedAt == 0 &&
		   strings.has_prefix(headlessDeviceHex(device.deviceKey), prefix) {
			deviceKey = device.deviceKey
			count += 1
		}
	}
	if count != 1 {
		return {}, fmt.tprintf("%d active devices have a key that starts so", count)
	}
	return deviceKey, ""
}

headlessCommandDeviceRemove :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	if !headlessDevicesAreOn(harness, command) {
		return
	}
	state := &harness.state
	key, errorText := headlessFindDevice(state, command.args[0])
	if len(errorText) == 0 {
		errorText = deviceChangeText(State_removeDevice(state, key))
	}
	if len(errorText) > 0 {
		headlessWriteError(harness, command.name, errorText)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), ""},
	)
}

headlessCommandDeviceBecome :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	if !headlessDevicesAreOn(harness, command) {
		return
	}
	state := &harness.state
	removed: [dynamic; 1]common.DevicePublicKeyBytes
	if command.argCount > 0 {
		key, errorText := headlessFindDevice(state, command.args[0])
		if len(errorText) > 0 {
			headlessWriteError(harness, command.name, errorText)
			return
		}
		append(&removed, key)
	}
	headlessWriteDeviceChange(harness, command, State_becomeDevice(state, removed[:]))
}

headlessCommandDeviceCopy :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	isCopied := command.args[0] == "yes"
	if !isCopied && command.args[0] != "no" {
		headlessWriteError(harness, command.name, "usage: device-copy yes|no")
		return
	}
	if !headlessDevicesAreOn(harness, command) {
		return
	}
	state := &harness.state
	if state.ownDevices.copyServerID == 0 {
		headlessWriteError(harness, command.name, "nothing is asked")
		return
	}
	headlessWriteDeviceChange(harness, command, State_answerCopyQuestion(state, isCopied))
}

// The answer to a command that changed what this computer is.
@(private = "file")
headlessWriteDeviceChange :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	change: DeviceChange,
) {
	if change != .Done {
		headlessWriteError(harness, command.name, deviceChangeText(change))
		return
	}
	key, _ := Config_deviceKey(harness.state.config)
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), ""},
	)
}
