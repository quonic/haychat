package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// Direct messages between accounts with several computers (#86 MD3, protocol 54,
// message_devices.odin and own_devices.odin): whom a message is sealed for, whose signature its
// reader accepts, and what is said of a device that was removed. The profiles are whole clients;
// the test is the server between them. Rooms are in room_chains_test.odin and
// signed_messages_test.odin, the cache in message_cache_state_test.odin.

@(private = "file")
SERVER :: DM_E2EE_TEST_SERVER
@(private = "file")
ALICE :: DM_E2EE_TEST_ALICE
@(private = "file")
BOB :: DM_E2EE_TEST_BOB

// What the profiles sent beside messages. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
fetches: [dynamic]int
@(private = "file")
listFetches: [dynamic]common.DeviceListName
@(private = "file")
uploads: [dynamic]common.DeviceListName
@(private = "file")
published: [dynamic]common.DeviceKeyBundle
// Guarded by messageChangeSendBridgeTestMutex.
@(private = "file")
changes: [dynamic]MessageChangeSend

// Alice has a desktop, whose key is the account key, and a laptop with a key of its own. Bob has
// one computer. known: everyone has everyone's keys and lists.
@(private = "file")
Net :: struct {
	serverKey:            common.IdentityPublicKeyBytes,
	account:              TestDeviceAccount,
	laptopDevice:         TestDevice,
	both:                 []u8, // Alice's list with the two
	desktop, laptop, bob: State,
}

@(private = "file")
netBegin :: proc(t: ^testing.T, net: ^Net, known := true) {
	dmTestBegin(t)
	testing.cleanup(t, proc(_: rawptr) {
			delete(fetches)
			delete(listFetches)
			delete(uploads)
			delete(published)
			fetches, listFetches, uploads, published = nil, nil, nil, nil
			e2eeStoreListsBridge = ClientServerTransport_storeDeviceLists
		}, nil)
	testHoldLock(t, &messageChangeSendBridgeTestMutex, proc() {
		messageChangeSendBridge = ClientServerTransport_sendMessageChange
		for &change in changes {
			delete(change.directEdit.envelope)
		}
		delete(changes)
		changes = nil
	})
	messageChangeSendBridge = proc(
		transport: ^ClientServerTransport,
		send: MessageChangeSend,
	) -> bool {
		if transport.serverID != SERVER {
			return false
		}
		taken := send
		taken.directEdit.content = ""
		taken.directEdit.leftOutKeys = nil
		taken.directEdit.envelope = make([]u8, len(send.directEdit.envelope))
		copy(taken.directEdit.envelope, send.directEdit.envelope)
		append(&changes, taken)
		testNoteChangeSigner(send)
		return true
	}
	e2eeFetchBridge = proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
		if transport.serverID == SERVER {
			append(&fetches, ..userIDs)
		}
		return transport.serverID == SERVER
	}
	e2eeFetchListsBridge = proc(
		transport: ^ClientServerTransport,
		userID: int,
		names: []common.DeviceListName,
	) -> bool {
		if transport.serverID == SERVER {
			append(&listFetches, ..names)
		}
		return transport.serverID == SERVER
	}
	e2eeStoreListsBridge = proc(
		transport: ^ClientServerTransport,
		lists: [][]u8,
		bundle: Maybe(common.DeviceKeyBundle),
	) -> bool {
		if transport.serverID != SERVER {
			return false
		}
		for list in lists {
			append(&uploads, testListName(list))
		}
		return true
	}
	e2eePublishBridge = proc(
		transport: ^ClientServerTransport,
		bundle: common.DeviceKeyBundle,
	) -> bool {
		if transport.serverID == SERVER {
			append(&published, bundle)
		}
		return transport.serverID == SERVER
	}

	net.desktop, net.bob, net.serverKey = dmTestPair()
	net.account = testDeviceAccountOf(&net.desktop, ALICE)
	net.laptopDevice = TestDeviceAccount_add(&net.account, 1_500)
	net.both = TestDeviceAccount_list(net.account, 1_500)
	net.laptop = netComputer(net, net.laptopDevice)
	if known {
		for state in ([]^State{&net.desktop, &net.laptop, &net.bob}) {
			netAnswer(state, ALICE, netAliceKeys(net), net.both)
			netAnswer(state, BOB, {netKeys(net, &net.bob, BOB)})
		}
	}
	netForget()
}

@(private = "file")
netEnd :: proc(net: ^Net) {
	State_deinit(&net.desktop)
	State_deinit(&net.laptop)
	State_deinit(&net.bob)
	free_all(context.temp_allocator)
}

@(private = "file")
netForget :: proc() {
	clear(&fetches)
	clear(&listFetches)
	clear(&uploads)
	clear(&published)
}

// Another computer of Alice's: her account key, a device key and encryption keys of its own.
@(private = "file")
netComputer :: proc(net: ^Net, device: TestDevice) -> State {
	state := dmTestState(net.serverKey, ALICE)
	common.wipeAndDeleteString(&state.config.private_key)
	delete(state.config.public_key)
	state.config.private_key = strings.clone(net.desktop.config.private_key)
	state.config.public_key = strings.clone(net.desktop.config.public_key)
	state.config.device = {true, device.privateKey, device.key}
	testMoveEncryptionKey(&state)
	return state
}

// The bundle that state's computer publishes when it knows lists.
@(private = "file")
netKeys :: proc(net: ^Net, state: ^State, userID: int, lists: ..[]u8) -> common.UserKeyBundle {
	bundle, ok := Config_deviceKeyBundle(state.config, net.serverKey, testListNames(..lists))
	account, accountOK := common.identityPublicKeyFromHex(state.config.public_key)
	assert(ok && accountOK, "expected the computer's bundle")
	return common.UserKeyBundle_fromDeviceKeyBundle(bundle, account, userID)
}

@(private = "file")
netAliceKeys :: proc(net: ^Net) -> []common.UserKeyBundle {
	keys := make([]common.UserKeyBundle, 2, context.temp_allocator)
	keys[0] = netKeys(net, &net.desktop, ALICE, net.both)
	keys[1] = netKeys(net, &net.laptop, ALICE, net.both)
	return keys
}

// ServerUserKeys: all that the server has of one account.
@(private = "file")
netAnswer :: proc(
	state: ^State,
	userID: int,
	bundles: []common.UserKeyBundle,
	lists: ..[]u8,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER,
	}
	append(&event.userKeys, ..bundles)
	if len(bundles) == 0 {
		append(&event.missingUserIDs, userID)
	}
	for list in lists {
		copied := make([]u8, len(list))
		copy(copied, list)
		append(&event.userDeviceLists, common.UserDeviceList{userID, copied})
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
Sent :: struct {
	id:                    int,
	senderID, recipientID: int,
	clientMessageID:       common.ClientMessageID,
	envelope:              []u8,
	leftOut:               []common.EncryptionKeyID,
	text:                  string,
}

// state's user writes text to the other account. The message gets id when it arrives.
@(private = "file")
netWrite :: proc(state: ^State, id: int, text: string) -> Sent {
	senderID := State_selfUserID(state, SERVER)
	recipientID := senderID == ALICE ? BOB : ALICE
	send, envelope, _ := dmTestSend(state, recipientID, text)
	assert(
		common.clientMessageIDIsSet(send.clientMessageID),
		fmt.tprintf("expected %q sent, got %q", text, state.chat_status_message),
	)
	return {id, senderID, recipientID, send.clientMessageID, envelope, send.leftOutKeys[:], text}
}

// The message as it was made, or with history as a page that has it. Without a time the server
// says one that nobody can read.
@(private = "file")
netDeliver :: proc(state: ^State, sent: Sent, history := false, timestamp := "t") {
	message := common.StoredDirectMessage {
		id                = sent.id,
		senderId          = sent.senderID,
		senderNickname    = strings.clone("sender"),
		recipientId       = sent.recipientID,
		recipientNickname = strings.clone("recipient"),
		timestamp         = strings.clone(timestamp),
		content           = strings.clone(""),
		clientMessageId   = sent.clientMessageID,
		envelope          = make([]u8, len(sent.envelope)),
	}
	copy(message.envelope, sent.envelope)
	event := ClientTransportRuntimeEvent {
		kind     = history ? .DirectHistoryReceived : .DirectMessageReceived,
		serverID = SERVER,
	}
	if history {
		event.peerUserID = netPeer(state)
		append(&event.directMessages, message)
	} else {
		event.directMessage = message
	}
	testServerHandsOut(state, &event)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
netPeer :: proc(state: ^State) -> int {
	return State_selfUserID(state, SERVER) == ALICE ? BOB : ALICE
}

@(private = "file")
netEntry :: proc(state: ^State, id: int) -> ^DirectMessageEntry {
	entry := dmTestEntry(state, netPeer(state), id)
	assert(entry != nil, fmt.tprintf("expected message %d", id))
	return entry
}

@(private = "file")
expectOpened :: proc(
	what: string,
	state: ^State,
	sent: Sent,
	device := MessageDeviceView{},
	loc := #caller_location,
) {
	entry := netEntry(state, sent.id)
	assert(
		entry.security.protection == .Encrypted &&
		entry.content == sent.text &&
		entry.security.device == device,
		fmt.tprintf("%s: expected %q with %v, got %q, %v", what, sent.text, device,
			entry.content, entry.security),
		loc,
	)
}

@(private = "file")
expectClosed :: proc(
	what: string,
	state: ^State,
	id: int,
	protection: DirectMessageProtection,
	failure := DirectMessageFailure.None,
	device := MessageDeviceState.Current,
	loc := #caller_location,
) {
	entry := netEntry(state, id)
	assert(
		entry.security.protection == protection &&
		entry.security.failure == failure &&
		entry.security.device.state == device &&
		entry.content == "",
		fmt.tprintf("%s: expected %v, %v, %v, got %q, %v", what, protection, failure, device,
			entry.content, entry.security),
		loc,
	)
}

@(private = "file")
expectWraps :: proc(what: string, sent: Sent, userIDs: ..int) {
	envelope, err := common.checkEnvelopeV3Structure(sent.envelope)
	names := make([dynamic]int, context.temp_allocator)
	for index in 0 ..< envelope.wrapCount {
		append(&names, common.SealedEnvelope_recipientUserID(envelope, index))
	}
	matches := err == .None && len(names) == len(userIDs)
	for userID, index in userIDs {
		matches &&= names[index] == userID
	}
	assert(matches, fmt.tprintf("%s: expected wraps for %v, got %v", what, userIDs, names))
}

// Every computer of both sides reads what any of them wrote: the sender's own others too. The
// signature names the device, and the lists that it knows of its account.
@(test)
testDirectMessagesReachEveryComputer :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	everyone := [3]^State{&net.desktop, &net.laptop, &net.bob}
	tags := [3]common.DeviceTag {
		common.deviceTag(net.account.first.key),
		common.deviceTag(net.laptopDevice.key),
		{},
	}
	bobKey, _ := Config_deviceKey(net.bob.config)
	tags[2] = common.deviceTag(bobKey)
	for sender, index in everyone {
		sent := netWrite(sender, 100 + index, fmt.tprintf("from %d", index))
		expectWraps(sent.text, sent, ALICE, ALICE, BOB)
		assert(len(sent.leftOut) == 0, "expected nobody left out")
		tag, lists, isDevice, ok := common.MessageSigner_read(testSignerOf(sent.clientMessageID))
		assert(
			ok &&
			isDevice &&
			tag == tags[index] &&
			lists == (index < 2 ? testListNames(net.both) : common.DeviceListNames{}),
			"expected the device and its account's list named",
		)
		for reader in everyone {
			netDeliver(reader, sent)
			expectOpened(sent.text, reader, sent)
		}
	}
	assert(len(fetches) == 0 && len(listFetches) == 0, "expected nothing asked for")
}

// The desktop knows that the laptop was removed, and the server does not take the list that says
// so. The laptop gets nothing all the same, and the message says that this is on purpose: without
// that the server, which still has the laptop's key, would refuse it for good.
@(test)
testRemovedComputersAreNamedAsLeftOut :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	TestDeviceAccount_remove(&net.account, net.laptopDevice, 1_700)
	removal := TestDeviceAccount_list(net.account, 1_700)
	desktop := &net.desktop
	assert(State_ownListsLearn(desktop, SERVER, {removal}), "expected the removal to be new")
	State_ownListsRefused(desktop, SERVER)
	assert(len(fetches) == 1 && fetches[0] == ALICE, "expected her own keys asked for")

	// The server, whose database was restored, does not know of it, and is told.
	netAnswer(desktop, ALICE, netAliceKeys(&net), net.both)
	State_e2eeTick(desktop)
	assert(
		len(uploads) == 1 && uploads[0] == testListName(removal),
		fmt.tprintf("expected the list sent to the server, got %v", uploads),
	)
	info := State_directKeyInfo(desktop, SERVER, BOB)
	assert(
		!info.canEncrypt && info.blockReason == .Pending && len(published) == 0,
		"expected nothing sealed and no keys published until the server has answered",
	)
	event := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = SERVER,
		peerUserID        = ALICE,
		deviceListsResult = .Full,
	}
	State_applyRuntimeEvent(desktop, &event)
	assert(
		len(published) == 1 && published[0].signed.lists == testListNames(removal),
		"expected the keys signed again, with the removal's name",
	)

	sent := netWrite(desktop, 200, "not for the laptop")
	expectWraps(sent.text, sent, ALICE, BOB)
	// And the desktop's own from before the removal, which the server had in its last answer.
	assert(
		len(sent.leftOut) == 2 &&
		slice.contains(sent.leftOut[:], testOwnEncryptionKeyID(&net.laptop)) &&
		slice.contains(sent.leftOut[:], Config_heldKeys(desktop.config)[0]),
		fmt.tprintf("expected the laptop's key named as left out, got %v", sent.leftOut),
	)
	// Bob has not heard of the removal: he waits for the list that the desktop names.
	netDeliver(&net.bob, sent)
	expectClosed("a list bob lacks", &net.bob, 200, .Pending, device = .Waiting)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, removal)
	expectOpened("with the list", &net.bob, sent)
	netDeliver(&net.laptop, sent)
	expectClosed("the laptop", &net.laptop, 200, .Pending, device = .Waiting)
	testApplyDeviceLists(&net.laptop, SERVER, ALICE, removal)
	entry := netEntry(&net.laptop, 200)
	text, _ := directMessageText(entry^)
	assert(
		entry.security.envelopeError == .NoWrapForRecipient && text == DIRECT_NOT_FOR_DEVICE_TEXT,
		fmt.tprintf("expected no wrap for the laptop, got %v", entry.security),
	)

	// Edits are sealed for the same computers.
	netDeliver(desktop, sent)
	failure := State_editDirectMessage(desktop, SERVER, BOB, 200, "still not for the laptop")
	assert(
		failure == "" && len(changes) == 1 && len(desktop.directEditsSent) == 1,
		fmt.tprintf("expected the edit sent, got %q", failure),
	)
	edit := sent
	edit.envelope = changes[0].directEdit.envelope
	expectWraps("the edit", edit, ALICE, BOB)
}

// The server's whole answer has no keys of a computer that is on the lists and whose keys were
// known, as after a restored database. It would refuse a wrap for them, so nothing is sealed for
// that computer, and nothing waits for it, until its keys are there again: the peer's or the
// user's own.
@(test)
testAComputerWithoutKeysHoldsNothingUp :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	keys := netAliceKeys(&net)
	for sender, index in ([]^State{&net.bob, &net.desktop}) {
		peerID := netPeer(sender)
		netAnswer(sender, ALICE, keys[:1], net.both)
		info := State_directKeyInfo(sender, SERVER, peerID)
		assert(
			info.canEncrypt,
			fmt.tprintf("sender %d: expected nothing to wait for, got %v", index, info),
		)
		sent := netWrite(sender, 250 + index, "without the laptop")
		expectWraps(sent.text, sent, ALICE, BOB)
		assert(len(sent.leftOut) == 0, "expected no key named that the server does not have")
		assert(len(fetches) == 0, fmt.tprintf("expected nothing asked for, got %v", fetches))
		netAnswer(sender, ALICE, keys, net.both)
		sent = netWrite(sender, 260 + index, "with the laptop again")
		expectWraps(sent.text, sent, ALICE, ALICE, BOB)
	}
}

// Bob has not heard of Alice's laptop. The server refuses what is not sealed for it, he fetches
// her keys, and the same message goes out again for both computers. It is the lists that he has
// checked that bring the laptop in: a server that only says so gets no wrap for it.
@(test)
testAMissingComputerIsAddedAfterARefusal :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net, known = false)
	defer netEnd(&net)
	bob := &net.bob
	netAnswer(bob, ALICE, {netKeys(&net, &net.desktop, ALICE)})
	netForget()
	first := netWrite(bob, 300, "to all of you")
	expectWraps("only the desktop is known", first, ALICE, BOB)

	refusal := common.ServerSealRefusedPayload{clientMessageId = first.clientMessageID}
	testApplySealRefused(bob, SERVER, refusal, ALICE)
	assert(len(fetches) == 1 && fetches[0] == ALICE, "expected Alice's keys asked for")
	before := directMessageSendBridgeTestCount

	// A bundle that the account's lists do not explain changes nothing, and blocks.
	unknown := testDevice()
	stranger := testBundleOf(net.account, unknown, net.serverKey, 1_600, net.both)
	netAnswer(bob, ALICE, {netKeys(&net, &net.desktop, ALICE), stranger}, net.both)
	assert(
		directMessageSendBridgeTestCount == before &&
		State_e2eePeerKeyInfo(bob, SERVER, ALICE).state == .InvalidKey,
		"expected nothing sealed for a device that no list has",
	)
	netAnswer(bob, ALICE, netAliceKeys(&net), net.both)
	draft := string(testDirectCache(bob, SERVER, ALICE).draft[:])
	assert(
		draft == first.text,
		fmt.tprintf("expected the message back after the bad answer, got %q", draft),
	)

	// The same with a good answer at once: sealed again, under the same ID.
	second := netWrite(bob, 301, "again")
	expectWraps("both are known", second, ALICE, ALICE, BOB)
	refusal.clientMessageId = second.clientMessageID
	laptopKey := testOwnEncryptionKeyID(&net.laptop)
	testMoveEncryptionKey(&net.laptop)
	assert(laptopKey != testOwnEncryptionKeyID(&net.laptop), "expected another key")
	testApplySealRefused(bob, SERVER, refusal, ALICE)
	netAnswer(bob, ALICE, netAliceKeys(&net), net.both)
	assert(
		directMessageSendBridgeTestSend.clientMessageID == second.clientMessageID,
		"expected the same message again",
	)
	again := second
	again.envelope = make([]u8, len(directMessageSendBridgeTestEnvelope), context.temp_allocator)
	copy(again.envelope, directMessageSendBridgeTestEnvelope[:])
	expectWraps("the laptop's new key", again, ALICE, ALICE, BOB)
	netDeliver(&net.laptop, again)
	expectClosed("a sender the laptop does not know", &net.laptop, 301, .Pending)
	netAnswer(&net.laptop, BOB, {netKeys(&net, bob, BOB)})
	expectOpened("the laptop", &net.laptop, again)
}

// The user's own new laptop published its keys while a message by the desktop was on its way, which
// the server refuses then. It has told the desktop of the keys before that: the desktop fetches its
// own account's, learns the list, and seals the same message for the laptop too.
@(test)
testAnOwnMissingComputerIsAddedAfterARefusal :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net, known = false)
	defer netEnd(&net)
	desktop := &net.desktop
	netAnswer(desktop, ALICE, {netKeys(&net, desktop, ALICE)})
	netAnswer(desktop, BOB, {netKeys(&net, &net.bob, BOB)})
	netForget()
	first := netWrite(desktop, 350, "for my laptop too")
	expectWraps("only the desktop is known", first, ALICE, BOB)
	refusal := common.ServerSealRefusedPayload{clientMessageId = first.clientMessageID}
	before := directMessageSendBridgeTestCount
	changed := ClientTransportRuntimeEvent {
		kind     = .UserKeyChanged,
		serverID = SERVER,
		userKey  = netKeys(&net, &net.laptop, ALICE, net.both),
	}
	State_applyRuntimeEvent(desktop, &changed)
	ClientTransportRuntimeEvent_deinit(&changed)
	testApplySealRefused(desktop, SERVER, refusal, ALICE)
	assert(
		len(fetches) == 1 && fetches[0] == ALICE && directMessageSendBridgeTestCount == before,
		fmt.tprintf("expected her own account's keys asked for first, once, got %v", fetches),
	)
	netAnswer(desktop, ALICE, netAliceKeys(&net), net.both)
	assert(
		directMessageSendBridgeTestCount == before + 1 &&
		directMessageSendBridgeTestSend.clientMessageID == first.clientMessageID,
		"expected the same message again, once",
	)
	again := first
	again.envelope = make([]u8, len(directMessageSendBridgeTestEnvelope), context.temp_allocator)
	copy(again.envelope, directMessageSendBridgeTestEnvelope[:])
	expectWraps("with the laptop", again, ALICE, ALICE, BOB)
	netAnswer(&net.laptop, ALICE, netAliceKeys(&net), net.both)
	netAnswer(&net.laptop, BOB, {netKeys(&net, &net.bob, BOB)})
	netDeliver(&net.laptop, again)
	expectOpened("the laptop", &net.laptop, again)
}

// The conversation list's own copy of the newest message follows the same rules as the message.
@(test)
testConversationPreviewsByDevices :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	bob := &net.bob
	sent := netWrite(&net.laptop, 360, "from the laptop")
	netDeliverSummary(bob, sent)
	expectPreview("an active device", bob, sent.text)

	// By a phone that bob has not heard of, and is then told of.
	phone := TestDeviceAccount_add(&net.account, 1_700)
	three := TestDeviceAccount_list(net.account, 1_700)
	phoneState := netComputer(&net, phone)
	defer State_deinit(&phoneState)
	netAnswer(&phoneState, ALICE, {netKeys(&net, &phoneState, ALICE, three)}, three)
	netAnswer(&phoneState, BOB, {netKeys(&net, bob, BOB)})
	second := netWrite(&phoneState, 361, "from the phone")
	netForget()
	netDeliverSummary(bob, second)
	expectPreview("an unknown device", bob, DIRECT_OPENING_TEXT)
	assert(len(fetches) == 1 && fetches[0] == ALICE, "expected Alice's keys asked for")
	testApplyDeviceLists(bob, SERVER, ALICE, three)
	expectPreview("with its list", bob, second.text)
}

// Whose messages a reader opens, and what it says of them.
@(test)
testMessagesByEveryKindOfComputer :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	bob := &net.bob
	before := netWrite(&net.laptop, 400, "before the removal")
	netDeliver(bob, before)
	expectOpened("an active device", bob, before)

	// Removed: what bob had already read stays as it is. What he sees for the first time now is
	// marked, live or in the history, whatever the server says of its time.
	TestDeviceAccount_remove(&net.account, net.laptopDevice, 1_700_000_000)
	removal := TestDeviceAccount_list(net.account, 1_700_000_000)
	testApplyDeviceLists(bob, SERVER, ALICE, removal)
	expectOpened("read before the removal", bob, before)
	removed := MessageDeviceView{.Removed, .Afterwards, 1_700_000_000}
	late := netWrite(&net.laptop, 401, "after the removal")
	netDeliver(bob, late)
	expectOpened("a removed device, live", bob, late, removed)
	old := netWrite(&net.laptop, 402, "from long ago")
	netDeliver(bob, old, history = true, timestamp = "2020-01-01 00:00:00+00")
	removed.timing = .Before
	expectOpened("a removed device, in the history", bob, old, removed)
	netDeliver(bob, before, history = true)
	expectOpened("the same message again", bob, before)

	// A device that nobody has heard of: asked for once, and not shown when the answer does not
	// explain it.
	phone := TestDeviceAccount_add(&net.account, 1_700_000_100)
	withPhone := TestDeviceAccount_list(net.account, 1_700_000_100)
	phoneState := netComputer(&net, phone)
	defer State_deinit(&phoneState)
	netAnswer(&phoneState, ALICE, {netKeys(&net, &phoneState, ALICE, withPhone)}, withPhone)
	netAnswer(&phoneState, BOB, {netKeys(&net, bob, BOB)})
	fromPhone := netWrite(&phoneState, 403, "from the phone")
	// The question after the removal is answered first: there is only one at a time.
	netAnswer(bob, ALICE, {netKeys(&net, &net.desktop, ALICE, removal)}, removal)
	netForget()
	netDeliver(bob, fromPhone)
	expectClosed("an unknown device", bob, 403, .Pending, device = .Waiting)
	assert(
		len(fetches) == 1 && fetches[0] == ALICE,
		fmt.tprintf("expected Alice's keys asked for once, got %v", fetches),
	)
	netAnswer(bob, ALICE, {netKeys(&net, &net.desktop, ALICE, removal)}, removal)
	expectClosed("a device that the server does not explain", bob, 403, .Hidden, .Device)
	netForget()
	second := netWrite(&phoneState, 404, "again from the phone")
	netDeliver(bob, second)
	expectClosed("no second question", bob, 404, .Hidden, .Device)
	assert(len(fetches) == 0, "expected no question for every message of it")

	// Its list comes: both open, because what was refused for a missing device is no verdict.
	testApplyDeviceLists(bob, SERVER, ALICE, withPhone)
	expectOpened("with its list", bob, fromPhone)
	expectOpened("with its list", bob, second)
}

// Since the account was locked the account key signs nothing. What it had signed is from before,
// which is said quietly; only a message that cannot be from before is marked.
@(test)
testMessagesByARemovedAccountKey :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	bob := &net.bob
	REMOVED_AT :: 1_700_000_000 // 2023-11-14
	TestDeviceAccount_remove(&net.account, net.account.first, REMOVED_AT)
	locked := TestDeviceAccount_list(net.account, REMOVED_AT)
	testApplyDeviceLists(bob, SERVER, ALICE, locked)

	quiet := MessageDeviceView{.AccountKeyRemoved, .Unknown, REMOVED_AT}
	marked := MessageDeviceView{.Removed, .Afterwards, REMOVED_AT}
	undated := MessageDeviceView{.Removed, .Unknown, REMOVED_AT}
	cases := [?]struct {
		what:      string,
		history:   bool,
		timestamp: string,
		device:    MessageDeviceView,
	} {
		{"in the history, from before", true, "2023-11-13 00:00:00+00", quiet},
		{"in the history, from afterwards", true, "2023-11-15 00:00:00+00", marked},
		{"in the history, without a time", true, "t", undated},
		{"live, from before as the server says", false, "2023-11-13 00:00:00+00", marked},
	}
	for test, index in cases {
		// By the desktop as it writes now, and as every client wrote before protocol 54.
		sent := netWrite(&net.desktop, 500 + 2 * index, test.what)
		netDeliver(bob, sent, test.history, test.timestamp)
		expectOpened(test.what, bob, sent, test.device)

		id := testMessageClientID(501 + 2 * index, 1)
		text := fmt.tprintf("%s, unsigned by a device", test.what)
		older := Sent {
			id              = 501 + 2 * index,
			senderID        = ALICE,
			recipientID     = BOB,
			clientMessageID = id,
			text            = text,
		}
		older.envelope = testStoredDirectEnvelope(
			&net.desktop,
			ALICE,
			bob,
			BOB,
			id,
			text,
			common.SEALED_ENVELOPE_V3_VERSION,
		)
		netDeliver(bob, older, test.history, test.timestamp)
		expectOpened(text, bob, older, test.device)
	}
	note := messageDeviceNote(quiet, false, "alice")
	assert(note == "", fmt.tprintf("expected no warning on the row, got %q", note))
	text := messageDeviceText(quiet, false, "alice")
	assert(
		text == "Signed with the account key that alice used before 2023-11-14.",
		fmt.tprintf("expected the quiet line, got %q", text),
	)
	text = messageDeviceNote(marked, true, "alice")
	assert(
		text == "⚠ From a device that you removed on 2023-11-14. It arrived afterwards.",
		fmt.tprintf("expected the warning, got %q", text),
	)
}

// A page that has old plaintext by a removed computer around the first encrypted message of the
// conversation: which of them is opened first makes no difference.
@(test)
testAPageWithTheFirstEncryptedMessage :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	REMOVED_AT :: 1_700_000_000 // 2023-11-14
	BEFORE :: "2023-11-13 00:00:00+00"
	bob := &net.bob
	TestDeviceAccount_remove(&net.account, net.laptopDevice, REMOVED_AT)
	removal := TestDeviceAccount_list(net.account, REMOVED_AT)
	testApplyDeviceLists(bob, SERVER, ALICE, removal)
	key, failure := State_messageSigningKey(&net.laptop, SERVER)
	defer MessageSigningKey_wipe(&key)
	assert(failure == "", failure)
	sent := netWrite(&net.desktop, 602, "the first encrypted one")
	assert(!State_directConversationEncrypted(bob, SERVER, ALICE), "expected a plain conversation")

	event := ClientTransportRuntimeEvent {
		kind       = .DirectHistoryReceived,
		serverID   = SERVER,
		peerUserID = ALICE,
	}
	for id in 600 ..= 604 {
		message := common.StoredDirectMessage {
			id                = id,
			senderId          = ALICE,
			senderNickname    = strings.clone("alice"),
			recipientId       = BOB,
			recipientNickname = strings.clone("bob"),
			timestamp         = strings.clone(BEFORE),
			clientMessageId   = testMessageClientID(id, 1),
		}
		ok := true
		switch id {
		case 602:
			message.clientMessageId = sent.clientMessageID
			message.envelope = make([]u8, len(sent.envelope))
			copy(message.envelope, sent.envelope)
		case 600, 603:
			message.content = strings.clone("the laptop's")
			message.signature, ok = common.signPlaintextDirectMessage(
				{net.serverKey, ALICE, BOB, message.clientMessageId},
				message.content,
				key,
			)
			message.signer = common.MessageSigningKey_signer(key)
		case:
			fields := common.MessageChangeFields {
				serverIdentityPublicKey = net.serverKey,
				conversationID          = BOB,
				senderUserID            = ALICE,
				original                = message.clientMessageId,
			}
			message.deleted = true
			message.deletion = {
				deletedAt = strings.clone(BEFORE),
				signer    = common.MessageSigningKey_signer(key),
			}
			message.deletion.signature, ok = common.signDirectMessageDelete(fields, key)
		}
		assert(ok, "expected it signed")
		append(&event.directMessages, message)
	}
	testServerHandsOut(bob, &event)
	State_applyRuntimeEvent(bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	expectOpened("the encrypted one", bob, sent)
	for id in 600 ..= 604 {
		entry := netEntry(bob, id)
		switch id {
		case 600, 603:
			assert(
				entry.content == "the laptop's" &&
				entry.security.device == MessageDeviceView{.Removed, .Before, REMOVED_AT},
				fmt.tprintf("expected message %d marked, got %v", id, entry.security),
			)
		case 601, 604:
			assert(
				entry.edit.deleteStatus == .Server,
				fmt.tprintf("expected delete %d to be the server's word, got %v", id, entry.edit),
			)
		}
	}
}

// Any computer of the author edits and deletes the author's messages. What a removed one says of
// them counts less: its edit is marked, and its delete is the server's word.
@(test)
testAnotherComputerEditsAndDeletes :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	bob, laptop := &net.bob, &net.laptop
	readers := [2]^State{bob, laptop}
	sent := netWrite(&net.desktop, 600, "by the desktop")
	other := netWrite(&net.desktop, 601, "also by the desktop")
	third := netWrite(&net.desktop, 602, "and this")
	for reader in readers {
		for message in ([]Sent{sent, other, third}) {
			netDeliver(reader, message)
		}
	}

	edit := netEdit(laptop, 600, 1, "edited on the laptop")
	for reader in readers {
		netDeliverEdit(reader, sent, edit)
		view := netEntry(reader, 600).edit
		assert(
			view.status == .Verified && view.shownContent == edit.text && view.shownDevice == {},
			fmt.tprintf("expected the laptop's edit, got %v", view),
		)
	}
	removal := netDelete(laptop, 601)
	netDeliverDelete(bob, other, removal)
	assert(
		netEntry(bob, 601).edit.deleteStatus == .Author,
		"expected the laptop's delete to count as the author's",
	)

	// It signs both before it is removed, or says so; bob hears of the removal first.
	lateEdit := netEdit(laptop, 600, 2, "edited after the removal")
	lateDelete := netDelete(laptop, 602)
	TestDeviceAccount_remove(&net.account, net.laptopDevice, 1_700_000_000)
	testApplyDeviceLists(
		bob,
		SERVER,
		ALICE,
		TestDeviceAccount_list(net.account, 1_700_000_000),
	)
	view := netEntry(bob, 600).edit
	assert(view.shownDevice == {}, "expected the edit he had read to stay unmarked")
	netDeliverEdit(bob, sent, lateEdit)
	view = netEntry(bob, 600).edit
	assert(
		view.status == .Verified &&
		view.shownContent == lateEdit.text &&
		messageRowDevice({}, view) == MessageDeviceView{.Removed, .Afterwards, 1_700_000_000},
		fmt.tprintf("expected the removed laptop's edit marked, got %v", view),
	)
	netDeliverDelete(bob, third, lateDelete)
	text, _ := directMessageText(netEntry(bob, 602)^)
	assert(
		netEntry(bob, 602).edit.deleteStatus == .Server && text == MESSAGE_REMOVED_BY_SERVER_TEXT,
		fmt.tprintf("expected the removed laptop's delete to be the server's word, got %q", text),
	)
}

// The server did not know the lists that a message, an edit or a delete names. The text goes back
// to the user at once, who reads why, and the account's own keys are asked for: nothing is sent
// again by itself, so nothing can go round.
@(test)
testUnknownDeviceListsGiveTheTextBack :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	laptop := &net.laptop
	sent := netWrite(laptop, 700, "refused")
	other := netWrite(laptop, 701, "taken")
	netDeliver(laptop, other)
	netForget()
	sends := directMessageSendBridgeTestCount
	sentTestRefuse(
		laptop,
		SERVER,
		common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE,
		sent.clientMessageID,
	)
	conversation := testDirectCache(laptop, SERVER, BOB)
	assert(
		string(conversation.draft[:]) == "refused" &&
		len(conversation.queued) == 0 &&
		laptop.chat_status_message == MESSAGE_DEVICE_LIST_UNKNOWN_TEXT &&
		directMessageSendBridgeTestCount == sends,
		fmt.tprintf("expected the message back with the reason, got %q, %q",
			string(conversation.draft[:]), laptop.chat_status_message),
	)
	assert(
		len(fetches) == 1 && fetches[0] == ALICE && !State_ownDevicesReady(laptop, SERVER),
		fmt.tprintf("expected her own keys asked for, got %v", fetches),
	)

	netAnswer(laptop, ALICE, netAliceKeys(&net), net.both)
	assert(
		State_ownDevicesReady(laptop, SERVER) && directMessageSendBridgeTestCount == sends,
		"expected nothing sent by itself after the answer",
	)
	_ = netEdit(laptop, 701, 1, "an edit")
	netForget()
	refusal := common.messageRefusal(
		common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE,
		701,
		context.temp_allocator,
	)
	sentTestRefuse(laptop, SERVER, refusal)
	assert(
		len(laptop.directEditsSent) == 0 &&
		laptop.chat_status_message == MESSAGE_DEVICE_LIST_UNKNOWN_TEXT &&
		len(fetches) == 1,
		fmt.tprintf("expected the edit given back, got %q", laptop.chat_status_message),
	)

	// The delete dialog stays open and says the same.
	netAnswer(laptop, ALICE, netAliceKeys(&net), net.both)
	assert(
		State_openMessageDeleteDialog(laptop, SERVER, .Direct, BOB, 701, asAdmin = false),
		"expected the dialog",
	)
	State_submitMessageDeleteDialog(laptop)
	assert(buildMessageDeleteDialogView(laptop).busy, "expected the delete sent")
	sentTestRefuse(laptop, SERVER, refusal)
	view := buildMessageDeleteDialogView(laptop)
	assert(
		!view.busy && view.statusError && view.status == MESSAGE_DEVICE_LIST_UNKNOWN_TEXT,
		fmt.tprintf("expected the reason in the dialog, got %v", view),
	)
}

// ── Edits, deletes and refusals on their way ─────────────────────

// ServerDirectConversations with sent as the newest message of the one conversation.
@(private = "file")
netDeliverSummary :: proc(state: ^State, sent: Sent) {
	summary := common.DirectConversationSummary {
		peerUserId          = netPeer(state),
		peerNickname        = strings.clone("peer"),
		lastMessageID       = sent.id,
		lastSenderId        = sent.senderID,
		lastTimestamp       = strings.clone("t"),
		lastContent         = strings.clone(""),
		lastClientMessageId = sent.clientMessageID,
		lastEnvelope        = make([]u8, len(sent.envelope)),
	}
	copy(summary.lastEnvelope, sent.envelope)
	event := ClientTransportRuntimeEvent {
		kind     = .DirectConversationsReceived,
		serverID = SERVER,
	}
	append(&event.conversations, summary)
	testServerHandsOut(state, &event)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
expectPreview :: proc(what: string, state: ^State, expected: string, loc := #caller_location) {
	cache := State_serverDirectCache(state, SERVER)
	text, _ := State_directPreviewText(state, SERVER, cache.conversations[0])
	assert(text == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, text), loc)
}

@(private = "file")
Edit :: struct {
	id:              int,
	clientMessageID: common.ClientMessageID,
	envelope:        []u8,
	text:            string,
}

@(private = "file")
netEdit :: proc(state: ^State, messageID, editID: int, text: string) -> Edit {
	failure := State_editDirectMessage(state, SERVER, netPeer(state), messageID, text)
	assert(failure == "", fmt.tprintf("expected the edit sent, got %q", failure))
	send := changes[len(changes) - 1].directEdit
	return {editID, send.clientMessageId, send.envelope, text}
}

@(private = "file")
netDeliverEdit :: proc(state: ^State, sent: Sent, edit: Edit) {
	sealed := make([]u8, len(edit.envelope))
	copy(sealed, edit.envelope)
	event := ClientTransportRuntimeEvent {
		kind = .MessageEdited,
		serverID = SERVER,
		editKind = .Direct,
		messageID = sent.id,
		senderID = sent.senderID,
		peerUserID = sent.recipientID,
		editCount = edit.id,
		messageEdit = {
			id = edit.id,
			clientMessageId = edit.clientMessageID,
			timestamp = strings.clone("t2"),
			content = strings.clone(""),
			sealed = sealed,
		},
	}
	testServerHandsOut(state, &event)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
netDelete :: proc(state: ^State, messageID: int) -> common.ClientDeleteDirectMessagePayload {
	failure := State_deleteDirectMessage(state, SERVER, netPeer(state), messageID)
	assert(failure == "", fmt.tprintf("expected the delete sent, got %q", failure))
	return changes[len(changes) - 1].directDelete
}

@(private = "file")
netDeliverDelete :: proc(
	state: ^State,
	sent: Sent,
	request: common.ClientDeleteDirectMessagePayload,
) {
	event := ClientTransportRuntimeEvent {
		kind = .MessageDeleted,
		serverID = SERVER,
		editKind = .Direct,
		messageID = sent.id,
		senderID = sent.senderID,
		peerUserID = sent.recipientID,
		messageDeletion = {
			deletedAt = strings.clone("t3"),
			signature = request.signature,
			signer = request.signer,
		},
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}
