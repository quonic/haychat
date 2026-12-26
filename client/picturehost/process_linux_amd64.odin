package picturehost

// Starting, ending and talking to a decoder process on Linux.
//
// A process that ended keeps its ID until this file collects it, so the ID cannot belong to
// another program and ending it cannot hit a stranger. That relies on nobody else collecting it:
// nothing in the client may wait for "any child" (dev/lint.sh looks for it) or ignore SIGCHLD, and
// keepEndedChildren sees to it that the client was not started that way. (A file descriptor for the
// process would do without the rule, but posix_spawn gives one only since glibc 2.39, and opening
// one afterwards comes too late when the ID is free already.)

import "../picture"
import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

foreign import libc "system:c"

@(private = "file")
@(default_calling_convention = "c")
foreign libc {
	posix_spawn_file_actions_init :: proc(actions: rawptr) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(actions: rawptr) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(actions: rawptr, from, to: c.int) -> c.int ---
	posix_spawn_file_actions_addopen :: proc(
		actions: rawptr,
		file: c.int,
		path: cstring,
		flags: c.int,
		mode: u32,
	) -> c.int ---
	// glibc 2.34, the oldest the release runs on.
	posix_spawn_file_actions_addclosefrom_np :: proc(actions: rawptr, from: c.int) -> c.int ---
	posix_spawnattr_init :: proc(attributes: rawptr) -> c.int ---
	posix_spawnattr_destroy :: proc(attributes: rawptr) -> c.int ---
	posix_spawnattr_setflags :: proc(attributes: rawptr, flags: c.short) -> c.int ---
	posix_spawnattr_setsigmask :: proc(attributes: rawptr, mask: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setsigdefault :: proc(attributes: rawptr, set: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setpgroup :: proc(attributes: rawptr, group: posix.pid_t) -> c.int ---
}

// Larger than glibc's posix_spawn_file_actions_t (80 bytes) and posix_spawnattr_t (336).
@(private = "file")
SpawnStorage :: struct #align (16) {
	bytes: [512]u8,
}

@(private = "file")
POSIX_SPAWN_SETPGROUP :: 0x02
@(private = "file")
POSIX_SPAWN_SETSIGDEF :: 0x04
@(private = "file")
POSIX_SPAWN_SETSIGMASK :: 0x08
@(private = "file")
O_WRONLY :: 1

// This system's part of a Process.
@(private)
ProcessHandles :: struct {
	pid:           linux.Pid, // 0 when this slot is free
	input, output: linux.Fd, // our ends
}

// When SIGCHLD is ignored, the kernel collects children the moment they end. A program inherits
// that from the one that started it, so the client may have it without having asked. The other
// programs the client starts need the usual setting too: nobody could learn how they ended.
@(private = "file")
keepEndedChildren :: proc() -> posix.Errno {
	action: posix.sigaction_t
	if posix.sigaction(.SIGCHLD, nil, &action) != .OK {
		return posix.errno()
	}
	ignored := rawptr(action.sa_handler) == rawptr(posix.SIG_IGN)
	if !ignored && .NOCLDWAIT not_in action.sa_flags {
		return .NONE
	}
	if ignored {
		action.sa_handler = auto_cast posix.SIG_DFL
	}
	action.sa_flags -= {.NOCLDWAIT}
	return posix.sigaction(.SIGCHLD, &action, nil) == .OK ? .NONE : posix.errno()
}

// Leaves the slot as it was when it fails.
//
// posix_spawn and not os.process_start, which copies the client's memory tables with fork: in
// a running client that took 19 to 25 ms instead of less than one.
@(private)
Process_start :: proc(
	process: ^Process,
	program: ^Program,
	job: QueuedJob,
	deadline: time.Duration,
) -> StartError {
	#partial switch start(process, program, job, deadline) {
	case .NONE:
		return .None
	case .ENOENT, .EACCES, .ENOEXEC:
		return .Missing
	}
	return .Failed
}

@(private = "file")
start :: proc(
	process: ^Process,
	program: ^Program,
	job: QueuedJob,
	deadline: time.Duration,
) -> (
	err: posix.Errno,
) {
	keepEndedChildren() or_return
	// Without close-on-exec a program that another thread starts just now would keep the pipes
	// open.
	inputPipe, outputPipe: [2]linux.Fd
	if pipeErr := linux.pipe2(&inputPipe, {.CLOEXEC}); pipeErr != .NONE {
		return posix.Errno(pipeErr)
	}
	defer linux.close(inputPipe[0])
	if pipeErr := linux.pipe2(&outputPipe, {.CLOEXEC}); pipeErr != .NONE {
		linux.close(inputPipe[1])
		return posix.Errno(pipeErr)
	}
	defer linux.close(outputPipe[1])

	// The decoder has to know whose child it is, to notice when that one ended before it started.
	numberStorage: [32]u8
	number := fmt.bprintf(numberStorage[:len(numberStorage) - 1], "%d", int(linux.getpid()))
	arguments := [4]cstring {
		picture.PROGRAM_NAME,
		picture.MODE_ARGUMENTS[job.mode],
		cstring(raw_data(number)), // the rest of its storage is zero
		nil,
	}
	pid: posix.pid_t
	started := time.tick_now()
	actions, attributes: SpawnStorage
	defer posix_spawn_file_actions_destroy(&actions)
	defer posix_spawnattr_destroy(&attributes)
	err = prepareSpawn(&actions, &attributes, inputPipe[0], outputPipe[1])
	if err == .NONE {
		err = posix.posix_spawn(
			&pid,
			program.path,
			&actions,
			&attributes,
			raw_data(arguments[:]),
			raw_data(program.variables[:]),
		)
	}
	if err != .NONE {
		linux.close(inputPipe[1])
		linux.close(outputPipe[0])
		return err
	}
	Process_begin(process, job, started, deadline)
	process.pid = linux.Pid(pid)
	process.input = inputPipe[1]
	process.output = outputPipe[0]
	_ = linux.fcntl_setfl(process.input, .SETFL, {.NONBLOCK})
	_ = linux.fcntl_setfl(process.output, .SETFL, {.NONBLOCK})
	if job.mode == .Play {
		if _, limited := Process_limitProcessor(process); !limited {
			Process_end(process, false)
			return .EPERM
		}
	}
	return .NONE
}

// What a Play job's decoder has used since the last call. From now on it may use
// PLAY_PROCESSOR_SECONDS more. The limit is on the outside because a decoder in someone's hands
// cannot change it there: its filter refuses the call. One without the limit must not go on: the
// caller ends it when this fails.
@(private)
Process_limitProcessor :: proc(process: ^Process) -> (used: time.Duration, limited: bool) {
	// The kernel's number for the clock of a whole process (CPUCLOCK_SCHED), as glibc's
	// clock_getcpuclockid makes it.
	clock := linux.Clock_Id(~int(process.pid) << 3 | 2)
	if now, clockErr := linux.clock_gettime(clock); clockErr == .NONE {
		total := time.Duration(now.time_sec) * time.Second + time.Duration(now.time_nsec)
		used = total - process.processor
		process.processor = total
	}
	// The client may have been started with a hard limit (ulimit -t, systemd's LimitCPU), which the
	// decoder has from it and which nobody can raise.
	limit: ProcessorLimit
	err := exchangeProcessorLimit(process.pid, nil, &limit)
	if err == .NONE {
		wanted := uint(process.processor / time.Second) + 1 + PLAY_PROCESSOR_SECONDS
		limit.soft = min(wanted, limit.hard)
		process.hasLessTime = limit.soft < wanted
		err = exchangeProcessorLimit(process.pid, &limit, nil)
	}
	if err != .NONE {
		fmt.eprintln("[Error] A picture decoder's processor time could not be limited:", err)
	}
	return used, err == .NONE
}

// In whole seconds. At the soft limit a process gets SIGXCPU, which ends it.
@(private = "file")
ProcessorLimit :: struct {
	soft, hard: uint,
}

@(private = "file")
exchangeProcessorLimit :: proc(pid: linux.Pid, next, before: ^ProcessorLimit) -> posix.Errno {
	RLIMIT_CPU :: 0
	result := intrinsics.syscall(
		linux.SYS_prlimit64,
		uintptr(pid),
		RLIMIT_CPU,
		uintptr(next),
		uintptr(before),
	)
	return posix.Errno(-int(result))
}

// What the new process has instead of the client's: its three files and no other, no blocked
// signal (the decode thread blocks SIGPIPE, which would be inherited), SIGXCPU as usual (ignored,
// it would let a player go on past its limit), and a process group of its own, which keeps Ctrl-C
// and Ctrl-Z in the client's terminal away from it. Every step has to work: without the first two
// it would read and write the client's own input and output.
@(private = "file")
prepareSpawn :: proc(
	actions, attributes: ^SpawnStorage,
	input, output: linux.Fd,
) -> posix.Errno {
	noSignals, usualSignals: posix.sigset_t
	posix.sigemptyset(&noSignals)
	posix.sigemptyset(&usualSignals)
	posix.sigaddset(&usualSignals, .SIGXCPU)
	// Both are initialised first, because destroying them follows whatever happens here.
	for result in ([?]c.int {
			posix_spawn_file_actions_init(actions),
			posix_spawnattr_init(attributes),
			posix_spawn_file_actions_adddup2(actions, c.int(input), 0),
			posix_spawn_file_actions_adddup2(actions, c.int(output), 1),
			posix_spawn_file_actions_addopen(actions, 2, "/dev/null", O_WRONLY, 0),
			posix_spawn_file_actions_addclosefrom_np(actions, 3),
			posix_spawnattr_setsigmask(attributes, &noSignals),
			posix_spawnattr_setsigdefault(attributes, &usualSignals),
			posix_spawnattr_setpgroup(attributes, 0),
			posix_spawnattr_setflags(
				attributes,
				POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP,
			),
		}) {
		if result != 0 {
			return posix.Errno(result)
		}
	}
	return .NONE
}

@(private)
Ending :: struct {
	// False when it was no longer this process's child: see the top of this file.
	collected: bool,
	exitCode:  int,
	signal:    linux.Signal, // what ended it, or 0 when it ended by itself
}

// Ends the process, whatever it is doing, and collects it. Never only the latter: a process
// that waits on a full pipe does not end by itself. The pixels are the caller's to keep.
@(private)
Process_end :: proc(process: ^Process, measure: bool) -> (usage: Usage, ending: Ending) {
	collect :: proc(
		pid: linux.Pid,
		options: linux.Wait_Options,
		status: ^u32,
		resources: ^linux.RUsage,
	) -> (
		collected: linux.Pid,
		err: linux.Errno,
	) {
		for {
			collected, err = linux.wait4(pid, status, options, resources)
			if err != .EINTR {
				return
			}
		}
	}
	if measure {
		usage.duration = time.tick_since(process.started)
		usage.memoryBytes, usage.pageTableBytes = processMemory(process.pid)
	}
	// It is only killed while it is known to be our child.
	status: u32
	resources: linux.RUsage
	collected, err := collect(process.pid, {.WNOHANG}, &status, &resources)
	if err == .NONE && collected == 0 {
		linux.kill(process.pid, .SIGKILL)
		collected, err = collect(process.pid, {}, &status, &resources)
	}
	ending.collected = err == .NONE
	if !ending.collected {
		fmt.eprintln(
			"[Error] The picture decoder's process",
			process.pid,
			"was collected by something else in HayChat:",
			err,
		)
	}
	linux.close(process.input)
	linux.close(process.output)
	process^ = {}
	seconds := resources.utime.seconds + resources.stime.seconds
	microseconds := resources.utime.microseconds + resources.stime.microseconds
	usage.processor =
		time.Duration(seconds) * time.Second + time.Duration(microseconds) * time.Microsecond
	ending.signal = linux.Signal(status & 0x7f)
	ending.exitCode = int(status >> 8 & 0xff)
	return
}

// How much came, if anything did. Never waits.
@(private)
Process_read :: proc(process: ^Process, target: []u8) -> (count: int, transfer: Transfer) {
	for {
		err: linux.Errno
		count, err = linux.read(process.output, target)
		#partial switch err {
		case .EINTR:
		case .EAGAIN:
			return 0, .Later
		case .NONE:
			return count, count > 0 ? .Done : .Gone
		case:
			return 0, .Gone
		}
	}
}

@(private)
Process_write :: proc(process: ^Process, bytes: []u8) -> (count: int, transfer: Transfer) {
	for {
		err: linux.Errno
		count, err = linux.write(process.input, bytes)
		#partial switch err {
		case .EINTR:
		case .EAGAIN:
			return 0, .Later
		case .NONE:
			return count, .Done
		case:
			return 0, .Gone
		}
	}
}

// Nothing reads the file once Process_write has returned.
@(private)
Process_stopWriting :: proc(process: ^Process) {}

// The kernel holds a decoder to its limit (RLIMIT_AS counts everything).
@(private)
Process_takesTooMuch :: proc(process: ^Process, now: time.Tick, atOnce: bool) -> bool {
	return false
}

// The peak of the memory in use and the page tables, from /proc. The kernel's own numbers for
// an ended child (ru_maxrss) start with the client's memory, because posix_spawn shares it.
@(private = "file")
processMemory :: proc(pid: linux.Pid) -> (peakBytes, pageTableBytes: int) {
	pathStorage: [64]u8
	path := strings.builder_from_bytes(pathStorage[:])
	strings.write_string(&path, "/proc/")
	strings.write_int(&path, int(pid))
	strings.write_string(&path, "/status")
	name, nameErr := strings.to_cstring(&path)
	if nameErr != nil {
		return
	}
	file, openErr := linux.open(name, {.CLOEXEC})
	if openErr != .NONE {
		return
	}
	defer linux.close(file)
	storage: [8192]u8
	length, readErr := linux.read(file, storage[:])
	if readErr != .NONE {
		return
	}
	text := string(storage[:length])
	for line in strings.split_lines_iterator(&text) {
		key, _, value := strings.partition(line, ":")
		if key == "VmHWM" || key == "VmPTE" {
			kilobytes, _ := strconv.parse_int(strings.trim_suffix(strings.trim_space(value), " kB"))
			if key == "VmHWM" {
				peakBytes = kilobytes << 10
			} else {
				pageTableBytes = kilobytes << 10
			}
		}
	}
	return
}
