#+build linux
package screencast

// X11 screen capture: one rectangle of the root window (a monitor's), read with MIT-SHM's
// XShmGetImage into a shared memory segment, or with XGetImage when the X server is not local.
// libX11 and libXext are loaded at runtime, so a Wayland-only system never needs them; XFixes
// (libXfixes, optional) gives the cursor's image, which is drawn into the picture. RandR
// (libXrandr, optional) tells when a monitor's mode or place changes: the capture then reads the
// rectangle of its monitor again and goes on, with pictures of the new size. The capture opens
// its own display connection and is used by one thread at a time; several may run on threads of
// their own (x11ExtensionLock). Pictures are 32-bit BGRx (or RGBx, by the visual's masks).

import "core:c"
import "core:dynlib"
import "core:sync"
import "core:sys/posix"
import "../dbusload"

@(private)
X11_LIBRARY :: "libX11.so.6"
@(private)
XEXT_LIBRARY :: "libXext.so.6"
@(private)
XFIXES_LIBRARY :: "libXfixes.so.3"
@(private)
XRANDR_LIBRARY :: "libXrandr.so.2"
// RRScreenChangeNotify is RandR's first event; the server sends it for every change of a CRTC
// (mode, place, rotation), also when the root window keeps its size.
@(private)
X11_RR_SCREEN_CHANGE_NOTIFY :: 0
@(private)
X11_RR_SCREEN_CHANGE_NOTIFY_MASK :: 1 << 0
// The most outputs that are read, and the most that may mirror each other and be followed.
@(private)
X11_MONITORS_MAX :: 64
@(private)
X11_FOLLOWED_MAX :: 16
// How often the monitors are read again when they change while they are read.
@(private)
X11_MONITORS_ATTEMPTS :: 4
@(private)
X11_ZPIXMAP :: 2
@(private)
X11_ALL_PLANES :: ~c.ulong(0)

X11Rect :: struct {
	x:      int,
	y:      int,
	width:  int,
	height: int,
}

// Layout of Xlib's XImage; only the fields before f are read, and f.destroy_image frees it
// (XDestroyImage is a macro).
@(private)
XImage :: struct {
	width:            c.int,
	height:           c.int,
	xoffset:          c.int,
	format:           c.int,
	data:             [^]u8,
	byte_order:       c.int,
	bitmap_unit:      c.int,
	bitmap_bit_order: c.int,
	bitmap_pad:       c.int,
	depth:            c.int,
	bytes_per_line:   c.int,
	bits_per_pixel:   c.int,
	red_mask:         c.ulong,
	green_mask:       c.ulong,
	blue_mask:        c.ulong,
	obdata:           rawptr,
	f:                struct {
		create_image:  rawptr,
		destroy_image: proc "c" (image: ^XImage) -> c.int,
		get_pixel:     rawptr,
		put_pixel:     rawptr,
		sub_image:     rawptr,
		add_pixel:     rawptr,
	},
}

@(private)
XShmSegmentInfo :: struct {
	shmseg:   c.ulong,
	shmid:    c.int,
	shmaddr:  [^]u8,
	readOnly: b32,
}

// Layout of XFixesCursorImage: pixels are premultiplied ARGB, one per unsigned long.
@(private)
XFixesCursorImage :: struct {
	x:             c.short,
	y:             c.short,
	width:         c.ushort,
	height:        c.ushort,
	xhot:          c.ushort,
	yhot:          c.ushort,
	cursor_serial: c.ulong,
	pixels:        [^]c.ulong,
	atom:          c.ulong,
	name:          cstring,
}

// XEvent is a union of every event, padded to 24 longs; only the type is read.
@(private)
XEvent :: struct #raw_union {
	type: c.int,
	pad:  [24]c.long,
}

// Layout of XRRScreenResources, up to the last field that is read.
@(private)
XRRScreenResources :: struct {
	timestamp:       c.ulong,
	configTimestamp: c.ulong,
	ncrtc:           c.int,
	crtcs:           [^]c.ulong,
	noutput:         c.int,
	outputs:         [^]c.ulong,
}

// Layout of XRROutputInfo, up to the last field that is read.
@(private)
XRROutputInfo :: struct {
	timestamp:  c.ulong,
	crtc:       c.ulong,
	name:       [^]u8,
	nameLength: c.int,
	widthMM:    c.ulong,
	heightMM:   c.ulong,
	connection: c.ushort,
}

// Layout of XRRCrtcInfo, up to the last field that is read. The rectangle is the one on the
// root window, already turned by the rotation. A CRTC that is off has no mode.
@(private)
XRRCrtcInfo :: struct {
	timestamp: c.ulong,
	x:         c.int,
	y:         c.int,
	width:     c.uint,
	height:    c.uint,
	mode:      c.ulong,
	rotation:  c.ushort,
	noutput:   c.int,
	outputs:   [^]c.ulong,
}

@(private)
XErrorHandler :: #type proc "c" (display: rawptr, event: rawptr) -> c.int

// Field names are the C names without the "X" prefix (dynlib.initialize_symbols).
@(private)
X11CaptureSymbols :: struct {
	OpenDisplay:     proc "c" (name: cstring) -> rawptr,
	CloseDisplay:    proc "c" (display: rawptr) -> c.int,
	DefaultScreen:   proc "c" (display: rawptr) -> c.int,
	RootWindow:      proc "c" (display: rawptr, screen: c.int) -> c.ulong,
	DefaultVisual:   proc "c" (display: rawptr, screen: c.int) -> rawptr,
	DefaultDepth:    proc "c" (display: rawptr, screen: c.int) -> c.int,
	DisplayString:   proc "c" (display: rawptr) -> cstring,
	GetGeometry:     proc "c" (
		display: rawptr,
		drawable: c.ulong,
		root: ^c.ulong,
		x, y: ^c.int,
		width, height, border, depth: ^c.uint,
	) -> c.int,
	GetImage:        proc "c" (
		display: rawptr,
		drawable: c.ulong,
		x, y: c.int,
		width, height: c.uint,
		planeMask: c.ulong,
		format: c.int,
	) -> ^XImage,
	Sync:            proc "c" (display: rawptr, discard: b32) -> c.int,
	Pending:         proc "c" (display: rawptr) -> c.int,
	NextEvent:       proc "c" (display: rawptr, event: ^XEvent) -> c.int,
	Free:            proc "c" (data: rawptr) -> c.int,
	InternAtom:      proc "c" (display: rawptr, name: cstring, onlyIfExists: b32) -> c.ulong,
	SetErrorHandler: proc "c" (handler: XErrorHandler) -> XErrorHandler,
	__handle:        dynlib.Library,
}

@(private)
XShmSymbols :: struct {
	ShmQueryExtension: proc "c" (display: rawptr) -> b32,
	ShmCreateImage:    proc "c" (
		display: rawptr,
		visual: rawptr,
		depth: c.uint,
		format: c.int,
		data: rawptr,
		info: ^XShmSegmentInfo,
		width, height: c.uint,
	) -> ^XImage,
	ShmAttach:         proc "c" (display: rawptr, info: ^XShmSegmentInfo) -> b32,
	ShmDetach:         proc "c" (display: rawptr, info: ^XShmSegmentInfo) -> b32,
	ShmGetImage:       proc "c" (
		display: rawptr,
		drawable: c.ulong,
		image: ^XImage,
		x, y: c.int,
		planeMask: c.ulong,
	) -> b32,
	__handle:          dynlib.Library,
}

@(private)
XFixesSymbols :: struct {
	FixesQueryExtension:  proc "c" (display: rawptr, eventBase, errorBase: ^c.int) -> b32,
	FixesGetCursorImage:  proc "c" (display: rawptr) -> ^XFixesCursorImage,
	__handle:             dynlib.Library,
}

@(private)
XRandRSymbols :: struct {
	RRQueryExtension:            proc "c" (display: rawptr, eventBase, errorBase: ^c.int) -> b32,
	RRQueryVersion:              proc "c" (display: rawptr, major, minor: ^c.int) -> c.int,
	RRSelectInput:               proc "c" (display: rawptr, window: c.ulong, mask: c.int),
	RRGetScreenResourcesCurrent: proc "c" (
		display: rawptr,
		window: c.ulong,
	) -> ^XRRScreenResources,
	RRFreeScreenResources:       proc "c" (resources: ^XRRScreenResources),
	RRGetCrtcInfo:               proc "c" (
		display: rawptr,
		resources: ^XRRScreenResources,
		crtc: c.ulong,
	) -> ^XRRCrtcInfo,
	RRFreeCrtcInfo:              proc "c" (info: ^XRRCrtcInfo),
	RRGetOutputPrimary:          proc "c" (display: rawptr, window: c.ulong) -> c.ulong,
	RRGetOutputInfo:             proc "c" (
		display: rawptr,
		resources: ^XRRScreenResources,
		output: c.ulong,
	) -> ^XRROutputInfo,
	RRFreeOutputInfo:            proc "c" (info: ^XRROutputInfo),
	RRGetOutputProperty:         proc "c" (
		display: rawptr,
		output, property: c.ulong,
		offset, length: c.long,
		delete, pending: b32,
		requestedType: c.ulong,
		actualType: ^c.ulong,
		actualFormat: ^c.int,
		items, bytesAfter: ^c.ulong,
		value: ^[^]u8,
	) -> c.int,
	__handle:                    dynlib.Library,
}

X11Capture :: struct {
	x11:            X11CaptureSymbols,
	xshm:           XShmSymbols,
	xfixes:         XFixesSymbols,
	xrandr:         XRandRSymbols,
	display:        rawptr,
	root:           c.ulong,
	visual:         rawptr,
	depth:          c.int,
	rect:           X11Rect,
	format:         PixelFormat,
	// The server has MIT-SHM; usesShm: the picture's image is in shared memory now.
	hasShm:         bool,
	usesShm:        bool,
	hasCursor:      bool,
	drawCursor:     bool,
	// The RandR outputs that showed the rectangle at the start: the monitor that is followed, or
	// several that mirror each other. None when nothing is followed.
	followed:       [X11_FOLLOWED_MAX]c.ulong,
	followedCount:  int,
	randrEvents:    c.int,
	// The monitor's rectangle may be another one now: read it before the next grab.
	rectStale:      bool,
	shmImage:       ^XImage,
	shmInfo:        XShmSegmentInfo,
	shmAttached:    bool,
	// The fallback's last image (freed at the next grab).
	plainImage:     ^XImage,
	previousHandler: XErrorHandler,
	handlerSet:     bool,
}

// One captured picture, borrowed until the next x11Grab or x11Close.
X11Frame :: struct {
	format: PixelFormat,
	data:   [^]u8,
	stride: int,
	width:  int,
	height: int,
}

// libXext keeps one list of displays for the whole process (xge_info in its Xge.c). It frees the
// list when the last display on it closes, without a lock, and another thread that is adding its
// display then writes into freed memory (#381). So a capture's display is added (by the first
// call to libXext) and closed under this lock. SDL's display is on the same list and does not
// take the lock: the client opens and closes captures on the thread that SDL's window is on.
@(private)
x11ExtensionLock: sync.Mutex

// The error handler: Xlib's default one exits the process, and a capture must never take the
// client down (an X error on another connection goes to the handler that was installed
// before ours). Errors on capture connections are counted and the grab fails.
@(private)
x11ErrorState: struct {
	mutex:    sync.Mutex,
	displays: [32]rawptr,
	errors:   [32]int,
	previous: XErrorHandler,
	users:    int,
}

@(private)
x11HandleError :: proc "c" (display: rawptr, event: rawptr) -> c.int {
	sync.mutex_lock(&x11ErrorState.mutex)
	previous := x11ErrorState.previous
	for candidate, index in x11ErrorState.displays {
		if candidate == display && display != nil {
			x11ErrorState.errors[index] += 1
			sync.mutex_unlock(&x11ErrorState.mutex)
			return 0
		}
	}
	sync.mutex_unlock(&x11ErrorState.mutex)
	if previous != nil {
		return previous(display, event)
	}
	return 0
}

@(private)
x11TrackDisplay :: proc(capture: ^X11Capture) -> bool {
	sync.mutex_lock(&x11ErrorState.mutex)
	defer sync.mutex_unlock(&x11ErrorState.mutex)
	for candidate, index in x11ErrorState.displays {
		if candidate == nil {
			x11ErrorState.displays[index] = capture.display
			x11ErrorState.errors[index] = 0
			if x11ErrorState.users == 0 {
				x11ErrorState.previous = capture.x11.SetErrorHandler(x11HandleError)
			}
			x11ErrorState.users += 1
			capture.handlerSet = true
			return true
		}
	}
	return false
}

@(private)
x11UntrackDisplay :: proc(capture: ^X11Capture) {
	if !capture.handlerSet {
		return
	}
	sync.mutex_lock(&x11ErrorState.mutex)
	defer sync.mutex_unlock(&x11ErrorState.mutex)
	for candidate, index in x11ErrorState.displays {
		if candidate == capture.display {
			x11ErrorState.displays[index] = nil
		}
	}
	x11ErrorState.users -= 1
	if x11ErrorState.users == 0 {
		// Put the earlier handler back only when ours is still the installed one.
		current := capture.x11.SetErrorHandler(x11ErrorState.previous)
		if current != x11HandleError {
			_ = capture.x11.SetErrorHandler(current)
		}
		x11ErrorState.previous = nil
	}
	capture.handlerSet = false
}

// Takes the error count of the capture's display (since the last call).
@(private)
x11TakeErrors :: proc(capture: ^X11Capture) -> int {
	sync.mutex_lock(&x11ErrorState.mutex)
	defer sync.mutex_unlock(&x11ErrorState.mutex)
	for candidate, index in x11ErrorState.displays {
		if candidate == capture.display {
			count := x11ErrorState.errors[index]
			x11ErrorState.errors[index] = 0
			return count
		}
	}
	return 0
}

@(private)
x11SymbolsComplete :: proc(symbols: rawptr, size: int) -> bool {
	count := (size - size_of(dynlib.Library)) / size_of(rawptr)
	pointers := cast([^]rawptr)symbols
	for index in 0 ..< count {
		if pointers[index] == nil {
			return false
		}
	}
	return true
}

// x11Available reports whether libX11 and libXext load (not whether a display is reachable).
x11Available :: proc() -> bool {
	x11: X11CaptureSymbols
	xshm: XShmSymbols
	_, x11OK := dynlib.initialize_symbols(&x11, X11_LIBRARY, "X")
	_, xshmOK := dynlib.initialize_symbols(&xshm, XEXT_LIBRARY, "X")
	defer if x11.__handle != nil {
		_ = dynlib.unload_library(x11.__handle)
	}
	defer if xshm.__handle != nil {
		_ = dynlib.unload_library(xshm.__handle)
	}
	return(
		x11OK &&
		xshmOK &&
		x11SymbolsComplete(&x11, size_of(x11)) &&
		x11SymbolsComplete(&xshm, size_of(xshm)) \
	)
}

// x11Connect loads libX11 and opens displayName (empty: $DISPLAY). message gets the reason on
// failure; x11Close then cleans up.
@(private)
x11Connect :: proc(
	capture: ^X11Capture,
	displayName: string,
	message: []u8,
) -> (
	length: int,
	ok: bool,
) {
	_, x11OK := dynlib.initialize_symbols(&capture.x11, X11_LIBRARY, "X")
	if !x11OK || !x11SymbolsComplete(&capture.x11, size_of(capture.x11)) {
		length = len(
			dbusload.bprint(message, "%s not found (%s)", X11_LIBRARY, dynlib.last_error()),
		)
		return length, false
	}
	nameBuffer: [256]u8
	name: cstring = nil
	if len(displayName) > 0 {
		name = dbusload.cstringIn(nameBuffer[:], displayName)
	}
	capture.display = capture.x11.OpenDisplay(name)
	if capture.display == nil {
		return len(dbusload.bprint(message, "cannot open the X display")), false
	}
	if !x11TrackDisplay(capture) {
		return len(dbusload.bprint(message, "too many X11 screen captures at once")), false
	}
	screen := capture.x11.DefaultScreen(capture.display)
	capture.root = capture.x11.RootWindow(capture.display, screen)
	return 0, true
}

// x11Open opens displayName (empty: $DISPLAY) and prepares to capture a monitor: output, as
// x11ListMonitors gave it, wherever it is now, or else rect of the root window (a zero rect is the
// whole root, whatever monitors it has). An output is followed, and so is a rect that is a
// monitor's (x11FollowsMonitor). An output that is off by now is refused: what is at its old place
// can be another monitor. drawCursor draws the pointer in when XFixes is there. message gets the
// reason on failure.
x11Open :: proc(
	capture: ^X11Capture,
	displayName: string,
	rect: X11Rect,
	drawCursor: bool,
	message: []u8,
	output: c.ulong = 0,
) -> (
	length: int,
	ok: bool,
) {
	capture^ = {}
	if length, ok = x11Connect(capture, displayName, message); !ok {
		x11Close(capture)
		return
	}
	_, xshmOK := dynlib.initialize_symbols(&capture.xshm, XEXT_LIBRARY, "X")
	if !xshmOK || !x11SymbolsComplete(&capture.xshm, size_of(capture.xshm)) {
		// Without libXext the slower XGetImage still works.
		if capture.xshm.__handle != nil {
			_ = dynlib.unload_library(capture.xshm.__handle)
		}
		capture.xshm = {}
	}
	screen := capture.x11.DefaultScreen(capture.display)
	capture.visual = capture.x11.DefaultVisual(capture.display, screen)
	capture.depth = capture.x11.DefaultDepth(capture.display, screen)
	capture.rect = rect
	if output != 0 || (rect.width > 0 && rect.height > 0) {
		if !x11FollowMonitor(capture, output) && output != 0 {
			x11Close(capture)
			return len(dbusload.bprint(message, "the monitors changed; share it again")), false
		}
	}
	rootWidth, rootHeight, geometryOK := x11RootSize(capture)
	if !geometryOK {
		x11Close(capture)
		return len(dbusload.bprint(message, "cannot read the X screen's size")), false
	}
	if capture.rect.width <= 0 || capture.rect.height <= 0 {
		capture.rect = {0, 0, rootWidth, rootHeight}
	}
	// A followed monitor that changed since is read again at the first grab.
	if !x11FollowsMonitor(capture) && !x11RectInside(capture.rect, rootWidth, rootHeight) {
		x11Close(capture)
		return len(dbusload.bprint(message, "the monitor is outside the X screen")), false
	}
	if capture.depth != 24 && capture.depth != 32 {
		x11Close(capture)
		text := dbusload.bprint(message, "the X screen's depth %d is not supported", capture.depth)
		return len(text), false
	}
	if capture.xshm.__handle != nil {
		sync.mutex_lock(&x11ExtensionLock)
		capture.hasShm = bool(capture.xshm.ShmQueryExtension(capture.display))
		sync.mutex_unlock(&x11ExtensionLock)
		capture.usesShm = capture.hasShm && x11CreateShmImage(capture)
	}
	capture.drawCursor = drawCursor
	if drawCursor {
		_, fixesOK := dynlib.initialize_symbols(&capture.xfixes, XFIXES_LIBRARY, "X")
		eventBase, errorBase: c.int
		if fixesOK &&
		   x11SymbolsComplete(&capture.xfixes, size_of(capture.xfixes)) &&
		   capture.xfixes.FixesQueryExtension(capture.display, &eventBase, &errorBase) {
			capture.hasCursor = true
		} else if capture.xfixes.__handle != nil {
			_ = dynlib.unload_library(capture.xfixes.__handle)
			capture.xfixes = {}
		}
	}
	return 0, true
}

// Loads libXrandr and asks for the monitors' changes, before any look at them, so that no change
// falls between the two. False without the library or RandR 1.3. The library stays until x11Close:
// closing a display that RandR was used on calls into it.
@(private)
x11StartRandR :: proc(capture: ^X11Capture) -> bool {
	_, loaded := dynlib.initialize_symbols(&capture.xrandr, XRANDR_LIBRARY, "X")
	if !loaded || !x11SymbolsComplete(&capture.xrandr, size_of(capture.xrandr)) {
		if capture.xrandr.__handle != nil {
			_ = dynlib.unload_library(capture.xrandr.__handle)
		}
		capture.xrandr = {}
		return false
	}
	errorBase, major, minor: c.int
	// libXrandr keeps a list of displays too, made at the first call.
	sync.mutex_lock(&x11ExtensionLock)
	present := capture.xrandr.RRQueryExtension(capture.display, &capture.randrEvents, &errorBase)
	sync.mutex_unlock(&x11ExtensionLock)
	if !present ||
	   capture.xrandr.RRQueryVersion(capture.display, &major, &minor) == 0 ||
	   major < 1 ||
	   (major == 1 && minor < 3) {
		return false
	}
	capture.xrandr.RRSelectInput(capture.display, capture.root, X11_RR_SCREEN_CHANGE_NOTIFY_MASK)
	return true
}

// Finds output and takes the rectangle that it shows now, or without one keeps the capture's
// rectangle; then follows every output that shows it. False when nothing is followed: no RandR
// 1.3, the output is off, the rectangle is no monitor's, or the monitors kept changing.
@(private)
x11FollowMonitor :: proc(capture: ^X11Capture, output: c.ulong) -> bool {
	defer _ = x11TakeErrors(capture)
	if !x11StartRandR(capture) {
		return false
	}
	buffer: [X11_MONITORS_MAX]X11Monitor
	if monitors, ok := x11ReadMonitors(capture, buffer[:]); ok {
		found := output == 0
		for monitor in monitors {
			if output != 0 && monitor.output == output {
				capture.rect = monitor.rect
				found = true
			}
		}
		if found {
			capture.followedCount = x11MonitorsShowing(monitors, capture.rect, capture.followed[:])
		}
	}
	if capture.followedCount == 0 {
		// Nobody would take the events from Xlib's queue.
		capture.xrandr.RRSelectInput(capture.display, capture.root, 0)
		_ = capture.x11.Sync(capture.display, true)
	}
	return capture.followedCount > 0
}

// An output that is on, and what it shows of the root window.
@(private)
X11Monitor :: struct {
	output: c.ulong,
	rect:   X11Rect,
}

// The outputs that show exactly rect, into followed; how many. More than one when monitors mirror
// each other: they show the same picture, so nobody can tell from it which one was chosen.
// 0 too when they do not fit.
@(private)
x11MonitorsShowing :: proc(
	monitors: []X11Monitor,
	rect: X11Rect,
	followed: []c.ulong,
) -> (
	count: int,
) {
	for monitor in monitors {
		if monitor.rect != rect {
			continue
		}
		if count == len(followed) {
			return 0
		}
		followed[count] = monitor.output
		count += 1
	}
	return count
}

@(private)
X11FollowedState :: enum {
	Shown,
	// None of them is on.
	Gone,
	// Monitors that mirrored each other no longer show the same: going on with one of them could
	// show a monitor that the person did not choose.
	Split,
}

// Where the followed outputs are now.
@(private)
x11FollowedRect :: proc(
	monitors: []X11Monitor,
	followed: []c.ulong,
) -> (
	rect: X11Rect,
	state: X11FollowedState,
) {
	shown := 0
	for output in followed {
		for monitor in monitors {
			if monitor.output != output {
				continue
			}
			if shown > 0 && monitor.rect != rect {
				return {}, .Split
			}
			rect = monitor.rect
			shown += 1
			break
		}
	}
	switch shown {
	case 0:
		return {}, .Gone
	case len(followed):
		return rect, .Shown
	}
	return {}, .Split
}

// Reads the outputs that are on, all of one moment: it reads them again when a change came
// meanwhile. False (and the rectangle stays stale) when they kept changing or are too many.
@(private)
x11ReadMonitors :: proc(capture: ^X11Capture, buffer: []X11Monitor) -> ([]X11Monitor, bool) {
	for _ in 0 ..< X11_MONITORS_ATTEMPTS {
		capture.rectStale = false
		count, ok := x11ReadMonitorsOnce(capture, buffer)
		x11TakeEvents(capture)
		if ok && !capture.rectStale {
			return buffer[:count], true
		}
	}
	capture.rectStale = true
	return nil, false
}

@(private)
x11ReadMonitorsOnce :: proc(capture: ^X11Capture, buffer: []X11Monitor) -> (count: int, ok: bool) {
	// A CRTC that goes away between the two requests is an X error, not a reason to end.
	defer _ = x11TakeErrors(capture)
	resources := capture.xrandr.RRGetScreenResourcesCurrent(capture.display, capture.root)
	if resources == nil {
		return 0, false
	}
	defer capture.xrandr.RRFreeScreenResources(resources)
	for crtc in resources.crtcs[:resources.ncrtc] {
		info := capture.xrandr.RRGetCrtcInfo(capture.display, resources, crtc)
		if info == nil {
			return 0, false
		}
		defer capture.xrandr.RRFreeCrtcInfo(info)
		if info.mode == 0 {
			continue
		}
		rect := X11Rect{int(info.x), int(info.y), int(info.width), int(info.height)}
		for output in info.outputs[:info.noutput] {
			if count == len(buffer) {
				return 0, false
			}
			buffer[count] = {output, rect}
			count += 1
		}
	}
	// In the server's order of the outputs, which is the order of SDL's displays.
	sorted := 0
	for output in resources.outputs[:resources.noutput] {
		for index in sorted ..< count {
			if buffer[index].output == output {
				buffer[index], buffer[sorted] = buffer[sorted], buffer[index]
				sorted += 1
				break
			}
		}
	}
	return count, true
}

// Takes the events that came for the capture's display; a change of a monitor marks the
// rectangle as stale.
@(private)
x11TakeEvents :: proc(capture: ^X11Capture) {
	for capture.x11.Pending(capture.display) > 0 {
		event: XEvent
		_ = capture.x11.NextEvent(capture.display, &event)
		if event.type == capture.randrEvents + X11_RR_SCREEN_CHANGE_NOTIFY {
			capture.rectStale = true
		}
	}
}

// Reads the followed monitor's rectangle again, and makes the shared memory image again when
// the size is another one.
@(private)
x11ReadMonitorAgain :: proc(capture: ^X11Capture) -> X11FollowedState {
	buffer: [X11_MONITORS_MAX]X11Monitor
	monitors, ok := x11ReadMonitors(capture, buffer[:])
	if !ok {
		return .Gone
	}
	rect, state := x11FollowedRect(monitors, capture.followed[:capture.followedCount])
	if state != .Shown {
		capture.rectStale = true
		return state
	}
	resized := rect.width != capture.rect.width || rect.height != capture.rect.height
	capture.rect = rect
	if resized && capture.hasShm {
		x11DestroyShmImage(capture)
		// Without shared memory of this size the slower XGetImage goes on until the next one.
		capture.usesShm = x11CreateShmImage(capture)
	}
	return .Shown
}

@(private)
x11RectInside :: proc(rect: X11Rect, rootWidth, rootHeight: int) -> bool {
	return(
		rect.x >= 0 &&
		rect.y >= 0 &&
		rect.width > 0 &&
		rect.height > 0 &&
		rect.x + rect.width <= rootWidth &&
		rect.y + rect.height <= rootHeight \
	)
}

@(private)
x11RootSize :: proc(capture: ^X11Capture) -> (width, height: int, ok: bool) {
	root: c.ulong
	x, y: c.int
	rootWidth, rootHeight, border, depth: c.uint
	if capture.x11.GetGeometry(
		   capture.display,
		   capture.root,
		   &root,
		   &x,
		   &y,
		   &rootWidth,
		   &rootHeight,
		   &border,
		   &depth,
	   ) ==
	   0 {
		return 0, 0, false
	}
	return int(rootWidth), int(rootHeight), true
}

@(private)
x11CreateShmImage :: proc(capture: ^X11Capture) -> bool {
	image := capture.xshm.ShmCreateImage(
		capture.display,
		capture.visual,
		c.uint(capture.depth),
		X11_ZPIXMAP,
		nil,
		&capture.shmInfo,
		c.uint(capture.rect.width),
		c.uint(capture.rect.height),
	)
	if image == nil {
		return false
	}
	size := uint(image.bytes_per_line) * uint(image.height)
	// posix.SHM_Flags names only shmat's bits; shmget takes IPC_CREAT and the mode too.
	flags := transmute(posix.SHM_Flags)c.int(posix.IPC_CREAT | 0o600)
	id := posix.shmget(posix.IPC_PRIVATE, c.size_t(size), flags)
	if id < 0 {
		_ = image.f.destroy_image(image)
		return false
	}
	address := posix.shmat(id, nil, {})
	if address == rawptr(~uintptr(0)) {
		_ = posix.shmctl(id, .RMID, nil)
		_ = image.f.destroy_image(image)
		return false
	}
	capture.shmInfo.shmid = c.int(id)
	capture.shmInfo.shmaddr = cast([^]u8)address
	capture.shmInfo.readOnly = false
	image.data = capture.shmInfo.shmaddr
	attached := capture.xshm.ShmAttach(capture.display, &capture.shmInfo)
	_ = capture.x11.Sync(capture.display, false)
	// Marked for removal now: it goes away when both sides detach, also after a crash.
	_ = posix.shmctl(id, .RMID, nil)
	if !attached || x11TakeErrors(capture) > 0 {
		image.data = nil
		_ = image.f.destroy_image(image)
		_ = posix.shmdt(address)
		capture.shmInfo = {}
		return false
	}
	capture.shmImage = image
	capture.shmAttached = true
	return true
}

@(private)
x11ImageFormat :: proc(image: ^XImage) -> PixelFormat {
	if image.bits_per_pixel != 32 {
		return .None
	}
	switch {
	case image.red_mask == 0xff0000 && image.green_mask == 0xff00 && image.blue_mask == 0xff:
		return .BGRX
	case image.red_mask == 0xff && image.green_mask == 0xff00 && image.blue_mask == 0xff0000:
		return .RGBX
	}
	return .None
}

@(private)
x11DestroyShmImage :: proc(capture: ^X11Capture) {
	if capture.shmAttached {
		_ = capture.xshm.ShmDetach(capture.display, &capture.shmInfo)
		_ = capture.x11.Sync(capture.display, false)
		capture.shmAttached = false
	}
	if capture.shmImage != nil {
		capture.shmImage.data = nil
		_ = capture.shmImage.f.destroy_image(capture.shmImage)
		capture.shmImage = nil
	}
	if capture.shmInfo.shmaddr != nil {
		_ = posix.shmdt(capture.shmInfo.shmaddr)
	}
	capture.shmInfo = {}
}

X11GrabResult :: enum {
	Frame,
	// The rectangle no longer fits the X screen (a mode change) and no monitor is followed, or
	// followed monitors that mirrored each other no longer do: reopen with new bounds.
	Moved,
	// The followed monitor is not on the screen now. It may be back at a later grab: programs
	// that set modes turn a monitor off first.
	MonitorGone,
	// While a monitor is followed (x11FollowsMonitor) this can be a mode change that came
	// between the look at the rectangle and the grab, as MonitorGone can; the next grab reads the
	// rectangle again.
	Error,
}

// x11Grab captures the rectangle now: the followed monitor's as it is now, so the frame's size
// can change from one grab to the next. The frame borrows the capture's image.
x11Grab :: proc(capture: ^X11Capture, frame: ^X11Frame) -> X11GrabResult {
	rootWidth, rootHeight, geometryOK := x11RootSize(capture)
	if !geometryOK {
		return .Error
	}
	follows := x11FollowsMonitor(capture)
	if follows {
		// After the root's size: a change before that answer has its event in the queue now.
		x11TakeEvents(capture)
		if capture.rectStale {
			switch x11ReadMonitorAgain(capture) {
			case .Shown:
			case .Gone:
				return .MonitorGone
			case .Split:
				return .Moved
			}
			rootWidth, rootHeight, geometryOK = x11RootSize(capture)
			if !geometryOK {
				return .Error
			}
		}
	}
	if !x11RectInside(capture.rect, rootWidth, rootHeight) {
		if !follows {
			return .Moved
		}
		capture.rectStale = true
		return .MonitorGone
	}
	result := x11GrabRect(capture, frame)
	if result == .Error {
		capture.rectStale = true
	} else if follows {
		// The server may have changed the monitors after the look above and before it read the
		// picture or the pointer. The rectangle can then be another monitor's part of the root, and
		// that picture is never handed out. Such a change has its event in the queue before the
		// answers.
		x11TakeEvents(capture)
		if capture.rectStale {
			return .MonitorGone
		}
	}
	return result
}

// Captures the rectangle, which is inside the root window as far as the capture knows. The
// server refuses one that is not (BadMatch), so nothing outside of the root is read.
@(private)
x11GrabRect :: proc(capture: ^X11Capture, frame: ^X11Frame) -> X11GrabResult {
	image: ^XImage
	if capture.usesShm {
		image = capture.shmImage
		if !capture.xshm.ShmGetImage(
			capture.display,
			capture.root,
			image,
			c.int(capture.rect.x),
			c.int(capture.rect.y),
			X11_ALL_PLANES,
		) {
			_ = x11TakeErrors(capture)
			return .Error
		}
	} else {
		if capture.plainImage != nil {
			_ = capture.plainImage.f.destroy_image(capture.plainImage)
			capture.plainImage = nil
		}
		image = capture.x11.GetImage(
			capture.display,
			capture.root,
			c.int(capture.rect.x),
			c.int(capture.rect.y),
			c.uint(capture.rect.width),
			c.uint(capture.rect.height),
			X11_ALL_PLANES,
			X11_ZPIXMAP,
		)
		if image == nil {
			_ = x11TakeErrors(capture)
			return .Error
		}
		capture.plainImage = image
	}
	if x11TakeErrors(capture) > 0 {
		return .Error
	}
	format := x11ImageFormat(image)
	if format == .None {
		return .Error
	}
	capture.format = format
	frame^ = {
		format = format,
		data   = image.data,
		stride = int(image.bytes_per_line),
		width  = int(image.width),
		height = int(image.height),
	}
	if capture.hasCursor {
		x11DrawCursor(capture, frame)
	}
	return .Frame
}

// Blends the pointer's image (premultiplied ARGB) into the frame.
@(private)
x11DrawCursor :: proc(capture: ^X11Capture, frame: ^X11Frame) {
	cursor := capture.xfixes.FixesGetCursorImage(capture.display)
	if cursor == nil {
		return
	}
	defer _ = capture.x11.Free(cursor)
	left := int(cursor.x) - int(cursor.xhot) - capture.rect.x
	top := int(cursor.y) - int(cursor.yhot) - capture.rect.y
	redShift, blueShift: uint = 16, 0
	if frame.format == .RGBX {
		redShift, blueShift = 0, 16
	}
	for row in 0 ..< int(cursor.height) {
		y := top + row
		if y < 0 || y >= frame.height {
			continue
		}
		line := cast([^]u32)rawptr(&frame.data[y * frame.stride])
		for column in 0 ..< int(cursor.width) {
			x := left + column
			if x < 0 || x >= frame.width {
				continue
			}
			argb := u32(cursor.pixels[row * int(cursor.width) + column])
			alpha := argb >> 24
			if alpha == 0 {
				continue
			}
			pixel := line[x]
			inverse := 255 - alpha
			out: u32
			// Premultiplied: out = cursor + destination × (1 − alpha), per channel.
			for shift, index in ([3]uint{16, 8, 0}) {
				source := (argb >> shift) & 0xff
				destinationShift := shift
				if index == 0 {
					destinationShift = redShift
				} else if index == 2 {
					destinationShift = blueShift
				}
				destination := (pixel >> destinationShift) & 0xff
				value := min(source + destination * inverse / 255, 255)
				out |= value << destinationShift
			}
			line[x] = out | (pixel & 0xff000000)
		}
	}
}

// Whether frames come through MIT-SHM (false: the slower XGetImage).
x11UsesShm :: proc(capture: ^X11Capture) -> bool {
	return capture.usesShm
}

// Whether the pointer is drawn into the frames.
x11DrawsCursor :: proc(capture: ^X11Capture) -> bool {
	return capture.hasCursor
}

// Whether the capture follows its monitor through mode changes and moves.
x11FollowsMonitor :: proc(capture: ^X11Capture) -> bool {
	return capture.followedCount > 0
}

// The rectangle being captured.
x11Rect :: proc(capture: ^X11Capture) -> X11Rect {
	return capture.rect
}

x11Close :: proc(capture: ^X11Capture) {
	if capture.display != nil {
		x11DestroyShmImage(capture)
		if capture.plainImage != nil {
			_ = capture.plainImage.f.destroy_image(capture.plainImage)
		}
		x11UntrackDisplay(capture)
		sync.mutex_lock(&x11ExtensionLock)
		_ = capture.x11.CloseDisplay(capture.display)
		sync.mutex_unlock(&x11ExtensionLock)
	}
	if capture.xrandr.__handle != nil {
		_ = dynlib.unload_library(capture.xrandr.__handle)
	}
	if capture.xfixes.__handle != nil {
		_ = dynlib.unload_library(capture.xfixes.__handle)
	}
	if capture.xshm.__handle != nil {
		_ = dynlib.unload_library(capture.xshm.__handle)
	}
	if capture.x11.__handle != nil {
		_ = dynlib.unload_library(capture.x11.__handle)
	}
	capture^ = {}
}
