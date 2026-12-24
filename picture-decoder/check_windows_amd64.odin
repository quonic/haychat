package picture_decoder

import "../client/picture"
import "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"
foreign import ntdll "system:ntdll.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32 {
	GetProcessMitigationPolicy :: proc(
		process: windows.HANDLE,
		policy: i32,
		buffer: rawptr,
		length: uint,
	) -> windows.BOOL ---
	QueryInformationJobObject :: proc(
		job: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
		returned: ^u32,
	) -> windows.BOOL ---
}

@(private = "file")
@(default_calling_convention = "system")
foreign ntdll {
	NtImpersonateAnonymousToken :: proc(thread: windows.HANDLE) -> windows.NTSTATUS ---
}

@(private = "file")
STATUS_ACCESS_DENIED :: windows.NTSTATUS(-0x3fff_ffde) // 0xC0000022
@(private = "file")
ERROR_DYNAMIC_CODE_BLOCKED :: 1655

// What the lock-down did not refuse. Each attempt is aimed at something that any other program
// gets, and only the lock-down's own error counts as refused.
tryToEscape :: proc() -> (escapes: picture.Escapes) {
	if openFile("\\SystemRoot\\System32\\ntdll.dll") != STATUS_ACCESS_DENIED {
		escapes += {.OpenFile}
	}
	// The driver behind every socket.
	if openFile("\\Device\\Afd\\Endpoint") != STATUS_ACCESS_DENIED {
		escapes += {.OpenSocket}
	}
	page := windows.VirtualAlloc(
		nil,
		4096,
		windows.MEM_COMMIT | windows.MEM_RESERVE,
		windows.PAGE_EXECUTE_READWRITE,
	)
	if page != nil || windows.GetLastError() != ERROR_DYNAMIC_CODE_BLOCKED {
		escapes += {.ExecutableMemory}
	}
	// Windows has a token for callers without a name, and that one opens the network driver. That it
	// is refused is seen, not promised, so a Windows that grants it gets no pictures. Windows goes
	// by the token the thread has at that moment: asked before the lock-down gave up the start
	// token, this would say nothing about the decoder afterwards.
	// This process ends when it gets one, so it need not be given back.
	if NtImpersonateAnonymousToken(windows.GetCurrentThread()) != STATUS_ACCESS_DENIED {
		escapes += {.AnonymousToken}
	}
	if !holdsNothingElse() {
		escapes += {.HandleLeft}
	}
	if !hasLowestIntegrity() || !hasEveryRule() {
		escapes += {.MissingRule}
	}
	return
}

@(private = "file")
openFile :: proc(name: string) -> windows.NTSTATUS {
	units: [64]u16
	for index in 0 ..< len(name) {
		units[index] = u16(name[index])
	}
	unicode := windows.UNICODE_STRING {
		Length        = u16(len(name) * 2),
		MaximumLength = u16(len(name) * 2),
		Buffer        = raw_data(units[:]),
	}
	attributes := windows.OBJECT_ATTRIBUTES {
		Length     = size_of(windows.OBJECT_ATTRIBUTES),
		ObjectName = &unicode,
		Attributes = 0x40, // not case-sensitive
	}
	handle: windows.HANDLE
	block: windows.IO_STATUS_BLOCK
	return windows.NtCreateFile(
		&handle,
		windows.GENERIC_READ | windows.SYNCHRONIZE,
		&attributes,
		&block,
		nil,
		0,
		windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE,
		windows.FILE_OPEN,
		0,
		nil,
		0,
	)
}

// The rules that no attempt here would notice, because the token refuses the same things.
@(private = "file")
hasEveryRule :: proc() -> bool {
	// Each is a structure of flags, and the one that counts is the first.
	NO_WINDOW_SYSTEM, ONLY_MICROSOFTS_LIBRARIES, NO_PROGRAMS :: 4, 8, 13
	for policy in ([?]i32{NO_WINDOW_SYSTEM, ONLY_MICROSOFTS_LIBRARIES, NO_PROGRAMS}) {
		flags: u32
		if !GetProcessMitigationPolicy(
			   windows.GetCurrentProcess(),
			   policy,
			   &flags,
			   size_of(flags),
		   ) ||
		   flags & 1 == 0 {
			return false
		}
	}
	// JOBOBJECT_EXTENDED_LIMIT_INFORMATION, of the job this process is in.
	limits: struct {
		times:              [2]i64,
		flags:              u32,
		workingSets:        [2]uint,
		activeProcessLimit: u32,
		affinity:           uint,
		priorities:         [2]u32,
		io:                 [6]u64,
		processMemory:      uint,
		jobMemory:          uint,
		peaks:              [2]uint,
	}
	#assert(size_of(limits) == 144)
	EXTENDED_LIMITS, UI_RESTRICTIONS :: 9, 4
	ACTIVE_PROCESS, PROCESS_MEMORY, JOB_MEMORY :: 0x8, 0x100, 0x200
	DIE_ON_UNHANDLED_EXCEPTION, KILL_ON_JOB_CLOSE :: 0x400, 0x2000
	WANTED ::
		ACTIVE_PROCESS |
		PROCESS_MEMORY |
		JOB_MEMORY |
		DIE_ON_UNHANDLED_EXCEPTION |
		KILL_ON_JOB_CLOSE
	// The eight that Windows 10 has. Newer versions have more.
	EVERY_UI_RESTRICTION :: 0xff
	restrictions, length: u32
	if !QueryInformationJobObject(nil, EXTENDED_LIMITS, &limits, size_of(limits), &length) ||
	   !QueryInformationJobObject(
			   nil,
			   UI_RESTRICTIONS,
			   &restrictions,
			   size_of(restrictions),
			   &length,
		   ) {
		return false
	}
	memoryBytes := uint(
		picture.WINDOWS_START_MEMORY_BYTES + picture.MODE_MEMORY_BYTES[.Check],
	)
	return(
		limits.flags & WANTED == WANTED &&
		limits.activeProcessLimit == 1 &&
		limits.processMemory == memoryBytes &&
		limits.jobMemory == memoryBytes &&
		restrictions & EVERY_UI_RESTRICTION == EVERY_UI_RESTRICTION \
	)
}
