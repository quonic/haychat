package client

// The Windows half of profile_lock.odin: LockFileEx on the lock file.

import "core:fmt"
import "core:os"
import win "core:sys/windows"

// Opens (creating it) and locks the first byte of path without waiting. The handle is not
// inheritable (no security attributes), so a child process never keeps the lock.
profileLockAcquirePath :: proc(
	path: string,
) -> (
	lock: ProfileLock,
	result: ProfileLockResult,
	detail: string,
) {
	absolute, absoluteErr := os.get_absolute_path(path, context.temp_allocator)
	if absoluteErr != nil {
		return {}, .Failed, fmt.tprintf("cannot find %s: %v", path, absoluteErr)
	}
	verbatim := windowsVerbatimPath(absolute, context.temp_allocator)
	handle := win.CreateFileW(
		win.utf8_to_wstring(verbatim, context.temp_allocator),
		win.GENERIC_READ | win.GENERIC_WRITE,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_ALWAYS,
		win.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		openErr := win.GetLastError()
		switch openErr {
		case win.ERROR_SHARING_VIOLATION:
			return {}, .InUse, "" // not HayChat, which shares the file with everybody
		case win.ERROR_ACCESS_DENIED:
			return {}, .NotAllowed, ""
		}
		return {}, .Failed, fmt.tprintf("cannot open %s: error %d", path, openErr)
	}
	// Byte-range locks belong to the handle, so a second handle in this process conflicts
	// with the first just as another process would (the tests rely on it).
	overlapped: win.OVERLAPPED
	if !win.LockFileEx(
		handle,
		win.LOCKFILE_EXCLUSIVE_LOCK | win.LOCKFILE_FAIL_IMMEDIATELY,
		0,
		1,
		0,
		&overlapped,
	) {
		lockErr := win.GetLastError()
		win.CloseHandle(handle)
		if lockErr == win.ERROR_LOCK_VIOLATION {
			return {}, .AlreadyRunning, ""
		}
		return {}, .Failed, fmt.tprintf("cannot lock %s: error %d", path, lockErr)
	}
	return {held = true, handle = uintptr(handle)}, .Acquired, ""
}

profileLockClose :: proc(handle: uintptr) {
	win.CloseHandle(win.HANDLE(handle))
}
