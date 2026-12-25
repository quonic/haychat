package client

import "../common"
import "core:slice"
import "core:strings"
import "core:testing"

// The message sync and the devices that sign (protocol 54, #86, message_devices.odin): the cursor
// waits before what a device signed that is not known here until the server has said what it knows,
// and before what names a device list that is missing. alice writes on a phone, a device of its
// own; bob syncs (message_sync_state_test.odin).

// What alice signs a delete with: her phone's key, or the account key when she has none.
@(private = "file")
syncTestDeleteByAlice :: proc(test: ^SyncTest, row: CacheTestRow) -> int {
	key, failure := State_messageSigningKey(&test.alice, DM_E2EE_TEST_SERVER)
	assert(failure == "", failure)
	signature, ok := common.signDirectMessageDelete(
		{
			serverIdentityPublicKey = test.serverKey,
			conversationID = DM_E2EE_TEST_BOB,
			senderUserID = row.senderID,
			original = row.clientMessageID,
		},
		key,
	)
	assert(ok, "expected the delete signed")
	return syncTestDelete(test, row, signature, common.MessageSigningKey_signer(key))
}

// The server's answer about userID's account, whose computer writer is: its keys, which name lists,
// and the lists.
syncTestTellDevices :: proc(
	state, writer: ^State,
	serverID, userID: int,
	serverKey: common.IdentityPublicKeyBytes,
	lists: ..[]u8,
) {
	accountKey, keyOK := common.identityPublicKeyFromHex(writer.config.public_key)
	keys, ok := Config_deviceKeyBundle(writer.config, serverKey, testListNames(..lists))
	assert(ok && keyOK, "expected the computer's keys")
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = serverID,
	}
	append(&event.userKeys, common.UserKeyBundle_fromDeviceKeyBundle(keys, accountKey, userID))
	for list in lists {
		append(&event.userDeviceLists, common.UserDeviceList{userID, slice.clone(list)})
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The same about alice, to bob or to herself.
@(private = "file")
syncTestTellAlices :: proc(test: ^SyncTest, state: ^State, list: []u8) {
	syncTestTellDevices(
		state,
		&test.alice,
		DM_E2EE_TEST_SERVER,
		DM_E2EE_TEST_ALICE,
		test.serverKey,
		list,
	)
}

@(private = "file")
syncTestFetchedAlice :: proc() -> (count: int) {
	for userID in dmTestFetches {
		count += userID == DM_E2EE_TEST_ALICE ? 1 : 0
	}
	return
}

// alice wrote a message, an edit and a delete on a phone that bob has not heard of. The cursor
// stays before them, the deleted message is only hidden, and the server is asked once. isExplained:
// the answer has her new list.
@(private = "file")
syncTestUnknownDevice :: proc(t: ^testing.T, isExplained: bool) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_device")
	defer syncTestDeinit(&test)
	bob := &test.bob
	desktop := dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)
	syncTestMessage(&test, "edited on the phone")
	syncTestMessage(&test, "deleted on the phone")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	before := test.server.newest
	syncTestExpectStored(t, bob, before, before, before)

	account, _ := cacheTestDirectPhone(&test, bobKnows = false)
	list := TestDeviceAccount_list(account, 1_500)
	syncTestMessage(&test, "written on the phone")
	syncTestEdit(&test, test.rows[0], 1, "the edit")
	// A delete takes the message's item away, whose number was the last one.
	last := syncTestDeleteByAlice(&test, test.rows[1])
	syncTestSignIn(&test, known = false)
	dmTestApplyKeys(bob, {desktop})
	clear(&dmTestFetches)
	syncTestRunAndTell(&test)
	syncTestExpectStored(t, bob, before, before)
	conversation := syncTestConversation(bob)
	if testing.expect_value(t, len(conversation.open), 3) {
		for open in conversation.open {
			testing.expect_value(t, open.wait, MessageSyncWait.Device)
			testing.expect(t, open.isHeld)
		}
	}
	testing.expect_value(t, syncTestFetchedAlice(), 1)
	// The same again, as it was made: it is on the list already.
	syncTestLive(&test, test.rows[2], {test.server.items[1].item.changeId, before})
	testing.expect_value(t, len(conversation.open), 3)
	counts := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.messages, 1)
	testing.expect_value(t, counts.hidden, 1)
	testing.expect_value(t, counts.edits, 0)
	asked := len(test.server.asked)

	if isExplained {
		syncTestTellAlices(&test, bob, list)
	} else {
		dmTestApplyKeys(bob, {desktop})
	}
	syncTestRunAndTell(&test)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, syncTestLastMark(test.server), last)
	testing.expect_value(t, len(conversation.open), 0)
	testing.expect_value(t, len(conversation.leftBehind), 0)
	testing.expect_value(t, len(test.server.asked), asked)
	counts = cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.messages, isExplained ? 2 : 1)
	testing.expect_value(t, counts.edits, isExplained ? 1 : 0)
	// Nobody of alice's account is known to have deleted it, or she is.
	testing.expect_value(t, counts.hidden, isExplained ? 0 : 1)
	testing.expect_value(t, counts.erased, isExplained ? 1 : 0)
}

@(test)
testMessageSyncWaitsForAnUnknownDevice :: proc(t: ^testing.T) {
	syncTestUnknownDevice(t, true)
}

@(test)
testMessageSyncIsDoneWithADeviceNobodyKnows :: proc(t: ^testing.T) {
	syncTestUnknownDevice(t, false)
}

// Another computer of bob's own, which the server cannot explain either.
@(test)
testMessageSyncIsDoneWithAnOwnDeviceNobodyKnows :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_own_device")
	defer syncTestDeinit(&test)
	bob := &test.bob
	last := syncTestMessage(&test, "by another computer of his", fromBob = true)
	lists := common.DeviceListNames{count = 1, names = {0 = {0 = 1}}}
	test.server.items[0].item.signer = common.makeMessageSigner({0 = 1}, lists)
	syncTestSignIn(&test)
	clear(&dmTestFetches)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, 0, 0)
	conversation := syncTestConversation(bob)
	if testing.expect_value(t, len(conversation.open), 1) {
		testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Device)
	}
	testing.expect(t, slice.contains(dmTestFetches[:], DM_E2EE_TEST_BOB))
	syncTestTellDevices(bob, bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, test.serverKey)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 0)
}

// bob is signed in for so long, in steps as long as the client counts.
@(private = "file")
syncTestStaySignedIn :: proc(test: ^SyncTest, seconds: i64) {
	for _ in 0 ..< seconds * 1000 / MESSAGE_SYNC_COUNT_GAP_MAX_MS {
		syncTestAdvance(test, MESSAGE_SYNC_COUNT_GAP_MAX_MS)
		State_messageSyncTick(&test.bob)
	}
	syncTestRun(&test.bob, test.server)
}

// Signatures that name device lists which are not here: they wait, for a day. When a list comes
// after that, what was left behind is read again, once.
@(test)
testMessageSyncComesBackForADeviceList :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_list")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "before")
	account, _ := cacheTestDirectPhone(&test)
	// Two computers that have published no keys yet.
	TestDeviceAccount_add(&account, 1_600)
	list := TestDeviceAccount_list(account, 1_600)
	TestDeviceAccount_add(&account, 1_700)
	newer := TestDeviceAccount_list(account, 1_700)
	syncTestTellAlices(&test, &test.alice, list)
	syncTestMessage(&test, "names another list")
	last := syncTestMessage(&test, "so does this")
	desktop := dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)
	syncTestSignIn(&test, known = false)
	dmTestApplyKeys(bob, {desktop})
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, 1, 1)
	conversation := syncTestConversation(bob)
	testing.expect_value(t, len(conversation.open), 2)
	testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Device)
	syncTestStaySignedIn(&test, 23 * 60 * 60)
	syncTestExpectStored(t, bob, 1, 1)
	syncTestStaySignedIn(&test, 3 * 60 * 60)
	syncTestExpectStored(t, bob, last, 1)
	testing.expect_value(t, conversation.leftBehind[0].count, 2)
	// Something else about her changes nothing.
	conversation.probeDueMS = max(i64)
	clear(&test.server.asked)
	dmTestApplyKeys(bob, {desktop})
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)

	// With a list her keys are asked for again, and nothing is read before they came. This one is
	// newer than what the messages name, so they are tried and stay behind.
	testApplyDeviceLists(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, newer)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 0)
	syncTestTellAlices(&test, bob, newer)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	syncTestExpectStored(t, bob, last, 1)
	syncTestTellAlices(&test, bob, newer)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)

	// The one they name, which is no news about her devices any more.
	syncTestTellAlices(&test, bob, list)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 2)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 3)
	testing.expect_value(t, len(conversation.leftBehind), 0)
}

// alice has another account key, and it takes bob longer than a day to accept it. Then what was
// left behind is read again, also his own message, whose signature covers her key.
@(test)
testMessageSyncComesBackOnceTheKeyIsAccepted :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_accepted")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "to her new key", fromBob = true)
	last := syncTestMessage(&test, "with her new key")
	before := dmTestState(test.serverKey, DM_E2EE_TEST_ALICE)
	defer State_deinit(&before)
	syncTestSignIn(&test, known = false)
	pins := &bob.e2ee[0].store.pins
	for &pin in pins {
		KeyPin_deinit(&pin)
	}
	clear(pins)
	dmTestApplyKeys(bob, {dmTestBundle(&before, DM_E2EE_TEST_ALICE)})
	dmTestApplyKeys(bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, 0, 0)
	conversation := syncTestConversation(bob)
	if testing.expect_value(t, len(conversation.open), 2) {
		testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Sender)
		testing.expect_value(t, conversation.open[1].wait, MessageSyncWait.Sender)
	}
	syncTestStaySignedIn(&test, 26 * 60 * 60)
	syncTestExpectStored(t, bob, last, 0)
	conversation.probeDueMS = max(i64)
	clear(&test.server.asked)

	testing.expect(t, State_e2eeTrustNewKey(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE))
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	syncTestExpectStored(t, bob, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 2)
}

// A message from before this computer was one of the account's devices has no wrap for it: nothing
// is waited for, and the server hears that this device is done.
@(test)
testMessageSyncPassesWhatIsForOtherDevices :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_wrap")
	defer syncTestDeinit(&test)
	bob := &test.bob
	row := cacheTestDirectSend(&test, "for the other computer")^
	core, _ := common.directMessageEvidence(row.sealed)
	row.sealed = core
	syncTestAddRow(&test, row)
	last := syncTestMessage(&test, "for this one")
	syncTestSignIn(&test)
	syncTestRunAndTell(&test)
	syncTestExpectStored(t, bob, last, last, last)
	testing.expect_value(t, syncTestLastMark(test.server), last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 1)

	// Its edit is for this computer too. The notice names a message that is not here, so the item
	// is asked for, which says whose edit it is.
	clear(&test.server.asked)
	edit := syncTestEdit(&test, row, 1, "for everyone")
	notice := ClientTransportRuntimeEvent {
		kind        = .MessageEdited,
		serverID    = DM_E2EE_TEST_SERVER,
		editKind    = .Direct,
		senderID    = DM_E2EE_TEST_ALICE,
		peerUserID  = DM_E2EE_TEST_BOB,
		messageID   = row.id,
		editCount   = 1,
		change      = {edit, last},
		messageEdit = common.MessageEdit_clone(
			test.server.items[len(test.server.items) - 1].item.edit,
		),
	}
	testServerHandsOut(bob, &notice)
	State_applyRuntimeEvent(bob, &notice)
	ClientTransportRuntimeEvent_deinit(&notice)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	syncTestExpectStored(t, bob, edit, edit)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).edits, 1)
}

// What the account key signed is from before alice locked it, unless it comes as it was made. The
// mark goes into the cache with the message, also when it waited for the list that says so, and
// such a delete erases nothing.
@(test)
testMessageSyncMarksWhatComesAfterTheLock :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_lock")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "before the lock")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)

	// The account key names the list with the phone, which bob does not have yet.
	account := testDeviceAccountOf(&test.alice, DM_E2EE_TEST_ALICE)
	TestDeviceAccount_add(&account, 1_500)
	with := TestDeviceAccount_list(account, 1_500)
	syncTestTellAlices(&test, &test.alice, with)
	LOCKED_AT :: 1_900_000_000 // After CACHE_TEST_TIME
	TestDeviceAccount_remove(&account, account.first, LOCKED_AT)
	locked := TestDeviceAccount_list(account, LOCKED_AT)

	live := syncTestMessage(&test, "live")
	syncTestLive(&test, test.rows[1], {live, first}, onlySync = true)
	cacheTestPump(bob)
	conversation := syncTestConversation(bob)
	if !testing.expect_value(t, len(conversation.open), 1) {
		return
	}
	testing.expect_value(t, conversation.open[0].wait, MessageSyncWait.Device)
	testApplyDeviceLists(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, with, locked)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, live, live)

	// The same in a page has the server's date.
	paged := syncTestMessage(&test, "in a page")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, paged, paged)
	cached := State_messageCacheConversation(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
	)
	isMarked :: proc(
		cached: ^MessageCacheConversation,
		ref: MessageCacheMessageRef,
		id: int,
		isEdit: bool,
	) -> bool {
		result, found := MessageCacheConversation_lookup(cached, ref, id, isEdit)
		defer MessageCacheFound_deinit(&found)
		assert(result == .Found, "expected it in the cache")
		return found.message.isMarked
	}
	for expected, index in ([]bool{false, true, false}) {
		row := test.rows[index]
		ref := MessageCacheMessageRef{row.senderID, row.clientMessageID}
		testing.expectf(
			t,
			isMarked(cached, ref, row.id, false) == expected,
			"message %d: expected the mark %v",
			row.id,
			expected,
		)
	}

	// An edit and a delete as they are made.
	edited := syncTestEdit(&test, test.rows[0], 1, "edited live")
	edit := test.server.items[len(test.server.items) - 1].item.edit
	event := ClientTransportRuntimeEvent {
		kind        = .MessageEdited,
		serverID    = DM_E2EE_TEST_SERVER,
		editKind    = .Direct,
		senderID    = DM_E2EE_TEST_ALICE,
		peerUserID  = DM_E2EE_TEST_BOB,
		messageID   = test.rows[0].id,
		change      = {edited, paged},
		messageEdit = common.MessageEdit_clone(edit),
	}
	syncTestApplyLive(bob, &event, onlySync = true)
	cacheTestPump(bob)
	syncTestExpectStored(t, bob, edited, edited)
	testing.expect(
		t,
		isMarked(cached, {DM_E2EE_TEST_ALICE, edit.clientMessageId}, edit.id, true),
		"expected the edit marked",
	)
	deleted := syncTestDeleteByAlice(&test, test.rows[2])
	deletion := test.server.items[len(test.server.items) - 1].item.deletion
	event = {
		kind = .MessageDeleted,
		serverID = DM_E2EE_TEST_SERVER,
		editKind = .Direct,
		senderID = DM_E2EE_TEST_ALICE,
		peerUserID = DM_E2EE_TEST_BOB,
		messageID = test.rows[2].id,
		change = {deleted, edited},
		messageDeletion = {strings.clone(CACHE_TEST_TIME), deletion.signature, deletion.signer},
	}
	syncTestApplyLive(bob, &event, onlySync = true)
	cacheTestPump(bob)
	syncTestExpectStored(t, bob, deleted, deleted)
	counts := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.hidden, 1)
	testing.expect_value(t, counts.erased, 0)
}

// The same in a room, where alice then writes on a phone.
@(test)
testMessageSyncRoomMarksWhatComesAfterTheLock :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_lock")
	defer syncTestRoomDeinit(&test)
	alice, bob := &test.pair.alice, &test.pair.bob
	account := testDeviceAccountOf(alice, ROOM_CHAIN_TEST_ALICE)
	phone := TestDeviceAccount_add(&account, 1_500)
	LOCKED_AT :: 1_900_000_000 // After CACHE_TEST_TIME
	TestDeviceAccount_remove(&account, account.first, LOCKED_AT)
	list := TestDeviceAccount_list(account, LOCKED_AT)
	last := syncTestRoomMessage(&test, "in a page")
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	testApplyDeviceLists(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ALICE, list)
	syncTestTellDevices(
		bob,
		alice,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ALICE,
		test.pair.serverKey,
		list,
	)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)

	live :: proc(test: ^SyncTestRoom, text: string, previous: int) -> int {
		change := syncTestRoomMessage(test, text)
		item := test.server.items[len(test.server.items) - 1].item
		event := ClientTransportRuntimeEvent {
			kind            = .RoomChatReceived,
			serverID        = ROOM_CHAIN_TEST_SERVER,
			roomID          = ROOM_CHAIN_TEST_ROOM,
			messageID       = item.messageId,
			senderID        = item.senderId,
			clientMessageID = item.clientMessageId,
			timestamp       = strings.clone(item.timestamp),
			sealed          = slice.clone(item.sealed),
			change          = {change, previous},
		}
		syncTestApplyLive(&test.pair.bob, &event, onlySync = true)
		cacheTestPump(&test.pair.bob)
		return change
	}
	last = live(&test, "live", last)
	entry := syncTestRoomPhone(&test, account, phone, list)
	roomChainTestAppend(entry, list, bob)
	last = live(&test, "on the phone", last)
	// Its key comes later than the message.
	syncTestExpectStored(t, bob, last - 1, last - 1, key = SYNC_TEST_ROOM)
	roomChainTestDeliverEnvelope(bob, test.distribution, 2)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	testing.expect_value(t, syncTestRoomCounts(bob).messages, 3)
	cached := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	for expected, index in ([]bool{false, true, false}) {
		item := test.server.items[index].item
		result, found := MessageCacheConversation_lookup(
			cached,
			{item.senderId, item.clientMessageId},
			item.messageId,
			false,
		)
		defer MessageCacheFound_deinit(&found)
		testing.expect_value(t, result, MessageCacheLookup.Found)
		testing.expectf(
			t,
			found.message.isMarked == expected,
			"message %d: expected the mark %v",
			index,
			expected,
		)
	}
}

// A member of whom there is no pin: the room's member log names the key that signs.
@(test)
testMessageSyncRoomGoesByTheLog :: proc(t: ^testing.T) {
	test: SyncTestRoom
	syncTestRoomInit(t, &test, "hc85_sync_room_no_pin")
	defer syncTestRoomDeinit(&test)
	bob := &test.pair.bob
	syncTestRoomMessage(&test, "one")
	last := syncTestRoomEdit(&test, 0, 1, "one, edited")
	syncTestRoomSignIn(&test)
	roomChainTestDeliverEnvelope(bob, test.distribution, 1)
	pins := &bob.e2ee[0].store.pins
	for &pin in pins {
		KeyPin_deinit(&pin)
	}
	clear(pins)
	syncTestRun(bob, test.server)
	syncTestExpectStored(t, bob, last, last, key = SYNC_TEST_ROOM)
	counts := syncTestRoomCounts(bob)
	testing.expect_value(t, counts.messages, 1)
	testing.expect_value(t, counts.edits, 1)
}
