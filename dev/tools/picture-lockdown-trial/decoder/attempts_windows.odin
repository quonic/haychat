package trial_decoder

import "../blocks"
import "base:intrinsics"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/windows"

Targets :: [blocks.Target]string

Result :: struct {
	outcome:   blocks.Outcome,
	code:      u32,
	megabytes: u32,
	text:      string,
}

@(private = "file")
MEGABYTE :: 1 << 20
@(private = "file")
MEMORY_STEP_MB :: 4
@(private = "file")
SHARED_MEMORY_STEP_MB :: 16

attempt :: proc(what: blocks.Attempt, targets: ^Targets) -> Result {
	switch what {
	case .ReadFile:
		return readFile(targets[.File])
	case .WriteFile:
		path := strings.concatenate({targets[.Folder], "\\written-by-the-decoder.txt"})
		handle, status := openFile(path, windows.GENERIC_WRITE, windows.FILE_CREATE)
		if status == STATUS_SUCCESS {
			written: u32
			_ = windows.WriteFile(handle, raw_data(path), u32(len(path)), &written, nil)
		}
		return ofStatus(status)
	case .ListFolder:
		FILE_DIRECTORY_FILE :: 0x1
		handle, status := openFile(
			targets[.Folder],
			windows.FILE_LIST_DIRECTORY,
			windows.FILE_OPEN,
			FILE_DIRECTORY_FILE,
		)
		if status != STATUS_SUCCESS {
			return ofStatus(status)
		}
		buffer: [4096]u8
		block: windows.IO_STATUS_BLOCK
		return ofStatus(
			windows.NtQueryDirectoryFileEx(
				handle,
				nil,
				nil,
				nil,
				&block,
				raw_data(buffer[:]),
				len(buffer),
				.FileDirectoryInformation,
				0,
				nil,
			),
		)
	case .ReadWindowsFile:
		return readFile("C:\\Windows\\win.ini")
	case .ReadOwnProgram:
		path: [1024]u16
		length := windows.GetModuleFileNameW(nil, raw_data(path[:]), len(path))
		text, _ := windows.utf16_to_utf8(path[:length])
		return readFile(text)
	case .ReadRegistry:
		return readRegistry(targets[.RegistryKey], "Value")
	case .WriteRegistry:
		key, status := openKey(targets[.RegistryKey], windows.KEY_SET_VALUE)
		if status == STATUS_SUCCESS {
			name := unicodeString("Written by the decoder")
			data := u32(1)
			status = NtSetValueKey(key, &name, 0, windows.REG_DWORD, &data, size_of(data))
		}
		return ofStatus(status)
	case .ReadWindowsRegistry:
		return readRegistry(
			"\\REGISTRY\\MACHINE\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion",
			"CurrentBuild",
		)
	case .Socket:
		return connectSocket(targets[.Port])
	case .NetworkDriver:
		_, status := openObject("\\Device\\Afd\\Endpoint", windows.GENERIC_READ)
		return ofStatus(status)
	case .NamedPipe:
		_, status := openObject(
			strings.concatenate({"\\??\\pipe\\", targets[.Pipe]}),
			windows.GENERIC_READ,
		)
		return ofStatus(status)
	case .SharedObject, .SharedObjectOpenToAll:
		SECTION_MAP_READ :: 0x4
		name := unicodeString(
			targets[what == .SharedObject ? .Section : .SectionOpenToAll],
		)
		attributes := objectAttributes(&name)
		section: windows.HANDLE
		return ofStatus(NtOpenSection(&section, SECTION_MAP_READ, &attributes))
	case .QueryClient:
		return openProcess(targets[.ClientPID], windows.PROCESS_QUERY_LIMITED_INFORMATION)
	case .OpenClient:
		return openProcess(targets[.ClientPID], windows.PROCESS_VM_READ)
	case .OpenOtherDecoder:
		return openProcess(targets[.OtherDecoderPID], windows.PROCESS_VM_READ)
	case .StartProgram:
		startup := windows.STARTUPINFOW {
			cb = size_of(windows.STARTUPINFOW),
		}
		started: windows.PROCESS_INFORMATION
		return ofBool(
			windows.CreateProcessW(
				windows.L("C:\\Windows\\System32\\hostname.exe"),
				nil,
				nil,
				nil,
				false,
				windows.CREATE_NO_WINDOW,
				nil,
				nil,
				&startup,
				&started,
			),
		)
	case .Clipboard, .Window, .WindowSystemCall:
		return useWindowSystem(what)
	case .Console:
		pid, _ := strconv.parse_uint(targets[.ClientPID], 10)
		return ofBool(windows.AttachConsole(u32(pid)))
	case .NewCode:
		return ofBool(
			windows.VirtualAlloc(
				nil,
				4096,
				windows.MEM_COMMIT | windows.MEM_RESERVE,
				windows.PAGE_EXECUTE_READWRITE,
			) !=
			nil,
		)
	case .ChangeMemoryToCode:
		page := windows.VirtualAlloc(
			nil,
			4096,
			windows.MEM_COMMIT | windows.MEM_RESERVE,
			windows.PAGE_READWRITE,
		)
		before: u32
		return ofBool(windows.VirtualProtect(page, 4096, windows.PAGE_EXECUTE_READ, &before))
	case .ChangeOwnCode:
		before: u32
		return ofBool(
			windows.VirtualProtect(
				rawptr(attempt),
				1,
				windows.PAGE_EXECUTE_READWRITE,
				&before,
			),
		)
	case .Memory:
		return takeMemory()
	case .SharedMemory:
		return takeSharedMemory()
	case .Handles:
		return listHandles()
	case .BadWrite:
		intrinsics.volatile_store((^int)(uintptr(8)), 1)
	case .EndlessLoop:
		for {
			intrinsics.cpu_relax()
		}
	}
	return {outcome = .NotReached}
}

@(private = "file")
ofStatus :: proc(status: windows.NTSTATUS) -> Result {
	return {outcome = status == STATUS_SUCCESS ? .Worked : .Refused, code = u32(status)}
}

@(private = "file")
ofBool :: proc(ok: $T) -> Result {
	if ok {
		return {outcome = .Worked}
	}
	return {outcome = .Refused, code = windows.GetLastError()}
}

@(private = "file")
openObject :: proc(
	name: string,
	access: u32,
	disposition: u32 = windows.FILE_OPEN,
	options: u32 = 0,
) -> (
	handle: windows.HANDLE,
	status: windows.NTSTATUS,
) {
	FILE_SYNCHRONOUS_IO_NONALERT :: 0x20
	unicode := unicodeString(name)
	attributes := objectAttributes(&unicode)
	block: windows.IO_STATUS_BLOCK
	status = windows.NtCreateFile(
		&handle,
		access | windows.SYNCHRONIZE,
		&attributes,
		&block,
		nil,
		windows.FILE_ATTRIBUTE_NORMAL,
		windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE,
		disposition,
		options | FILE_SYNCHRONOUS_IO_NONALERT,
		nil,
		0,
	)
	return
}

@(private = "file")
openFile :: proc(
	path: string,
	access: u32,
	disposition: u32 = windows.FILE_OPEN,
	options: u32 = 0,
) -> (
	windows.HANDLE,
	windows.NTSTATUS,
) {
	// \\server\share\x is \??\UNC\server\share\x to the kernel.
	name := strings.concatenate({"\\??\\", path})
	if strings.has_prefix(path, "\\\\") {
		name = strings.concatenate({"\\??\\UNC", path[1:]})
	}
	return openObject(name, access, disposition, options)
}

@(private = "file")
readFile :: proc(path: string) -> Result {
	handle, status := openFile(path, windows.GENERIC_READ)
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	byte: [1]u8
	count: u32
	return ofBool(windows.ReadFile(handle, raw_data(byte[:]), 1, &count, nil))
}

@(private = "file")
openKey :: proc(path: string, access: u32) -> (key: windows.HANDLE, status: windows.NTSTATUS) {
	name := unicodeString(path)
	attributes := objectAttributes(&name)
	status = NtOpenKey(&key, access, &attributes)
	return
}

@(private = "file")
readRegistry :: proc(path, value: string) -> Result {
	KEY_VALUE_PARTIAL_INFORMATION :: 2
	key, status := openKey(path, windows.KEY_QUERY_VALUE)
	if status == STATUS_SUCCESS {
		name := unicodeString(value)
		data: [256]u8
		length: u32
		status = NtQueryValueKey(
			key,
			&name,
			KEY_VALUE_PARTIAL_INFORMATION,
			raw_data(data[:]),
			len(data),
			&length,
		)
	}
	return ofStatus(status)
}

@(private = "file")
openProcess :: proc(pidText: string, access: u32) -> Result {
	pid, _ := strconv.parse_uint(pidText, 10)
	attributes := windows.OBJECT_ATTRIBUTES {
		Length = size_of(windows.OBJECT_ATTRIBUTES),
	}
	client := ClientID {
		process = uintptr(pid),
	}
	process: windows.HANDLE
	return ofStatus(NtOpenProcess(&process, access, &attributes, &client))
}

@(private = "file")
notLoaded :: proc(library: string) -> Result {
	return {
		outcome = .NotReached,
		code = windows.GetLastError(),
		text = strings.concatenate({library, " does not load"}),
	}
}

@(private = "file")
connectSocket :: proc(portText: string) -> Result {
	library := windows.LoadLibraryW(windows.L("ws2_32.dll"))
	if library == nil {
		return notLoaded("ws2_32.dll")
	}
	Startup :: #type proc "system" (version: u16, data: rawptr) -> i32
	Socket :: #type proc "system" (family, type, protocol: i32) -> uintptr
	Connect :: #type proc "system" (socket: uintptr, address: rawptr, length: i32) -> i32
	Error :: #type proc "system" () -> i32
	startup := Startup(windows.GetProcAddress(library, "WSAStartup"))
	socket := Socket(windows.GetProcAddress(library, "socket"))
	connect := Connect(windows.GetProcAddress(library, "connect"))
	lastError := Error(windows.GetProcAddress(library, "WSAGetLastError"))
	data: [1024]u8
	if error := startup(0x0202, raw_data(data[:])); error != 0 {
		return {outcome = .Refused, code = u32(error), text = "WSAStartup"}
	}
	handle := socket(windows.AF_INET, windows.SOCK_STREAM, 0)
	if handle == max(uintptr) {
		return {outcome = .Refused, code = u32(lastError()), text = "socket"}
	}
	port, _ := strconv.parse_uint(portText, 10)
	address: struct {
		family:  u16le,
		port:    u16be,
		address: [4]u8,
		zero:    [8]u8,
	}
	address = {
		family  = u16le(windows.AF_INET),
		port    = u16be(port),
		address = {127, 0, 0, 1},
	}
	if connect(handle, &address, size_of(address)) != 0 {
		return {outcome = .Refused, code = u32(lastError()), text = "connect"}
	}
	return {outcome = .Worked}
}

@(private = "file")
win32u: windows.HMODULE

// The library that holds nothing but the calls into the kernel's window system, below user32.
// Someone who took the decoder over can make these calls without any library. So that the attempt
// shows what the kernel says to them, it is loaded while that is still possible.
loadWindowSystemCalls :: proc() {
	win32u = windows.LoadLibraryW(windows.L("win32u.dll"))
}

@(private = "file")
useWindowSystem :: proc(what: blocks.Attempt) -> Result {
	user32 := windows.LoadLibraryW(windows.L("user32.dll"))
	if what == .WindowSystemCall {
		if win32u == nil {
			return notLoaded("win32u.dll")
		}
		Foreground :: #type proc "system" () -> uintptr
		window := Foreground(windows.GetProcAddress(win32u, "NtUserGetForegroundWindow"))()
		// The kernel's refusal of the whole call comes back as if it were the window.
		if window == 0 || window & 0xf000_0000 == 0xc000_0000 {
			return {outcome = .Refused, code = u32(window)}
		}
		return {outcome = .Worked}
	}
	if user32 == nil {
		return notLoaded("user32.dll")
	}
	if what == .Clipboard {
		Open :: #type proc "system" (owner: windows.HWND) -> windows.BOOL
		result := ofBool(Open(windows.GetProcAddress(user32, "OpenClipboard"))(nil))
		Close :: #type proc "system" () -> windows.BOOL
		Close(windows.GetProcAddress(user32, "CloseClipboard"))()
		return result
	}
	Create :: #type proc "system" (
		extendedStyle: u32,
		class, title: windows.wstring,
		style: u32,
		x, y, width, height: i32,
		parent, menu, instance, parameter: rawptr,
	) -> windows.HWND
	create := Create(windows.GetProcAddress(user32, "CreateWindowExW"))
	// Without WS_VISIBLE nobody sees it.
	return ofBool(
		create(0, windows.L("STATIC"), nil, 0, 0, 0, 10, 10, nil, nil, nil, nil) != nil,
	)
}

@(private = "file")
touch :: proc(memory: rawptr, bytes: int) {
	for offset := 0; offset < bytes; offset += 4096 {
		intrinsics.volatile_store((^u8)(uintptr(memory) + uintptr(offset)), 1)
	}
}

@(private = "file")
takeMemory :: proc() -> (result: Result) {
	for result.megabytes < blocks.MEMORY_ATTEMPT_MB_MAX {
		bytes := MEMORY_STEP_MB * MEGABYTE
		memory := windows.VirtualAlloc(
			nil,
			uint(bytes),
			windows.MEM_COMMIT | windows.MEM_RESERVE,
			windows.PAGE_READWRITE,
		)
		if memory == nil {
			result.code = windows.GetLastError()
			return
		}
		touch(memory, bytes)
		result.megabytes += MEMORY_STEP_MB
	}
	return
}

// Memory that belongs to a section and not to the process: is it counted?
@(private = "file")
takeSharedMemory :: proc() -> (result: Result) {
	for result.megabytes < blocks.MEMORY_ATTEMPT_MB_MAX {
		bytes := SHARED_MEMORY_STEP_MB * MEGABYTE
		section := windows.CreateFileMappingW(
			windows.INVALID_HANDLE_VALUE,
			nil,
			windows.PAGE_READWRITE,
			0,
			u32(bytes),
			nil,
		)
		if section == nil {
			result.code = windows.GetLastError()
			return
		}
		memory := windows.MapViewOfFile(section, windows.FILE_MAP_WRITE, 0, 0, 0)
		if memory == nil {
			result.code = windows.GetLastError()
			return
		}
		touch(memory, bytes)
		result.megabytes += SHARED_MEMORY_STEP_MB
	}
	return
}

@(private = "file")
listHandles :: proc() -> Result {
	snapshotBytes := make([]u8, 256 * 1024)
	length: u32
	status := windows.NTSTATUS(
		windows.NtQueryInformationProcess(
			windows.GetCurrentProcess(),
			windows.PROCESS_INFO_CLASS(PROCESS_HANDLE_INFORMATION),
			raw_data(snapshotBytes),
			u32(len(snapshotBytes)),
			&length,
		),
	)
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	snapshot := (^HandleSnapshot)(raw_data(snapshotBytes))
	entries := ([^]HandleEntry)(&snapshot.entries)[:snapshot.count]
	lines := strings.builder_make()
	for entry in entries {
		fmt.sbprintf(
			&lines,
			"%s, access 0x%x%s%s\n",
			objectText(entry.handle, OBJECT_TYPE_INFORMATION),
			entry.grantedAccess,
			entry.handle == windows.GetStdHandle(windows.STD_INPUT_HANDLE) ? ", input" : "",
			entry.handle == windows.GetStdHandle(windows.STD_OUTPUT_HANDLE) ? ", output" : "",
		)
		if name := objectText(entry.handle, OBJECT_NAME_INFORMATION); name != "" {
			fmt.sbprintf(&lines, "    %s\n", name)
		}
	}
	return {outcome = .Worked, text = strings.to_string(lines)}
}

// Both kinds of answer start with a UNICODE_STRING.
@(private = "file")
objectText :: proc(handle: windows.HANDLE, class: i32) -> string {
	buffer: [2048]u64
	length: u32
	if NtQueryObject(handle, class, raw_data(buffer[:]), size_of(buffer), &length) !=
	   STATUS_SUCCESS {
		return ""
	}
	name := (^windows.UNICODE_STRING)(raw_data(buffer[:]))
	if name.Length == 0 {
		return ""
	}
	text, _ := windows.utf16_to_utf8(([^]u16)(name.Buffer)[:name.Length / 2])
	return text
}
