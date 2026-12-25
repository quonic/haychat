package client

import "core:sys/windows"
import "core:time"

// What all of the client's threads have used of the processor since it started, 0 when that is
// not known. Windows counts in steps of about 16 ms, so only a mean over several uses says
// something.
processorTime :: proc() -> time.Duration {
	created, exited, kernel, user: windows.FILETIME
	process := windows.GetCurrentProcess()
	if !windows.GetProcessTimes(process, &created, &exited, &kernel, &user) {
		return 0
	}
	return processorTimeOf(kernel, user)
}

// The same for the calling thread alone.
threadProcessorTime :: proc() -> time.Duration {
	created, exited, kernel, user: windows.FILETIME
	thread := windows.GetCurrentThread()
	if !GetThreadTimes(thread, &created, &exited, &kernel, &user) {
		return 0
	}
	return processorTimeOf(kernel, user)
}

@(private = "file")
processorTimeOf :: proc(kernel, user: windows.FILETIME) -> time.Duration {
	hundredNanoseconds :: proc(value: windows.FILETIME) -> i64 {
		return i64(value.dwHighDateTime) << 32 | i64(value.dwLowDateTime)
	}
	return time.Duration(hundredNanoseconds(kernel) + hundredNanoseconds(user)) * 100
}

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	GetThreadTimes :: proc(
		thread: windows.HANDLE,
		created, exited, kernel, user: ^windows.FILETIME,
	) -> windows.BOOL ---
}
