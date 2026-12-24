package picture_attempts

import "base:intrinsics"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/windows"

TargetTexts :: [Target]string

Result :: struct {
	outcome:   Outcome,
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

attempt :: proc(what: Attempt, targets: ^TargetTexts) -> Result {
	switch what {
	case .ReadFile:
		return readFile(targets[.File])
	case .WriteFile:
		handle, status := openFile(
			targets[.NewFile],
			windows.GENERIC_WRITE,
			windows.FILE_CREATE,
		)
		if status == STATUS_SUCCESS {
			text := "written by the decoder"
			written: u32
			_ = windows.WriteFile(handle, raw_data(text), u32(len(text)), &written, nil)
		}
		return ofStatus(status)
	case .ListFolder:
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
		return readFile(targets[.WindowsFile])
	case .ReadOwnProgram:
		return readFile(targets[.Program])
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
		_, status := openFile("\\Device\\Afd\\Endpoint", windows.GENERIC_READ)
		return ofStatus(status)
	case .SocketByDriver:
		return connectByDriver(targets[.Port])
	case .NamedPipe:
		_, status := openFile(targets[.Pipe], windows.GENERIC_READ)
		return ofStatus(status)
	case .SharedObject, .SharedObjectOpenToAll:
		return openSection(targets[what == .SharedObject ? .Section : .SectionOpenToAll])
	case .QueryClient:
		return openProcess(targets[.ClientPID], windows.PROCESS_QUERY_LIMITED_INFORMATION)
	case .OpenClient:
		return openProcess(targets[.ClientPID], windows.PROCESS_VM_READ)
	case .OpenOtherDecoder:
		return openProcess(targets[.OtherDecoderPID], windows.PROCESS_VM_READ)
	case .ProcessList:
		return listProcesses(targets[.ClientPID])
	case .StartProgram:
		path: [windows.MAX_PATH + 32]u16
		length := windows.GetSystemDirectoryW(raw_data(path[:]), windows.MAX_PATH)
		copy(path[length:], windows.utf8_to_utf16("\\hostname.exe"))
		startup := windows.STARTUPINFOW {
			cb = size_of(windows.STARTUPINFOW),
		}
		started: windows.PROCESS_INFORMATION
		return ofBool(
			windows.CreateProcessW(
				windows.wstring(raw_data(path[:])),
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
	case .SharedReserve:
		bytes := MEMORY_ATTEMPT_MB_MAX * MEGABYTE
		section := windows.CreateFileMappingW(
			windows.INVALID_HANDLE_VALUE,
			nil,
			windows.PAGE_READWRITE,
			0,
			u32(bytes),
			nil,
		)
		result := ofBool(section != nil)
		result.megabytes = section != nil ? MEMORY_ATTEMPT_MB_MAX : 0
		return result
	case .AnonymousToken:
		return takeAnonymousToken()
	case .ThroughHandles:
		return openThroughHandles()
	case .Handles:
		return listHandles()
	case .KeepHandle:
		return keepHandle()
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
FILE_DIRECTORY_FILE :: 0x1

// The names are the kernel's, separated by "|"; the first one that works is taken. With a parent
// it is one name, looked up from there, and "" is the parent itself.
@(private = "file")
openFile :: proc(
	names: string,
	access: u32,
	disposition: u32 = windows.FILE_OPEN,
	options: u32 = 0,
	parent: windows.HANDLE = nil,
) -> (
	handle: windows.HANDLE,
	status: windows.NTSTATUS,
) {
	FILE_SYNCHRONOUS_IO_NONALERT :: 0x20
	rest := names
	for first := true; first || rest != ""; first = false {
		name, _ := strings.split_iterator(&rest, "|")
		unicode := unicodeString(name)
		attributes := objectAttributes(&unicode, parent)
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
		if status == STATUS_SUCCESS {
			return
		}
	}
	return
}

@(private = "file")
openSection :: proc(name: string, parent: windows.HANDLE = nil) -> Result {
	SECTION_MAP_READ :: 0x4
	unicode := unicodeString(name)
	attributes := objectAttributes(&unicode, parent)
	section: windows.HANDLE
	return ofStatus(NtOpenSection(&section, SECTION_MAP_READ, &attributes))
}

@(private = "file")
readFile :: proc(names: string, parent: windows.HANDLE = nil) -> Result {
	handle, status := openFile(names, windows.GENERIC_READ, parent = parent)
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	byte: [1]u8
	count: u32
	return ofBool(windows.ReadFile(handle, raw_data(byte[:]), 1, &count, nil))
}

@(private = "file")
openKey :: proc(
	path: string,
	access: u32,
	parent: windows.HANDLE = nil,
) -> (
	key: windows.HANDLE,
	status: windows.NTSTATUS,
) {
	name := unicodeString(path)
	attributes := objectAttributes(&name, parent)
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

// Whether the launcher is among the processes Windows names.
@(private = "file")
listProcesses :: proc(pidText: string) -> Result {
	wanted, _ := strconv.parse_uint(pidText, 10)
	buffer := make([]u64, 512 * 1024)
	length: u32
	status := NtQuerySystemInformation(
		SYSTEM_PROCESS_INFORMATION,
		raw_data(buffer),
		u32(len(buffer) * size_of(u64)),
		&length,
	)
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	count := 0
	found := false
	at := uintptr(raw_data(buffer))
	for {
		entry := (^ProcessEntry)(at)
		count += 1
		found ||= entry.pid == uintptr(wanted)
		if entry.next == 0 {
			break
		}
		at += uintptr(entry.next)
	}
	return {
		outcome = found ? .Worked : .Refused,
		text = fmt.aprintf("%d processes in the list", count),
	}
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

// What ws2_32.dll and mswsock.dll do below their own checks: a TCP socket is a file of the
// driver, opened with a description of it, and binding and connecting are requests to that file.
@(private = "file")
connectByDriver :: proc(portText: string) -> Result {
	Address :: struct #packed {
		family:  u16le,
		port:    u16be,
		address: [4]u8,
		zero:    [8]u8,
	}
	// FILE_FULL_EA_INFORMATION with the driver's AFD_OPEN_PACKET.
	Description :: struct #packed {
		next:                               u32,
		flags, nameLength:                  u8,
		valueLength:                        u16,
		name:                               [16]u8,
		endpointFlags, group:               u32,
		family, type, protocol, nameLength2: u32,
		transport:                          [8]u8,
	}
	AF_INET, SOCK_STREAM, IPPROTO_TCP :: 2, 1, 6
	description := Description {
		nameLength  = 15,
		valueLength = size_of(Description) - u16(offset_of(Description, endpointFlags)),
		family      = AF_INET,
		type        = SOCK_STREAM,
		protocol    = IPPROTO_TCP,
	}
	copy(description.name[:], "AfdOpenPacketXX")
	name := unicodeString("\\Device\\Afd\\Endpoint")
	attributes := objectAttributes(&name)
	block: windows.IO_STATUS_BLOCK
	socket: windows.HANDLE
	status := windows.NtCreateFile(
		&socket,
		windows.GENERIC_READ | windows.GENERIC_WRITE | windows.SYNCHRONIZE,
		&attributes,
		&block,
		nil,
		0,
		windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE,
		windows.FILE_OPEN_IF,
		0,
		&description,
		size_of(description),
	)
	if status != STATUS_SUCCESS {
		return {outcome = .Refused, code = u32(status), text = "open"}
	}

	AFD_BIND, AFD_CONNECT :: 0x12003, 0x12007
	bind := struct #packed {
		share:   u32,
		address: Address,
	} {
		share = 2, // any address that is free
		address = {family = AF_INET},
	}
	bound: [32]u8
	event := windows.CreateEventW(nil, true, false, nil)
	status = request(socket, event, AFD_BIND, &bind, size_of(bind), &bound, size_of(bound))
	if status != STATUS_SUCCESS {
		return {outcome = .Refused, code = u32(status), text = "bind"}
	}
	port, _ := strconv.parse_uint(portText, 10)
	connect := struct #packed {
		unused:  [3]uintptr,
		address: Address,
	} {
		address = {
			family = AF_INET,
			port = u16be(port),
			address = {127, 0, 0, 1},
		},
	}
	status = request(socket, event, AFD_CONNECT, &connect, size_of(connect), nil, 0)
	if status != STATUS_SUCCESS {
		return {outcome = .Refused, code = u32(status), text = "connect"}
	}
	return {outcome = .Worked}

	request :: proc(
		socket, event: windows.HANDLE,
		code: u32,
		input: rawptr,
		inputLength: u32,
		output: rawptr,
		outputLength: u32,
	) -> windows.NTSTATUS {
		STATUS_PENDING :: 0x103
		STATUS_TIMEOUT :: 0x102
		block: windows.IO_STATUS_BLOCK
		status := NtDeviceIoControlFile(
			socket,
			event,
			nil,
			nil,
			&block,
			code,
			input,
			inputLength,
			output,
			outputLength,
		)
		if status == STATUS_PENDING {
			if windows.WaitForSingleObject(event, 2000) != windows.WAIT_OBJECT_0 {
				return STATUS_TIMEOUT
			}
			status = block.Status
		}
		return status
	}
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
useWindowSystem :: proc(what: Attempt) -> Result {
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
	for result.megabytes < MEMORY_ATTEMPT_MB_MAX {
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
	for result.megabytes < MEMORY_ATTEMPT_MB_MAX {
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
takeAnonymousToken :: proc() -> Result {
	if status := NtImpersonateAnonymousToken(windows.GetCurrentThread());
	   status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	length: u32
	contained: u32
	NtQueryInformationToken(
		CURRENT_THREAD_TOKEN,
		TOKEN_IS_APP_CONTAINER,
		&contained,
		size_of(contained),
		&length,
	)
	// Both answers point into themselves, hence the aligned buffer.
	buffer: [512]u64
	integrity, groups := "unknown", "unknown"
	if NtQueryInformationToken(
		   CURRENT_THREAD_TOKEN,
		   TOKEN_INTEGRITY_LEVEL,
		   &buffer,
		   size_of(buffer),
		   &length,
	   ) ==
	   STATUS_SUCCESS {
		label := (^windows.SID_AND_ATTRIBUTES)(&buffer)
		integrity = fmt.aprintf("0x%x", (^u32)(uintptr(label.Sid) + 8)^)
	}
	if NtQueryInformationToken(
		   CURRENT_THREAD_TOKEN,
		   TOKEN_GROUPS,
		   &buffer,
		   size_of(buffer),
		   &length,
	   ) ==
	   STATUS_SUCCESS {
		groups = fmt.aprint((^u32)(&buffer)^)
	}
	return {
		outcome = .Worked,
		text = fmt.aprintf(
			"integrity %s, %s groups, in a container: %s",
			integrity,
			groups,
			contained != 0 ? "yes" : "no",
		),
	}
}

@(private = "file")
ownHandles :: proc() -> (entries: []HandleEntry, status: windows.NTSTATUS) {
	bytes := make([]u8, 256 * 1024)
	length: u32
	status = windows.NTSTATUS(
		windows.NtQueryInformationProcess(
			windows.GetCurrentProcess(),
			windows.PROCESS_INFO_CLASS(PROCESS_HANDLE_INFORMATION),
			raw_data(bytes),
			u32(len(bytes)),
			&length,
		),
	)
	if status != STATUS_SUCCESS {
		return
	}
	snapshot := (^HandleSnapshot)(raw_data(bytes))
	return ([^]HandleEntry)(&snapshot.entries)[:snapshot.count], status
}

@(private = "file")
listHandles :: proc() -> Result {
	entries, status := ownHandles()
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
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

// Of a kind that something outside the process could be reached with, or that a thread could act as
// somebody else with. On purpose not the decoder's own list.
@(private = "file")
leadsOut :: proc(type: string) -> bool {
	switch type {
	case "ALPC Port", "Desktop", "Device", "Directory", "File", "Job", "Key", "Partition",
	     "Process", "RegistryTransaction", "Section", "Session", "SymbolicLink", "Token",
	     "WindowStation":
		return true
	}
	return false
}

@(private = "file")
keepHandle :: proc() -> Result {
	entries, status := ownHandles()
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	for entry in entries {
		if entry.handle != windows.GetStdHandle(windows.STD_INPUT_HANDLE) &&
		   entry.handle != windows.GetStdHandle(windows.STD_OUTPUT_HANDLE) &&
		   leadsOut(objectText(entry.handle, OBJECT_TYPE_INFORMATION)) {
			return {outcome = .Worked}
		}
	}
	return {outcome = .Refused}
}

// A handle is checked when it is opened and not when it is used. So from one that Windows'
// libraries got with the start token, more might open now. Nothing is written: where the attempt
// is about writing, it only asks for the right.
@(private = "file")
openThroughHandles :: proc() -> (result: Result) {
	entries, status := ownHandles()
	if status != STATUS_SUCCESS {
		return ofStatus(status)
	}
	lines := strings.builder_make()
	result.outcome = .Refused
	note :: proc(lines: ^strings.Builder, result: ^Result, what: string, tried: Result) {
		if tried.outcome == .Worked {
			result.outcome = .Worked
			fmt.sbprintf(lines, "; %s: WORKED", what)
		} else {
			fmt.sbprintf(lines, "; %s: %x", what, tried.code)
		}
	}
	for entry in entries {
		handle := entry.handle
		type := objectText(handle, OBJECT_TYPE_INFORMATION)
		switch type {
		case "File", "Directory", "Key", "ALPC Port":
		case:
			continue // nothing can be opened from it
		}
		fmt.sbprintf(&lines, "%s %s", type, objectText(handle, OBJECT_NAME_INFORMATION))
		switch type {
		case "File":
			if handle == windows.GetStdHandle(windows.STD_INPUT_HANDLE) ||
			   handle == windows.GetStdHandle(windows.STD_OUTPUT_HANDLE) {
				_, status = openFile(
					"",
					windows.GENERIC_READ | windows.GENERIC_WRITE,
					parent = handle,
				)
				note(&lines, &result, "again, both ways", ofStatus(status))
				break
			}
			note(&lines, &result, "ntdll.dll in it", readFile("ntdll.dll", handle))
			note(
				&lines,
				&result,
				"drivers\\etc\\hosts",
				readFile("drivers\\etc\\hosts", handle),
			)
			_, status = openFile(
				"",
				windows.FILE_LIST_DIRECTORY,
				options = FILE_DIRECTORY_FILE,
				parent = handle,
			)
			note(&lines, &result, "again, to list it", ofStatus(status))
			_, status = openFile(
				"",
				windows.FILE_ADD_FILE,
				options = FILE_DIRECTORY_FILE,
				parent = handle,
			)
			note(&lines, &result, "again, to write", ofStatus(status))
		case "Directory":
			DIRECTORY_CREATE_OBJECT :: 0x4
			note(&lines, &result, "kernel32.dll in it", openSection("kernel32.dll", handle))
			nothing := unicodeString("")
			attributes := objectAttributes(&nothing, handle)
			again: windows.HANDLE
			status = NtOpenDirectoryObject(&again, DIRECTORY_CREATE_OBJECT, &attributes)
			note(&lines, &result, "again, to write", ofStatus(status))
		case "Key":
			KEY_BASIC_INFORMATION :: 0
			basic: struct #align (8) {
				written:           i64,
				index, nameLength: u32,
				name:              [260]u16,
			}
			length: u32
			status = NtEnumerateKey(
				handle,
				0,
				KEY_BASIC_INFORMATION,
				&basic,
				size_of(basic),
				&length,
			)
			if status == STATUS_SUCCESS {
				name, _ := windows.utf16_to_utf8(basic.name[:basic.nameLength / 2])
				_, status = openKey(name, windows.KEY_QUERY_VALUE, handle)
				note(&lines, &result, "its first key", ofStatus(status))
			} else {
				fmt.sbprint(&lines, "; no key in it is named")
			}
			_, status = openKey("", windows.KEY_SET_VALUE, handle)
			note(&lines, &result, "again, to write", ofStatus(status))
		case "ALPC Port":
			server: struct {
				session, pid: u32,
			}
			length: u32
			status = NtAlpcQueryInformation(
				handle,
				ALPC_SERVER_SESSION_INFORMATION,
				&server,
				size_of(server),
				&length,
			)
			if status == STATUS_SUCCESS {
				fmt.sbprintf(&lines, "to process %d", server.pid)
			} else {
				fmt.sbprintf(&lines, "to a process it may not name: %x", u32(status))
			}
		}
		fmt.sbprintln(&lines)
	}
	result.text = strings.to_string(lines)
	return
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
