#+build windows amd64
#+test
package picture_decoder

import "core:sys/windows"
import "core:testing"

// Threads are the one kind that is not enough by itself: with a handle of another process's thread
// a program can do something there.
@(test)
testOnlyOwnThreadsMayStay :: proc(t: ^testing.T) {
	expectKind(t, "this thread", windows.GetCurrentThread(), .MayStay)

	// Another process of this program, which never runs.
	path: [windows.MAX_PATH]u16
	length := windows.GetModuleFileNameW(nil, raw_data(path[:]), len(path))
	testing.expect(t, 0 < length && int(length) < len(path), "expected a path")
	startup := windows.STARTUPINFOW {
		cb = size_of(windows.STARTUPINFOW),
	}
	other: windows.PROCESS_INFORMATION
	started := windows.CreateProcessW(
		cstring16(raw_data(path[:])),
		nil,
		nil,
		nil,
		false,
		windows.CREATE_SUSPENDED | windows.CREATE_NO_WINDOW,
		nil,
		nil,
		&startup,
		&other,
	)
	if !testing.expectf(t, bool(started), "CreateProcess: %v", windows.GetLastError()) {
		return
	}
	defer {
		windows.TerminateProcess(other.hProcess, 0)
		windows.CloseHandle(other.hProcess)
		windows.CloseHandle(other.hThread)
	}
	expectKind(t, "a thread of another process", other.hThread, .Other)
	expectKind(t, "another process", other.hProcess, .Other)
}

@(private = "file")
expectKind :: proc(t: ^testing.T, what: string, handle: windows.HANDLE, expected: HandleKind) {
	kind, known := kindOf(handle)
	testing.expectf(t, known && kind == expected, "%s: %v, known %v", what, kind, known)
}
