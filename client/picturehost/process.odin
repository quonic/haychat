#+build linux amd64, windows amd64
package picturehost

// One decoder process and what the client and it have sent each other so far. Neither pipe
// ever blocks the client. process_*.odin has each system's own part.

import "../picture"
import "core:mem"
import "core:time"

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
	using handles: ProcessHandles, // its pid is 0 when this slot is free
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
	// Of a Play job: what it has used up to its last picture, and what that one took.
	processor:     time.Duration,
	pictureTook:   time.Duration,
	hasLessTime:   bool, // than a player is to have, for the client's own hard limit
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
	// The answer says that the decoder belongs to another HayChat.
	OtherVersion,
}

@(private)
StartError :: enum u8 {
	None,
	// There is no such program, or it is none.
	Missing,
	// Windows: a part of the lock-down is not to be had.
	NotLockedDown,
	// Windows: it is older than one of them.
	SystemTooOld,
	Failed,
}

@(private)
Transfer :: enum u8 {
	Done,
	Later,
	// The other end is closed.
	Gone,
}

// What the slot starts with, whatever the system.
@(private)
Process_begin :: proc(
	process: ^Process,
	job: QueuedJob,
	started: time.Tick,
	deadline: time.Duration,
) {
	process^ = {
		id        = job.id,
		mode      = job.mode,
		boxWidth  = job.boxWidth,
		boxHeight = job.boxHeight,
		file      = job.file,
		request   = {
			magic      = u32le(picture.MAGIC),
			boxWidth   = u16le(job.boxWidth),
			boxHeight  = u16le(job.boxHeight),
			fileLength = u32le(len(job.file)),
		},
		started   = started,
		deadline  = time.tick_add(started, deadline),
	}
	if job.mode == .Check {
		process.requestSent = size_of(process.request) // it gets none
	}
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
		count, transfer := Process_read(process, target[process.readCount:])
		switch transfer {
		case .Done:
		case .Later:
			return .Waiting, nil
		case .Gone:
			// Nothing about the picture when the client's own limit may have ended it.
			return .Ended, process.hasLessTime ? .Failed : .Crashed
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
			if !picture.Frame_isValid(process.frame) {
				return .Ended, .Crashed
			}
			process.reading = .Pixels
		case .Pixels:
			if process.mode == .Play {
				process.reading = .Nothing
				Process_stopWriting(process)
				process.file = nil // no longer ours after the first picture
				limited: bool
				process.pictureTook, limited = Process_limitProcessor(process)
				if !limited {
					return .Ended, .Failed // nothing about the picture
				}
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
		count, transfer := Process_write(process, part)
		switch transfer {
		case .Done:
		case .Later:
			return
		case .Gone:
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
