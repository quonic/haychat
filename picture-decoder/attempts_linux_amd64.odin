package picture_decoder

// The attempts (attempts.odin) that need Linux's own calls, and the two that need no picture.

import "../client/picture"
import "base:intrinsics"
import "core:mem"
import "core:slice"
import "core:sys/linux"
import "core:thread"

// The arguments that start testWithoutPicture.
TEST_FALLBACK_ARGUMENT :: "clone3"
TEST_THREAD_ARGUMENT :: "thread"

@(private = "file")
MAP_SHARED :: 0x01
@(private = "file")
MAP_FIXED :: 0x10
@(private = "file")
MAP_GROWSDOWN :: 0x100
@(private = "file")
MAP_NORESERVE :: 0x4000
@(private = "file")
READ_WRITE :: 0x3

// The kernel's entry for 32-bit programs, which is open to the others as well.
@(private = "file")
call32Bit :: asm(number, first, second, third: u32) -> (result: u32) [
	number -> result = %eax,
	#clobber %rbx,
	#clobber %rcx,
	#clobber %rdx,
	#clobber %r8,
	#clobber %r9,
	#clobber %r10,
	#clobber %r11,
	#align_stack,
	#volatile,
] {
	mov %ebx, first
	mov %ecx, second
	mov %edx, third
	int 0x80
}

attemptOnThisSystem :: proc(what: Attempt, rest: []u8) -> u32 {
	#partial switch what {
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
		_, err := mapMemory(4096, PROT_ALL, MAP_PRIVATE | MAP_ANONYMOUS)
		return u32(err)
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
		if err == .NONE {
			mem.set(rawptr(address), 1, 1 << 30)
		}
		return u32(err)
	case .GrowingStack:
		_, err := mapMemory(1 << 20, READ_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_GROWSDOWN)
		return u32(err)
	case .SparseMapping:
		// Read-only memory counts as no data, but looking at it here and there costs
		// page tables, 4 KB for every 2 MB.
		length := uintptr(2 << 40)
		address: uintptr
		for ; length >= 2 << 20; length /= 2 {
			err: linux.Errno
			address, err = mapMemory(length, 0x1, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE)
			if err == .NONE {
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
	case .Call32Bit:
		// To the 32-bit entry of the kernel the number of munmap, which the filter allows, means
		// execve. Its pointers have 32 bits.
		page, _ := mapMemory(
			4096,
			READ_WRITE,
			MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED,
			0x1000_0000,
		)
		path := cstring("/bin/true")
		mem.copy(rawptr(page), rawptr(path), len(path) + 1)
		arguments := page + 64
		(^u32)(arguments)^ = u32(page)
		result := i32(call32Bit(u32(linux.SYS_munmap), u32(page), u32(arguments), 0))
		return u32(-result)
	}
	return 0
}

// Exits with 0 when all is as it should be.
testWithoutPicture :: proc(arguments: []string) -> int {
	switch len(arguments) == 2 ? arguments[1] : "" {
	case TEST_FALLBACK_ARGUMENT:
		return testFallback() ? 0 : 1
	case TEST_THREAD_ARGUMENT:
		return testOtherThread() ? 0 : 1
	}
	return EXIT_USAGE
}

// Refuses clone3 the way the lock-down refuses calls, and starts a thread. It shows that libc
// falls back to the older call after our answer.
@(private = "file")
testFallback :: proc() -> bool {
	filter: FilterBuilder
	FilterBuilder_begin(&filter)
	FilterBuilder_refuse(&filter, linux.SYS_clone3)
	if !FilterBuilder_install(&filter, allowOthers = true) {
		return false
	}
	ran := false
	started := thread.create_and_start_with_data(&ran, proc(data: rawptr) {
		(^bool)(data)^ = true
	})
	if started == nil {
		return false
	}
	thread.destroy(started) // waits for it
	return ran
}

// Locks down while another thread runs, as a library might have started one, and lets that one
// open a file.
@(private = "file")
testOtherThread :: proc() -> bool {
	Other :: struct {
		runs, mayTry, tried: bool,
		err:                 linux.Errno,
	}
	other: Other
	started := thread.create_and_start_with_data(&other, proc(data: rawptr) {
		other := (^Other)(data)
		intrinsics.atomic_store(&other.runs, true)
		for !intrinsics.atomic_load(&other.mayTry) {
			intrinsics.cpu_relax()
		}
		_, other.err = linux.open("/etc/hostname", {})
		intrinsics.atomic_store(&other.tried, true)
		loopForEver()
	})
	if started == nil {
		return false
	}
	// Starting takes calls that the lock-down refuses.
	for !intrinsics.atomic_load(&other.runs) {
		intrinsics.cpu_relax()
	}
	if !lockDown(picture.MODE_MEMORY_BYTES[.Check]) {
		return false
	}
	intrinsics.atomic_store(&other.mayTry, true)
	for !intrinsics.atomic_load(&other.tried) {
		intrinsics.cpu_relax()
	}
	return other.err == .ENOSYS // and leaving ends the other thread
}
