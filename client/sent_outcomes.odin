package client

import "../common"

// What became of a message whose answer never came (#329).
//
// Two things leave a message this session sent open. Neither gives its text back, for a message
// that is stored and in the draft as well is soon there twice:
//
// - The server lost its database connection while it stored the message, and says that it does
//   not know yet (common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE). The message stays in flight: the
//   server looks as soon as it can, and answers with the echo or with a refusal.
// - The connection to the server ended first. Then the conversation's history has the answer,
//   because every message is in it with its client message ID. Once the next session has the list
//   of rooms, or of direct conversations, the client reads the newest page of each conversation
//   with such a message (State_sentMessagesFindOut) and older ones while they are needed
//   (State_sentMessagesPage). Found: it is stored, and nothing is left to do. Not found in
//   anything newer than what this client had seen when it sent the message: it is not stored, and
//   goes back to its draft like a refused one.
//
// The IDs of messages grow, over all conversations of a server, so the newest one seen before the
// send tells how far back the message can be. After SENT_OUTCOME_PAGES_MAX pages of this search the
// client gives the text back and says that it does not know. Pages the user scrolls to help the
// search when they fit, and do not count.

SENT_OUTCOME_PAGES_MAX :: 10
SENT_OUTCOME_UNKNOWN_TEXT ::
	"HayChat could not find out whether this message was stored; " +
	"look for it before you send it again"

// SentMessage.searchedTo while no page of the history says anything about the message.
SENT_NOT_SEARCHED :: max(int)

// The newest message ID this client knows of on serverID, in its rooms or (direct) in its direct
// conversations; 0 for none.
State_newestKnownMessageID :: proc(state: ^State, serverID: int, direct: bool) -> (newest: int) {
	if direct {
		index := State_serverDirectCacheIndex(state^, serverID)
		if index < 0 {
			return 0
		}
		cache := state.serverDirectCaches[index]
		for conversation in cache.caches {
			newest = max(newest, DirectConversationCache_newestID(conversation))
		}
		for conversation in cache.conversations {
			newest = max(newest, conversation.lastMessageID)
		}
		return
	}
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return 0
	}
	for cache in state.server_room_caches[index].roomCaches {
		newest = max(newest, RoomCache_newestID(cache))
	}
	return
}

RoomCache_newestID :: proc(cache: RoomCache) -> int {
	return len(cache.messages) > 0 ? cache.messages[len(cache.messages) - 1].id : 0
}

DirectConversationCache_newestID :: proc(cache: DirectConversationCache) -> int {
	return len(cache.messages) > 0 ? cache.messages[len(cache.messages) - 1].id : 0
}

// How many messages to a room (roomID) or a direct conversation (peerUserID) wait for an answer.
State_messagesInFlight :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
) -> (
	count: int,
) {
	for sent in state.sentMessages {
		count += int(
			sent.serverID == serverID &&
			sent.roomID == roomID &&
			sent.peerUserID == peerUserID,
		)
	}
	if room := State_findRoomChains(state, serverID, roomID); room != nil {
		for entry in room.inFlight {
			count += int(entry.editMessageID == 0)
		}
	}
	return
}

// Forgets the uploads of a message that is stored, or whose conversation is gone.
@(private = "file")
State_sentUploadsForget :: proc(state: ^State, sent: SentMessage) {
	for file in sent.files {
		State_forgetUploadedAttachment(state, sent.serverID, file.blobId)
	}
}

// The server does not know yet what became of message clientMessageID.
State_messageOutcomeUnknown :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
) {
	room, _ := State_roomChainsInFlight(state, serverID, clientMessageID)
	if room != nil || State_sentMessageIndex(state, serverID, clientMessageID) >= 0 {
		State_setChatStatus(state, common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE)
	}
}

// Message clientMessageID was stored, and somebody who found it in the history deleted it before
// the server could announce it. It is gone like any deleted message, not back in the draft.
State_messageDeletedUnheard :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
) {
	if room, place := State_roomChainsInFlight(state, serverID, clientMessageID); room != nil {
		entry := &room.inFlight[place]
		for attachment in entry.attachments {
			State_forgetUploadedAttachment(state, serverID, attachment.blobId)
		}
		RoomChainQueued_deinit(&entry.item)
		ordered_remove(&room.inFlight, place)
	} else if index := State_sentMessageIndex(state, serverID, clientMessageID); index >= 0 {
		State_sentUploadsForget(state, state.sentMessages[index])
		SentMessage_deinit(&state.sentMessages[index])
		ordered_remove(&state.sentMessages, index)
	} else {
		return
	}
	State_setChatStatus(state, common.MESSAGE_ALREADY_DELETED_MESSAGE)
}

// The outcome of a message is known, so the chat status no longer says that it is not. Several
// can be open at once only when the server was started again meanwhile.
State_messageOutcomeKnown :: proc(state: ^State) {
	if state.chat_status_message == common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE {
		State_clearChatStatus(state)
	}
}

// The connection to serverID ended, or a new one begins: only the history can tell what became
// of what was in flight. With removed the server itself is gone, and everything with it.
State_sentMessagesReset :: proc(state: ^State, serverID: int, removed: bool) {
	#reverse for &sent, index in state.sentMessages {
		if sent.serverID != serverID {
			continue
		}
		if removed {
			State_sentUploadsForget(state, sent)
			SentMessage_deinit(&sent)
			ordered_remove(&state.sentMessages, index)
			continue
		}
		sent.connectionEnded = true
		sent.searchedTo = SENT_NOT_SEARCHED
		sent.pages = 0
	}
}

// This session knows its rooms, or (direct) its direct conversations: asks for the newest page
// of every one with a message whose connection ended. One to a room this account is no longer in
// is dropped like the room's draft.
State_sentMessagesFindOut :: proc(state: ^State, serverID: int, direct: bool) {
	Conversation :: struct {
		roomID, peerUserID: int,
	}
	waiting := make([dynamic]Conversation, 0, 4, context.temp_allocator)
	#reverse for &sent, index in state.sentMessages {
		if sent.serverID != serverID || !sent.connectionEnded || direct != (sent.roomID == 0) {
			continue
		}
		if !direct &&
		   !ServerRoomCache_roomIsJoined(State_serverRoomCache(state, serverID), sent.roomID) {
			State_sentUploadsForget(state, sent)
			SentMessage_deinit(&sent)
			ordered_remove(&state.sentMessages, index)
			continue
		}
		append(&waiting, Conversation{sent.roomID, sent.peerUserID})
	}
	// A conversation listed twice, or whose page is on its way, is asked for once.
	for conversation in waiting {
		if direct {
			State_requestDirectHistory(state, serverID, conversation.peerUserID, 0)
		} else {
			State_requestRoomHistory(state, serverID, conversation.roomID, 0)
		}
	}
}

// The server refused something without saying what, maybe one of the pages: the next list
// (which follows when the server's database is back) asks for them again.
State_sentMessagesProtocolError :: proc(state: ^State, serverID: int) {
	for sent in state.sentMessages {
		if sent.serverID != serverID || !sent.connectionEnded {
			continue
		}
		if sent.roomID > 0 {
			cache := State_serverRoomCache(state, serverID)
			ServerRoomCache_roomCache(cache, sent.roomID).isLoadingHistory = false
		} else {
			cache := State_serverDirectCache(state, serverID)
			ServerDirectCache_conversationCache(cache, sent.peerUserID).isLoadingHistory = false
		}
	}
}

// Which page of the history sent needs next: the newest (0), or the one before this message.
@(private = "file")
State_sentNextPage :: proc(sent: SentMessage) -> int {
	return sent.searchedTo == SENT_NOT_SEARCHED ? 0 : sent.searchedTo
}

// A page of the history of a room (roomID) or a direct conversation (peerUserID): settles the
// messages to it whose connection ended, and asks for the next page while that takes one. rows
// (borrowed) are the page's, before is what it was asked with (0 for the newest page), and
// newestID the newest message that was in the cache when it arrived.
State_sentMessagesPage :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	before, newestID: int,
	rows: []MessageCachePageRow,
	hasOlder: bool,
) {
	low, high := SENT_NOT_SEARCHED, 0
	for row in rows {
		low = min(low, row.messageID)
		high = max(high, row.messageID)
	}
	if !hasOlder {
		low = 0
	}
	// An answer does not say what was asked. This one fits what was asked last.
	fits := before == 0 ? high >= newestID : high < before

	selfUserID := State_selfUserID(state, serverID)
	settled := make([dynamic]SentMessage, 0, 4, context.temp_allocator)
	returned := make([dynamic]ReturnedMessage, 0, 4, context.temp_allocator)
	reason := ""
	next, asksNext := 0, false
	for index := 0; index < len(state.sentMessages); {
		sent := &state.sentMessages[index]
		if sent.serverID != serverID ||
		   sent.roomID != roomID ||
		   sent.peerUserID != peerUserID ||
		   !sent.connectionEnded {
			index += 1
			continue
		}
		stored := false
		for row in rows {
			stored ||= row.ref == {selfUserID, sent.clientMessageID}
		}
		// The page this message waited for, or one that came in its place.
		sent.pages += int(before == State_sentNextPage(sent^))
		if fits && before == 0 {
			sent.searchedTo = low
		} else if fits && before >= sent.searchedTo {
			sent.searchedTo = min(sent.searchedTo, low)
		}
		switch {
		case stored:
			State_sentUploadsForget(state, sent^)
		case sent.searchedTo <= sent.newestKnownID:
			reason = len(reason) > 0 ? reason : common.MESSAGE_NOT_STORED_MESSAGE
			append(&returned, ReturnedMessage{content = sent.content, files = sent.files[:]})
		case sent.pages >= SENT_OUTCOME_PAGES_MAX:
			reason = SENT_OUTCOME_UNKNOWN_TEXT
			append(&returned, ReturnedMessage{content = sent.content, files = sent.files[:]})
		case:
			next = State_sentNextPage(sent^)
			asksNext = true
			index += 1
			continue
		}
		append(&settled, sent^)
		ordered_remove(&state.sentMessages, index)
	}
	if len(returned) > 0 {
		State_returnToDraft(state, serverID, roomID, peerUserID, returned[:])
		State_setChatStatus(state, reason)
	}
	for &sent in settled {
		SentMessage_deinit(&sent)
	}
	switch {
	case !asksNext:
	case roomID > 0:
		State_requestRoomHistory(state, serverID, roomID, next)
	case:
		State_requestDirectHistory(state, serverID, peerUserID, next)
	}
}
