package picturehost

// One decoder process and what the client and it have sent each other so far. Neither pipe
// ever blocks the client.
//
// Collecting the process relies on nobody else in the client doing it: nothing may wait for
// "any child" or ignore SIGCHLD (client/AGENTS.md). Until it is collected, its process ID
// cannot belong to another program, so ending it cannot hit a stranger.

import "../picture"
import "core:c"
import "core:mem"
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
POSIX_SPAWN_SETSIGMASK :: 0x08
@(private = "file")
O_WRONLY :: 1

@(private = "file")
WRITE_BYTES_MAX :: 1 << 20

@(private)
Reading :: enum u8 {
	Answer,
	Frame,
	Pixels,
	Nothing, // a Play job whose next picture nobody has asked for
}

@(private)
Process :: struct {
	id:            JobID, // 0 for the check
	mode:          picture.Mode,
	boxWidth:      int,
	boxHeight:     int,
	pid:           linux.Pid, // 0 when this slot is free
	input, output: linux.Fd, // our ends
	request:       picture.Request,
	requestSent:   int,
	file:          []u8, // what is left to write
	reading:       Reading,
	readCount:     int, // bytes of what is being read
	answer:        picture.Answer,
	checkAnswer:   picture.CheckAnswer,
	frame:         picture.Frame,
	pixels:        []u8,
	started:       time.Tick,
	deadline:      time.Tick, // while it reads something
}

@(private)
Event :: enum u8 {
	Waiting,
	// A Play job's picture is complete.
	Picture,
	// The job has its outcome, and the process can go.
	Ended,
	// The check has its answer.
	Checked,
	// The decoder belongs to another HayChat.
	OtherVersion,
}

// The variables a decoder gets: LANG, and two for libraries.
@(private)
ENVIRONMENT_MAX :: 3

@(private)
Environment :: struct {
	variables: [ENVIRONMENT_MAX + 1]cstring, // ends with a nil
	count:     int,
}

@(private)
Environment_add :: proc(environment: ^Environment, name, value: string) {
	environment.variables[environment.count] = strings.clone_to_cstring(
		strings.concatenate({name, "=", value}, context.temp_allocator),
	)
	environment.count += 1
}

@(private)
Environment_destroy :: proc(environment: ^Environment) {
	for variable in environment.variables[:environment.count] {
		delete(variable)
	}
	environment^ = {}
}

// Leaves the slot as it was when it fails.
//
// posix_spawn and not os.process_start, which copies the client's memory tables with fork: in
// a running client that took 19 to 25 ms instead of less than one.
@(private)
Process_start :: proc(
	process: ^Process,
	path: cstring,
	environment: ^Environment,
	job: QueuedJob,
	deadline: time.Duration,
) -> (
	err: posix.Errno,
) {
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

	actions, attributes: SpawnStorage
	posix_spawn_file_actions_init(&actions)
	defer posix_spawn_file_actions_destroy(&actions)
	posix_spawn_file_actions_adddup2(&actions, c.int(inputPipe[0]), 0)
	posix_spawn_file_actions_adddup2(&actions, c.int(outputPipe[1]), 1)
	posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
	posix_spawn_file_actions_addclosefrom_np(&actions, 3)
	posix_spawnattr_init(&attributes)
	defer posix_spawnattr_destroy(&attributes)
	// This thread blocks SIGPIPE, which would be inherited. A process group of its own keeps
	// Ctrl-C and Ctrl-Z in the client's terminal away from it.
	noSignals: posix.sigset_t
	posix.sigemptyset(&noSignals)
	posix_spawnattr_setsigmask(&attributes, &noSignals)
	posix_spawnattr_setpgroup(&attributes, 0)
	posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP)

	arguments := [3]cstring{picture.PROGRAM_NAME, picture.MODE_ARGUMENTS[job.mode], nil}
	pid: posix.pid_t
	started := time.tick_now()
	err = posix.posix_spawn(
		&pid,
		path,
		&actions,
		&attributes,
		raw_data(arguments[:]),
		raw_data(environment.variables[:]),
	)
	if err != .NONE {
		linux.close(inputPipe[1])
		linux.close(outputPipe[0])
		return err
	}
	process^ = {
		id        = job.id,
		mode      = job.mode,
		boxWidth  = job.boxWidth,
		boxHeight = job.boxHeight,
		file      = job.file,
		pid       = linux.Pid(pid),
		input     = inputPipe[1],
		output    = outputPipe[0],
	}
	_ = linux.fcntl_setfl(process.input, .SETFL, {.NONBLOCK})
	_ = linux.fcntl_setfl(process.output, .SETFL, {.NONBLOCK})
	process.request = {
		magic      = u32le(picture.MAGIC),
		boxWidth   = u16le(job.boxWidth),
		boxHeight  = u16le(job.boxHeight),
		fileLength = u32le(len(job.file)),
	}
	if job.mode == .Check {
		process.requestSent = size_of(process.request) // it gets none
	}
	process.started = started
	process.deadline = time.tick_add(started, deadline)
	return .NONE
}

// Ends the process, whatever it is doing, and collects it. Never only the latter: a process
// that waits on a full pipe does not end by itself. The pixels are the caller's to keep.
@(private)
Process_end :: proc(process: ^Process, measure: bool) -> (usage: Usage, exitCode: int) {
	if measure {
		usage.duration = time.tick_since(process.started)
		usage.memoryBytes, usage.pageTableBytes = processMemory(process.pid)
	}
	linux.kill(process.pid, .SIGKILL)
	status: u32
	resources: linux.RUsage
	for {
		if _, err := linux.wait4(process.pid, &status, {}, &resources); err != .EINTR {
			break
		}
	}
	linux.close(process.input)
	linux.close(process.output)
	process^ = {}
	seconds := resources.utime.seconds + resources.stime.seconds
	microseconds := resources.utime.microseconds + resources.stime.microseconds
	usage.processor =
		time.Duration(seconds) * time.Second + time.Duration(microseconds) * time.Microsecond
	if status & 0x7f == 0 {
		exitCode = int(status >> 8 & 0xff)
	}
	return
}

// Moves what can be moved in both directions. The outcome counts for .Ended only.
@(private)
Process_step :: proc(process: ^Process) -> (event: Event, outcome: Outcome) {
	writeFile(process)
	for {
		target: []u8
		switch process.reading {
		case .Answer:
			target =
				process.mode == .Check \
				? mem.ptr_to_bytes(&process.checkAnswer) \
				: mem.ptr_to_bytes(&process.answer)
		case .Frame:
			target = mem.ptr_to_bytes(&process.frame)
		case .Pixels:
			target = process.pixels
		case .Nothing:
			return .Waiting, nil
		}
		count, err := linux.read(process.output, target[process.readCount:])
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			return .Waiting, nil
		}
		if err != .NONE || count <= 0 {
			return .Ended, .Crashed
		}
		process.readCount += count
		if process.readCount < len(target) {
			continue
		}
		process.readCount = 0

		switch process.reading {
		case .Answer:
			if process.mode == .Check {
				return .Checked, nil
			}
			if picture.magicIsOfOtherVersion(process.answer.magic) {
				return .OtherVersion, nil
			}
			if !picture.Answer_isValid(process.answer, process.boxWidth, process.boxHeight) {
				return .Ended, .Crashed
			}
			switch picture.AnswerResult(process.answer.result) {
			case .Shown:
			case .Failed:
				return .Ended, .Failed
			case .TooLarge:
				return .Ended, .TooLarge
			case .NotAPicture:
				return .Ended, .NotAPicture
			case .MissingLibrary:
				return .Ended, .MissingLibrary
			}
			process.reading = process.mode == .Play ? .Frame : .Pixels
			allocatePixels(process)
		case .Frame:
			process.reading = .Pixels
		case .Pixels:
			if process.mode == .Play {
				process.reading = .Nothing
				process.file = nil // no longer ours after the first picture
				return .Picture, .Shown
			}
			return .Ended, .Shown
		case .Nothing:
		}
	}
}

// A Play job's next picture.
@(private)
Process_next :: proc(process: ^Process, deadline: time.Duration) {
	if process.reading != .Nothing {
		return
	}
	process.reading = .Frame
	process.deadline = time.tick_add(time.tick_now(), deadline)
	allocatePixels(process)
}

// The answer's size is checked, so this is never more than the box.
@(private = "file")
allocatePixels :: proc(process: ^Process) {
	process.pixels = make([]u8, int(process.answer.width) * int(process.answer.height) * 4)
}

@(private)
Process_hasToWrite :: proc(process: ^Process) -> bool {
	return process.requestSent < size_of(process.request) || len(process.file) > 0
}

@(private = "file")
writeFile :: proc(process: ^Process) {
	for Process_hasToWrite(process) {
		part := process.file[:min(len(process.file), WRITE_BYTES_MAX)]
		isRequest := process.requestSent < size_of(process.request)
		if isRequest {
			part = mem.ptr_to_bytes(&process.request)[process.requestSent:]
		}
		count, err := linux.write(process.input, part)
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			return
		}
		if err != .NONE {
			// It reads no more. It may have refused the file from its first bytes, so its
			// answer still counts.
			process.requestSent = size_of(process.request)
			process.file = nil
			return
		}
		if isRequest {
			process.requestSent += count
		} else {
			process.file = process.file[count:]
		}
	}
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
