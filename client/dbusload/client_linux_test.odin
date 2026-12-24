#+build linux
package dbusload

// The client of the session bus against buses that never answer (silentbus), and the address of
// the session bus. No test connects to the real one. What a bus that does answer says is tested by
// client/hotkey and client/screencast on private dbus-daemons. Without libdbus-1 the tests are
// skipped with a warning, unless HAYCHAT_REQUIRE_HOTKEY_TESTS=1 (check.sh sets it).

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "silentbus"

// Far more than any wait should take, also on a busy computer, and far less than libdbus's own.
@(private = "file")
TEST_WAIT :: 3 * time.Second

@(private = "file")
libraryIsThere :: proc(t: ^testing.T) -> bool {
	symbols: DBusSymbols
	message: [256]u8
	length, loaded := dbusLoad(&symbols, message[:])
	dbusUnload(&symbols)
	if loaded {
		return true
	}
	if os.get_env("HAYCHAT_REQUIRE_HOTKEY_TESTS", context.temp_allocator) == "1" {
		testing.fail_now(t, string(message[:length]))
	}
	log.warnf("skipped: %s", string(message[:length]))
	return false
}

@(private = "file")
setFlag :: proc(data: rawptr) {
	sync.atomic_store((^bool)(data), true)
}

@(private = "file")
allocationCount :: proc(tracker: ^mem.Tracking_Allocator) -> int {
	sync.mutex_lock(&tracker.mutex)
	defer sync.mutex_unlock(&tracker.mutex)
	return len(tracker.allocation_map)
}

// Until the thread that a client left behind has freed everything, itself included.
@(private = "file")
waitUntilFreed :: proc(tracker: ^mem.Tracking_Allocator) -> bool {
	started := time.tick_now()
	for allocationCount(tracker) > 0 {
		if time.tick_since(started) >= TEST_WAIT {
			return false
		}
		time.sleep(2 * time.Millisecond)
	}
	return true
}

@(test)
testClientIsNotHeldByASilentBus :: proc(t: ^testing.T) {
	if !libraryIsThere(t) {
		return
	}
	for kind in silentbus.Kind {
		for cancelled in ([2]bool{false, true}) {
			// A thread that connect() holds is left behind, so nothing here is the test's own.
			tracker: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracker, context.allocator)
			defer mem.tracking_allocator_destroy(&tracker)
			bus: silentbus.Bus
			silentbus.start(&bus, kind)

			what := fmt.tprintf("%v, %s", kind, cancelled ? "cancel" : "limit")
			cancel := false
			toldSlow := false
			client := DBusClient {
				cancel    = &cancel,
				slow      = setFlag,
				slowData  = cancelled ? &cancel : &toldSlow,
				slowAfter = 50 * time.Millisecond,
			}
			message: [256]u8
			started := time.tick_now()
			length, opened: = 0, false
			{
				context.allocator = mem.tracking_allocator(&tracker)
				limit := cancelled ? 0 : 300 * time.Millisecond
				length, opened = DBusClient_open(&client, bus.address, limit, message[:])
				DBusClient_close(&client)
			}
			took := time.tick_since(started)
			assert(!opened, fmt.tprintf("%s: a silent bus is no bus", what))
			assert(took < TEST_WAIT, fmt.tprintf("%s: took %v", what, took))
			if !cancelled {
				assert(took >= 300 * time.Millisecond, fmt.tprintf("%s: only %v", what, took))
				assert(toldSlow, fmt.tprintf("%s: a slow bus is told", what))
			}
			text := string(message[:length])
			assert(text == "no session bus (no answer)", fmt.tprintf("%s: %q", what, text))
			if kind == .Full {
				assert(allocationCount(&tracker) > 0, "the thread in connect() is left behind")
			} else {
				assert(allocationCount(&tracker) == 0, fmt.tprintf("%s: nothing is left", what))
			}
			silentbus.stop(&bus)
			assert(waitUntilFreed(&tracker), fmt.tprintf("%s: the thread cleans up", what))
			assert(len(tracker.bad_free_array) == 0, fmt.tprintf("%s: a bad free", what))
		}
	}
}

@(test)
testClientLeftBehindClosesALateConnection :: proc(t: ^testing.T) {
	if !libraryIsThere(t) {
		return
	}
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	bus: silentbus.Bus
	silentbus.start(&bus, .Full)
	defer silentbus.stop(&bus)
	client: DBusClient
	message: [256]u8
	{
		context.allocator = mem.tracking_allocator(&tracker)
		_, opened := DBusClient_open(&client, bus.address, 50 * time.Millisecond, message[:])
		assert(!opened, "there is no room at the bus")
		DBusClient_close(&client)
	}
	assert(allocationCount(&tracker) > 0, "the thread in connect() is left behind")
	silentbus.makeRoom(&bus)
	assert(waitUntilFreed(&tracker), "the thread comes back and cleans up")
	silentbus.makeRoom(&bus)
	assert(silentbus.lastIsClosed(&bus), "and closes the connection that nobody wants any more")
}

@(test)
testClientTakesALateConnection :: proc(t: ^testing.T) {
	if !libraryIsThere(t) {
		return
	}
	bus: silentbus.Bus
	silentbus.start(&bus, .Full)
	defer silentbus.stop(&bus)
	client := DBusClient {
		slow = proc(data: rawptr) {
			silentbus.makeRoom((^silentbus.Bus)(data))
		},
		slowData = &bus,
		slowAfter = 150 * time.Millisecond,
	}
	defer DBusClient_close(&client)
	message, reason: [256]u8
	_, loaded := dbusLoad(&client.symbols, message[:])
	assert(loaded, "libdbus was there a moment ago")
	wait := waitStart(&client, 0)
	client.connection = connectWaiting(&wait, bus.address, reason[:])
	assert(client.connection != nil, fmt.tprintf("the late connection is taken: %s", reason[:]))
	assert(wait.toldSlow, "it was late")
}

@(test)
testClientClosesWhenTheBusReadsNothing :: proc(t: ^testing.T) {
	if !libraryIsThere(t) {
		return
	}
	bus: silentbus.Bus
	silentbus.start(&bus, .Accepts)
	defer silentbus.stop(&bus)
	client: DBusClient
	message, reason: [256]u8
	_, loaded := dbusLoad(&client.symbols, message[:])
	assert(loaded, "libdbus was there a moment ago")
	wait := waitStart(&client, 0)
	client.connection = connectWaiting(&wait, bus.address, reason[:])
	assert(client.connection != nil, "the bus takes the connection")
	// As if it had been a good bus until now. A message cannot go out before the bus lets us in.
	client.greeted = true
	call := newBusCall(&client.symbols, "GetId")
	assert(DBusClient_send(&client, call), "a message is taken without waiting")
	DBusClient_release(&client, call)
	started := time.tick_now()
	DBusClient_close(&client)
	took := time.tick_since(started)
	assert(took >= DBUS_CLOSE_WAIT, fmt.tprintf("the bus gets time to read, not %v", took))
	assert(took < TEST_WAIT, fmt.tprintf("closing took %v", took))
}

@(test)
testSessionBusAddressIsFoundLikeLibdbusDoes :: proc(t: ^testing.T) {
	NAMES :: [?]string{"DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR"}
	before: [len(NAMES)]string
	for name, index in NAMES {
		before[index] = os.get_env(name, context.temp_allocator)
	}
	defer for name, index in NAMES {
		_ = os.set_env(name, before[index])
	}
	expect :: proc(want, why: string) {
		address := sessionBusAddress()
		defer delete(address)
		assert(string(address) == want, fmt.tprintf("%s: want %q, got %q", why, want, address))
	}
	directory := fmt.tprintf("/tmp/haychat runtime %%é %d", os.get_pid())
	assert(os.make_directory(directory) == nil, "no directory for the test")
	defer _ = os.remove(directory)
	socketPath := fmt.tprintf("%s/bus", directory)

	_ = os.set_env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/one;unix:path=/two")
	_ = os.set_env("XDG_RUNTIME_DIR", directory)
	expect("unix:path=/one;unix:path=/two", "the environment says it")
	_ = os.set_env("DBUS_SESSION_BUS_ADDRESS", "")
	expect("autolaunch:", "no socket in the runtime directory")
	assert(os.write_entire_file(socketPath, "") == nil, "no file for the test")
	expect("autolaunch:", "a file is no socket")
	assert(os.remove(socketPath) == nil, "the file stays")

	bus: silentbus.Bus
	silentbus.start(&bus, .Listens)
	defer silentbus.stop(&bus)
	assert(os.rename(bus.path, socketPath) == nil, "the socket cannot be moved")
	defer _ = os.remove(socketPath)
	address := fmt.tprintf("unix:path=/tmp/haychat%%20runtime%%20%%25%%c3%%a9%%20%d/bus", os.get_pid())
	expect(address, "the user's own socket")
	if libraryIsThere(t) {
		// libdbus reads it as it is meant.
		client: DBusClient
		defer DBusClient_close(&client)
		message: [256]u8
		_, _ = dbusLoad(&client.symbols, message[:])
		error: DBusError
		client.symbols.error_init(&error)
		defer client.symbols.error_free(&error)
		addressC := strings.clone_to_cstring(address, context.temp_allocator)
		client.connection = client.symbols.connection_open_private(addressC, &error)
		assert(client.connection != nil, fmt.tprintf("libdbus cannot read it: %s", error.message))
	}
	_ = os.set_env("XDG_RUNTIME_DIR", "")
	expect("autolaunch:", "no runtime directory")
}
