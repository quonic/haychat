package client

// Video in the headless harness (#89 design 10, #207, docs/testing-harness.md "Video"): the
// video-* commands, the server's video events (video_streams, video_rejected, video_ended,
// video_bitrate, video_keyframe_request, video_settings), and video_ended with local true when a
// stream ended on this client's side. Streams belong to the joined voice room: join voice first
// (video-source and video-sink may come before).

import "../common"
import "core:fmt"
import "core:strconv"
import "core:strings"

HEADLESS_VIDEO_KIND_NAMES := [common.VideoStreamKind]string {
	.Camera = "camera",
	.Screen = "screen",
	.ScreenSound = "sound",
}

HEADLESS_VIDEO_QUALITY_NAMES := [common.VideoQuality]string {
	.Off    = "off",
	.Paused = "paused",
	.Low    = "low",
	.Full   = "full",
}

HEADLESS_VIDEO_LOCAL_STATUS_NAMES := [VideoLocalStatus]string {
	.Off      = "off",
	.Opening  = "opening",
	.Starting = "starting",
	.Live     = "live",
}

// The kinds that the video-* commands take; sound has commands of its own (headless_sound.odin).
headlessParseVideoKind :: proc(word: string) -> (common.VideoStreamKind, bool) {
	switch word {
	case "camera":
		return .Camera, true
	case "screen":
		return .Screen, true
	}
	return .Camera, false
}

// ── Events ────────────────────────────────────────────────────────

HeadlessVideoStreamJSON :: struct {
	userID:          int,
	kind:            string,
	streamSessionID: string,
	codec:           int,
	width:           int,
	height:          int,
	fps:             int,
	startedAt:       i64,
	temporalLayers:  int,
}

// video_streams: the room's full stream list (this client's own streams included).
HeadlessVideoStreamsJSON :: struct {
	event:    string,
	serverID: int,
	roomID:   int,
	streams:  []HeadlessVideoStreamJSON,
}

// video_rejected and video_ended: a start the server refused, or a stream it (or, with local
// true, this client) ended, with the reason.
HeadlessVideoEndJSON :: struct {
	event:    string,
	serverID: int,
	roomID:   int,
	kind:     string,
	reason:   string,
	local:    bool,
}

// video_bitrate: the server's target and caps for this client's stream of kind.
HeadlessVideoBitrateJSON :: struct {
	event:      string,
	serverID:   int,
	roomID:     int,
	kind:       string,
	targetKbps: int,
	maxWidth:   int,
	maxHeight:  int,
	maxFps:     int,
	paused:     bool,
}

// video_keyframe_request: a viewer needs a keyframe of this client's stream of kind.
HeadlessVideoKeyframeJSON :: struct {
	event:    string,
	serverID: int,
	roomID:   int,
	kind:     string,
}

HeadlessVideoKindLimitsJSON :: struct {
	maxKbps:   int,
	maxWidth:  int,
	maxHeight: int,
	maxFps:    int,
}

HeadlessVideoSettingsBodyJSON :: struct {
	cameraEnabled:       bool,
	screenEnabled:       bool,
	maxStreamsPerRoom:   int,
	maxStreamsPerServer: int,
	maxTotalKbps:        int,
	camera:              HeadlessVideoKindLimitsJSON,
	screen:              HeadlessVideoKindLimitsJSON,
	screenSoundEnabled:  bool,
	screenSoundMaxKbps:  int,
}

// video_settings: the server's video settings changed.
HeadlessVideoSettingsJSON :: struct {
	event:    string,
	serverID: int,
	settings: HeadlessVideoSettingsBodyJSON,
}

headlessVideoSettingsBody :: proc(settings: common.VideoSettings) -> HeadlessVideoSettingsBodyJSON {
	limits :: proc(value: common.VideoKindLimits) -> HeadlessVideoKindLimitsJSON {
		return {value.maxKbps, value.maxWidth, value.maxHeight, value.maxFps}
	}
	return HeadlessVideoSettingsBodyJSON {
		cameraEnabled = settings.cameraEnabled,
		screenEnabled = settings.screenEnabled,
		maxStreamsPerRoom = settings.maxStreamsPerRoom,
		maxStreamsPerServer = settings.maxStreamsPerServer,
		maxTotalKbps = settings.maxTotalKbps,
		camera = limits(settings.camera),
		screen = limits(settings.screen),
		screenSoundEnabled = settings.screenSoundEnabled,
		screenSoundMaxKbps = settings.screenSoundMaxKbps,
	}
}

// video_load (protocol 37, #237): the server's video load, as ServerAdminVideoLoad carries it.
HeadlessVideoLoadJSON :: struct {
	event:    string,
	serverID: int,
	load:     common.VideoLoad,
}

// video_drops (protocol 44, #232): what the server's relay dropped of this client's stream since
// the run began, and of its video datagrams before their stream was known, by reason.
HeadlessVideoDropsJSON :: struct {
	event:           string,
	serverID:        int,
	roomID:          int,
	kind:            string,
	streamSessionID: string,
	streamDrops:     map[string]int,
	sessionDrops:    map[string]int,
}

// Renders the video runtime events; headlessRenderRuntimeEvent calls it for their kinds.
headlessRenderVideoEvent :: proc(
	event: ^ClientTransportRuntimeEvent,
	allocator := context.allocator,
) -> (
	line: string,
	kind: HeadlessEventKind,
	ok: bool,
) {
	#partial switch event.kind {
	case .VideoStreamsReceived:
		kind = .VideoStreams
		streams := make([]HeadlessVideoStreamJSON, len(event.videoStreams), context.temp_allocator)
		for stream, index in event.videoStreams {
			sessionID := stream.streamSessionId
			streams[index] = HeadlessVideoStreamJSON {
				userID          = stream.userId,
				kind            = HEADLESS_VIDEO_KIND_NAMES[stream.kind],
				streamSessionID = headlessHex(sessionID[:], context.temp_allocator),
				codec           = int(stream.codec),
				width           = stream.width,
				height          = stream.height,
				fps             = stream.fps,
				startedAt       = stream.startedAt,
				temporalLayers  = stream.temporalLayers,
			}
		}
		line = headlessMarshal(
			HeadlessVideoStreamsJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				roomID = event.roomID,
				streams = streams,
			},
			allocator,
		)
	case .VideoStartRejected, .VideoStreamEnded:
		kind = event.kind == .VideoStartRejected ? .VideoRejected : .VideoEnded
		line = headlessMarshal(
			HeadlessVideoEndJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				roomID = event.roomID,
				kind = HEADLESS_VIDEO_KIND_NAMES[event.videoKind],
				reason = event.message,
			},
			allocator,
		)
	case .VideoBitrateReceived:
		kind = .VideoBitrate
		bitrate := event.videoBitrate
		line = headlessMarshal(
			HeadlessVideoBitrateJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				roomID = bitrate.roomId,
				kind = HEADLESS_VIDEO_KIND_NAMES[bitrate.kind],
				targetKbps = bitrate.targetKbps,
				maxWidth = bitrate.maxWidth,
				maxHeight = bitrate.maxHeight,
				maxFps = bitrate.maxFps,
				paused = bitrate.paused,
			},
			allocator,
		)
	case .VideoKeyframeRequested:
		kind = .VideoKeyframeRequest
		line = headlessMarshal(
			HeadlessVideoKeyframeJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				roomID = event.roomID,
				kind = HEADLESS_VIDEO_KIND_NAMES[event.videoKind],
			},
			allocator,
		)
	case .VideoSettingsChanged:
		kind = .VideoSettings
		line = headlessMarshal(
			HeadlessVideoSettingsJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				settings = headlessVideoSettingsBody(event.videoSettings),
			},
			allocator,
		)
	case .VideoLoadReceived:
		kind = .VideoLoad
		line = headlessMarshal(
			HeadlessVideoLoadJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				load = event.videoLoad,
			},
			allocator,
		)
	case .VideoDropsReceived:
		kind = .VideoDrops
		byReason :: proc(counts: []common.VideoDropCount) -> map[string]int {
			names := make(map[string]int, allocator = context.temp_allocator)
			for entry in counts {
				names[fmt.tprintf("%v", entry.reason)] = entry.count
			}
			return names
		}
		drops := event.videoDrops
		line = headlessMarshal(
			HeadlessVideoDropsJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				roomID = drops.roomId,
				kind = HEADLESS_VIDEO_KIND_NAMES[drops.kind],
				streamSessionID = headlessHex(drops.streamSessionId[:], context.temp_allocator),
				streamDrops = byReason(drops.streamDrops[:]),
				sessionDrops = byReason(drops.sessionDrops[:]),
			},
			allocator,
		)
	case:
		return "", {}, false
	}
	return line, kind, true
}

// Runs the video tick and prints what it noted. After every applied event and loop pass.
headlessPollVideo :: proc(harness: ^HeadlessHarness) {
	state := &harness.state
	state.video.recordNotes = true
	// The harness has no SDL event loop: a camera's removal events come through here.
	_ = videoCameraPumpEvents()
	State_videoTick(state)
	for &note in state.video.notes {
		line := headlessMarshal(
			HeadlessVideoEndJSON {
				event = HEADLESS_EVENT_NAMES[.VideoEnded],
				serverID = note.serverID,
				roomID = note.roomID,
				kind = HEADLESS_VIDEO_KIND_NAMES[note.stream],
				reason = note.message,
				local = true,
			},
		)
		headlessWriteLine(harness, line)
		delete(line)
		delete(note.message)
		headlessRecordEvent(harness, .VideoEnded)
	}
	clear(&state.video.notes)
}

// ── Commands ──────────────────────────────────────────────────────

@(private = "file")
headlessVideoUsage :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessWriteError(harness, command.name, fmt.tprintf("usage: %s", command.command.usage))
}

// video-source, video-start, video-stop, video-watch, video-unwatch and video-sink: what is set
// now. status is the local stream's (video-start, video-stop).
HeadlessVideoSettingResultJSON :: struct {
	ok:              bool,
	cmd:             string,
	kind:            string,
	value:           string,
	userID:          int,
	status:          string,
	streamSessionID: string,
}

@(private = "file")
headlessVideoWriteResult :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	kind: common.VideoStreamKind,
	value: string,
	userID := 0,
) {
	local := &harness.state.video.local[kind]
	sessionID := ""
	if local.sender != nil {
		id := local.sender.streamSessionID
		sessionID = headlessHex(id[:], context.temp_allocator)
	}
	headlessWriteJSON(
		harness,
		HeadlessVideoSettingResultJSON {
			ok = true,
			cmd = command.name,
			kind = HEADLESS_VIDEO_KIND_NAMES[kind],
			value = value,
			userID = userID,
			status = HEADLESS_VIDEO_LOCAL_STATUS_NAMES[local.status],
			streamSessionID = sessionID,
		},
	)
}

// video-source camera|screen SPEC: the source the next start of that kind opens.
headlessCommandVideoSource :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	kind, kindOK := headlessParseVideoKind(command.args[0])
	spec := command.args[1]
	if !kindOK || len(spec) == 0 || !State_videoSetSourceSpec(&harness.state, kind, spec) {
		headlessVideoUsage(harness, command)
		return
	}
	headlessVideoWriteResult(harness, command, kind, spec)
}

headlessCommandVideoStart :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	kind, ok := headlessParseVideoKind(command.args[0])
	if !ok {
		headlessVideoUsage(harness, command)
		return
	}
	if !State_videoStartStream(&harness.state, kind) {
		message := harness.state.video.lastError
		if len(message) == 0 {
			message = "video did not start"
		}
		headlessWriteError(harness, command.name, message)
		return
	}
	headlessVideoWriteResult(harness, command, kind, command.args[0])
}

headlessCommandVideoStop :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	kind, ok := headlessParseVideoKind(command.args[0])
	if !ok {
		headlessVideoUsage(harness, command)
		return
	}
	State_videoStop(&harness.state, kind)
	headlessVideoWriteResult(harness, command, kind, command.args[0])
}

// The stream key of USER's stream of kind in the joined voice room.
@(private = "file")
headlessVideoKey :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) -> (
	key: VideoStreamKey,
	ok: bool,
) {
	userID, userOK := headlessParseNumber(command.args[0])
	kind, kindOK := headlessParseVideoKind(command.args[1])
	if !userOK || !kindOK || userID == 0 {
		headlessVideoUsage(harness, command)
		return {}, false
	}
	session := harness.state.video.session
	if session == nil {
		headlessWriteError(harness, command.name, VIDEO_NOT_IN_VOICE_MESSAGE)
		return {}, false
	}
	return VideoStreamKey {
			serverID = session.serverID,
			roomID = session.roomID,
			userID = userID,
			kind = kind,
		},
		true
}

// video-watch USER camera|screen [low|full]: Watch (Full by default), sent at once.
headlessCommandVideoWatch :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	key, keyOK := headlessVideoKey(harness, command)
	if !keyOK {
		return
	}
	quality := common.VideoQuality.Full
	if command.argCount > 2 {
		switch command.args[2] {
		case "low":
			quality = .Low
		case "full":
			quality = .Full
		case:
			headlessVideoUsage(harness, command)
			return
		}
	}
	if !State_videoWatch(&harness.state, key, quality) {
		headlessWriteError(harness, command.name, "no such stream in the voice room")
		return
	}
	qualityName := HEADLESS_VIDEO_QUALITY_NAMES[quality]
	headlessVideoWriteResult(harness, command, key.kind, qualityName, key.userID)
}

headlessCommandVideoUnwatch :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	key, keyOK := headlessVideoKey(harness, command)
	if !keyOK {
		return
	}
	if !State_videoStopWatching(&harness.state, key) {
		headlessWriteError(harness, command.name, "no such stream in the voice room")
		return
	}
	headlessVideoWriteResult(harness, command, key.kind, "off", key.userID)
}

// video-sink USER camera|screen pattern|synthetic|count|file:PATH.
headlessCommandVideoSink :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	userID, userOK := headlessParseNumber(command.args[0])
	kind, kindOK := headlessParseVideoKind(command.args[1])
	value := command.args[2]
	mode := VideoSinkMode.Count
	path := ""
	switch {
	case value == "pattern":
		mode = .Pattern
	case value == "synthetic":
		mode = .Synthetic
	case value == "count":
		mode = .Count
	case strings.has_prefix(value, "file:") && len(value) > len("file:"):
		mode = .File
		path = value[len("file:"):]
	case:
		kindOK = false
	}
	if !userOK || !kindOK || userID == 0 {
		headlessVideoUsage(harness, command)
		return
	}
	if !State_videoSetSink(&harness.state, userID, kind, mode, path) {
		headlessWriteError(harness, command.name, "the sink could not be set")
		return
	}
	headlessVideoWriteResult(harness, command, kind, value, userID)
}

// video-forge camera|screen COUNT: the next COUNT frames of this client's stream go out with a
// clear header field changed after sealing, so receivers in an encrypted room must refuse them;
// in a plaintext room they claim to be sealed, so the server's relay drops them (video_drops).
headlessCommandVideoForge :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	kind, kindOK := headlessParseVideoKind(command.args[0])
	count, countOK := headlessParseNumber(command.args[1], 1000)
	if !kindOK || !countOK {
		headlessVideoUsage(harness, command)
		return
	}
	sender := harness.state.video.local[kind].sender
	if sender == nil {
		headlessWriteError(harness, command.name, "that stream is not running")
		return
	}
	VideoStreamSender_forge(sender, count)
	headlessVideoWriteResult(harness, command, kind, command.args[1])
}

// video-viewing ROOM_ID: the room the main pane would show (0: none); others pause (V11).
headlessCommandVideoViewing :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	roomID, ok := headlessParseNumber(command.args[0])
	if !ok {
		headlessVideoUsage(harness, command)
		return
	}
	state := &harness.state
	serverID := state.voice.serverID != 0 ? state.voice.serverID : state.selected_server_id
	State_videoSetViewing(state, serverID, roomID)
	headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
}

// video-loss FRACTION [even]: drops that share of received video datagrams, each by chance or the
// original fragments evenly (HAYCHAT_TEST_FAULTS builds).
headlessCommandVideoLoss :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	fraction, ok := strconv.parse_f64(command.args[0])
	even := command.argCount > 1
	if !ok || fraction < 0 || fraction > 1 || (even && command.args[1] != "even") {
		headlessVideoUsage(harness, command)
		return
	}
	when HAYCHAT_TEST_FAULTS {
		state := &harness.state
		ClientNetworkWorker_lock(state.networkWorker)
		for &transport in state.serverTransports {
			if !transport.videoFaults.initialized {
				videoFaultsInit(&transport.videoFaults)
			}
			videoFaultsSetLoss(&transport.videoFaults, fraction, even)
		}
		ClientNetworkWorker_unlock(state.networkWorker)
		headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
	} else {
		headlessWriteError(
			harness,
			command.name,
			"video-loss needs a client built with -define:HAYCHAT_TEST_FAULTS=true",
		)
	}
}

// video-delay MS: hands every received video datagram on MS later, as if the round trip were that
// much longer (HAYCHAT_TEST_FAULTS builds).
headlessCommandVideoDelay :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	delayMS, ok := strconv.parse_i64(command.args[0])
	if !ok || delayMS < 0 || delayMS > VIDEO_FAULTS_DELAY_MAX_MS {
		headlessVideoUsage(harness, command)
		return
	}
	when HAYCHAT_TEST_FAULTS {
		state := &harness.state
		ClientNetworkWorker_lock(state.networkWorker)
		for &transport in state.serverTransports {
			if !transport.videoFaults.initialized {
				videoFaultsInit(&transport.videoFaults)
			}
			transport.videoFaults.delayMS = delayMS
		}
		ClientNetworkWorker_unlock(state.networkWorker)
		headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
	} else {
		headlessWriteError(
			harness,
			command.name,
			"video-delay needs a client built with -define:HAYCHAT_TEST_FAULTS=true",
		)
	}
}

// video-settings [KEY=VALUE...]: prints the server's video settings; with changes, sends them
// as an admin (admin_result video-settings answers, video_settings follows for everyone).
// Keys: camera, screen, sound (on|off), room-streams, server-streams, total-kbps, sound-kbps, and
// camera-kbps|width|height|fps, screen-kbps|width|height|fps.
HeadlessVideoSettingsResultJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	sent:     bool,
	settings: HeadlessVideoSettingsBodyJSON,
}

headlessApplyVideoSetting :: proc(settings: ^common.VideoSettings, word: string) -> bool {
	key, equals, valueText := strings.partition(word, "=")
	if equals == "" {
		return false
	}
	switch key {
	case "camera", "screen", "sound":
		on: bool
		switch valueText {
		case "on":
			on = true
		case "off":
			on = false
		case:
			return false
		}
		switch key {
		case "camera":
			settings.cameraEnabled = on
		case "screen":
			settings.screenEnabled = on
		case "sound":
			settings.screenSoundEnabled = on
		}
		return true
	}
	value, ok := strconv.parse_int(valueText, 10)
	if !ok {
		return false
	}
	switch key {
	case "room-streams":
		settings.maxStreamsPerRoom = value
	case "server-streams":
		settings.maxStreamsPerServer = value
	case "total-kbps":
		settings.maxTotalKbps = value
	case "camera-kbps":
		settings.camera.maxKbps = value
	case "camera-width":
		settings.camera.maxWidth = value
	case "camera-height":
		settings.camera.maxHeight = value
	case "camera-fps":
		settings.camera.maxFps = value
	case "screen-kbps":
		settings.screen.maxKbps = value
	case "screen-width":
		settings.screen.maxWidth = value
	case "screen-height":
		settings.screen.maxHeight = value
	case "screen-fps":
		settings.screen.maxFps = value
	case "sound-kbps":
		settings.screenSoundMaxKbps = value
	case:
		return false
	}
	return true
}

headlessCommandVideoSettings :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.selected_server_id
	settings := State_videoSettings(state, serverID)
	text := command.argCount > 0 ? command.args[0] : ""
	changes := strings.fields(text, context.temp_allocator)
	for word in changes {
		if !headlessApplyVideoSetting(&settings, word) {
			headlessVideoUsage(harness, command)
			return
		}
	}
	if len(changes) > 0 {
		if message := State_sendAdminSetVideoSettings(state, serverID, settings); len(message) > 0 {
			headlessWriteError(harness, command.name, message)
			return
		}
	}
	headlessWriteJSON(
		harness,
		HeadlessVideoSettingsResultJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			sent = len(changes) > 0,
			settings = headlessVideoSettingsBody(settings),
		},
	)
}

// ── video-load ────────────────────────────────────────────────────

HeadlessVideoLoadRequestJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
}

// video-load: asks for the server's video load; the answer is video_load (or protocol_error
// "Admin permission required" for a non-admin).
headlessCommandVideoLoad :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.selected_server_id
	if message := State_requestVideoLoad(state, serverID); len(message) > 0 {
		headlessWriteError(harness, command.name, message)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessVideoLoadRequestJSON{ok = true, cmd = command.name, serverID = serverID},
	)
}

// ── video-stats ───────────────────────────────────────────────────

HeadlessVideoLocalJSON :: struct {
	kind:             string,
	status:           string,
	wanted:           bool,
	streamSessionID:  string,
	// The server's last ServerVideoBitrate (0 until it came).
	targetKbps:       int,
	maxWidth:         int,
	maxHeight:        int,
	maxFps:           int,
	paused:           bool,
	// The encoder.
	width:            int,
	height:           int,
	encoderKbps:      int,
	framesCaptured:   u64,
	framesEncoded:    u64,
	keyframes:        u64,
	encodeErrors:     u64,
	// Encodes on top of one for each frame, because a frame was too large to send (#351).
	encodesRepeated:  u64,
	// Wall-clock time of the capture thread's conversions and of the encode calls (libvpx's
	// threads included), and frames a newer capture replaced before they were encoded.
	convertTotalUS:   u64,
	encodeTotalUS:    u64,
	encodeMaxUS:      u64,
	framesReplaced:   u64,
	// The network half.
	framesSent:       u64,
	keyframesSent:    u64,
	fragmentsSent:    u64,
	bytesSent:        u64,
	sentKbps:         int,
	framesNoKey:      u64,
	framesTooLarge:   u64,
	// Not sent because they build on one that was too large.
	framesUndecodable: u64,
	framesSealFailed: u64,
	framesNotJoined:  u64,
	fragmentsFailed:  u64,
	paceWaits:        u64,
	paceWaitTotalMS:  u64,
	// Of sound (#226), where a frame is 20 ms and goes out twice when twice says so. framesSent,
	// bytesSent and encoderKbps mean the same as for pictures.
	twice:            bool,
	copiesSent:       u64,
	framesSilent:     u64,
	framesPaused:     u64,
	framesTooFast:    u64,
	// Lost on purpose (sound-loss).
	framesLost:       u64,
	copiesLost:       u64,
	// How the last one began before it was sealed, in hex (HAYCHAT_TEST_FAULTS builds).
	lastPacket:       string,
	// What the server's relay dropped of this run, in all (dropped has the reasons).
	relayDropped:        int,
	relaySessionDropped: int,
	error:            string,
}

// What the server's relay dropped of a local stream, by reason: the stream's own fragments, or
// (session true) datagrams of the whole session dropped before their stream was known.
HeadlessVideoRelayDropsJSON :: struct {
	kind:    string,
	session: bool,
	reasons: map[string]int,
}

HeadlessVideoRemoteJSON :: struct {
	userID:             int,
	kind:               string,
	streamSessionID:    string,
	wanted:             string,
	sent:               string,
	fragments:          u64,
	bytes:              u64,
	kbps:               int,
	layer:              int,
	duplicates:         u64,
	late:               u64,
	mismatched:         u64,
	framesComplete:     u64,
	framesIncomplete:   u64,
	framesLost:         u64,
	fragmentsLost:      u64,
	fragmentsAsked:     u64,
	fragmentsRepaired:  u64,
	repairsUnused:      u64,
	framesRepaired:     u64,
	nacksSent:          u64,
	repairRTTMS:        int,
	keyframes:          u64,
	framesDecoded:      u64,
	framesSkipped:      u64,
	decodeErrors:       u64,
	tooLarge:           u64,
	openFailures:       u64,
	notSealed:          u64,
	noKey:              u64,
	keyframeRequests:   u64,
	width:              int,
	height:             int,
	waitingForKeyframe: bool,
	waitingForKey:      bool,
	decoderUnavailable: bool,
	patternFirst:       i64,
	patternLast:        i64,
	patternCount:       u64,
	patternGaps:        u64,
	patternMissing:     u64,
	patternOutOfOrder:  u64,
	patternUnreadable:  u64,
	sinkErrors:         u64,
	latencyCount:       u64,
	latencyMeanUS:      u32,
	latencyP50US:       u32,
	latencyP95US:       u32,
	latencyMaxUS:       u32,
	decodeTotalUS:      u64,
	decodeMaxUS:        u64,
	// Of sound (#226), which is listed while this client listens to it. Frames are 20 ms.
	playing:            bool,
	framesPlayed:       u64,
	framesConcealed:    u64,
	framesHeld:         u64,
	pauses:             u64,
	// How much is buffered and how much should be, the speed it plays at, and how far it is ahead
	// of the picture (negative: behind; hasOffset: both are there).
	depthMS:            f64,
	wantedDepthMS:      f64,
	latenessMS:         f64,
	frequencyRatio:     f64,
	offsetMS:           f64,
	hasOffset:          bool,
}

// What did not get as far as the buffer of a sound that this client listens to, by reason.
HeadlessVideoSoundDropsJSON :: struct {
	userID:  int,
	reasons: map[string]u64,
}

HeadlessVideoNetworkJSON :: struct {
	datagramsReceived:  u64,
	fragmentsDelivered: u64,
	dropped:            map[string]u64,
	datagramsSent:      u64,
	enetDropped:        u64,
	sendFailed:         u64,
	nacksSent:          u64,
	inboundOverflow:    u64,
	unknownStream:      u64,
	reportsSent:        u64,
}

HeadlessVideoStatsJSON :: struct {
	ok:        bool,
	cmd:       string,
	serverID:  int,
	roomID:    int,
	encrypted: bool,
	local:     []HeadlessVideoLocalJSON,
	remote:    []HeadlessVideoRemoteJSON,
	network:   HeadlessVideoNetworkJSON,
	// Only when the server dropped something (#232).
	relayDrops: []HeadlessVideoRelayDropsJSON,
	soundDrops: []HeadlessVideoSoundDropsJSON,
	error:     string,
}

// Appends counts to list when there are any; returns their sum.
headlessVideoRelayDrops :: proc(
	list: ^[dynamic]HeadlessVideoRelayDropsJSON,
	kind: common.VideoStreamKind,
	counts: [common.VideoDropReason]int,
	session: bool,
) -> (
	total: int,
) {
	reasons := make(map[string]int, allocator = context.temp_allocator)
	for count, reason in counts {
		if count > 0 {
			total += count
			reasons[fmt.tprintf("%v", reason)] = count
		}
	}
	if total > 0 {
		append(
			list,
			HeadlessVideoRelayDropsJSON {
				kind = HEADLESS_VIDEO_KIND_NAMES[kind],
				session = session,
				reasons = reasons,
			},
		)
	}
	return
}

headlessCommandVideoStats :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	session := state.video.session
	result := HeadlessVideoStatsJSON {
		ok    = true,
		cmd   = command.name,
		error = state.video.lastError,
	}
	locals := make([dynamic]HeadlessVideoLocalJSON, 0, 2, context.temp_allocator)
	relayDrops := make([dynamic]HeadlessVideoRelayDropsJSON, 0, 4, context.temp_allocator)
	for kind in VIDEO_PICTURE_KINDS {
		local := &state.video.local[kind]
		entry := HeadlessVideoLocalJSON {
			kind   = HEADLESS_VIDEO_KIND_NAMES[kind],
			status = HEADLESS_VIDEO_LOCAL_STATUS_NAMES[local.status],
			wanted = local.wanted,
		}
		if local.hasBitrate {
			entry.targetKbps = local.bitrate.targetKbps
			entry.maxWidth = local.bitrate.maxWidth
			entry.maxHeight = local.bitrate.maxHeight
			entry.maxFps = local.bitrate.maxFps
			entry.paused = local.bitrate.paused
		}
		if sender := local.sender; sender != nil {
			id := sender.streamSessionID
			entry.streamSessionID = headlessHex(id[:], context.temp_allocator)
			engine := VideoSender_stats(&sender.sender)
			entry.width = engine.width
			entry.height = engine.height
			entry.encoderKbps = engine.targetKbps
			entry.framesCaptured = engine.framesCaptured
			entry.framesEncoded = engine.framesEncoded
			entry.keyframes = engine.keyframes
			entry.encodeErrors = engine.encodeErrors
			entry.encodesRepeated = engine.encodesRepeated
			entry.convertTotalUS = engine.convertTotalUS
			entry.encodeTotalUS = engine.encodeTotalUS
			entry.encodeMaxUS = engine.encodeMaxUS
			entry.framesReplaced = engine.framesReplaced
			network := VideoStreamSender_stats(sender)
			entry.framesSent = network.framesSent
			entry.keyframesSent = network.keyframesSent
			entry.fragmentsSent = network.fragmentsSent
			entry.bytesSent = network.bytesSent
			entry.sentKbps = network.kbps
			entry.framesNoKey = network.framesNoKey
			entry.framesTooLarge = network.framesTooLarge
			entry.framesUndecodable = network.framesUndecodable
			entry.framesSealFailed = network.framesSealFailed
			entry.framesNotJoined = network.framesNotJoined
			entry.fragmentsFailed = network.fragmentsFailed
			entry.paceWaits = network.paceWaits
			entry.paceWaitTotalMS = network.paceWaitTotalUS / 1000
			entry.relayDropped = headlessVideoRelayDrops(
				&relayDrops,
				kind,
				local.streamDrops,
				false,
			)
			entry.relaySessionDropped = headlessVideoRelayDrops(
				&relayDrops,
				kind,
				local.sessionDrops,
				true,
			)
			entry.error = strings.clone(VideoStreamSender_lastError(sender), context.temp_allocator)
		}
		append(&locals, entry)
	}
	headlessSoundAppendLocal(state, &locals, &relayDrops)
	result.local = locals[:]
	result.relayDrops = relayDrops[:]
	remotes := make([dynamic]HeadlessVideoRemoteJSON, 0, 8, context.temp_allocator)
	dropped := make(map[string]u64, allocator = context.temp_allocator)
	if session != nil {
		result.serverID = session.serverID
		result.roomID = session.roomID
		result.encrypted = session.encryption.enabled
		snapshot: [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStreamStats
		count, reports, unknown := VideoReceiver_snapshot(&session.receiver, snapshot[:])
		result.network.reportsSent = reports
		result.network.unknownStream = unknown
		result.network.inboundOverflow = VideoReceiver_overflow(&session.receiver)
		for stats in snapshot[:count] {
			id := stats.streamSessionID
			entry := HeadlessVideoRemoteJSON {
				userID             = stats.userID,
				kind               = HEADLESS_VIDEO_KIND_NAMES[stats.kind],
				streamSessionID    = headlessHex(id[:], context.temp_allocator),
				fragments          = stats.fragments,
				bytes              = stats.bytes,
				kbps               = stats.kbps,
				layer              = stats.layer,
				duplicates         = stats.duplicates,
				late               = stats.late,
				mismatched         = stats.mismatched,
				framesComplete     = stats.framesComplete,
				framesIncomplete   = stats.framesIncomplete,
				framesLost         = stats.framesLost,
				fragmentsLost      = stats.fragmentsLost,
				fragmentsAsked     = stats.fragmentsAsked,
				fragmentsRepaired  = stats.fragmentsRepaired,
				repairsUnused      = stats.repairsUnused,
				framesRepaired     = stats.framesRepaired,
				nacksSent          = stats.nacksSent,
				repairRTTMS        = stats.repairRTTMS,
				keyframes          = stats.keyframes,
				framesDecoded      = stats.framesDecoded,
				framesSkipped      = stats.framesSkipped,
				decodeErrors       = stats.decodeErrors,
				tooLarge           = stats.tooLarge,
				openFailures       = stats.openFailures,
				notSealed          = stats.notSealed,
				noKey              = stats.noKey,
				keyframeRequests   = stats.keyframeRequests,
				width              = stats.width,
				height             = stats.height,
				waitingForKeyframe = stats.waitingForKeyframe,
				waitingForKey      = stats.waitingForKey,
				decoderUnavailable = stats.decoderUnavailable,
				patternFirst       = stats.patternFirst,
				patternLast        = stats.patternLast,
				patternCount       = stats.patternCount,
				patternGaps        = stats.patternGaps,
				patternMissing     = stats.patternMissing,
				patternOutOfOrder  = stats.patternOutOfOrder,
				patternUnreadable  = stats.patternUnreadable,
				sinkErrors         = stats.sinkErrors,
				latencyCount       = stats.latencyCount,
				latencyMeanUS      = stats.latencyMeanUS,
				latencyP50US       = stats.latencyP50US,
				latencyP95US       = stats.latencyP95US,
				latencyMaxUS       = stats.latencyMaxUS,
				decodeTotalUS      = stats.decodeTotalUS,
				decodeMaxUS        = stats.decodeMaxUS,
			}
			key := VideoStreamKey{session.serverID, session.roomID, stats.userID, stats.kind}
			if sub := State_videoSubscription(state, key); sub != nil {
				entry.wanted = HEADLESS_VIDEO_QUALITY_NAMES[sub.wanted]
				entry.sent = HEADLESS_VIDEO_QUALITY_NAMES[sub.sent]
			}
			append(&remotes, entry)
		}
		result.soundDrops = headlessSoundAppendRemotes(state, session, &remotes)
		ClientNetworkWorker_lock(state.networkWorker)
		network := session.transport.videoStats
		ClientNetworkWorker_unlock(state.networkWorker)
		result.network.datagramsReceived = network.datagramsReceived
		result.network.fragmentsDelivered = network.fragmentsDelivered
		result.network.datagramsSent = network.datagramsSent
		result.network.enetDropped = network.enetDropped
		result.network.sendFailed = network.sendFailed
		result.network.nacksSent = network.nacksSent
		for count, reason in network.receiveDropped {
			if count > 0 {
				dropped[fmt.tprintf("%v", reason)] = count
			}
		}
	}
	result.remote = remotes[:]
	result.network.dropped = dropped
	headlessWriteJSON(harness, result)
}
