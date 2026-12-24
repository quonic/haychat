package server

import "../common"
import "core:fmt"

// Database change notifications in the router (#116, #75; database_notifications.odin has the
// listener and the mechanism). Each channel reads the changed rows again and applies them
// through the code path the router's own change uses, so the clients see the same messages
// whether an admin changed something from a client or an operator with SQL.
//
// Every handler is idempotent: the router's own changes fire the same triggers, and a resync
// may repeat what a notification already brought. Restricted compares each account with
// MainRouterState.restrictedUserIDs (MainRouterState_applyRestrictedChange) and sends nothing
// for one that already matches. The router's ClientAdminSetRestricted therefore fans out once:
// its statement commits before the database worker answers it, and the worker answers it
// before it runs the read the notification caused, so the set is already current then. Roles
// and Accounts (#75) compare with what clients were last told of each role and account
// (router_known_accounts.odin), which every action of the router's own keeps current the same way.

MainRouterState_handleDatabaseChange :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	notification: DatabaseChangeNotification,
) {
	switch notification.channel {
	case .Restricted:
		MainRouterState_restrictedChangedInDatabase(pm, state, notification.ids[:])
	case .Roles:
		MainRouterState_accountsChangedInDatabase(pm, state, nil, notification.ids[:])
	case .Accounts:
		MainRouterState_accountsChangedInDatabase(pm, state, notification.ids[:], nil)
	}
}

// The listener (re)connected: whatever changed while nobody listened was never reported, so
// every channel's state is read again. The first time it is also the router's start, which
// MainRouterState_handleRestrictedUsersResult and MainRouterState_handleKnownAccountsResult
// tell apart. Also after the network service stopped, which drops every pending request
// (MainRouterState_prepareForProcessStop) and with them the reads of notified changes.
MainRouterState_databaseChangesListening :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	MainRouterState_loadRestrictedUsers(pm, state)
	MainRouterState_loadKnownAccounts(pm, state)
}

// Reads userIDs (distinct) again; MainRouterState_handleRestrictedChangesResult applies them.
// Accounts the router counts as restricted are named in the request, so one whose restriction
// was lifted joins the Public rooms in the same statement.
MainRouterState_restrictedChangedInDatabase :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userIDs: []int,
) {
	if len(userIDs) == 0 {
		return
	}
	request := common.DatabaseRestrictedChangesRequest {
		userIds           = make([dynamic]int, 0, len(userIDs)),
		restrictedUserIds = make([dynamic]int),
	}
	for userID in userIDs {
		append(&request.userIds, userID)
		if MainRouterState_userIsRestricted(state, userID) {
			append(&request.restrictedUserIds, userID)
		}
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		request,
		PendingDBRequest{requestType = .RestrictedChanges},
	)
}

MainRouterState_handleRestrictedChangesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	response: common.DatabaseQueryResponse,
) {
	changes, changesOK := response.result.(common.DatabaseRestrictedChangesResult)
	if !response.success || !changesOK {
		fmt.printfln(
			"[Main] Could not read restrictions changed in the database: %s",
			response.message,
		)
		return
	}
	applied := 0
	for account in changes.accounts {
		if MainRouterState_applyRestrictedChange(pm, state, account) {
			applied += 1
		}
	}
	if applied == 0 {
		return
	}
	fmt.printfln("[Main] Applied %d restriction change(s) made in the database", applied)
	// Who sees the accounts, and whom they see, changed for everyone: once for all of them.
	MainRouterState_resendAllUserLists(pm, state)
}

// #75: reads userIDs and roleIDs (each distinct) again, and with the roles their holders;
// MainRouterState_handleAccountChangesResult applies them. The accounts the router counts as
// banned are named in the request, so only a new ban takes its account out of the encrypted
// rooms (database_account_changes.odin).
MainRouterState_accountsChangedInDatabase :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userIDs: []int,
	roleIDs: []int,
) {
	if len(userIDs) == 0 && len(roleIDs) == 0 {
		return
	}
	request := common.DatabaseAccountChangesRequest {
		userIds                 = make([dynamic]int, 0, len(userIDs)),
		roleIds                 = make([dynamic]int, 0, len(roleIDs)),
		bannedUserIds           = make([dynamic]int),
		serverIdentityPublicKey = state.serverIdentityPublicKey,
	}
	append(&request.userIds, ..userIDs)
	append(&request.roleIds, ..roleIDs)
	// Every one, not only those in userIDs: the roles' holders are not known here.
	for userID, known in state.knownAccounts {
		if known.isBanned {
			append(&request.bannedUserIds, userID)
		}
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		request,
		PendingDBRequest{requestType = .AccountChanges},
	)
}

// Announces what differs from what clients were told, with the messages a client-made change
// sends, in the order router_roles.odin and router_admin.odin send them: the roles
// (ServerRoleUpdated, ServerRoleDeleted), then each account (MainRouterState_applyAccountChange),
// the Role room memberships, and one fresh room list for every account whose roles or
// permissions moved.
MainRouterState_handleAccountChangesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	response: common.DatabaseQueryResponse,
) {
	changes, changesOK := response.result.(common.DatabaseAccountChangesResult)
	if !response.success || !changesOK {
		fmt.printfln(
			"[Main] Could not read accounts and roles changed in the database: %s",
			response.message,
		)
		return
	}
	rolesChanged := 0
	for role in changes.roles {
		known, knownOK := state.knownRoles[role.id]
		if knownOK && known == role {
			continue
		}
		MainRouterState_sendRoleUpdated(pm, state, role)
		rolesChanged += 1
	}
	for roleID in changes.deletedRoleIds {
		if roleID in state.knownRoles {
			MainRouterState_sendRoleDeleted(pm, state, roleID)
			rolesChanged += 1
		}
	}

	accountsChanged := 0
	resend := make([dynamic]int)
	defer delete(resend)
	for change in changes.accounts {
		difference := MainRouterState_applyAccountChange(pm, state, change)
		if difference != {} {
			accountsChanged += 1
		}
		if difference & {.Roles, .Permissions} != {} {
			append(&resend, change.account.user.id)
		}
	}
	MainRouterState_sendRoleRoomMembershipChanges(
		pm,
		state,
		changes.membershipChanges[:],
		ROUTER_NO_PEER_ID,
	)
	MainRouterState_resendRoomLists(pm, state, resend[:])
	if rolesChanged > 0 || accountsChanged > 0 {
		fmt.printfln(
			"[Main] Applied %d account and %d role change(s) made in the database",
			accountsChanged,
			rolesChanged,
		)
	}
}

// One account as the database has it now: what differs from what clients were told goes out as
// an admin's action on it would send it, and is noted. Returns what differed; for an account
// that already matches nothing is sent, so a change is never announced twice. An account the
// router never heard of (made with SQL) differs in everything.
@(private = "file")
MainRouterState_applyAccountChange :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	change: common.DatabaseAccountChange,
) -> bit_set[AccountStateField] {
	account := change.account
	userID := account.user.id
	current := common.DatabaseAccountState {
		userId         = userID,
		nickname       = account.user.nickname,
		nicknameLocked = account.nicknameLocked,
		isBanned       = account.user.isBanned,
		roleIds        = account.user.roleIds,
		permissions    = account.permissions,
	}
	difference := bit_set[AccountStateField]{.Nickname, .NicknameLock, .Ban, .Roles, .Permissions}
	if known, knownOK := state.knownAccounts[userID]; knownOK {
		difference = accountStateDifference(known, current)
	}
	MainRouterState_noteKnownAccount(state, current)

	// Restrictions have a channel of their own, which announces them.
	user := account.user
	user.isRestricted = MainRouterState_userIsRestricted(state, userID)
	renamed := .Nickname in difference
	if renamed {
		// Before anything names the sessions, also the offline notice of a ban.
		MainRouterState_renameUserSessions(state, userID, user.nickname)
	}
	if .Ban in difference && user.isBanned {
		MainRouterState_endUserSessions(pm, state, userID, .Banned, change.banReason)
	}
	// A changed set of permissions alone is not in a UserSummary.
	if difference - {.Permissions} != {} {
		MainRouterState_broadcastUserUpdated(pm, state, user)
	}
	if difference & {.Nickname, .NicknameLock, .Roles, .Permissions} != {} {
		MainRouterState_sendMessageToUserID(
			pm,
			state,
			userID,
			.ServerAccountUpdated,
			common.ServerAccountUpdatedPayload {
				isAdmin = user.isAdmin,
				nickname = user.nickname,
				nicknameLocked = account.nicknameLocked,
				permissions = account.permissions,
				isRestricted = user.isRestricted,
			},
		)
		MainRouterState_setUserSessionPermissions(pm, state, userID, account.permissions)
	}
	if renamed && MainRouterState_isUserOnline(state, userID) {
		MainRouterState_broadcastPresence(pm, state, userID, user.nickname, true, 0)
		MainRouterState_voiceRefreshUserRooms(pm, state, userID)
	}
	// Whatever the difference says: the statement took the account out of these rooms.
	MainRouterState_sendBanRemovals(
		pm,
		state,
		userID,
		account.banRemovals[:],
		ROUTER_NO_PEER_ID,
	)
	if len(account.failedRoomIDs) > 0 {
		fmt.printfln(
			"[Main] Account %d was banned in the database, but encrypted room(s) %v could not " +
			"be changed and still list it; ban it again from a client to retry",
			userID,
			account.failedRoomIDs[:],
		)
	}
	return difference
}
