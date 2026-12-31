package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// Client tests for sender chains in encrypted rooms (protocol 19, room_chains.odin, design
// 6.3-6.6, 12.3): alice and bob share an encrypted room whose log both verified; alice's first
// message waits for her chain's distribution, bob opens it from the distribution, a stale
// epoch sends again with a new chain, a missing chain is fetched and then requested, the sender
// answers only members of that epoch, and every failure is final. Protocol 20 (Full history,
// design 6.6): the inviter forwards what it holds, other members answer key requests, a
// forward is checked against the forwarder and the log, and From join rooms never forward.
// The bridge records what each state sent; the test plays the server.

ROOM_CHAIN_TEST_SERVER :: 975
ROOM_CHAIN_TEST_ALICE :: 51
ROOM_CHAIN_TEST_BOB :: 52
ROOM_CHAIN_TEST_CAROL :: 53
ROOM_CHAIN_TEST_ROOM :: 61
ROOM_CHAIN_TEST_OTHER_ROOM :: 62

roomChainSendBridgeTestMutex: sync.Mutex

// One request a state sent, with owned bytes.
RoomChainTestSent :: struct {
	request: RoomChainRequest,
	userID:  int, // The sending session's account
}

@(private = "file")
roomChainTestSent: [dynamic]RoomChainTestSent

// The transport takes no room request. Guarded by roomChainSendBridgeTestMutex.
@(private = "file")
roomChainTestSendFails: bool

@(private = "file")
roomChainTestBridge :: proc(transport: ^ClientServerTransport, request: RoomChainRequest) -> bool {
	if transport.serverID != ROOM_CHAIN_TEST_SERVER || roomChainTestSendFails {
		return false
	}
	copied := request
	if len(request.bytes) > 0 {
		copied.bytes = make([]u8, len(request.bytes))
		copy(copied.bytes, request.bytes)
	}
	append(&roomChainTestSent, RoomChainTestSent{copied, transport.authenticatedUserID})
	testNoteSigner(request.clientMessageID, request.signer)
	return true
}

// The entries that were sent to the server's member log, oldest first (owned), and how often the
// log was fetched. Guarded by roomLogSendBridgeTestMutex.
roomChainTestAppended: [dynamic][]u8
roomChainTestLogFetches: int

@(private = "file")
roomChainTestLogBridge :: proc(transport: ^ClientServerTransport, request: RoomLogRequest) -> bool {
	if transport.serverID != ROOM_CHAIN_TEST_SERVER {
		return false
	}
	switch request.kind {
	case .Append:
		append(&roomChainTestAppended, slice.clone(request.entry))
	case .Fetch:
		roomChainTestLogFetches += 1
	}
	return true
}

// The device lists that were uploaded, oldest first. Guarded by e2eeSendBridgeTestMutex.
roomChainTestUploads: [dynamic]common.DeviceListName

@(private = "file")
roomChainTestUploadBridge :: proc(
	transport: ^ClientServerTransport,
	lists: [][]u8,
	bundle: Maybe(common.DeviceKeyBundle),
) -> bool {
	if transport.serverID != ROOM_CHAIN_TEST_SERVER {
		return false
	}
	for list in lists {
		append(&roomChainTestUploads, testListName(list))
	}
	return true
}

// The accounts whose bundles were fetched, in order. Guarded by e2eeSendBridgeTestMutex.
roomChainTestFetched: [dynamic]int

@(private = "file")
roomChainTestFetchBridge :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	if transport.serverID != ROOM_CHAIN_TEST_SERVER {
		return false
	}
	append(&roomChainTestFetched, ..userIDs)
	return true
}

// Bundles published. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
roomChainTestPublishes: int

@(private = "file")
roomChainTestPublishBridge :: proc(
	transport: ^ClientServerTransport,
	bundle: common.DeviceKeyBundle,
) -> bool {
	if transport.serverID != ROOM_CHAIN_TEST_SERVER {
		return false
	}
	roomChainTestPublishes += 1
	return true
}

roomChainTestBegin :: proc(t: ^testing.T) {
	testHoldLock(t, &roomChainSendBridgeTestMutex)
	testHoldLock(t, &roomLogSendBridgeTestMutex)
	testHoldLock(t, &e2eeSendBridgeTestMutex, roomChainTestEnd)
	roomChainTestSendFails = false
	roomChainTestSameFrame = false
	roomChainSendBridge = roomChainTestBridge
	roomLogSendBridge = roomChainTestLogBridge
	e2eeFetchBridge = roomChainTestFetchBridge
	e2eeFetchDigestsBridge = testDigestsBridgeTakesAll
	e2eeFetchListsBridge = testListsBridgeTakesAll
	e2eeStoreListsBridge = roomChainTestUploadBridge
	e2eePublishBridge = roomChainTestPublishBridge
}

roomChainTestClear :: proc() {
	for sent in roomChainTestSent {
		delete(sent.request.bytes)
	}
	clear(&roomChainTestSent)
	for entry in roomChainTestAppended {
		delete(entry)
	}
	clear(&roomChainTestAppended)
	roomChainTestLogFetches = 0
	clear(&roomChainTestUploads)
}

roomChainTestEnd :: proc() {
	roomChainTestClear()
	delete(roomChainTestSent)
	roomChainTestSent = nil
	delete(roomChainTestAppended)
	roomChainTestAppended = nil
	delete(roomChainTestUploads)
	roomChainTestUploads = nil
	delete(roomChainTestFetched)
	roomChainTestFetched = nil
	roomChainSendBridge = ClientServerTransport_sendRoomChainRequest
	roomLogSendBridge = ClientServerTransport_sendRoomLogRequest
	e2eeFetchBridge = ClientServerTransport_fetchUserKeys
	e2eeFetchDigestsBridge = ClientServerTransport_fetchUserKeyDigests
	e2eeFetchListsBridge = ClientServerTransport_fetchDeviceLists
	e2eeStoreListsBridge = ClientServerTransport_storeDeviceLists
	e2eePublishBridge = ClientServerTransport_publishEncryptionKey
}

// The requests of kind sent so far, oldest first (borrowed).
roomChainTestOfKind :: proc(kind: RoomChainRequestKind) -> []RoomChainTestSent {
	found := make([dynamic]RoomChainTestSent, 0, 4, context.temp_allocator)
	for sent in roomChainTestSent {
		if sent.request.kind == kind {
			append(&found, sent)
		}
	}
	return found[:]
}

roomChainTestLast :: proc(kind: RoomChainRequestKind) -> RoomChainTestSent {
	found := roomChainTestOfKind(kind)
	assert(len(found) > 0, fmt.tprintf("expected a %v request", kind))
	return found[len(found) - 1]
}

roomChainTestState :: proc(serverKey: common.IdentityPublicKeyBytes, selfUserID: int) -> State {
	server := testDirectServer(ROOM_CHAIN_TEST_SERVER)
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
	testApplyConnectedAs(
		&state,
		ROOM_CHAIN_TEST_SERVER,
		selfUserID,
		selfUserID == ROOM_CHAIN_TEST_ALICE,
	)
	// The worker's transport carries the account too, for the bridge.
	state.serverTransports[0].authenticatedUserID = selfUserID
	state.recordRoomChainNotes = true
	state.recordMessageEditNotes = true
	return state
}

roomChainTestBundle :: proc(state: ^State, userID: int) -> common.UserKeyBundle {
	keyPair, bundle, ok := Config_encryptionKey(state.config)
	common.EncryptionKeyPair_wipe(&keyPair)
	assert(ok, "expected the test profile to have an encryption key")
	return common.UserKeyBundle_fromEncryptionKeyBundle(bundle, userID)
}

roomChainTestApply :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	testServerHandsOut(state, event)
	State_applyRuntimeEvent(state, event)
	ClientTransportRuntimeEvent_deinit(event)
	if !roomChainTestSameFrame {
		roomChainTestEndFrame(state)
	}
}

// What a frame does after its events, without the retries whose time has come
// (State_roomChainsTick).
roomChainTestEndFrame :: proc(state: ^State) {
	State_roomChainsReopenDue(state)
	State_roomChainsFinishFrame(state)
}

// The next events all come in one frame, whose end the test calls itself (roomChainTestEndFrame).
// Guarded by roomChainSendBridgeTestMutex.
roomChainTestSameFrame: bool

roomChainTestPin :: proc(state: ^State, bundles: ..common.UserKeyBundle) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	append(&event.userKeys, ..bundles)
	roomChainTestApply(state, &event)
}

// The bundle that state's computer publishes when it knows lists.
roomChainTestDeviceBundle :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
	userID: int,
	lists: ..[]u8,
) -> common.UserKeyBundle {
	bundle, ok := Config_deviceKeyBundle(state.config, serverKey, testListNames(..lists))
	account, accountOK := common.identityPublicKeyFromHex(state.config.public_key)
	assert(ok && accountOK, "expected the computer's bundle")
	return common.UserKeyBundle_fromDeviceKeyBundle(bundle, account, userID)
}

// ServerUserKeys: all that the server has of one account with several devices.
roomChainTestAnswer :: proc(
	state: ^State,
	userID: int,
	bundles: []common.UserKeyBundle,
	lists: ..[]u8,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	append(&event.userKeys, ..bundles)
	for list in lists {
		append(&event.userDeviceLists, common.UserDeviceList{userID, slice.clone(list)})
	}
	roomChainTestApply(state, &event)
}

@(private = "file")
roomChainTestName :: proc(userID: int) -> string {
	switch userID {
	case ROOM_CHAIN_TEST_ALICE:
		return "alice"
	case ROOM_CHAIN_TEST_BOB:
		return "bob"
	}
	return "carol"
}

roomChainTestListRoom :: proc(
	state: ^State,
	logVersion: int,
	history := common.RoomHistoryVisibility.FromJoin,
	roomIDs := []int{ROOM_CHAIN_TEST_ROOM},
	lastChangeID := 0,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .RoomListReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	for roomID in roomIDs {
		append(
			&event.rooms,
			common.RoomSummary {
				id = roomID,
				name = strings.clone("secret"),
				description = strings.clone(""),
				roomType = .ChatAndVoice,
				access = .AdminInvite,
				historyVisibility = history,
				encrypted = true,
				logVersion = logVersion,
				myPermissions = common.ROOM_PERMISSIONS_DEFAULT,
				lastChangeId = lastChangeID,
			},
		)
	}
	roomChainTestApply(state, &event)
}

roomChainTestDeliverLog :: proc(
	state: ^State,
	afterVersion, headVersion: int,
	entries: ..[]u8,
	roomID := ROOM_CHAIN_TEST_ROOM,
) {
	event := ClientTransportRuntimeEvent {
		kind            = .RoomLogReceived,
		serverID        = ROOM_CHAIN_TEST_SERVER,
		roomID          = roomID,
		logAfterVersion = afterVersion,
		logHeadVersion  = headVersion,
	}
	for entry in entries {
		copied := make([]u8, len(entry))
		copy(copied, entry)
		append(&event.logEntries, copied)
	}
	roomChainTestApply(state, &event)
}

// The next entry of the log that state has verified, by the server, with the list that it names.
// The bytes are in the temp allocator.
roomChainTestServerEntry :: proc(
	state: ^State,
	action: common.RoomLogAction,
	account: TestDeviceAccount,
	list: []u8 = nil,
) -> []u8 {
	verified := State_roomLogVerified(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	entry: common.RoomLogDeviceEntry
	entry.base = {
		roomID            = ROOM_CHAIN_TEST_ROOM,
		version           = verified.version + 1,
		prevHash          = verified.headHash,
		action            = action,
		targetUserID      = account.userID,
		targetIdentityKey = TestDeviceAccount_key(account),
		createdAt         = 1_731_600_000 + u64(verified.version),
	}
	if len(list) > 0 {
		entry.targetList = common.hashDeviceList(list)
	}
	return roomChainTestEncode(entry)
}

roomChainTestEncode :: proc(entry: common.RoomLogDeviceEntry) -> []u8 {
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	n, err := common.encodeRoomLogDeviceEntry(entry, buffer[:])
	assert(err == .None, fmt.tprintf("expected the log entry to encode, got %v", err))
	return slice.clone(buffer[:n], context.temp_allocator)
}

// Delivers one entry at the head of the log that every one of states has verified, with the list
// that it names (or none).
roomChainTestAppend :: proc(entry, list: []u8, states: ..^State) {
	for state in states {
		verified := State_roomLogVerified(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		version := verified.version
		event := ClientTransportRuntimeEvent {
			kind            = .RoomLogReceived,
			serverID        = ROOM_CHAIN_TEST_SERVER,
			roomID          = ROOM_CHAIN_TEST_ROOM,
			logAfterVersion = version,
			logHeadVersion  = version + 1,
		}
		append(&event.logEntries, slice.clone(entry))
		if len(list) > 0 {
			append(&event.logLists, slice.clone(list))
		}
		roomChainTestApply(state, &event)
		epoch := State_roomLogEpoch(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		assert(epoch == version + 1, fmt.tprintf("expected version %d, got %d", version + 1, epoch))
	}
}

// The server writes that account's devices are those of list.
roomChainTestSetDevices :: proc(account: TestDeviceAccount, list: []u8, states: ..^State) {
	SET_DEVICES :: common.RoomLogAction.SetDevices
	roomChainTestAppend(
		roomChainTestServerEntry(states[0], SET_DEVICES, account, list),
		list,
		..states,
	)
}

// A member log signed by alice: Create (alice joins and manages), then Add for each of adds.
// The entries are in the temp allocator.
roomChainTestLog :: proc(
	serverKey: common.IdentityPublicKeyBytes,
	alice: ^State,
	adds: []^State,
	addIDs: []int,
	history := common.RoomLogHistoryVisibility.FromJoin,
	roomID := ROOM_CHAIN_TEST_ROOM,
) -> [][]u8 {
	privateKey, _ := common.identityPrivateKeyFromHex(alice.config.private_key)
	alicePublic, _ := common.identityPublicKeyFromHex(alice.config.public_key)
	entries := make([dynamic][]u8, 0, 1 + len(adds), context.temp_allocator)
	prevHash: common.RoomLogHash
	for version in 1 ..= 1 + len(adds) {
		entry := common.RoomLogEntry {
			roomID      = roomID,
			version     = version,
			prevHash    = prevHash,
			actorUserID = ROOM_CHAIN_TEST_ALICE,
			createdAt   = 1_731_600_000 + u64(version),
		}
		managers := [1]common.RoomLogManager{{ROOM_CHAIN_TEST_ALICE, alicePublic}}
		if version == 1 {
			entry.action = .Create
			entry.targetUserID = ROOM_CHAIN_TEST_ALICE
			entry.targetIdentityKey = alicePublic
			entry.settings = {
				access            = .AdminInvite,
				historyVisibility = history,
				creatorJoins      = true,
				managers          = managers[:],
			}
		} else {
			target := adds[version - 2]
			targetKey, _ := common.identityPublicKeyFromHex(target.config.public_key)
			entry.action = .Add
			entry.targetUserID = addIDs[version - 2]
			entry.targetIdentityKey = targetKey
		}
		assert(
			common.signRoomLogEntry(&entry, serverKey, privateKey) == .None,
			"expected the log entry to sign",
		)
		buffer: [common.ROOM_LOG_ENTRY_MAX_BYTES]u8
		n, err := common.encodeRoomLogEntry(entry, buffer[:])
		assert(err == .None, "expected the log entry to encode")
		data := make([]u8, n, context.temp_allocator)
		copy(data, buffer[:n])
		append(&entries, data)
		prevHash = common.hashRoomLogEntry(data)
	}
	return entries[:]
}

// alice and bob, pinned to each other, both verifying the room's log at version 2 (alice
// created it, bob added).
RoomChainTestPair :: struct {
	serverKey: common.IdentityPublicKeyBytes,
	alice:     State,
	bob:       State,
	log:       [][]u8,
}

roomChainTestPair :: proc() -> (pair: RoomChainTestPair) {
	_, pair.serverKey, _ = common.generateIdentityKeyPair()
	pair.alice = roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_ALICE)
	pair.bob = roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_BOB)
	roomChainTestPin(&pair.alice, roomChainTestBundle(&pair.bob, ROOM_CHAIN_TEST_BOB))
	roomChainTestPin(&pair.bob, roomChainTestBundle(&pair.alice, ROOM_CHAIN_TEST_ALICE))
	adds := [1]^State{&pair.bob}
	pair.log = roomChainTestLog(pair.serverKey, &pair.alice, adds[:], {ROOM_CHAIN_TEST_BOB})
	for state in ([]^State{&pair.alice, &pair.bob}) {
		roomChainTestListRoom(state, 2)
		roomChainTestDeliverLog(state, 0, 2, ..pair.log)
		assert(
			State_roomLogEpoch(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM) == 2,
			"expected the log verified at epoch 2",
		)
	}
	return
}

roomChainTestPairDeinit :: proc(pair: ^RoomChainTestPair) {
	State_deinit(&pair.alice)
	State_deinit(&pair.bob)
}

// The server's ServerRoomKeyEnvelope of sent (a KeyEnvelope request) to state. A forward
// (senderUserID set) is stored with the sending session as its forwarder.
roomChainTestDeliverEnvelope :: proc(state: ^State, sent: RoomChainTestSent, id: int) {
	event := ClientTransportRuntimeEvent {
		kind     = .RoomKeyEnvelopeReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = sent.request.roomID,
	}
	// The server splits an envelope: the core and this account's own wrap with its place.
	envelope, wrap, wrapPosition, wrapPath := testEnvelopeSplitFor(
		sent.request.bytes,
		State_selfUserID(state, ROOM_CHAIN_TEST_SERVER),
		Config_encryptionKeyID(state.config),
	)
	append(
		&event.roomKeyEnvelopes,
		common.RoomKeyEnvelope {
			id = id,
			roomId = sent.request.roomID,
			epoch = sent.request.epoch,
			senderId = sent.request.senderUserID > 0 ? sent.request.senderUserID : sent.userID,
			chainId = sent.request.chainID,
			logHash = sent.request.logHash,
			deviceKey = sent.request.deviceKey,
			signer = sent.request.signer,
			envelope = envelope,
			wrap = wrap,
			wrapPosition = wrapPosition,
			wrapPath = wrapPath,
			forwarderId = sent.request.senderUserID > 0 ? sent.userID : 0,
		},
	)
	roomChainTestApply(state, &event)
}

// The server's ServerChatMessage of sent (a SealedMessage request) to state.
roomChainTestDeliverMessage :: proc(
	state: ^State,
	sent: RoomChainTestSent,
	id: int,
	timestamp := "2024-11-14 16:00:05+00",
) {
	sealed := make([]u8, len(sent.request.bytes))
	copy(sealed, sent.request.bytes)
	event := ClientTransportRuntimeEvent {
		kind            = .RoomChatReceived,
		serverID        = ROOM_CHAIN_TEST_SERVER,
		roomID          = sent.request.roomID,
		senderID        = sent.userID,
		senderNickname  = strings.clone(roomChainTestName(sent.userID)),
		messageID       = id,
		timestamp       = strings.clone(timestamp),
		message         = strings.clone(""),
		clientMessageID = sent.request.clientMessageID,
		sealed          = sealed,
	}
	roomChainTestApply(state, &event)
}

roomChainTestEntry :: proc(state: ^State, messageID: int) -> ^RoomMessageEntry {
	cache := State_serverRoomCache(state, ROOM_CHAIN_TEST_SERVER)
	roomCache := ServerRoomCache_roomCache(cache, ROOM_CHAIN_TEST_ROOM)
	for &entry in roomCache.messages {
		if entry.id == messageID {
			return &entry
		}
	}
	return nil
}

roomChainTestSend :: proc(state: ^State, text: string, roomID := ROOM_CHAIN_TEST_ROOM) {
	state.selected_server_id = ROOM_CHAIN_TEST_SERVER
	state.selected_transport_index = 0
	state.selected_channel_id = roomID
	draft := State_selectedRoomDraft(state)
	clear(draft)
	append(draft, ..transmute([]u8)text)
	State_sendChannelChat(state)
}

@(test)
testRoomChainsFirstMessageWaitsForItsDistributionThenOpens :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob

	// The first send starts a chain and distributes it; the message waits.
	roomChainTestSend(alice, "hello room")
	assert(
		len(State_selectedRoomDraft(alice)) == 0 &&
		alice.chat_status_message == DIRECT_SETTING_UP_TEXT,
		"expected the draft cleared and the message waiting for encryption",
	)
	assert(len(roomChainTestOfKind(.SealedMessage)) == 0, "expected no message before the key")
	distribution := roomChainTestLast(.KeyEnvelope)
	assert(
		distribution.request.roomID == ROOM_CHAIN_TEST_ROOM && distribution.request.epoch == 2,
		"expected the distribution for epoch 2",
	)
	decoded, decodeErr := common.checkEnvelopeV3Structure(distribution.request.bytes)
	assert(
		decodeErr == .None &&
		decoded.kind == .SenderKey &&
		decoded.wrapCount == 2 &&
		common.SealedEnvelope_recipientUserID(decoded, 0) == ROOM_CHAIN_TEST_ALICE &&
		common.SealedEnvelope_recipientUserID(decoded, 1) == ROOM_CHAIN_TEST_BOB,
		"expected one SenderKey envelope with a wrap for each member, the sender included",
	)

	// The server's echo lets the message go out, sealed under index 0.
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	sealed, sealedErr := common.decodeSealedRoomMessage(message.request.bytes)
	assert(
		sealedErr == .None &&
		sealed.header.epoch == 2 &&
		sealed.header.index == 0 &&
		sealed.header.chainID == distribution.request.chainID,
		fmt.tprintf("expected index 0 of the distributed chain, got %v", sealed.header),
	)
	assert(alice.chat_status_message == "", "expected the setting-up status cleared")

	// bob takes the distribution and opens the message; alice reads her own from her store.
	roomChainTestDeliverEnvelope(bob, distribution, 1)
	assert(
		KeyStore_roomChainCount(bob.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 1,
		"expected bob to hold alice's chain",
	)
	for state in ([]^State{alice, bob}) {
		roomChainTestDeliverMessage(state, message, 100)
		entry := roomChainTestEntry(state, 100)
		assert(
			entry != nil &&
			entry.security.protection == .Encrypted &&
			entry.content == "hello room",
			fmt.tprintf("expected the message opened, got %v", entry^),
		)
	}
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(len(room.inFlight) == 0 && len(room.queued) == 0, "expected the echo to settle it")

	// The view shows a lock, and the second message uses the next index of the same chain.
	bob.selected_server_id = ROOM_CHAIN_TEST_SERVER
	bob.selected_channel_id = ROOM_CHAIN_TEST_ROOM
	view := buildRoomView(bob)
	found := false
	for line in view.lines {
		if line.messageID == 100 {
			found = line.badge == "🔒" && line.content == "hello room" && !line.placeholder
		}
	}
	assert(found && view.encrypted && view.allowsChat, "expected the opened line with a lock")
	roomChainTestSend(alice, "second")
	next := roomChainTestLast(.SealedMessage)
	nextSealed, _ := common.decodeSealedRoomMessage(next.request.bytes)
	assert(
		nextSealed.header.index == 1 &&
		nextSealed.header.chainID == distribution.request.chainID &&
		len(roomChainTestOfKind(.KeyEnvelope)) == 1,
		"expected index 1 of the same chain, without a new distribution",
	)

	// A copy of the first message under another ID is a replay.
	roomChainTestDeliverMessage(bob, message, 101)
	replayed := roomChainTestEntry(bob, 101)
	assert(
		replayed.security.protection == .Failed && replayed.security.failure == .Replayed,
		"expected the copy marked as a replay",
	)
	assert(roomChainTestEntry(bob, 100).content == "hello room", "expected the original kept")
}

@(test)
testRoomChainsNewRunNeverReusesAnIndex :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice

	roomChainTestSend(alice, "first run")
	first := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, first, 1)
	firstMessage := roomChainTestLast(.SealedMessage)

	// A second state on the same profile (a restart, or a copy of the profile) keeps the stored
	// chain for reading but starts its own chain to send.
	again := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_ALICE)
	defer State_deinit(&again)
	Config_deinit(&again.config)
	again.config = Config_clone(alice.config)
	e2ee, _ := State_e2eeEnsureStore(&again, ROOM_CHAIN_TEST_SERVER)
	for chain in alice.e2ee[0].store.roomChains {
		KeyStore_addRoomChain(&e2ee.store, chain)
	}
	roomChainTestPin(&again, roomChainTestBundle(&pair.bob, ROOM_CHAIN_TEST_BOB))
	roomChainTestListRoom(&again, 2)
	roomChainTestDeliverLog(&again, 0, 2, ..pair.log)
	roomChainTestSend(&again, "second run")
	second := roomChainTestLast(.KeyEnvelope)
	assert(
		second.request.chainID != first.request.chainID,
		"expected a new chain in the new run",
	)
	roomChainTestDeliverEnvelope(&again, second, 2)
	secondMessage := roomChainTestLast(.SealedMessage)
	a, _ := common.decodeSealedRoomMessage(firstMessage.request.bytes)
	b, _ := common.decodeSealedRoomMessage(secondMessage.request.bytes)
	assert(
		a.header.chainID != b.header.chainID,
		"expected two runs never to seal under one chain and index",
	)
	// The new run still opens the first run's message from the stored chain.
	roomChainTestDeliverMessage(&again, firstMessage, 200)
	assert(
		roomChainTestEntry(&again, 200).content == "first run",
		"expected the stored chain to open the earlier run's message",
	)
}

@(test)
testRoomChainsStaleEpochSendsAgainWithANewChain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	roomChainTestPin(alice, roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL))

	roomChainTestSend(alice, "before")
	first := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, first, 1)
	roomChainTestSend(alice, "after the add")
	sent := roomChainTestOfKind(.SealedMessage)
	assert(len(sent) == 2, "expected both messages sent")

	// The server moved to epoch 3 (carol added) before either arrived.
	sentTestRefuse(
		alice,
		ROOM_CHAIN_TEST_SERVER,
		common.ROOM_KEY_OUT_OF_DATE_MESSAGE,
		sent[0].request.clientMessageID,
	)
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(
		len(room.queued) == 2 && room.queued[1].content == "after the add" && !room.hasSending,
		"expected the messages in flight queued again in order, the chain dropped",
	)
	adds := [2]^State{&pair.bob, &carol}
	log := roomChainTestLog(
		pair.serverKey,
		alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
	)
	roomChainTestDeliverLog(alice, 2, 3, log[2])
	assert(
		State_roomLogEpoch(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM) == 3,
		"expected alice at epoch 3",
	)
	second := roomChainTestLast(.KeyEnvelope)
	decoded, _ := common.checkEnvelopeV3Structure(second.request.bytes)
	assert(
		second.request.epoch == 3 &&
		second.request.chainID != first.request.chainID &&
		decoded.wrapCount == 3,
		"expected a new chain in epoch 3 sealed to all three members",
	)
	roomChainTestDeliverEnvelope(alice, second, 2)
	resent := roomChainTestOfKind(.SealedMessage)
	assert(len(resent) == 4, fmt.tprintf("expected both sent again, got %d", len(resent)))
	header, _ := common.decodeSealedRoomMessage(resent[3].request.bytes)
	assert(header.header.epoch == 3 && header.header.index == 1, "expected epoch 3 index 1")
}

// Protocol 42 (#137): five sealed messages in flight, two refused by name. Each comes back to
// the draft once, in the order they were sent, with its files; the others stay in flight and the
// chain goes on. A refusal that names no message changes nothing for them.
@(test)
testRoomChainsNamedRefusalReturnsOnlyThatMessage :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	roomChainTestSend(alice, "one")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)

	// Two messages with a file each, as the composer sends them.
	blobs: [2]common.AttachmentBlobID
	for name, index in ([]string{"two.txt", "four.txt"}) {
		blobs[index] = sentTestUpload(alice, server, roomID, 0, u8(0x31 + index), name, true)
	}
	sendWithFile :: proc(state: ^State, text: string, blobId: common.AttachmentBlobID) {
		testSetDraft(State_selectedRoomDraft(state), text)
		blobIds := [1]common.AttachmentBlobID{blobId}
		assert(
			State_sendChannelChat(state, attachments = blobIds[:]),
			fmt.tprintf("expected %q sent, got %q", text, state.chat_status_message),
		)
	}
	sendWithFile(alice, "two", blobs[0])
	roomChainTestSend(alice, "three")
	sendWithFile(alice, "four", blobs[1])
	roomChainTestSend(alice, "five")
	sent := roomChainTestOfKind(.SealedMessage)
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		len(sent) == 5 && len(room.inFlight) == 5 && len(alice.sentMessages) == 0,
		fmt.tprintf("expected five sealed messages in flight, got %d", len(room.inFlight)),
	)
	testSetDraft(State_selectedRoomDraft(alice), "typing")
	log := State_findRoomLog(alice, server, roomID)
	log.fetching = true

	reason := common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE
	sentTestRefuse(alice, server, reason, sent[1].request.clientMessageID)
	assert(
		string(State_selectedRoomDraft(alice)[:]) == "two\ntyping" &&
		alice.chat_status_message == reason &&
		State_findRoomLog(alice, server, roomID).fetching,
		fmt.tprintf("expected only the second back, got %q", State_selectedRoomDraft(alice)^),
	)
	// Again, and an ID nobody sent: nothing more comes back.
	sentTestRefuse(alice, server, reason, sent[1].request.clientMessageID)
	sentTestRefuse(alice, server, reason, testMessageClientID(9, 9))
	// Whatever the reason says, a named refusal is about that message.
	sentTestRefuse(alice, server, "Not a room member", sent[3].request.clientMessageID)
	chips := State_composerFiles(alice, server, roomID, 0)
	assert(
		string(State_selectedRoomDraft(alice)[:]) == "two\nfour\ntyping" &&
		len(chips) == 2 &&
		chips[0].blobId == blobs[0] &&
		chips[1].blobId == blobs[1] &&
		chips[0].name == "two.txt" &&
		chips[0].status == .Ready &&
		chips[0].encrypted,
		fmt.tprintf("expected both in order with their files, got %v", chips),
	)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.inFlight) == 3 &&
		room.inFlight[0].content == "one" &&
		room.inFlight[1].content == "three" &&
		room.inFlight[2].content == "five" &&
		room.hasSending &&
		room.distribution == .Stored &&
		room.sending.chainID == distribution.request.chainID,
		"expected the other three in flight and the chain in use",
	)
	// The returned draft goes out again with both files on the same chain, never with an index
	// used before.
	State_composerSend(alice, server, roomID, 0)
	resent := roomChainTestLast(.SealedMessage)
	header, _ := common.decodeSealedRoomMessage(resent.request.bytes)
	assert(
		header.header.chainID == distribution.request.chainID &&
		header.header.index == 5 &&
		len(resent.request.attachments) == 2 &&
		resent.request.clientMessageID != sent[1].request.clientMessageID,
		fmt.tprintf("expected index 5 of the same chain, got %v", header.header),
	)
	// Echoes settle the rest.
	for index in ([]int{0, 2, 4}) {
		roomChainTestDeliverMessage(alice, sent[index], 100 + index)
	}
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.inFlight) == 1 && room.inFlight[0].content == "two\nfour\ntyping",
		"expected only the message sent again in flight",
	)

	// A refusal that names no message is never a message's: nothing comes back.
	roomChainTestSend(alice, "six")
	testSetDraft(State_selectedRoomDraft(alice), "typing")
	for unnamed in ([]string{reason, common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE}) {
		sentTestRefuse(alice, server, unnamed)
		room = State_roomChainRoom(alice, server, roomID)
		assert(
			string(State_selectedRoomDraft(alice)[:]) == "typing" &&
			len(State_composerFiles(alice, server, roomID, 0)) == 0 &&
			len(room.inFlight) == 2 &&
			room.hasSending &&
			room.sending.chainID == distribution.request.chainID,
			fmt.tprintf("expected %q to change nothing, got %v", unnamed, room.inFlight),
		)
	}
}

// A duplicate means the server has seen the message's position on the chain, or its ID, before:
// the message comes back like any other refused one, but the chain is not used again. A sealed
// edit's refusal says the same. A late one about a chain already replaced leaves its successor
// alone.
@(test)
testRoomChainsDuplicateRefusalStartsANewChain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	first := roomChainTestEditPair(&pair)
	for text in ([]string{"one", "two", "three"}) {
		roomChainTestSend(alice, text)
	}
	sent := roomChainTestOfKind(.SealedMessage)

	duplicate := common.ROOM_MESSAGE_DUPLICATE_MESSAGE
	sentTestRefuse(alice, server, duplicate, sent[2].request.clientMessageID)
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		string(State_selectedRoomDraft(alice)[:]) == "two" &&
		alice.chat_status_message == duplicate &&
		len(room.inFlight) == 2 &&
		len(room.queued) == 0 &&
		!room.hasSending,
		fmt.tprintf("expected the message back and its chain dropped, got %v", room.inFlight),
	)

	// Sent again, it waits for a new chain.
	assert(State_composerSend(alice, server, roomID, 0), "expected the draft sent again")
	second := roomChainTestLast(.KeyEnvelope)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		second.request.chainID != first.request.chainID &&
		len(room.queued) == 1 &&
		len(roomChainTestOfKind(.SealedMessage)) == 4,
		"expected a new chain distributed before the message is sealed",
	)
	sentTestRefuse(alice, server, duplicate, sent[3].request.clientMessageID)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		string(State_selectedRoomDraft(alice)[:]) == "three" &&
		len(room.queued) == 1 &&
		room.distribution == .Sent &&
		room.sending.chainID == second.request.chainID &&
		roomChainTestLast(.KeyEnvelope).request.chainID == second.request.chainID,
		"expected a refusal about the old chain to leave the new one alone",
	)
	roomChainTestDeliverEnvelope(alice, second, 2)
	roomChainTestDeliverEnvelope(bob, second, 2)
	resent := roomChainTestLast(.SealedMessage)
	header, _ := common.decodeSealedRoomMessage(resent.request.bytes)
	assert(
		header.header.chainID == second.request.chainID && header.header.index == 0,
		fmt.tprintf("expected index 0 of the new chain, got %v", header.header),
	)
	roomChainTestDeliverMessage(bob, resent, 101)
	assert(roomChainTestEntry(bob, 101).content == "two", "expected bob to open it")

	// An edit's refusal names its message in the text; the reason is as much about the chain.
	edit := common.MESSAGE_EDIT_DUPLICATE_MESSAGE
	for reason in ([]string{common.MESSAGE_EDITS_LIMIT_MESSAGE, edit}) {
		assert(
			State_editRoomMessage(alice, server, roomID, 100, "hello, edited") == "",
			"expected the edit sent",
		)
		inFlight := len(State_roomChainRoom(alice, server, roomID).inFlight)
		sentTestRefuse(alice, server, common.messageRefusal(reason, 100, context.temp_allocator))
		room = State_roomChainRoom(alice, server, roomID)
		assert(
			len(room.inFlight) == inFlight - 1 && room.hasSending == (reason != edit),
			fmt.tprintf("expected only a duplicate edit to end the chain, not %q", reason),
		)
	}
	roomChainTestSend(alice, "four")
	assert(
		roomChainTestLast(.KeyEnvelope).request.chainID != second.request.chainID,
		"expected a third chain after the duplicate edit",
	)
}

// A refusal that names no message answers a key envelope. It concerns the rooms whose chain is
// being distributed, never a message in flight in another room, which would go out twice.
@(test)
testRoomChainsEnvelopeRefusalLeavesOtherRoomsAlone :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	otherRoomID := ROOM_CHAIN_TEST_OTHER_ROOM
	roomChainTestListRoom(alice, 2, roomIDs = {roomID, otherRoomID})
	adds := [1]^State{&pair.bob}
	otherLog := roomChainTestLog(
		pair.serverKey,
		alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB},
		roomID = otherRoomID,
	)
	roomChainTestDeliverLog(alice, 0, 2, ..otherLog, roomID = otherRoomID)

	roomChainTestSend(alice, "one")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	expectUntouched :: proc(state: ^State, chainID: common.ChainID) {
		room := State_roomChainRoom(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		draft, _ := State_draftWithReturned(
			state,
			ROOM_CHAIN_TEST_SERVER,
			ROOM_CHAIN_TEST_ROOM,
			0,
		)
		assert(
			len(room.inFlight) == 1 &&
			len(room.queued) == 0 &&
			len(draft) == 0 &&
			room.hasSending &&
			room.sending.chainID == chainID &&
			len(roomChainTestOfKind(.SealedMessage)) == 1,
			fmt.tprintf("expected the first room left alone, got %v", room.inFlight),
		)
	}

	// Stale: the other room's message waits for the log, then for a new chain.
	roomChainTestSend(alice, "other", otherRoomID)
	refused := roomChainTestLast(.KeyEnvelope)
	assert(refused.request.roomID == otherRoomID, "expected the other room's chain distributed")
	assert(
		!State_findRoomLog(alice, server, otherRoomID).fetching,
		"expected the other room's log known and not being fetched",
	)
	sentTestRefuse(alice, server, common.ROOM_KEY_OUT_OF_DATE_MESSAGE)
	other := State_roomChainRoom(alice, server, otherRoomID)
	assert(
		len(other.queued) == 1 && !other.hasSending && len(State_selectedRoomDraft(alice)) == 0,
		"expected the other room's message to wait for a new chain",
	)
	// Nothing else would send the message: the log's answer does.
	assert(
		State_findRoomLog(alice, server, otherRoomID).fetching,
		"expected the other room's log requested",
	)
	expectUntouched(alice, distribution.request.chainID)
	roomChainTestDeliverLog(alice, 2, 2, roomID = otherRoomID)
	retried := roomChainTestLast(.KeyEnvelope)
	assert(
		retried.request.roomID == otherRoomID &&
		retried.request.chainID != refused.request.chainID,
		"expected a new chain for the other room",
	)

	// The refusal of something else changes nothing.
	sentTestRefuse(alice, server, "Not a room member")
	other = State_roomChainRoom(alice, server, otherRoomID)
	assert(
		len(other.queued) == 1 && other.sending.chainID == retried.request.chainID,
		"expected the other room to go on waiting for its distribution",
	)
	// Refused for good, for either reason: the message comes back to its own draft.
	for reason in ([?]string {
			common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE,
			common.ROOM_LOG_NOT_ENCRYPTED_MESSAGE,
		}) {
		other = State_roomChainRoom(alice, server, otherRoomID)
		if len(other.queued) == 0 {
			clear(State_selectedRoomDraft(alice))
			roomChainTestSend(alice, "other", otherRoomID)
		}
		sentTestRefuse(alice, server, reason)
		other = State_roomChainRoom(alice, server, otherRoomID)
		assert(
			len(other.queued) == 0 &&
			!other.hasSending &&
			string(State_selectedRoomDraft(alice)[:]) == "other" &&
			alice.chat_status_message == reason,
			fmt.tprintf("expected the message back after %q, got %v", reason, other.queued),
		)
		expectUntouched(alice, distribution.request.chainID)
	}
	roomChainTestDeliverMessage(alice, message, 100)
	assert(
		len(State_roomChainRoom(alice, server, roomID).inFlight) == 0,
		"expected the first room's message settled by its echo",
	)
}

// A chain given up for a duplicate can leave a message waiting that nothing else would send: its
// new chain is distributed at once.
@(test)
testRoomChainsGivenUpChainSendsItsQueueOnANewOne :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	roomChainTestPin(alice, roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL))
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	roomChainTestEditPair(&pair)
	roomChainTestSend(alice, "old epoch")
	oldEpoch := roomChainTestLast(.SealedMessage)
	adds := [2]^State{&pair.bob, &carol}
	log := roomChainTestLog(
		pair.serverKey,
		alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
	)
	roomChainTestDeliverLog(alice, 2, 3, log[2])
	roomChainTestSend(alice, "new epoch")
	distribution := roomChainTestLast(.KeyEnvelope)
	assert(distribution.request.epoch == 3, "expected a chain for epoch 3")
	roomChainTestDeliverEnvelope(alice, distribution, 2)
	newEpoch := roomChainTestLast(.SealedMessage)

	sentTestRefuse(
		alice,
		server,
		common.ROOM_KEY_OUT_OF_DATE_MESSAGE,
		oldEpoch.request.clientMessageID,
	)
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 1 && room.sending.chainID == distribution.request.chainID,
		"expected the old epoch's message waiting beside epoch 3's chain",
	)
	sentTestRefuse(
		alice,
		server,
		common.ROOM_MESSAGE_DUPLICATE_MESSAGE,
		newEpoch.request.clientMessageID,
	)
	again := roomChainTestLast(.KeyEnvelope)
	assert(
		again.request.epoch == 3 && again.request.chainID != distribution.request.chainID,
		"expected a new chain distributed for the waiting message",
	)
	roomChainTestDeliverEnvelope(alice, again, 3)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 0 && len(room.inFlight) == 1 && room.inFlight[0].content == "old epoch",
		fmt.tprintf("expected the waiting message sent, got %v", room.queued),
	)
}

// The files of sealed messages: one refused for its files comes back with Retry, and what was in
// flight when the connection ended (#329) keeps its upload and file key until the history says
// what became of it, as a queued message does.
@(test)
testRoomChainsRefusedAndLostFiles :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	send :: proc(
		state: ^State,
		fill: u8,
		name: string,
	) -> (
		blobId: common.AttachmentBlobID,
	) {
		server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
		blobId = sentTestUpload(state, server, roomID, 0, fill, name, true)
		testSetDraft(State_selectedRoomDraft(state), name)
		blobIds := [1]common.AttachmentBlobID{blobId}
		sent := State_sendChannelChat(state, attachments = blobIds[:])
		assert(sent, fmt.tprintf("expected %q sent, got %q", name, state.chat_status_message))
		return
	}
	roomChainTestSend(alice, "one")
	roomChainTestDeliverEnvelope(alice, roomChainTestLast(.KeyEnvelope), 1)

	swept := send(alice, 0x61, "swept.txt")
	sentTestRefuse(
		alice,
		server,
		common.ATTACHMENT_BIND_REFUSED_MESSAGE,
		roomChainTestLast(.SealedMessage).request.clientMessageID,
	)
	chips := State_composerFiles(alice, server, roomID, 0)
	assert(
		len(chips) == 1 &&
		chips[0].status == .Failed &&
		chips[0].retry == .Again &&
		chips[0].path == "/nowhere/swept.txt" &&
		State_findUploadedAttachment(alice, server, swept) == nil,
		fmt.tprintf("expected the file back with Retry, got %v", chips),
	)

	lost := send(alice, 0x62, "lost.txt")
	// The next one waits for a new chain.
	RoomChainRoom_dropSending(State_roomChainRoom(alice, server, roomID))
	waiting := send(alice, 0x63, "waiting.txt")
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.inFlight) == 2 && len(room.queued) == 1,
		fmt.tprintf("expected two in flight and one queued, got %v", room^),
	)
	State_roomChainsConnectionReset(alice, server + 1)
	assert(
		State_findUploadedAttachment(alice, server, lost) != nil,
		"expected another server's connection not to matter",
	)
	State_roomChainsConnectionReset(alice, server)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.inFlight) == 0 &&
		len(room.queued) == 1 &&
		len(alice.sentMessages) == 2 &&
		alice.sentMessages[1].content == "lost.txt" &&
		len(alice.sentMessages[1].files) == 1 &&
		alice.sentMessages[1].files[0].blobId == lost &&
		alice.sentMessages[1].files[0].name == "lost.txt" &&
		State_findUploadedAttachment(alice, server, lost) != nil &&
		State_findUploadedAttachment(alice, server, waiting) != nil,
		fmt.tprintf("expected the messages in flight kept, got %v", alice.sentMessages),
	)
}

// #329: a sealed message the server does not know about yet stays in flight, and comes back only
// when it was not stored. When the connection ends it is looked for in the history, by the newest
// message this client knew when it sealed it, and an edit is not.
@(test)
testRoomChainsUnknownOutcome :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	roomChainTestEditPair(&pair)
	open :: proc(state: ^State) -> int {
		return State_messagesInFlight(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM, 0)
	}
	unknown, notStored := common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE, common.MESSAGE_NOT_STORED_MESSAGE

	roomChainTestSend(alice, "not stored")
	first := roomChainTestLast(.SealedMessage)
	sentTestRefuse(alice, server, unknown, first.request.clientMessageID)
	assert(
		open(alice) == 1 &&
		len(State_selectedRoomDraft(alice)) == 0 &&
		alice.chat_status_message == unknown,
		"expected the message still in flight",
	)
	sentTestRefuse(alice, server, notStored, first.request.clientMessageID)
	assert(
		open(alice) == 0 &&
		string(State_selectedRoomDraft(alice)[:]) == "not stored" &&
		alice.chat_status_message == notStored,
		"expected the message back in the draft",
	)
	// The chain goes on: the position the message had is not used again.
	roomChainTestSend(alice, "stored")
	second := roomChainTestLast(.SealedMessage)
	sentTestRefuse(alice, server, unknown, second.request.clientMessageID)
	roomChainTestDeliverMessage(alice, second, 101)
	roomChainTestDeliverMessage(&pair.bob, second, 101)
	assert(
		open(alice) == 0 &&
		len(State_selectedRoomDraft(alice)) == 0 &&
		len(alice.chat_status_message) == 0 &&
		roomChainTestEntry(&pair.bob, 101).content == "stored",
		"expected the echo to end the message's flight",
	)
	roomChainTestSend(alice, "deleted")
	third := roomChainTestLast(.SealedMessage)
	deleted := common.MESSAGE_ALREADY_DELETED_MESSAGE
	sentTestRefuse(alice, server, deleted, third.request.clientMessageID)
	assert(
		open(alice) == 0 && len(State_selectedRoomDraft(alice)) == 0,
		"expected a message that was deleted unheard not to come back",
	)

	roomChainTestSend(alice, "open")
	fourth := roomChainTestLast(.SealedMessage)
	failure := State_editRoomMessage(alice, server, roomID, 101, "edited")
	assert(len(failure) == 0, failure)
	State_roomChainsConnectionReset(alice, server)
	assert(
		open(alice) == 1 &&
		len(State_roomChainRoom(alice, server, roomID).inFlight) == 0 &&
		alice.sentMessages[0].clientMessageID == fourth.request.clientMessageID &&
		alice.sentMessages[0].content == "open" &&
		alice.sentMessages[0].newestKnownID == 101,
		fmt.tprintf("expected only the message kept, got %v", alice.sentMessages),
	)
}

// Without a valid encryption key no chain can be distributed, so a message is given back while
// it is being sent: its text and its one chip stay in the composer. An edit stays open.
@(test)
testRoomChainsUnsendableMessageKeepsItsText :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	roomChainTestEditPair(&pair)
	RoomChainRoom_dropSending(State_roomChainRoom(alice, server, roomID))
	delete(alice.config.encryption_private_key)
	alice.config.encryption_private_key = ""

	blob := sentTestUpload(alice, server, roomID, 0, 0x41, "report.txt", true)
	files := [1]SentFile{{blobId = blob, name = "report.txt"}}
	State_composerReturnFiles(alice, server, roomID, 0, files[:])
	testSetDraft(State_selectedRoomDraft(alice), "keep me")
	for _ in 0 ..< 2 {
		State_clearChatStatus(alice)
		sent := State_composerSend(alice, server, roomID, 0)
		chips := State_composerFiles(alice, server, roomID, 0)
		assert(
			!sent &&
			string(State_selectedRoomDraft(alice)[:]) == "keep me" &&
			alice.chat_status_message == ROOM_NO_ENCRYPTION_KEY_NOTE,
			fmt.tprintf(
				"expected the text kept and the reason, got %q, %q",
				State_selectedRoomDraft(alice)^,
				alice.chat_status_message,
			),
		)
		assert(
			len(chips) == 1 && chips[0].blobId == blob && chips[0].status == .Ready,
			fmt.tprintf("expected its one chip kept, got %v", chips),
		)
	}
	failure := State_editRoomMessage(alice, server, roomID, 100, "edited")
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		failure == ROOM_NO_ENCRYPTION_KEY_NOTE &&
		string(State_selectedRoomDraft(alice)[:]) == "keep me" &&
		len(room.queued) == 0 &&
		len(room.inFlight) == 0 &&
		len(roomChainTestOfKind(.SealedMessage)) == 1 &&
		len(roomChainTestOfKind(.SealedEdit)) == 0,
		fmt.tprintf("expected the edit refused with the reason, got %q", failure),
	)
}

// Protocol 42: "Room key is out of date" for one message concerns it and the later ones of its
// epoch, never an earlier one, which may be stored. Their own refusals, and an edit's, change
// nothing about the new epoch's chain.
@(test)
testRoomChainsNamedStaleRefusalResendsFromThatMessage :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	roomChainTestPin(alice, roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL))
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	roomChainTestEditPair(&pair)

	roomChainTestSend(alice, "stored")
	roomChainTestSend(alice, "late")
	assert(
		State_editRoomMessage(alice, server, roomID, 100, "hello, edited") == "",
		"expected the edit sent",
	)
	roomChainTestSend(alice, "later")
	sent := roomChainTestOfKind(.SealedMessage)
	assert(len(sent) == 4, fmt.tprintf("expected three more messages sent, got %d", len(sent)))

	stale := common.ROOM_KEY_OUT_OF_DATE_MESSAGE
	sentTestRefuse(alice, server, stale, sent[2].request.clientMessageID)
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 2 &&
		room.queued[0].content == "late" &&
		room.queued[1].content == "later" &&
		len(room.inFlight) == 2 &&
		room.inFlight[0].content == "stored" &&
		room.inFlight[1].editMessageID == 100 &&
		!room.hasSending &&
		len(State_selectedRoomDraft(alice)) == 0,
		fmt.tprintf("expected the message and the later one queued, got %v", room.queued),
	)

	// The log says why: epoch 3 (carol was added). A new chain is distributed.
	adds := [2]^State{&pair.bob, &carol}
	log := roomChainTestLog(
		pair.serverKey,
		alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
	)
	roomChainTestDeliverLog(alice, 2, 3, log[2])
	distribution := roomChainTestLast(.KeyEnvelope)
	assert(distribution.request.epoch == 3, "expected a chain for epoch 3")
	State_clearChatStatus(alice)

	// The later message's own refusal, and the edit's, come after: the message is not queued
	// twice, the edit goes again first, and the new chain stays.
	sentTestRefuse(alice, server, stale, sent[3].request.clientMessageID)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 2 && len(alice.chat_status_message) == 0,
		"expected the refusal of a message already sent again to change nothing",
	)
	sentTestRefuse(alice, server, common.messageRefusal(stale, 100, context.temp_allocator))
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 3 &&
		room.queued[0].editMessageID == 100 &&
		room.sendingEpoch == 3 &&
		room.sending.chainID == distribution.request.chainID,
		"expected the edit queued and the new epoch's chain kept",
	)
	roomChainTestDeliverEnvelope(alice, distribution, 2)
	resent := roomChainTestOfKind(.SealedMessage)
	assert(len(resent) == 6, fmt.tprintf("expected two sent again, got %d", len(resent) - 4))
	for index in 4 ..< 6 {
		header, _ := common.decodeSealedRoomMessage(resent[index].request.bytes)
		assert(
			header.header.epoch == 3 && int(header.header.index) == index - 3,
			fmt.tprintf("expected epoch 3 in order after the edit, got %v", header.header),
		)
	}
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.inFlight) == 4 && room.inFlight[0].content == "stored" && len(room.queued) == 0,
		"expected the earlier message still in flight and the rest sent",
	)
	// A message of epoch 2 refused now leaves epoch 3's chain and its messages alone.
	sentTestRefuse(alice, server, stale, sent[1].request.clientMessageID)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 1 &&
		room.queued[0].content == "stored" &&
		len(room.inFlight) == 3 &&
		room.sending.chainID == distribution.request.chainID,
		"expected only the old epoch's message queued again",
	)
	// The log's answer, with nothing new, sends it.
	roomChainTestDeliverLog(alice, 3, 3)
	room = State_roomChainRoom(alice, server, roomID)
	assert(
		len(room.queued) == 0 && len(room.inFlight) == 4 && room.inFlight[3].content == "stored",
		"expected the last one sent on epoch 3's chain",
	)
}

@(test)
testRoomChainsMissingKeyIsFetchedThenRequestedAndAnsweredForMembersOnly :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob

	roomChainTestSend(alice, "for bob")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)

	// bob never saw the distribution: the message waits, and he fetches the room's envelopes.
	roomChainTestDeliverMessage(bob, message, 300)
	entry := roomChainTestEntry(bob, 300)
	assert(
		entry.security.protection == .Pending && entry.security.wait == .Key,
		"expected the message waiting for its key",
	)
	text, placeholder, _ := roomMessageDisplay(bob, ROOM_CHAIN_TEST_SERVER, entry^)
	assert(
		placeholder && text == "Waiting for this message's key from alice",
		fmt.tprintf("expected the waiting text, got %q", text),
	)
	fetches := roomChainTestOfKind(.FetchKeys)
	assert(len(fetches) == 1 && fetches[0].userID == ROOM_CHAIN_TEST_BOB, "expected bob's fetch")
	page := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(bob, &page)

	// Nothing for him there: he asks alice.
	request := roomChainTestLast(.RequestKey)
	assert(
		request.userID == ROOM_CHAIN_TEST_BOB &&
		request.request.senderUserID == ROOM_CHAIN_TEST_ALICE &&
		request.request.epoch == 2 &&
		request.request.chainID == distribution.request.chainID,
		"expected bob to request alice's chain",
	)
	asked := ClientTransportRuntimeEvent {
		kind           = .RoomKeyRequested,
		serverID       = ROOM_CHAIN_TEST_SERVER,
		roomID         = ROOM_CHAIN_TEST_ROOM,
		roomKeyEpoch   = 2,
		roomKeyChainID = distribution.request.chainID,
		roomKeyDevice  = roomChainTestDevice(alice, ROOM_CHAIN_TEST_BOB),
		peerUserID     = ROOM_CHAIN_TEST_BOB,
		senderID       = ROOM_CHAIN_TEST_ALICE,
	}
	roomChainTestApply(alice, &asked)
	answer := roomChainTestLast(.KeyEnvelope)
	decoded, _ := common.checkEnvelopeV3Structure(answer.request.bytes)
	assert(
		answer.userID == ROOM_CHAIN_TEST_ALICE &&
		answer.request.epoch == 2 &&
		answer.request.chainID == distribution.request.chainID &&
		decoded.wrapCount == 1 &&
		common.SealedEnvelope_recipientUserID(decoded, 0) == ROOM_CHAIN_TEST_BOB,
		"expected alice to re-seal her chain for bob only",
	)
	roomChainTestDeliverEnvelope(bob, answer, 2)
	assert(
		roomChainTestEntry(bob, 300).content == "for bob",
		"expected bob's message to open with the answer",
	)

	// carol is not a member of epoch 2 in alice's log: no answer, whatever the server says.
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	roomChainTestPin(alice, roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL))
	envelopesBefore := len(roomChainTestOfKind(.KeyEnvelope))
	outsider := ClientTransportRuntimeEvent {
		kind           = .RoomKeyRequested,
		serverID       = ROOM_CHAIN_TEST_SERVER,
		roomID         = ROOM_CHAIN_TEST_ROOM,
		roomKeyEpoch   = 2,
		roomKeyChainID = distribution.request.chainID,
		roomKeyDevice  = roomChainTestDevice(alice, ROOM_CHAIN_TEST_CAROL),
		peerUserID     = ROOM_CHAIN_TEST_CAROL,
		senderID       = ROOM_CHAIN_TEST_ALICE,
	}
	roomChainTestApply(alice, &outsider)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == envelopesBefore,
		"expected no envelope for someone who was not a member of that epoch",
	)
}

// Protocol 40 (PQ1): a member whose pin has no ML-KEM key (its client has not published a
// version 2 bundle yet) gets no wrap, never an X25519-only one, and no answer to a request
// while that lasts. Once its version 2 bundle is pinned, its next request is answered.
@(test)
testRoomChainsLeaveOutMembersWithoutAnMLKEMKeyUntilTheyPublish :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob

	// alice's pin of bob as it was before bob's client published version 2: no ML-KEM key.
	pin, pinned := KeyStore_pin(&alice.e2ee[0].store, ROOM_CHAIN_TEST_BOB)
	assert(pinned && pin.bundles[0].kemKey != nil, "expected alice to hold bob's ML-KEM key")
	KeyPin_forgetKEMKeys(pin)
	pin.bundles[0].kemAlgorithm = .None
	pin.bundles[0].kemDigest = {}
	pin.bundles[0].createdAt -= 1
	// The server says that is still all bob has (protocol 43, #260).
	State_e2eeReceiveUserKeys(alice, ROOM_CHAIN_TEST_SERVER, nil, nil, {ROOM_CHAIN_TEST_BOB})
	info := State_e2eePeerKeyInfo(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_BOB)
	assert(
		!info.canEncrypt && info.blockReason == .Outdated,
		fmt.tprintf("expected a version 1 pin to block as outdated, got %v", info.blockReason),
	)

	// alice's chain goes out at once, with her own wrap only.
	roomChainTestSend(alice, "before bob's upgrade")
	distribution := roomChainTestLast(.KeyEnvelope)
	decoded, decodeErr := common.checkEnvelopeV3Structure(distribution.request.bytes)
	assert(
		decodeErr == .None &&
		decoded.kind == .SenderKey &&
		decoded.wrapCount == 1 &&
		len(decoded.wraps) == common.ENVELOPE_V3_WRAP_SIZE &&
		common.SealedEnvelope_recipientUserID(decoded, 0) == ROOM_CHAIN_TEST_ALICE,
		fmt.tprintf("expected only alice's wrap, got %v wraps", decoded.wrapCount),
	)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)

	// bob's request finds no key to seal to: no answer.
	envelopesBefore := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestAsk(
		alice,
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
		distribution.request.chainID,
	)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == envelopesBefore,
		"expected no envelope for a member without an ML-KEM key",
	)

	// bob publishes his version 2 bundle (ServerUserKeyChanged): the pin gains the key with no
	// notice, and bob's next request is answered with his wrap.
	roomChainTestPin(alice, roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB))
	info = State_e2eePeerKeyInfo(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_BOB)
	assert(
		info.canEncrypt && info.kemAlgorithm == .MLKEM768,
		fmt.tprintf("expected bob's pin upgraded quietly, got %v", info),
	)
	roomChainTestAsk(
		alice,
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
		distribution.request.chainID,
	)
	answer := roomChainTestLast(.KeyEnvelope)
	answered, _ := common.checkEnvelopeV3Structure(answer.request.bytes)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == envelopesBefore + 1 &&
		answered.wrapCount == 1 &&
		common.SealedEnvelope_recipientUserID(answered, 0) == ROOM_CHAIN_TEST_BOB,
		"expected alice to answer bob with his wrap once he published",
	)
	roomChainTestDeliverEnvelope(bob, answer, 2)
	roomChainTestDeliverMessage(bob, message, 300)
	assert(
		roomChainTestEntry(bob, 300).content == "before bob's upgrade",
		"expected bob's message to open with the answer",
	)
}

// Protocol 50 (#86): a room does not wait for a member whose device list is not here, as the server
// could then stop the room by keeping a list back. The member is left out and not answered, and
// gets the chain by asking again once the list is here.
@(test)
testRoomChainsLeaveOutMembersWhoseDeviceListIsMissing :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	keys := roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB)
	account := testDeviceAccountOf(bob, ROOM_CHAIN_TEST_BOB)
	TestDeviceAccount_add(&account, 2_000)
	list := TestDeviceAccount_list(account, 2_000)
	named :=
		testBundleOfKeys(account, account.first, pair.serverKey, keys, keys.createdAt + 1, list)
	roomChainTestPin(alice, named)
	info := State_e2eePeerKeyInfo(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_BOB)
	assert(info.state == .AwaitingLists, fmt.tprintf("expected the wait, got %v", info.state))

	roomChainTestSend(alice, "without bob")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestExpectWraps(distribution, ROOM_CHAIN_TEST_ALICE)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	envelopesBefore := len(roomChainTestOfKind(.KeyEnvelope))
	chainID := distribution.request.chainID
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB, chainID)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == envelopesBefore,
		"expected no envelope for a member whose device list is missing",
	)

	clear(&roomChainTestFetched)
	testApplyDeviceLists(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_BOB, list)
	assert(
		len(roomChainTestFetched) == 1 && roomChainTestFetched[0] == ROOM_CHAIN_TEST_BOB,
		fmt.tprintf("expected bob's keys fetched again, got %v", roomChainTestFetched),
	)
	roomChainTestPin(alice, named)
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB, chainID)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == envelopesBefore + 1,
		"expected bob answered once his list is here",
	)
	answer := roomChainTestLast(.KeyEnvelope)
	roomChainTestExpectWraps(answer, ROOM_CHAIN_TEST_BOB)
	roomChainTestDeliverEnvelope(bob, answer, 2)
	roomChainTestDeliverMessage(bob, message, 300)
	assert(
		roomChainTestEntry(bob, 300).content == "without bob",
		"expected the message to open with the answer",
	)
}

// What a restart leaves of peers' pins (#259): the digests of their ML-KEM keys, not the keys;
// then sign-in's digest answer, which says nothing changed.
@(private = "file")
roomChainTestForgetKEMKeys :: proc(state: ^State, bundles: ..common.UserKeyBundle) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	for bundle in bundles {
		pin, pinned := KeyStore_pin(&state.e2ee[0].store, bundle.userId)
		assert(pinned, "expected a pin to forget the key of")
		KeyPin_forgetKEMKeys(pin)
		append(&event.userKeyDigests, common.UserKeyBundle_digest(bundle))
	}
	clear(&roomChainTestFetched)
	roomChainTestApply(state, &event)
	for bundle in bundles {
		info := State_e2eePeerKeyInfo(state, ROOM_CHAIN_TEST_SERVER, bundle.userId)
		assert(
			info.state == .Unverified && info.blockReason == .Pending,
			fmt.tprintf("expected the peer known but its key not loaded, got %v", info),
		)
	}
	assert(len(roomChainTestFetched) == 0, "expected matching digests to fetch nothing")
}

// #259, invariant: nobody is left out of a room key because their ML-KEM key was not loaded yet.
// With one member's key in memory and the other's not, the chain is not sealed to the one alone:
// the missing bundle is fetched, the message waits, and the distribution wraps every member.
@(test)
testRoomChainsLoadEveryMembersKeyBeforeSealing :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	_, serverKey, _ := common.generateIdentityKeyPair()
	alice := roomChainTestState(serverKey, ROOM_CHAIN_TEST_ALICE)
	defer State_deinit(&alice)
	bob := roomChainTestState(serverKey, ROOM_CHAIN_TEST_BOB)
	defer State_deinit(&bob)
	carol := roomChainTestState(serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	bobBundle := roomChainTestBundle(&bob, ROOM_CHAIN_TEST_BOB)
	carolBundle := roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(&alice, bobBundle, carolBundle)
	roomChainTestPin(&carol, roomChainTestBundle(&alice, ROOM_CHAIN_TEST_ALICE), bobBundle)
	adds := [2]^State{&bob, &carol}
	log := roomChainTestLog(
		serverKey,
		&alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
	)
	for state in ([]^State{&alice, &carol}) {
		roomChainTestListRoom(state, 3)
		roomChainTestDeliverLog(state, 0, 3, ..log)
	}
	roomChainTestForgetKEMKeys(&alice, carolBundle)

	roomChainTestSend(&alice, "for all of you")
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 0 &&
		len(roomChainTestOfKind(.SealedMessage)) == 0,
		"expected nothing sealed before carol's key is loaded",
	)
	assert(
		len(roomChainTestFetched) == 1 && roomChainTestFetched[0] == ROOM_CHAIN_TEST_CAROL,
		fmt.tprintf("expected carol's bundle fetched for sealing, got %v", roomChainTestFetched),
	)
	roomChainTestPin(&alice, carolBundle)
	distribution := roomChainTestLast(.KeyEnvelope)
	decoded, decodeErr := common.checkEnvelopeV3Structure(distribution.request.bytes)
	assert(
		decodeErr == .None &&
		decoded.wrapCount == 3 &&
		common.SealedEnvelope_hasRecipient(decoded, ROOM_CHAIN_TEST_ALICE) &&
		common.SealedEnvelope_hasRecipient(decoded, ROOM_CHAIN_TEST_BOB) &&
		common.SealedEnvelope_hasRecipient(decoded, ROOM_CHAIN_TEST_CAROL),
		fmt.tprintf("expected a wrap for every member, got %d", decoded.wrapCount),
	)
	roomChainTestDeliverEnvelope(&alice, distribution, 1)
	roomChainTestDeliverEnvelope(&carol, distribution, 1)
	roomChainTestDeliverMessage(&carol, roomChainTestLast(.SealedMessage), 10)
	assert(
		roomChainTestEntry(&carol, 10).content == "for all of you",
		"expected carol to read the message that waited for her key",
	)
}

// #84 and #259: a restored profile has no member's ML-KEM key in memory, and it never heard of a
// member who was added after the backup was made. Its first message in the room waits until all
// of them are loaded, goes out on a chain of its own with a wrap for everyone, and the others,
// who pinned the bundle the restore signed again, open it.
@(test)
testRoomChainsFirstMessageAfterAKeyRestore :: proc(t: ^testing.T) {
	if common.DEVICE_LISTS_ENABLED {
		return // a restored profile is another device, with a bundle of its own
	}
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("hc84_room")
	defer configTestRemovePathIfExists(dir)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	bobBundle := roomChainTestBundle(&pair.bob, ROOM_CHAIN_TEST_BOB)
	carolBundle := roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL)

	alice := keyBackupTestRestoreElsewhere(&pair.alice, dir)
	defer State_deinit(&alice)
	// The same log with one more entry: signing is deterministic, so alice's head is in it.
	adds := [2]^State{&pair.bob, &carol}
	log := roomChainTestLog(
		pair.serverKey,
		&pair.alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
	)
	testApplyConnectedAs(&alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ALICE, true)
	alice.serverTransports[0].authenticatedUserID = ROOM_CHAIN_TEST_ALICE
	aliceBundle := roomChainTestBundle(&alice, ROOM_CHAIN_TEST_ALICE)
	assert(
		aliceBundle.signature != roomChainTestBundle(&pair.alice, ROOM_CHAIN_TEST_ALICE).signature,
		"expected the restored bundle signed again",
	)
	// The fetches of every state are recorded together, so only alice has any left to make.
	roomChainTestPin(&pair.bob, aliceBundle, carolBundle)
	roomChainTestPin(&carol, aliceBundle, bobBundle)
	roomChainTestForgetKEMKeys(&alice, bobBundle)
	for state in ([]^State{&alice, &pair.bob, &carol}) {
		roomChainTestListRoom(state, 3)
		roomChainTestDeliverLog(state, 0, 3, ..log)
		assert(
			State_roomLogEpoch(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM) == 3,
			"expected the log verified at epoch 3",
		)
	}

	roomChainTestSend(&alice, "from the new computer")
	fetched := roomChainTestFetched[:]
	assert(
		len(fetched) == 2 &&
		slice.contains(fetched, ROOM_CHAIN_TEST_BOB) &&
		slice.contains(fetched, ROOM_CHAIN_TEST_CAROL),
		fmt.tprintf("expected each member's bundle fetched once, got %v", fetched),
	)
	// Either answer alone seals nothing.
	roomChainTestPin(&alice, bobBundle)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 0 &&
		len(roomChainTestOfKind(.SealedMessage)) == 0,
		"expected nothing sealed before every member's key is loaded",
	)
	roomChainTestPin(&alice, carolBundle)
	distribution := roomChainTestLast(.KeyEnvelope)
	decoded, decodeErr := common.checkEnvelopeV3Structure(distribution.request.bytes)
	assert(
		decodeErr == .None && decoded.wrapCount == 3,
		fmt.tprintf("expected a wrap for every member, got %d", decoded.wrapCount),
	)
	roomChainTestDeliverEnvelope(&alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	for state in ([]^State{&pair.bob, &carol}) {
		roomChainTestDeliverEnvelope(state, distribution, 1)
		roomChainTestDeliverMessage(state, message, 10)
		entry := roomChainTestEntry(state, 10)
		assert(
			entry != nil && entry.content == "from the new computer",
			fmt.tprintf("expected the first message opened, got %v", entry),
		)
	}
}

// #259 with protocol 42's refusals (#137): the epoch moved on because carol was added, and her
// key is not loaded. The refused messages wait for it, whatever else the server refuses
// meanwhile, and then go again, in order, on one chain that has a wrap for her.
@(test)
testRoomChainsRefusedMessagesWaitForTheNewMembersKey :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	carolBundle := roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(alice, carolBundle)
	roomChainTestForgetKEMKeys(alice, carolBundle)
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM

	roomChainTestSend(alice, "one")
	first := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, first, 1)
	roomChainTestSend(alice, "two")
	sent := roomChainTestOfKind(.SealedMessage)
	assert(
		len(sent) == 2 && len(roomChainTestFetched) == 0,
		"expected both sent, and no key fetched for someone who is no member",
	)

	stale := common.ROOM_KEY_OUT_OF_DATE_MESSAGE
	sentTestRefuse(alice, server, stale, sent[0].request.clientMessageID)
	adds := [2]^State{&pair.bob, &carol}
	log := roomChainTestLog(
		pair.serverKey,
		alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
	)
	roomChainTestDeliverLog(alice, 2, 3, log[2])
	expectWaiting :: proc(alice: ^State, queued, fetches: int, what: string) {
		room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		assert(
			len(room.queued) == queued &&
			len(room.inFlight) == 0 &&
			room.distribution == .None &&
			len(State_selectedRoomDraft(alice)) == 0 &&
			len(roomChainTestOfKind(.KeyEnvelope)) == 1 &&
			len(roomChainTestFetched) == fetches,
			fmt.tprintf(
				"expected %d queued and %d fetches after %s, got %v and %v",
				queued,
				fetches,
				what,
				room.queued,
				roomChainTestFetched,
			),
		)
	}
	expectWaiting(alice, 2, 1, "the refusal and the new log")
	// The second message's own refusal names it, so it says nothing about the fetch.
	sentTestRefuse(alice, server, stale, sent[1].request.clientMessageID)
	roomChainTestSend(alice, "three")
	expectWaiting(alice, 3, 1, "the second refusal")
	// One that names no message may be the fetch's: the queue stays, and the fetch goes out again
	// after a pause (#285), also when the user sends another message meanwhile.
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	sentTestRefuse(alice, server, common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE)
	expectWaiting(alice, 3, 1, "a refusal of something else")
	roomChainTestSend(alice, "four")
	expectWaiting(alice, 4, 1, "the next send")
	e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(1))
	expectWaiting(alice, 4, 2, "the pause")

	roomChainTestPin(alice, carolBundle)
	distribution := roomChainTestLast(.KeyEnvelope)
	decoded, decodeErr := common.checkEnvelopeV3Structure(distribution.request.bytes)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 2 &&
		distribution.request.epoch == 3 &&
		decodeErr == .None &&
		decoded.wrapCount == 3 &&
		common.SealedEnvelope_hasRecipient(decoded, ROOM_CHAIN_TEST_CAROL),
		fmt.tprintf("expected one chain with a wrap for carol, got %d wraps", decoded.wrapCount),
	)
	roomChainTestDeliverEnvelope(alice, distribution, 2)
	resent := roomChainTestOfKind(.SealedMessage)
	room := State_roomChainRoom(alice, server, roomID)
	assert(
		len(resent) == 6 && len(room.queued) == 0 && len(room.inFlight) == 4,
		fmt.tprintf("expected all four sent, got %d", len(resent) - 2),
	)
	for text, index in ([]string{"one", "two", "three", "four"}) {
		header, _ := common.decodeSealedRoomMessage(resent[2 + index].request.bytes)
		assert(
			room.inFlight[index].content == text &&
			header.header.epoch == 3 &&
			int(header.header.index) == index,
			fmt.tprintf("expected %q at index %d of epoch 3, got %v", text, index, header.header),
		)
	}
}

// #259: a member's key request is answered once the requester's key is loaded, also when the
// fetch was lost with the connection: sign-in fetches no bundle any more, so the request itself
// must ask again.
@(test)
testRoomChainsAnswerARequestOnceTheRequestersKeyLoads :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	bobBundle := roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB)
	roomChainTestSend(alice, "asked for later")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)

	roomChainTestForgetKEMKeys(alice, bobBundle)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	chainID := distribution.request.chainID
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB, chainID)
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB, chainID)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == before &&
		len(roomChainTestFetched) == 1 &&
		roomChainTestFetched[0] == ROOM_CHAIN_TEST_BOB,
		fmt.tprintf("expected one waiting answer and one fetch, got %v", roomChainTestFetched),
	)

	// The connection drops before the bundle arrives; the next session asks for it again.
	testApplyConnectedAs(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ALICE, true)
	assert(
		len(roomChainTestFetched) == 2 && roomChainTestFetched[1] == ROOM_CHAIN_TEST_BOB,
		fmt.tprintf("expected the lost fetch sent again, got %v", roomChainTestFetched),
	)
	alice.serverTransports[0].authenticatedUserID = ROOM_CHAIN_TEST_ALICE
	roomChainTestPin(alice, bobBundle)
	answers := roomChainTestOfKind(.KeyEnvelope)[before:]
	assert(len(answers) == 1, fmt.tprintf("expected one answer, got %d", len(answers)))
	roomChainTestDeliverEnvelope(bob, answers[0], 2)
	roomChainTestDeliverMessage(bob, message, 300)
	assert(
		roomChainTestEntry(bob, 300).content == "asked for later",
		"expected bob's message to open with the answer",
	)
}

// Who waits for a key asks as soon as its holder comes online, once (State_roomChainsPeerOnline).
// The holder's client has then just signed in and has no verified log yet: it answers when it has.
@(test)
testRoomChainsAnswerARequestOnceTheLogIsVerified :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestSend(alice, "asked for early")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)

	// alice's next start, before the room list and the log.
	again := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_ALICE)
	defer State_deinit(&again)
	again.recordRoomChainNotes = true
	Config_deinit(&again.config)
	again.config = Config_clone(alice.config)
	e2ee, _ := State_e2eeEnsureStore(&again, ROOM_CHAIN_TEST_SERVER)
	for chain in alice.e2ee[0].store.roomChains {
		KeyStore_addRoomChain(&e2ee.store, chain)
	}
	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	roomChainTestPin(
		&again,
		roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB),
		roomChainTestBundle(&carol, ROOM_CHAIN_TEST_CAROL),
	)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	chainID := distribution.request.chainID
	for requesterID in ([]int{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, ROOM_CHAIN_TEST_BOB}) {
		roomChainTestAsk(&again, ROOM_CHAIN_TEST_ALICE, requesterID, chainID)
	}
	roomChainTestListRoom(&again, 2)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == before &&
		roomChainTestLastNote(&again, .Answered) == nil,
		"expected no answer and no refusal without the log",
	)

	// With the log bob gets the key, once, and carol, who is no member, nothing.
	roomChainTestDeliverLog(&again, 0, 2, ..pair.log)
	answers := roomChainTestOfKind(.KeyEnvelope)[before:]
	assert(len(answers) == 1, fmt.tprintf("expected one answer, got %d", len(answers)))
	refused := roomChainTestLastNote(&again, .Answered)
	assert(
		refused.outcome == .Refused && refused.peerID == ROOM_CHAIN_TEST_CAROL,
		"expected carol refused",
	)
	roomChainTestDeliverEnvelope(bob, answers[0], 2)
	roomChainTestDeliverMessage(bob, message, 300)
	assert(
		roomChainTestEntry(bob, 300).content == "asked for early",
		"expected bob's message to open with the answer",
	)
}

// A member log that did not verify says nothing of who may have a key: a request is refused at
// once. It does not wait for the requester's key either, which would be fetched for it.
@(test)
testRoomChainsRefuseARequestWithAFailedLog :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	alice.recordRoomChainNotes = true
	bobBundle := roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB)
	roomChainTestSend(alice, "asked for in vain")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	broken := slice.clone(pair.log[1], context.temp_allocator)
	broken[len(broken) - 1] ~= 1
	roomChainTestDeliverLog(alice, 2, 3, broken)
	log := State_findRoomLog(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(log.status == .Failed, "expected the log refused")

	before := len(roomChainTestOfKind(.KeyEnvelope))
	unknown := distribution.request.chainID
	unknown[0] ~= 1
	for chainID, index in ([]common.ChainID{distribution.request.chainID, unknown}) {
		roomChainTestAsk(alice, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB, chainID)
		note := roomChainTestLastNote(alice, .Answered)
		assert(
			note != nil && note.ref.chainID == chainID && note.outcome == .Refused,
			fmt.tprintf("expected request %d refused, got %v", index, note),
		)
	}
	roomChainTestForgetKEMKeys(alice, bobBundle)
	fetched := len(roomChainTestFetched)
	chainID := distribution.request.chainID
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB, chainID)
	assert(len(roomChainTestFetched) == fetched, "expected bob's key not fetched")
	roomChainTestPin(alice, bobBundle)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == before,
		"expected no answer without a verified log",
	)
}

// #285, acceptance for rooms: the distribution of the chain is refused (the server's database is
// away), nothing else happens, and the messages go out once, in order, after a retry succeeds.
// The same chain is distributed again: nothing was sealed on it, so its indexes start at 0.
@(test)
testRoomChainsRefusedDistributionGoesOutAgain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS

	roomChainTestSend(alice, "one")
	for failure in 1 ..= E2EE_RETRY_NOTE_AFTER {
		e2eeRetryTestRefuse(alice, ROOM_CHAIN_TEST_SERVER)
		e2eeRetryTestRefuse(alice, ROOM_CHAIN_TEST_SERVER)
		waitsLong := buildRoomView(alice).status == ROOM_KEY_RETRY_TEXT
		assert(
			waitsLong == (failure >= E2EE_RETRY_NOTE_AFTER),
			fmt.tprintf("unexpected status after %d failures: %q", failure,
				buildRoomView(alice).status),
		)
		if failure == 1 {
			roomChainTestSend(alice, "two")
		}
		e2eeRetryTestAdvance(alice, E2EE_RETRY_DELAYS_MS[0] - 1)
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == failure,
			"expected nothing sent during the pause, not even for another message",
		)
		e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(failure))
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == failure + 1,
			fmt.tprintf("expected distribution %d by itself", failure + 1),
		)
	}
	envelopes := roomChainTestOfKind(.KeyEnvelope)
	distribution := envelopes[len(envelopes) - 1]
	assert(
		distribution.request.chainID == envelopes[0].request.chainID &&
		len(roomChainTestOfKind(.SealedMessage)) == 0,
		"expected the same chain, and no message before it is stored",
	)
	// Also when the server had stored an earlier copy and only its answer was lost.
	roomChainTestDeliverEnvelope(alice, envelopes[0], 1)
	roomChainTestDeliverEnvelope(alice, distribution, 2)
	for _ in 0 ..< 60 {
		e2eeRetryTestAdvance(alice, 60_000)
	}
	sent := roomChainTestOfKind(.SealedMessage)
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(
		len(sent) == 2 &&
		len(room.queued) == 0 &&
		room.setupRetry == {} &&
		len(roomChainTestOfKind(.KeyEnvelope)) == len(envelopes) &&
		buildRoomView(alice).status == "",
		fmt.tprintf("expected both sent once and nothing after that, got %d", len(sent)),
	)
	roomChainTestDeliverEnvelope(bob, distribution, 2)
	for text, index in ([]string{"one", "two"}) {
		header, _ := common.decodeSealedRoomMessage(sent[index].request.bytes)
		assert(int(header.header.index) == index, "expected indexes from 0, each used once")
		roomChainTestDeliverMessage(bob, sent[index], 400 + index)
		assert(
			roomChainTestEntry(bob, 400 + index).content == text,
			fmt.tprintf("expected bob to read %q", text),
		)
	}
}

// #285: a room message whose members' keys could not be fetched, and one whose member log could
// not, go out by themselves too.
@(test)
testRoomChainsRefusedKeyAndLogFetchesGoOutAgain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	bobBundle := roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB)

	roomChainTestForgetKEMKeys(alice, bobBundle)
	roomChainTestSend(alice, "one")
	assert(len(roomChainTestFetched) == 1, "expected bob's key fetched before sealing")
	for failure in 1 ..= E2EE_RETRY_NOTE_AFTER {
		e2eeRetryTestRefuse(alice, ROOM_CHAIN_TEST_SERVER)
		e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(failure))
		assert(
			len(roomChainTestFetched) == 1 + failure &&
			len(roomChainTestOfKind(.KeyEnvelope)) == 0,
			fmt.tprintf("expected fetch %d and no envelope, got %v", 1 + failure,
				roomChainTestFetched),
		)
	}
	assert(buildRoomView(alice).status == ROOM_KEY_RETRY_TEXT, "expected the longer text")
	roomChainTestPin(alice, bobBundle)
	roomChainTestDeliverEnvelope(alice, roomChainTestLast(.KeyEnvelope), 1)
	assert(len(roomChainTestOfKind(.SealedMessage)) == 1, "expected the message sent")

	// A new session knows the log only from its answer, which is refused.
	log := State_findRoomLog(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	log.status = .Unknown
	roomChainTestSend(alice, "two")
	assert(log.status == .Loading && log.fetching, "expected the log fetched for the message")
	e2eeRetryTestRefuse(alice, ROOM_CHAIN_TEST_SERVER)
	State_roomChainsPump(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(log.status == .Unknown && !log.fetching, "expected no fetch during the pause")
	e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(1))
	assert(log.fetching, "expected the log fetched again")
	roomChainTestDeliverLog(alice, 0, 2, ..pair.log)
	for _ in 0 ..< 60 {
		e2eeRetryTestAdvance(alice, 60_000)
	}
	assert(
		len(roomChainTestOfKind(.SealedMessage)) == 2 && log.fetchRetry == {},
		"expected the second message sent once",
	)
}

// #285: messages that wait for a room's envelopes ask again when that fetch was refused.
@(test)
testRoomChainsRefusedEnvelopeFetchGoesOutAgain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestSend(alice, "read me later")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	roomChainTestDeliverMessage(bob, roomChainTestLast(.SealedMessage), 410)
	assert(len(roomChainTestOfKind(.FetchKeys)) == 1, "expected bob to fetch the room's keys")
	e2eeRetryTestRefuse(bob, ROOM_CHAIN_TEST_SERVER)
	e2eeRetryTestAdvance(bob, E2EE_RETRY_DELAYS_MS[0] - 1)
	assert(len(roomChainTestOfKind(.FetchKeys)) == 1, "expected a pause first")
	e2eeRetryTestAdvance(bob, e2eeRetryTestPauseMS(1))
	assert(len(roomChainTestOfKind(.FetchKeys)) == 2, "expected the keys fetched again")
	room := State_roomChainRoom(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(room.setupRetry.failures == 1, "expected the refusal still counted")
	roomChainTestDeliverNoKeys(bob)
	assert(
		room.keysFetched && room.setupRetry == {},
		"expected the answer to end the pauses, so a later refusal starts with the first one",
	)
	roomChainTestDeliverEnvelope(bob, distribution, 1)
	assert(
		roomChainTestEntry(bob, 410).content == "read me later",
		"expected the message opened",
	)
}

// The server's answer to a fetch of the room's envelopes: there are none.
roomChainTestDeliverNoKeys :: proc(state: ^State) {
	page := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(state, &page)
}

// #285: a refusal concerned both the fetch of the room's envelopes and the distribution of this
// client's chain, and the fetch is answered after all. The message still waits for its chain,
// which must go out again.
@(test)
testRoomChainsFetchAnswerKeepsTheRetryOfTheQueue :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestSend(alice, "read me later")
	roomChainTestDeliverEnvelope(alice, roomChainTestLast(.KeyEnvelope), 1)
	roomChainTestDeliverMessage(bob, roomChainTestLast(.SealedMessage), 420)
	roomChainTestSend(bob, "waiting for my chain")
	assert(
		len(roomChainTestOfKind(.FetchKeys)) == 1 && len(roomChainTestOfKind(.KeyEnvelope)) == 2,
		"expected bob's fetch and his distribution on their way",
	)
	e2eeRetryTestRefuse(bob, ROOM_CHAIN_TEST_SERVER)
	roomChainTestDeliverNoKeys(bob)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 2, "expected the pause kept")
	e2eeRetryTestAdvance(bob, e2eeRetryTestPauseMS(1))
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 3, "expected bob's chain distributed again")
	roomChainTestDeliverEnvelope(bob, roomChainTestLast(.KeyEnvelope), 2)
	assert(
		len(roomChainTestOfKind(.SealedMessage)) == 2 &&
		State_roomChainRoom(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).setupRetry == {},
		"expected bob's message sent, and nothing left to wait for",
	)
}

// #285: a distribution the transport did not take waits for the pause too, whatever else moves
// the queue along meanwhile.
@(test)
testRoomChainsUnsentDistributionWaitsForThePause :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestSendFails = true
	roomChainTestSend(alice, "one")
	roomChainTestSendFails = false
	State_roomChainsPump(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	roomChainTestSend(alice, "two")
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 0, "expected nothing sent during the pause")
	e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(1))
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 1, "expected the distribution after it")
	roomChainTestDeliverEnvelope(alice, roomChainTestLast(.KeyEnvelope), 1)
	assert(len(roomChainTestOfKind(.SealedMessage)) == 2, "expected both messages sent")
}

// #276, #285: the user list, which the server sends once its database is back, ends a long pause
// of a room's requests too, not only of the ones for keys.
@(test)
testRoomChainsRetrySoonerOnceTheUserListArrives :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestSend(alice, "one")
	log := State_findRoomLog(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	for failure in 1 ..= 5 {
		e2eeRetryTestRefuse(alice, ROOM_CHAIN_TEST_SERVER)
		E2EERetry_failed(&log.fetchRetry, alice.e2eeNowOverrideMS, 0)
		if failure < 5 {
			e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(failure))
		}
	}
	distributions := len(roomChainTestOfKind(.KeyEnvelope))
	e2eeRetryTestAdvance(alice, 5_000)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == distributions,
		"expected a pause of a minute after five failures",
	)
	list := ClientTransportRuntimeEvent {
		kind     = .UserListReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	roomChainTestApply(alice, &list)
	soon := e2eeRetryTestPauseMS(1) - E2EE_RETRY_DELAYS_MS[0]
	assert(
		log.fetchRetry.dueMS <= alice.e2eeNowOverrideMS + soon,
		"expected the member log's next try soon",
	)
	e2eeRetryTestAdvance(alice, soon)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == distributions + 1,
		"expected the chain distributed again soon",
	)
}

@(test)
testRoomChainsFailuresAreFinal :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob

	roomChainTestSend(alice, "genuine")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	roomChainTestDeliverEnvelope(bob, distribution, 1)
	message := roomChainTestLast(.SealedMessage)

	// A flipped byte in the body fails the signature for good: nobody is known to have sent
	// it, so it is not shown at all (#90).
	tampered := message
	tampered.request.bytes = make([]u8, len(message.request.bytes), context.temp_allocator)
	copy(tampered.request.bytes, message.request.bytes)
	tampered.request.bytes[80] ~= 1
	roomChainTestDeliverMessage(bob, tampered, 400)
	failed := roomChainTestEntry(bob, 400)
	assert(
		failed.security.protection == .Hidden &&
		failed.security.failure == .Sealed &&
		failed.security.sealedError == .BadSignature &&
		!roomMessageShown(failed.security),
		fmt.tprintf("expected a bad signature hidden, got %v", failed.security),
	)
	State_switchToChannel(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	for line in buildRoomView(bob).lines {
		assert(line.messageID != 400, "expected the hidden message left out of the transcript")
	}

	// The same bytes under bob's name: signed by alice, so they do not verify as his.
	asBob := message
	asBob.userID = ROOM_CHAIN_TEST_BOB
	roomChainTestDeliverMessage(alice, asBob, 401)
	assert(
		roomChainTestEntry(alice, 401).security.protection == .Hidden,
		"expected a message moved to another sender hidden",
	)

	// Plaintext in an encrypted room is never shown as a message.
	plain := ClientTransportRuntimeEvent {
		kind           = .RoomChatReceived,
		serverID       = ROOM_CHAIN_TEST_SERVER,
		roomID         = ROOM_CHAIN_TEST_ROOM,
		senderID       = ROOM_CHAIN_TEST_ALICE,
		senderNickname = strings.clone("alice"),
		messageID      = 402,
		timestamp      = strings.clone("2024-11-14 16:00:00+00"),
		message        = strings.clone("readable by the server"),
	}
	roomChainTestApply(bob, &plain)
	notSealed := roomChainTestEntry(bob, 402)
	assert(
		notSealed.security.protection == .Hidden &&
		notSealed.security.failure == .NotSealed &&
		notSealed.content == "",
		"expected plaintext in an encrypted room hidden",
	)

	// Reopening never changes a refusal.
	State_roomChainsReopenPending(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(roomChainTestEntry(bob, 400).security.protection == .Hidden, "expected it final")
}

@(test)
testKeyStoreKeepsRoomChains :: proc(t: ^testing.T) {
	_, serverKey, _ := common.generateIdentityKeyPair()
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	chain := KeyStoreRoomChain {
		roomID       = 5,
		epoch        = 3,
		senderUserID = 2,
		startIndex   = 0,
	}
	chain.chainID[0] = 1
	chain.chainKey[0] = 7
	assert(KeyStore_addRoomChain(&store, chain), "expected the chain added")
	assert(!KeyStore_addRoomChain(&store, chain), "expected a second copy refused")
	bad := chain
	bad.epoch = 0
	assert(!KeyStore_addRoomChain(&store, bad), "expected epoch 0 refused")

	data, ok := keyStoreEncode(store)
	assert(ok, "expected the store to encode")
	defer delete(data)
	assert(strings.contains(string(data), `"format": 10`), "expected format 10")
	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	got, found := KeyStore_roomChain(&parsed, 5, 3, 2, chain.chainID)
	assert(
		parsed.writable && found && got.chainKey == chain.chainKey && got.startIndex == 0,
		"expected the chain back after a round trip",
	)

	// A damaged chain entry makes the store read-only, so it is never written over.
	damaged, _ := strings.replace(string(data), `"start_index": 0`, `"start_index": 5000`, 1)
	defer delete(damaged)
	broken := keyStoreParse(transmute([]u8)damaged, serverKey)
	defer KeyStore_deinit(&broken)
	assert(!broken.writable, "expected a damaged chain entry to make the store read-only")
}

// Format 6 (#85): what the store says of the message cache's files, which a key backup leaves
// out, and which a format 5 file does not have.
@(test)
testKeyStoreKeepsCacheFiles :: proc(t: ^testing.T) {
	_, serverKey, _ := common.generateIdentityKeyPair()
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	room := KeyStoreCacheFile {
		kind         = .Room,
		id           = 5,
		fileID       = 0xa5,
		lastSequence = 812,
		eraseAt      = 1_731_600_000,
		endedAt      = 1_731_600_001,
	}
	direct := KeyStoreCacheFile {
		kind         = .Direct,
		id           = 5,
		fileID       = 0x5a,
		lastSequence = 3,
	}
	ended := KeyStoreCacheFile {
		kind    = .Room,
		id      = 6,
		endedAt = 1_731_600_002,
	}
	for file in ([]KeyStoreCacheFile{room, direct, ended}) {
		testing.expect(t, KeyStore_setCacheFile(&store, file), "expected news")
		testing.expect(t, !KeyStore_setCacheFile(&store, file), "expected no news")
	}
	testing.expect(
		t,
		!KeyStore_setCacheFile(&store, {kind = .Direct, id = 9}),
		"expected nothing noted about a file that is not there",
	)
	data, ok := keyStoreEncode(store)
	testing.expect(t, ok, "expected the store to encode")
	defer delete(data)
	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	testing.expect(t, parsed.writable, parsed.loadError)
	testing.expect(
		t,
		slice.equal(parsed.cacheFiles[:], []KeyStoreCacheFile{room, direct, ended}),
		fmt.tprintf("expected the files back, got %v", parsed.cacheFiles),
	)
	// A file that is gone, of a room that did not end, needs no entry.
	testing.expect(t, KeyStore_setCacheFile(&parsed, {kind = .Direct, id = 5}), "expected news")
	testing.expect_value(t, len(parsed.cacheFiles), 2)

	backup := KeyStore_cloneForBackup(store)
	defer KeyStore_deinit(&backup)
	testing.expect_value(t, len(backup.cacheFiles), 3)

	for change in ([][2]string {
			{`"last_sequence": 812,`, `"last_sequence": 812, "peer_user_id": 7,`},
			{`"room_id": 6`, `"room_id": 5`},
			{`"room_id": 6`, `"room_id": -6`},
			{`"a5a5`, `"zza5`},
		}) {
		damaged, changed := strings.replace(
			string(data),
			change[0],
			change[1],
			1,
			context.temp_allocator,
		)
		broken := keyStoreParse(transmute([]u8)damaged, serverKey)
		defer KeyStore_deinit(&broken)
		testing.expectf(t, !broken.writable, "%s: expected a read-only store", change[1])
		_ = changed
	}
	older, _ := strings.replace(
		string(data),
		`"format": 8`,
		`"format": 5`,
		1,
		context.temp_allocator,
	)
	formatFive := keyStoreParse(transmute([]u8)older, serverKey)
	defer KeyStore_deinit(&formatFive)
	testing.expect(t, formatFive.writable, "expected a format 5 file to load")
	free_all(context.temp_allocator)
}

@(test)
testServerTimestampsKeepTheirMicroseconds :: proc(t: ^testing.T) {
	for text in ([]string {
			"2026-11-14 21:10:51.123456+00",
			"1969-12-31 23:59:59.000001+00",
			"2024-02-29 00:00:00.000000+00",
		}) {
		microseconds, ok := parseServerTimestampUS(text)
		testing.expectf(t, ok, "expected %q parsed", text)
		again := formatServerTimestampUS(microseconds)
		defer delete(again)
		testing.expect_value(t, again, text)
	}
	short, _ := parseServerTimestampUS("2026-11-14 21:10:51.5+00")
	whole, _ := parseServerTimestampUS("2026-11-14 21:10:51+00")
	testing.expect_value(t, short - whole, 500_000)
}

@(test)
testServerTimestampsParseToUnixSeconds :: proc(t: ^testing.T) {
	cases := [?]struct {
		text:    string,
		seconds: i64,
		ok:      bool,
	} {
		{"1970-01-01 00:00:00+00", 0, true},
		{"2024-11-14 16:00:00.123456+00", 1731600000, true},
		{"2024-11-14 10:00:00-06", 1731600000, true},
		{"2024-11-14 21:30:00+05:30", 1731600000, true},
		{"2024-11-14T16:00:00Z", 0, false},
		{"not a time", 0, false},
		{"2024-02-29 00:00:00+00", 1709164800, true},
		{"2023-02-29 00:00:00+00", 0, false},
		{"2024-13-01 00:00:00+00", 0, false},
		{"2024-11-14 24:00:00+00", 0, false},
	}
	for c in cases {
		seconds, ok := parseServerTimestampUnix(c.text)
		assert(
			ok == c.ok && (!ok || seconds == c.seconds),
			fmt.tprintf("expected %q to parse to %d (%v), got %d (%v)", c.text, c.seconds, c.ok,
				seconds, ok),
		)
	}
}

// ── Full history (protocol 20, design 6.6) ───────────────────────

ROOM_CHAIN_TEST_DAVE :: 54

// alice, bob and carol, pinned to each other. The log (signed by alice) creates the room with
// history, adds bob (epoch 2) and carol (epoch 3); alice and bob verified it up to epoch 2 and
// both hold alice's chain (alpha, "alice before carol") and bob's (beta, "bob before carol").
RoomChainTestTrio :: struct {
	serverKey: common.IdentityPublicKeyBytes,
	history:   common.RoomHistoryVisibility,
	alice:     State,
	bob:       State,
	carol:     State,
	log:       [][]u8,
	alpha:     RoomChainTestSent,
	beta:      RoomChainTestSent,
	fromAlice: RoomChainTestSent,
	fromBob:   RoomChainTestSent,
}

roomChainTestTrio :: proc(history: common.RoomHistoryVisibility) -> (trio: RoomChainTestTrio) {
	_, trio.serverKey, _ = common.generateIdentityKeyPair()
	trio.history = history
	trio.alice = roomChainTestState(trio.serverKey, ROOM_CHAIN_TEST_ALICE)
	trio.bob = roomChainTestState(trio.serverKey, ROOM_CHAIN_TEST_BOB)
	trio.carol = roomChainTestState(trio.serverKey, ROOM_CHAIN_TEST_CAROL)
	aliceBundle := roomChainTestBundle(&trio.alice, ROOM_CHAIN_TEST_ALICE)
	bobBundle := roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB)
	carolBundle := roomChainTestBundle(&trio.carol, ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(&trio.alice, bobBundle, carolBundle)
	roomChainTestPin(&trio.bob, aliceBundle, carolBundle)
	roomChainTestPin(&trio.carol, aliceBundle, bobBundle)
	adds := [2]^State{&trio.bob, &trio.carol}
	trio.log = roomChainTestLog(
		trio.serverKey,
		&trio.alice,
		adds[:],
		{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL},
		common.RoomLogHistoryVisibility(u8(history)),
	)
	for state in ([]^State{&trio.alice, &trio.bob}) {
		roomChainTestListRoom(state, 2, history)
		roomChainTestDeliverLog(state, 0, 2, ..trio.log[:2])
	}
	roomChainTestSend(&trio.alice, "alice before carol")
	trio.alpha = roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(&trio.alice, trio.alpha, 1)
	roomChainTestDeliverEnvelope(&trio.bob, trio.alpha, 1)
	trio.fromAlice = roomChainTestLast(.SealedMessage)
	roomChainTestSend(&trio.bob, "bob before carol")
	trio.beta = roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(&trio.bob, trio.beta, 2)
	roomChainTestDeliverEnvelope(&trio.alice, trio.beta, 2)
	trio.fromBob = roomChainTestLast(.SealedMessage)
	assert(
		trio.alpha.userID == ROOM_CHAIN_TEST_ALICE && trio.beta.userID == ROOM_CHAIN_TEST_BOB,
		"expected one distribution from each",
	)
	assert(
		KeyStore_roomChainCount(trio.alice.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 2,
		"expected alice to hold both chains",
	)
	return
}

roomChainTestTrioDeinit :: proc(trio: ^RoomChainTestTrio) {
	State_deinit(&trio.alice)
	State_deinit(&trio.bob)
	State_deinit(&trio.carol)
}

// carol verifies the whole log, her own addition included.
roomChainTestCarolJoins :: proc(trio: ^RoomChainTestTrio) {
	roomChainTestListRoom(&trio.carol, 3, trio.history)
	roomChainTestDeliverLog(&trio.carol, 0, 3, ..trio.log)
	assert(
		State_roomLogEpoch(&trio.carol, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM) == 3,
		"expected carol to verify the log at epoch 3",
	)
}

// A RoomKeyForward of (epoch, senderID's chain chainID from startIndex at chainKey) signed by
// signer and sent by forwarderID's session, sealed to recipient (borrowed until the next clear).
@(private = "file")
roomChainTestForge :: proc(
	serverKey: common.IdentityPublicKeyBytes,
	signer: ^State,
	forwarderID, epoch, senderID: int,
	chainID: common.ChainID,
	startIndex: u32,
	chainKey: common.ChainKey,
	recipient: ^State,
	recipientID: int,
) -> RoomChainTestSent {
	privateKey, _ := common.identityPrivateKeyFromHex(signer.config.private_key)
	bundle := roomChainTestBundle(recipient, recipientID)
	recipientKEM, _ := Config_kemEncapsulationKey(recipient.config)
	binding := roomChainTestBinding(signer, epoch, senderID)
	buffer: [common.SEALED_ENVELOPE_V1_MAX_BYTES]u8
	n, err := common.sealRoomKeyForward(
		common.RoomKeyForwardAADFields {
			serverIdentityPublicKey = serverKey,
			roomID = ROOM_CHAIN_TEST_ROOM,
			epoch = epoch,
			senderUserID = senderID,
			chainID = chainID,
			forwarderUserID = forwarderID,
			recipientUserID = recipientID,
			binding = binding,
		},
		startIndex,
		chainKey,
		{{recipientID, bundle.encryptionPublicKey, recipientKEM}},
		privateKey,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the forged forward to seal, got %v", err))
	bytes := make([]u8, n, context.temp_allocator)
	copy(bytes, buffer[:n])
	return RoomChainTestSent {
		request = {
			kind = .KeyEnvelope,
			roomID = ROOM_CHAIN_TEST_ROOM,
			epoch = epoch,
			senderUserID = senderID,
			chainID = chainID,
			logHash = binding.logHash,
			deviceKey = binding.chainDeviceKey,
			bytes = bytes,
		},
		userID = forwarderID,
	}
}

// What an envelope of senderID's chain in epoch names when its device is the account key, as state
// sees the log.
@(private = "file")
roomChainTestBinding :: proc(state: ^State, epoch, senderID: int) -> common.RoomKeyBinding {
	logHash, _ := State_roomLogHashAt(
		state,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		epoch,
	)
	return {logHash, roomChainTestDevice(state, senderID)}
}

// The account key of userID as the device it is, as far as state knows it (zeros otherwise).
@(private = "file")
roomChainTestDevice :: proc(state: ^State, userID: int) -> common.DevicePublicKeyBytes {
	known, _ := State_accountDevices(state, ROOM_CHAIN_TEST_SERVER, userID).?
	return common.DevicePublicKeyBytes(known.accountKey)
}

// The same forward as clients sealed it before protocol 49 (version 1 or 2), by alice of bob's
// chain beta, to recipient's keys as carol's.
@(private = "file")
roomChainTestStoredForward :: proc(
	trio: ^RoomChainTestTrio,
	version: u8,
	recipient: common.EnvelopeRecipient,
	chainKey: common.ChainKey,
) -> RoomChainTestSent {
	fields := common.RoomKeyForwardAADFields {
		serverIdentityPublicKey = trio.serverKey,
		roomID                  = ROOM_CHAIN_TEST_ROOM,
		epoch                   = 2,
		senderUserID            = ROOM_CHAIN_TEST_BOB,
		chainID                 = trio.beta.request.chainID,
		forwarderUserID         = ROOM_CHAIN_TEST_ALICE,
		recipientUserID         = ROOM_CHAIN_TEST_CAROL,
	}
	plaintext: [common.SENDER_KEY_DISTRIBUTION_SIZE]u8
	common.encodeSenderKeyDistribution(
		{
			roomID = fields.roomID,
			epoch = fields.epoch,
			chainID = fields.chainID,
			chainKey = chainKey,
		},
		plaintext[:],
	)
	aad := common.makeRoomKeyForwardAAD(fields)
	recipients := [1]common.EnvelopeRecipient{recipient}
	return {
		request = {
			kind = .KeyEnvelope,
			roomID = fields.roomID,
			epoch = fields.epoch,
			senderUserID = fields.senderUserID,
			chainID = fields.chainID,
			bytes = testSealStoredEnvelope(
				&trio.alice,
				version,
				.RoomKeyForward,
				aad[:],
				plaintext[:],
				recipients[:],
			),
		},
		userID = ROOM_CHAIN_TEST_ALICE,
	}
}

// The last note of kind in state (nil when none).
@(private = "file")
roomChainTestLastNote :: proc(state: ^State, kind: RoomChainNoteKind) -> ^RoomChainNote {
	for index := len(state.roomChainNotes) - 1; index >= 0; index -= 1 {
		if state.roomChainNotes[index].kind == kind {
			return &state.roomChainNotes[index]
		}
	}
	return nil
}

roomChainTestAsk :: proc(
	state: ^State,
	senderID, requesterID: int,
	chainID: common.ChainID,
	epoch := 2,
) {
	device := roomChainTestDevice(state, requesterID)
	if device == {} {
		device[0] = 1 // Somebody whom state does not know
	}
	asked := ClientTransportRuntimeEvent {
		kind           = .RoomKeyRequested,
		serverID       = ROOM_CHAIN_TEST_SERVER,
		roomID         = ROOM_CHAIN_TEST_ROOM,
		roomKeyEpoch   = epoch,
		roomKeyChainID = chainID,
		roomKeyDevice  = device,
		peerUserID     = requesterID,
		senderID       = senderID,
	}
	roomChainTestApply(state, &asked)
}

@(test)
testRoomChainsFullHistoryInviterForwardsWhatItHolds :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice, bob, carol := &trio.alice, &trio.bob, &trio.carol

	// alice's Add of carol verifies: she seals both chains to carol, her own as a SenderKey
	// re-seal and bob's as a RoomKeyForward, each with carol's wrap only.
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	forwards := roomChainTestOfKind(.KeyEnvelope)[before:]
	assert(len(forwards) == 2, fmt.tprintf("expected two chains forwarded, got %d", len(forwards)))
	// The newest chain first (#79), which is bob's.
	own, _ := common.checkEnvelopeV3Structure(forwards[1].request.bytes)
	other, _ := common.checkEnvelopeV3Structure(forwards[0].request.bytes)
	assert(
		forwards[1].userID == ROOM_CHAIN_TEST_ALICE &&
		forwards[1].request.senderUserID == 0 &&
		forwards[1].request.chainID == trio.alpha.request.chainID &&
		forwards[1].request.epoch == 2 &&
		own.kind == .SenderKey &&
		own.wrapCount == 1 &&
		common.SealedEnvelope_recipientUserID(own, 0) == ROOM_CHAIN_TEST_CAROL,
		"expected alice's own chain re-sealed to carol as a SenderKey envelope",
	)
	assert(
		forwards[0].userID == ROOM_CHAIN_TEST_ALICE &&
		forwards[0].request.senderUserID == ROOM_CHAIN_TEST_BOB &&
		forwards[0].request.chainID == trio.beta.request.chainID &&
		other.kind == .RoomKeyForward &&
		other.wrapCount == 1 &&
		common.SealedEnvelope_recipientUserID(other, 0) == ROOM_CHAIN_TEST_CAROL,
		"expected bob's chain forwarded to carol as a RoomKeyForward",
	)
	note := roomChainTestLastNote(alice, .Answered)
	assert(
		note != nil &&
		note.outcome == .Stored &&
		note.peerID == ROOM_CHAIN_TEST_CAROL &&
		note.forwarderID == 0 &&
		note.ref.senderUserID == ROOM_CHAIN_TEST_ALICE,
		"expected alice's note of her own chain",
	)

	// bob verifies the same Add but did not sign it: he forwards nothing.
	before = len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(bob, 2, 3, trio.log[2])
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == before, "expected bob to forward nothing")

	// carol takes both and reads the older messages, each verified against its real sender.
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverEnvelope(carol, forwards[1], 10)
	roomChainTestDeliverEnvelope(carol, forwards[0], 11)
	key := roomChainTestLastNote(carol, .Key)
	assert(
		key != nil && key.outcome == .Unchecked && key.forwarderID == ROOM_CHAIN_TEST_ALICE,
		"expected carol to keep the forward from alice unchecked until a message opens (#78)",
	)
	assert(
		KeyStore_roomChainCount(carol.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 2,
		"expected carol to hold both older chains",
	)
	roomChainTestDeliverMessage(carol, trio.fromAlice, 500)
	roomChainTestDeliverMessage(carol, trio.fromBob, 501)
	key = roomChainTestLastNote(carol, .Key)
	assert(
		key != nil && key.outcome == .Stored && key.forwarderID == ROOM_CHAIN_TEST_ALICE,
		"expected bob's message to check the forward from alice",
	)
	for chain in carol.e2ee[0].store.roomChains {
		assert(!chain.unchecked, "expected both chains checked by their messages")
	}
	for expected in ([]struct {
			id:   int,
			text: string,
		}{{500, "alice before carol"}, {501, "bob before carol"}}) {
		entry := roomChainTestEntry(carol, expected.id)
		assert(
			entry != nil &&
			entry.security.protection == .Encrypted &&
			entry.content == expected.text,
			fmt.tprintf("expected carol to open %q, got %v", expected.text, entry.security),
		)
	}
	// bob's message presented as alice's still fails: the forwarder gave access, not authorship.
	asAlice := trio.fromBob
	asAlice.userID = ROOM_CHAIN_TEST_ALICE
	roomChainTestDeliverMessage(carol, asAlice, 502)
	assert(
		roomChainTestEntry(carol, 502).security.protection != .Encrypted,
		"expected a message moved to another sender to stay closed",
	)
}

@(test)
testRoomChainsFullHistoryAnyMemberAnswersKeyRequests :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol

	// alice after a restart: the same profile and chains, the whole log replayed (so no
	// forwards of her own Add, which an earlier run sent).
	again := roomChainTestState(trio.serverKey, ROOM_CHAIN_TEST_ALICE)
	defer State_deinit(&again)
	Config_deinit(&again.config)
	again.config = Config_clone(trio.alice.config)
	e2ee, _ := State_e2eeEnsureStore(&again, ROOM_CHAIN_TEST_SERVER)
	for chain in trio.alice.e2ee[0].store.roomChains {
		KeyStore_addRoomChain(&e2ee.store, chain)
	}
	roomChainTestPin(
		&again,
		roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB),
		roomChainTestBundle(carol, ROOM_CHAIN_TEST_CAROL),
	)
	roomChainTestListRoom(&again, 3, .Full)
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(&again, 0, 3, ..trio.log)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == before, "expected no forward on a replay")

	// carol meets bob's message without its key: she fetches, finds nothing, and asks.
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverMessage(carol, trio.fromBob, 600)
	waiting := roomChainTestEntry(carol, 600)
	assert(
		waiting.security.protection == .Pending && waiting.security.wait == .Key,
		"expected bob's message waiting for its key",
	)
	page := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(carol, &page)
	requests := len(roomChainTestOfKind(.RequestKey))
	request := roomChainTestLast(.RequestKey)
	assert(
		request.userID == ROOM_CHAIN_TEST_CAROL &&
		request.request.senderUserID == ROOM_CHAIN_TEST_BOB &&
		request.request.chainID == trio.beta.request.chainID,
		"expected carol to ask for bob's chain",
	)
	// A member comes online: the request goes out again, since that member may hold it.
	presence := ClientTransportRuntimeEvent {
		kind     = .UserPresenceChanged,
		serverID = ROOM_CHAIN_TEST_SERVER,
		user     = {id = ROOM_CHAIN_TEST_ALICE, nickname = strings.clone("alice"), isOnline = true},
	}
	roomChainTestApply(carol, &presence)
	assert(
		len(roomChainTestOfKind(.RequestKey)) == requests + 1,
		"expected the request again when alice came online",
	)
	// Someone who is not a member coming online asks nothing again.
	outsider := ClientTransportRuntimeEvent {
		kind     = .UserPresenceChanged,
		serverID = ROOM_CHAIN_TEST_SERVER,
		user     = {id = ROOM_CHAIN_TEST_DAVE, nickname = strings.clone("dave"), isOnline = true},
	}
	roomChainTestApply(carol, &outsider)
	assert(len(roomChainTestOfKind(.RequestKey)) == requests + 1, "expected no request for dave")

	// alice, not the sender, answers with a RoomKeyForward of bob's chain to carol.
	roomChainTestAsk(&again, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, trio.beta.request.chainID)
	answer := roomChainTestLast(.KeyEnvelope)
	decoded, _ := common.checkEnvelopeV3Structure(answer.request.bytes)
	assert(
		answer.userID == ROOM_CHAIN_TEST_ALICE &&
		answer.request.senderUserID == ROOM_CHAIN_TEST_BOB &&
		decoded.kind == .RoomKeyForward &&
		decoded.wrapCount == 1,
		"expected alice to forward bob's chain",
	)
	roomChainTestDeliverEnvelope(carol, answer, 20)
	opened := roomChainTestEntry(carol, 600)
	assert(
		opened.security.protection == .Encrypted && opened.content == "bob before carol",
		"expected bob's message to open with alice's forward",
	)
	// Asked again (bob also answered, or the request came twice): nothing more is sent.
	sent := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestAsk(&again, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, trio.beta.request.chainID)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == sent, "expected one answer per chain")
	// A second copy reaching carol (bob's answer) is a duplicate, and changes nothing.
	roomChainTestDeliverEnvelope(carol, answer, 21)
	assert(roomChainTestLastNote(carol, .Key).outcome == .Duplicate, "expected a duplicate")

	// A chain alice does not hold, and a requester who is not a member, get nothing.
	unknown := common.ChainID{}
	unknown[0] = 0xee
	roomChainTestAsk(&again, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, unknown)
	assert(roomChainTestLastNote(&again, .Answered).outcome == .NotHeld, "expected not held")
	roomChainTestAsk(&again, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_DAVE, trio.beta.request.chainID)
	assert(roomChainTestLastNote(&again, .Answered).outcome == .Refused, "expected dave refused")
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == sent, "expected no envelope for either")
}

@(test)
testRoomChainsFullHistoryForwardsAreChecked :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverMessage(carol, trio.fromBob, 700)
	held, _ := KeyStore_roomChain(
		&trio.alice.e2ee[0].store,
		ROOM_CHAIN_TEST_ROOM,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
	)
	betaKey, betaStart := held.chainKey, held.startIndex

	// Signed by bob but presented as alice's forward: the signature is checked against alice.
	byBob := roomChainTestForge(
		trio.serverKey,
		&trio.bob,
		ROOM_CHAIN_TEST_ALICE,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
		betaStart,
		betaKey,
		carol,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestDeliverEnvelope(carol, byBob, 30)
	note := roomChainTestLastNote(carol, .Key)
	assert(
		note.outcome == .Failed && note.error == .BadSignature,
		fmt.tprintf("expected a bad signature, got %v %v", note.outcome, note.error),
	)
	// From dave, who was never a member: not allowed, whatever he signed.
	dave := roomChainTestState(trio.serverKey, ROOM_CHAIN_TEST_DAVE)
	defer State_deinit(&dave)
	byDave := roomChainTestForge(
		trio.serverKey,
		&dave,
		ROOM_CHAIN_TEST_DAVE,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
		betaStart,
		betaKey,
		carol,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestDeliverEnvelope(carol, byDave, 31)
	assert(roomChainTestLastNote(carol, .Key).outcome == .NotAllowed, "expected dave refused")
	// A chain of carol's own in epoch 2, when she was not a member: its sender fails the log.
	carolsChain := trio.beta.request.chainID
	carolsChain[0] ~= 0x55
	notMember := roomChainTestForge(
		trio.serverKey,
		&trio.alice,
		ROOM_CHAIN_TEST_ALICE,
		2,
		ROOM_CHAIN_TEST_CAROL,
		carolsChain,
		0,
		betaKey,
		carol,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestDeliverEnvelope(carol, notMember, 32)
	assert(
		roomChainTestLastNote(carol, .Key).outcome == .NotMember,
		"expected a chain whose sender was not a member of its epoch refused",
	)
	assert(
		KeyStore_roomChainCount(carol.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 0,
		"expected carol to hold nothing yet",
	)
	assert(
		roomChainTestEntry(carol, 700).security.protection == .Pending,
		"expected bob's message still waiting",
	)
	// The genuine forward from alice opens it.
	genuine := roomChainTestForge(
		trio.serverKey,
		&trio.alice,
		ROOM_CHAIN_TEST_ALICE,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
		betaStart,
		betaKey,
		carol,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestDeliverEnvelope(carol, genuine, 33)
	assert(
		roomChainTestEntry(carol, 700).content == "bob before carol",
		"expected the genuine forward to open bob's message",
	)
}

@(test)
testRoomChainsFromJoinNeverForwards :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.FromJoin)
	defer roomChainTestTrioDeinit(&trio)
	alice, carol := &trio.alice, &trio.carol

	// alice signs carol's Add in a From join room: nothing older goes to carol.
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == before, "expected no forward in From join")
	// Nor on request: not bob's chain, and not her own from before carol joined.
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, trio.beta.request.chainID)
	assert(roomChainTestLastNote(alice, .Answered).outcome == .Refused, "expected refused")
	roomChainTestAsk(
		alice,
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_CAROL,
		trio.alpha.request.chainID,
	)
	assert(roomChainTestLastNote(alice, .Answered).outcome == .Refused, "expected refused")
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == before, "expected no envelope at all")

	// A forward reaching carol anyway (a client that broke the rule) is not taken.
	roomChainTestCarolJoins(&trio)
	held, _ := KeyStore_roomChain(
		&alice.e2ee[0].store,
		ROOM_CHAIN_TEST_ROOM,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
	)
	forged := roomChainTestForge(
		trio.serverKey,
		alice,
		ROOM_CHAIN_TEST_ALICE,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
		held.startIndex,
		held.chainKey,
		carol,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestDeliverEnvelope(carol, forged, 40)
	assert(
		roomChainTestLastNote(carol, .Key).outcome == .NotAllowed,
		"expected a forward in a From join room refused",
	)
	assert(
		KeyStore_roomChainCount(carol.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 0,
		"expected carol to hold no older chain",
	)
}

// ── Sealed edits (#76 M2) ────────────────────────────────────────

// The server's ServerRoomMessageEdited of sent (a SealedEdit request) to state, as edit editID
// of messageID (by default the one the edit names).
roomChainTestDeliverEdit :: proc(
	state: ^State,
	sent: RoomChainTestSent,
	editID: int,
	messageID := 0,
	senderID := 0,
) {
	sealed := make([]u8, len(sent.request.bytes))
	copy(sealed, sent.request.bytes)
	event := ClientTransportRuntimeEvent {
		kind = .MessageEdited,
		serverID = ROOM_CHAIN_TEST_SERVER,
		editKind = .Room,
		roomID = sent.request.roomID,
		messageID = messageID > 0 ? messageID : sent.request.messageID,
		senderID = senderID > 0 ? senderID : sent.userID,
		editCount = editID,
		messageEdit = common.MessageEdit {
			id = editID,
			clientMessageId = sent.request.clientMessageID,
			timestamp = strings.clone("2024-11-14 16:01:00+00"),
			content = strings.clone(""),
			sealed = sealed,
		},
	}
	roomChainTestApply(state, &event)
}

// alice's room with one opened message (100, "hello room") on both sides; returns alice's
// distribution.
@(private = "file")
roomChainTestEditPair :: proc(pair: ^RoomChainTestPair) -> RoomChainTestSent {
	roomChainTestSend(&pair.alice, "hello room")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(&pair.alice, distribution, 1)
	roomChainTestDeliverEnvelope(&pair.bob, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	roomChainTestDeliverMessage(&pair.alice, message, 100)
	roomChainTestDeliverMessage(&pair.bob, message, 100)
	return distribution
}

// An encrypted room's edit is the next index of the sender's chain, opens for every member,
// and fails when it is moved to another message, signed by someone else, replayed or shown as
// a new message; the last good version stays.
@(test)
testRoomChainsSealedEditsOpenOnTheSendersChain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	distribution := roomChainTestEditPair(&pair)
	testing.expect(
		t,
		roomChainTestEntry(alice, 100).isOwn && !roomChainTestEntry(bob, 100).isOwn,
		"expected the message to be alice's own and not bob's",
	)
	original := roomChainTestEntry(alice, 100).clientMessageId

	failure := State_editRoomMessage(
		alice,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		100,
		"hello, edited",
	)
	assert(failure == "", fmt.tprintf("expected the edit sent, got %q", failure))
	edit := roomChainTestLast(.SealedEdit)
	header, headerErr := common.decodeSealedRoomMessage(edit.request.bytes)
	assert(
		headerErr == .None &&
		edit.request.messageID == 100 &&
		edit.request.originalID == original &&
		edit.request.clientMessageID != original &&
		header.header.chainID == distribution.request.chainID &&
		header.header.index == 1 &&
		header.header.epoch == 2,
		fmt.tprintf("expected index 1 of alice's chain naming message 100, got %v", header.header),
	)
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(len(room.inFlight) == 1, "expected the edit in flight")
	for state in ([]^State{alice, bob}) {
		roomChainTestDeliverEdit(state, edit, 1)
		entry := roomChainTestEntry(state, 100)
		assert(
			entry.edit.status == .Verified &&
			entry.edit.shownContent == "hello, edited" &&
			entry.content == "hello room",
			fmt.tprintf(
				"expected the edit opened, got %v %v",
				entry.edit.status,
				entry.edit.failure,
			),
		)
	}
	room = State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(len(room.inFlight) == 0, "expected the edit's echo to settle it")

	// The same edit again under another edit ID is a replay; the shown version stays.
	roomChainTestDeliverEdit(bob, edit, 2)
	entry := roomChainTestEntry(bob, 100)
	assert(
		entry.edit.status == .Failed &&
		entry.edit.failure == .Replayed &&
		entry.edit.shownContent == "hello, edited",
		fmt.tprintf("expected a replayed edit to fail, got %v", entry.edit.failure),
	)

	// alice's edit of her second message, moved by the server onto the first: refused.
	roomChainTestSend(alice, "second")
	second := roomChainTestLast(.SealedMessage)
	roomChainTestDeliverMessage(alice, second, 101)
	roomChainTestDeliverMessage(bob, second, 101)
	assert(
		State_editRoomMessage(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM, 101, "moved") ==
		"",
		"expected the second edit sent",
	)
	moved := roomChainTestLast(.SealedEdit)
	roomChainTestDeliverEdit(bob, moved, 3, messageID = 100)
	entry = roomChainTestEntry(bob, 100)
	assert(
		entry.edit.status == .Failed &&
		entry.edit.failure == .Moved &&
		entry.edit.shownContent == "hello, edited",
		fmt.tprintf("expected a moved edit to fail, got %v", entry.edit.failure),
	)
	// A failure is final: the same edit is not checked again when keys change.
	State_roomChainsReopenPending(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(roomChainTestEntry(bob, 100).edit.failure == .Moved, "expected the failure kept")

	// An edit's seal shown as a new message is not a message.
	asMessage := moved
	asMessage.request.kind = .SealedMessage
	roomChainTestDeliverMessage(bob, asMessage, 102)
	shown := roomChainTestEntry(bob, 102)
	assert(
		shown.security.protection == .Failed &&
		shown.security.sealedError == .BadPlaintext &&
		shown.content == "",
		fmt.tprintf("expected an edit shown as a message to fail, got %v", shown.security),
	)

	// bob seals an "edit" of alice's message (the harness's unchecked edit) and the server
	// presents it as alice's: the signature is bob's, so it fails.
	failure = State_editRoomMessage(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		100,
		"not alice",
		checkRights = false,
	)
	assert(failure == "", fmt.tprintf("expected bob's edit queued, got %q", failure))
	bobChain := roomChainTestLast(.KeyEnvelope)
	assert(bobChain.userID == ROOM_CHAIN_TEST_BOB, "expected bob's chain distributed first")
	roomChainTestDeliverEnvelope(bob, bobChain, 2)
	roomChainTestDeliverEnvelope(alice, bobChain, 2)
	forged := roomChainTestLast(.SealedEdit)
	assert(forged.userID == ROOM_CHAIN_TEST_BOB, "expected bob's edit sent after his chain")
	roomChainTestDeliverEdit(alice, forged, 4, senderID = ROOM_CHAIN_TEST_ALICE)
	entry = roomChainTestEntry(alice, 100)
	assert(
		entry.edit.status == .Failed &&
		entry.edit.failure == .Device &&
		entry.edit.shownContent == "hello, edited",
		fmt.tprintf("expected another signer's edit to fail, got %v", entry.edit.failure),
	)

	// The fetched list opens each sealed edit and marks the copy a replay.
	listEvent := ClientTransportRuntimeEvent {
		kind      = .MessageEditsReceived,
		serverID  = ROOM_CHAIN_TEST_SERVER,
		editKind  = .Room,
		roomID    = ROOM_CHAIN_TEST_ROOM,
		messageID = 100,
	}
	for id in 1 ..= 2 {
		sealed := make([]u8, len(edit.request.bytes))
		copy(sealed, edit.request.bytes)
		append(
			&listEvent.messageEdits,
			common.MessageEdit {
				id = id,
				clientMessageId = edit.request.clientMessageID,
				timestamp = strings.clone("t"),
				content = strings.clone(""),
				sealed = sealed,
			},
		)
	}
	roomChainTestApply(bob, &listEvent)
	edits, statuses, _, loaded := State_messageEdits(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
		100,
	)
	assert(
		loaded &&
		len(edits) == 2 &&
		statuses[0] == .Verified &&
		edits[0].content == "hello, edited" &&
		statuses[1] == .Failed &&
		edits[1].content == "",
		fmt.tprintf("expected the list opened with its copy failed, got %v", statuses),
	)
}

// A sealed edit on a chain the reader does not hold waits, asks for the chain, and opens once
// the key arrives.
@(test)
testRoomChainsSealedEditWaitsForItsChain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestEditPair(&pair)

	// alice's next run (a new chain): its distribution reaches alice only for now.
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	RoomChainRoom_dropSending(room)
	failure := State_editRoomMessage(
		alice,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		100,
		"edited on a new chain",
	)
	assert(failure == "", fmt.tprintf("expected the edit queued, got %q", failure))
	assert(len(roomChainTestOfKind(.SealedEdit)) == 0, "expected the edit to wait for its chain")
	fresh := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, fresh, 2)
	edit := roomChainTestLast(.SealedEdit)
	decoded, _ := common.decodeSealedRoomMessage(edit.request.bytes)
	assert(
		decoded.header.chainID == fresh.request.chainID && decoded.header.index == 0,
		"expected the edit at index 0 of the new chain",
	)

	before := len(roomChainTestOfKind(.FetchKeys))
	roomChainTestDeliverEdit(bob, edit, 1)
	entry := roomChainTestEntry(bob, 100)
	assert(
		entry.edit.status == .Pending && entry.edit.shownEditID == 0,
		fmt.tprintf("expected the edit pending, got %v", entry.edit.status),
	)
	assert(
		len(roomChainTestOfKind(.FetchKeys)) > before ||
		len(roomChainTestOfKind(.RequestKey)) > 0,
		"expected bob to fetch or ask for the chain",
	)
	assert(len(bob.messageEditNotes) == 0, "expected no note while the edit waits")
	roomChainTestDeliverEnvelope(bob, fresh, 2)
	entry = roomChainTestEntry(bob, 100)
	assert(
		entry.edit.status == .Verified && entry.edit.shownContent == "edited on a new chain",
		fmt.tprintf("expected the edit opened once the key arrived, got %v", entry.edit.status),
	)
	roomChainTestExpectEditNotes(bob, 100)
}

// The edits noted as settled (#156): exactly one for each of messageIDs, in the room. Clears
// them.
@(private = "file")
roomChainTestExpectEditNotes :: proc(state: ^State, messageIDs: ..int) {
	assert(
		len(state.messageEditNotes) == len(messageIDs),
		fmt.tprintf("expected notes for %v, got %v", messageIDs, state.messageEditNotes),
	)
	for messageID in messageIDs {
		expected := MessageEditNote {
			.Room,
			ROOM_CHAIN_TEST_SERVER,
			ROOM_CHAIN_TEST_ROOM,
			messageID,
		}
		assert(
			slice.contains(state.messageEditNotes[:], expected),
			fmt.tprintf("expected a note for %d, got %v", messageID, state.messageEditNotes),
		)
	}
	clear(&state.messageEditNotes)
}

// #156: one key settles several waiting edits at once, verified and failed: one note each, and
// none again when the room is opened again.
@(test)
testRoomChainsEditsSettledTogetherAreNotedOnceEach :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestEditPair(&pair)
	for text, index in ([]string{"second", "third"}) {
		roomChainTestSend(alice, text)
		sent := roomChainTestLast(.SealedMessage)
		roomChainTestDeliverMessage(alice, sent, 101 + index)
		roomChainTestDeliverMessage(bob, sent, 101 + index)
	}

	// Edits of the first two on a chain bob does not hold yet, and the second one's again as if
	// it were the third message's.
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	RoomChainRoom_dropSending(room)
	for messageID in 100 ..= 101 {
		failure := State_editRoomMessage(
			alice,
			ROOM_CHAIN_TEST_SERVER,
			ROOM_CHAIN_TEST_ROOM,
			messageID,
			fmt.tprintf("%d, edited", messageID),
		)
		assert(failure == "", fmt.tprintf("expected the edit queued, got %q", failure))
	}
	fresh := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, fresh, 2)
	edits := roomChainTestOfKind(.SealedEdit)
	assert(len(edits) == 2, fmt.tprintf("expected two edits sent, got %d", len(edits)))
	roomChainTestDeliverEdit(bob, edits[0], 1)
	roomChainTestDeliverEdit(bob, edits[1], 2)
	roomChainTestDeliverEdit(bob, edits[1], 3, messageID = 102)
	for messageID in 100 ..= 102 {
		assert(
			roomChainTestEntry(bob, messageID).edit.status == .Pending,
			fmt.tprintf("expected the edit of %d waiting", messageID),
		)
	}
	assert(len(bob.messageEditNotes) == 0, "expected no note while the edits wait")

	roomChainTestDeliverEnvelope(bob, fresh, 2)
	assert(
		roomChainTestEntry(bob, 100).edit.shownContent == "100, edited" &&
		roomChainTestEntry(bob, 101).edit.shownContent == "101, edited" &&
		roomChainTestEntry(bob, 102).edit.failure == .Moved,
		"expected two edits opened and the moved one failed",
	)
	roomChainTestExpectEditNotes(bob, 100, 101, 102)
	State_roomChainsReopenPending(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	State_messageEditsKeysChanged(bob, ROOM_CHAIN_TEST_SERVER)
	roomChainTestExpectEditNotes(bob)
}

// A member added to a Full history room reads the latest version of a message from before: the
// message's chain and the edit's, both bob's, reach carol as alice's forwards, in either order.
@(test)
testRoomChainsFullHistoryNewcomerOpensAnEditThroughAForward :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice, bob, carol := &trio.alice, &trio.bob, &trio.carol
	roomChainTestDeliverMessage(alice, trio.fromBob, 700)
	roomChainTestDeliverMessage(bob, trio.fromBob, 700)

	// bob edits it in his next run, on a chain of its own.
	room := State_roomChainRoom(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	RoomChainRoom_dropSending(room)
	failure := State_editRoomMessage(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		700,
		"bob before carol, edited",
	)
	assert(failure == "", fmt.tprintf("expected the edit queued, got %q", failure))
	gamma := roomChainTestLast(.KeyEnvelope)
	assert(
		gamma.userID == ROOM_CHAIN_TEST_BOB &&
		gamma.request.chainID != trio.beta.request.chainID,
		"expected bob's new chain distributed",
	)
	roomChainTestDeliverEnvelope(bob, gamma, 3)
	roomChainTestDeliverEnvelope(alice, gamma, 3)
	edit := roomChainTestLast(.SealedEdit)
	roomChainTestDeliverEdit(bob, edit, 1)
	roomChainTestDeliverEdit(alice, edit, 1)

	// alice adds carol and forwards every chain she holds, bob's two as RoomKeyForwards.
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	forwards: [2]RoomChainTestSent
	for sent in roomChainTestOfKind(.KeyEnvelope)[before:] {
		if sent.request.senderUserID != ROOM_CHAIN_TEST_BOB {
			continue
		}
		assert(sent.userID == ROOM_CHAIN_TEST_ALICE, "expected alice to forward bob's chains")
		forwards[sent.request.chainID == gamma.request.chainID ? 1 : 0] = sent
	}
	assert(
		forwards[0].request.chainID == trio.beta.request.chainID &&
		forwards[1].request.chainID == gamma.request.chainID,
		"expected bob's message chain and edit chain forwarded",
	)

	// carol's history page carries the message with its latest edit.
	roomChainTestCarolJoins(&trio)
	page := ClientTransportRuntimeEvent {
		kind     = .RoomHistoryReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	append(
		&page.messages,
		common.StoredChatMessage {
			id = 700,
			senderId = ROOM_CHAIN_TEST_BOB,
			senderNickname = strings.clone("bob"),
			roomId = ROOM_CHAIN_TEST_ROOM,
			timestamp = strings.clone("2024-11-14 16:00:05+00"),
			content = strings.clone(""),
			clientMessageId = trio.fromBob.request.clientMessageID,
			sealed = slice.clone(trio.fromBob.request.bytes),
			editCount = 1,
			lastEdit = {
				id = 1,
				clientMessageId = edit.request.clientMessageID,
				timestamp = strings.clone("2024-11-14 16:01:00+00"),
				content = strings.clone(""),
				sealed = slice.clone(edit.request.bytes),
			},
		},
	)
	roomChainTestApply(carol, &page)
	assert(
		roomChainTestEntry(carol, 700).security.protection == .Pending,
		"expected the message waiting for its chain",
	)
	// The message's chain first: the message opens and its edit waits for the other one.
	roomChainTestDeliverEnvelope(carol, forwards[0], 50)
	entry := roomChainTestEntry(carol, 700)
	assert(
		entry.content == "bob before carol" &&
		entry.edit.status == .Pending &&
		entry.edit.shownEditID == 0,
		fmt.tprintf("expected the original with its edit waiting, got %v", entry.edit.status),
	)
	roomChainTestExpectEditNotes(carol)
	roomChainTestDeliverEnvelope(carol, forwards[1], 51)
	entry = roomChainTestEntry(carol, 700)
	assert(
		entry.edit.status == .Verified && entry.edit.shownContent == "bob before carol, edited",
		fmt.tprintf(
			"expected the edit opened with the forward, got %v %v",
			entry.edit.status,
			entry.edit.failure,
		),
	)
	roomChainTestExpectEditNotes(carol, 700)
	// The forward is a checked chain now, as after a message (#78).
	held, found := KeyStore_roomChain(
		&carol.e2ee[0].store,
		ROOM_CHAIN_TEST_ROOM,
		2,
		ROOM_CHAIN_TEST_BOB,
		gamma.request.chainID,
	)
	assert(found && !held.unchecked, "expected the edit to check the forwarded chain")
}

// ── Checking keys (protocol 34, #78) ─────────────────────────────

// The reject requests sent so far for envelope (0: any).
@(private = "file")
roomChainTestRejects :: proc(envelopeID := 0) -> int {
	count := 0
	for sent in roomChainTestOfKind(.RejectEnvelope) {
		if envelopeID == 0 || sent.request.envelopeID == envelopeID {
			count += 1
		}
	}
	return count
}

// A forward of bob's chain beta to carol, signed by alice, with a wrong chain key.
roomChainTestForgedBeta :: proc(trio: ^RoomChainTestTrio, fill: u8) -> RoomChainTestSent {
	wrong: common.ChainKey
	for index in 0 ..< len(wrong) {
		wrong[index] = fill
	}
	return roomChainTestForge(
		trio.serverKey,
		&trio.alice,
		ROOM_CHAIN_TEST_ALICE,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
		0,
		wrong,
		&trio.carol,
		ROOM_CHAIN_TEST_CAROL,
	)
}

@(test)
testRoomChainsForgedForwardIsRejectedAndAGoodCopyOpens :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice, carol := &trio.alice, &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	good := roomChainTestOfKind(.KeyEnvelope)[before]
	assert(good.request.senderUserID == ROOM_CHAIN_TEST_BOB, "expected alice's forward of beta")
	roomChainTestCarolJoins(&trio)

	// The forged copy arrives first: carol keeps it unchecked, never on disk.
	forged := roomChainTestForgedBeta(&trio, 0x33)
	roomChainTestDeliverEnvelope(carol, forged, 40)
	assert(roomChainTestLastNote(carol, .Key).outcome == .Unchecked, "expected it unchecked")
	held, found := KeyStore_roomChain(
		&carol.e2ee[0].store,
		ROOM_CHAIN_TEST_ROOM,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
	)
	assert(found && held.unchecked && held.envelopeID == 40, "expected beta held unchecked")
	data, encoded := keyStoreEncode(carol.e2ee[0].store)
	assert(encoded, "expected carol's store to encode")
	defer delete(data)
	assert(!strings.contains(string(data), `"room_chains": [{`) &&
		!strings.contains(string(data), `"sender_user_id": 52`),
		"expected an unchecked chain never written to the file")

	// bob's message does not open with it: the copy is dropped and rejected, the message waits.
	roomChainTestDeliverMessage(carol, trio.fromBob, 800)
	entry := roomChainTestEntry(carol, 800)
	assert(
		entry.security.protection == .Pending && entry.security.wait == .Key,
		fmt.tprintf("expected bob's message to wait for a key, got %v", entry.security),
	)
	assert(roomChainTestLastNote(carol, .Key).outcome == .Rejected, "expected it rejected")
	assert(roomChainTestRejects(40) == 1, "expected one reject of envelope 40")
	assert(
		KeyStore_roomChainCount(carol.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 0,
		"expected the forged chain dropped",
	)
	// The same envelope again (a fetch) is never opened again.
	roomChainTestDeliverEnvelope(carol, forged, 40)
	assert(
		roomChainTestLastNote(carol, .Key).outcome == .Duplicate &&
		KeyStore_roomChainCount(carol.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 0 &&
		roomChainTestRejects(40) == 1,
		"expected a rejected envelope ignored",
	)

	// The fetch bob's message started finds nothing; after the first back-off the room's
	// envelopes are fetched again.
	page := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(carol, &page)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	State_roomChainsTick(carol)
	assert(len(roomChainTestOfKind(.FetchKeys)) == fetches, "expected no fetch before the delay")
	carol.roomChainNowOverrideMS += ROOM_CHAIN_RETRY_DELAYS_MS[0]
	State_roomChainsTick(carol)
	assert(len(roomChainTestOfKind(.FetchKeys)) == fetches + 1, "expected a fetch after it")

	// alice's good copy opens the message and is kept, checked.
	roomChainTestDeliverEnvelope(carol, good, 41)
	entry = roomChainTestEntry(carol, 800)
	assert(
		entry.security.protection == .Encrypted && entry.content == "bob before carol",
		fmt.tprintf("expected bob's message opened with the good copy, got %v", entry.security),
	)
	held, found = KeyStore_roomChain(
		&carol.e2ee[0].store,
		ROOM_CHAIN_TEST_ROOM,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
	)
	assert(found && !held.unchecked, "expected the good chain kept checked")
	note := roomChainTestLastNote(carol, .Key)
	assert(
		note.outcome == .Stored && note.forwarderID == ROOM_CHAIN_TEST_ALICE,
		"expected the good copy noted as stored",
	)
	assert(roomChainTestRejects() == 1, "expected no reject of the good copy")
}

// One chain's bad copies make the client reject at most ROOM_CHAIN_REJECTS_MAX of them and
// retry at most ROOM_CHAIN_RETRIES_MAX times, however many arrive.
@(test)
testRoomChainsRejectsAndRetriesAreBounded :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	carol := &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverMessage(carol, trio.fromBob, 900)
	// Its first fetch of the room's envelopes finds nothing.
	first := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(carol, &first)
	fetches := len(roomChainTestOfKind(.FetchKeys))
	for round in 0 ..< ROOM_CHAIN_REJECTS_MAX + 3 {
		forged := roomChainTestForgedBeta(&trio, u8(0x40 + round))
		roomChainTestDeliverEnvelope(carol, forged, 100 + round)
		assert(
			roomChainTestLastNote(carol, .Key).outcome == .Rejected,
			fmt.tprintf("expected round %d's copy rejected", round),
		)
		carol.roomChainNowOverrideMS += ROOM_CHAIN_RETRY_DELAYS_MS[ROOM_CHAIN_RETRIES_MAX - 1]
		State_roomChainsTick(carol)
		// The fetch the tick asked for completes with nothing new.
		page := ClientTransportRuntimeEvent {
			kind     = .RoomKeysReceived,
			serverID = ROOM_CHAIN_TEST_SERVER,
			roomID   = ROOM_CHAIN_TEST_ROOM,
		}
		roomChainTestApply(carol, &page)
	}
	assert(
		roomChainTestRejects() == ROOM_CHAIN_REJECTS_MAX,
		fmt.tprintf("expected %d rejects, got %d", ROOM_CHAIN_REJECTS_MAX, roomChainTestRejects()),
	)
	retried := len(roomChainTestOfKind(.FetchKeys)) - fetches
	assert(
		retried == ROOM_CHAIN_RETRIES_MAX,
		fmt.tprintf("expected %d fetches again, got %d", ROOM_CHAIN_RETRIES_MAX, retried),
	)
	assert(
		roomChainTestEntry(carol, 900).security.protection == .Pending,
		"expected bob's message still waiting, never failed",
	)
}

// A wrap that does not open is rejected, so it does not block the next copy. One that names
// another key of this account (protocol 49) is not: it is good, for a key this profile does not
// have, and the server hands it to whoever has it. A wrap from before that names no key. And a
// member answers the same request again only after a while.
@(test)
testRoomChainsUnopenableWrapIsRejectedAndAnswersRepeatLater :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice, carol := &trio.alice, &trio.carol
	alice.roomChainNowOverrideMS = 5_000_000
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	// A forward to carol sealed to another key of hers: it does not open.
	other := roomChainTestState(trio.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&other)
	stale := roomChainTestForge(
		trio.serverKey,
		alice,
		ROOM_CHAIN_TEST_ALICE,
		2,
		ROOM_CHAIN_TEST_BOB,
		trio.beta.request.chainID,
		0,
		{},
		&other,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestDeliverEnvelope(carol, stale, 50)
	assert(
		roomChainTestLastNote(carol, .Key).outcome == .UnknownKey,
		"expected the wrap named as for another key",
	)
	assert(roomChainTestRejects() == 0, "expected an unknown key's wrap not rejected")

	// The same forward stored before protocol 49 only fails to open.
	stored := roomChainTestStoredForward(
		&trio,
		common.SEALED_ENVELOPE_V2_VERSION,
		testEnvelopeRecipient(&other, ROOM_CHAIN_TEST_CAROL),
		{},
	)
	roomChainTestDeliverEnvelope(carol, stored, 51)
	note := roomChainTestLastNote(carol, .Key)
	assert(
		note.outcome == .Failed && note.error == .BadWrap,
		fmt.tprintf("expected it not to open, got %v %v", note.outcome, note.error),
	)
	assert(roomChainTestRejects(51) == 1, "expected the unopenable copy rejected")

	// alice answered carol's beta when she forwarded it; the same request now waits.
	answers := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, trio.beta.request.chainID)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == answers, "expected no answer at once")
	alice.roomChainNowOverrideMS += ROOM_CHAIN_REANSWER_MS
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, trio.beta.request.chainID)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == answers + 1,
		"expected the answer again after ROOM_CHAIN_REANSWER_MS",
	)
}

// #267: bob reports alice's message and her edit of it. An admin who is not in the room, holds
// no chain and has never met alice opens exactly those two with the keys bob disclosed, once
// alice's key arrived; with any other key, or under any other claim, nothing is shown.
@(test)
testRoomChainsReportsOpenOneVersionForAnAdmin :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	messageReportTestBegin(t, ROOM_CHAIN_TEST_SERVER)
	defer free_all(context.temp_allocator)
	server, room := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestEditPair(&pair)
	assert(State_editRoomMessage(alice, server, room, 100, "hello, edited") == "", "expected an edit")
	edit := roomChainTestLast(.SealedEdit)
	roomChainTestSend(alice, "second")
	secondSent := roomChainTestLast(.SealedMessage)
	for state in ([]^State{alice, bob}) {
		roomChainTestDeliverEdit(state, edit, 1)
		roomChainTestDeliverMessage(state, secondSent, 101)
	}

	report :: proc(
		state: ^State,
		messageID, version: int,
		forgeKey := false,
	) -> common.ClientReportMessagePayload {
		source, errorMessage := State_messageReportSource(
			state,
			ROOM_CHAIN_TEST_SERVER,
			.Room,
			ROOM_CHAIN_TEST_ROOM,
			messageID,
		)
		defer MessageReportSource_deinit(&source)
		assert(
			errorMessage == "" && len(source.versions) > version,
			fmt.tprintf("expected version %d of %d, got %q", version, messageID, errorMessage),
		)
		errorMessage = State_reportMessage(
			state,
			&source,
			source.versions[version].clientMessageID,
			"rude",
			forgeKey,
		)
		assert(errorMessage == "", errorMessage)
		return messageReportTestLast(.ClientReportMessage).report
	}
	original := report(bob, 100, 0)
	edited := report(bob, 100, 1)
	second := report(bob, 101, 0)
	forged := report(bob, 101, 0, forgeKey = true)
	entry := roomChainTestEntry(bob, 100)
	assert(
		string(original.sealed) == string(entry.sealed) &&
		string(edited.sealed) == string(edit.request.bytes) &&
		original.content == "" &&
		original.signature == {} &&
		original.messageKey != {} &&
		original.messageKey != edited.messageKey &&
		original.messageKey != second.messageKey &&
		forged.messageKey != second.messageKey,
		"expected the sealed bytes with a key of their own for each version",
	)

	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	account := ClientTransportRuntimeEvent {
		kind     = .AccountUpdated,
		serverID = server,
		isAdmin  = true,
		nickname = strings.clone("carol"),
	}
	roomChainTestApply(&carol, &account)
	entryOf :: proc(
		report: common.ClientReportMessagePayload,
		id: int,
	) -> common.MessageReportEntry {
		return messageReportTestEntry(report, id, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB)
	}
	clear(&roomChainTestFetched)
	messageReportTestPage(&carol, server, entryOf(edited, 2), entryOf(original, 1), openCount = 2)
	for id in 1 ..= 2 {
		row, _ := State_messageReportRow(&carol, server, id)
		assert(
			row.check == .Pending && row.text == "",
			fmt.tprintf("expected report %d to wait for alice's key, got %v", id, row.check),
		)
	}
	assert(
		len(roomChainTestFetched) == 1 && roomChainTestFetched[0] == ROOM_CHAIN_TEST_ALICE,
		fmt.tprintf("expected alice's key fetched once, got %v", roomChainTestFetched),
	)
	roomChainTestPin(&carol, roomChainTestBundle(alice, ROOM_CHAIN_TEST_ALICE))
	for text, index in ([]string{"hello room", "hello, edited"}) {
		row, _ := State_messageReportRow(&carol, server, index + 1)
		assert(
			row.check == .Verified && row.settledLate && row.text == text,
			fmt.tprintf("expected %q verified, got %v %v", text, row.check, row.verdict),
		)
	}
	assert(
		roomChainTestEntry(&carol, 100) == nil,
		"expected a report to put nothing in carol's transcript",
	)

	roomChainTestPin(&carol, roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB))
	Case :: struct {
		entry:   common.MessageReportEntry,
		verdict: common.MessageReportVerdict,
		what:    string,
	}
	cases := make([dynamic]Case, 0, 10, context.temp_allocator)
	append(&cases, Case{entryOf(second, 9), .Verified, "the second message"})
	append(&cases, Case{entryOf(forged, 9), .WrongKey, "a forged key"})
	otherKey := entryOf(second, 9)
	otherKey.messageKey = original.messageKey
	append(&cases, Case{otherKey, .WrongKey, "the key of another message of the chain"})
	noKey := entryOf(second, 9)
	noKey.messageKey = {}
	append(&cases, Case{noKey, .WrongKey, "no key"})
	changed := entryOf(second, 9)
	changed.sealed[len(changed.sealed) - size_of(common.SignatureBytes) - 1] ~= 1
	append(&cases, Case{changed, .NotSigned, "changed ciphertext"})
	bobsName := entryOf(second, 9)
	bobsName.senderId = ROOM_CHAIN_TEST_BOB
	append(&cases, Case{bobsName, .NotSigned, "bob's name"})
	otherRoom := entryOf(second, 9)
	otherRoom.roomId = ROOM_CHAIN_TEST_OTHER_ROOM
	append(&cases, Case{otherRoom, .NotSigned, "another room"})
	editAsMessage := entryOf(edited, 9)
	editAsMessage.originalClientMessageId = editAsMessage.clientMessageId
	append(&cases, Case{editAsMessage, .WrongVersion, "an edit as a message"})
	movedEdit := entryOf(edited, 9)
	movedEdit.originalClientMessageId = second.clientMessageId
	append(&cases, Case{movedEdit, .WrongVersion, "an edit of another message"})
	messageAsEdit := entryOf(second, 9)
	messageAsEdit.originalClientMessageId = original.clientMessageId
	append(&cases, Case{messageAsEdit, .WrongVersion, "a message as an edit"})
	for &c in cases {
		messageReportTestPage(&carol, server, c.entry, openCount = 1)
		row, _ := State_messageReportRow(&carol, server, 9)
		view := buildMessageReportsView(&carol, server)
		verified := c.verdict == .Verified
		assert(
			row.verdict == c.verdict &&
			(row.check == .Verified) == verified &&
			(row.text == "second") == verified &&
			(len(row.text) == 0) != verified &&
			view.rows[0].showText == verified,
			fmt.tprintf("%s: expected %v, got %v %q", c.what, c.verdict, row.verdict, row.text),
		)
	}

	// The server lists a file the sealed message does not name: the text stands, the files are
	// not offered.
	extra := entryOf(second, 9)
	file := common.AttachmentRef{size = 100}
	file.blobId[0] = 1
	append(&extra.attachments, file)
	messageReportTestPage(&carol, server, extra, openCount = 1)
	view := buildMessageReportsView(&carol, server)
	assert(
		view.rows[0].showText &&
		view.rows[0].filesNote == common.ATTACHMENT_LIST_CHANGED_MESSAGE &&
		len(view.rows[0].files) == 0 &&
		State_messageReportFile(&carol, server, 9, 0) == nil,
		fmt.tprintf("expected the changed file list said, got %v", view.rows[0]),
	)
}

// #267: bob offers only a version that a handler can open with what he hands over. With a chain
// key that no longer opens the message, a text the message does not have, or a chain no message
// has proven (#78), there is nothing to report, instead of a report that reads "not verified".
@(test)
testRoomChainsReportsOfferOnlyWhatAHandlerCanOpen :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	server, room := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	bob := &pair.bob
	roomChainTestEditPair(&pair)
	entry := roomChainTestEntry(bob, 100)
	offered :: proc(bob: ^State) -> (versions: int, errorMessage: string) {
		source: MessageReportSource
		source, errorMessage = State_messageReportSource(
			bob,
			ROOM_CHAIN_TEST_SERVER,
			.Room,
			ROOM_CHAIN_TEST_ROOM,
			100,
		)
		defer MessageReportSource_deinit(&source)
		return len(source.versions), errorMessage
	}
	expect :: proc(bob: ^State, versions: int, what: string) {
		got, errorMessage := offered(bob)
		wanted := versions > 0 ? "" : MESSAGE_REPORT_NO_VERSION_TEXT
		assert(
			got == versions && errorMessage == wanted,
			fmt.tprintf("%s: expected %d versions, got %d %q", what, versions, got, errorMessage),
		)
	}
	expect(bob, 1, "an opened message")

	header := entry.security.header
	e2ee, _ := State_e2eeEnsureStore(bob, server)
	chain, held := KeyStore_roomChain(
		&e2ee.store,
		room,
		header.epoch,
		ROOM_CHAIN_TEST_ALICE,
		header.chainID,
	)
	assert(held && !chain.unchecked, "expected bob to hold alice's proven chain")
	chain.chainKey[0] ~= 1
	expect(bob, 0, "a chain key that opens nothing")
	chain.chainKey[0] ~= 1

	chain.unchecked = true
	_, keyOK := State_roomMessageKey(bob, server, room, ROOM_CHAIN_TEST_ALICE, entry.sealed)
	assert(!keyOK, "expected no key from a chain nothing has proven")
	expect(bob, 0, "an unchecked chain")
	chain.unchecked = false
	_, keyOK = State_roomMessageKey(bob, server, room, ROOM_CHAIN_TEST_ALICE, entry.sealed)
	assert(keyOK, "expected the key from the proven chain")

	shown := entry.content
	entry.content = "words alice never sent"
	expect(bob, 0, "another text than the message has")
	entry.content = shown
	expect(bob, 1, "the message again")
}

// #267: the keys a report discloses and the texts they open leave no copy behind: in bob's
// dialog with every version of an edited message, and in carol's lists as pages arrive, reports
// are closed and she looks away.
@(test)
testRoomChainsReportsLeaveNoKeyBehind :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	messageReportTestBegin(t, ROOM_CHAIN_TEST_SERVER)
	defer free_all(context.temp_allocator)
	server, room := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestEditPair(&pair)
	// More versions than an array of them has room for at first.
	edits := make([dynamic]RoomChainTestSent, 0, 10, context.temp_allocator)
	for id in 1 ..= 10 {
		text := fmt.tprintf("hello, edited %d", id)
		assert(State_editRoomMessage(alice, server, room, 100, text) == "", "expected an edit")
		append(&edits, roomChainTestLast(.SealedEdit))
		roomChainTestDeliverEdit(alice, edits[id - 1], id)
		roomChainTestDeliverEdit(bob, edits[id - 1], id)
	}
	list := ClientTransportRuntimeEvent {
		kind      = .MessageEditsReceived,
		serverID  = server,
		editKind  = .Room,
		roomID    = room,
		messageID = 100,
	}
	secrets := make([dynamic]string, 0, 16, context.temp_allocator)
	append(&secrets, "hello room", "hello, edited")
	addKey :: proc(secrets: ^[dynamic]string, bob: ^State, sealed: []u8) {
		key, ok := State_roomMessageKey(
			bob,
			ROOM_CHAIN_TEST_SERVER,
			ROOM_CHAIN_TEST_ROOM,
			ROOM_CHAIN_TEST_ALICE,
			sealed,
		)
		assert(ok, "expected bob to hold the key")
		append(secrets, strings.clone(string(key[:]), context.temp_allocator))
	}
	addKey(&secrets, bob, roomChainTestEntry(bob, 100).sealed)
	for edit, index in edits {
		addKey(&secrets, bob, edit.request.bytes)
		sealed := make([]u8, len(edit.request.bytes))
		copy(sealed, edit.request.bytes)
		append(
			&list.messageEdits,
			common.MessageEdit {
				id = index + 1,
				clientMessageId = edit.request.clientMessageID,
				timestamp = strings.clone("t"),
				content = strings.clone(""),
				sealed = sealed,
			},
		)
	}
	roomChainTestApply(bob, &list)

	recorder := SecretFreeRecorder {
		backing = context.allocator,
		secrets = secrets[:],
	}
	reports: [3]common.ClientReportMessagePayload
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		errorMessage := State_openMessageReportDialog(bob, server, .Room, room, 100)
		assert(errorMessage == "", errorMessage)
		dialog := &bob.messageReportDialog
		assert(
			len(dialog.source.versions) == 11,
			fmt.tprintf("expected 11 versions, got %d", len(dialog.source.versions)),
		)
		for &report, index in reports {
			dialog.selected = dialog.source.versions[index].clientMessageID
			dialog.sent = false
			State_submitMessageReportDialog(bob)
			report = messageReportTestLast(.ClientReportMessage).report
			assert(
				string(report.messageKey[:]) == secrets[2 + index],
				fmt.tprintf("expected version %d's key sent", index),
			)
		}
		State_closeMessageReportDialog(bob)
	}
	secretFreeRecorderExpectWiped(recorder, "the report dialog")

	carol := roomChainTestState(pair.serverKey, ROOM_CHAIN_TEST_CAROL)
	defer State_deinit(&carol)
	account := ClientTransportRuntimeEvent {
		kind     = .AccountUpdated,
		serverID = server,
		isAdmin  = true,
		nickname = strings.clone("carol"),
	}
	roomChainTestApply(&carol, &account)
	roomChainTestPin(&carol, roomChainTestBundle(alice, ROOM_CHAIN_TEST_ALICE))
	// A page as it comes from the server: IDs reportIDs, each a version of the same message.
	page :: proc(
		carol: ^State,
		recorder: ^SecretFreeRecorder,
		reports: []common.ClientReportMessagePayload,
		reportIDs: []int,
		beforeID := 0,
		hasMore := false,
		closed := false,
	) {
		payload := common.ServerMessageReportsPayload {
			beforeId = beforeID,
			hasMore  = hasMore,
			closed   = closed,
		}
		for id in reportIDs {
			entry := messageReportTestEntry(
				reports[id % len(reports)],
				id,
				ROOM_CHAIN_TEST_ALICE,
				ROOM_CHAIN_TEST_BOB,
			)
			if closed {
				entry.closedAt = strings.clone("2026-12-23 12:00:00+00")
			}
			append(&payload.entries, entry)
		}
		bytes, err := cbor.marshal_into_bytes(payload)
		assert(err == nil, "expected the page to encode")
		defer delete(bytes)
		common.ServerMessageReportsPayload_deinit(&payload)
		transport := ClientServerTransport {
			serverID = ROOM_CHAIN_TEST_SERVER,
		}
		context.allocator = secretFreeRecorderAllocator(recorder)
		event, ok := ClientServerTransport_translateMessageReportPacket(
			&transport,
			common.Packet{messageType = .ServerMessageReports, payload = bytes},
		)
		assert(
			ok && event.kind == .MessageReportsReceived,
			fmt.tprintf("expected the page to decode, got %v", event.kind),
		)
		// As the answer to a request: a page nobody asked for or looks at brings only its count.
		held := State_messageReports(carol, ROOM_CHAIN_TEST_SERVER)
		held.fetches[messageReportFetchKind(closed)].unanswered += 1
		roomChainTestApply(carol, &event)
	}
	close :: proc(carol: ^State, recorder: ^SecretFreeRecorder, reportID: int) {
		context.allocator = secretFreeRecorderAllocator(recorder)
		event := ClientTransportRuntimeEvent {
			kind = .MessageReportChanged,
			serverID = ROOM_CHAIN_TEST_SERVER,
			messageReportChanged = {
				reportId = reportID,
				closed = true,
				closedAt = strings.clone("2026-12-24 12:00:00+00"),
			},
		}
		roomChainTestApply(carol, &event)
	}
	held := State_messageReports(&carol, server)
	// A page's list has no room to spare, so the first report that is closed makes it grow.
	page(&carol, &recorder, reports[:], {2, 1}, closed = true)
	page(&carol, &recorder, reports[:], {9, 8, 7, 6}, hasMore = true)
	page(&carol, &recorder, reports[:], {5, 4, 3}, beforeID = 6)
	page(&carol, &recorder, reports[:], {10, 9, 7}, hasMore = true)
	for row in held.lists[0].rows {
		assert(
			row.check == .Verified && strings.has_prefix(row.text, "hello"),
			fmt.tprintf("expected report %d verified, got %v", row.entry.id, row.check),
		)
	}
	assert(
		len(held.lists[0].rows) == 7,
		fmt.tprintf("expected 10 9 7 6 5 4 3, got %d reports", len(held.lists[0].rows)),
	)
	for reportID in ([]int{9, 3, 5, 10}) {
		close(&carol, &recorder, reportID)
	}
	assert(
		len(held.lists[0].rows) == 3 && len(held.lists[1].rows) == 6,
		"expected four reports moved to the closed list",
	)
	secretFreeRecorderExpectWiped(recorder, "a handler's lists")
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		State_messageReportsDrop(&carol, server)
	}
	secretFreeRecorderExpectWiped(recorder, "a handler who looks away")
}

// #197: the text of encrypted room messages from the draft to the end of the cache.
@(test)
testRoomMessageTextIsWipedAtTheEndOfItsLife :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	marker := "for this room only"
	text := strings.repeat("for this room only. ", 100)
	defer delete(text)
	fileName := "plans for this room.txt"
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
		pair := roomChainTestPair()
		alice, bob := &pair.alice, &pair.bob
		server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
		file := sentTestUpload(alice, server, roomID, 0, 0x61, fileName, true)
		State_findUploadedAttachment(alice, server, file).key = fileKey
		// Queued with its file until the chain is distributed, then sent, echoed and opened.
		testSetDraft(State_selectedRoomDraft(alice), text)
		blobIds := [1]common.AttachmentBlobID{file}
		sent := State_sendChannelChat(alice, attachments = blobIds[:])
		assert(sent, fmt.tprintf("expected the message queued, got %q", alice.chat_status_message))
		distribution := roomChainTestLast(.KeyEnvelope)
		roomChainTestDeliverEnvelope(alice, distribution, 1)
		roomChainTestDeliverEnvelope(bob, distribution, 1)
		message := roomChainTestLast(.SealedMessage)
		for state in ([]^State{alice, bob}) {
			roomChainTestDeliverMessage(state, message, 100)
			roomChainTestDeliverMessage(state, message, 101)
			entry := roomChainTestEntry(state, 100)
			assert(
				entry != nil && strings.contains(entry.content, marker),
				"expected the message opened",
			)
		}
		roomChainTestPairDeinit(&pair)
	}
	secretFreeRecorderExpectWiped(recorder, "two clients in an encrypted room")
}

// ── Refused seals and key names (protocol 49) ────────────────────

// The server's ServerSealRefused of the envelope sent.
@(private = "file")
roomChainTestRefuseSeal :: proc(state: ^State, sent: RoomChainTestSent, userIDs: ..int) {
	testApplySealRefused(
		state,
		ROOM_CHAIN_TEST_SERVER,
		{
			roomId = sent.request.roomID,
			epoch = sent.request.epoch,
			chainId = sent.request.chainID,
		},
		..userIDs,
	)
}

// Expects sent to be a SenderKey or forward envelope with one wrap for each of userIDs.
@(private = "file")
roomChainTestExpectWraps :: proc(
	sent: RoomChainTestSent,
	userIDs: ..int,
	loc := #caller_location,
) {
	decoded, err := common.checkEnvelopeV3Structure(sent.request.bytes)
	assert(
		err == .None && decoded.wrapCount == len(userIDs),
		fmt.tprintf("expected %d wraps, got %d (%v)", len(userIDs), decoded.wrapCount, err),
		loc,
	)
	for userID, index in userIDs {
		assert(
			common.SealedEnvelope_recipientUserID(decoded, index) == userID,
			fmt.tprintf("expected wrap %d for user %d", index, userID),
			loc,
		)
	}
}

// alice's room of three without history: everyone verified it up to epoch 3 and nobody sent a
// message in that epoch yet.
@(private = "file")
roomChainTestEpoch3 :: proc() -> (trio: RoomChainTestTrio) {
	trio = roomChainTestTrio(.FromJoin)
	roomChainTestDeliverLog(&trio.alice, 2, 3, trio.log[2])
	roomChainTestDeliverLog(&trio.bob, 2, 3, trio.log[2])
	roomChainTestCarolJoins(&trio)
	roomChainTestClear()
	clear(&roomChainTestFetched)
	roomChainTestPublishes = 0
	return
}

// bob made another key while alice's chain was on its way: the server refuses it, alice fetches
// his bundle, and the same chain goes out again before the message does.
@(test)
testRoomChainsRefusedSealGoesOutAgainToTheNewKey :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestSend(alice, "hello room")
	refused := roomChainTestLast(.KeyEnvelope)
	assert(
		testEnvelopeKeyIDFor(refused.request.bytes, ROOM_CHAIN_TEST_BOB) ==
		testOwnEncryptionKeyID(bob),
		"expected bob's wrap named after his key",
	)

	// Refusals of another chain, epoch or room are not this one's.
	others := [3]RoomChainTestSent{refused, refused, refused}
	others[0].request.chainID[0] ~= 1
	others[1].request.epoch -= 1
	others[2].request.roomID = ROOM_CHAIN_TEST_OTHER_ROOM
	for other in others {
		roomChainTestRefuseSeal(alice, other, ROOM_CHAIN_TEST_BOB)
	}
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(
		room.distribution == .Sent && len(roomChainTestFetched) == 0,
		"expected a refusal of something else ignored",
	)

	testMoveEncryptionKey(bob)
	roomChainTestRefuseSeal(alice, refused, ROOM_CHAIN_TEST_BOB)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 1 &&
		len(roomChainTestOfKind(.SealedMessage)) == 0 &&
		len(roomChainTestFetched) == 1 &&
		roomChainTestFetched[0] == ROOM_CHAIN_TEST_BOB,
		fmt.tprintf("expected one fetch of bob's bundle, got %v", roomChainTestFetched),
	)
	roomChainTestPin(alice, roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB))
	envelopes := roomChainTestOfKind(.KeyEnvelope)
	assert(
		len(envelopes) == 2 &&
		envelopes[1].request.chainID == refused.request.chainID &&
		envelopes[1].request.epoch == refused.request.epoch &&
		testEnvelopeKeyIDFor(envelopes[1].request.bytes, ROOM_CHAIN_TEST_BOB) ==
			testOwnEncryptionKeyID(bob) &&
		len(roomChainTestOfKind(.SealedMessage)) == 0,
		"expected the same chain sealed to bob's new key, and no message before its echo",
	)
	roomChainTestExpectWraps(envelopes[1], ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB)
	roomChainTestDeliverEnvelope(alice, envelopes[1], 1)
	roomChainTestDeliverEnvelope(bob, envelopes[1], 1)
	message := roomChainTestLast(.SealedMessage)
	roomChainTestDeliverMessage(bob, message, 100)
	assert(
		roomChainTestEntry(bob, 100).content == "hello room" && alice.chat_status_message == "",
		fmt.tprintf("expected bob to open it, got %q", alice.chat_status_message),
	)
	// A late refusal of a chain that is in use changes nothing.
	roomChainTestRefuseSeal(alice, envelopes[1], ROOM_CHAIN_TEST_BOB)
	room = State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	assert(
		room.hasSending && room.distribution == .Stored && len(roomChainTestFetched) == 1,
		"expected the stored chain kept",
	)
}

// The server refuses carol's key every time: after three tries the chain goes out to everybody else
// and the message with it, alice is told who cannot read it, and carol can ask for the chain.
@(test)
testRoomChainsLeaveOutAMemberWhoseKeyIsAlwaysRefused :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestEpoch3()
	defer roomChainTestTrioDeinit(&trio)
	alice, bob, carol := &trio.alice, &trio.bob, &trio.carol
	carolBundle := roomChainTestBundle(carol, ROOM_CHAIN_TEST_CAROL)
	roomChainTestSend(alice, "for whoever can")
	for try in 1 ..= common.SEAL_TRIES_MAX {
		envelopes := roomChainTestOfKind(.KeyEnvelope)
		assert(
			len(envelopes) == try && len(roomChainTestFetched) == try - 1,
			fmt.tprintf("expected try %d, got %d envelopes", try, len(envelopes)),
		)
		roomChainTestExpectWraps(
			envelopes[try - 1],
			ROOM_CHAIN_TEST_ALICE,
			ROOM_CHAIN_TEST_BOB,
			ROOM_CHAIN_TEST_CAROL,
		)
		roomChainTestRefuseSeal(alice, envelopes[try - 1], ROOM_CHAIN_TEST_CAROL)
		if try < common.SEAL_TRIES_MAX {
			roomChainTestPin(alice, carolBundle)
		}
	}
	// The last one goes out without waiting for carol's bundle again.
	envelopes := roomChainTestOfKind(.KeyEnvelope)
	assert(
		len(envelopes) == common.SEAL_TRIES_MAX + 1 && alice.chat_status_message != "",
		fmt.tprintf("expected a last envelope without carol, got %d", len(envelopes)),
	)
	last := envelopes[len(envelopes) - 1]
	assert(
		last.request.chainID == envelopes[0].request.chainID,
		"expected the same chain throughout",
	)
	roomChainTestExpectWraps(last, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB)
	roomChainTestDeliverEnvelope(alice, last, 10)
	roomChainTestDeliverEnvelope(bob, last, 10)
	message := roomChainTestLast(.SealedMessage)
	roomChainTestDeliverMessage(bob, message, 100)
	assert(
		roomChainTestEntry(bob, 100).content == "for whoever can",
		"expected bob to read the message",
	)
	wanted := fmt.tprintf(
		ROOM_KEY_LEFT_OUT_FORMAT,
		State_e2eeUserName(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_CAROL),
	)
	assert(
		alice.chat_status_message == wanted,
		fmt.tprintf("expected alice told about carol, got %q", alice.chat_status_message),
	)

	// carol's client asks, and alice answers once her bundle is there.
	roomChainTestAsk(
		alice,
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_CAROL,
		last.request.chainID,
		last.request.epoch,
	)
	roomChainTestPin(alice, carolBundle)
	answer := roomChainTestLast(.KeyEnvelope)
	roomChainTestExpectWraps(answer, ROOM_CHAIN_TEST_CAROL)
	roomChainTestDeliverEnvelope(carol, answer, 11)
	roomChainTestDeliverMessage(carol, message, 100)
	assert(
		roomChainTestEntry(carol, 100).content == "for whoever can",
		"expected carol to read it with the answer",
	)

	// The next message uses the chain and says nothing more; a new chain is for everyone again.
	State_clearChatStatus(alice)
	roomChainTestSend(alice, "second")
	assert(
		len(roomChainTestOfKind(.SealedMessage)) == 2 && alice.chat_status_message == "",
		"expected the second message on the same chain without a note",
	)
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	RoomChainRoom_dropSending(room)
	roomChainTestSend(alice, "third")
	roomChainTestExpectWraps(
		roomChainTestLast(.KeyEnvelope),
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
		ROOM_CHAIN_TEST_CAROL,
	)
}

// The fetch after a refusal finds no usable key: the chain goes out without that member at once.
@(test)
testRoomChainsRefusedMemberWithoutAKeyIsLeftOutAtOnce :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestEpoch3()
	defer roomChainTestTrioDeinit(&trio)
	alice := &trio.alice
	roomChainTestSend(alice, "without bob and carol")
	first := roomChainTestLast(.KeyEnvelope)
	roomChainTestRefuseSeal(alice, first, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL)
	assert(
		len(roomChainTestFetched) == 2 && len(roomChainTestOfKind(.KeyEnvelope)) == 1,
		fmt.tprintf("expected both bundles fetched, got %v", roomChainTestFetched),
	)
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	append(&event.missingUserIDs, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL)
	roomChainTestApply(alice, &event)
	second := roomChainTestLast(.KeyEnvelope)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 2, "expected the chain sealed again")
	roomChainTestExpectWraps(second, ROOM_CHAIN_TEST_ALICE)
	roomChainTestDeliverEnvelope(alice, second, 1)
	assert(
		len(roomChainTestOfKind(.SealedMessage)) == 1 &&
		strings.contains(
			alice.chat_status_message,
			State_e2eeUserName(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_BOB),
		) &&
		strings.contains(
			alice.chat_status_message,
			State_e2eeUserName(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_CAROL),
		),
		fmt.tprintf("expected both named, got %q", alice.chat_status_message),
	)
}

// Named itself, alice publishes her bundle again and seals at once. A refusal that names nobody the
// chain was sealed to gets a pause, not a loop.
@(test)
testRoomChainsRefusedSealForOurselvesOrStrangers :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestPublishes = 0
	roomChainTestSend(alice, "mine")
	roomChainTestRefuseSeal(alice, roomChainTestLast(.KeyEnvelope), ROOM_CHAIN_TEST_ALICE)
	assert(
		roomChainTestPublishes == 1 &&
		len(roomChainTestFetched) == 0 &&
		len(roomChainTestOfKind(.KeyEnvelope)) == 2,
		fmt.tprintf("expected one publish and the chain again, got %d", roomChainTestPublishes),
	)

	roomChainTestRefuseSeal(alice, roomChainTestLast(.KeyEnvelope), ROOM_CHAIN_TEST_CAROL)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 2 && len(roomChainTestFetched) == 0,
		"expected nothing at once for a refusal that names a stranger",
	)
	e2eeRetryTestAdvance(alice, E2EE_RETRY_DELAYS_MS[0] - 1)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 2, "expected the pause kept")
	e2eeRetryTestAdvance(alice, e2eeRetryTestPauseMS(1))
	last := roomChainTestLast(.KeyEnvelope)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 3, "expected the chain again after it")
	roomChainTestExpectWraps(last, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB)
	roomChainTestDeliverEnvelope(alice, last, 1)
	assert(
		len(roomChainTestOfKind(.SealedMessage)) == 1 && alice.chat_status_message == "",
		"expected the message sent",
	)
}

// The server names alice's own key: two profiles of her account publish different ones, and her
// changes are used up. She refuses try 1..SEAL_TRIES_MAX of the chain, with others when given.
@(private = "file")
roomChainTestRefuseOwnKey :: proc(alice: ^State, others: ..int) {
	named := make([dynamic]int, 0, 4, context.temp_allocator)
	append(&named, ROOM_CHAIN_TEST_ALICE)
	append(&named, ..others)
	for try in 1 ..= common.SEAL_TRIES_MAX {
		envelopes := roomChainTestOfKind(.KeyEnvelope)
		assert(
			len(envelopes) == try,
			fmt.tprintf("expected envelope %d, got %d", try, len(envelopes)),
		)
		if try == 2 {
			// The server's answer to the bundle that went out before this envelope.
			sentTestRefuse(alice, ROOM_CHAIN_TEST_SERVER, common.ENCRYPTION_KEY_RATE_MESSAGE)
		}
		roomChainTestRefuseSeal(alice, envelopes[try - 1], ..named[:])
	}
}

// An account never leaves itself out: the queue goes out when its own copy of the chain comes
// back. While the server refuses the key, the chain waits for the bundle and the message with it.
@(test)
testRoomChainsNeverLeaveOutTheirOwnAccount :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestPublishes = 0
	roomChainTestSend(alice, "patience")
	roomChainTestRefuseOwnKey(alice)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == common.SEAL_TRIES_MAX &&
		roomChainTestPublishes == common.SEAL_TRIES_MAX - 1,
		fmt.tprintf("expected no fourth envelope yet, %d publishes", roomChainTestPublishes),
	)
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	assert(
		State_roomKeyRetryText(alice, server, roomID) == ROOM_KEY_RETRY_TEXT,
		"expected the composer to say that the message waits",
	)

	// Neither another message nor time before the server's minute brings it forward.
	roomChainTestSend(alice, "still here")
	minute := i64(common.ENCRYPTION_KEY_RETRY_SECONDS * 1000)
	e2eeRetryTestAdvance(alice, minute - 1)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == common.SEAL_TRIES_MAX &&
		roomChainTestPublishes == common.SEAL_TRIES_MAX - 1,
		"expected nothing sent before the minute passed",
	)
	e2eeRetryTestAdvance(alice, 1)
	envelopes := roomChainTestOfKind(.KeyEnvelope)
	assert(
		len(envelopes) == common.SEAL_TRIES_MAX + 1 &&
		roomChainTestPublishes == common.SEAL_TRIES_MAX,
		"expected the bundle and the chain once more after it",
	)
	last := envelopes[len(envelopes) - 1]
	assert(last.request.chainID == envelopes[0].request.chainID, "expected the same chain")
	roomChainTestExpectWraps(last, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB)
	assert(
		testEnvelopeKeyIDFor(last.request.bytes, ROOM_CHAIN_TEST_ALICE) ==
		testOwnEncryptionKeyID(alice),
		"expected alice's own wrap",
	)
	roomChainTestDeliverEnvelope(alice, last, 1)
	roomChainTestDeliverEnvelope(bob, last, 1)
	messages := roomChainTestOfKind(.SealedMessage)
	assert(
		len(messages) == 2 &&
		alice.chat_status_message == "" &&
		State_roomKeyRetryText(alice, server, roomID) == "",
		fmt.tprintf("expected both messages sent, got %d", len(messages)),
	)
	for message, index in messages {
		roomChainTestDeliverMessage(bob, message, 100 + index)
	}
	assert(
		roomChainTestEntry(bob, 100).content == "patience" &&
		roomChainTestEntry(bob, 101).content == "still here",
		"expected bob to read both",
	)
}

// Named together with carol: she is left out after her tries, alice's own wrap stays.
@(test)
testRoomChainsOwnKeyRefusedWithAnotherAccounts :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestEpoch3()
	defer roomChainTestTrioDeinit(&trio)
	alice, bob, carol := &trio.alice, &trio.bob, &trio.carol
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	carolBundle := roomChainTestBundle(carol, ROOM_CHAIN_TEST_CAROL)
	roomChainTestSend(alice, "for bob")
	for try in 1 ..= common.SEAL_TRIES_MAX {
		envelopes := roomChainTestOfKind(.KeyEnvelope)
		assert(len(envelopes) == try, fmt.tprintf("try %d: %d envelopes", try, len(envelopes)))
		roomChainTestExpectWraps(
			envelopes[try - 1],
			ROOM_CHAIN_TEST_ALICE,
			ROOM_CHAIN_TEST_BOB,
			ROOM_CHAIN_TEST_CAROL,
		)
		roomChainTestRefuseSeal(
			alice,
			envelopes[try - 1],
			ROOM_CHAIN_TEST_ALICE,
			ROOM_CHAIN_TEST_CAROL,
		)
		// Her bundle arrives during alice's wait as well, and does not end it.
		roomChainTestPin(alice, carolBundle)
	}
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == common.SEAL_TRIES_MAX &&
		len(roomChainTestFetched) == common.SEAL_TRIES_MAX,
		"expected the chain to wait for alice's own key",
	)
	e2eeRetryTestAdvance(alice, common.ENCRYPTION_KEY_RETRY_SECONDS * 1000)
	last := roomChainTestLast(.KeyEnvelope)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == common.SEAL_TRIES_MAX + 1,
		"expected the chain again after the wait",
	)
	roomChainTestExpectWraps(last, ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB)
	roomChainTestDeliverEnvelope(alice, last, 10)
	roomChainTestDeliverEnvelope(bob, last, 10)
	roomChainTestDeliverMessage(bob, roomChainTestLast(.SealedMessage), 100)
	wanted := fmt.tprintf(
		ROOM_KEY_LEFT_OUT_FORMAT,
		State_e2eeUserName(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_CAROL),
	)
	assert(
		roomChainTestEntry(bob, 100).content == "for bob" && alice.chat_status_message == wanted,
		fmt.tprintf("expected only carol left out, got %q", alice.chat_status_message),
	)
}

// A server that never takes the own key: the chain waits ROOM_OWN_KEY_WAITS_MAX times, then the
// messages are back in the draft with the reason, and a new one starts over.
@(test)
testRoomChainsOwnKeyAlwaysRefusedGivesTheMessagesBack :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice := &pair.alice
	alice.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	roomChainTestSend(alice, "never")
	roomChainTestRefuseOwnKey(alice)
	server, roomID := ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM
	for wait in 1 ..= ROOM_OWN_KEY_WAITS_MAX {
		room := State_roomChainRoom(alice, server, roomID)
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == common.SEAL_TRIES_MAX + wait - 1 &&
			len(room.queued) == 1,
			fmt.tprintf("expected the message to wait, wait %d", wait),
		)
		e2eeRetryTestAdvance(alice, common.ENCRYPTION_KEY_RETRY_SECONDS * 1000)
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == common.SEAL_TRIES_MAX + wait,
			fmt.tprintf("expected the chain again after wait %d", wait),
		)
		roomChainTestRefuseSeal(alice, roomChainTestLast(.KeyEnvelope), ROOM_CHAIN_TEST_ALICE)
	}
	room := State_roomChainRoom(alice, server, roomID)
	draft := string(State_selectedRoomDraft(alice)[:])
	assert(
		len(room.queued) == 0 &&
		!room.hasSending &&
		draft == "never" &&
		alice.chat_status_message == ROOM_OWN_KEY_REFUSED_TEXT,
		fmt.tprintf("expected %q back, got %q", draft, alice.chat_status_message),
	)
	sent := len(roomChainTestOfKind(.KeyEnvelope))
	e2eeRetryTestAdvance(alice, common.ENCRYPTION_KEY_RETRY_SECONDS * 1000)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == sent,
		"expected nothing more for a message that was given back",
	)

	roomChainTestSend(alice, "again")
	fresh := roomChainTestLast(.KeyEnvelope)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == sent + 1, "expected a new chain")
	roomChainTestRefuseSeal(alice, fresh, ROOM_CHAIN_TEST_ALICE)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == sent + 2,
		"expected the new chain to have its own tries",
	)
}

// Every account has its own tries: bob, named for the first time in the last refusal of carol's,
// keeps his wrap.
@(test)
testRoomChainsCountRefusalsPerAccount :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestEpoch3()
	defer roomChainTestTrioDeinit(&trio)
	alice := &trio.alice
	bundles := [2]common.UserKeyBundle {
		roomChainTestBundle(&trio.bob, ROOM_CHAIN_TEST_BOB),
		roomChainTestBundle(&trio.carol, ROOM_CHAIN_TEST_CAROL),
	}
	roomChainTestSend(alice, "who is out")
	for try in 1 ..= common.SEAL_TRIES_MAX {
		last := roomChainTestLast(.KeyEnvelope)
		if try < common.SEAL_TRIES_MAX {
			// Twice in one refusal is one refusal.
			roomChainTestRefuseSeal(alice, last, ROOM_CHAIN_TEST_CAROL, ROOM_CHAIN_TEST_CAROL)
		} else {
			roomChainTestRefuseSeal(alice, last, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL)
		}
		for bundle in bundles {
			roomChainTestPin(alice, bundle)
		}
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == try + 1,
			fmt.tprintf("expected the chain again after refusal %d", try),
		)
		if try < common.SEAL_TRIES_MAX {
			roomChainTestExpectWraps(
				roomChainTestLast(.KeyEnvelope),
				ROOM_CHAIN_TEST_ALICE,
				ROOM_CHAIN_TEST_BOB,
				ROOM_CHAIN_TEST_CAROL,
			)
		}
	}
	roomChainTestExpectWraps(
		roomChainTestLast(.KeyEnvelope),
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
	)
	// He has two tries left.
	roomChainTestRefuseSeal(alice, roomChainTestLast(.KeyEnvelope), ROOM_CHAIN_TEST_BOB)
	roomChainTestPin(alice, bundles[0])
	roomChainTestExpectWraps(
		roomChainTestLast(.KeyEnvelope),
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
	)

	// Past ROOM_CHAIN_DISTRIBUTION_SEALS_MAX envelopes nobody gets a second one.
	room := State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	RoomChainRoom_dropSending(room)
	State_roomChainsPump(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	room = State_roomChainRoom(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	room.distributionSeals = ROOM_CHAIN_DISTRIBUTION_SEALS_MAX - 1
	fresh := roomChainTestLast(.KeyEnvelope)
	roomChainTestRefuseSeal(alice, fresh, ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(alice, bundles[1])
	roomChainTestExpectWraps(
		roomChainTestLast(.KeyEnvelope),
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
		ROOM_CHAIN_TEST_CAROL,
	)
	roomChainTestRefuseSeal(alice, roomChainTestLast(.KeyEnvelope), ROOM_CHAIN_TEST_BOB)
	roomChainTestExpectWraps(
		roomChainTestLast(.KeyEnvelope),
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_CAROL,
	)
	// Not even then does she leave out herself.
	roomChainTestRefuseSeal(alice, roomChainTestLast(.KeyEnvelope), ROOM_CHAIN_TEST_ALICE)
	roomChainTestExpectWraps(
		roomChainTestLast(.KeyEnvelope),
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_CAROL,
	)
}

// An answer to a key request, sealed to an outdated key: sealed again to the requester's new one,
// at most three times for one request.
@(test)
testRoomChainsRefusedAnswerIsSealedAgain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice, carol := &trio.alice, &trio.carol
	alice.roomChainNowOverrideMS = 5_000_000
	roomChainTestCarolJoins(&trio)
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	forwards := roomChainTestOfKind(.KeyEnvelope)
	beta := forwards[len(forwards) - 2]
	assert(beta.request.senderUserID == ROOM_CHAIN_TEST_BOB, "expected alice's forward of beta")
	sent := len(forwards)
	clear(&roomChainTestFetched)

	// Refused for bob, who is not its requester: nothing.
	roomChainTestRefuseSeal(alice, beta, ROOM_CHAIN_TEST_BOB)
	assert(len(roomChainTestFetched) == 0, "expected another account's refusal ignored")

	testMoveEncryptionKey(carol)
	carolBundle := roomChainTestBundle(carol, ROOM_CHAIN_TEST_CAROL)
	for try in 1 ..< common.SEAL_TRIES_MAX {
		roomChainTestRefuseSeal(alice, beta, ROOM_CHAIN_TEST_CAROL)
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == sent && len(roomChainTestFetched) == try,
			"expected the answer to wait for carol's bundle",
		)
		roomChainTestPin(alice, carolBundle)
		sent += 1
		assert(
			len(roomChainTestOfKind(.KeyEnvelope)) == sent,
			fmt.tprintf("expected answer %d at once", try + 1),
		)
		beta = roomChainTestLast(.KeyEnvelope)
		assert(
			testEnvelopeKeyIDFor(beta.request.bytes, ROOM_CHAIN_TEST_CAROL) ==
			testOwnEncryptionKeyID(carol),
			"expected it sealed to carol's new key",
		)
	}
	roomChainTestRefuseSeal(alice, beta, ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(alice, carolBundle)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == sent &&
		len(roomChainTestFetched) == common.SEAL_TRIES_MAX - 1,
		"expected no fourth answer",
	)
	// What was sealed last is good, and a later request starts over.
	roomChainTestDeliverEnvelope(carol, beta, 70)
	roomChainTestDeliverMessage(carol, trio.fromBob, 700)
	assert(roomChainTestEntry(carol, 700).content == "bob before carol", "expected it to open")
	alice.roomChainNowOverrideMS += ROOM_CHAIN_REANSWER_MS
	roomChainTestAsk(alice, ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL, beta.request.chainID)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == sent + 1, "expected a new request answered")
	roomChainTestRefuseSeal(alice, beta, ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(alice, carolBundle)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == sent + 2, "expected its own three tries")
}

// A wrap for a key this profile does not have leaves the chain missing: the message waits, and
// carol asks for the chain as for any other she has no copy of.
@(test)
testRoomChainsUnknownWrapKeyAsksForTheChain :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	roomChainTestSend(alice, "sealed to the old key")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	testMoveEncryptionKey(bob)
	roomChainTestDeliverEnvelope(bob, distribution, 1)
	assert(
		roomChainTestLastNote(bob, .Key).outcome == .UnknownKey &&
		KeyStore_roomChainCount(bob.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 0,
		"expected the wrap named as for another key",
	)
	roomChainTestDeliverMessage(bob, message, 300)
	page := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
		roomID   = ROOM_CHAIN_TEST_ROOM,
	}
	roomChainTestApply(bob, &page)
	request := roomChainTestLast(.RequestKey)
	assert(
		request.userID == ROOM_CHAIN_TEST_BOB &&
		request.request.chainID == distribution.request.chainID &&
		roomChainTestEntry(bob, 300).security.protection == .Pending &&
		roomChainTestRejects() == 0,
		"expected bob to ask for the chain and to reject nothing",
	)
	roomChainTestPin(alice, roomChainTestBundle(bob, ROOM_CHAIN_TEST_BOB))
	roomChainTestAsk(
		alice,
		ROOM_CHAIN_TEST_ALICE,
		ROOM_CHAIN_TEST_BOB,
		distribution.request.chainID,
	)
	roomChainTestDeliverEnvelope(bob, roomChainTestLast(.KeyEnvelope), 2)
	assert(
		roomChainTestEntry(bob, 300).content == "sealed to the old key",
		"expected the answer to open the message",
	)
}

// Signs a sealed room message of signerID again after a change.
@(private = "file")
roomChainTestResignMessage :: proc(
	serverKey: common.IdentityPublicKeyBytes,
	signer: ^State,
	sent: RoomChainTestSent,
) {
	decoded, err := common.decodeSealedRoomMessage(sent.request.bytes)
	assert(err == .None, "expected the changed message to decode")
	aad := common.makeRoomMessageAAD(
		{
			serverIdentityPublicKey = serverKey,
			roomID = sent.request.roomID,
			senderUserID = sent.userID,
			clientMessageID = sent.request.clientMessageID,
		},
		decoded.header,
	)
	testResignSealed(
		signer,
		common.ROOM_MESSAGE_SIGNATURE_DOMAIN,
		aad[:],
		sent.request.bytes,
		byDevice = true,
	)
}

// The commitment of a room message says whose fault a message that does not open is. With an
// unchecked key and another key's commitment it is the key's: dropped, as for any bad copy. A body
// that does not open under the committed key is the sender's: the key is good and stays, and the
// message is undecryptable. With a checked key both are.
@(test)
testRoomMessageCommitmentTellsABadKeyFromABadMessage :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	trio := roomChainTestTrio(.Full)
	defer roomChainTestTrioDeinit(&trio)
	alice, bob, carol := &trio.alice, &trio.bob, &trio.carol
	carol.roomChainNowOverrideMS = 1_000_000
	before := len(roomChainTestOfKind(.KeyEnvelope))
	roomChainTestDeliverLog(alice, 2, 3, trio.log[2])
	good := roomChainTestOfKind(.KeyEnvelope)[before]
	roomChainTestCarolJoins(&trio)
	copyOf :: proc(sent: RoomChainTestSent, id: u8) -> RoomChainTestSent {
		copied := sent
		copied.request.bytes = slice.clone(sent.request.bytes, context.temp_allocator)
		copied.request.clientMessageID[0] = id
		testNoteSigner(
			copied.request.clientMessageID,
			testSignerOf(sent.request.clientMessageID),
		)
		return copied
	}
	COMMITMENT :: 29
	badBody := copyOf(trio.fromBob, 1)
	badBody.request.bytes[len(badBody.request.bytes) - common.AUTH_SIGNATURE_SIZE - 1] ~= 1
	roomChainTestResignMessage(trio.serverKey, bob, badBody)
	otherKey := copyOf(trio.fromBob, 2)
	otherKey.request.bytes[COMMITMENT] ~= 1
	roomChainTestResignMessage(trio.serverKey, bob, otherKey)

	expectHeld :: proc(carol: ^State, trio: ^RoomChainTestTrio, unchecked: bool, what: string) {
		held, found := KeyStore_roomChain(
			&carol.e2ee[0].store,
			ROOM_CHAIN_TEST_ROOM,
			2,
			ROOM_CHAIN_TEST_BOB,
			trio.beta.request.chainID,
		)
		assert(found && held.unchecked == unchecked, fmt.tprintf("unexpected key %s", what))
	}
	expectFailed :: proc(carol: ^State, id: int, err: common.E2EEError, loc := #caller_location) {
		security := roomChainTestEntry(carol, id).security
		assert(
			security.protection == .Failed && security.sealedError == err,
			fmt.tprintf("expected %v, got %v", err, security),
			loc,
		)
	}
	roomChainTestDeliverEnvelope(carol, good, 80)
	expectHeld(carol, &trio, true, "before a message")
	roomChainTestDeliverMessage(carol, otherKey, 801)
	assert(
		roomChainTestEntry(carol, 801).security.protection == .Pending &&
		KeyStore_roomChainCount(carol.e2ee[0].store, ROOM_CHAIN_TEST_ROOM) == 0 &&
		roomChainTestRejects(80) == 1,
		"expected an unchecked key that is not the message's dropped and rejected",
	)
	roomChainTestDeliverEnvelope(carol, good, 81)
	// The waiting message takes the second copy down too; a third arrives after it settled.
	assert(roomChainTestRejects(81) == 1, "expected the second copy to go the same way")
	cache := State_serverRoomCache(carol, ROOM_CHAIN_TEST_SERVER)
	clearRoomMessages :: proc(cache: ^ServerRoomCache) {
		roomCache := ServerRoomCache_roomCache(cache, ROOM_CHAIN_TEST_ROOM)
		for &entry in roomCache.messages {
			RoomMessageEntry_deinit(&entry)
		}
		clear(&roomCache.messages)
	}
	clearRoomMessages(cache)
	roomChainTestDeliverEnvelope(carol, good, 82)
	expectHeld(carol, &trio, true, "in the third copy")
	roomChainTestDeliverMessage(carol, badBody, 802)
	expectFailed(carol, 802, .BadCiphertext)
	expectHeld(carol, &trio, false, "after a message it is committed to")
	roomChainTestDeliverMessage(carol, otherKey, 803)
	expectFailed(carol, 803, .BadKeyCommitment)
	expectHeld(carol, &trio, false, "after another key's message")
	roomChainTestDeliverMessage(carol, trio.fromBob, 804)
	assert(
		roomChainTestEntry(carol, 804).content == "bob before carol" &&
		roomChainTestRejects() == 2,
		"expected bob's own message to open and nothing more rejected",
	)
	assert(roomChainTestEntry(carol, 803).content == "", "expected no text of a failed message")
}

// Room messages and key envelopes stored before protocol 49 open as before, with an unchecked key
// checked by them; and a key that does not open one is dropped, although the message cannot say
// whose fault it is.
@(test)
testRoomChainsStoredBeforeKeyNamesStillOpen :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	for version in ([]u8{common.SEALED_ENVELOPE_VERSION, common.SEALED_ENVELOPE_V2_VERSION}) {
		trio := roomChainTestTrio(.Full)
		defer roomChainTestTrioDeinit(&trio)
		bob, carol := &trio.bob, &trio.carol
		carol.roomChainNowOverrideMS = 1_000_000
		roomChainTestCarolJoins(&trio)
		held, found := KeyStore_roomChain(
			&bob.e2ee[0].store,
			ROOM_CHAIN_TEST_ROOM,
			2,
			ROOM_CHAIN_TEST_BOB,
			trio.beta.request.chainID,
		)
		assert(found, "expected bob to hold his chain")
		stored := trio.fromBob
		stored.request.clientMessageID = {0 = version, 1 = 0xAB}
		header := common.RoomMessageHeader{2, held.chainID, 7}
		messageKey, _ := common.deriveSenderChainMessageKey(
			held.chainKey,
			held.startIndex,
			header.index,
		)
		plaintext: [common.DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
		length, _ := common.encodeSealedDirectMessagePlaintext("from long ago", plaintext[:])
		privateKey, _ := common.identityPrivateKeyFromHex(bob.config.private_key)
		buffer: [common.SEALED_ROOM_MESSAGE_MAX_BYTES]u8
		n, err := common.sealRoomMessageV1(
			{
				serverIdentityPublicKey = trio.serverKey,
				roomID = ROOM_CHAIN_TEST_ROOM,
				senderUserID = ROOM_CHAIN_TEST_BOB,
				clientMessageID = stored.request.clientMessageID,
			},
			header,
			messageKey,
			plaintext[:length],
			privateKey,
			buffer[:],
		)
		assert(err == .None && buffer[0] == 1, "expected a version 1 message")
		stored.request.bytes = buffer[:n]

		recipient := testEnvelopeRecipient(carol, ROOM_CHAIN_TEST_CAROL)
		wrong := roomChainTestStoredForward(&trio, version, recipient, {0 = 0x55})
		roomChainTestDeliverEnvelope(carol, wrong, 90)
		roomChainTestDeliverMessage(carol, stored, 900)
		assert(
			roomChainTestEntry(carol, 900).security.protection == .Pending &&
			roomChainTestLastNote(carol, .Key).outcome == .Rejected,
			"expected a key that does not open a stored message dropped",
		)
		good := roomChainTestStoredForward(&trio, version, recipient, held.chainKey)
		roomChainTestDeliverEnvelope(carol, good, 91)
		entry := roomChainTestEntry(carol, 900)
		assert(
			entry.security.protection == .Encrypted && entry.content == "from long ago",
			fmt.tprintf("expected a version %d envelope to open it, got %v", version, entry),
		)
	}
}
