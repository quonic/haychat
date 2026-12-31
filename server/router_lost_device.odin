package server

import "../common"
import "core:fmt"
import "core:time"

// A member asks the server to take somebody out of an encrypted room whom the member's own lost
// computer let in (#86 package MD6, protocol 60). The rules and the reason for them are in
// common/lost_device.odin, the checks in database_lost_device.odin: the router only reads the
// request and tells what came of it.
//
// What the server writes goes out like an admin's removal (router_room_access.odin), before the
// answer to the member, who then finds the entry in the log. A refusal reaches only the member.
//
// The entry does not say who asked for it. So the server's own log does, for whoever runs it.

MainRouterState_handleClientRemoveAddedByLost :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientRemoveAddedByLostPayload
	decoded := routerDecode(payload, &req)
	defer delete(req.lost)
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	if !decoded || req.roomId <= 0 || req.userId <= 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room request")
		return
	}
	pending := PendingDBRequest {
		requestType  = .RemoveAddedByLost,
		sessionID    = session.sessionID,
		roomID       = req.roomId,
		targetUserID = req.userId,
		requesterUserID = session.authenticatedUserID,
	}
	if !MainRouterState_takeLostDeviceHelp(session, time.tick_now()) {
		pending.peerID = peerID
		MainRouterState_sendAddedByLostResult(pm, state, pending, .Failed)
		return
	}
	lost, lostOK := common.decodeLostDevice(req.lost)
	if !lostOK || !common.verifyLostDevice(lost, session.clientIdentityPublicKey) {
		pending.peerID = peerID
		MainRouterState_sendAddedByLostResult(pm, state, pending, .Invalid)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRemoveAddedByLostRequest {
			actorUserId = session.authenticatedUserID,
			roomId = req.roomId,
			targetUserId = req.userId,
			lost = lost,
			serverIdentityPublicKey = state.serverIdentityPublicKey,
		},
		pending,
	)
}

// Takes one of the session's LOST_DEVICE_HELP_REQUESTS_BURST.
@(private = "file")
MainRouterState_takeLostDeviceHelp :: proc(session: ^RouterPeerSession, now: time.Tick) -> bool {
	return RequestBucket_take(
		&session.lostDeviceHelpRequests,
		common.LOST_DEVICE_HELP_REQUESTS_BURST,
		common.LOST_DEVICE_HELP_REQUESTS_PER_SECOND,
		now,
	)
}

// Answers the session that asked, if it is still there.
@(private = "file")
MainRouterState_sendAddedByLostResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	result: common.AddedByLostResult,
) {
	if _, live := MainRouterState_askingSession(state, request.peerID, request.sessionID); !live {
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerRemoveAddedByLostResult,
		common.ServerRemoveAddedByLostResultPayload {
			roomId = request.roomID,
			userId = request.targetUserID,
			result = result,
		},
	)
}

// The database never answered. The member's computer asks again.
MainRouterState_removeAddedByLostFailed :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
) {
	MainRouterState_sendAddedByLostResult(pm, state, request, .Failed)
}

MainRouterState_handleRemoveAddedByLostResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRemoveAddedByLostResult)
	if !response.success || !resultOK {
		MainRouterState_removeAddedByLostFailed(pm, state, request)
		return
	}
	if result.result == .Removed {
		fmt.printfln(
			"[RoomLog] User %d had user %d taken out of room %d, whom a lost computer of theirs " +
			"had let in",
			request.requesterUserID,
			request.targetUserID,
			request.roomID,
		)
		MainRouterState_voiceEvictUser(
			pm,
			state,
			request.roomID,
			request.targetUserID,
			VOICE_LEFT_REMOVED_FROM_ROOM,
		)
		MainRouterState_sendRoomLogUpdate(pm, state, result.update, request.targetUserID)
		MainRouterState_sendRoomMembershipChange(
			pm,
			state,
			request.roomID,
			request.targetUserID,
			false,
			result.memberUserIDs[:],
			ROUTER_NO_PEER_ID,
		)
	}
	MainRouterState_sendAddedByLostResult(pm, state, request, result.result)
}
