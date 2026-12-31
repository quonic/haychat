package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"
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

// Answers a request as the worker does without a connection, or with another error.
@(private = "file")
connectionTestRefuse :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	error := DATABASE_UNAVAILABLE_MESSAGE,
	passing := false,
) {
	IPC__database_query_request_deinit(query.request)
	response := databaseErrorResponse(strings.clone(error))
	response.passing = passing
	MainRouterState_handleDatabaseResult(&h.pm, &h.state, query.request_id, response)
}

// Asks for the peer's room list as the router does once the connection is back, and answers it.
@(private = "file")
connectionTestRoomList :: proc(h: ^RouterTestHarness, peerID: u32, rooms: []common.RoomSummary) {
	MainRouterState_enqueueChannelDatabaseRequest(
		&h.pm,
		&h.state,
		peerID,
		common.DatabaseRoomListRequest{userId = h.state.peerSessions[peerID].authenticatedUserID},
		PendingDBRequest{requestType = .ListRooms},
	)
	query := routerPollDatabaseQuery(h)
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		databaseSuccess(common.DatabaseRoomListResult{rooms = slice.clone_to_dynamic(rooms)}),
	)
}

// What the router asks for by itself waits for the connection; then it reads again everything it
// keeps, and every session gets fresh lists.
@(test)
testRouterReadsEverythingAgainOnceTheDatabaseIsBack :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	routerChangeTestSignIn(&h, &transports)
	h.state.roomLogHeads[7] = {version = 12}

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
	MainRouterState_messageReportsTick(&h.pm, &h.state, later)
	routerTestExpectNoDatabaseQuery(&h, "the router asked a database it knows is away")
	routerTestExpectNoNetworkMessage(&h, "sessions were told of a lost connection")

	connectionTestChanged(&h, true)
	assert(!h.state.databaseDisconnected, "expected the router to know of the connection")
	assert(len(h.state.roomLogHeads) == 0, "expected the member log versions forgotten")
	MainRouterState_databaseChangesTick(&h.pm, &h.state, time.tick_now())
	MainRouterState_messageReportsTick(&h.pm, &h.state, time.tick_now())
	video, restricted, accounts, rooms, conversations, users, reportCounts, reportSweeps: int
	devices: int
	for {
		msg, err := IPC_Client_poll(h.databaseEndpoint)
		if err != nil {
			break
		}
		query := msg.(DatabaseQuery)
		#partial switch request in query.request {
		case common.DatabaseListMessageReportsRequest:
			assert(request.countOnly, "expected nobody handed a list they did not ask for")
			reportCounts += 1
		case common.DatabaseSweepMessageReportsRequest:
			reportSweeps += 1
		case common.DatabaseVideoSettingsRequest:
			video += 1
		case common.DatabaseRestrictedUsersRequest:
			restricted += 1
		case common.DatabaseKnownAccountsRequest:
			accounts += 1
		case common.DatabaseRepairDevicesRequest:
			// A list or a removal whose answer was lost with the connection.
			assert(
				request.changedWithinSeconds >= 3600,
				fmt.tprintf("expected an hour before the outage too, got %v", request),
			)
			devices += 1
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
		video == 1 && restricted == 1 && accounts == 1 && devices == 1,
		fmt.tprintf(
			"expected each load once, got %d %d %d %d", video, restricted, accounts, devices,
		),
	)
	assert(
		rooms == 3 && conversations == 3 && users == 3,
		fmt.tprintf("expected every session's lists, got %d %d %d", rooms, conversations, users),
	)
	assert(
		reportCounts == 3 && reportSweeps == 1,
		fmt.tprintf("expected the report counts and one pass, got %d %d", reportCounts, reportSweeps),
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
// (client/connection.odin) while the database is away or PostgreSQL's error passes by itself
// (#328), and with one they do not retry when PostgreSQL would refuse the statement again.
@(test)
testSignInWithoutADatabaseIsRefusedAsTemporary :: proc(t: ^testing.T) {
	routerTestLock(t)
	cases := []struct {
		error, refusal: string,
		passing:        bool,
	} {
		{DATABASE_UNAVAILABLE_MESSAGE, DATABASE_UNAVAILABLE_MESSAGE, false},
		// The next sign-in finds the account this one may have made.
		{DATABASE_ANSWER_LOST_MESSAGE, DATABASE_UNAVAILABLE_MESSAGE, false},
		{"ERROR:  could not extend file: No space left", DATABASE_UNAVAILABLE_MESSAGE, true},
		{
			"ERROR:  permission denied for table users\n",
			common.ACCOUNT_CHECK_FAILED_MESSAGE,
			false,
		},
	}
	for c in cases {
		h := routerTestHarness_init()
		defer routerTestHarness_deinit(&h)
		signIn := routerTestSignIn(&h, 1, "alice")
		defer common.TransportState_deinit(&signIn.transport)
		connectionTestRefuse(&h, routerPollDatabaseQuery(&h), c.error, c.passing)
		// Sealed (protocol 46, #290), or the client would not believe the sentence.
		packet := routerTestOpenInnerPacket(&h, &signIn.transport)
		defer delete(packet.payload)
		failure: common.ServerAuthFailurePayload
		assert(cbor.unmarshal(packet.payload, &failure) == nil, "expected the refusal's payload")
		defer delete(failure.message)
		assert(
			packet.messageType == .ServerAuthFailure && failure.message == c.refusal,
			fmt.tprintf(
				"expected %q for %q, got %v %q",
				c.refusal,
				c.error,
				packet.messageType,
				failure.message,
			),
		)
		assert(routerPollDisconnect(&h).peerId == 1, "expected the session ended")
	}
}

// Clients retry a sign-in that met an error which passes by itself, so the log has one line a
// minute for all of them, and one for each of the others.
@(test)
testSignInErrorsThatPassDoNotFillTheLog :: proc(t: ^testing.T) {
	_ = t
	state: MainRouterState
	defer free_all(context.temp_allocator)
	refuse :: proc(state: ^MainRouterState, message: string, passing: bool, times := 1) -> string {
		log, file := databaseErrorTestLogStart()
		for _ in 0 ..< times {
			_ = MainRouterState_identityFailureMessage(
				state,
				1,
				common.DatabaseQueryResponse{message = message, passing = passing},
			)
		}
		return databaseErrorTestLogEnd(log, file)
	}
	LINE :: "[Main] Could not check the account of peer 1: " + DATABASE_STATEMENT_FAILED_MESSAGE
	cases := []struct {
		message, log: string,
		passing:      bool,
		times:        int,
	} {
		{DATABASE_UNAVAILABLE_MESSAGE, "", false, 1},
		{DATABASE_STATEMENT_FAILED_MESSAGE, LINE + "\n" + LINE, false, 2},
		{DATABASE_STATEMENT_FAILED_MESSAGE, LINE, true, 4},
		{DATABASE_STATEMENT_FAILED_MESSAGE, LINE, false, 1},
	}
	for c in cases {
		log := refuse(&state, c.message, c.passing, c.times)
		assert(log == c.log, fmt.tprintf("expected %q for %v, got %q", c.log, c, log))
	}
	state.passingSignInErrors.written = time.tick_add(time.tick_now(), -LOG_REPEATS_PAUSE)
	log := refuse(&state, DATABASE_STATEMENT_FAILED_MESSAGE, true)
	assert(log == LINE + " (3 more like it since the last such line)", log)
}

// The worker found that the server must not go on: the main loop ends, and the process exits
// non-zero.
@(test)
testUnusableDatabaseEndsTheServer :: proc(t: ^testing.T) {
	routerTestLock(t)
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
	routerTestLock(t)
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

// The room list corrects voice when the answer to a removal, an edit to text-only or a member log
// append was lost: the removed account, or everyone, leaves the room's voice, and hears of it
// before the list shows the room gone or text-only.
@(test)
testRoomListCorrectsVoice :: proc(t: ^testing.T) {
	routerTestLock(t)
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
	room.logHead = {version = 3}

	// The reason peerID was told that it left voice, and that it was told before its room list.
	leftBeforeList :: proc(drain: ^RouterVoiceTestDrain, peerID, listPeerID: u32) -> string {
		for entry in drain.packets {
			if entry.peerID == listPeerID && entry.packet.messageType == .ServerListRooms {
				break
			}
			if entry.peerID == peerID && entry.packet.messageType == .ServerVoiceLeft {
				_, reason, _ := routerVoiceTestReason(drain, peerID, .ServerVoiceLeft)
				return reason
			}
		}
		return ""
	}

	summary := common.RoomSummary {
		id            = ROOM,
		roomType      = .ChatAndVoice,
		encrypted     = true,
		logVersion    = 5,
		myPermissions = common.ROOM_PERMISSIONS_ALL,
	}
	connectionTestRoomList(&h, 1, {summary})
	member := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&member)
	for entry in member.packets {
		assert(entry.packet.messageType != .ServerVoiceLeft, "a member's room list ended voice")
	}
	assert(
		len(h.state.voiceRooms[ROOM].participants) == 2 &&
		h.state.voiceRooms[ROOM].logHead.version == 5 &&
		h.state.roomLogHeads[ROOM].version == 5,
		"expected both still in voice, and voice keys to need the new epoch",
	)

	connectionTestRoomList(&h, 2, nil)
	removed := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&removed)
	assert(2 not_in h.state.peerVoiceRoom, "expected the removed account out of voice")
	assert(
		len(h.state.voiceRooms[ROOM].participants) == 1 &&
		!MainRouterState_hasRecipientUserID(h.state.voiceRooms[ROOM].memberUserIDs[:], 12),
		"expected only the member left, and the removed account no longer counted",
	)
	reason := leftBeforeList(&removed, 2, 2)
	assert(
		reason == VOICE_LEFT_REMOVED_FROM_ROOM,
		fmt.tprintf("expected the removed account told before its list, got %q", reason),
	)

	// Voice of the room ends for everyone with the first list that has it as text-only.
	routerVoiceTestJoin(&h, &clients[1], ROOM, []int{11, 12})
	rejoined := routerVoiceTestDrain(&h, clients[:])
	RouterVoiceTestDrain_deinit(&rejoined)
	summary.roomType = .Chat
	connectionTestRoomList(&h, 2, {summary})
	ended := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&ended)
	assert(
		ROOM not_in h.state.voiceRooms && len(h.state.peerVoiceRoom) == 0,
		"expected no voice left in a text-only room",
	)
	for client in clients {
		reason = leftBeforeList(&ended, client.peerID, 2)
		assert(
			reason == VOICE_LEFT_TEXT_ONLY,
			fmt.tprintf("expected peer %d told why, got %q", client.peerID, reason),
		)
	}
	route, routeOK := routerVoiceTestLastRoute(&ended, ROOM)
	assert(routeOK && len(route.members) == 0, "expected the relay told to drop the room")
}
