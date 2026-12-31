package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// #445: "the server is not providing the key" is said only when the server answered about the
// person in this session. The user list, which comes first after a sign-in, is no such answer.

// What the server answers to the digests or the fetch that followed the list.
@(private = "file")
KeyAnswer :: enum u8 {
	Digest, // The key that is pinned
	Bundle,
	RemovedDevice, // None, and the list that says why: a removal
	None,
	NoneAsDigest,
	Outdated,
}

@(private = "file")
keyAnswersList :: proc(state, bob: ^State, status := common.EncryptionKeyStatus.None) {
	bobKey, _ := common.identityPublicKeyFromHex(bob.config.public_key)
	testApplyUserList(
		state,
		DM_E2EE_TEST_SERVER,
		{id = DM_E2EE_TEST_ALICE, nickname = "alice"},
		{
			id = DM_E2EE_TEST_BOB,
			nickname = "bob",
			identityPublicKey = bobKey,
			encryptionKey = status,
		},
	)
}

@(private = "file")
keyAnswersDigests :: proc(state: ^State, digests: []common.UserKeyDigest, missing: ..int) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(&event.userKeyDigests, ..digests)
	append(&event.missingUserIDs, ..missing)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
keyAnswersReason :: proc(state: ^State) -> E2EEBlockReason {
	return State_e2eePeerKeyInfo(state, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).blockReason
}

// Alice has bob's key from an earlier session and signs in. The list says that the server has no
// key of his, or an old one, before it answered about him.
@(test)
testAMessageRightAfterTheSignInWaitsForTheAnswer :: proc(t: ^testing.T) {
	dmTestBegin(t)
	for status in ([]common.EncryptionKeyStatus{.None, .Outdated}) {
		for answer in KeyAnswer {
			defer directMessageSendBridgeTestReset()
			defer free_all(context.temp_allocator)
			where_ := fmt.tprintf("%v, then %v", status, answer)
			alice, bob, serverKey := dmTestPair()
			defer State_deinit(&alice)
			defer State_deinit(&bob)
			alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
			keys := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
			dmTestApplyKeys(&alice, {keys})
			account := testDeviceAccountOf(&bob, DM_E2EE_TEST_BOB)
			laptop := TestDeviceAccount_add(&account, 2_000)
			TestDeviceAccount_remove(&account, laptop, 3_000)
			removal := TestDeviceAccount_list(account, 3_000)
			State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
			testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)

			keyAnswersList(&alice, &bob, status)
			assert(keyAnswersReason(&alice) == .Pending, fmt.tprintf("%s: not Pending", where_))
			dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello")
			conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
			assert(
				len(conversation.queued) == 1 &&
				len(conversation.draft) == 0 &&
				alice.chat_status_message == "",
				fmt.tprintf("%s: expected it to wait: %q", where_, alice.chat_status_message),
			)
			// The same for a file, which goes up sealed, and the list may come again.
			assert(
				State_attachmentShouldEncrypt(
					&alice,
					DM_E2EE_TEST_SERVER,
					0,
					DM_E2EE_TEST_BOB,
				),
				fmt.tprintf("%s: expected a file sealed", where_),
			)
			keyAnswersList(&alice, &bob, status)
			assert(keyAnswersReason(&alice) == .Pending, fmt.tprintf("%s: not Pending", where_))

			sent := 0
			switch answer {
			case .Digest:
				keyAnswersDigests(&alice, {common.UserKeyBundle_digest(keys)})
				sent = 1
			case .Bundle:
				dmTestApplyKeys(&alice, {keys})
				sent = 1
			case .RemovedDevice:
				event := ClientTransportRuntimeEvent {
					kind     = .UserKeysReceived,
					serverID = DM_E2EE_TEST_SERVER,
				}
				append(&event.missingUserIDs, DM_E2EE_TEST_BOB)
				append(
					&event.userDeviceLists,
					common.UserDeviceList{DM_E2EE_TEST_BOB, removal},
				)
				State_applyRuntimeEvent(&alice, &event)
				delete(event.missingUserIDs)
				delete(event.userDeviceLists)
			case .None:
				dmTestApplyKeys(&alice, nil, {DM_E2EE_TEST_BOB})
			case .NoneAsDigest:
				keyAnswersDigests(&alice, nil, DM_E2EE_TEST_BOB)
			case .Outdated:
				State_e2eeReceiveUserKeys(
					&alice,
					DM_E2EE_TEST_SERVER,
					nil,
					nil,
					{DM_E2EE_TEST_BOB},
				)
				State_directKeysChanged(&alice, DM_E2EE_TEST_SERVER)
			}
			if answer == .RemovedDevice {
				assert(
					keyAnswersReason(&alice) == .AwaitingNewKey &&
					len(conversation.queued) == 1 &&
					directMessageSendBridgeTestCount == 0,
					fmt.tprintf("%s: expected it to wait for a new key", where_),
				)
				continue
			}
			assert(
				len(conversation.queued) == 0 && directMessageSendBridgeTestCount == sent,
				fmt.tprintf("%s: %d sent", where_, directMessageSendBridgeTestCount),
			)
			if sent == 1 {
				assert(
					len(directMessageSendBridgeTestEnvelope) > 0,
					fmt.tprintf("%s: expected it sealed", where_),
				)
				continue
			}
			// Now the server has answered: the text comes back with the reason, and the next one
			// is refused at once, also after another list.
			assert(
				string(conversation.draft[:]) == "hello" &&
				alice.chat_status_message == "The server is not providing bob's key",
				fmt.tprintf("%s: %q", where_, alice.chat_status_message),
			)
			clear(&dmTestFetches)
			keyAnswersList(&alice, &bob, status)
			dmTestSend(&alice, DM_E2EE_TEST_BOB, "again")
			assert(
				len(conversation.queued) == 0 &&
				len(dmTestFetches) == 0 &&
				keyAnswersReason(&alice) == .NotProvided,
				fmt.tprintf("%s: expected the answer to count", where_),
			)
		}
	}
}

// What the server answered in an earlier session is no answer in this one.
@(test)
testNoKeyInTheSessionBeforeIsAskedForAgain :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	keys := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyKeys(&alice, {keys})
	dmTestApplyKeys(&alice, nil, {DM_E2EE_TEST_BOB})
	assert(keyAnswersReason(&alice) == .NotProvided, "expected the answer to count")
	testApplyDisconnected(&alice, DM_E2EE_TEST_SERVER)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello")
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(conversation.queued) == 1 && keyAnswersReason(&alice) == .Pending,
		fmt.tprintf("expected the message to wait, got %q", alice.chat_status_message),
	)
	keyAnswersDigests(&alice, {common.UserKeyBundle_digest(keys)})
	assert(
		len(conversation.queued) == 0 && directMessageSendBridgeTestCount == 1,
		"expected the message sent",
	)

	// A warning stays, whatever the session: only a bundle that verifies ends it.
	mallory := dmTestState(alice.e2ee[0].store.serverPublicKey, DM_E2EE_TEST_BOB)
	defer State_deinit(&mallory)
	dmTestApplyKeys(&alice, {dmTestBundle(&mallory, DM_E2EE_TEST_BOB)})
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	keyAnswersList(&alice, &bob)
	assert(keyAnswersReason(&alice) == .KeyChanged, "expected the key change to stay")
}

// A list that takes back what the server answered in this session makes the client ask, once.
@(test)
testAListWithoutTheKnownKeyIsAskedAbout :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	dmTestApplyKeys(&alice, {dmTestBundle(&bob, DM_E2EE_TEST_BOB)})
	clear(&dmTestFetches)
	keyAnswersList(&alice, &bob)
	keyAnswersList(&alice, &bob)
	assert(
		len(dmTestFetches) == 1 && keyAnswersReason(&alice) == .Pending,
		fmt.tprintf("expected one fetch, got %v", dmTestFetches),
	)
	dmTestApplyKeys(&alice, nil, {DM_E2EE_TEST_BOB})
	assert(keyAnswersReason(&alice) == .NotProvided, "expected the answer to count")
}

// A server that never answers: the request goes out again after its pauses, the composer says that
// it takes longer, and the message goes out with the answer that comes after all.
@(test)
testAMessageAfterTheSignInOutlivesAServerThatDoesNotAnswer :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	keys := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyKeys(&alice, {keys})
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	keyAnswersList(&alice, &bob)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello")
	for failure in 1 ..= E2EE_RETRY_NOTE_AFTER {
		e2eeRetryTestAdvance(&alice, E2EE_KEY_ANSWER_TIMEOUT_MS)
		note := buildDirectConversationView(&alice).composer.note
		assert(
			strings.contains(note, "goes out by itself") == (failure >= E2EE_RETRY_NOTE_AFTER),
			fmt.tprintf("unexpected note after %d failures: %q", failure, note),
		)
		clear(&dmTestFetches)
		e2eeRetryTestAdvance(&alice, e2eeRetryTestPauseMS(failure))
		assert(
			len(dmTestFetches) == 1,
			fmt.tprintf("expected fetch %d, got %v", failure, dmTestFetches),
		)
	}
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(len(conversation.queued) == 1, "expected the message still waiting")
	dmTestApplyKeys(&alice, {keys})
	assert(
		len(conversation.queued) == 0 && directMessageSendBridgeTestCount == 1,
		"expected the message sent",
	)
}

// An edit is never queued: it says that encryption is being set up, and not that the server
// withholds the key. The harness's dm waits like the composer's message.
@(test)
testAnEditAndTheHarnessRightAfterTheSignIn :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&bob)
	dmTestApplyKeys(&alice, {dmTestBundle(&bob, DM_E2EE_TEST_BOB)})
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello")
	dmTestApplyMessage(
		&alice,
		10,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	keyAnswersList(&alice, &bob)
	failure := State_editDirectMessage(
		&alice,
		DM_E2EE_TEST_SERVER,
		DM_E2EE_TEST_BOB,
		10,
		"hello again",
	)
	assert(failure == DIRECT_SETTING_UP_TEXT, fmt.tprintf("unexpected reason %q", failure))

	builder := strings.builder_make()
	harness := testHeadlessHarness(&builder, DM_E2EE_TEST_SERVER)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	State_deinit(&harness.state)
	harness.state = alice // which the harness closes
	for command in ([]string{"dm", "dm-plain"}) {
		testHeadlessTakeOutput(&builder)
		headlessHandleLine(&harness, fmt.tprintf("%s %d hi", command, DM_E2EE_TEST_BOB))
		output := testHeadlessTakeOutput(&builder)
		expected := command == "dm" ? `"queued":true` : "still being checked; try again"
		assert(
			strings.contains(output, expected),
			fmt.tprintf("expected %s to wait, got %s", command, output),
		)
	}
	dmTestApplyKeys(&harness.state, nil, {DM_E2EE_TEST_BOB})
	testHeadlessTakeOutput(&builder)
	headlessHandleLine(&harness, fmt.tprintf("dm %d hi", DM_E2EE_TEST_BOB))
	output := testHeadlessTakeOutput(&builder)
	assert(
		strings.contains(output, "The server is not providing bob's key"),
		fmt.tprintf("expected the reason once it is known, got %s", output),
	)
}
