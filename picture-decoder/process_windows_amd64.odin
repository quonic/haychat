package picture_decoder

// How the decoder reads, writes, starts and ends on Windows. Without core:os, which would bring
// shell32 and with it user32 to split the command line, and neither loads.

import "core:strings"
import "core:sys/windows"

@(private = "file")
standardInput, standardOutput: windows.HANDLE

// The program's path in quotes and the mode (client/picturehost).
ARGUMENT_COUNT :: 2

programArguments :: proc() -> []string {
	standardInput = windows.GetStdHandle(windows.STD_INPUT_HANDLE)
	standardOutput = windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
	commandLine, _ := windows.wstring_to_utf8(
		windows.GetCommandLineW(),
		-1,
		context.allocator,
	)
	arguments := make([]string, 2)
	split := strings.last_index(commandLine, "\" ")
	if split < 0 {
		return arguments[:1]
	}
	arguments[0] = strings.trim_prefix(commandLine[:split], "\"")
	arguments[1] = commandLine[split + 2:]
	when TEST_ATTEMPTS {
		beStandIn(arguments[0])
	}
	return arguments
}

isStandardHandle :: proc(handle: windows.HANDLE) -> bool {
	return handle == standardInput || handle == standardOutput
}

// At once: ExitProcess lets every library clean up, and some of their handles are closed already.
exitProcess :: proc(code: int) -> ! {
	windows.TerminateProcess(windows.GetCurrentProcess(), u32(code))
	windows.ExitProcess(u32(code))
}

// The client has started it so (client/picturehost/lockdown_windows_amd64.odin).
goAfterOthers :: proc() {}

// Seldom seen: the program has no console, so this needs an output that somebody gave it.
showUsage :: proc(text: string) {
	written: u32
	output := windows.GetStdHandle(windows.STD_ERROR_HANDLE)
	if output != nil && output != windows.INVALID_HANDLE_VALUE {
		windows.WriteFile(output, raw_data(text), u32(len(text)), &written, nil)
	}
}

// At least one byte, or false when there will be no more.
readInput :: proc(bytes: []u8) -> (count: int, ok: bool) {
	read: u32
	length := u32(min(len(bytes), 1 << 30))
	succeeded := windows.ReadFile(standardInput, raw_data(bytes), length, &read, nil)
	return int(read), bool(succeeded) && read > 0
}

writeOutput :: proc(bytes: []u8) -> (count: int, ok: bool) {
	written: u32
	length := u32(min(len(bytes), 1 << 30))
	succeeded := windows.WriteFile(standardOutput, raw_data(bytes), length, &written, nil)
	return int(written), bool(succeeded) && written > 0
}
