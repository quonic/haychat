package server

import "../common"
import "core:encoding/cbor"
import "core:time"

// Uploads of large key envelopes in parts (#86 package MD4, protocol 55,
// common/envelope_parts.odin). The first packet is a ClientRoomKeyEnvelope or ClientVoiceKey with
// leaf hashes, which router_room_keys.odin and voice.odin check; the wraps come here. A room key is
// stored once every wrap is there, in one piece as before. A voice key's wraps are passed on as
// they come (VoiceStoredKey), so nothing of it waits here.

EnvelopeUploadKind :: enum u8 {
	None,
	RoomKey,
	VoiceKey,
}

// A session's upload. Zero is none; free it with EnvelopeUpload_deinit.
EnvelopeUpload :: struct {
	kind:        EnvelopeUploadKind,
	// When its latest packet came.
	lastAt:      time.Tick,
	// RoomKey: the first packet, without its envelope and leafHashes, and the wraps so far (owned).
	roomKey:     common.ClientRoomKeyEnvelopePayload,
	parts:       common.EnvelopeParts,
	// VoiceKey: the room in whose voice the session's stored key still lacks wraps.
	voiceRoomID: int,
}

EnvelopeUpload_deinit :: proc(upload: ^EnvelopeUpload) {
	common.EnvelopeParts_deinit(&upload.parts)
	upload^ = {}
}

// Ends the uploads that have stood still for ENVELOPE_PARTS_SECONDS. A voice key keeps the wraps it
// has: whoever got none asks for one.
MainRouterState_expireEnvelopeUploads :: proc(state: ^MainRouterState, now: time.Tick) {
	for _, &session in state.peerSessions {
		if session.upload.kind != .None &&
		   time.tick_diff(session.upload.lastAt, now) >=
			   common.ENVELOPE_PARTS_SECONDS * time.Second {
			EnvelopeUpload_deinit(&session.upload)
		}
	}
}

// ClientEnvelopeWraps. Without an upload they are dropped without an answer: the first packet may
// have been refused while they were on their way.
MainRouterState_handleClientEnvelopeWraps :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated envelope upload")
		return
	}
	if session.upload.kind == .None {
		return
	}
	session.upload.lastAt = time.tick_now()
	invalid :=
		session.upload.kind == .RoomKey \
		? common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE \
		: common.VOICE_KEY_INVALID_MESSAGE
	req: common.ClientEnvelopeWrapsPayload
	err := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	defer common.ClientEnvelopeWrapsPayload_deinit(&req)
	taken := err == nil
	complete := false
	switch session.upload.kind {
	case .None:
	case .RoomKey:
		parts := &session.upload.parts
		taken = taken && common.EnvelopeParts_add(parts, int(req.position), req.wraps)
		complete = taken && common.EnvelopeParts_isComplete(session.upload.parts)
		if complete {
			// The whole envelope goes on; the upload keeps nothing of it.
			upload := session.upload
			session.upload = {}
			header := upload.roomKey
			header.envelope = upload.parts.envelope
			upload.parts.envelope = nil
			EnvelopeUpload_deinit(&upload)
			taken = MainRouterState_storeRoomKeyEnvelope(
				pm,
				state,
				peerID,
				&header,
				common.SEALED_ENVELOPE_MAX_WRAPS,
			)
			common.ClientRoomKeyEnvelopePayload_deinit(&header)
		}
	case .VoiceKey:
		taken, complete = MainRouterState_voiceTakeWraps(
			pm,
			state,
			peerID,
			session.upload.voiceRoomID,
			taken ? int(req.position) : -1,
			req.wraps,
		)
		if complete {
			EnvelopeUpload_deinit(&session.upload)
		}
	}
	if !taken {
		EnvelopeUpload_deinit(&session.upload)
		MainRouterState_sendProtocolError(pm, state, peerID, invalid)
	}
}
