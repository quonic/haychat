package client

import "../common"
import "./ui"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// Client tests for refusals that name the send they answer (protocol 42, #137,
// sent_messages.odin): the packet's ID reaches State, a refused message goes back to its own
// draft once, in order and with its files, and nothing else that is waiting for the server
// notices. Sealed room messages are in room_chains_test.odin, encrypted direct messages in
// direct_messages_e2ee_test.odin.

SENT_TEST_SERVER :: 987
SENT_TEST_SELF :: 70

// A ServerProtocolError as the network worker hands it on; the default ID is a refusal that
// names no message.
sentTestRefuse :: proc(
	state: ^State,
	serverID: int,
	reason: string,
	clientMessageID := common.ClientMessageID{},
) {
	event := ClientTransportRuntimeEvent {
		kind            = .ProtocolError,
		serverID        = serverID,
		message         = strings.clone(reason),
		clientMessageID = clientMessageID,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// A finished upload to the room (or, with roomID 0, to the conversation with peerUserID).
sentTestUpload :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	fill: u8,
	name: string,
	encrypted: bool,
) -> common.AttachmentBlobID {
	upload := UploadedAttachment {
		serverID        = serverID,
		roomID          = roomID,
		recipientUserID = peerUserID,
		encrypted       = encrypted,
		fileSize        = 1000,
		storedSize      = 1000,
		name            = strings.clone(name),
		mediaType       = strings.clone("text/plain"),
		path            = fmt.aprintf("/nowhere/%s", name),
	}
	upload.blobId[0] = fill
	upload.sha256[0] = fill
	upload.key[0] = fill
	if layout, ok := common.attachmentEncryptedLayout(upload.fileSize); ok && encrypted {
		upload.storedSize = layout.storedSize
	}
	append(&state.attachmentUploads, upload)
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		state.serverConnections[index].attachmentLimits.enabled = true
	}
	return upload.blobId
}

@(private = "file")
sentTestChip :: proc(state: ^State, blobId: common.AttachmentBlobID, name: string) {
	append(
		&state.composerFiles,
		ComposerFile {
			serverID = SENT_TEST_SERVER,
			roomID = common.GENERAL_ROOM_ID,
			name = strings.clone(name),
			fileSize = 1000,
			bytes = 1000,
			total = 1000,
			status = .Ready,
			blobId = blobId,
			hasBlobId = true,
		},
	)
}

// Sends text (and the draft's chips) to #general and returns the ID it went out with.
@(private = "file")
sentTestSend :: proc(state: ^State, text: string) -> common.ClientMessageID {
	testSetDraft(State_selectedRoomDraft(state), text)
	sent := State_composerSend(state, SENT_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		sent && len(State_selectedRoomDraft(state)) == 0,
		fmt.tprintf("expected %q sent, got %q", text, state.chat_status_message),
	)
	return roomChatSendBridgeTestSend.clientMessageID
}

@(private = "file")
sentTestDraft :: proc(state: ^State) -> string {
	return string(State_selectedRoomDraft(state)[:])
}

@(test)
testReturnedTextsStayInOrderInFrontOfTheDraft :: proc(t: ^testing.T) {
	_ = t
	draft: [dynamic]u8
	defer delete(draft)
	returned: DraftReturned
	expect :: proc(draft: [dynamic]u8, expected: string) {
		assert(
			string(draft[:]) == expected,
			fmt.tprintf("expected the draft %q, got %q", expected, string(draft[:])),
		)
	}
	append(&draft, "typed")
	draftReturnTexts(&draft, &returned, {"one"})
	expect(draft, "one\ntyped")
	// The next one goes after the first; a message of only files adds no line.
	draftReturnTexts(&draft, &returned, {"two\nlines", "", "three"})
	expect(draft, "one\ntwo\nlines\nthree\ntyped")
	// The user goes on typing behind them.
	append(&draft, " more")
	draftReturnTexts(&draft, &returned, {"four"})
	expect(draft, "one\ntwo\nlines\nthree\nfour\ntyped more")
	// The user changed what came back: the next one goes in front of all of it.
	draft[0] = 'O'
	draftReturnTexts(&draft, &returned, {"five"})
	expect(draft, "five\nOne\ntwo\nlines\nthree\nfour\ntyped more")
	// The draft was sent: nothing of it is left to keep in front.
	clear(&draft)
	draftReturnTexts(&draft, &returned, {"six"})
	expect(draft, "six")
	// Text typed onto a returned line makes it the user's.
	append(&draft, "!")
	draftReturnTexts(&draft, &returned, {"seven"})
	expect(draft, "seven\nsix!")
	draftReturnTexts(&draft, &returned, {""})
	expect(draft, "seven\nsix!")
	free_all(context.temp_allocator)
}

// The caret stays with the text the user is typing, however many messages came back to the front
// of the draft before the composer is drawn again.
@(test)
testReturnedTextsMoveTheCaretWithTheTypedText :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	state := testUpdateStateForServer(testDirectServer(SENT_TEST_SERVER))
	defer State_deinit(&state)
	roomID, inputID := common.GENERAL_ROOM_ID, ui.ID(7)
	ctx := new(ui.Context, context.temp_allocator)
	returnText :: proc(state: ^State, texts: ..string) {
		messages := make([]ReturnedMessage, len(texts), context.temp_allocator)
		for text, index in texts {
			messages[index].content = text
		}
		State_returnToDraft(state, SENT_TEST_SERVER, common.GENERAL_ROOM_ID, 0, messages)
	}
	expect :: proc(state: ^State, ctx: ^ui.Context, inputID: ui.ID, before, after: string) {
		draft, _ := State_draftWithReturned(state, SENT_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
		viewComposerReturnedText(
			state,
			ctx,
			inputID,
			SENT_TEST_SERVER,
			common.GENERAL_ROOM_ID,
			0,
		)
		text := string(draft[:])
		assert(
			ctx.edit.caret <= len(text) &&
			text[:ctx.edit.caret] == before &&
			text[ctx.edit.caret:] == after &&
			ctx.edit.anchor == ctx.edit.caret,
			fmt.tprintf("expected %q|%q, got %d in %q", before, after, ctx.edit.caret, text),
		)
	}
	draft, _ := State_draftWithReturned(&state, SENT_TEST_SERVER, roomID, 0)
	testSetDraft(draft, "typed")
	ctx.editOwner = inputID
	ctx.edit.caret, ctx.edit.anchor = 3, 3
	returnText(&state, "one")
	returnText(&state, "two", "three")
	expect(&state, ctx, inputID, "one\ntwo\nthree\ntyp", "ed")
	// Nothing new: the caret is not moved twice.
	expect(&state, ctx, inputID, "one\ntwo\nthree\ntyp", "ed")
	returnText(&state, "four")
	expect(&state, ctx, inputID, "one\ntwo\nthree\nfour\ntyp", "ed")
	// A caret the user put into the returned text stays there.
	ctx.edit.caret, ctx.edit.anchor = 2, 2
	returnText(&state, "five")
	expect(&state, ctx, inputID, "on", "e\ntwo\nthree\nfour\nfive\ntyped")
	// Also at the end of that text, in front of the line break that belongs to it.
	ctx.edit.caret = len("one\ntwo\nthree\nfour\nfive")
	ctx.edit.anchor = ctx.edit.caret
	returnText(&state, "again")
	expect(&state, ctx, inputID, "one\ntwo\nthree\nfour\nfive", "\nagain\ntyped")
	// An empty draft: the user goes on after what came back.
	draft, _ = State_draftWithReturned(&state, SENT_TEST_SERVER, roomID, 0)
	clear(draft)
	ctx.edit.caret, ctx.edit.anchor = 0, 0
	returnText(&state, "six")
	expect(&state, ctx, inputID, "six", "")
	// Another input has the caret: it is not this draft's to move.
	ctx.editOwner = ui.ID(8)
	returnText(&state, "seven")
	expect(&state, ctx, inputID, "six", "\nseven")
}

@(test)
testProtocolErrorsCarryTheRefusedSend :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	transport := testAdminTransport(SENT_TEST_SERVER)
	defer ClientServerTransport_deinit(&transport)
	refused := testMessageClientID(3, 9)
	event := testAdminTranslate(
		&transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse{message = "Not a room member", clientMessageId = refused},
	)
	assert(
		event.kind == .ProtocolError &&
		event.serverID == SENT_TEST_SERVER &&
		event.message == "Not a room member" &&
		event.clientMessageID == refused,
		fmt.tprintf("expected the refusal to name its message, got %v", event),
	)
	ClientTransportRuntimeEvent_deinit(&event)
	unnamed := testAdminTranslate(
		&transport,
		.ServerProtocolError,
		common.ProtocolErrorResponse{message = "Room not found"},
	)
	assert(
		unnamed.message == "Room not found" &&
		!common.clientMessageIDIsSet(unnamed.clientMessageID),
		fmt.tprintf("expected a refusal that names no message, got %v", unnamed),
	)
	ClientTransportRuntimeEvent_deinit(&unnamed)
}

// Three signed room messages in flight, two of them refused: each goes back once, in order,
// with its files, and the third, and a history fetch, wait on undisturbed.
@(test)
testRefusedRoomMessagesReturnToTheDraftAlone :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&roomChatSendBridgeTestMutex)
	defer sync.mutex_unlock(&roomChatSendBridgeTestMutex)
	defer free_all(context.temp_allocator)
	server := testDirectServer(SENT_TEST_SERVER)
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	testPrepareRoomSend(&state, SENT_TEST_SERVER, SENT_TEST_SELF)
	roomChatSendBridgeTestReturnValue = true
	roomChatSendBridge = roomChatSendBridgeTestStub
	defer {
		roomChatSendBridge = ClientServerTransport_sendRoomChatMessage
		delete(roomChatSendBridgeTestContent)
		roomChatSendBridgeTestContent = ""
	}

	report := sentTestUpload(
		&state,
		SENT_TEST_SERVER,
		common.GENERAL_ROOM_ID,
		0,
		0x11,
		"report.txt",
		false,
	)
	sentTestChip(&state, report, "report.txt")
	first := sentTestSend(&state, "first")
	second := sentTestSend(&state, "second")
	third := sentTestSend(&state, "third")
	assert(
		len(state.sentMessages) == 3 && len(state.composerFiles) == 0,
		"expected three messages in flight and no chip left",
	)
	testSetDraft(State_selectedRoomDraft(&state), "typing")
	roomCache := ServerRoomCache_roomCache(
		State_serverRoomCache(&state, SENT_TEST_SERVER),
		common.GENERAL_ROOM_ID,
	)
	roomCache.isLoadingHistory = true

	// Another server naming the same ID says nothing about this one's message.
	other := SENT_TEST_SERVER + 1
	sentTestRefuse(&state, other, "Not a room member", first)
	State_sentMessageEchoed(&state, other, second)
	assert(
		len(state.sentMessages) == 3 &&
		sentTestDraft(&state) == "typing" &&
		roomCache.isLoadingHistory,
		"expected another server's refusal and echo to change nothing",
	)

	reason := common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE
	sentTestRefuse(&state, SENT_TEST_SERVER, reason, first)
	chips := State_composerFiles(&state, SENT_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		sentTestDraft(&state) == "first\ntyping" &&
		len(chips) == 1 &&
		chips[0].status == .Ready &&
		chips[0].blobId == report &&
		chips[0].name == "report.txt" &&
		chips[0].fileSize == 1000 &&
		!chips[0].encrypted,
		fmt.tprintf("expected the first back, got %q with %v", sentTestDraft(&state), chips),
	)
	assert(
		state.chat_status_message == reason &&
		len(state.sentMessages) == 2 &&
		roomCache.isLoadingHistory,
		"expected the reason shown, two messages in flight and the history fetch still running",
	)
	// The same refusal again finds nothing in flight.
	sentTestRefuse(&state, SENT_TEST_SERVER, reason, first)
	assert(
		sentTestDraft(&state) == "first\ntyping" && len(state.composerFiles) == 1,
		"expected a message to come back only once",
	)
	sentTestRefuse(&state, SENT_TEST_SERVER, "Not a room member", third)
	assert(
		sentTestDraft(&state) == "first\nthird\ntyping" && len(state.sentMessages) == 1,
		fmt.tprintf("expected the third after the first, got %q", sentTestDraft(&state)),
	)

	// The second is stored: its echo ends its flight, and a late refusal changes nothing.
	echo := ClientTransportRuntimeEvent {
		kind            = .RoomChatReceived,
		serverID        = SENT_TEST_SERVER,
		roomID          = common.GENERAL_ROOM_ID,
		senderID        = SENT_TEST_SELF,
		messageID       = 9,
		message         = strings.clone("second"),
		clientMessageID = second,
	}
	State_applyRuntimeEvent(&state, &echo)
	ClientTransportRuntimeEvent_deinit(&echo)
	assert(len(state.sentMessages) == 0, "expected the echo to end the message's flight")

	// The returned draft sends again with the returned file.
	draftText := strings.clone(sentTestDraft(&state), context.temp_allocator)
	sentTestSend(&state, draftText)
	assert(
		roomChatSendBridgeTestContent == "first\nthird\ntyping" &&
		len(state.sentMessages) == 1 &&
		len(state.sentMessages[0].files) == 1 &&
		len(state.composerFiles) == 0,
		"expected the draft sent with the returned file",
	)

	// A refusal that names nothing keeps its old meaning: the fetch it may answer is over, and
	// no message comes back.
	sentTestRefuse(&state, SENT_TEST_SERVER, "Not a room member")
	roomCache = ServerRoomCache_roomCache(
		State_serverRoomCache(&state, SENT_TEST_SERVER),
		common.GENERAL_ROOM_ID,
	)
	assert(
		!roomCache.isLoadingHistory && sentTestDraft(&state) == "" && len(state.sentMessages) == 1,
		"expected an unnamed refusal to end the fetch and return nothing",
	)

	// An admin removed the file while the message was in flight: its chip comes back failed.
	State_attachmentRemoved(
		&state,
		SENT_TEST_SERVER,
		{
			blobId = report,
			roomId = common.GENERAL_ROOM_ID,
			senderId = SENT_TEST_SELF,
			kind = .Admin,
		},
	)
	again := state.sentMessages[0].clientMessageID
	sentTestRefuse(&state, SENT_TEST_SERVER, common.ATTACHMENT_BIND_REFUSED_MESSAGE, again)
	chips = State_composerFiles(&state, SENT_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		len(chips) == 1 &&
		chips[0].status == .Failed &&
		chips[0].name == "report.txt" &&
		chips[0].error == ATTACHMENT_RETURNED_GONE_TEXT,
		fmt.tprintf("expected the removed file back as a failed chip, got %v", chips),
	)

	// What is in flight when the connection ends may be stored: it is dropped.
	State_composerRemoveFile(&state, SENT_TEST_SERVER, common.GENERAL_ROOM_ID, 0, 0)
	lost := sentTestSend(&state, "lost")
	State_sentMessagesReset(&state, SENT_TEST_SERVER + 1)
	assert(len(state.sentMessages) == 1, "expected another server's connection not to matter")
	State_connectionLostForTest(&state)
	sentTestRefuse(&state, SENT_TEST_SERVER, "Not a room member", lost)
	assert(
		len(state.sentMessages) == 0 && sentTestDraft(&state) == "",
		"expected nothing in flight after the connection was lost",
	)
}

@(private = "file")
State_connectionLostForTest :: proc(state: ^State) {
	event := ClientTransportRuntimeEvent {
		kind      = .Disconnected,
		serverID  = SENT_TEST_SERVER,
		message   = strings.clone("connection lost"),
		retryable = true,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}
