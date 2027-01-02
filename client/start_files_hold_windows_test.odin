#+build windows
package client

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

// A file that is really open in another handle, which shares it with nobody, as virus scanners do
// (start_files_test.odin).

@(private = "file", thread_local)
held: win.HANDLE
@(private = "file", thread_local)
releaser: ^thread.Thread

startTestHold :: proc(path: string, shortly := false) {
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	handle := win.CreateFileW(wide, win.GENERIC_READ, 0, nil, win.OPEN_EXISTING, 0, nil)
	assert(handle != win.INVALID_HANDLE_VALUE, "expected the file open")
	if shortly {
		releaser = thread.create_and_start_with_data(handle, proc(handle: rawptr) {
			time.sleep(200 * time.Millisecond)
			win.CloseHandle(win.HANDLE(handle))
		})
	} else {
		held = handle
	}
}

startTestRelease :: proc() {
	if releaser != nil {
		thread.join(releaser)
		thread.destroy(releaser)
		releaser = nil
	}
	if held != nil {
		win.CloseHandle(held)
		held = nil
	}
}

@(private = "file", thread_local)
unreplaceable: win.HANDLE

// The program lets others read the file, so it can be read and not replaced.
startTestHoldReplacing :: proc(path: string) {
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	unreplaceable = win.CreateFileW(
		wide,
		win.GENERIC_READ,
		win.FILE_SHARE_READ,
		nil,
		win.OPEN_EXISTING,
		0,
		nil,
	)
	assert(unreplaceable != win.INVALID_HANDLE_VALUE, "expected the file open")
}

startTestReleaseReplacing :: proc() {
	if unreplaceable != nil {
		win.CloseHandle(unreplaceable)
		unreplaceable = nil
	}
}

// Nobody may read the file at path, until startTestAllow.
startTestDeny :: proc(path: string) {
	changeRights(path, "/deny", "*S-1-1-0:(R)")
}

startTestAllow :: proc(path: string) {
	changeRights(path, "/remove:d", "*S-1-1-0")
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

// Another program has locked the file's bytes and shares the file itself: it opens, and only
// reading it fails.
@(test)
testALockedPartIsInUse :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_locked_part")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "store")
	assert(os.write_entire_file(path, "content") == nil, "expected a file")
	share :: win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	access :: win.GENERIC_READ | win.GENERIC_WRITE
	handle := win.CreateFileW(wide, access, share, nil, win.OPEN_EXISTING, 0, nil)
	assert(handle != win.INVALID_HANDLE_VALUE, "expected the file open")
	overlapped: win.OVERLAPPED
	locked := win.LockFileEx(handle, win.LOCKFILE_EXCLUSIVE_LOCK, 0, 7, 0, &overlapped)
	assert(bool(locked), "expected the bytes locked")
	file, openErr := os.open(path)
	testing.expect(t, openErr == nil, "expected it to open")
	os.close(file)
	startWaitBegin(START_WAIT_MAX - 200 * time.Millisecond)
	state, _ := startFileLook(path)
	testing.expect_value(t, state, StartFileState.InUse)
	testing.expect(t, startWaitUsed() > START_WAIT_MAX, "expected it waited for")
	win.CloseHandle(handle)
	state, _ = startFileLook(path)
	testing.expect_value(t, state, StartFileState.Read)
}
