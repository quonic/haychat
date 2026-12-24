package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import SDL "vendor:sdl3"
import "ui"

// The edit and delete GUI's view models (#76 M3, message_edit_ui.odin): the menu entries per
// case, the edit marker and tombstone lines, the inline edit's state machine with the draft
// left alone, the delete confirmation, the edit history rows and the conversation preview.

MESSAGE_EDIT_UI_TEST_SERVER :: 994
MESSAGE_EDIT_UI_TEST_SELF :: 60
MESSAGE_EDIT_UI_TEST_PEER :: 61

// The sends the stubbed bridge saw. Guarded by messageChangeSendBridgeTestMutex.
@(private = "file")
messageEditUITestSends: [dynamic]MessageChangeSend

@(private = "file")
messageEditUITestBridge :: proc(
	transport: ^ClientServerTransport,
	send: MessageChangeSend,
) -> bool {
	copied := send
	copied.roomEdit.content = strings.clone(send.roomEdit.content, context.temp_allocator)
	copied.directEdit.content = strings.clone(send.directEdit.content, context.temp_allocator)
	append(&messageEditUITestSends, copied)
	testNoteChangeSigner(send)
	return true
}

// Sends go to messageEditUITestSends until the test ends, also by a failed assert.
@(private = "file")
messageEditUITestBegin :: proc(t: ^testing.T) {
	testHoldLock(t, &messageChangeSendBridgeTestMutex, proc() {
		messageChangeSendBridge = ClientServerTransport_sendMessageChange
		delete(messageEditUITestSends)
		messageEditUITestSends = nil
	})
	messageChangeSendBridge = messageEditUITestBridge
}

// Signed in (an admin or not) with #general listed with the default grants, and the peer known.
@(private = "file")
messageEditUITestState :: proc(isAdmin: bool) -> State {
	state := testUpdateStateForServer(testDirectServer(MESSAGE_EDIT_UI_TEST_SERVER))
	testApplyConnectedAs(&state, MESSAGE_EDIT_UI_TEST_SERVER, MESSAGE_EDIT_UI_TEST_SELF, isAdmin)
	testMessageSigner(&state, MESSAGE_EDIT_UI_TEST_SERVER, MESSAGE_EDIT_UI_TEST_SELF)
	event := ClientTransportRuntimeEvent {
		kind     = .RoomListReceived,
		serverID = MESSAGE_EDIT_UI_TEST_SERVER,
	}
	append(
		&event.rooms,
		common.RoomSummary {
			id = common.GENERAL_ROOM_ID,
			name = strings.clone("general"),
			description = strings.clone(""),
			roomType = .ChatAndVoice,
			myPermissions = common.ROOM_PERMISSIONS_DEFAULT,
		},
	)
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	testApplyUserList(
		&state,
		MESSAGE_EDIT_UI_TEST_SERVER,
		{id = MESSAGE_EDIT_UI_TEST_SELF, nickname = "self", isOnline = true},
		{id = MESSAGE_EDIT_UI_TEST_PEER, nickname = "peer", isOnline = true},
	)
	return state
}

@(private = "file")
messageEditUITestRoomMessage :: proc(state: ^State, senderID, messageID: int, content: string) {
	testApplyRoomChat(
		state,
		MESSAGE_EDIT_UI_TEST_SERVER,
		common.GENERAL_ROOM_ID,
		senderID,
		messageID,
		content,
		senderID == MESSAGE_EDIT_UI_TEST_SELF ? "self" : "peer",
	)
}

@(private = "file")
messageEditUITestEntries :: proc(state: ^State) -> string {
	view := buildContextMenu(state, {})
	if !view.visible {
		return ""
	}
	builder := strings.builder_make(context.temp_allocator)
	for entry, index in view.entries {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		if entry.separatorBefore {
			strings.write_string(&builder, "|")
		}
		strings.write_string(&builder, entry.label)
		if entry.danger {
			strings.write_byte(&builder, '!')
		}
		if !entry.enabled {
			strings.write_string(&builder, " (off)")
		}
	}
	return strings.to_string(builder)
}

@(private = "file")
messageEditUITestRoomEntry :: proc(state: ^State, messageID: int) -> ^RoomMessageEntry {
	entry := State_roomMessageEntry(
		state,
		MESSAGE_EDIT_UI_TEST_SERVER,
		common.GENERAL_ROOM_ID,
		messageID,
	)
	assert(entry != nil, fmt.tprintf("expected message %d cached", messageID))
	return entry
}

// A room edit of messageID signed by signerID as the message's author senderID.
@(private = "file")
messageEditUITestEdit :: proc(
	state: ^State,
	senderID, signerID, messageID, editID: int,
	content: string,
) -> common.MessageEdit {
	entry := messageEditUITestRoomEntry(state, messageID)
	serverKey, privateKey := testMessageSigner(state, MESSAGE_EDIT_UI_TEST_SERVER, signerID)
	edit := common.MessageEdit {
		id              = editID,
		clientMessageId = testMessageClientID(2000 + editID, 7),
		timestamp       = strings.clone("2026-11-19 10:05:00+00"),
		content         = strings.clone(content),
	}
	ok: bool
	edit.signature, ok = common.signRoomMessageEdit(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = common.GENERAL_ROOM_ID,
			senderUserID = senderID,
			original = entry.clientMessageId,
			edit = edit.clientMessageId,
		},
		content,
		privateKey,
	)
	assert(ok, "expected the test edit to sign")
	return edit
}

@(private = "file")
messageEditUITestApplyEdit :: proc(
	state: ^State,
	senderID, messageID, editCount: int,
	edit: common.MessageEdit,
) {
	event := ClientTransportRuntimeEvent {
		kind        = .MessageEdited,
		serverID    = MESSAGE_EDIT_UI_TEST_SERVER,
		editKind    = .Room,
		roomID      = common.GENERAL_ROOM_ID,
		senderID    = senderID,
		messageID   = messageID,
		editCount   = editCount,
		messageEdit = edit,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// A tombstone of a room message, signed by its author when signed is set (D6).
@(private = "file")
messageEditUITestApplyDelete :: proc(state: ^State, senderID, messageID: int, signed: bool) {
	deletion := common.MessageDeletion {
		deletedAt = strings.clone("d"),
	}
	if signed {
		entry := messageEditUITestRoomEntry(state, messageID)
		serverKey, privateKey := testMessageSigner(state, MESSAGE_EDIT_UI_TEST_SERVER, senderID)
		ok: bool
		deletion.signature, ok = common.signRoomMessageDelete(
			common.MessageChangeFields {
				serverIdentityPublicKey = serverKey,
				conversationID = common.GENERAL_ROOM_ID,
				senderUserID = senderID,
				original = entry.clientMessageId,
			},
			privateKey,
		)
		assert(ok, "expected the test delete to sign")
	}
	event := ClientTransportRuntimeEvent {
		kind            = .MessageDeleted,
		serverID        = MESSAGE_EDIT_UI_TEST_SERVER,
		editKind        = .Room,
		roomID          = common.GENERAL_ROOM_ID,
		senderID        = senderID,
		messageID       = messageID,
		messageDeletion = deletion,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
messageEditUITestExpect :: proc(t: ^testing.T, actual, expected: string, what: string) {
	testing.expectf(t, actual == expected, "%s: expected %q, got %q", what, expected, actual)
}

// The rights per case (pure): the author edits what opened and may be sent, deletes what is not
// a tombstone; an admin, or a holder of ManageMessages, deletes others' room messages only (D5);
// nothing while disconnected.
@(test)
testMessageChangeRightsPerCase :: proc(t: ^testing.T) {
	Case :: struct {
		facts:                         MessageChangeFacts,
		canEdit, canDelete, canAdmin:  bool,
		what:                          string,
	}
	cases := [?]Case {
		{{kind = .Room, own = true, opened = true, connected = true, roomSends = true},
			true, true, false, "own room message"},
		{{kind = .Room, own = true, opened = true, connected = true, roomSends = false},
			false, true, false, "own message in a read-only room"},
		{{kind = .Room, own = true, opened = false, connected = true, roomSends = true},
			false, true, false, "own sealed message that did not open"},
		{{kind = .Room, own = true, opened = true, connected = false, roomSends = true},
			false, false, false, "not connected"},
		{{kind = .Room, own = true, deleted = true, opened = true, connected = true},
			false, false, false, "a tombstone"},
		{{kind = .Room, opened = true, connected = true, roomSends = true},
			false, false, false, "someone else's room message"},
		{{kind = .Room, opened = true, connected = true, moderates = true},
			false, false, true, "a moderator on someone else's room message"},
		{{kind = .Room, deleted = true, connected = true, moderates = true},
			false, false, false, "a moderator on a tombstone"},
		{{kind = .Direct, own = true, opened = true, connected = true},
			true, true, false, "own direct message"},
		{{kind = .Direct, opened = true, connected = true, moderates = true},
			false, false, false, "a moderator on the peer's direct message (D5)"},
	}
	for c in cases {
		rights := messageChangeRightsFor(c.facts)
		testing.expectf(
			t,
			rights.canEdit == c.canEdit &&
			rights.canDelete == c.canDelete &&
			rights.canAdminDelete == c.canAdmin,
			"%s: expected edit %v delete %v admin %v, got %v",
			c.what,
			c.canEdit,
			c.canDelete,
			c.canAdmin,
			rights,
		)
	}
}

// The message menu: Edit message and Delete message… on your own messages, Delete message… for
// admins on others' room messages only, nothing for a tombstone; each action opens what it
// says.
@(test)
testMessageMenuOffersEditAndDelete :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for isAdmin in ([2]bool{false, true}) {
		state := messageEditUITestState(isAdmin)
		defer State_deinit(&state)
		server := MESSAGE_EDIT_UI_TEST_SERVER
		room := common.GENERAL_ROOM_ID
		messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_SELF, 10, "mine")
		messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 11, "theirs")
		testApplyDirectMessage(
			&state,
			server,
			20,
			MESSAGE_EDIT_UI_TEST_SELF,
			MESSAGE_EDIT_UI_TEST_PEER,
			"my dm",
		)
		testApplyDirectMessage(
			&state,
			server,
			21,
			MESSAGE_EDIT_UI_TEST_PEER,
			MESSAGE_EDIT_UI_TEST_SELF,
			"their dm",
		)

		State_openContextMenu(&state, MessageMenuTarget{server, .Room, room, 10}, {})
		messageEditUITestExpect(
			t,
			messageEditUITestEntries(&state),
			"Copy message,Copy name,Quote,|Edit message,Delete message…!",
			"your own room message",
		)
		State_openContextMenu(&state, MessageMenuTarget{server, .Room, room, 11}, {})
		want := "Copy message,Copy name,Quote,|Send message to sender,|Report message…"
		if isAdmin {
			want =
				"Copy message,Copy name,Quote,|Send message to sender,|Report message…," +
				"Delete message…!"
		}
		messageEditUITestExpect(t, messageEditUITestEntries(&state), want, "someone else's")
		State_openContextMenu(
			&state,
			MessageMenuTarget{server, .Direct, MESSAGE_EDIT_UI_TEST_PEER, 20},
			{},
		)
		messageEditUITestExpect(
			t,
			messageEditUITestEntries(&state),
			"Copy message,Copy name,Quote,|Edit message,Delete message…!",
			"your own direct message",
		)
		// D5: never an admin delete of a direct message.
		State_openContextMenu(
			&state,
			MessageMenuTarget{server, .Direct, MESSAGE_EDIT_UI_TEST_PEER, 21},
			{},
		)
		messageEditUITestExpect(
			t,
			messageEditUITestEntries(&state),
			"Copy message,Copy name,Quote,|Report message…",
			"the peer's direct message",
		)

		if isAdmin {
			// The admin's Delete message… opens the confirmation on the admin path.
			State_openContextMenu(&state, MessageMenuTarget{server, .Room, room, 11}, {})
			_ = State_runContextMenuAction(&state, .AdminDeleteMessage, time.tick_now())
			dialog := state.messageDeleteDialog
			assert(
				dialog.open && dialog.asAdmin && dialog.messageID == 11,
				fmt.tprintf("expected the admin confirmation for 11, got %v", dialog),
			)
			view := buildMessageDeleteDialogView(&state)
			assert(
				strings.contains(view.text, MESSAGE_REMOVED_BY_SERVER_TEXT) &&
				strings.contains(view.text, "edit history"),
				fmt.tprintf("expected the admin text to say what members see, got %q", view.text),
			)
			State_closeMessageDeleteDialog(&state)
		}

		// Edit message starts the inline edit; Delete message… opens the author's confirmation.
		State_openContextMenu(&state, MessageMenuTarget{server, .Room, room, 10}, {})
		_ = State_runContextMenuAction(&state, .EditMessage, time.tick_now())
		editor := State_messageEditIn(&state, server, .Room, room)
		assert(
			editor != nil && editor.messageID == 10 && string(editor.text[:]) == "mine",
			"expected the inline edit of message 10 with its text",
		)
		State_cancelMessageEdit(&state)
		State_openContextMenu(&state, MessageMenuTarget{server, .Room, room, 10}, {})
		_ = State_runContextMenuAction(&state, .DeleteMessage, time.tick_now())
		assert(
			state.messageDeleteDialog.open && !state.messageDeleteDialog.asAdmin,
			"expected the author's delete confirmation",
		)
		view := buildMessageDeleteDialogView(&state)
		assert(
			strings.contains(view.text, MESSAGE_DELETED_TEXT) &&
			strings.contains(view.text, "edit history"),
			fmt.tprintf("expected the author's text, got %q", view.text),
		)
		State_closeMessageDeleteDialog(&state)

		// A tombstone keeps only Copy name (and the sender's conversation).
		messageEditUITestApplyDelete(&state, MESSAGE_EDIT_UI_TEST_SELF, 10, signed = true)
		State_openContextMenu(&state, MessageMenuTarget{server, .Room, room, 10}, {})
		messageEditUITestExpect(t, messageEditUITestEntries(&state), "Copy name", "a tombstone")
	}
}

// ManageMessages (protocol 45, #154): the menu offers Delete message… on others' messages as soon
// as the room list grants it and stops when it goes, and (protocol 47) only on the messages of
// people who rank below you, never an admin's; a confirmation left open sends nothing once the
// permission is gone.
@(test)
testMessageMenuFollowsManageMessages :: proc(t: ^testing.T) {
	messageEditUITestBegin(t)
	defer free_all(context.temp_allocator)
	ADMIN, EQUAL, LOWER :: 62, 63, 64
	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	room := common.GENERAL_ROOM_ID
	// The roles: admin, mods (one's own, and EQUAL's), helpers (LOWER's).
	testApplyRoles(&state, server, {"admin", {}}, {"mods", {}}, {"helpers", {}})
	mods, helpers := testRoleIDs(2, 3), testRoleIDs(3)
	testApplyUserList(
		&state,
		server,
		{id = MESSAGE_EDIT_UI_TEST_SELF, nickname = "self", isOnline = true, roleIds = mods},
		{id = MESSAGE_EDIT_UI_TEST_PEER, nickname = "peer", isOnline = true},
		{id = ADMIN, nickname = "boss", isOnline = true, isAdmin = true},
		{id = EQUAL, nickname = "equal", isOnline = true, roleIds = mods},
		{id = LOWER, nickname = "lower", isOnline = true, roleIds = helpers},
	)
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_SELF, 70, "mine")
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 71, "theirs")
	messageEditUITestRoomMessage(&state, ADMIN, 72, "the admin's")
	messageEditUITestRoomMessage(&state, EQUAL, 73, "an equal's")
	messageEditUITestRoomMessage(&state, LOWER, 74, "a helper's")

	grant :: proc(state: ^State, permissions: common.RoomPermissions) {
		summary := common.RoomSummary{id = common.GENERAL_ROOM_ID, name = "general"}
		summary.myPermissions = permissions
		testApplyNamedRooms(state, MESSAGE_EDIT_UI_TEST_SERVER, summary)
	}
	entries :: proc(state: ^State, messageID: int) -> string {
		State_openContextMenu(
			state,
			MessageMenuTarget{
				MESSAGE_EDIT_UI_TEST_SERVER,
				.Room,
				common.GENERAL_ROOM_ID,
				messageID,
			},
			{},
		)
		return messageEditUITestEntries(state)
	}
	MINE :: "Copy message,Copy name,Quote,|Edit message,Delete message…!"
	PLAIN :: "Copy message,Copy name,Quote,|Send message to sender,|Report message…"
	messageEditUITestExpect(t, entries(&state, 71), PLAIN, "a plain member")
	grant(&state, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	messageEditUITestExpect(
		t,
		entries(&state, 71),
		PLAIN + ",Delete message…!",
		"someone else's message with ManageMessages",
	)
	messageEditUITestExpect(t, entries(&state, 72), PLAIN, "an admin's message")
	messageEditUITestExpect(t, entries(&state, 73), PLAIN, "a message of someone who ranks equal")
	messageEditUITestExpect(
		t,
		entries(&state, 74),
		PLAIN + ",Delete message…!",
		"a message of someone with a lower role",
	)
	messageEditUITestExpect(t, entries(&state, 70), MINE, "your own, still signed")

	assert(
		!State_openMessageDeleteDialog(&state, server, .Room, room, 72, asAdmin = true) &&
		State_deleteRoomMessage(&state, server, room, 72, asAdmin = true) ==
			common.MESSAGE_OUTRANKED_MESSAGE,
		"expected an admin's message refused before it goes out",
	)
	// What the confirmation tells a moderator, and an unsigned delete out of it.
	_ = entries(&state, 71)
	_ = State_runContextMenuAction(&state, .AdminDeleteMessage, time.tick_now())
	view := buildMessageDeleteDialogView(&state)
	assert(
		state.messageDeleteDialog.open &&
		strings.contains(view.text, MESSAGE_REMOVED_BY_SERVER_TEXT) &&
		!strings.contains(view.text, "admin"),
		fmt.tprintf("expected the text to say what members see, got %q", view.text),
	)
	// The permission goes while it is open: nothing is sent, and the dialog says why.
	grant(&state, common.ROOM_PERMISSIONS_DEFAULT)
	State_submitMessageDeleteDialog(&state)
	view = buildMessageDeleteDialogView(&state)
	assert(
		len(messageEditUITestSends) == 0 &&
		view.statusError &&
		view.status == MESSAGE_DELETE_NOT_MODERATOR_MESSAGE,
		fmt.tprintf("expected the delete refused locally, got %v", view),
	)
	State_closeMessageDeleteDialog(&state)
	messageEditUITestExpect(t, entries(&state, 71), PLAIN, "the grant taken away")

	grant(&state, common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages})
	assert(
		State_deleteRoomMessage(&state, server, room, 71, asAdmin = true) == "" &&
		len(messageEditUITestSends) == 1 &&
		messageEditUITestSends[0].roomDelete.messageId == 71 &&
		messageEditUITestSends[0].roomDelete.signature == {},
		"expected an unsigned delete of the peer's message",
	)
}

// The transcript's lines: "(edited)" after a verified edit (the text itself unmarked), the
// failed note when the latest edit did not verify, and a tombstone as one italic placeholder
// with no marker and no files, "Message deleted" signed and "Removed by the server" not.
@(test)
testEditMarkerAndTombstoneLines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(true)
	defer State_deinit(&state)
	state.selected_server_id = MESSAGE_EDIT_UI_TEST_SERVER
	state.selected_channel_id = common.GENERAL_ROOM_ID
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 30, "first")
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 31, "second")
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 32, "third")
	messageEditUITestApplyEdit(
		&state,
		MESSAGE_EDIT_UI_TEST_PEER,
		30,
		1,
		messageEditUITestEdit(&state, MESSAGE_EDIT_UI_TEST_PEER, MESSAGE_EDIT_UI_TEST_PEER, 30, 1,
			"first, edited"),
	)
	// Signed by someone else: not shown, and the last good version is marked.
	messageEditUITestApplyEdit(
		&state,
		MESSAGE_EDIT_UI_TEST_PEER,
		31,
		1,
		messageEditUITestEdit(&state, MESSAGE_EDIT_UI_TEST_PEER, MESSAGE_EDIT_UI_TEST_SELF, 31, 2,
			"forged"),
	)
	messageEditUITestApplyDelete(&state, MESSAGE_EDIT_UI_TEST_PEER, 32, signed = false)

	view := buildRoomView(&state)
	lines: [3]TranscriptLine
	for line in view.lines {
		if line.messageID >= 30 && line.messageID <= 32 {
			lines[line.messageID - 30] = line
		}
	}
	assert(
		lines[0].content == "first, edited" &&
		lines[0].marker == MESSAGE_EDIT_MARKER &&
		!lines[0].markerFailed,
		fmt.tprintf("expected the edit with its marker, got %v", lines[0]),
	)
	assert(
		lines[1].content == "second" &&
		lines[1].marker == MESSAGE_EDIT_FAILED_MARKER &&
		lines[1].markerFailed,
		fmt.tprintf("expected the last good version marked failed, got %v", lines[1]),
	)
	assert(
		lines[2].content == MESSAGE_REMOVED_BY_SERVER_TEXT &&
		lines[2].tombstone &&
		lines[2].placeholder &&
		lines[2].marker == "" &&
		len(lines[2].cards) == 0,
		fmt.tprintf("expected an unsigned tombstone, got %v", lines[2]),
	)
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 33, "fourth")
	messageEditUITestApplyDelete(&state, MESSAGE_EDIT_UI_TEST_PEER, 33, signed = true)
	entry := messageEditUITestRoomEntry(&state, 33)
	messageEditUITestExpect(t, messageDeletedText(entry.edit), MESSAGE_DELETED_TEXT, "signed")
	marker, _ := messageEditMarker(entry.edit, 3, true)
	messageEditUITestExpect(t, marker, "", "a tombstone's marker")
	pending, _ := messageEditMarker(MessageEditView{status = .Pending}, 1, false)
	messageEditUITestExpect(t, pending, MESSAGE_EDIT_PENDING_MARKER, "a pending edit's marker")
}

// The inline edit: it starts with the shown text and leaves the draft alone; Enter with the
// same text just closes, empty text is refused for a message without files, a new text goes out
// as the edit and closes the bar; Esc cancels; Up edits the newest own message; the draft is
// the same after each.
@(test)
testInlineEditStateMachineKeepsTheDraft :: proc(t: ^testing.T) {
	messageEditUITestBegin(t)
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	room := common.GENERAL_ROOM_ID
	state.selected_server_id = server
	state.selected_channel_id = room
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_SELF, 40, "older")
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_SELF, 41, "newest")
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 42, "the peer's")
	testSetDraft(State_selectedRoomDraft(&state), "half a thought")

	// Up in the empty composer: the newest message of this account, not the peer's.
	failure := State_editNewestOwnMessage(&state, server, .Room, room)
	editor := State_messageEditIn(&state, server, .Room, room)
	assert(
		failure == "" && editor != nil && editor.messageID == 41 && editor.focusPending,
		fmt.tprintf("expected the newest own message in the editor, got %q %v", failure, editor),
	)
	messageEditUITestExpect(t, string(editor.text[:]), "newest", "the editor's text")
	messageEditUITestExpect(
		t,
		string(State_selectedRoomDraft(&state)[:]),
		"half a thought",
		"the draft while editing",
	)

	// Unchanged: closes without sending.
	State_submitMessageEdit(&state)
	assert(
		State_messageEditIn(&state, server, .Room, room) == nil &&
		len(messageEditUITestSends) == 0 &&
		state.messageEditComposer.refocusComposer,
		"expected an unchanged edit to close without sending",
	)

	// Empty: refused, and the bar stays.
	_ = State_beginMessageEdit(&state, server, .Room, room, 40)
	editor = State_messageEditIn(&state, server, .Room, room)
	clear(&editor.text)
	append(&editor.text, "   ")
	State_submitMessageEdit(&state)
	editor = State_messageEditIn(&state, server, .Room, room)
	assert(
		editor != nil && editor.status == MESSAGE_EDIT_EMPTY_TEXT && editor.statusError,
		"expected an empty edit refused with the bar open",
	)
	assert(len(messageEditUITestSends) == 0, "expected nothing sent for an empty edit")

	// A new text: sent as the edit of 40, and the bar closes (the edit appears with the
	// server's notice).
	clear(&editor.text)
	append(&editor.text, "older, edited")
	State_submitMessageEdit(&state)
	assert(
		State_messageEditIn(&state, server, .Room, room) == nil &&
		len(messageEditUITestSends) == 1 &&
		messageEditUITestSends[0].messageType == .ClientEditRoomMessage &&
		messageEditUITestSends[0].roomEdit.messageId == 40 &&
		messageEditUITestSends[0].roomEdit.content == "older, edited",
		"expected the edit sent and the bar closed",
	)
	entry := messageEditUITestRoomEntry(&state, 40)
	messageEditUITestExpect(t, entry.content, "older", "the message before the notice")
	messageEditUITestExpect(
		t,
		string(State_selectedRoomDraft(&state)[:]),
		"half a thought",
		"the draft after the save",
	)

	// Cancel: nothing sent, the draft is back as it was.
	_ = State_beginMessageEdit(&state, server, .Room, room, 41)
	editor = State_messageEditIn(&state, server, .Room, room)
	append(&editor.text, " and more")
	State_cancelMessageEdit(&state)
	assert(
		State_messageEditIn(&state, server, .Room, room) == nil &&
		len(messageEditUITestSends) == 1,
		"expected a cancel to send nothing",
	)
	messageEditUITestExpect(
		t,
		string(State_selectedRoomDraft(&state)[:]),
		"half a thought",
		"the draft after a cancel",
	)

	// Someone else's message cannot be edited; a message deleted while it is edited closes the
	// bar.
	failure = State_beginMessageEdit(&state, server, .Room, room, 42)
	messageEditUITestExpect(t, failure, MESSAGE_EDIT_NOT_OWN_MESSAGE, "the peer's message")
	_ = State_beginMessageEdit(&state, server, .Room, room, 41)
	messageEditUITestApplyDelete(&state, MESSAGE_EDIT_UI_TEST_SELF, 41, signed = true)
	State_messageEditPoll(&state)
	assert(
		State_messageEditIn(&state, server, .Room, room) == nil,
		"expected the bar closed once its message was deleted",
	)
	// Up skips the tombstone and goes to the older message.
	failure = State_editNewestOwnMessage(&state, server, .Room, room)
	editor = State_messageEditIn(&state, server, .Room, room)
	assert(
		failure == "" && editor != nil && editor.messageID == 40,
		"expected Up to skip the tombstone",
	)
}

// An encrypted DM's edit waiting for the peer's key keeps the bar open with the wait, and a
// plaintext DM's edit goes out signed.
@(test)
testInlineDirectEditGoesOutOrWaits :: proc(t: ^testing.T) {
	messageEditUITestBegin(t)
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	peer := MESSAGE_EDIT_UI_TEST_PEER
	testApplyDirectMessage(&state, server, 50, MESSAGE_EDIT_UI_TEST_SELF, peer, "plain dm")
	failure := State_beginMessageEdit(&state, server, .Direct, peer, 50)
	editor := State_messageEditIn(&state, server, .Direct, peer)
	assert(failure == "" && editor != nil, "expected the DM edit to open")
	clear(&editor.text)
	append(&editor.text, "plain dm, edited")
	State_submitMessageEdit(&state)
	assert(
		State_messageEditIn(&state, server, .Direct, peer) == nil &&
		len(messageEditUITestSends) == 1 &&
		messageEditUITestSends[0].messageType == .ClientEditDirectMessage &&
		messageEditUITestSends[0].directEdit.content == "plain dm, edited",
		"expected the plaintext DM edit sent",
	)

	// The waiting state (State_editDirectMessage's "Setting up encryption…") keeps the bar.
	_ = State_beginMessageEdit(&state, server, .Direct, peer, 50)
	editor = State_messageEditIn(&state, server, .Direct, peer)
	editor.waitingForKey = true
	State_messageEditPoll(&state)
	editor = State_messageEditIn(&state, server, .Direct, peer)
	assert(editor != nil, "expected the bar to stay while the key is decided")
}

// The delete confirmation: Delete sends and waits, a refusal naming the message stays in it,
// and the tombstone closes it.
@(test)
testMessageDeleteDialogSendsAndCloses :: proc(t: ^testing.T) {
	messageEditUITestBegin(t)
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(true)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	room := common.GENERAL_ROOM_ID
	messageEditUITestRoomMessage(&state, MESSAGE_EDIT_UI_TEST_PEER, 60, "theirs")
	assert(
		!State_openMessageDeleteDialog(&state, server, .Room, room, 60, asAdmin = false),
		"expected no author delete of someone else's message",
	)
	assert(
		State_openMessageDeleteDialog(&state, server, .Room, room, 60, asAdmin = true),
		"expected the admin confirmation",
	)
	State_submitMessageDeleteDialog(&state)
	view := buildMessageDeleteDialogView(&state)
	assert(
		view.busy &&
		view.status == MESSAGE_DELETE_WAITING_TEXT &&
		len(messageEditUITestSends) == 1 &&
		messageEditUITestSends[0].messageType == .ClientDeleteRoomMessage &&
		messageEditUITestSends[0].roomDelete.signature == {},
		"expected an unsigned admin delete sent and the dialog waiting",
	)
	refusal := common.messageRefusal(common.MESSAGE_NOT_FOUND_MESSAGE, 60)
	defer delete(refusal)
	State_messageChangeProtocolError(&state, server, "something else (message 61)")
	assert(buildMessageDeleteDialogView(&state).busy, "expected another message's refusal ignored")
	State_messageChangeProtocolError(&state, server, refusal)
	view = buildMessageDeleteDialogView(&state)
	assert(
		!view.busy && view.statusError && view.status == refusal,
		fmt.tprintf("expected the refusal in the dialog, got %v", view),
	)
	State_submitMessageDeleteDialog(&state)
	messageEditUITestApplyDelete(&state, MESSAGE_EDIT_UI_TEST_PEER, 60, signed = false)
	assert(buildMessageDeleteDialogView(&state).done, "expected the tombstone to close it")
}

// The edit history: loading until the list arrives, then the original and each edit oldest
// first with its time; a pending edit reads "Waiting for key…", a failed one "This edit could
// not be verified", and the failed note shows when the shown version is not the latest.
@(test)
testEditHistoryRows :: proc(t: ^testing.T) {
	messageEditUITestBegin(t)
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	room := common.GENERAL_ROOM_ID
	peer := MESSAGE_EDIT_UI_TEST_PEER
	messageEditUITestRoomMessage(&state, peer, 70, "v0")
	State_openEditHistory(&state, server, .Room, room, 70, {}, pinned = false)
	assert(
		len(messageEditUITestSends) == 1 &&
		messageEditUITestSends[0].messageType == .ClientFetchMessageEdits,
		"expected the edits fetched on first open",
	)
	view := buildEditHistoryView(&state, state.editHistory)
	assert(view.visible && view.loading, "expected the history loading")
	State_openEditHistory(&state, server, .Room, room, 70, {}, pinned = true)
	assert(
		len(messageEditUITestSends) == 1 && state.editHistory.pinned,
		"expected no second fetch, and a click to pin it",
	)

	event := ClientTransportRuntimeEvent {
		kind      = .MessageEditsReceived,
		serverID  = server,
		editKind  = .Room,
		roomID    = room,
		messageID = 70,
	}
	append(&event.messageEdits, messageEditUITestEdit(&state, peer, peer, 70, 1, "v1"))
	append(
		&event.messageEdits,
		messageEditUITestEdit(&state, peer, MESSAGE_EDIT_UI_TEST_SELF, 70, 2, "forged"),
	)
	empty := messageEditUITestEdit(&state, peer, peer, 70, 3, "")
	append(&event.messageEdits, empty)
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)

	view = buildEditHistoryView(&state, state.editHistory)
	assert(
		view.visible && !view.loading && len(view.rows) == 4,
		fmt.tprintf("expected four versions, got %v", view),
	)
	messageEditUITestExpect(t, view.rows[0].label, MESSAGE_EDIT_HISTORY_ORIGINAL, "the first")
	messageEditUITestExpect(t, view.rows[0].content, "v0", "the original's text")
	messageEditUITestExpect(t, view.rows[1].label, "Edit 1", "the second")
	messageEditUITestExpect(t, view.rows[1].content, "v1", "the first edit's text")
	messageEditUITestExpect(
		t,
		view.rows[1].time,
		localTimeText("2026-11-19 10:05:00+00"),
		"the edit's local time",
	)
	assert(
		view.rows[2].failed &&
		view.rows[2].note == MESSAGE_EDIT_UNVERIFIED_TEXT &&
		view.rows[2].content == "",
		fmt.tprintf("expected the forged edit unverified, got %v", view.rows[2]),
	)
	// #157: each failed edit says its own reason.
	messageEditUITestExpect(
		t,
		view.rows[2].detail,
		messageEditFailureText(.Signature),
		"why the forged edit failed",
	)
	messageEditUITestExpect(
		t,
		view.rows[3].detail,
		messageEditFailureText(.Empty),
		"why the empty edit failed",
	)
	assert(view.rows[1].detail == "", "expected no reason on a verified edit")

	// A pending edit (a sealed one waiting for its key) and the failed latest edit's note.
	entry := messageEditUITestRoomEntry(&state, 70)
	entry.edit.editStatuses[1] = .Pending
	entry.edit.status = .Failed
	view = buildEditHistoryView(&state, state.editHistory)
	assert(
		view.rows[2].note == MESSAGE_EDIT_WAITING_TEXT &&
		view.failedNote == MESSAGE_EDIT_FAILED_NOTE,
		fmt.tprintf("expected the waiting edit and the failed note, got %v", view),
	)

	// A tombstone has no history.
	messageEditUITestApplyDelete(&state, peer, 70, signed = true)
	view = buildEditHistoryView(&state, state.editHistory)
	assert(!view.visible, "expected no history for a tombstone")
}

// #157: which message Ctrl+Up and Ctrl+Down open the history of: the newest edited one first,
// then the next edited one either way, also from a message that is not among the lines.
@(test)
testEditHistoryStepsOverTheEditedMessages :: proc(t: ^testing.T) {
	lines := []TranscriptLine {
		{messageID = 1, marker = MESSAGE_EDIT_MARKER},
		{messageID = 2},
		{messageID = 4, marker = MESSAGE_EDIT_FAILED_MARKER},
		{messageID = 5},
		{messageID = 7, marker = MESSAGE_EDIT_PENDING_MARKER},
		{messageID = 9},
	}
	cases := [?]struct {
		current:  int,
		older:    bool,
		expected: int, // 0: none
	} {
		{0, true, 7},
		{0, false, 0},
		{7, true, 4},
		{4, true, 1},
		{1, true, 0},
		{1, false, 4},
		{7, false, 0},
		{5, true, 4},
		{5, false, 7},
	}
	for testCase in cases {
		messageID, found := editHistoryStep(lines, testCase.current, testCase.older)
		testing.expectf(
			t,
			messageID == testCase.expected && found == (testCase.expected != 0),
			"expected %v, got %d %v",
			testCase,
			messageID,
			found,
		)
	}
	assert(editHistoryMarked(lines, 4), "expected message 4 edited")
	assert(
		!editHistoryMarked(lines, 5) && !editHistoryMarked(lines, 6),
		"expected no marker on message 5, nor on one that is not shown",
	)
}

// #157: the history goes under its marker, over it when it does not fit there, and gets the
// larger side's height when it fits on neither. It never covers the marker.
@(test)
testEditHistoryRectKeepsItsMarkerInView :: proc(t: ^testing.T) {
	window := ui.Rect{0, 0, 800, 480}
	cases := [?]struct {
		anchor:   ui.Rect,
		height:   f32,
		expected: ui.Rect,
	} {
		{{300, 100, 60, 20}, 200, {300, 120, 380, 200}},
		{{300, 400, 60, 20}, 200, {300, 200, 380, 200}},
		{{300, 300, 60, 20}, 400, {300, 0, 380, 300}},
		{{300, 100, 60, 20}, 400, {300, 120, 380, 360}},
		{{700, 100, 60, 20}, 200, {420, 120, 380, 200}},
	}
	for testCase in cases {
		rect := editHistoryRect(window, testCase.anchor, 380, testCase.height)
		testing.expectf(
			t,
			rect == testCase.expected,
			"expected %v for %v, got %v",
			testCase.expected,
			testCase.anchor,
			rect,
		)
	}
}

// #157: the history from the keyboard. Ctrl+Up opens it whatever has the focus, Esc closes only
// it (not the inline edit, also when the key is held on), and it takes no other key: typing
// goes on in the field that has the focus.
@(test)
testEditHistoryKeysLeaveTheComposerAlone :: proc(t: ^testing.T) {
	messageEditUITestBegin(t)
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	room := common.GENERAL_ROOM_ID
	self := MESSAGE_EDIT_UI_TEST_SELF
	messageEditUITestRoomMessage(&state, self, 90, "mine")
	messageEditUITestRoomMessage(&state, self, 91, "mine too")
	lines := []TranscriptLine {
		{messageID = 90, marker = MESSAGE_EDIT_MARKER},
		{messageID = 91, marker = MESSAGE_EDIT_MARKER},
	}
	ctx := new(ui.Context, context.temp_allocator)
	defer delete(ctx.input.events)
	defer delete(ctx.scrolls)
	// One frame's keys: what the history takes before the composer is drawn, and what is left.
	frame :: proc(
		state: ^State,
		ctx: ^ui.Context,
		lines: []TranscriptLine,
		events: ..ui.InputEvent,
	) -> int {
		clear(&ctx.input.events)
		append(&ctx.input.events, ..events)
		viewEditHistoryBeginFrame(state, ctx)
		server := MESSAGE_EDIT_UI_TEST_SERVER
		viewEditHistoryKeys(state, ctx, lines, server, .Room, common.GENERAL_ROOM_ID)
		return len(ctx.input.events)
	}
	ctrlUp := ui.KeyPress {
		key = SDL.K_UP,
		mod = {.LCTRL},
	}
	ctrlDown := ui.KeyPress {
		key = SDL.K_DOWN,
		mod = {.RCTRL},
	}
	escape := ui.KeyPress {
		key = SDL.K_ESCAPE,
	}
	popover := &state.editHistory

	assert(
		frame(&state, ctx, nil, ctrlUp) == 1 && !popover.open,
		"expected Ctrl+Up left alone without an edited message",
	)
	assert(
		frame(&state, ctx, lines, ctrlDown) == 1 && !popover.open,
		"expected Ctrl+Down left alone while no history is open",
	)
	ctx.preedit = "か"
	assert(
		frame(&state, ctx, lines, ctrlUp) == 1 && !popover.open,
		"expected the keys left to the input method while it composes",
	)
	ctx.preedit = ""
	assert(
		frame(&state, ctx, lines, "a", ctrlUp, "b") == 2,
		"expected Ctrl+Up taken and the text left",
	)
	assert(
		popover.open && popover.pinned && popover.reveal && popover.messageID == 91,
		fmt.tprintf("expected the newest edited message's history pinned, got %v", popover^),
	)
	marker, reveal := viewEditHistoryMarker(&state, server, .Room, room)
	assert(
		marker == ui.idOf("room-edited", server, room, 91) && reveal,
		"expected the transcript asked to show its marker",
	)
	serial := popover.serial
	assert(frame(&state, ctx, lines, ctrlUp) == 0, "expected Ctrl+Up taken")
	assert(
		popover.messageID == 90 && popover.serial != serial,
		"expected the older one, with a scroll position of its own",
	)
	assert(
		frame(&state, ctx, lines, ctrlUp) == 0 && popover.messageID == 90,
		"expected the oldest one kept",
	)
	assert(
		frame(&state, ctx, lines, ctrlDown) == 0 && popover.messageID == 91,
		"expected Ctrl+Down to go back",
	)

	// Esc closes it once; its repeats while it is held reach nobody, a new press does.
	up := ui.KeyPress {
		key = SDL.K_UP,
	}
	assert(
		frame(&state, ctx, lines, up, "x", ui.KeyPress{key = SDL.K_RETURN}) == 3,
		"expected a history that fits to leave the arrows, the text and Enter",
	)
	assert(
		frame(&state, ctx, lines, escape) == 0 && !popover.open,
		"expected Esc to close the history and go no further",
	)
	assert(
		frame(&state, ctx, lines, ui.KeyPress{key = SDL.K_ESCAPE, repeat = true}) == 0,
		"expected the held key dropped",
	)
	assert(frame(&state, ctx, lines, escape) == 1, "expected the next Esc left to the field")

	// While a message is being edited, its own history comes first.
	failure := State_beginMessageEdit(&state, server, .Room, room, 90)
	assert(failure == "", fmt.tprintf("expected the edit to open, got %q", failure))
	assert(
		frame(&state, ctx, lines, ctrlUp) == 0 && popover.messageID == 90,
		"expected the history of the message being edited",
	)
	assert(
		frame(&state, ctx, lines, escape) == 0 && !popover.open,
		"expected Esc to close the history",
	)
	assert(state.messageEditComposer.active, "expected the inline edit still open")

	// A history longer than its popover takes the arrows and Page keys to scroll.
	_ = frame(&state, ctx, lines, ctrlUp)
	scroll := ui.scrollState(ctx, ui.idOf("edit-history-scroll", popover.serial))
	scroll.contentH, scroll.viewH = 400, 100
	pageDown := ui.KeyPress {
		key = SDL.K_PAGEDOWN,
	}
	assert(frame(&state, ctx, lines, pageDown, "y") == 1, "expected Page Down taken")
	assert(scroll.pendingDelta > 0, "expected Page Down to scroll the history")

	// The wheel over any part of it scrolls its rows, over its title too, which is what the
	// pointer reaches first from the marker; elsewhere it is left to what is there.
	popover.anchor = {10, 10, 50, 20}
	popover.rect = {10, 30, 200, 100}
	ctx.scale = 1
	ctx.input.mouseInWindow = true
	for y in ([]f32{32, 120}) {
		scroll.pendingDelta = 0
		ctx.input.wheel = {0, -2}
		ctx.input.mousePos = {20, y}
		_ = frame(&state, ctx, lines)
		assert(
			scroll.pendingDelta == 2 * ui.SCROLL_WHEEL_STEP && ctx.input.wheel.y == 0,
			fmt.tprintf("expected the wheel at %v to scroll by two notches, got %v", y, scroll^),
		)
	}
	scroll.pendingDelta = 0
	ctx.input.wheel = {0, -2}
	ctx.input.mousePos = {20, 131}
	_ = frame(&state, ctx, lines)
	assert(
		scroll.pendingDelta == 0 && ctx.input.wheel.y == -2,
		"expected the wheel outside the history left alone",
	)
	ctx.input.wheel = {}

	// A press outside a pinned history closes it, one on its marker is the transcript's.
	ctx.input.mousePressed[.Left] = true
	ctx.input.mousePos = {20, 15}
	_ = frame(&state, ctx, lines)
	assert(popover.open, "expected a press on the marker left to the transcript")
	ctx.input.mousePos = {20, 50}
	_ = frame(&state, ctx, lines)
	assert(popover.open && popover.pressed, "expected a press inside to keep it open")
	ctx.input.mousePos = {600, 400}
	_ = frame(&state, ctx, lines)
	assert(!popover.open, "expected a press outside to close it")
}

// The conversation list's preview: the latest verified version, and a tombstone's sentence.
@(test)
testDirectPreviewShowsEditsAndTombstones :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	peer := MESSAGE_EDIT_UI_TEST_PEER
	testApplyDirectMessage(&state, server, 80, peer, MESSAGE_EDIT_UI_TEST_SELF, "hello there")
	cache := State_serverDirectCache(&state, server)
	index := ServerDirectCache_conversationIndex(cache^, peer)
	assert(index >= 0, "expected the conversation listed")
	expect :: proc(
		t: ^testing.T,
		state: ^State,
		summary: DirectConversationEntry,
		expected: string,
		what: string,
		expectedTombstone := false,
	) {
		preview, tombstone := State_directPreviewText(state, MESSAGE_EDIT_UI_TEST_SERVER, summary)
		messageEditUITestExpect(t, preview, expected, what)
		testing.expectf(t, tombstone == expectedTombstone, "%s: got tombstone %v", what, tombstone)
	}
	expect(t, &state, cache.conversations[index], "hello there", "the preview")
	summary := cache.conversations[index]
	summary.lastDeleted = true
	expect(t, &state, summary, MESSAGE_REMOVED_BY_SERVER_TEXT, "an unsigned tombstone", true)
	serverKey, privateKey := testMessageSigner(&state, server, peer)
	ok: bool
	summary.lastDeletion.signature, ok = common.signDirectMessageDelete(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = MESSAGE_EDIT_UI_TEST_SELF,
			senderUserID = peer,
			original = summary.lastClientMessageId,
		},
		privateKey,
	)
	assert(ok, "expected the delete to sign")
	expect(t, &state, summary, MESSAGE_DELETED_TEXT, "a signed tombstone", true)

	// The conversation row: a deleted newest message is no "Unencrypted" plaintext.
	state.selected_server_id = server
	cache.conversations[index].lastDeleted = true
	cache.conversations[index].security = {protection = .Signed}
	found := false
	for row in buildSidebarRows(&state) {
		if row.kind == .Conversation && row.id == peer {
			found = true
			assert(
				!row.previewUnencrypted &&
				row.preview == MESSAGE_REMOVED_BY_SERVER_TEXT &&
				row.previewTombstone,
				fmt.tprintf("expected a tombstone row without the badge, got %v", row),
			)
		}
	}
	assert(found, "expected the conversation's row")
	cache.conversations[index].lastDeleted = false

	// The loaded message decides while it is as new as the list's copy: the edit it shows, one
	// that did not verify left out, and a message that is not shown. A list that is newer (after
	// a reconnect) decides itself.
	entry := State_directMessageEntry(&state, server, peer, 80)
	entry.edit = {
		status       = .Verified,
		shownEditID  = 3,
		shownContent = strings.clone("hello, edited"),
	}
	summary = cache.conversations[index]
	expect(t, &state, summary, "hello, edited", "the loaded message's edit")
	entry.edit.status = .Failed
	entry.edit.failure = .Signature
	entry.lastEdit = {
		id      = 4,
		content = strings.clone("forged text"),
	}
	expect(t, &state, summary, "hello, edited", "the last good version after a failed edit")
	summary.lastEdit = {
		id      = 5,
		content = "newer forged text",
	}
	expect(t, &state, summary, "hello there", "a list newer than the loaded message")
	summary.lastEdit = {}
	protection := entry.security.protection
	entry.security.protection = .Hidden
	expect(t, &state, summary, "", "a message whose signature did not verify")
	entry.security.protection = .Pending
	expect(t, &state, summary, DIRECT_CHECKING_TEXT, "a message waiting for its sender's key")
	entry.security.protection = protection
	entry.deleted = true
	expect(t, &state, summary, MESSAGE_REMOVED_BY_SERVER_TEXT, "a loaded tombstone", true)
	entry.deleted = false

	// The list's own copy, for a conversation that is not loaded: the same rules, one line,
	// cut at a character.
	summary.lastMessageID = 81
	summary.lastContent = "\n  first line  \r\nsecond line"
	expect(t, &state, summary, "first line", "the first line")
	long := strings.repeat("é", 60, context.temp_allocator)
	summary.lastContent = long
	preview, _ := State_directPreviewText(&state, server, summary)
	assert(
		len(preview) <= DIRECT_PREVIEW_MAX_BYTES + len("…") && strings.has_suffix(preview, "…"),
		fmt.tprintf("expected a cut preview, got %q", preview),
	)
	summary.security.protection = .Pending
	expect(t, &state, summary, DIRECT_CHECKING_TEXT, "the list's copy waiting for a key")
	summary.security.protection = .Failed
	expect(t, &state, summary, DIRECT_UNDECRYPTABLE_TEXT, "the list's copy that did not open")
	summary.security.protection = .Hidden
	expect(t, &state, summary, "", "the list's copy whose signature did not verify")
}

// #157: a message with only files names its file or counts them, removed and changed ones as on
// their cards; loaded or not, plaintext and (from inside the seal) encrypted.
@(test)
testDirectPreviewNamesFiles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		count:    int,
		removed:  bool,
		changed:  bool,
		expected: string,
	} {
		{0, false, false, ""},
		{1, false, false, "Attachment: plan.pdf"},
		{3, false, false, "3 attachments"},
		{1, true, false, common.ATTACHMENT_REMOVED_MESSAGE},
		{2, true, false, "2 attachments"},
		{0, false, true, common.ATTACHMENT_LIST_CHANGED_MESSAGE},
	}
	for testCase in cases {
		text := directPreviewFilesText(
			testCase.count,
			"plan.pdf",
			testCase.removed,
			.Admin,
			testCase.changed,
		)
		messageEditUITestExpect(t, text, testCase.expected, fmt.tprint(testCase))
	}
	// Digits and a mark that turns them, which nobody sees in a file's name
	turned := directPreviewFilesText(1, "2024\u200f", false, .Admin, false)
	expected := "Attachment: \u20682024\u200f\u2069"
	messageEditUITestExpect(t, turned, expected, "a file's name with a mark")

	state := messageEditUITestState(false)
	defer State_deinit(&state)
	server := MESSAGE_EDIT_UI_TEST_SERVER
	peer := MESSAGE_EDIT_UI_TEST_PEER
	testMessageSigner(&state, server, peer)
	summary := common.DirectConversationSummary {
		peerUserId    = peer,
		peerNickname  = strings.clone("peer"),
		lastMessageID = 90,
		lastSenderId  = peer,
		lastTimestamp = strings.clone("t"),
		lastContent   = strings.clone(""),
	}
	append(
		&summary.lastAttachments,
		common.AttachmentRef {
			blobId = {0 = 1},
			size = 10,
			sha256 = {0 = 2},
			name = strings.clone("plan.pdf"),
			mediaType = strings.clone("application/pdf"),
		},
	)
	testSignDirectPreview(&state, server, &summary)
	event := ClientTransportRuntimeEvent {
		kind     = .DirectConversationsReceived,
		serverID = server,
	}
	append(&event.conversations, summary)
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	cache := State_serverDirectCache(&state, server)
	preview, _ := State_directPreviewText(&state, server, cache.conversations[0])
	messageEditUITestExpect(t, preview, "Attachment: plan.pdf", "a file of a message not loaded")

	// A live message replaces it, with its own files.
	live := ClientTransportRuntimeEvent {
		kind = .DirectMessageReceived,
		serverID = server,
		directMessage = {
			id = 91,
			senderId = peer,
			senderNickname = strings.clone("peer"),
			recipientId = MESSAGE_EDIT_UI_TEST_SELF,
			recipientNickname = strings.clone("self"),
			timestamp = strings.clone("t"),
			content = strings.clone(""),
		},
	}
	append(
		&live.directMessage.attachments,
		common.AttachmentRef {
			blobId = {0 = 3},
			size = 10,
			sha256 = {0 = 4},
			name = strings.clone("photo.png"),
			mediaType = strings.clone("image/png"),
		},
	)
	testSignDirectMessage(&state, server, &live.directMessage)
	State_applyRuntimeEvent(&state, &live)
	ClientTransportRuntimeEvent_deinit(&live)
	conversation := cache.conversations[0]
	preview, _ = State_directPreviewText(&state, server, conversation)
	messageEditUITestExpect(t, preview, "Attachment: photo.png", "a loaded message's file")
	messageEditUITestExpect(t, conversation.previewFileName, "photo.png", "the list's copy")

	// Deleted: the file's name goes with the message, from the list's copy too.
	deleted := ClientTransportRuntimeEvent {
		kind       = .MessageDeleted,
		serverID   = server,
		editKind   = .Direct,
		senderID   = peer,
		peerUserID = MESSAGE_EDIT_UI_TEST_SELF,
		messageID  = 91,
	}
	State_applyRuntimeEvent(&state, &deleted)
	ClientTransportRuntimeEvent_deinit(&deleted)
	conversation = cache.conversations[0]
	tombstone: bool
	preview, tombstone = State_directPreviewText(&state, server, conversation)
	messageEditUITestExpect(t, preview, MESSAGE_REMOVED_BY_SERVER_TEXT, "the deleted message")
	testing.expect(
		t,
		tombstone &&
		conversation.lastDeleted &&
		conversation.previewFileName == "" &&
		len(conversation.lastAttachments) == 0,
		"expected nothing of the deleted message's file kept",
	)
}
