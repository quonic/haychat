package client

import "../common"
import "core:fmt"
import "core:strings"

// The harness's part in several devices for an account (#86 MD3): device-list, device-add and
// device-remove, only in a build for tests (test_device.odin). dev/device-proof.sh uses them.

when HAYCHAT_TEST_DEVICE_LISTS {
	@(private = "file")
	HEADLESS_DEVICE_COMMANDS := [?]HeadlessCommand {
		{"device-list", 0, 1, .None, "device-list [USER_ID]",
			"test build: the devices of this account, or of another one, that this profile knows",
			headlessCommandDeviceList},
		{"device-add", 0, 0, .Required, "device-add DIRECTORY",
			"test build: writes a profile for another computer of this account into a new " +
			"directory, and puts its key on the account's device list", headlessCommandDeviceAdd},
		{"device-remove", 1, 0, .None, "device-remove KEY",
			"test build: takes a device off the account's list, by its key or the start of it",
			headlessCommandDeviceRemove},
	}

	// Built once; the harness has one thread.
	@(private = "file")
	headlessDeviceTable: [len(HEADLESS_COMMANDS) + len(HEADLESS_DEVICE_COMMANDS)]HeadlessCommand

	headlessCommandTable :: proc() -> []HeadlessCommand {
		copy(headlessDeviceTable[:], HEADLESS_COMMANDS[:])
		copy(headlessDeviceTable[len(HEADLESS_COMMANDS):], HEADLESS_DEVICE_COMMANDS[:])
		return headlessDeviceTable[:]
	}

	HeadlessDeviceJSON :: struct {
		key:       string,
		addedAt:   u64,
		removedAt: u64, // 0 while active
		self:      bool, // This computer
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

	@(private = "file")
	headlessCommandDeviceList :: proc(
		harness: ^HeadlessHarness,
		command: ^HeadlessParsedCommand,
	) {
		state := &harness.state
		serverID := state.selected_server_id
		selfUserID := State_selfUserID(state, serverID)
		userID := selfUserID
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
		_, ownKey, _, _ := Config_deviceKeys(state.config)
		devices := make([dynamic]HeadlessDeviceJSON, context.temp_allocator)
		if len(known.devices) == 0 {
			append(&devices, headlessDeviceEntry(common.accountKeyDevice(known.accountKey), ownKey))
		}
		for device in known.devices {
			append(&devices, headlessDeviceEntry(device, ownKey))
		}
		headlessWriteJSON(
			harness,
			HeadlessDevicesJSON{true, command.name, serverID, userID, devices[:]},
		)
	}

	@(private = "file")
	headlessDeviceEntry :: proc(
		device: common.DeviceEntry,
		ownKey: common.DevicePublicKeyBytes,
	) -> HeadlessDeviceJSON {
		key := device.deviceKey
		return {testDeviceHex(key[:]), device.addedAt, device.removedAt, key == ownKey}
	}

	@(private = "file")
	headlessCommandDeviceAdd :: proc(
		harness: ^HeadlessHarness,
		command: ^HeadlessParsedCommand,
	) {
		state := &harness.state
		directory := command.args[0]
		key, errorText := State_testDeviceAdd(state, state.selected_server_id, directory)
		if len(errorText) > 0 {
			headlessWriteError(harness, command.name, errorText)
			return
		}
		headlessWriteJSON(
			harness,
			HeadlessDeviceChangeJSON{true, command.name, testDeviceHex(key[:]), directory},
		)
	}

	@(private = "file")
	headlessCommandDeviceRemove :: proc(
		harness: ^HeadlessHarness,
		command: ^HeadlessParsedCommand,
	) {
		state := &harness.state
		serverID := state.selected_server_id
		found: [dynamic]common.DevicePublicKeyBytes
		found.allocator = context.temp_allocator
		for device in State_testDevices(state, serverID) {
			key := device.deviceKey
			if device.removedAt == 0 &&
			   strings.has_prefix(testDeviceHex(key[:]), command.args[0]) {
				append(&found, key)
			}
		}
		if len(found) != 1 {
			headlessWriteError(
				harness,
				command.name,
				fmt.tprintf("%d active devices have a key that starts so", len(found)),
			)
			return
		}
		if errorText := State_testDeviceRemove(state, serverID, found[0]); len(errorText) > 0 {
			headlessWriteError(harness, command.name, errorText)
			return
		}
		headlessWriteJSON(
			harness,
			HeadlessDeviceChangeJSON{true, command.name, testDeviceHex(found[0][:]), ""},
		)
	}
} else {
	headlessCommandTable :: proc() -> []HeadlessCommand {
		return HEADLESS_COMMANDS[:]
	}
}
