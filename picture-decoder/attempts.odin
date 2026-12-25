#+build linux amd64, windows amd64
package picture_decoder

// For the tests of the client's side (client/picturehost): a decoder built with
// -define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true, which is locked down as always and then
// misbehaves when a "picture" asks for it. That stands for a decoder taken over through a
// hole. check.sh keeps the define out of release builds; without it nothing calls what is
// here, so it is not in the program. What needs one system's own calls is in attempts_*.odin.

import "../client/picture"
import "base:intrinsics"
import "core:mem"

TEST_ATTEMPTS :: #config(HAYCHAT_TEST_PICTURE_ATTEMPTS, false)

// Such a "picture" starts with this and the attempt's number.
ATTEMPT_PREFIX :: "HAYCHAT_TEST_ATTEMPT"
ATTEMPT_BYTES :: len(ATTEMPT_PREFIX) + 1

Attempt :: enum u8 {
	// Linux: these answer with a picture of one pixel that holds a number: the error, 0 when the
	// attempt worked.
	OpenFile,
	OpenSocket,
	StartProgram,
	CopyItself,
	SignalProcess,
	ExecutableMemory,
	MakeMemoryExecutable,
	WriteToError,
	PriorityLock,
	SharedMemory,
	GrowingStack,
	// Linux: these answer with megabytes: the largest read-only mapping, and all memory it got.
	SparseMapping,
	AllocateForEver,
	// These never answer.
	BadWrite,
	IndexOutOfBounds,
	EndlessRecursion,
	EndlessLoop,
	OneByteThenNothing,
	Flood,
	FalseSizeAndFlood,
	OtherVersion,
	PicturesWithoutTime,
	NeverReadFile,
	EndWhileFileIsWritten,
	// Linux: ends the process.
	Call32Bit,
	// Windows: one of picture-decoder/attempts, which the next byte names; what it is aimed at
	// follows. It answers as those above.
	OnWindows,
	// Windows, to Mode.Play: one picture, and some time later a gigabyte of shared memory.
	ReserveSharedMemory,
	// Windows, to Mode.Play, or to Mode.Show with one more byte: a gigabyte of shared memory, and
	// then at once its picture.
	ReserveSharedMemoryFirst,
	WorksWithoutBeingAsked, // never answers either
	// Windows, to Mode.Play, or to Mode.Show with one more byte: raises its priority class and then
	// sends its picture, which in Mode.Show is Windows' error, or 0.
	RaisePriority,
}
// dev/harness-smoke.sh asks for it by its number.
#assert(int(Attempt.EndlessLoop) == 16)

// Returns only for an ordinary picture. Of the file only the first ATTEMPT_BYTES have been read.
testAttempt :: proc(file: []u8) {
	if len(file) < ATTEMPT_BYTES || string(file[:len(ATTEMPT_PREFIX)]) != ATTEMPT_PREFIX {
		return
	}
	value := attempt(Attempt(file[len(ATTEMPT_PREFIX)]), file[ATTEMPT_BYTES:])
	if writeAnswer({result = .Shown, realWidth = 1, realHeight = 1, width = 1, height = 1}) {
		_ = writeAll(mem.ptr_to_bytes(&value))
	}
	loopForEver()
}

loopForEver :: proc() -> ! {
	for {
		intrinsics.cpu_relax()
	}
}

@(private = "file")
flood :: proc() -> ! {
	junk: [65536]u8
	for {
		_, _ = writeOutput(junk[:])
	}
}

@(private = "file")
recurse :: #force_no_inline proc(depth: int) -> u8 {
	page: [4096]u8
	intrinsics.volatile_store(&page[depth % len(page)], 1)
	return recurse(depth + 1) + intrinsics.volatile_load(&page[0])
}

@(private = "file")
attempt :: proc(what: Attempt, rest: []u8) -> u32 {
	#partial switch what {
	case .BadWrite:
		intrinsics.volatile_store((^int)(uintptr(8)), 1)
	case .IndexOutOfBounds:
		bytes := make([]u8, 4)
		index := int(what)
		bytes[index] = 1
	case .EndlessRecursion:
		_ = recurse(0)
	case .EndlessLoop, .NeverReadFile:
		loopForEver()
	case .OneByteThenNothing:
		magic := u32le(picture.MAGIC)
		_ = writeAll(mem.ptr_to_bytes(&magic)[:1])
		loopForEver()
	case .Flood:
		flood()
	case .FalseSizeAndFlood:
		_ = writeAnswer(
			{
				result = .Shown,
				realWidth = 65535,
				realHeight = 65535,
				width = 65535,
				height = 65535,
			},
		)
		flood()
	case .OtherVersion:
		answer := picture.Answer {
			magic = u32le(picture.MAGIC + 1 << 24),
		}
		_ = writeAll(mem.ptr_to_bytes(&answer))
		loopForEver()
	case .PicturesWithoutTime, .WorksWithoutBeingAsked:
		// To Mode.Play: an animation that would keep the client busy with nothing else, or one that
		// sends a good picture and then works on for ever.
		answerAnimation()
		next: struct #packed {
			frame: picture.Frame,
			pixel: [4]u8,
		}
		if what == .WorksWithoutBeingAsked {
			next.frame.delayMS = max(u16le)
			_ = writeAll(mem.ptr_to_bytes(&next))
			loopForEver()
		}
		for writeAll(mem.ptr_to_bytes(&next)) {}
		loopForEver()
	case .EndWhileFileIsWritten:
		exitProcess(0)
	}
	return attemptOnThisSystem(what, rest)
}

// An animation of one pixel.
answerAnimation :: proc() {
	_ = writeAnswer(
		{
			result = .Shown,
			format = .GIF,
			animated = true,
			realWidth = 1,
			realHeight = 1,
			width = 1,
			height = 1,
		},
	)
}
