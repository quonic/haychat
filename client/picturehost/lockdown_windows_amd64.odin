package picturehost

// The client's part of the decoder's lock-down on Windows (#142, section 3 of
// docs/plan/2026-12-24-image-previews.md, with what the trial found). Nothing here can be left out
// to make a start work: any step that fails ends it. The decoder does the rest before it reads a
// byte (picture-decoder/lockdown_windows_amd64.odin).

import "../picture"
import "core:crypto"
import "core:mem"
import "core:sys/windows"

// The parts of the lock-down. A decoder gets all of them; only tests leave one out, to show that
// what is refused with it works without.
Rule :: enum u8 {
	// A token without privileges and groups, with the one restricting SID that nothing is granted
	// to, at low integrity. It opens nothing.
	NoRights,
	// The lowest integrity there is ("untrusted"), once the decoder has started.
	LowestIntegrity,
	// One process, a memory limit, no windows, clipboard or desktop of others, and an end when the
	// client ends.
	Job,
	// The kernel's window system refuses every call.
	NoWindowSystem,
	NoPrograms,
	NoNewCode,
	Hardening,
}
Rules :: distinct bit_set[Rule;u8]

@(private)
ALL_RULES :: ~Rules{}

// Starts the process and leaves it and its job in handles, whether it failed or not.
@(private)
startLockedDown :: proc(
	handles: ^ProcessHandles,
	program: ^Program,
	mode: picture.Mode,
	decoderInput, decoderOutput: windows.HANDLE,
) -> StartFailure {
	switch program.sharedMemory {
	case .Counted:
	case .NotCounted:
		return {.SystemTooOld, "counting shared memory, which this Windows is too old for,", 0}
	case .Unknown:
		return {.NotLockedDown, "counting shared memory", 0}
	}
	attributes: Attributes
	defer Attributes_close(&attributes)
	if failure := Attributes_open(&attributes); failure != {} {
		return failure
	}
	inherited := [2]windows.HANDLE{decoderInput, decoderOutput}
	Attributes_set(&attributes, ATTRIBUTE_HANDLE_LIST, &inherited, size_of(inherited))
	policies: [2]u64
	if .NoWindowSystem in program.rules {
		policies[0] |= POLICY_NO_WINDOW_SYSTEM
	}
	if .NoNewCode in program.rules {
		policies[0] |= POLICY_NO_NEW_CODE
	}
	if .Hardening in program.rules {
		policies[0] |= POLICY_HARDENING
	}
	Attributes_set(&attributes, ATTRIBUTE_MITIGATION_POLICY, &policies, size_of(policies))
	noPrograms := u32(CHILD_PROCESS_RESTRICTED)
	if .NoPrograms in program.rules {
		Attributes_set(
			&attributes,
			ATTRIBUTE_CHILD_PROCESS_POLICY,
			&noPrograms,
			size_of(noPrograms),
		)
	}
	if .Job in program.rules {
		if failure := createJob(&handles.job, mode); failure != {} {
			return failure
		}
		Attributes_set(&attributes, ATTRIBUTE_JOB_LIST, &handles.job, size_of(handles.job))
	}
	if attributes.failure != {} {
		return attributes.failure
	}
	tokens: Tokens
	defer Tokens_close(&tokens)
	if .NoRights in program.rules {
		if failure := Tokens_open(&tokens); failure != {} {
			return failure
		}
	}

	startup := windows.STARTUPINFOEXW {
		StartupInfo = {
			cb = size_of(windows.STARTUPINFOEXW),
			dwFlags = windows.STARTF_USESTDHANDLES,
			hStdInput = decoderInput,
			hStdOutput = decoderOutput,
		},
		lpAttributeList = attributes.list,
	}
	information: windows.PROCESS_INFORMATION
	commandLine := Program_commandLine(program, picture.MODE_ARGUMENTS[mode])
	// Until Process_start closes the decoder's ends, a program that another thread of the client
	// starts could inherit them too. Two things make that harmless: they are only inheritable from
	// here on, for a few milliseconds, and Process_read also notices the end of a decoder whose
	// pipe somebody else keeps open.
	for handle in inherited {
		if !windows.SetHandleInformation(
			handle,
			windows.HANDLE_FLAG_INHERIT,
			windows.HANDLE_FLAG_INHERIT,
		) {
			return lastFailure("SetHandleInformation", .Failed)
		}
	}
	created: windows.BOOL
	flags := u32(
		windows.EXTENDED_STARTUPINFO_PRESENT |
		windows.CREATE_UNICODE_ENVIRONMENT |
		windows.CREATE_SUSPENDED,
	)
	if mode == .Play {
		// It may work for hours. Voice, video and the window go first.
		flags |= windows.BELOW_NORMAL_PRIORITY_CLASS
	}
	if tokens.process != nil {
		created = windows.CreateProcessAsUserW(
			tokens.process,
			program.path,
			commandLine,
			nil,
			nil,
			true,
			flags,
			rawptr(program.environment),
			program.folder,
			&startup.StartupInfo,
			&information,
		)
	} else {
		created = windows.CreateProcessW(
			program.path,
			commandLine,
			nil,
			nil,
			true,
			flags,
			rawptr(program.environment),
			program.folder,
			&startup.StartupInfo,
			&information,
		)
	}
	if !created {
		failure := lastFailure("CreateProcess", .Failed)
		switch failure.code {
		case windows.ERROR_FILE_NOT_FOUND, windows.ERROR_PATH_NOT_FOUND, ERROR_BAD_EXE_FORMAT:
			failure.error = .Missing
		}
		return failure
	}
	handles.process = information.hProcess
	handles.pid = information.dwProcessId
	thread := information.hThread
	defer windows.CloseHandle(thread)
	if tokens.start != nil && !SetThreadToken(&thread, tokens.start) {
		return lastFailure("SetThreadToken", .NotLockedDown)
	}
	if .LowestIntegrity in program.rules {
		if failure := giveHandleOfOwnToken(handles.process); failure != {} {
			return failure
		}
	}
	if windows.ResumeThread(thread) == max(u32) {
		return lastFailure("ResumeThread", .Failed)
	}
	return {}
}

@(private = "file")
ERROR_BAD_EXE_FORMAT :: 193

// Windows' libraries do not load at the lowest integrity, so the decoder lowers its own once they
// have. It may not open its token for that, with neither token it has. So it gets a handle that can
// do nothing more than this, finds it by its kind and closes it before it reads anything.
@(private = "file")
giveHandleOfOwnToken :: proc(process: windows.HANDLE) -> StartFailure {
	token, given: windows.HANDLE
	if !windows.OpenProcessToken(process, windows.TOKEN_ADJUST_DEFAULT, &token) {
		return lastFailure("OpenProcessToken of the decoder", .NotLockedDown)
	}
	defer windows.CloseHandle(token)
	if !windows.DuplicateHandle(
		windows.GetCurrentProcess(),
		token,
		process,
		&given,
		windows.TOKEN_ADJUST_DEFAULT,
		false,
		0,
	) {
		return lastFailure("DuplicateHandle", .NotLockedDown)
	}
	return {}
}

@(private = "file")
createJob :: proc(job: ^windows.HANDLE, mode: picture.Mode) -> StartFailure {
	job^ = CreateJobObjectW(nil, nil)
	if job^ == nil {
		return lastFailure("CreateJobObject", .NotLockedDown)
	}
	memoryBytes := picture.WINDOWS_START_MEMORY_BYTES + picture.MODE_MEMORY_BYTES[mode]
	limits := JobExtendedLimits {
		flags              = JOB_LIMIT_ACTIVE_PROCESS |
		JOB_LIMIT_PROCESS_MEMORY |
		JOB_LIMIT_JOB_MEMORY |
		JOB_LIMIT_DIE_ON_UNHANDLED_EXCEPTION |
		JOB_LIMIT_KILL_ON_JOB_CLOSE,
		activeProcessLimit = 1,
		processMemory      = uint(memoryBytes),
		jobMemory          = uint(memoryBytes),
	}
	if mode == .Play {
		// What it was started with, so that a player in someone's hands cannot raise it again.
		limits.flags |= JOB_LIMIT_PRIORITY_CLASS
		limits.priorityClass = windows.BELOW_NORMAL_PRIORITY_CLASS
	}
	if !SetInformationJobObject(job^, JOB_EXTENDED_LIMITS, &limits, size_of(limits)) {
		return lastFailure("the job's limits", .NotLockedDown)
	}
	restrictions := u32(JOB_UI_ALL)
	if !SetInformationJobObject(
		job^,
		JOB_BASIC_UI_RESTRICTIONS,
		&restrictions,
		size_of(restrictions),
	) {
		return lastFailure("the job's restrictions", .NotLockedDown)
	}
	return {}
}

// A token without rights cannot load Windows' own libraries, so the first thread has a better one
// until the decoder gives it up. That one is inside a container of the kind Windows' own apps run
// in: a decoder that forgot to give it up could still read no file of the user's and reach no
// network. The process is not inside one, because then Windows would give it the token for callers
// without a name, and that one opens the network driver.
@(private = "file")
Tokens :: struct {
	process, start: windows.HANDLE,
}

@(private = "file")
Tokens_close :: proc(tokens: ^Tokens) {
	closeHandles(tokens.process, tokens.start)
}

@(private = "file")
Tokens_open :: proc(tokens: ^Tokens) -> StartFailure {
	own: windows.HANDLE
	if !windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_ALL_ACCESS, &own) {
		return lastFailure("OpenProcessToken", .NotLockedDown)
	}
	defer windows.CloseHandle(own)
	user := (^windows.SID_AND_ATTRIBUTES)(tokenInformation(own, .TokenUser))
	groups := (^TokenGroups)(tokenInformation(own, .TokenGroups))
	privileges := (^TokenPrivileges)(tokenInformation(own, .TokenPrivileges))
	if user == nil || groups == nil || privileges == nil {
		return lastFailure("GetTokenInformation", .NotLockedDown)
	}
	everybody := make([dynamic]windows.SID_AND_ATTRIBUTES, context.temp_allocator)
	append(&everybody, windows.SID_AND_ATTRIBUTES{Sid = user.Sid})
	for group in ([^]windows.SID_AND_ATTRIBUTES)(&groups.groups)[:groups.count] {
		if group.Attributes & SE_GROUP_INTEGRITY == 0 {
			append(&everybody, windows.SID_AND_ATTRIBUTES{Sid = group.Sid})
		}
	}

	nobody := [12]u8{1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0} // S-1-0-0
	restriction := windows.SID_AND_ATTRIBUTES {
		Sid = &nobody,
	}
	if !CreateRestrictedToken(
		own,
		0,
		u32(len(everybody)),
		raw_data(everybody),
		privileges.count,
		&privileges.privileges,
		1,
		&restriction,
		&tokens.process,
	) {
		return lastFailure("CreateRestrictedToken", .NotLockedDown)
	}
	// Windows only lets a restricted process's thread have a token that is restricted as well: to
	// everybody the user is, which takes nothing away.
	better: windows.HANDLE
	if !CreateRestrictedToken(
		own,
		0,
		0,
		nil,
		0,
		nil,
		u32(len(everybody)),
		raw_data(everybody),
		&better,
	) {
		return lastFailure("CreateRestrictedToken for the start", .NotLockedDown)
	}
	defer windows.CloseHandle(better)
	if !setLowIntegrity(tokens.process) || !setLowIntegrity(better) {
		return lastFailure("SetTokenInformation", .NotLockedDown)
	}

	contained: windows.HANDLE
	objectAttributes := windows.OBJECT_ATTRIBUTES {
		Length = size_of(windows.OBJECT_ATTRIBUTES),
	}
	// S-1-15-2 and seven random numbers, as Windows makes them of a container's name. Without a
	// name there is no profile, so nothing is left behind.
	container := struct {
		revision, count: u8,
		authority:       [6]u8,
		numbers:         [8]u32,
	} {
		revision = 1,
		count = 8,
		authority = {5 = 15},
	}
	crypto.rand_bytes(mem.slice_to_bytes(container.numbers[:]))
	container.numbers[0] = 2
	status := NtCreateLowBoxToken(
		&contained,
		better,
		windows.TOKEN_ALL_ACCESS,
		&objectAttributes,
		&container,
		0,
		nil,
		0,
		nil,
	)
	if status != 0 {
		return {.NotLockedDown, "NtCreateLowBoxToken", u32(status)}
	}
	defer windows.CloseHandle(contained)
	if !DuplicateTokenEx(
		contained,
		windows.TOKEN_ALL_ACCESS,
		nil,
		SECURITY_IMPERSONATION,
		TOKEN_TYPE_IMPERSONATION,
		&tokens.start,
	) {
		return lastFailure("DuplicateTokenEx", .NotLockedDown)
	}
	return {}
}

// The lowest one at which Windows' libraries load; at "untrusted" the process does not start. The
// decoder goes on to that one by itself (giveHandleOfOwnToken).
@(private = "file")
setLowIntegrity :: proc(token: windows.HANDLE) -> windows.BOOL {
	low := [12]u8{1, 1, 0, 0, 0, 0, 0, 16, 0, 16, 0, 0} // S-1-16-4096
	label := windows.SID_AND_ATTRIBUTES {
		Sid        = &low,
		Attributes = SE_GROUP_INTEGRITY,
	}
	length := u32(size_of(label) + size_of(low))
	return SetTokenInformation(token, .TokenIntegrityLevel, &label, length)
}

// In the temporary allocator, aligned for any of the structures; nil when it fails.
@(private = "file")
tokenInformation :: proc(
	token: windows.HANDLE,
	class: windows.TOKEN_INFORMATION_CLASS,
) -> rawptr {
	length: u32
	windows.GetTokenInformation(token, class, nil, 0, &length)
	if length == 0 {
		return nil
	}
	data, _ := mem.alloc(int(length), 16, context.temp_allocator)
	if data == nil || !windows.GetTokenInformation(token, class, data, length, &length) {
		return nil
	}
	return data
}

@(private = "file")
ATTRIBUTES_MAX :: 4

@(private = "file")
Attributes :: struct {
	list:    windows.LPPROC_THREAD_ATTRIBUTE_LIST,
	failure: StartFailure, // the first one
}

@(private = "file")
Attributes_open :: proc(attributes: ^Attributes) -> StartFailure {
	length: uint
	windows.InitializeProcThreadAttributeList(nil, ATTRIBUTES_MAX, 0, &length)
	list, _ := mem.alloc(int(length), 16, context.temp_allocator)
	if list == nil ||
	   !windows.InitializeProcThreadAttributeList(list, ATTRIBUTES_MAX, 0, &length) {
		return lastFailure("InitializeProcThreadAttributeList", .NotLockedDown)
	}
	attributes.list = list
	return {}
}

// The value must stay where it is until the process is created.
@(private = "file")
Attributes_set :: proc(attributes: ^Attributes, attribute: uint, value: rawptr, length: uint) {
	if !windows.UpdateProcThreadAttribute(
		   attributes.list,
		   0,
		   attribute,
		   value,
		   length,
		   nil,
		   nil,
	   ) &&
	   attributes.failure == {} {
		attributes.failure = lastFailure("UpdateProcThreadAttribute", .NotLockedDown)
	}
}

@(private = "file")
Attributes_close :: proc(attributes: ^Attributes) {
	if attributes.list != nil {
		windows.DeleteProcThreadAttributeList(attributes.list)
	}
}
