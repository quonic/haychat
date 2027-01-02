package client

// The sound of this computer without HayChat's own, from PipeWire (#226, package S-C). Not built
// yet: soundSystemProblem says so, and everything around it works with the test sources.

import "core:sys/linux"

// Why system sound cannot be shared here, or .None. The button asks at every draw: it must be
// quick, so what takes time is remembered.
soundSystemProblem :: proc() -> SoundProblem {
	return .NoCapture
}

// Opens the system's sound for capture, on the send thread, and may take its time there; it looks
// at capture.closing (atomic) meanwhile. From then on SoundCapture_push gets the pieces, from any
// one thread, until the source's close has returned.
soundSystemOpen :: proc(capture: ^SoundCapture) -> (source: SoundSource, problem: SoundProblem) {
	return {}, soundSystemProblem()
}

// What PipeWire stamps with, now.
soundSystemClockNS :: proc "contextless" () -> i64 {
	now, _ := linux.clock_gettime(.MONOTONIC)
	return i64(now.time_sec) * 1e9 + i64(now.time_nsec)
}
