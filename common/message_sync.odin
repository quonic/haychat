package common

// Message sync (protocol 53, #85, docs/plan/2026-12-24-forward-secrecy.md section 6).
//
// The server gives every message, every edit and every tombstone a change number, all from one
// sequence, and numbers become visible in their order. "What changed since my last visit" is then
// one number. A client keeps a cursor per encrypted conversation, "I have finished with everything
// up to here", and fetches what comes after it with ClientSyncMessages, also when it never opens
// that conversation. Only encrypted conversations are synced: what a client needs is the sealed
// bytes, to keep them on its own disk.
//
// Which conversations have something new: RoomSummary.lastChangeId for the rooms, and
// ClientFetchChangedDirects for the direct conversations. Live messages, edits and deletes carry
// their number and the one before it in the same conversation (MessageChange), so a client that
// has everything up to the previous one moves on without asking.
//
// Everything the server says about numbers is about what the recipient may read: a member of a From
// join room is never told that something from before its time changed. Only `upTo` is the server's
// own counter, which says as much as a message ID does.

// Most items in one ServerSyncedMessages: what a page of history holds.
SYNC_PAGE_MAX_ITEMS :: HISTORY_PAGE_MAX_MESSAGES
// Most conversations in one ServerChangedDirects.
CHANGED_DIRECTS_MAX :: 200
// Most marks in one ClientSyncMarks.
SYNC_MARKS_MAX :: 100
// How many ClientSyncMarks one session may send at once, and how many of those come back per second
// (three in ten seconds). The server drops what is above that and tells nobody, so a client has to
// stay below it by itself: one message has room for SYNC_MARKS_MAX conversations.
SYNC_MARKS_REQUESTS_BURST :: 5
SYNC_MARKS_REQUESTS_PER_SECOND :: 0.3

// ServerProtocolError's sentence for a sync request or a list of marks that is not well formed.
SYNC_REQUEST_INVALID_MESSAGE :: "Invalid sync request"

// Names one database's history (server_settings.history_id). Change numbers and envelope IDs mean
// something only together with it: after a restore from a backup the operator gives the history a
// new name, because the server then gives the numbers after the backup a second time.
HistoryID :: distinct [16]u8

// Where a live message, edit or tombstone stands in its conversation: its own number, and that of
// the newest item before it that this recipient may read, 0 for none. Both are 0 for what a sync
// does not hand out (messages and edits that are not encrypted), and for an admin who hears of a
// delete in a room it is not a member of.
MessageChange :: struct {
	id:         int,
	previousId: int,
}

SyncedItemKind :: enum u8 {
	None      = 0,
	Message   = 1, // An encrypted message; it may have been edited since
	Edit      = 2, // One edit of an encrypted message; every edit is an item of its own
	Tombstone = 3, // A deleted message (of a direct conversation also one that was not encrypted)
}

// One item. messageId, senderId, clientMessageId and timestamp are the message's, whatever the
// kind. Message fills sealed (a SealedRoomMessage or a direct message's envelope, byte for byte)
// with signer and, for a direct message, ownWrap (common/direct_message_wraps.odin); Edit fills
// edit, and Tombstone deletion, which have a signer of their own. Everything is owned once decoded.
SyncedItem :: struct {
	changeId:        int,
	kind:            SyncedItemKind,
	messageId:       int,
	senderId:        int,
	clientMessageId: ClientMessageID,
	timestamp:       string,
	sealed:          []u8,
	signer:          MessageSigner `cbor_tag:"signer"`,
	ownWrap:         []u8,
	edit:            MessageEdit,
	deletion:        MessageDeletion,
}

SyncedItem_deinit :: proc(item: ^SyncedItem) {
	delete(item.timestamp)
	delete(item.sealed)
	delete(item.ownWrap)
	MessageEdit_deinit(&item.edit)
	MessageDeletion_deinit(&item.deletion)
	item^ = {}
}

// ClientSyncMessages: what changed after afterChangeId in one encrypted room (roomId) or in the
// direct conversation with peerUserId; the other one is 0. 0 as afterChangeId asks from the
// beginning. limit is 1..SYNC_PAGE_MAX_ITEMS.
ClientSyncMessagesPayload :: struct {
	roomId:        int,
	peerUserId:    int,
	afterChangeId: int,
	limit:         int,
}

// ServerSyncedMessages: the answer, ascending by change number. roomId, peerUserId and
// afterChangeId repeat the request. upTo says "with these you know everything up to this number":
// the last item's when hasMore (ask again from there), otherwise the newest number the server has
// given out. It can be below afterChangeId, in a database that was restored without a new
// historyId; the client then starts from 0, as with another historyId.
//
// refused: the conversation is not there for this account: a room it is not a member of or that is
// not encrypted, or a user it does not know. Beside the repeated question only historyId is set.
//
// failed: the server could not answer this time: its database is away or gave an error, or one of
// the items cannot be read. Beside the repeated question nothing is set, historyId neither. The
// client knows no more than before and asks again later, after a pause that grows.
//
// Neither is a ServerProtocolError, because that would not say which of several questions it
// answers.
ServerSyncedMessagesPayload :: struct {
	roomId:        int,
	peerUserId:    int,
	afterChangeId: int,
	refused:       bool,
	failed:        bool,
	historyId:     HistoryID,
	upTo:          int,
	hasMore:       bool,
	items:         [dynamic]SyncedItem,
}

ServerSyncedMessagesPayload_deinit :: proc(payload: ^ServerSyncedMessagesPayload) {
	for &item in payload.items {
		SyncedItem_deinit(&item)
	}
	delete(payload.items)
	payload.items = nil
}

// ClientFetchChangedDirects: which direct conversations have an item after afterChangeId. The
// conversation list cannot answer that: it names the DIRECT_CONVERSATIONS_MAX newest ones, and an
// edit or a delete in an old one does not move it up.
ClientFetchChangedDirectsPayload :: struct {
	afterChangeId: int,
}

// A direct conversation and the number of its newest item.
ChangedDirect :: struct {
	peerUserId:   int,
	lastChangeId: int,
}

// ServerChangedDirects: at most CHANGED_DIRECTS_MAX conversations, ascending by lastChangeId.
// afterChangeId repeats the request; failed, upTo, hasMore and historyId are as in
// ServerSyncedMessages. A conversation that changes between two pages moves to the end and is named
// again, never left out. Every conversation named here can be synced.
ServerChangedDirectsPayload :: struct {
	afterChangeId: int,
	failed:        bool,
	historyId:     HistoryID,
	upTo:          int,
	hasMore:       bool,
	entries:       [dynamic]ChangedDirect,
}

ServerChangedDirectsPayload_deinit :: proc(payload: ^ServerChangedDirectsPayload) {
	delete(payload.entries)
	payload.entries = nil
}

// "Everything up to changeId that this device will ever read in this conversation is on its disk."
// Exactly one of roomId and peerUserId is set. envelopeId says the same of the room's key envelopes
// (ServerRoomKeys.upTo) and is 0 for a direct conversation. A mark may be lower than the one
// before: a device that lost a part of its cache knows less than it did.
SyncMark :: struct {
	roomId:     int,
	peerUserId: int,
	changeId:   int,
	envelopeId: int,
}

// ClientSyncMarks: at most SYNC_MARKS_MAX marks, no conversation twice. They are the marks of the
// device that signed in. Nothing answers them, also not when the session sends too many of them
// (SYNC_MARKS_REQUESTS_BURST). The server ignores them all when historyId is not its own, and each
// one with a changeId above the newest number it has given out, of a room that is not encrypted or
// that the account is not in, and of an account it has no conversation with. An envelopeId above
// the newest envelope there is counts as that one's: a truncated member log can delete the newest.
ClientSyncMarksPayload :: struct {
	historyId: HistoryID,
	marks:     [dynamic]SyncMark,
}

ClientSyncMarksPayload_deinit :: proc(payload: ^ClientSyncMarksPayload) {
	delete(payload.marks)
	payload.marks = nil
}

// Whether exactly one conversation is named.
syncConversationIsValid :: proc(roomID, peerUserID: int) -> bool {
	return (roomID > 0 && peerUserID == 0) || (roomID == 0 && peerUserID > 0)
}

syncMessagesRequestIsValid :: proc(request: ClientSyncMessagesPayload) -> bool {
	return(
		syncConversationIsValid(request.roomId, request.peerUserId) &&
		request.afterChangeId >= 0 &&
		request.limit >= 1 &&
		request.limit <= SYNC_PAGE_MAX_ITEMS \
	)
}

syncMarksAreValid :: proc(marks: []SyncMark) -> bool {
	if len(marks) == 0 || len(marks) > SYNC_MARKS_MAX {
		return false
	}
	for mark, index in marks {
		if !syncConversationIsValid(mark.roomId, mark.peerUserId) ||
		   mark.changeId < 0 ||
		   mark.envelopeId < 0 ||
		   (mark.peerUserId > 0 && mark.envelopeId != 0) {
			return false
		}
		for other in marks[:index] {
			if other.roomId == mark.roomId && other.peerUserId == mark.peerUserId {
				return false
			}
		}
	}
	return true
}

// ── Database IPC (server router ↔ database worker) ───────────────────────────────────────

// One page for userId's device reader. The router checked it (syncMessagesRequestIsValid).
DatabaseSyncMessagesRequest :: struct {
	userId:  int,
	request: ClientSyncMessagesPayload,
	reader:  MessageReaderDevice,
}

// answer (owned) is what goes to the client.
DatabaseSyncMessagesResult :: struct {
	answer: ServerSyncedMessagesPayload,
}

DatabaseChangedDirectsRequest :: struct {
	userId:        int,
	afterChangeId: int,
	limit:         int, // CHANGED_DIRECTS_MAX; the tests use less
}

// answer (owned) is what goes to the client.
DatabaseChangedDirectsResult :: struct {
	answer: ServerChangedDirectsPayload,
}

// The marks of userId's device deviceKey. marks is owned, and the router checked it.
DatabaseSyncMarksRequest :: struct {
	userId:    int,
	deviceKey: DevicePublicKeyBytes,
	historyId: HistoryID,
	marks:     [dynamic]SyncMark,
}

// How many of the marks were written: not those the server ignores, nor those that say what is
// stored already.
DatabaseSyncMarksResult :: struct {
	stored: int,
}
