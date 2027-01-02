package client

// Video state and actions (#89 design 1, 3, 8.3, 9.2, V5, V9, V11, #207). The UI thread owns
// all of it. Video lives inside voice (V9): the video session (video_network.odin) exists while
// this client is joined to a room's voice, and only voice participants send or watch.
//
//   Local streams (camera, screen), per kind:
//     Off ──State_videoStart*──▶ (no voice yet: wanted, opens on the join)
//         ──source opened──▶ Starting (ClientVideoStart sent, the sender paused)
//         ──ServerVideoBitrate──▶ Live (target, caps, paused as the server says)
//     Starting/Live ──State_videoStop / ServerVideoStreamEnded / StartRejected / the source
//         ended──▶ Off (wanted cleared; the server's reason in lastError)
//     Starting/Live ──voice lost (a reconnect)──▶ wanted, reopened with a new streamSessionId
//         after the re-join (design 1); leaving voice clears the wants.
//   A screen share on the Wayland portal opens off the UI thread (Opening) because the desktop's
//   picker blocks; a cancelled picker is not an error.
//
//   Remote streams: ServerVideoStreams is the full list of the voice room's streams and the
//   source of truth; this client's subscriptions follow it. Cameras start at Low (V5, the
//   server's default; with video_receive_cameras off this client asks for Off), screens at Off
//   until State_videoWatch. State_videoSetWanted (the placement layer, V-E) is debounced
//   VIDEO_WANTED_DEBOUNCE_MS before it reaches the server; while State_videoSetViewing names
//   another room than the voice room, every Low or Full subscription is sent as Paused (V11),
//   but the one that the picture-in-picture shows there (#225, video_pip.odin).

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "vpx"

VIDEO_WANTED_DEBOUNCE_MS :: 500
VIDEO_TEMPORAL_LAYERS_SENT :: VIDEO_DEFAULT_TEMPORAL_LAYERS

VIDEO_NOT_IN_VOICE_MESSAGE :: "Join this room's voice to share video"
VIDEO_SCREEN_UNAVAILABLE_MESSAGE :: "Screen sharing is not available on this system"
VIDEO_SOURCE_ENDED_MESSAGE :: "The video source stopped"
VIDEO_EXHAUSTED_MESSAGE :: "The stream ran out of frame numbers"
// While frames are too large to send (#351, State_videoShowTooDetailed).
VIDEO_CAMERA_TOO_DETAILED_MESSAGE ::
	"Your camera's picture has too much detail to be sent at this size. " +
	"Choose a lower resolution in Settings → Video."
VIDEO_SCREEN_TOO_DETAILED_MESSAGE ::
	"Your screen has too much detail to be shared at this size. " +
	"Choose a lower resolution in Settings → Video."
VIDEO_CAMERA_OFF_MESSAGE :: "Camera video is turned off on this server"
VIDEO_SCREEN_OFF_MESSAGE :: "Screen sharing is turned off on this server"
VIDEO_NO_CAMERA_PERMISSION_MESSAGE :: "You may not share your camera in this room"
VIDEO_NO_SCREEN_PERMISSION_MESSAGE :: "You may not share your screen in this room"

VideoLocalStatus :: enum u8 {
	Off,
	Opening, // a thread opens the source: the screen portal's picker, or the capture of sound
	Starting, // ClientVideoStart sent; nothing goes out before ServerVideoBitrate
	Live,
}

// A screen source opened off the UI thread (the portal blocks while its picker is open).
VideoScreenOpener :: struct {
	thread:       ^thread.Thread,
	done:         bool,
	cancel:       bool,
	serverID:     int,
	restoreToken: string, // owned
	fps:          int,
	result:       VideoScreenOpenResult,
	source:       VideoSource,
	ok:           bool,
}

// One local stream kind.
VideoLocalStream :: struct {
	kind:         common.VideoStreamKind,
	// The user wants this kind shared; kept through a reconnect's re-join.
	wanted:       bool,
	status:       VideoLocalStatus,
	sender:       ^VideoStreamSender,
	// Instead of sender: the sound beside the own screen (sound_state.odin).
	sound:        ^SoundSender,
	opener:       ^VideoScreenOpener,
	// The last ServerVideoBitrate for it.
	hasBitrate:   bool,
	bitrate:      common.ServerVideoBitratePayload,
	// The last ServerVideoDrops for this run: what the server's relay dropped of what this client
	// sent, of this stream and before it knew the stream (protocol 44, #232).
	streamDrops:  [common.VideoDropReason]int,
	sessionDrops: [common.VideoDropReason]int,
	// The sender's tooDetailed when it was last looked at (State_videoShowTooDetailed).
	tooDetailed:  bool,
	// The harness's video-source spec (owned); empty uses the settings.
	spec:         string,
}

// What this client asks the server for of one remote stream.
VideoSubscription :: struct {
	serverID:        int,
	roomID:          int,
	userID:          int,
	kind:            common.VideoStreamKind,
	streamSessionID: common.VideoStreamSessionID,
	// The placement layer's or the user's choice, and when it last changed (monotonic ms).
	wanted:          common.VideoQuality,
	wantedAtMS:      i64,
	// Send without the debounce (Watch, Stop watching, a new stream).
	immediate:       bool,
	// What the server has: its default for a new stream, then what this client sent.
	sent:            common.VideoQuality,
	// Since when the server forwards the stream with that (monotonic ms); 0 while it does not.
	forwardedSinceMS: i64,
	// Screens: the user clicked Watch.
	watched:         bool,
}

// What decoded pictures of one remote stream are also used for (the harness's video-sink).
VideoStateSink :: struct {
	userID: int,
	kind:   common.VideoStreamKind,
	mode:   VideoSinkMode,
	path:   string, // owned
}

// The kinds that are pictures: what is encoded, decoded, drawn and has a button here. The sound of
// a shared screen is none of them (#226).
VIDEO_PICTURE_KINDS :: bit_set[common.VideoStreamKind]{.Camera, .Screen}

// One room's streams as the server last listed them: the pictures, and apart from them the sound of
// shared screens. Owned.
VideoRoomStreams :: struct {
	serverID: int,
	roomID:   int,
	streams:  [dynamic]common.VideoStreamInfo,
	sounds:   [dynamic]common.VideoStreamInfo,
}

VideoNoteKind :: enum u8 {
	// A local stream ended on this client's side (its source stopped, frame numbers ran out).
	LocalEnded,
}

VideoNote :: struct {
	kind:     VideoNoteKind,
	serverID: int,
	roomID:   int,
	stream:   common.VideoStreamKind,
	message:  string, // owned
}

ClientVideoState :: struct {
	// Non-nil while voice is joined: the video side of that voice session.
	session:       ^VideoSession,
	// Decoded pictures and self views, by VideoStreamKey; lives as long as State (V-E draws it).
	store:         ^VideoFrameStore,
	local:         [common.VideoStreamKind]VideoLocalStream,
	roomStreams:   [dynamic]VideoRoomStreams,
	subscriptions: [dynamic]VideoSubscription,
	// Others' shared sound (sound_state.odin).
	sound:         ClientSoundState,
	// V11: the room the main pane shows (State_videoSetViewing); unset means "the voice room".
	viewingSet:    bool,
	viewingServer: int,
	viewingRoom:   int,
	// #225: the one stream that is watched there all the same, or none ({}).
	viewingPip:    VideoStreamKey,
	// Owned. Why the last stream failed or ended, for the UI; empty after a start.
	lastError:     string,
	// Sinks by sender and kind, given to every video session's receiver.
	sinks:         [dynamic]VideoStateSink,
	// The harness records notes and prints them (headless_video.odin).
	recordNotes:   bool,
	notes:         [dynamic]VideoNote,
	// Tests: a fixed monotonic clock in ms (0: the real one).
	nowOverrideMS: i64,
	// The monitor the next screen share captures (the UI's picker, #208), else the primary.
	screenDisplaySet: bool,
	screenDisplay:    int,
	screenOutput:     uint,
}

VideoRoomStreams_deinit :: proc(entry: ^VideoRoomStreams) {
	delete(entry.streams)
	delete(entry.sounds)
	entry^ = {}
}

@(private = "file")
ClientVideoState_setError :: proc(video: ^ClientVideoState, message: string) {
	delete(video.lastError)
	video.lastError = strings.clone(message)
}

// Everything but the session and the senders, which State_videoStopSession stops first.
ClientVideoState_deinit :: proc(video: ^ClientVideoState) {
	for &local in video.local {
		delete(local.spec)
	}
	for &entry in video.roomStreams {
		VideoRoomStreams_deinit(&entry)
	}
	delete(video.roomStreams)
	delete(video.subscriptions)
	ClientSoundState_deinit(&video.sound)
	delete(video.lastError)
	for &note in video.notes {
		delete(note.message)
	}
	delete(video.notes)
	for &sink in video.sinks {
		delete(sink.path)
	}
	delete(video.sinks)
	if video.store != nil {
		VideoFrameStore_destroy(video.store)
		free(video.store)
	}
	video^ = {}
}

State_videoNowMS :: proc(state: ^State) -> i64 {
	if state.video.nowOverrideMS != 0 {
		return state.video.nowOverrideMS
	}
	return videoMonotonicMS()
}

// The frame store pictures go to; made on first use. V-E sets its wake before drawing.
State_videoStore :: proc(state: ^State) -> ^VideoFrameStore {
	if state.video.store == nil {
		state.video.store = new(VideoFrameStore)
		VideoFrameStore_init(state.video.store)
	}
	return state.video.store
}

// The server's video settings (ServerAuthSuccess.video, then ServerVideoSettings).
State_videoSettings :: proc(state: ^State, serverID: int) -> common.VideoSettings {
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		return state.serverConnections[index].videoSettings
	}
	return common.VIDEO_SETTINGS_DEFAULT
}

// The pictures the server last listed for a room (only while this client is in its voice).
// Borrowed until the next video event.
State_videoRoomStreams :: proc(state: ^State, serverID, roomID: int) -> []common.VideoStreamInfo {
	for &entry in state.video.roomStreams {
		if entry.serverID == serverID && entry.roomID == roomID {
			return entry.streams[:]
		}
	}
	return nil
}

@(private = "file")
State_videoRemoveRoomStreams :: proc(state: ^State, serverID, roomID: int) {
	for index := len(state.video.roomStreams) - 1; index >= 0; index -= 1 {
		entry := &state.video.roomStreams[index]
		if entry.serverID == serverID && (roomID == 0 || entry.roomID == roomID) {
			VideoRoomStreams_deinit(entry)
			ordered_remove(&state.video.roomStreams, index)
		}
	}
}

// What the receive thread last published about the stream key names (for the tile's state:
// waitingForKey shows "Waiting for key", waitingForKeyframe a placeholder). ok is false when the
// stream is not being received in the joined voice room.
State_videoReceiveStats :: proc(
	state: ^State,
	key: VideoStreamKey,
) -> (
	stats: VideoReceiveStreamStats,
	ok: bool,
) {
	session := state.video.session
	if session == nil || session.serverID != key.serverID || session.roomID != key.roomID {
		return {}, false
	}
	snapshot: [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStreamStats
	count, _, _ := VideoReceiver_snapshot(&session.receiver, snapshot[:])
	for entry in snapshot[:count] {
		if entry.userID == key.userID && entry.kind == key.kind {
			return entry, true
		}
	}
	return {}, false
}

// The note a tile of a remote stream shows instead of a picture, or "" (static strings).
VIDEO_WAITING_FOR_KEY_NOTE :: "Waiting for key"
VIDEO_WAITING_FOR_PICTURE_NOTE :: "Waiting for video"
State_videoStreamNote :: proc(state: ^State, key: VideoStreamKey) -> string {
	stats, ok := State_videoReceiveStats(state, key)
	switch {
	case !ok:
		return ""
	case stats.waitingForKey:
		return VIDEO_WAITING_FOR_KEY_NOTE
	case stats.waitingForKeyframe || stats.framesDecoded == 0:
		return VIDEO_WAITING_FOR_PICTURE_NOTE
	}
	return ""
}

// ── Gates ─────────────────────────────────────────────────────────

// Whether this client could start sharing kind now, and why not (a static or temp string):
// joined voice, the server's setting, the room's ShareCamera/ShareScreen bit, the video library,
// and a screen backend for screens. The UI greys the buttons with the reason.
State_videoCanStart :: proc(
	state: ^State,
	kind: common.VideoStreamKind,
) -> (
	ok: bool,
	reason: string,
) {
	if kind == .ScreenSound {
		problem := State_soundCanStart(state)
		return problem == .None, soundProblemText(problem)
	}
	voice := &state.voice
	if voice.status != .Joined || voice.roomID == 0 {
		return false, VIDEO_NOT_IN_VOICE_MESSAGE
	}
	settings := State_videoSettings(state, voice.serverID)
	if !common.videoSettingsKindEnabled(settings, kind) {
		return false, kind == .Screen ? VIDEO_SCREEN_OFF_MESSAGE : VIDEO_CAMERA_OFF_MESSAGE
	}
	permission := common.videoStreamKindPermission(kind)
	if !State_hasRoomPermission(state, voice.serverID, voice.roomID, permission) {
		if kind == .Screen {
			return false, VIDEO_NO_SCREEN_PERMISSION_MESSAGE
		}
		return false, VIDEO_NO_CAMERA_PERMISSION_MESSAGE
	}
	if !vpx.load() {
		return false, fmt.tprintf("Video unavailable: %s", vpx.loadError())
	}
	if kind == .Screen && len(state.video.local[kind].spec) == 0 {
		if _, specOK := State_videoDefaultScreenSpec(state); !specOK {
			return false, VIDEO_SCREEN_UNAVAILABLE_MESSAGE
		}
	}
	return true, ""
}

// The screen spec the settings ask for, from the desktop's backend.
@(private = "file")
State_videoDefaultScreenSpec :: proc(state: ^State) -> (spec: VideoSourceSpec, ok: bool) {
	return State_videoScreenSpec(state, videoScreenDefaultBackend())
}

// The screen spec the settings ask for with backend: the portal on Wayland, the monitor the picker
// chose (State_videoSetScreenDisplay; else the primary) through X11 or (Windows) DXGI.
State_videoScreenSpec :: proc(
	state: ^State,
	backend: VideoScreenBackend,
) -> (
	spec: VideoSourceSpec,
	ok: bool,
) {
	settings := Config_videoScreenSettings(state.config)
	display := state.video.screenDisplaySet ? state.video.screenDisplay : -1
	switch backend {
	case .Portal:
		return {kind = .ScreenPortal, fps = settings.fps, display = -1}, true
	case .X11:
		output := state.video.screenDisplaySet ? state.video.screenOutput : 0
		return {kind = .ScreenX11, fps = settings.fps, display = display, output = output}, true
	case .DXGI:
		return {kind = .ScreenDXGI, fps = settings.fps, display = display}, true
	case .None:
	}
	return {}, false
}

// The monitor the next screen share captures: an index into videoScreenMonitors, and its output
// there, which goes first (0 for none).
State_videoSetScreenDisplay :: proc(state: ^State, display: int, output: uint) {
	state.video.screenDisplaySet = display >= 0
	state.video.screenDisplay = display
	state.video.screenOutput = output
}

// The next screen share captures the primary monitor (or the portal's choice).
State_videoClearScreenDisplay :: proc(state: ^State) {
	state.video.screenDisplaySet = false
	state.video.screenDisplay = 0
	state.video.screenOutput = 0
}

// The source the next start of kind opens (the harness's and the UI script's video-source);
// empty uses the settings. false when spec does not parse.
State_videoSetSourceSpec :: proc(
	state: ^State,
	kind: common.VideoStreamKind,
	spec: string,
) -> bool {
	if len(spec) > 0 {
		if _, ok := videoParseSourceSpec(spec); !ok {
			return false
		}
	}
	local := &state.video.local[kind]
	delete(local.spec)
	local.spec = strings.clone(spec)
	return true
}

// Shows message as the video UI's last error (a refused start from the UI).
State_videoSetError :: proc(state: ^State, message: string) {
	ClientVideoState_setError(&state.video, message)
}

// ── Local streams ─────────────────────────────────────────────────

State_videoStartCamera :: proc(state: ^State) -> bool {
	return State_videoStartStream(state, .Camera)
}

State_videoStartScreen :: proc(state: ^State) -> bool {
	return State_videoStartStream(state, .Screen)
}

// Starts sharing kind in the joined voice room. Returns false with lastError set when it cannot
// (State_videoCanStart) or the source does not open.
State_videoStartStream :: proc(state: ^State, kind: common.VideoStreamKind) -> bool {
	ok, reason := State_videoCanStart(state, kind)
	if !ok {
		ClientVideoState_setError(&state.video, reason)
		return false
	}
	local := &state.video.local[kind]
	if local.status != .Off {
		return true
	}
	local.wanted = true
	ClientVideoState_setError(&state.video, "")
	if kind == .ScreenSound {
		return State_soundOpenLocal(state)
	}
	return State_videoOpenLocal(state, kind)
}

// Stops sharing kind: tells the server, stops the sender and forgets the want. The screen takes its
// sound along.
State_videoStop :: proc(state: ^State, kind: common.VideoStreamKind) {
	if kind == .Screen {
		State_videoStop(state, .ScreenSound)
	}
	local := &state.video.local[kind]
	local.wanted = false
	if local.status == .Starting || local.status == .Live {
		if session := state.video.session; session != nil {
			_ = VideoSession_sendControl(
				session,
				VideoControlRequest{kind = .Stop, roomID = session.roomID, streamKind = kind},
			)
		}
	}
	State_videoCloseLocal(state, kind)
}

// Closes kind's sender or opener without telling the server.
@(private = "file")
State_videoCloseLocal :: proc(state: ^State, kind: common.VideoStreamKind) {
	local := &state.video.local[kind]
	if opener := local.opener; opener != nil {
		sync.atomic_store(&opener.cancel, true)
		thread.join(opener.thread)
		thread.destroy(opener.thread)
		if opener.ok {
			VideoSource_close(&opener.source)
		}
		delete(opener.restoreToken)
		free(opener)
		local.opener = nil
	}
	if sender := local.sender; sender != nil {
		VideoStreamSender_close(sender)
		free(sender)
		local.sender = nil
	}
	if kind == .ScreenSound {
		State_soundCloseLocal(state)
	}
	local.status = .Off
	local.hasBitrate = false
	local.bitrate = {}
	local.streamDrops = {}
	local.sessionDrops = {}
	// The other kind may have the session's whole rate again.
	State_videoApplyTargets(state)
}

// Ends kind's stream from this side with a reason: the server is told, the want goes.
State_videoEndLocal :: proc(state: ^State, kind: common.VideoStreamKind, reason: string) {
	serverID, roomID := 0, 0
	if session := state.video.session; session != nil {
		serverID, roomID = session.serverID, session.roomID
	}
	State_videoStop(state, kind)
	ClientVideoState_setError(&state.video, reason)
	if state.video.recordNotes {
		append(
			&state.video.notes,
			VideoNote {
				kind = .LocalEnded,
				serverID = serverID,
				roomID = roomID,
				stream = kind,
				message = strings.clone(reason),
			},
		)
	}
}

@(private = "file")
videoScreenOpenerThread :: proc(data: rawptr) {
	opener := (^VideoScreenOpener)(data)
	opener.source, opener.ok = videoOpenScreenPortal(
		VideoScreenPortalOptions {
			restoreToken = opener.restoreToken,
			persist = true,
			fps = opener.fps,
			paced = true,
			cancel = &opener.cancel,
		},
		&opener.result,
	)
	sync.atomic_store(&opener.done, true)
}

// Opens kind's source (the harness's spec, or the settings) and starts the stream. The portal
// opens on a thread; State_videoTick finishes it.
@(private = "file")
State_videoOpenLocal :: proc(state: ^State, kind: common.VideoStreamKind) -> bool {
	local := &state.video.local[kind]
	if state.video.session == nil || local.status != .Off {
		// Opens when voice is joined (State_videoVoiceJoined).
		return true
	}
	spec: VideoSourceSpec
	if len(local.spec) > 0 {
		parsed, ok := videoParseSourceSpec(local.spec)
		if !ok {
			local.wanted = false
			ClientVideoState_setError(&state.video, "Invalid video source")
			return false
		}
		spec = parsed
	} else if kind == .Camera {
		spec = videoCameraSettingsSourceSpec(Config_videoCameraSettings(state.config))
	} else {
		parsed, ok := State_videoDefaultScreenSpec(state)
		if !ok {
			local.wanted = false
			ClientVideoState_setError(&state.video, VIDEO_SCREEN_UNAVAILABLE_MESSAGE)
			return false
		}
		spec = parsed
	}
	if spec.kind == .ScreenPortal {
		opener := new(VideoScreenOpener)
		opener.serverID = state.video.session.serverID
		opener.fps = spec.fps
		if server, ok := State_serverConfig(state, opener.serverID); ok {
			opener.restoreToken = strings.clone(Server_videoScreenRestoreToken(server^))
		}
		opener.thread = thread.create_and_start_with_data(opener, videoScreenOpenerThread, context)
		local.opener = opener
		local.status = .Opening
		return true
	}
	if spec.kind == .Camera {
		if started, errorText := videoCameraInit(); !started {
			local.wanted = false
			ClientVideoState_setError(&state.video, errorText)
			return false
		}
	}
	source, opened, errorText := videoOpenSource(spec, paced = true)
	if !opened {
		local.wanted = false
		ClientVideoState_setError(&state.video, errorText)
		return false
	}
	return State_videoBeginStream(state, kind, source)
}

// The user's own caps for kind (0: none); the server's caps come with ServerVideoBitrate. A
// source spec set with video-source (the harness, a UI script) replaces the screen settings
// these come from, so its size and rate are sent as given (dev/video-measure.sh shares a
// 30 fps screen whatever the profile's video_screen_fps says).
State_videoUserLimits :: proc(
	state: ^State,
	kind: common.VideoStreamKind,
) -> (
	maxWidth, maxHeight, maxFps: int,
) {
	if kind == .Screen && len(state.video.local[kind].spec) == 0 {
		settings := Config_videoScreenSettings(state.config)
		maxWidth, maxHeight = videoScreenResolutionLimits(settings.resolution)
		return maxWidth, maxHeight, settings.fps
	}
	return 0, 0, 0
}

// Starts a stream on an opened source (taken): the sender paused, ClientVideoStart sent.
@(private = "file")
State_videoBeginStream :: proc(
	state: ^State,
	kind: common.VideoStreamKind,
	source: VideoSource,
) -> bool {
	local := &state.video.local[kind]
	session := state.video.session
	if session == nil {
		source := source
		VideoSource_close(&source)
		return false
	}
	maxWidth, maxHeight, maxFps := State_videoUserLimits(state, kind)
	sender := new(VideoStreamSender)
	config := VideoSenderConfig {
		maxWidth     = maxWidth,
		maxHeight    = maxHeight,
		maxFps       = maxFps,
		// The sound beside a screen counts from the same moment.
		originNS     = kind == .Screen ? session.startNS : 0,
		previewStore = session.store,
		previewKey   = VideoStreamKey {
			serverID = session.serverID,
			roomID = session.roomID,
			userID = session.selfUserID,
			kind = kind,
		},
	}
	if !VideoStreamSender_open(sender, session, kind, source, config) {
		reason := VideoStreamSender_lastError(sender)
		if len(reason) == 0 {
			reason = "The video encoder did not open"
		}
		ClientVideoState_setError(&state.video, reason)
		VideoStreamSender_close(sender)
		free(sender)
		local.wanted = false
		return false
	}
	if !VideoStreamSender_start(sender) {
		ClientVideoState_setError(&state.video, "The video threads did not start")
		VideoStreamSender_close(sender)
		free(sender)
		local.wanted = false
		return false
	}
	local.sender = sender
	encoder := sender.sender.encoderConfig
	sent := VideoSession_sendControl(
		session,
		VideoControlRequest {
			kind = .Start,
			roomID = session.roomID,
			streamKind = kind,
			streamSessionID = sender.streamSessionID,
			width = int(encoder.width),
			height = int(encoder.height),
			fps = int(encoder.fps),
			temporalLayers = VIDEO_TEMPORAL_LAYERS_SENT,
		},
	)
	if !sent {
		State_videoCloseLocal(state, kind)
		ClientVideoState_setError(&state.video, NOT_CONNECTED_MESSAGE)
		return false
	}
	local.status = .Starting
	return true
}

// ── Server messages ───────────────────────────────────────────────

@(private = "file")
State_videoSessionIs :: proc(state: ^State, serverID, roomID: int) -> bool {
	session := state.video.session
	return session != nil && session.serverID == serverID && session.roomID == roomID
}

// Gives every local stream its target: the server's, fitted together under what the session may
// send (videoSessionFitTargets). Runs when a target or pause changes or a stream goes.
@(private = "file")
State_videoApplyTargets :: proc(state: ^State) {
	session := state.video.session
	if session == nil {
		return
	}
	targets: [common.VideoStreamKind]int
	for &local, kind in state.video.local {
		if local.sender != nil && local.hasBitrate && !local.bitrate.paused {
			targets[kind] = local.bitrate.targetKbps
		}
	}
	fitted := videoSessionFitTargets(
		targets,
		session.packetsPerSecond,
		session.bytesPerSecond,
		State_soundApplyTarget(state, session),
	)
	for &local, kind in state.video.local {
		if fitted[kind] > 0 {
			VideoStreamSender_setTarget(local.sender, fitted[kind])
		}
	}
}

// ServerVideoBitrate: the sender's target and caps (design 4.3). The first one lets the stream
// send.
State_videoBitrate :: proc(
	state: ^State,
	serverID: int,
	payload: common.ServerVideoBitratePayload,
) {
	if !State_videoSessionIs(state, serverID, payload.roomId) ||
	   !common.videoStreamKindIsKnown(payload.kind) {
		return
	}
	local := &state.video.local[payload.kind]
	sender := local.sender
	if sender == nil && local.sound == nil {
		return
	}
	local.hasBitrate = true
	local.bitrate = payload
	if sender == nil {
		State_videoApplyTargets(state)
		local.status = .Live
		return
	}
	userWidth, userHeight, userFps := State_videoUserLimits(state, payload.kind)
	videoMinCap :: proc(a, b: int) -> int {
		if a <= 0 {
			return max(b, 0)
		}
		if b <= 0 {
			return a
		}
		return min(a, b)
	}
	State_videoApplyTargets(state)
	VideoSender_setLimits(
		&sender.sender,
		videoMinCap(payload.maxWidth, userWidth),
		videoMinCap(payload.maxHeight, userHeight),
		videoMinCap(payload.maxFps, userFps),
	)
	VideoSender_setPaused(&sender.sender, payload.paused)
	local.status = .Live
}

// ServerVideoDrops: the relay's drop counts of this client's stream since it began. They are
// totals, so the last message is the whole truth; one about an earlier run is ignored.
State_videoDrops :: proc(state: ^State, serverID: int, payload: common.ServerVideoDropsPayload) {
	if !State_videoSessionIs(state, serverID, payload.roomId) ||
	   !common.videoStreamKindIsKnown(payload.kind) {
		return
	}
	local := &state.video.local[payload.kind]
	running := false
	if local.sender != nil {
		running = local.sender.streamSessionID == payload.streamSessionId
	} else if local.sound != nil {
		running = local.sound.streamSessionID == payload.streamSessionId
	}
	if !running {
		return
	}
	local.streamDrops = {}
	for entry in payload.streamDrops {
		local.streamDrops[entry.reason] = entry.count
	}
	local.sessionDrops = {}
	for entry in payload.sessionDrops {
		local.sessionDrops[entry.reason] = entry.count
	}
}

// ServerVideoKeyframeRequest: a viewer needs a keyframe of kind.
State_videoKeyframeRequested :: proc(
	state: ^State,
	serverID, roomID: int,
	kind: common.VideoStreamKind,
) {
	if !State_videoSessionIs(state, serverID, roomID) || !common.videoStreamKindIsKnown(kind) {
		return
	}
	if sender := state.video.local[kind].sender; sender != nil {
		VideoSender_requestKeyframe(&sender.sender)
	}
}

// Whether the server has listed the run of kind that this client shares now.
@(private = "file")
State_videoRunIsListed :: proc(state: ^State, kind: common.VideoStreamKind) -> bool {
	local := &state.video.local[kind]
	session := state.video.session
	id: common.VideoStreamSessionID
	streams: []common.VideoStreamInfo
	if local.sender != nil {
		id = local.sender.streamSessionID
		streams = State_videoRoomStreams(state, session.serverID, session.roomID)
	} else if local.sound != nil {
		id = local.sound.streamSessionID
		streams = State_soundRoomStreams(state, session.serverID, session.roomID)
	}
	for stream in streams {
		if stream.streamSessionId == id {
			return true
		}
	}
	return false
}

// ServerVideoStreamEnded. It does not say which run it means, and it may have crossed a stop and a
// new start of the user's. But the server lists each run that it takes, and ends none before: one
// that it has not listed goes on. Were it closed here, the server would keep it without a sender.
State_videoStreamEnded :: proc(
	state: ^State,
	serverID, roomID: int,
	kind: common.VideoStreamKind,
	reason: ^string,
) {
	if State_videoSessionIs(state, serverID, roomID) &&
	   common.videoStreamKindIsKnown(kind) &&
	   state.video.local[kind].status != .Off &&
	   !State_videoRunIsListed(state, kind) {
		return
	}
	State_videoStreamOver(state, serverID, roomID, kind, reason)
}

// ServerVideoStartRejected and ServerVideoStreamEnded: kind's stream is over, with the server's
// reason (taken from reason^ when it applies).
State_videoStreamOver :: proc(
	state: ^State,
	serverID, roomID: int,
	kind: common.VideoStreamKind,
	reason: ^string,
) {
	if !State_videoSessionIs(state, serverID, roomID) || !common.videoStreamKindIsKnown(kind) {
		return
	}
	local := &state.video.local[kind]
	if local.status == .Off && !local.wanted {
		return
	}
	local.wanted = false
	State_videoCloseLocal(state, kind)
	if kind == .Screen {
		// The server has ended its sound with it, and said so before.
		state.video.local[.ScreenSound].wanted = false
		State_videoCloseLocal(state, .ScreenSound)
	}
	delete(state.video.lastError)
	state.video.lastError = reason^
	reason^ = ""
}

// ServerVideoSettings: the server's video settings changed.
State_videoSettingsChanged :: proc(state: ^State, serverID: int, settings: common.VideoSettings) {
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		state.serverConnections[index].videoSettings = settings
	}
}

// ServerVideoStreams: takes streams^ (cleared) as roomID's full list. The video session's
// receiver and this client's subscriptions follow it.
//
// The sound of shared screens (#226) goes into a list of its own here, so nothing that is about
// pictures sees such a stream: no tile, no picture in the corner, no quality to choose.
State_videoReceiveStreams :: proc(
	state: ^State,
	serverID, roomID: int,
	streams: ^[dynamic]common.VideoStreamInfo,
) {
	State_videoRemoveRoomStreams(state, serverID, roomID)
	if !State_videoSessionIs(state, serverID, roomID) {
		// Sent only to voice participants; a late list after leaving is stale.
		delete(streams^)
		streams^ = nil
		return
	}
	sounds: [dynamic]common.VideoStreamInfo
	for index := 0; index < len(streams); {
		if streams[index].kind == .ScreenSound {
			append(&sounds, streams[index])
			ordered_remove(streams, index)
		} else {
			index += 1
		}
	}
	append(
		&state.video.roomStreams,
		VideoRoomStreams {
			serverID = serverID,
			roomID = roomID,
			streams = streams^,
			sounds = sounds,
		},
	)
	streams^ = nil
	State_videoSyncStreams(state)
}

// Brings the receiver's stream list and the subscriptions in line with the session room's list.
@(private = "file")
State_videoSyncStreams :: proc(state: ^State) {
	session := state.video.session
	if session == nil {
		clear(&state.video.subscriptions)
		return
	}
	streams := State_videoRoomStreams(state, session.serverID, session.roomID)
	configs: [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStreamConfig
	count := 0
	for stream in streams {
		if stream.userId == session.selfUserID || count == VIDEO_RECEIVE_STREAMS_MAX {
			continue
		}
		configs[count] = VideoReceiveStreamConfig {
			userID          = stream.userId,
			kind            = stream.kind,
			streamSessionID = stream.streamSessionId,
			codec           = stream.codec,
			temporalLayers  = stream.temporalLayers,
		}
		count += 1
	}

	// Subscriptions: drop the gone, start over for a new run, add the new.
	nowMS := State_videoNowMS(state)
	for index := len(state.video.subscriptions) - 1; index >= 0; index -= 1 {
		sub := &state.video.subscriptions[index]
		found := false
		for config in configs[:count] {
			if sub.serverID == session.serverID &&
			   sub.roomID == session.roomID &&
			   sub.userID == config.userID &&
			   sub.kind == config.kind {
				found = true
				if sub.streamSessionID != config.streamSessionID {
					// A new run: the server starts it at its default again.
					sub.streamSessionID = config.streamSessionID
					sub.forwardedSinceMS = 0
					VideoSubscription_setSent(sub, State_videoServerDefault(config.kind), nowMS)
					sub.immediate = true
				}
			}
		}
		if !found {
			ordered_remove(&state.video.subscriptions, index)
		}
	}
	for &config in configs[:count] {
		key := VideoStreamKey{session.serverID, session.roomID, config.userID, config.kind}
		if sub := State_videoSubscription(state, key); sub != nil {
			config.forwardedSinceMS = sub.forwardedSinceMS
			continue
		}
		wanted := common.VideoQuality.Off
		if config.kind == .Camera && Config_videoReceiveCameras(state.config) {
			wanted = .Low
		}
		sub := VideoSubscription {
			serverID        = session.serverID,
			roomID          = session.roomID,
			userID          = config.userID,
			kind            = config.kind,
			streamSessionID = config.streamSessionID,
			wanted          = wanted,
			wantedAtMS      = nowMS,
			immediate       = true,
		}
		VideoSubscription_setSent(&sub, State_videoServerDefault(config.kind), nowMS)
		config.forwardedSinceMS = sub.forwardedSinceMS
		append(&state.video.subscriptions, sub)
	}
	// Before anything is asked for: the receiver drops fragments of streams it does not know.
	VideoReceiver_setStreams(&session.receiver, configs[:count])
	State_videoFlushSubscriptions(state)
}

// Notes what the server has for sub since nowMS.
@(private = "file")
VideoSubscription_setSent :: proc(
	sub: ^VideoSubscription,
	quality: common.VideoQuality,
	nowMS: i64,
) {
	sub.sent = quality
	if !common.videoQualityForwards(quality) {
		sub.forwardedSinceMS = 0
	} else if sub.forwardedSinceMS == 0 {
		sub.forwardedSinceMS = max(nowMS, 1)
	}
}

// What the server starts a new viewer at (design 3, V5).
State_videoServerDefault :: proc(kind: common.VideoStreamKind) -> common.VideoQuality {
	return kind == .Camera ? .Low : .Off
}

@(private = "file")
State_videoFindSubscription :: proc(
	state: ^State,
	serverID, roomID, userID: int,
	kind: common.VideoStreamKind,
) -> ^VideoSubscription {
	for &sub in state.video.subscriptions {
		if sub.serverID == serverID &&
		   sub.roomID == roomID &&
		   sub.userID == userID &&
		   sub.kind == kind {
			return &sub
		}
	}
	return nil
}

// The quality a subscription is sent as: Paused while the main pane shows another room (V11) and
// the picture-in-picture does not show the stream (#225).
State_videoEffectiveQuality :: proc(state: ^State, sub: ^VideoSubscription) -> common.VideoQuality {
	quality := sub.wanted
	if common.videoQualityForwards(quality) &&
	   state.video.viewingSet &&
	   (state.video.viewingServer != sub.serverID || state.video.viewingRoom != sub.roomID) &&
	   state.video.viewingPip != VideoSubscription_key(sub) {
		return .Paused
	}
	return quality
}

// Sends every subscription whose effective quality differs from what the server has, once its
// debounce passed (or at once when immediate).
@(private = "file")
State_videoFlushSubscriptions :: proc(state: ^State) {
	session := state.video.session
	if session == nil {
		return
	}
	// What is watched brings its sound.
	State_soundSync(state)
	nowMS := State_videoNowMS(state)
	for &sub in state.video.subscriptions {
		quality := State_videoEffectiveQuality(state, &sub)
		if quality == sub.sent {
			sub.immediate = false
			continue
		}
		if !sub.immediate && nowMS - sub.wantedAtMS < VIDEO_WANTED_DEBOUNCE_MS {
			continue
		}
		asked := sub
		VideoSubscription_setSent(&asked, quality, nowMS)
		// The receiver knows of a beginning before the server does, whose first keyframe may be
		// here at once, and of an end only when it was asked for: until then the stream goes on.
		begins := sub.forwardedSinceMS == 0
		if begins {
			State_videoTellReceiver(session, &asked)
		}
		sent := VideoSession_sendControl(
			session,
			VideoControlRequest {
				kind = .Subscribe,
				roomID = sub.roomID,
				userID = sub.userID,
				streamKind = sub.kind,
				quality = quality,
			},
		)
		if sent {
			sub = asked
			sub.immediate = false
		}
		if sent != begins {
			// An end that was asked for, or a beginning that was not after all.
			State_videoTellReceiver(session, &sub)
		}
	}
}

// Tells session's receiver since when the server forwards sub's stream.
@(private = "file")
State_videoTellReceiver :: proc(session: ^VideoSession, sub: ^VideoSubscription) {
	VideoReceiver_setForwarded(&session.receiver, sub.userID, sub.kind, sub.forwardedSinceMS)
}

VideoSubscription_key :: proc(sub: ^VideoSubscription) -> VideoStreamKey {
	return {sub.serverID, sub.roomID, sub.userID, sub.kind}
}

// The key's subscription, or nil when the server lists no such stream in the voice room.
State_videoSubscription :: proc(state: ^State, key: VideoStreamKey) -> ^VideoSubscription {
	return State_videoFindSubscription(state, key.serverID, key.roomID, key.userID, key.kind)
}

// The placement layer's wish for one stream (V-E: from the sizes it drew), debounced.
State_videoSetWanted :: proc(state: ^State, key: VideoStreamKey, quality: common.VideoQuality) {
	sub := State_videoSubscription(state, key)
	if sub == nil || sub.wanted == quality {
		return
	}
	sub.wanted = quality
	sub.wantedAtMS = State_videoNowMS(state)
	State_videoFlushSubscriptions(state)
}

// Watch (design 9.1): the stream at Full, sent at once.
State_videoWatch :: proc(
	state: ^State,
	key: VideoStreamKey,
	quality := common.VideoQuality.Full,
) -> bool {
	sub := State_videoSubscription(state, key)
	if sub == nil {
		return false
	}
	sub.watched = true
	sub.wanted = quality
	sub.wantedAtMS = State_videoNowMS(state)
	sub.immediate = true
	State_videoFlushSubscriptions(state)
	return true
}

// Stop watching: Off, sent at once.
State_videoStopWatching :: proc(state: ^State, key: VideoStreamKey) -> bool {
	sub := State_videoSubscription(state, key)
	if sub == nil {
		return false
	}
	sub.watched = false
	sub.wanted = .Off
	sub.wantedAtMS = State_videoNowMS(state)
	sub.immediate = true
	State_videoFlushSubscriptions(state)
	return true
}

// V11: the room the main pane shows (roomID 0: none, such as a DM, or a window nobody sees). While
// it is not the voice room, subscriptions go out as Paused; voice keeps playing. pip is the stream
// of the voice room that is shown all the same (#225), or {}. What changes for a stream waits for
// the debounce.
State_videoSetViewing :: proc(state: ^State, serverID, roomID: int, pip := VideoStreamKey{}) {
	video := &state.video
	sameRoom := video.viewingSet && video.viewingServer == serverID && video.viewingRoom == roomID
	before := video.viewingPip
	if sameRoom && before == pip {
		return
	}
	video.viewingSet = true
	video.viewingServer = serverID
	video.viewingRoom = roomID
	video.viewingPip = pip
	nowMS := State_videoNowMS(state)
	for &sub in video.subscriptions {
		key := VideoSubscription_key(&sub)
		if !sameRoom || key == before || key == pip {
			sub.wantedAtMS = nowMS
		}
	}
	State_videoFlushSubscriptions(state)
}

// Sets what userID's stream of kind does with its pictures besides the frame store (any time;
// kept for later sessions). path is copied. false when the path is too long.
State_videoSetSink :: proc(
	state: ^State,
	userID: int,
	kind: common.VideoStreamKind,
	mode: VideoSinkMode,
	path: string,
) -> bool {
	if len(path) > VIDEO_SINK_PATH_MAX {
		return false
	}
	entry: ^VideoStateSink
	for &sink in state.video.sinks {
		if sink.userID == userID && sink.kind == kind {
			entry = &sink
		}
	}
	if entry == nil {
		append(&state.video.sinks, VideoStateSink{userID = userID, kind = kind})
		entry = &state.video.sinks[len(state.video.sinks) - 1]
	}
	delete(entry.path)
	entry.mode = mode
	entry.path = strings.clone(path)
	if session := state.video.session; session != nil {
		return VideoReceiver_setSink(&session.receiver, userID, kind, mode, path)
	}
	return true
}

// ── Voice session hooks (voice_state.odin) ────────────────────────

// Voice was joined and its engine bound (not a restart): the video session starts, bound to the
// same transport session, and the wanted local streams open with new streamSessionIds.
State_videoVoiceJoined :: proc(
	state: ^State,
	transport: ^ClientServerTransport,
	sessionGeneration: u64,
	encryption: VoiceEngineEncryption,
) {
	State_videoStopSession(state)
	serverID := state.voice.serverID
	roomID := state.voice.roomID
	session := new(VideoSession)
	session.worker = state.networkWorker
	session.transport = transport
	session.serverID = serverID
	session.roomID = roomID
	session.selfUserID = State_selfUserID(state, serverID)
	limits: common.VideoSessionLimits
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		limits = state.serverConnections[index].videoSessionLimits
	}
	session.limits = limits
	session.packetsPerSecond, session.bytesPerSecond = videoSessionPaceRates(limits)
	session.startNS = time.tick_now()._nsec
	session.sound.session = session
	session.sound.allocator = context.allocator
	session.encryption = encryption
	session.store = State_videoStore(state)
	session.allocator = context.allocator
	if !VideoReceiver_start(&session.receiver, session) {
		free(session)
		ClientVideoState_setError(&state.video, "The video receive thread did not start")
		return
	}
	ClientNetworkWorker_lock(state.networkWorker)
	transport.video = ClientTransportVideoBinding {
		session           = session,
		roomID            = roomID,
		sessionGeneration = sessionGeneration,
	}
	ClientNetworkWorker_unlock(state.networkWorker)
	state.video.session = session
	for sink in state.video.sinks {
		_ = VideoReceiver_setSink(&session.receiver, sink.userID, sink.kind, sink.mode, sink.path)
	}
	_ = SoundPlayout_setSink(&session.sound, state.video.sound.sinkPath)
	// The screen's sound follows once the server has taken the screen (State_soundTickLocal).
	for kind in VIDEO_PICTURE_KINDS {
		if state.video.local[kind].wanted {
			_ = State_videoOpenLocal(state, kind)
		}
	}
}

// Voice stopped (left, lost, refused, shut down): every local stream stops (the server ends
// them with the voice session) and the session goes. The wants stay for a re-join; the voice
// code clears them when the user or the server ended voice (State_videoForgetWants).
State_videoVoiceStopped :: proc(state: ^State) {
	for kind in common.VideoStreamKind {
		State_videoCloseLocal(state, kind)
	}
	State_videoStopSession(state)
}

// Unbinds and frees the session: the binding is cleared under the worker lock first, then the
// receive thread is joined (which closes its decoders and their frame store writers).
State_videoStopSession :: proc(state: ^State) {
	session := state.video.session
	if session == nil {
		return
	}
	for kind in common.VideoStreamKind {
		State_videoCloseLocal(state, kind)
	}
	// The voice thread may still run: it lets go of the session's sound first.
	State_soundStopSession(state, session)
	ClientNetworkWorker_lock(session.worker)
	if session.transport.video.session == session {
		session.transport.video = {}
	}
	ClientNetworkWorker_unlock(session.worker)
	VideoReceiver_stop(&session.receiver)
	SoundPlayout_destroy(&session.sound)
	VideoKeyTable_wipe(&session.keys)
	State_videoRemoveRoomStreams(state, session.serverID, session.roomID)
	clear(&state.video.subscriptions)
	free(session)
	state.video.session = nil
}

// Voice ended for good (the user left, the server refused or removed this session, an admin
// kicked or banned it): no stream comes back on a later join.
State_videoForgetWants :: proc(state: ^State) {
	for kind in common.VideoStreamKind {
		state.video.local[kind].wanted = false
	}
}

// ── Periodic work ─────────────────────────────────────────────────

// Tells the user while none of a stream's frames is small enough to send (#351), until one gets
// through or the stream ends. The message leaves an error that came after it alone.
@(private = "file")
State_videoShowTooDetailed :: proc(state: ^State, kind: common.VideoStreamKind) {
	local := &state.video.local[kind]
	message :=
		kind == .Camera ? VIDEO_CAMERA_TOO_DETAILED_MESSAGE : VIDEO_SCREEN_TOO_DETAILED_MESSAGE
	tooDetailed := local.sender != nil && sync.atomic_load(&local.sender.tooDetailed)
	if tooDetailed {
		// Again when something cleared it, such as a start of the other kind.
		if !local.tooDetailed || len(state.video.lastError) == 0 {
			ClientVideoState_setError(&state.video, message)
		}
	} else if local.tooDetailed && state.video.lastError == message {
		ClientVideoState_setError(&state.video, "")
	}
	local.tooDetailed = tooDetailed
}

// The frame loop and the harness call this: finishes a portal open, ends streams whose source
// stopped, says when a stream's frames are too large, and sends debounced subscriptions.
State_videoTick :: proc(state: ^State) {
	// Admin → Video's load (#237), while Server settings is open on an admin's server.
	State_videoLoadTick(state)
	for kind in VIDEO_PICTURE_KINDS {
		local := &state.video.local[kind]
		if opener := local.opener; opener != nil && sync.atomic_load(&opener.done) {
			thread.join(opener.thread)
			thread.destroy(opener.thread)
			local.opener = nil
			local.status = .Off
			result := &opener.result
			if opener.ok {
				token := VideoScreenOpenResult_restoreToken(result)
				if server, ok := State_serverConfig(state, opener.serverID); ok {
					if Server_setVideoScreenRestoreToken(server, token) {
						State_saveConfig(state)
					}
				}
				if local.wanted {
					_ = State_videoBeginStream(state, kind, opener.source)
				} else {
					VideoSource_close(&opener.source)
				}
			} else {
				local.wanted = false
				if result.status != .Cancelled {
					ClientVideoState_setError(&state.video, VideoScreenOpenResult_error(result))
				}
			}
			delete(opener.restoreToken)
			free(opener)
		}
		if sender := local.sender; sender != nil {
			if sync.atomic_load(&sender.exhausted) {
				State_videoEndLocal(state, kind, VIDEO_EXHAUSTED_MESSAGE)
			} else if ended, failed := VideoSender_captureEnded(&sender.sender); ended {
				reason := VIDEO_SOURCE_ENDED_MESSAGE
				if failed {
					if text := VideoStreamSender_lastError(sender); len(text) > 0 {
						reason = text
					}
				}
				State_videoEndLocal(state, kind, reason)
			}
		}
		State_videoShowTooDetailed(state, kind)
	}
	State_soundTickLocal(state)
	State_videoFlushSubscriptions(state)
}

// How long until State_videoTick has work (a debounced subscription, a local stream, or
// Admin → Video's load), or -1.
State_videoNextDeadlineMS :: proc(state: ^State) -> i64 {
	// Admin → Video's load refresh (#237) needs no voice session.
	wait := State_videoLoadNextDeadlineMS(state)
	if state.video.session == nil {
		return wait
	}
	for &local in state.video.local {
		if local.sender != nil || local.sound != nil || local.opener != nil {
			poll := i64(VIDEO_RECEIVE_POLL_MS * 10)
			wait = wait < 0 ? poll : min(wait, poll)
		}
	}
	nowMS := State_videoNowMS(state)
	for &sub in state.video.subscriptions {
		if State_videoEffectiveQuality(state, &sub) == sub.sent {
			continue
		}
		due := max(sub.wantedAtMS + VIDEO_WANTED_DEBOUNCE_MS - nowMS, 0)
		wait = wait < 0 ? due : min(wait, due)
	}
	return wait
}
