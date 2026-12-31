package client

import "../common"
import "core:bytes"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// The account key of a profile in a test, also of a locked one whose passphrase is
// KEY_BACKUP_TEST_PASSPHRASE.
accountTestKey :: proc(config: Config) -> (privateKey: common.IdentityPrivateKeyBytes) {
	ok: bool
	if privateKey, ok = Config_accountPrivateKey(config); ok {
		return
	}
	accountKey, _ := common.identityPublicKeyFromHex(config.public_key)
	err := openLockedAccountKey(
		config.lockedKey,
		accountKey,
		KEY_BACKUP_TEST_PASSPHRASE,
		&privateKey,
	)
	assert(err == .None, fmt.tprintf("expected the account key opened, got %v", err))
	return
}

// The account key locked with KEY_BACKUP_TEST_PASSPHRASE, or another one.
accountTestLock :: proc(
	config: Config,
	lockedAt: u64,
	passphrase := KEY_BACKUP_TEST_PASSPHRASE,
) -> LockedAccountKey {
	privateKey := accountTestKey(config)
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	locked, err := lockAccountKey(&privateKey, passphrase, lockedAt, KEY_BACKUP_TEST_PARAMETERS)
	assert(err == .None, fmt.tprintf("expected the account key locked, got %v", err))
	return locked
}

// Signs a locked key that was changed by hand again, as somebody with the account key can.
accountTestSignLock :: proc(privateKey: common.IdentityPrivateKeyBytes, locked: ^LockedAccountKey) {
	publicKey, keyOK := common.identityPublicKeyFromPrivateKey(privateKey)
	assert(keyOK, "expected an account key")
	signed := make([dynamic]u8, context.temp_allocator)
	append(&signed, "haychat-account-lock-sig-v1")
	append(&signed, ..publicKey[:])
	append(&signed, ..locked[:112])
	signature, ok := common.signBytes(privateKey, signed[:])
	assert(ok, "expected a signature")
	copy(locked[112:], signature[:])
}

// Gives the profile in dir a passphrase, with every step done: account.dat, a key of this
// computer's own, and no account key in config.json.
accountTestLockProfile :: proc(config: ^Config, dir: string, lockedAt: u64) {
	config.lockedKey = accountTestLock(config^, lockedAt)
	Config_ensureDeviceList(config, lockedAt)
	err := Config_leaveAccountKey(config, lockedAt)
	assert(err == .None, fmt.tprintf("expected a device of its own, got %v", err))
	assert(Config_dropAccountKey(config, lockedAt), "expected the account key dropped")
	if len(dir) > 0 {
		assert(accountFileSave(dir, config^), "expected account.dat written")
		path := keyBackupTestJoin(dir, "config.json")
		assert(writeConfigFile(path, config^, {.Flush}), "expected the config written")
	}
}

// Whether there is nothing else in the profile's directory than what a profile without messages
// has: no staging directory, no temporary file, no old copy.
accountTestExpectClean :: proc(
	t: ^testing.T,
	dir: string,
	config: Config,
	what := "",
	loc := #caller_location,
) {
	names := keyBackupTestNames(dir)
	expected := []string{ACCOUNT_FILE_NAME, "config.json", KEY_STORE_DIR_NAME}
	if config.lockedKey == {} {
		expected = expected[1:]
	}
	testing.expectf(
		t,
		slice.equal(names, expected),
		"%s: something is left behind: %v",
		what,
		names,
		loc = loc,
	)
}

// The profile of a test in dir: an account with a device list, not locked. The caller frees it.
accountTestProfile :: proc(dir: string) -> Config {
	config := keyBackupTestProfile(dir, "Alice", "home server")
	Config_ensureDeviceList(&config, 1_700_000_000)
	path := keyBackupTestJoin(dir, "config.json")
	assert(writeConfigFile(path, config), "expected the config written")
	return config
}

// Another computer of the account that the user knows of.
accountTestAddDevice :: proc(config: ^Config, device: common.DevicePublicKeyBytes, now: u64) {
	known, _ := Config_deviceLists(config^)
	defer common.KnownDeviceLists_deinit(&known)
	key := accountTestKey(config^)
	assert(common.addDevice(&known.devices, device, now) == .None, "expected a device added")
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size, err := common.signDeviceList(key, now, known.devices[:], buffer[:])
	assert(err == .None, "expected a signed list")
	learned, ok := Config_learnDeviceLists(config, {buffer[:size]}, now)
	assert(ok && learned.changed, "expected the list learned")
	Config_knowDevice(config, device)
}

// The bytes are the ones that account_file.odin describes, and nothing else is read as one.
@(test)
testAccountFileFormat :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_account_file")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	defer Config_deinit(&config)
	path := keyBackupTestJoin(dir, ACCOUNT_FILE_NAME)
	testing.expect(t, accountFileEncode(config) == nil, "expected no file without a passphrase")
	testing.expect(t, !accountFileSave(dir, config), "expected nothing written")
	testing.expect_value(t, accountFileCheck(dir, config), AccountFileState.None)

	config.lockedKey = accountTestLock(config, 1_800_000_000)
	testing.expect(t, accountFileSave(dir, config), "expected it written")
	testing.expect(t, accountFileIsCurrent(dir, config), "expected it as the config has it")
	when ODIN_OS == .Linux {
		info, _ := os.stat(path, context.temp_allocator)
		testing.expect_value(t, info.mode, os.perm(0o600))
	}
	data := keyBackupTestReadFile(path)
	lists := Config_deviceListBytes(config)
	accountKey, _ := common.identityPublicKeyFromHex(config.public_key)
	lockedKey := config.lockedKey
	expected := slice.concatenate(
		[][]u8 {
			transmute([]u8)string("HCACCDAT"),
			{1, 0, 0, 0},
			accountKey[:],
			lockedKey[:],
			{1, u8(len(lists[0])), u8(len(lists[0]) >> 8)},
			lists[0],
		},
		context.temp_allocator,
	)
	testing.expect(t, slice.equal(data, expected), "expected the bytes of the format")
	key := accountTestKey(config)
	testing.expect(t, !bytes.contains(data, key[:]), "expected the account key only locked")

	// Cut off anywhere, longer, or with any byte changed it is not one. A changed list is still a
	// file: whoever takes the lists checks their signatures.
	for length in 0 ..< len(data) {
		assert(os.write_entire_file(path, data[:length]) == nil, "expected it cut")
		testing.expect_value(t, accountFileCheck(dir, config), AccountFileState.Unreadable)
	}
	longer := slice.concatenate([][]u8{data, {0}}, context.temp_allocator)
	assert(os.write_entire_file(path, longer) == nil, "expected it longer")
	testing.expect_value(t, accountFileCheck(dir, config), AccountFileState.Unreadable)
	for index in 0 ..< 223 {
		changed := slice.clone(data, context.temp_allocator)
		changed[index] ~= 1
		assert(os.write_entire_file(path, changed) == nil, "expected it changed")
		testing.expectf(t, accountFileCheck(dir, config) == .Unreadable, "byte %d", index)
	}
	testing.expect(t, !accountFileIsCurrent(dir, config), "expected it seen")
	os.remove(path)
	assert(os.make_directory(path) == nil, "expected a directory")
	testing.expect_value(t, accountFileCheck(dir, config), AccountFileState.Unreadable)
}

// What is in the way is never overwritten: another account's file, and one that cannot be read.
@(test)
testAccountFileKeepsWhatIsNotItsOwn :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_account_other")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	defer Config_deinit(&config)
	config.lockedKey = accountTestLock(config, 1_800_000_000)
	bob := keyBackupTestProfile(keyBackupTestJoin(root, "bob"), "Bob", "home server")
	defer Config_deinit(&bob)
	bob.lockedKey = accountTestLock(bob, 1_900_000_000)
	path := keyBackupTestJoin(dir, ACCOUNT_FILE_NAME)
	for other, index in ([][]u8{accountFileEncode(bob), transmute([]u8)string("HCACCDAT, but")}) {
		assert(os.write_entire_file(path, other) == nil, "expected the other file")
		copied := Config_clone(config)
		defer Config_deinit(&copied)
		copied.lockedKey = {}
		state, changed := accountFileLoad(dir, &copied, 1_800_000_000)
		testing.expect_value(t, state, index == 0 ? AccountFileState.OtherAccount : .Unreadable)
		testing.expect(t, !changed && copied.lockedKey == {}, "expected nothing of it taken")
		testing.expect(t, accountFileSave(dir, config), "expected the own one written")
		testing.expect(t, accountFileIsCurrent(dir, config), "expected the own one")
		kept := 0
		for name in keyBackupTestNames(dir) {
			if strings.has_prefix(name, "account.dat.kept-") {
				kept += 1
				found := keyBackupTestReadFile(keyBackupTestJoin(dir, name))
				testing.expect(t, slice.equal(found, other), "expected the other one as it was")
				os.remove(keyBackupTestJoin(dir, name))
			}
		}
		testing.expect_value(t, kept, 1)
	}
}

// A write that fails at any step leaves the old locked key, which still opens, and no other file.
// Only the new one is there after a write that worked: the old one can open nothing any more.
@(test)
testAccountFileIsNeverHalf :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_account_steps")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	defer Config_deinit(&config)
	config.lockedKey = accountTestLock(config, 1_800_000_000)
	assert(accountFileSave(dir, config), "expected the first one written")
	path := keyBackupTestJoin(dir, ACCOUNT_FILE_NAME)
	before := keyBackupTestReadFile(path)
	config.lockedKey = accountTestLock(config, 1_800_000_100, "another passphrase")
	defer fileWriteTestHook = nil
	@(thread_local)
	failing: FileWriteStep
	for step in ([]FileWriteStep{.Create, .Mode, .Write, .Flush, .Rename}) {
		failing = step
		fileWriteTestHook = proc(step: FileWriteStep, _: string) -> bool {
			return step == failing
		}
		testing.expectf(t, !accountFileSave(dir, config), "%v: expected it to say so", step)
		fileWriteTestHook = nil
		testing.expectf(t, slice.equal(keyBackupTestReadFile(path), before), "%v", step)
		accountTestExpectClean(t, dir, config, fmt.tprintf("%v", step))
	}
	testing.expect(t, accountFileSave(dir, config), "expected it written")
	accountTestExpectClean(t, dir, config, "a new passphrase")
	oldKey := before[44:220]
	for name in ([]string{ACCOUNT_FILE_NAME, "config.json"}) {
		found := keyBackupTestReadFile(keyBackupTestJoin(dir, name))
		testing.expect(t, !bytes.contains(found, oldKey), "expected the old locked key gone")
	}
}

// A locked profile starts with what is in both files. A config.json that somebody put back does
// not bring back a removed computer, and a profile without its account.dat works on.
@(test)
testALockedProfileStarts :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_account_start")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	defer Config_deinit(&config)
	phone := testDevice()
	accountTestAddDevice(&config, phone.key, 1_750_000_000)
	accountTestLockProfile(&config, dir, 1_800_000_000)
	key := accountTestKey(config)
	keyHex := common.identityPrivateKeyToHex(key)
	defer delete(keyHex)
	for name in ([]string{ACCOUNT_FILE_NAME, "config.json"}) {
		found := keyBackupTestReadFile(keyBackupTestJoin(dir, name))
		testing.expectf(t, !bytes.contains(found, key[:]), "%s has the account key", name)
		testing.expectf(t, !strings.contains(string(found), keyHex), "%s has it in hex", name)
	}

	loaded := keyBackupTestLoadConfig(t, dir)
	testing.expect(t, Config_isLocked(loaded) && Config_hasPassphrase(loaded), "expected it locked")
	testing.expect(t, loaded.lockedKey == config.lockedKey, "expected the locked key")
	testing.expect(t, loaded.device.publicKey == config.device.publicKey, "expected its own key")
	testing.expect_value(t, loaded.public_key, config.public_key)
	testing.expect(t, !Config_canSignLists(loaded), "expected nothing signed without the user")
	Config_deinit(&loaded)

	// config.json from before the phone was removed.
	path := keyBackupTestJoin(dir, "config.json")
	older := keyBackupTestReadFile(path)
	Config_openAccountKey(&config, &key)
	err := Config_removeDevice(&config, phone.key, 1_850_000_000)
	Config_closeAccountKey(&config)
	testing.expect_value(t, err, common.DeviceListError.None)
	assert(accountFileSave(dir, config) && writeConfigFile(path, config), "expected both written")
	assert(os.write_entire_file(path, older) == nil, "expected the old config.json put back")
	loaded = keyBackupTestLoadConfig(t, dir)
	known, _ := Config_deviceLists(loaded)
	removed := false
	for device in known.devices {
		removed ||= device.deviceKey == phone.key && device.removedAt != 0
	}
	common.KnownDeviceLists_deinit(&known)
	testing.expect(t, removed, "expected the phone still removed")
	testing.expect(
		t,
		loaded.encryption_public_key != config.encryption_public_key &&
		len(loaded.older_encryption_keys) > 0,
		"expected a new encryption key with that",
	)
	Config_deinit(&loaded)
	saved := string(keyBackupTestReadFile(path))

	// Without account.dat: the account is the same, and says that its key is missing.
	os.remove(keyBackupTestJoin(dir, ACCOUNT_FILE_NAME))
	loaded = keyBackupTestLoadConfig(t, dir)
	defer Config_deinit(&loaded)
	testing.expect_value(t, loaded.public_key, config.public_key)
	testing.expect(t, Config_isLocked(loaded) && loaded.lockedKey == {}, "expected it missing")
	testing.expect_value(t, string(keyBackupTestReadFile(path)), saved)
}

// A config.json that says it is locked, but is not whole, is an error like any other half account:
// no new account is made. So does one without the entry that says it is locked.
@(test)
testALockedProfileThatIsNotWhole :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_account_half")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := accountTestProfile(dir)
	defer Config_deinit(&config)
	accountTestLockProfile(&config, dir, 1_800_000_000)
	path := keyBackupTestJoin(dir, "config.json")
	Case :: struct {
		what: string,
		kind: ConfigErrorKind,
		name: string,
		edit: proc(config: ^Config),
	}
	for entry in ([]Case {
			{"no entry that says so", .KeyMissing, "public_key", proc(config: ^Config) {
					config.account_key_locked = false
				}},
			{"no key of its own", .KeyMissing, "account_key_locked", proc(config: ^Config) {
					common.wipeAndDeleteString(&config.device_private_key)
				}},
			{"no public key", .KeyMissing, "account_key_locked", proc(config: ^Config) {
					delete(config.public_key)
					config.public_key = ""
				}},
			{"another account's key", .KeyMismatch, "encryption_key_signature", proc(config: ^Config) {
					_, other, _ := common.generateIdentityKeyPair()
					delete(config.public_key)
					config.public_key = common.identityPublicKeyToHex(other)
				}},
		}) {
		edited := Config_clone(config)
		defer Config_deinit(&edited)
		entry.edit(&edited)
		assert(writeConfigFile(path, edited), "expected the config written")
		before := keyBackupTestReadFile(path)
		loaded, err := keyBackupTestTryLoadConfig(t, dir)
		defer Config_deinit(&loaded)
		defer ConfigError_deinit(&err)
		testing.expectf(t, err.kind == entry.kind, "%s: got %v", entry.what, err.kind)
		testing.expectf(t, err.name == entry.name, "%s: got %q", entry.what, err.name)
		same := slice.equal(keyBackupTestReadFile(path), before)
		testing.expectf(t, same, "%s: expected the file as it was", entry.what)
	}
}
