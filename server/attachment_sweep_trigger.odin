package server

// Test-only: the hourly attachment passes on request (#144). The sweeper and the tombstone file
// pass run at startup and then every ATTACHMENT_SWEEP_INTERVAL, and a live proof cannot wait an
// hour. A server built with -define:HAYCHAT_TEST_SWEEP=true runs them when it gets SIGUSR1
// (dev/attachment-proof.sh, through dev/live-proof.sh).
//
// A request only makes the timers due, those of the closed reports' retention pass (#267), the
// removal log's (#148) and the one that drops old messages between an account's computers
// (protocol 59) too, so their ticks start the passes where they always do, with the same limits,
// exceptions and answers; and a sweep that is in flight is waited for as always.
//
// Without the define none of this is compiled, and SIGUSR1 keeps its default action.

import "core:fmt"
import "core:sync"
import "core:sys/posix"

HAYCHAT_TEST_SWEEP :: #config(HAYCHAT_TEST_SWEEP, false)

// Normal builds use none of these imports.
_ :: fmt
_ :: sync
_ :: posix

when HAYCHAT_TEST_SWEEP {
	// Set by the signal handler, taken by the tick on the main thread (atomic).
	@(private = "file")
	attachmentSweepRequested: bool

	attachmentSweepTriggerRegister :: proc() {
		posix.signal(.SIGUSR1, proc "c" (_: posix.Signal) {
			sync.atomic_store(&attachmentSweepRequested, true)
		})
		// The proof also looks for this name in the binary, before it sends a signal that ends
		// a server without the handler.
		fmt.println("[Attachments] HAYCHAT_TEST_SWEEP build: SIGUSR1 runs the hourly passes")
	}

	// Whether a pass was requested since the last call.
	attachmentSweepTriggerTake :: proc() -> bool {
		if !sync.atomic_exchange(&attachmentSweepRequested, false) {
			return false
		}
		fmt.println("[Attachments] Running the hourly passes on request")
		return true
	}
}
