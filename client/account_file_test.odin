package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:slice"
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
