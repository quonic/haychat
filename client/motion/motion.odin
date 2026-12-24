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

// Runs on the reader's thread, once it has the answer.
AnsweredProc :: #type proc(data: rawptr)

Reader :: struct {
	worker:       ^thread.Thread,
	answered:     AnsweredProc,
	answeredData: rawptr,
	busAddress:   string, // a dbus-daemon's address (tests); empty is the session bus
	// Atomic.
	stopping:     bool,
	reduced:      bool,
	done:         bool,
}

// answered may be nil. Close the reader with stop.
start :: proc(answered: AnsweredProc, data: rawptr, busAddress := "") -> ^Reader {
	reader := new(Reader)
	reader.answered = answered
	reader.answeredData = data
	reader.busAddress = busAddress
	reader.worker = thread.create_and_start_with_data(reader, run)
	return reader
}

// Whether there is an answer, and the answer.
result :: proc(reader: ^Reader) -> (reduced: bool, done: bool) {
	if reader == nil || !sync.atomic_load(&reader.done) {
		return false, false
	}
	return sync.atomic_load(&reader.reduced), true
}

// Does not wait for an answer that has not come.
stop :: proc(reader: ^Reader) {
	if reader == nil {
		return
	}
	sync.atomic_store(&reader.stopping, true)
	if reader.worker != nil {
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
	if reader.answered != nil && !sync.atomic_load(&reader.stopping) {
		reader.answered(reader.answeredData)
	}
}
