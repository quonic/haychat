#+build linux
package dbusload

// A client of the session bus that no bus can hold (#368). libdbus waits without a limit in places
// where nothing can end it: dbus_bus_get_private and dbus_bus_register until the bus answers the
// first call (holding a lock of the whole process, which SDL's own use of the bus needs too), and
// dbus_connection_flush, with which every blocking call begins, until the bus has read everything.
// None of them is used here:
//
// - The socket is opened on a thread of its own: connect() waits when a bus accepts nobody, and so
//   does dbus-launch, which libdbus runs when there is no address. When the client gives up, that
//   thread is left behind with everything it uses and cleans up whenever it comes back. There are
//   at most LEFT_BEHIND_MAX of them (one or two more when several clients give up at once).
// - Everything after that, the first call (Hello) included, is sent and then waited for in steps of
//   DBUS_STEP. Between two of them DBusClient.cancel ends the wait.
//
// Close a client with DBusClient_close in every case, also when it did not open.

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"

DBUS_BUS_NAME :: "org.freedesktop.DBus"
DBUS_BUS_PATH :: "/org/freedesktop/DBus"
DBUS_BUS_INTERFACE :: "org.freedesktop.DBus"
// How soon a wait notices that it is not wanted any more.
DBUS_STEP :: 100 * time.Millisecond
// What DBusClient_close leaves the bus at most to read what was sent last.
DBUS_CLOSE_WAIT :: 200 * time.Millisecond
// What makes libdbus run dbus-launch.
@(private)
DBUS_LAUNCH_ADDRESS :: "autolaunch:"
@(private)
DBUS_CLOSE_STEP :: 10 * time.Millisecond
@(private)
REASON_BYTES :: 256
// How many threads may wait in connect() for a client that has given up. Then a bus that lets
// nobody in is not asked again before one of them is back.
@(private)
LEFT_BEHIND_MAX :: 4
@(private)
leftBehind: int // atomic

DBusClient :: struct {
	symbols:      DBusSymbols,
	connection:   ^DBusConnection,
	// The bus closed the connection, or is gone.
	disconnected: bool,
	// Set before the client is opened. cancel (atomic, may be nil) ends every wait from another
	// thread. slow (may be nil) is called once in each wait that has lasted slowAfter, on the
	// waiting thread; the wait goes on.
	cancel:       ^bool,
	slow:         proc(data: rawptr),
	slowData:     rawptr,
	slowAfter:    time.Duration,
	// The bus answered Hello.
	greeted:      bool,
	// What arrived while a call waited for its answer, oldest first.
	kept:         [dynamic]^DBusMessage,
}

@(private)
Wait :: struct {
	client:   ^DBusClient,
	started:  time.Tick,
	limit:    time.Duration, // 0: none
	toldSlow: bool,
}

@(private)
waitStart :: proc(client: ^DBusClient, limit: time.Duration) -> Wait {
	return {client = client, started = time.tick_now(), limit = limit}
}

@(private)
Wait_goesOn :: proc(wait: ^Wait) -> bool {
	client := wait.client
	if client.cancel != nil && sync.atomic_load(client.cancel) {
		return false
	}
	waited := time.tick_since(wait.started)
	if wait.limit > 0 && waited >= wait.limit {
		return false
	}
	if client.slow != nil && !wait.toldSlow && waited >= client.slowAfter {
		wait.toldSlow = true
		client.slow(client.slowData)
	}
	return true
}

// Loads libdbus-1 and connects to busAddress (tests), or to the session bus when it is empty.
// A limit of 0 waits until the bus answers or cancel is set. message gets the reason on failure.
DBusClient_open :: proc(
	client: ^DBusClient,
	busAddress: string,
	limit: time.Duration,
	message: []u8,
) -> (
	length: int,
	ok: bool,
) {
	if loadLength, loaded := dbusLoad(&client.symbols, message); !loaded {
		return loadLength, false
	}
	wait := waitStart(client, limit)
	reason: [REASON_BYTES]u8
	client.connection = connectWaiting(&wait, busAddress, reason[:])
	if client.connection != nil {
		hello := newBusCall(&client.symbols, "Hello")
		answer := DBusClient_ask(client, hello, &wait, reason[:])
		client.greeted = answer != nil
		DBusClient_release(client, answer)
		DBusClient_release(client, hello)
	}
	if !client.greeted {
		text := string(reason[:cstringLength(reason[:])])
		return len(bprint(message, "no session bus (%s)", text)), false
	}
	return 0, true
}

// Sends a method call and waits for its answer, which the caller owns; the call stays the
// caller's. Without an answer (an error, the limit, cancel, a closed connection) it returns nil and
// the reason goes, NUL-terminated, into errorText when that is given. An answer that comes after
// the limit is dropped with the messages nobody asked for.
DBusClient_call :: proc(
	client: ^DBusClient,
	call: ^DBusMessage,
	limit: time.Duration,
	errorText: []u8 = nil,
) -> ^DBusMessage {
	wait := waitStart(client, limit)
	return DBusClient_ask(client, call, &wait, errorText)
}

// Asks the bus for the signals that match rule.
DBusClient_addMatch :: proc(
	client: ^DBusClient,
	rule: string,
	limit: time.Duration,
	errorText: []u8 = nil,
) -> bool {
	call := newBusCall(&client.symbols, "AddMatch")
	defer DBusClient_release(client, call)
	if call != nil {
		writer := dbusWriter(&client.symbols, call)
		DBusWriter_string(&writer, rule)
		if !writer.ok {
			_ = cstringIn(errorText, "out of memory")
			return false
		}
	}
	answer := DBusClient_call(client, call, limit, errorText)
	defer DBusClient_release(client, answer)
	return answer != nil
}

// Sends a message (it stays the caller's) without waiting for anything. What the bus does not take
// at once goes out with the next read, or while the client closes.
DBusClient_send :: proc(client: ^DBusClient, message: ^DBusMessage) -> bool {
	return bool(client.symbols.connection_send(client.connection, message, nil))
}

// The next message, which the caller releases, or nil when none came within timeout.
DBusClient_next :: proc(client: ^DBusClient, timeout: time.Duration) -> ^DBusMessage {
	if message := DBusClient_queued(client); message != nil {
		return message
	}
	DBusClient_read(client, timeout)
	return DBusClient_queued(client)
}

// The next message of those that are here already, without reading the bus.
DBusClient_queued :: proc(client: ^DBusClient) -> ^DBusMessage {
	if len(client.kept) > 0 {
		return pop_front(&client.kept)
	}
	return client.symbols.connection_pop_message(client.connection)
}

DBusClient_release :: proc(client: ^DBusClient, message: ^DBusMessage) {
	if message != nil {
		client.symbols.message_unref(message)
	}
}

DBusClient_close :: proc(client: ^DBusClient) {
	dbus := &client.symbols
	if client.connection != nil {
		started := time.tick_now()
		for client.greeted &&
		    !client.disconnected &&
		    dbus.connection_has_messages_to_send(client.connection) &&
		    time.tick_since(started) < DBUS_CLOSE_WAIT {
			DBusClient_read(client, DBUS_CLOSE_STEP)
		}
		for message in client.kept {
			dbus.message_unref(message)
		}
		dbusCloseConnection(dbus, client.connection)
	}
	delete(client.kept)
	dbusUnload(dbus)
	client^ = {}
}

@(private)
DBusClient_read :: proc(client: ^DBusClient, timeout: time.Duration) {
	milliseconds := i32(max(timeout, 0) / time.Millisecond)
	if !client.symbols.connection_read_write(client.connection, milliseconds) {
		client.disconnected = true
	}
}

@(private)
DBusClient_ask :: proc(
	client: ^DBusClient,
	call: ^DBusMessage,
	wait: ^Wait,
	errorText: []u8,
) -> ^DBusMessage {
	dbus := &client.symbols
	serial: u32
	if call == nil || !dbus.connection_send(client.connection, call, &serial) {
		_ = cstringIn(errorText, "out of memory")
		return nil
	}
	for {
		for {
			message := dbus.connection_pop_message(client.connection)
			if message == nil {
				break
			}
			if dbus.message_get_reply_serial(message) != serial {
				append(&client.kept, message)
				continue
			}
			if dbus.message_get_type(message) != DBUS_MESSAGE_TYPE_ERROR {
				return message
			}
			args: DBusMessageIter
			text := "refused"
			if dbus.message_iter_init(message, &args) {
				if given, ok := dbusReadString(dbus, &args); ok {
					text = given
				}
			}
			_ = cstringIn(errorText, text)
			dbus.message_unref(message)
			return nil
		}
		if client.disconnected {
			_ = cstringIn(errorText, "the connection closed")
			return nil
		}
		if !Wait_goesOn(wait) {
			_ = cstringIn(errorText, "no answer")
			return nil
		}
		DBusClient_read(client, DBUS_STEP)
	}
}

@(private)
newBusCall :: proc(symbols: ^DBusSymbols, method: cstring) -> ^DBusMessage {
	return symbols.message_new_method_call(
		DBUS_BUS_NAME,
		DBUS_BUS_PATH,
		DBUS_BUS_INTERFACE,
		method,
	)
}

// ── Opening the socket ────────────────────────────────────────────

@(private)
Connecting :: struct {
	// Its own hold on the library, which must stay while the thread is in it.
	symbols:    DBusSymbols,
	address:    cstring,
	allocator:  runtime.Allocator,
	worker:     ^thread.Thread,
	finished:   sync.Sema,
	// Atomic. The first to set it decides: the thread has finished and the client takes what it
	// brings, or the client has gone and the thread cleans up.
	decided:    bool,
	connection: ^DBusConnection,
	reason:     [REASON_BYTES]u8,
}

@(private)
Connecting_free :: proc(connecting: ^Connecting) {
	allocator := connecting.allocator
	dbusUnload(&connecting.symbols)
	delete(connecting.address, allocator)
	free(connecting, allocator)
}

// A connection that has said nothing yet, or nil with a reason.
@(private)
connectWaiting :: proc(wait: ^Wait, busAddress: string, reason: []u8) -> ^DBusConnection {
	if sync.atomic_load(&leftBehind) >= LEFT_BEHIND_MAX {
		_ = cstringIn(reason, "it has not let HayChat in for a while")
		return nil
	}
	connecting := new(Connecting)
	connecting.allocator = context.allocator
	if len(busAddress) > 0 {
		connecting.address = strings.clone_to_cstring(busAddress)
	} else {
		connecting.address = sessionBusAddress()
	}
	if _, loaded := dbusLoad(&connecting.symbols, reason); !loaded {
		Connecting_free(connecting)
		return nil
	}
	// No context of ours: it may outlive this thread's.
	connecting.worker = thread.create_and_start_with_data(connecting, connectRun)
	if connecting.worker == nil {
		_ = cstringIn(reason, "no thread")
		Connecting_free(connecting)
		return nil
	}
	for !sync.sema_wait_with_timeout(&connecting.finished, DBUS_STEP) {
		if Wait_goesOn(wait) {
			continue
		}
		// Counted before the thread can know that it is alone, and take itself off again.
		sync.atomic_add(&leftBehind, 1)
		if !sync.atomic_exchange(&connecting.decided, true) {
			_ = cstringIn(reason, "no answer")
			return nil
		}
		sync.atomic_sub(&leftBehind, 1)
		break
	}
	thread.join(connecting.worker)
	thread.destroy(connecting.worker)
	connection := connecting.connection
	copy(reason, connecting.reason[:])
	Connecting_free(connecting)
	return connection
}

@(private)
connectRun :: proc(data: rawptr) {
	connecting := (^Connecting)(data)
	dbus := &connecting.symbols
	error: DBusError
	dbus.error_init(&error)
	connecting.connection = dbus.connection_open_private(connecting.address, &error)
	if connecting.connection == nil {
		_ = cstringIn(connecting.reason[:], string(error.message))
	}
	dbus.error_free(&error)
	if !sync.atomic_exchange(&connecting.decided, true) {
		sync.sema_post(&connecting.finished)
		return
	}
	_ = sync.atomic_or(&connecting.worker.flags, {.Self_Cleanup})
	dbusCloseConnection(dbus, connecting.connection)
	Connecting_free(connecting)
	sync.atomic_sub(&leftBehind, 1)
}

// The session bus's address, found the way libdbus does it (init_session_address), which has no
// call that only says it: the environment, the user's own socket in XDG_RUNTIME_DIR, dbus-launch.
@(private)
sessionBusAddress :: proc() -> cstring {
	address, _ := os.lookup_env("DBUS_SESSION_BUS_ADDRESS", context.allocator)
	defer delete(address)
	if len(address) > 0 {
		return strings.clone_to_cstring(address)
	}
	directory, _ := os.lookup_env("XDG_RUNTIME_DIR", context.allocator)
	defer delete(directory)
	if len(directory) == 0 {
		return strings.clone_to_cstring(DBUS_LAUNCH_ADDRESS)
	}
	return userBusAddress(directory)
}

@(private)
userBusAddress :: proc(runtimeDirectory: string) -> cstring {
	path := strings.concatenate({runtimeDirectory, "/bus"})
	defer delete(path)
	pathC := strings.clone_to_cstring(path)
	defer delete(pathC)
	stat: linux.Stat
	if linux.lstat(pathC, &stat) != .NONE ||
	   stat.uid != linux.getuid() ||
	   !linux.S_ISSOCK(stat.mode) {
		return strings.clone_to_cstring(DBUS_LAUNCH_ADDRESS)
	}
	digits := "0123456789abcdef"
	address := strings.builder_make()
	defer strings.builder_destroy(&address)
	strings.write_string(&address, "unix:path=")
	for index in 0 ..< len(path) {
		// What an address may hold as it is; everything else is written as %xx.
		switch letter := path[index]; letter {
		case '-', '0' ..= '9', 'A' ..= 'Z', 'a' ..= 'z', '_', '/', '.', '\\', '*':
			strings.write_byte(&address, letter)
		case:
			strings.write_byte(&address, '%')
			strings.write_byte(&address, digits[letter >> 4])
			strings.write_byte(&address, digits[letter & 15])
		}
	}
	return strings.clone_to_cstring(strings.to_string(address))
}
