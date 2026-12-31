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

// keyBackupCollect, with the account key open as it is in a file from before version 4, which made
// a profile with the key in the clear.
keyBackupTestCollect :: proc(
	contents: ^KeyBackupContents,
	config: Config,
	loaded: []^KeyStore,
	keyStoreDir: string,
) -> (
	err: KeyBackupError,
	failed: string,
) {
	err, failed = keyBackupCollect(contents, config, loaded, keyStoreDir)
	if err == .None {
		keyBackupTestOpen(contents, config)
	}
	return
}

keyBackupTestOpen :: proc(contents: ^KeyBackupContents, config: Config) {
	if len(config.private_key) > 0 {
		contents.identityPrivateKey, _ = common.identityPrivateKeyFromHex(config.private_key)
	}
}

// keyBackupWriteFile for what keyBackupTestCollect gave: the account's passphrase is the file's.
keyBackupTestWriteFile :: proc(
	contents: ^KeyBackupContents,
	passphrase: string,
	parameters: KeyBackupParameters,
	path: string,
	messages: ^KeyBackupMessageExport = nil,
	progress: ^KeyBackupProgress = nil,
) -> KeyBackupError {
	if contents.lockedKey == {} && len(passphrase) >= KEY_BACKUP_PASSPHRASE_MIN_CHARACTERS {
		keyBackupTestLock(contents, passphrase)
	}
	return keyBackupWriteFile(contents, passphrase, parameters, path, messages, progress)
}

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
	ensureEncryptionKey(&config)
	Config_ensureDeviceList(&config, 1_000)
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
		testKeyPin(
			common.UserKeyBundle {
				userId = 2,
				identityPublicKey = cast(common.IdentityPublicKeyBytes)contact,
				encryptionPublicKey = cast(common.EncryptionPublicKeyBytes)contact,
				createdAt = 1,
			},
			verified = true,
		),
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
keyBackupTestExport :: proc(
	config: Config,
	dir, path: string,
	passphrase := KEY_BACKUP_TEST_PASSPHRASE,
) {
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	err, _ := keyBackupTestCollect(&contents, config, nil, keys)
	assert(err == .None, fmt.tprintf("expected the profile collected, got %v", err))
	err = keyBackupTestWriteFile(&contents, passphrase, KEY_BACKUP_TEST_PARAMETERS, path)
	assert(err == .None, fmt.tprintf("expected the backup written, got %v", err))
}

// What another computer has once it restored state's backup: state's account and its one server,
// under the same server ID, in a new profile in dir. The backup is a file on the way, so nothing
// that state only holds in memory comes along. The caller frees restored and removes dir.
keyBackupTestRestoreElsewhere :: proc(state: ^State, dir: string) -> (restored: State) {
	assert(len(state.config.servers) == 1, "expected a state with one server")
	serverID := state.config.servers[0].id
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	stores := [1]^KeyStore{&State_e2eeServer(state, serverID).store}
	err, _ := keyBackupTestCollect(&contents, state.config, stores[:], "")
	assert(err == .None, fmt.tprintf("expected the state collected, got %v", err))
	path := keyBackupTestJoin(dir, "backup.hckeys")
	err = keyBackupTestWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		path,
	)
	assert(err == .None, fmt.tprintf("expected the backup written, got %v", err))
	KeyBackupContents_deinit(&contents)
	err = keyBackupReadFile(path, KEY_BACKUP_TEST_PASSPHRASE, &contents)
	assert(err == .None, fmt.tprintf("expected the backup opened, got %v", err))

	// An import numbers its servers from above the profile's own.
	config := testConfigWithServers({Server{id = serverID - 1, host = "192.0.2.9", port = 4000}})
	defer Config_deinit(&config)
	profileDir := keyBackupTestJoin(dir, "profile")
	assert(os.make_directory(profileDir) == nil, "expected the profile directory")
	restored = State_initFromConfig(config)
	restored.keyStoreDir = keyStoreDirForProfile(profileDir, restored.config)
	err = State_applyKeyBackup(&restored, &contents)
	assert(err == .None, fmt.tprintf("expected the backup restored, got %v", err))
	assert(
		len(restored.config.servers) == 1 && restored.config.servers[0].id == serverID,
		"expected the backup's server under its ID",
	)
	return
}

// Says that the computer which wrote the backup is still in use, where that is asked (#86).
keyBackupTestAnswer :: proc(state: ^State) {
	if state.keyBackup.confirmation.asksWriter {
		State_keyBackupAnswerWriter(state, .InUse)
	}
}

// Another computer removed this one: only then does a backup of its own account go over it (#86).
keyBackupTestRemoved :: proc(state: ^State) {
	account := testDeviceAccount(0)
	account.first.privateKey = accountTestKey(state.config)
	known, _ := Config_deviceLists(state.config)
	defer common.KnownDeviceLists_deinit(&known)
	clear(&account.devices)
	append(&account.devices, ..known.devices[:])
	own, _ := Config_deviceKey(state.config)
	if len(account.devices) == 0 {
		common.addDevice(&account.devices, own, 1_000)
	}
	now := u64(time.time_to_unix(time.now())) + 1
	TestDeviceAccount_add(&account, now - 1)
	TestDeviceAccount_remove(&account, TestDevice{key = own}, now)
	_, ok := Config_learnDeviceLists(
		&state.config,
		{TestDeviceAccount_list(account, now)},
		now,
		replacesKey = false,
	)
	assert(
		ok && State_ownDeviceStanding(state) == .Removed,
		fmt.tprintf("expected it removed, got %v", State_ownDeviceStanding(state)),
	)
}

// The contact pinned in dir's only key store, and whether the store has room chains.
keyBackupTestStoredPin :: proc(
	t: ^testing.T,
	dir: string,
	server: Server,
	loc := #caller_location,
) -> (
	pin: string,
	chains: int,
) {
	return keyBackupTestPinIn(t, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME), server, loc)
}

// Makes a restored pin what it was in the backup: that it came with one, and whose word its mark
// is, is what testKeyBackupDatesThePins is about.
@(private = "file")
keyBackupTestForgetOrigin :: proc(pin: ^KeyPin) {
	pin.restoredFrom = 0
	if len(pin.sources) > 0 {
		pin.verified = true
		clear(&pin.sources)
	}
}

// The same for a key store directory.
keyBackupTestPinIn :: proc(
	t: ^testing.T,
	keyStoreDir: string,
	server: Server,
	loc := #caller_location,
) -> (
	pin: string,
	chains: int,
) {
	serverKey, keyOK := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	testing.expect(t, keyOK, "expected a pinned server", loc = loc)
	store := keyStoreLoad(keyStorePath(keyStoreDir, server.pinned_server_fingerprint), serverKey)
	defer KeyStore_deinit(&store)
	testing.expect(t, store.writable, "expected a usable key store", loc = loc)
	if !testing.expect_value(t, len(store.pins), 1, loc) {
		return
	}
	keyBackupTestForgetOrigin(&store.pins[0])
	return testKeyPinText(&store.pins[0]), len(store.roomChains)
}

// What a key store says of the message cache's files is about the files next to it: it goes with
// them into a backup, whether the store is loaded or only on the disk, and never without them.
@(test)
testKeyBackupLeavesCacheFilesOut :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc85_cache_files")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&alice)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	server := alice.servers[0]
	serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	store := keyStoreLoad(keyStorePath(keys, server.pinned_server_fingerprint), serverKey)
	defer KeyStore_deinit(&store)
	KeyStore_setCacheFile(
		&store,
		{kind = .Room, id = 5, fileID = {0 = 1}, lastSequence = 7, endedAt = 1},
	)
	saved, reason := KeyStore_save(&store)
	assert(saved, reason)

	loaded := [1]^KeyStore{&store}
	for stores in ([][]^KeyStore{nil, loaded[:]}) {
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		err, _ := keyBackupTestCollect(&contents, alice, stores, keys)
		testing.expect_value(t, err, KeyBackupError.None)
		if testing.expect_value(t, len(contents.stores), 1) {
			testing.expect_value(t, len(contents.stores[0].cacheFiles), 1)
			testing.expect_value(t, len(contents.stores[0].pins), 1)
		}
		keyBackupTestLock(&contents, KEY_BACKUP_TEST_PASSPHRASE)
		for hasMessages in ([]bool{false, true}) {
			plaintext: [dynamic]u8
			defer delete(plaintext)
			testing.expect_value(
				t,
				keyBackupEncodeContents(&plaintext, &contents, hasMessages),
				KeyBackupError.None,
			)
			opened: KeyBackupContents
			defer KeyBackupContents_deinit(&opened)
			testing.expect_value(
				t,
				keyBackupDecodeContents(plaintext[:], &opened),
				KeyBackupError.None,
			)
			if hasMessages {
				testing.expect_value(t, len(opened.stores[0].cacheFiles), 1)
				// A build that left them in, without the messages.
				plaintext[len(plaintext) - 1] = 0
				KeyBackupContents_deinit(&opened)
				testing.expect_value(
					t,
					keyBackupDecodeContents(plaintext[:], &opened),
					KeyBackupError.None,
				)
			}
			testing.expect_value(t, len(opened.stores[0].cacheFiles), 0)
		}
	}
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
	next, err := keyBackupInstall(&opened, fresh, freshDir, true)
	defer Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)

	// The account has the passphrase of the file, and its key is on this computer only locked.
	testing.expect_value(t, next.private_key, "")
	testing.expect_value(t, next.public_key, alice.public_key)
	testing.expect(t, accountTestKey(next) == accountTestKey(alice), "expected the account key")
	testing.expect(t, next.device.isSet, "expected a device of its own")
	testing.expect_value(t, next.display_name, "Alice")
	testing.expect_value(t, next.voice_input_device, "this computer's microphone")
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
	testing.expect(
		t,
		strings.contains(pin, `"verified": true`),
		"expected the contact still verified",
	)
	testing.expect_value(t, chains, 0)
	accountTestExpectClean(t, freshDir, next, "a restore")

	// What is on disk is what was returned.
	loaded := keyBackupTestLoadConfig(t, freshDir)
	defer Config_deinit(&loaded)
	testing.expect_value(t, loaded.private_key, "")
	testing.expect_value(t, loaded.public_key, alice.public_key)
	testing.expect(t, loaded.lockedKey == next.lockedKey, "expected the locked key in its file")
	testing.expect_value(t, len(loaded.servers), 2)
}

// A directory at link that is target. Windows lets only administrators make a symbolic link,
// but everybody a junction.
@(private = "file")
keyBackupTestLinkDirectory :: proc(target, link: string) -> bool {
	when ODIN_OS == .Windows {
		windowsTarget, _ := strings.replace_all(target, "/", "\\", context.temp_allocator)
		windowsLink, _ := strings.replace_all(link, "/", "\\", context.temp_allocator)
		state, _, _, err := os.process_exec(
			{command = {"cmd.exe", "/c", "mklink", "/J", windowsLink, windowsTarget}},
			context.temp_allocator,
		)
		return err == nil && state.exit_code == 0
	} else {
		return os.symlink(target, link) == nil
	}
}

// Makes profileDir this process's profile until keyBackupTestLeaveProfile, with its lock held as
// in a running client. Without the lock it is a client where the file system has none
// (profile_lock.odin). The caller holds configTestMutex with keyBackupTestForgetProfile.
keyBackupTestEnterProfile :: proc(profileDir: string, locked := true) -> ConfigTestEnvSnapshot {
	snapshot := configTestCaptureEnv()
	// The configuration folder of a config home is haychat/ in it.
	home := strings.concatenate({profileDir, "_home"}, context.temp_allocator)
	if !os.exists(home) {
		assert(os.make_directory(home) == nil, "expected a config home")
		linked := keyBackupTestLinkDirectory(profileDir, keyBackupTestJoin(home, "haychat"))
		assert(linked, "expected the profile linked into the config home")
	}
	when ODIN_OS == .Windows {
		configTestSetEnv("APPDATA", home)
		APP_DATA = ""
	} else {
		configTestSetEnv("XDG_CONFIG_HOME", home)
		XDG_CONFIG_HOME = ""
	}
	if locked {
		assert(profileLockTakeForProcess() == .Acquired, "expected the profile's lock")
	}
	return snapshot
}

keyBackupTestLeaveProfile :: proc(profileDir: string, snapshot: ConfigTestEnvSnapshot) {
	if profileLockHeldByProcess() {
		profileLockReleaseForProcess()
		os.remove(keyBackupTestJoin(profileDir, PROFILE_LOCK_FILE_NAME))
	}
	when ODIN_OS == .Windows {
		delete(APP_DATA)
		APP_DATA = ""
	} else {
		delete(XDG_CONFIG_HOME)
		XDG_CONFIG_HOME = ""
	}
	configTestRestoreEnv(snapshot)
}

// What a test that failed in a profile leaves behind for the next one: its lock and its folder,
// which is memory of the failed test's.
keyBackupTestForgetProfile :: proc() {
	if profileLockHeldByProcess() {
		profileLockReleaseForProcess()
	}
	when ODIN_OS == .Windows {
		APP_DATA = ""
	} else {
		XDG_CONFIG_HOME = ""
	}
}

// loadConfig on the profile in profileDir. The caller frees the config.
keyBackupTestLoadConfig :: proc(t: ^testing.T, profileDir: string, locked := true) -> Config {
	config, err := keyBackupTestTryLoadConfig(t, profileDir, locked)
	assert(err.kind == .None, ConfigError_text(err))
	return config
}

// The same for a profile that may be refused. The caller frees both.
keyBackupTestTryLoadConfig :: proc(
	t: ^testing.T,
	profileDir: string,
	locked := true,
) -> (
	config: Config,
	err: ConfigError,
) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	defer testReleaseLock(t, &configTestMutex)
	snapshot := keyBackupTestEnterProfile(profileDir, locked)
	defer keyBackupTestLeaveProfile(profileDir, snapshot)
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
	KeyStore_setPin(&inMemory, KeyPin_init(9, {0 = 9}))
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
	err, _ := keyBackupTestCollect(&contents, config, {&inMemory}, keyStoreDir)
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
	err, _ = keyBackupTestCollect(&contents, config, {&inMemory, &twin}, keyStoreDir)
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
	err, failed = keyBackupTestCollect(&contents, config, {&inMemory}, keyStoreDir)
	testing.expect_value(t, err, KeyBackupError.StoreUnreadable)
	testing.expect_value(t, failed, damaged)
	testing.expect(t, contents.stores == nil && contents.servers == nil, "expected nothing kept")

	noKeys: Config
	err, _ = keyBackupTestCollect(&contents, noKeys, nil, "")
	testing.expect_value(t, err, KeyBackupError.NoIdentity)
}

// A name no import would take is refused before the passphrase is even asked to seal anything,
// and the message says which one it is and where.
@(test)
testKeyBackupCollectNames :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_collect_names")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	delete(config.servers[1].short_name)
	config.servers[1].short_name = strings.clone("N\x1bJ")
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	state.keyStoreDir = keyStoreDirForProfile(dir, config)

	contents: KeyBackupContents
	err, problem := keyBackupTestCollect(&contents, state.config, nil, state.keyStoreDir)
	testing.expect_value(t, err, KeyBackupError.BadNames)
	testing.expect_value(t, problem, `the short name "N\u001bJ" of the server "Never joined"`)
	testing.expect(t, contents.servers == nil, "expected nothing kept")

	message: string
	err, message = State_collectKeyBackup(&state, &contents)
	testing.expect_value(t, err, KeyBackupError.BadNames)
	testing.expect(t, strings.contains(message, problem), "expected it in what the user reads")
	testing.expect(t, strings.contains(message, "nothing was exported"), "expected the outcome")
}

// Every point an import can be cut off at. Up to the config's rename the old profile is
// whole; from there on the next start finishes the restored one. Never one's keys with the
// other's stores, also when the user edited the file in between.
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
		edited := index % 2 == 1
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
			retired := keyBackupRetiredPath(dir, next)
			defer delete(retired)
			err := os.rename(keyBackupTestJoin(dir, KEY_STORE_DIR_NAME), retired)
			assert(err == nil, "expected the old stores moved away")
		}
		if cut >= .StoresMovedIn {
			err := os.rename(staging, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
			assert(err == nil, "expected the restored stores moved in")
		}
		if edited {
			keyBackupTestEditConfig(dir)
		}

		// The next start.
		loaded := keyBackupTestLoadConfig(t, dir)
		defer Config_deinit(&loaded)
		pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0])
		if cut < .ConfigWritten {
			testing.expectf(t, loaded.private_key == bob.private_key, "%v: expected Bob", cut)
			testing.expectf(t, pin == bobPin, "%v: expected Bob's contact", cut)
			config := keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json"))
			testing.expectf(
				t,
				edited || slice.equal(config, oldConfig),
				"%v: expected the old config byte for byte",
				cut,
			)
		} else {
			testing.expectf(t, loaded.public_key == alice.public_key, "%v: expected Alice", cut)
			isLocked := len(loaded.private_key) == 0 && loaded.lockedKey == contents.lockedKey
			testing.expectf(t, isLocked, "%v: expected Alice's locked key", cut)
			testing.expectf(t, pin == alicePin, "%v: expected Alice's contact", cut)
		}
		testing.expect_value(t, loaded.restored_key_stores, "")
		accountTestExpectClean(t, dir, loaded, fmt.tprintf("%v", cut))
		written := string(keyBackupTestReadFile(keyBackupTestJoin(dir, "config.json")))
		testing.expectf(t, !strings.contains(written, "keys.import-"), "%v: still named", cut)
		keyStoreDir := keyStoreDirForProfile(dir, loaded)
		defer delete(keyStoreDir)
		testing.expect_value(t, keyStoreDir, keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
	}
}

// Deletes an entry from the profile's config.json, as a user may do by hand.
@(private = "file")
keyBackupTestEditConfig :: proc(dir: string) {
	path := keyBackupTestJoin(dir, "config.json")
	text := string(keyBackupTestReadFile(path))
	at := strings.index(text, `"voice_input_device":`)
	assert(at > 0, "expected a microphone")
	end := at + strings.index_byte(text[at:], ',') + 1
	changed := strings.concatenate({text[:at], text[end:]}, context.temp_allocator)
	assert(os.write_entire_file(path, changed) == nil, "expected the config written")
}

// What testKeyBackupInstallEveryStep does before each step of an import's writes.
@(private = "file")
StepTest :: struct {
	t:           ^testing.T, // for another client's start, else nil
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
		loaded := keyBackupTestLoadConfig(stepTest.t, stepTest.profileDir, locked = false)
		Config_deinit(&loaded)
	}
	return stepTest.failFrom >= 0 && index >= stepTest.failFrom
}

// Whose profile dir is after the next start: true for the backup's account with its contact and
// its locked key, if it has one, false for Bob with his. Anything between is a failure.
@(private = "file")
testProfileIsRestored :: proc(
	t: ^testing.T,
	dir: string,
	alice: Config,
	aliceLocked: LockedAccountKey,
	bob: Config,
	alicePin, bobPin: string,
	what: string,
	loc := #caller_location,
) -> bool {
	loaded := keyBackupTestLoadConfig(t, dir)
	defer Config_deinit(&loaded)
	pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0], loc)
	restored := loaded.public_key == alice.public_key
	owner, ownerPin, ownerLocked := alice, alicePin, aliceLocked
	if !restored {
		owner, ownerPin, ownerLocked = bob, bobPin, bob.lockedKey
	}
	testing.expectf(
		t,
		loaded.public_key == owner.public_key &&
		pin == ownerPin &&
		loaded.lockedKey == ownerLocked &&
		loaded.private_key == (ownerLocked == {} ? owner.private_key : ""),
		"%s: expected one account's keys and contacts",
		what,
		loc = loc,
	)
	accountTestExpectClean(t, dir, loaded, what, loc)
	return restored
}

// An import seen from before every step of its writes: a crash there (a copy of the profile is
// started later), a disk that fails from there on, and another client starting there on a file
// system without locks, which must not take the staging directory for an abandoned one.
@(test)
testKeyBackupInstallEveryStep :: proc(t: ^testing.T) {
	keyBackupTestEveryStep(t, {})
}

// The same with a locked account key in the backup, over an account that has a passphrase too: its
// locked key stays until the restored account has taken its place.
@(test)
testKeyBackupInstallEveryStepLocked :: proc(t: ^testing.T) {
	keyBackupTestEveryStep(t, {.Backup, .Profile})
}

@(test)
testKeyBackupInstallEveryStepIntoLocked :: proc(t: ^testing.T) {
	keyBackupTestEveryStep(t, {.Profile})
}

@(private = "file")
EveryStepLocked :: enum u8 {
	Backup,
	Profile,
}

@(private = "file")
keyBackupTestEveryStep :: proc(t: ^testing.T, locked: bit_set[EveryStepLocked;u8]) {
	root := configTestCreateTempDir(fmt.tprintf("hc84_every_step%d", transmute(u8)locked))
	defer configTestRemovePathIfExists(root)
	bobProfile :: proc(dir: string, locked: bit_set[EveryStepLocked;u8]) -> Config {
		bob := keyBackupTestProfile(dir, "Bob", "home server")
		if .Profile in locked {
			accountTestLockProfile(&bob, dir, 1_800_000_000)
		}
		return bob
	}
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME)
	collectErr, _ := keyBackupTestCollect(&contents, alice, nil, keys)
	testing.expect_value(t, collectErr, KeyBackupError.None)
	if .Backup in locked {
		contents.lockedKey = accountTestLock(alice, 1_800_000_000)
	}
	alicePin, _ := keyBackupTestStoredPin(t, aliceDir, alice.servers[0])
	aliceLocked := contents.lockedKey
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
		next, err := keyBackupInstall(contents, bob, dir, true)
		Config_deinit(&next)
		return err
	}

	crashDir := keyBackupTestJoin(root, "crash")
	crashBob := bobProfile(crashDir, locked)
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
		if testProfileIsRestored(t, dir, alice, aliceLocked, crashBob, alicePin, crashPin, what) {
			committedAt = committedAt < 0 ? step : committedAt
		} else {
			testing.expectf(t, committedAt < 0, "%s: went back", what)
		}
	}
	testing.expect(t, committedAt > 0, "expected some of the crashes after the commit")

	for step in 0 ..< steps {
		dir := keyBackupTestJoin(root, fmt.tprintf("fails%d", step))
		bob := bobProfile(dir, locked)
		defer Config_deinit(&bob)
		bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
		err = import_(&contents, bob, dir, {otherClient = -1, failFrom = step})
		what := fmt.tprintf("failure from step %d", step)
		restored := testProfileIsRestored(t, dir, alice, aliceLocked, bob, alicePin, bobPin, what)
		// What the import said is what the next start finds.
		testing.expectf(t, restored == (err == .None), "%s: %v", what, err)
		testing.expectf(t, restored == (step >= committedAt), "%s: %v", what, err)
	}

	for step in 0 ..< steps {
		dir := keyBackupTestJoin(root, fmt.tprintf("other%d", step))
		bob := bobProfile(dir, locked)
		defer Config_deinit(&bob)
		bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
		err = import_(&contents, bob, dir, {t = t, otherClient = step, failFrom = -1})
		testing.expect_value(t, err, KeyBackupError.None)
		what := fmt.tprintf("another client at step %d", step)
		// Right away, not only after the next start.
		pin, _ := keyBackupTestStoredPin(t, dir, alice.servers[0])
		testing.expectf(t, pin == alicePin, "%s: expected the restored contact", what)
		restored := testProfileIsRestored(t, dir, alice, aliceLocked, bob, alicePin, bobPin, what)
		testing.expectf(t, restored, "%s: expected the import done", what)
	}
}

// The old stores are only moved once the new config.json is on the disk, itself and its name,
// and only deleted once the move is. The restored account.dat gets its name in between.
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
		if step == .Flush && strings.has_suffix(path, "config.json") {
			append(&seen, "flush the config")
		}
		if step == .Rename && strings.has_suffix(path, "config.json") {
			append(&seen, "commit")
		}
		if step == .SyncDirectory && path == profileDir {
			retired := keyBackupTestRetired(profileDir)
			append(&seen, "sync, old stores retired" if len(retired) > 0 else "sync")
		}
		return false
	}
	next, err := keyBackupInstall(&contents, bob, dir, true)
	Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expectf(
		t,
		slice.equal(
			seen[:],
			[]string {
				"sync",
				"flush the config",
				"commit",
				"sync",
				"sync, old stores retired",
				"sync, old stores retired",
			},
		),
		"got %v",
		seen,
	)
	testing.expect_value(t, keyBackupTestRetired(dir), "")
}

// The path of the old stores an import moved away in profileDir, or "". Temp-allocated.
keyBackupTestRetired :: proc(profileDir: string) -> string {
	for name in keyBackupTestNames(profileDir) {
		if strings.has_prefix(name, KEY_BACKUP_RETIRED_PREFIX) {
			return keyBackupTestJoin(profileDir, name)
		}
	}
	return ""
}

// While the restored stores cannot be moved in, the account runs on the staging directory, and
// no start may take that for a leftover: the account would trust its contacts on first use.
@(test)
testKeyBackupKeepsNamedStaging :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_named_staging")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	alicePin, _ := keyBackupTestStoredPin(t, aliceDir, alice.servers[0])
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME)
	collectErr, _ := keyBackupTestCollect(&contents, alice, nil, keys)
	testing.expect_value(t, collectErr, KeyBackupError.None)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	// One that never committed, which every start may delete.
	abandoned := keyBackupTestJoin(dir, "keys.import-0123456789abcdef0123456789abcdef")
	assert(os.make_directory(abandoned) == nil, "expected a directory")

	// The move waits for a sync that fails after the commit; the deleting asks for its own.
	@(thread_local)
	committed, moving: bool
	committed, moving = false, false
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		committed ||= step == .Rename && strings.has_suffix(path, "config.json")
		if step != .SyncDirectory || !committed || moving {
			return false
		}
		moving = true
		return true
	}
	defer fileWriteTestHook = nil
	next, err := keyBackupInstall(&contents, bob, dir, true)
	defer Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect(t, !os.exists(abandoned), "expected the abandoned one deleted")
	staging := keyBackupTestJoin(dir, next.restored_key_stores)
	expectStaged :: proc(t: ^testing.T, dir, staging: string, config: Config, pin: string) {
		keyStoreDir := keyStoreDirForProfile(dir, config)
		defer delete(keyStoreDir)
		testing.expect_value(t, keyStoreDir, staging)
		found, _ := keyBackupTestPinIn(t, keyStoreDir, config.servers[0])
		testing.expect_value(t, found, pin)
	}
	expectStaged(t, dir, staging, next, alicePin)

	// A start with the same trouble.
	assert(os.make_directory(abandoned) == nil, "expected a directory")
	moving = false
	loaded := keyBackupTestLoadConfig(t, dir)
	testing.expect(t, !os.exists(abandoned), "expected the abandoned one deleted")
	expectStaged(t, dir, staging, loaded, alicePin)
	testing.expect_value(t, loaded.private_key, alice.private_key)
	Config_deinit(&loaded)

	fileWriteTestHook = nil
	testing.expect(
		t,
		testProfileIsRestored(t, dir, alice, {}, bob, alicePin, "", "a start without trouble"),
		"expected Alice",
	)
}

// What somebody keeps in the profile directory under a similar name is theirs: no start and no
// import deletes it, whatever a client without the lock left either.
@(test)
testKeyBackupKeepsOwnCopies :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_own_copies")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	id :: "0123456789abcdef0123456789abcdef"
	copies := []string {
		"keys.old",
		"keys.old-2026-12-24",
		"keys.old-" + id + ".bak",
		"keys.old-0123456789ABCDEF0123456789ABCDEF",
		"keys.old" + id,
		"keys.import",
		"keys.import-from-laptop",
		"keys.import-" + id + "0",
		"keys.import-0123456789abcdef0123456789abcde",
		"my keys.import-" + id,
		id,
	}
	for name in copies {
		err := os.copy_directory_all(
			keyBackupTestJoin(dir, name),
			keyBackupTestJoin(dir, KEY_STORE_DIR_NAME),
		)
		assert(err == nil, "expected a copy")
	}
	// Not a directory, so no import made it.
	file := "keys.import-ffffffffffffffffffffffffffffffff"
	assert(os.write_entire_file(keyBackupTestJoin(dir, file), "x") == nil, "expected a file")
	expectKept :: proc(t: ^testing.T, dir: string, copies: []string, file, what: string) {
		for name in copies {
			path := keyBackupTestJoin(dir, name)
			testing.expectf(
				t,
				os.exists(path) && len(keyBackupTestNames(path)) == 1,
				"%s: %s: expected it kept",
				what,
				name,
			)
		}
		testing.expectf(t, os.exists(keyBackupTestJoin(dir, file)), "%s: the file", what)
	}

	loaded := keyBackupTestLoadConfig(t, dir)
	Config_deinit(&loaded)
	expectKept(t, dir, copies, file, "a start")

	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	next, err := keyBackupInstall(&contents, bob, dir, true)
	Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	expectKept(t, dir, copies, file, "an import")
	loaded = keyBackupTestLoadConfig(t, dir)
	Config_deinit(&loaded)
	expectKept(t, dir, copies, file, "the start after an import")
}

// Without the profile lock nothing is deleted, not even what the import itself moved away; the
// next start that holds it does.
@(test)
testKeyBackupDropNeedsLock :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_drop_lock")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	abandoned := keyBackupTestJoin(dir, "keys.import-0123456789abcdef0123456789abcdef")
	assert(os.make_directory(abandoned) == nil, "expected a directory")
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	next, err := keyBackupInstall(&contents, bob, dir, false)
	Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)
	loaded := keyBackupTestLoadConfig(t, dir, locked = false)
	Config_deinit(&loaded)
	retired := keyBackupTestRetired(dir)
	testing.expect(t, len(retired) > 0, "expected the old stores kept")
	testing.expect(t, os.exists(abandoned), "expected the staging directory kept")

	loaded = keyBackupTestLoadConfig(t, dir)
	accountTestExpectClean(t, dir, loaded, "the next start")
	Config_deinit(&loaded)
}

// Old stores are deleted only when there are others in keys: without any they are all there is.
@(test)
testKeyBackupKeepsLastStores :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_last_stores")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	retired := keyBackupTestJoin(dir, "keys.old-0123456789abcdef0123456789abcdef")
	assert(os.rename(keys, retired) == nil, "expected the stores moved")
	loaded := keyBackupTestLoadConfig(t, dir)
	Config_deinit(&loaded)
	testing.expect_value(t, len(keyBackupTestNames(retired)), 1)

	assert(os.make_directory(keys) == nil, "expected a directory")
	loaded = keyBackupTestLoadConfig(t, dir)
	Config_deinit(&loaded)
	testing.expect(t, !os.exists(retired), "expected the old stores deleted")
}

// #298: a key import whose stores still have to move in keeps them while config.json, which names
// them, cannot be read. Corrected, it finishes.
@(test)
testKeyBackupStoresSurviveAnUnreadableConfig :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc298_staging")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	bobPin, _ := keyBackupTestStoredPin(t, dir, bob.servers[0])
	stagingName := "keys.import-0123456789abcdef0123456789abcdef"
	staging := keyBackupTestJoin(dir, stagingName)
	err := os.rename(keyBackupTestJoin(dir, KEY_STORE_DIR_NAME), staging)
	assert(err == nil, "expected the stores moved")
	bob.restored_key_stores = strings.clone(stagingName)
	path := keyBackupTestJoin(dir, "config.json")
	assert(writeConfigFile(path, bob), "expected it saved")
	whole := keyBackupTestReadFile(path)

	assert(os.write_entire_file(path, whole[:len(whole) - 1]) == nil, "expected it written")
	refused, configErr := keyBackupTestTryLoadConfig(t, dir)
	defer Config_deinit(&refused)
	defer ConfigError_deinit(&configErr)
	testing.expect_value(t, configErr.kind, ConfigErrorKind.Syntax)
	testing.expect_value(t, len(keyBackupTestNames(staging)), 1)
	testing.expect(
		t,
		slice.equal(keyBackupTestReadFile(path), whole[:len(whole) - 1]),
		"expected the config as it was",
	)

	assert(os.write_entire_file(path, whole) == nil, "expected it written")
	loaded := keyBackupTestLoadConfig(t, dir)
	defer Config_deinit(&loaded)
	pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0])
	testing.expect_value(t, pin, bobPin)
	testing.expect_value(t, loaded.private_key, bob.private_key)
	testing.expect(t, !os.exists(staging), "expected the stores moved in")
}

// Nothing is deleted before what made it superfluous is on the disk: a directory that cannot be
// flushed keeps the old stores and the abandoned ones for the next start.
@(test)
testKeyBackupKeepsLeftoversUnsynced :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_unsynced")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	leftovers := []string {
		keyBackupTestJoin(dir, "keys.old-0123456789abcdef0123456789abcdef"),
		keyBackupTestJoin(dir, "keys.import-ffffffffffffffffffffffffffffffff"),
		keyBackupTestJoin(dir, "cache.import-ffffffffffffffffffffffffffffffff"),
	}
	for path in leftovers {
		assert(os.make_directory(path) == nil, "expected a leftover")
	}
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .SyncDirectory
	}
	keyBackupDropLeftovers(dir, bob)
	fileWriteTestHook = nil
	for path in leftovers {
		testing.expectf(t, os.exists(path), "%s: expected it kept", path)
	}
	keyBackupDropLeftovers(dir, bob)
	for path in leftovers {
		testing.expectf(t, !os.exists(path), "%s: expected it deleted", path)
	}
}

// A committed import whose stores cannot be moved in leaves every directory with what it had: the
// place for the old stores is taken, which must not be emptied for them, or the second rename
// fails, after which the old stores are in keys again.
@(test)
testKeyBackupUnfinishedMove :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_unfinished_move")
	defer configTestRemovePathIfExists(root)
	id :: "0123456789abcdef0123456789abcdef"
	for retiredIsTaken in ([]bool{true, false}) {
		dir := keyBackupTestJoin(root, retiredIsTaken ? "taken" : "fails")
		bob := keyBackupTestProfile(dir, "Bob", "home server")
		defer Config_deinit(&bob)
		delete(bob.restored_key_stores)
		bob.restored_key_stores = strings.clone("keys.import-" + id)
		keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
		staging := keyBackupTestJoin(dir, "keys.import-" + id)
		retired := keyBackupTestJoin(dir, "keys.old-" + id)
		marked := retiredIsTaken ? []string{keys, staging, retired} : []string{keys, staging}
		for path in marked {
			if path != keys {
				assert(os.make_directory(path) == nil, "expected a directory")
			}
			mark := keyBackupTestJoin(path, "mark")
			assert(os.write_entire_file(mark, path) == nil, "expected a mark")
		}
		fileWriteTestHook = retiredIsTaken ? nil : proc(step: FileWriteStep, path: string) -> bool {
			return step == .Rename && strings.has_suffix(path, KEY_STORE_DIR_NAME)
		}
		changed := keyBackupFinishInstall(dir, &bob)
		fileWriteTestHook = nil
		testing.expect(t, !changed, "expected the import unfinished")
		testing.expect_value(t, bob.restored_key_stores, "keys.import-" + id)
		for path in marked {
			mark := keyBackupTestReadFile(keyBackupTestJoin(path, "mark"))
			testing.expectf(t, string(mark) == path, "%s: expected what it had", path)
		}
		testing.expect_value(t, os.exists(retired), retiredIsTaken)
		// Meanwhile the account runs on its own stores.
		inUse := keyStoreDirForProfile(dir, bob)
		defer delete(inUse)
		testing.expect_value(t, inUse, staging)
	}
}

// Gives the profile in dir a storage key and a cache file with mark in it (keyBackupTestCache).
keyBackupTestAddCache :: proc(dir: string, config: Config, mark: string) {
	fingerprint := config.servers[0].pinned_server_fingerprint
	cache := keyBackupTestJoin(dir, MESSAGE_CACHE_DIR_NAME, fingerprint)
	assert(os.make_directory_all(cache) == nil, "expected the cache directory")
	path := keyBackupTestJoin(cache, "d2.hcmsgs")
	assert(os.write_entire_file(path, mark) == nil, "expected a cache file")
	storageKeyPath := keyBackupTestJoin(dir, STORAGE_KEY_FILE_NAME)
	assert(os.write_entire_file(storageKeyPath, mark) == nil, "expected a storage key")
}

// What the cache of the profile in dir holds: a mark, or "" when it is empty.
keyBackupTestCache :: proc(dir: string, config: Config) -> string {
	cacheDir := messageCacheDirForProfile(dir, config)
	defer delete(cacheDir)
	if len(keyBackupTestNames(cacheDir)) == 0 {
		return ""
	}
	fingerprint := config.servers[0].pinned_server_fingerprint
	return string(keyBackupTestReadFile(keyBackupTestJoin(cacheDir, fingerprint, "d2.hcmsgs")))
}

// The cached messages (#85) go with the account they belong to, in the same step as its key
// stores, whatever happens in between; the profile's storage key stays. The same account keeps
// them.
@(test)
testKeyBackupInstallAndTheMessageCache :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc85_import_cache")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME)
	collectErr, _ := keyBackupTestCollect(&contents, alice, nil, keys)
	testing.expect_value(t, collectErr, KeyBackupError.None)
	defer fileWriteTestHook = nil

	expectOneAccount :: proc(t: ^testing.T, dir: string, alice: Config, what: string) -> bool {
		loaded := keyBackupTestLoadConfig(t, dir)
		defer Config_deinit(&loaded)
		restored := loaded.private_key == alice.private_key
		mark := keyBackupTestCache(dir, loaded)
		testing.expectf(t, mark == (restored ? "" : "Bob"), "%s: got %q", what, mark)
		names := []string {
			MESSAGE_CACHE_DIR_NAME,
			"config.json",
			KEY_STORE_DIR_NAME,
			STORAGE_KEY_FILE_NAME,
		}
		found := keyBackupTestNames(dir)
		testing.expectf(t, slice.equal(found, names), "%s: got %v", what, found)
		storageKey := keyBackupTestReadFile(keyBackupTestJoin(dir, STORAGE_KEY_FILE_NAME))
		testing.expectf(t, string(storageKey) == "Bob", "%s: expected the storage key kept", what)
		return restored
	}
	install :: proc(
		contents: ^KeyBackupContents,
		current: Config,
		dir: string,
		test: StepTest,
	) -> KeyBackupError {
		stepTest = test
		stepTest.profileDir = dir
		fileWriteTestHook = stepTestHook
		defer fileWriteTestHook = nil
		next, err := keyBackupInstall(contents, current, dir, true)
		Config_deinit(&next)
		return err
	}

	// A crash before each step.
	dir := keyBackupTestJoin(root, "crash")
	bob := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&bob)
	keyBackupTestAddCache(dir, bob, "Bob")
	snapshots := keyBackupTestJoin(root, "snapshots")
	assert(os.make_directory(snapshots) == nil, "expected a directory")
	err := install(
		&contents,
		bob,
		dir,
		{snapshots = snapshots, otherClient = -1, failFrom = -1},
	)
	testing.expect_value(t, err, KeyBackupError.None)
	steps := stepTest.steps
	committedAt := -1
	for step in 0 ..< steps {
		what := fmt.tprintf("crash before step %d", step)
		snapshot := keyBackupTestJoin(snapshots, fmt.tprintf("%d", step))
		if expectOneAccount(t, snapshot, alice, what) && committedAt < 0 {
			committedAt = step
		}
	}
	testing.expect(t, committedAt > 0 && committedAt < steps, "expected crashes on both sides")

	// And every step failing from then on.
	for step in 0 ..< steps {
		failedDir := keyBackupTestJoin(root, fmt.tprintf("fails%d", step))
		other := keyBackupTestProfile(failedDir, "Bob", "home server")
		defer Config_deinit(&other)
		keyBackupTestAddCache(failedDir, other, "Bob")
		err = install(&contents, other, failedDir, {otherClient = -1, failFrom = step})
		what := fmt.tprintf("failure from step %d", step)
		restored := expectOneAccount(t, failedDir, alice, what)
		testing.expectf(t, restored == (err == .None), "%s: %v", what, err)
	}

	// Alice's own backup over Alice's profile.
	keyBackupTestAddCache(aliceDir, alice, "Alice")
	err = install(&contents, alice, aliceDir, {otherClient = -1, failFrom = -1})
	testing.expect_value(t, err, KeyBackupError.None)
	loaded := keyBackupTestLoadConfig(t, aliceDir)
	defer Config_deinit(&loaded)
	testing.expect_value(t, keyBackupTestCache(aliceDir, loaded), "Alice")
}

// What the restored key stores say of cache files is true of the files the profile then has: of
// this computer's own for the same account, of the ones that arrived with the backup, and of none
// for another account without messages, whether or not there was a cache before.
@(test)
testKeyBackupInstallSettlesTheCacheFiles :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc85_import_cache_files")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	serverKeyHash := common.hashBytes(transmute([]u8)string("home server"))
	serverKey := cast(common.IdentityPublicKeyBytes)serverKeyHash
	file :: proc(id: int, mark: u8) -> KeyStoreCacheFile {
		return {kind = .Direct, id = id, fileID = {0 = mark}, lastSequence = u64(mark)}
	}
	for what in ([]string{"same account", "staged", "empty", "empty, no cache"}) {
		dir := aliceDir
		current := alice
		bob: Config
		defer Config_deinit(&bob)
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		aliceKeys := keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME)
		err, _ := keyBackupTestCollect(&contents, alice, nil, aliceKeys)
		testing.expect_value(t, err, KeyBackupError.None)
		clear(&contents.stores[0].cacheFiles)
		append(&contents.stores[0].cacheFiles, file(2, 20), file(3, 30), file(4, 40))
		if what != "same account" {
			dir = keyBackupTestJoin(root, what)
			bob = keyBackupTestProfile(dir, "Bob", "home server")
			current = bob
		}
		fingerprint := current.servers[0].pinned_server_fingerprint
		// This computer's own.
		keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
		store := keyStoreLoad(keyStorePath(keys, fingerprint), serverKey)
		KeyStore_setCacheFile(&store, file(2, 99))
		saved, reason := KeyStore_save(&store)
		assert(saved, reason)
		KeyStore_deinit(&store)
		if what != "empty, no cache" {
			keyBackupTestAddCache(dir, current, what)
		}
		importID := ""
		expected: []KeyStoreCacheFile
		switch what {
		case "same account":
			expected = {file(2, 99)}
		case "staged":
			// The files of 3 did not arrive.
			importID = "0123456789abcdef0123456789abcdef"
			staged := keyBackupStagedCachePath(dir, importID)
			defer delete(staged)
			server := keyBackupTestJoin(staged, fingerprint)
			assert(os.make_directory_all(server) == nil, "expected the staged directory")
			for name in ([]string{"d2.hcmsgs", "d4.hcmsgs"}) {
				staged := keyBackupTestJoin(server, name)
				assert(os.write_entire_file(staged, "Alice") == nil, "expected a staged file")
			}
			expected = {file(2, 20), file(4, 40)}
		}

		next, installErr := keyBackupInstall(&contents, current, dir, true, importID)
		defer Config_deinit(&next)
		testing.expect_value(t, installErr, KeyBackupError.None)
		loaded := keyBackupTestLoadConfig(t, dir)
		defer Config_deinit(&loaded)
		restored := keyStoreLoad(keyStorePath(keys, fingerprint), serverKey)
		defer KeyStore_deinit(&restored)
		testing.expectf(
			t,
			slice.equal(restored.cacheFiles[:], expected),
			"%s: got %v",
			what,
			restored.cacheFiles,
		)
		names := keyBackupTestNames(dir)
		hasCache := slice.contains(names, MESSAGE_CACHE_DIR_NAME)
		testing.expectf(t, hasCache == (what != "empty, no cache"), "%s: %v", what, names)
		for name in names {
			left := strings.contains(name, "import-") || strings.contains(name, "old-")
			testing.expectf(t, !left, "%s: %s is left", what, name)
		}
	}
}

// When the backups of keyBackupTestRestoreOver were made, in Unix seconds, and times on both sides.
KEY_BACKUP_TEST_MADE_AT :: 1_731_700_000
KEY_BACKUP_TEST_BEFORE :: KEY_BACKUP_TEST_MADE_AT - 1_000
KEY_BACKUP_TEST_AFTER :: KEY_BACKUP_TEST_MADE_AT + 1_000

// The key of the server that keyBackupTestProfile pins under this seed.
keyBackupTestServerKey :: proc(seed: string) -> common.IdentityPublicKeyBytes {
	hash := common.hashBytes(transmute([]u8)seed)
	return cast(common.IdentityPublicKeyBytes)hash
}

// An empty key store for the server "home server", in memory. The caller frees it.
keyBackupTestStore :: proc() -> KeyStore {
	return KeyStore {
		loaded = true,
		writable = true,
		serverPublicKey = keyBackupTestServerKey("home server"),
	}
}

// Pins an account in store as the server's answer does. Valid until the next one.
keyBackupTestPin :: proc(
	store: ^KeyStore,
	account: TestDeviceAccount,
	bundles: []common.UserKeyBundle,
	lists: [][]u8 = nil,
	verified := false,
	firstSeen: i64 = KEY_BACKUP_TEST_BEFORE,
) -> ^KeyPin {
	pin := KeyPin_init(account.userID, TestDeviceAccount_key(account), firstSeen)
	answer := KeyPin_takeKeys(&pin, store.serverPublicKey, bundles, lists, true)
	assert(!answer.refused, "expected the account's keys taken")
	pin.verified = verified
	KeyStore_setPin(store, pin)
	pinned, _ := KeyStore_pin(store, account.userID)
	return pinned
}

// Alice's backup, in which the key store is backedUp, restored over a profile in which it is now:
// Alice's own or, with overAnother, Erin's. Returns the key store that is there afterwards, read
// from the disk, and the profile's config. The caller frees both.
keyBackupTestRestoreOver :: proc(
	root, what: string,
	backedUp, now: ^KeyStore,
	overAnother := false,
) -> (
	restored: KeyStore,
	config: Config,
) {
	save :: proc(store: ^KeyStore, dir: string, config: Config) {
		assert(len(store.path) == 0, "expected a store in memory")
		keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
		store.path = keyStorePath(keys, config.servers[0].pinned_server_fingerprint)
		saved, reason := KeyStore_save(store)
		assert(saved, reason)
		delete(store.path)
		store.path = ""
	}
	dir := keyBackupTestJoin(root, what)
	alice := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&alice)
	save(backedUp, dir, alice)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	err, _ := keyBackupTestCollect(&contents, alice, nil, keys)
	assert(err == .None, fmt.tprintf("%s: expected a backup, got %v", what, err))
	contents.createdAt = KEY_BACKUP_TEST_MADE_AT

	current := alice
	erin: Config
	defer Config_deinit(&erin)
	if overAnother {
		dir = keyBackupTestJoin(root, fmt.tprintf("%s, over Erin", what))
		erin = keyBackupTestProfile(dir, "Erin", "home server")
		current = erin
	}
	save(now, dir, current)
	config, err = keyBackupInstall(&contents, current, dir, true)
	assert(err == .None, fmt.tprintf("%s: expected it restored, got %v", what, err))
	path := keyStorePath(
		keyBackupTestJoin(dir, KEY_STORE_DIR_NAME),
		config.servers[0].pinned_server_fingerprint,
	)
	restored = keyStoreLoad(path, backedUp.serverPublicKey)
	assert(restored.writable, fmt.tprintf("%s: got %s", what, restored.loadError))
	return restored, config
}

// A restore over the same account keeps what this computer has learned since the backup: its last
// sign-in number, or the client would take itself for a copy from then on, and the contacts' device
// lists, or a server could bring a removed device back. The names are the backup's, and over
// another account everything is.
@(test)
testKeyBackupKeepsWhatWasLearnedSince :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc86_import_learned")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	serverKey := keyBackupTestServerKey("home server")

	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	first := testBundleOf(bob, bob.first, serverKey, 1_600, both)
	ofPhone := testBundleOf(bob, phone, serverKey, 1_600, both)
	TestDeviceAccount_remove(&bob, phone, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)

	for what in ([]string{"this computer is ahead", "the backup is ahead", "another account"}) {
		early, late := keyBackupTestStore(), keyBackupTestStore()
		defer KeyStore_deinit(&early)
		defer KeyStore_deinit(&late)
		keyBackupTestPin(&early, bob, {first, ofPhone}, {both})
		early.signInNumber = 5
		// Later bob removed the phone, and their first computer signed for a list that the server
		// keeps back.
		pin := keyBackupTestPin(&late, bob, {first}, {both, removal})
		KeyPin_awaitLists(pin, bob.first.key, {{0 = 7}})
		late.signInNumber = 12
		backedUp, now := &early, &late
		if what == "the backup is ahead" {
			backedUp, now = now, backedUp
		}
		backedUp.signedInName = strings.clone("Alice")
		now.signedInName = strings.clone("Alicia")

		another := what == "another account"
		restored, config := keyBackupTestRestoreOver(root, what, backedUp, now, another)
		defer KeyStore_deinit(&restored)
		defer Config_deinit(&config)
		assert(
			restored.signInNumber == (another ? 5 : 12) && restored.signedInName == "Alice",
			fmt.tprintf(
				"%s: expected the later sign-in as Alice, got %d as %s",
				what,
				restored.signInNumber,
				restored.signedInName,
			),
		)
		ofBob, hasBob := KeyStore_pin(&restored, bob.userID)
		assert(hasBob, fmt.tprintf("%s: expected bob pinned", what))
		learned := !another
		assert(
			KeyPin_deviceIsKnownRemoved(ofBob^, phone.key) == learned &&
			(KeyPin_bundle(ofBob, phone.key) == nil) == learned &&
			(len(ofBob.awaited) == 1) == learned,
			fmt.tprintf(
				"%s: expected the removal and the awaited list %v, got %v, awaited %v",
				what,
				learned ? "kept" : "unknown",
				ofBob.known.devices,
				ofBob.awaited,
			),
		)
		assert(
			KeyPin_bundle(ofBob, bob.first.key) != nil,
			fmt.tprintf("%s: expected the keys of bob's first computer", what),
		)
	}
	// What that is for: the server confirmed 12 to this computer.
	device := common.SignInDevice {
		number    = 13,
		confirmed = 12,
	}
	_, isCopy := common.signInNumberToConfirm(device, 12)
	assert(!isCopy, "expected no copy with the kept number")
	_, isCopy = common.signInNumberToConfirm(device, 5)
	assert(isCopy, "expected a copy with the backup's number")
}

// Whom this computer has pinned stays pinned as here after a restore over the same account (#367):
// a contact from after the backup, one whose changed key was accepted here, and one whose changed
// key was accepted only where the backup comes from. The mark "verified" is kept from both sides,
// unless the contact may have had another key in between.
@(test)
testKeyBackupKeepsPinnedContacts :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc367_contacts")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	serverKey := keyBackupTestServerKey("home server")
	Side :: enum {
		Backup,
		Here,
	}
	// One account key for each side that has the contact pinned, or the same for both.
	Contact :: struct {
		what:     string,
		pinned:   bit_set[Side],
		sameKey:  bool,
		verified: bit_set[Side],
		newHere:  bool, // pinned here after the backup was made
		// The pin that is expected.
		from:     Side,
		mark:     bool,
	}
	BEFORE, AFTER :: false, true
	contacts := []Contact {
		{"only in the backup", {.Backup}, false, {.Backup}, BEFORE, .Backup, true},
		{"only here", {.Here}, false, {}, AFTER, .Here, false},
		{"only here, verified", {.Here}, false, {.Here}, AFTER, .Here, true},
		{"key accepted here", {.Backup, .Here}, false, {.Backup}, AFTER, .Here, false},
		{"key verified here", {.Backup, .Here}, false, {.Here}, AFTER, .Here, true},
		{"key accepted elsewhere", {.Backup, .Here}, false, {}, BEFORE, .Here, false},
		{"key verified elsewhere", {.Backup, .Here}, false, {.Backup}, BEFORE, .Here, false},
		{"the same", {.Backup, .Here}, true, {}, BEFORE, .Here, false},
		{"verified here since", {.Backup, .Here}, true, {.Here}, BEFORE, .Here, true},
		{"verified elsewhere", {.Backup, .Here}, true, {.Backup}, BEFORE, .Here, true},
		{"back at an old key", {.Backup, .Here}, true, {.Backup}, AFTER, .Here, false},
	}
	for overAnother in ([]bool{false, true}) {
		stores := [Side]KeyStore {
			.Backup = keyBackupTestStore(),
			.Here   = keyBackupTestStore(),
		}
		defer for &store in stores {
			KeyStore_deinit(&store)
		}
		keys := make([][Side]common.IdentityPublicKeyBytes, len(contacts), context.temp_allocator)
		for contact, index in contacts {
			account := testDeviceAccount(index + 2)
			for side in Side {
				if !contact.sameKey {
					account = testDeviceAccount(index + 2)
				}
				keys[index][side] = TestDeviceAccount_key(account)
				isNew := side == .Here && contact.newHere
				if side in contact.pinned {
					keyBackupTestPin(
						&stores[side],
						account,
						{testBundleOf(account, account.first, serverKey, 1_600)},
						verified = side in contact.verified,
						firstSeen = isNew ? KEY_BACKUP_TEST_AFTER : KEY_BACKUP_TEST_BEFORE,
					)
				}
			}
		}
		before := make([]string, len(contacts), context.temp_allocator)
		for _, index in contacts {
			if pin, isPinned := KeyStore_pin(&stores[.Backup], index + 2); isPinned {
				before[index] = testKeyPinText(pin)
			}
		}
		restored, config := keyBackupTestRestoreOver(
			root,
			"contacts",
			&stores[.Backup],
			&stores[.Here],
			overAnother,
		)
		defer KeyStore_deinit(&restored)
		defer Config_deinit(&config)
		for contact, index in contacts {
			pin, isPinned := KeyStore_pin(&restored, index + 2)
			if isPinned {
				isFromBackup := overAnother || contact.from == .Backup
				assert(
					(pin.restoredFrom != 0) == isFromBackup,
					fmt.tprintf("%s: got a pin from %d", contact.what, pin.restoredFrom),
				)
				if overAnother || contact.from == .Backup {
					keyBackupTestForgetOrigin(pin)
				}
			}
			if overAnother {
				assert(
					isPinned == (.Backup in contact.pinned) &&
					(!isPinned || testKeyPinText(pin) == before[index]),
					fmt.tprintf("over another account, %s: got %v", contact.what, pin),
				)
				continue
			}
			assert(isPinned, fmt.tprintf("%s: expected a pin", contact.what))
			firstSeen := contact.newHere ? KEY_BACKUP_TEST_AFTER : KEY_BACKUP_TEST_BEFORE
			assert(
				pin.known.accountKey == keys[index][contact.from] &&
				KeyPin_isVerified(pin^) == contact.mark &&
				pin.firstSeen == i64(firstSeen) &&
				len(pin.bundles) == 1,
				fmt.tprintf(
					"%s: expected the key from %v, verified %v, seen %d, got %v",
					contact.what,
					contact.from,
					contact.mark,
					firstSeen,
					pin^,
				),
			)
		}
		configTestRemovePathIfExists(keyBackupTestJoin(root, "contacts"))
	}
}

// Which of the account's computers said that a contact is verified comes back with the backup, and
// this computer keeps what it was told since. A mark for a key that was changed meanwhile does not
// come back in this way either.
@(test)
testKeyBackupKeepsWhoCompared :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_sources")
	defer configTestRemovePathIfExists(root)
	serverKey := keyBackupTestServerKey("home server")
	backup, here := keyBackupTestStore(), keyBackupTestStore()
	defer KeyStore_deinit(&backup)
	defer KeyStore_deinit(&here)
	phone := KeyPinSource {
		deviceKey  = testDevice().key,
		vouchedAt  = 1_500,
		verifiedAt = 1_550,
	}
	tablet := KeyPinSource {
		deviceKey = testDevice().key,
		vouchedAt = 1_700,
		viaCount  = 1,
	}
	tablet.via[0] = phone.deviceKey
	// 2 is only in the backup, 3 was here before it, 4 is here again since.
	for userID in 2 ..= 4 {
		account := testDeviceAccount(userID)
		bundles := []common.UserKeyBundle{testBundleOf(account, account.first, serverKey, 1_600)}
		pin := keyBackupTestPin(&backup, account, bundles, firstSeen = KEY_BACKUP_TEST_BEFORE)
		append(&pin.sources, phone)
		if userID > 2 {
			seen := i64(userID == 4 ? KEY_BACKUP_TEST_AFTER : KEY_BACKUP_TEST_BEFORE)
			pin = keyBackupTestPin(&here, account, bundles, firstSeen = seen)
			append(&pin.sources, tablet)
		}
	}
	restored, config := keyBackupTestRestoreOver(root, "sources", &backup, &here, false)
	defer KeyStore_deinit(&restored)
	defer Config_deinit(&config)
	expected := [?][]KeyPinSource{{phone}, {tablet, phone}, {tablet}}
	for sources, index in expected {
		pin, _ := KeyStore_pin(&restored, index + 2)
		testing.expectf(
			t,
			slice.equal(pin.sources[:], sources),
			"contact %d: got %v",
			index + 2,
			pin.sources[:],
		)
	}
}

// A restore answers no question about a changed key (#367), whether it was open here when the
// backup was restored, or answered only on the computer that the backup comes from: the server's
// key is still another one than the pinned one, and the user is asked.
@(test)
testKeyBackupAsksAboutAChangedKeyAgain :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc367_questions")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	serverKey := keyBackupTestServerKey("home server")
	BOB :: 2
	bob, newBob := testDeviceAccount(BOB), testDeviceAccount(BOB)
	ofBob := testBundleOf(bob, bob.first, serverKey, 1_600)
	ofNewBob := testBundleOf(newBob, newBob.first, serverKey, 1_700)

	for acceptedElsewhere in ([]bool{false, true}) {
		what := acceptedElsewhere ? "accepted elsewhere" : "open here"
		backedUp, now := keyBackupTestStore(), keyBackupTestStore()
		defer KeyStore_deinit(&backedUp)
		defer KeyStore_deinit(&now)
		if acceptedElsewhere {
			keyBackupTestPin(&backedUp, newBob, {ofNewBob}, verified = true)
		} else {
			keyBackupTestPin(&backedUp, bob, {ofBob}, verified = true)
		}
		keyBackupTestPin(&now, bob, {ofBob}, verified = true)
		restored, config := keyBackupTestRestoreOver(root, what, &backedUp, &now)
		KeyStore_deinit(&restored)
		defer Config_deinit(&config)

		state := State_initFromConfig(config)
		defer State_deinit(&state)
		delete(state.keyStoreDir)
		state.keyStoreDir = strings.clone(
			keyBackupTestJoin(root, what, KEY_STORE_DIR_NAME),
		)
		serverID := config.servers[0].id
		event := ClientTransportRuntimeEvent {
			kind     = .UserKeysReceived,
			serverID = serverID,
		}
		append(&event.userKeys, ofNewBob)
		State_applyRuntimeEvent(&state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		info := State_e2eePeerKeyInfo(&state, serverID, BOB)
		assert(
			info.state == .KeyChanged && info.hasOfferedKey && !info.canEncrypt,
			fmt.tprintf("%s: expected the user asked about bob's new key, got %v", what, info),
		)
	}
}

// A contact's encryption key from before a change does not come back with the backup (#367), which
// would let the server serve the old one again, and a later one that only the backup knows is
// taken.
@(test)
testKeyBackupKeepsLaterKeysOfContacts :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc367_keys")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	serverKey := keyBackupTestServerKey("home server")
	bob := testDeviceAccount(2)
	older := testBundleOf(bob, bob.first, serverKey, 1_600)
	newer := testBundleOf(bob, bob.first, serverKey, 1_700)

	for what in ([]string{"changed since", "changed elsewhere", "another account"}) {
		backedUp, now := keyBackupTestStore(), keyBackupTestStore()
		defer KeyStore_deinit(&backedUp)
		defer KeyStore_deinit(&now)
		elsewhere := what == "changed elsewhere"
		keyBackupTestPin(&backedUp, bob, {elsewhere ? newer : older}, verified = true)
		keyBackupTestPin(&now, bob, {elsewhere ? older : newer}, verified = true)
		another := what == "another account"
		restored, config := keyBackupTestRestoreOver(root, what, &backedUp, &now, another)
		defer KeyStore_deinit(&restored)
		defer Config_deinit(&config)
		pin, isPinned := KeyStore_pin(&restored, bob.userID)
		expected := another ? older : newer
		assert(
			isPinned &&
			KeyPin_isVerified(pin^) &&
			len(pin.bundles) == 1 &&
			pin.bundles[0].encryptionPublicKey == expected.encryptionPublicKey &&
			pin.bundles[0].createdAt == expected.createdAt,
			fmt.tprintf("%s: expected bob's other keys, got %v", what, pin),
		)
		// What the server could do with it.
		answer := KeyPin_takeKeys(pin, serverKey, {older}, nil, true)
		assert(
			answer.refused == !another,
			fmt.tprintf("%s: expected the old keys refused %v, got %v", what, !another, answer),
		)
	}
}

// The same account can have two user IDs in the two stores, when the server's database was made
// anew in between (#367). What is known of its devices counts for both, and "verified" for the one
// that has it.
@(test)
testKeyBackupKeepsAContactUnderAnotherID :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc367_ids")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	serverKey := keyBackupTestServerKey("home server")
	CAROL, BOB, NEW_BOB :: 2, 3, 4
	bob, carol := testDeviceAccount(BOB), testDeviceAccount(CAROL)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	first := testBundleOf(bob, bob.first, serverKey, 1_600, both)
	ofPhone := testBundleOf(bob, phone, serverKey, 1_600, both)
	TestDeviceAccount_remove(&bob, phone, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	ofCarol := testBundleOf(carol, carol.first, serverKey, 1_600)

	// Bob knows of the phone's removal on one side only, under the new ID or under the old one.
	// Carol has bob's old ID on the other side, or nobody has it.
	for what in ([]string{"learned here", "learned elsewhere"}) {
		backedUp, now := keyBackupTestStore(), keyBackupTestStore()
		defer KeyStore_deinit(&backedUp)
		defer KeyStore_deinit(&now)
		here := what == "learned here"
		bob.userID = BOB
		first.userId, ofPhone.userId = BOB, BOB
		if here {
			keyBackupTestPin(&backedUp, bob, {first, ofPhone}, {both}, verified = true)
		} else {
			keyBackupTestPin(&backedUp, bob, {first}, {both, removal}, verified = true)
			carol.userID, ofCarol.userId = BOB, BOB
			keyBackupTestPin(&now, carol, {ofCarol})
		}
		bob.userID = NEW_BOB
		first.userId, ofPhone.userId = NEW_BOB, NEW_BOB
		if here {
			keyBackupTestPin(&now, bob, {first}, {both, removal})
		} else {
			keyBackupTestPin(&now, bob, {first, ofPhone}, {both})
		}
		restored, config := keyBackupTestRestoreOver(root, what, &backedUp, &now)
		defer KeyStore_deinit(&restored)
		defer Config_deinit(&config)
		assert(len(restored.pins) == 2, fmt.tprintf("%s: expected two pins", what))
		old, _ := KeyStore_pin(&restored, BOB)
		new, _ := KeyStore_pin(&restored, NEW_BOB)
		assert(
			!KeyPin_isVerified(new^) && KeyPin_deviceIsKnownRemoved(new^, phone.key),
			fmt.tprintf("%s: expected the removal under the new ID, got %v", what, new^),
		)
		if here {
			assert(
				KeyPin_isVerified(old^) && KeyPin_deviceIsKnownRemoved(old^, phone.key),
				fmt.tprintf("%s: expected the removal under the old ID, got %v", what, old^),
			)
		} else {
			assert(
				old.known.accountKey == TestDeviceAccount_key(carol) &&
				!KeyPin_isVerified(old^),
				fmt.tprintf("%s: expected carol under the old ID, got %v", what, old^),
			)
		}
	}
}

// The member logs go on from the later head (#367), or the server could serve a list from before a
// removal. Two heads of one version that differ are a fork, and no log is good for the room any
// more (testRoomLogDetectsForksRollbacksAndKeySwaps).
@(test)
testKeyBackupKeepsRoomHeads :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc367_heads")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	Head :: common.RoomLogHead
	NONE :: Head{}
	a, b, forked: common.RoomLogHash
	a[0], b[0] = 1, 2
	Room :: struct {
		what:                   string,
		backedUp, here, wanted: Head,
	}
	rooms := []Room {
		{"later here", {3, a}, {8, b}, {8, b}},
		{"later in the backup", {8, a}, {3, b}, {8, a}},
		{"only here", NONE, {4, b}, {4, b}},
		{"only in the backup", {4, a}, NONE, {4, a}},
		{"the same", {5, a}, {5, a}, {5, a}},
		{"a fork", {5, a}, {5, b}, {5, forked}},
		{"a fork known here", {9, a}, {5, forked}, {9, forked}},
		{"a fork known in the backup", {5, forked}, {9, b}, {9, forked}},
	}
	for overAnother in ([]bool{false, true}) {
		backedUp, now := keyBackupTestStore(), keyBackupTestStore()
		defer KeyStore_deinit(&backedUp)
		defer KeyStore_deinit(&now)
		for room, index in rooms {
			if room.backedUp != NONE {
				KeyStore_setRoomHead(&backedUp, index + 1, room.backedUp)
			}
			if room.here != NONE {
				KeyStore_setRoomHead(&now, index + 1, room.here)
			}
		}
		restored, config := keyBackupTestRestoreOver(root, "heads", &backedUp, &now, overAnother)
		defer KeyStore_deinit(&restored)
		defer Config_deinit(&config)
		for room, index in rooms {
			head := KeyStore_roomHead(restored, index + 1)
			wanted := overAnother ? room.backedUp : room.wanted
			assert(
				head == wanted,
				fmt.tprintf(
					"%s, over another account %v: expected %v, got %v",
					room.what,
					overAnother,
					wanted,
					head,
				),
			)
		}
		configTestRemovePathIfExists(keyBackupTestJoin(root, "heads"))
	}
}

// A conversation that is encrypted on either side stays so (#367): otherwise the server could show
// a message without encryption in it as if nothing were wrong.
@(test)
testKeyBackupKeepsEncryptedConversations :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc367_conversations")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	for overAnother in ([]bool{false, true}) {
		backedUp, now := keyBackupTestStore(), keyBackupTestStore()
		defer KeyStore_deinit(&backedUp)
		defer KeyStore_deinit(&now)
		KeyStore_markConversationEncrypted(&backedUp, 2)
		KeyStore_markConversationEncrypted(&backedUp, 3)
		KeyStore_markConversationEncrypted(&now, 3)
		KeyStore_markConversationEncrypted(&now, 4)
		restored, config := keyBackupTestRestoreOver(root, "marks", &backedUp, &now, overAnother)
		defer KeyStore_deinit(&restored)
		defer Config_deinit(&config)
		for peer in 2 ..= 4 {
			assert(
				KeyStore_conversationEncrypted(restored, peer) == (peer < 4 || !overAnother),
				fmt.tprintf("over another account %v: conversation %d", overAnother, peer),
			)
		}
		assert(
			len(restored.directConversations) == (overAnother ? 2 : 3),
			"expected every conversation once",
		)
		configTestRemovePathIfExists(keyBackupTestJoin(root, "marks"))
	}
}

// How far the messages are fetched (#85 F2) is never the backup's to say: over the same account
// this computer's own stays, also when the backup was further, and over another account nothing is
// left. A backup that says something of it all the same is not believed either.
@(test)
testKeyBackupBringsNoCursor :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc85_restore_cursor")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	fill :: proc(store: ^KeyStore, cursor: int, history: u8) {
		KeyStore_setCacheFile(
			store,
			{
				kind = .Direct,
				id = 2,
				fileID = MessageCacheFileID(history),
				lastSequence = 9,
				cursor = cursor,
				mark = cursor - 1,
			},
		)
		store.sync.historyID = common.HistoryID(history)
		store.sync.directCursor = cursor
		store.sync.signedInSeconds = i64(cursor) * 10
		append(
			&store.sync.seen,
			KeyStoreSeen{kind = .Direct, id = 2, changeID = cursor + 1, atSeconds = 5},
		)
	}
	// Not in the backup in the first place, only which files there are.
	{
		store := keyBackupTestStore()
		defer KeyStore_deinit(&store)
		fill(&store, 500, 0x11)
		store.cacheFiles[0].syncAgain = true
		backup := KeyStore_cloneForBackup(store)
		defer KeyStore_deinit(&backup)
		testing.expect(
			t,
			slice.equal(
				backup.cacheFiles[:],
				[]KeyStoreCacheFile {
					{
						kind = .Direct,
						id = 2,
						fileID = MessageCacheFileID(0x11),
						lastSequence = 9,
					},
				},
			),
			"expected a backup without a cursor or a mark",
		)
		testing.expect_value(t, backup.sync.historyID, common.HistoryID{})
		testing.expect_value(t, backup.sync.directCursor, 0)
		testing.expect_value(t, backup.sync.signedInSeconds, 0)
		testing.expect_value(t, len(backup.sync.seen), 0)
	}
	for overAnother in ([]bool{false, true}) {
		for backedUpAt in ([]int{500, 50}) {
			backedUp, now := keyBackupTestStore(), keyBackupTestStore()
			defer KeyStore_deinit(&backedUp)
			defer KeyStore_deinit(&now)
			fill(&backedUp, backedUpAt, 0x11)
			fill(&now, 100, 0x22)
			restored, config := keyBackupTestRestoreOver(
				root,
				"cursor",
				&backedUp,
				&now,
				overAnother,
			)
			defer KeyStore_deinit(&restored)
			defer Config_deinit(&config)
			if overAnother {
				testing.expect_value(t, restored.sync.historyID, common.HistoryID{})
				testing.expect_value(t, restored.sync.directCursor, 0)
				testing.expect_value(t, restored.sync.signedInSeconds, 0)
				testing.expect_value(t, len(restored.sync.seen), 0)
				testing.expect_value(t, len(restored.cacheFiles), 0)
			} else {
				testing.expect_value(t, restored.sync.historyID, now.sync.historyID)
				testing.expect_value(t, restored.sync.directCursor, 100)
				testing.expect_value(t, restored.sync.signedInSeconds, 1000)
				testing.expect(t, slice.equal(restored.sync.seen[:], now.sync.seen[:]))
				testing.expect(t, slice.equal(restored.cacheFiles[:], now.cacheFiles[:]))
			}
			configTestRemovePathIfExists(keyBackupTestJoin(root, "cursor"))
			configTestRemovePathIfExists(keyBackupTestJoin(root, "cursor, over Erin"))
		}
	}

	// The staged files of a backup that names cursors: only the files count.
	dir := keyBackupTestJoin(root, "staged")
	alice := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&alice)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	err, _ := keyBackupTestCollect(&contents, alice, nil, keys)
	testing.expect_value(t, err, KeyBackupError.None)
	fill(&contents.stores[0], 500, 0x11)
	bobDir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(bobDir, "Bob", "home server")
	defer Config_deinit(&bob)
	fingerprint := bob.servers[0].pinned_server_fingerprint
	importID := "0123456789abcdef0123456789abcdef"
	staged := keyBackupStagedCachePath(bobDir, importID)
	defer delete(staged)
	server := keyBackupTestJoin(staged, fingerprint)
	assert(os.make_directory_all(server) == nil, "expected the staged directory")
	written := os.write_entire_file(keyBackupTestJoin(server, "d2.hcmsgs"), "Alice")
	assert(written == nil, "expected a staged file")
	next, installErr := keyBackupInstall(&contents, bob, bobDir, true, importID)
	defer Config_deinit(&next)
	testing.expect_value(t, installErr, KeyBackupError.None)
	path := keyStorePath(keyBackupTestJoin(bobDir, KEY_STORE_DIR_NAME), fingerprint)
	restored := keyStoreLoad(path, keyBackupTestServerKey("home server"))
	defer KeyStore_deinit(&restored)
	testing.expect_value(t, restored.sync.historyID, common.HistoryID{})
	testing.expect_value(t, restored.sync.directCursor, 0)
	testing.expect_value(t, len(restored.sync.seen), 0)
	expected := KeyStoreCacheFile {
		kind         = .Direct,
		id           = 2,
		fileID       = MessageCacheFileID(0x11),
		lastSequence = 9,
	}
	testing.expectf(
		t,
		slice.equal(restored.cacheFiles[:], []KeyStoreCacheFile{expected}),
		"got %v",
		restored.cacheFiles,
	)
}

// Without messages a backup says nothing of the cache files it does not have.
@(test)
testKeyBackupLeavesOutTheCacheFiles :: proc(t: ^testing.T) {
	encode :: proc(contents: ^KeyBackupContents, hasMessages: bool) -> []u8 {
		data := make([dynamic]u8, context.temp_allocator)
		err := keyBackupEncodeContents(&data, contents, hasMessages)
		assert(err == .None, "expected it encoded")
		return data[:len(data) - 1] // Without the byte that says whether there are messages
	}
	defer free_all(context.temp_allocator)
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	clear(&contents.stores[0].cacheFiles)
	without := encode(&contents, false)
	append(
		&contents.stores[0].cacheFiles,
		KeyStoreCacheFile{kind = .Room, id = 5, fileID = {0 = 1}, lastSequence = 7},
	)
	testing.expect(
		t,
		slice.equal(encode(&contents, false), without),
		"expected nothing of the files without messages",
	)
	testing.expect(
		t,
		!slice.equal(encode(&contents, true), without),
		"expected the files with messages",
	)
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
		loaded := keyBackupTestLoadConfig(t, dir)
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
	next, err := keyBackupInstall(&contents, bob, dir, true)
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
	next, err = keyBackupInstall(&contents, bob, keyBackupTestJoin(root, "missing"), true)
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
		keyBackupTestWriteFile(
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
		keyBackupTestWriteFile(&contents, "too short", KEY_BACKUP_TEST_PARAMETERS, path),
		KeyBackupError.PassphraseTooShort,
	)
	testing.expect_value(
		t,
		keyBackupTestWriteFile(
			&contents,
			KEY_BACKUP_TEST_PASSPHRASE,
			KEY_BACKUP_TEST_PARAMETERS,
			root,
		),
		KeyBackupError.WriteFailed,
	)
	fileWriteTestHook = nil
	testing.expect_value(
		t,
		keyBackupTestWriteFile(
			&contents,
			KEY_BACKUP_TEST_PASSPHRASE,
			KEY_BACKUP_TEST_PARAMETERS,
			path,
		),
		KeyBackupError.None,
	)
	testing.expect_value(t, len(keyBackupTestNames(root)), 1)
}

// What a killed export left in the folder goes with the next one that works, once it is old
// enough not to be another HayChat's. A profile's own old names mean nothing here.
@(test)
testKeyBackupExportLeftovers :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_export_leftovers")
	defer configTestRemovePathIfExists(root)
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	Leftover :: struct {
		name:    string,
		age:     time.Duration,
		deleted: bool,
	}
	day :: 24 * time.Hour
	files := []Leftover {
		{"haychat-0123456789abcdef0123456789abcdef.tmp", day + time.Hour, true},
		{"haychat-1123456789abcdef0123456789abcdef.tmp", day - time.Hour, false},
		{"haychat-2123456789abcdef0123456789abcdef.tmp", 0, false},
		{"haychat-3123456789abcdef0123456789abcdef.tmp", -day, false}, // a clock that is off
		{"haychat-keys-2026-12-24.hckeys", 40 * day, false},
		{"haychat-notes.tmp", 40 * day, false},
		{"haychat-0123456789abcdef0123456789abcdef.tmp.bak", 40 * day, false},
		{"config.json.tmp", 40 * day, false},
	}
	for file in files {
		path := keyBackupTestJoin(root, file.name)
		assert(os.write_entire_file(path, "x") == nil, "expected a file")
		at := time.time_add(time.now(), -file.age)
		assert(os.change_times(path, at, at) == nil, "expected its time set")
	}
	write :: proc(contents: ^KeyBackupContents, root: string) -> KeyBackupError {
		path := keyBackupTestJoin(root, "new.hckeys")
		parameters := KEY_BACKUP_TEST_PARAMETERS
		return keyBackupTestWriteFile(contents, KEY_BACKUP_TEST_PASSPHRASE, parameters, path)
	}

	// An export that fails deletes nothing: the leftover may be the only whole backup there is.
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write
	}
	defer fileWriteTestHook = nil
	testing.expect_value(t, write(&contents, root), KeyBackupError.WriteFailed)
	testing.expect_value(t, len(keyBackupTestNames(root)), len(files))

	fileWriteTestHook = nil
	testing.expect_value(t, write(&contents, root), KeyBackupError.None)
	for file in files {
		there := os.exists(keyBackupTestJoin(root, file.name))
		testing.expectf(t, there != file.deleted, "%s, %v old", file.name, file.age)
	}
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

// What an import reads: only a regular file of a sane size, or it says whose file it is.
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
	assert(os.truncate(file, KEY_BACKUP_BLOCK_MAX_BYTES + 1) == nil, "expected it grown")
	testing.expect_value(t, read(large, &contents), KeyBackupError.NotABackup)
	header := keyBackupWriteHeader(
		{parameters = KEY_BACKUP_TEST_PARAMETERS, blockLength = KEY_BACKUP_BLOCK_MAX_BYTES + 1},
	)
	os.write_at(file, header[:], 0)
	testing.expect_value(t, read(large, &contents), KeyBackupError.BadParameters)
	// Version 1 has only its size to go by.
	header[8] = 1
	os.write_at(file, header[:], 0)
	testing.expect_value(t, read(large, &contents), KeyBackupError.TooLarge)
	// A newer client's backup may be larger, and is told by its version whatever its size.
	header[8] = KEY_BACKUP_VERSION + 1
	os.write_at(file, header[:], 0)
	testing.expect_value(t, read(large, &contents), KeyBackupError.NewerVersion)
	os.close(file)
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
	identity := pictureIdentity({0 = 2})
	Server_setPicturePerson(&current.servers[0], 2, identity, true)
	Server_setPictureRoom(&current.servers[0], 9, true)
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
		// Whom that account wrote to is nothing to another one (#142).
		testing.expect_value(t, len(next.servers[0].picture_people), 0)
		testing.expect_value(t, len(next.servers[0].picture_rooms), 0)
	}

	delete(current.public_key)
	current.public_key = strings.clone(next.public_key)
	same, sameErr := keyBackupMakeConfig(&contents, current)
	defer Config_deinit(&same)
	testing.expect_value(t, sameErr, KeyBackupError.None)
	if testing.expect_value(t, len(same.servers), 2) {
		testing.expect_value(t, Server_picturePerson(same.servers[0], 2, identity), true)
		testing.expect(t, Server_pictureRoom(same.servers[0], 9), "expected the room's choice kept")
		testing.expect_value(t, len(same.servers[1].picture_people), 0)
	}
}

// #307: entries of the config that this version does not know may be keys of its account. An import
// keeps them for the same account, a server's only next to the same pinned key, and drops them all
// for another one.
@(test)
testKeyBackupUnknownEntries :: proc(t: ^testing.T) {
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	made, madeErr := keyBackupMakeConfig(&contents, {})
	defer Config_deinit(&made)
	testing.expect_value(t, madeErr, KeyBackupError.None)
	keyHex := common.identityPublicKeyToHex(contents.servers[0].pinnedKey)
	defer delete(keyHex)
	otherKey := strings.repeat("5e", 32, context.temp_allocator)
	Case :: struct {
		what:                   string,
		account:                string,
		pin:                    string,
		keepsTop, keepsServers: bool,
	}
	for entry in ([]Case {
			{"the same account", made.public_key, keyHex, true, true},
			{"the same account in capitals",
				strings.to_upper(made.public_key, context.temp_allocator), keyHex, true, true},
			{"another key on the server", made.public_key, otherKey, true, false},
			{"another account", otherKey, keyHex, false, false},
			{"a profile without an account", "", keyHex, false, false},
		}) {
		current := testConfigWithServers({Server{id = 6, name = "Old", host = "old", port = 1}})
		defer Config_deinit(&current)
		delete(current.public_key)
		current.public_key = strings.clone(entry.account)
		current.unknown = strings.clone(`"later":"top"`)
		Server_setPins(&current.servers[0], entry.pin, "")
		current.servers[0].unknown = strings.clone(`"later":"server"`)
		next, err := keyBackupMakeConfig(&contents, current)
		defer Config_deinit(&next)
		testing.expect_value(t, err, KeyBackupError.None)
		testing.expect(
			t,
			next.unknown == (entry.keepsTop ? `"later":"top"` : "") &&
			len(next.servers) == 2 &&
			next.servers[0].unknown == (entry.keepsServers ? `"later":"server"` : "") &&
			next.servers[1].unknown == "",
			fmt.tprintf("%s: got %s and %v", entry.what, next.unknown, next.servers),
		)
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
		collectErr, _ := keyBackupTestCollect(
			&contents,
			alice,
			nil,
			keyBackupTestJoin(aliceDir, KEY_STORE_DIR_NAME),
		)
		testing.expect_value(t, collectErr, KeyBackupError.None)
		testing.expect_value(
			t,
			keyBackupTestWriteFile(&contents, passphrase, KEY_BACKUP_TEST_PARAMETERS, file),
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
		next, err := keyBackupInstall(&contents, bob, bobDir, true)
		testing.expect_value(t, err, KeyBackupError.None)
		Config_deinit(&next)
		KeyBackupContents_deinit(&contents)
	}
	testing.expect(t, recorder.frees > 50, "expected the recorder to see the frees")
	testing.expect_value(t, len(recorder.leaked), 0)
}
