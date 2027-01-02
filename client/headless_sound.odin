package client

// The sound of a shared screen in the headless harness (#226, docs/testing-harness.md "Video"). No
// client captures or plays such sound yet, so these commands speak to the server directly: they
// start a stream beside this client's own screen, send made-up frames on it and ask for somebody
// else's. They are for proofs of the server and of the clients that must show nothing of it.

import "../common"
import "core:fmt"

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

// sound-start: starts a stream of sound; video_bitrate or video_rejected answers.
headlessCommandSoundStart :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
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

headlessCommandSoundStop :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	_ = headlessSoundControl(harness, command, {kind = .Stop})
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
		headlessWriteError(
			harness,
			command.name,
			fmt.tprintf("usage: %s", command.command.usage),
		)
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
		headlessWriteError(
			harness,
			command.name,
			fmt.tprintf("usage: %s", command.command.usage),
		)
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
