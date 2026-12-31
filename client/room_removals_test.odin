package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Encrypted rooms between accounts with several computers (#86 MD4, protocol 55), continued from
// room_devices_test.odin: which devices get a key that they ask for, what happens when a device is
// removed (docs/plan/2026-12-24-multi-device.md 8.1 and 8.2), sealing on a thread
// (key_sealing.odin), and the member log's entries by computers with a key of their own
// (room_log.odin).

@(private = "file")
SERVER :: ROOM_CHAIN_TEST_SERVER
@(private = "file")
ROOM :: ROOM_CHAIN_TEST_ROOM
@(private = "file")
ALICE :: ROOM_CHAIN_TEST_ALICE
@(private = "file")
BOB :: ROOM_CHAIN_TEST_BOB
@(private = "file")
CAROL :: ROOM_CHAIN_TEST_CAROL
@(private = "file")
Computers :: bit_set[RoomNetComputer]
@(private = "file")
ALL :: Computers{.Desktop, .Laptop, .Tower, .Phone, .Carol}

// The room's sending chain on computer.
@(private = "file")
roomOf :: proc(net: ^RoomNet, computer: RoomNetComputer) -> ^RoomChainRoom {
	return State_roomChainRoom(&net.computers[computer], SERVER, ROOM)
}

// A key goes to the device that asks and to no other, and only to one that may have it.
@(test)
testRoomKeysForTheDeviceThatAsks :: proc(t: ^testing.T) {
	Question :: struct {
		what:      string,
		asked:     RoomNetComputer,
		requester: RoomNetComputer,
		author:    RoomNetComputer,
		epoch:     int,
		isAnswered: bool,
	}
	roomChainTestBegin(t)
	for history in common.RoomLogHistoryVisibility {
		net: RoomNet
		roomNetMake(&net, history)
		defer roomNetEnd(&net)
		isFull := history == .Full
		BEFORE_LAPTOP :: ROOM_NET_LAPTOP_EPOCH - 1
		// Bob's phone is in the log from version 5 on, alice's laptop from 4 on.
		for question in ([]Question {
				{"the author", .Laptop, .Phone, .Laptop, ROOM_NET_EPOCH, true},
				{"its account's other device", .Desktop, .Phone, .Laptop, ROOM_NET_EPOCH, true},
				{"another member", .Carol, .Phone, .Laptop, ROOM_NET_EPOCH, isFull},
				{"from before the phone", .Laptop, .Phone, .Laptop, 4, isFull},
				{"from before the phone, the tower", .Laptop, .Tower, .Laptop, 4, true},
				{"the own account", .Desktop, .Laptop, .Desktop, BEFORE_LAPTOP, true},
				{"the own account, other's chain", .Desktop, .Laptop, .Tower, 5, isFull},
				{"itself", .Desktop, .Desktop, .Desktop, ROOM_NET_EPOCH, false},
			}) {
			roomNetForget(&net)
			chain := roomNetChain(question.author, question.epoch)
			roomNetHold(&net, question.asked, chain)
			answer, isAnswered := roomNetAsk(&net, question.asked, question.requester, chain)
			what := fmt.tprintf("%v, %s", history, question.what)
			assert(isAnswered == question.isAnswered, fmt.tprintf("%s: got %v", what, isAnswered))
			if !isAnswered {
				continue
			}
			wraps := roomNetWraps(&net, answer)
			assert(
				wraps == {question.requester} &&
				answer.request.deviceKey == roomNetDevice(&net, question.author),
				fmt.tprintf("%s: expected it for one, by the author's device, got %v", what, wraps),
			)
			// It opens there, for a message of the author's device.
			roomNetPost(&net, answer, question.requester)
			message := roomNetSeal(&net, chain, 0, "asked for")
			id := roomNetDeliver(&net, message, question.requester)
			roomNetExpectText(&net, question.requester, id, "asked for")
			// The same question a moment later is the same answer on its way.
			_, isAnswered = roomNetAsk(&net, question.asked, question.requester, chain)
			assert(!isAnswered, fmt.tprintf("%s: expected one answer", what))
		}

		// Never to a device that the log does not show, although alice's lists have it.
		roomNetForget(&net)
		tablet := TestDeviceAccount_add(&net.alice, 1_600)
		net.aliceList = TestDeviceAccount_list(net.alice, 1_600)
		tablets := roomNetComputer(&net, .Desktop, tablet)
		defer State_deinit(&tablets)
		for asked in ([]RoomNetComputer{.Tower, .Desktop}) {
			state := &net.computers[asked]
			bundles := make([dynamic]common.UserKeyBundle, context.temp_allocator)
			append(&bundles, ..roomNetBundles(&net, ALICE))
			append(
				&bundles,
				roomChainTestDeviceBundle(&tablets, net.serverKey, ALICE, net.aliceList),
			)
			roomChainTestAnswer(state, ALICE, bundles[:], net.aliceList)
			pin, _ := KeyStore_pin(&state.e2ee[0].store, ALICE)
			assert(KeyPin_usableBundle(pin, tablet.key) != nil, "expected the tablet's key here")
			chain := roomNetChain(asked)
			roomNetHold(&net, asked, chain)
			_, isAnswered := roomNetAsk(&net, asked, .Desktop, chain, tablet.key)
			assert(!isAnswered, "expected nothing for a device that the log does not show")
			_, isAnswered = roomNetAsk(&net, asked, .Laptop, chain)
			assert(isAnswered, "expected the laptop to get it")
		}

		// Never to a device that is known as removed. The log does not say so yet.
		roomNetForget(&net)
		roomNetRemoveLaptop(&net)
		roomNetLearn(&net, .Tower, .Desktop)
		for asked in ([]RoomNetComputer{.Tower, .Desktop}) {
			// Nor is the question kept, or anything asked for because of it, although alice's
			// other bundles count for nothing until they are signed again.
			chain := roomNetChain(asked)
			roomNetHold(&net, asked, chain)
			roomNetForget(&net)
			_, isAnswered := roomNetAsk(&net, asked, .Laptop, chain)
			assert(
				!isAnswered &&
				len(roomOf(&net, asked).pendingAnswers) == 0 &&
				len(roomChainTestFetched) == 0,
				"expected a removed device's question dropped",
			)
			roomNetKeys(&net, &net.computers[asked])
			for epoch in ([]int{ROOM_NET_LAPTOP_EPOCH, ROOM_NET_EPOCH}) {
				chain := roomNetChain(asked, epoch)
				roomNetHold(&net, asked, chain)
				_, isAnswered := roomNetAsk(&net, asked, .Laptop, chain)
				assert(!isAnswered, "expected nothing for a removed device")
			}
		}
		chain := roomNetChain(.Tower)
		roomNetHold(&net, .Tower, chain)
		_, isAnswered := roomNetAsk(&net, .Tower, .Desktop, chain)
		assert(isAnswered, "expected alice's other device to get it")
	}
}

// A new device asks as soon as the server's log has it, and once. Whoever has the log only up to
// the entry before keeps the question and answers with that entry, if the device may have the key
// then; one that nothing more can allow is refused at once. The entry can also be about something
// else.
@(test)
testRoomKeyRequestsWaitForTheLog :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	Question :: struct {
		asked, author: RoomNetComputer,
		inFull:        bool, // Only a Full history room gives it out
	}
	questions := []Question {
		{.Desktop, .Desktop, false}, // The own account's other device
		{.Tower, .Tower, true}, // From before the tablet was there
		{.Carol, .Tower, true},
	}
	for history in common.RoomLogHistoryVisibility {
		for isAdded in ([]bool{true, false}) {
			net: RoomNet
			roomNetMake(&net, history)
			defer roomNetEnd(&net)
			tablet := TestDeviceAccount_add(&net.alice, 1_600)
			net.aliceList = TestDeviceAccount_list(net.alice, 1_600)
			tablets := roomNetComputer(&net, .Desktop, tablet)
			defer State_deinit(&tablets)
			bundles := make([dynamic]common.UserKeyBundle, context.temp_allocator)
			append(&bundles, ..roomNetBundles(&net, ALICE))
			append(
				&bundles,
				roomChainTestDeviceBundle(&tablets, net.serverKey, ALICE, net.aliceList),
			)
			roomHistory := common.RoomHistoryVisibility.FromJoin
			if history == .Full {
				roomHistory = .Full
			}
			for question in questions {
				state := &net.computers[question.asked]
				roomChainTestAnswer(state, ALICE, bundles[:], net.aliceList)
				// The server says that there is one more entry.
				roomChainTestListRoom(state, ROOM_NET_EPOCH + 1, roomHistory)
				chain := roomNetChain(question.author)
				roomNetHold(&net, question.asked, chain)
				roomNetForget(&net)
				_, isAnswered := roomNetAsk(&net, question.asked, .Desktop, chain, tablet.key)
				mayCome := history == .Full || !question.inFull
				what := fmt.tprintf("%v, %v", history, question)
				assert(
					!isAnswered && len(roomOf(&net, question.asked).pendingAnswers) == int(mayCome),
					fmt.tprintf("%s: expected the question kept: %v", what, mayCome),
				)

				entry := roomChainTestServerEntry(state, .SetDevices, net.alice, net.aliceList)
				if !isAdded {
					entry = roomChainTestServerEntry(state, .Remove, net.carol)
				}
				if question.asked != .Carol || isAdded {
					roomChainTestAppend(entry, isAdded ? net.aliceList : nil, state)
				}
				sent := roomChainTestOfKind(.KeyEnvelope)
				assert(
					len(sent) == int(mayCome && isAdded),
					fmt.tprintf("%s: got %d answers", what, len(sent)),
				)
				if len(sent) == 0 {
					continue
				}
				envelope, err := common.checkEnvelopeV3Structure(sent[0].request.bytes)
				assert(
					err == .None &&
					envelope.wrapCount == 1 &&
					common.envelopeV3WrapKeyID(common.envelopeV3Wrap(envelope.wraps, 0)) ==
						Config_encryptionKeyID(tablets.config) &&
					len(roomOf(&net, question.asked).pendingAnswers) == 0,
					fmt.tprintf("%s: expected it for the tablet only", what),
				)
			}
		}
	}
}

// Full history: whoever lets somebody in sends each older chain in one envelope for all the
// newcomer's devices, and the devices need not ask for it as well.
@(test)
testRoomHistoryForANewcomersDevices :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net, .Full)
	defer roomNetEnd(&net)
	chain := roomNetChain(.Laptop, ROOM_NET_LAPTOP_EPOCH)
	roomNetHold(&net, .Carol, chain)
	State_roomChainsForwardHistory(&net.computers[.Carol], SERVER, ROOM, BOB, ROOM_NET_EPOCH)
	roomChainTestEndFrame(&net.computers[.Carol])
	sent := roomChainTestOfKind(.KeyEnvelope)
	assert(len(sent) == 1, fmt.tprintf("expected one envelope, got %d", len(sent)))
	wraps := roomNetWraps(&net, sent[0])
	assert(
		wraps == {.Tower, .Phone} && sent[0].request.deviceKey == net.laptop.key,
		fmt.tprintf("expected both of bob's devices, got %v", wraps),
	)
	for requester in ([]RoomNetComputer{.Tower, .Phone}) {
		_, isAnswered := roomNetAsk(&net, .Carol, requester, chain)
		assert(!isAnswered, "expected the envelope to count for each of them")
	}
	message := roomNetSeal(&net, chain, 0, "older")
	for reader in ([]RoomNetComputer{.Tower, .Phone}) {
		roomNetPost(&net, sent[0], reader)
		roomNetExpectText(&net, reader, roomNetDeliver(&net, message, reader), "older")
	}
}

// The same while the room waits for the log to show a removal (D34): nothing goes out, and nothing
// is lost, however many chains there are (#79).
@(test)
testRoomHistoryWaitsForARemoval :: proc(t: ^testing.T) {
	COUNT :: ROOM_CHAIN_PENDING_ANSWERS_MAX + 2 * ROOM_CHAIN_FORWARDS_PER_FRAME
	net: RoomNet
	roomNetBegin(t, &net, .Full)
	defer roomNetEnd(&net)
	tower := &net.computers[.Tower]
	for _ in 0 ..< COUNT {
		roomNetHold(&net, .Tower, roomNetChain(.Tower, ROOM_NET_LAPTOP_EPOCH))
	}
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Tower)
	roomNetKeys(&net, tower)
	list := net.aliceList
	// An entry about something else.
	roomNetAppend(&net, .Remove, net.carol)
	assert(State_roomLogWaitsForRemoval(tower, SERVER, ROOM) == ALICE, "expected a wait")
	roomNetForget(&net)
	State_roomChainsForwardHistory(tower, SERVER, ROOM, ALICE, ROOM_NET_EPOCH)
	for _ in 0 ..< COUNT {
		roomChainTestEndFrame(tower)
	}
	room := roomOf(&net, .Tower)
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 0 &&
		len(room.pendingAnswers) == 0 &&
		State_roomChainsNextWaitMS(tower) == -1,
		"expected everything to stay where it is",
	)
	roomNetAppend(&net, .SetDevices, net.alice, list)
	for _ in 0 ..< COUNT {
		roomChainTestEndFrame(tower)
	}
	sent := len(roomChainTestOfKind(.KeyEnvelope))
	assert(sent == COUNT, fmt.tprintf("expected %d chains, got %d", COUNT, sent))
}

// The same on a computer that the log does not have yet, as when a copy of a profile has just
// become a device of its own: the server would take nothing from it.
@(test)
testRoomHistoryWaitsForTheOwnDevice :: proc(t: ^testing.T) {
	COUNT :: ROOM_CHAIN_FORWARDS_PER_FRAME + 1
	net: RoomNet
	roomNetBegin(t, &net, .Full)
	defer roomNetEnd(&net)
	listed := net.aliceList
	tablet := TestDeviceAccount_add(&net.alice, 1_600)
	net.aliceList = TestDeviceAccount_list(net.alice, 1_600)
	tablets := roomNetComputer(&net, .Desktop, tablet)
	defer State_deinit(&tablets)
	bundles := make([dynamic]common.UserKeyBundle, context.temp_allocator)
	append(&bundles, ..roomNetBundles(&net, ALICE))
	append(&bundles, roomChainTestDeviceBundle(&tablets, net.serverKey, ALICE, net.aliceList))
	roomChainTestAnswer(&tablets, ALICE, bundles[:], listed, net.aliceList)
	roomChainTestAnswer(&tablets, BOB, roomNetBundles(&net, BOB), net.bobList)
	roomChainTestPin(&tablets, roomChainTestBundle(&net.computers[.Carol], CAROL))
	base := len(net.log) - 2
	roomChainTestListRoom(&tablets, base, .Full)
	roomChainTestDeliverLog(&tablets, 0, base, ..net.log[:base])
	roomChainTestAppend(net.log[base], listed, &tablets)
	roomChainTestAppend(net.log[base + 1], net.bobList, &tablets)
	for _ in 0 ..< COUNT {
		chain := roomNetChain(.Tower, ROOM_NET_LAPTOP_EPOCH)
		KeyStore_addRoomChain(
			&tablets.e2ee[0].store,
			{
				roomID = ROOM,
				epoch = chain.epoch,
				senderUserID = BOB,
				chainID = chain.id,
				chainKey = chain.key,
			},
		)
	}
	roomNetForget(&net)
	State_roomChainsForwardHistory(&tablets, SERVER, ROOM, CAROL, ROOM_NET_EPOCH)
	for _ in 0 ..< COUNT {
		roomChainTestEndFrame(&tablets)
	}
	assert(
		len(roomChainTestOfKind(.KeyEnvelope)) == 0 &&
		State_roomChainsNextWaitMS(&tablets) == -1,
		"expected everything to stay where it is",
	)

	entry := roomChainTestServerEntry(&tablets, .SetDevices, net.alice, net.aliceList)
	roomChainTestAppend(entry, net.aliceList, &tablets)
	for _ in 0 ..< COUNT {
		roomChainTestEndFrame(&tablets)
	}
	sent := len(roomChainTestOfKind(.KeyEnvelope))
	assert(sent == COUNT, fmt.tprintf("expected %d chains, got %d", COUNT, sent))
}

// Whoever hears that a member removed a device starts a new chain with the next message, without a
// wrap for it, at the same version of the log. Everybody else goes on as before.
@(test)
testRoomRemovalStartsANewChain :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	tower := &net.computers[.Tower]
	roomNetWrite(&net, .Tower, "before", .Desktop, .Laptop, .Phone, .Carol)
	first := roomOf(&net, .Tower).sending.chainID
	roomNetWrite(&net, .Carol, "before")
	carols := roomOf(&net, .Carol).sending.chainID
	roomNetForget(&net)

	// The bundle of alice's desktop was signed before the removal and counts for nothing now
	// (design 10.5), so the message waits for the new one.
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Tower)
	roomChainTestSend(tower, "after")
	room := roomOf(&net, .Tower)
	assert(
		len(room.queued) == 1 &&
		len(roomChainTestOfKind(.KeyEnvelope)) == 0 &&
		len(roomChainTestFetched) > 0 &&
		roomChainTestFetched[0] == ALICE,
		"expected the message to wait for alice's keys",
	)
	roomNetKeys(&net, tower)
	envelopes := roomChainTestOfKind(.KeyEnvelope)
	assert(len(envelopes) == 1, "expected a new chain")
	wraps := roomNetWraps(&net, envelopes[0])
	assert(
		wraps == ALL - {.Laptop} &&
		envelopes[0].request.chainID != first &&
		envelopes[0].request.epoch == ROOM_NET_EPOCH,
		fmt.tprintf("expected it for everybody but the laptop, got %v", wraps),
	)
	roomNetPost(&net, envelopes[0], .Tower, .Desktop)
	id := roomNetDeliver(&net, roomChainTestLast(.SealedMessage), .Desktop)
	roomNetExpectText(&net, .Desktop, id, "after")

	// Alice's desktop does the same after its own list, and so does what was written before the
	// removal was heard of but not sent.
	roomNetForget(&net)
	roomNetLearn(&net, .Desktop)
	roomNetKeys(&net, &net.computers[.Desktop])
	roomNetWrite(&net, .Desktop, "mine", .Tower)
	wraps = roomNetWraps(&net, roomChainTestLast(.KeyEnvelope))
	assert(wraps == ALL - {.Laptop}, fmt.tprintf("expected no wrap for it, got %v", wraps))

	// Carol has not heard of it and stays on her chain.
	roomNetForget(&net)
	roomNetWrite(&net, .Carol, "next")
	assert(
		roomOf(&net, .Carol).sending.chainID == carols &&
		len(roomChainTestOfKind(.KeyEnvelope)) == 0,
		"expected carol's chain to go on",
	)
}

// Once the log has gone on without the removal, whoever knows of it writes nothing and gives no
// key out until the log shows it (D34). After a while the room says why.
@(test)
testRoomWaitsForTheLogToShowARemoval :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	tower, desktop := &net.computers[.Tower], &net.computers[.Desktop]
	now: i64 = 1_000_000
	for state in ([]^State{tower, desktop}) {
		state.e2eeNowOverrideMS = now
		state.selected_server_id = SERVER
		state.selected_channel_id = ROOM
	}
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Tower, .Desktop)
	for state in ([]^State{tower, desktop}) {
		roomNetKeys(&net, state)
		assert(State_roomLogWaitsForRemoval(state, SERVER, ROOM) == 0, "expected no wait yet")
	}
	list := net.aliceList
	roomNetAppend(&net, .Remove, net.carol)
	roomNetForget(&net)
	chain := roomNetChain(.Tower)
	roomNetHold(&net, .Tower, chain)
	for computer in ([]RoomNetComputer{.Tower, .Desktop}) {
		state := &net.computers[computer]
		roomChainTestSend(state, "held back")
		room := roomOf(&net, computer)
		assert(
			len(room.queued) == 1 &&
			!room.hasSending &&
			State_roomLogWaitsForRemoval(state, SERVER, ROOM) == ALICE,
			fmt.tprintf("expected the %v to wait", computer),
		)
	}
	_, isAnswered := roomNetAsk(&net, .Tower, .Phone, chain)
	assert(
		!isAnswered && len(roomChainTestOfKind(.KeyEnvelope)) == 0,
		"expected no key given out either",
	)

	// The room says so after half a minute.
	for state, index in ([]^State{tower, desktop}) {
		state.e2eeNowOverrideMS = now + ROOM_LOG_REMOVAL_NOTE_MS - 1
		State_roomLogsTick(state)
		assert(State_roomKeyRetryText(state, SERVER, ROOM) == "", "expected no note yet")
		state.e2eeNowOverrideMS = now + ROOM_LOG_REMOVAL_NOTE_MS
		assert(State_roomLogsTick(state), "expected something new to say")
		assert(!State_roomLogsTick(state), "expected it said once")
		expected :=
			"This server has not recorded that User 51 removed a device. " +
			"Your messages wait until it does."
		if index == 1 {
			expected =
				"This server has not recorded that you removed a device. " +
				"Your messages wait until it does."
		}
		status := buildRoomView(state).status
		assert(status == expected, fmt.tprintf("expected the note, got %q", status))
	}

	// The phone hears of it only now, at this version, and goes on.
	roomNetLearn(&net, .Phone)
	roomNetKeys(&net, &net.computers[.Phone])
	roomNetWrite(&net, .Phone, "not held back")
	wraps := roomNetWraps(&net, roomChainTestLast(.KeyEnvelope))
	assert(wraps == {.Desktop, .Tower, .Phone}, fmt.tprintf("got wraps for %v", wraps))

	// The log shows it: everything goes on, at the new version.
	roomNetForget(&net)
	roomNetAppend(&net, .SetDevices, net.alice, list)
	sent := roomChainTestOfKind(.KeyEnvelope)
	assert(len(sent) == 3, fmt.tprintf("expected two chains and an answer, got %d", len(sent)))
	answers := 0
	for envelope in sent {
		wraps = roomNetWraps(&net, envelope)
		if envelope.request.chainID == chain.id {
			answers += 1
			assert(wraps == {.Phone}, fmt.tprintf("expected the answer, got %v", wraps))
			continue
		}
		assert(
			wraps == {.Desktop, .Tower, .Phone} && envelope.request.epoch == ROOM_NET_EPOCH + 2,
			fmt.tprintf("expected a chain for the rest, got %v", wraps),
		)
	}
	assert(answers == 1, "expected the question answered")
	assert(State_roomKeyRetryText(tower, SERVER, ROOM) == "", "expected the note gone")
}

// A computer that knew of the removal before it saw the log, as after a restart, cannot tell which
// version it was at then, and waits too.
@(test)
testRoomWaitsForARemovalFromBeforeTheLog :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	before := net.aliceList
	roomNetRemoveLaptop(&net)
	phone := roomNetComputer(&net, .Tower, net.phone)
	defer State_deinit(&phone)
	roomNetKeys(&net, &phone)
	roomChainTestListRoom(&phone, ROOM_NET_EPOCH)
	event := ClientTransportRuntimeEvent {
		kind           = .RoomLogReceived,
		serverID       = SERVER,
		roomID         = ROOM,
		logHeadVersion = ROOM_NET_EPOCH,
	}
	for entry in net.log {
		append(&event.logEntries, slice.clone(entry))
	}
	for list in ([][]u8{before, net.bobList}) {
		append(&event.logLists, slice.clone(list))
	}
	roomChainTestApply(&phone, &event)
	assert(
		State_roomLogEpoch(&phone, SERVER, ROOM) == ROOM_NET_EPOCH &&
		State_roomLogWaitsForRemoval(&phone, SERVER, ROOM) == ALICE,
		"expected the room to wait for the log",
	)
	// The log brought a list of alice's that it did not have, so it asked for the keys again.
	assert(slice.contains(roomChainTestFetched[:], ALICE), "expected alice's keys asked for")
	roomNetKeys(&net, &phone)
	roomNetForget(&net)
	roomChainTestSend(&phone, "held back")
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 0, "expected no key given out")
	roomChainTestSetDevices(net.alice, net.aliceList, &phone)
	assert(len(roomChainTestOfKind(.KeyEnvelope)) == 1, "expected it to go on then")
}

// What seals for many is a thread's. Its result counts only when the room is still as it was.
@(test)
testRoomKeySealingOnAThread :: proc(t: ^testing.T) {
	MANY :: KEY_SEAL_INLINE_WRAPS_MAX + 1
	Meanwhile :: enum {
		Nothing,
		Removal,
		NewVersion,
		OtherChain,
		Closed,
	}
	roomChainTestBegin(t)
	for meanwhile in Meanwhile {
		net: RoomNet
		roomNetMake(&net)
		defer roomNetEnd(&net)
		tower := &net.computers[.Tower]
		roomChainTestSend(tower, "for many")
		small := roomChainTestLast(.KeyEnvelope)
		roomNetForget(&net)
		// As if the room had that many devices.
		room := roomOf(&net, .Tower)
		room.distribution = .Sealing
		logHash, _ := State_roomLogHashAt(tower, SERVER, ROOM, ROOM_NET_EPOCH)
		task := KeySealChain {
			fields = {
				serverIdentityPublicKey = net.serverKey,
				roomID = ROOM,
				epoch = ROOM_NET_EPOCH,
				senderUserID = BOB,
				chainID = room.sending.chainID,
				binding = {logHash, roomNetDevice(&net, .Tower)},
			},
			chainKey = room.sending.startKey,
		}
		own := testEnvelopeRecipient(tower, BOB)
		recipients: [MANY]RoomKeyRecipient
		for &recipient, index in recipients {
			recipient.wrapFor = own
			// Sealing takes them by account and key, and the key is the same.
			recipient.userID = index + 1
			if index + 1 == BOB {
				recipient.deviceKey = roomNetDevice(&net, .Tower)
			}
		}
		State_sealKey(tower, SERVER, ROOM, task, recipients[:], roomNetSigningKey(&net, .Tower))
		assert(
			len(tower.keySeals) == 1 && len(roomChainTestOfKind(.KeyEnvelope)) == 0,
			"expected a thread to do it",
		)
		#partial switch meanwhile {
		case .Removal:
			roomNetRemoveLaptop(&net)
			roomNetLearn(&net, .Tower)
			roomNetKeys(&net, tower)
		case .NewVersion:
			roomNetAppend(&net, .Remove, net.carol)
		case .OtherChain:
			// The room is sealing another chain by now, on a thread as well.
			room.sending.chainID[0] ~= 1
		case .Closed:
			// State_deinit waits for the thread, and nothing is left behind.
			continue
		}
		// The room does not wait for a result that it cannot use.
		State_roomChainsPump(tower, SERVER, ROOM)
		for tries := 0; len(tower.keySeals) > 0; tries += 1 {
			assert(tries < 5_000, "expected the thread to end")
			time.sleep(time.Millisecond)
			State_keySealsTick(tower)
		}
		sent := roomChainTestOfKind(.KeyEnvelope)
		if meanwhile == .OtherChain {
			assert(
				len(sent) == 0 && roomOf(&net, .Tower).distribution == .Sealing,
				"expected the room to wait for its own chain",
			)
			continue
		}
		assert(len(sent) == 1, fmt.tprintf("%v: got %d envelopes", meanwhile, len(sent)))
		envelope, err := common.checkEnvelopeV3Structure(sent[0].request.bytes)
		assert(err == .None, "expected an envelope")
		room = roomOf(&net, .Tower)
		#partial switch meanwhile {
		case .Nothing:
			assert(
				envelope.wrapCount == MANY &&
				sent[0].request.chainID == small.request.chainID &&
				room.distribution == .Sent &&
				len(room.sealedTo) == MANY,
				fmt.tprintf("expected the big one, got %d wraps", envelope.wrapCount),
			)
		case .Removal, .NewVersion:
			wraps := roomNetWraps(&net, sent[0])
			gone := meanwhile == .Removal ? RoomNetComputer.Laptop : .Carol
			assert(
				wraps == ALL - {gone} && sent[0].request.chainID != small.request.chainID,
				fmt.tprintf("%v: expected a new chain, got %v", meanwhile, wraps),
			)
		}
		roomNetPost(&net, sent[0], .Tower)
		assert(len(roomChainTestOfKind(.SealedMessage)) == 1, "expected the message sent once")
	}
}

// A computer with a key of its own changes the member log like any other: the entry names it, the
// lists of whom it lets in, and the row says when that computer was removed later (D33).
@(test)
testRoomLogChangesByALaptop :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	laptop, desktop := &net.computers[.Laptop], &net.computers[.Desktop]
	roomNetAppend(&net, .Remove, net.bob)
	roomNetForget(&net)
	errorMessage, queued := State_roomLogAppend(laptop, SERVER, ROOM, .Add, BOB)
	assert(
		errorMessage == "" && !queued && len(roomChainTestAppended) == 1,
		fmt.tprintf("expected bob added, got %q", errorMessage),
	)
	managers: [common.ROOM_LOG_MANAGERS_MAX]common.RoomLogManager
	lists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
	entry, err := common.decodeRoomLogDeviceEntry(roomChainTestAppended[0], managers[:], lists[:])
	assert(
		err == .None &&
		entry.actorUserID == ALICE &&
		entry.actorDeviceKey == net.laptop.key &&
		entry.actorLists == testListNames(net.aliceList) &&
		entry.targetList == common.hashDeviceList(net.bobList),
		fmt.tprintf("expected the laptop and bob's list named, got %v", entry),
	)

	// The server has lost bob's list: it gets it, and the same change goes out once more.
	refuse :: proc(state: ^State) {
		event := ClientTransportRuntimeEvent {
			kind     = .ProtocolError,
			serverID = SERVER,
			message  = strings.clone(common.ROOM_LOG_LIST_UNKNOWN_MESSAGE),
		}
		roomChainTestApply(state, &event)
	}
	refuse(laptop)
	State_roomLogsTick(laptop)
	assert(len(roomChainTestAppended) == 1, "expected it to wait for the upload")
	roomChainTestAnswer(laptop, ALICE, roomNetBundles(&net, ALICE), net.aliceList)
	// Without his phone, which that list explains.
	tower := roomChainTestDeviceBundle(&net.computers[.Tower], net.serverKey, BOB)
	roomChainTestAnswer(laptop, BOB, {tower})
	State_roomLogsTick(laptop)
	assert(
		len(roomChainTestAppended) == 1 &&
		len(roomChainTestUploads) == 1 &&
		roomChainTestUploads[0] == testListName(net.bobList),
		fmt.tprintf("expected bob's list uploaded, got %v", roomChainTestUploads),
	)
	stored := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = SERVER,
		peerUserID        = BOB,
		deviceListsResult = .Stored,
	}
	roomChainTestApply(laptop, &stored)
	for user in ([]int{ALICE, BOB}) {
		// Whatever is still asked for is answered.
		bundles, list := roomNetBundles(&net, user), user == ALICE ? net.aliceList : net.bobList
		roomChainTestAnswer(laptop, user, bundles, list)
	}
	State_roomLogsTick(laptop)
	assert(
		len(roomChainTestAppended) == 2,
		fmt.tprintf("expected the change sent again, got %d", len(roomChainTestAppended)),
	)
	// Refused again, the user reads it, and it does not go out a third time.
	refuse(laptop)
	for user in ([]int{ALICE, BOB}) {
		bundles, list := roomNetBundles(&net, user), user == ALICE ? net.aliceList : net.bobList
		roomChainTestAnswer(laptop, user, bundles, list)
	}
	State_roomLogsTick(laptop)
	assert(len(roomChainTestAppended) == 2, "expected no third try")

	// The entry arrives and says nothing special.
	added := roomChainTestAppended[1]
	for &state in net.computers {
		roomChainTestAppend(added, net.bobList, &state)
	}
	noteOn :: proc(net: ^RoomNet, computer: RoomNetComputer) -> (note: string) {
		state := &net.computers[computer]
		events := State_findRoomLog(state, SERVER, ROOM).events[:]
		assert(events[len(events) - 1].action == .Add, "expected the addition last")
		return State_roomLogRemovedDeviceText(state, SERVER, ROOM, events[len(events) - 1])
	}
	assert(noteOn(&net, .Carol) == "", "expected no line about the laptop")
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Carol, .Desktop)
	carols, own := noteOn(&net, .Carol), noteOn(&net, .Desktop)
	assert(
		carols == "User 52 was added by a device that User 51 has removed since." &&
		own == "User 52 was added by a device that you have removed since.",
		fmt.tprintf("got %q and %q", carols, own),
	)
	// Nobody writes in the log with a computer that it does not have.
	roomNetAppend(&net, .Remove, net.bob)
	roomNetAppend(&net, .SetDevices, net.alice, net.aliceList)
	errorMessage, _ = State_roomLogAppend(laptop, SERVER, ROOM, .Add, BOB)
	assert(
		errorMessage == ROOM_LOG_DEVICE_NOT_LISTED_TEXT &&
		State_roomChainsComposerNote(laptop, SERVER, ROOM) == ROOM_LOG_DEVICE_NOT_LISTED_TEXT &&
		State_roomChainsComposerNote(desktop, SERVER, ROOM) == "",
		fmt.tprintf("expected the laptop out, got %q", errorMessage),
	)
}

// A change that waits until the server has the device lists it names is still sent when something
// else happens meanwhile: another change of the user's, and entries of the same room.
@(test)
testRoomLogRefusedChangeOutlivesOtherEntries :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	laptop := &net.computers[.Laptop]
	roomNetAppend(&net, .Remove, net.bob)
	roomNetForget(&net)
	errorMessage, queued := State_roomLogAppend(laptop, SERVER, ROOM, .Add, BOB)
	assert(
		errorMessage == "" && !queued && len(roomChainTestAppended) == 1,
		fmt.tprintf("expected bob added, got %q", errorMessage),
	)
	refused := ClientTransportRuntimeEvent {
		kind     = .ProtocolError,
		serverID = SERVER,
		message  = strings.clone(common.ROOM_LOG_LIST_UNKNOWN_MESSAGE),
	}
	roomChainTestApply(laptop, &refused)

	// While it waits, the user removes carol, and that entry arrives.
	errorMessage, _ = State_roomLogAppend(laptop, SERVER, ROOM, .Remove, CAROL)
	assert(
		errorMessage == "" && len(roomChainTestAppended) == 2,
		fmt.tprintf("expected carol's removal sent, got %q", errorMessage),
	)
	roomChainTestAppend(roomChainTestAppended[1], nil, laptop)
	State_roomLogsTick(laptop)
	assert(len(roomChainTestAppended) == 2, "expected bob's addition to wait for the upload")

	// The server gets what it lacked.
	tower := roomChainTestDeviceBundle(&net.computers[.Tower], net.serverKey, BOB)
	roomChainTestAnswer(laptop, ALICE, roomNetBundles(&net, ALICE), net.aliceList)
	roomChainTestAnswer(laptop, BOB, {tower})
	stored := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = SERVER,
		peerUserID        = BOB,
		deviceListsResult = .Stored,
	}
	roomChainTestApply(laptop, &stored)
	roomChainTestAnswer(laptop, ALICE, roomNetBundles(&net, ALICE), net.aliceList)
	roomChainTestAnswer(laptop, BOB, roomNetBundles(&net, BOB), net.bobList)
	State_roomLogsTick(laptop)
	assert(
		len(roomChainTestAppended) == 3,
		fmt.tprintf("expected bob's addition again, got %d", len(roomChainTestAppended)),
	)
	managers: [common.ROOM_LOG_MANAGERS_MAX]common.RoomLogManager
	lists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
	entry, err := common.decodeRoomLogDeviceEntry(roomChainTestAppended[2], managers[:], lists[:])
	assert(
		err == .None &&
		entry.action == .Add &&
		entry.targetUserID == BOB &&
		entry.version == State_roomLogEpoch(laptop, SERVER, ROOM) + 1,
		fmt.tprintf("expected bob added after carol's removal, got %v", entry.base),
	)
	State_roomLogsTick(laptop)
	assert(len(roomChainTestAppended) == 3, "expected it sent once")
}

RoomLogTwoChanges :: enum {
	FirstLacksAList, // The second is stored
	BothLackAList,
	FirstConflicts, // The second lacks a list
	FirstMeetsADatabaseError, // Likewise, and that sentence is not only about changes
}

// Two changes are on their way when the server refuses one. It does not say which, but it answers
// them in their order: the one it refused goes out again, not the one that was sent last.
roomLogTestTwoChanges :: proc(t: ^testing.T, testCase: RoomLogTwoChanges) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	laptop := &net.computers[.Laptop]
	roomNetAppend(&net, .Remove, net.bob)
	roomNetForget(&net)
	_, _ = State_roomLogAppend(laptop, SERVER, ROOM, .Add, BOB)
	_, _ = State_roomLogAppend(laptop, SERVER, ROOM, .Remove, CAROL)
	assert(len(roomChainTestAppended) == 2, "expected both changes sent")
	refuse :: proc(state: ^State, message: string) {
		event := ClientTransportRuntimeEvent {
			kind     = .ProtocolError,
			serverID = SERVER,
			message  = strings.clone(message),
		}
		roomChainTestApply(state, &event)
	}
	LIST :: common.ROOM_LOG_LIST_UNKNOWN_MESSAGE
	again: []int // Whose changes go out again
	switch testCase {
	case .FirstLacksAList:
		refuse(laptop, LIST)
		roomChainTestAppend(roomChainTestAppended[1], nil, laptop)
		again = {BOB}
	case .BothLackAList:
		refuse(laptop, LIST)
		refuse(laptop, LIST)
		again = {BOB, CAROL}
	case .FirstConflicts:
		refuse(laptop, common.ROOM_LOG_CONFLICT_MESSAGE)
		refuse(laptop, LIST)
		again = {CAROL}
	case .FirstMeetsADatabaseError:
		refuse(laptop, "Database error")
		refuse(laptop, LIST)
		again = {CAROL}
	}

	// The server gets what it lacked.
	tower := roomChainTestDeviceBundle(&net.computers[.Tower], net.serverKey, BOB)
	roomChainTestAnswer(laptop, ALICE, roomNetBundles(&net, ALICE), net.aliceList)
	roomChainTestAnswer(laptop, BOB, {tower})
	stored := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = SERVER,
		peerUserID        = BOB,
		deviceListsResult = .Stored,
	}
	roomChainTestApply(laptop, &stored)
	roomNetKeys(&net, laptop)
	for userID, index in again {
		// One at a time: both would name the same version of the log.
		State_roomLogsTick(laptop)
		State_roomLogsTick(laptop)
		assert(
			len(roomChainTestAppended) == 3 + index,
			fmt.tprintf(
				"%v: expected %d changes sent, got %d",
				testCase,
				3 + index,
				len(roomChainTestAppended),
			),
		)
		managers: [common.ROOM_LOG_MANAGERS_MAX]common.RoomLogManager
		lists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
		sent := roomChainTestAppended[2 + index]
		entry, err := common.decodeRoomLogDeviceEntry(sent, managers[:], lists[:])
		assert(
			err == .None &&
			entry.targetUserID == userID &&
			entry.version == State_roomLogEpoch(laptop, SERVER, ROOM) + 1,
			fmt.tprintf("%v: expected user %d's, got %v", testCase, userID, entry.base),
		)
		roomChainTestAppend(sent, userID == BOB ? net.bobList : nil, laptop)
	}
	State_roomLogsTick(laptop)
	assert(
		len(roomChainTestAppended) == 2 + len(again) &&
		len(laptop.roomLogSentChanges) == 0 &&
		len(laptop.roomLogRefusedChanges) == 0,
		fmt.tprintf("%v: expected nothing left to send or wait for", testCase),
	)
}

@(test)
testRoomLogFirstOfTwoChangesLacksAList :: proc(t: ^testing.T) {
	roomLogTestTwoChanges(t, .FirstLacksAList)
}

@(test)
testRoomLogBothOfTwoChangesLackAList :: proc(t: ^testing.T) {
	roomLogTestTwoChanges(t, .BothLackAList)
}

@(test)
testRoomLogFirstOfTwoChangesConflicts :: proc(t: ^testing.T) {
	roomLogTestTwoChanges(t, .FirstConflicts)
}

@(test)
testRoomLogFirstOfTwoChangesMeetsADatabaseError :: proc(t: ^testing.T) {
	roomLogTestTwoChanges(t, .FirstMeetsADatabaseError)
}

// An entry names a list that did not come with it and that nobody here knows: the log is asked for
// again, and nothing is said against the server.
@(test)
testRoomLogEntryWithoutItsList :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	tower := &net.computers[.Tower]
	tower.e2eeNowOverrideMS = 1_000_000
	roomNetRemoveLaptop(&net)
	entry := roomChainTestServerEntry(tower, .SetDevices, net.alice, net.aliceList)
	deliver :: proc(state: ^State, entry: []u8, lists: ..[]u8) {
		event := ClientTransportRuntimeEvent {
			kind            = .RoomLogReceived,
			serverID        = SERVER,
			roomID          = ROOM,
			logAfterVersion = ROOM_NET_EPOCH,
			logHeadVersion  = ROOM_NET_EPOCH + 1,
		}
		copied := make([]u8, len(entry))
		copy(copied, entry)
		append(&event.logEntries, copied)
		for list in lists {
			copiedList := make([]u8, len(list))
			copy(copiedList, list)
			append(&event.logLists, copiedList)
		}
		roomChainTestApply(state, &event)
	}
	deliver(tower, entry)
	log := State_findRoomLog(tower, SERVER, ROOM)
	assert(
		log.status == .Verified && log.state.version == ROOM_NET_EPOCH && log.fetchRetry.dueMS > 0,
		fmt.tprintf("expected the log as it was, got %v at %d", log.status, log.state.version),
	)
	// Somebody needs the room's log.
	tower.selected_server_id = SERVER
	tower.selected_channel_id = ROOM
	fetches := roomChainTestLogFetches
	tower.e2eeNowOverrideMS += 10 * 60 * 1000
	State_roomLogsTick(tower)
	assert(roomChainTestLogFetches == fetches + 1, "expected the log fetched again")
	deliver(tower, entry, net.aliceList)
	log = State_findRoomLog(tower, SERVER, ROOM)
	assert(
		log.state.version == ROOM_NET_EPOCH + 1 &&
		State_deviceIsRemoved(tower, SERVER, ALICE, net.laptop.key) &&
		State_roomLogWaitsForRemoval(tower, SERVER, ROOM) == 0,
		"expected the removal in the log and learned from it",
	)
}
