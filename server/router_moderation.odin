package server

import "../common"
import "core:encoding/cbor"

// The moderation log and the bans (protocol 47, #113; common/moderation.odin). Both are reads
// whose right is checked in the statement (database_moderation.odin):
//
// - ClientAdminListModerationLog{beforeId}, admins -> ServerAdminModerationLog{beforeId,
//   entries, hasMore}, newest first and paged by row ID like the removed files.
// - ClientAdminListBans{}, BanMembers -> ServerAdminBans{bans, hasMore}: why an account is
//   banned, when and by whom, for the accounts the requester may see.
//
// The log is written by the statements that act on accounts and roles, never here.

BANS_NOT_PERMITTED_MESSAGE :: "You do not have permission to ban or unban people"

@(private = "file")
MainRouterState_enqueueModerationRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	action: common.DatabaseModerationAction,
	beforeID: int,
	limit: int,
) {
	userID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseModerationRequest {
			action = action,
			actorUserId = userID,
			beforeId = beforeID,
			limit = limit,
		},
		PendingDBRequest {
			requestType = action == .Log ? .ModerationLog : .ListBans,
			moderationBeforeID = beforeID,
		},
	)
}

MainRouterState_handleClientAdminListModerationLog :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminListModerationLogPayload
	if cbor.unmarshal(payload, &req) != nil || req.beforeId < 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	MainRouterState_enqueueModerationRequest(
		pm,
		state,
		peerID,
		.Log,
		req.beforeId,
		common.MODERATION_LOG_PAGE_MAX,
	)
}

MainRouterState_handleClientAdminListBans :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminListBansPayload
	if cbor.unmarshal(payload, &req) != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	MainRouterState_enqueueModerationRequest(pm, state, peerID, .Bans, 0, common.ADMIN_BANS_MAX)
}

MainRouterState_handleModerationLogResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseModerationResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if !result.permitted {
		MainRouterState_sendAdminRequired(pm, state, request.peerID)
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerAdminModerationLog,
		common.ServerAdminModerationLogPayload {
			beforeId = request.moderationBeforeID,
			entries = result.entries,
			hasMore = result.hasMore,
		},
	)
}

MainRouterState_handleListBansResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseModerationResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if !result.permitted {
		MainRouterState_sendProtocolError(pm, state, request.peerID, BANS_NOT_PERMITTED_MESSAGE)
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerAdminBans,
		common.ServerAdminBansPayload{bans = result.bans, hasMore = result.hasMore},
	)
}
