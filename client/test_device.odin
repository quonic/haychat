package client

import "../common"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// A second computer for an account, in a build for tests only (#86 MD3,
// docs/plan/2026-12-24-multi-device.md): until MD5 no user can add one, and a server takes device
// lists only in such a build too (DEVICE_LISTS_ENABLED). dev/device-proof.sh uses this.
//
// The file test-device.json next to config.json has this device's key, when it is not the account
// key, and the account's device lists. The harness's device-add and device-remove write it. Nothing
// about devices goes into config.json before MD5.
//
// A normal build has nothing of this: it does not read the file and has none of these procedures
// (testDeviceFileIsAbsentFromNormalBuilds, run by check.sh in both builds). The harness's commands
// for it are in headless_device.odin.

HAYCHAT_TEST_DEVICE_LISTS :: #config(HAYCHAT_TEST_DEVICE_LISTS, false)

when HAYCHAT_TEST_DEVICE_LISTS {
	TEST_DEVICE_FILE :: "test-device.json"

	TestDeviceFile :: struct {
		device_private_key: string, // Hex; "" for the device whose key is the account key
		device_lists:       [dynamic]string, // Hex
	}

	// The file's lists, for every server this profile signs in to. Owned.
	testDeviceLists: [dynamic][]u8

	// Called by loadConfig. False, with an error in the log, for a file that cannot be used.
	testDeviceLoad :: proc(config: ^Config, configDir: string) -> bool {
		path := fmt.tprintf("%s/%s", configDir, TEST_DEVICE_FILE)
		if !os.exists(path) {
			return true
		}
		data, readErr := os.read_entire_file(path, context.temp_allocator)
		file: TestDeviceFile
		if readErr != nil ||
		   json.unmarshal(data, &file, allocator = context.temp_allocator) != nil {
			fmt.eprintfln("[Error] %s cannot be read", path)
			return false
		}
		if len(file.device_private_key) > 0 {
			privateKey, keyOK := common.identityPrivateKeyFromHex(file.device_private_key)
			publicKey, publicOK := common.identityPublicKeyFromPrivateKey(privateKey)
			if !keyOK || !publicOK {
				fmt.eprintfln("[Error] %s has no valid device key", path)
				return false
			}
			config.device = {true, privateKey, common.DevicePublicKeyBytes(publicKey)}
			crypto.zero_explicit(&privateKey, size_of(privateKey))
		}
		testDeviceListsClear()
		for text in file.device_lists {
			list := make([]u8, len(text) / 2)
			append(&testDeviceLists, list)
			if !common.decodeHexIntoBuffer(text, list) {
				fmt.eprintfln("[Error] %s has a damaged list", path)
				return false
			}
		}
		fmt.printfln("[Info] Test device: %d lists", len(testDeviceLists))
		return true
	}

	testDeviceListsClear :: proc() {
		for list in testDeviceLists {
			delete(list)
		}
		delete(testDeviceLists)
		testDeviceLists = nil
	}

	State_testDeviceListsLearn :: proc(state: ^State, serverID: int) -> bool {
		return State_ownListsLearn(state, serverID, testDeviceLists[:])
	}

	@(private = "file")
	testDeviceWrite :: proc(
		dir: string,
		privateKey: Maybe(common.IdentityPrivateKeyBytes),
	) -> bool {
		file := TestDeviceFile {
			device_lists = make([dynamic]string, context.temp_allocator),
		}
		if key, ok := privateKey.?; ok {
			file.device_private_key = testDeviceHex(key[:])
		}
		for list in testDeviceLists {
			append(&file.device_lists, testDeviceHex(list))
		}
		data, err := json.marshal(file, allocator = context.temp_allocator)
		path := fmt.tprintf("%s/%s", dir, TEST_DEVICE_FILE)
		return err == nil && writeFileAtomically(path, data) == nil
	}

	testDeviceHex :: proc(data: []u8) -> string {
		builder := strings.builder_make(context.temp_allocator)
		for value in data {
			fmt.sbprintf(&builder, "%02x", value)
		}
		return strings.to_string(builder)
	}

	// The account's devices as this profile knows them on serverID, in the temporary allocator.
	State_testDevices :: proc(state: ^State, serverID: int) -> [dynamic]common.DeviceEntry {
		devices := make([dynamic]common.DeviceEntry, context.temp_allocator)
		if pin := State_ownPin(state, serverID); pin != nil {
			append(&devices, ..pin.known.devices[:])
			return devices
		}
		ownKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
		append(&devices, common.accountKeyDevice(ownKey))
		return devices
	}

	// Signs devices as the account's new list, keeps it in this profile's file, and gives it to
	// every server that this profile is signed in to.
	State_testDevicesStore :: proc(
		state: ^State,
		devices: []common.DeviceEntry,
	) -> (
		errorText: string,
	) {
		accountKey, keyOK := common.identityPrivateKeyFromHex(state.config.private_key)
		defer crypto.zero_explicit(&accountKey, size_of(accountKey))
		if !keyOK {
			return "no account key"
		}
		buffer: [common.DEVICE_LIST_MAX_BYTES]u8
		size, err := common.signDeviceList(accountKey, u64(e2eeNowUnix()), devices, buffer[:])
		if err != .None {
			return fmt.tprintf("the list cannot be signed: %v", err)
		}
		list := make([]u8, size)
		copy(list, buffer[:size])
		append(&testDeviceLists, list)
		privateKey: Maybe(common.IdentityPrivateKeyBytes)
		if state.config.device.isSet {
			privateKey = state.config.device.privateKey
		}
		if !testDeviceWrite(State_profileDir(state), privateKey) {
			return "the device file cannot be written"
		}
		for server in state.config.servers {
			if !State_isServerConnected(state, server.id) ||
			   !State_ownListsLearn(state, server.id, testDeviceLists[:]) {
				continue
			}
			State_e2eeSaveStore(state, State_e2eeServer(state, server.id))
			State_e2eeAskAgain(state, server.id, State_selfUserID(state, server.id))
			State_e2eeOwnListsChanged(state, server.id)
		}
		return ""
	}

	// Writes a profile for another computer of this account into dir, which is what
	// XDG_CONFIG_HOME/haychat is for the client that will use it, and puts its new key on the
	// account's list. The profile has the account and its servers, and encryption keys of its own.
	State_testDeviceAdd :: proc(
		state: ^State,
		serverID: int,
		dir: string,
	) -> (
		deviceKey: common.DevicePublicKeyBytes,
		errorText: string,
	) {
		if os.exists(dir) {
			return {}, "the directory is there already"
		}
		privateKey, publicKey, keyOK := common.generateIdentityKeyPair()
		defer crypto.zero_explicit(&privateKey, size_of(privateKey))
		deviceKey = common.DevicePublicKeyBytes(publicKey)
		if !keyOK || os.make_directory_all(dir) != nil {
			return {}, "no key or no directory"
		}
		devices := State_testDevices(state, serverID)
		now := u64(e2eeNowUnix())
		if State_ownPin(state, serverID) == nil {
			// The account's first list, which says since when the account key is a device.
			devices[0].addedAt = now
		}
		if err := common.addDevice(&devices, deviceKey, now); err != .None {
			return {}, fmt.tprintf("the device cannot be added: %v", err)
		}
		if errorText = State_testDevicesStore(state, devices[:]); len(errorText) > 0 {
			return {}, errorText
		}

		config := Config_clone(state.config)
		defer Config_deinit(&config)
		common.wipeAndDeleteString(&config.encryption_private_key)
		delete(config.encryption_public_key)
		delete(config.encryption_key_signature)
		common.wipeAndDeleteString(&config.encryption_kem_seed)
		delete(config.device_id)
		config.encryption_public_key = ""
		config.encryption_key_signature = ""
		config.encryption_key_created_at = 0
		config.device_id = ""
		if !testDeviceWrite(dir, privateKey) ||
		   !writeConfigFile(fmt.tprintf("%s/config.json", dir), config, {.Flush}) {
			return {}, "the profile cannot be written"
		}
		return deviceKey, ""
	}

	State_testDeviceRemove :: proc(
		state: ^State,
		serverID: int,
		deviceKey: common.DevicePublicKeyBytes,
	) -> (
		errorText: string,
	) {
		devices := State_testDevices(state, serverID)
		if err := common.removeDevice(&devices, deviceKey, u64(e2eeNowUnix())); err != .None {
			return fmt.tprintf("the device cannot be removed: %v", err)
		}
		return State_testDevicesStore(state, devices[:])
	}
} else {
	testDeviceLoad :: proc(_: ^Config, _: string) -> bool {
		return true
	}

	State_testDeviceListsLearn :: proc(_: ^State, _: int) -> bool {
		return false
	}
}
