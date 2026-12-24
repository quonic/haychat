// Whether the desktop is set to show less movement (#142): the default of the client's own
// setting for GIFs that play. Read once, on a thread of its own, because a desktop can take a while
// to answer when it has just started:
//
// - Linux: the settings portal over D-Bus (motion_linux.odin);
// - Windows: "Animation effects" (motion_windows.odin).
//
// A desktop that does not say counts as one that shows movement. Like client/hotkey, this package
// has no HayChat types.
package motion

import "core:sync"
import "core:thread"
import "core:time"

// Runs on the reader's thread, once it has the answer, and never after stop.
AnsweredProc :: #type proc(data: rawptr)

Patience :: struct {
	// After this result no longer says that there is something to wait for. An answer still counts.
	settle: time.Duration,
	// After this the desktop is not asked any more.
	answer: time.Duration,
	// What stop waits for at most.
	stop:   time.Duration,
}
PATIENCE :: Patience {
	settle = 2 * time.Second,
	answer = 20 * time.Second,
	stop   = time.Second,
}

Reader :: struct {
	worker:       ^thread.Thread,
	answered:     AnsweredProc,
	answeredData: rawptr,
	busAddress:   string, // a dbus-daemon's address (tests); empty is the session bus
	patience:     Patience,
	started:      time.Tick,
	answering:    sync.Mutex, // held while answered runs
	// Atomic.
	stopping:     bool,
	reduced:      bool,
	done:         bool,
}

// answered may be nil. Close the reader with stop.
start :: proc(
	answered: AnsweredProc,
	data: rawptr,
	busAddress := "",
	patience := PATIENCE,
) -> ^Reader {
	reader := new(Reader)
	reader.answered = answered
	reader.answeredData = data
	reader.busAddress = busAddress
	reader.patience = patience
	reader.started = time.tick_now()
	reader.worker = thread.create_and_start_with_data(reader, run)
	return reader
}

// What the desktop has said so far. settled is false while it may still say it soon: true once it
// has answered, cannot answer, or has taken too long, after which reduced can change once more.
// Without a reader (nil) nobody asks.
result :: proc(reader: ^Reader) -> (reduced, settled: bool) {
	if reader == nil {
		return false, true
	}
	if sync.atomic_load(&reader.done) {
		return sync.atomic_load(&reader.reduced), true
	}
	return false, time.tick_since(reader.started) >= reader.patience.settle
}

// For the end of the program. Does not wait for an answer that has not come, which the thread
// notices soon. Only where a bus takes the connection and then says nothing, libdbus holds it (it
// had not come back after four minutes): it is left behind, with the reader, and ends with the
// program.
stop :: proc(reader: ^Reader) {
	if reader == nil {
		return
	}
	sync.lock(&reader.answering)
	sync.atomic_store(&reader.stopping, true)
	sync.unlock(&reader.answering)
	if reader.worker != nil {
		stopped := time.tick_now()
		for !thread.is_done(reader.worker) {
			if time.tick_since(stopped) >= reader.patience.stop {
				return
			}
			time.sleep(time.Millisecond)
		}
		thread.join(reader.worker)
		thread.destroy(reader.worker)
	}
	free(reader)
}

@(private = "file")
run :: proc(data: rawptr) {
	reader := (^Reader)(data)
	sync.atomic_store(&reader.reduced, desktopReducesMotion(reader))
	sync.atomic_store(&reader.done, true)
	sync.guard(&reader.answering)
	if reader.answered != nil && !sync.atomic_load(&reader.stopping) {
		reader.answered(reader.answeredData)
	}
}
