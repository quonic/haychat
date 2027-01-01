package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Changes of this account's devices in the running client (#86 MD5, device_changes.odin): what
// goes to the servers and when, copies of a profile, and a client that ends in the middle of a
// change. What a change does to the config is tested in config_devices_test.odin.

@(private = "file")
SERVER_A :: 1101
@(private = "file")
SERVER_B :: 1102
@(private = "file")
SERVER_C :: 1103
@(private = "file")
SELF :: 1

@(private = "file")
SendKind :: enum {
	HeldKeys,
	Publish,
	StoreLists,
	Fetch,
	Confirm,
}

@(private = "file")
Send :: struct {
	kind:     SendKind,
	serverID: int,
	count:    int, // names, lists or accounts
	number:   u64, // Confirm
	bundle:   Maybe(common.DeviceKeyBundle), // Publish, StoreLists
	names:    [common.DEVICE_LISTS_PER_PACKET_MAX]common.DeviceListName, // StoreLists
}

// What the bridges saw, in order. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
sends: [dynamic]Send

@(private = "file")
record :: proc(transport: ^ClientServerTransport, send: Send) -> bool {
	if transport.serverID < SERVER_A || transport.serverID > SERVER_C {
		return false // another test's
	}
	send := send
	send.serverID = transport.serverID
	append(&sends, send)
	return true
}

@(private = "file")
bridgesBegin :: proc(t: ^testing.T) {
	testHoldLock(t, &e2eeSendBridgeTestMutex, proc() {
		delete(sends)
		sends = nil
		e2eeHeldKeysBridge = ClientServerTransport_sendHeldKeys
		e2eePublishBridge = ClientServerTransport_publishEncryptionKey
		e2eeStoreListsBridge = ClientServerTransport_storeDeviceLists
		e2eeFetchBridge = ClientServerTransport_fetchUserKeys
		e2eeConfirmSignInBridge = ClientServerTransport_confirmSignIn
	})
	e2eeHeldKeysBridge = proc(
		transport: ^ClientServerTransport,
		names: []common.EncryptionKeyID,
	) -> bool {
		return record(transport, {kind = .HeldKeys, count = len(names)})
	}
	e2eePublishBridge = proc(
		transport: ^ClientServerTransport,
		bundle: common.DeviceKeyBundle,
	) -> bool {
		return record(transport, {kind = .Publish, bundle = bundle})
	}
	e2eeStoreListsBridge = proc(
		transport: ^ClientServerTransport,
		lists: [][]u8,
		bundle: Maybe(common.DeviceKeyBundle),
	) -> bool {
		send := Send {
			kind   = .StoreLists,
			count  = len(lists),
			bundle = bundle,
		}
		for list, index in lists {
			send.names[index] = testListName(list)
		}
		return record(transport, send)
	}
	e2eeFetchBridge = proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
		return record(transport, {kind = .Fetch, count = len(userIDs)})
	}
	e2eeConfirmSignInBridge = proc(transport: ^ClientServerTransport, number: u64) -> bool {
		return record(transport, {kind = .Confirm, number = number})
	}
}

// What went to the server since the last sendsClear, in order. Temporary.
@(private = "file")
sentTo :: proc(serverID: int) -> [dynamic]Send {
	found := make([dynamic]Send, context.temp_allocator)
	for send in sends {
		if send.serverID == serverID {
			append(&found, send)
		}
	}
	return found
}

@(private = "file")
expectSent :: proc(what: string, serverID: int, kinds: ..SendKind) -> [dynamic]Send {
	found := sentTo(serverID)
	got := make([dynamic]SendKind, context.temp_allocator)
	for send in found {
		append(&got, send.kind)
	}
	assert(
		slice.equal(got[:], kinds),
		fmt.tprintf("%s: expected %v to server %d, got %v", what, kinds, serverID, got),
	)
	return found
}

// Three servers, not connected yet. The account has its first list.
@(private = "file")
listedState :: proc() -> State {
	servers := make([dynamic]Server, 0, 3, context.temp_allocator)
	for id in ([3]int{SERVER_A, SERVER_B, SERVER_C}) {
		_, key, _ := common.generateIdentityKeyPair()
		server := testDirectServer(id)
		keyHex := common.identityPublicKeyToHex(key)
		defer delete(keyHex)
		fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(key))
		defer delete(fingerprint)
		server.pinned_server_public_key = strings.clone(keyHex, context.temp_allocator)
		server.pinned_server_fingerprint = strings.clone(fingerprint, context.temp_allocator)
		append(&servers, server)
	}
	state := testStateWithServers(servers)
	delete(state.keyStoreDir)
	state.keyStoreDir = ""
	state.selected_server_id = SERVER_A
	state.e2eeNowOverrideMS = 1_000_000
	account := testDeviceAccountOf(&state, SELF)
	learn(&state, TestDeviceAccount_list(account, 1_000))
	return state
}

@(private = "file")
learn :: proc(state: ^State, lists: ..[]u8) {
	learned, ok := Config_learnDeviceLists(&state.config, lists, deviceNow())
	assert(ok && learned.changed, "expected the lists in the config")
}

// The account as the profile has it, to go on from.
@(private = "file")
accountOf :: proc(state: ^State) -> TestDeviceAccount {
	account := testDeviceAccountOf(state, SELF)
	clear(&account.devices)
	append(&account.devices, ..State_ownDeviceLists(state).devices[:])
	return account
}

@(private = "file")
namesOf :: proc(state: ^State) -> [dynamic]common.DeviceListName {
	names := make([dynamic]common.DeviceListName, context.temp_allocator)
	for list in Config_deviceListBytes(state.config) {
		append(&names, testListName(list))
	}
	return names
}

@(private = "file")
connect :: proc(state: ^State, serverID: int, device := common.SignInDevice{}) {
	// The session that is on its way after State_reconfigureNetwork has the present key already.
	event := ClientTransportRuntimeEvent {
		kind         = .Connected,
		serverID     = serverID,
		userID       = SELF,
		nickname     = strings.clone("self"),
		signInDevice = device,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The server has the account's lists as the profile has them.
@(private = "file")
connectKnown :: proc(state: ^State, serverID: int, number: u64 = 1, confirmed: u64 = 0) {
	connect(state, serverID, {namesOf(state), number, confirmed})
}

@(private = "file")
receiveLists :: proc(
	state: ^State,
	serverID: int,
	result: common.DeviceListsResult,
	lists: ..[]u8,
) {
	event := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = serverID,
		peerUserID        = SELF,
		deviceListsResult = result,
	}
	for list in lists {
		append(&event.deviceLists, slice.clone(list))
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
isNamed :: proc(send: Send, names: []common.DeviceListName) -> bool {
	bundle, ok := send.bundle.?
	return ok && slice.equal(bundle.signed.lists.names[:bundle.signed.lists.count], names)
}

@(private = "file")
currentKey :: proc(state: ^State) -> common.EncryptionPublicKeyBytes {
	keyPair, _, ok := Config_encryptionKey(state.config)
	defer common.EncryptionKeyPair_wipe(&keyPair)
	assert(ok, "expected an encryption key")
	return keyPair.publicKey
}

// As if this device had made its encryption key then.
@(private = "file")
setKeyMadeAt :: proc(state: ^State, madeAt: u64) {
	config := &state.config
	keyPair, _, keyOK := Config_encryptionKey(config^)
	defer common.EncryptionKeyPair_wipe(&keyPair)
	privateKey, privateOK := common.identityPrivateKeyFromHex(config.private_key)
	seed: common.KEMSeedBytes
	seedOK := common.decodeHexIntoBuffer(config.encryption_kem_seed, seed[:])
	assert(keyOK && privateOK && seedOK, "expected the profile's keys")
	bundle, err := common.signEncryptionKeyBundleFromSeed(
		privateKey,
		keyPair.publicKey,
		seed,
		madeAt,
	)
	assert(err == .None, "expected the key signed")
	delete(config.encryption_key_signature)
	config.encryption_key_signature = common.encodeBytesToHex(bundle.signature[:])
	config.encryption_key_created_at = madeAt
}

@(private = "file")
keyOf :: proc(send: Send) -> common.EncryptionPublicKeyBytes {
	bundle, _ := send.bundle.?
	return bundle.encryptionPublicKey
}

// The first list of an account goes to every server that lacks it with the first connection, in one
// packet with the bundle that names it. A server that has it gets the bundle alone.
@(test)
testTheFirstListGoesOutWithTheBundle :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	names := namesOf(&state)
	connect(&state, SERVER_A)
	sent := expectSent("a server without lists", SERVER_A, .StoreLists)
	testing.expect(t, sent[0].count == 1 && sent[0].names[0] == names[0], "expected the list")
	testing.expect(t, isNamed(sent[0], names[:]), "expected the bundle with its name")
	receiveLists(&state, SERVER_A, .Stored)
	expectSent("stored", SERVER_A, .StoreLists)

	connectKnown(&state, SERVER_B)
	sent = expectSent("a server with the list", SERVER_B, .Confirm, .Publish)
	testing.expect(t, isNamed(sent[1], names[:]), "expected its name in the bundle")

	// Refused, for whatever reason: the server is asked what it has, after a pause.
	clear(&sends)
	connect(&state, SERVER_A)
	State_transportProtocolError(&state, SERVER_A, common.DEVICE_LISTS_RATE_MESSAGE)
	expectSent("refused", SERVER_A, .StoreLists)
	state.e2eeNowOverrideMS += 60_000
	State_e2eeTick(&state)
	expectSent("later", SERVER_A, .StoreLists, .Fetch)
}

// The server has a list that is new here, and no key of the account: the one computer that had one
// was removed, as after a restore. This one's key goes there then, and nothing is waited for.
@(test)
testAServerWithoutAnyKeyOfTheAccountGetsThisOne :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	account := accountOf(&state)
	TestDeviceAccount_add(&account, 2_000)
	list := TestDeviceAccount_list(account, 2_000)
	names := make([dynamic]common.DeviceListName, context.temp_allocator)
	append(&names, testListName(list))
	connect(&state, SERVER_A, {names, 1, 0})
	state.e2eeNowOverrideMS += E2EE_KEY_ANSWER_TIMEOUT_MS
	State_e2eeTick(&state)
	expectSent("a list that is new here", SERVER_A, .Confirm, .Fetch)
	testing.expect(t, !State_serverHasOwnLists(&state, SERVER_A), "expected the answer awaited")

	clear(&sends)
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER_A,
	}
	append(&event.missingUserIDs, SELF)
	append(&event.userDeviceLists, common.UserDeviceList{SELF, slice.clone(list)})
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	sent := expectSent("no key", SERVER_A, .Publish)
	testing.expect(t, isNamed(sent[0], names[:]), "expected the list in the bundle")
	testing.expect(t, State_serverHasOwnLists(&state, SERVER_A), "expected nothing waited for")
}

// A server as far as this account's lists and this device's bundle go. It answers in the order of
// the requests.
@(private = "file")
TestServer :: struct {
	serverID: int,
	lists:    [dynamic][]u8, // temporary, like what is in them
	bundle:   common.DeviceKeyBundle,
	removal:  common.DeviceListName, // zero while it does not know of one
	refused:  int, // bundles
}

@(private = "file")
TestServer_has :: proc(server: TestServer, name: common.DeviceListName) -> bool {
	for list in server.lists {
		if testListName(list) == name {
			return true
		}
	}
	return false
}

// Refuses a bundle as databasePublishBundle does: when it names a list that the server does not
// have, or does not name the removal.
@(private = "file")
TestServer_store :: proc(server: ^TestServer, bundle: common.DeviceKeyBundle) -> bool {
	bundle := bundle
	names := bundle.signed.lists.names[:bundle.signed.lists.count]
	accepted := server.removal == {} || slice.contains(names, server.removal)
	for name in names {
		accepted &&= TestServer_has(server^, name)
	}
	if !accepted {
		server.refused += 1
		return false
	}
	server.bundle = bundle
	return true
}

// The answer to a request for this account's keys.
@(private = "file")
TestServer_sendKeys :: proc(server: TestServer, state: ^State, account: TestDeviceAccount) {
	answer := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = server.serverID,
	}
	for list in server.lists {
		append(&answer.userDeviceLists, common.UserDeviceList{SELF, slice.clone(list)})
	}
	key := TestDeviceAccount_key(account)
	append(&answer.userKeys, common.UserKeyBundle_fromDeviceKeyBundle(server.bundle, key, SELF))
	State_applyRuntimeEvent(state, &answer)
	ClientTransportRuntimeEvent_deinit(&answer)
}

// Answers everything that went to the server since the last time. all are the lists that there are.
@(private = "file")
TestServer_answer :: proc(
	server: ^TestServer,
	state: ^State,
	account: TestDeviceAccount,
	all: [][]u8,
	removal: common.DeviceListName,
) {
	requests := sentTo(server.serverID)
	for index := len(sends) - 1; index >= 0; index -= 1 {
		if sends[index].serverID == server.serverID {
			ordered_remove(&sends, index)
		}
	}
	for &send in requests {
		bundle, hasBundle := send.bundle.?
		switch send.kind {
		case .Fetch:
			TestServer_sendKeys(server^, state, account)
		case .StoreLists:
			wasNew := false
			for list in all {
				name := testListName(list)
				if slice.contains(send.names[:send.count], name) &&
				   !TestServer_has(server^, name) {
					append(&server.lists, list)
					server.removal = name == removal ? name : server.removal
					wasNew = true
				}
			}
			accepted := !hasBundle || TestServer_store(server, bundle)
			receiveLists(state, server.serverID, .Stored)
			if !accepted {
				message := common.ENCRYPTION_KEY_LISTS_MESSAGE
				State_transportProtocolError(state, server.serverID, message)
			}
			if wasNew {
				event := ClientTransportRuntimeEvent {
					kind       = .UserDevicesChanged,
					serverID   = server.serverID,
					peerUserID = SELF,
				}
				State_applyRuntimeEvent(state, &event)
			}
		case .Publish:
			if !TestServer_store(server, bundle) {
				message := common.ENCRYPTION_KEY_LISTS_MESSAGE
				State_transportProtocolError(state, server.serverID, message)
			}
		case .HeldKeys, .Confirm:
		}
	}
}

// A removal that one server tells of brings a new key, and every other server gets it, with the
// list: which older keys there are first, so that nothing that is sealed for them is missed, then
// the list, and the bundle only when the server has that. Also when another list went to them just
// before, so that this one has to wait.
@(test)
testARemovalBringsEveryServerANewBundle :: proc(t: ^testing.T) {
	bridgesBegin(t)
	for addedBefore in ([2]bool{false, true}) {
		what := addedBefore ? "after an addition" : "alone"
		state := listedState()
		defer State_deinit(&state)
		account := accountOf(&state)
		laptop := TestDeviceAccount_add(&account, 2_000)
		all := make([dynamic][]u8, context.temp_allocator)
		append(&all, TestDeviceAccount_list(account, 2_000))
		learn(&state, all[0])
		others: [2]TestServer
		for serverID, index in ([3]int{SERVER_B, SERVER_C, SERVER_A}) {
			connectKnown(&state, serverID)
			if serverID != SERVER_A {
				server := &others[index]
				server.serverID = serverID
				server.lists = make([dynamic][]u8, context.temp_allocator)
				append(&server.lists, all[0])
				TestServer_answer(server, &state, account, all[:], {})
				TestServer_sendKeys(server^, &state, account)
			}
		}
		first := currentKey(&state)
		playOthers :: proc(
			state: ^State,
			others: []TestServer,
			account: TestDeviceAccount,
			all: [][]u8,
			removal: common.DeviceListName,
			seconds: int,
		) {
			for _ in 0 ..< seconds {
				for &server in others {
					TestServer_answer(&server, state, account, all, removal)
				}
				state.e2eeNowOverrideMS += 1_000
				State_e2eeTick(state)
			}
		}
		if addedBefore {
			TestDeviceAccount_add(&account, 2_500)
			append(&all, TestDeviceAccount_list(account, 2_500))
			receiveLists(&state, SERVER_A, .Fetched, all[1])
			playOthers(&state, others[:], account, all[:], {}, 2)
			for &server in others {
				testing.expect(t, TestServer_has(server, testListName(all[1])), "expected the tablet")
				TestServer_answer(&server, &state, account, all[:], {})
			}
		}

		TestDeviceAccount_remove(&account, laptop, 3_000)
		removal := TestDeviceAccount_list(account, 3_000)
		append(&all, removal)
		clear(&sends)
		receiveLists(&state, SERVER_A, .Fetched, removal)
		second := currentKey(&state)
		testing.expectf(t, second != first, "%s: expected a new encryption key", what)
		testing.expect(t, Config_hasDeviceLists(state.config, {removal}), "expected the list kept")
		for serverID in ([3]int{SERVER_A, SERVER_B, SERVER_C}) {
			heard := false
			for send in sentTo(serverID) {
				heard ||= send.kind == .HeldKeys && send.count == 1
				bundle, hasBundle := send.bundle.?
				testing.expectf(
					t,
					!hasBundle || (heard && bundle.encryptionPublicKey == second),
					"%s: expected no old key for server %d, and the older ones named first",
					what,
					serverID,
				)
			}
			testing.expectf(t, heard, "%s: expected server %d to hear of it", what, serverID)
		}
		playOthers(&state, others[:], account, all[:], testListName(removal), 10)
		for server in others {
			testing.expectf(
				t,
				server.removal != {} && server.bundle.encryptionPublicKey == second,
				"%s: expected the removal and the new key on server %d",
				what,
				server.serverID,
			)
			testing.expectf(t, server.refused == 0, "%s: got %d refused", what, server.refused)
		}

		// The next session of either says it before anything else.
		clear(&sends)
		connectKnown(&state, SERVER_A, 2, 1)
		sent := expectSent("the next session", SERVER_A, .HeldKeys, .Confirm, .Publish)
		testing.expect(t, keyOf(sent[2]) == second, "expected the new key")
		testing.expect(t, isNamed(sent[2], {testListName(removal)}), "expected the removal named")
	}
}

// A server that refuses the bundle for the lists it names, for instance because another computer
// removed one a moment ago, is asked what it has after a pause, and then gets it. The user reads
// nothing about it, and what else is on its way goes on.
@(test)
testABundleRefusedForItsListsGoesOutAgain :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	account := accountOf(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	both := TestDeviceAccount_list(account, 2_000)
	learn(&state, both)
	first := currentKey(&state)
	server := TestServer {
		serverID = SERVER_A,
		lists    = make([dynamic][]u8, context.temp_allocator),
	}
	append(&server.lists, both)
	connectKnown(&state, SERVER_A)
	TestServer_answer(&server, &state, account, {both}, {})
	TestServer_sendKeys(server, &state, account)

	TestDeviceAccount_remove(&account, laptop, 3_000)
	removal := TestDeviceAccount_list(account, 3_000)
	append(&server.lists, removal)
	server.removal = testListName(removal)
	State_setChatStatus(&state, "")
	State_transportProtocolError(&state, SERVER_A, common.ENCRYPTION_KEY_LISTS_MESSAGE)
	expectSent("refused", SERVER_A)
	testing.expect(t, !State_ownDevicesReady(&state, SERVER_A), "expected the answer waited for")
	testing.expect_value(t, state.chat_status_message, "")
	state.e2eeNowOverrideMS += 5_000
	State_e2eeTick(&state)
	expectSent("after the pause", SERVER_A, .Fetch)
	TestServer_answer(&server, &state, account, {both, removal}, server.removal)
	sent := expectSent("the answer", SERVER_A, .HeldKeys, .Publish)
	testing.expect(
		t,
		keyOf(sent[1]) == currentKey(&state) && keyOf(sent[1]) != first,
		"expected the new key",
	)
	testing.expect(t, isNamed(sent[1], {server.removal}), "expected the removal named")
}

// Removing a computer: list and bundle go out in one packet, and a server that was not connected
// gets them with its next session.
@(test)
testRemovingADeviceReachesEveryServer :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	account := accountOf(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	learn(&state, TestDeviceAccount_list(account, 2_000))
	connectKnown(&state, SERVER_B)
	lost := ClientTransportRuntimeEvent {
		kind     = .Disconnected,
		serverID = SERVER_B,
	}
	State_applyRuntimeEvent(&state, &lost)
	connectKnown(&state, SERVER_A)
	known := namesOf(&state)
	first := currentKey(&state)
	clear(&sends)

	testing.expect_value(t, State_removeDevice(&state, account.first.key), DeviceChange.NotPossible)
	testing.expect_value(t, State_removeDevice(&state, testDevice().key), DeviceChange.NotPossible)
	testing.expect_value(t, len(sends), 0)
	testing.expect_value(t, State_removeDevice(&state, laptop.key), DeviceChange.Done)
	names := namesOf(&state)
	testing.expect(t, len(names) == 1 && names[0] != known[0], "expected one new list")
	sent := expectSent("the removal", SERVER_A, .HeldKeys, .StoreLists)
	testing.expect(t, sent[1].count == 1 && sent[1].names[0] == names[0], "expected the new list")
	testing.expect(
		t,
		isNamed(sent[1], names[:]) &&
		keyOf(sent[1]) != first &&
		keyOf(sent[1]) == currentKey(&state),
		"expected the new key with it",
	)

	// Once more, it is removed already: nothing changes and nothing goes out.
	second := currentKey(&state)
	clear(&sends)
	testing.expect_value(t, State_removeDevice(&state, laptop.key), DeviceChange.Done)
	testing.expect(t, currentKey(&state) == second, "expected no other key")
	testing.expect(t, slice.equal(namesOf(&state)[:], names[:]), "expected no other list")
	testing.expect_value(t, len(sends), 0)

	connect(&state, SERVER_B, {known, 1, 0})
	sent = expectSent("the other server", SERVER_B, .HeldKeys, .Confirm, .StoreLists)
	testing.expect(t, isNamed(sent[2], names[:]), "expected the same there")

	// The last computer stays.
	testing.expect(
		t,
		State_ownDeviceStanding(&state) == .Active &&
		State_becomeDevice(&state, {account.first.key}) == .Done,
		"expected another device in the place of the first",
	)
	own, _ := Config_deviceKey(state.config)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	testing.expect_value(t, len(State_activeDevices(&state, &buffer)), 1)
	testing.expect_value(t, State_removeDevice(&state, own), DeviceChange.NotPossible)
	testing.expect_value(t, State_ownDeviceStanding(&state), OwnDeviceStanding.Active)
}

// Without the config on the disk nothing that names a removal is published, and the client tries
// again.
@(test)
testNothingIsPublishedBeforeTheConfigIsSaved :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		testSkipped("only on Linux")
		return
	}
	bridgesBegin(t)
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	dir := configTestCreateTempDir("haychat_device_changes")
	defer configTestRemovePathIfExists(dir)
	XDG_CONFIG_HOME = dir

	state := listedState()
	defer State_deinit(&state)
	state.persistConfig = true
	defer state.persistConfig = false
	account := accountOf(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	before := TestDeviceAccount_list(account, 2_000)
	learn(&state, before)
	connectKnown(&state, SERVER_A)
	first := currentKey(&state)
	TestDeviceAccount_remove(&account, laptop, 3_000)
	removal := TestDeviceAccount_list(account, 3_000)

	// A file where the directory should be.
	blocked := fmt.tprintf("%s/haychat", dir)
	os.remove_all(blocked)
	assert(os.write_entire_file(blocked, "in the way") == nil, "expected the file written")
	clear(&sends)
	receiveLists(&state, SERVER_A, .Fetched, removal)
	testing.expect(t, currentKey(&state) == first, "expected nothing changed")
	testing.expect(t, state.chat_status_message == DEVICE_CHANGE_NOT_SAVED_TEXT, "expected it said")
	testing.expect_value(t, State_removeDevice(&state, laptop.key), DeviceChange.NotSaved)
	testing.expect_value(t, State_becomeDevice(&state), DeviceChange.NotSaved)
	answer := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER_A,
	}
	append(&answer.userDeviceLists, common.UserDeviceList{SELF, slice.clone(removal)})
	server, _ := State_serverConfig(&state, SERVER_A)
	serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	bundle, _ := Config_deviceKeyBundle(state.config, serverKey, testListNames(before))
	append(
		&answer.userKeys,
		common.UserKeyBundle_fromDeviceKeyBundle(bundle, TestDeviceAccount_key(account), SELF),
	)
	State_applyRuntimeEvent(&state, &answer)
	ClientTransportRuntimeEvent_deinit(&answer)
	for send in sends {
		testing.expect(t, send.kind == .Fetch, "expected nothing signed for the server")
	}

	os.remove(blocked)
	clear(&sends)
	state.e2eeNowOverrideMS += DEVICE_CHANGE_RETRY_MS
	State_e2eeTick(&state)
	second := currentKey(&state)
	testing.expect(t, second != first, "expected the new key once it could be saved")
	sent := expectSent("the retry", SERVER_A, .HeldKeys, .Publish)
	testing.expect(t, keyOf(sent[1]) == second, "expected the new key published")
	saved, _, err := readConfigFile(fmt.tprintf("%s/config.json", blocked))
	defer Config_deinit(&saved)
	testing.expect(
		t,
		err.kind == .None &&
		Config_encryptionKeyID(saved) == Config_encryptionKeyID(state.config) &&
		len(saved.older_encryption_keys) == 1 &&
		Config_hasDeviceLists(saved, {removal}),
		"expected all of it in the file",
	)
}

@(private = "file")
Change :: enum {
	LearnsRemoval, // Another computer removed the laptop
	RemovesLaptop,
	BecomesDevice,
}

// The client as it starts again from what is on the disk.
@(private = "file")
startedAgain :: proc(path: string) -> State {
	saved, found, err := readConfigFile(path)
	assert(found && err.kind == .None, fmt.tprintf("expected the config, got %v", err))
	defer Config_deinit(&saved)
	state := State_initFromConfig(saved)
	delete(state.keyStoreDir)
	state.keyStoreDir = ""
	state.selected_server_id = SERVER_A
	state.e2eeNowOverrideMS = 1_000_000
	return state
}

// The client ends at every step of the write that a change makes, and right after it, before
// anything went to a server. The profile then is the old one or the new one, never something in
// between, it still has the key that others sealed for, and its next sign-in tells the server all
// that the server does not know (sections 10.3 and 10.5).
@(test)
testAClientThatEndsInAChangeGoesOn :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		testSkipped("only on Linux")
		return
	}
	bridgesBegin(t)
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	dir := configTestCreateTempDir("haychat_device_crash")
	defer configTestRemovePathIfExists(dir)
	XDG_CONFIG_HOME = dir
	path := fmt.tprintf("%s/haychat/config.json", dir)

	@(thread_local)
	endsAt: Maybe(FileWriteStep)
	defer fileWriteTestHook = nil
	steps := []Maybe(FileWriteStep){.Create, .Mode, .Write, .Flush, .Rename, nil}
	for change in Change {
		for step in steps {
			what := fmt.tprintf("%v, %v", change, step)
			state := listedState()
			state.persistConfig = true
			account := accountOf(&state)
			laptop := TestDeviceAccount_add(&account, 2_000)
			both := TestDeviceAccount_list(account, 2_000)
			learn(&state, both)
			assert(saveConfig(state.config), "expected the profile on the disk")
			before := keyBackupTestReadFile(path)
			connectKnown(&state, SERVER_A)
			first := Config_encryptionKeyID(state.config)
			serverHas := namesOf(&state)
			server, _ := State_serverConfig(&state, SERVER_A)
			serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
			bundle, _ := Config_deviceKeyBundle(state.config, serverKey, testListNames(both))
			TestDeviceAccount_remove(&account, laptop, 3_000)
			removal := TestDeviceAccount_list(account, 3_000)

			endsAt = step
			fileWriteTestHook = proc(step: FileWriteStep, _: string) -> bool {
				return step == endsAt
			}
			switch change {
			case .LearnsRemoval:
				receiveLists(&state, SERVER_A, .Fetched, removal)
			case .RemovesLaptop:
				State_removeDevice(&state, laptop.key)
			case .BecomesDevice:
				State_becomeDevice(&state)
			}
			fileWriteTestHook = nil
			state.persistConfig = false
			State_deinit(&state)

			isOld := slice.equal(keyBackupTestReadFile(path), before)
			testing.expectf(t, isOld == (step != nil), "%s: expected one or the other", what)
			next := startedAgain(path)
			defer State_deinit(&next)
			clear(&sends)
			connect(&next, SERVER_A, {serverHas, 1, 0})
			held := Config_heldKeys(next.config)
			append(&held, Config_encryptionKeyID(next.config))
			testing.expectf(t, slice.contains(held[:], first), "%s: expected the key kept", what)
			if isOld {
				expectSent(what, SERVER_A, .Confirm, .Publish)
				continue
			}
			// The server named a list that the profile has not kept, so it is asked what it has.
			next.e2eeNowOverrideMS += E2EE_KEY_ANSWER_TIMEOUT_MS
			State_e2eeTick(&next)
			sent := expectSent(what, SERVER_A, .HeldKeys, .Confirm, .Fetch)
			testing.expectf(t, sent[0].count == 1, "%s: expected the older key named", what)
			answer := ClientTransportRuntimeEvent {
				kind     = .UserKeysReceived,
				serverID = SERVER_A,
			}
			append(&answer.userDeviceLists, common.UserDeviceList{SELF, slice.clone(both)})
			accountKey := TestDeviceAccount_key(account)
			append(
				&answer.userKeys,
				common.UserKeyBundle_fromDeviceKeyBundle(bundle, accountKey, SELF),
			)
			State_applyRuntimeEvent(&next, &answer)
			ClientTransportRuntimeEvent_deinit(&answer)
			sent = expectSent(what, SERVER_A, .HeldKeys, .Confirm, .Fetch, .StoreLists)
			names := namesOf(&next)
			testing.expectf(t, sent[3].names[0] == names[0], "%s: expected the new list", what)
			receiveLists(&next, SERVER_A, .Stored)
			sent = expectSent(what, SERVER_A, .HeldKeys, .Confirm, .Fetch, .StoreLists, .Publish)
			testing.expectf(
				t,
				isNamed(sent[4], names[:]) &&
				keyOf(sent[4]) == currentKey(&next) &&
				Config_encryptionKeyID(next.config) != first,
				"%s: expected the new key published with them",
				what,
			)
			testing.expectf(
				t,
				State_ownDeviceStanding(&next) == .Active,
				"%s: expected this device on the list",
				what,
			)
		}
	}
}

// The key store hears of a removal before config.json does, and the client ends in between. The
// next start finds the list there: it is kept, with a new key, before anything is published.
@(test)
testAClientThatEndsBetweenPinAndProfile :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		testSkipped("only on Linux")
		return
	}
	bridgesBegin(t)
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	dir := configTestCreateTempDir("haychat_device_pin_crash")
	defer configTestRemovePathIfExists(dir)
	XDG_CONFIG_HOME = dir
	path := fmt.tprintf("%s/haychat/config.json", dir)
	keys := fmt.tprintf("%s/haychat/keys", dir)
	defer fileWriteTestHook = nil

	state := listedState()
	state.persistConfig = true
	state.keyStoreDir = strings.clone(keys)
	account := accountOf(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	both := TestDeviceAccount_list(account, 2_000)
	learn(&state, both)
	assert(saveConfig(state.config), "expected the profile on the disk")
	before := keyBackupTestReadFile(path)
	connectKnown(&state, SERVER_A)
	first := currentKey(&state)
	firstID := Config_encryptionKeyID(state.config)
	TestDeviceAccount_remove(&account, laptop, 3_000)
	removal := TestDeviceAccount_list(account, 3_000)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return strings.has_suffix(path, "config.json")
	}
	clear(&sends)
	receiveLists(&state, SERVER_A, .Fetched, removal)
	for send in sentTo(SERVER_A) {
		_, hasBundle := send.bundle.?
		testing.expect(t, !hasBundle, "expected nothing published")
	}
	fileWriteTestHook = nil
	state.persistConfig = false
	State_deinit(&state)
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected the old profile")

	next := startedAgain(path)
	defer State_deinit(&next)
	next.keyStoreDir = strings.clone(keys)
	next.persistConfig = true
	defer next.persistConfig = false
	testing.expect(t, currentKey(&next) == first, "expected the old key on the disk")
	clear(&sends)
	serverHas := make([dynamic]common.DeviceListName, context.temp_allocator)
	append(&serverHas, testListName(both))
	connect(&next, SERVER_A, {serverHas, 1, 0})
	testing.expect(t, Config_hasDeviceLists(next.config, {removal}), "expected the list kept")
	testing.expect(t, currentKey(&next) != first, "expected a new key")
	heard, published := false, false
	for send in sentTo(SERVER_A) {
		heard ||= send.kind == .HeldKeys && send.count == 1
		if _, hasBundle := send.bundle.?; hasBundle {
			published = true
			testing.expect(t, heard, "expected the older key named before")
			testing.expect(t, keyOf(send) == currentKey(&next), "expected only the new key")
			testing.expect(t, isNamed(send, {testListName(removal)}), "expected the removal named")
		}
	}
	testing.expect(t, published, "expected the new key published")
	saved, _, err := readConfigFile(path)
	defer Config_deinit(&saved)
	held := Config_heldKeys(saved)
	testing.expect(
		t,
		err.kind == .None &&
		slice.contains(held[:], firstID) &&
		Config_hasDeviceLists(saved, {removal}),
		"expected all of it in the profile",
	)
}

// The first time a copy is found it becomes a device by itself: every session starts again with
// the new key, which can open what the old one could, and what was queued stays.
@(test)
testACopyBecomesADeviceByItself :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	connectKnown(&state, SERVER_A)
	connectKnown(&state, SERVER_B)
	first := currentKey(&state)
	accountDevice, _ := Config_deviceKey(state.config)
	draftOf :: proc(state: ^State) -> ^[dynamic]u8 {
		cache := State_serverDirectCache(state, SERVER_A)
		return &ServerDirectCache_conversationCache(cache, 7).draft
	}
	append(draftOf(&state), "half a sentence")

	// The number is the one that this profile confirmed: no copy.
	connectKnown(&state, SERVER_A, 2, 1)
	testing.expect(t, !state.config.device.isSet, "expected no change without a copy")
	clear(&sends)
	connectKnown(&state, SERVER_A, 9, 8)
	deviceKey, _ := Config_deviceKey(state.config)
	testing.expect(t, deviceKey != accountDevice, "expected a key of its own")
	testing.expect(t, currentKey(&state) != first, "expected a new encryption key")
	testing.expect_value(t, len(sends), 0)
	for transport in state.serverTransports {
		testing.expect(t, transport.clientDeviceKey == deviceKey, "expected new sessions")
		testing.expect(t, len(transport.deviceLists) == 1, "expected the list to go along")
		testing.expect(t, !State_isServerConnected(&state, transport.serverID), "expected them new")
	}
	testing.expect_value(t, string(draftOf(&state)[:]), "half a sentence")
	testing.expect(
		t,
		Config_ownDeviceIndex(state.config, deviceKey) < 0,
		"expected the user to be told of it",
	)

	// It can only happen once. The next time the user is asked.
	connectKnown(&state, SERVER_A)
	expectSent("the new device", SERVER_A, .HeldKeys, .Confirm, .Publish)
	clear(&sends)
	connectKnown(&state, SERVER_A, 40, 39)
	again, _ := Config_deviceKey(state.config)
	testing.expect(t, again == deviceKey, "expected the same device")
	testing.expect_value(t, state.ownDevices.copyServerID, SERVER_A)
	expectSent("a second copy", SERVER_A, .HeldKeys, .Publish)
}

// The other sign of a copy: the original changed its keys, and the server refuses this one's.
@(test)
testACopyWithOlderKeysBecomesADevice :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	connectKnown(&state, SERVER_A)
	first := Config_encryptionKeyID(state.config)
	State_transportProtocolError(&state, SERVER_A, common.ENCRYPTION_KEY_OLDER_MESSAGE)
	testing.expect(t, state.config.device.isSet, "expected a key of its own")
	testing.expect(t, Config_heldKeys(state.config)[0] == first, "expected the old key kept")
	testing.expect(t, !State_isServerConnected(&state, SERVER_A), "expected a new session")
	testing.expect_value(t, state.ownDevices.copyServerID, 0)
}

// Another device of the account has this one's encryption key: it makes a new one, tells every
// server and goes on opening with the old one. A server that says so of every key gets one a day at
// most, over sessions and starts of the client, and the user reads the rest.
@(test)
testAKeyThatAnotherDeviceHasIsReplaced :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	setKeyMadeAt(&state, deviceNow() - SHARED_KEY_PAUSE_SECONDS)
	connectKnown(&state, SERVER_A)
	connectKnown(&state, SERVER_B)
	first, firstID := currentKey(&state), Config_encryptionKeyID(state.config)
	server := TestServer {
		serverID = SERVER_B,
		lists    = make([dynamic][]u8, context.temp_allocator),
	}
	append(&server.lists, ..Config_deviceListBytes(state.config)[:])
	TestServer_answer(&server, &state, accountOf(&state), nil, {})
	TestServer_sendKeys(server, &state, accountOf(&state))
	clear(&sends)
	State_setChatStatus(&state, "")
	refusal :: common.ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE
	State_transportProtocolError(&state, SERVER_B, refusal)
	second := currentKey(&state)
	testing.expect(t, second != first, "expected a new key")
	testing.expect(t, Config_heldKeys(state.config)[0] == firstID, "expected the old one kept")
	sent := expectSent("the refusal", SERVER_B, .HeldKeys, .Publish)
	testing.expect(t, keyOf(sent[1]) == second, "expected the new one published")
	testing.expect_value(t, state.chat_status_message, "")
	testing.expect(t, sentTo(SERVER_A)[0].kind == .HeldKeys, "expected the other server told")

	clear(&sends)
	State_transportProtocolError(&state, SERVER_B, refusal)
	testing.expect(t, currentKey(&state) == second, "expected no other key")
	testing.expect_value(t, state.chat_status_message, refusal)

	isRefused :: proc(state: ^State) -> bool {
		before := currentKey(state)
		State_setChatStatus(state, "")
		connectKnown(state, SERVER_B)
		State_transportProtocolError(state, SERVER_B, refusal)
		return currentKey(state) == before && state.chat_status_message == refusal
	}
	for _ in 0 ..< 3 {
		testing.expect(t, isRefused(&state), "expected no other key in the next session")
	}
	next := State_initFromConfig(state.config)
	defer State_deinit(&next)
	delete(next.keyStoreDir)
	next.keyStoreDir = ""
	next.selected_server_id = SERVER_A
	next.e2eeNowOverrideMS = 1_000_000
	testing.expect(t, isRefused(&next), "expected no other key after a start")
	testing.expect_value(t, len(next.config.older_encryption_keys), 1)
	setKeyMadeAt(&next, deviceNow() + SHARED_KEY_PAUSE_SECONDS)
	testing.expect(t, isRefused(&next), "expected none while the key is from the future")
	setKeyMadeAt(&next, deviceNow() - SHARED_KEY_PAUSE_SECONDS)
	testing.expect(t, !isRefused(&next), "expected another one a day later")
	testing.expect_value(t, len(next.config.older_encryption_keys), 2)
}

// The two answers to the question about a copy.
@(test)
testTheUserSaysWhatACopyIs :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	assert(State_becomeDevice(&state) == .Done, "expected a device")
	deviceKey, _ := Config_deviceKey(state.config)
	connectKnown(&state, SERVER_A)
	connectKnown(&state, SERVER_A, 9, 8)
	testing.expect_value(t, state.ownDevices.copyServerID, SERVER_A)

	// This is the only one: the server's number counts from now on, and the question rests.
	clear(&sends)
	testing.expect_value(t, State_answerCopyQuestion(&state, false), DeviceChange.Done)
	testing.expect_value(t, state.ownDevices.copyServerID, 0)
	sent := expectSent("the only one", SERVER_A, .Confirm)
	testing.expect_value(t, sent[0].number, 9)
	connectKnown(&state, SERVER_A, 21, 20)
	testing.expect_value(t, state.ownDevices.copyServerID, 0)
	server, _ := State_serverConfig(&state, SERVER_A)
	testing.expect(t, server.copy_question_after > e2eeNowUnix(), "expected a time in the config")

	// The server has a newer key of this very device: nothing encrypted until the answer.
	server.copy_question_after = 0
	clear(&sends)
	State_transportProtocolError(&state, SERVER_A, common.ENCRYPTION_KEY_OLDER_MESSAGE)
	testing.expect_value(t, state.ownDevices.copyServerID, SERVER_A)
	testing.expect(t, !State_ownDevicesReady(&state, SERVER_A), "expected messages to wait")
	testing.expect(t, State_ownKeyOutdated(&state, SERVER_A), "expected rooms to wait")
	expectSent("while it is asked", SERVER_A)
	testing.expect_value(t, State_answerCopyQuestion(&state, false), DeviceChange.Done)
	expectSent("the only one", SERVER_A, .Publish)
	testing.expect(t, !State_ownKeyOutdated(&state, SERVER_A), "expected messages to go on")

	// The server says it again. For a day the answer holds, and the keys are signed as of now.
	signedAt := state.config.encryption_key_created_at
	connectKnown(&state, SERVER_A, 22, 21)
	clear(&sends)
	State_transportProtocolError(&state, SERVER_A, common.ENCRYPTION_KEY_OLDER_MESSAGE)
	testing.expect_value(t, state.ownDevices.copyServerID, 0)
	testing.expect(t, !State_ownKeyOutdated(&state, SERVER_A), "expected no message to wait")
	expectSent("the answer still holds", SERVER_A, .Publish)
	testing.expect(t, state.config.encryption_key_created_at > signedAt, "expected a newer time")
	// After it, or with an answer from the future, the user is asked again.
	answered := server.copy_question_after
	for after in ([?]i64{answered - COPY_QUESTION_KEY_PAUSE_SECONDS, answered + 1_000}) {
		server.copy_question_after = after
		connectKnown(&state, SERVER_A, 23, 22)
		testing.expect_value(t, state.ownDevices.copyServerID, 0)
		clear(&sends)
		State_transportProtocolError(&state, SERVER_A, common.ENCRYPTION_KEY_OLDER_MESSAGE)
		testing.expect_value(t, state.ownDevices.copyServerID, SERVER_A)
		testing.expect(t, State_ownKeyOutdated(&state, SERVER_A), "expected messages to wait")
		testing.expect_value(t, State_answerCopyQuestion(&state, false), DeviceChange.Done)
	}

	// Yes, there is another one.
	server.copy_question_after = 0
	connectKnown(&state, SERVER_A, 41, 40)
	testing.expect_value(t, State_answerCopyQuestion(&state, true), DeviceChange.Done)
	other, _ := Config_deviceKey(state.config)
	testing.expect(t, other != deviceKey, "expected another device")
	testing.expect(t, Config_ownDeviceIndex(state.config, other) >= 0, "expected it known")
	testing.expect_value(t, len(State_ownDeviceLists(&state).devices), 3)
}

// The five places are taken: the user says which computer goes, and it goes in the same list.
@(test)
testTheUserSaysWhichComputerGoes :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	account := accountOf(&state)
	others: [4]TestDevice
	for &device, index in others {
		device = TestDeviceAccount_add(&account, 2_000 + u64(index))
	}
	learn(&state, TestDeviceAccount_list(account, 2_010))
	testing.expect_value(t, State_becomeDevice(&state), DeviceChange.TooManyActive)
	testing.expect(t, !state.config.device.isSet, "expected nothing changed")
	state.ownDevices.copyServerID = SERVER_A
	testing.expect_value(t, State_answerCopyQuestion(&state, true), DeviceChange.TooManyActive)
	testing.expect(t, state.ownDevices.choosing, "expected the user asked which one goes")
	testing.expect_value(t, State_becomeDevice(&state, {others[1].key}), DeviceChange.Done)
	testing.expect(t, !state.ownDevices.choosing, "expected the question answered")
	testing.expect_value(t, State_ownDeviceStanding(&state), OwnDeviceStanding.Active)
	testing.expect_value(t, len(state.config.device_lists), 1)
	known := State_ownDeviceLists(&state)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := common.activeDevices(known.accountKey, known.devices[:], &buffer)
	testing.expect_value(t, len(active), 5)
	for device in active {
		testing.expect(t, device.deviceKey != others[1].key, "expected that one gone")
	}
}

// A server that refuses this computer is believed as far as the account's own lists go.
@(test)
testARefusalIsCheckedByItsLists :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	assert(State_becomeDevice(&state) == .Done, "expected a device")
	account := accountOf(&state)
	own := TestDevice {
		key = state.config.device.publicKey,
	}
	refuse :: proc(state: ^State, refusal: common.DeviceRefusal, lists: ..[]u8) {
		event := ClientTransportRuntimeEvent {
			kind          = .SessionEnded,
			serverID      = SERVER_A,
			failureKind   = .DeviceRefused,
			message       = strings.clone(common.deviceRefusalMessage(refusal)),
			deviceRefusal = refusal,
		}
		for list in lists {
			append(&event.deviceLists, slice.clone(list))
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	connectKnown(&state, SERVER_A)
	refuse(&state, .Removed)
	testing.expect_value(t, State_ownDeviceStanding(&state), OwnDeviceStanding.Active)
	stranger := testDeviceAccount(5)
	refuse(&state, .Removed, TestDeviceAccount_list(stranger, 3_000))
	testing.expect_value(t, State_ownDeviceStanding(&state), OwnDeviceStanding.Active)

	keyID := Config_encryptionKeyID(state.config)
	TestDeviceAccount_remove(&account, own, deviceNow())
	refuse(&state, .Removed, TestDeviceAccount_list(account, deviceNow()))
	testing.expect_value(t, State_ownDeviceStanding(&state), OwnDeviceStanding.Removed)
	testing.expect(t, Config_encryptionKeyID(state.config) == keyID, "expected no key for its own")

	// Added again it is another device, and has all its keys.
	testing.expect_value(t, State_becomeDevice(&state), DeviceChange.Done)
	testing.expect_value(t, State_ownDeviceStanding(&state), OwnDeviceStanding.Active)
	testing.expect_value(t, len(state.config.older_encryption_keys), 2)
}

// A computer that is gone, as the user said when they restored a backup, is removed once this one
// has what was sent to them, or after the patience when a server keeps it waiting.
@(test)
testAComputerThatIsGoneIsRemovedAfterTheSync :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	account := accountOf(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	tablet := TestDeviceAccount_add(&account, 2_001)
	learn(&state, TestDeviceAccount_list(account, 2_001))
	for device in ([2]TestDevice{laptop, tablet}) {
		assert(Config_nameDevice(&state.config, device.key, "Gone"), "expected it named")
		Config_setDeviceGone(&state.config, device.key)
	}
	isActive :: proc(state: ^State, device: TestDevice) -> bool {
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		known := State_ownDeviceLists(state)
		for entry in common.activeDevices(known.accountKey, known.devices[:], &buffer) {
			if entry.deviceKey == device.key {
				return true
			}
		}
		return false
	}
	testing.expect(t, !State_ownDevicesTick(&state), "expected nothing without a session")
	connectKnown(&state, SERVER_A)
	serverSync := new(ServerMessageSync)
	serverSync.serverID = SERVER_A
	serverSync.isOn = true
	append(&state.messageSyncs, serverSync)
	clear(&sends)
	testing.expect(t, !State_ownDevicesTick(&state), "expected it to wait for the sync")
	testing.expect(t, isActive(&state, laptop) && len(sends) == 0, "expected nothing removed")

	serverSync.roomsListed = true
	testing.expect(t, State_ownDevicesTick(&state), "expected the removal")
	testing.expect(t, !isActive(&state, laptop) && isActive(&state, tablet), "expected the first")
	expectSent("the removal", SERVER_A, .HeldKeys, .StoreLists)
	index := Config_ownDeviceIndex(state.config, laptop.key)
	testing.expect(t, !state.config.own_devices[index].gone, "expected nothing left to do for it")

	// The next one waits for its turn, and then until the patience is over.
	serverSync.roomsListed = false
	state.e2eeNowOverrideMS += DEVICE_CHANGE_RETRY_MS
	testing.expect(t, !State_ownDevicesTick(&state), "expected it to wait")
	state.e2eeNowOverrideMS += OWN_DEVICE_GONE_PATIENCE_MS
	testing.expect(t, State_ownDevicesTick(&state), "expected the removal")
	testing.expect(t, !isActive(&state, tablet), "expected the second gone too")

	// One that somebody else removed is only forgotten.
	Config_setDeviceGone(&state.config, tablet.key)
	clear(&sends)
	state.e2eeNowOverrideMS += DEVICE_CHANGE_RETRY_MS
	testing.expect(t, State_ownDevicesTick(&state), "expected the mark gone")
	index = Config_ownDeviceIndex(state.config, tablet.key)
	testing.expect(t, !state.config.own_devices[index].gone, "expected nothing left to do")
	testing.expect_value(t, len(sends), 0)
	testing.expect(t, !State_ownDevicesTick(&state), "expected nothing more")
}

// What was compared on the first computer is that one's word on a copy of its profile that becomes
// a device of its own. It counts as before. The key stores are written before the config: if that
// does not work, or the client ends in between, the copy has its old key, and the marks are its
// own.
@(test)
testMarksOfACopyAreTheFirstComputers :: proc(t: ^testing.T) {
	bridgesBegin(t)
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("haychat_device_marks")
	defer configTestRemovePathIfExists(dir)
	defer fileWriteTestHook = nil
	start :: proc(config: Config, dir: string) -> State {
		state := State_initFromConfig(config)
		delete(state.keyStoreDir)
		state.keyStoreDir = strings.clone(dir)
		state.e2eeNowOverrideMS = 1_000_000
		return state
	}
	marks :: proc(state: ^State, serverID: int) -> (pin: KeyPin, isHere: bool) {
		e2ee, ok := State_e2eeEnsureStore(state, serverID)
		assert(ok && len(e2ee.store.pins) == 1, "expected the contact")
		pin = e2ee.store.pins[0]
		assert(KeyPin_isVerified(pin), "expected the mark to count")
		return pin, pin.verified && len(pin.sources) == 0
	}
	fresh := listedState()
	defer State_deinit(&fresh)
	state := start(fresh.config, dir)
	defer State_deinit(&state)
	first, _ := Config_deviceKey(state.config)
	for serverID in ([]int{SERVER_A, SERVER_B}) {
		e2ee, _ := State_e2eeEnsureStore(&state, serverID)
		bob := testDeviceAccount(9)
		bundle := testBundleOf(bob, bob.first, e2ee.store.serverPublicKey, 1_600)
		keyBackupTestPin(&e2ee.store, bob, {bundle}, verified = true)
		State_e2eeSaveStore(&state, e2ee)
	}

	// The second store cannot be written.
	@(thread_local)
	created: int
	created = 0
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		created += int(step == .Create)
		return step == .Create && created == 2
	}
	testing.expect_value(t, State_becomeDevice(&state), DeviceChange.NotSaved)
	fileWriteTestHook = nil
	stays, _ := Config_deviceKey(state.config)
	testing.expect(t, stays == first, "expected the old key kept")
	for serverID in ([]int{SERVER_A, SERVER_B}) {
		_, isHere := marks(&state, serverID)
		testing.expect(t, isHere, "expected the mark back as made here")
	}

	// The program ends after the stores and before the config.
	again := start(state.config, dir)
	before := Config_clone(state.config)
	defer Config_deinit(&before)
	testing.expect_value(t, State_becomeDevice(&again), DeviceChange.Done)
	State_deinit(&again)
	ended := start(before, dir)
	_, isHere := marks(&ended, SERVER_B)
	testing.expect(t, isHere, "expected the mark as made here with the old key")
	State_deinit(&ended)

	// The stores of servers that nobody has used yet in this run are changed too.
	last := start(before, dir)
	from := e2eeNowUnix()
	testing.expect_value(t, State_becomeDevice(&last), DeviceChange.Done)
	config := Config_clone(last.config)
	defer Config_deinit(&config)
	State_deinit(&last)
	copied := start(config, dir)
	defer State_deinit(&copied)
	for serverID in ([]int{SERVER_A, SERVER_B}) {
		pin, _ := marks(&copied, serverID)
		testing.expect(t, !pin.verified, "expected it no longer as made here")
		if testing.expect_value(t, len(pin.sources), 1) {
			source := pin.sources[0]
			testing.expect_value(t, source.deviceKey, first)
			testing.expect(t, source.verifiedAt >= from, "expected the day of the change")
			testing.expect_value(t, source.vouchedAt, 0)
		}
		told := KeyPin_ownContact(pin, {})
		testing.expect(
			t,
			told.flags == {.Verified} && told.viaCount == 1 && told.via[0] == first,
			"expected the others told whose word it is",
		)
	}
}
