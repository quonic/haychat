package picture_decoder

// How the decoder reads, writes, starts and ends on Linux.

import "core:os"
import "core:sys/linux"

// The program's name, the mode and the client's process ID.
ARGUMENT_COUNT :: 3

programArguments :: proc() -> []string {
	return os.args
}

exitProcess :: proc(code: int) -> ! {
	os.exit(code)
}

showUsage :: proc(text: string) {
	_, _ = os.write_string(os.stderr, text)
}

// At least one byte, or false when there will be no more.
readInput :: proc(bytes: []u8) -> (count: int, ok: bool) {
	for {
		err: linux.Errno
		count, err = linux.read(0, bytes)
		if err != .EINTR {
			return count, err == .NONE && count > 0
		}
	}
}

writeOutput :: proc(bytes: []u8) -> (count: int, ok: bool) {
	for {
		err: linux.Errno
		count, err = linux.write(1, bytes)
		if err != .EINTR {
			return count, err == .NONE && count > 0
		}
	}
}
