package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"

// Message sync (protocol 53, #85, database_message_sync.odin). A client asks what changed in one
// conversation, asks which direct conversations changed, and says how far it has come (its marks).
// A question that is not well formed is a ServerProtocolError; a conversation that is not there for
// the account is an answer (ServerSyncedMessages.refused), because a client that visits a hundred
// conversations by itself must know which one was meant. Marks are never answered.

MainRouterState_handleClientSyncMessages :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientSyncMessagesPayload
	if cbor.unmarshal(payload, &req) != nil || !common.syncMessagesRequestIsValid(req) {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.SYNC_REQUEST_INVALID_MESSAGE,
		)
		return
	}
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		"Unauthenticated sync request",
	)
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseSyncMessagesRequest{userId = userID, request = req},
		PendingDBRequest {
			requestType = .SyncMessages,
			roomID = req.roomId,
			targetUserID = req.peerUserId,
		},
	)
}

MainRouterState_handleSyncMessagesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseSyncMessagesResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerSyncedMessages,
		result.answer,
	)
}

MainRouterState_handleClientFetchChangedDirects :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientFetchChangedDirectsPayload
	if cbor.unmarshal(payload, &req) != nil || req.afterChangeId < 0 {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.SYNC_REQUEST_INVALID_MESSAGE,
		)
		return
	}
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		"Unauthenticated sync request",
	)
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseChangedDirectsRequest {
			userId = userID,
			afterChangeId = req.afterChangeId,
			limit = common.CHANGED_DIRECTS_MAX,
		},
		PendingDBRequest{requestType = .ChangedDirects},
	)
}

MainRouterState_handleChangedDirectsResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseChangedDirectsResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerChangedDirects,
		result.answer,
	)
}

// The marks are the ones of the device whose key signed the session's sign-in, never one that the
// client names.
MainRouterState_handleClientSyncMarks :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientSyncMarksPayload
	decoded := cbor.unmarshal(payload, &req) == nil
	defer common.ClientSyncMarksPayload_deinit(&req)
	if !decoded || !common.syncMarksAreValid(req.marks[:]) {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.SYNC_REQUEST_INVALID_MESSAGE,
		)
		return
	}
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		"Unauthenticated sync request",
	)
	if !ok {
		return
	}
	session, _ := MainRouterState_getPeerSession(state, peerID)
	marks := req.marks
	req.marks = nil
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseSyncMarksRequest {
			userId = userID,
			deviceKey = session.clientDeviceKey,
			historyId = req.historyId,
			marks = marks,
		},
		PendingDBRequest{requestType = .SyncMarks},
	)
}

// A mark that is not stored costs nothing but time: the client says where it is again.
MainRouterState_handleSyncMarksResult :: proc(
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	if !response.success {
		fmt.eprintfln("[Sync] The marks of a client were not stored: %s", response.message)
	}
}

// The MessageChange that userID hears of a live message, edit or delete: changeID with the entry
// of previous that belongs to userID in readers. Zero for what has no number, and for an account
// that is not a reader.
messageChangeOf :: proc(
	changeID: int,
	readers: []int,
	previous: []int,
	userID: int,
) -> common.MessageChange {
	index, found := slice.linear_search(readers, userID)
	if changeID <= 0 || !found || index >= len(previous) {
		return {}
	}
	return {id = changeID, previousId = previous[index]}
}
