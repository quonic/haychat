package client

import "../common"
import "core:fmt"
import "core:os"
import "core:testing"

// What dev/device-proof.sh builds on: device-add writes the profile that a copy of this one is
// after it became a device, on a list that both know, and with this computer's key for opening
// only. device-remove takes it off again.
@(test)
testHeadlessDeviceAddWritesAnotherComputer :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	root, dirErr := os.make_directory_temp("", "haychat-device-*", context.temp_allocator)
	assert(dirErr == nil, "expected a directory")
	defer os.remove_all(root)
	_, serverKey, _ := common.generateIdentityKeyPair()
	desktop := dmTestState(serverKey, DM_E2EE_TEST_ALICE)
	defer State_deinit(&desktop)

	dir := fmt.tprintf("%s/second", root)
	key, failure := State_writeCopyAsDevice(&desktop, dir)
	assert(failure == "", failure)
	_, failure = State_writeCopyAsDevice(&desktop, dir)
	assert(failure != "", "expected a directory that is there to be left alone")
	config, found, err := readConfigFile(fmt.tprintf("%s/config.json", dir))
	defer Config_deinit(&config)
	assert(found && err.kind == .None, fmt.tprintf("expected a profile, got %v", err))
	assert(Config_loadDeviceKeys(&config) == "", "expected usable keys")
	written, _ := Config_deviceKey(config)
	assert(
		config.private_key == desktop.config.private_key &&
		len(config.servers) == len(desktop.config.servers) &&
		config.device_id == "" &&
		config.device.isSet &&
		written == key,
		"expected the account and its servers, and a key of its own",
	)
	assert(
		config.encryption_public_key != desktop.config.encryption_public_key &&
		len(config.older_encryption_keys) == 1 &&
		config.older_encryption_keys[0].private_key == desktop.config.encryption_private_key,
		"expected another encryption key, and this computer's kept for opening",
	)
	assert(
		len(config.device_lists) == 1 && config.device_lists[0] == desktop.config.device_lists[0],
		"expected the same list in both profiles",
	)

	testing.expect_value(t, State_removeDevice(&desktop, key), DeviceChange.Done)
	known := State_ownDeviceLists(&desktop)
	assert(len(known.devices) == 2, fmt.tprintf("expected both listed, got %v", known.devices))
	for device in known.devices {
		assert(
			(device.removedAt != 0) == (device.deviceKey == key),
			fmt.tprintf("expected only the second computer removed, got %v", known.devices),
		)
	}
}
