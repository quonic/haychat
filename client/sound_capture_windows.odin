package client

// The sound of this computer without HayChat's own, from WASAPI's process loopback (#226, package
// S-D). Not built yet: soundSystemProblem says so, and everything around it works with the test
// sources.

import "core:time"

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

// What WASAPI stamps with, now: the performance counter, which the client's own clock reads too.
soundSystemClockNS :: proc "contextless" () -> i64 {
	return time.tick_now()._nsec
}
