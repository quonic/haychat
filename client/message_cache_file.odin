package client

import "../common"
import "core:bytes"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// One conversation's cache file (#85, docs/plan/2026-12-24-forward-secrecy.md 4.3 to 4.6; the
// layouts are message_cache_format.odin's): reading it, appending to it, erasing from it, writing
// it anew. Every procedure here runs on the cache worker's thread (message_cache_worker.odin),
// except the lookups at the end, which the UI thread makes.
//
// The file may one day hold the only copy of these messages, so:
//
// - Only two things are ever cut off or overwritten: an append that a crash left unfinished, whose
//   record cannot be complete, and a record a Removed record names as erased.
// - A part that does not read as records costs what is in it and nothing else: reading goes on at
//   the next record that opens. The rest is written into a new file, and the part is kept beside
//   it for a week, in <name>.<file ID>.damaged.
// - A new file replaces the old one only after it was read back and holds the same messages.
// - A file that is not this profile's, or not this conversation's, is moved aside for a week
//   (<name>.unreadable-1). One a newer client wrote is left alone and not used.
//
// Those copies may hold what somebody deletes later, and nobody can look into them for it. So a
// delete whose author's signature was verified takes the .damaged ones at once, and each goes a
// week after it was made (MESSAGE_CACHE_HOLD_US, messageCacheExpireCopies in
// message_cache_worker.odin). A live notice about a message that neither the file nor the screen
// has names no client message ID, so its signature cannot be verified: the copies then go with the
// next history page that lists the tombstone, or after their week.
//
// Locking: only the worker changes a conversation. It does so with mutex held, and reads without
// it; the UI thread reads with it held. The worker never holds it during a write or an fsync.

MESSAGE_CACHE_DIR_NAME :: "cache"
MESSAGE_CACHE_FILE_SUFFIX :: ".hcmsgs"
MESSAGE_CACHE_DAMAGED_SUFFIX :: ".damaged"
// How much of the damaged file's ID is in the copy's name.
@(private = "file")
MESSAGE_CACHE_DAMAGED_ID_BYTES :: 4
MESSAGE_CACHE_UNREADABLE_SUFFIX :: ".unreadable-"
// How long a message only the server says is gone stays in the file (design D8), hidden. Also a
// room the account is no longer in, and what did not read.
MESSAGE_CACHE_HOLD_US :: 7 * 24 * 60 * 60 * 1_000_000
// A file is written anew when more than a quarter of it, and at least this, was erased.
MESSAGE_CACHE_REWRITE_MIN_BYTES :: 1024 * 1024
// The largest record a reader takes: far above any message and any cursor.
MESSAGE_CACHE_RECORD_MAX_BYTES :: 16 * 1024 * 1024
@(private = "file")
MESSAGE_CACHE_WINDOW_BYTES :: 1024 * 1024
// What the search for the next record may spend on frames that do not open: this and 16 times
// the file, once for frames up to MESSAGE_CACHE_SEARCH_SMALL_BYTES and once for larger ones.
// Damage leaves a few of them. A file made of nothing but frames with false lengths would keep
// the worker busy for days.
@(private = "file")
MESSAGE_CACHE_SEARCH_BYTES :: 64 * 1024 * 1024
@(private = "file")
MESSAGE_CACHE_SEARCH_SMALL_BYTES :: 64 * 1024
// The most edits one Removed record names; the server allows 100 per message.
@(private = "file")
MESSAGE_CACHE_ERASE_EDITS_MAX :: 1000
// The most older records of the message and its edits (MessageCacheOlderRecord) it names.
@(private = "file")
MESSAGE_CACHE_ERASE_OLDER_MAX :: 1000

MessageCacheKey :: struct {
	serverKey: common.IdentityPublicKeyBytes,
	kind:      MessageCacheConversationKind,
	id:        int, // The room, or the peer's user ID
}

MessageCacheState :: enum u8 {
	Loading, // Asked for; the worker has not read the file yet
	Ready,
	// Not used in this run: a newer client's file, no storage key, or a disk that does not read
	Unavailable,
}

// What was wrong with a file when it was read.
MessageCacheDamage :: bit_set[MessageCacheDamageKind;u8]
MessageCacheDamageKind :: enum u8 {
	Short, // It ends before what the key store says was on the disk
	OtherFile, // Not the file the key store names, nor one rewritten from it
	Records, // Parts of it do not read as records
	Unreadable, // The whole file did not open and was moved aside
	Missing, // The key store names a file, and there is none
}

// What the key store says of the file (KeyStoreCacheFile).
MessageCacheExpected :: struct {
	known:        bool,
	fileID:       MessageCacheFileID,
	lastSequence: u64,
}

@(private = "file")
MessageCachePendingRecord :: struct {
	kind:       MessageCacheRecordKind,
	sequence:   u64,
	offset:     i64,
	bodyLength: int,
	message:    MessageCacheMessage, // Without its key and its evidence
	position:   Maybe(common.RoomMessageHeader),
	removal:    MessageCacheRemoval, // Its lists are owned
	cursor:     MessageCacheCursor, // Its list is owned
}

// A message that was erased while the disk did not take its Removed record.
@(private = "file")
MessageCacheOwedRemoval :: struct {
	removal: MessageCacheRemoval, // Its lists are owned
	places:  []MessageCachePlace, // Owned: what could not be overwritten either
}

MessageCacheConversation :: struct {
	mutex:           sync.Mutex,
	key:             MessageCacheKey,
	accountUserID:   int,
	path:            string, // Owned
	state:           MessageCacheState,
	// Whether there was a file when the conversation was first asked for: a message that does
	// not open waits for it to be read (message_cache_state.odin).
	hadFile:         bool,
	expected:        MessageCacheExpected,
	damage:          MessageCacheDamage,
	// nil until there is a file.
	handle:          ^os.File,
	header:          MessageCacheHeader,
	fileKey:         MessageCacheFileKey,
	end:             i64, // Where the next record goes
	nextSequence:    u64,
	erasedBytes:     i64,
	index:           MessageCacheIndex,
	// The disk did not read all of it: what did can be shown, and nothing is written.
	readOnly:        bool,
	// The key store was told of the file, by its ID (message_cache_worker.odin). Before that it
	// names the one this was rewritten from.
	isReported:      bool,
	// There may be a .damaged copy beside the file.
	hasDamaged:      bool,
	// What reading the file spent on frames that did not open (messageCacheNextRecord), for tests.
	searchedBytes:   i64,
	// Appends of this run, counted for MessageCacheEntry.serial.
	serial:          u64,
	// How often its file was deleted in this run: messages that somebody is still adding
	// (message_cache_import.odin) must not come after that.
	deletions:       u64,
	// How far the file is complete, by its last cursor record: flushed, with everything it covers.
	// Zero without one. Its list is owned.
	cursor:          MessageCacheCursor,
	// The size of that record, which the next one makes useless.
	cursorBytes:     i64,
	// How often in this run something that was to be written was not, or the file was deleted. A
	// cursor counts only when it was made knowing of all of them (MessageCacheCursorChange).
	losses:          u64,
	// A cursor that was asked for is not in the file (MessageCacheWorker says so and clears it).
	cursorRefused:   bool,
	// Sealed records that are not in the file yet: messages and edits, or deletes of messages the
	// file does not have, but never both (MessageCacheConversation_collectsDeletes).
	pending:         [dynamic]u8,
	pendingRecords:  [dynamic]MessageCachePendingRecord,
	pendingRefs:     map[MessageCacheMessageRef]bool,
	pendingPlaces:   map[MessageCachePosition]bool,
	// Written with the next flush that works.
	owedRemovals:    [dynamic]MessageCacheOwedRemoval,
	// Set whenever the file ID or the last sequence changed since the last report to the key
	// store (message_cache_worker.odin).
	reportDue:       bool,
}

// joinPath with the platform's separator.
messageCacheJoinPath :: proc(dir, name: string, allocator := context.allocator) -> string {
	separator := "\\" when ODIN_OS == .Windows else "/"
	return strings.concatenate({dir, separator, name}, allocator)
}

messageCacheFileName :: proc(
	kind: MessageCacheConversationKind,
	id: int,
	allocator := context.allocator,
) -> string {
	letter := kind == .Room ? "r" : "d"
	return fmt.aprintf("%s%d%s", letter, id, MESSAGE_CACHE_FILE_SUFFIX, allocator = allocator)
}

// The conversation a file name belongs to: a cache file's own name, or that followed by what this
// module appends to it (damaged and unreadable copies). False for anything else.
messageCacheParseFileName :: proc(
	name: string,
) -> (
	kind: MessageCacheConversationKind,
	id: int,
	isCopy: bool,
	ok: bool,
) {
	suffix := strings.index(name, MESSAGE_CACHE_FILE_SUFFIX)
	if suffix < 2 {
		return
	}
	switch name[0] {
	case 'r':
		kind = .Room
	case 'd':
		kind = .Direct
	case:
		return
	}
	digits := name[1:suffix]
	if len(digits) > 18 || digits[0] == '0' {
		return
	}
	for character in transmute([]u8)digits {
		if character < '0' || character > '9' {
			return
		}
		id = id * 10 + int(character - '0')
	}
	rest := name[suffix + len(MESSAGE_CACHE_FILE_SUFFIX):]
	if len(rest) == 0 {
		return kind, id, false, true
	}
	isCopy = messageCacheIsDamagedSuffix(rest)
	if number := strings.trim_prefix(rest, MESSAGE_CACHE_UNREADABLE_SUFFIX);
	   len(number) < len(rest) {
		isCopy = len(number) > 0 && strings.trim_left(number, "0123456789") == ""
	}
	return kind, id, isCopy, isCopy
}

// Whether suffix is what messageCacheSaveDamaged adds to a file's name: strict, because these
// files are deleted, and a copy somebody made is not one of them.
@(private = "file")
messageCacheIsDamagedSuffix :: proc(suffix: string) -> bool {
	fileID := strings.trim_suffix(suffix, MESSAGE_CACHE_DAMAGED_SUFFIX)
	return(
		len(fileID) == 1 + 2 * MESSAGE_CACHE_DAMAGED_ID_BYTES &&
		len(fileID) < len(suffix) &&
		fileID[0] == '.' &&
		strings.trim_left(fileID[1:], "0123456789abcdef") == "" \
	)
}

// Frees everything but the conversation itself. Erases nothing.
MessageCacheConversation_reset :: proc(conversation: ^MessageCacheConversation) {
	if conversation.handle != nil {
		os.close(conversation.handle)
		conversation.handle = nil
	}
	MessageCacheIndex_deinit(&conversation.index)
	MessageCacheConversation_dropPending(conversation)
	delete(conversation.pending)
	conversation.pending = nil
	delete(conversation.pendingRecords)
	conversation.pendingRecords = nil
	delete(conversation.pendingRefs)
	conversation.pendingRefs = nil
	delete(conversation.pendingPlaces)
	conversation.pendingPlaces = nil
	MessageCacheConversation_dropOwed(conversation)
	delete(conversation.owedRemovals)
	conversation.owedRemovals = nil
	crypto.zero_explicit(&conversation.fileKey, size_of(conversation.fileKey))
	MessageCacheConversation_takeCursor(conversation, {}, 0)
	conversation.header = {}
	conversation.end = 0
	conversation.nextSequence = 0
	conversation.erasedBytes = 0
	conversation.isReported = false
	conversation.hasDamaged = false
	conversation.reportDue = false
}

@(private = "file")
MessageCacheConversation_dropPending :: proc(conversation: ^MessageCacheConversation) {
	clear(&conversation.pending)
	for &record in conversation.pendingRecords {
		delete(record.removal.editIDs)
		delete(record.removal.erasedSequences)
		delete(record.cursor.leftBehind)
	}
	clear(&conversation.pendingRecords)
	clear(&conversation.pendingRefs)
	clear(&conversation.pendingPlaces)
}

@(private = "file")
MessageCacheConversation_dropOwed :: proc(conversation: ^MessageCacheConversation) {
	for owed in conversation.owedRemovals {
		delete(owed.removal.editIDs)
		delete(owed.removal.erasedSequences)
		delete(owed.places)
	}
	clear(&conversation.owedRemovals)
}

// Takes cursor, with its list, in place of the one there was. bytes is its record's size.
@(private = "file")
MessageCacheConversation_takeCursor :: proc(
	conversation: ^MessageCacheConversation,
	cursor: MessageCacheCursor,
	bytes: i64,
) {
	delete(conversation.cursor.leftBehind)
	conversation.cursor = cursor
	conversation.cursorBytes = bytes
}

// ── Reading a file ───────────────────────────────────────────────

// Reads a file through a window that moves forward.
@(private = "file")
MessageCacheReader :: struct {
	handle: ^os.File,
	size:   i64,
	buffer: [dynamic]u8,
	start:  i64, // The buffer's place in the file
	failed: bool,
}

// count bytes of the file at offset, or as many as there are. Valid until the next call.
@(private = "file")
MessageCacheReader_bytes :: proc(reader: ^MessageCacheReader, offset: i64, count: int) -> []u8 {
	count := int(min(i64(count), reader.size - offset))
	if count <= 0 {
		return nil
	}
	if offset < reader.start || offset + i64(count) > reader.start + i64(len(reader.buffer)) {
		window := int(min(i64(max(count, MESSAGE_CACHE_WINDOW_BYTES)), reader.size - offset))
		resize(&reader.buffer, window)
		reader.start = offset
		if read, err := os.read_full_at(reader.handle, reader.buffer[:], offset);
		   read != window {
			_ = err
			reader.failed = true
			slice.zero(reader.buffer[read:])
		}
	}
	return reader.buffer[int(offset - reader.start):][:count]
}

// The file from offset on, as far as it was read, and at least count bytes unless it ends.
@(private = "file")
MessageCacheReader_ahead :: proc(reader: ^MessageCacheReader, offset: i64, count: int) -> []u8 {
	if len(MessageCacheReader_bytes(reader, offset, count)) == 0 {
		return nil
	}
	return reader.buffer[int(offset - reader.start):]
}

// A part of a file that did not open as a record.
@(private = "file")
MessageCacheSpan :: struct {
	offset:   i64,
	end:      i64,
	// It has a whole record's frame, with the sequence that was due here.
	framed:   bool,
	sequence: u64,
	zeroed:   bool,
}

// A record's place, for what is still to be erased.
@(private = "file")
MessageCachePlace :: struct {
	offset:     i64,
	bodyLength: int,
}

@(private = "file")
MessageCacheScan :: struct {
	header:       MessageCacheHeader,
	fileKey:      MessageCacheFileKey,
	index:        MessageCacheIndex,
	spans:        [dynamic]MessageCacheSpan,
	erased:       map[u64]bool, // Sequences the Removed records name
	unerased:     [dynamic]MessageCachePlace, // Named as erased, and still readable or half so
	// The cursor records, and where the first thing is missing: only one before that counts.
	cursors:      [dynamic]MessageCachePlace,
	damagedFrom:  Maybe(i64),
	cursor:       MessageCacheCursor, // The one that counts, by its last record; owned
	cursorBytes:  i64,
	erasedBytes:  i64,
	end:          i64, // Where the file's records end; what follows is an unfinished append
	nextSequence: u64,
	superseded:   bool,
	damaged:      bool, // Something is missing or does not open
	failed:       bool, // The disk did not read
	// What the search for the next record spent on frames that did not open, small and large.
	searched:     [2]i64,
	// Called for each record that opens, before the index takes it.
	visit:        proc(scan: ^MessageCacheScan, record: MessageCacheRecordHeader, body: []u8),
	visitor:      rawptr,
}

@(private = "file")
MessageCacheScan_deinit :: proc(scan: ^MessageCacheScan) {
	MessageCacheIndex_deinit(&scan.index)
	delete(scan.spans)
	delete(scan.erased)
	delete(scan.unerased)
	delete(scan.cursors)
	delete(scan.cursor.leftBehind)
	crypto.zero_explicit(&scan.fileKey, size_of(scan.fileKey))
	scan^ = {}
}

// Something is missing at offset, or does not open there.
@(private = "file")
messageCacheScanDamaged :: proc(scan: ^MessageCacheScan, offset: i64) {
	scan.damaged = true
	scan.damagedFrom = min(offset, scan.damagedFrom.? or_else offset)
}

// Reads every record of the file in handle, whose header scan has.
@(private = "file")
messageCacheScanFile :: proc(scan: ^MessageCacheScan, handle: ^os.File, size: i64) {
	reader := MessageCacheReader {
		handle = handle,
		size   = size,
	}
	defer delete(reader.buffer)
	opened: [dynamic]u8
	defer {
		crypto.zero_explicit(raw_data(opened), len(opened))
		delete(opened)
	}
	offset := i64(MESSAGE_CACHE_HEADER_SIZE)
	scan.end = size
	for offset < size {
		record, bodyLength, body, ok := messageCacheRecordAt(scan, &reader, offset, &opened)
		next := offset + i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + bodyLength)
		if ok {
			if record.sequence < scan.nextSequence {
				// A copy of an earlier part of the file.
				messageCacheScanDamaged(scan, offset)
			} else {
				if record.sequence > scan.nextSequence {
					messageCacheScanDamaged(scan, offset)
				}
				scan.nextSequence = record.sequence + 1
				if scan.visit != nil {
					scan.visit(scan, record, body)
				}
				messageCacheScanTake(scan, record, body, offset)
			}
			offset = next
			continue
		}
		if bodyLength > 0 && (next == size || messageCacheMagicAt(&reader, next)) {
			whole := MessageCacheReader_bytes(&reader, offset, int(next - offset))
			span := MessageCacheSpan {
				offset = offset,
				end    = next,
				framed = record.sequence == scan.nextSequence,
				zeroed = messageCacheRecordIsZeroed(whole),
			}
			// Nothing vouches for the sequence of a record that does not open.
			if span.framed {
				span.sequence = record.sequence
				scan.nextSequence += 1
			}
			append(&scan.spans, span)
			offset = next
			continue
		}
		next = messageCacheNextRecord(scan, &reader, offset + 1, &opened)
		if next == size && messageCacheTailIsUnfinished(&reader, offset) {
			scan.end = offset
			break
		}
		append(&scan.spans, MessageCacheSpan{offset = offset, end = next})
		offset = next
	}

	// What the Removed records name as erased is no damage; anything else is.
	for span in scan.spans {
		if !span.framed || !scan.erased[span.sequence] {
			messageCacheScanDamaged(scan, span.offset)
			continue
		}
		scan.erasedBytes += span.end - span.offset
		if !span.zeroed {
			append(
				&scan.unerased,
				MessageCachePlace {
					span.offset,
					int(span.end - span.offset) - MESSAGE_CACHE_RECORD_HEADER_SIZE,
				},
			)
		}
	}
	messageCacheScanCursor(scan, &reader, &opened)
	scan.failed = reader.failed
}

// Reads the last cursor record that nothing is missing before and that was written for this file.
// What comes after a damaged part says that the file is complete up to a number, and it is not
// (design 4.4).
@(private = "file")
messageCacheScanCursor :: proc(
	scan: ^MessageCacheScan,
	reader: ^MessageCacheReader,
	opened: ^[dynamic]u8,
) {
	damagedFrom := scan.damagedFrom.? or_else max(i64)
	for index := len(scan.cursors) - 1; index >= 0; index -= 1 {
		place := scan.cursors[index]
		size := i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + place.bodyLength)
		if scan.cursorBytes != 0 || place.offset >= damagedFrom {
			scan.erasedBytes += size
			continue
		}
		_, _, body, ok := messageCacheRecordAt(scan, reader, place.offset, opened)
		cursor, readable := messageCacheReadCursorBody(
			body,
			scan.header.fileID,
			context.allocator,
		)
		if !ok || !readable {
			delete(cursor.leftBehind)
			scan.erasedBytes += size
			continue
		}
		scan.cursor = cursor
		scan.cursorBytes = size
	}
}

// The record at offset. bodyLength is above 0 when there is a whole record's frame, ok when it
// opened too; body is valid until the next call.
@(private = "file")
messageCacheRecordAt :: proc(
	scan: ^MessageCacheScan,
	reader: ^MessageCacheReader,
	offset: i64,
	opened: ^[dynamic]u8,
) -> (
	record: MessageCacheRecordHeader,
	bodyLength: int,
	body: []u8,
	ok: bool,
) {
	head := MessageCacheReader_bytes(reader, offset, MESSAGE_CACHE_RECORD_HEADER_SIZE)
	framed: bool
	record, framed = messageCacheReadRecordHeader(head)
	total := MESSAGE_CACHE_RECORD_HEADER_SIZE + record.bodyLength
	if !framed ||
	   record.bodyLength > MESSAGE_CACHE_RECORD_MAX_BYTES ||
	   i64(total) > reader.size - offset {
		return record, 0, nil, false
	}
	if len(opened) < record.bodyLength {
		resize(opened, record.bodyLength)
	}
	data := MessageCacheReader_bytes(reader, offset, total)
	body, ok = messageCacheOpenRecord(data, scan.fileKey, scan.header.fileID, opened[:])
	return record, record.bodyLength, body, ok
}

@(private = "file")
messageCacheMagicAt :: proc(reader: ^MessageCacheReader, offset: i64) -> bool {
	magic := MESSAGE_CACHE_RECORD_MAGIC
	return string(MessageCacheReader_bytes(reader, offset, len(magic))) == magic
}

// The first place from offset on where a record opens, or the end of the file. Nothing but a file
// somebody made for it uses up what the search may spend; it then loses the frames of that size.
@(private = "file")
messageCacheNextRecord :: proc(
	scan: ^MessageCacheScan,
	reader: ^MessageCacheReader,
	offset: i64,
	opened: ^[dynamic]u8,
) -> i64 {
	magic := MESSAGE_CACHE_RECORD_MAGIC
	offset := offset
	for reader.size - offset > MESSAGE_CACHE_RECORD_OVERHEAD {
		data := MessageCacheReader_ahead(reader, offset, MESSAGE_CACHE_RECORD_OVERHEAD)
		found := bytes.index(data, transmute([]u8)magic)
		if found < 0 {
			offset += i64(len(data) - len(magic) + 1)
			continue
		}
		offset += i64(found)
		if messageCacheMayTry(scan, reader, offset) {
			if _, _, _, ok := messageCacheRecordAt(scan, reader, offset, opened); ok {
				return offset
			}
		}
		offset += 1
	}
	return reader.size
}

// Whether the search may still try to open the frame at offset, which it is charged for.
@(private = "file")
messageCacheMayTry :: proc(
	scan: ^MessageCacheScan,
	reader: ^MessageCacheReader,
	offset: i64,
) -> bool {
	head := MessageCacheReader_bytes(reader, offset, MESSAGE_CACHE_RECORD_HEADER_SIZE)
	record, framed := messageCacheReadRecordHeader(head)
	if !framed ||
	   record.bodyLength > MESSAGE_CACHE_RECORD_MAX_BYTES ||
	   i64(record.bodyLength) > reader.size - offset {
		return false
	}
	spent := &scan.searched[int(record.bodyLength > MESSAGE_CACHE_SEARCH_SMALL_BYTES)]
	cost := i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + record.bodyLength)
	if spent^ + cost > messageCacheSearchLimit(reader.size) {
		return false
	}
	spent^ += cost
	return true
}

// What the search may spend on frames of either size in a file of size bytes.
messageCacheSearchLimit :: proc(size: i64) -> i64 {
	return MESSAGE_CACHE_SEARCH_BYTES + 16 * size
}

// Whether what is left from offset on is an append that a crash cut short: the beginning of a
// record that would go on past the end, or space the file system had set aside for it.
@(private = "file")
messageCacheTailIsUnfinished :: proc(reader: ^MessageCacheReader, offset: i64) -> bool {
	magic := MESSAGE_CACHE_RECORD_MAGIC
	head := MessageCacheReader_bytes(reader, offset, MESSAGE_CACHE_RECORD_HEADER_SIZE)
	start := min(len(head), len(magic))
	if string(head[:start]) == magic[:start] {
		record, framed := messageCacheReadRecordHeader(head)
		total := i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + record.bodyLength)
		return len(head) < MESSAGE_CACHE_RECORD_HEADER_SIZE ||
			(framed && total > reader.size - offset)
	}
	for position := offset; position < reader.size; position += MESSAGE_CACHE_WINDOW_BYTES {
		for value in MessageCacheReader_bytes(reader, position, MESSAGE_CACHE_WINDOW_BYTES) {
			if value != 0 {
				return false
			}
		}
	}
	return true
}

// Takes an opened record into the scan's index.
@(private = "file")
messageCacheScanTake :: proc(
	scan: ^MessageCacheScan,
	record: MessageCacheRecordHeader,
	body: []u8,
	offset: i64,
) {
	#partial switch MessageCacheRecordKind(record.kind) {
	case .Message, .Edit:
		message, readable := messageCacheReadMessageBody(
			body,
			MessageCacheRecordKind(record.kind) == .Edit,
		)
		defer crypto.zero_explicit(&message.messageKey, size_of(message.messageKey))
		if message.clientMessageID == {} {
			return // A newer build's
		}
		superseded := MessageCacheIndex_addMessage(
			&scan.index,
			message,
			readable ? messageCachePositionOf(message) : nil,
			readable,
			offset,
			record.bodyLength,
			record.sequence,
			0,
		)
		scan.superseded ||= superseded
	case .Removed:
		removal, readable := messageCacheReadRemovalBody(body)
		if !readable {
			return
		}
		for sequence in removal.erasedSequences {
			scan.erased[sequence] = true
		}
		// A crash between the Removed record and the erasing leaves records that still open.
		messageCacheScanNoteUnerased(scan, removal)
		entry := MessageCacheIndex_find(
			&scan.index,
			{removal.senderUserID, removal.clientMessageID},
		)
		if len(removal.erasedSequences) > 0 &&
		   entry != nil &&
		   entry.hasRecord &&
		   !scan.erased[entry.sequence] {
			// A second copy of an erased message, which only a rewrite gets rid of.
			scan.superseded = true
		}
		MessageCacheIndex_applyRemoval(&scan.index, removal, record.sequence)
	case .Cursor:
		append(&scan.cursors, MessageCachePlace{offset, record.bodyLength})
	}
}

// Collects the records a Removed record names that opened all the same.
@(private = "file")
messageCacheScanNoteUnerased :: proc(scan: ^MessageCacheScan, removal: MessageCacheRemoval) {
	note :: proc(scan: ^MessageCacheScan, ref: MessageCacheMessageRef) {
		entry := MessageCacheIndex_find(&scan.index, ref)
		if entry != nil && entry.hasRecord && scan.erased[entry.sequence] {
			append(&scan.unerased, MessageCachePlace{entry.offset, entry.bodyLength})
			scan.erasedBytes += i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + entry.bodyLength)
		}
	}
	if len(removal.erasedSequences) == 0 {
		return
	}
	note(scan, {removal.senderUserID, removal.clientMessageID})
	for editID in removal.editIDs {
		note(scan, {removal.senderUserID, editID})
	}
	for older in scan.index.older {
		if slice.contains(removal.erasedSequences, older.sequence) {
			append(&scan.unerased, MessageCachePlace{older.offset, older.bodyLength})
			scan.erasedBytes += i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + older.bodyLength)
		}
	}
}

// Where a sealed room message was in its sender's chain; nil for direct messages.
@(private = "file")
messageCachePositionOf :: proc(message: MessageCacheMessage) -> Maybe(common.RoomMessageHeader) {
	if messageCacheEvidenceIsDirect(message.evidenceKind) {
		return nil
	}
	sealed, err := common.decodeSealedRoomMessage(message.evidence)
	if err != .None {
		return nil
	}
	return sealed.header
}

// Opens the conversation's file, if there is one, and reads it. storageKey is nil when the profile
// has none, and then no file can be opened. Afterwards the conversation is Ready, with or without
// a file, or Unavailable; damage says what was wrong. What a crash left unfinished is finished
// here: an append is cut off, an erasure is done.
MessageCacheConversation_load :: proc(
	conversation: ^MessageCacheConversation,
	storageKey: Maybe(StorageKey),
	nowUS: i64,
) {
	finish :: proc(
		conversation: ^MessageCacheConversation,
		state: MessageCacheState,
		damage: MessageCacheDamage = {},
	) {
		sync.guard(&conversation.mutex)
		conversation.state = state
		conversation.damage = damage
		// A file the key store names and that is not there any more: say so.
		conversation.reportDue ||= damage != {}
	}

	conversation.hasDamaged = messageCacheDamagedCopies(conversation)
	handle, openErr := os.open(conversation.path, {.Read, .Write})
	if openErr == .Not_Exist {
		isMissing := conversation.expected.known && conversation.expected.fileID != {}
		finish(conversation, .Ready, isMissing ? {.Missing} : {})
		return
	}
	if openErr != nil {
		fmt.println("[Warning] A message cache file could not be opened:", openErr)
		finish(conversation, .Unavailable)
		return
	}
	size, sizeErr := os.file_size(handle)
	headerBytes: [MESSAGE_CACHE_HEADER_SIZE]u8
	headerLength := int(min(size, MESSAGE_CACHE_HEADER_SIZE))
	readCount, _ := os.read_full_at(handle, headerBytes[:headerLength], 0)
	if sizeErr != nil || readCount != headerLength {
		fmt.println("[Warning] A message cache file could not be read")
		os.close(handle)
		finish(conversation, .Unavailable)
		return
	}
	scan: MessageCacheScan
	defer MessageCacheScan_deinit(&scan)
	problem := MessageCacheHeaderProblem.WrongKey
	if key, hasKey := storageKey.?; hasKey {
		scan.header, scan.fileKey, problem = messageCacheDecodeHeader(
			headerBytes[:headerLength],
			key,
		)
	} else if _, _, other := messageCacheDecodeHeader(headerBytes[:headerLength], {});
	   other == .Newer {
		problem = .Newer
	}
	if problem == .Newer {
		fmt.println("[Info] A newer HayChat wrote a message cache file; it is left alone")
		os.close(handle)
		finish(conversation, .Unavailable)
		return
	}
	header := scan.header
	if problem != .None ||
	   header.conversation != conversation.key.kind ||
	   header.conversationID != conversation.key.id ||
	   header.accountUserID != conversation.accountUserID ||
	   header.serverKey != conversation.key.serverKey {
		os.close(handle)
		if !messageCacheMoveAside(conversation.path, nowUS) {
			finish(conversation, .Unavailable, {.Unreadable})
			return
		}
		finish(conversation, .Ready, {.Unreadable})
		return
	}

	messageCacheScanFile(&scan, handle, size)
	damage := messageCacheCompareExpected(conversation.expected, scan)
	if scan.damaged {
		damage += {.Records}
	}
	{
		sync.guard(&conversation.mutex)
		conversation.handle = handle
		conversation.header = scan.header
		conversation.fileKey = scan.fileKey
		conversation.end = scan.end
		conversation.nextSequence = scan.nextSequence
		conversation.erasedBytes = scan.erasedBytes
		MessageCacheConversation_takeCursor(conversation, scan.cursor, scan.cursorBytes)
		conversation.index = scan.index
		conversation.readOnly = scan.failed
		conversation.searchedBytes = scan.searched[0] + scan.searched[1]
		conversation.isReported =
			conversation.expected.known && conversation.expected.fileID == header.fileID
		conversation.state = .Ready
		conversation.damage = damage
		conversation.reportDue = true
	}
	scan.index = {}
	scan.cursor = {}
	if scan.failed {
		fmt.println("[Warning] A message cache file could only be read in part")
		return
	}
	if scan.end < size {
		if err := os.truncate(handle, scan.end); err != nil {
			fmt.println("[Warning] An unfinished append could not be cut off:", err)
		}
	}
	if len(scan.unerased) > 0 {
		messageCacheZero(conversation, scan.unerased[:])
	}
	key := storageKey.? or_else {}
	defer crypto.zero_explicit(&key, size_of(key))
	if (scan.damaged || scan.superseded) &&
	   (!scan.damaged || messageCacheSaveDamaged(conversation, scan.spans[:], nowUS)) {
		MessageCacheConversation_rewrite(conversation, key)
	}
	MessageCacheConversation_expire(conversation, nowUS)
	MessageCacheConversation_rewriteWhenDue(conversation, key)
}

@(private = "file")
messageCacheCompareExpected :: proc(
	expected: MessageCacheExpected,
	scan: MessageCacheScan,
) -> MessageCacheDamage {
	if !expected.known || expected.fileID == {} {
		return {}
	}
	if scan.header.fileID == expected.fileID {
		return scan.nextSequence <= expected.lastSequence ? {.Short} : {}
	}
	if scan.header.replacesFileID == expected.fileID &&
	   scan.header.replacesSequence >= expected.lastSequence {
		return {}
	}
	return {.OtherFile}
}

// Renames a file that is not this conversation's, or does not open, so that a new one can be
// started. Its hold begins now, not when it was last written: when that cannot be noted, it stays
// where it is.
@(private = "file")
messageCacheMoveAside :: proc(path: string, nowUS: i64) -> bool {
	if err := messageCacheStampCopy(path, nowUS); err != nil {
		fmt.println("[Warning] An unreadable message cache file could not be moved:", err)
		return false
	}
	for number in 1 ..< 1000 {
		aside := fmt.aprintf("%s%s%d", path, MESSAGE_CACHE_UNREADABLE_SUFFIX, number)
		defer delete(aside)
		if os.exists(aside) {
			continue
		}
		if err := os.rename(path, aside); err != nil {
			fmt.println("[Warning] An unreadable message cache file could not be moved:", err)
			return false
		}
		fmt.println("[Warning] A message cache file could not be opened and was moved to", aside)
		return true
	}
	return false
}

// Gives a copy the time at which it was made, from which its hold counts.
messageCacheStampCopy :: proc(path: string, nowUS: i64) -> os.Error {
	now := time.unix(0, nowUS * 1000)
	return os.change_times(path, now, now)
}

// Copies the parts of the file that did not open into a file of their own, behind the header with
// the key they were sealed with: what may still be of use to somebody. The rest is in the new
// file (MessageCacheConversation_rewrite), and what is erased there must not live on here.
@(private = "file")
messageCacheSaveDamaged :: proc(
	conversation: ^MessageCacheConversation,
	spans: []MessageCacheSpan,
	nowUS: i64,
) -> bool {
	data: [dynamic]u8
	defer delete(data)
	resize(&data, MESSAGE_CACHE_HEADER_SIZE)
	if count, _ := os.read_full_at(conversation.handle, data[:], 0); count != len(data) {
		return false
	}
	for span in spans {
		if span.zeroed {
			continue
		}
		start := len(data)
		resize(&data, start + int(span.end - span.offset))
		count, _ := os.read_full_at(conversation.handle, data[start:], span.offset)
		if count != len(data) - start {
			return false
		}
	}
	if len(data) == MESSAGE_CACHE_HEADER_SIZE {
		return true // Something is missing, and nothing is left of it
	}
	fileID := conversation.header.fileID
	hexID := common.encodeBytesToHex(fileID[:MESSAGE_CACHE_DAMAGED_ID_BYTES])
	defer delete(hexID)
	path := fmt.aprintf("%s.%s%s", conversation.path, hexID, MESSAGE_CACHE_DAMAGED_SUFFIX)
	defer delete(path)
	if err := writeFileAtomically(path, data[:], {.Flush}); err != nil {
		fmt.println("[Warning] The damaged part of a message cache file was not saved:", err)
		return false
	}
	_ = messageCacheStampCopy(path, nowUS) // It is new anyway
	conversation.hasDamaged = true
	fmt.println("[Warning] A message cache file was damaged; what did not open is in", path)
	return true
}

// Whether the conversation's file has .damaged copies, after deleting those that were made up to
// deleteUpToUS. One that could not be deleted is still there.
@(private = "file")
messageCacheDamagedCopies :: proc(
	conversation: ^MessageCacheConversation,
	deleteUpToUS := min(i64),
) -> (
	remains: bool,
) {
	directory := messageCacheDirectoryOf(conversation.path)
	name := conversation.path[min(len(directory) + 1, len(conversation.path)):]
	entries, readErr := os.read_all_directory_by_path(directory, context.allocator)
	if readErr != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	hasDeleted := false
	for entry in entries {
		suffix := strings.trim_prefix(entry.name, name)
		if len(suffix) == len(entry.name) || !messageCacheIsDamagedSuffix(suffix) {
			continue
		}
		if time.time_to_unix_nano(entry.modification_time) / 1000 > deleteUpToUS {
			remains = true
			continue
		}
		path := messageCacheJoinPath(directory, entry.name)
		defer delete(path)
		if err := os.remove(path); err != nil {
			fmt.println("[Warning] A damaged part could not be deleted yet:", err)
			remains = true
			continue
		}
		hasDeleted = true
	}
	if hasDeleted {
		_ = syncDirectory(directory)
	}
	return
}

// ── Appending ────────────────────────────────────────────────────

// Starts the conversation's file when there is none.
@(private = "file")
MessageCacheConversation_ensureFile :: proc(
	conversation: ^MessageCacheConversation,
	storageKey: StorageKey,
) -> os.Error {
	if conversation.handle != nil {
		return nil
	}
	header := MessageCacheHeader {
		conversation   = conversation.key.kind,
		accountUserID  = conversation.accountUserID,
		conversationID = conversation.key.id,
		serverKey      = conversation.key.serverKey,
	}
	fileKey: MessageCacheFileKey
	defer crypto.zero_explicit(&fileKey, size_of(fileKey))
	data := messageCacheNewHeader(&header, &fileKey, storageKey) or_return
	directory := messageCacheDirectoryOf(conversation.path)
	messageCacheMakeDirectory(directory) or_return
	writeFileAtomically(conversation.path, data[:], {.Flush}) or_return
	syncDirectory(directory) or_return
	handle := os.open(conversation.path, {.Read, .Write}) or_return
	sync.guard(&conversation.mutex)
	conversation.handle = handle
	conversation.header = header
	conversation.fileKey = fileKey
	conversation.end = MESSAGE_CACHE_HEADER_SIZE
	conversation.nextSequence = 0
	conversation.erasedBytes = 0
	conversation.isReported = false
	return nil
}

// A header with a new file ID and a new file key.
@(private = "file")
messageCacheNewHeader :: proc(
	header: ^MessageCacheHeader,
	fileKey: ^MessageCacheFileKey,
	storageKey: StorageKey,
) -> (
	data: [MESSAGE_CACHE_HEADER_SIZE]u8,
	err: os.Error,
) {
	nonce: MessageCacheNonce
	if !common.generateRandomBytes(header.fileID[:]) ||
	   !common.generateRandomBytes(fileKey[:]) ||
	   !common.generateRandomBytes(nonce[:]) {
		return {}, .Unsupported
	}
	return messageCacheEncodeHeader(header^, storageKey, fileKey^, nonce), nil
}

// path up to its last separator.
messageCacheDirectoryOf :: proc(path: string) -> string {
	separators := "/\\" when ODIN_OS == .Windows else "/"
	return path[:max(strings.last_index_any(path, separators), 0)]
}

// Makes the directory of one server's files, and the cache directory it is in, 0700.
@(private = "file")
messageCacheMakeDirectory :: proc(directory: string) -> os.Error {
	if os.exists(directory) {
		return nil
	}
	parent := messageCacheDirectoryOf(directory)
	if !os.exists(parent) {
		os.make_directory(parent, os.perm(0o700)) or_return
		syncDirectory(messageCacheDirectoryOf(parent)) or_return
	}
	os.make_directory(directory, os.perm(0o700)) or_return
	return syncDirectory(parent)
}

// Seals body into the records waiting for the next flush.
@(private = "file")
MessageCacheConversation_queue :: proc(
	conversation: ^MessageCacheConversation,
	kind: MessageCacheRecordKind,
	body: []u8,
	record: MessageCachePendingRecord,
) -> os.Error {
	nonce: MessageCacheNonce
	if !common.generateRandomBytes(nonce[:]) {
		return .Unsupported
	}
	record := record
	record.kind = kind
	record.sequence = conversation.nextSequence + u64(len(conversation.pendingRecords))
	record.offset = conversation.end + i64(len(conversation.pending))
	record.bodyLength = len(body) + MESSAGE_CACHE_RECORD_OVERHEAD - MESSAGE_CACHE_RECORD_HEADER_SIZE
	messageCacheAppendRecord(
		&conversation.pending,
		conversation.fileKey,
		conversation.header.fileID,
		record.sequence,
		u8(kind),
		body,
		nonce,
	)
	append(&conversation.pendingRecords, record)
	return nil
}

// Whether message has a place in the file: it is not there yet, was not deleted by its author, and
// repeats no other message's client message ID or chain position (a replay, which
// MessageCacheConversation_read tells the UI thread about).
@(private = "file")
MessageCacheConversation_wants :: proc(
	conversation: ^MessageCacheConversation,
	message: MessageCacheMessage,
	position: Maybe(common.RoomMessageHeader),
) -> bool {
	ref := MessageCacheMessageRef{message.senderUserID, message.clientMessageID}
	index := &conversation.index
	if conversation.pendingRefs[ref] {
		return false
	}
	if header, hasHeader := position.?;
	   hasHeader &&
	   (MessageCacheIndex_positionTaken(index, ref, header) ||
			   conversation.pendingPlaces[{ref.senderUserID, header}]) {
		return false
	}
	if message.isEdit {
		original := MessageCacheIndex_find(
			index,
			{message.senderUserID, message.originalClientMessageID},
		)
		if original != nil && original.status == .Erased {
			return false
		}
	}
	entry := MessageCacheIndex_find(index, ref)
	if entry == nil {
		return true
	}
	if entry.messageID != message.messageID || entry.isEdit != message.isEdit {
		return false
	}
	// Erased on the server's word, and now the server has it after all; or its record could not
	// be read any more.
	return !entry.hasRecord && entry.removedBy != .Author
}

MessageCacheAddable :: enum u8 {
	Lacking,
	Present,
	Removed, // Deleted here, hidden here, or an edit of such a message
}

// Whether a message from somewhere else, whose entry there is given, may be added to the file.
// Unlike for one the server lists (MessageCacheConversation_wants), what the server's word took
// away here stays away.
MessageCacheConversation_mayAdd :: proc(
	conversation: ^MessageCacheConversation,
	other: MessageCacheEntry,
) -> MessageCacheAddable {
	index := &conversation.index
	entry := MessageCacheIndex_find(index, other.ref)
	if entry != nil && entry.status != .Live {
		return .Removed
	}
	if other.isEdit {
		original := MessageCacheIndex_find(index, {other.ref.senderUserID, other.original})
		if original != nil && original.status != .Live {
			return .Removed
		}
	}
	return entry != nil && entry.hasRecord ? .Present : .Lacking
}

// Queues a verified message for the next flush. Nothing happens to one the file has already.
MessageCacheConversation_put :: proc(
	conversation: ^MessageCacheConversation,
	message: MessageCacheMessage,
	storageKey: StorageKey,
) -> os.Error {
	if MessageCacheConversation_owes(conversation) ||
	   MessageCacheConversation_collectsDeletes(conversation) {
		// First: a message the server lists again after all comes after its removal.
		MessageCacheConversation_flush(conversation) or_return
	}
	position := messageCachePositionOf(message)
	if conversation.state != .Ready ||
	   conversation.readOnly ||
	   !MessageCacheConversation_wants(conversation, message, position) {
		return nil
	}
	MessageCacheConversation_ensureFile(conversation, storageKey) or_return
	return MessageCacheConversation_queueMessage(conversation, message, position)
}

@(private = "file")
MessageCacheConversation_queueMessage :: proc(
	conversation: ^MessageCacheConversation,
	message: MessageCacheMessage,
	position: Maybe(common.RoomMessageHeader),
) -> os.Error {
	body: [dynamic]u8
	defer {
		crypto.zero_explicit(raw_data(body), len(body))
		delete(body)
	}
	// In one piece, so that growing leaves no copy of the key behind.
	reserve(&body, len(message.evidence) + 256)
	messageCacheAppendMessageBody(&body, message)
	record := MessageCachePendingRecord {
		message  = message,
		position = position,
	}
	record.message.messageKey = {}
	record.message.evidence = nil
	kind := MessageCacheRecordKind.Edit if message.isEdit else MessageCacheRecordKind.Message
	MessageCacheConversation_queue(conversation, kind, body[:], record) or_return
	conversation.pendingRefs[{message.senderUserID, message.clientMessageID}] = true
	if header, hasHeader := position.?; hasHeader {
		conversation.pendingPlaces[{message.senderUserID, header}] = true
	}
	return nil
}

// Marks messages and edits that this run put into the file: a removal of the device that signed
// them was heard of right after that (early_messages.odin). Each gets a second record, which counts
// instead of its first one (MessageCacheOlderRecord). What was in the file before stays as it is.
MessageCacheConversation_mark :: proc(
	conversation: ^MessageCacheConversation,
	refs: []MessageCacheMessageRef,
) -> os.Error {
	if conversation.state != .Ready || conversation.readOnly {
		return nil
	}
	hidden := make([dynamic]MessageCacheRemoval, context.temp_allocator)
	for ref in refs {
		entry := MessageCacheIndex_find(&conversation.index, ref)
		if entry == nil || entry.serial == 0 || !entry.hasRecord || !entry.readable {
			continue
		}
		found: MessageCacheFound
		defer MessageCacheFound_deinit(&found)
		if !messageCacheReadRecord(conversation, entry^, &found) ||
		   found.message.isMarked ||
		   !messageCacheEvidenceIsByDevice(found.message.evidenceKind) {
			continue
		}
		found.message.isMarked = true
		if entry.status == .Hidden {
			removal := MessageCacheRemoval {
				messageID       = entry.messageID,
				senderUserID    = ref.senderUserID,
				clientMessageID = ref.clientMessageID,
				who             = entry.removedBy,
				learnedAtUS     = entry.learnedAtUS,
			}
			append(&hidden, removal)
		}
		position := messageCachePositionOf(found.message)
		MessageCacheConversation_queueMessage(conversation, found.message, position) or_return
	}
	MessageCacheConversation_flush(conversation) or_return
	for removal in hidden {
		MessageCacheConversation_queueRemoval(conversation, removal) or_return
	}
	return MessageCacheConversation_flush(conversation)
}

// Queues a Removed record. The lists of removal are copied.
@(private = "file")
MessageCacheConversation_queueRemoval :: proc(
	conversation: ^MessageCacheConversation,
	removal: MessageCacheRemoval,
) -> os.Error {
	body: [dynamic]u8
	defer delete(body)
	messageCacheAppendRemovalBody(&body, removal)
	record := MessageCachePendingRecord {
		removal = removal,
	}
	record.removal.editIDs = slice.clone(removal.editIDs)
	record.removal.erasedSequences = slice.clone(removal.erasedSequences)
	err := MessageCacheConversation_queue(conversation, .Removed, body[:], record)
	if err != nil {
		delete(record.removal.editIDs)
		delete(record.removal.erasedSequences)
	}
	return err
}

// Writes what is queued with one write and one fsync, and only then takes it into the index. A
// failure leaves the file as it was and drops the records: the server still has the messages. Only
// the Removed records of erased messages are kept, for the next time (owedRemovals).
MessageCacheConversation_flush :: proc(conversation: ^MessageCacheConversation) -> os.Error {
	defer MessageCacheConversation_dropPending(conversation)
	for owed in conversation.owedRemovals {
		MessageCacheConversation_queueRemoval(conversation, owed.removal) or_return
	}
	if len(conversation.pendingRecords) == 0 {
		return nil
	}
	_, err := os.write_at(conversation.handle, conversation.pending[:], conversation.end)
	if err == nil {
		err = messageCacheSync(conversation.handle, conversation.path)
	}
	if err != nil {
		_ = os.truncate(conversation.handle, conversation.end)
		MessageCacheConversation_noteLoss(conversation)
		for record in conversation.pendingRecords {
			conversation.cursorRefused ||= record.kind == .Cursor
		}
		return err
	}
	MessageCacheConversation_takePending(conversation)
	for owed in conversation.owedRemovals {
		_ = messageCacheZero(conversation, owed.places)
	}
	MessageCacheConversation_dropOwed(conversation)
	return nil
}

// Something that was to be in the file is not. No cursor that was made without knowing this may be
// written any more: it would say that the file has it.
MessageCacheConversation_noteLoss :: proc(conversation: ^MessageCacheConversation) {
	sync.guard(&conversation.mutex)
	conversation.losses += 1
}

// Whether the records that wait are deletes of messages the file does not have. Such a delete waits
// for more of them, since a history page may list many; whatever else is done with the file writes
// them first.
@(private = "file")
MessageCacheConversation_collectsDeletes :: proc(conversation: ^MessageCacheConversation) -> bool {
	return len(conversation.pendingRecords) > 0 && conversation.pendingRecords[0].kind == .Removed
}

// Whether a Removed record is still to be written.
MessageCacheConversation_owes :: proc(conversation: ^MessageCacheConversation) -> bool {
	return len(conversation.owedRemovals) > 0
}

// What was queued is in the file now, and goes into the index.
@(private = "file")
MessageCacheConversation_takePending :: proc(conversation: ^MessageCacheConversation) {
	sync.guard(&conversation.mutex)
	conversation.serial += 1
	for &record in conversation.pendingRecords {
		#partial switch record.kind {
		case .Message, .Edit:
			MessageCacheIndex_addMessage(
				&conversation.index,
				record.message,
				record.position,
				true,
				record.offset,
				record.bodyLength,
				record.sequence,
				conversation.serial,
			)
		case .Removed:
			MessageCacheIndex_applyRemoval(&conversation.index, record.removal, record.sequence)
		case .Cursor:
			conversation.erasedBytes += conversation.cursorBytes
			MessageCacheConversation_takeCursor(
				conversation,
				record.cursor,
				i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + record.bodyLength),
			)
			record.cursor.leftBehind = nil // The conversation's now
		}
	}
	conversation.end += i64(len(conversation.pending))
	conversation.nextSequence += u64(len(conversation.pendingRecords))
	conversation.reportDue = true
}

// How far the file is complete, once everything that was queued before this is in it. losses is
// MessageCacheConversation.losses when what cursor covers began to be queued.
MessageCacheCursorChange :: struct {
	cursor: MessageCacheCursor,
	losses: u64,
}

// Queues a cursor record behind what waits for the next flush, in the same append. Its list is
// copied. False, and nothing is queued, when something was lost that the UI thread did not know of
// when it made the cursor, or when nothing can be written.
MessageCacheConversation_moveCursor :: proc(
	conversation: ^MessageCacheConversation,
	change: MessageCacheCursorChange,
	storageKey: StorageKey,
) -> (
	ok: bool,
	err: os.Error,
) {
	if conversation.state != .Ready ||
	   conversation.readOnly ||
	   change.losses != conversation.losses {
		return false, nil
	}
	MessageCacheConversation_ensureFile(conversation, storageKey) or_return
	body: [dynamic]u8
	defer delete(body)
	messageCacheAppendCursorBody(&body, change.cursor, conversation.header.fileID)
	record := MessageCachePendingRecord {
		cursor = change.cursor,
	}
	record.cursor.leftBehind = slice.clone(change.cursor.leftBehind)
	err = MessageCacheConversation_queue(conversation, .Cursor, body[:], record)
	if err != nil {
		delete(record.cursor.leftBehind)
	}
	return err == nil, err
}

@(private = "file")
messageCacheSync :: proc(handle: ^os.File, path: string) -> os.Error {
	when ODIN_TEST {
		if fileWriteTestHook != nil && fileWriteTestHook(.Flush, path) {
			return .Unsupported
		}
	}
	return os.sync(handle)
}

// ── Removing ─────────────────────────────────────────────────────

// What is known about a removal (MessageCacheConversation_remove).
MessageCacheRemove :: struct {
	senderUserID:    int,
	messageID:       int,
	// Zero when only the message ID is known: a live notice about a message that is not loaded.
	clientMessageID: common.ClientMessageID,
	signature:       common.SignatureBytes,
	// Whose signature it has to be to count as the author's (messageDeleteKey), if anybody's.
	signedBy:        Maybe(common.VerifyingKey),
}

// A tombstone, or a message deleted while the client watched. The author's signature erases at
// once; without one the server alone says so, and the message is hidden for
// MESSAGE_CACHE_HOLD_US (design D8). The signature is checked here, against the author's pin. One
// made with a key they have replaced counts as the server's word, also when the message itself was
// verified with that key: whoever got hold of the old key must not empty this file with it.
//
// An author's delete of a message the file does not have is noted as well, once, so that the
// message is not taken later, and the delete is known when the next history page lists it again.
// storageKey is for a file that has to be started for that; without it, and without a file,
// nothing is noted.
MessageCacheConversation_remove :: proc(
	conversation: ^MessageCacheConversation,
	remove: MessageCacheRemove,
	nowUS: i64,
	storageKey: Maybe(StorageKey) = nil,
) -> os.Error {
	if conversation.state != .Ready || conversation.readOnly {
		return nil
	}
	ref := MessageCacheMessageRef{remove.senderUserID, remove.clientMessageID}
	// The index has to know what is queued about this message. A disk that is full stops no
	// delete.
	flushErr: os.Error
	if !MessageCacheConversation_collectsDeletes(conversation) || conversation.pendingRefs[ref] {
		flushErr = MessageCacheConversation_flush(conversation)
	}
	entry := MessageCacheIndex_find(&conversation.index, ref)
	isNew := entry == nil && remove.clientMessageID != {}
	if entry == nil && !isNew {
		for &candidate in conversation.index.entries {
			if !candidate.isEdit &&
			   candidate.messageID == remove.messageID &&
			   candidate.ref.senderUserID == remove.senderUserID {
				entry = &candidate
				break
			}
		}
	}
	isKnown := entry != nil && !entry.isEdit && entry.messageID == remove.messageID
	if !isKnown && !isNew && !conversation.hasDamaged {
		return flushErr
	}
	byAuthor := messageCacheAuthorDeleted(conversation, entry != nil ? entry.ref : ref, remove)
	if byAuthor && conversation.hasDamaged {
		// What did not read may be what they delete, also when the file does not have the message:
		// that may be why. A delete that was carried out or noted here before, and is only listed
		// again, is no reason to drop a copy made since: the message was zeros by then, or never
		// taken. (Unless a crash came between its Removed record and the zeros and the same
		// record is the damaged one; that copy goes after its week.)
		isListedAgain := entry != nil && entry.removedBy == .Author
		conversation.hasDamaged = messageCacheDamagedCopies(
			conversation,
			isListedAgain ? entry.learnedAtUS : max(i64),
		)
	}
	if isNew && byAuthor {
		noteErr := MessageCacheConversation_noteDelete(conversation, remove, nowUS, storageKey)
		return flushErr != nil ? flushErr : noteErr
	}
	if !isKnown || entry.removedBy == .Author || (entry.status != .Live && !byAuthor) {
		return flushErr
	}
	removal := MessageCacheRemoval {
		messageID       = entry.messageID,
		senderUserID    = entry.ref.senderUserID,
		clientMessageID = entry.ref.clientMessageID,
		who             = byAuthor ? .Author : .Server,
		learnedAtUS     = nowUS,
		signature       = byAuthor ? remove.signature : {},
	}
	if byAuthor {
		return MessageCacheConversation_erase(conversation, removal)
	}
	MessageCacheConversation_queueRemoval(conversation, removal) or_return
	return MessageCacheConversation_flush(conversation)
}

// Queues the note that a message the file does not have was deleted by its author. When the disk
// does not take it, the next history page brings it again.
@(private = "file")
MessageCacheConversation_noteDelete :: proc(
	conversation: ^MessageCacheConversation,
	remove: MessageCacheRemove,
	nowUS: i64,
	storageKey: Maybe(StorageKey),
) -> os.Error {
	if conversation.handle == nil {
		key, hasKey := storageKey.?
		defer crypto.zero_explicit(&key, size_of(key))
		if !hasKey {
			return nil
		}
		MessageCacheConversation_ensureFile(conversation, key) or_return
	}
	removal := MessageCacheRemoval {
		messageID       = remove.messageID,
		senderUserID    = remove.senderUserID,
		clientMessageID = remove.clientMessageID,
		who             = .Author,
		learnedAtUS     = nowUS,
		signature       = remove.signature,
	}
	MessageCacheConversation_queueRemoval(conversation, removal) or_return
	conversation.pendingRefs[{remove.senderUserID, remove.clientMessageID}] = true
	return nil
}

// Whether the author of ref deleted it, as far as this client can tell.
@(private = "file")
messageCacheAuthorDeleted :: proc(
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
	remove: MessageCacheRemove,
) -> bool {
	signedBy, hasSigner := remove.signedBy.?
	if !hasSigner || remove.signature == {} || ref.clientMessageID == {} {
		return false
	}
	fields := common.MessageChangeFields {
		serverIdentityPublicKey = conversation.key.serverKey,
		conversationID          = messageCacheSignedConversationID(conversation, ref),
		senderUserID            = ref.senderUserID,
		original                = ref.clientMessageID,
	}
	if conversation.key.kind == .Room {
		return common.verifyRoomMessageDelete(fields, signedBy, remove.signature)
	}
	return common.verifyDirectMessageDelete(fields, signedBy, remove.signature)
}

// The conversation as the signatures name it: the room, or a direct message's recipient.
@(private = "file")
messageCacheSignedConversationID :: proc(
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
) -> int {
	if conversation.key.kind == .Direct && ref.senderUserID == conversation.key.id {
		return conversation.accountUserID
	}
	return conversation.key.id
}

// Erases a message and its edits, with every record of them that is in the file: first the Removed
// record that names those records, flushed, and only then zeros over them. A crash in between
// leaves records that open, which the next load erases, and never a record that does not open and
// that nothing explains.
//
// When the disk does not take the Removed record, the zeros are written all the same: they need no
// room on most file systems. The record is owed then, and the error is returned. A client that
// ends before it could write it finds zeros that nothing explains the next time, which is damage
// that costs nothing but the erased message.
@(private = "file")
MessageCacheConversation_erase :: proc(
	conversation: ^MessageCacheConversation,
	removal: MessageCacheRemoval,
) -> (
	err: os.Error,
) {
	ref := MessageCacheMessageRef{removal.senderUserID, removal.clientMessageID}
	for {
		editIDs := make([dynamic]common.ClientMessageID, context.temp_allocator)
		sequences := make([dynamic]u64, context.temp_allocator)
		places := make([dynamic]MessageCachePlace, context.temp_allocator)
		message := MessageCacheIndex_find(&conversation.index, ref)
		if message != nil && message.bodyLength > 0 {
			append(&sequences, message.sequence)
			append(&places, MessageCachePlace{message.offset, message.bodyLength})
		}
		hasMore := false
		for older in conversation.index.older {
			entry := MessageCacheIndex_find(&conversation.index, older.ref)
			isEditOfIt := entry.isEdit && entry.original == ref.clientMessageID
			if older.ref != ref && !(isEditOfIt && older.ref.senderUserID == ref.senderUserID) {
				continue
			}
			if len(sequences) > MESSAGE_CACHE_ERASE_OLDER_MAX {
				hasMore = true
				break
			}
			append(&sequences, older.sequence)
			append(&places, MessageCachePlace{older.offset, older.bodyLength})
		}
		for entry in conversation.index.entries {
			if !entry.isEdit ||
			   entry.original != ref.clientMessageID ||
			   entry.ref.senderUserID != ref.senderUserID ||
			   entry.bodyLength == 0 {
				continue
			}
			if len(editIDs) == MESSAGE_CACHE_ERASE_EDITS_MAX {
				hasMore = true
				break
			}
			append(&editIDs, entry.ref.clientMessageID)
			append(&sequences, entry.sequence)
			append(&places, MessageCachePlace{entry.offset, entry.bodyLength})
		}
		named := removal
		named.editIDs = editIDs[:]
		named.erasedSequences = sequences[:]
		// From here on the index has them as erased, so the UI thread reads none of them.
		writeErr := MessageCacheConversation_queueRemoval(conversation, named)
		if writeErr == nil {
			writeErr = MessageCacheConversation_flush(conversation)
		}
		if writeErr != nil {
			sync.guard(&conversation.mutex)
			MessageCacheIndex_applyRemoval(&conversation.index, named, 0)
		}
		isErased := messageCacheZero(conversation, places[:])
		if writeErr != nil {
			err = writeErr
			owed := MessageCacheOwedRemoval {
				removal = named,
			}
			owed.removal.editIDs = slice.clone(named.editIDs)
			owed.removal.erasedSequences = slice.clone(named.erasedSequences)
			if !isErased {
				owed.places = slice.clone(places[:])
			}
			append(&conversation.owedRemovals, owed)
		}
		if !hasMore {
			return
		}
	}
}

// Overwrites the nonces and bodies of records with zeros. After a failure the next load tries
// again, when the Removed record is in the file.
@(private = "file")
messageCacheZero :: proc(
	conversation: ^MessageCacheConversation,
	places: []MessageCachePlace,
) -> (
	ok: bool,
) {
	NONCE_OFFSET :: 20
	if len(places) == 0 {
		return true
	}
	zeros: [4096]u8
	for place in places {
		offset := place.offset + NONCE_OFFSET
		end := place.offset + i64(MESSAGE_CACHE_RECORD_HEADER_SIZE + place.bodyLength)
		for offset < end {
			count := int(min(end - offset, len(zeros)))
			if _, err := os.write_at(conversation.handle, zeros[:count], offset); err != nil {
				fmt.println("[Warning] A deleted message could not be erased yet:", err)
				return false
			}
			offset += i64(count)
		}
		conversation.erasedBytes += end - place.offset
	}
	if err := messageCacheSync(conversation.handle, conversation.path); err != nil {
		fmt.println("[Warning] A deleted message may not be erased yet:", err)
		return false
	}
	return true
}

// Erases what has been hidden for MESSAGE_CACHE_HOLD_US. A moment that is in the future says that
// the clock was wrong then or is now, and the time starts again.
MessageCacheConversation_expire :: proc(conversation: ^MessageCacheConversation, nowUS: i64) {
	if conversation.state != .Ready || conversation.readOnly {
		return
	}
	due := make([dynamic]MessageCacheMessageRef, context.temp_allocator)
	for entry in conversation.index.entries {
		if entry.status == .Hidden &&
		   (nowUS < entry.learnedAtUS ||
				   nowUS - entry.learnedAtUS >= MESSAGE_CACHE_HOLD_US ||
				   entry.removedBy == .Author) {
			append(&due, entry.ref)
		}
	}
	firstErr: os.Error
	for ref in due {
		entry := MessageCacheIndex_find(&conversation.index, ref)
		removal := MessageCacheRemoval {
			messageID       = entry.messageID,
			senderUserID    = ref.senderUserID,
			clientMessageID = ref.clientMessageID,
			who             = entry.removedBy,
			learnedAtUS     = entry.learnedAtUS,
		}
		err: os.Error
		if entry.removedBy != .Author && nowUS < entry.learnedAtUS {
			removal.learnedAtUS = nowUS
			err = MessageCacheConversation_queueRemoval(conversation, removal)
		} else {
			err = MessageCacheConversation_erase(conversation, removal)
		}
		if err == nil {
			err = MessageCacheConversation_flush(conversation)
		}
		if firstErr == nil {
			firstErr = err
		}
	}
	if firstErr != nil {
		fmt.println("[Warning] What became of a removed message was not written:", firstErr)
	}
}

// When the first hidden message is due to be erased, Unix µs, or nil without one.
MessageCacheConversation_eraseAt :: proc(
	conversation: ^MessageCacheConversation,
) -> (
	at: Maybe(i64),
) {
	for entry in conversation.index.entries {
		if entry.status == .Hidden {
			due := entry.learnedAtUS + MESSAGE_CACHE_HOLD_US
			at = min(due, at.? or_else due)
		}
	}
	return
}

// A history page the server sent (design 4.6): its rows, and the message IDs it speaks for, low to
// high. serial is MessageCacheConversation.serial when it was asked for, 0 when the file was not
// read by then: what the file held was cached before, and nothing else.
MessageCachePage :: struct {
	low:    int,
	high:   int,
	serial: u64,
	rows:   []MessageCachePageRow,
}

MessageCachePageRow :: struct {
	messageID: int,
	ref:       MessageCacheMessageRef,
	isDeleted: bool, // A tombstone, which is not the message
}

@(private = "file")
messageCachePageLists :: proc(page: MessageCachePage, entry: MessageCacheEntry) -> bool {
	for row in page.rows {
		if row.ref == entry.ref ||
		   (row.messageID == entry.messageID && row.ref.clientMessageID == {}) {
			return true
		}
	}
	return false
}

// Hides what page should list and does not: the server has no such message any more, and there was
// no tombstone.
MessageCacheConversation_applyPage :: proc(
	conversation: ^MessageCacheConversation,
	page: MessageCachePage,
	nowUS: i64,
) -> (
	err: os.Error,
) {
	if conversation.state != .Ready || conversation.readOnly || conversation.handle == nil {
		return nil
	}
	MessageCacheConversation_flush(conversation) or_return
	for entry in conversation.index.entries {
		if entry.isEdit ||
		   entry.status != .Live ||
		   entry.serial > page.serial ||
		   entry.messageID < page.low ||
		   entry.messageID > page.high ||
		   messageCachePageLists(page, entry) {
			continue
		}
		removal := MessageCacheRemoval {
			messageID       = entry.messageID,
			senderUserID    = entry.ref.senderUserID,
			clientMessageID = entry.ref.clientMessageID,
			who             = .Server,
			learnedAtUS     = nowUS,
		}
		MessageCacheConversation_queueRemoval(conversation, removal) or_return
	}
	// What an earlier page did not list and this one does is there again.
	for row in page.rows {
		if !row.isDeleted {
			MessageCacheConversation_relist(conversation, row.ref, nowUS) or_return
		}
	}
	return MessageCacheConversation_flush(conversation)
}

// The server lists a message that is only hidden: it is shown again and not erased.
MessageCacheConversation_relist :: proc(
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
	nowUS: i64,
) -> os.Error {
	entry := MessageCacheIndex_find(&conversation.index, ref)
	if conversation.readOnly || entry == nil || entry.status != .Hidden {
		return nil
	}
	removal := MessageCacheRemoval {
		messageID       = entry.messageID,
		senderUserID    = ref.senderUserID,
		clientMessageID = ref.clientMessageID,
		who             = .Relisted,
		learnedAtUS     = nowUS,
	}
	MessageCacheConversation_queueRemoval(conversation, removal) or_return
	return MessageCacheConversation_flush(conversation)
}

// ── Writing a file anew ──────────────────────────────────────────

@(private = "file")
MessageCacheRewrite :: struct {
	index:    ^MessageCacheIndex,
	file:     ^os.File,
	fileID:   MessageCacheFileID,
	fileKey:  MessageCacheFileKey,
	out:      [dynamic]u8, // Not written yet
	body:     [dynamic]u8,
	written:  i64,
	sequence: u64,
	err:      os.Error,
}

// Rewrites the file when more than a quarter of it was erased, and at least 1 MiB.
MessageCacheConversation_rewriteWhenDue :: proc(
	conversation: ^MessageCacheConversation,
	storageKey: StorageKey,
) {
	if conversation.handle != nil &&
	   !conversation.readOnly &&
	   conversation.erasedBytes >= MESSAGE_CACHE_REWRITE_MIN_BYTES &&
	   conversation.erasedBytes * 4 > conversation.end {
		MessageCacheConversation_rewrite(conversation, storageKey)
	}
}

// Writes the file's live records, and what is known of removed messages, into a new file with a
// new key and puts it in the old one's place. The new file is flushed, read back and compared
// first; when anything is wrong with it, the old one stays.
MessageCacheConversation_rewrite :: proc(
	conversation: ^MessageCacheConversation,
	storageKey: StorageKey,
) -> (
	ok: bool,
) {
	if MessageCacheConversation_flush(conversation) != nil {
		return false
	}
	file, tempPath, createErr := createTemporaryFile(conversation.path)
	if createErr != nil {
		fmt.println("[Warning] A message cache file could not be written anew:", createErr)
		return false
	}
	defer delete(tempPath)
	defer if !ok {
		os.remove(tempPath)
	}
	fresh: MessageCacheScan
	defer MessageCacheScan_deinit(&fresh)
	size, writeErr := messageCacheWriteAnew(conversation, storageKey, file, &fresh)
	// Closed before it is read back, and before the rename: Windows does not move an open file.
	if closeErr := os.close(file); writeErr == nil {
		writeErr = closeErr
	}
	if writeErr != nil {
		fmt.println("[Warning] A message cache file could not be written anew:", writeErr)
		return false
	}
	if !messageCacheReadBack(conversation, storageKey, tempPath, size, &fresh) {
		fmt.println("[Warning] A rewritten message cache file did not read back and was dropped")
		return false
	}

	{
		sync.guard(&conversation.mutex)
		os.close(conversation.handle)
		conversation.handle = nil
		renameErr := replaceFile(tempPath, conversation.path)
		handle, openErr := os.open(conversation.path, {.Read, .Write})
		if openErr != nil {
			// The file is there, the old one or the new one, and the next start reads it.
			fmt.println("[Warning] A message cache file could not be opened again:", openErr)
			MessageCacheConversation_reset(conversation)
			conversation.state = .Unavailable
			return renameErr == nil
		}
		conversation.handle = handle
		if renameErr != nil {
			fmt.println("[Warning] A message cache file could not be replaced:", renameErr)
			return false
		}
		messageCacheCarryOver(&conversation.index, &fresh.index)
		MessageCacheIndex_deinit(&conversation.index)
		conversation.index = fresh.index
		fresh.index = {}
		MessageCacheConversation_takeCursor(conversation, fresh.cursor, fresh.cursorBytes)
		fresh.cursor = {}
		conversation.header = fresh.header
		conversation.fileKey = fresh.fileKey
		conversation.end = fresh.end
		conversation.nextSequence = fresh.nextSequence
		conversation.erasedBytes = 0
		conversation.isReported = false
		conversation.reportDue = true
	}
	if err := syncDirectory(messageCacheDirectoryOf(conversation.path)); err != nil {
		fmt.println("[Warning] A message cache directory could not be flushed:", err)
	}
	return true
}

@(private = "file")
messageCacheWriteAnew :: proc(
	conversation: ^MessageCacheConversation,
	storageKey: StorageKey,
	file: ^os.File,
	fresh: ^MessageCacheScan,
) -> (
	size: i64,
	err: os.Error,
) {
	fresh.header = conversation.header
	if conversation.isReported {
		// Otherwise the key store still names the file this one replaced, or none.
		fresh.header.replacesFileID = conversation.header.fileID
		fresh.header.replacesSequence = max(conversation.nextSequence, 1) - 1
	}
	header := messageCacheNewHeader(&fresh.header, &fresh.fileKey, storageKey) or_return
	os.write(file, header[:]) or_return

	rewrite := MessageCacheRewrite {
		index   = &conversation.index,
		file    = file,
		fileID  = fresh.header.fileID,
		fileKey = fresh.fileKey,
		written = MESSAGE_CACHE_HEADER_SIZE,
	}
	defer {
		crypto.zero_explicit(&rewrite.fileKey, size_of(rewrite.fileKey))
		delete(rewrite.out)
		delete(rewrite.body)
	}
	old := MessageCacheScan {
		header  = conversation.header,
		fileKey = conversation.fileKey,
		visit   = messageCacheRewriteTake,
		visitor = &rewrite,
	}
	defer MessageCacheScan_deinit(&old)
	messageCacheScanFile(&old, conversation.handle, conversation.end)
	if old.failed {
		return 0, .Unsupported
	}
	if conversation.cursorBytes > 0 {
		// Behind everything it covers, and only this one.
		clear(&rewrite.body)
		messageCacheAppendCursorBody(&rewrite.body, conversation.cursor, rewrite.fileID)
		messageCacheRewriteAdd(&rewrite, u8(MessageCacheRecordKind.Cursor), rewrite.body[:])
	}
	messageCacheRewriteFlush(&rewrite)
	if rewrite.err != nil {
		return 0, rewrite.err
	}
	messageCacheSync(file, conversation.path) or_return
	return rewrite.written, nil
}

// Takes one record of the old file into the new one, unless nobody needs it any more.
@(private = "file")
messageCacheRewriteTake :: proc(
	scan: ^MessageCacheScan,
	record: MessageCacheRecordHeader,
	body: []u8,
) {
	rewrite := (^MessageCacheRewrite)(scan.visitor)
	body := body
	#partial switch MessageCacheRecordKind(record.kind) {
	case .Message, .Edit:
		message, _ := messageCacheReadMessageBody(
			body,
			MessageCacheRecordKind(record.kind) == .Edit,
		)
		crypto.zero_explicit(&message.messageKey, size_of(message.messageKey))
		if message.clientMessageID != {} {
			entry := MessageCacheIndex_find(
				rewrite.index,
				{message.senderUserID, message.clientMessageID},
			)
			if entry == nil || !entry.hasRecord || entry.sequence != record.sequence {
				return
			}
		}
	case .Removed:
		removal, readable := messageCacheReadRemovalBody(body)
		if !readable {
			break
		}
		entry := MessageCacheIndex_find(
			rewrite.index,
			{removal.senderUserID, removal.clientMessageID},
		)
		// Only what still says something: the one that counts, and any that names edits.
		if entry == nil ||
		   entry.status == .Live ||
		   (entry.removalSequence != record.sequence && len(removal.editIDs) == 0) {
			return
		}
		removal.erasedSequences = nil
		clear(&rewrite.body)
		messageCacheAppendRemovalBody(&rewrite.body, removal)
		body = rewrite.body[:]
	case .Cursor:
		return // messageCacheWriteAnew adds the one that counts
	}
	messageCacheRewriteAdd(rewrite, record.kind, body)
}

@(private = "file")
messageCacheRewriteAdd :: proc(rewrite: ^MessageCacheRewrite, kind: u8, body: []u8) {
	nonce: MessageCacheNonce
	if !common.generateRandomBytes(nonce[:]) {
		rewrite.err = .Unsupported
		return
	}
	messageCacheAppendRecord(
		&rewrite.out,
		rewrite.fileKey,
		rewrite.fileID,
		rewrite.sequence,
		kind,
		body,
		nonce,
	)
	rewrite.sequence += 1
	if len(rewrite.out) >= MESSAGE_CACHE_WINDOW_BYTES {
		messageCacheRewriteFlush(rewrite)
	}
}

@(private = "file")
messageCacheRewriteFlush :: proc(rewrite: ^MessageCacheRewrite) {
	if rewrite.err != nil {
		return
	}
	_, rewrite.err = os.write(rewrite.file, rewrite.out[:])
	rewrite.written += i64(len(rewrite.out))
	clear(&rewrite.out)
}

// Reads the new file as the next start will, and compares it with the old one's index.
@(private = "file")
messageCacheReadBack :: proc(
	conversation: ^MessageCacheConversation,
	storageKey: StorageKey,
	path: string,
	size: i64,
	fresh: ^MessageCacheScan,
) -> bool {
	handle, openErr := os.open(path)
	if openErr != nil {
		return false
	}
	defer os.close(handle)
	headerBytes: [MESSAGE_CACHE_HEADER_SIZE]u8
	fileSize, sizeErr := os.file_size(handle)
	count, _ := os.read_full_at(handle, headerBytes[:], 0)
	if sizeErr != nil || fileSize != size || count != len(headerBytes) {
		return false
	}
	header, fileKey, problem := messageCacheDecodeHeader(headerBytes[:], storageKey)
	crypto.zero_explicit(&fileKey, size_of(fileKey))
	if problem != .None || header != fresh.header {
		return false
	}
	messageCacheScanFile(fresh, handle, size)
	if fresh.failed || fresh.damaged || fresh.superseded || fresh.end != size {
		return false
	}
	if fresh.cursor.historyID != conversation.cursor.historyID ||
	   fresh.cursor.changeID != conversation.cursor.changeID ||
	   !slice.equal(fresh.cursor.leftBehind, conversation.cursor.leftBehind) {
		return false
	}
	for entry in conversation.index.entries {
		copied := MessageCacheIndex_find(&fresh.index, entry.ref)
		// Live edits of an erased message have no record and nothing to say.
		if copied == nil {
			if entry.hasRecord || (entry.status == .Erased && !entry.isEdit) {
				return false
			}
			continue
		}
		if copied.hasRecord != entry.hasRecord ||
		   copied.status != entry.status ||
		   copied.messageID != entry.messageID ||
		   copied.isEdit != entry.isEdit ||
		   copied.original != entry.original ||
		   copied.removedBy != entry.removedBy ||
		   (entry.hasRecord && copied.bodyLength != entry.bodyLength) {
			return false
		}
	}
	return true
}

// What the index knew that is not in the file: when this run cached a message, and the chain
// positions of the erased ones.
@(private = "file")
messageCacheCarryOver :: proc(old, fresh: ^MessageCacheIndex) {
	for entry in old.entries {
		if copied := MessageCacheIndex_find(fresh, entry.ref); copied != nil {
			copied.serial = entry.serial
		}
	}
	for position, number in old.byPosition {
		copied, found := fresh.byRef[old.entries[number].ref]
		if found && position not_in fresh.byPosition {
			fresh.byPosition[position] = copied
		}
	}
}

// Deletes the conversation's file and its damaged and unreadable copies. It is empty afterwards,
// also when it was never loaded, and in state.
MessageCacheConversation_deleteFiles :: proc(
	conversation: ^MessageCacheConversation,
	state := MessageCacheState.Ready,
) {
	{
		// Closed first: Windows does not delete an open file.
		sync.guard(&conversation.mutex)
		MessageCacheConversation_reset(conversation)
		conversation.state = state
		conversation.hadFile = false
		conversation.expected = {}
		conversation.damage = {}
		conversation.reportDue = true
		conversation.deletions += 1
		conversation.losses += 1
	}
	directory := messageCacheDirectoryOf(conversation.path)
	entries, readErr := os.read_all_directory_by_path(directory, context.allocator)
	if readErr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		kind, id, _, ok := messageCacheParseFileName(entry.name)
		if !ok || kind != conversation.key.kind || id != conversation.key.id {
			continue
		}
		path := messageCacheJoinPath(directory, entry.name)
		defer delete(path)
		if err := os.remove(path); err != nil {
			fmt.println("[Warning] A message cache file could not be deleted:", err)
		}
	}
	_ = syncDirectory(directory)
}

// ── The UI thread's side ─────────────────────────────────────────

MessageCacheLookup :: enum u8 {
	Missing, // Verify and open the row, and cache it
	Loading, // The worker has not read the file yet
	Found,
	// The message was cached as another one: under another message ID, at a chain position that
	// belongs to another message, or as an edit. The row is a replay.
	OtherMessage,
	DeletedByAuthor, // Its author's signed delete was seen; whatever the server lists now
}

// What a lookup found. The caller frees it with MessageCacheFound_deinit.
MessageCacheFound :: struct {
	message:     MessageCacheMessage, // evidence points into data
	hidden:      bool, // The server had stopped listing it
	isOfThisRun: bool, // It was not in the file when that was read
	data:        []u8,
	// Missing, but the file has a record that could not be read: put it there again.
	sequence:    Maybe(u64),
}

MessageCacheFound_deinit :: proc(found: ^MessageCacheFound) {
	crypto.zero_explicit(raw_data(found.data), len(found.data))
	delete(found.data)
	crypto.zero_explicit(&found.message.messageKey, size_of(found.message.messageKey))
	found^ = {}
}

// Looks for the message or edit ref, which the server lists as messageID; position is a sealed
// room message's place in its sender's chain. Runs on the UI thread and reads one record from the
// disk.
MessageCacheConversation_lookup :: proc(
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
	messageID: int,
	isEdit: bool,
	position: Maybe(common.RoomMessageHeader) = nil,
) -> (
	result: MessageCacheLookup,
	found: MessageCacheFound,
) {
	sync.guard(&conversation.mutex)
	switch conversation.state {
	case .Loading:
		return .Loading, {}
	case .Unavailable:
		return .Missing, {}
	case .Ready:
	}
	if header, hasHeader := position.?;
	   hasHeader && MessageCacheIndex_positionTaken(&conversation.index, ref, header) {
		return .OtherMessage, {}
	}
	entry := MessageCacheIndex_find(&conversation.index, ref)
	if entry == nil {
		return .Missing, {}
	}
	// An erased edit's own ID is not known after a restart.
	if entry.isEdit != isEdit || (entry.messageID != messageID && entry.messageID != 0) {
		return .OtherMessage, {}
	}
	if entry.status == .Erased {
		original := entry
		if isEdit {
			original = MessageCacheIndex_find(
				&conversation.index,
				{ref.senderUserID, entry.original},
			)
		}
		deleted := original != nil && original.removedBy == .Author
		return deleted ? .DeletedByAuthor : .Missing, {}
	}
	if !entry.hasRecord || !entry.readable {
		return .Missing, {}
	}
	found.hidden = entry.status == .Hidden
	found.isOfThisRun = entry.serial > 0
	if !messageCacheReadRecord(conversation, entry^, &found) {
		MessageCacheFound_deinit(&found)
		return .Missing, {sequence = entry.sequence}
	}
	return .Found, found
}

@(private = "file")
messageCacheReadRecord :: proc(
	conversation: ^MessageCacheConversation,
	entry: MessageCacheEntry,
	found: ^MessageCacheFound,
) -> bool {
	sealed := make([]u8, MESSAGE_CACHE_RECORD_HEADER_SIZE + entry.bodyLength)
	defer delete(sealed)
	count, _ := os.read_full_at(conversation.handle, sealed, entry.offset)
	if count != len(sealed) {
		return false
	}
	found.data = make([]u8, entry.bodyLength)
	body := messageCacheOpenRecord(
		sealed,
		conversation.fileKey,
		conversation.header.fileID,
		found.data,
	) or_return
	found.message = messageCacheReadMessageBody(body, entry.isEdit) or_return
	return(
		found.message.senderUserID == entry.ref.senderUserID &&
		found.message.clientMessageID == entry.ref.clientMessageID \
	)
}

// Notes that the record with sequence could not be read, so that the message is taken again.
MessageCacheConversation_forgetRecord :: proc(
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
	sequence: u64,
) {
	entry := MessageCacheIndex_find(&conversation.index, ref)
	if entry != nil && entry.hasRecord && entry.sequence == sequence {
		sync.guard(&conversation.mutex)
		entry.hasRecord = false
	}
}
