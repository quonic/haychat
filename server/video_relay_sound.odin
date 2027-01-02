package server

import "core:math/bits"

// Which frames of a shared screen's sound the relay has seen (protocol 61, #226, S19,
// docs/plan/2027-01-02-shared-sound.md 3). Sound needs its own account, because what is right for
// pictures is wrong for it: every frame comes twice, and one that arrives after a newer one is
// still worth forwarding.

// How many frame numbers are remembered, up to the newest: 1.28 s of sound.
VIDEO_RELAY_SOUND_WINDOW :: 64

// Pure: no clock and no allocation.
VideoRelaySoundWindow :: struct {
	started: bool,
	first:   u32, // the first frame seen; those before it do not count as lost
	top:     u32, // the newest frame seen
	seen:    u64, // bit i: frame top - i was seen
}

// Whether frame has not been seen. One that is behind the window counts as seen: it was, or its
// loss is already counted.
VideoRelaySoundWindow_isNew :: proc(window: VideoRelaySoundWindow, frame: u32) -> bool {
	if !window.started || frame > window.top {
		return true
	}
	age := window.top - frame
	return age < VIDEO_RELAY_SOUND_WINDOW && (window.seen >> age) & 1 == 0
}

// Notes frame, which must be new. Returns how many frames are lost by that: those that leave the
// window and were never seen.
VideoRelaySoundWindow_add :: proc(window: ^VideoRelaySoundWindow, frame: u32) -> (lost: u64) {
	if !window.started {
		window^ = {
			started = true,
			first   = frame,
			top     = frame,
			seen    = 1,
		}
		return 0
	}
	if frame <= window.top {
		window.seen |= u64(1) << (window.top - frame)
		return 0
	}
	shift := frame - window.top
	// Bit i: frame top - i is not from before the first one, and was not seen.
	expected := (u64(1) << (min(window.top - window.first, VIDEO_RELAY_SOUND_WINDOW - 1) + 1)) - 1
	missing := expected & ~window.seen
	if shift < VIDEO_RELAY_SOUND_WINDOW {
		missing >>= VIDEO_RELAY_SOUND_WINDOW - shift // the others stay in the window
	} else {
		// Of those in between, all that are behind the new window at once.
		lost = u64(shift - VIDEO_RELAY_SOUND_WINDOW)
	}
	lost += u64(bits.count_ones(missing))
	window.seen = window.seen << shift | 1
	window.top = frame
	return lost
}
