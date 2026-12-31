package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// Encrypted voice between accounts with several computers (#86 MD4, protocol 55, voice_e2ee.odin):
// the room of room_net_test.odin, in which computers join voice with real (silent) engines. An
// account is in a call with one of its computers, and a voice key still goes to every device of the
// other members, so that another one can take the call over.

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
NOW_MS :: i64(1_763_200_000_000)
@(private = "file")
Computers :: bit_set[RoomNetComputer]

// One voice control request, with owned envelope bytes.
@(private = "file")
Sent :: struct {
	request: VoiceControlRequest,
	userID:  int,
}

// Guarded by voiceControlSendBridgeTestMutex.
@(private = "file")
allSent: [dynamic]Sent

@(private = "file")
bridge :: proc(transport: ^ClientServerTransport, request: VoiceControlRequest) -> bool {
	if transport.serverID != SERVER {
		return false
	}
	copied := request
	copied.inCall = nil
	copied.envelope = slice.clone(request.envelope)
	append(&allSent, Sent{copied, transport.authenticatedUserID})
	return true
}

@(private = "file")
forgetSent :: proc() {
	for sent in allSent {
		delete(sent.request.envelope)
	}
	clear(&allSent)
}

// The net, whose computers can join voice.
@(private = "file")
begin :: proc(t: ^testing.T, net: ^RoomNet) {
	testHoldLock(t, &voiceControlSendBridgeTestMutex, proc() {
		forgetSent()
		delete(allSent)
		allSent = nil
		voiceControlSendBridge = ClientServerTransport_sendVoiceControl
	})
	voiceControlSendBridge = bridge
	roomNetBegin(t, net)
	giveVoices(net)
}

@(private = "file")
giveVoices :: proc(net: ^RoomNet) {
	for &state in net.computers {
		State_setVoiceEngineTemplate(
			&state,
			{source = {kind = .Silence}, sink = {kind = .Null}, gateMode = .VoiceActivity},
		)
		state.voice.e2ee.recordNotes = true
		state.voice.e2ee.nowOverrideMS = NOW_MS
	}
}

// Computers join, and the server names all of them to each. No key is delivered.
@(private = "file")
join :: proc(net: ^RoomNet, computers: ..RoomNetComputer) {
	for computer in computers {
		state := &net.computers[computer]
		assert(State_joinVoice(state, SERVER, ROOM), state.voice.lastError)
		event := ClientTransportRuntimeEvent {
			kind                 = .VoiceParticipants,
			serverID             = SERVER,
			roomID               = ROOM,
			voiceRecipientJoined = true,
		}
		for other in computers {
			userID := roomNetUserID(other)
			nickname := strings.clone(fmt.tprintf("user-%d", userID))
			append(
				&event.voiceParticipants,
				common.VoiceParticipant{userId = userID, nickname = nickname},
			)
		}
		roomChainTestApply(state, &event)
		assert(state.voice.status == .Joined && state.voice.engine != nil, "expected voice joined")
	}
}

// The voice keys that userID's computers sent, oldest first.
@(private = "file")
keysFrom :: proc(userID: int) -> []Sent {
	found := make([dynamic]Sent, 0, 4, context.temp_allocator)
	for sent in allSent {
		if sent.request.kind == .Key && sent.userID == userID {
			append(&found, sent)
		}
	}
	return found[:]
}

@(private = "file")
lastKey :: proc(userID: int, loc := #caller_location) -> Sent {
	found := keysFrom(userID)
	assert(len(found) > 0, fmt.tprintf("expected a voice key from user %d", userID), loc)
	return found[len(found) - 1]
}

// How often userID was asked for its key by computer's account.
@(private = "file")
requestsFrom :: proc(computer: RoomNetComputer) -> (count: int) {
	for sent in allSent {
		if sent.request.kind == .RequestKey && sent.userID == roomNetUserID(computer) {
			count += 1
		}
	}
	return
}

@(private = "file")
wrapsOf :: proc(net: ^RoomNet, sent: Sent) -> Computers {
	return roomNetWraps(net, {{bytes = sent.request.envelope}, sent.userID})
}

// The server hands computer a voice key, with its own wrap or (isBare) without one.
@(private = "file")
deliver :: proc(net: ^RoomNet, sent: Sent, computer: RoomNetComputer, isBare := false) {
	state := &net.computers[computer]
	envelope, wrap, wrapPosition, wrapPath := testEnvelopeSplitFor(
		sent.request.envelope,
		roomNetUserID(computer),
		Config_encryptionKeyID(state.config),
	)
	if isBare {
		delete(wrap)
		delete(wrapPath)
		wrap, wrapPath, wrapPosition = nil, nil, 0
	}
	event := ClientTransportRuntimeEvent {
		kind = .VoiceKeyReceived,
		serverID = SERVER,
		roomID = ROOM,
		voiceKey = common.ServerVoiceKeyPayload {
			roomId = ROOM,
			senderId = sent.userID,
			epoch = sent.request.epoch,
			voiceSessionId = sent.request.voiceSessionID,
			generation = sent.request.generation,
			createdAt = sent.request.createdAt,
			logHash = sent.request.logHash,
			signer = sent.request.signer,
			envelope = envelope,
			wrap = wrap,
			wrapPosition = wrapPosition,
			wrapPath = wrapPath,
		},
	}
	roomChainTestApply(state, &event)
}

// A voice key as computer's device would make it by hand: the zero value of a field is what an
// honest one has.
@(private = "file")
Made :: struct {
	session:    u8,
	generation: u32,
	epoch:      int,
	logHash:    Maybe(common.RoomLogHash),
	signedAs:   Maybe(common.MessageSigningKey),
	createdAt:  i64, // Seconds after now
}

@(private = "file")
seal :: proc(net: ^RoomNet, by: RoomNetComputer, to: Computers, made: Made) -> Sent {
	epoch := made.epoch != 0 ? made.epoch : ROOM_NET_EPOCH
	honest, _ := State_roomLogHashAt(&net.computers[.Desktop], SERVER, ROOM, epoch)
	signingKey := made.signedAs.? or_else roomNetSigningKey(net, by)
	request := VoiceControlRequest {
		kind       = .Key,
		roomID     = ROOM,
		epoch      = epoch,
		generation = made.generation,
		createdAt  = NOW_MS / 1000 + made.createdAt,
		logHash    = made.logHash.? or_else honest,
		signer     = common.MessageSigningKey_signer(signingKey),
	}
	request.voiceSessionID[0] = made.session
	recipients := make([dynamic]common.EnvelopeRecipient, 0, 5, context.temp_allocator)
	for computer in to {
		userID := roomNetUserID(computer)
		append(&recipients, testEnvelopeRecipient(&net.computers[computer], userID))
	}
	key := common.VoiceKey{}
	key[0], key[1] = made.session, u8(made.generation)
	data := e2eeEnvelopeBufferMake(len(recipients), common.VOICE_KEY_PLAINTEXT_SIZE)
	defer e2eeEnvelopeBufferFree(data)
	size, err := common.sealVoiceKey(
		{
			serverIdentityPublicKey = net.serverKey,
			roomID = ROOM,
			epoch = epoch,
			senderUserID = roomNetUserID(by),
			voiceSessionID = request.voiceSessionID,
			generation = made.generation,
			createdAtUnix = request.createdAt,
			logHash = request.logHash,
		},
		key,
		recipients[:],
		signingKey,
		data,
	)
	assert(err == .None, fmt.tprintf("expected the voice key sealed, got %v", err))
	request.envelope = slice.clone(data[:size], context.temp_allocator)
	return {request, roomNetUserID(by)}
}

@(private = "file")
lastNote :: proc(net: ^RoomNet, computer: RoomNetComputer, kind: VoiceKeyNoteKind) -> VoiceKeyNote {
	notes := net.computers[computer].voice.e2ee.notes[:]
	#reverse for note in notes {
		if note.kind == kind {
			return note
		}
	}
	return {}
}

// The keys in computer's engine for userID.
@(private = "file")
heard :: proc(net: ^RoomNet, computer: RoomNetComputer, userID: int) -> VoiceEngineSpeakerKeys {
	engine := net.computers[computer].voice.engine
	sync.mutex_lock(&engine.keyMutex)
	defer sync.mutex_unlock(&engine.keyMutex)
	for keys in engine.speakerKeys[:engine.speakerKeyCount] {
		if int(keys.userID) == userID {
			return keys
		}
	}
	return {}
}

// The key that computer's engine sends under.
@(private = "file")
spoken :: proc(net: ^RoomNet, computer: RoomNetComputer) -> VoiceEngineKey {
	engine := net.computers[computer].voice.engine
	sync.mutex_lock(&engine.keyMutex)
	defer sync.mutex_unlock(&engine.keyMutex)
	return engine.sendKey
}

// computer gets sent and refuses it for refusal.
@(private = "file")
expectRefused :: proc(
	net: ^RoomNet,
	computer: RoomNetComputer,
	sent: Sent,
	refusal: VoiceKeyRefusal,
	what: string,
	loc := #caller_location,
) {
	e2ee := &net.computers[computer].voice.e2ee
	before := e2ee.stats.refused[refusal]
	deliver(net, sent, computer)
	assert(
		e2ee.stats.refused[refusal] == before + 1 && len(e2ee.pending) == 0,
		fmt.tprintf("%s: expected %v, got %v", what, refusal, e2ee.notes[:]),
		loc,
	)
}

// A voice key goes to every device of the other members and is heard as the device's that made it.
// When another device of the account takes the call over, its key follows.
@(test)
testVoiceKeysForEveryDevice :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	join(&net, .Laptop, .Tower)
	laptops, towers := lastKey(ALICE), lastKey(BOB)
	assert(
		wrapsOf(&net, laptops) == {.Tower, .Phone, .Carol} &&
		wrapsOf(&net, towers) == {.Desktop, .Laptop, .Carol},
		fmt.tprintf("got %v and %v", wrapsOf(&net, laptops), wrapsOf(&net, towers)),
	)
	tower := &net.computers[.Tower]
	deliver(&net, laptops, .Tower)
	deliver(&net, towers, .Laptop)
	speaker := tower.voice.e2ee.speakers[0]
	assert(
		speaker.userID == ALICE &&
		speaker.current.deviceKey == net.laptop.key &&
		heard(&net, .Tower, ALICE).current == spoken(&net, .Laptop) &&
		heard(&net, .Laptop, BOB).current == spoken(&net, .Tower),
		"expected each to hear the other",
	)

	// Alice's desktop takes over.
	State_leaveVoice(&net.computers[.Laptop])
	net.computers[.Desktop].voice.e2ee.nowOverrideMS += 5_000
	join(&net, .Desktop)
	desktops := lastKey(ALICE)
	assert(wrapsOf(&net, desktops) == {.Tower, .Phone, .Carol}, "expected the same devices")
	deliver(&net, desktops, .Tower)
	speaker = tower.voice.e2ee.speakers[0]
	keys := heard(&net, .Tower, ALICE)
	assert(
		speaker.current.deviceKey == net.alice.first.key &&
		speaker.previous.deviceKey == net.laptop.key &&
		keys.current == spoken(&net, .Desktop) &&
		keys.previous.set,
		"expected the desktop heard, and the laptop's last frames",
	)

	// The laptop is removed while its last key is still there: only that one goes.
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Tower)
	keys = heard(&net, .Tower, ALICE)
	assert(
		keys.current == spoken(&net, .Desktop) && !keys.previous.set,
		"expected the desktop still heard, and nothing of the laptop",
	)
}

// Whoever hears that a member removed a device stops using the key that this device has, at the
// same version of the log, and does not hear it any more.
@(test)
testVoiceRemovalChangesTheKey :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	join(&net, .Laptop, .Tower, .Carol)
	deliver(&net, lastKey(ALICE), .Tower)
	deliver(&net, lastKey(ALICE), .Carol)
	deliver(&net, lastKey(CAROL), .Tower)
	first := lastKey(BOB).request
	assert(heard(&net, .Tower, ALICE).current.set, "expected the laptop heard")
	forgetSent()

	// Alice's keys are asked for first, because what the desktop signed before counts for nothing
	// now. Until they are here nothing is sent.
	tower := &net.computers[.Tower]
	roomNetRemoveLaptop(&net)
	roomNetLearn(&net, .Tower)
	assert(
		!spoken(&net, .Tower).set && len(keysFrom(BOB)) == 0 && tower.voice.e2ee.rotatePending,
		"expected no frame under the key that the laptop has",
	)
	keys := heard(&net, .Tower, ALICE)
	assert(!keys.current.set && !keys.previous.set, "expected the laptop not heard any more")
	assert(heard(&net, .Tower, CAROL).current.set, "expected carol still heard")
	roomNetKeys(&net, tower)
	next := lastKey(BOB)
	note := lastNote(&net, .Tower, .Sent)
	assert(
		len(keysFrom(BOB)) == 1 &&
		wrapsOf(&net, next) == {.Desktop, .Carol} &&
		next.request.epoch == ROOM_NET_EPOCH &&
		next.request.generation == first.generation + 1 &&
		note.rotation == .Removal &&
		VOICE_KEY_ROTATION_NAMES[note.rotation] == "removal",
		fmt.tprintf("expected a key without the laptop, got %v, %v", wrapsOf(&net, next), note),
	)
	assert(spoken(&net, .Tower).generation == next.request.generation, "expected it in use")

	// Its next keys are refused, whatever they say, and the person can come back with another one.
	expectRefused(
		&net,
		.Tower,
		seal(&net, .Laptop, {.Tower}, {session = 9, createdAt = 1}),
		.RemovedDevice,
		"another session",
	)
	expectRefused(
		&net,
		.Tower,
		seal(&net, .Laptop, {.Tower}, {session = 9, logHash = common.RoomLogHash{0 = 1}}),
		.RemovedDevice,
		"another log",
	)
	assert(
		VOICE_KEY_REFUSAL_NAMES[.RemovedDevice] == "removed_device" &&
		State_findRoomLog(tower, SERVER, ROOM).status == .Verified,
		"expected the room to go on",
	)
	deliver(&net, seal(&net, .Desktop, {.Tower}, {session = 8, createdAt = 1}), .Tower)
	assert(heard(&net, .Tower, ALICE).current.set, "expected alice's desktop heard")

	// Carol has not heard of it.
	assert(
		len(keysFrom(CAROL)) == 0 && heard(&net, .Carol, ALICE).current.set,
		"expected nothing changed for carol",
	)
}

// When the log has gone on without the removal, whoever knows of it sends no frame until the log
// shows it (D34).
@(test)
testVoiceWaitsForTheLogToShowARemoval :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	join(&net, .Desktop, .Tower)
	roomNetRemoveLaptop(&net)
	// Alice's desktop too: whoever signs for a removal has made new keys.
	roomNetLearn(&net, .Desktop, .Tower)
	tower := &net.computers[.Tower]
	roomNetKeys(&net, tower)
	assert(spoken(&net, .Tower).set, "expected a key at the same version")
	forgetSent()

	list := net.aliceList
	roomNetAppend(&net, .Remove, net.carol)
	assert(
		!spoken(&net, .Tower).set && len(keysFrom(BOB)) == 0 && tower.voice.e2ee.rotatePending,
		"expected no key while the log does not show the removal",
	)
	// Nothing makes one meanwhile.
	tower.voice.e2ee.nowOverrideMS += 60_000
	State_voiceE2EETick(tower)
	State_voiceE2EEReceiveRequest(tower, SERVER, ROOM, ALICE)
	roomNetKeys(&net, tower)
	assert(!spoken(&net, .Tower).set && len(keysFrom(BOB)) == 0, "expected none")

	roomNetAppend(&net, .SetDevices, net.alice, list)
	sent := keysFrom(BOB)
	assert(
		len(sent) == 1 &&
		wrapsOf(&net, sent[0]) == {.Desktop} &&
		sent[0].request.epoch == ROOM_NET_EPOCH + 2 &&
		spoken(&net, .Tower).set,
		"expected a key for the rest at the version that shows it",
	)
}

// While the user has not said whether those may stay whom a lost computer let in, and until they
// are gone, nobody in the call gets a key (D33).
@(test)
testVoiceWaitsForTheWordOnALostComputer :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	desktop := &net.computers[.Desktop]
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	join(&net, .Desktop, .Tower, .Carol)
	assert(spoken(&net, .Desktop).set, "expected a key while nothing is known")
	roomNetLose(&net, .Desktop, net.laptop)
	State_roomLogsTick(desktop)
	forgetSent()
	State_voiceE2EEReceiveRequest(desktop, SERVER, ROOM, BOB)
	desktop.voice.e2ee.nowOverrideMS += 60_000
	State_voiceE2EETick(desktop)
	assert(
		!spoken(&net, .Desktop).set &&
		len(keysFrom(ALICE)) == 0 &&
		desktop.voice.e2ee.rotatePending,
		"expected nothing said while the question is open",
	)
	assert(spoken(&net, .Tower).set, "expected bob to go on")

	roomNetAnswer(desktop, net.laptop, CAROL, false)
	State_roomLogsTick(desktop)
	assert(!spoken(&net, .Desktop).set, "expected nothing said while carol is there")
	forgetSent()
	roomNetChanged(&net)
	State_roomLogsTick(desktop)
	sent := keysFrom(ALICE)
	assert(len(sent) > 0 && spoken(&net, .Desktop).set, "expected a key once she is gone")
	for envelope in sent {
		wraps := wrapsOf(&net, envelope)
		assert(
			wraps == {.Tower, .Phone},
			fmt.tprintf("expected none for carol and the laptop, got %v", wraps),
		)
	}
}

// Who may speak: a device that the log has at the key's version, whose maker has the same log.
@(test)
testVoiceKeysNameTheirDeviceAndTheLog :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	join(&net, .Laptop, .Tower)
	tower := &net.computers[.Tower]
	OTHER :: common.RoomLogHash {
		0 = 1,
	}

	// Another device's name under the laptop's signature.
	borrowed := roomNetSigningKey(&net, .Laptop)
	sent := seal(&net, .Laptop, {.Tower}, {session = 1})
	sent.request.signer = common.MessageSigningKey_signer(roomNetSigningKey(&net, .Desktop))
	expectRefused(&net, .Tower, sent, .Failed, "another device named")
	assert(lastNote(&net, .Tower, .Refused).error == .BadSignature, "expected a bad signature")

	// A device that alice's lists have and the log does not.
	tablet := TestDeviceAccount_add(&net.alice, 1_600)
	net.aliceList = TestDeviceAccount_list(net.alice, 1_600)
	tablets := borrowed
	tablets.privateKey = tablet.privateKey
	tablets.accountKey = common.IdentityPublicKeyBytes(net.alice.first.key)
	tablets.lists = testListNames(net.aliceList)
	late := seal(&net, .Laptop, {.Tower}, {session = 2, signedAs = tablets})
	deliver(&net, late, .Tower)
	assert(len(tower.voice.e2ee.pending) == 1, "expected it held while the lists are fetched")
	roomNetLearn(&net, .Tower)
	roomNetKeys(&net, tower)
	assert(
		len(tower.voice.e2ee.pending) == 0 &&
		lastNote(&net, .Tower, .Refused).refusal == .NotMember &&
		!heard(&net, .Tower, ALICE).current.set,
		fmt.tprintf("expected a device outside the log refused, got %v", tower.voice.e2ee.notes[:]),
	)

	// The laptop's own key is good, and one from another log ends the room for the tower.
	deliver(&net, seal(&net, .Laptop, {.Tower}, {session = 3}), .Tower)
	assert(heard(&net, .Tower, ALICE).current.set, "expected the laptop heard")
	assert(State_findRoomLog(tower, SERVER, ROOM).status == .Verified, "expected the room to go on")
	expectRefused(
		&net,
		.Tower,
		seal(&net, .Laptop, {.Tower}, {session = 3, generation = 1, logHash = OTHER}),
		.LogFailed,
		"another log",
	)
	assert(
		State_findRoomLog(tower, SERVER, ROOM).status == .Failed &&
		!spoken(&net, .Tower).set &&
		!heard(&net, .Tower, ALICE).current.set,
		"expected no voice with a log that is not the others'",
	)
}

// Another log from a device whose lists are not all here proves nothing yet: the key waits.
@(test)
testVoiceKeysOfAnotherLogWaitForDeviceLists :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	for isRemoved in ([]bool{true, false}) {
		net: RoomNet
		if isRemoved {
			begin(t, &net)
		} else {
			roomNetMake(&net)
			giveVoices(&net)
		}
		defer roomNetEnd(&net)
		join(&net, .Laptop, .Tower)
		tower := &net.computers[.Tower]
		tablet := TestDeviceAccount_add(&net.alice, 1_600)
		_ = tablet
		if isRemoved {
			roomNetRemoveLaptop(&net)
		} else {
			net.aliceList = TestDeviceAccount_list(net.alice, 1_600)
		}
		laptops := roomNetSigningKey(&net, .Laptop)
		laptops.lists = testListNames(net.aliceList)
		OTHER :: common.RoomLogHash {
			0 = 1,
		}
		made := Made{session = 4, logHash = OTHER, signedAs = laptops}
		deliver(&net, seal(&net, .Laptop, {.Tower}, made), .Tower)
		assert(
			len(tower.voice.e2ee.pending) == 1 &&
			State_findRoomLog(tower, SERVER, ROOM).status == .Verified,
			"expected the key held, and the room to go on",
		)
		roomNetLearn(&net, .Tower)
		roomNetKeys(&net, tower)
		status := State_findRoomLog(tower, SERVER, ROOM).status
		refusal := lastNote(&net, .Tower, .Refused).refusal
		assert(
			len(tower.voice.e2ee.pending) == 0 &&
			status == (isRemoved ? RoomLogStatus.Verified : .Failed) &&
			refusal == (isRemoved ? VoiceKeyRefusal.RemovedDevice : .LogFailed),
			fmt.tprintf("removed %v: got %v, %v", isRemoved, status, refusal),
		)
	}
}

// A key without a wrap for this device may come again with it, and is asked for once.
@(test)
testVoiceKeyWithoutAWrapIsAskedForOnce :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	join(&net, .Laptop, .Tower)
	tower := &net.computers[.Tower]
	sent := lastKey(ALICE)
	waitAndTick :: proc(state: ^State) {
		state.voice.e2ee.nowOverrideMS += VOICE_KEY_MISSING_REQUEST_MS
		State_voiceE2EETick(state)
		State_voiceE2EETick(state)
	}
	State_voiceE2EETick(tower)
	deliver(&net, sent, .Tower, isBare = true)
	assert(lastNote(&net, .Tower, .Refused).refusal == .NoWrap, "expected no wrap")
	assert(requestsFrom(.Tower) == 0, "expected no request at once")
	waitAndTick(tower)
	assert(requestsFrom(.Tower) == 1, fmt.tprintf("got %d requests", requestsFrom(.Tower)))
	deliver(&net, sent, .Tower, isBare = true)
	waitAndTick(tower)
	assert(requestsFrom(.Tower) == 1, "expected no request for each of them")
	deliver(&net, sent, .Tower)
	assert(
		heard(&net, .Tower, ALICE).current == spoken(&net, .Laptop),
		"expected the same key to count once its wrap is here",
	)
	waitAndTick(tower)
	assert(requestsFrom(.Tower) == 1, "expected nothing asked for with a key in use")

	// The next one without a wrap is asked for although an older one is in use: the speaker's
	// frames come under the new one.
	State_voiceE2EERotate(&net.computers[.Laptop], .Timer)
	deliver(&net, lastKey(ALICE), .Tower, isBare = true)
	assert(heard(&net, .Tower, ALICE).current.set, "expected the older key kept")
	waitAndTick(tower)
	waitAndTick(tower)
	assert(requestsFrom(.Tower) == 2, fmt.tprintf("got %d requests", requestsFrom(.Tower)))
}

// Whoever could not get a wrap gets one as soon as there is a key to seal it to, and a member's
// question is never lost: it asks only once.
@(test)
testVoiceKeyGoesToWhoeverLacksIt :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	net: RoomNet
	begin(t, &net)
	defer roomNetEnd(&net)
	laptop := &net.computers[.Laptop]
	e2ee := &laptop.voice.e2ee
	SECOND :: i64(1_000)
	sentFor :: proc(net: ^RoomNet, count: int, rotation: VoiceKeyRotation) -> bool {
		note := lastNote(net, .Laptop, .Sent)
		return len(keysFrom(ALICE)) == count && note.rotation == rotation
	}

	// Bob's phone has not signed its key again yet.
	bobs := roomNetBundles(&net, BOB)
	assert(len(bobs) == 2, fmt.tprintf("expected two bundles, got %d", len(bobs)))
	phones, _, _ := Config_encryptionKey(net.computers[.Phone].config)
	towers := make([dynamic]common.UserKeyBundle, 0, 1, context.temp_allocator)
	for bundle in bobs {
		if bundle.encryptionPublicKey != phones.publicKey {
			append(&towers, bundle)
		}
	}
	roomChainTestAnswer(laptop, BOB, towers[:], net.bobList)
	join(&net, .Laptop, .Tower)
	assert(
		wrapsOf(&net, lastKey(ALICE)) == {.Tower, .Carol},
		fmt.tprintf("expected none for the phone, got %v", wrapsOf(&net, lastKey(ALICE))),
	)
	forgetSent()
	roomNetKeys(&net, laptop)
	assert(
		sentFor(&net, 1, .ParticipantKey) &&
		wrapsOf(&net, lastKey(ALICE)) == {.Tower, .Phone, .Carol},
		"expected a key for the phone as well",
	)
	roomNetKeys(&net, laptop)
	State_voiceE2EETick(laptop)
	assert(len(keysFrom(ALICE)) == 1, "expected nothing more for the same keys")

	// The first question is answered at once, and the next ones together after the interval.
	State_voiceE2EEReceiveRequest(laptop, SERVER, ROOM, BOB)
	assert(sentFor(&net, 2, .Request), "expected the first question answered")
	e2ee.nowOverrideMS += 4 * SECOND
	State_voiceE2EEReceiveRequest(laptop, SERVER, ROOM, BOB)
	State_voiceE2EEReceiveRequest(laptop, SERVER, ROOM, CAROL)
	State_voiceE2EETick(laptop)
	assert(len(keysFrom(ALICE)) == 2, "expected at most one in ten seconds")
	e2ee.nowOverrideMS += 6 * SECOND
	State_voiceE2EETick(laptop)
	State_voiceE2EETick(laptop)
	assert(sentFor(&net, 3, .Request), "expected the questions answered, once")

	// A key for another reason answers it as well.
	State_voiceE2EEReceiveRequest(laptop, SERVER, ROOM, BOB)
	assert(len(keysFrom(ALICE)) == 3, "expected this one to wait")
	State_voiceE2EERotate(laptop, .Timer)
	e2ee.nowOverrideMS += 20 * SECOND
	State_voiceE2EETick(laptop)
	assert(sentFor(&net, 4, .Timer), "expected no key more than that one")
}
