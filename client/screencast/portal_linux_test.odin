#+build linux
package screencast

// The ScreenCast portal client against portalmock's mock portal on a private dbus-daemon:
// the request and response flow, the options sent, restore tokens, a cancelled picker (by the
// user and from our side), the session closed from the desktop, and old or missing portals; and
// against buses that never answer (client/dbusload/silentbus) or are frozen.
// Without dbus-daemon or libdbus-1 the tests skip with a warning, unless
// HAYCHAT_REQUIRE_SCREENCAST_TESTS=1 (check.sh sets it) makes that a failure.

import _ "../testhost"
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
import "../dbusload/silentbus"
import "portalmock"

SCREENCAST_TEST_REQUIRE_ENV :: "HAYCHAT_REQUIRE_SCREENCAST_TESTS"
@(private = "file")
TEST_WAIT :: 3 * time.Second

// Whether a prerequisite is there; fails the test when it is missing and required.
screencastTestPrerequisite :: proc(t: ^testing.T, available: bool, what: string) -> bool {
	if available {
		return true
	}
	if os.get_env(SCREENCAST_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("%s is required (%s=1)", what, SCREENCAST_TEST_REQUIRE_ENV))
	}
	log.warnf(
		"skipped: %s is not available (set %s=1 to require it)",
		what,
		SCREENCAST_TEST_REQUIRE_ENV,
	)
	return false
}

@(private = "file")
startMock :: proc(t: ^testing.T, bus: ^portalmock.Bus, config: portalmock.Config) -> bool {
	if !screencastTestPrerequisite(t, portalmock.available(), "dbus-daemon with libdbus-1") {
		return false
	}
	ok, reason := portalmock.start(bus, config)
	assert(ok, fmt.tprintf("the mock portal did not start: %s", reason))
	silentbus.cleanUpAfter(t, bus.socket, bus.daemon.pid)
	return true
}

@(private = "file")
isSocket :: proc(fd: i32) -> bool {
	stat: linux.Stat
	if linux.fstat(linux.Fd(fd), &stat) != .NONE {
		return false
	}
	return linux.S_ISSOCK(stat.mode)
}

@(test)
testPortalOpensASourceAndHandsOverThePipeWireRemote :: proc(t: ^testing.T) {
	bus: portalmock.Bus
	if !startMock(t, &bus, portalmock.CONFIG_DEFAULT) {
		return
	}
	defer portalmock.stop(&bus)

	info := portalQuery(bus.address)
	assert(
		info.available,
		fmt.tprintf("the mock portal is available: %s", PortalInfo_message(&info)),
	)
	assert(info.version == 5, fmt.tprintf("want version 5, got %d", info.version))
	assert(info.availableSources == {.Monitor, .Window}, "monitors and windows are offered")
	assert(.Embedded in info.availableCursors, "an embedded cursor is offered")

	session: PortalSession
	status := portalOpen(&session, {busAddress = bus.address, persist = true})
	assert(
		status == .Ok,
		fmt.tprintf("want Ok, got %v (%s)", status, PortalSession_message(&session)),
	)
	assert(session.nodeID == 42, fmt.tprintf("want node 42, got %d", session.nodeID))
	assert(session.sourceType == .Monitor, "the mock shares a monitor")
	assert(
		session.width == 1920 && session.height == 1080,
		fmt.tprintf("want the stream's size 1920x1080, got %dx%d", session.width, session.height),
	)
	assert(session.cursorEmbedded, "the cursor is asked for embedded")
	assert(
		PortalSession_restoreToken(&session) == "token-1",
		fmt.tprintf("want the first restore token, got %q", PortalSession_restoreToken(&session)),
	)
	fd := PortalSession_takeFD(&session)
	assert(fd >= 0 && isSocket(fd), "OpenPipeWireRemote's file descriptor is a socket")
	assert(session.fd == -1, "the socket is handed over once")
	closeFD(fd)
	assert(PortalSession_poll(&session, 0), "the session stays open")

	record := portalmock.snapshot(&bus)
	assert(record.createCalls == 1 && record.selectCalls == 1 && record.startCalls == 1, "one flow")
	assert(record.openRemoteCalls == 1, "OpenPipeWireRemote once")
	assert(record.types == 3, fmt.tprintf("want monitors and windows (3), got %d", record.types))
	assert(record.hasMultiple && !record.multiple, "one source only")
	assert(record.hasCursorMode && record.cursorMode == 2, "cursor_mode embedded (2)")
	assert(record.hasPersistMode && record.persistMode == 2, "persist_mode until revoked (2)")
	assert(record.restoreTokenLength == 0, "no restore token on the first share")
	portalClose(&session)
	start := time.tick_now()
	for portalmock.snapshot(&bus).sessionCloseCalls == 0 && time.tick_since(start) < TEST_WAIT {
		time.sleep(5 * time.Millisecond)
	}
	assert(portalmock.snapshot(&bus).sessionCloseCalls == 1, "portalClose closes the session")

	// The second share passes the token and gets a new one (tokens are single use).
	second: PortalSession
	status = portalOpen(
		&second,
		{busAddress = bus.address, persist = true, restoreToken = "token-1"},
	)
	defer portalClose(&second)
	assert(
		status == .Ok,
		fmt.tprintf("want Ok, got %v (%s)", status, PortalSession_message(&second)),
	)
	record = portalmock.snapshot(&bus)
	assert(
		Record_restoreTokenText(&record) == "token-1",
		fmt.tprintf("want the saved token sent, got %q", Record_restoreTokenText(&record)),
	)
	assert(PortalSession_restoreToken(&second) == "token-2", "a new token replaces the used one")
}

@(private = "file")
Record_restoreTokenText :: proc(record: ^portalmock.Record) -> string {
	return portalmock.Record_restoreToken(record)
}

@(test)
testPortalWithoutPersistAsksForNoToken :: proc(t: ^testing.T) {
	bus: portalmock.Bus
	if !startMock(t, &bus, portalmock.CONFIG_DEFAULT) {
		return
	}
	defer portalmock.stop(&bus)
	session: PortalSession
	defer portalClose(&session)
	status := portalOpen(&session, {busAddress = bus.address, sourceTypes = {.Monitor}})
	assert(
		status == .Ok,
		fmt.tprintf("want Ok, got %v (%s)", status, PortalSession_message(&session)),
	)
	record := portalmock.snapshot(&bus)
	assert(!record.hasPersistMode, "no persist_mode unless asked")
	assert(record.types == 1, fmt.tprintf("want monitors only (1), got %d", record.types))
	assert(PortalSession_restoreToken(&session) == "", "no token without persist_mode")
}

@(test)
testPortalVersionOneSendsNeitherCursorNorRestore :: proc(t: ^testing.T) {
	config := portalmock.CONFIG_DEFAULT
	config.version = 1
	config.sourceTypes = 1
	bus: portalmock.Bus
	if !startMock(t, &bus, config) {
		return
	}
	defer portalmock.stop(&bus)
	session: PortalSession
	defer portalClose(&session)
	status := portalOpen(
		&session,
		{busAddress = bus.address, persist = true, restoreToken = "stale-token"},
	)
	assert(
		status == .Ok,
		fmt.tprintf("want Ok, got %v (%s)", status, PortalSession_message(&session)),
	)
	record := portalmock.snapshot(&bus)
	assert(record.types == 1, "a portal without windows gets monitors only")
	assert(!record.hasCursorMode, "cursor_mode needs version 2")
	assert(!record.hasPersistMode && record.restoreTokenLength == 0, "restore needs version 4")
	assert(!session.cursorEmbedded, "the cursor is not known to be embedded")
}

@(test)
testPortalReportsACancelledPicker :: proc(t: ^testing.T) {
	config := portalmock.CONFIG_DEFAULT
	config.startResponse = 1
	bus: portalmock.Bus
	if !startMock(t, &bus, config) {
		return
	}
	defer portalmock.stop(&bus)
	session: PortalSession
	defer portalClose(&session)
	status := portalOpen(&session, {busAddress = bus.address, persist = true})
	assert(status == .Cancelled, fmt.tprintf("want Cancelled, got %v", status))
	assert(
		strings.contains(PortalSession_message(&session), "cancelled"),
		fmt.tprintf("want the cancel in the reason, got %q", PortalSession_message(&session)),
	)
	assert(portalmock.snapshot(&bus).openRemoteCalls == 0, "no PipeWire remote after a cancel")
}

@(test)
testPortalReportsARefusedStartAndRemote :: proc(t: ^testing.T) {
	config := portalmock.CONFIG_DEFAULT
	config.startResponse = 2
	bus: portalmock.Bus
	if !startMock(t, &bus, config) {
		return
	}
	session: PortalSession
	status := portalOpen(&session, {busAddress = bus.address})
	assert(status == .Failed, fmt.tprintf("want Failed, got %v", status))
	assert(
		strings.contains(PortalSession_message(&session), "refused Start"),
		fmt.tprintf("want the refused method named, got %q", PortalSession_message(&session)),
	)
	portalClose(&session)
	portalmock.stop(&bus)

	config.startResponse = 0
	config.refuseRemote = true
	if !startMock(t, &bus, config) {
		return
	}
	defer portalmock.stop(&bus)
	status = portalOpen(&session, {busAddress = bus.address})
	defer portalClose(&session)
	assert(status == .Failed, fmt.tprintf("want Failed, got %v", status))
	assert(
		strings.contains(PortalSession_message(&session), "OpenPipeWireRemote failed"),
		fmt.tprintf("want the remote's failure, got %q", PortalSession_message(&session)),
	)
}

@(private = "file")
CancelRun :: struct {
	address: string,
	cancel:  bool,
	session: PortalSession,
	status:  PortalStatus,
	done:    bool,
}

@(private = "file")
cancelRunOpen :: proc(data: rawptr) {
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 4096, context.allocator)
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)
	run := (^CancelRun)(data)
	run.status = portalOpen(&run.session, {busAddress = run.address, cancel = &run.cancel})
	sync.atomic_store(&run.done, true)
}

@(test)
testPortalCancelClosesTheOpenPicker :: proc(t: ^testing.T) {
	config := portalmock.CONFIG_DEFAULT
	config.holdStart = true
	bus: portalmock.Bus
	if !startMock(t, &bus, config) {
		return
	}
	defer portalmock.stop(&bus)
	run := new(CancelRun)
	defer free(run)
	run.address = bus.address
	worker := thread.create_and_start_with_data(run, cancelRunOpen, context)
	start := time.tick_now()
	for !portalmock.startHeld(&bus) && time.tick_since(start) < TEST_WAIT {
		time.sleep(5 * time.Millisecond)
	}
	assert(portalmock.startHeld(&bus), "Start waits for the user")
	assert(!sync.atomic_load(&run.done), "portalOpen waits while the picker is open")
	sync.atomic_store(&run.cancel, true)
	thread.join(worker)
	thread.destroy(worker)
	assert(run.status == .Cancelled, fmt.tprintf("want Cancelled, got %v", run.status))
	start = time.tick_now()
	for portalmock.snapshot(&bus).requestCloseCalls == 0 && time.tick_since(start) < TEST_WAIT {
		time.sleep(5 * time.Millisecond)
	}
	assert(portalmock.snapshot(&bus).requestCloseCalls == 1, "the pending request is closed")
	portalClose(&run.session)
	start = time.tick_now()
	for portalmock.snapshot(&bus).sessionCloseCalls == 0 && time.tick_since(start) < TEST_WAIT {
		time.sleep(5 * time.Millisecond)
	}
	assert(portalmock.snapshot(&bus).sessionCloseCalls == 1, "and then the session")
}

@(test)
testPortalSeesTheSessionClosedFromTheDesktop :: proc(t: ^testing.T) {
	bus: portalmock.Bus
	if !startMock(t, &bus, portalmock.CONFIG_DEFAULT) {
		return
	}
	defer portalmock.stop(&bus)
	session: PortalSession
	defer portalClose(&session)
	status := portalOpen(&session, {busAddress = bus.address})
	assert(
		status == .Ok,
		fmt.tprintf("want Ok, got %v (%s)", status, PortalSession_message(&session)),
	)
	assert(PortalSession_poll(&session, 10), "open before the desktop closes it")
	portalmock.emitClosed(&bus)
	start := time.tick_now()
	for PortalSession_poll(&session, 10) && time.tick_since(start) < TEST_WAIT {
	}
	assert(session.closed, "the Closed signal ends the session")
	assert(
		strings.contains(PortalSession_message(&session), "stopped from the desktop"),
		fmt.tprintf(
			"want the desktop's stop as the reason, got %q",
			PortalSession_message(&session),
		),
	)
	portalClose(&session)
	time.sleep(30 * time.Millisecond)
	assert(portalmock.snapshot(&bus).sessionCloseCalls == 0, "a closed session is not closed again")
}

@(test)
testPortalReportsAMissingScreenCastInterface :: proc(t: ^testing.T) {
	config := portalmock.CONFIG_DEFAULT
	config.version = 0
	bus: portalmock.Bus
	if !startMock(t, &bus, config) {
		return
	}
	defer portalmock.stop(&bus)
	info := portalQuery(bus.address)
	assert(!info.available, "no ScreenCast interface: unavailable")
	assert(
		strings.contains(PortalInfo_message(&info), "no screen sharing portal"),
		fmt.tprintf("want a missing-portal reason, got %q", PortalInfo_message(&info)),
	)
	session: PortalSession
	defer portalClose(&session)
	status := portalOpen(&session, {busAddress = bus.address})
	assert(status == .Unavailable, fmt.tprintf("want Unavailable, got %v", status))
	assert(portalmock.snapshot(&bus).createCalls == 0, "no session without the interface")
}

@(test)
testPortalReportsAMissingBus :: proc(t: ^testing.T) {
	if !screencastTestPrerequisite(t, portalmock.available(), "dbus-daemon with libdbus-1") {
		return
	}
	info := portalQuery("unix:path=/nonexistent/haychat-no-bus")
	assert(!info.available, "no bus: unavailable")
	assert(
		strings.contains(PortalInfo_message(&info), "no session bus"),
		fmt.tprintf("want the bus named in the reason, got %q", PortalInfo_message(&info)),
	)
}

// A share that waits for a bus, or in it, ends when the user cancels it: State_videoCloseLocal
// joins its thread on the UI thread (#368).
@(private = "file")
cancelInTime :: proc(address: string, what: string) {
	run := new(CancelRun)
	defer free(run)
	run.address = address
	worker := thread.create_and_start_with_data(run, cancelRunOpen, context)
	time.sleep(150 * time.Millisecond)
	waiting := !sync.atomic_load(&run.done)
	sync.atomic_store(&run.cancel, true)
	started := time.tick_now()
	thread.join(worker)
	thread.destroy(worker)
	portalClose(&run.session)
	took := time.tick_since(started)
	log.debugf("%s: cancelled in %v", what, took)
	assert(waiting, fmt.tprintf("%s: portalOpen waits", what))
	assert(took < TEST_WAIT, fmt.tprintf("%s: the cancel took %v", what, took))
	assert(run.status == .Cancelled, fmt.tprintf("%s: want Cancelled, got %v", what, run.status))
	message := PortalSession_message(&run.session)
	assert(strings.contains(message, "cancelled"), fmt.tprintf("%s: got %q", what, message))
}

@(test)
testPortalCancelEndsEveryWait :: proc(t: ^testing.T) {
	if !screencastTestPrerequisite(t, portalmock.available(), "dbus-daemon with libdbus-1") {
		return
	}
	for kind in silentbus.Kind {
		silent: silentbus.Bus
		silentbus.start(t, &silent, kind)
		{
			// Full leaves a thread behind (client/dbusload tests that it cleans up).
			context.allocator = runtime.heap_allocator()
			cancelInTime(silent.address, fmt.tprint(kind))
		}
		silentbus.stop(&silent)
	}

	bus: portalmock.Bus
	if !startMock(t, &bus, portalmock.CONFIG_DEFAULT) {
		return
	}
	defer portalmock.stop(&bus)
	daemon := linux.Pid(bus.daemon.pid)
	assert(linux.kill(daemon, .SIGSTOP) == .NONE, "the private dbus-daemon takes no signal")
	defer _ = linux.kill(daemon, .SIGCONT)
	cancelInTime(bus.address, "a frozen dbus-daemon")
}

@(test)
testPortalClosesWhileTheBusStands :: proc(t: ^testing.T) {
	bus: portalmock.Bus
	if !startMock(t, &bus, portalmock.CONFIG_DEFAULT) {
		return
	}
	defer portalmock.stop(&bus)
	cancel := false
	session: PortalSession
	status := portalOpen(&session, {busAddress = bus.address, cancel = &cancel})
	assert(
		status == .Ok,
		fmt.tprintf("want Ok, got %v (%s)", status, PortalSession_message(&session)),
	)
	assert(session.bus.cancel == nil, "the caller's flag may go once portalOpen has returned")
	daemon := linux.Pid(bus.daemon.pid)
	assert(linux.kill(daemon, .SIGSTOP) == .NONE, "the private dbus-daemon takes no signal")
	started := time.tick_now()
	stillOpen := PortalSession_poll(&session, 0)
	portalClose(&session)
	took := time.tick_since(started)
	_ = linux.kill(daemon, .SIGCONT)
	assert(stillOpen, "a bus that stands is not a session that ended")
	assert(took < TEST_WAIT, fmt.tprintf("closing took %v", took))
	started = time.tick_now()
	for portalmock.snapshot(&bus).sessionCloseCalls == 0 && time.tick_since(started) < TEST_WAIT {
		time.sleep(5 * time.Millisecond)
	}
	assert(portalmock.snapshot(&bus).sessionCloseCalls == 1, "the session closes when it goes on")
}
