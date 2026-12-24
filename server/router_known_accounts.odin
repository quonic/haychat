package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// What the router last told clients about every account and role (#75), so that a change made
// in the database is announced once and only for what differs.
//
// MainRouterState.knownAccounts holds each account's name and name lock, ban, roles and
// effective permissions, and knownRoles every role. They are read once when the router starts,
// before any session signs in, and then follow every announcement:
//
// - An action of the router's own (an admin's SetRole, Rename, Ban, SetUserRoles, SaveRole or
//   DeleteRole, a rename at sign-in, a new account) notes exactly what it announced
//   (MainRouterState_noteKnown...). Its statement also fires the notify triggers; the database
//   worker answers the action before it runs the read a notification causes, so by then the
//   note is there and nothing is announced twice.
// - A change made in the database is announced by MainRouterState_applyAccountChanges
//   (router_database_changes.odin), which notes the account as read.
//
// Noting only what was announced is what makes a lost answer harmless: when the admin who asked
// disconnected first, nothing was noted, and the notification announces the change instead.

MainRouterState_loadKnownAccounts :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		common.DatabaseKnownAccountsRequest{},
		PendingDBRequest{requestType = .LoadKnownAccounts},
	)
}

// The first answer fills the snapshot and announces nothing: no session is there yet, and
// clients read everything when they sign in. When the first loads failed, sessions may be there,
// and changes they were not told of (MainRouterState_unannouncedAccounts): those stay out of the
// snapshot, so that their own read finds them different and announces them. A later answer (a
// resync after the change listener (re)connected) only finds what differs, which is then read
// again and applied like a notification.
MainRouterState_handleKnownAccountsResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	loaded, loadedOK := response.result.(common.DatabaseKnownAccountsResult)
	if !response.success || !loadedOK {
		MainRouterState_databaseChangesFailed(state, request, response.message)
		return
	}
	MainRouterState_databaseChangesWorked(state)
	if !state.knownAccountsLoaded {
		users, roles, unread := MainRouterState_unannouncedAccounts(state)
		defer delete(users)
		defer delete(roles)
		defer delete(unread)
		MainRouterState_clearKnownAccounts(state)
		for account in loaded.accounts {
			if account.userId not_in users {
				MainRouterState_noteKnownAccount(state, account)
			}
		}
		for role in loaded.roles {
			if role.id not_in roles {
				MainRouterState_noteKnownRole(state, role)
			}
		}
		// A role is only announced as deleted when it was known, so these are, as nothing a real
		// role matches.
		for roleID in roles {
			MainRouterState_noteKnownRole(state, common.RoleSummary{id = roleID})
		}
		state.knownAccountsLoaded = true
		MainRouterState_accountsChangedInDatabase(pm, state, unread[:], nil)
		return
	}

	userIDs := make([dynamic]int)
	defer delete(userIDs)
	accountExists := make(map[int]bool)
	defer delete(accountExists)
	for account in loaded.accounts {
		accountExists[account.userId] = true
		known, knownOK := state.knownAccounts[account.userId]
		if !knownOK || accountStateDifference(known, account) != {} {
			append(&userIDs, account.userId)
		}
	}
	roleIDs := make([dynamic]int)
	defer delete(roleIDs)
	roleExists := make(map[int]bool)
	defer delete(roleExists)
	for role in loaded.roles {
		roleExists[role.id] = true
		known, knownOK := state.knownRoles[role.id]
		if !knownOK || known != role {
			append(&roleIDs, role.id)
		}
	}
	for roleID in state.knownRoles {
		if !roleExists[roleID] {
			append(&roleIDs, roleID)
		}
	}
	// An account deleted from the database: there is no message for it (nothing in HayChat
	// deletes accounts), so it is only forgotten.
	gone := make([dynamic]int)
	defer delete(gone)
	for userID in state.knownAccounts {
		if !accountExists[userID] {
			append(&gone, userID)
		}
	}
	for userID in gone {
		MainRouterState_forgetKnownAccount(state, userID)
	}
	slice.sort(userIDs[:])
	slice.sort(roleIDs[:])
	MainRouterState_accountsChangedInDatabase(pm, state, userIDs[:], roleIDs[:])
}

// What the first snapshot must not take as announced (each distinct, owned by the caller): the
// accounts and roles whose change is being read or waits to be read again
// (DatabaseChangesRetry), and the accounts with a session. A change of the latter that no
// notification brought would otherwise never be noticed, and a banned account stay connected;
// unread lists those of them no read is under way for.
@(private = "file")
MainRouterState_unannouncedAccounts :: proc(
	state: ^MainRouterState,
) -> (
	users: map[int]bool,
	roles: map[int]bool,
	unread: [dynamic]int,
) {
	for userID in state.databaseChangesRetry.userIDs {
		users[userID] = true
	}
	for roleID in state.databaseChangesRetry.roleIDs {
		roles[roleID] = true
	}
	for _, request in state.pendingDatabaseRequests {
		if request.requestType == .AccountChanges {
			for userID in request.changedUserIDs {
				users[userID] = true
			}
			for roleID in request.changedRoleIDs {
				roles[roleID] = true
			}
		}
	}
	for _, session in state.peerSessions {
		if session.isAuthenticated && session.authenticatedUserID not_in users {
			users[session.authenticatedUserID] = true
			append(&unread, session.authenticatedUserID)
		}
	}
	slice.sort(unread[:])
	return users, roles, unread
}

// What of an account differs from what clients were told.
AccountStateField :: enum {
	Nickname,
	NicknameLock,
	Ban,
	Roles,
	Permissions,
}

accountStateDifference :: proc(
	known, current: common.DatabaseAccountState,
) -> bit_set[AccountStateField] {
	difference: bit_set[AccountStateField]
	if known.nickname != current.nickname {
		difference += {.Nickname}
	}
	if known.nicknameLocked != current.nicknameLocked {
		difference += {.NicknameLock}
	}
	if known.isBanned != current.isBanned {
		difference += {.Ban}
	}
	// Both ascending.
	if !slice.equal(known.roleIds[:], current.roleIds[:]) {
		difference += {.Roles}
	}
	if known.permissions != current.permissions {
		difference += {.Permissions}
	}
	return difference
}

// An account's snapshot entry, made when it has none. The pointer is valid until the map
// changes.
@(private = "file")
MainRouterState_knownAccount :: proc(
	state: ^MainRouterState,
	userID: int,
) -> ^common.DatabaseAccountState {
	if userID not_in state.knownAccounts {
		state.knownAccounts[userID] = common.DatabaseAccountState {
			userId = userID,
		}
	}
	return &state.knownAccounts[userID]
}

@(private = "file")
setKnownNickname :: proc(known: ^common.DatabaseAccountState, nickname: string) {
	if known.nickname != nickname {
		delete(known.nickname)
		known.nickname = strings.clone(nickname)
	}
}

@(private = "file")
setKnownRoleIDs :: proc(known: ^common.DatabaseAccountState, roleIDs: []int) {
	clear(&known.roleIds)
	append(&known.roleIds, ..roleIDs)
	slice.sort(known.roleIds[:])
}

// Clients were told everything about the account (it is new, or changed in the database).
// account is borrowed.
MainRouterState_noteKnownAccount :: proc(
	state: ^MainRouterState,
	account: common.DatabaseAccountState,
) {
	known := MainRouterState_knownAccount(state, account.userId)
	setKnownNickname(known, account.nickname)
	known.nicknameLocked = account.nicknameLocked
	known.isBanned = account.isBanned
	setKnownRoleIDs(known, account.roleIds[:])
	known.permissions = account.permissions
}

// A rename at sign-in was announced.
MainRouterState_noteKnownNickname :: proc(
	state: ^MainRouterState,
	userID: int,
	nickname: string,
) {
	setKnownNickname(MainRouterState_knownAccount(state, userID), nickname)
}

// An admin's rename, or change of the name lock, was announced.
MainRouterState_noteKnownNicknameLock :: proc(
	state: ^MainRouterState,
	userID: int,
	nicknameLocked: bool,
) {
	MainRouterState_knownAccount(state, userID).nicknameLocked = nicknameLocked
}

MainRouterState_noteKnownBan :: proc(state: ^MainRouterState, userID: int, isBanned: bool) {
	MainRouterState_knownAccount(state, userID).isBanned = isBanned
}

// The account's roles were announced. roleIDs is borrowed.
MainRouterState_noteKnownRoleIDs :: proc(
	state: ^MainRouterState,
	userID: int,
	roleIDs: []int,
) {
	setKnownRoleIDs(MainRouterState_knownAccount(state, userID), roleIDs)
}

MainRouterState_noteKnownPermissions :: proc(
	state: ^MainRouterState,
	userID: int,
	permissions: common.ServerPermissions,
) {
	MainRouterState_knownAccount(state, userID).permissions = permissions
}

// ServerRoleUpdated went out. role is borrowed.
MainRouterState_noteKnownRole :: proc(state: ^MainRouterState, role: common.RoleSummary) {
	noted := common.RoleSummary_clone(role)
	if known, ok := &state.knownRoles[role.id]; ok {
		common.RoleSummary_deinit(known)
	}
	state.knownRoles[role.id] = noted
}

// The accounts clients were last told hold the role, appended to holders. Ask before
// MainRouterState_sendRoleDeleted, which takes the role off them.
MainRouterState_appendKnownRoleHolders :: proc(
	state: ^MainRouterState,
	roleID: int,
	holders: ^[dynamic]int,
) {
	for userID, account in state.knownAccounts {
		if slice.contains(account.roleIds[:], roleID) {
			append(holders, userID)
		}
	}
}

// ServerRoleDeleted went out. Clients take the role off every account themselves, so it leaves
// the accounts here too.
MainRouterState_noteKnownRoleDeleted :: proc(state: ^MainRouterState, roleID: int) {
	if known, ok := &state.knownRoles[roleID]; ok {
		common.RoleSummary_deinit(known)
		delete_key(&state.knownRoles, roleID)
	}
	for _, &account in state.knownAccounts {
		if index, held := slice.linear_search(account.roleIds[:], roleID); held {
			ordered_remove(&account.roleIds, index)
		}
	}
}

@(private = "file")
MainRouterState_forgetKnownAccount :: proc(state: ^MainRouterState, userID: int) {
	if known, ok := &state.knownAccounts[userID]; ok {
		common.DatabaseAccountState_deinit(known)
		delete_key(&state.knownAccounts, userID)
	}
}

MainRouterState_clearKnownAccounts :: proc(state: ^MainRouterState) {
	for _, &account in state.knownAccounts {
		common.DatabaseAccountState_deinit(&account)
	}
	clear(&state.knownAccounts)
	for _, &role in state.knownRoles {
		common.RoleSummary_deinit(&role)
	}
	clear(&state.knownRoles)
}
