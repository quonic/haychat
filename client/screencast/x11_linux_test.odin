#+build linux
package screencast

// X11 capture on a private Xvfb display: a known pattern drawn on the root window is read
// back through MIT-SHM, for a monitor-sized rectangle and the whole root, with the cursor
// drawn in through XFixes, and followed through mode changes that monitormock makes on that
// display. Without Xvfb the tests skip, unless
// HAYCHAT_REQUIRE_SCREENCAST_TESTS=1 makes that a failure.

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "monitormock"

@(private = "file")
XDrawSymbols :: struct {
	OpenDisplay:     proc "c" (name: cstring) -> rawptr,
	CloseDisplay:    proc "c" (display: rawptr) -> c.int,
	DefaultScreen:   proc "c" (display: rawptr) -> c.int,
	RootWindow:      proc "c" (display: rawptr, screen: c.int) -> c.ulong,
	CreateGC:        proc "c" (
		display: rawptr,
		drawable: c.ulong,
		mask: c.ulong,
		values: rawptr,
	) -> rawptr,
	FreeGC:          proc "c" (display: rawptr, gc: rawptr) -> c.int,
	SetForeground:   proc "c" (display: rawptr, gc: rawptr, pixel: c.ulong) -> c.int,
	FillRectangle:   proc "c" (
		display: rawptr,
		drawable: c.ulong,
		gc: rawptr,
		x, y: c.int,
		width, height: c.uint,
	) -> c.int,
	WarpPointer:     proc "c" (
		display: rawptr,
		source, destination: c.ulong,
		sourceX, sourceY: c.int,
		sourceWidth, sourceHeight: c.uint,
		x, y: c.int,
	) -> c.int,
	Sync:            proc "c" (display: rawptr, discard: b32) -> c.int,
	__handle:        dynlib.Library,
}

// An Xvfb display (1280x480, depth 24) and a drawing connection to it.
@(private = "file")
TestDisplay :: struct {
	xvfb:    os.Process,
	name:    string,
	x:       XDrawSymbols,
	display: rawptr,
	root:    c.ulong,
}

@(private = "file")
startXvfb :: proc(t: ^testing.T, test: ^TestDisplay) -> bool {
	xvfbFound := os.exists("/usr/bin/Xvfb")
	_, x11OK := dynlib.initialize_symbols(&test.x, X11_LIBRARY, "X")
	available := xvfbFound && x11OK && x11Available()
	if !screencastTestPrerequisite(t, available, "Xvfb with libX11 and libXext") {
		if test.x.__handle != nil {
			_ = dynlib.unload_library(test.x.__handle)
		}
		return false
	}
	// A display number no other test (here: tests run in parallel) or test run uses; the
	// hotkey tests take :91 upwards.
	@(static) displayCounter: int
	first := 150 + (sync.atomic_add(&displayCounter, 1) * 7 + os.get_pid()) % 40
	number := 0
	for candidate in first ..< 199 {
		if !os.exists(fmt.tprintf("/tmp/.X%d-lock", candidate)) &&
		   !os.exists(fmt.tprintf("/tmp/.X11-unix/X%d", candidate)) {
			number = candidate
			break
		}
	}
	assert(number != 0, "no free X display number between :150 and :198")
	test.name = fmt.aprintf(":%d", number)
	process, err := os.process_start(
		{
			command = {
				"/usr/bin/Xvfb",
				test.name,
				"-screen",
				"0",
				"1280x480x24",
				"-nolisten",
				"tcp",
				"-noreset",
			},
		},
	)
	assert(err == nil, "Xvfb did not start")
	test.xvfb = process
	nameC := strings.clone_to_cstring(test.name, context.temp_allocator)
	start := time.tick_now()
	for test.display == nil && time.tick_since(start) < 3 * time.Second {
		test.display = test.x.OpenDisplay(nameC)
		if test.display == nil {
			time.sleep(20 * time.Millisecond)
		}
	}
	assert(test.display != nil, fmt.tprintf("cannot open Xvfb display %s", test.name))
	test.root = test.x.RootWindow(test.display, test.x.DefaultScreen(test.display))
	return true
}

@(private = "file")
stopXvfb :: proc(test: ^TestDisplay) {
	if test.display != nil {
		_ = test.x.CloseDisplay(test.display)
	}
	if test.x.__handle != nil {
		_ = dynlib.unload_library(test.x.__handle)
	}
	if test.xvfb != {} {
		// Asked to end, Xvfb takes its lock file and socket in /tmp with it. Killed, it leaves
		// them, and startXvfb never uses that display number again.
		_ = os.process_terminate(test.xvfb)
		if _, err := os.process_wait(test.xvfb, 5 * time.Second); err != nil {
			_ = os.process_kill(test.xvfb)
			_, _ = os.process_wait(test.xvfb)
		}
	}
	delete(test.name)
}

@(private = "file")
fill :: proc(test: ^TestDisplay, color: c.ulong, x, y, width, height: int) {
	gc := test.x.CreateGC(test.display, test.root, 0, nil)
	_ = test.x.SetForeground(test.display, gc, color)
	_ = test.x.FillRectangle(
		test.display,
		test.root,
		gc,
		c.int(x),
		c.int(y),
		c.uint(width),
		c.uint(height),
	)
	_ = test.x.FreeGC(test.display, gc)
	_ = test.x.Sync(test.display, false)
}

// The pixel at (x, y) of a BGRx frame as 0xRRGGBB.
@(private = "file")
pixelAt :: proc(frame: X11Frame, x, y: int) -> u32 {
	pixel := frame.data[y * frame.stride + x * 4:][:3]
	return u32(pixel[2]) << 16 | u32(pixel[1]) << 8 | u32(pixel[0])
}

RED :: 0xff0000
BLUE :: 0x0000ff
GREEN :: 0x00ff00

@(test)
testX11CapturesAMonitorOfTheRootWindowWithXShm :: proc(t: ^testing.T) {
	test: TestDisplay
	if !startXvfb(t, &test) {
		return
	}
	defer stopXvfb(&test)
	// Two 640x480 "monitors": red on the left, blue on the right with a green square.
	fill(&test, RED, 0, 0, 640, 480)
	fill(&test, BLUE, 640, 0, 640, 480)
	fill(&test, GREEN, 700, 100, 50, 40)
	// The pointer out of the way, on the left monitor.
	_ = test.x.WarpPointer(test.display, 0, test.root, 0, 0, 0, 0, 20, 460)
	_ = test.x.Sync(test.display, false)

	message: [256]u8
	capture: X11Capture
	length, ok := x11Open(&capture, test.name, {640, 0, 640, 480}, false, message[:])
	assert(ok, fmt.tprintf("x11Open failed: %s", string(message[:length])))
	defer x11Close(&capture)
	assert(x11UsesShm(&capture), "Xvfb is local: MIT-SHM is used")
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .Frame, "a frame of the right monitor")
	assert(frame.format == .BGRX, fmt.tprintf("want BGRx, got %v", frame.format))
	assert(
		frame.width == 640 && frame.height == 480,
		fmt.tprintf("want 640x480, got %dx%d", frame.width, frame.height),
	)
	assert(frame.stride >= 640 * 4, "the stride covers a row")
	assert(
		pixelAt(frame, 10, 10) == BLUE,
		fmt.tprintf("want blue, got %06x", pixelAt(frame, 10, 10)),
	)
	assert(
		pixelAt(frame, 60 + 25, 100 + 20) == GREEN,
		fmt.tprintf("want the green square, got %06x", pixelAt(frame, 85, 120)),
	)
	assert(pixelAt(frame, 639, 479) == BLUE, "the last pixel is the right monitor's")

	// A change on screen shows in the next grab.
	fill(&test, RED, 640, 0, 20, 20)
	assert(x11Grab(&capture, &frame) == .Frame, "a second frame")
	assert(
		pixelAt(frame, 5, 5) == RED,
		fmt.tprintf("want the new red corner, got %06x", pixelAt(frame, 5, 5)),
	)

	// The whole root.
	whole: X11Capture
	length, ok = x11Open(&whole, test.name, {}, false, message[:])
	assert(ok, fmt.tprintf("x11Open of the root failed: %s", string(message[:length])))
	defer x11Close(&whole)
	assert(
		x11Rect(&whole) == X11Rect{0, 0, 1280, 480},
		fmt.tprintf("want the root, got %v", x11Rect(&whole)),
	)
	assert(x11Grab(&whole, &frame) == .Frame, "a frame of the root")
	assert(pixelAt(frame, 100, 100) == RED && pixelAt(frame, 1000, 300) == BLUE, "both monitors")
}

@(test)
testX11DrawsTheCursorIn :: proc(t: ^testing.T) {
	test: TestDisplay
	if !startXvfb(t, &test) {
		return
	}
	defer stopXvfb(&test)
	fill(&test, BLUE, 0, 0, 1280, 480)
	_ = test.x.WarpPointer(test.display, 0, test.root, 0, 0, 0, 0, 900, 300)
	_ = test.x.Sync(test.display, false)

	message: [256]u8
	capture: X11Capture
	length, ok := x11Open(&capture, test.name, {640, 0, 640, 480}, true, message[:])
	assert(ok, fmt.tprintf("x11Open failed: %s", string(message[:length])))
	defer x11Close(&capture)
	assert(x11DrawsCursor(&capture), "Xvfb has XFixes: the cursor is drawn in")
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .Frame, "a frame")
	// The pointer is at (260, 300) in the monitor; its image covers a few pixels around it.
	changed := 0
	for y in 280 ..< 320 {
		for x in 240 ..< 280 {
			if pixelAt(frame, x, y) != BLUE {
				changed += 1
			}
		}
	}
	assert(changed > 0, "the cursor's pixels are in the frame")
	assert(pixelAt(frame, 10, 10) == BLUE, "away from the cursor the screen is unchanged")

	plain: X11Capture
	length, ok = x11Open(&plain, test.name, {640, 0, 640, 480}, false, message[:])
	assert(ok, fmt.tprintf("x11Open failed: %s", string(message[:length])))
	defer x11Close(&plain)
	assert(!x11DrawsCursor(&plain), "without drawCursor the cursor is left out")
	assert(x11Grab(&plain, &frame) == .Frame, "a frame without the cursor")
	assert(pixelAt(frame, 260, 300) == BLUE, "no cursor drawn")
}

@(test)
testX11RefusesAMonitorOutsideTheScreen :: proc(t: ^testing.T) {
	test: TestDisplay
	if !startXvfb(t, &test) {
		return
	}
	defer stopXvfb(&test)
	message: [256]u8
	capture: X11Capture
	length, ok := x11Open(&capture, test.name, {1000, 0, 640, 480}, false, message[:])
	defer x11Close(&capture)
	assert(!ok, "a rectangle past the screen's edge is refused")
	assert(
		strings.contains(string(message[:length]), "outside"),
		fmt.tprintf("want the reason, got %q", string(message[:length])),
	)
}

@(test)
testX11ReportsAMissingDisplay :: proc(t: ^testing.T) {
	if !screencastTestPrerequisite(t, x11Available(), "libX11 and libXext") {
		return
	}
	message: [256]u8
	capture: X11Capture
	length, ok := x11Open(&capture, ":198.7", {}, false, message[:])
	defer x11Close(&capture)
	assert(!ok, "no display: refused")
	assert(
		strings.contains(string(message[:length]), "cannot open the X display"),
		fmt.tprintf("want the reason, got %q", string(message[:length])),
	)
}

// A capture of a monitor whose Xvfb display monitormock changes.
@(private = "file")
startFollowed :: proc(
	t: ^testing.T,
	test: ^TestDisplay,
	monitor: ^monitormock.Monitor,
	capture: ^X11Capture,
	rect: X11Rect,
) -> bool {
	if !startXvfb(t, test) {
		return false
	}
	if !screencastTestPrerequisite(t, monitormock.start(monitor, test.name), "libXrandr") {
		stopXvfb(test)
		return false
	}
	monitormock.setMode(monitor, 1280, 480, {rect.x, rect.y, rect.width, rect.height})
	message: [256]u8
	length, ok := x11Open(capture, test.name, rect, false, message[:])
	assert(ok, fmt.tprintf("x11Open failed: %s", string(message[:length])))
	assert(x11FollowsMonitor(capture), "the monitor with that rectangle is followed")
	return true
}

@(private = "file")
stopFollowed :: proc(
	test: ^TestDisplay,
	monitor: ^monitormock.Monitor,
	capture: ^X11Capture,
) {
	x11Close(capture)
	monitormock.stop(monitor)
	stopXvfb(test)
}

@(test)
testX11FollowsAMonitorThroughModeChanges :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {0, 0, 1280, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	fill(&test, RED, 0, 0, 1280, 480)
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .Frame && frame.width == 1280, "the first mode")

	// Smaller, larger than that again, and one that only its height tells apart.
	for size in ([?][2]int{{640, 300}, {1000, 400}, {1000, 440}, {1280, 480}}) {
		monitormock.setMode(&monitor, size.x, size.y, {0, 0, size.x, size.y})
		fill(&test, BLUE, 0, 0, size.x, size.y)
		fill(&test, GREEN, size.x - 8, size.y - 8, 8, 8)
		result := x11Grab(&capture, &frame)
		assert(result == .Frame, fmt.tprintf("%v: want a frame, got %v", size, result))
		assert(
			frame.width == size.x && frame.height == size.y && frame.stride >= size.x * 4,
			fmt.tprintf("want %v, got %dx%d", size, frame.width, frame.height),
		)
		assert(x11UsesShm(&capture), "shared memory of the new size")
		assert(
			pixelAt(frame, 0, 0) == BLUE && pixelAt(frame, size.x - 1, size.y - 1) == GREEN,
			fmt.tprintf("%v: the new mode's first and last pixel", size),
		)
	}
}

// Monitors that are rearranged move on a root window that keeps its size.
@(test)
testX11FollowsAMonitorThatMoves :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {0, 0, 640, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	fill(&test, RED, 0, 0, 640, 480)
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .Frame && pixelAt(frame, 0, 0) == RED, "on the left")
	monitormock.setMode(&monitor, 1280, 480, {640, 0, 640, 480})
	// Xvfb clears the root window at a change.
	fill(&test, RED, 0, 0, 640, 480)
	fill(&test, BLUE, 640, 0, 640, 480)
	assert(x11Grab(&capture, &frame) == .Frame, "a frame after the move")
	assert(
		pixelAt(frame, 0, 0) == BLUE && pixelAt(frame, 639, 479) == BLUE,
		fmt.tprintf("want the right side, got %06x", pixelAt(frame, 0, 0)),
	)
	assert(x11Rect(&capture) == X11Rect{640, 0, 640, 480}, "the rectangle moved too")
}

@(test)
testX11ReportsAMonitorThatIsGoneAndFindsItAgain :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {640, 0, 640, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .Frame, "the monitor is there")
	monitormock.turnOff(&monitor)
	for _ in 0 ..< 3 {
		result := x11Grab(&capture, &frame)
		assert(result == .MonitorGone, fmt.tprintf("off: want MonitorGone, got %v", result))
	}
	monitormock.setMode(&monitor, 800, 480, {0, 0, 800, 480})
	assert(
		x11Grab(&capture, &frame) == .Frame && frame.width == 800,
		"the monitor is back, with another mode and place",
	)
}

// Without RandR the rectangle stays, and a root window that became too small ends the capture.
@(test)
testX11WithoutAFollowedMonitorReportsTheMove :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {640, 0, 640, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	capture.followedCount = 0
	assert(!x11FollowsMonitor(&capture), "as when libXrandr is missing")
	frame: X11Frame
	monitormock.setMode(&monitor, 640, 480, {0, 0, 640, 480})
	assert(x11Grab(&capture, &frame) == .Moved, "the rectangle is outside of the root window")

	// A rectangle that is no monitor's is not followed.
	message: [256]u8
	part: X11Capture
	_, ok := x11Open(&part, test.name, {10, 10, 100, 100}, false, message[:])
	defer x11Close(&part)
	assert(ok && !x11FollowsMonitor(&part), "a part of a monitor")
	// It asks for no events either: nobody would take them from the queue.
	monitormock.setMode(&monitor, 640, 400, {0, 0, 640, 400})
	_ = part.x11.Sync(part.display, false)
	assert(part.x11.Pending(part.display) == 0, "no events for a capture that follows nothing")
}

// The list for the monitor picker is the one of now after every kind of change, and the share is of
// the output that was listed, wherever it is by then.
@(test)
testX11ListsTheMonitorsAsTheyAreNow :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {640, 0, 320, 240}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	first: [4]X11ListedMonitor
	count, result := x11ListMonitors(test.name, first[:])
	assert(result == .Listed && count == 1, fmt.tprintf("want one, got %d, %v", count, result))
	output := first[0].output
	assert(output != 0 && first[0].rect == {640, 0, 320, 240}, fmt.tprint(first[0].rect))
	name := X11ListedMonitor_name(&first[0])
	assert(strings.has_prefix(name, "screen"), fmt.tprintf("Xvfb's output, got %q", name))
	// Moved only, another mode only, both.
	for rect in ([?]X11Rect{{0, 0, 320, 240}, {0, 0, 640, 480}, {320, 40, 800, 400}}) {
		monitormock.setMode(&monitor, 1280, 480, {rect.x, rect.y, rect.width, rect.height})
		listed: [4]X11ListedMonitor
		count, result = x11ListMonitors(test.name, listed[:])
		assert(
			result == .Listed &&
			count == 1 &&
			listed[0].output == output &&
			listed[0].rect == rect,
			fmt.tprintf("want %v, got %v", rect, listed[0].rect),
		)
		fill(&test, RED, 0, 0, 1280, 480)
		fill(&test, BLUE, rect.x, rect.y, rect.width, rect.height)
		// By the output of the first list, which has another rectangle by now.
		message: [256]u8
		chosen: X11Capture
		length, ok := x11Open(&chosen, test.name, first[0].rect, false, message[:], output)
		assert(ok, string(message[:length]))
		frame: X11Frame
		assert(x11Grab(&chosen, &frame) == .Frame && x11FollowsMonitor(&chosen), "a picture")
		assert(
			x11Rect(&chosen) == rect &&
			pixelAt(frame, 0, 0) == BLUE &&
			pixelAt(frame, rect.width - 1, rect.height - 1) == BLUE,
			fmt.tprintf("%v: got %v", rect, x11Rect(&chosen)),
		)
		x11Close(&chosen)
	}

	monitormock.turnOff(&monitor)
	off: [4]X11ListedMonitor
	count, result = x11ListMonitors(test.name, off[:])
	assert(
		result == .Listed && count == 1 && off[0].output == 0 && off[0].rect == {0, 0, 1280, 480},
		fmt.tprintf("no monitor is on: the whole root window, got %v", off[0].rect),
	)
	message: [256]u8
	chosen: X11Capture
	length, ok := x11Open(&chosen, test.name, first[0].rect, false, message[:], output)
	x11Close(&chosen)
	text := string(message[:length])
	assert(!ok && strings.contains(text, "the monitors changed"), fmt.tprintf("got %q", text))
}

@(test)
testX11ReadsTheProductNameOfAnEDID :: proc(t: ^testing.T) {
	_ = t
	edid: [X11_EDID_SIZE]u8
	assert(x11EDIDName(edid[:]) == "", "no name in it")
	// The serial number's descriptor before the name's, and a pixel clock that looks like a tag.
	edid[54], edid[57] = 1, 0xfc
	copy(edid[72:], "\x00\x00\x00\xff\x00SERIAL\n")
	copy(edid[90:], "\x00\x00\x00\xfc\x00DELL U2720Q\n ")
	assert(x11EDIDName(edid[:]) == "DELL U2720Q", fmt.tprintf("got %q", x11EDIDName(edid[:])))
	copy(edid[95:], "THIRTEEN CHAR")
	assert(x11EDIDName(edid[:]) == "THIRTEEN CHAR", "a name without a line's end")
	assert(x11EDIDName(edid[:100]) == "", "cut off")

	// What a broken or hostile device can send.
	buffer: [X11_MONITOR_NAME_MAX]u8
	copy(edid[95:], "A\x00B\x1b\xc3\r\x7f\xffC\n   ")
	cleaned := x11CleanName(buffer[:], x11EDIDName(edid[:]))
	assert(cleaned == "A?B?????C", fmt.tprintf("got %q", cleaned))
	long := strings.repeat("é", 40, context.temp_allocator)
	cleaned = x11CleanName(buffer[:], long)
	assert(cleaned == strings.repeat("?", len(buffer), context.temp_allocator), "cut, still text")
}

// A rectangle outside the root window, as between a new root size and the CRTC's change: no
// picture from there, and the next grab has the monitor's place.
@(test)
testX11FindsAMonitorAgainThatWasOutsideTheRoot :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {0, 0, 640, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	fill(&test, BLUE, 0, 0, 640, 480)
	capture.rect = {1280, 0, 640, 480}
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .MonitorGone, "nothing is read from outside")
	assert(x11Grab(&capture, &frame) == .Frame, "a picture after the next look")
	assert(
		x11Rect(&capture) == {0, 0, 640, 480} && pixelAt(frame, 639, 479) == BLUE,
		"the monitor's own place",
	)
	// While RandR goes on saying so, every grab looks again and none has a picture: the share
	// ends after VIDEO_X11_MONITOR_GONE_MS, as for a monitor that is off.
	tornOutside = capture.xrandr.RRGetCrtcInfo
	defer tornOutside = nil
	capture.xrandr.RRGetCrtcInfo =
	proc "c" (display: rawptr, resources: ^XRRScreenResources, crtc: c.ulong) -> ^XRRCrtcInfo {
		info := tornOutside(display, resources, crtc)
		if info != nil {
			info.x = 1280
		}
		return info
	}
	capture.rectStale = true
	for _ in 0 ..< 3 {
		assert(x11Grab(&capture, &frame) == .MonitorGone, "still outside")
	}
	capture.xrandr.RRGetCrtcInfo = tornOutside
	assert(x11Grab(&capture, &frame) == .Frame, "a picture when it is back")
}

// The real RRGetCrtcInfo while testX11FindsAMonitorAgainThatWasOutsideTheRoot changes its answers.
@(private = "file")
tornOutside: type_of(XRandRSymbols{}.RRGetCrtcInfo)

// What the X server's answers are changed by, in the middle of reading them.
@(private = "file")
TornRead :: struct {
	getCrtcInfo: type_of(XRandRSymbols{}.RRGetCrtcInfo),
	monitor:     ^monitormock.Monitor,
	changes:     int,
	context_:    runtime.Context,
}

@(private = "file")
tornRead: TornRead

// Monitors that change between two requests of one read: it is read again, so mirrors that
// changed together never look separated. Only one test may use tornRead.
@(test)
testX11ReadsTheMonitorsAgainWhenTheyChangeMeanwhile :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {0, 0, 1280, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	tornRead = {
		getCrtcInfo = capture.xrandr.RRGetCrtcInfo,
		monitor     = &monitor,
		context_    = context,
	}
	defer tornRead = {}
	capture.xrandr.RRGetCrtcInfo =
	proc "c" (display: rawptr, resources: ^XRRScreenResources, crtc: c.ulong) -> ^XRRCrtcInfo {
		context = tornRead.context_
		info := tornRead.getCrtcInfo(display, resources, crtc)
		if tornRead.changes > 0 {
			tornRead.changes -= 1
			width := 640 + 8 * tornRead.changes
			monitormock.setMode(tornRead.monitor, width, 400, {0, 0, width, 400})
		}
		return info
	}
	buffer: [X11_MONITORS_MAX]X11Monitor
	tornRead.changes = 2
	monitors, ok := x11ReadMonitors(&capture, buffer[:])
	assert(ok && len(monitors) == 1, "the third read is one of a moment")
	assert(
		monitors[0].rect == X11Rect{0, 0, 640, 400},
		fmt.tprintf("want the last mode, got %v", monitors[0].rect),
	)
	tornRead.changes = X11_MONITORS_ATTEMPTS
	_, ok = x11ReadMonitors(&capture, buffer[:])
	assert(!ok && capture.rectStale, "monitors that keep changing are not known")
}

// Which outputs are followed, and what a change makes of them. Xvfb has one monitor, so the
// choice between several is tested here.
@(test)
testX11ChoosesTheMonitorsToFollow :: proc(t: ^testing.T) {
	_ = t
	LEFT :: X11Rect{0, 0, 640, 480}
	RIGHT :: X11Rect{640, 0, 640, 480}
	SMALL :: X11Rect{0, 0, 320, 240}
	buffer: [2]c.ulong
	desk := []X11Monitor{{11, LEFT}, {12, RIGHT}}
	assert(x11MonitorsShowing(desk, RIGHT, buffer[:]) == 1 && buffer[0] == 12, "the right one")
	assert(x11MonitorsShowing(desk, SMALL, buffer[:]) == 0, "nobody's rectangle")
	mirrors := []X11Monitor{{11, RIGHT}, {12, LEFT}, {13, LEFT}}
	assert(
		x11MonitorsShowing(mirrors, LEFT, buffer[:]) == 2 && buffer == {12, 13},
		fmt.tprintf("both mirrors, got %v", buffer),
	)
	assert(x11MonitorsShowing(mirrors, LEFT, buffer[:1]) == 0, "no room for every mirror")

	Case :: struct {
		what:     string,
		monitors: []X11Monitor,
		followed: []c.ulong,
		rect:     X11Rect,
		state:    X11FollowedState,
	}
	cases := []Case {
		{"it stays", desk, {12}, RIGHT, .Shown},
		{"they change places", {{11, RIGHT}, {12, LEFT}}, {12}, LEFT, .Shown},
		{"it is off, another is where it was", {{11, RIGHT}}, {12}, {}, .Gone},
		{"nothing is on", {}, {12}, {}, .Gone},
		{"mirrors that change together", {{12, SMALL}, {13, SMALL}}, {12, 13}, SMALL, .Shown},
		{"mirrors side by side", {{12, LEFT}, {13, RIGHT}}, {12, 13}, {}, .Split},
		{"one mirror is off", {{13, LEFT}}, {12, 13}, {}, .Split},
		{"both mirrors are off", {{11, LEFT}}, {12, 13}, {}, .Gone},
	}
	for test in cases {
		rect, state := x11FollowedRect(test.monitors, test.followed)
		assert(
			rect == test.rect && state == test.state,
			fmt.tprintf("%s: got %v, %v", test.what, state, rect),
		)
	}
}

// Shared memory that could not be had for one size is tried again for the next.
@(test)
testX11TriesSharedMemoryAgainAtTheNextSize :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {0, 0, 640, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	// As x11ReadMonitorAgain leaves it when x11CreateShmImage fails.
	x11DestroyShmImage(&capture)
	capture.usesShm = false
	frame: X11Frame
	assert(x11Grab(&capture, &frame) == .Frame && !x11UsesShm(&capture), "XGetImage goes on")
	monitormock.setMode(&monitor, 1280, 480, {0, 0, 800, 480})
	assert(x11Grab(&capture, &frame) == .Frame && frame.width == 800, "the next size")
	assert(x11UsesShm(&capture), "in shared memory again")
}

@(private = "file")
ModeChangesRun :: struct {
	monitor: ^monitormock.Monitor,
	done:    bool,
}

@(private = "file")
changeModes :: proc(data: rawptr) {
	run := (^ModeChangesRun)(data)
	for index in 0 ..< 60 {
		width := 1280 if index % 2 == 1 else 400
		monitormock.setMode(run.monitor, width, 480, {width - 400, 0, 400, 480})
	}
	sync.atomic_store(&run.done, true)
}

// The root window shrinks and grows between any two requests of a capture that never stops. No
// grab may end the process, and once the changes end the picture is there.
@(test)
testX11GrabsWhileTheModeChanges :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {880, 0, 400, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	run := ModeChangesRun {
		monitor = &monitor,
	}
	worker := thread.create_and_start_with_data(&run, changeModes, context)
	frame: X11Frame
	wrongSizes, moved := 0, 0
	for !sync.atomic_load(&run.done) {
		#partial switch x11Grab(&capture, &frame) {
		case .Frame:
			if frame.width != 400 || frame.height != 480 {
				wrongSizes += 1
			}
		case .Moved:
			moved += 1
		}
	}
	thread.join(worker)
	thread.destroy(worker)
	assert(wrongSizes == 0 && moved == 0, fmt.tprintf("%d wrong, %d moved", wrongSizes, moved))
	fill(&test, GREEN, 880, 0, 400, 480)
	result := x11Grab(&capture, &frame)
	assert(result == .Frame, fmt.tprintf("after the changes: want a frame, got %v", result))
	assert(pixelAt(frame, 399, 479) == GREEN, "the monitor's last place")
}

@(private = "file")
MonitorMovesRun :: struct {
	// Draws on the monitor mock's connection, which has the server while it is held.
	painter: TestDisplay,
	monitor: ^monitormock.Monitor,
	done:    bool,
}

// Moves the monitor between the two halves of the root window. Whenever another client can look,
// the monitor's half is blue and the other one, where another monitor could be, green.
@(private = "file")
moveMonitor :: proc(data: rawptr) {
	run := (^MonitorMovesRun)(data)
	for index in 0 ..< 200 {
		x := 640 if index % 2 == 0 else 0
		monitormock.hold(run.monitor)
		monitormock.setMode(run.monitor, 1280, 480, {x, 0, 640, 480})
		fill(&run.painter, BLUE, x, 0, 640, 480)
		fill(&run.painter, GREEN, 640 - x, 0, 640, 480)
		monitormock.release(run.monitor)
		time.sleep(time.Duration(200 + (index * 37) % 400) * time.Microsecond)
	}
	sync.atomic_store(&run.done, true)
}

// A move between the look at the monitors and the grab: a picture of what is now beside the
// monitor is never handed out.
@(test)
testX11NeverShowsWhatIsBesideTheMonitor :: proc(t: ^testing.T) {
	test: TestDisplay
	monitor: monitormock.Monitor
	capture: X11Capture
	if !startFollowed(t, &test, &monitor, &capture, {0, 0, 640, 480}) {
		return
	}
	defer stopFollowed(&test, &monitor, &capture)
	fill(&test, BLUE, 0, 0, 640, 480)
	fill(&test, GREEN, 640, 0, 640, 480)
	run := MonitorMovesRun {
		painter = test,
		monitor = &monitor,
	}
	run.painter.display = monitor.display
	worker := thread.create_and_start_with_data(&run, moveMonitor, context)
	frame: X11Frame
	frames, wrong := 0, 0
	for !sync.atomic_load(&run.done) {
		if x11Grab(&capture, &frame) != .Frame {
			continue
		}
		frames += 1
		if pixelAt(frame, 0, 0) != BLUE || pixelAt(frame, 639, 479) != BLUE {
			wrong += 1
		}
	}
	thread.join(worker)
	thread.destroy(worker)
	assert(frames > 0 && wrong == 0, fmt.tprintf("%d of %d frames are wrong", wrong, frames))
}

// Captures that open while others close, each on a thread of its own (x11ExtensionLock).
@(private = "file")
OpenAndCloseRun :: struct {
	displayName: string,
	failed:      int,
}

@(private = "file")
openAndCloseCaptures :: proc(data: rawptr) {
	run := (^OpenAndCloseRun)(data)
	for _ in 0 ..< 50 {
		message: [256]u8
		capture: X11Capture
		if _, ok := x11Open(&capture, run.displayName, {}, true, message[:]); !ok {
			sync.atomic_add(&run.failed, 1)
		}
		x11Close(&capture)
	}
}

@(test)
testX11CapturesOpenAndCloseOnSeveralThreads :: proc(t: ^testing.T) {
	test: TestDisplay
	if !startXvfb(t, &test) {
		return
	}
	defer stopXvfb(&test)
	run := OpenAndCloseRun {
		displayName = test.name,
	}
	// Three, because x11ErrorState has room for 32 captures in the whole process, and the tests
	// beside this one have up to 16 open.
	workers: [3]^thread.Thread
	started := 0
	for &worker in workers {
		worker = thread.create_and_start_with_data(&run, openAndCloseCaptures)
	}
	for worker in workers {
		if worker != nil {
			thread.join(worker)
			thread.destroy(worker)
			started += 1
		}
	}
	// Only now: the threads use this procedure's memory.
	assert(started == len(workers), fmt.tprintf("only %d threads started", started))
	assert(run.failed == 0, fmt.tprintf("%d captures did not open", run.failed))
}
