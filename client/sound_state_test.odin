package client

// The sound of shared screens in the client's state (#226, sound_state.odin): off until it is
// switched on, then along with each watched screen, and the own one beside the own screen. What the
// server is asked for goes into the stub of video_network_test.odin.

import "../common"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
soundStateTestStream :: proc(
	userID: int,
	kind: common.VideoStreamKind,
	run: u8 = 1,
) -> common.VideoStreamInfo {
	if kind == .ScreenSound {
		return {
			userId = userID,
			kind = kind,
			codec = .Opus,
			streamSessionId = {0 = run, 1 = u8(userID)},
			temporalLayers = 1,
		}
	}
	return {
		userId = userID,
		kind = kind,
		codec = .VP9,
		width = 640,
		height = 360,
		fps = 15,
		streamSessionId = {0 = run, 1 = u8(userID), 2 = 1},
		temporalLayers = 3,
	}
}

// Requests of kind for the sound, in order.
@(private = "file")
soundStateTestRequests :: proc(kind: VideoControlRequestKind) -> []VideoControlRequest {
	sync.mutex_lock(&videoControlTestLock)
	defer sync.mutex_unlock(&videoControlTestLock)
	found := make([dynamic]VideoControlRequest, context.temp_allocator)
	count := min(videoControlTestCount, VIDEO_CONTROL_TEST_CAPACITY)
	for request in videoControlTestRequests[:count] {
		if request.kind == kind && request.streamKind == .ScreenSound {
			append(&found, request)
		}
	}
	return found[:]
}

@(private = "file")
SoundStateTest :: struct {
	t:        ^testing.T,
	state:    State,
	serverID: int,
}

// A client in voice in room 2 of serverID, without threads.
@(private = "file")
SoundStateTest_init :: proc(test: ^SoundStateTest, t: ^testing.T, serverID: int) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	test.t = t
	test.serverID = serverID
	test.state = testVideoUIState(serverID, 2)
	session := test.state.video.session
	session.startNS = time.tick_now()._nsec
	session.sound.session = session
	session.sound.allocator = context.allocator
	settings := common.VIDEO_SETTINGS_DEFAULT
	State_videoSettingsChanged(&test.state, serverID, settings)
}

@(private = "file")
SoundStateTest_deinit :: proc(test: ^SoundStateTest) {
	testVideoUIStateEnd(&test.state)
}

@(private = "file")
expectAsked :: proc(
	test: ^SoundStateTest,
	userID: int,
	want: []common.VideoQuality,
	what: string,
	loc := #caller_location,
) {
	got := testVideoUISubscribes(userID, .ScreenSound)
	same := len(got) == len(want)
	for quality, index in got {
		same &&= quality == want[index]
	}
	testing.expectf(test.t, same, "%s: asked for %v, not %v", what, got, want, loc = loc)
}

@(private = "file")
expectHearing :: proc(
	test: ^SoundStateTest,
	userID: int,
	want: SoundHearing,
	loc := #caller_location,
) {
	got := State_soundHearing(&test.state, test.serverID, 2, userID)
	testing.expect_value(test.t, got, want, loc = loc)
	heard := false
	playout := &test.state.video.session.sound
	for listen in playout.listens[:playout.listenCount] {
		heard |= listen.userID == userID
	}
	testing.expectf(test.t, heard == (want == .Heard), "user %d is in the list", userID, loc = loc)
}

// A client that plays no shared sound (State_soundSetPlayed) asks the server for none, whatever it
// watches. Whoever starts one plays it.
@(test)
testSoundIsNotAskedForAtFirst :: proc(t: ^testing.T) {
	test: SoundStateTest
	SoundStateTest_init(&test, t, 440)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	testing.expect(t, state.video.sound.played, "expected it on from the start")
	State_soundSetPlayed(state, false)
	testVideoUIStreams(
		state,
		440,
		2,
		soundStateTestStream(7, .Screen),
		soundStateTestStream(7, .ScreenSound),
		soundStateTestStream(8, .Screen),
	)
	testing.expect(t, State_videoWatch(state, {440, 2, 7, .Screen}), "expected the screen")
	State_videoTick(state)
	expectAsked(&test, 7, {}, "switched off")
	testing.expect(t, State_soundSharedBy(state, 440, 2, 7), "7 shares sound")
	testing.expect(t, !State_soundSharedBy(state, 440, 2, 8), "8 shares none")
	expectHearing(&test, 7, .NotPlayed)
	expectHearing(&test, 8, .None)
	testing.expect(t, state.video.session.sound.buffers == nil, "expected nothing allocated")

	// Switched on, it comes with the screen that is watched, and goes when it is switched off.
	State_soundSetPlayed(state, true)
	expectAsked(&test, 7, {.Full}, "switched on")
	expectHearing(&test, 7, .Heard)
	State_soundSetPlayed(state, false)
	expectAsked(&test, 7, {.Full, .Off}, "switched off again")
	expectHearing(&test, 7, .NotPlayed)
}

// Deafening, muting it, Stop watching and the end of it stop the forwarding at once. Looking at
// another room does not.
@(test)
testSoundFollowsTheWatchedScreen :: proc(t: ^testing.T) {
	test: SoundStateTest
	SoundStateTest_init(&test, t, 441)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	State_soundSetPlayed(state, true)
	screen := soundStateTestStream(7, .Screen)
	sound := soundStateTestStream(7, .ScreenSound)
	own := soundStateTestStream(TEST_VIDEO_UI_SELF_USER_ID, .ScreenSound)
	testVideoUIStreams(state, 441, 2, screen, sound, own)
	expectAsked(&test, 7, {}, "not watched")
	expectHearing(&test, 7, .NotWatching)
	key := VideoStreamKey{441, 2, 7, .Screen}
	_ = State_videoWatch(state, key)
	expectAsked(&test, 7, {.Full}, "watched")
	expectHearing(&test, 7, .Heard)

	// Looking away: the picture is paused and the sound goes on.
	State_videoSetViewing(state, 441, 3)
	state.video.nowOverrideMS = State_videoNowMS(state) + 10_000
	State_videoTick(state)
	pictures := testVideoUISubscribes(7, .Screen)
	testing.expect_value(t, pictures[len(pictures) - 1], common.VideoQuality.Paused)
	expectAsked(&test, 7, {.Full}, "looking away")
	expectHearing(&test, 7, .Heard)
	State_videoSetViewing(state, 441, 2)

	State_soundSetMuted(state, 441, 7, true)
	expectAsked(&test, 7, {.Full, .Off}, "muted")
	expectHearing(&test, 7, .Muted)
	State_soundSetMuted(state, 441, 7, false)
	expectHearing(&test, 7, .Heard)
	State_setVoiceDeafened(state, true)
	expectAsked(&test, 7, {.Full, .Off, .Full, .Off}, "deafened")
	expectHearing(&test, 7, .Deafened)
	State_setVoiceDeafened(state, false)
	_ = State_videoStopWatching(state, key)
	expectAsked(&test, 7, {.Full, .Off, .Full, .Off, .Full, .Off}, "stopped watching")
	expectHearing(&test, 7, .NotWatching)

	// The sharer stops the sound and starts another run of it: this client asks again, without a
	// word about the run that is over.
	_ = State_videoWatch(state, key)
	before := len(testVideoUISubscribes(7, .ScreenSound))
	testVideoUIStreams(state, 441, 2, screen)
	expectHearing(&test, 7, .None)
	testing.expect_value(t, len(testVideoUISubscribes(7, .ScreenSound)), before)
	again := soundStateTestStream(7, .ScreenSound, run = 2)
	testVideoUIStreams(state, 441, 2, screen, again)
	expectHearing(&test, 7, .Heard)
	// And one that the server lists in place of the other, in one step.
	third := soundStateTestStream(7, .ScreenSound, run = 3)
	testVideoUIStreams(state, 441, 2, screen, third)
	expectHearing(&test, 7, .Heard)
	asked := testVideoUISubscribes(7, .ScreenSound)
	testing.expectf(
		t,
		len(asked) == before + 2 && asked[before] == .Full && asked[before + 1] == .Full,
		"two new runs: %v",
		asked[before:],
	)
	listen := state.video.session.sound.listens[0]
	testing.expect_value(t, listen.streamSessionID, third.streamSessionId)
	// Nothing of it was about this client's own sound.
	expectAsked(&test, TEST_VIDEO_UI_SELF_USER_ID, {}, "the own sound")
}

// Four are heard at once. Who is heard keeps their place, and the fifth gets the next one that is
// free; until then the user is told why it is silent.
@(test)
testSoundOfFourScreensIsHeard :: proc(t: ^testing.T) {
	test: SoundStateTest
	SoundStateTest_init(&test, t, 442)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	State_soundSetPlayed(state, true)
	streams: [dynamic]common.VideoStreamInfo
	defer delete(streams)
	for userID in 11 ..= 15 {
		append(&streams, soundStateTestStream(userID, .ScreenSound))
		append(&streams, soundStateTestStream(userID, .Screen))
	}
	testVideoUIStreams(state, 442, 2, ..streams[:])
	// The last of the list first.
	for userID := 15; userID >= 11; userID -= 1 {
		_ = State_videoWatch(state, {442, 2, userID, .Screen})
	}
	for userID in 12 ..= 15 {
		expectHearing(&test, userID, .Heard)
	}
	expectHearing(&test, 11, .TooMany)
	expectAsked(&test, 11, {}, "the fifth")
	testing.expect(t, strings.contains(soundHearingNote(.TooMany), "Stop watching"), "a sentence")
	testing.expect_value(t, soundHearingNote(.Heard), "")
	_ = State_videoStopWatching(state, {442, 2, 13, .Screen})
	expectHearing(&test, 13, .NotWatching)
	expectHearing(&test, 11, .Heard)
	expectAsked(&test, 11, {.Full}, "the fifth, once there is room")
	for userID in ([3]int{12, 14, 15}) {
		expectHearing(&test, userID, .Heard)
		expectAsked(&test, userID, {.Full}, "who was heard all the time")
	}
}

// A volume is one user's, on one server, and is there at once.
@(test)
testSoundVolumeIsPerUser :: proc(t: ^testing.T) {
	test: SoundStateTest
	SoundStateTest_init(&test, t, 443)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	State_soundSetPlayed(state, true)
	append(
		&state.config.servers,
		Server{id = 444, name = strings.clone("B"), host = strings.clone("b.example"), port = 1},
	)
	testing.expect(t, State_soundSetVolume(state, 443, 7, 0.5), "a volume")
	testing.expect(t, State_soundSetVolume(state, 444, 8, 0.25), "the same user ID elsewhere")
	testing.expect(t, !State_soundSetVolume(state, 445, 8, 0.25), "a server that is not there")
	testVideoUIStreams(
		state,
		443,
		2,
		soundStateTestStream(7, .Screen),
		soundStateTestStream(7, .ScreenSound),
		soundStateTestStream(8, .Screen),
		soundStateTestStream(8, .ScreenSound),
	)
	_ = State_videoWatch(state, {443, 2, 7, .Screen})
	_ = State_videoWatch(state, {443, 2, 8, .Screen})
	playout := &state.video.session.sound
	testing.expect_value(t, playout.listenCount, 2)
	testing.expect_value(t, playout.listens[0].gain, 0.5)
	testing.expect_value(t, playout.listens[1].gain, 1)
	State_soundSetVolume(state, 443, 8, 5)
	testing.expect_value(t, playout.listens[1].gain, VOICE_SPEAKER_GAIN_MAX)
	// A mute keeps the volume, and a user who is as at first takes no room.
	State_soundSetMuted(state, 443, 7, true)
	State_soundSetMuted(state, 443, 7, false)
	volume, muted := State_soundUser(state, 443, 7)
	testing.expect(t, volume == 0.5 && !muted, "expected the volume kept")
	State_soundSetVolume(state, 443, 7, 1)
	server, _ := State_serverConfig(state, 443)
	testing.expect_value(t, len(server.user_voice), 1)
	// The voice's own volume is another thing.
	voice, _ := State_userVoice(state, 443, 8)
	testing.expect_value(t, voice, 1)
	// Nobody was asked for twice for a volume.
	expectAsked(&test, 8, {.Full}, "a volume")
}

@(private = "file")
soundStateTestEvent :: proc(
	test: ^SoundStateTest,
	kind: ClientTransportRuntimeEventKind,
	stream: common.VideoStreamKind,
	reason: string,
) {
	event := ClientTransportRuntimeEvent {
		kind      = kind,
		serverID  = test.serverID,
		roomID    = 2,
		videoKind = stream,
		message   = strings.clone(reason),
	}
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
soundStateTestBitrate :: proc(test: ^SoundStateTest, kbps: int, paused: bool) {
	event := ClientTransportRuntimeEvent {
		kind = .VideoBitrateReceived,
		serverID = test.serverID,
		videoBitrate = {roomId = 2, kind = .ScreenSound, targetKbps = kbps, paused = paused},
	}
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The room's list as the server sends it once it has taken this client's runs of now.
@(private = "file")
soundStateTestListOwn :: proc(test: ^SoundStateTest) {
	state := &test.state
	screen := soundStateTestStream(TEST_VIDEO_UI_SELF_USER_ID, .Screen)
	if sender := state.video.local[.Screen].sender; sender != nil {
		screen.streamSessionId = sender.streamSessionID
	}
	sound := soundStateTestStream(TEST_VIDEO_UI_SELF_USER_ID, .ScreenSound)
	if sender := state.video.local[.ScreenSound].sound; sender != nil {
		sound.streamSessionId = sender.streamSessionID
	}
	testVideoUIStreams(state, test.serverID, 2, screen, sound)
}

// Ticks until the own sound has status; its thread opens the source.
@(private = "file")
soundStateTestWait :: proc(
	test: ^SoundStateTest,
	status: VideoLocalStatus,
	loc := #caller_location,
) {
	begin := time.tick_now()
	local := &test.state.video.local[.ScreenSound]
	for local.status != status && time.tick_since(begin) < 20 * time.Second {
		time.sleep(time.Millisecond)
		State_videoTick(&test.state)
	}
	testing.expect_value(test.t, local.status, status, loc = loc)
}

// The own sound: refused without a screen, started once the server has the screen, announced when
// its source is open, sent when the server has answered, and over with the screen.
@(test)
testSoundBelongsToTheOwnScreen :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	test: SoundStateTest
	SoundStateTest_init(&test, t, 445)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	screen := &state.video.local[.Screen]
	local := &state.video.local[.ScreenSound]
	testing.expect(t, State_soundSetSourceSpec(state, "tone:440:660"), "a spec")
	testing.expect(t, !State_soundSetSourceSpec(state, "music"), "no spec")
	testing.expect(t, !State_soundStart(state), "expected no sound without a screen")
	testing.expect_value(t, state.video.lastError, soundProblemText(.NoScreen))
	testing.expect(t, !State_soundIsShared(state), "nothing is shared")

	// The screen is on its way to the server.
	screen.wanted = true
	screen.status = .Starting
	testing.expect(t, State_soundStart(state), "expected the sound to wait for the screen")
	State_videoTick(state)
	testing.expect_value(t, local.status, VideoLocalStatus.Off)
	testing.expect(t, State_soundIsShared(state), "it is about to be")
	screen.status = .Live
	soundStateTestWait(&test, .Starting)
	starts := soundStateTestRequests(.Start)
	testing.expect_value(t, len(starts), 1)
	testing.expect_value(t, starts[0].streamSessionID, local.sound.streamSessionID)
	testing.expect_value(t, starts[0].temporalLayers, 1)
	testing.expect_value(t, starts[0].width + starts[0].height + starts[0].fps, 0)

	// The server's answer: nobody listens yet, and then somebody does.
	sender := local.sound
	state.video.session.limits = {maxPacketsPerSecond = 400, maxKbps = 1168}
	soundStateTestBitrate(&test, 128, true)
	testing.expect_value(t, local.status, VideoLocalStatus.Live)
	testing.expect(t, sync.atomic_load(&sender.paused), "expected a pause")
	soundStateTestBitrate(&test, 128, false)
	testing.expect(t, !sync.atomic_load(&sender.paused), "expected no pause")
	testing.expect(t, sync.atomic_load(&sender.twice), "the caps have room for the copies")
	testing.expect_value(t, sync.atomic_load(&sender.targetKbps), 128)
	state.video.session.limits.maxKbps = 1167
	soundStateTestBitrate(&test, 128, false)
	testing.expect(t, !sync.atomic_load(&sender.twice), "the caps have no room for the copies")

	// Stop sharing the screen ends its sound first.
	State_videoStop(state, .Screen)
	testing.expect_value(t, len(soundStateTestRequests(.Stop)), 1)
	testing.expect(t, local.sound == nil && !State_soundIsShared(state), "the sound went on")

	// The server ends the screen, which takes the sound along and says why.
	screen.wanted = true
	screen.status = .Live
	screen.sender = new(VideoStreamSender)
	screen.sender.streamSessionID = {0 = 7}
	testing.expect(t, State_soundStart(state), "again")
	soundStateTestWait(&test, .Starting)
	testing.expect(t, local.sound.streamSessionID != starts[0].streamSessionID, "a new run")
	soundStateTestListOwn(&test)
	soundStateTestEvent(&test, .VideoStreamEnded, .Screen, "An admin stopped it")
	testing.expect(t, local.sound == nil && !State_soundIsShared(state), "the sound went on")
	testing.expect_value(t, state.video.lastError, "An admin stopped it")

	// The server ends the sound alone.
	screen.wanted = true
	screen.status = .Live
	testing.expect(t, State_soundStart(state), "once more")
	soundStateTestWait(&test, .Starting)
	soundStateTestListOwn(&test)
	soundStateTestEvent(&test, .VideoStreamEnded, .ScreenSound, "Sound is turned off")
	testing.expect(t, local.sound == nil && !State_soundIsShared(state), "the sound went on")
	testing.expect_value(t, state.video.lastError, "Sound is turned off")
	testing.expect_value(t, screen.status, VideoLocalStatus.Live)
	screen.wanted = false
	screen.status = .Off
}

// The server ends a run while the user stops it and starts another one. Its word comes late then,
// and the new run goes on: the server takes that one, and nobody would send for it. So it is with a
// picture.
@(test)
testVideoEndOfAnEarlierRunComesLate :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	test: SoundStateTest
	SoundStateTest_init(&test, t, 448)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	screen := &state.video.local[.Screen]
	local := &state.video.local[.ScreenSound]
	screen.wanted = true
	screen.status = .Live
	screen.sender = new(VideoStreamSender)
	screen.sender.streamSessionID = {0 = 7}
	_ = State_soundSetSourceSpec(state, "none")
	testing.expect(t, State_soundStart(state), "expected it to open")
	soundStateTestWait(&test, .Starting)
	soundStateTestListOwn(&test)

	State_soundStop(state)
	testing.expect(t, State_soundStart(state), "expected another run")
	soundStateTestWait(&test, .Starting)
	second := local.sound.streamSessionID
	soundStateTestEvent(&test, .VideoStreamEnded, .ScreenSound, "the first run is over")
	testing.expect_value(t, state.video.lastError, "")
	testing.expect(t, local.sound != nil && State_soundIsShared(state), "the second run ended")
	// The server takes it, and ends it later.
	soundStateTestBitrate(&test, 128, false)
	soundStateTestListOwn(&test)
	testing.expect_value(t, local.sound.streamSessionID, second)
	soundStateTestEvent(&test, .VideoStreamEnded, .ScreenSound, "the second run is over")
	testing.expect(t, local.sound == nil && !State_soundIsShared(state), "the sound went on")
	testing.expect_value(t, state.video.lastError, "the second run is over")

	// The same for the screen: the list still has the run before.
	screen.sender.streamSessionID = {0 = 8}
	screen.status = .Starting
	soundStateTestEvent(&test, .VideoStreamEnded, .Screen, "the first screen is over")
	testing.expect(t, screen.sender != nil && screen.wanted, "the second screen ended")
	soundStateTestListOwn(&test)
	soundStateTestEvent(&test, .VideoStreamEnded, .Screen, "the second screen is over")
	testing.expect(t, screen.sender == nil && !screen.wanted, "the screen went on")
	testing.expect_value(t, state.video.lastError, "the second screen is over")
}

// A source that fails ends the sharing of sound alone, at the server too, with a sentence.
@(test)
testSoundEndsWithItsSource :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	test: SoundStateTest
	SoundStateTest_init(&test, t, 446)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	screen := &state.video.local[.Screen]
	local := &state.video.local[.ScreenSound]
	screen.wanted = true
	screen.status = .Live
	_ = State_soundSetSourceSpec(state, "file:/nowhere/at/all.f32")
	testing.expect(t, State_soundStart(state), "expected it to open")
	soundStateTestWait(&test, .Off)
	testing.expect_value(t, state.video.lastError, soundProblemText(.CaptureEnded))
	testing.expect(t, !State_soundIsShared(state), "it is over")
	testing.expect_value(t, len(soundStateTestRequests(.Start)), 0)

	_ = State_soundSetSourceSpec(state, "none")
	testing.expect(t, State_soundStart(state), "expected another source")
	soundStateTestWait(&test, .Starting)
	SoundCapture_fail(&local.sound.capture, .CaptureEnded)
	State_videoTick(state)
	testing.expect_value(t, local.status, VideoLocalStatus.Off)
	testing.expect_value(t, len(soundStateTestRequests(.Stop)), 1)
	testing.expect_value(t, state.video.lastError, soundProblemText(.CaptureEnded))
	testing.expect_value(t, screen.status, VideoLocalStatus.Live)

	// A screen that does not come back after a reconnect takes the wish along.
	testing.expect(t, State_soundStart(state), "expected it again")
	State_videoTick(state)
	State_soundCloseLocal(state)
	local.status = .Off
	screen.wanted = false
	screen.status = .Off
	State_videoTick(state)
	testing.expect(t, !State_soundIsShared(state), "a sound without a screen waits for nothing")
}

// Each reason that sound cannot be shared, in the order the button gives them.
@(test)
testSoundCanStartNamesTheReason :: proc(t: ^testing.T) {
	test: SoundStateTest
	SoundStateTest_init(&test, t, 447)
	defer SoundStateTest_deinit(&test)
	state := &test.state
	expectProblem :: proc(
		test: ^SoundStateTest,
		want: SoundProblem,
		loc := #caller_location,
	) {
		testing.expect_value(test.t, State_soundCanStart(&test.state), want, loc = loc)
		ok, reason := State_videoCanStart(&test.state, .ScreenSound)
		testing.expect_value(test.t, ok, want == .None, loc = loc)
		testing.expect_value(test.t, reason, soundProblemText(want), loc = loc)
	}
	state.video.local[.Screen].wanted = true
	// Without a spec it is the computer's own sound.
	expectProblem(&test, soundSystemProblem())
	_ = State_soundSetSourceSpec(state, "none")
	expectProblem(&test, .None)
	state.video.local[.Screen].wanted = false
	expectProblem(&test, .NoScreen)
	settings := common.VIDEO_SETTINGS_DEFAULT
	settings.screenSoundEnabled = false
	State_videoSettingsChanged(state, 447, settings)
	expectProblem(&test, .ServerOff)
	state.voice.status = .Joining
	expectProblem(&test, .NotInVoice)
	state.voice.status = .Joined
}
