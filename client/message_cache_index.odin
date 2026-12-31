package client

import "../common"
import "core:slice"

// What the client knows in memory about one conversation's cache file (message_cache_file.odin):
// where each message's record is, which chain position it had, and what was removed. It holds no
// text and no message key.
//
// The index is built only by MessageCacheIndex_addMessage and MessageCacheIndex_applyRemoval, in
// the order of the file's records, both when a file is read and when records were appended to it.
// So it is the same after a restart.

// Client message IDs are unique per sender (the signature covers both).
MessageCacheMessageRef :: struct {
	senderUserID:    int,
	clientMessageID: common.ClientMessageID,
}

// A place in a sender chain, which the server gives out once.
MessageCachePosition :: struct {
	senderUserID: int,
	header:       common.RoomMessageHeader,
}

MessageCacheEntryStatus :: enum u8 {
	Live,
	// The server says it is gone (a tombstone the author did not sign, or not listed any more):
	// not shown, erased MESSAGE_CACHE_HOLD_US after learnedAtUS.
	Hidden,
	Erased, // Only the IDs are left, for the replay check
}

// One message or edit.
MessageCacheEntry :: struct {
	ref:             MessageCacheMessageRef,
	original:        common.ClientMessageID, // Edits: the message
	messageID:       int,
	timeUS:          i64,
	// Its record in the file. bodyLength is 0 when there is none (any more).
	offset:          i64,
	bodyLength:      int,
	sequence:        u64,
	// False without a record, and for one that did not read when it was wanted.
	hasRecord:       bool,
	// False for evidence of a kind only a newer build knows.
	readable:        bool,
	isEdit:          bool,
	status:          MessageCacheEntryStatus,
	// Messages, while not Live: the Removed record that counts.
	removedBy:       MessageCacheRemover,
	learnedAtUS:     i64,
	removalSequence: u64,
	// Which append of this run put it here (MessageCacheConversation.serial); 0 for what the
	// file held when it was read. It tells whether a history page was asked for afterwards.
	serial:          u64,
}

// A record of a message or edit that has a newer one: its own did not read when it was wanted, and
// the message was taken again, or it was marked (MessageCacheConversation_mark). Nobody looks at it
// any more, but it holds the same text, so a delete erases it too. A rewrite leaves it out.
MessageCacheOlderRecord :: struct {
	ref:        MessageCacheMessageRef,
	sequence:   u64,
	offset:     i64,
	bodyLength: int,
}

MessageCacheIndex :: struct {
	entries:    [dynamic]MessageCacheEntry,
	older:      [dynamic]MessageCacheOlderRecord,
	byRef:      map[MessageCacheMessageRef]u32,
	byPosition: map[MessageCachePosition]u32,
}

MessageCacheIndex_deinit :: proc(index: ^MessageCacheIndex) {
	delete(index.entries)
	delete(index.older)
	delete(index.byRef)
	delete(index.byPosition)
	index^ = {}
}

// Valid until the next entry is added.
MessageCacheIndex_find :: proc(
	index: ^MessageCacheIndex,
	ref: MessageCacheMessageRef,
) -> ^MessageCacheEntry {
	if number, found := index.byRef[ref]; found {
		return &index.entries[number]
	}
	return nil
}

@(private = "file")
MessageCacheIndex_findOrAdd :: proc(
	index: ^MessageCacheIndex,
	ref: MessageCacheMessageRef,
) -> (
	entry: ^MessageCacheEntry,
	added: bool,
) {
	if existing := MessageCacheIndex_find(index, ref); existing != nil {
		return existing, false
	}
	index.byRef[ref] = u32(len(index.entries))
	append(&index.entries, MessageCacheEntry{ref = ref})
	return &index.entries[len(index.entries) - 1], true
}

// Whether another message of the sender is at the same place in the same chain.
MessageCacheIndex_positionTaken :: proc(
	index: ^MessageCacheIndex,
	ref: MessageCacheMessageRef,
	header: common.RoomMessageHeader,
) -> bool {
	number, found := index.byPosition[{ref.senderUserID, header}]
	return found && index.entries[number].ref.clientMessageID != ref.clientMessageID
}

// Notes the record of a message or an edit at offset; position is a sealed room message's place
// in its sender's chain. superseded is true when an older record of the same message is in the
// file (MessageCacheOlderRecord).
MessageCacheIndex_addMessage :: proc(
	index: ^MessageCacheIndex,
	message: MessageCacheMessage,
	position: Maybe(common.RoomMessageHeader),
	readable: bool,
	offset: i64,
	bodyLength: int,
	sequence: u64,
	serial: u64,
) -> (
	superseded: bool,
) {
	ref := MessageCacheMessageRef{message.senderUserID, message.clientMessageID}
	entry, _ := MessageCacheIndex_findOrAdd(index, ref)
	superseded = entry.hasRecord
	if entry.bodyLength > 0 {
		append(
			&index.older,
			MessageCacheOlderRecord{ref, entry.sequence, entry.offset, entry.bodyLength},
		)
	}
	entry^ = {
		ref        = ref,
		original   = message.originalClientMessageID,
		messageID  = message.messageID,
		timeUS     = message.timeUS,
		offset     = offset,
		bodyLength = bodyLength,
		sequence   = sequence,
		hasRecord  = true,
		readable   = readable,
		isEdit     = message.isEdit,
		serial     = serial,
	}
	if header, hasHeader := position.?; hasHeader {
		place := MessageCachePosition{ref.senderUserID, header}
		if _, taken := index.byPosition[place]; !taken {
			index.byPosition[place] = index.byRef[ref]
		}
	}
	return
}

MessageCacheIndex_applyRemoval :: proc(
	index: ^MessageCacheIndex,
	removal: MessageCacheRemoval,
	sequence: u64,
) {
	ref := MessageCacheMessageRef{removal.senderUserID, removal.clientMessageID}
	if removal.who == .Relisted {
		if entry := MessageCacheIndex_find(index, ref); entry != nil && entry.status == .Hidden {
			entry.status = .Live
			entry.removedBy = {}
			entry.learnedAtUS = 0
		}
		return
	}
	entry, added := MessageCacheIndex_findOrAdd(index, ref)
	if added {
		entry.messageID = removal.messageID
	}
	entry.removedBy = removal.who
	entry.learnedAtUS = removal.learnedAtUS
	entry.removalSequence = sequence
	if len(removal.erasedSequences) == 0 && entry.bodyLength > 0 {
		entry.status = .Hidden
		return
	}
	#reverse for older, number in index.older {
		if slice.contains(removal.erasedSequences, older.sequence) {
			unordered_remove(&index.older, number)
		}
	}
	entry.status = .Erased
	entry.hasRecord = false
	entry.bodyLength = 0
	for editID in removal.editIDs {
		edit, _ := MessageCacheIndex_findOrAdd(index, {removal.senderUserID, editID})
		edit.isEdit = true
		edit.original = removal.clientMessageID
		edit.status = .Erased
		edit.hasRecord = false
		edit.bodyLength = 0
	}
}

MessageCacheCounts :: struct {
	messages: int, // Live
	edits:    int, // Live
	hidden:   int,
	erased:   int, // Messages
}

MessageCacheIndex_counts :: proc(index: MessageCacheIndex) -> (counts: MessageCacheCounts) {
	for entry in index.entries {
		switch {
		case entry.status == .Hidden:
			counts.hidden += 1
		case entry.status == .Live && entry.isEdit:
			counts.edits += 1
		case entry.status == .Live:
			counts.messages += 1
		case entry.status == .Erased && !entry.isEdit:
			counts.erased += 1
		}
	}
	return
}
