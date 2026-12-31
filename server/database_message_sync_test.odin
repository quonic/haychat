package server

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "pg"

// Message sync (protocol 53, #85, database_message_sync.odin, migration 31) against a real
// PostgreSQL (HAYCHAT_DATABASE_SQL_TEST=1). Each test works in a schema of its own without a
// transaction around it, because the From join cut compares times and now() stands still in one.
//
// What every member may be told is worked out here a second time, the simple way: read every row
// and apply the rule (SYNC_TEST_ROOM_ITEMS_SQL, SYNC_TEST_DIRECT_ITEMS_SQL).

@(private = "file")
syncTestOpen :: proc(t: ^testing.T, label: string) -> (conn: pg.Conn, schema: string) {
	conn, schema = databaseMigrationTestOpen(t, label)
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	return
}

// A second connection to the same schema.
@(private = "file")
syncTestSecond :: proc(t: ^testing.T, schema: string) -> pg.Conn {
	conn := databaseSQLTestOpen(t)
	syncTestExec(conn, "SET client_min_messages TO warning; SET search_path TO %s", schema)
	return conn
}

@(private = "file")
syncTestExec :: proc(conn: pg.Conn, format: string, args: ..any) {
	databaseDefaultRoomTestExec(conn, "message sync test", fmt.tprintf(format, ..args))
}

@(private = "file")
syncTestInt :: proc(conn: pg.Conn, format: string, args: ..any) -> int {
	text := databaseAdminTestValue(conn, fmt.tprintf(format, ..args))
	value, ok := databaseParseTestInt(text)
	assert(ok || text == "0", fmt.tprintf("expected a number, got %q", text))
	return value
}

@(private = "file")
SYNC_TEST_FULL :: 2
@(private = "file")
SYNC_TEST_FROM_JOIN :: 1

@(private = "file")
syncTestRoom :: proc(
	conn: pg.Conn,
	name: string,
	encrypted: bool,
	history: int,
	members: ..int,
) -> int {
	roomID := syncTestInt(
		conn,
		"INSERT INTO rooms (name, access, history_visibility, encrypted, log_version) " +
		"VALUES ('%s', 3, %d, %v, %d) RETURNING id::text",
		name,
		history,
		encrypted,
		encrypted ? 2 : 0,
	)
	for userID in members {
		syncTestJoin(conn, roomID, userID)
	}
	return roomID
}

@(private = "file")
syncTestJoin :: proc(conn: pg.Conn, roomID, userID: int, ago := "0 seconds") {
	syncTestExec(
		conn,
		"INSERT INTO room_members (room_id, user_id, joined_at) " +
		"VALUES (%d, %d, now() - interval '%s')",
		roomID,
		userID,
		ago,
	)
}

// A stored message and what each reader is told about its place.
@(private = "file")
SyncTestChange :: struct {
	messageID:       int,
	clientMessageID: common.ClientMessageID,
	changeID:        int,
	readers:         []int,
	previous:        []int,
}

@(private = "file")
syncTestPost :: proc(conn: pg.Conn, roomID, senderID: int, sealed := true) -> SyncTestChange {
	request := databaseTestPlainRoomPost(roomID, senderID, sealed ? "" : "plain")
	if sealed {
		request.signature = {}
		request.sealed = slice.clone([]u8{2, 7, u8(senderID)})
		request.epoch = 2
		request.chainId = common.ChainID(databaseTestClientMessageID())
		request = databaseTestOnChain(conn, request)
	}
	defer delete(request.sealed)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	posted, ok := response.result.(common.DatabasePostRoomChatMessageResult)
	assert(
		response.success && ok && posted.storedMessage.id > 0,
		fmt.tprintf("expected the post stored: %s %v", response.message, posted),
	)
	return {
		messageID = posted.storedMessage.id,
		clientMessageID = request.clientMessageId,
		changeID = posted.changeId,
		readers = slice.clone(posted.recipientUserIDs[:], context.temp_allocator),
		previous = slice.clone(posted.previousChangeIds[:], context.temp_allocator),
	}
}

// An edit or a delete that is applied. content or sealed is only borrowed.
@(private = "file")
syncTestChange :: proc(
	conn: pg.Conn,
	request: common.DatabaseMessageChangeRequest,
) -> SyncTestChange {
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	changed, ok := response.result.(common.DatabaseMessageChangeResult)
	assert(
		response.success && ok && changed.outcome == .Applied,
		fmt.tprintf("expected the change applied: %s %v", response.message, changed.outcome),
	)
	return {
		messageID = request.messageId,
		clientMessageID = request.clientMessageId,
		changeID = changed.changeId,
		readers = slice.clone(changed.readerUserIds[:], context.temp_allocator),
		previous = slice.clone(changed.previousChangeIds[:], context.temp_allocator),
	}
}

@(private = "file")
syncTestEdit :: proc(
	conn: pg.Conn,
	roomID, actorID: int,
	message: SyncTestChange,
	sealed := true,
) -> SyncTestChange {
	request := common.DatabaseMessageChangeRequest {
		action                  = .EditRoom,
		actorUserId             = actorID,
		roomId                  = roomID,
		messageId               = message.messageID,
		originalClientMessageId = message.clientMessageID,
		clientMessageId         = databaseTestClientMessageID(),
	}
	if sealed {
		request.sealed = []u8{2, 9, u8(actorID)}
		request.epoch = 2
		request.chainId = common.ChainID(databaseTestClientMessageID())
		request = databaseTestOnChain(conn, request)
	} else {
		request.content = "edited"
		request.signature = DATABASE_TEST_SIGNATURE
	}
	return syncTestChange(conn, request)
}

@(private = "file")
syncTestDelete :: proc(
	conn: pg.Conn,
	roomID, actorID: int,
	message: SyncTestChange,
	moderation := false,
) -> SyncTestChange {
	return syncTestChange(
		conn,
		{
			action = .DeleteRoom,
			actorUserId = actorID,
			roomId = roomID,
			messageId = message.messageID,
			originalClientMessageId = message.clientMessageID,
			signature = moderation ? {} : DATABASE_TEST_SIGNATURE,
			moderation = moderation,
		},
	)
}

// One page, with its items as "change:kind:message" (kinds as numbers).
@(private = "file")
SyncTestPage :: struct {
	refused: bool,
	upTo:    int,
	hasMore: bool,
	items:   []string,
	history: common.HistoryID,
}

@(private = "file")
syncTestPage :: proc(
	conn: pg.Conn,
	userID, roomID, peerID, after: int,
	limit := common.SYNC_PAGE_MAX_ITEMS,
) -> SyncTestPage {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseSyncMessagesRequest {
			userId = userID,
			request = {roomID, peerID, after, limit},
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseSyncMessagesResult)
	assert(response.success && ok, fmt.tprintf("expected a sync page: %s", response.message))
	answer := result.answer
	assert(
		answer.roomId == roomID && answer.peerUserId == peerID && answer.afterChangeId == after,
		fmt.tprintf("expected the question repeated, got %v", answer),
	)
	items := make([]string, len(answer.items), context.temp_allocator)
	for item, index in answer.items {
		items[index] = fmt.tprintf("%d:%d:%d", item.changeId, int(item.kind), item.messageId)
		assert(
			(len(item.sealed) > 0) == (item.kind == .Message) &&
			(len(item.edit.sealed) > 0) == (item.kind == .Edit) &&
			(item.edit.clientMessageId != {}) == (item.kind == .Edit) &&
			(len(item.deletion.deletedAt) > 0) == (item.kind == .Tombstone) &&
			len(item.timestamp) > 0 &&
			item.senderId > 0 &&
			item.clientMessageId != {},
			fmt.tprintf("expected an item filled for its kind, got %v", item),
		)
	}
	return {answer.refused, answer.upTo, answer.hasMore, items, answer.historyId}
}

// Every item after `after`, fetched page by page as a client does, comma separated. Checks each
// answer's upTo and hasMore on the way.
@(private = "file")
syncTestAll :: proc(conn: pg.Conn, userID, roomID, peerID: int, after := 0, limit := 3) -> string {
	items := make([dynamic]string, 0, 64, context.temp_allocator)
	cursor := after
	for {
		page := syncTestPage(conn, userID, roomID, peerID, cursor, limit)
		assert(!page.refused, "expected the conversation to be there")
		append(&items, ..page.items)
		if !page.hasMore {
			newest := syncTestInt(conn, "%s", DATABASE_NEWEST_MESSAGE_CHANGE_SQL)
			assert(
				page.upTo == newest,
				fmt.tprintf("expected the last page up to %d, got %d", newest, page.upTo),
			)
			break
		}
		assert(
			len(page.items) == limit &&
			strings.has_prefix(page.items[limit - 1], fmt.tprintf("%d:", page.upTo)) &&
			page.upTo > cursor,
			fmt.tprintf("expected a full page up to its last item, got %v", page),
		)
		cursor = page.upTo
	}
	return strings.join(items[:], ",", context.temp_allocator)
}

// The rule itself: the items of room %d that account %d may read.
@(private = "file")
SYNC_TEST_ROOM_ITEMS_SQL ::
	"WITH seen AS (SELECT m.* FROM chat_messages m JOIN rooms r ON r.id = m.room_id " +
	"JOIN room_members rm ON rm.room_id = r.id AND rm.user_id = %d WHERE r.id = %d " +
	"AND r.encrypted AND (r.history_visibility = 2 OR m.created_at > rm.joined_at)), " +
	"items AS (SELECT change_id, CASE WHEN deleted_at IS NULL THEN 1 ELSE 3 END AS kind, id " +
	"FROM seen UNION ALL SELECT e.change_id, 2, e.message_id FROM chat_message_edits e " +
	"JOIN seen s ON s.id = e.message_id) " +
	"SELECT COALESCE(string_agg(change_id || ':' || kind || ':' || id, ',' ORDER BY change_id), " +
	"'') FROM items"

// The same for the direct conversation of accounts %d and %d.
@(private = "file")
SYNC_TEST_DIRECT_ITEMS_SQL ::
	"WITH seen AS (SELECT * FROM direct_messages WHERE LEAST(sender_user_id, " +
	"recipient_user_id) = LEAST(%[0]d, %[1]d) AND GREATEST(sender_user_id, recipient_user_id) = " +
	"GREATEST(%[0]d, %[1]d)), " +
	"items AS (SELECT change_id, CASE WHEN deleted_at IS NULL THEN 1 ELSE 3 END AS kind, id " +
	"FROM seen WHERE envelope IS NOT NULL OR deleted_at IS NOT NULL UNION ALL " +
	"SELECT e.change_id, 2, e.message_id FROM direct_message_edits e " +
	"JOIN seen s ON s.id = e.message_id WHERE e.envelope IS NOT NULL) " +
	"SELECT COALESCE(string_agg(change_id || ':' || kind || ':' || id, ',' ORDER BY change_id), " +
	"'') FROM items"

@(private = "file")
syncTestRoomItems :: proc(conn: pg.Conn, userID, roomID: int) -> string {
	return databaseAdminTestValue(conn, fmt.tprintf(SYNC_TEST_ROOM_ITEMS_SQL, userID, roomID))
}

@(private = "file")
syncTestDirectItems :: proc(conn: pg.Conn, userID, peerID: int) -> string {
	return databaseAdminTestValue(conn, fmt.tprintf(SYNC_TEST_DIRECT_ITEMS_SQL, userID, peerID))
}

// The number of the last entry of such a list, 0 for none.
@(private = "file")
syncTestLast :: proc(items: string) -> int {
	if len(items) == 0 {
		return 0
	}
	last := items[strings.last_index_byte(items, ',') + 1:]
	value, ok := databaseParseTestInt(last[:strings.index_byte(last, ':')])
	assert(ok, fmt.tprintf("expected a change number in %q", last))
	return value
}

// RoomSummary.lastChangeId of roomID in userID's room list, -1 when the room is not in it.
@(private = "file")
syncTestLastChange :: proc(conn: pg.Conn, userID, roomID: int) -> int {
	response := databaseExecuteRequest(conn, common.DatabaseRoomListRequest{userId = userID})
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomListResult)
	assert(response.success && ok, fmt.tprintf("expected a room list: %s", response.message))
	for room in result.rooms {
		if room.id == roomID {
			return room.lastChangeId
		}
	}
	return -1
}

// Random work in three rooms by five accounts who come and go: after every step each member's
// room list, each number told live and a sync agree with the rule, and nobody is told a number
// that is not one of an item they may read.
@(test)
testRoomSyncMatchesTheRuleAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_model")
	users: [5]int
	for &userID, index in users {
		userID = databaseAdminTestUser(conn, fmt.tprintf("sync-user-%d", index))
	}
	databaseAdminTestGrant(conn, users[0])
	rooms := [3]int {
		syncTestRoom(conn, "since", true, SYNC_TEST_FROM_JOIN, users[0], users[1]),
		syncTestRoom(conn, "all", true, SYNC_TEST_FULL, users[0], users[1]),
		syncTestRoom(conn, "open", false, SYNC_TEST_FULL, users[0], users[1]),
	}
	Message :: struct {
		using change: SyncTestChange,
		senderID:     int,
		roomID:       int,
		edits:        int,
	}
	messages := make([dynamic]Message, 0, 256, context.temp_allocator)
	member :: proc(conn: pg.Conn, roomID, userID: int) -> bool {
		return(
			databaseAdminTestValue(
				conn,
				fmt.tprintf(
					"SELECT EXISTS (SELECT 1 FROM room_members WHERE room_id = %d " +
					"AND user_id = %d)::text",
					roomID,
					userID,
				),
			) ==
			"true" \
		)
	}
	steps := [6]int{}
	told := 0
	for step in 0 ..< 260 {
		roomID := rand.choice(rooms[:])
		userID := rand.choice(users[:])
		sealed := roomID != rooms[2]
		before: [5]string
		for account, index in users {
			before[index] = syncTestRoomItems(conn, account, roomID)
		}
		change: SyncTestChange
		happened := false
		action := rand.int_max(12)
		if action <= 4 && member(conn, roomID, userID) {
			change, happened = syncTestPost(conn, roomID, userID, sealed), true
			append(&messages, Message{change, userID, roomID, 0})
			steps[0] += 1
		} else if action <= 7 && len(messages) > 0 {
			index := rand.int_max(len(messages))
			message := messages[index]
			roomID = message.roomID
			sealed = roomID != rooms[2]
			for account, place in users {
				before[place] = syncTestRoomItems(conn, account, roomID)
			}
			// The author must still read the message (protocol 30).
			readable := databaseAdminTestValue(
				conn,
				fmt.tprintf(
					"SELECT EXISTS (SELECT 1 FROM chat_messages m JOIN rooms r ON r.id = " +
					"m.room_id JOIN room_members rm ON rm.room_id = r.id AND rm.user_id = %d " +
					"WHERE m.id = %d AND (r.history_visibility = 2 OR m.created_at > " +
					"rm.joined_at))::text",
					message.senderID,
					message.messageID,
				),
			)
			if readable != "true" {
				continue
			}
			if action <= 6 {
				change = syncTestEdit(conn, roomID, message.senderID, message, sealed)
				messages[index].edits += 1
				steps[1] += 1
			} else {
				change = syncTestDelete(conn, roomID, message.senderID, message)
				unordered_remove(&messages, index)
				steps[2] += 1
			}
			happened = true
		} else if action == 8 && len(messages) > 0 {
			// An operator takes one edit away: the message is handed out again.
			for &message in messages {
				if message.edits > 0 {
					syncTestExec(
						conn,
						"BEGIN; LOCK TABLE chat_messages IN SHARE ROW EXCLUSIVE MODE; " +
						"DELETE FROM chat_message_edits WHERE id = (SELECT max(id) " +
						"FROM chat_message_edits WHERE message_id = %d); UPDATE chat_messages " +
						"SET edit_count = edit_count - 1, edited_at = (SELECT max(created_at) " +
						"FROM chat_message_edits WHERE message_id = %d) WHERE id = %d; COMMIT",
						message.messageID,
						message.messageID,
						message.messageID,
					)
					message.edits -= 1
					steps[3] += 1
					break
				}
			}
		} else if action == 9 && userID != users[0] {
			if member(conn, roomID, userID) {
				syncTestExec(
					conn,
					"DELETE FROM room_members WHERE room_id = %d AND user_id = %d",
					roomID,
					userID,
				)
				steps[5] += 1
			}
		} else if action >= 10 && !member(conn, roomID, userID) {
			// Sometimes with a clock that went back: such a member reads what was written
			// "after" they joined, so the numbers must start low enough.
			ago := rand.int_max(3) == 0 ? "200 milliseconds" : "0 seconds"
			syncTestJoin(conn, roomID, userID, ago)
			steps[4] += 1
		}

		for account, index in users {
			for place in rooms {
				if place != roomID && step % 20 != 19 {
					continue
				}
				isMember := member(conn, place, account)
				last := syncTestLastChange(conn, account, place)
				items := syncTestRoomItems(conn, account, place)
				expected := !isMember ? -1 : syncTestLast(items)
				assert(
					last == expected,
					fmt.tprintf(
						"step %d: expected room %d's lastChangeId %d for user %d, got %d",
						step, place, expected, account, last,
					),
				)
				if !isMember || place == rooms[2] {
					page := syncTestPage(conn, account, place, 0, 0)
					assert(
						page.refused && page.upTo == 0 && len(page.items) == 0,
						fmt.tprintf("step %d: expected a refusal, got %v", step, page),
					)
					continue
				}
				synced := syncTestAll(conn, account, place, 0, limit = 7)
				assert(
					synced == items,
					fmt.tprintf(
						"step %d: user %d in room %d: expected %q, got %q",
						step, account, place, items, synced,
					),
				)
			}
			if !happened {
				continue
			}
			position, isReader := slice.linear_search(change.readers, account)
			now := syncTestRoomItems(conn, account, roomID)
			if sealed {
				assert(
					isReader == (now != before[index]),
					fmt.tprintf("step %d: expected exactly the readers told", step),
				)
			}
			if !isReader {
				continue
			}
			told += 1
			previous := change.previous[position]
			assert(
				previous == syncTestLast(before[index]) &&
				change.changeID == (sealed ? syncTestLast(now) : 0),
				fmt.tprintf(
					"step %d: user %d was told %d after %d, expected %d after %d",
					step, account, change.changeID, previous,
					syncTestLast(now), syncTestLast(before[index]),
				),
			)
		}
	}
	for count, index in steps {
		assert(count > 2, fmt.tprintf("expected every kind of step, got %v (%d)", steps, index))
	}
	assert(told > 100, fmt.tprintf("expected live changes to be told, got %d", told))
}

// One direct message with a real envelope, or a plaintext one.
@(private = "file")
syncTestDirectPost :: proc(
	conn: pg.Conn,
	serverKey: common.IdentityPublicKeyBytes,
	sender, recipient: ServerTestAccount,
	sealed := true,
) -> (
	posted: SyncTestChange,
	told: common.MessageChange,
) {
	request := common.DatabasePostDirectMessageRequest {
		senderId                = sender.userID,
		recipientId             = recipient.userID,
		clientMessageId         = databaseTestClientMessageID(),
		serverIdentityPublicKey = serverKey,
		senderIdentityPublicKey = sender.identityPublicKey,
	}
	request = serverTestSignedBy(request, sender.identityPrivateKey)
	if sealed {
		request.envelope = serverTestDirectEnvelope(
			serverKey,
			sender,
			recipient,
			request.clientMessageId,
			"sealed",
		)
	} else {
		request.content = "plain"
		request.signature = DATABASE_TEST_SIGNATURE
	}
	defer delete(request.envelope)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabasePostDirectMessageResult)
	assert(
		response.success && ok && result.outcome == .Stored,
		fmt.tprintf("expected the direct message stored: %s %v", response.message, result),
	)
	posted.messageID = result.storedMessage.id
	posted.clientMessageID = request.clientMessageId
	return posted, result.change
}

@(private = "file")
syncTestDirectChange :: proc(
	conn: pg.Conn,
	serverKey: common.IdentityPublicKeyBytes,
	author, peer: ServerTestAccount,
	message: SyncTestChange,
	action: common.DatabaseMessageChangeAction,
	sealed := true,
) -> SyncTestChange {
	request := common.DatabaseMessageChangeRequest {
		action                  = action,
		actorUserId             = author.userID,
		peerUserId              = peer.userID,
		messageId               = message.messageID,
		originalClientMessageId = message.clientMessageID,
		signature               = DATABASE_TEST_SIGNATURE,
		serverIdentityPublicKey = serverKey,
		senderIdentityPublicKey = author.identityPublicKey,
	}
	request = serverTestSignedBy(request, author.identityPrivateKey)
	if action == .EditDirect {
		request.clientMessageId = databaseTestClientMessageID()
		if sealed {
			request.signature = {}
			request.sealed = serverTestDirectEnvelope(
				serverKey,
				author,
				peer,
				request.clientMessageId,
				"edited",
				message.clientMessageID,
			)
		} else {
			request.content = "edited"
		}
	}
	defer delete(request.sealed)
	return syncTestChange(conn, request)
}

// The answer to ClientFetchChangedDirects, its entries as "peer:last".
@(private = "file")
syncTestChanged :: proc(
	conn: pg.Conn,
	userID, after: int,
	limit := common.CHANGED_DIRECTS_MAX,
) -> SyncTestPage {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseChangedDirectsRequest{userId = userID, afterChangeId = after, limit = limit},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseChangedDirectsResult)
	assert(response.success && ok, fmt.tprintf("expected the changes: %s", response.message))
	answer := result.answer
	assert(answer.afterChangeId == after, "expected the question repeated")
	items := make([]string, len(answer.entries), context.temp_allocator)
	for entry, index in answer.entries {
		items[index] = fmt.tprintf("%d:%d", entry.peerUserId, entry.lastChangeId)
	}
	return {false, answer.upTo, answer.hasMore, items, answer.historyId}
}

// Random messages, edits and deletes between three accounts, some of them not encrypted: what
// each side is told live, a sync and the list of changed conversations agree with the rule.
@(test)
testDirectSyncMatchesTheRuleAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_direct_model")
	_, serverKey, _ := common.generateIdentityKeyPair()
	accounts: [3]ServerTestAccount
	for &account, index in accounts {
		account = databaseTestAccount(conn, fmt.tprintf("sync-direct-%d", index))
	}
	Message :: struct {
		using change:   SyncTestChange,
		author, peer:   int,
		sealed, edited: bool,
	}
	messages := make([dynamic]Message, 0, 128, context.temp_allocator)
	counts := [6]int{}
	for step in 0 ..< 110 {
		author := rand.int_max(3)
		peer := (author + 1 + rand.int_max(2)) % 3
		before: string
		changeID, previous: int
		expectChange := true
		action := rand.int_max(10)
		if action <= 5 || len(messages) == 0 {
			sealed := rand.int_max(4) > 0
			before = syncTestDirectItems(conn, accounts[author].userID, accounts[peer].userID)
			posted, told := syncTestDirectPost(
				conn,
				serverKey,
				accounts[author],
				accounts[peer],
				sealed,
			)
			append(&messages, Message{posted, author, peer, sealed, false})
			changeID, previous = told.id, told.previousId
			expectChange = sealed
			counts[sealed ? 0 : 1] += 1
		} else {
			index := rand.int_max(len(messages))
			message := messages[index]
			author, peer = message.author, message.peer
			before = syncTestDirectItems(conn, accounts[author].userID, accounts[peer].userID)
			deleting := action >= 8
			changed := syncTestDirectChange(
				conn,
				serverKey,
				accounts[author],
				accounts[peer],
				message,
				deleting ? .DeleteDirect : .EditDirect,
				message.sealed,
			)
			assert(
				len(changed.readers) == 2 &&
				len(changed.previous) == 2 &&
				changed.previous[0] == changed.previous[1],
				fmt.tprintf("expected the same for both sides, got %v", changed),
			)
			changeID, previous = changed.changeID, changed.previous[0]
			// A tombstone does not say whether its message was encrypted, so it counts.
			expectChange = message.sealed || deleting
			counts[deleting ? 4 : (message.sealed ? 2 : 3)] += 1
			messages[index].edited = true
			if deleting {
				unordered_remove(&messages, index)
			}
		}
		now := syncTestDirectItems(conn, accounts[author].userID, accounts[peer].userID)
		assert(
			(now != before) == expectChange &&
			changeID == (expectChange ? syncTestLast(now) : 0) &&
			previous == (expectChange ? syncTestLast(before) : 0),
			fmt.tprintf(
				"step %d: told %d after %d, expected %d after %d",
				step, changeID, previous, syncTestLast(now), syncTestLast(before),
			),
		)
		for account, index in accounts {
			expected := make([dynamic][2]int, 0, 2, context.temp_allocator)
			for other, otherIndex in accounts {
				if index == otherIndex {
					continue
				}
				items := syncTestDirectItems(conn, account.userID, other.userID)
				page := syncTestPage(conn, account.userID, 0, other.userID, 0, 5)
				assert(!page.refused, "expected everyone to know everyone here")
				synced := syncTestAll(conn, account.userID, 0, other.userID, limit = 5)
				assert(
					synced == items,
					fmt.tprintf("step %d: expected %q, got %q", step, items, synced),
				)
				if last := syncTestLast(items); last > 0 {
					append(&expected, [2]int{last, other.userID})
				}
			}
			slice.sort_by(expected[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
			changed := syncTestChanged(conn, account.userID, 0)
			assert(
				len(changed.items) == len(expected) && !changed.hasMore,
				fmt.tprintf("step %d: expected %v, got %v", step, expected, changed),
			)
			for entry, place in expected {
				assert(
					changed.items[place] == fmt.tprintf("%d:%d", entry[1], entry[0]),
					fmt.tprintf("step %d: expected %v, got %v", step, expected, changed),
				)
			}
		}
	}
	assert(
		counts[0] > 5 && counts[1] > 2 && counts[2] > 2 && counts[4] > 2,
		fmt.tprintf("expected every kind of step, got %v", counts),
	)
}

// 250 direct conversations: the pages name every one, one that changes between two pages is named
// again at the end, and every conversation that is named can be synced, also by an account that
// is restricted since and shares no room with the others. A stranger is refused like nobody.
@(test)
testChangedDirectsAreCompleteAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_changed")
	alice := databaseAdminTestUser(conn, "changed-alice")
	stranger := databaseAdminTestUser(conn, "changed-stranger")
	syncTestExec(
		conn,
		"INSERT INTO users (nickname) SELECT 'changed-peer-' || g " +
		"FROM generate_series(1, 250) g; " +
		// Two messages each way, the peers mixed.
		"INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, " +
		"client_message_id, envelope) " +
		"SELECT CASE WHEN (u.id + r) %% 2 = 0 THEN u.id ELSE %d END, " +
		"CASE WHEN (u.id + r) %% 2 = 0 THEN %d ELSE u.id END, '', " +
		"decode(md5(random()::text), 'hex'), '\\x03aa' FROM users u, generate_series(1, 2) r " +
		"WHERE u.nickname LIKE 'changed-peer-%%' ORDER BY r, md5(u.id::text)",
		alice,
		alice,
	)
	firstPage := syncTestChanged(conn, alice, 0, 100)
	assert(
		firstPage.hasMore &&
		len(firstPage.items) == 100 &&
		strings.has_suffix(firstPage.items[99], fmt.tprintf(":%d", firstPage.upTo)),
		fmt.tprintf("expected a full page, got %d up to %d", len(firstPage.items), firstPage.upTo),
	)
	peerOf :: proc(entry: string) -> int {
		peerID, _ := databaseParseTestInt(entry[:strings.index_byte(entry, ':')])
		return peerID
	}
	// The first conversation of the first page and the last one of all change now.
	again := peerOf(firstPage.items[0])
	last := syncTestInt(
		conn,
		"SELECT CASE WHEN sender_user_id = %d THEN recipient_user_id ELSE sender_user_id END" +
		"::text FROM direct_messages ORDER BY change_id DESC LIMIT 1",
		alice,
	)
	for peerID in ([]int{again, last}) {
		syncTestExec(
			conn,
			"UPDATE direct_messages SET content = '', envelope = NULL, deleted_at = now() " +
			"WHERE id = (SELECT min(id) FROM direct_messages WHERE %d IN (sender_user_id, " +
			"recipient_user_id))",
			peerID,
		)
	}
	named := make(map[int]int, 512, context.temp_allocator)
	for entry in firstPage.items {
		named[peerOf(entry)] += 1
	}
	after := firstPage.upTo
	pages := 1
	for {
		page := syncTestChanged(conn, alice, after, 100)
		pages += 1
		for entry in page.items {
			named[peerOf(entry)] += 1
		}
		after = page.upTo
		if !page.hasMore {
			assert(
				strings.has_prefix(page.items[len(page.items) - 1], fmt.tprintf("%d:", last)) &&
				strings.has_prefix(page.items[len(page.items) - 2], fmt.tprintf("%d:", again)),
				fmt.tprintf("expected the two changed ones last, got %v", page.items),
			)
			break
		}
	}
	assert(
		len(named) == 250 && named[again] == 2 && named[last] == 1 && pages == 3,
		fmt.tprintf(
			"expected all 250, the changed one twice, got %d, %d and %d in %d pages",
			len(named), named[again], named[last], pages,
		),
	)
	newest := syncTestInt(conn, "%s", DATABASE_NEWEST_MESSAGE_CHANGE_SQL)
	nothing := syncTestChanged(conn, alice, after)
	assert(
		after == newest && len(nothing.items) == 0 && nothing.upTo == newest && !nothing.hasMore,
		fmt.tprintf("expected nothing after %d, got %v", newest, nothing),
	)

	// Restricted now, without any room: the conversations stay known, the stranger does not.
	syncTestExec(conn, "UPDATE users SET restricted = true WHERE id = %d", alice)
	for peerID in named {
		page := syncTestPage(conn, alice, 0, peerID, 0)
		assert(
			!page.refused && len(page.items) == 2,
			fmt.tprintf("expected the conversation with %d, got %v", peerID, page),
		)
	}
	unknown := syncTestPage(conn, alice, 0, stranger, 0)
	nobody := syncTestPage(conn, alice, 0, 999999, 0)
	itself := syncTestPage(conn, alice, 0, alice, 0)
	assert(
		unknown.refused && nobody.refused && itself.refused && unknown.history == nobody.history,
		fmt.tprintf("expected the same refusals, got %v, %v, %v", unknown, nobody, itself),
	)
	// An account that is not restricted knows the stranger: an empty conversation.
	syncTestExec(conn, "UPDATE users SET restricted = false WHERE id = %d", alice)
	empty := syncTestPage(conn, alice, 0, stranger, 0)
	assert(
		!empty.refused && len(empty.items) == 0 && empty.upTo == newest,
		fmt.tprintf("expected an empty conversation, got %v", empty),
	)
	itself = syncTestPage(conn, alice, 0, alice, 0)
	assert(itself.refused, "expected no conversation with oneself")
}

// What a second connection does while the first holds a transaction open.
@(private = "file")
SyncTestWaiter :: struct {
	conn:    pg.Conn,
	userID:  int,
	roomID:  int,
	after:   int,
	posting: bool, // post a message instead of asking for a page
	items:   [64]int, // the page's change numbers
	count:   int,
	upTo:    int,
	posted:  common.MessageChange,
	done:    bool,
}

@(private = "file")
syncTestWaiterRun :: proc(waiter: ^SyncTestWaiter) {
	defer free_all(context.temp_allocator)
	if waiter.posting {
		change := syncTestPost(waiter.conn, waiter.roomID, waiter.userID)
		position, _ := slice.linear_search(change.readers, waiter.userID)
		waiter.posted = {change.changeID, change.previous[position]}
	} else {
		response := databaseExecuteRequest(
			waiter.conn,
			common.DatabaseSyncMessagesRequest {
				userId = waiter.userID,
				request = {waiter.roomID, 0, waiter.after, common.SYNC_PAGE_MAX_ITEMS},
			},
		)
		defer IPC__database_query_response_deinit(response)
		result, _ := response.result.(common.DatabaseSyncMessagesResult)
		for item, index in result.answer.items {
			waiter.items[index] = item.changeId
			waiter.count += 1
		}
		waiter.upTo = result.answer.upTo
	}
	waiter.done = true
}

@(private = "file")
SYNC_TEST_ROW_SQL ::
	"INSERT INTO chat_messages (room_id, sender_user_id, content, sealed, client_message_id, " +
	"epoch, chain_id, chain_index) VALUES (%d, %d, '', '\\x0207', decode(md5(random()::text), " +
	"'hex'), 2, decode(md5(random()::text), 'hex'), 0)"

// Whether some connection waits for an advisory lock or a table (granted = false).
@(private = "file")
syncTestSomeoneWaits :: proc(conn: pg.Conn, waiter: pg.Conn) -> bool {
	for _ in 0 ..< 100 {
		waiting := databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = %d AND NOT granted)::text",
				pg.backend_pid(waiter),
			),
		)
		if waiting == "true" {
			return true
		}
		time.sleep(20 * time.Millisecond)
	}
	return false
}

// Two sessions that commit in the other order than their numbers: whoever asks meanwhile waits,
// and is told both. Without the lock the same steps make a client step over a message for good,
// which the last part shows, so that this test is known to see it.
@(test)
testChangeNumbersCommitInOrderAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := syncTestOpen(t, "sync_order")
	early := syncTestSecond(t, schema)
	late := syncTestSecond(t, schema)
	alice := databaseAdminTestUser(conn, "order-alice")
	roomID := syncTestRoom(conn, "order", true, SYNC_TEST_FULL, alice)
	first := syncTestPost(conn, roomID, alice)

	// A reader: the early session has a number and has not committed.
	syncTestExec(early, "BEGIN; " + SYNC_TEST_ROW_SQL, roomID, alice)
	reader := SyncTestWaiter {
		conn   = late,
		userID = alice,
		roomID = roomID,
		after  = first.changeID,
	}
	worker := thread.create_and_start_with_poly_data(&reader, syncTestWaiterRun)
	waited := syncTestSomeoneWaits(conn, late)
	early2 := reader.done
	syncTestExec(early, "COMMIT")
	thread.join(worker)
	thread.destroy(worker)
	assert(waited && !early2, "expected the reader to wait for the open transaction")
	newest := syncTestInt(conn, "%s", DATABASE_NEWEST_MESSAGE_CHANGE_SQL)
	assert(
		reader.count == 1 && reader.items[0] == newest && reader.upTo == newest,
		fmt.tprintf("expected the reader told of %d, got %v", newest, reader),
	)

	// A writer: it gets its number only after the other session's commit.
	syncTestExec(early, "BEGIN; " + SYNC_TEST_ROW_SQL, roomID, alice)
	writer := SyncTestWaiter {
		conn    = late,
		userID  = alice,
		roomID  = roomID,
		posting = true,
	}
	worker = thread.create_and_start_with_poly_data(&writer, syncTestWaiterRun)
	waited = syncTestSomeoneWaits(conn, late)
	before := syncTestStoredAfter(conn, roomID, newest)
	syncTestExec(early, "COMMIT")
	thread.join(worker)
	thread.destroy(worker)
	assert(waited && before == 0, "expected the writer to wait and nothing to be visible yet")
	assert(
		writer.posted.id == newest + 2,
		fmt.tprintf("expected the writer's number after %d, got %v", newest + 1, writer.posted),
	)

	// An operator's script that locks the tables first, as those in deploy/sql do: a message
	// that is stored meanwhile knows of its change.
	target := syncTestPost(conn, roomID, alice)
	syncTestExec(
		early,
		"BEGIN; LOCK TABLE chat_messages IN SHARE ROW EXCLUSIVE MODE; UPDATE chat_messages " +
		"SET sealed = NULL, deleted_at = now() WHERE id = %d",
		target.messageID,
	)
	tombstone := syncTestInt(
		early,
		"SELECT change_id::text FROM chat_messages WHERE id = %d",
		target.messageID,
	)
	writer = {
		conn    = late,
		userID  = alice,
		roomID  = roomID,
		posting = true,
	}
	worker = thread.create_and_start_with_poly_data(&writer, syncTestWaiterRun)
	waited = syncTestSomeoneWaits(conn, late)
	syncTestExec(early, "COMMIT")
	thread.join(worker)
	thread.destroy(worker)
	assert(
		waited && writer.posted.previousId == tombstone && writer.posted.id > tombstone,
		fmt.tprintf("expected %d before the new message, got %v", tombstone, writer.posted),
	)

	// The control: without the lock the later number is seen first, and the earlier one never.
	syncTestExec(
		conn,
		"CREATE OR REPLACE FUNCTION haychat_next_message_change() RETURNS BIGINT " +
		"LANGUAGE plpgsql AS $$ BEGIN RETURN nextval('message_changes'); END $$",
	)
	cursor := syncTestPage(conn, alice, roomID, 0, 0).upTo
	syncTestExec(early, "BEGIN; " + SYNC_TEST_ROW_SQL, roomID, alice)
	syncTestExec(late, SYNC_TEST_ROW_SQL, roomID, alice)
	skipping := syncTestPage(conn, alice, roomID, 0, cursor)
	syncTestExec(early, "COMMIT")
	missed := syncTestPage(conn, alice, roomID, 0, skipping.upTo)
	assert(
		len(skipping.items) == 1 && len(missed.items) == 0 && skipping.upTo == cursor + 2,
		fmt.tprintf("expected the control to lose a message, got %v and %v", skipping, missed),
	)
}

// How many messages of the room are visible after `after`, without waiting for anybody.
@(private = "file")
syncTestStoredAfter :: proc(conn: pg.Conn, roomID, after: int) -> int {
	return syncTestInt(
		conn,
		"SELECT count(*)::text FROM chat_messages WHERE room_id = %d AND change_id > %d",
		roomID,
		after,
	)
}

@(private = "file")
syncTestMarks :: proc(
	conn: pg.Conn,
	userID: int,
	deviceKey: common.IdentityPublicKeyBytes,
	historyID: common.HistoryID,
	marks: ..common.SyncMark,
) -> int {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseSyncMarksRequest {
			userId = userID,
			deviceKey = common.DevicePublicKeyBytes(deviceKey),
			historyId = historyID,
			marks = slice.clone_to_dynamic(marks, context.temp_allocator),
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseSyncMarksResult)
	assert(response.success && ok, fmt.tprintf("expected the marks to run: %s", response.message))
	return result.stored
}

// The stored marks, "rROOM:change:envelope,…,dPEER:change,…" with the owner's name first.
@(private = "file")
syncTestStoredMarks :: proc(conn: pg.Conn) -> string {
	return databaseAdminTestValue(
		conn,
		"SELECT COALESCE(string_agg(mark, ' ' ORDER BY mark), '') FROM (" +
		"SELECT d.user_id || ':r' || k.room_id || ':' || k.change_id || ':' || k.envelope_id " +
		"AS mark FROM room_sync_marks k JOIN user_devices d ON d.id = k.device_id UNION ALL " +
		"SELECT d.user_id || ':d' || k.peer_user_id || ':' || k.change_id " +
		"FROM direct_sync_marks k JOIN user_devices d ON d.id = k.device_id) m",
	)
}

// Marks are the device's own, may go down, and are stored only for this history, up to the
// newest number, in a place the account is in. They go with the device, its key and the room. One
// that says what is stored already writes nothing.
@(test)
testSyncMarksAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_marks")
	_, serverKey, _ := common.generateIdentityKeyPair()
	alice := databaseTestAccount(conn, "marks-alice")
	bob := databaseTestAccount(conn, "marks-bob")
	carol := databaseTestAccount(conn, "marks-carol")
	a, b := alice.userID, bob.userID
	roomID := syncTestRoom(conn, "marks", true, SYNC_TEST_FULL, a, b)
	second := syncTestRoom(conn, "second", true, SYNC_TEST_FROM_JOIN, a)
	elsewhere := syncTestRoom(conn, "elsewhere", true, SYNC_TEST_FULL, b)
	open := syncTestRoom(conn, "open", false, SYNC_TEST_FULL, a, b)
	for _ in 0 ..< 8 {
		syncTestPost(conn, roomID, a)
	}
	syncTestDirectPost(conn, serverKey, bob, alice)
	syncTestDirectPost(conn, serverKey, bob, carol)
	// Four envelopes, the last one in a room that Alice is not in.
	for place in ([]int{roomID, roomID, second, elsewhere}) {
		syncTestExec(
			conn,
			"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
			"recipient_user_ids, envelope) VALUES (%d, 1, %d, decode(repeat('01', 16), 'hex'), " +
			"ARRAY[%d]::bigint[], '\\x01')",
			place, b, a,
		)
	}
	newest := syncTestPage(conn, a, roomID, 0, 0)
	history := newest.history
	expect :: proc(conn: pg.Conn, what: string, stored, expectedStored: int, expected: string) {
		marks := syncTestStoredMarks(conn)
		assert(
			stored == expectedStored && marks == expected,
			fmt.tprintf(
				"%s: expected %d stored and %q, got %d and %q",
				what, expectedStored, expected, stored, marks,
			),
		)
	}

	stored := syncTestMarks(
		conn,
		a,
		alice.identityPublicKey,
		history,
		{roomId = roomID, changeId = 5, envelopeId = 3},
		{peerUserId = b, changeId = 9},
		{roomId = second, changeId = newest.upTo},
		{roomId = elsewhere, changeId = 5}, // not a member
		{roomId = open, changeId = 5}, // not encrypted
		{roomId = 999999, changeId = 5},
		{peerUserId = carol.userID, changeId = 5}, // no conversation
		{peerUserId = a, changeId = 5},
		{peerUserId = 999999, changeId = 5},
	)
	marks := fmt.tprintf("%d:d%d:9 %d:r%d:5:3 %d:r%d:%d:0", a, b, a, roomID, a, second, newest.upTo)
	expect(conn, "only the places the account is in", stored, 3, marks)

	// The same again writes nothing at all, and beside something new only that is written.
	syncTestExec(conn, "UPDATE room_sync_marks SET updated_at = '2020-01-01'")
	syncTestExec(conn, "UPDATE direct_sync_marks SET updated_at = '2020-01-01'")
	expectOld :: proc(conn: pg.Conn, what: string, rooms, directs: int) {
		got := [2]int {
			syncTestInt(
				conn,
				"SELECT count(*)::text FROM room_sync_marks WHERE updated_at < '2021-01-01'",
			),
			syncTestInt(
				conn,
				"SELECT count(*)::text FROM direct_sync_marks WHERE updated_at < '2021-01-01'",
			),
		}
		assert(
			got == {rooms, directs},
			fmt.tprintf("%s: expected %d and %d untouched, got %v", what, rooms, directs, got),
		)
	}
	stored = syncTestMarks(
		conn,
		a,
		alice.identityPublicKey,
		history,
		{roomId = roomID, changeId = 5, envelopeId = 3},
		{peerUserId = b, changeId = 9},
		{roomId = second, changeId = newest.upTo},
	)
	expect(conn, "the same marks again", stored, 0, marks)
	expectOld(conn, "the same marks again", 2, 1)
	// An envelope ID above the newest one there is counts as that one's.
	last := syncTestInt(conn, "SELECT max(id)::text FROM room_key_envelopes")
	stored = syncTestMarks(
		conn,
		a,
		alice.identityPublicKey,
		history,
		{roomId = roomID, changeId = 5, envelopeId = 1 << 40},
		{roomId = second, changeId = newest.upTo},
		{peerUserId = b, changeId = 9},
	)
	marks = fmt.tprintf(
		"%d:d%d:9 %d:r%d:5:%d %d:r%d:%d:0", a, b, a, roomID, last, a, second, newest.upTo,
	)
	expect(conn, "an envelope that is not there", stored, 1, marks)
	expectOld(conn, "an envelope that is not there", 1, 1)
	stored = syncTestMarks(
		conn,
		a,
		alice.identityPublicKey,
		history,
		{roomId = roomID, changeId = 5, envelopeId = last + 1},
	)
	expect(conn, "another one that is not there", stored, 0, marks)

	// Lower is stored too, one above the newest number is not, and the old one stays then.
	stored = syncTestMarks(
		conn,
		a,
		alice.identityPublicKey,
		history,
		{roomId = roomID, changeId = 2, envelopeId = 1},
		{peerUserId = b, changeId = newest.upTo + 1},
		{roomId = second, changeId = newest.upTo + 1},
	)
	marks = fmt.tprintf("%d:d%d:9 %d:r%d:2:1 %d:r%d:%d:0", a, b, a, roomID, a, second, newest.upTo)
	expect(conn, "a mark that goes down", stored, 1, marks)

	// The same for a direct conversation, down and up again.
	for changeID in ([]int{4, 9}) {
		mark := common.SyncMark {
			peerUserId = b,
			changeId   = changeID,
		}
		stored = syncTestMarks(conn, a, alice.identityPublicKey, history, mark)
		moved, _ := strings.replace(
			marks,
			fmt.tprintf(":d%d:9", b),
			fmt.tprintf(":d%d:%d", b, changeID),
			1,
			context.temp_allocator,
		)
		expect(conn, "a direct mark that moves", stored, 1, moved)
	}

	// Another history, another device of nobody, and somebody else's device: nothing.
	other := history
	other[3] ~= 1
	mark := common.SyncMark{roomId = roomID, changeId = 7}
	stored = syncTestMarks(conn, a, alice.identityPublicKey, other, mark)
	expect(conn, "another history", stored, 0, marks)
	stored = syncTestMarks(conn, a, alice.identityPublicKey, {}, mark)
	expect(conn, "no history", stored, 0, marks)
	stored = syncTestMarks(conn, a, bob.identityPublicKey, history, mark)
	expect(conn, "another account's device", stored, 0, marks)

	// Bob's marks are his own.
	stored = syncTestMarks(conn, b, bob.identityPublicKey, history, mark)
	marks = fmt.tprintf("%s %d:r%d:7:0", marks, b, roomID)
	expect(conn, "a second account", stored, 1, marks)

	// Banned while the marks were on their way.
	syncTestExec(conn, "UPDATE users SET banned_at = now() WHERE id = %d", b)
	stored = syncTestMarks(conn, b, bob.identityPublicKey, history, {roomId = roomID, changeId = 8})
	expect(conn, "a banned account", stored, 0, marks)
	syncTestExec(conn, "UPDATE users SET banned_at = NULL WHERE id = %d", b)

	// The account gets a new key, and its first device with it (migration 28): the row is another
	// device then, and starts without marks.
	syncTestExec(
		conn,
		"UPDATE users SET public_key = decode(repeat('5a', 32), 'hex') WHERE id = %d",
		b,
	)
	marks = fmt.tprintf("%d:d%d:9 %d:r%d:2:1 %d:r%d:%d:0", a, b, a, roomID, a, second, newest.upTo)
	expect(conn, "a device with a new key", 0, 0, marks)
	// Something else in the row changes: the marks stay.
	syncTestExec(conn, "UPDATE user_devices SET sign_in_given = sign_in_given + 1")
	syncTestExec(conn, "UPDATE user_devices SET device_key = device_key, removed_at = removed_at")
	expect(conn, "the same device", 0, 0, marks)

	// The room goes, then the device.
	syncTestExec(conn, "DELETE FROM rooms WHERE id = %d", second)
	marks = fmt.tprintf("%d:d%d:9 %d:r%d:2:1", a, b, a, roomID)
	expect(conn, "a deleted room", 0, 0, marks)
	syncTestExec(conn, "UPDATE user_devices SET removed_at = 1700000000 WHERE user_id = %d", a)
	stored = syncTestMarks(conn, a, alice.identityPublicKey, history, mark)
	expect(conn, "a removed device", stored, 0, "")
}

// omitSealed: the same page without the sealed bytes of messages and of their latest edits, and
// each row says that the server left something out. Everything else is the same.
@(test)
testHistoryWithoutSealedBytesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_omit")
	_, serverKey, _ := common.generateIdentityKeyPair()
	alice := databaseTestAccount(conn, "omit-alice")
	bob := databaseTestAccount(conn, "omit-bob")
	a, b := alice.userID, bob.userID
	roomID := syncTestRoom(conn, "omit", true, SYNC_TEST_FULL, a, b)
	open := syncTestRoom(conn, "omit-open", false, SYNC_TEST_FULL, a, b)
	for place in ([]int{roomID, open}) {
		sealed := place == roomID
		syncTestPost(conn, place, a, sealed)
		edited := syncTestPost(conn, place, a, sealed)
		syncTestEdit(conn, place, a, edited, sealed)
		syncTestDelete(conn, place, a, syncTestPost(conn, place, a, sealed))
	}
	for sealed in ([]bool{true, false}) {
		syncTestDirectPost(conn, serverKey, alice, bob, sealed)
		edited, _ := syncTestDirectPost(conn, serverKey, alice, bob, sealed)
		syncTestDirectChange(conn, serverKey, alice, bob, edited, .EditDirect, sealed)
		gone, _ := syncTestDirectPost(conn, serverKey, alice, bob, sealed)
		syncTestDirectChange(conn, serverKey, alice, bob, gone, .DeleteDirect, sealed)
	}

	// Each row as text without its sealed bytes, and those apart: "sealed/editSealed/omitted".
	roomPage :: proc(conn: pg.Conn, roomID, userID: int, omit: bool) -> (rest, sealed: string) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRoomHistoryRequest {
				roomId = roomID,
				userId = userID,
				limit = 50,
				omitSealed = omit,
			},
		)
		defer IPC__database_query_response_deinit(response)
		history := response.result.(common.DatabaseRoomHistoryResult)
		restText := strings.builder_make(context.temp_allocator)
		sealedText := strings.builder_make(context.temp_allocator)
		for message in history.messages {
			row := message
			fmt.sbprintf(
				&sealedText,
				"%d/%d/%v ",
				len(row.sealed),
				len(row.lastEdit.sealed),
				row.sealedOmitted,
			)
			row.sealed, row.lastEdit.sealed, row.sealedOmitted = nil, nil, false
			fmt.sbprint(&restText, row)
		}
		return strings.to_string(restText), strings.trim_space(strings.to_string(sealedText))
	}
	directPage :: proc(conn: pg.Conn, userID, peerID: int, omit: bool) -> (rest, sealed: string) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseDirectHistoryRequest {
				userId = userID,
				peerUserId = peerID,
				limit = 50,
				omitSealed = omit,
			},
		)
		defer IPC__database_query_response_deinit(response)
		history := response.result.(common.DatabaseDirectHistoryResult)
		restText := strings.builder_make(context.temp_allocator)
		sealedText := strings.builder_make(context.temp_allocator)
		for message in history.messages {
			row := message
			fmt.sbprintf(
				&sealedText,
				"%v/%v/%v ",
				len(row.envelope) > 0,
				len(row.lastEdit.sealed) > 0,
				row.sealedOmitted,
			)
			row.envelope, row.lastEdit.sealed, row.sealedOmitted = nil, nil, false
			fmt.sbprint(&restText, row)
		}
		return strings.to_string(restText), strings.trim_space(strings.to_string(sealedText))
	}
	Expectation :: struct {
		roomID:         int,
		whole, omitted: string,
	}
	for expected in ([]Expectation {
			{roomID, "3/0/false 3/3/false 0/0/false", "0/0/true 0/0/true 0/0/false"},
			{open, "0/0/false 0/0/false 0/0/false", "0/0/false 0/0/false 0/0/false"},
		}) {
		wholeRest, whole := roomPage(conn, expected.roomID, b, false)
		omittedRest, omitted := roomPage(conn, expected.roomID, b, true)
		assert(
			whole == expected.whole && omitted == expected.omitted,
			fmt.tprintf("room %d: got %q and %q", expected.roomID, whole, omitted),
		)
		assert(
			wholeRest == omittedRest && len(wholeRest) > 0,
			fmt.tprintf("expected the same rows, got\n%s\nand\n%s", wholeRest, omittedRest),
		)
	}
	wholeRest, whole := directPage(conn, b, a, false)
	omittedRest, omitted := directPage(conn, b, a, true)
	assert(
		whole ==
			"true/false/false true/true/false false/false/false false/false/false " +
			"false/false/false false/false/false" &&
		omitted ==
			"false/false/true false/false/true false/false/false false/false/false " +
			"false/false/false false/false/false",
		fmt.tprintf("direct: got %q and %q", whole, omitted),
	)
	assert(
		wholeRest == omittedRest && len(wholeRest) > 0,
		fmt.tprintf("expected the same rows, got\n%s\nand\n%s", wholeRest, omittedRest),
	)
}

// The history's name comes with every sign-in, is the one of a sync and of the changed
// conversations, and deploy/sql/new-history-id.sql makes another one.
@(test)
testHistoryIDAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_history_id")
	_, publicKey, _ := common.generateIdentityKeyPair()
	signIn :: proc(conn: pg.Conn, key: common.IdentityPublicKeyBytes) -> (common.HistoryID, int) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseUserIdentityRequest {
				nickname = "history-alice",
				publicKey = key,
				deviceKey = common.DevicePublicKeyBytes(key),
			},
		)
		defer IPC__database_query_response_deinit(response)
		identity, ok := response.result.(common.DatabaseUserIdentityResult)
		assert(response.success && ok && identity.userId > 0, "expected a sign-in")
		return identity.device.historyId, identity.userId
	}
	first, userID := signIn(conn, publicKey)
	again, _ := signIn(conn, publicKey)
	roomID := syncTestRoom(conn, "history", true, SYNC_TEST_FULL, userID)
	assert(
		first != {} &&
		first == again &&
		syncTestPage(conn, userID, roomID, 0, 0).history == first &&
		syncTestPage(conn, userID, 999999, 0, 0).history == first &&
		syncTestChanged(conn, userID, 0).history == first,
		fmt.tprintf("expected one name everywhere, got %v and %v", first, again),
	)

	// The helper's block as it is in the file.
	helper := #load("../deploy/sql/new-history-id.sql", string)
	start := strings.index(helper, "DO $$")
	end := strings.index(helper, "END\n$$;")
	assert(start > 0 && end > start, "expected one DO block in the helper")
	syncTestPost(conn, roomID, userID)
	databaseDefaultRoomTestExec(conn, "new-history-id.sql", helper[start:end + len("END\n$$;")])
	renamed, _ := signIn(conn, publicKey)
	page := syncTestPage(conn, userID, roomID, 0, 0)
	assert(
		renamed != first && renamed != {} && page.history == renamed && len(page.items) == 1,
		fmt.tprintf("expected another name and the same messages, got %v and %v", renamed, page),
	)
}

// A row that is no item, as only somebody's SQL can make one: the page is not given out without it,
// because the client would take it for something it has. The answer says which one it was, for the
// log, and a page that ends before it is given out.
@(test)
testUnreadableSyncItemFailsItsPageAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_unreadable")
	_, serverKey, _ := common.generateIdentityKeyPair()
	alice := databaseTestAccount(conn, "unreadable-alice")
	bob := databaseTestAccount(conn, "unreadable-bob")
	a, b := alice.userID, bob.userID
	roomID := syncTestRoom(conn, "unreadable", true, SYNC_TEST_FULL, a, b)
	first := syncTestPost(conn, roomID, a)
	broken := syncTestPost(conn, roomID, a)
	syncTestPost(conn, roomID, a)
	syncTestDirectPost(conn, serverKey, alice, bob)
	brokenDirect, told := syncTestDirectPost(conn, serverKey, bob, alice)
	for table in ([]string{"chat_messages", "direct_messages"}) {
		syncTestExec(
			conn,
			"ALTER TABLE %s DROP CONSTRAINT %s_content_or_%s",
			table, table, table == "chat_messages" ? "sealed" : "envelope",
		)
	}
	syncTestExec(conn, "UPDATE chat_messages SET sealed = '' WHERE id = %d", broken.messageID)
	syncTestExec(
		conn,
		"UPDATE direct_messages SET envelope = '' WHERE id = %d",
		brokenDirect.messageID,
	)
	expectFailure :: proc(
		conn: pg.Conn,
		userID: int,
		request: common.ClientSyncMessagesPayload,
		expected: string,
	) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseSyncMessagesRequest{userId = userID, request = request},
		)
		defer IPC__database_query_response_deinit(response)
		assert(
			!response.success && response.result == nil && response.message == expected,
			fmt.tprintf("expected %q, got %v %q", expected, response.success, response.message),
		)
	}
	expectFailure(
		conn,
		b,
		{roomId = roomID, limit = 50},
		fmt.tprintf(
			"Change %d of room %d cannot be read; its members cannot sync the room",
			broken.changeID, roomID,
		),
	)
	expectFailure(
		conn,
		a,
		{peerUserId = b, limit = 50},
		fmt.tprintf(
			"Change %d of the direct conversation of users %d and %d cannot be read; " +
			"they cannot sync it",
			told.id, a, b,
		),
	)
	page := syncTestPage(conn, b, roomID, 0, 0, limit = 1)
	assert(
		page.hasMore && page.upTo == first.changeID && len(page.items) == 1,
		fmt.tprintf("expected the page before the broken item, got %v", page),
	)
	page = syncTestPage(conn, b, roomID, 0, broken.changeID)
	assert(len(page.items) == 1, fmt.tprintf("expected the item after it, got %v", page))
}

// ServerRoomKeys.upTo: the last envelope's ID on a full page, then the newest ID of all rooms,
// also when the requester has no envelope there; never below what was asked after.
@(test)
testRoomKeysSayHowFarTheyGoAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_room_keys")
	alice := databaseAdminTestUser(conn, "upto-alice")
	bob := databaseAdminTestUser(conn, "upto-bob")
	roomID := syncTestRoom(conn, "upto", true, SYNC_TEST_FULL, alice, bob)
	other := syncTestRoom(conn, "upto-other", true, SYNC_TEST_FULL, alice)
	fetch :: proc(conn: pg.Conn, userID, roomID, after: int) -> (count, upTo: int, more: bool) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseFetchRoomKeysRequest {
				userId = userID,
				roomId = roomID,
				afterId = after,
				reader = databaseTestReader(conn, userID),
			},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseFetchRoomKeysResult)
		assert(response.success && ok, "expected the room keys")
		return len(result.envelopes), result.upTo, result.hasMore
	}
	expect :: proc(what: string, count, upTo: int, more: bool, wanted: [2]int, wantedMore: bool) {
		assert(
			[2]int{count, upTo} == wanted && more == wantedMore,
			fmt.tprintf("%s: got %d up to %d, %v", what, count, upTo, more),
		)
	}
	{
		count, upTo, more := fetch(conn, alice, roomID, 0)
		expect("no envelope at all", count, upTo, more, {0, 0}, false)
	}
	// 40 for alice alone, every one followed by one for bob, and one in the other room.
	MAX :: common.ROOM_KEYS_FETCH_MAX_ENVELOPES
	for roomAndCount in ([][2]int{{roomID, 2 * (MAX + 8)}, {other, 1}}) {
		syncTestExec(
			conn,
			"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
			"recipient_user_ids, envelope) SELECT %d, 1, %d, decode(md5(g::text), 'hex'), " +
			"ARRAY[CASE WHEN g %% 2 = 1 THEN %d ELSE %d END]::bigint[], '\\x01' " +
			"FROM generate_series(1, %d) g ORDER BY g",
			roomAndCount[0], alice, alice, bob, roomAndCount[1],
		)
	}
	newest := 2 * (MAX + 8) + 1
	{
		count, upTo, more := fetch(conn, alice, roomID, 0)
		expect("a full page", count, upTo, more, {MAX, 2 * MAX - 1}, true)
	}
	{
		count, upTo, more := fetch(conn, alice, roomID, 2 * MAX - 1)
		expect("the last page", count, upTo, more, {8, newest}, false)
	}
	{
		count, upTo, more := fetch(conn, alice, roomID, newest)
		expect("nothing new", count, upTo, more, {0, newest}, false)
	}
	{
		count, upTo, more := fetch(conn, alice, roomID, newest + 5)
		expect("after a truncation", count, upTo, more, {0, newest + 5}, false)
	}
	{
		count, upTo, more := fetch(conn, bob, other, 0)
		expect("not a member", count, upTo, more, {0, 0}, false)
	}
}

// room_members.joined_change_id only saves reading: it lies below everything that a member of an
// encrypted From join room may see, however their joined_at got there, and close below it. In
// every other room it is 0.
@(test)
testJoinedNumberLiesBelowWhatAMemberSeesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_joined")
	alice := databaseAdminTestUser(conn, "joined-alice")
	bob := databaseAdminTestUser(conn, "joined-bob")
	carol := databaseAdminTestUser(conn, "joined-carol")
	room := syncTestRoom(conn, "joined-room", true, SYNC_TEST_FROM_JOIN)
	syncTestJoin(conn, room, alice, "4 hours")
	messages: [3]SyncTestChange
	for &message, index in messages {
		message = syncTestPost(conn, room, alice)
		// 3, 2 and 1 hours ago.
		syncTestExec(
			conn,
			"UPDATE chat_messages SET created_at = now() - interval '%d hours' WHERE id = %d",
			len(messages) - index,
			message.messageID,
		)
	}
	expect :: proc(conn: pg.Conn, what: string, roomID, userID, expected: int) {
		joined := syncTestInt(
			conn,
			"SELECT joined_change_id::text FROM room_members WHERE room_id = %d AND user_id = %d",
			roomID,
			userID,
		)
		assert(joined == expected, fmt.tprintf("%s: expected %d, got %d", what, expected, joined))
	}
	newest := messages[2].changeID
	syncTestJoin(conn, room, bob)
	expect(conn, "joined after everything", room, bob, newest)
	assert(len(syncTestPage(conn, bob, room, 0, 0).items) == 0, "expected nothing for bob")
	// Joined between the first and the second message, as after a repair of the member log.
	syncTestJoin(conn, room, carol, "150 minutes")
	expect(conn, "joined in the past", room, carol, messages[1].changeID - 1)
	page := syncTestPage(conn, carol, room, 0, 0)
	assert(len(page.items) == 2, fmt.tprintf("expected two for carol, got %v", page.items))
	// joined_at set back by hand.
	syncTestExec(
		conn,
		"UPDATE room_members SET joined_at = now() - interval '90 minutes' " +
		"WHERE room_id = %d AND user_id = %d",
		room,
		bob,
	)
	expect(conn, "set back", room, bob, messages[2].changeID - 1)
	page = syncTestPage(conn, bob, room, 0, 0)
	assert(len(page.items) == 1, fmt.tprintf("expected one for bob now, got %v", page.items))

	full := syncTestRoom(conn, "joined-full", true, SYNC_TEST_FULL, alice)
	_ = syncTestPost(conn, full, alice)
	syncTestJoin(conn, full, bob)
	expect(conn, "a Full history room", full, bob, 0)
	open := syncTestRoom(conn, "joined-open", false, SYNC_TEST_FROM_JOIN, alice)
	_ = syncTestPost(conn, open, alice, sealed = false)
	syncTestJoin(conn, open, bob)
	expect(conn, "an unencrypted room", open, bob, 0)
}

// #420: a message that lost an edit has a number above those of the edits it still has. Somebody
// whose joined_at lies before it, but who is only written now, may read them all the same.
@(test)
testJoinedNumberLiesBelowTheEditsOfAMessageAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_joined_edits")
	alice := databaseAdminTestUser(conn, "joined-alice")
	bob := databaseAdminTestUser(conn, "joined-bob")
	room := syncTestRoom(conn, "joined-room", true, SYNC_TEST_FROM_JOIN)
	syncTestJoin(conn, room, alice, "4 hours")
	old := syncTestPost(conn, room, alice)
	syncTestExec(
		conn,
		"UPDATE chat_messages SET created_at = now() - interval '3 hours' WHERE id = %d",
		old.messageID,
	)
	message := syncTestPost(conn, room, alice)
	// An edit of a message from before bob joined is no reason to begin lower.
	_ = syncTestEdit(conn, room, alice, old)
	first := syncTestEdit(conn, room, alice, message)
	second := syncTestEdit(conn, room, alice, message)
	syncTestExec(
		conn,
		"DELETE FROM chat_message_edits WHERE change_id = %d; " +
		"UPDATE chat_messages SET edit_count = 1 WHERE id = %d",
		second.changeID,
		message.messageID,
	)
	syncTestJoin(conn, room, bob, "1 hour")
	joined := syncTestInt(
		conn,
		"SELECT joined_change_id::text FROM room_members WHERE room_id = %d AND user_id = %d",
		room,
		bob,
	)
	assert(
		joined == first.changeID - 1,
		fmt.tprintf("expected bob to begin at %d, got %d", first.changeID - 1, joined),
	)
	page := syncTestPage(conn, bob, room, 0, 0)
	assert(len(page.items) == 2, fmt.tprintf("expected the edit and its message, got %v", page))
}

// A message gets a new number when it is deleted or loses edits (deploy/sql/truncate-room-log.sql
// and delete-v1-history.sql take some away), whoever writes the statement, and never for anything
// else: a new edit has a number of its own.
@(test)
testMessagesGetANewNumberForWhatTheyLoseAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_lose")
	alice := databaseAdminTestUser(conn, "lose-alice")
	bob := databaseAdminTestUser(conn, "lose-bob")
	room := syncTestRoom(conn, "lose-room", true, SYNC_TEST_FULL, alice, bob)
	message := syncTestPost(conn, room, alice)
	syncTestExec(
		conn,
		"INSERT INTO direct_messages (id, sender_user_id, recipient_user_id, content, " +
		"client_message_id, envelope) OVERRIDING SYSTEM VALUE " +
		"VALUES (%d, %d, %d, '', decode(md5('lose'), 'hex'), '\\x03aa')",
		message.messageID,
		alice,
		bob,
	)
	for table in ([]string{"chat_messages", "direct_messages"}) {
		number :: proc(conn: pg.Conn, table: string, id: int) -> int {
			return syncTestInt(conn, "SELECT change_id::text FROM %s WHERE id = %d", table, id)
		}
		step :: proc(conn: pg.Conn, table: string, id: int, change: string, renumbered: bool) {
			before := number(conn, table, id)
			syncTestExec(conn, "UPDATE %s SET %s WHERE id = %d", table, change, id)
			after, newest := number(conn, table, id), 0
			newest = syncTestInt(conn, DATABASE_NEWEST_MESSAGE_CHANGE_SQL)
			assert(
				renumbered ? after > before && after == newest : after == before,
				fmt.tprintf("%s, %s: %d became %d of %d", table, change, before, after, newest),
			)
		}
		id := message.messageID
		step(conn, table, id, "edit_count = 2, edited_at = now()", false)
		step(conn, table, id, "attachment_count = attachment_count", false)
		step(conn, table, id, "edit_count = 1", true)
		step(conn, table, id, "edit_count = 0, edited_at = NULL", true)
	}
}

// The lock's key is written twice, as the server's and as the functions' that a database has for
// good (migration 31): neither may change.
@(test)
testMessageChangeLockKeyIsPinned :: proc(t: ^testing.T) {
	_ = t
	assert(
		DATABASE_MESSAGE_CHANGE_LOCK_KEY == 5215583173892731907 &&
		DATABASE_MESSAGE_CHANGE_LOCK_KEY_SQL == "5215583173892731907",
		"expected the lock key of migration 31",
	)
}

// Whoever hands out an encrypted message hands out the stored bytes, and each edit its own: the
// history page and the conversation list with the newest edit, the list of edits, and a sync. For
// direct messages all four read them the same way (DATABASE_DIRECT_SEALED_*).
@(test)
testSealedBytesAreTheStoredOnesEverywhereAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := syncTestOpen(t, "sync_bytes")
	_, serverKey, _ := common.generateIdentityKeyPair()
	alice := databaseTestAccount(conn, "bytes-alice")
	bob := databaseTestAccount(conn, "bytes-bob")
	a, b := alice.userID, bob.userID
	roomID := syncTestRoom(conn, "bytes", true, SYNC_TEST_FULL, a, b)
	inRoom := syncTestPost(conn, roomID, a)
	syncTestEdit(conn, roomID, a, inRoom)
	syncTestEdit(conn, roomID, a, inRoom)
	// syncTestEdit gives every edit the same bytes.
	syncTestExec(conn, "UPDATE chat_message_edits SET sealed = sealed || int8send(id)")
	direct, _ := syncTestDirectPost(conn, serverKey, alice, bob)
	syncTestDirectChange(conn, serverKey, alice, bob, direct, .EditDirect)
	syncTestDirectChange(conn, serverKey, alice, bob, direct, .EditDirect)

	// The message, its first and its second edit, as hex.
	stored :: proc(conn: pg.Conn, messages, edits, column: string, id: int) -> (hex: [3]string) {
		for &text, index in hex {
			text = databaseAdminTestValue(
				conn,
				index == 0 \
				? fmt.tprintf("SELECT encode(%s, 'hex') FROM %s WHERE id = %d", column, messages, id) \
				: fmt.tprintf(
					"SELECT encode(%s, 'hex') FROM %s WHERE message_id = %d " +
					"ORDER BY id LIMIT 1 OFFSET %d",
					column,
					edits,
					id,
					index - 1,
				),
			)
		}
		assert(
			len(hex[0]) > 0 && hex[0] != hex[1] && hex[1] != hex[2] && hex[2] != hex[0],
			fmt.tprintf("expected three different contents stored, got %v", hex),
		)
		return
	}
	expect :: proc(what: string, got: []u8, want: string) {
		hex := common.encodeBytesToHex(got)
		defer delete(hex)
		assert(hex == want, fmt.tprintf("%s: expected %s, got %s", what, want, hex))
	}
	expectEdits :: proc(conn: pg.Conn, request: common.DatabaseQueryRequest, want: [3]string) {
		response := databaseExecuteRequest(conn, request)
		defer IPC__database_query_response_deinit(response)
		edits := response.result.(common.DatabaseMessageChangeResult).edits
		assert(len(edits) == 2, fmt.tprintf("expected two edits, got %d", len(edits)))
		expect("the first edit in the list", edits[0].sealed, want[1])
		expect("the second edit in the list", edits[1].sealed, want[2])
	}
	expectSync :: proc(conn: pg.Conn, userID, roomID, peerID: int, want: [3]string) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseSyncMessagesRequest {
				userId = userID,
				request = {roomId = roomID, peerUserId = peerID, limit = 50},
			},
		)
		defer IPC__database_query_response_deinit(response)
		items := response.result.(common.DatabaseSyncMessagesResult).answer.items
		assert(len(items) == 3, fmt.tprintf("expected three items, got %d", len(items)))
		expect("the message in a sync", items[0].sealed, want[0])
		expect("the first edit in a sync", items[1].edit.sealed, want[1])
		expect("the second edit in a sync", items[2].edit.sealed, want[2])
	}

	want := stored(conn, "chat_messages", "chat_message_edits", "sealed", inRoom.messageID)
	{
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRoomHistoryRequest{roomId = roomID, userId = b, limit = 50},
		)
		defer IPC__database_query_response_deinit(response)
		message := response.result.(common.DatabaseRoomHistoryResult).messages[0]
		expect("a room message in its history", message.sealed, want[0])
		expect("its newest edit there", message.lastEdit.sealed, want[2])
	}
	expectEdits(
		conn,
		common.DatabaseMessageChangeRequest {
			action = .FetchRoomEdits,
			actorUserId = b,
			roomId = roomID,
			messageId = inRoom.messageID,
		},
		want,
	)
	expectSync(conn, b, roomID, 0, want)

	want = stored(conn, "direct_messages", "direct_message_edits", "envelope", direct.messageID)
	{
		response := databaseExecuteRequest(
			conn,
			common.DatabaseDirectHistoryRequest{userId = b, peerUserId = a, limit = 50},
		)
		defer IPC__database_query_response_deinit(response)
		message := response.result.(common.DatabaseDirectHistoryResult).messages[0]
		expect("a direct message in its history", message.envelope, want[0])
		expect("its newest edit there", message.lastEdit.sealed, want[2])
	}
	{
		response := databaseExecuteRequest(
			conn,
			common.DatabaseDirectConversationListRequest{userId = b},
		)
		defer IPC__database_query_response_deinit(response)
		listed := response.result.(common.DatabaseDirectConversationListResult).conversations[0]
		expect("a direct message in the conversation list", listed.lastEnvelope, want[0])
		expect("its newest edit there", listed.lastEdit.sealed, want[2])
	}
	expectEdits(
		conn,
		common.DatabaseMessageChangeRequest {
			action = .FetchDirectEdits,
			actorUserId = b,
			peerUserId = a,
			messageId = direct.messageID,
		},
		want,
	)
	expectSync(conn, b, 0, a, want)
}
