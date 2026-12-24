package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:sync"
import "core:testing"
import "core:time"

// Router tests for message reports (protocol 48, router_message_reports.odin): what reaches the
// database, and who is told once the statement decided. Who handles a report is the statement's
// (database_message_reports_test.odin); here the handlers come from its result.

// alice (42) on peer 1 is the reported account, bob (43) on peer 2 reports, carol (44) handles
// on peers 3 and 4.
@(private = "file")
ReportRouterTest :: struct {
	h:                               RouterTestHarness,
	alice, bob, carol, carolsSecond: common.TransportState,
	peers:                           [4]RouterTestPeer,
}

@(private = "file")
reportRouterBegin :: proc(test: ^ReportRouterTest) {
	test.h = routerTestHarness_init()
	for peerID in ([]u32{2, 3, 4}) {
		test.h.state.connectedPeers[peerID] = true
	}
	transports := [4]^common.TransportState{&test.alice, &test.bob, &test.carol, &test.carolsSecond}
	for userID, index in ([4]int{42, 43, 44, 44}) {
		transports[index]^ = routerCompleteHandshake(&test.h, u32(index + 1), userID)
		test.peers[index] = {u32(index + 1), transports[index]}
		reportRouterSkip(test)
	}
}

@(private = "file")
reportRouterSkip :: proc(test: ^ReportRouterTest) {
	messages := reportRouterDrain(test)
	reportRouterFree(&messages)
}

@(private = "file")
ReportRouterMessage :: struct {
	peerID: u32,
	packet: common.Packet, // payload owned
}

@(private = "file")
reportRouterFree :: proc(messages: ^[dynamic]ReportRouterMessage) {
	for message in messages {
		delete(message.packet.payload)
	}
	delete(messages^)
}

// Everything the router sent since, presence included.
@(private = "file")
reportRouterDrain :: proc(test: ^ReportRouterTest) -> [dynamic]ReportRouterMessage {
	messages := make([dynamic]ReportRouterMessage)
	for {
		msg, err := IPC_Client_poll(test.h.networkFd)
		if err != nil {
			break
		}
		send, isSend := msg.(NetworkSendData)
		if !isSend {
			IPC__message_deinit(&msg)
			continue
		}
		outer := routerDecodePacketBytes(send.data)
		delete(send.data)
		for peer in test.peers {
			if peer.peerID == send.peerId && peer.transport != nil {
				packet, ok := common.openPacketForSession(peer.transport, outer)
				assert(ok, fmt.tprintf("expected peer %d to open its message", send.peerId))
				append(&messages, ReportRouterMessage{send.peerId, packet})
			}
		}
		delete(outer.payload)
	}
	return messages
}

@(private = "file")
reportRouterDecode :: proc(message: ReportRouterMessage, type: common.MessageType, out: ^$T) {
	assert(
		message.packet.messageType == type,
		fmt.tprintf(
			"expected %v for peer %d, got %v",
			type,
			message.peerID,
			message.packet.messageType,
		),
	)
	assert(
		cbor.unmarshal(message.packet.payload, out, temp_allocator = context.allocator) == nil,
		fmt.tprintf("expected %v to decode", type),
	)
}

@(private = "file")
reportRouterReport :: proc() -> common.ClientReportMessagePayload {
	@(static, rodata)
	sealed := [3]u8{1, 2, 3}
	return common.ClientReportMessagePayload {
		kind                    = .Room,
		conversationId          = 1,
		messageId               = 700,
		originalClientMessageId = {0 = 0x11, 15 = 0x22},
		clientMessageId         = {0 = 0x33, 15 = 0x44},
		messageKey              = {0 = 0x55},
		reason                  = "\u202ethr\u200beats", // Kept as "threats" (#304)
		sealed                  = sealed[:],
	}
}

@(private = "file")
reportRouterAnswer :: proc(
	test: ^ReportRouterTest,
	query: DatabaseQuery,
	result: common.DatabaseQueryResult,
) {
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&test.h.pm,
		&test.h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = true, result = result},
	)
}

@(private = "file")
reportRouterHandlers :: proc() -> [dynamic]int {
	handlers := make([dynamic]int, 0, 2)
	append(&handlers, 44, 45)
	return handlers
}

// A report is answered to its reporter and told to every session of its handlers. The reported
// account hears nothing at all, and the reporter nothing of what becomes of it.
@(test)
testRouterMessageReportTellsOnlyItsHandlers :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	test: ReportRouterTest
	reportRouterBegin(&test)
	defer routerTestHarness_deinit(&test.h)

	report := reportRouterReport()
	routerTestSendSealed(&test.h, &test.bob, 2, .ClientReportMessage, report)
	query := routerPollDatabaseQuery(&test.h)
	request, ok := query.request.(common.DatabaseReportMessageRequest)
	assert(
		ok &&
		request.reporterId == 43 &&
		request.kind == .Room &&
		request.conversationId == 1 &&
		request.messageId == 700 &&
		request.originalClientMessageId == report.originalClientMessageId &&
		request.clientMessageId == report.clientMessageId &&
		request.messageKey == report.messageKey &&
		request.reason == "threats" &&
		string(request.sealed) == string(report.sealed) &&
		request.serverIdentityPublicKey == test.h.state.serverIdentityPublicKey,
		fmt.tprintf("expected bob's report, got %v", query.request),
	)
	reportRouterAnswer(
		&test,
		query,
		common.DatabaseReportMessageResult {
			status = .Filed,
			reportId = 9,
			handlerUserIds = reportRouterHandlers(),
		},
	)
	messages := reportRouterDrain(&test)
	assert(len(messages) == 3, fmt.tprintf("expected three messages, got %d", len(messages)))
	for message in messages {
		if message.peerID == 2 {
			answer: common.ServerMessageReportResultPayload
			reportRouterDecode(message, .ServerMessageReportResult, &answer)
			assert(
				answer.status == .Filed &&
				!answer.noHandler &&
				answer.kind == .Room &&
				answer.conversationId == 1 &&
				answer.messageId == 700 &&
				answer.clientMessageId == report.clientMessageId,
				fmt.tprintf("expected the report's answer, got %v", answer),
			)
			continue
		}
		assert(
			message.peerID == 3 || message.peerID == 4,
			fmt.tprintf("expected peer %d to hear nothing", message.peerID),
		)
		notice: common.ServerMessageReportChangedPayload
		reportRouterDecode(message, .ServerMessageReportChanged, &notice)
		defer common.ServerMessageReportChangedPayload_deinit(&notice)
		assert(
			notice.reportId == 9 && !notice.closed,
			fmt.tprintf("expected a new report, got %v", notice),
		)
	}
	reportRouterFree(&messages)

	// Closed by carol: carol's sessions hear it, with who, when and the note.
	routerTestSendSealed(
		&test.h,
		&test.carol,
		3,
		.ClientCloseMessageReport,
		common.ClientCloseMessageReportPayload{reportId = 9, note = "warned\u2066 "},
	)
	query = routerPollDatabaseQuery(&test.h)
	closing, closingOK := query.request.(common.DatabaseCloseMessageReportRequest)
	assert(
		closingOK &&
		closing.actorUserId == 44 &&
		closing.reportId == 9 &&
		closing.note == "warned",
		fmt.tprintf("expected carol's close, got %v", query.request),
	)
	reportRouterAnswer(
		&test,
		query,
		common.DatabaseCloseMessageReportResult {
			outcome = .Applied,
			closedAt = fmt.aprintf("2026-12-24 12:00:00+00"),
			note = fmt.aprintf("warned"),
			handlerUserIds = reportRouterHandlers(),
		},
	)
	messages = reportRouterDrain(&test)
	assert(len(messages) == 2, fmt.tprintf("expected two notices, got %d", len(messages)))
	assert(messages[0].peerID != messages[1].peerID, "expected each session told once")
	for message in messages {
		assert(message.peerID >= 3, "expected only carol's sessions told")
		notice: common.ServerMessageReportChangedPayload
		reportRouterDecode(message, .ServerMessageReportChanged, &notice)
		defer common.ServerMessageReportChangedPayload_deinit(&notice)
		assert(
			notice.reportId == 9 &&
			notice.closed &&
			notice.closedById == 44 &&
			notice.closedAt == "2026-12-24 12:00:00+00" &&
			notice.note == "warned",
			fmt.tprintf("expected the closed report, got %v", notice),
		)
	}
	reportRouterFree(&messages)
}

// Refusals and lists go to the asking session alone, and a report nobody can read says so.
@(test)
testRouterMessageReportAnswersTheAsker :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	test: ReportRouterTest
	reportRouterBegin(&test)
	defer routerTestHarness_deinit(&test.h)

	expectResult :: proc(
		test: ^ReportRouterTest,
		status: common.MessageReportStatus,
		noHandler := false,
	) {
		messages := reportRouterDrain(test)
		defer reportRouterFree(&messages)
		assert(
			len(messages) == 1 && messages[0].peerID == 2,
			fmt.tprintf("expected one answer to bob, got %v", messages),
		)
		answer: common.ServerMessageReportResultPayload
		reportRouterDecode(messages[0], .ServerMessageReportResult, &answer)
		assert(
			answer.status == status && answer.noHandler == noHandler && answer.messageId == 700,
			fmt.tprintf("expected %v, got %v", status, answer),
		)
	}
	for status in common.MessageReportStatus {
		if status == .Unknown || status == .Filed {
			continue
		}
		routerTestSendSealed(&test.h, &test.bob, 2, .ClientReportMessage, reportRouterReport())
		reportRouterAnswer(
			&test,
			routerPollDatabaseQuery(&test.h),
			common.DatabaseReportMessageResult{status = status},
		)
		expectResult(&test, status)
	}
	routerTestSendSealed(&test.h, &test.bob, 2, .ClientReportMessage, reportRouterReport())
	reportRouterAnswer(
		&test,
		routerPollDatabaseQuery(&test.h),
		common.DatabaseReportMessageResult{status = .Filed, reportId = 10},
	)
	expectResult(&test, .Filed, noHandler = true)

	// Malformed ones stay in the router.
	malformed: [4]common.ClientReportMessagePayload
	for &report in malformed {
		report = reportRouterReport()
	}
	malformed[0].reason = "line\nbreak"
	malformed[1].originalClientMessageId = {}
	malformed[2].conversationId = 0
	malformed[3].kind = common.MessageEditsKind(9)
	for report in malformed {
		routerTestSendSealed(&test.h, &test.bob, 2, .ClientReportMessage, report)
		routerTestExpectNoDatabaseQuery(&test.h, "expected a malformed report refused here")
		expectResult(&test, .Invalid)
	}

	// Closing: the refusals name what is wrong.
	for refusal in ([2]struct {
			outcome: common.MessageReportCloseOutcome,
			message: string,
		} {
			{.NotFound, common.MESSAGE_REPORT_NOT_FOUND_MESSAGE},
			{.AlreadyClosed, common.MESSAGE_REPORT_CLOSED_MESSAGE},
		}) {
		routerTestSendSealed(
			&test.h,
			&test.bob,
			2,
			.ClientCloseMessageReport,
			common.ClientCloseMessageReportPayload{reportId = 9},
		)
		reportRouterAnswer(
			&test,
			routerPollDatabaseQuery(&test.h),
			common.DatabaseCloseMessageReportResult{outcome = refusal.outcome},
		)
		routerTestExpectProtocolError(&test.h, test.peers[:], refusal.message)
		routerTestExpectNoNetworkMessage(&test.h, "expected the refusal alone")
	}
	routerTestSendSealed(
		&test.h,
		&test.bob,
		2,
		.ClientCloseMessageReport,
		common.ClientCloseMessageReportPayload{reportId = 9, note = "a\x07b"},
	)
	routerTestExpectProtocolError(
		&test.h,
		test.peers[:],
		common.MESSAGE_REPORT_NOTE_INVALID_MESSAGE,
	)
	routerTestExpectNoDatabaseQuery(&test.h, "expected a bad note refused here")

	// A list: the question is echoed with the answer.
	routerTestSendSealed(
		&test.h,
		&test.carol,
		3,
		.ClientListMessageReports,
		common.ClientListMessageReportsPayload{closed = true, beforeId = 30},
	)
	query := routerPollDatabaseQuery(&test.h)
	listing, listingOK := query.request.(common.DatabaseListMessageReportsRequest)
	assert(
		listingOK &&
		listing.actorUserId == 44 &&
		listing.closed &&
		listing.beforeId == 30 &&
		!listing.countOnly,
		fmt.tprintf("expected carol's list, got %v", query.request),
	)
	entries := make([dynamic]common.MessageReportEntry, 0, 1)
	append(
		&entries,
		common.MessageReportEntry {
			id = 29,
			kind = .Room,
			roomId = 1,
			senderId = 42,
			messageKey = {0 = 0x55},
			reason = fmt.aprintf("threats"),
		},
	)
	reportRouterAnswer(
		&test,
		query,
		common.DatabaseListMessageReportsResult{entries = entries, hasMore = true, openCount = 7},
	)
	messages := reportRouterDrain(&test)
	defer reportRouterFree(&messages)
	assert(
		len(messages) == 1 && messages[0].peerID == 3,
		"expected the list for the asking session alone",
	)
	page: common.ServerMessageReportsPayload
	reportRouterDecode(messages[0], .ServerMessageReports, &page)
	defer common.ServerMessageReportsPayload_deinit(&page)
	assert(
		page.closed &&
		page.beforeId == 30 &&
		page.hasMore &&
		page.openCount == 7 &&
		len(page.entries) == 1 &&
		page.entries[0].id == 29 &&
		page.entries[0].messageKey == {0 = 0x55} &&
		page.entries[0].reason == "threats",
		fmt.tprintf("expected the page, got %v", page),
	)
}

// The reporter's connection ends before the statement answers: the handlers still hear of the
// report, and the peer number's next session gets nothing meant for the last one.
@(test)
testRouterMessageReportOutlivesItsReportersSession :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	test: ReportRouterTest
	reportRouterBegin(&test)
	defer routerTestHarness_deinit(&test.h)

	routerTestSendSealed(&test.h, &test.bob, 2, .ClientReportMessage, reportRouterReport())
	query := routerPollDatabaseQuery(&test.h)
	MainRouterState_removePendingRequestsForPeer(&test.h.state, 2)
	session := &test.h.state.peerSessions[2]
	session.sessionID[0] ~= 1
	reportRouterAnswer(
		&test,
		query,
		common.DatabaseReportMessageResult {
			status = .Filed,
			reportId = 9,
			handlerUserIds = reportRouterHandlers(),
		},
	)
	messages := reportRouterDrain(&test)
	defer reportRouterFree(&messages)
	assert(len(messages) == 2, fmt.tprintf("expected carol's two notices, got %d", len(messages)))
	for message in messages {
		assert(
			message.peerID >= 3 && message.packet.messageType == .ServerMessageReportChanged,
			fmt.tprintf("expected only carol told, got %v", message),
		)
	}
}

// The retention pass runs at startup and then every hour.
@(test)
testRouterMessageReportsTickRunsHourly :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	expectSweep :: proc(h: ^RouterTestHarness) {
		query := routerPollDatabaseQuery(h)
		_, ok := query.request.(common.DatabaseSweepMessageReportsRequest)
		assert(ok, fmt.tprintf("expected the retention pass, got %v", query.request))
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabaseSweepMessageReportsResult{},
			},
		)
	}
	start := time.tick_now()
	MainRouterState_messageReportsTick(&h.pm, &h.state, start)
	expectSweep(&h)
	MainRouterState_messageReportsTick(&h.pm, &h.state, time.tick_add(start, 59 * time.Minute))
	routerTestExpectNoDatabaseQuery(&h, "expected no second pass within the hour")
	MainRouterState_messageReportsTick(&h.pm, &h.state, time.tick_add(start, time.Hour))
	expectSweep(&h)
}

// Every request about reports costs its session a token, also one that is refused or answers
// nothing. Without one the server neither decodes it nor asks the database; other sessions, the
// account's own included, go on, and so do the counts the server sends by itself.
@(test)
testRouterMessageReportRequestsAreLimited :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	test: ReportRouterTest
	reportRouterBegin(&test)
	defer routerTestHarness_deinit(&test.h)
	h := &test.h

	invalid := reportRouterReport()
	invalid.messageId = 0
	send :: proc(test: ^ReportRouterTest, kind: int, report: common.ClientReportMessagePayload) {
		switch kind {
		case 0:
			routerTestSendSealed(&test.h, &test.bob, 2, .ClientReportMessage, report)
		case 1:
			routerTestSendSealed(
				&test.h,
				&test.bob,
				2,
				.ClientListMessageReports,
				common.ClientListMessageReportsPayload{},
			)
		case 2:
			routerTestSendSealed(
				&test.h,
				&test.bob,
				2,
				.ClientCloseMessageReport,
				common.ClientCloseMessageReportPayload{reportId = 5},
			)
		}
	}
	bob := &h.state.peerSessions[2]
	// Refilled an hour from now: nothing comes back while the test runs.
	bob.messageReportRequests.at = time.tick_add(time.tick_now(), time.Hour)
	for kind in 0 ..< 3 {
		send(&test, kind, invalid)
		assert(
			bob.messageReportRequests.spent == f64(kind + 1),
			fmt.tprintf("expected request %d to cost one, got %v", kind, bob.messageReportRequests),
		)
		if kind == 0 {
			assert(
				reportRouterStatus(&test) == .Invalid,
				"expected the malformed report answered and counted",
			)
			continue
		}
		IPC__database_query_request_deinit(routerPollDatabaseQuery(h).request)
	}
	bob.messageReportRequests.spent = common.MESSAGE_REPORT_REQUESTS_BURST
	for kind in 0 ..< 3 {
		send(&test, kind, reportRouterReport())
		routerTestExpectProtocolError(h, test.peers[:], common.MESSAGE_REPORT_LIMIT_MESSAGE)
		routerTestExpectNoDatabaseQuery(h, "expected no statement past the limit")
	}

	// carol's two sessions have a bucket each.
	carol := &h.state.peerSessions[3]
	carol.messageReportRequests = bob.messageReportRequests
	routerTestSendSealed(
		h,
		&test.carolsSecond,
		4,
		.ClientListMessageReports,
		common.ClientListMessageReportsPayload{},
	)
	IPC__database_query_request_deinit(routerPollDatabaseQuery(h).request)

	// The count after a database outage is the server's own doing.
	before := bob.messageReportRequests
	MainRouterState_messageReportsDatabaseBack(&h.pm, &h.state, time.tick_now())
	for _ in 0 ..< 4 {
		query := routerPollDatabaseQuery(h)
		_, counted := query.request.(common.DatabaseListMessageReportsRequest)
		assert(counted, fmt.tprintf("expected every session's count, got %v", query.request))
	}
	assert(bob.messageReportRequests == before, "expected the server's count to cost nothing")
}

// The status of the one ServerMessageReportResult the router sent bob.
@(private = "file")
reportRouterStatus :: proc(test: ^ReportRouterTest) -> common.MessageReportStatus {
	messages := reportRouterDrain(test)
	defer reportRouterFree(&messages)
	assert(len(messages) == 1, fmt.tprintf("expected one answer, got %d", len(messages)))
	answer: common.ServerMessageReportResultPayload
	reportRouterDecode(messages[0], .ServerMessageReportResult, &answer)
	return answer.status
}

// The bucket: a burst at once, then one more for every second, never more than the burst.
@(test)
testMessageReportRequestBucketRefills :: proc(t: ^testing.T) {
	_ = t
	session: RouterPeerSession
	taken :: proc(session: ^RouterPeerSession, now: time.Tick) -> int {
		count := 0
		for count <= common.MESSAGE_REPORT_REQUESTS_BURST &&
		    MainRouterState_takeMessageReportRequest(session, now) {
			count += 1
		}
		return count
	}
	start := time.tick_now()
	at :: proc(start: time.Tick, after: time.Duration) -> time.Tick {
		return time.tick_add(start, after)
	}
	Step :: struct {
		after:    time.Duration,
		expected: int,
	}
	steps := []Step {
		{0, common.MESSAGE_REPORT_REQUESTS_BURST},
		{time.Second / 2, 0},
		{time.Second, common.MESSAGE_REPORT_REQUESTS_PER_SECOND},
		{11 * time.Second, 10 * common.MESSAGE_REPORT_REQUESTS_PER_SECOND},
		// An earlier time gives nothing back.
		{0, 0},
		{time.Hour, common.MESSAGE_REPORT_REQUESTS_BURST},
	}
	for step in steps {
		got := taken(&session, at(start, step.after))
		assert(
			got == step.expected,
			fmt.tprintf("after %v: expected %d requests, got %d", step.after, step.expected, got),
		)
	}
}
