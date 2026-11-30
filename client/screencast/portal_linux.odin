#+build linux
package screencast

// The XDG ScreenCast portal (org.freedesktop.portal.ScreenCast): CreateSession, SelectSources
// (a monitor or, where the desktop offers it, a window; one source; the cursor embedded in
// the picture when the portal can; persist_mode with a restore token, so the next share of
// the same source need not ask again), Start (the desktop shows its own picker and answers
// with the chosen stream's PipeWire node), then OpenPipeWireRemote (a socket to PipeWire,
// passed as a file descriptor). Each method answers with a Request object whose Response
// signal carries the result; the session lives until either side closes it, and the desktop's
// "stop sharing" control closes it with a Closed signal.
//
// portalOpen blocks until the user has chosen (or cancelled) in the desktop's dialog, so call
// it off the UI thread; PortalOptions.cancel gives up from another thread. A session's
// connection is then used by one thread at a time (PortalSession_poll on the capture thread).

import "core:sync"
import "../dbusload"

PORTAL_BUS_NAME :: "org.freedesktop.portal.Desktop"
PORTAL_OBJECT_PATH :: "/org/freedesktop/portal/desktop"
PORTAL_SCREENCAST :: "org.freedesktop.portal.ScreenCast"
PORTAL_REQUEST :: "org.freedesktop.portal.Request"
PORTAL_SESSION :: "org.freedesktop.portal.Session"
@(private)
DBUS_PROPERTIES :: "org.freedesktop.DBus.Properties"
@(private)
DBUS_LOCAL :: "org.freedesktop.DBus.Local"
// The portal's own method calls answer at once; only Requests wait for the user.
@(private)
PORTAL_CALL_TIMEOUT_MS :: 10_000
@(private)
PORTAL_PUMP_WAIT_MS :: 100
PORTAL_TEXT_BYTES :: 512

// The portal's source types (AvailableSourceTypes and SelectSources' types bits).
SourceType :: enum u32 {
	Monitor = 0,
	Window  = 1,
	Virtual = 2,
}
SourceTypes :: distinct bit_set[SourceType;u32]

// The portal's cursor modes (AvailableCursorModes, SelectSources' cursor_mode).
CursorMode :: enum u32 {
	Hidden   = 0,
	Embedded = 1,
	Metadata = 2,
}
CursorModes :: distinct bit_set[CursorMode;u32]

// SelectSources' persist_mode: 2 keeps the permission until it is revoked.
@(private)
PORTAL_PERSIST_UNTIL_REVOKED :: 2
// restore_token and persist_mode exist from ScreenCast version 4, cursor_mode from 2.
@(private)
PORTAL_VERSION_CURSOR :: 2
@(private)
PORTAL_VERSION_RESTORE :: 4

PortalOptions :: struct {
	// A dbus-daemon address (tests); empty is the session bus.
	busAddress:   string,
	// From the last share on this profile; empty asks the user.
	restoreToken: string,
	// Ask the desktop to remember the choice and hand out a new restore token.
	persist:      bool,
	// What the picker may offer; empty is monitors and windows (what the desktop has).
	sourceTypes:  SourceTypes,
	// Set (atomically) from another thread to give up while the desktop's dialog is open.
	cancel:       ^bool,
}

PortalStatus :: enum {
	Ok,
	// No libdbus, no session bus, or no ScreenCast portal on this desktop.
	Unavailable,
	// The user closed the desktop's dialog, or PortalOptions.cancel was set.
	Cancelled,
	Failed,
}

PortalSession :: struct {
	dbus:              dbusload.DBusSymbols,
	connection:        ^dbusload.DBusConnection,
	version:           u32,
	availableSources:  SourceTypes,
	availableCursors:  CursorModes,
	// What Start chose.
	nodeID:            u32,
	sourceType:        SourceType,
	// The stream's size as the portal reports it (0 when it does not).
	width:             int,
	height:            int,
	cursorEmbedded:    bool,
	// OpenPipeWireRemote's socket until PortalSession_takeFD hands it over (-1 then).
	fd:                i32,
	sessionBuffer:     [PORTAL_TEXT_BYTES]u8,
	sessionLength:     int,
	restoreBuffer:     [PORTAL_TEXT_BYTES]u8,
	restoreLength:     int,
	messageBuffer:     [PORTAL_TEXT_BYTES]u8,
	messageLength:     int,
	tokenCounter:      int,
	cancel:            ^bool,
	// The desktop closed the session (Closed), or the bus went away.
	closed:            bool,
	disconnected:      bool,
}

PortalSession_session :: proc(session: ^PortalSession) -> string {
	return string(session.sessionBuffer[:session.sessionLength])
}

// Why the last call failed, or how the session ended.
PortalSession_message :: proc(session: ^PortalSession) -> string {
	return string(session.messageBuffer[:session.messageLength])
}

// The restore token Start handed out (borrowed; empty when the desktop gave none). Save it
// and pass it as PortalOptions.restoreToken next time: tokens are single use.
PortalSession_restoreToken :: proc(session: ^PortalSession) -> string {
	return string(session.restoreBuffer[:session.restoreLength])
}

// Hands OpenPipeWireRemote's socket to the caller (who closes it, or passes it on).
PortalSession_takeFD :: proc(session: ^PortalSession) -> i32 {
	fd := session.fd
	session.fd = -1
	return fd
}

@(private)
PortalSession_fail :: proc(session: ^PortalSession, format: string, args: ..any) {
	session.messageLength = len(dbusload.bprint(session.messageBuffer[:], format, ..args))
}

@(private)
portalCancelled :: proc(session: ^PortalSession) -> bool {
	return session.cancel != nil && sync.atomic_load(session.cancel)
}

// PortalInfo: what the desktop's ScreenCast portal offers.
PortalInfo :: struct {
	available:        bool,
	version:          u32,
	availableSources: SourceTypes,
	availableCursors: CursorModes,
	// Why it is unavailable.
	messageBuffer:    [PORTAL_TEXT_BYTES]u8,
	messageLength:    int,
}

PortalInfo_message :: proc(info: ^PortalInfo) -> string {
	return string(info.messageBuffer[:info.messageLength])
}

// portalQuery asks whether the desktop has a ScreenCast portal and what it offers, without
// opening a session or showing anything (a few D-Bus round trips; the UI calls it once, not
// every frame).
portalQuery :: proc(busAddress: string = "") -> (info: PortalInfo) {
	session: PortalSession
	session.fd = -1
	defer portalClose(&session)
	if portalConnect(&session, busAddress) {
		info.available = true
		info.version = session.version
		info.availableSources = session.availableSources
		info.availableCursors = session.availableCursors
	} else {
		info.messageLength = copy(info.messageBuffer[:], PortalSession_message(&session))
	}
	return
}

// portalOpen runs the whole flow up to OpenPipeWireRemote. On Ok the session holds the node,
// the socket and (maybe) a new restore token; otherwise PortalSession_message says why. Close
// the session with portalClose in every case.
portalOpen :: proc(session: ^PortalSession, options: PortalOptions) -> PortalStatus {
	session^ = {}
	session.fd = -1
	session.cancel = options.cancel
	if !portalConnect(session, options.busAddress) {
		return .Unavailable
	}
	if status := portalCreateSession(session); status != .Ok {
		return status
	}
	if status := portalSelectSources(session, options); status != .Ok {
		return status
	}
	if status := portalStart(session); status != .Ok {
		return status
	}
	return portalOpenRemote(session)
}

// PortalSession_poll reads the bus for up to waitMS and reports whether the session is still
// open: false once the desktop closed it (the user stopped sharing from the system's control)
// or the bus went away; PortalSession_message then says which.
PortalSession_poll :: proc(session: ^PortalSession, waitMS: int) -> bool {
	if session.connection == nil || session.closed || session.disconnected {
		return false
	}
	_ = portalPump(session, "", waitMS)
	return !session.closed && !session.disconnected
}

// portalClose closes the session on the desktop (when it is still open), the connection and
// a socket nobody took. Safe on a failed or zero session and twice.
portalClose :: proc(session: ^PortalSession) {
	dbus := &session.dbus
	if session.connection != nil {
		if session.sessionLength > 0 && !session.closed && !session.disconnected {
			buffer: [PORTAL_TEXT_BYTES]u8
			path := dbusload.cstringIn(buffer[:], PortalSession_session(session))
			call := dbus.message_new_method_call(PORTAL_BUS_NAME, path, PORTAL_SESSION, "Close")
			if call != nil {
				_ = dbus.connection_send(session.connection, call, nil)
				dbus.connection_flush(session.connection)
				dbus.message_unref(call)
			}
		}
		dbusload.dbusCloseConnection(dbus, session.connection)
		session.connection = nil
	}
	closeFD(session.fd)
	session.fd = -1
	dbusload.dbusUnload(dbus)
}

// ── Flow ──────────────────────────────────────────────────────────

@(private)
portalConnect :: proc(session: ^PortalSession, busAddress: string) -> bool {
	dbus := &session.dbus
	if length, ok := dbusload.dbusLoad(dbus, session.messageBuffer[:]); !ok {
		session.messageLength = length
		return false
	}
	connection, length := dbusload.dbusOpen(dbus, busAddress, session.messageBuffer[:])
	if connection == nil {
		session.messageLength = length
		return false
	}
	session.connection = connection

	reason: [PORTAL_TEXT_BYTES]u8
	version, ok := portalPropertyU32(session, "version", reason[:])
	if !ok {
		text := string(reason[:cstringLength(reason[:])])
		PortalSession_fail(session, "this desktop has no screen sharing portal (%s)", text)
		return false
	}
	session.version = version
	sources, sourcesOK := portalPropertyU32(session, "AvailableSourceTypes", nil)
	session.availableSources = sourcesOK ? transmute(SourceTypes)sources : {.Monitor}
	if version >= PORTAL_VERSION_CURSOR {
		cursors, cursorsOK := portalPropertyU32(session, "AvailableCursorModes", nil)
		if cursorsOK {
			session.availableCursors = transmute(CursorModes)cursors
		}
	}

	matchError: dbusload.DBusError
	dbus.error_init(&matchError)
	defer dbus.error_free(&matchError)
	dbus.bus_add_match(
		session.connection,
		"type='signal',interface='" + PORTAL_REQUEST + "',member='Response'",
		&matchError,
	)
	dbus.bus_add_match(
		session.connection,
		"type='signal',interface='" + PORTAL_SESSION + "',member='Closed'",
		&matchError,
	)
	if dbus.error_is_set(&matchError) {
		PortalSession_fail(session, "cannot watch the portal (%s)", string(matchError.message))
		return false
	}
	return true
}

// One u32 property of the ScreenCast interface. On a D-Bus error the message goes,
// NUL-terminated, into errorText when it is given.
@(private)
portalPropertyU32 :: proc(
	session: ^PortalSession,
	name: string,
	errorText: []u8,
) -> (
	u32,
	bool,
) {
	dbus := &session.dbus
	get := dbus.message_new_method_call(PORTAL_BUS_NAME, PORTAL_OBJECT_PATH, DBUS_PROPERTIES, "Get")
	if get == nil {
		_ = dbusload.cstringIn(errorText, "out of memory")
		return 0, false
	}
	defer dbus.message_unref(get)
	writer := dbusload.dbusWriter(dbus, get)
	dbusload.DBusWriter_string(&writer, PORTAL_SCREENCAST)
	dbusload.DBusWriter_string(&writer, name)
	if !writer.ok {
		_ = dbusload.cstringIn(errorText, "out of memory")
		return 0, false
	}
	reply := portalCall(session, get, errorText)
	if reply == nil {
		return 0, false
	}
	defer dbus.message_unref(reply)
	args, variant: dbusload.DBusMessageIter
	if !dbus.message_iter_init(reply, &args) || dbus.message_iter_get_arg_type(&args) != .Variant {
		_ = dbusload.cstringIn(errorText, "unexpected reply")
		return 0, false
	}
	dbus.message_iter_recurse(&args, &variant)
	value, ok := dbusload.dbusReadU32(dbus, &variant)
	if !ok {
		_ = dbusload.cstringIn(errorText, "unexpected reply")
	}
	return value, ok
}

// Sends a method call and waits for its reply (owned by the caller).
@(private)
portalCall :: proc(
	session: ^PortalSession,
	call: ^dbusload.DBusMessage,
	errorText: []u8,
) -> ^dbusload.DBusMessage {
	dbus := &session.dbus
	error: dbusload.DBusError
	dbus.error_init(&error)
	defer dbus.error_free(&error)
	reply := dbus.connection_send_with_reply_and_block(
		session.connection,
		call,
		PORTAL_CALL_TIMEOUT_MS,
		&error,
	)
	if reply == nil && errorText != nil {
		text := string(error.message) if dbus.error_is_set(&error) else "no reply"
		_ = dbusload.cstringIn(errorText, text)
	}
	return reply
}

@(private)
portalNextToken :: proc(session: ^PortalSession, buffer: []u8) -> string {
	session.tokenCounter += 1
	return dbusload.bprint(buffer, "haychat_screen_%d", session.tokenCounter)
}

@(private)
portalNewCall :: proc(
	session: ^PortalSession,
	method: cstring,
) -> (
	^dbusload.DBusMessage,
	dbusload.DBusWriter,
) {
	dbus := &session.dbus
	call := dbus.message_new_method_call(
		PORTAL_BUS_NAME,
		PORTAL_OBJECT_PATH,
		PORTAL_SCREENCAST,
		method,
	)
	if call == nil {
		return nil, {}
	}
	return call, dbusload.dbusWriter(dbus, call)
}

@(private)
portalCreateSession :: proc(session: ^PortalSession) -> PortalStatus {
	dbus := &session.dbus
	call, writer := portalNewCall(session, "CreateSession")
	if call == nil {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	defer dbus.message_unref(call)
	token, sessionToken: [64]u8
	dbusload.DBusWriter_open(&writer, .Array, "{sv}")
	dbusload.DBusWriter_entryString(&writer, "handle_token", portalNextToken(session, token[:]))
	dbusload.DBusWriter_entryString(
		&writer,
		"session_handle_token",
		portalNextToken(session, sessionToken[:]),
	)
	dbusload.DBusWriter_close(&writer)
	if !writer.ok {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	response, status := portalRequest(session, call, "CreateSession")
	if status != .Ok {
		return status
	}
	defer dbus.message_unref(response)
	results, value: dbusload.DBusMessageIter
	portalResponseResults(session, response, &results)
	if dbusload.dbusFindEntry(dbus, &results, "session_handle", &value) {
		if path, ok := dbusload.dbusReadString(dbus, &value); ok {
			session.sessionLength = copy(session.sessionBuffer[:], path)
		}
	}
	if session.sessionLength == 0 {
		PortalSession_fail(session, "the screen sharing portal returned no session")
		return .Failed
	}
	return .Ok
}

@(private)
portalSelectSources :: proc(session: ^PortalSession, options: PortalOptions) -> PortalStatus {
	dbus := &session.dbus
	call, writer := portalNewCall(session, "SelectSources")
	if call == nil {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	defer dbus.message_unref(call)
	wanted := options.sourceTypes
	if wanted == {} {
		wanted = {.Monitor, .Window}
	}
	types := wanted & session.availableSources
	if types == {} {
		types = {.Monitor}
	}
	token: [64]u8
	dbusload.DBusWriter_string(&writer, PortalSession_session(session), .ObjectPath)
	dbusload.DBusWriter_open(&writer, .Array, "{sv}")
	dbusload.DBusWriter_entryString(&writer, "handle_token", portalNextToken(session, token[:]))
	dbusload.DBusWriter_entryU32(&writer, "types", transmute(u32)types)
	dbusload.DBusWriter_entryBool(&writer, "multiple", false)
	if session.version >= PORTAL_VERSION_CURSOR && .Embedded in session.availableCursors {
		dbusload.DBusWriter_entryU32(&writer, "cursor_mode", transmute(u32)CursorModes{.Embedded})
		session.cursorEmbedded = true
	}
	if session.version >= PORTAL_VERSION_RESTORE {
		if options.persist {
			dbusload.DBusWriter_entryU32(&writer, "persist_mode", PORTAL_PERSIST_UNTIL_REVOKED)
		}
		if len(options.restoreToken) > 0 {
			dbusload.DBusWriter_entryString(&writer, "restore_token", options.restoreToken)
		}
	}
	dbusload.DBusWriter_close(&writer)
	if !writer.ok {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	response, status := portalRequest(session, call, "SelectSources")
	if status != .Ok {
		return status
	}
	dbus.message_unref(response)
	return .Ok
}

@(private)
portalStart :: proc(session: ^PortalSession) -> PortalStatus {
	dbus := &session.dbus
	call, writer := portalNewCall(session, "Start")
	if call == nil {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	defer dbus.message_unref(call)
	token: [64]u8
	dbusload.DBusWriter_string(&writer, PortalSession_session(session), .ObjectPath)
	dbusload.DBusWriter_string(&writer, "") // parent window: none
	dbusload.DBusWriter_open(&writer, .Array, "{sv}")
	dbusload.DBusWriter_entryString(&writer, "handle_token", portalNextToken(session, token[:]))
	dbusload.DBusWriter_close(&writer)
	if !writer.ok {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	response, status := portalRequest(session, call, "Start")
	if status != .Ok {
		return status
	}
	defer dbus.message_unref(response)
	results, value: dbusload.DBusMessageIter
	portalResponseResults(session, response, &results)
	found := false
	if dbusload.dbusFindEntry(dbus, &results, "streams", &value) {
		found = portalReadFirstStream(session, &value)
	}
	if !found {
		PortalSession_fail(session, "the screen sharing portal started no stream")
		return .Failed
	}
	portalResponseResults(session, response, &results)
	if dbusload.dbusFindEntry(dbus, &results, "restore_token", &value) {
		if token, ok := dbusload.dbusReadString(dbus, &value); ok {
			session.restoreLength = copy(session.restoreBuffer[:], token)
		}
	}
	return .Ok
}

// Reads the first (and only: multiple is false) entry of Start's streams a(ua{sv}).
@(private)
portalReadFirstStream :: proc(session: ^PortalSession, list: ^dbusload.DBusMessageIter) -> bool {
	dbus := &session.dbus
	if dbus.message_iter_get_arg_type(list) != .Array {
		return false
	}
	items, item: dbusload.DBusMessageIter
	dbus.message_iter_recurse(list, &items)
	if dbus.message_iter_get_arg_type(&items) != .Struct {
		return false
	}
	dbus.message_iter_recurse(&items, &item)
	nodeID, ok := dbusload.dbusReadU32(dbus, &item)
	if !ok || !dbus.message_iter_next(&item) {
		return false
	}
	session.nodeID = nodeID
	session.sourceType = .Monitor
	properties: dbusload.DBusMessageIter
	properties = item
	value: dbusload.DBusMessageIter
	if dbusload.dbusFindEntry(dbus, &properties, "source_type", &value) {
		if type, typeOK := dbusload.dbusReadU32(dbus, &value); typeOK {
			switch type {
			case 2:
				session.sourceType = .Window
			case 4:
				session.sourceType = .Virtual
			}
		}
	}
	properties = item
	if dbusload.dbusFindEntry(dbus, &properties, "size", &value) &&
	   dbus.message_iter_get_arg_type(&value) == .Struct {
		size: dbusload.DBusMessageIter
		dbus.message_iter_recurse(&value, &size)
		width, widthOK := dbusload.dbusReadI32(dbus, &size)
		height: i32
		heightOK := false
		if widthOK && dbus.message_iter_next(&size) {
			height, heightOK = dbusload.dbusReadI32(dbus, &size)
		}
		if widthOK && heightOK && width > 0 && height > 0 {
			session.width = int(width)
			session.height = int(height)
		}
	}
	return true
}

@(private)
portalOpenRemote :: proc(session: ^PortalSession) -> PortalStatus {
	dbus := &session.dbus
	call, writer := portalNewCall(session, "OpenPipeWireRemote")
	if call == nil {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	defer dbus.message_unref(call)
	dbusload.DBusWriter_string(&writer, PortalSession_session(session), .ObjectPath)
	dbusload.DBusWriter_open(&writer, .Array, "{sv}")
	dbusload.DBusWriter_close(&writer)
	if !writer.ok {
		PortalSession_fail(session, "out of memory")
		return .Failed
	}
	errorText: [PORTAL_TEXT_BYTES]u8
	reply := portalCall(session, call, errorText[:])
	if reply == nil {
		text := string(errorText[:cstringLength(errorText[:])])
		PortalSession_fail(session, "OpenPipeWireRemote failed (%s)", text)
		return .Failed
	}
	defer dbus.message_unref(reply)
	args: dbusload.DBusMessageIter
	fd: i32 = -1
	ok := false
	if dbus.message_iter_init(reply, &args) {
		fd, ok = dbusload.dbusReadUnixFD(dbus, &args)
	}
	if !ok || fd < 0 {
		PortalSession_fail(session, "the screen sharing portal passed no PipeWire connection")
		return .Failed
	}
	session.fd = fd
	return .Ok
}

// Sends a portal method that answers with a Request handle and waits for that request's
// Response signal (owned by the caller). A refused call, a failed response, a closed bus or
// session fail; a cancelled response (or PortalOptions.cancel) is Cancelled.
@(private)
portalRequest :: proc(
	session: ^PortalSession,
	call: ^dbusload.DBusMessage,
	method: string,
) -> (
	response: ^dbusload.DBusMessage,
	status: PortalStatus,
) {
	dbus := &session.dbus
	if portalCancelled(session) {
		PortalSession_fail(session, "the screen share was cancelled")
		return nil, .Cancelled
	}
	errorText: [PORTAL_TEXT_BYTES]u8
	reply := portalCall(session, call, errorText[:])
	if reply == nil {
		text := string(errorText[:cstringLength(errorText[:])])
		PortalSession_fail(session, "%s failed (%s)", method, text)
		return nil, .Failed
	}
	pathBuffer: [PORTAL_TEXT_BYTES]u8
	pathLength := 0
	args: dbusload.DBusMessageIter
	if dbus.message_iter_init(reply, &args) {
		if path, ok := dbusload.dbusReadString(dbus, &args); ok {
			pathLength = copy(pathBuffer[:], path)
		}
	}
	dbus.message_unref(reply)
	if pathLength == 0 {
		PortalSession_fail(session, "%s returned no request", method)
		return nil, .Failed
	}
	path := string(pathBuffer[:pathLength])
	for {
		response = portalPump(session, path, PORTAL_PUMP_WAIT_MS)
		if response != nil {
			break
		}
		if session.disconnected {
			PortalSession_fail(session, "the desktop portal connection closed")
			return nil, .Failed
		}
		if session.closed {
			PortalSession_fail(session, "the desktop closed the screen sharing session")
			return nil, .Failed
		}
		if portalCancelled(session) {
			// Closes the desktop's dialog; portalClose then closes the session.
			cPath: [PORTAL_TEXT_BYTES]u8
			close := dbus.message_new_method_call(
				PORTAL_BUS_NAME,
				dbusload.cstringIn(cPath[:], path),
				PORTAL_REQUEST,
				"Close",
			)
			if close != nil {
				_ = dbus.connection_send(session.connection, close, nil)
				dbus.connection_flush(session.connection)
				dbus.message_unref(close)
			}
			PortalSession_fail(session, "the screen share was cancelled")
			return nil, .Cancelled
		}
	}
	code := u32(2)
	if dbus.message_iter_init(response, &args) {
		code, _ = dbusload.dbusReadU32(dbus, &args)
	}
	switch code {
	case 0:
		return response, .Ok
	case 1:
		dbus.message_unref(response)
		PortalSession_fail(session, "the screen share was cancelled")
		return nil, .Cancelled
	}
	dbus.message_unref(response)
	PortalSession_fail(session, "the desktop refused %s", method)
	return nil, .Failed
}

// Points results at a Response signal's a{sv}.
@(private)
portalResponseResults :: proc(
	session: ^PortalSession,
	response: ^dbusload.DBusMessage,
	results: ^dbusload.DBusMessageIter,
) {
	if session.dbus.message_iter_init(response, results) {
		_ = session.dbus.message_iter_next(results)
	}
}

// Reads the bus for up to waitMS once and handles every queued message: the session's Closed
// signal and the disconnect. With waitPath set it returns the Response signal on that path
// when it is among them.
@(private)
portalPump :: proc(
	session: ^PortalSession,
	waitPath: string,
	waitMS: int,
) -> ^dbusload.DBusMessage {
	dbus := &session.dbus
	if session.disconnected {
		return nil
	}
	if !dbus.connection_read_write(session.connection, i32(max(waitMS, 0))) {
		session.disconnected = true
		PortalSession_fail(session, "the desktop portal connection closed")
		return nil
	}
	for {
		message := dbus.connection_pop_message(session.connection)
		if message == nil {
			return nil
		}
		if len(waitPath) > 0 &&
		   dbusload.dbusMessageIs(
			   dbus,
			   message,
			   dbusload.DBUS_MESSAGE_TYPE_SIGNAL,
			   PORTAL_REQUEST,
			   "Response",
		   ) &&
		   string(dbus.message_get_path(message)) == waitPath {
			return message
		}
		portalHandleMessage(session, message)
		dbus.message_unref(message)
	}
}

@(private)
portalHandleMessage :: proc(session: ^PortalSession, message: ^dbusload.DBusMessage) {
	dbus := &session.dbus
	if dbusload.dbusMessageIs(
		dbus,
		message,
		dbusload.DBUS_MESSAGE_TYPE_SIGNAL,
		DBUS_LOCAL,
		"Disconnected",
	) {
		session.disconnected = true
		PortalSession_fail(session, "the desktop portal connection closed")
		return
	}
	if session.sessionLength > 0 &&
	   dbusload.dbusMessageIs(
		   dbus,
		   message,
		   dbusload.DBUS_MESSAGE_TYPE_SIGNAL,
		   PORTAL_SESSION,
		   "Closed",
	   ) &&
	   string(dbus.message_get_path(message)) == PortalSession_session(session) {
		session.closed = true
		PortalSession_fail(session, "the screen share was stopped from the desktop")
	}
}
