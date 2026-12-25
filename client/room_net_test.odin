package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// An encrypted room of accounts with several computers, for the tests of protocol 55 (#86): Alice
// has a desktop, whose key is the account key, and a laptop with a key of its own. Bob has a tower
// and a phone in the same way, and Carol has one computer. Each computer is a whole client, and the
// test is the server between them. What the bridges take is in room_chains_test.odin.
//
// The member log: 1 Create, 2 Add bob, 3 Add carol, signed by the desktop, and then the server's 4
// SetDevices alice and 5 SetDevices bob.

ROOM_NET_EPOCH :: 5
// When alice's laptop and bob's phone came: the epoch from which the log has them.
ROOM_NET_LAPTOP_EPOCH :: 4
ROOM_NET_REMOVED_AT :: 1_700_000_000 // 2023-11-14

RoomNetComputer :: enum u8 {
	Desktop,
	Laptop,
	Tower,
	Phone,
	Carol,
}

RoomNet :: struct {
	serverKey:     common.IdentityPublicKeyBytes,
	alice, bob:    TestDeviceAccount,
	carol:         TestDeviceAccount,
	laptop, phone: TestDevice,
	// The newest lists of alice and bob.
	aliceList:     []u8,
	bobList:       []u8,
	computers:     [RoomNetComputer]State,
	log:           [dynamic][]u8,
	nextID:        int, // Of envelopes and messages
}

roomNetUserID :: proc(computer: RoomNetComputer) -> int {
	switch computer {
	case .Desktop, .Laptop:
		return ROOM_CHAIN_TEST_ALICE
	case .Tower, .Phone:
		return ROOM_CHAIN_TEST_BOB
	case .Carol:
	}
	return ROOM_CHAIN_TEST_CAROL
}

roomNetBegin :: proc(
	t: ^testing.T,
	net: ^RoomNet,
	history := common.RoomLogHistoryVisibility.FromJoin,
) {
	roomChainTestBegin(t)
	roomNetMake(net, history)
}

// The room, for a test that makes several one after the other and has called roomChainTestBegin.
roomNetMake :: proc(net: ^RoomNet, history := common.RoomLogHistoryVisibility.FromJoin) {
	_, net.serverKey, _ = common.generateIdentityKeyPair()
	for computer in ([]RoomNetComputer{.Desktop, .Tower, .Carol}) {
		net.computers[computer] = roomChainTestState(net.serverKey, roomNetUserID(computer))
	}
	desktop := &net.computers[.Desktop]
	net.alice = testDeviceAccountOf(desktop, ROOM_CHAIN_TEST_ALICE)
	net.bob = testDeviceAccountOf(&net.computers[.Tower], ROOM_CHAIN_TEST_BOB)
	net.carol = testDeviceAccountOf(&net.computers[.Carol], ROOM_CHAIN_TEST_CAROL)
	net.laptop = TestDeviceAccount_add(&net.alice, 1_500)
	net.phone = TestDeviceAccount_add(&net.bob, 1_500)
	net.aliceList = TestDeviceAccount_list(net.alice, 1_500)
	net.bobList = TestDeviceAccount_list(net.bob, 1_500)
	net.computers[.Laptop] = roomNetComputer(net, .Desktop, net.laptop)
	net.computers[.Phone] = roomNetComputer(net, .Tower, net.phone)
	net.nextID = 100

	net.log = make([dynamic][]u8, context.temp_allocator)
	adds := [2]^State{&net.computers[.Tower], &net.computers[.Carol]}
	addIDs := [2]int{ROOM_CHAIN_TEST_BOB, ROOM_CHAIN_TEST_CAROL}
	append(
		&net.log,
		..roomChainTestLog(net.serverKey, desktop, adds[:], addIDs[:], history),
	)
	roomHistory := common.RoomHistoryVisibility.FromJoin
	if history == .Full {
		roomHistory = .Full
	}
	for &state in net.computers {
		roomNetKeys(net, &state)
		roomChainTestListRoom(&state, len(net.log), roomHistory)
		roomChainTestDeliverLog(&state, 0, len(net.log), ..net.log[:])
	}
	roomNetAppend(net, .SetDevices, net.alice, net.aliceList)
	roomNetAppend(net, .SetDevices, net.bob, net.bobList)
	roomNetForget(net)
}

roomNetEnd :: proc(net: ^RoomNet) {
	for &state in net.computers {
		State_deinit(&state)
	}
	free_all(context.temp_allocator)
}

// Another computer of the account that has first: the account key, a device key and encryption keys
// of its own.
roomNetComputer :: proc(net: ^RoomNet, first: RoomNetComputer, device: TestDevice) -> State {
	state := roomChainTestState(net.serverKey, roomNetUserID(first))
	common.wipeAndDeleteString(&state.config.private_key)
	delete(state.config.public_key)
	state.config.private_key = strings.clone(net.computers[first].config.private_key)
	state.config.public_key = strings.clone(net.computers[first].config.public_key)
	state.config.device = {true, device.privateKey, device.key}
	testMoveEncryptionKey(&state)
	return state
}

// The bundles that alice's or bob's computers publish now, those of removed ones left out.
roomNetBundles :: proc(net: ^RoomNet, userID: int) -> []common.UserKeyBundle {
	bundles := make([dynamic]common.UserKeyBundle, 0, 3, context.temp_allocator)
	account := userID == ROOM_CHAIN_TEST_ALICE ? net.alice : net.bob
	list := userID == ROOM_CHAIN_TEST_ALICE ? net.aliceList : net.bobList
	for &state, computer in net.computers {
		if roomNetUserID(computer) != userID {
			continue
		}
		device, _ := Config_deviceKey(state.config)
		for entry in account.devices {
			if entry.deviceKey == device && entry.removedAt == 0 {
				bundle := roomChainTestDeviceBundle(&state, net.serverKey, userID, list)
				append(&bundles, bundle)
			}
		}
	}
	return bundles[:]
}

// The server's answer about everybody's keys to state.
roomNetKeys :: proc(net: ^RoomNet, state: ^State) {
	ALICE, BOB :: ROOM_CHAIN_TEST_ALICE, ROOM_CHAIN_TEST_BOB
	roomChainTestAnswer(state, ALICE, roomNetBundles(net, ALICE), net.aliceList)
	roomChainTestAnswer(state, BOB, roomNetBundles(net, BOB), net.bobList)
	carol := roomChainTestBundle(&net.computers[.Carol], ROOM_CHAIN_TEST_CAROL)
	roomChainTestPin(state, carol)
}

// The server writes one more entry, about account and with list, and everybody hears of it.
roomNetAppend :: proc(
	net: ^RoomNet,
	action: common.RoomLogAction,
	account: TestDeviceAccount,
	list: []u8 = nil,
) {
	entry := roomChainTestServerEntry(&net.computers[.Desktop], action, account, list)
	append(&net.log, entry)
	for &state in net.computers {
		roomChainTestAppend(entry, list, &state)
	}
}

// Alice removes her laptop. Nobody has heard of it yet.
roomNetRemoveLaptop :: proc(net: ^RoomNet) {
	TestDeviceAccount_remove(&net.alice, net.laptop, ROOM_NET_REMOVED_AT)
	net.aliceList = TestDeviceAccount_list(net.alice, ROOM_NET_REMOVED_AT)
}

// computer hears of alice's newest list.
roomNetLearn :: proc(net: ^RoomNet, computers: ..RoomNetComputer) {
	for computer in computers {
		testApplyDeviceLists(
			&net.computers[computer],
			ROOM_CHAIN_TEST_SERVER,
			ROOM_CHAIN_TEST_ALICE,
			net.aliceList,
		)
	}
}

// Drops what the computers sent and noted until now.
roomNetForget :: proc(net: ^RoomNet) {
	roomChainTestClear()
	clear(&roomChainTestFetched)
	for &state in net.computers {
		clear(&state.roomChainNotes)
	}
}

// The devices that a sent envelope has a wrap for, in the order of the computers.
roomNetWraps :: proc(net: ^RoomNet, sent: RoomChainTestSent) -> bit_set[RoomNetComputer] {
	envelope, err := common.checkEnvelopeV3Structure(sent.request.bytes)
	assert(err == .None, fmt.tprintf("expected a version 3 envelope, got %v", err))
	found: bit_set[RoomNetComputer]
	for index in 0 ..< envelope.wrapCount {
		wrap := common.envelopeV3Wrap(envelope.wraps, index)
		for &state, computer in net.computers {
			if common.envelopeV3WrapKeyID(wrap) == Config_encryptionKeyID(state.config) {
				found += {computer}
			}
		}
	}
	assert(
		card(found) == envelope.wrapCount,
		fmt.tprintf("expected %d wraps for known devices, got %v", envelope.wrapCount, found),
	)
	return found
}

// The server hands a sent envelope to computers.
roomNetPost :: proc(net: ^RoomNet, sent: RoomChainTestSent, computers: ..RoomNetComputer) {
	net.nextID += 1
	for computer in computers {
		roomChainTestDeliverEnvelope(&net.computers[computer], sent, net.nextID)
	}
}

// Text written on computer, whose chain goes to computers. The message is not delivered.
roomNetWrite :: proc(
	net: ^RoomNet,
	computer: RoomNetComputer,
	text: string,
	computers: ..RoomNetComputer,
) -> RoomChainTestSent {
	state := &net.computers[computer]
	roomChainTestSend(state, text)
	room := State_roomChainRoom(state, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	if room.distribution == .Sent {
		sent := roomChainTestLast(.KeyEnvelope)
		roomNetPost(net, sent, computer)
		net.nextID -= 1
		roomNetPost(net, sent, ..computers)
	}
	assert(len(room.queued) == 0, fmt.tprintf("expected %q sent", text))
	return roomChainTestLast(.SealedMessage)
}

roomNetDeliver :: proc(
	net: ^RoomNet,
	sent: RoomChainTestSent,
	computers: ..RoomNetComputer,
) -> int {
	net.nextID += 1
	for computer in computers {
		roomChainTestDeliverMessage(&net.computers[computer], sent, net.nextID)
	}
	return net.nextID
}

roomNetEntry :: proc(
	net: ^RoomNet,
	computer: RoomNetComputer,
	messageID: int,
) -> ^RoomMessageEntry {
	entry := roomChainTestEntry(&net.computers[computer], messageID)
	assert(entry != nil, fmt.tprintf("expected message %d on the %v", messageID, computer))
	return entry
}

roomNetExpectText :: proc(
	net: ^RoomNet,
	computer: RoomNetComputer,
	messageID: int,
	text: string,
	loc := #caller_location,
) {
	entry := roomNetEntry(net, computer, messageID)
	assert(
		entry.security.protection == .Encrypted && entry.content == text,
		fmt.tprintf("expected %q on the %v, got %v", text, computer, entry.security),
		loc,
	)
}

// A chain that was made by hand, by computer for messages of an epoch.
RoomNetChain :: struct {
	computer: RoomNetComputer,
	epoch:    int,
	id:       common.ChainID,
	key:      common.ChainKey,
}

roomNetChain :: proc(computer: RoomNetComputer, epoch := ROOM_NET_EPOCH) -> RoomNetChain {
	made, ok := common.SenderChain_create(1)
	assert(ok, "expected a chain")
	return {computer, epoch, made.chainID, made.startKey}
}

roomNetSigningKey :: proc(net: ^RoomNet, computer: RoomNetComputer) -> common.MessageSigningKey {
	key, failure := State_messageSigningKey(&net.computers[computer], ROOM_CHAIN_TEST_SERVER)
	assert(failure == "", failure)
	return key
}

roomNetDevice :: proc(
	net: ^RoomNet,
	computer: RoomNetComputer,
) -> (
	key: common.DevicePublicKeyBytes,
) {
	key, _ = Config_deviceKey(net.computers[computer].config)
	return
}

// Text at index of chain, signed by signer (by default the computer whose chain it is) or with the
// key signedAs, or an edit of the message replaces.
roomNetSeal :: proc(
	net: ^RoomNet,
	chain: RoomNetChain,
	index: u32,
	text: string,
	signer: Maybe(RoomNetComputer) = nil,
	replaces: Maybe(common.ClientMessageID) = nil,
	signedAs: Maybe(common.MessageSigningKey) = nil,
) -> RoomChainTestSent {
	userID := roomNetUserID(chain.computer)
	signingKey := signedAs.? or_else roomNetSigningKey(net, signer.? or_else chain.computer)
	messageKey, keyOK := common.deriveSenderChainMessageKey(chain.key, 0, index)
	plaintext: [common.DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, encoded := common.encodeSealedMessagePlaintext(text, nil, plaintext[:], replaces)
	assert(keyOK && encoded, "expected a key and a text to seal")
	clientMessageID: common.ClientMessageID
	assert(common.generateRandomBytes(clientMessageID[:]), "expected a random ID")
	sealed := make([]u8, common.SEALED_ROOM_MESSAGE_MAX_BYTES, context.temp_allocator)
	size, err := common.sealRoomMessage(
		{net.serverKey, ROOM_CHAIN_TEST_ROOM, userID, clientMessageID},
		{epoch = chain.epoch, chainID = chain.id, index = index},
		messageKey,
		plaintext[:length],
		signingKey,
		sealed,
	)
	assert(err == .None, fmt.tprintf("expected the message sealed, got %v", err))
	signedBy := common.MessageSigningKey_signer(signingKey)
	testNoteSigner(clientMessageID, signedBy)
	return {
		{
			kind = .SealedMessage,
			roomID = ROOM_CHAIN_TEST_ROOM,
			clientMessageID = clientMessageID,
			bytes = sealed[:size],
			signer = signedBy,
		},
		userID,
	}
}

// What an envelope of a chain says, as somebody would make it by hand. The zero value of a field is
// what an honest one has.
RoomNetEnvelope :: struct {
	signer:      Maybe(RoomNetComputer), // Another device than the chain's
	chainDevice: Maybe(common.DevicePublicKeyBytes),
	logHash:     Maybe(common.RoomLogHash),
	wrongKey:    bool,
	signedAs:    Maybe(common.MessageSigningKey),
}

// An envelope of chain for the computers to. By another account than the chain's it is a forward.
roomNetEnvelope :: proc(
	net: ^RoomNet,
	chain: RoomNetChain,
	to: bit_set[RoomNetComputer],
	made := RoomNetEnvelope{},
) -> RoomChainTestSent {
	signer := made.signer.? or_else chain.computer
	signingKey := made.signedAs.? or_else roomNetSigningKey(net, signer)
	logHash, _ := State_roomLogHashAt(
		&net.computers[.Desktop],
		ROOM_CHAIN_TEST_SERVER,
		ROOM_CHAIN_TEST_ROOM,
		chain.epoch,
	)
	binding := common.RoomKeyBinding {
		logHash        = made.logHash.? or_else logHash,
		chainDeviceKey = made.chainDevice.? or_else roomNetDevice(net, chain.computer),
	}
	if binding.logHash == {} {
		// As clients made it before protocol 55.
		binding = {}
	}
	recipients := make([dynamic]common.EnvelopeRecipient, 0, 5, context.temp_allocator)
	for computer in to {
		userID := roomNetUserID(computer)
		append(&recipients, testEnvelopeRecipient(&net.computers[computer], userID))
	}
	key := chain.key
	key[0] ~= made.wrongKey ? 1 : 0
	data := e2eeEnvelopeBufferMake(len(recipients), common.SENDER_KEY_DISTRIBUTION_SIZE)
	defer e2eeEnvelopeBufferFree(data)
	size: int
	err: common.E2EEError
	userID, chainUserID := roomNetUserID(signer), roomNetUserID(chain.computer)
	if userID == chainUserID {
		size, err = common.sealSenderKeyDistribution(
			{net.serverKey, ROOM_CHAIN_TEST_ROOM, chain.epoch, chainUserID, chain.id, binding},
			0,
			key,
			recipients[:],
			signingKey,
			data,
		)
	} else {
		fields := common.RoomKeyForwardAADFields {
			serverIdentityPublicKey = net.serverKey,
			roomID                  = ROOM_CHAIN_TEST_ROOM,
			epoch                   = chain.epoch,
			senderUserID            = chainUserID,
			chainID                 = chain.id,
			forwarderUserID         = userID,
			recipientUserID         = recipients[0].userID,
			binding                 = binding,
		}
		size, err = common.sealRoomKeyForward(fields, 0, key, recipients[:], signingKey, data)
	}
	assert(err == .None, fmt.tprintf("expected the envelope sealed, got %v", err))
	return {
		{
			kind = .KeyEnvelope,
			roomID = ROOM_CHAIN_TEST_ROOM,
			epoch = chain.epoch,
			senderUserID = userID == chainUserID ? 0 : chainUserID,
			chainID = chain.id,
			logHash = binding.logHash,
			deviceKey = binding.chainDeviceKey,
			bytes = slice.clone(data[:size], context.temp_allocator),
			signer = common.MessageSigningKey_signer(signingKey),
		},
		userID,
	}
}

// How the last envelope that computer got ended.
roomNetOutcome :: proc(net: ^RoomNet, computer: RoomNetComputer) -> RoomChainKeyOutcome {
	notes := net.computers[computer].roomChainNotes[:]
	#reverse for note in notes {
		if note.kind == .Key {
			return note.outcome
		}
	}
	assert(false, "expected an envelope")
	return .Failed
}

// chain is held on computer, as after a message has opened with it.
roomNetHold :: proc(net: ^RoomNet, computer: RoomNetComputer, chain: RoomNetChain) {
	device := roomNetDevice(net, chain.computer)
	if chain.computer != .Laptop && chain.computer != .Phone {
		device = {} // The account key
	}
	KeyStore_addRoomChain(
		&net.computers[computer].e2ee[0].store,
		{
			roomID = ROOM_CHAIN_TEST_ROOM,
			epoch = chain.epoch,
			senderUserID = roomNetUserID(chain.computer),
			chainID = chain.id,
			chainKey = chain.key,
			deviceKey = device,
		},
	)
}

// The server passes requester's question for chain on to asked, or that of another device of the
// requester's account. Returns the envelope that asked sends for it, if any.
roomNetAsk :: proc(
	net: ^RoomNet,
	asked, requester: RoomNetComputer,
	chain: RoomNetChain,
	device: Maybe(common.DevicePublicKeyBytes) = nil,
) -> (
	answer: RoomChainTestSent,
	isAnswered: bool,
) {
	before := len(roomChainTestOfKind(.KeyEnvelope))
	event := ClientTransportRuntimeEvent {
		kind           = .RoomKeyRequested,
		serverID       = ROOM_CHAIN_TEST_SERVER,
		roomID         = ROOM_CHAIN_TEST_ROOM,
		roomKeyEpoch   = chain.epoch,
		roomKeyChainID = chain.id,
		roomKeyDevice  = device.? or_else roomNetDevice(net, requester),
		peerUserID     = roomNetUserID(requester),
		senderID       = roomNetUserID(chain.computer),
	}
	roomChainTestApply(&net.computers[asked], &event)
	sent := roomChainTestOfKind(.KeyEnvelope)
	assert(len(sent) <= before + 1, "expected at most one envelope")
	if len(sent) == before {
		return
	}
	return sent[before], true
}
