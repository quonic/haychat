package client

import "../common"
import "core:slice"
import "core:sync"

// History pages without the sealed bytes (protocol 53, #85, message_sync_state.odin): when a
// conversation's file has everything the server has, the client asks for the list alone, which is a
// small part of the page. The bytes of the rows are put back from the file before anything else
// sees the page, so everything after that goes as it always did (message_cache_state.odin).
//
// The server's page stays the list of what is shown. A row whose bytes are not in the file (it was
// never opened here, or the disk did not read) makes the client ask for the page again in full, and
// for the conversation's other pages of this session too.

// A page that arrived while its conversation's file was being read.
MessageSyncHeldPage :: struct {
	key:   MessageSyncKey,
	event: ClientTransportRuntimeEvent,
}

// Whether the next history page of the conversation is asked for without the sealed bytes.
State_messageSyncOmits :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) -> bool {
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil || !serverSync.isOn {
		return false
	}
	// What the newest item is has to be known from this session.
	isKnown := serverSync.roomsListed
	if kind == .Direct {
		isKnown = !serverSync.directsDue && serverSync.directsUpTo > 0
	}
	conversation, found := serverSync.byKey[{kind, id}]
	if !isKnown || !found || conversation.asksInFull {
		return false
	}
	return(
		conversation.phase != .Stopped &&
		!conversation.mustLoad &&
		conversation.flushed > 0 &&
		conversation.flushed >= conversation.latest &&
		conversation.flushedMark == conversation.flushed \
	)
}

// Puts the sealed bytes of a history page's rows back. False when the page is not to be used: it
// waits for the conversation's file (State_messageSyncTakePage), or was asked for again in full.
// event has no kind then.
State_messageSyncCompletePage :: proc(
	state: ^State,
	event: ^ClientTransportRuntimeEvent,
) -> bool {
	key := MessageSyncKey{.Room, event.roomID}
	isOmitted := false
	if event.kind == .DirectHistoryReceived {
		key = {.Direct, event.peerUserID}
		for message in event.directMessages {
			isOmitted ||= message.sealedOmitted
		}
	} else {
		for message in event.messages {
			isOmitted ||= message.sealedOmitted
		}
	}
	if !isOmitted {
		return true
	}
	serverSync := State_messageSync(state, event.serverID)
	cached := State_messageCacheConversation(state, event.serverID, key.kind, key.id)
	if serverSync != nil && cached != nil && messageSyncFileIsLoading(cached) {
		append(&serverSync.heldPages, MessageSyncHeldPage{key, event^})
		event^ = {}
		return false
	}
	isComplete := serverSync != nil && cached != nil
	if event.kind == .DirectHistoryReceived {
		for &message in event.directMessages {
			if isComplete && message.sealedOmitted {
				isComplete = messageSyncFillRow(
					cached,
					message.senderId,
					message.id,
					message.clientMessageId,
					&message.envelope,
					&message.lastEdit,
				)
			}
		}
	} else {
		for &message in event.messages {
			if isComplete && message.sealedOmitted {
				isComplete = messageSyncFillRow(
					cached,
					message.senderId,
					message.id,
					message.clientMessageId,
					&message.sealed,
					&message.lastEdit,
				)
			}
		}
	}
	if isComplete {
		return true
	}
	State_messageSyncAskInFull(state, serverSync, key, event)
	ClientTransportRuntimeEvent_deinit(event)
	event^ = {}
	return false
}

@(private = "file")
messageSyncFileIsLoading :: proc(cached: ^MessageCacheConversation) -> bool {
	sync.guard(&cached.mutex)
	return cached.state == .Loading
}

// Takes the bytes of a row and of its latest edit from the file.
@(private = "file")
messageSyncFillRow :: proc(
	cached: ^MessageCacheConversation,
	senderUserID, messageID: int,
	clientMessageID: common.ClientMessageID,
	sealed: ^[]u8,
	lastEdit: ^common.MessageEdit,
) -> bool {
	if len(sealed^) == 0 {
		sealed^ = messageCacheEvidence(cached, {senderUserID, clientMessageID}, messageID, false)
	}
	if lastEdit.id > 0 && len(lastEdit.sealed) == 0 {
		ref := MessageCacheMessageRef{senderUserID, lastEdit.clientMessageId}
		lastEdit.sealed = messageCacheEvidence(cached, ref, lastEdit.id, true)
		if lastEdit.sealed == nil {
			return false
		}
	}
	return sealed^ != nil
}

// The sealed bytes that the file has of a message or an edit, for the caller to delete; nil when it
// has none. Of a direct message that is what its sender signed (directMessageEvidence).
messageCacheEvidence :: proc(
	cached: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
	messageID: int,
	isEdit: bool,
) -> []u8 {
	result, found := MessageCacheConversation_lookup(cached, ref, messageID, isEdit)
	defer MessageCacheFound_deinit(&found)
	if result != .Found {
		return nil
	}
	return slice.clone(found.message.evidence)
}

@(private = "file")
State_messageSyncAskInFull :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	key: MessageSyncKey,
	event: ^ClientTransportRuntimeEvent,
) {
	if serverSync != nil {
		serverSync.stats.fullPages += 1
		if conversation, found := serverSync.byKey[key]; found {
			conversation.asksInFull = true
		}
	}
	// Which page it was: the request says so, and without one the page's own last row.
	beforeMessageID, wasRequested := State_messageCacheTakeRequest(
		state,
		event.serverID,
		key.kind,
		key.id,
	)
	if key.kind == .Direct {
		if !wasRequested && len(event.directMessages) > 0 {
			beforeMessageID = event.directMessages[len(event.directMessages) - 1].id + 1
		}
		cache := State_serverDirectCache(state, event.serverID)
		ServerDirectCache_conversationCache(cache, key.id).isLoadingHistory = false
		State_requestDirectHistory(state, event.serverID, key.id, beforeMessageID)
		return
	}
	if !wasRequested && len(event.messages) > 0 {
		beforeMessageID = event.messages[len(event.messages) - 1].id + 1
	}
	cache := State_serverRoomCache(state, event.serverID)
	ServerRoomCache_roomCache(cache, key.id).isLoadingHistory = false
	State_requestRoomHistory(state, event.serverID, key.id, beforeMessageID)
}

// A page that waited for its conversation's file, which is read now: apply it like one that just
// arrived. The caller deinits it.
State_messageSyncTakePage :: proc(
	state: ^State,
) -> (
	event: ClientTransportRuntimeEvent,
	ok: bool,
) {
	for serverSync in state.messageSyncs {
		for held, index in serverSync.heldPages {
			cached := State_messageCacheConversation(
				state,
				serverSync.serverID,
				held.key.kind,
				held.key.id,
			)
			if cached == nil || !messageSyncFileIsLoading(cached) {
				event = held.event
				ordered_remove(&serverSync.heldPages, index)
				return event, true
			}
		}
	}
	return {}, false
}

ServerMessageSync_dropPages :: proc(serverSync: ^ServerMessageSync) {
	for &held in serverSync.heldPages {
		ClientTransportRuntimeEvent_deinit(&held.event)
	}
	clear(&serverSync.heldPages)
}
