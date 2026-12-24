package link_opener

import "core:fmt"
import "core:os"
import win "core:sys/windows"

EXIT_NOT_STARTED :: 1
EXIT_USAGE :: 2

foreign import user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign user32 {
	AllowSetForegroundWindow :: proc(dwProcessId: u32) -> b32 ---
}

main :: proc() {
	os.exit(run())
}

@(private = "file")
run :: proc() -> int {
	link, linkOK := linkOfArguments(os.args[1:])
	if !linkOK {
		return EXIT_USAGE
	}
	own, ownErr := os.get_executable_path(context.allocator)
	if ownErr != nil {
		showError(fmt.aprintf("HayChat's own folder was not found: %v", ownErr))
		return EXIT_NOT_STARTED
	}
	client := clientPathNextTo(own)
	if code := startClient(client, clientCommandLine(client, link)); code != 0 {
		showError(fmt.aprintf("%s did not start (error %d).", client, code))
		return EXIT_NOT_STARTED
	}
	return 0
}

// Starts the client without a terminal window. Returns Windows' error code, 0 for none.
@(private = "file")
startClient :: proc(client, commandLine: string) -> win.DWORD {
	startup := win.STARTUPINFOW {
		cb = size_of(win.STARTUPINFOW),
	}
	process: win.PROCESS_INFORMATION
	// In its own folder, not in whichever one the program that opened the link was in: Windows
	// looks in the current folder too for a library that is missing next to the client.
	folder := win.utf8_to_wstring(folderOf(client), context.allocator)
	if !win.CreateProcessW(
		win.utf8_to_wstring(client, context.allocator),
		win.utf8_to_wstring(commandLine, context.allocator),
		nil,
		nil,
		false,
		win.CREATE_NO_WINDOW | win.CREATE_SUSPENDED,
		nil,
		folder,
		&startup,
		&process,
	) {
		return max(win.GetLastError(), 1)
	}
	// Windows lets only what the user last worked with bring a window to the front. That is this
	// program, which the browser started. The client hands the right on to the window that runs
	// (client/window_raise_windows.odin), so it must have it before it does anything.
	_ = AllowSetForegroundWindow(process.dwProcessId)
	win.ResumeThread(process.hThread)
	win.CloseHandle(process.hThread)
	win.CloseHandle(process.hProcess)
	return 0
}

@(private = "file")
showError :: proc(text: string) {
	win.MessageBoxW(
		nil,
		win.utf8_to_wstring(text, context.allocator),
		win.utf8_to_wstring("HayChat could not open the link", context.allocator),
		win.MB_OK | win.MB_ICONERROR,
	)
}
