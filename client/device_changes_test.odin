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
	if transport.serverID != SERVER_A && transport.serverID != SERVER_B {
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

// Two servers, not connected yet. The account has its first list.
@(private = "file")
listedState :: proc() -> State {
	servers := make([dynamic]Server, 0, 2, context.temp_allocator)
	for id in ([2]int{SERVER_A, SERVER_B}) {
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

// A removal that one server tells of brings a new key, and every server gets it: which older keys
// there are first, so that nothing that is sealed for them is missed.
@(test)
testARemovalBringsEveryServerANewBundle :: proc(t: ^testing.T) {
	bridgesBegin(t)
	state := listedState()
	defer State_deinit(&state)
	account := accountOf(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	learn(&state, TestDeviceAccount_list(account, 2_000))
	connectKnown(&state, SERVER_A)
	connectKnown(&state, SERVER_B)
	first := currentKey(&state)

	TestDeviceAccount_remove(&account, laptop, 3_000)
	removal := TestDeviceAccount_list(account, 3_000)
	clear(&sends)
	receiveLists(&state, SERVER_A, .Fetched, removal)
	second := currentKey(&state)
	testing.expect(t, second != first, "expected a new encryption key")
	testing.expect(t, Config_hasDeviceLists(state.config, {removal}), "expected the list kept")
	sent := sentTo(SERVER_A)
	testing.expect(t, sent[0].kind == .HeldKeys && sent[0].count == 1, "expected the older key said")
	for send in sent {
		testing.expect(t, send.kind != .Publish || keyOf(send) == second, "expected the new key")
	}
	sent = sentTo(SERVER_B)
	testing.expect(t, sent[0].kind == .HeldKeys && sent[0].count == 1, "expected the older key said")

	// The next session of either says it before anything else.
	clear(&sends)
	connectKnown(&state, SERVER_A, 2, 1)
	sent = expectSent("the next session", SERVER_A, .HeldKeys, .Confirm, .Publish)
	testing.expect(t, keyOf(sent[2]) == second, "expected the new key")
	testing.expect(t, isNamed(sent[2], {testListName(removal)}), "expected it to name the removal")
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
	testing.expect_value(t, State_removeDevice(&state, laptop.key), DeviceChange.NotPossible)

	connect(&state, SERVER_B, {known, 1, 0})
	sent = expectSent("the other server", SERVER_B, .HeldKeys, .Confirm, .StoreLists)
	testing.expect(t, isNamed(sent[2], names[:]), "expected the same there")

	// The last computer stays.
	testing.expect(
		t,
		State_ownDeviceStanding(&state) == .Active &&
		State_becomeDevice(&state, {account.first.key}) == .Done &&
		State_removeDevice(&state, account.first.key) == .NotPossible,
		"expected this computer to be the only one",
	)
}

// Without the config on the disk nothing that names a removal is published, and the client tries
// again.
@(test)
testNothingIsPublishedBeforeTheConfigIsSaved :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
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

// The first time a copy is found it becomes a device by itself: every session starts again with
// the new key, which can open what the old one could, and what was queued stays.
@(test)
testACopyBecomesADeviceByItself :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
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
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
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

// The two answers to the question about a copy.
@(test)
testTheUserSaysWhatACopyIs :: proc(t: ^testing.T) {
	if !common.DEVICE_LISTS_ENABLED {
		return
	}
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
