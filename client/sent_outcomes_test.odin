package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// Client tests for messages whose answer never came (#329, sent_outcomes.odin): one the server
// does not know about yet stays in flight and out of the draft, and one whose connection ended is
// looked for in the history, page by page, and comes back only when it is not there. Sealed room
// messages are in room_chains_test.odin; dev/database-proof.sh has the server's side.

OUTCOME_TEST_SERVER :: 9871
OUTCOME_TEST_SELF :: 70
OUTCOME_TEST_PEER :: 71
OUTCOME_TEST_ROOM :: common.GENERAL_ROOM_ID

OutcomeTestAsked :: struct {
	kind:       common.ReadMarkerKind,
	id, before: int,
}

@(private = "file")
outcomeTestMutex: sync.Mutex
// The history pages asked of OUTCOME_TEST_SERVER.
@(private = "file")
outcomeTestAsked: [dynamic; 32]OutcomeTestAsked

// Other tests run beside these: their requests go where they always go.
@(private = "file")
outcomeTestBridge :: proc(
	transport: ^ClientServerTransport,
	kind: common.ReadMarkerKind,
	id, beforeMessageID: int,
	omitSealed: bool,
) -> bool {
	if transport.serverID != OUTCOME_TEST_SERVER {
		return ClientServerTransport_requestHistory(
			transport,
			kind,
			id,
			beforeMessageID,
			omitSealed,
		)
	}
	append(&outcomeTestAsked, OutcomeTestAsked{kind, id, beforeMessageID})
	return true
}

// A connected account that is in #general, with nothing asked for yet.
@(private = "file")
outcomeTestBegin :: proc(t: ^testing.T) -> ^State {
	testHoldLock(t, &outcomeTestMutex, outcomeTestRestore)
	historyRequestBridge = outcomeTestBridge
	state := new(State)
	state^ = testUpdateStateForServer(testDirectServer(OUTCOME_TEST_SERVER))
	clear(State_selectedRoomDraft(state))
	testApplyConnected(state, OUTCOME_TEST_SERVER, OUTCOME_TEST_SELF)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	ServerRoomCache_roomCache(
		State_serverRoomCache(state, OUTCOME_TEST_SERVER),
		OUTCOME_TEST_ROOM,
	).isLoadingHistory = false
	clear(&outcomeTestAsked)
	return state
}

@(private = "file")
outcomeTestEnd :: proc(state: ^State) {
	State_deinit(state)
	free(state)
	free_all(context.temp_allocator)
}

@(private = "file")
outcomeTestRestore :: proc() {
	clear(&outcomeTestAsked)
	historyRequestBridge = ClientServerTransport_requestHistory
}

// The pages asked for since the last call.
@(private = "file")
outcomeTestExpectAsked :: proc(expected: ..OutcomeTestAsked, loc := #caller_location) {
	same := len(outcomeTestAsked) == len(expected)
	for asked, index in outcomeTestAsked {
		same &&= index < len(expected) && asked == expected[index]
	}
	assert(
		same,
		fmt.tprintf("expected the pages %v asked for, got %v", expected, outcomeTestAsked[:]),
		loc,
	)
	clear(&outcomeTestAsked)
}

// The server's list of rooms. What else the client asks for then goes to a transport that is not
// connected, which the chat status says.
@(private = "file")
outcomeTestRooms :: proc(state: ^State, roomIDs: ..int) {
	rooms := make([]common.RoomSummary, len(roomIDs), context.temp_allocator)
	for roomID, index in roomIDs {
		rooms[index] = {
			id = roomID,
		}
	}
	testApplyNamedRooms(state, OUTCOME_TEST_SERVER, ..rooms)
	State_clearChatStatus(state)
}

@(private = "file")
outcomeTestID :: proc(fill: u8) -> common.ClientMessageID {
	return {0 = fill, 1 = 0xAB}
}

// A message in flight to #general, or with peerUserID to that conversation.
@(private = "file")
outcomeTestSend :: proc(
	state: ^State,
	fill: u8,
	text: string,
	peerUserID := 0,
	blobIds: []common.AttachmentBlobID = nil,
) -> common.ClientMessageID {
	id := outcomeTestID(fill)
	roomID := peerUserID > 0 ? 0 : OUTCOME_TEST_ROOM
	State_noteSentMessage(
		state,
		OUTCOME_TEST_SERVER,
		roomID,
		peerUserID,
		id,
		text,
		blobIds,
	)
	return id
}

@(private = "file")
OutcomeTestOwn :: struct {
	messageID: int,
	fill:      u8, // outcomeTestID
	deleted:   bool,
}

// A page of #general with the messages lowest to highest, others' but for own.
@(private = "file")
outcomeTestPage :: proc(
	state: ^State,
	lowest, highest: int,
	hasOlder: bool,
	own: ..OutcomeTestOwn,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .RoomHistoryReceived,
		serverID = OUTCOME_TEST_SERVER,
		roomID   = OUTCOME_TEST_ROOM,
		hasOlder = hasOlder,
	}
	for id in lowest ..= highest {
		message := common.StoredChatMessage {
			id              = id,
			senderId        = OUTCOME_TEST_PEER,
			senderNickname  = strings.clone("peer"),
			roomId          = OUTCOME_TEST_ROOM,
			timestamp       = strings.clone("t"),
			content         = strings.clone("text"),
			// Somebody else may use the same client message ID.
			clientMessageId = outcomeTestID(1),
		}
		for mine in own {
			if mine.messageID == id {
				message.senderId = OUTCOME_TEST_SELF
				message.clientMessageId = outcomeTestID(mine.fill)
				message.deleted = mine.deleted
			}
		}
		append(&event.messages, message)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
outcomeTestDraft :: proc(state: ^State, peerUserID := 0) -> string {
	roomID := peerUserID > 0 ? 0 : OUTCOME_TEST_ROOM
	draft, _ := State_draftWithReturned(state, OUTCOME_TEST_SERVER, roomID, peerUserID)
	return string(draft[:])
}

@(private = "file")
outcomeTestExpect :: proc(
	state: ^State,
	inFlight: int,
	draft, status: string,
	peerUserID := 0,
	loc := #caller_location,
) {
	roomID := peerUserID > 0 ? 0 : OUTCOME_TEST_ROOM
	open := State_messagesInFlight(state, OUTCOME_TEST_SERVER, roomID, peerUserID)
	text := outcomeTestDraft(state, peerUserID)
	assert(
		open == inFlight && text == draft && state.chat_status_message == status,
		fmt.tprintf(
			"expected %d in flight, the draft %q and the status %q, got %d, %q and %q",
			inFlight,
			draft,
			status,
			open,
			text,
			state.chat_status_message,
		),
		loc,
	)
}

// The session ends and the next one begins; nothing was listed in it yet.
@(private = "file")
outcomeTestReconnect :: proc(state: ^State) {
	testApplyDisconnected(state, OUTCOME_TEST_SERVER)
	testApplyConnected(state, OUTCOME_TEST_SERVER, OUTCOME_TEST_SELF)
	clear(&outcomeTestAsked)
	State_clearChatStatus(state)
}

@(private = "file")
OUTCOME_NEWEST :: OutcomeTestAsked{.Room, OUTCOME_TEST_ROOM, 0}

// "Not known yet" gives nothing back and offers nothing again. What the server finds out does.
@(test)
testUnknownOutcomeStaysOutOfTheDraft :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	file := sentTestUpload(state, OUTCOME_TEST_SERVER, OUTCOME_TEST_ROOM, 0, 9, "a.txt", false)
	first := outcomeTestSend(state, 1, "first", blobIds = {file})
	second := outcomeTestSend(state, 2, "second")
	testSetDraft(State_selectedRoomDraft(state), "typing")

	unknown :: common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE
	sentTestRefuse(state, OUTCOME_TEST_SERVER, unknown, first)
	outcomeTestExpect(state, 2, "typing", unknown)
	assert(len(state.composerFiles) == 0, "expected no chip for a file that may be bound")
	// The next message is not held up, and its answer says nothing about the first one.
	sentTestRefuse(state, OUTCOME_TEST_SERVER, "Not a room member", second)
	outcomeTestExpect(state, 1, "second\ntyping", "Not a room member")

	// Not stored: back once, with its file, however often the server says so.
	notStored :: common.MESSAGE_NOT_STORED_MESSAGE
	sentTestRefuse(state, OUTCOME_TEST_SERVER, notStored, first)
	outcomeTestExpect(state, 0, "second\nfirst\ntyping", notStored)
	chips := State_composerFiles(state, OUTCOME_TEST_SERVER, OUTCOME_TEST_ROOM, 0)
	assert(
		len(chips) == 1 && chips[0].blobId == file && chips[0].status == .Ready,
		fmt.tprintf("expected the file back, got %v", chips),
	)
	State_clearChatStatus(state)
	sentTestRefuse(state, OUTCOME_TEST_SERVER, notStored, first)
	sentTestRefuse(state, OUTCOME_TEST_SERVER, unknown, first)
	outcomeTestExpect(state, 0, "second\nfirst\ntyping", "")

	// Stored: the echo ends it, and the status no longer says that nobody knows.
	third := outcomeTestSend(state, 3, "third")
	sentTestRefuse(state, OUTCOME_TEST_SERVER, unknown, third)
	outcomeTestExpect(state, 1, "second\nfirst\ntyping", unknown)
	State_sentMessageEchoed(state, OUTCOME_TEST_SERVER, third)
	outcomeTestExpect(state, 0, "second\nfirst\ntyping", "")

	// Stored and deleted before anybody heard of it: gone, with its file.
	State_composerRemoveFile(state, OUTCOME_TEST_SERVER, OUTCOME_TEST_ROOM, 0, 0)
	gone := sentTestUpload(state, OUTCOME_TEST_SERVER, OUTCOME_TEST_ROOM, 0, 8, "b.txt", false)
	fourth := outcomeTestSend(state, 4, "fourth", blobIds = {gone})
	sentTestRefuse(state, OUTCOME_TEST_SERVER, unknown, fourth)
	deleted :: common.MESSAGE_ALREADY_DELETED_MESSAGE
	sentTestRefuse(state, OUTCOME_TEST_SERVER, deleted, fourth)
	outcomeTestExpect(state, 0, "second\nfirst\ntyping", deleted)
	assert(
		State_findUploadedAttachment(state, OUTCOME_TEST_SERVER, gone) == nil &&
		len(state.composerFiles) == 0,
		"expected the deleted message's file forgotten",
	)
	outcomeTestExpectAsked()
}

// The connection ends before the answer: the newest page says which message is stored. The other
// ones come back in order, with their files.
@(test)
testMessagesInFlightAreLookedForAfterAReconnect :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	server := OUTCOME_TEST_SERVER
	bound := sentTestUpload(state, server, OUTCOME_TEST_ROOM, 0, 9, "bound.txt", false)
	kept := sentTestUpload(state, server, OUTCOME_TEST_ROOM, 0, 8, "kept.txt", false)
	outcomeTestSend(state, 1, "lost one", blobIds = {kept})
	outcomeTestSend(state, 2, "stored", blobIds = {bound})
	outcomeTestSend(state, 3, "lost two")
	outcomeTestSend(state, 4, "deleted")
	sentTestRefuse(state, server, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, outcomeTestID(2))

	testApplyDisconnected(state, server)
	assert(
		State_messagesInFlight(state, server, OUTCOME_TEST_ROOM, 0) == 4 &&
		outcomeTestDraft(state) == "",
		"expected nothing back before the history was read",
	)
	testApplyConnected(state, server, OUTCOME_TEST_SELF)
	outcomeTestExpectAsked()
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	// Listed again before the page arrives: it is asked for once.
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked()
	outcomeTestPage(state, 1, 5, false, {3, 2, false}, {5, 4, true})
	outcomeTestExpect(
		state,
		0,
		"lost one\nlost two",
		common.MESSAGE_NOT_STORED_MESSAGE,
	)
	chips := State_composerFiles(state, server, OUTCOME_TEST_ROOM, 0)
	assert(
		len(chips) == 1 && chips[0].blobId == kept && chips[0].status == .Ready,
		fmt.tprintf("expected the lost message's file back, got %v", chips),
	)
	assert(
		State_findUploadedAttachment(state, server, bound) == nil,
		"expected the stored message's upload forgotten",
	)
	outcomeTestExpectAsked()
	// The next session has nothing to find out.
	outcomeTestReconnect(state)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	outcomeTestPage(state, 1, 5, false)
	outcomeTestExpect(state, 0, "lost one\nlost two", "")
}

// Much was written meanwhile: older pages are asked for down to what the client had seen when it
// sent the message, and no further.
@(test)
testTheSearchForAMessageEndsWhereItMustBe :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	outcomeTestPage(state, 90, 100, true)
	outcomeTestSend(state, 1, "stored")
	outcomeTestSend(state, 2, "lost")
	outcomeTestReconnect(state)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	outcomeTestPage(state, 201, 250, true)
	outcomeTestExpect(state, 2, "", "")
	outcomeTestExpectAsked({.Room, OUTCOME_TEST_ROOM, 201})
	outcomeTestPage(state, 151, 200, true, {160, 1, false})
	outcomeTestExpect(state, 1, "", "")
	outcomeTestExpectAsked({.Room, OUTCOME_TEST_ROOM, 151})
	// 101 is the first one it could be: the page ends just in front of it.
	outcomeTestPage(state, 101, 150, true)
	outcomeTestExpect(state, 1, "", "")
	outcomeTestExpectAsked({.Room, OUTCOME_TEST_ROOM, 101})
	outcomeTestPage(state, 51, 100, true)
	outcomeTestExpect(state, 0, "lost", common.MESSAGE_NOT_STORED_MESSAGE)
	outcomeTestExpectAsked()
}

// A page that does not answer what was asked proves nothing, and neither does one with a gap
// above it.
@(test)
testAnotherPageDoesNotSettleAMessage :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	outcomeTestPage(state, 60, 100, true)
	outcomeTestSend(state, 1, "stored")
	outcomeTestReconnect(state)
	// The user asks for an older page before the list of rooms is here.
	State_loadOlderRoomHistory(state)
	outcomeTestExpectAsked({.Room, OUTCOME_TEST_ROOM, 60})
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked()
	// It ends below what the client had seen, but nothing is known of the messages above it.
	outcomeTestPage(state, 10, 59, true)
	outcomeTestExpect(state, 1, "", "")
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	// An older page arrives in the newest one's place.
	outcomeTestPage(state, 10, 59, true)
	outcomeTestExpect(state, 1, "", "")
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	outcomeTestPage(state, 71, 120, true, {110, 1, false})
	outcomeTestExpect(state, 0, "", "")
	outcomeTestExpectAsked()
}

// The client does not read a whole room for one message: after some pages it says that it does
// not know. What the user scrolls to meanwhile is not the search's and does not end it early.
@(test)
testTheSearchForAMessageIsBounded :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	outcomeTestSend(state, 1, "lost")
	outcomeTestReconnect(state)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	before := 0
	for page in 1 ..= SENT_OUTCOME_PAGES_MAX {
		outcomeTestExpectAsked({.Room, OUTCOME_TEST_ROOM, before})
		State_sentMessagesPage(
			state,
			OUTCOME_TEST_SERVER,
			OUTCOME_TEST_ROOM,
			0,
			60,
			100,
			{{messageID = 50 + page}},
			true,
		)
		outcomeTestExpect(state, 1, "", "")
		lowest := 1000 - page * 3
		outcomeTestPage(state, lowest, lowest + 2, true)
		before = lowest
	}
	outcomeTestExpect(state, 0, "lost", SENT_OUTCOME_UNKNOWN_TEXT)
	outcomeTestExpectAsked()
}

// A direct conversation is looked at once the list of them is here, also when it is not open and
// although a message in it does not clear the chat status as one in a room does.
@(test)
testDirectMessagesInFlightAreLookedForToo :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	server, peer := OUTCOME_TEST_SERVER, OUTCOME_TEST_PEER
	unknown :: common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE
	outcomeTestSend(state, 1, "to the peer", peer)
	sentTestRefuse(state, server, unknown, outcomeTestID(1))
	outcomeTestExpect(state, 1, "", unknown, peer)
	State_sentMessageEchoed(state, server, outcomeTestID(1))
	outcomeTestExpect(state, 0, "", "", peer)

	outcomeTestSend(state, 2, "lost", peer)
	outcomeTestReconnect(state)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked(OUTCOME_NEWEST) // For the selected room, as always
	testApplyConversations(state, server)
	outcomeTestExpectAsked({.Direct, peer, 0})
	testApplyDirectHistory(state, server, OUTCOME_TEST_SELF, peer, false, 1, 2, 3)
	outcomeTestExpect(state, 0, "lost", common.MESSAGE_NOT_STORED_MESSAGE, peer)

	// One that is there: the page's own message 4 gets its client message ID.
	clear(State_selectedRoomDraft(state))
	State_clearChatStatus(state)
	outcomeTestSend(state, 4, "stored", peer)
	outcomeTestReconnect(state)
	testApplyConversations(state, server)
	outcomeTestExpectAsked({.Direct, peer, 0})
	event := ClientTransportRuntimeEvent {
		kind       = .DirectHistoryReceived,
		serverID   = server,
		peerUserID = peer,
	}
	append(
		&event.directMessages,
		common.StoredDirectMessage {
			id = 4,
			senderId = OUTCOME_TEST_SELF,
			recipientId = peer,
			content = strings.clone("stored"),
			clientMessageId = outcomeTestID(4),
		},
	)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	outcomeTestExpect(state, 0, "lost", "", peer)
}

// What nobody can be told any more is dropped with its uploads, and a refused fetch is made again
// after the next list.
@(test)
testMessagesInFlightGoWithTheirRoomOrServer :: proc(t: ^testing.T) {
	state := outcomeTestBegin(t)
	defer outcomeTestEnd(state)
	server := OUTCOME_TEST_SERVER
	file := sentTestUpload(state, server, OUTCOME_TEST_ROOM, 0, 9, "a.txt", false)
	outcomeTestSend(state, 1, "refused fetch", blobIds = {file})
	outcomeTestReconnect(state)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	state.selected_channel_id = 0 // Another room is open: only this one's fetch is stuck.
	sentTestRefuse(state, server, "The server cannot reach its database right now")
	outcomeTestRooms(state, OUTCOME_TEST_ROOM)
	outcomeTestExpectAsked(OUTCOME_NEWEST)
	assert(
		State_messagesInFlight(state, server, OUTCOME_TEST_ROOM, 0) == 1,
		"expected the message still looked for",
	)

	outcomeTestReconnect(state)
	outcomeTestRooms(state, OUTCOME_TEST_ROOM + 1)
	assert(
		len(state.sentMessages) == 0 &&
		State_findUploadedAttachment(state, server, file) == nil,
		"expected the message to a room that is gone dropped with its upload",
	)

	file = sentTestUpload(state, server, 0, OUTCOME_TEST_PEER, 8, "b.txt", false)
	outcomeTestSend(state, 2, "server removed", OUTCOME_TEST_PEER, {file})
	State_sentMessagesReset(state, server, removed = true)
	assert(
		len(state.sentMessages) == 0 &&
		State_findUploadedAttachment(state, server, file) == nil,
		"expected everything dropped with the server",
	)
}
