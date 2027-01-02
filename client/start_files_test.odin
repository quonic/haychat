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

// What keeps a file from being read: another program, or a folder in its place.
@(private = "file")
Obstacle :: enum {
	Held,
	Folder,
}

@(private = "file")
obstruct :: proc(path: string, obstacle: Obstacle) {
	switch obstacle {
	case .Held:
		startTestHold(path)
	case .Folder:
		aside := strings.concatenate({path, ".aside"}, context.temp_allocator)
		assert(os.rename(path, aside) == nil, "expected the file aside")
		assert(os.make_directory(path) == nil, "expected a folder")
	}
}

@(private = "file")
clearAgain :: proc(path: string, obstacle: Obstacle) {
	switch obstacle {
	case .Held:
		startTestRelease()
	case .Folder:
		aside := strings.concatenate({path, ".aside"}, context.temp_allocator)
		assert(os.remove(path) == nil, "expected the folder gone")
		assert(os.rename(aside, path) == nil, "expected the file back")
	}
}

@(test)
testAHeldKeyStoreIsNoFirstContact :: proc(t: ^testing.T) {
	expectNoFirstContact(t, "hc449_first_contact", .Held)
}

@(test)
testAnUnreadKeyStoreIsNoFirstContact :: proc(t: ^testing.T) {
	expectNoFirstContact(t, "hc449_first_unread", .Folder)
}

// The key store cannot be read any more after HayChat started. Without it the key that the server
// names for Carol would be pinned as a new contact's, and nobody would hear that it is not the one
// that was compared. So there is no sign-in until the store can be read.
@(private = "file")
expectNoFirstContact :: proc(t: ^testing.T, name: string, obstacle: Obstacle) {
	dmTestBegin(t)
	test: PassphraseTest
	PassphraseTest_init(t, &test, name)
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

	obstruct(path, obstacle)
	defer startTestRelease()
	startWaitBegin(START_WAIT_MAX)
	e2ee := State_e2eeServer(state, test.serverID)
	connection := State_serverConnection(state, test.serverID)
	// A session that comes about all the same ends before anything is asked for in it, and the next
	// attempt is further away each time.
	for ends in 1 ..= 4 {
		testApplyConnectedAs(state, test.serverID, 1, false)
		testing.expect_value(t, connection.status, ClientConnectionStatus.Disconnected)
		testing.expect_value(t, connection.detail, KEY_STORE_UNREAD_MESSAGE)
		testing.expect(t, connection.retryable, "expected another attempt")
		testing.expect_value(t, transport.connection.failedAttempts, ends)
		delay := time.tick_diff(time.tick_now(), connection.retryAt)
		least := reconnectDelay(ends, 1) - time.Second / 2
		testing.expectf(t, delay > least, "%d: expected it later, got %v", ends, delay)
	}
	testing.expect_value(t, state.chat_status_message, "")
	testing.expect(t, !e2ee.heldKeysDue && !e2ee.published, "expected nothing begun")
	receiveKey(&test, other)
	testing.expect(t, e2ee.storeUnread && !e2ee.store.loaded, "expected no key store")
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
		testing.expect_value(t, event.message, KEY_STORE_UNREAD_MESSAGE)
		testing.expect(t, event.retryable, "expected another attempt later")
		ClientTransportRuntimeEvent_deinit(&event)
		testing.expect(t, transport.enetHost == nil, "expected no connection")
		testing.expect(t, transport.awaitsKeyStore, "expected it still waited for")
	}

	clearAgain(path, obstacle)
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected it unchanged")
	testApplyConnectedAs(state, test.serverID, 1, false)
	receiveKey(&test, other)
	testing.expect(t, !e2ee.storeUnread && e2ee.storeUnreadEnds == 0, "expected it read")
	info = State_e2eePeerKeyInfo(state, test.serverID, CAROL)
	testing.expect_value(t, info.state, E2EEKeyState.KeyChanged)
	testing.expect(t, info.verified, "expected the mark still there")
}

// What the window's thread could not read at the start, the network thread looks at first.
@(test)
testTheNetworkBeginsWithTheKeyStore :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc449_network")
	defer PassphraseTest_deinit(&test)
	pinCarol(&test)
	path := keyStorePathOf(&test)
	PassphraseTest_stop(&test)
	PassphraseTest_start(&test, test.dir)
	state := &test.state
	// Nobody answers there, and no name is looked up.
	transport := &state.serverTransports[0]
	delete(transport.serverHost)
	transport.serverHost = strings.clone("127.0.0.1")
	transport.serverPort = 1
	obstruct(path, .Folder)
	State_startNetwork(state)
	defer State_stopNetwork(state)
	event, failed := liveTestWaitForEvent(state, .ConnectFailed, 20 * time.Second)
	defer ClientTransportRuntimeEvent_deinit(&event)
	testing.expect(t, failed, "expected no connection")
	testing.expect_value(t, event.message, KEY_STORE_UNREAD_MESSAGE)
	clearAgain(path, .Folder)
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

// The same when one of them cannot be read for another reason. There is nothing to wait for, and
// the start says what it is. A file that was read and is damaged is no reason to stay away.
@(test)
testAStartNeedsWhatItCannotRead :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc449_unread")
	defer PassphraseTest_deinit(&test)
	pinCarol(&test)
	PassphraseTest_lock(&test)
	files := [?]string {
		keyBackupTestJoin(test.dir, "config.json"),
		keyBackupTestJoin(test.dir, ACCOUNT_FILE_NAME),
		keyStorePathOf(&test),
	}
	PassphraseTest_stop(&test)
	expectNoStart :: proc(t: ^testing.T, test: ^PassphraseTest, path, why: string) {
		names := keyBackupTestNames(test.dir)
		env := keyBackupTestEnterProfile(test.dir)
		start := time.tick_now()
		config, err := loadConfig()
		took := time.tick_since(start)
		keyBackupTestLeaveProfile(test.dir, env)
		defer Config_deinit(&config)
		defer ConfigError_deinit(&err)
		_, name := os.split_path(path)
		isConfig := name == "config.json"
		kind := isConfig ? ConfigErrorKind.ReadFailed : .FileUnread
		testing.expect_value(t, err.kind, kind)
		failure := isConfig ? "ConfigUnreadable" : "FileUnreadable"
		testing.expect_value(t, ConfigError_failure(err), failure)
		text := ConfigError_text(err)
		says := strings.contains(text, name) && strings.contains(text, why)
		testing.expectf(t, says, "%s: expected %q in %s", name, why, text)
		testing.expectf(t, took < time.Second, "%s: expected no wait, got %v", name, took)
		testing.expect(t, len(config.servers) == 0, "expected no part of the config")
		after := keyBackupTestNames(test.dir)
		testing.expectf(t, slice.equal(after, names), "expected %v, got %v", names, after)
	}
	@(thread_local)
	denied: string
	defer deleteReadTestHook = nil
	for path in files {
		before := keyBackupTestReadFile(path)
		denied = path[strings.last_index_any(path, "/\\") + 1:]
		deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
			return strings.has_suffix(path, denied) ? .NotAllowed : .None, false
		}
		expectNoStart(t, &test, path, "permission denied")
		deleteReadTestHook = nil

		obstruct(path, .Folder)
		expectNoStart(t, &test, path, "it is a folder")
		when ODIN_OS != .Windows {
			assert(os.remove(path) == nil, "expected the folder gone")
			gone := keyBackupTestJoin(test.root, "gone")
			assert(os.symlink(gone, path) == nil, "expected a link")
			expectNoStart(t, &test, path, "it is a link to a file that is not there")
		}
		clearAgain(path, .Folder)
		testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected it kept")
	}
	for path in files[1:] {
		assert(os.write_entire_file(path, "damaged") == nil, "expected it damaged")
	}
	PassphraseTest_start(&test, test.dir)
	e2ee, ok := State_e2eeEnsureStore(&test.state, test.serverID)
	testing.expect(t, ok && !e2ee.store.writable, "expected a key store that is left alone")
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
	look, _ := startFileLook(paths[1])
	testing.expect_value(t, look, StartFileState.InUse)
	testing.expect_value(t, asked, 63)
	startWaitBegin()
	testing.expect_value(t, read(paths[1], waits = false), StartFileState.InUse)
	testing.expect_value(t, asked, 64)

	// One that may not be read is waited for where that can pass (deleteReadProblem).
	@(thread_local)
	passes: bool
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		asked += 1
		return strings.has_suffix(path, "missing") ? .None : .NotAllowed, passes
	}
	for again in ([]bool{false, true}) {
		asked, passes = 0, again
		startWaitBegin(START_WAIT_MAX - time.Second)
		cause: os.Error
		look, cause = startFileLook(paths[0])
		testing.expect_value(t, look, StartFileState.Failed)
		testing.expect_value(t, cause, os.Error(.Permission_Denied))
		testing.expect_value(t, asked, again ? 21 : 1)
	}
	asked = 0
	startWaitBegin()
	testing.expect_value(t, read(paths[2]), StartFileState.Missing)
	testing.expect_value(t, asked, 1)
}

// Only where no file is may a new key store be written.
@(test)
testOnlyAMissingKeyStoreIsANewOne :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_new_store")
	defer configTestRemovePathIfExists(root)
	defer deleteReadTestHook = nil
	Loaded :: enum {
		None,
		ReadOnly,
		Writable,
	}
	load :: proc(path: string) -> Loaded {
		store, ok := keyStoreLoad(strings.clone(path), keyBackupTestServerKey("home server"))
		defer KeyStore_deinit(&store)
		assert(ok == store.loaded, "expected a store only when it says so")
		return !ok ? .None : store.writable ? .Writable : .ReadOnly
	}
	path := keyBackupTestJoin(root, "store")
	testing.expect_value(t, load(path), Loaded.Writable)
	assert(os.make_directory(path) == nil, "expected a directory")
	testing.expect_value(t, load(path), Loaded.None)
	when ODIN_OS != .Windows {
		link := keyBackupTestJoin(root, "link")
		assert(os.symlink(keyBackupTestJoin(root, "gone"), link) == nil, "expected a link")
		testing.expect_value(t, load(link), Loaded.None)
	}
	damaged := keyBackupTestJoin(root, "damaged")
	assert(os.write_entire_file(damaged, "no store") == nil, "expected a file")
	testing.expect_value(t, load(damaged), Loaded.ReadOnly)
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		return .NotAllowed, false
	}
	testing.expect_value(t, load(damaged), Loaded.None)
}

// account.dat was damaged at the start and is whole again, and an older locked key of the account
// comes from another computer. The key in the file is newer and stays, whether it can be read by
// then or not.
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

	assert(os.write_entire_file(path, "damaged") == nil, "expected it damaged")
	PassphraseTest_start(&test, test.dir)
	state := &test.state
	testing.expect(t, state.config.lockedKey == {}, "expected the start without it")
	assert(os.write_entire_file(path, before) == nil, "expected it whole")

	// It cannot be read when it is looked at, and a moment later it can.
	@(thread_local)
	problems: DeleteReadProblem
	defer deleteReadTestHook = nil
	for problem in ([]DeleteReadProblem{.InUse, .NotAllowed}) {
		asked, problems = 0, problem
		deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
			if !strings.has_suffix(path, ACCOUNT_FILE_NAME) {
				return .None, false
			}
			asked += 1
			return asked == 1 ? problems : .None, true
		}
		taken := State_takeLockedKey(state, older, isFromElsewhere = true)
		deleteReadTestHook = nil
		testing.expect_value(t, taken, LockedKeyTaken.NotSaved)
		testing.expect(t, state.config.lockedKey == {}, "expected nothing taken")
		same := slice.equal(keyBackupTestReadFile(path), before)
		testing.expect(t, same, "expected the file kept")
	}

	taken := State_takeLockedKey(state, older, isFromElsewhere = true)
	testing.expect_value(t, taken, LockedKeyTaken.NotNew)
	testing.expect(t, state.config.lockedKey == newer, "expected the newer one")
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected the file kept")
}

// account.dat was read at the start, and cannot be read when a newer locked key comes. It may be
// fine, so it stays where it is and nothing takes its place. The newer one is taken when it comes
// again.
@(test)
testANewLockedKeyMovesNoFileAwayThatCannotBeRead :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc449_newer_key")
	defer PassphraseTest_deinit(&test)
	PassphraseTest_lock(&test)
	state := &test.state
	older := state.config.lockedKey
	newer := accountTestLock(state.config, deviceNow() + 1_000, "another passphrase")
	path := keyBackupTestJoin(test.dir, ACCOUNT_FILE_NAME)
	before := keyBackupTestReadFile(path)
	names := len(keyBackupTestNames(test.dir))

	@(thread_local)
	problems: DeleteReadProblem
	defer deleteReadTestHook = nil
	for problem in ([]DeleteReadProblem{.InUse, .NotAllowed}) {
		problems = problem
		deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
			return strings.has_suffix(path, ACCOUNT_FILE_NAME) ? problems : .None, true
		}
		taken := State_takeLockedKey(state, newer, isFromElsewhere = true)
		deleteReadTestHook = nil
		testing.expect_value(t, taken, LockedKeyTaken.NotSaved)
		testing.expect(t, state.config.lockedKey == older, "expected the older one still here")
		same := slice.equal(keyBackupTestReadFile(path), before)
		testing.expect(t, same, "expected the file as it was")
		testing.expect_value(t, len(keyBackupTestNames(test.dir)), names)
	}

	taken := State_takeLockedKey(state, newer, isFromElsewhere = true)
	testing.expect_value(t, taken, LockedKeyTaken.Taken)
	testing.expect(t, accountFileIsCurrent(test.dir, state.config), "expected the newer one there")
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
	startWaitBegin()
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
	// It is tried again by itself, so the window does not stand still for it.
	testing.expect_value(t, startWaitUsed(), 0)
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
	err := profileLockError(.InUse)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, ConfigError_failure(err), "FileInUse")
	text := ConfigError_text(err)
	testing.expectf(t, strings.contains(text, PROFILE_LOCK_FILE_NAME), "got %s", text)

	// As Windows says it when HayChat may not open it, for good and for a moment.
	asked = 0
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		asked += 1
		return .NotAllowed, true
	}
	testing.expect_value(t, profileLockTakeForProcess(), ProfileLockResult.NotAllowed)
	testing.expect_value(t, asked, 61)
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		asked += 1
		return asked > 20 ? .None : .NotAllowed, true
	}
	asked = 0
	testing.expect_value(t, profileLockTakeForProcess(), ProfileLockResult.Acquired)
	profileLockReleaseForProcess()
	deleteReadTestHook = nil
	denied := profileLockError(.NotAllowed)
	defer ConfigError_deinit(&denied)
	testing.expect_value(t, ConfigError_failure(denied), "FileUnreadable")
	text = ConfigError_text(denied)
	says :=
		strings.contains(text, PROFILE_LOCK_FILE_NAME) &&
		strings.contains(text, "permission denied")
	testing.expectf(t, says, "got %s", text)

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

// What was waited for a mark of a deletion that is not there after all counts for the start too.
@(test)
testTheLimitGoesOnAfterTheMark :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc449_mark_gone")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	Config_deinit(&config)
	env := keyBackupTestEnterProfile(dir)
	defer keyBackupTestLeaveProfile(dir, env)
	mark := keyBackupTestJoin(dir, PROFILE_DELETE_MARK_NAME)
	assert(os.write_entire_file(mark, "held") == nil, "expected a mark")
	@(thread_local)
	marks: int
	@(thread_local)
	markPath: string
	asked, marks, markPath = 0, 0, mark
	deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
		switch {
		case strings.has_suffix(path, PROFILE_DELETE_MARK_NAME):
			marks += 1
			if marks == 20 {
				os.remove(markPath)
			}
			return marks > 20 ? .None : .InUse, true
		case strings.has_suffix(path, "config.json"):
			asked += 1
			return .InUse, true
		}
		return .None, false
	}
	defer deleteReadTestHook = nil
	startWaitBegin()
	loaded, err := loadConfig()
	defer Config_deinit(&loaded)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.FileInUse)
	testing.expectf(t, asked == 41, "expected two seconds more, asked %d times", asked)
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
	checked := keyBackupCheckOwnFiles(&contents, config, dir)
	next, err := keyBackupInstall(&contents, config, dir, true)
	took := time.tick_since(start)
	startTestRelease()
	testing.expect_value(t, checked, KeyBackupError.ProfileFileInUse) // before the sessions end
	testing.expect_value(t, err, KeyBackupError.ProfileFileInUse)
	testing.expectf(t, took < 2 * time.Second, "expected a moment, got %v", took)
	testing.expect(t, len(next.servers) == 0, "expected no config")
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected the store kept")
	same := slice.equal(keyBackupTestReadFile(configPath), configBefore)
	testing.expect(t, same, "expected the config kept")
	after := keyBackupTestNames(dir)
	testing.expectf(t, slice.equal(after, names), "expected %v, got %v", names, after)
	testing.expect_value(t, len(contents.stores[0].lostDevices), 1)

	// Nobody has it open, and it cannot be read all the same. Nor can it when account.dat can't.
	obstruct(path, .Folder)
	checked = keyBackupCheckOwnFiles(&contents, config, dir)
	next, err = keyBackupInstall(&contents, config, dir, true)
	clearAgain(path, .Folder)
	testing.expect_value(t, checked, KeyBackupError.ProfileFileUnread)
	testing.expect_value(t, err, KeyBackupError.ProfileFileUnread)
	account := keyBackupTestJoin(dir, ACCOUNT_FILE_NAME)
	assert(os.write_entire_file(account, "damaged") == nil, "expected an account.dat")
	startTestHold(account)
	checked = keyBackupCheckOwnFiles(&contents, config, dir)
	startTestRelease()
	testing.expect_value(t, checked, KeyBackupError.ProfileFileInUse)
	obstruct(account, .Folder)
	checked = keyBackupCheckOwnFiles(&contents, config, dir)
	clearAgain(account, .Folder)
	testing.expect_value(t, checked, KeyBackupError.ProfileFileUnread)
	same = slice.equal(keyBackupTestReadFile(configPath), configBefore)
	testing.expect(t, same, "expected the config kept")

	// Damaged files are no reason to stay with the old profile.
	checked = keyBackupCheckOwnFiles(&contents, config, dir)
	testing.expect_value(t, checked, KeyBackupError.None)
	assert(os.write_entire_file(path, "damaged") == nil, "expected a damaged store")
	checked = keyBackupCheckOwnFiles(&contents, config, dir)
	testing.expect_value(t, checked, KeyBackupError.None)
	assert(os.write_entire_file(path, before) == nil, "expected it whole")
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
	testing.expect_value(t, keyBackupCheckOwnFiles(&contents, bob, dir), KeyBackupError.None)
	startTestRelease()

	// What was typed and answered stays for the next try.
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(config, dir, file)
	State_openSettings(&state, .Keys)
	form := &state.keyBackup
	form.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_keyBackupChoose(&state, file)
	append(&form.importPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	State_keyBackupOpen(&state)
	start := time.tick_now()
	for form.job != nil && time.tick_since(start) < 20 * time.Second {
		State_pollKeyBackup(&state)
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	keyBackupTestAnswer(&state)
	State_keyBackupToggleAccepted(&state)
	startTestHold(path)
	State_keyBackupConfirm(&state)
	startTestRelease()
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect_value(t, form.importError, keyBackupErrorText(.ProfileFileInUse))
	testing.expect(t, keyBackupIsAnswered(form.confirmation), "expected the answers kept")
	State_keyBackupConfirm(&state)
	testing.expect_value(t, form.importError, "")
	testing.expect(t, form.restored, "expected it restored")
}

// A profile in root whose key store has Carol, its backup from before that, and the client that
// runs on it. Another computer has removed this one, so the backup can go over it.
@(private = "file")
UnsavedTest :: struct {
	dir:      string,
	path:     string, // of the key store
	config:   Config,
	state:    State,
	contents: KeyBackupContents,
}

@(private = "file")
UnsavedTest_init :: proc(test: ^UnsavedTest, root, name: string, hasCache := false) {
	test.dir = keyBackupTestJoin(root, name)
	test.config = keyBackupTestProfile(test.dir, "Alice", "home server")
	keys := keyBackupTestJoin(test.dir, KEY_STORE_DIR_NAME)
	collected, _ := keyBackupTestCollect(&test.contents, test.config, nil, keys)
	assert(collected == .None, "expected a backup")
	test.contents.createdAt = KEY_BACKUP_TEST_MADE_AT
	test.state = State_initFromConfig(test.config)
	state := &test.state
	state.persistConfig = false
	delete(state.keyStoreDir)
	state.keyStoreDir = strings.clone(keys)
	if hasCache {
		delete(state.messageCacheDir)
		state.messageCacheDir = strings.clone(keyBackupTestJoin(test.dir, MESSAGE_CACHE_DIR_NAME))
		state.messageCache.unthreaded = true // The hold is this thread's.
	}
	keyBackupTestRemoved(state)
	state.serverTransports[0].connection.status = .Established
	test.path = UnsavedTest_store(test).path
	UnsavedTest_pin(test, verified = false)
	State_e2eeSaveStore(state, State_e2eeServer(state, state.config.servers[0].id))
	State_waitForKeyStores(state)
	test.path = strings.clone(test.path, context.temp_allocator)
}

@(private = "file")
UnsavedTest_deinit :: proc(test: ^UnsavedTest) {
	State_deinit(&test.state)
	KeyBackupContents_deinit(&test.contents)
	Config_deinit(&test.config)
}

@(private = "file")
UnsavedTest_store :: proc(test: ^UnsavedTest) -> ^KeyStore {
	e2ee, ok := State_e2eeEnsureStore(&test.state, test.state.config.servers[0].id)
	assert(ok && e2ee.store.writable, "expected the key store")
	return &e2ee.store
}

@(private = "file")
UnsavedTest_pin :: proc(test: ^UnsavedTest, verified: bool) -> ^KeyPin {
	store := UnsavedTest_store(test)
	carol := testDeviceAccount(CAROL)
	bundle := testBundleOf(carol, carol.first, store.serverPublicKey, 1_600)
	return keyBackupTestPin(store, carol, {bundle}, nil, verified, KEY_BACKUP_TEST_AFTER)
}

// Carol as the profile's file has her.
@(private = "file")
UnsavedTest_isVerifiedOnDisk :: proc(test: ^UnsavedTest) -> bool {
	serverKey := keyBackupTestServerKey("home server")
	directory := keyStoreDirForProfile(test.dir, test.state.config)
	defer delete(directory)
	fingerprint := test.state.config.servers[0].pinned_server_fingerprint
	store := keyStoreLoad(keyStorePath(directory, fingerprint), serverKey)
	defer KeyStore_deinit(&store)
	pin, found := KeyStore_pin(&store, CAROL)
	return found && pin.verified
}

// Another program has the key store open, lets others read it and keeps it from being replaced
// (#452). So the client's last save failed, and the file looks as if nothing was wrong. A restore
// over the same account must not go on from it.
@(test)
testARestoreNeedsWhatTheLastSaveFailedToWrite :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc452_unsaved")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		UnsavedTest_init(&test, root, hasCache ? "cached" : "alice", hasCache)
		defer UnsavedTest_deinit(&test)
		state := &test.state
		startTestHoldReplacing(test.path)
		defer startTestReleaseReplacing()
		UnsavedTest_pin(&test, verified = true)
		State_e2eeSaveStore(state, State_e2eeServer(state, state.config.servers[0].id))
		State_waitForKeyStores(state)
		before, names := keyBackupTestReadFile(test.path), keyBackupTestNames(test.dir)
		configPath := keyBackupTestJoin(test.dir, "config.json")
		configBefore := keyBackupTestReadFile(configPath)
		look, _ := startFileLook(test.path)
		testing.expect_value(t, look, StartFileState.Read)
		testing.expect(t, !UnsavedTest_isVerifiedOnDisk(&test), "expected the save to fail")

		err := State_applyKeyBackup(state, &test.contents)
		testing.expect_value(t, err, KeyBackupError.ProfileFileUnsaved)
		testing.expect_value(
			t,
			state.serverTransports[0].connection.status,
			ClientConnectionStatus.Established,
		)
		same := slice.equal(keyBackupTestReadFile(test.path), before)
		testing.expect(t, same, "expected the store kept")
		same = slice.equal(keyBackupTestReadFile(configPath), configBefore)
		testing.expect(t, same, "expected the config kept")
		after := keyBackupTestNames(test.dir)
		testing.expectf(t, slice.equal(after, names), "expected %v, got %v", names, after)

		// From the page, where what was typed and answered stays.
		form := &state.keyBackup
		State_openSettings(state, .Keys)
		form.phase = .Confirming
		form.confirmation.contents, test.contents = test.contents, {}
		form.confirmation.accepted = true
		State_keyBackupConfirm(state)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
		testing.expect_value(t, form.importError, keyBackupErrorText(.ProfileFileUnsaved))
		testing.expect(t, keyBackupIsAnswered(form.confirmation), "expected the answers kept")
		startTestReleaseReplacing()
		State_keyBackupConfirm(state)
		testing.expect_value(t, form.importError, "")
		testing.expect(t, form.restored, "expected it restored")
		testing.expect(t, UnsavedTest_isVerifiedOnDisk(&test), "expected Carol still verified")
	}
}

// The end of the sessions changes the key store once more, and only that cannot be written.
@(test)
testARestoreNeedsWhatTheEndOfTheSessionsSaves :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc452_sessions")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	test: UnsavedTest
	UnsavedTest_init(&test, root, "alice")
	defer UnsavedTest_deinit(&test)
	state := &test.state
	pin, _ := KeyStore_pin(UnsavedTest_store(&test), CAROL)
	pin.isCurrent = true
	heardAt := pin.heardAt + 1_000
	state.serverTransports[0].heardAt = heardAt
	startTestHoldReplacing(test.path)
	defer startTestReleaseReplacing()
	publicKey := strings.clone(state.config.public_key, context.temp_allocator)
	names := keyBackupTestNames(test.dir)
	err := State_applyKeyBackup(state, &test.contents)
	testing.expect_value(t, err, KeyBackupError.ProfileFileUnsaved)
	testing.expect_value(t, state.config.public_key, publicKey)
	testing.expect_value(t, len(state.config.restored_key_stores), 0)
	after := keyBackupTestNames(test.dir)
	testing.expectf(t, slice.equal(after, names), "expected %v, got %v", names, after)
	pin, _ = KeyStore_pin(UnsavedTest_store(&test), CAROL)
	testing.expect_value(t, pin.heardAt, heardAt)

	startTestReleaseReplacing()
	err = State_applyKeyBackup(state, &test.contents)
	testing.expect_value(t, err, KeyBackupError.None)
	pin, _ = KeyStore_pin(UnsavedTest_store(&test), CAROL)
	testing.expect_value(t, pin.heardAt, heardAt)
}

// The same program, but the file lacks nothing: there is no reason to stop.
@(test)
testARestoreGoesOnFromAHeldFileThatLacksNothing :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc452_held")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	test: UnsavedTest
	UnsavedTest_init(&test, root, "alice")
	defer UnsavedTest_deinit(&test)
	state := &test.state
	UnsavedTest_pin(&test, verified = true)
	State_e2eeSaveStore(state, State_e2eeServer(state, state.config.servers[0].id))
	startTestHoldReplacing(test.path)
	defer startTestReleaseReplacing()
	err := State_applyKeyBackup(state, &test.contents)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect(t, UnsavedTest_isVerifiedOnDisk(&test), "expected Carol still verified")
}

// One server under two addresses: both stores have the one file, and it counts as it is. The other
// one does not take its place because of a restore.
@(test)
testTwoStoresOfOneFileAreLeftAsTheyAre :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc452_shared")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	test: UnsavedTest
	UnsavedTest_init(&test, root, "alice")
	defer UnsavedTest_deinit(&test)
	state := &test.state
	other := State_e2eeServer(state, state.config.servers[1].id)
	other.store = keyStoreLoad(
		strings.clone(test.path),
		keyBackupTestServerKey("home server"),
	)
	UnsavedTest_pin(&test, verified = true)
	State_e2eeSaveStore(state, State_e2eeServer(state, state.config.servers[0].id))
	err := State_applyKeyBackup(state, &test.contents)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect(t, UnsavedTest_isVerifiedOnDisk(&test), "expected the last save kept")
}

// The same when the one that wrote last has changed once more and could not write that: neither
// store is what the file says, and the other one, which knows less, still does not take its place.
@(test)
testAStoreThatKnowsLessDoesNotReplaceASharedFile :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc452_shared_changed")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	test: UnsavedTest
	UnsavedTest_init(&test, root, "alice")
	defer UnsavedTest_deinit(&test)
	state := &test.state
	other := State_e2eeServer(state, state.config.servers[1].id)
	serverKey := keyBackupTestServerKey("home server")
	other.store = keyStoreLoad(strings.clone(test.path), serverKey)
	pin, _ := KeyStore_pin(&other.store, CAROL)
	pin.verified = true
	State_e2eeSaveStore(state, other)
	assert(UnsavedTest_isVerifiedOnDisk(&test), "expected it written")
	startTestHoldReplacing(test.path)
	defer startTestReleaseReplacing()
	pin.heardAt += 1_000
	State_e2eeSaveStore(state, other)
	startTestReleaseReplacing()
	for store in ([]KeyStore{UnsavedTest_store(&test)^, other.store}) {
		testing.expect(t, !KeyStore_isOnDisk(store), "expected the file to differ")
	}

	err := State_applyKeyBackup(state, &test.contents)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect(t, UnsavedTest_isVerifiedOnDisk(&test), "expected Carol still verified")
}
