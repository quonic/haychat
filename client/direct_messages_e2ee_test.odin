package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Client tests for encrypted direct messages (protocol 17, e2ee-design.md 4.5, 4.6, 7.2, 12.3):
// two States (alice and bob) on one server exchange envelopes through the stubbed send bridge,
// with sends queued until a key arrives, no downgrade, the plaintext fallback switch and its
// badges, failures that are final, replays, previews, and the view models.

DM_E2EE_TEST_SERVER :: 973
DM_E2EE_TEST_ALICE :: 21
DM_E2EE_TEST_BOB :: 22
DM_E2EE_TEST_CAROL :: 23

// Fetches the stubbed bridge saw for DM_E2EE_TEST_SERVER. Guarded by e2eeSendBridgeTestMutex.
dmTestFetches: [dynamic]int

@(private = "file")
dmTestFetchBridge :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	// Other tests run in parallel; only this file's server is answered, like E1's tests do.
	if transport.serverID != DM_E2EE_TEST_SERVER {
		return false
	}
	append(&dmTestFetches, ..userIDs)
	return true
}

// Bundles published on DM_E2EE_TEST_SERVER. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
dmTestPublishes: int

@(private = "file")
dmTestPublishBridge :: proc(
	transport: ^ClientServerTransport,
	bundle: common.DeviceKeyBundle,
) -> bool {
	if transport.serverID != DM_E2EE_TEST_SERVER {
		return false
	}
	dmTestPublishes += 1
	return true
}

dmTestBegin :: proc(t: ^testing.T) {
	testHoldLock(t, &directMessageSendBridgeTestMutex)
	testHoldLock(t, &e2eeSendBridgeTestMutex, dmTestEnd)
	directMessageSendBridge = directMessageSendBridgeTestStub
	directMessageSendBridgeTestReturnValue = true
	e2eeFetchBridge = dmTestFetchBridge
	e2eeFetchDigestsBridge = testDigestsBridgeTakesAll
	e2eeFetchListsBridge = testListsBridgeTakesAll
	e2eePublishBridge = dmTestPublishBridge
}

dmTestEnd :: proc() {
	directMessageSendBridgeTestReset()
	directMessageSendBridge = ClientServerTransport_sendDirectMessage
	delete(dmTestFetches)
	dmTestFetches = nil
	dmTestPublishes = 0
	e2eeFetchBridge = ClientServerTransport_fetchUserKeys
	e2eeFetchDigestsBridge = ClientServerTransport_fetchUserKeyDigests
	e2eeFetchListsBridge = ClientServerTransport_fetchDeviceLists
	e2eePublishBridge = ClientServerTransport_publishEncryptionKey
}

// A connected state for selfUserID on DM_E2EE_TEST_SERVER, with serverKey pinned and fresh
// identity and encryption keys. The key store lives in memory.
dmTestState :: proc(serverKey: common.IdentityPublicKeyBytes, selfUserID: int) -> State {
	server := testDirectServer(DM_E2EE_TEST_SERVER)
	serverHex := common.identityPublicKeyToHex(serverKey)
	defer delete(serverHex)
	fingerprintHex := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverKey))
	defer delete(fingerprintHex)
	server.pinned_server_public_key = serverHex
	server.pinned_server_fingerprint = fingerprintHex
	state := testUpdateStateForServer(server)
	delete(state.config.private_key)
	delete(state.config.public_key)
	state.config.private_key = ""
	state.config.public_key = ""
	ensureIdentityKeys(&state.config)
	ensureEncryptionKey(&state.config)
	testApplyConnectedAs(&state, DM_E2EE_TEST_SERVER, selfUserID, false)
	clear(&dmTestFetches)
	return state
}

// The bundle state's profile publishes, as the server would hand it out for userID.
dmTestBundle :: proc(state: ^State, userID: int) -> common.UserKeyBundle {
	keyPair, bundle, ok := Config_encryptionKey(state.config)
	common.EncryptionKeyPair_wipe(&keyPair)
	assert(ok, "expected the test profile to have an encryption key")
	return common.UserKeyBundle_fromEncryptionKeyBundle(bundle, userID)
}

dmTestApplyKeys :: proc(
	state: ^State,
	bundles: []common.UserKeyBundle,
	missing: []int = nil,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(&event.userKeys, ..bundles)
	append(&event.missingUserIDs, ..missing)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Applies a message as the server echoes it: sealed when envelope is set, plaintext otherwise.
dmTestApplyMessage :: proc(
	state: ^State,
	id, senderID, recipientID: int,
	clientMessageID: common.ClientMessageID,
	envelope: []u8 = nil,
	content := "",
	signature := common.SignatureBytes{},
	attachments: []common.AttachmentRef = nil,
) {
	event := ClientTransportRuntimeEvent {
		kind = .DirectMessageReceived,
		serverID = DM_E2EE_TEST_SERVER,
		directMessage = {
			id = id,
			senderId = senderID,
			senderNickname = strings.clone("sender"),
			recipientId = recipientID,
			recipientNickname = strings.clone("recipient"),
			timestamp = strings.clone("t"),
			content = strings.clone(content),
			clientMessageId = clientMessageID,
			signature = signature,
		},
	}
	if len(envelope) > 0 {
		event.directMessage.envelope = make([]u8, len(envelope))
		copy(event.directMessage.envelope, envelope)
	}
	event.directMessage.attachments = common.AttachmentRefs_clone(attachments)
	testServerHandsOut(state, &event)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Sends draft from state to peerUserID and returns what went out (envelope copied).
dmTestSend :: proc(
	state: ^State,
	peerUserID: int,
	text: string,
	files: ..common.AttachmentBlobID,
) -> (
	send: DirectMessageSend,
	envelope: []u8,
	content: string,
) {
	before := directMessageSendBridgeTestCount
	testSetDraft(&testDirectCache(state, DM_E2EE_TEST_SERVER, peerUserID).draft, text)
	State_sendDirectMessageTo(state, DM_E2EE_TEST_SERVER, peerUserID, files)
	if directMessageSendBridgeTestCount == before {
		return {}, nil, ""
	}
	send = directMessageSendBridgeTestSend
	envelope = make([]u8, len(directMessageSendBridgeTestEnvelope), context.temp_allocator)
	copy(envelope, directMessageSendBridgeTestEnvelope[:])
	content = strings.clone(directMessageSendBridgeTestContent, context.temp_allocator)
	return
}

dmTestEntry :: proc(state: ^State, peerUserID, messageID: int) -> ^DirectMessageEntry {
	return DirectConversationCache_entry(
		testDirectCache(state, DM_E2EE_TEST_SERVER, peerUserID),
		messageID,
	)
}

dmTestPair :: proc() -> (alice, bob: State, serverKey: common.IdentityPublicKeyBytes) {
	_, serverKey, _ = common.generateIdentityKeyPair()
	alice = dmTestState(serverKey, DM_E2EE_TEST_ALICE)
	bob = dmTestState(serverKey, DM_E2EE_TEST_BOB)
	return
}

@(test)
testDirectMessagesAreEncryptedBothWaysWithThePinnedKeys :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	dmTestApplyKeys(&bob, aliceBundle[:])

	// A send the transport refuses keeps the draft and says why.
	directMessageSendBridgeTestReturnValue = false
	refused, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "secret\tplan")
	assert(
		refused.recipientUserID == 0 &&
		string(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).draft[:]) ==
			"secret\tplan" &&
		len(alice.chat_status_message) > 0,
		"expected a refused send to keep the draft",
	)
	directMessageSendBridgeTestReturnValue = true
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "secret\tplan")
	assert(len(envelope) > 0, "expected alice's message to go out as an envelope")
	assert(
		send.recipientUserID == DM_E2EE_TEST_BOB &&
		common.clientMessageIDIsSet(send.clientMessageID),
		fmt.tprintf("expected a client message ID for bob, got %v", send),
	)
	assert(
		!strings.contains(string(envelope), "secret"),
		"expected no plaintext in the envelope",
	)
	assert(
		len(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).draft) == 0 &&
		len(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).messages) == 0,
		"expected the draft cleared and nothing appended before the echo",
	)
	// The echo reaches both; each opens it with its own key (alice through her own wrap).
	for state, index in ([]^State{&alice, &bob}) {
		dmTestApplyMessage(
			state,
			100,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			send.clientMessageID,
			envelope,
		)
		peer := index == 0 ? DM_E2EE_TEST_BOB : DM_E2EE_TEST_ALICE
		entry := dmTestEntry(state, peer, 100)
		assert(
			entry != nil &&
			entry.security.protection == .Encrypted &&
			entry.content == "secret    plan",
			fmt.tprintf("expected the message opened on side %d, got %v", index, entry),
		)
		assert(
			State_directConversationEncrypted(state, DM_E2EE_TEST_SERVER, peer),
			"expected the conversation marked encrypted",
		)
		badge, tone := directMessageBadge(entry.security, true)
		assert(badge == DIRECT_BADGE_ENCRYPTED && tone == .Good, "expected the lock badge")
	}
	// The preview of the conversation list is the opened text.
	aliceList := State_serverDirectCache(&alice, DM_E2EE_TEST_SERVER)
	assert(
		len(aliceList.conversations) == 1 &&
		aliceList.conversations[0].lastContent == "secret    plan" &&
		aliceList.conversations[0].security.protection == .Encrypted,
		"expected the opened preview",
	)

	// bob answers; alice opens it against her pin for bob.
	reply, replyEnvelope, _ := dmTestSend(&bob, DM_E2EE_TEST_ALICE, "ack")
	assert(len(replyEnvelope) > 0, "expected bob's reply encrypted")
	dmTestApplyMessage(
		&alice,
		101,
		DM_E2EE_TEST_BOB,
		DM_E2EE_TEST_ALICE,
		reply.clientMessageID,
		replyEnvelope,
	)
	opened := dmTestEntry(&alice, DM_E2EE_TEST_BOB, 101)
	assert(
		opened != nil && opened.security.protection == .Encrypted && opened.content == "ack",
		fmt.tprintf("expected alice to open bob's reply, got %v", opened),
	)

	// The pane shows locks and an encrypted header.
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	view := buildDirectConversationView(&alice)
	assert(
		view.composer.mode == .Encrypted &&
		view.composer.encrypted &&
		strings.contains(view.subtitle, "End-to-end encrypted") &&
		len(view.lines) == 2 &&
		view.lines[0].badge == DIRECT_BADGE_ENCRYPTED &&
		view.lines[1].content == "ack",
		fmt.tprintf("expected the encrypted pane, got %v", view),
	)
}

@(test)
testDirectMessageWaitsForTheSendersKeyThenOpens :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	bob.recordDirectNotes = true
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "first contact")

	// bob never pinned alice: the envelope waits and her key is fetched.
	dmTestApplyMessage(
		&bob,
		200,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	entry := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 200)
	assert(
		entry != nil && entry.security.protection == .Pending && entry.content == "",
		fmt.tprintf("expected the message to wait for alice's key, got %v", entry),
	)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_ALICE,
		fmt.tprintf("expected a fetch of alice's key, got %v", dmTestFetches),
	)
	text, placeholder := directMessageText(entry^)
	assert(text == DIRECT_OPENING_TEXT && placeholder, "expected the opening placeholder")

	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	dmTestApplyKeys(&bob, aliceBundle[:])
	entry = dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 200)
	assert(
		entry.security.protection == .Encrypted && entry.content == "first contact",
		fmt.tprintf("expected the message opened once the key arrived, got %v", entry),
	)
	assert(
		len(bob.directNotes) == 1 &&
		bob.directNotes[0].kind == .Opened &&
		bob.directNotes[0].messageID == 200,
		fmt.tprintf("expected an Opened note for the harness, got %v", bob.directNotes),
	)

	// A message from someone the server has no key for, and never had, is settled: nobody can
	// check who sent it, so it is not shown (#82), and nothing is retried.
	carolEnvelope := envelope
	dmTestApplyMessage(&bob, 201, DM_E2EE_TEST_CAROL, DM_E2EE_TEST_BOB, {9 = 9}, carolEnvelope)
	missing := [1]int{DM_E2EE_TEST_CAROL}
	dmTestApplyKeys(&bob, nil, missing[:])
	settled := dmTestEntry(&bob, DM_E2EE_TEST_CAROL, 201)
	assert(
		settled.security.protection == .Hidden && settled.security.failure == .NoKey,
		fmt.tprintf("expected a message without a key settled as hidden, got %v", settled),
	)
}

@(test)
testDirectMessageFailuresAreFinalAndReplaysAreCaught :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	dmTestApplyKeys(&alice, bobBundle[:])
	dmTestApplyKeys(&bob, aliceBundle[:])
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "once")

	// A flipped bit and another client message ID fail the signature: nobody is known to have
	// sent them, so they are not shown (#82).
	flipped := make([]u8, len(envelope), context.temp_allocator)
	copy(flipped, envelope)
	// A signature byte: the wraps come after the signed core.
	decoded, _ := common.checkEnvelopeV3Structure(envelope)
	flipped[len(decoded.core) - 10] ~= 0x01
	dmTestApplyMessage(
		&bob,
		300,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		flipped,
	)
	otherID := send.clientMessageID
	otherID[0] ~= 0xFF
	dmTestApplyMessage(&bob, 301, DM_E2EE_TEST_ALICE, DM_E2EE_TEST_BOB, otherID, envelope)
	for id in ([]int{300, 301}) {
		entry := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, id)
		assert(
			entry.security.protection == .Hidden &&
			entry.security.failure == .Envelope &&
			entry.security.envelopeError == .BadSignature &&
			entry.content == "" &&
			!directMessageShown(entry.security),
			fmt.tprintf("expected message %d hidden for its signature, got %v", id, entry),
		)
	}
	assert(
		!State_directConversationEncrypted(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE),
		"expected failed messages not to mark the conversation encrypted",
	)

	// The original opens; the same envelope again under a later ID is a replay.
	dmTestApplyMessage(
		&bob,
		302,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	dmTestApplyMessage(
		&bob,
		310,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	original := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 302)
	replay := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 310)
	assert(
		original.security.protection == .Encrypted && original.content == "once",
		fmt.tprintf("expected the original opened, got %v", original),
	)
	assert(
		replay.security.protection == .Failed &&
		replay.security.failure == .Replayed &&
		replay.content == "",
		fmt.tprintf("expected the later copy marked replayed, got %v", replay),
	)
	// In the other order (a newer page first) the later one is still the replay.
	dmTestApplyMessage(
		&alice,
		410,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	dmTestApplyMessage(
		&alice,
		402,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	assert(
		dmTestEntry(&alice, DM_E2EE_TEST_BOB, 410).security.failure == .Replayed &&
		dmTestEntry(&alice, DM_E2EE_TEST_BOB, 402).security.protection == .Encrypted,
		"expected the higher ID marked replayed whichever came first",
	)

	// A server that swaps bob's identity for carol's: bob's pin is kept, so an envelope that
	// carol signs as "bob" fails against it. Once the user accepts carol's key as bob's, it is
	// checked again, this once (#85), and one that nobody signed stays hidden.
	_, carolKey, _ := common.generateIdentityKeyPair()
	_ = carolKey
	carol := dmTestState(alice.e2ee[0].store.serverPublicKey, DM_E2EE_TEST_BOB)
	defer State_deinit(&carol)
	dmTestApplyKeys(&carol, aliceBundle[:])
	forged, forgedEnvelope, _ := dmTestSend(&carol, DM_E2EE_TEST_ALICE, "I am bob")
	dmTestApplyMessage(
		&alice,
		420,
		DM_E2EE_TEST_BOB,
		DM_E2EE_TEST_ALICE,
		forged.clientMessageID,
		forgedEnvelope,
	)
	unsigned := make([]u8, len(forgedEnvelope), context.temp_allocator)
	copy(unsigned, forgedEnvelope)
	_, forgedWraps, _ := common.checkEnvelopeV2Structure(forgedEnvelope)
	unsigned[len(unsigned) - len(forgedWraps) - 10] ~= 0x01
	dmTestApplyMessage(
		&alice,
		421,
		DM_E2EE_TEST_BOB,
		DM_E2EE_TEST_ALICE,
		forged.clientMessageID,
		unsigned,
	)
	for id in ([]int{420, 421}) {
		entry := dmTestEntry(&alice, DM_E2EE_TEST_BOB, id)
		assert(
			entry.security.protection == .Hidden && entry.security.failure == .Device,
			fmt.tprintf("expected an envelope by another account's device hidden, got %v", entry),
		)
	}
	carolAsBob := [1]common.UserKeyBundle{dmTestBundle(&carol, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, carolAsBob[:])
	assert(
		State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).state == .KeyChanged,
		"expected bob's key change to show",
	)
	assert(
		State_e2eeTrustNewKey(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB),
		"expected trust to pin the new key",
	)
	accepted := dmTestEntry(&alice, DM_E2EE_TEST_BOB, 420)
	assert(
		accepted.security.protection == .Encrypted &&
		accepted.content == "I am bob" &&
		!accepted.earlierIdentity,
		fmt.tprintf("expected what the accepted key signed to open, got %v", accepted),
	)
	assert(
		dmTestEntry(&alice, DM_E2EE_TEST_BOB, 421).security.protection == .Hidden,
		"expected an envelope nobody signed to stay hidden",
	)
	own := dmTestEntry(&alice, DM_E2EE_TEST_BOB, 402)
	assert(
		own.security.protection == .Encrypted && !own.earlierIdentity,
		"expected alice's own message to stay as it was",
	)
}

// #82: an envelope is shown as "could not be decrypted" only when its sender's signature
// verified; every error at or before the signature check hides it.
@(test)
testDirectEnvelopeFailuresAreShownOnlyAfterTheSignature :: proc(t: ^testing.T) {
	for err in common.E2EEError {
		security := directEnvelopeSecurity(err)
		#partial switch err {
		case .NoWrapForRecipient, .UnknownWrapKey, .BadEphemeralKey, .BadWrap, .BadKeyCommitment,
		     .BadCiphertext, .BadPadding, .BadPlaintext:
			assert(
				security.protection == .Failed && security.envelopeError == err,
				fmt.tprintf("expected %v after the signature shown as failed", err),
			)
		case:
			assert(
				security.protection == .Hidden && security.envelopeError == err,
				fmt.tprintf("expected %v hidden, got %v", err, security),
			)
		}
	}

	// A profile without an encryption key still checks the signature first: its sender's
	// message is "could not be decrypted", a forged one is not shown.
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	dmTestApplyKeys(&alice, bobBundle[:])
	dmTestApplyKeys(&bob, aliceBundle[:])
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "no key here")
	delete(bob.config.encryption_private_key)
	bob.config.encryption_private_key = ""
	flipped := make([]u8, len(envelope), context.temp_allocator)
	copy(flipped, envelope)
	// A signature byte: the wraps come after the signed core.
	decoded, _ := common.checkEnvelopeV3Structure(envelope)
	flipped[len(decoded.core) - 10] ~= 0x01
	for message, index in ([][]u8{envelope, flipped}) {
		dmTestApplyMessage(
			&bob,
			500 + index,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			send.clientMessageID,
			message,
		)
	}
	signed := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 500)
	assert(
		signed.security == {protection = .Failed, failure = .OwnKey},
		fmt.tprintf("expected alice's envelope failed for the missing key, got %v", signed),
	)
	text, placeholder := directMessageText(signed^)
	assert(text == DIRECT_UNDECRYPTABLE_TEXT && placeholder, "expected the placeholder")
	forged := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 501)
	assert(
		forged.security.protection == .Hidden && forged.security.envelopeError == .BadSignature,
		fmt.tprintf("expected the forged envelope hidden, got %v", forged),
	)
}

@(test)
testDirectSendsQueueUntilTheKeyArrivesAndNeverDowngrade :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)

	// No key yet: the message waits and the composer says so.
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "queued one")
	assert(send.recipientUserID == 0, "expected nothing sent before the key is known")
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(conversation.queued) == 1 && len(conversation.draft) == 0,
		"expected the message queued and the draft cleared",
	)
	view := buildDirectConversationView(&alice)
	assert(
		view.composer.mode == .SettingUp && view.composer.note == DIRECT_SETTING_UP_TEXT,
		fmt.tprintf("expected Setting up encryption…, got %v", view.composer),
	)
	// The key arrives: the queued message goes out encrypted.
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	assert(
		directMessageSendBridgeTestCount == 1 &&
		len(directMessageSendBridgeTestEnvelope) > 0 &&
		len(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).queued) == 0,
		"expected the queued message sent encrypted once the key arrived",
	)
	assert(
		State_directConversationEncrypted(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB),
		"expected sending encrypted to mark the conversation",
	)

	// A queued message to someone without a key goes back into the draft, never as plaintext.
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	dmTestSend(&alice, DM_E2EE_TEST_CAROL, "hello carol")
	testSetDraft(&testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL).draft, "more")
	missing := [1]int{DM_E2EE_TEST_CAROL}
	dmTestApplyKeys(&alice, nil, missing[:])
	carolConversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	assert(
		directMessageSendBridgeTestCount == 1 &&
		string(carolConversation.draft[:]) == "hello carol\nmore" &&
		len(carolConversation.queued) == 0,
		fmt.tprintf("expected the queued text back in the draft, got %q", carolConversation.draft),
	)
	assert(
		strings.contains(alice.chat_status_message, "has not set up encryption yet"),
		fmt.tprintf("expected the reason, got %q", alice.chat_status_message),
	)
	// Sending now is refused with the reason; the draft stays.
	State_sendDirectMessageTo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	assert(
		directMessageSendBridgeTestCount == 1 && len(carolConversation.draft) > 0,
		"expected a blocked send to send nothing and keep the draft",
	)

	// No downgrade: bob's conversation is encrypted; when the server stops providing his key,
	// sending is blocked like anywhere else, not sent as plaintext.
	missingBob := [1]int{DM_E2EE_TEST_BOB}
	dmTestApplyKeys(&alice, nil, missingBob[:])
	info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(info.state == .NotProvided, fmt.tprintf("expected NotProvided, got %v", info.state))
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	blocked, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "downgrade?")
	assert(blocked.recipientUserID == 0, "expected no plaintext in an encrypted conversation")
	view = buildDirectConversationView(&alice)
	assert(
		view.composer.mode == .Blocked &&
		view.composer.showSwitch &&
		!view.composer.switchOn &&
		strings.contains(view.composer.note, "The server is not providing"),
		fmt.tprintf("expected the blocked composer with the switch off, got %v", view.composer),
	)
}

// #259: after a restart a pinned peer's ML-KEM key is not in memory, whatever its digest says.
// Opening the conversation, or a new session with it open, loads the key; a send before that is
// queued, never sent as plaintext, not even with the plaintext switch on, and goes out encrypted.
@(test)
testDirectSendsLoadAPinnedPeersKeyFirst :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	pin, pinned := KeyStore_pin(&alice.e2ee[0].store, DM_E2EE_TEST_BOB)
	assert(pinned, "expected bob pinned")
	KeyPin_forgetKEMKeys(pin)
	clear(&dmTestFetches)
	digests := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(&digests.userKeyDigests, common.UserKeyBundle_digest(bobBundle[0]))
	State_applyRuntimeEvent(&alice, &digests)
	ClientTransportRuntimeEvent_deinit(&digests)
	assert(len(dmTestFetches) == 0, "expected a matching digest to fetch nothing")

	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected opening the conversation to load bob's key, got %v", dmTestFetches),
	)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	conversation.fallbackOn = true
	send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "wait for it")
	view := buildDirectConversationView(&alice)
	assert(
		send.recipientUserID == 0 &&
		directMessageSendBridgeTestCount == 0 &&
		view.composer.mode == .SettingUp,
		fmt.tprintf("expected the message queued, got %v and %v", send, view.composer),
	)
	// The fetch died with the session: the next one asks again for the open conversation.
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	assert(
		len(dmTestFetches) == 2 && dmTestFetches[1] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected the next session to ask once more, got %v", dmTestFetches),
	)
	dmTestApplyKeys(&alice, bobBundle[:])
	assert(
		directMessageSendBridgeTestCount == 1 &&
		len(directMessageSendBridgeTestEnvelope) > 0 &&
		len(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).queued) == 0,
		"expected the message sent encrypted once bob's key was loaded",
	)
}

// Every direct message a state sent, oldest first (owned envelopes). Guarded by
// directMessageSendBridgeTestMutex.
@(private = "file")
dmRetryTestSent: [dynamic]DirectMessageSend

@(private = "file")
dmRetryTestBridge :: proc(transport: ^ClientServerTransport, send: DirectMessageSend) -> bool {
	recorded := send
	recorded.content = strings.clone(send.content)
	recorded.envelope = make([]u8, len(send.envelope))
	copy(recorded.envelope, send.envelope)
	recorded.attachments = nil
	append(&dmRetryTestSent, recorded)
	testNoteSigner(send.clientMessageID, send.signer)
	return true
}

@(private = "file")
dmRetryTestClear :: proc() {
	for sent in dmRetryTestSent {
		delete(sent.content)
		delete(sent.envelope)
	}
	delete(dmRetryTestSent)
	dmRetryTestSent = nil
}

// bob opens what alice sent, in order: exactly texts, each once, never as plaintext.
@(private = "file")
dmRetryTestExpectSent :: proc(bob: ^State, firstID: int, texts: ..string) {
	assert(
		len(dmRetryTestSent) == len(texts),
		fmt.tprintf("expected %d messages sent, got %d", len(texts), len(dmRetryTestSent)),
	)
	for text, index in texts {
		sent := dmRetryTestSent[index]
		assert(len(sent.envelope) > 0 && sent.content == "", "expected no plaintext sent")
		dmTestApplyMessage(
			bob,
			firstID + index,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			sent.clientMessageID,
			sent.envelope,
		)
		entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, firstID + index)
		assert(
			entry != nil && entry.content == text,
			fmt.tprintf("expected message %d to be %q", index, text),
		)
	}
}

// #285, acceptance: the fetch of the peer's key fails, nothing else happens, and the queued
// messages go out once, in order, encrypted, after a retry succeeds. After a few failures the
// composer says that it takes longer.
@(test)
testQueuedDirectMessagesGoOutAfterARefusedFetch :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	directMessageSendBridge = dmRetryTestBridge
	defer dmRetryTestClear()
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	dmTestApplyKeys(&bob, {dmTestBundle(&alice, DM_E2EE_TEST_ALICE)})
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "one")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "two")
	assert(len(dmTestFetches) == 1, "expected one fetch for the conversation and both messages")

	for failure in 1 ..= E2EE_RETRY_NOTE_AFTER {
		e2eeRetryTestRefuse(&alice, DM_E2EE_TEST_SERVER)
		composer := buildDirectConversationView(&alice).composer
		assert(composer.mode == .SettingUp, "expected the composer still setting up")
		waitsLong := strings.contains(composer.note, "goes out by itself")
		assert(
			waitsLong == (failure >= E2EE_RETRY_NOTE_AFTER) &&
			(waitsLong || composer.note == DIRECT_SETTING_UP_TEXT),
			fmt.tprintf("unexpected note after %d failures: %q", failure, composer.note),
		)
		e2eeRetryTestAdvance(&alice, e2eeRetryTestPauseMS(failure))
		assert(
			len(dmTestFetches) == 1 + failure,
			fmt.tprintf("expected fetch %d by itself, got %v", 1 + failure, dmTestFetches),
		)
	}
	assert(
		len(dmRetryTestSent) == 0 && alice.chat_status_message == E2EE_RETRY_TEST_REFUSAL,
		"expected nothing sent without bob's key, and the refusal shown",
	)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	// The same answer again, and an hour: nothing goes out twice.
	dmTestApplyKeys(&alice, bobBundle[:])
	for _ in 0 ..< 60 {
		e2eeRetryTestAdvance(&alice, 60_000)
	}
	dmRetryTestExpectSent(&bob, 700, "one", "two")
	assert(
		len(dmTestFetches) == 1 + E2EE_RETRY_NOTE_AFTER &&
		buildDirectConversationView(&alice).composer.mode == .Encrypted &&
		alice.chat_status_message == "",
		"expected no more fetches, the composer ready and the refusal gone",
	)
}

// #285: a further message shortens a long pause; an answer without a key gives the messages back
// to the draft, as before, and is not asked again.
@(test)
testQueuedDirectMessagesRetrySoonerAndReturnToTheDraft :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "one")
	for failure in 1 ..= 5 {
		e2eeRetryTestRefuse(&alice, DM_E2EE_TEST_SERVER)
		if failure < 5 {
			e2eeRetryTestAdvance(&alice, e2eeRetryTestPauseMS(failure))
		}
	}
	fetches := len(dmTestFetches)
	e2eeRetryTestAdvance(&alice, 10_000)
	assert(len(dmTestFetches) == fetches, "expected a pause of a minute after five failures")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "two")
	e2eeRetryTestAdvance(&alice, e2eeRetryTestPauseMS(1) - E2EE_RETRY_DELAYS_MS[0])
	assert(len(dmTestFetches) == fetches + 1, "expected the user's next message to try at once")
	dmTestApplyKeys(&alice, nil, {DM_E2EE_TEST_BOB})
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		directMessageSendBridgeTestCount == 0 &&
		len(conversation.queued) == 0 &&
		string(conversation.draft[:]) == "one\ntwo",
		fmt.tprintf("expected both back in the draft, got %q", string(conversation.draft[:])),
	)
	e2eeRetryTestAdvance(&alice, 10 * 60_000)
	assert(len(dmTestFetches) == fetches + 1, "expected no fetch after the answer")
}

// #285: messages typed right after a reconnect wait for the digest of the key the client kept,
// and go out once, in order, when it matches; a peer with a new key gets them under that one.
@(test)
testDirectMessagesAfterAReconnectWaitForTheDigest :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	directMessageSendBridge = dmRetryTestBridge
	defer dmRetryTestClear()
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	dmTestApplyKeys(&bob, {dmTestBundle(&alice, DM_E2EE_TEST_ALICE)})
	bobBundle := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyKeys(&alice, {bobBundle})
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "one")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "two")
	assert(
		len(dmRetryTestSent) == 0 &&
		len(dmTestFetches) == 0 &&
		buildDirectConversationView(&alice).composer.note == DIRECT_SETTING_UP_TEXT,
		"expected both to wait for the digest, without a fetch",
	)
	dmTestApplyDigest(&alice, bobBundle)
	dmRetryTestExpectSent(&bob, 710, "one", "two")
	assert(len(dmTestFetches) == 0, "expected the digest to be enough")
}

@(private = "file")
dmTestApplyDigest :: proc(state: ^State, bundle: common.UserKeyBundle) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(&event.userKeyDigests, common.UserKeyBundle_digest(bundle))
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Expects state's first message of a run to peer, whose ML-KEM key is not in memory, to wait for
// one fetch of peerBundle and then to go out encrypted. isFetching says that this fetch is on its
// way already. Returns what went out.
@(private = "file")
dmTestFirstSend :: proc(
	state: ^State,
	peerBundle: common.UserKeyBundle,
	text: string,
	isFetching := false,
	loc := #caller_location,
) -> (
	send: DirectMessageSend,
	envelope: []u8,
) {
	before := directMessageSendBridgeTestCount
	if !isFetching {
		clear(&dmTestFetches)
	}
	dmTestSend(state, peerBundle.userId, text)
	assert(directMessageSendBridgeTestCount == before, "expected the message to wait", loc)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == peerBundle.userId,
		fmt.tprintf("expected one fetch of the peer's bundle, got %v", dmTestFetches),
		loc,
	)
	bundles := [1]common.UserKeyBundle{peerBundle}
	dmTestApplyKeys(state, bundles[:])
	assert(
		directMessageSendBridgeTestCount == before + 1 &&
		len(directMessageSendBridgeTestEnvelope) > 0 &&
		len(dmTestFetches) == 1,
		"expected the message sent encrypted once the peer's key was loaded",
		loc,
	)
	envelope = make([]u8, len(directMessageSendBridgeTestEnvelope), context.temp_allocator)
	copy(envelope, directMessageSendBridgeTestEnvelope[:])
	return directMessageSendBridgeTestSend, envelope
}

// Expects state to open message id, which the other side sent it.
@(private = "file")
dmTestExpectOpens :: proc(
	state: ^State,
	id, senderID, recipientID: int,
	send: DirectMessageSend,
	envelope: []u8,
	text: string,
	loc := #caller_location,
) {
	dmTestApplyMessage(state, id, senderID, recipientID, send.clientMessageID, envelope)
	entry := dmTestEntry(state, senderID, id)
	assert(
		entry != nil && entry.security.protection == .Encrypted && entry.content == text,
		fmt.tprintf("expected the message %q opened, got %v", text, entry),
		loc,
	)
}

// #86, section 10.5: bob removed his laptop on another computer, and his only computer left has not
// been started since. Whatever the server still has of it, its key is one that the laptop may have.
// Messages to him wait, and nothing offers to send them without encryption, until it has a new one.
@(test)
testDirectMessagesWaitForANewKey :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	keys := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyBundle(&alice, keys)
	account := testDeviceAccountOf(&bob, DM_E2EE_TEST_BOB)
	laptop := TestDeviceAccount_add(&account, 2_000)
	both := TestDeviceAccount_list(account, 2_000)
	old := testBundleOfKeys(account, account.first, serverKey, keys, keys.createdAt + 1, both)
	testApplyDeviceLists(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, both)
	dmTestApplyBundle(&alice, old)
	info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(info.canEncrypt, fmt.tprintf("expected bob's key usable, got %v", info))

	TestDeviceAccount_remove(&account, laptop, 3_000)
	removal := TestDeviceAccount_list(account, 3_000)
	testApplyDeviceLists(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, removal)
	_, _, _ = dmTestSend(&alice, DM_E2EE_TEST_BOB, "are you there")
	// An honest server has no key of his any more, and another one shows the old one.
	missing := [1]int{DM_E2EE_TEST_BOB}
	for isHonest in ([]bool{false, true}) {
		if isHonest {
			dmTestApplyKeys(&alice, nil, missing[:])
		} else {
			dmTestApplyBundle(&alice, old)
		}
		info = State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
		assert(
			info.state == .AwaitingNewKey &&
			!info.canEncrypt &&
			!directFallbackAvailable(info) &&
			directSendMode(info, true) == .Queue,
			fmt.tprintf("expected the wait for a new key, got %v", info),
		)
		view := buildDirectComposerView(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, "bob")
		assert(
			view.mode == .SettingUp &&
			!view.showSwitch &&
			len(view.queued) == 1 &&
			view.note == "bob has to start HayChat once. Your messages wait.",
			fmt.tprintf("expected the composer to say so, got %v", view),
		)
		assert(directMessageSendBridgeTestCount == 0, "expected nothing sent")
	}

	testMoveEncryptionKey(&bob)
	moved := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	moved.createdAt = keys.createdAt + 2
	dmTestApplyBundle(
		&alice,
		testBundleOfKeys(account, account.first, serverKey, moved, moved.createdAt, removal),
	)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		directMessageSendBridgeTestCount == 1 &&
		len(conversation.queued) == 0 &&
		testEnvelopeKeyIDFor(dmTestLastEnvelope(), DM_E2EE_TEST_BOB) ==
			testOwnEncryptionKeyID(&bob),
		"expected the message sent, sealed to the new key",
	)
}

// The same with a server whose database was restored from before the removal (dev/device-proof.sh):
// it shows an older key than the pinned one, then none, and then a new one, of the device that
// signed in first. The message waits through all of that, also for the answer after it, which says
// what bob's other devices have.
@(test)
testDirectMessagesWaitAfterADatabaseRestore :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	keys := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyBundle(&alice, keys)
	account := testDeviceAccountOf(&bob, DM_E2EE_TEST_BOB)
	laptop := TestDeviceAccount_add(&account, 2_000)
	both := TestDeviceAccount_list(account, 2_000)
	old := testBundleOfKeys(account, account.first, serverKey, keys, keys.createdAt + 1, both)
	TestDeviceAccount_remove(&account, laptop, 3_000)
	removal := TestDeviceAccount_list(account, 3_000)
	testApplyDeviceLists(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, both)
	testApplyDeviceLists(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, removal)
	testMoveEncryptionKey(&bob)
	moved := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	createdAt := keys.createdAt + 2
	moved = testBundleOfKeys(account, account.first, serverKey, moved, createdAt, removal)
	dmTestApplyBundle(&alice, moved)
	keyState :: proc(alice: ^State) -> E2EEKeyState {
		return State_e2eePeerKeyInfo(alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).state
	}
	testing.expect_value(t, keyState(&alice), E2EEKeyState.Unverified)

	dmTestApplyBundle(&alice, old)
	testing.expect_value(t, keyState(&alice), E2EEKeyState.InvalidKey)
	State_e2eeReceiveUserKeys(
		&alice,
		DM_E2EE_TEST_SERVER,
		nil,
		{DM_E2EE_TEST_BOB},
		deviceLists = {{DM_E2EE_TEST_BOB, removal}},
	)
	testing.expect_value(t, keyState(&alice), E2EEKeyState.AwaitingNewKey)
	_, _, _ = dmTestSend(&alice, DM_E2EE_TEST_BOB, "are you there")
	changed := ClientTransportRuntimeEvent {
		kind     = .UserKeyChanged,
		serverID = DM_E2EE_TEST_SERVER,
		userKey  = moved,
	}
	State_applyRuntimeEvent(&alice, &changed)
	ClientTransportRuntimeEvent_deinit(&changed)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(conversation.queued) == 1 && directMessageSendBridgeTestCount == 0,
		"expected the message to wait for what bob's other devices have",
	)
	dmTestApplyBundle(&alice, moved)
	assert(
		len(conversation.queued) == 0 && directMessageSendBridgeTestCount == 1,
		"expected the message sent",
	)
}

// Protocol 50 (#86): bob's bundle names a device list that alice does not have. It may say that a
// device was removed, so her messages wait in the queue until the list is here, and nothing offers
// to send them without encryption. With the list and his keys they go out sealed to the same key.
@(test)
testDirectMessagesWaitForADeviceList :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	keys := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyBundle(&alice, keys)
	dmTestApplyBundle(&bob, dmTestBundle(&alice, DM_E2EE_TEST_ALICE))
	account := testDeviceAccountOf(&bob, DM_E2EE_TEST_BOB)
	TestDeviceAccount_add(&account, 2_000)
	list := TestDeviceAccount_list(account, 2_000)
	named := testBundleOfKeys(account, account.first, serverKey, keys, keys.createdAt + 1, list)
	dmTestApplyBundle(&alice, named)

	info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		info.state == .AwaitingLists && !info.canEncrypt,
		fmt.tprintf("expected the wait for bob's list, got %v", info.state),
	)
	for fallbackOn in ([]bool{false, true}) {
		assert(
			directSendMode(info, fallbackOn) == .Queue,
			"expected messages queued, whatever the plaintext switch says",
		)
	}
	first, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "are you there")
	second, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello?")
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		first.clientMessageID == {} && second.clientMessageID == {} &&
		len(conversation.queued) == 2 &&
		len(conversation.draft) == 0,
		fmt.tprintf("expected both messages queued, got %d", len(conversation.queued)),
	)
	view := buildDirectComposerView(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, "bob")
	assert(
		view.mode == .SettingUp &&
		!view.showSwitch &&
		len(view.queued) == 2 &&
		view.note ==
			"Waiting for bob's device list. Your messages wait until it is here.",
		fmt.tprintf("expected the composer to say what the messages wait for, got %v", view),
	)

	// The same keys again, still without the list, release nothing.
	dmTestApplyBundle(&alice, named)
	assert(directMessageSendBridgeTestCount == 0, "expected the messages to go on waiting")
	// The list may name devices that alice has no key of, so she fetches bob's keys again first.
	clear(&dmTestFetches)
	testApplyDeviceLists(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, list)
	assert(
		directMessageSendBridgeTestCount == 0 &&
		len(dmTestFetches) == 1 &&
		dmTestFetches[0] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected bob's keys fetched again, got %v", dmTestFetches),
	)
	dmTestApplyBundle(&alice, named)
	conversation = testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		directMessageSendBridgeTestCount == 2 && len(conversation.queued) == 0,
		fmt.tprintf("expected both sent, got %d", directMessageSendBridgeTestCount),
	)
	envelope := dmTestLastEnvelope()
	assert(
		testEnvelopeKeyIDFor(envelope, DM_E2EE_TEST_BOB) == testOwnEncryptionKeyID(&bob),
		"expected them sealed to bob's key",
	)
	dmTestExpectOpens(
		&bob,
		1,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		directMessageSendBridgeTestSend,
		envelope,
		"hello?",
	)
}

// #84 and #259: a key backup carries only the digest of a contact's ML-KEM key, and a restore
// signs the account's bundle again. The restored client loads the key for its first message. For
// the contact, who may have been away, the account's digest is another one, because it covers when
// the bundle was signed: one fetch shows the pinned keys, the contact is told nothing, and the
// contact's first message goes out too. Both bundles were signed again here, as if the contact had
// restored a backup as well.
@(test)
testDirectFirstMessagesAfterAKeyRestore :: proc(t: ^testing.T) {
	if common.DEVICE_LISTS_ENABLED {
		return // a restored profile is another device, with a bundle of its own
	}
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("hc84_direct")
	defer configTestRemovePathIfExists(dir)
	oldAlice, bob, _ := dmTestPair()
	defer State_deinit(&oldAlice)
	defer State_deinit(&bob)
	oldBundle := [1]common.UserKeyBundle{dmTestBundle(&oldAlice, DM_E2EE_TEST_ALICE)}
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&oldAlice, bobBundle[:])
	dmTestApplyKeys(&bob, oldBundle[:])
	for state, index in ([]^State{&oldAlice, &bob}) {
		peer := index == 0 ? DM_E2EE_TEST_BOB : DM_E2EE_TEST_ALICE
		assert(State_e2eeMarkVerified(state, DM_E2EE_TEST_SERVER, peer), "expected a verified pin")
	}

	alice := keyBackupTestRestoreElsewhere(&oldAlice, dir)
	defer State_deinit(&alice)
	delete(bob.config.encryption_key_signature)
	bob.config.encryption_key_signature = ""
	assert(ensureEncryptionKey(&bob.config), "expected bob's bundle signed again")
	aliceBundle := dmTestBundle(&alice, DM_E2EE_TEST_ALICE)
	bobAgain := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	assert(
		aliceBundle.createdAt > oldBundle[0].createdAt &&
		aliceBundle.signature != oldBundle[0].signature &&
		bobAgain.createdAt > bobBundle[0].createdAt,
		"expected newer bundles of the same keys",
	)

	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	clear(&dmTestFetches)
	dmTestApplyDigest(&alice, bobAgain)
	info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(dmTestFetches) == 1 &&
		info.state == .Verified &&
		info.blockReason == .Pending &&
		!info.kemKeyLoaded,
		fmt.tprintf("expected bob pinned with only the digest of his key, got %v", info),
	)
	first, firstEnvelope := dmTestFirstSend(&alice, bobAgain, "from the new computer", true)

	// bob signs in for the first time since the restore.
	pin, pinned := KeyStore_pin(&bob.e2ee[0].store, DM_E2EE_TEST_ALICE)
	assert(pinned, "expected alice pinned")
	KeyPin_forgetKEMKeys(pin)
	ServerE2EEState_forgetUsers(&bob.e2ee[0])
	testApplyConnectedAs(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)
	clear(&dmTestFetches)
	dmTestApplyDigest(&bob, aliceBundle)
	dmTestExpectOpens(
		&bob,
		300,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		first,
		firstEnvelope,
		"from the new computer",
	)
	info = State_e2eePeerKeyInfo(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE)
	assert(
		len(dmTestFetches) == 1 && info.state == .Verified,
		fmt.tprintf("expected bob to notice nothing, got %v", info),
	)
	answer, answerEnvelope := dmTestFirstSend(&bob, aliceBundle, "welcome back", true)
	dmTestExpectOpens(
		&alice,
		301,
		DM_E2EE_TEST_BOB,
		DM_E2EE_TEST_ALICE,
		answer,
		answerEnvelope,
		"welcome back",
	)
	info = State_e2eePeerKeyInfo(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE)
	assert(info.state == .Verified, "expected still nothing to notice")

	// From the next sign-in on, the digests are the pinned ones again.
	testApplyConnectedAs(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)
	clear(&dmTestFetches)
	dmTestApplyDigest(&bob, aliceBundle)
	assert(len(dmTestFetches) == 0, "expected no more fetches for the same bundle")
}

// The same with a backup from before the account changed its encryption key: the digest of the
// restored key is not the pinned one, so the contact fetches it at sign-in and writes to the key
// the restored client has.
@(test)
testDirectFirstMessageToARestoredOlderKey :: proc(t: ^testing.T) {
	if common.DEVICE_LISTS_ENABLED {
		return // nobody writes to a restored profile's older key any more
	}
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("hc84_direct_older")
	defer configTestRemovePathIfExists(dir)
	oldAlice, bob, _ := dmTestPair()
	defer State_deinit(&oldAlice)
	defer State_deinit(&bob)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&oldAlice, bobBundle[:])
	alice := keyBackupTestRestoreElsewhere(&oldAlice, dir)
	defer State_deinit(&alice)
	aliceBundle := dmTestBundle(&alice, DM_E2EE_TEST_ALICE)

	// Between the backup and the restore alice made another key, which bob pinned.
	common.wipeAndDeleteString(&oldAlice.config.encryption_private_key)
	common.wipeAndDeleteString(&oldAlice.config.encryption_public_key)
	common.wipeAndDeleteString(&oldAlice.config.encryption_kem_seed)
	assert(ensureEncryptionKey(&oldAlice.config), "expected another encryption key")
	movedBundle := [1]common.UserKeyBundle{dmTestBundle(&oldAlice, DM_E2EE_TEST_ALICE)}
	movedBundle[0].createdAt = aliceBundle.createdAt - 1
	privateKey, _ := common.identityPrivateKeyFromHex(oldAlice.config.private_key)
	seed: common.KEMSeedBytes
	assert(common.decodeHexIntoBuffer(oldAlice.config.encryption_kem_seed, seed[:]), "a seed")
	moved, signErr := common.signEncryptionKeyBundleFromSeed(
		privateKey,
		movedBundle[0].encryptionPublicKey,
		seed,
		movedBundle[0].createdAt,
	)
	assert(signErr == .None, "expected the other key signed")
	movedBundle[0].signature = moved.signature
	dmTestApplyKeys(&bob, movedBundle[:])
	assert(
		State_e2eePeerKeyInfo(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE).canEncrypt,
		"expected bob to have pinned the other key",
	)

	testApplyConnectedAs(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, false)
	clear(&dmTestFetches)
	dmTestApplyDigest(&bob, aliceBundle)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_ALICE,
		fmt.tprintf("expected bob to fetch the restored key at once, got %v", dmTestFetches),
	)
	restoredBundle := [1]common.UserKeyBundle{aliceBundle}
	dmTestApplyKeys(&bob, restoredBundle[:])
	info := State_e2eePeerKeyInfo(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE)
	assert(
		info.canEncrypt && info.encryptionPublicKey == aliceBundle.encryptionPublicKey,
		fmt.tprintf("expected the restored key pinned, got %v", info),
	)
	send, envelope, _ := dmTestSend(&bob, DM_E2EE_TEST_ALICE, "to the old key")
	assert(len(envelope) > 0, "expected bob's message encrypted")

	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	dmTestExpectOpens(
		&alice,
		310,
		DM_E2EE_TEST_BOB,
		DM_E2EE_TEST_ALICE,
		send,
		envelope,
		"to the old key",
	)
	dmTestFirstSend(&alice, bobBundle[0], "from the old key")
}

// After a restart a pinned peer's key is not in memory. `dm-plain`, which does not queue, tells the
// harness's user to try again, so it has to fetch the key for that to help. `dm --attach` fetches
// it too and waits with its file (#136).
@(test)
testHeadlessDirectSendsLoadThePeersKey :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&bob)
	builder := strings.builder_make()
	harness := testHeadlessHarness(&builder, DM_E2EE_TEST_SERVER)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	State_deinit(&harness.state)
	harness.state = alice
	state := &harness.state
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}

	// Bob's pin as a new process finds it in the key store.
	unloadKey :: proc(state: ^State, bobBundle: []common.UserKeyBundle) {
		dmTestApplyKeys(state, bobBundle)
		pin, _ := KeyStore_pin(&state.e2ee[0].store, DM_E2EE_TEST_BOB)
		KeyPin_forgetKEMKeys(pin)
		clear(&dmTestFetches)
	}

	unloadKey(state, bobBundle[:])
	plain := fmt.tprintf("dm-plain %d hello", DM_E2EE_TEST_BOB)
	testHeadlessTakeOutput(&builder)
	headlessHandleLine(&harness, plain)
	output := testHeadlessTakeOutput(&builder)
	assert(
		strings.contains(output, "the user's key is still being checked; try again"),
		fmt.tprintf("expected dm-plain to wait for the key, got %s", output),
	)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected dm-plain to fetch bob's key, got %v", dmTestFetches),
	)
	dmTestApplyKeys(state, bobBundle[:])
	headlessHandleLine(&harness, plain)
	output = testHeadlessTakeOutput(&builder)
	assert(
		strings.contains(output, `"ok":false`) &&
		!strings.contains(output, "still being checked") &&
		len(dmTestFetches) == 1,
		fmt.tprintf("expected the next dm-plain to get past the key, got %s", output),
	)

	unloadKey(state, bobBundle[:])
	blobId := sentTestUpload(
		state,
		DM_E2EE_TEST_SERVER,
		0,
		DM_E2EE_TEST_BOB,
		0x51,
		"notes.txt",
		true,
	)
	blob := headlessHex(blobId[:], context.temp_allocator)
	headlessHandleLine(
		&harness,
		fmt.tprintf("dm %d --attach %s with a file", DM_E2EE_TEST_BOB, blob),
	)
	output = testHeadlessTakeOutput(&builder)
	assert(
		strings.contains(output, `"queued":true`) &&
		len(dmTestFetches) == 1 &&
		dmTestFetches[0] == DM_E2EE_TEST_BOB &&
		directMessageSendBridgeTestCount == 0,
		fmt.tprintf("expected the message with its file queued for the key, got %s", output),
	)
	dmTestApplyKeys(state, bobBundle[:])
	assert(
		directMessageSendBridgeTestCount == 1 &&
		len(directMessageSendBridgeTestEnvelope) > 0 &&
		len(testDirectCache(state, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).queued) == 0,
		"expected it sent encrypted once the key was loaded",
	)

	// user_key_digests names the accounts whose bundle is fetched, also one that the server says
	// has none while its last bundle was refused.
	tampered := bobBundle
	tampered[0].signature[5] ~= 1
	dmTestApplyKeys(state, tampered[:])
	digests := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	defer ClientTransportRuntimeEvent_deinit(&digests)
	append(&digests.missingUserIDs, DM_E2EE_TEST_BOB, DM_E2EE_TEST_CAROL)
	State_applyRuntimeEvent(state, &digests)
	testHeadlessTakeOutput(&builder)
	headlessWriteUserKeyDigestsEvent(&harness, &digests)
	output = testHeadlessTakeOutput(&builder)
	assert(
		strings.contains(output, `"matched":[],"fetching":[22],"missing":[22,23]`),
		fmt.tprintf("expected bob named as fetched, got %s", output),
	)
}

// #260: a peer who has not updated blocks the composer with the update sentence and no warning
// tone, which the plaintext switch brings back; what was queued returns to the draft.
@(test)
testDirectComposerAsksAnOutdatedPeerToUpdate :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "are you there")
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(&event.outdatedUserIDs, DM_E2EE_TEST_BOB)
	State_applyRuntimeEvent(&alice, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		directMessageSendBridgeTestCount == 0 &&
		string(conversation.draft[:]) == "are you there" &&
		len(conversation.queued) == 0,
		fmt.tprintf("expected the text back in the draft, got %q", conversation.draft),
	)
	composer := buildDirectConversationView(&alice).composer
	assert(
		composer.mode == .Blocked &&
		composer.noteTone == .Notice &&
		strings.has_suffix(
			composer.note,
			" needs to update HayChat before you can send encrypted messages.",
		),
		fmt.tprintf("expected the update note without a warning, got %v", composer),
	)
	conversation.fallbackOn = true
	composer = buildDirectConversationView(&alice).composer
	assert(
		composer.mode == .Fallback && composer.noteTone == .Warning,
		fmt.tprintf("expected sending without encryption to warn, got %v", composer),
	)
	conversation.fallbackOn = false

	// Once bob updates, the open conversation fetches the new bundle without being asked.
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	clear(&dmTestFetches)
	changed := ClientTransportRuntimeEvent {
		kind     = .UserKeyChanged,
		serverID = DM_E2EE_TEST_SERVER,
		userKey  = bobBundle[0],
	}
	State_applyRuntimeEvent(&alice, &changed)
	ClientTransportRuntimeEvent_deinit(&changed)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected bob's new bundle fetched, got %v", dmTestFetches),
	)
	dmTestApplyKeys(&alice, bobBundle[:])
	assert(
		buildDirectConversationView(&alice).composer.mode == .Encrypted,
		"expected encryption once bob updated",
	)
	missing := [1]int{DM_E2EE_TEST_BOB}
	dmTestApplyKeys(&alice, nil, missing[:])
	composer = buildDirectConversationView(&alice).composer
	assert(
		composer.mode == .Blocked && composer.noteTone == .Warning,
		fmt.tprintf("expected a withheld key to keep its warning, got %v", composer),
	)
}

// Protocol 42 (#137): several messages to bob in flight (two of them queued until his key
// arrived), some refused: only those come back, once and in order, to his conversation's draft.
@(test)
testRefusedDirectMessagesReturnToTheirDraftAlone :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "queued one")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "queued two")
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	assert(
		len(alice.sentMessages) == 2 && alice.sentMessages[1].content == "queued two",
		"expected the queued messages in flight once the key arrived",
	)
	third, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "third")
	assert(len(envelope) > 0 && len(alice.sentMessages) == 3, "expected the third in flight")
	testSetDraft(&testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).draft, "typing")
	first := alice.sentMessages[0].clientMessageID
	second := alice.sentMessages[1].clientMessageID

	reason := "The recipient's identity key changed"
	sentTestRefuse(&alice, DM_E2EE_TEST_SERVER, reason, first)
	sentTestRefuse(&alice, DM_E2EE_TEST_SERVER, reason, second)
	sentTestRefuse(&alice, DM_E2EE_TEST_SERVER, reason, first)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		string(conversation.draft[:]) == "queued one\nqueued two\ntyping" &&
		alice.chat_status_message == reason &&
		len(alice.sentMessages) == 1,
		fmt.tprintf("expected both refused messages back in order, got %q", conversation.draft),
	)
	// The third's echo ends its flight and shows it.
	dmTestApplyMessage(
		&alice,
		40,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		third.clientMessageID,
		envelope,
	)
	assert(
		len(alice.sentMessages) == 0 &&
		dmTestEntry(&alice, DM_E2EE_TEST_BOB, 40).content == "third",
		"expected the third message stored and shown",
	)

	// A signed message with a file, through the switch, to someone without a key.
	missing := [1]int{DM_E2EE_TEST_CAROL}
	dmTestApplyKeys(&alice, nil, missing[:])
	State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL, true)
	State_confirmDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	blobIds := [1]common.AttachmentBlobID {
		sentTestUpload(
			&alice,
			DM_E2EE_TEST_SERVER,
			0,
			DM_E2EE_TEST_CAROL,
			0x22,
			"plan.txt",
			false,
		),
	}
	// Only a file: nothing comes back to the text, and the chip does.
	sent := State_sendDirectMessageTo(
		&alice,
		DM_E2EE_TEST_SERVER,
		DM_E2EE_TEST_CAROL,
		blobIds[:],
	)
	assert(sent, fmt.tprintf("expected the file sent, got %q", alice.chat_status_message))
	sentTestRefuse(
		&alice,
		DM_E2EE_TEST_SERVER,
		common.DIRECT_MESSAGE_RESTRICTED_MESSAGE,
		directMessageSendBridgeTestSend.clientMessageID,
	)
	chips := State_composerFiles(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_CAROL)
	assert(
		len(chips) == 1 &&
		chips[0].status == .Ready &&
		chips[0].name == "plan.txt" &&
		len(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL).draft) == 0,
		fmt.tprintf("expected the file back as a chip, got %v", chips),
	)
}

// Files uploaded sealed to peerUserID, as in every conversation that will be encrypted.
@(private = "file")
dmTestUpload :: proc(
	state: ^State,
	peerUserID: int,
	fill: u8,
	name: string,
	encrypted := true,
) -> common.AttachmentBlobID {
	return sentTestUpload(state, DM_E2EE_TEST_SERVER, 0, peerUserID, fill, name, encrypted)
}

// #136: messages with files wait for the peer's key like others, in their order, and go out
// sealed with their files. One the server refuses comes back with its file.
@(test)
testQueuedDirectMessagesKeepTheirFilesAndOrder :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	alice.recordDirectNotes = true
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	plan := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x31, "plan.txt")
	photo := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x32, "photo.png")
	notes := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x33, "notes.txt")
	State_composerReturnFiles(
		&alice,
		DM_E2EE_TEST_SERVER,
		0,
		DM_E2EE_TEST_BOB,
		{{plan, "plan.txt"}, {photo, "photo.png"}},
	)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "first")
	testSetDraft(
		&testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).draft,
		"second\nwith two lines",
	)
	assert(
		State_composerSend(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_BOB) &&
		len(alice.composerFiles) == 0,
		fmt.tprintf("expected the message queued, got %q", alice.chat_status_message),
	)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "", notes)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	view := buildDirectConversationView(&alice).composer
	assert(
		directMessageSendBridgeTestCount == 0 &&
		len(conversation.queued) == 3 &&
		len(view.queued) == 3 &&
		view.queued[0] == "Waiting to send: first" &&
		view.queued[1] == "Waiting to send: 📎 plan.txt, photo.png · second…" &&
		view.queued[2] == "Waiting to send: 📎 notes.txt",
		fmt.tprintf("expected three messages waiting, got %v", view.queued),
	)

	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	sent := alice.sentMessages[:]
	assert(
		directMessageSendBridgeTestCount == 3 &&
		len(sent) == 3 &&
		sent[0].content == "first" &&
		len(sent[0].files) == 0 &&
		sent[1].content == "second\nwith two lines" &&
		len(sent[1].files) == 2 &&
		sent[1].files[0].blobId == plan &&
		sent[1].files[1].blobId == photo &&
		sent[2].content == "" &&
		sent[2].files[0].blobId == notes,
		fmt.tprintf("expected the queue sent in order, got %v", sent),
	)
	note := alice.directNotes[len(alice.directNotes) - 1]
	assert(
		note.kind == .QueueSent && note.messageID == 3 && note.files == 3,
		fmt.tprintf("expected three messages with three files reported, got %v", note),
	)

	// The last one as bob gets it: sealed, with the file's key, hash and name inside.
	refs := directMessageSendBridgeTestSend.attachments
	assert(
		len(directMessageSendBridgeTestContent) == 0 &&
		len(refs) == 1 &&
		refs[0].blobId == notes &&
		len(refs[0].name) == 0,
		fmt.tprintf("expected the sealed form outside, got %v", refs),
	)
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	dmTestApplyKeys(&bob, aliceBundle[:])
	dmTestApplyMessage(
		&bob,
		50,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		directMessageSendBridgeTestSend.clientMessageID,
		directMessageSendBridgeTestEnvelope[:],
		attachments = refs,
	)
	entry := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 50)
	assert(
		len(entry.files) == 1 &&
		entry.files[0].name == "notes.txt" &&
		entry.files[0].encrypted &&
		entry.files[0].key[0] == 0x33,
		fmt.tprintf("expected bob to have the file's key, got %v", entry.files),
	)

	sentTestRefuse(
		&alice,
		DM_E2EE_TEST_SERVER,
		common.DIRECT_MESSAGE_RESTRICTED_MESSAGE,
		sent[1].clientMessageID,
	)
	chips := State_composerFiles(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_BOB)
	conversation = testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		string(conversation.draft[:]) == "second\nwith two lines" &&
		len(chips) == 2 &&
		chips[0].status == .Ready &&
		chips[0].name == "plan.txt" &&
		chips[1].name == "photo.png",
		fmt.tprintf("expected the refused message back, got %q %v", conversation.draft, chips),
	)
}

// #136: no key means nothing is sent: text and files are back in the draft, and only the
// per-conversation switch can send anything, for which the sealed file does not fit.
@(test)
testQueuedFilesComeBackWithoutAKey :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	alice.recordDirectNotes = true
	plan := dmTestUpload(&alice, DM_E2EE_TEST_CAROL, 0x34, "plan.txt")
	dmTestSend(&alice, DM_E2EE_TEST_CAROL, "hello", plan)
	dmTestSend(&alice, DM_E2EE_TEST_CAROL, "carol")
	testSetDraft(&testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL).draft, "more")
	missing := [1]int{DM_E2EE_TEST_CAROL}
	dmTestApplyKeys(&alice, nil, missing[:])
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	chips := State_composerFiles(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_CAROL)
	assert(
		directMessageSendBridgeTestCount == 0 &&
		len(conversation.queued) == 0 &&
		string(conversation.draft[:]) == "hello\ncarol\nmore" &&
		len(chips) == 1 &&
		chips[0].status == .Ready &&
		chips[0].blobId == plan &&
		strings.contains(alice.chat_status_message, "has not set up encryption yet"),
		fmt.tprintf("expected everything back, got %q %v", conversation.draft, chips),
	)
	note := alice.directNotes[len(alice.directNotes) - 1]
	assert(
		note.kind == .QueueRefused && note.files == 1,
		fmt.tprintf("expected the refusal reported with its file, got %v", note),
	)
	assert(
		!State_composerSend(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_CAROL),
		"expected no send without the switch",
	)
	State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL, true)
	State_confirmDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	assert(
		!State_composerSend(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_CAROL) &&
		directMessageSendBridgeTestCount == 0 &&
		strings.has_prefix(alice.chat_status_message, "A file was uploaded encrypted"),
		fmt.tprintf("expected the sealed file kept back, got %q", alice.chat_status_message),
	)
}

// #136: what could never go out sealed is refused at once, and stays in the draft.
@(test)
testUnsendableFilesAreNotQueued :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	plaintext := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x35, "open.txt", false)
	other := dmTestUpload(&alice, DM_E2EE_TEST_CAROL, 0x36, "other.txt")
	unknown := common.AttachmentBlobID{0 = 0x37}
	for blobId in ([?]common.AttachmentBlobID{plaintext, other, unknown}) {
		dmTestSend(&alice, DM_E2EE_TEST_BOB, "look", blobId)
		conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
		assert(
			len(conversation.queued) == 0 &&
			string(conversation.draft[:]) == "look" &&
			strings.has_prefix(alice.chat_status_message, "That file was"),
			fmt.tprintf("expected the file refused, got %q", alice.chat_status_message),
		)
		State_clearChatStatus(&alice)
	}
}

// #136: a queued message survives the connection with its file, whose blob belongs to the
// account and not to the session, and goes out on the next one. What was already on its way
// then may be stored: it keeps its upload with the file key until the history was read (#329).
@(test)
testQueuedFilesOutliveTheConnection :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	inFlight := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x38, "sent.txt")
	waiting := dmTestUpload(&alice, DM_E2EE_TEST_CAROL, 0x39, "waiting.txt")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "to bob", inFlight)
	dmTestSend(&alice, DM_E2EE_TEST_CAROL, "to carol", waiting)
	assert(directMessageSendBridgeTestCount == 1, "expected only bob's message sent")

	lost := ClientTransportRuntimeEvent {
		kind     = .Disconnected,
		serverID = DM_E2EE_TEST_SERVER,
		message  = strings.clone("connection lost"),
	}
	State_applyRuntimeEvent(&alice, &lost)
	ClientTransportRuntimeEvent_deinit(&lost)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	assert(
		len(alice.sentMessages) == 1 &&
		alice.sentMessages[0].connectionEnded &&
		alice.sentMessages[0].content == "to bob" &&
		State_findUploadedAttachment(&alice, DM_E2EE_TEST_SERVER, inFlight) != nil &&
		State_findUploadedAttachment(&alice, DM_E2EE_TEST_SERVER, waiting) != nil &&
		len(conversation.queued) == 1,
		"expected both messages and their files kept, and only one of them queued",
	)
	clear(&dmTestFetches)
	State_directRequestQueuedKeys(&alice, DM_E2EE_TEST_SERVER)
	// Carol's client: any profile will do for a bundle.
	_, serverKey, _ := common.generateIdentityKeyPair()
	carol := dmTestState(serverKey, DM_E2EE_TEST_CAROL)
	defer State_deinit(&carol)
	carolBundle := [1]common.UserKeyBundle{dmTestBundle(&carol, DM_E2EE_TEST_CAROL)}
	dmTestApplyKeys(&alice, carolBundle[:])
	assert(
		directMessageSendBridgeTestCount == 2 &&
		directMessageSendBridgeTestRecipientID == DM_E2EE_TEST_CAROL &&
		len(directMessageSendBridgeTestEnvelope) > 0 &&
		directMessageSendBridgeTestSend.attachments[0].blobId == waiting,
		"expected the queued message sent sealed on the new session",
	)
}

// #136: a send the transport does not take puts the whole rest of the queue back, in order.
@(test)
testQueueComesBackWhenASendFails :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	plan := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x3A, "plan.txt")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "one")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "two", plan)
	directMessageSendBridgeTestReturnValue = false
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	chips := State_composerFiles(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_BOB)
	assert(
		len(alice.sentMessages) == 0 &&
		len(conversation.queued) == 0 &&
		string(conversation.draft[:]) == "one\ntwo" &&
		len(chips) == 1 &&
		chips[0].blobId == plan &&
		chips[0].status == .Ready,
		fmt.tprintf("expected the queue back, got %q %v", conversation.draft, chips),
	)
}

// #136: removing the server leaves neither the queued text nor the file key behind. (Closing
// the client is State_deinit, whose leaks every test here would show.)
@(test)
testRemovedServerDropsItsQueue :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	plan := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x3B, "plan.txt")
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "one", plan)
	Server_deinit(&alice.config.servers[0])
	clear(&alice.config.servers)
	State_reconfigureNetwork(&alice)
	assert(
		len(alice.attachmentUploads) == 0 &&
		State_serverDirectCacheIndex(alice, DM_E2EE_TEST_SERVER) < 0,
		"expected the queue and its upload gone with the server",
	)
}

// What the GUI proof of the queue uses (hold-keys): key answers wait and are then applied in
// order; nothing else is kept back.
@(test)
testHeldUserKeysAreAppliedOnRelease :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	answer := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(&answer.userKeys, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
	assert(!State_keepHeldUserKeys(&alice, answer), "expected nothing held by default")
	State_holdUserKeys(&alice, true)
	assert(
		!State_keepHeldUserKeys(&alice, ClientTransportRuntimeEvent{kind = .UserListReceived}) &&
		State_keepHeldUserKeys(&alice, answer),
		"expected only the key answer held",
	)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "waits")
	assert(directMessageSendBridgeTestCount == 0, "expected the message to wait")
	State_holdUserKeys(&alice, false)
	assert(
		directMessageSendBridgeTestCount == 1 && len(alice.heldUserKeys) == 0,
		"expected the answer applied and the message sent",
	)
}

// A long queue is counted, not listed.
@(test)
testDirectQueuedLinesAreCapped :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	queued: [5]DirectQueuedMessage
	for &message in queued {
		message.content = "hi"
	}
	lines := directQueuedLines(queued[:3])
	assert(len(lines) == 3 && lines[2] == "Waiting to send: hi", fmt.tprintf("got %v", lines))
	lines = directQueuedLines(queued[:])
	assert(
		len(lines) == 4 && lines[3] == "and 2 more waiting",
		fmt.tprintf("expected the rest counted, got %v", lines),
	)
	assert(len(directQueuedLines(nil)) == 0, "expected no line for an empty queue")
}

@(test)
testDirectPlaintextFallbackSwitchAndBadges :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	dmTestApplyKeys(&bob, aliceBundle[:])
	// alice cannot encrypt to bob: the server has no key for him.
	missing := [1]int{DM_E2EE_TEST_BOB}
	dmTestApplyKeys(&alice, nil, missing[:])
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)

	// Off by default; the first time it asks for confirmation.
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(!conversation.fallbackOn, "expected the switch off by default")
	assert(
		State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, true) ==
		.NeedsConfirmation,
		"expected the first time to need confirmation",
	)
	view := buildDirectConversationView(&alice)
	assert(
		view.composer.mode == .Confirm && len(view.composer.confirmText) > 0,
		"expected the confirmation",
	)
	State_cancelDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(!conversation.fallbackOn, "expected Cancel to leave it off")
	State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, true)
	assert(
		State_confirmDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB),
		"expected Turn on",
	)
	view = buildDirectConversationView(&alice)
	assert(
		view.composer.mode == .Fallback &&
		view.composer.warningLabel == DIRECT_FALLBACK_LABEL &&
		view.composer.sendLabel == DIRECT_FALLBACK_SEND_LABEL &&
		view.composer.switchOn,
		fmt.tprintf("expected the fallback composer, got %v", view.composer),
	)

	// It sends a signed plaintext message bob can check.
	send, envelope, content := dmTestSend(&alice, DM_E2EE_TEST_BOB, "please update")
	assert(len(envelope) == 0 && content == "please update", "expected plaintext")
	assert(
		common.verifyPlaintextDirectMessage(
			{serverKey, DM_E2EE_TEST_ALICE, DM_E2EE_TEST_BOB, send.clientMessageID},
			"please update",
			testOwnVerifyingKey(&alice, DM_E2EE_TEST_SERVER, send.signer),
			send.signature,
		),
		"expected a valid signature by alice",
	)
	for state, index in ([]^State{&alice, &bob}) {
		dmTestApplyMessage(
			state,
			500,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			send.clientMessageID,
			content = "please update",
			signature = send.signature,
		)
		peer := index == 0 ? DM_E2EE_TEST_BOB : DM_E2EE_TEST_ALICE
		entry := dmTestEntry(state, peer, 500)
		badge, tone := directMessageBadge(entry.security, false)
		assert(
			entry.security.protection == .Signed &&
			badge == DIRECT_BADGE_UNENCRYPTED &&
			tone == .Warning,
			fmt.tprintf("expected Unencrypted on side %d, got %v", index, entry),
		)
		summary := State_serverDirectCache(state, DM_E2EE_TEST_SERVER).conversations[0]
		assert(
			directPreviewUnencrypted(summary.security, false),
			"expected the preview badge on a fallback message",
		)
	}
	// A changed text fails the signature, and an unsigned message (from before the upgrade, or
	// made up by the server) has none: neither is shown (#82).
	dmTestApplyMessage(
		&bob,
		501,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID ~ {0 = 1},
		content = "please update!",
		signature = send.signature,
	)
	dmTestApplyMessage(&bob, 400, DM_E2EE_TEST_ALICE, DM_E2EE_TEST_BOB, {}, content = "old")
	forged := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 501)
	assert(
		forged.security == {protection = .Hidden, failure = .BadSignature} &&
		forged.content == "" &&
		!directMessageShown(forged.security),
		fmt.tprintf("expected a bad signature hidden, got %v", forged),
	)
	old := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 400)
	assert(
		old.security == {protection = .Hidden, failure = .Unsigned} && old.content == "",
		fmt.tprintf("expected an unsigned message hidden, got %v", old),
	)
	bobSummary := State_serverDirectCache(&bob, DM_E2EE_TEST_SERVER).conversations[0]
	assert(
		bobSummary.lastMessageID == 500 && bobSummary.unreadCount == 1,
		fmt.tprintf("expected hidden messages neither listed nor counted, got %v", bobSummary),
	)
	State_openDirectConversation(&bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE)
	bobView := buildDirectConversationView(&bob)
	assert(
		len(bobView.lines) == 1 && bobView.lines[0].messageID == 500,
		fmt.tprintf("expected only the signed message in the transcript, got %v", bobView.lines),
	)

	// Closing the conversation turns the switch off; the confirmation is not asked again.
	State_switchToChannel(&alice, DM_E2EE_TEST_SERVER, common.GENERAL_ROOM_ID)
	assert(!conversation.fallbackOn, "expected closing the conversation to turn it off")
	State_openDirectConversation(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, true) == .On,
		"expected no second confirmation in this run",
	)
	// Encryption becomes possible: it turns off by itself and the switch is not offered.
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	assert(!conversation.fallbackOn, "expected the switch off once encryption works")
	assert(
		State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, true) ==
		.Unavailable,
		"expected no switch while encryption is possible",
	)
	view = buildDirectConversationView(&alice)
	assert(view.composer.mode == .Encrypted && !view.composer.showSwitch, "expected encryption")

	// A new run (a new State) starts with the switch off: it is never saved.
	again := dmTestState(serverKey, DM_E2EE_TEST_ALICE)
	defer State_deinit(&again)
	dmTestApplyKeys(&again, nil, missing[:])
	assert(
		!testDirectCache(&again, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).fallbackOn &&
		!testDirectCache(&again, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).fallbackConfirmed,
		"expected the switch and its confirmation forgotten",
	)
}

// The conversation list's summary of a message from alice to bob with only one sealed file.
// changed: the server lists another blob than the seal names.
@(private = "file")
dmTestFileSummary :: proc(
	alice, bob: ^State,
	name: string,
	changed: bool,
) -> common.DirectConversationSummary {
	aliceKeys := State_directOpenKeys(alice, DM_E2EE_TEST_SERVER)
	defer DirectOpenKeys_wipe(&aliceKeys)
	aliceIdentity, _ := common.identityPublicKeyFromHex(alice.config.public_key)
	bobIdentity, _ := common.identityPublicKeyFromHex(bob.config.public_key)
	identityPrivateKey, _ := common.identityPrivateKeyFromHex(alice.config.private_key)
	bobKeyPair, _, _ := Config_encryptionKey(bob.config)
	defer common.EncryptionKeyPair_wipe(&bobKeyPair)
	aliceKEMKey, _ := Config_kemEncapsulationKey(alice.config)
	bobKEMKey, _ := Config_kemEncapsulationKey(bob.config)
	layout, _ := common.attachmentEncryptedLayout(1000)
	sealed := common.SealedAttachment {
		blobId    = {0 = 7},
		size      = 1000,
		name      = name,
		mediaType = "application/pdf",
	}
	fields := common.DirectMessageAADFields {
		serverIdentityPublicKey    = aliceKeys.serverIdentityPublicKey,
		senderUserID               = DM_E2EE_TEST_ALICE,
		recipientUserID            = DM_E2EE_TEST_BOB,
		senderIdentityPublicKey    = aliceIdentity,
		recipientIdentityPublicKey = bobIdentity,
		clientMessageID            = testMessageClientID(610, 1),
	}
	envelope: [common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	n, err := common.sealDirectMessage(
		fields,
		"",
		{
			{fields.senderUserID, aliceKeys.ownKeyPair.publicKey, aliceKEMKey},
			{fields.recipientUserID, bobKeyPair.publicKey, bobKEMKey},
		},
		identityPrivateKey,
		envelope[:],
		{sealed},
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	summary := common.DirectConversationSummary {
		peerUserId          = DM_E2EE_TEST_ALICE,
		peerNickname        = strings.clone("alice"),
		lastMessageID       = 610,
		lastSenderId        = DM_E2EE_TEST_ALICE,
		lastTimestamp       = strings.clone("t"),
		lastContent         = strings.clone(""),
		lastClientMessageId = fields.clientMessageID,
		lastEnvelope        = make([]u8, n),
	}
	copy(summary.lastEnvelope, envelope[:n])
	append(
		&summary.lastAttachments,
		common.AttachmentRef{blobId = {0 = changed ? 8 : 7}, size = layout.storedSize},
	)
	return summary
}

@(test)
testDirectPreviewsOpenFromTheConversationList :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, _ := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	dmTestApplyKeys(&alice, bobBundle[:])
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "preview me")

	event := ClientTransportRuntimeEvent {
		kind     = .DirectConversationsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	summary := common.DirectConversationSummary {
		peerUserId          = DM_E2EE_TEST_ALICE,
		peerNickname        = strings.clone("alice"),
		lastMessageID       = 600,
		lastSenderId        = DM_E2EE_TEST_ALICE,
		lastTimestamp       = strings.clone("t"),
		lastContent         = strings.clone(""),
		lastClientMessageId = send.clientMessageID,
		lastEnvelope        = make([]u8, len(envelope)),
	}
	copy(summary.lastEnvelope, envelope)
	append(&event.conversations, summary)
	testServerHandsOut(&bob, &event)
	State_applyRuntimeEvent(&bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	preview := State_serverDirectCache(&bob, DM_E2EE_TEST_SERVER).conversations[0]
	assert(
		preview.security.protection == .Pending && len(dmTestFetches) == 1,
		"expected the preview to wait for alice's key",
	)
	dmTestApplyKeys(&bob, aliceBundle[:])
	preview = State_serverDirectCache(&bob, DM_E2EE_TEST_SERVER).conversations[0]
	assert(
		preview.security.protection == .Encrypted && preview.lastContent == "preview me",
		fmt.tprintf("expected the decrypted preview, got %v", preview),
	)
	rows := buildSidebarRows(&bob)
	for row in rows {
		if row.kind == .Conversation {
			assert(!row.previewUnencrypted, "expected no Unencrypted badge on an encrypted preview")
		}
	}
	// #157: a sealed message's file is named only inside the seal; the list keeps the name for
	// its preview, and says so when the server changed the files.
	for changed in ([]bool{false, true}) {
		fileEvent := ClientTransportRuntimeEvent {
			kind     = .DirectConversationsReceived,
			serverID = DM_E2EE_TEST_SERVER,
		}
		append(&fileEvent.conversations, dmTestFileSummary(&alice, &bob, "plan.pdf", changed))
		testServerHandsOut(&bob, &fileEvent)
		State_applyRuntimeEvent(&bob, &fileEvent)
		ClientTransportRuntimeEvent_deinit(&fileEvent)
		text, _ := State_directPreviewText(
			&bob,
			DM_E2EE_TEST_SERVER,
			State_serverDirectCache(&bob, DM_E2EE_TEST_SERVER).conversations[0],
		)
		expected := changed ? common.ATTACHMENT_LIST_CHANGED_MESSAGE : "Attachment: plan.pdf"
		assert(text == expected, fmt.tprintf("expected %q, got %q", expected, text))
	}
	assert(
		directPreviewUnencrypted({protection = .Signed}, false) &&
		directPreviewUnencrypted({protection = .Pending}, false) &&
		!directPreviewUnencrypted({protection = .Hidden, failure = .Unsigned}, false),
		"expected a fallback preview to get the badge, a hidden one not",
	)
}

// The mark of whoever has Bob's ID, with the key pinned for it now.
@(private = "file")
dmTestPictureMark :: proc(state: ^State, server: Server) -> Maybe(bool) {
	identity := ""
	if pin, ok := KeyStore_pin(&state.e2ee[0].store, DM_E2EE_TEST_BOB); ok {
		identity = pictureIdentity(pin.known.accountKey)
	}
	return Server_picturePerson(server, DM_E2EE_TEST_BOB, identity)
}

// Her plaintext message "hi" to recipientID, signed with state's identity key.
@(private = "file")
dmTestSignPlaintext :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
	recipientID: int,
	id: int,
) -> (
	clientMessageID: common.ClientMessageID,
	signature: common.SignatureBytes,
) {
	privateKey, _ := common.identityPrivateKeyFromHex(state.config.private_key)
	clientMessageID = testMessageClientID(id, 3)
	ok: bool
	signature, ok = common.signPlaintextDirectMessage(
		{
			serverIdentityPublicKey = serverKey,
			senderUserID = DM_E2EE_TEST_ALICE,
			recipientUserID = recipientID,
			clientMessageID = clientMessageID,
		},
		"hi",
		privateKey,
	)
	assert(ok, "expected the message to sign")
	return
}

// Applies a message of hers to Bob as the server echoes it.
@(private = "file")
dmTestApplyOwn :: proc(
	state: ^State,
	id: int,
	clientMessageID: common.ClientMessageID,
	signature: common.SignatureBytes,
	envelope: []u8 = nil,
) {
	dmTestApplyMessage(
		state,
		id,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		clientMessageID,
		envelope,
		envelope == nil ? "hi" : "",
		signature,
	)
}

// #142, P9: pictures from somebody load by themselves once the user has written to them. Only the
// user's own message whose signature their own key verifies says so, wherever the client opens it.
@(test)
testOwnDirectMessagesMarkTheirPerson :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	server, _ := State_serverConfig(&alice, DM_E2EE_TEST_SERVER)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	// Not an assertion: that would end the test with the bridges' locks held, and stop every other
	// test that needs them.
	expect :: proc(
		t: ^testing.T,
		state: ^State,
		server: ^Server,
		mark: Maybe(bool),
		what: string,
		loc := #caller_location,
	) {
		got := dmTestPictureMark(state, server^)
		testing.expectf(t, got == mark, "expected %v after %s, got %v", mark, what, got, loc = loc)
		testing.expectf(
			t,
			state.pictures.settingsChanged == (mark != nil),
			"expected the config saved for a new mark only, %s",
			what,
			loc = loc,
		)
		State_pollPictures(state, time.tick_now())
		testing.expect(
			t,
			!state.pictures.settingsChanged,
			"expected the poll to save the config",
			loc = loc,
		)
		Server_clearPicturePeople(server)
	}

	// Her own sealed message, as the server sends it back. Bob's messages say nothing, however
	// many there are.
	dmTestApplyKeys(&alice, bobBundle[:])
	dmTestApplyKeys(&bob, aliceBundle[:])
	bobs, bobsEnvelope, _ := dmTestSend(&bob, DM_E2EE_TEST_ALICE, "look at this")
	dmTestApplyMessage(
		&alice,
		700,
		DM_E2EE_TEST_BOB,
		DM_E2EE_TEST_ALICE,
		bobs.clientMessageID,
		bobsEnvelope,
	)
	expect(t, &alice, server, nil, "his message")
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "nice")
	expect(t, &alice, server, nil, "her message before the server has it")
	dmTestApplyOwn(&alice, 701, send.clientMessageID, {}, envelope)
	expect(t, &alice, server, true, "her sealed message")

	// Plaintext: the signature decides, and it names the person.
	clientMessageID, signature := dmTestSignPlaintext(&alice, serverKey, DM_E2EE_TEST_BOB, 702)
	dmTestApplyOwn(&alice, 702, clientMessageID, signature)
	expect(t, &alice, server, true, "her signed message")
	for id in 700 ..= 702 {
		entry := dmTestEntry(&alice, DM_E2EE_TEST_BOB, id)
		testing.expectf(t, entry.isOwn == (id != 700), "expected only her own to be hers: %d", id)
	}
	clientMessageID, _ = dmTestSignPlaintext(&alice, serverKey, DM_E2EE_TEST_BOB, 703)
	dmTestApplyOwn(&alice, 703, clientMessageID, {})
	expect(t, &alice, server, nil, "one without a signature")
	clientMessageID, signature = dmTestSignPlaintext(&alice, serverKey, DM_E2EE_TEST_CAROL, 704)
	dmTestApplyOwn(&alice, 704, clientMessageID, signature)
	expect(t, &alice, server, nil, "one she wrote to somebody else")
	clientMessageID, signature = dmTestSignPlaintext(&bob, serverKey, DM_E2EE_TEST_BOB, 705)
	dmTestApplyOwn(&alice, 705, clientMessageID, signature)
	expect(t, &alice, server, nil, "one signed with another key")

	// A tombstone, also one that still carries everything a message has.
	clientMessageID, signature = dmTestSignPlaintext(&alice, serverKey, DM_E2EE_TEST_BOB, 706)
	history := ClientTransportRuntimeEvent {
		kind       = .DirectHistoryReceived,
		serverID   = DM_E2EE_TEST_SERVER,
		peerUserID = DM_E2EE_TEST_BOB,
	}
	append(
		&history.directMessages,
		common.StoredDirectMessage {
			id = 706,
			senderId = DM_E2EE_TEST_ALICE,
			senderNickname = strings.clone("alice"),
			recipientId = DM_E2EE_TEST_BOB,
			recipientNickname = strings.clone("bob"),
			timestamp = strings.clone("t"),
			content = strings.clone("hi"),
			clientMessageId = clientMessageID,
			signature = signature,
			deleted = true,
			deletion = {deletedAt = strings.clone("t")},
		},
	)
	State_applyRuntimeEvent(&alice, &history)
	ClientTransportRuntimeEvent_deinit(&history)
	expect(t, &alice, server, nil, "a deleted message")

	// The conversation list has the newest message of conversations that are not loaded.
	for deleted in ([?]bool{true, false}) {
		event := ClientTransportRuntimeEvent {
			kind     = .DirectConversationsReceived,
			serverID = DM_E2EE_TEST_SERVER,
		}
		append(
			&event.conversations,
			common.DirectConversationSummary {
				peerUserId = DM_E2EE_TEST_BOB,
				peerNickname = strings.clone("bob"),
				lastMessageID = 706,
				lastSenderId = DM_E2EE_TEST_ALICE,
				lastTimestamp = strings.clone("t"),
				lastContent = strings.clone("hi"),
				lastClientMessageId = clientMessageID,
				lastSignature = signature,
				lastDeleted = deleted,
				lastDeletion = {deletedAt = strings.clone(deleted ? "t" : "")},
			},
		)
		State_applyRuntimeEvent(&alice, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		expect(t, &alice, server, deleted ? nil : true, "the conversation list")
	}

	// Turned off by the user, it stays off.
	State_setPicturesLoadHere(&alice, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_BOB, false)
	clientMessageID, signature = dmTestSignPlaintext(&alice, serverKey, DM_E2EE_TEST_BOB, 707)
	dmTestApplyOwn(&alice, 707, clientMessageID, signature)
	testing.expect_value(t, dmTestPictureMark(&alice, server^), false)
	testing.expect(t, !alice.pictures.settingsChanged, "expected nothing to save")

	// A restored profile without Bob's key: her sealed message waits for it, and counts then.
	restored := dmTestState(serverKey, DM_E2EE_TEST_ALICE)
	defer State_deinit(&restored)
	Config_deinit(&restored.config)
	restored.config = Config_clone(alice.config)
	server, _ = State_serverConfig(&restored, DM_E2EE_TEST_SERVER)
	Server_clearPicturePeople(server)
	dmTestApplyOwn(&restored, 701, send.clientMessageID, {}, envelope)
	expect(t, &restored, server, nil, "her message while Bob's key is missing")
	dmTestApplyKeys(&restored, bobBundle[:])
	expect(t, &restored, server, true, "Bob's key")

	// Sealed to a key of hers that this profile does not have: she wrote it all the same.
	testMoveEncryptionKey(&restored)
	dmTestApplyOwn(&restored, 708, send.clientMessageID, {}, envelope)
	entry := dmTestEntry(&restored, DM_E2EE_TEST_BOB, 708)
	testing.expectf(
		t,
		entry.security.protection == .Failed &&
		entry.security.envelopeError == .NoWrapForRecipient,
		"expected no wrap for this key, got %v",
		entry.security,
	)
	expect(t, &restored, server, true, "her message sealed to another key of hers")
}

// #142: a yes is for the person with the key that was pinned then. After a change of key only a
// message sealed to the new key says it again: an unencrypted one names nothing but the ID.
@(test)
testPictureMarksEndWithTheKey :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	other := dmTestState(serverKey, DM_E2EE_TEST_BOB)
	defer State_deinit(&other)
	server, _ := State_serverConfig(&alice, DM_E2EE_TEST_SERVER)
	loads :: proc(state: ^State) -> bool {
		return State_picturesLoadHere(state, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_BOB)
	}

	// Without a pin there is nobody to say yes to.
	testing.expect(
		t,
		!State_setPicturesLoadHere(&alice, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_BOB, true),
		"expected no yes without a pinned key",
	)
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	old, oldEnvelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello bob")
	dmTestApplyOwn(&alice, 720, old.clientMessageID, {}, oldEnvelope)
	testing.expect(t, loads(&alice), "expected Bob's pictures after a message to Bob")

	otherBundle := [1]common.UserKeyBundle{dmTestBundle(&other, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, otherBundle[:])
	testing.expect(t, loads(&alice), "expected Bob's yes to hold while Bob's key is pinned")
	testing.expect(
		t,
		State_e2eeTrustNewKey(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB),
		"expected the new key trusted",
	)
	testing.expect(t, !loads(&alice), "expected the yes to end with the key")

	// What she wrote before, served again.
	clientMessageID, signature := dmTestSignPlaintext(&alice, serverKey, DM_E2EE_TEST_BOB, 721)
	dmTestApplyOwn(&alice, 721, clientMessageID, signature)
	dmTestApplyOwn(&alice, 722, old.clientMessageID, {}, oldEnvelope)
	testing.expect(t, !loads(&alice), "expected older messages to say nothing about the new key")

	dmTestApplyKeys(&alice, otherBundle[:])
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello again")
	testing.expect(t, len(envelope) > 0, "expected a sealed message to the new key")
	dmTestApplyOwn(&alice, 723, send.clientMessageID, {}, envelope)
	testing.expect(t, loads(&alice), "expected a message sealed to the new key to count")
	testing.expect_value(t, len(server.picture_people), 1)

	// A no is about the person as the user knows them, and holds.
	State_setPicturesLoadHere(&alice, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_BOB, false)
	pin, _ := KeyStore_pin(&alice.e2ee[0].store, DM_E2EE_TEST_BOB)
	pin.known.accountKey[0] ~= 1
	testing.expect_value(t, dmTestPictureMark(&alice, server^), false)
}

// #142 with #85: the message cache opens an old message of hers with the keys kept in its record,
// so it reads as before after Bob's key changed. It was written to the key Bob had then, and must
// not say yes to the pictures of whoever has the new one.
@(test)
testCachedMessagesDoNotMarkTheirPerson :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc142_cached_marks")
	defer configTestRemovePathIfExists(root)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	other := dmTestState(serverKey, DM_E2EE_TEST_BOB)
	defer State_deinit(&other)
	loads :: proc(state: ^State) -> bool {
		return State_picturesLoadHere(state, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_BOB)
	}
	dmTestApplyKeys(&alice, {dmTestBundle(&bob, DM_E2EE_TEST_BOB)})
	old, oldEnvelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello bob")
	cacheTestStart(&alice, root)
	dmTestApplyOwn(&alice, 720, old.clientMessageID, {}, oldEnvelope)
	cacheTestPump(&alice)
	testing.expect(t, loads(&alice), "expected Bob's pictures after a message to Bob")
	dmTestApplyKeys(&alice, {dmTestBundle(&other, DM_E2EE_TEST_BOB)})
	testing.expect(
		t,
		State_e2eeTrustNewKey(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB),
		"expected the new key trusted",
	)
	State_waitForKeyStores(&alice)

	// Listed again under its own ID: before its file was read, after it, and in the conversation
	// list.
	for way in ([]string{"page", "file first", "list"}) {
		cacheTestStart(&alice, root)
		if way == "file first" {
			State_messageCacheConversation(
				&alice,
				DM_E2EE_TEST_SERVER,
				.Direct,
				DM_E2EE_TEST_BOB,
			)
			cacheTestPump(&alice)
		}
		security: DirectMessageSecurity
		if way == "list" {
			event := ClientTransportRuntimeEvent {
				kind     = .DirectConversationsReceived,
				serverID = DM_E2EE_TEST_SERVER,
			}
			append(
				&event.conversations,
				common.DirectConversationSummary {
					peerUserId = DM_E2EE_TEST_BOB,
					peerNickname = strings.clone("bob"),
					lastMessageID = 720,
					lastSenderId = DM_E2EE_TEST_ALICE,
					lastTimestamp = strings.clone("t"),
					lastContent = strings.clone(""),
					lastClientMessageId = old.clientMessageID,
					lastEnvelope = slice.clone(oldEnvelope),
				},
			)
			testServerHandsOut(&alice, &event)
			State_applyRuntimeEvent(&alice, &event)
			ClientTransportRuntimeEvent_deinit(&event)
			cacheTestPump(&alice)
			cache := State_serverDirectCache(&alice, DM_E2EE_TEST_SERVER)
			security = cache.conversations[0].security
		} else {
			dmTestApplyOwn(&alice, 720, old.clientMessageID, {}, oldEnvelope)
			cacheTestPump(&alice)
			security = dmTestEntry(&alice, DM_E2EE_TEST_BOB, 720).security
		}
		testing.expectf(
			t,
			security.protection == .Encrypted,
			"%s: expected the old message from the cache, got %v",
			way,
			security,
		)
		testing.expectf(t, !loads(&alice), "%s: expected no yes to the new key", way)
	}
}

@(test)
testDirectSendModeAndComposerAreDecidedByTheKeyState :: proc(t: ^testing.T) {
	cases := [?]struct {
		info:     E2EEPeerKeyInfo,
		fallback: bool,
		expected: DirectSendMode,
	} {
		{{state = .Unverified, canEncrypt = true}, false, .Encrypt},
		{{state = .Verified, canEncrypt = true}, true, .Encrypt},
		{{state = .Unknown, blockReason = .Pending}, true, .Queue},
		{{state = .Verified, blockReason = .Pending}, true, .Queue},
		{{state = .NotSetUp, blockReason = .NotSetUp}, false, .Blocked},
		{{state = .Outdated, blockReason = .Outdated}, false, .Blocked},
		{{state = .Outdated, blockReason = .Outdated}, true, .Plaintext},
		{{state = .KeyChanged, blockReason = .KeyChanged}, false, .Blocked},
		{{state = .NotProvided, blockReason = .NotProvided}, true, .Plaintext},
		{{state = .InvalidKey, blockReason = .InvalidKey}, true, .Plaintext},
	}
	for testCase in cases {
		mode := directSendMode(testCase.info, testCase.fallback)
		testing.expect(
			t,
			mode == testCase.expected,
			fmt.tprintf("expected %v for %v, got %v", testCase.expected, testCase.info, mode),
		)
		testing.expect(
			t,
			directFallbackAvailable(testCase.info) ==
			(!testCase.info.canEncrypt && testCase.info.blockReason != .Pending),
			"expected the switch only while encryption is not possible for a known reason",
		)
	}
	for reason in ([]E2EEKeyState{.NotSetUp, .KeyChanged, .NotProvided, .InvalidKey}) {
		info := E2EEPeerKeyInfo {
			state       = reason,
			blockReason = e2eeBlockReasonFor(reason),
		}
		text := directBlockedText(info, "dave")
		testing.expect(
			t,
			strings.contains(text, "dave") && strings.contains(text, "cannot be encrypted"),
			fmt.tprintf("expected a reason for %v, got %q", reason, text),
		)
	}
	free_all(context.temp_allocator)
}

// ── Sealed edits (#76 M2) ────────────────────────────────────────

// What State_editDirectMessage sent (owned copies, guarded by messageChangeSendBridgeTestMutex).
@(private = "file")
dmTestEditSends: [dynamic]common.ClientEditDirectMessagePayload

@(private = "file")
dmTestEditBridge :: proc(transport: ^ClientServerTransport, send: MessageChangeSend) -> bool {
	if transport.serverID != DM_E2EE_TEST_SERVER {
		return false
	}
	copied := send.directEdit
	copied.content = strings.clone(send.directEdit.content)
	copied.envelope = make([]u8, len(send.directEdit.envelope))
	copy(copied.envelope, send.directEdit.envelope)
	append(&dmTestEditSends, copied)
	testNoteChangeSigner(send)
	return true
}

// The server's ServerDirectMessageEdited to state: edit editID of messageID, sealed.
@(private = "file")
dmTestApplyEdit :: proc(
	state: ^State,
	senderID, recipientID, messageID, editID: int,
	clientMessageID: common.ClientMessageID,
	envelope: []u8,
) {
	sealed := make([]u8, len(envelope))
	copy(sealed, envelope)
	event := ClientTransportRuntimeEvent {
		kind = .MessageEdited,
		serverID = DM_E2EE_TEST_SERVER,
		editKind = .Direct,
		messageID = messageID,
		senderID = senderID,
		peerUserID = recipientID,
		editCount = editID,
		messageEdit = common.MessageEdit {
			id = editID,
			clientMessageId = clientMessageID,
			timestamp = strings.clone("t2"),
			content = strings.clone(""),
			sealed = sealed,
		},
	}
	testServerHandsOut(state, &event)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// An encrypted DM's edit is an envelope to both pinned keys naming the original; both sides
// open it, the preview follows it, and an edit sealed to another recipient key, signed by
// someone else, moved, replayed or shown as a new message fails.
@(test)
testDirectSealedEditsOpenWithThePinnedKeys :: proc(t: ^testing.T) {
	dmTestBegin(t)
	testHoldLock(t, &messageChangeSendBridgeTestMutex, proc() {
		messageChangeSendBridge = ClientServerTransport_sendMessageChange
		for &send in dmTestEditSends {
			common.ClientEditDirectMessagePayload_deinit(&send)
		}
		delete(dmTestEditSends)
		dmTestEditSends = nil
	})
	messageChangeSendBridge = dmTestEditBridge
	defer free_all(context.temp_allocator)
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	dmTestApplyKeys(&bob, aliceBundle[:])

	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello bob")
	assert(len(envelope) > 0, "expected the DM sealed")
	for state in ([]^State{&alice, &bob}) {
		dmTestApplyMessage(
			state,
			10,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			send.clientMessageID,
			envelope,
		)
	}
	assert(
		dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 10).security.protection == .Encrypted,
		"expected bob to open the DM",
	)

	failure := State_editDirectMessage(
		&alice,
		DM_E2EE_TEST_SERVER,
		DM_E2EE_TEST_BOB,
		10,
		"hello bob, edited",
	)
	assert(
		failure == "" && len(dmTestEditSends) == 1,
		fmt.tprintf("expected the edit sent, got %q", failure),
	)
	edit := dmTestEditSends[0]
	assert(
		edit.messageId == 10 &&
		edit.originalClientMessageId == send.clientMessageID &&
		edit.clientMessageId != send.clientMessageID &&
		len(edit.envelope) > 0 &&
		edit.content == "" &&
		edit.signature == {},
		"expected a sealed edit with no plaintext and no signature",
	)
	for state in ([]^State{&alice, &bob}) {
		dmTestApplyEdit(
			state,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			10,
			1,
			edit.clientMessageId,
			edit.envelope,
		)
	}
	entry := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 10)
	assert(
		entry.edit.status == .Verified && entry.edit.shownContent == "hello bob, edited",
		fmt.tprintf(
			"expected bob to open the edit, got %v %v",
			entry.edit.status,
			entry.edit.failure,
		),
	)
	assert(
		dmTestEntry(&alice, DM_E2EE_TEST_BOB, 10).edit.shownContent == "hello bob, edited",
		"expected alice to open her own edit",
	)
	cache := State_serverDirectCache(&bob, DM_E2EE_TEST_SERVER)
	preview := cache.conversations[ServerDirectCache_conversationIndex(cache^, DM_E2EE_TEST_ALICE)]
	assert(preview.lastContent == "hello bob, edited", "expected the preview to show the edit")

	// The same edit again under a new edit ID: a replay.
	dmTestApplyEdit(
		&bob,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		10,
		2,
		edit.clientMessageId,
		edit.envelope,
	)
	entry = dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 10)
	assert(
		entry.edit.failure == .Replayed && entry.edit.shownContent == "hello bob, edited",
		fmt.tprintf("expected a replay to fail, got %v", entry.edit.failure),
	)

	// An edit sealed to a recipient identity that is not bob's pin does not open.
	alicePrivate, _ := common.identityPrivateKeyFromHex(alice.config.private_key)
	alicePublic, _ := common.identityPublicKeyFromHex(alice.config.public_key)
	aliceKeys, _, _ := Config_encryptionKey(alice.config)
	defer common.EncryptionKeyPair_wipe(&aliceKeys)
	_, otherIdentity, _ := common.generateIdentityKeyPair()
	wrongID := common.ClientMessageID{0 = 9, 1 = 9}
	aliceKEM, _ := Config_kemEncapsulationKey(alice.config)
	bobKEM, _ := Config_kemEncapsulationKey(bob.config)
	buffer: [common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	n, sealErr := common.sealDirectMessage(
		common.DirectMessageAADFields {
			serverIdentityPublicKey = serverKey,
			senderUserID = DM_E2EE_TEST_ALICE,
			recipientUserID = DM_E2EE_TEST_BOB,
			senderIdentityPublicKey = alicePublic,
			recipientIdentityPublicKey = otherIdentity,
			clientMessageID = wrongID,
		},
		"to another key",
		{
			{DM_E2EE_TEST_ALICE, aliceKeys.publicKey, aliceKEM},
			{DM_E2EE_TEST_BOB, bobBundle[0].encryptionPublicKey, bobKEM},
		},
		alicePrivate,
		buffer[:],
		nil,
		send.clientMessageID,
	)
	assert(sealErr == .None, "expected the wrong-key edit to seal")
	dmTestApplyEdit(&bob, DM_E2EE_TEST_ALICE, DM_E2EE_TEST_BOB, 10, 3, wrongID, buffer[:n])
	entry = dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 10)
	assert(
		entry.edit.status == .Failed &&
		entry.edit.failure == .Sealed &&
		entry.edit.shownContent == "hello bob, edited",
		fmt.tprintf("expected the wrong recipient key to fail, got %v", entry.edit.failure),
	)

	// bob seals an "edit" of alice's message in her name: the signature is bob's.
	bobPrivate, _ := common.identityPrivateKeyFromHex(bob.config.private_key)
	bobPublic, _ := common.identityPublicKeyFromHex(bob.config.public_key)
	bobOwn, _, _ := Config_encryptionKey(bob.config)
	defer common.EncryptionKeyPair_wipe(&bobOwn)
	forgedID := common.ClientMessageID{0 = 7, 1 = 7}
	n, sealErr = common.sealDirectMessage(
		common.DirectMessageAADFields {
			serverIdentityPublicKey = serverKey,
			senderUserID = DM_E2EE_TEST_BOB,
			recipientUserID = DM_E2EE_TEST_ALICE,
			senderIdentityPublicKey = bobPublic,
			recipientIdentityPublicKey = alicePublic,
			clientMessageID = forgedID,
		},
		"not alice",
		{
			{DM_E2EE_TEST_BOB, bobOwn.publicKey, bobKEM},
			{DM_E2EE_TEST_ALICE, aliceKeys.publicKey, aliceKEM},
		},
		bobPrivate,
		buffer[:],
		nil,
		send.clientMessageID,
	)
	assert(sealErr == .None, "expected bob's edit to seal")
	dmTestApplyEdit(&alice, DM_E2EE_TEST_ALICE, DM_E2EE_TEST_BOB, 10, 4, forgedID, buffer[:n])
	mine := dmTestEntry(&alice, DM_E2EE_TEST_BOB, 10)
	assert(
		mine.edit.status == .Failed && mine.edit.shownContent == "hello bob, edited",
		fmt.tprintf("expected another signer's edit to fail, got %v", mine.edit.failure),
	)

	// alice's edit of a second message, moved onto the first, and its envelope shown as a
	// new message.
	second, secondEnvelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "second")
	dmTestApplyMessage(
		&bob,
		11,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		second.clientMessageID,
		secondEnvelope,
	)
	dmTestApplyMessage(
		&alice,
		11,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		second.clientMessageID,
		secondEnvelope,
	)
	failure = State_editDirectMessage(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, 11, "moved")
	assert(failure == "" && len(dmTestEditSends) == 2, "expected the second edit sent")
	moved := dmTestEditSends[1]
	dmTestApplyEdit(
		&bob,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		10,
		5,
		moved.clientMessageId,
		moved.envelope,
	)
	entry = dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 10)
	assert(
		entry.edit.failure == .Moved && entry.edit.shownContent == "hello bob, edited",
		fmt.tprintf("expected a moved edit to fail, got %v", entry.edit.failure),
	)
	dmTestApplyMessage(
		&bob,
		12,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		moved.clientMessageId,
		moved.envelope,
	)
	asMessage := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 12)
	assert(
		asMessage != nil &&
		asMessage.security.protection == .Failed &&
		asMessage.security.envelopeError == .BadPlaintext &&
		asMessage.content == "",
		"expected an edit's envelope shown as a message to fail",
	)
}

// #267: bob reports alice's encrypted direct message and her edit of it. The report holds the
// part of the envelope alice signed and the key of that one envelope; an admin who is neither
// of them opens it with alice's pin, and not under another recipient, key or sender.
@(test)
testDirectReportsOpenOneEnvelopeForAnAdmin :: proc(t: ^testing.T) {
	dmTestBegin(t)
	testHoldLock(t, &messageChangeSendBridgeTestMutex, proc() {
		messageChangeSendBridge = ClientServerTransport_sendMessageChange
		for &send in dmTestEditSends {
			common.ClientEditDirectMessagePayload_deinit(&send)
		}
		delete(dmTestEditSends)
		dmTestEditSends = nil
	})
	messageChangeSendBridge = dmTestEditBridge
	messageReportTestBegin(t, DM_E2EE_TEST_SERVER)
	defer free_all(context.temp_allocator)
	server := DM_E2EE_TEST_SERVER
	alice, bob, serverKey := dmTestPair()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
	bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
	dmTestApplyKeys(&alice, bobBundle[:])
	dmTestApplyKeys(&bob, aliceBundle[:])
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello bob")
	for state in ([]^State{&alice, &bob}) {
		dmTestApplyMessage(
			state,
			10,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			send.clientMessageID,
			envelope,
		)
	}
	assert(
		State_editDirectMessage(&alice, server, DM_E2EE_TEST_BOB, 10, "hello bob, edited") == "",
		"expected the edit sent",
	)
	edit := dmTestEditSends[0]
	dmTestApplyEdit(
		&bob,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		10,
		1,
		edit.clientMessageId,
		edit.envelope,
	)

	source, errorMessage := State_messageReportSource(
		&bob,
		server,
		.Direct,
		DM_E2EE_TEST_ALICE,
		10,
	)
	defer MessageReportSource_deinit(&source)
	assert(
		errorMessage == "" && len(source.versions) == 2,
		fmt.tprintf("expected both versions, got %q %d", errorMessage, len(source.versions)),
	)
	_, ownError := State_messageReportSource(&alice, server, .Direct, DM_E2EE_TEST_BOB, 10)
	assert(ownError == MESSAGE_REPORT_OWN_TEXT, "expected alice not to report her own message")
	reports: [2]common.ClientReportMessagePayload
	for version, index in source.versions {
		sendError := State_reportMessage(&bob, &source, version.clientMessageID, "")
		assert(sendError == "", sendError)
		reports[index] = messageReportTestLast(.ClientReportMessage).report
	}
	assert(
		reports[0].kind == .Direct &&
		reports[0].conversationId == DM_E2EE_TEST_ALICE &&
		len(reports[0].sealed) > 0 &&
		len(reports[0].sealed) < len(envelope) &&
		strings.contains(string(envelope), string(reports[0].sealed)) &&
		reports[0].messageKey != {} &&
		reports[0].messageKey != reports[1].messageKey,
		"expected the signed part of the envelope without its wraps, and a key for each version",
	)

	carol := dmTestState(serverKey, DM_E2EE_TEST_CAROL)
	defer State_deinit(&carol)
	account := ClientTransportRuntimeEvent {
		kind     = .AccountUpdated,
		serverID = server,
		isAdmin  = true,
		nickname = strings.clone("carol"),
	}
	State_applyRuntimeEvent(&carol, &account)
	ClientTransportRuntimeEvent_deinit(&account)
	dmTestApplyKeys(&carol, aliceBundle[:])
	bobIdentity := bobBundle[0].identityPublicKey
	entryOf :: proc(
		report: common.ClientReportMessagePayload,
		id: int,
		recipient: common.IdentityPublicKeyBytes,
	) -> common.MessageReportEntry {
		return messageReportTestEntry(
			report,
			id,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			recipient,
		)
	}
	otherKey := entryOf(reports[0], 3, bobIdentity)
	otherKey.messageKey = reports[1].messageKey
	otherRecipient := entryOf(reports[0], 4, aliceBundle[0].identityPublicKey)
	otherSide := entryOf(reports[0], 5, bobIdentity)
	otherSide.recipientId = DM_E2EE_TEST_CAROL
	messageReportTestPage(
		&carol,
		server,
		otherSide,
		otherRecipient,
		otherKey,
		entryOf(reports[1], 2, bobIdentity),
		entryOf(reports[0], 1, bobIdentity),
		openCount = 5,
	)
	expected := [?]struct {
		verdict: common.MessageReportVerdict,
		text:    string,
	} {
		{.Verified, "hello bob"},
		{.Verified, "hello bob, edited"},
		{.WrongKey, ""},
		{.NotSigned, ""},
		{.NotSigned, ""},
	}
	for want, index in expected {
		row, _ := State_messageReportRow(&carol, server, index + 1)
		assert(
			row.verdict == want.verdict && row.text == want.text,
			fmt.tprintf("report %d: expected %v, got %v %q", index + 1, want, row.verdict, row.text),
		)
	}
	view := buildMessageReportsView(&carol, server)
	assert(
		view.rows[4].place == "Direct message" &&
		len(view.rows[4].deleteMessage.label) == 0 &&
		view.rows[4].close.enabled,
		fmt.tprintf("expected no delete for a direct message, got %v", view.rows[4]),
	)
}

// #197: the text of encrypted direct messages from the draft to the end of the cache that shows
// it: sent, queued, opened, previewed, edited in the list and evicted with the state.
@(test)
testDirectMessageTextIsWipedAtTheEndOfItsLife :: proc(t: ^testing.T) {
	dmTestBegin(t)
	marker := "for bob's eyes only"
	text := strings.repeat("for bob's eyes only. ", 100)
	defer delete(text)
	// #136: its file's name, path and key too, while it waits in the queue and after.
	fileName := "party plans for bob.txt"
	// Not on the stack: what the stubs recorded is given back through it after the test has ended.
	@(static) fileKey: common.AttachmentFileKey
	@(static) secrets: [3]string
	@(static) recorder: SecretFreeRecorder
	for &b, index in fileKey {
		b = u8(0x81 + index)
	}
	secrets = {marker, fileName, string(fileKey[:])}
	recorder = {
		backing = context.allocator,
		secrets = secrets[:],
	}
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		defer free_all(context.temp_allocator)
		alice, bob, _ := dmTestPair()
		files: [2]common.AttachmentBlobID
		for &file, index in files {
			file = dmTestUpload(&alice, DM_E2EE_TEST_BOB, u8(0x51 + index), fileName)
			State_findUploadedAttachment(&alice, DM_E2EE_TEST_SERVER, file).key = fileKey
		}
		aliceBundle := [1]common.UserKeyBundle{dmTestBundle(&alice, DM_E2EE_TEST_ALICE)}
		bobBundle := [1]common.UserKeyBundle{dmTestBundle(&bob, DM_E2EE_TEST_BOB)}
		dmTestApplyKeys(&bob, aliceBundle[:])
		// The first message waits for bob's key, the second goes out at once.
		dmTestSend(&alice, DM_E2EE_TEST_BOB, text, files[0])
		assert(
			len(testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).queued) == 1,
			"expected the first message queued",
		)
		dmTestApplyKeys(&alice, bobBundle[:])
		send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, text, files[1])
		assert(len(envelope) > 0, "expected the message to go out as an envelope")
		// The first one is refused and back in the draft, its file among the chips.
		assert(len(alice.sentMessages) == 2, "expected both messages in flight")
		sentTestRefuse(
			&alice,
			DM_E2EE_TEST_SERVER,
			common.DIRECT_MESSAGE_RESTRICTED_MESSAGE,
			alice.sentMessages[0].clientMessageID,
		)
		refs := []common.AttachmentRef{directMessageSendBridgeTestSend.attachments[0]}
		for state, index in ([]^State{&alice, &bob}) {
			// The copy under another ID is a replay, whose text is dropped at once.
			for id in ([]int{100, 101}) {
				dmTestApplyMessage(
					state,
					id,
					DM_E2EE_TEST_ALICE,
					DM_E2EE_TEST_BOB,
					send.clientMessageID,
					envelope,
					attachments = refs,
				)
			}
			peer := index == 0 ? DM_E2EE_TEST_BOB : DM_E2EE_TEST_ALICE
			entry := dmTestEntry(state, peer, 100)
			assert(
				entry != nil &&
				strings.contains(entry.content, marker) &&
				len(entry.files) == 1 &&
				entry.files[0].name == fileName &&
				entry.files[0].key == fileKey,
				"expected the message opened with its file",
			)
		}
		State_deinit(&alice)
		State_deinit(&bob)
	}
	secretFreeRecorderExpectWiped(recorder, "two clients with an encrypted conversation")
}

// ── Refused seals (protocol 49, seal_refused.odin) ───────────────

// alice and bob, each with the other's bundle loaded.
@(private = "file")
dmTestPairWithKeys :: proc() -> (alice, bob: State) {
	alice, bob, _ = dmTestPair()
	dmTestApplyBundle(&alice, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
	dmTestApplyBundle(&bob, dmTestBundle(&alice, DM_E2EE_TEST_ALICE))
	clear(&dmTestFetches)
	dmTestPublishes = 0
	return
}

@(private = "file")
dmTestApplyBundle :: proc(state: ^State, bundle: common.UserKeyBundle) {
	bundles := [1]common.UserKeyBundle{bundle}
	dmTestApplyKeys(state, bundles[:])
}

// The server's ServerSealRefused of the message or edit id.
@(private = "file")
dmTestRefuseSeal :: proc(state: ^State, id: common.ClientMessageID, userIDs: ..int) {
	testApplySealRefused(state, DM_E2EE_TEST_SERVER, {clientMessageId = id}, ..userIDs)
}

// The envelope that went out last (temp allocator).
@(private = "file")
dmTestLastEnvelope :: proc() -> []u8 {
	envelope := make([]u8, len(directMessageSendBridgeTestEnvelope), context.temp_allocator)
	copy(envelope, directMessageSendBridgeTestEnvelope[:])
	return envelope
}

// bob made another key while alice's message was on its way. The server refuses it, alice fetches
// his bundle and seals the same message, with the same ID, to the key it names. Nobody sees any
// of it but in the queue, and bob opens what arrives.
@(test)
testRefusedSealGoesOutAgainToTheNewKey :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	oldKeyID := testOwnEncryptionKeyID(&bob)
	file := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x41, "plan.txt")
	send, stale, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "to bob", file)
	assert(
		testEnvelopeKeyIDFor(stale, DM_E2EE_TEST_BOB) == oldKeyID &&
		testEnvelopeKeyIDFor(stale, DM_E2EE_TEST_ALICE) == testOwnEncryptionKeyID(&alice),
		"expected both wraps named after the keys they are for",
	)

	testMoveEncryptionKey(&bob)
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_BOB)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(alice.sentMessages) == 0 &&
		len(conversation.queued) == 1 &&
		conversation.queued[0].content == "to bob" &&
		len(conversation.queued[0].files) == 1 &&
		conversation.queued[0].clientMessageID == send.clientMessageID &&
		conversation.queued[0].seals == 1 &&
		len(conversation.draft) == 0,
		fmt.tprintf("expected the message queued under its ID, got %v", conversation.queued),
	)
	assert(
		directMessageSendBridgeTestCount == 1 &&
		len(dmTestFetches) == 1 &&
		dmTestFetches[0] == DM_E2EE_TEST_BOB &&
		dmTestPublishes == 0,
		fmt.tprintf("expected one fetch of bob's bundle and no send, got %v", dmTestFetches),
	)
	info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		!info.canEncrypt && info.blockReason == .Pending,
		fmt.tprintf("expected nothing sealed to the refused key meanwhile, got %v", info),
	)
	// The refusal again (it is not in flight any more) changes nothing.
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_BOB)
	conversation = testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(conversation.queued) == 1 && len(dmTestFetches) == 1,
		"expected a repeated refusal ignored",
	)

	dmTestApplyBundle(&alice, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
	assert(
		directMessageSendBridgeTestCount == 2 &&
		directMessageSendBridgeTestSend.clientMessageID == send.clientMessageID &&
		len(directMessageSendBridgeTestSend.attachments) == 1 &&
		directMessageSendBridgeTestSend.attachments[0].blobId == file,
		"expected the same message with its file sent again",
	)
	envelope := dmTestLastEnvelope()
	assert(
		testEnvelopeKeyIDFor(envelope, DM_E2EE_TEST_BOB) == testOwnEncryptionKeyID(&bob) &&
		testOwnEncryptionKeyID(&bob) != oldKeyID,
		"expected bob's wrap named after his new key",
	)
	conversation = testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(
		len(conversation.queued) == 0 &&
		len(alice.sentMessages) == 1 &&
		alice.sentMessages[0].seals == 2,
		"expected it in flight for the second time",
	)
	dmTestExpectOpens(
		&bob,
		500,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		directMessageSendBridgeTestSend,
		envelope,
		"to bob",
	)
	dmTestApplyMessage(
		&alice,
		500,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	assert(len(alice.sentMessages) == 0, "expected the echo to end its flight")
}

// A server that refuses a message whatever it is sealed to: the bundle it hands out is the pinned
// one, even when it was signed again, so the client tries again without asking twice for one
// refusal. After three tries the message is back in the draft with its file and the user is told.
@(test)
testRefusedSealGivesUpAfterThreeTries :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	file := dmTestUpload(&alice, DM_E2EE_TEST_BOB, 0x42, "plan.txt")
	send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "never taken", file)
	keyID := testOwnEncryptionKeyID(&bob)
	for try in 1 ..< common.SEAL_TRIES_MAX {
		dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_BOB)
		assert(
			len(dmTestFetches) == try && directMessageSendBridgeTestCount == try,
			fmt.tprintf("expected one fetch per refusal, got %v", dmTestFetches),
		)
		testSignEncryptionKeyAgain(&bob, bob.config.encryption_key_created_at)
		dmTestApplyBundle(&alice, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
		assert(
			directMessageSendBridgeTestCount == try + 1 &&
			directMessageSendBridgeTestSend.clientMessageID == send.clientMessageID &&
			testEnvelopeKeyIDFor(dmTestLastEnvelope(), DM_E2EE_TEST_BOB) == keyID &&
			len(dmTestFetches) == try,
			fmt.tprintf("expected try %d sealed to the same key", try + 1),
		)
		info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
		assert(
			info.state == .Unverified && info.canEncrypt,
			fmt.tprintf("expected a key signed again to be the same, got %v", info.state),
		)
	}
	testSetDraft(&testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).draft, "typing")
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_BOB)
	conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	chips := State_composerFiles(&alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_BOB)
	assert(
		string(conversation.draft[:]) == "never taken\ntyping" &&
		len(conversation.queued) == 0 &&
		len(alice.sentMessages) == 0 &&
		len(chips) == 1 &&
		chips[0].name == "plan.txt",
		fmt.tprintf("expected the message back with its file, got %q", conversation.draft),
	)
	assert(
		strings.contains(alice.chat_status_message, "the encryption keys kept changing"),
		fmt.tprintf("expected the user told, got %q", alice.chat_status_message),
	)
	// Its key is asked for once more, for the next message, and nothing goes out by itself.
	assert(len(dmTestFetches) == common.SEAL_TRIES_MAX, "expected the key asked for again")
	dmTestApplyBundle(&alice, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
	assert(
		directMessageSendBridgeTestCount == common.SEAL_TRIES_MAX,
		"expected no fourth try of its own",
	)
	next, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "a new one")
	assert(
		len(envelope) > 0 &&
		next.clientMessageID != send.clientMessageID &&
		alice.sentMessages[0].seals == 1,
		"expected a new message to start over",
	)
}

// What the fetch after a refusal answers decides by the rules every message follows: a bundle
// under another identity, one that does not verify and none at all all give the message back,
// and it is never sealed to that key nor sent as plaintext.
@(test)
testRefusedSealNeverGoesToAKeyThatFailsItsChecks :: proc(t: ^testing.T) {
	Answer :: enum {
		OtherIdentity,
		BadSignature,
		NoBundle,
		OlderKey,
	}
	dmTestBegin(t)
	for answer in Answer {
		defer directMessageSendBridgeTestReset()
		defer free_all(context.temp_allocator)
		alice, bob := dmTestPairWithKeys()
		defer State_deinit(&alice)
		defer State_deinit(&bob)
		send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "only for bob")
		dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_BOB)
		switch answer {
		case .OtherIdentity:
			mallory := dmTestState(alice.e2ee[0].store.serverPublicKey, DM_E2EE_TEST_BOB)
			defer State_deinit(&mallory)
			testMoveEncryptionKey(&mallory)
			dmTestApplyBundle(&alice, dmTestBundle(&mallory, DM_E2EE_TEST_BOB))
		case .BadSignature:
			testMoveEncryptionKey(&bob)
			bundle := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
			bundle.signature[0] ~= 0x01
			dmTestApplyBundle(&alice, bundle)
		case .NoBundle:
			missing := [1]int{DM_E2EE_TEST_BOB}
			dmTestApplyKeys(&alice, nil, missing[:])
		case .OlderKey:
			pinned := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
			testMoveEncryptionKey(&bob)
			older := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
			older.createdAt = pinned.createdAt
			dmTestApplyBundle(&alice, older)
		}
		conversation := testDirectCache(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
		assert(
			directMessageSendBridgeTestCount == 1 &&
			len(conversation.queued) == 0 &&
			string(conversation.draft[:]) == "only for bob" &&
			len(alice.chat_status_message) > 0,
			fmt.tprintf(
				"expected the message back after %v, got %d sends, %q, %q",
				answer,
				directMessageSendBridgeTestCount,
				conversation.draft,
				alice.chat_status_message,
			),
		)
	}
}

// The refusal names this account: the server holds another bundle than this profile's (another
// profile of the account published one). Ours is published again and the message goes out
// behind it at once. Named with the peer, the message waits for the peer's bundle too.
@(test)
testRefusedSealForOurOwnKeyPublishesItAgain :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "mine too")
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_ALICE)
	assert(
		dmTestPublishes == 1 &&
		len(dmTestFetches) == 0 &&
		directMessageSendBridgeTestCount == 2 &&
		directMessageSendBridgeTestSend.clientMessageID == send.clientMessageID,
		fmt.tprintf(
			"expected the bundle published and the message sent, got %d and %d",
			dmTestPublishes,
			directMessageSendBridgeTestCount,
		),
	)
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_ALICE, DM_E2EE_TEST_BOB)
	assert(
		dmTestPublishes == 2 &&
		len(dmTestFetches) == 1 &&
		directMessageSendBridgeTestCount == 2,
		"expected the message to wait for bob's bundle as well",
	)
	dmTestApplyBundle(&alice, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
	assert(directMessageSendBridgeTestCount == 3, "expected the third and last try")
}

// Refused messages go out again in their order and in front of what was typed after them, and a
// lost connection keeps them: they were never stored.
@(test)
testRefusedSealsKeepTheirOrderAndOutliveTheConnection :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	first, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "one")
	second, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "two")
	testMoveEncryptionKey(&bob)
	dmTestRefuseSeal(&alice, first.clientMessageID, DM_E2EE_TEST_BOB)
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "three")
	dmTestRefuseSeal(&alice, second.clientMessageID, DM_E2EE_TEST_BOB)
	expectQueue :: proc(alice: ^State, loc := #caller_location) {
		queued := testDirectCache(alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB).queued
		assert(
			len(queued) == 3 &&
			queued[0].content == "one" &&
			queued[1].content == "two" &&
			queued[2].content == "three",
			fmt.tprintf("expected one, two, three queued, got %v", queued),
			loc,
		)
	}
	expectQueue(&alice)
	assert(
		len(dmTestFetches) == 1 && directMessageSendBridgeTestCount == 2,
		fmt.tprintf("expected one fetch for both refusals, got %v", dmTestFetches),
	)

	testApplyDisconnected(&alice, DM_E2EE_TEST_SERVER)
	expectQueue(&alice)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	clear(&dmTestFetches)
	bundle := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyDigest(&alice, bundle)
	assert(
		directMessageSendBridgeTestCount == 2 && len(dmTestFetches) == 1,
		"expected nothing sealed before bob's new bundle",
	)
	dmTestApplyBundle(&alice, bundle)
	assert(
		directMessageSendBridgeTestCount == 5 &&
		len(alice.sentMessages) == 3 &&
		alice.sentMessages[0].clientMessageID == first.clientMessageID &&
		alice.sentMessages[0].seals == 2 &&
		alice.sentMessages[1].clientMessageID == second.clientMessageID &&
		alice.sentMessages[2].content == "three" &&
		alice.sentMessages[2].seals == 1,
		fmt.tprintf("expected all three sent in order, got %v", alice.sentMessages),
	)
}

// A refusal fetches the bundle at once, also while the digest a sign-in asks for is still on its
// way: that digest may be older than the refusal.
@(test)
testRefusedSealFetchesTheBundleWhileTheDigestIsOnItsWay :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	testApplyDisconnected(&alice, DM_E2EE_TEST_SERVER)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	// The bundle comes before the digest, so the message goes out.
	pin, _ := KeyStore_pin(&alice.e2ee[0].store, DM_E2EE_TEST_BOB)
	assert(pin.bundles[0].kemKey != nil, "expected bob's key kept from the last session")
	user := ServerE2EEState_user(&alice.e2ee[0], DM_E2EE_TEST_BOB)
	user.status = .Matches
	assert(user.digestFetching, "expected the digest on its way")
	clear(&dmTestFetches)
	send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "quick")
	assert(
		directMessageSendBridgeTestCount == 1 && len(dmTestFetches) == 0,
		"expected the message sent",
	)
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_BOB)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected bob's bundle fetched at once, got %v", dmTestFetches),
	)
}

// A refusal of something this session does not wait for (a stranger's ID, another server, a signed
// message without a seal) changes nothing.
@(test)
testUnknownSealRefusalsChangeNothing :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	send, _, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "on its way")
	missing := [1]int{DM_E2EE_TEST_CAROL}
	dmTestApplyKeys(&alice, nil, missing[:])
	State_setDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL, true)
	State_confirmDirectFallback(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_CAROL)
	signed, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_CAROL, "in the open")
	assert(
		len(envelope) == 0 && common.clientMessageIDIsSet(signed.clientMessageID),
		"expected a signed message without a seal",
	)
	clear(&dmTestFetches)

	dmTestRefuseSeal(&alice, {9 = 9}, DM_E2EE_TEST_BOB)
	dmTestRefuseSeal(&alice, signed.clientMessageID, DM_E2EE_TEST_CAROL)
	testApplySealRefused(
		&alice,
		DM_E2EE_TEST_SERVER + 1,
		{clientMessageId = send.clientMessageID},
		DM_E2EE_TEST_BOB,
	)
	assert(
		len(alice.sentMessages) == 2 &&
		alice.sentMessages[0].content == "on its way" &&
		len(dmTestFetches) == 0 &&
		dmTestPublishes == 0 &&
		directMessageSendBridgeTestCount == 2,
		fmt.tprintf(
			"expected nothing changed, got %v, fetches %v, publishes %d, sends %d",
			alice.sentMessages,
			dmTestFetches,
			dmTestPublishes,
			directMessageSendBridgeTestCount,
		),
	)
	info := State_e2eePeerKeyInfo(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB)
	assert(info.canEncrypt, "expected bob's key still trusted")

	// Accounts the message was not sealed to are not fetched; the peer's key is.
	dmTestRefuseSeal(&alice, send.clientMessageID, DM_E2EE_TEST_CAROL)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == DM_E2EE_TEST_BOB,
		fmt.tprintf("expected only the peer fetched, got %v", dmTestFetches),
	)
}

// Edits of an encrypted direct message are refused and sealed again in the same way: the edit
// keeps its ID, waits for the key, outlives the connection, and after three tries its text is
// back in the edit bar.
@(test)
testRefusedEditsGoOutAgainOrComeBack :: proc(t: ^testing.T) {
	dmTestBegin(t)
	testHoldLock(t, &messageChangeSendBridgeTestMutex, proc() {
		messageChangeSendBridge = ClientServerTransport_sendMessageChange
		for &send in dmTestEditSends {
			common.ClientEditDirectMessagePayload_deinit(&send)
		}
		delete(dmTestEditSends)
		dmTestEditSends = nil
	})
	messageChangeSendBridge = dmTestEditBridge
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "hello bob")
	for state in ([]^State{&alice, &bob}) {
		dmTestApplyMessage(
			state,
			10,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			send.clientMessageID,
			envelope,
		)
	}
	editNow :: proc(alice: ^State, text: string, loc := #caller_location) {
		failure := State_editDirectMessage(alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_BOB, 10, text)
		assert(failure == "", fmt.tprintf("expected the edit sent, got %q", failure), loc)
	}
	editNow(&alice, "hello again")
	assert(
		len(dmTestEditSends) == 1 && len(alice.directEditsSent) == 1,
		"expected the edit in flight",
	)
	editID := dmTestEditSends[0].clientMessageId

	// Refused, with the connection lost before bob's bundle came: it goes out in the next one.
	testMoveEncryptionKey(&bob)
	dmTestRefuseSeal(&alice, editID, DM_E2EE_TEST_BOB)
	assert(
		len(alice.directEditsSent) == 1 &&
		alice.directEditsSent[0].waitsForKey &&
		len(dmTestEditSends) == 1 &&
		len(dmTestFetches) == 1,
		"expected the edit to wait for bob's bundle",
	)
	// A second refusal of what already waits changes nothing.
	dmTestRefuseSeal(&alice, editID, DM_E2EE_TEST_ALICE)
	assert(
		dmTestPublishes == 0 && len(dmTestEditSends) == 1 && len(dmTestFetches) == 1,
		"expected a refusal of a waiting edit ignored",
	)
	testApplyDisconnected(&alice, DM_E2EE_TEST_SERVER)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	bundle := dmTestBundle(&bob, DM_E2EE_TEST_BOB)
	dmTestApplyDigest(&alice, bundle)
	assert(len(dmTestEditSends) == 1, "expected the edit to wait for the bundle")
	dmTestApplyBundle(&alice, bundle)
	assert(
		len(dmTestEditSends) == 2 &&
		dmTestEditSends[1].clientMessageId == editID &&
		dmTestEditSends[1].originalClientMessageId == send.clientMessageID &&
		dmTestEditSends[1].messageId == 10 &&
		testEnvelopeKeyIDFor(dmTestEditSends[1].envelope, DM_E2EE_TEST_BOB) ==
			testOwnEncryptionKeyID(&bob),
		"expected the same edit sealed to bob's new key",
	)
	for state in ([]^State{&alice, &bob}) {
		dmTestApplyEdit(
			state,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			10,
			1,
			editID,
			dmTestEditSends[1].envelope,
		)
	}
	assert(
		dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 10).edit.shownContent == "hello again" &&
		len(alice.directEditsSent) == 0,
		"expected bob to open the edit and the echo to end its flight",
	)

	// Only this account's own key was outdated: it is published and the edit goes out behind it.
	editNow(&alice, "mine too")
	ownID := dmTestEditSends[2].clientMessageId
	fetches := len(dmTestFetches)
	dmTestPublishes = 0
	dmTestRefuseSeal(&alice, ownID, DM_E2EE_TEST_ALICE)
	assert(
		dmTestPublishes == 1 &&
		len(dmTestFetches) == fetches &&
		len(dmTestEditSends) == 4 &&
		dmTestEditSends[3].clientMessageId == ownID,
		fmt.tprintf("expected the edit sent again at once, got %d", len(dmTestEditSends)),
	)
	dmTestApplyEdit(
		&alice,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		10,
		2,
		ownID,
		dmTestEditSends[3].envelope,
	)

	// Three refusals: the edit bar opens again with the text.
	editNow(&alice, "never taken")
	refusedID := dmTestEditSends[4].clientMessageId
	for try in 1 ..= common.SEAL_TRIES_MAX {
		assert(
			len(dmTestEditSends) == 4 + try &&
			dmTestEditSends[3 + try].clientMessageId == refusedID,
			fmt.tprintf("expected try %d of the edit, got %d", try, len(dmTestEditSends) - 4),
		)
		dmTestRefuseSeal(&alice, refusedID, DM_E2EE_TEST_BOB)
		dmTestApplyBundle(&alice, dmTestBundle(&bob, DM_E2EE_TEST_BOB))
	}
	assert(
		len(dmTestEditSends) == 4 + common.SEAL_TRIES_MAX && len(alice.directEditsSent) == 0,
		"expected no fourth try",
	)
	editor := &alice.messageEditComposer
	assert(
		editor.active &&
		editor.messageID == 10 &&
		string(editor.text[:]) == "never taken" &&
		editor.status == DIRECT_EDIT_SEAL_GIVEN_UP_TEXT &&
		editor.statusError &&
		alice.chat_status_message == DIRECT_EDIT_SEAL_GIVEN_UP_TEXT,
		fmt.tprintf("expected the text back in the edit bar, got %v", editor),
	)

	// With another edit open, a given up one leaves it alone.
	testSetDraft(&editor.text, "still typing")
	editNow(&alice, "no key at all")
	last := dmTestEditSends[len(dmTestEditSends) - 1].clientMessageId
	dmTestRefuseSeal(&alice, last, DM_E2EE_TEST_BOB)
	missing := [1]int{DM_E2EE_TEST_BOB}
	dmTestApplyKeys(&alice, nil, missing[:])
	assert(
		string(alice.messageEditComposer.text[:]) == "still typing" &&
		len(alice.directEditsSent) == 0 &&
		alice.chat_status_message != DIRECT_EDIT_SEAL_GIVEN_UP_TEXT &&
		len(alice.chat_status_message) > 0,
		fmt.tprintf("expected the open edit kept, got %q", alice.messageEditComposer.text),
	)
}

// An edit in flight is forgotten when the server refuses it for another reason, when its message is
// deleted and when the connection ends; one that waits for a key is not touched by the first.
@(test)
testEditsInFlightEndWithTheirMessage :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	note :: proc(alice: ^State, messageID: int, fill: u8) -> common.ClientMessageID {
		id := common.ClientMessageID{0 = fill}
		State_noteDirectEdit(
			alice,
			DM_E2EE_TEST_SERVER,
			DM_E2EE_TEST_BOB,
			messageID,
			{0 = 0xEE},
			id,
			"edited",
			1,
		)
		return id
	}
	note(&alice, 10, 1)
	note(&alice, 11, 2)
	State_directEditProtocolError(
		&alice,
		DM_E2EE_TEST_SERVER,
		common.messageRefusal(common.MESSAGE_NOT_FOUND_MESSAGE, 10, context.temp_allocator),
	)
	assert(
		len(alice.directEditsSent) == 1 && alice.directEditsSent[0].messageID == 11,
		fmt.tprintf("expected the refused edit forgotten, got %v", alice.directEditsSent),
	)
	waiting := note(&alice, 10, 3)
	dmTestRefuseSeal(&alice, waiting, DM_E2EE_TEST_BOB)
	State_directEditProtocolError(
		&alice,
		DM_E2EE_TEST_SERVER,
		common.messageRefusal(common.MESSAGE_NOT_FOUND_MESSAGE, 10, context.temp_allocator),
	)
	assert(len(alice.directEditsSent) == 2, "expected the waiting edit kept")
	State_directEditsReset(&alice, DM_E2EE_TEST_SERVER, false)
	assert(
		len(alice.directEditsSent) == 1 && alice.directEditsSent[0].editID == waiting,
		"expected only the waiting edit to outlive the connection",
	)
	State_directEditsMessageDeleted(&alice, DM_E2EE_TEST_SERVER, 10)
	assert(len(alice.directEditsSent) == 0, "expected nothing left of a deleted message")
	dmTestRefuseSeal(&alice, note(&alice, 10, 4), DM_E2EE_TEST_BOB)
	State_directEditsReset(&alice, DM_E2EE_TEST_SERVER, true)
	assert(len(alice.directEditsSent) == 0, "expected nothing left of a removed server")
}

// ENCRYPTION_KEY_RATE_MESSAGE: the bundle goes out again after a minute, once, and nothing else
// that waits for an answer is given up.
@(test)
testRefusedPublishGoesOutAgainAfterAMinute :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	alice.e2eeNowOverrideMS = 1_000_000
	dmTestSend(&alice, DM_E2EE_TEST_BOB, "in flight")
	sentTestRefuse(&alice, DM_E2EE_TEST_SERVER, common.ENCRYPTION_KEY_RATE_MESSAGE)
	assert(
		len(alice.sentMessages) == 1 && alice.chat_status_message == "",
		fmt.tprintf("expected nothing else concerned, got %q", alice.chat_status_message),
	)
	alice.e2eeNowOverrideMS += common.ENCRYPTION_KEY_RETRY_SECONDS * 1000 - 1
	State_e2eeTick(&alice)
	assert(dmTestPublishes == 0, "expected no publish before the minute is over")
	alice.e2eeNowOverrideMS += 1
	State_e2eeTick(&alice)
	State_e2eeTick(&alice)
	assert(
		dmTestPublishes == 1,
		fmt.tprintf("expected one publish after it, got %d", dmTestPublishes),
	)
	// A reconnect publishes anyway: nothing is left to do later.
	sentTestRefuse(&alice, DM_E2EE_TEST_SERVER, common.ENCRYPTION_KEY_RATE_MESSAGE)
	testApplyConnectedAs(&alice, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, false)
	dmTestPublishes = 0
	alice.e2eeNowOverrideMS += common.ENCRYPTION_KEY_RETRY_SECONDS * 1000
	State_e2eeTick(&alice)
	assert(dmTestPublishes == 0, "expected no second publish in the new session")
}

// A message sealed to a key this profile does not have says so and is not hidden: its sender's
// signature verified. Envelopes from before protocol 49 open as before.
@(test)
testStoredEnvelopesOpenAndUnknownKeysAreNamed :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "to a lost key")
	for version in ([]u8{common.SEALED_ENVELOPE_VERSION, common.SEALED_ENVELOPE_V2_VERSION}) {
		id := common.ClientMessageID{0 = version, 1 = 1}
		text := fmt.tprintf("stored as version %d", version)
		stored := testStoredDirectEnvelope(
			&alice,
			DM_E2EE_TEST_ALICE,
			&bob,
			DM_E2EE_TEST_BOB,
			id,
			text,
			version,
		)
		assert(stored[0] == version, "expected an envelope of the older version")
		dmTestExpectOpens(
			&bob,
			600 + int(version),
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			{clientMessageID = id},
			stored,
			text,
		)
	}

	// One of version 3 from before protocol 54 comes whole, and says which key it was sealed to. Of
	// a newer one the server hands out only the wrap for the reader's key, and here there is none.
	wholeID := common.ClientMessageID{0 = common.SEALED_ENVELOPE_V3_VERSION, 1 = 1}
	whole := testStoredDirectEnvelope(
		&alice,
		DM_E2EE_TEST_ALICE,
		&bob,
		DM_E2EE_TEST_BOB,
		wholeID,
		"whole",
		common.SEALED_ENVELOPE_V3_VERSION,
	)
	testMoveEncryptionKey(&bob)
	for message, index in ([?]struct {
			id:       common.ClientMessageID,
			envelope: []u8,
			err:      common.E2EEError,
			text:     string,
		} {
			{wholeID, whole, .UnknownWrapKey, DIRECT_UNKNOWN_KEY_TEXT},
			{send.clientMessageID, envelope, .NoWrapForRecipient, DIRECT_NOT_FOR_DEVICE_TEXT},
		}) {
		dmTestApplyMessage(
			&bob,
			610 + index,
			DM_E2EE_TEST_ALICE,
			DM_E2EE_TEST_BOB,
			message.id,
			message.envelope,
		)
		entry := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 610 + index)
		text, placeholder := directMessageText(entry^)
		assert(
			entry.security.protection == .Failed &&
			entry.security.envelopeError == message.err &&
			directMessageShown(entry.security) &&
			text == message.text &&
			placeholder,
			fmt.tprintf("expected %v for the message to another key, got %v", message.err, entry),
		)
	}
}

// An envelope whose signed commitment is not its key's: refused before the body is opened, shown
// as undecryptable (the sender signed it), and never as text.
@(test)
testDirectEnvelopeWithAnotherCommitmentIsRefused :: proc(t: ^testing.T) {
	dmTestBegin(t)
	defer free_all(context.temp_allocator)
	alice, bob := dmTestPairWithKeys()
	defer State_deinit(&alice)
	defer State_deinit(&bob)
	send, envelope, _ := dmTestSend(&alice, DM_E2EE_TEST_BOB, "one text")
	alicePublic, _ := common.identityPublicKeyFromHex(alice.config.public_key)
	bobPublic, _ := common.identityPublicKeyFromHex(bob.config.public_key)
	aad := common.makeDirectMessageAAD(
		{
			serverIdentityPublicKey = alice.e2ee[0].store.serverPublicKey,
			senderUserID = DM_E2EE_TEST_ALICE,
			recipientUserID = DM_E2EE_TEST_BOB,
			senderIdentityPublicKey = alicePublic,
			recipientIdentityPublicKey = bobPublic,
			clientMessageID = send.clientMessageID,
		},
	)
	testResignEnvelopeWithCommitment(&alice, envelope, aad[:], byDevice = true)
	dmTestApplyMessage(
		&bob,
		620,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		send.clientMessageID,
		envelope,
	)
	entry := dmTestEntry(&bob, DM_E2EE_TEST_ALICE, 620)
	text, placeholder := directMessageText(entry^)
	assert(
		entry.security.protection == .Failed &&
		entry.security.envelopeError == .BadKeyCommitment &&
		entry.content == "" &&
		text == DIRECT_UNDECRYPTABLE_TEXT &&
		placeholder,
		fmt.tprintf("expected the commitment to refuse it, got %v", entry),
	)
}
