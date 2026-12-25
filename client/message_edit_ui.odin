package client

import "../common"
import "core:fmt"
import "core:strings"
import "ui"

// The GUI for editing and deleting messages (#76 M3, docs/plan/2026-11-19-message-edit-delete.md):
// the State behind the inline edit bar, the delete confirmation and the edit history popover,
// and the pure view models view_message_edits.odin draws. Sending, verification and the
// server's notices are message_edits.odin's; nothing here changes a message locally.
//
// - Rights (messageChangeRights): Edit message and Delete message… on your own room and direct
//   messages that are not tombstones; Edit needs a message that opened (a sealed one that
//   failed cannot be edited) and, in a room, what a new message needs (D10: a chat room with
//   SendMessages). Admins and, since protocol 45 (#154), holders of ManageMessages in the room
//   also get Delete message… on others' ROOM messages (D5, the moderation path, no signature;
//   the asAdmin of the procedures below), though never on an admin's unless they are one.
//   Nothing is offered while the server is not connected.
// - Editing (MessageEditComposer): one message at a time. Its text lives in its own buffer, so
//   the conversation's draft is never touched and is there again after a save or a cancel.
//   Enter saves (unchanged text just closes), Esc or × cancels, an empty edit of a message
//   without files is refused locally. A save closes the bar once the edit went out or was
//   queued (a sealed room edit waits on the sender chain and appears with the server's
//   notice); an encrypted DM whose peer key is still being fetched keeps the bar open with
//   "Setting up encryption…" and sends by itself once the key can be encrypted to
//   (State_messageEditPoll), or when the user presses Enter again. Other refusals stay in the
//   bar; the server's refusals arrive as protocol errors naming the message and go to the
//   chat status like every protocol error.
// - Deleting (MessageDeleteDialog): a confirmation that says the files and the edit history go
//   too (D7, D8), and for a moderator's delete that members see "Removed by the server" (D6). It
//   closes when the tombstone arrives; a protocol error naming its message stays in it.
// - The edit history (EditHistoryPopover): opened by resting on "(edited)" for
//   MESSAGE_EDIT_HISTORY_HOVER_MS, clicking it, or Ctrl+Up (editHistoryStep), fetched once
//   (State_fetchMessageEdits, D14) and rebuilt from State every frame, so a sealed edit that
//   opens later shows up without an event of its own.

MESSAGE_EDIT_HISTORY_HOVER_MS :: 400
MESSAGE_EDIT_BAR_TITLE :: "Editing message"
MESSAGE_EDIT_BAR_HINT :: "Enter to save · Esc to cancel"
MESSAGE_EDIT_PLACEHOLDER :: "Edit message (Enter to save, Esc to cancel)"
MESSAGE_EDIT_EMPTY_TEXT :: "Cannot send an empty message"
MESSAGE_EDIT_MARKER :: "(edited)"
MESSAGE_EDIT_PENDING_MARKER :: "(edited, not verified yet)"
MESSAGE_EDIT_FAILED_MARKER :: "(edited) · An edit could not be verified"
MESSAGE_EDIT_FAILED_NOTE :: "An edit could not be verified"
MESSAGE_EDIT_HISTORY_TITLE :: "Edit history"
MESSAGE_EDIT_HISTORY_HINT :: "Esc to close"
MESSAGE_EDIT_HISTORY_LOADING :: "Loading edits…"
MESSAGE_EDIT_HISTORY_ORIGINAL :: "Original"
MESSAGE_EDIT_WAITING_TEXT :: "Waiting for key…"
MESSAGE_EDIT_UNVERIFIED_TEXT :: "This edit could not be verified"
MESSAGE_DELETE_TITLE :: "Delete message"
MESSAGE_DELETE_WAITING_TEXT :: "Waiting for the server…"

// The kind of a conversation as the edit protocol names it.
messageEditsKindOf :: proc(kind: common.ReadMarkerKind) -> common.MessageEditsKind {
	return kind == .Direct ? .Direct : .Room
}

// ── Rights ────────────────────────────────────────────────────────

// What this account may do with one cached message, for the menu and the Up arrow.
MessageChangeRights :: struct {
	found:          bool,
	own:            bool,
	deleted:        bool,
	canEdit:        bool,
	canDelete:      bool, // The author's own, signed delete
	// The moderation delete of someone else's room message (D5): an admin's or, since protocol
	// 45, a ManageMessages holder's.
	canAdminDelete: bool,
}

// The facts about a message that decide its rights. Pure inputs, so the rules are tested
// without a State.
MessageChangeFacts :: struct {
	kind:      common.ReadMarkerKind,
	own:       bool,
	deleted:   bool,
	// The message is shown opened: a plaintext one whose signature verified, or a sealed one
	// that opened (a failed one cannot be edited, D11).
	opened:    bool,
	connected: bool,
	// Rooms: this account may moderate the sender's messages there (protocol 45,
	// State_moderatesRoomMessagesOf).
	moderates: bool,
	// Rooms: the room takes chat and this account may send there (D10).
	roomSends: bool,
}

messageChangeRightsFor :: proc(facts: MessageChangeFacts) -> (rights: MessageChangeRights) {
	rights.found = true
	rights.own = facts.own
	rights.deleted = facts.deleted
	if facts.deleted || !facts.connected {
		return
	}
	if facts.own {
		rights.canDelete = true
		rights.canEdit = facts.opened && (facts.kind == .Direct || facts.roomSends)
		return
	}
	rights.canAdminDelete = facts.kind == .Room && facts.moderates
	return
}

// The facts of a cached message, and whether it is cached.
State_messageChangeFacts :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> (
	facts: MessageChangeFacts,
	found: bool,
) {
	facts.kind = kind
	facts.connected = State_isServerConnected(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	switch kind {
	case .Room:
		entry := State_roomMessageEntry(state, serverID, conversationID, messageID)
		if entry == nil {
			return
		}
		found = true
		facts.own = selfUserID != 0 && entry.senderId == selfUserID
		facts.deleted = entry.deleted
		if State_roomIsEncrypted(state, serverID, conversationID) {
			facts.opened = entry.security.protection == .Encrypted
		} else {
			facts.opened = entry.security.protection == .Plain
		}
		facts.roomSends =
			State_roomAllowsChat(state, serverID, conversationID) &&
			State_hasRoomPermission(state, serverID, conversationID, .SendMessages)
		facts.moderates = State_moderatesRoomMessagesOf(
			state,
			serverID,
			conversationID,
			entry.senderId,
		)
	case .Direct:
		entry := State_directMessageEntry(state, serverID, conversationID, messageID)
		if entry == nil {
			return
		}
		found = true
		facts.own = selfUserID != 0 && entry.senderId == selfUserID
		facts.deleted = entry.deleted
		#partial switch entry.security.protection {
		case .Encrypted:
			facts.opened = true
		case .Signed:
			facts.opened = len(entry.envelope) == 0
		}
	}
	return
}

State_messageChangeRights :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> MessageChangeRights {
	facts, found := State_messageChangeFacts(state, serverID, kind, conversationID, messageID)
	if !found {
		return {}
	}
	return messageChangeRightsFor(facts)
}

// The text a message shows now: its latest verified edit, else the original. Borrowed.
messageEditCurrentText :: proc(content: string, view: MessageEditView) -> string {
	if len(view.shownContent) > 0 || view.shownEditID > 0 {
		return view.shownContent
	}
	return content
}

// The current text of a cached message and whether it has files. Borrowed.
State_messageCurrentText :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> (
	text: string,
	hasFiles: bool,
	found: bool,
) {
	switch kind {
	case .Room:
		if entry := State_roomMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			return messageEditCurrentText(entry.content, entry.edit), len(entry.attachments) > 0,
				true
		}
	case .Direct:
		if entry := State_directMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			return messageEditCurrentText(entry.content, entry.edit), len(entry.attachments) > 0,
				true
		}
	}
	return "", false, false
}

// ── The edit marker ──────────────────────────────────────────────

// What follows a message's text: "(edited)" once an edit verified, "(edited, not verified
// yet)" while one waits, and the failed note when the latest edit did not verify (the last
// good version is shown). "" for a message never edited and for a tombstone. failed asks for
// the warning colour.
messageEditMarker :: proc(
	view: MessageEditView,
	editCount: int,
	deleted: bool,
) -> (
	marker: string,
	failed: bool,
) {
	if deleted {
		return "", false
	}
	switch view.status {
	case .Verified:
		return MESSAGE_EDIT_MARKER, false
	case .Pending:
		return MESSAGE_EDIT_PENDING_MARKER, false
	case .Failed:
		return MESSAGE_EDIT_FAILED_MARKER, true
	case .None:
	}
	if editCount > 0 && view.shownEditID > 0 {
		return MESSAGE_EDIT_MARKER, false
	}
	return "", false
}

// Why an edit failed, as a short sentence for the history (static).
messageEditFailureText :: proc(failure: MessageEditFailure) -> string {
	switch failure {
	case .None:
		return ""
	case .Signature:
		return "Not signed by the author over this message"
	case .Device:
		return "Not signed by a device that the author is known to have"
	case .NoKey:
		return "No key to check it with"
	case .Kind:
		return "Its encryption does not match the message's"
	case .Sealed:
		return "The encrypted edit did not open"
	case .NotEdit:
		return "It is not an edit"
	case .Moved:
		return "It belongs to another message"
	case .Attachments:
		return "It carries files"
	case .Empty:
		return "It is empty"
	case .Replayed:
		return "It repeats an earlier edit"
	case .NotMember:
		return "The author was not a member then"
	case .NotInLog:
		return "It is by a device that was not in the room's member list then"
	case .BadIndex:
		return "Its key position is invalid"
	case .LogFailed:
		return "The room's member list failed verification"
	}
	return ""
}

// ── Editing ──────────────────────────────────────────────────────

// The message being edited inline. text is the edit's own buffer (wiped before it is freed);
// status is owned.
MessageEditComposer :: struct {
	active:          bool,
	serverID:        int,
	kind:            common.ReadMarkerKind,
	conversationID:  int,
	messageID:       int,
	text:            [dynamic]u8,
	status:          string,
	// The status is a refusal (danger) rather than a wait (muted).
	statusError:     bool,
	// An encrypted DM's save waits for the peer's key: State_messageEditPoll sends it then.
	waitingForKey:   bool,
	// The view gives the edit field the keyboard on its next frame.
	focusPending:    bool,
	// The view gives the conversation's composer the keyboard back on its next frame (after a
	// save or a cancel).
	refocusComposer: bool,
}

@(private = "file")
MessageEditComposer_setStatus :: proc(editor: ^MessageEditComposer, status: string, isError: bool) {
	delete(editor.status)
	editor.status = strings.clone(status)
	editor.statusError = isError
}

MessageEditComposer_deinit :: proc(editor: ^MessageEditComposer) {
	if len(editor.text) > 0 {
		wipeString(string(editor.text[:]))
	}
	delete(editor.text)
	delete(editor.status)
	editor^ = {}
}

// The inline edit open in a conversation, or nil.
State_messageEditIn :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> ^MessageEditComposer {
	editor := &state.messageEditComposer
	if !editor.active ||
	   editor.serverID != serverID ||
	   editor.kind != kind ||
	   editor.conversationID != conversationID {
		return nil
	}
	return editor
}

// Starts editing messageID inline with its current text. "" on success, else why (static).
State_beginMessageEdit :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> string {
	rights := State_messageChangeRights(state, serverID, kind, conversationID, messageID)
	switch {
	case !rights.found:
		return MESSAGE_NOT_LOADED_MESSAGE
	case rights.deleted:
		return MESSAGE_ALREADY_DELETED_TEXT
	case !rights.own:
		return MESSAGE_EDIT_NOT_OWN_MESSAGE
	case !State_isServerConnected(state, serverID):
		return NOT_CONNECTED_MESSAGE
	case !rights.canEdit:
		facts, _ := State_messageChangeFacts(state, serverID, kind, conversationID, messageID)
		if !facts.opened {
			return MESSAGE_EDIT_NOT_OPENED_MESSAGE
		}
		return ROOM_SEND_NOT_PERMITTED_NOTE
	}
	text, _, _ := State_messageCurrentText(state, serverID, kind, conversationID, messageID)
	MessageEditComposer_deinit(&state.messageEditComposer)
	editor := &state.messageEditComposer
	editor^ = MessageEditComposer {
		active          = true,
		serverID        = serverID,
		kind            = kind,
		conversationID  = conversationID,
		messageID       = messageID,
		focusPending    = true,
	}
	append(&editor.text, text)
	return ""
}

// Opens the edit bar again with the text of an edit that could not be saved after it had closed
// (seal_refused.odin), and why. An edit the user has open now stays as it is.
State_returnMessageEdit :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
	text, reason: string,
) {
	if state.messageEditComposer.active ||
	   len(State_beginMessageEdit(state, serverID, kind, conversationID, messageID)) > 0 {
		return
	}
	editor := &state.messageEditComposer
	wipeBytes(editor.text[:])
	clear(&editor.text)
	append(&editor.text, text)
	// Nobody asked for the bar now: the keyboard stays where the user is typing.
	editor.focusPending = false
	MessageEditComposer_setStatus(editor, reason, true)
}

// Closes the inline edit without sending; the conversation's draft was never touched.
State_cancelMessageEdit :: proc(state: ^State) {
	if !state.messageEditComposer.active {
		return
	}
	MessageEditComposer_deinit(&state.messageEditComposer)
	state.messageEditComposer.refocusComposer = true
}

// Up in an empty composer: edits this account's newest message in the conversation that can
// still be edited. "" when one opened, else why (static).
State_editNewestOwnMessage :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> string {
	ids := make([dynamic]int, 0, 32, context.temp_allocator)
	switch kind {
	case .Room:
		cache := State_serverRoomCache(state, serverID)
		for message in ServerRoomCache_roomCache(cache, conversationID).messages {
			append(&ids, message.id)
		}
	case .Direct:
		cache := State_serverDirectCache(state, serverID)
		for message in ServerDirectCache_conversationCache(cache, conversationID).messages {
			append(&ids, message.id)
		}
	}
	#reverse for id in ids {
		rights := State_messageChangeRights(state, serverID, kind, conversationID, id)
		if rights.canEdit {
			return State_beginMessageEdit(state, serverID, kind, conversationID, id)
		}
	}
	return "No message of yours to edit here"
}

// Enter in the edit field. Closes the bar once the edit went out or was queued (or the text did
// not change); otherwise keeps it open with the reason, and an encrypted DM waiting for its
// peer's key sends by itself once the key is there (State_messageEditPoll).
State_submitMessageEdit :: proc(state: ^State) {
	editor := &state.messageEditComposer
	if !editor.active {
		return
	}
	editor.waitingForKey = false
	current, hasFiles, found := State_messageCurrentText(
		state,
		editor.serverID,
		editor.kind,
		editor.conversationID,
		editor.messageID,
	)
	if !found {
		MessageEditComposer_setStatus(editor, MESSAGE_NOT_LOADED_MESSAGE, true)
		return
	}
	// Blank text is empty text (D9: allowed only for a message with files).
	text := string(editor.text[:])
	if len(strings.trim_space(text)) == 0 {
		if !hasFiles {
			MessageEditComposer_setStatus(editor, MESSAGE_EDIT_EMPTY_TEXT, true)
			return
		}
		text = ""
	}
	if text == current {
		State_cancelMessageEdit(state)
		return
	}
	failure: string
	switch editor.kind {
	case .Room:
		failure = State_editRoomMessage(
			state,
			editor.serverID,
			editor.conversationID,
			editor.messageID,
			text,
		)
	case .Direct:
		failure = State_editDirectMessage(
			state,
			editor.serverID,
			editor.conversationID,
			editor.messageID,
			text,
		)
	}
	if len(failure) == 0 {
		State_cancelMessageEdit(state)
		return
	}
	if editor.kind == .Direct && failure == DIRECT_SETTING_UP_TEXT {
		MessageEditComposer_setStatus(editor, failure, false)
		editor.waitingForKey = true
		return
	}
	MessageEditComposer_setStatus(editor, failure, true)
}

// Every frame the edit bar is drawn: sends an encrypted DM edit that waited for its peer's key
// once the key can be encrypted to, and closes the bar when its message became a tombstone or
// left the cache.
State_messageEditPoll :: proc(state: ^State) {
	editor := &state.messageEditComposer
	if !editor.active {
		return
	}
	rights := State_messageChangeRights(
		state,
		editor.serverID,
		editor.kind,
		editor.conversationID,
		editor.messageID,
	)
	if !rights.found || rights.deleted {
		State_cancelMessageEdit(state)
		return
	}
	if editor.waitingForKey && editor.kind == .Direct {
		info := State_directKeyInfo(state, editor.serverID, editor.conversationID)
		if info.canEncrypt {
			State_submitMessageEdit(state)
		} else if !directWaitsForPeer(info) {
			// The key will not come: say why, and let the user cancel.
			editor.waitingForKey = false
			MessageEditComposer_setStatus(
				editor,
				e2eeKeyStateText(
					info,
					State_e2eeUserName(state, editor.serverID, editor.conversationID),
				),
				true,
			)
		}
	}
}

// ── Deleting ─────────────────────────────────────────────────────

// The open Delete message… confirmation. error is owned.
MessageDeleteDialog :: struct {
	open:           bool,
	serverID:       int,
	kind:           common.ReadMarkerKind,
	conversationID: int,
	messageID:      int,
	asAdmin:        bool,
	sent:           bool,
	error:          string,
}

MessageDeleteDialog_deinit :: proc(dialog: ^MessageDeleteDialog) {
	delete(dialog.error)
	dialog^ = {}
}

// Opens the confirmation for a message this account may delete: its own, or (asAdmin) someone
// else's room message as a moderator. false when it may not.
State_openMessageDeleteDialog :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
	asAdmin: bool,
) -> bool {
	rights := State_messageChangeRights(state, serverID, kind, conversationID, messageID)
	if asAdmin ? !rights.canAdminDelete : !rights.canDelete {
		return false
	}
	MessageDeleteDialog_deinit(&state.messageDeleteDialog)
	state.messageDeleteDialog = MessageDeleteDialog {
		open           = true,
		serverID       = serverID,
		kind           = kind,
		conversationID = conversationID,
		messageID      = messageID,
		asAdmin        = asAdmin,
	}
	return true
}

State_closeMessageDeleteDialog :: proc(state: ^State) {
	MessageDeleteDialog_deinit(&state.messageDeleteDialog)
}

// Delete: sends the delete. The dialog stays open with "Waiting for the server…" until the
// tombstone arrives (buildMessageDeleteDialogView.done) or the server refuses.
State_submitMessageDeleteDialog :: proc(state: ^State) {
	dialog := &state.messageDeleteDialog
	if !dialog.open || dialog.sent {
		return
	}
	delete(dialog.error)
	dialog.error = ""
	failure: string
	switch dialog.kind {
	case .Room:
		failure = State_deleteRoomMessage(
			state,
			dialog.serverID,
			dialog.conversationID,
			dialog.messageID,
			asAdmin = dialog.asAdmin,
		)
	case .Direct:
		failure = State_deleteDirectMessage(
			state,
			dialog.serverID,
			dialog.conversationID,
			dialog.messageID,
		)
	}
	if len(failure) > 0 {
		dialog.error = strings.clone(failure)
		return
	}
	dialog.sent = true
}

// Whether a protocol error names messageID (common.messageRefusal's " (message N)").
messageRefusalNames :: proc(message: string, messageID: int) -> bool {
	suffix := fmt.tprintf(" (message %d)", messageID)
	return strings.has_suffix(message, suffix)
}

// A ServerProtocolError on serverID: one naming the message the open delete confirmation sent
// stays in the confirmation (the chat status has it too).
State_messageChangeProtocolError :: proc(state: ^State, serverID: int, message: string) {
	dialog := &state.messageDeleteDialog
	if dialog.open && dialog.sent && dialog.serverID == serverID &&
	   messageRefusalNames(message, dialog.messageID) {
		delete(dialog.error)
		dialog.error = strings.clone(
			messageDeviceListRefused(message) ? MESSAGE_DEVICE_LIST_UNKNOWN_TEXT : message,
		)
		dialog.sent = false
	}
}

MessageDeleteDialogView :: struct {
	visible:     bool,
	serverID:    int,
	title:       string,
	text:        string,
	status:      string,
	statusError: bool,
	busy:        bool, // Waiting for the server: Delete does nothing
	done:        bool, // The message is a tombstone (or gone): the view closes the dialog
}

// The confirmation's text: what goes with the message (D7, D8), and for a moderator's delete what
// members see (D6). Static or in allocator.
messageDeleteDialogText :: proc(
	asAdmin: bool,
	hasFiles: bool,
	allocator := context.temp_allocator,
) -> string {
	what := hasFiles ? "Its text, its files and its edit history" : "Its text and its edit history"
	if asAdmin {
		return fmt.aprintf(
			"Delete this message for everyone? %s are erased from the server, and members " +
			"see \"%s\" in its place. Copies other people already have are not recalled.",
			what,
			MESSAGE_REMOVED_BY_SERVER_TEXT,
			allocator = allocator,
		)
	}
	return fmt.aprintf(
		"Delete this message for everyone? %s are erased from the server, and it reads " +
		"\"%s\" in its place. Copies other people already have are not recalled.",
		what,
		MESSAGE_DELETED_TEXT,
		allocator = allocator,
	)
}

buildMessageDeleteDialogView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: MessageDeleteDialogView,
) {
	dialog := &state.messageDeleteDialog
	if !dialog.open {
		return
	}
	rights := State_messageChangeRights(
		state,
		dialog.serverID,
		dialog.kind,
		dialog.conversationID,
		dialog.messageID,
	)
	if !rights.found || rights.deleted {
		view.done = true
		return
	}
	_, hasFiles, _ := State_messageCurrentText(
		state,
		dialog.serverID,
		dialog.kind,
		dialog.conversationID,
		dialog.messageID,
	)
	view.visible = true
	view.serverID = dialog.serverID
	view.title = MESSAGE_DELETE_TITLE
	view.text = messageDeleteDialogText(dialog.asAdmin, hasFiles, allocator)
	switch {
	case len(dialog.error) > 0:
		view.status = dialog.error
		view.statusError = true
	case dialog.sent:
		view.status = MESSAGE_DELETE_WAITING_TEXT
		view.busy = true
	}
	return
}

// ── Edit history ─────────────────────────────────────────────────

// The open edit history popover. anchor is the marker's rect (render pixels) and rect the
// popover's last drawn rect, so the pointer can move from one to the other.
EditHistoryPopover :: struct {
	open:           bool,
	// Opened by a click or from the keyboard: stays until a press outside or Esc. Otherwise it
	// closes when the pointer leaves the marker and the popover.
	pinned:         bool,
	// Opened from the keyboard: the transcript still has to scroll its marker into view.
	reveal:         bool,
	// The left button went down inside it and is still held (its scrollbar is dragged).
	pressed:        bool,
	// Numbers the opened histories, so each starts with a scroll position of its own.
	serial:         int,
	serverID:       int,
	kind:           common.ReadMarkerKind,
	conversationID: int,
	messageID:      int,
	anchor:         ui.Rect,
	rect:           ui.Rect,
	// The frame its conversation's transcript was last drawn in: it is drawn only on top of
	// that transcript, and closes on any other screen.
	seenFrame:      u64,
}

// Opens the history of messageID at anchor and asks for its edits (once per session, D14). The
// transcript follows either its marker or the picked file (State.filePick), so that pick ends.
State_openEditHistory :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
	anchor: ui.Rect,
	pinned: bool,
) {
	state.filePick = {}
	popover := &state.editHistory
	same :=
		popover.open &&
		popover.serverID == serverID &&
		popover.kind == kind &&
		popover.conversationID == conversationID &&
		popover.messageID == messageID
	if !same {
		popover^ = EditHistoryPopover {
			serverID       = serverID,
			kind           = kind,
			conversationID = conversationID,
			messageID      = messageID,
			serial         = state.editHistorySerial,
		}
		state.editHistorySerial += 1
	}
	popover.open = true
	popover.pinned ||= pinned
	popover.anchor = anchor
	_ = State_fetchMessageEdits(
		state,
		serverID,
		messageEditsKindOf(kind),
		conversationID,
		messageID,
	)
}

State_closeEditHistory :: proc(state: ^State) {
	state.editHistory = {}
}

// The message whose history Ctrl+Up (older) or Ctrl+Down opens, among the shown lines (oldest
// first): the next edited one from current, the message whose history is open, or the newest
// edited one when none is (current 0). Not found when there is none that way.
editHistoryStep :: proc(
	lines: []TranscriptLine,
	current: int,
	older: bool,
) -> (
	messageID: int,
	found: bool,
) {
	if current == 0 && !older {
		return
	}
	for line in lines {
		if len(line.marker) == 0 {
			continue
		}
		if older && (current == 0 || line.messageID < current) {
			// The last one that fits is the nearest.
			messageID, found = line.messageID, true
		} else if !older && line.messageID > current {
			return line.messageID, true
		}
	}
	return
}

// Whether one of the shown lines is messageID with an edit marker.
editHistoryMarked :: proc(lines: []TranscriptLine, messageID: int) -> bool {
	for line in lines {
		if line.messageID == messageID {
			return len(line.marker) > 0
		}
	}
	return false
}

// Where a history of width × height goes: under its marker (anchor), over it when it does not
// fit there, and with the height of the larger side when it fits on neither, so it never covers
// the message it is about; its rows scroll then. Kept inside the window.
editHistoryRect :: proc(window, anchor: ui.Rect, width, height: f32) -> (rect: ui.Rect) {
	above := max(anchor.y - window.y, 0)
	below := max(window.y + window.h - anchor.y - anchor.h, 0)
	rect = {anchor.x, anchor.y + anchor.h, width, min(height, max(above, below))}
	if rect.h > below {
		rect.y = anchor.y - rect.h
	}
	rect.x = clamp(rect.x, window.x, max(window.x, window.x + window.w - width))
	return
}

// One version in the history, oldest first.
EditHistoryRow :: struct {
	label:   string, // "Original" or "Edit N"; static or in the allocator
	time:    string, // Local "YYYY-MM-DD HH:MM" (localTimeText); in the allocator
	content: string, // Borrowed from State; empty while it waits or failed
	note:    string, // "Waiting for key…" or "This edit could not be verified"; static
	// Why it failed, when the client knows, or that a removed device signed it (#86). Static or
	// in the allocator.
	detail:  string,
	failed:  bool,
	shown:   bool, // The version the transcript shows
}

EditHistoryView :: struct {
	visible:    bool,
	loading:    bool,
	// The shown version is not the latest edit: it did not verify.
	failedNote: string,
	rows:       []EditHistoryRow,
}

// The history popover's content from the cached message and its edit list. Pure; borrowed
// until State changes.
buildEditHistoryView :: proc(
	state: ^State,
	popover: EditHistoryPopover,
	allocator := context.temp_allocator,
) -> (
	view: EditHistoryView,
) {
	if !popover.open {
		return
	}
	content, timestamp: string
	edit: MessageEditView
	original: MessageDeviceView
	deleted: bool
	senderID := 0
	switch popover.kind {
	case .Room:
		entry := State_roomMessageEntry(
			state,
			popover.serverID,
			popover.conversationID,
			popover.messageID,
		)
		if entry == nil {
			return
		}
		content, timestamp, edit, deleted =
			entry.content, entry.timestamp, entry.edit, entry.deleted
		original, senderID = entry.security.device, entry.senderId
	case .Direct:
		entry := State_directMessageEntry(
			state,
			popover.serverID,
			popover.conversationID,
			popover.messageID,
		)
		if entry == nil {
			return
		}
		content, timestamp, edit, deleted =
			entry.content, entry.timestamp, entry.edit, entry.deleted
		original, senderID = entry.security.device, entry.senderId
	}
	if deleted {
		// A tombstone has no history (D7).
		return
	}
	view.visible = true
	isOwn := senderID == State_selfUserID(state, popover.serverID)
	senderName := State_e2eeUserName(state, popover.serverID, senderID)
	if edit.status == .Failed {
		view.failedNote = MESSAGE_EDIT_FAILED_NOTE
	}
	edits, statuses, failures, loaded := State_messageEdits(
		state,
		popover.serverID,
		messageEditsKindOf(popover.kind),
		popover.conversationID,
		popover.messageID,
	)
	if !loaded {
		view.loading = true
		return
	}
	rows := make([dynamic]EditHistoryRow, 0, len(edits) + 1, allocator)
	append(
		&rows,
		EditHistoryRow {
			label = MESSAGE_EDIT_HISTORY_ORIGINAL,
			time = localTimeText(timestamp, allocator),
			content = content,
			detail = messageDeviceNote(original, isOwn, senderName, allocator),
			shown = edit.shownEditID == 0,
		},
	)
	for item, index in edits {
		row := EditHistoryRow {
			label = fmt.aprintf("Edit %d", index + 1, allocator = allocator),
			time  = localTimeText(item.timestamp, allocator),
			shown = edit.shownEditID == item.id,
		}
		status := index < len(statuses) ? statuses[index] : MessageEditStatus.None
		switch status {
		case .Verified:
			row.content = item.content
			row.detail = messageDeviceNote(
				edit.editDevices[index],
				isOwn,
				senderName,
				allocator,
			)
		case .Pending, .None:
			row.note = MESSAGE_EDIT_WAITING_TEXT
		case .Failed:
			row.note = MESSAGE_EDIT_UNVERIFIED_TEXT
			row.failed = true
			if index < len(failures) {
				row.detail = messageEditFailureText(failures[index])
			}
		}
		append(&rows, row)
	}
	view.rows = rows[:]
	return
}

// ── Cleanup ──────────────────────────────────────────────────────

State_messageEditUIDeinit :: proc(state: ^State) {
	MessageEditComposer_deinit(&state.messageEditComposer)
	MessageDeleteDialog_deinit(&state.messageDeleteDialog)
	state.editHistory = {}
}

// ── Conversation preview ─────────────────────────────────────────

DIRECT_PREVIEW_MAX_BYTES :: 80

// What a direct conversation's newest message reads as in the conversation list (the row's
// second line and its tooltip), by the rules of the transcript: its latest verified version,
// "Message deleted" or "Removed by the server" for a tombstone (D6, checked against the
// sender's pin), or the transcript's placeholder; "" for one that is not shown (#82). A message
// with only files names the file or counts them. The loaded message decides when it is as new
// as the list's; otherwise the list's own copy, checked the same way. One line, cut to
// DIRECT_PREVIEW_MAX_BYTES at a character boundary. Static, borrowed or in allocator.
State_directPreviewText :: proc(
	state: ^State,
	serverID: int,
	conversation: DirectConversationEntry,
	allocator := context.temp_allocator,
) -> (
	text: string,
	tombstone: bool,
) {
	if conversation.lastMessageID == 0 {
		return
	}
	entry := State_directMessageEntry(
		state,
		serverID,
		conversation.peerUserId,
		conversation.lastMessageID,
	)
	if entry != nil &&
	   (entry.deleted ||
			   (!conversation.lastDeleted &&
					   entry.message.lastEdit.id >= conversation.lastEdit.id)) {
		if entry.deleted {
			return messageDeletedText(entry.edit), true
		}
		placeholder: bool
		text, placeholder = directMessageText(entry^)
		if !placeholder && len(strings.trim_space(text)) == 0 {
			text = directPreviewFilesText(
				len(entry.files),
				len(entry.files) > 0 ? entry.files[0].name : "",
				len(entry.files) > 0 && entry.files[0].removed,
				len(entry.files) > 0 ? entry.files[0].removalKind : .Unknown,
				entry.filesChanged,
				allocator,
			)
		}
		return directPreviewCut(text, allocator), false
	}
	if conversation.lastDeleted {
		return State_directPreviewTombstoneText(state, serverID, conversation), true
	}
	switch conversation.security.protection {
	case .Pending:
		return len(conversation.lastEnvelope) > 0 ? DIRECT_OPENING_TEXT : DIRECT_CHECKING_TEXT,
			false
	case .Failed:
		return directFailedText(conversation.security), false
	case .Hidden:
		return
	case .Signed, .Encrypted:
	}
	text = conversation.lastContent
	if len(strings.trim_space(text)) == 0 {
		files := conversation.lastAttachments[:]
		text = directPreviewFilesText(
			len(files),
			conversation.previewFileName,
			len(files) > 0 && files[0].removed,
			len(files) > 0 ? files[0].removalKind : .Unknown,
			conversation.previewFilesChanged,
			allocator,
		)
	}
	return directPreviewCut(text, allocator), false
}

// The sentence for a deleted newest message that is not loaded: its delete's signature is
// checked here.
@(private = "file")
State_directPreviewTombstoneText :: proc(
	state: ^State,
	serverID: int,
	conversation: DirectConversationEntry,
) -> string {
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	recipientID := conversation.peerUserId
	if conversation.lastSenderId == conversation.peerUserId {
		recipientID = keys.ownUserID
	}
	check := MessageChangeCheck {
		kind                    = .Direct,
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		conversationID          = recipientID,
		senderUserID            = conversation.lastSenderId,
		original                = conversation.lastClientMessageId,
		sender                  = State_accountDevices(state, serverID, conversation.lastSenderId),
		isKept                  = State_directConversationEncrypted(
			state,
			serverID,
			conversation.peerUserId,
		),
	}
	verdict, _ := messageDeleteCheck(
		check,
		conversation.lastDeletion,
		conversation.lastDeletedLive,
	)
	return messageDeletedText(MessageEditView{deleteStatus = verdict})
}

// What a message with only files reads as: its one file's name (or why it was removed, as on
// its card), or how many there are. changed: the server changed the list, so none is shown.
directPreviewFilesText :: proc(
	count: int,
	name: string,
	removed: bool,
	removalKind: common.AttachmentRemovalKind,
	changed: bool,
	allocator := context.temp_allocator,
) -> string {
	switch {
	case changed:
		return common.ATTACHMENT_LIST_CHANGED_MESSAGE
	case count == 0:
		return ""
	case count > 1:
		return fmt.aprintf("%d attachments", count, allocator = allocator)
	case removed:
		return common.attachmentRemovedMessage(removalKind)
	}
	return fmt.aprintf("Attachment: %s", common.nameInText(name), allocator = allocator)
}

// The first line of text that has any, at most DIRECT_PREVIEW_MAX_BYTES of it. The view cuts it
// further to the row's width.
@(private = "file")
directPreviewCut :: proc(text: string, allocator := context.temp_allocator) -> string {
	line := strings.trim_space(text)
	if newline := strings.index_any(line, "\r\n"); newline >= 0 {
		line = strings.trim_right_space(line[:newline])
	}
	if len(line) <= DIRECT_PREVIEW_MAX_BYTES {
		return line
	}
	cut := ui.textCut(line, DIRECT_PREVIEW_MAX_BYTES)
	return fmt.aprintf("%s…", cut, allocator = allocator)
}
