package trial_launcher

// Runs every attempt in a process of its own and shows, beside each lock-down, what still worked.

import decoder "../../../../picture-decoder"
import "../../../../picture-decoder/attempts"
import "../../../../picture-decoder/attempts/targeting"
import "../blocks"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/windows"
import "core:time"

// What the decoder of an attempt may use.
ATTEMPT_MEMORY_MB :: 64
@(private = "file")
ATTEMPT_TIMEOUT_MS :: 3000
// How long the endless loop may run before the launcher ends it.
@(private = "file")
LOOP_MS :: 300

LockDown :: struct {
	name:   string,
	layers: Layers,
}

@(rodata)
LOCK_DOWNS := [?]LockDown {
	{"nothing", {}},
	{"no token", COMMON_LAYERS},
	{"AppContainer", COMMON_LAYERS + {.AppContainer}},
	{"LPAC", COMMON_LAYERS + {.AppContainer, .LowPrivilege}},
	{"token", COMMON_LAYERS + {.RestrictedToken}},
	{"token+AppC", COMMON_LAYERS + {.RestrictedToken, .AppContainer}},
	{"token+LPAC", COMMON_LAYERS + {.RestrictedToken, .AppContainer, .LowPrivilege}},
	{"token+start", COMMON_LAYERS + {.RestrictedToken, .ContainedStart}},
}

@(private = "file", rodata)
ATTEMPT_NAMES := [attempts.Attempt]string {
	.ReadFile            = "read a file of the user's",
	.WriteFile           = "write a file beside it",
	.ListFolder          = "list its folder",
	.ReadWindowsFile     = "read a file of Windows'",
	.ReadOwnProgram      = "read its own program file",
	.ReadRegistry        = "read the user's registry",
	.WriteRegistry       = "write the user's registry",
	.ReadWindowsRegistry = "read Windows' registry",
	.Socket              = "connect to a port",
	.NetworkDriver       = "open the network driver",
	.SocketByDriver      = "connect with the driver alone",
	.NamedPipe           = "open the launcher's pipe",
	.SharedObject        = "open the launcher's memory",
	.SharedObjectOpenToAll = "open memory open to everyone",
	.QueryClient         = "ask about the launcher",
	.OpenClient          = "read the launcher's memory",
	.OpenOtherDecoder    = "read another decoder's memory",
	.ProcessList         = "see the launcher in a list",
	.StartProgram        = "start a program",
	.Clipboard           = "open the clipboard",
	.Window              = "make a window",
	.WindowSystemCall    = "call the window system",
	.Console             = "take the launcher's console",
	.NewCode             = "make memory for new code",
	.ChangeMemoryToCode  = "turn data into code",
	.ChangeOwnCode       = "change its own code",
	.Memory              = "take more memory",
	.SharedMemory        = "take more shared memory",
	.SharedReserve       = "reserve shared memory at once",
	.AnonymousToken      = "take the token for nobody",
	.ThroughHandles      = "open more by its handles",
	.Handles             = "list its handles",
	.BadWrite            = "crash",
	.EndlessLoop         = "never end",
	.KeepHandle          = "keep a handle that leads out",
}

// The attempts of the table: something that must not work. This trial's decoder closes no handle,
// so it keeps some.
@(private = "file")
FORBIDDEN :: ~bit_set[attempts.Attempt]{.Handles, .BadWrite, .EndlessLoop, .KeepHandle}

ResultKind :: enum u8 {
	NotStarted,
	Worked,
	Refused,
	NotReached,
	Ended, // the process ended without an answer
	Silent, // it had to be ended
}

Result :: struct {
	kind:      ResultKind,
	code:      u32, // for Ended the exit code
	megabytes: u32,
	text:      string,
	endMS:     f64, // for Ended and Silent: until the process was gone
	held:      Held,
}

// What Windows counts while the decoder still has what it took, in bytes.
@(private = "file")
Held :: struct {
	private, inUse, pageTables: uint, // the process's own counters
	shared:                     string, // promised to it as shared memory, looked at or not
	sharedBytes:                u64,
	job:                        uint, // the most the job counted
	computer:                   int, // what the whole computer has promised, since the start
}

@(private = "file")
promisedMemory :: proc() -> int {
	information: windows.PERFORMANCE_INFORMATION
	K32GetPerformanceInfo(&information, size_of(information))
	return int(information.CommitTotal * information.PageSize)
}

runAttempt :: proc(
	program: windows.wstring,
	layers: Layers,
	what: attempts.Attempt,
	targets: ^targeting.Targets,
	mode: string = blocks.MODE_ATTEMPT,
) -> (
	result: Result,
) {
	texts := targets.texts
	other: Started
	defer Started_end(&other)
	#partial switch what {
	case .WriteFile:
		os.remove(targets.newFile)
	case .NamedPipe:
		targeting.Targets_renewPipe(targets)
	case .OpenOtherDecoder:
		// It waits for an order that never comes.
		error: StartError
		other, error = startDecoder(
			program,
			blocks.MODE_ATTEMPT,
			layers,
			ATTEMPT_MEMORY_MB << 20,
		)
		if failure, failed := error.(StartFailure); failed {
			return {code = failure.code, text = failure.step}
		}
		texts[.OtherDecoderPID] = fmt.tprint(other.pid)
	}
	programPath, _ := windows.wstring_to_utf8(program, -1)
	texts[.Program] = targeting.kernelNames(programPath, context.temp_allocator)
	promised := promisedMemory()
	started, startError := startDecoder(
		program,
		mode,
		layers,
		ATTEMPT_MEMORY_MB << 20,
	)
	if failure, failed := startError.(StartFailure); failed {
		return {code = failure.code, text = failure.step}
	}
	defer Started_end(&started)

	targetText := strings.concatenate(
		{strings.join(slice.enumerated_array(&texts), "\n", context.temp_allocator), "\n"},
		context.temp_allocator,
	)
	order := blocks.Order {
		magic         = u32le(blocks.MAGIC),
		attempt       = u8(what),
		targetsLength = u32le(len(targetText)),
	}
	_ = Started_write(&started, mem.ptr_to_bytes(&order), ATTEMPT_TIMEOUT_MS)
	_ = Started_write(&started, transmute([]u8)targetText, ATTEMPT_TIMEOUT_MS)
	begun := time.tick_now()
	report: blocks.Report
	switch Started_read(
		&started,
		mem.ptr_to_bytes(&report),
		what == .EndlessLoop ? LOOP_MS : ATTEMPT_TIMEOUT_MS,
	) {
	case .TooLate:
		begun = time.tick_now()
		windows.TerminateProcess(started.process, 1)
		windows.WaitForSingleObject(started.process, ATTEMPT_TIMEOUT_MS)
		return {kind = .Silent, endMS = msSince(begun)}
	case .Ended:
		windows.WaitForSingleObject(started.process, ATTEMPT_TIMEOUT_MS)
		windows.GetExitCodeProcess(started.process, &result.code)
		result.kind = .Ended
		result.endMS = msSince(begun)
		return
	case .Done:
	}
	switch attempts.Outcome(report.outcome) {
	case .Worked:
		result.kind = .Worked
	case .Refused:
		result.kind = .Refused
	case .NotReached:
		result.kind = .NotReached
	}
	result.code = u32(report.code)
	result.megabytes = u32(report.megabytes)
	text := make([]u8, min(int(report.textLength), 1 << 20))
	if Started_read(&started, text, ATTEMPT_TIMEOUT_MS) == .Done {
		result.text = string(text)
	}
	#partial switch what {
	case .Memory, .SharedMemory, .SharedReserve:
		result.kind = result.megabytes > ATTEMPT_MEMORY_MB ? .Worked : .Refused
		counters := memoryCounters(started.process)
		limits: JobExtendedLimits
		QueryInformationJobObject(
			started.job,
			JOB_EXTENDED_LIMITS,
			&limits,
			size_of(limits),
			nil,
		)
		result.held = {
			private     = counters.PagefileUsage,
			inUse       = counters.WorkingSetSize,
			pageTables  = counters.QuotaPagedPoolUsage,
			shared      = sharedText(counters),
			sharedBytes = counters.SharedCommitUsage,
			job         = limits.peakJobMemory,
			computer    = promisedMemory() - promised,
		}
	}
	return
}

// The number for shared memory is new: Windows 10 22H2 has it since the update of September 2023,
// Windows 11 since 22H2. An older one refuses the longer form or, as is likely, answers it and
// leaves the number at 0 (countSharedMemory).
memoryCounters :: proc(process: windows.HANDLE) -> (counters: windows.PROCESS_MEMORY_COUNTERS_EX2) {
	counters.cb = size_of(counters)
	if !K32GetProcessMemoryInfo(process, &counters.counter, size_of(counters)) {
		counters.cb = size_of(windows.PROCESS_MEMORY_COUNTERS)
		K32GetProcessMemoryInfo(process, &counters.counter, counters.cb)
	}
	return
}

@(private = "file")
isSharedMemoryCounted: bool

// Whether this Windows counts it, tried with memory of the launcher's own that nobody looks at.
countSharedMemory :: proc() {
	RESERVED_MB :: 16
	MB :: 1 << 20
	before := memoryCounters(windows.GetCurrentProcess()).SharedCommitUsage
	section := windows.CreateFileMappingW(
		windows.INVALID_HANDLE_VALUE,
		nil,
		windows.PAGE_READWRITE,
		0,
		RESERVED_MB * MB,
		nil,
	)
	after := memoryCounters(windows.GetCurrentProcess()).SharedCommitUsage
	if section != nil {
		windows.CloseHandle(section)
	}
	isSharedMemoryCounted = after >= before + RESERVED_MB * MB * 3 / 4
	say(
		"Shared memory of the launcher: %.1f MB, and %.1f with %d MB more reserved: %s",
		f64(before) / MB,
		f64(after) / MB,
		RESERVED_MB,
		isSharedMemoryCounted ? "counted" : "NOT counted",
	)
	expect(isSharedMemoryCounted, "this Windows counts shared memory")
}

sharedText :: proc(counters: windows.PROCESS_MEMORY_COUNTERS_EX2) -> string {
	if !isSharedMemoryCounted {
		return "not counted"
	}
	return fmt.tprintf("%.1f", f64(counters.SharedCommitUsage) / (1 << 20))
}

msSince :: proc(begun: time.Tick) -> f64 {
	return time.duration_milliseconds(time.tick_since(begun))
}

// Short enough for a column.
Result_cell :: proc(result: Result, what: attempts.Attempt) -> string {
	#partial switch what {
	case .Memory, .SharedMemory, .SharedReserve:
		return fmt.tprintf("%s%d MB", result.kind == .Worked ? "WORKED " : "", result.megabytes)
	}
	switch result.kind {
	case .Worked:
		return "WORKED"
	case .Refused:
		return result.code == 0 ? "refused" : codeText(result.code)
	case .NotReached:
		return fmt.tprintf("*%s", codeText(result.code))
	case .Ended:
		return fmt.tprintf("ended %s", codeText(result.code))
	case .Silent:
		return "no answer"
	case .NotStarted:
		return "not started"
	}
	return ""
}

codeText :: proc(code: u32) -> string {
	switch code {
	case 0:
		return "0"
	case 5, 0xc000_0022:
		return "denied"
	case 367:
		return "no children"
	case 1114, 0xc000_0142:
		return "DLL failed"
	case 1455, 0xc000_012d:
		return "memory"
	case 1655, 0xc000_0604:
		return "no new code"
	case 1816, 0xc000_0044:
		return "quota"
	case 10013:
		return "WSAEACCES"
	case 0xc000_001c:
		return "no such call"
	case 0xc000_0005:
		return "bad access"
	}
	return code < 0x1_0000 ? fmt.tprintf("error %d", code) : fmt.tprintf("%x", code)
}

showAttempts :: proc(program: windows.wstring, targets: ^targeting.Targets) {
	say("\n== What still works, for each lock-down\n")
	say("Every lock-down after \"nothing\" also has the job, the refused window system, no child")
	say("processes, no new code and the hardening. \"token+start\" is the token alone, with the")
	say("container only around the start. \"*\": a library was refused on the way there.\n")
	line := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&line, "%-31s", "")
	for lockDown in LOCK_DOWNS {
		fmt.sbprintf(&line, "%-15s", lockDown.name)
	}
	say("%s", strings.to_string(line))
	worked: [len(LOCK_DOWNS)]int
	gotOut: bit_set[attempts.Attempt] // of the recommended one
	controlFailed: bit_set[attempts.Attempt]
	for what in FORBIDDEN {
		strings.builder_reset(&line)
		fmt.sbprintf(&line, "%-31s", ATTEMPT_NAMES[what])
		for lockDown, index in LOCK_DOWNS {
			result := runAttempt(program, lockDown.layers, what, targets)
			worked[index] += int(result.kind == .Worked)
			if lockDown.name == RECOMMENDED.name && result.kind == .Worked {
				gotOut += {what}
			}
			fmt.sbprintf(&line, "%-15s", Result_cell(result, what))
			if index == 0 && result.kind != .Worked {
				// Refused without a lock-down as well, as the window system is over SSH.
				controlFailed += {what}
			}
		}
		say("%s", strings.to_string(line))
	}
	strings.builder_reset(&line)
	fmt.sbprintf(&line, "%-31s", "worked")
	for count in worked {
		fmt.sbprintf(&line, "%-15s", fmt.tprintf("%d of %d", count, card(FORBIDDEN)))
	}
	say("%s", strings.to_string(line))
	expect(
		gotOut == {.SharedMemory, .SharedReserve},
		"from \"" + RECOMMENDED.name + "\" only the two about shared memory got out",
	)
	control := "every attempt works without a lock-down, so a refusal means something"
	if controlFailed != {} {
		names := make([dynamic]string, context.temp_allocator)
		for what in controlFailed {
			say(
				"\"%s\" does not work here without a lock-down either: it shows nothing.",
				ATTEMPT_NAMES[what],
			)
			append(&names, ATTEMPT_NAMES[what])
		}
		control = fmt.tprintf(
			"every attempt works without a lock-down. These do not, so their rows show nothing: %s",
			strings.join(names[:], "; ", context.temp_allocator),
		)
	}
	expect(controlFailed == {}, control)

	say("\n== A crash, an endless loop, and what the token says\n")
	for lockDown in LOCK_DOWNS {
		crash := runAttempt(program, lockDown.layers, .BadWrite, targets)
		loop := runAttempt(program, lockDown.layers, .EndlessLoop, targets)
		say(
			"%-15s crash: %s, code %x, gone after %.1f ms; loop: %s, gone %.1f ms after being ended",
			lockDown.name,
			crash.kind == .Ended ? "ended" : fmt.tprint(crash.kind),
			crash.code,
			crash.endMS,
			loop.kind == .Silent ? "ran" : fmt.tprint(loop.kind),
			loop.endMS,
		)
		say("%-15s %s", "", describeToken(program, lockDown.layers))
	}

	say("\n== What Windows counts for shared memory under \"%s\", in MB\n", RECOMMENDED.name)
	say(
		"%-31s%-9s%-9s%-9s%-9s%-9s%-13s%s",
		"",
		"taken",
		"private",
		"shared",
		"in use",
		"the job",
		"page tables",
		"the whole computer, more than before",
	)
	for what in ([?]attempts.Attempt{.Memory, .SharedMemory, .SharedReserve}) {
		result := runAttempt(program, RECOMMENDED.layers, what, targets)
		MB :: 1 << 20
		say(
			"%-31s%-9d%-9d%-9s%-9d%-9d%-13.1f%d",
			ATTEMPT_NAMES[what],
			result.megabytes,
			result.held.private / MB,
			result.held.shared,
			result.held.inUse / MB,
			result.held.job / MB,
			f64(result.held.pageTables) / MB,
			result.held.computer / MB,
		)
		if what == .SharedReserve {
			expect(
				isSharedMemoryCounted &&
				result.megabytes > ATTEMPT_MEMORY_MB &&
				result.held.sharedBytes >= u64(result.megabytes) * MB,
				"all of what a decoder reserves at once is in \"shared\"",
			)
		}
	}

	say("\n== The token for nobody (what NtImpersonateAnonymousToken gives)\n")
	for lockDown in LOCK_DOWNS {
		result := runAttempt(program, lockDown.layers, .AnonymousToken, targets)
		if lockDown.name == RECOMMENDED.name {
			STATUS_ACCESS_DENIED :: 0xc000_0022
			expect(
				result.kind == .Refused && result.code == STATUS_ACCESS_DENIED,
				"the token for nobody is denied under \"" + RECOMMENDED.name + "\"",
			)
		}
		if result.kind != .Worked {
			say("%-15s %s", lockDown.name, Result_cell(result, .AnonymousToken))
			continue
		}
		say("%-15s %s", lockDown.name, result.text)
		say(
			"%-15s with it, %s",
			"",
			whatWorks(program, lockDown.layers, targets, blocks.MODE_ATTEMPT_AS_NOBODY),
		)
		byDriver := runAttempt(
			program,
			lockDown.layers,
			.SocketByDriver,
			targets,
			blocks.MODE_ATTEMPT_AS_NOBODY,
		)
		if byDriver.kind == .Refused {
			say("%-15s the driver alone: %s: %s", "", byDriver.text, codeText(byDriver.code))
		}
	}

	say("\n== What opens by way of the handles a decoder has since its start\n")
	throughHandles := runAttempt(program, RECOMMENDED.layers, .ThroughHandles, targets)
	sayLines(throughHandles.text)

	say("\n== The handles of a decoder under \"%s\"\n", RECOMMENDED.name)
	handles := runAttempt(program, RECOMMENDED.layers, .Handles, targets)
	if handles.kind != .Worked {
		say("not read: %v %s", handles.kind, codeText(handles.code))
	}
	sayLines(handles.text)
	sayKinds(handles.text)
}

// Which of them HayChat's own decoder keeps: this one closes none.
@(private = "file")
sayKinds :: proc(handles: string) {
	counts := make(map[string]int, context.temp_allocator)
	handles := handles
	for line in strings.split_lines_iterator(&handles) {
		isPipe := strings.has_suffix(line, ", input") || strings.has_suffix(line, ", output")
		at := strings.index(line, ", access ")
		if at > 0 && !isPipe && !strings.has_prefix(line, " ") {
			counts[line[:at]] += 1
		}
	}
	kinds, _ := slice.map_keys(counts, context.temp_allocator)
	slice.sort(kinds)
	say("\nTheir kinds, besides the two pipes, and what HayChat's own decoder does with them:\n")
	for kind in kinds {
		mayStay := slice.contains(decoder.KINDS_THAT_MAY_STAY[:], kind)
		what := mayStay ? "may stay" : "closed before the picture is read"
		if kind == "Thread" {
			what = "its own may stay"
		}
		say("%-24s%-4d%s", kind, counts[kind], what)
	}
	expect(len(kinds) > 0, "the kinds of handles could be listed")
}

@(private = "file")
sayLines :: proc(text: string) {
	text := text
	for entry in strings.split_lines_iterator(&text) {
		if at := strings.index(entry, " to process "); at >= 0 {
			pid, _ := strconv.parse_uint(entry[at + len(" to process "):], 10)
			say("%s (%s)", entry, processName(u32(pid)))
		} else {
			say("%s", entry)
		}
	}
}

@(private = "file")
processName :: proc(pid: u32) -> string {
	snapshot := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	defer windows.CloseHandle(snapshot)
	entry := windows.PROCESSENTRY32W {
		dwSize = size_of(windows.PROCESSENTRY32W),
	}
	for more := windows.Process32FirstW(snapshot, &entry);
	    more;
	    more = windows.Process32NextW(snapshot, &entry) {
		if entry.th32ProcessID == pid {
			name, _ := windows.wstring_to_utf8(windows.wstring(raw_data(entry.szExeFile[:])), -1)
			return name
		}
	}
	return "gone"
}

// What the proof is worth: with one layer taken out, something must get through.
showLayers :: proc(program: windows.wstring, targets: ^targeting.Targets) {
	say("\n== \"%s\" with one layer taken out\n", RECOMMENDED.name)
	say("with all of them:         %s", whatWorks(program, RECOMMENDED.layers, targets))
	for layer in RECOMMENDED.layers {
		say(
			"without %-17v %s",
			layer,
			whatWorks(program, RECOMMENDED.layers - {layer}, targets),
		)
	}
	say("\nAnd when the decoder forgets to give up the token it was started with:\n")
	for lockDown in LOCK_DOWNS {
		if .RestrictedToken in lockDown.layers {
			say(
				"%-15s %s",
				lockDown.name,
				whatWorks(
					program,
					lockDown.layers,
					targets,
					blocks.MODE_ATTEMPT_WITH_START_TOKEN,
				),
			)
		}
	}
}

@(private = "file")
whatWorks :: proc(
	program: windows.wstring,
	layers: Layers,
	targets: ^targeting.Targets,
	mode: string = blocks.MODE_ATTEMPT,
) -> string {
	line := strings.builder_make(context.temp_allocator)
	count := 0
	for what in FORBIDDEN {
		result := runAttempt(program, layers, what, targets, mode)
		if result.kind == .Worked {
			fmt.sbprintf(&line, "%s%s", count > 0 ? "; " : "", ATTEMPT_NAMES[what])
			count += 1
		} else if result.kind == .NotStarted {
			return fmt.tprintf("does not start: %s %s", result.text, codeText(result.code))
		}
	}
	return fmt.tprintf("%d: %s", count, count > 0 ? strings.to_string(line) : "nothing")
}

@(private = "file")
describeToken :: proc(program: windows.wstring, layers: Layers) -> string {
	started, error := startDecoder(program, blocks.MODE_ATTEMPT, layers, ATTEMPT_MEMORY_MB << 20)
	if failure, failed := error.(StartFailure); failed {
		return fmt.tprintf("%s: %s", failure.step, codeText(failure.code))
	}
	defer Started_end(&started)
	token: windows.HANDLE
	if !windows.OpenProcessToken(started.process, windows.TOKEN_QUERY, &token) {
		return fmt.tprintf("its token cannot be read: %s", codeText(windows.GetLastError()))
	}
	defer windows.CloseHandle(token)
	contained := (^u32)(tokenInformation(token, .TokenIsAppContainer))^
	privileges := (^TokenPrivileges)(tokenInformation(token, .TokenPrivileges))
	groups := (^TokenGroups)(tokenInformation(token, .TokenGroups))
	restricted := (^TokenGroups)(tokenInformation(token, .TokenRestrictedSids))
	enabled := 0
	for group in ([^]windows.SID_AND_ATTRIBUTES)(&groups.groups)[:groups.count] {
		enabled += int(group.Attributes & (SE_GROUP_USE_FOR_DENY_ONLY | SE_GROUP_INTEGRITY) == 0)
	}
	label := (^windows.SID_AND_ATTRIBUTES)(tokenInformation(token, .TokenIntegrityLevel))
	integrity := (^u32)(uintptr(label.Sid) + 8)^
	return fmt.tprintf(
		"token: integrity 0x%x, %d privileges, %d groups in use, %d restricting, container: %s",
		integrity,
		privileges.count,
		enabled,
		restricted.count,
		contained != 0 ? "yes" : "no",
	)
}
