package picture_decoder

// The decoder's part of its lock-down on Windows (#142, section 3 of
// docs/plan/2026-12-24-image-previews.md). The client has done the rest before the process ran
// (client/picturehost/lockdown_windows_amd64.odin): a token without any rights, a job with one
// process and a memory limit, and rules against windows, other programs, new code and other
// people's libraries.
//
// A process with such a token cannot load Windows' own libraries. So its first thread was started
// with a better one, and that has to go before the first byte of a picture is read, together with
// what the libraries opened with it.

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
		return giveUpStartToken() && closeHandlesOfTheStart()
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

// Rights are checked when something is opened and not when it is used, so what Windows' libraries
// opened with the better token stays open: a connection to csrss.exe (an ALPC port), the folder
// System32, the list of the system's libraries (\KnownDlls) and two registry keys. The libraries
// need none of it for what the decoder still does. Everything of such a kind is closed, whatever it
// is, so that what another Windows opens goes too.
@(private = "file")
closeHandlesOfTheStart :: proc() -> bool {
	storage: [1024]HandleEntry // 40 KB; a decoder has about 40 handles
	length: u32
	status := windows.NtQueryInformationProcess(
		windows.GetCurrentProcess(),
		windows.PROCESS_INFO_CLASS(PROCESS_HANDLE_INFORMATION),
		&storage,
		size_of(storage),
		&length,
	)
	if windows.NTSTATUS(status) != STATUS_SUCCESS {
		return false
	}
	snapshot := (^HandleSnapshot)(&storage)
	for entry in ([^]HandleEntry)(&snapshot.entries)[:snapshot.count] {
		if isStandardHandle(entry.handle) {
			continue
		}
		opensMore, known := canOpenMore(entry.handle)
		if !known || opensMore && NtClose(entry.handle) != STATUS_SUCCESS {
			return false
		}
	}
	return true
}

// Whether the handle leads to something outside the process.
@(private = "file")
canOpenMore :: proc(handle: windows.HANDLE) -> (opensMore, known: bool) {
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
		return false, false
	}
	name := (^windows.UNICODE_STRING)(&buffer)
	text := ([^]u16)(name.Buffer)[:name.Length / 2]
	for type in ([?]string{"ALPC Port", "Directory", "File", "Key", "Section", "SymbolicLink"}) {
		if len(text) != len(type) {
			continue
		}
		same := true
		for unit, index in text {
			same &&= unit == u16(type[index])
		}
		if same {
			return true, true
		}
	}
	return false, true
}
