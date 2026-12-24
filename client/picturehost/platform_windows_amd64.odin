package picturehost

// How the decode thread sleeps and is woken on Windows, and what it starts.

import "core:fmt"
import "core:strings"
import "core:sys/windows"
import "core:time"

Platform :: struct {
	wakeEvent: windows.HANDLE, // nil before the thread starts
	// Only tests change these: what the decoders of this host are not locked down with,
	leftOut:   Rules,
	// and a Windows that cannot count (nil: this one).
	counter:   SharedMemoryCounter,
}

@(private)
Platform_start :: proc(platform: ^Platform) -> bool {
	platform.wakeEvent = windows.CreateEventW(nil, false, false, nil)
	return platform.wakeEvent != nil
}

@(private)
Platform_wakeThread :: proc(platform: ^Platform) {
	if platform.wakeEvent != nil {
		windows.SetEvent(platform.wakeEvent)
	}
}

@(private)
Platform_destroy :: proc(platform: ^Platform) {
	if platform.wakeEvent != nil {
		windows.CloseHandle(platform.wakeEvent)
	}
	platform^ = {}
}

// The decoder's path, and what it gets: Windows' own folder as the current one, and in its
// environment only the variable that Windows' loader wants.
@(private)
Program :: struct {
	path, folder:       windows.wstring,
	environment:        windows.wstring,
	rules:              Rules,
	countsSharedMemory: bool,
}

@(private)
Program_open :: proc(program: ^Program, host: ^Host) {
	program.path = windows.utf8_to_wstring(host.decoderPath, context.allocator)
	folder: [windows.MAX_PATH]u16
	length := windows.GetSystemDirectoryW(raw_data(folder[:]), len(folder))
	text, _ := windows.utf16_to_utf8(folder[:min(int(length), len(folder))])
	program.folder = windows.utf8_to_wstring(text, context.allocator)
	// Not the variable of that name, nor GetWindowsDirectory: both may name another folder.
	length = GetSystemWindowsDirectoryW(raw_data(folder[:]), len(folder))
	text, _ = windows.utf16_to_utf8(folder[:min(int(length), len(folder))])
	// utf8_to_wstring ends it with one zero, and the list of variables ends with another.
	program.environment = windows.utf8_to_wstring(
		fmt.tprintf("SystemRoot=%s\x00", text),
		context.allocator,
	)
	program.rules = ALL_RULES - host.platform.leftOut
	counter := host.platform.counter
	program.countsSharedMemory = countsSharedMemory(counter != nil ? counter : sharedMemoryOf)
}

@(private)
Program_close :: proc(program: ^Program) {
	free(rawptr(program.path))
	free(rawptr(program.folder))
	free(rawptr(program.environment))
	program^ = {}
}

@(private)
Program_commandLine :: proc(program: ^Program, mode: cstring) -> windows.wstring {
	path, _ := windows.wstring_to_utf8(program.path, -1)
	line := [?]string{"\"", path, "\" ", string(mode)}
	return windows.utf8_to_wstring(strings.concatenate(line[:], context.temp_allocator))
}

// Sleeps until a decoder or a caller has something, the nearest deadline, or the next look at what
// a decoder takes.
@(private)
waitForChange :: proc(decoding: ^Decoding) -> (asked: time.Duration, hasDeadline: bool) {
	handles: [1 + 3 * SLOTS]windows.HANDLE
	handles[0] = decoding.host.platform.wakeEvent
	count := 1
	now := time.tick_now()
	sleeps := false // for a while, not until something happens
	for &process in decoding.slots {
		if process.pid == 0 {
			continue
		}
		left := max(0, WATCH_INTERVAL - time.tick_diff(process.lastLook, now))
		if process.reading != .Nothing {
			hasDeadline = true
			left = min(left, max(0, time.tick_diff(now, process.deadline)))
			if Process_isIdle(&process) {
				left = 0
			}
			count += Process_waitingFor(&process, handles[count:])
		}
		asked = sleeps ? min(asked, left) : left
		sleeps = true
	}
	timeout := windows.INFINITE
	if sleeps {
		// Rounded up, or the last part of a millisecond would be spent asking again and again.
		timeout = asked == 0 ? 0 : u32(time.duration_milliseconds(asked)) + 1
	}
	windows.WaitForMultipleObjects(u32(count), raw_data(handles[:]), false, timeout)
	return
}
