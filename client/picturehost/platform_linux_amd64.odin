package picturehost

// How the decode thread sleeps and is woken on Linux, and what it starts.

import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

Platform :: struct {
	wakeFile: linux.Fd, // an eventfd; 0 before the thread starts
}

@(private)
Platform_start :: proc(platform: ^Platform) -> bool {
	file, err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if err != .NONE {
		return false
	}
	platform.wakeFile = file
	return true
}

@(private)
Platform_wakeThread :: proc(platform: ^Platform) {
	if platform.wakeFile > 0 {
		one := u64(1)
		_, _ = linux.write(platform.wakeFile, (cast([^]u8)&one)[:size_of(one)])
	}
}

@(private)
Platform_destroy :: proc(platform: ^Platform) {
	if platform.wakeFile > 0 {
		linux.close(platform.wakeFile)
	}
	platform^ = {}
}

// The decoder's path, and the variables it gets: LANG, and two for libraries.
@(private)
Program :: struct {
	path:          cstring,
	variables:     [VARIABLES_MAX + 1]cstring, // ends with a nil
	variableCount: int,
}

@(private = "file")
VARIABLES_MAX :: 3

@(private)
Program_open :: proc(program: ^Program, host: ^Host) {
	blockSIGPIPE()
	program.path = strings.clone_to_cstring(host.decoderPath)
	Program_addVariable(program, "LANG", "C")
	for name in ([?]string{"LD_LIBRARY_PATH", "HAYCHAT_WEBP_LIBRARY"}) {
		if value := os.get_env(name, context.temp_allocator); value != "" {
			Program_addVariable(program, name, value)
		}
	}
}

@(private = "file")
Program_addVariable :: proc(program: ^Program, name, value: string) {
	program.variables[program.variableCount] = strings.clone_to_cstring(
		strings.concatenate({name, "=", value}, context.temp_allocator),
	)
	program.variableCount += 1
}

@(private)
Program_close :: proc(program: ^Program) {
	for variable in program.variables[:program.variableCount] {
		delete(variable)
	}
	delete(program.path)
	program^ = {}
}

// A decoder may refuse a file from its first bytes while this thread still writes the rest.
// The signal that comes then would end the whole client. It is blocked and not ignored,
// because "ignored" would be passed on to every program the client starts.
@(private = "file")
blockSIGPIPE :: proc() {
	signals: posix.sigset_t
	posix.sigemptyset(&signals)
	posix.sigaddset(&signals, .SIGPIPE)
	posix.pthread_sigmask(.BLOCK, &signals, nil)
}

// Sleeps until a decoder or a caller has something, or the nearest deadline.
@(private)
waitForChange :: proc(decoding: ^Decoding) -> (asked: time.Duration, hasDeadline: bool) {
	files: [1 + 2 * SLOTS]linux.Poll_Fd
	files[0] = {
		fd     = decoding.host.platform.wakeFile,
		events = {.IN},
	}
	count := 1
	now := time.tick_now()
	for &process in decoding.slots {
		if process.pid == 0 || process.reading == .Nothing {
			continue
		}
		left := max(0, time.tick_diff(now, process.deadline))
		if !hasDeadline || left < asked {
			asked = left
			hasDeadline = true
		}
		files[count] = {
			fd     = process.output,
			events = {.IN},
		}
		count += 1
		if Process_hasToWrite(&process) {
			files[count] = {
				fd     = process.input,
				events = {.OUT},
			}
			count += 1
		}
	}
	// Rounded up, or the last part of a millisecond would be spent asking again and again.
	timeout := hasDeadline ? i32(time.duration_milliseconds(asked)) + 1 : -1
	_, _ = linux.poll(files[:count], timeout)
	value: u64
	_, _ = linux.read(decoding.host.platform.wakeFile, (cast([^]u8)&value)[:size_of(value)])
	return
}
