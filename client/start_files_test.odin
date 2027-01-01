package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// What a start does with a file that another program has open (start_files.odin, #449). On Windows
// it is really open in another handle, elsewhere a hook says so (startTestHold).

@(private = "file")
CAROL :: 77

// The key store of the profile's server, with Carol in it, whose number was compared. Returns what
// the server says of her: the same key, and another one.
@(private = "file")
pinCarol :: proc(test: ^PassphraseTest) -> (known, other: common.UserKeyBundle) {
	e2ee, ok := State_e2eeEnsureStore(&test.state, test.serverID)
	assert(ok, "expected the key store")
	carol := testDeviceAccount(CAROL)
	known = testBundleOf(carol, carol.first, e2ee.store.serverPublicKey, 1_600)
	keyBackupTestPin(&e2ee.store, carol, {known}, verified = true)
	saved, reason := KeyStore_save(&e2ee.store)
	assert(saved, reason)
	intruder := testDeviceAccount(CAROL)
	other = testBundleOf(intruder, intruder.first, e2ee.store.serverPublicKey, 1_700)
	return
}

@(private = "file")
keyStorePathOf :: proc(test: ^PassphraseTest) -> string {
	path := keyStorePath(
		test.state.keyStoreDir,
		test.state.config.servers[0].pinned_server_fingerprint,
	)
	defer delete(path)
	return strings.clone(path, context.temp_allocator)
}

@(private = "file")
receiveKey :: proc(test: ^PassphraseTest, bundle: common.UserKeyBundle) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = test.serverID,
	}
	append(&event.userKeys, bundle)
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The key store is taken after HayChat started and before it is read. Without it the key that the
// server names for Carol would be pinned as a new contact's, and nobody would hear that it is not
// the one that was compared. So there is no sign-in until the store can be read.
@(test)
testAHeldKeyStoreIsNoFirstContact :: proc(t: ^testing.T) {
	dmTestBegin(t)
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc449_first_contact")
	defer PassphraseTest_deinit(&test)
	_, other := pinCarol(&test)
	path := keyStorePathOf(&test)
	before := keyBackupTestReadFile(path)
	PassphraseTest_stop(&test)
	PassphraseTest_start(&test, test.dir)
	state := &test.state
	transport := &state.serverTransports[0]
	delete(transport.keyStoreDir)
	transport.keyStoreDir = strings.clone(state.keyStoreDir)

	startTestHold(path)
	defer startTestRelease()
	startWaitBegin(START_WAIT_MAX)
	testApplyConnectedAs(state, test.serverID, 1, false)
	receiveKey(&test, other)
	e2ee := State_e2eeServer(state, test.serverID)
	testing.expect(t, e2ee.storeInUse && !e2ee.store.loaded, "expected no key store")
	testing.expect(t, transport.awaitsKeyStore, "expected the sign-in put off")
	info := State_e2eePeerKeyInfo(state, test.serverID, CAROL)
	testing.expectf(
		t,
		!info.hasPin && !info.canEncrypt,
		"expected nothing known of her and nothing sealed, got %v",
		info.state,
	)

	// Every attempt to connect ends before anything is sent.
	for _ in 0 ..< 2 {
		transport.connection.status = .Disconnected
		ClientServerTransport_requestConnect(transport, {})
		event, _ := ClientServerTransport_serviceRuntime(transport)
		testing.expect_value(t, event.kind, ClientTransportRuntimeEventKind.ConnectFailed)
		testing.expect_value(t, event.message, KEY_STORE_IN_USE_MESSAGE)
		testing.expect(t, event.retryable, "expected another attempt later")
		ClientTransportRuntimeEvent_deinit(&event)
		testing.expect(t, transport.enetHost == nil, "expected no connection")
		testing.expect(t, transport.awaitsKeyStore, "expected it still waited for")
	}

	startTestRelease()
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected it unchanged")
	testApplyConnectedAs(state, test.serverID, 1, false)
	receiveKey(&test, other)
	testing.expect(t, !State_e2eeServer(state, test.serverID).storeInUse, "expected it read")
	info = State_e2eePeerKeyInfo(state, test.serverID, CAROL)
	testing.expect_value(t, info.state, E2EEKeyState.KeyChanged)
	testing.expect(t, info.verified, "expected the mark still there")
}

// config.json, account.dat and the key store: a start waits for each of them. If one stays open it
// ends, says which, and everything is as it was.
@(test)
testAStartNeedsWhatAnotherProgramHas :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc449_start")
	defer PassphraseTest_deinit(&test)
	pinCarol(&test)
	PassphraseTest_lock(&test)
	keys := keyStorePathOf(&test)
	PassphraseTest_stop(&test)
	files := [?]string {
		keyBackupTestJoin(test.dir, "config.json"),
		keyBackupTestJoin(test.dir, ACCOUNT_FILE_NAME),
		keys,
	}
	defer startTestRelease()
	for path in files {
		startTestHold(path, shortly = true)
		PassphraseTest_start(&test, test.dir)
		startTestRelease()
		testing.expect(t, Config_isLocked(test.state.config), "expected the locked key read")
		_, ok := State_e2eeEnsureStore(&test.state, test.serverID)
		info := State_e2eePeerKeyInfo(&test.state, test.serverID, CAROL)
		testing.expectf(t, ok && info.verified, "%s: expected the contacts", path)
		PassphraseTest_stop(&test)
	}

	before: [len(files)][]u8
	for path, index in files {
		before[index] = keyBackupTestReadFile(path)
	}
	// Without the lock: Windows sometimes refuses to delete it just after it was let go.
	namesOf :: proc(dir: string) -> []string {
		return slice.filter(keyBackupTestNames(dir), proc(name: string) -> bool {
			return name != PROFILE_LOCK_FILE_NAME
		}, context.temp_allocator)
	}
	names := namesOf(test.dir)
	for path in files {
		env := keyBackupTestEnterProfile(test.dir)
		startTestHold(path)
		start := time.tick_now()
		config, err := loadConfig()
		took := time.tick_since(start)
		startTestRelease()
		keyBackupTestLeaveProfile(test.dir, env)
		defer Config_deinit(&config)
		defer ConfigError_deinit(&err)
		_, name := os.split_path(path)
		testing.expect_value(t, err.kind, ConfigErrorKind.FileInUse)
		testing.expect_value(t, ConfigError_failure(err), "FileInUse")
		testing.expectf(t, strings.contains(err.path, name), "%s: got %s", name, err.path)
		text := ConfigError_text(err)
		testing.expectf(t, strings.contains(text, "another program has the file"), "got %s", text)
		testing.expectf(t, strings.contains(text, err.path), "expected the file named in %s", text)
		testing.expectf(
			t,
			took >= START_WAIT_MAX && took < 3 * START_WAIT_MAX,
			"%s: expected it to wait, got %v",
			name,
			took,
		)
		testing.expect(t, len(config.servers) == 0, "expected no part of the config")
	}
	for path, index in files {
		same := slice.equal(keyBackupTestReadFile(path), before[index])
		testing.expectf(t, same, "expected %s as it was", path)
	}
	after := namesOf(test.dir)
	testing.expectf(t, slice.equal(after, names), "expected %v, got %v", names, after)
}

@(private = "file", thread_local)
asked: int

// One limit for all files together, and no wait for a file that is not in use.
@(test)
testAStartWaitsOnceForAll :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_wait")
	defer configTestRemovePathIfExists(root)
	defer deleteReadTestHook = nil
	paths := [?]string {
		keyBackupTestJoin(root, "first"),
		keyBackupTestJoin(root, "second"),
		keyBackupTestJoin(root, "missing"),
	}
	for path in paths[:2] {
		assert(os.write_entire_file(path, "content") == nil, "expected a file")
	}
	read :: proc(path: string, waits := true) -> StartFileState {
		data, state, _ := startFileRead(path, context.temp_allocator, waits)
		assert((state == .Read) == (len(data) > 0), "expected the content or nothing")
		return state
	}

	asked = 0
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		asked += 1
		// The first one for a second, the other for good.
		return strings.has_suffix(path, "first") && asked > 20 ? .None : .InUse, true
	}
	startWaitBegin()
	testing.expect_value(t, read(paths[0]), StartFileState.Read)
	testing.expect_value(t, asked, 21)
	testing.expect_value(t, read(paths[1]), StartFileState.InUse)
	testing.expect_value(t, asked, 21 + 41) // two seconds more
	testing.expect(t, startFileIsInUse(paths[1]), "expected it in use")
	testing.expect_value(t, asked, 63)
	startWaitBegin()
	testing.expect_value(t, read(paths[1], waits = false), StartFileState.InUse)
	testing.expect_value(t, asked, 64)

	asked = 0
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		asked += 1
		return strings.has_suffix(path, "missing") ? .None : .NotAllowed, false
	}
	testing.expect_value(t, read(paths[0]), StartFileState.Failed)
	testing.expect_value(t, asked, 1)
	testing.expect_value(t, read(paths[2]), StartFileState.Missing)
	testing.expect_value(t, asked, 2)
	testing.expect(t, !startFileIsInUse(paths[0]), "expected it not in use")
	testing.expect_value(t, asked, 3)
}

// Only where no file is may a new key store be written.
@(test)
testOnlyAMissingKeyStoreIsANewOne :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_new_store")
	defer configTestRemovePathIfExists(root)
	defer deleteReadTestHook = nil
	load :: proc(path: string) -> (writable: bool) {
		store, ok := keyStoreLoad(strings.clone(path), keyBackupTestServerKey("home server"))
		defer KeyStore_deinit(&store)
		assert(ok && store.loaded, "expected a store")
		return store.writable
	}
	path := keyBackupTestJoin(root, "store")
	testing.expect(t, load(path), "expected a new one")
	assert(os.make_directory(path) == nil, "expected a directory")
	testing.expect(t, !load(path), "expected a directory not taken for none")
	when ODIN_OS != .Windows {
		link := keyBackupTestJoin(root, "link")
		assert(os.symlink(keyBackupTestJoin(root, "gone"), link) == nil, "expected a link")
		testing.expect(t, !load(link), "expected a link to nowhere not taken for none")
	}
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		return .NotAllowed, false
	}
	testing.expect(t, !load(path), "expected one that may not be read not taken for none")
}

// account.dat could not be read at the start, and an older locked key of the account comes from
// another computer. The key in the file is newer and stays, whether it can be read by then or not.
@(test)
testAnOlderLockedKeyReplacesNoneThatWasNotRead :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc449_older_key")
	defer PassphraseTest_deinit(&test)
	older := accountTestLock(test.state.config, deviceNow() - 1_000)
	PassphraseTest_lock(&test)
	newer := test.state.config.lockedKey
	path := keyBackupTestJoin(test.dir, ACCOUNT_FILE_NAME)
	before := keyBackupTestReadFile(path)
	PassphraseTest_stop(&test)

	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		return strings.has_suffix(path, ACCOUNT_FILE_NAME) ? .NotAllowed : .None, false
	}
	defer deleteReadTestHook = nil
	PassphraseTest_start(&test, test.dir)
	deleteReadTestHook = nil
	state := &test.state
	testing.expect(t, state.config.lockedKey == {}, "expected the start without it")

	startTestHold(path)
	defer startTestRelease()
	taken := State_takeLockedKey(state, older, isFromElsewhere = true)
	startTestRelease()
	testing.expect_value(t, taken, LockedKeyTaken.NotSaved)
	testing.expect(t, state.config.lockedKey == {}, "expected nothing taken that is not kept")
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected the file kept")

	taken = State_takeLockedKey(state, older, isFromElsewhere = true)
	testing.expect_value(t, taken, LockedKeyTaken.NotNew)
	testing.expect(t, state.config.lockedKey == newer, "expected the newer one")
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected the file kept")
}

// What the account's computers told each other is not begun anew because the file cannot be read.
// Nothing is told or taken in meanwhile, and nothing of it is lost.
@(test)
testOwnMessagesWaitForTheirFile :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(OWN_TEST_BOB))
	OwnTestNet_run(&net, 120_000)
	path := configTestJoinPath({desktop.dir, OWN_MESSAGES_FILE_NAME})
	OwnTestComputer_disconnect(&net, desktop, .A)
	State_ownMessagesClose(&desktop.state)
	before := keyBackupTestReadFile(path)

	startTestHold(path)
	defer startTestRelease()
	startWaitBegin(START_WAIT_MAX)
	sent := net.sentBy["desktop"]
	OwnTestComputer_connect(&net, desktop, .A)
	carol := ownTestContact(CAROL)
	OwnTestComputer_meet(&net, laptop, .A, carol)
	OwnTestNet_run(&net, 60_000)
	testing.expect(t, net.sentBy["desktop"] == sent, "expected it to tell nothing")
	testing.expect(t, OwnTestNet_waiting(&net, desktop) > 0, "expected the server to keep it")
	item := common.OwnItem {
		kind    = .LockedAccountKey,
		content = transmute([]u8)string("not a real one"),
	}
	queued := State_queueOwnItem(&desktop.state, item, nil, {laptop.device.key}, once = true)
	testing.expect(t, !queued, "expected the caller told that it is not stored")
	startTestRelease()
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected it unchanged")

	OwnTestNet_run(&net, 60_000)
	testing.expect_value(t, OwnTestNet_waiting(&net, desktop), 0)
	pin := OwnTestComputer_pin(&net, desktop, .A, CAROL)
	testing.expect(t, pin != nil, "expected what the laptop told meanwhile")
	own, ok := State_ownMessages(&desktop.state)
	testing.expect(t, ok && len(own.devices) > 0, "expected what the file had")
}

// A storage.key that cannot be read now is not replaced: it opens the messages on this computer.
@(test)
testAHeldStorageKeyIsNotReplaced :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_storage_key")
	defer configTestRemovePathIfExists(root)
	start :: proc(root: string) -> ^MessageCacheWorker {
		return MessageCacheWorker_start(keyBackupTestJoin(root, "cache"), nil, nil)
	}
	stop :: proc(worker: ^MessageCacheWorker) {
		MessageCacheWorker_finish(worker)
		MessageCacheWorker_free(worker)
	}
	worker := start(root)
	first, made := MessageCacheWorker_storageKey(worker, make = true)
	stop(worker)
	path := keyBackupTestJoin(root, STORAGE_KEY_FILE_NAME)
	assert(made && os.exists(path), "expected a storage key")
	before := keyBackupTestReadFile(path)

	startTestHold(path)
	defer startTestRelease()
	startWaitBegin(START_WAIT_MAX)
	worker = start(root)
	_, ok := MessageCacheWorker_storageKey(worker, make = true)
	stop(worker)
	startTestRelease()
	testing.expect(t, !ok, "expected no key")
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected it unchanged")
	worker = start(root)
	again, found := MessageCacheWorker_storageKey(worker, make = true)
	stop(worker)
	testing.expect(t, found && again == first, fmt.tprint("expected the same key,", found))
}

// haychat.lock, which a start takes first. Without it a second client could start as well, and each
// would write its own key store over the other's. So a start waits for it and then ends, but one
// that another HayChat has locked is no reason to wait.
@(test)
testAStartNeedsTheLockFile :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc449_lock")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	assert(os.make_directory(dir) == nil, "expected the profile directory")
	path := profileLockPath(dir, context.temp_allocator)
	assert(os.write_entire_file(path, "") == nil, "expected the lock file")
	env := keyBackupTestEnterProfile(dir, locked = false)
	defer keyBackupTestLeaveProfile(dir, env)
	defer startTestRelease()

	startTestHold(path)
	start := time.tick_now()
	testing.expect_value(t, profileLockTakeForProcess(), ProfileLockResult.InUse)
	took := time.tick_since(start)
	startTestRelease()
	testing.expectf(
		t,
		took >= START_WAIT_MAX && took < 3 * START_WAIT_MAX,
		"expected it to wait, got %v",
		took,
	)
	testing.expect(t, !profileLockHeldByProcess(), "expected no lock")
	testing.expect_value(t, len(keyBackupTestNames(dir)), 1)
	err := profileLockInUseError()
	defer ConfigError_deinit(&err)
	testing.expect_value(t, ConfigError_failure(err), "FileInUse")
	text := ConfigError_text(err)
	testing.expectf(t, strings.contains(text, PROFILE_LOCK_FILE_NAME), "got %s", text)

	// Another HayChat has it: a second open of the file stands in for it.
	other, result, _ := profileLockAcquire(dir)
	testing.expect_value(t, result, ProfileLockResult.Acquired)
	testing.expect_value(
		t,
		profileLockTakeForProcess(reportHeld = false),
		ProfileLockResult.AlreadyRunning,
	)
	testing.expect_value(t, startWaitUsed(), 0)
	profileLockRelease(&other)

	startTestHold(path, shortly = true)
	testing.expect_value(t, profileLockTakeForProcess(), ProfileLockResult.Acquired)
	startTestRelease()
}

// The lock, a deletion's mark and the settings share the one limit.
@(test)
testTheLimitBeginsWithTheLock :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc449_one_limit")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	Config_deinit(&config)
	defer deleteReadTestHook = nil
	for last in ([]string{PROFILE_DELETE_MARK_NAME, "config.json"}) {
		env := keyBackupTestEnterProfile(dir, locked = false)
		defer keyBackupTestLeaveProfile(dir, env)
		mark := keyBackupTestJoin(dir, PROFILE_DELETE_MARK_NAME)
		if last == PROFILE_DELETE_MARK_NAME {
			assert(os.write_entire_file(mark, "held") == nil, "expected a mark")
		}
		defer os.remove(mark)
		asked = 0
		deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
			// The lock for a second.
			if !strings.has_suffix(path, PROFILE_LOCK_FILE_NAME) {
				return .None, false
			}
			asked += 1
			return asked > 20 ? .None : .InUse, true
		}
		testing.expect_value(t, profileLockTakeForProcess(), ProfileLockResult.Acquired)
		testing.expect_value(t, asked, 21)
		asked = 0
		if last == "config.json" {
			deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
				if !strings.has_suffix(path, "config.json") {
					return .None, false
				}
				asked += 1
				return .InUse, true
			}
		} else {
			deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
				if !strings.has_suffix(path, PROFILE_DELETE_MARK_NAME) {
					return .None, false
				}
				asked += 1
				return .InUse, true
			}
		}
		loaded, err := loadConfig()
		deleteReadTestHook = nil
		defer Config_deinit(&loaded)
		defer ConfigError_deinit(&err)
		expected := last == "config.json" ? ConfigErrorKind.FileInUse : .DeletionInUse
		testing.expect_value(t, err.kind, expected)
		testing.expectf(t, asked == 41, "%s: expected two seconds more, asked %d times", last, asked)
	}
}

// A restore over the same account goes on from what this computer's own key store learned since the
// backup. While another program has that open it changes nothing, and works when it is tried again.
@(test)
testARestoreNeedsTheOwnKeyStore :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_restore")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	collected, _ := keyBackupTestCollect(&contents, config, nil, keys)
	assert(collected == .None && len(contents.stores) == 1, "expected a backup")
	contents.createdAt = KEY_BACKUP_TEST_MADE_AT
	lost := common.LostDevice {
		deviceKey = testDevice().key,
		since     = 1,
	}
	append(&contents.stores[0].lostDevices, lost)

	serverKey := keyBackupTestServerKey("home server")
	storePath := keyStorePath(keys, config.servers[0].pinned_server_fingerprint)
	store := keyStoreLoad(storePath, serverKey)
	path := strings.clone(store.path, context.temp_allocator)
	carol := testDeviceAccount(CAROL)
	bundle := testBundleOf(carol, carol.first, serverKey, 1_600)
	keyBackupTestPin(&store, carol, {bundle}, verified = true, firstSeen = KEY_BACKUP_TEST_AFTER)
	saved, reason := KeyStore_save(&store)
	assert(saved, reason)
	KeyStore_deinit(&store)
	before, names := keyBackupTestReadFile(path), keyBackupTestNames(dir)
	configPath := keyBackupTestJoin(dir, "config.json")
	configBefore := keyBackupTestReadFile(configPath)

	startTestHold(path)
	defer startTestRelease()
	start := time.tick_now()
	inUse := keyBackupNeedsFileInUse(&contents, config, dir)
	next, err := keyBackupInstall(&contents, config, dir, true)
	took := time.tick_since(start)
	startTestRelease()
	testing.expect(t, inUse, "expected it noticed before the sessions end")
	testing.expect_value(t, err, KeyBackupError.ProfileFileInUse)
	testing.expectf(t, took < 2 * time.Second, "expected a moment, got %v", took)
	testing.expect(t, len(next.servers) == 0, "expected no config")
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected the store kept")
	same := slice.equal(keyBackupTestReadFile(configPath), configBefore)
	testing.expect(t, same, "expected the config kept")
	after := keyBackupTestNames(dir)
	testing.expectf(t, slice.equal(after, names), "expected %v, got %v", names, after)
	testing.expect_value(t, len(contents.stores[0].lostDevices), 1)

	testing.expect(t, !keyBackupNeedsFileInUse(&contents, config, dir), "expected it free")
	next, err = keyBackupInstall(&contents, config, dir, true)
	defer Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	restored := keyStoreLoad(
		keyStorePath(keys, config.servers[0].pinned_server_fingerprint),
		serverKey,
	)
	defer KeyStore_deinit(&restored)
	pin, found := KeyStore_pin(&restored, CAROL)
	testing.expect(t, found && pin.verified, "expected what was learned since the backup")
}

// The same from the page, where the sessions go on. Another account's restore needs nothing of it.
@(test)
testARestoreThatHasToWaitLeavesTheClient :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_restore_page")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	collected, _ := keyBackupTestCollect(&contents, config, nil, keys)
	assert(collected == .None, "expected a backup")
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	state.persistConfig = false
	delete(state.keyStoreDir)
	state.keyStoreDir = strings.clone(keys)
	keyBackupTestRemoved(&state)
	path := keyStorePath(keys, config.servers[0].pinned_server_fingerprint)
	defer delete(path)
	state.serverTransports[0].connection.status = .Established

	startTestHold(path)
	defer startTestRelease()
	err := State_applyKeyBackup(&state, &contents)
	testing.expect_value(t, err, KeyBackupError.ProfileFileInUse)
	testing.expect_value(
		t,
		state.serverTransports[0].connection.status,
		ClientConnectionStatus.Established,
	)
	bob := keyBackupTestProfile(keyBackupTestJoin(root, "bob"), "Bob", "home server")
	defer Config_deinit(&bob)
	testing.expect(t, !keyBackupNeedsFileInUse(&contents, bob, dir), "expected no need of it")
}
