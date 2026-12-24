package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:time"

// Message sync (protocol 53, #85, database_message_sync.odin). A client asks what changed in one
// conversation, asks which direct conversations changed, and says how far it has come (its marks).
// A question that is not well formed is a ServerProtocolError. Everything else is an answer that
// repeats the question, because a client that visits a hundred conversations by itself must know
// which one was meant: also a conversation that is not there for the account (refused), and a
// database that could not answer (failed). Marks are never answered.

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
		common.DatabaseSyncMessagesRequest {
			userId = userID,
			request = req,
			reader = RouterPeerSession_reader(state.peerSessions[peerID]),
		},
		PendingDBRequest {
			requestType = .SyncMessages,
			roomID = req.roomId,
			targetUserID = req.peerUserId,
			syncAfterChangeID = req.afterChangeId,
		},
	)
}

// The answer to a question that the database could not answer: failed, and nothing else beside the
// question. Why is the operator's business: the database worker logs it.
MainRouterState_sendSyncMessagesFailed :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
) {
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerSyncedMessages,
		common.ServerSyncedMessagesPayload {
			roomId = request.roomID,
			peerUserId = request.targetUserID,
			afterChangeId = request.syncAfterChangeID,
			failed = true,
		},
	)
}

// The same for ServerChangedDirects.
MainRouterState_sendChangedDirectsFailed :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
) {
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerChangedDirects,
		common.ServerChangedDirectsPayload {
			afterChangeId = request.syncAfterChangeID,
			failed = true,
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
	if !response.success || !resultOK {
		MainRouterState_sendSyncMessagesFailed(pm, state, request)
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
		PendingDBRequest{requestType = .ChangedDirects, syncAfterChangeID = req.afterChangeId},
	)
}

MainRouterState_handleChangedDirectsResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseChangedDirectsResult)
	if !response.success || !resultOK {
		MainRouterState_sendChangedDirectsFailed(pm, state, request)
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

// One message with marks may write SYNC_MARKS_MAX rows, so a session has only so many of them.
MainRouterState_takeSyncMarksRequest :: proc(session: ^RouterPeerSession, now: time.Tick) -> bool {
	return RequestBucket_take(
		&session.syncMarksRequests,
		common.SYNC_MARKS_REQUESTS_BURST,
		common.SYNC_MARKS_REQUESTS_PER_SECOND,
		now,
	)
}

// The marks are the ones of the device whose key signed the session's sign-in, never one that the
// client names. Past the session's limit they are dropped before anything looks at them, without a
// word: nothing answers marks, and the client says where it is again.
MainRouterState_handleClientSyncMarks :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		"Unauthenticated sync request",
	)
	if !ok {
		return
	}
	session := &state.peerSessions[peerID]
	if !MainRouterState_takeSyncMarksRequest(session, time.tick_now()) {
		return
	}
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
