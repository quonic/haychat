package client

import "core:strings"
import win "core:sys/windows"

// Whether SDL's error text is Windows' for "access denied", in the language of the system: SDL
// gives the text of the HRESULT without its number.
voiceErrorIsAccessDenied :: proc(problem: string) -> bool {
	buffer: [512]u16
	length := win.FormatMessageW(
		win.FORMAT_MESSAGE_FROM_SYSTEM | win.FORMAT_MESSAGE_IGNORE_INSERTS,
		nil,
		win.DWORD(win.E_ACCESSDENIED),
		0,
		&buffer[0],
		len(buffer),
		nil,
	)
	message, err := win.wstring_to_utf8(cstring16(&buffer[0]), int(length), context.temp_allocator)
	message = strings.trim_space(message)
	return err == nil && len(message) > 0 && strings.contains(problem, message)
}
