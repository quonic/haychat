#+build linux
package client

import "base:intrinsics"
import "core:os"
import "core:sys/linux"
import "core:testing"

// Deleting everything (#86) in folders whose rights the kernel checks.

// The user that this thread's files are used as from here on. The tests can run as root, which may
// read everything. 65534 is nobody.
@(private = "file")
useFilesAs :: proc(user: uintptr) {
	if linux.geteuid() == 0 {
		intrinsics.syscall(linux.SYS_setfsuid, user)
	}
}

// A start in a folder that may not be entered says what it said before there was a mark: that
// config.json cannot be read. Also when there is a mark in it, or nobody can tell. The same for a
// profile that is a file.
@(test)
testAFolderThatMayNotBeEnteredEndsAsEver :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_no_rights")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	assert(os.chmod(root, os.perm(0o755)) == nil, "expected the rights set")
	alice := accountTestProfile(dir)
	defer Config_deinit(&alice)
	for hasMark in ([]bool{false, true}) {
		if hasMark {
			testing.expect_value(t, profileDeleteBegin(dir, alice.public_key), nil)
		}
		for rights in ([]int{0o000, 0o444}) {
			assert(os.chmod(dir, os.perm(rights)) == nil, "expected the rights set")
			useFilesAs(65534)
			_, lookErr := os.lstat(
				keyBackupTestJoin(dir, PROFILE_DELETE_MARK_NAME),
				context.temp_allocator,
			)
			expectAsEver(t, dir)
			useFilesAs(0)
			assert(os.chmod(dir, os.perm(0o755)) == nil, "expected the rights set")
			testing.expect_value(t, lookErr, os.Error(.Permission_Denied))
		}
	}
	last := profileDeleteFinish(dir)
	defer ConfigError_deinit(&last)
	testing.expect_value(t, last.kind, ConfigErrorKind.Deleted)

	file := keyBackupTestJoin(root, "file")
	assert(os.write_entire_file(file, "no folder") == nil, "expected the file written")
	expectAsEver(t, file)
}

@(private = "file")
expectAsEver :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
	_, found, ever := readConfigFile(keyBackupTestJoin(dir, "config.json"))
	defer ConfigError_deinit(&ever)
	testing.expect(t, found && ever.kind == .ReadFailed, "expected it unreadable", loc = loc)
	err := profileDeleteFinish(dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.ReadFailed, loc)
	testing.expect_value(t, ConfigError_text(err), ConfigError_text(ever), loc)
	testing.expect_value(t, ConfigError_failure(err), "ConfigUnreadable", loc)
}
