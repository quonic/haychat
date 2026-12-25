package client

import "../common"
import "ui"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// Client tests for message reports (#267): what can be reported and what goes out, every verdict
// a handler's client can come to and that nothing unverified is ever shown, the pages and the
// open count as reports come and go, who gets them, the dialog, the Reports page and the
// harness. Sealed messages are reported end to end in room_chains_test.odin (rooms) and
// direct_messages_e2ee_test.odin (direct messages), with the helpers at the top of this file.

MESSAGE_REPORT_TEST_SERVER :: 1471
MESSAGE_REPORT_TEST_SELF :: 60
MESSAGE_REPORT_TEST_PEER :: 61
MESSAGE_REPORT_TEST_OTHER :: 62

messageReportBridgeTestMutex: sync.Mutex

// The server whose requests are recorded, and what was sent to it. Every session asks for its
// open count, in tests that run at the same time too, so the bridge answers one server only.
// Guarded by messageReportBridgeTestMutex.
@(private = "file")
messageReportTestServer: int
messageReportTestSends: [dynamic]MessageReportSend

@(private = "file")
messageReportTestBridge :: proc(
	transport: ^ClientServerTransport,
	send: MessageReportSend,
) -> bool {
	if transport.serverID != messageReportTestServer {
		return false
	}
	copied := send
	copied.report.reason = strings.clone(send.report.reason, context.temp_allocator)
	copied.report.content = strings.clone(send.report.content, context.temp_allocator)
	copied.report.sealed = make([]u8, len(send.report.sealed), context.temp_allocator)
	copy(copied.report.sealed, send.report.sealed)
	copied.close.note = strings.clone(send.close.note, context.temp_allocator)
	append(&messageReportTestSends, copied)
	return true
}

// Records what goes to serverID until the test ends, also by a failed assert.
messageReportTestBegin :: proc(t: ^testing.T, serverID: int) {
	testHoldLock(t, &messageReportBridgeTestMutex, proc() {
		messageReportSendBridge = ClientServerTransport_sendMessageReport
		messageReportTestServer = 0
		delete(messageReportTestSends)
		messageReportTestSends = nil
	})
	messageReportTestServer = serverID
	messageReportSendBridge = messageReportTestBridge
}

// The deletes that went out. Guarded by messageChangeSendBridgeTestMutex.
@(private = "file")
messageReportTestDeletes: [dynamic]int

// Deleting a reported message and loading its edits go through the message change bridge. Taken
// before messageReportTestBegin, the order every test with both locks keeps.
@(private = "file")
messageReportTestHoldChanges :: proc(t: ^testing.T) {
	testHoldLock(t, &messageChangeSendBridgeTestMutex, proc() {
		messageChangeSendBridge = ClientServerTransport_sendMessageChange
		delete(messageReportTestDeletes)
		messageReportTestDeletes = nil
	})
	messageChangeSendBridge =
	proc(transport: ^ClientServerTransport, send: MessageChangeSend) -> bool {
		if send.roomDelete.messageId > 0 {
			append(&messageReportTestDeletes, send.roomDelete.messageId)
		}
		return true
	}
}

// The newest request, which must be of messageType.
messageReportTestLast :: proc(messageType: common.MessageType) -> MessageReportSend {
	assert(len(messageReportTestSends) > 0, fmt.tprintf("expected a %v", messageType))
	last := messageReportTestSends[len(messageReportTestSends) - 1]
	assert(
		last.messageType == messageType,
		fmt.tprintf("expected a %v last, got %v", messageType, last.messageType),
	)
	return last
}

// The report the server keeps of what was sent, as it lists it. Owned.
messageReportTestEntry :: proc(
	report: common.ClientReportMessagePayload,
	reportID, senderID, reporterID: int,
	recipientIdentity := common.IdentityPublicKeyBytes{},
) -> common.MessageReportEntry {
	entry := common.MessageReportEntry {
		id                         = reportID,
		kind                       = report.kind,
		senderId                   = senderID,
		messageId                  = report.messageId,
		originalClientMessageId    = report.originalClientMessageId,
		clientMessageId            = report.clientMessageId,
		versionAt                  = strings.clone("2026-12-24 10:00:00+00"),
		content                    = strings.clone(report.content),
		signature                  = report.signature,
		signer                     = report.signer,
		messageKey                 = report.messageKey,
		recipientIdentityPublicKey = recipientIdentity,
		reporterId                 = reporterID,
		reason                     = strings.clone(report.reason),
		reportedAt                 = strings.clone("2026-12-24 11:00:00+00"),
	}
	if len(report.sealed) > 0 {
		entry.sealed = make([]u8, len(report.sealed))
		copy(entry.sealed, report.sealed)
	}
	if report.kind == .Room {
		entry.roomId = report.conversationId
		entry.roomName = strings.clone("secret")
	} else {
		entry.recipientId = reporterID
	}
	return entry
}

// ServerMessageReports to state, as the answer to a request unless unasked: one that comes after
// a refusal of something else ended the wait for it. Takes the entries.
messageReportTestPage :: proc(
	state: ^State,
	serverID: int,
	entries: ..common.MessageReportEntry,
	closed := false,
	beforeID := 0,
	hasMore := false,
	openCount := 0,
	countOnly := false,
	unasked := false,
) {
	if reports := State_messageReports(state, serverID); reports != nil && !unasked {
		fetch := &reports.fetches[countOnly ? .Count : messageReportFetchKind(closed)]
		fetch.unanswered = max(fetch.unanswered, 1)
	}
	event := ClientTransportRuntimeEvent {
		kind = .MessageReportsReceived,
		serverID = serverID,
		messageReports = {
			closed = closed,
			beforeId = beforeID,
			countOnly = countOnly,
			hasMore = hasMore,
			openCount = openCount,
		},
	}
	append(&event.messageReports.entries, ..entries)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
messageReportTestChanged :: proc(
	state: ^State,
	reportID: int,
	closed: bool,
	closedByID := 0,
	note := "",
) {
	event := ClientTransportRuntimeEvent {
		kind = .MessageReportChanged,
		serverID = MESSAGE_REPORT_TEST_SERVER,
		messageReportChanged = {
			reportId = reportID,
			closed = closed,
			closedById = closedByID,
			closedAt = strings.clone(closed ? "2026-12-24 12:00:00+00" : ""),
			note = strings.clone(note),
		},
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// ServerListRooms: #general, with permissions for this account, or no room at all.
@(private = "file")
messageReportTestRooms :: proc(
	state: ^State,
	permissions: common.RoomPermissions,
	listed := true,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .RoomListReceived,
		serverID = MESSAGE_REPORT_TEST_SERVER,
	}
	if listed {
		append(
			&event.rooms,
			common.RoomSummary {
				id = common.GENERAL_ROOM_ID,
				name = strings.clone("general"),
				description = strings.clone(""),
				roomType = .ChatAndVoice,
				myPermissions = permissions,
			},
		)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The roles, highest first: admin 1, seniors 2, mods 3, helpers 4.
@(private = "file")
messageReportTestRoles :: proc(state: ^State) {
	testApplyRoles(
		state,
		MESSAGE_REPORT_TEST_SERVER,
		{"admin", {}},
		{"seniors", {}},
		{"mods", {}},
		{"helpers", {}},
	)
}

// Signed in with #general listed, and the peer and another account known. Without the admin role
// this account holds mods, and the other two rank below it.
@(private = "file")
messageReportTestState :: proc(
	isAdmin: bool,
	permissions := common.ROOM_PERMISSIONS_DEFAULT,
) -> State {
	server := MESSAGE_REPORT_TEST_SERVER
	state := testUpdateStateForServer(testDirectServer(server))
	state.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	testApplyConnectedAs(&state, server, MESSAGE_REPORT_TEST_SELF, isAdmin)
	testMessageSigner(&state, server, MESSAGE_REPORT_TEST_SELF)
	messageReportTestRooms(&state, permissions)
	messageReportTestRoles(&state)
	testApplyUserList(
		&state,
		server,
		{
			id = MESSAGE_REPORT_TEST_SELF,
			nickname = "self",
			isOnline = true,
			isAdmin = isAdmin,
			roleIds = testRoleIDs(isAdmin ? 1 : 3),
		},
		{id = MESSAGE_REPORT_TEST_PEER, nickname = "peer", encryptionKey = .Current},
		{id = MESSAGE_REPORT_TEST_OTHER, nickname = "other", encryptionKey = .Current},
	)
	messageReportTestLater(&state)
	return state
}

// The answers still due to requests from before a list was let go arrive, all empty, and ms pass.
@(private = "file")
messageReportTestLater :: proc(state: ^State, ms: i64 = MESSAGE_REPORT_FETCH_PACE_MS) {
	server := MESSAGE_REPORT_TEST_SERVER
	reports := State_messageReports(state, server)
	for kind in MessageReportFetchKind {
		for reports.fetches[kind].outdated > 0 {
			messageReportTestPage(
				state,
				server,
				closed = kind == .Closed,
				countOnly = kind == .Count,
				openCount = reports.openCount,
			)
		}
	}
	state.e2eeNowOverrideMS += ms
	State_messageReportsTick(state)
}

@(private = "file")
messageReportTestChat :: proc(state: ^State, senderID, messageID: int, content: string) {
	testApplyRoomChat(
		state,
		MESSAGE_REPORT_TEST_SERVER,
		common.GENERAL_ROOM_ID,
		senderID,
		messageID,
		content,
		"sender",
	)
}

// The peer's signed edit editID of messageID in #general, to state.
@(private = "file")
messageReportTestEdit :: proc(state: ^State, messageID, editID: int, content: string) {
	server, room := MESSAGE_REPORT_TEST_SERVER, common.GENERAL_ROOM_ID
	entry := State_roomMessageEntry(state, server, room, messageID)
	serverKey, privateKey := testMessageSigner(state, server, MESSAGE_REPORT_TEST_PEER)
	edit := common.MessageEdit {
		id              = editID,
		clientMessageId = testMessageClientID(1000 + editID, 9),
		timestamp       = strings.clone("2026-12-24 10:30:00+00"),
		content         = strings.clone(content),
	}
	ok: bool
	edit.signature, ok = common.signRoomMessageEdit(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = room,
			senderUserID = MESSAGE_REPORT_TEST_PEER,
			original = entry.clientMessageId,
			edit = edit.clientMessageId,
		},
		content,
		privateKey,
	)
	assert(ok, "expected the test edit to sign")
	event := ClientTransportRuntimeEvent {
		kind        = .MessageEdited,
		serverID    = server,
		editKind    = .Room,
		roomID      = room,
		senderID    = MESSAGE_REPORT_TEST_PEER,
		messageID   = messageID,
		editCount   = entry.editCount + 1,
		messageEdit = edit,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
messageReportTestDelete :: proc(
	state: ^State,
	messageID: int,
	kind := common.MessageEditsKind.Room,
) {
	event := ClientTransportRuntimeEvent {
		kind = .MessageDeleted,
		serverID = MESSAGE_REPORT_TEST_SERVER,
		editKind = kind,
		roomID = kind == .Room ? common.GENERAL_ROOM_ID : 0,
		peerUserID = kind == .Direct ? MESSAGE_REPORT_TEST_OTHER : 0,
		senderID = MESSAGE_REPORT_TEST_PEER,
		messageID = messageID,
		messageDeletion = {deletedAt = strings.clone("d")},
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Reports the version of a room message that is shown, and returns what went out.
@(private = "file")
messageReportTestFile :: proc(
	state: ^State,
	messageID: int,
	reason: string,
) -> common.ClientReportMessagePayload {
	source, errorMessage := State_messageReportSource(
		state,
		MESSAGE_REPORT_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		messageID,
	)
	defer MessageReportSource_deinit(&source)
	assert(errorMessage == "", fmt.tprintf("expected a source, got %q", errorMessage))
	errorMessage = State_reportMessage(state, &source, source.shown, reason)
	assert(errorMessage == "", fmt.tprintf("expected the report sent, got %q", errorMessage))
	return messageReportTestLast(.ClientReportMessage).report
}

@(private = "file")
messageReportTestIDs :: proc(state: ^State, closed := false) -> string {
	reports := State_messageReports(state, MESSAGE_REPORT_TEST_SERVER)
	builder := strings.builder_make(context.temp_allocator)
	for row, index in reports.lists[closed ? 1 : 0].rows {
		fmt.sbprintf(&builder, "%s%d", index > 0 ? " " : "", row.entry.id)
	}
	return strings.to_string(builder)
}

@(private = "file")
messageReportTestExpect :: proc(actual, expected: string, what: string) {
	assert(actual == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, actual))
}

// Only somebody else's message that this client verified can be reported. What goes out is the
// signed bytes of one version and a trimmed reason, and no key for a plaintext one.
@(test)
testMessageReportsCarryOneVerifiedVersion :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server, room := MESSAGE_REPORT_TEST_SERVER, common.GENERAL_ROOM_ID
	state := messageReportTestState(false)
	defer State_deinit(&state)
	blocked :: proc(state: ^State, messageID: int) -> string {
		return State_messageReportBlocked(
			state,
			MESSAGE_REPORT_TEST_SERVER,
			.Room,
			common.GENERAL_ROOM_ID,
			messageID,
		)
	}
	assert(len(messageReportTestSends) == 0, "expected no count asked for by a plain member")

	messageReportTestChat(&state, MESSAGE_REPORT_TEST_SELF, 10, "mine")
	messageReportTestChat(&state, MESSAGE_REPORT_TEST_PEER, 11, "you are awful")
	messageReportTestExpect(blocked(&state, 10), MESSAGE_REPORT_OWN_TEXT, "an own message")
	messageReportTestExpect(blocked(&state, 11), "", "somebody else's message")
	messageReportTestExpect(blocked(&state, 99), MESSAGE_NOT_LOADED_MESSAGE, "one not loaded")
	// A message the peer did not sign shows no text, and a report of it could prove nothing.
	forged := ClientTransportRuntimeEvent {
		kind            = .RoomChatReceived,
		serverID        = server,
		roomID          = room,
		senderID        = MESSAGE_REPORT_TEST_PEER,
		senderNickname  = strings.clone("peer"),
		messageID       = 12,
		timestamp       = strings.clone("t"),
		message         = strings.clone("never said"),
		clientMessageID = testMessageClientID(12, 2),
	}
	forged.signature[0] = 1
	State_applyRuntimeEvent(&state, &forged)
	ClientTransportRuntimeEvent_deinit(&forged)
	messageReportTestExpect(blocked(&state, 12), MESSAGE_REPORT_NOT_VERIFIED_TEXT, "a forged one")

	entry := State_roomMessageEntry(&state, server, room, 11)
	report := messageReportTestFile(&state, 11, "  rude  ")
	assert(
		report.kind == .Room &&
		report.conversationId == room &&
		report.messageId == 11 &&
		report.originalClientMessageId == entry.clientMessageId &&
		report.clientMessageId == entry.clientMessageId &&
		report.content == "you are awful" &&
		report.signature == entry.signature &&
		report.messageKey == {} &&
		len(report.sealed) == 0 &&
		report.reason == "rude",
		fmt.tprintf("expected the signed message and the trimmed reason, got %v", report),
	)

	// An edit is a version of its own: the one on screen is reported unless another is chosen.
	messageReportTestEdit(&state, 11, 1, "you are nice")
	source, errorMessage := State_messageReportSource(&state, server, .Room, room, 11)
	defer MessageReportSource_deinit(&source)
	entry = State_roomMessageEntry(&state, server, room, 11)
	assert(
		errorMessage == "" &&
		!source.complete &&
		len(source.versions) == 2 &&
		source.versions[0].text == "you are awful" &&
		source.versions[1].text == "you are nice" &&
		source.versions[1].editNumber == 1 &&
		source.shown == entry.lastEdit.clientMessageId,
		fmt.tprintf("expected the original and the shown edit, got %q %v", errorMessage, source),
	)
	long := strings.repeat("x", common.MESSAGE_REPORT_TEXT_MAX_BYTES + 1, context.temp_allocator)
	before := len(messageReportTestSends)
	for reason in ([]string{long, "two\x07bells"}) {
		messageReportTestExpect(
			State_reportMessage(&state, &source, source.shown, reason),
			MESSAGE_REPORT_REASON_INVALID_TEXT,
			"a bad reason",
		)
	}
	unknown := testMessageClientID(5, 5)
	messageReportTestExpect(
		State_reportMessage(&state, &source, unknown, ""),
		MESSAGE_REPORT_EDIT_NOT_LOADED_TEXT,
		"a version that is still loading",
	)
	assert(len(messageReportTestSends) == before, "expected nothing sent for a refused report")
	messageReportTestExpect(State_reportMessage(&state, &source, source.shown, ""), "", "an edit")
	edited := messageReportTestLast(.ClientReportMessage).report
	assert(
		edited.clientMessageId == entry.lastEdit.clientMessageId &&
		edited.originalClientMessageId == entry.clientMessageId &&
		edited.content == "you are nice" &&
		edited.signature == entry.lastEdit.signature,
		fmt.tprintf("expected the edit with its original, got %v", edited),
	)

	// A plaintext direct message binds both sides, which an admin's client checks the same way.
	testApplyDirectMessage(
		&state,
		server,
		20,
		MESSAGE_REPORT_TEST_PEER,
		MESSAGE_REPORT_TEST_SELF,
		"between us",
	)
	direct, directError := State_messageReportSource(
		&state,
		server,
		.Direct,
		MESSAGE_REPORT_TEST_PEER,
		20,
	)
	defer MessageReportSource_deinit(&direct)
	messageReportTestExpect(directError, "", "a direct message")
	messageReportTestExpect(State_reportMessage(&state, &direct, direct.shown, ""), "", "a report")
	admin := messageReportTestState(true)
	defer State_deinit(&admin)
	testMessageSigner(&admin, server, MESSAGE_REPORT_TEST_PEER)
	directReport := messageReportTestSends[len(messageReportTestSends) - 2].report
	messageReportTestPage(
		&admin,
		server,
		messageReportTestEntry(
			directReport,
			1,
			MESSAGE_REPORT_TEST_PEER,
			MESSAGE_REPORT_TEST_SELF,
		),
		openCount = 1,
	)
	row, _ := State_messageReportRow(&admin, server, 1)
	assert(
		row.check == .Verified && row.text == "between us",
		fmt.tprintf("expected the direct message verified, got %v %v", row.check, row.verdict),
	)

	// A deleted message has nothing left here, but a copy taken before still reports.
	messageReportTestDelete(&state, 11)
	messageReportTestExpect(blocked(&state, 11), MESSAGE_ALREADY_DELETED_TEXT, "a deleted one")
	messageReportTestExpect(
		State_reportMessage(&state, &source, source.original, "gone"),
		"",
		"the copy from before the delete",
	)
	messageReportTestExpect(
		messageReportTestLast(.ClientReportMessage).report.content,
		"you are awful",
		"the original's text",
	)
}

// A handler's client finds out for itself: altered text, another sender, room, message or
// version all read "not verified", without a word of what they claim; a sender it has no key of
// waits for one and then settles.
@(test)
testMessageReportsShowOnlyWhatTheSenderSigned :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	reporter := messageReportTestState(false)
	defer State_deinit(&reporter)
	messageReportTestChat(&reporter, MESSAGE_REPORT_TEST_PEER, 11, "marmalade one")
	messageReportTestChat(&reporter, MESSAGE_REPORT_TEST_OTHER, 12, "marmalade two")
	original := messageReportTestFile(&reporter, 11, "")
	second := messageReportTestFile(&reporter, 12, "")
	messageReportTestEdit(&reporter, 11, 1, "marmalade edited")
	edit := messageReportTestFile(&reporter, 11, "")

	admin := messageReportTestState(true)
	defer State_deinit(&admin)
	testMessageSigner(&admin, server, MESSAGE_REPORT_TEST_PEER)
	testMessageSigner(&admin, server, MESSAGE_REPORT_TEST_OTHER)
	Case :: struct {
		entry:    common.MessageReportEntry,
		verified: bool,
		what:     string,
	}
	entryOf :: proc(report: common.ClientReportMessagePayload) -> common.MessageReportEntry {
		return messageReportTestEntry(
			report,
			1,
			MESSAGE_REPORT_TEST_PEER,
			MESSAGE_REPORT_TEST_SELF,
		)
	}
	cases := make([dynamic]Case, 0, 12, context.temp_allocator)
	append(&cases, Case{entryOf(original), true, "the original"})
	append(&cases, Case{entryOf(edit), true, "the edit"})
	altered := entryOf(original)
	delete(altered.content)
	altered.content = strings.clone("marmalade altered")
	append(&cases, Case{altered, false, "altered text"})
	otherSender := entryOf(original)
	otherSender.senderId = MESSAGE_REPORT_TEST_OTHER
	append(&cases, Case{otherSender, false, "another sender's name"})
	othersWords := entryOf(second)
	append(&cases, Case{othersWords, false, "somebody else's message under the peer's name"})
	otherRoom := entryOf(original)
	otherRoom.roomId += 1
	append(&cases, Case{otherRoom, false, "another room"})
	otherMessage := entryOf(original)
	otherMessage.originalClientMessageId = second.clientMessageId
	otherMessage.clientMessageId = second.clientMessageId
	append(&cases, Case{otherMessage, false, "another message's ID"})
	editAsOriginal := entryOf(edit)
	editAsOriginal.clientMessageId = editAsOriginal.originalClientMessageId
	append(&cases, Case{editAsOriginal, false, "an edit as the original"})
	originalAsEdit := entryOf(original)
	originalAsEdit.clientMessageId = edit.clientMessageId
	append(&cases, Case{originalAsEdit, false, "the original as an edit"})
	movedEdit := entryOf(edit)
	movedEdit.originalClientMessageId = second.clientMessageId
	append(&cases, Case{movedEdit, false, "an edit of another message"})
	unsigned := entryOf(original)
	unsigned.signature = {}
	append(&cases, Case{unsigned, false, "no signature"})
	direct := entryOf(original)
	direct.kind = .Direct
	direct.recipientId = direct.roomId
	direct.roomId = 0
	append(&cases, Case{direct, false, "a room message as a direct one"})
	for &c in cases {
		messageReportTestPage(&admin, server, c.entry, openCount = 1)
		row, _ := State_messageReportRow(&admin, server, 1)
		check := c.verified ? MessageReportCheck.Verified : MessageReportCheck.NotVerified
		verdict := c.verified ? common.MessageReportVerdict.Verified : .NotSigned
		assert(
			row != nil && row.check == check && row.verdict == verdict,
			fmt.tprintf("%s: expected %v, got %v %v", c.what, check, row.check, row.verdict),
		)
		view := buildMessageReportsView(&admin, server)
		assert(len(view.rows) == 1, "expected one report")
		shown := fmt.tprintf("%v", view.rows[0])
		assert(
			strings.contains(shown, "marmalade") == c.verified &&
			view.rows[0].showText == c.verified &&
			strings.has_prefix(view.rows[0].verdict, "Verified") == c.verified,
			fmt.tprintf("%s: expected its text shown only when verified: %s", c.what, shown),
		)
	}

	// Without the sender's key the report waits, and settles once the key is here or the server
	// has none.
	stranger := messageReportTestState(true)
	defer State_deinit(&stranger)
	testMessageSigner(&stranger, server, 0)
	messageReportTestPage(&stranger, server, entryOf(original), openCount = 1)
	row, _ := State_messageReportRow(&stranger, server, 1)
	assert(
		row.check == .Pending && row.text == "",
		fmt.tprintf("expected the report to wait for the peer's key, got %v", row.check),
	)
	missing := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = server,
	}
	append(&missing.missingUserIDs, MESSAGE_REPORT_TEST_PEER)
	State_applyRuntimeEvent(&stranger, &missing)
	ClientTransportRuntimeEvent_deinit(&missing)
	row, _ = State_messageReportRow(&stranger, server, 1)
	view := buildMessageReportsView(&stranger, server)
	assert(
		row.check == .CannotCheck &&
		row.settledLate &&
		row.text == "" &&
		!view.rows[0].showText &&
		strings.has_prefix(view.rows[0].verdict, "Cannot be checked"),
		fmt.tprintf("expected it cannot be checked, got %v %q", row.check, view.rows[0].verdict),
	)
	testMessageSigner(&stranger, server, MESSAGE_REPORT_TEST_PEER)
	State_messageReportsKeysChanged(&stranger, server)
	row, _ = State_messageReportRow(&stranger, server, 1)
	assert(
		row.check == .Verified && row.text == "marmalade one",
		fmt.tprintf("expected it verified once the key is pinned, got %v", row.check),
	)
}

@(private = "file")
messageReportTestSimple :: proc(reportID: int) -> common.MessageReportEntry {
	report := common.ClientReportMessagePayload {
		kind                    = .Room,
		conversationId          = common.GENERAL_ROOM_ID,
		messageId               = 1000 + reportID,
		originalClientMessageId = testMessageClientID(reportID, 2),
		clientMessageId         = testMessageClientID(reportID, 2),
		content                 = "text",
	}
	return messageReportTestEntry(
		report,
		reportID,
		MESSAGE_REPORT_TEST_PEER,
		MESSAGE_REPORT_TEST_OTHER,
	)
}

// The same with a file (or two), signed with it: a room message, or a direct one to the other
// account. The rest is what became of them, as the server says it: the message was deleted, its
// sender removed the first file by hand, and the files are not there any more.
@(private = "file")
messageReportTestWithFile :: proc(
	state: ^State,
	reportID: int,
	kind := common.MessageEditsKind.Room,
	messageDeleted := false,
	fileRemoved := false,
	byHand := false,
	two := false,
) -> common.MessageReportEntry {
	serverKey, privateKey := testMessageSigner(
		state,
		MESSAGE_REPORT_TEST_SERVER,
		MESSAGE_REPORT_TEST_PEER,
	)
	entry := messageReportTestSimple(reportID)
	file := common.AttachmentRef {
		size      = 5,
		name      = strings.clone("notes.txt"),
		mediaType = strings.clone("text/plain"),
	}
	file.blobId[0] = u8(reportID)
	file.sha256[0] = 9
	append(&entry.attachments, file)
	if two {
		file.blobId[1] = 2
		file.name = strings.clone("more.txt")
		file.mediaType = strings.clone("text/plain")
		append(&entry.attachments, file)
	}
	signed: bool
	if kind == .Room {
		entry.signature, signed = common.signPlaintextRoomMessage(
			common.PlaintextRoomMessageFields {
				serverIdentityPublicKey = serverKey,
				roomID = common.GENERAL_ROOM_ID,
				senderUserID = MESSAGE_REPORT_TEST_PEER,
				clientMessageID = entry.clientMessageId,
			},
			entry.content,
			privateKey,
			entry.attachments[:],
		)
	} else {
		entry.kind = .Direct
		entry.recipientId = MESSAGE_REPORT_TEST_OTHER
		entry.roomId = 0
		delete(entry.roomName)
		entry.roomName = ""
		entry.signature, signed = common.signPlaintextDirectMessage(
			common.PlaintextDirectMessageFields {
				serverIdentityPublicKey = serverKey,
				senderUserID = MESSAGE_REPORT_TEST_PEER,
				recipientUserID = MESSAGE_REPORT_TEST_OTHER,
				clientMessageID = entry.clientMessageId,
			},
			entry.content,
			privateKey,
			entry.attachments[:],
		)
	}
	assert(signed, "expected the test message to sign")
	entry.messageDeleted = messageDeleted
	for &ref, index in entry.attachments {
		if byHand && index == 0 {
			ref.removalKind = .Admin
		} else if messageDeleted {
			ref.removalKind = .MessageDeleted
		}
		ref.removed = fileRemoved
	}
	return entry
}

// The pages join into one list without gaps, the count follows every answer and change, and a
// scope that changes takes everything away before it asks again.
@(test)
testMessageReportPagesAndCountFollowTheServer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	simple := messageReportTestSimple
	state := messageReportTestState(true)
	defer State_deinit(&state)
	first := messageReportTestLast(.ClientListMessageReports)
	assert(
		len(messageReportTestSends) == 1 && first.list == {countOnly = true},
		fmt.tprintf("expected an admin's sign-in to ask for the count alone, got %v", first.list),
	)
	messageReportTestPage(&state, server, openCount = 5, countOnly = true)
	reports := State_messageReports(&state, server)
	assert(
		State_openMessageReportCount(&state, server) == 5 && !reports.lists[0].loaded,
		"expected the count without a page",
	)

	request :: proc(state: ^State, closed := false) -> common.ClientListMessageReportsPayload {
		errorMessage := State_requestMoreMessageReports(
			state,
			MESSAGE_REPORT_TEST_SERVER,
			closed,
		)
		assert(errorMessage == "", errorMessage)
		return messageReportTestLast(.ClientListMessageReports).list
	}
	assert(request(&state) == {}, "expected the newest page asked for first")
	messageReportTestPage(
		&state,
		server,
		simple(9),
		simple(8),
		simple(7),
		openCount = 5,
		hasMore = true,
	)
	assert(request(&state) == {beforeId = 7}, "expected the page after the oldest held")
	messageReportTestPage(&state, server, simple(5), simple(4), beforeID = 7, openCount = 5)
	messageReportTestExpect(messageReportTestIDs(&state), "9 8 7 5 4", "two pages")
	assert(!reports.lists[0].hasMore, "expected the end of the list")

	// One more is filed: the count moves at once and the newest page is asked for again. What it
	// says replaces its own range and keeps what is older.
	sent := len(messageReportTestSends)
	messageReportTestChanged(&state, 10, false)
	assert(
		State_openMessageReportCount(&state, server) == 6 &&
		len(messageReportTestSends) == sent + 1 &&
		messageReportTestLast(.ClientListMessageReports).list == {},
		"expected the count up and the newest page asked for",
	)
	messageReportTestPage(
		&state,
		server,
		simple(10),
		simple(9),
		simple(7),
		openCount = 5,
		hasMore = true,
	)
	messageReportTestExpect(
		messageReportTestIDs(&state),
		"10 9 7 5 4",
		"a page that no longer has 8",
	)
	assert(!reports.lists[0].hasMore, "expected the older ones still held to the end")
	messageReportTestPage(
		&state,
		server,
		simple(23),
		simple(22),
		openCount = 9,
		hasMore = true,
	)
	messageReportTestExpect(messageReportTestIDs(&state), "23 22", "a page with a gap below it")
	assert(reports.lists[0].hasMore, "expected the gap to be loadable")

	// Closed by somebody: it leaves the open list, and joins the closed one when that is held.
	messageReportTestChanged(&state, 22, true, MESSAGE_REPORT_TEST_OTHER, "spoke to them")
	messageReportTestExpect(messageReportTestIDs(&state), "23", "after 22 was closed")
	assert(
		State_openMessageReportCount(&state, server) == 8 && !reports.lists[1].loaded,
		"expected the count down and no closed list yet",
	)
	assert(request(&state, true) == {closed = true}, "expected the closed list asked for")
	old, older := simple(30), simple(2)
	for entry in ([]^common.MessageReportEntry{&old, &older}) {
		delete(entry.closedAt)
		entry.closedAt = strings.clone("2026-12-23 12:00:00+00")
	}
	messageReportTestPage(&state, server, old, older, closed = true, openCount = 8)
	messageReportTestChanged(&state, 23, true, MESSAGE_REPORT_TEST_OTHER, "done")
	messageReportTestExpect(messageReportTestIDs(&state), "", "the open list")
	messageReportTestExpect(messageReportTestIDs(&state, true), "30 23 2", "the closed list")
	row, closed := State_messageReportRow(&state, server, 23)
	assert(
		closed &&
		row.entry.closedById == MESSAGE_REPORT_TEST_OTHER &&
		row.entry.note == "done" &&
		len(row.entry.closedAt) > 0,
		fmt.tprintf("expected who closed it and why, got %v", row.entry),
	)

	// Leaving the page drops the words and keeps the count.
	State_messageReportsDrop(&state, server)
	assert(
		len(reports.lists[0].rows) == 0 &&
		len(reports.lists[1].rows) == 0 &&
		State_openMessageReportCount(&state, server) == 7,
		"expected only the count to stay",
	)

	// No admin any more: everything goes, nothing is asked for, and a late answer is ignored.
	messageReportTestPage(&state, server, simple(40), openCount = 7)
	sent = len(messageReportTestSends)
	setAdmin :: proc(state: ^State, isAdmin: bool) {
		event := ClientTransportRuntimeEvent {
			kind     = .AccountUpdated,
			serverID = MESSAGE_REPORT_TEST_SERVER,
			isAdmin  = isAdmin,
			nickname = strings.clone("self"),
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	setAdmin(&state, false)
	messageReportTestPage(&state, server, simple(41), openCount = 7)
	messageReportTestChanged(&state, 42, false)
	messageReportTestExpect(messageReportTestIDs(&state), "", "after the admin role was taken")
	assert(
		State_openMessageReportCount(&state, server) == 0 &&
		len(messageReportTestSends) == sent &&
		!State_hasAdminSection(&state, server) &&
		!buildMessageReportsView(&state, server).visible,
		"expected nothing held, asked for or drawn",
	)
	messageReportTestExpect(
		State_requestMessageReports(&state, server, false),
		MESSAGE_REPORT_NOT_HANDLER_TEXT,
		"a request without the right",
	)

	// A moderator of a room asks again (testMessageReportsFollowRanks has the rest).
	messageReportTestRooms(&state, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	messageReportTestLater(&state)
	assert(
		len(messageReportTestSends) == sent + 1 &&
		messageReportTestLast(.ClientListMessageReports).list.countOnly &&
		State_hasAdminSection(&state, server),
		"expected a moderator to ask for the count",
	)
	messageReportTestRooms(&state, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	messageReportTestLater(&state)
	assert(len(messageReportTestSends) == sent + 1, "expected no request for an unchanged scope")
	messageReportTestPage(&state, server, simple(50), openCount = 1)
	messageReportTestRooms(&state, common.ROOM_PERMISSIONS_DEFAULT)
	messageReportTestExpect(messageReportTestIDs(&state), "", "after the grant was taken")
	assert(
		State_openMessageReportCount(&state, server) == 0 &&
		!State_hasAdminSection(&state, server),
		"expected no count and no section without the grant",
	)
}

// ServerUserUpdated: what the directory says of an account.
@(private = "file")
messageReportTestUser :: proc(
	state: ^State,
	userID: int,
	roles: ..int,
	nickname := "somebody",
	isAdmin := false,
) {
	event := ClientTransportRuntimeEvent {
		kind = .UserUpdated,
		serverID = MESSAGE_REPORT_TEST_SERVER,
		user = {
			id = userID,
			nickname = strings.clone(nickname),
			isOnline = true,
			isAdmin = isAdmin,
			roleIds = testCloneIDs(roles),
		},
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Whose reports a moderator gets follows everybody's rank (#113): a role that is given,
// taken away, moved or deleted has the client ask again, whoever held it, and nothing else does.
// An admin gets everybody's whatever their roles.
@(test)
testMessageReportsFollowRanks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	SELF, PEER :: MESSAGE_REPORT_TEST_SELF, MESSAGE_REPORT_TEST_PEER
	Step :: struct {
		what:  string,
		run:   proc(state: ^State),
		again: bool,
	}
	steps := []Step {
		{"a role below", proc(s: ^State) {messageReportTestUser(s, PEER, 4)}, false},
		{"a new name", proc(s: ^State) {
				messageReportTestUser(s, PEER, 4, nickname = "renamed")
			}, false},
		{"the same role", proc(s: ^State) {messageReportTestUser(s, PEER, 4, 3)}, true},
		{"a role above it too", proc(s: ^State) {messageReportTestUser(s, PEER, 2, 3)}, false},
		{"no role above", proc(s: ^State) {messageReportTestUser(s, PEER, 4)}, true},
		{"the admin role", proc(s: ^State) {
				messageReportTestUser(s, PEER, 1, isAdmin = true)
			}, true},
		{"no admin role", proc(s: ^State) {messageReportTestUser(s, PEER, 4)}, true},
		{"roles with other names", proc(s: ^State) {
				testApplyRoles(
					s,
					MESSAGE_REPORT_TEST_SERVER,
					{"admin", {}},
					{"seniors", {}},
					{"helpers", {}}, // ID 3 now, which this account holds
					{"mods", {}}, // ID 4, the peer's
				)
			}, false},
		{"a role moved", proc(s: ^State) {
				moved := ClientTransportRuntimeEvent {
					kind = .RoleUpdated,
					serverID = MESSAGE_REPORT_TEST_SERVER,
					role = {id = 4, name = strings.clone("helpers"), position = 2},
				}
				State_applyRuntimeEvent(s, &moved)
				ClientTransportRuntimeEvent_deinit(&moved)
			}, true},
		{"the role list in order again", messageReportTestRoles, true},
		{"a higher role of its own", proc(s: ^State) {
				messageReportTestUser(s, SELF, 3, 2)
			}, false},
		{"the peer above it", proc(s: ^State) {messageReportTestUser(s, PEER, 2)}, true},
		{"their role deleted", proc(s: ^State) {
				deleted := ClientTransportRuntimeEvent {
					kind     = .RoleDeleted,
					serverID = MESSAGE_REPORT_TEST_SERVER,
					roleID   = 2,
				}
				State_applyRuntimeEvent(s, &deleted)
				ClientTransportRuntimeEvent_deinit(&deleted)
			}, true},
		{"a user list that says the same", proc(s: ^State) {
				testApplyUserList(
					s,
					MESSAGE_REPORT_TEST_SERVER,
					{id = MESSAGE_REPORT_TEST_OTHER, nickname = "other"},
					{id = PEER, nickname = "peer"},
					{id = SELF, nickname = "self", roleIds = testRoleIDs(3)},
				)
			}, false},
		{"a user list with other roles", proc(s: ^State) {
				testApplyUserList(
					s,
					MESSAGE_REPORT_TEST_SERVER,
					{id = MESSAGE_REPORT_TEST_OTHER, nickname = "other", roleIds = testRoleIDs(3)},
					{id = PEER, nickname = "peer"},
					{id = SELF, nickname = "self", roleIds = testRoleIDs(3)},
				)
			}, true},
		{"another account in its place", proc(s: ^State) {
				testApplyUserList(
					s,
					MESSAGE_REPORT_TEST_SERVER,
					{id = MESSAGE_REPORT_TEST_OTHER, nickname = "other"},
					{id = PEER, nickname = "peer", roleIds = testRoleIDs(3)},
					{id = SELF, nickname = "self", roleIds = testRoleIDs(3)},
				)
			}, true},
	}
	for isAdmin in ([]bool{false, true}) {
		state := messageReportTestState(
			isAdmin,
			common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages},
		)
		defer State_deinit(&state)
		for step in steps {
			messageReportTestPage(&state, server, countOnly = true)
			messageReportTestLater(&state)
			sent := len(messageReportTestSends)
			step.run(&state)
			asked := len(messageReportTestSends) - sent
			assert(
				asked == (step.again && !isAdmin ? 1 : 0),
				fmt.tprintf("%s, admin %v: %d requests", step.what, isAdmin, asked),
			)
			assert(
				asked == 0 ||
				messageReportTestLast(.ClientListMessageReports).list == {countOnly = true},
				fmt.tprintf("%s: expected the count alone asked for", step.what),
			)
		}
	}
}

// With the list on screen a changed rank asks for the list, and what was read goes until the
// answer is there. A note being written stays with its report, and goes when the server does not
// name the report any more.
@(test)
testMessageReportsKeepTheNoteWhenRanksChange :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	state := messageReportTestState(false, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	defer State_deinit(&state)
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	State_openMessageReportClose(&state, server, 7)
	reports := State_messageReports(&state, server)
	append(&reports.page.note, "spoke to them")
	messageReportTestExpect(messageReportTestIDs(&state), "7", "the list before")

	messageReportTestUser(&state, MESSAGE_REPORT_TEST_OTHER, 2)
	messageReportTestLater(&state)
	assert(
		messageReportTestLast(.ClientListMessageReports).list == {} &&
		messageReportTestIDs(&state) == "" &&
		!reports.lists[0].loaded &&
		reports.page.closing == 7 &&
		string(reports.page.note[:]) == "spoke to them",
		fmt.tprintf("expected the list asked for and the note kept, got %v", reports^),
	)
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	view := buildMessageReportsView(&state, server)
	assert(
		len(view.rows) == 1 && view.rows[0].closing && len(reports.page.note) > 0,
		"expected the form under its report again",
	)

	messageReportTestUser(&state, MESSAGE_REPORT_TEST_PEER, 3)
	messageReportTestLater(&state)
	messageReportTestPage(&state, server)
	assert(
		reports.page.closing == 0 && len(reports.page.note) == 0 && reports.openCount == 0,
		fmt.tprintf("expected the form gone with its report, got %v", reports.page),
	)
}

// The client's own requests while reports, closes and ranks change in a burst: one is on its way
// and one waits, so the server's limit is never reached, and the last one goes out after the last
// change.
@(test)
testMessageReportBurstsAskSeldom :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	SECONDS, CHANGES :: 10, 200
	Case :: struct {
		what:   string,
		change: proc(state: ^State, index: int),
		lists:  int, // How many lists each change asks for
	}
	cases := []Case {
		{"filed", proc(s: ^State, index: int) {messageReportTestChanged(s, 100 + index, false)}, 1},
		{"closed", proc(s: ^State, index: int) {
				messageReportTestChanged(s, 100 + index, true, MESSAGE_REPORT_TEST_OTHER)
			}, 1},
		{"ranks", proc(s: ^State, index: int) {
				messageReportTestUser(s, MESSAGE_REPORT_TEST_PEER, 3 + index % 2)
			}, 2},
	}
	for c in cases {
		state := messageReportTestState(
			false,
			common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages},
		)
		defer State_deinit(&state)
		reports := State_messageReports(&state, server)
		closed := messageReportTestSimple(4)
		delete(closed.closedAt)
		closed.closedAt = strings.clone("2026-12-23 12:00:00+00")
		messageReportTestPage(&state, server, openCount = 1, countOnly = true)
		messageReportTestPage(&state, server, messageReportTestSimple(9), openCount = 1)
		messageReportTestPage(&state, server, closed, closed = true, openCount = 1)
		messageReportTestLater(&state)
		first := len(messageReportTestSends)
		for index in 0 ..< CHANGES {
			c.change(&state, index)
			state.e2eeNowOverrideMS += SECONDS * 1000 / CHANGES
			State_messageReportsTick(&state)
			for fetch, kind in reports.fetches {
				assert(
					fetch.unanswered <= 1,
					fmt.tprintf("%s: %d requests of %v at once", c.what, fetch.unanswered, kind),
				)
				// Answers take their time: every third change.
				if fetch.unanswered > 0 && index % 3 == 0 {
					messageReportTestPage(&state, server, closed = kind == .Closed)
				}
			}
		}
		asked := len(messageReportTestSends) - first
		assert(
			asked >= SECONDS / 2 &&
			asked <= SECONDS * common.MESSAGE_REPORT_REQUESTS_PER_SECOND + c.lists,
			fmt.tprintf("%s: %d requests for %d changes in %d s", c.what, asked, CHANGES, SECONDS),
		)
		// The last change is asked for too, and then nothing any more.
		c.change(&state, CHANGES)
		last := len(messageReportTestSends)
		for _ in 0 ..< 5 {
			for fetch, kind in reports.fetches {
				for _ in 0 ..< fetch.unanswered {
					messageReportTestPage(&state, server, closed = kind == .Closed)
				}
			}
			messageReportTestLater(&state)
		}
		asked = len(messageReportTestSends) - last
		assert(asked == c.lists, fmt.tprintf("%s: %d requests after the burst", c.what, asked))
		assert(
			reports.lists[0].loaded && reports.lists[1].loaded,
			fmt.tprintf("%s: expected both lists there in the end", c.what),
		)
	}
}

// A refused request that this client made by itself goes out again after a pause and nobody is
// told; one the user made says why it was refused. The refusal for too many requests is about
// reports alone, so nothing else ends its wait.
@(test)
testMessageReportRefusedRequestsGoOutAgain :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	OTHER_REFUSAL :: "Message not found"
	for message in ([]string{common.MESSAGE_REPORT_LIMIT_MESSAGE, OTHER_REFUSAL}) {
		limit := message == common.MESSAGE_REPORT_LIMIT_MESSAGE
		state := messageReportTestState(true)
		defer State_deinit(&state)
		state.selected_channel_id = common.GENERAL_ROOM_ID
		history := ServerRoomCache_roomCache(
			State_serverRoomCache(&state, server),
			common.GENERAL_ROOM_ID,
		)
		history.isLoadingHistory = true

		// The count at sign-in.
		sent := len(messageReportTestSends)
		State_transportProtocolError(&state, server, message)
		assert(
			history.isLoadingHistory == limit &&
			(state.chat_status_message != message) == limit &&
			len(messageReportTestSends) == sent,
			fmt.tprintf("%s: expected only a refusal of something else to be shown", message),
		)
		messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0] - 1)
		assert(len(messageReportTestSends) == sent, "expected a pause before the next try")
		messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0])
		assert(
			len(messageReportTestSends) == sent + 1 &&
			messageReportTestLast(.ClientListMessageReports).list == {countOnly = true},
			"expected the count asked for again",
		)

		// Again refused: a longer pause, which ends sooner once the server answers something.
		State_transportProtocolError(&state, server, message)
		messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0] * 3 / 2)
		assert(len(messageReportTestSends) == sent + 1, "expected a longer pause the second time")
		messageReportTestPage(&state, server, openCount = 2, countOnly = true)
		messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0])
		assert(
			len(messageReportTestSends) == sent + 2,
			"expected the next try soon after an answer",
		)
		messageReportTestPage(&state, server, openCount = 2, countOnly = true)

		// A list this client asks for again by itself.
		messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
		messageReportTestLater(&state)
		sent = len(messageReportTestSends)
		messageReportTestChanged(&state, 8, false)
		State_transportProtocolError(&state, server, message)
		view := buildMessageReportsView(&state, server)
		assert(
			len(messageReportTestSends) == sent + 1 &&
			!view.pending &&
			view.waiting &&
			view.error == "" &&
			len(view.rows) == 1,
			fmt.tprintf("%s: expected the list kept and no error, got %v", message, view),
		)
		messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0] * 2)
		assert(
			len(messageReportTestSends) == sent + 2 &&
			messageReportTestLast(.ClientListMessageReports).list == {},
			"expected the list asked for again",
		)
		messageReportTestPage(&state, server, messageReportTestSimple(8), openCount = 2)

		// The user's own Refresh.
		_ = State_requestMessageReports(&state, server, false)
		State_transportProtocolError(&state, server, message)
		view = buildMessageReportsView(&state, server)
		assert(
			view.error == message && !view.pending && !view.waiting,
			fmt.tprintf("expected the user to be told, got %v", view),
		)
		messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0] * 2)
		assert(
			len(messageReportTestSends) == sent + 3,
			"expected a refused Refresh left to the user",
		)
	}
}

// An answer to a request from before the list was let go is not taken in: a rank changed, or
// the page closed. The count it brings is.
@(test)
testMessageReportsIgnoreOutdatedAnswers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	state := messageReportTestState(false, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	defer State_deinit(&state)
	reports := State_messageReports(&state, server)
	messageReportTestPage(&state, server, openCount = 1, countOnly = true)
	messageReportTestLater(&state)
	_ = State_requestMessageReports(&state, server, false)
	sent := len(messageReportTestSends)
	messageReportTestUser(&state, MESSAGE_REPORT_TEST_PEER, 3)
	assert(len(messageReportTestSends) == sent, "expected the next request to wait for the answer")
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	messageReportTestExpect(
		messageReportTestIDs(&state),
		"",
		"an answer from before the ranks changed",
	)
	assert(
		len(messageReportTestSends) == sent + 1 &&
		messageReportTestLast(.ClientListMessageReports).list == {},
		"expected the list asked for once that answer was there",
	)
	messageReportTestPage(&state, server, messageReportTestSimple(6), openCount = 1)
	messageReportTestExpect(messageReportTestIDs(&state), "6", "the next answer")

	// The page closes while a request is on its way.
	_ = State_requestMessageReports(&state, server, false)
	State_messageReportsDrop(&state, server)
	messageReportTestPage(&state, server, messageReportTestSimple(6), openCount = 4)
	assert(
		messageReportTestIDs(&state) == "" && !reports.lists[0].loaded && reports.openCount == 4,
		fmt.tprintf("expected the count alone once the page closed, got %v", reports^),
	)

	// The page closes while its list waits for a pause: the count is still asked for.
	messageReportTestLater(&state)
	messageReportTestPage(&state, server, messageReportTestSimple(6), openCount = 4)
	messageReportTestUser(&state, MESSAGE_REPORT_TEST_PEER, 4)
	messageReportTestPage(&state, server, messageReportTestSimple(6), openCount = 4)
	messageReportTestUser(&state, MESSAGE_REPORT_TEST_PEER, 3)
	sent = len(messageReportTestSends)
	assert(reports.fetches[.Open].wanted, "expected the list to wait for the pause")
	State_messageReportsDrop(&state, server)
	messageReportTestLater(&state)
	assert(
		len(messageReportTestSends) == sent + 1 &&
		messageReportTestLast(.ClientListMessageReports).list == {countOnly = true},
		"expected the count asked for once the page closed",
	)
}

// A refusal does not say of what it is. One of something else ends the wait for a list whose
// answer still comes, and that answer brings its rows only to a list somebody looks at and that
// is not asked for again.
@(test)
testMessageReportsLateAnswerAfterAnotherRefusal :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestHoldChanges(t)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	OTHER_REFUSAL :: "Message not found"
	state := messageReportTestState(false, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	defer State_deinit(&state)
	reports := State_messageReports(&state, server)

	// The page closed before the refusal.
	_ = State_requestMessageReports(&state, server, false)
	State_messageReportsDrop(&state, server)
	State_transportProtocolError(&state, server, OTHER_REFUSAL)
	messageReportTestPage(
		&state,
		server,
		messageReportTestSimple(6),
		openCount = 4,
		unasked = true,
	)
	assert(
		messageReportTestIDs(&state) == "" && !reports.lists[0].loaded && reports.openCount == 4,
		fmt.tprintf("expected the count alone after the page closed, got %v", reports^),
	)
	messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0] * 2)
	messageReportTestPage(&state, server, openCount = 4, countOnly = true)
	sent := len(messageReportTestSends)
	messageReportTestChanged(&state, 7, false)
	messageReportTestLater(&state)
	assert(
		reports.openCount == 5 && len(messageReportTestSends) == sent,
		"expected no list asked for while nobody looks",
	)

	// The page is open, and a rank changed before the refusal: the rows are from before.
	assert(State_openServerSettings(&state, server), "expected Server settings to open")
	messageReportTestLater(&state)
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	messageReportTestLater(&state)
	_ = State_requestMessageReports(&state, server, false)
	messageReportTestUser(&state, MESSAGE_REPORT_TEST_PEER, 3)
	State_transportProtocolError(&state, server, OTHER_REFUSAL)
	messageReportTestPage(
		&state,
		server,
		messageReportTestSimple(7),
		openCount = 1,
		unasked = true,
	)
	messageReportTestExpect(messageReportTestIDs(&state), "", "rows from before a rank changed")
	messageReportTestLater(&state, E2EE_RETRY_DELAYS_MS[0] * 2)
	assert(
		messageReportTestLast(.ClientListMessageReports).list == {} &&
		!reports.fetches[.Open].wanted,
		"expected the list asked for again",
	)
	messageReportTestPage(&state, server, messageReportTestSimple(6), openCount = 1)
	messageReportTestExpect(messageReportTestIDs(&state), "6", "the answer after it")

	// The closed list was picked by the user, who is told of a refusal and asks for nothing more:
	// its rows are welcome all the same.
	reports.page.showClosed = true
	_ = State_requestMessageReports(&state, server, true)
	State_transportProtocolError(&state, server, OTHER_REFUSAL)
	closed := messageReportTestSimple(4)
	delete(closed.closedAt)
	closed.closedAt = strings.clone("2026-12-23 12:00:00+00")
	messageReportTestPage(&state, server, closed, closed = true, openCount = 1, unasked = true)
	messageReportTestExpect(messageReportTestIDs(&state, true), "4", "the list on screen")
	assert(
		buildMessageReportsView(&state, server).error == "",
		"expected no error beside what arrived",
	)
}

// A report is closed while the closed list is on its way: that answer may be from before, so the
// list is asked for once more instead of adding the report to a list that is not there.
@(test)
testMessageReportClosedWhileTheClosedListIsOnItsWay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	state := messageReportTestState(true)
	defer State_deinit(&state)
	reports := State_messageReports(&state, server)
	messageReportTestPage(&state, server, openCount = 1, countOnly = true)
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	messageReportTestLater(&state)
	_ = State_requestMessageReports(&state, server, true)
	sent := len(messageReportTestSends)
	messageReportTestChanged(&state, 7, true, MESSAGE_REPORT_TEST_OTHER, "done")
	assert(
		messageReportTestIDs(&state) == "" &&
		messageReportTestIDs(&state, true) == "" &&
		!reports.lists[1].loaded &&
		reports.fetches[.Closed].wanted &&
		len(messageReportTestSends) == sent,
		fmt.tprintf("expected the closed list to wait for its answer, got %v", reports^),
	)
	closedEntry :: proc(reportID: int) -> common.MessageReportEntry {
		entry := messageReportTestSimple(reportID)
		delete(entry.closedAt)
		entry.closedAt = strings.clone("2026-12-23 12:00:00+00")
		return entry
	}
	// From before the close.
	messageReportTestPage(&state, server, closedEntry(4), closed = true)
	messageReportTestLater(&state)
	assert(
		len(messageReportTestSends) == sent + 1 &&
		messageReportTestLast(.ClientListMessageReports).list == {closed = true},
		"expected the closed list asked for once more",
	)
	messageReportTestPage(&state, server, closedEntry(7), closedEntry(4), closed = true)
	messageReportTestExpect(messageReportTestIDs(&state, true), "7 4", "the closed list")
}

// The session ends: what was held goes with it, since nobody knows what this account may read
// when it is back. The next session asks for the count, or for the list that is on screen.
@(test)
testMessageReportsGoWithTheConnection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	state := messageReportTestState(true)
	defer State_deinit(&state)
	reports := State_messageReports(&state, server)
	for onScreen in ([]bool{false, true}) {
		if onScreen {
			assert(State_openServerSettings(&state, server), "expected Server settings to open")
		}
		closed := messageReportTestSimple(4)
		delete(closed.closedAt)
		closed.closedAt = strings.clone("2026-12-23 12:00:00+00")
		messageReportTestPage(&state, server, messageReportTestSimple(9), openCount = 3)
		messageReportTestPage(&state, server, closed, closed = true, openCount = 3)
		State_openMessageReportClose(&state, server, 9)
		assert(
			reports.openCount == 3 &&
			len(reports.lists[0].rows) == 1 &&
			len(reports.lists[1].rows) == 1 &&
			reports.page.closing == 9,
			"expected a page of each list and the count held",
		)
		sent := len(messageReportTestSends)
		lost := ClientTransportRuntimeEvent {
			kind     = .Disconnected,
			serverID = server,
		}
		State_applyRuntimeEvent(&state, &lost)
		ClientTransportRuntimeEvent_deinit(&lost)
		assert(
			reports.openCount == 0 &&
			!reports.lists[0].loaded &&
			!reports.lists[1].loaded &&
			len(reports.lists[0].rows) == 0 &&
			len(reports.lists[1].rows) == 0 &&
			reports.page.closing == 0 &&
			State_openMessageReportCount(&state, server) == 0 &&
			!buildMessageReportsView(&state, server).visible &&
			len(messageReportTestSends) == sent,
			fmt.tprintf("expected nothing held without a connection, got %v", reports^),
		)
		testApplyConnectedAs(&state, server, MESSAGE_REPORT_TEST_SELF, true)
		asked := messageReportTestLast(.ClientListMessageReports).list
		assert(
			len(messageReportTestSends) == sent + 1 && asked == {countOnly = !onScreen},
			fmt.tprintf("on screen %v: expected one request again, got %v", onScreen, asked),
		)
	}
}

// A report is checked with the pin this client has now: with another key for the sender, what
// was verified is not any more and its text goes, and the other way round.
@(test)
testMessageReportsFollowTheSendersPin :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	reporter := messageReportTestState(false)
	defer State_deinit(&reporter)
	messageReportTestChat(&reporter, MESSAGE_REPORT_TEST_PEER, 11, "words")
	report := messageReportTestFile(&reporter, 11, "")

	admin := messageReportTestState(true)
	defer State_deinit(&admin)
	testMessageSigner(&admin, server, MESSAGE_REPORT_TEST_PEER)
	messageReportTestPage(
		&admin,
		server,
		messageReportTestEntry(report, 1, MESSAGE_REPORT_TEST_PEER, MESSAGE_REPORT_TEST_SELF),
		openCount = 1,
	)
	expect :: proc(state: ^State, check: MessageReportCheck, text: string) {
		row, _ := State_messageReportRow(state, MESSAGE_REPORT_TEST_SERVER, 1)
		assert(
			row.check == check && row.text == text,
			fmt.tprintf("expected %v %q, got %v %q", check, text, row.check, row.text),
		)
	}
	expect(&admin, .Verified, "words")
	// Whoever holds this account's key now is somebody else (the user trusted a changed key).
	for userID in ([]int{MESSAGE_REPORT_TEST_OTHER, MESSAGE_REPORT_TEST_PEER}) {
		_, key := testMessageIdentity(userID)
		e2ee, _ := State_e2eeEnsureStore(&admin, server)
		KeyStore_setPin(
			&e2ee.store,
			KeyPin_init(MESSAGE_REPORT_TEST_PEER, key),
		)
		State_directKeysChanged(&admin, server)
		signer := userID == MESSAGE_REPORT_TEST_PEER
		expect(&admin, signer ? .Verified : .NotVerified, signer ? "words" : "")
	}
}

// What a handler does about a report this client could not verify needs a second click that says
// so: deleting the message, kicking and banning. For a verified one it says nothing of the kind.
@(test)
testMessageReportActionsSayWhenNothingIsVerified :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestHoldChanges(t)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	reporter := messageReportTestState(false)
	defer State_deinit(&reporter)
	messageReportTestChat(&reporter, MESSAGE_REPORT_TEST_PEER, 11, "words")
	report := messageReportTestFile(&reporter, 11, "")
	entryOf :: proc(
		report: common.ClientReportMessagePayload,
		reportID: int,
	) -> common.MessageReportEntry {
		return messageReportTestEntry(
			report,
			reportID,
			MESSAGE_REPORT_TEST_PEER,
			MESSAGE_REPORT_TEST_SELF,
		)
	}

	state := messageReportTestState(true)
	defer State_deinit(&state)
	testMessageSigner(&state, server, MESSAGE_REPORT_TEST_PEER)
	assert(State_openServerSettings(&state, server), "expected Server settings to open")
	forged := entryOf(report, 2)
	forged.signature[0] ~= 1
	messageReportTestPage(&state, server, forged, entryOf(report, 1), openCount = 2)
	// Another admin's client has no key of the sender yet.
	stranger := messageReportTestState(true)
	defer State_deinit(&stranger)
	assert(State_openServerSettings(&stranger, server), "expected Server settings to open")
	messageReportTestPage(&stranger, server, entryOf(report, 3), openCount = 1)
	Case :: struct {
		state:    ^State,
		reportID: int,
		check:    MessageReportCheck,
	}
	cases := []Case {
		{&state, 1, .Verified},
		{&state, 2, .NotVerified},
		{&stranger, 3, .Pending},
	}
	for c in cases {
		row, _ := State_messageReportRow(c.state, server, c.reportID)
		assert(row.check == c.check, fmt.tprintf("expected %v, got %v", c.check, row.check))
		says := c.check != .Verified
		rowView :: proc(c: Case) -> MessageReportRowView {
			for view in buildMessageReportsView(c.state, MESSAGE_REPORT_TEST_SERVER).rows {
				if view.reportID == c.reportID {
					return view
				}
			}
			return {}
		}
		ctx: ui.Context
		press :: proc(c: Case, ctx: ^ui.Context, kind: MessageReportsActionKind) {
			failure := runMessageReportsAction(
				c.state,
				ctx,
				MESSAGE_REPORT_TEST_SERVER,
				{kind = kind, reportID = c.reportID, userID = MESSAGE_REPORT_TEST_PEER},
			)
			assert(failure == "", failure)
		}
		assert(rowView(c).deleteWarning == "", "expected nothing said before the first click")
		press(c, &ctx, .DeleteMessage)
		armed := rowView(c)
		messageReportTestExpect(
			armed.deleteWarning,
			says ? MESSAGE_REPORT_UNVERIFIED_TEXT : "",
			fmt.tprintf("deleting a message with a %v report", c.check),
		)
		assert(
			armed.deleteArmed && armed.deleteMessage.enabled,
			"expected the delete still offered",
		)
		for kind in ([]MessageReportsActionKind{.Kick, .Ban}) {
			press(c, &ctx, kind)
			confirm := buildAdminSectionView(c.state, server).confirm
			assert(
				confirm.kind == (kind == .Kick ? AdminConfirmKind.Kick : .Ban) &&
				confirm.userID == MESSAGE_REPORT_TEST_PEER &&
				strings.contains(confirm.note, "Ends every session") &&
				strings.has_prefix(confirm.note, MESSAGE_REPORT_UNVERIFIED_TEXT) == says,
				fmt.tprintf("%v after a %v report: got %v", kind, c.check, confirm),
			)
		}
		// Opened from the list of members it is about no report.
		State_openAdminConfirm(c.state, server, .Kick, MESSAGE_REPORT_TEST_PEER)
		confirm := buildAdminSectionView(c.state, server).confirm
		assert(
			!strings.contains(confirm.note, MESSAGE_REPORT_UNVERIFIED_TEXT),
			fmt.tprintf("expected no word of a report, got %q", confirm.note),
		)
	}
}

// The dialog: what it says, which version it reports, every answer, and a delete or a lost
// connection in the middle.
@(test)
testMessageReportDialogReportsAndAnswers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestHoldChanges(t)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server, room := MESSAGE_REPORT_TEST_SERVER, common.GENERAL_ROOM_ID
	state := messageReportTestState(false)
	defer State_deinit(&state)
	messageReportTestChat(&state, MESSAGE_REPORT_TEST_SELF, 10, "mine")
	messageReportTestChat(&state, MESSAGE_REPORT_TEST_PEER, 11, "first words")
	messageReportTestExpect(
		State_openMessageReportDialog(&state, server, .Room, room, 10),
		MESSAGE_REPORT_OWN_TEXT,
		"the dialog of an own message",
	)
	assert(!state.messageReportDialog.open, "expected no dialog for an own message")

	messageReportTestExpect(
		State_openMessageReportDialog(&state, server, .Room, room, 11),
		"",
		"the dialog of a message",
	)
	view := buildMessageReportDialogView(&state)
	assert(
		view.visible &&
		view.preview == "first words" &&
		view.versionLabel == "" &&
		view.canReport &&
		strings.contains(view.text, "the server's admins and this room's moderators") &&
		strings.contains(view.text, "peer is not told") &&
		!strings.contains(view.text, "encrypted"),
		fmt.tprintf("expected who reads the report in plain words, got %v", view),
	)
	State_submitMessageReportDialog(&state)
	State_submitMessageReportDialog(&state)
	assert(
		len(messageReportTestSends) == 1 && buildMessageReportDialogView(&state).busy,
		"expected one report however often Report is clicked",
	)
	result :: proc(
		state: ^State,
		status: common.MessageReportStatus,
		messageID := 11,
		noHandler := false,
	) -> MessageReportDialogView {
		event := ClientTransportRuntimeEvent {
			kind = .MessageReportResult,
			serverID = MESSAGE_REPORT_TEST_SERVER,
			messageReportResult = {
				kind = .Room,
				conversationId = common.GENERAL_ROOM_ID,
				messageId = messageID,
				clientMessageId = state.messageReportDialog.selected,
				status = status,
				noHandler = noHandler,
			},
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		return buildMessageReportDialogView(state)
	}
	assert(result(&state, .Filed, 12).busy, "expected another message's answer ignored")
	for status in common.MessageReportStatus {
		if status == .Filed {
			continue
		}
		view = result(&state, status)
		assert(
			!view.busy &&
			!view.filed &&
			view.canReport &&
			view.statusTone == .Error &&
			view.status == messageReportStatusText(status) &&
			len(view.status) > 0,
			fmt.tprintf("%v: expected its reason and another try, got %v", status, view),
		)
		State_submitMessageReportDialog(&state)
	}
	State_messageReportDialogConnectionLost(&state, server)
	view = buildMessageReportDialogView(&state)
	messageReportTestExpect(view.status, MESSAGE_REPORT_CONNECTION_LOST_TEXT, "a lost connection")
	State_submitMessageReportDialog(&state)

	// A refusal that names nothing ends the wait, and the answer still counts if it comes.
	State_transportProtocolError(&state, server, "The database is away")
	view = buildMessageReportDialogView(&state)
	assert(
		!view.busy && view.canReport && view.status == "The database is away",
		fmt.tprintf("expected the refusal and another try, got %v", view),
	)
	view = result(&state, .Filed, noHandler = true)
	assert(
		view.filed &&
		view.statusTone == .Warning &&
		strings.contains(view.text, "nobody on this server can read it"),
		fmt.tprintf("expected the missing reader said, got %v", view),
	)

	// An edited message: the version on screen first, the older one a step away. The message is
	// deleted meanwhile, and the copy still goes out.
	messageReportTestEdit(&state, 11, 1, "second words")
	_ = State_openMessageReportDialog(&state, server, .Room, room, 11)
	view = buildMessageReportDialogView(&state)
	assert(
		view.preview == "second words" &&
		strings.has_prefix(view.versionLabel, "Edit 1") &&
		strings.contains(view.versionLabel, "what you see now") &&
		view.hasOlder &&
		!view.hasNewer,
		fmt.tprintf("expected the shown edit first, got %v", view),
	)
	State_messageReportDialogStep(&state, -1)
	State_messageReportDialogStep(&state, -1)
	view = buildMessageReportDialogView(&state)
	assert(
		view.preview == "first words" &&
		strings.has_prefix(view.versionLabel, "Original") &&
		!view.hasOlder &&
		view.hasNewer,
		fmt.tprintf("expected the original, got %v", view),
	)
	messageReportTestDelete(&state, 11)
	State_messageReportDialogPoll(&state)
	view = buildMessageReportDialogView(&state)
	assert(
		view.canReport &&
		view.preview == "first words" &&
		view.status == MESSAGE_REPORT_GONE_TEXT,
		fmt.tprintf("expected the copy kept after the delete, got %v", view),
	)
	State_submitMessageReportDialog(&state)
	messageReportTestExpect(
		messageReportTestLast(.ClientReportMessage).report.content,
		"first words",
		"the reported version",
	)
	view = result(&state, .Filed)
	assert(
		view.filed && view.statusTone == .Success,
		fmt.tprintf("expected a clear answer, got %v", view),
	)
	State_closeMessageReportDialog(&state)
	assert(!buildMessageReportDialogView(&state).visible, "expected the dialog closed")
}

// Delete, Kick and Ban under a report follow the reader's permissions and rank as everywhere
// else, and a ban by somebody who is no admin goes out with a reason only.
@(test)
testMessageReportButtonsFollowRank :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	state := messageReportTestState(false, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	defer State_deinit(&state)
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	expect :: proc(state: ^State, expected: string, what: string, loc := #caller_location) {
		row := buildMessageReportsView(state, MESSAGE_REPORT_TEST_SERVER).rows[0]
		drawn := make([dynamic]string, context.temp_allocator)
		for control in ([?]AdminControl{row.deleteMessage, row.kick, row.ban}) {
			if len(control.label) == 0 || control.hidden {
				continue
			}
			suffix := control.enabled ? "" : fmt.tprintf(" (%s)", control.reason)
			append(&drawn, fmt.tprintf("%s%s", control.label, suffix))
		}
		got := strings.join(drawn[:], " ", context.temp_allocator)
		assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got), loc)
	}
	permissions :: proc(state: ^State, permissions: common.ServerPermissions) {
		event := ClientTransportRuntimeEvent {
			kind        = .AccountUpdated,
			serverID    = MESSAGE_REPORT_TEST_SERVER,
			nickname    = strings.clone("self"),
			permissions = permissions,
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	expect(&state, "Delete message…", "without a permission over accounts")
	permissions(&state, {.KickMembers})
	expect(&state, "Delete message… Kick…", "with Kick people")
	permissions(&state, {.KickMembers, .BanMembers})
	expect(&state, "Delete message… Kick… Ban…", "with both")

	// The confirmation is the Members table's: a ban needs a reason, a kick does not.
	ctx: ui.Context
	action := MessageReportsAction {
		kind     = .Ban,
		reportID = 7,
		userID   = MESSAGE_REPORT_TEST_PEER,
	}
	_ = runMessageReportsAction(&state, &ctx, server, action)
	confirm := buildAdminSectionView(&state, server).confirm
	assert(
		confirm.kind == .Ban &&
		confirm.fieldLabel == "Reason (required)" &&
		strings.has_prefix(confirm.note, MESSAGE_REPORT_UNVERIFIED_TEXT),
		fmt.tprintf("expected the ban's confirmation to want a reason, got %v", confirm),
	)
	assert(
		!State_submitAdminConfirm(&state) && adminSendBridgeTestCount == 0,
		"expected no ban without a reason",
	)
	append(&state.serverSettings.adminConfirm.text, "spam in #general")
	assert(
		State_submitAdminConfirm(&state) &&
		adminSendBridgeTestLast.action == .Ban &&
		adminSendBridgeTestLast.userID == MESSAGE_REPORT_TEST_PEER &&
		adminSendBridgeTestLast.flag &&
		adminSendBridgeTestReason == "spam in #general",
		"expected the ban to go out with its reason",
	)
	action.kind = .Kick
	_ = runMessageReportsAction(&state, &ctx, server, action)
	assert(
		State_submitAdminConfirm(&state) &&
		adminSendBridgeTestLast.action == .Kick &&
		adminSendBridgeTestReason == "",
		"expected the kick to go out without one",
	)

	// Somebody who does not rank below: the server leaves the report out of the next answer.
	messageReportTestUser(&state, MESSAGE_REPORT_TEST_PEER, 3)
	messageReportTestLater(&state)
	messageReportTestPage(&state, server, messageReportTestSimple(7), openCount = 1)
	expect(
		&state,
		fmt.tprintf("Kick… (%s) Ban… (%s)", ADMIN_REASON_OUTRANKED, ADMIN_REASON_OUTRANKED),
		"an equal",
	)
	_ = runMessageReportsAction(&state, &ctx, server, action)
	assert(
		buildAdminSectionView(&state, server).confirm.kind == .None,
		"expected no confirmation for an equal",
	)
}

// The Reports page: what a report shows, the controls an admin and a moderator get, closing with
// a note, deleting in two clicks, and the report that outlives its message and its files.
@(test)
testMessageReportsPageControls :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestHoldChanges(t)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	for isAdmin in ([]bool{true, false}) {
		state := messageReportTestState(
			isAdmin,
			common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages},
		)
		defer State_deinit(&state)
		clear(&messageReportTestDeletes)
		entry := messageReportTestWithFile(&state, 7)
		messageReportTestPage(&state, server, entry, openCount = 1)
		view := buildMessageReportsView(&state, server)
		row := view.rows[0]
		assert(
			view.openCount == 1 &&
			row.place == "#secret" &&
			row.people == "From peer · reported by other" &&
			row.showText &&
			row.text == "text" &&
			strings.contains(row.verdict, "not compared keys") &&
			len(row.files) == 1 &&
			row.files[0].title == "notes.txt" &&
			row.files[0].canSave &&
			row.close.enabled &&
			row.deleteMessage.enabled &&
			row.removeFiles == isAdmin &&
			// The moderator's role has neither permission: testMessageReportButtonsFollowRank.
			row.kick.hidden != isAdmin &&
			row.ban.hidden != isAdmin,
			fmt.tprintf("expected the report with this account's controls, got %v", row),
		)

		// An admin's members come first, so the count also stands above them; a moderator has
		// only the list.
		section := buildAdminSectionView(&state, server)
		assert(
			section.visible &&
			section.showReports &&
			section.openReports == 1 &&
			section.reportsLine == isAdmin,
			fmt.tprintf("expected the count above an admin's members, got %v", section.reportsLine),
		)

		// Close report… with a note; a refusal stays in the form.
		State_openMessageReportClose(&state, server, 7)
		reports := State_messageReports(&state, server)
		append(&reports.page.note, " spoke to them ")
		State_submitMessageReportClose(&state, server)
		State_submitMessageReportClose(&state, server)
		close := messageReportTestLast(.ClientCloseMessageReport).close
		assert(
			close.reportId == 7 && close.note == "spoke to them",
			fmt.tprintf("expected the note trimmed, got %v", close),
		)
		State_messageReportsProtocolError(&state, server, common.MESSAGE_REPORT_CLOSED_MESSAGE)
		row = buildMessageReportsView(&state, server).rows[0]
		assert(
			row.closing &&
			!row.closeBusy &&
			row.closeError == common.MESSAGE_REPORT_CLOSED_MESSAGE,
			fmt.tprintf("expected the refusal in the form, got %v", row),
		)

		// The database is away (#276): the refusal names nothing, so the close and the list
		// that wait for an answer can both be tried again.
		State_submitMessageReportClose(&state, server)
		_ = State_requestMessageReports(&state, server, false)
		assert(buildMessageReportsView(&state, server).pending, "expected the list asked for")
		State_transportProtocolError(&state, server, "The database is away")
		refused := buildMessageReportsView(&state, server)
		assert(
			!refused.pending &&
			refused.error == "The database is away" &&
			!refused.rows[0].closeBusy &&
			refused.rows[0].closeError == "The database is away",
			fmt.tprintf("expected both waits ended with the reason, got %v", refused),
		)
		_ = State_requestMessageReports(&state, server, false)
		again := buildMessageReportsView(&state, server)
		assert(again.pending && again.error == "", "expected the reason gone with a new request")
		State_cancelMessageReportClose(&state, server)

		// Delete message… arms, Delete for everyone sends and asks for this report again.
		State_pressDeleteReportedMessage(&state, server, 7)
		row = buildMessageReportsView(&state, server).rows[0]
		assert(
			row.deleteArmed && len(messageReportTestDeletes) == 0,
			"expected the first click to arm only",
		)
		State_pressDeleteReportedMessage(&state, server, 7)
		assert(
			len(messageReportTestDeletes) == 1 &&
			messageReportTestDeletes[0] == 1007 &&
			messageReportTestLast(.ClientListMessageReports).list == {beforeId = 8},
			fmt.tprintf("expected the delete and a page from 7, got %v", messageReportTestDeletes),
		)
		refusal := common.messageRefusal("Message not found", 1007, context.temp_allocator)
		State_messageReportsProtocolError(&state, server, refusal)
		messageReportTestExpect(
			buildMessageReportsView(&state, server).rows[0].error,
			refusal,
			"the refused delete",
		)

		// The message is deleted: the report keeps its words, and its files are gone once the
		// server says so (testMessageReportsKeepWhatTheSenderDeleted has the rest).
		messageReportTestDelete(&state, 1007)
		entry = messageReportTestWithFile(
			&state,
			7,
			messageDeleted = true,
			fileRemoved = true,
		)
		messageReportTestPage(&state, server, entry, openCount = 1)
		row = buildMessageReportsView(&state, server).rows[0]
		assert(
			row.showText &&
			row.text == "text" &&
			strings.contains(row.version, "deleted since") &&
			len(row.deleteMessage.label) == 0 &&
			len(row.keptNote) == 0 &&
			!row.files[0].canSave &&
			row.files[0].state == .Removed &&
			row.files[0].status == common.ATTACHMENT_REMOVED_MISSING_MESSAGE,
			fmt.tprintf("expected the report to outlive its message, got %v", row),
		)
	}
}

// The files of a message its sender deleted stay for whoever handles a report of it (#316), and go
// with the last one. Which of the two it is the server says, so the client asks again.
@(test)
testMessageReportsKeepWhatTheSenderDeleted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	only :: proc(state: ^State, closed := false) -> MessageReportRowView {
		State_messageReports(state, MESSAGE_REPORT_TEST_SERVER).page.showClosed = closed
		rows := buildMessageReportsView(state, MESSAGE_REPORT_TEST_SERVER).rows
		assert(len(rows) == 1 && len(rows[0].files) == 1, fmt.tprintf("expected one: %v", rows))
		return rows[0]
	}
	dialogText :: proc(state: ^State) -> string {
		ref := AttachmentFileRef {
			serverID = MESSAGE_REPORT_TEST_SERVER,
			reportID = 7,
		}
		assert(State_openAttachmentRemoveDialog(state, ref), "expected the confirmation open")
		defer State_closeAttachmentRemoveDialog(state)
		return buildAttachmentRemoveDialogView(state).text
	}
	for kind in ([]common.MessageEditsKind{.Room, .Direct}) {
		state := messageReportTestState(true)
		defer State_deinit(&state)
		messageReportTestPage(
			&state,
			server,
			messageReportTestWithFile(&state, 7, kind),
			openCount = 1,
		)
		messageReportTestLater(&state)
		row := only(&state)
		assert(
			row.files[0].canSave && len(row.keptNote) == 0,
			fmt.tprintf("expected a file and nothing said about it, got %v", row),
		)
		assert(
			strings.contains(dialogText(&state), "The message stays"),
			"expected the message to stay without its file",
		)

		// A delete of another message, also of one that has the same number in the other table,
		// then this one's, with the notice about its file.
		sent := len(messageReportTestSends)
		messageReportTestDelete(&state, 1008, kind)
		messageReportTestDelete(&state, 1007, kind == .Room ? .Direct : .Room)
		assert(len(messageReportTestSends) == sent, "expected nothing asked for another message")
		messageReportTestDelete(&state, 1007, kind)
		removed := ClientTransportRuntimeEvent {
			kind = .AttachmentRemoved,
			serverID = server,
			attachmentRemoved = {
				blobId = {0 = 7},
				roomId = kind == .Room ? common.GENERAL_ROOM_ID : 0,
				senderId = MESSAGE_REPORT_TEST_PEER,
				recipientId = kind == .Room ? 0 : MESSAGE_REPORT_TEST_OTHER,
				kind = .MessageDeleted,
			},
		}
		State_applyRuntimeEvent(&state, &removed)
		row = only(&state)
		assert(
			len(messageReportTestSends) == sent + 1 &&
			messageReportTestLast(.ClientListMessageReports).list == {} &&
			strings.contains(row.version, "deleted since") &&
			row.files[0].canSave &&
			len(row.keptNote) == 0,
			fmt.tprintf("expected the list asked for and nothing promised, got %v", row),
		)
		assert(
			!strings.contains(dialogText(&state), "The message stays"),
			"expected nothing said about a message that is gone, before the list is there again",
		)
		kept := messageReportTestWithFile(&state, 7, kind, messageDeleted = true)
		messageReportTestPage(&state, server, kept, openCount = 1)
		row = only(&state)
		assert(
			row.files[0].canSave &&
			row.keptNote == MESSAGE_REPORT_FILES_KEPT_NOTE &&
			len(row.deleteMessage.label) == 0,
			fmt.tprintf("expected the file there and why, got %v", row),
		)
		assert(
			strings.contains(dialogText(&state), ATTACHMENT_REMOVE_KEPT_FILE_TEXT) &&
			!strings.contains(dialogText(&state), "The message stays"),
			fmt.tprintf("expected the text for a kept file, got %q", dialogText(&state)),
		)

		// The report is closed: the file goes, unless another report is open.
		messageReportTestPage(&state, server, closed = true)
		messageReportTestLater(&state)
		sent = len(messageReportTestSends)
		messageReportTestChanged(&state, 7, true, MESSAGE_REPORT_TEST_SELF)
		row = only(&state, closed = true)
		assert(
			len(messageReportTestSends) == sent + 1 &&
			messageReportTestLast(.ClientListMessageReports).list == {closed = true} &&
			len(row.keptNote) == 0,
			fmt.tprintf("expected the closed list asked for, got %v", row),
		)
		gone := messageReportTestWithFile(
			&state,
			7,
			kind,
			messageDeleted = true,
			fileRemoved = true,
		)
		gone.closedAt = strings.clone("2026-12-24 12:00:00+00")
		messageReportTestPage(&state, server, gone, closed = true)
		row = only(&state, closed = true)
		assert(
			!row.files[0].canSave &&
			row.files[0].status == common.ATTACHMENT_REMOVED_MISSING_MESSAGE &&
			len(row.keptNote) == 0,
			fmt.tprintf("expected the file gone with the report, got %v", row),
		)
	}

	// A closed report says nothing new about a message that is still there.
	state := messageReportTestState(true)
	defer State_deinit(&state)
	messageReportTestPage(&state, server, messageReportTestWithFile(&state, 7), openCount = 1)
	messageReportTestPage(&state, server, closed = true)
	messageReportTestLater(&state)
	sent := len(messageReportTestSends)
	messageReportTestChanged(&state, 7, true, MESSAGE_REPORT_TEST_SELF)
	assert(len(messageReportTestSends) == sent, "expected nothing asked for a message still there")
	// An admin's removal is no guess: the file is gone at once, with its reason.
	result := ClientTransportRuntimeEvent {
		kind        = .AdminActionResult,
		serverID    = server,
		adminAction = .RemoveAttachment,
		blobID      = {0 = 7},
		message     = strings.clone("Removed"),
	}
	State_applyRuntimeEvent(&state, &result)
	ClientTransportRuntimeEvent_deinit(&result)
	row := only(&state, closed = true)
	assert(
		!row.files[0].canSave && row.files[0].status == common.ATTACHMENT_REMOVED_MESSAGE,
		fmt.tprintf("expected the removed file named, got %v", row),
	)
}

// An admin who is reported removes a file of their own message (#316). It stays for whoever handles
// the report, in front of whom the message may be, so that they hear of it, or not.
@(test)
testMessageReportsKeepWhatTheSenderRemoved :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	only :: proc(state: ^State, closed := false) -> MessageReportRowView {
		State_messageReports(state, MESSAGE_REPORT_TEST_SERVER).page.showClosed = closed
		rows := buildMessageReportsView(state, MESSAGE_REPORT_TEST_SERVER).rows
		assert(len(rows) == 1 && len(rows[0].files) > 0, fmt.tprintf("expected one: %v", rows))
		return rows[0]
	}
	// The notice about a file, and how often the open list was asked for on it.
	notice :: proc(state: ^State, blob: u8, kind: common.AttachmentRemovalKind) -> int {
		sent := len(messageReportTestSends)
		event := ClientTransportRuntimeEvent {
			kind = .AttachmentRemoved,
			serverID = MESSAGE_REPORT_TEST_SERVER,
			attachmentRemoved = {
				blobId = {0 = blob},
				roomId = common.GENERAL_ROOM_ID,
				senderId = MESSAGE_REPORT_TEST_PEER,
				kind = kind,
			},
		}
		State_applyRuntimeEvent(state, &event)
		for request in messageReportTestSends[sent:] {
			assert(
				request.messageType == .ClientListMessageReports && request.list == {},
				fmt.tprintf("expected only the open list asked for, got %v", request),
			)
		}
		return len(messageReportTestSends) - sent
	}
	for hears in ([]bool{true, false}) {
		state := messageReportTestState(true)
		defer State_deinit(&state)
		messageReportTestPage(
			&state,
			server,
			messageReportTestWithFile(&state, 7),
			openCount = 1,
		)
		messageReportTestLater(&state)
		if hears {
			assert(notice(&state, 9, .Admin) == 0, "expected nothing asked for another file")
			asked := notice(&state, 7, .Admin)
			row := only(&state)
			assert(
				asked == 1 && row.files[0].canSave && len(row.keptNote) == 0,
				fmt.tprintf("expected the list asked for and no guess, got %v", row),
			)
		}
		kept := messageReportTestWithFile(&state, 7, byHand = true)
		messageReportTestPage(&state, server, kept, openCount = 1)
		row := only(&state)
		assert(
			row.files[0].canSave &&
			row.keptNote == MESSAGE_REPORT_REMOVED_FILE_KEPT_NOTE &&
			!strings.contains(row.version, "deleted since"),
			fmt.tprintf("expected the file there and why, got %v", row),
		)
		ref := AttachmentFileRef {
			serverID = server,
			reportID = 7,
		}
		assert(State_openAttachmentRemoveDialog(&state, ref), "expected the confirmation open")
		text := buildAttachmentRemoveDialogView(&state).text
		State_closeAttachmentRemoveDialog(&state)
		assert(
			strings.contains(text, ATTACHMENT_REMOVE_KEPT_FILE_TEXT) &&
			!strings.contains(text, "The message stays"),
			fmt.tprintf("expected the text for a kept file, got %q", text),
		)

		// The sender deletes the message as well: this file stays for the first reason, and with
		// another one that the delete took along the note is about them all.
		kept = messageReportTestWithFile(&state, 7, messageDeleted = true, byHand = true)
		messageReportTestPage(&state, server, kept, openCount = 1)
		messageReportTestExpect(
			only(&state).keptNote,
			MESSAGE_REPORT_REMOVED_FILE_KEPT_NOTE,
			"the only file, removed before the delete",
		)
		kept = messageReportTestWithFile(
			&state,
			7,
			messageDeleted = true,
			byHand = true,
			two = true,
		)
		messageReportTestPage(&state, server, kept, openCount = 1)
		row = only(&state)
		assert(
			row.keptNote == MESSAGE_REPORT_FILES_KEPT_NOTE &&
			row.files[0].canSave &&
			row.files[1].canSave,
			fmt.tprintf("expected both files there, got %v", row),
		)

		// Closed: whether the file is there still is asked again, as after a delete.
		kept = messageReportTestWithFile(&state, 7, byHand = true)
		messageReportTestPage(&state, server, kept, openCount = 1)
		messageReportTestPage(&state, server, closed = true)
		messageReportTestLater(&state)
		sent := len(messageReportTestSends)
		messageReportTestChanged(&state, 7, true, MESSAGE_REPORT_TEST_SELF)
		row = only(&state, closed = true)
		assert(
			len(messageReportTestSends) == sent + 1 &&
			messageReportTestLast(.ClientListMessageReports).list == {closed = true} &&
			len(row.keptNote) == 0,
			fmt.tprintf("expected the closed list asked for, got %v", row),
		)
		gone := messageReportTestWithFile(&state, 7, fileRemoved = true, byHand = true)
		gone.closedAt = strings.clone("2026-12-24 12:00:00+00")
		messageReportTestPage(&state, server, gone, closed = true)
		row = only(&state, closed = true)
		assert(
			!row.files[0].canSave &&
			row.files[0].status == common.ATTACHMENT_REMOVED_MESSAGE &&
			len(row.keptNote) == 0,
			fmt.tprintf("expected the file gone with the report, got %v", row),
		)
	}

	// Another admin's removal gives the same notice, and the server's answer says that it is gone.
	// A file that the server lost needs no question.
	for kind in ([]common.AttachmentRemovalKind{.Admin, .Missing}) {
		state := messageReportTestState(true)
		defer State_deinit(&state)
		messageReportTestPage(
			&state,
			server,
			messageReportTestWithFile(&state, 7),
			openCount = 1,
		)
		messageReportTestLater(&state)
		asked := notice(&state, 7, kind)
		if kind == .Admin {
			gone := messageReportTestWithFile(&state, 7, fileRemoved = true, byHand = true)
			messageReportTestPage(&state, server, gone, openCount = 1)
		}
		row := only(&state)
		assert(
			asked == (kind == .Admin ? 1 : 0) &&
			!row.files[0].canSave &&
			row.files[0].status == common.attachmentRemovedMessage(kind) &&
			len(row.keptNote) == 0,
			fmt.tprintf("%v: expected the file gone after %d requests: %v", kind, asked, row),
		)
	}

	// The report is closed before the answer: what became of the file is asked for there.
	state := messageReportTestState(true)
	defer State_deinit(&state)
	messageReportTestPage(&state, server, messageReportTestWithFile(&state, 7), openCount = 1)
	messageReportTestPage(&state, server, closed = true)
	messageReportTestLater(&state)
	assert(notice(&state, 7, .Admin) == 1, "expected the open list asked for")
	messageReportTestLater(&state)
	messageReportTestChanged(&state, 7, true, MESSAGE_REPORT_TEST_SELF)
	assert(
		messageReportTestLast(.ClientListMessageReports).list == {closed = true},
		"expected the closed list asked for",
	)
}

// The harness prints what this client found out: a report's text only once it is verified.
@(test)
testHeadlessMessageReports :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	messageReportTestBegin(t, MESSAGE_REPORT_TEST_SERVER)
	server := MESSAGE_REPORT_TEST_SERVER
	reporter := messageReportTestState(false)
	defer State_deinit(&reporter)
	messageReportTestChat(&reporter, MESSAGE_REPORT_TEST_PEER, 11, "words")
	report := messageReportTestFile(&reporter, 11, "rude")

	builder := strings.builder_make()
	harness := testHeadlessHarness(&builder, server)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	State_deinit(&harness.state)
	harness.state = messageReportTestState(true)
	testMessageSigner(&harness.state, server, 0)
	run :: proc(harness: ^HeadlessHarness, builder: ^strings.Builder, line: string) -> string {
		headlessHandleLine(harness, line)
		return testHeadlessTakeOutput(builder)
	}
	deliver :: proc(harness: ^HeadlessHarness, event: ^ClientTransportRuntimeEvent) {
		headlessHandleRuntimeEvent(harness, event)
		ClientTransportRuntimeEvent_deinit(event)
	}

	messageReportTestChat(&harness.state, MESSAGE_REPORT_TEST_SELF, 9, "mine")
	for line in ([]string {
			"msg-report room 1 11 --edit zero",
			"msg-report room 1 11 --fly",
			"msg-report hall 1 11",
			"msg-report room 1 9",
			"reports maybe",
			"report-close x",
			"report-delete 5",
		}) {
		output := run(&harness, &builder, line)
		assert(
			strings.contains(output, `"error"`),
			fmt.tprintf("%s: expected an error, got %s", line, output),
		)
	}
	output := run(&harness, &builder, "reports open 7")
	assert(
		strings.contains(output, `"ok":true`) &&
		messageReportTestLast(.ClientListMessageReports).list == {beforeId = 7},
		fmt.tprintf("expected the page asked for, got %s", output),
	)
	output = run(&harness, &builder, "report-close 3 all good now")
	assert(
		strings.contains(output, `"reportID":3`) &&
		messageReportTestLast(.ClientCloseMessageReport).close ==
			{reportId = 3, note = "all good now"},
		fmt.tprintf("expected the close with its note, got %s", output),
	)

	page := ClientTransportRuntimeEvent {
		kind = .MessageReportsReceived,
		serverID = server,
		messageReports = {openCount = 1},
	}
	append(
		&page.messageReports.entries,
		messageReportTestEntry(report, 3, MESSAGE_REPORT_TEST_PEER, MESSAGE_REPORT_TEST_OTHER),
	)
	deliver(&harness, &page)
	output = testHeadlessTakeOutput(&builder)
	assert(
		strings.contains(output, `"event":"message_reports"`) &&
		strings.contains(output, `"check":"pending","verdict":"none","content":""`) &&
		strings.contains(output, `"reason":"rude"`) &&
		!strings.contains(output, "words"),
		fmt.tprintf("expected a pending report without its text, got %s", output),
	)
	testMessageSigner(&harness.state, server, MESSAGE_REPORT_TEST_PEER)
	State_messageReportsKeysChanged(&harness.state, server)
	headlessWriteSettledReports(&harness, server)
	headlessWriteSettledReports(&harness, server)
	output = testHeadlessTakeOutput(&builder)
	assert(
		strings.count(output, `"event":"message_report_checked"`) == 1 &&
		strings.contains(output, `"check":"verified","verdict":"verified","content":"words"`),
		fmt.tprintf("expected the settled report once, got %s", output),
	)
	changed := ClientTransportRuntimeEvent {
		kind = .MessageReportChanged,
		serverID = server,
		messageReportChanged = {
			reportId = 3,
			closed = true,
			closedById = MESSAGE_REPORT_TEST_SELF,
			closedAt = strings.clone("2026-12-24 12:00:00+00"),
		},
	}
	deliver(&harness, &changed)
	testExpectString(
		t,
		testHeadlessTakeOutput(&builder),
		`{"event":"message_report_changed","serverID":1471,"reportID":3,"closed":true,` +
		`"closedByID":60,"openCount":0}` +
		"\n",
		"the change",
	)
}
