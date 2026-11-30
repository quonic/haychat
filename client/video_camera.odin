package client

// The camera source (#89 design 7.2, 8.2, #209): `camera[:NAME]` on SDL3's camera API.
//
// Threads. SDL's camera functions are safe to call from any thread (SDL_camera.h), but the
// subsystem is started on the main thread (videoCameraInit; SDL wants SDL_Init's subsystems
// there, and Media Foundation sets up COM on the calling thread). The UI thread enumerates
// (videoCameraListDevices, videoCameraListFormats) and opens; the capture thread pulls frames
// (AcquireCameraFrame, ReleaseCameraFrame, GetCameraPermissionState) inside nextFrame, polling,
// because SDL's own camera thread fills a small queue and offers no wait.
//
// Removal. A camera that disappears or fails is not an error in SDL: it becomes a "zombie" that
// keeps delivering black frames, and SDL queues SDL_EVENT_CAMERA_DEVICE_REMOVED for the next
// event pump. So whoever owns the SDL event loop passes events to videoCameraHandleEvent (the
// window's loop does), or, without a loop (the harness, the probe), calls videoCameraPumpEvents
// on the main thread now and then. The source then ends with VIDEO_CAMERA_DISCONNECTED_MESSAGE.
// A camera that stops delivering frames ends with VIDEO_CAMERA_STALLED_MESSAGE: SDL 3.4's
// PipeWire driver never reports a removed node (its frames just stop, and the camera stays
// listed until the subsystem restarts), so on PipeWire that is how a removal ends the source.
//
// Permission. Where the system asks the user (macOS, Android, a browser), SDL opens the camera
// pending and decides later; the source waits without frames (VideoCameraStatus.WaitingFor-
// Permission, for the UI to show) and ends with VIDEO_CAMERA_DENIED_MESSAGE if denied. Linux's
// V4L2 and PipeWire drivers and Windows' Media Foundation approve at once.
//
// Formats. SDL does not decode MJPG, so the source never picks it. It prefers NV12, YUY2 and
// I420 (and YV12, read as I420 with its chroma planes swapped), then 32-bit RGB, then any other
// format SDL can convert to NV12 itself; at the size and rate closest to the wanted ones without
// exceeding them where it can (videoCameraChooseFormat). Frames go to the engine as SDL delivers
// them, borrowed until the next nextFrame, and the capture thread converts and scales them.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import "../common"
import "vpx"
import SDL "vendor:sdl3"

VIDEO_CAMERA_SPEC_KIND :: "camera"

VIDEO_CAMERA_NOT_STARTED_MESSAGE :: "The camera subsystem is not started"
VIDEO_CAMERA_NONE_MESSAGE :: "No camera was found"
VIDEO_CAMERA_DISCONNECTED_MESSAGE :: "The camera was disconnected"
VIDEO_CAMERA_DENIED_MESSAGE :: "Permission to use the camera was denied"
VIDEO_CAMERA_WAITING_MESSAGE :: "Waiting for permission to use the camera"
VIDEO_CAMERA_STALLED_MESSAGE :: "The camera stopped sending pictures"
VIDEO_CAMERA_NO_FORMAT_MESSAGE ::
	"The camera offers only picture formats HayChat cannot read (such as MJPG)"

// How long an approved camera may take to deliver its first frame, and the longest gap between
// frames after that, before the source ends.
VIDEO_CAMERA_FIRST_FRAME_TIMEOUT_MS :: 10_000
VIDEO_CAMERA_STALL_TIMEOUT_MS :: 3_000
// How often nextFrame looks for a new frame while it waits.
VIDEO_CAMERA_POLL_MS :: 4
// Open camera sources that removal events can reach, and removals remembered for a camera
// opened while its removal event was being handled.
VIDEO_CAMERA_OPEN_MAX :: 8
VIDEO_CAMERA_REMOVED_HISTORY :: 16
// A wanted frame rate counts as reached at two thirds of it (20 of 30, 10 of 15).
@(private = "file")
VIDEO_CAMERA_RATE_FLOOR_NUMERATOR :: 2
@(private = "file")
VIDEO_CAMERA_RATE_FLOOR_DENOMINATOR :: 3

// ── Settings (config.json) ────────────────────────────────────────

VideoCameraResolution :: enum {
	P360,
	P480,
	P720,
}

VIDEO_CAMERA_DEFAULT_RESOLUTION :: VideoCameraResolution.P720
VIDEO_CAMERA_DEFAULT_FPS :: 30
VIDEO_CAMERA_FPS_LOW :: 15

// video_camera_resolution's values.
VIDEO_CAMERA_RESOLUTION_VALUES := [VideoCameraResolution]string {
	.P360 = "360p",
	.P480 = "480p",
	.P720 = "720p",
}

// The largest picture each resolution asks for: 16:9 at that height, so a 4:3 camera's
// 640x480 fits 480p.
VIDEO_CAMERA_RESOLUTION_SIZES := [VideoCameraResolution][2]int {
	.P360 = {640, 360},
	.P480 = {854, 480},
	.P720 = {1280, 720},
}

// The camera settings, validated, with the defaults filled in. device borrows from the config.
VideoCameraSettings :: struct {
	// An SDL camera name; empty for the default camera.
	device:     string,
	resolution: VideoCameraResolution,
	// VIDEO_CAMERA_FPS_LOW or VIDEO_CAMERA_DEFAULT_FPS.
	fps:        int,
}

VIDEO_CAMERA_DEFAULT_SETTINGS :: VideoCameraSettings {
	resolution = VIDEO_CAMERA_DEFAULT_RESOLUTION,
	fps        = VIDEO_CAMERA_DEFAULT_FPS,
}

videoCameraResolutionFromConfigValue :: proc(value: string) -> (VideoCameraResolution, bool) {
	for text, resolution in VIDEO_CAMERA_RESOLUTION_VALUES {
		if value == text {
			return resolution, true
		}
	}
	return VIDEO_CAMERA_DEFAULT_RESOLUTION, false
}

// The allowed rate nearest to fps: 15 up to 22, else 30.
videoCameraFPSClamp :: proc(fps: int) -> int {
	if fps <= (VIDEO_CAMERA_FPS_LOW + VIDEO_CAMERA_DEFAULT_FPS) / 2 {
		return VIDEO_CAMERA_FPS_LOW
	}
	return VIDEO_CAMERA_DEFAULT_FPS
}

// Config_videoCameraSettings reads video_camera_device, video_camera_resolution and
// video_camera_fps: an unknown resolution is the default, a rate other than 15 or 30 the
// nearest of the two.
Config_videoCameraSettings :: proc(config: Config) -> VideoCameraSettings {
	settings := VIDEO_CAMERA_DEFAULT_SETTINGS
	settings.device = config.video_camera_device
	settings.resolution, _ = videoCameraResolutionFromConfigValue(config.video_camera_resolution)
	if fps, ok := config.video_camera_fps.?; ok {
		settings.fps = videoCameraFPSClamp(fps)
	}
	return settings
}

// Config_setVideoCameraSettings stores settings, leaving a default unset so a later change of
// the default still reaches this user.
Config_setVideoCameraSettings :: proc(config: ^Config, settings: VideoCameraSettings) {
	// settings.device may borrow from the field it replaces.
	device := strings.clone(settings.device, context.temp_allocator)
	delete(config.video_camera_device)
	config.video_camera_device = strings.clone(device)
	delete(config.video_camera_resolution)
	config.video_camera_resolution = ""
	if settings.resolution != VIDEO_CAMERA_DEFAULT_RESOLUTION {
		config.video_camera_resolution = strings.clone(
			VIDEO_CAMERA_RESOLUTION_VALUES[settings.resolution],
		)
	}
	config.video_camera_fps = nil
	if fps := videoCameraFPSClamp(settings.fps); fps != VIDEO_CAMERA_DEFAULT_FPS {
		config.video_camera_fps = fps
	}
}

// videoCameraSettingsSourceSpec is the source spec the settings ask for (V-D opens it when the
// user turns the camera on). The device name stays borrowed from settings.
videoCameraSettingsSourceSpec :: proc(settings: VideoCameraSettings) -> VideoSourceSpec {
	size := VIDEO_CAMERA_RESOLUTION_SIZES[settings.resolution]
	return {
		kind = .Camera,
		width = size[0],
		height = size[1],
		fps = videoCameraFPSClamp(settings.fps),
		device = settings.device,
	}
}

// ── Formats and the format choice (pure) ──────────────────────────

// How the source reads a camera format.
VideoCameraFormatClass :: enum {
	// The engine converts it: NV12, YUY2, I420, YV12.
	YUV,
	// The engine converts it: 32-bit RGB.
	RGB,
	// SDL converts it to NV12 first (UYVY, NV21, 24-bit RGB, ...): more work per frame.
	Converted,
	// Never: MJPG (SDL does not decode it) and anything else SDL cannot convert.
	Unusable,
}

// One mode a camera offers (an SDL_CameraSpec). fpsNumerator / fpsDenominator is the rate.
VideoCameraFormat :: struct {
	pixelFormat:    SDL.PixelFormat,
	width:          int,
	height:         int,
	fpsNumerator:   int,
	fpsDenominator: int,
}

// What videoCameraChooseFormat picked.
VideoCameraChoice :: struct {
	// Into the format list.
	index:        int,
	format:       VideoCameraFormat,
	class:        VideoCameraFormatClass,
	// The format to ask SDL for: the camera's own, or NV12 when SDL converts.
	outputFormat: SDL.PixelFormat,
}

// SDL_ISPIXELFORMAT_FOURCC.
@(private = "file")
videoCameraIsFourCC :: proc(format: SDL.PixelFormat) -> bool {
	return format != .UNKNOWN && (u32(format) >> 28) & 0x0f != 1
}

videoCameraFormatClass :: proc(format: SDL.PixelFormat) -> VideoCameraFormatClass {
	#partial switch format {
	case .NV12, .YUY2, .IYUV, .YV12:
		return .YUV
	case .BGRA32, .RGBA32, .BGRX32, .RGBX32:
		return .RGB
	case .UYVY, .YVYU, .NV21:
		return .Converted
	case .UNKNOWN, .MJPG:
		return .Unusable
	}
	// Other packed RGB layouts SDL converts; other FourCCs (P010, external formats) it may not.
	return videoCameraIsFourCC(format) ? .Unusable : .Converted
}

// The engine's name for a surface format the source hands over as it is (YV12 is I420 with its
// chroma planes swapped by videoCameraSurfaceFrame).
videoCameraEngineFormat :: proc(format: SDL.PixelFormat) -> (vpx.PixelFormat, bool) {
	#partial switch format {
	case .NV12:
		return .NV12, true
	case .YUY2:
		return .YUY2, true
	case .IYUV, .YV12:
		return .I420, true
	case .BGRA32:
		return .BGRA, true
	case .RGBA32:
		return .RGBA, true
	case .BGRX32:
		return .BGRX, true
	case .RGBX32:
		return .RGBX, true
	}
	return .I420, false
}

videoCameraFormatName :: proc(format: SDL.PixelFormat) -> string {
	#partial switch format {
	case .NV12:
		return "NV12"
	case .YUY2:
		return "YUY2"
	case .IYUV:
		return "I420"
	case .YV12:
		return "YV12"
	case .MJPG:
		return "MJPG"
	case .UYVY:
		return "UYVY"
	case .YVYU:
		return "YVYU"
	case .NV21:
		return "NV21"
	case .BGRA32:
		return "BGRA"
	case .RGBA32:
		return "RGBA"
	case .BGRX32:
		return "BGRX"
	case .RGBX32:
		return "RGBX"
	}
	return string(SDL.GetPixelFormatName(format))
}

// The rate in frames per second, rounded down; 0 when unknown.
videoCameraFormatFPS :: proc(format: VideoCameraFormat) -> int {
	if format.fpsNumerator <= 0 || format.fpsDenominator <= 0 {
		return 0
	}
	return format.fpsNumerator / format.fpsDenominator
}

// The order of preference, lexicographic: what the source would deliver and how much it costs.
@(private = "file")
VideoCameraRank :: struct {
	// 0: the size fits and the rate reaches the floor; 1: only the rate (the engine scales
	// down); 2: only the size; 3: neither.
	tier:       int,
	// Within tiers 0 and 2 the larger area wins, within 1 and 3 the smaller: as negated or
	// plain area, lower is better.
	area:       int,
	// The rate delivered after the rate limit, negated: lower is better.
	delivered:  int,
	// Frames above the wanted rate, which the engine drops.
	excessRate: int,
	class:      VideoCameraFormatClass,
	// YUV formats in the order NV12, YUY2, I420, YV12.
	formatRank: int,
}

@(private = "file")
videoCameraRankLess :: proc(a, b: VideoCameraRank) -> bool {
	if a.tier != b.tier {
		return a.tier < b.tier
	}
	if a.area != b.area {
		return a.area < b.area
	}
	if a.delivered != b.delivered {
		return a.delivered < b.delivered
	}
	if a.excessRate != b.excessRate {
		return a.excessRate < b.excessRate
	}
	if a.class != b.class {
		return a.class < b.class
	}
	return a.formatRank < b.formatRank
}

@(private = "file")
videoCameraRank :: proc(
	format: VideoCameraFormat,
	class: VideoCameraFormatClass,
	wantWidth, wantHeight, wantFPS: int,
) -> VideoCameraRank {
	// A camera that does not say its rate is taken to reach the wanted one.
	fps := videoCameraFormatFPS(format)
	if fps == 0 {
		fps = wantFPS
	}
	sizeFits := format.width <= wantWidth && format.height <= wantHeight
	rateOK :=
		fps * VIDEO_CAMERA_RATE_FLOOR_DENOMINATOR >= wantFPS * VIDEO_CAMERA_RATE_FLOOR_NUMERATOR
	rank: VideoCameraRank
	switch {
	case sizeFits && rateOK:
		rank.tier = 0
	case rateOK:
		rank.tier = 1
	case sizeFits:
		rank.tier = 2
	case:
		rank.tier = 3
	}
	area := format.width * format.height
	rank.area = sizeFits ? -area : area
	rank.delivered = -min(fps, wantFPS)
	rank.excessRate = max(fps - wantFPS, 0)
	rank.class = class
	#partial switch format.pixelFormat {
	case .NV12:
		rank.formatRank = 0
	case .YUY2:
		rank.formatRank = 1
	case .IYUV:
		rank.formatRank = 2
	case:
		rank.formatRank = 3
	}
	return rank
}

// videoCameraChooseFormat picks the camera mode to open for a wanted size and rate (see the
// file comment); ties keep SDL's order. false when every mode is unusable or the list is empty.
videoCameraChooseFormat :: proc(
	formats: []VideoCameraFormat,
	wantWidth, wantHeight, wantFPS: int,
) -> (
	choice: VideoCameraChoice,
	ok: bool,
) {
	best: VideoCameraRank
	for format, index in formats {
		class := videoCameraFormatClass(format.pixelFormat)
		if class == .Unusable || format.width < vpx.MIN_SIZE || format.height < vpx.MIN_SIZE {
			continue
		}
		rank := videoCameraRank(format, class, wantWidth, wantHeight, wantFPS)
		if ok && !videoCameraRankLess(rank, best) {
			continue
		}
		best = rank
		choice = {
			index        = index,
			format       = format,
			class        = class,
			outputFormat = class == .Converted ? .NV12 : format.pixelFormat,
		}
		ok = true
	}
	return
}

// ── Devices ───────────────────────────────────────────────────────

VideoCameraPosition :: enum {
	Unknown,
	FrontFacing,
	BackFacing,
}

// One camera SDL lists. name is owned (videoCameraDevicesDestroy).
VideoCameraDevice :: struct {
	id:       SDL.CameraID,
	name:     string,
	position: VideoCameraPosition,
}

// videoCameraPickDevice is the camera a spec's NAME means: an exact name, then one that
// differs only in case; with no name, the first front-facing camera, else the first. -1 when
// none matches. Two cameras with the same name: the first.
videoCameraPickDevice :: proc(devices: []VideoCameraDevice, name: string) -> int {
	if len(devices) == 0 {
		return -1
	}
	if name == "" {
		for device, index in devices {
			if device.position == .FrontFacing {
				return index
			}
		}
		return 0
	}
	for device, index in devices {
		if device.name == name {
			return index
		}
	}
	for device, index in devices {
		if strings.equal_fold(device.name, name) {
			return index
		}
	}
	return -1
}

// Whether the camera subsystem runs (videoCameraInit).
videoCameraStarted :: proc() -> bool {
	return .CAMERA in SDL.WasInit({.CAMERA})
}

@(private = "file")
videoCameraOwnsSubsystem: bool

// videoCameraInit starts SDL's camera subsystem on demand (not at app start, so a client that
// never uses the camera never loads a camera driver). Call it on the main thread. Idempotent;
// SDL_CAMERA_DRIVER (environment or hint) picks the driver (v4l2, pipewire on Linux,
// mediafoundation on Windows).
videoCameraInit :: proc() -> (ok: bool, errorText: string) {
	if videoCameraStarted() {
		return true, ""
	}
	if !SDL.InitSubSystem({.CAMERA}) {
		return false, fmt.tprintf("The camera subsystem did not start: %s", SDL.GetError())
	}
	videoCameraOwnsSubsystem = true
	return true, ""
}

// videoCameraShutdown stops the subsystem videoCameraInit started, after every camera source
// is closed. Main thread.
videoCameraShutdown :: proc() {
	if videoCameraOwnsSubsystem {
		SDL.QuitSubSystem({.CAMERA})
		videoCameraOwnsSubsystem = false
	}
}

// The running camera driver's name, "" when the subsystem is not started.
videoCameraDriver :: proc() -> string {
	return string(SDL.GetCurrentCameraDriver())
}

// videoCameraListDevices lists the cameras in SDL's order. Any thread, once started; the list
// changes when videoCameraDeviceListVersion moves.
videoCameraListDevices :: proc(
	allocator := context.allocator,
) -> (
	devices: []VideoCameraDevice,
	ok: bool,
	errorText: string,
) {
	if !videoCameraStarted() {
		return nil, false, VIDEO_CAMERA_NOT_STARTED_MESSAGE
	}
	count: i32
	ids := SDL.GetCameras(&count)
	if ids == nil {
		return nil, count == 0, count == 0 ? "" : string(SDL.GetError())
	}
	defer SDL.free(ids)
	devices = make([]VideoCameraDevice, count, allocator)
	for index in 0 ..< int(count) {
		id := ids[index]
		position := VideoCameraPosition.Unknown
		#partial switch SDL.GetCameraPosition(id) {
		case .FRONT_FACING:
			position = .FrontFacing
		case .BACK_FACING:
			position = .BackFacing
		}
		devices[index] = {
			id       = id,
			name     = strings.clone_from_cstring(SDL.GetCameraName(id), allocator),
			position = position,
		}
	}
	return devices, true, ""
}

videoCameraDevicesDestroy :: proc(devices: []VideoCameraDevice, allocator := context.allocator) {
	for device in devices {
		delete(device.name, allocator)
	}
	delete(devices, allocator)
}

// videoCameraListFormats lists a camera's modes in SDL's order (formats first, then larger
// sizes, then higher rates). Some systems list none until permission is granted.
videoCameraListFormats :: proc(
	id: SDL.CameraID,
	allocator := context.allocator,
) -> []VideoCameraFormat {
	count: i32
	specs := SDL.GetCameraSupportedFormats(id, &count)
	if specs == nil {
		return nil
	}
	defer SDL.free(specs)
	formats := make([]VideoCameraFormat, count, allocator)
	for index in 0 ..< int(count) {
		spec := specs[index]
		formats[index] = {
			pixelFormat    = spec.format,
			width          = int(spec.width),
			height         = int(spec.height),
			fpsNumerator   = int(spec.framerate_numerator),
			fpsDenominator = int(spec.framerate_denominator),
		}
	}
	return formats
}

// ── Events and the open-camera registry ───────────────────────────

VideoCameraStatus :: enum i32 {
	Opening,
	// The system has not decided yet: no frames, VIDEO_CAMERA_WAITING_MESSAGE.
	WaitingForPermission,
	// Approved, before the first frame.
	Starting,
	Running,
	// Ended: the source's nextFrame returns Error with the reason in lastError.
	Denied,
	Disconnected,
	Stalled,
	Failed,
}

// The reason the UI shows for a status; "" while the camera opens or runs.
videoCameraStatusText :: proc(status: VideoCameraStatus) -> string {
	switch status {
	case .Opening, .Starting, .Running:
		return ""
	case .WaitingForPermission:
		return VIDEO_CAMERA_WAITING_MESSAGE
	case .Denied:
		return VIDEO_CAMERA_DENIED_MESSAGE
	case .Disconnected:
		return VIDEO_CAMERA_DISCONNECTED_MESSAGE
	case .Stalled:
		return VIDEO_CAMERA_STALLED_MESSAGE
	case .Failed:
		return "The camera failed"
	}
	return ""
}

@(private = "file")
VideoCameraRegistry :: struct {
	mutex:             sync.Mutex,
	open:              [VIDEO_CAMERA_OPEN_MAX]^VideoCameraSourceState,
	removed:           [VIDEO_CAMERA_REMOVED_HISTORY]SDL.CameraID,
	removedNext:       int,
	deviceListVersion: u64,
}

@(private = "file")
videoCameraRegistry: VideoCameraRegistry

// Moves on every camera added or removed and every permission decision, so a device list or a
// permission reason on screen knows to refresh. Any thread.
videoCameraDeviceListVersion :: proc() -> u64 {
	return sync.atomic_load(&videoCameraRegistry.deviceListVersion)
}

// videoCameraHandleEvent takes the SDL event loop's camera events: a removal ends that camera's
// open sources. Returns true for a camera event (redraw what lists cameras). Main thread.
videoCameraHandleEvent :: proc(event: ^SDL.Event) -> bool {
	#partial switch event.type {
	case .CAMERA_DEVICE_REMOVED:
		videoCameraMarkRemoved(event.cdevice.which)
	case .CAMERA_DEVICE_ADDED, .CAMERA_DEVICE_APPROVED, .CAMERA_DEVICE_DENIED:
	case:
		return false
	}
	sync.atomic_add(&videoCameraRegistry.deviceListVersion, 1)
	return true
}

// videoCameraPumpEvents is the event loop for programs without one (the harness, the probe):
// it pumps SDL's events and takes only the camera events off the queue. Main thread.
videoCameraPumpEvents :: proc() -> (handled: int) {
	if !videoCameraStarted() {
		return 0
	}
	SDL.PumpEvents()
	events: [16]SDL.Event
	for {
		count := SDL.PeepEvents(
			&events[0],
			len(events),
			.GETEVENT,
			.CAMERA_DEVICE_ADDED,
			.CAMERA_DEVICE_DENIED,
		)
		if count <= 0 {
			return
		}
		for index in 0 ..< count {
			_ = videoCameraHandleEvent(&events[index])
			handled += 1
		}
		if count < len(events) {
			return
		}
	}
}

@(private = "file")
videoCameraMarkRemoved :: proc(id: SDL.CameraID) {
	registry := &videoCameraRegistry
	sync.mutex_lock(&registry.mutex)
	defer sync.mutex_unlock(&registry.mutex)
	registry.removed[registry.removedNext] = id
	registry.removedNext = (registry.removedNext + 1) % len(registry.removed)
	for state in registry.open {
		if state != nil && state.cameraID == id {
			sync.atomic_store(&state.removed, true)
		}
	}
}

@(private = "file")
videoCameraRegister :: proc(state: ^VideoCameraSourceState) -> bool {
	registry := &videoCameraRegistry
	sync.mutex_lock(&registry.mutex)
	defer sync.mutex_unlock(&registry.mutex)
	for id in registry.removed {
		if id != 0 && id == state.cameraID {
			sync.atomic_store(&state.removed, true)
		}
	}
	for &slot in registry.open {
		if slot == nil {
			slot = state
			return true
		}
	}
	return false
}

@(private = "file")
videoCameraUnregister :: proc(state: ^VideoCameraSourceState) {
	registry := &videoCameraRegistry
	sync.mutex_lock(&registry.mutex)
	defer sync.mutex_unlock(&registry.mutex)
	for &slot in registry.open {
		if slot == state {
			slot = nil
		}
	}
}

// ── Timestamps ────────────────────────────────────────────────────

// Maps SDL's frame times (nanoseconds on SDL_GetTicksNS's clock) to the engine's 90 kHz capture
// clock from the source's first frame, never backwards and never repeating.
VideoCameraClock :: struct {
	started: bool,
	firstNS: u64,
	lastNS:  u64,
	last:    i64,
}

// frameNS is the frame's time from SDL (0 when the driver gave none), nowNS the current time on
// the same clock, used when the frame's time is missing or does not move forward.
VideoCameraClock_timestamp :: proc(clock: ^VideoCameraClock, frameNS, nowNS: u64) -> i64 {
	ns := frameNS
	if ns == 0 || (clock.started && ns <= clock.lastNS) {
		ns = max(nowNS, clock.lastNS)
	}
	if !clock.started {
		clock^ = {
			started = true,
			firstNS = ns,
			lastNS  = ns,
		}
		return 0
	}
	delta := ns > clock.firstNS ? ns - clock.firstNS : 0
	timestamp := i64(delta / 1000) * common.VIDEO_TIMESTAMP_RATE / 1_000_000
	if timestamp <= clock.last {
		timestamp = clock.last + 1
	}
	clock.last = timestamp
	clock.lastNS = max(clock.lastNS, ns)
	return timestamp
}

// ── The source ────────────────────────────────────────────────────

VideoCameraPermission :: enum {
	Pending,
	Approved,
	Denied,
}

// What the source needs from a camera: SDL's, or a test's fake. Called on the capture thread.
VideoCameraBackend :: struct {
	data:       rawptr,
	permission: proc(data: rawptr) -> VideoCameraPermission,
	// A frame and its time in nanoseconds, or nil when none is ready.
	acquire:    proc(data: rawptr, timestampNS: ^u64) -> ^SDL.Surface,
	release:    proc(data: rawptr, surface: ^SDL.Surface),
	close:      proc(data: rawptr),
	// The current time on the frames' clock.
	nowNS:      proc(data: rawptr) -> u64,
}

// Timeouts, overridable by tests.
VideoCameraTimeouts :: struct {
	firstFrameMS: int,
	stallMS:      int,
	pollMS:       int,
}

VIDEO_CAMERA_DEFAULT_TIMEOUTS :: VideoCameraTimeouts {
	firstFrameMS = VIDEO_CAMERA_FIRST_FRAME_TIMEOUT_MS,
	stallMS      = VIDEO_CAMERA_STALL_TIMEOUT_MS,
	pollMS       = VIDEO_CAMERA_POLL_MS,
}

@(private = "file")
VideoCameraSourceState :: struct {
	backend:    VideoCameraBackend,
	cameraID:   SDL.CameraID,
	timeouts:   VideoCameraTimeouts,
	registered: bool,
	// Set by videoCameraHandleEvent on the main thread.
	removed:    bool,
	// VideoCameraStatus, read by the UI from any thread.
	status:     VideoCameraStatus,
	held:       ^SDL.Surface,
	clock:      VideoCameraClock,
	next:       u64,
	// Older frames given back unseen because a newer one was waiting.
	skipped:    u64,
	// When the camera was approved and when its last frame came (zero: not yet).
	approvedAt: time.Tick,
	lastFrame:  time.Tick,
	errorText:  [160]u8,
	errorLen:   int,
	allocator:  mem.Allocator,
}

// Opens the SDL camera spec names (see the file comment). Wanted size and rate come from spec
// (0 means 720p@30); spec.device is the name. The subsystem must be started.
videoOpenCameraSource :: proc(
	spec: VideoSourceSpec,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	if !videoCameraStarted() {
		return {}, false, VIDEO_CAMERA_NOT_STARTED_MESSAGE
	}
	devices, listed, listError := videoCameraListDevices(context.temp_allocator)
	if !listed {
		return {}, false, listError
	}
	if len(devices) == 0 {
		return {}, false, VIDEO_CAMERA_NONE_MESSAGE
	}
	picked := videoCameraPickDevice(devices, spec.device)
	if picked < 0 {
		return {}, false, fmt.tprintf("No camera is named \"%s\"", spec.device)
	}
	device := devices[picked]
	defaultSize := VIDEO_CAMERA_RESOLUTION_SIZES[VIDEO_CAMERA_DEFAULT_RESOLUTION]
	wantWidth := spec.width > 0 ? spec.width : defaultSize[0]
	wantHeight := spec.height > 0 ? spec.height : defaultSize[1]
	wantFPS := spec.fps > 0 ? spec.fps : VIDEO_CAMERA_DEFAULT_FPS

	formats := videoCameraListFormats(device.id, context.temp_allocator)
	openSpec: SDL.CameraSpec
	if len(formats) > 0 {
		choice, chosen := videoCameraChooseFormat(formats, wantWidth, wantHeight, wantFPS)
		if !chosen {
			return {}, false, VIDEO_CAMERA_NO_FORMAT_MESSAGE
		}
		openSpec = {
			format                = choice.outputFormat,
			width                 = i32(choice.format.width),
			height                = i32(choice.format.height),
			framerate_numerator   = i32(choice.format.fpsNumerator),
			framerate_denominator = i32(choice.format.fpsDenominator),
		}
	} else {
		// No list before permission: SDL picks the mode nearest the wanted one and converts it.
		openSpec = {
			format                = .NV12,
			width                 = i32(wantWidth),
			height                = i32(wantHeight),
			framerate_numerator   = i32(wantFPS),
			framerate_denominator = 1,
		}
	}
	camera := SDL.OpenCamera(device.id, &openSpec)
	if camera == nil {
		return {}, false, fmt.tprintf("The camera did not open: %s", SDL.GetError())
	}
	width := int(openSpec.width)
	height := int(openSpec.height)
	fps := wantFPS
	actual: SDL.CameraSpec
	if SDL.GetCameraFormat(camera, &actual) && actual.width > 0 && actual.height > 0 {
		width = int(actual.width)
		height = int(actual.height)
		if actual.framerate_denominator > 0 && actual.framerate_numerator > 0 {
			fps = int(actual.framerate_numerator / actual.framerate_denominator)
		}
	}
	backend := VideoCameraBackend {
		data       = camera,
		permission = videoCameraSDLPermission,
		acquire    = videoCameraSDLAcquire,
		release    = videoCameraSDLRelease,
		close      = videoCameraSDLClose,
		nowNS      = videoCameraSDLNow,
	}
	return videoOpenCameraBackend(
		backend,
		device.id,
		width,
		height,
		clamp(fps, 1, VIDEO_SOURCE_MAX_FPS),
		VIDEO_CAMERA_DEFAULT_TIMEOUTS,
		allocator,
	)
}

// videoOpenCameraBackend makes a camera source over backend (taking it: closed on failure
// too). width, height and fps are what the source says it delivers before its first frame.
videoOpenCameraBackend :: proc(
	backend: VideoCameraBackend,
	cameraID: SDL.CameraID,
	width, height, fps: int,
	timeouts: VideoCameraTimeouts,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	state := new(VideoCameraSourceState, allocator)
	state.backend = backend
	state.cameraID = cameraID
	state.timeouts = timeouts
	state.allocator = allocator
	if !videoCameraRegister(state) {
		videoCameraClose(state)
		return {}, false, "Too many cameras are open"
	}
	state.registered = true
	source = {
		data      = state,
		nextFrame = videoCameraNextFrame,
		close     = videoCameraClose,
		lastError = videoCameraLastError,
		width     = width,
		height    = height,
		fps       = fps,
	}
	return source, true, ""
}

// videoCameraSourceStatus reads a camera source's status from any thread (the UI shows
// videoCameraStatusText). false when source is not a camera source.
videoCameraSourceStatus :: proc(source: ^VideoSource) -> (status: VideoCameraStatus, ok: bool) {
	if source == nil || source.data == nil || source.nextFrame != videoCameraNextFrame {
		return .Failed, false
	}
	state := (^VideoCameraSourceState)(source.data)
	return VideoCameraStatus(sync.atomic_load(&state.status)), true
}

// videoCameraSourceSkipped counts the frames a camera source gave back unseen because a newer
// one was waiting (the capture thread's own counter: read it on that thread, or after stop).
videoCameraSourceSkipped :: proc(source: ^VideoSource) -> u64 {
	if source == nil || source.data == nil || source.nextFrame != videoCameraNextFrame {
		return 0
	}
	return (^VideoCameraSourceState)(source.data).skipped
}

// videoCameraSurfaceFrame describes an SDL camera surface as an engine frame (planes as SDL lays
// YUV surfaces out: the chroma after the luma at its pitch). false for a format the engine
// cannot take or a surface without pixels.
videoCameraSurfaceFrame :: proc(surface: ^SDL.Surface, frame: ^VideoSourceFrame) -> bool {
	if surface == nil || surface.pixels == nil || surface.w <= 0 || surface.h <= 0 {
		return false
	}
	format, known := videoCameraEngineFormat(surface.format)
	if !known {
		return false
	}
	pixels := ([^]u8)(surface.pixels)
	pitch := int(surface.pitch)
	height := int(surface.h)
	frame.format = format
	frame.width = int(surface.w)
	frame.height = height
	frame.planes = {pixels, nil, nil}
	frame.strides = {pitch, 0, 0}
	#partial switch surface.format {
	case .NV12:
		frame.planes[1] = pixels[pitch * height:]
		frame.strides[1] = 2 * ((pitch + 1) / 2)
	case .IYUV, .YV12:
		chromaPitch := (pitch + 1) / 2
		first := pixels[pitch * height:]
		second := first[chromaPitch * ((height + 1) / 2):]
		frame.strides[1] = chromaPitch
		frame.strides[2] = chromaPitch
		if surface.format == .IYUV {
			frame.planes[1] = first
			frame.planes[2] = second
		} else {
			frame.planes[1] = second
			frame.planes[2] = first
		}
	}
	return true
}

@(private = "file")
videoCameraFail :: proc(
	state: ^VideoCameraSourceState,
	status: VideoCameraStatus,
	text: string,
) -> VideoSourceResult {
	sync.atomic_store(&state.status, status)
	state.errorLen = copy(state.errorText[:], text)
	return .Error
}

@(private = "file")
videoCameraEnded :: proc(status: VideoCameraStatus) -> bool {
	#partial switch status {
	case .Denied, .Disconnected, .Stalled, .Failed:
		return true
	}
	return false
}

@(private = "file")
videoCameraReleaseHeld :: proc(state: ^VideoCameraSourceState) {
	if state.held != nil {
		state.backend.release(state.backend.data, state.held)
		state.held = nil
	}
}

@(private = "file")
videoCameraNextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoCameraSourceState)(data)
	videoCameraReleaseHeld(state)
	if videoCameraEnded(VideoCameraStatus(sync.atomic_load(&state.status))) {
		return .Error
	}
	started := time.tick_now()
	for {
		now := time.tick_now()
		if sync.atomic_load(&state.removed) {
			return videoCameraFail(state, .Disconnected, VIDEO_CAMERA_DISCONNECTED_MESSAGE)
		}
		switch state.backend.permission(state.backend.data) {
		case .Denied:
			return videoCameraFail(state, .Denied, VIDEO_CAMERA_DENIED_MESSAGE)
		case .Pending:
			sync.atomic_store(&state.status, VideoCameraStatus.WaitingForPermission)
		case .Approved:
			if state.approvedAt == {} {
				state.approvedAt = now
				sync.atomic_store(&state.status, VideoCameraStatus.Starting)
			}
			timestampNS: u64
			surface := state.backend.acquire(state.backend.data, &timestampNS)
			// SDL hands out the oldest frame it holds: take the newest and give the rest back,
			// so a backlog (at the start, or after a slow encode) never reaches the engine.
			for surface != nil {
				newerNS: u64
				newer := state.backend.acquire(state.backend.data, &newerNS)
				if newer == nil {
					break
				}
				state.backend.release(state.backend.data, surface)
				surface = newer
				timestampNS = newerNS
				state.skipped += 1
			}
			if surface != nil {
				if !videoCameraSurfaceFrame(surface, frame) {
					format := surface.format
					state.backend.release(state.backend.data, surface)
					text := fmt.tprintf(
						"The camera sent pictures in a format HayChat cannot read (%s)",
						videoCameraFormatName(format),
					)
					return videoCameraFail(state, .Failed, text)
				}
				state.held = surface
				nowNS := state.backend.nowNS(state.backend.data)
				frame.timestamp = VideoCameraClock_timestamp(&state.clock, timestampNS, nowNS)
				frame.index = state.next
				state.next += 1
				state.lastFrame = now
				sync.atomic_store(&state.status, VideoCameraStatus.Running)
				return .Frame
			}
			since := state.lastFrame
			limit := state.timeouts.stallMS
			if since == {} {
				since = state.approvedAt
				limit = state.timeouts.firstFrameMS
			}
			if time.duration_milliseconds(time.tick_diff(since, now)) >= f64(limit) {
				return videoCameraFail(state, .Stalled, VIDEO_CAMERA_STALLED_MESSAGE)
			}
		}
		waited := int(time.duration_milliseconds(time.tick_diff(started, now)))
		if waited >= timeoutMS {
			return .NoFrame
		}
		time.sleep(time.Duration(min(timeoutMS - waited, state.timeouts.pollMS)) * time.Millisecond)
	}
}

@(private = "file")
videoCameraClose :: proc(data: rawptr) {
	state := (^VideoCameraSourceState)(data)
	allocator := state.allocator
	if state.registered {
		videoCameraUnregister(state)
	}
	videoCameraReleaseHeld(state)
	if state.backend.close != nil {
		state.backend.close(state.backend.data)
	}
	free(state, allocator)
}

@(private = "file")
videoCameraLastError :: proc(data: rawptr) -> string {
	state := (^VideoCameraSourceState)(data)
	return string(state.errorText[:state.errorLen])
}

// ── SDL backend ───────────────────────────────────────────────────

@(private = "file")
videoCameraSDLPermission :: proc(data: rawptr) -> VideoCameraPermission {
	switch SDL.GetCameraPermissionState((^SDL.Camera)(data)) {
	case .APPROVED:
		return .Approved
	case .DENIED:
		return .Denied
	case .PENDING:
		return .Pending
	}
	return .Pending
}

@(private = "file")
videoCameraSDLAcquire :: proc(data: rawptr, timestampNS: ^u64) -> ^SDL.Surface {
	return SDL.AcquireCameraFrame((^SDL.Camera)(data), timestampNS)
}

@(private = "file")
videoCameraSDLRelease :: proc(data: rawptr, surface: ^SDL.Surface) {
	SDL.ReleaseCameraFrame((^SDL.Camera)(data), surface)
}

@(private = "file")
videoCameraSDLClose :: proc(data: rawptr) {
	SDL.CloseCamera((^SDL.Camera)(data))
}

@(private = "file")
videoCameraSDLNow :: proc(data: rawptr) -> u64 {
	return SDL.GetTicksNS()
}
