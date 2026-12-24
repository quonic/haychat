package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Router tests for message sync (protocol 53, router_message_sync.odin): what is refused before
// the database, whose account and device a request is about, and who hears the answer. What the
// statements answer is in database_message_sync_test.odin. The numbers on live messages, edits,
// deletes, room keys and sign-ins are checked where those are tested.

@(private = "file")
syncTestAnswer :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	response: common.DatabaseQueryResponse,
) {
	MainRouterState_handleDatabaseResult(&h.pm, &h.state, query.request_id, response)
	IPC__database_query_request_deinit(query.request)
}

// The next message, which has to be for the session that asked (peer 1) and of this type.
@(private = "file")
syncTestExpect :: proc(
	h: ^RouterTestHarness,
	peers: []RouterTestPeer,
	messageType: common.MessageType,
	$T: typeid,
) -> T {
	peerID, packet := routerTestReceive(h, peers)
	defer delete(packet.payload)
	assert(
		peerID == 1 && packet.messageType == messageType,
		fmt.tprintf("expected %v, got %v for peer %d", messageType, packet.messageType, peerID),
	)
	value: T
	assert(
		cbor.unmarshal(packet.payload, &value, temp_allocator = context.allocator) == nil,
		fmt.tprintf("expected %v to decode", messageType),
	)
	routerTestExpectNoNetworkMessage(h, "expected the answer for the asking session alone")
	return value
}

@(test)
testRouterSyncAnswersTheSessionThatAsked :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	sessions: RouterReadMarkerTestSessions
	routerTestReadMarkerSessions(&h, &sessions)
	// Peers 1 and 3 are both user 42.
	peers := [?]RouterTestPeer {
		{1, &sessions.first},
		{2, &sessions.other},
		{3, &sessions.second},
	}

	history := routerTestHistoryID()
	for request in ([]common.ClientSyncMessagesPayload {
			{roomId = 9, afterChangeId = 40, limit = 50},
			{peerUserId = 43, limit = 1},
		}) {
		routerTestSendSealed(&h, &sessions.first, 1, .ClientSyncMessages, request)
		query := routerPollDatabaseQuery(&h)
		asked, isSync := query.request.(common.DatabaseSyncMessagesRequest)
		assert(
			isSync && asked == {userId = 42, request = request},
			fmt.tprintf("expected the page for user 42, got %v", query.request),
		)
		items := make([dynamic]common.SyncedItem)
		sealed := make([]u8, 3)
		sealed[0], sealed[2] = 7, 9
		append(
			&items,
			common.SyncedItem {
				changeId = 41,
				kind = .Message,
				messageId = 5,
				senderId = 43,
				timestamp = strings.clone("2026-12-24 10:00:00+00"),
				sealed = sealed,
			},
		)
		syncTestAnswer(
			&h,
			query,
			{
				success = true,
				result = common.DatabaseSyncMessagesResult {
					answer = {
						roomId = request.roomId,
						peerUserId = request.peerUserId,
						afterChangeId = request.afterChangeId,
						historyId = history,
						upTo = 41,
						hasMore = true,
						items = items,
					},
				},
			},
		)
		page := syncTestExpect(
			&h,
			peers[:],
			.ServerSyncedMessages,
			common.ServerSyncedMessagesPayload,
		)
		defer common.ServerSyncedMessagesPayload_deinit(&page)
		assert(
			page.roomId == request.roomId &&
			page.peerUserId == request.peerUserId &&
			page.afterChangeId == request.afterChangeId &&
			!page.refused &&
			!page.failed &&
			page.historyId == history &&
			page.upTo == 41 &&
			page.hasMore &&
			len(page.items) == 1 &&
			page.items[0].changeId == 41 &&
			page.items[0].kind == .Message &&
			len(page.items[0].sealed) == 3 &&
			page.items[0].sealed[2] == 9,
			fmt.tprintf("expected the page as the statement gave it, got %v", page),
		)
	}

	// A conversation that is not there is an answer that names it, not an error.
	routerTestSendSealed(
		&h,
		&sessions.first,
		1,
		.ClientSyncMessages,
		common.ClientSyncMessagesPayload{roomId = 9, limit = 50},
	)
	syncTestAnswer(
		&h,
		routerPollDatabaseQuery(&h),
		{
			success = true,
			result = common.DatabaseSyncMessagesResult {
				answer = {roomId = 9, refused = true, historyId = history},
			},
		},
	)
	refused := syncTestExpect(
		&h,
		peers[:],
		.ServerSyncedMessages,
		common.ServerSyncedMessagesPayload,
	)
	defer common.ServerSyncedMessagesPayload_deinit(&refused)
	assert(
		refused.roomId == 9 && refused.refused && !refused.failed,
		"expected the refusal to name its room",
	)

	routerTestSendSealed(
		&h,
		&sessions.first,
		1,
		.ClientFetchChangedDirects,
		common.ClientFetchChangedDirectsPayload{afterChangeId = 40},
	)
	query := routerPollDatabaseQuery(&h)
	asked, isChanged := query.request.(common.DatabaseChangedDirectsRequest)
	assert(
		isChanged && asked == {userId = 42, afterChangeId = 40, limit = common.CHANGED_DIRECTS_MAX},
		fmt.tprintf("expected user 42's changed directs, got %v", query.request),
	)
	entries := make([dynamic]common.ChangedDirect)
	append(&entries, common.ChangedDirect{peerUserId = 43, lastChangeId = 41})
	syncTestAnswer(
		&h,
		query,
		{
			success = true,
			result = common.DatabaseChangedDirectsResult {
				answer = {afterChangeId = 40, historyId = history, upTo = 60, entries = entries},
			},
		},
	)
	changed := syncTestExpect(
		&h,
		peers[:],
		.ServerChangedDirects,
		common.ServerChangedDirectsPayload,
	)
	defer common.ServerChangedDirectsPayload_deinit(&changed)
	assert(
		changed.afterChangeId == 40 &&
		!changed.failed &&
		changed.historyId == history &&
		changed.upTo == 60 &&
		!changed.hasMore &&
		len(changed.entries) == 1 &&
		changed.entries[0] == {peerUserId = 43, lastChangeId = 41},
		fmt.tprintf("expected the list as the statement gave it, got %v", changed),
	)
}

// How a question can go without an answer from the database.
@(private = "file")
SyncTestFailure :: enum {
	Refused, // the database said no, or is away (#276)
	WrongResult, // a result that is none of this question's
	Restarted, // the worker went away with the question
}

// A question that the database could not answer is answered with itself and failed, so that a
// client with many questions knows which one to ask again.
@(test)
testRouterSyncFailuresNameTheirQuestion :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	sessions: RouterReadMarkerTestSessions
	routerTestReadMarkerSessions(&h, &sessions)
	peers := [?]RouterTestPeer {
		{1, &sessions.first},
		{2, &sessions.other},
		{3, &sessions.second},
	}
	fail :: proc(h: ^RouterTestHarness, failure: SyncTestFailure) {
		query := routerPollDatabaseQuery(h)
		switch failure {
		case .Refused:
			message := strings.clone("Database query failed")
			syncTestAnswer(h, query, {success = false, message = message})
		case .WrongResult:
			syncTestAnswer(
				h,
				query,
				{success = true, result = common.DatabaseSyncMarksResult{stored = 1}},
			)
		case .Restarted:
			IPC__database_query_request_deinit(query.request)
			MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "database restarting")
		}
	}
	for failure in SyncTestFailure {
		for request in ([]common.ClientSyncMessagesPayload {
				{roomId = 9, afterChangeId = 40, limit = 50},
				{peerUserId = 43, afterChangeId = 41, limit = 1},
			}) {
			routerTestSendSealed(&h, &sessions.first, 1, .ClientSyncMessages, request)
			fail(&h, failure)
			page := syncTestExpect(
				&h,
				peers[:],
				.ServerSyncedMessages,
				common.ServerSyncedMessagesPayload,
			)
			defer common.ServerSyncedMessagesPayload_deinit(&page)
			assert(
				page.roomId == request.roomId &&
				page.peerUserId == request.peerUserId &&
				page.afterChangeId == request.afterChangeId &&
				page.failed &&
				!page.refused &&
				!page.hasMore &&
				page.upTo == 0 &&
				page.historyId == {} &&
				len(page.items) == 0,
				fmt.tprintf("%v: expected only the question %v, got %v", failure, request, page),
			)
		}
		routerTestSendSealed(
			&h,
			&sessions.first,
			1,
			.ClientFetchChangedDirects,
			common.ClientFetchChangedDirectsPayload{afterChangeId = 42},
		)
		fail(&h, failure)
		changed := syncTestExpect(
			&h,
			peers[:],
			.ServerChangedDirects,
			common.ServerChangedDirectsPayload,
		)
		defer common.ServerChangedDirectsPayload_deinit(&changed)
		assert(
			changed.afterChangeId == 42 &&
			changed.failed &&
			!changed.hasMore &&
			changed.upTo == 0 &&
			changed.historyId == {} &&
			len(changed.entries) == 0,
			fmt.tprintf("%v: expected the question and nothing else, got %v", failure, changed),
		)
	}
}

// A session that sends marks without end reaches the database with a few of them. The rest is
// dropped before it is decoded, and nobody hears of it. Every session has its own limit.
@(test)
testRouterSyncMarksAreLimited :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	sessions: RouterReadMarkerTestSessions
	routerTestReadMarkerSessions(&h, &sessions)
	marks := make([dynamic]common.SyncMark, context.temp_allocator)
	append(&marks, common.SyncMark{roomId = 9, changeId = 41})
	payload := common.ClientSyncMarksPayload {
		historyId = routerTestHistoryID(),
		marks     = marks,
	}
	expectMarks :: proc(h: ^RouterTestHarness) {
		query := routerPollDatabaseQuery(h)
		_, isMarks := query.request.(common.DatabaseSyncMarksRequest)
		assert(isMarks, fmt.tprintf("expected the marks, got %v", query.request))
		syncTestAnswer(
			h,
			query,
			{success = true, result = common.DatabaseSyncMarksResult{stored = 1}},
		)
	}
	// The bucket fills up again while the test runs, by one in more than three seconds, so its
	// clock is set to now before each message.
	send :: proc(
		h: ^RouterTestHarness,
		transport: ^common.TransportState,
		peerID: u32,
		payload: $P,
	) {
		session := &h.state.peerSessions[peerID]
		session.syncMarksRequests.at = time.tick_now()
		routerTestSendSealed(h, transport, peerID, .ClientSyncMarks, payload)
	}
	for _ in 0 ..< common.SYNC_MARKS_REQUESTS_BURST {
		send(&h, &sessions.first, 1, payload)
		expectMarks(&h)
	}
	send(&h, &sessions.first, 1, payload)
	send(&h, &sessions.first, 1, "nothing of the kind")
	routerTestExpectNoDatabaseQuery(&h, "expected the marks past the limit to be dropped")
	routerTestExpectNoNetworkMessage(&h, "expected no word about dropped marks")
	assert(
		h.state.peerSessions[1].messageReportRequests == {},
		"expected the marks to take nothing from the session's requests about reports",
	)
	// The same account's other session.
	send(&h, &sessions.second, 3, payload)
	expectMarks(&h)

	// And how it fills up again: three in ten seconds.
	session: RouterPeerSession
	start := time.tick_now()
	Step :: struct {
		after:    time.Duration,
		expected: int,
	}
	for step in ([]Step {
			{0, common.SYNC_MARKS_REQUESTS_BURST},
			{3 * time.Second, 0},
			{4 * time.Second, 1},
			{14 * time.Second, 3},
			// An earlier time gives nothing back.
			{0, 0},
			{time.Hour, common.SYNC_MARKS_REQUESTS_BURST},
		}) {
		got := 0
		for got <= common.SYNC_MARKS_REQUESTS_BURST &&
		    MainRouterState_takeSyncMarksRequest(&session, time.tick_add(start, step.after)) {
			got += 1
		}
		assert(
			got == step.expected,
			fmt.tprintf("after %v: expected %d, got %d", step.after, step.expected, got),
		)
	}
}

@(test)
testRouterSyncRefusesWhatIsNotWellFormed :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transport := routerCompleteHandshake(&h, 1, 42)
	peers := [?]RouterTestPeer{{1, &transport}}

	for request in ([]common.ClientSyncMessagesPayload {
			{limit = 50},
			{roomId = 9, peerUserId = 43, limit = 50},
			{roomId = 9, limit = 51},
			{roomId = 9, limit = 50, afterChangeId = -1},
		}) {
		routerTestSendSealed(&h, &transport, 1, .ClientSyncMessages, request)
		routerTestExpectProtocolError(&h, peers[:], common.SYNC_REQUEST_INVALID_MESSAGE)
	}
	routerTestSendSealed(
		&h,
		&transport,
		1,
		.ClientFetchChangedDirects,
		common.ClientFetchChangedDirectsPayload{afterChangeId = -1},
	)
	routerTestExpectProtocolError(&h, peers[:], common.SYNC_REQUEST_INVALID_MESSAGE)
	marks := make([dynamic]common.SyncMark, context.temp_allocator)
	append(&marks, common.SyncMark{roomId = 9}, common.SyncMark{roomId = 9})
	for request in ([]common.ClientSyncMarksPayload{{}, {marks = marks}}) {
		routerTestSendSealed(&h, &transport, 1, .ClientSyncMarks, request)
		routerTestExpectProtocolError(&h, peers[:], common.SYNC_REQUEST_INVALID_MESSAGE)
	}
	// Something that is none of these payloads at all.
	for messageType in ([]common.MessageType {
			.ClientSyncMessages,
			.ClientFetchChangedDirects,
			.ClientSyncMarks,
		}) {
		routerTestSendSealed(&h, &transport, 1, messageType, "nothing of the kind")
		routerTestExpectProtocolError(&h, peers[:], common.SYNC_REQUEST_INVALID_MESSAGE)
	}
	routerTestExpectNoDatabaseQuery(&h, "expected malformed requests to stay in the router")

	// And nothing at all without a sign-in. The handlers are reached only after decryption, so they
	// are called directly here.
	Handler :: proc(
		pm: ^ProcessManager,
		state: ^MainRouterState,
		peerID: u32,
		payload: []u8,
	)
	expectUnauthenticated :: proc(h: ^RouterTestHarness, handler: Handler, payload: any) {
		payloadBytes, err := cbor.marshal(payload)
		assert(err == nil, "expected the payload to encode")
		defer delete(payloadBytes)
		handler(&h.pm, &h.state, 5, payloadBytes)
		routerTestExpectPlaintextProtocolError(h, "Unauthenticated sync request")
	}
	h.state.connectedPeers[5] = true
	one := make([dynamic]common.SyncMark, context.temp_allocator)
	append(&one, common.SyncMark{roomId = 9})
	expectUnauthenticated(
		&h,
		MainRouterState_handleClientSyncMessages,
		common.ClientSyncMessagesPayload{roomId = 9, limit = 50},
	)
	expectUnauthenticated(
		&h,
		MainRouterState_handleClientFetchChangedDirects,
		common.ClientFetchChangedDirectsPayload{},
	)
	expectUnauthenticated(
		&h,
		MainRouterState_handleClientSyncMarks,
		common.ClientSyncMarksPayload{marks = one},
	)
	routerTestExpectNoDatabaseQuery(&h, "expected unauthenticated requests to stay local")
}

// The marks are those of the device whose key signed the sign-in, which is not the account's key,
// and nothing ever answers them.
@(test)
testRouterSyncMarksAreTheSessionsDevices :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transport := routerCompleteHandshake(&h, 1, 42)
	// A second device of the account: its key is not the account's. (A build without device lists
	// lets none sign in, so the session is given one.)
	_, devicePublic, keyOK := common.generateIdentityKeyPair()
	assert(keyOK, "expected a device key")
	session := &h.state.peerSessions[1]
	session.clientDeviceKey = common.DevicePublicKeyBytes(devicePublic)

	marks := make([dynamic]common.SyncMark, context.temp_allocator)
	append(
		&marks,
		common.SyncMark{roomId = 9, changeId = 41, envelopeId = 6},
		common.SyncMark{peerUserId = 43, changeId = 40},
	)
	for response in ([]common.DatabaseQueryResponse {
			{success = true, result = common.DatabaseSyncMarksResult{stored = 2}},
			{success = false},
		}) {
		routerTestSendSealed(
			&h,
			&transport,
			1,
			.ClientSyncMarks,
			common.ClientSyncMarksPayload{historyId = routerTestHistoryID(), marks = marks},
		)
		query := routerPollDatabaseQuery(&h)
		request, isMarks := query.request.(common.DatabaseSyncMarksRequest)
		assert(
			isMarks &&
			request.userId == 42 &&
			request.deviceKey == common.DevicePublicKeyBytes(devicePublic) &&
			request.historyId == routerTestHistoryID() &&
			len(request.marks) == 2 &&
			request.marks[0] == marks[0] &&
			request.marks[1] == marks[1],
			fmt.tprintf("expected the marks of the session's device, got %v", query.request),
		)
		response := response
		if !response.success {
			response.message = strings.clone("Database query failed")
		}
		syncTestAnswer(&h, query, response)
		routerTestExpectNoNetworkMessage(&h, "expected nothing to answer the marks")
	}
}

// A history page without sealed bytes is asked for by the client and by nobody else.
@(test)
testRouterPassesOmitSealedOn :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transport := routerCompleteHandshake(&h, 1, 42)
	for omit in ([]bool{false, true}) {
		routerTestSendSealed(
			&h,
			&transport,
			1,
			.ClientFetchRoomHistory,
			common.ClientFetchRoomHistoryPayload{roomId = 9, limit = 20, omitSealed = omit},
		)
		room := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(room.request)
		roomRequest, isRoom := room.request.(common.DatabaseRoomHistoryRequest)
		assert(isRoom && roomRequest.omitSealed == omit, "expected the room page's omitSealed")
		routerTestSendSealed(
			&h,
			&transport,
			1,
			.ClientFetchDirectHistory,
			common.ClientFetchDirectHistoryPayload {
				peerUserId = 43,
				limit = 20,
				omitSealed = omit,
			},
		)
		direct := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(direct.request)
		directRequest, isDirect := direct.request.(common.DatabaseDirectHistoryRequest)
		assert(
			isDirect && directRequest.omitSealed == omit,
			"expected the direct page's omitSealed",
		)
	}
}

// Whose numbers a live message carries.
@(test)
testMessageChangeOfEveryReader :: proc(t: ^testing.T) {
	_ = t
	readers, previous := []int{42, 43}, []int{38, 0}
	assert(
		messageChangeOf(41, readers, previous, 42) == {id = 41, previousId = 38} &&
		messageChangeOf(41, readers, previous, 43) == {id = 41},
		"expected each reader's own previous number",
	)
	assert(
		messageChangeOf(41, readers, previous, 44) == {} &&
		messageChangeOf(0, readers, previous, 42) == {} &&
		messageChangeOf(41, readers, previous[:1], 43) == {},
		"expected nothing for who is no reader, for what has no number and without one of its own",
	)
}
