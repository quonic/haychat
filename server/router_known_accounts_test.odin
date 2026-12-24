package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Roles, bans and names changed in the database (#75, router_known_accounts.odin and
// router_database_changes.odin): each reaches the sessions with the messages of a client-made
// change, once, the router's own actions are not announced again by the notification they fire,
// and a resync reads only what differs. The database is stubbed; the triggers and statements
// run against PostgreSQL in database_account_changes_test.odin.

@(private = "file")
KNOWN_TEST_ADMIN_ROLE :: 1
@(private = "file")
KNOWN_TEST_ROLE :: 7

// The accounts routerChangeTestSignIn signs in and two roles, as the first load brings them before
// anyone does.
@(private = "file")
knownTestLoad :: proc(h: ^RouterTestHarness) {
	MainRouterState_loadKnownAccounts(&h.pm, &h.state)
	query := routerPollDatabaseQuery(h)
	_, isLoad := query.request.(common.DatabaseKnownAccountsRequest)
	assert(isLoad, fmt.tprintf("expected accounts and roles read, got %v", query.request))
	result := common.DatabaseKnownAccountsResult {
		accounts = make([dynamic]common.DatabaseAccountState),
		roles    = make([dynamic]common.RoleSummary),
	}
	append(
		&result.accounts,
		knownTestState(1, "admin", {KNOWN_TEST_ADMIN_ROLE}, common.SERVER_PERMISSIONS_ALL),
		knownTestState(2, "bob"),
		knownTestState(5, "erin", {KNOWN_TEST_ROLE}, {.ManageRooms}),
	)
	append(
		&result.roles,
		knownTestRole(KNOWN_TEST_ADMIN_ROLE, "admin", common.SERVER_PERMISSIONS_ALL, true),
		knownTestRole(KNOWN_TEST_ROLE, "builders", {.ManageRooms}),
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
	assert(
		h.state.knownAccountsLoaded &&
		len(h.state.knownAccounts) == 3 &&
		len(h.state.knownRoles) == 2,
		"expected the first load to fill the snapshot",
	)
	routerTestExpectNoNetworkMessage(h, "the first load announced something")
	routerTestExpectNoDatabaseQuery(h, "the first load read something again")
}

@(private = "file")
knownTestState :: proc(
	userID: int,
	nickname: string,
	roleIDs: []int = nil,
	permissions := common.ServerPermissions{},
	isBanned := false,
	nicknameLocked := false,
) -> common.DatabaseAccountState {
	return {
		userId = userID,
		nickname = strings.clone(nickname),
		nicknameLocked = nicknameLocked,
		isBanned = isBanned,
		roleIds = slice.clone_to_dynamic(roleIDs),
		permissions = permissions,
	}
}

@(private = "file")
knownTestRole :: proc(
	roleID: int,
	name: string,
	permissions: common.ServerPermissions,
	builtin := false,
) -> common.RoleSummary {
	return {
		id = roleID,
		name = strings.clone(name),
		permissions = permissions,
		builtin = builtin,
		position = roleID,
	}
}

// An account as DATABASE_CHANGED_ACCOUNTS_SQL and the admin statements report it. Owned.
@(private = "file")
knownTestAccount :: proc(
	userID: int,
	nickname: string,
	roleIDs: []int = nil,
	permissions := common.ServerPermissions{},
	isBanned := false,
	nicknameLocked := false,
	previousNickname := "",
) -> common.DatabaseAdminUserResult {
	return {
		outcome = .Applied,
		changed = true,
		user = {
			id = userID,
			nickname = strings.clone(nickname),
			isAdmin = slice.contains(roleIDs, KNOWN_TEST_ADMIN_ROLE),
			isBanned = isBanned,
			roleIds = slice.clone_to_dynamic(roleIDs),
		},
		nicknameLocked = nicknameLocked,
		permissions = permissions,
		previousNickname = strings.clone(len(previousNickname) > 0 ? previousNickname : nickname),
	}
}

// Hands the router a notification as the main loop does and returns the read it asked for.
@(private = "file")
knownTestNotify :: proc(
	h: ^RouterTestHarness,
	channel: DatabaseChangeChannel,
	ids: []int,
) -> (
	DatabaseQuery,
	common.DatabaseAccountChangesRequest,
) {
	assert(
		mainLoopHandleMessage(
			&h.pm,
			&h.state,
			DatabaseChangeNotification{channel = channel, ids = slice.clone_to_dynamic(ids)},
		),
		"expected the main loop to keep running",
	)
	query := routerPollDatabaseQuery(h)
	request, requestOK := query.request.(common.DatabaseAccountChangesRequest)
	assert(requestOK, fmt.tprintf("expected the rows read again, got %v", query.request))
	return query, request
}

@(private = "file")
knownTestAnswer :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	result: common.DatabaseAccountChangesResult,
) {
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
}

@(private = "file")
knownTestChange :: proc(
	account: common.DatabaseAdminUserResult,
	banReason := "",
) -> common.DatabaseAccountChangesResult {
	result := common.DatabaseAccountChangesResult {
		accounts = make([dynamic]common.DatabaseAccountChange),
	}
	append(
		&result.accounts,
		common.DatabaseAccountChange{account = account, banReason = strings.clone(banReason)},
	)
	return result
}

// Answers a notification for one account and requires that nothing is sent or asked for.
@(private = "file")
knownTestExpectQuiet :: proc(
	h: ^RouterTestHarness,
	account: common.DatabaseAdminUserResult,
	why: string,
) {
	query, _ := knownTestNotify(h, .Accounts, []int{account.user.id})
	knownTestAnswer(h, query, knownTestChange(account, "a reason"))
	routerTestExpectNoNetworkMessage(h, why)
	routerTestExpectNoDatabaseQuery(h, why)
}

@(private = "file")
knownTestPeers :: proc(transports: ^[3]common.TransportState) -> [3]RouterTestPeer {
	return {
		{peerID = 1, transport = &transports[0]},
		{peerID = 2, transport = &transports[1]},
		{peerID = 3, transport = &transports[2]},
	}
}

// Sends one of the admin's requests and answers its statement with result.
@(private = "file")
knownTestAdminAction :: proc(
	h: ^RouterTestHarness,
	transport: ^common.TransportState,
	messageType: common.MessageType,
	payload: any,
	result: common.DatabaseQueryResult,
) {
	routerTestSendSealed(h, transport, 1, messageType, payload)
	action := routerPollDatabaseQuery(h)
	IPC__database_query_request_deinit(action.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		action.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
}

// deploy/sql/make-admin.sql on a connected account: its sessions, every other session and its
// room list hear of it as of an admin's grant, and only once.
@(test)
testRoleGrantedInTheDatabaseReachesSessionsOnce :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	peers := knownTestPeers(&transports)

	query, request := knownTestNotify(&h, .Accounts, []int{2})
	assert(
		slice.equal(request.userIds[:], []int{2}) &&
		len(request.roleIds) == 0 &&
		len(request.bannedUserIds) == 0 &&
		request.serverIdentityPublicKey == h.state.serverIdentityPublicKey,
		fmt.tprintf("expected only bob read again, got %v", request),
	)
	granted := []int{KNOWN_TEST_ADMIN_ROLE}
	knownTestAnswer(
		&h,
		query,
		knownTestChange(knownTestAccount(2, "bob", granted, common.SERVER_PERMISSIONS_ALL)),
	)

	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	for peerID in u32(1) ..= 3 {
		count := routerChangeTestCount(messages[:], peerID, .ServerUserUpdated)
		assert(count == 1, fmt.tprintf("expected peer %d told of bob once, got %d", peerID, count))
	}
	assert(
		routerChangeTestCount(messages[:], 2, .ServerAccountUpdated) == 1 && len(messages) == 4,
		fmt.tprintf("expected bob's own update and nothing else, got %v", messages),
	)
	for message in messages {
		if message.messageType == .ServerAccountUpdated {
			updated: common.ServerAccountUpdatedPayload
			assert(cbor.unmarshal(message.payload, &updated) == nil, "expected its payload")
			defer delete(updated.nickname)
			assert(
				updated.isAdmin && updated.permissions == common.SERVER_PERMISSIONS_ALL,
				fmt.tprintf("expected bob told he is an admin, got %v", updated),
			)
		}
	}
	session, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(
		session.permissions == common.SERVER_PERMISSIONS_ALL,
		"expected bob's session to carry its new permissions",
	)
	roomList := routerPollDatabaseQuery(&h)
	listed, isRoomList := roomList.request.(common.DatabaseRoomListRequest)
	assert(isRoomList && listed.userId == 2, "expected bob's room list resent")
	routerTestExpectNoDatabaseQuery(&h, "more than bob's room list was read")

	knownTestExpectQuiet(
		&h,
		knownTestAccount(2, "bob", granted, common.SERVER_PERMISSIONS_ALL),
		"a grant applied before was announced again",
	)
}

// A SQL ban ends the account's sessions with its reason and fans out the encrypted rooms the
// statement took it out of; the account is then named as banned, so a repeat does nothing.
@(test)
testBanInTheDatabaseEndsSessions :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	peers := knownTestPeers(&transports)

	banned := knownTestAccount(5, "erin", {KNOWN_TEST_ROLE}, {.ManageRooms}, isBanned = true)
	banned.banRemovals = make([dynamic]common.DatabaseBanRoomRemoval)
	append(
		&banned.banRemovals,
		common.DatabaseBanRoomRemoval {
			roomId = 9,
			logEntry = slice.clone([]u8{1, 2, 3}),
			logVersion = 4,
			memberUserIDs = slice.clone_to_dynamic([]int{2}),
			managerUserIDs = slice.clone_to_dynamic([]int{2}),
		},
	)
	query, _ := knownTestNotify(&h, .Accounts, []int{5})
	knownTestAnswer(&h, query, knownTestChange(banned, "spam"))
	assert(!MainRouterState_isUserOnline(&h.state, 5), "expected erin's session over")

	ended, bobsLog, bobsMembership, bobsUser, adminsLog := 0, 0, 0, 0, 0
	for {
		msg, err := IPC_Client_poll(h.networkFd)
		if err != nil {
			break
		}
		defer IPC__message_deinit(&msg)
		#partial switch m in msg {
		case NetworkDisconnectPeer:
			assert(m.peerId == 3, "expected only erin's peer disconnected")
			ended += 10
		case NetworkSendData:
			outer := routerDecodePacketBytes(m.data)
			defer delete(outer.payload)
			for peer in peers {
				if peer.peerID != m.peerId {
					continue
				}
				inner, openOK := common.openPacketForSession(peer.transport, outer)
				assert(openOK, "expected the message to open")
				defer delete(inner.payload)
				#partial switch inner.messageType {
				case .ServerSessionEnded:
					payload: common.ServerSessionEndedPayload
					assert(cbor.unmarshal(inner.payload, &payload) == nil, "expected its payload")
					defer common.ServerSessionEndedPayload_deinit(&payload)
					assert(
						peer.peerID == 3 && payload.kind == .Banned && payload.reason == "spam",
						fmt.tprintf("expected erin told of the ban, got %v", payload),
					)
					ended += 1
				case .ServerRoomLog:
					bobsLog += peer.peerID == 2 ? 1 : 0
					adminsLog += peer.peerID == 1 ? 1 : 0
				case .ServerRoomMembershipChanged:
					bobsMembership += peer.peerID == 2 ? 1 : 0
				case .ServerUserUpdated:
					bobsUser += peer.peerID == 2 ? 1 : 0
				}
			}
		}
	}
	assert(ended == 11, fmt.tprintf("expected one ended and disconnected session, got %d", ended))
	assert(
		bobsLog == 1 && bobsMembership == 1 && bobsUser == 1 && adminsLog == 0,
		fmt.tprintf(
			"expected the room's member told, got %d/%d/%d/%d",
			bobsLog,
			bobsMembership,
			bobsUser,
			adminsLog,
		),
	)
	routerChangeTestDropQueries(&h)

	again, request := knownTestNotify(&h, .Accounts, []int{5})
	assert(
		slice.equal(request.bannedUserIds[:], []int{5}),
		fmt.tprintf("expected erin named as banned already, got %v", request),
	)
	knownTestAnswer(
		&h,
		again,
		knownTestChange(
			knownTestAccount(5, "erin", {KNOWN_TEST_ROLE}, {.ManageRooms}, isBanned = true),
			"spam",
		),
	)
	routerTestExpectNoNetworkMessage(&h, "a ban applied before was announced again")

	// The unban only updates the directory.
	lifted, _ := knownTestNotify(&h, .Accounts, []int{5})
	knownTestAnswer(
		&h,
		lifted,
		knownTestChange(knownTestAccount(5, "erin", {KNOWN_TEST_ROLE}, {.ManageRooms})),
	)
	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	assert(
		len(messages) == 2 &&
		routerChangeTestCount(messages[:], 1, .ServerUserUpdated) == 1 &&
		routerChangeTestCount(messages[:], 2, .ServerUserUpdated) == 1,
		fmt.tprintf("expected erin's entry updated for the others, got %v", messages),
	)
}

// A role edited in the database reaches everyone and its holders' permissions with it; a
// deleted one leaves the accounts without a ServerUserUpdated, as a client's delete does.
@(test)
testRoleRowsChangedInTheDatabaseReachSessions :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	peers := knownTestPeers(&transports)

	// The role gains CreateInvites; the statement also returns its holder.
	wider := common.ServerPermissions{.ManageRooms, .CreateInvites}
	for round in 0 ..< 2 {
		query, request := knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
		assert(
			slice.equal(request.roleIds[:], []int{KNOWN_TEST_ROLE}) && len(request.userIds) == 0,
			fmt.tprintf("expected the role read again, got %v", request),
		)
		edited := knownTestChange(knownTestAccount(5, "erin", {KNOWN_TEST_ROLE}, wider))
		append(&edited.roles, knownTestRole(KNOWN_TEST_ROLE, "builders", wider))
		knownTestAnswer(&h, query, edited)
		messages := routerChangeTestCollect(&h, peers[:])
		defer RouterChangeTestMessages_deinit(&messages)
		if round == 1 {
			assert(len(messages) == 0, fmt.tprintf("expected nothing twice, got %v", messages))
			routerTestExpectNoDatabaseQuery(&h, "a room list resent twice")
			continue
		}
		for peerID in u32(1) ..= 3 {
			count := routerChangeTestCount(messages[:], peerID, .ServerRoleUpdated)
			assert(count == 1, fmt.tprintf("expected peer %d told of the role once", peerID))
		}
		assert(
			len(messages) == 4 && routerChangeTestCount(messages[:], 3, .ServerAccountUpdated) == 1,
			fmt.tprintf("expected erin's permissions and no user update, got %v", messages),
		)
		roomList := routerPollDatabaseQuery(&h)
		listed, isRoomList := roomList.request.(common.DatabaseRoomListRequest)
		assert(isRoomList && listed.userId == 5, "expected erin's room list resent")
	}

	// Deleted: the role's notification comes first, then its former holder's.
	query, _ := knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
	deleted := common.DatabaseAccountChangesResult{}
	append(&deleted.deletedRoleIds, KNOWN_TEST_ROLE)
	knownTestAnswer(&h, query, deleted)
	knownTestExpectRoomList(&h, 5, "the deleted role's grants")
	query, _ = knownTestNotify(&h, .Accounts, []int{5})
	holder := knownTestChange(knownTestAccount(5, "erin"))
	append(
		&holder.membershipChanges,
		common.DatabaseRoomMembershipChange {
			roomId = 4,
			userId = 5,
			memberUserIDs = slice.clone_to_dynamic([]int{2}),
		},
	)
	knownTestAnswer(&h, query, holder)
	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	for peerID in u32(1) ..= 3 {
		assert(
			routerChangeTestCount(messages[:], peerID, .ServerRoleDeleted) == 1 &&
			routerChangeTestCount(messages[:], peerID, .ServerUserUpdated) == 0,
			fmt.tprintf("expected peer %d told only that the role is gone", peerID),
		)
	}
	assert(
		routerChangeTestCount(messages[:], 3, .ServerAccountUpdated) == 1 &&
		routerChangeTestCount(messages[:], 3, .ServerRoomMembershipChanged) == 1 &&
		routerChangeTestCount(messages[:], 2, .ServerRoomMembershipChanged) == 1,
		fmt.tprintf("expected erin's permissions and the Role room she left, got %v", messages),
	)
	routerChangeTestDropQueries(&h)
	knownTestExpectQuiet(&h, knownTestAccount(5, "erin"), "a deleted role announced twice")
}

// Requires that exactly userID's room list is read, after whatever its test did.
@(private = "file")
knownTestExpectRoomList :: proc(h: ^RouterTestHarness, userID: int, why: string) {
	query := routerPollDatabaseQuery(h)
	defer IPC__database_query_request_deinit(query.request)
	listed, isRoomList := query.request.(common.DatabaseRoomListRequest)
	assert(
		isRoomList && listed.userId == userID,
		fmt.tprintf("expected account %d's room list resent for %s, got %v", userID, why, query),
	)
	routerTestExpectNoDatabaseQuery(h, why)
}

// A role that gives no server permission still carries room grants (protocol 24): given, taken
// or deleted in the database, its holder gets a fresh room list, which is also what the voice
// relay learns a lost Speak from. A deletion takes the role off the holder in the snapshot
// before the holder's own notification, which therefore finds nothing.
@(test)
testRoleWithoutPermissionsInTheDatabaseResendsRoomLists :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	SPEAKERS :: 9
	give :: proc(h: ^RouterTestHarness) {
		query, _ := knownTestNotify(h, .Roles, []int{SPEAKERS})
		made := common.DatabaseAccountChangesResult{}
		append(&made.roles, knownTestRole(SPEAKERS, "speakers", {}))
		knownTestAnswer(h, query, made)
		routerTestExpectNoDatabaseQuery(h, "a room list resent for a role nobody holds")
		query, _ = knownTestNotify(h, .Accounts, []int{2})
		knownTestAnswer(h, query, knownTestChange(knownTestAccount(2, "bob", {SPEAKERS})))
		knownTestExpectRoomList(h, 2, "the role given")
	}

	give(&h)
	query, _ := knownTestNotify(&h, .Accounts, []int{2})
	knownTestAnswer(&h, query, knownTestChange(knownTestAccount(2, "bob")))
	knownTestExpectRoomList(&h, 2, "the role taken")

	give(&h)
	query, _ = knownTestNotify(&h, .Roles, []int{SPEAKERS})
	deleted := common.DatabaseAccountChangesResult{}
	append(&deleted.deletedRoleIds, SPEAKERS)
	knownTestAnswer(&h, query, deleted)
	knownTestExpectRoomList(&h, 2, "the role deleted")
	dropped := routerChangeTestCollect(&h, nil)
	RouterChangeTestMessages_deinit(&dropped)
	knownTestExpectQuiet(&h, knownTestAccount(2, "bob"), "the deleted role's holder told twice")

	// Deleted while the listener was away: the resync reads the role and its holder together.
	give(&h)
	assert(
		mainLoopHandleMessage(&h.pm, &h.state, DatabaseChangeListening{}),
		"expected the main loop to keep running",
	)
	restricted := routerPollDatabaseQuery(&h)
	_, isRestricted := restricted.request.(common.DatabaseRestrictedUsersRequest)
	assert(isRestricted, "expected the restricted accounts read first")
	query = routerPollDatabaseQuery(&h)
	now := common.DatabaseKnownAccountsResult{}
	append(
		&now.accounts,
		knownTestState(1, "admin", {KNOWN_TEST_ADMIN_ROLE}, common.SERVER_PERMISSIONS_ALL),
		knownTestState(2, "bob"),
		knownTestState(5, "erin", {KNOWN_TEST_ROLE}, {.ManageRooms}),
	)
	append(
		&now.roles,
		knownTestRole(KNOWN_TEST_ADMIN_ROLE, "admin", common.SERVER_PERMISSIONS_ALL, true),
		knownTestRole(KNOWN_TEST_ROLE, "builders", {.ManageRooms}),
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = now},
	)
	reread := routerPollDatabaseQuery(&h)
	request, requestOK := reread.request.(common.DatabaseAccountChangesRequest)
	assert(
		requestOK &&
		slice.equal(request.userIds[:], []int{2}) &&
		slice.equal(request.roleIds[:], []int{SPEAKERS}),
		fmt.tprintf("expected the role and its holder read again, got %v", reread.request),
	)
	both := knownTestChange(knownTestAccount(2, "bob"))
	append(&both.deletedRoleIds, SPEAKERS)
	knownTestAnswer(&h, reread, both)
	knownTestExpectRoomList(&h, 2, "the role deleted while nobody listened")
}

// The database worker answers a failed statement and carries on, so nothing restarts: the read
// is asked again for the same rows after a pause that grows, also when the database service
// took it with it, until one works. Without that a banned account stayed connected.
@(test)
testFailedReadOfADatabaseChangeIsAskedAgain :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	fail :: proc(h: ^RouterTestHarness, query: DatabaseQuery) {
		IPC__database_query_request_deinit(query.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			databaseErrorResponse(strings.clone("deadlock detected")),
		)
	}
	// Nothing goes out before the pause is over; returns the time it is.
	expectPause :: proc(h: ^RouterTestHarness, pause: time.Duration) -> time.Tick {
		now := time.tick_now()
		MainRouterState_databaseChangesTick(&h.pm, &h.state, now)
		routerTestExpectNoDatabaseQuery(h, "a failed read asked again without a pause")
		left := time.tick_diff(now, h.state.databaseChangesRetry.dueAt)
		assert(
			h.state.databaseChangesRetry.waiting &&
			left <= pause &&
			left > pause - 900 * time.Millisecond,
			fmt.tprintf("expected a pause of %v, got %v", pause, left),
		)
		return h.state.databaseChangesRetry.dueAt
	}
	poll :: proc(h: ^RouterTestHarness) -> (DatabaseQuery, common.DatabaseAccountChangesRequest) {
		query := routerPollDatabaseQuery(h)
		request, requestOK := query.request.(common.DatabaseAccountChangesRequest)
		assert(requestOK, fmt.tprintf("expected the rows read again, got %v", query.request))
		return query, request
	}

	// Two failed reads, one of them twice, become one.
	ban, _ := knownTestNotify(&h, .Accounts, []int{5})
	again, _ := knownTestNotify(&h, .Accounts, []int{2, 5})
	role, _ := knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
	for query in ([]DatabaseQuery{ban, again, role}) {
		fail(&h, query)
	}
	routerTestExpectNoNetworkMessage(&h, "a failed read announced something")
	due := expectPause(&h, time.Second)
	MainRouterState_databaseChangesTick(&h.pm, &h.state, due)
	query, request := poll(&h)
	assert(
		slice.equal(request.userIds[:], []int{5, 2}) &&
		slice.equal(request.roleIds[:], []int{KNOWN_TEST_ROLE}),
		fmt.tprintf("expected every row of the failed reads, got %v", request),
	)
	routerTestExpectNoDatabaseQuery(&h, "more than the failed rows were read")
	fail(&h, query)
	due = expectPause(&h, 2 * time.Second)

	// The database service stops with the read under way.
	MainRouterState_databaseChangesTick(&h.pm, &h.state, due)
	query, _ = poll(&h)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_prepareForProcessStop(&h.pm, &h.state, .Database, "database restarting")
	due = expectPause(&h, 4 * time.Second)
	// After DATABASE_CHANGES_SPLIT_AFTER failed rounds each row goes alone, the role first.
	MainRouterState_databaseChangesTick(&h.pm, &h.state, due)
	roleQuery, roleRequest := poll(&h)
	erinQuery, erinRequest := poll(&h)
	bobQuery, bobRequest := poll(&h)
	assert(
		len(roleRequest.userIds) == 0 &&
		slice.equal(roleRequest.roleIds[:], []int{KNOWN_TEST_ROLE}) &&
		slice.equal(erinRequest.userIds[:], []int{5}) &&
		slice.equal(bobRequest.userIds[:], []int{2}),
		fmt.tprintf(
			"expected the same rows, each alone, got %v, %v, %v",
			roleRequest,
			erinRequest,
			bobRequest,
		),
	)
	fail(&h, roleQuery)
	knownTestAnswer(
		&h,
		erinQuery,
		knownTestChange(
			knownTestAccount(5, "erin", {KNOWN_TEST_ROLE}, {.ManageRooms}, isBanned = true),
			"spam",
		),
	)
	knownTestAnswer(&h, bobQuery, knownTestChange(knownTestAccount(2, "bob")))
	// The role that cannot be read held back nobody, and what worked shortens no pause for it.
	assert(!MainRouterState_isUserOnline(&h.state, 5), "expected erin's session over at last")
	due = expectPause(&h, 8 * time.Second)
	MainRouterState_databaseChangesTick(&h.pm, &h.state, due)
	query, request = poll(&h)
	assert(
		len(request.userIds) == 0 && slice.equal(request.roleIds[:], []int{KNOWN_TEST_ROLE}),
		fmt.tprintf("expected only the role again, got %v", request),
	)
	knownTestAnswer(&h, query, {})
	assert(
		!h.state.databaseChangesRetry.waiting && h.state.databaseChangesRetry.failures == 0,
		"expected nothing left to ask again",
	)
	MainRouterState_databaseChangesTick(&h.pm, &h.state, time.tick_add(due, time.Hour))
	routerTestExpectNoDatabaseQuery(&h, "a read that worked asked again")

	// A resync's loads, and a restriction (#116), are asked again too.
	mainLoopHandleMessage(&h.pm, &h.state, DatabaseChangeListening{})
	mainLoopHandleMessage(
		&h.pm,
		&h.state,
		DatabaseChangeNotification {
			channel = .Restricted,
			ids = slice.clone_to_dynamic([]int{2}),
		},
	)
	for _ in 0 ..< 3 {
		fail(&h, routerPollDatabaseQuery(&h))
	}
	due = expectPause(&h, time.Second)
	MainRouterState_databaseChangesTick(&h.pm, &h.state, due)
	restricted := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(restricted.request)
	changed, isChanged := restricted.request.(common.DatabaseRestrictedChangesRequest)
	assert(
		isChanged && slice.equal(changed.userIds[:], []int{2}),
		fmt.tprintf("expected the restriction read again first, got %v", restricted.request),
	)
	_, isRestrictedLoad :=
		routerPollDatabaseQuery(&h).request.(common.DatabaseRestrictedUsersRequest)
	_, isAccountsLoad := routerPollDatabaseQuery(&h).request.(common.DatabaseKnownAccountsRequest)
	assert(isRestrictedLoad && isAccountsLoad, "expected both loads asked again")
	routerTestExpectNoDatabaseQuery(&h, "more than what failed was asked again")
}

// The router's own actions fire the same triggers; each notification finds the action already
// announced.
@(test)
testAdminActionsFanOutOnceWithTheirNotifications :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	peers := knownTestPeers(&transports)
	settle :: proc(h: ^RouterTestHarness, peers: []RouterTestPeer, why: string) {
		messages := routerChangeTestCollect(h, peers)
		defer RouterChangeTestMessages_deinit(&messages)
		assert(len(messages) > 1, fmt.tprintf("expected %s announced", why))
		routerChangeTestDropQueries(h)
	}

	admin := []int{KNOWN_TEST_ADMIN_ROLE}
	all := common.SERVER_PERMISSIONS_ALL
	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminSetRole,
		common.ClientAdminSetRolePayload{userId = 2, isAdmin = true},
		knownTestAccount(2, "bob", admin, all),
	)
	settle(&h, peers[:], "the grant")
	knownTestExpectQuiet(&h, knownTestAccount(2, "bob", admin, all), "the grant announced twice")

	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminRenameUser,
		common.ClientAdminRenameUserPayload{userId = 2, nickname = "robert", locked = true},
		knownTestAccount(
			2,
			"robert",
			admin,
			all,
			nicknameLocked = true,
			previousNickname = "bob",
		),
	)
	settle(&h, peers[:], "the rename")
	knownTestExpectQuiet(
		&h,
		knownTestAccount(2, "robert", admin, all, nicknameLocked = true),
		"the rename announced twice",
	)

	rolesSet := common.DatabaseRoleResult {
		outcome = .Applied,
		changed = true,
		user = {
			id = 5,
			nickname = strings.clone("erin"),
			roleIds = make([dynamic]int),
		},
	}
	append(
		&rolesSet.affected,
		common.DatabaseAccountPermissions{userId = 5, nickname = strings.clone("erin")},
	)
	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminSetUserRoles,
		common.ClientAdminSetUserRolesPayload{userId = 5},
		rolesSet,
	)
	settle(&h, peers[:], "the roles")
	knownTestExpectQuiet(&h, knownTestAccount(5, "erin"), "the roles announced twice")

	saved := common.DatabaseRoleResult {
		outcome = .Applied,
		changed = true,
		role    = knownTestRole(KNOWN_TEST_ROLE, "masons", {.CreateInvites}),
	}
	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminSaveRole,
		common.ClientAdminSaveRolePayload {
			roleId = KNOWN_TEST_ROLE,
			name = "masons",
			permissions = {.CreateInvites},
		},
		saved,
	)
	settle(&h, peers[:], "the role")
	query, _ := knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
	unchanged := common.DatabaseAccountChangesResult{}
	append(&unchanged.roles, knownTestRole(KNOWN_TEST_ROLE, "masons", {.CreateInvites}))
	knownTestAnswer(&h, query, unchanged)
	routerTestExpectNoNetworkMessage(&h, "the role announced twice")

	// Protocol 47 (#113): a move goes to everyone as one list, and the notifications for the
	// roles whose position it changed add nothing.
	order := make([dynamic]common.RoleSummary)
	append(
		&order,
		knownTestRole(KNOWN_TEST_ADMIN_ROLE, "admin", common.SERVER_PERMISSIONS_ALL, true),
		knownTestRole(KNOWN_TEST_ROLE, "masons", {.CreateInvites}),
	)
	order[1].position = 93
	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminMoveRole,
		common.ClientAdminMoveRolePayload {
			roleId = KNOWN_TEST_ROLE,
			belowRoleId = KNOWN_TEST_ADMIN_ROLE,
		},
		common.DatabaseRoleResult {
			outcome = .Applied,
			changed = true,
			roles = order,
			role = knownTestRole(KNOWN_TEST_ROLE, "masons", {.CreateInvites}),
		},
	)
	settle(&h, peers[:], "the move")
	query, _ = knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
	settled := common.DatabaseAccountChangesResult{}
	append(&settled.roles, knownTestRole(KNOWN_TEST_ROLE, "masons", {.CreateInvites}))
	settled.roles[0].position = 93
	knownTestAnswer(&h, query, settled)
	routerTestExpectNoNetworkMessage(&h, "the move announced twice")
	// The same role moved with SQL is news: a rank is what everyone's controls follow.
	query, _ = knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
	movedInSQL := common.DatabaseAccountChangesResult{}
	append(&movedInSQL.roles, knownTestRole(KNOWN_TEST_ROLE, "masons", {.CreateInvites}))
	movedInSQL.roles[0].position = 12
	knownTestAnswer(&h, query, movedInSQL)
	announced := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&announced)
	for peer in peers {
		assert(
			routerChangeTestCount(announced[:], peer.peerID, .ServerRoleUpdated) == 1,
			fmt.tprintf("expected peer %d told of the new place", peer.peerID),
		)
	}
	routerChangeTestDropQueries(&h)

	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminDeleteRole,
		common.ClientAdminDeleteRolePayload{roleId = KNOWN_TEST_ROLE},
		common.DatabaseRoleResult{outcome = .Applied, changed = true},
	)
	settle(&h, peers[:], "the deleted role")
	query, _ = knownTestNotify(&h, .Roles, []int{KNOWN_TEST_ROLE})
	gone := common.DatabaseAccountChangesResult{}
	append(&gone.deletedRoleIds, KNOWN_TEST_ROLE)
	knownTestAnswer(&h, query, gone)
	routerTestExpectNoNetworkMessage(&h, "the deleted role announced twice")

	knownTestAdminAction(
		&h,
		&transports[0],
		.ClientAdminBanUser,
		common.ClientAdminBanUserPayload{userId = 5, banned = true, reason = "spam"},
		knownTestAccount(5, "erin", isBanned = true),
	)
	settle(&h, peers[:], "the ban")
	knownTestExpectQuiet(&h, knownTestAccount(5, "erin", isBanned = true), "the ban twice")
}

// Whoever changed the roles left before the answer, which drops the action's own fan-out:
// nothing was noted, so the notification announces the change instead.
@(test)
testNotificationAnnouncesAnActionWhoseAnswerWasLost :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	peers := knownTestPeers(&transports)

	routerTestSendSealed(
		&h,
		&transports[0],
		1,
		.ClientAdminSetUserRoles,
		common.ClientAdminSetUserRolesPayload {
			userId = 2,
			roleIds = slice.clone_to_dynamic([]int{KNOWN_TEST_ROLE}, context.temp_allocator),
		},
	)
	action := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(action.request)
	query, _ := knownTestNotify(&h, .Accounts, []int{2})
	MainRouterState_removePendingRequestsForPeer(&h.state, 1)
	granted := []int{KNOWN_TEST_ROLE}
	rolesSet := common.DatabaseRoleResult {
		outcome = .Applied,
		changed = true,
		user = {
			id = 2,
			nickname = strings.clone("bob"),
			roleIds = slice.clone_to_dynamic(granted),
		},
	}
	append(
		&rolesSet.affected,
		common.DatabaseAccountPermissions {
			userId = 2,
			nickname = strings.clone("bob"),
			permissions = {.ManageRooms},
		},
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		action.request_id,
		common.DatabaseQueryResponse{success = true, result = rolesSet},
	)
	routerTestExpectNoNetworkMessage(&h, "an answer nobody waits for was announced")
	knownTestAnswer(
		&h,
		query,
		knownTestChange(knownTestAccount(2, "bob", granted, {.ManageRooms})),
	)
	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	assert(
		routerChangeTestCount(messages[:], 2, .ServerAccountUpdated) == 1 &&
		routerChangeTestCount(messages[:], 3, .ServerUserUpdated) == 1,
		fmt.tprintf("expected the notification to announce the grant, got %v", messages),
	)
	routerChangeTestDropQueries(&h)
}

// A name changed in the database: the session takes it, everyone hears of it, and the account
// learns of its lock.
@(test)
testRenameInTheDatabaseReachesSessions :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)
	peers := knownTestPeers(&transports)

	query, _ := knownTestNotify(&h, .Accounts, []int{2})
	knownTestAnswer(
		&h,
		query,
		knownTestChange(knownTestAccount(2, "robert", nicknameLocked = true)),
	)
	session, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(session.clientNickname == "robert", "expected bob's session renamed")
	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	for message in messages {
		if message.messageType == .ServerAccountUpdated {
			updated: common.ServerAccountUpdatedPayload
			assert(cbor.unmarshal(message.payload, &updated) == nil, "expected its payload")
			defer delete(updated.nickname)
			assert(
				message.peerID == 2 && updated.nickname == "robert" && updated.nicknameLocked,
				fmt.tprintf("expected bob told of his locked name, got %v", updated),
			)
		}
	}
	assert(
		routerChangeTestCount(messages[:], 1, .ServerUserUpdated) == 1 &&
		routerChangeTestCount(messages[:], 1, .ServerUserPresence) == 1 &&
		routerChangeTestCount(messages[:], 2, .ServerAccountUpdated) == 1,
		fmt.tprintf("expected the rename announced once, got %v", messages),
	)
	routerTestExpectNoDatabaseQuery(&h, "a rename asked for something")
}

// After the listener reconnects, only the accounts and roles that differ are read again; an
// account deleted from the database is forgotten without a message.
@(test)
testKnownAccountsResyncReadsWhatDiffers :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	knownTestLoad(&h)

	assert(
		mainLoopHandleMessage(&h.pm, &h.state, DatabaseChangeListening{}),
		"expected the main loop to keep running",
	)
	restricted := routerPollDatabaseQuery(&h)
	_, isRestricted := restricted.request.(common.DatabaseRestrictedUsersRequest)
	assert(isRestricted, "expected the restricted accounts read first")
	query := routerPollDatabaseQuery(&h)
	// While the listener was away: bob was banned, erin deleted, a new account made, the role
	// deleted and another created.
	result := common.DatabaseKnownAccountsResult{}
	append(
		&result.accounts,
		knownTestState(1, "admin", {KNOWN_TEST_ADMIN_ROLE}, common.SERVER_PERMISSIONS_ALL),
		knownTestState(2, "bob", isBanned = true),
		knownTestState(8, "newcomer"),
	)
	append(
		&result.roles,
		knownTestRole(KNOWN_TEST_ADMIN_ROLE, "admin", common.SERVER_PERMISSIONS_ALL, true),
		knownTestRole(KNOWN_TEST_ROLE + 1, "guides", {}),
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
	reread := routerPollDatabaseQuery(&h)
	request, requestOK := reread.request.(common.DatabaseAccountChangesRequest)
	assert(
		requestOK &&
		slice.equal(request.userIds[:], []int{2, 8}) &&
		slice.equal(request.roleIds[:], []int{KNOWN_TEST_ROLE, KNOWN_TEST_ROLE + 1}) &&
		len(request.bannedUserIds) == 0,
		fmt.tprintf("expected only what differs read again, got %v", reread.request),
	)
	assert(5 not_in h.state.knownAccounts, "expected the deleted account forgotten")
	IPC__database_query_request_deinit(reread.request)
	routerTestExpectNoNetworkMessage(&h, "a resync announced before it read the changes")
}

// A sign-in that made an account or renamed one announces it itself.
@(test)
testSignInsAreNotAnnouncedAgain :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	knownTestLoad(&h)
	routerChangeTestSignIn(&h, &transports)

	h.state.connectedPeers[4] = true
	MainRouterState_setPeerSession(&h.state, 4, RouterPeerSession_init())
	created := routerCompleteHandshake(
		&h,
		4,
		userID = 6,
		nickname = "frank",
		created = true,
		roleIDs = {KNOWN_TEST_ROLE},
	)
	defer common.TransportState_deinit(&created)
	// What the others heard of frank is not opened here.
	announced := routerChangeTestCollect(&h, nil)
	RouterChangeTestMessages_deinit(&announced)
	h.state.connectedPeers[6] = true
	MainRouterState_setPeerSession(&h.state, 6, RouterPeerSession_init())
	renamed := routerCompleteHandshake(&h, 6, userID = 2, nickname = "robert", renamed = true)
	defer common.TransportState_deinit(&renamed)
	assert(
		h.state.knownAccounts[2].nickname == "robert" &&
		slice.equal(h.state.knownAccounts[6].roleIds[:], []int{KNOWN_TEST_ROLE}),
		"expected both sign-ins noted",
	)
	peers := [1]RouterTestPeer{{peerID = 6, transport = &renamed}}
	dropped := routerChangeTestCollect(&h, peers[:])
	RouterChangeTestMessages_deinit(&dropped)
	routerChangeTestDropQueries(&h)
	// The stub's identity answer carries no permissions.
	knownTestExpectQuiet(
		&h,
		knownTestAccount(6, "frank", {KNOWN_TEST_ROLE}),
		"a new account announced twice",
	)
	knownTestExpectQuiet(&h, knownTestAccount(2, "robert"), "a sign-in rename announced twice")
}

// The pause doubles to its cap and stays there, and a round is split only after a few failures,
// into no more than DATABASE_CHANGES_READS_MAX requests however many rows wait.
@(test)
testDatabaseChangesRetryPauseIsCappedAndSplits :: proc(t: ^testing.T) {
	_ = t
	want := []time.Duration{1, 2, 4, 8, 16, 30, 30, 30}
	for seconds, failures in want {
		pause := databaseChangesRetryPause(failures)
		assert(
			pause == seconds * time.Second,
			fmt.tprintf("expected %d s after %d failures, got %v", seconds, failures, pause),
		)
	}
	assert(
		databaseChangesRetryPause(16) == DATABASE_LISTENER_RETRY_MAX,
		"expected the pause to stay at its cap",
	)
	cases := []struct {
		failures, count, size: int,
	} {
		{0, 1000, 1000},
		{DATABASE_CHANGES_SPLIT_AFTER - 1, 1000, 1000},
		{DATABASE_CHANGES_SPLIT_AFTER, 1, 1},
		{DATABASE_CHANGES_SPLIT_AFTER, DATABASE_CHANGES_READS_MAX, 1},
		{DATABASE_CHANGES_SPLIT_AFTER, DATABASE_CHANGES_READS_MAX + 1, 2},
		{16, 1000, 16},
		{0, 0, 1},
		{16, 0, 1},
	}
	for c in cases {
		size := databaseChangesReadSize(c.failures, c.count)
		assert(size == c.size, fmt.tprintf("expected %v, got %d", c, size))
	}
}

// The review of #273: when no first load worked and a change's read failed too, the load that
// works at last must not take the change as announced. A banned account stayed connected.
@(test)
testFirstLoadAnnouncesChangesThatStillWait :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	SPEAKERS :: 9
	GONE_ROLE :: 11
	fail :: proc(h: ^RouterTestHarness, query: DatabaseQuery) {
		IPC__database_query_request_deinit(query.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			databaseErrorResponse(strings.clone("out of shared memory")),
		)
	}

	MainRouterState_loadKnownAccounts(&h.pm, &h.state)
	fail(&h, routerPollDatabaseQuery(&h))
	routerChangeTestSignIn(&h, &transports)
	// Erin is banned, two roles are made and one of them deleted again, and no read of it works.
	ban, _ := knownTestNotify(&h, .Accounts, []int{5})
	fail(&h, ban)
	roles, _ := knownTestNotify(&h, .Roles, []int{SPEAKERS, GONE_ROLE})
	fail(&h, roles)
	due := h.state.databaseChangesRetry.dueAt
	MainRouterState_databaseChangesTick(&h.pm, &h.state, due)
	fail(&h, routerPollDatabaseQuery(&h))
	load := routerPollDatabaseQuery(&h)
	_, isLoad := load.request.(common.DatabaseKnownAccountsRequest)
	assert(isLoad, fmt.tprintf("expected the first load again, got %v", load.request))

	result: common.DatabaseKnownAccountsResult
	append(
		&result.accounts,
		knownTestState(1, "admin", {KNOWN_TEST_ADMIN_ROLE}, common.SERVER_PERMISSIONS_ALL),
		knownTestState(2, "bob"),
		knownTestState(5, "erin", isBanned = true),
		knownTestState(6, "frank", isBanned = true),
	)
	append(
		&result.roles,
		knownTestRole(KNOWN_TEST_ADMIN_ROLE, "admin", common.SERVER_PERMISSIONS_ALL, true),
		knownTestRole(SPEAKERS, "speakers", {}),
	)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		load.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
	assert(h.state.knownAccountsLoaded, "expected the snapshot filled")
	// The accounts with a session that nothing waits for are read once more: no notification may
	// have brought their change either.
	sessions := routerPollDatabaseQuery(&h)
	request, requestOK := sessions.request.(common.DatabaseAccountChangesRequest)
	assert(
		requestOK &&
		slice.equal(request.userIds[:], []int{1, 2}) &&
		slice.equal(request.bannedUserIds[:], []int{6}),
		fmt.tprintf("expected the connected accounts read again, got %v", sessions.request),
	)
	fail(&h, sessions)
	routerTestExpectNoNetworkMessage(&h, "the first load announced something by itself")

	MainRouterState_databaseChangesTick(&h.pm, &h.state, h.state.databaseChangesRetry.dueAt)
	again := routerPollDatabaseQuery(&h)
	changes := knownTestChange(knownTestAccount(5, "erin", isBanned = true), "spam")
	append(&changes.roles, knownTestRole(SPEAKERS, "speakers", {}))
	append(&changes.deletedRoleIds, GONE_ROLE)
	knownTestAnswer(&h, again, changes)
	assert(!MainRouterState_isUserOnline(&h.state, 5), "expected the banned account signed out")
	peers := knownTestPeers(&transports)
	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	assert(
		routerChangeTestCount(messages[:], 3, .ServerSessionEnded) == 1 &&
		routerChangeTestCount(messages[:], 2, .ServerUserUpdated) == 1 &&
		routerChangeTestCount(messages[:], 2, .ServerRoleUpdated) == 1 &&
		routerChangeTestCount(messages[:], 2, .ServerRoleDeleted) == 1,
		"expected the ban, the new role and the deleted one announced",
	)
	routerChangeTestDropQueries(&h)
	knownTestExpectQuiet(
		&h,
		knownTestAccount(5, "erin", isBanned = true),
		"a ban announced twice",
	)
}

// The same for restrictions (#116), whose first load after a sign-in applies what differs.
@(test)
testFirstRestrictedLoadAfterSignInsAppliesWhatDiffers :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	routerChangeTestSignIn(&h, &transports)
	MainRouterState_loadRestrictedUsers(&h.pm, &h.state)
	load := routerPollDatabaseQuery(&h)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		load.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseRestrictedUsersResult {
				userIds = slice.clone_to_dynamic([]int{5}),
			},
		},
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	request, requestOK := query.request.(common.DatabaseRestrictedChangesRequest)
	assert(
		requestOK && slice.equal(request.userIds[:], []int{5}),
		fmt.tprintf("expected erin's restriction read and announced, got %v", query.request),
	)
}

// A server that shuts down says nothing of a read it will never ask again.
@(test)
testShutdownDropsReadsOfDatabaseChanges :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	knownTestLoad(&h)
	query, _ := knownTestNotify(&h, .Accounts, []int{5})
	defer IPC__database_query_request_deinit(query.request)
	MainRouterState_loadRestrictedUsers(&h.pm, &h.state)
	assert(!mainLoopHandleMessage(&h.pm, &h.state, ProcessShutdown{}), "expected the loop to end")
	assert(
		len(h.state.pendingDatabaseRequests) == 0 &&
		!h.state.databaseChangesRetry.waiting &&
		h.pm.exitCode == 0,
		"expected the reads dropped without a retry, and a clean exit",
	)
}
