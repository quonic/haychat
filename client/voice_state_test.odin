#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "opus"
import SDL "vendor:sdl3"

voiceControlSendBridgeTestMutex: sync.Mutex
VOICE_CONTROL_TEST_CAPACITY :: 256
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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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

// The voice thread's first frame, and what the transport knew of the engine then (#456).
@(private = "file")
TestFirstVoiceFrame :: struct {
	worker:    ^ClientNetworkWorker,
	transport: ^ClientServerTransport,
	locked:    bool,
	came:      bool,
	wasBound:  bool,
}

@(private = "file")
testNoteFirstVoiceFrame :: proc(userdata: rawptr, timing: VoiceFrameTiming) {
	first := (^TestFirstVoiceFrame)(userdata)
	if timing.played || sync.atomic_load(&first.came) {
		return
	}
	first.wasBound = sync.atomic_load(&first.transport.voice.engine) != nil
	sync.atomic_store(&first.came, true)
}

// The network's pass is long: it has the lock while the engine starts, for as long as no frame
// came, but at most 200 ms.
@(private = "file")
testHoldWorkerUntilFirstVoiceFrame :: proc(data: rawptr) {
	first := (^TestFirstVoiceFrame)(data)
	ClientNetworkWorker_lock(first.worker)
	sync.atomic_store(&first.locked, true)
	began := time.tick_now()
	for !sync.atomic_load(&first.came) && time.tick_since(began) < 200 * time.Millisecond {
		time.sleep(time.Millisecond)
	}
	ClientNetworkWorker_unlock(first.worker)
}

// The engine's first frame goes out as soon as its thread runs, so the transport has to know the
// engine before that: a frame of an engine that is not bound is dropped (#456: the first word after
// a join was 20 ms shorter on a busy computer).
@(test)
testVoiceEngineIsBoundBeforeItsFirstFrame :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(922)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()
	// A worker without a thread: only its lock is needed.
	state.networkWorker = new(ClientNetworkWorker)
	first := TestFirstVoiceFrame {
		worker    = state.networkWorker,
		transport = &state.serverTransports[State_selectedTransportIndexForServerID(state, 922)],
	}
	State_setVoiceEngineTemplate(
		&state,
		{
			source = {kind = .Tone, toneHz = 440, toneAmplitude = 0.5},
			sink = {kind = .Null},
			gateMode = .VoiceActivity,
			onFrameTiming = testNoteFirstVoiceFrame,
			timingUserdata = &first,
		},
	)
	testing.expect(t, State_joinVoice(&state, 922, 2), "expected the join to go out")

	network := thread.create_and_start_with_data(&first, testHoldWorkerUntilFirstVoiceFrame)
	for !sync.atomic_load(&first.locked) {
		time.sleep(time.Millisecond)
	}
	testApplyVoiceParticipants(&state, 922, 2, TEST_VOICE_SELF_USER_ID)
	thread.join(network)
	thread.destroy(network)
	testing.expect(t, state.voice.status == .Joined, "expected to be in voice")
	began := time.tick_now()
	for !sync.atomic_load(&first.came) && time.tick_since(began) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&first.came), "expected a frame of the tone")
	testing.expect(t, first.wasBound, "the first frame came before the transport knew the engine")
}

// Joining another room leaves the current one first, on whichever server it is.
@(test)
testVoiceJoinLeavesTheCurrentRoomFirst :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(922)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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

// Voice that ends because the engine cannot start ends the camera and screen too: a share from
// before the connection dropped never starts by itself on a later join, and a restart that fails
// leaves no video session behind.
@(test)
testVoiceEngineFailureForgetsTheShares :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	SERVER :: 926
	Case :: enum {
		Rejoin,
		Restart,
	}
	working := VoiceEngineConfig {
		source = {kind = .Silence},
		sink   = {kind = .Null},
	}
	broken := VoiceEngineConfig {
		source = {kind = .File, path = "/nonexistent/haychat-voice.f32"},
		sink   = {kind = .Null},
	}
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()
	for failure in Case {
		state := testVoiceState(SERVER)
		defer State_deinit(&state)
		// Never a real camera or screen, whatever this test finds.
		for kind in common.VideoStreamKind {
			specSet := State_videoSetSourceSpec(&state, kind, "pattern:320x180@10")
			assert(specSet, "expected the spec")
		}
		_ = State_joinVoice(&state, SERVER, 2)
		testApplyVoiceParticipants(&state, SERVER, 2, TEST_VOICE_SELF_USER_ID)
		assert(
			state.voice.status == .Joined && state.video.session != nil,
			"expected a joined session with video",
		)
		// What State_videoStart leaves behind, without a stream that needs the video library.
		for &local in state.video.local {
			local.wanted = true
		}
		switch failure {
		case .Rejoin:
			testApplyDisconnected(&state, SERVER)
			assert(
				state.video.local[.Camera].wanted && state.video.local[.Screen].wanted,
				"expected a lost connection to keep the shares for the re-join",
			)
			State_setVoiceEngineTemplate(&state, broken)
			testApplyConnected(&state, SERVER, TEST_VOICE_SELF_USER_ID)
			testApplyVoiceParticipants(&state, SERVER, 2, TEST_VOICE_SELF_USER_ID)
		case .Restart:
			State_setVoiceEngineTemplate(&state, broken)
			State_voiceRestartEngine(&state)
		}
		assert(
			state.voice.status == .Unavailable && testVoiceLastRequest().kind == .Leave,
			fmt.tprintf("%v: expected Unavailable, got %v", failure, state.voice.status),
		)
		assert(
			state.video.session == nil,
			fmt.tprintf("%v: expected the video session gone", failure),
		)
		for local, kind in state.video.local {
			assert(
				!local.wanted && local.status == .Off,
				fmt.tprintf("%v: expected no %v wanted, got %v", failure, kind, local.status),
			)
		}

		// The user joins again, without Dismiss.
		State_setVoiceEngineTemplate(&state, working)
		assert(State_joinVoice(&state, SERVER, 5), "expected a join from Unavailable")
		testApplyVoiceParticipants(&state, SERVER, 5, TEST_VOICE_SELF_USER_ID)
		assert(state.voice.status == .Joined, "expected the join to work")
		for local, kind in state.video.local {
			assert(
				local.status == .Off && local.sender == nil,
				fmt.tprintf("%v: expected no %v started, got %v", failure, kind, local.status),
			)
		}
	}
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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
// false, the automatic re-join after a reconnect with rejoin true.
@(test)
testVoiceJoinsCarryTheRejoinFlag :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(927)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	_ = State_joinVoice(&state, 927, 2)
	manual := testVoiceLastRequest()
	testing.expectf(
		t,
		manual.kind == .Join && manual.roomID == 2 && !manual.rejoin,
		"expected a manual join without rejoin, got %v",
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
		automatic.rejoin,
		"expected the re-join marked automatic, got %v",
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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	playbackOpens:   int,
	// As on PipeWire (#362): the time that devices need to settle, and the default is opened by
	// its name while it is the only one with it. SDL does not move that stream.
	settling:        time.Duration,
	byName:          bool, // the microphone was last opened so
	defaultAsked:    int, // how often its name was asked for
	// The microphone or the output that is open went, and one of its name is there since.
	replaced:        bool,
	outputReplaced:  bool,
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
			fellBack, byName: bool,
		) {
			devices := (^TestVoiceDevices)(devices)
			devices.captureOpens += 1
			devices.replaced = false
			testVoiceStartAudio(devices)
			devices.followsDefault = !voiceDeviceListed(devices.inputs, name)
			fellBack = devices.followsDefault && name != ""
			byName =
				devices.followsDefault &&
				devices.settling > 0 &&
				slice.count(devices.inputs, devices.systemDefault) == 1
			devices.byName = byName
			devices.followsDefault &&= !byName
			usesDefault := devices.followsDefault || byName
			testVoiceSetCaptureName(
				devices,
				usesDefault ? devices.systemDefault : name,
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
			devices.playbackOpens += 1
			devices.outputReplaced = false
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
		lost = proc(devices: ^VoiceDevices, device: SDL.AudioDeviceID) -> bool {
			devices := (^TestVoiceDevices)(devices)
			if device == TEST_VOICE_PLAYBACK_DEVICE {
				return devices.outputReplaced
			}
			// SDL says nothing of what it moves by itself.
			listed := voiceDeviceListed(devices.inputs, devices.captureName)
			return !devices.followsDefault && (devices.replaced || !listed)
		},
		settle = proc(devices: ^VoiceDevices) -> time.Duration {
			return (^TestVoiceDevices)(devices).settling
		},
		defaultInput = proc(devices: ^VoiceDevices) -> string {
			devices := (^TestVoiceDevices)(devices)
			devices.defaultAsked += 1
			return devices.systemDefault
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

// Longer than any of these tests takes, so that nothing settles before testVoiceTickLater.
@(private = "file")
TEST_VOICE_SETTLING :: 10 * time.Minute

// A pass of the client's loop after the system had its time to name another default, and the
// devices theirs to settle.
@(private = "file")
testVoiceTickLater :: proc(state: ^State) -> bool {
	earlier := time.tick_add(time.tick_now(), -TEST_VOICE_SETTLING)
	if state.voice.engine != nil {
		state.voice.engine.microphoneTriedAt = earlier
	}
	state.voice.devices.changedAt = earlier
	state.voice.devices.askedAt = earlier
	return State_voiceDevicesTick(state)
}

// SDL tells of a device that came or went, and where devices have to settle they do.
@(private = "file")
testVoiceDevicesChanged :: proc(state: ^State, devices: ^TestVoiceDevices) {
	State_voiceAudioDevicesChanged(state)
	if devices.settling > 0 {
		_ = testVoiceTickLater(state)
	}
}

// What SDL finds when its audio starts with an engine: the first microphone is the default. On
// PipeWire the default is the system's and stays what it was.
@(private = "file")
testVoiceStartAudio :: proc(devices: ^TestVoiceDevices) {
	if devices.settling > 0 && voiceDeviceListed(devices.inputs, devices.systemDefault) {
		return
	}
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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
@(private = "file")
testVoiceFoundMicrophone :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()
	FOUND :: "Microphone found: Webcam C920. You are muted."

	devices := testVoiceDevices(t)
	devices.settling = settling
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers", "Headset"}
	testVoiceJoinWithDevices(&state, serverID, &devices, "", "")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
	plug :: proc(state: ^State, devices: ^TestVoiceDevices, inputs: []string) {
		devices.inputs = {}
		testVoiceDevicesChanged(state, devices)
		devices.inputs = inputs
		testVoiceDevicesChanged(state, devices)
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
	testVoiceDevicesChanged(&state, &devices)
	testing.expect(t, !testVoiceTickLater(&state), "expected nothing new")
	requests := voiceControlTestCount
	testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
	testing.expect(t, testVoiceTickLater(&state), "expected the voice bar to change")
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
			State_voiceLeft(&state, serverID, 2, &reason)
		}
		_ = State_joinVoice(&state, serverID, 2)
		testApplyVoiceParticipants(&state, serverID, 2, TEST_VOICE_SELF_USER_ID)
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

@(test)
testVoiceFoundMicrophoneIsMuted :: proc(t: ^testing.T) {
	testVoiceFoundMicrophone(t, 933, 0)
}

@(test)
testVoiceFoundMicrophoneIsMutedOnPipeWire :: proc(t: ^testing.T) {
	testVoiceFoundMicrophone(t, 943, TEST_VOICE_SETTLING)
}

// The automatic join after a reconnect is not the user's doing either.
@(private = "file")
testVoiceRejoin :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()
	reconnect :: proc(state: ^State, devices: ^TestVoiceDevices, inputs: []string) {
		serverID := state.voice.serverID
		testApplyDisconnected(state, serverID)
		devices.inputs = inputs
		testApplyConnected(state, serverID, TEST_VOICE_SELF_USER_ID)
		testApplyVoiceParticipants(state, serverID, 2, TEST_VOICE_SELF_USER_ID)
	}
	FOUND :: "Microphone found: Webcam. You are muted."

	devices := testVoiceDevices(t)
	devices.settling = settling
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, serverID, &devices, "", "")
	reconnect(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// The session begins without one, and then one is plugged in.
	reconnect(&state, &devices, {})
	devices.inputs = {"Webcam"}
	testVoiceDevicesChanged(&state, &devices)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	reconnect(&state, &devices, {"Webcam"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	reconnect(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	State_setVoiceMuted(&state, false)
	reconnect(&state, &devices, {})
	devices.inputs = {"Mic"}
	testVoiceDevicesChanged(&state, &devices)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// The microphones were changed while the connection was away.
	reconnect(&state, &devices, {"Webcam"})
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	State_setVoiceMuted(&state, false)

	// The system's default moved while voice ran: that one is the user's then.
	devices.inputs = {"Webcam", "Mic"}
	testVoiceDevicesChanged(&state, &devices)
	testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
	if settling > 0 {
		_ = testVoiceTickLater(&state)
	}
	reconnect(&state, &devices, {"Mic"})
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	// A join by the user is a word, whatever microphone there is, also when the session before it
	// was without one.
	for lost in ([]bool{false, true}) {
		devices.inputs = lost ? []string{} : {"Mic"}
		testVoiceDevicesChanged(&state, &devices)
		State_leaveVoice(&state)
		devices.inputs = {"Webcam"}
		_ = State_joinVoice(&state, serverID, 2)
		testApplyVoiceParticipants(&state, serverID, 2, TEST_VOICE_SELF_USER_ID)
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
		// For the next round.
		devices.inputs = {"Webcam", "Mic"}
		testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
		testVoiceDevicesChanged(&state, &devices)
	}
}

@(test)
testVoiceRejoinMutesAnotherMicrophone :: proc(t: ^testing.T) {
	testVoiceRejoin(t, 934, 0)
}

@(test)
testVoiceRejoinMutesAnotherMicrophoneOnPipeWire :: proc(t: ^testing.T) {
	testVoiceRejoin(t, 944, TEST_VOICE_SETTLING)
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
@(private = "file")
testVoiceNextMicrophone :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	Settings :: enum {
		Closed,
		Open,
		ClosedMeanwhile, // after the microphone went, before the next one comes
	}
	devices := testVoiceDevices(t)
	devices.settling = settling
	for input in ([]string{"", "Studio", "Mic"}) {
		for settings in Settings {
			for own in ([]bool{false, true}) {
				devices.audioHeld = settings != .Closed
				testVoiceJoinWithMic(t, &state, serverID, &devices, input)
				devices.inputs = {}
				testVoiceDevicesChanged(&state, &devices)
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
				testVoiceDevicesChanged(&state, &devices)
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

@(test)
testVoiceMutesTheMicrophoneSDLConnects :: proc(t: ^testing.T) {
	testVoiceNextMicrophone(t, 936, 0)
}

@(test)
testVoiceMutesTheMicrophoneSDLConnectsOnPipeWire :: proc(t: ^testing.T) {
	testVoiceNextMicrophone(t, 945, TEST_VOICE_SETTLING)
}

// Microphones that go while the engine is being opened: what SDL opened then is not kept. While the
// system has yet to name another default, that is tried now and then; one that is there but refused
// is tried again only when the list changes.
@(private = "file")
testVoiceMicrophoneThatWent :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = settling
	devices.audioHeld = true
	FOUND :: "Microphone found: Webcam. You are muted."
	Left :: enum {
		Nothing,
		Another, // that came at once
		Both, // the other one was there
	}
	for left in Left {
		testVoiceJoinWithMic(t, &state, serverID, &devices, "")
		if left == .Both {
			devices.inputs = {"Mic", "Webcam"}
			testVoiceDevicesChanged(&state, &devices)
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
		testVoiceDevicesChanged(&state, &devices)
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
		testVoiceJoinWithMic(t, &state, serverID, &devices, "")
		devices.inputs = {"Mic", "Webcam"}
		testVoiceDevicesChanged(&state, &devices)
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
		testVoiceDevicesChanged(&state, &devices)
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)
	}

	// The next one comes right after the client has seen that there was none, and SDL has connected
	// the stream before the engine is closed.
	testVoiceJoinWithMic(t, &state, serverID, &devices, "")
	devices.inputs = {}
	devices.afterNone = {"Webcam"}
	testVoiceDevicesChanged(&state, &devices)
	testVoiceExpectMicrophone(t, &state, &devices, "Webcam", true, FOUND)

	testVoiceJoinWithMic(t, &state, serverID, &devices, "")
	devices.inputs = {}
	testVoiceDevicesChanged(&state, &devices)
	devices.inputs = {"Webcam"}
	devices.refused = "Webcam"
	testVoiceDevicesChanged(&state, &devices)
	testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
	opens := devices.captureOpens
	for _ in 0 ..< 3 {
		_ = testVoiceTickLater(&state)
		testVoiceDevicesChanged(&state, &devices)
	}
	testing.expectf(
		t,
		state.voice.status == .Joined && devices.captureOpens == opens + 1,
		"expected one try at a default that does not open, got %d",
		devices.captureOpens - opens,
	)
}

@(test)
testVoiceKeepsNoMicrophoneThatWent :: proc(t: ^testing.T) {
	testVoiceMicrophoneThatWent(t, 937, 0)
}

@(test)
testVoiceKeepsNoMicrophoneThatWentOnPipeWire :: proc(t: ^testing.T) {
	testVoiceMicrophoneThatWent(t, 949, TEST_VOICE_SETTLING)
}

// While one of the microphones stays, the system's default is the user's, whichever it is, with
// Settings open or closed: another default is chosen, or theirs goes. When all of them went before
// the client looked, the one that is there instead is not. One that was chosen by name is another
// matter: when it goes, what stands in for it is muted.
@(private = "file")
testVoiceSystemsDefault :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = settling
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
				testVoiceJoinWithMic(t, &state, serverID, &devices, input)
				if change == .Chosen || change == .Goes {
					devices.inputs = {"Mic", "Webcam"}
					testVoiceDevicesChanged(&state, &devices)
				}
				if change != .Chosen {
					devices.inputs = {"Webcam"}
				}
				testVoiceDevicesChanged(&state, &devices)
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
				testVoiceDevicesChanged(&state, &devices)
				devices.inputs = {"Webcam"}
				testVoiceDevicesChanged(&state, &devices)
				testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, "")
			}
		}
	}

	// The one that stood in is the user's once they unmute, whatever is opened again.
	testVoiceJoinWithMic(t, &state, serverID, &devices, "Mic")
	devices.inputs = {"Webcam"}
	testVoiceDevicesChanged(&state, &devices)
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

@(test)
testVoiceFollowsTheSystemsDefault :: proc(t: ^testing.T) {
	testVoiceSystemsDefault(t, 938, 0)
}

@(test)
testVoiceFollowsTheSystemsDefaultOnPipeWire :: proc(t: ^testing.T) {
	testVoiceSystemsDefault(t, 946, TEST_VOICE_SETTLING)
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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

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

// ── Devices that have to settle (#362) ────────────────────────────

// On PipeWire nothing is opened while devices come and go, whether the user's microphone went or
// their output, and what is due then is opened once. Meanwhile the microphone that went is not
// heard, and whoever joins is not kept waiting.
@(test)
testVoiceWaitsForDevicesToSettle :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(947)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = TEST_VOICE_SETTLING
	Kind :: enum {
		Default,
		StoodIn, // the default, in place of a chosen one that is not there
		Named,
		Output, // the chosen output goes, the microphone stays
	}
	for kind in Kind {
		State_leaveVoice(&state)
		State_setVoiceMuted(&state, false)
		devices.loud = false
		devices.inputs = {"Mic", "Webcam", "Laptop"}
		devices.outputs = {"Speakers", "Headset"}
		devices.systemDefault = "Mic"
		// One that came just now: the user asked to join, so that is not put off.
		State_voiceAudioDevicesChanged(&state)
		input := ""
		#partial switch kind {
		case .StoodIn:
			input = "Studio"
		case .Named:
			input = "Mic"
		}
		testVoiceJoinWithDevices(&state, 947, &devices, input, "Headset")
		VoiceEngine_setGateMode(state.voice.engine, .PushToTalk)
		State_setVoicePushToTalk(&state, true)
		fallback := kind == .StoodIn ? VOICE_DEVICE_FALLBACK_NOTE : ""
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, fallback)
		engine := state.voice.engine
		opens, outputs := devices.captureOpens, devices.playbackOpens

		// Two go, one after the other. Only what is there at the end is opened.
		if kind == .Output {
			devices.outputs = {"Speakers"}
		} else {
			devices.inputs = {"Webcam", "Laptop"}
			devices.systemDefault = "Webcam"
		}
		State_voiceAudioDevicesChanged(&state)
		devices.inputs = kind == .Output ? {"Mic", "Laptop"} : {"Laptop"}
		State_voiceAudioDevicesChanged(&state)
		for _ in 0 ..< 3 {
			_ = State_voiceDevicesTick(&state)
			_ = State_voiceRetryMicrophone(&state)
		}
		testing.expectf(
			t,
			state.voice.engine == engine &&
			devices.captureOpens == opens &&
			devices.playbackOpens == outputs,
			"%v: expected nothing opened yet, got %d and %d",
			kind,
			devices.captureOpens - opens,
			devices.playbackOpens - outputs,
		)
		if kind != .Output {
			before := VoiceEngine_snapshot(engine).stats
			testVoicePutTone(engine.captureStream)
			more := u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES)
			after := testVoiceWaitCaptured(engine, before.framesCaptured + more).stats
			// The first of them may have been on its way when the microphone went.
			testing.expectf(
				t,
				after.framesSent <= before.framesSent + 1,
				"%v: expected nothing sent of a microphone that went, got %v after %v",
				kind,
				after,
				before,
			)
			devices.systemDefault = "Laptop"
		}
		testing.expectf(t, testVoiceTickLater(&state), "%v: expected the engine again", kind)
		testing.expectf(
			t,
			!testVoiceTickLater(&state) &&
			devices.captureOpens == opens + 1 &&
			devices.playbackOpens == outputs + 1,
			"%v: expected it opened once, got %d and %d",
			kind,
			devices.captureOpens - opens,
			devices.playbackOpens - outputs,
		)
		// The default follows to one that was there before. A chosen one is stood in for.
		muted := kind == .Named
		note := kind == .Output ? VOICE_DEVICE_FALLBACK_NOTE : fallback
		if muted {
			note = "Microphone found: Laptop. You are muted."
		}
		testVoiceExpectMicrophone(
			t,
			&state,
			&devices,
			kind == .Output ? "Mic" : "Laptop",
			muted,
			note,
		)
		State_setVoicePushToTalk(&state, false)
	}

	// An output that comes back in time is another device to SDL: what was open is still gone.
	State_leaveVoice(&state)
	devices.outputs = testVoiceTwoOutputs[:]
	testVoiceJoinWithDevices(&state, 947, &devices, "", "Headset")
	outputs := devices.playbackOpens
	devices.outputs = {"Speakers"}
	State_voiceAudioDevicesChanged(&state)
	devices.outputs = testVoiceTwoOutputs[:]
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		devices.playbackOpens == outputs &&
		testVoiceTickLater(&state) &&
		devices.playbackOpens == outputs + 1 &&
		devices.playbackName == "Headset",
		"expected the output opened again",
	)

	// Without a microphone, the window's focus does not hurry one that has just come.
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	_ = testVoiceTickLater(&state)
	devices.inputs = {"Mic"}
	devices.refused = "Mic"
	State_voiceAudioDevicesChanged(&state)
	_ = testVoiceTickLater(&state)
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		!State_voiceRetryMicrophone(&state) &&
		testVoiceTickLater(&state) &&
		state.voice.engine.microphoneMissing &&
		!testVoiceTickLater(&state),
		"expected one look, and the voice bar drawn again: the reason may be another one",
	)
	devices.refused = ""
	State_voiceAudioDevicesChanged(&state)
	testing.expect(
		t,
		state.voice.engine.microphoneMissing &&
		!State_voiceRetryMicrophone(&state) &&
		!State_voiceDevicesTick(&state),
		"expected no microphone opened yet",
	)
	// Nor is that lost: nothing else would open this one.
	testing.expect(
		t,
		testVoiceTickLater(&state) && !state.voice.engine.microphoneMissing,
		"expected it once they have settled",
	)
	// Where the engine is opened again anyway that is enough.
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	_ = testVoiceTickLater(&state)
	devices.inputs = {"Mic"}
	State_voiceAudioDevicesChanged(&state)
	opens := devices.captureOpens
	testing.expect(
		t,
		!State_voiceRetryMicrophone(&state) &&
		testVoiceTickLater(&state) &&
		!testVoiceTickLater(&state) &&
		devices.captureOpens == opens + 1,
		"expected the microphone opened once",
	)

	// Leaving or opening the engine for something else leaves nothing to be opened again.
	for leaves in ([]bool{false, true}) {
		testVoiceJoinWithMic(t, &state, 947, &devices, "")
		devices.inputs = {}
		State_voiceAudioDevicesChanged(&state)
		if leaves {
			devices.inputs = testVoiceOnlyMic[:]
			State_leaveVoice(&state)
			_ = State_joinVoice(&state, 947, 2)
			testApplyVoiceParticipants(&state, 947, 2, TEST_VOICE_SELF_USER_ID)
		} else {
			State_voiceRestartEngine(&state)
		}
		engine := state.voice.engine
		testing.expectf(
			t,
			!testVoiceTickLater(&state) && state.voice.engine == engine,
			"expected nothing left to open, left %v",
			leaves,
		)
	}
}

// The clock goes on by step for all that waits for the devices.
@(private = "file")
testVoiceClockOn :: proc(state: ^State, step: time.Duration) {
	watch := &state.voice.devices
	watch.changedAt = time.tick_add(watch.changedAt, -step)
	watch.askedAt = time.tick_add(watch.askedAt, -step)
	if watch.waitsSince != {} {
		watch.waitsSince = time.tick_add(watch.waitsSince, -step)
	}
	if state.voice.engine != nil {
		triedAt := &state.voice.engine.microphoneTriedAt
		triedAt^ = time.tick_add(triedAt^, -step)
	}
}

// A hub or a headset that connects over and over never leaves the devices alone. Voice waits for
// them only so long, and from when it needs another device.
@(test)
testVoiceWaitsOnlySoLongForDevices :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(955)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = TEST_VOICE_SETTLING
	devices.inputs = {"Mic", "Webcam", "Laptop"}
	devices.systemDefault = "Mic"
	devices.outputs = testVoiceTwoOutputs[:]
	testVoiceJoinWithDevices(&state, 955, &devices, "", "Headset")

	// What comes and goes, one of the two every STEP.
	STEP :: TEST_VOICE_SETTLING / 3
	STEPS_MAX :: 3 * VOICE_DEVICES_WAITS_MAX
	outputs := [2][]string{{"Speakers", "Headset"}, {"Speakers", "Headset", "Hub"}}
	Round :: struct {
		inputs:     []string,
		uses, note: string,
		reopens:    bool,
	}
	rounds := [?]Round {
		{{"Mic", "Webcam", "Laptop"}, "Mic", "", false}, // nothing that voice uses goes
		{{"Webcam", "Laptop"}, "Webcam", "", true},
		{{"Laptop"}, "Laptop", "", true}, // that waits anew
		{{"Laptop"}, "Laptop", "", false},
	}
	for round, index in rounds {
		opens := devices.captureOpens
		devices.inputs = round.inputs
		devices.systemDefault = round.inputs[0]
		State_voiceAudioDevicesChanged(&state)
		for step in 1 ..= STEPS_MAX {
			testVoiceClockOn(&state, STEP)
			// By the event or by the loop, whichever is first.
			if (step + index) % 2 == 0 {
				_ = State_voiceDevicesTick(&state)
			}
			devices.outputs = outputs[step % 2]
			State_voiceAudioDevicesChanged(&state)
			if round.uses == "Webcam" && step == STEPS_MAX {
				// The next event that needs a device waits anew, however soon it comes.
				devices.replaced = true
				State_voiceAudioDevicesChanged(&state)
			}
			_ = State_voiceDevicesTick(&state)
			expected := opens + (round.reopens && step == STEPS_MAX ? 1 : 0)
			testing.expectf(
				t,
				devices.captureOpens == expected,
				"round %d, step %d: expected %d microphones opened, got %d",
				index,
				step,
				expected,
				devices.captureOpens,
			)
		}
		testVoiceExpectMicrophone(t, &state, &devices, round.uses, false, round.note)
	}

	// So does the look for a microphone after the window got the focus.
	devices.refused = "Laptop"
	devices.replaced = true
	State_voiceAudioDevicesChanged(&state)
	_ = testVoiceTickLater(&state)
	testing.expect(t, state.voice.engine.microphoneMissing, "expected none")
	devices.refused = ""
	State_voiceAudioDevicesChanged(&state)
	for step in 0 ..= STEPS_MAX {
		if step > 0 {
			testVoiceClockOn(&state, STEP)
		}
		devices.outputs = outputs[step % 2]
		State_voiceAudioDevicesChanged(&state)
		if step == 0 {
			_ = State_voiceRetryMicrophone(&state)
		}
		_ = State_voiceDevicesTick(&state)
		testing.expectf(
			t,
			state.voice.engine.microphoneMissing == (step < STEPS_MAX),
			"step %d: expected it opened at the last",
			step,
		)
	}
	engine := state.voice.engine
	testing.expect(
		t,
		!testVoiceTickLater(&state) && state.voice.engine == engine,
		"expected nothing left to open",
	)

	// How long an engine waited that is closed by now does not count for the next one.
	devices.replaced = true
	State_voiceAudioDevicesChanged(&state)
	State_leaveVoice(&state)
	_ = State_voiceDevicesTick(&state)
	testVoiceClockOn(&state, STEP * STEPS_MAX)
	testVoiceJoinWithDevices(&state, 955, &devices, "", "Headset")
	opens := devices.captureOpens
	devices.replaced = true
	State_voiceAudioDevicesChanged(&state)
	testing.expect(t, devices.captureOpens == opens, "expected it to wait anew")
}

// The default that stands in for a chosen microphone follows the system without a mute, but not
// when the user has just chosen another one that is not to be had, and not after a time without
// any: then it is not the one that they were heard with.
@(test)
testVoiceStandInStartsAnew :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(956)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = TEST_VOICE_SETTLING
	devices.outputs = {"Speakers"}
	for chooses in ([]bool{true, false}) {
		State_leaveVoice(&state)
		State_setVoiceMuted(&state, false)
		devices.inputs = {"Mic", "Webcam", "Laptop"}
		devices.systemDefault = "Mic"
		testVoiceJoinWithDevices(&state, 956, &devices, "Studio", "")
		testVoiceExpectMicrophone(
			t,
			&state,
			&devices,
			"Mic",
			false,
			VOICE_DEVICE_FALLBACK_NOTE,
		)
		if chooses {
			// Webcam goes as it is chosen.
			devices.inputs = {"Mic", "Laptop"}
			devices.systemDefault = "Laptop"
			settings := State_voiceSettings(&state)
			settings.inputDevice = "Webcam"
			State_applyVoiceSettings(&state, settings)
		} else {
			// The system takes its time to name another default.
			devices.audioHeld = true
			devices.inputs = {"Laptop"}
			testVoiceDevicesChanged(&state, &devices)
			testing.expect(t, state.voice.engine.microphonePending, "expected none yet")
			devices.systemDefault = "Laptop"
			testing.expect(t, testVoiceTickLater(&state), "expected the next one")
		}
		testVoiceExpectMicrophone(
			t,
			&state,
			&devices,
			"Laptop",
			true,
			"Microphone found: Laptop. You are muted.",
		)
	}
}

// A device goes and is back before the client looks, as Bluetooth headsets do when they change
// their profile: the list is the same, but what is open is dead. It is opened again, as it was.
@(test)
testVoiceReopensAReplacedDevice :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(950)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	for settling in ([]time.Duration{0, TEST_VOICE_SETTLING}) {
		for input in ([]string{"", "Mic"}) {
			devices.settling = settling
			testVoiceJoinWithMic(t, &state, 950, &devices, input)
			opens := devices.captureOpens
			testVoiceDevicesChanged(&state, &devices)
			testing.expect(t, devices.captureOpens == opens, "expected nothing to do")
			devices.replaced = true
			testVoiceDevicesChanged(&state, &devices)
			// SDL moves the default by itself, but for the one opened by its name.
			own := input == "" && settling == 0
			testing.expectf(
				t,
				devices.captureOpens == (own ? opens : opens + 1),
				"%q, %v: expected the microphone opened again, got %d",
				input,
				settling,
				devices.captureOpens - opens,
			)
			testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

			opens = devices.playbackOpens
			devices.outputReplaced = true
			testVoiceDevicesChanged(&state, &devices)
			testing.expect(t, devices.playbackOpens == opens + 1, "expected the output again")
		}
	}
}

// HayChat follows the system's default itself on PipeWire, for voice and for the microphone test,
// and mutes no more than where SDL does it. Two microphones of one name cannot be told apart: the
// default is SDL's then.
@(test)
testVoiceFollowsTheDefaultByName :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(948)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = TEST_VOICE_SETTLING
	devices.outputs = testVoiceTwoOutputs[:]
	for input in ([]string{"", "Studio", "Mic"}) {
		State_leaveVoice(&state)
		devices.inputs = {"Mic", "Webcam"}
		devices.systemDefault = "Mic"
		testVoiceJoinWithDevices(&state, 948, &devices, input, "")
		opens, requests := devices.captureOpens, voiceControlTestCount
		note := input == "Studio" ? VOICE_DEVICE_FALLBACK_NOTE : ""
		testing.expectf(
			t,
			!testVoiceTickLater(&state) && devices.captureOpens == opens,
			"%q: expected the default left alone while it stays",
			input,
		)

		devices.systemDefault = "Webcam"
		state.voice.devices.askedAt = time.tick_add(time.tick_now(), TEST_VOICE_SETTLING)
		testing.expectf(
			t,
			!State_voiceDevicesTick(&state) && devices.captureOpens == opens,
			"%q: expected it asked for now and then only",
			input,
		)
		// To ask may mean to open it, so not while devices come and go either.
		asked := devices.defaultAsked
		state.voice.devices.askedAt = time.tick_add(time.tick_now(), -TEST_VOICE_SETTLING)
		State_voiceAudioDevicesChanged(&state)
		_ = State_voiceDevicesTick(&state)
		testing.expectf(t, devices.defaultAsked == asked, "%q: expected it not asked for", input)
		followed := testVoiceTickLater(&state)
		testing.expectf(
			t,
			time.tick_since(state.voice.devices.askedAt) < TEST_VOICE_SETTLING || input == "Mic",
			"%q: expected the time noted",
			input,
		)
		if input == "Mic" {
			testing.expect(t, !followed, "expected a chosen one kept")
			testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
			continue
		}
		testing.expectf(t, followed, "%q: expected the next default", input)
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", false, note)
		testing.expectf(
			t,
			voiceControlTestCount == requests && !testVoiceTickLater(&state),
			"%q: expected the server told nothing, and it opened once",
			input,
		)

		// SDL 3.2 goes on with a default that went until the system names the next one.
		devices.systemDefault = "Gone"
		opens = devices.captureOpens
		testing.expectf(
			t,
			!testVoiceTickLater(&state) && devices.captureOpens == opens,
			"%q: expected no default that is not there",
			input,
		)
		devices.systemDefault = "Webcam"

		// A second one of that name, which then is the only one again.
		devices.inputs = {"Mic", "Webcam", "Webcam"}
		testVoiceDevicesChanged(&state, &devices)
		testing.expectf(
			t,
			devices.followsDefault && devices.captureOpens == opens + 1,
			"%q: expected the default left to SDL",
			input,
		)
		testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
		testing.expectf(
			t,
			!testVoiceTickLater(&state) && devices.captureOpens == opens + 1,
			"%q: expected HayChat to leave it alone",
			input,
		)
		testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
		testVoiceDevicesChanged(&state, &devices)
		testing.expectf(
			t,
			devices.captureOpens == opens + 1,
			"%q: expected it opened once for two of one name",
			input,
		)
		testVoiceDefaultMoves(&devices, state.voice.engine, "Mic")
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, note)
	}
	State_leaveVoice(&state)

	devices.inputs = {"Mic", "Webcam"}
	devices.systemDefault = "Mic"
	State_setVoiceEngineTemplate(
		&state,
		{source = {kind = .Device}, sink = {kind = .Device}, devices = &devices},
	)
	testing.expect(t, State_startVoiceTest(&state), "expected the test to start")
	devices.systemDefault = "Webcam"
	testing.expect(
		t,
		testVoiceTickLater(&state) && devices.captureName == "Webcam",
		"expected the test to follow the default",
	)
	devices.inputs = {"Mic"}
	devices.systemDefault = "Mic"
	State_voiceAudioDevicesChanged(&state)
	testing.expect(t, devices.captureName == "Webcam", "expected the test to wait")
	testing.expect(
		t,
		testVoiceTickLater(&state) &&
		state.voicePanel.testEngine != nil &&
		devices.captureName == "Mic",
		"expected the test to go on with the microphone that is left",
	)
	State_voiceAudioDevicesChanged(&state)
	devices.inputs = {}
	State_voiceAudioDevicesChanged(&state)
	State_stopVoiceTest(&state)
	devices.inputs = {"Mic"}
	testing.expect(t, State_startVoiceTest(&state), "expected the test to start again")
	engine := state.voicePanel.testEngine
	testing.expect(
		t,
		!testVoiceTickLater(&state) && state.voicePanel.testEngine == engine,
		"expected nothing left to open",
	)
	State_stopVoiceTest(&state)
}

// ── Voice without a microphone (#320) ─────────────────────────────

// Whoever joins while there is no microphone hears the others and is shown as muted to them. They
// cannot unmute until one is there, and whichever comes next is taken muted, their own too: they
// have not been heard in this session.
@(private = "file")
testVoiceJoinsWithoutMicrophone :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()
	FOUND :: "Microphone found: Mic. You are muted."

	devices := testVoiceDevices(t)
	devices.settling = settling
	devices.outputs = {"Speakers"}
	// One that the user spoke with in an earlier session is no exception.
	devices.inputs = {"Mic"}
	testVoiceJoinWithDevices(&state, serverID, &devices, "", "")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
	State_leaveVoice(&state)

	// There is none, one is refused, or the system still has the one that went as its default.
	Without :: enum {
		None,
		Refused,
		Pending,
	}
	for without in Without {
		if without == .Pending && settling > 0 {
			// There the default is the system's own.
			continue
		}
		problem := "No default audio device available"
		devices.inputs = {}
		switch without {
		case .None:
		case .Refused:
			devices.inputs = {"Mic"}
			devices.refused = "Mic"
			problem = "Refused by the test"
		case .Pending:
			// While Settings → Voice is open SDL keeps the default that went.
			devices.audioHeld = true
			devices.systemDefault = "Gone"
			devices.inputs = {"Mic"}
			problem = VOICE_MICROPHONE_PENDING_PROBLEM
		}
		testVoiceJoinWithDevices(&state, serverID, &devices, "", "")
		view := buildVoiceBarView(&state)
		if !testing.expectf(
			t,
			state.voice.status == .Joined &&
			state.voice.engine != nil &&
			strings.contains(view.note, problem) &&
			strings.contains(view.note, "You hear the others") &&
			view.muted &&
			view.muteBlocker == VOICE_UNMUTE_NO_MICROPHONE,
			"%v: expected to listen, got %v %q, %q, muted %v (%q)",
			without,
			state.voice.status,
			state.voice.lastError,
			view.note,
			view.muted,
			view.muteBlocker,
		) {
			return
		}
		last := testVoiceLastRequest()
		testing.expectf(
			t,
			last.kind == .State && last.muted && !state.voice.muted,
			"%v: expected the others told, and the user's own choice kept, got %v",
			without,
			last,
		)

		// Neither Unmute nor push-to-talk does anything.
		requests := voiceControlTestCount
		State_setVoiceMuted(&state, false)
		VoiceEngine_setGateMode(state.voice.engine, .PushToTalk)
		State_setVoicePushToTalk(&state, true)
		snapshot := testVoiceWaitCaptured(state.voice.engine, 5)
		State_setVoicePushToTalk(&state, false)
		testing.expectf(
			t,
			snapshot.stats.framesCaptured >= 5 &&
			snapshot.stats.framesSent == 0 &&
			voiceControlTestCount == requests,
			"%v: expected nothing sent, got %v",
			without,
			snapshot.stats,
		)

		// Not one frame of the next microphone goes out before Unmute.
		devices.loud = true
		devices.refused = ""
		devices.audioHeld = false
		if without == .None {
			devices.inputs = {"Mic"}
			testVoiceDevicesChanged(&state, &devices)
		} else {
			devices.systemDefault = "Mic"
			// The focus comes back from the system's settings, or the system's default moves.
			got := false
			if without == .Refused {
				got = State_voiceRetryMicrophone(&state)
			} else {
				got = testVoiceTickLater(&state)
			}
			testing.expectf(t, got, "%v: expected the microphone", without)
		}
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, FOUND)
		testing.expectf(
			t,
			state.voice.muted &&
			testVoiceLastRequest().muted &&
			len(buildVoiceBarView(&state).muteBlocker) == 0,
			"%v: expected the mute to be the user's to take back",
			without,
		)
		if state.voice.engine != nil {
			waiting := u64(VOICE_CAPTURE_MAX_BACKLOG_FRAMES)
			heard := testVoiceWaitCaptured(state.voice.engine, waiting)
			testing.expectf(
				t,
				heard.stats.framesCaptured >= waiting && heard.stats.framesSent == 0,
				"%v: expected a loud microphone kept to itself, got %v",
				without,
				heard.stats,
			)
		}
		State_setVoiceMuted(&state, false)
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
		last = testVoiceLastRequest()
		testing.expect(t, last.kind == .State && !last.muted, "expected the server told of Unmute")
		devices.loud = false
		State_leaveVoice(&state)
	}

	// The one chosen by name comes muted too, also after a reconnect in between, and one that the
	// user only now picks in Settings.
	Way :: enum {
		Plugged,
		Reconnected,
		Picked,
	}
	for way in Way {
		devices.inputs = {}
		chosen := way == .Picked ? "" : "Studio"
		testVoiceJoinWithDevices(&state, serverID, &devices, chosen, "")
		switch way {
		case .Plugged:
			devices.inputs = {"Studio"}
			testVoiceDevicesChanged(&state, &devices)
		case .Reconnected:
			testApplyDisconnected(&state, serverID)
			view := buildVoiceBarView(&state)
			testing.expect(
				t,
				view.kind == .Rejoining && view.muted && len(view.muteBlocker) > 0,
				"expected the bar to say so while voice waits for the server",
			)
			devices.inputs = {"Studio"}
			testApplyConnected(&state, serverID, TEST_VOICE_SELF_USER_ID)
			last := testVoiceLastRequest()
			testing.expect(t, last.kind == .Join && last.muted, "expected to re-join as muted")
			testApplyVoiceParticipants(&state, serverID, 2, TEST_VOICE_SELF_USER_ID)
		case .Picked:
			// SDL's events may come later than the list.
			devices.inputs = {"Studio"}
			settings := State_voiceSettings(&state)
			settings.inputDevice = "Studio"
			State_applyVoiceSettings(&state, settings)
		}
		testVoiceExpectMicrophone(
			t,
			&state,
			&devices,
			"Studio",
			true,
			"Microphone found: Studio. You are muted.",
		)
		State_setVoiceMuted(&state, false)
		testVoiceExpectMicrophone(t, &state, &devices, "Studio", false, "")
		State_leaveVoice(&state)
	}

	// The next join with a microphone is a new session: no mute is left of the one without.
	devices.inputs = {}
	testVoiceJoinWithDevices(&state, serverID, &devices, "", "")
	State_leaveVoice(&state)
	devices.inputs = {"Mic"}
	testing.expect(t, State_joinVoice(&state, serverID, 2), "expected the join sent")
	last := testVoiceLastRequest()
	view := buildVoiceBarView(&state)
	testing.expect(
		t,
		last.kind == .Join && !last.muted && !view.muted && len(view.muteBlocker) == 0,
		"expected to join unmuted",
	)
	testApplyVoiceParticipants(&state, serverID, 2, TEST_VOICE_SELF_USER_ID)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
}

@(test)
testVoiceJoinsWithoutAMicrophone :: proc(t: ^testing.T) {
	testVoiceJoinsWithoutMicrophone(t, 932, 0)
}

@(test)
testVoiceJoinsWithoutAMicrophoneOnPipeWire :: proc(t: ^testing.T) {
	testVoiceJoinsWithoutMicrophone(t, 951, TEST_VOICE_SETTLING)
}

// A session that loses its microphone is muted to the others for as long, and the user's own comes
// back as it was (#319). Until then they can mute for when it is back, but not unmute.
@(test)
testVoiceWithoutItsMicrophoneIsMutedToOthers :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(952)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, 952, &devices, "", "")
	testing.expect(t, testVoiceLastRequest().kind == .Join, "expected only the join sent")
	for mute in ([]bool{false, true}) {
		devices.inputs = {}
		testVoiceDevicesChanged(&state, &devices)
		last := testVoiceLastRequest()
		view := buildVoiceBarView(&state)
		testing.expectf(
			t,
			last.kind == .State && last.muted && !view.muted && len(view.muteBlocker) == 0,
			"expected the others told and Mute left to the user, got %v, muted %v (%q)",
			last,
			view.muted,
			view.muteBlocker,
		)
		if mute {
			State_setVoiceMuted(&state, true)
			State_setVoiceMuted(&state, false)
			view = buildVoiceBarView(&state)
			testing.expect(
				t,
				state.voice.muted && view.muted && view.muteBlocker == VOICE_UNMUTE_NO_MICROPHONE,
				"expected the mute to stay until there is a microphone",
			)
		}
		devices.inputs = {"Mic"}
		testVoiceDevicesChanged(&state, &devices)
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", mute, "")
		testing.expect(t, testVoiceLastRequest().muted == mute, "expected the server told")
	}
	State_setVoiceMuted(&state, false)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	State_leaveVoice(&state)

	// While the system has yet to name another default the others see no change, neither of a
	// session that goes on with the next one (a headset is pulled out, and the output that was
	// chosen goes with it), nor of one that had none.
	for none in ([]bool{false, true}) {
		devices.audioHeld = false
		devices.inputs = {"Mic", "Webcam"}
		devices.outputs = {"Speakers", "Headset"}
		testVoiceJoinWithDevices(&state, 952, &devices, "", "Headset")
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
		devices.audioHeld = true
		if none {
			devices.inputs = {}
			testVoiceDevicesChanged(&state, &devices)
		}
		requests := voiceControlTestCount
		devices.inputs = {"Webcam"}
		devices.outputs = {"Speakers"}
		testVoiceDevicesChanged(&state, &devices)
		testing.expectf(
			t,
			state.voice.engine != nil &&
			state.voice.engine.microphonePending &&
			ClientVoiceState_showsMuted(&state.voice) == none &&
			voiceControlTestCount == requests,
			"expected the others told nothing meanwhile (without one: %v), got %v",
			none,
			testVoiceLastRequest(),
		)
		testVoiceDefaultMoves(&devices, state.voice.engine, "Webcam")
		testing.expect(t, testVoiceTickLater(&state), "expected the next default")
		note := none ? TEST_VOICE_WEBCAM_FOUND : VOICE_DEVICE_FALLBACK_NOTE
		testVoiceExpectMicrophone(t, &state, &devices, "Webcam", none, note)
		testing.expect(
			t,
			ClientVoiceState_showsMuted(&state.voice) == none &&
			state.voice.mutedTold == none,
			"expected the others told only of a mute",
		)
		State_leaveVoice(&state)
	}

	// Or the next one cannot be opened: then the others are told.
	State_setVoiceMuted(&state, false)
	devices.audioHeld = false
	devices.inputs = {"Mic", "Webcam"}
	devices.outputs = {"Speakers", "Headset"}
	devices.refused = "Webcam"
	testVoiceJoinWithDevices(&state, 952, &devices, "", "Headset")
	devices.audioHeld = true
	devices.inputs = {"Webcam"}
	devices.outputs = {"Speakers"}
	testVoiceDevicesChanged(&state, &devices)
	testing.expect(t, testVoiceLastRequest().kind == .Join, "expected nothing told yet")
	devices.systemDefault = "Webcam"
	_ = testVoiceTickLater(&state)
	last := testVoiceLastRequest()
	testing.expectf(
		t,
		last.kind == .State && last.muted && !state.voice.muted,
		"expected the others told that there is none, got %v",
		last,
	)
}

// "No microphone (listen only)": no microphone is ever opened, whatever comes, goes or is clicked,
// and nobody can be heard by it. Leaving it brings a microphone that is muted.
@(private = "file")
testVoiceListensOnly :: proc(t: ^testing.T, serverID: int, settling: time.Duration) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(serverID)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.settling = settling
	devices.loud = true
	devices.inputs = {"Mic", "Webcam"}
	devices.outputs = {"Speakers", "Headset"}
	State_setVoiceEngineTemplate(
		&state,
		{source = {kind = .Device}, sink = {kind = .Device}, devices = &devices},
	)
	settings := State_voiceSettings(&state)
	settings.listenOnly = true
	settings.mode = .PushToTalk
	State_applyVoiceSettings(&state, settings)
	testing.expect(t, state.config.voice_listen_only == true, "expected the choice kept")

	expectListening :: proc(
		t: ^testing.T,
		state: ^State,
		devices: ^TestVoiceDevices,
		loc := #caller_location,
	) {
		view := buildVoiceBarView(state)
		settings := buildVoiceSettingsView(state)
		testing.expectf(
			t,
			settings.meter == .None && settings.microphoneNote == "",
			"expected Settings to leave it at the choice, got %v, %q",
			settings.meter,
			settings.microphoneNote,
			loc = loc,
		)
		testing.expectf(
			t,
			devices.captureOpens == 0 &&
			devices.defaultAsked == 0 &&
			state.voice.status == .Joined &&
			state.voice.engine != nil &&
			state.voice.engine.captureStream == nil &&
			VoiceEngine_microphoneProblem(state.voice.engine) == VOICE_LISTEN_ONLY_PROBLEM &&
			view.note == VOICE_LISTEN_ONLY_NOTE &&
			view.muted &&
			view.muteBlocker == VOICE_UNMUTE_LISTEN_ONLY &&
			!state.voice.muted &&
			testVoiceLastRequest().muted,
			"expected no microphone touched, got %d opened, %d asked for, %v, %q, muted %v (%q)",
			devices.captureOpens,
			devices.defaultAsked,
			state.voice.status,
			view.note,
			view.muted,
			view.muteBlocker,
			loc = loc,
		)
	}

	testing.expect(t, !State_startVoiceTest(&state), "expected no microphone test")
	testing.expect(t, State_joinVoice(&state, serverID, 2), "expected the join sent")
	last := testVoiceLastRequest()
	testing.expect(t, last.kind == .Join && last.muted, "expected to join as muted")
	testing.expect(t, !State_voicePushToTalkInUse(&state), "expected no key watched")
	requests := voiceControlTestCount
	testApplyVoiceParticipants(&state, serverID, 2, TEST_VOICE_SELF_USER_ID)
	testing.expect(t, voiceControlTestCount == requests, "expected nothing more to tell")
	expectListening(t, &state, &devices)

	// Every other way to a microphone: the list, the loop, the focus, the buttons, the settings.
	for inputs in ([][]string{{"Mic"}, {}, {"Webcam"}, {"Mic", "Webcam"}}) {
		devices.inputs = inputs
		testVoiceDevicesChanged(&state, &devices)
		_ = testVoiceTickLater(&state)
		_ = State_voiceRetryMicrophone(&state)
		expectListening(t, &state, &devices)
	}
	State_setVoiceMuted(&state, false)
	State_setVoicePushToTalk(&state, true)
	settings.outputDevice = "Headset"
	State_applyVoiceSettings(&state, settings)
	testing.expect(t, devices.playbackName == "Headset", "expected the other output")
	// The microphone's name is kept, and means nothing.
	settings.inputDevice = "Mic"
	State_applyVoiceSettings(&state, settings)
	expectListening(t, &state, &devices)
	if state.voice.engine != nil {
		snapshot := testVoiceWaitCaptured(state.voice.engine, 5)
		testing.expectf(
			t,
			snapshot.stats.framesCaptured >= 5 && snapshot.stats.framesSent == 0,
			"expected nothing sent with push-to-talk held, got %v",
			snapshot.stats,
		)
	}
	State_setVoicePushToTalk(&state, false)
	testApplyDisconnected(&state, serverID)
	testApplyConnected(&state, serverID, TEST_VOICE_SELF_USER_ID)
	testApplyVoiceParticipants(&state, serverID, 2, TEST_VOICE_SELF_USER_ID)
	expectListening(t, &state, &devices)

	// A microphone picked in Settings is taken muted, and Unmute works from then on. It is not
	// named any more once the user wants none again.
	settings.mode = .VoiceActivity
	for listenOnly in ([]bool{false, true, false}) {
		settings.listenOnly = listenOnly
		State_applyVoiceSettings(&state, settings)
		found := state.voice.microphone.found
		testing.expectf(t, found == (listenOnly ? "" : "Mic"), "got %q found", found)
	}
	testVoiceExpectMicrophone(
		t,
		&state,
		&devices,
		"Mic",
		true,
		"Microphone found: Mic. You are muted.",
	)
	State_setVoiceMuted(&state, false)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
	testing.expect(t, !testVoiceLastRequest().muted, "expected the server told")
	// The harness's voice-source is for the next join: this session has its microphone.
	state.voice.engineTemplate.source.kind = .None
	testing.expect(t, State_voiceUnmuteBlocker(&state) == "", "expected the engine's source asked")
	state.voice.engineTemplate.source.kind = .Device

	// And back while it is in use: the microphone is closed, and the server knows.
	opens := devices.captureOpens
	settings.listenOnly = true
	State_applyVoiceSettings(&state, settings)
	last = testVoiceLastRequest()
	testing.expect(
		t,
		devices.captureOpens == opens &&
		state.voice.engine != nil &&
		state.voice.engine.captureStream == nil &&
		last.kind == .State &&
		last.muted &&
		buildVoiceBarView(&state).note == VOICE_LISTEN_ONLY_NOTE,
		"expected the microphone given up",
	)
	State_leaveVoice(&state)
	testing.expect(t, State_voiceUnmuteBlocker(&state) == "", "expected the user's mute left alone")
	view := buildVoiceSettingsView(&state)
	testing.expect(t, !view.testEnabled && view.meter == .None, "expected no test offered")
	// The test that runs ends with the choice.
	settings.listenOnly = false
	State_applyVoiceSettings(&state, settings)
	testing.expect(t, State_startVoiceTest(&state), "expected the test to start")
	opens = devices.captureOpens
	settings.listenOnly = true
	State_applyVoiceSettings(&state, settings)
	testing.expect(
		t,
		state.voicePanel.testEngine == nil && devices.captureOpens == opens,
		"expected the test to end",
	)
}

@(test)
testVoiceListenOnlyOpensNoMicrophone :: proc(t: ^testing.T) {
	testVoiceListensOnly(t, 953, 0)
}

@(test)
testVoiceListenOnlyOpensNoMicrophoneOnPipeWire :: proc(t: ^testing.T) {
	testVoiceListensOnly(t, 954, TEST_VOICE_SETTLING)
}

// The choice changes, or the connection goes, before the server has answered the join. Whoever
// joined to listen only, or finds no microphone then, has still not been heard.
@(test)
testVoiceMicrophoneChangesWhileJoining :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(957)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()
	FOUND :: "Microphone found: Mic. You are muted."

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	choose :: proc(state: ^State, listenOnly: bool) {
		settings := State_voiceSettings(state)
		settings.listenOnly = listenOnly
		State_applyVoiceSettings(state, settings)
	}
	reconnect :: proc(state: ^State) {
		testApplyDisconnected(state, 957)
		testApplyConnected(state, 957, TEST_VOICE_SELF_USER_ID)
	}
	answer :: proc(state: ^State) {
		testApplyVoiceParticipants(state, 957, 2, TEST_VOICE_SELF_USER_ID)
	}
	// The user has spoken with it before.
	testVoiceJoinWithDevices(&state, 957, &devices, "", "")
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
	State_leaveVoice(&state)

	// A microphone instead of none: in the join, in the re-join of one that was never answered, and
	// in that of a session.
	for way in 0 ..< 3 {
		choose(&state, true)
		testing.expect(t, State_joinVoice(&state, 957, 2), "expected the join sent")
		if way == 2 {
			answer(&state)
		}
		if way > 0 {
			reconnect(&state)
		}
		last := testVoiceLastRequest()
		testing.expect(t, last.kind == .Join && last.muted, "expected to join as muted")
		choose(&state, false)
		answer(&state)
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, FOUND)
		testing.expectf(
			t,
			state.voice.muted && state.voice.mutedTold && testVoiceLastRequest().muted,
			"%d: expected the others told of no change, got %v",
			way,
			testVoiceLastRequest(),
		)
		State_voiceToggleMuted(&state)
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")
		State_leaveVoice(&state)
	}

	// None instead of a microphone.
	for again in ([]bool{false, true}) {
		testing.expect(t, State_joinVoice(&state, 957, 2), "expected the join sent")
		if again {
			reconnect(&state)
		}
		opens := devices.captureOpens
		testing.expect(t, !testVoiceLastRequest().muted, "expected to join unmuted")
		choose(&state, true)
		answer(&state)
		last := testVoiceLastRequest()
		testing.expectf(
			t,
			devices.captureOpens == opens &&
			last.kind == .State &&
			last.muted &&
			buildVoiceBarView(&state).note == VOICE_LISTEN_ONLY_NOTE,
			"expected no microphone, and the others told, got %v",
			last,
		)
		State_leaveVoice(&state)
		choose(&state, false)
	}

	// The microphone goes with the connection, before the first answer.
	testing.expect(t, State_joinVoice(&state, 957, 2), "expected the join sent")
	devices.inputs = {}
	reconnect(&state)
	answer(&state)
	view := buildVoiceBarView(&state)
	testing.expect(
		t,
		view.muted && view.muteBlocker == VOICE_UNMUTE_NO_MICROPHONE && !state.voice.muted,
		"expected to listen",
	)
	devices.inputs = {"Mic"}
	testVoiceDevicesChanged(&state, &devices)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, FOUND)
}

// The voice bar's button. Without a microphone Unmute tries once to get one, which comes muted.
@(test)
testVoiceUnmuteLooksForAMicrophone :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(958)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	// Another program has it: it is in the list, and no event will tell that it is free.
	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	devices.refused = "Mic"
	testVoiceJoinWithDevices(&state, 958, &devices, "", "")
	engine, opens, requests := state.voice.engine, devices.captureOpens, voiceControlTestCount
	State_voiceToggleMuted(&state)
	view := buildVoiceBarView(&state)
	testing.expectf(
		t,
		devices.captureOpens == opens + 1 &&
		state.voice.engine == engine &&
		voiceControlTestCount == requests &&
		!state.voice.muted &&
		view.muted &&
		view.muteBlocker == VOICE_UNMUTE_NO_MICROPHONE,
		"expected one try and nothing else, got %d, muted %v, %v (%q)",
		devices.captureOpens - opens,
		state.voice.muted,
		view.muted,
		view.muteBlocker,
	)
	devices.refused = ""
	State_voiceToggleMuted(&state)
	testVoiceExpectMicrophone(
		t,
		&state,
		&devices,
		"Mic",
		true,
		"Microphone found: Mic. You are muted.",
	)
	opens = devices.captureOpens
	for muted in ([]bool{false, true, false}) {
		State_voiceToggleMuted(&state)
		testVoiceExpectMicrophone(t, &state, &devices, "Mic", muted, "")
		testing.expect(t, testVoiceLastRequest().muted == muted, "expected the server told")
	}
	testing.expect(t, devices.captureOpens == opens, "expected no try with a microphone")

	// A session that loses it: the first click mutes, the next one looks, and it comes back muted.
	devices.refused = "Mic"
	devices.inputs = {}
	testVoiceDevicesChanged(&state, &devices)
	devices.inputs = {"Mic"}
	testVoiceDevicesChanged(&state, &devices)
	opens = devices.captureOpens
	State_voiceToggleMuted(&state)
	testing.expect(
		t,
		state.voice.muted && devices.captureOpens == opens,
		"expected the first click to mute",
	)
	devices.refused = ""
	State_voiceToggleMuted(&state)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", true, "")
	State_voiceToggleMuted(&state)
	testVoiceExpectMicrophone(t, &state, &devices, "Mic", false, "")

	settings := State_voiceSettings(&state)
	settings.listenOnly = true
	State_applyVoiceSettings(&state, settings)
	opens, requests = devices.captureOpens, voiceControlTestCount
	State_voiceToggleMuted(&state)
	testing.expect(
		t,
		devices.captureOpens == opens &&
		voiceControlTestCount == requests &&
		!state.voice.muted &&
		buildVoiceBarView(&state).muteBlocker == VOICE_UNMUTE_LISTEN_ONLY,
		"expected nothing while the user listens only",
	)
}

// What could not be sent is not told: it goes out with the next change or look.
@(test)
testVoiceMuteThatWasNotSentIsSentAgain :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	state := testVoiceState(959)
	defer State_deinit(&state)
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testVoiceControlRestore)
	testVoiceControlUseStub()

	devices := testVoiceDevices(t)
	devices.inputs = {"Mic"}
	devices.outputs = {"Speakers"}
	testVoiceJoinWithDevices(&state, 959, &devices, "", "")
	voiceControlTestReturnValue = false
	devices.inputs = {}
	testVoiceDevicesChanged(&state, &devices)
	requests := voiceControlTestCount
	last := testVoiceLastRequest()
	testing.expect(
		t,
		last.kind == .State && last.muted && !state.voice.mutedTold,
		"expected a try to tell the server",
	)
	voiceControlTestReturnValue = true
	for _ in 0 ..< 2 {
		_ = State_voiceRetryMicrophone(&state)
		last = testVoiceLastRequest()
		testing.expectf(
			t,
			voiceControlTestCount == requests + 1 &&
			last.kind == .State &&
			last.muted &&
			state.voice.mutedTold,
			"expected the server told once more, got %d, %v",
			voiceControlTestCount - requests,
			last,
		)
	}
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
