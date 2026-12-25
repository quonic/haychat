package client

import "../common"
import "core:fmt"
import "core:os"
import "core:testing"

// Normal builds have no second device at all: no file is read, no command exists and no
// procedure of either.
@(test)
testDeviceFileIsAbsentFromNormalBuilds :: proc(t: ^testing.T) {
	names := [?]struct {
		name:    string,
		defined: bool,
	} {
		{"the file's name", #defined(TEST_DEVICE_FILE)},
		{"its lists", #defined(testDeviceLists)},
		{"adding a device", #defined(State_testDeviceAdd)},
		{"removing a device", #defined(State_testDeviceRemove)},
		{"signing a list", #defined(State_testDevicesStore)},
	}
	for entry in names {
		testing.expectf(
			t,
			entry.defined == HAYCHAT_TEST_DEVICE_LISTS,
			"expected %s only in a HAYCHAT_TEST_DEVICE_LISTS build",
			entry.name,
		)
	}
	hasCommand := false
	for command in headlessCommandTable() {
		hasCommand ||= command.name == "device-add"
	}
	testing.expect_value(t, hasCommand, HAYCHAT_TEST_DEVICE_LISTS)
}

when HAYCHAT_TEST_DEVICE_LISTS {
	// What dev/device-proof.sh builds on: device-add writes a profile that is the same account
	// with a device key and encryption keys of its own, on a list that both know, and
	// device-remove takes it off. testDeviceLists belongs to this test, so it runs apart from the
	// suite (check.sh).
	@(test)
	testDeviceAddWritesAnotherComputer :: proc(t: ^testing.T) {
		dmTestBegin(t)
		defer free_all(context.temp_allocator)
		defer testDeviceListsClear()
		pattern := "haychat-device-*"
		root, dirErr := os.make_directory_temp("", pattern, context.temp_allocator)
		assert(dirErr == nil, "expected a directory")
		defer os.remove_all(root)
		_, serverKey, _ := common.generateIdentityKeyPair()
		desktop := dmTestState(serverKey, DM_E2EE_TEST_ALICE)
		defer State_deinit(&desktop)
		assert(os.make_directory_all(fmt.tprintf("%s/first/keys", root)) == nil, "no directory")
		delete(desktop.keyStoreDir)
		desktop.keyStoreDir = fmt.aprintf("%s/first/keys", root)

		dir := fmt.tprintf("%s/second", root)
		key, failure := State_testDeviceAdd(&desktop, DM_E2EE_TEST_SERVER, dir)
		assert(failure == "", failure)
		_, failure = State_testDeviceAdd(&desktop, DM_E2EE_TEST_SERVER, dir)
		assert(failure != "", "expected a directory that is there to be left alone")
		config, found, err := readConfigFile(fmt.tprintf("%s/config.json", dir))
		defer Config_deinit(&config)
		assert(found && err.kind == .None, fmt.tprintf("expected a profile, got %v", err))
		assert(
			config.private_key == desktop.config.private_key &&
			len(config.servers) == len(desktop.config.servers) &&
			config.encryption_private_key == "" &&
			config.encryption_kem_seed == "" &&
			config.device_id == "",
			"expected the account and its servers, and no key or ID of the first computer",
		)
		// Both files say the same of the account's devices, and only the second has a device key.
		first: Config
		for path in ([]string{fmt.tprintf("%s/first", root), dir}) {
			loaded := path == dir ? &config : &first
			assert(testDeviceLoad(loaded, path), "expected the device file read")
			assert(len(testDeviceLists) == 1, "expected the account's one list")
		}
		assert(
			!first.device.isSet && config.device.isSet && config.device.publicKey == key,
			"expected the new key in the second profile only",
		)

		assert(State_testDeviceRemove(&desktop, DM_E2EE_TEST_SERVER, key) == "", "not removed")
		devices := State_testDevices(&desktop, DM_E2EE_TEST_SERVER)
		assert(len(devices) == 2, fmt.tprintf("expected both still listed, got %v", devices))
		for device in devices {
			assert(
				(device.removedAt != 0) == (device.deviceKey == key),
				fmt.tprintf("expected only the second computer removed, got %v", devices),
			)
		}
	}
}
