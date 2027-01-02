package client

// The video UI's state and actions (#89 design 9, V5, V7, V11, #208): the layout, the surfaces
// the windows draw with, wanted quality from drawn sizes, the monitor picker, the camera preview
// and device list of Settings → Video, the Admin → Video form, and redraw pacing (9.3). The
// network side is video_state.odin (V-D); this file only calls its actions.

import "../common"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl3"

// The settings preview and the call area redraw at most this often (one frame per display
// refresh at 60 Hz) and never faster than the fastest stream on screen (design 9.3).
VIDEO_REDRAW_MAX_FPS :: 60
// The rate assumed for a stream whose rate is unknown.
VIDEO_REDRAW_DEFAULT_FPS :: 30

// One subscription the placement layer follows: when it appeared, so a stream never drawn is
// paused VIDEO_UNDRAWN_PAUSE_MS after it appeared.
VideoStreamTrack :: struct {
	key:     VideoStreamKey,
	sinceMS: u64,
}

// The Admin → Video form's number fields (design 4.1), in the order they are shown.
VideoAdminField :: enum u8 {
	MaxStreamsPerRoom,
	MaxStreamsPerServer,
	MaxTotalKbps,
	CameraKbps,
	CameraWidth,
	CameraHeight,
	CameraFps,
	ScreenKbps,
	ScreenWidth,
	ScreenHeight,
	ScreenFps,
	SoundKbps,
}

VideoAdminForm :: struct {
	serverID:      int,
	loaded:        bool,
	// The user changed something since the form was loaded: a new ServerVideoSettings does not
	// replace the edits.
	dirty:         bool,
	cameraEnabled: bool,
	screenEnabled: bool,
	screenSoundEnabled: bool,
	fields:        [VideoAdminField][dynamic]u8,
	// What the form was loaded from, and what the last Save sent (hasSent until the server's
	// ServerVideoSettings brings it back).
	base:          common.VideoSettings,
	sent:          common.VideoSettings,
	hasSent:       bool,
	// Owned: why the last Save was refused before sending, or "".
	error:         string,
}

VideoAdminForm_deinit :: proc(form: ^VideoAdminForm) {
	for &field in form.fields {
		delete(field)
	}
	delete(form.error)
	form^ = {}
}

VideoUIState :: struct {
	layout:              VideoLayoutState,
	pip:                 VideoPipState, // #225, video_pip.odin
	sound:               SoundUIState, // #226, sound_ui.odin
	// The surfaces of the open windows (the main window's, from runApp; borrowed).
	caches:              [dynamic]^VideoTextureCache,
	// Drawn with when no window registered one (no renderer: placeholders only).
	fallbackCache:       VideoTextureCache,
	tracks:              [dynamic]VideoStreamTrack,
	// The monitor picker of the Screen button (X11 and Windows).
	pickerOpen:          bool,
	monitors:            [dynamic]VideoScreenMonitor,
	monitorsDriver:      string, // SDL's static string
	monitorsReadMS:      u64, // the UI's clock
	monitorsChangedMS:   u64,
	// Settings → Video.
	settingsVisible:     bool,
	previewWanted:       bool,
	previewRunning:      bool,
	preview:             VideoPreview,
	previewError:        string, // owned
	cameraDevices:       []VideoCameraDevice,
	cameraListVersion:   u64,
	cameraListed:        bool,
	cameraNote:          string, // owned
	settingsContentH:    f32,
	admin:               VideoAdminForm,
	// Redraw pacing (app.odin): a frame store wake is waiting for its redraw.
	framePending:        bool,
	lastVideoFrameMS:    u64,
	// What the latest frame drew (VideoTextureCache_visible of every cache); nothing while unseen.
	drawnVisible:        bool,
	drawnMaxFps:         int,
	// #413: since when nobody sees the window (the UI's clock), nil while somebody does, and
	// whether that is long enough to pause the video.
	unseenSinceMS:       Maybe(u64),
	unseen:              bool,
}

State_videoUIDeinit :: proc(state: ^State) {
	ui := &state.videoUI
	State_videoPreviewStop(state)
	VideoLayoutState_deinit(&ui.layout)
	delete(ui.caches)
	delete(ui.fallbackCache.entries)
	delete(ui.tracks)
	delete(ui.monitors)
	delete(ui.previewError)
	videoCameraDevicesDestroy(ui.cameraDevices)
	delete(ui.cameraNote)
	VideoAdminForm_deinit(&ui.admin)
	ui^ = {}
}

// Registers a window's surface cache (runApp for the main window). A pop-out window will add
// its own and remove it when it closes.
State_videoAddCache :: proc(state: ^State, cache: ^VideoTextureCache) {
	append(&state.videoUI.caches, cache)
}

// The main window's surface cache (the first registered), for the views it draws.
State_videoMainCache :: proc(state: ^State) -> ^VideoTextureCache {
	if len(state.videoUI.caches) > 0 {
		return state.videoUI.caches[0]
	}
	return &state.videoUI.fallbackCache
}

State_videoRemoveCache :: proc(state: ^State, cache: ^VideoTextureCache) {
	for candidate, index in state.videoUI.caches {
		if candidate == cache {
			ordered_remove(&state.videoUI.caches, index)
			return
		}
	}
}

// ── Layout actions ────────────────────────────────────────────────

// Shows key large on the stage, the others in the strip.
State_videoFocus :: proc(state: ^State, key: VideoStreamKey) {
	state.videoUI.layout.mode = .Focus
	state.videoUI.layout.focused = key
}

// Back to the grid.
State_videoUnfocus :: proc(state: ^State) {
	state.videoUI.layout.mode = .Grid
	state.videoUI.layout.focused = {}
}

State_videoIsFocused :: proc(state: ^State, key: VideoStreamKey) -> bool {
	layout := &state.videoUI.layout
	return layout.mode == .Focus && layout.focused == key
}

// A click on a tile: focus it, or back to the grid when it is the focused one (design 9.1).
State_videoTileClicked :: proc(state: ^State, key: VideoStreamKey) {
	if State_videoIsFocused(state, key) {
		State_videoUnfocus(state)
	} else {
		State_videoFocus(state, key)
	}
}

// Watch on a screen's tile (or Show video on a camera with video_receive_cameras off): the
// stream at Full, and focused (design 9.1: watching a screen share focuses it).
State_videoWatchTile :: proc(state: ^State, key: VideoStreamKey) -> bool {
	if !State_videoWatch(state, key, .Full) {
		return false
	}
	if key.kind == .Screen {
		State_videoFocus(state, key)
	}
	return true
}

// Stop watching from a tile's menu: Off at once, and back to the grid if it was focused.
State_videoStopWatchingTile :: proc(state: ^State, key: VideoStreamKey) -> bool {
	if State_videoIsFocused(state, key) {
		State_videoUnfocus(state)
	}
	return State_videoStopWatching(state, key)
}

// ── Voice bar toggles ─────────────────────────────────────────────

// Whether the Screen button asks which monitor first: the client captures a monitor it names (X11,
// and Windows' DXGI, both by SDL's display order). The Wayland portal shows the desktop's own
// picker instead.
videoScreenBackendListsMonitors :: proc(backend: VideoScreenBackend) -> bool {
	switch backend {
	case .X11, .DXGI:
		return true
	case .Portal, .None:
	}
	return false
}

State_videoToggleCamera :: proc(state: ^State) {
	if state.video.local[.Camera].status != .Off {
		State_videoStop(state, .Camera)
		return
	}
	// The settings preview holds the camera only while Settings is open; never two opens.
	State_videoPreviewStop(state)
	_ = State_videoStartCamera(state)
}

// The Screen button: stop when sharing; otherwise the monitor picker where the client lists
// monitors, or straight to the source (the portal's picker, or the harness's spec).
State_videoToggleScreen :: proc(state: ^State) {
	if state.video.local[.Screen].status != .Off {
		State_videoStop(state, .Screen)
		return
	}
	ok, reason := State_videoCanStart(state, .Screen)
	if !ok {
		State_videoSetError(state, reason)
		return
	}
	if len(state.video.local[.Screen].spec) == 0 &&
	   videoScreenBackendListsMonitors(videoScreenDefaultBackend()) {
		State_videoOpenMonitorPicker(state)
		return
	}
	State_videoClearScreenDisplay(state)
	if State_videoStartScreen(state) {
		State_soundComeAlong(state)
	}
}

// How often the open picker reads the monitors again on X11, where no event tells of every change.
VIDEO_PICKER_REFRESH_MS :: 1000
// A click this soon after the list changed was meant for the row that was there before.
VIDEO_PICKER_SETTLE_MS :: 500

// Reads the monitors again while the picker is open on X11; returns when to do it next, 0 for
// never. One read takes about a millisecond on a local display. read is another one in tests.
State_videoRefreshMonitorPicker :: proc(
	state: ^State,
	nowMS: u64,
	read := videoScreenMonitors,
) -> (
	dueMS: u64,
) {
	ui := &state.videoUI
	if !ui.pickerOpen || ui.monitorsDriver != "x11" {
		return 0
	}
	if ui.monitorsReadMS == 0 {
		// Just opened, with a new list.
		ui.monitorsReadMS = nowMS
	} else if nowMS >= ui.monitorsReadMS + VIDEO_PICKER_REFRESH_MS {
		ui.monitorsReadMS = nowMS
		if monitors, _, ok := read(context.allocator); ok && len(monitors) > 0 {
			State_videoSetPickerMonitors(state, monitors, nowMS)
		} else {
			delete(monitors)
		}
	}
	return ui.monitorsReadMS + VIDEO_PICKER_REFRESH_MS
}

// Shows monitors (owned from here) in the picker.
State_videoSetPickerMonitors :: proc(
	state: ^State,
	monitors: [dynamic]VideoScreenMonitor,
	nowMS: u64,
) {
	ui := &state.videoUI
	if !slice.equal(ui.monitors[:], monitors[:]) {
		ui.monitorsChangedMS = nowMS
	}
	delete(ui.monitors)
	ui.monitors = monitors
}

// Whether a click on a row is meant for the monitor that is there now.
State_videoPickerSettled :: proc(state: ^State, nowMS: u64) -> bool {
	changed := state.videoUI.monitorsChangedMS
	return changed == 0 || nowMS >= changed + VIDEO_PICKER_SETTLE_MS
}

// Lists the monitors (it asks SDL: main thread) for the picker.
State_videoOpenMonitorPicker :: proc(state: ^State) {
	ui := &state.videoUI
	delete(ui.monitors)
	monitors, driver, ok := videoScreenMonitors()
	ui.monitors = monitors
	ui.monitorsDriver = driver
	if !ok || len(monitors) == 0 {
		delete(ui.monitors)
		ui.monitors = nil
		State_videoSetError(state, "No monitor to share was found")
		return
	}
	ui.pickerOpen = true
	ui.sound.pickerShares, _ = Config_shareSound(state.config)
	ui.monitorsReadMS = 0
	ui.monitorsChangedMS = 0
}

State_videoCloseMonitorPicker :: proc(state: ^State) {
	state.videoUI.pickerOpen = false
	delete(state.videoUI.monitors)
	state.videoUI.monitors = nil
}

// The picker's choice: share the monitor in row index of the open picker, with the sound as its box
// says.
State_videoShareMonitor :: proc(state: ^State, index: int) -> bool {
	output := state.videoUI.monitors[index].output
	State_videoCloseMonitorPicker(state)
	State_videoSetScreenDisplay(state, index, output)
	if !State_videoStartScreen(state) {
		return false
	}
	State_soundPicked(state)
	return true
}

// ── Wanted quality and pacing ─────────────────────────────────────

@(private = "file")
State_videoTrack :: proc(state: ^State, key: VideoStreamKey, nowMS: u64) -> ^VideoStreamTrack {
	for &track in state.videoUI.tracks {
		if track.key == key {
			return &track
		}
	}
	append(&state.videoUI.tracks, VideoStreamTrack{key = key, sinceMS = nowMS})
	return &state.videoUI.tracks[len(state.videoUI.tracks) - 1]
}

// How long nobody has to see the window before its video pauses: whoever switches windows back and
// forth does not make the senders begin anew each time.
VIDEO_UNSEEN_PAUSE_MS :: 2000

// Whether anybody can see a window with these flags. Of the drivers of SDL 3.4, X11 says covered
// only of a minimized window, Wayland only of one that the desktop says is suspended, and Windows
// never: a window that is seen is not called covered, but a covered one may go unnoticed.
windowIsSeen :: proc(flags: SDL.WindowFlags) -> bool {
	return flags & {.HIDDEN, .MINIMIZED, .OCCLUDED} == {}
}

// viewApp calls it at the start of every frame: tells the video state what the main pane shows, so
// that video pauses while the user looks away (V11) or nobody sees the window (#413), and which
// stream the picture-in-picture shows meanwhile (#225). dueMS says when to draw again, 0 for not
// until something changes.
State_videoUpdateViewing :: proc(state: ^State, windowSeen: bool, nowMS: u64) -> (dueMS: u64) {
	ui := &state.videoUI
	since := ui.unseenSinceMS.? or_else nowMS
	ui.unseenSinceMS = nil
	unseen := false
	if !windowSeen {
		ui.unseenSinceMS = since
		unseen = nowMS >= since + VIDEO_UNSEEN_PAUSE_MS
		dueMS = unseen ? 0 : since + VIDEO_UNSEEN_PAUSE_MS
	}
	if soundDue := State_soundUpdateNotice(state, windowSeen, nowMS); soundDue != 0 {
		dueMS = dueMS == 0 ? soundDue : min(dueMS, soundDue)
	}
	if unseen != ui.unseen {
		// The delay was for this already, and the return has none.
		for &sub in state.video.subscriptions {
			sub.immediate = true
		}
	}
	ui.unseen = unseen
	pip := State_videoPipUpdate(state, nowMS)
	if unseen {
		State_videoSetViewing(state, -1, 0)
		return
	}
	serverID, roomID := State_videoShownRoom(state)
	State_videoSetViewing(state, serverID, roomID, pip)
	return
}

// Turns what every surface drew into each subscription's wanted quality (design 9.2):
// State_videoSetWanted for each change (it debounces). Call it after every frame and loop pass;
// returns how long until a stream that left the screen pauses (ms), or -1.
State_videoUpdateWanted :: proc(state: ^State, nowMS: u64) -> i64 {
	ui := &state.videoUI
	ui.drawnVisible = false
	ui.drawnMaxFps = 0
	for cache in ui.caches {
		visible, fps := VideoTextureCache_visible(cache)
		ui.drawnVisible ||= visible && !ui.unseen
		ui.drawnMaxFps = max(ui.drawnMaxFps, fps)
	}
	// Forget the tracks of streams that left.
	for index := len(ui.tracks) - 1; index >= 0; index -= 1 {
		if State_videoSubscription(state, ui.tracks[index].key) == nil {
			unordered_remove(&ui.tracks, index)
		}
	}
	receiveCameras := Config_videoReceiveCameras(state.config)
	deadline := i64(-1)
	for index in 0 ..< len(state.video.subscriptions) {
		sub := state.video.subscriptions[index]
		key := VideoSubscription_key(&sub)
		track := State_videoTrack(state, key, nowMS)
		width := f32(0)
		lastDrawnMS := u64(0)
		everDrawn := false
		for cache in ui.caches {
			drawnWidth, drawnAt, ok := VideoTextureCache_drawn(cache, key)
			if ok {
				width = max(width, drawnWidth)
				lastDrawnMS = max(lastDrawnMS, drawnAt)
				everDrawn = true
			}
		}
		since := everDrawn ? lastDrawnMS : track.sinceMS
		sinceDrawn := nowMS > since ? i64(nowMS - since) : 0
		quality, change := videoWantedQuality(
			sub.kind,
			sub.watched,
			receiveCameras,
			width,
			sinceDrawn,
		)
		if change {
			State_videoSetWanted(state, key, quality)
			continue
		}
		due := VIDEO_UNDRAWN_PAUSE_MS - sinceDrawn
		deadline = deadline < 0 ? due : min(deadline, due)
	}
	return deadline
}

// The shortest time between two video redraws: the fastest visible stream's frame interval,
// never below one 60 Hz display frame (design 9.3).
videoRedrawIntervalMS :: proc(maxFps: int) -> u64 {
	fps := maxFps > 0 ? maxFps : VIDEO_REDRAW_DEFAULT_FPS
	fps = clamp(fps, 1, VIDEO_REDRAW_MAX_FPS)
	return u64(1000 / fps)
}

// A frame store wake arrived (app.odin): whether to redraw now, and otherwise how long until it
// may (ms, -1: never, the video is hidden). Hidden video never causes a redraw.
videoRedrawDecision :: proc(
	pending, visible: bool,
	maxFps: int,
	lastFrameMS, nowMS: u64,
) -> (
	redraw: bool,
	waitMS: i64,
) {
	if !pending || !visible {
		return false, -1
	}
	interval := videoRedrawIntervalMS(maxFps)
	if nowMS >= lastFrameMS + interval {
		return true, 0
	}
	return false, i64(lastFrameMS + interval - nowMS)
}

// ── Settings → Video ──────────────────────────────────────────────

// viewApp calls it every frame: the section's camera list and preview live only while it is
// shown.
State_setVideoSettingsVisible :: proc(state: ^State, visible: bool) {
	ui := &state.videoUI
	if !visible {
		if ui.settingsVisible {
			State_videoPreviewStop(state)
			ui.previewWanted = false
		}
		ui.settingsVisible = false
		return
	}
	ui.settingsVisible = true
	if !ui.cameraListed || ui.cameraListVersion != videoCameraDeviceListVersion() {
		State_videoListCameras(state)
	}
	if ui.previewRunning && VideoPreview_hasEnded(&ui.preview) {
		reason := VideoPreview_error(&ui.preview)
		State_videoPreviewStop(state)
		delete(ui.previewError)
		ui.previewError = strings.clone(reason)
		ui.previewWanted = false
	}
}

// Lists the cameras for the settings (starts SDL's camera subsystem; main thread).
State_videoListCameras :: proc(state: ^State) {
	ui := &state.videoUI
	videoCameraDevicesDestroy(ui.cameraDevices)
	ui.cameraDevices = nil
	delete(ui.cameraNote)
	ui.cameraNote = ""
	ui.cameraListed = true
	ui.cameraListVersion = videoCameraDeviceListVersion()
	if started, errorText := videoCameraInit(); !started {
		ui.cameraNote = strings.clone(errorText)
		return
	}
	devices, ok, errorText := videoCameraListDevices()
	if !ok {
		ui.cameraNote = strings.clone(errorText)
		return
	}
	ui.cameraDevices = devices
	if len(devices) == 0 {
		ui.cameraNote = strings.clone(VIDEO_CAMERA_NONE_MESSAGE)
	}
}

// Whether the preview shows the running camera stream's self view instead of its own source.
State_videoPreviewUsesSelfView :: proc(state: ^State) -> (key: VideoStreamKey, ok: bool) {
	session := state.video.session
	if session == nil || state.video.local[.Camera].status == .Off {
		return {}, false
	}
	return VideoStreamKey{session.serverID, session.roomID, session.selfUserID, .Camera}, true
}

// Starts the preview: the harness's camera spec when set (pattern sources in tests), else the
// camera settings. Returns false with previewError set when it cannot.
State_videoPreviewStart :: proc(state: ^State) -> bool {
	ui := &state.videoUI
	ui.previewWanted = true
	delete(ui.previewError)
	ui.previewError = ""
	if ui.previewRunning {
		return true
	}
	if _, selfView := State_videoPreviewUsesSelfView(state); selfView {
		return true
	}
	spec: VideoSourceSpec
	if text := state.video.local[.Camera].spec; len(text) > 0 {
		parsed, ok := videoParseSourceSpec(text)
		if !ok {
			ui.previewError = strings.clone("Invalid video source")
			ui.previewWanted = false
			return false
		}
		spec = parsed
	} else {
		spec = videoCameraSettingsSourceSpec(Config_videoCameraSettings(state.config))
	}
	if spec.kind == .Camera {
		if started, errorText := videoCameraInit(); !started {
			ui.previewError = strings.clone(errorText)
			ui.previewWanted = false
			return false
		}
	}
	source, opened, errorText := videoOpenSource(spec, paced = true)
	if !opened {
		ui.previewError = strings.clone(len(errorText) > 0 ? errorText : "The camera did not open")
		ui.previewWanted = false
		return false
	}
	if !VideoPreview_start(&ui.preview, State_videoStore(state), source) {
		ui.previewError = strings.clone("The preview did not start")
		ui.previewWanted = false
		return false
	}
	ui.previewRunning = true
	return true
}

State_videoPreviewStop :: proc(state: ^State) {
	ui := &state.videoUI
	ui.previewWanted = false
	if ui.previewRunning {
		VideoPreview_stop(&ui.preview)
		ui.previewRunning = false
	}
}

// A camera setting changed: a running preview reopens with it.
State_videoCameraSettingsChanged :: proc(state: ^State, settings: VideoCameraSettings) {
	Config_setVideoCameraSettings(&state.config, settings)
	State_saveConfig(state)
	if state.videoUI.previewRunning {
		State_videoPreviewStop(state)
		_ = State_videoPreviewStart(state)
	}
}

State_videoScreenSettingsChanged :: proc(state: ^State, settings: VideoScreenSettings) {
	Config_setVideoScreenSettings(&state.config, settings)
	State_saveConfig(state)
}

State_videoSetReceiveCameras :: proc(state: ^State, on: bool) {
	Config_setVideoReceiveCameras(&state.config, on)
	State_saveConfig(state)
}

State_videoSetPip :: proc(state: ^State, on: bool) {
	Config_setVideoPip(&state.config, on)
	State_saveConfig(state)
}

// ── Admin → Video ─────────────────────────────────────────────────

VIDEO_ADMIN_FIELD_LABELS := [VideoAdminField]string {
	.MaxStreamsPerRoom   = "Streams per room",
	.MaxStreamsPerServer = "Streams on the server",
	.MaxTotalKbps        = "Total video (kbit/s, 0: no limit)",
	.CameraKbps          = "Camera bitrate (kbit/s)",
	.CameraWidth         = "Camera width",
	.CameraHeight        = "Camera height",
	.CameraFps           = "Camera frames per second",
	.ScreenKbps          = "Screen bitrate (kbit/s)",
	.ScreenWidth         = "Screen width",
	.ScreenHeight        = "Screen height",
	.ScreenFps           = "Screen frames per second",
	.SoundKbps           = "Sound bitrate (kbit/s)",
}

// The bounds design 4.1's CHECK constraints hold, inclusive.
videoAdminFieldBounds :: proc(field: VideoAdminField) -> (low, high: int) {
	switch field {
	case .MaxStreamsPerRoom, .MaxStreamsPerServer:
		return 0, common.VIDEO_SETTINGS_STREAMS_MAX
	case .MaxTotalKbps:
		return 0, common.VIDEO_SETTINGS_TOTAL_KBPS_MAX
	case .CameraKbps, .ScreenKbps:
		return common.VIDEO_SETTINGS_STREAM_KBPS_MIN, common.VIDEO_SETTINGS_STREAM_KBPS_MAX
	case .CameraWidth, .ScreenWidth:
		return common.VIDEO_SETTINGS_WIDTH_MIN, common.VIDEO_SETTINGS_WIDTH_MAX
	case .CameraHeight, .ScreenHeight:
		return common.VIDEO_SETTINGS_HEIGHT_MIN, common.VIDEO_SETTINGS_HEIGHT_MAX
	case .CameraFps, .ScreenFps:
		return common.VIDEO_SETTINGS_FPS_MIN, common.VIDEO_SETTINGS_FPS_MAX
	case .SoundKbps:
		return common.VIDEO_SETTINGS_SOUND_KBPS_MIN, common.VIDEO_SETTINGS_SOUND_KBPS_MAX
	}
	return 0, 0
}

// A field's value in settings.
videoAdminFieldValue :: proc(settings: common.VideoSettings, field: VideoAdminField) -> int {
	switch field {
	case .MaxStreamsPerRoom:
		return settings.maxStreamsPerRoom
	case .MaxStreamsPerServer:
		return settings.maxStreamsPerServer
	case .MaxTotalKbps:
		return settings.maxTotalKbps
	case .CameraKbps:
		return settings.camera.maxKbps
	case .CameraWidth:
		return settings.camera.maxWidth
	case .CameraHeight:
		return settings.camera.maxHeight
	case .CameraFps:
		return settings.camera.maxFps
	case .ScreenKbps:
		return settings.screen.maxKbps
	case .ScreenWidth:
		return settings.screen.maxWidth
	case .ScreenHeight:
		return settings.screen.maxHeight
	case .ScreenFps:
		return settings.screen.maxFps
	case .SoundKbps:
		return settings.screenSoundMaxKbps
	}
	return 0
}

@(private = "file")
videoAdminSetFieldValue :: proc(
	settings: ^common.VideoSettings,
	field: VideoAdminField,
	value: int,
) {
	switch field {
	case .MaxStreamsPerRoom:
		settings.maxStreamsPerRoom = value
	case .MaxStreamsPerServer:
		settings.maxStreamsPerServer = value
	case .MaxTotalKbps:
		settings.maxTotalKbps = value
	case .CameraKbps:
		settings.camera.maxKbps = value
	case .CameraWidth:
		settings.camera.maxWidth = value
	case .CameraHeight:
		settings.camera.maxHeight = value
	case .CameraFps:
		settings.camera.maxFps = value
	case .ScreenKbps:
		settings.screen.maxKbps = value
	case .ScreenWidth:
		settings.screen.maxWidth = value
	case .ScreenHeight:
		settings.screen.maxHeight = value
	case .ScreenFps:
		settings.screen.maxFps = value
	case .SoundKbps:
		settings.screenSoundMaxKbps = value
	}
}

// Fills the form from settings (the server's current ones).
VideoAdminForm_load :: proc(form: ^VideoAdminForm, serverID: int, settings: common.VideoSettings) {
	form.serverID = serverID
	form.loaded = true
	form.dirty = false
	form.hasSent = false
	form.base = settings
	form.cameraEnabled = settings.cameraEnabled
	form.screenEnabled = settings.screenEnabled
	form.screenSoundEnabled = settings.screenSoundEnabled
	for field in VideoAdminField {
		clear(&form.fields[field])
		append(&form.fields[field], fmt.tprintf("%d", videoAdminFieldValue(settings, field)))
	}
	delete(form.error)
	form.error = ""
}

// The form's settings, or the first field that is not a whole number within its bounds (the
// sentence in the temp allocator).
videoAdminParse :: proc(
	form: ^VideoAdminForm,
) -> (
	settings: common.VideoSettings,
	errorText: string,
) {
	settings = form.base
	settings.cameraEnabled = form.cameraEnabled
	settings.screenEnabled = form.screenEnabled
	settings.screenSoundEnabled = form.screenSoundEnabled
	for field in VideoAdminField {
		text := strings.trim_space(string(form.fields[field][:]))
		low, high := videoAdminFieldBounds(field)
		value, ok := strconv.parse_int(text, 10)
		if !ok || len(text) == 0 || value < low || value > high {
			return settings, fmt.tprintf(
				"%s must be a whole number from %d to %d.",
				VIDEO_ADMIN_FIELD_LABELS[field],
				low,
				high,
			)
		}
		videoAdminSetFieldValue(&settings, field, value)
	}
	if !common.videoSettingsAreValid(settings) {
		return settings, "Those video settings are outside the allowed ranges."
	}
	return settings, ""
}

// Keeps the form on serverID's settings: loaded once, reloaded when the server's settings
// changed while the form holds no edits, and when the server took what Save sent.
State_videoAdminSync :: proc(state: ^State, serverID: int) {
	form := &state.videoUI.admin
	current := State_videoSettings(state, serverID)
	switch {
	case !form.loaded || form.serverID != serverID:
		VideoAdminForm_load(form, serverID, current)
	case form.hasSent && current == form.sent:
		VideoAdminForm_load(form, serverID, current)
	case !form.dirty && current != form.base:
		VideoAdminForm_load(form, serverID, current)
	}
}

// Save: validates and sends ClientAdminSetVideoSettings. Returns "" when sent.
State_videoAdminSave :: proc(state: ^State) -> string {
	form := &state.videoUI.admin
	delete(form.error)
	form.error = ""
	settings, errorText := videoAdminParse(form)
	if len(errorText) == 0 {
		errorText = State_sendAdminSetVideoSettings(state, form.serverID, settings)
	}
	if len(errorText) > 0 {
		form.error = strings.clone(errorText)
		return form.error
	}
	// The answer is ServerVideoSettings; the form keeps the edits until it arrives.
	form.dirty = true
	form.sent = settings
	form.hasSent = true
	return ""
}

// Revert: back to the server's current settings.
State_videoAdminRevert :: proc(state: ^State) {
	form := &state.videoUI.admin
	VideoAdminForm_load(form, form.serverID, State_videoSettings(state, form.serverID))
}
