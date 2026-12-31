#+build linux
package monitormock

// Changes the mode and the place of the one monitor of a private Xvfb display, as xrandr or a
// desktop's display settings do on a real one, for the tests of X11 screen capture
// (client/screencast and client). It takes only a display number that the tests use
// (DISPLAY_FIRST and up), never the desktop's own.

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:strconv"
import "core:strings"

DISPLAY_FIRST :: 100

Rect :: struct {
	x:      int,
	y:      int,
	width:  int,
	height: int,
}

@(private)
RR_ROTATE_0 :: 1

@(private)
XSymbols :: struct {
	OpenDisplay:   proc "c" (name: cstring) -> rawptr,
	CloseDisplay:  proc "c" (display: rawptr) -> c.int,
	DefaultScreen: proc "c" (display: rawptr) -> c.int,
	RootWindow:    proc "c" (display: rawptr, screen: c.int) -> c.ulong,
	Sync:          proc "c" (display: rawptr, discard: b32) -> c.int,
	GrabServer:    proc "c" (display: rawptr) -> c.int,
	UngrabServer:  proc "c" (display: rawptr) -> c.int,
	__handle:      dynlib.Library,
}

@(private)
XRRModeInfo :: struct {
	id:         c.ulong,
	width:      c.uint,
	height:     c.uint,
	dotClock:   c.ulong,
	hSyncStart: c.uint,
	hSyncEnd:   c.uint,
	hTotal:     c.uint,
	hSkew:      c.uint,
	vSyncStart: c.uint,
	vSyncEnd:   c.uint,
	vTotal:     c.uint,
	name:       cstring,
	nameLength: c.uint,
	modeFlags:  c.ulong,
}

@(private)
XRRScreenResources :: struct {
	timestamp:       c.ulong,
	configTimestamp: c.ulong,
	ncrtc:           c.int,
	crtcs:           [^]c.ulong,
	noutput:         c.int,
	outputs:         [^]c.ulong,
	nmode:           c.int,
	modes:           [^]XRRModeInfo,
}

@(private)
XRandRSymbols :: struct {
	RRGetScreenResourcesCurrent: proc "c" (
		display: rawptr,
		window: c.ulong,
	) -> ^XRRScreenResources,
	RRFreeScreenResources:       proc "c" (resources: ^XRRScreenResources),
	RRCreateMode:                proc "c" (
		display: rawptr,
		window: c.ulong,
		mode: ^XRRModeInfo,
	) -> c.ulong,
	RRAddOutputMode:             proc "c" (display: rawptr, output, mode: c.ulong),
	RRSetScreenSize:             proc "c" (
		display: rawptr,
		window: c.ulong,
		width, height, widthMM, heightMM: c.int,
	),
	RRSetCrtcConfig:             proc "c" (
		display: rawptr,
		resources: ^XRRScreenResources,
		crtc: c.ulong,
		timestamp: c.ulong,
		x, y: c.int,
		mode: c.ulong,
		rotation: c.ushort,
		outputs: [^]c.ulong,
		noutputs: c.int,
	) -> c.int,
	__handle:                    dynlib.Library,
}

Monitor :: struct {
	x11:     XSymbols,
	xrandr:  XRandRSymbols,
	// The connection that hold gives the server to, for drawing meanwhile.
	display: rawptr,
	root:    c.ulong,
}

// start connects to the private Xvfb display displayName (":150"). False without libXrandr.
start :: proc(monitor: ^Monitor, displayName: string) -> bool {
	number, isNumber := strconv.parse_int(strings.trim_prefix(displayName, ":"), 10)
	assert(isNumber && number >= DISPLAY_FIRST, "only a test's own X display")
	x11OK, xrandrOK: bool
	_, x11OK = dynlib.initialize_symbols(&monitor.x11, "libX11.so.6", "X")
	_, xrandrOK = dynlib.initialize_symbols(&monitor.xrandr, "libXrandr.so.2", "X")
	if !x11OK || !xrandrOK {
		stop(monitor)
		return false
	}
	name := strings.clone_to_cstring(displayName, context.temp_allocator)
	monitor.display = monitor.x11.OpenDisplay(name)
	if monitor.display == nil {
		stop(monitor)
		return false
	}
	monitor.root = monitor.x11.RootWindow(
		monitor.display,
		monitor.x11.DefaultScreen(monitor.display),
	)
	return true
}

stop :: proc(monitor: ^Monitor) {
	if monitor.display != nil {
		_ = monitor.x11.CloseDisplay(monitor.display)
	}
	if monitor.xrandr.__handle != nil {
		_ = dynlib.unload_library(monitor.xrandr.__handle)
	}
	if monitor.x11.__handle != nil {
		_ = dynlib.unload_library(monitor.x11.__handle)
	}
	monitor^ = {}
}

// hold stops every other client until release, as xrandr does for a whole change.
hold :: proc(monitor: ^Monitor) {
	_ = monitor.x11.GrabServer(monitor.display)
}

release :: proc(monitor: ^Monitor) {
	_ = monitor.x11.UngrabServer(monitor.display)
	_ = monitor.x11.Sync(monitor.display, false)
}

// turnOff takes the monitor off the screen; the root window keeps its size.
turnOff :: proc(monitor: ^Monitor) {
	configure(monitor, {}, 0)
}

// setMode makes the root window rootWidth × rootHeight (at most Xvfb's -screen size) and shows
// rect of it on the monitor. In the steps of xrandr, but without its server grab (hold): the
// monitor is off while the root window's size changes, and other clients can see that.
setMode :: proc(monitor: ^Monitor, rootWidth, rootHeight: int, rect: Rect) {
	mode := findMode(monitor, rect.width, rect.height)
	turnOff(monitor)
	monitor.xrandr.RRSetScreenSize(
		monitor.display,
		monitor.root,
		c.int(rootWidth),
		c.int(rootHeight),
		c.int(rootWidth / 4),
		c.int(rootHeight / 4),
	)
	configure(monitor, rect, mode)
}

@(private)
configure :: proc(monitor: ^Monitor, rect: Rect, mode: c.ulong) {
	resources := monitor.xrandr.RRGetScreenResourcesCurrent(monitor.display, monitor.root)
	assert(resources != nil && resources.ncrtc > 0 && resources.noutput > 0, "Xvfb has a monitor")
	defer monitor.xrandr.RRFreeScreenResources(resources)
	status := monitor.xrandr.RRSetCrtcConfig(
		monitor.display,
		resources,
		resources.crtcs[0],
		0,
		c.int(rect.x),
		c.int(rect.y),
		mode,
		RR_ROTATE_0,
		resources.outputs if mode != 0 else nil,
		1 if mode != 0 else 0,
	)
	assert(status == 0, fmt.tprintf("the X server refused the mode: %d", status))
	_ = monitor.x11.Sync(monitor.display, false)
}

// The mode of that size, made when the display has none yet.
@(private)
findMode :: proc(monitor: ^Monitor, width, height: int) -> c.ulong {
	resources := monitor.xrandr.RRGetScreenResourcesCurrent(monitor.display, monitor.root)
	assert(resources != nil && resources.noutput > 0, "Xvfb has a monitor")
	defer monitor.xrandr.RRFreeScreenResources(resources)
	for mode in resources.modes[:resources.nmode] {
		if int(mode.width) == width && int(mode.height) == height {
			return mode.id
		}
	}
	name := fmt.ctprintf("test-%dx%d", width, height)
	info := XRRModeInfo {
		width      = c.uint(width),
		height     = c.uint(height),
		dotClock   = c.ulong(width * height * 60),
		hSyncStart = c.uint(width),
		hSyncEnd   = c.uint(width),
		hTotal     = c.uint(width),
		vSyncStart = c.uint(height),
		vSyncEnd   = c.uint(height),
		vTotal     = c.uint(height),
		name       = name,
		nameLength = c.uint(len(name)),
	}
	id := monitor.xrandr.RRCreateMode(monitor.display, monitor.root, &info)
	monitor.xrandr.RRAddOutputMode(monitor.display, resources.outputs[0], id)
	return id
}
