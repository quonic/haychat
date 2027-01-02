package client

// The listener's side of a shared screen's sound (#226): what SoundPlayout makes of the frames a
// sharer sent, whom it asks for lost ones and how often, and how the voice engine plays it, on a
// clock of the test's own. Only the last test opens a playback device, SDL's disk driver.

import "../common"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "toneanalysis"
import SDL "vendor:sdl3"

// 440 Hz is on the left alone and 660 Hz on the right alone: each 40 dB above the other side.
soundTestExpectSides :: proc(
	t: ^testing.T,
	left, right: []f32,
	what: string,
	loc := #caller_location,
) {
	SKIP :: SOUND_SAMPLE_RATE / 10
	long := len(left) > SKIP + SOUND_SAMPLE_RATE / 2
	if !testing.expectf(t, long, "%s: too short", what, loc = loc) {
		return
	}
	// The median of blocks that are so short that the steered speed makes no difference.
	level :: proc(samples: []f32, hz: f64) -> f64 {
		BLOCK :: SOUND_SAMPLE_RATE / 20
		levels := make([dynamic]f64, context.temp_allocator)
		for at := 0; at + BLOCK <= len(samples); at += BLOCK {
			window := toneanalysis.hannWindow(samples[at:][:BLOCK])
			power := toneanalysis.goertzelPower(window, SOUND_SAMPLE_RATE, hz)
			// A sine of amplitude a has (a / 4)² there.
			append(&levels, toneanalysis.powerDB(8 * power))
		}
		slice.sort(levels[:])
		return levels[len(levels) / 2]
	}
	sides := [2][]f32{left[SKIP:], right[SKIP:]}
	tones := [2]f64{440, 660}
	for side, index in sides {
		own := level(side, tones[index])
		other := level(side, tones[1 - index])
		expected := toneanalysis.sineRMSDB(f64(SOUND_TONE_AMPLITUDE))
		testing.expectf(
			t,
			abs(own - expected) < 1.5 && own - other >= 40,
			"%s: channel %d has %.0f Hz at %.1f dBFS and %.0f Hz at %.1f",
			what,
			index,
			tones[index],
			own,
			tones[1 - index],
			other,
			loc = loc,
		)
	}
}

// A listener's session, without a network. sendNack counts what would be asked for.
SoundTestListener :: struct {
	session: ^VideoSession,
	nacks:   [dynamic]common.VideoNack,
	sides:   [SOUND_CHANNELS][dynamic]f32,
}

// The hook gets the session only, so this is how it finds the listener. Under
// videoDatagramSendBridgeTestMutex, which SoundTestSharer_init takes.
@(private = "file")
soundTestListener: ^SoundTestListener

@(private = "file")
soundTestNackStub :: proc(session: ^VideoSession, nack: common.VideoNack) -> bool {
	append(&soundTestListener.nacks, nack)
	return true
}

// Takes voiceDeviceTestMutex until the test's end, after SoundTestSharer_init: a test that ends
// SDL's audio would take the converters along.
SoundTestListener_init :: proc(listener: ^SoundTestListener, t: ^testing.T, sealed: bool) {
	testHoldLock(t, &voiceDeviceTestMutex)
	session := new(VideoSession)
	listener.session = session
	session.roomID = SOUND_TEST_ROOM_ID
	session.sound.session = session
	session.sound.sendNack = soundTestNackStub
	session.sound.allocator = context.allocator
	session.encryption.enabled = sealed
	session.encryption.selfUserID = 3
	if sealed {
		key := testVideoVoiceKey(1, 0x11)
		_ = VideoKeyTable_setSpeakerKeys(&session.keys, SOUND_TEST_SHARER_USER_ID, key, {})
	}
	soundTestListener = listener
}

SoundTestListener_deinit :: proc(listener: ^SoundTestListener) {
	SoundPlayout_destroy(&listener.session.sound)
	VideoKeyTable_wipe(&listener.session.keys)
	free(listener.session)
	delete(listener.nacks)
	for side in listener.sides {
		delete(side)
	}
}

SoundTestListener_listen :: proc(
	listener: ^SoundTestListener,
	sharer: ^SoundTestSharer,
	gain: f32 = 1,
) {
	listens := [1]SoundListen {
		{SOUND_TEST_SHARER_USER_ID, sharer.sender.streamSessionID, gain},
	}
	SoundPlayout_setListens(&listener.session.sound, listens[:], sharer.nowNS)
}

// As the relay hands on what the sharer sent.
soundTestRelay :: proc(
	sent: ^SoundTestSent,
	resent := false,
	userID: u32 = SOUND_TEST_SHARER_USER_ID,
) -> common.ServerVideoFragment {
	return {
		roomId = SOUND_TEST_ROOM_ID,
		senderUserId = userID,
		kind = .ScreenSound,
		codec = .Opus,
		flags = sent.flags | (resent ? common.VIDEO_FRAGMENT_FLAG_RESENT : 0),
		frameNumber = sent.number,
		fragmentCount = 1,
		timestamp = sent.stamp,
		payload = sent.payload[:sent.length],
	}
}

// One turn of 10 ms at nowMS: what has come is played into sides.
SoundTestListener_turn :: proc(listener: ^SoundTestListener, nowMS: f64) -> (heard: bool) {
	playout := &listener.session.sound
	SoundPlayout_service(playout, nowMS, {})
	out: [VOICE_SOUND_TURN_SAMPLES * SOUND_CHANNELS]f32
	for &player in playout.buffers.players {
		if player.active && SoundPlayer_pull(&player, playout, nowMS, out[:]) {
			heard = true
			for sample, index in out {
				append(&listener.sides[index % SOUND_CHANNELS], sample)
			}
		}
	}
	return
}

// The first stream's counters after the last turn.
@(private = "file")
SoundTestListener_stats :: proc(listener: ^SoundTestListener) -> SoundPlayStats {
	stats: [SOUND_LISTENS_MAX]SoundPlayStats
	_ = SoundPlayout_stats(&listener.session.sound, &stats)
	return stats[0]
}

// From the sharer's capture to the listener's ears in both kinds of rooms: left stays left, right
// stays right, and no frame is made up.
@(test)
testSoundGoesFromTheSharerToTheListener :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	for sealed in ([2]bool{false, true}) {
		sharer := new(SoundTestSharer)
		defer free(sharer)
		SoundTestSharer_init(sharer, t, sealed, "tone:440:660")
		listener := new(SoundTestListener)
		defer free(listener)
		SoundTestListener_init(listener, t, sealed)
		SoundTestListener_listen(listener, sharer)
		SoundSender_setTarget(sharer.sender, 128, false, false)
		for _ in 0 ..< 200 {
			for &sent in SoundTestSharer_run(sharer, 10) {
				fragment := soundTestRelay(&sent)
				arrivedMS := f64(sent.atNS) / 1e6
				taken := SoundPlayout_push(&listener.session.sound, &fragment, arrivedMS)
				testing.expect(t, taken, "taken")
			}
			_ = SoundTestListener_turn(listener, f64(sharer.nowNS) / 1e6)
		}
		stats := SoundTestListener_stats(listener)
		testing.expect(t, stats.played >= 90, "expected most of 100 frames played")
		testing.expect_value(t, stats.concealed + stats.held + stats.decodeErrors, 0)
		testing.expect_value(t, stats.drops, [SoundDropReason]u64{})
		testing.expect_value(t, len(listener.nacks), 0)
		what := sealed ? "an encrypted room" : "a plain room"
		soundTestExpectSides(t, listener.sides[0][:], listener.sides[1][:], what)
		SoundTestListener_deinit(listener)
		SoundTestSharer_deinit(sharer)
		testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	}
}

// What may not be played is not, and is counted: a frame in the clear in an encrypted room, a
// sealed one elsewhere, one whose number or stamp was changed on the way, one without a key, one
// that is no Opus of 20 ms, and everybody's whom this client does not listen to.
@(test)
testSoundPlayoutRefusesFrames :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	Forged :: enum {
		None,
		Number,
		Stamp,
		Byte,
		SealedFlag,
		NoKey,
		NoOpus,
		OtherUser,
	}
	Case :: struct {
		sharerSealed, listenerSealed: bool,
		forged:                       Forged,
		reason:                       Maybe(SoundDropReason),
	}
	cases := [?]Case {
		{false, true, .None, .NotSealed},
		{true, false, .None, .Sealed},
		{true, true, .Number, .OpenFailed},
		{true, true, .Stamp, .OpenFailed},
		{true, true, .Byte, .OpenFailed},
		{true, true, .SealedFlag, .NotSealed},
		{true, true, .NoKey, .NoKey},
		{false, false, .NoOpus, .BadPacket},
		{false, false, .OtherUser, nil},
	}
	for testCase in cases {
		sharer := new(SoundTestSharer)
		defer free(sharer)
		SoundTestSharer_init(sharer, t, testCase.sharerSealed, "tone:440:660")
		listener := new(SoundTestListener)
		defer free(listener)
		SoundTestListener_init(listener, t, testCase.listenerSealed)
		SoundTestListener_listen(listener, sharer)
		if testCase.forged == .NoKey {
			_ = VideoKeyTable_setSpeakerKeys(
				&listener.session.keys,
				SOUND_TEST_SHARER_USER_ID,
				{},
				{},
			)
		}
		SoundSender_setTarget(sharer.sender, 128, false, false)
		_ = SoundTestListener_turn(listener, f64(sharer.nowNS) / 1e6) // opens the player
		pushed := u64(0)
		for &sent in SoundTestSharer_run(sharer, 200) {
			userID := u32(SOUND_TEST_SHARER_USER_ID)
			#partial switch testCase.forged {
			case .Number:
				sent.number += 1
			case .Stamp:
				sent.stamp += SOUND_FRAME_TICKS
			case .Byte:
				sent.payload[40] ~= 1
			case .SealedFlag:
				sent.flags = 0
			case .NoOpus:
				sent.payload[0] = 0xff
				sent.length = 1
			case .OtherUser:
				userID = 12
			}
			fragment := soundTestRelay(&sent, false, userID)
			SoundPlayout_push(&listener.session.sound, &fragment, f64(sent.atNS) / 1e6)
			pushed += 1
		}
		heard := false
		for turn in 0 ..< 20 {
			nowMS := f64(sharer.nowNS) / 1e6 + f64(turn) * 10
			heard |= SoundTestListener_turn(listener, nowMS)
		}
		stats := SoundTestListener_stats(listener)
		testing.expectf(t, !heard && stats.played == 0, "%v was heard", testCase)
		expected: [SoundDropReason]u64
		if reason, has := testCase.reason.?; has {
			expected[reason] = pushed
		}
		testing.expectf(t, stats.drops == expected, "%v: %v", testCase, stats.drops)
		SoundTestListener_deinit(listener)
		SoundTestSharer_deinit(sharer)
		testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	}
}

// A lost frame is asked for by its number and kind, and the relay's answer plays in its place.
@(test)
testSoundPlayoutAsksForLostFrames :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, true, "tone:440:660")
	defer SoundTestSharer_deinit(sharer)
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, true)
	defer SoundTestListener_deinit(listener)
	SoundTestListener_listen(listener, sharer)
	SoundSender_setTarget(sharer.sender, 128, false, false)
	lost: SoundTestSent
	answerMS := 0.0
	losses, answers := 0, 0
	for _ in 0 ..< 200 {
		for &sent in SoundTestSharer_run(sharer, 10) {
			if sent.number % 20 == 10 {
				lost = sent
				losses += 1
				continue
			}
			fragment := soundTestRelay(&sent)
			SoundPlayout_push(&listener.session.sound, &fragment, f64(sent.atNS) / 1e6)
		}
		nowMS := f64(sharer.nowNS) / 1e6
		if answerMS > 0 && nowMS >= answerMS {
			answerMS = 0
			answers += 1
			fragment := soundTestRelay(&lost, resent = true)
			SoundPlayout_push(&listener.session.sound, &fragment, nowMS)
		}
		asked := len(listener.nacks)
		_ = SoundTestListener_turn(listener, nowMS)
		if len(listener.nacks) > asked {
			nack := listener.nacks[asked]
			testing.expect_value(t, nack.roomId, SOUND_TEST_ROOM_ID)
			testing.expect_value(t, nack.senderUserId, SOUND_TEST_SHARER_USER_ID)
			testing.expect_value(t, nack.kind, common.VideoStreamKind.ScreenSound)
			testing.expect_value(t, nack.entryCount, 1)
			testing.expect_value(t, nack.entries[0].frameNumber, lost.number)
			testing.expect_value(t, nack.entries[0].mask, 1)
			answerMS = nowMS + 20
		}
	}
	stats := SoundTestListener_stats(listener)
	testing.expect_value(t, losses, 5)
	testing.expect_value(t, answers, losses)
	testing.expect_value(t, len(listener.nacks), losses)
	testing.expect_value(t, stats.nacksSent, u64(losses))
	testing.expect_value(t, stats.repaired, u64(losses))
	testing.expect_value(t, stats.concealed + stats.drops[.OpenFailed], 0)
}

// The relay takes 300 requests a second from a client, with a burst as large, and throws the rest
// away. Pictures and sounds together stay under that from both sides of every change, and the
// pictures give nothing up while no sound is listened to.
@(test)
testSoundAndPicturesShareTheRepairs :: proc(t: ^testing.T) {
	testing.expect_value(t, videoNackRate(false), VIDEO_NACK_RATE)
	testing.expect_value(t, videoNackRate(true), VIDEO_NACK_RATE - 60)
	// How long each side asked before the change, and how long after it, in ms.
	befores := [?]int{0, 1, 500, 3000}
	for beforeMS in befores {
		for first in ([2]bool{false, true}) {
			pictures: VideoPacer
			relay: VideoPacer
			playout: SoundPlayout
			playout.allocator = context.allocator
			playout.session = new(VideoSession)
			defer free(playout.session)
			defer SoundPlayout_destroy(&playout)
			listens := [1]SoundListen{{userID = 7, gain = 1}}
			nowNS := i64(1e9)
			listening := first
			asked := [2]int{}
			refused := 0
			if listening {
				SoundPlayout_setListens(&playout, listens[:], nowNS)
			}
			// Both always have something to ask for, in every ms; on and off, over and over.
			CHANGES :: 6
			for change in 0 ..= CHANGES {
				duration := change == 0 ? beforeMS : 700
				for _ in 0 ..< duration {
					nowNS += 1_000_000
					for _ in 0 ..< 400 {
						rate := videoNackRate(SoundPlayout_isListening(&playout))
						if !VideoPacer_take(&pictures, nowNS, rate, 1) {
							break
						}
						asked[0] += 1
						refused += VideoPacer_take(&relay, nowNS, 300, 1) ? 0 : 1
					}
					for listening {
						if !VideoPacer_take(&playout.nackPacer, nowNS, SOUND_NACK_RATE, 1) {
							break
						}
						asked[1] += 1
						refused += VideoPacer_take(&relay, nowNS, 300, 1) ? 0 : 1
					}
				}
				listening = !listening
				SoundPlayout_setListens(&playout, listening ? listens[:] : nil, nowNS)
			}
			testing.expectf(
				t,
				refused == 0 && asked[0] > 0 && asked[1] > 0,
				"after %d ms, listening first %v: the relay refused %d of %v",
				beforeMS,
				first,
				refused,
				asked,
			)
		}
	}
}

// The list decides: a volume changes at once, a sound that leaves it is silent, the next one gets
// its place, and what was still on its way for the first one is not played for the second.
@(test)
testSoundPlayoutFollowsTheList :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	dir := configTestCreateTempDir("haychat_sound_sink")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "heard"})
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, false, "tone:440:660")
	defer SoundTestSharer_deinit(sharer)
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, false)
	defer SoundTestListener_deinit(listener)
	playout := &listener.session.sound
	// Not listened to: nothing is kept.
	SoundSender_setTarget(sharer.sender, 128, false, false)
	for &sent in SoundTestSharer_run(sharer, 50) {
		fragment := soundTestRelay(&sent)
		testing.expect(t, !SoundPlayout_push(playout, &fragment, 0), "nobody listens")
	}
	testing.expect(t, playout.buffers == nil, "expected nothing allocated")
	testing.expect(t, SoundPlayout_setSink(playout, path), "the sink")

	run :: proc(listener: ^SoundTestListener, sharer: ^SoundTestSharer, turns: int) {
		for _ in 0 ..< turns {
			for &sent in SoundTestSharer_run(sharer, 10) {
				fragment := soundTestRelay(&sent)
				SoundPlayout_push(&listener.session.sound, &fragment, f64(sent.atNS) / 1e6)
			}
			_ = SoundTestListener_turn(listener, f64(sharer.nowNS) / 1e6)
		}
	}
	level :: proc(listener: ^SoundTestListener) -> f64 {
		left := listener.sides[0][:]
		return toneanalysis.rmsDB(left[len(left) - SOUND_SAMPLE_RATE / 4:])
	}
	SoundTestListener_listen(listener, sharer)
	run(listener, sharer, 100)
	full := level(listener)
	serial := playout.buffers.players[0].serial
	SoundTestListener_listen(listener, sharer, 0.5)
	run(listener, sharer, 50)
	half := level(listener)
	testing.expectf(t, abs(full - half - 6.02) < 0.2, "%.2f dB, then %.2f", full, half)
	testing.expect_value(t, playout.buffers.players[0].serial, serial)

	// Another run of the same sharer: a new place, and the old run's frames are not for it.
	other := [1]SoundListen{{SOUND_TEST_SHARER_USER_ID, {0 = 0xee}, 1}}
	for &sent in SoundTestSharer_run(sharer, 40) {
		fragment := soundTestRelay(&sent)
		SoundPlayout_push(playout, &fragment, f64(sent.atNS) / 1e6)
	}
	SoundPlayout_setListens(playout, other[:], sharer.nowNS)
	heard := SoundTestListener_turn(listener, f64(sharer.nowNS) / 1e6)
	testing.expect(t, !heard, "the run that is over was heard")
	testing.expect(t, playout.buffers.players[0].serial > serial, "expected another player")

	SoundPlayout_setListens(playout, nil, sharer.nowNS)
	SoundPlayout_rest(playout)
	stats: [SOUND_LISTENS_MAX]SoundPlayStats
	testing.expect_value(t, SoundPlayout_stats(playout, &stats), 0)
	// The file has what was played, left and right in turn.
	samples := voiceTestReadSamples(fmt.tprintf("%s.%d", path, SOUND_TEST_SHARER_USER_ID))
	defer voiceTestFreeSamples(samples)
	played := len(listener.sides[0])
	testing.expectf(
		t,
		len(samples) >= 2 * played && len(samples) <= 2 * (played + 4800),
		"the file has %d samples, and %d were played",
		len(samples),
		2 * played,
	)
}

// Four sounds at once are four players; a fifth in the list does not fit.
@(test)
testSoundPlayoutHasFourPlaces :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, false)
	defer SoundTestListener_deinit(listener)
	playout := &listener.session.sound
	listens: [SOUND_LISTENS_MAX + 1]SoundListen
	for &listen, index in listens {
		listen = {userID = 20 + index, gain = 1}
	}
	SoundPlayout_setListens(playout, listens[:], 1)
	SoundPlayout_service(playout, 1, {})
	stats: [SOUND_LISTENS_MAX]SoundPlayStats
	testing.expect_value(t, SoundPlayout_stats(playout, &stats), SOUND_LISTENS_MAX)
	// The second one leaves, and the others keep their places.
	serials: [SOUND_LISTENS_MAX]u64
	for player, index in playout.buffers.players {
		serials[index] = player.serial
	}
	fewer := [3]SoundListen{listens[0], listens[2], listens[3]}
	SoundPlayout_setListens(playout, fewer[:], 2)
	SoundPlayout_service(playout, 2, {})
	for player, index in playout.buffers.players {
		testing.expect_value(t, player.serial, index == 1 ? 0 : serials[index])
	}
}

// More frames than the ring holds: the newest are left out, and nothing else happens.
@(test)
testSoundPlayoutRingOverflows :: proc(t: ^testing.T) {
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, false)
	defer SoundTestListener_deinit(listener)
	playout := &listener.session.sound
	listens := [1]SoundListen{{userID = 7, gain = 1}}
	SoundPlayout_setListens(playout, listens[:], 1)
	payload := [1]u8{0xfc}
	for number in u32(0) ..< SOUND_INBOUND_CAPACITY + 10 {
		fragment := common.ServerVideoFragment {
			senderUserId = 7,
			kind         = .ScreenSound,
			frameNumber  = number,
			payload      = payload[:],
		}
		testing.expect(t, SoundPlayout_push(playout, &fragment, 0), "listened to")
	}
	testing.expect_value(t, playout.overflow, 10)
	SoundPlayout_service(playout, 1, {})
	testing.expect_value(t, playout.read, SOUND_INBOUND_CAPACITY)
}

// ── In the voice engine ───────────────────────────────────────────

@(private = "file")
SoundTestEngineResult :: struct {
	// What the microphone hears in the last 2 s, which is the echo alone.
	inputDB:  f32,
	snapshot: VoiceEngineSnapshot,
}

// An engine with a silent microphone that hears what is played 120 ms later, and one shared sound.
@(private = "file")
soundTestEngineRun :: proc(
	t: ^testing.T,
	echoCancellation: bool,
	sink: VoiceSinkConfig,
) -> (
	result: SoundTestEngineResult,
) {
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, false, "tone:440:660")
	defer testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	defer SoundTestSharer_deinit(sharer)
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, false)
	defer SoundTestListener_deinit(listener)
	SoundTestListener_listen(listener, sharer)
	SoundSender_setTarget(sharer.sender, 128, false, false)
	engine := VoiceEngine_create(
		{
			source = {kind = .Silence},
			sink = sink,
			unpaced = true,
			echoCancellation = echoCancellation,
			echoSimulation = {delayMS = 120, gain = 0.5},
		},
	)
	defer VoiceEngine_destroy(engine)
	assert(VoiceEngine_open(engine), VoiceEngine_lastError(engine))
	VoiceEngine_bindSound(engine, &listener.session.sound, nil)
	FRAMES :: 8 * 50
	levelSum: f64
	levels := 0
	for frame in 0 ..< FRAMES {
		for &sent in SoundTestSharer_run(sharer, 20) {
			fragment := soundTestRelay(&sent)
			SoundPlayout_push(&listener.session.sound, &fragment, engine.mediaClockMS)
		}
		VoiceEngine_step(engine)
		if frame >= FRAMES - 100 {
			level, _ := VoiceEngine_inputLevel(engine)
			levelSum += math.pow(10, f64(level) / 10)
			levels += 1
		}
	}
	result.inputDB = f32(10 * math.log10(max(levelSum / f64(levels), 1e-20)))
	result.snapshot = VoiceEngine_snapshot(engine)
	VoiceEngine_close(engine)
	return
}

// Whoever listens to a shared sound through loudspeakers sends none of it back: what is played is
// in the echo canceller's reference.
@(test)
testSoundIsInTheEchoReference :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) || !voiceTestWebRTCAPMAvailable(t) {
		return
	}
	off := soundTestEngineRun(t, false, {kind = .Null})
	on := soundTestEngineRun(t, true, {kind = .Null})
	log.infof("the echo of a shared sound: %.1f dBFS, %.1f cancelled", off.inputDB, on.inputDB)
	testing.expectf(t, off.inputDB > -30, "expected the echo heard, got %.1f dBFS", off.inputDB)
	testing.expectf(
		t,
		on.inputDB < off.inputDB - 20,
		"expected 20 dB less echo, got %.1f -> %.1f",
		off.inputDB,
		on.inputDB,
	)
}

// A file sink gets both sides together, beside the voices.
@(test)
testSoundIsInTheFileSink :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	dir := configTestCreateTempDir("haychat_sound_mix")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "out.f32"})
	_ = soundTestEngineRun(t, false, {kind = .File, path = path})
	samples := voiceTestReadSamples(path)
	defer voiceTestFreeSamples(samples)
	tail := samples[len(samples) - 2 * SOUND_SAMPLE_RATE:]
	// Half of each side.
	expected := toneanalysis.sineRMSDB(f64(SOUND_TONE_AMPLITUDE) / 2)
	for hz in ([2]f64{440, 660}) {
		level, _ := toneanalysis.toneLevelDB(tail, SOUND_SAMPLE_RATE, hz)
		testing.expectf(t, abs(level - expected) < 1.5, "%.0f Hz at %.1f dBFS", hz, level)
	}
}

// Once bindSound has returned, the engine touches neither the playout nor the capture, and
// deafening stops the sound here too, whatever the server still sends.
@(test)
testSoundLeavesTheEngine :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, false)
	engine := VoiceEngine_create(
		{source = {kind = .Silence}, sink = {kind = .Null}, unpaced = true},
	)
	defer VoiceEngine_destroy(engine)
	assert(VoiceEngine_open(engine), VoiceEngine_lastError(engine))
	defer VoiceEngine_close(engine)
	playout := &listener.session.sound
	listens := [1]SoundListen{{userID = 7, gain = 1}}
	SoundPlayout_setListens(playout, listens[:], 1)
	capture := new(SoundCapture)
	VoiceEngine_bindSound(engine, playout, capture)
	VoiceEngine_step(engine)
	testing.expect_value(t, playout.publishedCount, 1)
	payload := [1]u8{0xfc}
	fragment := common.ServerVideoFragment {
		senderUserId = 7,
		payload      = payload[:],
	}
	VoiceEngine_setDeafened(engine, true)
	SoundPlayout_push(playout, &fragment, 0)
	VoiceEngine_step(engine)
	testing.expect_value(t, playout.read, 0)
	VoiceEngine_bindSound(engine, nil, nil)
	SoundTestListener_deinit(listener)
	free(capture)
	VoiceEngine_step(engine)
	testing.expect(t, !engine.soundHeld && engine.soundPlayout == nil, "expected nothing bound")
}

// On a playback device each sound has a stream of its own, in stereo, and is in the echo
// canceller's reference. SDL's disk driver stands in for the device and writes what it is given to
// a file, so this one runs in real time, and waits as long as it takes.
@(test)
testSoundPlaysOnADevice :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) || !voiceTestWebRTCAPMAvailable(t) {
		return
	}
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, false, "tone:440:660")
	defer SoundTestSharer_deinit(sharer)
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, false)
	defer SoundTestListener_deinit(listener)
	if SDL.WasInit({.AUDIO}) != {} {
		log.warn("skipping: SDL audio is already initialised in this process")
		return
	}
	dir := configTestCreateTempDir("haychat_sound_disk")
	defer configTestRemovePathIfExists(dir)
	outputPath := configTestJoinPath({dir, "speaker.f32"})
	hints := [?]cstring {
		SDL.HINT_AUDIO_DRIVER,
		SDL.HINT_AUDIO_DISK_OUTPUT_FILE,
		SDL.HINT_AUDIO_DEVICE_STREAM_ROLE,
		SDL.HINT_AUDIO_DEVICE_STREAM_NAME,
		SDL.HINT_AUDIO_DEVICE_RAW_STREAM,
	}
	defer for hint in hints {
		_ = SDL.ResetHint(hint)
	}
	voiceTestUseDiskDriver()
	_ = SDL.SetHint(
		SDL.HINT_AUDIO_DISK_OUTPUT_FILE,
		strings.clone_to_cstring(outputPath, context.temp_allocator),
	)
	SoundTestListener_listen(listener, sharer)
	SoundSender_setTarget(sharer.sender, 128, false, false)
	engine := VoiceEngine_create(
		{source = {kind = .Silence}, sink = {kind = .Device}, echoCancellation = true},
	)
	started := VoiceEngine_start(engine)
	VoiceEngine_bindSound(engine, &listener.session.sound, nil)
	// A second of sound in the reference, however long that takes here.
	active := u64(0)
	begin := time.tick_now()
	startNS := sharer.nowNS
	ratioMost := 0.0
	for started && active < 100 && time.tick_since(begin) < 20 * time.Second {
		time.sleep(5 * time.Millisecond)
		dueNS := startNS + i64(time.tick_since(begin))
		for sharer.nowNS < dueNS {
			for &sent in SoundTestSharer_run(sharer, 5) {
				fragment := soundTestRelay(&sent)
				SoundPlayout_push(&listener.session.sound, &fragment, soundNowMS())
			}
		}
		active = VoiceEngine_snapshot(engine).stats.renderActiveFrames
		if active < 20 {
			ratioMost = max(ratioMost, abs(SoundTestListener_stats(listener).ratio - 1))
		}
	}
	errorText := strings.clone(VoiceEngine_lastError(engine), context.temp_allocator)
	// The engine ends first, as when the user takes another device, and SDL's audio with it. The
	// sound goes on with the next one.
	VoiceEngine_destroy(engine)
	testing.expect(t, SDL.WasInit({.AUDIO}) == {}, "expected the engine to end SDL's audio")
	nowMS := soundNowMS()
	heard := false
	for turn in 0 ..< 5 {
		heard |= SoundTestListener_turn(listener, nowMS + f64(turn) * 10)
	}
	testing.expect(t, heard, "the sound ended with the engine")
	testing.expectf(t, started, "expected the disk driver to open: %s", errorText)
	testing.expectf(t, active >= 100, "%d frames of the reference had sound", active)
	log.infof("the speed was at most %.5f off in the first 200 ms", ratioMost)
	output := voiceTestReadSamples(outputPath)
	defer voiceTestFreeSamples(output)
	// From the first sound on.
	first := 0
	for first < len(output) && output[first] == 0 {
		first += 1
	}
	first -= first % SOUND_CHANNELS
	sides: [SOUND_CHANNELS][dynamic]f32
	defer for side in sides {
		delete(side)
	}
	for sample, index in output[first:] {
		append(&sides[index % SOUND_CHANNELS], sample)
	}
	size := min(len(sides[0]), len(sides[1]), SOUND_SAMPLE_RATE * 4 / 5)
	soundTestExpectSides(t, sides[0][:size], sides[1][:size], "the device")
}

// A computer that plays nothing hands over nothing (gaps:), and the listener hears the sound end
// where it ended, silence of the same length, and the next sound from its first moment on. Whatever
// part of a frame is left at the end, none of it waits for the next sound, and nothing is made up
// after it.
@(test)
testSoundEndsWhereTheComputerFallsQuiet :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	PAUSE_MS :: 1200
	dir := configTestCreateTempDir("haychat_sound_gaps")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "in.f32"})
	samples := make([]f32, 2 * SOUND_SAMPLE_RATE * SOUND_CHANNELS)
	defer delete(samples)
	for toneMS in ([?]int{400, 405, 410, 415}) {
		tone := toneMS * SOUND_SAMPLES_PER_MS
		next := tone + PAUSE_MS * SOUND_SAMPLES_PER_MS
		for &sample, index in samples {
			at := index / SOUND_CHANNELS
			hz := at < tone ? 440.0 : at >= next ? 1500.0 : 0
			sample = 0.5 * f32(math.sin(f64(at) * hz * 2 * math.PI / SOUND_SAMPLE_RATE))
		}
		written := os.write_entire_file(path, slice.to_bytes(samples)) == nil
		testing.expect(t, written, "expected to write the sound")
		sharer := new(SoundTestSharer)
		defer free(sharer)
		SoundTestSharer_init(sharer, t, false, fmt.tprintf("gaps:%s", path))
		listener := new(SoundTestListener)
		defer free(listener)
		SoundTestListener_init(listener, t, false)
		SoundTestListener_listen(listener, sharer)
		SoundSender_setTarget(sharer.sender, 128, false, false)
		heard := make([dynamic]f32, context.temp_allocator)
		for _ in 0 ..< 220 {
			for &sent in SoundTestSharer_run(sharer, 10) {
				fragment := soundTestRelay(&sent)
				_ = SoundPlayout_push(&listener.session.sound, &fragment, f64(sent.atNS) / 1e6)
			}
			before := len(listener.sides[0])
			if SoundTestListener_turn(listener, f64(sharer.nowNS) / 1e6) {
				append(&heard, ..listener.sides[0][before:])
			} else {
				for _ in 0 ..< VOICE_SOUND_TURN_SAMPLES {
					append(&heard, 0)
				}
			}
		}
		// The loudest of each ms: where the first sound begins and ends, and the next one begins.
		first, last, again := -1, -1, -1
		for at := 0; at + SOUND_SAMPLES_PER_MS <= len(heard); at += SOUND_SAMPLES_PER_MS {
			ms := at / SOUND_SAMPLES_PER_MS
			loudest: f32
			for sample in heard[at:][:SOUND_SAMPLES_PER_MS] {
				loudest = max(loudest, abs(sample))
			}
			switch {
			case loudest < 0.05:
			case first < 0:
				first = ms
				last = ms
			case ms - last < PAUSE_MS / 2:
				last = ms
			case again < 0:
				again = ms
			}
		}
		testing.expectf(
			t,
			abs(last + 1 - first - toneMS) <= 2,
			"%d ms of sound were heard for %d",
			last + 1 - first,
			toneMS,
		)
		// The buffer may be a little longer after the pause than before it.
		paused := again - last - 1
		testing.expectf(t, paused >= PAUSE_MS - 2 && paused <= PAUSE_MS + 25, "%d ms apart", paused)
		stats := SoundTestListener_stats(listener)
		testing.expect_value(t, stats.concealed + stats.late + stats.decodeErrors, 0)
		SoundTestListener_deinit(listener)
		SoundTestSharer_deinit(sharer)
		testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	}
}
