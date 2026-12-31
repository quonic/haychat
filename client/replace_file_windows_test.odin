#+build windows
package client

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

// #407 on a real Windows (docs/windows-vm.md): the target is open in a second handle that does not
// share its deletion, for a moment or for good. In a folder on the disk, and on the share that
// HAYCHAT_TEST_SHARE names, if it does.
@(test)
testReplaceFileThatIsOpen :: proc(t: ^testing.T) {
	folder := configTestCreateTempDir("haychat_replace_file")
	defer configTestRemovePathIfExists(folder)
	testReplaceOpenFile(t, folder)
	if share := os.get_env("HAYCHAT_TEST_SHARE", context.temp_allocator); share != "" {
		testReplaceOpenFile(t, share)
	}
}

@(private = "file")
testReplaceOpenFile :: proc(t: ^testing.T, folder: string) {
	replaceFileForgetWait()
	defer replaceFileForgetWait()
	from := strings.concatenate({folder, `\replace-from`}, context.temp_allocator)
	to := strings.concatenate({folder, `\replace-to`}, context.temp_allocator)
	defer os.remove(from)
	defer os.remove(to)
	hold :: proc(path: string) -> win.HANDLE {
		wide := win.utf8_to_wstring(path, context.temp_allocator)
		handle := win.CreateFileW(
			wide,
			win.GENERIC_READ,
			win.FILE_SHARE_READ,
			nil,
			win.OPEN_EXISTING,
			0,
			nil,
		)
		assert(handle != win.INVALID_HANDLE_VALUE, "expected the file open")
		return handle
	}
	release :: proc(handle: rawptr) {
		time.sleep(200 * time.Millisecond)
		win.CloseHandle(win.HANDLE(handle))
	}
	elapsed :: proc(start: time.Tick) -> f64 {
		return time.duration_milliseconds(time.tick_since(start))
	}

	// Either of the two files, let go after 200 ms.
	for held in ([]string{to, from}) {
		assert(os.write_entire_file(from, "new") == nil, "expected a file")
		assert(os.write_entire_file(to, "old") == nil, "expected a file")
		releaser := thread.create_and_start_with_data(hold(held), release)
		start := time.tick_now()
		err := replaceFile(from, to, .Long)
		took := elapsed(start)
		thread.join(releaser)
		thread.destroy(releaser)
		testing.expect_value(t, err, nil)
		testing.expectf(t, took > 150 && took < 600, "expected it after 200 ms, not %.0f", took)
		testing.expect_value(t, string(keyBackupTestReadFile(to)), "new")
	}

	// Never let go. The window's thread waits once and then not again for a while.
	assert(os.write_entire_file(from, "newer") == nil, "expected a file")
	handle := hold(to)
	defer win.CloseHandle(handle)
	Limit :: struct {
		patience: ReplaceFilePatience,
		from, to: f64,
	}
	for limit in ([]Limit{{.Long, 400, 700}, {.Short, 70, 200}, {.Short, 0, 40}}) {
		start := time.tick_now()
		err := replaceFile(from, to, limit.patience)
		took := elapsed(start)
		testing.expectf(t, fileErrorIsBlocked(err), "expected Windows' code, got %v", err)
		text := replaceFileErrorText(to, err)
		testing.expect(t, strings.contains(text, "(Windows error "), text)
		testing.expectf(
			t,
			took >= limit.from && took < limit.to,
			"%v: %.0f ms is not from %.0f to %.0f",
			limit.patience,
			took,
			limit.from,
			limit.to,
		)
	}
	testing.expect_value(t, string(keyBackupTestReadFile(to)), "new")
}
