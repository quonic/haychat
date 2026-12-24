package common

import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"

// The numbers on the wire (protocol 53). Never renumber them; new values go at the end.
@(test)
testSyncWireValuesArePinned :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(SyncedItemKind.None) == 0 &&
		int(SyncedItemKind.Message) == 1 &&
		int(SyncedItemKind.Edit) == 2 &&
		int(SyncedItemKind.Tombstone) == 3 &&
		len(SyncedItemKind) == 4,
		"expected None 0, Message 1, Edit 2 and Tombstone 3",
	)
	assert(
		SYNC_PAGE_MAX_ITEMS == 50 && CHANGED_DIRECTS_MAX == 200 && SYNC_MARKS_MAX == 100,
		"expected 50 items, 200 conversations and 100 marks",
	)
	// Clients pace their marks by these: fewer would drop what a client in use sends.
	assert(
		SYNC_MARKS_REQUESTS_BURST == 5 && SYNC_MARKS_REQUESTS_PER_SECOND == 0.3,
		"expected 5 messages with marks at once and 3 more in ten seconds",
	)
}

@(private = "file")
syncTestItems :: proc(sealed: []u8) -> [dynamic]SyncedItem {
	items := make([dynamic]SyncedItem, context.temp_allocator)
	append(
		&items,
		SyncedItem {
			changeId = 41,
			kind = .Message,
			messageId = 7,
			senderId = 3,
			clientMessageId = {0 = 1, 15 = 2},
			timestamp = "2026-12-24 10:00:00+00",
			sealed = sealed,
		},
		SyncedItem {
			changeId = 44,
			kind = .Edit,
			messageId = 5,
			senderId = 3,
			clientMessageId = {0 = 3},
			timestamp = "2026-12-23 10:00:00+00",
			edit = {
				id = 9,
				clientMessageId = {0 = 4},
				timestamp = "2026-12-24 10:01:00+00",
				sealed = sealed,
			},
		},
		SyncedItem {
			changeId = 45,
			kind = .Tombstone,
			messageId = 6,
			senderId = 4,
			clientMessageId = {0 = 5},
			timestamp = "2026-12-23 11:00:00+00",
			deletion = {deletedAt = "2026-12-24 10:02:00+00", signature = {0 = 6}},
		},
	)
	return items
}

@(test)
testSyncPayloadsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	history := HistoryID {
		0  = 0xaa,
		15 = 0xbb,
	}
	{
		sent := ClientSyncMessagesPayload {
			peerUserId    = 12,
			afterChangeId = 1 << 40,
			limit         = 50,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ClientSyncMessages to encode")
		defer delete(encoded)
		decoded: ClientSyncMessagesPayload
		assert(
			cbor.unmarshal(encoded, &decoded) == nil && decoded == sent,
			fmt.tprintf("expected %v, got %v", sent, decoded),
		)
	}
	{
		sealed := make([]u8, 3000, context.temp_allocator)
		for &value, index in sealed {
			value = u8(index)
		}
		sent := ServerSyncedMessagesPayload {
			roomId        = 4,
			afterChangeId = 40,
			historyId     = history,
			upTo          = 45,
			hasMore       = true,
			items         = syncTestItems(sealed),
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerSyncedMessages to encode")
		defer delete(encoded)
		// The sealed bytes travel as byte strings.
		assert(len(encoded) < 2 * len(sealed) + 1500, fmt.tprintf("got %d bytes", len(encoded)))
		decoded: ServerSyncedMessagesPayload
		assert(
			cbor.unmarshal(encoded, &decoded, temp_allocator = context.allocator) == nil,
			"expected ServerSyncedMessages to decode",
		)
		defer ServerSyncedMessagesPayload_deinit(&decoded)
		assert(
			decoded.roomId == 4 &&
			decoded.peerUserId == 0 &&
			decoded.afterChangeId == 40 &&
			!decoded.refused &&
			!decoded.failed &&
			decoded.historyId == history &&
			decoded.upTo == 45 &&
			decoded.hasMore &&
			len(decoded.items) == 3,
			"expected the page's own fields back",
		)
		for item, index in decoded.items {
			expected := sent.items[index]
			assert(
				item.changeId == expected.changeId &&
				item.kind == expected.kind &&
				item.messageId == expected.messageId &&
				item.senderId == expected.senderId &&
				item.clientMessageId == expected.clientMessageId &&
				item.timestamp == expected.timestamp &&
				string(item.sealed) == string(expected.sealed) &&
				item.edit.id == expected.edit.id &&
				item.edit.clientMessageId == expected.edit.clientMessageId &&
				item.edit.timestamp == expected.edit.timestamp &&
				string(item.edit.sealed) == string(expected.edit.sealed) &&
				item.deletion.deletedAt == expected.deletion.deletedAt &&
				item.deletion.signature == expected.deletion.signature,
				fmt.tprintf("expected item %d back", index),
			)
		}
	}
	// The two answers without a page: a client tells them apart, and knows what was asked.
	for sent in ([]ServerSyncedMessagesPayload {
			{roomId = 4, afterChangeId = 40, refused = true, historyId = history},
			{peerUserId = 5, afterChangeId = 41, failed = true},
		}) {
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerSyncedMessages to encode")
		defer delete(encoded)
		decoded: ServerSyncedMessagesPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerSyncedMessages to decode")
		defer ServerSyncedMessagesPayload_deinit(&decoded)
		assert(
			decoded.roomId == sent.roomId &&
			decoded.peerUserId == sent.peerUserId &&
			decoded.afterChangeId == sent.afterChangeId &&
			decoded.refused == sent.refused &&
			decoded.failed == sent.failed &&
			decoded.historyId == sent.historyId &&
			decoded.upTo == 0 &&
			len(decoded.items) == 0,
			fmt.tprintf("expected %v, got %v", sent, decoded),
		)
	}
	{
		sent := ServerChangedDirectsPayload {
			afterChangeId = 90,
			failed        = true,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerChangedDirects to encode")
		defer delete(encoded)
		decoded: ServerChangedDirectsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerChangedDirects to decode")
		defer ServerChangedDirectsPayload_deinit(&decoded)
		assert(
			decoded.afterChangeId == 90 && decoded.failed && decoded.historyId == {},
			fmt.tprintf("expected %v, got %v", sent, decoded),
		)
	}
	{
		entries := make([dynamic]ChangedDirect, context.temp_allocator)
		append(&entries, ChangedDirect{5, 100}, ChangedDirect{3, 107})
		sent := ServerChangedDirectsPayload {
			afterChangeId = 90,
			historyId     = history,
			upTo          = 107,
			hasMore       = true,
			entries       = entries,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerChangedDirects to encode")
		defer delete(encoded)
		decoded: ServerChangedDirectsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerChangedDirects to decode")
		defer ServerChangedDirectsPayload_deinit(&decoded)
		assert(
			decoded.afterChangeId == 90 &&
			!decoded.failed &&
			decoded.historyId == history &&
			decoded.upTo == 107 &&
			decoded.hasMore &&
			len(decoded.entries) == 2 &&
			decoded.entries[0] == entries[0] &&
			decoded.entries[1] == entries[1],
			fmt.tprintf("expected %v, got %v", sent, decoded),
		)
	}
	{
		marks := make([dynamic]SyncMark, context.temp_allocator)
		append(
			&marks,
			SyncMark{roomId = 4, changeId = 45, envelopeId = 12},
			SyncMark{peerUserId = 3, changeId = 0},
		)
		sent := ClientSyncMarksPayload {
			historyId = history,
			marks     = marks,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ClientSyncMarks to encode")
		defer delete(encoded)
		decoded: ClientSyncMarksPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ClientSyncMarks to decode")
		defer ClientSyncMarksPayload_deinit(&decoded)
		assert(
			decoded.historyId == history &&
			len(decoded.marks) == 2 &&
			decoded.marks[0] == marks[0] &&
			decoded.marks[1] == marks[1],
			fmt.tprintf("expected %v, got %v", sent, decoded),
		)
	}
}

// The numbers on payloads that were there before: a message, a room, a history row, an answer to
// a sign-in and a page of room keys carry them, and a history request asks for rows without bytes.
@(test)
testSyncFieldsOfOtherPayloadsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	{
		sent := ServerChatMessagePayload {
			id     = 7,
			roomId = 4,
			change = {id = 41, previousId = 38},
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerChatMessage to encode")
		defer delete(encoded)
		decoded: ServerChatMessagePayload
		assert(
			cbor.unmarshal(encoded, &decoded, temp_allocator = context.allocator) == nil,
			"expected ServerChatMessage to decode",
		)
		defer ServerChatMessagePayload_deinit(&decoded)
		assert(decoded.change == sent.change, fmt.tprintf("got %v", decoded.change))
	}
	{
		sent := ClientFetchRoomHistoryPayload {
			roomId     = 4,
			limit      = 50,
			omitSealed = true,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ClientFetchRoomHistory to encode")
		defer delete(encoded)
		decoded: ClientFetchRoomHistoryPayload
		assert(
			cbor.unmarshal(encoded, &decoded) == nil && decoded == sent,
			fmt.tprintf("expected %v, got %v", sent, decoded),
		)
	}
	{
		sent := ServerAuthSuccessPayload {
			userId    = 3,
			nickname  = "alice",
			historyId = {0 = 7, 15 = 8},
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerAuthSuccess to encode")
		defer delete(encoded)
		decoded: ServerAuthSuccessPayload
		assert(
			cbor.unmarshal(encoded, &decoded, temp_allocator = context.allocator) == nil,
			"expected ServerAuthSuccess to decode",
		)
		defer ServerAuthSuccessPayload_deinit(&decoded)
		assert(decoded.historyId == sent.historyId, fmt.tprintf("got %v", decoded.historyId))
	}
	{
		sent := ServerRoomKeysPayload {
			roomId = 4,
			upTo   = 99,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected ServerRoomKeys to encode")
		defer delete(encoded)
		decoded: ServerRoomKeysPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerRoomKeys to decode")
		defer ServerRoomKeysPayload_deinit(&decoded)
		assert(decoded.upTo == 99, fmt.tprintf("got %d", decoded.upTo))
	}
}

// What the server asks of a request before it does anything with it.
@(test)
testSyncRequestsAreChecked :: proc(t: ^testing.T) {
	_ = t
	Case :: struct {
		request: ClientSyncMessagesPayload,
		valid:   bool,
	}
	for testCase in ([]Case {
			{{roomId = 1, limit = 1}, true},
			{{peerUserId = 1, limit = 50, afterChangeId = 9}, true},
			{{limit = 50}, false},
			{{roomId = 1, peerUserId = 1, limit = 50}, false},
			{{roomId = -1, limit = 50}, false},
			{{peerUserId = -1, limit = 50}, false},
			{{roomId = 1, peerUserId = -1, limit = 50}, false},
			{{roomId = 1, limit = 0}, false},
			{{roomId = 1, limit = 51}, false},
			{{roomId = 1, limit = 50, afterChangeId = -1}, false},
		}) {
		assert(
			syncMessagesRequestIsValid(testCase.request) == testCase.valid,
			fmt.tprintf("expected valid = %v for %v", testCase.valid, testCase.request),
		)
	}

	MarkCase :: struct {
		marks: []SyncMark,
		valid: bool,
	}
	for testCase in ([]MarkCase {
			{{}, false},
			{{{roomId = 1, changeId = 5, envelopeId = 6}}, true},
			{{{peerUserId = 1}}, true},
			{{{roomId = 1}, {peerUserId = 1}, {roomId = 2}}, true},
			{{{changeId = 5}}, false},
			{{{roomId = 1, peerUserId = 1}}, false},
			{{{roomId = 1, changeId = -1}}, false},
			{{{roomId = 1, envelopeId = -1}}, false},
			{{{peerUserId = 1, envelopeId = 1}}, false},
			{{{roomId = 1}, {roomId = 2}, {roomId = 1, changeId = 4}}, false},
			{{{peerUserId = 1}, {peerUserId = 1}}, false},
		}) {
		assert(
			syncMarksAreValid(testCase.marks) == testCase.valid,
			fmt.tprintf("expected valid = %v for %v", testCase.valid, testCase.marks),
		)
	}
	many := make([]SyncMark, SYNC_MARKS_MAX + 1, context.temp_allocator)
	for &mark, index in many {
		mark.roomId = index + 1
	}
	assert(syncMarksAreValid(many[:SYNC_MARKS_MAX]), "expected SYNC_MARKS_MAX marks to pass")
	assert(!syncMarksAreValid(many), "expected one mark more to be refused")
}

// Freeing an item frees everything it can own, and leaves nothing behind to free twice.
@(test)
testSyncedItemIsFreedOnce :: proc(t: ^testing.T) {
	_ = t
	item := SyncedItem {
		timestamp = strings.clone("2026-12-24 10:00:00+00"),
		sealed = make([]u8, 16),
		edit = {timestamp = strings.clone("2026-12-24 10:01:00+00"), sealed = make([]u8, 16)},
		deletion = {deletedAt = strings.clone("2026-12-24 10:02:00+00")},
	}
	SyncedItem_deinit(&item)
	assert(
		item.timestamp == "" && item.sealed == nil && item.edit.sealed == nil,
		"expected nothing left",
	)
	SyncedItem_deinit(&item)
}
