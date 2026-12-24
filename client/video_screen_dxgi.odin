#+build windows
package client

// Screen sources on Windows (#89 design 8.2, V8, #211): `screen:dxgi[:INDEX][@FPS]`, a whole
// monitor through DXGI Desktop Duplication, and the Windows answers to video_screen.odin's
// platform calls (the backend, availability, stats; the Linux-only portal and X11 refused).
// The parts without Windows calls (display order and matching, rotation, the pointer) are in
// video_screen_dxgi_logic.odin.
//
// Opening finds the display (the HMONITOR of videoScreenMonitors' entry for INDEX, -1 the
// primary one; Windows' own monitors in SDL's order only when SDL's video cannot start), the
// DXGI output showing it and the adapter that owns that output, makes a D3D11 device on that
// adapter and duplicates the output
// (IDXGIOutput5::DuplicateOutput1 asking for B8G8R8A8, else IDXGIOutput1::DuplicateOutput),
// with the thread per-monitor DPI aware so DXGI never scales. nextFrame (the capture thread)
// waits in AcquireNextFrame for the next desktop update, copies the desktop image through a
// CPU-readable staging texture (or maps it when DXGI keeps it in system memory) into the
// source's own BGRx picture, turned to desktop orientation when the display is rotated, and
// releases the frame before it returns; the mouse pointer (GetFramePointerShape) is drawn into
// the picture at delivery. Frames go out at most at the spec's frame rate, and an unchanged
// desktop is delivered again every VIDEO_DXGI_IDLE_REPEAT_MS so a new viewer gets a picture.
//
// Losing the duplication (DXGI_ERROR_ACCESS_LOST: a mode change, the secure desktop, a
// full-screen application; or a removed device) releases every object and opens them again
// every VIDEO_DXGI_RETRY_MS, repeating the last picture meanwhile. The source ends (Error,
// with the reason in lastError) when the display has been gone VIDEO_DXGI_DISPLAY_GONE_MS or
// nothing could be opened for VIDEO_DXGI_RECOVER_LIMIT_MS.

import "core:fmt"
import "core:mem"
import win32 "core:sys/windows"
import "core:time"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"
import "../common"
import "vpx"

VIDEO_DXGI_RETRY_MS :: 250
VIDEO_DXGI_RECOVER_LIMIT_MS :: 30_000
VIDEO_DXGI_DISPLAY_GONE_MS :: 3_000
@(private = "file")
VIDEO_DXGI_MAX_DISPLAYS :: 64
// MONITORINFOF_PRIMARY (winuser.h), which the pinned toolchain's core:sys/windows lacks.
@(private = "file")
VIDEO_DXGI_MONITORINFOF_PRIMARY :: 0x1

// ── Platform ──────────────────────────────────────────────────────

videoScreenDefaultBackend :: proc() -> VideoScreenBackend {
	return .DXGI
}

videoScreenPortalAvailable :: proc(busAddress := "") -> (available: bool, reason: string) {
	return false, "the screen sharing portal exists only on Linux"
}

videoScreenX11Available :: proc() -> (available: bool, reason: string) {
	return false, "X11 screen capture exists only on Linux"
}

// videoScreenDXGIAvailable says whether DXGI duplication can work here: a DXGI factory and at
// least one output attached to the desktop. It enumerates the adapters, so the UI calls it
// once, not per frame; opening can still fail (the secure desktop, too many duplications).
// reason is in the temp allocator when it is not a literal.
videoScreenDXGIAvailable :: proc() -> (available: bool, reason: string) {
	list: VideoDXGIDisplayList
	if hr := videoDXGIOutputs(&list); win32.FAILED(hr) {
		return false, fmt.tprintf("DXGI is not available (0x%08X)", u32(hr))
	}
	if list.count == 0 {
		return false, "no display is attached to the desktop"
	}
	return true, ""
}

videoOpenScreenPortal :: proc(
	options: VideoScreenPortalOptions,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	VideoScreenOpenResult_fail(
		result,
		.Unavailable,
		"the screen sharing portal exists only on Linux",
	)
	return {}, false
}

videoOpenScreenX11 :: proc(
	options: VideoScreenX11Options,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	VideoScreenOpenResult_fail(result, .Unavailable, "X11 screen capture exists only on Linux")
	return {}, false
}

// videoScreenSourceStats reads a screen:dxgi source's counters in the shared shape
// (videoDXGISourceStats has DXGI's own).
videoScreenSourceStats :: proc(source: ^VideoSource) -> (stats: VideoScreenStats, ok: bool) {
	dxgiStats := videoDXGISourceStats(source) or_return
	return {
			frames = dxgiStats.framesDelivered,
			repeated = dxgiStats.framesRepeated,
			captured = dxgiStats.desktopUpdates,
			width = dxgiStats.width,
			height = dxgiStats.height,
			format = .BGRX,
			cursorDrawn = true,
		},
		true
}

// ── Source ────────────────────────────────────────────────────────

@(private = "file")
VideoDXGISource :: struct {
	allocator:          mem.Allocator,
	// The display shared; handle and bounds follow the output after each (re)open.
	target:             VideoDXGIDisplay,
	fps:                int,
	paced:              bool,
	// COM objects, nil while lost.
	device:             ^d3d11.IDevice,
	deviceContext:      ^d3d11.IDeviceContext,
	duplication:        ^dxgi.IOutputDuplication,
	staging:            ^d3d11.ITexture2D,
	stagingDesc:        d3d11.TEXTURE2D_DESC,
	rotation:           VideoScreenRotation,
	systemMemory:       bool,
	// The picture handed out: BGRx in desktop orientation.
	image:              []u8,
	width:              int,
	height:             int,
	haveImage:          bool,
	// The pointer as DXGI last reported it.
	shapeBuffer:        [dynamic]u8,
	shape:              VideoPointerShape,
	haveShape:          bool,
	pointerX:           int,
	pointerY:           int,
	pointerVisible:     bool,
	pointerDirty:       bool,
	overlay:            VideoPointerOverlay,
	// Pacing: the next picture is due at nextDue; fresh is a change not yet delivered.
	start:              time.Tick,
	nextDue:            time.Tick,
	lastDelivered:      time.Tick,
	deliveredAny:       bool,
	fresh:              bool,
	index:              u64,
	// Recovery.
	lost:               bool,
	lostSince:          time.Tick,
	nextRetry:          time.Tick,
	displayMissing:     bool,
	displayMissingFrom: time.Tick,
	failed:             bool,
	errorText:          [256]u8,
	errorLen:           int,
	stats:              VideoDXGIStats,
}

// What the capture check reports (single thread: read it on the thread that calls nextFrame).
VideoDXGIStats :: struct {
	adapter:          int,
	output:           int,
	duplicateOutput1: bool,
	systemMemory:     bool,
	rotation:         VideoScreenRotation,
	width:            int,
	height:           int,
	// AcquireNextFrame calls that returned a frame, with a new desktop image, with pointer
	// news only; and those that timed out.
	framesAcquired:   u64,
	desktopUpdates:   u64,
	pointerUpdates:   u64,
	acquireTimeouts:  u64,
	framesDelivered:  u64,
	// Delivered with nothing new (VIDEO_DXGI_IDLE_REPEAT_MS).
	framesRepeated:   u64,
	accessLost:       u64,
	recreated:        u64,
	copyTotalUS:      u64,
	copyMaxUS:        u64,
}

// ── Displays ──────────────────────────────────────────────────────

@(private = "file")
VideoDXGIDisplayList :: struct {
	items: [VIDEO_DXGI_MAX_DISPLAYS]VideoDXGIDisplay,
	count: int,
}

@(private = "file")
videoDXGIMonitorInfo :: proc "system" (monitor: win32.HMONITOR) -> (VideoDXGIDisplay, bool) {
	info := win32.MONITORINFOEXW {
		cbSize = size_of(win32.MONITORINFOEXW),
	}
	if !win32.GetMonitorInfoW(monitor, (^win32.MONITORINFO)(&info)) {
		return {}, false
	}
	display := VideoDXGIDisplay {
		handle = rawptr(monitor),
		bounds = {
			int(info.rcMonitor.left),
			int(info.rcMonitor.top),
			int(info.rcMonitor.right - info.rcMonitor.left),
			int(info.rcMonitor.bottom - info.rcMonitor.top),
		},
		primary = info.dwFlags & VIDEO_DXGI_MONITORINFOF_PRIMARY != 0,
	}
	for character, index in info.szDevice {
		display.deviceName[index] = u16(character)
	}
	display.deviceName[len(display.deviceName) - 1] = 0
	return display, true
}

@(private = "file")
videoDXGIEnumMonitor :: proc "system" (
	monitor: win32.HMONITOR,
	dc: win32.HDC,
	rect: win32.LPRECT,
	data: win32.LPARAM,
) -> win32.BOOL {
	list := (^VideoDXGIDisplayList)(uintptr(data))
	if list.count < len(list.items) {
		if display, ok := videoDXGIMonitorInfo(monitor); ok {
			list.items[list.count] = display
			list.count += 1
		}
	}
	return true
}

// Windows' monitors in SDL3's order (primary first, then EnumDisplayMonitors order).
@(private = "file")
videoDXGIMonitorsLikeSDL :: proc(list: ^VideoDXGIDisplayList) {
	list.count = 0
	win32.EnumDisplayMonitors(nil, nil, videoDXGIEnumMonitor, win32.LPARAM(uintptr(list)))
	videoDXGIOrderLikeSDL(list.items[:list.count])
}

// Every DXGI output attached to the desktop, on every adapter.
@(private = "file")
videoDXGIOutputs :: proc(list: ^VideoDXGIDisplayList) -> win32.HRESULT {
	list.count = 0
	factory: ^dxgi.IFactory1
	hr := dxgi.CreateDXGIFactory1(dxgi.IFactory1_UUID, (^rawptr)(&factory))
	if win32.FAILED(hr) {
		return hr
	}
	defer factory->Release()
	for adapterIndex: u32 = 0;; adapterIndex += 1 {
		adapter: ^dxgi.IAdapter1
		if win32.FAILED(factory->EnumAdapters1(adapterIndex, &adapter)) {
			break
		}
		for outputIndex: u32 = 0;; outputIndex += 1 {
			output: ^dxgi.IOutput
			if win32.FAILED(adapter->EnumOutputs(outputIndex, &output)) {
				break
			}
			desc: dxgi.OUTPUT_DESC
			descHR := output->GetDesc(&desc)
			output->Release()
			if win32.FAILED(descHR) || !desc.AttachedToDesktop || list.count >= len(list.items) {
				continue
			}
			coordinates := desc.DesktopCoordinates
			display := VideoDXGIDisplay {
				handle     = rawptr(desc.Monitor),
				deviceName = desc.DeviceName,
				bounds     = {
					int(coordinates.left),
					int(coordinates.top),
					int(coordinates.right - coordinates.left),
					int(coordinates.bottom - coordinates.top),
				},
				adapter    = int(adapterIndex),
				output     = int(outputIndex),
			}
			display.deviceName[len(display.deviceName) - 1] = 0
			list.items[list.count] = display
			list.count += 1
		}
		adapter->Release()
	}
	return 0
}

// videoDXGIResolveDisplay names the display index means (-1: the primary one): the HMONITOR
// of videoScreenMonitors' entry, so the monitor picker, screen:x11 and screen:dxgi agree; only
// when SDL's video cannot start, Windows' monitors in SDL's order. Call it on the thread that
// owns SDL's video (the window's), as videoOpenSource is.
@(private = "file")
videoDXGIResolveDisplay :: proc(index: int) -> (display: VideoDXGIDisplay, errorText: string) {
	monitors, _, listed := videoScreenMonitors(context.temp_allocator)
	if listed {
		monitor, found := videoScreenPickMonitor(monitors[:], index)
		if !found {
			return {}, fmt.tprintf("there is no display %d (%d displays)", index, len(monitors))
		}
		if monitor.handle == nil {
			return {}, "SDL does not say which monitor the display is"
		}
		info, ok := videoDXGIMonitorInfo(win32.HMONITOR(monitor.handle))
		if !ok {
			return {}, "the display's monitor is gone"
		}
		return info, ""
	}
	list: VideoDXGIDisplayList
	videoDXGIMonitorsLikeSDL(&list)
	if index >= list.count || list.count == 0 {
		return {}, fmt.tprintf("there is no display %d (%d displays)", index, list.count)
	}
	// SDL's order puts the primary display first.
	return list.items[max(index, 0)], ""
}

// videoDXGIListDisplays lists Windows' monitors in SDL's order and the DXGI outputs, for the
// capture check. Both slices are allocated.
videoDXGIListDisplays :: proc(
	allocator := context.allocator,
) -> (
	monitors: []VideoDXGIDisplay,
	outputs: []VideoDXGIDisplay,
) {
	list: VideoDXGIDisplayList
	videoDXGIMonitorsLikeSDL(&list)
	monitors = make([]VideoDXGIDisplay, list.count, allocator)
	copy(monitors, list.items[:list.count])
	_ = videoDXGIOutputs(&list)
	outputs = make([]VideoDXGIDisplay, list.count, allocator)
	copy(outputs, list.items[:list.count])
	return
}

// ── Errors ────────────────────────────────────────────────────────

@(private = "file")
videoDXGIErrorName :: proc(hr: win32.HRESULT) -> string {
	switch hr {
	case dxgi.ERROR_ACCESS_LOST:
		return "access to the desktop was lost"
	case dxgi.ERROR_UNSUPPORTED:
		return "the desktop mode cannot be duplicated"
	case dxgi.ERROR_NOT_CURRENTLY_AVAILABLE:
		return "too many applications duplicate this display"
	case dxgi.ERROR_SESSION_DISCONNECTED:
		return "the session is disconnected"
	case dxgi.ERROR_DEVICE_REMOVED:
		return "the graphics device was removed"
	case win32.HRESULT(i32(-2147024891)): // E_ACCESSDENIED, 0x80070005
		return "access denied (the secure desktop, or not the interactive session)"
	case win32.HRESULT(i32(-2147024809)): // E_INVALIDARG, 0x80070057
		return "invalid argument"
	}
	return "failed"
}

// Errors are written into the source's own buffer: the capture thread runs with its starter's
// context, whose temp allocator belongs to that thread, so nothing here uses it.
@(private = "file")
VideoDXGISource_setError :: proc(state: ^VideoDXGISource, format: string, args: ..any) {
	state.errorLen = len(fmt.bprintf(state.errorText[:], format, ..args))
}

@(private = "file")
VideoDXGISource_setHRError :: proc(state: ^VideoDXGISource, what: string, hr: win32.HRESULT) {
	VideoDXGISource_setError(state, "%s: %s (0x%08X)", what, videoDXGIErrorName(hr), u32(hr))
}

// ── Opening ───────────────────────────────────────────────────────

@(private = "file")
VideoDXGIOpenResult :: enum {
	Opened,
	DisplayMissing,
	Failed,
}

@(private = "file")
VideoDXGISource_releaseDuplication :: proc(state: ^VideoDXGISource) {
	if state.staging != nil {
		state.staging->Release()
		state.staging = nil
	}
	if state.duplication != nil {
		state.duplication->Release()
		state.duplication = nil
	}
	if state.deviceContext != nil {
		state.deviceContext->Release()
		state.deviceContext = nil
	}
	if state.device != nil {
		state.device->Release()
		state.device = nil
	}
	state.stagingDesc = {}
}

// Finds the target's output and duplicates it. On failure every object is released and the
// source's error says why.
@(private = "file")
VideoDXGISource_openDuplication :: proc(state: ^VideoDXGISource) -> VideoDXGIOpenResult {
	list: VideoDXGIDisplayList
	if hr := videoDXGIOutputs(&list); win32.FAILED(hr) {
		VideoDXGISource_setHRError(state, "listing the displays failed", hr)
		return .Failed
	}
	match := videoDXGIMatchOutput(list.items[:list.count], state.target)
	if match < 0 {
		VideoDXGISource_setError(state, "the shared display was disconnected")
		return .DisplayMissing
	}
	found := list.items[match]

	factory: ^dxgi.IFactory1
	hr := dxgi.CreateDXGIFactory1(dxgi.IFactory1_UUID, (^rawptr)(&factory))
	if win32.FAILED(hr) {
		VideoDXGISource_setHRError(state, "creating a DXGI factory failed", hr)
		return .Failed
	}
	defer factory->Release()
	adapter: ^dxgi.IAdapter1
	hr = factory->EnumAdapters1(u32(found.adapter), &adapter)
	if win32.FAILED(hr) {
		VideoDXGISource_setHRError(state, "the display's adapter is gone", hr)
		return .Failed
	}
	defer adapter->Release()
	output: ^dxgi.IOutput
	hr = adapter->EnumOutputs(u32(found.output), &output)
	if win32.FAILED(hr) {
		VideoDXGISource_setHRError(state, "the display's output is gone", hr)
		return .Failed
	}
	defer output->Release()

	levels := [?]d3d11.FEATURE_LEVEL{._11_1, ._11_0, ._10_1, ._10_0, ._9_3, ._9_2, ._9_1}
	featureLevel: d3d11.FEATURE_LEVEL
	hr = d3d11.CreateDevice(
		(^dxgi.IAdapter)(adapter),
		.UNKNOWN,
		nil,
		{.BGRA_SUPPORT},
		&levels[0],
		u32(len(levels)),
		d3d11.SDK_VERSION,
		&state.device,
		&featureLevel,
		&state.deviceContext,
	)
	if win32.FAILED(hr) {
		VideoDXGISource_releaseDuplication(state)
		VideoDXGISource_setHRError(state, "creating a Direct3D 11 device failed", hr)
		return .Failed
	}

	// Without per-monitor DPI awareness DXGI may refuse or scale the duplication.
	previousDPI := win32.SetThreadDpiAwarenessContext(
		win32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
	)
	defer if previousDPI != nil {
		win32.SetThreadDpiAwarenessContext(previousDPI)
	}
	state.stats.duplicateOutput1 = false
	output5: ^dxgi.IOutput5
	if win32.SUCCEEDED(output->QueryInterface(dxgi.IOutput5_UUID, (^rawptr)(&output5))) {
		formats := [?]dxgi.FORMAT{.B8G8R8A8_UNORM}
		hr = output5->DuplicateOutput1(
			(^dxgi.IUnknown)(state.device),
			{},
			u32(len(formats)),
			&formats[0],
			&state.duplication,
		)
		output5->Release()
		state.stats.duplicateOutput1 = win32.SUCCEEDED(hr)
	}
	if state.duplication == nil {
		output1: ^dxgi.IOutput1
		hr = output->QueryInterface(dxgi.IOutput1_UUID, (^rawptr)(&output1))
		if win32.SUCCEEDED(hr) {
			hr = output1->DuplicateOutput((^dxgi.IUnknown)(state.device), &state.duplication)
			output1->Release()
		}
	}
	if win32.FAILED(hr) || state.duplication == nil {
		VideoDXGISource_releaseDuplication(state)
		VideoDXGISource_setHRError(state, "duplicating the display failed", hr)
		return .Failed
	}

	desc: dxgi.OUTDUPL_DESC
	state.duplication->GetDesc(&desc)
	switch desc.Rotation {
	case .ROTATE90:
		state.rotation = .Rotate90
	case .ROTATE180:
		state.rotation = .Rotate180
	case .ROTATE270:
		state.rotation = .Rotate270
	case .UNSPECIFIED, .IDENTITY:
		state.rotation = .Identity
	}
	state.systemMemory = bool(desc.DesktopImageInSystemMemory)
	state.target.handle = found.handle
	state.target.deviceName = found.deviceName
	state.target.bounds = found.bounds
	state.stats.adapter = found.adapter
	state.stats.output = found.output
	state.stats.rotation = state.rotation
	state.stats.systemMemory = state.systemMemory
	return .Opened
}

// videoOpenScreenDXGI opens screen:dxgi. A display that is not there is Unavailable, any
// other failure Failed, with the reason in result.
videoOpenScreenDXGI :: proc(
	options: VideoScreenDXGIOptions,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {sourceType = .Monitor, cursorEmbedded = true}
	fps := options.fps == 0 ? VIDEO_SCREEN_FPS_DEFAULT : options.fps
	if fps < 1 || fps > VIDEO_SOURCE_MAX_FPS {
		VideoScreenOpenResult_fail(result, .Failed, "invalid screen frame rate")
		return {}, false
	}
	target, resolveError := videoDXGIResolveDisplay(options.display)
	if resolveError != "" {
		VideoScreenOpenResult_fail(result, .Unavailable, resolveError)
		return {}, false
	}
	state := new(VideoDXGISource, allocator)
	state.allocator = allocator
	state.target = target
	state.fps = fps
	state.paced = options.paced
	state.shapeBuffer = make([dynamic]u8, allocator)
	state.overlay.saved = make([dynamic]u8, allocator)
	if opened := VideoDXGISource_openDuplication(state); opened != .Opened {
		VideoScreenOpenResult_fail(
			result,
			opened == .DisplayMissing ? .Unavailable : .Failed,
			videoDXGILastError(state),
		)
		videoDXGIClose(state)
		return {}, false
	}
	state.start = time.tick_now()
	state.nextDue = state.start
	width, height := state.target.bounds.width, state.target.bounds.height
	source = {
		data      = state,
		nextFrame = videoDXGINextFrame,
		close     = videoDXGIClose,
		lastError = videoDXGILastError,
		width     = width,
		height    = height,
		fps       = fps,
	}
	return source, true
}

// videoDXGISourceStats reads a screen:dxgi source's counters (false for other sources).
videoDXGISourceStats :: proc(source: ^VideoSource) -> (stats: VideoDXGIStats, ok: bool) {
	if source.nextFrame != videoDXGINextFrame || source.data == nil {
		return {}, false
	}
	return (^VideoDXGISource)(source.data).stats, true
}

@(private = "file")
videoDXGIClose :: proc(data: rawptr) {
	state := (^VideoDXGISource)(data)
	allocator := state.allocator
	VideoDXGISource_releaseDuplication(state)
	delete(state.image, allocator)
	delete(state.shapeBuffer)
	VideoPointerOverlay_destroy(&state.overlay)
	free(state, allocator)
}

@(private = "file")
videoDXGILastError :: proc(data: rawptr) -> string {
	state := (^VideoDXGISource)(data)
	return string(state.errorText[:state.errorLen])
}

// ── Capture ───────────────────────────────────────────────────────

@(private = "file")
VideoDXGIAcquireResult :: enum {
	Updated,
	Timeout,
	Lost,
	Failed,
}

// Copies the acquired desktop texture into the picture.
@(private = "file")
VideoDXGISource_copyDesktop :: proc(
	state: ^VideoDXGISource,
	resource: ^dxgi.IResource,
) -> VideoDXGIAcquireResult {
	texture: ^d3d11.ITexture2D
	hr := resource->QueryInterface(d3d11.ITexture2D_UUID, (^rawptr)(&texture))
	if win32.FAILED(hr) {
		VideoDXGISource_setHRError(state, "the desktop image is not a texture", hr)
		return .Failed
	}
	defer texture->Release()
	desc: d3d11.TEXTURE2D_DESC
	texture->GetDesc(&desc)
	if desc.Format != .B8G8R8A8_UNORM && desc.Format != .B8G8R8X8_UNORM {
		VideoDXGISource_setError(
			state,
			"the desktop's pixel format %v is not supported",
			desc.Format,
		)
		return .Failed
	}
	imageWidth, imageHeight := int(desc.Width), int(desc.Height)
	width, height := videoScreenRotatedSize(imageWidth, imageHeight, state.rotation)
	if width < vpx.MIN_SIZE ||
	   height < vpx.MIN_SIZE ||
	   width > vpx.MAX_SIZE ||
	   height > vpx.MAX_SIZE {
		VideoDXGISource_setError(state, "the desktop's size %dx%d is not supported", width, height)
		return .Failed
	}
	if len(state.image) != width * height * 4 {
		// A new display mode: the only allocation outside opening.
		delete(state.image, state.allocator)
		state.image = make([]u8, width * height * 4, state.allocator)
	}
	state.width = width
	state.height = height
	state.stats.width = width
	state.stats.height = height

	if state.systemMemory {
		mapped: dxgi.MAPPED_RECT
		if win32.SUCCEEDED(state.duplication->MapDesktopSurface(&mapped)) {
			videoScreenRotateBGRA(
				mapped.pBits,
				int(mapped.Pitch),
				imageWidth,
				imageHeight,
				raw_data(state.image),
				width * 4,
				state.rotation,
			)
			state.duplication->UnMapDesktopSurface()
			return .Updated
		}
	}
	if state.staging == nil ||
	   state.stagingDesc.Width != desc.Width ||
	   state.stagingDesc.Height != desc.Height ||
	   state.stagingDesc.Format != desc.Format {
		if state.staging != nil {
			state.staging->Release()
			state.staging = nil
		}
		stagingDesc := d3d11.TEXTURE2D_DESC {
			Width = desc.Width,
			Height = desc.Height,
			MipLevels = 1,
			ArraySize = 1,
			Format = desc.Format,
			SampleDesc = {Count = 1},
			Usage = .STAGING,
			CPUAccessFlags = {.READ},
		}
		hr = state.device->CreateTexture2D(&stagingDesc, nil, &state.staging)
		if win32.FAILED(hr) {
			state.staging = nil
			VideoDXGISource_setHRError(state, "creating the staging texture failed", hr)
		return .Lost
		}
		state.stagingDesc = stagingDesc
	}
	state.deviceContext->CopyResource(
		(^d3d11.IResource)(state.staging),
		(^d3d11.IResource)(texture),
	)
	mapped: d3d11.MAPPED_SUBRESOURCE
	hr = state.deviceContext->Map((^d3d11.IResource)(state.staging), 0, .READ, {}, &mapped)
	if win32.FAILED(hr) {
		VideoDXGISource_setHRError(state, "reading the desktop image failed", hr)
		return .Lost
	}
	videoScreenRotateBGRA(
		([^]u8)(mapped.pData),
		int(mapped.RowPitch),
		imageWidth,
		imageHeight,
		raw_data(state.image),
		width * 4,
		state.rotation,
	)
	state.deviceContext->Unmap((^d3d11.IResource)(state.staging), 0)
	return .Updated
}

// One AcquireNextFrame: takes what changed (desktop image, pointer position and shape) and
// releases the frame before returning.
@(private = "file")
VideoDXGISource_acquire :: proc(
	state: ^VideoDXGISource,
	timeoutMS: u32,
) -> (
	result: VideoDXGIAcquireResult,
) {
	info: dxgi.OUTDUPL_FRAME_INFO
	resource: ^dxgi.IResource
	hr := state.duplication->AcquireNextFrame(timeoutMS, &info, &resource)
	if hr == dxgi.ERROR_WAIT_TIMEOUT {
		state.stats.acquireTimeouts += 1
		return .Timeout
	}
	if win32.FAILED(hr) {
		// ACCESS_LOST and every other failure (a removed device, an invalid call after a mode
		// change) recreate the duplication; recovery decides when to give up.
		VideoDXGISource_setHRError(state, "capturing the display failed", hr)
		return .Lost
	}
	state.stats.framesAcquired += 1
	result = .Updated
	if info.LastPresentTime != 0 && resource != nil {
		started := time.tick_now()
		result = VideoDXGISource_copyDesktop(state, resource)
		elapsed := u64(time.duration_microseconds(time.tick_since(started)))
		state.stats.copyTotalUS += elapsed
		state.stats.copyMaxUS = max(state.stats.copyMaxUS, elapsed)
		if result == .Updated {
			state.stats.desktopUpdates += 1
			state.haveImage = true
			state.fresh = true
			state.pointerDirty = true
			VideoPointerOverlay_forget(&state.overlay)
		}
	}
	if result == .Updated && info.LastMouseUpdateTime != 0 {
		visible := bool(info.PointerPosition.Visible)
		x := int(info.PointerPosition.Position.x)
		y := int(info.PointerPosition.Position.y)
		if visible != state.pointerVisible || x != state.pointerX || y != state.pointerY {
			state.pointerVisible = visible
			state.pointerX = x
			state.pointerY = y
			state.pointerDirty = true
			state.fresh = true
		}
		state.stats.pointerUpdates += 1
	}
	if result == .Updated && info.PointerShapeBufferSize > 0 {
		resize(&state.shapeBuffer, int(info.PointerShapeBufferSize))
		required: u32
		shapeInfo: dxgi.OUTDUPL_POINTER_SHAPE_INFO
		shapeHR := state.duplication->GetFramePointerShape(
			u32(len(state.shapeBuffer)),
			raw_data(state.shapeBuffer),
			&required,
			&shapeInfo,
		)
		if win32.SUCCEEDED(shapeHR) {
			state.shape = {
				type   = VideoPointerShapeType(shapeInfo.Type),
				width  = int(shapeInfo.Width),
				height = int(shapeInfo.Height),
				pitch  = int(shapeInfo.Pitch),
				data   = state.shapeBuffer[:min(int(required), len(state.shapeBuffer))],
			}
			state.haveShape = videoPointerShapeValid(state.shape)
			state.pointerDirty = true
			state.fresh = true
		}
	}
	if resource != nil {
		resource->Release()
	}
	state.duplication->ReleaseFrame()
	return
}

// Drops the duplication after it was lost; recovery opens it again.
@(private = "file")
VideoDXGISource_lose :: proc(state: ^VideoDXGISource, now: time.Tick) {
	VideoDXGISource_releaseDuplication(state)
	state.stats.accessLost += 1
	if !state.lost {
		state.lost = true
		state.lostSince = now
	}
	state.nextRetry = now
}

@(private = "file")
VideoDXGISource_fail :: proc(state: ^VideoDXGISource, text: string) {
	state.failed = true
	VideoDXGISource_setError(state, "%s", text)
	VideoDXGISource_releaseDuplication(state)
}

// Tries to open the duplication again once the retry is due; ends the source when the display
// stayed gone, or nothing opened for too long.
@(private = "file")
VideoDXGISource_recover :: proc(state: ^VideoDXGISource, now: time.Tick) -> bool {
	if time.tick_diff(now, state.nextRetry) > 0 {
		return false
	}
	switch VideoDXGISource_openDuplication(state) {
	case .Opened:
		state.lost = false
		state.displayMissing = false
		// What the attempts before this one failed with (the secure desktop) is over.
		state.errorLen = 0
		state.stats.recreated += 1
		// The first frame of a new duplication holds the whole desktop.
		VideoPointerOverlay_forget(&state.overlay)
		return true
	case .DisplayMissing:
		if !state.displayMissing {
			state.displayMissing = true
			state.displayMissingFrom = now
		}
		gone := time.tick_diff(state.displayMissingFrom, now)
		if gone >= VIDEO_DXGI_DISPLAY_GONE_MS * time.Millisecond {
			VideoDXGISource_fail(state, "the shared display was disconnected")
			return false
		}
	case .Failed:
		state.displayMissing = false
		lostFor := time.tick_diff(state.lostSince, now)
		if lostFor >= VIDEO_DXGI_RECOVER_LIMIT_MS * time.Millisecond {
			// The last attempt's error, copied first: the buffer is also the output.
			reason: [len(state.errorText)]u8
			reasonLen := copy(reason[:], state.errorText[:state.errorLen])
			VideoDXGISource_fail(state, "screen capture could not get the display back")
			VideoDXGISource_setError(
				state,
				"screen capture could not get the display back: %s",
				string(reason[:reasonLen]),
			)
			return false
		}
	}
	state.nextRetry = time.tick_add(now, VIDEO_DXGI_RETRY_MS * time.Millisecond)
	return false
}

@(private = "file")
VideoDXGISource_ready :: proc(state: ^VideoDXGISource, now: time.Tick) -> bool {
	if !state.haveImage {
		return false
	}
	if state.paced && time.tick_diff(state.nextDue, now) < 0 {
		return false
	}
	if state.fresh || !state.deliveredAny {
		return true
	}
	return time.tick_diff(state.lastDelivered, now) >= VIDEO_DXGI_IDLE_REPEAT_MS * time.Millisecond
}

// When nextFrame should look again without a desktop update: the due time of a pending change,
// or the next idle repeat.
@(private = "file")
VideoDXGISource_wakeAt :: proc(state: ^VideoDXGISource) -> (wake: time.Tick, ok: bool) {
	if !state.haveImage {
		return {}, false
	}
	if state.fresh || !state.deliveredAny {
		return state.nextDue, state.paced
	}
	repeat := time.tick_add(state.lastDelivered, VIDEO_DXGI_IDLE_REPEAT_MS * time.Millisecond)
	if state.paced && time.tick_diff(repeat, state.nextDue) > 0 {
		return state.nextDue, true
	}
	return repeat, true
}

@(private = "file")
VideoDXGISource_deliver :: proc(state: ^VideoDXGISource, frame: ^VideoSourceFrame, now: time.Tick) {
	stride := state.width * 4
	if state.pointerDirty {
		VideoPointerOverlay_restore(&state.overlay, raw_data(state.image), stride)
		if state.pointerVisible && state.haveShape {
			VideoPointerOverlay_draw(
				&state.overlay,
				raw_data(state.image),
				stride,
				state.width,
				state.height,
				state.shape,
				state.pointerX,
				state.pointerY,
			)
		}
		state.pointerDirty = false
	}
	if !state.fresh {
		state.stats.framesRepeated += 1
	}
	state.stats.framesDelivered += 1
	elapsed := i64(time.tick_diff(state.start, now))
	frame^ = {
		format    = .BGRX,
		width     = state.width,
		height    = state.height,
		planes    = {raw_data(state.image), nil, nil},
		strides   = {stride, 0, 0},
		timestamp = elapsed * common.VIDEO_TIMESTAMP_RATE / i64(time.Second),
		index     = state.index,
	}
	state.index += 1
	state.fresh = false
	state.deliveredAny = true
	state.lastDelivered = now
	interval := time.Duration(i64(time.Second) / i64(state.fps))
	state.nextDue = time.tick_add(state.nextDue, interval)
	if time.tick_diff(state.nextDue, now) > 0 {
		// Behind by more than a frame: start over rather than bursting.
		state.nextDue = time.tick_add(now, interval)
	}
}

@(private = "file")
videoDXGINextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoDXGISource)(data)
	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeoutMS, 0)) * time.Millisecond)
	for {
		if state.failed {
			return .Error
		}
		now := time.tick_now()
		if state.duplication == nil && !VideoDXGISource_recover(state, now) {
			if state.failed {
				return .Error
			}
			// Lost: the last picture is repeated while recovery waits.
			if VideoDXGISource_ready(state, now) {
				VideoDXGISource_deliver(state, frame, now)
				return .Frame
			}
			remaining := time.tick_diff(now, deadline)
			if remaining <= 0 {
				return .NoFrame
			}
			pause := min(remaining, max(time.tick_diff(now, state.nextRetry), time.Millisecond))
			if wake, ok := VideoDXGISource_wakeAt(state); ok {
				pause = min(pause, max(time.tick_diff(now, wake), time.Millisecond))
			}
			time.sleep(pause)
			continue
		}
		if VideoDXGISource_ready(state, now) {
			VideoDXGISource_deliver(state, frame, now)
			return .Frame
		}
		wait := time.tick_diff(now, deadline)
		if wait <= 0 {
			return .NoFrame
		}
		if wake, ok := VideoDXGISource_wakeAt(state); ok {
			wait = min(wait, max(time.tick_diff(now, wake), 0))
		}
		waitMS := u32((i64(wait) + i64(time.Millisecond) - 1) / i64(time.Millisecond))
		switch VideoDXGISource_acquire(state, waitMS) {
		case .Updated, .Timeout:
		case .Lost:
			// The error stays readable (lastError) while recovery runs.
			VideoDXGISource_lose(state, time.tick_now())
		case .Failed:
			state.failed = true
			VideoDXGISource_releaseDuplication(state)
			return .Error
		}
	}
}
