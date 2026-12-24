#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "opus"
import SDL "vendor:sdl3"

voiceControlSendBridgeTestMutex: sync.Mutex
VOICE_CONTROL_TEST_CAPACITY :: 64
voiceControlTestRequests: [VOICE_CONTROL_TEST_CAPACITY]VoiceControlRequest
voiceControlTestCount: int
voiceControlTestReturnValue: bool

voiceControlSendBridgeTestStub :: proc(
	transport: ^ClientServerTransport,
	request: VoiceControlRequest,
) -> bool {
	if voiceControlTestCount < VOICE_CONTROL_TEST_CAPACITY {
		voiceControlTestRequests[voiceControlTestCount] = request
	}
	voiceControlTestCount += 1
	return voiceControlTestReturnValue
}

// Swaps in the stub; call with the mutex held and run testVoiceControlRestore when done.
@(private = "file")
testVoiceControlUseStub :: proc() {
	voiceControlTestCount = 0
	voiceControlTestReturnValue = true
	voiceControlSendBridge = voiceControlSendBridgeTestStub
}

@(private = "file")
testVoiceControlRestore :: proc() {
	voiceControlSendBridge = ClientServerTransport_sendVoiceControl
}

// The last request sent, or a zero request when none was.
@(private = "file")
testVoiceLastRequest :: proc() -> VoiceControlRequest {
	if voiceControlTestCount == 0 || voiceControlTestCount > VOICE_CONTROL_TEST_CAPACITY {
		return {}
	}
	return voiceControlTestRequests[voiceControlTestCount - 1]
}

TEST_VOICE_SELF_USER_ID :: 3

// A state signed in as user 3 on serverID, whose engines use silence and a null sink, so a
// join starts a real (quiet) engine thread with no audio device.
@(private = "file")
testVoiceState :: proc(serverID: int) -> State {
	server := Server {
		id   = serverID,
		name = fmt.tprintf("Voice %d", serverID),
		host = "localhost",
		port = 1,
	}
	state := testUpdateStateForServer(server)
	testApplyConnected(&state, serverID, TEST_VOICE_SELF_USER_ID)
	State_setVoiceEngineTemplate(
		&state,
		{source = {kind = .Silence}, sink = {kind = .Null}, gateMode = .VoiceActivity},
	)
	return state
}

// A participant list as this session would get it when it is one of the participants
// whenever the list names this user, the common case of a single device.
@(private = "file")
testApplyVoiceParticipants :: proc(state: ^State, serverID, roomID: int, userIDs: ..int) {
	recipientJoined := false
	for userID in userIDs {
		if userID == TEST_VOICE_SELF_USER_ID {
			recipientJoined = true
		}
	}
	testApplyVoiceParticipantsFor(state, serverID, roomID, recipientJoined, ..userIDs)
}

// A participant list with the server's per-session flag given explicitly, for the case where
// the list names this user on another device (recipientJoined false).
@(private = "file")
testApplyVoiceParticipantsFor :: proc(
	state: ^State,
	serverID, roomID: int,
	recipientJoined: bool,
	userIDs: ..int,
) {
	event := ClientTransportRuntimeEvent {
		kind                 = .VoiceParticipants,
		serverID             = serverID,
		roomID               = roomID,
		voiceRecipientJoined = recipientJoined,
	}
	for userID in userIDs {
		append(
			&event.voiceParticipants,
			common.VoiceParticipant {
				userId = userID,
				nickname = strings.clone(fmt.tprintf("user-%d", userID)),
			},
		)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
testApplyVoiceReason :: proc(
	state: ^State,
	kind: ClientTransportRuntimeEventKind,
	serverID, roomID: int,
	reason: string,
) {
	event := ClientTransportRuntimeEvent {
		kind     = kind,
		serverID = serverID,
		roomID   = roomID,
		message  = strings.clone(reason),
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
testApplyDisconnected :: proc(state: ^State, serverID: int) {
	event := ClientTransportRuntimeEvent {
		kind     = .Disconnected,
		serverID = serverID,
		message  = strings.clone("connection lost"),
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
testVoiceTransportEngine :: proc(state: ^State, serverID: int) -> ^VoiceEngine {
	index := State_selectedTransportIndexForServerID(state^, serverID)
	return index < 0 ? nil : state.serverTransports[index].voice.engine
}

// Joining sends ClientJoinVoice and waits: only a participant list for that room that names
// this user makes it Joined and starts the engine, bound to the transport. Mute and deafen
// reach the engine and the server; leave tells the server and tears the engine down.
@(test)
testVoiceJoinMuteDeafenAndLeaveDriveTheState :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(921)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	testing.expect(t, State_joinVoice(&state, 921, 2), "expected the join to go out")
	join := testVoiceLastRequest()
	testing.expectf(
		t,
		voiceControlTestCount == 1 && join.kind == .Join && join.roomID == 2 && !join.muted,
		"expected ClientJoinVoice{2}, got %d requests, last %v",
		voiceControlTestCount,
		join,
	)
	testing.expect(
		t,
		state.voice.status == .Joining &&
		state.voice.serverID == 921 &&
		state.voice.roomID == 2 &&
		state.voice.wantVoiceRoomID == 2 &&
		state.voice.engine == nil,
		"expected Joining room 2 with no engine yet",
	)

	// Someone else's list for the room, and our own for another room, do not complete it.
	testApplyVoiceParticipants(&state, 921, 2, 9)
	testApplyVoiceParticipants(&state, 921, 5, TEST_VOICE_SELF_USER_ID)
	testing.expect(t, state.voice.status == .Joining, "expected to wait for a list naming us")
	testing.expect(
		t,
		len(State_voiceRoomParticipants(&state, 921, 2)) == 1 &&
		len(State_voiceRoomParticipants(&state, 921, 5)) == 1,
		"expected both rooms' participants kept for the sidebar",
	)

	testApplyVoiceParticipants(&state, 921, 2, 9, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joined &&
		state.voice.engine != nil &&
		VoiceEngine_isRunning(state.voice.engine),
		"expected Joined with a running engine",
	)
	testing.expect(
		t,
		testVoiceTransportEngine(&state, 921) == state.voice.engine &&
		state.serverTransports[0].voice.roomID == 2,
		"expected the engine bound to the transport for room 2",
	)
	testing.expect(
		t,
		len(State_voiceRoomParticipants(&state, 921, 2)) == 2,
		"expected the new list to replace the old one",
	)

	State_setVoiceMuted(&state, true)
	muted := testVoiceLastRequest()
	testing.expect(
		t,
		voiceControlTestCount == 2 && muted.kind == .State && muted.muted && !muted.deafened,
		"expected ClientVoiceState{muted}",
	)
	testing.expect(
		t,
		sync.atomic_load(&state.voice.engine.muted),
		"expected the engine's gate muted at once",
	)
	State_setVoiceDeafened(&state, true)
	deafened := testVoiceLastRequest()
	testing.expect(
		t,
		voiceControlTestCount == 3 && deafened.kind == .State && deafened.muted &&
		deafened.deafened,
		"expected ClientVoiceState{muted, deafened}",
	)
	testing.expect(
		t,
		sync.atomic_load(&state.voice.engine.deafened),
		"expected the engine's playback deafened at once",
	)
	State_setVoiceMuted(&state, true)
	testing.expect(t, voiceControlTestCount == 3, "expected no request for an unchanged mute")

	State_leaveVoice(&state)
	testing.expect(
		t,
		voiceControlTestCount == 4 && testVoiceLastRequest().kind == .Leave,
		"expected ClientLeaveVoice",
	)
	testing.expect(
		t,
		state.voice.status == .Idle &&
		state.voice.engine == nil &&
		state.voice.wantVoiceRoomID == 0 &&
		testVoiceTransportEngine(&state, 921) == nil,
		"expected Idle with the engine unbound and gone",
	)
	// Mute and deafen are the user's choices: they stay, and nothing is sent while idle.
	State_setVoiceDeafened(&state, false)
	testing.expect(
		t,
		voiceControlTestCount == 4 && state.voice.muted && !state.voice.deafened,
		"expected local changes only while not in voice",
	)
	testing.expect(t, State_joinVoice(&state, 921, 2), "expected a second join")
	testing.expect(
		t,
		testVoiceLastRequest().kind == .Join && testVoiceLastRequest().muted,
		"expected the join to carry the mute",
	)

	// An empty list means nobody is left in that room's voice.
	testApplyVoiceParticipants(&state, 921, 5)
	testing.expect(
		t,
		State_voiceRoomParticipants(&state, 921, 5) == nil,
		"expected an empty list to remove the room's participants",
	)
}

// Joining another room leaves the current one first, on whichever server it is.
@(test)
testVoiceJoinLeavesTheCurrentRoomFirst :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(922)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	_ = State_joinVoice(&state, 922, 2)
	testApplyVoiceParticipants(&state, 922, 2, TEST_VOICE_SELF_USER_ID)
	testing.expect(t, state.voice.status == .Joined, "expected Joined in room 2")
	testing.expect(t, State_joinVoice(&state, 922, 4), "expected the switch to go out")
	testing.expectf(
		t,
		voiceControlTestCount == 3 &&
		voiceControlTestRequests[1].kind == .Leave &&
		voiceControlTestRequests[2].kind == .Join &&
		voiceControlTestRequests[2].roomID == 4,
		"expected Leave then Join{4}, got %d requests",
		voiceControlTestCount,
	)
	testing.expect(
		t,
		state.voice.status == .Joining &&
		state.voice.roomID == 4 &&
		state.voice.engine == nil &&
		testVoiceTransportEngine(&state, 922) == nil,
		"expected Joining room 4 with the old engine gone",
	)
	// The participant update for the old room that the server sends after the leave does
	// not touch the new join.
	testApplyVoiceParticipants(&state, 922, 2, 9)
	testing.expect(t, state.voice.status == .Joining, "expected still Joining room 4")
}

// A rejected join and a server-side removal end voice with the server's reason and clear the
// want, so a reconnect does not join again. A deleted room does the same.
@(test)
testVoiceRejectionRemovalAndDeletionClearTheWant :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(923)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	_ = State_joinVoice(&state, 923, 2)
	testApplyVoiceReason(&state, .VoiceJoinRejected, 923, 7, "not for this room")
	testing.expect(t, state.voice.status == .Joining, "expected a rejection for room 7 ignored")
	testApplyVoiceReason(&state, .VoiceJoinRejected, 923, 2, "voice room is full")
	testing.expectf(
		t,
		state.voice.status == .Idle &&
		state.voice.wantVoiceRoomID == 0 &&
		state.voice.serverID == 0 &&
		state.voice.lastError == "voice room is full",
		"expected Idle with the reason and no want, got %v %d %q",
		state.voice.status,
		state.voice.wantVoiceRoomID,
		state.voice.lastError,
	)

	_ = State_joinVoice(&state, 923, 2)
	testing.expect(t, state.voice.lastError == "", "expected a new join to clear the error")
	testApplyVoiceParticipants(&state, 923, 2, TEST_VOICE_SELF_USER_ID)
	testApplyVoiceReason(&state, .VoiceLeft, 923, 2, "removed from the room")
	testing.expect(
		t,
		state.voice.status == .Idle &&
		state.voice.wantVoiceRoomID == 0 &&
		state.voice.engine == nil &&
		testVoiceTransportEngine(&state, 923) == nil &&
		state.voice.lastError == "removed from the room",
		"expected the removal to stop the engine, clear the want and keep the reason",
	)

	// Deletion: ServerVoiceLeft arrives first, then ServerDeleteRoom; either alone ends it.
	_ = State_joinVoice(&state, 923, 3)
	testApplyVoiceParticipants(&state, 923, 3, TEST_VOICE_SELF_USER_ID, 9)
	testing.expect(t, state.voice.status == .Joined, "expected Joined in room 3")
	testApplyVoiceReason(&state, .VoiceLeft, 923, 3, "the room was deleted")
	testApplyRoomEvent(&state, .RoomDeleted, 923, 3)
	testing.expect(
		t,
		state.voice.status == .Idle &&
		state.voice.wantVoiceRoomID == 0 &&
		State_voiceRoomParticipants(&state, 923, 3) == nil &&
		state.voice.lastError == "the room was deleted",
		"expected the deleted room's voice and participants gone",
	)
	_ = State_joinVoice(&state, 923, 4)
	testApplyVoiceParticipants(&state, 923, 4, TEST_VOICE_SELF_USER_ID)
	testApplyRoomEvent(&state, .RoomDeleted, 923, 4)
	testing.expect(
		t,
		state.voice.status == .Idle && state.voice.engine == nil,
		"expected a deletion without ServerVoiceLeft to end voice too",
	)
}

// Losing the session stops the engine and drops that server's participant lists but keeps
// the want; the next Connected joins the same room again with the current mute and deafen.
@(test)
testVoiceReconnectRejoinsTheWantedRoom :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(924)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	_ = State_joinVoice(&state, 924, 2)
	testApplyVoiceParticipants(&state, 924, 2, TEST_VOICE_SELF_USER_ID, 9)
	testApplyVoiceParticipants(&state, 924, 6, 9)
	State_setVoiceDeafened(&state, true)
	testing.expect(t, state.voice.status == .Joined, "expected Joined before the drop")

	testApplyDisconnected(&state, 924)
	testing.expect(
		t,
		state.voice.status == .Idle &&
		state.voice.engine == nil &&
		testVoiceTransportEngine(&state, 924) == nil &&
		state.voice.wantVoiceRoomID == 2 &&
		state.voice.serverID == 924,
		"expected the engine gone and the want kept",
	)
	testing.expect(
		t,
		State_voiceRoomParticipants(&state, 924, 2) == nil &&
		State_voiceRoomParticipants(&state, 924, 6) == nil,
		"expected the server's stale participant lists dropped",
	)
	requestsBefore := voiceControlTestCount
	testing.expect(
		t,
		!State_joinVoice(&state, 924, 5) && voiceControlTestCount == requestsBefore,
		"expected no join while disconnected",
	)
	testing.expect(
		t,
		state.voice.wantVoiceRoomID == 2,
		"expected a refused join to keep the want",
	)

	testApplyConnected(&state, 924, TEST_VOICE_SELF_USER_ID)
	rejoin := testVoiceLastRequest()
	testing.expectf(
		t,
		voiceControlTestCount == requestsBefore + 1 &&
		rejoin.kind == .Join &&
		rejoin.roomID == 2 &&
		rejoin.deafened,
		"expected Connected to re-join room 2 deafened, got %v",
		rejoin,
	)
	testing.expect(t, state.voice.status == .Joining, "expected Joining after the re-join")
	testApplyVoiceParticipants(&state, 924, 2, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joined &&
		state.voice.engine != nil &&
		sync.atomic_load(&state.voice.engine.deafened),
		"expected Joined again with a new, deafened engine",
	)

	// After an explicit leave a reconnect joins nothing.
	State_leaveVoice(&state)
	testApplyDisconnected(&state, 924)
	requestsBefore = voiceControlTestCount
	testApplyConnected(&state, 924, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		voiceControlTestCount == requestsBefore && state.voice.status == .Idle,
		"expected no re-join after a leave",
	)
}

// An engine that cannot open (here a file source that does not exist) makes voice
// Unavailable with the engine's error, leaves the server's voice, and leaves chat alone. A
// later join can try again.
@(test)
testVoiceIsUnavailableWhenTheEngineCannotStart :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(925)
	defer State_deinit(&state)
	State_setVoiceEngineTemplate(
		&state,
		{source = {kind = .File, path = "/nonexistent/haychat-voice.f32"}, sink = {kind = .Null}},
	)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	_ = State_joinVoice(&state, 925, 2)
	testApplyVoiceParticipants(&state, 925, 2, TEST_VOICE_SELF_USER_ID)
	testing.expectf(
		t,
		state.voice.status == .Unavailable &&
		strings.contains(state.voice.lastError, "voice source") &&
		state.voice.engine == nil &&
		testVoiceTransportEngine(&state, 925) == nil &&
		state.voice.wantVoiceRoomID == 0,
		"expected Unavailable with the engine's error, got %v %q",
		state.voice.status,
		state.voice.lastError,
	)
	testing.expect(
		t,
		testVoiceLastRequest().kind == .Leave,
		"expected the server told to drop the session from voice",
	)
	testing.expect(t, State_isServerConnected(&state, 925), "expected chat to stay connected")

	State_setVoiceEngineTemplate(&state, {source = {kind = .Silence}, sink = {kind = .Null}})
	testing.expect(t, State_joinVoice(&state, 925, 2), "expected a retry from Unavailable")
	testApplyVoiceParticipants(&state, 925, 2, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joined && state.voice.lastError == "",
		"expected the retry to join",
	)
}

// Joins need a connected server and a real room, and a join the transport refuses stays Idle
// with the transport's reason.
@(test)
testVoiceJoinNeedsAConnectionAndARoom :: proc(t: ^testing.T) {
	server := Server {
		id   = 926,
		name = "Voice Offline",
		host = "localhost",
		port = 1,
	}
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	testing.expect(t, !State_joinVoice(&state, 926, 1), "expected no join while offline")
	testing.expect(
		t,
		state.voice.lastError == NOT_CONNECTED_MESSAGE && voiceControlTestCount == 0,
		"expected the not-connected reason and nothing sent",
	)
	testApplyConnected(&state, 926, TEST_VOICE_SELF_USER_ID)
	testing.expect(t, !State_joinVoice(&state, 926, 0), "expected room 0 refused")
	testing.expect(
		t,
		state.voice.lastError == VOICE_INVALID_ROOM_MESSAGE,
		"expected the invalid room reason",
	)

	voiceControlTestReturnValue = false
	joined := State_joinVoice(&state, 926, 1)
	// Without libopus the join stops before sending (Unavailable); with it the stub refuses.
	expectedRequests := opus.load() ? 1 : 0
	testing.expect(
		t,
		!joined &&
		voiceControlTestCount == expectedRequests &&
		(state.voice.status == .Idle || state.voice.status == .Unavailable) &&
		state.voice.wantVoiceRoomID == 0 &&
		len(state.voice.lastError) > 0,
		"expected a refused join to stay out of voice with a reason",
	)
}

// The participant list names user IDs, not sessions. While this device is joining, a list that
// names this account because of another device, and so says this session is not joined, must
// not complete the join; only the server's acknowledgement of this session's join does.
@(test)
testVoiceJoinWaitsForThisSessionsAcknowledgement :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(925)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	testing.expect(t, State_joinVoice(&state, 925, 2), "expected the join to go out")
	testApplyVoiceParticipantsFor(&state, 925, 2, false, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joining && state.voice.engine == nil,
		"expected another device's list to leave this session Joining with no engine",
	)
	testing.expect(
		t,
		len(State_voiceRoomParticipants(&state, 925, 2)) == 1,
		"expected the other device kept in the room's participants for the sidebar",
	)

	testApplyVoiceParticipantsFor(
		&state,
		925,
		2,
		true,
		TEST_VOICE_SELF_USER_ID,
		TEST_VOICE_SELF_USER_ID,
	)
	testing.expect(
		t,
		state.voice.status == .Joined && state.voice.engine != nil,
		"expected this session's acknowledgement to complete the join",
	)

	// A later list that says this session is not joined does not end it: only ServerVoiceLeft
	// removes a joined session, so a stale list cannot undo a re-join.
	testApplyVoiceParticipantsFor(&state, 925, 2, false, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joined && state.voice.engine != nil,
		"expected a list without this session to leave the joined session alone",
	)
	State_leaveVoice(&state)
}

// After a quick leave and re-join of the same room, a list sent before the leave can complete
// the re-join early. If the server then refuses the re-join, the refusal still ends the session.
@(test)
testVoiceRejectionEndsASessionThatAlreadyCountsAsJoined :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(926)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	testing.expect(t, State_joinVoice(&state, 926, 2), "expected the join to go out")
	testApplyVoiceParticipants(&state, 926, 2, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joined && state.voice.engine != nil,
		"expected the (stale) acknowledgement to count as joined",
	)

	testApplyVoiceReason(&state, .VoiceJoinRejected, 926, 2, "voice room is full")
	testing.expect(
		t,
		state.voice.status == .Idle &&
		state.voice.engine == nil &&
		state.voice.wantVoiceRoomID == 0 &&
		testVoiceTransportEngine(&state, 926) == nil,
		"expected the refusal to stop the engine, unbind it and clear the want",
	)
	testing.expectf(
		t,
		state.voice.lastError == "voice room is full",
		"expected the server's reason kept, got %q",
		state.voice.lastError,
	)

	// A refusal for another room changes nothing.
	testing.expect(t, State_joinVoice(&state, 926, 3), "expected a second join to go out")
	testApplyVoiceReason(&state, .VoiceJoinRejected, 926, 2, "stale refusal")
	testing.expect(
		t,
		state.voice.status == .Joining && state.voice.roomID == 3,
		"expected a refusal for another room to leave this join alone",
	)
	State_leaveVoice(&state)
}

// One voice session per user (protocol 13): a join the user asks for goes out with rejoin
// false, the automatic re-join after a reconnect with rejoin true, and both carry the
// profile's device ID.
@(test)
testVoiceJoinsCarryTheRejoinFlagAndTheDeviceID :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(927)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	deviceID := state.config.device_id
	testing.expectf(
		t,
		common.voiceDeviceIDIsValid(deviceID),
		"expected the state to have a valid device ID, got %q",
		deviceID,
	)
	_ = State_joinVoice(&state, 927, 2)
	manual := testVoiceLastRequest()
	testing.expectf(
		t,
		manual.kind == .Join && manual.roomID == 2 && !manual.rejoin &&
		manual.deviceID == deviceID,
		"expected a manual join without rejoin and with the device ID, got %v",
		manual,
	)
	testApplyVoiceParticipants(&state, 927, 2, TEST_VOICE_SELF_USER_ID)

	testApplyDisconnected(&state, 927)
	requestsBefore := voiceControlTestCount
	testApplyConnected(&state, 927, TEST_VOICE_SELF_USER_ID)
	automatic := testVoiceLastRequest()
	testing.expectf(
		t,
		voiceControlTestCount == requestsBefore + 1 &&
		automatic.kind == .Join &&
		automatic.roomID == 2 &&
		automatic.rejoin &&
		automatic.deviceID == deviceID,
		"expected the re-join marked automatic with the same device ID, got %v",
		automatic,
	)

	// A join the user asks for while the re-join waits is a manual one again.
	_ = State_joinVoice(&state, 927, 3)
	again := testVoiceLastRequest()
	testing.expectf(
		t,
		again.kind == .Join && again.roomID == 3 && !again.rejoin,
		"expected a manual join after the re-join, got %v",
		again,
	)
}

// Another device taking voice over (ServerVoiceLeft) and the server refusing an automatic
// re-join because another device is in voice both stop voice for good: the want is cleared,
// so the next reconnect joins nothing, and the reason shows in the voice bar.
@(test)
testVoiceTakeoverAndOtherDeviceRefusalClearTheWantAndShowInTheBar :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(928)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	TAKEOVER :: "joined voice on another device"
	REFUSAL :: "voice is active on another device"

	_ = State_joinVoice(&state, 928, 2)
	testApplyVoiceParticipants(&state, 928, 2, TEST_VOICE_SELF_USER_ID)
	testing.expect(t, state.voice.status == .Joined, "expected Joined before the takeover")
	testApplyVoiceReason(&state, .VoiceLeft, 928, 2, TAKEOVER)
	// The other device's acknowledgement lists this user once, but not as this session.
	testApplyVoiceParticipantsFor(&state, 928, 2, false, TEST_VOICE_SELF_USER_ID)
	testing.expectf(
		t,
		state.voice.status == .Idle &&
		state.voice.wantVoiceRoomID == 0 &&
		state.voice.engine == nil &&
		state.voice.lastError == TAKEOVER,
		"expected Idle, no want and the takeover reason, got %v %d %q",
		state.voice.status,
		state.voice.wantVoiceRoomID,
		state.voice.lastError,
	)
	bar := buildVoiceBarView(&state)
	testing.expectf(
		t,
		bar.kind == .Notice && bar.isError && bar.text == TAKEOVER,
		"expected the bar to show the takeover reason, got %v",
		bar,
	)
	testApplyDisconnected(&state, 928)
	requestsBefore := voiceControlTestCount
	testApplyConnected(&state, 928, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		voiceControlTestCount == requestsBefore && state.voice.status == .Idle,
		"expected no re-join after another device took voice over",
	)

	// The re-join after a drop is refused because another device is in voice now.
	_ = State_joinVoice(&state, 928, 2)
	testApplyVoiceParticipants(&state, 928, 2, TEST_VOICE_SELF_USER_ID)
	testApplyDisconnected(&state, 928)
	testApplyConnected(&state, 928, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		state.voice.status == .Joining && testVoiceLastRequest().rejoin,
		"expected the automatic re-join to be on its way",
	)
	testApplyVoiceReason(&state, .VoiceJoinRejected, 928, 2, REFUSAL)
	testing.expectf(
		t,
		state.voice.status == .Idle &&
		state.voice.wantVoiceRoomID == 0 &&
		state.voice.lastError == REFUSAL,
		"expected Idle, no want and the refusal, got %v %d %q",
		state.voice.status,
		state.voice.wantVoiceRoomID,
		state.voice.lastError,
	)
	bar = buildVoiceBarView(&state)
	testing.expectf(
		t,
		bar.kind == .Notice && bar.isError && bar.text == REFUSAL,
		"expected the bar to show the refusal, got %v",
		bar,
	)
	testApplyDisconnected(&state, 928)
	requestsBefore = voiceControlTestCount
	testApplyConnected(&state, 928, TEST_VOICE_SELF_USER_ID)
	testing.expect(
		t,
		voiceControlTestCount == requestsBefore,
		"expected no further re-join after the refusal",
	)
}

// A kick (ServerSessionEnded) or a ban ends voice for good: the want goes, so the reconnect
// that Retry starts later does not join voice by itself (plan decisions D4, D5).
@(test)
testVoiceKickAndBanClearTheRejoinWant :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(929)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	Ending :: struct {
		kind:        ClientTransportRuntimeEventKind,
		failureKind: ClientConnectFailureKind,
		message:     string,
	}
	endings := [2]Ending {
		{.SessionEnded, .Kicked, CLIENT_KICKED_MESSAGE},
		{.ConnectFailed, .Banned, SERVER_BANNED_MESSAGE},
	}
	for ending in endings {
		_ = State_joinVoice(&state, 929, 2)
		testApplyVoiceParticipants(&state, 929, 2, TEST_VOICE_SELF_USER_ID)
		testing.expectf(t, state.voice.status == .Joined, "expected Joined before %v", ending)

		event := ClientTransportRuntimeEvent {
			kind        = ending.kind,
			serverID    = 929,
			failureKind = ending.failureKind,
			message     = strings.clone(ending.message),
		}
		State_applyRuntimeEvent(&state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		testing.expectf(
			t,
			state.voice.status == .Idle &&
			state.voice.engine == nil &&
			state.voice.wantVoiceRoomID == 0 &&
			state.voice.serverID == 0,
			"expected %v to stop voice and clear the want, got %v want %d",
			ending.failureKind,
			state.voice.status,
			state.voice.wantVoiceRoomID,
		)
		testing.expect(
			t,
			buildVoiceBarView(&state).kind != .Rejoining,
			"expected no Rejoining voice bar",
		)

		requestsBefore := voiceControlTestCount
		testApplyConnected(&state, 929, TEST_VOICE_SELF_USER_ID)
		testing.expectf(
			t,
			voiceControlTestCount == requestsBefore && state.voice.status == .Idle,
			"expected the next connection after %v not to re-join voice",
			ending.failureKind,
		)
	}
}

// ── Devices that come and go ──────────────────────────────────────

// Devices of a test: what is plugged in, by name, the first of a kind being the system default.
// No sound comes of them: the microphone's stream has no device, and SDL knows no output with
// this ID.
//
// Like SDL they keep a default microphone that went: a stream on it stays open, silent, until
// testVoiceDefaultMoves. So does one that is opened then, while audioHeld is set; otherwise SDL's
// audio starts anew with the engine and knows only what is there.
@(private = "file")
TestVoiceDevices :: struct {
	using devices:   VoiceDevices,
	inputs, outputs: []string,
	refused:         string, // a microphone that is listed but cannot be opened
	loud:            bool, // a second of a loud tone waits in a microphone when it is opened
	audioHeld:       bool, // Settings → Voice is open
	systemDefault:   string, // the default microphone since SDL's audio started
	followsDefault:  bool, // the microphone was last opened as the default
	goesOnOpen:      bool, // the microphones go as the next one is opened, but for leftOnOpen
	leftOnOpen:      []string,
	afterNone:       []string, // come, and are the default, once an empty list was given
	lists:           int, // how often the microphones were listed
	captureOpens:    int,
	captureName:     string, // the devices last opened, "" for none
	captureMutex:    sync.Mutex, // for captureName, which the voice thread asks for
	movesOnAsk:      string, // the default, right after captureName was asked for once
	leftOnAsk:       i32, // the bytes that the stream still had then
	nameless:        bool, // the microphone in use has no name
	playbackName:    string,
}

@(private = "file")
testVoiceSetCaptureName :: proc(devices: ^TestVoiceDevices, name: string) {
	sync.mutex_guard(&devices.captureMutex)
	devices.captureName = name
}

@(private = "file")
TEST_VOICE_PLAYBACK_DEVICE :: SDL.AudioDeviceID(0x7FFF_FF02)

// Until the test ends, engine and all, no other test ends SDL's audio: that would free the streams
// of these microphones.
@(private = "file")
testVoiceDevices :: proc(t: ^testing.T) -> TestVoiceDevices {
	testHoldLock(t, &voiceDeviceTestMutex)
	return {
		list = proc(devices: ^VoiceDevices, names: ^[dynamic]string, recording: bool) {
			devices := (^TestVoiceDevices)(devices)
			for name in recording ? devices.inputs : devices.outputs {
				append(names, strings.clone(name))
			}
			if !recording {
				return
			}
			devices.lists += 1
			if len(devices.inputs) == 0 && len(devices.afterNone) > 0 {
				devices.inputs = devices.afterNone
				devices.afterNone = {}
				devices.systemDefault = devices.inputs[0]
				if devices.followsDefault {
					testVoiceSetCaptureName(devices, devices.systemDefault)
				}
			}
		},
		openCapture = proc(
			devices: ^VoiceDevices,
			name: string,
		) -> (
			stream: ^SDL.AudioStream,
			fellBack: bool,
		) {
			devices := (^TestVoiceDevices)(devices)
			devices.captureOpens += 1
			testVoiceStartAudio(devices)
			devices.followsDefault = !voiceDeviceListed(devices.inputs, name)
			fellBack = devices.followsDefault && name != ""
			testVoiceSetCaptureName(
				devices,
				devices.followsDefault ? devices.systemDefault : name,
			)
			if devices.captureName == "" {
				_ = SDL.SetError("No default audio device available")
				return
			}
			if devices.captureName == devices.refused {
				testVoiceSetCaptureName(devices, "")
				_ = SDL.SetError("Refused by the test")
				return
			}
			spec := SDL.AudioSpec {
				format   = .F32,
				channels = 1,
				freq     = common.VOICE_SAMPLE_RATE,
			}
			stream = SDL.CreateAudioStream(&spec, &spec)
			if devices.goesOnOpen {
				devices.goesOnOpen = false
				devices.inputs = devices.leftOnOpen
			}
			if devices.loud && voiceDeviceListed(devices.inputs, devices.captureName) {
				testVoicePutTone(stream)
			}
			return
		},
		openPlayback = proc(
			devices: ^VoiceDevices,
			name: string,
		) -> (
			device: SDL.AudioDeviceID,
			fellBack: bool,
		) {
			devices := (^TestVoiceDevices)(devices)
			devices.playbackName, fellBack = testVoicePickDevice(devices.outputs, name)
			if devices.playbackName == "" {
				_ = SDL.SetError("No default audio device available")
				return
			}
			return TEST_VOICE_PLAYBACK_DEVICE, fellBack
		},
		capturing = proc(devices: ^VoiceDevices, stream: ^SDL.AudioStream) -> string {
			devices := (^TestVoiceDevices)(devices)
			sync.mutex_guard(&devices.captureMutex)
			name := devices.nameless ? "" : devices.captureName
			if devices.movesOnAsk != "" {
				devices.captureName, devices.movesOnAsk = devices.movesOnAsk, ""
				devices.leftOnAsk = SDL.GetAudioStreamAvailable(stream)
				testVoicePutTone(stream)
			}
			return name
		},
	}
}

// The next one who asks for the microphone's name still hears of this one, and SDL connects the
// stream to name before they do anything with the answer.
@(private = "file")
testVoiceMoveOnAsk :: proc(devices: ^TestVoiceDevices, name: string) {
	sync.mutex_guard(&devices.captureMutex)
	devices.movesOnAsk = name
}

// A loud tone, a second of it if nothing else is asked for.
@(private = "file")
testVoicePutTone :: proc(stream: ^SDL.AudioStream, samples := common.VOICE_SAMPLE_RATE) {
	tone := make([]f32, samples, context.temp_allocator)
	for &sample, index in tone {
		sample = 0.5 * f32(math.sin(f64(index) * 2 * math.PI * 440 / 48000))
	}
	_ = SDL.PutAudioStreamData(stream, raw_data(tone), i32(len(tone) * size_of(f32)))
}

// The system makes another microphone its default, and SDL connects a stream that was opened as
// the default to it, on a thread of its own and without an event. What that microphone hears is
// in the stream at once.
@(private = "file")
testVoiceDefaultMoves :: proc(devices: ^TestVoiceDevices, engine: ^VoiceEngine, name: string) {
	devices.systemDefault = name
	if engine == nil || engine.captureStream == nil || !devices.followsDefault {
		return
	}
	testVoiceSetCaptureName(devices, name)
	if devices.loud {
		testVoicePutTone(engine.captureStream)
	}
}

// A pass of the client's loop after the system had its time to name another default.
@(private = "file")
testVoiceTickLater :: proc(state: ^State) -> bool {
	if state.voice.engine != nil {
		state.voice.engine.microphoneTriedAt = {}
	}
	return State_voiceMicrophoneTick(state)
}

// What SDL finds when its audio starts with an engine: the first microphone is the default.
@(private = "file")
testVoiceStartAudio :: proc(devices: ^TestVoiceDevices) {
	if !devices.audioHeld || devices.systemDefault == "" {
		devices.systemDefault = len(devices.inputs) > 0 ? devices.inputs[0] : ""
	}
}

@(private = "file")
testVoicePickDevice :: proc(listed: []string, name: string) -> (picked: string, fellBack: bool) {
	if voiceDeviceListed(listed, name) {
		return name, false
	}
	return len(listed) > 0 ? listed[0] : "", name != ""
}

// Joins voice in room 2 of serverID with devices, and the microphone and output so named.
@(private = "file")
testVoiceJoinWithDevices :: proc(
	state: ^State,
	serverID: int,
	devices: ^TestVoiceDevices,
	input, output: string,
) {
	State_setVoiceEngineTemplate(
		state,
		{
			source = {kind = .Device, deviceName = input},
			sink = {kind = .Device, deviceName = output},
			devices = devices,
		},
	)
	_ = State_joinVoice(state, serverID, 2)
	testApplyVoiceParticipants(state, serverID, 2, TEST_VOICE_SELF_USER_ID)
}

// Waits until the running engine captured frames.
@(private = "file")
testVoiceWaitCaptured :: proc(engine: ^VoiceEngine, frames: u64) -> VoiceEngineSnapshot {
	for _ in 0 ..< 1000 {
		if VoiceEngine_snapshot(engine).stats.framesCaptured >= frames {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	return VoiceEngine_snapshot(engine)
}

// #310: the chosen output is unplugged (the default stands in), then the only microphone, and
// the output comes back. Voice goes on with the output that was chosen and without a microphone,
// says so, and takes the microphone again when it is back.
@(test)
testVoiceGoesOnWithoutAMicrophone :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(930)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers", "Headset"}
	testVoiceJoinWithDevices(&state, 930, &devices, "", "Headset")
	testing.expectf(
		t,
		state.voice.status == .Joined &&
		devices.captureName == "Mic" &&
		devices.playbackName == "Headset",
		"expected voice on the chosen devices, got %v %q",
		state.voice.status,
		state.voice.lastError,
	)

	devices.outputs = {"Speakers"}
	State_voiceAudioDevicesChanged(&state)
	testing.expect(t, devices.playbackName == "Speakers", "expected the default output")
	// SDL would connect the default's stream to the next microphone by itself.
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		state.voice.engine != nil && len(VoiceEngine_microphoneProblem(state.voice.engine)) > 0,
		"expected the microphone given up with the last one",
	)
	engine := state.voice.engine
	State_voiceAudioDevicesChanged(&state)
	testing.expect(t, state.voice.engine == engine, "expected it to be opened again only once")

	devices.outputs = {"Speakers", "Headset"}
	State_voiceAudioDevicesChanged(&state)
	if !testing.expectf(
		t,
		state.voice.status == .Joined &&
		state.voice.engine != nil &&
		devices.playbackName == "Headset" &&
		testVoiceLastRequest().kind != .Leave,
		"expected voice to go on with the chosen output, got %v %q",
		state.voice.status,
		state.voice.lastError,
	) {
		return
	}
	note := buildVoiceBarView(&state).note
	testing.expectf(
		t,
		strings.contains(note, "Microphone not available: No default audio device") &&
		strings.contains(note, "they do not hear you") &&
		buildVoiceSettingsView(&state).microphoneNote == note,
		"expected the voice bar and Settings to say why nobody hears the user, got %q",
		note,
	)
	// Silence is captured in the microphone's place, so listeners keep their place. None of it is
	// sent, also while push-to-talk is held.
	VoiceEngine_setGateMode(state.voice.engine, .PushToTalk)
	State_setVoicePushToTalk(&state, true)
	captured := VoiceEngine_snapshot(state.voice.engine).stats.framesCaptured
	snapshot := testVoiceWaitCaptured(state.voice.engine, captured + 5)
	testing.expectf(
		t,
		snapshot.stats.framesCaptured >= captured + 5 &&
		snapshot.stats.framesSent == 0 &&
		!snapshot.transmitting &&
		!buildVoiceBarView(&state).speaking,
		"expected silence to be captured and kept, got %v",
		snapshot.stats,
	)
	State_setVoicePushToTalk(&state, false)

	devices.inputs = {"Mic"}
	State_voiceAudioDevicesChanged(&state)
	testing.expectf(
		t,
		state.voice.status == .Joined &&
		devices.captureName == "Mic" &&
		!state.voice.muted &&
		VoiceEngine_microphoneProblem(state.voice.engine) == "" &&
		buildVoiceBarView(&state).note == "",
		"expected the microphone back, got %v %q",
		state.voice.status,
		buildVoiceBarView(&state).note,
	)
}

// The same when the chosen microphone is the only one and is unplugged. One that is listed but
// does not open is tried once: opening the engine makes SDL report every device again.
@(test)
testVoiceTriesAMicrophoneOncePerChange :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(931)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, 931, &devices, "Mic", "")
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	if !testing.expectf(
		t,
		state.voice.status == .Joined &&
		state.voice.engine != nil &&
		len(VoiceEngine_microphoneProblem(state.voice.engine)) > 0,
		"expected voice without a microphone, got %v %q",
		state.voice.status,
		state.voice.lastError,
	) {
		return
	}

	devices.inputs = {"Mic"}
	devices.refused = "Mic"
	opens := devices.captureOpens
	for _ in 0 ..< 3 {
		State_voiceAudioDevicesChanged(&state)
	}
	testing.expectf(
		t,
		state.voice.status == .Joined && devices.captureOpens == opens + 1,
		"expected one try at a microphone that does not open, got %d",
		devices.captureOpens - opens,
	)

	devices.inputs = {"Mic", "Webcam"}
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		devices.captureOpens == opens + 2 && devices.captureName == "",
		"expected the chosen microphone to be tried again with a new list",
	)
	devices.refused = ""
	devices.inputs = {"Webcam"}
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		devices.captureName == "Webcam" &&
		VoiceEngine_microphoneProblem(state.voice.engine) == "" &&
		state.voice.muted,
		"expected the default to stand in, muted, for the chosen microphone",
	)
	devices.inputs = {"Webcam", "Mic"}
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		devices.captureName == "Mic" &&
		state.voice.muted &&
		buildVoiceBarView(&state).note == "",
		"expected the chosen microphone again, still muted",
	)
}

// What the user sees and the others hear of the microphone in use.
@(private = "file")
testVoiceExpectMicrophone :: proc(
	t: ^testing.T,
	state: ^State,
	devices: ^TestVoiceDevices,
	name: string,
	muted: bool,
	note: string,
	loc := #caller_location,
) {
	engine := state.voice.engine
	view := buildVoiceBarView(state)
	testing.expectf(
		t,
		state.voice.status == .Joined &&
		engine != nil &&
		sync.atomic_load(&engine.muted) == muted &&
		devices.captureName == name &&
		view.muted == muted &&
		view.note == note,
		"expected %q, muted %v and %q, got %q, muted %v and %q",
		name,
		muted,
		note,
		devices.captureName,
		view.muted,
		view.note,
		loc = loc,
	)
	// Settings covers the voice bar and says the same. For a chosen device that is missing, which
	// may be the speakers, its lists have "(not connected)".
	expected := note == VOICE_DEVICE_FALLBACK_NOTE ? "" : note
	inSettings := buildVoiceSettingsView(state).microphoneNote
	testing.expectf(
		t,
		inSettings == expected,
		"expected %q in Settings, got %q",
		expected,
		inSettings,
		loc = loc,
	)
}

// A microphone that the system refused and now allows makes no device event: the window looks once
// each time it gets the focus. What plays goes on until one opens.
@(test)
testVoiceTriesTheMicrophoneWithTheFocus :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(935)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	testing.expect(t, !State_voiceRetryMicrophone(&state), "expected nothing without voice")
	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, 935, &devices, "", "")
	opens := devices.captureOpens
	testing.expect(
		t,
		!State_voiceRetryMicrophone(&state) && devices.captureOpens == opens,
		"expected no try while there is a microphone",
	)

	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	opens = devices.captureOpens
	testing.expect(
		t,
		!State_voiceRetryMicrophone(&state) && devices.captureOpens == opens,
		"expected no try without one in the list",
	)
	devices.inputs = {"Mic"}
	devices.refused = "Mic"
	State_voiceAudioDevicesChanged(&state)
	engine := state.voice.engine
	opens = devices.captureOpens
	testing.expect(
		t,
		!State_voiceRetryMicrophone(&state) &&
		devices.captureOpens == opens + 1 &&
		state.voice.engine == engine &&
		state.voice.status == .Joined,
		"expected one try, and voice to go on, while the microphone is refused",
	)
	devices.refused = ""
	testing.expect(t, State_voiceRetryMicrophone(&state), "expected the microphone")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// The focus comes before the event of a microphone that the system has yet to switch to: that
	// one is waited for as after the event.
	devices.audioHeld = true
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	devices.inputs = {"Webcam"}
	testing.expect(
		t,
		!State_voiceRetryMicrophone(&state) &&
		strings.contains(
			VoiceEngine_microphoneProblem(state.voice.engine),
			VOICE_MICROPHONE_PENDING_PROBLEM,
		),
		"expected voice to wait for the system",
	)
	State_voiceAudioDevicesChanged(&state)
	testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
	testing.expect(t, testVoiceTickLater(&state), "expected the next default")
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, TEST_VOICE_WEBCAM_FOUND)
}

// Nobody goes live by plugging something in: when voice was without a microphone, one that is
// not the user's is taken muted and named, and from then on only Unmute unmutes. Without another
// one in between, theirs comes back as it was.
@(test)
testVoiceFoundMicrophoneIsMuted :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(933)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()
	FOUND :: "Microphone found: Webcam C920. You are muted."

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers", "Headset"}
	testVoiceJoinWithDevices(&state, 933, &devices, "", "")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
	plug :: proc(state: ^State, devices: ^TestVoiceDevices, inputs: []string) {
		devices.inputs = {}
		State_voiceAudioDevicesChanged(state)
		devices.inputs = inputs
		State_voiceAudioDevicesChanged(state)
	}

	// Not one frame of what the other microphone hears goes out, and the server knows.
	devices.loud = true
	plug(&state, &devices, {"Webcam C920"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", true, FOUND)
	testing.expect(
		t,
		testVoiceLastRequest().kind == .State && testVoiceLastRequest().muted,
		"expected the server told",
	)
	if state.voice.engine != nil {
		// The engine takes no more than this of what waits; the gate would open at the second.
		waiting := u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES)
		snapshot := testVoiceWaitCaptured(state.voice.engine, waiting)
		testing.expectf(
			t,
			snapshot.stats.framesCaptured >= waiting &&
			snapshot.inputLevelDB > -20 &&
			snapshot.stats.framesSent == 0,
			"expected a loud microphone kept to itself, got %v at %v dB",
			snapshot.stats,
			snapshot.inputLevelDB,
		)
	}
	devices.loud = false

	// It stays so when the engine opens again for something else, or the found one was away.
	settings := State_voiceSettings(&state)
	settings.outputDevice = "Headset"
	State_applyVoiceSettings(&state, settings)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", true, FOUND)
	plug(&state, &devices, {"Webcam C920"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", true, FOUND)
	// Choosing it by name is no word about being heard either.
	settings.inputDevice = "Webcam C920"
	State_applyVoiceSettings(&state, settings)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", true, FOUND)
	settings.inputDevice = ""
	State_applyVoiceSettings(&state, settings)

	// The user's own comes back, and the user has read that they are muted: the note goes, the
	// mute stays, and the server hears nothing else. Here the system makes it the default again.
	devices.inputs = {"Webcam C920", "Mic"}
	State_voiceAudioDevicesChanged(&state)
	testing.expect(t, !State_voiceMicrophoneTick(&state), "expected nothing new")
	requests := voiceControlTestCount
	testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
	testing.expect(t, State_voiceMicrophoneTick(&state), "expected the voice bar to change")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	testing.expect(t, voiceControlTestCount == requests, "expected the server told nothing")
	// Here it is plugged in in place of the other one.
	State_setVoiceMuted(&state, false)
	plug(&state, &devices, {"Webcam C920"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", true, FOUND)
	plug(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	// And here the user picks it in Settings.
	State_setVoiceMuted(&state, false)
	plug(&state, &devices, {"Webcam C920"})
	devices.inputs = {"Webcam C920", "Mic"}
	settings.inputDevice = "Mic"
	State_applyVoiceSettings(&state, settings)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	devices.inputs = {"Mic"}
	settings.inputDevice = ""
	State_applyVoiceSettings(&state, settings)

	// Without another one in between it comes back as it was.
	plug(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	State_setVoiceMuted(&state, false)
	plug(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// Unmute makes the other one the user's: it needs no question the next time.
	plug(&state, &devices, {"Webcam C920"})
	State_setVoiceMuted(&state, false)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", false, "")
	plug(&state, &devices, {"Webcam C920"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam C920", false, "")

	// The mute outlives the session, but whoever joins again takes the microphone there is, also
	// when it was the server that ended the session before.
	for left in ([]bool{true, false}) {
		plug(&state, &devices, {"Mic"})
		testVoiceExpectMicrophone(
			t,
			&state,
			&devices,
			"Mic",
			true,
			"Microphone found: Mic. You are muted.",
		)
		if left {
			State_leaveVoice(&state)
		} else {
			reason := strings.clone("removed")
			State_voiceLeft(&state, 933, 2, &reason)
		}
		_ = State_joinVoice(&state, 933, 2)
		testApplyVoiceParticipants(&state, 933, 2, TEST_VOICE_SELF_USER_ID)
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
		State_setVoiceMuted(&state, false)
		// For the next round.
		plug(&state, &devices, {"Webcam C920"})
		State_setVoiceMuted(&state, false)
	}
	plug(&state, &devices, {"Mic"})
	State_setVoiceMuted(&state, false)

	// The one chosen by name is the user's, also when it was never there before.
	settings.inputDevice = "Studio"
	State_applyVoiceSettings(&state, settings)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, VOICE_DEVICE_FALLBACK_NOTE)
	plug(&state, &devices, {"Studio"})
	testVoiceExpectMicrophone(t, &state, &devices, "Studio", false, "")
}

// The automatic join after a reconnect is not the user's doing either.
@(test)
testVoiceRejoinMutesAnotherMicrophone :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(934)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()
	reconnect :: proc(state: ^State, devices: ^TestVoiceDevices, inputs: []string) {
		testApplyDisconnected(state, 934)
		devices.inputs = inputs
		testApplyConnected(state, 934, TEST_VOICE_SELF_USER_ID)
		testApplyVoiceParticipants(state, 934, 2, TEST_VOICE_SELF_USER_ID)
	}
	FOUND :: "Microphone found: Webcam. You are muted."

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, 934, &devices, "", "")
	reconnect(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// The session begins without one, and then one is plugged in.
	reconnect(&state, &devices, {})
	devices.inputs = {"Webcam"}
	State_voiceAudioDevicesChanged(&state)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	reconnect(&state, &devices, {"Webcam"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	reconnect(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	State_setVoiceMuted(&state, false)
	reconnect(&state, &devices, {})
	devices.inputs = {"Mic"}
	State_voiceAudioDevicesChanged(&state)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// The microphones were changed while the connection was away.
	reconnect(&state, &devices, {"Webcam"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	State_setVoiceMuted(&state, false)

	// The system's default moved while voice ran: that one is the user's then.
	devices.inputs = {"Webcam", "Mic"}
	State_voiceAudioDevicesChanged(&state)
	testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
	reconnect(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// A join by the user is a word, whatever microphone there is, also when the session before it
	// was without one.
	for lost in ([]bool{false, true}) {
		devices.inputs = lost ? []string{} : {"Mic"}
		State_voiceAudioDevicesChanged(&state)
		State_leaveVoice(&state)
		devices.inputs = {"Webcam"}
		_ = State_joinVoice(&state, 934, 2)
		testApplyVoiceParticipants(&state, 934, 2, TEST_VOICE_SELF_USER_ID)
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
		// For the next round.
		devices.inputs = {"Webcam", "Mic"}
		testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
		_ = State_voiceMicrophoneTick(&state)
	}
}

@(private = "file")
testVoiceOnlyMic := [?]string{"Mic"}
@(private = "file")
testVoiceTwoOutputs := [?]string{"Speakers", "Headset"}

// Joins voice in room 2 of the server with only "Mic", heard, and loud from then on.
@(private = "file")
testVoiceJoinWithMic :: proc(
	t: ^testing.T,
	state: ^State,
	serverID: int,
	devices: ^TestVoiceDevices,
	input: string,
) {
	State_leaveVoice(state)
	State_setVoiceMuted(state, false)
	devices.loud = false
	devices.inputs = testVoiceOnlyMic[:]
	devices.outputs = testVoiceTwoOutputs[:]
	devices.systemDefault = ""
	testVoiceJoinWithDevices(state, serverID, devices, input, "")
	testing.expect(
		t,
		state.voice.status == .Joined && devices.captureName == "Mic" && !state.voice.muted,
		"expected voice with the only microphone",
	)
	devices.loud = true
}

// Waits until the engine has taken what it takes of a tone that came at once, which is more than
// the gate needs to open, and says how much went out. Nothing on the main thread runs meanwhile.
@(private = "file")
testVoiceSentAfterTone :: proc(t: ^testing.T, state: ^State, loc := #caller_location) -> u64 {
	if !testing.expect(t, state.voice.engine != nil, "expected an engine", loc = loc) {
		return 0
	}
	waiting := u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES)
	snapshot := testVoiceWaitCaptured(state.voice.engine, waiting)
	testing.expectf(
		t,
		snapshot.stats.framesCaptured >= waiting,
		"expected the tone to be captured, got %v",
		snapshot.stats,
		loc = loc,
	)
	return snapshot.stats.framesSent
}

@(private = "file")
TEST_VOICE_WEBCAM_FOUND :: "Microphone found: Webcam. You are muted."

// Seen on Windows (#319): the only microphone goes while Settings → Voice is open, which holds
// SDL's audio. SDL then still opens the default that went, and connects it to the next microphone
// by itself, without an event. Whatever Settings show, and whenever they are closed: nothing of
// that microphone goes out, it is taken muted, and one's own comes back as it was. The same goes
// when the default only stands in for the chosen one.
@(test)
testVoiceMutesTheMicrophoneSDLConnects :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(936)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	Settings :: enum {
		Closed,
		Open,
		ClosedMeanwhile, // after the microphone went, before the next one comes
	}
	devices := testVoiceDevices(t)
	for input in ([]string{"", "Studio", "Mic"}) {
		for settings in Settings {
			for own in ([]bool{false, true}) {
				devices.audioHeld = settings != .Closed
				testVoiceJoinWithMic(t, &state, 936, &devices, input)
				devices.inputs = {}
				State_voiceAudioDevicesChanged(&state)
				testing.expectf(
					t,
					state.voice.engine != nil &&
					state.voice.engine.captureStream == nil &&
					strings.contains(
						VoiceEngine_microphoneProblem(state.voice.engine),
						"No default audio device available",
					),
					"expected no stream without a microphone (chosen %q, Settings %v)",
					input,
					settings,
				)
				opens := devices.captureOpens
				testing.expect(
					t,
					!State_voiceRetryMicrophone(&state) && devices.captureOpens == opens,
					"expected no try without one",
				)
				lists := devices.lists
				testing.expect(
					t,
					!testVoiceTickLater(&state) && devices.lists == lists,
					"expected the list left alone",
				)

				// The list has it a moment before it is the default.
				if settings == .ClosedMeanwhile {
					devices.audioHeld = false
				}
				next := own ? "Mic" : "Webcam"
				devices.inputs = own ? {"Mic"} : {"Webcam"}
				State_voiceAudioDevicesChanged(&state)
				_ = testVoiceTickLater(&state)
				testVoiceDefaultMoves(&devices, state.voice.engine, next)
				_ = testVoiceTickLater(&state)
				if own {
					testVoiceExpectMicrophone(
						t,
						&state,
						&devices,
						"Mic",
						false,
						input == "Studio" ? VOICE_DEVICE_FALLBACK_NOTE : "",
					)
					continue
				}
				testVoiceExpectMicrophone(
					t,
					&state,
					&devices,
					"Webcam",
					true,
					"Microphone found: Webcam. You are muted.",
				)
				sent := testVoiceSentAfterTone(t, &state)
				testing.expectf(
					t,
					sent == 0 &&
					testVoiceLastRequest().kind == .State &&
					testVoiceLastRequest().muted,
					"expected nothing sent and the server told (chosen %q, Settings %v), got %d",
					input,
					settings,
					sent,
				)
				opens = devices.captureOpens
				testing.expect(
					t,
					!testVoiceTickLater(&state) && devices.captureOpens == opens,
					"expected it opened once",
				)
			}
		}
	}
}

// Microphones that go while the engine is being opened: what SDL opened then is not kept. While the
// system has yet to name another default, that is tried now and then; one that is there but refused
// is tried again only when the list changes.
@(test)
testVoiceKeepsNoMicrophoneThatWent :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(937)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	devices.audioHeld = true
	FOUND :: "Microphone found: Webcam. You are muted."
	Left :: enum {
		Nothing,
		Another, // that came at once
		Both, // the other one was there
	}
	for left in Left {
		testVoiceJoinWithMic(t, &state, 937, &devices, "")
		if left == .Both {
			devices.inputs = {"Mic", "Webcam"}
			State_voiceAudioDevicesChanged(&state)
		}
		settings := State_voiceSettings(&state)
		settings.outputDevice = settings.outputDevice == "" ? "Headset" : ""
		devices.leftOnOpen = left == .Nothing ? {} : {"Webcam"}
		devices.goesOnOpen = true
		State_applyVoiceSettings(&state, settings)
		engine := state.voice.engine
		if !testing.expectf(
			t,
			engine != nil &&
			engine.captureStream == nil &&
			strings.contains(
				VoiceEngine_microphoneProblem(engine),
				left == .Nothing ? VOICE_NO_MICROPHONE_PROBLEM : VOICE_MICROPHONE_PENDING_PROBLEM,
			),
			"%v: expected a microphone that went while it was opened to be given up",
			left,
		) {
			continue
		}
		devices.inputs = {"Webcam"}
		State_voiceAudioDevicesChanged(&state)
		opens := devices.captureOpens
		testing.expectf(
			t,
			!State_voiceMicrophoneTick(&state) && devices.captureOpens == opens,
			"%v: expected the system to get its time",
			left,
		)
		testing.expectf(
			t,
			!testVoiceTickLater(&state) &&
			!State_voiceMicrophoneTick(&state) &&
			devices.captureOpens == opens + 1,
			"%v: expected one try after it, got %d",
			left,
			devices.captureOpens - opens,
		)
		testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
		testing.expectf(t, testVoiceTickLater(&state), "%v: expected the next default", left)
		// The default follows the system only to one that was there before.
		muted := left != .Both
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", muted, muted ? FOUND : "")
	}

	// The last one goes too while the system has yet to name it: nothing is tried any more, and the
	// same one is not the user's when it comes back, also when no event told of it.
	for told in ([]bool{false, true}) {
		testVoiceJoinWithMic(t, &state, 937, &devices, "")
		devices.inputs = {"Mic", "Webcam"}
		State_voiceAudioDevicesChanged(&state)
		devices.leftOnOpen = {"Webcam"}
		devices.goesOnOpen = true
		State_voiceRestartEngine(&state, hotplug = true)
		devices.inputs = {}
		if told {
			State_voiceAudioDevicesChanged(&state)
		}
		testing.expect(t, testVoiceTickLater(&state), "expected the voice bar to change")
		opens, lists := devices.captureOpens, devices.lists
		testing.expectf(
			t,
			!testVoiceTickLater(&state) &&
			devices.captureOpens == opens &&
			devices.lists == lists &&
			strings.contains(
				VoiceEngine_microphoneProblem(state.voice.engine),
				VOICE_NO_MICROPHONE_PROBLEM,
			),
			"expected no try without a microphone, told %v",
			told,
		)
		devices.inputs = {"Webcam"}
		devices.systemDefault = "Webcam"
		State_voiceAudioDevicesChanged(&state)
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	}

	// The next one comes right after the client has seen that there was none, and SDL has connected
	// the stream before the engine is closed.
	testVoiceJoinWithMic(t, &state, 937, &devices, "")
	devices.inputs = {}
	devices.afterNone = {"Webcam"}
	State_voiceAudioDevicesChanged(&state)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)

	testVoiceJoinWithMic(t, &state, 937, &devices, "")
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	devices.inputs = {"Webcam"}
	devices.refused = "Webcam"
	State_voiceAudioDevicesChanged(&state)
	testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
	opens := devices.captureOpens
	for _ in 0 ..< 3 {
		_ = testVoiceTickLater(&state)
		State_voiceAudioDevicesChanged(&state)
	}
	testing.expectf(
		t,
		state.voice.status == .Joined && devices.captureOpens == opens + 1,
		"expected one try at a default that does not open, got %d",
		devices.captureOpens - opens,
	)
}

// While one of the microphones stays, the system's default is the user's, whichever it is, with
// Settings open or closed: another default is chosen, or theirs goes. When all of them went before
// the client looked, the one that is there instead is not. One that was chosen by name is another
// matter: when it goes, what stands in for it is muted.
@(test)
testVoiceFollowsTheSystemsDefault :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(938)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	FOUND :: "Microphone found: Webcam. You are muted."
	Change :: enum {
		Chosen, // both stay
		Goes, // both were there
		Swapped, // the other one comes before the client looks
		SwappedWithOutput, // and the output opens again before the default has moved
	}
	for held in ([]bool{true, false}) {
		for input in ([]string{"", "Mic"}) {
			for change in Change {
				devices.audioHeld = held
				testVoiceJoinWithMic(t, &state, 938, &devices, input)
				if change == .Chosen || change == .Goes {
					devices.inputs = {"Mic", "Webcam"}
					State_voiceAudioDevicesChanged(&state)
				}
				if change != .Chosen {
					devices.inputs = {"Webcam"}
				}
				State_voiceAudioDevicesChanged(&state)
				if change == .SwappedWithOutput {
					State_voiceRestartEngine(&state, hotplug = true)
				}
				testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
				_ = testVoiceTickLater(&state)
				if input == "Mic" || change == .Swapped || change == .SwappedWithOutput {
					stays := change == .Chosen
					testVoiceExpectMicrophone(
						t,
						&state,
						&devices,
						stays ? "Mic" : "Webcam",
						!stays,
						stays ? "" : FOUND,
					)
					sent := stays ? 0 : testVoiceSentAfterTone(t, &state)
					testing.expectf(t, sent == 0, "%v: expected nothing sent, got %d", change, sent)
					continue
				}
				testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
				sent := testVoiceSentAfterTone(t, &state)
				testing.expectf(t, sent > 0, "%v: expected it to be heard, held %v", change, held)

				// It is the user's now, also after a time without one.
				devices.inputs = {}
				State_voiceAudioDevicesChanged(&state)
				devices.inputs = {"Webcam"}
				State_voiceAudioDevicesChanged(&state)
				testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
			}
		}
	}

	// The one that stood in is the user's once they unmute, whatever is opened again.
	testVoiceJoinWithMic(t, &state, 938, &devices, "Mic")
	devices.inputs = {"Webcam"}
	State_voiceAudioDevicesChanged(&state)
	State_setVoiceMuted(&state, false)
	State_voiceRestartEngine(&state, hotplug = true)
	testVoiceExpectMicrophone(
		t,
		&state,
		&devices,
		"Webcam",
		false,
		VOICE_DEVICE_FALLBACK_NOTE,
	)
}

// The client's loop stands still, as it does while a window is moved on Windows, and meanwhile the
// system's default becomes another microphone. Of one that the client did not know of nothing goes
// out until the loop has looked, and nothing of it afterwards; one that it knew is heard at once.
@(test)
testVoiceHoldsAMicrophoneNobodySaw :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(940)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	Change :: enum {
		Swapped, // the other one is there in place of the user's
		Plugged, // it is there too
		Known, // it was there before, and the user's went
	}
	devices := testVoiceDevices(t)
	State_setVoicePushToTalk(&state, true)
	for change in Change {
		testVoiceJoinWithMic(t, &state, 940, &devices, "")
		if change == .Known {
			devices.inputs = {"Mic", "Webcam"}
			State_voiceAudioDevicesChanged(&state)
		}
		engine := state.voice.engine
		requests := voiceControlTestCount
		// With push-to-talk held every frame goes out that may.
		VoiceEngine_setGateMode(engine, .PushToTalk)

		devices.inputs = change == .Plugged ? {"Mic", "Webcam"} : {"Webcam"}
		testVoiceDefaultMoves(&devices, engine, "Webcam")
		sent := testVoiceSentAfterTone(t, &state)
		captured := VoiceEngine_snapshot(engine).stats.framesCaptured
		testing.expectf(
			t,
			change == .Known ? sent == captured && sent > 0 : sent == 0,
			"%v: %d of %d frames went out before the loop looked",
			change,
			sent,
			captured,
		)
		testing.expectf(
			t,
			!state.voice.muted && voiceControlTestCount == requests,
			"%v: expected nobody told of a mute yet",
			change,
		)

		State_voiceAudioDevicesChanged(&state)
		if change == .Swapped {
			testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, TEST_VOICE_WEBCAM_FOUND)
			sent = testVoiceSentAfterTone(t, &state)
			testing.expectf(t, sent == 0, "expected it muted, got %d frames", sent)
			continue
		}
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
		testing.expectf(t, state.voice.engine == engine, "%v: expected no new engine", change)
		testVoicePutTone(engine.captureStream)
		more := u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES)
		stats := testVoiceWaitCaptured(engine, captured + more).stats
		testing.expectf(
			t,
			stats.framesSent == sent + stats.framesCaptured - captured,
			"%v: expected the frames since then to go out, got %v after %d of %d",
			change,
			stats,
			sent,
			captured,
		)
	}

	// Between the look that finds all of them gone and the new engine nothing goes out either.
	engine := state.voice.engine
	names: [dynamic]string
	defer {
		voiceDeleteNames(&names)
		delete(names)
	}
	append(&names, strings.clone("Studio"))
	testing.expect(t, VoiceEngine_noteMicrophones(engine, &names), "expected them gone")
	testVoiceSetCaptureName(&devices, "Studio")
	before := VoiceEngine_snapshot(engine).stats
	testVoicePutTone(engine.captureStream)
	after := testVoiceWaitCaptured(
		engine,
		before.framesCaptured + u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES),
	).stats
	testing.expectf(
		t,
		after.framesCaptured > before.framesCaptured && after.framesSent == before.framesSent,
		"expected an engine that is about to close kept quiet, got %v after %v",
		after,
		before,
	)

	// The voice thread asks after it has read the samples. SDL connects another one right after it
	// asked: the frame it asked for goes out, and none of what is in the stream from then on.
	testVoiceJoinWithMic(t, &state, 940, &devices, "")
	engine = state.voice.engine
	VoiceEngine_setGateMode(engine, .PushToTalk)
	testVoiceMoveOnAsk(&devices, "Webcam")
	testVoicePutTone(engine.captureStream, common.VOICE_FRAME_SAMPLES)
	sent := testVoiceSentAfterTone(t, &state)
	testing.expectf(t, sent == 1, "expected only the user's own frame to go out, got %d", sent)
	sync.mutex_guard(&devices.captureMutex)
	testing.expectf(
		t,
		devices.leftOnAsk == 0,
		"expected the frame read before the question, got %d bytes that were still there",
		devices.leftOnAsk,
	)
}

// SDL connects the stream to another microphone while voice is being opened, after the engine has
// listed them. The client has not decided about that one, so it is not the one used last: when the
// user's goes it is taken muted, like any other that comes in its place.
@(test)
testVoiceUsesNoMicrophoneItNeverListed :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(941)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	devices.inputs = testVoiceOnlyMic[:]
	devices.outputs = testVoiceTwoOutputs[:]
	State_setVoicePushToTalk(&state, true)
	testVoiceMoveOnAsk(&devices, "Webcam")
	testVoiceJoinWithDevices(&state, 941, &devices, "", "")
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
	sent := testVoiceSentAfterTone(t, &state)
	testing.expectf(t, sent == 0, "expected nothing sent of it, got %d", sent)

	devices.loud = true
	devices.inputs = {"Webcam"}
	State_voiceAudioDevicesChanged(&state)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, TEST_VOICE_WEBCAM_FOUND)
	sent = testVoiceSentAfterTone(t, &state)
	testing.expectf(t, sent == 0, "expected it muted, got %d frames", sent)
}

// A microphone without a name is in no list, so there is no waiting for it to come up there: it is
// opened once and heard. It is nobody's own, so after a reconnect it is muted.
@(test)
testVoiceKeepsAMicrophoneWithoutAName :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(942)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	devices.inputs = testVoiceOnlyMic[:]
	devices.outputs = testVoiceTwoOutputs[:]
	devices.nameless, devices.loud = true, true
	State_setVoicePushToTalk(&state, true)
	testVoiceJoinWithDevices(&state, 942, &devices, "", "")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
	sent := testVoiceSentAfterTone(t, &state)
	testing.expect(t, sent > 0, "expected it to be heard")
	testing.expectf(
		t,
		!testVoiceTickLater(&state) && devices.captureOpens == 1,
		"expected it opened once, got %d",
		devices.captureOpens,
	)

	testApplyDisconnected(&state, 942)
	testApplyConnected(&state, 942, TEST_VOICE_SELF_USER_ID)
	testApplyVoiceParticipants(&state, 942, 2, TEST_VOICE_SELF_USER_ID)
	testVoiceExpectMicrophone(
		t,
		&state,
		&devices,
		"Mic",
		true,
		"Microphone found: unnamed. You are muted.",
	)
}

// The microphone test plays the user to themselves only, so it goes on with whatever microphone
// the system gives it. It ends, with the reason, when there is none, and when voice starts.
@(test)
testVoiceMicrophoneTestFollowsAnyMicrophone :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(939)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	testVoiceJoinWithMic(t, &state, 939, &devices, "")
	testing.expect(t, !State_startVoiceTest(&state), "expected no test beside voice")
	State_leaveVoice(&state)

	devices.loud = false
	devices.audioHeld = true
	testing.expect(t, State_startVoiceTest(&state), "expected the test to start")
	engine := state.voicePanel.testEngine
	testing.expect(t, engine != nil && engine.config.onOutbound == nil, "expected no way out")
	devices.loud = true
	devices.inputs = {"Webcam"}
	testVoiceDefaultMoves(&devices, engine, "Webcam")
	if engine != nil {
		snapshot := testVoiceWaitCaptured(engine, u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES))
		testing.expectf(
			t,
			snapshot.stats.framesSent > 0,
			"expected the user to hear the next microphone, got %v",
			snapshot.stats,
		)
	}
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	testing.expectf(
		t,
		state.voicePanel.testEngine == nil &&
		strings.contains(state.voicePanel.testError, "Microphone not available"),
		"expected the test to end without a microphone, got %q",
		state.voicePanel.testError,
	)

	devices.inputs = {"Webcam"}
	testing.expect(t, State_startVoiceTest(&state), "expected the test to start again")
	_ = State_joinVoice(&state, 939, 2)
	testApplyVoiceParticipants(&state, 939, 2, TEST_VOICE_SELF_USER_ID)
	State_voiceSettingsFrame(&state)
	testing.expect(
		t,
		state.voice.engine != nil && state.voicePanel.testEngine == nil,
		"expected the test to end beside voice",
	)
}

// Whoever joins without a microphone is told why they cannot, as before; the automatic join
// after a reconnect goes on without one, since the session had one.
@(test)
testVoiceJoinNeedsAMicrophone :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(932)
	defer State_deinit(&state)
	sync.mutex_lock(&voiceControlSendBridgeTestMutex)
	defer sync.mutex_unlock(&voiceControlSendBridgeTestMutex)
	testVoiceControlUseStub()
	defer testVoiceControlRestore()

	devices := testVoiceDevices(t)
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, 932, &devices, "", "")
	testing.expectf(
		t,
		state.voice.status == .Unavailable &&
		strings.contains(state.voice.lastError, "Microphone not available"),
		"expected the join to fail for want of a microphone, got %v %q",
		state.voice.status,
		state.voice.lastError,
	)

	devices.inputs = {"Mic"}
	testVoiceJoinWithDevices(&state, 932, &devices, "", "")
	testing.expect(t, state.voice.status == .Joined, "expected to join with a microphone")
	testApplyDisconnected(&state, 932)
	devices.inputs = {}
	testApplyConnected(&state, 932, TEST_VOICE_SELF_USER_ID)
	testApplyVoiceParticipants(&state, 932, 2, TEST_VOICE_SELF_USER_ID)
	testing.expectf(
		t,
		state.voice.status == .Joined &&
		state.voice.engine != nil &&
		len(VoiceEngine_microphoneProblem(state.voice.engine)) > 0,
		"expected the re-join to go on without a microphone, got %v %q",
		state.voice.status,
		state.voice.lastError,
	)
}

// What Windows says when its privacy settings keep the microphone ("Access is denied.") helps
// nobody, so the text names the setting. Everything else keeps SDL's words.
@(test)
testVoiceMicrophoneProblemText :: proc(t: ^testing.T) {
	refused := voiceMicrophoneProblemText("WASAPI: Access is denied.", true)
	testing.expectf(
		t,
		strings.contains(refused, "Privacy & security → Microphone") &&
		strings.contains(refused, "Let desktop apps access your microphone") &&
		len(refused) < VOICE_ERROR_BUFFER_SIZE,
		"expected Windows' setting to be named, got %q",
		refused,
	)
	other := voiceMicrophoneProblemText("No default audio device available", false)
	testing.expectf(
		t,
		other == "Microphone not available: No default audio device available",
		"expected SDL's reason, got %q",
		other,
	)
}
