package server

import "../common"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"

// The video control plane (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md 1, 3,
// 4 and 5.1; V3, V9, V19-V21). The router decides and the network thread's VideoRelay forwards
// (video_relay.odin), as for voice: the router keeps every room's streams, each viewer's
// subscription and temporal layer, the keyframe request timers, the per-stream loss ceilings
// and the bitrate allocator, and sends the relay each room's complete NetworkVideoRoute on
// every change. It never sees a fragment.
//
// Only voice participants send or watch (V9): a stream belongs to a voice session, every other
// participant of the room is one of its viewers, and the stream ends with the session's voice
// (leave, eviction, disconnect, a kick or ban, a take-over by another device, a room switch, a
// text-only edit, the room's deletion). Cameras start at Low for every viewer (V5) and screens
// at Off until a viewer watches.
//
// Messages, in order, for a start the router accepts: the sender's ServerVideoBitrate (its first
// target and the kind's caps; paused while nobody watches), then ServerVideoStreams with the
// room's complete list to every participant session. A refusal is ServerVideoStartRejected. An
// end the sender did not ask for sends it ServerVideoStreamEnded first; ClientVideoStop does not.
//
// The sound of a shared screen (ScreenSound, protocol 61, #226,
// docs/plan/2027-01-02-shared-sound.md 3) is a stream of its own beside its session's screen: it
// starts after that one and ends with it (videoEndStreamAt), and every viewer starts at Off. It is
// left out of the stream limits and is never scaled down, but the budget counts it with its
// headers. It has no keyframes and no layers.
//
// The admin's video settings (migration 20) are loaded once at startup and kept in memory
// (V20); ClientAdminSetVideoSettings changes them through one statement that checks the admin,
// then V21 applies: a kind turned off ends its streams, lower caps reach running senders as a
// new ServerVideoBitrate, and lower stream limits refuse only new starts.
//
// Who may kick an account may stop its video (protocol 58, #230, router_admin.odin): both kinds
// end and the account may start none for VIDEO_STOP_BLOCK_MINUTES. That is kept here by account
// (VideoRouterState.stops), so leaving voice, a reconnect, a kick or another device does not
// get around it. Only a restart of the server forgets it.

// Reasons sent in ServerVideoStartRejected and ServerVideoStreamEnded.
VIDEO_REJECT_NOT_AUTHENTICATED :: "Not authenticated"
VIDEO_REJECT_INVALID :: "Invalid video stream"
VIDEO_REJECT_NOT_IN_VOICE :: "Join this room's voice to share video"
VIDEO_REJECT_TEXT_ONLY :: "Voice is disabled in this room"
VIDEO_REJECT_DISABLED :: "Video is disabled on this server"
VIDEO_REJECT_CAMERA_OFF :: "Camera video is turned off on this server"
VIDEO_REJECT_SCREEN_OFF :: "Screen sharing is turned off on this server"
VIDEO_REJECT_SOUND_OFF :: "Sharing sound is turned off on this server"
VIDEO_REJECT_NO_SCREEN :: "Share your screen first"
VIDEO_REJECT_NO_CAMERA_PERMISSION :: "You may not share your camera in this room"
VIDEO_REJECT_NO_SCREEN_PERMISSION :: "You may not share your screen in this room"
VIDEO_REJECT_ROOM_FULL :: "This room has as many video streams as it allows"
VIDEO_REJECT_SERVER_FULL :: "This server has as many video streams as it allows"
VIDEO_REJECT_BANDWIDTH :: "Server video bandwidth is full"
VIDEO_REJECT_UNAVAILABLE :: "Video is unavailable, try again"
VIDEO_ENDED_LEFT_VOICE :: "You left voice"
VIDEO_ENDED_NO_CAMERA_PERMISSION :: "You may no longer share your camera in this room"
VIDEO_ENDED_NO_SCREEN_PERMISSION :: "You may no longer share your screen in this room"

// A moderator's stop: with "in 10 minutes." and the reason after it (videoStopText).
VIDEO_STOPPED_BY_MODERATOR :: "A moderator stopped your video. You can share again in"

VIDEO_SETTINGS_INVALID_MESSAGE :: "Invalid video settings"
VIDEO_RECEIVER_REPORT_INVALID_MESSAGE :: "Invalid video receiver report"
VIDEO_LOAD_INVALID_MESSAGE :: "Invalid video load request"

// How long a stopped account may share nothing.
VIDEO_STOP_BLOCK :: common.VIDEO_STOP_BLOCK_MINUTES * time.Minute

// The allocator runs this often (design 4.3), and on every stream or subscription change.
VIDEO_ALLOCATOR_INTERVAL :: time.Second
// Design 4.3 step 2: the loss ceiling's windows and steps.
VIDEO_LOSS_HISTORY_SECONDS :: 5
VIDEO_LOSS_DECREASE_WINDOW_SECONDS :: 2
VIDEO_LOSS_DECREASE_PERCENT :: 5 // above this over two seconds, the ceiling falls 15%
VIDEO_LOSS_INCREASE_PERCENT :: 1 // below this for five seconds, it rises 5%
// Design 4.4: per-viewer temporal layer choice, by the fragments the network lost over the last
// reports, before any repair (#223). Repair keeps video whole at a few percent, so that costs no
// layer and an earlier one comes back; above 10 % the link is taken to be too small for the
// stream. A second of video is only some tens of fragments, so one report alone says little: a
// steady 5 % would cost a layer every half minute.
VIDEO_LAYER_DOWN_LOSS_PERCENT :: 10
VIDEO_LAYER_UP_LOSS_PERCENT :: 6
VIDEO_LAYER_UP_AFTER_MS :: 5000
VIDEO_LAYER_LOSS_REPORTS :: 3
VIDEO_LAYER_DOWN_AFTER_REPORTS :: 2
// The allocator plans at most this much repair traffic for a viewer (#223): one that reports more
// is not helped by repairs, and must not take the budget from the others.
VIDEO_REPAIR_LOSS_PERCENT_MAX :: 50
// One report's interval counts at most this much toward a layer increase.
VIDEO_LAYER_REPORT_INTERVAL_MAX_MS :: 5000
VIDEO_RECEIVER_REPORT_INTERVAL_LIMIT_MS :: 60_000
// No interval holds more frames or fragments of one stream than this, so percentages of them
// never overflow.
VIDEO_RECEIVER_REPORT_COUNT_LIMIT :: 10_000_000

// What one voice session may do (kept on VoiceParticipantState, so it goes with the session).
VideoParticipantLimits :: struct {
	keyframeWindowStart: time.Tick,
	keyframeCount:       int,
	lastReportAt:        time.Tick,
	hasReport:           bool,
}

// One viewer of one stream: a voice participant other than the sender.
VideoViewerState :: struct {
	peerID:      u32,
	quality:     common.VideoQuality,
	maxLayer:    u8, // the highest temporal layer its loss allows (design 4.4); Low forwards only 0
	goodMs:      int, // time below VIDEO_LAYER_UP_LOSS_PERCENT since the layer last changed
	// The fragments its last reports counted as received and lost, a ring, and how many reports
	// came since the layer last changed.
	lossReports: [VIDEO_LAYER_LOSS_REPORTS]VideoLossSample,
	reportCount: int,
	// The loss over them in percent, for the repair traffic the allocator plans.
	lossPercent: int,
}

// One second of a stream's ingress, from the relay's counters, or of what one viewer received.
VideoLossSample :: struct {
	received: u64,
	lost:     u64,
}

VideoStreamState :: struct {
	senderPeerID:    u32,
	senderUserID:    int,
	kind:            common.VideoStreamKind,
	streamSessionID: common.VideoStreamSessionID,
	codec:           common.VideoCodec,
	// What the sender asked for, and what it was told after the caps (VideoStreamInfo).
	requestedWidth:  int,
	requestedHeight: int,
	requestedFps:    int,
	width:           int,
	height:          int,
	fps:             int,
	temporalLayers:  int,
	startedAt:       i64, // Unix milliseconds
	// Where the relay publishes this stream's counters, and the last values read.
	statsSlot:       int,
	statsGeneration: u64,
	lastCounters:    VideoRelayStreamCounters,
	lossHistory:     [VIDEO_LOSS_HISTORY_SECONDS]VideoLossSample, // newest first
	lossSamples:     int,
	// The drops the sender was last told of (ServerVideoDrops, #232).
	sentStreamDrops:  [common.VideoDropReason]u64,
	sentSessionDrops: [common.VideoDropReason]u64,
	// The allocator: the loss ceiling, the latest target and pause, and what the sender was
	// last told (ServerVideoBitrate), when, and whether a change waits for the rate limit.
	ceilingKbps:     int,
	targetKbps:      int,
	// The target before the budget scaled it (design 4.3 step 3), for the admin's load (#237).
	unscaledKbps:    int,
	paused:          bool,
	sent:            bool,
	sentTargetKbps:  int,
	sentPaused:      bool,
	sentLimits:      common.VideoKindLimits,
	lastSentAt:      time.Tick,
	bitratePending:  bool,
	// Keyframe requests to the sender, at most one per VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS;
	// a request inside the interval waits (keyframePending) instead of being lost.
	keyframeAsked:   bool,
	lastKeyframeAt:  time.Tick,
	keyframePending: bool,
	viewers:         [dynamic]VideoViewerState,
}

VideoRoomState :: struct {
	roomID:       int,
	encrypted:    bool,
	streams:      [dynamic]VideoStreamState,
	// The relay's route must be sent again; the participants must hear the stream list again.
	routeDirty:   bool,
	streamsDirty: bool,
}

VideoRouterStats :: struct {
	streamsStarted:            u64,
	startsRejected:            u64,
	streamsEnded:              u64,
	keyframeRequestsForwarded: u64,
	keyframeRequestsDropped:   u64,
	bitrateUpdates:            u64,
	reportsIgnored:            u64,
	dropReportsSent:           u64,
	routesSent:                u64,
}

VideoRouterState :: struct {
	// The admin's settings, loaded at startup (V20) and changed by ClientAdminSetVideoSettings.
	settings:       common.VideoSettings,
	rooms:          map[int]VideoRoomState,
	// Which relay counter slots streams hold, and the generation the next stream takes.
	slotUsed:       [VIDEO_RELAY_STREAM_SLOTS]bool,
	nextGeneration: u64,
	lastAllocateAt: time.Tick,
	// A bitrate or keyframe request waits for its rate limit somewhere.
	pending:        bool,
	// The startup load (V20): asked once, and again by the tick until one answer arrives.
	settingsLoaded: bool,
	loadPending:    bool,
	// The accounts whose video was stopped (#230). Entries that are over go at the next stop, so it
	// holds only those stopped in the VIDEO_STOP_BLOCK before the latest one.
	stops:          map[int]VideoStop,
	// Tests set a fixed clock; zero means time.tick_now().
	clockOverride:  time.Tick,
	stats:          VideoRouterStats,
	// The relay's egress (#237): its published bytesOut at the last measurement, when, and the
	// rate between the last two (MainRouterState_videoMeasureEgress, once a second).
	egressBytesOut: u64,
	egressAt:       time.Tick,
	egressMeasured: bool,
	measuredKbps:   int,
}

// A moderator's stop of one account's video: until when it may start none, and the reason ("" for
// none), which it reads again with every refusal. reason is owned.
VideoStop :: struct {
	until:  time.Tick,
	reason: string,
}

VideoRouterState_init :: proc() -> VideoRouterState {
	return VideoRouterState {
		settings = common.VIDEO_SETTINGS_DEFAULT,
		rooms = make(map[int]VideoRoomState),
		nextGeneration = 1,
	}
}

@(private = "file")
VideoRoomState_deinit :: proc(room: ^VideoRoomState) {
	for &stream in room.streams {
		delete(stream.viewers)
	}
	delete(room.streams)
	room^ = {}
}

VideoRouterState_deinit :: proc(video: ^VideoRouterState) {
	for _, &room in video.rooms {
		VideoRoomState_deinit(&room)
	}
	delete(video.rooms)
	video.rooms = nil
	for _, stop in video.stops {
		delete(stop.reason)
	}
	delete(video.stops)
	video.stops = nil
}

// Forgets every stream without telling anyone, when the network service stops: every peer goes
// with it, and NetworkVoiceReset clears the relay's routes.
MainRouterState_videoReset :: proc(state: ^MainRouterState) {
	previous := state.video
	// Not a stream: whose video was stopped stays so.
	state.video.stops = nil
	VideoRouterState_deinit(&state.video)
	state.video = VideoRouterState_init()
	state.video.stops = previous.stops
	state.video.settings = previous.settings
	state.video.settingsLoaded = previous.settingsLoaded
	state.video.loadPending = previous.loadPending
	state.video.clockOverride = previous.clockOverride
	state.video.stats = previous.stats
	// The egress measurement goes on; a new relay's counters start again from zero, which
	// MainRouterState_videoMeasureEgress takes as a new baseline.
	state.video.egressBytesOut = previous.egressBytesOut
	state.video.egressAt = previous.egressAt
	state.video.egressMeasured = previous.egressMeasured
	state.video.measuredKbps = previous.measuredKbps
	// Generations keep counting: the old relay's last published counters stay in their slots,
	// and a new stream must never read them as its own.
	state.video.nextGeneration = previous.nextGeneration
}

MainRouterState_videoNow :: proc(state: ^MainRouterState) -> time.Tick {
	if state.video.clockOverride._nsec != 0 {
		return state.video.clockOverride
	}
	return time.tick_now()
}

// The settings ServerAuthSuccess.video announces: the stored ones (V20).
MainRouterState_videoSettings :: proc(state: ^MainRouterState) -> common.VideoSettings {
	return state.video.settings
}

MainRouterState_videoCounts :: proc(state: ^MainRouterState) -> (streams: int, viewers: int) {
	for _, room in state.video.rooms {
		for stream in room.streams {
			streams += 1
			for viewer in stream.viewers {
				if common.videoQualityForwards(viewer.quality) {
					viewers += 1
				}
			}
		}
	}
	return
}

// ── The admin's load (protocol 37, #237) ─────────────────────────

// Takes the relay's published bytesOut once a second (the tick): measuredKbps is the rate since
// the previous measurement. The first measurement and a counter that went back (a new relay
// after a network restart) only set the baseline.
MainRouterState_videoMeasureEgress :: proc(state: ^MainRouterState, bytesOut: u64, now: time.Tick) {
	video := &state.video
	elapsed := time.tick_diff(video.egressAt, now)
	if video.egressMeasured && bytesOut >= video.egressBytesOut && elapsed > 0 {
		bits := f64(bytesOut - video.egressBytesOut) * 8
		video.measuredKbps = int(bits / 1000 / time.duration_seconds(elapsed))
	} else {
		video.measuredKbps = 0
	}
	video.egressBytesOut = bytesOut
	video.egressAt = now
	video.egressMeasured = true
}

// The server's video load now (ServerAdminVideoLoad): the streams and viewers, and the
// allocator's egress before and after the budget, from the targets it last computed (it runs
// on every change, so they are current).
MainRouterState_videoLoad :: proc(state: ^MainRouterState) -> common.VideoLoad {
	settings := state.video.settings
	load := common.VideoLoad {
		maxTotalKbps = settings.maxTotalKbps,
		measuredKbps = max(state.video.measuredKbps, 0),
	}
	for _, room in state.video.rooms {
		if len(room.streams) == 0 {
			continue
		}
		load.rooms += 1
		for stream in room.streams {
			switch stream.kind {
			case .Camera:
				load.cameraStreams += 1
			case .Screen:
				load.screenStreams += 1
			case .ScreenSound:
				// Only what it costs: it comes with a screen that is counted (S13).
				load.demandKbps += videoStreamEgressKbps(stream, stream.targetKbps)
				load.allocatedKbps += videoStreamEgressKbps(stream, stream.targetKbps)
				continue
			}
			viewers := videoForwardedViewers(stream)
			if viewers == 0 {
				load.pausedStreams += 1
				continue
			}
			load.viewers += viewers
			unscaled := max(stream.unscaledKbps, stream.targetKbps)
			load.demandKbps += videoStreamEgressKbps(stream, unscaled)
			load.allocatedKbps += videoStreamEgressKbps(stream, stream.targetKbps)
			if stream.targetKbps < unscaled {
				load.scaledStreams += 1
				limits := common.videoSettingsLimitsFor(settings, stream.kind)
				if stream.targetKbps <= common.videoKindMinKbps(stream.kind, limits) {
					load.floorStreams += 1
				}
			}
		}
	}
	return load
}

// ClientAdminVideoLoad: answered from the router's memory, so the admin check is the session's
// permissions (every bit only the admin role holds), which ServerAccountUpdated keeps current;
// an admin role taken away in SQL counts from the next sign-in, as for every permission the
// router reads.
MainRouterState_handleClientAdminVideoLoad :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated admin request")
		return
	}
	req: common.ClientAdminVideoLoadPayload
	if !routerDecode(payload, &req) {
		MainRouterState_sendProtocolError(pm, state, peerID, VIDEO_LOAD_INVALID_MESSAGE)
		return
	}
	if !(common.SERVER_PERMISSIONS_ALL <= session.permissions) {
		MainRouterState_sendAdminRequired(pm, state, peerID)
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		.ServerAdminVideoLoad,
		common.ServerAdminVideoLoadPayload{load = MainRouterState_videoLoad(state)},
	)
}

// Moves a session's video halves to the network thread right after its NetworkVoiceSessionOpen.
// send and receive are wiped here, and the local message copy after it is queued, so the queued
// message is the only copy until the VideoRelay takes it over (as for voice).
MainRouterState_sendVideoSessionOpen :: proc(
	pm: ^ProcessManager,
	peerID: u32,
	userID: int,
	sessionID: common.SessionID,
	send: ^common.ChannelSendState,
	receive: ^common.VideoReceiveState,
) {
	msg := NetworkVideoSessionOpen {
		peerId    = peerID,
		userId    = userID,
		sessionID = sessionID,
		send      = send^,
		receive   = receive^,
	}
	common.ChannelSendState_wipe(send)
	common.VideoReceiveState_wipe(receive)
	IPC_Server_send(&pm.config.networkContext, pm.config.networkEndpoint, msg)
	common.ChannelSendState_wipe(&msg.send)
	common.VideoReceiveState_wipe(&msg.receive)
}

// ── Helpers ───────────────────────────────────────────────────────

@(private = "file")
videoDefaultQuality :: proc(kind: common.VideoStreamKind) -> common.VideoQuality {
	switch kind { // V5
	case .Camera:
		return .Low
	case .Screen, .ScreenSound:
		return .Off
	}
	return .Off
}

// Why a stream of kind may not start, or ends, when an admin turned the kind off.
@(private = "file")
videoKindOffReason :: proc(kind: common.VideoStreamKind) -> string {
	switch kind {
	case .Camera:
		return VIDEO_REJECT_CAMERA_OFF
	case .Screen:
		return VIDEO_REJECT_SCREEN_OFF
	case .ScreenSound:
		return VIDEO_REJECT_SOUND_OFF
	}
	return VIDEO_REJECT_INVALID
}

// Why a start of kind is refused without the room's permission for it.
@(private = "file")
videoNoPermissionReason :: proc(kind: common.VideoStreamKind) -> string {
	switch kind {
	case .Camera:
		return VIDEO_REJECT_NO_CAMERA_PERMISSION
	case .Screen, .ScreenSound:
		return VIDEO_REJECT_NO_SCREEN_PERMISSION
	}
	return VIDEO_REJECT_INVALID
}

// Why a running stream of kind ends when its sender lost that permission.
@(private = "file")
videoLostPermissionReason :: proc(kind: common.VideoStreamKind) -> string {
	switch kind {
	case .Camera:
		return VIDEO_ENDED_NO_CAMERA_PERMISSION
	case .Screen, .ScreenSound:
		return VIDEO_ENDED_NO_SCREEN_PERMISSION
	}
	return VIDEO_REJECT_INVALID
}

@(private = "file")
videoTopLayer :: proc(stream: VideoStreamState) -> u8 {
	return u8(clamp(stream.temporalLayers, 1, common.VIDEO_TEMPORAL_LAYERS_MAX) - 1)
}

// The temporal layer the relay forwards to viewer: 0 at Low, its loss-chosen layer at Full.
@(private = "file")
videoViewerLayer :: proc(stream: VideoStreamState, viewer: VideoViewerState) -> u8 {
	if viewer.quality != .Full {
		return 0
	}
	return min(viewer.maxLayer, videoTopLayer(stream))
}

@(private = "file")
videoForwardedViewers :: proc(stream: VideoStreamState) -> int {
	count := 0
	for viewer in stream.viewers {
		if common.videoQualityForwards(viewer.quality) {
			count += 1
		}
	}
	return count
}

// What one viewer costs the server when a stream of kind sends kbps. A picture's headers are a
// hundredth of it and left out.
@(private = "file")
videoViewerEgressKbps :: proc(kind: common.VideoStreamKind, kbps: int) -> int {
	return kbps + common.VIDEO_SOUND_HEADERS_KBPS if kind == .ScreenSound else kbps
}

// What stream costs the server at kbps: once per viewer, plus the repairs a viewer's reported loss
// predicts (#223: of p lost, p is sent again, and p of that...). Without them the budget would be
// full of originals, and the relay, which never lets repairs exceed it, would send none.
@(private = "file")
videoStreamEgressKbps :: proc(stream: VideoStreamState, kbps: int) -> int {
	egress := 0
	each := videoViewerEgressKbps(stream.kind, kbps)
	for viewer in stream.viewers {
		if common.videoQualityForwards(viewer.quality) {
			loss := min(viewer.lossPercent, VIDEO_REPAIR_LOSS_PERCENT_MAX)
			egress += each * 100 / (100 - loss)
		}
	}
	return egress
}

// The relay's byte cap for stream: 1.5 x the target the sender was last told (design 4.3).
@(private = "file")
videoStreamMaxBytesPerSecond :: proc(stream: VideoStreamState) -> int {
	kbps := stream.sentTargetKbps if stream.sent else stream.targetKbps
	return max(kbps, 1) * 1000 / 8 * 3 / 2
}

@(private = "file")
videoParticipant :: proc(
	state: ^MainRouterState,
	roomID: int,
	peerID: u32,
) -> ^VoiceParticipantState {
	room, ok := &state.voiceRooms[roomID]
	if !ok {
		return nil
	}
	for &participant in room.participants {
		if participant.peerID == peerID {
			return &participant
		}
	}
	return nil
}

@(private = "file")
videoFindStream :: proc(
	room: ^VideoRoomState,
	senderUserID: int,
	kind: common.VideoStreamKind,
) -> (
	^VideoStreamState,
	int,
) {
	for &stream, index in room.streams {
		if stream.senderUserID == senderUserID && stream.kind == kind {
			return &stream, index
		}
	}
	return nil, -1
}

@(private = "file")
videoFindViewer :: proc(stream: ^VideoStreamState, peerID: u32) -> ^VideoViewerState {
	for &viewer in stream.viewers {
		if viewer.peerID == peerID {
			return &viewer
		}
	}
	return nil
}

@(private = "file")
videoAllocateSlot :: proc(state: ^MainRouterState) -> (slot: int, generation: u64, ok: bool) {
	for used, index in state.video.slotUsed {
		if !used {
			state.video.slotUsed[index] = true
			generation = state.video.nextGeneration
			state.video.nextGeneration += 1
			return index, generation, true
		}
	}
	return -1, 0, false
}

@(private = "file")
videoFreeSlot :: proc(state: ^MainRouterState, slot: int) {
	if slot >= 0 && slot < VIDEO_RELAY_STREAM_SLOTS {
		state.video.slotUsed[slot] = false
	}
}

// ── Messages ─────────────────────────────────────────────────────

MainRouterState_sendVideoStartRejected :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	roomID: int,
	kind: common.VideoStreamKind,
	reason: string,
) {
	state.video.stats.startsRejected += 1
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		.ServerVideoStartRejected,
		common.ServerVideoStartRejectedPayload{roomId = roomID, kind = kind, reason = reason},
	)
}

// roomID's complete stream list. The caller deletes payload.streams.
@(private = "file")
videoBuildStreams :: proc(room: VideoRoomState) -> common.ServerVideoStreamsPayload {
	payload := common.ServerVideoStreamsPayload {
		roomId  = room.roomID,
		streams = make([dynamic]common.VideoStreamInfo, 0, len(room.streams)),
	}
	for stream in room.streams {
		append(
			&payload.streams,
			common.VideoStreamInfo {
				userId = stream.senderUserID,
				kind = stream.kind,
				streamSessionId = stream.streamSessionID,
				codec = stream.codec,
				width = stream.width,
				height = stream.height,
				fps = stream.fps,
				startedAt = stream.startedAt,
				temporalLayers = stream.temporalLayers,
			},
		)
	}
	return payload
}

// Sends roomID's complete stream list to every session in its voice but skipPeerID.
@(private = "file")
videoBroadcastStreams :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	skipPeerID: u32,
) {
	room, ok := state.video.rooms[roomID]
	voiceRoom, voiceOK := state.voiceRooms[roomID]
	if !voiceOK {
		return
	}
	payload: common.ServerVideoStreamsPayload
	if ok {
		payload = videoBuildStreams(room)
	} else {
		payload = common.ServerVideoStreamsPayload {
			roomId = roomID,
		}
	}
	defer delete(payload.streams)
	for participant in voiceRoom.participants {
		if participant.peerID != skipPeerID {
			MainRouterState_sendPeerMessage(
				pm,
				state,
				participant.peerID,
				.ServerVideoStreams,
				payload,
			)
		}
	}
}

// A voice joiner's view of the room's video, right after its acknowledging
// ServerVoiceParticipants (and its voice keys). Rooms without streams send nothing.
MainRouterState_videoSendStreamsTo :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	roomID: int,
) {
	room, ok := state.video.rooms[roomID]
	if !ok || len(room.streams) == 0 || !MainRouterState_voicePeerIsInRoom(state, peerID, roomID) {
		return
	}
	payload := videoBuildStreams(room)
	defer delete(payload.streams)
	MainRouterState_sendPeerMessage(pm, state, peerID, .ServerVideoStreams, payload)
}

// Sends the network thread roomID's complete video route; a room without video state removes
// it there.
MainRouterState_videoSendRoute :: proc(pm: ^ProcessManager, state: ^MainRouterState, roomID: int) {
	route := NetworkVideoRoute {
		roomId       = roomID,
		maxTotalKbps = state.video.settings.maxTotalKbps,
	}
	room, ok := &state.video.rooms[roomID]
	voiceRoom, voiceOK := state.voiceRooms[roomID]
	if ok && voiceOK && len(room.streams) > 0 {
		route.encrypted = room.encrypted
		route.members = make([]u32, len(voiceRoom.participants))
		for participant, index in voiceRoom.participants {
			route.members[index] = participant.peerID
		}
		route.streams = make([]NetworkVideoRouteStream, len(room.streams))
		viewerCount := 0
		for stream, index in room.streams {
			route.streams[index] = NetworkVideoRouteStream {
				senderPeerId      = stream.senderPeerID,
				senderUserId      = stream.senderUserID,
				kind              = stream.kind,
				codec             = stream.codec,
				streamSessionId   = stream.streamSessionID,
				maxBytesPerSecond = videoStreamMaxBytesPerSecond(stream),
				statsSlot         = stream.statsSlot,
				statsGeneration   = stream.statsGeneration,
			}
			viewerCount += videoForwardedViewers(stream)
		}
		route.viewers = make([]NetworkVideoRouteViewer, viewerCount)
		next := 0
		for stream, index in room.streams {
			for viewer in stream.viewers {
				if common.videoQualityForwards(viewer.quality) {
					route.viewers[next] = NetworkVideoRouteViewer {
						stream           = index,
						peerId           = viewer.peerID,
						maxTemporalLayer = videoViewerLayer(stream, viewer),
					}
					next += 1
				}
			}
		}
	}
	if ok {
		room.routeDirty = false
	}
	state.video.stats.routesSent += 1
	IPC_Server_send(&pm.config.networkContext, pm.config.networkEndpoint, route)
}

// Sends the sender of stream a ServerVideoKeyframeRequest now, or marks one pending when the
// last one went out less than VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS ago (design 3). Returns
// whether one went out now.
@(private = "file")
videoRequestKeyframe :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	stream: ^VideoStreamState,
	now: time.Tick,
) -> bool {
	interval := common.VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS * time.Millisecond
	if stream.keyframeAsked && time.tick_diff(stream.lastKeyframeAt, now) < interval {
		stream.keyframePending = true
		state.video.pending = true
		return false
	}
	stream.keyframeAsked = true
	stream.lastKeyframeAt = now
	stream.keyframePending = false
	state.video.stats.keyframeRequestsForwarded += 1
	MainRouterState_sendPeerMessage(
		pm,
		state,
		stream.senderPeerID,
		.ServerVideoKeyframeRequest,
		common.ServerVideoKeyframeRequestPayload{roomId = roomID, kind = stream.kind},
	)
	return true
}

// Tells stream's sender its target and caps when they moved enough (design 4.3 step 5): the
// first time, when paused flips or the caps change, when the target moved by more than 10%, or
// when the budget's scaling lowered it at all (#238: senders that kept a target up to 10% above
// theirs together exceeded maxTotalKbps); at most once per VIDEO_BITRATE_MIN_INTERVAL_MS, a
// change inside it waits (bitratePending).
@(private = "file")
videoMaybeSendBitrate :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	room: ^VideoRoomState,
	stream: ^VideoStreamState,
	now: time.Tick,
) {
	limits := common.videoSettingsLimitsFor(state.video.settings, stream.kind)
	loweredByBudget :=
		stream.targetKbps < stream.unscaledKbps && stream.targetKbps < stream.sentTargetKbps
	changed :=
		!stream.sent ||
		stream.paused != stream.sentPaused ||
		limits != stream.sentLimits ||
		loweredByBudget ||
		abs(stream.targetKbps - stream.sentTargetKbps) * 10 > stream.sentTargetKbps
	if !changed {
		stream.bitratePending = false
		return
	}
	interval := common.VIDEO_BITRATE_MIN_INTERVAL_MS * time.Millisecond
	if stream.sent && time.tick_diff(stream.lastSentAt, now) < interval {
		stream.bitratePending = true
		state.video.pending = true
		return
	}
	if stream.sentTargetKbps != stream.targetKbps || !stream.sent {
		room.routeDirty = true // the relay's byte cap follows the target
	}
	stream.sent = true
	stream.sentTargetKbps = stream.targetKbps
	stream.sentPaused = stream.paused
	stream.sentLimits = limits
	stream.lastSentAt = now
	stream.bitratePending = false
	state.video.stats.bitrateUpdates += 1
	MainRouterState_sendPeerMessage(
		pm,
		state,
		stream.senderPeerID,
		.ServerVideoBitrate,
		common.ServerVideoBitratePayload {
			roomId = room.roomID,
			kind = stream.kind,
			targetKbps = stream.targetKbps,
			maxWidth = limits.maxWidth,
			maxHeight = limits.maxHeight,
			maxFps = limits.maxFps,
			paused = stream.paused,
		},
	)
}

// Tells stream's sender what the relay dropped of its datagrams (#232), from the counters the
// loss step just read, when a count rose since the sender last heard. Called once a second, so a
// sender whose datagrams all pass hears nothing and one that keeps losing them one message a
// second (common.VIDEO_DROPS_MIN_INTERVAL_MS).
@(private = "file")
videoMaybeSendDrops :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	stream: ^VideoStreamState,
) {
	counters := &stream.lastCounters
	if counters.streamDrops == stream.sentStreamDrops &&
	   counters.sessionDrops == stream.sentSessionDrops {
		return
	}
	stream.sentStreamDrops = counters.streamDrops
	stream.sentSessionDrops = counters.sessionDrops
	payload := common.ServerVideoDropsPayload {
		roomId          = roomID,
		kind            = stream.kind,
		streamSessionId = stream.streamSessionID,
	}
	defer common.ServerVideoDropsPayload_deinit(&payload)
	for reason in common.VideoDropReason {
		if count := counters.streamDrops[reason]; count > 0 {
			append(&payload.streamDrops, common.VideoDropCount{reason, int(count)})
		}
		if count := counters.sessionDrops[reason]; count > 0 {
			append(&payload.sessionDrops, common.VideoDropCount{reason, int(count)})
		}
	}
	state.video.stats.dropReportsSent += 1
	MainRouterState_sendPeerMessage(pm, state, stream.senderPeerID, .ServerVideoDrops, payload)
}

// ── The allocator (design 4.3) ───────────────────────────────────

// One second of stream's ingress from the relay's published counters, then the loss ceiling:
// above 5% lost over two seconds it falls by 15% of what the stream may send now, below 1% for
// five seconds it rises by 5%, each step starting the windows over. The ceiling is the loss's
// limit only: the admin's cap limits the target (MainRouterState_videoAllocate), so a cap
// lowered and raised again brings the target straight back (#212: it used to climb back 5% per
// five seconds, over a minute from half the cap).
@(private = "file")
videoUpdateLossCeiling :: proc(stream: ^VideoStreamState, limits: common.VideoKindLimits) {
	sample: VideoLossSample
	if counters, ok := VideoRelayStreamCounters_load(
		&videoRelayPublishedStreams[stream.statsSlot],
		stream.statsGeneration,
	); ok {
		if counters.fragmentsIn >= stream.lastCounters.fragmentsIn &&
		   counters.fragmentsLost >= stream.lastCounters.fragmentsLost {
			sample.received = counters.fragmentsIn - stream.lastCounters.fragmentsIn
			sample.lost = counters.fragmentsLost - stream.lastCounters.fragmentsLost
		}
		stream.lastCounters = counters
	}
	for index := VIDEO_LOSS_HISTORY_SECONDS - 1; index > 0; index -= 1 {
		stream.lossHistory[index] = stream.lossHistory[index - 1]
	}
	stream.lossHistory[0] = sample
	stream.lossSamples = min(stream.lossSamples + 1, VIDEO_LOSS_HISTORY_SECONDS)

	floor := common.videoKindMinKbps(stream.kind, limits)
	window :: proc(stream: ^VideoStreamState, seconds: int) -> (received: u64, lost: u64) {
		for index in 0 ..< seconds {
			received += stream.lossHistory[index].received
			lost += stream.lossHistory[index].lost
		}
		return
	}
	if stream.lossSamples >= VIDEO_LOSS_DECREASE_WINDOW_SECONDS {
		received, lost := window(stream, VIDEO_LOSS_DECREASE_WINDOW_SECONDS)
		total := received + lost
		if total > 0 && lost * 100 > total * VIDEO_LOSS_DECREASE_PERCENT {
			stream.ceilingKbps = max(floor, min(stream.ceilingKbps, limits.maxKbps) * 85 / 100)
			stream.lossSamples = 0
			return
		}
	}
	if stream.lossSamples >= VIDEO_LOSS_HISTORY_SECONDS {
		received, lost := window(stream, VIDEO_LOSS_HISTORY_SECONDS)
		total := received + lost
		if total > 0 && lost * 100 < total * VIDEO_LOSS_INCREASE_PERCENT {
			if stream.ceilingKbps < limits.maxKbps {
				stream.ceilingKbps = min(
					limits.maxKbps,
					max(stream.ceilingKbps + 1, stream.ceilingKbps * 105 / 100),
				)
			}
			stream.lossSamples = 0
		}
	}
}

// Computes every stream's target and pause and tells senders what moved, then sends the relay
// every route that changed. readCounters runs the once-a-second loss step first.
MainRouterState_videoAllocate :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
	readCounters := false,
) {
	settings := state.video.settings
	// Heap scratch: the router loop never frees the temporary allocator.
	active := make([dynamic]^VideoStreamState, 0, 8)
	defer delete(active)
	for _, &room in state.video.rooms {
		for &stream in room.streams {
			limits := common.videoSettingsLimitsFor(settings, stream.kind)
			floor := common.videoKindMinKbps(stream.kind, limits)
			if readCounters {
				videoUpdateLossCeiling(&stream, limits)
				videoMaybeSendDrops(pm, state, room.roomID, &stream)
			}
			stream.ceilingKbps = max(stream.ceilingKbps, floor)
			stream.targetKbps = clamp(stream.ceilingKbps, floor, limits.maxKbps)
			stream.unscaledKbps = stream.targetKbps
			stream.paused = videoForwardedViewers(stream) == 0
			if !stream.paused {
				append(&active, &stream)
			}
		}
	}

	// Step 3: scale every stream with viewers by one factor until egress, with the repairs its
	// viewers' loss predicts, fits, never below its floor; streams held at their floor leave the
	// rest of the budget to the others. Sound's target is its floor, so the first factor below 1
	// leaves it as it is, and the next one divides what is left among the pictures.
	if settings.maxTotalKbps > 0 {
		egress := 0
		for stream in active {
			egress += videoStreamEgressKbps(stream^, stream.targetKbps)
		}
		if egress > settings.maxTotalKbps {
			atFloor := make([]bool, len(active))
			defer delete(atFloor)
			factor := 1.0
			for _ in 0 ..= len(active) {
				fixedEgress, flexibleEgress := 0, 0
				for stream, index in active {
					if atFloor[index] {
						limits := common.videoSettingsLimitsFor(settings, stream.kind)
						floor := common.videoKindMinKbps(stream.kind, limits)
						fixedEgress += videoStreamEgressKbps(stream^, floor)
					} else {
						flexibleEgress += videoStreamEgressKbps(stream^, stream.targetKbps)
					}
				}
				if flexibleEgress == 0 {
					break
				}
				remaining := max(0, f64(settings.maxTotalKbps - fixedEgress))
				factor = min(1, remaining / f64(flexibleEgress))
				newlyFixed := false
				for stream, index in active {
					limits := common.videoSettingsLimitsFor(settings, stream.kind)
					floor := common.videoKindMinKbps(stream.kind, limits)
					if !atFloor[index] && f64(stream.targetKbps) * factor < f64(floor) {
						atFloor[index] = true
						newlyFixed = true
					}
				}
				if !newlyFixed {
					break
				}
			}
			for stream, index in active {
				limits := common.videoSettingsLimitsFor(settings, stream.kind)
				floor := common.videoKindMinKbps(stream.kind, limits)
				if atFloor[index] {
					stream.targetKbps = floor
				} else {
					stream.targetKbps = max(floor, int(f64(stream.targetKbps) * factor))
				}
			}
		}
	}

	state.video.pending = false
	for _, &room in state.video.rooms {
		for &stream in room.streams {
			videoMaybeSendBitrate(pm, state, &room, &stream, now)
			if stream.keyframePending {
				videoRequestKeyframe(pm, state, room.roomID, &stream, now)
			}
		}
	}
	MainRouterState_videoFlushRooms(pm, state)
}

// Sends every changed stream list and route, and drops rooms left without streams (after
// telling the relay).
MainRouterState_videoFlushRooms :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	empty := make([dynamic]int, 0, 1)
	defer delete(empty)
	dirtyRoutes := make([dynamic]int, 0, 1)
	defer delete(dirtyRoutes)
	for roomID, &room in state.video.rooms {
		if room.streamsDirty {
			room.streamsDirty = false
			videoBroadcastStreams(pm, state, roomID, 0)
		}
		if len(room.streams) == 0 {
			append(&empty, roomID)
		} else if room.routeDirty {
			append(&dirtyRoutes, roomID)
		}
	}
	for roomID in dirtyRoutes {
		MainRouterState_videoSendRoute(pm, state, roomID)
	}
	for roomID in empty {
		if room, ok := &state.video.rooms[roomID]; ok {
			VideoRoomState_deinit(room)
			delete_key(&state.video.rooms, roomID)
		}
		MainRouterState_videoSendRoute(pm, state, roomID)
	}
}

// Called by the main loop every pass: once a second the allocator with the relay's counters,
// and in between the bitrate updates and keyframe requests that waited for their rate limit.
MainRouterState_videoTick :: proc(pm: ^ProcessManager, state: ^MainRouterState, now: time.Tick) {
	if time.tick_diff(state.video.lastAllocateAt, now) >= VIDEO_ALLOCATOR_INTERVAL {
		state.video.lastAllocateAt = now
		MainRouterState_videoMeasureEgress(
			state,
			VideoRelayStats_load(&videoRelayPublishedStats).bytesOut,
			now,
		)
		// A failed startup load (the database restarted) is asked again once a second.
		if !state.video.settingsLoaded &&
		   !state.video.loadPending &&
		   !state.databaseDisconnected {
			MainRouterState_videoLoadSettings(pm, state)
		}
		if len(state.video.rooms) > 0 {
			MainRouterState_videoAllocate(pm, state, now, readCounters = true)
		}
		return
	}
	if !state.video.pending {
		return
	}
	state.video.pending = false
	for _, &room in state.video.rooms {
		for &stream in room.streams {
			if stream.bitratePending {
				videoMaybeSendBitrate(pm, state, &room, &stream, now)
			}
			if stream.keyframePending {
				videoRequestKeyframe(pm, state, room.roomID, &stream, now)
			}
		}
	}
	MainRouterState_videoFlushRooms(pm, state)
}

// ── Ending streams ───────────────────────────────────────────────

// Ends room.streams[index], and the sound of a screen before it. The sender hears
// ServerVideoStreamEnded{reason} of each when notify is set and it is still connected; the room's
// stream list and route go out at the next flush.
//
// A caller that goes through room.streams may go on at index: the list keeps the order of the
// starts and a sound starts after its screen, so nothing before index goes.
@(private = "file")
videoEndStreamAt :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	room: ^VideoRoomState,
	index: int,
	reason: string,
	notify: bool,
) {
	stream := room.streams[index]
	if stream.kind == .Screen {
		if _, sound := videoFindStream(room, stream.senderUserID, .ScreenSound); sound >= 0 {
			assert(sound > index, "a screen's sound starts after it")
			videoEndStreamAt(pm, state, room, sound, reason, notify)
		}
	}
	if notify {
		MainRouterState_sendPeerMessage(
			pm,
			state,
			stream.senderPeerID,
			.ServerVideoStreamEnded,
			common.ServerVideoStreamEndedPayload {
				roomId = room.roomID,
				kind = stream.kind,
				reason = reason,
			},
		)
	}
	videoFreeSlot(state, stream.statsSlot)
	delete(stream.viewers)
	ordered_remove(&room.streams, index)
	room.routeDirty = true
	room.streamsDirty = true
	state.video.stats.streamsEnded += 1
}

// Ends every stream peerID sends, telling it why. The stream list and route go out when the
// caller's voice change runs MainRouterState_videoRoomSync (or MainRouterState_videoFinish).
MainRouterState_videoEndPeerStreams :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	reason: string,
) {
	roomID, inVoice := state.peerVoiceRoom[peerID]
	if !inVoice {
		return
	}
	room, ok := &state.video.rooms[roomID]
	if !ok {
		return
	}
	for index := 0; index < len(room.streams); index += 1 {
		if room.streams[index].senderPeerID == peerID {
			videoEndStreamAt(pm, state, room, index, reason, true)
			index -= 1
		}
	}
}

// Ends every stream userID's sessions send in roomID (a member removal), telling them why.
MainRouterState_videoEndUserStreams :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	userID: int,
	reason: string,
) {
	room, ok := &state.video.rooms[roomID]
	if !ok {
		return
	}
	for index := 0; index < len(room.streams); index += 1 {
		if room.streams[index].senderUserID == userID {
			videoEndStreamAt(pm, state, room, index, reason, true)
			index -= 1
		}
	}
}

// A moderator stopped userID's video (#230): ends what every session of it sends, in every room,
// telling each why, and refuses it new streams for VIDEO_STOP_BLOCK from now. reason may be "".
MainRouterState_videoStopUser :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	reason: string,
) {
	now := MainRouterState_videoNow(state)
	// Collected first: the map cannot lose entries while it is read. This stop replaces an earlier
	// one of the same account, reason and all.
	over := make([dynamic]int, 0, 4)
	defer delete(over)
	for stoppedID, stop in state.video.stops {
		if stoppedID == userID || time.tick_diff(now, stop.until) <= 0 {
			append(&over, stoppedID)
		}
	}
	for stoppedID in over {
		_, stop := delete_key(&state.video.stops, stoppedID)
		delete(stop.reason)
	}
	state.video.stops[userID] = VideoStop {
		until  = time.tick_add(now, VIDEO_STOP_BLOCK),
		reason = strings.clone(reason),
	}
	text := videoStopText(common.VIDEO_STOP_BLOCK_MINUTES, reason)
	defer delete(text)
	// An account is in one room's voice, but nothing here depends on that.
	for roomID in state.video.rooms {
		MainRouterState_videoEndUserStreams(pm, state, roomID, userID, text)
	}
	MainRouterState_videoAllocate(pm, state, now)
}

// The minutes until userID may share again after a moderator's stop, rounded up, and the stop's
// reason (borrowed); 0 when it may.
@(private = "file")
MainRouterState_videoBlockedMinutes :: proc(
	state: ^MainRouterState,
	userID: int,
) -> (
	minutes: int,
	reason: string,
) {
	stop, stopped := state.video.stops[userID]
	if !stopped {
		return 0, ""
	}
	left := time.tick_diff(MainRouterState_videoNow(state), stop.until)
	if left <= 0 {
		return 0, ""
	}
	return int((left + time.Minute - 1) / time.Minute), stop.reason
}

// What a stopped sender reads. The reason comes last, so that however long it is, and whatever it
// says, the sentences before it are whole. Heap allocated; the caller frees it.
@(private = "file")
videoStopText :: proc(minutes: int, reason: string) -> string {
	// The router loop never frees the temporary allocator, which nameInText uses.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return fmt.aprintf(
		"%s %d %s.%s%s",
		VIDEO_STOPPED_BY_MODERATOR,
		minutes,
		minutes == 1 ? "minute" : "minutes",
		len(reason) > 0 ? " Reason: " : "",
		common.nameInText(reason),
	)
}

// Ends every stream in roomID, telling each sender why (a text-only edit).
MainRouterState_videoEndRoomStreams :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	reason: string,
) {
	room, ok := &state.video.rooms[roomID]
	if !ok {
		return
	}
	for len(room.streams) > 0 {
		videoEndStreamAt(pm, state, room, 0, reason, true)
	}
}

// roomID was deleted: every sender is told why, and the room's video state and route go.
// Nobody gets a stream list, because the room is gone.
MainRouterState_videoEvictRoom :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	reason: string,
) {
	room, ok := &state.video.rooms[roomID]
	if !ok {
		return
	}
	for len(room.streams) > 0 {
		videoEndStreamAt(pm, state, room, 0, reason, true)
	}
	VideoRoomState_deinit(room)
	delete_key(&state.video.rooms, roomID)
	MainRouterState_videoSendRoute(pm, state, roomID)
	MainRouterState_videoAllocate(pm, state, MainRouterState_videoNow(state))
}

// roomID's voice participants changed (MainRouterState_voiceRoomChanged): streams whose sender
// left voice end (its session, unless it is skipPeerID, which is going away, hears "You left
// voice"), viewers follow the participants (a new one gets each stream at its kind's default
// quality, and a camera asks its sender for a keyframe), and the lists, the route and the
// allocator follow. skipPeerID is sent nothing.
MainRouterState_videoRoomSync :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	skipPeerID: u32 = 0,
) {
	room, ok := &state.video.rooms[roomID]
	if !ok {
		return
	}
	voiceRoom, voiceOK := state.voiceRooms[roomID]
	for index := 0; index < len(room.streams); index += 1 {
		sender := room.streams[index].senderPeerID
		if !voiceOK || !VoiceRoomState_hasParticipant(voiceRoom, sender) {
			videoEndStreamAt(
				pm,
				state,
				room,
				index,
				VIDEO_ENDED_LEFT_VOICE,
				sender != skipPeerID,
			)
			index -= 1
		}
	}
	now := MainRouterState_videoNow(state)
	if voiceOK {
		room.encrypted = voiceRoom.encrypted
		for &stream in room.streams {
			for index := 0; index < len(stream.viewers); index += 1 {
				if !VoiceRoomState_hasParticipant(voiceRoom, stream.viewers[index].peerID) {
					ordered_remove(&stream.viewers, index)
					index -= 1
					room.routeDirty = true
				}
			}
			for participant in voiceRoom.participants {
				if participant.peerID == stream.senderPeerID ||
				   videoFindViewer(&stream, participant.peerID) != nil {
					continue
				}
				quality := videoDefaultQuality(stream.kind)
				append(
					&stream.viewers,
					VideoViewerState {
						peerID = participant.peerID,
						quality = quality,
						maxLayer = videoTopLayer(stream),
					},
				)
				room.routeDirty = true
				if common.videoQualityForwards(quality) {
					videoRequestKeyframe(pm, state, roomID, &stream, now)
				}
			}
		}
	}
	if room.streamsDirty {
		room.streamsDirty = false
		videoBroadcastStreams(pm, state, roomID, skipPeerID)
	}
	if room.routeDirty {
		MainRouterState_videoAllocate(pm, state, now)
	}
}

// Protocol 24 grants changed for roomID's participants
// (MainRouterState_voiceUpdateSpeakPermissions): a sender without its kind's room bit loses that
// stream (V21).
MainRouterState_videoCheckPermissions :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
) {
	room, ok := &state.video.rooms[roomID]
	if !ok {
		return
	}
	ended := false
	for index := 0; index < len(room.streams); index += 1 {
		stream := room.streams[index]
		participant := videoParticipant(state, roomID, stream.senderPeerID)
		if participant == nil {
			continue // the voice change that removed it ends the stream
		}
		if common.videoStreamKindPermission(stream.kind) not_in participant.permissions {
			reason := videoLostPermissionReason(stream.kind)
			videoEndStreamAt(pm, state, room, index, reason, true)
			index -= 1
			ended = true
		}
	}
	if ended {
		MainRouterState_videoAllocate(pm, state, MainRouterState_videoNow(state))
	}
}

// ── Client messages ──────────────────────────────────────────────

// ClientVideoStart: the checks of design 1 step 2, in its order, then the stream joins the
// route (replacing the session's earlier stream of the same kind, if any, and with a screen its
// sound). Sound needs the session's screen in the same room, and the stream limits leave it out.
MainRouterState_handleClientVideoStart :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVideoStartPayload
	// Fixed-size byte fields decode through CBOR's temporary allocator, so it is the heap here.
	if !routerDecode(payload, &req) {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientVideoStart payload")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendVideoStartRejected(
			pm,
			state,
			peerID,
			req.roomId,
			req.kind,
			VIDEO_REJECT_NOT_AUTHENTICATED,
		)
		return
	}
	reject :: proc(
		pm: ^ProcessManager,
		state: ^MainRouterState,
		peerID: u32,
		req: common.ClientVideoStartPayload,
		reason: string,
	) {
		MainRouterState_sendVideoStartRejected(pm, state, peerID, req.roomId, req.kind, reason)
	}
	if !common.videoStartPayloadIsValid(req) {
		reject(pm, state, peerID, req, VIDEO_REJECT_INVALID)
		return
	}
	roomID := req.roomId
	participant := videoParticipant(state, roomID, peerID)
	if !MainRouterState_voicePeerIsInRoom(state, peerID, roomID) || participant == nil {
		reject(pm, state, peerID, req, VIDEO_REJECT_NOT_IN_VOICE)
		return
	}
	voiceRoom := state.voiceRooms[roomID]
	if !common.roomTypeAllowsVoice(voiceRoom.roomType) {
		reject(pm, state, peerID, req, VIDEO_REJECT_TEXT_ONLY)
		return
	}
	if !pm.config.videoEnabled {
		reject(pm, state, peerID, req, VIDEO_REJECT_DISABLED)
		return
	}
	settings := state.video.settings
	if !common.videoSettingsKindEnabled(settings, req.kind) {
		reject(pm, state, peerID, req, videoKindOffReason(req.kind))
		return
	}
	if common.videoStreamKindPermission(req.kind) not_in participant.permissions {
		reject(pm, state, peerID, req, videoNoPermissionReason(req.kind))
		return
	}
	userID := session.authenticatedUserID
	if minutes, why := MainRouterState_videoBlockedMinutes(state, userID); minutes > 0 {
		text := videoStopText(minutes, why)
		defer delete(text)
		reject(pm, state, peerID, req, text)
		return
	}

	isSound := req.kind == .ScreenSound
	if isSound {
		screen: ^VideoStreamState
		if room, roomOK := &state.video.rooms[roomID]; roomOK {
			screen, _ = videoFindStream(room, userID, .Screen)
		}
		if screen == nil || screen.senderPeerID != peerID {
			reject(pm, state, peerID, req, VIDEO_REJECT_NO_SCREEN)
			return
		}
	}

	// Counts and the bandwidth floor leave out what this start replaces.
	roomCount, serverCount, floorEgress := 0, 0, 0
	for otherRoomID, room in state.video.rooms {
		for stream in room.streams {
			if otherRoomID == roomID &&
			   stream.senderUserID == userID &&
			   (stream.kind == req.kind ||
					   req.kind == .Screen && stream.kind == .ScreenSound) {
				continue
			}
			if stream.kind != .ScreenSound {
				serverCount += 1
				if otherRoomID == roomID {
					roomCount += 1
				}
			}
			limits := common.videoSettingsLimitsFor(settings, stream.kind)
			floor := common.videoKindMinKbps(stream.kind, limits)
			floorEgress +=
				videoViewerEgressKbps(stream.kind, floor) * videoForwardedViewers(stream)
		}
	}
	if !isSound && roomCount >= settings.maxStreamsPerRoom {
		reject(pm, state, peerID, req, VIDEO_REJECT_ROOM_FULL)
		return
	}
	if !isSound && serverCount >= settings.maxStreamsPerServer {
		reject(pm, state, peerID, req, VIDEO_REJECT_SERVER_FULL)
		return
	}
	limits := common.videoSettingsLimitsFor(settings, req.kind)
	floor := videoViewerEgressKbps(req.kind, common.videoKindMinKbps(req.kind, limits))
	if settings.maxTotalKbps > 0 &&
	   floorEgress + floor * (len(voiceRoom.participants) - 1) > settings.maxTotalKbps {
		reject(pm, state, peerID, req, VIDEO_REJECT_BANDWIDTH)
		return
	}
	slot, generation, slotOK := videoAllocateSlot(state)
	if !slotOK {
		reject(pm, state, peerID, req, VIDEO_REJECT_UNAVAILABLE)
		return
	}

	if roomID not_in state.video.rooms {
		state.video.rooms[roomID] = VideoRoomState {
			roomID = roomID,
		}
	}
	room := &state.video.rooms[roomID]
	room.encrypted = voiceRoom.encrypted
	if _, index := videoFindStream(room, userID, req.kind); index >= 0 {
		videoEndStreamAt(pm, state, room, index, "", false)
	}
	width, height := common.videoClampSize(req.width, req.height, limits.maxWidth, limits.maxHeight)
	stream := VideoStreamState {
		senderPeerID    = peerID,
		senderUserID    = userID,
		kind            = req.kind,
		streamSessionID = req.streamSessionId,
		codec           = req.codec,
		requestedWidth  = req.width,
		requestedHeight = req.height,
		requestedFps    = req.fps,
		width           = width,
		height          = height,
		fps             = min(req.fps, limits.maxFps),
		temporalLayers  = req.temporalLayers,
		startedAt       = time.time_to_unix_nano(time.now()) / 1_000_000,
		statsSlot       = slot,
		statsGeneration = generation,
		ceilingKbps     = limits.maxKbps,
		targetKbps      = limits.maxKbps,
		viewers         = make([dynamic]VideoViewerState, 0, len(voiceRoom.participants)),
	}
	quality := videoDefaultQuality(req.kind)
	for other in voiceRoom.participants {
		if other.peerID != peerID {
			append(
				&stream.viewers,
				VideoViewerState {
					peerID = other.peerID,
					quality = quality,
					maxLayer = videoTopLayer(stream),
				},
			)
		}
	}
	append(&room.streams, stream)
	room.routeDirty = true
	room.streamsDirty = true
	state.video.stats.streamsStarted += 1
	// The sender starts a picture with a keyframe, so no request is needed now. The allocator tells
	// it its first target (and the clamped caps) and sends the route, then the stream list goes to
	// every participant.
	MainRouterState_videoAllocate(pm, state, MainRouterState_videoNow(state))
}

// ClientVideoStop: ends this session's stream of kind in roomId. Nothing to stop is a no-op;
// the client may race a server-side end.
MainRouterState_handleClientVideoStop :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVideoStopPayload
	if !routerDecode(payload, &req) {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientVideoStop payload")
		return
	}
	room, ok := &state.video.rooms[req.roomId]
	if !ok || !common.videoStreamKindIsKnown(req.kind) {
		return
	}
	for index := 0; index < len(room.streams); index += 1 {
		if room.streams[index].senderPeerID == peerID && room.streams[index].kind == req.kind {
			videoEndStreamAt(pm, state, room, index, "", false)
			MainRouterState_videoAllocate(pm, state, MainRouterState_videoNow(state))
			return
		}
	}
}

// ClientVideoSubscribe: the quality this session wants of a stream in the room whose voice it
// is in. A stream that is gone (a race with its end) or the session's own is ignored. Starting
// to forward (from Off or Paused to Low or Full) asks the sender of a picture for a keyframe, and
// the relay holds the viewer back until one begins.
MainRouterState_handleClientVideoSubscribe :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVideoSubscribePayload
	if !routerDecode(payload, &req) || !common.videoQualityIsValidFor(req.kind, req.quality) {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientVideoSubscribe payload")
		return
	}
	if !MainRouterState_voicePeerIsInRoom(state, peerID, req.roomId) {
		return
	}
	room, ok := &state.video.rooms[req.roomId]
	if !ok {
		return
	}
	stream, _ := videoFindStream(room, req.userId, req.kind)
	if stream == nil || stream.senderPeerID == peerID {
		return
	}
	viewer := videoFindViewer(stream, peerID)
	if viewer == nil || viewer.quality == req.quality {
		return
	}
	starting :=
		!common.videoQualityForwards(viewer.quality) && common.videoQualityForwards(req.quality)
	before := videoViewerLayer(stream^, viewer^)
	wasForwarding := common.videoQualityForwards(viewer.quality)
	viewer.quality = req.quality
	if starting {
		viewer.maxLayer = videoTopLayer(stream^)
		viewer.goodMs = 0
		viewer.reportCount = 0
		viewer.lossPercent = 0
	}
	if starting ||
	   wasForwarding != common.videoQualityForwards(req.quality) ||
	   before != videoViewerLayer(stream^, viewer^) {
		room.routeDirty = true
	}
	now := MainRouterState_videoNow(state)
	if starting && stream.kind != .ScreenSound {
		videoRequestKeyframe(pm, state, req.roomId, stream, now)
	}
	MainRouterState_videoAllocate(pm, state, now)
}

// ClientVideoKeyframeRequest: a viewer lost a base-layer frame or its decoder failed. Passed
// to the sender as ServerVideoKeyframeRequest, at most once per stream per 500 ms (one waits
// when it comes sooner); each viewer session may ask VIDEO_KEYFRAME_REQUESTS_PER_SECOND times a
// second and the rest are dropped. Sound has no keyframes, so asking for one is invalid.
MainRouterState_handleClientVideoKeyframeRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVideoKeyframeRequestPayload
	if !routerDecode(payload, &req) ||
	   !common.videoStreamKindIsKnown(req.kind) ||
	   req.kind == .ScreenSound {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			"Invalid ClientVideoKeyframeRequest payload",
		)
		return
	}
	participant := videoParticipant(state, req.roomId, peerID)
	room, ok := &state.video.rooms[req.roomId]
	if participant == nil || !ok || !MainRouterState_voicePeerIsInRoom(state, peerID, req.roomId) {
		return
	}
	stream, _ := videoFindStream(room, req.userId, req.kind)
	if stream == nil || stream.senderPeerID == peerID {
		return
	}
	now := MainRouterState_videoNow(state)
	limits := &participant.video
	if time.tick_diff(limits.keyframeWindowStart, now) >= time.Second ||
	   limits.keyframeCount == 0 {
		limits.keyframeWindowStart = now
		limits.keyframeCount = 0
	}
	if limits.keyframeCount >= common.VIDEO_KEYFRAME_REQUESTS_PER_SECOND {
		state.video.stats.keyframeRequestsDropped += 1
		return
	}
	limits.keyframeCount += 1
	if !videoRequestKeyframe(pm, state, req.roomId, stream, now) {
		state.video.stats.keyframeRequestsDropped += 1
	}
}

// ClientVideoReceiverReport: what this viewer received of each stream over the last interval
// (design 4.4). At most one a second per session counts; each entry moves that viewer's
// temporal layer (videoViewerTakeReport).
//
// Lost means fragments the network lost, before any repair (#223), so that repairs never hide a
// bad link and high loss still lowers what is sent over it. Their share is also what the
// allocator plans for repairs. Frames that stayed lost are only a statistic: when repairs fail
// at a loss below the threshold, a long round trip is the reason, and that sends no less with a
// layer fewer. The relay hears only layer changes.
MainRouterState_handleClientVideoReceiverReport :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVideoReceiverReportPayload
	defer common.ClientVideoReceiverReportPayload_deinit(&req)
	valid := routerDecode(payload, &req)
	valid = valid && len(req.entries) <= common.VIDEO_RECEIVER_REPORT_ENTRIES_MAX
	for entry in req.entries {
		counts := [?]int {
			entry.framesComplete,
			entry.framesLost,
			entry.fragmentsReceived,
			entry.fragmentsLost,
		}
		for count in counts {
			valid = valid && count >= 0 && count <= VIDEO_RECEIVER_REPORT_COUNT_LIMIT
		}
		valid =
			valid &&
			common.videoStreamKindIsKnown(entry.kind) &&
			entry.intervalMs > 0 &&
			entry.intervalMs <= VIDEO_RECEIVER_REPORT_INTERVAL_LIMIT_MS
	}
	if !valid {
		MainRouterState_sendProtocolError(pm, state, peerID, VIDEO_RECEIVER_REPORT_INVALID_MESSAGE)
		return
	}
	participant := videoParticipant(state, req.roomId, peerID)
	room, ok := &state.video.rooms[req.roomId]
	if participant == nil || !ok || !MainRouterState_voicePeerIsInRoom(state, peerID, req.roomId) {
		return
	}
	now := MainRouterState_videoNow(state)
	minimum := common.VIDEO_RECEIVER_REPORT_MIN_INTERVAL_MS * time.Millisecond
	if participant.video.hasReport &&
	   time.tick_diff(participant.video.lastReportAt, now) < minimum {
		state.video.stats.reportsIgnored += 1
		return
	}
	participant.video.hasReport = true
	participant.video.lastReportAt = now

	for entry in req.entries {
		stream, _ := videoFindStream(room, entry.userId, entry.kind)
		if stream == nil {
			continue
		}
		viewer := videoFindViewer(stream, peerID)
		if viewer == nil || entry.fragmentsReceived + entry.fragmentsLost == 0 {
			continue
		}
		before := videoViewerLayer(stream^, viewer^)
		videoViewerTakeReport(viewer, entry, videoTopLayer(stream^))
		if before != videoViewerLayer(stream^, viewer^) {
			room.routeDirty = true
		}
	}
	if room.routeDirty {
		MainRouterState_videoSendRoute(pm, state, req.roomId)
	}
}

// Counts one report of viewer's and moves its layer when the loss says so (design 4.4).
@(private = "file")
videoViewerTakeReport :: proc(
	viewer: ^VideoViewerState,
	entry: common.VideoReceiverReportEntry,
	top: u8,
) {
	viewer.lossReports[viewer.reportCount % VIDEO_LAYER_LOSS_REPORTS] = {
		received = u64(entry.fragmentsReceived),
		lost     = u64(entry.fragmentsLost),
	}
	viewer.reportCount += 1
	total: VideoLossSample
	for sample in viewer.lossReports[:min(viewer.reportCount, VIDEO_LAYER_LOSS_REPORTS)] {
		total.received += sample.received
		total.lost += sample.lost
	}
	fragments := max(total.received + total.lost, 1)
	viewer.lossPercent = int(total.lost * 100 / fragments)

	switch {
	case total.lost * 100 > fragments * VIDEO_LAYER_DOWN_LOSS_PERCENT:
		viewer.goodMs = 0
		if viewer.reportCount >= VIDEO_LAYER_DOWN_AFTER_REPORTS && viewer.maxLayer > 0 {
			viewer.maxLayer -= 1
			// What was lost with the layer says nothing about the link without it.
			viewer.reportCount = 0
		}
	case total.lost * 100 < fragments * VIDEO_LAYER_UP_LOSS_PERCENT:
		viewer.goodMs += min(entry.intervalMs, VIDEO_LAYER_REPORT_INTERVAL_MAX_MS)
		if viewer.goodMs >= VIDEO_LAYER_UP_AFTER_MS {
			viewer.goodMs = 0
			if viewer.maxLayer < top {
				viewer.maxLayer += 1
				viewer.reportCount = 0
			}
		}
	case:
		viewer.goodMs = 0
	}
}

// ── Settings ─────────────────────────────────────────────────────

// The startup load (V20). Until it answers every sign-in gets V12's defaults; the database
// worker answers it before any sign-in queued after it. Asked again once a lost database
// connection is back (#276), when a change may have been saved without its answer.
MainRouterState_videoLoadSettings :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	state.video.loadPending = true
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		common.DatabaseVideoSettingsRequest{},
		PendingDBRequest{requestType = .LoadVideoSettings},
	)
}

MainRouterState_handleLoadVideoSettingsResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	response: common.DatabaseQueryResponse,
) {
	state.video.loadPending = false
	loaded, loadedOK := response.result.(common.DatabaseVideoSettingsResult)
	if !response.success || !loadedOK {
		fmt.printfln("[Main] Could not load the video settings: %s", response.message)
		return
	}
	state.video.settingsLoaded = true
	if !loaded.found || !common.videoSettingsAreValid(loaded.settings) {
		return // keep the defaults
	}
	// Every session there is was told the settings it replaces; at start there is none.
	if loaded.settings != state.video.settings {
		MainRouterState_videoApplySettings(pm, state, loaded.settings)
	}
}

// ClientAdminSetVideoSettings: the shape is checked here, the admin in the statement.
MainRouterState_handleClientAdminSetVideoSettings :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		"Unauthenticated admin request",
	)
	if !ok {
		return
	}
	req: common.ClientAdminSetVideoSettingsPayload
	if !routerDecode(payload, &req) || !common.videoSettingsAreValid(req.settings) {
		MainRouterState_sendProtocolError(pm, state, peerID, VIDEO_SETTINGS_INVALID_MESSAGE)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseVideoSettingsRequest {
			set = true,
			actorUserId = userID,
			settings = req.settings,
		},
		PendingDBRequest{requestType = .VideoSettings},
	)
}

MainRouterState_handleVideoSettingsResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseVideoSettingsResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if !result.allowed {
		MainRouterState_sendAdminRequired(pm, state, request.peerID)
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerAdminActionResult,
		common.ServerAdminActionResultPayload {
			action = .SetVideoSettings,
			message = "Saved the video settings" if result.changed else "Kept the video settings",
		},
	)
	if !result.changed || !result.found {
		return
	}
	MainRouterState_videoApplySettings(pm, state, result.settings)
}

// Takes new settings (V21) and tells every authenticated session: a kind turned off ends its
// streams (screens with their sound, and sound alone), a stream larger than its kind's new caps is
// listed at the clamped size, and the allocator sends running senders their new targets and caps.
// Lower stream limits refuse only new starts.
MainRouterState_videoApplySettings :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	settings: common.VideoSettings,
) {
	budgetChanged := settings.maxTotalKbps != state.video.settings.maxTotalKbps
	state.video.settings = settings
	for recipientPeerID, recipientSession in state.peerSessions {
		if recipientSession.isAuthenticated {
			MainRouterState_sendPeerMessage(
				pm,
				state,
				recipientPeerID,
				.ServerVideoSettings,
				common.ServerVideoSettingsPayload{settings = settings},
			)
		}
	}
	for _, &room in state.video.rooms {
		if budgetChanged {
			room.routeDirty = true // the relay holds repairs to it
		}
		for index := 0; index < len(room.streams); index += 1 {
			stream := &room.streams[index]
			if !common.videoSettingsKindEnabled(settings, stream.kind) {
				reason := videoKindOffReason(stream.kind)
				videoEndStreamAt(pm, state, &room, index, reason, true)
				index -= 1
				continue
			}
			limits := common.videoSettingsLimitsFor(settings, stream.kind)
			width, height := common.videoClampSize(
				stream.requestedWidth,
				stream.requestedHeight,
				limits.maxWidth,
				limits.maxHeight,
			)
			fps := min(stream.requestedFps, limits.maxFps)
			if width != stream.width || height != stream.height || fps != stream.fps {
				stream.width = width
				stream.height = height
				stream.fps = fps
				room.streamsDirty = true
			}
		}
	}
	MainRouterState_videoAllocate(pm, state, MainRouterState_videoNow(state))
}
