#+build linux
package hotkey

// Wayland: the XDG GlobalShortcuts portal. A Wayland client cannot read keys sent to another
// window, so the desktop owns the shortcut: on the first arm the monitor registers the app
// ID, creates a portal session and binds one shortcut, proposing the configured key as its
// preferred trigger. The desktop asks the user to accept it (or choose another) and then
// sends Activated and Deactivated signals for press and release. The session lives as long
// as the monitor, so the dialog appears once per run at most; the desktop remembers the
// choice for the app ID. Disarming only makes the monitor ignore the signals.
//
// No bus and no portal can hold the thread: every wait ends within dbusload.DBUS_STEP once the
// monitor stops (#368). Until then it waits as long as they take, so a desktop that answers late,
// as one can that has just started, still gives push-to-talk its shortcut; meanwhile the status
// says that there is no answer.

import "core:sync"
import "core:time"

@(private)
PORTAL_BUS_NAME :: "org.freedesktop.portal.Desktop"
@(private)
PORTAL_OBJECT_PATH :: "/org/freedesktop/portal/desktop"
@(private)
PORTAL_SHORTCUTS :: "org.freedesktop.portal.GlobalShortcuts"
@(private)
PORTAL_REQUEST :: "org.freedesktop.portal.Request"
@(private)
PORTAL_SESSION :: "org.freedesktop.portal.Session"
@(private)
PORTAL_REGISTRY :: "org.freedesktop.host.portal.Registry"
@(private)
DBUS_PROPERTIES :: "org.freedesktop.DBus.Properties"
// The same ID as SDL_SetAppMetadata in app.odin; the desktop keys the shortcut by it.
PORTAL_APP_ID :: "chat.haychat.client"
PORTAL_SHORTCUT_ID :: "push-to-talk"
PORTAL_SHORTCUT_DESCRIPTION :: "HayChat push-to-talk"
// How long the desktop may take before the status says that it does not answer.
PORTAL_PATIENCE :: 10 * time.Second
// How long the portal may take to answer who we are, which nothing depends on. Short, because
// PORTAL_PATIENCE begins again with the call after it.
@(private)
PORTAL_REGISTER_LIMIT :: 1 * time.Second
// How long one pass of the signal loop waits for the bus before it checks the owner's flags.
@(private)
PORTAL_PUMP_WAIT :: 100 * time.Millisecond

@(private)
PortalClient :: struct {
	bus:           DBusClient,
	monitor:       ^Monitor,
	// What the status says that is being done, and whether it says instead that the desktop does
	// not answer.
	step:          string,
	slow:          bool,
	version:       u32,
	sessionBuffer: [REPORT_TEXT_BYTES]u8,
	sessionLength: int,
	tokenCounter:  int,
}

@(private)
PortalClient_session :: proc(client: ^PortalClient) -> string {
	return string(client.sessionBuffer[:client.sessionLength])
}

@(private)
portalStep :: proc(client: ^PortalClient, step: string) {
	client.step = step
	setStatus(client.monitor, .Starting, "%s", step)
}

// DBusClient.slow: an answer takes long. The wait goes on.
@(private)
portalIsSlow :: proc(data: rawptr) {
	client := (^PortalClient)(data)
	client.slow = true
	setStatus(client.monitor, .Unavailable, "the desktop has not answered yet")
}

// After every wait: back to the step when the answer came after all.
@(private)
portalWaited :: proc(client: ^PortalClient, answered: bool) {
	if client.slow && answered {
		portalStep(client, client.step)
	}
	client.slow = false
}

@(private)
portalRun :: proc(monitor: ^Monitor) {
	setStatus(monitor, .Idle)
	for !isStopping(monitor) && !isArmed(monitor) {
		waitForOwner(monitor, IDLE_WAIT)
	}
	if isStopping(monitor) {
		return
	}
	client := PortalClient {
		monitor = monitor,
	}
	client.bus.cancel = &monitor.stopping
	client.bus.slow = portalIsSlow
	client.bus.slowData = &client
	client.bus.slowAfter = monitor.options.patience
	if client.bus.slowAfter <= 0 {
		client.bus.slowAfter = PORTAL_PATIENCE
	}
	defer portalClose(&client)
	message: [REPORT_TEXT_BYTES]u8
	portalStep(&client, "connecting to the desktop portal")
	length, ok := portalConnect(&client, monitor, message[:])
	if ok {
		portalStep(&client, "starting a shortcut session")
		length, ok = portalCreateSession(&client, monitor, message[:])
	}
	if ok {
		portalStep(&client, "waiting for the desktop to accept the shortcut")
		length, ok = portalBindShortcut(&client, monitor, message[:])
	}
	if !ok {
		if !isStopping(monitor) {
			setStatus(monitor, .Unavailable, "%s", string(message[:length]))
		}
		for !isStopping(monitor) {
			waitForOwner(monitor, IDLE_WAIT)
		}
		return
	}
	setStatus(monitor, .Active)
	for !isStopping(monitor) && !client.bus.disconnected {
		if !isArmed(monitor) {
			setHeld(monitor, false)
		}
		if sync.atomic_exchange(&monitor.configureWanted, false) {
			portalConfigure(&client)
		}
		_ = portalPump(&client, monitor, "")
	}
	setHeld(monitor, false)
	if client.bus.disconnected && !isStopping(monitor) {
		setStatus(monitor, .Unavailable, "the desktop portal connection closed")
		for !isStopping(monitor) {
			waitForOwner(monitor, IDLE_WAIT)
		}
	}
}

@(private)
portalConnect :: proc(client: ^PortalClient, monitor: ^Monitor, message: []u8) -> (int, bool) {
	length, connected := DBusClient_open(&client.bus, monitor.options.busAddress, 0, message)
	portalWaited(client, connected)
	if !connected {
		return length, false
	}
	dbus := &client.bus.symbols

	// A host (unsandboxed) app tells the portal its app ID first, so the desktop can name it
	// and remember the shortcut. Portals older than 1.19 lack the registry; that is fine, and so
	// is no answer: what follows reaches the portal after it.
	if register := dbus.message_new_method_call(
		PORTAL_BUS_NAME,
		PORTAL_OBJECT_PATH,
		PORTAL_REGISTRY,
		"Register",
	); register != nil {
		writer := dbusWriter(dbus, register)
		DBusWriter_string(&writer, PORTAL_APP_ID)
		DBusWriter_open(&writer, .Array, "{sv}")
		DBusWriter_close(&writer)
		if writer.ok {
			reply := portalCall(client, register, nil, PORTAL_REGISTER_LIMIT)
			if reply != nil {
				dbus.message_unref(reply)
			}
		}
		dbus.message_unref(register)
	}

	reason: [REPORT_TEXT_BYTES]u8
	version, versionOK := portalVersion(client, reason[:])
	if !versionOK {
		text := string(reason[:cstringLength(reason[:])])
		return len(bprint(message, "this desktop has no GlobalShortcuts portal (%s)", text)),
			false
	}
	client.version = version

	RULES :: [?]string {
		"type='signal',interface='" + PORTAL_REQUEST + "',member='Response'",
		"type='signal',interface='" + PORTAL_SHORTCUTS + "'",
	}
	for rule in RULES {
		watched := DBusClient_addMatch(&client.bus, rule, 0, reason[:])
		portalWaited(client, watched)
		if !watched {
			text := string(reason[:cstringLength(reason[:])])
			return len(bprint(message, "cannot watch the portal (%s)", text)), false
		}
	}
	return 0, true
}

// The GlobalShortcuts interface's version property. Leaves the D-Bus error, NUL-terminated,
// in message when the interface is missing.
@(private)
portalVersion :: proc(client: ^PortalClient, message: []u8) -> (u32, bool) {
	dbus := &client.bus.symbols
	get := dbus.message_new_method_call(PORTAL_BUS_NAME, PORTAL_OBJECT_PATH, DBUS_PROPERTIES, "Get")
	if get == nil {
		_ = cstringIn(message, "out of memory")
		return 0, false
	}
	defer dbus.message_unref(get)
	writer := dbusWriter(dbus, get)
	DBusWriter_string(&writer, PORTAL_SHORTCUTS)
	DBusWriter_string(&writer, "version")
	if !writer.ok {
		_ = cstringIn(message, "out of memory")
		return 0, false
	}
	reply := portalCall(client, get, message)
	if reply == nil {
		return 0, false
	}
	defer dbus.message_unref(reply)
	args, variant: DBusMessageIter
	if !dbus.message_iter_init(reply, &args) || dbus.message_iter_get_arg_type(&args) != .Variant {
		_ = cstringIn(message, "unexpected reply")
		return 0, false
	}
	dbus.message_iter_recurse(&args, &variant)
	version, ok := dbusReadU32(dbus, &variant)
	if !ok {
		_ = cstringIn(message, "unexpected reply")
	}
	return version, ok
}

// Sends a method call and waits for its reply (owned by the caller), without a limit unless one is
// given. On an error the D-Bus message goes NUL-terminated into errorText when it is given.
@(private)
portalCall :: proc(
	client: ^PortalClient,
	call: ^DBusMessage,
	errorText: []u8,
	limit := time.Duration(0),
) -> ^DBusMessage {
	reply := DBusClient_call(&client.bus, call, limit, errorText)
	portalWaited(client, reply != nil)
	return reply
}

@(private)
portalNextToken :: proc(client: ^PortalClient, buffer: []u8) -> string {
	client.tokenCounter += 1
	return bprint(buffer, "haychat_%d", client.tokenCounter)
}

// Reads the object path a portal method returns (the Request handle) into buffer.
@(private)
portalReadRequestPath :: proc(
	client: ^PortalClient,
	reply: ^DBusMessage,
	buffer: []u8,
) -> (string, bool) {
	args: DBusMessageIter
	if !client.bus.symbols.message_iter_init(reply, &args) {
		return "", false
	}
	path, ok := dbusReadString(&client.bus.symbols, &args)
	if !ok {
		return "", false
	}
	return string(buffer[:copy(buffer, path)]), true
}

@(private)
portalCreateSession :: proc(
	client: ^PortalClient,
	monitor: ^Monitor,
	message: []u8,
) -> (int, bool) {
	dbus := &client.bus.symbols
	call := dbus.message_new_method_call(
		PORTAL_BUS_NAME,
		PORTAL_OBJECT_PATH,
		PORTAL_SHORTCUTS,
		"CreateSession",
	)
	if call == nil {
		return len(bprint(message, "out of memory")), false
	}
	defer dbus.message_unref(call)
	tokenBuffer: [64]u8
	writer := dbusWriter(dbus, call)
	DBusWriter_open(&writer, .Array, "{sv}")
	DBusWriter_entryString(&writer, "handle_token", portalNextToken(client, tokenBuffer[:]))
	DBusWriter_entryString(&writer, "session_handle_token", "haychat")
	DBusWriter_close(&writer)
	if !writer.ok {
		return len(bprint(message, "out of memory")), false
	}
	response, length, ok := portalRequest(client, monitor, call, "CreateSession", message)
	if !ok {
		return length, false
	}
	defer dbus.message_unref(response)
	results: DBusMessageIter
	portalResponseResults(client, response, &results)
	value: DBusMessageIter
	if dbusFindEntry(dbus, &results, "session_handle", &value) {
		if session, found := dbusReadString(dbus, &value); found {
			client.sessionLength = copy(client.sessionBuffer[:], session)
		}
	}
	if client.sessionLength == 0 {
		return len(bprint(message, "the portal returned no session")), false
	}
	return 0, true
}

@(private)
portalBindShortcut :: proc(
	client: ^PortalClient,
	monitor: ^Monitor,
	message: []u8,
) -> (int, bool) {
	dbus := &client.bus.symbols
	call := dbus.message_new_method_call(
		PORTAL_BUS_NAME,
		PORTAL_OBJECT_PATH,
		PORTAL_SHORTCUTS,
		"BindShortcuts",
	)
	if call == nil {
		return len(bprint(message, "out of memory")), false
	}
	defer dbus.message_unref(call)
	trigger := portalPreferredTrigger(sync.atomic_load(&monitor.key))
	tokenBuffer: [64]u8
	writer := dbusWriter(dbus, call)
	DBusWriter_string(&writer, PortalClient_session(client), .ObjectPath)
	DBusWriter_open(&writer, .Array, "(sa{sv})")
	DBusWriter_open(&writer, .Struct)
	DBusWriter_string(&writer, PORTAL_SHORTCUT_ID)
	DBusWriter_open(&writer, .Array, "{sv}")
	DBusWriter_entryString(&writer, "description", PORTAL_SHORTCUT_DESCRIPTION)
	if len(trigger) > 0 {
		DBusWriter_entryString(&writer, "preferred_trigger", trigger)
	}
	DBusWriter_close(&writer)
	DBusWriter_close(&writer)
	DBusWriter_close(&writer)
	DBusWriter_string(&writer, "") // parent window: none
	DBusWriter_open(&writer, .Array, "{sv}")
	DBusWriter_entryString(&writer, "handle_token", portalNextToken(client, tokenBuffer[:]))
	DBusWriter_close(&writer)
	if !writer.ok {
		return len(bprint(message, "out of memory")), false
	}
	response, length, ok := portalRequest(client, monitor, call, "BindShortcuts", message)
	if !ok {
		return length, false
	}
	defer dbus.message_unref(response)
	results, shortcuts: DBusMessageIter
	portalResponseResults(client, response, &results)
	if dbusFindEntry(dbus, &results, "shortcuts", &shortcuts) {
		portalApplyShortcuts(client, monitor, &shortcuts)
	}
	return 0, true
}

// Sends a portal method that answers with a Request handle and waits for that request's
// Response signal (owned by the caller). Fails on a refused call, a cancelled or failed
// response, a closed bus, or a stop.
@(private)
portalRequest :: proc(
	client: ^PortalClient,
	monitor: ^Monitor,
	call: ^DBusMessage,
	method: string,
	message: []u8,
) -> (
	response: ^DBusMessage,
	length: int,
	ok: bool,
) {
	dbus := &client.bus.symbols
	errorText: [REPORT_TEXT_BYTES]u8
	reply := portalCall(client, call, errorText[:])
	if reply == nil {
		text := string(errorText[:cstringLength(errorText[:])])
		return nil, len(bprint(message, "%s failed (%s)", method, text)), false
	}
	pathBuffer: [REPORT_TEXT_BYTES]u8
	path, pathOK := portalReadRequestPath(client, reply, pathBuffer[:])
	dbus.message_unref(reply)
	if !pathOK {
		return nil, len(bprint(message, "%s returned no request", method)), false
	}
	response = portalPump(client, monitor, path)
	if response == nil {
		return nil, len(bprint(message, "the desktop portal connection closed")), false
	}
	args: DBusMessageIter
	code := u32(2)
	if dbus.message_iter_init(response, &args) {
		code, _ = dbusReadU32(dbus, &args)
	}
	if code != 0 {
		dbus.message_unref(response)
		reason := code == 1 ? "cancelled" : "failed"
		return nil, len(bprint(message, "the desktop %s %s", reason, method)), false
	}
	return response, 0, true
}

// Points results at a Response signal's a{sv}.
@(private)
portalResponseResults :: proc(
	client: ^PortalClient,
	response: ^DBusMessage,
	results: ^DBusMessageIter,
) {
	if client.bus.symbols.message_iter_init(response, results) {
		_ = client.bus.symbols.message_iter_next(results)
	}
}

// Takes the trigger description of our shortcut from an a(sa{sv}) list.
@(private)
portalApplyShortcuts :: proc(client: ^PortalClient, monitor: ^Monitor, list: ^DBusMessageIter) {
	dbus := &client.bus.symbols
	if dbus.message_iter_get_arg_type(list) != .Array {
		return
	}
	items: DBusMessageIter
	dbus.message_iter_recurse(list, &items)
	for dbus.message_iter_get_arg_type(&items) == .Struct {
		item: DBusMessageIter
		dbus.message_iter_recurse(&items, &item)
		if id, ok := dbusReadString(dbus, &item); ok && id == PORTAL_SHORTCUT_ID {
			trigger := ""
			value: DBusMessageIter
			if dbus.message_iter_next(&item) &&
			   dbusFindEntry(dbus, &item, "trigger_description", &value) {
				trigger, _ = dbusReadString(dbus, &value)
			}
			setTrigger(monitor, trigger, client.version >= 2)
			return
		}
		if !dbus.message_iter_next(&items) {
			break
		}
	}
	setTrigger(monitor, "", client.version >= 2)
}

// Opens the desktop's dialog for changing the shortcut (portal version 2).
@(private)
portalConfigure :: proc(client: ^PortalClient) {
	if client.version < 2 {
		return
	}
	dbus := &client.bus.symbols
	call := dbus.message_new_method_call(
		PORTAL_BUS_NAME,
		PORTAL_OBJECT_PATH,
		PORTAL_SHORTCUTS,
		"ConfigureShortcuts",
	)
	if call == nil {
		return
	}
	defer dbus.message_unref(call)
	writer := dbusWriter(dbus, call)
	DBusWriter_string(&writer, PortalClient_session(client), .ObjectPath)
	DBusWriter_string(&writer, "")
	DBusWriter_open(&writer, .Array, "{sv}")
	DBusWriter_close(&writer)
	if writer.ok {
		// The dialog may stay open for a long time, so the reply is not awaited.
		_ = DBusClient_send(&client.bus, call)
	}
}

// Waits up to PORTAL_PUMP_WAIT for the bus and handles every message that is there: shortcut
// signals of our session. With waitPath set it keeps going (while the monitor is not stopped and
// the bus is there) until the Response signal on that path arrives and returns it.
@(private)
portalPump :: proc(
	client: ^PortalClient,
	monitor: ^Monitor,
	waitPath: string,
) -> ^DBusMessage {
	dbus := &client.bus.symbols
	for !isStopping(monitor) && !client.bus.disconnected {
		message := DBusClient_next(&client.bus, PORTAL_PUMP_WAIT)
		for message != nil {
			if len(waitPath) > 0 &&
			   dbusMessageIs(dbus, message, DBUS_MESSAGE_TYPE_SIGNAL, PORTAL_REQUEST, "Response") &&
			   string(dbus.message_get_path(message)) == waitPath {
				return message
			}
			portalHandleMessage(client, monitor, message)
			dbus.message_unref(message)
			message = DBusClient_queued(&client.bus)
		}
		if len(waitPath) == 0 {
			break
		}
	}
	return nil
}

@(private)
portalHandleMessage :: proc(client: ^PortalClient, monitor: ^Monitor, message: ^DBusMessage) {
	dbus := &client.bus.symbols
	if dbus.message_get_type(message) != DBUS_MESSAGE_TYPE_SIGNAL ||
	   string(dbus.message_get_interface(message)) != PORTAL_SHORTCUTS ||
	   client.sessionLength == 0 {
		return
	}
	args: DBusMessageIter
	if !dbus.message_iter_init(message, &args) {
		return
	}
	session, ok := dbusReadString(dbus, &args)
	if !ok || session != PortalClient_session(client) || !dbus.message_iter_next(&args) {
		return
	}
	member := string(dbus.message_get_member(message))
	switch member {
	case "Activated", "Deactivated":
		id, idOK := dbusReadString(dbus, &args)
		if !idOK || id != PORTAL_SHORTCUT_ID {
			return
		}
		setHeld(monitor, member == "Activated" && isArmed(monitor))
	case "ShortcutsChanged":
		portalApplyShortcuts(client, monitor, &args)
	}
}

@(private)
portalClose :: proc(client: ^PortalClient) {
	dbus := &client.bus.symbols
	if client.sessionLength > 0 && !client.bus.disconnected {
		buffer: [REPORT_TEXT_BYTES]u8
		path := cstringIn(buffer[:], PortalClient_session(client))
		close := dbus.message_new_method_call(PORTAL_BUS_NAME, path, PORTAL_SESSION, "Close")
		if close != nil {
			_ = DBusClient_send(&client.bus, close)
			dbus.message_unref(close)
		}
	}
	DBusClient_close(&client.bus)
	client^ = {}
}
