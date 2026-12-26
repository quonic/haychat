#+build linux
package hotkey

// The Linux backends against real servers: the X11 poller on an Xvfb display, with XTest
// pressing the key, and the portal client against a mock GlobalShortcuts portal served on a
// private dbus-daemon, which some tests freeze, and against buses that never answer
// (client/dbusload/silentbus). Without Xvfb, libXtst or dbus-daemon the tests are skipped with a
// warning, unless HAYCHAT_REQUIRE_HOTKEY_TESTS=1 (check.sh sets it) makes that a failure.

import _ "../testhost"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "core:time"
import SDL "vendor:sdl3"
import "../dbusload/silentbus"

HOTKEY_TEST_REQUIRE_ENV :: "HAYCHAT_REQUIRE_HOTKEY_TESTS"
HOTKEY_TEST_WAIT :: 3 * time.Second

@(private = "file")
hotkeyTestPrerequisite :: proc(t: ^testing.T, available: bool, what: string) -> bool {
	if available {
		return true
	}
	if os.get_env(HOTKEY_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("%s is required (%s=1)", what, HOTKEY_TEST_REQUIRE_ENV))
	}
	log.warnf(
		"skipped: %s is not available (set %s=1 to require it)",
		what,
		HOTKEY_TEST_REQUIRE_ENV,
	)
	return false
}

// Polls condition every 5 ms until it holds or HOTKEY_TEST_WAIT passes.
@(private = "file")
waitUntil :: proc(condition: proc(data: rawptr) -> bool, data: rawptr) -> bool {
	deadline := time.tick_now()
	for time.tick_since(deadline) < HOTKEY_TEST_WAIT {
		if condition(data) {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}
	return condition(data)
}

@(private = "file")
monitorIsHeld :: proc(data: rawptr) -> bool {
	return held((^Monitor)(data))
}

@(private = "file")
monitorIsReleased :: proc(data: rawptr) -> bool {
	return !held((^Monitor)(data))
}

@(private = "file")
monitorIsActive :: proc(data: rawptr) -> bool {
	return report((^Monitor)(data)).status == .Active
}

@(private = "file")
monitorIsSettled :: proc(data: rawptr) -> bool {
	status := report((^Monitor)(data)).status
	return status == .Active || status == .Unavailable || status == .KeyUnsupported
}

@(private = "file")
ChangeCounter :: struct {
	count: int,
}

@(private = "file")
countChange :: proc(userdata: rawptr) {
	counter := (^ChangeCounter)(userdata)
	sync.atomic_add(&counter.count, 1)
}

@(private = "file")
startProcess :: proc(command: []string) -> (os.Process, bool) {
	process, err := os.process_start({command = command})
	return process, err == nil
}

@(private = "file")
stopProcess :: proc(process: os.Process) {
	_ = os.process_kill(process)
	_, _ = os.process_wait(process)
}

// Asked to end, Xvfb takes its lock file and socket in /tmp with it. Killed, it leaves them, and
// no later test run uses that display number again.
@(private = "file")
stopXvfb :: proc(xvfb: os.Process) {
	_ = os.process_terminate(xvfb)
	if _, err := os.process_wait(xvfb, 5 * time.Second); err != nil {
		stopProcess(xvfb)
	}
}

// ── X11 ───────────────────────────────────────────────────────────

@(private = "file")
XTestSymbols :: struct {
	TestFakeKeyEvent: proc "c" (
		display: rawptr,
		keycode: c.uint,
		isPress: b32,
		delay: c.ulong,
	) -> c.int,
	__handle:         dynlib.Library,
}

@(private = "file")
XLibSymbols :: struct {
	OpenDisplay:     proc "c" (name: cstring) -> rawptr,
	CloseDisplay:    proc "c" (display: rawptr) -> c.int,
	KeysymToKeycode: proc "c" (display: rawptr, keysym: c.ulong) -> u8,
	Flush:           proc "c" (display: rawptr) -> c.int,
	__handle:        dynlib.Library,
}

@(test)
testX11PollerFollowsTheConfiguredKeyOnXvfb :: proc(t: ^testing.T) {
	xvfbFound := os.exists("/usr/bin/Xvfb")
	xlib: XLibSymbols
	xtest: XTestSymbols
	_, xlibOK := dynlib.initialize_symbols(&xlib, "libX11.so.6", "X")
	_, xtestOK := dynlib.initialize_symbols(&xtest, "libXtst.so.6", "X")
	defer if xlib.__handle != nil {
		_ = dynlib.unload_library(xlib.__handle)
	}
	defer if xtest.__handle != nil {
		_ = dynlib.unload_library(xtest.__handle)
	}
	if !hotkeyTestPrerequisite(t, xvfbFound && xlibOK && xtestOK, "Xvfb with libX11 and libXtst") {
		return
	}

	// A display number no other test run is using.
	displayNumber := 0
	for number in 91 ..< 140 {
		if !os.exists(fmt.tprintf("/tmp/.X%d-lock", number)) &&
		   !os.exists(fmt.tprintf("/tmp/.X11-unix/X%d", number)) {
			displayNumber = number
			break
		}
	}
	assert(displayNumber != 0, "no free X display number between :91 and :139")
	displayName := fmt.tprintf(":%d", displayNumber)
	xvfb, started := startProcess({"/usr/bin/Xvfb", displayName, "-nolisten", "tcp", "-noreset"})
	assert(started, "Xvfb did not start")
	defer stopXvfb(xvfb)

	displayC := strings.clone_to_cstring(displayName, context.temp_allocator)
	display: rawptr
	start := time.tick_now()
	for display == nil && time.tick_since(start) < HOTKEY_TEST_WAIT {
		display = xlib.OpenDisplay(displayC)
		if display == nil {
			time.sleep(20 * time.Millisecond)
		}
	}
	assert(display != nil, fmt.tprintf("cannot open Xvfb display %s", displayName))
	defer _ = xlib.CloseDisplay(display)
	controlL := u32(xlib.KeysymToKeycode(display, 0xffe3))
	assert(controlL != 0, "Xvfb's keymap has no Control_L")

	counter: ChangeCounter
	monitor := create(.X11, countChange, &counter, {display = displayName})
	defer destroy(monitor)
	setKey(monitor, SDL.K_LCTRL)
	time.sleep(30 * time.Millisecond)
	assert(report(monitor).status == .Idle, "the poller opens nothing before it is armed")

	setArmed(monitor, true)
	assert(waitUntil(monitorIsActive, monitor), fmt.tprintf("want Active, got %v", report(monitor)))
	assert(!held(monitor), "Left Ctrl is not held yet")

	_ = xtest.TestFakeKeyEvent(display, c.uint(controlL), true, 0)
	_ = xlib.Flush(display)
	assert(waitUntil(monitorIsHeld, monitor), "pressing Left Ctrl on the display must hold it")
	_ = xtest.TestFakeKeyEvent(display, c.uint(controlL), false, 0)
	_ = xlib.Flush(display)
	assert(waitUntil(monitorIsReleased, monitor), "releasing Left Ctrl must release it")

	// Disarming while the key is down releases at once.
	_ = xtest.TestFakeKeyEvent(display, c.uint(controlL), true, 0)
	_ = xlib.Flush(display)
	assert(waitUntil(monitorIsHeld, monitor), "Left Ctrl held again")
	setArmed(monitor, false)
	assert(waitUntil(monitorIsReleased, monitor), "disarming must release a held key")
	_ = xtest.TestFakeKeyEvent(display, c.uint(controlL), false, 0)
	_ = xlib.Flush(display)

	// Another key is followed after the change, and a key the keymap lacks is unsupported.
	setArmed(monitor, true)
	setKey(monitor, SDL.K_F24)
	time.sleep(50 * time.Millisecond)
	assert(waitUntil(monitorIsSettled, monitor), "the poller settles on the new key")
	setKey(monitor, SDL.K_MUTE)
	time.sleep(50 * time.Millisecond)
	assert(
		report(monitor).status == .KeyUnsupported,
		fmt.tprintf("an unmapped key: want KeyUnsupported, got %v", report(monitor).status),
	)
	assert(sync.atomic_load(&counter.count) > 0, "changes are reported through onChange")
}

@(test)
testX11PollerReportsAMissingDisplay :: proc(t: ^testing.T) {
	monitor := create(.X11, nil, nil, {display = ":139.7"})
	defer destroy(monitor)
	setKey(monitor, SDL.K_LCTRL)
	setArmed(monitor, true)
	assert(waitUntil(monitorIsSettled, monitor), "the poller gives up on a display it cannot open")
	snapshot := report(monitor)
	assert(
		snapshot.status == .Unavailable,
		fmt.tprintf("want Unavailable, got %v", snapshot.status),
	)
	assert(len(StatusReport_message(&snapshot)) > 0, "Unavailable carries a reason")
}

// ── Mock GlobalShortcuts portal ───────────────────────────────────

@(private = "file")
MOCK_SESSION_PATH :: "/org/freedesktop/portal/desktop/session/1_1/haychat"
@(private = "file")
MOCK_TRIGGER :: "Ctrl+Space"

@(private = "file")
MockEmit :: enum i32 {
	None,
	Activate,
	Deactivate,
	ActivateOtherShortcut,
	ShortcutsChanged,
}

@(private = "file")
MockPortal :: struct {
	dbus:             DBusSymbols,
	connection:       ^DBusConnection,
	worker:           ^thread.Thread,
	stopping:         bool,
	// Behaviour, set before the monitor arms.
	version:          u32, // 0: the GlobalShortcuts interface is missing
	bindResponse:     u32, // 0 success, 1 cancelled
	responseFirst:    bool, // a request's Response before the answer that names the request
	noResponse:       bool, // a request's answer, but no Response: the user still thinks
	silentRegistry:   bool, // no answer to Register
	// Commands from the test (atomic).
	emit:             MockEmit,
	hold:             bool, // answer nothing until it is false again
	holdSession:      bool, // the same for CreateSession alone
	// What the client did (mutex).
	mutex:            sync.Mutex,
	registeredAppID:  [128]u8,
	createCalls:      int,
	bindCalls:        int,
	configureCalls:   int,
	closeCalls:       int,
	preferredTrigger: [128]u8,
	client:           [128]u8,
	requestCounter:   int,
}

@(private = "file")
mockText :: proc(buffer: []u8) -> string {
	return string(buffer[:cstringLength(buffer)])
}

@(private = "file")
mockRecord :: proc(mock: ^MockPortal, field: ^int) {
	sync.mutex_lock(&mock.mutex)
	field^ += 1
	sync.mutex_unlock(&mock.mutex)
}

@(private = "file")
mockCount :: proc(mock: ^MockPortal, field: ^int) -> int {
	sync.mutex_lock(&mock.mutex)
	defer sync.mutex_unlock(&mock.mutex)
	return field^
}

// A Response signal (u code, a{sv} results) on path, sent only to the caller.
@(private = "file")
mockRespond :: proc(
	mock: ^MockPortal,
	call: ^DBusMessage,
	path: string,
	code: u32,
	writeResults: proc(writer: ^DBusWriter),
) {
	dbus := &mock.dbus
	reply := dbus.message_new_method_return(call)
	writer := dbusWriter(dbus, reply)
	DBusWriter_string(&writer, path, .ObjectPath)
	defer dbus.message_unref(reply)
	if !mock.responseFirst {
		_ = dbus.connection_send(mock.connection, reply, nil)
	}
	if mock.noResponse {
		return
	}

	pathBuffer: [256]u8
	signal := dbus.message_new_signal(
		cstringIn(pathBuffer[:], path),
		PORTAL_REQUEST,
		"Response",
	)
	_ = dbus.message_set_destination(signal, dbus.message_get_sender(call))
	writer = dbusWriter(dbus, signal)
	DBusWriter_u32(&writer, code)
	DBusWriter_open(&writer, .Array, "{sv}")
	if code == 0 {
		writeResults(&writer)
	}
	DBusWriter_close(&writer)
	_ = dbus.connection_send(mock.connection, signal, nil)
	dbus.message_unref(signal)
	if mock.responseFirst {
		_ = dbus.connection_send(mock.connection, reply, nil)
	}
}

@(private = "file")
mockWriteSession :: proc(writer: ^DBusWriter) {
	DBusWriter_entryString(writer, "session_handle", MOCK_SESSION_PATH, .ObjectPath)
}

@(private = "file")
mockWriteShortcutList :: proc(writer: ^DBusWriter) {
	DBusWriter_open(writer, .Array, "(sa{sv})")
	DBusWriter_open(writer, .Struct)
	DBusWriter_string(writer, PORTAL_SHORTCUT_ID)
	DBusWriter_open(writer, .Array, "{sv}")
	DBusWriter_entryString(writer, "trigger_description", MOCK_TRIGGER)
	DBusWriter_close(writer)
	DBusWriter_close(writer)
	DBusWriter_close(writer)
}

@(private = "file")
mockWriteShortcuts :: proc(writer: ^DBusWriter) {
	DBusWriter_open(writer, .DictEntry)
	DBusWriter_string(writer, "shortcuts")
	DBusWriter_open(writer, .Variant, "a(sa{sv})")
	mockWriteShortcutList(writer)
	DBusWriter_close(writer)
	DBusWriter_close(writer)
}

@(private = "file")
mockReplyEmpty :: proc(mock: ^MockPortal, call: ^DBusMessage) {
	reply := mock.dbus.message_new_method_return(call)
	_ = mock.dbus.connection_send(mock.connection, reply, nil)
	mock.dbus.message_unref(reply)
}

@(private = "file")
mockHandleCall :: proc(mock: ^MockPortal, call: ^DBusMessage) {
	dbus := &mock.dbus
	iface := string(dbus.message_get_interface(call))
	member := string(dbus.message_get_member(call))
	sync.mutex_lock(&mock.mutex)
	_ = cstringIn(mock.client[:], string(dbus.message_get_sender(call)))
	sync.mutex_unlock(&mock.mutex)
	args: DBusMessageIter
	hasArgs := dbus.message_iter_init(call, &args)
	switch {
	case iface == PORTAL_REGISTRY && member == "Register":
		if hasArgs {
			appID, _ := dbusReadString(dbus, &args)
			sync.mutex_lock(&mock.mutex)
			_ = cstringIn(mock.registeredAppID[:], appID)
			sync.mutex_unlock(&mock.mutex)
		}
		if !mock.silentRegistry {
			mockReplyEmpty(mock, call)
		}
	case iface == DBUS_PROPERTIES && member == "Get":
		if mock.version == 0 {
			reply := dbus.message_new_error(
				call,
				"org.freedesktop.DBus.Error.UnknownInterface",
				"No such interface",
			)
			_ = dbus.connection_send(mock.connection, reply, nil)
			dbus.message_unref(reply)
			return
		}
		reply := dbus.message_new_method_return(call)
		writer := dbusWriter(dbus, reply)
		DBusWriter_open(&writer, .Variant, "u")
		DBusWriter_u32(&writer, mock.version)
		DBusWriter_close(&writer)
		_ = dbus.connection_send(mock.connection, reply, nil)
		dbus.message_unref(reply)
	case iface == PORTAL_SHORTCUTS && member == "CreateSession":
		mockRecord(mock, &mock.createCalls)
		for sync.atomic_load(&mock.holdSession) && !sync.atomic_load(&mock.stopping) {
			time.sleep(2 * time.Millisecond)
		}
		mock.requestCounter += 1
		path := fmt.tprintf("/org/freedesktop/portal/desktop/request/1_1/r%d", mock.requestCounter)
		mockRespond(mock, call, path, 0, mockWriteSession)
	case iface == PORTAL_SHORTCUTS && member == "BindShortcuts":
		mockRecord(mock, &mock.bindCalls)
		// (o session, a(sa{sv}) shortcuts, ...): note the proposed trigger.
		if hasArgs && dbus.message_iter_next(&args) {
			list, item: DBusMessageIter
			dbus.message_iter_recurse(&args, &list)
			dbus.message_iter_recurse(&list, &item)
			value: DBusMessageIter
			if dbus.message_iter_next(&item) &&
			   dbusFindEntry(dbus, &item, "preferred_trigger", &value) {
				trigger, _ := dbusReadString(dbus, &value)
				sync.mutex_lock(&mock.mutex)
				_ = cstringIn(mock.preferredTrigger[:], trigger)
				sync.mutex_unlock(&mock.mutex)
			}
		}
		mock.requestCounter += 1
		path := fmt.tprintf("/org/freedesktop/portal/desktop/request/1_1/r%d", mock.requestCounter)
		mockRespond(mock, call, path, mock.bindResponse, mockWriteShortcuts)
	case iface == PORTAL_SHORTCUTS && member == "ConfigureShortcuts":
		mockRecord(mock, &mock.configureCalls)
		mockReplyEmpty(mock, call)
	case iface == PORTAL_SESSION && member == "Close":
		mockRecord(mock, &mock.closeCalls)
		mockReplyEmpty(mock, call)
	case:
		mockReplyEmpty(mock, call)
	}
}

@(private = "file")
mockEmitSignal :: proc(mock: ^MockPortal, emit: MockEmit) {
	dbus := &mock.dbus
	member: cstring
	shortcut := PORTAL_SHORTCUT_ID
	#partial switch emit {
	case .Activate:
		member = "Activated"
	case .Deactivate:
		member = "Deactivated"
	case .ActivateOtherShortcut:
		member = "Activated"
		shortcut = "something-else"
	case .ShortcutsChanged:
		member = "ShortcutsChanged"
	case:
		return
	}
	signal := dbus.message_new_signal(PORTAL_OBJECT_PATH, PORTAL_SHORTCUTS, member)
	sync.mutex_lock(&mock.mutex)
	clientBuffer := mock.client
	sync.mutex_unlock(&mock.mutex)
	_ = dbus.message_set_destination(signal, cstring(raw_data(clientBuffer[:])))
	writer := dbusWriter(dbus, signal)
	DBusWriter_string(&writer, MOCK_SESSION_PATH, .ObjectPath)
	if emit == .ShortcutsChanged {
		mockWriteShortcutList(&writer)
	} else {
		DBusWriter_string(&writer, shortcut)
		DBusWriter_u64(&writer, 1234)
		DBusWriter_open(&writer, .Array, "{sv}")
		DBusWriter_close(&writer)
	}
	_ = dbus.connection_send(mock.connection, signal, nil)
	dbus.connection_flush(mock.connection)
	dbus.message_unref(signal)
}

@(private = "file")
mockRun :: proc(data: rawptr) {
	// Its own temp arena: the inherited one belongs to the test's thread.
	withOwnTempAllocator(mockServe, data)
}

@(private = "file")
mockServe :: proc(data: rawptr) {
	mock := (^MockPortal)(data)
	dbus := &mock.dbus
	for !sync.atomic_load(&mock.stopping) {
		if sync.atomic_load(&mock.hold) {
			time.sleep(2 * time.Millisecond)
			continue
		}
		if !dbus.connection_read_write(mock.connection, 10) {
			return
		}
		for {
			message := dbus.connection_pop_message(mock.connection)
			if message == nil {
				break
			}
			if dbus.message_get_type(message) == DBUS_MESSAGE_TYPE_METHOD_CALL {
				mockHandleCall(mock, message)
			}
			dbus.message_unref(message)
		}
		if emit := MockEmit(sync.atomic_exchange((^i32)(&mock.emit), 0)); emit != .None {
			mockEmitSignal(mock, emit)
		}
		dbus.connection_flush(mock.connection)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
mockEmitAndWait :: proc(mock: ^MockPortal, emit: MockEmit) {
	sync.atomic_store((^i32)(&mock.emit), i32(emit))
	start := time.tick_now()
	for sync.atomic_load((^i32)(&mock.emit)) != 0 && time.tick_since(start) < HOTKEY_TEST_WAIT {
		time.sleep(2 * time.Millisecond)
	}
}

// A private dbus-daemon and a mock portal on it. ok is false when dbus-daemon or libdbus is
// missing.
@(private = "file")
MockBus :: struct {
	daemon:  os.Process,
	address: string,
	socket:  string,
	mock:    MockPortal,
}

@(private = "file")
mockBusStart :: proc(t: ^testing.T, bus: ^MockBus, version, bindResponse: u32) -> bool {
	message: [REPORT_TEXT_BYTES]u8
	daemonFound := os.exists("/usr/bin/dbus-daemon")
	_, loaded := dbusLoad(&bus.mock.dbus, message[:])
	if !hotkeyTestPrerequisite(t, daemonFound && loaded, "dbus-daemon with libdbus-1") {
		dbusUnload(&bus.mock.dbus)
		return false
	}
	@(static) busCounter: int
	index := sync.atomic_add(&busCounter, 1)
	bus.socket = fmt.aprintf("/tmp/haychat-hotkey-test-%d-%d.bus", os.get_pid(), index)
	bus.address = fmt.aprintf("unix:path=%s", bus.socket)
	started: bool
	bus.daemon, started = startProcess(
		{"/usr/bin/dbus-daemon", "--session", "--nofork", fmt.tprintf("--address=%s", bus.address)},
	)
	assert(started, "dbus-daemon did not start")
	silentbus.cleanUpAfter(t, bus.socket, bus.daemon.pid)

	dbus := &bus.mock.dbus
	addressC := strings.clone_to_cstring(bus.address, context.temp_allocator)
	start := time.tick_now()
	for bus.mock.connection == nil && time.tick_since(start) < HOTKEY_TEST_WAIT {
		error: DBusError
		dbus.error_init(&error)
		connection := dbus.connection_open_private(addressC, &error)
		if connection != nil && dbus.bus_register(connection, &error) {
			bus.mock.connection = connection
		} else if connection != nil {
			dbus.connection_close(connection)
			dbus.connection_unref(connection)
		}
		dbus.error_free(&error)
		if bus.mock.connection == nil {
			time.sleep(20 * time.Millisecond)
		}
	}
	assert(bus.mock.connection != nil, "cannot connect to the private dbus-daemon")
	dbus.connection_set_exit_on_disconnect(bus.mock.connection, false)
	error: DBusError
	dbus.error_init(&error)
	_ = dbus.bus_request_name(
		bus.mock.connection,
		PORTAL_BUS_NAME,
		DBUS_NAME_FLAG_DO_NOT_QUEUE,
		&error,
	)
	assert(!dbus.error_is_set(&error), "the mock cannot own the portal's bus name")
	dbus.error_free(&error)
	bus.mock.version = version
	bus.mock.bindResponse = bindResponse
	bus.mock.worker = thread.create_and_start_with_data(&bus.mock, mockRun, context)
	return true
}

@(private = "file")
mockBusStop :: proc(bus: ^MockBus) {
	if bus.mock.worker != nil {
		sync.atomic_store(&bus.mock.stopping, true)
		thread.join(bus.mock.worker)
		thread.destroy(bus.mock.worker)
	}
	if bus.mock.connection != nil {
		bus.mock.dbus.connection_close(bus.mock.connection)
		bus.mock.dbus.connection_unref(bus.mock.connection)
	}
	dbusUnload(&bus.mock.dbus)
	if bus.daemon != {} {
		stopProcess(bus.daemon)
	}
	if len(bus.socket) > 0 {
		_ = os.remove(bus.socket)
	}
	delete(bus.socket)
	delete(bus.address)
}

@(private = "file")
mockCreateCalled :: proc(data: rawptr) -> bool {
	mock := (^MockPortal)(data)
	return mockCount(mock, &mock.createCalls) > 0
}

@(private = "file")
mockConfigureCalled :: proc(data: rawptr) -> bool {
	mock := (^MockPortal)(data)
	return mockCount(mock, &mock.configureCalls) > 0
}

@(private = "file")
mockCloseCalled :: proc(data: rawptr) -> bool {
	mock := (^MockPortal)(data)
	return mockCount(mock, &mock.closeCalls) > 0
}

@(test)
testPortalBindsOnFirstArmAndFollowsActivations :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 2, 0) {
		return
	}
	defer mockBusStop(&bus)

	monitor := create(.Portal, nil, nil, {busAddress = bus.address})
	setKey(monitor, SDL.K_F13)
	time.sleep(50 * time.Millisecond)
	assert(
		mockCount(&bus.mock, &bus.mock.createCalls) == 0,
		"no portal session (and no desktop dialog) before the first arm",
	)
	assert(report(monitor).status == .Idle, "Idle until armed")

	setArmed(monitor, true)
	assert(waitUntil(monitorIsSettled, monitor), "the portal session settles")
	snapshot := report(monitor)
	assert(
		snapshot.status == .Active,
		fmt.tprintf("want Active, got %v (%s)", snapshot.status, StatusReport_message(&snapshot)),
	)
	assert(
		StatusReport_trigger(&snapshot) == MOCK_TRIGGER,
		fmt.tprintf("want the desktop's trigger, got %q", StatusReport_trigger(&snapshot)),
	)
	assert(snapshot.canConfigure, "portal version 2 can open the shortcut dialog")
	sync.mutex_lock(&bus.mock.mutex)
	appID := strings.clone(mockText(bus.mock.registeredAppID[:]), context.temp_allocator)
	trigger := strings.clone(mockText(bus.mock.preferredTrigger[:]), context.temp_allocator)
	sync.mutex_unlock(&bus.mock.mutex)
	assert(appID == PORTAL_APP_ID, fmt.tprintf("want the app ID registered, got %q", appID))
	assert(trigger == "F13", fmt.tprintf("want F13 proposed, got %q", trigger))

	mockEmitAndWait(&bus.mock, .Activate)
	assert(waitUntil(monitorIsHeld, monitor), "Activated holds the key")
	mockEmitAndWait(&bus.mock, .Deactivate)
	assert(waitUntil(monitorIsReleased, monitor), "Deactivated releases it")

	mockEmitAndWait(&bus.mock, .ActivateOtherShortcut)
	time.sleep(50 * time.Millisecond)
	assert(!held(monitor), "another shortcut's activation is ignored")

	mockEmitAndWait(&bus.mock, .Activate)
	assert(waitUntil(monitorIsHeld, monitor), "held again")
	setArmed(monitor, false)
	assert(waitUntil(monitorIsReleased, monitor), "disarming releases at once")
	mockEmitAndWait(&bus.mock, .Activate)
	time.sleep(50 * time.Millisecond)
	assert(!held(monitor), "activations are ignored while disarmed")
	setArmed(monitor, true)
	assert(mockCount(&bus.mock, &bus.mock.bindCalls) == 1, "re-arming binds nothing new")

	requestConfigure(monitor)
	assert(waitUntil(mockConfigureCalled, &bus.mock), "requestConfigure opens the dialog")

	destroy(monitor)
	assert(waitUntil(mockCloseCalled, &bus.mock), "destroy closes the portal session")
}

@(test)
testPortalReportsACancelledBind :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 1, 1) {
		return
	}
	defer mockBusStop(&bus)
	monitor := create(.Portal, nil, nil, {busAddress = bus.address})
	defer destroy(monitor)
	setKey(monitor, SDL.K_LCTRL)
	setArmed(monitor, true)
	assert(waitUntil(monitorIsSettled, monitor), "the portal session settles")
	snapshot := report(monitor)
	assert(
		snapshot.status == .Unavailable,
		fmt.tprintf("want Unavailable, got %v", snapshot.status),
	)
	assert(
		strings.contains(StatusReport_message(&snapshot), "cancelled"),
		fmt.tprintf("want the cancel in the reason, got %q", StatusReport_message(&snapshot)),
	)
	sync.mutex_lock(&bus.mock.mutex)
	trigger := strings.clone(mockText(bus.mock.preferredTrigger[:]), context.temp_allocator)
	sync.mutex_unlock(&bus.mock.mutex)
	assert(trigger == "", "a modifier alone is not proposed as the trigger")
}

@(test)
testPortalReportsAMissingGlobalShortcutsInterface :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 0, 0) {
		return
	}
	defer mockBusStop(&bus)
	monitor := create(.Portal, nil, nil, {busAddress = bus.address})
	defer destroy(monitor)
	setKey(monitor, SDL.K_F13)
	setArmed(monitor, true)
	assert(waitUntil(monitorIsSettled, monitor), "the portal client gives up")
	snapshot := report(monitor)
	assert(
		snapshot.status == .Unavailable,
		fmt.tprintf("want Unavailable, got %v", snapshot.status),
	)
	assert(
		strings.contains(StatusReport_message(&snapshot), "no GlobalShortcuts portal"),
		fmt.tprintf("want a missing-portal reason, got %q", StatusReport_message(&snapshot)),
	)
	assert(mockCount(&bus.mock, &bus.mock.createCalls) == 0, "no session without the interface")
}

// ── A bus that does not answer (#368) ─────────────────────────────

@(private = "file")
monitorSaysNoAnswer :: proc(data: rawptr) -> bool {
	snapshot := report((^Monitor)(data))
	return(
		snapshot.status == .Unavailable &&
		strings.contains(StatusReport_message(&snapshot), "not answered yet") \
	)
}

// Destroys the monitor, which joins its thread, and says how that went.
@(private = "file")
destroyInTime :: proc(monitor: ^Monitor, what: string) {
	started := time.tick_now()
	destroy(monitor)
	took := time.tick_since(started)
	log.debugf("%s: destroyed in %v", what, took)
	assert(took < HOTKEY_TEST_WAIT, fmt.tprintf("%s: destroy took %v", what, took))
}

// Freezes the bus, or lets it go on.
@(private = "file")
mockBusFreeze :: proc(bus: ^MockBus, frozen: bool) {
	err := linux.kill(linux.Pid(bus.daemon.pid), frozen ? .SIGSTOP : .SIGCONT)
	assert(err == .NONE, "the private dbus-daemon takes no signal")
}

// Ends the bus, frozen or not. Everybody's connection closes.
@(private = "file")
mockBusEnd :: proc(bus: ^MockBus) {
	stopProcess(bus.daemon)
	bus.daemon = {}
}

@(test)
testPortalStopsWhateverASilentBusDoes :: proc(t: ^testing.T) {
	symbols: DBusSymbols
	message: [REPORT_TEXT_BYTES]u8
	_, loaded := dbusLoad(&symbols, message[:])
	dbusUnload(&symbols)
	if !hotkeyTestPrerequisite(t, loaded, "libdbus-1") {
		return
	}
	for kind in silentbus.Kind {
		// A thread that connect() holds is left behind and frees what it has when the bus goes.
		tracker: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracker, context.allocator)
		defer mem.tracking_allocator_destroy(&tracker)
		bus: silentbus.Bus
		silentbus.start(t, &bus, kind)
		{
			context.allocator = mem.tracking_allocator(&tracker)
			monitor := create(
				.Portal,
				nil,
				nil,
				{busAddress = bus.address, patience = 100 * time.Millisecond},
			)
			setKey(monitor, SDL.K_F13)
			setArmed(monitor, true)
			told := waitUntil(monitorSaysNoAnswer, monitor)
			destroyInTime(monitor, fmt.tprint(kind))
			assert(told, fmt.tprintf("%v: the status says that nothing answers", kind))
		}
		silentbus.stop(&bus)
		freed := waitUntil(proc(data: rawptr) -> bool {
				tracker := (^mem.Tracking_Allocator)(data)
				sync.mutex_lock(&tracker.mutex)
				defer sync.mutex_unlock(&tracker.mutex)
				return len(tracker.allocation_map) == 0
			}, &tracker)
		assert(freed, fmt.tprintf("%v: everything is freed in the end", kind))
	}
}

@(test)
testPortalStopsWhileTheBusOrThePortalStands :: proc(t: ^testing.T) {
	Case :: enum {
		BusBeforeHello,
		PortalInACall,
		BusInACall,
		BusWhileActive,
	}
	for standing in Case {
		bus: MockBus
		if !mockBusStart(t, &bus, 2, 0) {
			return
		}
		defer mockBusStop(&bus)
		defer mockBusFreeze(&bus, false)
		monitor := create(
			.Portal,
			nil,
			nil,
			{busAddress = bus.address, patience = 100 * time.Millisecond},
		)
		setKey(monitor, SDL.K_F13)
		reached := false
		switch standing {
		case .BusBeforeHello:
			mockBusFreeze(&bus, true)
			setArmed(monitor, true)
			reached = waitUntil(monitorSaysNoAnswer, monitor)
		case .PortalInACall, .BusInACall:
			sync.atomic_store(&bus.mock.hold, true)
			setArmed(monitor, true)
			reached = waitUntil(monitorSaysNoAnswer, monitor)
			if standing == .BusInACall {
				mockBusFreeze(&bus, true)
			}
		case .BusWhileActive:
			setArmed(monitor, true)
			reached = waitUntil(monitorIsActive, monitor)
			mockBusFreeze(&bus, true)
		}
		destroyInTime(monitor, fmt.tprint(standing))
		assert(reached, fmt.tprintf("%v: the monitor gets there", standing))
	}
}

// The bus goes, as when the session ends or its daemon crashes.
@(test)
testPortalSaysThatTheBusHasGone :: proc(t: ^testing.T) {
	Case :: enum {
		WhileActive,
		InACall,
		FrozenInACall,
	}
	for going in Case {
		bus: MockBus
		if !mockBusStart(t, &bus, 2, 0) {
			return
		}
		defer mockBusStop(&bus)
		inACall := going != .WhileActive
		sync.atomic_store(&bus.mock.hold, inACall)
		monitor := create(
			.Portal,
			nil,
			nil,
			{busAddress = bus.address, patience = 100 * time.Millisecond},
		)
		setKey(monitor, SDL.K_F13)
		setArmed(monitor, true)
		reached := waitUntil(inACall ? monitorSaysNoAnswer : monitorIsActive, monitor)
		if going == .FrozenInACall {
			mockBusFreeze(&bus, true)
		}
		mockBusEnd(&bus)
		told := waitUntil(proc(data: rawptr) -> bool {
				snapshot := report((^Monitor)(data))
				return(
					snapshot.status == .Unavailable &&
					strings.contains(StatusReport_message(&snapshot), "connection closed") \
				)
			}, monitor)
		snapshot := report(monitor)
		destroyInTime(monitor, fmt.tprint(going))
		assert(reached, fmt.tprintf("%v: the monitor gets there", going))
		assert(
			told,
			fmt.tprintf(
				"%v: want the closed connection, got %v (%s)",
				going,
				snapshot.status,
				StatusReport_message(&snapshot),
			),
		)
	}
}

// Nothing depends on that answer, so it must not use up the patience for those that count.
@(test)
testPortalDoesNotWaitLongForTheRegistry :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 2, 0) {
		return
	}
	defer mockBusStop(&bus)
	bus.mock.silentRegistry = true
	monitor := create(.Portal, nil, nil, {busAddress = bus.address})
	defer destroy(monitor)
	setKey(monitor, SDL.K_F13)
	setArmed(monitor, true)
	assert(waitUntil(monitorIsActive, monitor), "the shortcut works without it")
}

@(test)
testPortalWorksWhenTheAnswerIsLate :: proc(t: ^testing.T) {
	for portalIsLate in ([2]bool{false, true}) {
		what := portalIsLate ? "the portal" : "the bus"
		bus: MockBus
		if !mockBusStart(t, &bus, 2, 0) {
			return
		}
		defer mockBusStop(&bus)
		if portalIsLate {
			sync.atomic_store(&bus.mock.hold, true)
		} else {
			mockBusFreeze(&bus, true)
		}
		monitor := create(
			.Portal,
			nil,
			nil,
			{busAddress = bus.address, patience = 100 * time.Millisecond},
		)
		setKey(monitor, SDL.K_F13)
		setArmed(monitor, true)
		told := waitUntil(monitorSaysNoAnswer, monitor)
		// Later than the moment at which the status says so.
		time.sleep(300 * time.Millisecond)
		if portalIsLate {
			sync.atomic_store(&bus.mock.hold, false)
		} else {
			mockBusFreeze(&bus, false)
		}
		assert(told, fmt.tprintf("%s: the status says that nothing answers", what))
		assert(waitUntil(monitorIsActive, monitor), fmt.tprintf("%s: works after all", what))
		mockEmitAndWait(&bus.mock, .Activate)
		assert(waitUntil(monitorIsHeld, monitor), fmt.tprintf("%s: Activated holds", what))
		mockEmitAndWait(&bus.mock, .Deactivate)
		assert(waitUntil(monitorIsReleased, monitor), fmt.tprintf("%s: and releases", what))
		assert(mockCount(&bus.mock, &bus.mock.bindCalls) == 1, "one dialog of the desktop")
		destroyInTime(monitor, what)
		assert(waitUntil(mockCloseCalled, &bus.mock), "destroy closes the portal session")
	}
}

@(test)
testPortalTakesAResponseBeforeItsAnswer :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 2, 0) {
		return
	}
	defer mockBusStop(&bus)
	bus.mock.responseFirst = true
	monitor := create(.Portal, nil, nil, {busAddress = bus.address})
	defer destroy(monitor)
	setKey(monitor, SDL.K_F13)
	setArmed(monitor, true)
	assert(
		waitUntil(monitorIsActive, monitor),
		"a Response that comes while the call waits for its answer is kept",
	)
}

@(test)
testPortalSaysWhatItWaitsForAfterALateAnswer :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 2, 0) {
		return
	}
	defer mockBusStop(&bus)
	bus.mock.noResponse = true
	sync.atomic_store(&bus.mock.holdSession, true)
	monitor := create(
		.Portal,
		nil,
		nil,
		{busAddress = bus.address, patience = 100 * time.Millisecond},
	)
	defer destroy(monitor)
	setKey(monitor, SDL.K_F13)
	setArmed(monitor, true)
	assert(waitUntil(monitorSaysNoAnswer, monitor), "the status says that nothing answers")
	sync.atomic_store(&bus.mock.holdSession, false)
	isBack := waitUntil(proc(data: rawptr) -> bool {
			snapshot := report((^Monitor)(data))
			text := StatusReport_message(&snapshot)
			return snapshot.status == .Starting && text == "starting a shortcut session"
		}, monitor)
	assert(isBack, "the desktop has answered, and now the user has the time they want")
}

// A call may find the answers to others in front of its own: to a message that nobody waited for,
// or to a call that was given up.
@(test)
testBusClientTakesOnlyTheAnswerToItsCall :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 2, 0) {
		return
	}
	defer mockBusStop(&bus)
	client: DBusClient
	defer DBusClient_close(&client)
	message: [REPORT_TEXT_BYTES]u8
	length, opened := DBusClient_open(&client, bus.address, HOTKEY_TEST_WAIT, message[:])
	assert(opened, string(message[:length]))
	dbus := &client.symbols
	busCall :: proc(dbus: ^DBusSymbols, method: cstring) -> ^DBusMessage {
		return dbus.message_new_method_call(
			"org.freedesktop.DBus",
			"/org/freedesktop/DBus",
			"org.freedesktop.DBus",
			method,
		)
	}
	first := busCall(dbus, "GetId")
	defer dbus.message_unref(first)
	assert(DBusClient_send(&client, first), "a message is taken")
	second := busCall(dbus, "ListNames")
	defer dbus.message_unref(second)
	answer := DBusClient_call(&client, second, HOTKEY_TEST_WAIT, message[:])
	assert(answer != nil, "the call is answered")
	defer dbus.message_unref(answer)
	args: DBusMessageIter
	assert(bool(dbus.message_iter_init(answer, &args)), "the answer has something in it")
	kind := dbus.message_iter_get_arg_type(&args)
	assert(kind == .Array, fmt.tprintf("a list of names, not the bus's ID: %v", kind))
	other := DBusClient_queued(&client)
	assert(other != nil, "the other answer is kept")
	dbus.message_unref(other)
}

// What arrives while a call waits comes out in the order in which it was sent: a key that goes
// down and up again must not stay down.
@(test)
testBusClientKeepsTheOrder :: proc(t: ^testing.T) {
	bus: MockBus
	if !mockBusStart(t, &bus, 2, 0) {
		return
	}
	defer mockBusStop(&bus)
	client: DBusClient
	defer DBusClient_close(&client)
	message: [REPORT_TEXT_BYTES]u8
	length, opened := DBusClient_open(&client, bus.address, HOTKEY_TEST_WAIT, message[:])
	assert(opened, string(message[:length]))
	dbus := &client.symbols
	INTERFACE :: "chat.haychat.Test"
	rule := "type='signal',interface='" + INTERFACE + "'"
	watched := DBusClient_addMatch(&client, rule, HOTKEY_TEST_WAIT, message[:])
	assert(watched, "the bus takes the rule")
	members := [?]cstring{"First", "Second", "Third", "Fourth"}
	for member in members {
		signal := dbus.message_new_signal("/chat/haychat/test", INTERFACE, member)
		assert(DBusClient_send(&client, signal), "a signal is taken")
		dbus.message_unref(signal)
	}
	// The bus sends the client its own signals back, and then the answer.
	call := dbus.message_new_method_call(
		"org.freedesktop.DBus",
		"/org/freedesktop/DBus",
		"org.freedesktop.DBus",
		"GetId",
	)
	defer dbus.message_unref(call)
	answer := DBusClient_call(&client, call, HOTKEY_TEST_WAIT, message[:])
	assert(answer != nil, "the call is answered")
	dbus.message_unref(answer)
	next := 0
	for {
		kept := DBusClient_queued(&client)
		if kept == nil {
			break
		}
		defer dbus.message_unref(kept)
		if dbus.message_get_interface(kept) != INTERFACE {
			continue // the bus's own NameAcquired
		}
		got := string(dbus.message_get_member(kept))
		assert(next < len(members), "every signal comes once")
		assert(got == string(members[next]), fmt.tprintf("want %s, got %s", members[next], got))
		next += 1
	}
	assert(next == len(members), fmt.tprintf("all signals are kept, not only %d", next))
}
