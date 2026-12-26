#+build linux
#+private
package motion

import _ "../testhost"
import "../dbusload"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "core:time"

// The settings portal's client against a mock portal on a private dbus-daemon. Skipped without
// dbus-daemon and libdbus-1, unless HAYCHAT_REQUIRE_HOTKEY_TESTS=1 (as in check.sh).

@(private = "file")
TEST_WAIT :: 5 * time.Second

@(private = "file")
MockSettings :: struct {
	reducedMotion: Maybe(u32),
	animations:    Maybe(bool),
	noPortal:      bool, // nobody has its name
	// Atomic: keeps a call until this is false. It keeps one.
	silent:        bool,
	// Answers the first call only when the second one comes, and before that.
	late:          bool,
}

@(private = "file")
MockBus :: struct {
	settings:   MockSettings,
	daemon:     os.Process,
	socket:     string,
	address:    string,
	dbus:       dbusload.DBusSymbols,
	connection: ^dbusload.DBusConnection,
	worker:     ^thread.Thread,
	stopping:   bool,
	calls:      int,
	held:       ^dbusload.DBusMessage,
}

@(private = "file")
mockConnect :: proc(bus: ^MockBus) -> bool {
	dbus := &bus.dbus
	address := strings.clone_to_cstring(bus.address, context.temp_allocator)
	began := time.tick_now()
	for time.tick_since(began) < TEST_WAIT {
		error: dbusload.DBusError
		dbus.error_init(&error)
		defer dbus.error_free(&error)
		connection := dbus.connection_open_private(address, &error)
		if connection != nil {
			if dbus.bus_register(connection, &error) {
				bus.connection = connection
				dbus.connection_set_exit_on_disconnect(connection, false)
				if bus.settings.noPortal {
					return true
				}
				flag := u32(dbusload.DBUS_NAME_FLAG_DO_NOT_QUEUE)
				_ = dbus.bus_request_name(connection, PORTAL_NAME, flag, &error)
				return !dbus.error_is_set(&error)
			}
			dbus.connection_close(connection)
			dbus.connection_unref(connection)
		}
		time.sleep(20 * time.Millisecond)
	}
	return false
}

@(private = "file")
mockStart :: proc(t: ^testing.T, bus: ^MockBus) -> bool {
	message: [256]u8
	_, loaded := dbusload.dbusLoad(&bus.dbus, message[:])
	if !loaded || !os.exists("/usr/bin/dbus-daemon") {
		if os.get_env("HAYCHAT_REQUIRE_HOTKEY_TESTS", context.temp_allocator) == "1" {
			testing.fail_now(t, "dbus-daemon with libdbus-1 is required")
		}
		log.warn("skipped: dbus-daemon with libdbus-1 is not available")
		return false
	}
	@(static) counter: int
	index := sync.atomic_add(&counter, 1)
	bus.socket = fmt.aprintf("/tmp/haychat-motion-test-%d-%d.bus", os.get_pid(), index)
	bus.address = fmt.aprintf("unix:path=%s", bus.socket)
	argument := fmt.tprintf("--address=%s", bus.address)
	started: os.Error
	bus.daemon, started = os.process_start(
		{command = {"/usr/bin/dbus-daemon", "--session", "--nofork", argument}},
	)
	testing.expect_value(t, started, nil)
	if !testing.expect(t, mockConnect(bus), "no connection to the private dbus-daemon") {
		return false
	}
	bus.worker = thread.create_and_start_with_data(bus, mockRun)
	return true
}

@(private = "file")
mockStop :: proc(bus: ^MockBus) {
	if bus.worker != nil {
		sync.atomic_store(&bus.stopping, true)
		thread.join(bus.worker)
		thread.destroy(bus.worker)
	}
	if bus.held != nil {
		bus.dbus.message_unref(bus.held)
	}
	if bus.connection != nil {
		bus.dbus.connection_close(bus.connection)
		bus.dbus.connection_unref(bus.connection)
	}
	dbusload.dbusUnload(&bus.dbus)
	if bus.daemon != {} {
		_ = os.process_kill(bus.daemon)
		_, _ = os.process_wait(bus.daemon)
	}
	if len(bus.socket) > 0 {
		_ = os.remove(bus.socket)
	}
	delete(bus.socket)
	delete(bus.address)
}

@(private = "file")
mockRun :: proc(data: rawptr) {
	bus := (^MockBus)(data)
	dbus := &bus.dbus
	for !sync.atomic_load(&bus.stopping) {
		_ = dbus.connection_read_write(bus.connection, 20)
		if bus.held != nil && !bus.settings.late && !sync.atomic_load(&bus.settings.silent) {
			mockAnswerHeld(bus)
		}
		for {
			call := dbus.connection_pop_message(bus.connection)
			if call == nil {
				break
			}
			defer dbus.message_unref(call)
			if !dbusload.dbusMessageIs(
				dbus,
				call,
				dbusload.DBUS_MESSAGE_TYPE_METHOD_CALL,
				PORTAL_SETTINGS,
				"Read",
			) {
				continue
			}
			before := sync.atomic_add(&bus.calls, 1)
			if sync.atomic_load(&bus.settings.silent) || bus.settings.late && before == 0 {
				if bus.held == nil {
					bus.held = dbus.message_ref(call)
				}
				continue
			}
			if bus.held != nil {
				mockAnswerHeld(bus)
			}
			mockAnswer(bus, call)
		}
	}
}

@(private = "file")
mockAnswerHeld :: proc(bus: ^MockBus) {
	mockAnswer(bus, bus.held)
	bus.dbus.message_unref(bus.held)
	bus.held = nil
}

@(private = "file")
mockAnswer :: proc(bus: ^MockBus, call: ^dbusload.DBusMessage) {
	dbus := &bus.dbus
	iter: dbusload.DBusMessageIter
	_ = dbus.message_iter_init(call, &iter)
	namespace, _ := dbusload.dbusReadString(dbus, &iter)
	_ = dbus.message_iter_next(&iter)
	key, _ := dbusload.dbusReadString(dbus, &iter)

	number, isNumber := bus.settings.reducedMotion.?
	isNumber &&= namespace == APPEARANCE && key == APPEARANCE_KEY
	yes, isBool := bus.settings.animations.?
	isBool &&= namespace == GNOME_INTERFACE && key == GNOME_INTERFACE_KEY
	reply: ^dbusload.DBusMessage
	if isNumber || isBool {
		reply = dbus.message_new_method_return(call)
		writer := dbusload.dbusWriter(dbus, reply)
		dbusload.DBusWriter_open(&writer, .Variant, "v")
		dbusload.DBusWriter_open(&writer, .Variant, isNumber ? "u" : "b")
		if isNumber {
			dbusload.DBusWriter_u32(&writer, number)
		} else {
			dbusload.DBusWriter_bool(&writer, yes)
		}
		dbusload.DBusWriter_close(&writer)
		dbusload.DBusWriter_close(&writer)
	} else {
		name: cstring = "org.freedesktop.portal.Error.NotFound"
		reply = dbus.message_new_error(call, name, "Requested setting not found")
	}
	_ = dbus.connection_send(bus.connection, reply, nil)
	dbus.connection_flush(bus.connection)
	dbus.message_unref(reply)
}

// What a reader makes of a desktop with these settings, and how often it asked.
@(private = "file")
readFrom :: proc(
	t: ^testing.T,
	settings: MockSettings,
	patience := PATIENCE,
) -> (
	reduced: bool,
	calls: int,
	ok: bool,
) {
	bus := MockBus {
		settings = settings,
	}
	defer mockStop(&bus)
	if !mockStart(t, &bus) {
		return
	}
	woken: bool
	reader := start(
		proc(data: rawptr) {
			sync.atomic_store((^bool)(data), true)
		},
		&woken,
		bus.address,
		patience,
	)
	defer stop(reader)
	began := time.tick_now()
	for !sync.atomic_load(&woken) && time.tick_since(began) < TEST_WAIT {
		time.sleep(2 * time.Millisecond)
	}
	ok = sync.atomic_load(&woken)
	testing.expect(t, ok, "the desktop has answered")
	reduced, _ = result(reader)
	return reduced, sync.atomic_load(&bus.calls), ok
}

@(test)
testReadsTheDesktopsReducedMotion :: proc(t: ^testing.T) {
	Case :: struct {
		settings: MockSettings,
		reduced:  bool,
		calls:    int,
	}
	for test in ([]Case {
			{{reducedMotion = 1}, true, 1},
			{{reducedMotion = 0}, false, 1},
			// GNOME's own is not asked where the common one is there.
			{{reducedMotion = 0, animations = false}, false, 1},
			{{animations = false}, true, 2},
			{{animations = true}, false, 2},
			{{}, false, 2},
			// Known at once: the bus says that nobody is there.
			{{noPortal = true}, false, 0},
		}) {
		reduced, calls, ok := readFrom(t, test.settings)
		if !ok {
			return
		}
		testing.expect_value(t, reduced, test.reduced)
		testing.expect_value(t, calls, test.calls)
	}
}

// The answer to the first question comes after the reader has given up on it, and asked the second.
@(test)
testALateAnswerIsNotTheNextOne :: proc(t: ^testing.T) {
	patience := PATIENCE
	patience.answer = 300 * time.Millisecond
	settings := MockSettings {
		reducedMotion = 0,
		animations    = true,
		late          = true,
	}
	reduced, calls, ok := readFrom(t, settings, patience)
	if ok {
		testing.expect_value(t, calls, 2)
		testing.expect(t, !reduced, "expected the second answer")
	}
}

// A desktop that takes long counts as one that says nothing, until it answers after all.
@(test)
testADesktopThatTakesLong :: proc(t: ^testing.T) {
	bus := MockBus {
		settings = {reducedMotion = 1, silent = true},
	}
	defer mockStop(&bus)
	if !mockStart(t, &bus) {
		return
	}
	patience := PATIENCE
	patience.settle = 300 * time.Millisecond
	began := time.tick_now()
	reader := start(nil, nil, bus.address, patience)
	defer stop(reader)
	wait :: proc(reader: ^Reader, wanted: [2]bool) -> bool {
		for began := time.tick_now(); time.tick_since(began) < TEST_WAIT; {
			reduced, settled := result(reader)
			if wanted == {reduced, settled} {
				return true
			}
			time.sleep(time.Millisecond)
		}
		return false
	}
	testing.expect(t, wait(reader, {false, true}), "expected it settled without an answer")
	testing.expect(t, time.tick_since(began) >= patience.settle, "expected it to wait first")
	sync.atomic_store(&bus.settings.silent, false)
	testing.expect(t, wait(reader, {true, true}), "expected the late answer")
}

// Something listens there and never says a word, and libdbus waits for it. The program does not.
@(test)
testAReaderLeavesAStuckBusBehind :: proc(t: ^testing.T) {
	path := fmt.tprintf("/tmp/haychat-motion-test-%d-stuck.bus", os.get_pid())
	address := linux.Sock_Addr_Un {
		sun_family = .UNIX,
	}
	copy(address.sun_path[:], path)
	listener, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, {})
	testing.expect_value(t, err, linux.Errno.NONE)
	defer linux.close(listener)
	testing.expect_value(t, linux.bind(listener, &address), linux.Errno.NONE)
	defer os.remove(path)
	testing.expect_value(t, linux.listen(listener, 1), linux.Errno.NONE)

	patience := PATIENCE
	patience.stop = 100 * time.Millisecond
	reader: ^Reader
	{
		// They outlive the test.
		context.allocator = runtime.heap_allocator()
		reader = start(nil, nil, fmt.aprintf("unix:path=%s", path), patience)
	}
	waiting := [1]linux.Poll_Fd{{fd = listener, events = {.IN}}}
	count, _ := linux.poll(waiting[:], i32(time.duration_milliseconds(TEST_WAIT)))
	testing.expect_value(t, count, 1)
	stopped := time.tick_now()
	stop(reader)
	testing.expect(t, time.tick_since(stopped) < TEST_WAIT / 2, "it stops without the bus")
}

// Closing the client does not wait for a desktop that does not answer.
@(test)
testAReaderStopsWithoutAnAnswer :: proc(t: ^testing.T) {
	bus := MockBus {
		settings = {silent = true},
	}
	defer mockStop(&bus)
	if !mockStart(t, &bus) {
		return
	}
	reader := start(nil, nil, bus.address)
	began := time.tick_now()
	for sync.atomic_load(&bus.calls) == 0 && time.tick_since(began) < TEST_WAIT {
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, !sync.atomic_load(&reader.done), "nothing was answered")
	stopped := time.tick_now()
	stop(reader)
	testing.expect(t, time.tick_since(stopped) < TEST_WAIT / 2, "it stops at once")
}

@(test)
testAReaderWithoutABus :: proc(t: ^testing.T) {
	reader := start(nil, nil, "unix:path=/nonexistent/haychat.bus")
	defer stop(reader)
	for began := time.tick_now(); time.tick_since(began) < TEST_WAIT; {
		if sync.atomic_load(&reader.done) {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&reader.done), "expected it to give up at once")
	reduced, settled := result(reader)
	testing.expect(t, settled && !reduced, "a desktop that does not say shows movement")
	reduced, settled = result(nil)
	testing.expect(t, settled && !reduced, "nobody asks without a reader")
}
