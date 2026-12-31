package client

// Screen sources (#89 design 8.2, #210, #211): what the platform can share and the monitors
// SDL knows, for the voice bar's Share screen button and its monitor picker (V-E), and the
// screen:* specs of video_source.odin. The Linux backends are in video_screen_linux.odin
// (screen:portal through the Wayland portal and PipeWire, screen:x11 through XShm), the
// Windows one in video_screen_dxgi.odin (screen:dxgi through DXGI Desktop Duplication, with
// its platform-neutral parts in video_screen_dxgi_logic.odin); each refuses the others'
// backends, and video_screen_other.odin refuses all of them elsewhere.
//
// Specs: screen:portal[@FPS], screen:x11[:INDEX][@FPS] and screen:dxgi[:INDEX][@FPS], INDEX
// being the position in videoScreenMonitors on every platform (default: the primary display),
// FPS the capture rate (default VIDEO_SCREEN_FPS_DEFAULT; the user's video_screen_fps is what
// V-D passes).

import "core:strconv"
import "core:strings"
import "vpx"
import SDL "vendor:sdl3"

// Why screen:dxgi does not open outside Windows.
VIDEO_SCREEN_DXGI_WINDOWS_ONLY :: "screen:dxgi captures the screen on Windows only"

// How this client shares a screen.
VideoScreenBackend :: enum {
	// Nothing to share with (no display session, or a platform without a backend yet).
	None,
	// Wayland: the desktop's portal shows its own picker (monitors and windows).
	Portal,
	// X11: the client lists the monitors (videoScreenMonitors) and captures one.
	X11,
	// Windows: DXGI Desktop Duplication of one monitor (videoScreenMonitors), as for X11.
	DXGI,
}

// One display as SDL reports it, or on X11 one monitor as RandR does. On X11 the bounds are root
// window pixels; on Windows desktop pixels, and handle is its HMONITOR (nil elsewhere), which
// screen:dxgi opens by.
VideoScreenMonitor :: struct {
	index:      int,
	id:         SDL.DisplayID,
	x:          int,
	y:          int,
	width:      int,
	height:     int,
	primary:    bool,
	handle:     rawptr,
	// X11 with RandR: the output, by which the share finds this monitor again whatever changed
	// since the list was read; else 0.
	output:     uint,
	nameBuffer: [128]u8,
	nameLength: int,
}

VideoScreenMonitor_name :: proc(monitor: ^VideoScreenMonitor) -> string {
	return string(monitor.nameBuffer[:monitor.nameLength])
}

// videoParseScreenSpec parses the part after "screen:".
videoParseScreenSpec :: proc(rest: string) -> (spec: VideoSourceSpec, ok: bool) {
	body, hasFPS, fpsText := strings.partition(rest, "@")
	fps := VIDEO_SCREEN_FPS_DEFAULT
	if hasFPS != "" {
		value, valueOK := strconv.parse_int(fpsText, 10)
		if !valueOK || value < 1 || value > VIDEO_SOURCE_MAX_FPS || fpsText[0] == '+' {
			return {}, false
		}
		fps = value
	}
	backend, colon, indexText := strings.partition(body, ":")
	kind: VideoSourceKind
	switch backend {
	case "portal":
		// The desktop's picker chooses: no index.
		if colon != "" {
			return {}, false
		}
		return {kind = .ScreenPortal, fps = fps, display = -1}, true
	case "x11":
		kind = .ScreenX11
	case "dxgi":
		kind = .ScreenDXGI
	case:
		return {}, false
	}
	display := -1
	if colon != "" {
		value, valueOK := strconv.parse_int(indexText, 10)
		if !valueOK || value < 0 || value > 63 || indexText[0] == '+' {
			return {}, false
		}
		display = value
	}
	return {kind = kind, fps = fps, display = display}, true
}

// videoScreenMonitors lists the monitors, the primary one first, and names SDL's video driver
// ("x11", "wayland", ...; borrowed from SDL). They are SDL's displays, but on X11 RandR's
// outputs as they are now (videoScreenX11Monitors), because SDL does not notice every change
// there. It needs SDL's video subsystem: the GUI has it; otherwise it is started for the call
// and stopped again (the headless harness). ok is false when SDL has no video, or the monitors
// could not be read.
videoScreenMonitors :: proc(
	allocator := context.allocator,
) -> (
	monitors: [dynamic]VideoScreenMonitor,
	driver: string,
	ok: bool,
) {
	started := false
	if .VIDEO not_in SDL.WasInit({.VIDEO}) {
		if !SDL.InitSubSystem({.VIDEO}) {
			return nil, "", false
		}
		started = true
	}
	defer if started {
		SDL.QuitSubSystem({.VIDEO})
	}
	driver = string(SDL.GetCurrentVideoDriver())
	// The driver's name is a static string in SDL, valid after the subsystem stops.
	when ODIN_OS == .Linux {
		if driver == "x11" {
			known: bool
			if monitors, known, ok = videoScreenX11Monitors("", allocator); known {
				return monitors, driver, ok
			}
		}
	}
	count: i32
	ids := SDL.GetDisplays(&count)
	if ids == nil {
		return nil, driver, false
	}
	defer SDL.free(ids)
	primary := SDL.GetPrimaryDisplay()
	monitors = make([dynamic]VideoScreenMonitor, 0, int(count), allocator)
	for index in 0 ..< int(count) {
		bounds: SDL.Rect
		if !SDL.GetDisplayBounds(ids[index], &bounds) {
			continue
		}
		monitor := VideoScreenMonitor {
			index   = len(monitors),
			id      = ids[index],
			x       = int(bounds.x),
			y       = int(bounds.y),
			width   = int(bounds.w),
			height  = int(bounds.h),
			primary = ids[index] == primary,
		}
		if name := SDL.GetDisplayName(ids[index]); name != nil {
			monitor.nameLength = copy(monitor.nameBuffer[:], string(name))
		}
		when ODIN_OS == .Windows {
			monitor.handle = SDL.GetPointerProperty(
				SDL.GetDisplayProperties(ids[index]),
				SDL.PROP_DISPLAY_WINDOWS_HMONITOR_POINTER,
				nil,
			)
		}
		append(&monitors, monitor)
	}
	return monitors, driver, true
}

// The monitor a spec's display index names (-1: the primary one, else the first).
videoScreenPickMonitor :: proc(
	monitors: []VideoScreenMonitor,
	display: int,
) -> (
	monitor: VideoScreenMonitor,
	ok: bool,
) {
	if display >= 0 {
		if display < len(monitors) {
			return monitors[display], true
		}
		return {}, false
	}
	for candidate in monitors {
		if candidate.primary {
			return candidate, true
		}
	}
	if len(monitors) > 0 {
		return monitors[0], true
	}
	return {}, false
}

// videoOpenScreenSpec opens a screen:* spec with the default options (the session bus, no
// restore token, the cursor drawn in). Call it on the thread that owns SDL's video (the
// window's, or the harness's main thread): X11 and DXGI find their monitor through SDL. V-D
// opens the portal through videoOpenScreenPortal instead, to pass the profile's restore token
// and keep the new one. errorText is in the temp allocator when it is not a literal.
videoOpenScreenSpec :: proc(
	spec: VideoSourceSpec,
	paced: bool,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	#partial switch spec.kind {
	case .ScreenPortal:
		result: VideoScreenOpenResult
		source, ok = videoOpenScreenPortal({fps = spec.fps, paced = paced}, &result, allocator)
		if !ok {
			errorText = strings.clone(VideoScreenOpenResult_error(&result), context.temp_allocator)
		}
		return
	case .ScreenX11:
		result: VideoScreenOpenResult
		source, ok = videoOpenScreenX11(
			{
				display = spec.display,
				output = spec.output,
				fps = spec.fps,
				paced = paced,
				drawCursor = true,
			},
			&result,
			allocator,
		)
		if !ok {
			errorText = strings.clone(VideoScreenOpenResult_error(&result), context.temp_allocator)
		}
		return
	case .ScreenDXGI:
		result: VideoScreenOpenResult
		source, ok = videoOpenScreenDXGI(
			{display = spec.display, fps = spec.fps, paced = paced},
			&result,
			allocator,
		)
		if !ok {
			errorText = strings.clone(VideoScreenOpenResult_error(&result), context.temp_allocator)
		}
		return
	}
	return {}, false, "not a screen source"
}

VideoScreenOpenStatus :: enum {
	Opened,
	// This system cannot share that way (no portal, no PipeWire, no X11, no DXGI output,
	// another platform).
	Unavailable,
	// The user closed the desktop's picker, or the open was cancelled: not an error to show.
	Cancelled,
	Failed,
}

// What a screen source is showing (the portal says; X11 and DXGI always share a monitor).
VideoScreenSourceType :: enum {
	Monitor,
	Window,
	Virtual,
}

// The outcome of opening a screen source.
VideoScreenOpenResult :: struct {
	status:         VideoScreenOpenStatus,
	sourceType:     VideoScreenSourceType,
	cursorEmbedded: bool,
	errorBuffer:    [256]u8,
	errorLength:    int,
	// After an opened portal share: the portal's new restore token, empty when it gave none.
	// Save it on the server with Server_setVideoScreenRestoreToken, also when empty, since the
	// token passed in is used up. After a failed or cancelled open keep the old one.
	restoreBuffer:  [VIDEO_SCREEN_RESTORE_TOKEN_MAX + 1]u8,
	restoreLength:  int,
}

VideoScreenOpenResult_error :: proc(result: ^VideoScreenOpenResult) -> string {
	return string(result.errorBuffer[:result.errorLength])
}

VideoScreenOpenResult_restoreToken :: proc(result: ^VideoScreenOpenResult) -> string {
	return string(result.restoreBuffer[:result.restoreLength])
}

@(private)
VideoScreenOpenResult_fail :: proc(
	result: ^VideoScreenOpenResult,
	status: VideoScreenOpenStatus,
	text: string,
) {
	result.status = status
	result.errorLength = copy(result.errorBuffer[:], text)
}

VideoScreenPortalOptions :: struct {
	// A dbus-daemon address (tests, the PipeWire container check); empty is the session bus.
	busAddress:          string,
	// Server_videoScreenRestoreToken of the server the share is for.
	restoreToken:        string,
	// Ask the desktop to remember the choice (and hand out a token). V-D passes true.
	persist:             bool,
	// Offer windows too where the desktop can share them (default: monitors and windows).
	monitorsOnly:        bool,
	// The capture rate (video_screen_fps); 0 is VIDEO_SCREEN_FPS_DEFAULT.
	fps:                 int,
	// Paced sources hand out a picture every 1/fps (repeating the last one while the screen
	// does not change, as compositors send only damaged frames); unpaced ones return at once.
	paced:               bool,
	// Set (atomically) from another thread to give up while the desktop's picker is open.
	cancel:              ^bool,
	// How long to wait for the stream's first picture after the picker; 0 is 10 s.
	firstFrameTimeoutMS: int,
}

VideoScreenX11Options :: struct {
	// The X display (empty: $DISPLAY).
	displayName: string,
	// The index in videoScreenMonitors (-1: the primary one), used unless output or rect is set.
	display:     int,
	// VideoScreenMonitor.output of the monitor to capture, or 0.
	output:      uint,
	// Root window pixels to capture (tests; zero takes the monitor's bounds).
	rect:        VideoScreenRect,
	fps:         int,
	paced:       bool,
	drawCursor:  bool,
}

VideoScreenDXGIOptions :: struct {
	// The index in videoScreenMonitors (-1: the primary display).
	display: int,
	// The most pictures a second (an unchanged desktop is repeated every
	// VIDEO_DXGI_IDLE_REPEAT_MS instead); 0 is VIDEO_SCREEN_FPS_DEFAULT.
	fps:     int,
	paced:   bool,
}

VideoScreenRect :: struct {
	x:      int,
	y:      int,
	width:  int,
	height: int,
}

// Counters of an open screen source (videoScreenSourceStats).
VideoScreenStats :: struct {
	// Pictures handed out, and how many of those repeated the last one (the screen did not
	// change in time).
	frames:           u64,
	repeated:         u64,
	// New pictures captured (X11: grabs; portal: copied out of PipeWire; DXGI: desktop updates).
	captured:         u64,
	width:            int,
	height:           int,
	format:           vpx.PixelFormat,
	// PipeWire's side (portal only): buffers delivered and skipped, formats negotiated.
	buffers:          u64,
	skipped:          u64,
	formatChanges:    u64,
	usesShm:          bool,
	cursorDrawn:      bool,
}
