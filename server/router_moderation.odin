package server

import "../common"

// The moderation log and the bans (protocol 47, #113; common/moderation.odin). All are reads
// whose right is checked in the statement (database_moderation.odin):
//
// - ClientAdminListModerationLog{beforeId, filter}, admins -> ServerAdminModerationLog{beforeId,
//   filter, entries, hasMore}, newest first and paged by row ID like the removed files; the filter
//   (protocol 51, #303) is an account the entries are about, one that did it, or both.
// - ClientAdminListBans{beforeId}, BanMembers -> ServerAdminBans{beforeId, bans, hasMore}: why an
//   account is banned, when and by whom, for the accounts the requester may see, paged by account
//   ID since protocol 51.
// - ClientAdminListNewAccounts, admins -> ServerAdminNewAccounts (protocol 62, #467;
//   common/replace_account.odin): when the newest accounts were made.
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
	filter := common.ModerationLogFilter{},
) {
	userID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	requestTypes := [common.DatabaseModerationAction]PendingDBRequestType {
		.Log         = .ModerationLog,
		.Bans        = .ListBans,
		.NewAccounts = .NewAccounts,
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
			filter = filter,
		},
		PendingDBRequest {
			requestType = requestTypes[action],
			moderationBeforeID = beforeID,
			moderationFilter = filter,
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
	if !routerDecode(payload, &req) ||
	   req.beforeId < 0 ||
	   !common.moderationLogFilterIsValid(req.filter) {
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
		req.filter,
	)
}

MainRouterState_handleClientAdminListBans :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminListBansPayload
	if !routerDecode(payload, &req) || req.beforeId < 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	MainRouterState_enqueueModerationRequest(
		pm,
		state,
		peerID,
		.Bans,
		req.beforeId,
		common.ADMIN_BANS_PAGE_MAX,
	)
}

MainRouterState_handleClientAdminListNewAccounts :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
) {
	MainRouterState_enqueueModerationRequest(
		pm,
		state,
		peerID,
		.NewAccounts,
		0,
		common.ADMIN_NEW_ACCOUNTS_MAX,
	)
}

MainRouterState_handleNewAccountsResult :: proc(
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
		.ServerAdminNewAccounts,
		common.ServerAdminNewAccountsPayload{accounts = result.newAccounts},
	)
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
			filter = request.moderationFilter,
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
		common.ServerAdminBansPayload {
			beforeId = request.moderationBeforeID,
			bans = result.bans,
			hasMore = result.hasMore,
		},
	)
}
