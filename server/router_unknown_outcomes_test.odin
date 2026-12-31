package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Messages, edits and deletes whose answer was lost with the database connection (#329,
// router_unknown_outcomes.odin). The database is stubbed: its answers are what the statements of
// database_unknown_outcomes.odin say, which database_unknown_outcomes_test.odin runs.

// alice (42) on peer 1, who sends, bob (43) on peer 2 and carol (44) on peer 3.
@(private = "file")
OutcomeTest :: struct {
	h:          RouterTestHarness,
	transports: [3]common.TransportState,
	peers:      [3]RouterTestPeer,
	aliceKey:   common.IdentityPrivateKeyBytes,
}

@(private = "file")
OutcomeTestKind :: enum {
	Room,
	SealedRoom,
	Direct,
	SealedDirect,
}

@(private = "file")
OUTCOME_TEST_ROOM :: 1

@(private = "file")
outcomeTestBegin :: proc() -> ^OutcomeTest {
	test := new(OutcomeTest)
	test.h = routerTestHarness_init()
	for index in 0 ..< len(test.peers) {
		peerID := u32(index + 1)
		test.peers[index] = {peerID, &test.transports[index]}
		if index > 0 {
			test.h.state.connectedPeers[peerID] = true
			MainRouterState_setPeerSession(&test.h.state, peerID, RouterPeerSession_init())
		}
		test.transports[index] = routerCompleteHandshake(
			&test.h,
			peerID,
			42 + index,
			identityPrivateKeyOut = index == 0 ? &test.aliceKey : nil,
		)
		presence := routerChangeTestCollect(&test.h, test.peers[:index + 1])
		RouterChangeTestMessages_deinit(&presence)
	}
	routerChangeTestDropQueries(&test.h)
	return test
}

@(private = "file")
outcomeTestEnd :: proc(test: ^OutcomeTest) {
	for &transport in test.transports {
		common.TransportState_deinit(&transport)
	}
	routerTestHarness_deinit(&test.h)
	free(test)
	free_all(context.temp_allocator)
}

// alice sends a message of this kind to the room or to bob; the statement is left with the
// database. bytes is the envelope or the sealed message (temp), nil for a plaintext one.
@(private = "file")
outcomeTestSend :: proc(
	test: ^OutcomeTest,
	kind: OutcomeTestKind,
	fill: u8 = 1,
) -> (
	id: common.ClientMessageID,
	bytes: []u8,
) {
	h, alice := &test.h, &test.transports[0]
	switch kind {
	case .Room:
		chat := routerTestSignedChat(h, test.aliceKey, OUTCOME_TEST_ROOM, 42, "hello")
		id = chat.clientMessageId
		routerTestSendSealed(h, alice, 1, .ClientChatMessage, chat)
	case .Direct:
		direct := routerTestPlainDirectMessage(h, test.aliceKey, 42, 43, "hello", fill)
		id = direct.clientMessageId
		routerTestSendSealed(h, alice, 1, .ClientDirectMessage, direct)
	case .SealedDirect:
		id[0] = fill
		envelope := routerTestEnvelope(h, test.aliceKey, 42, 43, id, "hello")
		defer delete(envelope)
		bytes = slice.clone(envelope, context.temp_allocator)
		routerTestSendSealed(
			h,
			alice,
			1,
			.ClientSealedDirectMessage,
			common.ClientSealedDirectMessagePayload {
				recipientUserId = 43,
				clientMessageId = id,
				envelope = envelope,
				signer = serverTestSigner(test.aliceKey),
			},
		)
	case .SealedRoom:
		id[0] = fill
		messageKey := common.MessageKey{0 = 1}
		plaintext: [64]u8
		n, encoded := common.encodeSealedDirectMessagePlaintext("hello", plaintext[:])
		assert(encoded, "expected the plaintext to encode")
		buffer := make([]u8, common.SEALED_ROOM_MESSAGE_MAX_BYTES, context.temp_allocator)
		size, err := common.sealRoomMessage(
			common.RoomMessageContext {
				serverIdentityPublicKey = h.state.serverIdentityPublicKey,
				roomID = OUTCOME_TEST_ROOM,
				senderUserID = 42,
				clientMessageID = id,
			},
			common.RoomMessageHeader{epoch = 1, chainID = {0 = 7}},
			messageKey,
			plaintext[:n],
			serverTestSigningKey(test.aliceKey),
			buffer,
		)
		assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
		bytes = buffer[:size]
		routerTestSendSealed(
			h,
			alice,
			1,
			.ClientChatMessage,
			common.ClientChatMessagePayload {
				roomId = OUTCOME_TEST_ROOM,
				clientMessageId = id,
				sealed = bytes,
				signer = serverTestSigner(test.aliceKey),
			},
		)
	}
	return
}

// The next request the router asked the database, which gets no answer.
@(private = "file")
outcomeTestTake :: proc(test: ^OutcomeTest) -> u64 {
	query := routerPollDatabaseQuery(&test.h)
	IPC__database_query_request_deinit(query.request)
	return query.request_id
}

@(private = "file")
outcomeTestConnection :: proc(test: ^OutcomeTest, connected: bool) {
	assert(
		mainLoopHandleMessage(
			&test.h.pm,
			&test.h.state,
			DatabaseConnectionChanged{connected = connected},
		),
		"expected the main loop to keep running",
	)
}

// The connection goes while the database works on request, as the worker says it.
@(private = "file")
outcomeTestLose :: proc(test: ^OutcomeTest, request: u64) {
	outcomeTestConnection(test, false)
	outcomeTestAnswer(
		test,
		request,
		databaseErrorResponse(strings.clone(DATABASE_ANSWER_LOST_MESSAGE)),
	)
}

@(private = "file")
outcomeTestAnswer :: proc(
	test: ^OutcomeTest,
	request: u64,
	response: common.DatabaseQueryResponse,
) {
	MainRouterState_handleDatabaseResult(&test.h.pm, &test.h.state, request, response)
}

@(private = "file")
OutcomeTestLookup :: struct {
	id:      u64,
	request: common.DatabaseUnknownOutcomeRequest,
}

// The connection is back: what the router looks up, all of it before anything else it asks for
// then, which is dropped.
@(private = "file")
outcomeTestBack :: proc(test: ^OutcomeTest) -> []OutcomeTestLookup {
	outcomeTestConnection(test, true)
	return outcomeTestLookups(test)
}

@(private = "file")
outcomeTestLookups :: proc(test: ^OutcomeTest) -> []OutcomeTestLookup {
	lookups := make([dynamic]OutcomeTestLookup, context.temp_allocator)
	listed := false
	for {
		msg, err := IPC_Client_poll(test.h.databaseEndpoint)
		if err != nil {
			return lookups[:]
		}
		query := msg.(DatabaseQuery)
		#partial switch request in query.request {
		case common.DatabaseUnknownOutcomeRequest:
			assert(!listed, "expected the lookups before everything else")
			append(&lookups, OutcomeTestLookup{query.request_id, request})
		case:
			listed = true
			PendingDBRequest_deinit(test.h.state.pendingDatabaseRequests[query.request_id])
			delete_key(&test.h.state.pendingDatabaseRequests, query.request_id)
		}
		IPC__message_deinit(&msg)
	}
}

@(private = "file")
outcomeTestCollect :: proc(test: ^OutcomeTest) -> [dynamic]RouterChangeTestMessage {
	return routerChangeTestCollect(&test.h, test.peers[:])
}

// Nothing is under way but a refusal to alice, which names id.
@(private = "file")
outcomeTestExpectTold :: proc(
	test: ^OutcomeTest,
	sentence: string,
	id := common.ClientMessageID{},
	loc := #caller_location,
) {
	messages := outcomeTestCollect(test)
	defer RouterChangeTestMessages_deinit(&messages)
	assert(
		len(messages) == 1 &&
		messages[0].peerID == 1 &&
		messages[0].messageType == .ServerProtocolError,
		fmt.tprintf("expected only alice told, got %v", messages),
		loc,
	)
	refusal: common.ProtocolErrorResponse
	assert(
		cbor.unmarshal(messages[0].payload, &refusal, temp_allocator = context.allocator) == nil,
		"expected the refusal to decode",
		loc,
	)
	defer delete(refusal.message)
	assert(
		refusal.message == sentence && refusal.clientMessageId == id,
		fmt.tprintf("expected %q for %v, got %v", sentence, id, refusal),
		loc,
	)
}

// The change numbers of the message and of its edit (protocol 53), each with the one before it for
// alice and for bob; in a direct conversation both sides have alice's, and an unencrypted direct
// message has none.
@(private = "file")
OUTCOME_TEST_MESSAGE_CHANGES :: [2]common.MessageChange{{50, 41}, {50, 43}}
@(private = "file")
OUTCOME_TEST_EDIT_CHANGES :: [2]common.MessageChange{{60, 51}, {60, 53}}

// What the database says about a stored message of this kind.
@(private = "file")
outcomeTestStored :: proc(
	kind: OutcomeTestKind,
	id: common.ClientMessageID,
	bytes: []u8,
	deleted := false,
	editCount := 0,
) -> common.DatabaseQueryResponse {
	edit := common.MessageEdit{}
	if editCount > 0 {
		edit = {
			id              = 9,
			clientMessageId = {0 = 0x99},
			timestamp       = strings.clone("later"),
			content         = strings.clone("edited"),
		}
	}
	changes, editChanges := OUTCOME_TEST_MESSAGE_CHANGES, OUTCOME_TEST_EDIT_CHANGES
	if editCount == 0 || kind == .Direct {
		editChanges = {}
	}
	if kind == .Direct {
		changes = {}
	}
	switch kind {
	case .Room, .SealedRoom:
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult {
				isMember = true,
				storedMessage = common.StoredChatMessage {
					id = 700,
					senderId = 42,
					senderNickname = strings.clone("alice"),
					roomId = OUTCOME_TEST_ROOM,
					timestamp = strings.clone("then"),
					content = strings.clone(kind == .Room ? "hello" : ""),
					clientMessageId = id,
					sealed = slice.clone(bytes),
					deleted = deleted,
					editCount = editCount,
					lastEdit = edit,
				},
				recipientUserIDs = slice.clone_to_dynamic([]int{42, 43}),
				changeId = changes[0].id,
				previousChangeIds = slice.clone_to_dynamic(
					[]int{changes[0].previousId, changes[1].previousId},
				),
				editChangeId = editChanges[0].id,
				previousEditChangeIds = slice.clone_to_dynamic(
					[]int{editChanges[0].previousId, editChanges[1].previousId},
				),
			},
		)
	case .Direct, .SealedDirect:
		return databaseSuccess(
			common.DatabasePostDirectMessageResult {
				outcome = .Stored,
				storedMessage = common.StoredDirectMessage {
					id = 700,
					senderId = 42,
					senderNickname = strings.clone("alice"),
					recipientId = 43,
					recipientNickname = strings.clone("bob"),
					timestamp = strings.clone("then"),
					content = strings.clone(kind == .Direct ? "hello" : ""),
					clientMessageId = id,
					envelope = slice.clone(bytes),
					deleted = deleted,
					editCount = editCount,
					lastEdit = edit,
				},
				change = changes[0],
				editChange = editChanges[0],
			},
		)
	}
	return {}
}

// The numbers of changes that peerID (1 alice, 2 bob) gets in a conversation of this kind.
@(private = "file")
outcomeTestChange :: proc(
	kind: OutcomeTestKind,
	changes: [2]common.MessageChange,
	peerID: u32,
) -> common.MessageChange {
	changes := changes
	if kind == .Direct {
		return {}
	}
	return changes[kind != .SealedDirect && peerID == 2 ? 1 : 0]
}

// messages are the announcement of the message to each of readers, once, and nothing else but
// others more.
@(private = "file")
outcomeTestExpectAnnounced :: proc(
	kind: OutcomeTestKind,
	id: common.ClientMessageID,
	bytes: []u8,
	messages: []RouterChangeTestMessage,
	readers: []u32,
	others := 0,
	loc := #caller_location,
) {
	types := [OutcomeTestKind]common.MessageType {
		.Room         = .ServerChatMessage,
		.SealedRoom   = .ServerChatMessage,
		.Direct       = .ServerDirectMessage,
		.SealedDirect = .ServerSealedDirectMessage,
	}
	assert(
		len(messages) == len(readers) + others,
		fmt.tprintf("expected %v announced to %v, got %v", kind, readers, messages),
		loc,
	)
	for reader in readers {
		assert(
			routerChangeTestCount(messages, reader, types[kind]) == 1,
			fmt.tprintf("expected peer %d to hear of the %v message once", reader, kind),
			loc,
		)
	}
	for message in messages {
		if message.messageType != types[kind] {
			continue
		}
		named := common.ClientMessageID{}
		change := common.MessageChange{}
		same := false
		switch kind {
		case .Room, .SealedRoom:
			payload: common.ServerChatMessagePayload
			assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the message")
			defer common.ServerChatMessagePayload_deinit(&payload)
			named = payload.clientMessageId
			change = payload.change
			same =
				payload.id == 700 &&
				payload.senderId == 42 &&
				payload.content == (kind == .Room ? "hello" : "") &&
				slice.equal(payload.sealed, bytes)
		case .Direct:
			payload: common.ServerDirectMessagePayload
			assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the message")
			defer common.ServerDirectMessagePayload_deinit(&payload)
			named = payload.clientMessageId
			same = payload.id == 700 && payload.senderId == 42 && payload.content == "hello"
		case .SealedDirect:
			payload: common.ServerSealedDirectMessagePayload
			assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the message")
			defer common.ServerSealedDirectMessagePayload_deinit(&payload)
			named = payload.clientMessageId
			change = payload.change
			same =
				payload.id == 700 &&
				payload.senderId == 42 &&
				slice.equal(payload.envelope, bytes)
		}
		assert(
			same && named == id,
			fmt.tprintf("expected the %v message as it was sent to peer %d", kind, message.peerID),
			loc,
		)
		assert(
			change == outcomeTestChange(kind, OUTCOME_TEST_MESSAGE_CHANGES, message.peerID),
			fmt.tprintf("expected the message's numbers for peer %d: %v", message.peerID, change),
			loc,
		)
	}
}

@(private = "file")
outcomeTestExpectLookup :: proc(
	lookups: []OutcomeTestLookup,
	expected: common.DatabaseUnknownOutcomeRequest,
	loc := #caller_location,
) {
	assert(
		len(lookups) == 1 && lookups[0].request == expected,
		fmt.tprintf("expected the lookup %v, got %v", expected, lookups),
		loc,
	)
}

@(private = "file")
outcomeTestPostLookup :: proc(
	kind: OutcomeTestKind,
	id: common.ClientMessageID,
) -> common.DatabaseUnknownOutcomeRequest {
	direct := kind == .Direct || kind == .SealedDirect
	return {
		kind = direct ? .PostDirect : .PostRoom,
		actorUserId = 42,
		roomId = direct ? 0 : OUTCOME_TEST_ROOM,
		peerUserId = direct ? 43 : 0,
		clientMessageId = id,
	}
}

// The sender hears at once that nobody knows, and once the database is back every reader hears of
// the message as of any other, whether or not the sender is still there.
@(test)
testRouterAnnouncesAMessageItLostTheAnswerTo :: proc(t: ^testing.T) {
	routerTestLock(t)
	for kind in OutcomeTestKind {
		for senderLeft in ([]bool{false, true}) {
			test := outcomeTestBegin()
			defer outcomeTestEnd(test)
			id, bytes := outcomeTestSend(test, kind)
			outcomeTestLose(test, outcomeTestTake(test))
			outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
			assert(
				len(outcomeTestLookups(test)) == 0,
				"expected nothing asked of a database that is away",
			)
			readers := []u32{1, 2}
			if senderLeft {
				MainRouterState_handlePeerDisconnected(&test.h.pm, &test.h.state, 1)
				left := outcomeTestCollect(test)
				RouterChangeTestMessages_deinit(&left)
				readers = {2}
			}
			lookups := outcomeTestBack(test)
			outcomeTestExpectLookup(lookups, outcomeTestPostLookup(kind, id))
			outcomeTestAnswer(test, lookups[0].id, outcomeTestStored(kind, id, bytes))
			messages := outcomeTestCollect(test)
			defer RouterChangeTestMessages_deinit(&messages)
			outcomeTestExpectAnnounced(kind, id, bytes, messages[:], readers)

			// It is settled: the next outage asks nothing.
			outcomeTestConnection(test, false)
			assert(len(outcomeTestBack(test)) == 0, "expected nothing left to look up")
		}
	}
}

// Nothing was stored: only the sender hears of it, by name, and only in the session that asked.
@(test)
testRouterReturnsAMessageThatWasNotStored :: proc(t: ^testing.T) {
	routerTestLock(t)
	notStored :: proc(kind: OutcomeTestKind) -> common.DatabaseQueryResponse {
		if kind == .Direct || kind == .SealedDirect {
			return databaseSuccess(common.DatabasePostDirectMessageResult{outcome = .NotStored})
		}
		return databaseSuccess(
			common.DatabasePostRoomChatMessageResult{isMember = true, notStored = true},
		)
	}
	for kind in OutcomeTestKind {
		test := outcomeTestBegin()
		defer outcomeTestEnd(test)
		id, _ := outcomeTestSend(test, kind)
		outcomeTestLose(test, outcomeTestTake(test))
		outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
		lookups := outcomeTestBack(test)
		outcomeTestExpectLookup(lookups, outcomeTestPostLookup(kind, id))
		outcomeTestAnswer(test, lookups[0].id, notStored(kind))
		outcomeTestExpectTold(test, common.MESSAGE_NOT_STORED_MESSAGE, id)

		// Another session has the peer ID now, which ENet gives out again.
		id, _ = outcomeTestSend(test, kind, 9)
		outcomeTestLose(test, outcomeTestTake(test))
		outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
		lookups = outcomeTestBack(test)
		session := &test.h.state.peerSessions[1]
		session.sessionID[0] ~= 0xFF
		outcomeTestAnswer(test, lookups[0].id, notStored(kind))
		routerTestExpectNoNetworkMessage(&test.h, "another session was told")
	}
}

// The lookup shares the way of an ordinary answer, and that one reaches the readers of a message
// too when its sender has gone.
@(test)
testRouterAnnouncesAMessageWhoseSenderLeft :: proc(t: ^testing.T) {
	routerTestLock(t)
	for kind in OutcomeTestKind {
		test := outcomeTestBegin()
		defer outcomeTestEnd(test)
		id, bytes := outcomeTestSend(test, kind)
		request := outcomeTestTake(test)
		MainRouterState_handlePeerDisconnected(&test.h.pm, &test.h.state, 1)
		left := outcomeTestCollect(test)
		RouterChangeTestMessages_deinit(&left)
		outcomeTestAnswer(test, request, outcomeTestStored(kind, id, bytes))
		messages := outcomeTestCollect(test)
		defer RouterChangeTestMessages_deinit(&messages)
		outcomeTestExpectAnnounced(kind, id, bytes, messages[:], {2})
	}
}

// A message that was edited or deleted before anybody heard of it: readers hear of the message and
// then of the edit, and of a deleted one nothing, for there is nothing to show.
@(test)
testRouterAnnouncesAMessageAsItIsByNow :: proc(t: ^testing.T) {
	routerTestLock(t)
	for kind in OutcomeTestKind {
		test := outcomeTestBegin()
		defer outcomeTestEnd(test)
		id, bytes := outcomeTestSend(test, kind)
		outcomeTestLose(test, outcomeTestTake(test))
		outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
		lookups := outcomeTestBack(test)
		outcomeTestAnswer(
			test,
			lookups[0].id,
			outcomeTestStored(kind, id, bytes, editCount = 2),
		)
		messages := outcomeTestCollect(test)
		defer RouterChangeTestMessages_deinit(&messages)
		outcomeTestExpectAnnounced(kind, id, bytes, messages[:], {1, 2}, others = 2)
		direct := kind == .Direct || kind == .SealedDirect
		edited := direct \
		? common.MessageType.ServerDirectMessageEdited \
		: common.MessageType.ServerRoomMessageEdited
		for reader in ([]u32{1, 2}) {
			assert(
				routerChangeTestCount(messages[:], reader, edited) == 1,
				fmt.tprintf("expected peer %d to hear of the edit, got %v", reader, messages),
			)
		}
		// With the edit's numbers, not the message's.
		for message in messages {
			change := common.MessageChange{}
			if message.messageType == .ServerRoomMessageEdited {
				payload: common.ServerRoomMessageEditedPayload
				assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the edit")
				change = payload.change
				common.ServerRoomMessageEditedPayload_deinit(&payload)
			} else if message.messageType == .ServerDirectMessageEdited {
				payload: common.ServerDirectMessageEditedPayload
				assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the edit")
				change = payload.change
				common.ServerDirectMessageEditedPayload_deinit(&payload)
			} else {
				continue
			}
			assert(
				change == outcomeTestChange(kind, OUTCOME_TEST_EDIT_CHANGES, message.peerID),
				fmt.tprintf("expected the edit's numbers for peer %d: %v", message.peerID, change),
			)
		}
		assert(messages[len(messages) - 1].messageType == edited, "expected the edit last")

		id, bytes = outcomeTestSend(test, kind, 9)
		outcomeTestLose(test, outcomeTestTake(test))
		outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
		lookups = outcomeTestBack(test)
		outcomeTestAnswer(
			test,
			lookups[0].id,
			outcomeTestStored(kind, id, bytes, deleted = true),
		)
		outcomeTestExpectTold(test, common.MESSAGE_ALREADY_DELETED_MESSAGE, id)
	}
}

// Edits and deletes: whoever made one is told to check, as before, and once the database is back
// its readers hear of it, or the one who made it that it was not stored.
@(test)
testRouterAnnouncesAnEditOrDeleteItLostTheAnswerTo :: proc(t: ^testing.T) {
	routerTestLock(t)
	Case :: struct {
		kind:   common.UnknownOutcomeKind,
		notice: common.MessageType,
	}
	cases := [?]Case {
		{.EditRoom, .ServerRoomMessageEdited},
		{.DeleteRoom, .ServerRoomMessageDeleted},
		{.EditDirect, .ServerDirectMessageEdited},
		{.DeleteDirect, .ServerDirectMessageDeleted},
	}
	original, editID := common.ClientMessageID{0 = 0x11}, common.ClientMessageID{0 = 0x33}
	// The change as alice's client makes it.
	send :: proc(
		test: ^OutcomeTest,
		kind: common.UnknownOutcomeKind,
		original, editID: common.ClientMessageID,
	) {
		h, alice := &test.h, &test.transports[0]
		direct := unknownOutcomeKindIsDirect(kind)
		fields := common.MessageChangeFields {
			serverIdentityPublicKey = h.state.serverIdentityPublicKey,
			conversationID          = direct ? 43 : OUTCOME_TEST_ROOM,
			senderUserID            = 42,
			original                = original,
			edit                    = editID,
		}
		signature: common.SignatureBytes
		ok := false
		key, signer := serverTestSigningKey(test.aliceKey), serverTestSigner(test.aliceKey)
		switch kind {
		case .EditRoom:
			signature, ok = common.signRoomMessageEdit(fields, "edited", key)
			routerTestSendSealed(
				h,
				alice,
				1,
				.ClientEditRoomMessage,
				common.ClientEditRoomMessagePayload {
					roomId = OUTCOME_TEST_ROOM,
					messageId = 700,
					originalClientMessageId = original,
					clientMessageId = editID,
					content = "edited",
					signature = signature,
					signer = signer,
				},
			)
		case .EditDirect:
			signature, ok = common.signDirectMessageEdit(fields, "edited", key)
			routerTestSendSealed(
				h,
				alice,
				1,
				.ClientEditDirectMessage,
				common.ClientEditDirectMessagePayload {
					peerUserId = 43,
					messageId = 700,
					originalClientMessageId = original,
					clientMessageId = editID,
					content = "edited",
					signature = signature,
					signer = signer,
				},
			)
		case .DeleteRoom:
			signature, ok = common.signRoomMessageDelete(fields, key)
			routerTestSendSealed(
				h,
				alice,
				1,
				.ClientDeleteRoomMessage,
				common.ClientDeleteRoomMessagePayload {
					roomId = OUTCOME_TEST_ROOM,
					messageId = 700,
					originalClientMessageId = original,
					signature = signature,
					signer = signer,
				},
			)
		case .DeleteDirect:
			signature, ok = common.signDirectMessageDelete(fields, key)
			routerTestSendSealed(
				h,
				alice,
				1,
				.ClientDeleteDirectMessage,
				common.ClientDeleteDirectMessagePayload {
					peerUserId = 43,
					messageId = 700,
					originalClientMessageId = original,
					signature = signature,
					signer = signer,
				},
			)
		case .PostRoom, .PostDirect, .RemoveFile, .RegistrationMode:
		}
		assert(ok, fmt.tprintf("expected the %v to sign", kind))
	}
	for c in cases {
		for applied in ([]bool{false, true}) {
			test := outcomeTestBegin()
			defer outcomeTestEnd(test)
			direct := unknownOutcomeKindIsDirect(c.kind)
			isEdit := c.kind == .EditRoom || c.kind == .EditDirect
			send(test, c.kind, original, editID)
			outcomeTestLose(test, outcomeTestTake(test))
			outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE)
			lookups := outcomeTestBack(test)
			outcomeTestExpectLookup(
				lookups,
				{
					kind = c.kind,
					actorUserId = 42,
					roomId = direct ? 0 : OUTCOME_TEST_ROOM,
					peerUserId = direct ? 43 : 0,
					messageId = 700,
					clientMessageId = isEdit ? editID : {},
				},
			)
			changed := common.DatabaseMessageChangeResult {
				outcome  = .NotApplied,
				senderId = 42,
			}
			if applied {
				changed.outcome = .Applied
				changed.recipientId = direct ? 43 : 0
				changed.readerUserIds = slice.clone_to_dynamic([]int{42, 43})
				if isEdit {
					changed.editCount = 1
					changed.edit = {
						id              = 9,
						clientMessageId = editID,
						timestamp       = strings.clone("then"),
						content         = strings.clone("edited"),
					}
				} else {
					changed.deletion.deletedAt = strings.clone("then")
				}
			}
			outcomeTestAnswer(test, lookups[0].id, databaseSuccess(changed))
			if !applied {
				outcomeTestExpectTold(
					test,
					common.messageRefusal(
						common.MESSAGE_CHANGE_NOT_STORED_MESSAGE,
						700,
						context.temp_allocator,
					),
				)
				continue
			}
			messages := outcomeTestCollect(test)
			defer RouterChangeTestMessages_deinit(&messages)
			assert(
				len(messages) == 2 &&
				routerChangeTestCount(messages[:], 1, c.notice) == 1 &&
				routerChangeTestCount(messages[:], 2, c.notice) == 1,
				fmt.tprintf("expected both told of the %v, got %v", c.kind, messages),
			)
		}
	}
}

// Who hears late of a message hears of it as if the answer had not been lost: with its signer, and
// each device of both sides with its own part of a sealed direct message, and of an edit, whether
// that comes with the message or alone (protocol 54). Peer 3 is bob's second device here, which the
// edit was not sealed for.
@(test)
testRouterAnnouncesToEachDeviceItsOwnPart :: proc(t: ^testing.T) {
	routerTestLock(t)
	Case :: struct {
		sealed:  bool,
		what:    string,
		message: common.ClientMessageID, // set for the edit alone
	}
	cases := [?]Case {
		{true, "a sealed message and its edit", {}},
		{true, "a sealed edit", {0 = 0x11}},
		{false, "a room message and its edit", {}},
	}
	wrapOf :: proc(peerID: u32, edit: bool) -> []u8 {
		wrap := make([]u8, 2, context.temp_allocator)
		wrap[0], wrap[1] = u8(peerID), edit ? 1 : 0
		return wrap
	}
	wraps :: proc(test: ^OutcomeTest, edit: bool) -> [dynamic]common.DirectMessageDeviceWrap {
		wraps := make([dynamic]common.DirectMessageDeviceWrap)
		for peer in test.peers[:edit ? 2 : 3] {
			session := test.h.state.peerSessions[peer.peerID]
			append(
				&wraps,
				common.DirectMessageDeviceWrap {
					userId = session.authenticatedUserID,
					deviceKey = session.clientDeviceKey,
					ownWrap = slice.clone(wrapOf(peer.peerID, edit)),
				},
			)
		}
		return wraps
	}
	for c in cases {
		test := outcomeTestBegin()
		defer outcomeTestEnd(test)
		second := &test.h.state.peerSessions[3]
		second.authenticatedUserID = 43
		second.clientDeviceKey = devicesTestKey().device
		signer := serverTestSigner(test.aliceKey)
		editSigner := common.makeMessageSigner(
			common.deviceTag(second.clientDeviceKey),
			{count = 1, names = {0 = {0 = 7}}},
		)
		sealedEdit := [3]u8{3, 2, 1}

		id := c.message
		bytes: []u8
		if id == {} {
			id, bytes = outcomeTestSend(test, c.sealed ? .SealedDirect : .Room)
		} else {
			edit := outcomeTestDirectEdit(test, id, {0 = 0x33})
			routerTestSendSealed(
				&test.h,
				&test.transports[0],
				1,
				.ClientEditDirectMessage,
				edit,
			)
		}
		outcomeTestLose(test, outcomeTestTake(test))
		told := outcomeTestCollect(test)
		RouterChangeTestMessages_deinit(&told)
		lookups := outcomeTestBack(test)
		assert(len(lookups) == 1, fmt.tprintf("expected a lookup for %s", c.what))
		response: common.DatabaseQueryResponse
		if c.message != {} {
			changed := common.DatabaseMessageChangeResult {
				outcome = .Applied,
				senderId = 42,
				recipientId = 43,
				readerUserIds = slice.clone_to_dynamic([]int{42, 43}),
				editCount = 1,
				edit = {
					id = 9,
					clientMessageId = {0 = 0x33},
					timestamp = strings.clone("then"),
					sealed = slice.clone(sealedEdit[:]),
					signer = editSigner,
				},
				wraps = wraps(test, true),
			}
			response = databaseSuccess(changed)
		} else {
			kind := c.sealed ? OutcomeTestKind.SealedDirect : .Room
			response = outcomeTestStored(kind, id, bytes, editCount = 1)
			#partial switch &posted in response.result {
			case common.DatabasePostDirectMessageResult:
				posted.storedMessage.signer = signer
				posted.storedMessage.lastEdit.signer = editSigner
				delete(posted.storedMessage.lastEdit.content)
				posted.storedMessage.lastEdit.content = ""
				posted.storedMessage.lastEdit.sealed = slice.clone(sealedEdit[:])
				posted.wraps, posted.editWraps = wraps(test, false), wraps(test, true)
			case common.DatabasePostRoomChatMessageResult:
				posted.storedMessage.signer = signer
				posted.storedMessage.lastEdit.signer = editSigner
			}
		}
		outcomeTestAnswer(test, lookups[0].id, response)

		messages := outcomeTestCollect(test)
		defer RouterChangeTestMessages_deinit(&messages)
		announced := c.message == {} ? 6 : 3
		assert(
			len(messages) == announced,
			fmt.tprintf("expected %d for %s, got %v", announced, c.what, messages),
		)
		for message in messages {
			gotSigner, expectedSigner := common.MessageSigner{}, editSigner
			wrap, expectedWrap: []u8
			if c.sealed {
				expectedWrap = message.peerID == 3 ? nil : wrapOf(message.peerID, true)
			}
			#partial switch message.messageType {
			case .ServerSealedDirectMessage:
				payload: common.ServerSealedDirectMessagePayload
				assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the message")
				defer common.ServerSealedDirectMessagePayload_deinit(&payload)
				gotSigner, expectedSigner = payload.signer, signer
				wrap = slice.clone(payload.ownWrap, context.temp_allocator)
				expectedWrap = wrapOf(message.peerID, false)
			case .ServerChatMessage:
				payload: common.ServerChatMessagePayload
				assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the message")
				defer common.ServerChatMessagePayload_deinit(&payload)
				gotSigner, expectedSigner = payload.signer, signer
			case .ServerDirectMessageEdited:
				payload: common.ServerDirectMessageEditedPayload
				assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the edit")
				defer common.ServerDirectMessageEditedPayload_deinit(&payload)
				gotSigner = payload.edit.signer
				wrap = slice.clone(payload.edit.ownWrap, context.temp_allocator)
				assert(
					slice.equal(payload.edit.sealed, sealedEdit[:]),
					fmt.tprintf("expected the edit as it was sealed for %s", c.what),
				)
			case .ServerRoomMessageEdited:
				payload: common.ServerRoomMessageEditedPayload
				assert(cbor.unmarshal(message.payload, &payload) == nil, "expected the edit")
				defer common.ServerRoomMessageEditedPayload_deinit(&payload)
				gotSigner = payload.edit.signer
			case:
				assert(false, fmt.tprintf("expected no %v for %s", message.messageType, c.what))
			}
			assert(
				gotSigner == expectedSigner,
				fmt.tprintf("%s, peer %d: another signer", c.what, message.peerID),
			)
			assert(
				slice.equal(wrap, expectedWrap),
				fmt.tprintf(
					"%s, peer %d: expected its own part %v, got %v",
					c.what,
					message.peerID,
					expectedWrap,
					wrap,
				),
			)
		}
	}
}

// alice's plaintext edit of her direct message to bob; what the database says of it is stubbed.
@(private = "file")
outcomeTestDirectEdit :: proc(
	test: ^OutcomeTest,
	original, editID: common.ClientMessageID,
) -> common.ClientEditDirectMessagePayload {
	signature, ok := common.signDirectMessageEdit(
		{
			serverIdentityPublicKey = test.h.state.serverIdentityPublicKey,
			conversationID = 43,
			senderUserID = 42,
			original = original,
			edit = editID,
		},
		"edited",
		serverTestSigningKey(test.aliceKey),
	)
	assert(ok, "expected the edit to sign")
	return {
		peerUserId = 43,
		messageId = 700,
		originalClientMessageId = original,
		clientMessageId = editID,
		content = "edited",
		signature = signature,
		signer = serverTestSigner(test.aliceKey),
	}
}

// A delete without a signature that was not this account's to make, or that somebody else had made
// already: only who asked hears of it, nobody a second time, no file is touched, and the log names
// nobody for it. The one that was applied shows that the test looks in the right place.
@(test)
testRouterTellsNobodyOfADeleteThatChangedNothing :: proc(t: ^testing.T) {
	routerTestLock(t)
	for outcome in ([]common.MessageChangeOutcome{.NotFound, .Deleted, .Applied}) {
		test := outcomeTestBegin()
		defer outcomeTestEnd(test)
		routerTestSendSealed(
			&test.h,
			&test.transports[0],
			1,
			.ClientDeleteRoomMessage,
			common.ClientDeleteRoomMessagePayload {
				roomId = OUTCOME_TEST_ROOM,
				messageId = 700,
				originalClientMessageId = {0 = 0x11},
			},
		)
		outcomeTestLose(test, outcomeTestTake(test))
		outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE)
		lookups := outcomeTestBack(test)
		changed := common.DatabaseMessageChangeResult {
			outcome  = outcome,
			senderId = outcome == .NotFound ? 0 : 43,
		}
		if outcome == .Applied {
			changed.readerUserIds = slice.clone_to_dynamic([]int{43})
			changed.deletion.deletedAt = strings.clone("then")
		}
		storage := len(test.h.state.attachments.pending)
		read, write, pipeErr := os.pipe()
		assert(pipeErr == nil, fmt.tprintf("expected a pipe: %v", pipeErr))
		stdout := os.stdout
		os.stdout = write
		outcomeTestAnswer(test, lookups[0].id, databaseSuccess(changed))
		os.stdout = stdout
		os.close(write)
		log, readErr := os.read_entire_file(read, context.temp_allocator)
		os.close(read)
		assert(readErr == nil, fmt.tprintf("expected the log: %v", readErr))
		named := strings.contains(string(log), "[Admin] Message 700")
		assert(
			named == (outcome == .Applied) &&
			len(test.h.state.attachments.pending) == storage,
			fmt.tprintf("expected only an applied delete in the log (%v), got %s", outcome, log),
		)
		if outcome != .Applied {
			outcomeTestExpectTold(
				test,
				common.messageRefusal(
					outcome == .NotFound \
					? common.MESSAGE_NOT_FOUND_MESSAGE \
					: common.MESSAGE_ALREADY_DELETED_MESSAGE,
					700,
					context.temp_allocator,
				),
			)
			continue
		}
		messages := outcomeTestCollect(test)
		defer RouterChangeTestMessages_deinit(&messages)
		assert(
			len(messages) == 2 &&
			routerChangeTestCount(messages[:], 1, .ServerRoomMessageDeleted) == 1 &&
			routerChangeTestCount(messages[:], 2, .ServerRoomMessageDeleted) == 1,
			fmt.tprintf("expected the reader and the one who asked told, got %v", messages),
		)
	}
}

// The registration mode: everybody hears of it although the admin who set it may be gone. One that
// was not stored concerns only that admin.
@(test)
testRouterAnnouncesARegistrationModeItLostTheAnswerTo :: proc(t: ^testing.T) {
	routerTestLock(t)
	for senderLeft in ([]bool{false, true}) {
		for changed in ([]bool{false, true}) {
			test := outcomeTestBegin()
			defer outcomeTestEnd(test)
			routerTestSendSealed(
				&test.h,
				&test.transports[0],
				1,
				.ClientAdminSetRegistrationMode,
				common.ClientAdminSetRegistrationModePayload{mode = .InviteOnly},
			)
			outcomeTestLose(test, outcomeTestTake(test))
			outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE)
			if senderLeft {
				MainRouterState_handlePeerDisconnected(&test.h.pm, &test.h.state, 1)
				left := outcomeTestCollect(test)
				RouterChangeTestMessages_deinit(&left)
			}
			lookups := outcomeTestBack(test)
			outcomeTestExpectLookup(
				lookups,
				{kind = .RegistrationMode, actorUserId = 42, registrationMode = .InviteOnly},
			)
			outcomeTestAnswer(
				test,
				lookups[0].id,
				databaseSuccess(
					common.DatabaseRegistrationModeResult {
						allowed = true,
						changed = changed,
						mode = changed ? .InviteOnly : .Open,
					},
				),
			)
			if !changed {
				if senderLeft {
					routerTestExpectNoNetworkMessage(&test.h, "somebody heard of the old mode")
				} else {
					outcomeTestExpectTold(test, common.MESSAGE_CHANGE_NOT_STORED_MESSAGE)
				}
				continue
			}
			messages := outcomeTestCollect(test)
			defer RouterChangeTestMessages_deinit(&messages)
			told := senderLeft ? 0 : 1
			assert(
				len(messages) == 2 + 2 * told &&
				routerChangeTestCount(messages[:], 1, .ServerAdminActionResult) == told &&
				routerChangeTestCount(messages[:], 1, .ServerRegistrationMode) == told &&
				routerChangeTestCount(messages[:], 2, .ServerRegistrationMode) == 1 &&
				routerChangeTestCount(messages[:], 3, .ServerRegistrationMode) == 1,
				fmt.tprintf("expected everybody told of the new mode, got %v", messages),
			)
		}
	}
}

// What an outage left open is asked again after the next one, and a lookup PostgreSQL refuses
// leaves it to the sender, as before.
@(test)
testRouterLooksAgainWhenALookupIsLost :: proc(t: ^testing.T) {
	routerTestLock(t)
	test := outcomeTestBegin()
	defer outcomeTestEnd(test)
	id, bytes := outcomeTestSend(test, .Room)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
	for refusal in ([]string{DATABASE_ANSWER_LOST_MESSAGE, DATABASE_UNAVAILABLE_MESSAGE}) {
		lookups := outcomeTestBack(test)
		outcomeTestExpectLookup(lookups, outcomeTestPostLookup(.Room, id))
		outcomeTestConnection(test, false)
		outcomeTestAnswer(test, lookups[0].id, databaseErrorResponse(strings.clone(refusal)))
		routerTestExpectNoNetworkMessage(&test.h, "the sender was told again")
	}
	lookups := outcomeTestBack(test)
	outcomeTestExpectLookup(lookups, outcomeTestPostLookup(.Room, id))
	outcomeTestAnswer(test, lookups[0].id, outcomeTestStored(.Room, id, bytes))
	messages := outcomeTestCollect(test)
	defer RouterChangeTestMessages_deinit(&messages)
	outcomeTestExpectAnnounced(.Room, id, bytes, messages[:], {1, 2})

	id, _ = outcomeTestSend(test, .Direct, 9)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
	lookups = outcomeTestBack(test)
	outcomeTestAnswer(
		test,
		lookups[0].id,
		databaseErrorResponse(strings.clone("ERROR:  permission denied for table users\n")),
	)
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE, id)
	outcomeTestConnection(test, false)
	assert(len(outcomeTestBack(test)) == 0, "expected a refused lookup not asked again")
}

// The worker was started again, or the server stops, with messages on their way: whether they are
// stored is not known then either.
@(test)
testRouterWorkerRestartLeavesMessagesOpen :: proc(t: ^testing.T) {
	routerTestLock(t)
	test := outcomeTestBegin()
	defer outcomeTestEnd(test)
	first, _ := outcomeTestSend(test, .Direct, 1)
	outcomeTestTake(test)
	MainRouterState_failPendingDatabaseRequests(&test.h.pm, &test.h.state, "database restarted")
	outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, first)
	lookups := outcomeTestBack(test)
	outcomeTestExpectLookup(lookups, outcomeTestPostLookup(.Direct, first))
	// Again while it looks: the lookup is a request like any other.
	MainRouterState_failPendingDatabaseRequests(&test.h.pm, &test.h.state, "database restarted")
	routerTestExpectNoNetworkMessage(&test.h, "the sender was told again")
	outcomeTestExpectLookup(outcomeTestBack(test), outcomeTestPostLookup(.Direct, first))

	// Without the network service nobody is left to tell: clients read the history.
	outcomeTestSend(test, .Direct, 9)
	outcomeTestTake(test)
	MainRouterState_prepareForProcessStop(&test.h.pm, &test.h.state, .Network, "restarted")
	assert(len(test.h.state.unknownOutcomes) == 0, "expected what was open forgotten")
}

// A server that stops says what is true then: nobody will look any more, and the client finds the
// message in the history of its next session.
@(test)
testRouterThatStopsPromisesNothing :: proc(t: ^testing.T) {
	routerTestLock(t)
	test := outcomeTestBegin()
	defer outcomeTestEnd(test)
	test.h.pm.shouldShutdown = true
	stop :: proc(test: ^OutcomeTest) {
		outcomeTestTake(test)
		MainRouterState_failPendingDatabaseRequests(&test.h.pm, &test.h.state, "server stops")
	}
	id, _ := outcomeTestSend(test, .Room)
	stop(test)
	outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
	routerTestSendSealed(
		&test.h,
		&test.transports[0],
		1,
		.ClientDeleteRoomMessage,
		common.ClientDeleteRoomMessagePayload {
			roomId = OUTCOME_TEST_ROOM,
			messageId = 700,
			originalClientMessageId = {0 = 0x11},
		},
	)
	stop(test)
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_STOPPING_MESSAGE)
	// Past the limits a message is refused, with the same words.
	for len(test.h.state.unknownOutcomes) < UNKNOWN_OUTCOMES_MAX {
		append(&test.h.state.unknownOutcomes, PendingDBRequest{requestType = .PostChatMessage})
	}
	id, _ = outcomeTestSend(test, .Room)
	stop(test)
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_STOPPING_MESSAGE, id)
}

// How many the router keeps is bounded, for each account and altogether, lookups under way
// included. Past that the sender is told to check, and nobody is told that it will be looked up.
@(test)
testRouterUnknownOutcomesAreBounded :: proc(t: ^testing.T) {
	routerTestLock(t)
	test := outcomeTestBegin()
	defer outcomeTestEnd(test)
	state := &test.h.state
	for index in 0 ..< UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX {
		id, _ := outcomeTestSend(test, .Direct, u8(index * 20 + 1))
		outcomeTestLose(test, outcomeTestTake(test))
		outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, id)
	}
	over, _ := outcomeTestSend(test, .Direct, 200)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE, over)
	assert(
		len(state.unknownOutcomes) == UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX,
		fmt.tprintf("expected the account's share kept, got %d", len(state.unknownOutcomes)),
	)
	// Those being looked up still count.
	lookups := outcomeTestBack(test)
	assert(
		len(lookups) == UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX && len(state.unknownOutcomes) == 0,
		fmt.tprintf("expected each asked for, got %d", len(lookups)),
	)
	over, _ = outcomeTestSend(test, .Room)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE, over)
	// So does a restart of the worker: it says the same.
	over, _ = outcomeTestSend(test, .Room)
	outcomeTestTake(test)
	MainRouterState_failPendingDatabaseRequests(&test.h.pm, state, "database restarted")
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE, over)
	assert(
		len(state.unknownOutcomes) == UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX,
		"expected the lookups of the old worker kept",
	)

	// Everybody together: the others' come first here.
	clear(&state.unknownOutcomes)
	for index in 0 ..< UNKNOWN_OUTCOMES_MAX {
		append(
			&state.unknownOutcomes,
			PendingDBRequest{requestType = .PostChatMessage, requesterUserID = 1000 + index},
		)
	}
	over, _ = outcomeTestSend(test, .Room)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE, over)
	assert(
		len(state.unknownOutcomes) == UNKNOWN_OUTCOMES_MAX,
		fmt.tprintf("expected no more kept, got %d", len(state.unknownOutcomes)),
	)
	clear(&state.unknownOutcomes)
	over, _ = outcomeTestSend(test, .Room)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, over)
}

// Every other request is refused as before: nothing of it is looked up.
@(test)
testRouterLooksUpNothingElse :: proc(t: ^testing.T) {
	routerTestLock(t)
	test := outcomeTestBegin()
	defer outcomeTestEnd(test)
	alice := &test.transports[0]
	routerTestSendSealed(
		&test.h,
		alice,
		1,
		.ClientFetchRoomHistory,
		common.ClientFetchRoomHistoryPayload{roomId = OUTCOME_TEST_ROOM, limit = 10},
	)
	outcomeTestLose(test, outcomeTestTake(test))
	outcomeTestExpectTold(test, DATABASE_ANSWER_LOST_MESSAGE)
	// A message that never reached the database is known not to be stored.
	id, _ := outcomeTestSend(test, .Room)
	outcomeTestAnswer(
		test,
		outcomeTestTake(test),
		databaseErrorResponse(strings.clone(DATABASE_UNAVAILABLE_MESSAGE)),
	)
	outcomeTestExpectTold(test, DATABASE_UNAVAILABLE_MESSAGE, id)
	assert(len(outcomeTestBack(test)) == 0, "expected nothing looked up")
}
