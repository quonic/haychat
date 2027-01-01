#+build windows
package client

import win "core:sys/windows"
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
