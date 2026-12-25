package server

import "../common"
import "core:encoding/cbor"
import "core:slice"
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
// kind, the signature by the session's device over every field of the voice key AAD, no wrap for
// the sender's account), accepts it only from a session in that room's voice and only for the
// head of the room's member log, and keeps the latest one per participant here, in memory
// only: never in the database, and forgotten when the participant leaves voice, is taken over,
// evicted or disconnects, or when the log moves past its epoch. An accepted key goes to every
// other session in the room's voice as ServerVoiceKey, and a session whose join is acknowledged
// gets every other participant's current key right after its participant list. Listeners ask
// a speaker for a new key with ClientRequestVoiceKey, relayed as ServerVoiceKeyRequest at most
// once per requester and speaker every VOICE_KEY_REQUEST_INTERVAL_SECONDS. The router never
// sees a voice key, only envelopes it cannot open.
//
// Protocol 55 (#86, docs/plan/2026-12-24-multi-device.md, 7.1 and 8.3): a key has a wrap for each
// device of every other member, also of those who are not in the call, so that they can listen as
// soon as they join. That can be 576 KB for one speaker. So a large one comes in parts, each
// session gets its wrap when it comes, and the router keeps at most VOICE_KEY_WRAPS_MAX_BYTES of
// wraps for all rooms together. The wraps of devices that are not signed in go first. Whoever finds
// none asks the speaker for a new key.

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

// How much of all voice keys the router keeps: 57,344 wraps, for example those of 38 speakers in a
// full room of 100 members with 5 devices each together with 38,000 more.
VOICE_KEY_WRAPS_MAX_BYTES :: 64 * 1024 * 1024

// A participant's current voice key envelope (protocol 21), as the router accepted it.
// Protocol 49: a version 3 envelope, of which each recipient is sent the core, its own wrap (PQ2)
// and that wrap's path. Protocol 55: parts has the core, the hash tree and which wraps came, and
// wraps those that the router still has. Free with VoiceStoredKey_deinit.
VoiceStoredKey :: struct {
	peerID:         u32,
	userID:         int,
	epoch:          int,
	voiceSessionID: common.VoiceSessionID,
	generation:     u32,
	createdAt:      i64,
	logHash:        common.RoomLogHash,
	signer:         common.MessageSigner,
	parts:          common.EnvelopeParts, // owned
	wraps:          [dynamic]VoiceStoredWrap, // owned
	// The sessions that got their own wrap while the others are still coming (owned).
	served:         [dynamic]u32,
}

VoiceStoredWrap :: struct {
	userID:   int,
	keyID:    common.EncryptionKeyID,
	position: int,
	bytes:    []u8, // owned
}

VoiceStoredKey_deinit :: proc(key: ^VoiceStoredKey) {
	common.EnvelopeParts_deinit(&key.parts)
	for wrap in key.wraps {
		delete(wrap.bytes)
	}
	delete(key.wraps)
	delete(key.served)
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
	// Protocol 21: whether the room is encrypted (from the join check), the head of its member log
	// (whose version is the epoch a voice key must name, and whose hash protocol 55 has it name
	// too; from the join check and every ServerRoomLog fan-out), the participants' current keys and
	// the key requests' rate limit.
	encrypted:     bool,
	logHead:       common.RoomLogHead,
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

// The room's member log has this head, unless a newer one is known already. head may lack its hash,
// and one known later may bring it.
VoiceRoomState_moveLogHead :: proc(room: ^VoiceRoomState, head: common.RoomLogHead) {
	if head.version > room.logHead.version {
		room.logHead = head
		VoiceRoomState_dropStaleKeys(room)
	} else if head.version == room.logHead.version && room.logHead.hash == {} {
		room.logHead.hash = head.hash
	}
}

// Drops the stored keys of epochs before the room's log version, so no joiner gets one.
VoiceRoomState_dropStaleKeys :: proc(room: ^VoiceRoomState) {
	for index := 0; index < len(room.keys); index += 1 {
		if room.keys[index].epoch < room.logHead.version {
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
		// session of its own device that the server has not seen go yet. Its device is the key it
		// signed in with (protocol 55), and the one that its profile is told apart by: two copies
		// of a profile share the key.
		other, otherOK := MainRouterState_getPeerSession(state, otherPeerID)
		sameDevice :=
			otherOK &&
			other.clientDeviceKey == session.clientDeviceKey &&
			participant.deviceID == request.voiceDeviceID
		if request.voiceRejoin && !sameDevice {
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
	VoiceRoomState_moveLogHead(room, members.logHead)
	VoiceRoomState_moveLogHead(room, state.roomLogHeads[roomID])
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
			MainRouterState_voiceLogAdvanced(state, summary.id, {version = summary.logVersion})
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

// Sends peerID every other participant's stored key in roomID, as ServerVoiceKey. A key that is
// still being uploaded and has no wrap for the session yet follows with it.
MainRouterState_voiceSendStoredKeys :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roomID: int,
	peerID: u32,
) {
	room, ok := &state.voiceRooms[roomID]
	if !ok || !room.encrypted || !MainRouterState_voicePeerIsInRoom(state, peerID, roomID) {
		return
	}
	for &key in room.keys {
		if key.peerID == peerID {
			continue
		}
		// It may have been in this call before, and has forgotten the key since.
		for served, index in key.served {
			if served == peerID {
				unordered_remove(&key.served, index)
				break
			}
		}
		MainRouterState_voiceSendKey(pm, state, peerID, roomID, &key)
	}
}

// Sends the core and the session's own wrap: the one for the encryption key that its device
// published, or once there is nothing more to wait for one that it says it holds, or else any of
// its account, or none. The client opens what it cannot use as UnknownWrapKey or
// NoWrapForRecipient.
@(private = "file")
MainRouterState_voiceSendKey :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	recipientPeerID: u32,
	roomID: int,
	key: ^VoiceStoredKey,
) {
	session, ok := MainRouterState_getPeerSession(state, recipientPeerID)
	if !ok || !session.isAuthenticated || slice.contains(key.served[:], recipientPeerID) {
		return
	}
	uploading := !common.EnvelopeParts_isComplete(key.parts)
	wrap, own := VoiceStoredKey_wrapFor(key, session)
	if uploading {
		if !own {
			return
		}
		append(&key.served, recipientPeerID)
	}
	payload := common.ServerVoiceKeyPayload {
		roomId         = roomID,
		senderId       = key.userID,
		epoch          = key.epoch,
		voiceSessionId = key.voiceSessionID,
		generation     = key.generation,
		createdAt      = key.createdAt,
		envelope       = common.EnvelopeParts_core(key.parts),
		logHash        = key.logHash,
		signer         = key.signer,
	}
	path: [common.ENVELOPE_V3_PATH_MAX_BYTES]u8
	if wrap != nil {
		payload.wrap = wrap.bytes
		payload.wrapPosition = u16(wrap.position)
		payload.wrapPath = common.EnvelopeTree_path(key.parts.tree, wrap.position, &path)
	}
	MainRouterState_sendPeerMessage(pm, state, recipientPeerID, .ServerVoiceKey, payload)
}

// The wrap of key for session, nil without one, and whether it is for the encryption key that the
// session's device has now.
@(private = "file")
VoiceStoredKey_wrapFor :: proc(
	key: ^VoiceStoredKey,
	session: RouterPeerSession,
) -> (
	best: ^VoiceStoredWrap,
	own: bool,
) {
	session := session
	bestIsHeld := false
	for &wrap in key.wraps {
		if wrap.userID != session.authenticatedUserID {
			continue
		}
		if wrap.keyID == session.encryptionKeyID {
			return &wrap, true
		}
		held := slice.contains(session.heldKeys[:session.heldKeyCount], wrap.keyID)
		if best == nil || (held && !bestIsHeld) {
			best, bestIsHeld = &wrap, held
		}
	}
	return best, false
}

// Takes wraps of the key that peerID is uploading in roomID, starting at position in the envelope,
// and passes them on to the devices in the call. False when they are not the envelope's, or name
// the speaker's own account; complete once nothing more is to come: every wrap is there, or the key
// is gone because the speaker left the call or the member log grew.
MainRouterState_voiceTakeWraps :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	roomID: int,
	position: int,
	wraps: []u8,
) -> (
	taken: bool,
	complete: bool,
) {
	room, roomOK := &state.voiceRooms[roomID]
	key: ^VoiceStoredKey
	if roomOK {
		for &stored in room.keys {
			if stored.peerID == peerID {
				key = &stored
			}
		}
	}
	if key == nil {
		return true, true
	}
	count := len(wraps) / common.ENVELOPE_V3_WRAP_SIZE
	for index in 0 ..< count {
		if common.envelopeV3WrapUserID(common.envelopeV3Wrap(wraps, index)) == key.userID {
			return false, false
		}
	}
	// Only those that are new: a wrap that comes twice was passed on already.
	arrived: [common.ENVELOPE_PART_WRAPS_MAX]bool
	if position >= 0 && count <= len(arrived) && position + count <= len(key.parts.received) {
		copy(arrived[:count], key.parts.received[position:position + count])
	}
	if !common.EnvelopeParts_add(&key.parts, position, wraps) {
		return false, false
	}
	keep := MainRouterState_voiceMakeRoomForWraps(state, count)
	first := len(key.wraps)
	for index in 0 ..< count {
		if arrived[index] {
			continue
		}
		bytes := common.envelopeV3Wrap(wraps, index)
		append(
			&key.wraps,
			VoiceStoredWrap {
				userID = common.envelopeV3WrapUserID(bytes),
				keyID = common.envelopeV3WrapKeyID(bytes),
				position = position + index,
				bytes = slice.clone(bytes),
			},
		)
	}
	for participant in room.participants {
		if participant.peerID != peerID {
			MainRouterState_voiceSendKey(pm, state, participant.peerID, roomID, key)
		}
	}
	if !keep {
		// Those in the call have theirs now; whoever joins later asks for a key.
		for wrap in key.wraps[first:] {
			delete(wrap.bytes)
		}
		resize(&key.wraps, first)
	}
	complete = common.EnvelopeParts_isComplete(key.parts)
	if complete {
		delete(key.served)
		key.served = nil
	}
	return true, complete
}

// Whether the router may keep count more wraps. When it has VOICE_KEY_WRAPS_MAX_BYTES, it first
// drops those of devices that are not signed in, and then those of devices that are not in the
// call; at most once a second, since what is left then belongs to calls that go on.
MainRouterState_voiceMakeRoomForWraps :: proc(
	state: ^MainRouterState,
	count: int,
	maximum := VOICE_KEY_WRAPS_MAX_BYTES / common.ENVELOPE_V3_WRAP_SIZE,
) -> bool {
	kept :: proc(state: ^MainRouterState) -> (total: int) {
		for _, room in state.voiceRooms {
			for key in room.keys {
				total += len(key.wraps)
			}
		}
		return
	}
	if kept(state) + count <= maximum {
		return true
	}
	now := time.tick_now()
	if state.voiceWrapsDroppedAt != {} &&
	   time.tick_diff(state.voiceWrapsDroppedAt, now) < time.Second {
		return false
	}
	state.voiceWrapsDroppedAt = now
	signedIn := make(map[VoiceWrapOwner]bool)
	defer delete(signedIn)
	for _, session in state.peerSessions {
		if session.isAuthenticated {
			signedIn[{0, session.authenticatedUserID, session.encryptionKeyID}] = true
		}
	}
	MainRouterState_voiceDropWraps(state, signedIn, false)
	if kept(state) + count <= maximum {
		return true
	}
	clear(&signedIn)
	for roomID, room in state.voiceRooms {
		for participant in room.participants {
			session, ok := MainRouterState_getPeerSession(state, participant.peerID)
			if ok {
				signedIn[{roomID, participant.userID, session.encryptionKeyID}] = true
			}
		}
	}
	MainRouterState_voiceDropWraps(state, signedIn, true)
	return kept(state) + count <= maximum
}

// Whose a stored wrap is: an account's device by its encryption key, in one room or in any (0).
@(private = "file")
VoiceWrapOwner :: struct {
	roomID: int,
	userID: int,
	keyID:  common.EncryptionKeyID,
}

@(private = "file")
MainRouterState_voiceDropWraps :: proc(
	state: ^MainRouterState,
	owners: map[VoiceWrapOwner]bool,
	byRoom: bool,
) {
	for roomID, &room in state.voiceRooms {
		for &key in room.keys {
			for index := 0; index < len(key.wraps); {
				wrap := key.wraps[index]
				if owners[{byRoom ? roomID : 0, wrap.userID, wrap.keyID}] {
					index += 1
					continue
				}
				delete(wrap.bytes)
				unordered_remove(&key.wraps, index)
			}
		}
	}
}

// The member log of roomID has a new head (ServerRoomLog fan-out): voice keys must name it from now
// on, and keys of older epochs go. It is kept for rooms without a voice session too, for a join
// whose check is still in the database (#77). From a room list it comes without its hash.
MainRouterState_voiceLogAdvanced :: proc(
	state: ^MainRouterState,
	roomID: int,
	head: common.RoomLogHead,
) {
	if head.version > state.roomLogHeads[roomID].version {
		state.roomLogHeads[roomID] = head
	}
	if room, ok := &state.voiceRooms[roomID]; ok {
		VoiceRoomState_moveLogHead(room, head)
	}
}

// The router's check of a voice key (pure but for the server key): a positive room, epoch and
// sender, a valid version 3 VoiceKey envelope signed by the session's device over every field of
// the voice key AAD, the hash of the log's entry among them. A whole one has at most
// ENVELOPE_PART_WRAPS_MAX wraps, in order and under the signed root (checkEnvelopeV3Structure); of
// one with leaf hashes only the root is checked here, and each wrap when it comes. Whether the
// wraps name current keys is not checked: the router does not know them, and a listener that cannot
// open its wrap asks again. parts (owned) has the core, and wraps borrows those of a whole one from
// req.
MainRouterState_checkVoiceKey :: proc(
	state: ^MainRouterState,
	req: common.ClientVoiceKeyPayload,
	session: RouterPeerSession,
) -> (
	parts: common.EnvelopeParts,
	wraps: []u8,
	valid: bool,
) {
	if req.roomId <= 0 || req.epoch <= 0 || req.logHash == {} || len(req.envelope) == 0 {
		return {}, nil, false
	}
	signer := RouterPeerSession_signerKey(session, req.signer) or_return
	leaves: [common.ENVELOPE_PART_WRAPS_MAX * common.ENVELOPE_TREE_HASH_SIZE]u8
	core, leafHashes := req.envelope, req.leafHashes
	if len(leafHashes) == 0 {
		whole, structureErr := common.checkEnvelopeV3Structure(req.envelope)
		if structureErr != .None || whole.wrapCount > common.ENVELOPE_PART_WRAPS_MAX {
			return {}, nil, false
		}
		core, wraps = whole.core, whole.wraps
		leafHashes = leaves[:whole.wrapCount * common.ENVELOPE_TREE_HASH_SIZE]
		common.envelopeV3LeafHashes(wraps, leafHashes)
	}
	envelope: common.SealedEnvelope
	err: common.E2EEError
	parts, envelope, err = common.EnvelopeParts_begin(core, leafHashes, keepWraps = false)
	if err != .None {
		return {}, nil, false
	}
	fields := common.VoiceKeyAADFields {
		serverIdentityPublicKey = state.serverIdentityPublicKey,
		roomID                  = req.roomId,
		epoch                   = req.epoch,
		senderUserID            = session.authenticatedUserID,
		voiceSessionID          = req.voiceSessionId,
		generation              = req.generation,
		createdAtUnix           = req.createdAt,
		logHash                 = req.logHash,
	}
	if common.verifyVoiceKeyEnvelope(envelope, fields, signer) != .None {
		common.EnvelopeParts_deinit(&parts)
		return {}, nil, false
	}
	return parts, wraps, true
}

// ClientVoiceKey: accepted only from a session in roomId's voice, for an encrypted room, at the
// head of the room's member log, and when the envelope passes MainRouterState_checkVoiceKey. It
// replaces the session's stored key, and every other session in the room's voice gets it with its
// own wrap: now, or as the wraps come (ClientEnvelopeWraps).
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
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated voice request")
		return
	}
	if len(req.leafHashes) > 0 {
		// A new first packet ends the upload before it, also when it is refused.
		EnvelopeUpload_deinit(&session.upload)
	}
	room, roomOK := &state.voiceRooms[req.roomId]
	if !roomOK ||
	   !room.encrypted ||
	   !MainRouterState_voicePeerIsInRoom(state, peerID, req.roomId) ||
	   req.epoch > room.logHead.version {
		MainRouterState_sendProtocolError(pm, state, peerID, common.VOICE_KEY_INVALID_MESSAGE)
		return
	}
	// The head's hash is not known between a list of rooms after a lost database connection and the
	// next entry or join. The listeners compare it in any case.
	if req.epoch < room.logHead.version ||
	   (room.logHead.hash != {} && req.logHash != room.logHead.hash) {
		MainRouterState_sendProtocolError(pm, state, peerID, common.VOICE_KEY_OUT_OF_DATE_MESSAGE)
		return
	}
	parts, wraps, valid := MainRouterState_checkVoiceKey(state, req, session^)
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
		logHash        = req.logHash,
		signer         = req.signer,
		parts          = parts,
	}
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
	if len(wraps) == 0 {
		session.upload = EnvelopeUpload {
			kind        = .VoiceKey,
			lastAt      = time.tick_now(),
			voiceRoomID = req.roomId,
		}
		return
	}
	if session.upload.kind == .VoiceKey {
		// The key that it was for is gone.
		EnvelopeUpload_deinit(&session.upload)
	}
	MainRouterState_voiceTakeWraps(pm, state, peerID, req.roomId, 0, wraps)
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
