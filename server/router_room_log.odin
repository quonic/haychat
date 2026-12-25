package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"

// Encrypted rooms' member logs (protocol 18, e2ee-design.md 6.2): ClientAppendRoomLog and
// ClientFetchRoomLog. The router checks a request's shape and hands it to the database worker
// (database_room_log.odin), which decides everything in one transaction; the router only fans
// the result out:
//
// - A refusal is a ServerProtocolError with a sentence; the session stays up.
// - What was written goes out as one ServerRoomLog to every session of the room's members and
//   managers after it, of the account it added, removed or that left, and to the session that
//   asked. Since protocol 55 (#86) that can be more than the entry, and something also when the
//   entry is refused: the server's SetDevices entries. A membership change also sends
//   ServerRoomMembershipChanged like a protocol 15 change, and a removal or leave takes the account
//   out of the room's voice.
// - A fetch is answered with ServerRoomLog to the requester only.
//
// Whatever else writes to a log ends here too (MainRouterState_sendRoomLogUpdate): an admin's
// ClientRemoveRoomMember on an encrypted room, a ban, a stored device list, a truncation.

MainRouterState_handleClientAppendRoomLog :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAppendRoomLogPayload
	err := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	if err != nil ||
	   req.roomId <= 0 ||
	   len(req.entry) == 0 ||
	   len(req.entry) > common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES {
		common.ClientAppendRoomLogPayload_deinit(&req)
		MainRouterState_sendProtocolError(pm, state, peerID, common.ROOM_LOG_INVALID_MESSAGE)
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		common.ClientAppendRoomLogPayload_deinit(&req)
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	// The entry's ownership moves into the request.
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseAppendRoomLogRequest {
			actorUserId = session.authenticatedUserID,
			roomId = req.roomId,
			entry = req.entry,
			serverIdentityPublicKey = state.serverIdentityPublicKey,
			deviceKey = session.clientDeviceKey,
		},
		PendingDBRequest {
			requestType = .AppendRoomLog,
			sessionID = session.sessionID,
			roomID = req.roomId,
		},
	)
}

MainRouterState_handleClientFetchRoomLog :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientFetchRoomLogPayload
	if cbor.unmarshal(payload, &req) != nil || req.roomId <= 0 || req.afterVersion < 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room log request")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseFetchRoomLogRequest {
			actorUserId = session.authenticatedUserID,
			roomId = req.roomId,
			afterVersion = req.afterVersion,
		},
		PendingDBRequest {
			requestType = .FetchRoomLog,
			roomID = req.roomId,
			targetUserID = req.afterVersion,
		},
	)
}

// The sentence for a refused append or fetch.
MainRouterState_roomLogRefusalMessage :: proc(outcome: common.RoomLogAppendOutcome) -> string {
	switch outcome {
	case .NotMember:
		return ROOM_NOT_MEMBER_MESSAGE
	case .NotEncrypted:
		return common.ROOM_LOG_NOT_ENCRYPTED_MESSAGE
	case .Invalid:
		return common.ROOM_LOG_INVALID_MESSAGE
	case .Conflict:
		return common.ROOM_LOG_CONFLICT_MESSAGE
	case .NotAuthorized:
		return common.ROOM_LOG_NOT_AUTHORIZED_MESSAGE
	case .RoomFull:
		return common.ENCRYPTED_ROOM_FULL_MESSAGE
	case .Damaged:
		return common.ROOM_LOG_DAMAGED_MESSAGE
	case .UnknownList:
		return common.ROOM_LOG_LIST_UNKNOWN_MESSAGE
	case .UnknownDevice:
		return common.ROOM_DEVICE_UNKNOWN_MESSAGE
	case .Applied:
	}
	return ""
}

// Sends what was written to a room's member log as one ServerRoomLog, so that clients move to the
// last epoch at once, to every session of the room's members and managers after it, of alsoUserID,
// and to requesterPeerID. If it does not fit into a page (ROOM_LOG_PAGE_BYTES), they fetch the
// rest.
MainRouterState_sendRoomLogUpdate :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	update: common.RoomLogUpdate,
	alsoUserID := 0,
	requesterPeerID := ROUTER_NO_PEER_ID,
) {
	if len(update.entries) == 0 {
		return
	}
	count, lists := common.roomLogPage(update.entries[:], update.lists[:])
	defer delete(lists)
	// The router never frees the temporary allocator, so this array is on the heap.
	entries := make([dynamic][]u8, 0, count)
	defer delete(entries)
	append(&entries, ..update.entries[:count])
	head := common.RoomLogHead {
		version = update.afterVersion + len(update.entries),
		hash    = common.hashRoomLogEntry(update.entries[len(update.entries) - 1]),
	}
	payload := common.ServerRoomLogPayload {
		roomId       = update.roomId,
		afterVersion = update.afterVersion,
		entries      = entries,
		headVersion  = head.version,
		hasMore      = count < len(update.entries),
		lists        = lists,
	}
	// Protocol 21: voice keys must name the new epoch from now on.
	MainRouterState_voiceLogAdvanced(state, update.roomId, head)
	for recipientPeerID, recipientSession in state.peerSessions {
		if !recipientSession.isAuthenticated {
			continue
		}
		recipientUserID := recipientSession.authenticatedUserID
		if recipientPeerID == requesterPeerID ||
		   recipientUserID == alsoUserID ||
		   MainRouterState_hasRecipientUserID(update.memberUserIDs[:], recipientUserID) ||
		   MainRouterState_hasRecipientUserID(update.managerUserIDs[:], recipientUserID) {
			MainRouterState_sendPeerMessage(pm, state, recipientPeerID, .ServerRoomLog, payload)
		}
	}
}

MainRouterState_handleAppendRoomLogResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	// The requester may be gone, and the entry is in the log all the same.
	_, live := MainRouterState_askingSession(state, request.peerID, request.sessionID)
	requesterPeerID := live ? request.peerID : ROUTER_NO_PEER_ID
	result, resultOK := response.result.(common.DatabaseAppendRoomLogResult)
	if !response.success || !resultOK {
		if live {
			MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK)
		}
		return
	}
	MainRouterState_sendRoomLogUpdate(
		pm,
		state,
		result.update,
		result.targetUserId,
		// Refused, it may ask about a room that it has nothing to do with, and what the server
		// wrote there names members and their devices. A member or manager gets it all the same.
		result.outcome == .Applied ? requesterPeerID : ROUTER_NO_PEER_ID,
	)
	if result.outcome != .Applied && !live {
		return
	}
	if result.outcome != .Applied {
		message := MainRouterState_roomLogRefusalMessage(result.outcome)
		if result.outcome == .Invalid && result.logError != .None {
			// The rule that refused it helps whoever debugs a client; it reveals nothing the
			// sender does not know.
			detailed := fmt.aprintf("%s (%v)", message, result.logError)
			defer delete(detailed)
			MainRouterState_sendProtocolError(pm, state, request.peerID, detailed)
			return
		}
		MainRouterState_sendProtocolError(pm, state, request.peerID, message)
		return
	}
	roomID := request.roomID
	if !result.membershipChanged {
		return
	}
	joined := result.action == .Create || result.action == .Add
	if joined {
		MainRouterState_voiceNoteRoomMember(state, roomID, result.targetUserId)
	} else {
		reason := result.action == .Leave ? VOICE_LEFT_LEFT_ROOM : VOICE_LEFT_REMOVED_FROM_ROOM
		MainRouterState_voiceEvictUser(pm, state, roomID, result.targetUserId, reason)
	}
	MainRouterState_sendRoomMembershipChange(
		pm,
		state,
		roomID,
		result.targetUserId,
		joined,
		result.update.memberUserIDs[:],
		requesterPeerID,
	)
}

MainRouterState_handleFetchRoomLogResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseFetchRoomLogResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if result.outcome != .Applied {
		MainRouterState_sendProtocolError(
			pm,
			state,
			request.peerID,
			MainRouterState_roomLogRefusalMessage(result.outcome),
		)
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerRoomLog,
		common.ServerRoomLogPayload {
			roomId = request.roomID,
			afterVersion = request.targetUserID,
			entries = result.entries,
			lists = result.lists,
			headVersion = result.headVersion,
			hasMore = result.hasMore,
		},
	)
}
