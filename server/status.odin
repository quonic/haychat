package server

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

// The main thread logs one [Status] line this often, and once more when it shuts down. It is
// the operator's view of the service states and the voice and video relay counters.
SERVER_STATUS_LOG_INTERVAL :: 5 * time.Minute

// What the [Status] line reports. Rooms and participants come from the router, which owns the
// voice control plane; voiceRelay holds the counters the network thread's relay last published
// (voiceRelayPublishedStats), which start over when the network service restarts.
ServerStatusSnapshot :: struct {
	uptime:                 i64, // seconds since the server started
	connectedPeers:         int,
	networkRunning:         bool,
	databaseRunning:        bool,
	databaseConnected:      bool, // the database worker has its connection (#276)
	networkRestartPending:  bool,
	databaseRestartPending: bool,
	shutdownRequested:      bool,
	voiceRooms:             int,
	voiceParticipants:      int,
	voiceRelay:             VoiceRelayStats,
	// Protocol 26: the storage worker and the router's attachment counters.
	storageRunning:         bool,
	storageRestartPending:  bool,
	attachmentUploads:      int,
	attachmentDownloads:    int,
	attachments:            AttachmentRouterStats,
	// Protocol 36: active streams and forwarded viewers from the router, its control counters,
	// and the video relay's published counters.
	videoStreams:           int,
	videoViewers:           int,
	videoRouter:            VideoRouterStats,
	videoRelay:             VideoRelayStats,
	unexpectedVideo:        u64,
}

// Takes a snapshot on the main thread, which owns routerState.
MainRouterState_statusSnapshot :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
) -> ServerStatusSnapshot {
	voiceRooms, voiceParticipants := MainRouterState_voiceCounts(state)
	snapshot := ServerStatusSnapshot {
		uptime            = i64(time.duration_seconds(time.since(pm.startTime))),
		databaseConnected = !state.databaseDisconnected,
		connectedPeers    = len(state.connectedPeers),
		voiceRooms        = voiceRooms,
		voiceParticipants = voiceParticipants,
		voiceRelay        = VoiceRelayStats_load(&voiceRelayPublishedStats),
		attachments       = state.attachments.stats,
		videoRouter       = state.video.stats,
		videoRelay        = VideoRelayStats_load(&videoRelayPublishedStats),
		unexpectedVideo   = state.unexpectedVideoDatagrams,
	}
	snapshot.videoStreams, snapshot.videoViewers = MainRouterState_videoCounts(state)
	snapshot.attachmentUploads, snapshot.attachmentDownloads = MainRouterState_attachmentCounts(
		state,
	)
	sync.mutex_lock(&pm.processMutex)
	snapshot.networkRunning = pm.networkProcess.isRunning
	snapshot.databaseRunning = pm.databaseProcess.isRunning
	snapshot.networkRestartPending = pm.networkProcess.restartPending
	snapshot.databaseRestartPending = pm.databaseProcess.restartPending
	snapshot.storageRunning = pm.storageProcess.isRunning
	snapshot.storageRestartPending = pm.storageProcess.restartPending
	snapshot.shutdownRequested = pm.shouldShutdown
	sync.mutex_unlock(&pm.processMutex)
	return snapshot
}

// One line of space-separated key=value pairs. The voice pairs follow the process pairs; drops
// are one pair per VoiceRelayDropReason, named voice_drops_<reason in snake case>.
formatServerStatus :: proc(
	snapshot: ServerStatusSnapshot,
	allocator := context.allocator,
) -> string {
	builder := strings.builder_make(allocator)
	fmt.sbprintf(
		&builder,
		"uptime=%d connected_peers=%d network_running=%v database_running=%v " +
		"database_connected=%v " +
		"network_restart_pending=%v database_restart_pending=%v shutdown_requested=%v",
		snapshot.uptime,
		snapshot.connectedPeers,
		snapshot.networkRunning,
		snapshot.databaseRunning,
		snapshot.databaseConnected,
		snapshot.networkRestartPending,
		snapshot.databaseRestartPending,
		snapshot.shutdownRequested,
	)
	fmt.sbprintf(
		&builder,
		" voice_rooms=%d voice_participants=%d voice_frames_in=%d voice_frames_relayed=%d " +
		"voice_frames_out=%d voice_send_failures=%d voice_enet_drops=%d",
		snapshot.voiceRooms,
		snapshot.voiceParticipants,
		snapshot.voiceRelay.datagramsIn,
		snapshot.voiceRelay.framesRelayed,
		snapshot.voiceRelay.datagramsOut,
		snapshot.voiceRelay.sendFailures,
		snapshot.voiceRelay.enetDrops,
	)
	for reason in VoiceRelayDropReason {
		fmt.sbprintf(
			&builder,
			" voice_drops_%s=%d",
			SERVER_STATUS_VOICE_DROP_NAMES[reason],
			snapshot.voiceRelay.drops[reason],
		)
	}
	// Attachments (protocol 26): crypto_ms is the router thread's time in sealFilePacket and
	// openFilePacket, bytes_in and bytes_out the chunk data it opened and sealed.
	fmt.sbprintf(
		&builder,
		" storage_running=%v storage_restart_pending=%v attachment_uploads=%d " +
		"attachment_downloads=%d attachment_bytes_in=%d attachment_bytes_out=%d " +
		"attachment_crypto_ms=%d attachment_blobs_swept=%d attachment_orphans=%d " +
		"attachment_orphans_kept=%d",
		snapshot.storageRunning,
		snapshot.storageRestartPending,
		snapshot.attachmentUploads,
		snapshot.attachmentDownloads,
		snapshot.attachments.bytesIn,
		snapshot.attachments.bytesOut,
		snapshot.attachments.cryptoNanos / 1_000_000,
		snapshot.attachments.blobsSwept,
		snapshot.attachments.orphansFound,
		snapshot.attachments.orphansKept,
	)
	// Video (protocol 36): streams and forwarded viewers now, the router's control counters,
	// then the relay's (fragments in, accepted and resealed out, bytes out, skips at the
	// keyframe gate and the layer filter), one pair per VideoRelayDropReason named
	// video_drops_<reason in snake case>, and (protocol 44) the NACKs and the fragments sent again
	// for them, with one pair per reason a NACK (video_nack_drops_*) or a part of one
	// (video_repair_skips_*) went unanswered.
	fmt.sbprintf(
		&builder,
		" video_streams=%d video_viewers=%d video_streams_started=%d video_starts_rejected=%d " +
		"video_streams_ended=%d video_keyframe_requests=%d video_keyframe_requests_dropped=%d " +
		"video_bitrate_updates=%d video_reports_ignored=%d video_routes=%d " +
		"video_datagrams_in=%d video_fragments_accepted=%d video_datagrams_out=%d " +
		"video_bytes_out=%d video_send_failures=%d video_enet_drops=%d video_gate_skips=%d " +
		"video_layer_skips=%d " +
		"video_unexpected_at_router=%d video_drop_reports=%d video_nacks=%d " +
		"video_fragments_resent=%d video_bytes_resent=%d video_sound_copies=%d",
		snapshot.videoStreams,
		snapshot.videoViewers,
		snapshot.videoRouter.streamsStarted,
		snapshot.videoRouter.startsRejected,
		snapshot.videoRouter.streamsEnded,
		snapshot.videoRouter.keyframeRequestsForwarded,
		snapshot.videoRouter.keyframeRequestsDropped,
		snapshot.videoRouter.bitrateUpdates,
		snapshot.videoRouter.reportsIgnored,
		snapshot.videoRouter.routesSent,
		snapshot.videoRelay.datagramsIn,
		snapshot.videoRelay.fragmentsAccepted,
		snapshot.videoRelay.datagramsOut,
		snapshot.videoRelay.bytesOut,
		snapshot.videoRelay.sendFailures,
		snapshot.videoRelay.enetDrops,
		snapshot.videoRelay.gateSkips,
		snapshot.videoRelay.layerSkips,
		snapshot.unexpectedVideo,
		snapshot.videoRouter.dropReportsSent,
		snapshot.videoRelay.nacksIn,
		snapshot.videoRelay.fragmentsResent,
		snapshot.videoRelay.bytesResent,
		snapshot.videoRelay.soundCopies,
	)
	for reason in VideoRelayDropReason {
		fmt.sbprintf(
			&builder,
			" video_drops_%s=%d",
			SERVER_STATUS_VIDEO_DROP_NAMES[reason],
			snapshot.videoRelay.drops[reason],
		)
	}
	for reason in VideoRelayNackDropReason {
		fmt.sbprintf(
			&builder,
			" video_nack_drops_%s=%d",
			SERVER_STATUS_VIDEO_NACK_DROP_NAMES[reason],
			snapshot.videoRelay.nackDrops[reason],
		)
	}
	for skip in VideoRelayRepairSkip {
		fmt.sbprintf(
			&builder,
			" video_repair_skips_%s=%d",
			SERVER_STATUS_VIDEO_REPAIR_SKIP_NAMES[skip],
			snapshot.videoRelay.repairSkips[skip],
		)
	}
	return strings.to_string(builder)
}

SERVER_STATUS_VIDEO_NACK_DROP_NAMES := [VideoRelayNackDropReason]string {
	.RateLimited = "rate_limited",
	.Malformed   = "malformed",
	.NotWatching = "not_watching",
}

SERVER_STATUS_VIDEO_REPAIR_SKIP_NAMES := [VideoRelayRepairSkip]string {
	.NotForwarded = "not_forwarded",
	.AboveLayer   = "above_layer",
	.NotCached    = "not_cached",
	.Repeated     = "repeated",
	.ViewerBudget = "viewer_budget",
	.ServerBudget = "server_budget",
}

SERVER_STATUS_VIDEO_DROP_NAMES := [VideoRelayDropReason]string {
	.UnknownPeer       = "unknown_peer",
	.NotInRoom         = "not_in_room",
	.RateLimited       = "rate_limited",
	.ByteLimited       = "byte_limited",
	.Malformed         = "malformed",
	.Replayed          = "replayed",
	.TooOld            = "too_old",
	.BadTag            = "bad_tag",
	.Inactive          = "inactive",
	.MalformedFragment = "malformed_fragment",
	.UnknownKind       = "unknown_kind",
	.UnknownCodec      = "unknown_codec",
	.WrongRoom         = "wrong_room",
	.NoStream          = "no_stream",
	.WrongCodec        = "wrong_codec",
	.NotSealed         = "not_sealed",
	.UnexpectedSeal    = "unexpected_seal",
	.StreamRateLimited = "stream_rate_limited",
}

SERVER_STATUS_VOICE_DROP_NAMES := [VoiceRelayDropReason]string {
	.UnknownPeer    = "unknown_peer",
	.NotInRoom      = "not_in_room",
	.RateLimited    = "rate_limited",
	.Malformed      = "malformed",
	.Replayed       = "replayed",
	.TooOld         = "too_old",
	.BadTag         = "bad_tag",
	.Inactive       = "inactive",
	.MalformedFrame = "malformed_frame",
	.WrongRoom      = "wrong_room",
	.Muted          = "muted",
	.Oversize       = "oversize",
	.BadDuration    = "bad_duration",
	.NotSealed      = "not_sealed",
	.NoSpeakPermission = "no_speak_permission",
}

// Prints the [Status] line. The text is heap-allocated and freed here, because no server loop
// frees the temporary allocator.
mainLogStatus :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	text := formatServerStatus(MainRouterState_statusSnapshot(pm, state))
	defer delete(text)
	fmt.printfln("[Status] %s", text)
}
