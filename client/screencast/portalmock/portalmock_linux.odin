#+build linux
package portalmock

// A mock xdg-desktop-portal ScreenCast service on a private dbus-daemon, for
// client/screencast's tests and dev/tools/screencast-fake-portal (the PipeWire container
// check, dev/screencast-pipewire-check.sh). It answers the ScreenCast flow the way the real
// portal does (Request objects and Response signals, a Session object with Closed), records
// what the client asked for, and hands out a socket for OpenPipeWireRemote: connected to a
// PipeWire socket path when one is configured, otherwise one end of a socket pair it keeps.
// It never shows anything and never talks to the real portal or the host's session bus.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"
import "../../dbusload"

PORTAL_BUS_NAME :: "org.freedesktop.portal.Desktop"
PORTAL_OBJECT_PATH :: "/org/freedesktop/portal/desktop"
PORTAL_SCREENCAST :: "org.freedesktop.portal.ScreenCast"
PORTAL_REQUEST :: "org.freedesktop.portal.Request"
PORTAL_SESSION :: "org.freedesktop.portal.Session"
@(private)
DBUS_PROPERTIES :: "org.freedesktop.DBus.Properties"
@(private)
START_WAIT :: 5 * time.Second

TEXT_BYTES :: 256

// How the mock behaves; set before start.
Config :: struct {
	// The ScreenCast interface's version; 0 makes it missing (UnknownInterface).
	version:          u32,
	// AvailableSourceTypes and AvailableCursorModes bits.
	sourceTypes:      u32,
	cursorModes:      u32,
	// Response codes (0 success, 1 cancelled, 2 failed) of the three requests.
	createResponse:   u32,
	selectResponse:   u32,
	startResponse:    u32,
	// Hold Start's response until release (to cancel it from the client side).
	holdStart:        bool,
	// What Start returns.
	nodeID:           u32,
	sourceType:       u32,
	width:            i32,
	height:           i32,
	// A Unix socket path OpenPipeWireRemote connects to (a private PipeWire's pipewire-0);
	// empty hands out one end of a socket pair.
	remotePath:       string,
	// OpenPipeWireRemote answers with a D-Bus error instead.
	refuseRemote:     bool,
}

CONFIG_DEFAULT :: Config {
	version     = 5,
	sourceTypes = 3,
	cursorModes = 7,
	nodeID      = 42,
	sourceType  = 1,
	width       = 1920,
	height      = 1080,
}

// What the client did; read with snapshot.
Record :: struct {
	createCalls:        int,
	selectCalls:        int,
	startCalls:         int,
	openRemoteCalls:    int,
	sessionCloseCalls:  int,
	requestCloseCalls:  int,
	// SelectSources' options.
	types:              u32,
	multiple:           bool,
	hasMultiple:        bool,
	cursorMode:         u32,
	hasCursorMode:      bool,
	persistMode:        u32,
	hasPersistMode:     bool,
	restoreToken:       [TEXT_BYTES]u8,
	restoreTokenLength: int,
	// The restore tokens handed out so far.
	tokensIssued:       int,
}

Record_restoreToken :: proc(record: ^Record) -> string {
	return string(record.restoreToken[:record.restoreTokenLength])
}

@(private)
Command :: enum i32 {
	None,
	EmitClosed,
	ReleaseStart,
}

Mock :: struct {
	config:       Config,
	dbus:         dbusload.DBusSymbols,
	connection:   ^dbusload.DBusConnection,
	worker:       ^thread.Thread,
	stopping:     bool,
	command:      Command,
	mutex:        sync.Mutex,
	record:       Record,
	session:      [TEXT_BYTES]u8,
	sessionLen:   int,
	client:       [TEXT_BYTES]u8,
	requestCount: int,
	// A held Start: its request path and the caller.
	heldPath:     [TEXT_BYTES]u8,
	heldPathLen:  int,
	heldCall:     ^dbusload.DBusMessage,
	// Our ends of handed-out socket pairs.
	peers:        [8]i32,
	peerCount:    int,
}

// A private dbus-daemon with the mock on it.
Bus :: struct {
	daemon:  os.Process,
	address: string,
	socket:  string,
	mock:    Mock,
}

// Whether dbus-daemon and libdbus-1 are there (tests skip or fail without them).
available :: proc() -> bool {
	symbols: dbusload.DBusSymbols
	message: [TEXT_BYTES]u8
	_, loaded := dbusload.dbusLoad(&symbols, message[:])
	dbusload.dbusUnload(&symbols)
	return loaded && os.exists("/usr/bin/dbus-daemon")
}

// start runs a private dbus-daemon (socket under directory) and the mock on it, owning the
// portal's bus name. ok is false with a reason when either cannot start.
start :: proc(bus: ^Bus, config: Config, directory := "/tmp") -> (ok: bool, reason: string) {
	bus^ = {}
	bus.mock.config = config
	message: [TEXT_BYTES]u8
	if _, loaded := dbusload.dbusLoad(&bus.mock.dbus, message[:]); !loaded {
		return false, "libdbus-1 is not available"
	}
	if !os.exists("/usr/bin/dbus-daemon") {
		dbusload.dbusUnload(&bus.mock.dbus)
		return false, "dbus-daemon is not installed"
	}
	@(static) busCounter: int
	index := sync.atomic_add(&busCounter, 1)
	bus.socket = fmt.aprintf(
		"%s/haychat-screencast-mock-%d-%d.bus",
		directory,
		os.get_pid(),
		index,
	)
	bus.address = fmt.aprintf("unix:path=%s", bus.socket)
	addressArgument := fmt.aprintf("--address=%s", bus.address)
	defer delete(addressArgument)
	process, err := os.process_start(
		{command = {"/usr/bin/dbus-daemon", "--session", "--nofork", addressArgument}},
	)
	if err != nil {
		stop(bus)
		return false, "dbus-daemon did not start"
	}
	bus.daemon = process

	dbus := &bus.mock.dbus
	started := time.tick_now()
	for bus.mock.connection == nil && time.tick_since(started) < START_WAIT {
		connection, _ := dbusload.dbusOpen(dbus, bus.address, message[:])
		if connection != nil {
			bus.mock.connection = connection
		} else {
			time.sleep(20 * time.Millisecond)
		}
	}
	if bus.mock.connection == nil {
		stop(bus)
		return false, "cannot connect to the private dbus-daemon"
	}
	error: dbusload.DBusError
	dbus.error_init(&error)
	_ = dbus.bus_request_name(
		bus.mock.connection,
		PORTAL_BUS_NAME,
		dbusload.DBUS_NAME_FLAG_DO_NOT_QUEUE,
		&error,
	)
	owned := !dbus.error_is_set(&error)
	dbus.error_free(&error)
	if !owned {
		stop(bus)
		return false, "the mock cannot own the portal's bus name"
	}
	bus.mock.worker = thread.create_and_start_with_data(&bus.mock, serve, context)
	return true, ""
}

stop :: proc(bus: ^Bus) {
	mock := &bus.mock
	if mock.worker != nil {
		sync.atomic_store(&mock.stopping, true)
		thread.join(mock.worker)
		thread.destroy(mock.worker)
		mock.worker = nil
	}
	if mock.heldCall != nil {
		mock.dbus.message_unref(mock.heldCall)
		mock.heldCall = nil
	}
	if mock.connection != nil {
		dbusload.dbusCloseConnection(&mock.dbus, mock.connection)
		mock.connection = nil
	}
	for fd in mock.peers[:mock.peerCount] {
		_ = linux.close(linux.Fd(fd))
	}
	mock.peerCount = 0
	dbusload.dbusUnload(&mock.dbus)
	if bus.daemon != {} {
		_ = os.process_kill(bus.daemon)
		_, _ = os.process_wait(bus.daemon)
		bus.daemon = {}
	}
	if len(bus.socket) > 0 {
		_ = os.remove(bus.socket)
	}
	delete(bus.socket)
	delete(bus.address)
	bus.socket = ""
	bus.address = ""
}

// A copy of what the client did so far.
snapshot :: proc(bus: ^Bus) -> Record {
	sync.mutex_lock(&bus.mock.mutex)
	defer sync.mutex_unlock(&bus.mock.mutex)
	return bus.mock.record
}

// Sends Session.Closed for the current session (the user stopped sharing from the desktop)
// and waits until it went out.
emitClosed :: proc(bus: ^Bus) {
	runCommand(bus, .EmitClosed)
}

// Answers a held Start (Config.holdStart) with Config.startResponse.
releaseStart :: proc(bus: ^Bus) {
	runCommand(bus, .ReleaseStart)
}

// Whether a Start is being held.
startHeld :: proc(bus: ^Bus) -> bool {
	sync.mutex_lock(&bus.mock.mutex)
	defer sync.mutex_unlock(&bus.mock.mutex)
	return bus.mock.heldPathLen > 0
}

@(private)
runCommand :: proc(bus: ^Bus, command: Command) {
	sync.atomic_store((^i32)(&bus.mock.command), i32(command))
	started := time.tick_now()
	for sync.atomic_load((^i32)(&bus.mock.command)) != 0 && time.tick_since(started) < START_WAIT {
		time.sleep(2 * time.Millisecond)
	}
}

// ── Serving ───────────────────────────────────────────────────────

@(private)
serve :: proc(data: rawptr) {
	// Its own temp arena: the inherited one belongs to the thread that started the mock.
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 4096, context.allocator)
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)
	mock := (^Mock)(data)
	dbus := &mock.dbus
	for !sync.atomic_load(&mock.stopping) {
		if !dbus.connection_read_write(mock.connection, 10) {
			return
		}
		for {
			message := dbus.connection_pop_message(mock.connection)
			if message == nil {
				break
			}
			if dbus.message_get_type(message) == dbusload.DBUS_MESSAGE_TYPE_METHOD_CALL {
				handleCall(mock, message)
			}
			dbus.message_unref(message)
		}
		switch Command(sync.atomic_load((^i32)(&mock.command))) {
		case .None:
		case .EmitClosed:
			emitSessionClosed(mock)
			sync.atomic_store((^i32)(&mock.command), 0)
		case .ReleaseStart:
			answerHeldStart(mock)
			sync.atomic_store((^i32)(&mock.command), 0)
		}
		dbus.connection_flush(mock.connection)
	}
}

@(private)
replyEmpty :: proc(mock: ^Mock, call: ^dbusload.DBusMessage) {
	reply := mock.dbus.message_new_method_return(call)
	_ = mock.dbus.connection_send(mock.connection, reply, nil)
	mock.dbus.message_unref(reply)
}

@(private)
replyError :: proc(mock: ^Mock, call: ^dbusload.DBusMessage, name, text: cstring) {
	reply := mock.dbus.message_new_error(call, name, text)
	_ = mock.dbus.connection_send(mock.connection, reply, nil)
	mock.dbus.message_unref(reply)
}

@(private)
nextRequestPath :: proc(mock: ^Mock, buffer: []u8) -> string {
	mock.requestCount += 1
	return fmt.bprintf(buffer, "/org/freedesktop/portal/desktop/request/1_1/r%d", mock.requestCount)
}

// Replies to call with the request path, then (unless held) sends the Response signal.
@(private)
respond :: proc(
	mock: ^Mock,
	call: ^dbusload.DBusMessage,
	path: string,
	code: u32,
	writeResults: proc(mock: ^Mock, writer: ^dbusload.DBusWriter),
) {
	dbus := &mock.dbus
	reply := dbus.message_new_method_return(call)
	writer := dbusload.dbusWriter(dbus, reply)
	dbusload.DBusWriter_string(&writer, path, .ObjectPath)
	_ = dbus.connection_send(mock.connection, reply, nil)
	dbus.message_unref(reply)
	sendResponse(mock, dbus.message_get_sender(call), path, code, writeResults)
}

@(private)
sendResponse :: proc(
	mock: ^Mock,
	destination: cstring,
	path: string,
	code: u32,
	writeResults: proc(mock: ^Mock, writer: ^dbusload.DBusWriter),
) {
	dbus := &mock.dbus
	pathBuffer: [TEXT_BYTES]u8
	signal := dbus.message_new_signal(
		dbusload.cstringIn(pathBuffer[:], path),
		PORTAL_REQUEST,
		"Response",
	)
	_ = dbus.message_set_destination(signal, destination)
	writer := dbusload.dbusWriter(dbus, signal)
	dbusload.DBusWriter_u32(&writer, code)
	dbusload.DBusWriter_open(&writer, .Array, "{sv}")
	if code == 0 && writeResults != nil {
		writeResults(mock, &writer)
	}
	dbusload.DBusWriter_close(&writer)
	_ = dbus.connection_send(mock.connection, signal, nil)
	dbus.message_unref(signal)
}

@(private)
writeSession :: proc(mock: ^Mock, writer: ^dbusload.DBusWriter) {
	// The real portal sends the session handle as a string.
	dbusload.DBusWriter_entryString(
		writer,
		"session_handle",
		string(mock.session[:mock.sessionLen]),
	)
}

@(private)
writeStart :: proc(mock: ^Mock, writer: ^dbusload.DBusWriter) {
	config := &mock.config
	dbusload.DBusWriter_open(writer, .DictEntry)
	dbusload.DBusWriter_string(writer, "streams")
	dbusload.DBusWriter_open(writer, .Variant, "a(ua{sv})")
	dbusload.DBusWriter_open(writer, .Array, "(ua{sv})")
	dbusload.DBusWriter_open(writer, .Struct)
	dbusload.DBusWriter_u32(writer, config.nodeID)
	dbusload.DBusWriter_open(writer, .Array, "{sv}")
	dbusload.DBusWriter_entryU32(writer, "source_type", config.sourceType)
	dbusload.DBusWriter_open(writer, .DictEntry)
	dbusload.DBusWriter_string(writer, "size")
	dbusload.DBusWriter_open(writer, .Variant, "(ii)")
	dbusload.DBusWriter_open(writer, .Struct)
	dbusload.DBusWriter_i32(writer, config.width)
	dbusload.DBusWriter_i32(writer, config.height)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	dbusload.DBusWriter_close(writer)
	sync.mutex_lock(&mock.mutex)
	persist := mock.record.hasPersistMode && mock.record.persistMode != 0
	if persist {
		mock.record.tokensIssued += 1
	}
	issued := mock.record.tokensIssued
	sync.mutex_unlock(&mock.mutex)
	if persist {
		token: [64]u8
		dbusload.DBusWriter_entryString(
			writer,
			"restore_token",
			fmt.bprintf(token[:], "token-%d", issued),
		)
	}
}

// Reads SelectSources' a{sv} options into the record.
@(private)
recordSelect :: proc(mock: ^Mock, options: ^dbusload.DBusMessageIter) {
	dbus := &mock.dbus
	record := &mock.record
	sync.mutex_lock(&mock.mutex)
	defer sync.mutex_unlock(&mock.mutex)
	record.hasMultiple = false
	record.hasCursorMode = false
	record.hasPersistMode = false
	record.restoreTokenLength = 0
	value: dbusload.DBusMessageIter
	entries := options^
	if dbusload.dbusFindEntry(dbus, &entries, "types", &value) {
		record.types, _ = dbusload.dbusReadU32(dbus, &value)
	}
	entries = options^
	if dbusload.dbusFindEntry(dbus, &entries, "multiple", &value) {
		record.multiple, record.hasMultiple = dbusload.dbusReadBool(dbus, &value)
	}
	entries = options^
	if dbusload.dbusFindEntry(dbus, &entries, "cursor_mode", &value) {
		record.cursorMode, record.hasCursorMode = dbusload.dbusReadU32(dbus, &value)
	}
	entries = options^
	if dbusload.dbusFindEntry(dbus, &entries, "persist_mode", &value) {
		record.persistMode, record.hasPersistMode = dbusload.dbusReadU32(dbus, &value)
	}
	entries = options^
	if dbusload.dbusFindEntry(dbus, &entries, "restore_token", &value) {
		if token, ok := dbusload.dbusReadString(dbus, &value); ok {
			record.restoreTokenLength = copy(record.restoreToken[:], token)
		}
	}
}

@(private)
count :: proc(mock: ^Mock, field: ^int) {
	sync.mutex_lock(&mock.mutex)
	field^ += 1
	sync.mutex_unlock(&mock.mutex)
}

@(private)
handleCall :: proc(mock: ^Mock, call: ^dbusload.DBusMessage) {
	dbus := &mock.dbus
	config := &mock.config
	iface := string(dbus.message_get_interface(call))
	member := string(dbus.message_get_member(call))
	path := string(dbus.message_get_path(call))
	_ = dbusload.cstringIn(mock.client[:], string(dbus.message_get_sender(call)))
	args: dbusload.DBusMessageIter
	hasArgs := dbus.message_iter_init(call, &args)
	pathBuffer: [TEXT_BYTES]u8
	switch {
	case iface == DBUS_PROPERTIES && member == "Get":
		name := ""
		if hasArgs && dbus.message_iter_next(&args) {
			name, _ = dbusload.dbusReadString(dbus, &args)
		}
		value: u32
		switch name {
		case "version":
			value = config.version
		case "AvailableSourceTypes":
			value = config.sourceTypes
		case "AvailableCursorModes":
			value = config.cursorModes
		case:
			replyError(mock, call, "org.freedesktop.DBus.Error.UnknownProperty", "No such property")
			return
		}
		if config.version == 0 {
			replyError(
				mock,
				call,
				"org.freedesktop.DBus.Error.UnknownInterface",
				"No such interface",
			)
			return
		}
		reply := dbus.message_new_method_return(call)
		writer := dbusload.dbusWriter(dbus, reply)
		dbusload.DBusWriter_open(&writer, .Variant, "u")
		dbusload.DBusWriter_u32(&writer, value)
		dbusload.DBusWriter_close(&writer)
		_ = dbus.connection_send(mock.connection, reply, nil)
		dbus.message_unref(reply)
	case iface == PORTAL_SCREENCAST && member == "CreateSession":
		count(mock, &mock.record.createCalls)
		token := "haychat"
		if hasArgs {
			value: dbusload.DBusMessageIter
			if dbusload.dbusFindEntry(dbus, &args, "session_handle_token", &value) {
				token, _ = dbusload.dbusReadString(dbus, &value)
			}
		}
		sync.mutex_lock(&mock.mutex)
		mock.sessionLen = len(
			fmt.bprintf(mock.session[:], "/org/freedesktop/portal/desktop/session/1_1/%s", token),
		)
		sync.mutex_unlock(&mock.mutex)
		respond(
			mock,
			call,
			nextRequestPath(mock, pathBuffer[:]),
			config.createResponse,
			writeSession,
		)
	case iface == PORTAL_SCREENCAST && member == "SelectSources":
		count(mock, &mock.record.selectCalls)
		if hasArgs && dbus.message_iter_next(&args) {
			recordSelect(mock, &args)
		}
		respond(mock, call, nextRequestPath(mock, pathBuffer[:]), config.selectResponse, nil)
	case iface == PORTAL_SCREENCAST && member == "Start":
		count(mock, &mock.record.startCalls)
		requestPath := nextRequestPath(mock, pathBuffer[:])
		if config.holdStart {
			reply := dbus.message_new_method_return(call)
			writer := dbusload.dbusWriter(dbus, reply)
			dbusload.DBusWriter_string(&writer, requestPath, .ObjectPath)
			_ = dbus.connection_send(mock.connection, reply, nil)
			dbus.message_unref(reply)
			sync.mutex_lock(&mock.mutex)
			mock.heldPathLen = copy(mock.heldPath[:], requestPath)
			sync.mutex_unlock(&mock.mutex)
			// Kept until released or closed: the reply's sender is needed for the signal.
			mock.heldCall = call
			_ = dbus.message_ref(call)
			return
		}
		respond(mock, call, requestPath, config.startResponse, writeStart)
	case iface == PORTAL_SCREENCAST && member == "OpenPipeWireRemote":
		count(mock, &mock.record.openRemoteCalls)
		if config.refuseRemote {
			replyError(mock, call, "org.freedesktop.portal.Error.Failed", "No remote")
			return
		}
		fd, ok := openRemote(mock)
		if !ok {
			replyError(mock, call, "org.freedesktop.portal.Error.Failed", "Cannot reach PipeWire")
			return
		}
		reply := dbus.message_new_method_return(call)
		writer := dbusload.dbusWriter(dbus, reply)
		dbusload.DBusWriter_unixFD(&writer, fd)
		_ = dbus.connection_send(mock.connection, reply, nil)
		dbus.message_unref(reply)
		if len(config.remotePath) > 0 {
			// libdbus sent a duplicate; the PipeWire connection is the client's now.
			_ = linux.close(linux.Fd(fd))
		}
	case iface == PORTAL_SESSION && member == "Close":
		count(mock, &mock.record.sessionCloseCalls)
		replyEmpty(mock, call)
	case iface == PORTAL_REQUEST && member == "Close":
		count(mock, &mock.record.requestCloseCalls)
		sync.mutex_lock(&mock.mutex)
		if string(mock.heldPath[:mock.heldPathLen]) == path {
			mock.heldPathLen = 0
		}
		sync.mutex_unlock(&mock.mutex)
		replyEmpty(mock, call)
	case:
		replyEmpty(mock, call)
	}
}

@(private)
answerHeldStart :: proc(mock: ^Mock) {
	sync.mutex_lock(&mock.mutex)
	pathBuffer := mock.heldPath
	path := string(pathBuffer[:mock.heldPathLen])
	mock.heldPathLen = 0
	sync.mutex_unlock(&mock.mutex)
	if mock.heldCall == nil {
		return
	}
	if len(path) > 0 {
		sendResponse(
			mock,
			mock.dbus.message_get_sender(mock.heldCall),
			path,
			mock.config.startResponse,
			writeStart,
		)
	}
	mock.dbus.message_unref(mock.heldCall)
	mock.heldCall = nil
}

@(private)
emitSessionClosed :: proc(mock: ^Mock) {
	dbus := &mock.dbus
	sync.mutex_lock(&mock.mutex)
	session := mock.session
	sessionLen := mock.sessionLen
	sync.mutex_unlock(&mock.mutex)
	if sessionLen == 0 {
		return
	}
	pathBuffer: [TEXT_BYTES]u8
	signal := dbus.message_new_signal(
		dbusload.cstringIn(pathBuffer[:], string(session[:sessionLen])),
		PORTAL_SESSION,
		"Closed",
	)
	_ = dbus.message_set_destination(signal, cstring(raw_data(mock.client[:])))
	writer := dbusload.dbusWriter(dbus, signal)
	dbusload.DBusWriter_open(&writer, .Array, "{sv}")
	dbusload.DBusWriter_close(&writer)
	_ = dbus.connection_send(mock.connection, signal, nil)
	dbus.connection_flush(mock.connection)
	dbus.message_unref(signal)
}

// A socket for OpenPipeWireRemote: connected to remotePath, or one end of a socket pair
// (the other end kept until stop).
@(private)
openRemote :: proc(mock: ^Mock) -> (i32, bool) {
	if len(mock.config.remotePath) > 0 {
		fd, socketErr := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
		if socketErr != .NONE {
			return -1, false
		}
		address: linux.Sock_Addr_Un
		address.sun_family = .UNIX
		if len(mock.config.remotePath) >= len(address.sun_path) {
			_ = linux.close(fd)
			return -1, false
		}
		copy(address.sun_path[:], mock.config.remotePath)
		if linux.connect(fd, &address) != .NONE {
			_ = linux.close(fd)
			return -1, false
		}
		return i32(fd), true
	}
	if mock.peerCount + 2 > len(mock.peers) {
		return -1, false
	}
	pair: [2]linux.Fd
	if linux.socketpair(.UNIX, .STREAM, .HOPOPT, &pair) != .NONE {
		return -1, false
	}
	mock.peers[mock.peerCount] = i32(pair[1])
	mock.peerCount += 1
	// libdbus duplicates the end it sends; ours is closed in stop.
	mock.peers[mock.peerCount] = i32(pair[0])
	mock.peerCount += 1
	return i32(pair[0]), true
}
