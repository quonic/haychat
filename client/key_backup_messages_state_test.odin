#+feature dynamic-literals
package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"

// Messages in key backups as Settings → Keys and the harness handle them (key_backup_state.odin,
// #85): what an export takes along, how a restore brings it into another profile, and into the
// one it came from.

// bob with three messages of alice's in his cache, his config.json, and Settings → Keys open.
@(private = "file")
MessagesStateTest :: struct {
	using direct: CacheTestDirect,
	outside:      string, // Where other profiles are, and the backup
	path:         string, // Temp-allocated: the backup
}

@(private = "file")
messagesStateTestInit :: proc(test: ^MessagesStateTest, name: string) {
	cacheTestDirectInit(&test.direct, name)
	test.outside = configTestCreateTempDir(fmt.tprintf("%s_outside", name))
	test.path = keyBackupTestJoin(test.outside, "bob.hckeys")
	for text in ([]string{"one", "two", "three"}) {
		cacheTestDirectSend(&test.direct, text)
	}
	cacheTestDirectPage(&test.direct, test.rows[:])
	cacheTestPump(&test.bob)
	bob := &test.bob
	assert(
		writeConfigFile(keyBackupTestJoin(test.root, "config.json"), bob.config),
		"expected the config saved",
	)
	bob.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(bob, .Keys)
}

@(private = "file")
messagesStateTestDeinit :: proc(test: ^MessagesStateTest) {
	configTestRemovePathIfExists(test.outside)
	cacheTestDirectDeinit(&test.direct)
}

// Runs the window's loop until state's job is done.
@(private = "file")
messagesStateTestWait :: proc(state: ^State) {
	start := time.tick_now()
	for state.keyBackup.job != nil {
		State_pollKeyBackup(state)
		assert(time.tick_since(start) < 60 * time.Second, "expected the job to finish")
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
messagesStateTestExport :: proc(t: ^testing.T, test: ^MessagesStateTest) {
	form := &test.bob.keyBackup
	for buffer in ([]^[dynamic]u8{&form.exportPassphrase, &form.exportRepeat}) {
		ui.wipePassword(buffer)
		append(buffer, KEY_BACKUP_TEST_PASSPHRASE)
	}
	State_keyBackupExportTo(&test.bob, test.path)
	messagesStateTestWait(&test.bob)
	testing.expect_value(t, form.exportError, "")
	testing.expect_value(t, form.exportedPath, test.path)
	testing.expect_value(t, form.exportedSkipped, 0)
}

// Opens the backup in state, up to the confirmation.
@(private = "file")
messagesStateTestOpen :: proc(t: ^testing.T, state: ^State, path: string) {
	form := &state.keyBackup
	State_openSettings(state, .Keys)
	State_keyBackupChoose(state, path)
	ui.wipePassword(&form.importPassphrase)
	append(&form.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupOpen(state)
	messagesStateTestWait(state)
	testing.expect_value(t, form.importError, "")
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
}

@(private = "file")
messagesStateTestAccept :: proc(state: ^State) {
	State_keyBackupToggleAccepted(state)
	State_keyBackupConfirm(state)
}

// A client in a new profile, whose next server gets the ID of the fixture's.
@(private = "file")
messagesStateTestFresh :: proc(dir: string) -> State {
	assert(os.make_directory(dir) == nil, "expected the fresh profile directory")
	config := testConfigWithServers(
		{Server{id = DM_E2EE_TEST_SERVER - 1, name = "New", host = "chat.example.org", port = 1}},
	)
	defer Config_deinit(&config)
	ensureDeviceID(&config)
	assert(writeConfigFile(keyBackupTestJoin(dir, "config.json"), config), "expected a config")
	state := State_initFromConfig(config)
	state.keyStoreDir = keyStoreDirForProfile(dir, config)
	state.messageCacheDir = messageCacheDirForProfile(dir, config)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	return state
}

// Expects no staged directory in the profile in dir. The key stores and the cache that a restore
// replaced stay there in these tests, whose process does not hold the profile's lock.
@(private = "file")
messagesStateTestExpectClean :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
	for name in keyBackupTestNames(dir) {
		testing.expectf(t, !strings.contains(name, "import-"), "%s is left", name, loc = loc)
	}
}

// state is signed in as bob, and the server lists the three messages without their bytes.
@(private = "file")
messagesStateTestExpectShown :: proc(
	t: ^testing.T,
	test: ^MessagesStateTest,
	state: ^State,
	loc := #caller_location,
) {
	testApplyConnectedAs(state, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)
	state^, test.bob = test.bob, state^
	defer state^, test.bob = test.bob, state^
	cacheTestDirectPage(&test.direct, test.rows[:], stripped = true)
	start := time.tick_now()
	for dmTestEntry(&test.bob, DM_E2EE_TEST_ALICE, 102).security.protection != .Encrypted {
		State_pollMessageCache(&test.bob)
		if time.tick_since(start) > 20 * time.Second {
			break
		}
		time.sleep(time.Millisecond)
	}
	for text, index in ([]string{"one", "two", "three"}) {
		cacheTestExpectText(t, &test.bob, 100 + index, text, loc)
	}
}

// A backup with messages, restored on another computer: they are there when the server has lost
// them, the key store knows their file, and nothing of the import is left.
@(test)
testKeyBackupRestoreBringsMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(&test, "hc85_restore_messages")
	defer messagesStateTestDeinit(&test)
	State_pollMessageCache(&test.bob)
	cacheTestPump(&test.bob)
	testing.expect(
		t,
		State_keyBackupMessageBytes(&test.bob) > MESSAGE_CACHE_HEADER_SIZE,
		"expected the size for the export's box",
	)
	messagesStateTestExport(t, &test)

	dir := keyBackupTestJoin(test.outside, "fresh")
	fresh := messagesStateTestFresh(dir)
	defer State_deinit(&fresh)
	messagesStateTestOpen(t, &fresh, test.path)
	form := &fresh.keyBackup
	summary := form.confirmation.contents.messages.summary
	testing.expect_value(t, summary.conversations, 1)
	testing.expect(t, keyBackupMessagesAreWhole(summary), "expected all of them to open")
	testing.expect(t, form.confirmation.fresh, "expected an unused profile")
	// Only for the same account.
	State_keyBackupAddOnly(&fresh)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	messagesStateTestAccept(&fresh)
	testing.expect_value(t, form.phase, KeyBackupPhase.Staging)
	messagesStateTestWait(&fresh)
	testing.expect_value(t, form.importError, "")
	testing.expect(t, form.restored && !form.added.isDone, "expected the restore done")
	testing.expect_value(t, fresh.config.public_key, test.bob.config.public_key)
	testing.expect_value(t, fresh.config.servers[0].id, DM_E2EE_TEST_SERVER)
	testing.expect_value(t, fresh.messageCacheDir, keyBackupTestJoin(dir, "cache"))
	messagesStateTestExpectClean(t, dir)
	e2ee, loaded := State_e2eeEnsureStore(&fresh, DM_E2EE_TEST_SERVER)
	assert(loaded, "expected the restored key store")
	file, known := KeyStore_cacheFile(&e2ee.store, .Direct, DM_E2EE_TEST_ALICE)
	testing.expect(t, known && file.fileID != {}, "expected the key store to name the file")
	messagesStateTestExpectShown(t, &test, &fresh)
	conversation := State_messageCacheDirect(&fresh, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
}

// The box unticked, and a client that keeps no messages: a backup of the keys alone, which
// restores as before.
@(test)
testKeyBackupWithoutMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(&test, "hc85_without_messages")
	defer messagesStateTestDeinit(&test)
	test.bob.keyBackup.leaveOutMessages = true
	messagesStateTestExport(t, &test)
	messagesStateTestOpen(t, &test.bob, test.path)
	confirmation := &test.bob.keyBackup.confirmation
	testing.expect(t, confirmation.sameAccount, "expected bob's own backup")
	testing.expect(t, !keyBackupCanAdd(confirmation^), "expected nothing to add")
	State_keyBackupAddOnly(&test.bob)
	testing.expect_value(t, test.bob.keyBackup.phase, KeyBackupPhase.Confirming)
	for store in confirmation.contents.stores {
		testing.expect_value(t, len(store.cacheFiles), 0)
	}
	// Restored over the same account: the messages here stay.
	messagesStateTestAccept(&test.bob)
	testing.expect(t, test.bob.keyBackup.restored, "expected the restore done")
	testing.expect_value(t, test.bob.keyBackup.phase, KeyBackupPhase.Idle)
	path := keyBackupTestJoin(
		test.bob.messageCacheDir,
		test.bob.config.servers[0].pinned_server_fingerprint,
		fmt.tprintf("d%d.hcmsgs", DM_E2EE_TEST_ALICE),
	)
	testing.expect(t, os.exists(path), "expected the messages of the same account kept")
}

// The same account: adding only the messages changes nothing else of the profile, and going back
// to the whole backup adds them too.
@(test)
testKeyBackupOverTheSameAccount :: proc(t: ^testing.T) {
	for whole in ([]bool{false, true}) {
		test: MessagesStateTest
		messagesStateTestInit(&test, "hc85_same_account")
		defer messagesStateTestDeinit(&test)
		messagesStateTestExport(t, &test)
		bob := &test.bob
		importTestForget(bob, test.root)
		// This computer has one the backup lacks.
		cacheTestDirectSend(&test.direct, "four")
		cacheTestDirectPage(&test.direct, test.rows[3:])
		cacheTestPump(bob)
		configPath := keyBackupTestJoin(test.root, "config.json")
		config := keyBackupTestReadFile(configPath)
		deviceID := strings.clone(bob.config.device_id, context.temp_allocator)

		messagesStateTestOpen(t, bob, test.path)
		testing.expect(t, keyBackupCanAdd(bob.keyBackup.confirmation), "expected the choice")
		if whole {
			messagesStateTestAccept(bob)
			testing.expect(t, bob.keyBackup.restored, "expected the restore done")
			testing.expect(t, bob.config.device_id != deviceID, "expected a new device ID")
			// The sessions ended, and the job waits for the next one.
			serverID := bob.config.servers[0].id
			testing.expect_value(t, State_selfUserID(bob, serverID), 0)
			testApplyConnectedAs(bob, serverID, DM_E2EE_TEST_BOB, false)
		} else {
			State_keyBackupAddOnly(bob)
		}
		testing.expect_value(t, bob.keyBackup.phase, KeyBackupPhase.Adding)
		// It goes on while Settings are closed.
		State_closeSettings(bob)
		messagesStateTestWait(bob)
		added := bob.keyBackup.added
		testing.expect_value(t, added.err, KeyBackupError.None)
		testing.expect_value(t, added.result, MessageCacheImportResult{messages = 3})
		messagesStateTestExpectClean(t, test.root)
		if !whole {
			testing.expect(
				t,
				slice.equal(keyBackupTestReadFile(configPath), config) &&
				bob.config.device_id == deviceID,
				"expected the profile's config unchanged",
			)
		}
	}
}

// A restore that fails, is given up or is cut off leaves the old account with its messages, and
// nothing of the backup's.
@(test)
testKeyBackupRestoreOfMessagesFails :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(&test, "hc85_restore_fails")
	defer messagesStateTestDeinit(&test)
	messagesStateTestExport(t, &test)
	defer fileWriteTestHook = nil
	for what in ([]string{"config.json", "storage.key", "newer", "closed", "stopped", "quit"}) {
		dir := keyBackupTestJoin(test.outside, fmt.tprintf("fresh %s", what))
		fresh := messagesStateTestFresh(dir)
		configPath := keyBackupTestJoin(dir, "config.json")
		config := keyBackupTestReadFile(configPath)
		storageKeyPath := keyBackupTestJoin(dir, STORAGE_KEY_FILE_NAME)
		if what == "newer" {
			data := storageKeyEncode(StorageKey(7))
			data[8] += 1 // Its version
			assert(os.write_entire_file(storageKeyPath, data[:]) == nil, "expected a file")
		}
		messagesStateTestOpen(t, &fresh, test.path)
		form := &fresh.keyBackup
		if what == "config.json" {
			fileWriteTestHook = keyBackupTestConfigFails
		} else if what == "storage.key" {
			// Its file cannot be made: a directory has its name.
			assert(os.make_directory(storageKeyPath) == nil, "expected a directory")
		}
		messagesStateTestAccept(&fresh)
		testing.expect_value(t, form.phase, KeyBackupPhase.Staging)
		switch what {
		case "closed":
			State_closeSettings(&fresh)
		case "stopped":
			State_keyBackupStop(&fresh)
		}
		expected := KeyBackupError.None
		switch what {
		case "config.json":
			expected = .ProfileWriteFailed
		case "storage.key", "newer":
			expected = .StorageKeyUnusable
		case "stopped":
			expected = .Cancelled
		}
		if what != "quit" {
			messagesStateTestWait(&fresh)
			testing.expectf(
				t,
				form.importError == keyBackupErrorText(expected) && !form.restored,
				"%s: got %q, restored %v",
				what,
				form.importError,
				form.restored,
			)
			testing.expect(t, fresh.config.public_key != test.bob.config.public_key, what)
		}
		fileWriteTestHook = nil
		State_deinit(&fresh)
		messagesStateTestExpectClean(t, dir)
		testing.expectf(
			t,
			slice.equal(keyBackupTestReadFile(configPath), config),
			"%s: expected the config unchanged",
			what,
		)
	}
}

// The harness's commands: what an export and an import say of the messages, and the event when
// adding them is done.
@(test)
testHeadlessKeyBackupMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(&test, "hc85_headless_backup")
	defer messagesStateTestDeinit(&test)
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	harness := HeadlessHarness {
		out      = strings.to_writer(&builder),
		commands = HEADLESS_COMMANDS[:],
	}
	harness.state, test.bob = test.bob, {}
	defer {
		test.bob, harness.state = harness.state, {}
		HeadlessHarness_deinit(&harness)
	}
	run :: proc(harness: ^HeadlessHarness, builder: ^strings.Builder, line: string) -> string {
		strings.builder_reset(builder)
		headlessHandleLine(harness, line)
		start := time.tick_now()
		for harness.state.keyBackup.job != nil {
			headlessPollKeyBackup(harness)
			assert(time.tick_since(start) < 60 * time.Second, "expected the job to finish")
			time.sleep(time.Millisecond)
		}
		return strings.to_string(builder^)
	}
	expect :: proc(t: ^testing.T, out: string, parts: ..string, loc := #caller_location) {
		for part in parts {
			testing.expectf(t, strings.contains(out, part), "%s in %s", part, out, loc = loc)
		}
		hasPassphrase := strings.contains(out, KEY_BACKUP_TEST_PASSPHRASE)
		testing.expect(t, !hasPassphrase, "expected no passphrase", loc = loc)
	}
	state := &harness.state
	State_closeSettings(state)
	keysPath := keyBackupTestJoin(test.outside, "keys.hckeys")
	out := run(
		&harness,
		&builder,
		fmt.tprintf("key-export-keys %s %s", keysPath, KEY_BACKUP_TEST_PASSPHRASE),
	)
	expect(t, out, `"ok":true`, `"messages":null`)
	addKeys := fmt.tprintf("key-add-messages %s %s", keysPath, KEY_BACKUP_TEST_PASSPHRASE)
	expect(t, run(&harness, &builder, addKeys), `"ok":false`, "There are no messages in")
	line := fmt.tprintf("key-export %s %s", test.path, KEY_BACKUP_TEST_PASSPHRASE)
	expect(t, run(&harness, &builder, line), `"ok":true`, `"conversations":1`, `"unreadable":0`)

	importTestForget(state, test.root)
	line = fmt.tprintf("key-add-messages %s %s", test.path, KEY_BACKUP_TEST_PASSPHRASE)
	out = run(&harness, &builder, line)
	expect(t, out, `"cmd":"key-add-messages"`, `"event":"key_messages"`, `"error":""`)
	expect(t, out, `"messages":3`, `"refused":0`, `"skipped":0`, "3 messages were added.")
	testing.expect_value(t, harness.pendingEvents[.KeyMessages], 1)
	// Another account's.
	delete(state.config.public_key)
	state.config.public_key = strings.clone(
		"0101010101010101010101010101010101010101010101010101010101010101",
	)
	out = run(&harness, &builder, line)
	expect(t, out, `"ok":false`, "This backup is of another account.")
}
