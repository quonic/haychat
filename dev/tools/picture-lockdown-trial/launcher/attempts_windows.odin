package trial_launcher

// Runs every attempt in a process of its own and shows, beside each lock-down, what still worked.

import "../blocks"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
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
}

@(private = "file", rodata)
ATTEMPT_NAMES := [blocks.Attempt]string {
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
	.NamedPipe           = "open the launcher's pipe",
	.SharedObject        = "open the launcher's memory",
	.SharedObjectOpenToAll = "open memory open to everyone",
	.QueryClient         = "ask about the launcher",
	.OpenClient          = "read the launcher's memory",
	.OpenOtherDecoder    = "read another decoder's memory",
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
	.Handles             = "list its handles",
	.BadWrite            = "crash",
	.EndlessLoop         = "never end",
}

// The attempts of the table: something that must not work.
@(private = "file")
FORBIDDEN :: ~bit_set[blocks.Attempt]{.Handles, .BadWrite, .EndlessLoop}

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
}

runAttempt :: proc(
	program: windows.wstring,
	layers: Layers,
	what: blocks.Attempt,
	targets: ^Targets,
	mode: string = blocks.MODE_ATTEMPT,
) -> (
	result: Result,
) {
	texts := targets.texts
	other: Started
	defer Started_end(&other)
	#partial switch what {
	case .WriteFile:
		os.remove(strings.concatenate({texts[.Folder], "\\written-by-the-decoder.txt"}))
	case .NamedPipe:
		Targets_renewPipe(targets)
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
	switch blocks.Outcome(report.outcome) {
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
	case .Memory, .SharedMemory:
		result.kind = result.megabytes > ATTEMPT_MEMORY_MB ? .Worked : .Refused
	}
	return
}

msSince :: proc(begun: time.Tick) -> f64 {
	return time.duration_milliseconds(time.tick_since(begun))
}

// Short enough for a column.
@(private = "file")
Result_cell :: proc(result: Result, what: blocks.Attempt) -> string {
	#partial switch what {
	case .Memory, .SharedMemory:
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

showAttempts :: proc(program: windows.wstring, targets: ^Targets) {
	say("\n== What still works, for each lock-down\n")
	say("Every lock-down after \"nothing\" also has the job, the refused window system, no child")
	say("processes, no new code and the hardening. \"*\": a library was refused on the way there.\n")
	line := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&line, "%-31s", "")
	for lockDown in LOCK_DOWNS {
		fmt.sbprintf(&line, "%-15s", lockDown.name)
	}
	say("%s", strings.to_string(line))
	worked: [len(LOCK_DOWNS)]int
	controlFailed: bit_set[blocks.Attempt]
	for what in FORBIDDEN {
		strings.builder_reset(&line)
		fmt.sbprintf(&line, "%-31s", ATTEMPT_NAMES[what])
		for lockDown, index in LOCK_DOWNS {
			result := runAttempt(program, lockDown.layers, what, targets)
			worked[index] += int(result.kind == .Worked)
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
	for what in controlFailed {
		say(
			"\"%s\" does not work here without a lock-down either: it shows nothing.",
			ATTEMPT_NAMES[what],
		)
	}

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

	say("\n== The handles of a decoder under \"%s\"\n", RECOMMENDED.name)
	handles := runAttempt(program, RECOMMENDED.layers, .Handles, targets)
	if handles.kind != .Worked {
		say("not read: %v %s", handles.kind, codeText(handles.code))
	}
	text := handles.text
	for entry in strings.split_lines_iterator(&text) {
		// The numbers of the user's account are nobody's business.
		if at := strings.index(entry, "S-1-5-21-"); at >= 0 {
			say("%s(the user)", entry[:at])
		} else {
			say("%s", entry)
		}
	}
}

// What the proof is worth: with one layer taken out, something must get through.
showLayers :: proc(program: windows.wstring, targets: ^Targets) {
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
	targets: ^Targets,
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
