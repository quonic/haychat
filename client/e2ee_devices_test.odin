package client

import "../common"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// What the client makes of other accounts' device lists on one server and on several, and this
// profile's sign-in numbers and display name (protocol 50, #86, e2ee_devices.odin). The pins alone
// are tested in keystore_pins_test.odin.

@(private = "file")
SERVER_A :: 1001
@(private = "file")
SERVER_B :: 1002
@(private = "file")
SELF :: 1
// Bob has another ID on every server.
@(private = "file")
BOB_ON_A :: 2
@(private = "file")
BOB_ON_B :: 9

// One send that the bridges saw, in order. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
SendKind :: enum {
	Publish,
	Fetch,
	Digests,
	FetchLists,
	StoreLists,
	Confirm,
}

@(private = "file")
Send :: struct {
	kind:      SendKind,
	serverID:  int,
	userID:    int, // the first one asked for
	count:     int, // accounts, names or lists
	names:     [common.DEVICE_LISTS_SERVED_MAX]common.DeviceListName,
	number:    u64, // Confirm: the sign-in number; Publish: createdAt
	encrypted: common.EncryptionPublicKeyBytes, // Publish
}

@(private = "file")
sends: [dynamic]Send
// The bridges say no, as a transport that lost its connection does.
@(private = "file")
sendsFail: bool

@(private = "file")
record :: proc(transport: ^ClientServerTransport, send: Send) -> bool {
	// Tests run in parallel and every Connected publishes: only this file's servers count.
	if (transport.serverID != SERVER_A && transport.serverID != SERVER_B) || sendsFail {
		return false
	}
	recorded := send
	recorded.serverID = transport.serverID
	append(&sends, recorded)
	return true
}

@(private = "file")
bridgesBegin :: proc(t: ^testing.T) {
	testHoldLock(t, &e2eeSendBridgeTestMutex, bridgesEnd)
	sendsFail = false
	e2eePublishBridge = proc(
		transport: ^ClientServerTransport,
		bundle: common.DeviceKeyBundle,
	) -> bool {
		return record(
			transport,
			{
				kind = .Publish,
				number = bundle.createdAt,
				encrypted = bundle.encryptionPublicKey,
			},
		)
	}
	e2eeFetchBridge = proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
		return record(transport, {kind = .Fetch, userID = userIDs[0], count = len(userIDs)})
	}
	e2eeFetchDigestsBridge = proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
		return record(transport, {kind = .Digests, userID = userIDs[0], count = len(userIDs)})
	}
	e2eeFetchListsBridge = proc(
		transport: ^ClientServerTransport,
		userID: int,
		names: []common.DeviceListName,
	) -> bool {
		send := Send {
			kind   = .FetchLists,
			userID = userID,
			count  = len(names),
		}
		copy(send.names[:], names)
		return record(transport, send)
	}
	e2eeStoreListsBridge = proc(
		transport: ^ClientServerTransport,
		lists: [][]u8,
		bundle: Maybe(common.DeviceKeyBundle),
	) -> bool {
		send := Send {
			kind  = .StoreLists,
			count = len(lists),
		}
		for list, index in lists {
			send.names[index] = testListName(list)
		}
		return record(transport, send)
	}
	e2eeConfirmSignInBridge = proc(transport: ^ClientServerTransport, number: u64) -> bool {
		return record(transport, {kind = .Confirm, number = number})
	}
}

@(private = "file")
bridgesEnd :: proc() {
	delete(sends)
	sends = nil
	e2eePublishBridge = ClientServerTransport_publishEncryptionKey
	e2eeFetchBridge = ClientServerTransport_fetchUserKeys
	e2eeFetchDigestsBridge = ClientServerTransport_fetchUserKeyDigests
	e2eeFetchListsBridge = ClientServerTransport_fetchDeviceLists
	e2eeStoreListsBridge = ClientServerTransport_storeDeviceLists
	e2eeConfirmSignInBridge = ClientServerTransport_confirmSignIn
}

// The sends of one kind to one server since the last call of sendsClear. Temporary.
@(private = "file")
sendsOf :: proc(serverID: int, kind: SendKind) -> []Send {
	found := make([dynamic]Send, 0, 4, context.temp_allocator)
	for send in sends {
		if send.serverID == serverID && send.kind == kind {
			append(&found, send)
		}
	}
	return found[:]
}

@(private = "file")
expectSends :: proc(what: string, serverID: int, kind: SendKind, count: int) -> []Send {
	found := sendsOf(serverID, kind)
	assert(
		len(found) == count,
		fmt.tprintf("%s: expected %d of %v to server %d, got %v", what, count, kind, serverID,
			sends),
	)
	return found
}

@(private = "file")
serverKeyOf :: proc(state: ^State, serverID: int) -> common.IdentityPublicKeyBytes {
	server, _ := State_serverConfig(state, serverID)
	key, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	return key
}

testServer :: proc(id: int, key: common.IdentityPublicKeyBytes) -> Server {
	key := key
	server := testDirectServer(id)
	keyHex := common.identityPublicKeyToHex(key)
	defer delete(keyHex)
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(key))
	defer delete(fingerprint)
	server.pinned_server_public_key = strings.clone(keyHex, context.temp_allocator)
	server.pinned_server_fingerprint = strings.clone(fingerprint, context.temp_allocator)
	return server
}

// Two servers, not connected yet, each with its own key. The key stores are in keyStoreDir, or in
// memory without one.
@(private = "file")
twoServers :: proc(keyStoreDir := "") -> State {
	_, keyA, _ := common.generateIdentityKeyPair()
	_, keyB, _ := common.generateIdentityKeyPair()
	servers := make([dynamic]Server, 0, 2, context.temp_allocator)
	append(&servers, testServer(SERVER_A, keyA), testServer(SERVER_B, keyB))
	state := testStateWithServers(servers)
	delete(state.keyStoreDir)
	state.keyStoreDir = strings.clone(keyStoreDir)
	state.selected_server_id = SERVER_A
	state.e2eeNowOverrideMS = 1_000_000
	return state
}

@(private = "file")
connect :: proc(
	state: ^State,
	serverID: int,
	device := common.SignInDevice{},
	signedInName := "",
) {
	event := ClientTransportRuntimeEvent {
		kind         = .Connected,
		serverID     = serverID,
		userID       = SELF,
		nickname     = strings.clone("self"),
		signInDevice = device,
		signedInName = strings.clone(signedInName),
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// What a server that has this profile's device lists says at a sign-in.
@(private = "file")
signedInBefore :: proc(state: ^State) -> (device: common.SignInDevice) {
	for list in Config_deviceListBytes(state.config) {
		append(&device.listNames, testListName(list))
	}
	return device
}

// ServerUserKeys about one account.
@(private = "file")
receiveKeys :: proc(
	state: ^State,
	serverID, userID: int,
	bundles: []common.UserKeyBundle,
	lists: ..[]u8,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = serverID,
	}
	for bundle in bundles {
		mine := bundle
		mine.userId = userID
		append(&event.userKeys, mine)
	}
	for list in lists {
		append(&event.userDeviceLists, common.UserDeviceList{userID, slice.clone(list)})
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// ServerDeviceLists.
@(private = "file")
receiveLists :: proc(
	state: ^State,
	serverID, userID: int,
	result: common.DeviceListsResult,
	lists: ..[]u8,
) {
	event := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = serverID,
		peerUserID        = userID,
		deviceListsResult = result,
	}
	for list in lists {
		append(&event.deviceLists, slice.clone(list))
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
receiveDevicesChanged :: proc(state: ^State, serverID, userID: int) {
	event := ClientTransportRuntimeEvent {
		kind       = .UserDevicesChanged,
		serverID   = serverID,
		peerUserID = userID,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
expectState :: proc(
	what: string,
	state: ^State,
	serverID, userID: int,
	keyState: E2EEKeyState,
	canEncrypt: bool,
) {
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	assert(
		info.state == keyState && info.canEncrypt == canEncrypt,
		fmt.tprintf("%s: expected %v (%v), got %v (%v)", what, keyState, canEncrypt, info.state,
			info.canEncrypt),
	)
}

@(private = "file")
storeOf :: proc(state: ^State, serverID: int) -> ^KeyStore {
	return &State_e2eeServer(state, serverID).store
}

// A server that keeps a list back does not get anything sealed to the account, also not after a
// restart, and the list is asked for by its name until it is here.
@(test)
testAKeptBackDeviceListStopsSealing :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	key := serverKeyOf(&state, SERVER_A)
	bob := testDeviceAccount(BOB_ON_A)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	lost := TestDeviceAccount_add(&bob, 1_600)
	TestDeviceAccount_remove(&bob, lost, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	connect(&state, SERVER_A)

	first := testBundleOf(bob, bob.first, key, 1_550, both)
	ofPhone := testBundleOf(bob, phone, key, 1_560, both)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofPhone}, both)
	expectState("two devices", &state, SERVER_A, BOB_ON_A, .Unverified, true)
	assert(State_e2eeMarkVerified(&state, SERVER_A, BOB_ON_A), "expected bob verified")
	expectSends("nothing to wait for", SERVER_A, .FetchLists, 0)

	// The phone knows of the removal, and signed for it.
	signedAgain := testBundleOfKeys(bob, phone, key, ofPhone, 1_800, removal)
	clear(&sends)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, signedAgain}, both)
	expectState("a list kept back", &state, SERVER_A, BOB_ON_A, .AwaitingLists, false)
	asked := expectSends("a list kept back", SERVER_A, .FetchLists, 1)
	assert(
		asked[0].userID == BOB_ON_A &&
		asked[0].count == 1 &&
		asked[0].names[0] == testListName(removal),
		fmt.tprintf("expected the kept back list asked for by name, got %v", asked[0]),
	)
	assert(
		!State_e2eeMarkVerified(&state, SERVER_A, BOB_ON_A) &&
		len(e2eeKeyStateText(State_e2eePeerKeyInfo(&state, SERVER_A, BOB_ON_A), "bob")) > 0,
		"expected the state said, and no safety number to be confirmed on it",
	)

	// "Not here" ends the question for this session, not the wait.
	clear(&sends)
	receiveLists(&state, SERVER_A, BOB_ON_A, .Fetched)
	State_e2eeTick(&state)
	expectSends("after the server has no such list", SERVER_A, .FetchLists, 0)
	expectState("the server has no such list", &state, SERVER_A, BOB_ON_A, .AwaitingLists, false)

	// A digest that matches what is pinned does not end it either, nor does a new session.
	connect(&state, SERVER_A)
	expectSends("the next session", SERVER_A, .FetchLists, 1)
	pin, _ := KeyStore_pin(storeOf(&state, SERVER_A), BOB_ON_A)
	digests := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = SERVER_A,
	}
	append(
		&digests.userKeyDigests,
		testAccountDigest(bob, pin.known.devices[:], first, ofPhone),
	)
	State_applyRuntimeEvent(&state, &digests)
	ClientTransportRuntimeEvent_deinit(&digests)
	expectState("a matching digest", &state, SERVER_A, BOB_ON_A, .AwaitingLists, false)

	// Nor does an answer that never comes: it is asked for again after a pause.
	clear(&sends)
	state.e2eeNowOverrideMS += E2EE_KEY_ANSWER_TIMEOUT_MS
	State_e2eeTick(&state)
	expectSends("just after the time is up", SERVER_A, .FetchLists, 0)
	state.e2eeNowOverrideMS += E2EE_RETRY_DELAYS_MS[0] * 2
	State_e2eeTick(&state)
	expectSends("after the pause", SERVER_A, .FetchLists, 1)

	// The list comes. The keys are asked for again: nobody has confirmed them since.
	clear(&sends)
	receiveLists(&state, SERVER_A, BOB_ON_A, .Fetched, removal)
	expectState("the list", &state, SERVER_A, BOB_ON_A, .Verified, false)
	expectSends("the list", SERVER_A, .Fetch, 1)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, signedAgain}, removal)
	expectState("the keys after the list", &state, SERVER_A, BOB_ON_A, .Verified, true)
	info := State_e2eePeerKeyInfo(&state, SERVER_A, BOB_ON_A)
	assert(
		info.encryptionPublicKey == signedAgain.encryptionPublicKey,
		"expected the phone's keys, whose signature names the removal, not the first device's",
	)
}

// An account that is not pinned yet has to come with everything its bundles name.
@(test)
testFirstKeysNeedTheirDeviceLists :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	key := serverKeyOf(&state, SERVER_A)
	bob := testDeviceAccount(BOB_ON_A)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	first := testBundleOf(bob, bob.first, key, 1_550, both)
	ofPhone := testBundleOf(bob, phone, key, 1_560, both)
	carol := testDeviceAccount(3)
	ofCarol := testBundleOf(carol, carol.first, key, 1_000)
	connect(&state, SERVER_A)

	receiveKeys(&state, SERVER_A, BOB_ON_A, {ofPhone})
	expectState("an unknown device", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first})
	expectState("a named list that is not there", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofCarol}, both)
	expectState("bundles of two accounts", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveKeys(
		&state,
		SERVER_A,
		BOB_ON_A,
		{first, ofPhone},
		both,
		TestDeviceAccount_list(carol, 1),
	)
	expectState("another account's list", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	// One device's keys would do, but the phone names a list that nobody has sent.
	more := bob
	more.devices = make([dynamic]common.DeviceEntry, 0, 4, context.temp_allocator)
	append(&more.devices, ..bob.devices[:])
	stranger := TestDeviceAccount_add(&more, 1_570)
	keptBack := TestDeviceAccount_list(more, 1_570)
	waits := testBundleOf(bob, phone, key, 1_580, keptBack)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, waits}, both)
	expectState("one list kept back", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	// Only keys that may not be used: those of a removed device.
	TestDeviceAccount_remove(&more, stranger, 1_590)
	removal := TestDeviceAccount_list(more, 1_590)
	ofStranger := testBundleOf(more, stranger, key, 1_585, keptBack)
	receiveKeys(&state, SERVER_A, 7, {ofStranger}, removal, keptBack)
	expectState("only a removed device", &state, SERVER_A, 7, .NotSetUp, false)
	assert(len(storeOf(&state, SERVER_A).pins) == 0, "expected nothing pinned from bad answers")
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofPhone}, both)
	expectState("everything", &state, SERVER_A, BOB_ON_A, .Unverified, true)

	// With a pin the same is wrong: a device that the lists it names do not have, and a bundle of
	// another account, whichever comes first.
	ofUnlisted := testBundleOf(more, stranger, key, 1_585, both)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofPhone, ofUnlisted}, both)
	expectState("an unlisted device", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofPhone}, both)
	expectState("everything again", &state, SERVER_A, BOB_ON_A, .Unverified, true)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofCarol}, both)
	expectState("carol's keys second", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofPhone}, both)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {ofCarol, first}, both)
	expectState("carol's keys first", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first, ofPhone}, both)

	// Another account under the same ID is a key change, and trusting it pins its devices.
	carol.userID = BOB_ON_A
	tablet := TestDeviceAccount_add(&carol, 2_000)
	carols := TestDeviceAccount_list(carol, 2_000)
	ofTablet := testBundleOf(carol, tablet, key, 2_100, carols)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {ofTablet}, carols)
	expectState("another account key", &state, SERVER_A, BOB_ON_A, .KeyChanged, false)
	assert(State_e2eeTrustNewKey(&state, SERVER_A, BOB_ON_A), "expected the new key trusted")
	expectState("the trusted key", &state, SERVER_A, BOB_ON_A, .Unverified, true)
	info := State_e2eePeerKeyInfo(&state, SERVER_A, BOB_ON_A)
	assert(
		info.identityPublicKey == TestDeviceAccount_key(carol) &&
		info.encryptionPublicKey == ofTablet.encryptionPublicKey,
		"expected the tablet of the trusted account sealed to",
	)
}

// ServerUserDevicesChanged and a bundle that was just stored: what is pinned is not used until the
// server has said everything again.
@(test)
testChangedDevicesAskForTheKeysAgain :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	key := serverKeyOf(&state, SERVER_A)
	bob := testDeviceAccount(BOB_ON_A)
	alone := testBundleOf(bob, bob.first, key, 1_000)
	connect(&state, SERVER_A)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone})
	expectState("one device", &state, SERVER_A, BOB_ON_A, .Unverified, true)

	clear(&sends)
	receiveDevicesChanged(&state, SERVER_A, 77)
	receiveDevicesChanged(&state, SERVER_A, 0)
	expectSends("accounts without a pin", SERVER_A, .Fetch, 0)
	// Its own is asked for even without a pin: that is how the first list arrives.
	receiveDevicesChanged(&state, SERVER_A, SELF)
	asked := expectSends("its own devices", SERVER_A, .Fetch, 1)
	assert(asked[0].userID == SELF, "expected its own keys asked for")
	clear(&sends)
	receiveDevicesChanged(&state, SERVER_A, BOB_ON_A)
	receiveDevicesChanged(&state, SERVER_A, BOB_ON_A)
	asked = expectSends("bob's devices", SERVER_A, .Fetch, 1)
	assert(asked[0].userID == BOB_ON_A && asked[0].count == 1, "expected bob's keys asked for")
	expectState("bob's devices", &state, SERVER_A, BOB_ON_A, .Unverified, false)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	ofPhone := testBundleOf(bob, phone, key, 1_600, both)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone, ofPhone}, both)
	expectState("the answer", &state, SERVER_A, BOB_ON_A, .Unverified, true)

	// One device's new bundle says nothing about the other devices.
	clear(&sends)
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyChanged,
		serverID = SERVER_A,
		userKey  = testBundleOf(bob, phone, key, 1_700, both),
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	expectSends("one device's new bundle", SERVER_A, .Fetch, 1)
	expectState("one device's new bundle", &state, SERVER_A, BOB_ON_A, .Unverified, false)

	// A warning stays until a bundle clears it.
	receiveKeys(&state, SERVER_A, BOB_ON_A, {testBundleOf(bob, bob.first, key, 999, both)}, both)
	expectState("an older key", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
	receiveDevicesChanged(&state, SERVER_A, BOB_ON_A)
	expectState("a change after a warning", &state, SERVER_A, BOB_ON_A, .InvalidKey, false)
}

// A message is early as long as any connected server has not answered about its sender: the removal
// may be known to that one only (#444).
@(test)
testMessagesWaitForTheAnswerOfEveryServer :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	keyA, keyB := serverKeyOf(&state, SERVER_A), serverKeyOf(&state, SERVER_B)
	bob := testDeviceAccount(BOB_ON_A)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	onA := testBundleOf(bob, bob.first, keyA, 1_600, both)
	onB := testBundleOf(bob, bob.first, keyB, 1_600, both)
	connect(&state, SERVER_A)
	connect(&state, SERVER_B)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {onA}, both)
	receiveKeys(&state, SERVER_B, BOB_ON_B, {onB}, both)
	hear :: proc(
		state: ^State,
		key: common.IdentityPublicKeyBytes,
		signingKey: common.MessageSigningKey,
		id: int,
	) {
		clientMessageID := testMessageClientID(id, 2)
		signature, ok := common.signPlaintextRoomMessage(
			{key, common.GENERAL_ROOM_ID, BOB_ON_A, clientMessageID},
			"by the phone",
			signingKey,
		)
		assert(ok, "expected the message signed")
		event := ClientTransportRuntimeEvent {
			kind            = .RoomChatReceived,
			serverID        = SERVER_A,
			roomID          = common.GENERAL_ROOM_ID,
			senderID        = BOB_ON_A,
			senderNickname  = strings.clone("bob"),
			messageID       = id,
			timestamp       = strings.clone("2023-11-13 00:00:00+00"),
			message         = strings.clone("by the phone"),
			clientMessageID = clientMessageID,
			signature       = signature,
			signer          = common.MessageSigningKey_signer(signingKey),
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	signingKey := common.MessageSigningKey {
		privateKey = phone.privateKey,
		accountKey = TestDeviceAccount_key(bob),
		lists      = testListNames(both),
	}

	// Both have answered.
	hear(&state, keyA, signingKey, 10)
	State_e2eeTick(&state)
	// Server B has a new session, and knows more by now.
	connect(&state, SERVER_B)
	hear(&state, keyA, signingKey, 11)
	State_e2eeTick(&state)
	TestDeviceAccount_remove(&bob, phone, 1_700_000_000)
	removal := TestDeviceAccount_list(bob, 1_700_000_000)
	renewed := testBundleOfKeys(bob, bob.first, keyB, onB, 1_700_000_100, removal)
	receiveKeys(&state, SERVER_B, BOB_ON_B, {renewed}, removal)
	for id in 10 ..= 11 {
		entry := State_roomMessageEntry(&state, SERVER_A, common.GENERAL_ROOM_ID, id)
		expected := MessageDeviceView{}
		if id == 11 {
			expected = {.Removed, .Afterwards, 1_700_000_000} // It came live
		}
		testing.expect_value(t, entry.security.device, expected)
	}
}

// A removal learned on one server counts on the others, and a server that does not have it gets it.
@(test)
testDeviceListsReachEveryServer :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	keyA, keyB := serverKeyOf(&state, SERVER_A), serverKeyOf(&state, SERVER_B)
	bob := testDeviceAccount(BOB_ON_A)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	connect(&state, SERVER_A)
	connect(&state, SERVER_B)
	onA := testBundleOf(bob, bob.first, keyA, 1_600, both)
	onB := testBundleOf(bob, bob.first, keyB, 1_600, both)
	phoneOnB := testBundleOf(bob, phone, keyB, 1_600, both)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {onA}, both)
	receiveKeys(&state, SERVER_B, BOB_ON_B, {onB, phoneOnB}, both)
	expectState("before", &state, SERVER_B, BOB_ON_B, .Unverified, true)
	expectSends("servers that have every list", SERVER_A, .StoreLists, 0)
	expectSends("servers that have every list", SERVER_B, .StoreLists, 0)

	TestDeviceAccount_remove(&bob, phone, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	clear(&sends)
	renewed := testBundleOfKeys(bob, bob.first, keyA, onA, 1_800, removal)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {renewed}, removal)
	expectState("server A", &state, SERVER_A, BOB_ON_A, .Unverified, true)
	expectSends("server B's keys", SERVER_B, .Fetch, 1)
	expectState("server B", &state, SERVER_B, BOB_ON_B, .Unverified, false)
	pinB, _ := KeyStore_pin(storeOf(&state, SERVER_B), BOB_ON_B)
	assert(KeyPin_bundle(pinB, phone.key) == nil, "expected the phone's keys gone on server B")

	// Server B has not heard of the removal. It gets the list, and then the first device signs
	// again.
	receiveKeys(&state, SERVER_B, BOB_ON_B, {onB, phoneOnB}, both)
	expectState("server B's old answer", &state, SERVER_B, BOB_ON_B, .AwaitingNewKey, false)
	uploaded := expectSends("server B's old answer", SERVER_B, .StoreLists, 1)
	assert(
		uploaded[0].count == 1 && uploaded[0].names[0] == testListName(removal),
		fmt.tprintf("expected the removal uploaded, got %v", uploaded[0]),
	)
	expectSends("server A has it", SERVER_A, .StoreLists, 0)
	receiveLists(&state, SERVER_B, BOB_ON_B, .Stored)
	clear(&sends)
	receiveDevicesChanged(&state, SERVER_B, BOB_ON_B)
	expectSends("the stored list", SERVER_B, .Fetch, 1)
	again := testBundleOfKeys(bob, bob.first, keyB, onB, 1_900, removal)
	receiveKeys(&state, SERVER_B, BOB_ON_B, {again}, removal)
	expectState("signed again", &state, SERVER_B, BOB_ON_B, .Unverified, true)
	expectSends("server B has it now", SERVER_B, .StoreLists, 0)
}

// Many lists go up a packet at a time and not faster than the server takes them, and what it
// refuses is not sent again until it says once more what it has.
@(test)
testDeviceListsGoUpOnePacketAtATime :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	key := serverKeyOf(&state, SERVER_A)
	bob := testDeviceAccount(BOB_ON_A)
	alone := testBundleOf(bob, bob.first, key, 1_000)
	connect(&state, SERVER_A)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone})

	// Computers that did not know of each other added one device each.
	LISTS :: 2 * common.DEVICE_LISTS_PER_PACKET_MAX + 1
	lists := make([dynamic][]u8, 0, LISTS, context.temp_allocator)
	for index in 0 ..< LISTS {
		one := bob
		one.devices = make([dynamic]common.DeviceEntry, 0, 2, context.temp_allocator)
		append(&one.devices, ..bob.devices[:])
		TestDeviceAccount_add(&one, 2_000 + u64(index))
		append(&lists, TestDeviceAccount_list(one, 2_000 + u64(index)))
	}
	pin, _ := KeyStore_pin(storeOf(&state, SERVER_A), BOB_ON_A)
	for list in lists {
		_, err := common.KnownDeviceLists_learn(&pin.known, list)
		assert(err == .None, fmt.tprintf("expected a list learned, got %v", err))
	}
	clear(&sends)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone})
	uploads := expectSends("the first packet", SERVER_A, .StoreLists, 1)
	assert(
		uploads[0].count == common.DEVICE_LISTS_PER_PACKET_MAX,
		fmt.tprintf("expected a full packet, got %d lists", uploads[0].count),
	)
	state.e2eeNowOverrideMS += 10 * E2EE_LIST_UPLOAD_INTERVAL_MS
	State_e2eeTick(&state)
	expectSends("no answer yet", SERVER_A, .StoreLists, 1)
	receiveLists(&state, SERVER_A, BOB_ON_A, .Stored)
	State_e2eeTick(&state)
	expectSends("after the answer", SERVER_A, .StoreLists, 2)
	receiveLists(&state, SERVER_A, BOB_ON_A, .NothingNew)
	state.e2eeNowOverrideMS += E2EE_LIST_UPLOAD_INTERVAL_MS - 1
	State_e2eeTick(&state)
	expectSends("too soon", SERVER_A, .StoreLists, 2)
	state.e2eeNowOverrideMS += 1
	State_e2eeTick(&state)
	uploads = expectSends("the last packet", SERVER_A, .StoreLists, 3)
	assert(uploads[2].count == 1, "expected the last list alone")
	seen := make([dynamic]common.DeviceListName, 0, LISTS, context.temp_allocator)
	for upload in uploads {
		for index in 0 ..< upload.count {
			assert(!slice.contains(seen[:], upload.names[index]), "expected every list once")
			append(&seen, upload.names[index])
		}
	}
	assert(len(seen) == LISTS, fmt.tprintf("expected %d lists uploaded, got %d", LISTS, len(seen)))

	// The server refuses the last one, for instance because it does not take lists yet.
	State_transportProtocolError(&state, SERVER_A, "no lists here")
	state.e2eeNowOverrideMS += 10 * E2EE_LIST_UPLOAD_INTERVAL_MS
	State_e2eeTick(&state)
	expectSends("after a refusal", SERVER_A, .StoreLists, 3)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone}, ..lists[:LISTS - 1])
	uploads = expectSends("the next answer", SERVER_A, .StoreLists, 4)
	assert(
		uploads[3].count == 1 && uploads[3].names[0] == testListName(lists[LISTS - 1]),
		"expected only the list that the server lacks",
	)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone}, ..lists[:])
	receiveLists(&state, SERVER_A, BOB_ON_A, .Stored)
	state.e2eeNowOverrideMS += E2EE_LIST_UPLOAD_INTERVAL_MS
	State_e2eeTick(&state)
	expectSends("a server that has them all", SERVER_A, .StoreLists, 4)

	// The rest of what it lacked is forgotten once it says that it has everything.
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone})
	expectSends("a server that lost them", SERVER_A, .StoreLists, 5)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {alone}, ..lists[:])
	receiveLists(&state, SERVER_A, BOB_ON_A, .Stored)
	state.e2eeNowOverrideMS += E2EE_LIST_UPLOAD_INTERVAL_MS
	State_e2eeTick(&state)
	expectSends("and has them again", SERVER_A, .StoreLists, 5)
}

// Only the newest lists go up. An older one is here in full because a bundle names it, and a newer
// one has everything that it says.
@(test)
testOlderDeviceListsAreNotSentUp :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	key := serverKeyOf(&state, SERVER_A)
	bob := testDeviceAccount(BOB_ON_A)
	TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	TestDeviceAccount_add(&bob, 1_600)
	three := TestDeviceAccount_list(bob, 1_600)
	first := testBundleOf(bob, bob.first, key, 1_550, both)
	connect(&state, SERVER_A)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first}, both, three)
	pin, _ := KeyStore_pin(storeOf(&state, SERVER_A), BOB_ON_A)
	assert(len(pin.known.lists) == 2, "expected both lists in full")
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first}, three)
	expectSends("without the older list", SERVER_A, .StoreLists, 0)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {first}, both)
	sent := expectSends("without the newest list", SERVER_A, .StoreLists, 1)
	assert(
		sent[0].count == 1 && sent[0].names[0] == testListName(three),
		"expected the newest list alone",
	)
}

// What the store of a server that is not connected knows counts from the first connection on.
@(test)
testStoresOfOtherServersAreLoadedAtTheFirstConnection :: proc(t: ^testing.T) {
	bridgesBegin(t)
	tempDir := configTestCreateTempDir("hc_client_device_lists")
	defer configTestRemovePathIfExists(tempDir)
	state := twoServers(configTestJoinPath({tempDir, "keys"}))
	defer State_deinit(&state)
	keyA, keyB := serverKeyOf(&state, SERVER_A), serverKeyOf(&state, SERVER_B)
	bob := testDeviceAccount(BOB_ON_A)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	TestDeviceAccount_remove(&bob, phone, 1_700)
	removal := TestDeviceAccount_list(bob, 1_700)
	onA := testBundleOf(bob, bob.first, keyA, 1_600, both)
	phoneOnA := testBundleOf(bob, phone, keyA, 1_600, both)

	// Server B's store learned of the removal in a run that did not have server A in its list.
	save :: proc(
		state: ^State,
		serverID, userID: int,
		account: TestDeviceAccount,
		bundles: []common.UserKeyBundle,
		lists: [][]u8,
	) {
		key := serverKeyOf(state, serverID)
		server, _ := State_serverConfig(state, serverID)
		store := keyStoreLoad(
			keyStorePath(state.keyStoreDir, server.pinned_server_fingerprint),
			key,
		)
		defer KeyStore_deinit(&store)
		pin := KeyPin_init(userID, TestDeviceAccount_key(account))
		KeyPin_takeKeys(&pin, key, bundles, lists, true)
		KeyStore_setPin(&store, pin)
		saved, reason := KeyStore_save(&store)
		assert(saved, fmt.tprintf("expected a store saved, got %q", reason))
	}
	save(&state, SERVER_A, BOB_ON_A, bob, {onA, phoneOnA}, {both})
	onB := testBundleOf(bob, bob.first, keyB, 1_800, removal)
	save(&state, SERVER_B, BOB_ON_B, bob, {onB}, {removal})

	connect(&state, SERVER_A)
	pin, hasPin := KeyStore_pin(storeOf(&state, SERVER_A), BOB_ON_A)
	assert(
		hasPin && KeyPin_bundle(pin, phone.key) == nil && len(pin.bundles) == 1,
		"expected server B's removal applied to server A's pin",
	)
	receiveKeys(&state, SERVER_A, BOB_ON_A, {onA, phoneOnA}, both)
	expectState("server A's old answer", &state, SERVER_A, BOB_ON_A, .AwaitingNewKey, false)
	expectSends("server A lacks the removal", SERVER_A, .StoreLists, 1)

	// And it is in server A's file for the next start.
	server, _ := State_serverConfig(&state, SERVER_A)
	stored := keyStoreLoad(
		keyStorePath(state.keyStoreDir, server.pinned_server_fingerprint),
		keyA,
	)
	defer KeyStore_deinit(&stored)
	onDisk, _ := KeyStore_pin(&stored, BOB_ON_A)
	assert(
		onDisk != nil && testKeyPinText(onDisk) == testKeyPinText(pin),
		"expected the learned removal saved",
	)
}

// Sign-in numbers: stored first and then confirmed, and never confirmed by a copy.
@(test)
testSignInNumbersAreStoredAndThenConfirmed :: proc(t: ^testing.T) {
	bridgesBegin(t)
	Case :: struct {
		label:             string,
		stored:            u64,
		number, confirmed: u64,
		after:             u64, // what is stored and confirmed, 0 for a copy
	}
	cases := [?]Case {
		{"the first sign-in", 0, 1, 0, 1},
		{"a profile from before the numbers", 0, 8, 7, 8},
		{"the next sign-in", 5, 6, 5, 6},
		{"a sign-in that broke off before the answer", 5, 8, 5, 8},
		{"a crash between storing and confirming", 6, 7, 5, 7},
		{"a copy that has signed in since", 5, 9, 8, 0},
		{"a database that was restored", 50, 21, 20, 51},
		{"a server without numbers", 5, 0, 0, 5},
	}
	for testCase in cases {
		state := twoServers()
		defer State_deinit(&state)
		State_e2eeEnsureStore(&state, SERVER_A)
		storeOf(&state, SERVER_A).signInNumber = testCase.stored
		clear(&sends)
		connect(
			&state,
			SERVER_A,
			{number = testCase.number, confirmed = testCase.confirmed},
		)
		confirmed := sendsOf(SERVER_A, .Confirm)
		confirms := testCase.after > 0 && testCase.number > 0
		assert(
			len(confirmed) == (confirms ? 1 : 0) &&
			(!confirms || confirmed[0].number == testCase.after),
			fmt.tprintf("%s: expected %d confirmed, got %v", testCase.label, testCase.after,
				confirmed),
		)
		stored := storeOf(&state, SERVER_A).signInNumber
		expected := testCase.after > 0 ? testCase.after : testCase.stored
		assert(
			stored == expected,
			fmt.tprintf("%s: expected %d stored, got %d", testCase.label, expected, stored),
		)
	}
}

// What cannot be stored is not confirmed: the next start would take this profile for a copy of
// itself.
@(test)
testSignInNumbersNeedAStoreThatIsWritten :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	State_e2eeEnsureStore(&state, SERVER_A)
	storeOf(&state, SERVER_A).writable = false
	connect(&state, SERVER_A, {number = 4, confirmed = 3}, "alice")
	expectSends("a read-only store", SERVER_A, .Confirm, 0)
	store := storeOf(&state, SERVER_A)
	assert(store.signInNumber == 0 && store.signedInName == "", "expected nothing kept")

	// A store whose file cannot be written.
	State_e2eeEnsureStore(&state, SERVER_B)
	other := storeOf(&state, SERVER_B)
	delete(other.path)
	tempDir := configTestCreateTempDir("hc_client_store_not_written")
	defer configTestRemovePathIfExists(tempDir)
	other.path = strings.clone(
		configTestJoinPath({testFolderThatCannotBeMade(tempDir), "store.json"}),
	)
	connect(&state, SERVER_B, {number = 4, confirmed = 3})
	expectSends("a file that cannot be written", SERVER_B, .Confirm, 0)
}

// With a message cache its worker writes the key stores (#85), after the call that saves them has
// returned: the number is confirmed only when the file with it is there.
@(test)
testSignInNumbersWaitForTheCacheWorker :: proc(t: ^testing.T) {
	bridgesBegin(t)
	tempDir := configTestCreateTempDir("hc_client_sign_in_numbers")
	defer configTestRemovePathIfExists(tempDir)
	state := twoServers(configTestJoinPath({tempDir, "keys"}))
	defer State_deinit(&state)
	state.messageCacheDir = strings.clone(configTestJoinPath({tempDir, "cache"}))
	state.messageCache.unthreaded = true
	// A copy with a key of its own is asked about, and nothing else happens.
	assert(State_becomeDevice(&state) == .Done, "expected a device")
	work :: proc(state: ^State) {
		MessageCacheWorker_pump(state.messageCache.worker, true)
	}

	connect(&state, SERVER_A, {number = 4, confirmed = 3}, "alice")
	State_pollMessageCache(&state)
	expectSends("before the file is written", SERVER_A, .Confirm, 0)
	work(&state)
	expectSends("before its report is read", SERVER_A, .Confirm, 0)
	onDisk := keyStoreLoad(
		strings.clone(storeOf(&state, SERVER_A).path),
		serverKeyOf(&state, SERVER_A),
	)
	defer KeyStore_deinit(&onDisk)
	assert(
		onDisk.signInNumber == 4 && onDisk.signedInName == "alice",
		fmt.tprintf("expected sign-in 4 on the disk, got %d", onDisk.signInNumber),
	)
	State_pollMessageCache(&state)
	confirmed := expectSends("after the report", SERVER_A, .Confirm, 1)
	assert(confirmed[0].number == 4, "expected the stored number confirmed")
	State_e2eeSaveStore(&state, State_e2eeServer(&state, SERVER_A))
	work(&state)
	State_pollMessageCache(&state)
	expectSends("after another save", SERVER_A, .Confirm, 1)

	// Two saves before the worker gets to the first: the file has the number of the second.
	State_e2eeSaveStore(&state, State_e2eeServer(&state, SERVER_A))
	connect(&state, SERVER_A, {number = 5, confirmed = 4}, "alice")
	State_e2eeSignInStored(&state, serverKeyOf(&state, SERVER_A), 4)
	State_e2eeSignInStored(&state, serverKeyOf(&state, SERVER_B), 5)
	expectSends("a lower number, or another server's", SERVER_A, .Confirm, 1)
	work(&state)
	State_pollMessageCache(&state)
	confirmed = expectSends("the second save", SERVER_A, .Confirm, 2)
	assert(confirmed[1].number == 5, "expected the second save's number confirmed")

	// The next session finds a copy, before the last one's file was written: nothing to confirm.
	connect(&state, SERVER_A, {number = 6, confirmed = 5}, "alice")
	connect(&state, SERVER_A, {number = 9, confirmed = 8}, "alice")
	work(&state)
	State_pollMessageCache(&state)
	expectSends("a copy", SERVER_A, .Confirm, 2)

	when ODIN_OS == .Linux {
		// A file that cannot be written: the number waits for the next one that can.
		State_e2eeEnsureStore(&state, SERVER_B)
		store := storeOf(&state, SERVER_B)
		path := store.path
		store.path = strings.clone("/proc/no-such-directory/store.json")
		connect(&state, SERVER_B, {number = 7, confirmed = 6})
		work(&state)
		State_pollMessageCache(&state)
		expectSends("a file that cannot be written", SERVER_B, .Confirm, 0)
		delete(store.path)
		store.path = path
		State_e2eeSaveStore(&state, State_e2eeServer(&state, SERVER_B))
		work(&state)
		State_pollMessageCache(&state)
		confirmed = expectSends("the next save", SERVER_B, .Confirm, 1)
		assert(confirmed[0].number == 7, "expected the number that waited")
	}
}

// Quitting right after a sign-in: the cache's worker reports the stored number when the network
// worker is freed already. Whoever took that one's lock then could wait for ever.
@(test)
testQuittingAfterASignInDoesNotUseTheNetworkWorker :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	bridgesBegin(t)
	tempDir := configTestCreateTempDir("hc_client_quit_after_sign_in")
	defer configTestRemovePathIfExists(tempDir)
	state := twoServers(configTestJoinPath({tempDir, "keys"}))
	state.messageCacheDir = strings.clone(configTestJoinPath({tempDir, "cache"}))
	state.messageCache.unthreaded = true
	connect(&state, SERVER_A, {number = 4, confirmed = 3}, "alice")
	expectSends("before the file is written", SERVER_A, .Confirm, 0)

	// Freeing the worker only closes its lock for good.
	KeptWorker :: struct {
		worker:  ^ClientNetworkWorker,
		backing: runtime.Allocator,
	}
	keepWorker :: proc(
		data: rawptr,
		mode: mem.Allocator_Mode,
		size, alignment: int,
		old: rawptr,
		oldSize: int,
		location := #caller_location,
	) -> (
		[]byte,
		mem.Allocator_Error,
	) {
		kept := (^KeptWorker)(data)
		if mode == .Free && old == kept.worker {
			sync.mutex_lock(&kept.worker.mutex)
			return nil, nil
		}
		backing := kept.backing
		return backing.procedure(
			backing.data,
			mode,
			size,
			alignment,
			old,
			oldSize,
			location,
		)
	}
	kept := KeptWorker{new(ClientNetworkWorker), context.allocator}
	defer free(kept.worker)
	state.networkWorker = kept.worker
	{
		context.allocator = {keepWorker, &kept}
		State_deinit(&state)
	}
	assert(!sync.mutex_try_lock(&kept.worker.mutex), "expected the worker freed")
	expectSends("while quitting", SERVER_A, .Confirm, 1)
}

// One server under two addresses is one device to it, and one file here.
@(test)
testTheSameServerTwiceIsNoCopy :: proc(t: ^testing.T) {
	bridgesBegin(t)
	tempDir := configTestCreateTempDir("hc_client_same_server_twice")
	defer configTestRemovePathIfExists(tempDir)
	_, key, _ := common.generateIdentityKeyPair()
	servers := make([dynamic]Server, 0, 2, context.temp_allocator)
	append(&servers, testServer(SERVER_A, key), testServer(SERVER_B, key))
	state := testStateWithServers(servers)
	defer State_deinit(&state)
	delete(state.keyStoreDir)
	state.keyStoreDir = strings.clone(configTestJoinPath({tempDir, "keys"}))
	expectNumbers :: proc(what: string, expected: [2]u64) {
		numbers := [2]u64{}
		for serverID, index in ([2]int{SERVER_A, SERVER_B}) {
			for send in sendsOf(serverID, .Confirm) {
				numbers[index] = send.number
			}
		}
		assert(
			numbers == expected,
			fmt.tprintf("%s: expected %v confirmed, got %v", what, expected, numbers),
		)
	}
	expectFile :: proc(what: string, state: ^State, number: u64, name: string) {
		onDisk := keyStoreLoad(
			strings.clone(storeOf(state, SERVER_A).path),
			serverKeyOf(state, SERVER_A),
		)
		defer KeyStore_deinit(&onDisk)
		assert(
			onDisk.signInNumber == number && onDisk.signedInName == name,
			fmt.tprintf(
				"%s: expected sign-in %d as %q on the disk, got %d as %q",
				what,
				number,
				name,
				onDisk.signInNumber,
				onDisk.signedInName,
			),
		)
	}
	connect(&state, SERVER_A, {number = 5, confirmed = 0}, "alice")
	connect(&state, SERVER_B, {number = 6, confirmed = 5}, "alice")
	connect(&state, SERVER_A, {number = 7, confirmed = 6}, "alex")
	expectNumbers("both addresses", {7, 6})

	// The other entry saves the file for another reason: nothing older comes back with it.
	State_e2eeSaveStore(&state, State_e2eeServer(&state, SERVER_B))
	expectFile("a save by the other entry", &state, 7, "alex")
	connect(&state, SERVER_A, {number = 8, confirmed = 7}, "alex")
	expectNumbers("the sign-in after it", {8, 6})

	// With the cache's worker that save takes the place of the one that waits. The number in it is
	// confirmed for the entry that signed in.
	state.messageCacheDir = strings.clone(configTestJoinPath({tempDir, "cache"}))
	state.messageCache.unthreaded = true
	connect(&state, SERVER_A, {number = 9, confirmed = 8}, "alex")
	State_e2eeSaveStore(&state, State_e2eeServer(&state, SERVER_B))
	expectNumbers("before the worker wrote it", {8, 6})
	MessageCacheWorker_pump(state.messageCache.worker, true)
	State_pollMessageCache(&state)
	expectFile("the worker", &state, 9, "alex")
	expectNumbers("after the worker wrote it", {9, 6})

	// Both entries wait for one write.
	connect(&state, SERVER_A, {number = 10, confirmed = 9}, "alex")
	connect(&state, SERVER_B, {number = 11, confirmed = 9}, "alex")
	MessageCacheWorker_pump(state.messageCache.worker, true)
	State_pollMessageCache(&state)
	expectNumbers("two sign-ins in one write", {10, 11})
}

// The account has another name on the server than the one set here, and the user asks for theirs.
@(test)
testTheUserCanAskForTheirName :: proc(t: ^testing.T) {
	bridgesBegin(t)
	tempDir := configTestCreateTempDir("hc_client_ask_for_name")
	defer configTestRemovePathIfExists(tempDir)
	state := twoServers(configTestJoinPath({tempDir, "keys"}))
	defer State_deinit(&state)
	delete(state.config.display_name)
	state.config.display_name = strings.clone("alice")
	note :: proc(state: ^State) -> (note, label: string) {
		view := buildServerSettingsView(state)
		assert(view.visible, "expected the settings open")
		return view.otherNameNote, view.useNameLabel
	}
	wants :: proc(state: ^State, serverID: int) -> bool {
		index := State_selectedTransportIndexForServerID(state^, serverID)
		server, _ := State_serverConfig(state, serverID)
		return(
			State_e2eeWantsRename(state, server^) ||
			state.serverTransports[index].renameAccount \
		)
	}
	setName :: proc(state: ^State, name: string, locked: bool) {
		event := ClientTransportRuntimeEvent {
			kind           = .AccountUpdated,
			serverID       = SERVER_A,
			nickname       = strings.clone(name),
			nicknameLocked = locked,
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	refuse :: proc(state: ^State) {
		index := State_selectedTransportIndexForServerID(state^, SERVER_A)
		server, _ := State_serverConfig(state, SERVER_A)
		// As State_startNetwork does it.
		state.serverTransports[index].renameAccount = State_e2eeWantsRename(state, server^)
		assert(state.serverTransports[index].renameAccount, "expected the name asked for")
		event := ClientTransportRuntimeEvent {
			kind        = .ConnectFailed,
			serverID    = SERVER_A,
			failureKind = .NameUnavailable,
			message     = strings.clone("user identity is unavailable"),
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	State_openServerSettings(&state, SERVER_A)
	text, label := note(&state)
	assert(text == "" && label == "", "expected nothing while not connected")
	assert(!State_useDisplayNameOnServer(&state, SERVER_A), "expected nothing to ask for")

	// The account's name is "self" (connect), as an admin set it.
	connect(&state, SERVER_A, {number = 1}, "alice")
	text, label = note(&state)
	assert(
		text == `This server has you as "self".` && label == `Use "alice"`,
		fmt.tprintf("expected the server's name shown, got %q and %q", text, label),
	)
	assert(!wants(&state, SERVER_A), "expected no rename unless the user asks")
	State_serverSettingsUseName(&state)
	assert(wants(&state, SERVER_A), "expected the name asked for")
	assert(!wants(&state, SERVER_B), "expected nothing asked of the other server")
	assert(!State_isServerConnected(&state, SERVER_A), "expected a new sign-in")
	assert(len(state.serverSettings.notice) > 0, "expected the form to say so")
	connect(&state, SERVER_A, {number = 2, confirmed = 1}, "alice")
	server, _ := State_serverConfig(&state, SERVER_A)
	assert(!State_e2eeWantsRename(&state, server^), "expected it asked for once")

	// Somebody else has the name: the next try gets in under the old one.
	assert(State_useDisplayNameOnServer(&state, SERVER_A), "expected it asked for again")
	refuse(&state)
	assert(!wants(&state, SERVER_A), "expected the refused name not asked for again")

	// A name that was changed here is asked for until it goes through.
	delete(state.config.display_name)
	state.config.display_name = strings.clone("alex")
	refuse(&state)
	assert(wants(&state, SERVER_A), "expected the changed name still asked for")

	// Also when the user had asked for the name before they changed it.
	State_e2eeServer(&state, SERVER_A).renameAsked = true
	refuse(&state)
	index := State_selectedTransportIndexForServerID(state, SERVER_A)
	assert(
		state.serverTransports[index].renameAccount &&
		!State_e2eeServer(&state, SERVER_A).renameAsked,
		"expected the changed name asked for by the next try",
	)

	connect(&state, SERVER_A, {number = 3, confirmed = 2}, "alex")
	setName(&state, "alex", false)
	text, _ = note(&state)
	assert(text == "", "expected nothing when the names are the same")
	setName(&state, "Robert", true)
	text, _ = note(&state)
	assert(text == "", "expected nothing to ask for while the name is locked")
	assert(!State_useDisplayNameOnServer(&state, SERVER_A), "expected a locked name to stay")
	setName(&state, "Robert", false)
	text, _ = note(&state)
	assert(text == `This server has you as "Robert".`, "expected the unlocked name")

	// The server takes hidden characters out (#304): that is no other name.
	delete(state.config.display_name)
	state.config.display_name = strings.clone("Rob\u200bert")
	text, _ = note(&state)
	assert(text == "", "expected the cleaned name to be the same")
	delete(state.config.display_name)
	state.config.display_name = strings.clone("Al\u200bice")
	_, label = note(&state)
	assert(label == `Use "Alice"`, fmt.tprintf("expected the cleaned name, got %q", label))
}

// The account is only renamed when the name was changed here since the last sign-in.
@(test)
testRenamesAreAskedForOnce :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	wants :: proc(state: ^State, serverID: int) -> bool {
		server, _ := State_serverConfig(state, serverID)
		return State_e2eeWantsRename(state, server^)
	}
	rename :: proc(state: ^State, name: string) {
		delete(state.config.display_name)
		state.config.display_name = strings.clone(name)
	}
	rename(&state, "alice")
	assert(!wants(&state, SERVER_A), "expected no rename before the first sign-in")
	connect(&state, SERVER_A, {number = 1}, "alice")
	assert(!wants(&state, SERVER_A), "expected no rename with the same name")
	rename(&state, "alex")
	assert(wants(&state, SERVER_A), "expected a rename after the name was changed")
	assert(!wants(&state, SERVER_B), "expected no rename on a server without a sign-in")
	connect(&state, SERVER_A, {number = 2, confirmed = 1}, "alex")
	assert(!wants(&state, SERVER_A), "expected the rename asked for once")
	server, _ := State_serverConfig(&state, SERVER_A)
	delete(server.display_name)
	server.display_name = strings.clone("Al")
	assert(wants(&state, SERVER_A), "expected a rename after this server's name was changed")
}

// Keys that the server refuses as older are signed again as of now, once in a session.
@(test)
testOlderKeysAreSignedAgain :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := twoServers()
	defer State_deinit(&state)
	assert(ensureIdentityKeys(&state.config) || len(state.config.private_key) > 0, "expected a key")
	ensureEncryptionKey(&state.config)
	keys, _, keysOK := Config_encryptionKey(state.config)
	common.EncryptionKeyPair_wipe(&keys)
	assert(keysOK, "expected an encryption key")
	assert(State_becomeDevice(&state) == .Done, "expected a device")
	// This is the only one.
	refuse :: proc(state: ^State) {
		State_transportProtocolError(state, SERVER_A, common.ENCRYPTION_KEY_OLDER_MESSAGE)
		State_answerCopyQuestion(state, false)
	}
	refuse(&state)
	assert(len(sends) == 0, "expected nothing sent before a sign-in")

	connect(&state, SERVER_A, signedInBefore(&state))
	first := expectSends("the sign-in", SERVER_A, .Publish, 1)[0]
	assert(first.number == state.config.encryption_key_created_at, "expected the config's time")
	State_setChatStatus(&state, "")
	refuse(&state)
	again := expectSends("a refusal", SERVER_A, .Publish, 2)[1]
	assert(
		again.number > first.number &&
		again.number == state.config.encryption_key_created_at &&
		again.encrypted == first.encrypted,
		fmt.tprintf("expected the same keys with a newer time, got %v after %v", again, first),
	)
	_, bundle, bundleOK := Config_encryptionKey(state.config)
	assert(bundleOK && bundle.createdAt == again.number, "expected the config's own signature")
	assert(
		state.chat_status_message == ENCRYPTION_KEY_AGAIN_TEXT,
		fmt.tprintf("expected the user told that it goes on, got %q", state.chat_status_message),
	)

	refuse(&state)
	expectSends("a second refusal", SERVER_A, .Publish, 2)
	assert(
		state.chat_status_message == ENCRYPTION_KEY_CLOCK_TEXT,
		"expected the user told what to do after a second refusal",
	)
	clear(&sends)
	connect(&state, SERVER_A, signedInBefore(&state))
	refuse(&state)
	expectSends("the next session", SERVER_A, .Publish, 2)

	// The largest time has no later one.
	delete(state.config.encryption_key_signature)
	state.config.encryption_key_signature = ""
	state.config.encryption_key_created_at = max(u64) - 1
	assert(
		ensureEncryptionKey(&state.config) &&
		state.config.encryption_key_created_at == max(u64),
		"expected the keys signed with the largest time",
	)
	before := strings.clone(state.config.encryption_key_signature, context.temp_allocator)
	assert(!Config_signKeysAgain(&state.config), "expected no time after the largest")
	assert(state.config.encryption_key_signature == before, "expected the config left as it was")
}
