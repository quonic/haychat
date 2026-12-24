package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// The message cache in encrypted rooms (message_cache_state.odin): the messages open without
// their chain and without the server's sealed bytes, and the file goes when the room does: at
// once when the user leaves, a week later when somebody else ended it, never when it came back.

@(private = "file")
CACHE_TEST_DAY_US :: 24 * 60 * 60 * 1_000_000

@(private = "file")
CacheTestRoom :: struct {
	root:     string,
	pair:     RoomChainTestPair, // bob's profile is on the disk
	messages: [2]RoomChainTestSent, // 100 and 101
	edit:     RoomChainTestSent, // Edit 1 of message 101
}

// alice says "first" and "second", and edits the second to "second, edited"; bob has opened all.
@(private = "file")
cacheTestRoomInit :: proc(t: ^testing.T, test: ^CacheTestRoom, name: string) {
	roomChainTestBegin(t)
	test.root = configTestCreateTempDir(name)
	test.pair = roomChainTestPair()
	alice, bob := &test.pair.alice, &test.pair.bob
	cacheTestStart(bob, test.root)
	cacheTestRoomSignIn(test)
	for text, index in ([]string{"first", "second"}) {
		roomChainTestSend(alice, text)
		if index == 0 {
			distribution := roomChainTestLast(.KeyEnvelope)
			roomChainTestDeliverEnvelope(alice, distribution, 1)
			roomChainTestDeliverEnvelope(bob, distribution, 1)
		}
		test.messages[index] = cacheTestSentClone(roomChainTestLast(.SealedMessage))
		roomChainTestDeliverMessage(alice, test.messages[index], 100 + index)
		roomChainTestDeliverMessage(bob, test.messages[index], 100 + index, CACHE_TEST_TIME)
	}
	failure := State_editRoomMessage(
		alice,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		101,
		"second, edited",
	)
	assert(failure == "", "expected the edit sent")
	test.edit = cacheTestSentClone(roomChainTestLast(.SealedEdit))
	roomChainTestDeliverEdit(bob, test.edit, 1)
	cacheTestPump(bob)
}

@(private = "file")
cacheTestSentClone :: proc(sent: RoomChainTestSent) -> RoomChainTestSent {
	copied := sent
	copied.request.bytes = slice.clone(sent.request.bytes, context.temp_allocator)
	return copied
}

@(private = "file")
cacheTestRoomDeinit :: proc(test: ^CacheTestRoom) {
	roomChainTestPairDeinit(&test.pair)
	configTestRemovePathIfExists(test.root)
	free_all(context.temp_allocator)
}

// What bob's server sends after a sign-in: the room and its log.
@(private = "file")
cacheTestRoomSignIn :: proc(test: ^CacheTestRoom) {
	roomChainTestListRoom(&test.pair.bob, 2)
	roomChainTestDeliverLog(&test.pair.bob, 0, 2, ..test.pair.log)
}

@(private = "file")
cacheTestRoomNoRooms :: proc(state: ^State) {
	roomChainTestListRoom(state, 2, roomIDs = {})
}

// Starts bob's client again nowUS, without the room's chains.
@(private = "file")
cacheTestRoomRestart :: proc(test: ^CacheTestRoom, nowUS: i64 = CACHE_TEST_NOW_US) {
	bob := &test.pair.bob
	clear(&bob.e2ee[0].store.roomChains)
	State_e2eeSaveStore(bob, &bob.e2ee[0])
	cacheTestStart(bob, test.root, nowUS)
}

// The room's newest page, without a sealed byte unless they are asked for.
@(private = "file")
cacheTestRoomPage :: proc(
	test: ^CacheTestRoom,
	sealed := false,
	firstID := 100,
	timestamp := CACHE_TEST_TIME,
) {
	bob := &test.pair.bob
	State_messageCacheHistoryRequested(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
		0,
	)
	page := ClientTransportRuntimeEvent {
		kind     = .RoomHistoryReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	for sent, index in test.messages {
		message := common.StoredChatMessage {
			id              = firstID + index,
			senderId        = ROOM_CHAIN_TEST_ALICE,
			senderNickname  = strings.clone("alice"),
			roomId          = ROOM_CHAIN_TEST_ROOM,
			timestamp       = strings.clone(timestamp),
			content         = strings.clone(""),
			clientMessageId = sent.request.clientMessageID,
			sealed          = sealed ? slice.clone(sent.request.bytes) : nil,
		}
		if index == 1 {
			message.editCount = 1
			message.lastEdit = {
				id              = 1,
				clientMessageId = test.edit.request.clientMessageID,
				timestamp       = strings.clone(CACHE_TEST_TIME),
				content         = strings.clone(""),
				sealed          = sealed ? slice.clone(test.edit.request.bytes) : nil,
			}
		}
		append(&page.messages, message)
	}
	roomChainTestApply(bob, &page)
}

@(private = "file")
cacheTestRoomPath :: proc(test: ^CacheTestRoom) -> string {
	return keyBackupTestJoin(
		test.root,
		"cache",
		test.pair.bob.config.servers[0].pinned_server_fingerprint,
		fmt.tprintf("r%d.hcmsgs", ROOM_CHAIN_TEST_ROOM),
	)
}

@(private = "file")
cacheTestRoomExpect :: proc(
	t: ^testing.T,
	test: ^CacheTestRoom,
	loc := #caller_location,
) {
	bob := &test.pair.bob
	first, second := roomChainTestEntry(bob, 100), roomChainTestEntry(bob, 101)
	if !testing.expect(t, first != nil && second != nil, "expected both messages", loc = loc) {
		return
	}
	testing.expectf(
		t,
		first.security.protection == .Encrypted && first.content == "first",
		"expected the first message, got %v %q",
		first.security,
		first.content,
		loc = loc,
	)
	testing.expectf(
		t,
		second.content == "second" &&
		second.edit.status == .Verified &&
		second.edit.shownContent == "second, edited",
		"expected the second message with its edit, got %v %q, %v %q",
		second.security,
		second.content,
		second.edit.status,
		second.edit.shownContent,
		loc = loc,
	)
}

@(test)
testMessageCacheShowsRoomMessagesWithoutTheirChain :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc85_room_restart")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob

	cacheTestRoomRestart(&test)
	testing.expect_value(t, len(bob.e2ee[0].store.roomChains), 0)
	cacheTestRoomSignIn(&test)
	cacheTestRoomPage(&test)
	waiting := roomChainTestEntry(bob, 100).security
	testing.expect(
		t,
		waiting.protection == .Pending && waiting.wait == .Cache,
		"expected the messages to wait for the file",
	)
	cacheTestPump(bob)
	cacheTestRoomExpect(t, &test)
	// With the file read it needs no second look.
	cacheTestRoomRestart(&test)
	cacheTestRoomSignIn(&test)
	_ = State_messageCacheConversation(bob, ROOM_CHAIN_TEST_SERVER, .Room, ROOM_CHAIN_TEST_ROOM)
	cacheTestPump(bob)
	// Dated later than the first time, by a server that does so to every message.
	cacheTestRoomPage(&test, timestamp = "2026-12-01 23:00:00+00")
	cacheTestRoomExpect(t, &test)
	first, _ := parseServerTimestampUS(CACHE_TEST_TIME)
	for id in 100 ..= 101 {
		shown, _ := parseServerTimestampUS(roomChainTestEntry(bob, id).timestamp)
		testing.expect_value(t, shown, first)
	}

	// The same messages under other IDs, with all their bytes, are copies.
	cacheTestRoomRestart(&test)
	cacheTestRoomSignIn(&test)
	cacheTestRoomPage(&test, sealed = true, firstID = 300)
	cacheTestPump(bob)
	for id in 300 ..= 301 {
		entry := roomChainTestEntry(bob, id)
		testing.expectf(
			t,
			entry.security.failure == .Replayed && entry.content == "",
			"expected message %d marked as a copy, got %v",
			id,
			entry.security,
		)
	}
}

// Room messages of both versions open from the file, and one whose signed commitment is to another
// key than the file has does not.
@(test)
testMessageCacheRoomCommitments :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc85_room_commitment")
	defer cacheTestRoomDeinit(&test)
	alice, bob := &test.pair.alice, &test.pair.bob
	alicePrivate, _ := common.identityPrivateKeyFromHex(alice.config.private_key)
	alicePublic, _ := common.identityPublicKeyFromHex(alice.config.public_key)
	conversation := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	page := ClientTransportRuntimeEvent {
		kind     = .RoomHistoryReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	CHANGES :: [?]string{"version 1", "version 2", "commitment", "signature"}
	for change, index in CHANGES {
		message := MessageCacheMessage {
			messageID       = 200 + index,
			senderUserID    = ROOM_CHAIN_TEST_ALICE,
			timeUS          = CACHE_TEST_NOW_US,
			clientMessageID = {0 = 0xC0, 1 = u8(index)},
			identityKey     = alicePublic,
			evidenceKind    = .RoomMessage,
			messageKey      = {0 = 7, 1 = u8(index)},
		}
		roomContext := common.RoomMessageContext {
			serverIdentityPublicKey = conversation.key.serverKey,
			roomID                  = ROOM_CHAIN_TEST_ROOM,
			senderUserID            = ROOM_CHAIN_TEST_ALICE,
			clientMessageID         = message.clientMessageID,
		}
		header := common.RoomMessageHeader{2, {0 = 9}, u32(index)}
		plaintext: [256]u8
		length, _ := common.encodeSealedDirectMessagePlaintext("a text", plaintext[:])
		sealed: [common.SEALED_ROOM_MESSAGE_MAX_BYTES]u8
		seal := index == 0 ? common.sealRoomMessageV1 : common.sealRoomMessage
		n, err := seal(
			roomContext,
			header,
			message.messageKey,
			plaintext[:length],
			alicePrivate,
			sealed[:],
		)
		assert(err == .None, "expected the message sealed")
		message.evidence = sealed[:n]
		switch change {
		case "commitment":
			commitment := common.messageKeyCommitment(common.MessageKey{0 = 1})
			copy(sealed[1 + 8 + common.CHAIN_ID_SIZE + 4:], commitment[:])
			aad := common.makeRoomMessageAAD(roomContext, header)
			testResignSealed(alice, common.ROOM_MESSAGE_SIGNATURE_DOMAIN, aad[:], sealed[:n])
			decoded, _ := common.decodeSealedRoomMessage(sealed[:n])
			assert(
				decoded.commitment == commitment &&
				common.verifyRoomMessageSignature(decoded, roomContext, alicePublic) == .None,
				"expected alice's signature over the other commitment",
			)
		case "signature":
			sealed[n - 1] ~= 1
		}
		MessageCacheWorker_put(bob.messageCache.worker, conversation, message)
		append(
			&page.messages,
			common.StoredChatMessage {
				id = message.messageID,
				senderId = ROOM_CHAIN_TEST_ALICE,
				senderNickname = strings.clone("alice"),
				roomId = ROOM_CHAIN_TEST_ROOM,
				timestamp = strings.clone(CACHE_TEST_TIME),
				content = strings.clone(""),
				clientMessageId = message.clientMessageID,
			},
		)
	}
	cacheTestPump(bob)
	roomChainTestApply(bob, &page)
	for change, index in CHANGES {
		entry := roomChainTestEntry(bob, 200 + index)
		isShown := entry.security.protection == .Encrypted && entry.content == "a text"
		testing.expectf(
			t,
			isShown == (index < 2) && (isShown || entry.content == ""),
			"%s: %v %q",
			change,
			entry.security,
			entry.content,
		)
	}
	testing.expect_value(t, roomChainTestEntry(bob, 201).security.header.index, 1)
}

// The account is taken out of the room, or the room is deleted: the file stays for a week, and
// for good when the room comes back within it.
@(test)
testMessageCacheKeepsAnEndedRoomForAWeek :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc85_room_ended")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	path := cacheTestRoomPath(&test)
	testing.expect(t, os.exists(path), "expected the room's file")

	endedAt :: proc(state: ^State) -> i64 {
		file, known := KeyStore_cacheFile(&state.e2ee[0].store, .Room, ROOM_CHAIN_TEST_ROOM)
		return known ? file.endedAt : -1
	}
	now: i64 = CACHE_TEST_NOW_US
	cacheTestRoomNoRooms(bob)
	testing.expect_value(t, endedAt(bob), now / 1_000_000)
	// Six days later nothing has happened, and a restart does not start the week again.
	now += 6 * CACHE_TEST_DAY_US
	cacheTestRoomRestart(&test, now)
	cacheTestRoomNoRooms(bob)
	cacheTestPump(bob)
	testing.expect_value(t, endedAt(bob), i64(CACHE_TEST_NOW_US / 1_000_000))
	testing.expect(t, os.exists(path), "expected the file kept for a week")

	// The room is back, on the eighth day: this session's list counts, not the time alone.
	now += 2 * CACHE_TEST_DAY_US
	cacheTestRoomRestart(&test, now)
	bob.messageCache.lastCheck = {}
	cacheTestPump(bob)
	testing.expect(t, os.exists(path), "expected nothing deleted before the room list came")
	cacheTestRoomSignIn(&test)
	cacheTestPump(bob)
	testing.expect_value(t, endedAt(bob), 0)
	cacheTestRoomPage(&test)
	cacheTestPump(bob)
	cacheTestRoomExpect(t, &test)

	// It ends again, and stays away. The key store lost what it knew of the file meanwhile.
	cacheTestRoomNoRooms(bob)
	clear(&bob.e2ee[0].store.cacheFiles)
	cacheTestRoomRestart(&test, now)
	cacheTestRoomNoRooms(bob)
	testing.expect_value(t, endedAt(bob), now / 1_000_000)
	now += 7 * CACHE_TEST_DAY_US
	cacheTestRoomRestart(&test, now)
	cacheTestRoomNoRooms(bob)
	cacheTestPump(bob)
	testing.expect(t, !os.exists(path), "expected the file deleted after a week")
	testing.expect_value(t, endedAt(bob), -1)
}

// The user's own leave takes the messages at once; a removal by somebody else does not.
@(test)
testMessageCacheGoesWhenTheUserLeaves :: proc(t: ^testing.T) {
	cacheTestRoomLeft(t, true)
}

@(test)
testMessageCacheStaysAfterARemoval :: proc(t: ^testing.T) {
	cacheTestRoomLeft(t, false)
}

@(private = "file")
cacheTestRoomLeft :: proc(t: ^testing.T, leaves: bool) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc85_room_left")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	path := cacheTestRoomPath(&test)
	if leaves {
		reason := State_leaveRoom(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		testing.expect_value(t, reason, "")
	}
	cacheTestPump(bob)
	testing.expect(t, os.exists(path), "expected the file kept until the server answers")
	State_roomMembershipChanged(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		false,
		ROOM_CHAIN_TEST_BOB,
	)
	cacheTestRoomNoRooms(bob)
	cacheTestPump(bob)
	testing.expectf(
		t,
		os.exists(path) == !leaves,
		"expected the file gone only after the user's own leave (%v)",
		leaves,
	)
}
