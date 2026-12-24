#+build linux
#+private
package motion

import "../dbusload"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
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
	silent:        bool, // never answers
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
			sync.atomic_add(&bus.calls, 1)
			if bus.settings.silent {
				continue
			}
			mockAnswer(bus, call)
		}
	}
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
readFrom :: proc(t: ^testing.T, settings: MockSettings) -> (reduced: bool, calls: int, ok: bool) {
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
	)
	defer stop(reader)
	began := time.tick_now()
	for !sync.atomic_load(&woken) && time.tick_since(began) < TEST_WAIT {
		time.sleep(2 * time.Millisecond)
	}
	done: bool
	reduced, done = result(reader)
	testing.expect(t, done, "the desktop has answered")
	return reduced, sync.atomic_load(&bus.calls), done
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
		}) {
		reduced, calls, ok := readFrom(t, test.settings)
		if !ok {
			return
		}
		testing.expect_value(t, reduced, test.reduced)
		testing.expect_value(t, calls, test.calls)
	}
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
	_, done := result(reader)
	testing.expect(t, !done, "nothing was answered")
	stopped := time.tick_now()
	stop(reader)
	testing.expect(t, time.tick_since(stopped) < TEST_WAIT / 2, "it stops at once")
}

@(test)
testAReaderWithoutABus :: proc(t: ^testing.T) {
	reader := start(nil, nil, "unix:path=/nonexistent/haychat.bus")
	defer stop(reader)
	began := time.tick_now()
	reduced, done := result(reader)
	for !done && time.tick_since(began) < TEST_WAIT {
		time.sleep(2 * time.Millisecond)
		reduced, done = result(reader)
	}
	testing.expect(t, done && !reduced, "a desktop that does not say shows movement")
}
