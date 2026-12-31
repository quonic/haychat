package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// The message sync in encrypted rooms: what waits for a sender chain's key, how long, and what
// happens when it comes too late. bob's profile is on the disk, alice sends
// (room_chains_test.odin).

SyncTestRoom :: struct {
	root:         string,
	pair:         RoomChainTestPair,
	server:       ^SyncTestServer,
	nowMS:        i64,
	distribution: RoomChainTestSent, // The key of alice's newest chain
	sent:         [dynamic]RoomChainTestSent,
}

SYNC_TEST_ROOM :: MessageSyncKey{.Room, ROOM_CHAIN_TEST_ROOM}

syncTestRoomInit :: proc(t: ^testing.T, test: ^SyncTestRoom, name: string) {
	roomChainTestBegin(t)
	test.root = configTestCreateTempDir(name)
	test.pair = roomChainTestPair()
	test.nowMS = 1_000_000
	test.server = syncTestServerBegin(t, ROOM_CHAIN_TEST_SERVER)
	cacheTestStart(&test.pair.bob, test.root)
}

syncTestRoomDeinit :: proc(test: ^SyncTestRoom) {
	delete(test.sent)
	SyncTestServer_deinit(test.server)
	roomChainTestPairDeinit(&test.pair)
	configTestRemovePathIfExists(test.root)
	free_all(context.temp_allocator)
}

syncTestSentClone :: proc(sent: RoomChainTestSent) -> RoomChainTestSent {
	copied := sent
	copied.request.bytes = slice.clone(sent.request.bytes, context.temp_allocator)
	return copied
}

// alice sends text to the room, as message 100 and so on, and the server has it. bob is away.
syncTestRoomMessage :: proc(test: ^SyncTestRoom, text: string) -> int {
	alice := &test.pair.alice
	envelopes := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestSend(alice, text)
	if sent := roomChainTestOfKind(.KeyEnvelope); len(sent) > envelopes {
		test.distribution = syncTestSentClone(sent[len(sent) - 1])
		roomChainTestDeliverEnvelope(alice, test.distribution, 1)
	}
	sent := syncTestSentClone(roomChainTestLast(.SealedMessage))
	id := 100 + len(test.sent)
	append(&test.sent, sent)
	roomChainTestDeliverMessage(alice, sent, id)
	return syncTestAdd(
		test.server,
		SYNC_TEST_ROOM,
		{
			kind = .Message,
			messageId = id,
			senderId = ROOM_CHAIN_TEST_ALICE,
			clientMessageId = sent.request.clientMessageID,
			timestamp = CACHE_TEST_TIME,
			sealed = sent.request.bytes,
		},
	)
}

syncTestRoomEdit :: proc(test: ^SyncTestRoom, index, editID: int, text: string) -> int {
	alice := &test.pair.alice
	failure := State_editRoomMessage(
		alice,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		100 + index,
		text,
	)
	assert(failure == "", failure)
	sent := syncTestSentClone(roomChainTestLast(.SealedEdit))
	roomChainTestDeliverEdit(alice, sent, editID)
	return syncTestAdd(
		test.server,
		SYNC_TEST_ROOM,
		{
			kind = .Edit,
			messageId = 100 + index,
			senderId = ROOM_CHAIN_TEST_ALICE,
			clientMessageId = test.sent[index].request.clientMessageID,
			edit = {
				id = editID,
				clientMessageId = sent.request.clientMessageID,
				timestamp = CACHE_TEST_TIME,
				sealed = sent.request.bytes,
			},
		},
	)
}

// The server's entry 3 of the member log about alice's devices as list has them. alice hears of
// it, and writes on phone from now on; bob hears of it when the test says so (roomChainTestAppend).
syncTestRoomPhone :: proc(
	test: ^SyncTestRoom,
	account: TestDeviceAccount,
	phone: TestDevice,
	list: []u8,
) -> (
	entry: []u8,
) {
	alice := &test.pair.alice
	entry = roomChainTestServerEntry(alice, .SetDevices, account, list)
	alice.config.device = {true, phone.privateKey, phone.key}
	syncTestTellDevices(
		alice,
		alice,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ALICE,
		test.pair.serverKey,
		list,
	)
	roomChainTestAppend(entry, list, alice)
	return entry
}

// Starts bob again, without the chains, and signs it in: the room, its log and alice's key.
syncTestRoomSignIn :: proc(test: ^SyncTestRoom, log := true) {
	bob := &test.pair.bob
	clear(&bob.e2ee[0].store.roomChains)
	State_e2eeSaveStore(bob, &bob.e2ee[0])
	cacheTestStart(bob, test.root)
	clear(&test.server.questions)
	bob.e2eeNowOverrideMS = test.nowMS
	State_messageSyncConnected(bob, ROOM_CHAIN_TEST_SERVER, test.server.historyID)
	latest := 0
	for entry in test.server.items {
		latest = entry.item.changeId
	}
	roomChainTestListRoom(bob, 2, lastChangeID = latest)
	roomChainTestPin(bob, roomChainTestBundle(&test.pair.alice, ROOM_CHAIN_TEST_ALICE))
	if log {
		roomChainTestDeliverLog(bob, 0, 2, ..test.pair.log)
	}
}

// The server has no more keys for bob than the envelopes in sent.
syncTestRoomAnswerKeys :: proc(state: ^State, envelopes: ..RoomChainTestSent) {
	for sent in envelopes {
		roomChainTestDeliverEnvelope(state, sent, 1)
	}
	event := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(state, &event)
}

syncTestRoomAdvance :: proc(test: ^SyncTestRoom, passedMS: i64) {
	test.nowMS += passedMS
	test.pair.bob.e2eeNowOverrideMS = test.nowMS
}

// bob is signed in for hours, in steps as long as the client counts.
syncTestRoomStaySignedIn :: proc(test: ^SyncTestRoom, seconds: i64) {
	for _ in 0 ..< seconds * 1000 / MESSAGE_SYNC_COUNT_GAP_MAX_MS {
		syncTestRoomAdvance(test, MESSAGE_SYNC_COUNT_GAP_MAX_MS)
		State_messageSyncTick(&test.pair.bob)
		if !syncTestAnswerOne(&test.pair.bob, test.server) {
			continue
		}
		cacheTestPump(&test.pair.bob)
	}
	syncTestRun(&test.pair.bob, test.server)
}

syncTestRoomCounts :: proc(state: ^State) -> MessageCacheCounts {
	conversation := State_messageCacheConversation(
		state,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	cacheTestPump(state)
	return MessageCacheIndex_counts(conversation.index)
}

// A room nobody opens: its messages and edits wait for the chain's key, the client asks for it, and
// they are in the cache when it comes. Until the log is there nothing is asked.
@(test)
testMessageSyncRoomWaitsForItsKey :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_key")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	syncTestRoomMessage(&test, "two")
	syncTestRoomEdit(&test, 0, 1, "one, edited")
	last := syncTestRoomEdit(&test, 0, 2, "one, edited again")

	syncTestRoomSignIn(&test, log = false)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	first := test.server.asked[0].messageType
	testing.expect_value(t, first, common.MessageType.ClientFetchChangedDirects)
	roomChainTestDeliverLog(bob, 0, 2, ..test.pair.log)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, 0, 0, key = SYNC_TEST_ROOM)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, len(conversation.open), 4)
	serverSync := State_messageSync(bob, ROOM_CHAIN_TEST_SERVER)
	testing.expect(t, !ServerMessageSync_isComplete(serverSync))
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	// The server has none: alice is asked, once.
	requests := len(roomChainTestOfKind(.RequestKey))
	syncTestRoomAnswerKeys(bob)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests + 1)
	asked := len(test.server.asked)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests + 1)
	// She came online later: she is asked again.
	State_roomChainsMemberOnline(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ALICE)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests + 2)
	State_roomChainsMemberOnline(bob, ROOM_CHAIN_TEST_SERVER, 99)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests + 2)

	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	counts := syncTestRoomCounts(bob)
	testing.expect_value(t, counts.messages, 2)
	testing.expect_value(t, counts.edits, 2)
	testing.expect(t, ServerMessageSync_isComplete(serverSync))
	// What waited was kept: the server was not asked again.
	testing.expect_value(t, len(test.server.asked), asked)
	testing.expect_value(t, len(bob.server_room_caches[0].roomCaches[0].messages), 0)
}

// After 24 hours of being signed in the client gives up: the cursor goes on, the mark stays before
// it. When the key comes after all, also after a restart, it is fetched again and the mark is free.
@(test)
testMessageSyncRoomLeavesBehindAndComesBack :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_left")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	for index in 0 ..< 3 {
		syncTestRoomMessage(&test, fmt.tprintf("text %d", index))
	}
	last := test.server.newest
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomStaySignedIn(&test, 23 * 60 * 60)
	syncTestExpectStored(t, bob, 0, 0, key = SYNC_TEST_ROOM)
	testing.expect_value(t, len(syncTestConversation(bob, SYNC_TEST_ROOM).open), 3)
	// The time is counted over a restart, but not while the client is away.
	test.nowMS += 100 * 60 * 60 * 1000
	seconds := bob.e2ee[0].store.sync.signedInSeconds
	syncTestRoomSignIn(&test)
	testing.expect_value(t, bob.e2ee[0].store.sync.signedInSeconds, seconds)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestExpectStored(t, bob, 0, 0, key = SYNC_TEST_ROOM)
	syncTestRoomStaySignedIn(&test, 2 * 60 * 60)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect(
		t,
		len(conversation.leftBehind) == 1 && conversation.leftBehind[0].count == 3,
		"expected the chain left behind",
	)
	testing.expect_value(t, len(bob.e2ee[0].store.sync.seen), 0)
	testing.expect_value(t, syncTestLastMark(test.server, SYNC_TEST_ROOM), 0)

	// The next session asks for the first one once, which still does not open.
	clear(&test.server.asked)
	clear(&test.server.marks)
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	probes := 0
	for send in test.server.asked {
		if send.messageType == .ClientSyncMessages {
			testing.expect_value(t, send.messages.limit, 1)
			testing.expect_value(t, send.messages.afterChangeId, 0)
			probes += 1
		}
	}
	testing.expect_value(t, probes, 1)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestLastMark(test.server, SYNC_TEST_ROOM), 0)
	testing.expect(
		t,
		!State_messageSyncOmits(bob, ROOM_CHAIN_TEST_SERVER, .Room, ROOM_CHAIN_TEST_ROOM),
		"a page has messages that the file does not have",
	)
	// The key is here. Until all is read again the file keeps the cursor that it has.
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	State_messageSyncTick(bob)
	cacheTestPump(bob)
	conversation = syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, conversation.passTo, last)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 3)
	syncTestRoomAdvance(&test, MESSAGE_SYNC_MARK_INTERVAL_MS)
	syncTestRun(bob, test.server)
	testing.expect_value(t, syncTestLastMark(test.server, SYNC_TEST_ROOM), last)
}

// What was left behind and is gone from the server falls off the list with the next session's
// question, and the mark is free without a key.
@(test)
testMessageSyncRoomForgetsWhatTheServerLetGo :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_gone")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	for index in 0 ..< 3 {
		syncTestRoomMessage(&test, fmt.tprintf("text %d", index))
	}
	last := test.server.newest
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomStaySignedIn(&test, 26 * 60 * 60)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)

	// The first is gone. The second is still there, and stays on the list.
	ordered_remove(&test.server.items, 0)
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, 1, key = SYNC_TEST_ROOM)
	testing.expect_value(
		t,
		syncTestConversation(bob, SYNC_TEST_ROOM).leftBehind[0].count,
		2,
	)
	// All of them, a day later in the same session.
	clear(&test.server.items)
	syncTestRoomStaySignedIn(&test, 25 * 60 * 60)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 0)
}

// A member log that does not verify: the room stands still, however long, and nothing of it is
// asked for.
@(test)
testMessageSyncRoomWithAFailedLog :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_log")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test, log = false)
	broken := slice.clone(test.pair.log[1], context.temp_allocator)
	broken[len(broken) - 1] ~= 1
	roomChainTestDeliverLog(bob, 0, 2, test.pair.log[0], broken)
	testing.expect(
		t,
		State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).status == .Failed,
		"expected the log refused",
	)
	syncTestRun(bob, test.server)
	syncTestRoomStaySignedIn(&test, 30 * 60 * 60)
	for send in test.server.asked {
		testing.expect(t, send.messageType != .ClientSyncMessages)
	}
	testing.expect_value(t, syncTestConversation(bob, SYNC_TEST_ROOM).cursor, 0)
}

// The time a message waits does not count while the member log does not verify, whether that began
// here or in an earlier session: its key can be asked for only afterwards.
@(test)
testMessageSyncRoomWaitsAnewAfterAFailedLog :: proc(t: ^testing.T) {
	syncTestRoomRepairedLog(t, false)
}

@(test)
testMessageSyncRoomWaitsAnewAfterALogFailedAtTheStart :: proc(t: ^testing.T) {
	syncTestRoomRepairedLog(t, true)
}

@(private = "file")
syncTestRoomRepairedLog :: proc(t: ^testing.T, failsAtTheStart: bool) {
	HOUR :: 60 * 60
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_repaired")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	last := syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomStaySignedIn(&test, 2 * HOUR)
	testing.expect_value(t, len(bob.e2ee[0].store.sync.seen), 1)

	broken := slice.clone(test.pair.log[1], context.temp_allocator)
	broken[len(broken) - 1] ~= 1
	if failsAtTheStart {
		syncTestRoomSignIn(&test, log = false)
		roomChainTestDeliverLog(bob, 0, 2, test.pair.log[0], broken)
	} else {
		roomChainTestDeliverLog(bob, 2, 3, broken)
	}
	log := State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(log.status == .Failed, "expected the log refused")
	syncTestRoomStaySignedIn(&test, 30 * HOUR)
	testing.expect_value(t, len(bob.e2ee[0].store.sync.seen), 0)

	// Repaired: the message has its 24 hours.
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomStaySignedIn(&test, 23 * HOUR)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, conversation.cursor, 0)
	testing.expect_value(t, len(conversation.open), 1)
	syncTestRoomStaySignedIn(&test, 2 * HOUR)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
}

@(private = "file")
SyncTestRoomEnd :: enum {
	Left, // By bob himself, which deletes its file
	Removed, // Somebody else removed him
	Deleted, // The server says so
}

// bob has two messages of the room, a third waits for its key, and the room is gone for him.
@(private = "file")
syncTestRoomGone :: proc(
	t: ^testing.T,
	test: ^SyncTestRoom,
	end: SyncTestRoomEnd,
) -> (
	last: int,
) {
	syncTestRoomInit(t, test, "hc85_sync_room_gone_at_once")
	bob := &test.pair.bob
	syncTestRoomMessage(test, "one")
	stored := syncTestRoomMessage(test, "two")
	syncTestRoomSignIn(test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, stored, stored, key = SYNC_TEST_ROOM)
	clear(&bob.e2ee[0].store.roomChains)
	last = syncTestRoomMessage(test, "three")
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	conversation.latest = last
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(conversation.open), 1)
	if end == .Deleted {
		State_roomDeleted(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		return
	}
	if end == .Left {
		reason := State_leaveRoom(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		testing.expect_value(t, reason, "")
	}
	State_roomMembershipChanged(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		false,
		ROOM_CHAIN_TEST_BOB,
	)
	return
}

@(test)
testMessageSyncRoomLeftWhileAMessageWaits :: proc(t: ^testing.T) {
	syncTestRoomKeyAfterTheEnd(t, .Left)
}

@(test)
testMessageSyncRoomRemovedWhileAMessageWaits :: proc(t: ^testing.T) {
	syncTestRoomKeyAfterTheEnd(t, .Removed)
}

@(test)
testMessageSyncRoomDeletedWhileAMessageWaits :: proc(t: ^testing.T) {
	syncTestRoomKeyAfterTheEnd(t, .Deleted)
}

// The key comes before the next room list. The message is not finished by that, since the cache
// does not take it any more: it is read when the room is there again, with the others when their
// file is gone.
@(private = "file")
syncTestRoomKeyAfterTheEnd :: proc(t: ^testing.T, end: SyncTestRoomEnd) {
	test: SyncTestRoom
	last := syncTestRoomGone(t, &test, end)
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	testing.expect(t, syncTestConversation(bob, SYNC_TEST_ROOM) == nil)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	State_messageSyncTick(bob)
	kept := end == .Left ? 0 : last - 1
	testing.expect_value(t, syncTestRoomCounts(bob).messages, kept)
	syncTestExpectStored(t, bob, kept, kept, key = SYNC_TEST_ROOM)

	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 3)
}

// bob is back before the worker deleted the file, so the sync goes on from its cursor. The next one
// would say of the new file that it has what the old one had, and is refused.
@(test)
testMessageSyncRoomLeftAndBackAtOnce :: proc(t: ^testing.T) {
	test: SyncTestRoom
	last := syncTestRoomGone(t, &test, .Left)
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	roomChainTestListRoom(bob, 2, lastChangeID = last)
	roomChainTestDeliverLog(bob, 0, 2, ..test.pair.log)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	for rounds := 0; conversation.cursor != last; rounds += 1 {
		assert(rounds < 100, "expected the third message read")
		State_messageSyncTick(bob)
		syncTestAnswerOne(bob, test.server)
	}
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 1)
	testing.expect_value(t, State_messageSync(bob, ROOM_CHAIN_TEST_SERVER).stats.refused, 1)
	syncTestExpectStored(t, bob, 0, 0, key = SYNC_TEST_ROOM)

	syncTestRoomAdvance(&test, 30 * 60 * 1000)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 3)
}

// A room this account is not in any more is let go of, with what waited in it.
@(test)
testMessageSyncRoomThatEnded :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_ended")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAdvance(&test, MESSAGE_SYNC_GIVE_UP_INTERVAL_MS)
	State_messageSyncTick(bob)
	testing.expect_value(t, len(bob.e2ee[0].store.sync.seen), 1)
	cacheTestRoomNoRooms(bob)
	testing.expect(t, syncTestConversation(bob, SYNC_TEST_ROOM) == nil)
	testing.expect_value(t, len(bob.e2ee[0].store.sync.seen), 0)
	syncTestRun(bob, test.server)
	marks := len(test.server.marks)
	syncTestRoomAdvance(&test, MESSAGE_SYNC_MARK_INTERVAL_MS)
	State_messageSyncTick(bob)
	testing.expect_value(t, len(test.server.marks), marks)
}

// A live message in a room, and one whose number says that something is missing.
@(test)
testMessageSyncRoomFollowsLiveMessages :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_live")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	first := syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, first, first, key = SYNC_TEST_ROOM)
	clear(&test.server.asked)
	live :: proc(test: ^SyncTestRoom, index: int, change: common.MessageChange) {
		sent := test.sent[index]
		event := ClientTransportRuntimeEvent {
			kind            = .RoomChatReceived,
			serverID        = ROOM_CHAIN_TEST_SERVER,
			roomID          = ROOM_CHAIN_TEST_ROOM,
			senderID        = ROOM_CHAIN_TEST_ALICE,
			senderNickname  = strings.clone("alice"),
			messageID       = 100 + index,
			timestamp       = strings.clone(CACHE_TEST_TIME),
			message         = strings.clone(""),
			clientMessageID = sent.request.clientMessageID,
			sealed          = slice.clone(sent.request.bytes),
			change          = change,
		}
		roomChainTestApply(&test.pair.bob, &event)
	}
	second := syncTestRoomMessage(&test, "two")
	live(&test, 1, {second, first})
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)
	syncTestExpectStored(t, bob, second, second, key = SYNC_TEST_ROOM)
	third := syncTestRoomMessage(&test, "three")
	fourth := syncTestRoomMessage(&test, "four")
	live(&test, 3, {fourth, third})
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	testing.expect_value(t, test.server.asked[0].messages.afterChangeId, second)
	syncTestExpectStored(t, bob, fourth, fourth, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 4)
}

// The room's transcript says that a message's key never came, only once the client gave up on it.
@(test)
testMessageSyncRoomSaysThatItGaveUp :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_text")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	roomChainTestDeliverMessage(bob, test.sent[0], 100)
	expectText :: proc(t: ^testing.T, state: ^State, expected: string, loc := #caller_location) {
		entry := State_roomMessageEntry(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM, 100)
		text, _, _ := roomMessageDisplay(state, ROOM_CHAIN_TEST_SERVER, entry^)
		testing.expect_value(t, text, expected, loc = loc)
	}
	expectText(t, bob, "Waiting for this message's key from alice")
	syncTestRoomStaySignedIn(&test, 26 * 60 * 60)
	expectText(t, bob, ROOM_KEY_NEVER_CAME_TEXT)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	expectText(t, bob, "one")
}

// The messages that were left behind come with a key backup of another computer, which had their
// keys: the client looks at them again, and the server may be told.
@(test)
testMessageSyncRoomTakesWhatABackupBrings :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_import")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	for index in 0 ..< 3 {
		syncTestRoomMessage(&test, fmt.tprintf("text %d", index))
	}
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 3)
	importTestExport(bob, path)

	importTestForget(bob, test.root)
	syncTestRoomMessage(&test, "text 3")
	last := test.server.newest
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomStaySignedIn(&test, 26 * 60 * 60)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)

	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	added := importTestFinish(bob)
	testing.expect_value(t, added.err, KeyBackupError.None)
	testing.expect_value(t, added.result.messages, 3)
	syncTestRun(bob, test.server)
	// The newest one is not in the backup. The mark stays before it.
	syncTestExpectStored(t, bob, last, last - 1, key = SYNC_TEST_ROOM)
	left := syncTestConversation(bob, SYNC_TEST_ROOM).leftBehind
	testing.expect(t, len(left) == 1 && left[0].count == 1 && left[0].firstChangeID == last)
}

// alice writes in the room on a phone that bob has not heard of, and his copy of the member log
// neither: he has the chain's key, and waits for the log, which says whose phone it is.
@(test)
testMessageSyncRoomWaitsForAnUnknownDevice :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_device")
	defer syncTestRoomDeinit(&test)
	alice, bob := &test.pair.alice, &test.pair.bob
	first := syncTestRoomMessage(&test, "on the desktop")
	onDesktop := test.distribution

	account := testDeviceAccountOf(alice, ROOM_CHAIN_TEST_ALICE)
	phone := TestDeviceAccount_add(&account, 1_500)
	list := TestDeviceAccount_list(account, 1_500)
	entry := syncTestRoomPhone(&test, account, phone, list)
	syncTestRoomMessage(&test, "on the phone")
	last := syncTestRoomEdit(&test, 0, 1, "edited on the phone")

	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, onDesktop, 1)
	roomChainTestDeliverEnvelope(bob, test.distribution, 2)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, first, first, key = SYNC_TEST_ROOM)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	if testing.expect_value(t, len(conversation.open), 2) {
		testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Log)
		testing.expect_value(t, conversation.open[1].wait, MessageSyncWait.Log)
	}
	requests := len(roomChainTestOfKind(.RequestKey))
	roomChainTestAppend(entry, list, bob)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	counts := syncTestRoomCounts(bob)
	testing.expect_value(t, counts.messages, 2)
	testing.expect_value(t, counts.edits, 1)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests)
}

// Two messages of alice were left behind in bob's file, and his client was started again.
@(private = "file")
syncTestRoomLeft :: proc(t: ^testing.T, test: ^SyncTestRoom, name: string) -> (last: int) {
	syncTestRoomInit(t, test, name)
	bob := &test.pair.bob
	syncTestRoomMessage(test, "one")
	last = syncTestRoomMessage(test, "two")
	syncTestRoomSignIn(test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomStaySignedIn(test, 26 * 60 * 60)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	syncTestRoomSignIn(test)
	clear(&test.server.asked)
	return
}

@(private = "file")
syncTestRoomPages :: proc(test: ^SyncTestRoom) -> (count: int) {
	for send in test.server.asked {
		count += send.messageType == .ClientSyncMessages ? 1 : 0
	}
	return
}

// The key came before the room's file was read: that alone brings the messages back, without a
// question whether the first is still there. A write that fails at the end is made good soon.
@(test)
testMessageSyncRoomComesBackAtTheStart :: proc(t: ^testing.T) {
	test: SyncTestRoom
	last := syncTestRoomLeft(t, &test, "hc85_sync_room_start")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	for rounds := 0; syncTestRoomPages(&test) == 0; rounds += 1 {
		assert(rounds < 1000, "expected the room's messages asked for")
		State_messageSyncTick(bob)
		if len(test.server.questions) > 0 &&
		   test.server.questions[0].messageType == .ClientFetchChangedDirects {
			testing.expect(t, syncTestAnswerOne(bob, test.server))
		}
		cacheTestPump(bob)
	}
	testing.expect_value(
		t,
		test.server.questions[0].messages.limit,
		common.SYNC_PAGE_MAX_ITEMS,
	)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, len(conversation.leftBehind), 0)
	cached := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	MessageCacheConversation_noteLoss(cached)
	cacheTestPump(bob)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	// It does not take the day's question to look into the file again.
	conversation.probeDueMS = max(i64)
	syncTestRoomAdvance(&test, 30 * 60 * 1000)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 2)
}

// What was left behind is read again a page at a time. Until all of it was, the file keeps its
// cursor.
@(test)
testMessageSyncRoomComesBackInParts :: proc(t: ^testing.T) {
	test: SyncTestRoom
	last := syncTestRoomLeft(t, &test, "hc85_sync_room_parts")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	test.server.itemsAt = 1
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	conversation: ^MessageSyncConversation
	for rounds := 0; conversation == nil || conversation.readTo != 1; rounds += 1 {
		assert(rounds < 1000, "expected the first message read again")
		State_messageSyncTick(bob)
		syncTestAnswerOne(bob, test.server)
		cacheTestPump(bob)
		conversation = syncTestConversation(bob, SYNC_TEST_ROOM)
	}
	testing.expect_value(t, conversation.passTo, last)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	serverSync := State_messageSync(bob, ROOM_CHAIN_TEST_SERVER)
	testing.expect_value(t, serverSync.question.kind, MessageSyncQuestionKind.None)
	testing.expect(t, !ServerMessageSync_isComplete(serverSync))
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect(t, ServerMessageSync_isComplete(serverSync))
}

// A key that begins behind the messages is tried once. One from an earlier position is tried again.
@(test)
testMessageSyncRoomTriesAKeyOnce :: proc(t: ^testing.T) {
	test: SyncTestRoom
	last := syncTestRoomLeft(t, &test, "hc85_sync_room_tried")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	chains := bob.e2ee[0].store.roomChains
	assert(len(chains) == 1 && chains[0].startIndex == 0, "expected alice's chain")
	// Another message opened with it: an unchecked key that opens nothing is dropped.
	chains[0].startIndex, chains[0].unchecked = 2, false
	syncTestRun(bob, test.server)
	// The page, and whether the first message is still there.
	testing.expect_value(t, syncTestRoomPages(&test), 2)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	if testing.expect_value(t, len(conversation.leftBehind), 1) {
		testing.expect_value(t, conversation.leftBehind[0].count, 2)
	}
	for _ in 0 ..< 3 {
		State_messageSyncKeysChanged(bob, ROOM_CHAIN_TEST_SERVER)
		syncTestRun(bob, test.server)
	}
	testing.expect_value(t, syncTestRoomPages(&test), 2)
	chains[0].startIndex = 0
	State_messageSyncKeysChanged(bob, ROOM_CHAIN_TEST_SERVER)
	syncTestRun(bob, test.server)
	testing.expect_value(t, syncTestRoomPages(&test), 3)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
}

// The entry that stands for the chains above the most that a cursor names does not say which: any
// new chain of the room may be one of them.
@(test)
testMessageSyncRoomTriesANewKeyForTheOthers :: proc(t: ^testing.T) {
	test: SyncTestRoom
	last := syncTestRoomLeft(t, &test, "hc85_sync_room_others")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRun(bob, test.server)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	conversation.leftBehind[0] = {
		firstChangeID = conversation.leftBehind[0].firstChangeID,
		count         = 2,
	}
	conversation.isDirty = true
	State_messageSyncKeysChanged(bob, ROOM_CHAIN_TEST_SERVER)
	clear(&test.server.asked)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	State_messageSyncTick(bob)
	testing.expect_value(t, conversation.passTo, last)
	// The cursor at the end of it is not written, so all of it is done once more.
	cached := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	MessageCacheConversation_noteLoss(cached)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, 0, key = SYNC_TEST_ROOM)
	conversation.probeDueMS = max(i64)
	syncTestRoomAdvance(&test, 30 * 60 * 1000)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
}

// What waits is not waited for any more once the message is deleted, nor are its edits.
@(test)
testMessageSyncRoomForgetsWhatIsDeleted :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_deleted")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	edit := syncTestRoomEdit(&test, 0, 1, "one, edited")
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, len(conversation.open), 2)
	clear(&test.server.items)
	last := syncTestAdd(
		test.server,
		SYNC_TEST_ROOM,
		{
			kind = .Tombstone,
			messageId = 100,
			senderId = ROOM_CHAIN_TEST_ALICE,
			clientMessageId = test.sent[0].request.clientMessageID,
			deletion = {deletedAt = CACHE_TEST_TIME},
		},
	)
	roomChainTestListRoom(bob, 2, lastChangeID = last)
	syncTestRun(bob, test.server)
	asked := test.server.asked[len(test.server.asked) - 1]
	testing.expect_value(t, asked.messages.afterChangeId, edit)
	testing.expect_value(t, len(conversation.open), 0)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
}

// A message and an edit from after a change of the member log that bob has not heard of: they wait
// for the log, which is asked for, and open once it is there.
@(test)
testMessageSyncRoomWaitsForItsLog :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_epoch")
	defer syncTestRoomDeinit(&test)
	alice, bob := &test.pair.alice, &test.pair.bob
	carol := roomChainTestState(test.pair.serverKey, SYNC_TEST_CAROL)
	defer State_deinit(&carol)
	adds := [2]^State{bob, &carol}
	log := roomChainTestLog(
		test.pair.serverKey,
		alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, SYNC_TEST_CAROL},
	)
	assert(string(log[1]) == string(test.pair.log[1]), "expected the same log, and one more entry")
	roomChainTestPin(alice, roomChainTestBundle(&carol, SYNC_TEST_CAROL))
	roomChainTestListRoom(alice, 3)
	roomChainTestDeliverLog(alice, 2, 3, log[2])
	syncTestRoomMessage(&test, "after carol came")
	last := syncTestRoomEdit(&test, 0, 1, "after carol came, edited")

	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).fetching = false
	syncTestRun(bob, test.server)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	if testing.expect_value(t, len(conversation.open), 2) {
		testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Log)
		testing.expect_value(t, conversation.open[1].wait, MessageSyncWait.Log)
	}
	testing.expect(
		t,
		State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).fetching,
		"expected the log asked for",
	)
	roomChainTestPin(bob, roomChainTestBundle(&carol, SYNC_TEST_CAROL))
	roomChainTestDeliverLog(bob, 2, 3, log[2])
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	counts := syncTestRoomCounts(bob)
	testing.expect_value(t, counts.messages, 1)
	testing.expect_value(t, counts.edits, 1)
}

@(private = "file")
SYNC_TEST_CAROL :: 43

// More messages wait for one key than the client keeps in memory: those above are fetched again
// when it comes. While the server is asked for the key nothing more is read.
@(test)
testMessageSyncRoomKeepsOnlySoMany :: proc(t: ^testing.T) {
	// As many wait for another key as leave place for all but the last of alice's messages.
	COUNT :: common.SYNC_PAGE_MAX_ITEMS + 10
	OTHERS :: MESSAGE_SYNC_HELD_ITEMS_MAX - (COUNT - 1)
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_many")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	test.server.newest = OTHERS
	syncTestRoomMessage(&test, "one")
	first := test.server.items[0].item
	for index in 1 ..= COUNT - 2 {
		// The same one under other numbers: only the first can be right.
		first.messageId = 1000 + index
		syncTestAdd(test.server, SYNC_TEST_ROOM, first)
	}
	syncTestRoomSignIn(&test)
	// bob hears of the last one only from the page that has it.
	last := syncTestRoomMessage(&test, "two")
	syncTestRun(bob, test.server)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, conversation.readTo, OTHERS + common.SYNC_PAGE_MAX_ITEMS)
	for index in 1 ..= OTHERS {
		inject_at(
			&conversation.open,
			index - 1,
			MessageSyncOpenItem {
				changeID = index,
				messageID = 10_000 + index,
				senderUserID = ROOM_CHAIN_TEST_ALICE,
				wait = .Key,
				isHeld = true,
				header = {epoch = 2, chainID = {0 = 0xff}},
			},
		)
	}
	syncTestRoomAnswerKeys(bob)
	syncTestRun(bob, test.server)
	testing.expect_value(t, conversation.readTo, last)
	testing.expect_value(t, len(conversation.open), OTHERS + COUNT)
	testing.expect_value(
		t,
		MessageSyncProgress_heldCount(conversation.progress),
		MESSAGE_SYNC_HELD_ITEMS_MAX,
	)
	clear(&test.server.asked)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	// A few in each round of the frame loop.
	testing.expect(t, State_messageSyncTick(bob))
	testing.expect_value(
		t,
		len(conversation.open),
		OTHERS + COUNT - MESSAGE_SYNC_RECHECKS_PER_TICK,
	)
	for State_messageSyncTick(bob) {}
	// The server has no key for the others.
	syncTestRoomAnswerKeys(bob)
	syncTestRun(bob, test.server)
	testing.expect_value(t, syncTestRoomPages(&test), 1)
	testing.expect_value(t, len(conversation.open), OTHERS)
	for index in 1 ..= OTHERS {
		MessageSyncProgress_forgetMessage(&conversation.progress, 10_000 + index)
	}
	State_messageSyncKeysChanged(bob, ROOM_CHAIN_TEST_SERVER)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 2)
}

// Nobody has said anything of alice's key in this session: a message that her pinned key did not
// sign waits, and the server is asked.
@(test)
testMessageSyncRoomAsksForTheSender :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_sender")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	forged := syncTestRoomMessage(&test, "one")
	sealed := test.server.items[0].item.sealed
	sealed[len(sealed) - 1] ~= 1
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	alice := ServerE2EEState_user(&bob.e2ee[0], ROOM_CHAIN_TEST_ALICE)
	alice.status, alice.wanted, alice.fetching = .Unknown, false, false
	syncTestRun(bob, test.server)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	if testing.expect_value(t, len(conversation.open), 1) {
		testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Sender)
	}
	alice = ServerE2EEState_user(&bob.e2ee[0], ROOM_CHAIN_TEST_ALICE)
	testing.expect(t, alice.wanted || alice.fetching, "expected her key asked for")
	roomChainTestPin(bob, roomChainTestBundle(&test.pair.alice, ROOM_CHAIN_TEST_ALICE))
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, forged, forged, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 0)
}

// A member hands out a key that is not the chain's (#78), before the messages are read and again
// while they wait: they are not done with. The copy is rejected, and the right key opens them.
@(test)
testMessageSyncRoomWaitsAfterAWrongKey :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_wrong")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	last := syncTestRoomMessage(&test, "two")
	syncTestRoomSignIn(&test)
	for id in 1 ..= 2 {
		roomChainTestDeliverEnvelope(bob, test.distribution, id)
		chains := bob.e2ee[0].store.roomChains
		assert(len(chains) == 1 && chains[0].unchecked, "expected alice's chain, unchecked")
		chains[0].chainKey[0] ~= 1
		syncTestRun(bob, test.server)
		testing.expect_value(t, len(roomChainTestOfKind(.RejectEnvelope)), id)
		testing.expect_value(t, len(bob.e2ee[0].store.roomChains), 0)
		conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
		if testing.expect_value(t, len(conversation.open), 2) {
			testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Key)
			testing.expect_value(t, conversation.open[1].wait, MessageSyncWait.Key)
		}
		syncTestExpectStored(t, bob, 0, 0, key = SYNC_TEST_ROOM)
	}
	roomChainTestDeliverEnvelope(bob, test.distribution, 3)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 2)
}

// The database was exchanged while the client is signed in, which an answer says: everything is
// read from the beginning, rooms too. What is here is recognized without its key.
@(test)
testMessageSyncRoomStartsAgainInTheSameSession :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_history")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	last := syncTestRoomMessage(&test, "two")
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	// alice deletes the first. The other database is from before that.
	alicePrivate, privateOK := common.identityPrivateKeyFromHex(test.pair.alice.config.private_key)
	alicePublic, publicOK := common.identityPublicKeyFromHex(test.pair.alice.config.public_key)
	signature, signedOK := common.signRoomMessageDelete(
		{
			serverIdentityPublicKey = test.pair.serverKey,
			conversationID = ROOM_CHAIN_TEST_ROOM,
			senderUserID = ROOM_CHAIN_TEST_ALICE,
			original = test.sent[0].request.clientMessageID,
		},
		alicePrivate,
	)
	assert(privateOK && publicOK && signedOK, "expected alice's delete signed")
	MessageCacheWorker_remove(
		bob.messageCache.worker,
		State_messageCacheConversation(
			bob,
			ROOM_CHAIN_TEST_SERVER,
			.Room,
			ROOM_CHAIN_TEST_ROOM,
		),
		{
			senderUserID = ROOM_CHAIN_TEST_ALICE,
			messageID = 100,
			clientMessageID = test.sent[0].request.clientMessageID,
			signature = signature,
			signedBy = common.VerifyingKey(alicePublic),
		},
	)
	cacheTestPump(bob)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 1)

	store := &bob.e2ee[0].store
	clear(&store.roomChains)
	append(&store.sync.seen, KeyStoreSeen{.Room, ROOM_CHAIN_TEST_ROOM, last, 5})
	test.server.historyID = {0 = 2}
	clear(&test.server.asked)
	requests := len(roomChainTestOfKind(.FetchKeys))
	syncTestConversation(bob, SYNC_TEST_ROOM).latest = last + 1
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	testing.expect_value(t, len(store.sync.seen), 0)
	testing.expect_value(t, syncTestConversation(bob, SYNC_TEST_ROOM).readTo, 0)
	syncTestRun(bob, test.server)
	if testing.expect_value(t, len(test.server.asked), 3) {
		testing.expect_value(t, test.server.asked[0].messages.afterChangeId, last)
		testing.expect_value(
			t,
			test.server.asked[1].messageType,
			common.MessageType.ClientFetchChangedDirects,
		)
		testing.expect_value(t, test.server.asked[2].messages.afterChangeId, 0)
	}
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 1)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), requests)
	testing.expect_value(t, store.sync.historyID, test.server.historyID)
}

// What waited in one session waits in the next one of the same client, which asks for the key again
// and keeps count of the time.
@(test)
testMessageSyncRoomWaitsOnInTheNextSession :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_session")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	syncTestRoomAdvance(&test, MESSAGE_SYNC_GIVE_UP_INTERVAL_MS)
	State_messageSyncTick(bob)
	testing.expect_value(t, len(bob.e2ee[0].store.sync.seen), 1)
	serverSync := State_messageSync(bob, ROOM_CHAIN_TEST_SERVER)
	State_messageSyncTick(bob)
	syncTestRoomAdvance(&test, 5000)
	State_messageSyncSessionEnded(bob, ROOM_CHAIN_TEST_SERVER)
	testing.expect_value(t, serverSync.savedMS, test.nowMS)

	testApplyConnectedAs(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_BOB, false)
	State_messageSyncConnected(bob, ROOM_CHAIN_TEST_SERVER, test.server.historyID)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	roomChainTestListRoom(bob, 2, lastChangeID = test.server.newest)
	roomChainTestPin(bob, roomChainTestBundle(&test.pair.alice, ROOM_CHAIN_TEST_ALICE))
	syncTestRun(bob, test.server)
	syncTestRoomAdvance(&test, MESSAGE_SYNC_GIVE_UP_INTERVAL_MS)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(syncTestConversation(bob, SYNC_TEST_ROOM).open), 1)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
}

// A key backup brings a message that still waits for its key: it waits no more.
@(test)
testMessageSyncRoomTakesABackupWhileItWaits :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_import_early")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	last := syncTestRoomMessage(&test, "one")
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	syncTestRun(bob, test.server)
	importTestExport(bob, path)
	importTestForget(bob, test.root)
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestRoomAnswerKeys(bob)
	testing.expect_value(t, len(syncTestConversation(bob, SYNC_TEST_ROOM).open), 1)
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	added := importTestFinish(bob)
	testing.expect_value(t, added.result.messages, 1)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
}

// The sync looks at a few waiting items in each round. Those whose chains came meanwhile are not
// asked for (#79).
@(test)
testMessageSyncRoomAsksForNoChainItHas :: proc(t: ^testing.T) {
	COUNT :: 2 * MESSAGE_SYNC_RECHECKS_PER_TICK + 5
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc79_sync_room_held")
	defer syncTestRoomDeinit(&test)
	alice, bob := &test.pair.alice, &test.pair.bob
	keys := make([dynamic]RoomChainTestSent, context.temp_allocator)
	for index in 0 ..< COUNT {
		if index > 0 {
			room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
			RoomChainRoom_dropSending(room)
			roomChainTestSend(alice, "on a new chain")
			key := syncTestSentClone(roomChainTestLast(.KeyEnvelope))
			roomChainTestDeliverEnvelope(alice, key, 10 + index)
			append(&keys, key)
			sent := syncTestSentClone(roomChainTestLast(.SealedMessage))
			roomChainTestDeliverMessage(alice, sent, 100 + index)
			syncTestAdd(
				test.server,
				SYNC_TEST_ROOM,
				{
					kind = .Message,
					messageId = 100 + index,
					senderId = ROOM_CHAIN_TEST_ALICE,
					clientMessageId = sent.request.clientMessageID,
					timestamp = CACHE_TEST_TIME,
					sealed = sent.request.bytes,
				},
			)
			continue
		}
		syncTestRoomMessage(&test, "the first")
		append(&keys, test.distribution)
	}
	syncTestRoomSignIn(&test)
	syncTestRun(bob, test.server)
	conversation := syncTestConversation(bob, SYNC_TEST_ROOM)
	testing.expect_value(t, len(conversation.open), COUNT)
	requests := len(roomChainTestOfKind(.RequestKey))
	syncTestRoomAnswerKeys(bob, ..keys[:])
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(conversation.open), 0)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests)
}
