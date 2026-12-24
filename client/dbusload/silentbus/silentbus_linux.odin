#+build linux
package silentbus

// Session buses that never say a word, for the tests of what must not be held by one (#368):
// client/dbusload, client/hotkey and client/screencast. A bus is a Unix socket of its own under
// /tmp, never the user's session bus.

import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "core:time"

Kind :: enum {
	// Takes every connection and never answers.
	Accepts,
	// Takes none. The kernel lets a few in, which wait.
	Listens,
	// Takes none, and there is no room for one more: connect() itself waits.
	Full,
}

Bus :: struct {
	kind:      Kind,
	address:   string,
	path:      string,
	listener:  linux.Fd,
	// The connections that take the room of a Full bus.
	fillers:   [8]linux.Fd,
	fillCount: int,
	// What an accepting bus, or makeRoom, took.
	taken:     [32]linux.Fd,
	takeCount: int,
	worker:    ^thread.Thread,
	stopping:  bool,
}

// t gets a time limit with every bus and loses the socket when it fails (cleanUpAfter).
start :: proc(t: ^testing.T, bus: ^Bus, kind: Kind) {
	@(static) counter: int
	bus.kind = kind
	index := sync.atomic_add(&counter, 1)
	bus.path = fmt.aprintf("/tmp/haychat-silent-bus-%d-%d", os.get_pid(), index)
	bus.address = fmt.aprintf("unix:path=%s", bus.path)
	cleanUpAfter(t, bus.path)
	bus.listener = openSocket()
	at := socketAddress(bus.path)
	bindError := linux.bind(bus.listener, &at)
	assert(bindError == .NONE, "the silent bus has no socket")
	listenError := linux.listen(bus.listener, kind == .Full ? 0 : 16)
	assert(listenError == .NONE, "the silent bus does not listen")
	switch kind {
	case .Accepts:
		bus.worker = thread.create_and_start_with_data(bus, acceptAll)
	case .Listens:
	case .Full:
		for {
			filler := openSocket()
			if linux.connect(filler, &at) != .NONE {
				_ = linux.close(filler)
				break
			}
			assert(bus.fillCount < len(bus.fillers), "the silent bus never fills up")
			bus.fillers[bus.fillCount] = filler
			bus.fillCount += 1
		}
	}
}

// Takes the connections that wait, so that the next one, which connect() waits for, gets in.
makeRoom :: proc(bus: ^Bus) {
	for takeOne(bus) {
	}
}

// Whether the other side has closed the connection that was taken last.
lastIsClosed :: proc(bus: ^Bus) -> bool {
	if bus.takeCount == 0 {
		return false
	}
	buffer: [256]u8
	for {
		count, err := linux.read(bus.taken[bus.takeCount - 1], buffer[:])
		if err != .NONE {
			return err != .EAGAIN
		}
		if count == 0 {
			return true
		}
	}
}

// The socket goes: connect() stops waiting, and every connection is closed.
stop :: proc(bus: ^Bus) {
	if bus.worker != nil {
		sync.atomic_store(&bus.stopping, true)
		thread.join(bus.worker)
		thread.destroy(bus.worker)
	}
	_ = linux.close(bus.listener)
	for filler in bus.fillers[:bus.fillCount] {
		_ = linux.close(filler)
	}
	for connection in bus.taken[:bus.takeCount] {
		_ = linux.close(connection)
	}
	_ = os.remove(bus.path)
	delete(bus.path)
	delete(bus.address)
	bus^ = {}
}

@(private)
openSocket :: proc() -> linux.Fd {
	socket, err := linux.socket(.UNIX, .STREAM, {.NONBLOCK, .CLOEXEC}, {})
	assert(err == .NONE, "no Unix socket")
	return socket
}

@(private)
socketAddress :: proc(path: string) -> (address: linux.Sock_Addr_Un) {
	address.sun_family = .UNIX
	assert(len(path) < len(address.sun_path), "the silent bus's path is too long")
	copy(address.sun_path[:], path)
	return
}

@(private)
takeOne :: proc(bus: ^Bus) -> bool {
	from: linux.Sock_Addr_Un
	connection, err := linux.accept(bus.listener, &from, {.NONBLOCK, .CLOEXEC})
	if err != .NONE {
		return false
	}
	assert(bus.takeCount < len(bus.taken), "too many connections for the silent bus")
	bus.taken[bus.takeCount] = connection
	bus.takeCount += 1
	return true
}

@(private)
acceptAll :: proc(data: rawptr) {
	bus := (^Bus)(data)
	for !sync.atomic_load(&bus.stopping) {
		for takeOne(bus) {
		}
		time.sleep(5 * time.Millisecond)
	}
}
