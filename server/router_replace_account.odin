package server

import "../common"
import "core:fmt"

// Somebody's new account in the place of their old one (protocol 62, #467;
// common/replace_account.odin, database_replace_account.odin):
//
// - ClientAdminListNewAccounts, admins -> ServerAdminNewAccounts: when the newest were made.
// - ClientAdminReplaceAccount, admins -> ServerAdminReplacedAccount, or a ServerProtocolError with
//   why not. With confirmed false it is a question, and nobody else hears of it.
//
// A change is announced as one that somebody made in the database: each account, the old one
// first, with the messages of a ban, a rename and a role change
// (MainRouterState_applyAccountChange), then the rooms and the restriction. The sessions of the
// new account so have its roles and rooms at once. Like every admin action the change outlives
// the session that asked.

// The refusal of an account that has a new one already, when that one is gone.
REPLACED_ALREADY_MESSAGE :: "This account has a new one already. Choose that one's row instead."

MainRouterState_handleClientAdminReplaceAccount :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminReplaceAccountPayload
	if !routerDecode(payload, &req) || req.oldUserId <= 0 || req.newUserId <= 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	// The question costs the database as much as the change.
	if !ok || !MainRouterState_allowAdminRemoval(pm, state, peerID) {
		return
	}
	session, _ := MainRouterState_getPeerSession(state, peerID)
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseReplaceAccountRequest {
			actorUserId = actorUserID,
			oldUserId = req.oldUserId,
			newUserId = req.newUserId,
			confirmed = req.confirmed,
			serverIdentityPublicKey = state.serverIdentityPublicKey,
		},
		PendingDBRequest {
			requestType = .ReplaceAccount,
			sessionID = session.sessionID,
			requesterUserID = actorUserID,
			targetUserID = req.oldUserId,
			adminAction = .ReplaceAccount,
			adminFlag = req.confirmed,
		},
	)
}

MainRouterState_handleReplaceAccountResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseReplaceAccountResult)
	_, asking := MainRouterState_askingSession(state, request.peerID, request.sessionID)
	if !response.success || !resultOK {
		if asking {
			MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK)
		}
		return
	}
	if result.outcome != .Applied {
		if asking {
			message := MainRouterState_adminRefusalMessage(.ReplaceAccount, result.outcome)
			if result.outcome == .AlreadyReplaced && len(result.answer.name) > 0 {
				message = fmt.tprintf(
					"This account has a new one already: %s. Choose that one's row instead.",
					common.nameInText(result.answer.name),
				)
			}
			MainRouterState_sendProtocolError(pm, state, request.peerID, message)
		}
		return
	}
	if asking {
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerAdminReplacedAccount,
			result.answer,
		)
	}
	if !request.adminFlag {
		return
	}
	fmt.printfln(
		"[Admin] Account %d took the place of account %d, which is banned now (by account %d)",
		result.answer.newUserId,
		result.answer.oldUserId,
		request.requesterUserID,
	)
	newRoles := false
	for change in result.changes.accounts {
		difference := MainRouterState_applyAccountChange(pm, state, change)
		if change.account.user.id == result.answer.newUserId {
			newRoles = difference & {.Roles, .Permissions} != {}
		}
	}
	MainRouterState_sendRoleRoomMembershipChanges(
		pm,
		state,
		result.changes.membershipChanges[:],
		ROUTER_NO_PEER_ID,
	)
	for change in result.changes.accounts {
		if change.account.user.id == result.answer.newUserId &&
		   MainRouterState_applyRestrictedChange(pm, state, change.account) {
			// Who sees the account, and whom it sees, changed for everyone.
			MainRouterState_resendAllUserLists(pm, state)
		}
	}
	if newRoles {
		MainRouterState_resendRoomLists(pm, state, []int{result.answer.newUserId})
	}
}
