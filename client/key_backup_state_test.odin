#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"

// Key backups in the running client (#84, key_backup_state.odin). The states here never start
// the network and never save config.json through saveConfig (persistConfig is off); an import
// writes only into the temporary profile its keyStoreDir names.

// A state running on the profile in dir, as init builds it but offline.
@(private = "file")
testState :: proc(config: Config, dir: string) -> State {
	state := State_initFromConfig(config)
	state.keyStoreDir = keyStoreDirForProfile(dir, config)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(&state, .Keys)
	return state
}

@(private = "file")
testType :: proc(buffer: ^[dynamic]u8, text: string) {
	ui.wipePassword(buffer)
	append(buffer, text)
}

// Polls like the UI loop until the running job's result was taken.
@(private = "file")
testFinishJob :: proc(t: ^testing.T, state: ^State, loc := #caller_location) {
	start := time.tick_now()
	for state.keyBackup.job != nil {
		State_pollKeyBackup(state)
		if time.tick_since(start) > 20 * time.Second {
			testing.fail_now(t, "expected the key backup job to finish", loc)
		}
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
testExportFrom :: proc(t: ^testing.T, state: ^State, path: string) {
	form := &state.keyBackup
	testType(&form.exportPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	testType(&form.exportRepeat, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupExportTo(state, path)
	testFinishJob(t, state)
	testing.expect_value(t, form.exportError, "")
	testing.expect_value(t, form.exportedPath, path)
}

@(private = "file")
testOpenIn :: proc(t: ^testing.T, state: ^State, path: string) {
	State_keyBackupChoose(state, path)
	testType(&state.keyBackup.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupOpen(state)
	testFinishJob(t, state)
}

// Ticks the box and goes on.
@(private = "file")
testConfirm :: proc(state: ^State) {
	keyBackupTestAnswer(state)
	State_keyBackupToggleAccepted(state)
	State_keyBackupConfirm(state)
}

@(private = "file")
testNoOpenedBackup :: proc(t: ^testing.T, form: ^KeyBackupForm, loc := #caller_location) {
	contents := &form.confirmation.contents
	testing.expect(
		t,
		contents.identityPrivateKey == {} && contents.servers == nil && contents.stores == nil,
		"expected no opened backup kept",
		loc = loc,
	)
}

// The allocator in data, and what is freed is overwritten: whoever still reads it notices.
@(private = "file")
testScribblingAllocator :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	loc := #caller_location,
) -> (
	[]u8,
	mem.Allocator_Error,
) {
	if mode == .Free && oldMemory != nil {
		mem.set(oldMemory, 0xdd, oldSize)
	}
	backing := (^mem.Allocator)(data)^
	return backing.procedure(backing.data, mode, size, alignment, oldMemory, oldSize, loc)
}

// Export in one client, restore on another one's first run: the same person, and Settings stays
// on Keys to say so.
@(test)
testKeyBackupRestoreOnFirstRun :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_first_run")
	defer configTestRemovePathIfExists(root)
	aliceDir, freshDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "fresh")
	aliceConfig := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&aliceConfig)
	alice := testState(aliceConfig, aliceDir)
	defer State_deinit(&alice)
	file := keyBackupTestJoin(root, "alice.hckeys")
	testExportFrom(t, &alice, file)
	testing.expect_value(t, len(alice.keyBackup.exportPassphrase), 0)
	testing.expect_value(t, len(alice.keyBackup.exportRepeat), 0)

	assert(os.make_directory(freshDir) == nil, "expected the fresh profile directory")
	freshConfig := testConfigWithServers({})
	defer Config_deinit(&freshConfig)
	delete(freshConfig.display_name)
	freshConfig.display_name = ""
	fresh := testState(freshConfig, freshDir)
	defer State_deinit(&fresh)
	testing.expect(t, State_needsFirstRunSetup(fresh.config), "expected a first run")
	testing.expect(t, State_keyBackupShown(&fresh), "expected the restore on screen")
	testOpenIn(t, &fresh, file)
	// Nothing is lost, but where HayChat will connect is shown first.
	confirmation := &fresh.keyBackup.confirmation
	testing.expect_value(t, fresh.keyBackup.phase, KeyBackupPhase.Confirming)
	testing.expect(t, confirmation.fresh && !confirmation.accepted, "expected a fresh profile")
	testing.expect_value(t, len(confirmation.contents.servers), 2)
	testing.expect_value(t, len(confirmation.losses), 0)
	testing.expect_value(t, len(fresh.serverTransports), 0)
	testing.expect(t, fresh.config.private_key != alice.config.private_key, "nothing yet")
	fresh.messageCacheDir = messageCacheDirForProfile(freshDir, freshConfig)
	backing := context.allocator
	{
		// The restore frees the old state, and with it the paths it goes on with.
		context.allocator = {testScribblingAllocator, &backing}
		testConfirm(&fresh)
	}
	testing.expect_value(t, fresh.messageCacheDir, keyBackupTestJoin(freshDir, "cache"))
	testing.expect_value(t, fresh.keyStoreDir, keyBackupTestJoin(freshDir, "keys"))

	testing.expect_value(t, fresh.keyBackup.importError, "")
	testing.expect_value(t, fresh.keyBackup.phase, KeyBackupPhase.Idle)
	testing.expect(t, fresh.keyBackup.restored, "expected the note about the restored keys")
	testing.expect(t, State_keyBackupShown(&fresh), "expected Settings to stay on Keys")
	testing.expect_value(t, fresh.config.public_key, alice.config.public_key)
	testing.expect(
		t,
		Config_isLocked(fresh.config) &&
		accountTestKey(fresh.config) == accountTestKey(alice.config),
		"expected the account key locked with the file's passphrase",
	)
	testing.expect_value(t, fresh.config.display_name, "Alice")
	testing.expect_value(t, len(fresh.serverTransports), 2)
	testing.expect_value(t, len(fresh.serverConnections), 2)
	testing.expect_value(t, fresh.selected_server_id, fresh.config.servers[0].id)
	e2ee, loaded := State_e2eeEnsureStore(&fresh, fresh.config.servers[0].id)
	if testing.expect(t, loaded && e2ee.store.writable, "expected the restored key store") {
		testing.expect_value(t, len(e2ee.store.pins), 1)
		testing.expect(
			t,
			KeyPin_isVerified(e2ee.store.pins[0]),
			"expected the contact still verified",
		)
	}
}

// A profile that has been in use: the backup opens, the confirmation names every account that
// goes, and nothing has changed until it is given.
@(test)
testKeyBackupSecondConfirmation :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_confirm")
	defer configTestRemovePathIfExists(root)
	aliceDir, bobDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "bob")
	aliceConfig := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&aliceConfig)
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(aliceConfig, aliceDir, file)
	bobConfig := keyBackupTestProfile(bobDir, "Bob", "work server")
	defer Config_deinit(&bobConfig)
	// A server Bob removed from the list; the account there is lost all the same.
	keys := keyBackupTestJoin(bobDir, KEY_STORE_DIR_NAME)
	removed := keyStorePath(
		keys,
		"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
	)
	defer delete(removed)
	assert(os.write_entire_file(removed, "{}") == nil, "expected the removed server's store")
	bob := testState(bobConfig, bobDir)
	defer State_deinit(&bob)
	before := keyBackupTestReadFile(keyBackupTestJoin(bobDir, "config.json"))

	testOpenIn(t, &bob, file)
	form := &bob.keyBackup
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect(t, !form.confirmation.sameAccount, "expected another account")
	// Not the server Bob never reached.
	if testing.expect_value(t, len(form.confirmation.losses), 1) {
		loss := form.confirmation.losses[0]
		testing.expect_value(t, loss.account, "Bob at home")
		testing.expect_value(t, loss.server, "Home")
		testing.expect_value(t, loss.address, "chat.example.org")
	}
	testing.expect_value(t, form.confirmation.unlistedServers, 1)
	testing.expect(t, !form.confirmation.messagesKept, "expected no messages on this device")

	State_keyBackupCancel(&bob)
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	testing.expect_value(t, form.importPath, file)
	testNoOpenedBackup(t, form)
	testing.expect_value(t, bob.config.private_key, bobConfig.private_key)
	testing.expect(
		t,
		slice.equal(keyBackupTestReadFile(keyBackupTestJoin(bobDir, "config.json")), before),
		"expected the profile untouched",
	)
	State_keyBackupConfirm(&bob)
	testing.expect_value(t, bob.config.private_key, bobConfig.private_key)

	// With messages kept on this device (#85), in a cache that is at work.
	keyBackupTestAddCache(bobDir, bobConfig, "Bob")
	storageKey: StorageKey = 7
	storageKeyData := storageKeyEncode(storageKey)
	storageKeyPath := keyBackupTestJoin(bobDir, STORAGE_KEY_FILE_NAME)
	assert(os.write_entire_file(storageKeyPath, storageKeyData[:]) == nil, "expected a key")
	bob.messageCacheDir = messageCacheDirForProfile(bobDir, bobConfig)
	State_messageCacheRequestUsage(&bob)

	testOpenIn(t, &bob, file)
	testing.expect(t, form.confirmation.messagesKept, "expected the messages named")
	State_keyBackupConfirm(&bob) // the box is not ticked
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect_value(t, bob.config.private_key, bobConfig.private_key)
	testConfirm(&bob)
	testing.expect_value(t, bob.keyBackup.importError, "")
	testing.expect(t, bob.keyBackup.restored, "expected the restore done")
	testing.expect_value(t, bob.config.public_key, aliceConfig.public_key)
	testing.expect_value(t, bob.messageCacheDir, keyBackupTestJoin(bobDir, "cache"))
	testing.expect_value(t, len(keyBackupTestNames(bob.messageCacheDir)), 0)
	testing.expect(
		t,
		slice.equal(keyBackupTestReadFile(storageKeyPath), storageKeyData[:]),
		"expected the storage key kept",
	)

	// The same account again: nothing is lost, but it is still asked, because contacts and
	// marks go back to the backup's.
	testOpenIn(t, &bob, file)
	testing.expect(t, !bob.keyBackup.confirmation.messagesKept, "expected no messages lost")
	testing.expect_value(t, bob.keyBackup.phase, KeyBackupPhase.Confirming)
	testing.expect(t, bob.keyBackup.confirmation.sameAccount, "expected the same account")
	testing.expect_value(t, len(bob.keyBackup.confirmation.losses), 0)
	testing.expect_value(t, bob.keyBackup.confirmation.unlistedServers, 0)
}

@(test)
testKeyBackupFormProblems :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_form")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	state := testState(config, dir)
	defer State_deinit(&state)
	form := &state.keyBackup
	path := keyBackupTestJoin(root, "alice.hckeys")

	testType(&form.exportPassphrase, "too short")
	testType(&form.exportRepeat, "too short")
	State_keyBackupExportTo(&state, path)
	testing.expect_value(t, form.exportError, keyBackupErrorText(.PassphraseTooShort))
	testType(&form.exportPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	testType(&form.exportRepeat, "a test passphrasf")
	State_keyBackupExportTo(&state, path)
	testing.expect_value(t, form.exportError, KEY_BACKUP_PASSPHRASES_DIFFER_MESSAGE)
	testType(&form.exportRepeat, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupExportTo(&state, keyBackupTestJoin(dir, "config.json"))
	testing.expect_value(t, form.exportError, keyBackupErrorText(.RefusedPath))
	testing.expect(t, form.job == nil && !os.exists(path), "expected nothing written")
	State_keyBackupExportTo(&state, keyBackupTestJoin(root, "missing", "alice.hckeys"))
	testFinishJob(t, &state)
	testing.expect_value(t, form.exportError, keyBackupErrorText(.WriteFailed))
	testing.expect_value(t, string(form.exportPassphrase[:]), KEY_BACKUP_TEST_PASSPHRASE)
	testExportFrom(t, &state, path)

	State_keyBackupOpen(&state)
	testing.expect_value(t, form.importError, "Choose the backup file first.")
	State_keyBackupChoose(&state, path)
	testType(&form.importPassphrase, "short")
	State_keyBackupOpen(&state)
	testing.expect_value(t, form.importError, keyBackupErrorText(.PassphraseTooShort))
	testType(&form.importPassphrase, "another passphrase")
	State_keyBackupOpen(&state)
	testing.expect_value(t, form.phase, KeyBackupPhase.Opening)
	// One job at a time.
	State_keyBackupExportTo(&state, path)
	testing.expect_value(t, form.phase, KeyBackupPhase.Opening)
	testFinishJob(t, &state)
	testing.expect_value(t, form.importError, keyBackupErrorText(.WrongPassphrase))
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
}

// Passphrases and an opened backup do not outlive the section on screen, and a result that
// arrives after it closed is dropped.
@(test)
testKeyBackupForgetsWhenHidden :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_hidden")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	state := testState(config, dir)
	defer State_deinit(&state)
	form := &state.keyBackup
	path := keyBackupTestJoin(root, "alice.hckeys")
	testExportFrom(t, &state, path)

	testType(&form.exportPassphrase, "half typed")
	testOpenIn(t, &state, path)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	State_selectSettingsTab(&state, .Voice)
	State_pollKeyBackup(&state)
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	testing.expect(
		t,
		form.exportPassphrase == nil && form.importPassphrase == nil && len(form.importPath) == 0,
		"expected the form empty",
	)
	testNoOpenedBackup(t, form)

	State_selectSettingsTab(&state, .Keys)
	State_keyBackupChoose(&state, path)
	testType(&form.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupOpen(&state)
	State_closeSettings(&state)
	testFinishJob(t, &state)
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	testNoOpenedBackup(t, form)
	testing.expect(t, !form.restored, "expected nothing restored")
	State_openSettings(&state, .Keys)
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)

	// Quitting while a job runs waits for it (no leak, no use after free).
	State_keyBackupChoose(&state, path)
	testType(&form.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupOpen(&state)
}

// An import that cannot be written leaves the client as it was: the old account, its key store,
// its servers due to connect again.
@(test)
testKeyBackupApplyFailure :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_apply_failure")
	defer configTestRemovePathIfExists(root)
	aliceDir, bobDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "bob")
	aliceConfig := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&aliceConfig)
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(aliceConfig, aliceDir, file)
	bobConfig := keyBackupTestProfile(bobDir, "Bob", "work server")
	defer Config_deinit(&bobConfig)
	bob := testState(bobConfig, bobDir)
	defer State_deinit(&bob)
	serverID := bob.config.servers[0].id
	e2ee, loaded := State_e2eeEnsureStore(&bob, serverID)
	assert(loaded, "expected Bob's key store")
	pin := testKeyPinText(&e2ee.store.pins[0])
	// #285: a key asked for and refused.
	append(&e2ee.users, E2EEUser{userID = e2ee.store.pins[0].userID, wanted = true})
	E2EERetry_failed(&e2ee.keyRetry, State_e2eeNowMS(&bob), 0)
	// As after signing in.
	bob.serverTransports[0].connection.status = .Established
	State_serverConnection(&bob, serverID).status = .Established
	State_serverConnection(&bob, serverID).userID = 7

	testOpenIn(t, &bob, file)
	fileWriteTestHook = keyBackupTestConfigFails
	defer fileWriteTestHook = nil
	testConfirm(&bob)
	fileWriteTestHook = nil
	testing.expect_value(t, bob.keyBackup.importError, keyBackupErrorText(.ProfileWriteFailed))
	testing.expect(t, !bob.keyBackup.restored, "expected no success note")
	testing.expect_value(t, bob.config.private_key, bobConfig.private_key)
	testing.expect_value(t, len(bob.config.servers), 2)
	e2ee, loaded = State_e2eeEnsureStore(&bob, serverID)
	testing.expect(t, loaded, "expected Bob's key store")
	testing.expect_value(t, testKeyPinText(&e2ee.store.pins[0]), pin)
	testing.expect(t, e2ee.users[0].wanted, "expected the key asked for again after the connect")
	// Disconnected first, and due at once.
	testing.expect_value(
		t,
		bob.serverTransports[0].connection.status,
		ClientConnectionStatus.Disconnected,
	)
	testing.expect_value(t, State_selfUserID(&bob, serverID), 0)

	// The way out of a problem is the same button again.
	testOpenIn(t, &bob, file)
	testConfirm(&bob)
	testing.expect_value(t, bob.config.public_key, aliceConfig.public_key)
}

// After an import nothing of the old account is left: not in a block given back to the heap,
// not in the state, and not on disk. What belongs to the process is still there.
@(test)
testKeyBackupApplyForgetsOldAccount :: proc(t: ^testing.T) {
	// From here, with the test's own allocator, although only the restore needs it.
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc84_forget")
	defer configTestRemovePathIfExists(root)
	aliceDir, bobDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "bob")
	aliceConfig := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&aliceConfig)
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(aliceConfig, aliceDir, file)
	bobConfig := keyBackupTestProfile(bobDir, "Bob", "work server")
	defer Config_deinit(&bobConfig)
	recorder := KeyBackupSecretRecorder {
		backing = context.allocator,
		secrets = make([dynamic]string),
		leaked  = make([dynamic]string),
	}
	defer KeyBackupSecretRecorder_deinit(&recorder)
	KeyBackupSecretRecorder_addConfig(&recorder, aliceConfig)
	KeyBackupSecretRecorder_addConfig(&recorder, bobConfig)
	chainKey := common.hashBytes(transmute([]u8)string("Bob's chain"))
	append(&recorder.secrets, common.encodeBytesToHex(chainKey[:]))
	append(&recorder.secrets, strings.clone(string(chainKey[:])))
	append(&recorder.secrets, strings.clone(KEY_BACKUP_TEST_PASSPHRASE))
	append(&recorder.secrets, strings.clone("Bob's half typed passphrase"))
	append(&recorder.secrets, strings.clone("Bob's waiting message"))

	context.allocator = KeyBackupSecretRecorder_allocator(&recorder)
	bob := testState(bobConfig, bobDir)
	defer State_deinit(&bob)
	serverID := bob.config.servers[0].id
	e2ee, loaded := State_e2eeEnsureStore(&bob, serverID)
	assert(loaded, "expected Bob's key store")
	State_serverConnection(&bob, serverID).status = .Established
	// #285: a key and a room's chain asked for and refused, and the messages that wait for them.
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	append(&e2ee.users, E2EEUser{userID = e2ee.store.pins[0].userID, wanted = true})
	E2EERetry_failed(&e2ee.keyRetry, bob.e2eeNowOverrideMS, 0)
	append(&bob.roomLogs, ServerRoomLogs{serverID = serverID})
	append(&bob.roomChains, ServerRoomChains{serverID = serverID})
	append(&bob.roomChains[0].rooms, RoomChainRoom{roomID = 1})
	room := &bob.roomChains[0].rooms[0]
	append(&room.queued, RoomChainQueued{content = strings.clone("Bob's waiting message")})
	E2EERetry_failed(&room.setupRetry, bob.e2eeNowOverrideMS, 0)
	conversation := testDirectCache(&bob, serverID, 9)
	append(
		&conversation.queued,
		DirectQueuedMessage{content = strings.clone("Bob's waiting message")},
	)
	append(&bob.server_room_caches, ServerRoomCache{serverID = serverID})
	append(&bob.serverRoles, ServerRoleCache{serverID = serverID})
	dialogs := State_fileDialogs(&bob)
	store := State_videoStore(&bob)
	cache: VideoTextureCache
	State_videoAddCache(&bob, &cache)
	wake :: proc(data: rawptr) {}
	bob.networkWake, bob.networkWakeData = wake, &recorder
	bob.windowFocused = true
	bob.recordRoomLogNotes = true
	bob.voice.muted = true

	testType(&bob.keyBackup.exportPassphrase, "Bob's half typed passphrase")
	testOpenIn(t, &bob, file)
	profile := keyBackupTestEnterProfile(bobDir)
	testConfirm(&bob)
	keyBackupTestLeaveProfile(bobDir, profile)
	testing.expect(t, bob.keyBackup.restored, "expected the restore done")
	testing.expect(t, recorder.frees > 50, "expected the recorder to see the frees")
	testing.expect_value(t, len(recorder.leaked), 0)
	testing.expect_value(t, len(bob.keyBackup.exportPassphrase), 0)

	// The retries and their queues went too, so the restored account asks for and sends nothing
	// of the old one's.
	testing.expect_value(t, len(bob.e2ee), 0)
	testing.expect_value(t, len(bob.roomLogs), 0)
	testing.expect_value(t, len(bob.roomChains), 0)
	testing.expect_value(t, len(bob.serverDirectCaches), 0)
	testing.expect_value(t, bob.e2eeNowOverrideMS, E2EE_RETRY_TEST_START_MS)
	testing.expect_value(t, len(bob.server_room_caches), 0)
	testing.expect_value(t, len(bob.serverRoles), 0)
	for connection in bob.serverConnections {
		testing.expect(t, connection.serverID > serverID, "expected no ID used twice")
		testing.expect_value(t, connection.status, ClientConnectionStatus.Connecting)
	}
	testing.expect(
		t,
		slice.equal(
			keyBackupTestNames(bobDir),
			[]string{ACCOUNT_FILE_NAME, "config.json", KEY_STORE_DIR_NAME},
		),
		"expected no old key stores left on disk",
	)
	testing.expect_value(t, len(keyBackupTestNames(bob.keyStoreDir)), 1)

	testing.expect(t, bob.fileDialogs == dialogs, "expected the dialogs' queue kept")
	testing.expect(t, State_videoStore(&bob) == store, "expected the frame store kept")
	testing.expect_value(t, len(bob.videoUI.caches), 1)
	testing.expect(t, bob.networkWake == wake, "expected the UI loop still woken")
	testing.expect(t, bob.networkWakeData == &recorder, "expected the wake's data kept")
	testing.expect(t, bob.windowFocused && bob.recordRoomLogNotes, "expected the flags kept")
	testing.expect(t, bob.voice.muted, "expected the microphone still muted")
}

// The file dialogs' answers, automation's picks and dropped files reach the section while it is
// on screen, and only then.
@(test)
testKeyBackupFileDialogs :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_dialogs")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	state := testState(config, dir)
	defer State_deinit(&state)
	form := &state.keyBackup
	dialogs := State_fileDialogs(&state)

	path := keyBackupTestJoin(root, "alice.hckeys")
	FileDialogQueue_setNextSavePath(dialogs, path)
	testType(&form.exportPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	testType(&form.exportRepeat, KEY_BACKUP_TEST_PASSPHRASE)
	State_requestKeyBackupExport(&state, nil)
	testing.expect_value(t, form.phase, KeyBackupPhase.Exporting)
	testFinishJob(t, &state)
	testing.expect_value(t, form.exportedPath, path)

	FileDialogQueue_pushPicked(dialogs, path)
	testing.expect(t, State_pollFileDialogs(&state), "expected the pick taken")
	testing.expect_value(t, form.importPath, path)
	State_dropFile(&state, "/another/file")
	testing.expect_value(t, form.importPath, "/another/file")

	State_closeSettings(&state)
	State_pollKeyBackup(&state)
	FileDialogQueue_pushPicked(dialogs, path)
	State_pollFileDialogs(&state)
	testing.expect_value(t, form.importPath, "")

	name := keyBackupSuggestedName(time.unix(1_798_070_400, 0))
	testing.expect_value(t, name, "haychat-keys-2026-12-24.hckeys")
}

// The harness's commands: what they answer, and that the passphrase is in none of it.
@(test)
testHeadlessKeyBackup :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc84_headless")
	defer configTestRemovePathIfExists(root)
	aliceDir, freshDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "fresh")
	aliceConfig := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&aliceConfig)
	// The import starts the network, which must find nobody and leave this machine alone.
	for &server, index in aliceConfig.servers {
		delete(server.host)
		server.host = strings.clone("127.0.0.1")
		server.port = i32(index + 1)
	}
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	run :: proc(harness: ^HeadlessHarness, builder: ^strings.Builder, line: string) -> string {
		strings.builder_reset(builder)
		headlessHandleLine(harness, line)
		return strings.to_string(builder^)
	}
	start :: proc(builder: ^strings.Builder, config: Config, dir: string) -> HeadlessHarness {
		harness := HeadlessHarness {
			out         = strings.to_writer(builder),
			commands    = HEADLESS_COMMANDS[:],
			keyStoreDir = keyBackupTestJoin(dir, KEY_STORE_DIR_NAME),
		}
		headlessInitState(&harness, config)
		harness.state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
		return harness
	}
	file := keyBackupTestJoin(root, "alice.hckeys")
	exportLine := fmt.tprintf("key-export %s %s", file, KEY_BACKUP_TEST_PASSPHRASE)
	importLine := fmt.tprintf("key-import %s %s", file, KEY_BACKUP_TEST_PASSPHRASE)

	// The account's first backup gives it its passphrase, and that changes the profile.
	profile := keyBackupTestEnterProfile(aliceDir)
	defer keyBackupTestLeaveProfile(aliceDir, profile)
	alice := start(&builder, aliceConfig, aliceDir)
	defer HeadlessHarness_deinit(&alice)
	out := run(&alice, &builder, exportLine)
	testing.expect(t, alice.state.config.lockedKey != {}, "expected the account's passphrase")
	testing.expectf(
		t,
		strings.contains(out, `"ok":true`) &&
		strings.contains(out, `"servers":2`) &&
		strings.contains(out, `"stores":1`) &&
		strings.contains(out, alice.state.config.public_key),
		"expected the export's result, got %s",
		out,
	)
	testing.expect(t, !strings.contains(out, KEY_BACKUP_TEST_PASSPHRASE), "expected no passphrase")
	ownConfig := keyBackupTestJoin(aliceDir, "config.json")
	for line in ([]string {
			fmt.tprintf("key-export %s", file),
			fmt.tprintf("key-export %s sesame", file),
			fmt.tprintf("key-export %s sesame open now", ownConfig),
			fmt.tprintf("key-import %s sesame open now", file),
			fmt.tprintf("key-import %s sesame open now", keyBackupTestJoin(root, "missing")),
		}) {
		out = run(&alice, &builder, line)
		testing.expectf(t, strings.contains(out, `"ok":false`), "expected a refusal, got %s", out)
		testing.expectf(t, !strings.contains(out, "sesame"), "expected no passphrase in %s", out)
	}

	assert(os.make_directory(freshDir) == nil, "expected the fresh profile directory")
	freshConfig := testConfigWithServers({})
	defer Config_deinit(&freshConfig)
	fresh := start(&builder, freshConfig, freshDir)
	defer HeadlessHarness_deinit(&fresh)
	fresh.pendingEvents[.Connected] = 1
	out = run(&fresh, &builder, importLine)
	testing.expectf(
		t,
		strings.contains(out, `"ok":true`),
		"expected the import's result, got %s",
		out,
	)
	testing.expect(t, !strings.contains(out, KEY_BACKUP_TEST_PASSPHRASE), "expected no passphrase")
	testing.expect_value(t, fresh.state.config.public_key, alice.state.config.public_key)
	testing.expect(t, fresh.state.networkWorker != nil, "expected the network started")
	testing.expect(t, fresh.state.recordRoomLogNotes, "expected the harness's notes kept")
	testing.expect_value(t, fresh.state.voice.engineTemplate.sink.kind, VoiceSinkKind.Null)
	testing.expect_value(t, fresh.pendingEvents[.Connected], 0)
}
