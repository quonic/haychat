package picture_decoder

// The attempts (attempts.odin) that need Windows' own calls: those of picture-decoder/attempts,
// and a decoder that takes the computer's memory. And stand-ins for other programs, where the tests
// on Linux use shell scripts: which one it is says the name of the program's file.

import "../client/picture"
import "attempts"
import "core:mem"
import "core:strings"
import "core:sys/windows"
import "core:time"

foreign import kernel32 "system:Kernel32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32 {
	CreateJobObjectW :: proc(attributes: rawptr, name: windows.wstring) -> windows.HANDLE ---
	SetPriorityClass :: proc(process: windows.HANDLE, class: u32) -> windows.BOOL ---
}

StandIn :: enum u8 {
	Silent, // ends without an answer
	Refused, // says that it could not be locked down
	Nonsense,
	OtherVersion,
	Slow, // never answers
	// The real decoder, but
	KeepsHandle, // with a handle that cannot be closed,
	KeepsIntegrity, // without lowering its integrity,
	KeepsToken, // or without closing the handle of its token.
}

@(rodata)
STAND_IN_NAMES := [StandIn]string {
	.Silent         = "stand-in-silent.exe",
	.Refused        = "stand-in-refused.exe",
	.Nonsense       = "stand-in-nonsense.exe",
	.OtherVersion   = "stand-in-other-version.exe",
	.Slow           = "stand-in-slow.exe",
	.KeepsHandle    = "stand-in-keeps-handle.exe",
	.KeepsIntegrity = "stand-in-keeps-integrity.exe",
	.KeepsToken     = "stand-in-keeps-token.exe",
}

@(private = "file")
standIn: Maybe(StandIn)

isStandIn :: proc(which: StandIn) -> bool {
	return standIn == which
}

prepareAttempts :: proc() {
	attempts.loadWindowSystemCalls()
	// As if this Windows left handles of kinds from the start that it does not leave: a job, and the
	// process itself. The attempt KeepHandle looks for them.
	_ = makeJob()
	itself: windows.HANDLE
	windows.DuplicateHandle(
		windows.GetCurrentProcess(),
		windows.GetCurrentProcess(),
		windows.GetCurrentProcess(),
		&itself,
		0,
		false,
		windows.DUPLICATE_SAME_ACCESS,
	)
}

@(private = "file")
makeJob :: proc() -> windows.HANDLE {
	return CreateJobObjectW(nil, nil)
}

attemptOnThisSystem :: proc(what: Attempt, rest: []u8) -> u32 {
	#partial switch what {
	case .OnWindows:
		if !readAll(rest) || len(rest) == 0 || rest[0] > u8(max(attempts.Attempt)) {
			return max(u32)
		}
		return attemptOf(attempts.Attempt(rest[0]), string(rest[1:]))
	case .ReserveSharedMemory:
		answerAnimation()
		writeFirstPicture()
		time.sleep(20 * time.Millisecond) // the client looks when it gets the picture
		reserveSharedMemory()
		loopForEver()
	case .ReserveSharedMemoryFirst:
		reserveSharedMemory()
		if len(rest) > 0 {
			return 0 // to Mode.Show
		}
		answerAnimation()
		writeFirstPicture()
		loopForEver()
	case .RaisePriority:
		itself, class := windows.GetCurrentProcess(), u32(windows.ABOVE_NORMAL_PRIORITY_CLASS)
		error := SetPriorityClass(itself, class) ? 0 : windows.GetLastError()
		if len(rest) > 0 {
			return error // to Mode.Show
		}
		answerAnimation()
		writeFirstPicture()
		loopForEver()
	}
	return max(u32)
}

@(private = "file")
writeFirstPicture :: proc() {
	first: struct #packed {
		frame: picture.Frame,
		pixel: [4]u8,
	}
	first.frame.delayMS = picture.ANIMATION_BEAT_MS
	_ = writeAll(mem.ptr_to_bytes(&first))
}

@(private = "file")
reserveSharedMemory :: proc() {
	targets: attempts.TargetTexts
	_ = attempts.attempt(.SharedReserve, &targets)
}

// The targets come one on each line. 0 when the attempt worked, and megabytes when it was about
// memory.
@(private = "file")
attemptOf :: proc(what: attempts.Attempt, targetLines: string) -> u32 {
	targets: attempts.TargetTexts
	lines := targetLines
	for &target in targets {
		target, _ = strings.split_iterator(&lines, "\n")
	}
	result := attempts.attempt(what, &targets)
	#partial switch what {
	case .Memory, .SharedMemory, .SharedReserve:
		return result.megabytes
	}
	return result.outcome == .Worked ? 0 : max(result.code, 1)
}

testWithoutPicture :: proc(arguments: []string) -> int {
	return EXIT_USAGE
}

// Returns when this program is the real decoder, though perhaps one that leaves something out.
beStandIn :: proc(program: string) {
	for name, which in STAND_IN_NAMES {
		if !strings.has_suffix(program, name) {
			continue
		}
		standIn = which
		switch which {
		case .Silent:
			exitProcess(0)
		case .Refused:
			exitProcess(picture.EXIT_NOT_LOCKED_DOWN)
		case .Nonsense:
			for writeAll(transmute([]u8)string("y\ny\ny\ny\n")) {}
			exitProcess(0)
		case .OtherVersion:
			answer: [size_of(picture.Answer)]u8
			copy(answer[:], "HCP\x7f")
			_ = writeAll(answer[:])
			loopForEver()
		case .Slow:
			time.sleep(100 * time.Second)
			exitProcess(0)
		case .KeepsHandle:
			windows.SetHandleInformation(
				makeJob(),
				windows.HANDLE_FLAG_PROTECT_FROM_CLOSE,
				windows.HANDLE_FLAG_PROTECT_FROM_CLOSE,
			)
		case .KeepsIntegrity, .KeepsToken:
		}
	}
}
