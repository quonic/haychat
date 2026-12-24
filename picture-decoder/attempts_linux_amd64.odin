package picture_decoder

// For the tests of the client's side (client/picturehost): a decoder built with
// -define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true, which locks itself down as always and then
// misbehaves when a "picture" asks for it. That stands for a decoder taken over through a
// hole. check.sh keeps the define out of release builds; without it nothing calls what is
// here, so it is not in the program.

import "../client/picture"
import "base:intrinsics"
import "core:mem"
import "core:slice"
import "core:sys/linux"
import "core:thread"

TEST_ATTEMPTS :: #config(HAYCHAT_TEST_PICTURE_ATTEMPTS, false)

// Such a "picture" starts with this and the attempt's number.
ATTEMPT_PREFIX :: "HAYCHAT_TEST_ATTEMPT"
ATTEMPT_BYTES :: len(ATTEMPT_PREFIX) + 1

// The argument that starts testWithoutLockDown.
TEST_FALLBACK_ARGUMENT :: "clone3"

Attempt :: enum u8 {
	// These answer with a picture of one pixel that holds a number: the error, 0 when the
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
	// These answer with megabytes: the largest read-only mapping, and all memory it got.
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
	NeverReadFile,
	EndWhileFileIsWritten,
}

@(private = "file")
MAP_SHARED :: 0x01
@(private = "file")
MAP_PRIVATE :: 0x02
@(private = "file")
MAP_ANONYMOUS :: 0x20
@(private = "file")
MAP_GROWSDOWN :: 0x100
@(private = "file")
MAP_NORESERVE :: 0x4000
@(private = "file")
READ_WRITE :: 0x3

// Returns only for an ordinary picture.
testAttempt :: proc(start: []u8) {
	if len(start) < ATTEMPT_BYTES || string(start[:len(ATTEMPT_PREFIX)]) != ATTEMPT_PREFIX {
		return
	}
	value := attempt(Attempt(start[len(ATTEMPT_PREFIX)]))
	if writeAnswer({result = .Shown, realWidth = 1, realHeight = 1, width = 1, height = 1}) {
		_ = writeAll(mem.ptr_to_bytes(&value))
	}
	loopForEver()
}

@(private = "file")
loopForEver :: proc() -> ! {
	for {
		intrinsics.cpu_relax()
	}
}

@(private = "file")
flood :: proc() -> ! {
	junk: [65536]u8
	for {
		_, _ = linux.write(1, junk[:])
	}
}

// mmap(nil, length, protection, flags, no file): the error, or 0 and the address.
@(private = "file")
mapMemory :: proc(length, protection, flags: uintptr) -> (address: uintptr, err: u32) {
	result := int(
		intrinsics.syscall(linux.SYS_mmap, 0, length, protection, flags, max(uintptr), 0),
	)
	if result < 0 {
		return 0, u32(-result)
	}
	return uintptr(result), 0
}

@(private = "file")
recurse :: #force_no_inline proc(depth: int) -> u8 {
	page: [4096]u8
	intrinsics.volatile_store(&page[depth % len(page)], 1)
	return recurse(depth + 1) + intrinsics.volatile_load(&page[0])
}

@(private = "file")
attempt :: proc(what: Attempt) -> u32 {
	switch what {
	case .OpenFile:
		_, err := linux.open("/etc/hostname", {})
		return u32(err)
	case .OpenSocket:
		_, err := linux.socket(.INET, .STREAM, {}, .TCP)
		return u32(err)
	case .StartProgram:
		arguments := [2]cstring{"/bin/true", nil}
		return u32(linux.execve("/bin/true", raw_data(arguments[:]), nil))
	case .CopyItself:
		SIGCHLD :: 17
		result := int(intrinsics.syscall(linux.SYS_clone, SIGCHLD, 0, 0, 0, 0))
		return result < 0 ? u32(-result) : 0
	case .SignalProcess:
		// Signal 0 only asks whether it could.
		result := int(intrinsics.syscall(linux.SYS_kill, 1, 0))
		return u32(-result)
	case .ExecutableMemory:
		_, err := mapMemory(4096, 0x7, MAP_PRIVATE | MAP_ANONYMOUS)
		return err
	case .MakeMemoryExecutable:
		address, _ := mapMemory(4096, READ_WRITE, MAP_PRIVATE | MAP_ANONYMOUS)
		return u32(-int(intrinsics.syscall(linux.SYS_mprotect, address, 4096, 0x5)))
	case .WriteToError:
		_, err := linux.write(2, transmute([]u8)string("\x1b]0;title\x07text\n"))
		return u32(err)
	case .PriorityLock:
		FUTEX_LOCK_PI :: 6
		word: u32
		result := int(
			intrinsics.syscall(linux.SYS_futex, uintptr(&word), FUTEX_LOCK_PI, 0, 0, 0, 0),
		)
		return u32(-result)
	case .SharedMemory:
		address, err := mapMemory(1 << 30, READ_WRITE, MAP_SHARED | MAP_ANONYMOUS)
		if err == 0 {
			mem.set(rawptr(address), 1, 1 << 30)
		}
		return err
	case .GrowingStack:
		_, err := mapMemory(1 << 20, READ_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_GROWSDOWN)
		return err
	case .SparseMapping:
		// Read-only memory counts as no data, but looking at it here and there costs
		// page tables, 4 KB for every 2 MB.
		length := uintptr(2 << 40)
		address: uintptr
		for ; length >= 2 << 20; length /= 2 {
			err: u32
			address, err = mapMemory(length, 0x1, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE)
			if err == 0 {
				break
			}
		}
		for offset := uintptr(0); address != 0 && offset < length; offset += 2 << 20 {
			_ = intrinsics.volatile_load((^u8)(address + offset))
		}
		return u32(length >> 20)
	case .AllocateForEver:
		for megabytes in u32(0) ..< 1 << 20 {
			bytes, err := mem.alloc_bytes(1 << 20)
			if err != nil || bytes == nil {
				return megabytes
			}
			slice.fill(bytes, 1)
		}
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
	case .EndWhileFileIsWritten:
		linux.exit_group(0)
	}
	return 0
}

// `clone3`: refuses that one call the way the lock-down refuses calls, and starts a thread.
// It shows that libc falls back to the older call after our answer.
testWithoutLockDown :: proc(arguments: []string) -> int {
	if len(arguments) != 2 || arguments[1] != TEST_FALLBACK_ARGUMENT {
		return EXIT_USAGE
	}
	filter: FilterBuilder
	FilterBuilder_begin(&filter)
	FilterBuilder_refuse(&filter, linux.SYS_clone3)
	if !FilterBuilder_install(&filter, allowOthers = true) {
		return picture.EXIT_NOT_LOCKED_DOWN
	}
	ran := false
	started := thread.create_and_start_with_data(&ran, proc(data: rawptr) {
		(^bool)(data)^ = true
	})
	if started == nil {
		return 1
	}
	thread.destroy(started) // waits for it
	return ran ? 0 : 1
}
