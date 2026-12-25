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
//
// No thread may start after that. Windows' libraries then use a handle that is closed here, and
// Windows ends the process for it (C0000008). Every process has a thread pool in which Windows does
// work of its own, so that goes too (KINDS_THAT_MAY_STAY).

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
	NtQueryInformationThread :: proc(
		thread: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
		resultLength: ^u32,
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

// THREAD_BASIC_INFORMATION
@(private = "file")
ThreadInformation :: struct {
	exitStatus:          windows.NTSTATUS,
	environment:         rawptr,
	process, thread:     uintptr,
	affinity:            uintptr,
	priority, basic:     i32,
}
#assert(size_of(ThreadInformation) == 48)

// The kinds of handles a decoder may keep: with these a program waits, wakes its own threads and
// keeps their work in order, and nothing else can be reached or changed. Handles of its own threads
// and the two pipes may stay too. What is not named here is closed, so that a kind which only
// another Windows leaves from the start does not stay unseen. The trial (dev/tools/
// picture-lockdown-trial) shows which kinds a computer has.
//
// Not the kinds of the thread pool, though nothing could be reached with them: Timer, IRTimer,
// IoCompletion, TpWorkerFactory and WaitCompletionPacket. While they are open, Windows 11 and
// Server 2025 start a thread in the pool 300 s after the process, and it does not survive that.
// Without them Windows starts none.
@(rodata)
KINDS_THAT_MAY_STAY := [?]string {
	"Event",
	"Mutant",
	"Semaphore",
	"EtwRegistration",
}
@(private = "file")
THREAD :: "Thread"

// Always true: the job ends this process with the client, which had it in there from the start.
prepareProcess :: proc(_: []string) -> bool {
	when TEST_ATTEMPTS {
		prepareAttempts()
	}
	return true
}

// The job limits the memory, so memoryBytes is the client's to know. Read input only when this
// returns true.
lockDown :: proc(memoryBytes: int) -> (ok: bool) {
	when NO_LOCKDOWN {
		showUsage(NO_LOCKDOWN_MARK)
		return true
	} else {
		keepIntegrity, keepToken := false, false
		when TEST_ATTEMPTS {
			// What the check must notice by itself: the decoder ends when one of its steps fails.
			keepIntegrity, keepToken = isStandIn(.KeepsIntegrity), isStandIn(.KeepsToken)
		}
		return(
			giveUpStartToken() &&
			(keepIntegrity || lowerIntegrity()) &&
			closeHandlesOfTheStart(keepToken) \
		)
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
		if (kindOf(entry.handle) or_return) == .Token {
			// It need not be this process's own, so what counts is what the process has afterwards.
			NtSetInformationToken(
				entry.handle,
				TOKEN_INTEGRITY_LEVEL,
				&label,
				size_of(label) + size_of(untrusted),
			)
		}
	}
	return hasLowestIntegrity()
}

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
// need none of it for what the decoder still does. So everything is closed that is not of a kind
// that may stay, a token too: a thread can take one it has a handle of. A decoder that still holds
// something else afterwards decodes nothing.
@(private = "file")
closeHandlesOfTheStart :: proc(keepToken: bool) -> bool {
	handles: OwnHandles
	for entry in OwnHandles_list(&handles) or_return {
		kind := kindOf(entry.handle) or_return
		if kind == .MayStay || kind == .Token && keepToken {
			continue
		}
		if NtClose(entry.handle) != STATUS_SUCCESS {
			return false
		}
	}
	return keepToken || holdsNothingElse()
}

// Whether the process holds only what it may.
holdsNothingElse :: proc() -> bool {
	handles: OwnHandles
	for entry in OwnHandles_list(&handles) or_return {
		if (kindOf(entry.handle) or_return) != .MayStay {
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

@(private)
HandleKind :: enum u8 {
	MayStay,
	Token,
	Other,
}

@(private)
kindOf :: proc(handle: windows.HANDLE) -> (kind: HandleKind, known: bool) {
	if isStandardHandle(handle) {
		return .MayStay, true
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
		return .Other, false
	}
	name := (^windows.UNICODE_STRING)(&buffer)
	text := ([^]u16)(name.Buffer)[:name.Length / 2]
	if isText(text, "Token") {
		return .Token, true
	}
	for type in KINDS_THAT_MAY_STAY {
		if isText(text, type) {
			return .MayStay, true
		}
	}
	return isText(text, THREAD) && isOwnThread(handle) ? .MayStay : .Other, true
}

@(private = "file")
isOwnThread :: proc(handle: windows.HANDLE) -> bool {
	THREAD_BASIC_INFORMATION :: 0
	information: ThreadInformation
	length: u32
	return(
		NtQueryInformationThread(
			handle,
			THREAD_BASIC_INFORMATION,
			&information,
			size_of(information),
			&length,
		) ==
			STATUS_SUCCESS &&
		information.process == uintptr(windows.GetCurrentProcessId()) \
	)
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
