#+build linux amd64, windows amd64
package picturehost

// The decode thread: one loop over all running decoders. It lives as long as the client,
// because on Linux "ended with the client" (PR_SET_PDEATHSIG) follows the thread that started them.
// What each system does its own way is in platform_*.odin and process_*.odin.

import "../picture"
import "core:fmt"
import "core:sync"
import "core:time"

@(private)
SLOTS :: SHOW_SLOTS + PLAY_SLOTS

// Waking this much later than asked means that the client itself was stopped (Ctrl-Z) or
// starved. The decoders are not to blame for that time.
@(private = "file")
LATE :: 1 * time.Second

// A check that is not done in time gets a second chance: a computer that was starved for a moment
// should not go without pictures until the client starts again.
@(private = "file")
CHECK_STARTS_MAX :: 2

@(private)
Decoding :: struct {
	host:        ^Host,
	program:     Program,
	slots:       [SLOTS]Process,
	checkStarts: int, // of the check that is running, 0 when none is
}

@(private)
decodeThread :: proc(data: rawptr) {
	decoding := Decoding {
		host = (^Host)(data),
	}
	Program_open(&decoding.program, decoding.host)
	defer Program_close(&decoding.program)

	startCheck(&decoding)
	last := time.tick_now()
	for Decoding_takeWork(&decoding) {
		asked, hasDeadline := waitForChange(&decoding)
		now := time.tick_now()
		if hasDeadline {
			extendDeadlines(decoding.slots[:], time.tick_diff(last, now), asked)
		}
		last = now
		for &process in decoding.slots {
			if process.pid > 0 {
				stepProcess(&decoding, &process, now)
			}
		}
		free_all(context.temp_allocator)
	}
	for &process in decoding.slots {
		if process.pid > 0 {
			delete(process.pixels)
			Process_end(&process, false)
		}
	}
}

// Follows the commands and starts what there is room for. False when the client ends.
@(private = "file")
Decoding_takeWork :: proc(decoding: ^Decoding) -> bool {
	host := decoding.host
	for {
		sync.lock(&host.mutex)
		if host.stopping {
			sync.unlock(&host.mutex)
			return false
		}
		for command in host.commands {
			followCommand(decoding, command)
		}
		clear(&host.commands)
		job, found := takeJob(decoding)
		sync.unlock(&host.mutex)
		if !found {
			return true
		}
		startJob(decoding, job)
	}
}

// With the mutex held.
@(private = "file")
followCommand :: proc(decoding: ^Decoding, command: Command) {
	host := decoding.host
	for &process in decoding.slots {
		if process.pid > 0 && process.id == command.id {
			if command.kind == .Next {
				Process_next(&process, host.nextDeadline)
				return
			}
			delete(process.pixels)
			usage, _ := Process_end(&process, host.config.measure)
			pushResult(host, {id = command.id, outcome = .Cancelled, usage = usage})
			return
		}
	}
	if command.kind == .Cancel {
		for job, index in host.queue {
			if job.id == command.id {
				ordered_remove(&host.queue, index)
				pushResult(host, {id = command.id, outcome = .Cancelled})
				return
			}
		}
	}
}

// The most urgent job there is a slot for. With the mutex held.
@(private = "file")
takeJob :: proc(decoding: ^Decoding) -> (job: QueuedJob, found: bool) {
	host := decoding.host
	switch host.status {
	case .Checking, .NotChecked:
		return
	case .Ready:
		// The decoder is ours, so the ones that said otherwise lied.
		#reverse for waiting, index in host.queue {
			if waiting.waitsForVerdict {
				pushResult(host, {id = waiting.id, outcome = .Crashed, usage = waiting.usage})
				ordered_remove(&host.queue, index)
			}
		}
	case .NotOnThisSystem,
	     .DecoderMissing,
	     .OtherVersion,
	     .NotLockedDown,
	     .SystemTooOld,
	     .CheckFailed:
		for waiting in host.queue {
			pushResult(host, {id = waiting.id, outcome = .Unavailable, usage = waiting.usage})
		}
		clear(&host.queue)
		return
	}
	free := [picture.Mode]int {
		.Show  = SHOW_SLOTS,
		.Play  = PLAY_SLOTS,
		.Check = 0,
	}
	for process in decoding.slots {
		if process.pid > 0 {
			free[process.mode] -= 1
		}
	}
	best := -1
	for waiting, index in host.queue {
		if free[waiting.mode] > 0 && (best < 0 || waiting.priority > host.queue[best].priority) {
			best = index
		}
	}
	if best < 0 {
		return
	}
	job = host.queue[best]
	ordered_remove(&host.queue, best)
	return job, true
}

@(private = "file")
freeSlot :: proc(decoding: ^Decoding) -> ^Process {
	for &process in decoding.slots {
		if process.pid == 0 {
			return &process
		}
	}
	return nil // takeJob counts them
}

@(private = "file")
startCheck :: proc(decoding: ^Decoding) {
	decoding.checkStarts += 1
	err := Process_start(
		freeSlot(decoding),
		&decoding.program,
		{job = {mode = .Check}},
		decoding.host.checkDeadline,
	)
	switch err {
	case .None:
	case .Missing:
		endCheck(decoding, .DecoderMissing)
	case .NotLockedDown:
		endCheck(decoding, .NotLockedDown)
	case .SystemTooOld:
		endCheck(decoding, .SystemTooOld)
	case .Failed:
		endCheck(decoding, .CheckFailed)
	}
}

@(private = "file")
endCheck :: proc(decoding: ^Decoding, status: Status, webPVersion: u32 = 0) {
	decoding.checkStarts = 0
	setStatus(decoding.host, status, webPVersion)
}

@(private = "file")
startJob :: proc(decoding: ^Decoding, job: QueuedJob) {
	host := decoding.host
	err := Process_start(
		freeSlot(decoding),
		&decoding.program,
		job,
		host.config.deadline,
	)
	if err == .None {
		return
	}
	if err == .Missing {
		// Somebody removed it since the check.
		setStatus(host, .DecoderMissing, 0)
	}
	Decoding_push(decoding, {id = job.id, outcome = err == .Missing ? .Unavailable : .Failed})
}

@(private = "file")
Decoding_push :: proc(decoding: ^Decoding, result: Result) {
	sync.guard(&decoding.host.mutex)
	pushResult(decoding.host, result)
}

@(private = "file")
setStatus :: proc(host: ^Host, status: Status, webPVersion: u32) {
	sync.guard(&host.mutex)
	host.status = status
	host.webPVersion = webPVersion
	if host.config.wake != nil {
		host.config.wake(host.config.wakeUserdata)
	}
}

// elapsed is the time since the loop last came here, asked how long it wanted to sleep. The
// whole of a late round is given back, because nobody knows when in it the client stood still.
@(private)
extendDeadlines :: proc(processes: []Process, elapsed, asked: time.Duration) {
	if elapsed <= asked + LATE {
		return
	}
	for &process in processes {
		process.deadline = time.tick_add(process.deadline, elapsed)
	}
}

@(private = "file")
stepProcess :: proc(decoding: ^Decoding, process: ^Process, now: time.Tick) {
	host := decoding.host
	event, outcome := Process_step(process)
	// With a picture it is looked at whatever the time, before anybody sees the picture.
	hasPicture := event == .Picture || event == .Ended && outcome == .Shown
	if (event == .Waiting || hasPicture) && Process_takesTooMuch(process, now, hasPicture) {
		event, outcome = .Ended, .Crashed
	}
	if event == .Waiting && process.reading != .Nothing {
		if time.tick_diff(now, process.deadline) > 0 {
			return
		}
		event, outcome = .Ended, .TimedOut
	}
	switch event {
	case .Waiting:
	case .Picture:
		result := resultOf(process, .Shown)
		process.pixels = nil // the result's now
		Decoding_push(decoding, result)
	case .Ended:
		if process.mode == .Check {
			_, ending := Process_end(process, false)
			switch {
			case outcome == .TimedOut && decoding.checkStarts < CHECK_STARTS_MAX:
				startCheck(decoding)
			case ending.exitCode == picture.EXIT_NOT_LOCKED_DOWN:
				endCheck(decoding, .NotLockedDown)
			case:
				endCheck(decoding, .CheckFailed)
			}
			return
		}
		result := resultOf(process, outcome)
		if outcome != .Shown {
			delete(process.pixels)
		}
		result.usage, _ = Process_end(process, host.config.measure)
		Decoding_push(decoding, result)
	case .Checked:
		answer := process.checkAnswer
		Process_end(process, false)
		status := statusFromCheck(answer)
		if status == .NotLockedDown {
			fmt.eprintfln("[Error] The picture decoder is not locked down: %v", answer.escapes)
		}
		endCheck(decoding, status, u32(answer.webpVersion))
	case .OtherVersion:
		// HayChat was updated while it runs, or a picture took its decoder over and says so to turn
		// pictures off. Only the check is believed, which has seen no picture. Until it is done no
		// other picture starts, and this one has no result: an update is not the picture's fault.
		job := QueuedJob {
			id              = process.id,
			job             = {mode = process.mode},
			waitsForVerdict = true,
		}
		job.usage, _ = Process_end(process, host.config.measure)
		sync.lock(&host.mutex)
		append(&host.queue, job)
		sync.unlock(&host.mutex)
		if decoding.checkStarts == 0 {
			setStatus(host, .Checking, 0)
			startCheck(decoding)
		}
	}
}

// libwebp may be missing: then only WebP pictures are.
@(private = "file")
statusFromCheck :: proc(answer: picture.CheckAnswer) -> Status {
	switch {
	case picture.magicIsOfOtherVersion(answer.magic):
		return .OtherVersion
	case u32(answer.magic) != picture.MAGIC:
		return .CheckFailed
	case answer.escapes != {}:
		return .NotLockedDown
	case picture.Formats{.PNG, .JPEG, .GIF} - answer.decoded != {}:
		return .CheckFailed
	}
	return .Ready
}

@(private = "file")
resultOf :: proc(process: ^Process, outcome: Outcome) -> Result {
	result := Result {
		id      = process.id,
		outcome = outcome,
	}
	answer := process.answer
	#partial switch outcome {
	case .Shown, .Failed, .TooLarge, .MissingLibrary:
		result.format = picture.Format(answer.format)
	}
	if outcome == .Shown {
		result.animated = answer.animated == 1
		result.realWidth = int(answer.realWidth)
		result.realHeight = int(answer.realHeight)
		result.width = int(answer.width)
		result.height = int(answer.height)
		result.delayMS = int(process.frame.delayMS)
		result.processor = process.pictureTook
		result.pixels = process.pixels
	}
	return result
}
