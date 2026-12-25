package client

import "../common"
import "core:slice"
import "core:strings"

// Message sync (protocol 53, #85, docs/plan/2026-12-24-forward-secrecy.md section 6): the client
// keeps a copy of every encrypted message it may read, also of conversations nobody opens and of
// what happened while it was away. This file has the rules and no State; message_sync_state.odin
// asks the server and opens what it answers.
//
// Every message, edit and tombstone has a change number. Per conversation the client keeps a
// cursor, "I have finished with everything up to here", in the conversation's cache file, written
// behind what it covers (message_cache_file.odin). What the sync says about one item is exactly one
// of three things, and one procedure decides it for messages and edits, in rooms and in direct
// conversations (messageSyncJudge):
//
// - finished: it is in the cache, or it is certain that this device will never open it.
// - waits: something may still come that opens it. The cursor stays in front of it. What comes
//   after it is fetched, opened and cached all the same.
// - left behind: this device gave up, because nothing came in 24 hours of being signed in, or
//   because only another key or a newer HayChat could open it. The cursor passes it. It stays on a
//   list, per sender chain, and is asked for again when the chain's key arrives after all.
//
// The mark, which the server is told, passes finished items only: it is the smaller of the cursor
// and the number before the first item left behind (messageCacheCursorMark).

// What an item waits for.
MessageSyncWait :: enum u8 {
	None,
	Cache, // The conversation's file is being read
	Log, // The room's member log does not reach the item's epoch
	LogFailed, // The room's member log did not verify: without a limit in time
	Key, // The sender chain's key
	Sender, // A key to check the signature with, or this session's word that the pin is right
	Device, // The server's answer about a device, or a device list, that is not known here
}

// What was found when an item was opened.
MessageSyncFinding :: enum u8 {
	Opened, // Also: the cache has it, or it is a tombstone
	NeverOpens, // Its sender made it so, or sent it twice, or was not a member
	SignatureFails,
	SenderMissing, // Nothing to check the signature with
	DeviceUnknown, // Protocol 54: signed by a device or with a list of which the server is asked
	KeyMissing, // The chain's key is not here, or only from a later position on
	LogBehind,
	LogFailed,
	CacheLoading,
	OtherKey, // It is for another key of this account, or in a format only a newer build knows
}

MessageSyncResult :: enum u8 {
	Finished,
	Waits,
	LeftBehind,
}

MessageSyncVerdict :: struct {
	result: MessageSyncResult,
	wait:   MessageSyncWait, // Waits
}

// The one answer to what becomes of an item. pinConfirmed: the server said in this session that the
// identity key the signature was checked with is still the sender's (in a direct conversation: the
// peer's, whose key is part of both sides' signatures), or it is this profile's own. Until then a
// signature that does not fit may be one with a new key, of which this client has not heard yet.
//
// A device that is not known here (protocol 54) is waited for until the server has answered: when
// that explains nothing, the message is by nobody of the pinned account, like one whose signature
// does not fit. In an encrypted room the verified member log decides that instead (protocol 55,
// State_roomLogSignerMayArrive), so a device that the log had is waited for in any case.
messageSyncJudge :: proc(finding: MessageSyncFinding, pinConfirmed: bool) -> MessageSyncVerdict {
	switch finding {
	case .Opened, .NeverOpens:
		return {result = .Finished}
	case .SignatureFails:
		return pinConfirmed ? {result = .Finished} : {.Waits, .Sender}
	case .SenderMissing:
		return {.Waits, .Sender}
	case .DeviceUnknown:
		return {.Waits, .Device}
	case .KeyMissing:
		return {.Waits, .Key}
	case .LogBehind:
		return {.Waits, .Log}
	case .LogFailed:
		return {.Waits, .LogFailed}
	case .CacheLoading:
		return {.Waits, .Cache}
	case .OtherKey:
		return {result = .LeftBehind}
	}
	return {.Waits, .Sender}
}

// What an error from checking or opening an envelope or a sealed room message says. The room
// message's chain key was proven by another message, or it would be KeyMissing (#78), so a key that
// does not fit is the sender's doing.
messageSyncFindingOfError :: proc(err: common.E2EEError) -> MessageSyncFinding {
	#partial switch err {
	case .None:
		return .Opened
	case .BadSignature, .BadSenderKey:
		return .SignatureFails
	case .UnknownWrapKey, .UnsupportedVersion, .UnsupportedKEMAlgorithm, .UnknownKind,
	     .MissingKEMKey:
		return .OtherKey
	}
	return .NeverOpens
}

messageSyncFindingOfRoom :: proc(security: RoomMessageSecurity) -> MessageSyncFinding {
	switch security.protection {
	case .Plain, .Encrypted:
		return .Opened
	case .Pending:
		switch security.wait {
		case .Key:
			return .KeyMissing
		case .Sender:
			return .SenderMissing
		case .Device:
			return .DeviceUnknown
		case .Cache:
			return .CacheLoading
		case .None, .Log:
			return .LogBehind
		}
	case .Failed, .Hidden:
		switch security.failure {
		case .Sealed:
			return messageSyncFindingOfError(security.sealedError)
		case .BadIndex:
			return .KeyMissing
		case .LogFailed:
			return .LogFailed
		case .BadSignature, .Device:
			return .SignatureFails
		case .NoKey:
			return .SenderMissing
		case .None, .NotSealed, .NotMember, .NotInLog, .Replayed, .Unsigned:
			// The member log is settled up to the epochs it was verified for, with the devices of
			// each: who was not in it then never was, whatever keys and lists still come.
		}
	}
	return .NeverOpens
}

messageSyncFindingOfDirect :: proc(security: DirectMessageSecurity) -> MessageSyncFinding {
	switch security.protection {
	case .Signed, .Encrypted:
		return .Opened
	case .Pending:
		if security.waitsCache {
			return .CacheLoading
		}
		return security.device.state == .Waiting ? .DeviceUnknown : .SenderMissing
	case .Failed, .Hidden:
		switch security.failure {
		case .Envelope:
			return messageSyncFindingOfError(security.envelopeError)
		case .NoKey:
			return .SenderMissing
		case .OwnKey:
			return .OtherKey
		case .BadSignature, .Device:
			return .SignatureFails
		case .None, .Replayed, .Unsigned:
		}
	}
	return .NeverOpens
}

// pending is what a verdict that waits is about, which the verdict does not say itself.
messageSyncFindingOfEdit :: proc(
	verdict: MessageEditVerdict,
	pending: MessageSyncFinding,
) -> MessageSyncFinding {
	switch verdict.status {
	case .Verified:
		return .Opened
	case .None, .Pending:
		return verdict.device.state == .Waiting ? .DeviceUnknown : pending
	case .Failed:
		switch verdict.failure {
		case .Signature:
			finding := messageSyncFindingOfError(verdict.sealedError)
			return finding == .Opened ? .SignatureFails : finding
		case .Sealed:
			return messageSyncFindingOfError(verdict.sealedError)
		case .Device:
			return .SignatureFails
		case .NoKey:
			return .SenderMissing
		case .BadIndex:
			return .KeyMissing
		case .LogFailed:
			return .LogFailed
		case .None, .Kind, .NotEdit, .Moved, .Attachments, .Empty, .Replayed:
		case .NotMember, .NotInLog:
			// As for messages (messageSyncFindingOfRoom).
		}
	}
	return .NeverOpens
}

// ── One conversation ─────────────────────────────────────────────

// How many items that wait one conversation keeps in memory with their sealed bytes, to open them
// without asking again. For those above that the client asks again when they may open.
MESSAGE_SYNC_HELD_ITEMS_MAX :: 2000

// An item above the cursor that is not finished.
MessageSyncOpenItem :: struct {
	changeID:     int,
	messageID:    int, // An edit's is its message's
	senderUserID: int,
	header:       common.RoomMessageHeader, // Rooms, once it decoded
	leftBehind:   bool, // Given up on: the cursor may pass it
	isLive:       bool, // It came as it was made, and not with a page (messageDeviceSettle)
	wait:         MessageSyncWait,
	// What the answer depended on when it was looked at the last time (State_messageSyncReadiness):
	// it is looked at again only when that is another one.
	tried:        u64,
	isHeld:       bool,
	item:         common.SyncedItem, // Owned, when isHeld
}

MessageSyncOpenItem_deinit :: proc(open: ^MessageSyncOpenItem) {
	if open.isHeld {
		common.SyncedItem_deinit(&open.item)
	}
	open^ = {}
}

// How far one conversation is, as numbers. cursor <= readTo.
MessageSyncProgress :: struct {
	cursor:     int,
	// Everything up to here was fetched and looked at.
	readTo:     int,
	// What is not finished, ascending. All of it is above the cursor.
	open:       [dynamic]MessageSyncOpenItem,
	// What the cursor passed without being finished with it.
	leftBehind: [dynamic]MessageCacheLeftBehind,
	// A pass over what was left behind: readTo went back to passFrom and comes up to passTo again,
	// where the cursor was. Nothing in there makes the cursor wait a second time. Then reading goes
	// on at resumeAt. passTo is 0 without one. The file keeps its cursor meanwhile.
	passFrom:   int,
	passTo:     int,
	resumeAt:   int,
	// The cursor or the list is another one than the file was given.
	isDirty:    bool,
}

MessageSyncProgress_deinit :: proc(progress: ^MessageSyncProgress) {
	for &open in progress.open {
		MessageSyncOpenItem_deinit(&open)
	}
	delete(progress.open)
	delete(progress.leftBehind)
	progress^ = {}
}

// Begins where the file is. The list is copied.
MessageSyncProgress_start :: proc(progress: ^MessageSyncProgress, cursor: MessageCacheCursor) {
	MessageSyncProgress_deinit(progress)
	progress.cursor = cursor.changeID
	progress.readTo = cursor.changeID
	append(&progress.leftBehind, ..cursor.leftBehind)
}

MessageSyncProgress_heldCount :: proc(progress: MessageSyncProgress) -> (count: int) {
	for open in progress.open {
		count += open.isHeld ? 1 : 0
	}
	return
}

// Forgets the open items in (after, upTo]: they were fetched again.
@(private = "file")
messageSyncDropOpen :: proc(progress: ^MessageSyncProgress, after, upTo: int) {
	for index := len(progress.open) - 1; index >= 0; index -= 1 {
		changeID := progress.open[index].changeID
		if changeID > after && changeID <= upTo {
			MessageSyncOpenItem_deinit(&progress.open[index])
			ordered_remove(&progress.open, index)
		}
	}
}

// Takes open, with its item, at its place in the list.
@(private = "file")
messageSyncInsertOpen :: proc(progress: ^MessageSyncProgress, open: MessageSyncOpenItem) {
	at := len(progress.open)
	for at > 0 && progress.open[at - 1].changeID > open.changeID {
		at -= 1
	}
	inject_at(&progress.open, at, open)
}

// What one page, or one live item, says: everything in (after, upTo] was fetched, and what of it is
// not finished is in unfinished, whose items the list takes. after must not be above readTo. Moves
// the cursor as far as it goes.
MessageSyncProgress_read :: proc(
	progress: ^MessageSyncProgress,
	after, upTo: int,
	unfinished: []MessageSyncOpenItem,
) {
	messageSyncDropOpen(progress, after, upTo)
	for open in unfinished {
		open := open
		// It was passed before, so it is not waited for again.
		if open.changeID <= progress.passTo {
			open.leftBehind = true
		}
		messageSyncInsertOpen(progress, open)
	}
	progress.readTo = max(progress.readTo, upTo)
	MessageSyncProgress_settle(progress)
}

// Moves the cursor over what is finished or given up, and onto the list what is given up.
MessageSyncProgress_settle :: proc(progress: ^MessageSyncProgress) {
	for len(progress.open) > 0 &&
	    progress.open[0].leftBehind &&
	    progress.open[0].changeID <= progress.readTo {
		messageSyncLeaveBehind(progress, progress.open[0])
		MessageSyncOpenItem_deinit(&progress.open[0])
		ordered_remove(&progress.open, 0)
	}
	cursor := progress.readTo
	if len(progress.open) > 0 {
		cursor = min(cursor, progress.open[0].changeID - 1)
	}
	if cursor > progress.cursor {
		progress.cursor = cursor
		progress.isDirty = true
	}
	if progress.passTo != 0 && progress.readTo >= progress.passTo {
		progress.readTo = max(progress.readTo, progress.resumeAt)
		progress.passFrom, progress.passTo, progress.resumeAt = 0, 0, 0
		progress.isDirty = true
		MessageSyncProgress_settle(progress)
	}
}

@(private = "file")
messageSyncLeaveBehind :: proc(progress: ^MessageSyncProgress, open: MessageSyncOpenItem) {
	progress.isDirty = true
	// Items come here in their order, so an entry's first one stays the first. During a pass the
	// entries from before it still count what is read again.
	count :: proc(progress: MessageSyncProgress, entry: ^MessageCacheLeftBehind, changeID: int) {
		if changeID > progress.passTo || entry.firstChangeID > progress.passFrom {
			entry.count += 1
		}
	}
	others: ^MessageCacheLeftBehind
	for &entry in progress.leftBehind {
		if entry.senderUserID == 0 {
			others = &entry
		} else if entry.senderUserID == open.senderUserID &&
		   entry.epoch == open.header.epoch &&
		   entry.chainID == open.header.chainID {
			count(progress^, &entry, open.changeID)
			return
		}
	}
	chains := len(progress.leftBehind) - (others != nil ? 1 : 0)
	if chains >= MESSAGE_CACHE_LEFT_BEHIND_MAX && others != nil {
		count(progress^, others, open.changeID)
		return
	}
	entry := MessageCacheLeftBehind {
		firstChangeID = open.changeID,
		count         = 1,
	}
	if chains < MESSAGE_CACHE_LEFT_BEHIND_MAX {
		entry.senderUserID = open.senderUserID
		entry.epoch = open.header.epoch
		entry.chainID = open.header.chainID
	}
	append(&progress.leftBehind, entry)
}

// Reads again from changeID on, which was left behind, up to the cursor: a key came. What still
// does not open goes back onto the list. Not during another pass.
MessageSyncProgress_passFrom :: proc(progress: ^MessageSyncProgress, changeID: int) {
	if progress.passTo != 0 || changeID > progress.cursor {
		return
	}
	progress.passFrom = changeID - 1
	progress.passTo = progress.cursor
	progress.resumeAt = progress.readTo
	progress.readTo = progress.passFrom
	progress.cursor = progress.passFrom
	for index := len(progress.leftBehind) - 1; index >= 0; index -= 1 {
		if progress.leftBehind[index].firstChangeID > progress.passFrom {
			ordered_remove(&progress.leftBehind, index)
		}
	}
}

// Reads again from changeID on, whose bytes were not kept: it may open now.
MessageSyncProgress_readAgain :: proc(progress: ^MessageSyncProgress, changeID: int) {
	if progress.passTo != 0 {
		progress.resumeAt = min(progress.resumeAt, changeID - 1)
	} else {
		progress.readTo = min(progress.readTo, changeID - 1)
	}
	messageSyncDropOpen(progress, changeID - 1, max(int))
}

// Gives up on what waits up to and with changeID. A room whose member log did not verify is not
// given up on: its log may be repaired, whenever that is.
MessageSyncProgress_giveUp :: proc(progress: ^MessageSyncProgress, changeID: int) {
	for &open in progress.open {
		if open.changeID > changeID {
			break
		}
		if open.wait == .LogFailed || open.wait == .Cache || open.leftBehind {
			continue
		}
		leftBehind := MessageSyncOpenItem {
			changeID     = open.changeID,
			messageID    = open.messageID,
			senderUserID = open.senderUserID,
			header       = open.header,
			leftBehind   = true,
		}
		MessageSyncOpenItem_deinit(&open)
		open = leftBehind
	}
	MessageSyncProgress_settle(progress)
}

// The message was deleted: nothing of it is waited for any more.
MessageSyncProgress_forgetMessage :: proc(progress: ^MessageSyncProgress, messageID: int) {
	for index := len(progress.open) - 1; index >= 0; index -= 1 {
		if progress.open[index].messageID == messageID {
			MessageSyncOpenItem_deinit(&progress.open[index])
			ordered_remove(&progress.open, index)
		}
	}
	MessageSyncProgress_settle(progress)
}

// Whether something is waited for. The first open item is: what was given up on goes off the front
// (MessageSyncProgress_settle).
MessageSyncProgress_waits :: proc(progress: MessageSyncProgress) -> bool {
	return len(progress.open) > 0
}

// Where the first item left behind is; 0 for none.
MessageSyncProgress_firstLeftBehind :: proc(progress: MessageSyncProgress) -> (first: int) {
	for entry in progress.leftBehind {
		if first == 0 || entry.firstChangeID < first {
			first = entry.firstChangeID
		}
	}
	return
}

// ── Giving up ────────────────────────────────────────────────────

// How long an item waits, in seconds of being signed in to the server while the message cache could
// be written (R9). KeyStoreSync.seen has what is needed to know that without a time per item.
MESSAGE_SYNC_GIVE_UP_SECONDS :: 24 * 60 * 60
MESSAGE_SYNC_NOTE_SECONDS :: 60 * 60

// Notes that everything in the conversation up to readTo was there when nowSeconds were counted, at
// most once an hour, so that giving up may come up to an hour late and never early. Returns whether
// it noted anything.
messageSyncNoteSeen :: proc(
	seen: ^[dynamic]KeyStoreSeen,
	kind: MessageCacheConversationKind,
	id, readTo: int,
	nowSeconds: i64,
) -> bool {
	for index := len(seen) - 1; index >= 0; index -= 1 {
		note := seen[index]
		if note.kind == kind && note.id == id {
			if note.changeID >= readTo ||
			   nowSeconds - note.atSeconds < MESSAGE_SYNC_NOTE_SECONDS {
				return false
			}
			break
		}
	}
	append(seen, KeyStoreSeen{kind, id, readTo, nowSeconds})
	return true
}

// The number up to which everything in the conversation was there long enough ago; 0 for none.
// Notes that say less than that one are dropped.
messageSyncGiveUpTo :: proc(
	seen: ^[dynamic]KeyStoreSeen,
	kind: MessageCacheConversationKind,
	id: int,
	nowSeconds: i64,
) -> (
	changeID: int,
) {
	for index := len(seen) - 1; index >= 0; index -= 1 {
		note := seen[index]
		if note.kind != kind ||
		   note.id != id ||
		   nowSeconds - note.atSeconds < MESSAGE_SYNC_GIVE_UP_SECONDS {
			continue
		}
		if changeID == 0 {
			changeID = note.changeID
		} else {
			ordered_remove(seen, index)
		}
	}
	return
}

// Forgets the conversation's notes. Returns whether there were any.
messageSyncForgetSeen :: proc(
	seen: ^[dynamic]KeyStoreSeen,
	kind: MessageCacheConversationKind,
	id: int,
) -> (
	changed: bool,
) {
	for index := len(seen) - 1; index >= 0; index -= 1 {
		if seen[index].kind == kind && seen[index].id == id {
			ordered_remove(seen, index)
			changed = true
		}
	}
	return
}

// ── Items ────────────────────────────────────────────────────────

// Whether an answer's items are what the question asked for: ascending numbers in (after, upTo],
// each with what its kind has.
messageSyncItemsAreValid :: proc(items: []common.SyncedItem, after, upTo: int) -> bool {
	previous := after
	for item in items {
		if item.changeId <= previous || item.messageId <= 0 || item.senderId <= 0 {
			return false
		}
		previous = item.changeId
		switch item.kind {
		case .Message:
			if len(item.sealed) == 0 {
				return false
			}
		case .Edit:
			if len(item.edit.sealed) == 0 {
				return false
			}
		case .Tombstone:
		case .None:
			return false
		case:
			return false
		}
	}
	return previous <= upTo
}

messageSyncItemClone :: proc(item: common.SyncedItem) -> (clone: common.SyncedItem) {
	clone = item
	clone.timestamp = strings.clone(item.timestamp)
	clone.sealed = slice.clone(item.sealed)
	clone.ownWrap = slice.clone(item.ownWrap)
	clone.edit = common.MessageEdit_clone(item.edit)
	clone.deletion = common.MessageDeletion_clone(item.deletion)
	return
}
