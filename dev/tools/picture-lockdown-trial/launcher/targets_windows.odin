package trial_launcher

// What the attempts are aimed at: a file, a registry key, a pipe, a piece of shared memory and a
// port that belong to this trial and are gone when it ends.

import "../blocks"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/windows"

Targets :: struct {
	texts:    [blocks.Target]string,
	keyPath:  windows.wstring,
	key:      windows.HKEY,
	section, sectionOpenToAll: windows.HANDLE,
	listener: net.TCP_Socket,
	pipe:     windows.HANDLE,
}

Targets_open :: proc(targets: ^Targets, folder: string) -> bool {
	name := strings.clone(randomName("haychat-lockdown-trial-"))
	texts := &targets.texts
	texts[.Folder] = folder
	texts[.File] = strings.concatenate({folder, "\\secret.txt"})
	texts[.Pipe] = name
	texts[.ClientPID] = fmt.aprint(windows.GetCurrentProcessId())
	if os.write_entire_file(texts[.File], "only the launcher may read this\n") != nil {
		return false
	}

	token: windows.HANDLE
	windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_QUERY, &token)
	defer windows.CloseHandle(token)
	user := (^windows.SID_AND_ATTRIBUTES)(tokenInformation(token, .TokenUser))
	sidUnits: windows.wstring
	windows.ConvertSidToStringSidW((^windows.SID)(user.Sid), &sidUnits)
	sid, _ := windows.wstring_to_utf8(sidUnits, -1)
	texts[.RegistryKey] = fmt.aprintf("\\REGISTRY\\USER\\%s\\Software\\%s", sid, name)
	path := strings.concatenate({"Software\\", name})
	targets.keyPath = windows.utf8_to_wstring(path, context.allocator)
	REG_OPTION_VOLATILE :: 1
	value := u32(42)
	if windows.RegCreateKeyExW(
		   windows.HKEY_CURRENT_USER,
		   targets.keyPath,
		   0,
		   nil,
		   REG_OPTION_VOLATILE,
		   windows.KEY_ALL_ACCESS,
		   nil,
		   &targets.key,
		   nil,
	   ) !=
		   0 ||
	   windows.RegSetValueExW(
		   targets.key,
		   windows.L("Value"),
		   0,
		   windows.REG_DWORD,
		   (^windows.BYTE)(&value),
		   size_of(value),
	   ) !=
		   0 {
		return false
	}

	session: u32
	ProcessIdToSessionId(windows.GetCurrentProcessId(), &session)
	directory :=
		session == 0 ? "\\BaseNamedObjects\\" : fmt.aprintf("\\Sessions\\%d\\BaseNamedObjects\\", session)
	nameForAll := strings.concatenate({name, "-for-all"})
	texts[.Section] = strings.concatenate({directory, name})
	texts[.SectionOpenToAll] = strings.concatenate({directory, nameForAll})
	targets.section = createSection(name, nil)
	// No list of who may do what: some programs leave their objects like that.
	descriptor: [64]u8
	InitializeSecurityDescriptor(&descriptor, 1)
	SetSecurityDescriptorDacl(&descriptor, true, nil, false)
	forAll := windows.SECURITY_ATTRIBUTES {
		nLength              = size_of(windows.SECURITY_ATTRIBUTES),
		lpSecurityDescriptor = &descriptor,
	}
	targets.sectionOpenToAll = createSection(nameForAll, &forAll)

	listener, listenError := net.listen_tcp({net.IP4_Loopback, 0})
	if listenError != nil || targets.section == nil || targets.sectionOpenToAll == nil {
		return false
	}
	targets.listener = listener
	endpoint, _ := net.bound_endpoint(listener)
	texts[.Port] = fmt.aprint(endpoint.port)
	return Targets_renewPipe(targets)
}

@(private = "file")
createSection :: proc(name: string, attributes: ^windows.SECURITY_ATTRIBUTES) -> windows.HANDLE {
	return windows.CreateFileMappingW(
		windows.INVALID_HANDLE_VALUE,
		attributes,
		windows.PAGE_READWRITE,
		0,
		4096,
		windows.utf8_to_wstring(name),
	)
}

// One end can be taken once, so every attempt gets a new one.
Targets_renewPipe :: proc(targets: ^Targets) -> bool {
	if targets.pipe != nil {
		windows.CloseHandle(targets.pipe)
	}
	targets.pipe = windows.CreateNamedPipeW(
		windows.utf8_to_wstring(fmt.tprintf("\\\\.\\pipe\\%s", targets.texts[.Pipe])),
		windows.PIPE_ACCESS_DUPLEX,
		windows.PIPE_TYPE_BYTE,
		1,
		4096,
		4096,
		0,
		nil,
	)
	return targets.pipe != windows.INVALID_HANDLE_VALUE
}

// Leaves the folder to the caller, who made it.
Targets_close :: proc(targets: ^Targets) {
	windows.CloseHandle(targets.pipe)
	windows.CloseHandle(targets.section)
	windows.CloseHandle(targets.sectionOpenToAll)
	net.close(targets.listener)
	windows.RegCloseKey(targets.key)
	RegDeleteKeyW(windows.HKEY_CURRENT_USER, targets.keyPath)
	os.remove(targets.texts[.File])
	os.remove(strings.concatenate({targets.texts[.Folder], "\\written-by-the-decoder.txt"}))
}
