package client

import "../common"
import "core:fmt"
import "core:testing"

// Encrypted rooms between accounts with several computers (#86 MD4, protocol 55, room_devices.odin,
// room_chains.odin; docs/plan/2026-12-24-multi-device.md 8.2): who gets a room's keys, whose
// messages count, and what an envelope has to name. The room is in room_net_test.odin. Removed
// devices and the member log are in room_removals_test.odin.

@(private = "file")
SERVER :: ROOM_CHAIN_TEST_SERVER
@(private = "file")
ROOM :: ROOM_CHAIN_TEST_ROOM
@(private = "file")
ALL :: bit_set[RoomNetComputer]{.Desktop, .Laptop, .Tower, .Phone, .Carol}

// Every computer writes on a chain of its own, and every other one reads it, also the author's.
@(test)
testRoomIsReadOnEveryComputer :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	logHash, _ := State_roomLogHashAt(&net.computers[.Carol], SERVER, ROOM, ROOM_NET_EPOCH)
	chains: [RoomNetComputer]common.ChainID
	for writer in RoomNetComputer {
		roomNetForget(&net)
		text := fmt.tprintf("from the %v", writer)
		others := ALL - {writer}
		readers := make([dynamic]RoomNetComputer, context.temp_allocator)
		for reader in others {
			append(&readers, reader)
		}
		message := roomNetWrite(&net, writer, text, ..readers[:])
		envelopes := roomChainTestOfKind(.KeyEnvelope)
		assert(len(envelopes) == 1, fmt.tprintf("expected one envelope, got %d", len(envelopes)))
		envelope := envelopes[0].request
		wraps := roomNetWraps(&net, envelopes[0])
		assert(
			wraps == ALL &&
			envelope.epoch == ROOM_NET_EPOCH &&
			envelope.logHash == logHash &&
			envelope.deviceKey == roomNetDevice(&net, writer),
			fmt.tprintf("%s: expected it for everybody, with the log and the device", text),
		)
		chains[writer] = envelope.chainID
		id := roomNetDeliver(&net, message, .Desktop, .Laptop, .Tower, .Phone, .Carol)
		for reader in ALL {
			roomNetExpectText(&net, reader, id, text)
			entry := roomNetEntry(&net, reader, id)
			isOwn := roomNetUserID(reader) == roomNetUserID(writer)
			assert(
				entry.isOwn == isOwn && entry.security.device == {},
				fmt.tprintf("%s on the %v: expected it unmarked", text, reader),
			)
		}
		// Whoever has the key keeps it as the writer's.
		for reader in others {
			outcome := roomNetOutcome(&net, reader)
			assert(outcome == .Stored, fmt.tprintf("the %v: got %v", reader, outcome))
		}
	}
	for chain, writer in chains {
		for other, otherWriter in chains {
			assert(writer == otherWriter || chain != other, "expected a chain for each computer")
		}
	}
}

// A message and an edit count only when the member log had their device at their epoch.
@(test)
testRoomMessagesNeedTheirDeviceInTheLog :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	tower := &net.computers[.Tower]
	tower.selected_server_id = SERVER
	tower.selected_channel_id = ROOM
	// Version 6 removes the laptop.
	roomNetRemoveLaptop(&net)
	roomNetAppend(&net, .SetDevices, net.alice, net.aliceList)
	NOT_YET :: ROOM_NET_LAPTOP_EPOCH - 1
	GONE :: ROOM_NET_EPOCH + 1
	for test in ([]struct {
			computer: RoomNetComputer,
			epoch:    int,
			isShown:  bool,
		} {
			{.Laptop, NOT_YET, false},
			{.Laptop, ROOM_NET_LAPTOP_EPOCH, true},
			{.Laptop, ROOM_NET_EPOCH, true},
			{.Laptop, GONE, false},
			{.Desktop, NOT_YET, true},
			{.Desktop, GONE, true},
		}) {
		what := fmt.tprintf("the %v at %d", test.computer, test.epoch)
		// Nor is a key taken for such a device.
		envelope := roomNetEnvelope(&net, roomNetChain(test.computer, test.epoch), {.Tower})
		roomNetPost(&net, envelope, .Tower)
		outcome := roomNetOutcome(&net, .Tower)
		assert(
			outcome == (test.isShown ? RoomChainKeyOutcome.Unchecked : .NotMember),
			fmt.tprintf("%s: got %v for a key", what, outcome),
		)
		// The key is there, however it came.
		chain := roomNetChain(test.computer, test.epoch)
		store := &tower.e2ee[0].store
		held := KeyStoreRoomChain {
			roomID       = ROOM,
			epoch        = test.epoch,
			senderUserID = ROOM_CHAIN_TEST_ALICE,
			chainID      = chain.id,
			chainKey     = chain.key,
			deviceKey    = test.computer == .Laptop ? net.laptop.key : {},
		}
		KeyStore_addRoomChain(store, held)
		message := roomNetSeal(&net, chain, 0, "hello")
		id := roomNetDeliver(&net, message, .Tower)
		entry := roomNetEntry(&net, .Tower, id)
		isInView := false
		for line in buildRoomView(tower).lines {
			isInView ||= line.messageID == id
		}
		if !test.isShown {
			assert(
				entry.security.protection == .Hidden &&
				entry.security.failure == .NotInLog &&
				entry.content == "" &&
				!isInView,
				fmt.tprintf("%s: expected it not shown, got %v", what, entry.security),
			)
			continue
		}
		roomNetExpectText(&net, .Tower, id, "hello")
		expected := MessageDeviceState.Current
		if test.computer == .Laptop {
			expected = .Removed
		}
		assert(
			isInView && entry.security.device.state == expected,
			fmt.tprintf("%s: expected %v, got %v", what, expected, entry.security.device),
		)

		// An edit of a message of the same account, on the same chain or a later one.
		original := message.request.clientMessageID
		for edited, index in ([]struct {
				epoch:   int,
				counts:  bool,
			}{{NOT_YET, test.computer == .Desktop}, {GONE, test.computer == .Desktop}}) {
			editChain := roomNetChain(test.computer, edited.epoch)
			held.epoch, held.chainID = edited.epoch, editChain.id
			held.chainKey = editChain.key
			KeyStore_addRoomChain(store, held)
			edit := roomNetSeal(&net, editChain, 0, "changed", nil, original)
			edit.request.messageID = id
			roomChainTestDeliverEdit(tower, edit, index + 1)
			entry = roomNetEntry(&net, .Tower, id)
			if edited.counts {
				assert(
					entry.edit.status == .Verified && entry.edit.failure == .None,
					fmt.tprintf("%s: expected the edit, got %v", what, entry.edit.failure),
				)
			} else {
				assert(
					entry.edit.failure == .NotInLog,
					fmt.tprintf("%s: expected no edit, got %v", what, entry.edit.failure),
				)
			}
		}
	}
}

// A message belongs to the chain of the device that signed it (D42).
@(test)
testRoomMessagesBelongToTheirDevicesChain :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net, .Full)
	defer roomNetEnd(&net)
	// Once a message has opened, nobody else writes on the chain: not another device of the same
	// account, which has the key.
	chain := roomNetChain(.Laptop)
	roomNetPost(&net, roomNetEnvelope(&net, chain, ALL), .Tower)
	assert(roomNetOutcome(&net, .Tower) == .Unchecked, "expected the key kept for a message")
	first := roomNetDeliver(&net, roomNetSeal(&net, chain, 0, "mine"), .Tower)
	roomNetExpectText(&net, .Tower, first, "mine")
	assert(roomNetOutcome(&net, .Tower) == .Stored, "expected the key kept for good")
	other := roomNetDeliver(&net, roomNetSeal(&net, chain, 1, "not mine", .Desktop), .Tower)
	entry := roomNetEntry(&net, .Tower, other)
	assert(
		entry.security.protection == .Hidden &&
		entry.security.sealedError == .BadSignature &&
		len(roomChainTestOfKind(.RejectEnvelope)) == 0,
		fmt.tprintf("expected it hidden like a bad signature, got %v", entry.security),
	)
	original := roomNetEntry(&net, .Tower, first).clientMessageId
	edit := roomNetSeal(&net, chain, 2, "not mine either", .Desktop, original)
	edit.request.messageID = first
	roomChainTestDeliverEdit(&net.computers[.Tower], edit, 1)
	entry = roomNetEntry(&net, .Tower, first)
	assert(
		entry.edit.failure == .Signature && entry.content == "mine",
		fmt.tprintf("expected the edit refused, got %v", entry.edit.failure),
	)
}

// An envelope that names another device than the message's is dropped and rejected, and never costs
// the message (#78's bounds hold for it): a good copy opens it.
@(test)
testRoomEnvelopesThatNameAnotherDevice :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net, .Full)
	defer roomNetEnd(&net)
	tower := &net.computers[.Tower]
	now: i64 = 1_000_000
	tower.roomChainNowOverrideMS = now
	chain := roomNetChain(.Laptop)
	id := roomNetDeliver(&net, roomNetSeal(&net, chain, 0, "still here"), .Tower)
	answerFetch :: proc(state: ^State) {
		page := ClientTransportRuntimeEvent {
			kind     = .RoomKeysReceived,
			serverID = SERVER,
			roomID   = ROOM,
		}
		roomChainTestApply(state, &page)
	}
	answerFetch(tower)
	assert(len(roomChainTestOfKind(.RequestKey)) == 1, "expected the chain asked for")

	// Carol passes it on under the desktop's name, or alice's own desktop does, again and again.
	COPIES :: ROOM_CHAIN_REJECTS_MAX + 3
	for copy in 0 ..< COPIES {
		by := RoomNetComputer.Carol
		if copy % 2 == 1 {
			by = .Desktop
		}
		made := RoomNetEnvelope {
			signer      = by,
			chainDevice = roomNetDevice(&net, .Desktop),
		}
		roomNetPost(&net, roomNetEnvelope(&net, chain, {.Tower}, made), .Tower)
		entry := roomNetEntry(&net, .Tower, id)
		assert(
			entry.security.protection == .Pending && entry.security.wait == .Key,
			fmt.tprintf("copy %d: expected the message to wait, got %v", copy, entry.security),
		)
		rejects := len(roomChainTestOfKind(.RejectEnvelope))
		assert(
			rejects == min(copy + 1, ROOM_CHAIN_REJECTS_MAX),
			fmt.tprintf("copy %d: got %d rejects", copy, rejects),
		)
	}
	// It is asked for three more times, after a growing pause, although bad copies go on coming.
	for delay, step in ROOM_CHAIN_RETRY_DELAYS_MS {
		State_roomChainsTick(tower)
		assert(len(roomChainTestOfKind(.RequestKey)) == step + 1, "expected a pause")
		now += delay
		tower.roomChainNowOverrideMS = now
		State_roomChainsTick(tower)
		answerFetch(tower)
		assert(len(roomChainTestOfKind(.RequestKey)) == step + 2, "expected it asked for again")
		made := RoomNetEnvelope{signer = .Carol, chainDevice = roomNetDevice(&net, .Desktop)}
		roomNetPost(&net, roomNetEnvelope(&net, chain, {.Tower}, made), .Tower)
	}
	now += 1_000_000
	tower.roomChainNowOverrideMS = now
	State_roomChainsTick(tower)
	assert(len(roomChainTestOfKind(.RequestKey)) == 4, "expected an end of it")

	line: TranscriptLine
	tower.selected_server_id = SERVER
	tower.selected_channel_id = ROOM
	for item in buildRoomView(tower).lines {
		if item.messageID == id {
			line = item
		}
	}
	assert(
		line.content == "Waiting for this message's key from alice",
		fmt.tprintf("expected the waiting line, got %q", line.content),
	)
	// An honest copy by anybody still opens it.
	roomNetPost(&net, roomNetEnvelope(&net, chain, {.Tower}, {signer = .Carol}), .Tower)
	roomNetExpectText(&net, .Tower, id, "still here")
}

// A computer takes only its own signature for granted. A key from another one of its account, or
// for that one's messages, proves itself with a message like everybody else's, so that a wrong one
// does not stand in the way of the right one.
@(test)
testRoomKeysOfTheOwnAccountAreChecked :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	for author in ([]RoomNetComputer{.Desktop, .Laptop}) {
		for signer in ([]RoomNetComputer{.Desktop, .Laptop}) {
			chain := roomNetChain(author)
			isOwn := author == .Desktop && signer == .Desktop
			if !isOwn {
				wrong := RoomNetEnvelope{signer = signer, wrongKey = true}
				roomNetPost(&net, roomNetEnvelope(&net, chain, {.Desktop}, wrong), .Desktop)
			}
			good := roomNetEnvelope(&net, chain, {.Desktop}, {signer = signer})
			what := fmt.tprintf("a key for the %v by the %v", author, signer)
			id: int
			if isOwn {
				roomNetPost(&net, good, .Desktop)
				outcome := roomNetOutcome(&net, .Desktop)
				assert(outcome == .Stored, fmt.tprintf("%s: got %v", what, outcome))
				id = roomNetDeliver(&net, roomNetSeal(&net, chain, 0, what), .Desktop)
			} else {
				outcome := roomNetOutcome(&net, .Desktop)
				assert(outcome == .Unchecked, fmt.tprintf("%s: got %v", what, outcome))
				id = roomNetDeliver(&net, roomNetSeal(&net, chain, 0, what), .Desktop)
				entry := roomNetEntry(&net, .Desktop, id)
				assert(entry.security.protection == .Pending, "expected the wrong key dropped")
				roomNetPost(&net, good, .Desktop)
			}
			roomNetExpectText(&net, .Desktop, id, what)
		}
	}
}

// A key envelope names the member log's entry of its epoch (D35). Another one means different
// logs, if a device says so that may.
@(test)
testRoomEnvelopesNameTheLog :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	other := common.RoomLogHash{0 = 1}
	statusOf :: proc(net: ^RoomNet, computer: RoomNetComputer) -> RoomLogStatus {
		return State_findRoomLog(&net.computers[computer], SERVER, ROOM).status
	}

	// Without one, as before protocol 55, in an epoch in which clients name it.
	chain := roomNetChain(.Desktop)
	unnamed := roomNetEnvelope(&net, chain, ALL, {logHash = common.RoomLogHash{}})
	roomNetPost(&net, unnamed, .Tower)
	assert(
		roomNetOutcome(&net, .Tower) == .Failed &&
		len(roomChainTestOfKind(.RejectEnvelope)) == 1 &&
		statusOf(&net, .Tower) == .Verified,
		"expected an unnamed envelope refused",
	)
	// Before the first entry that knows devices there is nothing to miss.
	old := roomNetChain(.Desktop, ROOM_NET_LAPTOP_EPOCH - 1)
	roomNetPost(&net, roomNetEnvelope(&net, old, ALL, {logHash = common.RoomLogHash{}}), .Tower)
	assert(roomNetOutcome(&net, .Tower) == .Unchecked, "expected an old envelope taken")

	// By a device that is in good standing, the room fails for whoever has another log. An envelope
	// without a wrap for the reader says it as well.
	for to, index in ([]bit_set[RoomNetComputer]{ALL, {.Desktop}}) {
		reader := index == 0 ? RoomNetComputer.Tower : .Phone
		differs := roomNetEnvelope(&net, roomNetChain(.Laptop), to, {logHash = other})
		roomNetPost(&net, differs, reader)
		log := State_findRoomLog(&net.computers[reader], SERVER, ROOM)
		assert(
			log.status == .Failed && log.failure == .Fork && log.failedVersion == ROOM_NET_EPOCH,
			fmt.tprintf("the %v: expected the room failed, got %v", reader, log.status),
		)
	}

	// Carol knows the laptop as removed: it can sign what it likes, and only that envelope goes.
	roomNetForget(&net)
	differs := roomNetEnvelope(&net, roomNetChain(.Laptop), ALL, {logHash = other})
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Carol)
	roomNetPost(&net, differs, .Carol)
	assert(
		roomNetOutcome(&net, .Carol) == .Failed &&
		statusOf(&net, .Carol) == .Verified &&
		len(roomChainTestOfKind(.RejectEnvelope)) == 1,
		"expected a removed device's envelope refused and the room as it was",
	)
}

// An envelope by a device, or naming a list, that the reader has not heard of waits for the lists.
// Then it is judged like any other.
@(test)
testRoomEnvelopesWaitForDeviceLists :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	carol, tower := &net.computers[.Carol], &net.computers[.Tower]
	// Alice's tablet is new. Its bundle and list are on the server, and the log is behind.
	tablet := TestDeviceAccount_add(&net.alice, 1_700)
	withTablet := TestDeviceAccount_list(net.alice, 1_700)
	accountKey := TestDeviceAccount_key(net.alice)
	names := testListNames(withTablet)
	tabletKey := common.MessageSigningKey{tablet.privateKey, accountKey, names}
	desktopKey := roomNetSigningKey(&net, .Desktop)
	desktopKey.lists = names

	// It seals the laptop's chain again, and the desktop its own, both after the new list.
	laptopChain, desktopChain := roomNetChain(.Laptop), roomNetChain(.Desktop)
	byTablet := roomNetEnvelope(&net, laptopChain, ALL, {signedAs = tabletKey})
	byDesktop := roomNetEnvelope(&net, desktopChain, ALL, {signedAs = desktopKey})
	differs := roomNetEnvelope(
		&net,
		roomNetChain(.Desktop),
		ALL,
		{signedAs = desktopKey, logHash = common.RoomLogHash{0 = 1}},
	)
	roomNetPost(&net, byTablet, .Carol)
	assert(roomNetOutcome(&net, .Carol) == .Pending, "expected it to wait for the device")
	// Whose device it is, is known: its key can be used at once, but nothing is sealed to alice.
	roomNetPost(&net, byDesktop, .Carol)
	assert(roomNetOutcome(&net, .Carol) == .Unchecked, "expected the known device's key taken")
	assert(
		!State_e2eePeerKeyInfo(carol, SERVER, ROOM_CHAIN_TEST_ALICE).canEncrypt,
		"expected nothing sealed to alice before her list is here",
	)
	roomNetPost(&net, differs, .Tower)
	room := State_findRoomLog(tower, SERVER, ROOM)
	assert(
		roomNetOutcome(&net, .Tower) == .Pending && room.status == .Verified,
		"expected no verdict about the log before the list is here",
	)
	id := roomNetDeliver(&net, roomNetSeal(&net, laptopChain, 0, "from the laptop"), .Carol)
	assert(
		roomNetEntry(&net, .Carol, id).security.wait == .Key,
		"expected the message to wait for its key",
	)

	net.aliceList = withTablet
	for state in ([]^State{carol, tower}) {
		roomNetKeys(&net, state)
	}
	roomNetExpectText(&net, .Carol, id, "from the laptop")
	room = State_findRoomLog(tower, SERVER, ROOM)
	assert(
		room.status == .Failed && room.failure == .Fork,
		fmt.tprintf("expected the room failed now, got %v", room.status),
	)
}
