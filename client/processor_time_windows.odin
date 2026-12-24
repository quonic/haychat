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
	hundredNanoseconds :: proc(value: windows.FILETIME) -> i64 {
		return i64(value.dwHighDateTime) << 32 | i64(value.dwLowDateTime)
	}
	return time.Duration(hundredNanoseconds(kernel) + hundredNanoseconds(user)) * 100
}
