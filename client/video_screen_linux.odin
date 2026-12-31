#+build linux
package client

// Screen sources on Linux (#89 design 8.2, #210), built on client/screencast:
//
// - screen:portal: the Wayland portal's ScreenCast session (the desktop's own picker:
//   monitors, and windows where it offers them; the cursor embedded where it can; the profile's
//   restore token per server) and its PipeWire stream through libhaychat-screencast.so.
//   Compositors send a picture only when the screen changed, so a paced source hands out the
//   last picture again when no new one came in time: the encoder sees a steady rate (cheap for
//   VP9's screen mode) and a keyframe request is answered without waiting for a change. The
//   stream's size may change (a window resized, a monitor's mode); each frame carries its
//   size and the sender reconfigures. The source ends (EndOfStream, lastError saying why)
//   when the user stops sharing from the desktop (the portal's Closed signal), the stream
//   ends or the portal's connection closes; a PipeWire failure is Error.
// - screen:x11: XShm of one monitor's rectangle of the root window, the monitor found by its
//   RandR output when the source opens (without RandR 1.3 by the bounds that SDL knows; on the
//   main thread: SDL's display calls belong there); BGRx at the requested rate, the cursor drawn
//   in through XFixes. With RandR it follows the monitor through mode changes and moves (each
//   frame carries its size), and ends when the monitor has been off the screen
//   VIDEO_X11_MONITOR_GONE_MS. Without RandR it ends when the monitor no longer fits the screen:
//   share it again.
//
// Opening the portal blocks while the desktop's picker is open: call videoOpenScreenPortal off
// the UI thread (VideoScreenPortalOptions.cancel gives up from another one).

import "core:c"
import "core:mem"
import "core:os"
import "core:sync"
import "core:time"
import "../common"
import "screencast"
import "vpx"

VIDEO_SCREEN_FIRST_FRAME_TIMEOUT_MS :: 10_000
// How long a followed X11 monitor may be off the screen (or the grabs fail) before the share
// ends: programs that set modes turn a monitor off first, and a monitor takes a moment to come
// back. As VIDEO_DXGI_DISPLAY_GONE_MS.
VIDEO_X11_MONITOR_GONE_MS :: 3_000
// How often such a monitor is looked for.
VIDEO_X11_RETRY_MS :: 100

// videoScreenDefaultBackend: the portal in a Wayland session, X11 capture in an X11 one.
videoScreenDefaultBackend :: proc() -> VideoScreenBackend {
	if len(os.get_env("WAYLAND_DISPLAY", context.temp_allocator)) > 0 {
		return .Portal
	}
	if len(os.get_env("DISPLAY", context.temp_allocator)) > 0 {
		return .X11
	}
	return .None
}

// videoScreenPortalAvailable says whether a portal share can work here: the PipeWire wrapper
// loads and the desktop has a ScreenCast portal. For `client --screen-check` only: it asks the
// portal over D-Bus, and nothing can cancel that wait. reason is in the temp allocator.
videoScreenPortalAvailable :: proc(busAddress := "") -> (available: bool, reason: string) {
	if !screencast.pipewireLoad() {
		return false, cloneTemp(screencast.pipewireLoadError())
	}
	info := screencast.portalQuery(busAddress)
	if !info.available {
		return false, cloneTemp(screencast.PortalInfo_message(&info))
	}
	return true, ""
}

// videoScreenX11Available says whether X11 capture can work here (libX11 and libXext load
// and a display is set).
videoScreenX11Available :: proc() -> (available: bool, reason: string) {
	if !screencast.x11Available() {
		return false, "libX11 or libXext is not installed"
	}
	if len(os.get_env("DISPLAY", context.temp_allocator)) == 0 {
		return false, "no X display (DISPLAY is not set)"
	}
	return true, ""
}

// screen:dxgi is Windows only (video_screen_dxgi.odin).
videoScreenDXGIAvailable :: proc() -> (available: bool, reason: string) {
	return false, VIDEO_SCREEN_DXGI_WINDOWS_ONLY
}

videoOpenScreenDXGI :: proc(
	options: VideoScreenDXGIOptions,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	VideoScreenOpenResult_fail(result, .Unavailable, VIDEO_SCREEN_DXGI_WINDOWS_ONLY)
	return {}, false
}

@(private = "file")
cloneTemp :: proc(text: string) -> string {
	copied := make([]u8, len(text), context.temp_allocator)
	copy(copied, text)
	return string(copied)
}

// ── Pacing ────────────────────────────────────────────────────────

// Picture N is due N intervals after the first; a source that fell behind by more than one
// interval starts counting again from now, so a slow consumer never gets a burst.
@(private = "file")
VideoScreenPacer :: struct {
	paced:    bool,
	interval: time.Duration,
	start:    time.Tick,
	due:      time.Tick,
	started:  bool,
}

@(private = "file")
videoScreenPacer :: proc(fps: int, paced: bool) -> VideoScreenPacer {
	return {paced = paced, interval = time.Second / time.Duration(max(fps, 1))}
}

// How long until the next picture is due (0: now).
@(private = "file")
VideoScreenPacer_wait :: proc(pacer: ^VideoScreenPacer) -> time.Duration {
	if !pacer.paced || !pacer.started {
		return 0
	}
	now := time.tick_now()
	if time.tick_diff(now, pacer.due) <= 0 {
		return 0
	}
	return time.tick_diff(now, pacer.due)
}

// Marks a picture handed out now and returns its capture timestamp.
@(private = "file")
VideoScreenPacer_take :: proc(pacer: ^VideoScreenPacer) -> i64 {
	now := time.tick_now()
	if !pacer.started {
		pacer.started = true
		pacer.start = now
		pacer.due = now
	}
	pacer.due = time.tick_add(pacer.due, pacer.interval)
	if time.tick_diff(pacer.due, now) > pacer.interval {
		pacer.due = time.tick_add(now, pacer.interval)
	}
	elapsed := time.tick_diff(pacer.start, now)
	return i64(elapsed) * common.VIDEO_TIMESTAMP_RATE / i64(time.Second)
}

@(private = "file")
videoScreenFps :: proc(fps: int) -> int {
	if fps < 1 {
		return VIDEO_SCREEN_FPS_DEFAULT
	}
	return min(fps, VIDEO_SOURCE_MAX_FPS)
}

// ── Portal source ─────────────────────────────────────────────────

@(private = "file")
VideoScreenPortalSource :: struct {
	session:     screencast.PortalSession,
	stream:      ^screencast.PipeWireStream,
	current:     screencast.PipeWireFrame,
	hasFrame:    bool,
	// A picture newer than the last one handed out.
	fresh:       bool,
	pacer:       VideoScreenPacer,
	index:       u64,
	ended:       VideoSourceResult,
	isEnded:     bool,
	stats:       VideoScreenStats,
	statsMutex:  sync.Mutex,
	errorBuffer: [256]u8,
	errorLength: int,
	allocator:   mem.Allocator,
}

@(private = "file")
VideoScreenPortalSource_end :: proc(
	state: ^VideoScreenPortalSource,
	result: VideoSourceResult,
	text: string,
) -> VideoSourceResult {
	if !state.isEnded {
		state.isEnded = true
		state.ended = result
		state.errorLength = copy(state.errorBuffer[:], text)
	}
	return state.ended
}

// The stream's end as a source result, with its reason.
@(private = "file")
VideoScreenPortalSource_streamEnded :: proc(state: ^VideoScreenPortalSource) -> VideoSourceResult {
	reason: [256]u8
	pipewireState, text := screencast.pipewireStreamState(state.stream, reason[:])
	if pipewireState == .Ended {
		return VideoScreenPortalSource_end(state, .EndOfStream, text)
	}
	return VideoScreenPortalSource_end(state, .Error, text)
}

// videoOpenScreenPortal asks the desktop for a screen (its picker) and opens the PipeWire
// stream, waiting for the first picture so the source knows its size. result says how it went
// and carries the new restore token. Blocks while the picker is open: never on the UI thread.
videoOpenScreenPortal :: proc(
	options: VideoScreenPortalOptions,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	fps := videoScreenFps(options.fps)
	if !screencast.pipewireLoad() {
		VideoScreenOpenResult_fail(result, .Unavailable, screencast.pipewireLoadError())
		return {}, false
	}
	state := new(VideoScreenPortalSource, allocator)
	state.allocator = allocator
	state.pacer = videoScreenPacer(fps, options.paced)
	sourceTypes: screencast.SourceTypes
	if options.monitorsOnly {
		sourceTypes = {.Monitor}
	}
	status := screencast.portalOpen(
		&state.session,
		{
			busAddress = options.busAddress,
			restoreToken = options.restoreToken,
			persist = options.persist,
			sourceTypes = sourceTypes,
			cancel = options.cancel,
		},
	)
	if status != .Ok {
		openStatus := VideoScreenOpenStatus.Failed
		#partial switch status {
		case .Unavailable:
			openStatus = .Unavailable
		case .Cancelled:
			openStatus = .Cancelled
		}
		VideoScreenOpenResult_fail(
			result,
			openStatus,
			screencast.PortalSession_message(&state.session),
		)
		screencast.portalClose(&state.session)
		free(state, allocator)
		return {}, false
	}
	// A token too long to keep is dropped whole, never truncated.
	if token := screencast.PortalSession_restoreToken(&state.session);
	   len(token) <= VIDEO_SCREEN_RESTORE_TOKEN_MAX {
		result.restoreLength = copy(result.restoreBuffer[:], token)
	}
	switch state.session.sourceType {
	case .Monitor:
		result.sourceType = .Monitor
	case .Window:
		result.sourceType = .Window
	case .Virtual:
		result.sourceType = .Virtual
	}
	result.cursorEmbedded = state.session.cursorEmbedded

	errorBuffer: [256]u8
	stream, errorText := screencast.pipewireStreamOpen(
		{
			fd = screencast.PortalSession_takeFD(&state.session),
			nodeID = state.session.nodeID,
			fps = i32(fps),
			maxWidth = vpx.MAX_SIZE,
			maxHeight = vpx.MAX_SIZE,
		},
		errorBuffer[:],
	)
	if stream == nil {
		VideoScreenOpenResult_fail(result, .Failed, errorText)
		screencast.portalClose(&state.session)
		free(state, allocator)
		return {}, false
	}
	state.stream = stream

	// The first picture, so the encoder opens at the stream's size.
	timeout := options.firstFrameTimeoutMS
	if timeout <= 0 {
		timeout = VIDEO_SCREEN_FIRST_FRAME_TIMEOUT_MS
	}
	started := time.tick_now()
	for !state.hasFrame {
		if time.duration_milliseconds(time.tick_since(started)) >= f64(timeout) {
			VideoScreenOpenResult_fail(result, .Failed, "the screen stream sent no picture")
			videoScreenPortalClose(state)
			return {}, false
		}
		if options.cancel != nil && sync.atomic_load(options.cancel) {
			VideoScreenOpenResult_fail(result, .Cancelled, "the screen share was cancelled")
			videoScreenPortalClose(state)
			return {}, false
		}
		if !screencast.PortalSession_poll(&state.session, 0) {
			VideoScreenOpenResult_fail(
				result,
				.Failed,
				screencast.PortalSession_message(&state.session),
			)
			videoScreenPortalClose(state)
			return {}, false
		}
		switch screencast.pipewireStreamNextFrame(state.stream, &state.current, 100) {
		case .Frame:
			state.hasFrame = true
			state.fresh = true
			state.stats.captured = 1
		case .NoFrame:
		case .Ended:
			_ = VideoScreenPortalSource_streamEnded(state)
			VideoScreenOpenResult_fail(
				result,
				.Failed,
				string(state.errorBuffer[:state.errorLength]),
			)
			videoScreenPortalClose(state)
			return {}, false
		}
	}
	result.status = .Opened
	source = {
		data      = state,
		nextFrame = videoScreenPortalNextFrame,
		close     = videoScreenPortalClose,
		lastError = videoScreenPortalLastError,
		width     = int(state.current.width),
		height    = int(state.current.height),
		fps       = fps,
	}
	return source, true
}

@(private = "file")
videoScreenPortalNextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoScreenPortalSource)(data)
	if state.isEnded {
		return state.ended
	}
	if !screencast.PortalSession_poll(&state.session, 0) {
		return VideoScreenPortalSource_end(
			state,
			.EndOfStream,
			screencast.PortalSession_message(&state.session),
		)
	}
	limit := time.Duration(max(timeoutMS, 0)) * time.Millisecond
	started := time.tick_now()
	for {
		// Paced: wait for new pictures until the next one is due. Unpaced: take what is there.
		wait := VideoScreenPacer_wait(&state.pacer)
		left := limit - time.tick_since(started)
		wait = max(min(wait, left), 0)
		waitMS := int(time.duration_milliseconds(wait))
		if !state.pacer.paced && !state.hasFrame {
			waitMS = int(time.duration_milliseconds(max(left, 0)))
		}
		switch screencast.pipewireStreamNextFrame(state.stream, &state.current, waitMS) {
		case .Frame:
			state.hasFrame = true
			state.fresh = true
			sync.mutex_lock(&state.statsMutex)
			state.stats.captured += 1
			sync.mutex_unlock(&state.statsMutex)
			if state.pacer.paced && VideoScreenPacer_wait(&state.pacer) > 0 {
				continue
			}
		case .NoFrame:
		case .Ended:
			return VideoScreenPortalSource_streamEnded(state)
		}
		if state.hasFrame && VideoScreenPacer_wait(&state.pacer) == 0 {
			break
		}
		if time.tick_since(started) >= limit {
			return .NoFrame
		}
	}
	timestamp := VideoScreenPacer_take(&state.pacer)
	current := &state.current
	frame^ = {
		format    = vpx.PixelFormat(current.format),
		width     = int(current.width),
		height    = int(current.height),
		planes    = {current.planes[0], current.planes[1], nil},
		strides   = {int(current.strides[0]), int(current.strides[1]), 0},
		timestamp = timestamp,
		index     = state.index,
	}
	state.index += 1
	sync.mutex_lock(&state.statsMutex)
	state.stats.frames += 1
	if !state.fresh {
		state.stats.repeated += 1
	}
	state.stats.width = frame.width
	state.stats.height = frame.height
	state.stats.format = frame.format
	sync.mutex_unlock(&state.statsMutex)
	state.fresh = false
	return .Frame
}

@(private = "file")
videoScreenPortalClose :: proc(data: rawptr) {
	state := (^VideoScreenPortalSource)(data)
	allocator := state.allocator
	screencast.pipewireStreamClose(state.stream)
	screencast.portalClose(&state.session)
	free(state, allocator)
}

@(private = "file")
videoScreenPortalLastError :: proc(data: rawptr) -> string {
	state := (^VideoScreenPortalSource)(data)
	return string(state.errorBuffer[:state.errorLength])
}

// ── X11 source ────────────────────────────────────────────────────

@(private = "file")
VideoScreenX11Source :: struct {
	capture:     screencast.X11Capture,
	pacer:       VideoScreenPacer,
	index:       u64,
	// Since when the followed monitor gives no picture.
	lost:        bool,
	lostSince:   time.Tick,
	isEnded:     bool,
	ended:       VideoSourceResult,
	stats:       VideoScreenStats,
	statsMutex:  sync.Mutex,
	errorBuffer: [256]u8,
	errorLength: int,
	allocator:   mem.Allocator,
}

// The monitors of the X display displayName (empty: $DISPLAY) as RandR knows them now. known is
// false without RandR 1.3, and ok is false when they could not be read.
videoScreenX11Monitors :: proc(
	displayName: string,
	allocator := context.allocator,
) -> (
	monitors: [dynamic]VideoScreenMonitor,
	known: bool,
	ok: bool,
) {
	buffer: [64]screencast.X11ListedMonitor
	count, result := screencast.x11ListMonitors(displayName, buffer[:])
	if result != .Listed {
		return nil, result != .NoRandR, false
	}
	monitors = make([dynamic]VideoScreenMonitor, 0, count, allocator)
	for &listed, index in buffer[:count] {
		monitor := VideoScreenMonitor {
			index   = index,
			x       = listed.rect.x,
			y       = listed.rect.y,
			width   = listed.rect.width,
			height  = listed.rect.height,
			primary = index == 0,
			output  = uint(listed.output),
		}
		monitor.nameLength = copy(
			monitor.nameBuffer[:],
			screencast.X11ListedMonitor_name(&listed),
		)
		append(&monitors, monitor)
	}
	return monitors, true, true
}

// videoOpenScreenX11 opens X11 capture of a monitor: options.output, options.rect, or monitor
// options.display of videoScreenMonitors (call it on the main thread then: it asks SDL).
videoOpenScreenX11 :: proc(
	options: VideoScreenX11Options,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	result.sourceType = .Monitor
	fps := videoScreenFps(options.fps)
	rect := screencast.X11Rect {
		x      = options.rect.x,
		y      = options.rect.y,
		width  = options.rect.width,
		height = options.rect.height,
	}
	output := options.output
	if output == 0 && (rect.width <= 0 || rect.height <= 0) {
		monitors, driver, listed := videoScreenMonitors(context.temp_allocator)
		if !listed {
			VideoScreenOpenResult_fail(result, .Unavailable, "the monitors could not be listed")
			return {}, false
		}
		if driver != "x11" {
			VideoScreenOpenResult_fail(
				result,
				.Unavailable,
				"X11 screen capture needs an X11 session (use screen:portal on Wayland)",
			)
			return {}, false
		}
		monitor, found := videoScreenPickMonitor(monitors[:], options.display)
		if !found {
			VideoScreenOpenResult_fail(result, .Failed, "there is no display with that number")
			return {}, false
		}
		rect = {monitor.x, monitor.y, monitor.width, monitor.height}
		output = monitor.output
	}
	state := new(VideoScreenX11Source, allocator)
	state.allocator = allocator
	state.pacer = videoScreenPacer(fps, options.paced)
	message: [256]u8
	length, opened := screencast.x11Open(
		&state.capture,
		options.displayName,
		rect,
		options.drawCursor,
		message[:],
		c.ulong(output),
	)
	if !opened {
		VideoScreenOpenResult_fail(result, .Failed, string(message[:length]))
		free(state, allocator)
		return {}, false
	}
	result.status = .Opened
	result.cursorEmbedded = screencast.x11DrawsCursor(&state.capture)
	state.stats.usesShm = screencast.x11UsesShm(&state.capture)
	state.stats.cursorDrawn = result.cursorEmbedded
	captured := screencast.x11Rect(&state.capture)
	source = {
		data      = state,
		nextFrame = videoScreenX11NextFrame,
		close     = videoScreenX11Close,
		lastError = videoScreenX11LastError,
		width     = captured.width,
		height    = captured.height,
		fps       = fps,
	}
	return source, true
}

@(private = "file")
VideoScreenX11Source_end :: proc(
	state: ^VideoScreenX11Source,
	result: VideoSourceResult,
	text: string,
) -> VideoSourceResult {
	if !state.isEnded {
		state.isEnded = true
		state.ended = result
		state.errorLength = copy(state.errorBuffer[:], text)
	}
	return state.ended
}

@(private = "file")
X11_CAPTURE_FAILED :: "capturing the X11 screen failed"

// No picture of the followed monitor now: the next call looks again, until the monitor has been
// gone too long and the source ends with result and text.
@(private = "file")
VideoScreenX11Source_wait :: proc(
	state: ^VideoScreenX11Source,
	limit: time.Duration,
	result: VideoSourceResult,
	text: string,
) -> VideoSourceResult {
	if !state.lost {
		state.lost = true
		state.lostSince = time.tick_now()
	} else if time.tick_since(state.lostSince) >= VIDEO_X11_MONITOR_GONE_MS * time.Millisecond {
		return VideoScreenX11Source_end(state, result, text)
	}
	time.sleep(min(limit, VIDEO_X11_RETRY_MS * time.Millisecond))
	return .NoFrame
}

@(private = "file")
videoScreenX11NextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoScreenX11Source)(data)
	if state.isEnded {
		return state.ended
	}
	wait := VideoScreenPacer_wait(&state.pacer)
	limit := time.Duration(max(timeoutMS, 0)) * time.Millisecond
	if wait > limit {
		time.sleep(limit)
		return .NoFrame
	}
	if wait > 0 {
		time.sleep(wait)
	}
	grabbed: screencast.X11Frame
	switch screencast.x11Grab(&state.capture, &grabbed) {
	case .Frame:
	case .Moved:
		text := "the monitor's size changed; share it again"
		if screencast.x11FollowsMonitor(&state.capture) {
			text = "the mirrored monitors no longer show the same; share it again"
		}
		return VideoScreenX11Source_end(state, .EndOfStream, text)
	case .MonitorGone:
		return VideoScreenX11Source_wait(
			state,
			limit,
			.EndOfStream,
			"the shared monitor was turned off or disconnected, or kept changing; share it again",
		)
	case .Error:
		if screencast.x11FollowsMonitor(&state.capture) {
			return VideoScreenX11Source_wait(state, limit, .Error, X11_CAPTURE_FAILED)
		}
		return VideoScreenX11Source_end(state, .Error, X11_CAPTURE_FAILED)
	}
	state.lost = false
	timestamp := VideoScreenPacer_take(&state.pacer)
	frame^ = {
		format    = vpx.PixelFormat(grabbed.format),
		width     = grabbed.width,
		height    = grabbed.height,
		planes    = {grabbed.data, nil, nil},
		strides   = {grabbed.stride, 0, 0},
		timestamp = timestamp,
		index     = state.index,
	}
	state.index += 1
	sync.mutex_lock(&state.statsMutex)
	state.stats.frames += 1
	state.stats.captured += 1
	state.stats.width = frame.width
	state.stats.height = frame.height
	state.stats.format = frame.format
	state.stats.usesShm = screencast.x11UsesShm(&state.capture)
	sync.mutex_unlock(&state.statsMutex)
	return .Frame
}

@(private = "file")
videoScreenX11Close :: proc(data: rawptr) {
	state := (^VideoScreenX11Source)(data)
	allocator := state.allocator
	screencast.x11Close(&state.capture)
	free(state, allocator)
}

@(private = "file")
videoScreenX11LastError :: proc(data: rawptr) -> string {
	state := (^VideoScreenX11Source)(data)
	return string(state.errorBuffer[:state.errorLength])
}

// ── Stats ─────────────────────────────────────────────────────────

// videoScreenSourceStats reads a screen source's counters (from any thread); false for a
// source that is not a screen source.
videoScreenSourceStats :: proc(source: ^VideoSource) -> (stats: VideoScreenStats, ok: bool) {
	if source.data == nil {
		return {}, false
	}
	if source.nextFrame == videoScreenPortalNextFrame {
		state := (^VideoScreenPortalSource)(source.data)
		sync.mutex_lock(&state.statsMutex)
		stats = state.stats
		sync.mutex_unlock(&state.statsMutex)
		pipewire := screencast.pipewireStreamStats(state.stream)
		stats.buffers = pipewire.buffers
		stats.skipped = pipewire.skippedEmpty + pipewire.skippedCorrupted + pipewire.skippedInvalid
		stats.formatChanges = pipewire.formatChanges
		stats.cursorDrawn = state.session.cursorEmbedded
		return stats, true
	}
	if source.nextFrame == videoScreenX11NextFrame {
		state := (^VideoScreenX11Source)(source.data)
		sync.mutex_lock(&state.statsMutex)
		defer sync.mutex_unlock(&state.statsMutex)
		return state.stats, true
	}
	return {}, false
}
