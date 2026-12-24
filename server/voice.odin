package server

import "../common"
import "core:encoding/cbor"
import "core:time"

// The voice control plane (voice-rooms-design.md 4.2). The router is the single source of truth
// for who is in which room's voice session: joining needs the database membership check, and
// the participant list goes to room members over the reliable channel. Every change is pushed
// to the network thread as a full NetworkVoiceRoute, and the VoiceRelay there moves the frames
// (voice_relay.odin). The router never sees a frame and never touches voice crypto after it
// hands a session's voice halves over at auth success.
//
// One voice session per user (Q2, protocol 13): a voice session belongs to a client session,
// but an account has at most one, so a participant list names each user once. A join the user
// asked for takes voice over from the account's other session (ServerVoiceLeft "joined voice on
// another device"). The client's automatic re-join after a reconnect (ClientJoinVoice.rejoin)
// replaces only a session with the same device ID, a stale one the server has not timed out
// yet, and is refused while another device is in voice, so a laptop coming back from a network
// drop never pulls voice away from the phone the user switched to.
//
// Encrypted rooms (protocol 21, e2ee-voice-design.md 3.3): voice is end to end encrypted. Every
// participant sends its VoiceKey envelope as ClientVoiceKey; the router checks it (structure,
// kind, the signature against the session's identity key over every field of the voice key
// AAD, no wrap for the sender), accepts it only from a session in that room's voice and only
// for the room's current log version, and keeps the latest one per participant here, in memory
// only: never in the database, and forgotten when the participant leaves voice, is taken over,
// evicted or disconnects, or when the log moves past its epoch. An accepted key goes to every
// other session in the room's voice as ServerVoiceKey, and a session whose join is acknowledged
// gets every other participant's current key right after its participant list. Listeners ask
// a speaker for a new key with ClientRequestVoiceKey, relayed as ServerVoiceKeyRequest at most
// once per requester and speaker every VOICE_KEY_REQUEST_INTERVAL_SECONDS. The router never
// sees a voice key, only envelopes it cannot open.

// Reasons sent to people in ServerVoiceJoinRejected and ServerVoiceLeft.
VOICE_REJECT_NOT_AUTHENTICATED :: "not authenticated"
VOICE_REJECT_INVALID_ROOM :: "invalid room"
VOICE_REJECT_DISABLED :: "voice is disabled"
VOICE_REJECT_NOT_MEMBER :: "not a room member"
VOICE_REJECT_FULL :: "voice room is full"
VOICE_REJECT_UNAVAILABLE :: "voice is unavailable, try again"
VOICE_REJECT_INVALID_DEVICE :: "invalid voice device ID"
VOICE_REJECT_ACTIVE_ON_OTHER_DEVICE :: "voice is active on another device"
VOICE_LEFT_JOINED_OTHER_ROOM :: "joined another voice room"
VOICE_LEFT_REMOVED_FROM_ROOM :: "removed from the room"
VOICE_LEFT_ROOM_DELETED :: "the room was deleted"
VOICE_LEFT_JOINED_ON_OTHER_DEVICE :: "joined voice on another device"
// Protocol 14: a join of a text-only room is refused, and editing a room to text-only removes
// its participants, with the same sentence.
VOICE_REJECT_TEXT_ONLY :: "voice is disabled in this room"
VOICE_LEFT_TEXT_ONLY :: VOICE_REJECT_TEXT_ONLY

VoiceParticipantState :: struct {
	peerID:   u32,
	userID:   int,
	muted:    bool,
	deafened: bool,
	// The device ID the session joined with. Compared only when an automatic re-join of the
	// same user arrives, never sent to anyone.
	deviceID: common.VoiceDeviceID,
	// Protocol 24 (#96): the account lacks SpeakInVoice in the room, so the relay drops this
	// session's frames. The join is not refused: the session still listens. Set from the join
	// check and from every ServerListRooms the router sends the account
	// (MainRouterState_voiceUpdateSpeakPermissions), so it follows grant and role changes.
	speakDenied: bool,
	// Protocol 36 (video): the account's room permissions from the same sources as speakDenied,
	// which decide ShareCamera and ShareScreen, and the session's video request limits.
	permissions: common.RoomPermissions,
	video:       VideoParticipantLimits,
}

// A participant's current voice key envelope (protocol 21), as the router accepted it.
// Protocol 49: a whole version 3 envelope, the core its first coreLength bytes and the wraps
// after it, and the hash tree over them; each recipient is sent the core, its own wrap (PQ2) and
// that wrap's path. Free with VoiceStoredKey_deinit.
VoiceStoredKey :: struct {
	peerID:         u32,
	userID:         int,
	epoch:          int,
	voiceSessionID: common.VoiceSessionID,
	generation:     u32,
	createdAt:      i64,
	envelope:       []u8, // owned
	coreLength:     int,
	tree:           ^common.EnvelopeTree, // owned
}

VoiceStoredKey_deinit :: proc(key: ^VoiceStoredKey) {
	delete(key.envelope)
	free(key.tree)
	key^ = {}
}

// When a requester last had a key request relayed to a speaker.
VoiceKeyRequestStamp :: struct {
	requesterPeerID: u32,
	senderUserID:    int,
	at:              time.Tick,
}

VoiceRoomState :: struct {
	roomID:        int,
	participants:  [dynamic]VoiceParticipantState, // small: linear scans are fine
	// Protocol 21: whether the room is encrypted (from the join check), its member log version
	// (the epoch a voice key must name; from the join check and every ServerRoomLog fan-out), the
	// participants' current keys and the key requests' rate limit.
	encrypted:     bool,
	logVersion:    int,
	// Protocol 36: the room type from the latest join check, for ClientVideoStart.
	roomType:      common.RoomType,
	keys:          [dynamic]VoiceStoredKey,
	requestStamps: [dynamic]VoiceKeyRequestStamp,
	// Who hears about this room's participant changes. Leaves, mute changes and disconnects
	// use this cached member list instead of asking the database again (the design left the
	// choice to this step): a leave or a disconnect must fan out even while the database is
	// slow or restarting, and a mute toggle should not cost a query. The cache is exact for
	// every event the router sees: each join check replaces it with the database's list, a
	// room list or an added member adds the user (a new account joins every room, and its
	// client lists rooms before it can see this one), and a member removal takes the user out.
	memberUserIDs: [dynamic]int,
}

VoiceRoomState_deinit :: proc(room: ^VoiceRoomState) {
	delete(room.participants)
	delete(room.memberUserIDs)
	for &key in room.keys {
		VoiceStoredKey_deinit(&key)
	}
	delete(room.keys)
	delete(room.requestStamps)
	room^ = {}
}

// Forgets the stored keys and request stamps of sessions that are no longer participants.
VoiceRoomState_pruneKeys :: proc(room: ^VoiceRoomState) {
	for index := 0; index < len(room.keys); index += 1 {
		if !VoiceRoomState_hasParticipant(room^, room.keys[index].peerID) {
			VoiceStoredKey_deinit(&room.keys[index])
			ordered_remove(&room.keys, index)
			index -= 1
		}
	}
	for index := 0; index < len(room.requestStamps); index += 1 {
		if !VoiceRoomState_hasParticipant(room^, room.requestStamps[index].requesterPeerID) {
			ordered_remove(&room.requestStamps, index)
			index -= 1
		}
	}
}

VoiceRoomState_hasParticipant :: proc(room: VoiceRoomState, peerID: u32) -> bool {
	for participant in room.participants {
		if participant.peerID == peerID {
			return true
		}
	}
	return false
}

// Drops the stored keys of epochs before the room's log version, so no joiner gets one.
VoiceRoomState_dropStaleKeys :: proc(room: ^VoiceRoomState) {
	for index := 0; index < len(room.keys); index += 1 {
		if room.keys[index].epoch < room.logVersion {
			VoiceStoredKey_deinit(&room.keys[index])
			ordered_remove(&room.keys, index)
			index -= 1
		}
	}
}

// Frees every voice room and both maps. MainRouterState_deinit and the network-stop reset use it.
MainRouterState_voiceFreeState :: proc(state: ^MainRouterState) {
	for _, &room in state.voiceRooms {
		VoiceRoomState_deinit(&room)
	}
	delete(state.voiceRooms)
	delete(state.peerVoiceRoom)
	state.voiceRooms = nil
	state.peerVoiceRoom = nil
}

// Drops all voice state when the network service stops: every peer is disconnected with it, so
// there is nobody to tell. NetworkVoiceReset makes the network thread forget its sessions and
// routes too, including any that are still queued from before the stop.
MainRouterState_voiceReset :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	MainRouterState_videoReset(state)
	MainRouterState_voiceFreeState(state)
	state.voiceRooms = make(map[int]VoiceRoomState)
	state.peerVoiceRoom = make(map[u32]int)
	IPC_Server_send(&pm.config.networkSocket, pm.config.networkFd, NetworkVoiceReset{})
}

MainRouterState_voiceCounts :: proc(state: ^MainRouterState) -> (rooms: int, participants: int) {
	for _, room in state.voiceRooms {
		participants += len(room.participants)
	}
	return len(state.voiceRooms), participants
}

// Moves a session's voice halves to the network thread right after ServerAuthSuccess. send and
// receive are wiped here, and the local message copy after it is queued, so the queued message
// is the only copy until the relay takes it over.
MainRouterState_sendVoiceSessionOpen :: proc(
	pm: ^ProcessManager,
	peerID: u32,
	userID: int,
	sessionID: common.SessionID,
	send: ^common.ChannelSendState,
	receive: ^common.VoiceReceiveState,
) {
	msg := NetworkVoiceSessionOpen {
		peerId    = peerID,
		userId    = userID,
		sessionID = sessionID,
		send      = send^,
		receive   = receive^,
	}
	common.ChannelSendState_wipe(send)
	common.VoiceReceiveState_wipe(receive)
	IPC_Server_send(&pm.config.networkSocket, pm.config.networkFd, msg)
	common.ChannelSendState_wipe(&msg.send)
	common.VoiceReceiveState_wipe(&msg.receive)
}

// Sends the network thread roomID's complete recipient set; an empty set removes the room.
MainRouterState_voiceSendRoute :: proc(pm: ^ProcessManager, state: ^MainRouterState, roomID: int) {
	members: []NetworkVoiceRouteMember
	if room, ok := state.voiceRooms[roomID]; ok && len(room.participants) > 0 {
		members = make([]NetworkVoiceRouteMember, len(room.participants))
		for participant, index in room.participants {
			members[index] = NetworkVoiceRouteMember {
				peerId      = participant.peerID,
				muted       = participant.muted,
				deafened    = participant.deafened,
				speakDenied = participant.speakDenied,
			}
		}
	}
	encrypted := false
	if room, ok := state.voiceRooms[roomID]; ok {
		encrypted = room.encrypted
	}
	IPC_Server_send(
		&pm.config.networkSocket,
		pm.config.networkFd,
		NetworkVoiceRoute{roomId = roomID, members = members, encrypted = encrypted},
	)
}

// Whether peerID's own session is in roomID's voice: what ServerVoiceParticipants tells that
// session in recipientJoined, so a client completes its join only on its own acknowledgement.
MainRouterState_voicePeerIsInRoom :: proc(
	state: ^MainRouterState,
	peerID: u32,
	roomID: int,
) -> bool {
	inRoomID, inVoice := state.peerVoiceRoom[peerID]
	return inVoice && inRoomID == roomID
}

// Builds roomID's full participant set. The nicknames are borrowed from the peer sessions, so
// the caller frees only the array (delete(payload.participants)), right after sending.
// recipientJoined is left false; senders set it per recipient session.
MainRouterState_voiceBuildParticipants :: proc(
	state: ^MainRouterState,
	room: VoiceRoomState,
) -> common.ServerVoiceParticipantsPayload {
	payload := common.ServerVoiceParticipantsPayload {
		roomId       = room.roomID,
		participants = make([dynamic]common.VoiceParticipant, 0, len(room.participants)),
	}
	for participant in room.participants {
		session, _ := MainRouterState_getPeerSession(state, participant.peerID)
		append(
			&payload.participants,
			common.VoiceParticipant {
				userId = participant.userID,
				nickname = session.clientNickname,
				muted = participant.muted,
				deafened = participant.deafened,
			},
		)
	}
	return payload
}

// Tells the network thread and every live session of every room member about roomID's current
// participants, then drops the room if nobody is left. The empty set still goes out, so clients
// clear the room. skipPeerID (0 for none) is a session that is going away and must not be sent
// anything.
MainRouterState_voiceRoomChanged :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	skipPeerID: u32 = 0,
) {
	MainRouterState_voiceSendRoute(pm, state, roomID)
	room, ok := &state.voiceRooms[roomID]
	if !ok {
		MainRouterState_videoRoomSync(pm, state, roomID, skipPeerID)
		return
	}
	VoiceRoomState_pruneKeys(room)

	payload := MainRouterState_voiceBuildParticipants(state, room^)
	defer delete(payload.participants)
	for recipientPeerID, recipientSession in state.peerSessions {
		if recipientPeerID != skipPeerID &&
		   recipientSession.isAuthenticated &&
		   MainRouterState_hasRecipientUserID(
			   room.memberUserIDs[:],
			   recipientSession.authenticatedUserID,
		   ) {
			payload.recipientJoined = MainRouterState_voicePeerIsInRoom(
				state,
				recipientPeerID,
				roomID,
			)
			MainRouterState_sendPeerMessage(
				pm,
				state,
				recipientPeerID,
				.ServerVoiceParticipants,
				payload,
			)
		}
	}

	if len(room.participants) == 0 {
		VoiceRoomState_deinit(room)
		delete_key(&state.voiceRooms, roomID)
	}
	// Protocol 36: streams of sessions that left end, and viewers follow the participants.
	MainRouterState_videoRoomSync(pm, state, roomID, skipPeerID)
}

// peerID's participant entry, if it is in voice.
MainRouterState_voiceFindParticipant :: proc(
	state: ^MainRouterState,
	peerID: u32,
) -> (
	participant: VoiceParticipantState,
	found: bool,
) {
	roomID, inVoice := state.peerVoiceRoom[peerID]
	if !inVoice {
		return {}, false
	}
	room, ok := state.voiceRooms[roomID]
	if !ok {
		return {}, false
	}
	for candidate in room.participants {
		if candidate.peerID == peerID {
			return candidate, true
		}
	}
	return {}, false
}

// Takes peerID out of its voice room without telling anyone, and reports which room it was in.
MainRouterState_voiceRemoveParticipant :: proc(
	state: ^MainRouterState,
	peerID: u32,
) -> (
	roomID: int,
	removed: bool,
) {
	roomID, removed = state.peerVoiceRoom[peerID]
	if !removed {
		return 0, false
	}
	delete_key(&state.peerVoiceRoom, peerID)
	if room, ok := &state.voiceRooms[roomID]; ok {
		for index := 0; index < len(room.participants); index += 1 {
			if room.participants[index].peerID == peerID {
				ordered_remove(&room.participants, index)
				index -= 1
			}
		}
		VoiceRoomState_pruneKeys(room)
	}
	return roomID, true
}

// Ends peerID's voice session, if it has one, and fans the change out. A session that is going
// away (disconnect, protocol violation) passes skipSelf, so it is sent nothing.
MainRouterState_voiceLeave :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	skipSelf := false,
) {
	roomID, removed := MainRouterState_voiceRemoveParticipant(state, peerID)
	if !removed {
		return
	}
	MainRouterState_voiceRoomChanged(pm, state, roomID, peerID if skipSelf else 0)
}

MainRouterState_voiceAddMemberUserID :: proc(room: ^VoiceRoomState, userID: int) {
	if !MainRouterState_hasRecipientUserID(room.memberUserIDs[:], userID) {
		append(&room.memberUserIDs, userID)
	}
}

// Records that userID is a member of roomID, if that room has voice. See memberUserIDs.
MainRouterState_voiceNoteRoomMember :: proc(state: ^MainRouterState, roomID: int, userID: int) {
	if room, ok := &state.voiceRooms[roomID]; ok {
		MainRouterState_voiceAddMemberUserID(room, userID)
	}
}

MainRouterState_sendVoiceJoinRejected :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	roomID: int,
	reason: string,
) {
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		.ServerVoiceJoinRejected,
		common.ServerVoiceJoinRejectedPayload{roomId = roomID, reason = reason},
	)
}

MainRouterState_sendVoiceLeft :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	roomID: int,
	reason: string,
) {
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		.ServerVoiceLeft,
		common.ServerVoiceLeftPayload{roomId = roomID, reason = reason},
	)
}

// ClientJoinVoice: cheap checks here, then the database membership check. The rest happens in
// MainRouterState_handleJoinVoiceMemberCheckResult.
MainRouterState_handleClientJoinVoice :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientJoinVoicePayload
	defer common.ClientJoinVoicePayload_deinit(&req)
	if cbor.unmarshal(payload, &req) != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientJoinVoice payload")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendVoiceJoinRejected(
			pm,
			state,
			peerID,
			req.roomId,
			VOICE_REJECT_NOT_AUTHENTICATED,
		)
		return
	}
	if !pm.config.voiceEnabled {
		MainRouterState_sendVoiceJoinRejected(pm, state, peerID, req.roomId, VOICE_REJECT_DISABLED)
		return
	}
	if req.roomId <= 0 {
		MainRouterState_sendVoiceJoinRejected(
			pm,
			state,
			peerID,
			req.roomId,
			VOICE_REJECT_INVALID_ROOM,
		)
		return
	}
	// A malformed device ID is the client's mistake, not an attack worth a disconnect: refuse
	// the join and keep the session.
	deviceID, deviceOK := common.voiceDeviceIDFromHex(req.deviceId)
	if !deviceOK {
		MainRouterState_sendVoiceJoinRejected(
			pm,
			state,
			peerID,
			req.roomId,
			VOICE_REJECT_INVALID_DEVICE,
		)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoomMemberListRequest {
			roomId = req.roomId,
			userId = session.authenticatedUserID,
		},
		PendingDBRequest {
			requestType = .JoinVoiceMemberCheck,
			roomID = req.roomId,
			voiceMuted = req.muted,
			voiceDeafened = req.deafened,
			voiceRejoin = req.rejoin,
			voiceDeviceID = deviceID,
		},
	)
}

MainRouterState_handleJoinVoiceMemberCheckResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	peerID := request.peerID
	roomID := request.roomID
	session, sessionOK := MainRouterState_getPeerSession(state, peerID)
	if !sessionOK || !session.isAuthenticated {
		return // the session ended while the check ran
	}
	members, membersOK := response.result.(common.DatabaseRoomMemberListResult)
	if !response.success || !membersOK {
		MainRouterState_sendVoiceJoinRejected(pm, state, peerID, roomID, VOICE_REJECT_UNAVAILABLE)
		return
	}
	if !members.roomFound ||
	   !MainRouterState_hasRecipientUserID(members.userIDs[:], session.authenticatedUserID) {
		MainRouterState_sendVoiceJoinRejected(pm, state, peerID, roomID, VOICE_REJECT_NOT_MEMBER)
		return
	}
	// After the membership check, so the refusal tells a non-member nothing about the room.
	// Encrypted rooms are joined like any other (protocol 21): their voice is end to end
	// encrypted, and a participant that never sends a key is simply unheard.
	if !common.roomTypeAllowsVoice(members.roomType) {
		MainRouterState_sendVoiceJoinRejected(pm, state, peerID, roomID, VOICE_REJECT_TEXT_ONLY)
		return
	}

	// The account's other session in voice, if any (one at most, but the scan does not rely on
	// it). The decisions come first, before anything changes, so a refused join leaves every
	// session where it was.
	userID := session.authenticatedUserID
	// The router loop never frees the temporary allocator, so this uses the heap and frees
	// itself; a per-join temporary allocation would grow for as long as the server runs.
	otherPeerIDs := make([dynamic]u32, 0, 1)
	defer delete(otherPeerIDs)
	otherInTarget := 0
	for otherPeerID, otherRoomID in state.peerVoiceRoom {
		if otherPeerID == peerID {
			continue
		}
		participant, found := MainRouterState_voiceFindParticipant(state, otherPeerID)
		if !found || participant.userID != userID {
			continue
		}
		// An automatic re-join never takes voice from another device; it replaces only a
		// session of its own device that the server has not seen go yet.
		if request.voiceRejoin && participant.deviceID != request.voiceDeviceID {
			MainRouterState_sendVoiceJoinRejected(
				pm,
				state,
				peerID,
				roomID,
				VOICE_REJECT_ACTIVE_ON_OTHER_DEVICE,
			)
			return
		}
		append(&otherPeerIDs, otherPeerID)
		if otherRoomID == roomID {
			otherInTarget += 1
		}
	}

	currentRoomID, inVoice := state.peerVoiceRoom[peerID]
	if !inVoice || currentRoomID != roomID {
		// Checked before leaving the current room, so a refused switch keeps the session where
		// it was. A session this join replaces frees its place.
		if room, ok := state.voiceRooms[roomID];
		   ok && len(room.participants) - otherInTarget >= pm.config.voiceMaxParticipants {
			MainRouterState_sendVoiceJoinRejected(pm, state, peerID, roomID, VOICE_REJECT_FULL)
			return
		}
	}

	// Take voice over from the account's other session. Its room gets its own route and
	// participant update unless it is the room being joined, whose update below already shows
	// the replacement, so the user never shows twice or drops out of the list in between.
	for otherPeerID in otherPeerIDs {
		MainRouterState_videoEndPeerStreams(
			pm,
			state,
			otherPeerID,
			VOICE_LEFT_JOINED_ON_OTHER_DEVICE,
		)
		otherRoomID, _ := MainRouterState_voiceRemoveParticipant(state, otherPeerID)
		MainRouterState_sendVoiceLeft(
			pm,
			state,
			otherPeerID,
			otherRoomID,
			VOICE_LEFT_JOINED_ON_OTHER_DEVICE,
		)
		if otherRoomID != roomID {
			MainRouterState_voiceRoomChanged(pm, state, otherRoomID)
		}
	}

	if inVoice && currentRoomID != roomID {
		MainRouterState_voiceRemoveParticipant(state, peerID)
		MainRouterState_sendVoiceLeft(
			pm,
			state,
			peerID,
			currentRoomID,
			VOICE_LEFT_JOINED_OTHER_ROOM,
		)
		MainRouterState_voiceRoomChanged(pm, state, currentRoomID)
	}

	if roomID not_in state.voiceRooms {
		state.voiceRooms[roomID] = VoiceRoomState {
			roomID = roomID,
		}
	}
	room := &state.voiceRooms[roomID]
	// Protocol 24: without SpeakInVoice the session joins but is not heard.
	speakDenied := .SpeakInVoice not_in members.permissions
	// A repeated join of the same room only updates the mute and deafen flags.
	found := false
	for &participant in room.participants {
		if participant.peerID == peerID {
			participant.muted = request.voiceMuted
			participant.deafened = request.voiceDeafened
			participant.deviceID = request.voiceDeviceID
			participant.speakDenied = speakDenied
			participant.permissions = members.permissions
			found = true
		}
	}
	if !found {
		append(
			&room.participants,
			VoiceParticipantState {
				peerID = peerID,
				userID = session.authenticatedUserID,
				muted = request.voiceMuted,
				deafened = request.voiceDeafened,
				deviceID = request.voiceDeviceID,
				speakDenied = speakDenied,
				permissions = members.permissions,
			},
		)
		state.peerVoiceRoom[peerID] = roomID
	}
	clear(&room.memberUserIDs)
	append(&room.memberUserIDs, ..members.userIDs[:])
	room.encrypted = members.encrypted
	room.roomType = members.roomType
	// The join check read the log version before any append the router applied since, so
	// take the newest of the two (#77): a key at the epoch the members have seen must pass.
	logVersion := max(members.logVersion, state.roomLogVersions[roomID])
	if logVersion > room.logVersion {
		room.logVersion = logVersion
		VoiceRoomState_dropStaleKeys(room)
	}
	MainRouterState_voiceRoomChanged(pm, state, roomID)
	// Right after the list that acknowledges the join: every other participant's current key,
	// then (protocol 36) the room's video streams, if it has any.
	MainRouterState_voiceSendStoredKeys(pm, state, roomID, peerID)
	MainRouterState_videoSendStreamsTo(pm, state, peerID, roomID)
}

MainRouterState_handleClientLeaveVoice :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientLeaveVoicePayload
	if cbor.unmarshal(payload, &req) != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientLeaveVoice payload")
		return
	}
	// Leaving when not in voice is a no-op: the client may race a server-side eviction.
	MainRouterState_voiceLeave(pm, state, peerID)
}

MainRouterState_handleClientVoiceState :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVoiceStatePayload
	if cbor.unmarshal(payload, &req) != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientVoiceState payload")
		return
	}
	roomID, inVoice := state.peerVoiceRoom[peerID]
	if !inVoice {
		return // the client may race an eviction; it re-sends its flags with the next join
	}
	room, ok := &state.voiceRooms[roomID]
	if !ok {
		return
	}
	changed := false
	for &participant in room.participants {
		if participant.peerID == peerID &&
		   (participant.muted != req.muted || participant.deafened != req.deafened) {
			participant.muted = req.muted
			participant.deafened = req.deafened
			changed = true
		}
	}
	if changed {
		MainRouterState_voiceRoomChanged(pm, state, roomID)
	}
}

// Protocol 24 (#96): userID's permissions in its rooms, from a ServerListRooms the router just
// sent that account. Each of its voice sessions in one of those rooms takes the room's
// SpeakInVoice, and a room whose flags changed gets a new route, so the relay drops or forwards
// the session's frames from then on. Nobody is told: the account's own client reads the
// permission from the room list.
MainRouterState_voiceUpdateSpeakPermissions :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	rooms: []common.RoomSummary,
) {
	for summary in rooms {
		room, ok := &state.voiceRooms[summary.id]
		if !ok {
			continue
		}
		speakDenied := .SpeakInVoice not_in summary.myPermissions
		changed := false
		sharingLost := false
		for &participant in room.participants {
			if participant.userID != userID {
				continue
			}
			if participant.speakDenied != speakDenied {
				participant.speakDenied = speakDenied
				changed = true
			}
			// Protocol 36: ShareCamera and ShareScreen follow the same grants (V21).
			lost := participant.permissions - summary.myPermissions
			if .ShareCamera in lost || .ShareScreen in lost {
				sharingLost = true
			}
			participant.permissions = summary.myPermissions
		}
		if changed {
			MainRouterState_voiceSendRoute(pm, state, summary.id)
		}
		if sharingLost {
			MainRouterState_videoCheckPermissions(pm, state, summary.id)
		}
	}
}

// #276: what else of voice userID's room list, which the router is about to send, says about rooms
// with a voice session: one that is text-only now has none, one the account is no longer a member
// of ends its voice there, one it is a member of counts it as one, and an encrypted room's member
// log version is at least the list's. All of it is known already unless the answer to the
// request that changed it was lost with the database connection. The database worker answers in
// order, so a list is never older than a change the router has heard of.
MainRouterState_voiceFollowRoomList :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	rooms: []common.RoomSummary,
) {
	for summary in rooms {
		if summary.id not_in state.voiceRooms {
			continue
		}
		if !common.roomTypeAllowsVoice(summary.roomType) {
			MainRouterState_voiceDisableRoom(pm, state, summary.id, VOICE_LEFT_TEXT_ONLY)
		} else if summary.encrypted {
			MainRouterState_voiceLogAdvanced(state, summary.id, summary.logVersion)
		}
	}
	// Collected first: an eviction may remove the room from the map.
	left := make([dynamic]int)
	defer delete(left)
	for roomID, room in state.voiceRooms {
		listed := false
		for summary in rooms {
			listed ||= summary.id == roomID
		}
		if listed {
			MainRouterState_voiceNoteRoomMember(state, roomID, userID)
		} else if MainRouterState_hasRecipientUserID(room.memberUserIDs[:], userID) {
			append(&left, roomID)
		}
	}
	for roomID in left {
		MainRouterState_voiceEvictUser(pm, state, roomID, userID, VOICE_LEFT_REMOVED_FROM_ROOM)
	}
}

// A member was removed from roomID: each of their sessions in its voice session is told why and
// leaves, and they no longer hear about the room's participants.
MainRouterState_voiceEvictUser :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	userID: int,
	reason: string,
) {
	room, ok := &state.voiceRooms[roomID]
	if !ok {
		return
	}
	MainRouterState_videoEndUserStreams(pm, state, roomID, userID, reason)
	for index := 0; index < len(room.memberUserIDs); index += 1 {
		if room.memberUserIDs[index] == userID {
			unordered_remove(&room.memberUserIDs, index)
			index -= 1
		}
	}
	evicted := false
	for index := 0; index < len(room.participants); index += 1 {
		participant := room.participants[index]
		if participant.userID != userID {
			continue
		}
		ordered_remove(&room.participants, index)
		index -= 1
		delete_key(&state.peerVoiceRoom, participant.peerID)
		MainRouterState_sendVoiceLeft(pm, state, participant.peerID, roomID, reason)
		evicted = true
	}
	if evicted {
		MainRouterState_voiceRoomChanged(pm, state, roomID)
	}
}

// userID's name changed (an admin rename, protocol 14): the rooms it is in voice in send their
// participant lists again, which take nicknames from the sessions.
MainRouterState_voiceRefreshUserRooms :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
) {
	// Heap scratch: the router loop never frees the temporary allocator.
	roomIDs := make([dynamic]int, 0, 1)
	defer delete(roomIDs)
	for roomID, room in state.voiceRooms {
		for participant in room.participants {
			if participant.userID == userID {
				append(&roomIDs, roomID)
				break
			}
		}
	}
	for roomID in roomIDs {
		MainRouterState_voiceRoomChanged(pm, state, roomID)
	}
}

// roomID became text-only (protocol 14): every session in its voice session is told why and
// leaves, and the members get the empty participant list, which also drops the room's state
// and route. Unlike a deletion, the room is still there, so its members must see voice end.
MainRouterState_voiceDisableRoom :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	reason: string,
) {
	room, ok := &state.voiceRooms[roomID]
	if !ok {
		return
	}
	MainRouterState_videoEndRoomStreams(pm, state, roomID, reason)
	for participant in room.participants {
		delete_key(&state.peerVoiceRoom, participant.peerID)
		MainRouterState_sendVoiceLeft(pm, state, participant.peerID, roomID, reason)
	}
	clear(&room.participants)
	MainRouterState_voiceRoomChanged(pm, state, roomID)
}

// roomID was deleted: every session in its voice session is told why, and the room's voice
// state and route are dropped. Nobody gets a participant list, because the room is gone.
MainRouterState_voiceEvictRoom :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	reason: string,
) {
	room, ok := &state.voiceRooms[roomID]
	if !ok {
		return
	}
	MainRouterState_videoEvictRoom(pm, state, roomID, reason)
	for participant in room.participants {
		delete_key(&state.peerVoiceRoom, participant.peerID)
		MainRouterState_sendVoiceLeft(pm, state, participant.peerID, roomID, reason)
	}
	VoiceRoomState_deinit(room)
	delete_key(&state.voiceRooms, roomID)
	MainRouterState_voiceSendRoute(pm, state, roomID)
}

// After a room list, the client also gets the participants of each of its rooms that has voice,
// so its sidebar is right as soon as it connects. The list proves membership, so the user joins
// those rooms' recipient caches too.
MainRouterState_voiceSendActiveParticipants :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	rooms: []common.RoomSummary,
) {
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		return
	}
	for summary in rooms {
		room, roomOK := &state.voiceRooms[summary.id]
		if !roomOK {
			continue
		}
		MainRouterState_voiceAddMemberUserID(room, session.authenticatedUserID)
		payload := MainRouterState_voiceBuildParticipants(state, room^)
		payload.recipientJoined = MainRouterState_voicePeerIsInRoom(state, peerID, summary.id)
		MainRouterState_sendPeerMessage(pm, state, peerID, .ServerVoiceParticipants, payload)
		delete(payload.participants)
	}
}

// ── Voice keys in encrypted rooms (protocol 21) ───────────────────

// Sends peerID every other participant's stored key in roomID, as ServerVoiceKey.
MainRouterState_voiceSendStoredKeys :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	peerID: u32,
) {
	room, ok := state.voiceRooms[roomID]
	if !ok || !room.encrypted || !MainRouterState_voicePeerIsInRoom(state, peerID, roomID) {
		return
	}
	for key in room.keys {
		if key.peerID != peerID {
			MainRouterState_voiceSendKey(pm, state, peerID, roomID, key)
		}
	}
}

@(private = "file")
MainRouterState_voiceSendKey :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	recipientPeerID: u32,
	roomID: int,
	key: VoiceStoredKey,
) {
	session, ok := MainRouterState_getPeerSession(state, recipientPeerID)
	if !ok || !session.isAuthenticated {
		return
	}
	coreLength := clamp(key.coreLength, 0, len(key.envelope))
	wraps := key.envelope[coreLength:]
	payload := common.ServerVoiceKeyPayload {
		roomId         = roomID,
		senderId       = key.userID,
		epoch          = key.epoch,
		voiceSessionId = key.voiceSessionID,
		generation     = key.generation,
		createdAt      = key.createdAt,
		envelope       = key.envelope[:coreLength],
	}
	// The core and the recipient's own wrap, one message for each it has. Without a wrap when the
	// sender sealed none for it (a member without an ML-KEM key, PQ1), which its client opens as
	// NoWrapForRecipient.
	sent := false
	for index in 0 ..< len(wraps) / common.ENVELOPE_V3_WRAP_SIZE {
		wrap := common.envelopeV3Wrap(wraps, index)
		if common.envelopeV3WrapUserID(wrap) != session.authenticatedUserID {
			continue
		}
		path: [common.ENVELOPE_V3_PATH_MAX_BYTES]u8
		payload.wrap = wrap
		payload.wrapPosition = u16(index)
		payload.wrapPath = common.EnvelopeTree_path(key.tree, index, &path)
		MainRouterState_sendPeerMessage(pm, state, recipientPeerID, .ServerVoiceKey, payload)
		sent = true
	}
	if !sent {
		MainRouterState_sendPeerMessage(pm, state, recipientPeerID, .ServerVoiceKey, payload)
	}
}

// A member log entry of roomID was applied (ServerRoomLog fan-out): the epoch a voice key must
// name is now version, and keys of older epochs go. The version is kept for rooms without a
// voice session too, for a join whose check is still in the database (#77).
MainRouterState_voiceLogAdvanced :: proc(state: ^MainRouterState, roomID, version: int) {
	if version > state.roomLogVersions[roomID] {
		state.roomLogVersions[roomID] = version
	}
	room, ok := &state.voiceRooms[roomID]
	if !ok || version <= room.logVersion {
		return
	}
	room.logVersion = version
	VoiceRoomState_dropStaleKeys(room)
}

// The router's check of a voice key (pure but for the server key): a positive room, epoch and
// sender, 1..SEALED_ENVELOPE_MAX_BYTES of a valid version 3 VoiceKey envelope (protocol 49: its
// wraps in order and under the signed root, checkEnvelopeV3Structure) without a wrap for the
// sender, signed by senderIdentityPublicKey over every field of the voice key AAD. Whether the
// wraps name current keys is not checked: the router does not know them, and a listener that
// cannot open its wrap asks again. Returns the core's length when it is valid.
MainRouterState_checkVoiceKey :: proc(
	state: ^MainRouterState,
	req: common.ClientVoiceKeyPayload,
	senderUserID: int,
	senderIdentityPublicKey: common.IdentityPublicKeyBytes,
) -> (
	coreLength: int,
	valid: bool,
) {
	if req.roomId <= 0 ||
	   req.epoch <= 0 ||
	   len(req.envelope) == 0 ||
	   len(req.envelope) > common.SEALED_ENVELOPE_MAX_BYTES {
		return 0, false
	}
	envelope, structureErr := common.checkEnvelopeV3Structure(req.envelope)
	if structureErr != .None {
		return 0, false
	}
	fields := common.VoiceKeyAADFields {
		serverIdentityPublicKey = state.serverIdentityPublicKey,
		roomID                  = req.roomId,
		epoch                   = req.epoch,
		senderUserID            = senderUserID,
		voiceSessionID          = req.voiceSessionId,
		generation              = req.generation,
		createdAtUnix           = req.createdAt,
	}
	if common.verifyVoiceKeyEnvelope(envelope, fields, senderIdentityPublicKey) != .None {
		return 0, false
	}
	return len(envelope.core), true
}

// ClientVoiceKey: accepted only from a session in roomId's voice, for an encrypted room, at the
// room's current log version, and when the envelope passes MainRouterState_checkVoiceKey. It
// replaces the session's stored key and goes to every other session in the room's voice.
MainRouterState_handleClientVoiceKey :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientVoiceKeyPayload
	// Fixed-size byte fields decode through CBOR's temporary allocator, so it is the heap here.
	err := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	defer common.ClientVoiceKeyPayload_deinit(&req)
	if err != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, common.VOICE_KEY_INVALID_MESSAGE)
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated voice request")
		return
	}
	room, roomOK := &state.voiceRooms[req.roomId]
	if !roomOK ||
	   !room.encrypted ||
	   !MainRouterState_voicePeerIsInRoom(state, peerID, req.roomId) ||
	   req.epoch > room.logVersion {
		MainRouterState_sendProtocolError(pm, state, peerID, common.VOICE_KEY_INVALID_MESSAGE)
		return
	}
	if req.epoch < room.logVersion {
		MainRouterState_sendProtocolError(pm, state, peerID, common.VOICE_KEY_OUT_OF_DATE_MESSAGE)
		return
	}
	coreLength, valid := MainRouterState_checkVoiceKey(
		state,
		req,
		session.authenticatedUserID,
		session.clientIdentityPublicKey,
	)
	if !valid {
		MainRouterState_sendProtocolError(pm, state, peerID, common.VOICE_KEY_INVALID_MESSAGE)
		return
	}
	stored := VoiceStoredKey {
		peerID         = peerID,
		userID         = session.authenticatedUserID,
		epoch          = req.epoch,
		voiceSessionID = req.voiceSessionId,
		generation     = req.generation,
		createdAt      = req.createdAt,
		envelope       = req.envelope,
		coreLength     = coreLength,
		tree           = new(common.EnvelopeTree),
	}
	leaves: [common.SEALED_ENVELOPE_MAX_WRAPS * common.ENVELOPE_TREE_HASH_SIZE]u8
	wraps := stored.envelope[coreLength:]
	wrapCount := len(wraps) / common.ENVELOPE_V3_WRAP_SIZE
	leafHashes := leaves[:wrapCount * common.ENVELOPE_TREE_HASH_SIZE]
	common.envelopeV3LeafHashes(wraps, leafHashes)
	common.EnvelopeTree_build(stored.tree, leafHashes)
	// The stored key takes the decoded envelope.
	req.envelope = nil
	replaced := false
	for &key in room.keys {
		if key.peerID == peerID {
			VoiceStoredKey_deinit(&key)
			key = stored
			replaced = true
			break
		}
	}
	if !replaced {
		append(&room.keys, stored)
	}
	for participant in room.participants {
		if participant.peerID != peerID {
			MainRouterState_voiceSendKey(pm, state, participant.peerID, req.roomId, stored)
		}
	}
}

// ClientRequestVoiceKey: passed to senderId's voice session in the room as
// ServerVoiceKeyRequest, at most once per requester and speaker every
// VOICE_KEY_REQUEST_INTERVAL_SECONDS. Anything else is dropped without an answer.
MainRouterState_handleClientRequestVoiceKey :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientRequestVoiceKeyPayload
	if cbor.unmarshal(payload, &req) != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid voice key request")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		return
	}
	room, roomOK := &state.voiceRooms[req.roomId]
	if !roomOK ||
	   !room.encrypted ||
	   req.senderId == session.authenticatedUserID ||
	   !MainRouterState_voicePeerIsInRoom(state, peerID, req.roomId) {
		return
	}
	speakerPeerID: u32
	for participant in room.participants {
		if participant.userID == req.senderId {
			speakerPeerID = participant.peerID
		}
	}
	if speakerPeerID == 0 {
		return
	}
	now := time.tick_now()
	interval := common.VOICE_KEY_REQUEST_INTERVAL_SECONDS * time.Second
	for &stamp in room.requestStamps {
		if stamp.requesterPeerID == peerID && stamp.senderUserID == req.senderId {
			if time.tick_diff(stamp.at, now) < interval {
				return
			}
			stamp.at = now
			MainRouterState_voiceSendKeyRequest(pm, state, speakerPeerID, req.roomId, session)
			return
		}
	}
	append(
		&room.requestStamps,
		VoiceKeyRequestStamp{requesterPeerID = peerID, senderUserID = req.senderId, at = now},
	)
	MainRouterState_voiceSendKeyRequest(pm, state, speakerPeerID, req.roomId, session)
}

@(private = "file")
MainRouterState_voiceSendKeyRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	speakerPeerID: u32,
	roomID: int,
	requester: RouterPeerSession,
) {
	MainRouterState_sendPeerMessage(
		pm,
		state,
		speakerPeerID,
		.ServerVoiceKeyRequest,
		common.ServerVoiceKeyRequestPayload {
			roomId = roomID,
			requesterId = requester.authenticatedUserID,
		},
	)
}
