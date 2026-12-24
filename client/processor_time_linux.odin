package client

import "core:sys/linux"
import "core:time"

// What all of the client's threads have used of the processor since it started, 0 when that is
// not known.
processorTime :: proc() -> time.Duration {
	spec, errno := linux.clock_gettime(.PROCESS_CPUTIME_ID)
	if errno != .NONE {
		return 0
	}
	return time.Duration(spec.time_sec) * time.Second + time.Duration(spec.time_nsec)
}
