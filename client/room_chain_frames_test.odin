package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// What the client does once per frame for the chains of a room, however many come in it (#79): a
// newcomer to a room with thousands of them gets each in an envelope of its own.

// One of bob's chains with the one message on it.
@(private = "file")
Written :: struct {
	key:     RoomChainTestSent,
	message: RoomChainTestSent,
}

@(private = "file")
SERVER :: ROOM_CHAIN_TEST_SERVER
@(private = "file")
ROOM :: ROOM_CHAIN_TEST_ROOM

// bob writes count messages in the trio's room, each on a chain of its own as after a restart, and
// alice takes the chains. Oldest first.
@(private = "file")
writeMany :: proc(trio: ^RoomChainTestTrio, count: int) -> []Written {
	written := make([]Written, count, context.temp_allocator)
	for &one, index in written {
		RoomChainRoom_dropSending(State_roomChainRoom(&trio.bob, SERVER, ROOM))
		roomChainTestSend(&trio.bob, text(index))
		one.key = kept(roomChainTestLast(.KeyEnvelope))
		roomChainTestDeliverEnvelope(&trio.bob, one.key, 100 + index)
		roomChainTestDeliverEnvelope(&trio.alice, one.key, 100 + index)
		one.message = kept(roomChainTestLast(.SealedMessage))
		assert(
			index == 0 || one.message.request.clientMessageID !=
				written[index - 1].message.request.clientMessageID,
			"expected a message on each chain",
		)
	}
	return written
}

@(private = "file")
text :: proc(index: int) -> string {
	return fmt.tprintf("message %d", index)
}

@(private = "file")
kept :: proc(sent: RoomChainTestSent) -> RoomChainTestSent {
	copied := sent
	copied.request.bytes = slice.clone(sent.request.bytes, context.temp_allocator)
	return copied
}

// What alice sends when she hears that carol, whom she added, is in the log.
@(private = "file")
aliceAdds :: proc(trio: ^RoomChainTestTrio) {
	roomChainTestDeliverLog(&trio.alice, 2, 3, trio.log[2])
}

// The envelopes sent since before, oldest first, copied.
@(private = "file")
sentSince :: proc(before: int) -> []RoomChainTestSent {
	sent := slice.clone(roomChainTestOfKind(.KeyEnvelope)[before:], context.temp_allocator)
	for &one in sent {
		one = kept(one)
	}
	return sent
}

@(private = "file")
disconnect :: proc(state: ^State) {
	event := ClientTransportRuntimeEvent {
		kind     = .Disconnected,
		serverID = SERVER,
	}
	roomChainTestApply(state, &event)
}

@(private = "file")
expectOpened :: proc(t: ^testing.T, state: ^State, count: int, loc := #caller_location) {
	for index in 0 ..< count {
		entry := roomChainTestEntry(state, 500 + index)
		testing.expectf(
			t,
			entry != nil && entry.content == text(index),
			"expected message %d open, got %v",
			index,
			entry == nil ? RoomMessageSecurity{} : entry.security,
			loc = loc,
		)
	}
}

// How many chains of the room the file on the disk has.
@(private = "file")
chainsOnDisk :: proc(state: ^State) -> int {
	if state.messageCache.worker != nil {
		MessageCacheWorker_pump(state.messageCache.worker, true)
	}
	// The loaded store owns its path.
	path := strings.clone(state.e2ee[0].store.path)
	store := keyStoreLoad(path, state.e2ee[0].store.serverPublicKey)
	defer KeyStore_deinit(&store)
	return KeyStore_roomChainCount(store, ROOM)
}

// The key store is written once for all chains of a frame. When the client crashes before that, it
// has lost chains that the server still has. What they opened is in the message cache, and for one
// more message the client fetches the chain again.
@(test)
testRoomChainsAreSavedOnceAFrame :: proc(t: ^testing.T) {
	COUNT :: 6
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc79_save_once")
	defer configTestRemovePathIfExists(root)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	cacheTestStart(carol, root)
	written := writeMany(&trio, COUNT)
	// On the last chain, but carol hears of it late.
	roomChainTestSend(&trio.bob, "one more")
	late := kept(roomChainTestLast(.SealedMessage))
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	roomChainTestCarolJoins(&trio)

	roomChainTestSameFrame = true
	for forward, index in forwards {
		roomChainTestDeliverEnvelope(carol, forward, 200 + index)
	}
	for one, index in written {
		roomChainTestDeliverMessage(carol, one.message, 500 + index)
	}
	expectOpened(t, carol, COUNT)
	testing.expect_value(t, chainsOnDisk(carol), 0)
	testing.expect_value(t, State_roomChainsNextWaitMS(carol), 0)
	State_roomChainsFinishFrame(carol)
	testing.expect_value(t, chainsOnDisk(carol), COUNT)

	// A crash before that save: the file is as it was.
	clear(&carol.e2ee[0].store.roomChains)
	State_e2eeSaveStore(carol, &carol.e2ee[0])
	cacheTestStart(carol, root)
	testing.expect_value(t, len(carol.e2ee[0].store.roomChains), 0)
	roomChainTestSameFrame = false
	roomChainTestCarolJoins(&trio)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	requests := len(roomChainTestOfKind(.RequestKey))
	for one, index in written {
		roomChainTestDeliverMessage(carol, one.message, 500 + index)
	}
	cacheTestPump(carol)
	expectOpened(t, carol, COUNT)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches)
	roomChainTestDeliverMessage(carol, late, 700)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	roomChainTestSameFrame = true
	for forward, index in forwards {
		roomChainTestDeliverEnvelope(carol, forward, 200 + index)
	}
	roomChainTestDeliverNoKeys(carol)
	roomChainTestEndFrame(carol)
	testing.expect_value(t, roomChainTestEntry(carol, 700).content, "one more")
	// The others wait for a message to prove them (#78).
	testing.expect_value(t, chainsOnDisk(carol), 1)
	testing.expect_value(t, State_roomChainsNextWaitMS(carol), -1)
	// The server had them all: no member was asked.
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests)
}

// A client that ends in the ordinary way writes what is due, with and without a message cache,
// whose thread writes the key stores otherwise.
@(test)
testRoomChainsAreSavedAtTheEnd :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	for hasCache in ([]bool{true, false}) {
		root := configTestCreateTempDir(hasCache ? "hc79_save_end" : "hc79_save_end_plain")
		defer configTestRemovePathIfExists(root)
		pair := roomChainTestPair()
		defer roomChainTestPairDeinit(&pair)
		alice, bob := &pair.alice, &pair.bob
		cacheTestStart(bob, root)
		if !hasCache {
			State_messageCacheDeinit(bob)
		}
		roomChainTestSameFrame = false
		roomChainTestListRoom(bob, 2)
		roomChainTestDeliverLog(bob, 0, 2, ..pair.log)
		roomChainTestPin(bob, roomChainTestBundle(alice, ROOM_CHAIN_TEST_ALICE))
		roomChainTestSend(alice, "hello")
		roomChainTestSameFrame = true
		distribution := roomChainTestLast(.KeyEnvelope)
		roomChainTestDeliverEnvelope(alice, distribution, 1)
		roomChainTestDeliverEnvelope(bob, distribution, 1)
		roomChainTestDeliverMessage(bob, roomChainTestLast(.SealedMessage), 500)
		testing.expect_value(t, chainsOnDisk(bob), 0)
		cacheTestStart(bob, root)
		testing.expect_value(t, len(bob.e2ee[0].store.roomChains), 1)
	}
}

// A chain of this client's own is on the disk as soon as its envelope is out, not at the end of the
// frame.
@(test)
testRoomChainsOwnChainIsSavedAtOnce :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc79_save_own")
	defer configTestRemovePathIfExists(root)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	bob := &pair.bob
	cacheTestStart(bob, root)
	roomChainTestListRoom(bob, 2)
	roomChainTestDeliverLog(bob, 0, 2, ..pair.log)
	roomChainTestPin(bob, roomChainTestBundle(&pair.alice, ROOM_CHAIN_TEST_ALICE))
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestSameFrame = true
	roomChainTestSend(bob, "hello")
	testing.expect_value(t, len(roomChainTestOfKind(.KeyEnvelope)), before + 1)
	testing.expect_value(t, chainsOnDisk(bob), 1)
}

// Messages that wait are looked at again once, after all chains of the frame, and no chain is asked
// for that came in it.
@(test)
testRoomChainsReopenOnceAFrame :: proc(t: ^testing.T) {
	COUNT :: 6
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	roomChainTestCarolJoins(&trio)
	for one, index in written {
		roomChainTestDeliverMessage(carol, one.message, 500 + index)
	}

	requests := len(roomChainTestOfKind(.RequestKey))
	roomChainTestSameFrame = true
	for forward, index in forwards {
		roomChainTestDeliverEnvelope(carol, forward, 200 + index)
		for other in 0 ..< COUNT {
			security := roomChainTestEntry(carol, 500 + other).security
			testing.expect_value(t, security.protection, RoomMessageProtection.Pending)
		}
	}
	// The end of the server's answer to the fetch, after which the client asks the members.
	roomChainTestDeliverNoKeys(carol)
	testing.expect_value(t, State_roomChainsNextWaitMS(carol), 0)
	testing.expect(t, State_roomChainsReopenDue(carol))
	expectOpened(t, carol, COUNT)
	testing.expect(t, !State_roomChainsReopenDue(carol), "expected them looked at once")
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests)
}

// A forged copy and the good one in one frame: the good one is not taken while the forged one is
// held, so the message opens after the first retry, with the server's envelopes.
@(test)
testRoomChainsForgedAndGoodCopyInOneFrame :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	good := sentSince(before)[0]
	forged := kept(roomChainTestForgedBeta(&trio, 0x33))
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverMessage(carol, trio.fromBob, 800)
	roomChainTestDeliverNoKeys(carol)
	roomChainTestSameFrame = true
	roomChainTestDeliverEnvelope(carol, forged, 40)
	roomChainTestDeliverEnvelope(carol, good, 41)
	roomChainTestEndFrame(carol)
	testing.expect_value(
		t,
		roomChainTestEntry(carol, 800).security.protection,
		RoomMessageProtection.Pending,
	)

	fetches := len(roomChainTestOfKind(.FetchKeys))
	carol.roomChainNowOverrideMS += ROOM_CHAIN_RETRY_DELAYS_MS[0]
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	roomChainTestDeliverEnvelope(carol, forged, 40)
	roomChainTestDeliverEnvelope(carol, good, 41)
	roomChainTestEndFrame(carol)
	testing.expect_value(t, roomChainTestEntry(carol, 800).content, "bob before carol")
}

// The member who adds somebody seals the newest chains first, a few in each frame. What the
// newcomer asks for meanwhile goes at once, and not a second time.
@(test)
testRoomChainsForwardsNewestFirstAFewAFrame :: proc(t: ^testing.T) {
	COUNT :: 2 * ROOM_CHAIN_FORWARDS_PER_FRAME + 5
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice := &trio.alice
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestSameFrame = true
	aliceAdds(&trio)
	testing.expect_value(t, len(roomChainTestOfKind(.KeyEnvelope)), before)
	roomChainTestEndFrame(alice)
	testing.expect_value(t, State_roomChainsNextWaitMS(alice), ROOM_CHAIN_FORWARDS_WAIT_MS)
	forwards := sentSince(before)
	testing.expect_value(t, len(forwards), ROOM_CHAIN_FORWARDS_PER_FRAME)
	for forward, index in forwards {
		wanted := written[COUNT - 1 - index].key.request.chainID
		testing.expectf(t, forward.request.chainID == wanted, "expected the newest first: %d", index)
	}

	asked := written[0].key.request.chainID
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, asked)
	testing.expect_value(t, roomChainTestLast(.KeyEnvelope).request.chainID, asked)
	for _ in 0 ..< 3 {
		sent := len(roomChainTestOfKind(.KeyEnvelope))
		roomChainTestEndFrame(alice)
		testing.expect(
			t,
			len(roomChainTestOfKind(.KeyEnvelope)) <= sent + ROOM_CHAIN_FORWARDS_PER_FRAME,
		)
	}
	// Bob's, alice's own and bob's first one, each once.
	expectEachOnce(t, sentSince(before), COUNT + 2)
	testing.expect_value(t, State_roomChainsNextWaitMS(alice), -1)
}

@(private = "file")
expectEachOnce :: proc(
	t: ^testing.T,
	sent: []RoomChainTestSent,
	count: int,
	loc := #caller_location,
) {
	seen := make(map[common.ChainID]bool, context.temp_allocator)
	for one in sent {
		testing.expect(t, !seen[one.request.chainID], "expected no chain sent twice", loc = loc)
		seen[one.request.chainID] = true
	}
	testing.expect_value(t, len(seen), count, loc = loc)
}

// The connection of the member who forwards is lost halfway: the rest follows with the next one,
// once the log is there again.
@(test)
testRoomChainsForwardsGoOnAfterReconnecting :: proc(t: ^testing.T) {
	COUNT :: 2 * ROOM_CHAIN_FORWARDS_PER_FRAME
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice := &trio.alice
	writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	testing.expect_value(t, len(sentSince(before)), ROOM_CHAIN_FORWARDS_PER_FRAME)

	disconnect(alice)
	for _ in 0 ..< 3 {
		roomChainTestEndFrame(alice)
	}
	testing.expect_value(t, len(sentSince(before)), ROOM_CHAIN_FORWARDS_PER_FRAME)
	testing.expect_value(t, State_roomChainsNextWaitMS(alice), -1)

	testApplyConnectedAs(alice, SERVER, ROOM_CHAIN_TEST_ALICE, true)
	roomChainTestListRoom(alice, 3, .Full)
	roomChainTestDeliverLog(alice, 3, 3)
	roomChainTestPin(
		alice,
		roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB),
		roomChainTestBundle(&trio.carol, ROOM_CHAIN_TEST_CAROL),
	)
	for _ in 0 ..< 3 {
		roomChainTestEndFrame(alice)
	}
	expectEachOnce(t, sentSince(before), COUNT + 2)
}

// That member closes the client halfway and does not come back: the newcomer asks for the chain of
// every message that still waits, and another member has it.
@(test)
testRoomChainsNewcomerAsksForTheRest :: proc(t: ^testing.T) {
	COUNT :: ROOM_CHAIN_FORWARDS_PER_FRAME + 4
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol, bob := &trio.carol, &trio.bob
	carol.roomChainNowOverrideMS = 1_000_000
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	testing.expect_value(t, len(forwards), ROOM_CHAIN_FORWARDS_PER_FRAME)
	disconnect(&trio.alice)

	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverLog(bob, 2, 3, trio.log[2])
	for forward, index in forwards {
		roomChainTestDeliverEnvelope(carol, forward, 200 + index)
	}
	requests := len(roomChainTestOfKind(.RequestKey))
	fetches := len(roomChainTestOfKind(.FetchKeys))
	for one, index in written {
		roomChainTestDeliverMessage(carol, one.message, 500 + index)
	}
	// More could come, until none did for a while. Then the server may have more.
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches)
	testing.expect_value(t, State_roomChainsNextWaitMS(carol), ROOM_CHAIN_HISTORY_QUIET_MS)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests)
	roomChainTestDeliverNoKeys(carol)
	missing := COUNT - ROOM_CHAIN_FORWARDS_PER_FRAME
	asked := slice.clone(roomChainTestOfKind(.RequestKey)[requests:], context.temp_allocator)
	testing.expect_value(t, len(asked), missing)
	for request, index in asked {
		roomChainTestAsk(
			bob,
			ROOM_CHAIN_TEST_BOB,
			ROOM_CHAIN_TEST_CAROL,
			request.request.chainID,
		)
		roomChainTestDeliverEnvelope(carol, kept(roomChainTestLast(.KeyEnvelope)), 300 + index)
	}
	expectOpened(t, carol, COUNT)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS

	// Whoever comes online is asked for what is still missing.
	RoomChainRoom_dropSending(State_roomChainRoom(bob, SERVER, ROOM))
	roomChainTestSend(bob, "one more")
	roomChainTestDeliverEnvelope(bob, roomChainTestLast(.KeyEnvelope), 400)
	roomChainTestDeliverMessage(carol, kept(roomChainTestLast(.SealedMessage)), 600)
	requests = len(roomChainTestOfKind(.RequestKey))
	State_roomChainsPeerOnline(carol, SERVER, ROOM_CHAIN_TEST_ALICE)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests + 1)
}

// A newcomer whose chains come live neither fetches them nor asks for them, though messages wait.
// That has an end, even if they never do. After a new sign-in the client fetches at once.
@(test)
testRoomChainsNewcomerWaitsForWhatComes :: proc(t: ^testing.T) {
	COUNT :: 6
	STEP_MS :: ROOM_CHAIN_HISTORY_QUIET_MS - 1
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	roomChainTestCarolJoins(&trio)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	requests := len(roomChainTestOfKind(.RequestKey))
	roomChainTestDeliverEnvelope(carol, forwards[0], 200)
	for one, index in written {
		roomChainTestDeliverMessage(carol, one.message, 500 + index)
	}
	for forward, index in forwards[1:] {
		carol.roomChainNowOverrideMS += STEP_MS
		State_roomChainsTick(carol)
		roomChainTestDeliverEnvelope(carol, forward, 201 + index)
	}
	expectOpened(t, carol, COUNT)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), requests)

	RoomChainRoom_dropSending(State_roomChainRoom(&trio.bob, SERVER, ROOM))
	roomChainTestSend(&trio.bob, "missing")
	roomChainTestDeliverEnvelope(&trio.bob, roomChainTestLast(.KeyEnvelope), 300)
	missing := kept(roomChainTestLast(.SealedMessage))
	roomChainTestSend(&trio.bob, "missing too")
	missingToo := kept(roomChainTestLast(.SealedMessage))
	roomChainTestDeliverMessage(carol, missing, 600)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)

	// The connection ends while the client waits.
	reconnect :: proc(trio: ^RoomChainTestTrio) {
		disconnect(&trio.carol)
		testApplyConnectedAs(&trio.carol, SERVER, ROOM_CHAIN_TEST_CAROL, false)
		roomChainTestPin(
			&trio.carol,
			roomChainTestBundle(&trio.alice, ROOM_CHAIN_TEST_ALICE),
			roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB),
		)
		roomChainTestCarolJoins(trio)
	}
	reconnect(&trio)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
	State_roomChainsTick(carol)
	clear(&carol.e2ee[0].store.roomChains)
	roomChainTestDeliverEnvelope(carol, forwards[0], 500)
	testing.expect(t, State_roomChainRoom(carol, SERVER, ROOM).historyLiveMS > 0)
	fetches = len(roomChainTestOfKind(.FetchKeys))
	reconnect(&trio)
	roomChainTestDeliverMessage(carol, missingToo, 601)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
}

// The fetch began before the first live envelope: it stops at the page that is on its way, and
// goes on from there when they end and a message still waits.
@(test)
testRoomChainsFetchStopsForWhatComes :: proc(t: ^testing.T) {
	COUNT :: 4
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	roomChainTestCarolJoins(&trio)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	for one, index in written {
		roomChainTestDeliverMessage(carol, one.message, 500 + index)
	}
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)

	deliver(carol, forwards[0], 200, false)
	deliver(carol, forwards[0], 200, true)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 2)
	testing.expect_value(t, roomChainTestLast(.FetchKeys).request.afterID, 200)
	// Nothing comes any more, so this time the pages go on.
	deliver(carol, forwards[1], 201, true)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 3)
	testing.expect_value(t, roomChainTestLast(.FetchKeys).request.afterID, 201)
}

// Within one epoch the messages in memory say which chain is newer, not the order in which this
// client got the chains: whoever was forwarded them got the newest first.
@(test)
testRoomChainsForwardsFollowTheMessages :: proc(t: ^testing.T) {
	COUNT :: 5
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice := &trio.alice
	written := writeMany(&trio, COUNT)
	for one, index in written {
		roomChainTestDeliverMessage(alice, one.message, 500 + index)
	}
	slice.reverse(alice.e2ee[0].store.roomChains[:])
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	for forward, index in sentSince(before)[:COUNT] {
		wanted := written[COUNT - 1 - index].key.request.chainID
		testing.expectf(t, forward.request.chainID == wanted, "expected the newest first: %d", index)
	}
}

// A live envelope, or one page of a fetch.
@(private = "file")
deliver :: proc(state: ^State, sent: RoomChainTestSent, id: int, page: bool, hasOlder := true) {
	envelope, wrap, wrapPosition, wrapPath := testEnvelopeSplitFor(
		sent.request.bytes,
		State_selfUserID(state, SERVER),
		Config_encryptionKeyID(state.config),
	)
	isForward := sent.request.senderUserID != 0
	event := ClientTransportRuntimeEvent {
		kind     = page ? .RoomKeysReceived : .RoomKeyEnvelopeReceived,
		serverID = SERVER,
		roomID   = ROOM,
		hasOlder = page && hasOlder,
	}
	append(
		&event.roomKeyEnvelopes,
		common.RoomKeyEnvelope {
			id = id,
			roomId = ROOM,
			epoch = sent.request.epoch,
			senderId = isForward ? sent.request.senderUserID : sent.userID,
			chainId = sent.request.chainID,
			logHash = sent.request.logHash,
			deviceKey = sent.request.deviceKey,
			signer = sent.request.signer,
			envelope = envelope,
			wrap = wrap,
			wrapPosition = wrapPosition,
			wrapPath = wrapPath,
			forwarderId = isForward ? sent.userID : 0,
		},
	)
	roomChainTestApply(state, &event)
}

// No other member can keep a chain from loading for longer than the bound at
// ROOM_CHAIN_HISTORY_WAIT_MAX_MS, whatever they send and how fast. carol's message waits for a
// chain on the last page of the room's envelopes, or for one that the server does not have.
@(test)
testRoomChainsNobodyHoldsBackAChain :: proc(t: ^testing.T) {
	COUNT :: 90
	STEP_MS, ANSWER_MS :: 10, 30
	Case :: struct {
		what:       string,
		periodMS:   i64, // Between alice's envelopes; 0 for none
		isNew:      bool, // Each brings a chain, or all the one that carol has
		pages:      int,
		notStored:  bool,
		withinMS:   i64,
	}
	MAX :: ROOM_CHAIN_HISTORY_WAIT_MAX_MS
	PAGES :: 157 // 5000 envelopes
	paging: i64 = PAGES * (ANSWER_MS + STEP_MS)
	cases := []Case {
		{"nothing sent", 0, false, 2, false, 1000},
		{"one chain again, fast", 400, false, 2, false, 1000},
		{"one chain again, slowly", 520, false, 2, false, 1000},
		{"one chain again, many pages", 1000, false, PAGES, false, paging + 1000},
		{"new chains, fast", 400, true, 2, false, MAX + 1000},
		{"new chains, slowly", 520, true, PAGES, false, MAX + paging + 1000},
		{"a new chain a second", 1000, true, PAGES, false, MAX + paging + 1000},
		{"a chain that only a member has", 520, true, PAGES, true, MAX + paging + 1000},
	}
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	for State_roomChainsNextWaitMS(&trio.alice) >= 0 {
		roomChainTestEndFrame(&trio.alice)
	}
	news := make([dynamic]RoomChainTestSent, context.temp_allocator)
	alpha, beta: RoomChainTestSent
	for forward in sentSince(before) {
		switch forward.request.chainID {
		case trio.alpha.request.chainID:
			alpha = forward
		case trio.beta.request.chainID:
			beta = forward
		case:
			append(&news, forward)
		}
	}
	for one in cases {
		disconnect(carol)
		clear(&carol.e2ee[0].store.roomChains)
		if roomChainTestEntry(carol, 800) != nil {
			cache := ServerRoomCache_roomCache(State_serverRoomCache(carol, SERVER), ROOM)
			for &entry in cache.messages {
				RoomMessageEntry_deinit(&entry)
			}
			clear(&cache.messages)
		}
		testApplyConnectedAs(carol, SERVER, ROOM_CHAIN_TEST_CAROL, false)
		roomChainTestPin(
			carol,
			roomChainTestBundle(&trio.alice, ROOM_CHAIN_TEST_ALICE),
			roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB),
		)
		roomChainTestCarolJoins(&trio)
		deliver(carol, alpha, 1, false)
		carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
		State_roomChainsTick(carol)
		asked := len(roomChainTestOfKind(.FetchKeys))
		requests := len(roomChainTestOfKind(.RequestKey))
		sent := 0
		send :: proc(
			carol: ^State,
			one: Case,
			alpha: RoomChainTestSent,
			news: []RoomChainTestSent,
			sent: ^int,
		) {
			envelope := alpha
			if one.isNew {
				assert(sent^ < len(news), "expected more chains than the case takes")
				envelope = news[sent^]
			}
			sent^ += 1
			deliver(carol, envelope, 1000 + sent^, false)
		}
		if one.periodMS > 0 {
			send(carol, one, alpha, news[:], &sent)
		}
		roomChainTestDeliverMessage(carol, trio.fromBob, 800)
		startMS := carol.roomChainNowOverrideMS
		nextMS, answerMS := startMS + one.periodMS, i64(0)
		isDone := false
		for !isDone && carol.roomChainNowOverrideMS - startMS < one.withinMS {
			carol.roomChainNowOverrideMS += STEP_MS
			now := carol.roomChainNowOverrideMS
			if one.periodMS > 0 && now >= nextMS {
				nextMS += one.periodMS
				send(carol, one, alpha, news[:], &sent)
			}
			fetches := roomChainTestOfKind(.FetchKeys)
			if answerMS > 0 && now >= answerMS {
				answerMS = 0
				page := fetches[asked].request.afterID + 1
				asked += 1
				isLast := page >= one.pages
				deliver(carol, isLast && !one.notStored ? beta : alpha, page, true, !isLast)
			}
			State_roomChainsTick(carol)
			if answerMS == 0 && len(roomChainTestOfKind(.FetchKeys)) > asked {
				answerMS = now + ANSWER_MS
			}
			isDone = one.notStored \
				? len(roomChainTestOfKind(.RequestKey)) > requests \
				: roomChainTestEntry(carol, 800).security.protection == .Encrypted
		}
		testing.expectf(t, isDone, "%s: expected it within %d ms", one.what, one.withinMS)
	}
}

// A pause gives no time back, and neither does a new entry of the log. Being added again does.
@(test)
testRoomChainsHistoryWaitStartsOnce :: proc(t: ^testing.T) {
	COUNT :: 6
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	roomChainTestCarolJoins(&trio)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	deliver(carol, forwards[0], 200, false)
	roomChainTestDeliverMessage(carol, written[0].message, 500)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_WAIT_MAX_MS
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	// After the bound the fetch goes on although chains still come.
	deliver(carol, forwards[1], 201, false)
	deliver(carol, forwards[0], 200, true)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 2)

	log := State_findRoomLog(carol, SERVER, ROOM)
	for &membership in log.memberships {
		if membership.userID == ROOM_CHAIN_TEST_CAROL {
			membership.fromEpoch += 2
		}
	}
	deliver(carol, forwards[2], 202, false)
	deliver(carol, forwards[1], 201, true)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 2)
}

// This client's own chain that its store has lost and the server still has is taken without a
// message, and saved with the frame.
@(test)
testRoomChainsOwnChainFromTheServerIsSaved :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc79_save_own_back")
	defer configTestRemovePathIfExists(root)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	bob := &pair.bob
	cacheTestStart(bob, root)
	roomChainTestListRoom(bob, 2)
	roomChainTestDeliverLog(bob, 0, 2, ..pair.log)
	roomChainTestPin(bob, roomChainTestBundle(&pair.alice, ROOM_CHAIN_TEST_ALICE))
	roomChainTestSend(bob, "hello")
	clear(&bob.e2ee[0].store.roomChains)
	State_e2eeSaveStore(bob, &bob.e2ee[0])
	testing.expect_value(t, chainsOnDisk(bob), 0)
	roomChainTestDeliverEnvelope(bob, roomChainTestLast(.KeyEnvelope), 1)
	testing.expect_value(t, chainsOnDisk(bob), 1)
}

// What starts anew: with a connection the wait and the fetch, and the fetch when a copy was bad,
// whose good one may be on a page that was here.
@(test)
testRoomChainsFetchStartsOver :: proc(t: ^testing.T) {
	COUNT :: 6
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	written := writeMany(&trio, COUNT)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	aliceAdds(&trio)
	forwards := sentSince(before)
	forged := kept(roomChainTestForgedBeta(&trio, 0x33))
	signIn :: proc(trio: ^RoomChainTestTrio) {
		roomChainTestPin(
			&trio.carol,
			roomChainTestBundle(&trio.alice, ROOM_CHAIN_TEST_ALICE),
			roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB),
		)
		roomChainTestCarolJoins(trio)
	}

	// The first chain is here before the log is, and counts all the same.
	deliver(carol, forwards[0], 200, false)
	signIn(&trio)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	roomChainTestDeliverMessage(carol, written[0].message, 500)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches)

	// The wait is over, and the fetch stopped and went on.
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
	State_roomChainsTick(carol)
	deliver(carol, forwards[1], 201, false)
	deliver(carol, forwards[0], 200, true)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_WAIT_MAX_MS

	disconnect(carol)
	testApplyConnectedAs(carol, SERVER, ROOM_CHAIN_TEST_CAROL, false)
	signIn(&trio)
	deliver(carol, forwards[2], 202, false)
	fetches = len(roomChainTestOfKind(.FetchKeys))
	roomChainTestDeliverMessage(carol, written[1].message, 501)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches)
	carol.roomChainNowOverrideMS += ROOM_CHAIN_HISTORY_QUIET_MS
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 1)
	testing.expect_value(t, roomChainTestLast(.FetchKeys).request.afterID, 0)

	// It stops once more, and then a forged copy is thrown away.
	deliver(carol, forwards[3], 203, false)
	deliver(carol, forwards[0], 200, true)
	roomChainTestDeliverMessage(carol, trio.fromBob, 800)
	deliver(carol, forged, 300, false)
	testing.expect(t, roomChainTestRejects(300) == 1, "expected the forged copy rejected")
	carol.roomChainNowOverrideMS += ROOM_CHAIN_RETRY_DELAYS_MS[0]
	State_roomChainsTick(carol)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), fetches + 2)
	testing.expect_value(t, roomChainTestLast(.FetchKeys).request.afterID, 0)
}
