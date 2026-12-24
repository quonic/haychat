package server

import "core:fmt"
import "core:testing"
import "core:time"

@(test)
testLogRepeatsWritesOneLineAMinute :: proc(t: ^testing.T) {
	_ = t
	start := time.tick_now()
	repeats: LogRepeats
	steps := []struct {
		at:      time.Duration,
		leftOut: int,
		write:   bool,
	} {
		{0, 0, true}, // the first at once
		{0, 0, false},
		{time.Second, 0, false},
		{LOG_REPEATS_PAUSE - 1, 0, false},
		{LOG_REPEATS_PAUSE, 3, true},
		{LOG_REPEATS_PAUSE + time.Second, 0, false},
		// The pause is from the last line written, and none is lost over a longer one.
		{2 * LOG_REPEATS_PAUSE - 1, 0, false},
		{time.Hour, 2, true},
		{2 * time.Hour, 0, true},
	}
	for step in steps {
		leftOut, write := LogRepeats_next(&repeats, time.tick_add(start, step.at))
		assert(
			leftOut == step.leftOut && write == step.write,
			fmt.tprintf("expected %v, got %v %v", step, leftOut, write),
		)
	}
}
