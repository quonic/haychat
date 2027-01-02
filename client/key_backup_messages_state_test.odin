#+feature dynamic-literals
package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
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
messagesStateTestInit :: proc(
	t: ^testing.T,
	test: ^MessagesStateTest,
	name: string,
) {
	cacheTestDirectInit(t, &test.direct, name)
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

// Waits for the running job's end, and leaves its result to State_pollKeyBackup.
@(private = "file")
messagesStateTestJobDone :: proc(state: ^State) {
	start := time.tick_now()
	for !sync.atomic_load(&state.keyBackup.job.done) {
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
	// With the file the account got its passphrase, and this computer, which signed in with the
	// account key, one of its own. So it signs in again.
	testApplyConnectedAs(&test.bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)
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
	keyBackupTestAnswer(state)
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

// What the key store says of the file of bob's conversation with alice.
@(private = "file")
messagesStateTestCacheFile :: proc(
	t: ^testing.T,
	state: ^State,
	loc := #caller_location,
) -> KeyStoreCacheFile {
	e2ee, loaded := State_e2eeEnsureStore(state, state.config.servers[0].id)
	if !testing.expect(t, loaded, "expected the key store", loc = loc) {
		return {}
	}
	file, known := KeyStore_cacheFile(&e2ee.store, .Direct, DM_E2EE_TEST_ALICE)
	if !testing.expect(t, known, "expected the key store to name the file", loc = loc) {
		return {}
	}
	return file^
}

// Starts bob again from what is on the disk, and expects texts from his own files, which the key
// store calls the right ones.
@(private = "file")
messagesStateTestRestart :: proc(
	t: ^testing.T,
	test: ^MessagesStateTest,
	texts: []string,
	loc := #caller_location,
) {
	State_deinit(&test.bob)
	config := keyBackupTestLoadConfig(t, test.root)
	defer Config_deinit(&config)
	config.servers[0].id = DM_E2EE_TEST_SERVER
	test.bob = State_initFromConfig(config)
	bob := &test.bob
	bob.keyStoreDir = keyStoreDirForProfile(test.root, config)
	bob.messageCacheDir = messageCacheDirForProfile(test.root, config)
	bob.messageCache.unthreaded = true
	State_messageCacheWorker(bob).clockUS = CACHE_TEST_NOW_US
	testApplyConnectedAs(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)
	cacheTestDirectPage(&test.direct, test.rows[:], stripped = true)
	cacheTestPump(bob)
	for text, index in texts {
		cacheTestExpectText(t, bob, 100 + index, text, loc)
	}
	conversation := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{}, loc = loc)
}

// A backup with messages, restored on another computer: they are there when the server has lost
// them, the key store knows their file, and nothing of the import is left.
@(test)
testKeyBackupRestoreBringsMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc85_restore_messages")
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
	messagesStateTestInit(t, &test, "hc85_without_messages")
	defer messagesStateTestDeinit(&test)
	test.bob.keyBackup.leaveOutMessages = true
	messagesStateTestExport(t, &test)
	keyBackupTestRemoved(&test.bob)
	messagesStateTestOpen(t, &test.bob, test.path)
	confirmation := &test.bob.keyBackup.confirmation
	testing.expect(t, confirmation.sameAccount, "expected bob's own backup")
	testing.expect(t, !keyBackupCanAdd(confirmation^), "expected nothing to add")
	State_keyBackupAddOnly(&test.bob)
	testing.expect_value(t, test.bob.keyBackup.phase, KeyBackupPhase.Confirming)
	for store in confirmation.contents.stores {
		testing.expect_value(t, len(store.cacheFiles), 0)
	}
	// Restored over the same account: the messages here stay, and so does what is known of them.
	known := messagesStateTestCacheFile(t, &test.bob)
	messagesStateTestAccept(&test.bob)
	testing.expect(t, test.bob.keyBackup.restored, "expected the restore done")
	testing.expect_value(t, test.bob.keyBackup.phase, KeyBackupPhase.Idle)
	testing.expect_value(t, messagesStateTestCacheFile(t, &test.bob), known)
	messagesStateTestRestart(t, &test, {"one", "two", "three"})
}

// The same account: adding only the messages changes nothing else of the profile, and going back
// to the whole backup adds them too.
@(test)
testKeyBackupOverTheSameAccount :: proc(t: ^testing.T) {
	for whole in ([]bool{false, true}) {
		test: MessagesStateTest
		messagesStateTestInit(t, &test, "hc85_same_account")
		defer testReleaseLock(t, &directMessageSendBridgeTestMutex)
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

		if whole {
			keyBackupTestRemoved(bob)
		}
		messagesStateTestOpen(t, bob, test.path)
		testing.expect(t, keyBackupCanAdd(bob.keyBackup.confirmation), "expected the choice")
		known := messagesStateTestCacheFile(t, bob)
		if whole {
			messagesStateTestAccept(bob)
			testing.expect(t, bob.keyBackup.restored, "expected the restore done")
			// This computer's file, not the one in the backup, which had the same name.
			testing.expect_value(t, messagesStateTestCacheFile(t, bob).fileID, known.fileID)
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
				slice.equal(keyBackupTestReadFile(configPath), config),
				"expected the profile's config unchanged",
			)
		}
		messagesStateTestRestart(t, &test, {"one", "two", "three", "four"})
	}
}

// A backup that is not the one that was confirmed any more: what is left of it does not take the
// place of the account that is here. One that was damaged before is restored, as was confirmed.
@(test)
testKeyBackupChangedAfterTheCheck :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc85_backup_changed")
	defer messagesStateTestDeinit(&test)
	messagesStateTestExport(t, &test)
	whole := keyBackupTestReadFile(test.path)
	for what in ([]string{"cut", "damaged", "damaged before"}) {
		path := keyBackupTestJoin(test.outside, fmt.tprintf("%s.hckeys", what))
		assert(os.write_entire_file(path, whole) == nil, "expected a copy of the backup")
		dir := keyBackupTestJoin(test.outside, fmt.tprintf("fresh %s", what))
		fresh := messagesStateTestFresh(dir)
		defer State_deinit(&fresh)
		configPath := keyBackupTestJoin(dir, "config.json")
		config := keyBackupTestReadFile(configPath)
		damaged := slice.clone(whole, context.temp_allocator)
		damaged[len(damaged) - 1] ~= 1
		if what == "damaged before" {
			assert(os.write_entire_file(path, damaged) == nil, "expected it damaged")
		}
		messagesStateTestOpen(t, &fresh, path)
		form := &fresh.keyBackup
		messages := form.confirmation.contents.messages
		testing.expect_value(t, messages.summary.damaged, what == "damaged before" ? 1 : 0)
		switch what {
		case "cut":
			// Where the keys end, so that nothing but the messages is missing.
			assert(os.write_entire_file(path, whole[:messages.offset]) == nil, "expected it cut")
		case "damaged":
			assert(os.write_entire_file(path, damaged) == nil, "expected it damaged")
		}
		messagesStateTestAccept(&fresh)
		messagesStateTestWait(&fresh)
		messagesStateTestExpectClean(t, dir)
		if what == "damaged before" {
			testing.expect_value(t, form.importError, "")
			testing.expect(t, form.restored, "expected the restore done")
			continue
		}
		testing.expect_value(t, form.importError, keyBackupErrorText(.BackupChanged))
		testing.expectf(t, form.confirmedFailed && !form.restored, "%s: expected no restore", what)
		same := slice.equal(keyBackupTestReadFile(configPath), config)
		testing.expectf(t, same, "%s: expected the config unchanged", what)
	}

	Summary :: KeyBackupMessagesSummary
	before := Summary{conversations = 3, bytes = 500, damaged = 1}
	for fewer in ([]Summary {
			{conversations = 2, bytes = 500, damaged = 1},
			{conversations = 3, bytes = 499, damaged = 1},
			{conversations = 3, bytes = 500, damaged = 2},
			{conversations = 3, bytes = 500, damaged = 1, isCut = true},
		}) {
		testing.expectf(t, keyBackupMessagesAreFewer(fewer, before), "%v", fewer)
	}
	cut := Summary{isCut = true}
	testing.expect(t, !keyBackupMessagesAreFewer(before, before), "expected the same accepted")
	testing.expect(t, !keyBackupMessagesAreFewer(cut, cut), "expected the same cut accepted")
}

// A profile whose storage.key cannot be used cannot keep the backup's messages. The user is asked
// again whether to restore the rest, and adds the messages once it can be used.
@(test)
testKeyBackupRestoreWithoutItsMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc85_storage_key_unusable")
	defer messagesStateTestDeinit(&test)
	messagesStateTestExport(t, &test)
	for what in ([]string{"newer", "unreadable"}) {
		dir := keyBackupTestJoin(test.outside, what)
		fresh := messagesStateTestFresh(dir)
		defer State_deinit(&fresh)
		configPath := keyBackupTestJoin(dir, "config.json")
		config := keyBackupTestReadFile(configPath)
		storageKeyPath := keyBackupTestJoin(dir, STORAGE_KEY_FILE_NAME)
		if what == "newer" {
			data := storageKeyEncode(StorageKey(7))
			data[8] += 1 // Its version
			assert(os.write_entire_file(storageKeyPath, data[:]) == nil, "expected a file")
		} else {
			assert(os.make_directory(storageKeyPath) == nil, "expected a directory")
		}
		messagesStateTestOpen(t, &fresh, test.path)
		form := &fresh.keyBackup
		testing.expect(t, !form.confirmation.withoutMessages, "expected all of the backup first")
		messagesStateTestAccept(&fresh)
		testing.expect_value(t, form.phase, KeyBackupPhase.Staging)
		messagesStateTestWait(&fresh)

		// Asked again, with the box to tick again. Nothing has changed.
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
		testing.expect(t, form.confirmation.withoutMessages, "expected the rest offered")
		testing.expect(t, !form.confirmation.accepted, "expected it asked again")
		testing.expect(t, !form.restored && form.scrollToTop, "expected the page from its start")
		messagesStateTestExpectClean(t, dir)
		same := slice.equal(keyBackupTestReadFile(configPath), config)
		testing.expectf(t, same, "%s: expected the config unchanged", what)
		State_keyBackupConfirm(&fresh)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
		messagesStateTestAccept(&fresh)
		testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
		testing.expect_value(t, form.importError, "")
		testing.expect(t, form.restored, "expected the rest restored")
		testing.expect_value(t, fresh.config.public_key, test.bob.config.public_key)
		messagesStateTestExpectClean(t, dir)

		// Until then the messages cannot be added either, and it says so.
		serverID := fresh.config.servers[0].id
		addMessages :: proc(t: ^testing.T, state: ^State, path: string) -> KeyBackupAdded {
			messagesStateTestOpen(t, state, path)
			testing.expect(t, keyBackupCanAdd(state.keyBackup.confirmation), "expected the choice")
			State_keyBackupAddOnly(state)
			messagesStateTestWait(state)
			testing.expect_value(t, state.keyBackup.added.err, KeyBackupError.None)
			return state.keyBackup.added
		}
		testApplyConnectedAs(&fresh, serverID, DM_E2EE_TEST_BOB, false)
		expected := MessageCacheImportResult{skippedSize = 3}
		expected.skipped[.Unusable] = 1
		testing.expect_value(t, addMessages(t, &fresh, test.path).result, expected)

		// As the page says: the file is put right, HayChat started again, the backup opened again.
		State_deinit(&fresh)
		assert(os.remove(storageKeyPath) == nil, "expected the storage key put right")
		restored := keyBackupTestLoadConfig(t, dir)
		defer Config_deinit(&restored)
		fresh = State_initFromConfig(restored)
		fresh.keyStoreDir = keyStoreDirForProfile(dir, restored)
		fresh.messageCacheDir = messageCacheDirForProfile(dir, restored)
		testApplyConnectedAs(&fresh, serverID, DM_E2EE_TEST_BOB, false)
		added := addMessages(t, &fresh, test.path)
		testing.expect_value(t, added.result, MessageCacheImportResult{messages = 3})
	}
}

// A restore that fails, is given up or is cut off leaves the old account with its messages, and
// nothing of the backup's.
@(test)
testKeyBackupRestoreOfMessagesFails :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc85_restore_fails")
	defer messagesStateTestDeinit(&test)
	messagesStateTestExport(t, &test)
	defer fileWriteTestHook = nil
	// "stopped late": the job has written everything, and nobody has taken its result yet.
	for what in ([]string{"config.json", "closed", "stopped", "stopped late", "quit"}) {
		dir := keyBackupTestJoin(test.outside, fmt.tprintf("fresh %s", what))
		fresh := messagesStateTestFresh(dir)
		configPath := keyBackupTestJoin(dir, "config.json")
		config := keyBackupTestReadFile(configPath)
		messagesStateTestOpen(t, &fresh, test.path)
		form := &fresh.keyBackup
		if what == "config.json" {
			fileWriteTestHook = keyBackupTestConfigFails
		}
		messagesStateTestAccept(&fresh)
		testing.expect_value(t, form.phase, KeyBackupPhase.Staging)
		switch what {
		case "closed":
			State_closeSettings(&fresh)
		case "stopped late":
			messagesStateTestJobDone(&fresh)
			State_keyBackupStop(&fresh)
		case "stopped":
			State_keyBackupStop(&fresh)
		}
		expected := KeyBackupError.None
		switch what {
		case "config.json":
			expected = .ProfileWriteFailed
		case "stopped", "stopped late":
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

// Stop while a backup is opened holds as well, also after the last look the job took for it: nobody
// is asked to confirm what they stopped.
@(test)
testKeyBackupOpenStoppedLate :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc85_open_stopped")
	defer messagesStateTestDeinit(&test)
	messagesStateTestExport(t, &test)
	form := &test.bob.keyBackup
	State_keyBackupChoose(&test.bob, test.path)
	append(&form.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupOpen(&test.bob)
	messagesStateTestJobDone(&test.bob)
	State_keyBackupStop(&test.bob)
	messagesStateTestWait(&test.bob)
	testing.expect_value(t, form.importError, keyBackupErrorText(.Cancelled))
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
}

// The harness's commands: what an export and an import say of the messages, and the event when
// adding them is done.
@(test)
testHeadlessKeyBackupMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc85_headless_backup")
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
	testApplyConnectedAs(state, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)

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

// The file before this computer gets a new account (#468) is all that is left of the messages. So
// that page has no box to leave them out, and they are in the file whatever the last export did.
@(test)
testTheBackupBeforeANewAccountHasTheMessages :: proc(t: ^testing.T) {
	test: MessagesStateTest
	messagesStateTestInit(t, &test, "hc468_messages")
	defer messagesStateTestDeinit(&test)
	bob := &test.bob
	State_openDevices(bob)
	State_askNewAccount(bob)
	State_newAccountAskBackup(bob)
	usage := make([]MessageCacheUsage, 1)
	usage[0].bytes = 1_000
	for old in bob.messageCache.usage {
		delete(old.fingerprint)
	}
	delete(bob.messageCache.usage)
	bob.messageCache.usage = usage
	view: DevicesViewTest
	DevicesViewTest_init(&view)
	defer DevicesViewTest_destroy(&view)
	view.other = bob
	DevicesViewTest_settle(&view)
	testing.expect(t, DevicesViewTest_shows(&view, "Back up the old account"), "expected the page")
	hasBox := DevicesViewTest_shows(&view, "Include my messages")
	testing.expect(t, !hasBox, "expected no way to leave them out")
	bob.keyBackup.leaveOutMessages = true
	messagesStateTestExport(t, &test)

	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err := keyBackupReadFile(test.path, KEY_BACKUP_TEST_PASSPHRASE, &contents)
	testing.expect_value(t, err, KeyBackupError.None)
	err = keyBackupCheckMessages(&contents.messages, nil)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(t, contents.messages.summary.conversations, 1)
}
