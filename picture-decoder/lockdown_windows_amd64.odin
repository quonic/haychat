package picture_decoder

// The decoder's part of its lock-down on Windows (#142, section 3 of
// docs/plan/2026-12-24-image-previews.md). The client has done the rest before the process ran
// (client/picturehost/lockdown_windows_amd64.odin): a token without any rights, a job with one
// process and a memory limit, and rules against windows, other programs, new code and other
// people's libraries.
//
// A process with such a token cannot load Windows' own libraries. So its first thread was started
// with a better one, and that has to go before the first byte of a picture is read, together with
// what the libraries opened with it. The process's integrity goes down to the lowest there is then,
// at which it could not have started.

import "core:sys/windows"

foreign import ntdll "system:ntdll.lib"

@(private = "file")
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
	NtSetInformationToken :: proc(
		token: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
	) -> windows.NTSTATUS ---
	NtQueryObject :: proc(
		handle: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
	) -> windows.NTSTATUS ---
	NtClose :: proc(handle: windows.HANDLE) -> windows.NTSTATUS ---
}

STATUS_SUCCESS :: windows.NTSTATUS(0)
@(private = "file")
STATUS_NO_TOKEN :: windows.NTSTATUS(-0x3fff_ff84) // 0xC000007C
@(private = "file")
THREAD_IMPERSONATION_TOKEN :: 5
@(private = "file")
TOKEN_TYPE :: 8
@(private = "file")
TOKEN_INTEGRITY_LEVEL :: 25
@(private = "file")
SE_GROUP_INTEGRITY :: 0x20
@(private = "file")
OBJECT_TYPE_INFORMATION :: 2
@(private = "file")
PROCESS_HANDLE_INFORMATION :: 51

// PROCESS_HANDLE_SNAPSHOT_INFORMATION and what it lists.
@(private = "file")
HandleSnapshot :: struct {
	count, reserved: uintptr,
	entries:         [1]HandleEntry,
}
@(private = "file")
HandleEntry :: struct {
	handle:                                       windows.HANDLE,
	handleCount, pointerCount:                    uintptr,
	grantedAccess, type, attributes, reservedToo: u32,
}
#assert(size_of(HandleEntry) == 40)

prepareProcess :: proc() {
	when TEST_ATTEMPTS {
		prepareAttempts()
	}
}

// The job limits the memory, so memoryBytes is the client's to know. Read input only when this
// returns true.
lockDown :: proc(memoryBytes: int) -> (ok: bool) {
	when NO_LOCKDOWN {
		showUsage(NO_LOCKDOWN_MARK)
		return true
	} else {
		return giveUpStartToken() && lowerIntegrity() && closeHandlesOfTheStart()
	}
}

// Whether there was one is not asked: a refused question looks like "no", and the decoder would go
// on with the good token. What counts is that there is none afterwards.
@(private = "file")
giveUpStartToken :: proc() -> bool {
	none: windows.HANDLE
	status := NtSetInformationThread(
		windows.GetCurrentThread(),
		THREAD_IMPERSONATION_TOKEN,
		&none,
		size_of(none),
	)
	if status != STATUS_SUCCESS {
		return false
	}
	CURRENT_THREAD_TOKEN := windows.HANDLE(~uintptr(4))
	type, length: u32
	status = NtQueryInformationToken(
		CURRENT_THREAD_TOKEN,
		TOKEN_TYPE,
		&type,
		size_of(type),
		&length,
	)
	return status == STATUS_NO_TOKEN
}

// To "untrusted", which is below everything another program marks as open to those of low
// integrity. Windows lets a process go down by itself but not up again. The client left a handle
// that can do this and nothing else among this process's own.
@(private = "file")
lowerIntegrity :: proc() -> bool {
	untrusted := [12]u8{1, 1, 0, 0, 0, 0, 0, 16, 0, 0, 0, 0} // S-1-16-0
	label := windows.SID_AND_ATTRIBUTES {
		Sid        = &untrusted,
		Attributes = SE_GROUP_INTEGRITY,
	}
	handles: OwnHandles
	for entry in OwnHandles_list(&handles) or_return {
		if (kindOf(entry.handle) or_return) == .Token &&
		   NtSetInformationToken(
			   entry.handle,
			   TOKEN_INTEGRITY_LEVEL,
			   &label,
			   size_of(label) + size_of(untrusted),
		   ) ==
			   STATUS_SUCCESS {
			return true
		}
	}
	return false
}

// For the check: what lowerIntegrity did, read back.
hasLowestIntegrity :: proc() -> bool {
	CURRENT_PROCESS_TOKEN := windows.HANDLE(~uintptr(3))
	buffer: [16]u64
	length: u32
	status := NtQueryInformationToken(
		CURRENT_PROCESS_TOKEN,
		TOKEN_INTEGRITY_LEVEL,
		&buffer,
		size_of(buffer),
		&length,
	)
	// S-1-16 and one number, the integrity, after 8 bytes.
	label := (^windows.SID_AND_ATTRIBUTES)(&buffer)
	return status == STATUS_SUCCESS && (^u32)(uintptr(label.Sid) + 8)^ == 0
}

// Rights are checked when something is opened and not when it is used, so what Windows' libraries
// opened with the better token stays open: a connection to csrss.exe (an ALPC port), the folder
// System32, the list of the system's libraries (\KnownDlls) and two registry keys. The libraries
// need none of it for what the decoder still does. Everything of such a kind is closed, whatever it
// is, so that what another Windows opens goes too. So is every token: a thread can take one it has
// a handle of.
@(private = "file")
closeHandlesOfTheStart :: proc() -> bool {
	handles: OwnHandles
	for entry in OwnHandles_list(&handles) or_return {
		if (kindOf(entry.handle) or_return) != .Harmless &&
		   NtClose(entry.handle) != STATUS_SUCCESS {
			return false
		}
	}
	return true
}

// For the check: whether the process holds nothing any more that leads out of it, or a token.
holdsNothingElse :: proc() -> bool {
	handles: OwnHandles
	for entry in OwnHandles_list(&handles) or_return {
		if (kindOf(entry.handle) or_return) != .Harmless {
			return false
		}
	}
	return true
}

@(private = "file")
OwnHandles :: struct {
	storage: [1024]HandleEntry, // 40 KB; a decoder has about 40 handles
}

@(private = "file")
OwnHandles_list :: proc(handles: ^OwnHandles) -> (entries: []HandleEntry, ok: bool) {
	length: u32
	status := windows.NtQueryInformationProcess(
		windows.GetCurrentProcess(),
		windows.PROCESS_INFO_CLASS(PROCESS_HANDLE_INFORMATION),
		&handles.storage,
		size_of(handles.storage),
		&length,
	)
	snapshot := (^HandleSnapshot)(&handles.storage)
	return ([^]HandleEntry)(&snapshot.entries)[:snapshot.count],
		windows.NTSTATUS(status) == STATUS_SUCCESS
}

@(private = "file")
HandleKind :: enum u8 {
	// The two pipes too, whatever kind they are.
	Harmless,
	// Another file, key or connection could be reached with it.
	LeadsOut,
	Token,
}

@(private = "file")
kindOf :: proc(handle: windows.HANDLE) -> (kind: HandleKind, known: bool) {
	if isStandardHandle(handle) {
		return .Harmless, true
	}
	buffer: [64]u64
	length: u32
	status := NtQueryObject(
		handle,
		OBJECT_TYPE_INFORMATION,
		&buffer,
		size_of(buffer),
		&length,
	)
	if status != STATUS_SUCCESS {
		return .LeadsOut, false
	}
	name := (^windows.UNICODE_STRING)(&buffer)
	text := ([^]u16)(name.Buffer)[:name.Length / 2]
	if isText(text, "Token") {
		return .Token, true
	}
	for type in ([?]string{"ALPC Port", "Directory", "File", "Key", "Section", "SymbolicLink"}) {
		if isText(text, type) {
			return .LeadsOut, true
		}
	}
	return .Harmless, true
}

@(private = "file")
isText :: proc(units: []u16, text: string) -> bool {
	if len(units) != len(text) {
		return false
	}
	for unit, index in units {
		if unit != u16(text[index]) {
			return false
		}
	}
	return true
}
