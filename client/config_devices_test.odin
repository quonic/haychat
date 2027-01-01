package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// What config.json has of the account's devices (config_devices.odin), without a server: the lists,
// this computer's own key and the encryption keys that it had before.

@(private = "file")
NOW :: u64(1_800_000_000)

// A profile whose account has its first list. Free it with Config_deinit.
@(private = "file")
listedConfig :: proc() -> Config {
	config := testConfigWithServers({})
	assert(ensureEncryptionKey(&config), "expected an encryption key")
	accountKey, _ := common.identityPrivateKeyFromHex(config.private_key)
	publicKey, _ := common.identityPublicKeyFromHex(config.public_key)
	entries := [?]common.DeviceEntry {
		{deviceKey = common.DevicePublicKeyBytes(publicKey), addedAt = NOW - 10},
	}
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size, err := common.signDeviceList(accountKey, NOW - 10, entries[:], buffer[:])
	assert(err == .None, "expected a first list")
	learnt(&config, buffer[:size])
	return config
}

@(private = "file")
learnt :: proc(config: ^Config, lists: ..[]u8) -> DeviceListsLearned {
	learned, ok := Config_learnDeviceLists(config, lists, NOW)
	assert(ok, "expected the lists taken in")
	return learned
}

@(private = "file")
devicesOf :: proc(config: Config) -> []common.DeviceEntry {
	known, ok := Config_deviceLists(config, context.temp_allocator)
	assert(ok, "expected valid lists")
	return known.devices[:]
}

// The account of config, for lists that another computer of it signs.
@(private = "file")
accountOf :: proc(config: Config) -> TestDeviceAccount {
	account := testDeviceAccount(1)
	privateKey, _ := common.identityPrivateKeyFromHex(config.private_key)
	publicKey, _ := common.identityPublicKeyFromHex(config.public_key)
	account.first = {privateKey, common.DevicePublicKeyBytes(publicKey)}
	clear(&account.devices)
	append(&account.devices, ..devicesOf(config))
	return account
}

@(private = "file")
hasKey :: proc(config: Config, id: common.EncryptionKeyID) -> bool {
	return slice.contains(Config_heldKeys(config)[:], id)
}

@(test)
testAnAccountGetsItsFirstDeviceList :: proc(t: ^testing.T) {
	config := testConfigWithServers({})
	defer Config_deinit(&config)
	testing.expect(t, Config_ensureDeviceList(&config, NOW), "expected a list")
	devices := devicesOf(config)
	testing.expect_value(t, len(devices), 1)
	key, _ := Config_deviceKey(config)
	testing.expect_value(t, devices[0], common.DeviceEntry{deviceKey = key, addedAt = NOW})
	testing.expect_value(t, len(config.device_lists[0]), 2 * 155)
	testing.expect(t, Config_ownDeviceIndex(config, key) == 0, "expected the user to know of it")
	testing.expect(t, !Config_ensureDeviceList(&config, NOW + 5), "expected one list")
	testing.expect_value(t, len(config.older_encryption_keys), 0)
}

@(test)
testARemovalBringsANewEncryptionKey :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	first := Config_encryptionKeyID(config)
	createdAt := config.encryption_key_created_at
	account := accountOf(config)
	laptop := TestDeviceAccount_add(&account, NOW + 1)
	added := TestDeviceAccount_list(account, NOW + 1)

	testing.expect_value(t, learnt(&config, added), DeviceListsLearned{changed = true})
	testing.expect_value(t, Config_encryptionKeyID(config), first)
	testing.expect_value(t, learnt(&config, added), DeviceListsLearned{})

	TestDeviceAccount_remove(&account, laptop, NOW + 2)
	removed := TestDeviceAccount_list(account, NOW + 2)
	testing.expect_value(t, learnt(&config, removed), DeviceListsLearned{true, true})
	second := Config_encryptionKeyID(config)
	testing.expect(t, second != first && second != {}, "expected a new encryption key")
	testing.expect(t, config.encryption_key_created_at > createdAt, "expected a newer one")
	testing.expect(t, hasKey(config, first), "expected the first key kept for opening")
	testing.expect(t, Config_hasDeviceLists(config, {removed}), "expected the list with it")

	// The same removal again, in the same list, in an older one, and in one of another computer.
	for &device in account.devices {
		device.removedAt += device.removedAt != 0 ? 7 : 0
	}
	again := TestDeviceAccount_list(account, NOW + 9)
	for list in ([][]u8{removed, added, again}) {
		testing.expect(t, !learnt(&config, list).newKey, "expected no key for a known removal")
	}
	testing.expect_value(t, Config_encryptionKeyID(config), second)

	// Another account's list says nothing here.
	stranger := testDeviceAccount(2)
	other := TestDeviceAccount_add(&stranger, NOW)
	TestDeviceAccount_remove(&stranger, other, NOW)
	strange := TestDeviceAccount_list(stranger, NOW)
	testing.expect_value(t, learnt(&config, strange), DeviceListsLearned{})
}

// What the account key's own entry and this computer's say does not make the encryption key one
// that somebody else has (section 10.5).
@(test)
testSomeRemovalsBringNoNewKey :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	assert(Config_becomeDevice(&config, NOW) == .None, "expected a device")
	keyID := Config_encryptionKeyID(config)
	account := accountOf(config)
	assert(
		common.removeDevice(&account.devices, account.first.key, NOW) == .None,
		"expected the account key's device removed",
	)
	TestDeviceAccount_add(&account, NOW)
	learned := learnt(&config, TestDeviceAccount_list(account, NOW))
	testing.expect_value(t, learned, DeviceListsLearned{changed = true})
	deviceKey, _ := Config_deviceKey(config)
	assert(common.removeDevice(&account.devices, deviceKey, NOW) == .None, "expected it removed")
	learned = learnt(&config, TestDeviceAccount_list(account, NOW))
	testing.expect_value(t, learned, DeviceListsLearned{changed = true})
	testing.expect_value(t, Config_encryptionKeyID(config), keyID)
}

@(test)
testAProfileBecomesADevice :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	first := Config_encryptionKeyID(config)
	accountDevice, _ := Config_deviceKey(config)
	testing.expect_value(t, Config_becomeDevice(&config, NOW), common.DeviceListError.None)
	deviceKey, _ := Config_deviceKey(config)
	testing.expect(t, deviceKey != accountDevice, "expected a key of its own")
	devices := devicesOf(config)
	testing.expect_value(t, len(devices), 2)
	status := common.signInDeviceStatus(
		common.IdentityPublicKeyBytes(accountDevice),
		devices,
		deviceKey,
	)
	testing.expect_value(t, status, common.DatabaseDeviceStatus.Accepted)
	testing.expect_value(t, len(config.device_lists), 1)
	testing.expect(t, Config_encryptionKeyID(config) != first, "expected a new encryption key")
	testing.expect(t, hasKey(config, first), "expected the shared key kept")
	testing.expect(t, Config_ownDeviceIndex(config, deviceKey) < 0, "expected the caller to say it")
	known, _ := Config_deviceLists(config, context.temp_allocator)
	names, _ := common.KnownDeviceLists_names(&known)
	bundle, ok := Config_deviceKeyBundle(config, {}, names)
	testing.expect(t, ok && bundle.signed.tag == common.deviceTag(deviceKey), "its bundle")

	// Everything comes back from the file, and the older key still opens.
	dir := configTestCreateTempDir("haychat_devices")
	defer configTestRemovePathIfExists(dir)
	path := fmt.tprintf("%s/config.json", dir)
	assert(writeConfigFile(path, config, {.Flush}), "expected the file written")
	loaded, _, err := readConfigFile(path)
	defer Config_deinit(&loaded)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.None)
	loadedKey, _ := Config_deviceKey(loaded)
	testing.expect_value(t, loadedKey, deviceKey)
	testing.expect_value(t, Config_encryptionKeyID(loaded), Config_encryptionKeyID(config))
	testing.expect(t, hasKey(loaded, first), "expected the older key loaded")
	testing.expect(t, slice.equal(devicesOf(loaded), devices), "expected the same devices")
	testing.expect_value(t, len(loaded.own_devices), len(config.own_devices))
}

// The sixth computer is refused, and takes the place of one that the user names.
@(test)
testASixthComputerTakesAPlace :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	account := accountOf(config)
	others: [4]TestDevice
	for &other in others {
		other = TestDeviceAccount_add(&account, NOW)
	}
	learnt(&config, TestDeviceAccount_list(account, NOW))
	sixth := Config_clone(config)
	defer Config_deinit(&sixth)
	refused := Config_becomeDevice(&sixth, NOW)
	testing.expect_value(t, refused, common.DeviceListError.TooManyActive)

	accepted := Config_clone(config)
	defer Config_deinit(&accepted)
	gone := [?]common.DevicePublicKeyBytes{others[2].key}
	testing.expect_value(
		t,
		Config_becomeDevice(&accepted, NOW, gone[:]),
		common.DeviceListError.None,
	)
	deviceKey, _ := Config_deviceKey(accepted)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := common.activeDevices(TestDeviceAccount_key(account), devicesOf(accepted), &buffer)
	testing.expect_value(t, len(active), 5)
	hasOwn, hasGone := false, false
	for device in active {
		hasOwn ||= device.deviceKey == deviceKey
		hasGone ||= device.deviceKey == others[2].key
	}
	testing.expect(t, hasOwn && !hasGone, "expected the new one in the place of the named one")

	// The only other one can go at the same time.
	alone := listedConfig()
	defer Config_deinit(&alone)
	accountDevice, _ := Config_deviceKey(alone)
	gone = {accountDevice}
	Error :: common.DeviceListError
	testing.expect_value(t, Config_becomeDevice(&alone, NOW, gone[:]), Error.None)
	testing.expect_value(t, Config_removeDevice(&alone, accountDevice, NOW), Error.AlreadyRemoved)
	own, _ := Config_deviceKey(alone)
	testing.expect_value(t, Config_removeDevice(&alone, own, NOW), Error.LastDevice)
}

// More lists than a signature can name become one.
@(test)
testManyListsAreJoined :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	account := accountOf(config)
	lists: [common.DEVICE_LISTS_NAMED_MAX + 1][]u8
	for &list in lists {
		fork := account
		fork.devices = slice.to_dynamic(account.devices[:], context.temp_allocator)
		device := TestDeviceAccount_add(&fork, NOW)
		TestDeviceAccount_remove(&fork, device, NOW)
		list = TestDeviceAccount_list(fork, NOW)
	}
	testing.expect(t, learnt(&config, ..lists[:]).newKey, "expected a new key")
	testing.expect_value(t, len(config.device_lists), 1)
	testing.expect_value(t, len(devicesOf(config)), 1 + len(lists))
	testing.expect_value(t, len(config.older_encryption_keys), 1)
}

// Names of the account's computers: the one that was given here goes first, then the one that the
// computer gave itself, else the newest that another one gave. A copy of a profile takes them along
// as the word of the first computer, as long as that one is in use.
@(test)
testWhoNamedTheComputers :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	first, _ := Config_deviceKey(config)
	phone, tablet := testDevice().key, testDevice().key
	learn :: proc(
		config: ^Config,
		of, from: common.DevicePublicKeyBytes,
		name: string,
		at: u64,
	) -> bool {
		return Config_learnDeviceName(config, of, from, name, at, at)
	}
	testing.expect_value(t, Config_deviceName(config, phone), "")
	testing.expect(t, learn(&config, phone, tablet, "Old", 5), "a first name")
	testing.expect(t, !learn(&config, phone, tablet, "Older", 5), "no newer one")
	testing.expect(t, learn(&config, phone, first, "New", 9), "by another one")
	testing.expect_value(t, Config_deviceName(config, phone), "New")
	testing.expect(t, learn(&config, phone, tablet, "Newest", 10), "a later one")
	testing.expect_value(t, Config_deviceName(config, phone), "Newest")
	testing.expect(t, !learn(&config, phone, tablet, "", 11), "no empty name")
	testing.expect(t, !learn(&config, phone, tablet, "a\nb", 11), "no line break")

	// No time is later than the moment it was heard, and the order of one computer's names stays.
	testing.expect(
		t,
		Config_learnDeviceName(&config, phone, tablet, "For ever", max(u64), 12),
		"expected any time taken",
	)
	testing.expect_value(t, Config_deviceName(config, phone), "For ever")
	testing.expect(t, learn(&config, phone, first, "After it", 13), "expected a later name")
	testing.expect_value(t, Config_deviceName(config, phone), "After it")
	testing.expect(t, !learn(&config, phone, tablet, "Again", 14), "expected one that is older there")

	testing.expect(t, learn(&config, phone, phone, "Itself", 1), "its own name for itself")
	testing.expect(t, learn(&config, phone, first, "The other", 20), "a later one by another")
	name, from := Config_deviceNameFrom(config, phone)
	testing.expect_value(t, name, "Itself")
	testing.expect_value(t, from, phone)
	testing.expect(t, Config_nameDevice(&config, phone, "Mine", 3), "a name given here")
	name, from = Config_deviceNameFrom(config, phone)
	testing.expect_value(t, name, "Mine")
	testing.expect_value(t, from, nil)

	assert(Config_becomeDevice(&config, NOW) == .None, "expected a device")
	copied := Config_clone(config)
	defer Config_deinit(&copied)
	testing.expect_value(t, copied.told_device_names[0].told_at, 12)
	Config_namesCameFrom(&copied, first, 21)
	testing.expect_value(t, len(copied.own_devices[0].name), 0)
	testing.expect_value(t, Config_deviceName(copied, phone), "Itself")
	testing.expect(t, learn(&copied, tablet, first, "Tablet", 22), "a name from there")
	testing.expect(t, learn(&copied, tablet, first, "Renamed", 23), "renamed there")
	testing.expect_value(t, Config_deviceName(copied, tablet), "Renamed")

	// The first computer is gone: whoever has its names tells them on.
	account := accountOf(config)
	TestDeviceAccount_remove(&account, account.first, NOW + 5)
	learnt(&config, TestDeviceAccount_list(account, NOW + 5))
	Config_namesCameFrom(&config, first, 24)
	testing.expect_value(t, config.own_devices[0].name, "Mine")
}

// The first computer gets a key of its own with the account's passphrase, and the others go on
// calling it what they called it: by the name from here and by those that were told, and what it
// said is its word by the new key. The name that the user gave is as old as before.
@(test)
testNamesFollowTheFirstComputersKey :: proc(t: ^testing.T) {
	first := listedConfig()
	defer Config_deinit(&first)
	account, _ := Config_deviceKey(first)
	laptop := Config_clone(first)
	defer Config_deinit(&laptop)
	assert(Config_becomeDevice(&laptop, NOW) == .None, "expected a device")
	learnt(&first, ..Config_deviceListBytes(laptop)[:])
	phone := testDevice().key
	clear(&laptop.own_devices)
	Config_nameDevice(&laptop, account, "Desktop", 3)
	Config_learnDeviceName(&laptop, account, phone, "Old PC", 4, 4)
	Config_learnDeviceName(&laptop, phone, account, "Phone", 5, 5)

	assert(Config_leaveAccountKey(&first, NOW + 1) == .None, "expected a key of its own")
	desktop, _ := Config_deviceKey(first)
	learnt(&laptop, ..Config_deviceListBytes(first)[:])
	expectNamed :: proc(
		t: ^testing.T,
		config: Config,
		device: common.DevicePublicKeyBytes,
		name: string,
		by: Maybe(common.DevicePublicKeyBytes),
		loc := #caller_location,
	) {
		title, from := Config_deviceNameFrom(config, device)
		testing.expect_value(t, title, name, loc = loc)
		testing.expect_value(t, from, by, loc = loc)
	}
	expectNamed(t, laptop, desktop, "Desktop", nil)
	expectNamed(t, laptop, phone, "Phone", desktop)
	testing.expect_value(t, len(laptop.told_device_names), 2)

	// What still comes by the old key is the same computer's.
	testing.expect(t, Config_learnDeviceName(&laptop, phone, account, "Tablet", 6, 6), "a rename")
	testing.expect(t, Config_learnDeviceName(&laptop, account, phone, "Tower", 7, 7), "another")
	testing.expect_value(t, len(laptop.told_device_names), 2)
	expectNamed(t, laptop, phone, "Tablet", desktop)

	// "It was me" gives no new name. After another one, or none, the old one does not come back.
	testing.expect(t, Config_knowDevice(&laptop, desktop), "expected it new")
	index := Config_ownDeviceIndex(laptop, desktop)
	testing.expect_value(t, laptop.own_devices[index].name, "Desktop")
	testing.expect_value(t, laptop.own_devices[index].named_at, 3)
	Config_nameDevice(&laptop, desktop, "", 8)
	expectNamed(t, laptop, desktop, "Tower", phone)

	// A copy of its folder from before that becomes a device has the names from it, by its new key.
	copied := Config_clone(laptop)
	defer Config_deinit(&copied)
	Config_nameDevice(&copied, phone, "Pocket", 9)
	Config_namesCameFrom(&copied, account, 10)
	expectNamed(t, copied, phone, "Pocket", desktop)
}

// A file with something in it that is not a key or not this account's is refused: a client without
// it would be another computer, or forget a removed one.
@(test)
testDamagedDeviceEntriesAreRefused :: proc(t: ^testing.T) {
	config := listedConfig()
	defer Config_deinit(&config)
	assert(Config_becomeDevice(&config, NOW) == .None, "expected a device")
	dir := configTestCreateTempDir("haychat_devices_damaged")
	defer configTestRemovePathIfExists(dir)
	path := fmt.tprintf("%s/config.json", dir)
	assert(writeConfigFile(path, config, {.Flush}), "expected the file written")
	data, readErr := os.read_entire_file(path, context.temp_allocator)
	assert(readErr == nil, "expected the file")
	stranger := listedConfig()
	defer Config_deinit(&stranger)
	for entry in ([?]struct {
			from, to: string,
			kind:     ConfigErrorKind,
			name:     string,
		} {
			{config.device_private_key, "00", .KeyInvalid, "device_private_key"},
			{config.older_encryption_keys[0].kem_seed, "xy", .KeyInvalid, "older_encryption_keys"},
			{config.device_lists[0], stranger.device_lists[0], .KeyMismatch, "device_lists"},
			{config.device_lists[0], "0102", .KeyMismatch, "device_lists"},
		}) {
		text, _ := strings.replace(string(data), entry.from, entry.to, 1, context.temp_allocator)
		assert(os.write_entire_file(path, text) == nil, "expected the changed file written")
		loaded, _, err := readConfigFile(path)
		defer Config_deinit(&loaded)
		defer ConfigError_deinit(&err)
		testing.expectf(
			t,
			err.kind == entry.kind && err.name == entry.name,
			"for %s: %v",
			entry.name,
			err,
		)
	}
}

// A profile as v0.1.0-rc7 wrote it, which is the oldest one that testers have.
@(private = "file")
rc7Config :: proc(config: Config) -> string {
	return fmt.tprintf(
		`{{"private_key":"%s","public_key":"%s","display_name":"Alice","servers":[{{"id":1,` +
		`"name":"home","short_name":"H","host":"127.0.0.1","port":12345,` +
		`"pinned_server_public_key":"%s","pinned_server_fingerprint":"%s","user_voice":[],` +
		`"use_invite_code":false}}],"device_id":"00112233445566778899aabbccddeeff",` +
		`"encryption_private_key":"%s","encryption_public_key":"%s",` +
		`"encryption_key_signature":"%s","encryption_key_created_at":%d,` +
		`"encryption_kem_seed":"%s"}}`,
		config.private_key,
		config.public_key,
		strings.repeat("5e", 32, context.temp_allocator),
		strings.repeat("c7", 32, context.temp_allocator),
		config.encryption_private_key,
		config.encryption_public_key,
		config.encryption_key_signature,
		config.encryption_key_created_at,
		config.encryption_kem_seed,
	)
}

// The first start with an old profile, which fails to save at every step in turn, and the start
// after that. The account keeps its keys, the only computer stays the one whose key is the account
// key, and what the first start may have told the servers fits what the second one says.
@(test)
testTheFirstStartOfAnOlderProfile :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		testSkipped("only on Linux")
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	dir := configTestCreateTempDir("haychat_first_start")
	defer configTestRemovePathIfExists(dir)
	os.make_directory(fmt.tprintf("%s/haychat", dir))
	path := fmt.tprintf("%s/haychat/config.json", dir)
	made := testConfigWithServers({})
	defer Config_deinit(&made)
	assert(ensureEncryptionKey(&made), "expected an encryption key")
	text := rc7Config(made)

	@(thread_local)
	failsAt: Maybe(FileWriteStep)
	defer fileWriteTestHook = nil
	for step in ([]Maybe(FileWriteStep){.Create, .Mode, .Write, .Flush, .Rename, nil}) {
		assert(os.write_entire_file(path, text) == nil, "expected the old profile")
		failsAt = step
		fileWriteTestHook = proc(step: FileWriteStep, _: string) -> bool {
			return step == failsAt
		}
		first, err := configTestTryLoadFrom(dir)
		defer Config_deinit(&first)
		fileWriteTestHook = nil
		assert(err.kind == .None, fmt.tprintf("%v: expected it to start, got %v", step, err))
		saved := string(keyBackupTestReadFile(path))
		testing.expectf(t, (saved == text) == (step != nil), "%v: got %s", step, saved)
		testing.expect_value(t, strings.contains(saved, "device_id"), step != nil)

		second, secondErr := configTestTryLoadFrom(dir)
		defer Config_deinit(&second)
		assert(secondErr.kind == .None, fmt.tprintf("%v: expected it again, got %v", step, err))
		for config in ([]Config{first, second}) {
			testing.expect_value(t, config.private_key, made.private_key)
			testing.expect_value(t, config.encryption_kem_seed, made.encryption_kem_seed)
			testing.expect_value(t, config.encryption_private_key, made.encryption_private_key)
			testing.expect_value(t, config.display_name, "Alice")
			testing.expect_value(t, len(config.servers), 1)
			testing.expect_value(t, len(config.older_encryption_keys), 0)
			testing.expect(t, !config.device.isSet, "expected the account key to go on signing")
			testing.expect_value(t, len(config.device_lists), 1)
		}
		// The server has the list of the first start.
		learned := learnt(&second, ..Config_deviceListBytes(first)[:])
		testing.expectf(t, !learned.newKey, "%v: expected no new key", step)
		devices := devicesOf(second)
		testing.expect_value(t, len(devices), 1)
		key, _ := Config_deviceKey(second)
		testing.expect(t, devices[0].deviceKey == key, "expected this computer")
		testing.expect_value(t, len(second.own_devices), 1)
	}
}

// The profile knows the newest key backups that it wrote, each file once, and a copy of the config
// has them too.
@(test)
testKeyBackupsAreNoted :: proc(t: ^testing.T) {
	config: Config
	defer Config_deinit(&config)
	Config_noteKeyBackup(&config, "a.hckeys", 1, 5)
	Config_noteKeyBackup(&config, "b.hckeys", 2, 5)
	Config_noteKeyBackup(&config, "a.hckeys", 3, 5)
	testing.expect_value(t, len(config.key_backups), 2)
	testing.expect_value(t, config.key_backups[0].path, "b.hckeys")
	testing.expect_value(t, config.key_backups[1].made_at, 3)
	for index in 0 ..< KEY_BACKUPS_NOTED_MAX {
		Config_noteKeyBackup(&config, fmt.tprintf("%d.hckeys", index), u64(10 + index), 6)
	}
	testing.expect_value(t, len(config.key_backups), KEY_BACKUPS_NOTED_MAX)
	testing.expect_value(t, config.key_backups[0].path, "0.hckeys")

	clone := Config_clone(config)
	defer Config_deinit(&clone)
	testing.expect_value(t, len(clone.key_backups), KEY_BACKUPS_NOTED_MAX)
	testing.expect_value(t, clone.key_backups[1].path, "1.hckeys")
	testing.expect_value(t, clone.key_backups[1].made_at, 11)
	testing.expect_value(t, clone.key_backups[1].locked_at, 6)
}
