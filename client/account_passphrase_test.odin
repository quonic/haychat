package client

import "../common"
import "core:bytes"
import "core:encoding/endian"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The account's passphrase in the running client (#86 MD6, account_passphrase.odin), with a profile
// on the disk: what is there after every step, and what is done with the account key.

@(private = "file")
SELF :: 1

// A client on the profile in dir. Only in a test that holds configTestMutex.
PassphraseTest :: struct {
	root:     string, // temporary, like dir
	dir:      string,
	state:    State,
	env:      ConfigTestEnvSnapshot,
	isOn:     bool,
	serverID: int,
}

// Alice's profile in a new directory, and a client on it. She has no passphrase.
PassphraseTest_init :: proc(t: ^testing.T, test: ^PassphraseTest, name: string) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	test.root = configTestCreateTempDir(name)
	test.dir = keyBackupTestJoin(test.root, "alice")
	config := accountTestProfile(test.dir)
	Config_deinit(&config)
	PassphraseTest_start(test, test.dir)
}

PassphraseTest_deinit :: proc(test: ^PassphraseTest) {
	fileWriteTestHook = nil
	PassphraseTest_stop(test)
	configTestRemovePathIfExists(test.root)
}

// HayChat starts on the profile in dir.
PassphraseTest_start :: proc(test: ^PassphraseTest, dir: string) {
	assert(!test.isOn, "expected the last client stopped")
	test.dir = dir
	test.env = keyBackupTestEnterProfile(dir)
	config, err := loadConfig()
	assert(err.kind == .None, ConfigError_text(err))
	defer Config_deinit(&config)
	test.state = State_initFromConfig(config)
	test.state.persistConfig = true
	test.state.keyStoreDir = keyStoreDirForProfile(dir, config)
	test.state.e2eeNowOverrideMS = 1_000_000
	test.state.passphrase.parameters = KEY_BACKUP_TEST_PARAMETERS
	test.state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	test.serverID = test.state.config.servers[0].id
	test.isOn = true
}

PassphraseTest_stop :: proc(test: ^PassphraseTest) {
	if !test.isOn {
		return
	}
	test.state.persistConfig = false
	State_deinit(&test.state)
	keyBackupTestLeaveProfile(test.dir, test.env)
	test.isOn = false
}

// A server lets this computer in with the key that it has now, and HayChat goes on.
PassphraseTest_connect :: proc(test: ^PassphraseTest) {
	testApplyConnectedAs(&test.state, test.serverID, SELF, false)
	PassphraseTest_tick(test)
}

PassphraseTest_tick :: proc(test: ^PassphraseTest) {
	test.state.e2eeNowOverrideMS += DEVICE_CHANGE_RETRY_MS
	State_ownDevicesTick(&test.state)
}

// The profile with its passphrase set, and nothing left to do.
PassphraseTest_lock :: proc(test: ^PassphraseTest, passphrase := KEY_BACKUP_TEST_PASSPHRASE) {
	lockedAt := Config_nextLockedAt(test.state.config, deviceNow())
	taken := State_takeLockedKey(
		&test.state,
		accountTestLock(test.state.config, lockedAt, passphrase),
	)
	assert(taken == .Taken, fmt.tprintf("expected the locked key taken, got %v", taken))
	PassphraseTest_connect(test)
	assert(Config_isLocked(test.state.config), "expected the account locked")
}

// The page's button, until its job is done.
PassphraseTest_confirm :: proc(t: ^testing.T, state: ^State, loc := #caller_location) {
	if state.devices.page == .Remove {
		State_devicesRemove(state)
	} else {
		State_passphraseConfirm(state)
	}
	start := time.tick_now()
	for state.passphrase.job != nil {
		State_pollAccountPassphrase(state)
		if time.tick_since(start) > 60 * time.Second {
			testing.fail_now(t, "expected the job to finish", loc)
		}
		time.sleep(time.Millisecond)
	}
}

// Copies a profile that a client is on. The lock file is empty, and Windows lets nobody read it
// meanwhile, so the copy gets another empty one.
@(private = "file")
accountTestCopyProfile :: proc(to, from: string) {
	assert(os.make_directory(to) == nil, "expected the copy's folder made")
	infos, err := os.read_all_directory_by_path(from, context.temp_allocator)
	assert(err == nil, "expected the folder read")
	for info in infos {
		target := keyBackupTestJoin(to, info.name)
		copyErr: os.Error
		switch {
		case info.name == PROFILE_LOCK_FILE_NAME:
			assert(info.size == 0, "expected the lock file empty")
			copyErr = os.write_entire_file(target, "")
		case info.type == .Directory:
			copyErr = os.copy_directory_all(target, info.fullpath)
		case:
			copyErr = os.copy_file(target, info.fullpath)
		}
		assert(copyErr == nil, fmt.tprintf("expected %s copied, got %v", info.name, copyErr))
	}
}

// Files under dir that have needle in them, temporary.
accountTestFilesWith :: proc(dir: string, needles: ..[]u8) -> [dynamic]string {
	found := make([dynamic]string, context.temp_allocator)
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	assert(err == nil, "expected the directory read")
	for info in infos {
		if info.type == .Directory {
			append(&found, ..accountTestFilesWith(info.fullpath, ..needles)[:])
			continue
		}
		if info.name == PROFILE_LOCK_FILE_NAME && info.size == 0 {
			// Windows lets nobody read it while a client is on the profile.
			continue
		}
		data := keyBackupTestReadFile(info.fullpath)
		for needle in needles {
			if bytes.contains(data, needle) {
				append(&found, info.name)
				break
			}
		}
	}
	return found
}

// The account key is nowhere in the profile but behind the passphrase, and that opens it.
@(private = "file")
expectLocked :: proc(
	t: ^testing.T,
	test: ^PassphraseTest,
	key: common.IdentityPrivateKeyBytes,
	what: string,
	loc := #caller_location,
) {
	key := key
	testing.expectf(t, Config_isLocked(test.state.config), "%s: expected it locked", what, loc = loc)
	keyHex := common.identityPrivateKeyToHex(key)
	defer delete(keyHex)
	upper := strings.to_upper(keyHex, context.temp_allocator)
	found := accountTestFilesWith(test.dir, key[:], transmute([]u8)keyHex, transmute([]u8)upper)
	testing.expectf(t, len(found) == 0, "%s: the account key is in %v", what, found, loc = loc)
	saved, isThere, err := readConfigFile(keyBackupTestJoin(test.dir, "config.json"))
	defer Config_deinit(&saved)
	testing.expectf(t, isThere && err.kind == .None, "%s: expected the config", what, loc = loc)
	state, _, _ := accountFileLoad(test.dir, &saved, deviceNow())
	testing.expectf(t, state == .Loaded, "%s: got %v for account.dat", what, state, loc = loc)
	testing.expectf(t, accountTestKey(saved) == key, "%s: expected the key", what, loc = loc)
}

// Of testLockingStopsAnywhere, for the procedures in it. They stand here because the linker for
// Windows, where that test has no body, does not find them in it.
@(private = "file", thread_local)
profile, snapshots: string
@(private = "file", thread_local)
steps, failFrom: int

// HayChat ends before any of the writes that a first passphrase brings. The account key is always
// there, open or locked, and once account.dat has it the next start goes on by itself: without the
// passphrase, and only when a server has let this computer in with its own key.
@(test)
testLockingStopsAnywhere :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		testSkipped("only on Linux")
		return
	}
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_steps")
	defer PassphraseTest_deinit(&test)
	key := accountTestKey(test.state.config)
	accountDevice, _ := Config_deviceKey(test.state.config)
	encryptionKey := Config_encryptionKeyID(test.state.config)
	profile, snapshots = test.dir, keyBackupTestJoin(test.root, "snapshots")
	assert(os.make_directory(snapshots) == nil, "expected a directory")
	steps, failFrom = 0, -1
	snapshotOf :: proc(index: int) -> string {
		return keyBackupTestJoin(snapshots, fmt.tprintf("%d", index))
	}
	hook :: proc(step: FileWriteStep, path: string) -> bool {
		index := steps
		steps += 1
		if failFrom >= 0 {
			return index >= failFrom
		}
		fileWriteTestHook = nil
		defer fileWriteTestHook = hook
		copyErr := os.copy_directory_all(snapshotOf(index), profile)
		assert(copyErr == nil, "expected the profile copied")
		return false
	}
	fileWriteTestHook = hook
	PassphraseTest_lock(&test)
	fileWriteTestHook = nil
	expectLocked(t, &test, key, "without trouble")
	PassphraseTest_stop(&test)
	total := steps
	testing.expect(t, total > 15, "expected the steps of three files")
	// The end is one more.
	assert(os.copy_directory_all(snapshotOf(total), profile) == nil, "expected the profile copied")

	lockedFrom, devicesFrom, goneFrom := -1, -1, -1
	for index in 0 ..= total {
		what := fmt.tprintf("an end before step %d of %d", index, total)
		PassphraseTest_start(&test, snapshotOf(index))
		config := &test.state.config
		testing.expectf(t, accountTestKey(config^) == key, "%s: expected the account key", what)
		if config.lockedKey == {} {
			// It never began.
			testing.expectf(t, lockedFrom < 0, "%s: account.dat went away again", what)
			testing.expectf(t, !config.device.isSet, "%s: expected the old profile", what)
			PassphraseTest_stop(&test)
			continue
		}
		lockedFrom = lockedFrom < 0 ? index : lockedFrom
		if config.device.isSet && devicesFrom < 0 {
			devicesFrom = index
		}
		if Config_isLocked(config^) && goneFrom < 0 {
			goneFrom = index
		}
		testing.expectf(t, (goneFrom >= 0) == Config_isLocked(config^), "%s: went back", what)
		// No server yet: this computer gets its key, and the account's stays.
		PassphraseTest_tick(&test)
		testing.expectf(t, config.device.isSet, "%s: expected a key of its own", what)
		testing.expectf(t, (goneFrom >= 0) == Config_isLocked(config^), "%s: too early", what)
		sameKeys := Config_encryptionKeyID(config^) == encryptionKey
		testing.expectf(t, sameKeys, "%s: expected the same encryption keys", what)
		PassphraseTest_connect(&test)
		expectLocked(t, &test, key, what)
		known, _ := Config_deviceLists(config^)
		device, _, found := common.KnownDeviceLists_deviceAfterAccountKey(&known)
		own, _ := Config_deviceKey(config^)
		isOne := len(known.devices) == 2 && found && device.deviceKey == own
		testing.expectf(t, isOne && own != accountDevice, "%s: got %v", what, known.devices)
		common.KnownDeviceLists_deinit(&known)
		PassphraseTest_stop(&test)
	}
	testing.expectf(
		t,
		0 < lockedFrom && lockedFrom < devicesFrom && devicesFrom < goneFrom,
		"expected account.dat, then this computer's key, then no account key: %d, %d, %d",
		lockedFrom,
		devicesFrom,
		goneFrom,
	)

	// The disk is full from one of the steps on, and is not any more later. HayChat runs on.
	for index in 0 ..< total {
		what := fmt.tprintf("a full disk from step %d", index)
		dir := keyBackupTestJoin(test.root, fmt.tprintf("full%d", index))
		assert(os.copy_directory_all(dir, snapshotOf(0)) == nil, "expected the profile copied")
		PassphraseTest_start(&test, dir)
		steps, failFrom = 0, index
		fileWriteTestHook = hook
		locked := accountTestLock(test.state.config, deviceNow())
		taken := State_takeLockedKey(&test.state, locked)
		PassphraseTest_connect(&test)
		fileWriteTestHook = nil
		testing.expectf(t, accountTestKey(test.state.config) == key, "%s: expected the key", what)
		testing.expectf(t, (taken == .NotSaved) == (index < lockedFrom), "%s: %v", what, taken)
		if taken == .NotSaved {
			testing.expectf(t, !Config_hasPassphrase(test.state.config), "%s: half set", what)
			testing.expectf(t, State_takeLockedKey(&test.state, locked) == .Taken, "%s", what)
		}
		PassphraseTest_tick(&test)
		PassphraseTest_connect(&test)
		expectLocked(t, &test, key, what)
		PassphraseTest_stop(&test)
		accountTestExpectClean(t, dir, Config{lockedKey = locked}, what)
	}
}

// Everything that a list is signed for asks for the passphrase, and does nothing until it has it.
// A wrong one costs nothing. With the right one the account key is there for the one signature.
@(test)
testEverythingThatSignsAsks :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_uses")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	phone, tablet := testDevice(), testDevice()
	accountTestAddDevice(&state.config, phone.key, 1_750_000_000)
	accountTestAddDevice(&state.config, tablet.key, 1_750_000_001)
	PassphraseTest_lock(&test)
	form := &state.passphrase
	key := accountTestKey(state.config)

	isRemoved :: proc(state: ^State, key: common.DevicePublicKeyBytes) -> bool {
		for device in State_ownDeviceLists(state).devices {
			if device.deviceKey == key {
				return device.removedAt != 0
			}
		}
		return false
	}
	lists := strings.clone(state.config.device_lists[0], context.temp_allocator)
	expectAsked :: proc(t: ^testing.T, state: ^State, change: DeviceChange, lists: string) {
		testing.expect_value(t, change, DeviceChange.Locked)
		testing.expect_value(t, len(state.config.device_lists), 1)
		testing.expect_value(t, state.config.device_lists[0], lists)
	}
	expectAsked(t, state, State_removeDevice(state, phone.key), lists)
	expectAsked(t, state, State_becomeDevice(state), lists)
	state.ownDevices.copyServerID = test.serverID
	expectAsked(t, state, State_answerCopyQuestion(state, true), lists)
	state.ownDevices.copyServerID = 0

	// From the page that asks.
	State_openDevices(state)
	State_devicesAskRemove(state, phone.key, .Unused)
	testing.expect(t, State_passphraseShown(state), "expected the page")
	State_devicesRemove(state)
	testing.expect(t, form.job == nil && len(form.problem) > 0, "expected nothing done with none")
	for _ in 0 ..< 3 {
		append(&form.current, "not the passphrase")
		PassphraseTest_confirm(t, state)
		testing.expect_value(t, form.problem, ACCOUNT_PASSPHRASE_WRONG_TEXT)
		testing.expect_value(t, len(form.current), 0)
		testing.expect_value(t, state.devices.page, DevicesPage.Remove)
		testing.expect(t, !isRemoved(state, phone.key), "expected nothing done")
	}
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	PassphraseTest_confirm(t, state)
	testing.expect(t, isRemoved(state, phone.key), "expected the phone removed")
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	testing.expect_value(t, state.devices.done, DEVICES_REMOVED_TEXT)
	testing.expect(t, state.config.openedKey == {}, "expected the account key wiped")
	testing.expect(t, cap(form.current) == 0, "expected nothing of the page kept")
	expectLocked(t, &test, key, "after a removal")
	testing.expect(t, State_removeDevice(state, tablet.key) == .Locked, "expected it asked again")

	// Leaving the page wipes what was typed. A job that runs goes on, because it was asked for.
	State_devicesAskRemove(state, tablet.key, .Unused)
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	State_closeSettings(state)
	State_pollAccountPassphrase(state)
	testing.expect(t, cap(form.current) == 0, "expected it wiped")
	State_openDevices(state)
	State_devicesAskRemove(state, tablet.key, .Unused)
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	State_devicesRemove(state)
	State_closeSettings(state)
	start := time.tick_now()
	for form.job != nil {
		State_pollAccountPassphrase(state)
		assert(time.tick_since(start) < 60 * time.Second, "expected the job to finish")
		time.sleep(time.Millisecond)
	}
	testing.expect(t, isRemoved(state, tablet.key), "expected the tablet removed")
	testing.expect(t, state.config.openedKey == {}, "expected the account key wiped")
}

// Another passphrase: the old locked key is gone from the profile at once. Whoever has forgotten
// theirs sets a new one with a key backup from before, and with nothing else.
@(test)
testAnotherPassphrase :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_change")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	form := &state.passphrase
	key := accountTestKey(state.config)
	backup := keyBackupTestJoin(test.root, "alice.hckeys")

	// The first one, with the words that HayChat suggests.
	State_askNewPassphrase(state)
	words := strings.clone(string(form.fresh[:]), context.temp_allocator)
	testing.expect_value(t, strings.count(words, " "), PASSPHRASE_WORDS - 1)
	append(&form.repeat, "other words")
	State_passphraseConfirm(state)
	testing.expect(t, form.job == nil && len(form.problem) > 0, "expected them typed right")
	State_passphraseSuggest(state)
	testing.expect(t, string(form.fresh[:]) != words, "expected other words")
	words = strings.clone(string(form.fresh[:]), context.temp_allocator)
	append(&form.repeat, words)
	PassphraseTest_confirm(t, state)
	testing.expect_value(t, form.problem, "")
	testing.expect_value(t, state.devices.done, ACCOUNT_PASSPHRASE_SET_TEXT)
	PassphraseTest_connect(&test)
	testing.expect(t, Config_isLocked(state.config), "expected the account locked")
	first := state.config.lockedKey
	keyBackupTestExport(state.config, test.dir, backup, words)
	State_noteKeyBackup(state, backup, first)
	testing.expect_value(t, len(State_olderKeyBackups(state)), 0)

	// Another one of the user's own.
	State_askNewPassphrase(state)
	State_passphraseOwn(state)
	testing.expect_value(t, len(form.fresh), 0)
	set :: proc(form: ^AccountPassphrase, current, fresh: string) {
		for buffer in ([]^[dynamic]u8{&form.current, &form.fresh, &form.repeat}) {
			clear(buffer)
		}
		append(&form.current, current)
		append(&form.fresh, fresh)
		append(&form.repeat, fresh)
	}
	set(form, words, "too short")
	State_passphraseConfirm(state)
	testing.expect(t, form.job == nil && len(form.problem) > 0, "expected 12 characters asked for")
	set(form, "a wrong passphrase", "my own long passphrase")
	PassphraseTest_confirm(t, state)
	testing.expect_value(t, form.problem, ACCOUNT_PASSPHRASE_WRONG_TEXT)
	testing.expect(t, state.config.lockedKey == first, "expected no change")
	testing.expect_value(t, string(form.fresh[:]), "my own long passphrase")
	set(form, words, "my own long passphrase")
	PassphraseTest_confirm(t, state)
	testing.expect_value(t, form.problem, "")
	second := state.config.lockedKey
	testing.expect(
		t,
		LockedAccountKey_lockedAt(second) > LockedAccountKey_lockedAt(first),
		"expected a later one",
	)
	testing.expect_value(t, len(accountTestFilesWith(test.dir, first[:])), 0)
	testing.expect_value(t, len(accountTestFilesWith(test.dir, second[:])), 1)
	opened: common.IdentityPrivateKeyBytes
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	err := openLockedAccountKey(second, accountKey, words, &opened)
	testing.expect_value(t, err, KeyBackupError.WrongPassphrase)
	err = openLockedAccountKey(second, accountKey, "my own long passphrase", &opened)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect(t, opened == key, "expected the same account key")
	// The file from before still opens with the old one, and is named to the user.
	testing.expect_value(t, len(State_olderKeyBackups(state)), 1)

	// Forgotten.
	bobDir := keyBackupTestJoin(test.root, "bob")
	bob := accountTestProfile(bobDir)
	defer Config_deinit(&bob)
	others := keyBackupTestJoin(test.root, "bob.hckeys")
	keyBackupTestExport(bob, bobDir, others)
	State_askPassphrase(state, .Try)
	State_passphraseForgotten(state, true)
	testing.expect_value(t, state.devices.page, DevicesPage.Protect)
	testing.expect(t, State_passphraseChoosesBackup(state), "expected a backup asked for")
	State_passphraseOwn(state)
	set(form, words, "a third long passphrase")
	State_passphraseConfirm(state)
	testing.expect(t, form.job == nil && len(form.problem) > 0, "expected the file asked for")
	Case :: struct {
		path, passphrase, problem: string,
	}
	for entry in ([]Case {
			{others, KEY_BACKUP_TEST_PASSPHRASE, keyBackupErrorText(.OtherAccount)},
			{backup, "my own long passphrase", keyBackupErrorText(.WrongPassphrase)},
			{keyBackupTestJoin(test.root, "none"), words, keyBackupErrorText(.ReadFailed)},
			{backup, words, ""},
		}) {
		State_passphraseChooseBackup(state, entry.path)
		set(form, entry.passphrase, "a third long passphrase")
		PassphraseTest_confirm(t, state)
		testing.expect_value(t, form.problem, entry.problem)
		if len(entry.problem) > 0 {
			testing.expect(t, state.config.lockedKey == second, "expected no change")
		}
	}
	err = openLockedAccountKey(
		state.config.lockedKey,
		accountKey,
		"a third long passphrase",
		&opened,
	)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(t, len(accountTestFilesWith(test.dir, second[:])), 0)
	testing.expect(t, state.config.openedKey == {}, "expected the account key wiped")
}

// account.dat is lost: everything else works, and a key backup brings it back.
@(test)
testALostLockedKeyComesBackFromABackup :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_lost")
	defer PassphraseTest_deinit(&test)
	backup := keyBackupTestJoin(test.root, "alice.hckeys")
	PassphraseTest_lock(&test)
	key := accountTestKey(test.state.config)
	keyBackupTestExport(test.state.config, test.dir, backup)
	PassphraseTest_stop(&test)
	os.remove(keyBackupTestJoin(test.dir, ACCOUNT_FILE_NAME))
	PassphraseTest_start(&test, test.dir)
	state := &test.state
	testing.expect(t, State_accountKeyIsMissing(state), "expected it missed")
	PassphraseTest_connect(&test)
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.KeyMissing)
	State_askNewPassphrase(state)
	form := &state.passphrase
	testing.expect(t, form.fromBackup, "expected a backup asked for")
	State_passphraseChooseBackup(state, backup)
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	State_passphraseOwn(state)
	append(&form.fresh, KEY_BACKUP_TEST_PASSPHRASE)
	append(&form.repeat, KEY_BACKUP_TEST_PASSPHRASE)
	PassphraseTest_confirm(t, state)
	testing.expect_value(t, form.problem, "")
	testing.expect(t, !State_accountKeyIsMissing(state), "expected it back")
	expectLocked(t, &test, key, "after the backup")
}

// What another computer of the account sends: it is taken when the account key signed it and it is
// later than the one here, and the old one is gone at once. This computer then does the same steps
// as the one where the passphrase was set. How it comes: locked_key_messages_test.odin.
@(test)
testALockedKeyFromAnotherComputer :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_received")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	other := testDevice()
	accountTestAddDevice(&state.config, other.key, 1_750_000_000)
	key := accountTestKey(state.config)
	first := accountTestLock(state.config, 1_800_000_000, "the first passphrase")
	second := accountTestLock(state.config, 1_800_000_100)
	bob := testConfigWithServers({})
	defer Config_deinit(&bob)
	others := accountTestLock(bob, 1_900_000_000)
	receive :: proc(state: ^State, from: TestDevice, locked: LockedAccountKey) -> bool {
		return State_receivedLockedKey(state, from.key, locked)
	}
	confirmed :: proc(state: ^State, device: TestDevice) -> u64 {
		index := Config_lockedKeyDeviceIndex(state.config, device.key)
		return index < 0 ? 0 : state.config.locked_key_devices[index].confirmed_at
	}

	// Not one, another account's, and one that was changed on the way: never asked for again.
	broken := first
	broken[100] ~= 1
	testing.expect(t, receive(state, other, {}), "expected it done with")
	testing.expect(t, receive(state, other, others), "expected it done with")
	testing.expect(t, receive(state, other, broken), "expected it done with")
	testing.expect(t, !Config_hasPassphrase(state.config), "expected none of them taken")
	testing.expect_value(t, confirmed(state, other), 0)

	// The disk is full: it has to come again.
	fileWriteTestHook = proc(step: FileWriteStep, _: string) -> bool {
		return step == .Write
	}
	testing.expect(t, !receive(state, other, first), "expected it to come again")
	fileWriteTestHook = nil
	testing.expect(t, !Config_hasPassphrase(state.config), "expected it not taken")

	testing.expect(t, receive(state, other, first), "expected it taken")
	testing.expect(t, state.config.lockedKey == first, "expected the first one")
	testing.expect(t, !state.config.device.isSet, "expected nothing else while messages are read")
	PassphraseTest_tick(&test)
	testing.expect(t, state.config.device.isSet, "expected a key of its own")
	testing.expect(t, len(state.config.private_key) > 0, "expected the clear key without a server")
	testing.expect_value(t, confirmed(state, other), 1_800_000_000)
	testing.expect(t, receive(state, other, first), "expected the same one done with")

	// A later one, before this computer was ready with the first.
	testing.expect(t, receive(state, other, second), "expected it taken")
	testing.expect_value(t, len(accountTestFilesWith(test.dir, first[:])), 0)
	PassphraseTest_connect(&test)
	expectLocked(t, &test, key, "a copy from another computer")
	protection := Config_deviceKeyProtection(state.config, other.key)
	testing.expect_value(t, protection, DeviceKeyProtection.Protected)

	// An older one brings nothing back, but says what the other computer has.
	third := testDevice()
	accountTestAddDevice(&state.config, third.key, 1_800_000_200)
	testing.expect(t, receive(state, third, first), "expected it done with")
	testing.expect(t, state.config.lockedKey == second, "expected the later one kept")
	testing.expect_value(t, confirmed(state, third), 1_800_000_000)
	protection = Config_deviceKeyProtection(state.config, third.key)
	testing.expect_value(t, protection, DeviceKeyProtection.OlderPassphrase)
	testing.expect(t, receive(state, other, {}), "expected it done with")

	// Another one of the same second that does not count is told as an older one.
	loses, wins := accountTestLock(state.config, 1_800_000_300), LockedAccountKey{}
	wins = accountTestLock(state.config, 1_800_000_300)
	if lockedKeyCountsMore(loses, wins) {
		loses, wins = wins, loses
	}
	testing.expect(t, receive(state, other, wins), "expected it taken")
	testing.expect(t, receive(state, third, loses), "expected it done with")
	testing.expect(t, state.config.lockedKey == wins, "expected the one that counts kept")
	protection = Config_deviceKeyProtection(state.config, third.key)
	testing.expect_value(t, protection, DeviceKeyProtection.OlderPassphrase)
}

// A copy of the folder from before the account had its passphrase, which was away since (plan
// 10.3): it still has the account key and gets a key of its own by itself. Only then, and when it
// has the locked key too, the clear one goes.
@(test)
testAnOldCopyComesBack :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_old_copy")
	defer PassphraseTest_deinit(&test)
	old := keyBackupTestJoin(test.root, "old copy")
	accountTestCopyProfile(old, test.dir)
	key := accountTestKey(test.state.config)
	PassphraseTest_lock(&test)
	original, _ := Config_deviceKey(test.state.config)
	locked := test.state.config.lockedKey
	lists := make([dynamic][]u8, context.temp_allocator)
	for list in Config_deviceListBytes(test.state.config) {
		append(&lists, bytes.clone(list, context.temp_allocator))
	}
	PassphraseTest_stop(&test)

	PassphraseTest_start(&test, old)
	state := &test.state
	first := Config_encryptionKeyID(state.config)
	testing.expect(t, State_keepOwnLists(state, lists[:]), "expected the server's lists kept")
	testing.expect(t, State_accountKeyWasLeft(state), "expected the copy to see it")
	e2ee, _ := State_e2eeEnsureStore(state, test.serverID)
	carol := testDeviceAccount(77)
	bundle := testBundleOf(carol, carol.first, e2ee.store.serverPublicKey, 1_600)
	keyBackupTestPin(&e2ee.store, carol, {bundle}, verified = true)
	PassphraseTest_tick(&test)
	own, _ := Config_deviceKey(state.config)
	testing.expect(t, state.config.device.isSet && own != original, "expected a key of its own")
	testing.expect(t, Config_encryptionKeyID(state.config) != first, "expected new encryption keys")
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active)
	testing.expect(t, len(state.config.private_key) > 0, "expected the account key still here")
	testing.expect(t, !State_accountKeyWasLeft(state), "expected it once")
	known := State_ownDeviceLists(state)
	device, _, found := common.KnownDeviceLists_deviceAfterAccountKey(known)
	testing.expect(t, found && device.deviceKey == original, "expected the other to stay the first")
	e2ee, _ = State_e2eeEnsureStore(state, test.serverID)
	pin, _ := KeyStore_pin(&e2ee.store, 77)
	assert(len(pin.sources) == 1, "expected the mark to be the first computer's word")
	testing.expect(t, pin.sources[0].deviceKey == original, "expected it named by its key of now")

	testing.expect(t, State_receivedLockedKey(state, original, locked), "expected it taken")
	PassphraseTest_connect(&test)
	expectLocked(t, &test, key, "the old copy")
	protection := Config_deviceKeyProtection(state.config, original)
	testing.expect_value(t, protection, DeviceKeyProtection.Protected)
}

// A profile that no server takes any more keeps its clear key: a computer that was removed is not
// the one to say that the account has moved on.
@(test)
testAComputerThatWasRemovedDoesNotLock :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_removed")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	keyBackupTestRemoved(state)
	OwnDevices_forgetLists(&state.ownDevices)
	assert(State_ownDeviceStanding(state) == .Removed, "expected it removed")
	locked := accountTestLock(state.config, deviceNow())
	testing.expect_value(t, State_takeLockedKey(state, locked), LockedKeyTaken.Taken)
	PassphraseTest_tick(&test)
	testing.expect(t, !state.config.device.isSet, "expected no computer added by itself")
	testing.expect(t, len(state.config.private_key) > 0, "expected its key kept")
}

// What a job holds is wiped when it is done with, whether it worked or not.
@(test)
testAnAccountKeyJobWipes :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_wipes")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	PassphraseTest_lock(&test)
	key := accountTestKey(state.config)
	recorder := KeyBackupSecretRecorder {
		backing = context.allocator,
		secrets = make([dynamic]string),
		leaked  = make([dynamic]string),
	}
	defer KeyBackupSecretRecorder_deinit(&recorder)
	for secret in ([]string {
			string(key[:]),
			KEY_BACKUP_TEST_PASSPHRASE,
			"another long passphrase",
		}) {
		append(&recorder.secrets, strings.clone(secret))
	}
	context.allocator = KeyBackupSecretRecorder_allocator(&recorder)
	for passphrase in ([]string{KEY_BACKUP_TEST_PASSPHRASE, "a wrong passphrase"}) {
		job := State_newAccountKeyJob(state, passphrase, "another long passphrase")
		accountKeyJobWork(job)
		sync.atomic_store(&job.done, true)
		worked := passphrase == KEY_BACKUP_TEST_PASSPHRASE
		testing.expect_value(t, job.err, worked ? KeyBackupError.None : .WrongPassphrase)
		testing.expect(t, (job.privateKey == {}) == !worked, "expected the key only when it worked")
		testing.expect(t, (job.newLocked == {}) == !worked, "expected a new one when it worked")
		testing.expect(t, job.passphrase == "" && job.newPassphrase == "", "expected both wiped")
		accountKeyJobFree(job)
	}
	testing.expect(t, recorder.frees > 4, "expected the recorder to see the frees")
	testing.expect_value(t, len(recorder.leaked), 0)
}

// More lists than a signature can name, in a locked account: nothing can be sent, a message without
// encryption neither, and the reason that is shown is the true one. After the passphrase it works,
// and the old lists from a server do not bring it back. A computer that is off the list hears that.
@(test)
testNothingIsSentUntilTheListsAreJoined :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_join")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	key := accountTestKey(state.config)
	PassphraseTest_lock(&test)
	own, _ := Config_deviceKey(state.config)
	base := State_ownDeviceLists(state).devices[:]
	lists: [common.DEVICE_LISTS_NAMED_MAX + 1][]u8
	for &list, index in lists {
		entries := make([dynamic]common.DeviceEntry, context.temp_allocator)
		append(&entries, ..base)
		other := testDevice()
		at := deviceNow() + u64(index) * 10
		assert(common.addDevice(&entries, other.key, at) == .None, "expected room")
		assert(common.removeDevice(&entries, other.key, at + 1) == .None, "expected it removed")
		list = make([]u8, common.DEVICE_LIST_MAX_BYTES, context.temp_allocator)
		size, err := common.signDeviceList(key, at + 2, entries[:], list)
		assert(err == .None, "expected a signed list")
		list = list[:size]
	}
	State_keepOwnLists(state, lists[:])
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Join)
	said := State_ownDeviceNotice(state).text
	testing.expect(t, strings.contains(said, "cannot send any message"), said)
	_, failure := State_signRoomChat(state, test.serverID, 1, "without encryption")
	testing.expect_value(t, failure, MESSAGE_LISTS_LOCKED_TEXT)
	_, failure = State_messageSigningKey(state, test.serverID)
	testing.expect_value(t, failure, MESSAGE_LISTS_LOCKED_TEXT)

	State_askPassphrase(state, .Join)
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	PassphraseTest_confirm(t, state)
	State_keepOwnLists(state, lists[:])
	testing.expect_value(t, len(state.config.device_lists), 1)
	_, failure = State_signRoomChat(state, test.serverID, 1, "without encryption")
	testing.expect_value(t, failure, "")

	// Five lists again, and one of them without this computer.
	for &list, index in lists {
		entries := make([dynamic]common.DeviceEntry, context.temp_allocator)
		append(&entries, ..State_ownDeviceLists(state).devices[:])
		at := deviceNow() + 100 + u64(index) * 10
		assert(common.addDevice(&entries, testDevice().key, at) == .None, "expected room")
		if index == 0 {
			assert(common.removeDevice(&entries, own, at) == .None, "expected it removed")
		}
		list = make([]u8, common.DEVICE_LIST_MAX_BYTES, context.temp_allocator)
		size, err := common.signDeviceList(key, at + 2, entries[:], list)
		assert(err == .None, "expected a signed list")
		list = list[:size]
	}
	State_keepOwnLists(state, lists[:])
	_, failure = State_messageSigningKey(state, test.serverID)
	testing.expect_value(t, failure, MESSAGE_NO_DEVICE_LIST_TEXT)
}

// Two or three computers get a passphrase in the same second, and another one was away. Whatever
// order the copies arrive in, all four end with the same one, and each knows it of the others.
@(test)
testPassphrasesOfTheSameSecondEndAsOne :: proc(t: ^testing.T) {
	COMPUTERS :: 4
	AT :: 1_900_000_000
	Item :: struct {
		from, to: int,
		locked:   LockedAccountKey,
	}
	account := testConfigWithServers({})
	defer Config_deinit(&account)
	Config_ensureDeviceList(&account, 1_700_000_000)
	devices: [COMPUTERS]TestDevice
	for &device, index in devices {
		device = testDevice()
		accountTestAddDevice(&account, device.key, 1_700_000_100 + u64(index))
	}
	copies: [COMPUTERS]LockedAccountKey
	for &locked, index in copies {
		locked = accountTestLock(account, index == 0 ? AT - 500 : AT)
	}
	winner := copies[0]
	for locked in copies {
		winner = lockedKeyCountsMore(locked, winner) ? locked : winner
	}
	states := make([]State, COMPUTERS)
	defer delete(states)
	seed := rand.create(86)
	context.random_generator = rand.default_random_generator(&seed)
	for run in 0 ..< 60 {
		for &state, index in states {
			config := Config_clone(account)
			defer Config_deinit(&config)
			common.wipeAndDeleteString(&config.private_key)
			config.account_key_locked = true
			config.device = {true, devices[index].privateKey, devices[index].key}
			// In every second run only two of them have a new one.
			config.lockedKey = copies[run % 2 == 0 && index == 1 ? 0 : index]
			state = State_initFromConfig(config)
		}
		defer for &state in states {
			State_deinit(&state)
		}
		expected := winner
		if run % 2 == 0 {
			expected = lockedKeyCountsMore(copies[2], copies[3]) ? copies[2] : copies[3]
		}
		items := make([dynamic]Item, context.temp_allocator)
		told: [COMPUTERS][COMPUTERS]LockedAccountKey // by whom, to whom
		arrived := 0
		for {
			// Each tells the others what it has at any time, and anything on the way arrives next.
			isQuiet := true
			for state, from in states {
				for to in 0 ..< COMPUTERS {
					if to == from || told[from][to] == state.config.lockedKey {
						continue
					}
					isQuiet = false
					if rand.int_max(2) == 0 {
						told[from][to] = state.config.lockedKey
						append(&items, Item{from, to, told[from][to]})
					}
				}
			}
			if len(items) == 0 {
				if isQuiet {
					break
				}
				continue
			}
			index := rand.int_max(len(items))
			item := items[index]
			unordered_remove(&items, index)
			done := State_receivedLockedKey(
				&states[item.to],
				devices[item.from].key,
				item.locked,
			)
			assert(done, "expected the item done with")
			arrived += 1
			assert(arrived < 500, "expected them to agree")
		}
		for state, index in states {
			isOne := state.config.lockedKey == expected
			testing.expectf(t, isOne, "run %d: computer %d has another copy", run, index)
			for device, other in devices {
				protection := Config_deviceKeyProtection(state.config, device.key)
				testing.expectf(
					t,
					other == index || protection == .Protected,
					"run %d: computer %d thinks %d is %v",
					run,
					index,
					other,
					protection,
				)
			}
		}
	}
}

// A passphrase that another computer set takes the place of the one that the user knows from this
// one, so the user hears of it, until they say OK. Not of the first one that this computer gets,
// not of one that was set here, and not before this computer has it.
@(test)
testAPassphraseFromElsewhereIsSaid :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_lock_changed")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop := testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	receive :: proc(state: ^State, from: TestDevice, locked: LockedAccountKey) -> bool {
		return State_receivedLockedKey(state, from.key, locked)
	}
	restart :: proc(test: ^PassphraseTest) {
		PassphraseTest_stop(test)
		PassphraseTest_start(test, test.dir)
	}
	AT :: 1_800_000_000
	copies: [4]LockedAccountKey
	for &locked, index in copies {
		locked = accountTestLock(state.config, AT + u64(index) * 86_400)
	}
	assert(receive(state, desktop, copies[0]), "expected the first one taken")
	PassphraseTest_tick(&test)
	PassphraseTest_connect(&test)
	testing.expect(t, Config_isLocked(state.config), "expected the account locked")
	testing.expect(t, !State_passphraseWasChanged(state), "expected nothing said of the first one")

	// The client ends after config.json was written: the passphrase of before still counts.
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Rename && strings.has_suffix(path, ACCOUNT_FILE_NAME)
	}
	testing.expect(t, !receive(state, desktop, copies[1]), "expected it to come again")
	fileWriteTestHook = nil
	restart(&test)
	testing.expect(t, state.config.lockedKey == copies[0], "expected the one of before")
	testing.expect_value(t, state.config.passphrase_changed_at, AT + 86_400)
	testing.expect(t, !State_passphraseWasChanged(state), "expected nothing said before it counts")

	assert(receive(state, desktop, copies[1]), "expected the second one taken")
	restart(&test)
	notice := State_ownDeviceNotice(state)
	testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Changed)
	testing.expect(t, strings.contains(notice.text, "on 2027-01-16"), notice.text)
	testing.expect(t, strings.contains(notice.text, "If that was not you, somebody"), notice.text)
	State_answerDeviceNotice(state, notice, .NotNow)
	testing.expect(t, !State_passphraseWasChanged(state), "expected it said once")
	restart(&test)
	testing.expect(t, !State_passphraseWasChanged(state), "expected it said once")

	// One that is set here is no news, whatever was not read yet.
	assert(receive(state, desktop, copies[2]), "expected the third one taken")
	testing.expect(t, State_passphraseWasChanged(state), "expected it said")
	taken := State_takeLockedKey(state, copies[3])
	testing.expect_value(t, taken, LockedKeyTaken.Taken)
	testing.expect(t, !State_passphraseWasChanged(state), "expected nothing said of the user's own")

	// Two are set in the same second. The one from the desktop counts.
	at := LockedAccountKey_lockedAt(copies[3]) + 1
	here, there := accountTestLock(state.config, at), LockedAccountKey{}
	there = accountTestLock(state.config, at)
	if lockedKeyCountsMore(here, there) {
		here, there = there, here
	}
	taken = State_takeLockedKey(state, here)
	testing.expect_value(t, taken, LockedKeyTaken.Taken)
	State_noteKeyBackup(state, "/backups/here.hckeys", here)
	testing.expect_value(t, len(State_olderKeyBackups(state)), 0)
	assert(receive(state, desktop, there), "expected it taken")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Changed)
	// A file with the one that lost opens with a passphrase that does not count any more.
	testing.expect_value(t, len(State_olderKeyBackups(state)), 1)

	// And the other way round: the desktop's arrives while the key is being made here, and the one
	// from here counts.
	here, there = accountTestLock(state.config, at + 1), accountTestLock(state.config, at + 1)
	if lockedKeyCountsMore(there, here) {
		here, there = there, here
	}
	assert(receive(state, desktop, there), "expected it taken")
	testing.expect(t, State_passphraseWasChanged(state), "expected it said")
	taken = State_takeLockedKey(state, here)
	testing.expect_value(t, taken, LockedKeyTaken.Taken)
	testing.expect(t, !State_passphraseWasChanged(state), "expected nothing said of the user's own")
	restart(&test)
	testing.expect(t, state.config.lockedKey == here, "expected the user's own")
	testing.expect(t, !State_passphraseWasChanged(state), "expected nothing said of the user's own")
}

// Somebody with the account key dates a copy as late as it goes. The very last second is refused.
// Another passphrase that is set after a copy from the second before that has the same date, and
// counts if its bytes do.
@(test)
testACopyOfTheLastSecondDoesNotEndTheChanges :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_last_second")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop := testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	PassphraseTest_lock(&test)
	before := state.config.lockedKey
	privateKey := accountTestKey(state.config)
	lockWith :: proc(privateKey: ^common.IdentityPrivateKeyBytes, salt: u8) -> LockedAccountKey {
		random: AccountLockRandom
		for &part in random.salt {
			part = salt
		}
		locked, err := lockAccountKeyWith(
			privateKey,
			KEY_BACKUP_TEST_PASSPHRASE,
			max(u64) - 1,
			KEY_BACKUP_TEST_PARAMETERS,
			random,
		)
		assert(err == .None, fmt.tprintf("expected the account key locked, got %v", err))
		return locked
	}
	setAnother :: proc(t: ^testing.T, state: ^State) {
		form := &state.passphrase
		State_askNewPassphrase(state)
		State_passphraseOwn(state)
		append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
		append(&form.fresh, "another long passphrase")
		append(&form.repeat, "another long passphrase")
		PassphraseTest_confirm(t, state)
	}

	last := lockWith(&privateKey, 0)
	tooLate := last
	endian.unchecked_put_u64le(tooLate[16:], max(u64))
	accountTestSignLock(privateKey, &tooLate)
	State_receivedLockedKey(state, desktop.key, tooLate)
	testing.expect(t, state.config.lockedKey == before, "expected the last second refused")

	assert(State_receivedLockedKey(state, desktop.key, last), "expected the one before it taken")
	setAnother(t, state)
	testing.expect(t, state.config.lockedKey != last, "expected another passphrase")
	testing.expect_value(t, state.devices.done, ACCOUNT_PASSPHRASE_SET_TEXT)
	testing.expect(t, !State_passphraseWasChanged(state), "expected nothing said of the user's own")

	// Whoever made the copy can see to it that none has greater bytes. The user is told.
	greatest := lockWith(&privateKey, max(u8))
	assert(State_receivedLockedKey(state, desktop.key, greatest), "expected it taken")
	setAnother(t, state)
	testing.expect(t, state.config.lockedKey == greatest, "expected none to count more")
	testing.expect_value(t, state.devices.problem, ACCOUNT_PASSPHRASE_OTHER_TEXT)
}
