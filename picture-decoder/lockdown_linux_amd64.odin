package picture_decoder

// What the decoder gives up before it reads the first byte of a picture (#142, section 3 of
// docs/plan/2026-12-24-image-previews.md). Afterwards it can read its standard input, write
// its standard output, use a limited amount of memory, and end. A picture that takes the
// process over through a hole in a decoder gets no further than that.
//
// The list of system calls is for x86-64, which is the only Linux HayChat is built for.
// Another architecture needs a list and a test run of its own, not a copy of this file.

import "base:intrinsics"
import "core:sys/linux"

// Only for tests of the client's check: a decoder that never locks itself down. check.sh
// keeps it out of release builds.
@(private = "file")
NO_LOCKDOWN :: #config(HAYCHAT_TEST_PICTURE_NO_LOCKDOWN, false)

@(private = "file")
PAGE_BYTES :: 4096
@(private = "file")
STACK_BYTES :: 8 << 20

@(private = "file")
PR_SET_PDEATHSIG :: 1
@(private = "file")
PR_SET_DUMPABLE :: 4
@(private = "file")
PR_SET_NO_NEW_PRIVS :: 38

@(private = "file")
Resource :: enum uintptr {
	FSIZE  = 1,
	STACK  = 3,
	CORE   = 4,
	NPROC  = 6,
	NOFILE = 7,
	AS     = 9,
}

// Classic BPF, the language of seccomp filters: struct sock_filter and struct sock_fprog.
@(private = "file")
Instruction :: struct {
	code:                u16,
	ifTrue, ifFalse:     u8, // instructions to skip
	value:               u32,
}
#assert(size_of(Instruction) == 8)
@(private = "file")
Program :: struct {
	length:       u16,
	instructions: [^]Instruction,
}

@(private = "file")
LOAD :: 0x20 // a 32-bit word of struct seccomp_data
@(private = "file")
IF_EQUAL :: 0x15
@(private = "file")
IF_ANY_BIT :: 0x45
@(private = "file")
RETURN :: 0x06

// Places in struct seccomp_data. Arguments are 64 bits each, the low half first.
@(private = "file")
DATA_CALL :: 0
@(private = "file")
DATA_ARCHITECTURE :: 4
@(private = "file")
DATA_ARGUMENT :: 16

@(private = "file")
AUDIT_ARCH_X86_64 :: 0xc000_003e
@(private = "file")
ANSWER_KILL :: 0x8000_0000
@(private = "file")
ANSWER_ALLOW :: 0x7fff_0000
// "This kernel does not have the call": libc then falls back to an older one. After EPERM it
// would give up.
@(private = "file")
ANSWER_REFUSE :: 0x0005_0000 | u32(linux.Errno.ENOSYS)

@(private = "file")
PROT_EXEC :: 4
// What an ordinary allocation asks mmap for: MAP_PRIVATE, MAP_FIXED, MAP_ANONYMOUS,
// MAP_NORESERVE and MAP_STACK. Shared memory and mappings that grow are not among them.
@(private = "file")
MAP_ALLOWED :: 0x02 | 0x10 | 0x20 | 0x4000 | 0x2_0000

// The first steps, some of which need files: end with the client, be the first to go when memory
// runs out. False when the client has ended already.
prepareProcess :: proc(client: linux.Pid) -> bool {
	if linux.prctl(PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0) != .NONE {
		return false
	}
	// The signal comes only for a client that ends from now on. One that ended before has left
	// this process to another parent, and a file that keeps the decoder busy would never let it
	// notice the closed pipe.
	if linux.getppid() != client {
		return false
	}
	file, err := linux.open("/proc/self/oom_score_adj", {.WRONLY})
	if err == .NONE {
		_, _ = linux.write(file, transmute([]u8)string("1000"))
		_ = linux.close(file)
	}
	return true
}

// Call it once libraries are loaded, and read input only when it returns true. memoryBytes is
// what the process may map beyond what it has mapped now.
lockDown :: proc(memoryBytes: int) -> (ok: bool) {
	when NO_LOCKDOWN {
		_, _ = linux.write(2, transmute([]u8)string("HAYCHAT_TEST_PICTURE_NO_LOCKDOWN\n"))
		return true
	} else {
		mapped := mappedBytes() or_return
		// No crash dump: it would keep the picture on disk, and it cost 80 ms for each crash.
		noError(linux.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)) or_return
		// The address space counts everything: shared memory and page tables too, which
		// RLIMIT_DATA misses.
		setLimit(.AS, mapped + uint(memoryBytes)) or_return
		setLimit(.STACK, STACK_BYTES) or_return
		setLimit(.CORE, 0) or_return
		setLimit(.FSIZE, 0) or_return
		setLimit(.NOFILE, 3) or_return
		setLimit(.NPROC, 0) or_return
		return installFilter()
	}
}

@(private = "file")
noError :: proc(err: linux.Errno) -> bool {
	return err == .NONE
}

@(private = "file")
setLimit :: proc(resource: Resource, value: uint) -> bool {
	limit := [2]uint{value, value}
	return(
		int(
			intrinsics.syscall(
				linux.SYS_prlimit64,
				0,
				uintptr(resource),
				uintptr(&limit),
				0,
			),
		) ==
		0 \
	)
}

// The process's address space so far: the first number of /proc/self/statm, in pages.
@(private = "file")
mappedBytes :: proc() -> (bytes: uint, ok: bool) {
	file, openErr := linux.open("/proc/self/statm", {})
	if openErr != .NONE {
		return 0, false
	}
	defer linux.close(file)
	text: [128]u8
	length, readErr := linux.read(file, text[:])
	if readErr != .NONE || length <= 0 {
		return 0, false
	}
	pages: uint
	for digit in text[:length] {
		if digit < '0' || digit > '9' {
			break
		}
		pages = pages * 10 + uint(digit - '0')
	}
	return pages * PAGE_BYTES, pages > 0
}

FilterBuilder :: struct {
	instructions: [64]Instruction,
	length:       int,
}

@(private = "file")
add :: proc(filter: ^FilterBuilder, instructions: ..Instruction) {
	for instruction in instructions {
		filter.instructions[filter.length] = instruction
		filter.length += 1
	}
}

// Kills a program of another architecture (32-bit calls have other numbers), then loads the
// call's number for the rules that follow.
FilterBuilder_begin :: proc(filter: ^FilterBuilder) {
	add(
		filter,
		{LOAD, 0, 0, DATA_ARCHITECTURE},
		{IF_EQUAL, 1, 0, AUDIT_ARCH_X86_64},
		{RETURN, 0, 0, ANSWER_KILL},
		{LOAD, 0, 0, DATA_CALL},
	)
}

@(private = "file")
allow :: proc(filter: ^FilterBuilder, call: uintptr) {
	add(filter, {IF_EQUAL, 0, 1, u32(call)}, {RETURN, 0, 0, ANSWER_ALLOW})
}

FilterBuilder_refuse :: proc(filter: ^FilterBuilder, call: uintptr) {
	add(filter, {IF_EQUAL, 0, 1, u32(call)}, {RETURN, 0, 0, ANSWER_REFUSE})
}

// The kernel looks only at the low half of a file number, so that is all there is to check.
@(private = "file")
allowForFile :: proc(filter: ^FilterBuilder, call: uintptr, file: u32) {
	add(
		filter,
		{IF_EQUAL, 0, 4, u32(call)},
		{LOAD, 0, 0, DATA_ARGUMENT},
		{IF_EQUAL, 0, 1, file},
		{RETURN, 0, 0, ANSWER_ALLOW},
		{RETURN, 0, 0, ANSWER_REFUSE},
	)
}

// Installs the filter with this answer for every call no rule named. It counts for every thread:
// HayChat starts none, but a library might when it is loaded, and a filter for one thread alone
// would leave the others as free as before.
FilterBuilder_install :: proc(filter: ^FilterBuilder, allowOthers: bool) -> bool {
	add(filter, {RETURN, 0, 0, allowOthers ? ANSWER_ALLOW : ANSWER_REFUSE})
	program := Program{u16(filter.length), raw_data(filter.instructions[:])}
	// Without administrator rights the kernel takes a filter only after this.
	if linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != .NONE {
		return false
	}
	SECCOMP_SET_MODE_FILTER :: 1
	SECCOMP_FILTER_FLAG_TSYNC :: 1
	return(
		int(
			intrinsics.syscall(
				linux.SYS_seccomp,
				SECCOMP_SET_MODE_FILTER,
				SECCOMP_FILTER_FLAG_TSYNC,
				uintptr(&program),
			),
		) ==
		0 \
	)
}

@(private = "file")
installFilter :: proc() -> bool {
	filter: FilterBuilder
	FilterBuilder_begin(&filter)
	allowForFile(&filter, linux.SYS_read, 0)
	allowForFile(&filter, linux.SYS_write, 1)
	// Memory, but never executable: mmap(address, length, PROTECTION, FLAGS, ...) and
	// mprotect(address, length, PROTECTION).
	add(
		&filter,
		{IF_EQUAL, 0, 6, u32(linux.SYS_mmap)},
		{LOAD, 0, 0, DATA_ARGUMENT + 2 * 8},
		{IF_ANY_BIT, 3, 0, PROT_EXEC},
		{LOAD, 0, 0, DATA_ARGUMENT + 3 * 8},
		{IF_ANY_BIT, 1, 0, ~u32(MAP_ALLOWED)},
		{RETURN, 0, 0, ANSWER_ALLOW},
		{RETURN, 0, 0, ANSWER_REFUSE},
		{IF_EQUAL, 0, 4, u32(linux.SYS_mprotect)},
		{LOAD, 0, 0, DATA_ARGUMENT + 2 * 8},
		{IF_ANY_BIT, 1, 0, PROT_EXEC},
		{RETURN, 0, 0, ANSWER_ALLOW},
		{RETURN, 0, 0, ANSWER_REFUSE},
	)
	allow(&filter, linux.SYS_munmap)
	allow(&filter, linux.SYS_mremap)
	allow(&filter, linux.SYS_madvise)
	allow(&filter, linux.SYS_brk)
	allow(&filter, linux.SYS_exit)
	allow(&filter, linux.SYS_exit_group)
	allow(&filter, linux.SYS_rt_sigreturn)
	return FilterBuilder_install(&filter, allowOthers = false)
}
