package client

import "../common"
import "core:strings"

// Actions mutate State in place. The immediate-mode view calls them directly in response to
// input, and State_applyRuntimeEvent calls them for events queued by the network worker.

State_clearChatStatus :: proc(state: ^State) {
	if len(state.chat_status_message) == 0 {
		return
	}
	delete(state.chat_status_message)
	state.chat_status_message = ""
}

State_setChatStatus :: proc(state: ^State, message: string) {
	State_clearChatStatus(state)
	if len(message) == 0 {
		return
	}
	state.chat_status_message = strings.clone(message)
}

State_selectedTransport :: proc(state: ^State) -> (^ClientServerTransport, bool) {
	if state.selected_transport_index < 0 ||
	   state.selected_transport_index >= len(state.serverTransports) {
		return nil, false
	}

	return &state.serverTransports[state.selected_transport_index], true
}

RoomCache_deinit :: proc(cache: ^RoomCache) {
	for &entry in cache.messages {
		RoomMessageEntry_deinit(&entry)
	}
	delete(cache.messages)
	wipeBytes(cache.draft[:])
	delete(cache.draft)
	cache^ = {}
}

ServerRoomCache_deinit :: proc(cache: ^ServerRoomCache) {
	for room in cache.rooms {
		delete(room.name)
		delete(room.description)
	}
	delete(cache.rooms)
	for index in 0 ..< len(cache.roomCaches) {
		RoomCache_deinit(&cache.roomCaches[index])
	}
	delete(cache.roomCaches)
	AdminRoomSummaries_deinit(&cache.adminRooms)
	RoomGrantsList_deinit(&cache.roomGrants)
	delete(cache.roomGrantsWaits)
	cache^ = {}
}

State_serverRoomCache :: proc(state: ^State, serverID: int) -> ^ServerRoomCache {
	for index in 0 ..< len(state.server_room_caches) {
		if state.server_room_caches[index].serverID == serverID {
			return &state.server_room_caches[index]
		}
	}
	append(&state.server_room_caches, ServerRoomCache{serverID = serverID})
	return &state.server_room_caches[len(state.server_room_caches) - 1]
}

State_serverRoomCacheIndex :: proc(state: State, serverID: int) -> int {
	for index in 0 ..< len(state.server_room_caches) {
		if state.server_room_caches[index].serverID == serverID {
			return index
		}
	}
	return -1
}

ServerRoomCache_roomCacheIndex :: proc(cache: ServerRoomCache, roomID: int) -> int {
	for index in 0 ..< len(cache.roomCaches) {
		if cache.roomCaches[index].roomID == roomID {
			return index
		}
	}
	return -1
}

ServerRoomCache_roomIsJoined :: proc(cache: ^ServerRoomCache, roomID: int) -> bool {
	for room in cache.rooms {
		if room.id == roomID {
			return true
		}
	}
	return false
}

ServerRoomCache_roomCache :: proc(cache: ^ServerRoomCache, roomID: int) -> ^RoomCache {
	for index in 0 ..< len(cache.roomCaches) {
		if cache.roomCaches[index].roomID == roomID {
			return &cache.roomCaches[index]
		}
	}
	append(&cache.roomCaches, RoomCache{roomID = roomID})
	return &cache.roomCaches[len(cache.roomCaches) - 1]
}

ServerRoomCache_removeRoom :: proc(cache: ^ServerRoomCache, roomID: int) {
	for index in 0 ..< len(cache.rooms) {
		if cache.rooms[index].id == roomID {
			delete(cache.rooms[index].name)
			delete(cache.rooms[index].description)
			unordered_remove(&cache.rooms, index)
			break
		}
	}
	for index in 0 ..< len(cache.roomCaches) {
		if cache.roomCaches[index].roomID == roomID {
			RoomCache_deinit(&cache.roomCaches[index])
			unordered_remove(&cache.roomCaches, index)
			break
		}
	}
}

// Returns true when the message was new to the cache.
RoomCache_mergeMessage :: proc(cache: ^RoomCache, message: common.StoredChatMessage) -> bool {
	if message.id <= 0 {
		return false
	}
	for &existing in cache.messages {
		if existing.id == message.id {
			// Protocol 28: a page fetched again carries the server's removed flags (a removal
			// made in SQL reaches clients only this way).
			messageAttachmentsNoteRemoved(
				existing.attachments[:],
				existing.files[:],
				message.attachments[:],
			)
			return false
		}
	}
	clone := RoomMessageEntry {
		message = common.StoredChatMessage {
			id = message.id,
			senderId = message.senderId,
			senderNickname = strings.clone(message.senderNickname),
			roomId = message.roomId,
			timestamp = strings.clone(message.timestamp),
			content = strings.clone(message.content),
			clientMessageId = message.clientMessageId,
			signature = message.signature,
			signer = message.signer,
			attachments = common.AttachmentRefs_clone(message.attachments[:]),
			// Protocol 30: checked once the message itself is (message_edits.odin).
			editCount = message.editCount,
			lastEdit = common.MessageEdit_clone(message.lastEdit),
			deleted = message.deleted,
			deletion = common.MessageDeletion_clone(message.deletion),
		},
		// Every message is opened or checked by room_chains.odin after the merge: a sealed one
		// is opened, a plaintext one's signature checked (protocol 22). Until then it is
		// Pending with no reason, and never shown.
		security = {protection = .Pending},
	}
	if len(message.sealed) > 0 {
		clone.sealed = make([]u8, len(message.sealed))
		copy(clone.sealed, message.sealed)
	}
	insertIndex := len(cache.messages)
	for index in 0 ..< len(cache.messages) {
		if message.id < cache.messages[index].id {
			insertIndex = index
			break
		}
	}
	append(&cache.messages, clone)
	for index := len(cache.messages) - 1; index > insertIndex; index -= 1 {
		cache.messages[index] = cache.messages[index - 1]
	}
	cache.messages[insertIndex] = clone
	if cache.oldestMessageID == 0 || message.id < cache.oldestMessageID {
		cache.oldestMessageID = message.id
	}
	return true
}

// Requests are skipped while the server is not connected; the Connected event requests the
// room list again, and the room list requests the selected room's history.
State_requestRoomList :: proc(state: ^State, serverID: int) {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return
	}
	cache := State_serverRoomCache(state, serverID)
	if cache.roomsLoading {
		return
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	if ClientServerTransport_requestRoomList(transport) {
		cache.roomsLoading = true
	} else if len(transport.lastError) > 0 {
		State_setChatStatus(state, transport.lastError)
	}
}

// Asks for a page of a room's or a direct conversation's history, before beforeMessageID (0: the
// newest page), without the sealed bytes when the message cache has them (omitSealed).
HistoryRequestBridge :: #type proc(
	transport: ^ClientServerTransport,
	kind: common.ReadMarkerKind,
	id, beforeMessageID: int,
	omitSealed: bool,
) -> bool

// Tests replace it to see which pages are asked for.
historyRequestBridge: HistoryRequestBridge = ClientServerTransport_requestHistory

ClientServerTransport_requestHistory :: proc(
	transport: ^ClientServerTransport,
	kind: common.ReadMarkerKind,
	id, beforeMessageID: int,
	omitSealed: bool,
) -> bool {
	request :=
		kind == .Direct \
		? ClientServerTransport_requestDirectHistory \
		: ClientServerTransport_requestRoomHistory
	return request(transport, id, beforeMessageID, common.HISTORY_PAGE_MAX_MESSAGES, omitSealed)
}

State_requestRoomHistory :: proc(state: ^State, serverID: int, roomID: int, beforeMessageID: int) {
	cache := State_serverRoomCache(state, serverID)
	roomCache := ServerRoomCache_roomCache(cache, roomID)
	if roomCache.isLoadingHistory {
		return
	}
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	omits := State_messageSyncOmits(state, serverID, .Room, roomID)
	if historyRequestBridge(transport, .Room, roomID, beforeMessageID, omits) {
		roomCache.isLoadingHistory = true
		roomCache.historyBeforeID = beforeMessageID
		State_messageCacheHistoryRequested(state, serverID, .Room, roomID, beforeMessageID)
	} else if len(transport.lastError) > 0 {
		State_setChatStatus(state, transport.lastError)
	}
}

// Returns an owned copy of value with tabs expanded for consistent input rendering.
normalizeTabs :: proc(value: string) -> string {
	normalized, allocated := strings.replace_all(value, "\t", "    ")
	if !allocated {
		return strings.clone(value)
	}
	return normalized
}

// Returns the draft buffer of the selected room, or nil when no room is selected. The pointer
// is only valid until the room caches are next modified.
State_selectedRoomDraft :: proc(state: ^State) -> ^[dynamic]u8 {
	if state.selected_channel_id == 0 {
		return nil
	}
	cache := State_serverRoomCache(state, state.selected_server_id)
	return &ServerRoomCache_roomCache(cache, state.selected_channel_id).draft
}

// Peer user IDs belong to one server, so switching servers closes any open conversation and
// the room editor.
State_switchToServer :: proc(state: ^State, serverID: int) {
	// Leaving a server's sign-up screen forgets its code (registration.odin).
	if state.signUpForm.serverID != serverID {
		State_wipeSignUpForm(state)
	}
	State_closeRoomEditor(state)
	State_closeServerSettings(state)
	State_closeDirectConversation(state)
	state.selected_server_id = serverID
	state.selected_transport_index = State_selectedTransportIndexForServerID(state^, serverID)
	state.selected_channel_id = 0
	// Coming back to it: a link's invite still waiting fills its form again (#108).
	State_refillLinkInvite(state, serverID)
	State_requestRoomList(state, serverID)
	State_clearChatStatus(state)
}

// Showing a room replaces whatever the main pane showed, the room editor included.
State_switchToChannel :: proc(state: ^State, serverID: int, roomID: int) {
	State_closeRoomEditor(state)
	State_closeServerSettings(state)
	State_closeDirectConversation(state)
	state.selected_server_id = serverID
	state.selected_transport_index = State_selectedTransportIndexForServerID(state^, serverID)
	if roomID == 0 {
		state.selected_channel_id = common.GENERAL_ROOM_ID
	} else {
		state.selected_channel_id = roomID
	}
	cache := State_serverRoomCache(state, state.selected_server_id)
	roomCache := ServerRoomCache_roomCache(cache, state.selected_channel_id)
	if !roomCache.initialHistoryLoaded {
		State_requestRoomHistory(state, state.selected_server_id, state.selected_channel_id, 0)
	}
	State_clearChatStatus(state)
}

// Sends the selected room's draft. The draft is cleared only once the transport accepted it;
// the message itself appears when the server echoes it back, and comes back to the draft when
// the server refuses it (sent_messages.odin).
// checkPermission false (the headless harness) leaves the SendMessages check to the server, so
// an agent sees its refusal.
// Protocol 27: attachments names finished uploads to this room (attachments.odin) that the
// message lists; with them the text may be empty.
State_sendChannelChat :: proc(
	state: ^State,
	checkPermission := true,
	attachments: []common.AttachmentBlobID = nil,
) -> bool {
	if state.selected_channel_id == 0 {
		State_setChatStatus(state, "No channel selected")
		return false
	}
	draft := State_selectedRoomDraft(state)
	newMessage := normalizeTabs(string(draft[:]))
	defer delete(newMessage)

	transport, transportOK := State_selectedTransport(state)
	if !transportOK {
		State_setChatStatus(state, "No server transport selected")
		return false
	}
	if transport.serverID != state.selected_server_id {
		State_setChatStatus(state, "Selected transport does not match the active server")
		return false
	}
	// Protocol 24: the server refuses it too; saying so here keeps the draft.
	if checkPermission &&
	   !State_hasRoomPermission(
		state,
		state.selected_server_id,
		state.selected_channel_id,
		.SendMessages,
	) {
		State_setChatStatus(state, ROOM_SEND_NOT_PERMITTED_NOTE)
		return false
	}
	if checkPermission &&
	   len(attachments) > 0 &&
	   !State_hasRoomPermission(
		   state,
		   state.selected_server_id,
		   state.selected_channel_id,
		   .AttachFiles,
	   ) {
		State_setChatStatus(state, common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE)
		return false
	}
	// A message with files may have no text (D15).
	if len(attachments) > 0 && len(strings.trim_space(newMessage)) == 0 {
		delete(newMessage)
		newMessage = strings.clone("")
	}
	// Protocol 19: an encrypted room's message is sealed with this session's sender chain, and
	// waits for it ("Setting up encryption…") when the chain is not set up yet.
	if State_roomIsEncrypted(state, state.selected_server_id, state.selected_channel_id) {
		if len(strings.trim_space(newMessage)) == 0 && len(attachments) == 0 {
			State_setChatStatus(state, "Cannot send an empty message")
			return false
		}
		if len(newMessage) > common.CHAT_MESSAGE_MAX_BYTES {
			State_setChatStatus(state, "Message is too long")
			return false
		}
		_, entries, attachError := State_attachmentsForMessage(
			state,
			state.selected_server_id,
			state.selected_channel_id,
			0,
			attachments,
			sealed = true,
		)
		defer attachmentEntriesWipe(entries)
		if len(attachError) > 0 {
			State_setChatStatus(state, attachError)
			return false
		}
		// The text leaves the draft first: a message that cannot be sent at all is back in it,
		// with its files among the chips, when State_roomChainsSend returns.
		typed := draft^
		draft^ = nil
		outcome, errorMessage := State_roomChainsSend(
			state,
			state.selected_server_id,
			state.selected_channel_id,
			newMessage,
			entries,
		)
		wipeString(newMessage)
		if outcome == .Refused {
			State_selectedRoomDraft(state)^ = typed
			State_setChatStatus(state, errorMessage)
			return false
		}
		wipeBytes(typed[:])
		delete(typed)
		if outcome == .Sent {
			State_clearChatStatus(state)
		}
		return outcome != .GivenBack
	}
	refs, _, attachError := State_attachmentsForMessage(
		state,
		state.selected_server_id,
		state.selected_channel_id,
		0,
		attachments,
		sealed = false,
	)
	if len(attachError) > 0 {
		State_setChatStatus(state, attachError)
		return false
	}
	// Protocol 22 (#90): every plaintext message is signed by this profile (protocol 27: with
	// its attachments, under the v2 or v3 label).
	send, signError := State_signRoomChat(
		state,
		state.selected_server_id,
		state.selected_channel_id,
		newMessage,
		refs,
	)
	if len(signError) > 0 {
		State_setChatStatus(state, signError)
		return false
	}
	// The worker may replace lastError at any time, so copy it while holding the lock.
	ClientNetworkWorker_lock(state.networkWorker)
	sent := roomChatSendBridge(transport, send)
	sendError := sent ? "" : strings.clone(transport.lastError)
	ClientNetworkWorker_unlock(state.networkWorker)
	defer if !sent do delete(sendError)

	if sent {
		State_noteSentMessage(
			state,
			state.selected_server_id,
			state.selected_channel_id,
			0,
			send.clientMessageID,
			newMessage,
			attachments,
		)
		wipeBuffer(draft)
		State_clearChatStatus(state)
	} else if len(sendError) > 0 {
		State_setChatStatus(state, sendError)
	} else {
		State_setChatStatus(state, "Failed to send room chat message")
	}
	return sent
}

State_loadOlderRoomHistory :: proc(state: ^State) {
	if state.selected_channel_id == 0 {
		return
	}
	cache := State_serverRoomCache(state, state.selected_server_id)
	roomCache := ServerRoomCache_roomCache(cache, state.selected_channel_id)
	if roomCache.hasOlder && roomCache.oldestMessageID > 0 {
		State_requestRoomHistory(
			state,
			state.selected_server_id,
			state.selected_channel_id,
			roomCache.oldestMessageID,
		)
	}
}

// Strings are borrowed; the room cache keeps its own copies. A new message from someone else
// above the room's marker counts as unread unless the room is viewed (read_state.odin). A sealed
// message (protocol 19) is opened once merged (room_chains.odin).
State_receiveRoomChat :: proc(
	state: ^State,
	serverID, roomID, senderID, messageID: int,
	senderNickname, timestamp, content: string,
	clientMessageID := common.ClientMessageID{},
	sealed: []u8 = nil,
	signature := common.SignatureBytes{},
	attachments: []common.AttachmentRef = nil,
	signer := common.MessageSigner{},
) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return
	}
	// This account's own message is stored: it is not in flight any more, and (protocol 27) it
	// bound these uploads.
	if senderID == State_selfUserID(state, serverID) {
		State_sentMessageEchoed(state, serverID, clientMessageID)
		State_attachmentsNoteBound(state, serverID, attachments)
	}
	cache := State_serverRoomCache(state, serverID)
	roomCache := ServerRoomCache_roomCache(cache, roomID)
	merged := RoomCache_mergeMessage(
		roomCache,
		common.StoredChatMessage {
			id = messageID,
			senderId = senderID,
			senderNickname = senderNickname,
			roomId = roomID,
			timestamp = timestamp,
			content = content,
			clientMessageId = clientMessageID,
			sealed = sealed,
			signature = signature,
			signer = signer,
			attachments = attachmentRefsPayload(attachments),
		},
	)
	State_roomChainsMessageEchoed(state, serverID, roomID, senderID, clientMessageID)
	if merged {
		State_roomMessageEntry(state, serverID, roomID, messageID).isLive = true
		State_roomChainsOpenMessage(state, serverID, roomID, messageID)
	}
	// A message that is not shown (#90) does not count as unread.
	if summary := State_roomSummary(state, serverID, roomID);
	   merged &&
	   summary != nil &&
	   State_roomMessageShown(state, serverID, roomID, messageID) &&
	   readStateCountsMessage(
		   state,
		   .Room,
		   serverID,
		   roomID,
		   senderID,
		   messageID,
		   summary.lastReadMessageId,
	   ) {
		summary.unreadCount = min(summary.unreadCount + 1, common.UNREAD_COUNT_CAP)
		State_messageNoteCountedUnread(state, serverID, .Room, roomID, messageID)
	}
	State_clearChatStatus(state)
}

// Takes ownership of rooms and clears the caller's array.
State_receiveRoomList :: proc(state: ^State, serverID: int, rooms: ^[dynamic]common.RoomSummary) {
	cache := State_serverRoomCache(state, serverID)
	for room in cache.rooms {
		delete(room.name)
		delete(room.description)
	}
	delete(cache.rooms)
	cache.rooms = rooms^
	rooms^ = nil
	cache.roomsLoaded = true
	cache.roomsLoading = false
	cache.roomsCurrent = true
	// Protocol 24: the list carries this account's room permissions.
	State_roomEditorPermissionsLost(state, serverID)
	State_roomEditorRoomsListed(state, serverID)
	State_composerRoomsChanged(state, serverID)
	for index := len(cache.roomCaches) - 1; index >= 0; index -= 1 {
		if !ServerRoomCache_roomIsJoined(cache, cache.roomCaches[index].roomID) {
			RoomCache_deinit(&cache.roomCaches[index])
			unordered_remove(&cache.roomCaches, index)
		}
	}
	State_messageCacheRoomsListed(state, serverID)
	State_rememberKeptNames(state, serverID)
	State_messageSyncRoomsListed(state, serverID)
	State_sentMessagesFindOut(state, serverID, direct = false)
	if serverID != state.selected_server_id {
		return
	}
	if !ServerRoomCache_roomIsJoined(cache, state.selected_channel_id) {
		if len(cache.rooms) > 0 {
			state.selected_channel_id = cache.rooms[0].id
			State_requestRoomHistory(state, serverID, state.selected_channel_id, 0)
		} else {
			state.selected_channel_id = 0
		}
		return
	}
	// The selected room may not have loaded yet (first connect) or may be stale (reconnect).
	roomCache := ServerRoomCache_roomCache(cache, state.selected_channel_id)
	if !roomCache.initialHistoryLoaded {
		State_requestRoomHistory(state, serverID, state.selected_channel_id, 0)
	}
}

// Messages are borrowed; each merged message is cloned into the room cache.
State_receiveRoomHistory :: proc(
	state: ^State,
	serverID, roomID: int,
	messages: []common.StoredChatMessage,
	hasOlder: bool,
) {
	cache := State_serverRoomCache(state, serverID)
	roomCache := ServerRoomCache_roomCache(cache, roomID)
	before, newestID := roomCache.historyBeforeID, RoomCache_newestID(roomCache^)
	for message in messages {
		if !RoomCache_mergeMessage(roomCache, message) {
			// Protocol 30: a cached message takes the server's latest edit and tombstone.
			if entry := State_roomMessageEntry(state, serverID, roomID, message.id);
			   entry != nil {
				State_roomEntryMergeServer(state, serverID, roomID, entry, message)
			}
		}
	}
	roomCache.initialHistoryLoaded = true
	roomCache.isLoadingHistory = false
	roomCache.hasOlder = hasOlder
	// Sealed messages (protocol 19) are opened once the page is merged.
	State_roomChainsOpenNew(state, serverID, roomID)
	rows := make([]MessageCachePageRow, len(messages), context.temp_allocator)
	for message, index in messages {
		ref := MessageCacheMessageRef{message.senderId, message.clientMessageId}
		rows[index] = {message.id, ref, message.deleted}
	}
	if State_roomIsEncrypted(state, serverID, roomID) {
		State_messageCacheHistoryReceived(state, serverID, .Room, roomID, rows)
	}
	State_sentMessagesPage(state, serverID, roomID, 0, before, newestID, rows, hasOlder)
}

// Falls back to another joined room when the selected room goes away: #general while it
// exists, otherwise the first room in the list.
State_fallBackFromRemovedRoom :: proc(state: ^State, serverID, roomID: int) {
	if serverID != state.selected_server_id || roomID != state.selected_channel_id {
		return
	}
	cache := State_serverRoomCache(state, serverID)
	state.selected_channel_id = 0
	if ServerRoomCache_roomIsJoined(cache, common.GENERAL_ROOM_ID) {
		state.selected_channel_id = common.GENERAL_ROOM_ID
	} else if len(cache.rooms) > 0 {
		state.selected_channel_id = cache.rooms[0].id
	}
}

// userID (protocol 15) is the account that joined or left. Another account's change only
// refreshes the room's member list where it is shown; this account's (or 0, which an older
// notice never sends) changes the room list.
State_roomMembershipChanged :: proc(
	state: ^State,
	serverID, roomID: int,
	joined: bool,
	userID := 0,
) {
	State_roomMembersChanged(state, serverID, roomID)
	if userID != 0 && userID != State_selfUserID(state, serverID) {
		return
	}
	if !joined {
		State_messageCacheRoomLeft(state, serverID, roomID)
		ServerRoomCache_removeRoom(State_serverRoomCache(state, serverID), roomID)
		State_messageSyncRoomGone(state, serverID, roomID)
		State_fallBackFromRemovedRoom(state, serverID, roomID)
		State_roomEditorRoomChanged(state, serverID, roomID)
		State_voiceRoomRemoved(state, serverID, roomID)
	}
	State_requestRoomList(state, serverID)
}

// Takes ownership of room when it replaces a joined room and clears the caller's copy;
// otherwise the caller still owns it. ServerEditRoom carries no read state, so the room keeps
// its marker and unread count.
State_roomEdited :: proc(state: ^State, serverID, roomID: int, room: ^common.RoomSummary) {
	// The form would otherwise save over a change it never showed.
	State_roomEditorRoomChanged(state, serverID, roomID)
	cache := State_serverRoomCache(state, serverID)
	// An admin's list of every room keeps its own copy.
	for &entry in cache.adminRooms {
		if entry.room.id == roomID {
			previousPermissions := entry.room.myPermissions
			delete(entry.room.name)
			delete(entry.room.description)
			entry.room = room^
			entry.room.name = strings.clone(room.name)
			entry.room.description = strings.clone(room.description)
			entry.room.lastReadMessageId = 0
			entry.room.unreadCount = 0
			// Protocol 24: ServerEditRoom carries no permissions; keep the list's.
			entry.room.myPermissions = previousPermissions
		}
	}
	for index in 0 ..< len(cache.rooms) {
		if cache.rooms[index].id == roomID {
			delete(cache.rooms[index].name)
			delete(cache.rooms[index].description)
			edited := room^
			edited.lastReadMessageId = cache.rooms[index].lastReadMessageId
			edited.unreadCount = cache.rooms[index].unreadCount
			edited.myPermissions = cache.rooms[index].myPermissions
			cache.rooms[index] = edited
			room^ = {}
			// A room made voice-only takes no files any more.
			State_composerRoomsChanged(state, serverID)
			return
		}
	}
}

State_roomDeleted :: proc(state: ^State, serverID, roomID: int) {
	State_roomEditorRoomDeleted(state, serverID, roomID)
	cache := State_serverRoomCache(state, serverID)
	for index in 0 ..< len(cache.adminRooms) {
		if cache.adminRooms[index].room.id == roomID {
			delete(cache.adminRooms[index].room.name)
			delete(cache.adminRooms[index].room.description)
			ordered_remove(&cache.adminRooms, index)
			break
		}
	}
	ServerRoomCache_removeRoom(State_serverRoomCache(state, serverID), roomID)
	State_messageSyncRoomGone(state, serverID, roomID)
	State_fallBackFromRemovedRoom(state, serverID, roomID)
	State_voiceRoomRemoved(state, serverID, roomID)
	State_setPicturesLoadHere(state, serverID, .Room, roomID, false)
	State_requestRoomList(state, serverID)
}

// Message is borrowed. The loading flag is cleared on the selected room of the reporting
// server's cache, because protocol errors do not say which request failed, except the refusal of
// a message (protocol 42), which names it: that one goes back to its draft and nothing else
// changes (sent_messages.odin); the one of a key published too often (protocol 49), which only that
// waits for; and the one of keys that are older than the server's (protocol 50), which are sent
// again. A refusal for the device lists a message names (protocol 54) also asks for this account's,
// and one of this device's bundle for the lists it names (protocol 50) only does that. If another
// device has its key, it makes a new one.
State_transportProtocolError :: proc(
	state: ^State,
	serverID: int,
	message: string,
	clientMessageID := common.ClientMessageID{},
) {
	listRefused := messageDeviceListRefused(message)
	if common.clientMessageIDIsSet(clientMessageID) {
		reason := listRefused ? MESSAGE_DEVICE_LIST_UNKNOWN_TEXT : message
		State_messageRefused(state, serverID, clientMessageID, reason)
		if listRefused {
			State_ownListsRefused(state, serverID)
		}
		return
	}
	if message == common.MESSAGE_REPORT_LIMIT_MESSAGE {
		// Only requests about reports are counted, so nothing else lost its answer.
		State_messageReportsProtocolError(state, serverID, message)
		return
	}
	if message == common.ENCRYPTION_KEY_RATE_MESSAGE {
		State_e2eePublishRefusedForNow(state, serverID)
		return
	}
	if message == common.ENCRYPTION_KEY_OLDER_MESSAGE &&
	   (State_ownKeyIsOlder(state, serverID) || State_e2eePublishAsNewer(state, serverID)) {
		return
	}
	if message == common.ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE &&
	   State_ownKeyIsShared(state, serverID) {
		return
	}
	if message == common.ENCRYPTION_KEY_LISTS_MESSAGE {
		State_e2eePublishRefusedForLists(state, serverID)
		return
	}
	if message == common.SYNC_REQUEST_INVALID_MESSAGE {
		State_messageSyncRequestRefused(state, serverID)
		return
	}
	if State_roomLogChangeRefused(state, serverID, message) {
		return // Only a change of a member list is refused with it, and it goes out again
	}
	cache := State_serverRoomCache(state, serverID)
	if state.selected_channel_id != 0 {
		ServerRoomCache_roomCache(cache, state.selected_channel_id).isLoadingHistory = false
	}
	State_messageCacheForgetRequests(state, serverID)
	State_directProtocolError(state, serverID)
	State_sentMessagesProtocolError(state, serverID)
	State_roomEditorProtocolError(state, serverID, message)
	State_roomMembersProtocolError(state, serverID)
	State_adminProtocolError(state, serverID, message)
	State_replaceAccountProtocolError(state, serverID, message)
	State_moderationProtocolError(state, serverID)
	State_roomLogStatusProtocolError(state, serverID, message)
	State_registrationProtocolError(state, serverID, message)
	State_e2eeProtocolError(state, serverID)
	State_roomLogsProtocolError(state, serverID)
	switch {
	case message == common.ENCRYPTION_KEY_OLDER_MESSAGE:
		State_setChatStatus(state, ENCRYPTION_KEY_CLOCK_TEXT)
	case listRefused:
		State_setChatStatus(state, MESSAGE_DEVICE_LIST_UNKNOWN_TEXT)
	case:
		State_setChatStatus(state, message)
	}
	// After the status: a refused sealed message puts its own reason there.
	State_roomChainsProtocolError(state, serverID, message)
	State_voiceE2EEProtocolError(state, serverID, message)
	State_messageChangeProtocolError(state, serverID, message)
	State_messageReportsProtocolError(state, serverID, message)
	State_directEditProtocolError(state, serverID, message)
	if listRefused {
		State_ownListsRefused(state, serverID)
	}
}

// Applies one decoded runtime event. Fields whose ownership moves into State are cleared on
// the event, so the caller must still run ClientTransportRuntimeEvent_deinit afterwards.
State_applyRuntimeEvent :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	State_messageSyncLive(state, event)
	switch event.kind {
	case .RoomChatReceived:
		State_receiveRoomChat(
			state,
			event.serverID,
			event.roomID,
			event.senderID,
			event.messageID,
			event.senderNickname,
			event.timestamp,
			event.message,
			event.clientMessageID,
			event.sealed,
			event.signature,
			event.attachments[:],
			event.signer,
		)
	case .RoomKeyEnvelopeReceived, .RoomKeysReceived:
		State_receiveRoomKeys(state, event)
	case .SealRefused:
		State_sealRefused(state, event.serverID, event.sealRefused)
	case .RoomKeyRequested:
		State_receiveRoomKeyRequest(
			state,
			event.serverID,
			event.roomID,
			event.roomKeyEpoch,
			event.senderID,
			event.peerUserID,
			event.roomKeyDevice,
			event.roomKeyChainID,
		)
	case .RoomListReceived:
		State_receiveRoomList(state, event.serverID, &event.rooms)
		State_roomLogsRoomsListed(state, event.serverID)
		// Protocol 24: the list carries this account's room permissions.
		State_voiceApplySpeakPermission(state)
		State_messageReportsSync(state, event.serverID)
	case .RoomHistoryReceived:
		if !State_messageSyncCompletePage(state, event) {
			return
		}
		State_receiveRoomHistory(
			state,
			event.serverID,
			event.roomID,
			event.messages[:],
			event.hasOlder,
		)
	case .RoomMembershipChanged:
		State_roomMembershipChanged(
			state,
			event.serverID,
			event.roomID,
			event.joined,
			event.peerUserID,
		)
	case .RoomEdited:
		State_roomEdited(state, event.serverID, event.roomID, &event.room)
	case .RoomDeleted:
		State_roomDeleted(state, event.serverID, event.roomID)
	case .RoomCreated:
		// An encrypted room's Create entry is signed first; roomCreated takes the room.
		State_roomLogRoomCreated(state, event.serverID, event.room)
		State_roomCreated(state, event.serverID, &event.room, event.isMember)
	case .ProtocolError:
		State_transportProtocolError(
			state,
			event.serverID,
			event.message,
			event.clientMessageID,
		)
	case .Connecting:
		State_connectionStarted(state, event)
	case .Connected:
		State_connectionEstablished(state, event)
	case .ConnectFailed:
		State_connectionFailed(state, event)
	case .Disconnected:
		State_connectionLost(state, event)
		State_forgetOnlineDevices(state, event.serverID)
	case .DirectMessageReceived:
		State_receiveDirectMessage(state, event.serverID, event.directMessage)
	case .DirectHistoryReceived:
		if !State_messageSyncCompletePage(state, event) {
			return
		}
		State_receiveDirectHistory(
			state,
			event.serverID,
			event.peerUserID,
			event.directMessages[:],
			event.hasOlder,
		)
	case .UserListReceived:
		State_receiveUserList(state, event.serverID, &event.users)
		State_messageReportsSync(state, event.serverID)
		State_e2eeDirectoryReceived(state, event.serverID)
		// The open conversation's peer may have a key now (#285).
		State_directFetchOpenPeerKey(state, event.serverID)
	case .DirectConversationsReceived:
		State_receiveDirectConversations(state, event.serverID, &event.conversations)
	case .UserPresenceChanged:
		userID, online := event.user.id, event.user.isOnline
		State_userPresenceChanged(state, event.serverID, &event.user)
		if online && userID != State_selfUserID(state, event.serverID) {
			// A member who may hold chains this session waits for (Full history rooms).
			State_roomChainsMemberOnline(state, event.serverID, userID)
		}
	case .ReadMarkerReceived:
		State_receiveReadMarker(state, event.serverID, event.readMarker)
	case .VoiceParticipants:
		State_receiveVoiceParticipants(
			state,
			event.serverID,
			event.roomID,
			&event.voiceParticipants,
			event.voiceRecipientJoined,
		)
	case .VoiceJoinRejected:
		State_voiceJoinRejected(state, event.serverID, event.roomID, &event.message)
	case .VoiceLeft:
		State_voiceLeft(state, event.serverID, event.roomID, &event.message)
	case .VoiceKeyReceived:
		State_voiceE2EEReceiveKey(state, event.serverID, &event.voiceKey)
	case .VoiceKeyRequested:
		State_voiceE2EEReceiveRequest(state, event.serverID, event.roomID, event.peerUserID)
	case .VideoStreamsReceived:
		State_videoReceiveStreams(state, event.serverID, event.roomID, &event.videoStreams)
	case .VideoStartRejected:
		State_videoStreamOver(state, event.serverID, event.roomID, event.videoKind, &event.message)
	case .VideoStreamEnded:
		State_videoStreamEnded(
			state,
			event.serverID,
			event.roomID,
			event.videoKind,
			&event.message,
		)
	case .VideoKeyframeRequested:
		State_videoKeyframeRequested(state, event.serverID, event.roomID, event.videoKind)
	case .VideoBitrateReceived:
		State_videoBitrate(state, event.serverID, event.videoBitrate)
	case .VideoDropsReceived:
		State_videoDrops(state, event.serverID, event.videoDrops)
	case .VideoSettingsChanged:
		State_videoSettingsChanged(state, event.serverID, event.videoSettings)
	case .VideoLoadReceived:
		State_videoLoadReceived(state, event.serverID, event.videoLoad)
	case .UserUpdated:
		// The entry carries the account's identity key and what the server holds of its bundle.
		summary := event.user
		// #102: an account the directory does not have yet is one the server just created,
		// announced before it published its key (ServerUserKeyChanged follows). Its missing
		// bundle is not "not set up yet": a send fetches the key first, as for presence.
		isNew := !State_directoryHasUser(state, event.serverID, summary.id)
		known, _ := State_directoryUser(state, event.serverID, summary.id)
		wasBanned := known.isBanned
		State_userUpdated(state, event.serverID, &event.user)
		// Protocol 47: the bans' reasons (moderation.odin), and what this account may do to
		// whom, now that someone's roles, its own perhaps, are others.
		if summary.isBanned != wasBanned {
			State_moderationBanChanged(state, event.serverID)
		}
		State_closeUnavailableAdminForms(state, event.serverID)
		State_messageReportsSync(state, event.serverID)
		if !isNew || summary.encryptionKey != .None {
			State_e2eeCheckDirectoryEntry(state, event.serverID, summary)
			State_directFetchOpenPeerKey(state, event.serverID)
		}
	case .AccountUpdated:
		State_accountUpdated(state, event)
	case .AdminActionResult:
		State_adminActionResult(
			state,
			event.serverID,
			event.adminAction,
			event.peerUserID,
			event.message,
			event.roleID,
			event.inviteID,
			event.requestID,
			event.blobID,
			event.failedRoomIDs[:],
			event.roomID,
		)
		if event.adminAction == .RemoveAttachment {
			// An admin who cannot read the message gets no ServerAttachmentRemoved.
			State_messageReportsFileRemoved(
				state,
				event.serverID,
				event.blobID,
				.Admin,
				byThisAccount = true,
			)
		}
		State_registrationAdminResult(
			state,
			event.serverID,
			event.adminAction,
			event.inviteID,
			event.requestID,
		)
		if event.adminAction == .RemoveAttachment {
			State_attachmentRemovalApplied(state, event.serverID)
		}
		State_moderationActionApplied(state, event.serverID)
		if event.adminAction == .TruncateRoomLog {
			State_roomLogTruncateApplied(state, event.serverID)
		}
	case .RegistrationRequired:
		State_registrationRequired(state, event)
	case .RegistrationResult:
		State_registrationResult(state, event)
	case .RegistrationModeChanged:
		State_registrationModeChanged(state, event.serverID, event.registrationMode)
	case .InviteCreated:
		State_inviteCreated(state, event)
	case .InviteList:
		State_receiveInviteList(state, event.serverID, &event.invites)
	case .RegistrationRequests:
		State_receiveRegistrationRequests(
			state,
			event.serverID,
			&event.registrationRequests,
			event.pendingCount,
		)
	case .RegistrationRequestUpdated:
		State_registrationRequestUpdated(
			state,
			event.serverID,
			&event.registrationRequest,
			event.pendingCount,
		)
	case .MessageEdited:
		State_messageEdited(state, event)
	case .MessageDeleted:
		State_messageReportsMessageDeleted(
			state,
			event.serverID,
			event.editKind,
			event.messageID,
		)
		State_messageDeleted(state, event)
	case .MessagesSynced, .ChangedDirectsReceived:
		State_messageSyncAnswered(state, event)
	case .MessageEditsReceived:
		State_messageEditsReceived(state, event)
	case .AttachmentRemoved:
		_, _ = State_attachmentRemoved(state, event.serverID, event.attachmentRemoved)
		State_messageReportsFileRemoved(
			state,
			event.serverID,
			event.attachmentRemoved.blobId,
			event.attachmentRemoved.kind,
		)
	case .AttachmentUsageReceived:
		State_attachmentUsageReceived(state, event.serverID, &event.attachmentUsage)
	case .AttachmentRemovalsReceived:
		State_attachmentRemovalsReceived(state, event.serverID, &event.attachmentRemovals)
	case .ModerationLogReceived:
		State_moderationLogReceived(state, event.serverID, &event.moderationLog)
	case .AdminBansReceived:
		State_adminBansReceived(state, event.serverID, &event.adminBans)
	case .NewAccountsReceived:
		State_newAccountsReceived(state, event.serverID, &event.newAccounts)
	case .ReplacedAccount:
		State_replacedAccount(state, event.serverID, &event.replacedAccount)
	case .RoomLogStatusReceived:
		State_roomLogStatusReceived(state, event.serverID, &event.roomLogStatus)
	case .MessageReportResult:
		State_messageReportResult(state, event.serverID, event.messageReportResult)
	case .MessageReportsReceived:
		State_messageReportsReceived(state, event.serverID, &event.messageReports)
	case .MessageReportChanged:
		State_messageReportChanged(state, event.serverID, &event.messageReportChanged)
	case .RoleListReceived:
		State_receiveRoleList(state, event.serverID, &event.roles)
	case .RoleUpdated:
		State_roleUpdated(state, event.serverID, &event.role)
	case .RoleDeleted:
		State_roleDeleted(state, event.serverID, event.roleID)
	case .SessionEnded:
		// The transport already ended the session as a failure that is not retried.
		State_connectionFailed(state, event)
	case .RoomMembersReceived:
		State_receiveRoomMembers(state, event.serverID, event.roomID, &event.userIDs)
	case .AdminRoomsReceived:
		State_receiveAdminRooms(state, event.serverID, &event.adminRooms)
		State_roomLogsRoomsListed(state, event.serverID)
	case .AdminRoomChanged:
		State_adminRoomChanged(state, event.serverID, event.roomID, event.adminRoomChange)
	case .RoomPermissionsReceived:
		State_roomPermissionsReceived(state, event.serverID, &event.roomPermissions)
	case .RoomLogReceived:
		State_receiveRoomLog(state, event)
	case .RoomMemberResult:
		State_roomMemberResult(
			state,
			event.serverID,
			event.roomID,
			event.peerUserID,
			event.joined,
			event.changed,
		)
	case .UserKeysReceived:
		State_e2eeReceiveUserKeys(
			state,
			event.serverID,
			event.userKeys[:],
			event.missingUserIDs[:],
			event.outdatedUserIDs[:],
			event.userDeviceLists[:],
		)
		State_directKeysChanged(state, event.serverID)
	case .UserKeyDigestsReceived:
		State_e2eeReceiveKeyDigests(
			state,
			event.serverID,
			event.userKeyDigests[:],
			event.missingUserIDs[:],
			event.outdatedUserIDs[:],
		)
		State_directKeysChanged(state, event.serverID)
	case .UserKeyChanged:
		State_e2eeUserKeyChanged(state, event.serverID, event.userKey)
		State_directFetchOpenPeerKey(state, event.serverID)
		State_directKeysChanged(state, event.serverID)
	case .DeviceListsReceived:
		State_e2eeReceiveDeviceLists(
			state,
			event.serverID,
			event.peerUserID,
			event.deviceListsResult,
			event.deviceLists[:],
		)
		State_directKeysChanged(state, event.serverID)
	case .UserDevicesChanged:
		State_e2eeUserDevicesChanged(state, event.serverID, event.peerUserID)
		State_directFetchOpenPeerKey(state, event.serverID)
		State_directKeysChanged(state, event.serverID)
	case .AccountDevicesReceived:
		State_receiveAccountDevices(state, event.serverID, event.accountDevices[:])
	case .OwnMessagesReceived:
		State_receiveOwnMessages(state, event.serverID, event.ownMessages)
	case .OwnMessageAnswered:
		State_ownMessageAnswered(state, event.serverID, event.ownMessageAnswer)
	case .AddedByLostAnswered:
		State_receiveAddedByLost(
			state,
			event.serverID,
			event.roomID,
			event.peerUserID,
			event.addedByLostResult,
		)
	case .None:
	}
}

// Applies queued network events from every server. The network worker does all the ENet
// servicing, so this only consumes already-decoded events and never blocks on I/O. Returns
// true when at least one event was applied.
State_drainNetworkEvents :: proc(state: ^State) -> bool {
	applied := false
	for _ in 0 ..< CHAT_RUNTIME_MAX_EVENTS_PER_FRAME {
		runtimeEvent, hasEvent := ClientNetworkWorker_popEvent(state.networkWorker)
		if !hasEvent {
			break
		}
		if State_keepHeldUserKeys(state, runtimeEvent) {
			continue
		}
		State_applyRuntimeEvent(state, &runtimeEvent)
		ClientTransportRuntimeEvent_deinit(&runtimeEvent)
		applied = true
	}
	for {
		page, hasPage := State_messageSyncTakePage(state)
		if !hasPage {
			break
		}
		State_applyRuntimeEvent(state, &page)
		ClientTransportRuntimeEvent_deinit(&page)
		applied = true
	}
	return applied
}

// Takes event over when hold-keys keeps it back (State.holdUserKeys).
State_keepHeldUserKeys :: proc(state: ^State, event: ClientTransportRuntimeEvent) -> bool {
	if !state.holdUserKeys || event.kind != .UserKeysReceived {
		return false
	}
	append(&state.heldUserKeys, event)
	return true
}

// hold-keys on or off (ui_script.odin). Off applies what was kept back, in order.
State_holdUserKeys :: proc(state: ^State, hold: bool) {
	state.holdUserKeys = hold
	if hold {
		return
	}
	for &event in state.heldUserKeys {
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	clear(&state.heldUserKeys)
}
