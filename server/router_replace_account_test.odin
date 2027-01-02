package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// Router tests for a new account in the place of an old one (router_replace_account.odin,
// protocol 62, #467): who hears what of the question and of the change, and the refusals. What the
// statements do is database_replace_account_test.odin.

@(private = "file")
REPLACE_TEST_ADMIN :: 42
@(private = "file")
REPLACE_TEST_OLD :: 43
@(private = "file")
REPLACE_TEST_NEW :: 44
@(private = "file")
REPLACE_TEST_ROLE :: 7

// The admin (peer 1), the old account (2), the new one (3) and somebody else (4).
@(private = "file")
replaceRouterTestClients :: proc() -> [4]RouterVoiceTestClient {
	return [4]RouterVoiceTestClient {
		{peerID = 1, userID = REPLACE_TEST_ADMIN},
		{peerID = 2, userID = REPLACE_TEST_OLD},
		{peerID = 3, userID = REPLACE_TEST_NEW},
		{peerID = 4, userID = 45},
	}
}

@(private = "file")
replaceRouterTestAsk :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	confirmed: bool,
) -> DatabaseQuery {
	routerTestSendSealed(
		h,
		&client.transport,
		client.peerID,
		.ClientAdminReplaceAccount,
		common.ClientAdminReplaceAccountPayload {
			oldUserId = REPLACE_TEST_OLD,
			newUserId = REPLACE_TEST_NEW,
			confirmed = confirmed,
		},
	)
	query := routerPollDatabaseQuery(h)
	request, ok := query.request.(common.DatabaseReplaceAccountRequest)
	assert(
		ok &&
		request.actorUserId == client.userID &&
		request.oldUserId == REPLACE_TEST_OLD &&
		request.newUserId == REPLACE_TEST_NEW &&
		request.confirmed == confirmed &&
		request.serverIdentityPublicKey == h.state.serverIdentityPublicKey,
		fmt.tprintf("expected the request of account %d, got %v", client.userID, query),
	)
	return query
}

// The old account had role 7 and room 5; the new one joins room 6 too, as it is restricted no more.
@(private = "file")
replaceRouterTestResult :: proc(confirmed: bool) -> common.DatabaseReplaceAccountResult {
	result := common.DatabaseReplaceAccountResult {
		outcome = .Applied,
		answer = {
			oldUserId = REPLACE_TEST_OLD,
			newUserId = REPLACE_TEST_NEW,
			confirmed = confirmed,
			name = strings.clone("bob"),
			oldName = strings.clone("bob (old)"),
			roleIds = slice.clone_to_dynamic([]int{REPLACE_TEST_ROLE}),
			restrictedChanged = true,
			roomsAdded = 2,
		},
	}
	append(
		&result.answer.encryptedRooms,
		common.AdminReplacedAccountRoom {
			roomId = 9,
			name = strings.clone("vault"),
			managerIds = slice.clone_to_dynamic([]int{REPLACE_TEST_ADMIN}),
			youCanAdd = true,
		},
	)
	append(
		&result.changes.accounts,
		common.DatabaseAccountChange {
			account = {
				outcome = .Applied,
				changed = true,
				user = {
					id = REPLACE_TEST_OLD,
					nickname = strings.clone("bob (old)"),
					isBanned = true,
					roleIds = slice.clone_to_dynamic([]int{REPLACE_TEST_ROLE}),
				},
				previousNickname = strings.clone("bob"),
				permissions = {.KickMembers},
			},
			banReason = strings.clone(common.REPLACED_ACCOUNT_BAN_REASON),
		},
		common.DatabaseAccountChange {
			account = {
				outcome = .Applied,
				changed = true,
				user = {
					id = REPLACE_TEST_NEW,
					nickname = strings.clone("bob"),
					roleIds = slice.clone_to_dynamic([]int{REPLACE_TEST_ROLE}),
				},
				previousNickname = strings.clone("bob2"),
				permissions = {.KickMembers},
				addedRoomIDs = slice.clone_to_dynamic([]int{6}),
			},
		},
	)
	append(
		&result.changes.membershipChanges,
		common.DatabaseRoomMembershipChange {
			roomId = 5,
			userId = REPLACE_TEST_NEW,
			joined = true,
			memberUserIDs = slice.clone_to_dynamic([]int{REPLACE_TEST_OLD, REPLACE_TEST_NEW, 45}),
		},
	)
	return result
}

@(private = "file")
replaceRouterTestAnswer :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	result: common.DatabaseReplaceAccountResult,
) {
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
}

@(test)
testMainRouterReplaceAccountReachesEverybodyAtOnce :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := replaceRouterTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	routerChangeTestDropQueries(&h)
	MainRouterState_setUserRestricted(&h.state, REPLACE_TEST_NEW, true)

	// The question is answered, and nobody else hears of it.
	replaceRouterTestAnswer(
		&h,
		replaceRouterTestAsk(&h, &clients[0], false),
		replaceRouterTestResult(false),
	)
	{
		drain := routerVoiceTestDrain(&h, clients[:])
		defer RouterVoiceTestDrain_deinit(&drain)
		answer := routerAdminTestDecode(
			&drain,
			1,
			.ServerAdminReplacedAccount,
			common.ServerAdminReplacedAccountPayload,
		)
		defer common.ServerAdminReplacedAccountPayload_deinit(&answer)
		assert(
			!answer.confirmed &&
			answer.name == "bob" &&
			answer.roomsAdded == 2 &&
			len(answer.encryptedRooms) == 1 &&
			answer.encryptedRooms[0].name == "vault" &&
			answer.encryptedRooms[0].youCanAdd,
			fmt.tprintf("expected what would happen, got %v", answer),
		)
		assert(
			len(drain.packets) == 1 && len(drain.disconnects) == 0,
			fmt.tprintf("expected the question to change nothing, got %v", drain),
		)
		routerTestExpectNoDatabaseQuery(&h, "expected no list read again for a question")
		assert(
			MainRouterState_isUserOnline(&h.state, REPLACE_TEST_OLD) &&
			MainRouterState_userIsRestricted(&h.state, REPLACE_TEST_NEW),
			"expected both accounts as they were",
		)
	}

	replaceRouterTestAnswer(
		&h,
		replaceRouterTestAsk(&h, &clients[0], true),
		replaceRouterTestResult(true),
	)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	for peerID in ([]u32{1, 2, 3, 4}) {
		count := routerAdminTestCount(&drain, peerID, .ServerAdminReplacedAccount)
		assert(count == (peerID == 1 ? 1 : 0), "expected the answer only for who asked")
	}
	// The old account is out, and was told why.
	ended := routerAdminTestDecode(
		&drain,
		2,
		.ServerSessionEnded,
		common.ServerSessionEndedPayload,
	)
	defer common.ServerSessionEndedPayload_deinit(&ended)
	oldSession, _ := MainRouterState_getPeerSession(&h.state, 2)
	assert(
		ended.kind == .Banned &&
		ended.reason == common.REPLACED_ACCOUNT_BAN_REASON &&
		!oldSession.isAuthenticated &&
		routerVoiceTestSamePeers(drain.disconnects[:], {2}),
		fmt.tprintf("expected the old account's session ended, got %v", ended),
	)
	// The new one has its name, its permissions and its rooms while it stays online.
	updated := routerAdminTestDecode(
		&drain,
		3,
		.ServerAccountUpdated,
		common.ServerAccountUpdatedPayload,
	)
	defer delete(updated.nickname)
	newSession, _ := MainRouterState_getPeerSession(&h.state, 3)
	assert(
		updated.nickname == "bob" &&
		updated.permissions == {.KickMembers} &&
		newSession.isAuthenticated &&
		newSession.clientNickname == "bob" &&
		newSession.permissions == {.KickMembers} &&
		!MainRouterState_userIsRestricted(&h.state, REPLACE_TEST_NEW),
		fmt.tprintf("expected the new account changed while online, got %v", newSession),
	)
	joined := routerAdminTestCount(&drain, 3, .ServerRoomMembershipChanged)
	assert(joined == 2, fmt.tprintf("expected both rooms joined, got %d", joined))
	// Everybody's lists: the old account under its new name and banned, before the new one takes
	// the name.
	names := make([dynamic]string, context.temp_allocator)
	for entry in drain.packets {
		if entry.peerID == 4 && entry.packet.messageType == .ServerUserUpdated {
			one := RouterVoiceTestDrain{}
			append(&one.packets, entry)
			defer delete(one.packets)
			update := routerAdminTestDecode(
				&one,
				4,
				.ServerUserUpdated,
				common.ServerUserUpdatedPayload,
			)
			defer common.ServerUserUpdatedPayload_deinit(&update)
			append(&names, fmt.tprintf("%s %v", update.user.nickname, update.user.isBanned))
		}
	}
	assert(
		len(names) >= 2 && names[0] == "bob (old) true" && names[1] == "bob false",
		fmt.tprintf("expected both accounts in order, got %v", names),
	)
	queries := routerChangeTestDropQueries(&h)
	assert(
		queries.listUsers > 0 && queries.total > queries.listUsers,
		fmt.tprintf("expected the lists read again, got %v", queries),
	)
}

// The one who asked left: the change still reaches the others.
@(test)
testMainRouterReplaceAccountOutlivesWhoAsked :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := replaceRouterTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	routerChangeTestDropQueries(&h)
	question := replaceRouterTestAsk(&h, &clients[0], false)
	query := replaceRouterTestAsk(&h, &clients[0], true)
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	left := routerVoiceTestDrain(&h, clients[:])
	RouterVoiceTestDrain_deinit(&left)

	replaceRouterTestAnswer(&h, question, replaceRouterTestResult(false))
	routerTestExpectNoNetworkMessage(&h, "expected a question of a session that left dropped")
	replaceRouterTestAnswer(&h, query, replaceRouterTestResult(true))
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(
		routerAdminTestCount(&drain, 2, .ServerSessionEnded) == 1 &&
		routerAdminTestCount(&drain, 3, .ServerAccountUpdated) > 0 &&
		routerAdminTestCount(&drain, 1, .ServerAdminReplacedAccount) == 0,
		fmt.tprintf("expected the change announced, got %v", drain.packets),
	)
	routerChangeTestDropQueries(&h)
}

@(test)
testMainRouterReplaceAccountRefusals :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := replaceRouterTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	peers := [?]RouterTestPeer{{1, &clients[0].transport}}

	rows := [?]struct {
		outcome: common.DatabaseAdminOutcome,
		message: string,
	} {
		{.NotAdmin, "Admin permission required"},
		{.UnknownUser, "Unknown user"},
		{.SameAccount, "This is one account. Choose the new account of the same person."},
		{
			.SelfTarget,
			"This is the account you are using right now. Sign in with your new account and " +
			"do it there, or ask another admin.",
		},
		{.BannedTarget, "The new account is banned. Unban it first."},
		{.NicknameTaken, "That name is already in use on this server"},
		{.AlreadyReplaced, REPLACED_ALREADY_MESSAGE},
	}
	for row in rows {
		for confirmed in ([]bool{false, true}) {
			replaceRouterTestAnswer(
				&h,
				replaceRouterTestAsk(&h, &clients[0], confirmed),
				{outcome = row.outcome},
			)
			routerTestExpectProtocolError(&h, peers[:], row.message)
			routerTestExpectNoNetworkMessage(&h, "expected only the refusal")
		}
	}
	replaceRouterTestAnswer(
		&h,
		replaceRouterTestAsk(&h, &clients[0], true),
		{outcome = .AlreadyReplaced, answer = {name = strings.clone("bob")}},
	)
	routerTestExpectProtocolError(
		&h,
		peers[:],
		"This account has a new one already: bob. Choose that one's row instead.",
	)

	for payload in ([?]common.ClientAdminReplaceAccountPayload {
			{oldUserId = 0, newUserId = 44},
			{oldUserId = 43, newUserId = -1},
		}) {
		routerTestSendSealed(
			&h,
			&clients[0].transport,
			1,
			.ClientAdminReplaceAccount,
			payload,
		)
		routerTestExpectNoDatabaseQuery(&h, "expected a request without an account refused")
		routerTestExpectProtocolError(&h, peers[:], ADMIN_INVALID_REQUEST_MESSAGE)
	}

	// Questions and changes count together with kicks and bans.
	session := &h.state.peerSessions[1]
	session.adminRemovals = common.ADMIN_REMOVALS_PER_MINUTE
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientAdminReplaceAccount,
		common.ClientAdminReplaceAccountPayload{oldUserId = 43, newUserId = 44},
	)
	routerTestExpectProtocolError(&h, peers[:], common.ADMIN_REMOVALS_LIMIT_MESSAGE)
	routerTestExpectNoDatabaseQuery(&h, "expected the question over the limit refused")
}

@(test)
testMainRouterNewAccountsAnswerWhoAsked :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := replaceRouterTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	peers := [?]RouterTestPeer{{1, &clients[0].transport}}

	for permitted in ([]bool{true, false}) {
		routerTestSendSealed(
			&h,
			&clients[0].transport,
			1,
			.ClientAdminListNewAccounts,
			common.ClientAdminListNewAccountsPayload{},
		)
		query := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(query.request)
		request, ok := query.request.(common.DatabaseModerationRequest)
		assert(
			ok && request.action == .NewAccounts && request.actorUserId == REPLACE_TEST_ADMIN,
			fmt.tprintf("expected the newest accounts read, got %v", query),
		)
		result := common.DatabaseModerationResult{permitted = permitted}
		if permitted {
			append(
				&result.newAccounts,
				common.AdminNewAccount {
					userId = REPLACE_TEST_NEW,
					createdAt = strings.clone("2027-01-02 10:00:00+00"),
				},
			)
		}
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse{success = true, result = result},
		)
		if !permitted {
			routerTestExpectProtocolError(&h, peers[:], "Admin permission required")
			continue
		}
		drain := routerVoiceTestDrain(&h, clients[:])
		defer RouterVoiceTestDrain_deinit(&drain)
		list := routerAdminTestDecode(
			&drain,
			1,
			.ServerAdminNewAccounts,
			common.ServerAdminNewAccountsPayload,
		)
		defer common.AdminNewAccounts_deinit(&list.accounts)
		assert(
			len(drain.packets) == 1 &&
			len(list.accounts) == 1 &&
			list.accounts[0].userId == REPLACE_TEST_NEW &&
			list.accounts[0].createdAt == "2027-01-02 10:00:00+00",
			fmt.tprintf("expected one account, got %v", list),
		)
	}
}
