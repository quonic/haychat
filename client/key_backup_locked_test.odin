package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"

// Key backups and the account's passphrase (#86 MD6, docs/plan/2026-12-24-multi-device.md 10.4):
// which locked key a profile has after a restore, and a file whose account key opens with another
// passphrase than the file.

@(private = "file")
ACCOUNT_PASSPHRASE :: "the account's own words"
@(private = "file")
LOCKED_AT :: 1_800_000_000

// Whose account a profile has before a restore of Alice's file.
@(private = "file")
Target :: enum u8 {
	Bob,
	Alice, // A computer of hers that was removed
}

// Marks this computer as removed on the account's list.
@(private = "file")
removeOwn :: proc(config: ^Config, now: u64) {
	known, _ := Config_deviceLists(config^, context.temp_allocator)
	key := accountTestKey(config^)
	own, _ := Config_deviceKey(config^)
	assert(common.removeDevice(&known.devices, own, now) == .None, "expected it removed")
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size, _ := common.signDeviceList(key, now, known.devices[:], buffer[:])
	learned, ok := Config_learnDeviceLists(config, {buffer[:size]}, now, replacesKey = false)
	assert(ok && learned.changed, "expected the list learned")
}

// The later one of the file's and the profile's locked key is what a restored profile has, with
// nothing of the other on the disk. The account key itself is there only when neither had a locked
// one: a file from before the account had its passphrase does not take that away.
@(test)
testWhatARestoreDoesToTheAccountKey :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_restore_locked")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	key := accountTestKey(alice)
	keyHex := strings.clone(alice.private_key, context.temp_allocator)
	Case :: struct {
		target:         Target,
		// When the account got its passphrase, 0 for never.
		file, profile:  u64,
	}
	for entry, index in ([]Case {
			{.Bob, 0, 0},
			{.Bob, LOCKED_AT, 0},
			{.Bob, 0, LOCKED_AT},
			{.Bob, LOCKED_AT, LOCKED_AT + 100},
			{.Alice, 0, 0},
			{.Alice, LOCKED_AT, 0},
			{.Alice, 0, LOCKED_AT},
			{.Alice, LOCKED_AT, LOCKED_AT + 100},
			{.Alice, LOCKED_AT + 100, LOCKED_AT},
		}) {
		what := fmt.tprintf("%v", entry)
		dir := keyBackupTestJoin(root, fmt.tprintf("case%d", index))
		config: Config
		defer Config_deinit(&config)
		if entry.target == .Bob {
			config = keyBackupTestProfile(dir, "Bob", "home server")
		} else {
			assert(os.copy_directory_all(dir, aliceDir) == nil, "expected the folder copied")
			config = keyBackupTestLoadConfig(t, dir)
		}
		if entry.target == .Alice {
			// She has another computer, so this one can be removed.
			accountTestAddDevice(&config, testDevice().key, 1_750_000_000)
			if entry.profile == 0 {
				removeOwn(&config, 1_750_000_100)
			}
		}
		if entry.profile > 0 {
			opened := accountTestKey(config)
			accountTestLockProfile(&config, dir, entry.profile)
			if entry.target == .Alice {
				Config_openAccountKey(&config, &opened)
				removeOwn(&config, entry.profile + 10)
				Config_closeAccountKey(&config)
			}
		}
		oldLocked := config.lockedKey
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		stores := keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME)
		err, _ := keyBackupTestCollect(&contents, alice, nil, stores)
		assert(err == .None, fmt.tprintf("expected a backup, got %v", err))
		if entry.file > 0 {
			contents.lockedKey = accountTestLock(alice, entry.file)
		}
		next: Config
		next, err = keyBackupInstall(&contents, config, dir, true)
		testing.expectf(t, err == .None, "%s: %v", what, err)
		Config_deinit(&next)

		expected := contents.lockedKey
		if entry.target == .Alice && entry.profile > entry.file {
			expected = oldLocked
		}
		loaded := keyBackupTestLoadConfig(t, dir)
		defer Config_deinit(&loaded)
		testing.expectf(t, loaded.lockedKey == expected, "%s: expected the later one", what)
		testing.expectf(t, Config_isLocked(loaded) == (expected != {}), "%s: locked?", what)
		testing.expectf(t, accountTestKey(loaded) == key, "%s: expected Alice's key", what)
		clear := accountTestFilesWith(dir, key[:], transmute([]u8)keyHex)
		testing.expectf(t, len(clear) == (expected == {} ? 1 : 0), "%s: got %v", what, clear)
		if oldLocked != {} && oldLocked != expected {
			kept := accountTestFilesWith(dir, oldLocked[:])
			testing.expectf(t, len(kept) == 0, "%s: the old locked key is in %v", what, kept)
		}
		standing := Config_ownDeviceIndex(loaded, keyOf(loaded)) >= 0
		testing.expectf(t, standing && loaded.device.isSet, "%s: expected a device", what)
		accountTestExpectClean(t, dir, loaded, what)
	}
}

// The file says which computers have the account key only behind the passphrase. So the one that is
// set up with it does not tell the user to start HayChat on a computer that is done, nor that a
// computer to be removed could come back.
@(test)
testARestoreKnowsWhichComputersAreLocked :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_restore_knows")
	defer configTestRemovePathIfExists(root)
	desktopDir := keyBackupTestJoin(root, "desktop")
	desktop := keyBackupTestProfile(desktopDir, "Alice", "home server")
	defer Config_deinit(&desktop)
	phone, tablet := testDevice(), testDevice()
	accountTestAddDevice(&desktop, phone.key, 1_750_000_000)
	accountTestAddDevice(&desktop, tablet.key, 1_750_000_001)
	file := keyBackupTestJoin(root, "alice.hckeys")
	expect :: proc(
		t: ^testing.T,
		root, file, passphrase, name: string,
		devices: []common.DevicePublicKeyBytes,
		protections: []DeviceKeyProtection,
		loc := #caller_location,
	) {
		dir := keyBackupTestJoin(root, name)
		laptop := keyBackupTestProfile(dir, "Bob", "work server")
		defer Config_deinit(&laptop)
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		err := keyBackupReadFile(file, passphrase, &contents)
		assert(err == .None, fmt.tprintf("expected the file opened, got %v", err))
		next: Config
		next, err = keyBackupInstall(&contents, laptop, dir, true)
		defer Config_deinit(&next)
		testing.expect_value(t, err, KeyBackupError.None, loc)
		for device, index in devices {
			protection := Config_deviceKeyProtection(next, device)
			testing.expectf(
				t,
				protection == protections[index],
				"%s: expected %v for computer %d, got %v",
				name,
				protections[index],
				index,
				protection,
				loc = loc,
			)
		}
	}

	// Its first file: the key is still there until a server has let it in with its own.
	desktop.lockedKey = accountTestLock(desktop, LOCKED_AT)
	err := Config_leaveAccountKey(&desktop, LOCKED_AT)
	assert(err == .None, "expected a key of its own")
	keyBackupTestExport(desktop, desktopDir, file)
	devices := []common.DevicePublicKeyBytes{keyOf(desktop), phone.key, tablet.key}
	unprotected := []DeviceKeyProtection{.Unprotected, .Unprotected, .Unprotected}
	expect(t, root, file, KEY_BACKUP_TEST_PASSPHRASE, "early", devices, unprotected)

	assert(Config_dropAccountKey(&desktop, LOCKED_AT), "expected the account key dropped")
	Config_lockedKeyDevice(&desktop, phone.key).confirmed_at = LOCKED_AT
	Config_lockedKeyDevice(&desktop, tablet.key).confirmed_at = LOCKED_AT - 100
	keyBackupTestExport(desktop, desktopDir, file)
	known := []DeviceKeyProtection{.Protected, .Protected, .OlderPassphrase}
	expect(t, root, file, KEY_BACKUP_TEST_PASSPHRASE, "later", devices, known)
}

@(private = "file")
keyOf :: proc(config: Config) -> common.DevicePublicKeyBytes {
	key, ok := Config_deviceKey(config)
	assert(ok, "expected a device key")
	return key
}

// Alice's file at path: it opens with KEY_BACKUP_TEST_PASSPHRASE, and the account key in it with
// ACCOUNT_PASSPHRASE. HayChat does not write such a file.
@(private = "file")
writeTwoPassphrases :: proc(t: ^testing.T, config: Config, dir, path: string) {
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	stores := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	err, _ := keyBackupCollect(&contents, config, nil, stores)
	assert(err == .None, fmt.tprintf("expected a backup, got %v", err))
	contents.lockedKey = accountTestLock(config, LOCKED_AT, ACCOUNT_PASSPHRASE)
	refused := keyBackupWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		path,
	)
	testing.expect_value(t, refused, KeyBackupError.WrongPassphrase)
	testing.expect(t, !os.exists(path), "expected no file")
	header, headerErr := keyBackupNewHeader(KEY_BACKUP_TEST_PARAMETERS)
	assert(headerErr == .None, "expected a header")
	file, sealErr := keyBackupSeal(&contents, KEY_BACKUP_TEST_PASSPHRASE, header)
	defer delete(file)
	assert(sealErr == .None, fmt.tprintf("expected it sealed, got %v", sealErr))
	assert(os.write_entire_file(path, file) == nil, "expected the file written")
}

@(private = "file")
finishJob :: proc(t: ^testing.T, state: ^State, loc := #caller_location) {
	start := time.tick_now()
	for state.keyBackup.job != nil {
		State_pollKeyBackup(state)
		if time.tick_since(start) > 20 * time.Second {
			testing.fail_now(t, "expected the key backup job to finish", loc)
		}
		time.sleep(time.Millisecond)
	}
}

// The file is open, and the account key in it is not: HayChat asks for the other passphrase, as
// often as it takes, and goes on to the usual questions then.
@(test)
testABackupWithTwoPassphrases :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_two_passphrases")
	defer configTestRemovePathIfExists(root)
	aliceDir, freshDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "fresh")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	file := keyBackupTestJoin(root, "alice.hckeys")
	writeTwoPassphrases(t, alice, aliceDir, file)

	assert(os.make_directory(freshDir) == nil, "expected the fresh profile directory")
	config := testConfigWithServers({})
	defer Config_deinit(&config)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	state.keyStoreDir = keyStoreDirForProfile(freshDir, config)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(&state, .Keys)
	form := &state.keyBackup
	open :: proc(t: ^testing.T, state: ^State, file: string) {
		State_keyBackupChoose(state, file)
		ui.wipePassword(&state.keyBackup.importPassphrase)
		append(&state.keyBackup.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
		State_keyBackupOpen(state)
		finishJob(t, state)
	}
	unlock :: proc(t: ^testing.T, state: ^State, passphrase: string) {
		append(&state.keyBackup.importPassphrase, passphrase)
		State_keyBackupUnlock(state)
		finishJob(t, state)
	}
	open(t, &state, file)
	testing.expect_value(t, form.phase, KeyBackupPhase.Unlocking)
	testing.expect_value(t, form.importError, "")
	testing.expect_value(t, len(form.importPassphrase), 0)
	testing.expect(t, form.confirmation.contents.identityPrivateKey == {}, "expected it locked")
	for wrong in ([]string{"", KEY_BACKUP_TEST_PASSPHRASE}) {
		unlock(t, &state, wrong)
		testing.expect_value(t, form.phase, KeyBackupPhase.Unlocking)
		testing.expect_value(t, form.importError, ACCOUNT_PASSPHRASE_WRONG_TEXT)
		testing.expect_value(t, len(form.importPassphrase), 0)
	}
	// Leaving it forgets the file that is open, and what was typed.
	append(&form.importPassphrase, ACCOUNT_PASSPHRASE)
	State_keyBackupCancel(&state)
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	testing.expect_value(t, len(form.importPassphrase), 0)
	testing.expect_value(t, form.importError, "")
	testing.expect(t, form.confirmation.contents.servers == nil, "expected nothing kept")

	open(t, &state, file)
	unlock(t, &state, ACCOUNT_PASSPHRASE)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	keyBackupTestAnswer(&state)
	State_keyBackupToggleAccepted(&state)
	State_keyBackupConfirm(&state)
	testing.expect_value(t, form.importError, "")
	testing.expect_value(t, state.config.public_key, alice.public_key)
	testing.expect(t, Config_isLocked(state.config), "expected the account locked")
	accountKey, _ := common.identityPublicKeyFromHex(alice.public_key)
	opened: common.IdentityPrivateKeyBytes
	err := openLockedAccountKey(state.config.lockedKey, accountKey, ACCOUNT_PASSPHRASE, &opened)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect(t, opened == accountTestKey(alice), "expected the account key")
}

@(private = "file")
hex :: proc(data: []u8) -> string {
	text := common.encodeBytesToHex(data)
	defer delete(text)
	return strings.to_lower(text, context.temp_allocator)
}

// The harness has a command for each passphrase, and neither is in an answer.
@(test)
testHeadlessPassphrases :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_headless_lock")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	for &server, index in alice.servers {
		delete(server.host)
		server.host = strings.clone("127.0.0.1")
		server.port = i32(index + 1)
	}
	phone := testDevice()
	accountTestAddDevice(&alice, phone.key, 1_750_000_000)
	profile := keyBackupTestEnterProfile(aliceDir)
	defer keyBackupTestLeaveProfile(aliceDir, profile)
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	harness := HeadlessHarness {
		out         = strings.to_writer(&builder),
		commands    = HEADLESS_COMMANDS[:],
		keyStoreDir = keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME),
	}
	defer HeadlessHarness_deinit(&harness)
	headlessInitState(&harness, alice)
	harness.state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	harness.state.passphrase.parameters = KEY_BACKUP_TEST_PARAMETERS
	run :: proc(
		t: ^testing.T,
		harness: ^HeadlessHarness,
		builder: ^strings.Builder,
		line: string,
		works: bool,
		loc := #caller_location,
	) -> string {
		strings.builder_reset(builder)
		headlessHandleLine(harness, line)
		out := strings.to_string(builder^)
		expected := works ? `"ok":true` : `"ok":false`
		testing.expectf(t, strings.contains(out, expected), "%s: %s", line, out, loc = loc)
		for secret in ([]string{"first long one", "test passphrase", "tiny"}) {
			testing.expectf(t, !strings.contains(out, secret), "a passphrase in %s", out, loc = loc)
		}
		return out
	}
	state := &harness.state
	out := run(t, &harness, &builder, "device-status", true)
	testing.expect(
		t,
		strings.contains(out, `"hasPassphrase":false`) && strings.contains(out, `"isLocked":false`),
		out,
	)
	run(t, &harness, &builder, "device-lock tiny", false)
	run(t, &harness, &builder, "device-lock", false)
	run(t, &harness, &builder, "device-lock the first long one", true)
	out = run(t, &harness, &builder, "device-status", true)
	testing.expect(
		t,
		strings.contains(out, `"hasPassphrase":true`) && strings.contains(out, `"isLocked":false`),
		out,
	)
	testApplyConnectedAs(state, state.config.servers[0].id, 1, false)
	State_ownDevicesTick(state)
	testing.expect(t, Config_isLocked(state.config), "expected it locked once a server is there")

	phoneKey := phone.key
	remove := fmt.tprintf("device-remove %s", hex(phoneKey[:]))
	run(t, &harness, &builder, remove, false)
	run(t, &harness, &builder, "device-passphrase a test passphrase", true)
	run(t, &harness, &builder, remove, false)
	// Each is for one command.
	run(t, &harness, &builder, "device-passphrase the first long one", true)
	run(t, &harness, &builder, remove, true)
	testing.expect(t, len(harness.accountPassphrase) == 0, "expected it used up")
	first := state.config.lockedKey
	run(t, &harness, &builder, "device-lock a test passphrase", false)
	run(t, &harness, &builder, "device-passphrase the first long one", true)
	run(t, &harness, &builder, "device-lock a test passphrase", true)
	testing.expect(t, state.config.lockedKey != first, "expected another passphrase")

	// A key backup is written with the account's passphrase and no other.
	file := keyBackupTestJoin(root, "alice.hckeys")
	run(t, &harness, &builder, fmt.tprintf("key-export %s the first long one", file), false)
	run(t, &harness, &builder, fmt.tprintf("key-export %s a test passphrase", file), true)

	two := keyBackupTestJoin(root, "two.hckeys")
	writeTwoPassphrases(t, alice, aliceDir, two)
	importLine := fmt.tprintf("key-import %s %s", two, KEY_BACKUP_TEST_PASSPHRASE)
	keyBackupTestRemoved(state)
	run(t, &harness, &builder, importLine, false)
	run(t, &harness, &builder, "device-passphrase " + ACCOUNT_PASSPHRASE, true)
	run(t, &harness, &builder, importLine, true)
}
