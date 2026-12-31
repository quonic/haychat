package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// The message sync as the client does it (message_sync_state.odin), against a server in memory: a
// client that was away gets what it missed, says how far it is only when that is on its disk, and
// starts again from there after damage, a failed write and another history. bob's profile is on the
// disk, alice is the peer (message_cache_state_test.odin).

SYNC_TEST_HISTORY :: common.HistoryID {
	0 = 1,
}

SyncTestItem :: struct {
	key:  MessageSyncKey, // As bob has it
	item: common.SyncedItem, // Temp-allocated
}

SyncTestServer :: struct {
	serverID:  int, // As bob has it
	historyID: common.HistoryID,
	newest:    int, // The last change number
	items:     [dynamic]SyncTestItem, // Ascending
	questions: [dynamic]MessageSyncSend, // Not answered yet
	asked:     [dynamic]MessageSyncSend, // All of them
	marks:     [dynamic]common.SyncMark, // All of them, in their order
	markSends: int,
	otherMark: bool, // Marks came with another history ID
	directsAt: int, // How many conversations one answer names
	itemsAt:   int, // How many items one answer has at most, below what was asked for
	fails:     int, // So many of the next questions are answered with failed
	refuses:   map[MessageSyncKey]bool,
	takesNone: bool, // The transport takes nothing
}

// Guarded by the mutexes that dmTestBegin and roomChainTestBegin lock.
@(private = "file")
syncTestServer: SyncTestServer

syncTestBridge :: proc(transport: ^ClientServerTransport, send: MessageSyncSend) -> bool {
	server := &syncTestServer
	if server.serverID != transport.serverID || server.takesNone {
		return false
	}
	if send.messageType == .ClientSyncMarks {
		assert(
			common.syncMarksAreValid(send.marks.marks[:]),
			"expected marks that the server takes",
		)
		append(&server.marks, ..send.marks.marks[:])
		server.markSends += 1
		server.otherMark ||= send.marks.historyId != server.historyID
		return true
	}
	if send.messageType == .ClientSyncMessages {
		assert(
			common.syncMessagesRequestIsValid(send.messages),
			"expected a question that the server takes",
		)
	}
	append(&server.questions, send)
	append(&server.asked, send)
	return true
}

SyncTest :: struct {
	using cache:  CacheTestDirect,
	server:       ^SyncTestServer,
	nowMS:        i64,
	aliceIsKnown: bool, // The server said that bob's pin of her is right
}

syncTestInit :: proc(t: ^testing.T, test: ^SyncTest, name: string) {
	cacheTestDirectInit(t, &test.cache, name)
	test.server = syncTestServerBegin(t, DM_E2EE_TEST_SERVER)
	test.nowMS = 1_000_000
}

syncTestServerBegin :: proc(t: ^testing.T, serverID: int) -> ^SyncTestServer {
	syncTestServer = {
		serverID  = serverID,
		historyID = SYNC_TEST_HISTORY,
		directsAt = common.CHANGED_DIRECTS_MAX,
		itemsAt   = common.SYNC_PAGE_MAX_ITEMS,
	}
	messageSyncSendBridge = syncTestBridge
	testing.cleanup(t, proc(_: rawptr) {
		messageSyncSendBridge = ClientServerTransport_sendMessageSync
		syncTestServer = {}
	}, nil)
	return &syncTestServer
}

syncTestDeinit :: proc(test: ^SyncTest) {
	SyncTestServer_deinit(test.server)
	cacheTestDirectDeinit(&test.cache)
}

SyncTestServer_deinit :: proc(server: ^SyncTestServer) {
	delete(server.items)
	delete(server.questions)
	delete(server.asked)
	delete(server.marks)
	delete(server.refuses)
}

// Starts bob's client again and signs it in; the server confirms alice's key unless known is false.
syncTestSignIn :: proc(test: ^SyncTest, known := true) {
	cacheTestStart(&test.bob, test.root)
	clear(&test.server.questions)
	test.bob.e2eeNowOverrideMS = test.nowMS
	State_messageSyncConnected(&test.bob, DM_E2EE_TEST_SERVER, test.server.historyID)
	testApplyNamedRooms(&test.bob, DM_E2EE_TEST_SERVER)
	if known {
		dmTestApplyKeys(&test.bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
	}
}

// Gives the server an item; id is the message's, 0 for one of its own.
syncTestAdd :: proc(server: ^SyncTestServer, key: MessageSyncKey, item: common.SyncedItem) -> int {
	item := item
	server.newest += 1
	item.changeId = server.newest
	append(&server.items, SyncTestItem{key, item})
	return item.changeId
}

// alice, or bob, sends text to the other, and the server has it.
syncTestMessage :: proc(test: ^SyncTest, text: string, fromBob := false) -> int {
	row := cacheTestDirectSend(&test.cache, text, fromBob)
	return syncTestAddRow(test, row^)
}

syncTestAddRow :: proc(test: ^SyncTest, row: CacheTestRow) -> int {
	return syncTestAdd(
		test.server,
		{.Direct, DM_E2EE_TEST_ALICE},
		{
			kind = .Message,
			messageId = row.id,
			senderId = row.senderID,
			clientMessageId = row.clientMessageID,
			timestamp = row.timestamp,
			sealed = row.sealed,
		},
	)
}

syncTestEdit :: proc(test: ^SyncTest, row: CacheTestRow, editID: int, text: string) -> int {
	edit := cacheTestDirectEdit(&test.cache, row, editID, text)
	edit.timestamp = CACHE_TEST_TIME
	return syncTestAdd(
		test.server,
		{.Direct, DM_E2EE_TEST_ALICE},
		{
			kind = .Edit,
			messageId = row.id,
			senderId = row.senderID,
			clientMessageId = row.clientMessageID,
			edit = edit,
		},
	)
}

// The message is deleted: nothing but the tombstone is left of it. signer is who signed that,
// nobody for the server's word or the account key as before protocol 54.
syncTestDelete :: proc(
	test: ^SyncTest,
	row: CacheTestRow,
	signature: common.SignatureBytes,
	signer := common.MessageSigner{},
) -> int {
	for index := len(test.server.items) - 1; index >= 0; index -= 1 {
		if test.server.items[index].item.messageId == row.id {
			ordered_remove(&test.server.items, index)
		}
	}
	return syncTestAdd(
		test.server,
		{.Direct, DM_E2EE_TEST_ALICE},
		{
			kind = .Tombstone,
			messageId = row.id,
			senderId = row.senderID,
			clientMessageId = row.clientMessageID,
			deletion = {CACHE_TEST_TIME, signature, signer},
		},
	)
}

// The answer to the oldest question, for the caller to deinit; false when there is none.
syncTestAnswer :: proc(server: ^SyncTestServer) -> (event: ClientTransportRuntimeEvent, ok: bool) {
	if len(server.questions) == 0 {
		return {}, false
	}
	question := server.questions[0]
	ordered_remove(&server.questions, 0)
	event.serverID = server.serverID
	isFailed := server.fails > 0
	server.fails -= isFailed ? 1 : 0
	if question.messageType == .ClientFetchChangedDirects {
		event.kind = .ChangedDirectsReceived
		answer := &event.changedDirects
		answer.afterChangeId = question.directs.afterChangeId
		if isFailed {
			answer.failed = true
			return event, true
		}
		answer.historyId = server.historyID
		answer.upTo = server.newest
		latest := make(map[int]int, context.temp_allocator)
		for entry in server.items {
			if entry.key.kind == .Direct && entry.item.changeId > answer.afterChangeId {
				latest[entry.key.id] = entry.item.changeId
			}
		}
		for peerUserID, changeID in latest {
			append(&answer.entries, common.ChangedDirect{peerUserID, changeID})
		}
		slice.sort_by(answer.entries[:], proc(a, b: common.ChangedDirect) -> bool {
			return a.lastChangeId < b.lastChangeId
		})
		if len(answer.entries) > server.directsAt {
			resize(&answer.entries, server.directsAt)
			answer.hasMore = true
			answer.upTo = answer.entries[server.directsAt - 1].lastChangeId
		}
		return event, true
	}
	event.kind = .MessagesSynced
	answer := &event.syncedMessages
	answer.roomId = question.messages.roomId
	answer.peerUserId = question.messages.peerUserId
	answer.afterChangeId = question.messages.afterChangeId
	if isFailed {
		answer.failed = true
		return event, true
	}
	answer.historyId = server.historyID
	key := MessageSyncKey{.Room, answer.roomId}
	if answer.peerUserId > 0 {
		key = {.Direct, answer.peerUserId}
	}
	if server.refuses[key] {
		answer.refused = true
		return event, true
	}
	answer.upTo = server.newest
	for entry in server.items {
		if entry.key != key || entry.item.changeId <= answer.afterChangeId {
			continue
		}
		if len(answer.items) == min(question.messages.limit, server.itemsAt) {
			answer.hasMore = true
			answer.upTo = answer.items[len(answer.items) - 1].changeId
			break
		}
		append(&answer.items, messageSyncItemClone(entry.item))
	}
	return event, true
}

// Answers the oldest question.
syncTestAnswerOne :: proc(state: ^State, server: ^SyncTestServer) -> bool {
	event, ok := syncTestAnswer(server)
	if ok {
		testServerHandsOut(state, &event)
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	return ok
}

// Lets the client go on until it asks nothing any more.
syncTestRun :: proc(state: ^State, server: ^SyncTestServer) {
	idle := 0
	for _ in 0 ..< 5000 {
		State_roomChainsReopenDue(state)
		State_messageSyncTick(state)
		idle = syncTestAnswerOne(state, server) ? 0 : idle + 1
		cacheTestPump(state)
		if idle == 3 {
			return
		}
	}
	assert(false, "expected the sync to come to an end")
}

// The same, and then long enough for every mark to be told.
syncTestRunAndTell :: proc(test: ^SyncTest) {
	syncTestRun(&test.bob, test.server)
	for _ in 0 ..< 3 {
		syncTestAdvance(test, MESSAGE_SYNC_MARK_INTERVAL_MS)
		syncTestRun(&test.bob, test.server)
	}
}

syncTestAdvance :: proc(test: ^SyncTest, passedMS: i64) {
	test.nowMS += passedMS
	test.bob.e2eeNowOverrideMS = test.nowMS
}

syncTestConversation :: proc(
	state: ^State,
	key := MessageSyncKey{.Direct, DM_E2EE_TEST_ALICE},
) -> ^MessageSyncConversation {
	return state.messageSyncs[0].byKey[key]
}

// The cursor and the mark that the key store has, and the direct cursor.
syncTestExpectStored :: proc(
	t: ^testing.T,
	state: ^State,
	cursor, mark: int,
	directCursor := -1,
	key := MessageSyncKey{.Direct, DM_E2EE_TEST_ALICE},
	loc := #caller_location,
) {
	store := &state.e2ee[0].store
	file, known := KeyStore_cacheFile(store, key.kind, key.id)
	if cursor == 0 && !known {
		return
	}
	testing.expectf(
		t,
		known && file.cursor == cursor && file.mark == mark,
		"expected the cursor at %d and the mark at %d, got %v",
		cursor,
		mark,
		known ? file^ : KeyStoreCacheFile{},
		loc = loc,
	)
	if directCursor >= 0 {
		testing.expect_value(t, store.sync.directCursor, directCursor, loc = loc)
	}
}

syncTestLastMark :: proc(
	server: ^SyncTestServer,
	key := MessageSyncKey{.Direct, DM_E2EE_TEST_ALICE},
) -> int {
	#reverse for mark in server.marks {
		if key == {.Direct, mark.peerUserId} || key == {.Room, mark.roomId} {
			return mark.changeId
		}
	}
	return -1
}

// A client that was away has afterwards every message, every version of an edited one and every
// delete, without anybody opening the conversation, and says so to the server once it is on the
// disk. The next start asks for nothing that it has.
@(test)
testMessageSyncFetchesWhatWasMissed :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_missed")
	defer syncTestDeinit(&test)
	bob := &test.bob
	for index in 0 ..< 60 {
		syncTestMessage(&test, fmt.tprintf("text %d", index), fromBob = index % 7 == 3)
	}
	for version in 1 ..= 3 {
		syncTestEdit(&test, test.rows[0], version, fmt.tprintf("version %d", version))
	}
	signature := cacheTestDirectDeleteSignature(&test, test.rows[1])
	newest := syncTestDelete(&test, test.rows[1], signature)

	syncTestSignIn(&test)
	// A room without encryption is nothing that is synced, nor is a delete in it.
	general := common.RoomSummary {
		id           = common.GENERAL_ROOM_ID,
		name         = "general",
		lastChangeId = 7,
	}
	testApplyNamedRooms(bob, DM_E2EE_TEST_SERVER, general)
	deleted := ClientTransportRuntimeEvent {
		kind      = .MessageDeleted,
		serverID  = DM_E2EE_TEST_SERVER,
		editKind  = .Room,
		roomID    = common.GENERAL_ROOM_ID,
		senderID  = DM_E2EE_TEST_ALICE,
		messageID = 5,
		change    = {8, 7},
	}
	State_applyRuntimeEvent(bob, &deleted)
	ClientTransportRuntimeEvent_deinit(&deleted)
	syncTestRunAndTell(&test)
	testing.expect_value(t, len(State_messageSync(bob, DM_E2EE_TEST_SERVER).conversations), 1)
	counts := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.messages, 59)
	testing.expect_value(t, counts.edits, 3)
	testing.expect_value(t, counts.erased, 1)
	syncTestExpectStored(t, bob, newest, newest, newest)
	testing.expect_value(t, syncTestLastMark(test.server), newest)
	testing.expect(t, ServerMessageSync_isComplete(State_messageSync(bob, DM_E2EE_TEST_SERVER)))
	// One question about the conversations, and two pages.
	testing.expect_value(t, len(test.server.asked), 3)
	testing.expect_value(t, State_messageSync(bob, DM_E2EE_TEST_SERVER).stats.items, 63)

	// The page shows them without the server's bytes: with the last version, and the deleted one
	// as such although the page still lists it.
	clear(&test.server.asked)
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	testing.expect_value(t, test.server.asked[0].directs.afterChangeId, newest)
	rows := slice.clone(test.rows[:3], context.temp_allocator)
	rows[0].edit = test.server.items[len(test.server.items) - 2].item.edit
	testing.expect_value(t, rows[0].edit.id, 3)
	cacheTestDirectPage(&test, rows, stripped = true)
	cacheTestPump(bob)
	entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100)
	testing.expect(
		t,
		entry.edit.status == .Verified && entry.edit.shownContent == "version 3",
		"expected the last version shown",
	)
	testing.expect(t, dmTestEntry(bob, DM_E2EE_TEST_ALICE, 101).deleted)
	cacheTestExpectText(t, bob, 102, "text 2")
	// The marks were told again.
	syncTestAdvance(&test, MESSAGE_SYNC_MARK_INTERVAL_MS)
	State_messageSyncTick(bob)
	testing.expect_value(t, syncTestLastMark(test.server), newest)
}

// A message of alice arrives while bob is signed in.
syncTestLive :: proc(
	test: ^SyncTest,
	row: CacheTestRow,
	change: common.MessageChange,
	onlySync := false,
) {
	event := ClientTransportRuntimeEvent {
		kind = .DirectMessageReceived,
		serverID = DM_E2EE_TEST_SERVER,
		change = change,
		directMessage = {
			id = row.id,
			senderId = row.senderID,
			senderNickname = strings.clone("alice"),
			recipientId = DM_E2EE_TEST_BOB,
			recipientNickname = strings.clone("bob"),
			timestamp = strings.clone(CACHE_TEST_TIME),
			content = strings.clone(""),
			clientMessageId = row.clientMessageID,
			envelope = slice.clone(row.sealed),
		},
	}
	syncTestApplyLive(&test.bob, &event, onlySync)
}

// onlySync: the transcript, which would keep the message as well, does not hear of it.
syncTestApplyLive :: proc(state: ^State, event: ^ClientTransportRuntimeEvent, onlySync: bool) {
	testServerHandsOut(state, event)
	if onlySync {
		State_messageSyncLive(state, event)
	} else {
		State_applyRuntimeEvent(state, event)
	}
	ClientTransportRuntimeEvent_deinit(event)
}

// A live message moves the cursor without a question when nothing is missing before it. When
// something is, the client asks.
@(test)
testMessageSyncFollowsLiveMessages :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_live")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "before")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, first, first, first)
	clear(&test.server.asked)

	second := syncTestMessage(&test, "live")
	syncTestLive(&test, test.rows[1], {second, first})
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)
	syncTestExpectStored(t, bob, second, second)
	cacheTestExpectText(t, bob, 101, "live")

	// An edit and a delete come with the message's ID only.
	edit := syncTestEdit(&test, test.rows[0], 1, "edited")
	notice := ClientTransportRuntimeEvent {
		kind        = .MessageEdited,
		serverID    = DM_E2EE_TEST_SERVER,
		editKind    = .Direct,
		senderID    = DM_E2EE_TEST_ALICE,
		peerUserID  = DM_E2EE_TEST_BOB,
		messageID   = test.rows[0].id,
		editCount   = 1,
		change      = {edit, second},
		messageEdit = common.MessageEdit_clone(test.server.items[2].item.edit),
	}
	testServerHandsOut(bob, &notice)
	State_applyRuntimeEvent(bob, &notice)
	ClientTransportRuntimeEvent_deinit(&notice)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)
	syncTestExpectStored(t, bob, edit, edit)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).edits, 1)

	// Something is missing before the next one: the client asks from where it is.
	missed := syncTestMessage(&test, "missed")
	last := syncTestMessage(&test, "after a hole")
	syncTestLive(&test, test.rows[3], {last, missed})
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	testing.expect_value(t, test.server.asked[0].messages.afterChangeId, edit)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 4)

	// What is no item says nothing.
	syncTestLive(&test, test.rows[3], {})
	testing.expect_value(t, syncTestConversation(bob).latest, last)

	// The direct cursor follows with the next question about all conversations.
	syncTestExpectStored(t, bob, last, last, first)
	syncTestAdvance(&test, MESSAGE_SYNC_DIRECTS_INTERVAL_MS)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 2)
	syncTestExpectStored(t, bob, last, last, last)
}

// A signature that does not fit the pin finishes an item only once the server has confirmed the pin
// in this session: until then it may be one with a new key (6.3).
@(test)
testMessageSyncWaitsForThePinBeforeItRefuses :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_pin")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "good")
	row := cacheTestDirectSend(&test, "with another signature")^
	row.sealed = slice.clone(row.sealed, context.temp_allocator)
	core, _ := common.directMessageEvidence(row.sealed)
	core[len(core) - 1] ~= 1
	forged := syncTestAddRow(&test, row)
	// One that has bob's name. His own signature covers her key as well.
	own := cacheTestDirectSend(&test, "with a signature that is not his", fromBob = true)^
	own.sealed = slice.clone(own.sealed, context.temp_allocator)
	core, _ = common.directMessageEvidence(own.sealed)
	core[len(core) - 1] ~= 1
	forgedOwn := syncTestAddRow(&test, own)
	last := syncTestMessage(&test, "after it")

	// Without a word about the key nothing is asked about the conversation.
	syncTestSignIn(&test, known = false)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	syncTestExpectStored(t, bob, 0, 0, forged > first ? last - 1 : 0)

	// The key is another one now, which bob has not accepted: it may have signed the message. The
	// others are in the cache, and the cursor stands before it.
	bundle := dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)
	other := dmTestState(test.serverKey, DM_E2EE_TEST_ALICE)
	defer State_deinit(&other)
	dmTestApplyKeys(bob, {dmTestBundle(&other, DM_E2EE_TEST_ALICE)})
	testing.expect_value(
		t,
		State_e2eeServerKeyStatus(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE),
		E2EEServerKeyStatus.Changed,
	)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, first, first)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 2)
	open := syncTestConversation(bob).open
	if testing.expect_value(t, len(open), 2) {
		testing.expect_value(t, open[0].changeID, forged)
		testing.expect_value(t, open[1].changeID, forgedOwn)
	}

	// The server says that the pin is right after all: nobody's key fits, so it is finished.
	dmTestApplyKeys(bob, {bundle})
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, len(syncTestConversation(bob).open), 0)
}

// More conversations than one answer names, with one that changes between two answers, and more
// than stay open. Nobody has their keys: they have only deleted messages.
@(test)
testMessageSyncFollowsManyDirectConversations :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_many")
	defer syncTestDeinit(&test)
	bob := &test.bob
	server := test.server
	FIRST :: 1000
	COUNT :: 350
	VIEWED :: FIRST + 150
	missing := make([dynamic]int, context.temp_allocator)
	tombstone :: proc(server: ^SyncTestServer, peerUserID: int) -> int {
		id := common.ClientMessageID{0 = 0xD0}
		id[1], id[2] = u8(peerUserID), u8(peerUserID >> 8)
		id[3] = u8(server.newest)
		return syncTestAdd(
			server,
			{.Direct, peerUserID},
			{
				kind = .Tombstone,
				messageId = 5000 + server.newest,
				senderId = peerUserID,
				clientMessageId = id,
				deletion = {deletedAt = CACHE_TEST_TIME},
			},
		)
	}
	for index in 0 ..< COUNT {
		append(&missing, FIRST + index)
		tombstone(server, FIRST + index)
	}
	syncTestSignIn(&test)
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, server))
	serverSync := State_messageSync(bob, DM_E2EE_TEST_SERVER)
	testing.expect_value(t, len(serverSync.named), 200)
	// The first one changes again before the client asks for the rest.
	changed := tombstone(server, FIRST)
	// Their keys are asked for, and nothing is read before the server said that there are none.
	testing.expect(t, ServerE2EEState_user(&bob.e2ee[0], FIRST).status == .Unknown)
	testing.expect(
		t,
		slice.contains(dmTestFetches[:], FIRST) && slice.contains(dmTestFetches[:], FIRST + 199),
		"expected the keys of all that were named asked for",
	)
	for len(server.questions) > 0 || serverSync.directsDue {
		State_messageSyncTick(bob)
		testing.expect(t, syncTestAnswerOne(bob, server))
	}
	testing.expect_value(t, len(server.asked), 2)
	dmTestApplyKeys(bob, nil, missing[:])
	// A few files are read at a time, and the conversation that is open comes first.
	bob.selected_dm_peer_id = VIEWED
	State_messageSyncTick(bob)
	reading := 0
	for conversation in serverSync.conversations {
		reading += conversation.phase == .Closed ? 0 : 1
	}
	testing.expect_value(t, reading, MESSAGE_SYNC_AHEAD_MAX + 1)
	cacheTestPump(bob)
	State_messageSyncTick(bob)
	testing.expect_value(t, server.asked[2].messages.peerUserId, VIEWED)
	bob.selected_dm_peer_id = 0
	syncTestRun(bob, server)
	testing.expect_value(t, len(serverSync.named), COUNT + 1)
	testing.expect_value(t, len(serverSync.conversations), COUNT)
	for index in 0 ..< COUNT {
		expected := index == 0 ? changed : server.newest
		conversation := syncTestConversation(bob, {.Direct, FIRST + index})
		testing.expectf(
			t,
			conversation.flushed >= expected && conversation.flushedMark >= expected,
			"conversation %d is at %d",
			index,
			conversation.flushed,
		)
	}
	testing.expect_value(t, bob.e2ee[0].store.sync.directCursor, server.newest)
	testing.expect(
		t,
		len(bob.messageCache.conversations) <= MESSAGE_SYNC_FILES_KEPT &&
		len(bob.messageCache.worker.conversations) <= MESSAGE_SYNC_FILES_KEPT,
		"expected the files of the others closed",
	)

	// Every conversation's mark goes out, at most a hundred with one message and paced.
	testing.expect_value(t, server.markSends, MESSAGE_SYNC_MARKS_BURST)
	testing.expect_value(t, len(server.marks), MESSAGE_SYNC_MARKS_BURST * common.SYNC_MARKS_MAX)
	for _ in 0 ..< 20 {
		syncTestAdvance(&test, 1000)
		State_messageSyncTick(bob)
	}
	testing.expect(
		t,
		server.markSends > MESSAGE_SYNC_MARKS_BURST &&
		server.markSends <= MESSAGE_SYNC_MARKS_BURST + 4 &&
		!server.otherMark,
	)
	told := make(map[int]int, context.temp_allocator)
	for mark in server.marks {
		told[mark.peerUserId] = mark.changeId
	}
	testing.expect_value(t, len(told), COUNT)
	for index in 0 ..< COUNT {
		conversation := syncTestConversation(bob, {.Direct, FIRST + index})
		testing.expect_value(t, told[FIRST + index], conversation.flushedMark)
	}

	// A conversation whose file was closed goes on from where it is.
	clear(&server.asked)
	again := tombstone(server, FIRST + 100)
	State_messageSync(bob, DM_E2EE_TEST_SERVER).directsLive = true
	syncTestAdvance(&test, MESSAGE_SYNC_DIRECTS_INTERVAL_MS)
	syncTestRun(bob, server)
	syncTestExpectStored(t, bob, again, again, again, {.Direct, FIRST + 100})
	testing.expect_value(t, len(server.asked), 2)
	testing.expect(t, server.asked[1].messages.afterChangeId >= COUNT)
	// The first of them has news, and no other file can be closed: its own is, but not before the
	// cursor is in it.
	for conversation in serverSync.conversations {
		if conversation.phase == .Ready {
			conversation.phase = .Stopped
		}
	}
	first := syncTestConversation(bob, {.Direct, FIRST})
	first.latest = tombstone(server, FIRST)
	State_messageSyncTick(bob)
	cacheTestPump(bob)
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, server))
	State_messageSyncTick(bob)
	testing.expect_value(t, first.phase, MessageSyncPhase.Ready)
	cacheTestPump(bob)
	State_messageSyncTick(bob)
	testing.expect_value(t, first.flushed, server.newest)
	testing.expect_value(t, first.phase, MessageSyncPhase.Closed)
}

// The file lost its end, or a part in the middle, or is gone: the cursor goes back to where the
// file is still complete, the server is told the lower mark, and what is missing is fetched again.
@(test)
testMessageSyncGoesBackWhenTheEndIsCut :: proc(t: ^testing.T) {
	syncTestDamage(t, "cut")
}

@(test)
testMessageSyncGoesBackAfterDamageInTheMiddle :: proc(t: ^testing.T) {
	syncTestDamage(t, "middle")
}

@(test)
testMessageSyncGoesBackWhenTheFileIsGone :: proc(t: ^testing.T) {
	syncTestDamage(t, "gone")
}

// The same after a build from before the sync, which found the damage first and wrote the file anew
// without it.
@(test)
testMessageSyncGoesBackAfterAnOlderBuild :: proc(t: ^testing.T) {
	syncTestDamage(t, "rewritten")
}

@(private = "file")
syncTestDamage :: proc(t: ^testing.T, damage: string) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_damage")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	path := strings.clone(
		State_messageCacheConversation(
			bob,
			DM_E2EE_TEST_SERVER,
			.Direct,
			DM_E2EE_TEST_ALICE,
		).path,
		context.temp_allocator,
	)
	whole, _ := os.read_entire_file(path, context.temp_allocator)
	size := len(whole)
	syncTestMessage(&test, "two")
	last := syncTestMessage(&test, "three")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, last)

	cacheTestStart(bob, test.root) // Everything is closed
	data, _ := os.read_entire_file(path, context.temp_allocator)
	switch damage {
	case "cut":
		_ = os.write_entire_file(path, data[:size + 40])
	case "middle":
		data[size + 40] ~= 1
		_ = os.write_entire_file(path, data)
	case "rewritten":
		data[size + 40] ~= 1
		storageKey: StorageKey
		copy(storageKey[:], keyBackupTestReadFile(keyBackupTestJoin(test.root, "storage.key"))[16:])
		_ = os.write_entire_file(path, messageCacheTestRewriteAsBefore(data, storageKey))
	case "gone":
		os.remove(path)
	}
	clear(&test.server.marks)
	syncTestSignIn(&test)
	// The file that was written anew has no cursor of its own.
	expected := damage == "rewritten" ? 0 : first
	if damage == "gone" {
		// That is seen at once.
		expected = 0
	} else {
		syncTestRun(bob, test.server)
		testing.expect_value(t, len(bob.messageCache.conversations), 0)
		// Somebody opens the conversation.
		_ = State_messageCacheConversation(
			bob,
			DM_E2EE_TEST_SERVER,
			.Direct,
			DM_E2EE_TEST_ALICE,
		)
	}
	for _ in 0 ..< 10 {
		State_messageSyncTick(bob)
		questions := test.server.questions[:]
		if len(questions) > 0 && questions[0].messageType == .ClientFetchChangedDirects {
			testing.expect(t, syncTestAnswerOne(bob, test.server))
		}
		cacheTestPump(bob)
		if syncTestConversation(bob).phase == .Ready {
			break
		}
	}
	testing.expectf(
		t,
		syncTestConversation(bob).cursor == expected &&
		bob.e2ee[0].store.sync.directCursor < last,
		"%s: expected to go on from %d, got %d and %d",
		damage,
		expected,
		syncTestConversation(bob).cursor,
		bob.e2ee[0].store.sync.directCursor,
	)
	syncTestAdvance(&test, MESSAGE_SYNC_MARK_INTERVAL_MS)
	State_messageSyncTick(bob)
	testing.expect_value(t, syncTestLastMark(test.server), expected)
	if damage == "gone" {
		// Nothing is said of a file before it was looked at.
		for mark in test.server.marks {
			testing.expect_value(t, mark.changeId, 0)
		}
	}
	syncTestRunAndTell(&test)
	syncTestExpectStored(t, bob, last, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 3)
	testing.expect_value(t, syncTestLastMark(test.server), last)
}

// Something before a cursor was not written: the cursor is not either, and the client reads again
// from the one in the file.
@(test)
testMessageSyncGoesBackAfterALostWrite :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_lost")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	testing.expect(
		t,
		!State_directConversationEncrypted(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE),
	)
	syncTestRun(bob, test.server)
	testing.expect(
		t,
		State_directConversationEncrypted(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE),
		"an encrypted message was read, so nothing goes out without encryption",
	)
	last := syncTestMessage(&test, "two")
	conversation := syncTestConversation(bob)
	conversation.latest = last
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	testing.expect_value(t, conversation.cursor, last)
	// The worker noticed a loss that this cursor does not know of.
	cached := State_messageCacheConversation(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
	)
	MessageCacheConversation_noteLoss(cached)
	cacheTestPump(bob)
	syncTestExpectStored(t, bob, first, first)
	testing.expect_value(t, State_messageSync(bob, DM_E2EE_TEST_SERVER).stats.refused, 1)
	testing.expect_value(t, conversation.phase, MessageSyncPhase.Closed)
	// Not at once.
	clear(&test.server.asked)
	State_messageSyncTick(bob)
	testing.expect_value(t, len(test.server.asked), 0)
	syncTestAdvance(&test, 10 * 60 * 1000)
	for conversation.phase != .Ready {
		State_messageSyncTick(bob)
		cacheTestPump(bob)
	}
	State_messageSyncTick(bob)
	// This time before the answer: the cursor that it makes does not know of it either.
	MessageCacheConversation_noteLoss(cached)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	cacheTestPump(bob)
	syncTestExpectStored(t, bob, first, first)
	testing.expect_value(t, State_messageSync(bob, DM_E2EE_TEST_SERVER).stats.refused, 2)
	testing.expect_value(t, conversation.pause.failures, 2)
	// And then for good.
	clear(&test.server.asked)
	syncTestAdvance(&test, 30 * 60 * 1000)
	syncTestRun(bob, test.server)
	testing.expect_value(t, test.server.asked[0].messages.afterChangeId, first)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, conversation.pause.failures, 0)
}

// Another history, or numbers that began again: everything is read from the beginning, what is here
// is recognized, and until then the server is told nothing of the old numbers.
@(test)
testMessageSyncStartsAgainWithAnotherHistory :: proc(t: ^testing.T) {
	syncTestOtherHistory(t, true)
}

@(test)
testMessageSyncStartsAgainWithNumbersThatDid :: proc(t: ^testing.T) {
	syncTestOtherHistory(t, false)
}

// The direct cursor alone does not show it: only the conversation was above the server's numbers.
@(test)
testMessageSyncStartsAgainWithNumbersBelowAConversation :: proc(t: ^testing.T) {
	syncTestOtherHistory(t, false, directCursor = 2)
}

@(private = "file")
syncTestOtherHistory :: proc(t: ^testing.T, named: bool, directCursor := 5) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_history")
	defer syncTestDeinit(&test)
	bob := &test.bob
	for index in 0 ..< 5 {
		syncTestMessage(&test, fmt.tprintf("text %d", index))
	}
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, 5, 5, 5)
	bob.e2ee[0].store.sync.directCursor = directCursor
	State_e2eeSaveStore(bob, &bob.e2ee[0])

	// A backup from before the last three, and another message under the third's number.
	resize(&test.server.items, 2)
	test.server.newest = 2
	third := syncTestMessage(&test, "another third")
	if named {
		test.server.historyID = {0 = 2}
	}
	clear(&test.server.marks)
	clear(&test.server.asked)
	syncTestSignIn(&test)
	if named {
		// Somebody opens the conversation: its file still has the cursor of the other history.
		_ = State_messageCacheConversation(
			bob,
			DM_E2EE_TEST_SERVER,
			.Direct,
			DM_E2EE_TEST_ALICE,
		)
		cacheTestPump(bob)
		syncTestExpectStored(t, bob, 0, 0, 0)
	}
	State_messageSyncTick(bob)
	cacheTestPump(bob)
	State_messageSyncTick(bob)
	for mark in test.server.marks {
		testing.expect(t, mark.changeId == 0 || !named, "a mark of the other history")
	}
	syncTestRunAndTell(&test)
	testing.expect(t, !test.server.otherMark)
	syncTestExpectStored(t, bob, third, third, third)
	testing.expect_value(t, syncTestLastMark(test.server), third)
	store := &bob.e2ee[0].store
	testing.expect_value(t, store.sync.historyID, test.server.historyID)
	file, _ := KeyStore_cacheFile(store, .Direct, DM_E2EE_TEST_ALICE)
	testing.expect(t, !file.syncAgain)
	// The three the server lost are still here.
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 6)
	// From the beginning, not from where the file was.
	sawBeginning := false
	for send in test.server.asked {
		sawBeginning ||=
			send.messageType == .ClientSyncMessages && send.messages.afterChangeId == 0
	}
	testing.expect(t, sawBeginning)
}

// Answers that do not fit the question, that say nothing, or that never come.
@(test)
testMessageSyncAsksAgainLater :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_again")
	defer syncTestDeinit(&test)
	bob := &test.bob
	server := test.server
	// Lets the client ask again, after its pause.
	askedAgain :: proc(test: ^SyncTest) -> bool {
		clear(&test.server.questions)
		for _ in 0 ..< 10 {
			syncTestAdvance(test, 10 * 60 * 1000)
			State_messageSyncTick(&test.bob)
			cacheTestPump(&test.bob)
			if len(test.server.questions) > 0 {
				return true
			}
		}
		return false
	}
	last := syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	server.fails = 1
	syncTestRun(bob, server)
	testing.expect_value(t, len(server.asked), 1)
	testing.expect(t, askedAgain(&test))
	testing.expect_value(t, len(server.asked), 2)
	// No answer within a minute.
	syncTestAdvance(&test, MESSAGE_SYNC_ANSWER_TIMEOUT_MS - 1)
	State_messageSyncTick(bob)
	testing.expect_value(t, len(server.asked), 2)
	testing.expect(
		t,
		State_messageSync(bob, DM_E2EE_TEST_SERVER).question.kind == .Directs,
		"it may still come",
	)
	testing.expect(t, askedAgain(&test))
	testing.expect_value(t, len(server.asked), 3)

	// Answers about the conversations that are not taken: after another number, in another order,
	// and one that would never end.
	serverSync := State_messageSync(bob, DM_E2EE_TEST_SERVER)
	WrongDirects :: enum {
		After,
		Order,
		Endless,
	}
	for wrong in WrongDirects {
		event, ok := syncTestAnswer(server)
		assert(ok, "expected a question")
		answer := &event.changedDirects
		switch wrong {
		case .After:
			answer.afterChangeId += 1
		case .Order:
			append(&answer.entries, common.ChangedDirect{99, last - 1})
		case .Endless:
			clear(&answer.entries)
			answer.upTo, answer.hasMore = answer.afterChangeId, true
		}
		State_applyRuntimeEvent(bob, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		testing.expect_value(t, len(serverSync.named), 0)
		testing.expect_value(t, serverSync.question.kind == .None, wrong != .After)
		// Not at once.
		State_messageSyncTick(bob)
		testing.expect_value(t, len(server.questions), 0)
		testing.expect(t, askedAgain(&test))
	}
	testing.expect(t, syncTestAnswerOne(bob, server))
	// A page that the server could not read says nothing of its history.
	testing.expect(t, askedAgain(&test))
	server.fails = 1
	testing.expect(t, syncTestAnswerOne(bob, server))
	testing.expect_value(t, serverSync.stats.restarts, 1) // The first start

	// The page: another conversation's, one after another number, one with an item from before what
	// was asked, and one that would never end are not taken.
	Wrong :: enum {
		Conversation,
		After,
		Item,
		Endless,
	}
	for wrong in Wrong {
		testing.expect(t, askedAgain(&test))
		event, ok := syncTestAnswer(server)
		if !testing.expectf(t, ok, "%v: expected a question", wrong) {
			break
		}
		answer := &event.syncedMessages
		isAnswer := false
		switch wrong {
		case .Conversation:
			answer.peerUserId += 1
		case .After:
			answer.afterChangeId += 1
		case .Item:
			answer.items[0].changeId = 0
			isAnswer = true
		case .Endless:
			common.ServerSyncedMessagesPayload_deinit(answer)
			answer.upTo, answer.hasMore = answer.afterChangeId, true
			isAnswer = true
		}
		State_applyRuntimeEvent(bob, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		testing.expect_value(t, syncTestConversation(bob).readTo, 0)
		testing.expect_value(t, serverSync.question.kind == .None, isAnswer)
		State_messageSyncTick(bob)
		testing.expect_value(t, len(server.questions), 0)
	}
	testing.expect(t, askedAgain(&test))
	syncTestRun(bob, server)
	syncTestExpectStored(t, bob, last, last, last)

	// The numbers began again below what the conversation has, and nothing else said so.
	server.newest = last - 1
	syncTestConversation(bob).latest = last + 1
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, server))
	testing.expect_value(t, serverSync.stats.restarts, 2)
	server.newest = last
	syncTestRun(bob, server)
	syncTestExpectStored(t, bob, last, last, last)

	// The server does not know the conversation any more: it is let go of, and the direct cursor
	// goes past it.
	server.refuses[{.Direct, DM_E2EE_TEST_ALICE}] = true
	gone := syncTestMessage(&test, "in a conversation that ends")
	serverSync.directsLive = true
	syncTestAdvance(&test, MESSAGE_SYNC_DIRECTS_INTERVAL_MS)
	syncTestRun(bob, server)
	testing.expect(t, syncTestConversation(bob) == nil)
	testing.expect_value(t, bob.e2ee[0].store.sync.directCursor, gone)
}

// History pages without the sealed bytes: only when everything is on the disk. The page shows the
// same as with them. When one is missing after all, the page is asked for in full, and counted.
@(test)
testMessageSyncPagesWithoutTheSealedBytes :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_pages")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "one")
	syncTestMessage(&test, "two")
	syncTestEdit(&test, test.rows[1], 1, "two, edited")
	omits :: proc(state: ^State) -> bool {
		return State_messageSyncOmits(state, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_ALICE)
	}
	page :: proc(test: ^SyncTest, rows: []CacheTestRow) {
		State_messageCacheHistoryRequested(
			&test.bob,
			DM_E2EE_TEST_SERVER,
			.Direct,
			DM_E2EE_TEST_ALICE,
			0,
		)
		event := ClientTransportRuntimeEvent {
			kind       = .DirectHistoryReceived,
			serverID   = DM_E2EE_TEST_SERVER,
			peerUserID = DM_E2EE_TEST_ALICE,
		}
		for row in rows {
			message := cacheTestStored(row, true)
			message.sealedOmitted = true
			append(&event.directMessages, message)
		}
		testServerHandsOut(&test.bob, &event)
		State_applyRuntimeEvent(&test.bob, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	syncTestSignIn(&test)
	testing.expect(t, !omits(bob), "nothing is here yet")
	syncTestRun(bob, test.server)
	testing.expect(t, omits(bob))

	syncTestSignIn(&test)
	testing.expect(t, !omits(bob), "what changed is not known yet")
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	testing.expect(t, omits(bob), "nothing changed")
	test.rows[1].edit = test.server.items[2].item.edit
	// It comes while the file is read, and waits for it.
	page(&test, test.rows[:])
	testing.expect(t, dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100) == nil)
	_, isEarly := State_messageSyncTakePage(bob)
	testing.expect(t, !isEarly)
	cacheTestPump(bob)
	held, isThere := State_messageSyncTakePage(bob)
	testing.expect(t, isThere)
	State_applyRuntimeEvent(bob, &held)
	ClientTransportRuntimeEvent_deinit(&held)
	cacheTestExpectText(t, bob, 100, "one")
	entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 101)
	testing.expect(
		t,
		entry.edit.status == .Verified && entry.edit.shownContent == "two, edited",
		"expected the edit shown",
	)
	serverSync := State_messageSync(bob, DM_E2EE_TEST_SERVER)
	testing.expect_value(t, serverSync.stats.fullPages, 0)

	// A message of it can be reported: its key and what its sender signed are in the file.
	source, problem := State_messageReportSource(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
		100,
	)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(source.versions), 1)
	MessageReportSource_deinit(&source)

	// One that this client does not have.
	unknown := cacheTestDirectSend(&test.cache, "not here")^
	page(&test, {test.rows[0], unknown})
	testing.expect_value(t, serverSync.stats.fullPages, 1)
	testing.expect(t, !omits(bob), "from now on in full")
	testing.expect(t, dmTestEntry(bob, DM_E2EE_TEST_ALICE, unknown.id) == nil)
	// And one that it has, with an edit that it does not have.
	edited := test.rows[0]
	edited.edit = cacheTestDirectEdit(&test.cache, edited, 9, "one, edited meanwhile")
	page(&test, {edited})
	testing.expect_value(t, serverSync.stats.fullPages, 2)

	// Something newer is on its way, or there is something that is not in the file.
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	testing.expect(t, omits(bob))
	conversation := syncTestConversation(bob)
	complete := conversation^
	for change in 0 ..< 5 {
		switch change {
		case 0:
			conversation.latest = conversation.flushed + 1
		case 1:
			conversation.flushedMark = conversation.flushed - 1 // Something was left behind
		case 2:
			conversation.mustLoad = true // The file may be gone
		case 3:
			conversation.phase = .Stopped
		case 4:
			// Nothing was ever fetched, and the server named nothing.
			conversation.flushed, conversation.flushedMark, conversation.latest = 0, 0, 0
		}
		testing.expectf(t, !omits(bob), "%d: expected the page asked for in full", change)
		conversation^ = complete
	}
	testing.expect(t, omits(bob))
}

// A page that is full says that there is more, also when nobody told the client how much. What
// comes meanwhile is read with it.
@(test)
testMessageSyncReadsPageAfterPage :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_page_after_page")
	defer syncTestDeinit(&test)
	bob, server := &test.bob, test.server
	COUNT :: 2 * common.SYNC_PAGE_MAX_ITEMS + 2
	syncTestMessage(&test, "0")
	syncTestSignIn(&test)
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, server))
	for index in 1 ..< COUNT {
		syncTestMessage(&test, fmt.tprintf("%d", index))
	}
	syncTestRun(bob, server)
	syncTestExpectStored(t, bob, server.newest, server.newest)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, COUNT)
}

// "Delete messages from this device": the marks go back to 0, and everything comes again with the
// next session, not at once.
@(test)
testMessageSyncAfterTheUserDeletedTheMessages :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_deleted")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "one")
	last := syncTestMessage(&test, "two")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	State_messageCacheDeleteServer(bob, bob.config.servers[0].pinned_server_fingerprint)
	clear(&test.server.asked)
	syncTestAdvance(&test, MESSAGE_SYNC_MARK_INTERVAL_MS)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)
	testing.expect_value(t, syncTestLastMark(test.server), 0)
	testing.expect_value(t, bob.e2ee[0].store.sync.directCursor, 0)
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 2)
}

// Every session tells the server all marks again, also those it was told before. In between a
// conversation that changes all the time has a mark now and then, and always one for its end.
@(test)
testMessageSyncTellsItsMarks :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_marks")
	defer syncTestDeinit(&test)
	bob, server := &test.bob, test.server
	key := MessageSyncKey{.Direct, DM_E2EE_TEST_ALICE}
	first := syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	syncTestRunAndTell(&test)
	// The first says that this device has nothing yet.
	testing.expect_value(t, len(server.marks), 2)
	testing.expect_value(t, server.marks[0].changeId, 0)
	testing.expect_value(t, syncTestLastMark(server, key), first)
	syncTestSignIn(&test)
	syncTestRunAndTell(&test)
	testing.expect_value(t, len(server.marks), 3)
	testing.expect_value(t, syncTestLastMark(server, key), first)

	// 30 messages in 30 seconds.
	last := first
	for index in 0 ..< 30 {
		row := cacheTestDirectSend(&test.cache, fmt.tprintf("text %d", index))
		changeID := syncTestAddRow(&test, row^)
		syncTestLive(&test, row^, {changeID, last})
		last = changeID
		syncTestAdvance(&test, 1000)
		syncTestRun(bob, server)
	}
	during := len(server.marks) - 3
	testing.expectf(t, during >= 3 && during <= 4, "expected a mark every 10 s, got %d", during)
	syncTestRunAndTell(&test)
	testing.expect_value(t, syncTestLastMark(server, key), last)
	testing.expect(t, !server.otherMark)
}

// A direct conversation with something new is not read before the server said something of the
// peer's key. When nobody asked for it, the sweep does.
@(test)
testMessageSyncAsksForAKeyAgain :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_key_again")
	defer syncTestDeinit(&test)
	bob, server := &test.bob, test.server
	last := syncTestMessage(&test, "one")
	syncTestSignIn(&test, known = false)
	user := ServerE2EEState_user(&bob.e2ee[0], DM_E2EE_TEST_ALICE)
	user.wanted, user.fetching = false, false
	State_messageSyncTick(bob)
	syncTestRun(bob, server)
	testing.expect_value(t, len(server.asked), 1)
	user = ServerE2EEState_user(&bob.e2ee[0], DM_E2EE_TEST_ALICE)
	user.wanted, user.fetching = false, false
	syncTestAdvance(&test, MESSAGE_SYNC_GIVE_UP_INTERVAL_MS)
	State_messageSyncTick(bob)
	user = ServerE2EEState_user(&bob.e2ee[0], DM_E2EE_TEST_ALICE)
	testing.expect(t, user.wanted, "expected the key asked for")
	dmTestApplyKeys(bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
	syncTestRun(bob, server)
	syncTestExpectStored(t, bob, last, last, last)
}
