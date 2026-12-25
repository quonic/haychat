package picture_attempts

// The kernel's own calls. Whoever takes a program over is not bound to the libraries above them,
// so a library that does not load is no protection, and the attempts go below it where they can.

import "core:sys/windows"

foreign import ntdll "system:ntdll.lib"

@(default_calling_convention = "system")
foreign ntdll {
	NtSetInformationThread :: proc(
		thread: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
	) -> windows.NTSTATUS ---
	NtQueryInformationToken :: proc(
		token: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
	NtImpersonateAnonymousToken :: proc(thread: windows.HANDLE) -> windows.NTSTATUS ---
	NtQuerySystemInformation :: proc(
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
	NtOpenDirectoryObject :: proc(
		directory: ^windows.HANDLE,
		access: u32,
		attributes: ^windows.OBJECT_ATTRIBUTES,
	) -> windows.NTSTATUS ---
	NtEnumerateKey :: proc(
		key: windows.HANDLE,
		index: u32,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
	NtDeviceIoControlFile :: proc(
		file, event: windows.HANDLE,
		routine, routineContext: rawptr,
		block: ^windows.IO_STATUS_BLOCK,
		code: u32,
		input: rawptr,
		inputLength: u32,
		output: rawptr,
		outputLength: u32,
	) -> windows.NTSTATUS ---
	NtAlpcQueryInformation :: proc(
		port: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
	NtOpenKey :: proc(
		key: ^windows.HANDLE,
		access: u32,
		attributes: ^windows.OBJECT_ATTRIBUTES,
	) -> windows.NTSTATUS ---
	NtQueryValueKey :: proc(
		key: windows.HANDLE,
		name: ^windows.UNICODE_STRING,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
	NtSetValueKey :: proc(
		key: windows.HANDLE,
		name: ^windows.UNICODE_STRING,
		index, type: u32,
		data: rawptr,
		length: u32,
	) -> windows.NTSTATUS ---
	NtOpenProcess :: proc(
		process: ^windows.HANDLE,
		access: u32,
		attributes: ^windows.OBJECT_ATTRIBUTES,
		client: ^ClientID,
	) -> windows.NTSTATUS ---
	NtOpenSection :: proc(
		section: ^windows.HANDLE,
		access: u32,
		attributes: ^windows.OBJECT_ATTRIBUTES,
	) -> windows.NTSTATUS ---
	NtQueryObject :: proc(
		handle: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
}

// Stands for the thread's own token, as GetCurrentThreadToken does.
CURRENT_THREAD_TOKEN := windows.HANDLE(~uintptr(4))

ClientID :: struct {
	process: uintptr,
	thread:  uintptr,
}

STATUS_SUCCESS :: windows.NTSTATUS(0)
STATUS_NO_TOKEN :: windows.NTSTATUS(-0x3fff_ff84) // 0xC000007C
THREAD_IMPERSONATION_TOKEN :: 5
TOKEN_GROUPS :: 2
TOKEN_TYPE :: 8
TOKEN_INTEGRITY_LEVEL :: 25
TOKEN_IS_APP_CONTAINER :: 29
SYSTEM_PROCESS_INFORMATION :: 5
ALPC_SERVER_SESSION_INFORMATION :: 12
OBJECT_NAME_INFORMATION :: 1
OBJECT_TYPE_INFORMATION :: 2
PROCESS_HANDLE_INFORMATION :: 51
OBJ_CASE_INSENSITIVE :: 0x40

HandleEntry :: struct {
	handle:        windows.HANDLE,
	handleCount:   uintptr,
	pointerCount:  uintptr,
	grantedAccess: u32,
	typeIndex:     u32,
	attributes:    u32,
	reserved:      u32,
}

HandleSnapshot :: struct {
	count:    uintptr,
	reserved: uintptr,
	entries:  [1]HandleEntry,
}

// One process in the answer to SYSTEM_PROCESS_INFORMATION; more follows.
ProcessEntry :: struct {
	next, threads: u32, // next: bytes to the following one, 0 for the last
	reserved:      [6]u64,
	name:          windows.UNICODE_STRING,
	basePriority:  i32,
	pid:           uintptr,
}
#assert(offset_of(ProcessEntry, pid) == 0x50)

// The text lives in the temporary allocator.
unicodeString :: proc(text: string) -> windows.UNICODE_STRING {
	units := windows.utf8_to_utf16(text)
	return {
		Length        = u16(len(units) * 2),
		MaximumLength = u16(len(units) * 2),
		Buffer        = raw_data(units),
	}
}

// With a parent, the name is looked up from there.
objectAttributes :: proc(
	name: ^windows.UNICODE_STRING,
	parent: windows.HANDLE = nil,
) -> windows.OBJECT_ATTRIBUTES {
	return {
		Length        = size_of(windows.OBJECT_ATTRIBUTES),
		RootDirectory = parent,
		ObjectName    = name,
		Attributes    = OBJ_CASE_INSENSITIVE,
	}
}
