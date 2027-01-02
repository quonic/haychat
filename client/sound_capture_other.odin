#+build !linux
#+build !windows
package client

// No capture of this computer's sound here (#226).

import "core:time"

soundSystemProblem :: proc() -> SoundProblem {
	return .NoCapture
}

soundSystemOpen :: proc(capture: ^SoundCapture) -> (source: SoundSource, problem: SoundProblem) {
	return {}, soundSystemProblem()
}

soundSystemClockNS :: proc "contextless" () -> i64 {
	return time.tick_now()._nsec
}
