package client

// #345: which frame delay is given back with, and what the listener and the echo canceller then
// hear. When it is given back is in voice_jitter_test.odin.

import "../common"
import "core:fmt"
import "core:log"
import "core:math"
import "core:slice"
import "core:testing"
import "opus"
import "toneanalysis"

// Only a frame near the quietest one and well below the loudest one is background, whatever the
// levels are, and what was long ago is forgotten.
@(test)
testVoiceBackgroundIsWhatIsLeftBetweenWords :: proc(t: ^testing.T) {
	background: VoiceBackground
	VoiceBackground_init(&background)
	testing.expect(t, !VoiceBackground_note(&background, -40), "a first frame is no background")
	for _ in 0 ..< 3 * VOICE_BACKGROUND_BLOCK_FRAMES {
		if VoiceBackground_note(&background, -40) {
			testing.fail_now(t, "steady noise alone is no background")
		}
	}
	testing.expect(t, !VoiceBackground_note(&background, -20), "a word is no background")
	testing.expect(t, VoiceBackground_note(&background, -38), "expected the noise between words")
	testing.expect(t, !VoiceBackground_note(&background, -36), "the end of a word may be louder")
	testing.expect(t, !VoiceBackground_note(&background, -29), "a quiet word is no background")

	// Two blocks later the word is forgotten, and so is a moment of digital silence.
	_ = VoiceBackground_note(&background, VOICE_LEVEL_FLOOR_DB)
	testing.expect(t, !VoiceBackground_note(&background, -40), "expected the silence to count")
	for _ in 0 ..< 2 * VOICE_BACKGROUND_BLOCK_FRAMES {
		_ = VoiceBackground_note(&background, -40)
	}
	testing.expect(t, !VoiceBackground_note(&background, -40), "expected the word forgotten")
	_ = VoiceBackground_note(&background, -20)
	testing.expect(t, VoiceBackground_note(&background, -40), "expected the silence forgotten")
}

// The frame left out hands over to the next one without a step, and what follows is untouched.
@(test)
testVoiceFadeIntoTheNextFrameHasNoStep :: proc(t: ^testing.T) {
	AMPLITUDE :: 0.01
	FRAME :: common.VOICE_FRAME_SAMPLES
	FADE :: VOICE_GIVE_BACK_FADE_SAMPLES
	// 60 Hz hum moves on by 72 degrees in a frame, 125 Hz by half a turn: the worst case.
	for hz in ([]f64{50, 60, 117, 125}) {
		hum: [4 * FRAME]f32
		toneanalysis.writeTone(hum[:], common.VOICE_SAMPLE_RATE, hz, AMPLITUDE)
		played: [3 * FRAME]f32
		copy(played[:], hum[:2 * FRAME])
		copy(played[2 * FRAME:], hum[3 * FRAME:])
		voiceFadeInto(played[FRAME:2 * FRAME], hum[2 * FRAME:3 * FRAME])
		steepest: f32
		for index in 1 ..< len(played) {
			steepest = max(steepest, abs(played[index] - played[index - 1]))
		}
		// The tone's own steepest step, and the fade's over its length.
		limit := f32(AMPLITUDE * (2 * math.PI * hz / common.VOICE_SAMPLE_RATE))
		limit += 2 * AMPLITUDE / FADE
		testing.expectf(t, steepest <= limit, "%.0f Hz: a step of %f over %f", hz, steepest, limit)
		after := played[FRAME + FADE:][:FRAME - FADE]
		next := hum[2 * FRAME + FADE:][:FRAME - FADE]
		testing.expectf(
			t,
			slice.equal(after, next),
			"%.0f Hz: expected the next frame unchanged after the fade",
			hz,
		)
	}
}

// ── Talks through the engine ──────────────────────────────────────

// Somebody's open microphone: tone bursts of 1.5 s for words, and noise alone for 1 s between
// them, encoded as a sender would, and decoded as a listener who lost nothing would.
@(private = "file")
VoiceTestTalk :: struct {
	userID:       u32,
	fixture:      toneanalysis.NoisyTone,
	// Makes the noise quieter by this factor between the words; 0 leaves it as it is. Words of
	// noise show an echo canceller that is out of step; a tone hides it, moved or not.
	pauseGain:    f32,
	// Where in the fixture the talk begins.
	offset:       int,
	// The step at which the path stalls for VOICE_TEST_STALL_FRAMES.
	stallAt:      int,
	frames:       int,
	// Frames whose packet Opus refuses.
	broken:       []int,
	packets:      [][]u8,
	decoded:      []f32,
	packetBuffer: []u8,
	// The frames given back, in order.
	leftOut:      [dynamic]u32,
}

@(private = "file")
VOICE_TEST_STALL_FRAMES :: 5
// The period of the stall, in which the delay was needed, two in which it was not, and time for the
// stalls and the pauses.
@(private = "file")
VOICE_TEST_TALK_FRAMES :: 3 * JITTER_HELD_DECAY_FRAMES + 500

@(private = "file")
VoiceTestTalk_init :: proc(talk: ^VoiceTestTalk) {
	FRAME :: common.VOICE_FRAME_SAMPLES
	source := make([]f32, talk.offset + talk.frames * FRAME)
	defer delete(source)
	toneanalysis.writeNoisyTone(source, common.VOICE_SAMPLE_RATE, talk.fixture)
	for &sample, index in source {
		if talk.pauseGain > 0 &&
		   !toneanalysis.noisyToneBurstAt(talk.fixture, common.VOICE_SAMPLE_RATE, index) {
			sample *= talk.pauseGain
		}
	}
	encoder, _ := opus.createVoiceEncoder(common.VOICE_SAMPLE_RATE, opus.VOICE_ENCODER_SETTINGS)
	defer opus.destroyEncoder(encoder)
	decoder, _ := opus.createDecoder(common.VOICE_SAMPLE_RATE)
	defer opus.destroyDecoder(decoder)
	assert(encoder != nil && decoder != nil, "expected an Opus encoder and decoder")
	talk.packets = make([][]u8, talk.frames)
	talk.decoded = make([]f32, talk.frames * FRAME)
	talk.packetBuffer = make([]u8, talk.frames * common.VOICE_OPUS_MAX_BYTES)
	SIZE :: common.VOICE_OPUS_MAX_BYTES
	for &packet, index in talk.packets {
		packet = talk.packetBuffer[index * SIZE:][:SIZE]
		length := opus.encodeFloat(encoder, source[talk.offset + index * FRAME:][:FRAME], packet)
		assert(length > 0, "expected the frame to encode")
		packet = packet[:length]
		received := packet
		if slice.contains(talk.broken, index) {
			// Two frames of 10 ms of the same size, in one byte.
			packet = packet[:2]
			packet[0], packet[1] = 0xF1, 0
			samples := opus.packetSampleCount(packet, common.VOICE_SAMPLE_RATE)
			assert(samples == FRAME, "expected the packet to claim 20 ms")
			assert(opus.decodeFloat(decoder, packet, talk.decoded[:FRAME]) < 0, "expected no sound")
			received = nil
		}
		count := opus.decodeFloat(decoder, received, talk.decoded[index * FRAME:][:FRAME])
		assert(count == FRAME, "expected the frame to decode")
	}
}

@(private = "file")
VoiceTestTalk_deinit :: proc(talk: ^VoiceTestTalk) {
	delete(talk.packets)
	delete(talk.decoded)
	delete(talk.packetBuffer)
	delete(talk.leftOut)
}

// Whether a word of the talk is in the frame. Opus gives back what it got 312 samples later.
@(private = "file")
VoiceTestTalk_hasWord :: proc(talk: ^VoiceTestTalk, sequence: u32) -> bool {
	OPUS_DELAY :: 312
	start := talk.offset + int(sequence) * common.VOICE_FRAME_SAMPLES - OPUS_DELAY
	for index in start ..< start + common.VOICE_FRAME_SAMPLES {
		if toneanalysis.noisyToneBurstAt(talk.fixture, common.VOICE_SAMPLE_RATE, index) {
			return true
		}
	}
	return false
}

// The frame the listener should hear of a talk when the engine played the sequences in played for
// one step: one, or two when the first was left out.
@(private = "file")
VoiceTestTalk_expected :: proc(talk: ^VoiceTestTalk, played: []u32, out: []f32) {
	FRAME :: common.VOICE_FRAME_SAMPLES
	frame: [FRAME]f32
	copy(frame[:], talk.decoded[int(played[0]) * FRAME:][:FRAME])
	if len(played) == 2 {
		voiceFadeInto(frame[:], talk.decoded[int(played[1]) * FRAME:][:FRAME])
	}
	for &sample, index in out {
		sample += frame[index]
	}
}

@(private = "file")
VoiceTestStep :: struct {
	talks:  []VoiceTestTalk,
	// What the engine decoded in this step for each talk.
	played: [2][dynamic; 2]u32,
}

@(private = "file")
voiceTestNoteStep :: proc(userdata: rawptr, timing: VoiceFrameTiming) {
	step := (^VoiceTestStep)(userdata)
	if !timing.played {
		return
	}
	for talk, index in step.talks {
		if talk.userID == timing.speakerUserID {
			append(&step.played[index], timing.sequence)
		}
	}
}

// Sends the frames of step, late when the path stalls, and runs the engine for 20 ms.
@(private = "file")
voiceTestStepTalks :: proc(engine: ^VoiceEngine, step: ^VoiceTestStep, index: int) {
	for &talk, talkIndex in step.talks {
		clear(&step.played[talkIndex])
		stalled := index - talk.stallAt
		if stalled >= 0 && stalled < VOICE_TEST_STALL_FRAMES {
			continue
		}
		first := stalled == VOICE_TEST_STALL_FRAMES ? talk.stallAt : index
		for sequence in first ..= index {
			_ = VoiceEngine_pushInbound(
				engine,
				talk.userID,
				u32(sequence),
				0,
				talk.packets[sequence],
			)
		}
	}
	VoiceEngine_step(engine)
	for &talk, talkIndex in step.talks {
		if len(step.played[talkIndex]) == 2 {
			append(&talk.leftOut, step.played[talkIndex][0])
		}
	}
}

// What a listener hears of two open microphones: every frame that was sent, in order, but one of
// background of each talk after every period, faded into the next. One person's words fill the
// other's pauses, 20 dB quieter than the other's, so neither what is played nor the other's
// levels can say what is background.
@(test)
testVoiceEngineGivesDelayBackBetweenASpeakersOwnWords :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	FRAME :: common.VOICE_FRAME_SAMPLES
	// Decoders that concealed a frame sound alike again after a while.
	SETTLE_FRAMES :: 150
	talks := [2]VoiceTestTalk {
		{
			userID = 7,
			stallAt = 150,
			frames = VOICE_TEST_TALK_FRAMES,
			fixture = {
				hz = 440,
				amplitude = 0.5,
				noiseRMSDB = -45,
				burstSeconds = 1.5,
				gapSeconds = 1,
				seed = 1,
			},
		},
		{
			userID = 8,
			stallAt = 210,
			frames = VOICE_TEST_TALK_FRAMES,
			offset = common.VOICE_SAMPLE_RATE,
			fixture = {
				hz = 1000,
				amplitude = 0.05,
				noiseRMSDB = -55,
				burstSeconds = 1.5,
				gapSeconds = 1,
				seed = 2,
			},
		},
	}
	defer for &talk in talks {
		VoiceTestTalk_deinit(&talk)
	}
	for &talk in talks {
		VoiceTestTalk_init(&talk)
	}
	dir := configTestCreateTempDir("voice_give_back")
	defer configTestRemovePathIfExists(dir)
	outputPath := configTestJoinPath({dir, "out.f32"})
	step := VoiceTestStep {
		talks = talks[:],
	}
	engine := VoiceEngine_create(
		{
			source = {kind = .Silence},
			sink = {kind = .File, path = outputPath},
			unpaced = true,
			onFrameTiming = voiceTestNoteStep,
			timingUserdata = &step,
		},
	)
	defer VoiceEngine_destroy(engine)
	assert(VoiceEngine_open(engine), VoiceEngine_lastError(engine))
	expected := make([]f32, VOICE_TEST_TALK_FRAMES * FRAME)
	defer delete(expected)
	comparable := make([]bool, VOICE_TEST_TALK_FRAMES)
	defer delete(comparable)
	next: [2]u32
	repairedAt := 0
	for index in 0 ..< VOICE_TEST_TALK_FRAMES {
		voiceTestStepTalks(engine, &step, index)
		for &talk, talkIndex in talks {
			played := step.played[talkIndex][:]
			if len(played) == 0 {
				repairedAt = index
				continue
			}
			for sequence in played {
				if sequence != next[talkIndex] {
					testing.expectf(t, false, "expected %d, got %d", next[talkIndex], sequence)
				}
				next[talkIndex] = sequence + 1
			}
			VoiceTestTalk_expected(&talk, played, expected[index * FRAME:][:FRAME])
		}
		comparable[index] = index - repairedAt > SETTLE_FRAMES
	}
	snapshot := VoiceEngine_snapshot(engine)
	VoiceEngine_close(engine)

	for &talk in talks {
		testing.expectf(
			t,
			len(talk.leftOut) == 2,
			"expected a frame of %d left out in two periods, got %v",
			talk.userID,
			talk.leftOut,
		)
		for sequence in talk.leftOut {
			testing.expectf(
				t,
				!VoiceTestTalk_hasWord(&talk, sequence),
				"frame %d of %d was a word",
				sequence,
				talk.userID,
			)
		}
	}
	stats := snapshot.jitter
	testing.expectf(
		t,
		stats.givenBack == 4 &&
		stats.held == 4 &&
		stats.late + stats.fec + stats.silent + stats.plc == stats.held,
		"expected the 40 ms each stall cost given back and no frame lost, got %v",
		stats,
	)
	output := voiceTestReadSamples(outputPath)
	defer voiceTestFreeSamples(output)
	compared := 0
	worst: f32
	for sample, index in output {
		if comparable[index / FRAME] {
			compared += 1
			worst = max(worst, abs(sample - expected[index]))
		}
	}
	log.infof("worst difference %g in %d s", worst, compared / common.VOICE_SAMPLE_RATE)
	testing.expectf(
		t,
		worst < 0.001 && compared > 100 * common.VOICE_SAMPLE_RATE,
		"expected the talks as sent, with the fades: off by %f in %d samples",
		worst,
		compared,
	)
}

// A packet that Opus refuses is concealed like a lost one, also when it is the one after a frame
// left out: the buffer has moved past it, and the decoder has to keep step with the sender's.
@(test)
testVoiceEngineConcealsAPacketThatOpusRefuses :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	FRAME :: common.VOICE_FRAME_SAMPLES
	FRAMES :: 160
	// In the pause of the second 1.5 to 2.5.
	LEFT_OUT :: 100
	talks := [1]VoiceTestTalk {
		{
			userID = 7,
			// Never: what a decoder conceals depends on what it concealed before.
			stallAt = FRAMES,
			frames = FRAMES,
			broken = {50, LEFT_OUT + 1},
			fixture = {
				hz = 440,
				amplitude = 0.5,
				noiseRMSDB = -45,
				burstSeconds = 1.5,
				gapSeconds = 1,
				seed = 1,
			},
		},
	}
	defer VoiceTestTalk_deinit(&talks[0])
	VoiceTestTalk_init(&talks[0])
	dir := configTestCreateTempDir("voice_refused")
	defer configTestRemovePathIfExists(dir)
	outputPath := configTestJoinPath({dir, "out.f32"})
	step := VoiceTestStep {
		talks = talks[:],
	}
	engine := VoiceEngine_create(
		{
			source = {kind = .Silence},
			sink = {kind = .File, path = outputPath},
			unpaced = true,
			onFrameTiming = voiceTestNoteStep,
			timingUserdata = &step,
		},
	)
	defer VoiceEngine_destroy(engine)
	assert(VoiceEngine_open(engine), VoiceEngine_lastError(engine))
	expected := make([]f32, FRAMES * FRAME)
	defer delete(expected)
	next: u32
	for index in 0 ..< FRAMES {
		if next == LEFT_OUT {
			// As after 50 s on a path that needs a frame less than the one here.
			engine.speakers[0].jitter.targetDepth -= 1
			engine.speakers[0].jitter.delaySpare = true
		}
		voiceTestStepTalks(engine, &step, index)
		played := step.played[0][:]
		if len(played) > 0 {
			next = played[len(played) - 1] + 1
			VoiceTestTalk_expected(&talks[0], played, expected[index * FRAME:][:FRAME])
		}
	}
	snapshot := VoiceEngine_snapshot(engine)
	VoiceEngine_close(engine)
	testing.expectf(
		t,
		slice.equal(talks[0].leftOut[:], []u32{LEFT_OUT}) && snapshot.stats.decodeErrors == 2,
		"expected the frame before the refused one left out: %v, %d decode errors",
		talks[0].leftOut,
		snapshot.stats.decodeErrors,
	)
	output := voiceTestReadSamples(outputPath)
	defer voiceTestFreeSamples(output)
	assert(len(output) == len(expected), "expected a frame for each step")
	worst: f32
	for sample, index in output {
		worst = max(worst, abs(sample - expected[index]))
	}
	log.infof("worst difference %g", worst)
	testing.expectf(t, worst < 0.001, "expected two frames concealed: off by %f", worst)
}

// The echo canceller hears the frame left out and the fade as they are played, so the echo does not
// come back at a splice: neither at the splice nor in the words after it is it louder than in the
// 2.5 s of a pause and a word without one.
@(test)
testVoiceEngineCancelsTheEchoWhereDelayIsGivenBack :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) || !voiceTestWebRTCAPMAvailable(t) {
		return
	}
	// A word and a pause, and how far apart the compared stretches start.
	ROUND_STEPS :: 125
	talks := [1]VoiceTestTalk {
		{
			userID = 7,
			stallAt = 150,
			frames = VOICE_TEST_TALK_FRAMES,
			pauseGain = 0.01,
			fixture = {
				noiseRMSDB = -18,
				burstSeconds = 1.5,
				gapSeconds = 1,
				seed = 1,
			},
		},
	}
	defer VoiceTestTalk_deinit(&talks[0])
	VoiceTestTalk_init(&talks[0])
	step := VoiceTestStep {
		talks = talks[:],
	}
	engine := VoiceEngine_create(
		{
			source = {kind = .Silence},
			sink = {kind = .Null},
			unpaced = true,
			onFrameTiming = voiceTestNoteStep,
			timingUserdata = &step,
			echoCancellation = true,
			echoSimulation = {delayMS = 120, gain = 0.5},
		},
	)
	defer VoiceEngine_destroy(engine)
	assert(VoiceEngine_open(engine), VoiceEngine_lastError(engine))
	// The microphone's level after the canceller.
	levels := make([]f32, VOICE_TEST_TALK_FRAMES)
	defer delete(levels)
	splices: [dynamic; 4]int
	for index in 0 ..< VOICE_TEST_TALK_FRAMES {
		voiceTestStepTalks(engine, &step, index)
		levels[index], _ = VoiceEngine_inputLevel(engine)
		if len(step.played[0]) == 2 {
			append(&splices, index)
		}
	}
	testing.expectf(t, len(splices) == 2, "expected two splices, got %v", splices)
	for splice in splices {
		withDB := slice.max(levels[splice:][:ROUND_STEPS])
		withoutDB := VOICE_LEVEL_FLOOR_DB
		// The rounds before, which begin at the same place of a pause.
		for round in 1 ..= 8 {
			start := splice - round * ROUND_STEPS
			withoutDB = max(withoutDB, slice.max(levels[start:][:ROUND_STEPS]))
		}
		log.infof("echo: at most %.1f dBFS from step %d, %.1f before", withDB, splice, withoutDB)
		testing.expectf(
			t,
			withDB <= withoutDB + 1,
			"the echo came back at step %d: %.1f dBFS, and %.1f before",
			splice,
			withDB,
			withoutDB,
		)
	}
}
