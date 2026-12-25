package picturehost

// Starting, ending and talking to a decoder process on Windows. A handle keeps meaning the same
// process after it ended, so nothing here can hit a stranger.
//
// The pipes have names, because only such ones let the client start a transfer and wait for it
// together with everything else. The names are random, only their first instance counts, and the
// client opens the other end itself before anybody could guess them.

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:sys/windows"
import "core:time"

// How often the client looks at what a decoder takes that no rule limits (Process_takesTooMuch).
@(private)
WATCH_INTERVAL :: 100 * time.Millisecond
// A decoder at work has 0.3 MB of it.
@(private = "file")
SHARED_BYTES_MAX :: 8 << 20

@(private = "file")
PIPE_BYTES :: 64 << 10
// How long to wait for a process to be gone. All other pictures wait meanwhile, and one that hangs
// in the kernel would hold them up for nothing: only the figures of its end are missing then.
@(private = "file")
END_PATIENCE_MS :: 1000

@(private)
ProcessHandles :: struct {
	pid:           u32, // 0 when this slot is free
	process, job:  windows.HANDLE,
	input, output: windows.HANDLE, // our ends
	transfers:     ^Transfers,
	lastLook:      time.Tick,
}

// What Windows reads and writes on its own time, and therefore at an address that stays.
@(private = "file")
Transfers :: struct {
	reading, writing: PendingTransfer,
	arrived:          [PIPE_BYTES]u8,
	request:          [64]u8,
}

@(private = "file")
PendingTransfer :: struct {
	overlapped: windows.OVERLAPPED,
	isPending:  bool,
}

// Leaves the slot as it was when it fails.
@(private)
Process_start :: proc(
	process: ^Process,
	program: ^Program,
	job: QueuedJob,
	deadline: time.Duration,
) -> StartError {
	started := time.tick_now()
	decoderInput, decoderOutput: windows.HANDLE
	handles := ProcessHandles {
		lastLook = started,
	}
	handles.input, decoderInput = createPipe(windows.PIPE_ACCESS_OUTBOUND)
	handles.output, decoderOutput = createPipe(windows.PIPE_ACCESS_INBOUND)
	handles.transfers = new(Transfers)
	defer closeHandles(decoderInput, decoderOutput)

	failure: StartFailure
	if handles.transfers != nil && decoderInput != nil && decoderOutput != nil {
		pending := [?]^PendingTransfer{&handles.transfers.reading, &handles.transfers.writing}
		for transfer in pending {
			transfer.overlapped.hEvent = windows.CreateEventW(nil, true, false, nil)
			if transfer.overlapped.hEvent == nil {
				failure = lastFailure("CreateEvent", .Failed)
			}
		}
		if failure == {} {
			failure = startLockedDown(&handles, program, job.mode, decoderInput, decoderOutput)
		}
	} else {
		failure = lastFailure("making the pipes", .Failed)
	}
	if failure != {} {
		fmt.eprintfln(
			"[Error] The picture decoder could not be started: %s failed (%d)",
			failure.step,
			failure.code,
		)
		endProcess(handles.process)
		ProcessHandles_close(&handles)
		return failure.error
	}
	Process_begin(process, job, started, deadline)
	process.handles = handles
	return .None
}

@(private)
StartFailure :: struct {
	error: StartError,
	step:  string,
	code:  u32,
}

@(private)
lastFailure :: proc(step: string, error: StartError) -> StartFailure {
	return {error, step, windows.GetLastError()}
}

@(private)
closeHandles :: proc(handles: ..windows.HANDLE) {
	for handle in handles {
		if handle != nil {
			windows.CloseHandle(handle)
		}
	}
}

@(private = "file")
endProcess :: proc(process: windows.HANDLE) {
	if process != nil {
		// One that is about to end keeps its own exit code.
		windows.TerminateProcess(process, 1)
		windows.WaitForSingleObject(process, END_PATIENCE_MS)
	}
}

// Nothing is lent to Windows any more afterwards, also when the process is still not gone.
@(private = "file")
ProcessHandles_close :: proc(handles: ^ProcessHandles) {
	if transfers := handles.transfers; transfers != nil {
		PendingTransfer_cancel(&transfers.reading, handles.output)
		PendingTransfer_cancel(&transfers.writing, handles.input)
		closeHandles(transfers.reading.overlapped.hEvent, transfers.writing.overlapped.hEvent)
		free(transfers)
	}
	closeHandles(handles.input, handles.output, handles.process, handles.job)
	handles^ = {}
}

// Both nil when it fails. The decoder's end cannot be inherited yet: startLockedDown allows it for
// as long as it takes.
@(private = "file")
createPipe :: proc(direction: u32) -> (ours, theirs: windows.HANDLE) {
	random: [16]u8
	crypto.rand_bytes(random[:])
	digits, _ := hex.encode(random[:], context.temp_allocator)
	name := windows.utf8_to_wstring(
		strings.concatenate(
			{"\\\\.\\pipe\\haychat-picture-", string(digits)},
			context.temp_allocator,
		),
	)
	ours = windows.CreateNamedPipeW(
		name,
		direction | windows.FILE_FLAG_OVERLAPPED | windows.FILE_FLAG_FIRST_PIPE_INSTANCE,
		windows.PIPE_TYPE_BYTE | windows.PIPE_WAIT | windows.PIPE_REJECT_REMOTE_CLIENTS,
		1,
		PIPE_BYTES,
		PIPE_BYTES,
		0,
		nil,
	)
	if ours == windows.INVALID_HANDLE_VALUE {
		return nil, nil
	}
	access := u32(
		direction == windows.PIPE_ACCESS_OUTBOUND ? windows.GENERIC_READ : windows.GENERIC_WRITE,
	)
	theirs = windows.CreateFileW(name, access, 0, nil, windows.OPEN_EXISTING, 0, nil)
	if theirs == windows.INVALID_HANDLE_VALUE {
		windows.CloseHandle(ours)
		return nil, nil
	}
	return
}

@(private)
Ending :: struct {
	exitCode: int,
}

// Ends the process, whatever it is doing. The pixels are the caller's to keep.
@(private)
Process_end :: proc(process: ^Process, measure: bool) -> (usage: Usage, ending: Ending) {
	if measure {
		usage.duration = time.tick_since(process.started)
	}
	endProcess(process.process)
	exitCode: u32
	windows.GetExitCodeProcess(process.process, &exitCode)
	ending.exitCode = int(exitCode)
	if measure {
		counters := windows.PROCESS_MEMORY_COUNTERS {
			cb = size_of(windows.PROCESS_MEMORY_COUNTERS),
		}
		if K32GetProcessMemoryInfo(process.process, &counters, counters.cb) {
			usage.memoryBytes = int(counters.PeakWorkingSetSize)
			usage.pageTableBytes = int(counters.QuotaPeakPagedPoolUsage)
		}
		usage.processor, _ = processorTimeOf(process.process)
	}
	ProcessHandles_close(&process.handles)
	process^ = {}
	return
}

@(private = "file")
processorTimeOf :: proc(process: windows.HANDLE) -> (used: time.Duration, answered: bool) {
	created, exited, kernel, user: windows.FILETIME
	windows.GetProcessTimes(process, &created, &exited, &kernel, &user) or_return
	// In units of 100 ns.
	return time.Duration(transmute(i64)kernel + transmute(i64)user) * 100, true
}

// What a Play job's decoder has used since the last call. From now on it may use
// PLAY_PROCESSOR_SECONDS more, which Process_takesTooMuch holds it to: a job's own limit does not
// count the time in the kernel.
@(private)
Process_limitProcessor :: proc(process: ^Process) -> (used: time.Duration, limited: bool) {
	total := processorTimeOf(process.process) or_return
	used = total - process.processor
	process.processor = total
	return used, true
}

// How much came, if anything did. Never waits.
@(private)
Process_read :: proc(process: ^Process, target: []u8) -> (count: int, transfer: Transfer) {
	reading := &process.transfers.reading
	arrived := process.transfers.arrived[:]
	if !reading.isPending {
		length := u32(min(len(target), len(arrived)))
		PendingTransfer_begin(
			reading,
			windows.ReadFile(process.output, raw_data(arrived), length, nil, &reading.overlapped),
		)
	}
	count, transfer = PendingTransfer_finish(reading, process.output)
	if transfer == .Later &&
	   windows.WaitForSingleObject(process.process, 0) == windows.WAIT_OBJECT_0 {
		// It has ended. Its end of the pipe is closed with it, unless another program that the
		// client started at the same moment inherited it. What it wrote is there by now.
		count, transfer = PendingTransfer_finish(reading, process.output)
		if transfer == .Later {
			transfer = .Gone
		}
	}
	if transfer == .Done {
		copy(target, arrived[:count])
		if count == 0 {
			transfer = .Gone
		}
	}
	return
}

@(private)
Process_write :: proc(process: ^Process, bytes: []u8) -> (count: int, transfer: Transfer) {
	writing := &process.transfers.writing
	if !writing.isPending {
		bytes := bytes
		// The request is a part of the slot, and may move with it.
		if len(bytes) <= len(process.transfers.request) {
			bytes = process.transfers.request[:copy(process.transfers.request[:], bytes)]
		}
		PendingTransfer_begin(
			writing,
			windows.WriteFile(
				process.input,
				raw_data(bytes),
				u32(len(bytes)),
				nil,
				&writing.overlapped,
			),
		)
	}
	return PendingTransfer_finish(writing, process.input)
}

// Nothing reads the file any more once this returns.
@(private)
Process_stopWriting :: proc(process: ^Process) {
	PendingTransfer_cancel(&process.transfers.writing, process.input)
}

@(private = "file")
PendingTransfer_begin :: proc(transfer: ^PendingTransfer, begun: windows.BOOL) {
	// One that is done at once has its result in the same place.
	transfer.isPending = bool(begun) || windows.GetLastError() == windows.ERROR_IO_PENDING
}

@(private = "file")
PendingTransfer_finish :: proc(
	pending: ^PendingTransfer,
	pipe: windows.HANDLE,
) -> (
	count: int,
	transfer: Transfer,
) {
	if !pending.isPending {
		return 0, .Gone // it could not even begin
	}
	moved: u32
	if windows.GetOverlappedResult(pipe, &pending.overlapped, &moved, false) {
		pending.isPending = false
		return int(moved), .Done
	}
	ERROR_IO_INCOMPLETE :: 996
	if windows.GetLastError() == ERROR_IO_INCOMPLETE {
		return 0, .Later
	}
	pending.isPending = false
	return 0, .Gone
}

@(private = "file")
PendingTransfer_cancel :: proc(pending: ^PendingTransfer, pipe: windows.HANDLE) {
	if pending.isPending {
		windows.CancelIoEx(pipe, &pending.overlapped)
		moved: u32
		windows.GetOverlappedResult(pipe, &pending.overlapped, &moved, true)
		pending.isPending = false
	}
}

// Whether the next step can start a transfer. There is no event for that.
@(private)
Process_isIdle :: proc(process: ^Process) -> bool {
	return(
		!process.transfers.reading.isPending ||
		Process_hasToWrite(process) && !process.transfers.writing.isPending \
	)
}

// What there is to wait for: the transfers, and the process's end. At most 3 handles.
@(private)
Process_waitingFor :: proc(process: ^Process, handles: []windows.HANDLE) -> (count: int) {
	handles[0] = process.process
	count = 1
	for transfer in ([?]^PendingTransfer {
			&process.transfers.reading,
			&process.transfers.writing,
		}) {
		if transfer.isPending {
			handles[count] = transfer.overlapped.hEvent
			count += 1
		}
	}
	return
}

// What no limit of Windows' own covers, the client looks for as long as the decoder runs: every
// WATCH_INTERVAL, and at once when the decoder hands over a picture. In between it has what it
// took.
//
// One is a player's processor time, see Process_limitProcessor. The other is memory. The job limits
// the decoder's own, but not what it could take as shared memory, which counts for nobody and which
// one call can take from all other programs.
@(private)
Process_takesTooMuch :: proc(process: ^Process, now: time.Tick, atOnce: bool) -> bool {
	if !atOnce && time.tick_diff(process.lastLook, now) < WATCH_INTERVAL {
		return false
	}
	process.lastLook = now
	if process.mode == .Play {
		total, answered := processorTimeOf(process.process)
		if !answered || total - process.processor > PLAY_PROCESSOR_SECONDS * time.Second {
			return true
		}
	}
	bytes, answered := sharedMemoryOf(process.process)
	return !answered || bytes > SHARED_BYTES_MAX
}

// What Windows promised the process as shared memory, looked at or not.
@(private)
SharedMemoryCounter :: #type proc(process: windows.HANDLE) -> (bytes: u64, answered: bool)

// The number is there since Windows 10 22H2 (with the update of September 2023) and Windows 11
// 22H2. What it is before that, trySharedMemory finds out.
@(private)
sharedMemoryOf :: proc(process: windows.HANDLE) -> (bytes: u64, answered: bool) {
	counters: windows.PROCESS_MEMORY_COUNTERS_EX2
	counters.cb = size_of(counters)
	answered = bool(K32GetProcessMemoryInfo(process, &counters.counter, size_of(counters)))
	return counters.SharedCommitUsage, answered
}

@(private)
SharedMemoryCounting :: enum u8 {
	// No answer, or one that says neither.
	Unknown,
	Counted,
	// This Windows is older than the number.
	NotCounted,
}

// Whether the watch above can see anything on this Windows. An older one does not refuse the
// question (seen on 19045.2006): it fills in the numbers it knows, says that this worked, and the
// one that counts here stays 0 for ever. So it is tried, with memory that the client reserves for a
// moment, without ever looking at it.
@(private)
trySharedMemory :: proc(counter: SharedMemoryCounter) -> SharedMemoryCounting {
	RESERVED_BYTES :: 16 << 20
	// Another thread of the client may give some back at the same moment.
	TRIES :: 3
	client := windows.GetCurrentProcess()
	for _ in 0 ..< TRIES {
		before, known := counter(client)
		if !known {
			return .Unknown
		}
		section := windows.CreateFileMappingW(
			windows.INVALID_HANDLE_VALUE,
			nil,
			windows.PAGE_READWRITE,
			0,
			RESERVED_BYTES,
			nil,
		)
		if section == nil {
			continue
		}
		after, answered := counter(client)
		windows.CloseHandle(section)
		switch {
		case !answered:
			return .Unknown
		case after >= before + RESERVED_BYTES * 3 / 4:
			return .Counted
		case after == 0:
			return .NotCounted
		}
	}
	return .Unknown
}
