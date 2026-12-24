package trial_decoder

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
TOKEN_TYPE :: 8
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

// The text lives in the temporary allocator.
unicodeString :: proc(text: string) -> windows.UNICODE_STRING {
	units := windows.utf8_to_utf16(text)
	return {
		Length        = u16(len(units) * 2),
		MaximumLength = u16(len(units) * 2),
		Buffer        = raw_data(units),
	}
}

objectAttributes :: proc(name: ^windows.UNICODE_STRING) -> windows.OBJECT_ATTRIBUTES {
	return {
		Length     = size_of(windows.OBJECT_ATTRIBUTES),
		ObjectName = name,
		Attributes = OBJ_CASE_INSENSITIVE,
	}
}
