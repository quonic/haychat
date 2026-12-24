package client

import "../common"
import "core:sync"
import "core:testing"

// The message sync when something comes between a question and its answer, or between two sessions
// of a client that keeps running (message_sync_state.odin). The server and the direct conversation
// are message_sync_state_test.odin's.

// Ends bob's session and starts the next one without starting his client again.
@(private = "file")
syncTestReconnect :: proc(test: ^SyncTest) {
	bob := &test.bob
	State_messageSyncSessionEnded(bob, DM_E2EE_TEST_SERVER)
	clear(&test.server.questions)
	clear(&test.server.asked)
	clear(&test.server.marks)
	State_messageSyncConnected(bob, DM_E2EE_TEST_SERVER, test.server.historyID)
	testApplyNamedRooms(bob, DM_E2EE_TEST_SERVER)
	dmTestApplyKeys(bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
}

// The next session goes on from where the last one was. It tells every mark again, since the server
// may not have taken them, and asks for pages without the sealed bytes again. A page that waited
// for its file is dropped with the session that asked for it.
@(test)
testMessageSyncGoesOnInTheNextSession :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_session")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "one")
	last := syncTestMessage(&test, "two")
	syncTestSignIn(&test)
	syncTestRunAndTell(&test)
	serverSync := State_messageSync(bob, DM_E2EE_TEST_SERVER)
	conversation := syncTestConversation(bob)
	conversation.asksInFull = true
	append(
		&serverSync.heldPages,
		MessageSyncHeldPage {
			key = conversation.key,
			event = {
				kind = .DirectHistoryReceived,
				serverID = DM_E2EE_TEST_SERVER,
				peerUserID = DM_E2EE_TEST_ALICE,
			},
		},
	)
	serverSync.saveDue = true

	syncTestReconnect(&test)
	testing.expect_value(t, len(serverSync.heldPages), 0)
	testing.expect(t, !serverSync.saveDue, "expected the key store saved with the session's end")
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	testing.expect_value(t, syncTestLastMark(test.server), last)
	testing.expect(
		t,
		State_messageSyncOmits(bob, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_ALICE),
	)

	// What the user deleted from this computer comes again, also without a new start.
	State_messageCacheDeleteServer(bob, bob.config.servers[0].pinned_server_fingerprint)
	cacheTestPump(bob)
	syncTestReconnect(&test)
	syncTestRunAndTell(&test)
	syncTestExpectStored(t, bob, last, last, last)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 2)
	testing.expect_value(t, syncTestLastMark(test.server), last)
}

// An answer that was on its way when the user deleted the messages brings none of them back.
@(test)
testMessageSyncDropsAnAnswerAfterTheMessagesWereDeleted :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_deleted_meanwhile")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	State_messageSyncTick(bob)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	for len(test.server.questions) == 0 {
		State_messageSyncTick(bob)
		cacheTestPump(bob)
	}
	testing.expect_value(t, test.server.questions[0].messages.peerUserId, DM_E2EE_TEST_ALICE)
	State_messageCacheDeleteServer(bob, bob.config.servers[0].pinned_server_fingerprint)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	syncTestRun(bob, test.server)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 0)
	syncTestExpectStored(t, bob, 0, 0, 0)
}

// The client asked for what comes after two messages, and then the second one turned out not to be
// on the disk: the answer says nothing of the second, so it must not move the cursor over it.
@(test)
testMessageSyncDropsAnAnswerFromAboveItsCursor :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_above")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	second := syncTestMessage(&test, "two")
	syncTestLive(&test, test.rows[1], {second, first})
	last := syncTestMessage(&test, "three")
	conversation := syncTestConversation(bob)
	conversation.latest = last
	State_messageSyncTick(bob)
	testing.expect_value(t, len(test.server.questions), 1)
	testing.expect_value(t, test.server.questions[0].messages.afterChangeId, second)
	cached := State_messageCacheConversation(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
	)
	MessageCacheConversation_noteLoss(cached)
	cacheTestPump(bob)
	testing.expect_value(t, conversation.phase, MessageSyncPhase.Closed)
	// The file is read again while the server is still at it.
	conversation.pause = {}
	conversation.mustLoad = true
	question := State_messageSync(bob, DM_E2EE_TEST_SERVER).question
	State_messageSync(bob, DM_E2EE_TEST_SERVER).question = {}
	State_messageSyncTick(bob)
	cacheTestPump(bob)
	State_messageSync(bob, DM_E2EE_TEST_SERVER).question = question
	State_messageSyncTick(bob)
	testing.expect_value(t, conversation.phase, MessageSyncPhase.Ready)
	testing.expect_value(t, conversation.readTo, first)

	resize(&test.server.questions, 1)
	testing.expect(t, syncTestAnswerOne(bob, test.server))
	testing.expect_value(t, conversation.readTo, first)
	clear(&test.server.asked)
	syncTestRun(bob, test.server)
	testing.expect_value(t, test.server.asked[0].messages.afterChangeId, first)
	syncTestExpectStored(t, bob, last, last)
}

// The time a message waits is counted while the client is signed in and could keep what comes: not
// while the computer sleeps, and not while the disk takes nothing.
@(test)
testMessageSyncCountsTheTimeItCouldUse :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_time")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	counted := &bob.e2ee[0].store.sync.signedInSeconds
	pass :: proc(test: ^SyncTest, passedMS: i64) -> i64 {
		seconds := test.bob.e2ee[0].store.sync.signedInSeconds
		syncTestAdvance(test, passedMS)
		State_messageSyncTick(&test.bob)
		return test.bob.e2ee[0].store.sync.signedInSeconds - seconds
	}
	before := counted^
	for _ in 0 ..< 10 {
		pass(&test, 1500)
	}
	testing.expect_value(t, counted^ - before, 15)
	testing.expect_value(t, pass(&test, 10 * 60 * 60 * 1000), MESSAGE_SYNC_COUNT_GAP_MAX_MS / 1000)
	worker := bob.messageCache.worker
	sync.atomic_store(&worker.writeFailed, true)
	testing.expect_value(t, pass(&test, 20_000), 0)
	sync.atomic_store(&worker.writeFailed, false)
	testing.expect_value(t, pass(&test, 20_000), 20)
}

// A file that could only be read in part takes nothing new, so its conversation is left alone.
@(test)
testMessageSyncLeavesAFileThatDidNotRead :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_read_only")
	defer syncTestDeinit(&test)
	bob := &test.bob
	first := syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	syncTestMessage(&test, "two")
	syncTestSignIn(&test)
	cached := State_messageCacheConversation(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
	)
	cacheTestPump(bob)
	cached.readOnly = true
	clear(&test.server.asked)
	syncTestRun(bob, test.server)
	testing.expect_value(t, len(test.server.asked), 1)
	testing.expect_value(t, test.server.asked[0].directs.afterChangeId, first)
	testing.expect_value(t, syncTestConversation(bob).phase, MessageSyncPhase.Stopped)
	syncTestExpectStored(t, bob, first, first, first)
}

// The file of a conversation whose history page is on its way stays open.
@(test)
testMessageSyncKeepsAFileThatAPageIsFor :: proc(t: ^testing.T) {
	test: SyncTest
	syncTestInit(t, &test, "hc85_sync_close")
	defer syncTestDeinit(&test)
	bob := &test.bob
	syncTestMessage(&test, "one")
	syncTestSignIn(&test)
	syncTestRun(bob, test.server)
	close :: proc(state: ^State) -> bool {
		return State_messageCacheClose(state, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_ALICE)
	}
	State_messageCacheHistoryRequested(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
		0,
	)
	testing.expect(t, !close(bob))
	_, wasAsked := State_messageCacheTakeRequest(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
	)
	testing.expect(t, wasAsked)
	testing.expect(t, close(bob))
}
