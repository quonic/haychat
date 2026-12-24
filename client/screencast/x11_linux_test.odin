#+build linux
package screencast

// X11 capture on a private Xvfb display: a known pattern drawn on the root window is read
// back through MIT-SHM, for a monitor-sized rectangle and the whole root, with the cursor
// drawn in through XFixes. Without Xvfb the tests skip, unless
// HAYCHAT_REQUIRE_SCREENCAST_TESTS=1 makes that a failure.

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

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
	// Three, because x11ErrorState has room for eight captures in the whole process, and the
	// tests beside this one have up to five open.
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
