package trial_launcher

// Starts the decoder with any combination of the layers a lock-down on Windows can have.

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/windows"

Layer :: enum u8 {
	// A container of the kind Windows' own apps run in, with none of the rights they can ask for,
	// and with a name nobody used before.
	AppContainer,
	// The container may not even open what every app may ("less privileged AppContainer").
	LowPrivilege,
	// A token with no privileges, no groups, and the one restricting SID nothing is granted to,
	// at low integrity.
	RestrictedToken,
	// One process, a memory limit, no windows, clipboard or desktop of others, ends with its handle.
	Job,
	// The kernel's window system refuses every call.
	NoWindowSystem,
	NoPrograms,
	NoNewCode,
	Hardening,
	// The container only around the better token the first thread has for the start
	// (createTokens), not around the process: a process inside one may ask for Windows' token for
	// nobody, and that one opens the network driver. A process with a restricted token may not.
	ContainedStart,
}
Layers :: distinct bit_set[Layer;u16]

// What every lock-down here has besides its token.
COMMON_LAYERS :: Layers{.Job, .NoWindowSystem, .NoPrograms, .NoNewCode, .Hardening}

Started :: struct {
	process, thread, job: windows.HANDLE,
	pid:                  u32,
	// The launcher's ends of the decoder's input and output.
	input, output:        windows.HANDLE,
}

StartFailure :: struct {
	step: string,
	code: u32, // a Windows error, an HRESULT or an NTSTATUS
}
StartError :: union {
	StartFailure,
}

@(private = "file")
systemFolder: [windows.MAX_PATH]u16

startDecoder :: proc(
	program: windows.wstring,
	mode: string,
	layers: Layers,
	memoryLimit: int,
) -> (
	started: Started,
	error: StartError,
) {
	context.allocator = context.temp_allocator
	defer if error != nil {
		Started_end(&started)
	}
	decoderInput, decoderOutput: windows.HANDLE
	started.input, decoderInput = createPipe(windows.PIPE_ACCESS_OUTBOUND) or_return
	defer windows.CloseHandle(decoderInput)
	started.output, decoderOutput = createPipe(windows.PIPE_ACCESS_INBOUND) or_return
	defer windows.CloseHandle(decoderOutput)

	attributes: Attributes
	Attributes_open(&attributes) or_return
	defer Attributes_close(&attributes)
	handles := [2]windows.HANDLE{decoderInput, decoderOutput}
	Attributes_set(&attributes, ATTRIBUTE_HANDLE_LIST, &handles, size_of(handles)) or_return

	policies: [2]u64
	if .NoWindowSystem in layers {
		policies[0] |= POLICY_NO_WIN32K
	}
	if .NoNewCode in layers {
		policies[0] |= POLICY_NO_DYNAMIC_CODE
	}
	if .Hardening in layers {
		policies[0] |= POLICY_HARDENING
	}
	if policies != {} {
		Attributes_set(
			&attributes,
			ATTRIBUTE_MITIGATION_POLICY,
			&policies,
			size_of(policies),
		) or_return
	}
	noPrograms := u32(CHILD_PROCESS_RESTRICTED)
	if .NoPrograms in layers {
		Attributes_set(
			&attributes,
			ATTRIBUTE_CHILD_PROCESS_POLICY,
			&noPrograms,
			size_of(noPrograms),
		) or_return
	}
	if .Job in layers {
		started.job = createJob(memoryLimit) or_return
		Attributes_set(
			&attributes,
			ATTRIBUTE_JOB_LIST,
			&started.job,
			size_of(started.job),
		) or_return
	}

	optOut := u32(ALL_APPLICATION_PACKAGES_OPT_OUT)
	if .LowPrivilege in layers {
		Attributes_set(
			&attributes,
			ATTRIBUTE_ALL_APPLICATION_PACKAGES_POLICY,
			&optOut,
			size_of(optOut),
		) or_return
	}
	token, startToken: windows.HANDLE
	if layers & {.AppContainer, .RestrictedToken} != {} {
		token, startToken = createTokens(layers) or_return
	}
	defer if token != nil {
		windows.CloseHandle(token)
	}
	defer if startToken != nil {
		windows.CloseHandle(startToken)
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
	if systemFolder[0] == 0 {
		windows.GetSystemDirectoryW(raw_data(systemFolder[:]), len(systemFolder))
	}
	name, _ := windows.wstring_to_utf8(program, -1)
	commandLine := windows.utf8_to_wstring(fmt.tprintf("\"%s\" %s", name, mode))
	// Nothing of the client's own environment; the loader wants this one.
	environment := windows.utf8_to_utf16(
		fmt.tprintf("SystemRoot=%s\x00\x00", windowsFolder()),
	)
	flags :=
		windows.EXTENDED_STARTUPINFO_PRESENT |
		windows.CREATE_UNICODE_ENVIRONMENT |
		(startToken != nil ? u32(windows.CREATE_SUSPENDED) : 0)
	information: windows.PROCESS_INFORMATION
	created: windows.BOOL
	if token != nil {
		created = windows.CreateProcessAsUserW(
			token,
			program,
			commandLine,
			nil,
			nil,
			true,
			flags,
			raw_data(environment),
			windows.wstring(raw_data(systemFolder[:])),
			&startup.StartupInfo,
			&information,
		)
	} else {
		created = windows.CreateProcessW(
			program,
			commandLine,
			nil,
			nil,
			true,
			flags,
			raw_data(environment),
			windows.wstring(raw_data(systemFolder[:])),
			&startup.StartupInfo,
			&information,
		)
	}
	if !created {
		return started, lastError("CreateProcess")
	}
	started.process = information.hProcess
	started.thread = information.hThread
	started.pid = information.dwProcessId
	if startToken != nil {
		if !SetThreadToken(&started.thread, startToken) {
			return started, lastError("SetThreadToken")
		}
		if windows.ResumeThread(started.thread) == max(u32) {
			return started, lastError("ResumeThread")
		}
	}
	return
}

// Without a line break or a slash at its end; in the temporary allocator.
windowsFolder :: proc() -> string {
	path: [windows.MAX_PATH]u16
	length := GetSystemWindowsDirectoryW(raw_data(path[:]), len(path))
	text, _ := windows.utf16_to_utf8(path[:length])
	return text
}

// Ends the process if it still runs, and waits until it is gone.
Started_end :: proc(started: ^Started) {
	if started.process != nil {
		windows.TerminateProcess(started.process, 1)
		windows.WaitForSingleObject(started.process, 5000)
	}
	handles := [?]windows.HANDLE {
		started.process,
		started.thread,
		started.job,
		started.input,
		started.output,
	}
	for handle in handles {
		if handle != nil {
			windows.CloseHandle(handle)
		}
	}
	started^ = {}
}

// Reads or writes all of the bytes, or gives up at the deadline.
Transfer :: enum u8 {
	Done,
	Ended, // the other side is gone
	TooLate,
}

Started_write :: proc(started: ^Started, bytes: []u8, timeoutMS: u32) -> Transfer {
	return transfer(started.input, bytes, timeoutMS, write = true)
}

Started_read :: proc(started: ^Started, bytes: []u8, timeoutMS: u32) -> Transfer {
	return transfer(started.output, bytes, timeoutMS, write = false)
}

@(private = "file")
transfer :: proc(pipe: windows.HANDLE, bytes: []u8, timeoutMS: u32, write: bool) -> Transfer {
	event := windows.CreateEventW(nil, true, false, nil)
	defer windows.CloseHandle(event)
	bytes := bytes
	deadline := GetTickCount64() + u64(timeoutMS)
	for len(bytes) > 0 {
		overlapped := windows.OVERLAPPED {
			hEvent = event,
		}
		count: u32
		ok: windows.BOOL
		if write {
			ok = windows.WriteFile(pipe, raw_data(bytes), u32(len(bytes)), nil, &overlapped)
		} else {
			ok = windows.ReadFile(pipe, raw_data(bytes), u32(len(bytes)), nil, &overlapped)
		}
		if !ok && windows.GetLastError() != windows.ERROR_IO_PENDING {
			return .Ended
		}
		now := GetTickCount64()
		wait := deadline > now ? u32(deadline - now) : 0
		if windows.WaitForSingleObject(event, wait) != windows.WAIT_OBJECT_0 {
			windows.CancelIoEx(pipe, &overlapped)
			windows.GetOverlappedResult(pipe, &overlapped, &count, true)
			return .TooLate
		}
		if !windows.GetOverlappedResult(pipe, &overlapped, &count, false) || count == 0 {
			return .Ended
		}
		bytes = bytes[count:]
	}
	return .Done
}

lastError :: proc(step: string) -> StartError {
	return StartFailure{step, windows.GetLastError()}
}

// The launcher's end can wait with a deadline, which the ends of CreatePipe cannot. Only the
// first instance of a random name is accepted, and the launcher opens the other end itself.
@(private = "file")
createPipe :: proc(
	direction: u32,
) -> (
	ours, theirs: windows.HANDLE,
	error: StartError,
) {
	name := windows.utf8_to_wstring(strings.concatenate({"\\\\.\\pipe\\", randomName("haychat-")}))
	ours = windows.CreateNamedPipeW(
		name,
		direction | windows.FILE_FLAG_OVERLAPPED | windows.FILE_FLAG_FIRST_PIPE_INSTANCE,
		windows.PIPE_TYPE_BYTE | windows.PIPE_WAIT | windows.PIPE_REJECT_REMOTE_CLIENTS,
		1,
		65536,
		65536,
		0,
		nil,
	)
	if ours == windows.INVALID_HANDLE_VALUE {
		return nil, nil, lastError("CreateNamedPipe")
	}
	inherit := windows.SECURITY_ATTRIBUTES {
		nLength        = size_of(windows.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	access := u32(
		direction == windows.PIPE_ACCESS_OUTBOUND ? windows.GENERIC_READ : windows.GENERIC_WRITE,
	)
	theirs = windows.CreateFileW(name, access, 0, &inherit, windows.OPEN_EXISTING, 0, nil)
	if theirs == windows.INVALID_HANDLE_VALUE {
		error = lastError("CreateFile of the pipe")
		windows.CloseHandle(ours)
		return nil, nil, error
	}
	return
}

randomName :: proc(prefix: string) -> string {
	bytes: [16]u8
	crypto.rand_bytes(bytes[:])
	digits, _ := hex.encode(bytes[:], context.temp_allocator)
	return strings.concatenate({prefix, string(digits)}, context.temp_allocator)
}

@(private = "file")
createJob :: proc(memoryLimit: int) -> (job: windows.HANDLE, error: StartError) {
	job = CreateJobObjectW(nil, nil)
	if job == nil {
		return nil, lastError("CreateJobObject")
	}
	limits := JobExtendedLimits {
		basic = {
			flags = JOB_LIMIT_ACTIVE_PROCESS |
			JOB_LIMIT_PROCESS_MEMORY |
			JOB_LIMIT_JOB_MEMORY |
			JOB_LIMIT_DIE_ON_UNHANDLED_EXCEPTION |
			JOB_LIMIT_KILL_ON_JOB_CLOSE,
			activeProcessLimit = 1,
		},
		processMemory = uint(memoryLimit),
		jobMemory = uint(memoryLimit),
	}
	restrictions := u32(JOB_UI_ALL)
	if !SetInformationJobObject(job, JOB_EXTENDED_LIMITS, &limits, size_of(limits)) ||
	   !SetInformationJobObject(
			   job,
			   JOB_BASIC_UI_RESTRICTIONS,
			   &restrictions,
			   size_of(restrictions),
		   ) {
		error = lastError("SetInformationJobObject")
		windows.CloseHandle(job)
		return nil, error
	}
	return
}

// The process's own token and, when that one is restricted, the better one its first thread has
// until the decoder gives it up.
@(private = "file")
createTokens :: proc(layers: Layers) -> (token, startToken: windows.HANDLE, error: StartError) {
	own: windows.HANDLE
	if !windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_ALL_ACCESS, &own) {
		return nil, nil, lastError("OpenProcessToken")
	}
	defer windows.CloseHandle(own)
	container: rawptr
	if layers & {.AppContainer, .ContainedStart} != {} {
		// The name is enough: no profile, so no folder and no registry key is made for it.
		name := windows.utf8_to_wstring(randomName("haychat-picture-"))
		if result := DeriveAppContainerSidFromAppContainerName(name, &container); result < 0 {
			return nil, nil, StartFailure {
				"DeriveAppContainerSidFromAppContainerName",
				u32(result),
			}
		}
	}
	defer if container != nil {
		FreeSid(container)
	}
	if .RestrictedToken not_in layers {
		token, error = createContainedToken(own, container)
		return
	}

	user := (^windows.SID_AND_ATTRIBUTES)(tokenInformation(own, .TokenUser))^
	groups := (^TokenGroups)(tokenInformation(own, .TokenGroups))
	privileges := (^TokenPrivileges)(tokenInformation(own, .TokenPrivileges))
	everybody := make([dynamic]windows.SID_AND_ATTRIBUTES)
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
	restricted, start: windows.HANDLE
	if !CreateRestrictedToken(
		own,
		SANDBOX_INERT,
		u32(len(everybody)),
		raw_data(everybody),
		privileges.count,
		&privileges.privileges,
		1,
		&restriction,
		&restricted,
	) {
		return nil, nil, lastError("CreateRestrictedToken")
	}
	defer windows.CloseHandle(restricted)
	// Windows only lets a restricted process's thread have a token that is restricted as well: to
	// everybody the user is, which takes nothing away.
	if !CreateRestrictedToken(
		own,
		SANDBOX_INERT,
		0,
		nil,
		0,
		nil,
		u32(len(everybody)),
		raw_data(everybody),
		&start,
	) {
		return nil, nil, lastError("CreateRestrictedToken for the start")
	}
	defer windows.CloseHandle(start)
	setLowIntegrity(restricted) or_return
	setLowIntegrity(start) or_return

	token = createContainedToken(
		restricted,
		.AppContainer in layers ? container : nil,
	) or_return
	contained := createContainedToken(start, container) or_return
	defer windows.CloseHandle(contained)
	if !DuplicateTokenEx(
		contained,
		windows.TOKEN_ALL_ACCESS,
		nil,
		SECURITY_IMPERSONATION,
		TOKEN_TYPE_IMPERSONATION,
		&startToken,
	) {
		return token, nil, lastError("DuplicateTokenEx")
	}
	return
}

// The same token inside the container, or only a copy of it without one.
@(private = "file")
createContainedToken :: proc(
	token: windows.HANDLE,
	container: rawptr,
) -> (
	contained: windows.HANDLE,
	error: StartError,
) {
	if container == nil {
		if !DuplicateTokenEx(
			token,
			windows.TOKEN_ALL_ACCESS,
			nil,
			SECURITY_IMPERSONATION,
			TOKEN_TYPE_PRIMARY,
			&contained,
		) {
			return nil, lastError("DuplicateTokenEx")
		}
		return
	}
	attributes := windows.OBJECT_ATTRIBUTES {
		Length = size_of(windows.OBJECT_ATTRIBUTES),
	}
	status := NtCreateLowBoxToken(
		&contained,
		token,
		windows.TOKEN_ALL_ACCESS,
		&attributes,
		container,
		0,
		nil,
		0,
		nil,
	)
	if status != 0 {
		return nil, StartFailure{"NtCreateLowBoxToken", u32(status)}
	}
	return
}

// The lowest one at which Windows' libraries load; at "untrusted" the process does not start.
@(private = "file")
setLowIntegrity :: proc(token: windows.HANDLE) -> (error: StartError) {
	low := [12]u8{1, 1, 0, 0, 0, 0, 0, 16, 0, 16, 0, 0} // S-1-16-4096
	label := windows.SID_AND_ATTRIBUTES {
		Sid        = &low,
		Attributes = SE_GROUP_INTEGRITY,
	}
	length := u32(size_of(label) + size_of(low))
	if !SetTokenInformation(token, TOKEN_INTEGRITY_LEVEL, &label, length) {
		return lastError("SetTokenInformation")
	}
	return
}

// In the temporary allocator, aligned for any of the structures.
tokenInformation :: proc(
	token: windows.HANDLE,
	class: windows.TOKEN_INFORMATION_CLASS,
) -> rawptr {
	length: u32
	windows.GetTokenInformation(token, class, nil, 0, &length)
	data, _ := mem.alloc(int(max(length, 64)), 16, context.temp_allocator)
	windows.GetTokenInformation(token, class, data, length, &length)
	return data
}

@(private = "file")
ATTRIBUTES_MAX :: 8

@(private = "file")
Attributes :: struct {
	list: windows.LPPROC_THREAD_ATTRIBUTE_LIST,
}

@(private = "file")
Attributes_open :: proc(attributes: ^Attributes) -> (error: StartError) {
	length: uint
	windows.InitializeProcThreadAttributeList(nil, ATTRIBUTES_MAX, 0, &length)
	list, _ := mem.alloc(int(length), 16, context.temp_allocator)
	if !windows.InitializeProcThreadAttributeList(list, ATTRIBUTES_MAX, 0, &length) {
		return lastError("InitializeProcThreadAttributeList")
	}
	attributes.list = list
	return
}

// The value must stay where it is until the process is created.
@(private = "file")
Attributes_set :: proc(
	attributes: ^Attributes,
	attribute: uint,
	value: rawptr,
	length: uint,
) -> (
	error: StartError,
) {
	if !windows.UpdateProcThreadAttribute(
		attributes.list,
		0,
		attribute,
		value,
		length,
		nil,
		nil,
	) {
		return StartFailure{fmt.tprintf("process attribute 0x%x", attribute), windows.GetLastError()}
	}
	return
}

@(private = "file")
Attributes_close :: proc(attributes: ^Attributes) {
	windows.DeleteProcThreadAttributeList(attributes.list)
}
