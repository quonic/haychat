package server

import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
testServerStatusLineListsVoiceCounters :: proc(t: ^testing.T) {
	_ = t
	snapshot := ServerStatusSnapshot {
		uptime            = 42,
		connectedPeers    = 3,
		networkRunning    = true,
		databaseRunning   = true,
		databaseConnected = true,
		voiceRooms        = 2,
		voiceParticipants = 5,
	}
	snapshot.voiceRelay.datagramsIn = 100
	snapshot.voiceRelay.framesRelayed = 90
	snapshot.voiceRelay.datagramsOut = 360
	snapshot.voiceRelay.enetDrops = 8
	snapshot.voiceRelay.drops[.RateLimited] = 7
	snapshot.voiceRelay.drops[.BadTag] = 3
	snapshot.videoStreams = 2
	snapshot.videoRelay.datagramsOut = 1234
	snapshot.videoRelay.enetDrops = 9
	snapshot.videoRelay.drops[.StreamRateLimited] = 4
	snapshot.videoRelay.fragmentsResent = 21
	snapshot.videoRelay.nackDrops[.NotWatching] = 5
	snapshot.videoRelay.repairSkips[.ServerBudget] = 6
	text := formatServerStatus(snapshot)
	defer delete(text)

	assert(
		!strings.contains(text, "\n"),
		fmt.tprintf("expected the status to be one line, got:\n%s", text),
	)
	assert(
		strings.has_prefix(text, "uptime=42 "),
		fmt.tprintf("expected the status to start with uptime=42, got %q", text),
	)
	pairs := strings.split(text, " ")
	defer delete(pairs)
	for pair in ([]string {
			"connected_peers=3",
			"network_running=true",
			"database_running=true",
			"database_connected=true",
			"network_restart_pending=false",
			"database_restart_pending=false",
			"shutdown_requested=false",
			"voice_rooms=2",
			"voice_participants=5",
			"voice_frames_in=100",
			"voice_frames_relayed=90",
			"voice_frames_out=360",
			"voice_send_failures=0",
			"voice_enet_drops=8",
			"voice_drops_rate_limited=7",
			"voice_drops_bad_tag=3",
			"voice_drops_bad_duration=0",
			"voice_drops_not_sealed=0",
			"voice_drops_no_speak_permission=0",
			"storage_running=false",
			"attachment_uploads=0",
			"attachment_crypto_ms=0",
			"attachment_orphans_kept=0",
			"video_streams=2",
			"video_datagrams_out=1234",
			"video_enet_drops=9",
			"video_drops_stream_rate_limited=4",
			"video_drops_not_sealed=0",
			"video_drop_reports=0",
			"video_nacks=0",
			"video_fragments_resent=21",
			"video_nack_drops_not_watching=5",
			"video_repair_skips_server_budget=6",
		}) {
		found := false
		for candidate in pairs {
			if candidate == pair {
				found = true
				break
			}
		}
		assert(found, fmt.tprintf("expected the status to include %q, got %q", pair, text))
	}
	assert(
		!strings.contains(text, "web_admin"),
		fmt.tprintf("expected no web admin keys in the status, got %q", text),
	)
	assert(
		len(pairs) ==
		15 +
			len(VoiceRelayDropReason) +
			10 +
			23 +
			len(VideoRelayDropReason) +
			len(VideoRelayNackDropReason) +
			len(VideoRelayRepairSkip),
		fmt.tprintf(
			"expected 15 process and voice pairs, one per voice drop reason, 10 attachment " +
			"pairs, 23 video pairs and one per video drop, NACK drop and repair skip reason, " +
			"got %d in %q",
			len(pairs),
			text,
		),
	)
}
