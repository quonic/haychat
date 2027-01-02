package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:time"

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
//
// A read that fails is asked again (DatabaseChangesRetry): the database worker answers a failed
// statement and carries on, so no restart, and with it no resync, would make up for it.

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
// tell apart.
MainRouterState_databaseChangesListening :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	MainRouterState_loadRestrictedUsers(pm, state)
	MainRouterState_loadKnownAccounts(pm, state)
}

// The reads of changed rows that failed, or that a stopped service took with it, and are asked
// again: a change nobody reads would be lost, and a banned account stay connected. The IDs
// are kept rather than left to a resync, which finds only what differs from the snapshot: a
// deleted role is off its holders there as soon as its own read worked, so a failed read of the
// holders would leave them in its Role rooms.
//
// All of them go again together after a pause that doubles from DATABASE_LISTENER_RETRY_MIN to
// DATABASE_LISTENER_RETRY_MAX until every read works. After DATABASE_CHANGES_SPLIT_AFTER failed
// rounds they go in smaller requests, down to one row each, so a row that cannot be read holds
// back only itself; it is named in the log once it is alone. It never gives up: the row may be a
// ban, and what keeps it from being read (a full disk, a lock) may pass. At its longest that is
// DATABASE_CHANGES_READS_MAX statements of each kind every 30 s.
//
// Without a database connection (#276) nothing is asked and nothing logged; the router asks at
// once when it is back (MainRouterState_databaseConnectionChanged).
DatabaseChangesRetry :: struct {
	restrictedUserIDs: [dynamic]int,
	userIDs:           [dynamic]int,
	roleIDs:           [dynamic]int,
	loadRestricted:    bool,
	loadAccounts:      bool,
	repairDevices:     bool, // Protocol 55 (MainRouterState_repairDevices)
	waiting:           bool,
	dueAt:             time.Tick,
	failures:          int, // Rounds with a failed read since everything last worked
}

DATABASE_CHANGES_SPLIT_AFTER :: 3
DATABASE_CHANGES_READS_MAX :: 64

// The pause after a round of reads failed, failures of them before it.
databaseChangesRetryPause :: proc(failures: int) -> time.Duration {
	pause := DATABASE_LISTENER_RETRY_MIN
	for _ in 0 ..< failures {
		pause = min(pause * 2, DATABASE_LISTENER_RETRY_MAX)
	}
	return pause
}

// How many of count rows go into one request, after failures failed rounds. A request that worked
// leaves the retry, so the rows that remain are soon few enough to go alone.
databaseChangesReadSize :: proc(failures: int, count: int) -> int {
	if failures < DATABASE_CHANGES_SPLIT_AFTER {
		return max(count, 1)
	}
	return max((count + DATABASE_CHANGES_READS_MAX - 1) / DATABASE_CHANGES_READS_MAX, 1)
}

// The reads the retry looks after.
@(private = "file")
DATABASE_CHANGES_READS :: bit_set[PendingDBRequestType] {
	.RestrictedChanges,
	.AccountChanges,
	.LoadRestrictedUsers,
	.LoadKnownAccounts,
	.RepairDevices,
}

DatabaseChangesRetry_deinit :: proc(retry: ^DatabaseChangesRetry) {
	delete(retry.restrictedUserIDs)
	delete(retry.userIDs)
	delete(retry.roleIDs)
	retry^ = {}
}

// request, one of the reads of this file or a load, brought no answer: message says why, and is
// logged once until a read works again.
MainRouterState_databaseChangesFailed :: proc(
	state: ^MainRouterState,
	request: PendingDBRequest,
	message: string,
) {
	addMissing :: proc(ids: ^[dynamic]int, more: []int) {
		for id in more {
			if !slice.contains(ids[:], id) {
				append(ids, id)
			}
		}
	}

	retry := &state.databaseChangesRetry
	#partial switch request.requestType {
	case .RestrictedChanges:
		addMissing(&retry.restrictedUserIDs, request.changedUserIDs[:])
	case .AccountChanges:
		addMissing(&retry.userIDs, request.changedUserIDs[:])
		addMissing(&retry.roleIDs, request.changedRoleIDs[:])
	case .LoadRestrictedUsers:
		retry.loadRestricted = true
	case .LoadKnownAccounts:
		retry.loadAccounts = true
	case .RepairDevices:
		retry.repairDevices = true
	}
	if state.databaseDisconnected {
		retry.waiting = true
		return
	}
	// The failed rounds before this one, whose first failure already counted it.
	failures := retry.waiting ? retry.failures - 1 : retry.failures
	if failures == DATABASE_CHANGES_SPLIT_AFTER {
		// The first round of smaller requests: what fails alone is the row itself.
		userIDs, roleIDs := request.changedUserIDs[:], request.changedRoleIDs[:]
		if len(userIDs) == 1 && len(roleIDs) == 0 {
			fmt.printfln(
				"[Main] Account %d changed in the database but cannot be read (retrying): %s",
				userIDs[0],
				message,
			)
		} else if len(roleIDs) == 1 && len(userIDs) == 0 {
			fmt.printfln(
				"[Main] Role %d changed in the database but cannot be read (retrying): %s",
				roleIDs[0],
				message,
			)
		}
	}
	if retry.waiting {
		return
	}
	if failures == 0 {
		fmt.printfln(
			"[Main] Could not read accounts and roles changed in the database (retrying): %s",
			message,
		)
	}
	retry.failures = min(failures + 1, 16)
	retry.waiting = true
	retry.dueAt = time.tick_add(time.tick_now(), databaseChangesRetryPause(failures))
}

// One of the reads worked. The retry starts over once all of them did: of a round of smaller
// requests most work, and the pause must go on growing for the row that does not.
MainRouterState_databaseChangesWorked :: proc(state: ^MainRouterState) {
	if state.databaseChangesRetry.waiting {
		return
	}
	for _, request in state.pendingDatabaseRequests {
		if request.requestType in DATABASE_CHANGES_READS {
			return
		}
	}
	state.databaseChangesRetry.failures = 0
}

// Called by the main loop every pass: asks again what failed once its pause is over.
MainRouterState_databaseChangesTick :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
) {
	if !state.databaseChangesRetry.waiting ||
	   state.databaseDisconnected ||
	   time.tick_diff(state.databaseChangesRetry.dueAt, now) < 0 {
		return
	}
	failed := state.databaseChangesRetry
	defer DatabaseChangesRetry_deinit(&failed)
	state.databaseChangesRetry = {
		failures = failed.failures,
	}
	// The changes before the loads: a first load announces nothing of its own, so the fewer
	// changes wait by then the better (MainRouterState_unannouncedAccounts has the rest). The roles
	// before the accounts, as the change listener sends them.
	readSize :: databaseChangesReadSize
	for ids := failed.restrictedUserIDs[:]; len(ids) > 0; {
		size := min(readSize(failed.failures, len(failed.restrictedUserIDs)), len(ids))
		MainRouterState_restrictedChangedInDatabase(pm, state, ids[:size])
		ids = ids[size:]
	}
	if failed.failures < DATABASE_CHANGES_SPLIT_AFTER {
		MainRouterState_accountsChangedInDatabase(pm, state, failed.userIDs[:], failed.roleIDs[:])
	} else {
		for ids := failed.roleIDs[:]; len(ids) > 0; {
			size := min(readSize(failed.failures, len(failed.roleIDs)), len(ids))
			MainRouterState_accountsChangedInDatabase(pm, state, nil, ids[:size])
			ids = ids[size:]
		}
		for ids := failed.userIDs[:]; len(ids) > 0; {
			size := min(readSize(failed.failures, len(failed.userIDs)), len(ids))
			MainRouterState_accountsChangedInDatabase(pm, state, ids[:size], nil)
			ids = ids[size:]
		}
	}
	if failed.loadRestricted {
		MainRouterState_loadRestrictedUsers(pm, state)
	}
	if failed.loadAccounts {
		MainRouterState_loadKnownAccounts(pm, state)
	}
	if failed.repairDevices {
		MainRouterState_repairDevices(pm, state)
	}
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
		PendingDBRequest {
			requestType = .RestrictedChanges,
			changedUserIDs = slice.clone_to_dynamic(userIDs),
		},
	)
}

MainRouterState_handleRestrictedChangesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	changes, changesOK := response.result.(common.DatabaseRestrictedChangesResult)
	if !response.success || !changesOK {
		MainRouterState_databaseChangesFailed(state, request, response.message)
		return
	}
	MainRouterState_databaseChangesWorked(state)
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
		PendingDBRequest {
			requestType = .AccountChanges,
			changedUserIDs = slice.clone_to_dynamic(userIDs),
			changedRoleIDs = slice.clone_to_dynamic(roleIDs),
		},
	)
}

// Announces what differs from what clients were told, with the messages a client-made change
// sends, in the order router_roles.odin and router_admin.odin send them: the roles
// (ServerRoleUpdated, ServerRoleDeleted), then each account (MainRouterState_applyAccountChange),
// the Role room memberships, and one fresh room list for every account whose roles or
// permissions moved, a deleted role's holders included.
MainRouterState_handleAccountChangesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	changes, changesOK := response.result.(common.DatabaseAccountChangesResult)
	if !response.success || !changesOK {
		MainRouterState_databaseChangesFailed(state, request, response.message)
		return
	}
	MainRouterState_databaseChangesWorked(state)
	resend := make([dynamic]int)
	defer delete(resend)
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
			// The role's room grants (protocol 24) went with it, so its holders' room permissions
			// moved even when it gave no server permission. They are collected before the deletion
			// takes the role off them in the snapshot: their own notification then finds nothing
			// different. Sending the list also updates who the voice relay lets speak.
			MainRouterState_appendKnownRoleHolders(state, roleID, &resend)
			MainRouterState_sendRoleDeleted(pm, state, roleID)
			rolesChanged += 1
		}
	}

	accountsChanged := 0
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
// router never heard of (made with SQL) differs in everything. An account in another's place
// (protocol 61, router_replace_account.odin) comes this way too.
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
			"[Main] Account %d was banned, but encrypted room(s) %v could not be changed and " +
			"still list it; ban it again from a client to retry",
			userID,
			account.failedRoomIDs[:],
		)
	}
	return difference
}
