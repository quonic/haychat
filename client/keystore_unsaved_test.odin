package client

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Key stores that could not be written (keystore_unsaved.odin, #460). On Windows the file is really
// open in another handle, elsewhere a hook says so (startTestHoldReplacing).

@(private = "file")
START_MS :: 1_000_000
@(private = "file")
CAROL :: 77 // As in start_files_test.odin

// The profile of start_files_test.odin whose key store is held, and Carol verified since: the save
// of that has failed. hasCache: the message cache's worker writes, on this thread.
@(private = "file")
startUnsaved :: proc(test: ^UnsavedTest, root: string, hasCache := false) {
	UnsavedTest_init(test, root, hasCache ? "cached" : "alice", hasCache)
	state := &test.state
	state.e2eeNowOverrideMS = START_MS
	startTestHoldReplacing(test.path)
	UnsavedTest_pin(test, verified = true)
	State_e2eeSaveStore(state, State_e2eeServer(state, state.config.servers[0].id))
	settle(state)
	assert(!fileIsVerified(test.path), "expected the save to fail")
}

@(private = "file")
settle :: proc(state: ^State) {
	State_waitForKeyStores(state)
	State_pollMessageCache(state)
}

// What the client does at every frame, ms after the last time.
@(private = "file")
tickAfter :: proc(state: ^State, ms: i64) {
	state.e2eeNowOverrideMS += ms
	State_e2eeTick(state)
	settle(state)
}

@(private = "file")
carolIsVerified :: proc(store: ^KeyStore) -> bool {
	pin, found := KeyStore_pin(store, CAROL)
	return found && pin.verified
}

@(private = "file")
fileIsVerified :: proc(path: string) -> bool {
	store := keyStoreLoad(strings.clone(path), keyBackupTestServerKey("home server"))
	defer KeyStore_deinit(&store)
	return carolIsVerified(&store)
}

// Nothing changes any more, and it is written all the same, after pauses that grow. The user hears
// of it once, and the line goes when it is over.
@(test)
testAFailedKeyStoreSaveIsTriedAgain :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_again")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		startUnsaved(&test, root, hasCache)
		defer UnsavedTest_deinit(&test)
		defer startTestReleaseReplacing()
		state := &test.state
		said := strings.has_prefix(state.chat_status_message, KEY_STORE_NOT_SAVED_TEXT)
		testing.expectf(t, said, "got %q", state.chat_status_message)
		State_clearChatStatus(state)

		pause := i64(KEY_STORE_RETRY_MIN_MS)
		for failures in 1 ..< 8 {
			testing.expect_value(t, state.unsavedKeyStores[0].failures, failures)
			tickAfter(state, pause - 1)
			testing.expect_value(t, state.unsavedKeyStores[0].failures, failures)
			tickAfter(state, 1)
			pause = min(2 * pause, KEY_STORE_RETRY_MAX_MS)
		}
		testing.expect_value(t, state.chat_status_message, "")
		startTestReleaseReplacing()
		tickAfter(state, pause - 1)
		testing.expect(t, !fileIsVerified(test.path), "expected no try before the pause is over")
		tickAfter(state, 1)
		testing.expect(t, fileIsVerified(test.path), "expected it written")
		testing.expect_value(t, len(state.unsavedKeyStores), 0)
		testing.expect_value(t, state.chat_status_message, "")

		// The next failure is a new one, and its line goes when it is over.
		startTestHoldReplacing(test.path)
		UnsavedTest_pin(&test, verified = false)
		State_e2eeSaveStore(state, State_e2eeServer(state, state.config.servers[0].id))
		settle(state)
		said = strings.has_prefix(state.chat_status_message, KEY_STORE_NOT_SAVED_TEXT)
		testing.expectf(t, said, "got %q", state.chat_status_message)
		startTestReleaseReplacing()
		tickAfter(state, KEY_STORE_RETRY_MIN_MS)
		testing.expect_value(t, state.chat_status_message, "")
		testing.expect(t, !fileIsVerified(test.path), "expected the newer one written")
	}
}

// A sign-in waits for the key store, also through a failed save.
@(test)
testASignInIsConfirmedByTheLaterTry :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_sign_in")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		startUnsaved(&test, root, hasCache)
		defer UnsavedTest_deinit(&test)
		defer startTestReleaseReplacing()
		state := &test.state
		e2ee := State_e2eeServer(state, state.config.servers[0].id)
		State_e2eeKeepSignInNumber(state, e2ee, 9)
		State_e2eeSaveStore(state, e2ee)
		settle(state)
		testing.expect_value(t, e2ee.signInToConfirm, 9)
		startTestReleaseReplacing()
		tickAfter(state, KEY_STORE_RETRY_MAX_MS)
		testing.expect_value(t, e2ee.signInToConfirm, 0)
	}
}

// Another name or address is another account on the server, and its contacts are read again: from
// what the file lacks, while it does.
@(test)
testAChangedServerKeepsWhatIsNotSaved :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_changed")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		startUnsaved(&test, root, hasCache)
		defer UnsavedTest_deinit(&test)
		defer startTestReleaseReplacing()
		state := &test.state
		server := &state.config.servers[0]
		serverID := server.id
		isVerified :: proc(test: ^UnsavedTest) -> bool {
			return carolIsVerified(UnsavedTest_store(test))
		}
		delete(server.display_name)
		server.display_name = strings.clone("Alice the second")
		State_reconfigureNetwork(state)
		gone := State_e2eeServerIndex(state^, serverID) < 0
		testing.expect(t, gone, "expected the store dropped")
		testing.expect(t, isVerified(&test), "expected Carol verified under another name")
		first := strings.clone(server.pinned_server_public_key, context.temp_allocator)
		firstPrint := strings.clone(server.pinned_server_fingerprint, context.temp_allocator)
		Server_setAddress(server, "chat.example.net", 12345)
		State_reconfigureNetwork(state)
		// What the handshake finds there.
		Server_setPins(server, first, firstPrint)
		testing.expect(t, isVerified(&test), "expected Carol verified at another address")

		// Never for another key of the server. Trusting the first one again finds it.
		other := keyBackupTestProfile(keyBackupTestJoin(test.dir, "other"), "Erin", "another")
		defer Config_deinit(&other)
		Server_setPins(
			server,
			other.servers[0].pinned_server_public_key,
			other.servers[0].pinned_server_fingerprint,
		)
		testing.expect_value(t, len(UnsavedTest_store(&test).pins), 0)
		Server_setPins(server, first, firstPrint)
		testing.expect(t, isVerified(&test), "expected Carol verified under the first key")

		startTestReleaseReplacing()
		tickAfter(state, KEY_STORE_RETRY_MAX_MS)
		testing.expect(t, fileIsVerified(test.path), "expected it written")
	}
}

// A server that is removed while its key store is not written, and added again. A backup that is
// made in between has it too.
@(test)
testARemovedServerKeepsWhatIsNotSaved :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_removed")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		for isReleased in ([]bool{false, true}) {
			test: UnsavedTest
			startUnsaved(&test, keyBackupTestJoin(root, ""), hasCache)
			defer configTestRemovePathIfExists(test.dir)
			defer UnsavedTest_deinit(&test)
			defer startTestReleaseReplacing()
			state := &test.state
			first := state.config.servers[0]
			key := strings.clone(first.pinned_server_public_key, context.temp_allocator)
			print := strings.clone(first.pinned_server_fingerprint, context.temp_allocator)
			State_settingsRemoveServer(state, first.id)
			testing.expect_value(t, len(state.config.servers), 1)

			contents: KeyBackupContents
			defer KeyBackupContents_deinit(&contents)
			_, problem := State_collectKeyBackup(state, &contents)
			testing.expect_value(t, problem, "")
			inBackup := len(contents.stores) == 1 && carolIsVerified(&contents.stores[0])
			testing.expect(t, inBackup, "expected Carol verified in the backup")

			if isReleased {
				startTestReleaseReplacing()
				tickAfter(state, KEY_STORE_RETRY_MAX_MS)
				testing.expect(t, fileIsVerified(test.path), "expected it written")
				testing.expect_value(t, len(state.unsavedKeyStores), 0)
			}
			added := Server {
				id         = 9,
				name       = strings.clone("Home"),
				short_name = strings.clone("Ho"),
				host       = strings.clone("chat.example.org"),
				port       = 12345,
			}
			Server_setPins(&added, key, print)
			inject_at(&state.config.servers, 0, added)
			State_reconfigureNetwork(state)
			store := UnsavedTest_store(&test)
			testing.expect(t, carolIsVerified(store), "expected Carol still verified")
		}
	}
}

// A restore over the same account reads the file of a removed server too, and waits for it as for
// those in the list.
@(test)
testARestoreNeedsTheUnsavedKeyStoreOfARemovedServer :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_restore")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		startUnsaved(&test, root, hasCache)
		defer UnsavedTest_deinit(&test)
		defer startTestReleaseReplacing()
		state := &test.state
		State_settingsRemoveServer(state, state.config.servers[0].id)
		err := State_applyKeyBackup(state, &test.contents)
		testing.expect_value(t, err, KeyBackupError.ProfileFileUnsaved)
		testing.expect_value(t, len(state.unsavedKeyStores), 1)
		startTestReleaseReplacing()
		err = State_applyKeyBackup(state, &test.contents)
		testing.expect_value(t, err, KeyBackupError.None)
		testing.expect_value(t, len(state.unsavedKeyStores), 0)
		store := UnsavedTest_store(&test)
		testing.expect(t, carolIsVerified(store), "expected Carol still verified")
	}
}

// One server under two addresses. What failed was the last write of their file until the other
// entry writes it, and then it does not come back.
@(test)
testANewerWriteTakesThePlaceOfAFailedOne :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_shared")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		startUnsaved(&test, root, hasCache)
		defer UnsavedTest_deinit(&test)
		defer startTestReleaseReplacing()
		state := &test.state
		other := State_e2eeServer(state, state.config.servers[1].id)
		other.store = keyStoreLoad(
			strings.clone(test.path),
			keyBackupTestServerKey("home server"),
		)
		startTestReleaseReplacing()
		other.store.signInNumber = 5
		State_e2eeSaveStore(state, other)
		settle(state)
		newer := keyBackupTestReadFile(test.path)
		tickAfter(state, KEY_STORE_RETRY_MAX_MS)
		same := slice.equal(keyBackupTestReadFile(test.path), newer)
		testing.expect(t, same, "expected the newer file left alone")
	}
}

// The window's thread writes a store itself, as a restore does. What failed before is older then,
// and the line that said so goes, also when the worker's word of it is heard only after that.
@(test)
testADirectWriteTakesThePlaceOfAFailedOne :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_direct")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		for isHeardLate in ([]bool{false, true}) {
			test: UnsavedTest
			startUnsaved(&test, root, hasCache)
			defer configTestRemovePathIfExists(test.dir)
			defer UnsavedTest_deinit(&test)
			defer startTestReleaseReplacing()
			state := &test.state
			e2ee := State_e2eeServer(state, state.config.servers[0].id)
			startTestReleaseReplacing()
			if isHeardLate {
				tickAfter(state, KEY_STORE_RETRY_MAX_MS)
				startTestHoldReplacing(test.path)
				e2ee.store.signInNumber = 4
				State_e2eeSaveStore(state, e2ee)
				State_waitForKeyStores(state)
				startTestReleaseReplacing()
			}
			testing.expect_value(t, len(state.unsavedKeyStores), 1)
			e2ee.store.signInNumber = 5
			ok, reason := State_writeKeyStoreNow(state, &e2ee.store, {.Flush})
			testing.expect(t, ok, reason)
			settle(state)
			testing.expect_value(t, state.chat_status_message, "")
			testing.expect_value(t, len(state.unsavedKeyStores), 0)
			newer := keyBackupTestReadFile(test.path)
			tickAfter(state, 2 * KEY_STORE_RETRY_MAX_MS)
			same := slice.equal(keyBackupTestReadFile(test.path), newer)
			testing.expect(t, same, "expected the newer file left alone")
		}
	}
}

// What is kept for a file counts only for the server key that it is of.
@(test)
testAnUnsavedKeyStoreIsOnlyForItsServerKey :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_server_key")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	test: UnsavedTest
	startUnsaved(&test, root)
	defer UnsavedTest_deinit(&test)
	defer startTestReleaseReplacing()
	own := keyBackupTestServerKey("home server")
	store, ok := State_loadKeyStore(&test.state, strings.clone(test.path), own)
	testing.expect(t, ok && carolIsVerified(&store), "expected what is kept")
	KeyStore_deinit(&store)
	// The file says that it is not of that key, and so nothing is written over it.
	other := keyBackupTestServerKey("another server")
	state := &test.state
	state.unsavedKeyStores[0].serverKey = other
	store, ok = State_loadKeyStore(state, strings.clone(test.path), own)
	testing.expect(t, ok && store.writable, "expected the file read")
	testing.expect(t, !carolIsVerified(&store), "expected nothing of what is kept")
	KeyStore_deinit(&store)
	state.unsavedKeyStores[0].serverKey = own
}

// A backup takes a server's store from memory, which can have more than what is kept.
@(test)
testABackupTakesTheStoreInMemoryFirst :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_backup")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	test: UnsavedTest
	startUnsaved(&test, root)
	defer UnsavedTest_deinit(&test)
	defer startTestReleaseReplacing()
	UnsavedTest_store(&test).signInNumber = 6
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	_, problem := State_collectKeyBackup(&test.state, &contents)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(contents.stores), 1)
	testing.expect_value(t, contents.stores[0].signInNumber, 6)
}

// The client ends. What can be written by then is, and a file that is still held stays as it is.
@(test)
testTheLastTryIsWhenTheClientEnds :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_end")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		for isReleased in ([]bool{false, true}) {
			test: UnsavedTest
			startUnsaved(&test, root, hasCache)
			defer configTestRemovePathIfExists(test.dir)
			defer UnsavedTest_deinit(&test)
			defer startTestReleaseReplacing()
			before := keyBackupTestReadFile(test.path)
			if isReleased {
				startTestReleaseReplacing()
			}
			State_deinit(&test.state)
			testing.expect_value(t, fileIsVerified(test.path), isReleased)
			if !isReleased {
				same := slice.equal(keyBackupTestReadFile(test.path), before)
				testing.expect(t, same, "expected the file as it was")
			}
			names := keyBackupTestNames(test.dir)
			for name in names {
				testing.expectf(t, !strings.has_suffix(name, ".tmp"), "got %v", names)
			}
		}
	}
}

@(private = "file", thread_local)
switching: struct {
	path:       string, // of the old account's key store
	isSwitched: bool,
	writes:     int, // that could have been done since
}

// Another account is restored over the profile: what the old one could not write is not written any
// more once the profile is the new one's, although the file could be.
@(test)
testARestoredAccountGetsNoOldKeyStore :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc460_restored")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{false, true}) {
		test: UnsavedTest
		startUnsaved(&test, root, hasCache)
		defer UnsavedTest_deinit(&test)
		startTestReleaseReplacing()
		state := &test.state
		erin := keyBackupTestJoin(root, hasCache ? "erin-cached" : "erin")
		config := keyBackupTestProfile(erin, "Erin", "home server")
		defer Config_deinit(&config)
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		keys := keyBackupTestJoin(erin, KEY_STORE_DIR_NAME)
		collected, _ := keyBackupTestCollect(&contents, config, nil, keys)
		assert(collected == .None, "expected Erin's backup")

		switching = {
			path = test.path,
		}
		defer switching = {}
		fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
			if step == .Rename && strings.has_suffix(path, "config.json") {
				switching.isSwitched = true
			}
			if step != .Create || path != switching.path {
				return false
			}
			switching.writes += int(switching.isSwitched)
			return !switching.isSwitched
		}
		defer fileWriteTestHook = nil
		testing.expect_value(t, State_applyKeyBackup(state, &contents), KeyBackupError.None)
		testing.expect_value(t, state.config.public_key, config.public_key)
		testing.expect(t, switching.isSwitched, "expected the config written")
		state.e2eeNowOverrideMS = START_MS
		tickAfter(state, 2 * KEY_STORE_RETRY_MAX_MS)
		State_deinit(state)
		testing.expect_value(t, switching.writes, 0)
	}
}
