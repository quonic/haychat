package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:hash"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

// Message sync as the client does it (message_sync.odin has the rules): which conversations have
// something new, fetching it one page at a time, opening every item, moving the cursors and telling
// the server how far this device is.
//
// - Rooms say it in the room list (RoomSummary.lastChangeId), direct conversations when they are
//   asked for (ClientFetchChangedDirects), and both in every live message, edit and delete.
// - One question at a time is on its way per server: the direct conversations that changed first,
//   then the conversation that is open, then the others. A question without an answer, or that the
//   server could not answer, goes out again after a pause that grows.
// - An item is opened with the procedures that open a history page, which put it into the message
//   cache. The cursor is queued behind it, so the worker writes them in this order, and does not
//   write a cursor when something before it was lost (MessageCacheCursorChange). Then the client
//   starts again from the cursor in the file.
// - Only what the worker reported as flushed counts for the marks and for the direct cursor.
// - Everything below runs on the UI thread. State_messageSyncTick does what is due.
//
// Without a message cache, without a key store that can be written, or with a server that does not
// name its history, nothing is synced.

MESSAGE_SYNC_ANSWER_TIMEOUT_MS :: 60_000
// Conversations whose files are read ahead of the questions about them.
MESSAGE_SYNC_AHEAD_MAX :: 4
// Files of conversations that are done and stay open. Each is one open file for the process.
MESSAGE_SYNC_FILES_KEPT :: 64
// How often the changed direct conversations are asked for again in one session. Live messages say
// themselves what changed; this only moves the direct cursor.
MESSAGE_SYNC_DIRECTS_INTERVAL_MS :: 60 * 60 * 1000
// Once per session, and once a day in a long one, the first item left behind is asked for.
MESSAGE_SYNC_PROBE_INTERVAL_MS :: 24 * 60 * 60 * 1000
MESSAGE_SYNC_SAVE_INTERVAL_MS :: 10_000
// How often the signed-in time is saved while something waits.
MESSAGE_SYNC_COUNT_SAVE_INTERVAL_MS :: 10 * 60 * 1000
MESSAGE_SYNC_GIVE_UP_INTERVAL_MS :: 60_000
// One mark per conversation at most this often. The server takes SYNC_MARKS_REQUESTS_BURST messages
// at once and drops what is more without a word, so the client stays well below that.
MESSAGE_SYNC_MARK_INTERVAL_MS :: 10_000
MESSAGE_SYNC_MARKS_BURST :: 3
MESSAGE_SYNC_MARKS_RETURN_MS :: 5_000
// The most that one round of the frame loop adds to the signed-in time: the clock may go on while
// the computer sleeps.
MESSAGE_SYNC_COUNT_GAP_MAX_MS :: 30_000
// How many waiting items one round looks at again: each costs a signature.
MESSAGE_SYNC_RECHECKS_PER_TICK :: 20

MessageSyncKey :: struct {
	kind: MessageCacheConversationKind,
	id:   int, // The room, or the peer's user ID
}

MessageSyncPhase :: enum u8 {
	Closed, // Its file is not read; flushed is what the key store says
	Loading,
	Ready,
	// Not synced in this session: its file cannot be used, or the user deleted it
	Stopped,
}

// envelopeID is that of a copy that no message has checked yet (KeyStoreRoomChain.unchecked), or 0.
// One that turned out wrong (#78, D42) is replaced by another, of the same position.
MessageSyncTriedChain :: struct {
	startIndex: u32,
	envelopeID: int,
}

MessageSyncConversation :: struct {
	using key:      MessageSyncKey,
	using progress: MessageSyncProgress,
	phase:          MessageSyncPhase,
	// The newest item the server has, as far as it was said.
	latest:         int,
	// The cursor and the mark that are on the disk, and the last cursor that was queued.
	flushed:        int,
	flushedMark:    int,
	queued:         int,
	// The worker neither reported nor refused it yet. Its number alone does not say so: after what
	// was left behind was read again it is the same as before.
	isQueued:       bool,
	// MessageCacheConversation.losses when progress was started.
	losses:         u64,
	// The file has to be read although there may be nothing new.
	mustLoad:       bool,
	// Something came that waiting items may open with, or that something left behind may.
	recheckDue:     bool,
	leftCheckDue:   bool,
	probeDueMS:     i64,
	pause:          E2EERetry,
	// What the server was told in this session, -1 for nothing yet, and when.
	toldMark:       int,
	toldMS:         i64,
	// Which chains what is left behind was tried with, and from which position on.
	triedChains:    map[RoomChainRef]MessageSyncTriedChain,
	triedCount:     int,
	// The same for who may sign, by sender (State_messageSyncSignersKnown).
	triedSigners:   map[int]u64,
	isListed:       bool, // State_messageSyncRoomsListed
	// Its history pages are asked for with the sealed bytes (message_sync_pages.odin).
	asksInFull:     bool,
}

@(private = "file")
MessageSyncConversation_free :: proc(conversation: ^MessageSyncConversation) {
	MessageSyncProgress_deinit(&conversation.progress)
	delete(conversation.triedChains)
	delete(conversation.triedSigners)
	free(conversation)
}

MessageSyncQuestionKind :: enum u8 {
	None,
	Directs,
	Messages,
	Probe, // Whether the first item left behind is still there
}

MessageSyncQuestion :: struct {
	kind:    MessageSyncQuestionKind,
	key:     MessageSyncKey,
	after:   int,
	sinceMS: i64,
	// Directs: the largest number this client knew then. The server's newest cannot be below it.
	highest: int,
}

// For the harness's sync-status.
MessageSyncStats :: struct {
	pages:      int,
	items:      int,
	// History pages without sealed bytes that had to be asked for again in full.
	fullPages:  int,
	refused:    int, // Cursors the worker refused
	restarts:   int, // Another history, or numbers that began again
	marksSent:  int, // Messages
}

ServerMessageSync :: struct {
	serverID:      int,
	isOn:          bool,
	historyID:     common.HistoryID,
	conversations: [dynamic]^MessageSyncConversation,
	byKey:         map[MessageSyncKey]^MessageSyncConversation,
	question:      MessageSyncQuestion,
	retry:         E2EERetry,
	roomsListed:   bool,
	// The direct conversations that changed (6.2): the answers so far, and how many of them were
	// found caught up.
	directsDue:    bool,
	directsLive:   bool, // Something came since they were asked for
	directsAsked:  i64,
	directsUpTo:   int,
	named:         [dynamic]common.ChangedDirect,
	namedDone:     int,
	directsMoved:  bool, // A cursor was flushed: look at them again
	// The signed-in time.
	lastTickMS:    i64,
	countedMS:     i64, // Below a second
	giveUpDueMS:   i64,
	saveDue:       bool,
	savedMS:       i64,
	countSavedMS:  i64,
	marksLeft:     int,
	marksMS:       i64,
	stats:         MessageSyncStats,
	heldPages:     [dynamic]MessageSyncHeldPage, // message_sync_pages.odin
}

// ── Sending ──────────────────────────────────────────────────────

MessageSyncSend :: struct {
	messageType: common.MessageType,
	messages:    common.ClientSyncMessagesPayload,
	directs:     common.ClientFetchChangedDirectsPayload,
	marks:       common.ClientSyncMarksPayload, // Borrowed
}

MessageSyncSendBridge :: proc(transport: ^ClientServerTransport, send: MessageSyncSend) -> bool

// Tests swap this to play the server.
messageSyncSendBridge: MessageSyncSendBridge = ClientServerTransport_sendMessageSync

ClientServerTransport_sendMessageSync :: proc(
	transport: ^ClientServerTransport,
	send: MessageSyncSend,
) -> bool {
	payload: any
	#partial switch send.messageType {
	case .ClientSyncMessages:
		payload = send.messages
	case .ClientFetchChangedDirects:
		payload = send.directs
	case .ClientSyncMarks:
		payload = send.marks
	case:
		return false
	}
	return ClientServerTransport_sendEncryptedRuntimeMessage(transport, send.messageType, payload)
}

@(private = "file")
State_messageSyncSend :: proc(state: ^State, serverID: int, send: MessageSyncSend) -> bool {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return false
	}
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	return messageSyncSendBridge(&state.serverTransports[transportIndex], send)
}

ClientServerTransport_translateMessageSyncPacket :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	event := ClientTransportRuntimeEvent {
		serverID = transport.serverID,
	}
	#partial switch innerPacket.messageType {
	case .ServerSyncedMessages:
		event.kind = .MessagesSynced
		if cbor.unmarshal(
			   innerPacket.payload,
			   &event.syncedMessages,
			   temp_allocator = context.allocator,
		   ) !=
			   nil ||
		   len(event.syncedMessages.items) > common.SYNC_PAGE_MAX_ITEMS {
			common.ServerSyncedMessagesPayload_deinit(&event.syncedMessages)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid synced messages payload",
				),
				true
		}
	case .ServerChangedDirects:
		event.kind = .ChangedDirectsReceived
		if cbor.unmarshal(
			   innerPacket.payload,
			   &event.changedDirects,
			   temp_allocator = context.allocator,
		   ) !=
			   nil ||
		   len(event.changedDirects.entries) > common.CHANGED_DIRECTS_MAX {
			common.ServerChangedDirectsPayload_deinit(&event.changedDirects)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid changed conversations payload",
				),
				true
		}
	case:
		return {}, false
	}
	return event, true
}

// ── State ────────────────────────────────────────────────────────

// The sync of serverID; nil before its first session.
State_messageSync :: proc(state: ^State, serverID: int) -> ^ServerMessageSync {
	for serverSync in state.messageSyncs {
		if serverSync.serverID == serverID {
			return serverSync
		}
	}
	return nil
}

@(private = "file")
ServerMessageSync_clear :: proc(serverSync: ^ServerMessageSync) {
	for conversation in serverSync.conversations {
		MessageSyncConversation_free(conversation)
	}
	clear(&serverSync.conversations)
	clear(&serverSync.byKey)
	clear(&serverSync.named)
	serverSync.namedDone, serverSync.directsUpTo = 0, 0
	serverSync.question = {}
}

@(private = "file")
ServerMessageSync_free :: proc(serverSync: ^ServerMessageSync) {
	ServerMessageSync_clear(serverSync)
	ServerMessageSync_dropPages(serverSync)
	delete(serverSync.heldPages)
	delete(serverSync.conversations)
	delete(serverSync.byKey)
	delete(serverSync.named)
	free(serverSync)
}

State_messageSyncsDeinit :: proc(state: ^State) {
	for serverSync in state.messageSyncs {
		State_messageSyncSessionEnded(state, serverSync.serverID)
		ServerMessageSync_free(serverSync)
	}
	delete(state.messageSyncs)
	state.messageSyncs = nil
}

State_removeServerMessageSync :: proc(state: ^State, serverID: int) {
	for serverSync, index in state.messageSyncs {
		if serverSync.serverID == serverID {
			ServerMessageSync_free(serverSync)
			unordered_remove(&state.messageSyncs, index)
			return
		}
	}
}

@(private = "file")
ServerMessageSync_conversation :: proc(
	serverSync: ^ServerMessageSync,
	key: MessageSyncKey,
) -> ^MessageSyncConversation {
	if conversation, found := serverSync.byKey[key]; found {
		return conversation
	}
	conversation := new(MessageSyncConversation)
	conversation.key = key
	conversation.toldMark = -1
	append(&serverSync.conversations, conversation)
	serverSync.byKey[key] = conversation
	return conversation
}

@(private = "file")
ServerMessageSync_remove :: proc(serverSync: ^ServerMessageSync, key: MessageSyncKey) {
	for conversation, index in serverSync.conversations {
		if conversation.key == key {
			delete_key(&serverSync.byKey, key)
			unordered_remove(&serverSync.conversations, index)
			MessageSyncConversation_free(conversation)
			return
		}
	}
}

// Whether everything the server said it has in this session is on the disk, or was given up on.
ServerMessageSync_isComplete :: proc(serverSync: ^ServerMessageSync) -> bool {
	if !serverSync.isOn ||
	   !serverSync.roomsListed ||
	   serverSync.directsDue ||
	   serverSync.question.kind != .None {
		return false
	}
	for conversation in serverSync.conversations {
		if conversation.flushed < conversation.latest || conversation.passTo != 0 {
			return false
		}
	}
	return true
}

@(private = "file")
State_messageSyncStore :: proc(state: ^State, serverID: int) -> ^KeyStore {
	e2ee, ok := State_e2eeEnsureStore(state, serverID, quiet = true)
	if !ok || !e2ee.store.writable {
		return nil
	}
	return &e2ee.store
}

// Signed in, with the key store loaded. historyID is the server's.
State_messageSyncConnected :: proc(state: ^State, serverID: int, historyID: common.HistoryID) {
	serverSync := State_messageSync(state, serverID)
	if serverSync != nil {
		serverSync.isOn = false
	}
	if len(state.messageCacheDir) == 0 || historyID == {} {
		return
	}
	store := State_messageSyncStore(state, serverID)
	if store == nil || State_selfUserID(state, serverID) <= 0 {
		return
	}
	isFirst := serverSync == nil
	if isFirst {
		serverSync = new(ServerMessageSync)
		serverSync.serverID = serverID
		append(&state.messageSyncs, serverSync)
	}
	nowMS := State_e2eeNowMS(state)
	serverSync.isOn = true
	serverSync.question = {}
	serverSync.retry = {}
	serverSync.roomsListed = false
	serverSync.lastTickMS = nowMS
	serverSync.marksLeft = MESSAGE_SYNC_MARKS_BURST
	serverSync.marksMS = nowMS
	State_messageSyncAskDirects(serverSync)
	if store.sync.historyID != historyID {
		State_messageSyncRestart(state, serverSync, store, historyID, false)
		return
	}
	if isFirst || serverSync.historyID != historyID {
		serverSync.historyID = historyID
		ServerMessageSync_clear(serverSync)
		State_messageSyncFromStore(state, serverSync, store)
	}
	for conversation in serverSync.conversations {
		conversation.toldMark = -1
		conversation.asksInFull = false
		conversation.probeDueMS = 0
		conversation.pause = {}
		if conversation.phase == .Stopped {
			conversation.phase = .Closed
			conversation.mustLoad = true
		}
		if conversation.phase == .Closed && conversation.flushed > 0 {
			State_messageSyncCheckFile(state, serverSync, conversation)
		}
	}
}

// Which direct conversations changed is asked for from the beginning of the list.
@(private = "file")
State_messageSyncAskDirects :: proc(serverSync: ^ServerMessageSync) {
	if serverSync.question.kind == .Directs {
		serverSync.question = {}
	}
	serverSync.directsDue = true
	serverSync.directsLive = false
	serverSync.directsUpTo = 0
	clear(&serverSync.named)
	serverSync.namedDone = 0
}

@(private = "file")
State_messageSyncFromStore :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
) {
	for file in store.cacheFiles {
		conversation := ServerMessageSync_conversation(serverSync, {file.kind, file.id})
		conversation.flushed, conversation.flushedMark = file.cursor, file.mark
	}
}

// A file that is not there any more is not found out when nothing in its conversation is new.
@(private = "file")
State_messageSyncCheckFile :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	conversation: ^MessageSyncConversation,
) {
	server, ok := State_serverConfig(state, serverSync.serverID)
	worker := State_messageCacheWorker(state)
	if !ok || worker == nil {
		return
	}
	path := MessageCacheWorker_path(
		worker,
		server.pinned_server_fingerprint,
		conversation.kind,
		conversation.id,
	)
	defer delete(path)
	conversation.mustLoad ||= !os.exists(path)
}

// The numbers this client knows mean nothing any more: another history, or with again the same one
// whose numbers began again (a database that was restored without a new name). Every conversation
// is read from the beginning; what the cache has is recognized and not opened again.
@(private = "file")
State_messageSyncRestart :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	historyID: common.HistoryID,
	again: bool,
) {
	if again {
		fmt.println("[Warning] The server's message changes began again; reading them all")
	}
	serverSync.historyID = historyID
	serverSync.stats.restarts += 1
	store.sync.historyID = historyID
	store.sync.directCursor = 0
	clear(&store.sync.seen)
	for &file in store.cacheFiles {
		file.cursor, file.mark = 0, 0
		file.syncAgain = again
	}
	ServerMessageSync_clear(serverSync)
	State_messageSyncFromStore(state, serverSync, store)
	State_messageSyncAskDirects(serverSync)
	if serverSync.roomsListed {
		State_messageSyncRoomsListed(state, serverSync.serverID)
	}
	State_messageSyncSave(state, serverSync)
}

@(private = "file")
State_messageSyncSave :: proc(state: ^State, serverSync: ^ServerMessageSync) {
	serverSync.saveDue = false
	serverSync.savedMS = State_e2eeNowMS(state)
	if index := State_e2eeServerIndex(state^, serverSync.serverID); index >= 0 {
		State_e2eeSaveStore(state, &state.e2ee[index])
	}
}

State_messageSyncSessionEnded :: proc(state: ^State, serverID: int) {
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil || !serverSync.isOn {
		return
	}
	serverSync.isOn = false
	serverSync.question = {}
	ServerMessageSync_dropPages(serverSync)
	index := State_e2eeServerIndex(state^, serverID)
	if index >= 0 && (serverSync.saveDue || len(state.e2ee[index].store.sync.seen) > 0) {
		State_messageSyncSave(state, serverSync)
	}
}

// The room list of serverID arrived (State_receiveRoomList).
State_messageSyncRoomsListed :: proc(state: ^State, serverID: int) {
	serverSync := State_messageSync(state, serverID)
	index := State_serverRoomCacheIndex(state^, serverID)
	if serverSync == nil || !serverSync.isOn || index < 0 {
		return
	}
	store := State_messageSyncStore(state, serverID)
	if store == nil {
		return
	}
	serverSync.roomsListed = true
	for conversation in serverSync.conversations {
		conversation.isListed = conversation.kind == .Direct
	}
	for room in state.server_room_caches[index].rooms {
		if room.encrypted {
			conversation := ServerMessageSync_conversation(serverSync, {.Room, room.id})
			conversation.isListed = true
			conversation.latest = max(conversation.latest, room.lastChangeId)
		}
	}
	for at := len(serverSync.conversations) - 1; at >= 0; at -= 1 {
		conversation := serverSync.conversations[at]
		if !conversation.isListed {
			State_messageSyncRoomGone(state, serverID, conversation.id)
		}
	}
}

// This account is not in the room any more, or the room is deleted. At once, and not only with the
// next room list: the message cache takes nothing of a room that is not in it, so a message whose
// key comes now would open and count as finished without being kept.
State_messageSyncRoomGone :: proc(state: ^State, serverID, roomID: int) {
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil {
		return
	}
	if store := State_messageSyncStore(state, serverID);
	   store != nil && messageSyncForgetSeen(&store.sync.seen, .Room, roomID) {
		serverSync.saveDue = true
	}
	ServerMessageSync_remove(serverSync, {.Room, roomID})
}

// ── Opening ──────────────────────────────────────────────────────

@(private = "file")
MessageSyncKeys :: struct {
	room:   RoomChainKeys,
	direct: DirectOpenKeys,
}

@(private = "file")
State_messageSyncKeys :: proc(state: ^State, serverID: int) -> (keys: MessageSyncKeys) {
	keys.room = State_roomChainKeys(state, serverID)
	keys.direct = State_directOpenKeys(state, serverID)
	return
}

@(private = "file")
MessageSyncKeys_wipe :: proc(keys: ^MessageSyncKeys) {
	RoomChainKeys_wipe(&keys.room)
	DirectOpenKeys_wipe(&keys.direct)
}

// Opens or settles one item, which goes into the cache, and says what becomes of it. What the cache
// has is recognized there and not written again. item is borrowed. isLive: it came as it was made,
// and not with a page.
@(private = "file")
State_messageSyncOpen :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
	keys: MessageSyncKeys,
	item: common.SyncedItem,
	isLive: bool,
) -> (
	open: MessageSyncOpenItem,
	isFinished: bool,
) {
	open = {
		changeID     = item.changeId,
		messageID    = item.messageId,
		senderUserID = item.senderId,
		isLive       = isLive,
	}
	roomID := conversation.kind == .Room ? conversation.id : 0
	cached := State_messageCacheConversation(state, serverID, conversation.kind, conversation.id)
	if cached == nil {
		open.wait = .Cache
		return open, false
	}
	if roomID > 0 && item.kind != .Tombstone {
		sealed := item.kind == .Edit ? item.edit.sealed : item.sealed
		if decoded, err := common.decodeSealedRoomMessage(sealed); err == .None {
			open.header = decoded.header
		}
	}
	finding: MessageSyncFinding
	switch {
	case item.kind == .Tombstone:
		finding = State_messageSyncDelete(state, serverID, conversation, cached, keys, item, isLive)
	case item.kind == .Edit:
		finding = State_messageSyncOpenEdit(
			state,
			serverID,
			conversation,
			keys,
			item,
			open.header,
			isLive,
		)
	case roomID > 0:
		entry := RoomMessageEntry {
			message = {
				id = item.messageId,
				senderId = item.senderId,
				timestamp = strings.clone(item.timestamp),
				clientMessageId = item.clientMessageId,
				sealed = slice.clone(item.sealed),
				signer = item.signer,
			},
			isLive = isLive,
		}
		defer RoomMessageEntry_deinit(&entry)
		State_roomOpenEntry(state, serverID, roomID, keys.room, &entry)
		finding = messageSyncFindingOfRoom(entry.security)
	case:
		entry := State_openDirectEntry(
			state,
			serverID,
			keys.direct,
			{
				id = item.messageId,
				senderId = item.senderId,
				recipientId = messageSyncRecipient(conversation, keys, item),
				timestamp = item.timestamp,
				clientMessageId = item.clientMessageId,
				envelope = item.sealed,
				signer = item.signer,
				ownWrap = item.ownWrap,
			},
			isLive,
		)
		defer DirectMessageEntry_deinit(&entry)
		finding = messageSyncFindingOfDirect(entry.security)
		if entry.security.protection == .Encrypted {
			State_directMarkEncrypted(state, serverID, conversation.id)
		}
	}
	if finding == .KeyMissing &&
	   State_roomKeyNeverComes(state, serverID, roomID, item.senderId, open.header.epoch) {
		finding = .NeverOpens
	}
	keyOwnerID := roomID > 0 ? item.senderId : conversation.id
	pinConfirmed := State_e2eeServerKeyStatus(state, serverID, keyOwnerID) == .Matches
	verdict := messageSyncJudge(finding, pinConfirmed)
	open.wait = verdict.wait
	open.leftBehind = verdict.result == .LeftBehind
	open.tried = State_messageSyncReadiness(state, serverID, conversation.key, open)
	return open, verdict.result == .Finished
}

// Whom a direct message was sent to.
@(private = "file")
messageSyncRecipient :: proc(
	conversation: ^MessageSyncConversation,
	keys: MessageSyncKeys,
	item: common.SyncedItem,
) -> int {
	return item.senderId == conversation.id ? keys.direct.ownUserID : conversation.id
}

// What an edit or a delete of the item's message is checked against.
@(private = "file")
State_messageSyncChangeCheck :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
	keys: MessageSyncKeys,
	item: common.SyncedItem,
) -> MessageChangeCheck {
	check := MessageChangeCheck {
		kind                    = conversation.kind == .Room ? .Room : .Direct,
		serverIdentityPublicKey = keys.direct.serverIdentityPublicKey,
		conversationID          = conversation.id,
		senderUserID            = item.senderId,
		original                = item.clientMessageId,
		identityMayArrive       = true,
		sealed                  = true,
		isKept                  = true,
		messageID               = item.messageId,
		// Whether the message has files is not known here. An empty text is refused when the edit
		// is shown (messageEditCheckOpened).
		hasAttachments          = true,
		recipientMayArrive      = true,
	}
	if conversation.kind == .Room {
		check.sender = State_senderDevices(state, serverID, conversation.id, item.senderId)
		return check
	}
	check.sender = State_accountDevices(state, serverID, item.senderId)
	check.conversationID = messageSyncRecipient(conversation, keys, item)
	check.recipientIdentity = State_directIdentityFor(
		state,
		serverID,
		keys.direct,
		check.conversationID,
	)
	return check
}

// Takes a deleted message out of the cache. While it is not known whether the device that signed
// the delete is one of its author's, that is the server's word, which hides the message; when it
// turns out to be the author's, the message is erased.
@(private = "file")
State_messageSyncDelete :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
	cached: ^MessageCacheConversation,
	keys: MessageSyncKeys,
	item: common.SyncedItem,
	isLive: bool,
) -> MessageSyncFinding {
	check := State_messageSyncChangeCheck(state, serverID, conversation, keys, item)
	_, signedBy, waits, _ := State_messageDeleteVerdict(
		state,
		serverID,
		check,
		item.deletion,
		isLive,
	)
	MessageCacheWorker_remove(
		state.messageCache.worker,
		cached,
		{
			senderUserID = item.senderId,
			messageID = item.messageId,
			clientMessageID = item.clientMessageId,
			signature = item.deletion.signature,
			signedBy = signedBy,
		},
	)
	return waits ? .DeviceUnknown : .Opened
}

@(private = "file")
State_messageSyncOpenEdit :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
	keys: MessageSyncKeys,
	item: common.SyncedItem,
	header: common.RoomMessageHeader,
	isLive: bool,
) -> MessageSyncFinding {
	check := State_messageSyncChangeCheck(state, serverID, conversation, keys, item)
	check.liveEditID = isLive ? item.edit.id : 0
	pending := MessageSyncFinding.SenderMissing
	if conversation.kind == .Room {
		log := State_findRoomLog(state, serverID, conversation.id)
		if log == nil || log.status != .Verified || header.epoch > log.state.version {
			pending = .LogBehind
		} else if check.sender != nil {
			pending = .KeyMissing
		}
	}
	verdict := State_messageEditVerdict(state, serverID, check, item.edit)
	defer MessageEditVerdict_wipe(&verdict)
	return messageSyncFindingOfEdit(verdict, pending)
}

// What this client knows of who may sign for an item's sender, as a number that is another one when
// that changed: the account key and the device lists. A direct message's peer counts always, since
// their key is part of both sides' signatures.
@(private = "file")
State_messageSyncSignersKnown :: proc(
	state: ^State,
	serverID: int,
	key: MessageSyncKey,
	senderUserID: int,
) -> u64 {
	add :: proc(sum: u64, account: Maybe(common.KnownDeviceLists)) -> u64 {
		known, ok := account.?
		if !ok {
			return hash.fnv64a({0}, sum)
		}
		// Added up, because a list may move from one array to the other, which is no news.
		names: u64
		for list in known.lists {
			name := common.deviceListName(list.hash)
			names += hash.fnv64a(name[:])
		}
		for &name in known.older {
			names += hash.fnv64a(name[:])
		}
		return hash.fnv64a(known.accountKey[:], sum ~ names)
	}

	roomID := key.kind == .Room ? key.id : 0
	START :: 0xcbf29ce484222325
	sum := add(START, State_senderDevices(state, serverID, roomID, senderUserID))
	if key.kind == .Direct && senderUserID != key.id {
		sum = add(sum, State_accountDevices(state, serverID, key.id))
	}
	return sum
}

// What a waiting item for whose chain no key can come depends on.
@(private = "file")
NEVER_COMES :: max(u64) - 1

// What decides whether a waiting item opens, as a number that is another one when it changed.
@(private = "file")
State_messageSyncReadiness :: proc(
	state: ^State,
	serverID: int,
	key: MessageSyncKey,
	open: MessageSyncOpenItem,
) -> u64 {
	switch open.wait {
	case .Log, .LogFailed:
		if log := State_findRoomLog(state, serverID, key.id); log != nil {
			return u64(log.status) << 48 | u64(log.state.version)
		}
	case .Key:
		if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
			chain, found := KeyStore_roomChain(
				&state.e2ee[index].store,
				key.id,
				open.header.epoch,
				open.senderUserID,
				open.header.chainID,
			)
			if found {
				return 1 + u64(chain.startIndex)
			}
			neverComes := State_roomKeyNeverComes(
				state,
				serverID,
				key.id,
				open.senderUserID,
				open.header.epoch,
			)
			return neverComes ? NEVER_COMES : 0
		}
	case .Sender, .Device:
		userID := key.kind == .Direct ? key.id : open.senderUserID
		// What the server said of them in this session, of whom it could say nothing, and whether a
		// delete waits for it.
		said := [3]u8{u8(State_e2eeServerKeyStatus(state, serverID, userID)), 0, 0}
		early := EarlyDeleteRef{key.kind, key.id, open.messageID}
		said[2] = u8(State_deleteWaits(state, serverID, open.senderUserID, early))
		if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
			user, found := ServerE2EEState_findUser(&state.e2ee[index], open.senderUserID)
			said[1] = found ? u8(len(user.unknownSigners)) : 0
		}
		known := State_messageSyncSignersKnown(state, serverID, key, open.senderUserID)
		return hash.fnv64a(said[:], known)
	case .Cache:
		cached := State_messageCacheConversation(state, serverID, key.kind, key.id, false)
		if cached != nil {
			sync.guard(&cached.mutex)
			return 1 + u64(cached.state)
		}
	case .None:
	}
	return 0
}

// ── Reading ──────────────────────────────────────────────────────

// Takes what is new in items (borrowed; what waits is moved out of them) and moves on to upTo. What
// waits is asked for.
@(private = "file")
State_messageSyncRead :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	conversation: ^MessageSyncConversation,
	after, upTo: int,
	items: []common.SyncedItem,
	isLive := false,
) {
	serverID := serverSync.serverID
	keys := State_messageSyncKeys(state, serverID)
	defer MessageSyncKeys_wipe(&keys)
	unfinished := make([dynamic]MessageSyncOpenItem, context.temp_allocator)
	held := MessageSyncProgress_heldCount(conversation.progress)
	for &item in items {
		serverSync.stats.items += 1
		if item.kind == .Tombstone {
			MessageSyncProgress_forgetMessage(&conversation.progress, item.messageId)
		}
		open, isFinished := State_messageSyncOpen(
			state,
			serverID,
			conversation,
			keys,
			item,
			isLive,
		)
		if isFinished {
			continue
		}
		if !open.leftBehind && held + len(unfinished) < MESSAGE_SYNC_HELD_ITEMS_MAX {
			open.item, open.isHeld = item, true
			item = {}
		}
		append(&unfinished, open)
	}
	MessageSyncProgress_read(&conversation.progress, after, upTo, unfinished[:])
	State_messageSyncAskForKeys(state, serverID, conversation)
	State_messageSyncFlush(state, serverSync, conversation)
}

// Has what the conversation's items wait for fetched.
@(private = "file")
State_messageSyncAskForKeys :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
) {
	senders := make([dynamic]int, context.temp_allocator)
	waitsForRoom := false
	for open in conversation.open {
		if open.leftBehind {
			continue
		}
		#partial switch open.wait {
		case .Sender:
			userID := conversation.kind == .Direct ? conversation.id : open.senderUserID
			if State_e2eeServerKeyStatus(state, serverID, userID) == .Unknown &&
			   !slice.contains(senders[:], userID) {
				append(&senders, userID)
			}
		case .Log, .Key:
			waitsForRoom = true
		}
	}
	if len(senders) > 0 {
		State_e2eeRequestUserKeys(state, serverID, senders[:])
	}
	if waitsForRoom {
		State_roomChainsEditsFollowUp(state, serverID, conversation.id)
	}
}

// What the room's waiting items need, for the requests that its messages on screen make too
// (room_chains.odin).
State_messageSyncRoomWaits :: proc(
	state: ^State,
	serverID, roomID: int,
	waitsForLog: ^bool,
	chains: ^[dynamic]RoomChainRef,
) {
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil || !serverSync.isOn {
		return
	}
	conversation, found := serverSync.byKey[{.Room, roomID}]
	if !found {
		return
	}
	for open in conversation.open {
		if open.leftBehind {
			continue
		}
		#partial switch open.wait {
		case .Log:
			waitsForLog^ = true
		case .Key:
			ref := RoomChainRef{open.header.epoch, open.senderUserID, open.header.chainID}
			if !slice.contains(chains[:], ref) {
				append(chains, ref)
			}
		}
	}
}

// Whether the client gave up on messages of chain. That is for what the transcript says; one that
// came since waits for the same key.
State_messageSyncLeftBehind :: proc(
	state: ^State,
	serverID, roomID: int,
	chain: RoomChainRef,
) -> bool {
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil {
		return false
	}
	conversation := serverSync.byKey[{.Room, roomID}]
	if conversation == nil {
		return false
	}
	for entry in conversation.leftBehind {
		if entry.senderUserID == chain.senderUserID &&
		   entry.epoch == chain.epoch &&
		   entry.chainID == chain.chainID {
			return true
		}
	}
	return false
}

// Whether the sync cannot go on in the room without a member log that is verified as far as the
// server has it: something is new there, or an item is by a later epoch. After a device list was
// missing, the log is fetched again only if somebody waits for it (State_roomLogsTick), and nobody
// may have opened this room.
State_messageSyncWaitsForLog :: proc(state: ^State, serverID, roomID: int) -> bool {
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil || !serverSync.isOn {
		return false
	}
	conversation := serverSync.byKey[{.Room, roomID}]
	if conversation == nil || conversation.phase == .Stopped {
		return false
	}
	if State_roomLogVerified(state, serverID, roomID) == nil {
		return conversation.latest > conversation.flushed || conversation.mustLoad
	}
	for open in conversation.open {
		if open.wait == .Log && !open.leftBehind {
			return true
		}
	}
	return false
}

// Hands the cursor to the worker, behind everything that was put into the cache so far.
@(private = "file")
State_messageSyncFlush :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	conversation: ^MessageSyncConversation,
) {
	if !conversation.isDirty || conversation.passTo != 0 || conversation.phase != .Ready {
		return
	}
	cached := State_messageCacheConversation(
		state,
		serverSync.serverID,
		conversation.kind,
		conversation.id,
	)
	if cached == nil {
		return
	}
	conversation.isDirty = false
	conversation.queued = conversation.cursor
	conversation.isQueued = true
	MessageCacheWorker_moveCursor(
		state.messageCache.worker,
		cached,
		{
			cursor = {
				historyID = serverSync.historyID,
				changeID = conversation.cursor,
				leftBehind = conversation.leftBehind[:],
			},
			losses = conversation.losses,
		},
	)
}

// Starts where the conversation's file is, once it was read.
@(private = "file")
State_messageSyncAdopt :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	conversation: ^MessageSyncConversation,
) {
	cached := State_messageCacheConversation(
		state,
		serverSync.serverID,
		conversation.kind,
		conversation.id,
	)
	if cached == nil {
		conversation.phase = .Stopped
		return
	}
	file, isKnown := KeyStore_cacheFile(store, conversation.kind, conversation.id)
	isAgain := isKnown && file.syncAgain
	{
		sync.guard(&cached.mutex)
		switch cached.state {
		case .Loading:
			conversation.phase = .Loading
			return
		case .Unavailable:
			conversation.phase = .Stopped
			return
		case .Ready:
		}
		if cached.readOnly {
			conversation.phase = .Stopped
			return
		}
		cursor := cached.cursor
		if cursor.historyID != serverSync.historyID || isAgain {
			cursor = {}
		}
		MessageSyncProgress_start(&conversation.progress, cursor)
		conversation.losses = cached.losses
	}
	conversation.phase = .Ready
	conversation.mustLoad = false
	conversation.leftCheckDue = len(conversation.leftBehind) > 0
	// When the cursor is lower than the key store knew, the worker's report says so as well
	// (State_messageSyncFileReported).
	conversation.queued = conversation.cursor
}

// A direct conversation is complete only to cursor: the direct cursor must not be above it, and
// which conversations changed since is asked for again.
@(private = "file")
State_messageSyncLowerDirects :: proc(
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	key: MessageSyncKey,
	cursor: int,
) {
	if key.kind != .Direct {
		return
	}
	store.sync.directCursor = min(store.sync.directCursor, cursor)
	if serverSync != nil {
		State_messageSyncAskDirects(serverSync)
	}
}

// Notes what was known of the senders of what is left behind when it was: they are looked at again
// when that changes.
@(private = "file")
State_messageSyncNoteTried :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
) {
	for entry in conversation.leftBehind {
		if entry.senderUserID != 0 && entry.senderUserID not_in conversation.triedSigners {
			conversation.triedSigners[entry.senderUserID] = State_messageSyncSignersKnown(
				state,
				serverID,
				conversation.key,
				entry.senderUserID,
			)
		}
	}
}

// ── What may open now ────────────────────────────────────────────

// Keys, a log or a file of the conversation arrived.
State_messageSyncRecheck :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) {
	if serverSync := State_messageSync(state, serverID); serverSync != nil {
		if conversation, found := serverSync.byKey[{kind, id}]; found {
			conversation.recheckDue = true
			conversation.leftCheckDue = true
		}
	}
}

// The keys of some users on serverID changed or were confirmed.
State_messageSyncKeysChanged :: proc(state: ^State, serverID: int) {
	if serverSync := State_messageSync(state, serverID); serverSync != nil {
		for conversation in serverSync.conversations {
			conversation.recheckDue = true
			conversation.leftCheckDue = true
		}
	}
}

// A key backup's messages came into the file of key: what was left behind may be there now.
State_messageSyncImported :: proc(state: ^State, key: MessageCacheKey) {
	for serverSync in state.messageSyncs {
		index := State_e2eeServerIndex(state^, serverSync.serverID)
		if index < 0 || state.e2ee[index].store.serverPublicKey != key.serverKey {
			continue
		}
		conversation, found := serverSync.byKey[{key.kind, key.id}]
		if !found || conversation.phase != .Ready {
			continue
		}
		for &open in conversation.open {
			open.tried = max(u64)
		}
		conversation.recheckDue = true
		if first := MessageSyncProgress_firstLeftBehind(conversation.progress); first != 0 {
			MessageSyncProgress_passFrom(&conversation.progress, first)
		}
	}
}

// Looks at waiting items again whose key, log or sender is another than the last time. Returns true
// when some are left for the next round.
@(private = "file")
State_messageSyncRecheckOpen :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	conversation: ^MessageSyncConversation,
) -> (
	isBusy: bool,
) {
	serverID := serverSync.serverID
	keys: MessageSyncKeys
	hasKeys := false
	defer MessageSyncKeys_wipe(&keys)
	looked := 0
	changed := false
	for index := 0; index < len(conversation.open); index += 1 {
		open := &conversation.open[index]
		if open.leftBehind ||
		   State_messageSyncReadiness(state, serverID, conversation.key, open^) == open.tried {
			continue
		}
		if !open.isHeld {
			changeID := open.changeID // open is gone afterwards.
			MessageSyncProgress_readAgain(&conversation.progress, changeID)
			conversation.latest = max(conversation.latest, changeID)
			break
		}
		if looked == MESSAGE_SYNC_RECHECKS_PER_TICK {
			isBusy = true
			break
		}
		looked += 1
		if !hasKeys {
			keys, hasKeys = State_messageSyncKeys(state, serverID), true
		}
		result, isFinished := State_messageSyncOpen(
			state,
			serverID,
			conversation,
			keys,
			open.item,
			open.isLive,
		)
		changed = true
		if isFinished {
			MessageSyncOpenItem_deinit(open)
			ordered_remove(&conversation.open, index)
			index -= 1
			continue
		}
		open.wait, open.tried, open.leftBehind = result.wait, result.tried, result.leftBehind
	}
	conversation.recheckDue = isBusy
	if changed {
		MessageSyncProgress_settle(&conversation.progress)
		State_messageSyncAskForKeys(state, serverID, conversation)
	}
	return
}

// Reads again what was left behind when the key of one of its chains is here now, or an earlier
// position of it than the last time, or when more is known of who may sign for its sender.
@(private = "file")
State_messageSyncCheckLeftBehind :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	conversation: ^MessageSyncConversation,
) {
	conversation.leftCheckDue = false
	State_messageSyncNoteTried(state, serverSync.serverID, conversation)
	chainCount := 0
	if conversation.kind == .Room {
		for chain in store.roomChains {
			chainCount += chain.roomID == conversation.id ? 1 : 0
		}
	}
	from := 0
	for entry in conversation.leftBehind {
		isDue := false
		if entry.senderUserID == 0 {
			// It stands for chains that are not on the list.
			isDue = chainCount > conversation.triedCount
		} else {
			ref := RoomChainRef{entry.epoch, entry.senderUserID, entry.chainID}
			chain, found := KeyStore_roomChain(
				store,
				conversation.kind == .Room ? conversation.id : 0,
				entry.epoch,
				entry.senderUserID,
				entry.chainID,
			)
			if found {
				tried, wasTried := conversation.triedChains[ref]
				isAnother := chain.unchecked && chain.envelopeID != tried.envelopeID
				if !wasTried || isAnother || chain.startIndex < tried.startIndex {
					conversation.triedChains[ref] = {chain.startIndex, chain.envelopeID}
					isDue = true
				}
			}
			known := State_messageSyncSignersKnown(
				state,
				serverSync.serverID,
				conversation.key,
				entry.senderUserID,
			)
			isDue ||= known != conversation.triedSigners[entry.senderUserID]
		}
		if isDue {
			from = from == 0 ? entry.firstChangeID : min(from, entry.firstChangeID)
		}
	}
	conversation.triedCount = chainCount
	clear(&conversation.triedSigners)
	State_messageSyncNoteTried(state, serverSync.serverID, conversation)
	if from != 0 {
		MessageSyncProgress_passFrom(&conversation.progress, from)
	}
}

// ── Live messages ────────────────────────────────────────────────

// A live message, edit or delete, before anything else is done with it: when the client has
// everything before it, it moves on without asking. event is borrowed.
State_messageSyncLive :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	serverSync := State_messageSync(state, event.serverID)
	if serverSync == nil || !serverSync.isOn || event.change.id <= 0 {
		return
	}
	key: MessageSyncKey
	item := common.SyncedItem {
		changeId  = event.change.id,
		messageId = event.messageID,
		senderId  = event.senderID,
	}
	selfUserID := State_selfUserID(state, event.serverID)
	#partial switch event.kind {
	case .RoomChatReceived:
		key = {.Room, event.roomID}
		item.kind = .Message
		item.clientMessageId = event.clientMessageID
		item.timestamp = event.timestamp
		item.sealed = event.sealed
		item.signer = event.signer
	case .DirectMessageReceived:
		message := event.directMessage
		key = {.Direct, message.senderId == selfUserID ? message.recipientId : message.senderId}
		item.kind = .Message
		item.messageId = message.id
		item.senderId = message.senderId
		item.clientMessageId = message.clientMessageId
		item.timestamp = message.timestamp
		item.sealed = message.envelope
		item.signer = message.signer
		item.ownWrap = message.ownWrap
	case .MessageEdited, .MessageDeleted:
		key = {.Room, event.roomID}
		if event.editKind == .Direct {
			key = {.Direct, event.senderID == selfUserID ? event.peerUserID : event.senderID}
		}
		if event.kind == .MessageEdited {
			item.kind = .Edit
			item.edit = event.messageEdit
		} else {
			item.kind = .Tombstone
			item.deletion = event.messageDeletion
		}
	}
	isSealed := len(item.sealed) > 0 || len(item.edit.sealed) > 0 || item.kind == .Tombstone
	if key.id <= 0 ||
	   !isSealed ||
	   (key.kind == .Room && !State_roomIsEncrypted(state, event.serverID, key.id)) {
		return
	}
	conversation := ServerMessageSync_conversation(serverSync, key)
	serverSync.directsLive ||= key.kind == .Direct
	isNext :=
		conversation.phase == .Ready &&
		event.change.previousId <= conversation.readTo &&
		event.change.id > conversation.readTo
	conversation.latest = max(conversation.latest, event.change.id)
	if isNext && item.kind != .Message {
		// The notice names the message by the server's number only.
		cached := State_messageCacheConversation(state, event.serverID, key.kind, key.id)
		item.clientMessageId = messageSyncClientMessageID(cached, item.messageId)
		isNext = common.clientMessageIDIsSet(item.clientMessageId)
	}
	if !isNext {
		return // Asked for, with whatever is missing before it
	}
	items := [1]common.SyncedItem{messageSyncItemClone(item)}
	defer common.SyncedItem_deinit(&items[0])
	State_messageSyncRead(
		state,
		serverSync,
		conversation,
		conversation.readTo,
		event.change.id,
		items[:],
		isLive = true,
	)
}

@(private = "file")
messageSyncClientMessageID :: proc(
	conversation: ^MessageCacheConversation,
	messageID: int,
) -> common.ClientMessageID {
	if conversation == nil {
		return {}
	}
	sync.guard(&conversation.mutex)
	#reverse for entry in conversation.index.entries {
		if !entry.isEdit && entry.messageID == messageID {
			return entry.ref.clientMessageID
		}
	}
	return {}
}

// ── Questions and answers ────────────────────────────────────────

@(private = "file")
MessageSyncNeed :: enum u8 {
	None,
	Load, // Its file
	Read,
	Probe,
}

@(private = "file")
State_messageSyncNeed :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	conversation: ^MessageSyncConversation,
	nowMS: i64,
) -> MessageSyncNeed {
	if conversation.phase == .Stopped || E2EERetry_paused(conversation.pause, nowMS) {
		return .None
	}
	hasNews :=
		conversation.phase == .Ready \
		? conversation.passTo != 0 || conversation.latest > conversation.readTo \
		: conversation.latest > conversation.flushed || conversation.mustLoad
	hasLeft :=
		conversation.phase == .Ready \
		? conversation.passTo == 0 && len(conversation.leftBehind) > 0 \
		: conversation.flushedMark < conversation.flushed
	isProbeDue := hasLeft && nowMS >= conversation.probeDueMS
	if !hasNews && !isProbeDue || conversation.phase == .Loading {
		return .None
	}
	serverID := serverSync.serverID
	if conversation.kind == .Room {
		// Nothing can be checked without the log; its own requests fetch it (room_log.odin).
		if State_roomLogVerified(state, serverID, conversation.id) == nil {
			return .None
		}
		if hasNews && conversation.phase == .Ready && State_messageSyncKeysOnTheirWay(
			   state,
			   serverID,
			   conversation,
		   ) {
			return .None
		}
	} else if State_e2eeServerKeyStatus(state, serverID, conversation.id) == .Unknown {
		return .None // Its key is on its way (State_messageSyncChangedDirects)
	}
	switch {
	case conversation.phase == .Closed:
		return .Load
	case hasNews:
		return .Read
	}
	return .Probe
}

// Whether items of the room wait for keys that the server has perhaps: reading on would only add to
// them.
@(private = "file")
State_messageSyncKeysOnTheirWay :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageSyncConversation,
) -> bool {
	log := State_findRoomLog(state, serverID, conversation.id)
	room := State_findRoomChains(state, serverID, conversation.id)
	for open in conversation.open {
		if open.leftBehind {
			continue
		}
		#partial switch open.wait {
		case .Log:
			if log != nil && log.fetching {
				return true
			}
		case .Key:
			if room != nil && room.keysFetching {
				return true
			}
		}
	}
	return false
}

@(private = "file")
State_messageSyncIsViewed :: proc(state: ^State, serverID: int, key: MessageSyncKey) -> bool {
	if serverID != state.selected_server_id {
		return false
	}
	if state.selected_dm_peer_id != 0 {
		return key == {.Direct, state.selected_dm_peer_id}
	}
	return key == {.Room, state.selected_channel_id}
}

// Asks the next question, when none is on its way.
@(private = "file")
State_messageSyncAskNext :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	nowMS: i64,
) {
	question := &serverSync.question
	if question.kind != .None {
		if nowMS - question.sinceMS < MESSAGE_SYNC_ANSWER_TIMEOUT_MS {
			return
		}
		State_messageSyncAskFailed(state, serverSync)
	}
	if E2EERetry_paused(serverSync.retry, nowMS) {
		return
	}
	if serverSync.directsLive &&
	   nowMS - serverSync.directsAsked >= MESSAGE_SYNC_DIRECTS_INTERVAL_MS {
		State_messageSyncAskDirects(serverSync)
	}
	if serverSync.directsDue {
		after := max(store.sync.directCursor, serverSync.directsUpTo)
		send := MessageSyncSend {
			messageType = .ClientFetchChangedDirects,
			directs     = {afterChangeId = after},
		}
		if !State_messageSyncSend(state, serverSync.serverID, send) {
			State_messageSyncAskFailed(state, serverSync)
			return
		}
		question^ = {
			kind    = .Directs,
			after   = after,
			sinceMS = nowMS,
			highest = State_messageSyncHighest(serverSync, store),
		}
		serverSync.directsAsked = nowMS
		return
	}
	next: ^MessageSyncConversation
	nextNeed := MessageSyncNeed.None
	ahead := 0
	for conversation in serverSync.conversations {
		if conversation.phase == .Loading {
			ahead += 1
		}
	}
	// The conversation that is open first, then those that have something new, then the others.
	for conversation in serverSync.conversations {
		need := State_messageSyncNeed(state, serverSync, conversation, nowMS)
		isViewed := State_messageSyncIsViewed(state, serverSync.serverID, conversation.key)
		if need == .Load && (ahead < MESSAGE_SYNC_AHEAD_MAX || isViewed) {
			ahead += 1
			State_messageSyncAdopt(state, serverSync, store, conversation)
			need = State_messageSyncNeed(state, serverSync, conversation, nowMS)
		}
		if need != .Read && need != .Probe {
			continue
		}
		ahead += 1
		if next == nil || isViewed || (need == .Read && nextNeed == .Probe) {
			next, nextNeed = conversation, need
		}
		if isViewed {
			break
		}
	}
	if next == nil {
		return
	}
	after, limit := next.readTo, common.SYNC_PAGE_MAX_ITEMS
	if nextNeed == .Probe {
		after, limit = MessageSyncProgress_firstLeftBehind(next.progress) - 1, 1
	}
	send := MessageSyncSend {
		messageType = .ClientSyncMessages,
		messages    = {afterChangeId = after, limit = limit},
	}
	if next.kind == .Room {
		send.messages.roomId = next.id
	} else {
		send.messages.peerUserId = next.id
	}
	if !State_messageSyncSend(state, serverSync.serverID, send) {
		State_messageSyncAskFailed(state, serverSync)
		return
	}
	question^ = {
		kind    = nextNeed == .Probe ? .Probe : .Messages,
		key     = next.key,
		after   = after,
		sinceMS = nowMS,
	}
}

@(private = "file")
State_messageSyncAskFailed :: proc(state: ^State, serverSync: ^ServerMessageSync) {
	serverSync.question = {}
	E2EERetry_failed(&serverSync.retry, State_e2eeNowMS(state), rand.float64())
}

// The largest number that this client was told before.
@(private = "file")
State_messageSyncHighest :: proc(serverSync: ^ServerMessageSync, store: ^KeyStore) -> int {
	highest := store.sync.directCursor
	for conversation in serverSync.conversations {
		highest = max(highest, conversation.flushed, conversation.readTo, conversation.resumeAt)
	}
	return highest
}

// ServerSyncedMessages or ServerChangedDirects.
State_messageSyncAnswered :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	serverSync := State_messageSync(state, event.serverID)
	if serverSync == nil || !serverSync.isOn {
		return
	}
	store := State_messageSyncStore(state, event.serverID)
	if store == nil {
		return
	}
	if event.kind == .ChangedDirectsReceived {
		State_messageSyncChangedDirects(state, serverSync, store, event.changedDirects)
	} else {
		State_messageSyncPage(state, serverSync, store, &event.syncedMessages)
	}
}

@(private = "file")
State_messageSyncChangedDirects :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	answer: common.ServerChangedDirectsPayload,
) {
	question := serverSync.question
	if question.kind != .Directs || answer.afterChangeId != question.after {
		return // An answer that came too late: it was asked again
	}
	isValid := !answer.hasMore || answer.upTo > question.after
	previous := question.after
	for entry in answer.entries {
		isValid &&= entry.peerUserId > 0 && entry.lastChangeId >= previous
		previous = entry.lastChangeId
	}
	if answer.failed || !isValid {
		State_messageSyncAskFailed(state, serverSync)
		return
	}
	serverSync.question = {}
	serverSync.retry = {}
	if answer.historyId != serverSync.historyID {
		State_messageSyncRestart(state, serverSync, store, answer.historyId, false)
		return
	}
	if answer.upTo < question.after || (!answer.hasMore && answer.upTo < question.highest) {
		State_messageSyncRestart(state, serverSync, store, serverSync.historyID, true)
		return
	}
	unknown := make([dynamic]int, context.temp_allocator)
	for entry in answer.entries {
		key := MessageSyncKey{.Direct, entry.peerUserId}
		conversation := ServerMessageSync_conversation(serverSync, key)
		conversation.latest = max(conversation.latest, entry.lastChangeId)
		append(&serverSync.named, entry)
		info := State_e2eePeerKeyInfo(state, serverSync.serverID, entry.peerUserId)
		if !info.hasPin && info.state == .Unknown {
			append(&unknown, entry.peerUserId)
		}
	}
	serverSync.directsUpTo = answer.upTo
	serverSync.directsDue = answer.hasMore
	serverSync.directsMoved = true
	if len(unknown) > 0 {
		State_e2eeRequestUserKeys(state, serverSync.serverID, unknown[:])
	}
}

@(private = "file")
State_messageSyncPage :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	answer: ^common.ServerSyncedMessagesPayload,
) {
	question := serverSync.question
	key := MessageSyncKey{.Room, answer.roomId}
	if answer.peerUserId > 0 {
		key = {.Direct, answer.peerUserId}
	}
	if (question.kind != .Messages && question.kind != .Probe) ||
	   key != question.key ||
	   answer.afterChangeId != question.after {
		return
	}
	isValid :=
		answer.refused ||
		answer.upTo < question.after ||
		(messageSyncItemsAreValid(answer.items[:], question.after, answer.upTo) &&
				(!answer.hasMore || answer.upTo > question.after))
	if answer.failed || !isValid {
		State_messageSyncAskFailed(state, serverSync)
		return
	}
	serverSync.question = {}
	serverSync.retry = {}
	if answer.historyId != serverSync.historyID {
		State_messageSyncRestart(state, serverSync, store, answer.historyId, false)
		return
	}
	conversation, found := serverSync.byKey[key]
	if !found {
		return
	}
	if answer.refused {
		// It is not there for this account; the direct cursor does not wait for it.
		ServerMessageSync_remove(serverSync, key)
		serverSync.directsMoved = true
		return
	}
	if answer.upTo < question.after {
		State_messageSyncRestart(state, serverSync, store, serverSync.historyID, true)
		return
	}
	serverSync.stats.pages += 1
	if conversation.phase != .Ready {
		return
	}
	if question.kind == .Probe {
		first := question.after + 1
		State_messageSyncProbed(state, serverSync, conversation, first, answer.items[:])
		return
	}
	if conversation.readTo < question.after {
		return // It went back meanwhile, and asks again from there
	}
	if answer.hasMore {
		conversation.latest = max(conversation.latest, answer.upTo + 1)
	}
	State_messageSyncRead(
		state,
		serverSync,
		conversation,
		question.after,
		answer.upTo,
		answer.items[:],
	)
}

// The answer to whether the first item left behind is still there. When it is not, or opens now,
// all that was left behind is read again, and what is gone falls off the list.
@(private = "file")
State_messageSyncProbed :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	conversation: ^MessageSyncConversation,
	first: int,
	items: []common.SyncedItem,
) {
	conversation.probeDueMS = State_e2eeNowMS(state) + MESSAGE_SYNC_PROBE_INTERVAL_MS
	isDue := len(items) == 0 || items[0].changeId != first
	if !isDue {
		keys := State_messageSyncKeys(state, serverSync.serverID)
		defer MessageSyncKeys_wipe(&keys)
		_, isDue = State_messageSyncOpen(
			state,
			serverSync.serverID,
			conversation,
			keys,
			items[0],
			false,
		)
	}
	if isDue {
		MessageSyncProgress_passFrom(&conversation.progress, first)
	}
}

// ServerProtocolError SYNC_REQUEST_INVALID_MESSAGE: whatever was asked is not asked again soon.
State_messageSyncRequestRefused :: proc(state: ^State, serverID: int) {
	if serverSync := State_messageSync(state, serverID); serverSync != nil && serverSync.isOn {
		State_messageSyncAskFailed(state, serverSync)
	}
}

// ── What the worker says ─────────────────────────────────────────

// The key store's entry for a conversation's file, with the cursor and the mark that report says
// are on the disk. existing is the entry there was.
State_messageSyncFileReported :: proc(
	state: ^State,
	serverID: int,
	store: ^KeyStore,
	key: MessageSyncKey,
	report: MessageCacheReport,
	existing: KeyStoreCacheFile,
	file: ^KeyStoreCacheFile,
) {
	serverSync := State_messageSync(state, serverID)
	conversation: ^MessageSyncConversation
	if serverSync != nil {
		conversation = serverSync.byKey[key]
	}
	file.syncAgain = existing.syncAgain
	isOwn := !existing.syncAgain
	if conversation != nil && conversation.phase == .Ready && conversation.queued > 0 {
		// The numbers began again: only a cursor made since then counts.
		isOwn ||= report.cursor == conversation.queued
	}
	if report.historyID == store.sync.historyID && isOwn && report.fileID != {} {
		file.syncAgain = false
		file.cursor, file.mark = report.cursor, report.mark
	}
	if file.cursor < existing.cursor {
		// Damage, or a file that is gone. What has to be read again waits from now on.
		_ = messageSyncForgetSeen(&store.sync.seen, key.kind, key.id)
		State_messageSyncLowerDirects(serverSync, store, key, file.cursor)
	}
	if conversation == nil {
		return
	}
	conversation.flushed, conversation.flushedMark = file.cursor, file.mark
	if conversation.isQueued && conversation.flushed == conversation.queued {
		conversation.isQueued = false
		conversation.pause = {}
	}
	serverSync.directsMoved = true
}

// A cursor was not written, because something before it was not. The conversation goes back to the
// cursor in its file, and reads again from there.
State_messageSyncCursorRefused :: proc(state: ^State, key: MessageCacheKey) {
	for serverSync in state.messageSyncs {
		index := State_e2eeServerIndex(state^, serverSync.serverID)
		if index < 0 || state.e2ee[index].store.serverPublicKey != key.serverKey {
			continue
		}
		conversation, found := serverSync.byKey[{key.kind, key.id}]
		if !found || conversation.phase != .Ready {
			continue
		}
		serverSync.stats.refused += 1
		conversation.phase = .Closed
		conversation.mustLoad = true
		conversation.isQueued = false
		// What was left behind may have been read again since, and that is lost as well.
		conversation.triedCount = 0
		for _, &tried in conversation.triedSigners {
			tried = 0
		}
		E2EERetry_failed(&conversation.pause, State_e2eeNowMS(state), rand.float64())
	}
}

// The user deleted everything that was kept from the server with this fingerprint. It is fetched
// again from the next session on.
State_messageSyncDeleted :: proc(state: ^State, serverID: int) {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		store := &state.e2ee[index].store
		store.sync.directCursor = 0
		clear(&store.sync.seen)
	}
	serverSync := State_messageSync(state, serverID)
	if serverSync == nil {
		return
	}
	for conversation in serverSync.conversations {
		MessageSyncProgress_deinit(&conversation.progress)
		conversation.phase = .Stopped
		conversation.flushed, conversation.flushedMark, conversation.queued = 0, 0, 0
		conversation.isQueued = false
	}
	clear(&serverSync.named)
	serverSync.namedDone, serverSync.directsUpTo = 0, 0
	serverSync.saveDue = true
}

// ── What is due ──────────────────────────────────────────────────

// The frame loop and the harness call it. Returns true when more could be done at once.
State_messageSyncTick :: proc(state: ^State) -> (isBusy: bool) {
	for serverSync in state.messageSyncs {
		if !serverSync.isOn || !State_isServerConnected(state, serverSync.serverID) {
			continue
		}
		store := State_messageSyncStore(state, serverSync.serverID)
		if store == nil {
			continue
		}
		nowMS := State_e2eeNowMS(state)
		State_messageSyncCountTime(state, serverSync, store, nowMS)
		for conversation in serverSync.conversations {
			if conversation.phase == .Loading {
				State_messageSyncAdopt(state, serverSync, store, conversation)
			}
			if conversation.phase != .Ready {
				continue
			}
			if conversation.recheckDue {
				isBusy |= State_messageSyncRecheckOpen(state, serverSync, conversation)
			}
			if conversation.leftCheckDue && conversation.passTo == 0 {
				State_messageSyncCheckLeftBehind(state, serverSync, store, conversation)
			}
			State_messageSyncFlush(state, serverSync, conversation)
		}
		if nowMS >= serverSync.giveUpDueMS {
			serverSync.giveUpDueMS = nowMS + MESSAGE_SYNC_GIVE_UP_INTERVAL_MS
			State_messageSyncGiveUp(state, serverSync, store)
		}
		State_messageSyncMoveDirects(serverSync, store)
		State_messageSyncAskNext(state, serverSync, store, nowMS)
		State_messageSyncSendMarks(state, serverSync, nowMS)
		State_messageSyncCloseFiles(state, serverSync, nowMS)
		if serverSync.saveDue && nowMS - serverSync.savedMS >= MESSAGE_SYNC_SAVE_INTERVAL_MS {
			State_messageSyncSave(state, serverSync)
		}
	}
	return
}

// Adds to the time that this client was signed in and could have kept what came.
@(private = "file")
State_messageSyncCountTime :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
	nowMS: i64,
) {
	passed := clamp(nowMS - serverSync.lastTickMS, 0, MESSAGE_SYNC_COUNT_GAP_MAX_MS)
	serverSync.lastTickMS = nowMS
	worker := state.messageCache.worker
	if worker != nil && !MessageCacheWorker_canWrite(worker) {
		return
	}
	serverSync.countedMS += passed
	store.sync.signedInSeconds += serverSync.countedMS / 1000
	serverSync.countedMS %= 1000
	if len(store.sync.seen) > 0 &&
	   nowMS - serverSync.countSavedMS >= MESSAGE_SYNC_COUNT_SAVE_INTERVAL_MS {
		serverSync.countSavedMS = nowMS
		serverSync.saveDue = true
	}
}

// Once a minute: gives up what waited for too long, and has what still waits asked for again (the
// requests themselves are not sent twice, e2ee_retry.odin).
@(private = "file")
State_messageSyncGiveUp :: proc(
	state: ^State,
	serverSync: ^ServerMessageSync,
	store: ^KeyStore,
) {
	seen, now := &store.sync.seen, store.sync.signedInSeconds
	unknown := make([dynamic]int, context.temp_allocator)
	for conversation in serverSync.conversations {
		// A direct conversation is not read before the server said something of its key.
		if conversation.kind == .Direct &&
		   conversation.latest > conversation.flushed &&
		   State_e2eeServerKeyStatus(state, serverSync.serverID, conversation.id) == .Unknown {
			append(&unknown, conversation.id)
		}
		if conversation.kind == .Room {
			log := State_findRoomLog(state, serverSync.serverID, conversation.id)
			if log != nil && log.status == .Failed {
				// No key can be asked for or used. Once the log is repaired the time begins anew.
				if messageSyncForgetSeen(seen, .Room, conversation.id) {
					serverSync.saveDue = true
				}
				continue
			}
		}
		if conversation.phase != .Ready || conversation.passTo != 0 {
			continue
		}
		// Whatever changed without anyone saying so is found here.
		conversation.recheckDue = true
		if !MessageSyncProgress_waits(conversation.progress) {
			if len(seen) > 0 && messageSyncForgetSeen(seen, conversation.kind, conversation.id) {
				serverSync.saveDue = true
			}
			continue
		}
		if messageSyncNoteSeen(seen, conversation.kind, conversation.id, conversation.readTo, now) {
			serverSync.saveDue = true
		}
		upTo := messageSyncGiveUpTo(seen, conversation.kind, conversation.id, now)
		if upTo > 0 {
			MessageSyncProgress_giveUp(&conversation.progress, upTo)
			State_messageSyncNoteTried(state, serverSync.serverID, conversation)
			State_messageSyncFlush(state, serverSync, conversation)
		}
		State_messageSyncAskForKeys(state, serverSync.serverID, conversation)
	}
	if len(unknown) > 0 {
		State_e2eeRequestUserKeys(state, serverSync.serverID, unknown[:])
	}
}

// Moves the direct cursor: up to the server's newest number when every conversation that was named
// is on the disk as far as that, and otherwise to just before the first that is not.
@(private = "file")
State_messageSyncMoveDirects :: proc(serverSync: ^ServerMessageSync, store: ^KeyStore) {
	if !serverSync.directsMoved || serverSync.directsUpTo == 0 {
		return
	}
	serverSync.directsMoved = false
	upTo := serverSync.directsUpTo
	for serverSync.namedDone < len(serverSync.named) {
		entry := serverSync.named[serverSync.namedDone]
		conversation := serverSync.byKey[{.Direct, entry.peerUserId}]
		if conversation != nil && conversation.flushed < entry.lastChangeId {
			upTo = min(upTo, entry.lastChangeId - 1)
			break
		}
		serverSync.namedDone += 1
	}
	if upTo > store.sync.directCursor {
		store.sync.directCursor = upTo
		serverSync.saveDue = true
	}
}

// Tells the server how far this device is, from what the worker reported as flushed.
@(private = "file")
State_messageSyncSendMarks :: proc(state: ^State, serverSync: ^ServerMessageSync, nowMS: i64) {
	for serverSync.marksLeft < MESSAGE_SYNC_MARKS_BURST &&
	    nowMS - serverSync.marksMS >= MESSAGE_SYNC_MARKS_RETURN_MS {
		serverSync.marksLeft += 1
		serverSync.marksMS += MESSAGE_SYNC_MARKS_RETURN_MS
	}
	if serverSync.marksLeft == MESSAGE_SYNC_MARKS_BURST {
		serverSync.marksMS = nowMS
	}
	if serverSync.marksLeft == 0 || !serverSync.roomsListed {
		return
	}
	marks := make([dynamic]common.SyncMark, context.temp_allocator)
	for conversation in serverSync.conversations {
		// What a file that has to be read again still has is not known.
		if conversation.mustLoad ||
		   conversation.flushedMark == conversation.toldMark ||
		   (conversation.toldMark >= 0 &&
				   nowMS - conversation.toldMS < MESSAGE_SYNC_MARK_INTERVAL_MS) {
			continue
		}
		mark := common.SyncMark {
			changeId = conversation.flushedMark,
		}
		if conversation.kind == .Room {
			mark.roomId = conversation.id
		} else {
			mark.peerUserId = conversation.id
		}
		append(&marks, mark)
		if len(marks) == common.SYNC_MARKS_MAX {
			break
		}
	}
	if len(marks) == 0 {
		return
	}
	send := MessageSyncSend {
		messageType = .ClientSyncMarks,
		marks       = {historyId = serverSync.historyID, marks = marks},
	}
	if !State_messageSyncSend(state, serverSync.serverID, send) {
		return
	}
	serverSync.marksLeft -= 1
	serverSync.stats.marksSent += 1
	for mark in marks {
		key := MessageSyncKey{.Room, mark.roomId}
		if mark.peerUserId > 0 {
			key = {.Direct, mark.peerUserId}
		}
		if conversation := serverSync.byKey[key]; conversation != nil {
			conversation.toldMark = mark.changeId
			conversation.toldMS = nowMS
		}
	}
}

// Closes files of conversations that are done, above MESSAGE_SYNC_FILES_KEPT: a first sync reads
// every conversation there is.
@(private = "file")
State_messageSyncCloseFiles :: proc(state: ^State, serverSync: ^ServerMessageSync, nowMS: i64) {
	open := len(state.messageCache.conversations)
	if open <= MESSAGE_SYNC_FILES_KEPT || state.keyBackup.job != nil {
		return
	}
	early := State_earlyConversations(state, serverSync.serverID)
	for conversation in serverSync.conversations {
		if open <= MESSAGE_SYNC_FILES_KEPT {
			return
		}
		if conversation.phase != .Ready ||
		   conversation.key in early ||
		   conversation.isDirty ||
		   conversation.isQueued ||
		   len(conversation.open) > 0 ||
		   State_messageSyncNeed(state, serverSync, conversation, nowMS) != .None ||
		   State_messageSyncIsViewed(state, serverSync.serverID, conversation.key) ||
		   !State_messageCacheClose(
				   state,
				   serverSync.serverID,
				   conversation.kind,
				   conversation.id,
			   ) {
			continue
		}
		conversation.phase = .Closed
		open -= 1
	}
}
