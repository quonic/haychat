#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Key backups to and from profile directories (#84, key_backup_profile.odin). Every profile
// here is a temporary directory; nothing reads or writes the user's own.

KEY_BACKUP_TEST_PARAMETERS :: KeyBackupParameters {
	memoryKiB   = 16,
	passes      = 1,
	parallelism = 1,
}

KEY_BACKUP_TEST_PASSPHRASE :: "a test passphrase"

// A profile directory with a saved config: Alice on two servers, one pinned with a key store of
// one verified contact. The caller frees config.
keyBackupTestProfile :: proc(dir, name, serverKeySeed: string) -> (config: Config) {
	assert(os.make_directory(dir) == nil, "expected the profile directory")
	serverHash := common.hashBytes(transmute([]u8)serverKeySeed)
	serverKey := cast(common.IdentityPublicKeyBytes)serverHash
	config = testConfigWithServers(
		{
			Server {
				id = 3,
				name = "Home",
				short_name = "Ho",
				host = "chat.example.org",
				port = 12345,
			},
			Server {
				id = 4,
				name = "Never joined",
				short_name = "NJ",
				host = "192.0.2.7",
				port = 4000,
			},
		},
	)
	delete(config.display_name)
	config.display_name = strings.clone(name)
	config.voice_input_device = strings.clone(fmt.tprintf("%s's microphone", name))
	keyHex := common.identityPublicKeyToHex(serverKey)
	defer delete(keyHex)
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverKey))
	defer delete(fingerprint)
	Server_setPins(&config.servers[0], keyHex, fingerprint)
	delete(config.servers[0].display_name)
	config.servers[0].display_name = strings.clone(fmt.tprintf("%s at home", name))
	ensureDeviceID(&config)
	ensureEncryptionKey(&config)
	path := keyBackupTestJoin(dir, "config.json")
	assert(writeConfigFile(path, config), "expected the config saved")

	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	assert(os.make_directory(keys) == nil, "expected the key store directory")
	store := KeyStore {
		loaded          = true,
		writable        = true,
		serverPublicKey = serverKey,
		path            = keyStorePath(keys, fingerprint),
	}
	defer KeyStore_deinit(&store)
	contact := common.hashBytes(transmute([]u8)fmt.tprintf("%s's contact", name))
	KeyStore_setPin(
		&store,
		KeyPin {
			userID = 2,
			identityPublicKey = cast(common.IdentityPublicKeyBytes)contact,
			encryptionPublicKey = cast(common.EncryptionPublicKeyBytes)contact,
			createdAt = 1,
			verified = true,
		},
	)
	KeyStore_setRoomHead(&store, 5, {version = 3, hash = contact})
	chain := common.hashBytes(transmute([]u8)fmt.tprintf("%s's chain", name))
	KeyStore_addRoomChain(
		&store,
		KeyStoreRoomChain {
			roomID = 5,
			epoch = 3,
			senderUserID = 2,
			chainKey = cast(common.ChainKey)chain,
		},
	)
	saved, reason := KeyStore_save(&store)
	assert(saved, reason)
	return
}

keyBackupTestJoin :: proc(parts: ..string) -> string {
	return configTestJoinPath(parts)
}

// The names in dir, sorted, temp-allocated.
keyBackupTestNames :: proc(dir: string) -> []string {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	assert(err == nil, fmt.tprintf("expected to list %s", dir))
	names := make([]string, len(entries), context.temp_allocator)
	for entry, index in entries {
		names[index] = entry.name
	}
	slice.sort(names)
	return names
}

keyBackupTestReadFile :: proc(path: string) -> []u8 {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(err == nil, fmt.tprintf("expected to read %s", path))
	return data
}

// The profile's backup file, made from the disk alone.
keyBackupTestExport :: proc(config: Config, dir: string, path: string) {
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err, _ := keyBackupCollect(&contents, config, nil, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
	assert(err == .None, fmt.tprintf("expected the profile collected, got %v", err))
	err = keyBackupWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		path,
	)
	assert(err == .None, fmt.tprintf("expected the backup written, got %v", err))
}

// The contact pinned in dir's only key store, and whether the store has room chains.
keyBackupTestStoredPin :: proc(
	t: ^testing.T,
	dir: string,
	server: Server,
	loc := #caller_location,
) -> (
	pin: KeyPin,
	chains: int,
) {
	serverKey, keyOK := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	testing.expect(t, keyOK, "expected a pinned server", loc = loc)
	keyStoreDir := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	store := keyStoreLoad(keyStorePath(keyStoreDir, server.pinned_server_fingerprint), serverKey)
	defer KeyStore_deinit(&store)
	testing.expect(t, store.writable, "expected a usable key store", loc = loc)
	if !testing.expect_value(t, len(store.pins), 1, loc) {
		return
	}
	return store.pins[0], len(store.roomChains)
}

// Export from one profile, import into a fresh one: the same person, the same servers with
// their pins, the same key store; another device ID; this computer's settings untouched.
@(test)
testKeyBackupProfileRoundTrip :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_round_trip")
	defer configTestRemovePathIfExists(root)
	aliceDir, freshDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "fresh")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(alice, aliceDir, file)
	when ODIN_OS == .Linux {
		info, infoErr := os.stat(file, context.temp_allocator)
		testing.expect_value(t, infoErr, nil)
		testing.expect_value(t, info.mode, os.perm(0o600))
	}

	assert(os.make_directory(freshDir) == nil, "expected the fresh profile directory")
	fresh := testConfigWithServers({})
	defer Config_deinit(&fresh)
	ensureDeviceID(&fresh)
	ensureEncryptionKey(&fresh)
	delete(fresh.voice_input_device)
	fresh.voice_input_device = strings.clone("this computer's microphone")
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	testing.expect_value(
		t,
		keyBackupReadFile(file, KEY_BACKUP_TEST_PASSPHRASE, &opened),
		KeyBackupError.None,
	)
	next, err := keyBackupInstall(&opened, fresh, freshDir)
	defer Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)

	testing.expect_value(t, next.private_key, alice.private_key)
	testing.expect_value(t, next.public_key, alice.public_key)
	testing.expect_value(t, next.encryption_private_key, alice.encryption_private_key)
	testing.expect_value(t, next.encryption_public_key, alice.encryption_public_key)
	testing.expect_value(t, next.encryption_kem_seed, alice.encryption_kem_seed)
	testing.expect_value(t, next.display_name, "Alice")
	testing.expect_value(t, next.voice_input_device, "this computer's microphone")
	testing.expect(t, common.voiceDeviceIDIsValid(next.device_id), "expected a device ID")
	testing.expect(
		t,
		next.device_id != alice.device_id && next.device_id != fresh.device_id,
		"expected a new device ID",
	)
	if testing.expect_value(t, len(next.servers), 2) {
		home, other := next.servers[0], next.servers[1]
		testing.expect_value(t, home.name, "Home")
		testing.expect_value(t, home.host, "chat.example.org")
		testing.expect_value(t, home.port, 12345)
		testing.expect_value(t, home.display_name, "Alice at home")
		testing.expect_value(
			t,
			home.pinned_server_public_key,
			alice.servers[0].pinned_server_public_key,
		)
		testing.expect_value(
			t,
			home.pinned_server_fingerprint,
			alice.servers[0].pinned_server_fingerprint,
		)
		testing.expect_value(t, other.name, "Never joined")
		testing.expect_value(t, other.pinned_server_public_key, "")
	}
	pin, chains := keyBackupTestStoredPin(t, freshDir, next.servers[0])
	expected, _ := keyBackupTestStoredPin(t, aliceDir, alice.servers[0])
	testing.expect_value(t, pin, expected)
	testing.expect(t, pin.verified, "expected the contact still verified")
	testing.expect_value(t, chains, 0)
	testing.expect(
		t,
		slice.equal(keyBackupTestNames(freshDir), []string{"config.json", KEY_STORE_DIR_NAME}),
		"expected no staging directory left",
	)

	// What is on disk is what was returned.
	loaded := keyBackupTestLoadConfig(freshDir)
	defer Config_deinit(&loaded)
	testing.expect_value(t, loaded.private_key, alice.private_key)
	testing.expect_value(t, loaded.device_id, next.device_id)
	testing.expect_value(t, len(loaded.servers), 2)
}

// loadConfig on the profile in profileDir. The caller frees the config.
keyBackupTestLoadConfig :: proc(profileDir: string, locked := true) -> Config {
	sync.mutex_lock(&configTestMutex)
	defer sync.mutex_unlock(&configTestMutex)
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	// The configuration folder of a config home is haychat/ in it.
	home := strings.concatenate({profileDir, "_home"}, context.temp_allocator)
	if !os.exists(home) {
		assert(os.make_directory(home) == nil, "expected a config home")
		linked := os.symlink(profileDir, keyBackupTestJoin(home, "haychat"))
		assert(linked == nil, "expected the profile linked into the config home")
	}
	configTestSetEnv("XDG_CONFIG_HOME", home)
	XDG_CONFIG_HOME = ""
	defer delete(XDG_CONFIG_HOME)
	// Without the lock it is a client where the file system has none (profile_lock.odin).
	if locked {
		assert(profileLockTakeForProcess() == .Acquired, "expected the profile's lock")
	}
	defer if locked {
		profileLockReleaseForProcess()
		os.remove(keyBackupTestJoin(profileDir, PROFILE_LOCK_FILE_NAME))
	}
	return loadConfig()
}

// The store in memory is the one exported, a store of a removed server comes along from the
// disk, and a store that cannot be read refuses the export by name.
@(test)
testKeyBackupCollectStores :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_collect")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	keyStoreDir := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	server := config.servers[0]
	serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)

	inMemory := keyStoreLoad(
		keyStorePath(keyStoreDir, server.pinned_server_fingerprint),
		serverKey,
	)
	defer KeyStore_deinit(&inMemory)
	KeyStore_setPin(&inMemory, KeyPin{userID = 9, identityPublicKey = {0 = 9}})
	removedKey := cast(common.IdentityPublicKeyBytes)common.hashBytes(transmute([]u8)string("gone"))
	removedFingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(removedKey))
	defer delete(removedFingerprint)
	removed := keyStoreLoad(keyStorePath(keyStoreDir, removedFingerprint), removedKey)
	defer KeyStore_deinit(&removed)
	KeyStore_markConversationEncrypted(&removed, 4)
	saved, _ := KeyStore_save(&removed)
	assert(saved, "expected the removed server's store saved")
	// None of ours.
	_ = os.write_entire_file(keyBackupTestJoin(keyStoreDir, "notes.txt"), "x")

	contents: KeyBackupContents
	err, _ := keyBackupCollect(&contents, config, {&inMemory}, keyStoreDir)
	testing.expect_value(t, err, KeyBackupError.None)
	if testing.expect_value(t, len(contents.stores), 2) {
		testing.expect_value(t, len(contents.stores[0].pins), 2)
		testing.expect_value(t, len(contents.stores[0].roomChains), 0)
		testing.expect_value(t, contents.stores[1].serverPublicKey, removedKey)
		testing.expect(t, KeyStore_conversationEncrypted(contents.stores[1], 4))
	}
	testing.expect_value(t, len(inMemory.roomChains), 1)
	KeyBackupContents_deinit(&contents)

	// The same server twice in the list, under two addresses: two stores in memory, of which
	// each save replaces the one file. The backup takes what the next start would load.
	twin := keyStoreLoad(
		keyStorePath(keyStoreDir, server.pinned_server_fingerprint),
		serverKey,
	)
	defer KeyStore_deinit(&twin)
	err, _ = keyBackupCollect(&contents, config, {&inMemory, &twin}, keyStoreDir)
	testing.expect_value(t, err, KeyBackupError.None)
	if testing.expect_value(t, len(contents.stores), 2) {
		sealed := contents.stores[0].serverPublicKey == serverKey ? 0 : 1
		testing.expect_value(t, len(contents.stores[sealed].pins), 1)
	}
	KeyBackupContents_deinit(&contents)

	damaged := keyStorePath(keyStoreDir, removedFingerprint)
	defer delete(damaged)
	assert(os.write_entire_file(damaged, "{") == nil, "expected the store damaged")
	failed: string
	err, failed = keyBackupCollect(&contents, config, {&inMemory}, keyStoreDir)
	testing.expect_value(t, err, KeyBackupError.StoreUnreadable)
	testing.expect_value(t, failed, damaged)
	testing.expect(t, contents.stores == nil && contents.servers == nil, "expected nothing kept")

	noKeys: Config
	err, _ = keyBackupCollect(&contents, noKeys, nil, "")
	testing.expect_value(t, err, KeyBackupError.NoIdentity)
}

// Every point an import can be cut off at. Up to the config's rename the old profile is
// whole; from there on the next start finishes the restored one. Never one's keys with the
// other's stores, also when the user reset the profile's device_id in between.
@(test)
testKeyBackupInstallCutOff :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_cut_off")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(alice, aliceDir, file)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	testing.expect_value(
		t,
		keyBackupReadFile(file, KEY_BACKUP_TEST_PASSPHRASE, &contents),
		KeyBackupError.None,
	)
	alicePin, _ := keyBackupTestStoredPin(t, aliceDir, alice.servers[0])

	Cut :: enum {
		StagingStarted, // some of the stores are written
		StoresStaged,
		ConfigTemporary, // the new config.json is written, not renamed
		ConfigWritten,
		OldStoresRetired,
		StoresMovedIn,
	}
	for index in 0 ..< 2 * len(Cut) {
		cut := Cut(index / 2)
		resetDevice := index % 2 == 1
		// The same server key as Alice's: the old store has the restored one's file name, the
		// worst case for a mix-up.
		dir := keyBackupTestJoin(root, fmt.tprintf("bob%d", index))
		bob := keyBackupTestProfile(dir, "Bob", "home server")
		defer Config_deinit(&bob)
		bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
		oldConfig := keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json"))

		next, makeErr := keyBackupMakeConfig(&contents, bob)
		defer Config_deinit(&next)
		testing.expect_value(t, makeErr, KeyBackupError.None)
		staging := keyBackupTestJoin(dir, next.restored_key_stores)
		if cut == .StagingStarted {
			assert(os.make_directory(staging) == nil, "expected a staging directory")
			_ = os.write_entire_file(keyBackupTestJoin(staging, "half.json.tmp"), "{")
		} else {
			testing.expect_value(
				t,
				keyBackupStageStores(&contents, dir, next),
				KeyBackupError.None,
			)
		}
		if cut == .ConfigTemporary {
			name := "haychat-0123456789abcdef0123456789abcdef.tmp"
			_ = os.write_entire_file(keyBackupTestJoin(dir, name), "{\"private")
		}
		if cut >= .ConfigWritten {
			assert(writeConfigFile(keyBackupTestJoin(dir, "config.json"), next, {.Flush}), "config")
			// Until the stores have moved, a client would use the staged ones.
			keyStoreDir := keyStoreDirForProfile(dir, next)
			defer delete(keyStoreDir)
			testing.expect_value(t, keyStoreDir, staging)
		}
		if cut >= .OldStoresRetired {
			err := os.rename(
				keyBackupTestJoin(dir, KEY_STORE_DIR_NAME),
				keyBackupTestJoin(dir, KEY_BACKUP_RETIRED_DIR_NAME),
			)
			assert(err == nil, "expected the old stores moved away")
		}
		if cut >= .StoresMovedIn {
			err := os.rename(staging, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
			assert(err == nil, "expected the restored stores moved in")
		}
		if resetDevice {
			keyBackupTestResetDeviceID(dir)
		}

		// The next start.
		loaded := keyBackupTestLoadConfig(dir)
		defer Config_deinit(&loaded)
		pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0])
		if cut < .ConfigWritten {
			testing.expectf(t, loaded.private_key == bob.private_key, "%v: expected Bob", cut)
			testing.expectf(t, pin == bobPin, "%v: expected Bob's contact", cut)
			config := keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json"))
			testing.expectf(
				t,
				resetDevice || slice.equal(config, oldConfig),
				"%v: expected the old config byte for byte",
				cut,
			)
		} else {
			testing.expectf(t, loaded.private_key == alice.private_key, "%v: expected Alice", cut)
			testing.expectf(t, pin == alicePin, "%v: expected Alice's contact", cut)
		}
		testing.expect_value(t, loaded.restored_key_stores, "")
		testing.expectf(
			t,
			slice.equal(keyBackupTestNames(dir), []string{"config.json", KEY_STORE_DIR_NAME}),
			"%v: something is left behind: %v",
			cut,
			keyBackupTestNames(dir),
		)
		written := string(keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json")))
		testing.expectf(t, !strings.contains(written, "keys.import-"), "%v: still named", cut)
		keyStoreDir := keyStoreDirForProfile(dir, loaded)
		defer delete(keyStoreDir)
		testing.expect_value(t, keyStoreDir, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
	}
}

// Deletes device_id from the profile's config.json, as the documentation tells a user to who
// copied a profile.
keyBackupTestResetDeviceID :: proc(dir: string) {
	path := keyBackupTestJoin(dir, "config.json")
	text := string(keyBackupTestReadFile(path))
	at := strings.index(text, `"device_id":`)
	assert(at > 0, "expected a device ID")
	end := at + strings.index_byte(text[at:], ',') + 1
	changed := strings.concatenate({text[:at], text[end:]}, context.temp_allocator)
	assert(os.write_entire_file(path, changed) == nil, "expected the config written")
}

// What testKeyBackupInstallEveryStep does before each step of an import's writes.
@(private = "file")
StepTest :: struct {
	profileDir:  string,
	snapshots:   string, // where the profile is copied to, one directory per step
	otherClient: int, // the step before which another client starts on the profile, or -1
	failFrom:    int, // the first step that fails, or -1
	steps:       int,
}
@(private = "file", thread_local)
stepTest: StepTest

@(private = "file")
stepTestHook :: proc(step: FileWriteStep, path: string) -> bool {
	index := stepTest.steps
	stepTest.steps += 1
	fileWriteTestHook = nil // what happens in here is not the import's
	defer fileWriteTestHook = stepTestHook
	if len(stepTest.snapshots) > 0 {
		copyTo := keyBackupTestJoin(stepTest.snapshots, fmt.tprintf("%d", index))
		err := os.copy_directory_all(copyTo, stepTest.profileDir)
		assert(err == nil, "expected the profile copied")
	}
	if index == stepTest.otherClient {
		loaded := keyBackupTestLoadConfig(stepTest.profileDir, locked = false)
		Config_deinit(&loaded)
	}
	return stepTest.failFrom >= 0 && index >= stepTest.failFrom
}

// Whose profile dir is after the next start: true for the backup's account with its contact,
// false for Bob with his. Anything between is a failure.
@(private = "file")
testProfileIsRestored :: proc(
	t: ^testing.T,
	dir: string,
	alice, bob: Config,
	alicePin, bobPin: KeyPin,
	what: string,
	loc := #caller_location,
) -> bool {
	loaded := keyBackupTestLoadConfig(dir)
	defer Config_deinit(&loaded)
	pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0], loc)
	restored := loaded.private_key == alice.private_key
	testing.expectf(
		t,
		restored ? pin == alicePin : loaded.private_key == bob.private_key && pin == bobPin,
		"%s: expected one account's keys and contacts",
		what,
		loc = loc,
	)
	testing.expectf(
		t,
		slice.equal(keyBackupTestNames(dir), []string{"config.json", KEY_STORE_DIR_NAME}),
		"%s: something is left behind: %v",
		what,
		keyBackupTestNames(dir),
		loc = loc,
	)
	return restored
}

// An import seen from before every step of its writes: a crash there (a copy of the profile is
// started later), a disk that fails from there on, and another client starting there on a file
// system without locks, which must not take the staging directory for an abandoned one.
@(test)
testKeyBackupInstallEveryStep :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_every_step")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME)
	collectErr, _ := keyBackupCollect(&contents, alice, nil, keys)
	testing.expect_value(t, collectErr, KeyBackupError.None)
	alicePin, _ := keyBackupTestStoredPin(t, aliceDir, alice.servers[0])
	defer fileWriteTestHook = nil

	import_ :: proc(
		contents: ^KeyBackupContents,
		bob: Config,
		dir: string,
		test: StepTest,
	) -> KeyBackupError {
		stepTest = test
		stepTest.profileDir = dir
		fileWriteTestHook = stepTestHook
		defer fileWriteTestHook = nil
		next, err := keyBackupInstall(contents, bob, dir)
		Config_deinit(&next)
		return err
	}

	crashDir := keyBackupTestJoin(root, "crash")
	crashBob := keyBackupTestProfile(crashDir, "Bob", "home server")
	defer Config_deinit(&crashBob)
	crashPin, _ := keyBackupTestStoredPin(t, crashDir, crashBob.servers[0])
	snapshots := keyBackupTestJoin(root, "snapshots")
	assert(os.make_directory(snapshots) == nil, "expected a directory")
	err := import_(
		&contents,
		crashBob,
		crashDir,
		{snapshots = snapshots, otherClient = -1, failFrom = -1},
	)
	testing.expect_value(t, err, KeyBackupError.None)
	steps := stepTest.steps
	testing.expect(t, steps > 10, "expected the steps of a store, the config and the renames")
	committedAt := -1
	for step in 0 ..< steps {
		dir := keyBackupTestJoin(snapshots, fmt.tprintf("%d", step))
		what := fmt.tprintf("crash before step %d", step)
		if testProfileIsRestored(t, dir, alice, crashBob, alicePin, crashPin, what) {
			committedAt = committedAt < 0 ? step : committedAt
		} else {
			testing.expectf(t, committedAt < 0, "%s: went back", what)
		}
	}
	testing.expect(t, committedAt > 0, "expected some of the crashes after the commit")

	for step in 0 ..< steps {
		dir := keyBackupTestJoin(root, fmt.tprintf("fails%d", step))
		bob := keyBackupTestProfile(dir, "Bob", "home server")
		defer Config_deinit(&bob)
		bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
		err = import_(&contents, bob, dir, {otherClient = -1, failFrom = step})
		what := fmt.tprintf("failure from step %d", step)
		restored := testProfileIsRestored(t, dir, alice, bob, alicePin, bobPin, what)
		// What the import said is what the next start finds.
		testing.expectf(t, restored == (err == .None), "%s: %v", what, err)
		testing.expectf(t, restored == (step >= committedAt), "%s: %v", what, err)
	}

	for step in 0 ..< steps {
		dir := keyBackupTestJoin(root, fmt.tprintf("other%d", step))
		bob := keyBackupTestProfile(dir, "Bob", "home server")
		defer Config_deinit(&bob)
		bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
		err = import_(&contents, bob, dir, {otherClient = step, failFrom = -1})
		testing.expect_value(t, err, KeyBackupError.None)
		what := fmt.tprintf("another client at step %d", step)
		// Right away, not only after the next start.
		pin, _ := keyBackupTestStoredPin(t, dir, alice.servers[0])
		testing.expectf(t, pin == alicePin, "%s: expected the restored contact", what)
		restored := testProfileIsRestored(t, dir, alice, bob, alicePin, bobPin, what)
		testing.expectf(t, restored, "%s: expected the import done", what)
	}
}

// The old stores are only moved once the new config.json is on the disk, and only deleted once
// the move is.
@(test)
testKeyBackupInstallSyncs :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_syncs")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	defer fileWriteTestHook = nil

	@(thread_local)
	profileDir: string
	@(thread_local)
	seen: [dynamic]string
	profileDir = dir
	seen = make([dynamic]string)
	defer delete(seen)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		if step == .Rename && strings.has_suffix(path, "config.json") {
			append(&seen, "commit")
		}
		if step == .SyncDirectory && path == profileDir {
			retired := os.exists(keyBackupTestJoin(profileDir, KEY_BACKUP_RETIRED_DIR_NAME))
			append(&seen, "sync, old stores retired" if retired else "sync")
		}
		return false
	}
	next, err := keyBackupInstall(&contents, bob, dir)
	Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expectf(
		t,
		slice.equal(seen[:], []string{"sync", "commit", "sync", "sync, old stores retired"}),
		"got %v",
		seen,
	)
	testing.expect(
		t,
		!os.exists(keyBackupTestJoin(dir, KEY_BACKUP_RETIRED_DIR_NAME)),
		"expected the old stores deleted",
	)
}

// keys.old is deleted only when there are stores in keys: without any it is all there is.
@(test)
testKeyBackupKeepsLastStores :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_last_stores")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	retired := keyBackupTestJoin(dir, KEY_BACKUP_RETIRED_DIR_NAME)
	assert(os.rename(keys, retired) == nil, "expected the stores moved")
	loaded := keyBackupTestLoadConfig(dir)
	Config_deinit(&loaded)
	testing.expect_value(t, len(keyBackupTestNames(retired)), 1)

	assert(os.make_directory(keys) == nil, "expected a directory")
	loaded = keyBackupTestLoadConfig(dir)
	Config_deinit(&loaded)
	testing.expect(t, !os.exists(retired), "expected the old stores deleted")
}

// A restored_key_stores no import wrote is not followed, out of the profile or anywhere else.
@(test)
testKeyBackupStagingName :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_staging_name")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
	outside := keyBackupTestJoin(root, "outside")
	assert(os.make_directory(outside) == nil, "expected a directory")
	for name in ([]string {
			"../outside",
			"keys.import-",
			"keys.import-/../../outside/////////////////",
			"config.json",
			"keys.import-0123456789abcdef0123456789abcdef", // no such directory
		}) {
		delete(bob.restored_key_stores)
		bob.restored_key_stores = strings.clone(name)
		assert(writeConfigFile(keyBackupTestJoin(dir, "config.json"), bob), "expected it saved")
		keyStoreDir := keyStoreDirForProfile(dir, bob)
		defer delete(keyStoreDir)
		testing.expect_value(t, keyStoreDir, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
		loaded := keyBackupTestLoadConfig(dir)
		defer Config_deinit(&loaded)
		testing.expect_value(t, loaded.restored_key_stores, "")
		pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0])
		testing.expect_value(t, pin, bobPin)
		testing.expect(t, os.exists(outside), "expected nothing outside touched")
	}
}

// An import that fails leaves the profile exactly as it was: the config cannot be written, or
// the stores cannot.
@(test)
testKeyBackupInstallFailure :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_failure")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	configBefore := keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json"))
	pinBefore, chainsBefore := keyBackupTestStoredPin(t, dir, bob.servers[0])

	fileWriteTestHook = keyBackupTestConfigFails
	defer fileWriteTestHook = nil
	next, err := keyBackupInstall(&contents, bob, dir)
	fileWriteTestHook = nil
	testing.expect_value(t, err, KeyBackupError.ProfileWriteFailed)
	testing.expect_value(t, next.private_key, "")
	testing.expect(
		t,
		slice.equal(keyBackupTestNames(dir), []string{"config.json", KEY_STORE_DIR_NAME}),
		"expected no staging directory left",
	)
	testing.expect(
		t,
		slice.equal(keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json")), configBefore),
		"expected the old config byte for byte",
	)
	pinAfter, chainsAfter := keyBackupTestStoredPin(t, dir, bob.servers[0])
	testing.expect_value(t, pinAfter, pinBefore)
	testing.expect_value(t, chainsAfter, chainsBefore)

	// No directory to stage the stores in.
	next, err = keyBackupInstall(&contents, bob, keyBackupTestJoin(root, "missing"))
	testing.expect_value(t, err, KeyBackupError.ProfileWriteFailed)
	testing.expect(t, !os.exists(keyBackupTestJoin(root, "missing")), "expected nothing created")
}

// A fileWriteTestHook: the disk is full when config.json is written.
keyBackupTestConfigFails :: proc(step: FileWriteStep, path: string) -> bool {
	return step == .Write && strings.has_suffix(path, "config.json")
}

// A failed export leaves the backup that was there.
@(test)
testKeyBackupExportFailure :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_export_failure")
	defer configTestRemovePathIfExists(root)
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	path := keyBackupTestJoin(root, "old.hckeys")
	assert(os.write_entire_file(path, "the old backup") == nil, "expected the old file")
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write
	}
	defer fileWriteTestHook = nil
	testing.expect_value(
		t,
		keyBackupWriteFile(
			&contents,
			KEY_BACKUP_TEST_PASSPHRASE,
			KEY_BACKUP_TEST_PARAMETERS,
			path,
		),
		KeyBackupError.WriteFailed,
	)
	testing.expect_value(t, string(keyBackupTestReadFile(path)), "the old backup")
	testing.expect_value(
		t,
		keyBackupWriteFile(&contents, "too short", KEY_BACKUP_TEST_PARAMETERS, path),
		KeyBackupError.PassphraseTooShort,
	)
	testing.expect_value(
		t,
		keyBackupWriteFile(&contents, KEY_BACKUP_TEST_PASSPHRASE, KEY_BACKUP_TEST_PARAMETERS, root),
		KeyBackupError.WriteFailed,
	)
	fileWriteTestHook = nil
	testing.expect_value(
		t,
		keyBackupWriteFile(
			&contents,
			KEY_BACKUP_TEST_PASSPHRASE,
			KEY_BACKUP_TEST_PARAMETERS,
			path,
		),
		KeyBackupError.None,
	)
	testing.expect_value(t, len(keyBackupTestNames(root)), 1)
}

@(test)
testKeyBackupExportPath :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_export_path")
	defer configTestRemovePathIfExists(root)
	profile := keyBackupTestJoin(root, "haychat")
	sibling := keyBackupTestJoin(root, "haychat-backups")
	for dir in ([]string{profile, keyBackupTestJoin(profile, "keys"), sibling}) {
		assert(os.make_directory(dir) == nil, "expected a directory")
	}
	for path in ([]string {
			keyBackupTestJoin(profile, "config.json"),
			keyBackupTestJoin(profile, "backup.hckeys"),
			keyBackupTestJoin(profile, "keys", "backup.hckeys"),
			strings.concatenate({sibling, "/../haychat/config.json"}, context.temp_allocator),
		}) {
		testing.expectf(t, !keyBackupExportPathIsAllowed(path, profile), "%s", path)
	}
	for path in ([]string {
			keyBackupTestJoin(root, "backup.hckeys"),
			keyBackupTestJoin(sibling, "backup.hckeys"),
			keyBackupTestJoin(root, "missing", "backup.hckeys"),
			"/backup.hckeys",
		}) {
		testing.expectf(t, keyBackupExportPathIsAllowed(path, profile), "%s", path)
	}
	testing.expect(t, keyBackupExportPathIsAllowed("backup.hckeys", profile), "relative")
}

// What an import reads: only a regular file of a sane size.
@(test)
testKeyBackupReadFileBounds :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_read")
	defer configTestRemovePathIfExists(root)
	contents: KeyBackupContents
	read :: proc(path: string, contents: ^KeyBackupContents) -> KeyBackupError {
		return keyBackupReadFile(path, KEY_BACKUP_TEST_PASSPHRASE, contents)
	}
	missing := keyBackupTestJoin(root, "missing")
	testing.expect_value(t, read(missing, &contents), KeyBackupError.ReadFailed)
	testing.expect_value(t, read(root, &contents), KeyBackupError.ReadFailed)
	when ODIN_OS == .Linux {
		testing.expect_value(t, read("/dev/zero", &contents), KeyBackupError.ReadFailed)
	}
	empty := keyBackupTestJoin(root, "empty")
	assert(os.write_entire_file(empty, "") == nil, "expected an empty file")
	testing.expect_value(t, read(empty, &contents), KeyBackupError.NotABackup)
	// Sparse, so it costs nothing to make; it must not be read either.
	large := keyBackupTestJoin(root, "large")
	file, openErr := os.open(large, {.Write, .Create})
	assert(openErr == nil, "expected the large file")
	assert(os.truncate(file, KEY_BACKUP_FILE_MAX_BYTES + 1) == nil, "expected it grown")
	os.close(file)
	testing.expect_value(t, read(large, &contents), KeyBackupError.TooLarge)
}

// An old backup's encryption key, signed again on import, is never a rollback to a contact:
// the same key says nothing, an older one is a change to confirm.
@(test)
testKeyBackupOldEncryptionKey :: proc(t: ^testing.T) {
	made := testConfigWithServers({})
	defer Config_deinit(&made)
	ensureEncryptionKey(&made)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err, _ := keyBackupCollect(&contents, made, nil, "")
	testing.expect_value(t, err, KeyBackupError.None)
	now := u64(time.time_to_unix(time.now()))
	contents.encryptionKeyCreatedAt = now - 90 * 24 * 3600

	verdict :: proc(contents: ^KeyBackupContents, pin: KeyPin) -> E2EEBundleVerdict {
		empty: Config
		next, err := keyBackupMakeConfig(contents, empty)
		defer Config_deinit(&next)
		assert(err == .None, "expected a config")
		keyPair, signed, ok := Config_encryptionKey(next)
		defer common.EncryptionKeyPair_wipe(&keyPair)
		assert(ok, "expected a signed bundle")
		bundle := common.UserKeyBundle {
			userId              = 7,
			identityPublicKey   = signed.identityPublicKey,
			encryptionPublicKey = signed.encryptionPublicKey,
			kemAlgorithm        = signed.kemAlgorithm,
			kemPublicKey        = signed.kemPublicKey,
			createdAt           = signed.createdAt,
			signature           = signed.signature,
		}
		pin := pin
		return e2eeEvaluateBundle(&pin, {}, &bundle)
	}
	keyPair, bundle, _ := Config_encryptionKey(made)
	common.EncryptionKeyPair_wipe(&keyPair)
	pin := KeyPin {
		userID              = 7,
		identityPublicKey   = bundle.identityPublicKey,
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt           = contents.encryptionKeyCreatedAt,
		verified            = true,
		kemAlgorithm        = .MLKEM768,
		kemDigest           = common.kemPublicKeyDigest(bundle.kemPublicKey),
	}
	testing.expect_value(t, verdict(&contents, pin), E2EEBundleVerdict.Same)
	// The account made another key a month ago, after the backup, and the contact pinned it.
	pin.encryptionPublicKey[0] ~= 1
	pin.createdAt = now - 30 * 24 * 3600
	testing.expect_value(t, verdict(&contents, pin), E2EEBundleVerdict.NewEncryptionKey)
	// A clock that went back still gives a newer bundle than the backup's own.
	contents.encryptionKeyCreatedAt = now + 1000
	empty: Config
	next, nextErr := keyBackupMakeConfig(&contents, empty)
	defer Config_deinit(&next)
	testing.expect_value(t, nextErr, KeyBackupError.None)
	testing.expect_value(t, next.encryption_key_created_at, now + 1001)

	// Over the same account's profile, whose own bundle is newer still, it passes that one.
	current := testConfigWithServers({})
	defer Config_deinit(&current)
	delete(current.public_key)
	current.public_key = strings.clone(made.public_key)
	current.encryption_key_created_at = now + 5000
	over, overErr := keyBackupMakeConfig(&contents, current)
	defer Config_deinit(&over)
	testing.expect_value(t, overErr, KeyBackupError.None)
	testing.expect_value(t, over.encryption_key_created_at, now + 5001)
}

// An import on top of a used profile keeps what is this computer's on a server both know, and
// gives every server a new ID.
@(test)
testKeyBackupKeepsLocalSettings :: proc(t: ^testing.T) {
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	current := testConfigWithServers({Server{id = 6, name = "Old", host = "old", port = 1}})
	defer Config_deinit(&current)
	keyHex := common.identityPublicKeyToHex(contents.servers[0].pinnedKey)
	defer delete(keyHex)
	Server_setPins(&current.servers[0], keyHex, "")
	Server_setUserVoice(&current.servers[0], 2, 0.5, false)
	testing.expect(t, keyBackupProfileIsUsed(current, ""), "expected a pinned server to count")
	next, err := keyBackupMakeConfig(&contents, current)
	defer Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	if testing.expect_value(t, len(next.servers), 2) {
		testing.expect_value(t, next.servers[0].id, 7)
		testing.expect_value(t, next.servers[1].id, 8)
		volume, muted := Server_userVoice(next.servers[0], 2)
		testing.expect(t, volume == 0.5 && !muted, "expected the volume kept")
		testing.expect_value(t, len(next.servers[1].user_voice), 0)
	}
}

@(test)
testKeyBackupProfileIsUsed :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_used")
	defer configTestRemovePathIfExists(root)
	config := testConfigWithServers({Server{id = 1, name = "New", host = "new", port = 1}})
	defer Config_deinit(&config)
	keys := keyBackupTestJoin(root, "keys")
	testing.expect(t, !keyBackupProfileIsUsed(config, keys), "expected a new profile unused")
	assert(os.make_directory(keys) == nil, "expected a directory")
	testing.expect(t, !keyBackupProfileIsUsed(config, keys), "expected no stores unused")
	assert(os.write_entire_file(keyBackupTestJoin(keys, "a.json"), "{}") == nil, "expected a store")
	testing.expect(t, keyBackupProfileIsUsed(config, keys), "expected a key store to count")
}

// ── Wiping ───────────────────────────────────────────────────────

// Counts blocks given back to the heap that still hold one of secrets.
KeyBackupSecretRecorder :: struct {
	backing: mem.Allocator,
	secrets: [dynamic]string,
	frees:   int,
	leaked:  [dynamic]string, // the secrets found in freed blocks (borrowed)
	mutex:   sync.Mutex,
}

KeyBackupSecretRecorder_allocator :: proc(recorder: ^KeyBackupSecretRecorder) -> mem.Allocator {
	return mem.Allocator{procedure = keyBackupSecretRecorderProc, data = recorder}
}

@(private = "file")
keyBackupSecretRecorderProc :: proc(
	allocatorData: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	recorder := (^KeyBackupSecretRecorder)(allocatorData)
	if oldMemory != nil && oldSize > 0 && mode != .Query_Info {
		sync.mutex_lock(&recorder.mutex)
		recorder.frees += 1
		block := string(([^]u8)(oldMemory)[:oldSize])
		for secret in recorder.secrets {
			if strings.contains(block, secret) {
				context.allocator = recorder.backing
				append(&recorder.leaked, secret)
				fmt.eprintfln("a secret of %d bytes was freed at %v", len(secret), loc)
			}
		}
		sync.mutex_unlock(&recorder.mutex)
	}
	backing := recorder.backing
	return backing.procedure(backing.data, mode, size, alignment, oldMemory, oldSize, loc)
}

// The secrets of a config, in hex as config.json has them and as raw bytes. Owned by the
// recorder.
KeyBackupSecretRecorder_addConfig :: proc(recorder: ^KeyBackupSecretRecorder, config: Config) {
	for hexText in ([]string {
			config.private_key,
			config.encryption_private_key,
			config.encryption_kem_seed,
		}) {
		raw := make([]u8, len(hexText) / 2, recorder.backing)
		assert(common.decodeHexIntoBuffer(hexText, raw), "expected a key in hex")
		append(&recorder.secrets, strings.clone(hexText, recorder.backing), string(raw))
	}
}

KeyBackupSecretRecorder_deinit :: proc(recorder: ^KeyBackupSecretRecorder) {
	context.allocator = recorder.backing
	for secret in recorder.secrets {
		delete(secret)
	}
	delete(recorder.secrets)
	delete(recorder.leaked)
}

// Neither an export nor an import gives a block back to the heap that still holds a private
// key, a chain key, the passphrase or the file key.
@(test)
testKeyBackupWipes :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_wipe")
	defer configTestRemovePathIfExists(root)
	aliceDir, bobDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "bob")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	bob := keyBackupTestProfile(bobDir, "Bob", "home server")
	defer Config_deinit(&bob)
	recorder := KeyBackupSecretRecorder {
		backing = context.allocator,
		secrets = make([dynamic]string),
		leaked  = make([dynamic]string),
	}
	defer KeyBackupSecretRecorder_deinit(&recorder)
	KeyBackupSecretRecorder_addConfig(&recorder, alice)
	KeyBackupSecretRecorder_addConfig(&recorder, bob)
	chainKey := common.hashBytes(transmute([]u8)string("Alice's chain"))
	chainKeyHex := common.encodeBytesToHex(chainKey[:])
	append(&recorder.secrets, chainKeyHex)
	passphrase := strings.clone("the one and only passphrase")
	append(&recorder.secrets, passphrase)

	file := keyBackupTestJoin(root, "alice.hckeys")
	{
		context.allocator = KeyBackupSecretRecorder_allocator(&recorder)
		contents: KeyBackupContents
		collectErr, _ := keyBackupCollect(
			&contents,
			alice,
			nil,
			keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME),
		)
		testing.expect_value(t, collectErr, KeyBackupError.None)
		testing.expect_value(
			t,
			keyBackupWriteFile(&contents, passphrase, KEY_BACKUP_TEST_PARAMETERS, file),
			KeyBackupError.None,
		)
		KeyBackupContents_deinit(&contents)
		testing.expect_value(t, contents.identityPrivateKey, common.IdentityPrivateKeyBytes{})

		testing.expect_value(
			t,
			keyBackupReadFile(file, "not the one passphrase", &contents),
			KeyBackupError.WrongPassphrase,
		)
		testing.expect_value(
			t,
			keyBackupReadFile(file, passphrase, &contents),
			KeyBackupError.None,
		)
		next, err := keyBackupInstall(&contents, bob, bobDir)
		testing.expect_value(t, err, KeyBackupError.None)
		Config_deinit(&next)
		KeyBackupContents_deinit(&contents)
	}
	testing.expect(t, recorder.frees > 50, "expected the recorder to see the frees")
	testing.expect_value(t, len(recorder.leaked), 0)
}
