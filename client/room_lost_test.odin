package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// What a lost computer did in the encrypted rooms, what the user says to it, and what comes of
// that (room_lost.odin, room_undo.odin).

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

// ── The log alone ────────────────────────────────────────────────

@(private = "file")
L :: common.DevicePublicKeyBytes{0 = 1} // Alice's laptop, which is lost
@(private = "file")
OLD :: common.DevicePublicKeyBytes{0 = 2} // the key that it had before
@(private = "file")
D :: common.DevicePublicKeyBytes{0 = 3} // Alice's desktop
@(private = "file")
X :: common.DevicePublicKeyBytes{0 = 9} // somebody else's
// The people of these logs.
@(private = "file")
MALLORY :: 6
@(private = "file")
EVE :: 7

@(private = "file")
Line :: struct {
	action:  common.RoomLogAction,
	by:      int,
	device:  common.DevicePublicKeyBytes,
	target:  int,
	manager: bool, // the one who did it was one
	access:  common.RoomLogAccess,
}

// What is left of each line of the log: only what the lost computer did, or somebody whom it let in
// and who may not stay.
@(test)
testWhatIsLeftOfALostComputersDoings :: proc(t: ^testing.T) {
	Expected :: struct {
		userID: int,
		deeds:  common.LostDeeds,
		status: RoomLostStatus,
		by:     int,
	}
	Case :: struct {
		what:     string,
		lines:    []Line,
		answers:  []common.LostAnswer,
		expected: []Expected,
	}
	create := Line{.Create, ALICE, D, ALICE, false, .AdminInvite}
	mallory := Line{.Add, ALICE, L, MALLORY, true, {}}
	promoted := Line{.AddManager, ALICE, L, MALLORY, true, {}}
	eve := Line{.Add, MALLORY, X, EVE, false, {}}
	eveByManager := Line{.Add, MALLORY, X, EVE, true, {}}
	letIn := Expected{MALLORY, {.LetIn}, .Open, ALICE}
	cases := [?]Case {
		{"nothing by the laptop", {create, {.Add, ALICE, D, MALLORY, true, {}}, eve}, {}, {}},
		{"let in", {create, mallory}, {}, {letIn}},
		{"by its key from before", {create, {.Add, ALICE, OLD, MALLORY, true, {}}}, {}, {letIn}},
		{
			"and whom that one let in, and so on",
			{create, mallory, eve, {.Add, EVE, X, BOB, false, {}}},
			{},
			{letIn, {EVE, {.LetIn}, .Open, MALLORY}, {BOB, {.LetIn}, .Open, EVE}},
		},
		{
			"but not if that one may stay",
			{create, mallory, eve},
			{{ROOM, MALLORY, {.LetIn}, true, 5}},
			{{MALLORY, {.LetIn}, .Stays, ALICE}},
		},
		{
			"also when that one is to go",
			{create, mallory, eve},
			{{ROOM, MALLORY, {.LetIn}, false, 5}},
			{{MALLORY, {.LetIn}, .Undo, ALICE}, {EVE, {.LetIn}, .Open, MALLORY}},
		},
		{
			"out again, whoever did it",
			{create, mallory, {.Remove, 0, {}, MALLORY, false, {}}},
			{},
			{},
		},
		{"left", {create, mallory, {.Leave, MALLORY, X, MALLORY, false, {}}}, {}, {}},
		{
			"let in once more by the desktop",
			{
				create,
				mallory,
				{.Remove, ALICE, D, MALLORY, true, {}},
				{.Add, ALICE, D, MALLORY, true, {}},
				eve,
			},
			{},
			{},
		},
		{
			"and again by somebody who was let in",
			{
				create,
				mallory,
				eve,
				{.Remove, 0, {}, MALLORY, false, {}},
				{.Add, EVE, X, MALLORY, false, {}},
			},
			{{ROOM, MALLORY, {.LetIn}, false, 5}},
			{{EVE, {.LetIn}, .Open, MALLORY}, {MALLORY, {.LetIn}, .Undo, EVE}},
		},
		{
			"a manager too: the answer was about less",
			{create, mallory, promoted},
			{{ROOM, MALLORY, {.LetIn}, true, 5}},
			{{MALLORY, {.LetIn, .MadeManager}, .Open, ALICE}},
		},
		{
			"a manager still, though no member",
			{create, mallory, promoted, {.Remove, ALICE, D, MALLORY, true, {}}},
			{},
			{{MALLORY, {.MadeManager}, .Open, ALICE}},
		},
		{
			"a manager by somebody who knew nothing, and whom that one let in",
			{create, mallory, {.AddManager, BOB, X, MALLORY, true, {}}, eveByManager},
			{},
			{
				{MALLORY, {.LetIn, .MadeManager}, .Open, ALICE},
				{EVE, {.LetIn}, .Open, MALLORY},
			},
		},
		{
			"such a one taken out, and in again by themselves",
			{
				create,
				mallory,
				{.AddManager, BOB, X, MALLORY, true, {}},
				{.Remove, BOB, X, MALLORY, true, {}},
				{.Add, MALLORY, X, MALLORY, true, {}},
			},
			{},
			{{MALLORY, {.LetIn, .MadeManager}, .Open, MALLORY}},
		},
		{
			"left, a manager by bob, and in again by themselves",
			{
				create,
				mallory,
				{.Leave, MALLORY, X, MALLORY, false, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
				{.Add, MALLORY, X, MALLORY, true, {}},
				eveByManager,
			},
			{},
			{
				{MALLORY, {.LetIn, .MadeManager}, .Open, MALLORY},
				{EVE, {.LetIn}, .Open, MALLORY},
			},
		},
		{
			"left, and a manager by bob",
			{
				create,
				mallory,
				{.Leave, MALLORY, X, MALLORY, false, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
			},
			{{ROOM, MALLORY, {.LetIn}, false, 5}},
			{{MALLORY, {.MadeManager}, .Open, ALICE}},
		},
		{
			"left, and a manager by bob, but the user had said that this one may stay",
			{
				create,
				mallory,
				{.Leave, MALLORY, X, MALLORY, false, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
			},
			{{ROOM, MALLORY, {.LetIn}, true, 5}},
			{},
		},
		{
			"taken out by the server, and a manager by bob",
			{
				create,
				mallory,
				{.Remove, 0, {}, MALLORY, false, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
			},
			{},
			{{MALLORY, {.MadeManager}, .Open, ALICE}},
		},
		{
			// Undone, it must not let them in again.
			"taken out by the laptop itself, and a manager by bob",
			{
				create,
				mallory,
				{.Remove, ALICE, L, MALLORY, true, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
			},
			{},
			{{MALLORY, {.MadeManager}, .Open, ALICE}},
		},
		{
			"let in by the desktop, out by the laptop, and a manager by it",
			{
				create,
				{.Add, ALICE, D, MALLORY, true, {}},
				{.Remove, ALICE, L, MALLORY, true, {}},
				promoted,
			},
			{},
			{{MALLORY, {.TookOut, .MadeManager}, .Open, ALICE}},
		},
		{
			// Bob knows whom he took out.
			"taken out by bob, and a manager by him",
			{
				create,
				mallory,
				{.Remove, BOB, X, MALLORY, true, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
				{.Add, MALLORY, X, MALLORY, true, {}},
			},
			{},
			{},
		},
		{
			"left, in again by the desktop, and a manager by bob",
			{
				create,
				mallory,
				{.Leave, MALLORY, X, MALLORY, false, {}},
				{.Add, ALICE, D, MALLORY, true, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
			},
			{},
			{},
		},
		{
			"let in by the desktop, left, and a manager by bob",
			{
				create,
				{.Add, ALICE, D, MALLORY, true, {}},
				{.Leave, MALLORY, X, MALLORY, false, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
			},
			{},
			{},
		},
		{
			"a manager by bob, but the user had said that this one may stay",
			{create, mallory, {.AddManager, BOB, X, MALLORY, true, {}}, eveByManager},
			{{ROOM, MALLORY, {.LetIn}, true, 5}},
			{{MALLORY, {.LetIn}, .Stays, ALICE}},
		},
		{
			"a manager by bob, let in by the desktop",
			{
				create,
				mallory,
				{.Add, ALICE, D, MALLORY, true, {}},
				{.AddManager, BOB, X, MALLORY, true, {}},
				eveByManager,
			},
			{},
			{},
		},
		{
			"what a manager by the laptop did",
			{
				create,
				{.Add, ALICE, D, BOB, true, {}},
				{.AddManager, ALICE, L, BOB, true, {}},
				{.Add, BOB, X, EVE, true, {}},
				{.RemoveManager, BOB, X, ALICE, true, {}},
				{.Remove, BOB, X, ALICE, true, {}},
			},
			{},
			{
				{BOB, {.MadeManager}, .Open, ALICE},
				{EVE, {.LetIn}, .Open, BOB},
				{ALICE, {.TookOut, .TookManager}, .Open, BOB},
			},
		},
		{
			// Alice threw Mallory out on her laptop, and the thief lets them in again there.
			"taken out, and in again by the laptop itself",
			{
				create,
				{.Add, ALICE, D, MALLORY, true, {}},
				{.Remove, ALICE, L, MALLORY, true, {}},
				mallory,
			},
			{},
			{letIn},
		},
		{
			"let in, and out again by the laptop itself",
			{create, mallory, {.Remove, ALICE, L, MALLORY, true, {}}},
			{},
			{{MALLORY, {.TookOut}, .Open, ALICE}},
		},
		{
			"no manager any more, and one again by the laptop itself",
			{
				create,
				{.Add, ALICE, D, MALLORY, true, {}},
				{.AddManager, ALICE, D, MALLORY, true, {}},
				{.RemoveManager, ALICE, L, MALLORY, true, {}},
				promoted,
			},
			{},
			{{MALLORY, {.MadeManager}, .Open, ALICE}},
		},
		{
			"taken out",
			{create, {.Add, ALICE, D, BOB, true, {}}, {.Remove, ALICE, L, BOB, true, {}}},
			{},
			{{BOB, {.TookOut}, .Open, ALICE}},
		},
		{
			"alice, by her laptop",
			{create, {.Leave, ALICE, L, ALICE, true, {}}},
			{},
			{{ALICE, {.TookOut}, .Open, ALICE}},
		},
		{
			// The user's own account needs nobody's word.
			"alice let in by her laptop",
			{create, {.Add, ALICE, L, ALICE, true, {}}},
			{},
			{},
		},
		{
			"bob left by himself, whom the laptop had made a manager",
			{
				create,
				{.Add, ALICE, D, BOB, true, {}},
				{.AddManager, ALICE, L, BOB, true, {}},
				{.Leave, BOB, X, BOB, true, {}},
			},
			{},
			{{BOB, {.MadeManager}, .Open, ALICE}},
		},
		{
			"who may invite",
			{create, {.SetAccess, ALICE, L, 0, true, .MemberInvite}},
			{},
			{{0, {.SetAccess}, .Open, ALICE}},
		},
		{
			"who may invite, and back",
			{
				create,
				{.SetAccess, ALICE, L, 0, true, .MemberInvite},
				{.SetAccess, ALICE, L, 0, true, .AdminInvite},
			},
			{},
			{},
		},
		{
			"who may invite: closed by the laptop, and open again",
			{
				{.Create, ALICE, D, ALICE, false, .MemberInvite},
				{.SetAccess, ALICE, L, 0, true, .AdminInvite},
				{.SetAccess, ALICE, L, 0, true, .MemberInvite},
			},
			{},
			{{0, {.SetAccess}, .Open, ALICE}},
		},
		{
			"who may invite, said twice",
			{
				create,
				{.SetAccess, ALICE, L, 0, true, .MemberInvite},
				{.SetAccess, ALICE, L, 0, true, .MemberInvite},
			},
			{},
			{{0, {.SetAccess}, .Open, ALICE}},
		},
		{
			"who may invite, and somebody else said so too",
			{
				create,
				{.SetAccess, ALICE, L, 0, true, .MemberInvite},
				{.SetAccess, ALICE, D, 0, true, .MemberInvite},
			},
			{},
			{},
		},
		{
			"the whole room, whose managers are bob and mallory",
			{{.Create, ALICE, L, ALICE, false, .AdminInvite}},
			{},
			{{MALLORY, {.MadeManager}, .Open, ALICE}, {EVE, {.MadeManager}, .Open, ALICE}},
		},
	}
	for test in cases {
		events := make([dynamic]RoomLogEventLine, context.temp_allocator)
		for line, index in test.lines {
			append(
				&events,
				RoomLogEventLine {
					version = index + 1,
					action = line.action,
					actorUserID = line.by,
					actorDeviceKey = line.device,
					targetUserID = line.target,
					actorWasManager = line.manager,
					access = line.access,
				},
			)
		}
		answers := make(map[int]KeyStoreLostAnswer, context.temp_allocator)
		for answer in test.answers {
			answers[answer.userID] = {
				deviceKey = L,
				answer    = answer,
			}
		}
		questions := make([dynamic]RoomLostQuestion, context.temp_allocator)
		roomLostWalk(events[:], {ALICE, MALLORY, EVE}, ALICE, L, {L, OLD}, answers, &questions)
		got := make([dynamic]Expected, context.temp_allocator)
		for question in questions {
			by := question.member.version != 0 ? question.member : question.manager
			append(&got, Expected{question.userID, question.deeds, question.status, by.byUserID})
			testing.expect(t, question.deviceKey == L && question.toldAt == 0, test.what)
			if .SetAccess in question.deeds {
				// Undoing it never opens the room that is open now.
				testing.expect_value(t, question.access, common.RoomLogAccess.AdminInvite)
			}
		}
		testing.expectf(
			t,
			slice.equal(got[:], test.expected),
			"%s: expected %v, got %v",
			test.what,
			test.expected,
			got,
		)
	}
	free_all(context.temp_allocator)
}

// ── Whole clients ────────────────────────────────────────────────

// The computer signs a change of the log, and everybody gets it from the server.
roomNetChange :: proc(
	net: ^RoomNet,
	computer: RoomNetComputer,
	action: common.RoomLogAction,
	target := 0,
	access := common.RoomLogAccess.MemberInvite,
	loc := #caller_location,
) {
	errorMessage, queued := State_roomLogAppend(
		&net.computers[computer],
		SERVER,
		ROOM,
		action,
		target,
		access,
	)
	assert(errorMessage == "" && !queued, errorMessage, loc)
	roomNetChanged(net)
}

// What was sent to the server last is in the log now.
roomNetChanged :: proc(net: ^RoomNet, loc := #caller_location) {
	assert(len(roomChainTestAppended) > 0, "expected a change of the log", loc)
	entry := slice.clone(
		roomChainTestAppended[len(roomChainTestAppended) - 1],
		context.temp_allocator,
	)
	append(&net.log, entry)
	roomChainTestClear()
	for &state in net.computers {
		roomChainTestAppend(entry, nil, &state)
	}
}

// The action that the last change is.
@(private = "file")
lastChange :: proc() -> (action: common.RoomLogAction, target: int) {
	if len(roomChainTestAppended) == 0 {
		return {}, -1
	}
	managers: [common.ROOM_LOG_MANAGERS_MAX]common.RoomLogManager
	lists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
	entry, err := common.decodeRoomLogDeviceEntry(
		roomChainTestAppended[len(roomChainTestAppended) - 1],
		managers[:],
		lists[:],
	)
	assert(err == .None, "expected an entry")
	return entry.action, entry.targetUserID
}

// The user calls the other computer of the account lost, and the server has written that it was
// removed into the log.
roomNetLose :: proc(net: ^RoomNet, on: RoomNetComputer, device: TestDevice, since: u64 = 0) {
	state := &net.computers[on]
	state.e2eeNowOverrideMS = 1_000_000
	assert(State_removeLostDevice(state, device.key, since) == .Done, "expected it removed")
	list := slice.clone(Config_deviceListBytes(state.config)[0], context.temp_allocator)
	account := roomNetUserID(on) == ALICE ? &net.alice : &net.bob
	clear(&account.devices)
	append(&account.devices, ..State_ownDeviceLists(state).devices[:])
	if account == &net.alice {
		net.aliceList = list
	} else {
		net.bobList = list
	}
	stored := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = SERVER,
		peerUserID        = roomNetUserID(on),
		deviceListsResult = .Stored,
	}
	roomChainTestApply(state, &stored)
	roomNetAppend(net, .SetDevices, account^, list)
	for &other in net.computers {
		roomNetKeys(net, &other)
	}
	roomNetForget(net)
}

roomNetAnswer :: proc(state: ^State, device: TestDevice, userID: int, stays: bool) {
	given := State_answerRoomLost(state, SERVER, ROOM, device.key, userID, stays)
	assert(given, "expected the question")
}

// Whether the computer writes in the room now, to whom.
@(private = "file")
writes :: proc(net: ^RoomNet, computer: RoomNetComputer, text: string) -> bit_set[RoomNetComputer] {
	roomNetForget(net)
	roomChainTestSend(&net.computers[computer], text)
	keys := roomChainTestOfKind(.KeyEnvelope)
	if len(keys) == 0 {
		assert(len(roomChainTestOfKind(.SealedMessage)) == 0, "expected no message without a key")
		return {}
	}
	return roomNetWraps(net, keys[len(keys) - 1])
}

// The keys that the account of computer sent out.
@(private = "file")
keysOf :: proc(computer: RoomNetComputer) -> []RoomChainTestSent {
	found := make([dynamic]RoomChainTestSent, context.temp_allocator)
	for sent in roomChainTestOfKind(.KeyEnvelope) {
		if sent.userID == roomNetUserID(computer) {
			append(&found, sent)
		}
	}
	return found[:]
}

// Alice's stolen laptop lets Carol in again, makes her a manager and lets every member invite
// people. Alice's desktop writes nothing until she has answered, and then until all of it is
// undone, one entry after the other, the manager's role first.
@(test)
testAManagerUndoesWhatAStolenLaptopDid :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Desktop, .SetAccess, access = .AdminInvite)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetChange(&net, .Laptop, .AddManager, CAROL)
	roomNetChange(&net, .Laptop, .SetAccess, access = .MemberInvite)
	assert(writes(&net, .Desktop, "before") != {}, "expected no question before it is lost")
	assert(State_roomLost(desktop, SERVER, ROOM) == nil, "expected nothing asked")

	roomNetLose(&net, .Desktop, net.laptop)
	places := State_lostPlaces(desktop)
	assert(
		len(places) == 2 &&
		places[0].userID == CAROL &&
		places[0].deeds == {.LetIn, .MadeManager} &&
		places[1].userID == 0 &&
		places[0].status == .Open,
		fmt.tprintf("expected two questions, got %v", places),
	)
	State_roomLogsTick(desktop)
	assert(writes(&net, .Desktop, "held") == {}, "expected nothing written while it is open")
	note := State_roomLostNote(desktop, SERVER, ROOM)
	assert(strings.contains(note, "did 2 things in this room"), note)
	assert(writes(&net, .Tower, "bob") != {}, "expected bob not to wait")

	roomNetAnswer(desktop, net.laptop, CAROL, false)
	roomNetAnswer(desktop, net.laptop, 0, false)
	assert(writes(&net, .Desktop, "held too") == {}, "expected nothing before it is undone")
	steps := [?]struct {
		action: common.RoomLogAction,
		target: int,
	}{{.RemoveManager, CAROL}, {.SetAccess, 0}, {.Remove, CAROL}}
	for step in steps {
		roomNetForget(&net)
		State_roomLogsTick(desktop)
		State_roomLogsTick(desktop)
		action, target := lastChange()
		assert(
			len(roomChainTestAppended) == 1 && action == step.action && target == step.target,
			fmt.tprintf("expected %v, got %v %d", step, action, target),
		)
		roomNetChanged(&net)
	}
	assert(len(State_lostPlaces(desktop)) == 0, "expected nothing left")
	State_roomLogsTick(desktop)
	keys := keysOf(.Desktop)
	assert(
		len(keys) == 1 && roomNetWraps(&net, keys[0]) == {.Desktop, .Tower, .Phone},
		"expected what waited to go out, without a key for carol and the laptop",
	)
	assert(State_roomLostNote(desktop, SERVER, ROOM) == "", "expected the note gone")
	assert(
		State_roomLogVerified(desktop, SERVER, ROOM).access == .AdminInvite,
		"expected the rule as it was",
	)
}

// A friend may stay, and at once the room goes on. The answer can be another one later. A refusal
// of the server is no error that the user reads, and the change is tried again.
@(test)
testAnAnswerCanBeChanged :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetLose(&net, .Desktop, net.laptop)
	State_roomLogsTick(desktop)
	assert(writes(&net, .Desktop, "waits") == {}, "expected the message to wait")
	State_answerAllRoomsLost(desktop)
	State_roomLogsTick(desktop)
	keys := keysOf(.Desktop)
	assert(
		len(keys) == 1 && .Carol in roomNetWraps(&net, keys[0]),
		fmt.tprintf("expected it sent to carol too once she may stay, got %d keys", len(keys)),
	)
	roomNetPost(&net, keys[0], .Desktop)
	assert(len(roomChainTestOfKind(.SealedMessage)) == 1, "expected the message sent")
	added := State_findRoomLog(desktop, SERVER, ROOM).events
	line := added[len(added) - 2] // the last one is the removal of the laptop
	assert(
		State_roomLogRemovedDeviceText(desktop, SERVER, ROOM, line) ==
		"User 53 was added by a computer that you lost. You said that this may stay.",
		State_roomLogRemovedDeviceText(desktop, SERVER, ROOM, line),
	)

	roomNetAnswer(desktop, net.laptop, CAROL, false)
	roomNetForget(&net)
	State_roomLogsTick(desktop)
	assert(len(roomChainTestAppended) == 1, "expected her taken out after all")
	assert(
		State_roomLogRemovedDeviceText(desktop, SERVER, ROOM, line) ==
		"User 53 was added by a computer that you lost.",
		State_roomLogRemovedDeviceText(desktop, SERVER, ROOM, line),
	)
	assert(
		State_roomLostNote(desktop, SERVER, ROOM) ==
		"HayChat is about to remove User 53 from #secret. Your messages wait until that is done.",
		State_roomLostNote(desktop, SERVER, ROOM),
	)
	State_clearChatStatus(desktop)
	refused := ClientTransportRuntimeEvent {
		kind     = .ProtocolError,
		serverID = SERVER,
		message  = strings.clone(common.ROOM_LOG_CONFLICT_MESSAGE),
	}
	roomChainTestApply(desktop, &refused)
	assert(desktop.chat_status_message == "", "expected the user not told of the refusal")
	State_roomLogsTick(desktop)
	assert(len(roomChainTestAppended) == 1, "expected a pause")
	desktop.e2eeNowOverrideMS += 10_000
	State_roomLogsTick(desktop)
	assert(len(roomChainTestAppended) == 2, "expected another try")
	// The server never writes it.
	desktop.e2eeNowOverrideMS += ROOM_UNDO_NOTE_MS
	assert(State_roomLogsTick(desktop), "expected something new to say")
	note := State_roomLostNote(desktop, SERVER, ROOM)
	assert(strings.has_prefix(note, "The server does not remove User 53 from #secret."), note)
	assert(
		slice.equal(State_roomMembersToTell(desktop, SERVER, ROOM)[:], []int{BOB}),
		"expected bob to be told, and not carol",
	)
	// Let Carol stay.
	roomNetAnswer(desktop, net.laptop, CAROL, true)
	State_roomLogsTick(desktop)
	assert(State_roomLostNote(desktop, SERVER, ROOM) == "", "expected the note gone")
	roomNetForget(&net)
	roomNetWrite(&net, .Desktop, "goes on")
	assert(len(roomChainTestOfKind(.SealedMessage)) == 1, "expected the desktop to write again")
}

// The stolen laptop only made the rule tighter: nobody reads who did not before. The user is asked
// whether it stays so, and writes meanwhile. "Leave it so" and "Change it back" are both there.
@(test)
testATighterRuleHoldsNothing :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .SetAccess, access = .MemberInvite)
	roomNetChange(&net, .Laptop, .SetAccess, access = .AdminInvite)
	roomNetLose(&net, .Desktop, net.laptop)
	State_roomLogsTick(desktop)
	places := State_lostPlaces(desktop)
	assert(
		len(places) == 1 && places[0].deeds == {.SetAccess} && places[0].status == .Open,
		fmt.tprintf("expected one question, got %v", places),
	)
	note := State_roomLostNote(desktop, SERVER, ROOM)
	assert(note == "", note)
	assert(writes(&net, .Desktop, "goes on") != {}, "expected the desktop to write")

	roomNetAnswer(desktop, net.laptop, 0, false)
	assert(!State_roomWaits(desktop, SERVER, ROOM), "expected it to write until it is undone")
	roomNetForget(&net)
	State_roomLogsTick(desktop)
	action, _ := lastChange()
	assert(action == .SetAccess, fmt.tprintf("expected the rule changed back, got %v", action))
	roomNetChanged(&net)
	assert(
		State_roomLogVerified(desktop, SERVER, ROOM).access == .MemberInvite &&
		len(State_lostPlaces(desktop)) == 0,
		"expected the rule as it was",
	)
}

// Guarded by roomLogSendBridgeTestMutex.
@(private = "file")
asked: [dynamic; 8]struct {
	userID: int,
	since:  u64,
}

// Bob is no manager. For whom his stolen phone let in since the day that he named he asks the
// server, which does it or says why not. For all others a manager has to.
@(test)
testAMemberAsksTheServer :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	testing.cleanup(t, proc(_: rawptr) {
		roomLostHelpBridge = ClientServerTransport_removeAddedByLost
		clear(&asked)
	}, nil)
	clear(&asked)
	roomLostHelpBridge =
	proc(
		transport: ^ClientServerTransport,
		roomID, userID: int,
		lost: common.LostDevice,
	) -> bool {
		append(&asked, type_of(asked[0]){userID, lost.since})
		return true
	}
	says :: proc(state: ^State, result: common.AddedByLostResult) {
		event := ClientTransportRuntimeEvent {
			kind              = .AddedByLostAnswered,
			serverID          = SERVER,
			roomID            = ROOM,
			peerUserID        = CAROL,
			addedByLostResult = result,
		}
		roomChainTestApply(state, &event)
	}
	tower := &net.computers[.Tower]
	roomNetChange(&net, .Desktop, .SetAccess, access = .MemberInvite)
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Phone, .Add, CAROL)
	roomNetLose(&net, .Tower, net.phone)
	roomNetAnswer(tower, net.phone, CAROL, false)
	State_roomLogsTick(tower)
	note := State_roomLostNote(tower, SERVER, ROOM)
	assert(
		len(asked) == 0 &&
		note == "Only a manager can remove User 53 from #secret. You are not writing there until one does.",
		note,
	)

	// With a day.
	assert(
		State_removeLostDevice(tower, net.phone.key, 1_700_000_000) == .Done,
		"expected the day taken",
	)
	State_roomLogsTick(tower)
	assert(len(asked) == 1 && asked[0].userID == CAROL && asked[0].since == 1_700_000_000, "asked")
	// Neither answer says anything about the person: the server is asked once more, after a pause.
	for result, index in ([2]common.AddedByLostResult{.DeviceNotRemoved, .Failed}) {
		says(tower, result)
		State_roomLogsTick(tower)
		assert(len(asked) == 1 + index, "expected a pause before the next question")
		note = State_roomLostNote(tower, SERVER, ROOM)
		assert(strings.has_prefix(note, "HayChat is about to remove User 53"), note)
		tower.e2eeNowOverrideMS += 10_000
		State_roomLogsTick(tower)
		assert(len(asked) == 2 + index, "expected the server asked again")
	}
	ordered_remove(&asked, 0)
	says(tower, .AddedBefore)
	tower.e2eeNowOverrideMS += 100_000
	State_roomLogsTick(tower)
	places := State_lostPlaces(tower)
	text := State_lostAnswerText(tower, places[0])
	assert(
		len(asked) == 2 && strings.contains(text, "on the day that you named or later"),
		fmt.tprintf("expected the reason, got %q", text),
	)

	// The 90 days are not from today: they end when the computer was removed.
	assert(
		State_removeLostDevice(tower, net.phone.key, 1_650_000_000) == .Done,
		"expected another day taken",
	)
	State_roomLogsTick(tower)
	says(tower, .AddedTooLongAgo)
	text = State_lostAnswerText(tower, State_lostPlaces(tower)[0])
	assert(
		len(asked) == 3 && strings.contains(text, "90 days before the computer was removed"),
		fmt.tprintf("expected the reason, got %q", text),
	)

	// An earlier day, and the server does it.
	assert(
		State_removeLostDevice(tower, net.phone.key, 1_600_000_000) == .Done,
		"expected another day taken",
	)
	State_roomLogsTick(tower)
	assert(len(asked) == 4 && asked[3].since == 1_600_000_000, "expected the server asked again")
	says(tower, .Removed)
	assert(writes(&net, .Tower, "not yet") == {}, "expected the log to count, not the answer")
	roomNetAppend(&net, .Remove, net.carol)
	State_roomLogsTick(tower)
	keys := keysOf(.Tower)
	assert(
		len(keys) == 1 && roomNetWraps(&net, keys[0]) == {.Desktop, .Laptop, .Tower},
		"expected bob to write again, without carol",
	)
}

// The server lets this client change only so much at once, and there is much to undo. As long as a
// step shows in the log now and then, the room does not say that the server does not do it.
@(test)
testTheMinuteBeginsAgainWithEachStep :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Desktop, .SetAccess, access = .AdminInvite)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetChange(&net, .Laptop, .AddManager, CAROL)
	roomNetChange(&net, .Laptop, .SetAccess, access = .MemberInvite)
	roomNetLose(&net, .Desktop, net.laptop)
	State_roomLogsTick(desktop)
	roomNetAnswer(desktop, net.laptop, CAROL, false)
	roomNetAnswer(desktop, net.laptop, 0, false)
	isLate :: proc(desktop: ^State) -> bool {
		State_roomLogsTick(desktop)
		note := State_roomLostNote(desktop, SERVER, ROOM)
		return strings.has_prefix(note, "The server does not ")
	}
	State_roomLogsTick(desktop)
	for _ in 0 ..< 2 {
		desktop.e2eeNowOverrideMS += ROOM_UNDO_NOTE_MS - 1
		assert(!isLate(desktop), "expected it to go on")
		roomNetChanged(&net)
		assert(!isLate(desktop), "expected it to go on")
	}
	// Nothing more comes, and then the last step after all.
	desktop.e2eeNowOverrideMS += ROOM_UNDO_NOTE_MS
	assert(isLate(desktop), "expected the room to say it")
	roomNetChanged(&net)
	State_roomLogsTick(desktop)
	assert(State_roomLostNote(desktop, SERVER, ROOM) == "", "expected the note gone")
}

// The answer came from another computer: the page and the room say so, and from which one if it has
// a name, because perhaps it was not the user who gave it.
@(test)
testThePageSaysOnWhichComputerItWasSaid :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetLose(&net, .Desktop, net.laptop)
	tablet := common.DevicePublicKeyBytes{0 = 77}
	store := &State_e2eeOfServerKey(desktop, net.serverKey).store
	KeyStore_hearLostAnswer(store, {net.laptop.key, {ROOM, CAROL, {.LetIn}, true, 5}, tablet, 6})
	State_roomLostChanged(desktop)
	events := State_findRoomLog(desktop, SERVER, ROOM).events[:]
	line := events[len(events) - 2] // the last one is the removal of the laptop
	expect :: proc(desktop: ^State, line: RoomLogEventLine, page, room: string) {
		text := State_lostAnswerText(desktop, State_lostPlaces(desktop)[0])
		assert(text == page, text)
		text = State_roomLogRemovedDeviceText(desktop, SERVER, ROOM, line)
		assert(text == room, text)
	}
	expect(
		desktop,
		line,
		"It was said on another of your computers that this may stay. If that was not you, change " +
		"it here.",
		"User 53 was added by a computer that you lost. It was said on another of your computers " +
		"that this may stay.",
	)
	Config_knowDevice(&desktop.config, tablet)
	assert(State_nameDevice(desktop, tablet, "Tablet"), "expected a name")
	expect(
		desktop,
		line,
		"It was said on Tablet that this may stay. If that was not you, change it here.",
		"User 53 was added by a computer that you lost. It was said on Tablet that this may stay.",
	)
	roomNetAnswer(desktop, net.laptop, CAROL, true)
	expect(
		desktop,
		line,
		"You said that this may stay.",
		"User 53 was added by a computer that you lost. You said that this may stay.",
	)
}

// The answer came from another computer: this one leaves the change of the log to that one for a
// while, and then does it itself. It writes nothing all the time.
@(test)
testTheOthersLeaveItToTheOneThatWasAsked :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetLose(&net, .Desktop, net.laptop)
	store := &State_e2eeOfServerKey(desktop, net.serverKey).store
	told := KeyStoreLostAnswer {
		deviceKey = net.laptop.key,
		answer    = {ROOM, CAROL, {.LetIn}, false, 5},
		toldBy    = {0 = 77},
		heardAt   = ownNowMS(),
	}
	KeyStore_hearLostAnswer(store, told)
	State_roomLostChanged(desktop)
	State_roomLogsTick(desktop)
	assert(
		len(roomChainTestAppended) == 0 && writes(&net, .Desktop, "waits") == {},
		"expected it left to the other one",
	)
	store.lostAnswers[0].heardAt -= ROOM_UNDO_OTHERS_SECONDS * 1_000
	State_roomLostChanged(desktop)
	State_roomLogsTick(desktop)
	action, target := lastChange()
	assert(action == .Remove && target == CAROL, "expected it done here after a while")
}

// The logs come in any order. The rows of the page do not: they would change places under the
// pointer.
@(test)
testQuestionsAreInTheOrderOfTheRooms :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetLose(&net, .Desktop, net.laptop)
	assert(len(State_lostPlaces(desktop)) == 1, "expected one question")
	logs := State_roomLogs(desktop, SERVER)
	earlier := RoomLogRoom {
		roomID = ROOM - 1,
		status = .Verified,
	}
	earlier.state.version = 3
	earlier.lost.version, earlier.lost.revision = 3, desktop.ownDevices.lostRevision
	append(&earlier.lost.questions, State_lostPlaces(desktop)[0].question)
	append(&logs.rooms, earlier)
	places := State_lostPlaces(desktop)
	assert(
		len(places) == 2 && places[0].roomID == ROOM - 1 && places[1].roomID == ROOM,
		"expected the rooms in their order",
	)
}
