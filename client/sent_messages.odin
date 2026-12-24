package client

import "../common"
import "core:hash"
import "core:strings"

// Messages this session sent that the server has not answered yet, and giving a refused one
// back to its draft (protocol 42, #137).
//
// The server answers every message with its echo or with a refusal, a ServerProtocolError that
// names the message (clientMessageId), so a refusal concerns that one message and nothing else:
//
// - State_messageRefused is where a named refusal goes. The message returns to the draft of the
//   room or conversation it was sent to, once, with its files as chips
//   (State_composerReturnFiles) and the server's reason in the chat status. Every other message
//   in flight, and every other request, stays as it is.
// - Sealed room messages are kept in flight by their room's chain (RoomChainRoom.inFlight in
//   room_chains.odin), which also sends them again when the room's key was out of date. Signed
//   room messages and all direct messages are kept here, in State.sentMessages, from the send
//   to this account's own echo.
// - A direct message refused because it was sealed to an outdated key (ServerSealRefused,
//   protocol 49) is sealed again instead (seal_refused.odin).
// - A refusal that names no message answers something else (a fetch, an admin request, a room
//   key envelope) and takes the older path in State_transportProtocolError.
// - Two things leave a message open, so that nobody knows whether it is stored: the server says
//   so (common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE names the message but refuses nothing), or the
//   connection ends before the answer, when sealed room messages move here as well
//   (State_roomChainsConnectionReset). It stays in flight until that is known, with its uploads
//   and their file keys, and never comes back to its draft before (sent_outcomes.odin, #329).
//
// The text and the files' names are wiped from memory when they are freed.

// A file a sent message listed: name is owned in a SentMessage and borrowed as an argument.
SentFile :: struct {
	blobId: common.AttachmentBlobID,
	name:   string,
}

// A message in flight to a room (roomID) or a direct conversation (peerUserID).
SentMessage :: struct {
	serverID:        int,
	roomID:          int,
	peerUserID:      int,
	clientMessageID: common.ClientMessageID,
	content:         string, // owned, wiped
	files:           [dynamic]SentFile,
	// How often a sealed direct message was sealed, this time included (seal_refused.odin).
	seals:           int,
	// State_newestKnownMessageID when it was sent: its own ID, if it is stored, is greater.
	newestKnownID:   int,
	// #329: its connection ended before the answer came, and the history is searched for it: every
	// message of the conversation from searchedTo on was looked at (0: all of them,
	// SENT_NOT_SEARCHED: none yet), on so many pages (sent_outcomes.odin).
	connectionEnded: bool,
	searchedTo:      int,
	pages:           int,
}

SentFiles_deinit :: proc(files: ^[dynamic]SentFile) {
	for &file in files {
		common.wipeAndDeleteString(&file.name)
	}
	delete(files^)
	files^ = nil
}

SentMessage_deinit :: proc(sent: ^SentMessage) {
	wipeString(sent.content)
	delete(sent.content)
	SentFiles_deinit(&sent.files)
	sent^ = {}
}

State_sentMessagesDeinit :: proc(state: ^State) {
	for &sent in state.sentMessages {
		SentMessage_deinit(&sent)
	}
	delete(state.sentMessages)
	state.sentMessages = nil
}

// The files of a message that lists the uploads blobIds (owned).
State_sentFiles :: proc(
	state: ^State,
	serverID: int,
	blobIds: []common.AttachmentBlobID,
) -> (
	files: [dynamic]SentFile,
) {
	for blobId in blobIds {
		name := ""
		if upload := State_findUploadedAttachment(state, serverID, blobId); upload != nil {
			name = upload.name
		}
		append(&files, SentFile{blobId = blobId, name = strings.clone(name)})
	}
	return
}

// The transport took a message: remembers it until its echo or its refusal. content and
// blobIds (finished uploads, attachments.odin) are borrowed.
State_noteSentMessage :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	clientMessageID: common.ClientMessageID,
	content: string,
	blobIds: []common.AttachmentBlobID,
	seals := 0,
) {
	sent := SentMessage {
		serverID        = serverID,
		roomID          = roomID,
		peerUserID      = peerUserID,
		clientMessageID = clientMessageID,
		content         = strings.clone(content),
		files           = State_sentFiles(state, serverID, blobIds),
		seals           = seals,
		newestKnownID   = State_newestKnownMessageID(state, serverID, roomID == 0),
	}
	append(&state.sentMessages, sent)
}

State_sentMessageIndex :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
) -> int {
	for sent, index in state.sentMessages {
		if sent.serverID == serverID && sent.clientMessageID == clientMessageID {
			return index
		}
	}
	return -1
}

// This account's own message came back: it is stored.
State_sentMessageEchoed :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
) {
	if index := State_sentMessageIndex(state, serverID, clientMessageID); index >= 0 {
		SentMessage_deinit(&state.sentMessages[index])
		ordered_remove(&state.sentMessages, index)
		State_messageOutcomeKnown(state)
	}
}

// The server refused message clientMessageID with reason (borrowed), or does not know yet.
State_messageRefused :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
	reason: string,
) {
	if reason == common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE {
		State_messageOutcomeUnknown(state, serverID, clientMessageID)
		return
	}
	if reason == common.MESSAGE_ALREADY_DELETED_MESSAGE {
		State_messageDeletedUnheard(state, serverID, clientMessageID)
		return
	}
	if State_roomChainsMessageRefused(state, serverID, clientMessageID, reason) {
		return
	}
	if index := State_sentMessageIndex(state, serverID, clientMessageID); index >= 0 {
		sent := state.sentMessages[index]
		ordered_remove(&state.sentMessages, index)
		defer SentMessage_deinit(&sent)
		State_returnToDraft(
			state,
			serverID,
			sent.roomID,
			sent.peerUserID,
			{
				{
					content = sent.content,
					files = sent.files[:],
					filesRefused = sentFilesRefused(reason),
				},
			},
		)
	} else if reason == common.ROOM_KEY_OUT_OF_DATE_MESSAGE ||
	   reason == common.MESSAGE_NOT_STORED_MESSAGE {
		// Sent again already, with the message before it that was refused because of the room's
		// key.
		return
	}
	State_setChatStatus(state, reason)
}

// ── Back to the draft ────────────────────────────────────────────

// A message that goes back to its draft (borrowed).
ReturnedMessage :: struct {
	content:      string,
	files:        []SentFile,
	filesRefused: bool, // see State_composerReturnFiles
}

// Whether the server refused a message for its files. This client lists only finished uploads
// that fit the message (State_attachmentsForMessage), so one of them is no longer there:
// the server sweeps uploads that wait too long for their message
// (HAYCHAT_ATTACHMENT_PENDING_HOURS). The refusal does not say which.
sentFilesRefused :: proc(reason: string) -> bool {
	return reason == common.ATTACHMENT_BIND_REFUSED_MESSAGE
}

// The messages at the front of a draft that were returned to it: the size and hash of that
// part, so the next returned message goes after them for as long as the user leaves them be.
DraftReturned :: struct {
	size:       int,
	hash:       u64,
	// What the composer's caret does not know yet: shiftBy bytes went into the draft in front
	// of offset shiftFrom since the composer was last drawn (DraftReturned_takeShift).
	shiftFrom:  int,
	shiftBy:    int,
}

// How far the text from offset from on moved since the last call. The view moves the caret with
// it (viewComposerReturnedText), so what the user is typing goes on where it was.
DraftReturned_takeShift :: proc(returned: ^DraftReturned) -> (from, by: int) {
	from, by = returned.shiftFrom, returned.shiftBy
	returned.shiftFrom, returned.shiftBy = 0, 0
	return
}

// The draft of a room (roomID) or a direct conversation (peerUserID), and what was returned to it.
State_draftWithReturned :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
) -> (
	draft: ^[dynamic]u8,
	returned: ^DraftReturned,
) {
	if roomID > 0 {
		cache := ServerRoomCache_roomCache(State_serverRoomCache(state, serverID), roomID)
		return &cache.draft, &cache.draftReturned
	}
	cache := ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		peerUserID,
	)
	return &cache.draft, &cache.draftReturned
}

// Puts messages, in order, in front of what is typed in the draft of a room (roomID) or a
// direct conversation (peerUserID), after the ones returned before, one per line, and their
// files among the draft's chips.
State_returnToDraft :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	messages: []ReturnedMessage,
) {
	texts := make([]string, len(messages), context.temp_allocator)
	for message, index in messages {
		texts[index] = message.content
	}
	draft, returned := State_draftWithReturned(state, serverID, roomID, peerUserID)
	draftReturnTexts(draft, returned, texts)
	for message in messages {
		State_composerReturnFiles(
			state,
			serverID,
			roomID,
			peerUserID,
			message.files,
			message.filesRefused,
		)
	}
}

// Rebuilds draft with texts (borrowed; empty ones, of messages with only files, are left out)
// after the messages returned before and in front of what was typed. The old buffer is wiped.
draftReturnTexts :: proc(draft: ^[dynamic]u8, returned: ^DraftReturned, texts: []string) {
	// Untouched means the same bytes up to the end of a line.
	kept := returned.size
	if kept > len(draft) ||
	   (kept < len(draft) && draft[kept] != '\n') ||
	   hash.fnv64a(draft[:kept]) != returned.hash {
		kept = 0
	}
	typed := draft[kept:]
	typedFrom := kept
	if kept > 0 && len(typed) > 0 {
		typed = typed[1:]
		typedFrom += 1
	}
	// Room for everything up front, so growing leaves no copy of the text behind.
	size := len(draft) + 1
	for text in texts {
		size += len(text) + 1
	}
	restored := make([dynamic]u8, 0, size)
	append(&restored, ..draft[:kept])
	for text in texts {
		if len(text) == 0 {
			continue
		}
		if len(restored) > 0 {
			append(&restored, '\n')
		}
		append(&restored, ..transmute([]u8)text)
	}
	returned.size = len(restored)
	returned.hash = hash.fnv64a(restored[:])
	if len(typed) > 0 {
		if len(restored) > 0 {
			append(&restored, '\n')
		}
		append(&restored, ..typed)
	}
	// Several returns before the next frame all go in front of the same typed text.
	if returned.shiftBy == 0 {
		returned.shiftFrom = typedFrom
	}
	returned.shiftBy += len(restored) - len(draft)
	wipeBytes(draft[:])
	delete(draft^)
	draft^ = restored
}
