package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The router while the database worker has no connection, and once it is back (#276,
// router_database_connection.odin). The worker itself is in database_connection_test.odin.

// Hands the router DatabaseConnectionChanged as the main loop does.
@(private = "file")
connectionTestChanged :: proc(h: ^RouterTestHarness, connected: bool) {
	assert(
		mainLoopHandleMessage(&h.pm, &h.state, DatabaseConnectionChanged{connected = connected}),
		"expected the main loop to keep running",
	)
}

// Answers a request as the worker does without a connection.
@(private = "file")
connectionTestRefuse :: proc(h: ^RouterTestHarness, query: DatabaseQuery) {
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		databaseErrorResponse(strings.clone(DATABASE_UNAVAILABLE_MESSAGE)),
	)
}

// What the router asks for by itself waits for the connection; then it reads again everything it
// keeps, and every session gets fresh lists.
@(test)
testRouterReadsEverythingAgainOnceTheDatabaseIsBack :: proc(t: ^testing.T) {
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
	h.state.roomLogVersions[7] = 12

	// The worker says the connection is gone before it refuses the request that found out.
	MainRouterState_loadRestrictedUsers(&h.pm, &h.state)
	lost := routerPollDatabaseQuery(&h)
	connectionTestChanged(&h, false)
	connectionTestRefuse(&h, lost)
	assert(
		h.state.databaseDisconnected &&
		h.state.databaseChangesRetry.waiting &&
		h.state.databaseChangesRetry.failures == 0,
		"expected the read to wait for the connection without counting as failed",
	)
	later := time.tick_add(time.tick_now(), 3 * ATTACHMENT_SWEEP_INTERVAL)
	MainRouterState_databaseChangesTick(&h.pm, &h.state, later)
	MainRouterState_videoTick(&h.pm, &h.state, later)
	MainRouterState_attachmentsTick(&h.pm, &h.state, later)
	routerTestExpectNoDatabaseQuery(&h, "the router asked a database it knows is away")
	routerTestExpectNoNetworkMessage(&h, "sessions were told of a lost connection")

	connectionTestChanged(&h, true)
	assert(!h.state.databaseDisconnected, "expected the router to know of the connection")
	assert(len(h.state.roomLogVersions) == 0, "expected the member log versions forgotten")
	MainRouterState_databaseChangesTick(&h.pm, &h.state, time.tick_now())
	video, restricted, accounts, rooms, conversations, users: int
	for {
		msg, err := IPC_Client_poll(h.databaseFd)
		if err != nil {
			break
		}
		query := msg.(DatabaseQuery)
		#partial switch _ in query.request {
		case common.DatabaseVideoSettingsRequest:
			video += 1
		case common.DatabaseRestrictedUsersRequest:
			restricted += 1
		case common.DatabaseKnownAccountsRequest:
			accounts += 1
		case common.DatabaseRoomListRequest:
			rooms += 1
		case common.DatabaseDirectConversationListRequest:
			conversations += 1
		case common.DatabaseUserDirectoryRequest:
			users += 1
		case:
			assert(false, fmt.tprintf("expected nothing else asked for, got %v", query.request))
		}
		IPC__message_deinit(&msg)
	}
	assert(
		video == 1 && restricted == 1 && accounts == 1,
		fmt.tprintf("expected each load once, got %d %d %d", video, restricted, accounts),
	)
	assert(
		rooms == 3 && conversations == 3 && users == 3,
		fmt.tprintf("expected every session's lists, got %d %d %d", rooms, conversations, users),
	)

	// Settings that were saved while their answer was lost reach the sessions.
	wanted := h.state.video.settings
	wanted.camera.maxFps = wanted.camera.maxFps / 2
	MainRouterState_handleLoadVideoSettingsResult(
		&h.pm,
		&h.state,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseVideoSettingsResult {
				allowed = true,
				found = true,
				settings = wanted,
			},
		},
	)
	peers := [3]RouterTestPeer {
		{peerID = 1, transport = &transports[0]},
		{peerID = 2, transport = &transports[1]},
		{peerID = 3, transport = &transports[2]},
	}
	messages := routerChangeTestCollect(&h, peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	assert(
		h.state.video.settings == wanted &&
		len(messages) == 3 &&
		routerChangeTestCount(messages[:], 2, .ServerVideoSettings) == 1,
		fmt.tprintf("expected every session told the new video settings, got %v", messages),
	)
}

// A sign-in the database could not check is refused with a sentence clients retry on their own
// (client/connection.odin), not with the one they take for a taken name.
@(test)
testSignInWithoutADatabaseIsRefusedAsTemporary :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	routerTestSendIdentityRequest(
		&h,
		1,
		common.DatabaseUserIdentityRequest{nickname = strings.clone("alice")},
	)
	connectionTestRefuse(&h, routerPollDatabaseQuery(&h))
	send := routerPollNetworkSend(&h)
	defer delete(send.data)
	packet := routerDecodePacketBytes(send.data)
	defer delete(packet.payload)
	failure: common.ServerAuthFailurePayload
	assert(cbor.unmarshal(packet.payload, &failure) == nil, "expected the refusal's payload")
	defer delete(failure.message)
	assert(
		packet.messageType == .ServerAuthFailure &&
		failure.message == DATABASE_UNAVAILABLE_MESSAGE,
		fmt.tprintf("expected the database named, got %v %q", packet.messageType, failure.message),
	)
	assert(routerPollDisconnect(&h).peerId == 1, "expected the session ended")
}

// The worker found that the server must not go on: the main loop ends, and the process exits
// non-zero.
@(test)
testUnusableDatabaseEndsTheServer :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	assert(
		!mainLoopHandleMessage(
			&h.pm,
			&h.state,
			DatabaseConnectionFailed{error = strings.clone("another server took over")},
		),
		"expected the main loop to end",
	)
	assert(
		h.pm.shouldShutdown && h.pm.exitCode == MAIN_DATABASE_FAILURE_EXIT_CODE,
		"expected a shutdown with a failure's exit status",
	)
}

// The answer to a sweep may be lost after the rows went, so the sweep and the scan for files
// without rows run again once the connection is back, and only then.
@(test)
testAttachmentCleanupRunsAgainOnceTheDatabaseIsBack :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	attachments := &h.state.attachments
	now := time.tick_now()
	attachments.scanStarted = true
	attachments.nextTombstonePass = time.tick_add(now, time.Hour)
	MainRouterState_attachmentsTick(&h.pm, &h.state, now)
	sweep := routerPollDatabaseQuery(&h)
	routerTestExpectNoDatabaseQuery(&h, "expected only the sweep")

	// An outage that cost nothing repeats nothing.
	MainRouterState_attachmentsDatabaseBack(&h.state, now)
	assert(
		attachments.scanStarted && time.tick_diff(now, attachments.nextSweep) > 0,
		"expected no cleanup without a failed one",
	)

	connectionTestChanged(&h, false)
	connectionTestRefuse(&h, sweep)
	assert(!attachments.sweepInFlight, "expected the sweep over")
	connectionTestChanged(&h, true)
	routerChangeTestDropQueries(&h)
	assert(!attachments.scanStarted, "expected the scan to run again")
	MainRouterState_attachmentsTick(&h.pm, &h.state, time.tick_now())
	actions: bit_set[common.DatabaseAttachmentAction]
	for _ in 0 ..< 2 {
		query := routerPollDatabaseQuery(&h)
		request, requestOK := query.request.(common.DatabaseAttachmentRequest)
		assert(requestOK, fmt.tprintf("expected a cleanup pass, got %v", query.request))
		actions += {request.action}
		IPC__database_query_request_deinit(query.request)
	}
	assert(
		attachments.scanPending && actions == {.Sweep, .TombstoneFiles},
		fmt.tprintf("expected the scan and both passes, got %v", actions),
	)
}

// The room list corrects voice when the answer to a removal, or to a member log append, was
// lost: the removed account leaves the room's voice and hears of it no more.
@(test)
testRoomListCorrectsVoiceMembership :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [2]RouterVoiceTestClient{{peerID = 1, userID = 11}, {peerID = 2, userID = 12}}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	ROOM :: 7
	routerVoiceTestJoin(&h, &clients[0], ROOM, []int{11, 12})
	routerVoiceTestJoin(&h, &clients[1], ROOM, []int{11, 12})
	joined := routerVoiceTestDrain(&h, clients[:])
	RouterVoiceTestDrain_deinit(&joined)
	room := &h.state.voiceRooms[ROOM]
	room.logVersion = 3

	list := []common.RoomSummary {
		{id = ROOM, encrypted = true, logVersion = 5, myPermissions = common.ROOM_PERMISSIONS_ALL},
	}
	MainRouterState_voiceFollowRoomList(&h.pm, &h.state, 11, list)
	routerTestExpectNoNetworkMessage(&h, "a member's room list changed voice")
	assert(
		h.state.voiceRooms[ROOM].logVersion == 5 && h.state.roomLogVersions[ROOM] == 5,
		"expected voice keys to need the new epoch",
	)

	MainRouterState_voiceFollowRoomList(&h.pm, &h.state, 12, nil)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(2 not_in h.state.peerVoiceRoom, "expected the removed account out of voice")
	assert(
		len(h.state.voiceRooms[ROOM].participants) == 1 &&
		!MainRouterState_hasRecipientUserID(h.state.voiceRooms[ROOM].memberUserIDs[:], 12),
		"expected only the member left, and the removed account no longer counted",
	)
	told := false
	for entry in drain.packets {
		told ||= entry.peerID == 2 && entry.packet.messageType == .ServerVoiceLeft
	}
	assert(told, "expected the removed account told that it left voice")
}
