package client

import "../common"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"

// Delete everything on this computer in the window (#86 MD6, delete_everything.odin,
// view_delete_everything.odin), on a profile that is really there. How the files go is in
// delete_profile_test.odin.

@(private = "file")
DeleteTest :: struct {
	view:       DevicesViewTest, // Draws the state of the profile
	root, dir:  string, // Temporary
	snapshot:   ConfigTestEnvSnapshot,
	state:      State,
	account:    TestDeviceAccount,
}

// A client that runs on Alice's profile. The key backup that she made is outside of it.
@(private = "file")
start :: proc(t: ^testing.T, test: ^DeleteTest, name: string) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	test.root = configTestCreateTempDir(name)
	test.dir = keyBackupTestJoin(test.root, "alice")
	config := accountTestProfile(test.dir)
	defer Config_deinit(&config)
	backup := keyBackupTestJoin(test.root, "alice.hckeys")
	assert(os.write_entire_file(backup, "sealed") == nil, "expected the backup")
	append(&config.key_backups, ConfigKeyBackup{path = strings.clone(backup)})
	configPath := keyBackupTestJoin(test.dir, "config.json")
	assert(writeConfigFile(configPath, config), "expected the config written")
	keyBackupTestAddCache(test.dir, config, "mark")

	test.snapshot = keyBackupTestEnterProfile(test.dir)
	configTestSetEnv("HOME", keyBackupTestJoin(test.root, "home"))
	loaded, err := loadConfig()
	assert(err.kind == .None, "expected the config")
	test.state = State_initFromConfig(loaded)
	Config_deinit(&loaded)
	test.state.keyStoreDir = strings.clone(keyBackupTestJoin(test.dir, "keys"))
	test.state.messageCacheDir = strings.clone(keyBackupTestJoin(test.dir, "cache"))
	test.state.persistConfig = true
	test.account = testDeviceAccountOf(&test.state, 1)
	DevicesViewTest_init(&test.view)
	test.view.other = &test.state
}

@(private = "file")
finish :: proc(t: ^testing.T, test: ^DeleteTest) {
	State_deinit(&test.state)
	DevicesViewTest_destroy(&test.view)
	keyBackupTestLeaveProfile(test.dir, test.snapshot)
	configTestRemovePathIfExists(test.root)
	testReleaseLock(t, &configTestMutex)
}

@(private = "file")
learn :: proc(test: ^DeleteTest, now: u64) {
	lists := [1][]u8{TestDeviceAccount_list(test.account, now)}
	learned, ok := Config_learnDeviceLists(&test.state.config, lists[:], now)
	assert(ok && learned.changed, "expected the list in the config")
}

@(private = "file")
expectNothingAsked :: proc(t: ^testing.T, test: ^DeleteTest, loc := #caller_location) {
	State_askDeleteEverything(&test.state)
	testing.expect(t, test.state.devices.page != .Delete, "expected no question", loc = loc)
	problem := State_deleteEverything(&test.state)
	testing.expect_value(t, problem, DELETE_EVERYTHING_REFUSED_TEXT, loc)
	testing.expect(t, !State_isDeleted(&test.state), loc = loc)
	testing.expect(t, !profileDeleteIsBegun(test.dir), "expected no mark", loc = loc)
}

@(private = "file")
hasWidget :: proc(test: ^DeleteTest, id: ui.ID) -> bool {
	DevicesViewTest_settle(&test.view)
	_, found := ui.Automation_findWidget(test.view.ctx.automation, id)
	return found
}

@(private = "file")
DELETE_ALL :: int(OwnDeviceAnswer.DeleteAll)

// Nothing is deleted because a server says that the computer was removed, nor on the last computer
// of the account. When the account's lists say it the user is asked, and may say no. After the
// second yes everything is gone, the window says what is left to do, and nothing is written again.
@(test)
testARemovedComputerDeletesEverything :: proc(t: ^testing.T) {
	test: DeleteTest
	start(t, &test, "hc86_everything")
	defer finish(t, &test)
	state := &test.state
	testApplyConnectedAs(state, state.config.servers[0].id, 1, false)
	event := ClientTransportRuntimeEvent {
		kind          = .SessionEnded,
		serverID      = state.config.servers[0].id,
		failureKind   = .DeviceRefused,
		message       = strings.clone(common.deviceRefusalMessage(.Removed)),
		deviceRefusal = .Removed,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	expectNothingAsked(t, &test)

	// Another computer took this one off the account.
	desk := TestDeviceAccount_add(&test.account, 1_700_000_200)
	TestDeviceAccount_remove(&test.account, test.account.first, 1_700_000_300)
	learn(&test, 1_700_000_300)
	assert(State_nameDevice(state, desk.key, "Desk"), "expected a name")
	files := len(keyBackupTestNames(test.dir))
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Removed)
	DevicesViewTest_click(t, &test.view, ui.idOf("device-notice", DELETE_ALL))
	testing.expect_value(t, state.devices.page, DevicesPage.Delete)
	for text in ([]string {
			DELETE_EVERYTHING_WARNING,
			DELETE_EVERYTHING_TEXT,
			"Your account stays on Desk.",
			DELETE_EVERYTHING_BACKUPS_TEXT,
			DELETE_EVERYTHING_FILES_TEXT,
			"alice.hckeys",
		}) {
		DevicesViewTest_settle(&test.view)
		testing.expectf(t, DevicesViewTest_shows(&test.view, text), "expected %q", text)
	}
	DevicesViewTest_click(t, &test.view, ui.idOf("delete-cancel"))
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	testing.expect_value(t, len(keyBackupTestNames(test.dir)), files)

	DevicesViewTest_click(t, &test.view, ui.idOf("device-notice", DELETE_ALL))
	DevicesViewTest_click(t, &test.view, ui.idOf("delete-everything"))
	testing.expect(t, State_isDeleted(state), "expected it begun")
	deadline := time.tick_now()
	for state.everything.job != nil && time.tick_since(deadline) < 20 * time.Second {
		State_pollDeleteEverything(state)
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, !state.everything.deletion.failed, "got %v", state.everything.deletion)
	DevicesViewTest_settle(&test.view)
	for text in ([]string {
			"is deleted",
			DELETE_EVERYTHING_BACKUPS_TEXT,
			DELETE_EVERYTHING_FILES_TEXT,
			"alice.hckeys",
		}) {
		testing.expectf(t, DevicesViewTest_shows(&test.view, text), "expected %q", text)
	}
	testing.expect(t, !os.exists(test.dir), "expected the profile gone")
	testing.expect(t, os.exists(keyBackupTestJoin(test.root, "alice.hckeys")))
	testing.expect(t, len(state.config.private_key) == 0, "expected no key in memory")
	testing.expect_value(t, len(state.config.servers), 0)

	// Whatever happens in the window now writes nothing.
	State_saveConfig(state)
	DevicesViewTest_click(t, &test.view, ui.idOf("delete-close"))
	testing.expect(t, state.everything.closes, "expected HayChat closed")
	testing.expect(t, !os.exists(test.dir), "expected nothing written")
}

@(private = "file", thread_local)
keyStoreWrites: struct {
	path:  string,
	count: int,
}

// A key store that could not be written before (#460) is not written after the second yes, neither
// at the next try nor when the client ends.
@(test)
testNoUnsavedKeyStoreIsWrittenAfterTheDeletion :: proc(t: ^testing.T) {
	test: DeleteTest
	start(t, &test, "hc460_deleted")
	defer finish(t, &test)
	state := &test.state
	state.messageCache.unthreaded = true // The hooks are this thread's.
	state.everything.unthreaded = true
	serverID := state.config.servers[0].id
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	assert(ok, "expected the key store")
	path := strings.clone(e2ee.store.path, context.temp_allocator)
	e2ee.store.signInNumber = 7
	State_e2eeSaveStore(state, e2ee)
	State_waitForKeyStores(state)
	assert(os.exists(path), "expected the file")
	startTestHoldReplacing(path)
	e2ee.store.signInNumber = 8
	State_e2eeSaveStore(state, e2ee)
	State_waitForKeyStores(state)
	startTestReleaseReplacing()
	assert(len(state.unsavedKeyStores) == 1, "expected the save to fail")
	desk := TestDeviceAccount_add(&test.account, 1_700_000_200)
	TestDeviceAccount_remove(&test.account, test.account.first, 1_700_000_300)
	learn(&test, 1_700_000_300)
	assert(State_nameDevice(state, desk.key, "Desk"), "expected a name")

	keyStoreWrites = {path, 0}
	defer keyStoreWrites = {}
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		if step == .Create && path == keyStoreWrites.path {
			keyStoreWrites.count += 1
		}
		return false
	}
	defer fileWriteTestHook = nil
	testing.expect_value(t, State_deleteEverything(state), "")
	State_pollDeleteEverything(state, wait = true)
	testing.expectf(t, !state.everything.deletion.failed, "got %v", state.everything.deletion)
	state.e2eeNowOverrideMS = State_e2eeNowMS(state) + 2 * KEY_STORE_RETRY_MAX_MS
	State_e2eeTick(state)
	State_deinit(state)
	testing.expect_value(t, keyStoreWrites.count, 0)
	testing.expect(t, !os.exists(path), "expected no key store")
}

// The last computer of the account is not offered it: with its files the account would be gone.
@(test)
testTheLastComputerIsNotDeleted :: proc(t: ^testing.T) {
	test: DeleteTest
	start(t, &test, "hc86_everything_last")
	defer finish(t, &test)
	state := &test.state
	desk := TestDeviceAccount_add(&test.account, 1_700_000_200)
	TestDeviceAccount_remove(&test.account, test.account.first, 1_700_000_300)
	learn(&test, 1_700_000_300)
	testing.expect(t, State_canDeleteEverything(state))
	State_askDeleteEverything(state)
	// The question is open when it hears that the other one was removed too, on this one.
	for &device in test.account.devices {
		device.removedAt = device.deviceKey == desk.key ? 1_700_000_250 : 0
	}
	learn(&test, 1_700_000_400)
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Returnable)
	testing.expect(t, !hasWidget(&test, ui.idOf("delete-everything")), "expected no button")
	testing.expect(t, !hasWidget(&test, ui.idOf("device-notice", DELETE_ALL)))
	expectNothingAsked(t, &test)
	testing.expect(t, hasWidget(&test, ui.idOf("device-notice", int(OwnDeviceAnswer.ReadKept))))
}

// A file that cannot be deleted is named, and what somebody else put there. Try again goes on with
// the rest once the file is free.
@(test)
testTheWindowNamesWhatCannotBeDeleted :: proc(t: ^testing.T) {
	test: DeleteTest
	start(t, &test, "hc86_everything_blocked")
	defer finish(t, &test)
	defer fileWriteTestHook = nil
	state := &test.state
	TestDeviceAccount_add(&test.account, 1_700_000_200)
	TestDeviceAccount_remove(&test.account, test.account.first, 1_700_000_300)
	learn(&test, 1_700_000_300)
	notes := keyBackupTestJoin(test.dir, "notes.txt")
	assert(os.write_entire_file(notes, "mine") == nil, "expected the file")
	state.everything.unthreaded = true
	// This computer was added with a file and never made one: it says all the same that they stay.
	for backup in state.config.key_backups {
		delete(backup.path)
	}
	clear(&state.config.key_backups)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Delete && strings.has_suffix(path, ".hcmsgs")
	}
	State_askDeleteEverything(state)
	DevicesViewTest_settle(&test.view)
	testing.expect(t, DevicesViewTest_shows(&test.view, DELETE_EVERYTHING_BACKUPS_TEXT))
	testing.expect(t, !DevicesViewTest_shows(&test.view, DELETE_EVERYTHING_FILES_TEXT))
	DevicesViewTest_click(t, &test.view, ui.idOf("delete-everything"))
	State_pollDeleteEverything(state)
	DevicesViewTest_settle(&test.view)
	for text in ([]string {
			"Some files are still there.",
			DELETE_EVERYTHING_FAILED_TEXT,
			DELETE_EVERYTHING_BACKUPS_TEXT,
			".hcmsgs",
			"notes.txt",
		}) {
		testing.expectf(t, DevicesViewTest_shows(&test.view, text), "expected %q", text)
	}
	testing.expect(t, !os.exists(keyBackupTestJoin(test.dir, "config.json")))
	testing.expect(t, profileDeleteIsBegun(test.dir), "expected the mark")

	fileWriteTestHook = nil
	DevicesViewTest_click(t, &test.view, ui.idOf("delete-again"))
	State_pollDeleteEverything(state)
	testing.expect(t, !hasWidget(&test, ui.idOf("delete-again")), "expected it done")
	testing.expect(t, DevicesViewTest_shows(&test.view, "is deleted"), "expected it said")
	left := keyBackupTestNames(test.dir)
	testing.expectf(t, len(left) == 1 && left[0] == "notes.txt", "got %v", left)
}
