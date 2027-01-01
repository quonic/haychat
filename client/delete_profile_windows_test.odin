#+build windows
package client

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

// Deleting everything on a real Windows (docs/windows-vm.md) while another program has a file open
// and shares it with nobody, as virus scanners do (#86).

@(private = "file")
hold :: proc(path: string) -> win.HANDLE {
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	handle := win.CreateFileW(wide, win.GENERIC_READ, 0, nil, win.OPEN_EXISTING, 0, nil)
	assert(handle != win.INVALID_HANDLE_VALUE, "expected the file open")
	return handle
}

@(private = "file")
releaseAfterOneSecond :: proc(handle: rawptr) {
	time.sleep(time.Second)
	win.CloseHandle(win.HANDLE(handle))
}

// What may be done with path, through Windows' own tool. S-1-1-0 is everybody.
@(private = "file")
changeRights :: proc(path: string, change: ..string) {
	command := make([dynamic]string, context.temp_allocator)
	windowsPath, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
	append(&command, "icacls.exe", windowsPath)
	append(&command, ..change)
	state, _, _, err := os.process_exec({command = command[:]}, context.temp_allocator)
	assert(err == nil && state.exit_code == 0, "expected the rights changed")
}

// Windows says nothing at all about a mark that nobody may read. With a config.json the client
// would load what is left of the profile, and without one it would make a new account there.
@(test)
testAStartRefusesAMarkThatMayNotBeRead :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_denied")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	mark := keyBackupTestJoin(dir, PROFILE_DELETE_MARK_NAME)
	config := keyBackupTestJoin(dir, "config.json")
	for hasConfig in ([]bool{true, false}) {
		alice := accountTestProfile(dir)
		defer Config_deinit(&alice)
		testing.expect_value(t, profileDeleteBegin(dir, alice.public_key), nil)
		if !hasConfig {
			os.remove(config)
		}
		changeRights(mark, "/deny", "*S-1-1-0:(R)")
		startWaitBegin()
		err := profileDeleteFinish(dir)
		defer ConfigError_deinit(&err)
		changeRights(mark, "/remove:d", "*S-1-1-0")
		testing.expect_value(t, err.kind, ConfigErrorKind.DeletionUnread)
		testing.expect(t, strings.has_suffix(err.path, PROFILE_DELETE_MARK_NAME), err.path)
		testing.expect_value(t, os.exists(config), hasConfig)

		startWaitBegin()
		next := profileDeleteFinish(dir)
		defer ConfigError_deinit(&next)
		testing.expect_value(t, next.kind, ConfigErrorKind.Deleted)
		testing.expect(t, !os.exists(dir), "expected everything gone")
	}
}

// The start has to read both files before it deletes anything. It waits for either, and for what it
// deletes only with what is left of the same time.
@(test)
testAStartWaitsForAFileThatIsReallyHeld :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_really_held")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	Case :: struct {
		first:    string, // held for a second
		good:     string, // held for good, or ""
		kind:     ConfigErrorKind,
		from, to: time.Duration,
	}
	mark, config := PROFILE_DELETE_MARK_NAME, "config.json"
	SOON :: 2500 * time.Millisecond
	LATE :: 5 * time.Second
	for test in ([]Case {
			{config, "", .Deleted, 900 * time.Millisecond, SOON},
			{mark, "", .Deleted, 900 * time.Millisecond, SOON},
			{mark, config, .DeletionInUse, 3 * time.Second, LATE},
			{config, "storage.key", .NotDeleted, 3 * time.Second, LATE},
		}) {
		alice := accountTestProfile(dir)
		defer Config_deinit(&alice)
		assert(os.write_entire_file(keyBackupTestJoin(dir, "storage.key"), "x") == nil, "a file")
		testing.expect_value(t, profileDeleteBegin(dir, alice.public_key), nil)

		good := win.INVALID_HANDLE_VALUE
		if test.good != "" {
			good = hold(keyBackupTestJoin(dir, test.good))
		}
		first := hold(keyBackupTestJoin(dir, test.first))
		releaser := thread.create_and_start_with_data(first, releaseAfterOneSecond)
		start := time.tick_now()
		startWaitBegin()
		err := profileDeleteFinish(dir)
		took := time.tick_since(start)
		defer ConfigError_deinit(&err)
		thread.join(releaser)
		thread.destroy(releaser)
		testing.expectf(t, err.kind == test.kind, "%v: got %v", test, err)
		testing.expectf(t, took >= test.from && took < test.to, "%v: took %v", test, took)
		if test.good != "" {
			testing.expect(t, strings.has_suffix(err.path, test.good), err.path)
			testing.expect(t, profileDeleteIsBegun(dir), "expected the mark left")
			win.CloseHandle(good)
			startWaitBegin()
			next := profileDeleteFinish(dir)
			defer ConfigError_deinit(&next)
			testing.expect_value(t, next.kind, ConfigErrorKind.Deleted)
		}
		testing.expectf(t, !os.exists(dir), "%v: expected everything gone", test)
	}
}
