package server

import "core:fmt"
import "core:time"

// A line about something that clients try again by themselves would be written for every try of
// every client, for as long as its cause lasts. Such a line goes out at once and then at most this
// often, with the number of those left out: the log neither fills up nor goes silent.
LOG_REPEATS_PAUSE :: time.Minute

LogRepeats :: struct {
	written: time.Tick, // when the last line was; zero for never
	leftOut: int, // since then
}

// Whether the line is to be written now, and then how many were left out before it.
LogRepeats_next :: proc(repeats: ^LogRepeats, now: time.Tick) -> (leftOut: int, write: bool) {
	if repeats.written != {} && time.tick_diff(repeats.written, now) < LOG_REPEATS_PAUSE {
		repeats.leftOut += 1
		return 0, false
	}
	leftOut = repeats.leftOut
	repeats^ = {
		written = now,
	}
	return leftOut, true
}

// Writes the line, with what LogRepeats_next said of those before it.
logAfterRepeats :: proc(leftOut: int, format: string, args: ..any) {
	line := fmt.aprintf(format, ..args)
	defer delete(line)
	if leftOut > 0 {
		fmt.eprintfln("%s (%d more like it since the last such line)", line, leftOut)
	} else {
		fmt.eprintln(line)
	}
}
