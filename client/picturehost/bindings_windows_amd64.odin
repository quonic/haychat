package picturehost

// What the lock-down needs of the Windows API and core:sys/windows does not have. The numbers are
// from winnt.h and WinBase.h of the Windows SDK 10.0.26100.

import "core:sys/windows"

foreign import advapi32 "system:Advapi32.lib"
foreign import kernel32 "system:Kernel32.lib"
foreign import ntdll "system:ntdll.lib"

@(private)
@(default_calling_convention = "system")
foreign advapi32 {
	CreateRestrictedToken :: proc(
		token: windows.HANDLE,
		flags: u32,
		disableCount: u32,
		disable: [^]windows.SID_AND_ATTRIBUTES,
		deleteCount: u32,
		delete: rawptr,
		restrictCount: u32,
		restrict: [^]windows.SID_AND_ATTRIBUTES,
		newToken: ^windows.HANDLE,
	) -> windows.BOOL ---
	SetTokenInformation :: proc(
		token: windows.HANDLE,
		class: windows.TOKEN_INFORMATION_CLASS,
		data: rawptr,
		length: u32,
	) -> windows.BOOL ---
	DuplicateTokenEx :: proc(
		token: windows.HANDLE,
		access: u32,
		attributes: rawptr,
		level: i32,
		type: i32,
		newToken: ^windows.HANDLE,
	) -> windows.BOOL ---
	SetThreadToken :: proc(thread: ^windows.HANDLE, token: windows.HANDLE) -> windows.BOOL ---
}

@(private)
@(default_calling_convention = "system")
foreign kernel32 {
	CreateJobObjectW :: proc(attributes: rawptr, name: windows.wstring) -> windows.HANDLE ---
	SetInformationJobObject :: proc(
		job: windows.HANDLE,
		class: i32,
		data: rawptr,
		length: u32,
	) -> windows.BOOL ---
	// The Windows folder of the computer, also when a session has one of its own.
	GetSystemWindowsDirectoryW :: proc(buffer: [^]u16, length: u32) -> u32 ---
	K32GetProcessMemoryInfo :: proc(
		process: windows.HANDLE,
		counters: ^windows.PROCESS_MEMORY_COUNTERS,
		length: u32,
	) -> windows.BOOL ---
}

@(private)
@(default_calling_convention = "system")
foreign ntdll {
	// https://learn.microsoft.com/windows/win32/secauthz/ntcreatelowboxtoken
	NtCreateLowBoxToken :: proc(
		contained: ^windows.HANDLE,
		token: windows.HANDLE,
		access: u32,
		attributes: ^windows.OBJECT_ATTRIBUTES,
		container: rawptr,
		capabilityCount: u32,
		capabilities: rawptr,
		handleCount: u32,
		handles: rawptr,
	) -> windows.NTSTATUS ---
}

@(private)
TokenGroups :: struct {
	count:  u32,
	groups: [1]windows.SID_AND_ATTRIBUTES,
}

@(private)
TokenPrivileges :: struct {
	count:      u32,
	privileges: [1]struct #packed {
		luid:       [2]u32,
		attributes: u32,
	},
}
#assert(offset_of(TokenPrivileges, privileges) == 4)

@(private)
JobExtendedLimits :: struct {
	processTime:        i64,
	jobTime:            i64,
	flags:              u32,
	minimumWorkingSet:  uint,
	maximumWorkingSet:  uint,
	activeProcessLimit: u32,
	affinity:           uint,
	priorityClass:      u32,
	schedulingClass:    u32,
	io:                 [6]u64,
	processMemory:      uint,
	jobMemory:          uint,
	peakProcessMemory:  uint,
	peakJobMemory:      uint,
}
#assert(size_of(JobExtendedLimits) == 144)

@(private)
JOB_BASIC_UI_RESTRICTIONS :: 4
@(private)
JOB_EXTENDED_LIMITS :: 9
@(private)
JOB_LIMIT_ACTIVE_PROCESS :: 0x8
@(private)
JOB_LIMIT_PRIORITY_CLASS :: 0x20
@(private)
JOB_LIMIT_PROCESS_MEMORY :: 0x100
@(private)
JOB_LIMIT_JOB_MEMORY :: 0x200
@(private)
JOB_LIMIT_DIE_ON_UNHANDLED_EXCEPTION :: 0x400
@(private)
JOB_LIMIT_KILL_ON_JOB_CLOSE :: 0x2000
@(private)
JOB_UI_ALL :: 0xff

@(private)
ATTRIBUTE_HANDLE_LIST :: 0x0002_0002
@(private)
ATTRIBUTE_MITIGATION_POLICY :: 0x0002_0007
@(private)
ATTRIBUTE_JOB_LIST :: 0x0002_000d
@(private)
ATTRIBUTE_CHILD_PROCESS_POLICY :: 0x0002_000e
@(private)
CHILD_PROCESS_RESTRICTED :: 0x1

// PROCESS_CREATION_MITIGATION_POLICY_..._ALWAYS_ON
@(private)
POLICY_NO_WINDOW_SYSTEM :: u64(1) << 28
@(private)
POLICY_NO_NEW_CODE :: u64(1) << 36
@(private)
POLICY_HARDENING ::
	u64(1) << 0 | // data is not code
	u64(1) << 8 | // every library is moved,
	u64(1) << 16 | // also from the bottom up,
	u64(1) << 20 | // and over the whole address space
	u64(1) << 12 | // a damaged heap ends the process
	u64(1) << 24 | // so does a wrong handle
	u64(1) << 32 | // no libraries from other programs' hooks
	u64(1) << 44 | // only libraries signed by Microsoft
	u64(1) << 48 | // no fonts from outside the system's folder
	u64(1) << 52 | // no libraries from the network
	u64(1) << 56 | // or that a program of low integrity wrote
	u64(1) << 60 // the system's folder comes first

@(private)
SE_GROUP_INTEGRITY :: 0x20
@(private)
SECURITY_IMPERSONATION :: 2
@(private)
TOKEN_TYPE_PRIMARY :: 1
@(private)
TOKEN_TYPE_IMPERSONATION :: 2
