package client

// The Windows half of schemeRegistrationStatus (mime-handler.odin, #169): the values under
// HKEY_CURRENT_USER\Software\Classes\haychat, read with RegGetValueW (no reg.exe). Never called
// by a test.

import win32 "core:sys/windows"

// Whether the haychat:// handler already points at this executable (see SchemeRegistrationStatus).
schemeRegistrationStatus :: proc(
	exe: string,
	plan: SchemeRegistrationPlan,
) -> SchemeRegistrationStatus {
	_ = plan
	openCommand, _ := schemeRegistryText(SCHEME_WINDOWS_SUBKEY + "\\shell\\open\\command", "")
	applicationName, _ := schemeRegistryText(
		SCHEME_WINDOWS_SUBKEY + "\\Application",
		"ApplicationName",
	)
	_, hasURLProtocol := schemeRegistryText(SCHEME_WINDOWS_SUBKEY, "URL Protocol")
	current := schemeRegistrationCurrentWindows(
		exe,
		openCommand,
		applicationName,
		hasURLProtocol,
	)
	return current ? .Current : .Stale
}

// A text value of the current user's registry, the key's default one without a name. ok is false
// when there is none, or one too long to be what a plan writes. Allocated temporarily.
@(private = "file")
schemeRegistryText :: proc(subkey, name: string) -> (text: string, ok: bool) {
	// The open command holds a usable executable path at most.
	buffer: [2048]u16
	size := win32.DWORD(size_of(buffer))
	if win32.RegGetValueW(
		   win32.HKEY_CURRENT_USER,
		   win32.utf8_to_wstring(subkey, context.temp_allocator),
		   len(name) > 0 ? win32.utf8_to_wstring(name, context.temp_allocator) : nil,
		   win32.RRF_RT_REG_SZ,
		   nil,
		   &buffer[0],
		   &size,
	   ) !=
	   0 {
		return "", false
	}
	// size counts bytes, with the terminating NUL.
	units := int(size) / size_of(u16)
	for units > 0 && buffer[units - 1] == 0 {
		units -= 1
	}
	if units == 0 {
		return "", true
	}
	converted, err := win32.wstring_to_utf8(
		win32.wstring(&buffer[0]),
		units,
		context.temp_allocator,
	)
	return converted, err == nil
}
