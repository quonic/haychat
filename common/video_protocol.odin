package common

// Video and screen sharing control messages (protocol 36, #89,
// docs/plan/2026-11-29-video-and-screen-sharing.md 1-4). CBOR on the control channel like every
// other payload; the frames themselves are binary fragments on ENet channel 3 (video_wire.odin),
// sealed end to end in encrypted rooms (video_e2ee.odin).
//
// Reserved in protocol 36: the types, payloads and wire values are fixed, but the server answers
// every client message here with "Unsupported message type" and sends none of the server ones
// until the server video package (V-B) lands, except ServerAuthSuccess.video, which carries
// VIDEO_SETTINGS_DEFAULT.
//
// A stream is (roomId, sender, kind): at most one camera and one screen stream per sender, and
// only voice participants send or watch (V9).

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
		videoKindLimitsAreValid(settings.screen) \
	)
}

// The caps of one kind.
videoSettingsLimitsFor :: proc(settings: VideoSettings, kind: VideoStreamKind) -> VideoKindLimits {
	return settings.screen if kind == .Screen else settings.camera
}

// Whether one kind may be shared at all.
videoSettingsKindEnabled :: proc(settings: VideoSettings, kind: VideoStreamKind) -> bool {
	return settings.screenEnabled if kind == .Screen else settings.cameraEnabled
}

// The room permission that lets a member share one kind (V4).
videoStreamKindPermission :: proc(kind: VideoStreamKind) -> RoomPermission {
	return .ShareScreen if kind == .Screen else .ShareCamera
}

// ClientVideoStart: start a stream of kind in roomId, the room whose voice this session is in
// (design 1). streamSessionId is fresh and random for every start (generateVideoStreamSessionID);
// width, height and fps are what the sender will encode, temporalLayers how many temporal
// layers (1..3). The server clamps size and rate to the kind's caps and says so in
// ServerVideoBitrate.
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

// One active stream of a room. startedAt is Unix time in milliseconds.
VideoStreamInfo :: struct {
	userId:          int,
	kind:            VideoStreamKind,
	streamSessionId: VideoStreamSessionID,
	codec:           VideoCodec,
	width:           int,
	height:          int,
	fps:             int,
	startedAt:       i64,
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

// ServerVideoStreamEnded: the server ended the sender's stream of kind (a lost permission, the
// kind turned off, a text-only room edit, ...), to the sender only; a stop it asked for is not
// reported. reason is owned.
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
VideoReceiverReportEntry :: struct {
	userId:         int,
	kind:           VideoStreamKind,
	framesComplete: int,
	framesLost:     int,
	bytes:          u64,
	intervalMs:     int,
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

// ClientAdminSetVideoSettings: admins replace the whole video settings; answered by
// ServerAdminActionResult{SetVideoSettings} or a ServerProtocolError.
ClientAdminSetVideoSettingsPayload :: struct {
	settings: VideoSettings,
}

// ServerVideoSettings: the settings changed, to every authenticated session.
ServerVideoSettingsPayload :: struct {
	settings: VideoSettings,
}

// Design 3: the server forwards at most one keyframe request per stream in this interval.
VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS :: 500
