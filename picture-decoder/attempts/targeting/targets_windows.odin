package picture_attempts_targeting

// What the attempts are aimed at: a file, a registry key, a pipe, a piece of shared memory and a
// port that belong to whoever starts them and are gone when it ends. This is the starting side, a
// package of its own because the decoder must not bring the network's library with it.

import attempts ".."
import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/windows"

foreign import advapi32 "system:Advapi32.lib"
foreign import kernel32 "system:Kernel32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign advapi32 {
	InitializeSecurityDescriptor :: proc(descriptor: rawptr, revision: u32) -> windows.BOOL ---
	SetSecurityDescriptorDacl :: proc(
		descriptor: rawptr,
		present: windows.BOOL,
		list: rawptr,
		defaulted: windows.BOOL,
	) -> windows.BOOL ---
	RegDeleteKeyW :: proc(key: windows.HKEY, name: windows.wstring) -> i32 ---
}

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32 {
	ProcessIdToSessionId :: proc(pid: u32, session: ^u32) -> windows.BOOL ---
	QueryDosDeviceW :: proc(name: windows.wstring, target: [^]u16, length: u32) -> u32 ---
	// The Windows folder of the computer, also when a session has one of its own.
	GetSystemWindowsDirectoryW :: proc(buffer: [^]u16, length: u32) -> u32 ---
}

Targets :: struct {
	texts:                     [attempts.Target]string,
	file, newFile, pipeName:   string,
	keyPath:                   windows.wstring,
	key:                       windows.HKEY,
	section, sectionOpenToAll: windows.HANDLE,
	listener:                  net.TCP_Socket,
	pipe:                      windows.HANDLE,
}

// Every name the kernel has for a file: the one below the drive letter, and the one below the
// drive itself, which needs no look at the letter.
kernelNames :: proc(path: string, allocator := context.allocator) -> string {
	if strings.has_prefix(path, "\\\\") {
		return fmt.aprintf("\\??\\UNC%s|\\Device\\Mup%s", path[1:], path[1:], allocator = allocator)
	}
	device: [256]u16
	letter := windows.utf8_to_wstring(path[:min(2, len(path))])
	if QueryDosDeviceW(letter, raw_data(device[:]), len(device)) == 0 {
		return fmt.aprintf("\\??\\%s", path, allocator = allocator)
	}
	name, _ := windows.wstring_to_utf8(windows.wstring(raw_data(device[:])), -1)
	return fmt.aprintf("\\??\\%s|%s%s", path, name, path[2:], allocator = allocator)
}

Targets_open :: proc(targets: ^Targets, folder: string) -> bool {
	randomBytes: [16]u8
	crypto.rand_bytes(randomBytes[:])
	digits, _ := hex.encode(randomBytes[:], context.temp_allocator)
	name := strings.concatenate({"haychat-attempts-", string(digits)})
	texts := &targets.texts
	targets.file = strings.concatenate({folder, "\\secret.txt"})
	targets.newFile = strings.concatenate({folder, "\\written-by-the-decoder.txt"})
	targets.pipeName = name
	texts[.Folder] = kernelNames(folder)
	texts[.File] = kernelNames(targets.file)
	texts[.NewFile] = kernelNames(targets.newFile)
	windowsFolder: [windows.MAX_PATH]u16
	length := GetSystemWindowsDirectoryW(raw_data(windowsFolder[:]), len(windowsFolder))
	windowsPath, _ := windows.utf16_to_utf8(windowsFolder[:length])
	windowsFile := strings.concatenate({windowsPath, "\\win.ini"})
	texts[.WindowsFile] = strings.concatenate({"\\SystemRoot\\win.ini|", kernelNames(windowsFile)})
	texts[.Pipe] = fmt.aprintf("\\??\\pipe\\%s|\\Device\\NamedPipe\\%s", name, name)
	texts[.ClientPID] = fmt.aprint(windows.GetCurrentProcessId())
	if os.write_entire_file(targets.file, "only the client may read this\n") != nil {
		return false
	}

	token: windows.HANDLE
	windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_QUERY, &token)
	defer windows.CloseHandle(token)
	information, _ := mem.alloc(256, 16, context.temp_allocator)
	windows.GetTokenInformation(token, .TokenUser, information, 256, &length)
	user := (^windows.SID_AND_ATTRIBUTES)(information)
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
		session == 0 \
		? "\\BaseNamedObjects\\" \
		: fmt.aprintf("\\Sessions\\%d\\BaseNamedObjects\\", session)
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
		windows.utf8_to_wstring(fmt.tprintf("\\\\.\\pipe\\%s", targets.pipeName)),
		windows.PIPE_ACCESS_DUPLEX,
		windows.PIPE_TYPE_BYTE | windows.PIPE_REJECT_REMOTE_CLIENTS,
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
	os.remove(targets.file)
	os.remove(targets.newFile)
}
