package server

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// Router tests for the moderation log and the bans (router_moderation.odin, protocol 47, #113):
// shapes, the statements queued, and that only who asked gets an answer. What the statements
// give to whom is database_moderation_test.odin.

@(private = "file")
moderationRouterTestSend :: proc(
	h: ^RouterTestHarness,
	client: ^RouterVoiceTestClient,
	messageType: common.MessageType,
	payload: any,
) -> (
	DatabaseQuery,
	common.DatabaseModerationRequest,
) {
	routerTestSendSealed(h, &client.transport, client.peerID, messageType, payload)
	query := routerPollDatabaseQuery(h)
	request, ok := query.request.(common.DatabaseModerationRequest)
	assert(ok, fmt.tprintf("expected %v to queue one read, got %v", messageType, query))
	return query, request
}

@(private = "file")
moderationRouterTestAnswer :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	result: common.DatabaseModerationResult,
) {
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
}

@(test)
testMainRouterModerationLogAnswersWhoAsked :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := routerAdminTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	peers := [?]RouterTestPeer{{1, &clients[0].transport}}

	query, request := moderationRouterTestSend(
		&h,
		&clients[0],
		.ClientAdminListModerationLog,
		common.ClientAdminListModerationLogPayload {
			beforeId = 90,
			filter = {targetUserId = 43, actorUserId = 7},
		},
	)
	defer IPC__database_query_request_deinit(query.request)
	assert(
		request.action == .Log &&
		request.actorUserId == ROUTER_ADMIN_TEST_ADMIN &&
		request.beforeId == 90 &&
		request.filter == common.ModerationLogFilter{targetUserId = 43, actorUserId = 7} &&
		request.limit == common.MODERATION_LOG_PAGE_MAX,
		fmt.tprintf("expected the page before 90 for alice, got %v", request),
	)
	result := common.DatabaseModerationResult {
		permitted = true,
		hasMore   = true,
	}
	append(
		&result.entries,
		common.ModerationLogEntry {
			id = 89,
			action = .Ban,
			createdAt = strings.clone("2026-12-24 10:00:00+00"),
			actorUserId = 7,
			actorName = strings.clone("mia"),
			targetUserId = 43,
			targetName = strings.clone("bob"),
			reason = strings.clone("spam"),
			roomsFailed = strings.clone("vault"),
		},
	)
	moderationRouterTestAnswer(&h, query, result)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	page := routerAdminTestDecode(
		&drain,
		1,
		.ServerAdminModerationLog,
		common.ServerAdminModerationLogPayload,
	)
	defer common.ServerAdminModerationLogPayload_deinit(&page)
	assert(
		page.beforeId == 90 &&
		page.filter == common.ModerationLogFilter{targetUserId = 43, actorUserId = 7} &&
		page.hasMore &&
		len(page.entries) == 1 &&
		page.entries[0].id == 89 &&
		page.entries[0].actorName == "mia" &&
		page.entries[0].reason == "spam" &&
		page.entries[0].roomsFailed == "vault" &&
		len(drain.packets) == 1,
		fmt.tprintf("expected the page for alice alone, got %v", page),
	)

	refused, _ := moderationRouterTestSend(
		&h,
		&clients[0],
		.ClientAdminListModerationLog,
		common.ClientAdminListModerationLogPayload{},
	)
	defer IPC__database_query_request_deinit(refused.request)
	moderationRouterTestAnswer(&h, refused, {})
	routerTestExpectProtocolError(&h, peers[:], "Admin permission required")

	for payload in ([?]common.ClientAdminListModerationLogPayload {
			{beforeId = -1},
			{filter = {targetUserId = -1}},
			{filter = {actorUserId = -1}},
		}) {
		routerTestSendSealed(
			&h,
			&clients[0].transport,
			1,
			.ClientAdminListModerationLog,
			payload,
		)
		routerTestExpectNoDatabaseQuery(&h, "expected a negative cursor or account refused")
		routerTestExpectProtocolError(&h, peers[:], ADMIN_INVALID_REQUEST_MESSAGE)
	}
}

@(test)
testMainRouterBansListAnswersWhoAsked :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := routerAdminTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	peers := [?]RouterTestPeer{{2, &clients[1].transport}}

	query, request := moderationRouterTestSend(
		&h,
		&clients[1],
		.ClientAdminListBans,
		common.ClientAdminListBansPayload{beforeId = 60},
	)
	defer IPC__database_query_request_deinit(query.request)
	assert(
		request.action == .Bans &&
		request.actorUserId == ROUTER_ADMIN_TEST_TARGET &&
		request.beforeId == 60 &&
		request.limit == common.ADMIN_BANS_PAGE_MAX,
		fmt.tprintf("expected the bans below account 60 for bob, got %v", request),
	)
	result := common.DatabaseModerationResult {
		permitted = true,
		hasMore   = true,
	}
	append(
		&result.bans,
		common.AdminBan {
			userId = 50,
			reason = strings.clone("spam"),
			bannedAt = strings.clone("2026-12-24 10:00:00+00"),
			bannedByUserId = 43,
			bannedByName = strings.clone("bob"),
		},
	)
	moderationRouterTestAnswer(&h, query, result)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	list := routerAdminTestDecode(&drain, 2, .ServerAdminBans, common.ServerAdminBansPayload)
	defer common.ServerAdminBansPayload_deinit(&list)
	assert(
		len(list.bans) == 1 &&
		list.beforeId == 60 &&
		list.hasMore &&
		list.bans[0].userId == 50 &&
		list.bans[0].bannedByName == "bob" &&
		len(drain.packets) == 1,
		fmt.tprintf("expected the bans for the session that asked, got %v", list),
	)

	refused, _ := moderationRouterTestSend(
		&h,
		&clients[1],
		.ClientAdminListBans,
		common.ClientAdminListBansPayload{},
	)
	defer IPC__database_query_request_deinit(refused.request)
	moderationRouterTestAnswer(&h, refused, {})
	routerTestExpectProtocolError(&h, peers[:], BANS_NOT_PERMITTED_MESSAGE)

	routerTestSendSealed(
		&h,
		&clients[1].transport,
		2,
		.ClientAdminListBans,
		common.ClientAdminListBansPayload{beforeId = -1},
	)
	routerTestExpectNoDatabaseQuery(&h, "expected a negative cursor refused")
	routerTestExpectProtocolError(&h, peers[:], ADMIN_INVALID_REQUEST_MESSAGE)
}
