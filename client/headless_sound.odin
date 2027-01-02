package client

// The sound of a shared screen in the headless harness (#226, docs/testing-harness.md "Video").
//
// sound-source, -start, -stop, -sink, -volume and -mute do what the interface does
// (sound_state.odin). No source is set at first, so that no script shares what the computer plays
// without saying so.
//
// sound-announce, sound-send and sound-ask speak to the server directly: they start a stream
// without any source, send made-up frames on it and ask for somebody else's. They are for proofs of
// the server, and of the clients that play no sound.

import "../common"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

@(private = "file")
headlessSoundUsage :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessWriteError(harness, command.name, fmt.tprintf("usage: %s", command.command.usage))
}

@(private = "file")
headlessSoundWriteOK :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
}

headlessCommandSoundSource :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	if len(command.args[0]) == 0 || !State_soundSetSourceSpec(&harness.state, command.args[0]) {
		headlessSoundUsage(harness, command)
		return
	}
	headlessSoundWriteOK(harness, command)
}

headlessCommandSoundStart :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	if len(state.video.local[.ScreenSound].spec) == 0 {
		headlessWriteError(harness, command.name, "set sound-source first")
		return
	}
	if !State_soundStart(state) {
		headlessWriteError(harness, command.name, state.video.lastError)
		return
	}
	headlessSoundWriteOK(harness, command)
}

headlessCommandSoundStop :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	State_soundStop(&harness.state)
	headlessSoundWriteOK(harness, command)
}

// sound-sink file:PATH|null. It is also the harness's switch for playing sound at all.
headlessCommandSoundSink :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	path := strings.trim_prefix(command.args[0], "file:")
	if command.args[0] == "null" {
		path = ""
	} else if len(path) == 0 || path == command.args[0] {
		headlessSoundUsage(harness, command)
		return
	}
	if !State_soundSetSink(&harness.state, path) {
		headlessWriteError(harness, command.name, "the path is too long")
		return
	}
	State_soundSetPlayed(&harness.state, true)
	headlessSoundWriteOK(harness, command)
}

// The user of sound-volume and sound-mute on the server of the joined voice room.
@(private = "file")
headlessSoundUser :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) -> (
	serverID, userID: int,
	ok: bool,
) {
	userID, ok = headlessParseNumber(command.args[0])
	if !ok || userID == 0 {
		headlessSoundUsage(harness, command)
		return 0, 0, false
	}
	session := harness.state.video.session
	if session == nil {
		headlessWriteError(harness, command.name, VIDEO_NOT_IN_VOICE_MESSAGE)
		return 0, 0, false
	}
	return session.serverID, userID, true
}

headlessCommandSoundVolume :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	percent, ok := headlessParseNumber(command.args[1], int(VOICE_SPEAKER_GAIN_MAX * 100))
	if !ok {
		headlessSoundUsage(harness, command)
		return
	}
	serverID, userID, userOK := headlessSoundUser(harness, command)
	if !userOK {
		return
	}
	State_soundSetVolume(&harness.state, serverID, userID, f32(percent) / 100)
	headlessSoundWriteOK(harness, command)
}

headlessCommandSoundMute :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	muted := command.args[1] == "on"
	if !muted && command.args[1] != "off" {
		headlessSoundUsage(harness, command)
		return
	}
	serverID, userID, userOK := headlessSoundUser(harness, command)
	if !userOK {
		return
	}
	State_soundSetMuted(&harness.state, serverID, userID, muted)
	headlessSoundWriteOK(harness, command)
}

// sound-loss FRACTION: this client's sound gets lost on its way to the server, the same datagrams
// after each such command (HAYCHAT_TEST_FAULTS builds).
headlessCommandSoundLoss :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	fraction, ok := strconv.parse_f64(command.args[0])
	if !ok || fraction < 0 || fraction > 1 {
		headlessSoundUsage(harness, command)
		return
	}
	when HAYCHAT_TEST_FAULTS {
		state := &harness.state
		ClientNetworkWorker_lock(state.networkWorker)
		for &transport in state.serverTransports {
			videoFaultsSetSoundLoss(&transport.videoFaults, fraction)
		}
		ClientNetworkWorker_unlock(state.networkWorker)
		headlessSoundWriteOK(harness, command)
	} else {
		headlessWriteError(
			harness,
			command.name,
			"sound-loss needs a client built with -define:HAYCHAT_TEST_FAULTS=true",
		)
	}
}

// ── In video-stats ────────────────────────────────────────────────

// This client's own sound, when it shares some.
headlessSoundAppendLocal :: proc(
	state: ^State,
	list: ^[dynamic]HeadlessVideoLocalJSON,
	relayDrops: ^[dynamic]HeadlessVideoRelayDropsJSON,
) {
	local := &state.video.local[.ScreenSound]
	if !local.wanted {
		return
	}
	kindName := HEADLESS_VIDEO_KIND_NAMES[.ScreenSound]
	entry := HeadlessVideoLocalJSON {
		kind       = kindName,
		status     = HEADLESS_VIDEO_LOCAL_STATUS_NAMES[local.status],
		wanted     = true,
		targetKbps = local.bitrate.targetKbps,
		paused     = local.bitrate.paused,
	}
	if sender := local.sound; sender != nil {
		id := sender.streamSessionID
		entry.streamSessionID = headlessHex(id[:], context.temp_allocator)
		entry.twice = sync.atomic_load(&sender.twice)
		stats := SoundSender_stats(sender)
		entry.framesCaptured = stats.framesCaptured
		entry.encodeErrors = stats.encodeErrors
		entry.encodeTotalUS = stats.encodeTotalUS
		entry.encodeMaxUS = stats.encodeMaxUS
		entry.framesSent = stats.framesSent
		entry.bytesSent = stats.bytesSent
		entry.framesNoKey = stats.framesNoKey
		entry.framesSealFailed = stats.framesSealFailed
		entry.framesNotJoined = stats.framesNotJoined
		entry.fragmentsFailed = stats.sendsFailed
		entry.copiesSent = stats.copiesSent
		entry.framesSilent = stats.framesSilent
		entry.framesPaused = stats.framesPaused
		entry.framesTooFast = stats.framesTooFast
		entry.framesLost = stats.framesLost
		entry.copiesLost = stats.copiesLost
		when HAYCHAT_TEST_FAULTS {
			entry.lastPacket = fmt.tprintf("%016x", stats.lastPacket)
		}
		entry.relayDropped = headlessVideoRelayDrops(
			relayDrops,
			.ScreenSound,
			local.streamDrops,
			false,
		)
		entry.relaySessionDropped = headlessVideoRelayDrops(
			relayDrops,
			.ScreenSound,
			local.sessionDrops,
			true,
		)
	}
	append(list, entry)
}

// Appends the sounds that this client listens to, and returns what it dropped of them.
headlessSoundAppendRemotes :: proc(
	state: ^State,
	session: ^VideoSession,
	list: ^[dynamic]HeadlessVideoRemoteJSON,
) -> []HeadlessVideoSoundDropsJSON {
	drops := make([dynamic]HeadlessVideoSoundDropsJSON, 0, 4, context.temp_allocator)
	snapshot: [SOUND_LISTENS_MAX]SoundPlayStats
	count := SoundPlayout_stats(&session.sound, &snapshot)
	for &stats in snapshot[:count] {
		entry := HeadlessVideoRemoteJSON {
			userID            = stats.userID,
			kind              = HEADLESS_VIDEO_KIND_NAMES[.ScreenSound],
			streamSessionID   = headlessHex(stats.streamSessionID[:], context.temp_allocator),
			fragments         = stats.frames,
			bytes             = stats.bytes,
			duplicates        = stats.duplicates,
			late              = stats.late,
			framesComplete    = stats.received,
			fragmentsAsked    = stats.asked,
			fragmentsRepaired = stats.repaired,
			nacksSent         = stats.nacksSent,
			repairRTTMS       = int(stats.rttMS),
			framesSkipped     = stats.skipped,
			decodeErrors      = stats.decodeErrors,
			openFailures      = stats.drops[.OpenFailed],
			notSealed         = stats.drops[.NotSealed],
			noKey             = stats.drops[.NoKey],
			playing           = stats.playing,
			framesPlayed      = stats.played,
			framesConcealed   = stats.concealed,
			framesHeld        = stats.held,
			pauses            = stats.pauses,
			depthMS           = stats.delayMS,
			wantedDepthMS     = stats.wantedMS,
			latenessMS        = stats.latenessMS,
			frequencyRatio    = stats.ratio,
			offsetMS          = stats.earlyMS,
			hasOffset         = stats.hasEarly,
		}
		dropped := HeadlessVideoSoundDropsJSON {
			userID  = stats.userID,
			reasons = make(map[string]u64, allocator = context.temp_allocator),
		}
		for count, reason in stats.drops {
			if count > 0 {
				dropped.reasons[fmt.tprintf("%v", reason)] = count
			}
		}
		if len(dropped.reasons) > 0 {
			append(&drops, dropped)
		}
		for sub in state.video.sound.subscriptions {
			if sub.userID == stats.userID {
				entry.sent = HEADLESS_VIDEO_QUALITY_NAMES[sub.sent]
				entry.wanted = entry.sent
			}
		}
		append(list, entry)
	}
	return drops[:]
}

// ── To the server directly ────────────────────────────────────────

// What 128 kbps makes of 20 ms. The bytes are no Opus packet.
HEADLESS_SOUND_FRAME_BYTES :: 320
// A second's: more at once would overdraw the relay's bucket for the stream.
HEADLESS_SOUND_FRAMES_MAX :: common.VIDEO_SOUND_FRAMES_PER_SECOND
HEADLESS_SOUND_FRAME_TICKS :: common.VIDEO_TIMESTAMP_RATE / common.VIDEO_SOUND_FRAMES_PER_SECOND

// Sends request about sound in the joined voice room and answers the command. false when it could
// not.
@(private = "file")
headlessSoundControl :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	request: VideoControlRequest,
) -> bool {
	session := harness.state.video.session
	if session == nil {
		headlessWriteError(harness, command.name, VIDEO_NOT_IN_VOICE_MESSAGE)
		return false
	}
	request := request
	request.roomID = session.roomID
	request.streamKind = .ScreenSound
	if !VideoSession_sendControl(session, request) {
		headlessWriteError(harness, command.name, "the request could not be sent")
		return false
	}
	headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
	return true
}

headlessCommandSoundAnnounce :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	switch command.args[0] {
	case "on":
	case "off":
		_ = headlessSoundControl(harness, command, {kind = .Stop})
		return
	case:
		headlessSoundUsage(harness, command)
		return
	}
	sessionID, ok := common.generateVideoStreamSessionID()
	if !ok {
		headlessWriteError(harness, command.name, "no randomness for a stream's ID")
		return
	}
	request := VideoControlRequest {
		kind            = .Start,
		streamSessionID = sessionID,
		temporalLayers  = 1,
	}
	if headlessSoundControl(harness, command, request) {
		harness.soundFrames = 0
	}
}

// sound-ask USER_ID on|off.
headlessCommandSoundAsk :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	userID, ok := headlessParseNumber(command.args[0])
	quality := common.VideoQuality.Off
	switch command.args[1] {
	case "on":
		quality = .Full
	case "off":
	case:
		ok = false
	}
	if !ok || userID == 0 {
		headlessSoundUsage(harness, command)
		return
	}
	_ = headlessSoundControl(
		harness,
		command,
		{kind = .Subscribe, userID = userID, quality = quality},
	)
}

// Sends one frame of made-up sound. Needs the worker lock.
@(private = "file")
headlessSoundSendFrame :: proc(session: ^VideoSession, frameNumber: u32) -> bool {
	plaintext: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	datagram: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	payload: [HEADLESS_SOUND_FRAME_BYTES]u8
	for &value, index in payload {
		value = u8(int(frameNumber) + index)
	}
	return ClientServerTransport_sendVideoFragment(
		session.transport,
		common.ClientVideoFragment {
			roomId = u32(session.roomID),
			kind = .ScreenSound,
			codec = .Opus,
			frameNumber = frameNumber,
			fragmentCount = 1,
			timestamp = frameNumber * HEADLESS_SOUND_FRAME_TICKS,
			payload = payload[:],
		},
		plaintext[:],
		datagram[:],
	)
}

// sound-send COUNT: COUNT frames, each a second time after the next one, as a sharer does (S19).
headlessCommandSoundSend :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	count, ok := headlessParseNumber(command.args[0], HEADLESS_SOUND_FRAMES_MAX)
	if !ok || count == 0 {
		headlessSoundUsage(harness, command)
		return
	}
	session := harness.state.video.session
	if session == nil {
		headlessWriteError(harness, command.name, VIDEO_NOT_IN_VOICE_MESSAGE)
		return
	}
	if session.encryption.enabled {
		headlessWriteError(harness, command.name, "made-up sound is for rooms without encryption")
		return
	}
	sent := false
	{
		ClientNetworkWorker_lock(session.worker)
		defer ClientNetworkWorker_unlock(session.worker)
		transport := session.transport
		if ClientServerTransport_videoBindingIsLive(transport) &&
		   transport.video.session == session {
			sent = true
			first := harness.soundFrames
			for frame in first ..= first + u32(count) {
				if frame < first + u32(count) {
					sent &&= headlessSoundSendFrame(session, frame)
				}
				if frame > first {
					sent &&= headlessSoundSendFrame(session, frame - 1)
				}
			}
			ClientServerTransport_flushVideo(transport)
			harness.soundFrames += u32(count)
		}
	}
	if !sent {
		headlessWriteError(harness, command.name, "the sound could not be sent")
		return
	}
	headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
}
