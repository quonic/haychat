package common

// Video and screen sharing control messages (protocol 36, #89,
// docs/plan/2026-11-29-video-and-screen-sharing.md 1-4). CBOR on the control channel like every
// other payload; the frames themselves are binary fragments on ENet channel 3 (video_wire.odin),
// sealed end to end in encrypted rooms (video_e2ee.odin).
//
// Live since V-B (#205, still protocol 36: the wire did not change): the server's router
// (server/video.odin) handles every client message here and sends the server ones, and its
// network thread relays the fragments (server/video_relay.odin). ServerAuthSuccess.video carries
// the stored settings (server_settings, migrations 20 and 39).
//
// A stream is (roomId, sender, kind): at most one camera, one screen and one screen sound stream
// per sender, and only voice participants send or watch (V9).
//
// The sound of a shared screen (ScreenSound, protocol 61, #226,
// docs/plan/2027-01-02-shared-sound.md) uses these messages as they are. Where they speak of a
// size, a frame rate or layers, sound has width, height and fps 0 and one layer, and a viewer asks
// for it at Off or Full only.

// What a viewer wants of one stream (design 3). The value is the wire's; pinned in
// protocol_test.odin.
VideoQuality :: enum u8 {
	Off    = 0, // never asked for, or stopped watching
	Paused = 1, // asked for, but not drawn right now (V11): nothing is forwarded
	Low    = 2, // the base temporal layer only, for small tiles
	Full   = 3, // every layer the viewer's loss allows
}

// One stream kind's caps (design 4.1).
VideoKindLimits :: struct {
	maxKbps:   int,
	maxWidth:  int,
	maxHeight: int,
	maxFps:    int,
}

// The server's video settings (design 4.1, V4, V12): admins change them with
// ClientAdminSetVideoSettings, and every session hears of them in ServerAuthSuccess.video and
// ServerVideoSettings.
VideoSettings :: struct {
	cameraEnabled:       bool,
	screenEnabled:       bool,
	maxStreamsPerRoom:   int, // 0 means no stream may start
	maxStreamsPerServer: int, // 0 means no stream may start
	maxTotalKbps:        int, // video egress budget for the whole server; 0 means no limit
	camera:              VideoKindLimits,
	screen:              VideoKindLimits,
	// Protocol 61 (#226): whether the sound of a shared screen may be sent, and its bitrate.
	screenSoundEnabled:  bool,
	screenSoundMaxKbps:  int,
}

// V12's defaults, what a new server starts with.
VIDEO_SETTINGS_DEFAULT :: VideoSettings {
	cameraEnabled = true,
	screenEnabled = true,
	maxStreamsPerRoom = 10,
	maxStreamsPerServer = 32,
	maxTotalKbps = 100_000,
	camera = VideoKindLimits{maxKbps = 1500, maxWidth = 1280, maxHeight = 720, maxFps = 30},
	screen = VideoKindLimits{maxKbps = 3000, maxWidth = 1920, maxHeight = 1080, maxFps = 30},
	screenSoundEnabled = true,
	screenSoundMaxKbps = 128,
}

// What the relay accepts from one session, all its streams together (protocol 41, #231: the
// server's HAYCHAT_VIDEO_MAX_PACKETS_PER_SECOND and HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION, both over
// whole datagrams with a burst of one second's worth). It drops what goes beyond them, so
// senders pace below them. Fixed while the server runs; ServerAuthSuccess.videoSession.
VideoSessionLimits :: struct {
	maxPacketsPerSecond: int,
	maxKbps:             int,
}

// The bounds the settings' CHECK constraints will hold (design 4.1). Each range is inclusive.
VIDEO_SETTINGS_STREAMS_MAX :: 1000
VIDEO_SETTINGS_TOTAL_KBPS_MAX :: 10_000_000
VIDEO_SETTINGS_STREAM_KBPS_MIN :: 100
VIDEO_SETTINGS_STREAM_KBPS_MAX :: 50_000
VIDEO_SETTINGS_WIDTH_MIN :: 160
VIDEO_SETTINGS_WIDTH_MAX :: 3840
VIDEO_SETTINGS_HEIGHT_MIN :: 120
VIDEO_SETTINGS_HEIGHT_MAX :: 2160
VIDEO_SETTINGS_FPS_MIN :: 1
VIDEO_SETTINGS_FPS_MAX :: 60
// Below 64 the relay's byte bucket of a listener would leave nothing for repairs in an encrypted
// room (S14, shared sound design 3).
VIDEO_SETTINGS_SOUND_KBPS_MIN :: 64
VIDEO_SETTINGS_SOUND_KBPS_MAX :: 256

videoKindLimitsAreValid :: proc(limits: VideoKindLimits) -> bool {
	return(
		limits.maxKbps >= VIDEO_SETTINGS_STREAM_KBPS_MIN &&
		limits.maxKbps <= VIDEO_SETTINGS_STREAM_KBPS_MAX &&
		limits.maxWidth >= VIDEO_SETTINGS_WIDTH_MIN &&
		limits.maxWidth <= VIDEO_SETTINGS_WIDTH_MAX &&
		limits.maxHeight >= VIDEO_SETTINGS_HEIGHT_MIN &&
		limits.maxHeight <= VIDEO_SETTINGS_HEIGHT_MAX &&
		limits.maxFps >= VIDEO_SETTINGS_FPS_MIN &&
		limits.maxFps <= VIDEO_SETTINGS_FPS_MAX \
	)
}

// Whether settings are within design 4.1's bounds, the check both sides make before sending or
// storing them (the database constraints hold them again).
videoSettingsAreValid :: proc(settings: VideoSettings) -> bool {
	return(
		settings.maxStreamsPerRoom >= 0 &&
		settings.maxStreamsPerRoom <= VIDEO_SETTINGS_STREAMS_MAX &&
		settings.maxStreamsPerServer >= 0 &&
		settings.maxStreamsPerServer <= VIDEO_SETTINGS_STREAMS_MAX &&
		settings.maxTotalKbps >= 0 &&
		settings.maxTotalKbps <= VIDEO_SETTINGS_TOTAL_KBPS_MAX &&
		videoKindLimitsAreValid(settings.camera) &&
		videoKindLimitsAreValid(settings.screen) &&
		settings.screenSoundMaxKbps >= VIDEO_SETTINGS_SOUND_KBPS_MIN &&
		settings.screenSoundMaxKbps <= VIDEO_SETTINGS_SOUND_KBPS_MAX \
	)
}

// The caps of one kind. Sound has a bitrate and neither size nor frame rate (0).
videoSettingsLimitsFor :: proc(settings: VideoSettings, kind: VideoStreamKind) -> VideoKindLimits {
	switch kind {
	case .Camera:
		return settings.camera
	case .Screen:
		return settings.screen
	case .ScreenSound:
		return {maxKbps = settings.screenSoundMaxKbps}
	}
	return {}
}

// Whether one kind may be shared at all.
videoSettingsKindEnabled :: proc(settings: VideoSettings, kind: VideoStreamKind) -> bool {
	switch kind {
	case .Camera:
		return settings.cameraEnabled
	case .Screen:
		return settings.screenEnabled
	case .ScreenSound:
		return settings.screenSoundEnabled
	}
	return false
}

// The room permission that lets a member share one kind (V4). Who may show a screen may let it be
// heard (S12).
videoStreamKindPermission :: proc(kind: VideoStreamKind) -> RoomPermission {
	permission: RoomPermission
	switch kind {
	case .Camera:
		permission = .ShareCamera
	case .Screen, .ScreenSound:
		permission = .ShareScreen
	}
	return permission
}

// ClientVideoStart: start a stream of kind in roomId, the room whose voice this session is in
// (design 1). streamSessionId is fresh and random for every start (generateVideoStreamSessionID);
// width, height and fps are what the sender will encode, temporalLayers how many temporal
// layers (1..3). The server clamps size and rate to the kind's caps and says so in
// ServerVideoBitrate. A ScreenSound needs this session's Screen stream in the same room. It ends
// whenever that one does, also when a new Screen start replaces it: the client then starts the
// sound again.
ClientVideoStartPayload :: struct {
	roomId:          int,
	kind:            VideoStreamKind,
	streamSessionId: VideoStreamSessionID,
	codec:           VideoCodec,
	width:           int,
	height:          int,
	fps:             int,
	temporalLayers:  int,
}

// ClientVideoStop: stop this session's stream of kind in roomId.
ClientVideoStopPayload :: struct {
	roomId: int,
	kind:   VideoStreamKind,
}

// ServerVideoStartRejected: a ClientVideoStart was refused, to the sender. reason is owned.
ServerVideoStartRejectedPayload :: struct {
	roomId: int,
	kind:   VideoStreamKind,
	reason: string,
}

ServerVideoStartRejectedPayload_deinit :: proc(payload: ^ServerVideoStartRejectedPayload) {
	delete(payload.reason)
	payload.reason = ""
}

// One active stream of a room. startedAt is Unix time in milliseconds; temporalLayers (protocol
// 41, #233) is what the sender's ClientVideoStart announced, 1..VIDEO_TEMPORAL_LAYERS_MAX, from
// which viewers know each frame number's layer.
VideoStreamInfo :: struct {
	userId:          int,
	kind:            VideoStreamKind,
	streamSessionId: VideoStreamSessionID,
	codec:           VideoCodec,
	width:           int,
	height:          int,
	fps:             int,
	startedAt:       i64,
	temporalLayers:  int,
}

// ServerVideoStreams: roomId's complete stream list, never a delta, to every session in the
// room's voice whenever a stream starts or ends. streams is owned.
ServerVideoStreamsPayload :: struct {
	roomId:  int,
	streams: [dynamic]VideoStreamInfo,
}

ServerVideoStreamsPayload_deinit :: proc(payload: ^ServerVideoStreamsPayload) {
	delete(payload.streams)
	payload.streams = nil
}

// For how long ClientAdminStopVideo (protocol.odin, protocol 58) keeps an account from sharing.
VIDEO_STOP_BLOCK_MINUTES :: 10

// ServerVideoStreamEnded: the server ended the sender's stream of kind (a lost permission, the
// kind turned off, a text-only room edit, a moderator's stop, ...), to the sender only; a stop it
// asked for is not reported. When a screen ends, its sound is reported first, with the same reason.
// reason is owned.
ServerVideoStreamEndedPayload :: struct {
	roomId: int,
	kind:   VideoStreamKind,
	reason: string,
}

ServerVideoStreamEndedPayload_deinit :: proc(payload: ^ServerVideoStreamEndedPayload) {
	delete(payload.reason)
	payload.reason = ""
}

// ClientVideoSubscribe: the quality this session wants of userId's stream of kind in roomId
// (design 3).
ClientVideoSubscribePayload :: struct {
	roomId:  int,
	userId:  int,
	kind:    VideoStreamKind,
	quality: VideoQuality,
}

// ClientVideoKeyframeRequest: this session lost a base-layer frame of userId's stream of kind,
// or its decoder failed, and needs a keyframe.
ClientVideoKeyframeRequestPayload :: struct {
	roomId: int,
	userId: int,
	kind:   VideoStreamKind,
}

// ServerVideoKeyframeRequest: send a keyframe of kind in roomId, to the sender, at most once per
// stream per VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS.
ServerVideoKeyframeRequestPayload :: struct {
	roomId: int,
	kind:   VideoStreamKind,
}

// ServerVideoBitrate: the sender's target bitrate and caps for its stream of kind (design 4.3).
// paused: no viewer wants the stream; stop encoding (keep the source open) until it is false.
ServerVideoBitratePayload :: struct {
	roomId:     int,
	kind:       VideoStreamKind,
	targetKbps: int,
	maxWidth:   int,
	maxHeight:  int,
	maxFps:     int,
	paused:     bool,
}

// One stream this viewer received over intervalMs (design 4.4).
//
// The frame counts are what the viewer could decode, after lost fragments were asked for again
// (VideoNack); the fragment counts (protocol 44, #223) are what the network did, before any
// repair: a fragment that came only as a repair counts as lost, and so does a whole frame the
// viewer never saw anything of (as one fragment, since it cannot know how many there were). The
// server chooses layers and plans the repair traffic by the fragments alone, so a repaired stream
// still counts as a lossy one.
VideoReceiverReportEntry :: struct {
	userId:            int,
	kind:              VideoStreamKind,
	framesComplete:    int,
	framesLost:        int,
	bytes:             u64,
	intervalMs:        int,
	fragmentsReceived: int, // first copies that arrived by themselves
	fragmentsLost:     int, // missing before any repair
}

// ClientVideoReceiverReport: what this session received of roomId's streams, at most once a
// second. entries is owned.
ClientVideoReceiverReportPayload :: struct {
	roomId:  int,
	entries: [dynamic]VideoReceiverReportEntry,
}

ClientVideoReceiverReportPayload_deinit :: proc(payload: ^ClientVideoReceiverReportPayload) {
	delete(payload.entries)
	payload.entries = nil
}

// Why the server's relay dropped a datagram on the video channel. The values are the wire's
// (ServerVideoDrops), pinned in protocol_test.odin. None of them disconnects the sender: ENet
// does not authenticate datagrams, so a spoofer must not be able to end a session.
VideoDropReason :: enum u8 {
	UnknownPeer       = 0, // no video session for the sending peer
	NotInRoom         = 1, // the sender is in no room with a video route
	RateLimited       = 2, // the sender's packet bucket was empty
	ByteLimited       = 3, // the sender's byte bucket was empty
	Malformed         = 4, // the datagram envelope was too short or of another kind
	Replayed          = 5, // the sequence was already accepted
	TooOld            = 6, // the sequence is behind the replay window
	BadTag            = 7, // authentication failed
	Inactive          = 8, // the peer's video receive state has no key
	// Truncated, no or an oversized payload, a bad fragment index, or sound with a layer or a
	// picture's flags.
	MalformedFragment = 9,
	UnknownKind       = 10, // not a VideoStreamKind
	UnknownCodec      = 11, // a codec that streams of this kind do not have
	WrongRoom         = 12, // the fragment names a room other than the sender's
	NoStream          = 13, // the sender has no active stream of this kind
	WrongCodec        = 14, // the fragment's codec is not the stream's
	// In an encrypted room: SEALED is clear, or a first fragment does not start with the sealed
	// version byte, so plaintext never reaches viewers.
	NotSealed         = 15,
	UnexpectedSeal    = 16, // SEALED in a plaintext room
	StreamRateLimited = 17, // the stream's byte bucket (1.5 x its target) was empty
}

videoDropReasonIsKnown :: proc(reason: VideoDropReason) -> bool {
	return int(reason) < len(VideoDropReason)
}

VideoDropCount :: struct {
	reason: VideoDropReason,
	count:  int,
}

// The server tells a sender about drops at most this often per stream, and only when a count
// rose (ServerVideoDrops).
VIDEO_DROPS_MIN_INTERVAL_MS :: 1000

// ServerVideoDrops (protocol 44, #232), to the sender of a stream: what the server's relay
// dropped of its datagrams since this run of the stream began, by reason, each reason at most
// once and only those above 0. The counts are totals, so a later message replaces an earlier one.
//
// streamDrops are fragments the relay knew to be this stream's. sessionDrops were dropped before
// their stream was known (a datagram over the session's packet or byte limit is never opened), so
// they cover everything the session sends: its other stream, and its VideoNacks, too. Both arrays
// are owned.
ServerVideoDropsPayload :: struct {
	roomId:          int,
	kind:            VideoStreamKind,
	streamSessionId: VideoStreamSessionID,
	streamDrops:     [dynamic]VideoDropCount,
	sessionDrops:    [dynamic]VideoDropCount,
}

ServerVideoDropsPayload_deinit :: proc(payload: ^ServerVideoDropsPayload) {
	delete(payload.streamDrops)
	delete(payload.sessionDrops)
	payload.streamDrops = nil
	payload.sessionDrops = nil
}

// Whether a decoded ServerVideoDrops is one a server would send.
videoDropsPayloadIsValid :: proc(payload: ServerVideoDropsPayload) -> bool {
	countsAreValid :: proc(counts: []VideoDropCount) -> bool {
		seen: [VideoDropReason]bool
		for entry in counts {
			if !videoDropReasonIsKnown(entry.reason) || seen[entry.reason] || entry.count <= 0 {
				return false
			}
			seen[entry.reason] = true
		}
		return true
	}
	return(
		payload.roomId > 0 &&
		videoStreamKindIsKnown(payload.kind) &&
		countsAreValid(payload.streamDrops[:]) &&
		countsAreValid(payload.sessionDrops[:]) \
	)
}

// ClientAdminSetVideoSettings: admins replace the whole video settings; answered by
// ServerAdminActionResult{SetVideoSettings} or a ServerProtocolError.
ClientAdminSetVideoSettingsPayload :: struct {
	settings: VideoSettings,
}

// ServerVideoSettings: the settings changed, to every authenticated session.
ServerVideoSettingsPayload :: struct {
	settings: VideoSettings,
}

// The server's video load right now (protocol 37, #237), for Admin → Video. Every count is the
// router's own state at the moment it answers; measuredKbps is the relay's egress over the last
// second the router measured. The sound of a shared screen is in the three kbps numbers and in none
// of the counts: it comes with a screen that is counted (S13).
VideoLoad :: struct {
	rooms:         int, // rooms with at least one stream
	cameraStreams: int,
	screenStreams: int,
	pausedStreams: int, // streams no viewer watches at Low or Full, so nothing is forwarded
	viewers:       int, // forwarded (stream, viewer) pairs: what the budget is spent on
	maxTotalKbps:  int, // the budget the targets were fitted to (VideoSettings); 0 means no limit
	// The allocator's egress: every watched stream's target times its forwarded viewers, before
	// (demandKbps) and after (allocatedKbps) the budget scaled the targets down (design 4.3
	// step 3). They differ only while scaledStreams > 0.
	demandKbps:    int,
	allocatedKbps: int,
	scaledStreams: int, // streams whose target the budget lowered
	floorStreams:  int, // of those, the streams held at their kind's floor
	measuredKbps:  int, // video bytes the relay sent in the last measured second, in kbps
}

// ClientAdminVideoLoad: admins ask for the server's video load; answered by
// ServerAdminVideoLoad, or a ServerProtocolError "Admin permission required".
ClientAdminVideoLoadPayload :: struct {}

// ServerAdminVideoLoad: the load, to the asking session only.
ServerAdminVideoLoadPayload :: struct {
	load: VideoLoad,
}

// A load whose counts are non-negative and consistent: paused streams and streams scaled down
// are among the streams, held-at-floor among the scaled, and the budget only lowers egress.
videoLoadIsValid :: proc(load: VideoLoad) -> bool {
	streams := load.cameraStreams + load.screenStreams
	return(
		load.rooms >= 0 &&
		load.cameraStreams >= 0 &&
		load.screenStreams >= 0 &&
		load.pausedStreams >= 0 &&
		load.viewers >= 0 &&
		load.maxTotalKbps >= 0 &&
		load.demandKbps >= 0 &&
		load.allocatedKbps >= 0 &&
		load.scaledStreams >= 0 &&
		load.floorStreams >= 0 &&
		load.measuredKbps >= 0 &&
		load.rooms <= streams &&
		load.pausedStreams <= streams &&
		load.scaledStreams <= streams - load.pausedStreams &&
		load.floorStreams <= load.scaledStreams &&
		load.allocatedKbps <= load.demandKbps \
	)
}

// Design 3: the server forwards at most one keyframe request per stream in this interval.
VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS :: 500

// ── Limits the server holds senders and viewers to (design 3, 4.3, 4.4; V-B) ──

// The allocator never sets a stream's target below its kind's floor (design 4.3), or below the
// kind's maxKbps when an admin set that lower.
VIDEO_CAMERA_MIN_KBPS :: 150
VIDEO_SCREEN_MIN_KBPS :: 300

// What a listener's datagrams hold besides the sound: the transport's and the fragment's header and
// the seal, 50 times a second. It is a fifth of the sound and not a hundredth as for pictures, so
// the allocator counts it.
VIDEO_SOUND_HEADERS_KBPS ::
	(VIDEO_SOUND_FRAMES_PER_SECOND *
			(VIDEO_DATAGRAM_OVERHEAD + SERVER_VIDEO_FRAGMENT_HEADER_SIZE + VIDEO_E2EE_OVERHEAD) *
			8 +
		999) /
	1000

// The most temporal layers a stream may announce in ClientVideoStart (L1T3).
VIDEO_TEMPORAL_LAYERS_MAX :: 3

videoTemporalLayersAreValid :: proc(layers: int) -> bool {
	return layers >= 1 && layers <= VIDEO_TEMPORAL_LAYERS_MAX
}

// The largest width or height a ClientVideoStart may name, and the highest frame rate, before the
// server clamps them to the kind's caps. Anything outside 1..these is refused as invalid.
VIDEO_START_DIMENSION_MAX :: 8192
VIDEO_START_FPS_MAX :: 240

// Design 3: each viewer session may send this many ClientVideoKeyframeRequests a second; the
// rest are dropped.
VIDEO_KEYFRAME_REQUESTS_PER_SECOND :: 4
// Design 4.4: one ClientVideoReceiverReport a second per session. The server ignores a report
// that comes sooner than this after the last one it used (a little under a second, for jitter).
VIDEO_RECEIVER_REPORT_MIN_INTERVAL_MS :: 900
// The most entries one report may carry; a longer report is refused as invalid.
VIDEO_RECEIVER_REPORT_ENTRIES_MAX :: 64
// Design 4.3 step 5: a sender hears a new ServerVideoBitrate at most this often per stream.
VIDEO_BITRATE_MIN_INTERVAL_MS :: 500

// The floor of one kind's target (design 4.3), never above the kind's cap. Sound's is its cap, so
// it is never scaled down (S13).
videoKindMinKbps :: proc(kind: VideoStreamKind, limits: VideoKindLimits) -> int {
	floor := 0
	switch kind {
	case .Camera:
		floor = VIDEO_CAMERA_MIN_KBPS
	case .Screen:
		floor = VIDEO_SCREEN_MIN_KBPS
	case .ScreenSound:
		floor = limits.maxKbps
	}
	return min(floor, limits.maxKbps)
}

videoQualityIsKnown :: proc(quality: VideoQuality) -> bool {
	return quality >= .Off && quality <= .Full
}

// Whether a viewer may ask for a stream of kind at quality. Sound has no lower quality, and goes on
// while the picture is Paused (S10), so it is Off or Full.
videoQualityIsValidFor :: proc(kind: VideoStreamKind, quality: VideoQuality) -> bool {
	switch kind {
	case .Camera, .Screen:
		return videoQualityIsKnown(quality)
	case .ScreenSound:
		return quality == .Off || quality == .Full
	}
	return false
}

// Whether a viewer at quality receives anything (Low or Full; Off and Paused forward nothing).
videoQualityForwards :: proc(quality: VideoQuality) -> bool {
	return quality == .Low || quality == .Full
}

// The shape a ClientVideoStart must have before any check that needs the server's state: a room,
// a known kind with its codec, 1..VIDEO_START_DIMENSION_MAX pixels each way, 1..VIDEO_START_FPS_MAX
// frames a second and 1..VIDEO_TEMPORAL_LAYERS_MAX temporal layers. Sound has 0 pixels and frames a
// second, and one layer.
videoStartPayloadIsValid :: proc(payload: ClientVideoStartPayload) -> bool {
	if payload.roomId <= 0 || !videoKindTakesCodec(payload.kind, payload.codec) {
		return false
	}
	if payload.kind == .ScreenSound {
		return(
			payload.width == 0 &&
			payload.height == 0 &&
			payload.fps == 0 &&
			payload.temporalLayers == 1 \
		)
	}
	return(
		payload.width >= 1 &&
		payload.width <= VIDEO_START_DIMENSION_MAX &&
		payload.height >= 1 &&
		payload.height <= VIDEO_START_DIMENSION_MAX &&
		payload.fps >= 1 &&
		payload.fps <= VIDEO_START_FPS_MAX &&
		videoTemporalLayersAreValid(payload.temporalLayers) \
	)
}

// The size a sender's width × height becomes under the caps: scaled down by one factor, so the
// aspect ratio is kept, to fit maxWidth × maxHeight, each side rounded down to an even number of
// at least 2 (I420 halves both). A size that fits is returned unchanged.
videoClampSize :: proc(width, height, maxWidth, maxHeight: int) -> (int, int) {
	if width <= maxWidth && height <= maxHeight {
		return width, height
	}
	scale := min(f64(maxWidth) / f64(width), f64(maxHeight) / f64(height))
	clampedWidth := max(2, int(f64(width) * scale) &~ 1)
	clampedHeight := max(2, int(f64(height) * scale) &~ 1)
	return min(clampedWidth, maxWidth), min(clampedHeight, maxHeight)
}

// ── Database IPC (server only) ──

// The video settings row: with set false, the startup load (no actor); with set true, an admin's
// change (actorUserId, checked in the statement) to settings.
DatabaseVideoSettingsRequest :: struct {
	set:         bool,
	actorUserId: int,
	settings:    VideoSettings,
}

// allowed: the actor is an admin (always true for a load). changed: the row changed. found: the
// row exists (a load of a database without it keeps the defaults). settings: the row after the
// statement.
DatabaseVideoSettingsResult :: struct {
	allowed:  bool,
	changed:  bool,
	found:    bool,
	settings: VideoSettings,
}
