package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// A restored key backup becomes a device of its own (#86 MD5, docs/plan/2026-12-24-multi-device.md
// 10.4, keyBackupMakeDevice), and what the user is asked about the account's computers before it.
// Until the gate opens a restore takes the old keys back into use, and nothing here applies.

@(private = "file")
NOW :: 1_700_000_000

@(private = "file")
Computer :: struct {
	dir:    string, // temporary
	config: Config,
}

@(private = "file")
newComputer :: proc(root, dir, name: string) -> Computer {
	path := keyBackupTestJoin(root, dir)
	return {path, keyBackupTestProfile(path, name, "home server")}
}

// The backup that the computer writes. The caller frees contents.
@(private = "file")
backUp :: proc(computer: Computer, contents: ^KeyBackupContents) {
	stores := keyBackupTestJoin(computer.dir, KEY_STORE_DIR_NAME)
	err, _ := keyBackupCollect(contents, computer.config, nil, stores)
	assert(err == .None, fmt.tprintf("expected a backup, got %v", err))
}

// The backup restored over the computer's profile, which then has a new config, also on the disk.
@(private = "file")
restore :: proc(
	t: ^testing.T,
	computer: ^Computer,
	contents: ^KeyBackupContents,
	devices := KeyBackupDevices{},
) {
	next, err := keyBackupInstall(contents, computer.config, computer.dir, true, "", devices)
	assert(err == .None, fmt.tprintf("expected the backup restored, got %v", err))
	Config_deinit(&next)
	Config_deinit(&computer.config)
	computer.config = keyBackupTestLoadConfig(t, computer.dir)
}

@(private = "file")
keyOf :: proc(config: Config) -> common.DevicePublicKeyBytes {
	key, ok := Config_deviceKey(config)
	assert(ok, "expected a device key")
	return key
}

@(private = "file")
activeOf :: proc(config: Config) -> [dynamic]common.DevicePublicKeyBytes {
	known, _ := Config_deviceLists(config, context.temp_allocator)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	keys := make([dynamic]common.DevicePublicKeyBytes, context.temp_allocator)
	for device in common.activeDevices(known.accountKey, known.devices[:], &buffer) {
		append(&keys, device.deviceKey)
	}
	return keys
}

// Which computer a file was written by does not matter: the restored profile signs with a key that
// is in no file, seals with a new one, and still opens what was sealed for the other computer. Both
// are on the account's list, and the user knows of both.
@(test)
testARestoredBackupIsADeviceOfItsOwn :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	root := configTestCreateTempDir("hc86_restore")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	first := Config_encryptionKeyID(desktop.config)
	accountDevice := keyOf(desktop.config)
	Config_nameDevice(&desktop.config, accountDevice, "Desktop")
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	backUp(desktop, &contents)

	laptop := newComputer(root, "laptop", "Bob")
	defer Config_deinit(&laptop.config)
	bobsKey := Config_encryptionKeyID(laptop.config)
	restore(t, &laptop, &contents)
	config := laptop.config
	testing.expect_value(t, config.public_key, desktop.config.public_key)
	testing.expect(t, config.device.isSet && keyOf(config) != accountDevice, "expected a new key")
	second := Config_encryptionKeyID(config)
	testing.expect(t, second != first, "expected a new encryption key")
	testing.expect(
		t,
		slice.equal(Config_heldKeys(config)[:], []common.EncryptionKeyID{first}),
		"expected the desktop's key for opening, and nothing of Bob's",
	)
	testing.expect(t, second != bobsKey, "expected a key of its own")
	active := activeOf(config)
	testing.expect_value(t, len(active), 2)
	testing.expect(t, slice.contains(active[:], keyOf(config)), "expected it on the list")
	desktopIndex := Config_ownDeviceIndex(config, accountDevice)
	testing.expect_value(t, len(config.own_devices), 2)
	testing.expect_value(t, config.own_devices[desktopIndex].name, "Desktop")
	testing.expect(t, !config.own_devices[desktopIndex].gone, "expected the desktop in use")

	// From a computer that is not the first one, with a key from before a removal.
	assert(Config_replaceEncryptionKey(&laptop.config), "expected another key")
	third := Config_encryptionKeyID(laptop.config)
	KeyBackupContents_deinit(&contents)
	backUp(laptop, &contents)
	tablet := newComputer(root, "tablet", "Carol")
	defer Config_deinit(&tablet.config)
	restore(t, &tablet, &contents, {writerIsGone = true})
	held := Config_heldKeys(tablet.config)
	for key in ([]common.EncryptionKeyID{first, second, third}) {
		testing.expect(t, slice.contains(held[:], key), "expected every older key kept")
	}
	testing.expect_value(t, len(activeOf(tablet.config)), 3)
	laptopIndex := Config_ownDeviceIndex(tablet.config, keyOf(laptop.config))
	testing.expect(t, tablet.config.own_devices[laptopIndex].gone, "expected the laptop gone")
	desktopIndex = Config_ownDeviceIndex(tablet.config, accountDevice)
	testing.expect(t, !tablet.config.own_devices[desktopIndex].gone, "expected only that one")
}

// A file from before version 3 knows of no computers. Whoever wrote it had the account key as the
// device key, and an account without a list gets its first one with both on it.
@(test)
testAnOlderBackupBecomesADeviceToo :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	root := configTestCreateTempDir("hc86_restore_older")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	contents, made: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	defer KeyBackupContents_deinit(&made)
	backUp(desktop, &made)
	for list in made.deviceLists {
		delete(list)
	}
	clear(&made.deviceLists)
	for device in made.devices {
		delete(device.name)
	}
	clear(&made.devices)
	plaintext: [dynamic]u8
	defer delete(plaintext)
	assert(keyBackupEncodeContents(&plaintext, &made) == .None, "expected the plaintext")
	// Version 2 ends with the byte that says whether there are messages, right after the stores.
	NOTHING :: 32 + 4 + 1 + 2
	remove_range(&plaintext, len(plaintext) - 1 - NOTHING, len(plaintext) - 1)
	assert(keyBackupDecodeContents(plaintext[:], &contents, 2) == .None, "expected version 2 read")

	laptop := newComputer(root, "laptop", "Bob")
	defer Config_deinit(&laptop.config)
	restore(t, &laptop, &contents, {writerIsGone = true})
	active := activeOf(laptop.config)
	testing.expect_value(t, len(active), 2)
	accountDevice := keyOf(desktop.config)
	testing.expect(t, slice.contains(active[:], accountDevice), "expected the first computer")
	index := Config_ownDeviceIndex(laptop.config, accountDevice)
	testing.expect(t, laptop.config.own_devices[index].gone, "expected it gone")
	held := Config_heldKeys(laptop.config)
	testing.expect(
		t,
		slice.contains(held[:], Config_encryptionKeyID(desktop.config)),
		"expected its key",
	)
}

// Five computers are the most there can be. The one that wrote the file goes at once if it is not
// used any more, else the one that the user names, and without either nothing is changed.
@(test)
testARestoreWithFiveComputers :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	root := configTestCreateTempDir("hc86_restore_five")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	known, _ := Config_deviceLists(desktop.config, context.temp_allocator)
	account := TestDeviceAccount {
		devices = known.devices,
	}
	account.first.privateKey, _ = common.identityPrivateKeyFromHex(desktop.config.private_key)
	account.first.key = keyOf(desktop.config)
	last: TestDevice
	for index in 1 ..< common.DEVICES_ACTIVE_MAX {
		last = TestDeviceAccount_add(&account, u64(NOW + index))
	}
	_, learnt := Config_learnDeviceLists(
		&desktop.config,
		{TestDeviceAccount_list(account, NOW + 100)},
		NOW + 100,
	)
	assert(learnt && Config_isFull(desktop.config), "expected five computers")
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	backUp(desktop, &contents)

	Case :: struct {
		what:    string,
		devices: KeyBackupDevices,
		err:     KeyBackupError,
		removed: common.DevicePublicKeyBytes,
	}
	cases := []Case {
		{"nothing said", {}, .TooManyActive, {}},
		{"the writer", {writerIsGone = true}, .None, account.first.key},
		{"another one", {removed = last.key}, .None, last.key},
	}
	for test, index in cases {
		laptop := newComputer(root, fmt.tprintf("laptop%d", index), "Bob")
		defer Config_deinit(&laptop.config)
		before := keyBackupTestReadFile(keyBackupTestJoin(laptop.dir, "config.json"))
		next, err := keyBackupInstall(
			&contents,
			laptop.config,
			laptop.dir,
			true,
			"",
			test.devices,
		)
		defer Config_deinit(&next)
		testing.expectf(t, err == test.err, "%s: got %v", test.what, err)
		if err != .None {
			after := keyBackupTestReadFile(keyBackupTestJoin(laptop.dir, "config.json"))
			testing.expectf(t, slice.equal(before, after), "%s: expected no change", test.what)
			continue
		}
		active := activeOf(next)
		testing.expectf(
			t,
			len(active) == common.DEVICES_ACTIVE_MAX &&
			slice.contains(active[:], keyOf(next)) &&
			!slice.contains(active[:], test.removed),
			"%s: got %v",
			test.what,
			active,
		)
		for device in next.own_devices {
			testing.expectf(t, !device.gone, "%s: expected nothing left to do", test.what)
		}
	}
}

// A computer that was removed comes back as another one with a backup of its own account, and keeps
// the keys that it had itself.
@(test)
testARestoreOnARemovedComputer :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	root := configTestCreateTempDir("hc86_restore_removed")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	backUp(desktop, &contents)
	early := Config_encryptionKeyID(desktop.config)
	assert(Config_replaceEncryptionKey(&desktop.config), "expected another key")
	late := Config_encryptionKeyID(desktop.config)
	Config_nameDevice(&desktop.config, keyOf(desktop.config), "The old one")
	assert(Config_becomeDevice(&desktop.config, NOW) == .None, "expected a device")
	removed := keyOf(desktop.config)
	own := Config_encryptionKeyID(desktop.config)

	known, _ := Config_deviceLists(desktop.config, context.temp_allocator)
	accountKey, _ := common.identityPrivateKeyFromHex(desktop.config.private_key)
	assert(common.removeDevice(&known.devices, removed, NOW + 5) == .None, "expected a removal")
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size, _ := common.signDeviceList(accountKey, NOW + 5, known.devices[:], buffer[:])
	Config_learnDeviceLists(&desktop.config, {buffer[:size]}, NOW + 5)

	restore(t, &desktop, &contents)
	active := activeOf(desktop.config)
	testing.expect(t, !slice.contains(active[:], removed), "expected the removal kept")
	testing.expect(t, slice.contains(active[:], keyOf(desktop.config)), "expected a new device")
	held := Config_heldKeys(desktop.config)
	for key in ([]common.EncryptionKeyID{early, late, own}) {
		testing.expect(t, slice.contains(held[:], key), "expected its own keys kept")
	}
	first := common.DevicePublicKeyBytes(known.accountKey)
	index := Config_ownDeviceIndex(desktop.config, first)
	testing.expect_value(t, desktop.config.own_devices[index].name, "The old one")
}

// What is asked before a restore: whether the computer that wrote the file is still in use, unless
// it was removed, and which of five goes. A computer of the account can only add messages.
@(test)
testWhatARestoreAsksAboutTheComputers :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	root := configTestCreateTempDir("hc86_restore_asks")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	backUp(desktop, &contents)

	stateOf :: proc(computer: Computer) -> State {
		state := State_initFromConfig(computer.config)
		delete(state.keyStoreDir)
		state.keyStoreDir = keyStoreDirForProfile(computer.dir, computer.config)
		return state
	}
	laptop := newComputer(root, "laptop", "Bob")
	defer Config_deinit(&laptop.config)
	{
		state := stateOf(laptop)
		defer State_deinit(&state)
		form := &state.keyBackup
		form.confirmation = State_keyBackupConfirmation(&state, &contents)
		form.phase = .Confirming
		asked := &form.confirmation
		testing.expect(t, asked.asksWriter && asked.writer == .None, "expected the question")
		testing.expect(t, !asked.isActive && !asked.isFull, "expected nothing else")
		State_keyBackupToggleAccepted(&state)
		State_keyBackupConfirm(&state)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
		State_keyBackupAnswerWriter(&state, .InUse)
		testing.expect(t, keyBackupIsAnswered(asked^), "expected it to go on now")

		// A fifth computer.
		asked.isFull = true
		testing.expect(t, !keyBackupIsAnswered(asked^), "expected the user to say which one goes")
		State_keyBackupChooseRemoved(&state, asked.contents.device)
		testing.expect(t, keyBackupIsAnswered(asked^), "expected it to go on now")
		asked.removed = nil
		State_keyBackupAnswerWriter(&state, .Gone)
		testing.expect(t, keyBackupIsAnswered(asked^), "expected the writer to make room")
	}

	// The desktop itself, which is a device of the account.
	state := stateOf(desktop)
	defer State_deinit(&state)
	backUp(desktop, &contents)
	testing.expect_value(t, State_importKeyBackup(&state, &contents), KeyBackupError.AlreadyActive)
	form := &state.keyBackup
	form.confirmation = State_keyBackupConfirmation(&state, &contents)
	form.phase = .Confirming
	testing.expect(
		t,
		form.confirmation.isActive && !form.confirmation.asksWriter,
		"expected only the messages offered",
	)
	State_keyBackupToggleAccepted(&state)
	State_keyBackupConfirm(&state)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
}

// A pin from a backup is as old as that until the contact signs something later.
@(test)
testKeyBackupDatesThePins :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
	root := configTestCreateTempDir("hc86_restore_dates")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	backUp(desktop, &contents)
	contents.createdAt = NOW
	laptop := newComputer(root, "laptop", "Bob")
	defer Config_deinit(&laptop.config)
	restore(t, &laptop, &contents)

	state := State_initFromConfig(laptop.config)
	defer State_deinit(&state)
	delete(state.keyStoreDir)
	state.keyStoreDir = keyStoreDirForProfile(laptop.dir, laptop.config)
	serverID := laptop.config.servers[0].id
	e2ee, ok := State_e2eeEnsureStore(&state, serverID)
	assert(ok && len(e2ee.store.pins) == 1, "expected the contact")
	pin := &e2ee.store.pins[0]
	testing.expect_value(t, pin.restoredFrom, NOW)
	testing.expect(t, pin.verified, "expected the mark kept")
	State_contactHeard(&state, serverID, pin.userID, "2023-11-14 22:13:20.000000")
	testing.expect_value(t, pin.restoredFrom, NOW)
	State_contactHeard(&state, serverID, pin.userID, "2023-11-14 22:13:21.000000")
	testing.expect_value(t, pin.restoredFrom, 0)
	_, isKept := strings.replace(
		string(keyBackupTestReadFile(e2ee.store.path)),
		"restored_from",
		"",
		-1,
		context.temp_allocator,
	)
	testing.expect(t, !isKept, "expected the date gone from the file too")
}

// While an account has one device, a restore over the same account takes the backup's encryption
// key into use. The one that it replaces still opens what was sealed to it, also after the same
// backup was restored twice.
@(test)
testARestoreOverTheSameAccountKeepsTheReplacedKey :: proc(t: ^testing.T) {
	if common.DEVICE_LISTS_ENABLED {
		return // testARestoreOnARemovedComputer
	}
	root := configTestCreateTempDir("hc86_same_account_key")
	defer configTestRemovePathIfExists(root)
	desktop := newComputer(root, "desktop", "Alice")
	defer Config_deinit(&desktop.config)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	backUp(desktop, &contents)
	early := Config_encryptionKeyID(desktop.config)
	common.wipeAndDeleteString(&desktop.config.encryption_private_key)
	common.wipeAndDeleteString(&desktop.config.encryption_public_key)
	common.wipeAndDeleteString(&desktop.config.encryption_kem_seed)
	assert(ensureEncryptionKey(&desktop.config), "expected another encryption key")
	late := Config_encryptionKeyID(desktop.config)
	for _ in 0 ..< 2 {
		restore(t, &desktop, &contents)
		held := Config_heldKeys(desktop.config)
		used := Config_encryptionKeyID(desktop.config)
		testing.expect(t, used == early, "expected the backup's key in use")
		testing.expect(t, slice.contains(held[:], late), "expected the replaced key kept")
		testing.expect_value(t, len(desktop.config.older_encryption_keys), 1)
		testing.expect(t, !desktop.config.device.isSet, "expected no device key")
	}
}
