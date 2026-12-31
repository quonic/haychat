package client

import "../common"
import "core:fmt"
import "core:math"
import "core:testing"

// Each test frame's payload starts with its sequence's low byte, so a test can tell which
// frame JitterBuffer_next handed back.
@(private = "file")
jitterPush :: proc(jb: ^JitterBuffer, sequence: u32, flags: u8 = 0, arrivalMS: f64 = -1) -> bool {
	payload := [3]u8{u8(sequence), 0xAA, 0x55}
	arrival := arrivalMS >= 0 ? arrivalMS : f64(sequence) * VOICE_FRAME_MS
	return JitterBuffer_push(jb, sequence, flags, payload[:], arrival)
}

@(private = "file")
jitterExpect :: proc(
	jb: ^JitterBuffer,
	action: JitterAction,
	sequence: u32,
	loc := #caller_location,
) {
	output := JitterBuffer_next(jb)
	assert(
		output.action == action,
		fmt.tprintf(
			"expected %v at %d, got %v at %d",
			action,
			sequence,
			output.action,
			output.sequence,
		),
		loc,
	)
	if action == .Idle {
		return
	}
	assert(
		output.sequence == sequence,
		fmt.tprintf("expected sequence %d, got %d", sequence, output.sequence),
		loc,
	)
	switch action {
	case .Decode:
		assert(
			len(output.data) == 3 && output.data[0] == u8(sequence),
			fmt.tprintf("expected the payload of frame %d, got %v", sequence, output.data),
			loc,
		)
	case .DecodeFEC:
		assert(
			len(output.data) == 3 && output.data[0] == u8(sequence + 1),
			fmt.tprintf("expected FEC from frame %d, got %v", sequence + 1, output.data),
			loc,
		)
	case .Idle, .Silence, .Conceal:
		assert(output.data == nil, "expected no payload for silence or concealment", loc)
	}
}

@(private = "file")
jitterExpectPreroll :: proc(jb: ^JitterBuffer, firstSequence: u32, loc := #caller_location) {
	for offset in 0 ..< u32(jb.targetDepth) {
		jitterExpect(jb, .Silence, firstSequence - u32(jb.targetDepth) + offset, loc)
	}
}

@(test)
testJitterBufferPlaysInOrderFramesAfterPreroll :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	assert(JitterBuffer_next(&jb).action == .Idle, "expected an empty buffer to be idle")
	for sequence in u32(100) ..< 110 {
		assert(
			jitterPush(&jb, sequence),
			fmt.tprintf("expected frame %d to be accepted", sequence),
		)
	}
	assert(jb.targetDepth == JITTER_DEFAULT_DEPTH, "expected the default depth before adapting")
	jitterExpectPreroll(&jb, 100)
	for sequence in u32(100) ..< 110 {
		jitterExpect(&jb, .Decode, sequence)
	}
	// The sender went quiet without an end-of-spurt flag: conceal up to the limit, waiting for
	// frame 110, then play silence until the spurt times out.
	for _ in 0 ..< JITTER_MAX_PLC_RUN {
		jitterExpect(&jb, .Conceal, 110)
	}
	for offset in u32(0) ..< JITTER_SPURT_TIMEOUT_FRAMES - JITTER_MAX_PLC_RUN {
		jitterExpect(&jb, .Silence, 110 + offset)
	}
	jitterExpect(&jb, .Idle, 0)
	assert(!jb.inSpurt, "expected the spurt to time out")
	assert(
		jb.stats.played == 10 && jb.stats.plc == JITTER_MAX_PLC_RUN && jb.stats.spurts == 1,
		fmt.tprintf("unexpected stats %v", jb.stats),
	)
}

@(test)
testJitterBufferReordersFrames :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	for sequence in ([]u32{100, 102, 101, 104, 103}) {
		assert(
			jitterPush(&jb, sequence),
			fmt.tprintf("expected frame %d to be accepted", sequence),
		)
	}
	jitterExpectPreroll(&jb, 100)
	for sequence in u32(100) ..= 104 {
		jitterExpect(&jb, .Decode, sequence)
	}
	assert(jb.stats.fec == 0 && jb.stats.plc == 0, "expected reordering to cost nothing")
}

@(test)
testJitterBufferPlaysAnEarlierFrameThatArrivesDuringPreroll :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	assert(jitterPush(&jb, 100), "expected the first frame to start a spurt")
	// The real first frame of the spurt was overtaken by its successor.
	assert(jitterPush(&jb, 99), "expected an overtaken frame inside the pre-roll to be kept")
	jitterExpect(&jb, .Silence, 97)
	jitterExpect(&jb, .Silence, 98)
	jitterExpect(&jb, .Decode, 99)
	jitterExpect(&jb, .Decode, 100)
}

@(test)
testJitterBufferDropsDuplicates :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	assert(jitterPush(&jb, 100), "expected the first copy to be accepted")
	assert(!jitterPush(&jb, 100), "expected the duplicate to be dropped")
	assert(jitterPush(&jb, 101), "expected the next frame to be accepted")
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .Decode, 101)
	assert(
		jb.stats.duplicates == 1,
		fmt.tprintf("expected 1 duplicate, got %d", jb.stats.duplicates),
	)
}

@(test)
testJitterBufferDropsLateFrames :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	assert(jitterPush(&jb, 100), "expected the first frame to be accepted")
	assert(jitterPush(&jb, 102), "expected frame 102 to be accepted")
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .DecodeFEC, 101)
	// 101 arrives after its slot was played (rebuilt from FEC): too late.
	assert(!jitterPush(&jb, 101), "expected a frame behind the playout position to be late")
	assert(!jitterPush(&jb, 90), "expected an old frame to be late")
	jitterExpect(&jb, .Decode, 102)
	assert(jb.stats.late == 2, fmt.tprintf("expected 2 late frames, got %d", jb.stats.late))
}

@(test)
testJitterBufferRebuildsAGapFromTheNextFrame :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	for sequence in ([]u32{100, 101, 103, 104}) {
		_ = jitterPush(&jb, sequence)
	}
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .Decode, 101)
	jitterExpect(&jb, .DecodeFEC, 102)
	jitterExpect(&jb, .Decode, 103)
	jitterExpect(&jb, .Decode, 104)
	assert(jb.stats.fec == 1 && jb.stats.plc == 0, fmt.tprintf("unexpected stats %v", jb.stats))
}

// One lost frame rebuilt from the next one's FEC is no audible gap; pre-roll is none either.
@(test)
testJitterBufferCountsOnlyUnrepairedFramesAsAGap :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100)
	_ = jitterPush(&jb, 102)
	_ = jitterPush(&jb, 105)
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .DecodeFEC, 101)
	jitterExpect(&jb, .Decode, 102)
	assert(jb.stats.maxGapRun == 0, "expected neither pre-roll nor FEC to count as a gap")
	jitterExpect(&jb, .Conceal, 103)
	jitterExpect(&jb, .DecodeFEC, 104)
	jitterExpect(&jb, .Decode, 105)
	assert(
		jb.stats.maxGapRun == 1,
		fmt.tprintf("expected a gap run of 1, got %d", jb.stats.maxGapRun),
	)
}

@(test)
testJitterBufferConcealsAGapWithoutANextFrame :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	for sequence in ([]u32{100, 101, 105}) {
		_ = jitterPush(&jb, sequence)
	}
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .Decode, 101)
	jitterExpect(&jb, .Conceal, 102)
	jitterExpect(&jb, .Conceal, 103)
	jitterExpect(&jb, .DecodeFEC, 104)
	jitterExpect(&jb, .Decode, 105)
	assert(jb.stats.plc == 2 && jb.stats.fec == 1, fmt.tprintf("unexpected stats %v", jb.stats))
}

// A frame that is only late is not lost: one concealment later it still plays, and so does every
// frame after it that is as late. A frame that a newer one has overtaken is not waited for.
@(test)
testJitterBufferKeepsThePlaceOfALateFrame :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100)
	assert(JitterBuffer_waiting(&jb), "expected the pre-roll to wait for its frames")
	jitterExpectPreroll(&jb, 100)
	assert(!JitterBuffer_waiting(&jb), "expected frame 100 to be there")
	jitterExpect(&jb, .Decode, 100)
	assert(JitterBuffer_waiting(&jb), "expected to wait for frame 101")
	jitterExpect(&jb, .Conceal, 101)
	for sequence in u32(101) ..< 110 {
		assert(jitterPush(&jb, sequence), "expected a frame of the slower path in time")
		jitterExpect(&jb, .Decode, sequence)
	}
	assert(
		jb.stats.held == 1 && jb.stats.plc == 1 && jb.stats.late == 0 && jb.stats.maxGapRun == 1,
		fmt.tprintf("expected one concealed frame and none lost, got %v", jb.stats),
	)
	_ = jitterPush(&jb, 112)
	jitterExpect(&jb, .Conceal, 110)
	jitterExpect(&jb, .DecodeFEC, 111)
	jitterExpect(&jb, .Decode, 112)
	assert(jb.stats.held == 1, "expected no waiting for a frame that a newer one overtook")
}

// Waiting adds delay, so a spurt has a budget for it. Later spurts start at their own depth, and
// a long one may wait again after a while, because clocks drift.
@(test)
testJitterBufferLimitsTheDelayOfLateFrames :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	// playOneLate conceals once before sequence arrives.
	playOneLate :: proc(jb: ^JitterBuffer, sequence: u32, loc := #caller_location) {
		jitterExpect(jb, .Conceal, sequence, loc)
		assert(jitterPush(jb, sequence), "expected the late frame to be accepted", loc)
		jitterExpect(jb, .Decode, sequence, loc)
	}
	start :: proc(jb: ^JitterBuffer, sequence: u32) -> (next: u32) {
		_ = jitterPush(jb, sequence)
		jitterExpectPreroll(jb, sequence)
		jitterExpect(jb, .Decode, sequence)
		next = sequence + 1
		for _ in 0 ..< JITTER_MAX_HELD_FRAMES {
			playOneLate(jb, next)
			next += 1
		}
		return next
	}
	next := start(&jb, 100)
	jitterExpect(&jb, .Conceal, next)
	assert(!jitterPush(&jb, next), "expected no more waiting in this spurt")
	assert(jb.stats.held == JITTER_MAX_HELD_FRAMES && jb.stats.late == 1, "one frame lost")

	for _ in 0 ..< JITTER_HELD_DECAY_FRAMES {
		next += 1
		_ = jitterPush(&jb, next)
		jitterExpect(&jb, .Decode, next)
	}
	playOneLate(&jb, next + 1)
	jitterExpect(&jb, .Conceal, next + 2)
	assert(!jitterPush(&jb, next + 2), "expected one more frame of waiting, not two")

	_ = jitterPush(&jb, next + 3, common.VOICE_FRAME_FLAG_END_OF_SPURT)
	jitterExpect(&jb, .Decode, next + 3)
	_ = start(&jb, next + 100)
}

// A model of a sink and the path to it, for voiceTestPlayPath. bufferSamples 0 is a file sink,
// which takes a frame every 20 ms. A device sink takes a buffer at a time from the speaker's SDL
// stream, and the voice thread fills that every 5 ms by voiceDeviceTakesFrame. phase is where the
// device's clock stands at the start, in tenths of its buffer.
@(private = "file")
VoiceTestPath :: struct {
	name:             string,
	bufferSamples:    int,
	phase:            int,
	frames:           int,
	// How much later than on a steady path a frame sent at sentMS arrives.
	laterMS:          proc(sequence: int, sentMS: f64) -> f64,
	// Parts per million by which the sender's clock runs faster than the listener's.
	fasterPPM:        f64,
	// Give delay back, as the engine does in the half second of background every 3 s.
	givesBack:        bool,
}

@(private = "file")
VoiceTestPlayed :: struct {
	stats:           JitterStats,
	underruns:       int,
	// From sending to playing, without the device's own buffer: the mean of the first 500 frames,
	// of the last 500, and the largest.
	firstMS, lastMS: f64,
	largestMS:       f64,
	// The fewest frames played between two that gave delay back.
	closestGiven:    int,
}

@(private = "file")
voiceTestPlayPath :: proc(path: VoiceTestPath) -> (result: VoiceTestPlayed) {
	TICK_MS :: 5.0
	MEAN_FRAMES :: 500
	sentAt :: proc(path: VoiceTestPath, sequence: int) -> f64 {
		return f64(sequence) * VOICE_FRAME_MS * (1 - path.fasterPPM / 1e6)
	}
	arrivesAt :: proc(path: VoiceTestPath, sequence: int, lastMS: f64) -> f64 {
		sent := sentAt(path, sequence)
		later := path.laterMS == nil ? 0 : path.laterMS(sequence, sent)
		return max(sent + later, lastMS)
	}
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	isFile := path.bufferSamples == 0
	needed := path.bufferSamples + VOICE_PLAYBACK_MARGIN_SAMPLES
	target := max(VOICE_PLAYBACK_TARGET_FRAMES * common.VOICE_FRAME_SAMPLES, needed)
	sinkMS := isFile ? 0 : f64(needed) / VOICE_SAMPLES_PER_MS
	bufferMS := isFile ? VOICE_FRAME_MS : f64(path.bufferSamples) / VOICE_SAMPLES_PER_MS
	pullAt := bufferMS * f64(path.phase) / 10
	queued, sequence, played, givenAt: int
	result.closestGiven = max(int)
	arrival := arrivesAt(path, 0, 0)
	for now := 0.0; now < f64(path.frames) * VOICE_FRAME_MS; now += TICK_MS {
		takes := 0
		for ; pullAt <= now; pullAt += bufferMS {
			takes += 1
			if !isFile {
				result.underruns += int(jb.inSpurt && queued < path.bufferSamples)
				queued = max(queued - path.bufferSamples, 0)
			}
		}
		for arrival <= now {
			_ = jitterPush(&jb, u32(sequence), arrivalMS = arrival)
			sequence += 1
			arrival = arrivesAt(path, sequence, arrival)
		}
		for isFile ? takes > 0 : voiceDeviceTakesFrame(&jb, queued, needed, target) {
			takes -= 1
			playsAtMS := now + f64(queued) / VOICE_SAMPLES_PER_MS
			output := JitterBuffer_next(&jb, playsAtMS, sinkMS)
			if output.action == .Idle {
				break
			}
			if output.action == .Decode {
				played += 1
				if path.givesBack && output.sequence % 150 < 25 && JitterBuffer_canGiveBack(&jb) {
					output = JitterBuffer_giveBack(&jb, playsAtMS, sinkMS)
					assert(output.action == .Decode, "expected the next frame")
					if givenAt > 0 {
						result.closestGiven = min(result.closestGiven, played - givenAt)
					}
					givenAt = played
					played += 1
				}
				delay := playsAtMS - sentAt(path, int(output.sequence))
				result.largestMS = max(result.largestMS, delay)
				if played <= MEAN_FRAMES {
					result.firstMS += delay / MEAN_FRAMES
				}
				// Near enough a mean of the last MEAN_FRAMES.
				result.lastMS += (delay - result.lastMS) / min(f64(played), MEAN_FRAMES / 5)
			}
			if !isFile {
				queued += common.VOICE_FRAME_SAMPLES
			}
		}
	}
	result.stats = jb.stats
	return
}

// Frames of the talk that were not played as sent; one that was only waited for is not missing.
@(private = "file")
voiceTestMissing :: proc(stats: JitterStats) -> u64 {
	return stats.late + stats.fec + stats.silent + stats.plc - stats.held
}

// The path becomes slower for good while a spurt is running, for every position of the device's
// clock. No frame may be lost, and the delay may only grow by what the path did; a device that
// takes 43 ms at once needs up to two frames more than the spurt's pre-roll from the start.
@(test)
testVoiceDevicePlayoutLosesNoLateFrame :: proc(t: ^testing.T) {
	FRAMES :: 300
	DeviceBuffer :: struct {
		samples, heldAtStart: int,
	}
	Later :: struct {
		ms:    f64,
		later: proc(sequence: int, sentMS: f64) -> f64,
	}
	for buffer in ([]DeviceBuffer{{480, 0}, {1024, 0}, {2048, 2}}) {
		for path in ([]Later {
				{0, nil},
				{15, proc(sequence: int, _: f64) -> f64 {return sequence >= FRAMES / 2 ? 15 : 0}},
				{40, proc(sequence: int, _: f64) -> f64 {return sequence >= FRAMES / 2 ? 40 : 0}},
				{60, proc(sequence: int, _: f64) -> f64 {return sequence >= FRAMES / 2 ? 60 : 0}},
			}) {
			for phase in 0 ..< 10 {
				result := voiceTestPlayPath(
					{
						bufferSamples = buffer.samples,
						phase = phase,
						frames = FRAMES,
						laterMS = path.later,
					},
				)
				testing.expectf(
					t,
					voiceTestMissing(result.stats) == 0 &&
					result.underruns == 0 &&
					int(result.stats.held) <= int(path.ms / VOICE_FRAME_MS) + buffer.heldAtStart,
					"device buffer %d, phase %d, %.0f ms later: %d underruns, %v",
					buffer.samples,
					phase,
					path.ms,
					result.underruns,
					result.stats,
				)
			}
		}
	}
}

// One stall of 100 ms after 30 s, and what a path does that stalls again and again.
@(private = "file")
voiceTestStall :: proc(sentMS, everyMS: f64) -> f64 {
	STALL_MS :: 100.0
	since := everyMS > 0 ? math.mod(sentMS, everyMS) : sentMS
	since -= everyMS > 0 ? everyMS / 2 : 30_000
	return since >= 0 && since < STALL_MS ? STALL_MS - since : 0
}

// 20 ms slower every minute for 10 minutes, then as fast as at the start.
@(private = "file")
voiceTestSlowerForTenMinutes :: proc(_: int, sentMS: f64) -> f64 {
	minutes := sentMS / 60_000
	return minutes < 10 ? 20 * minutes : 0
}

// #345: a talk of 20 minutes without a pause gives back the delay it does not need any more, one
// frame for each period, and only that: a path that is steady or stalls often keeps its delay, and
// nothing given back costs a frame of the talk.
@(test)
testJitterBufferGivesDelayBackInALongTalk :: proc(t: ^testing.T) {
	Case :: struct {
		using path: VoiceTestPath,
		// What the listener keeps of the delay above the start's, and the frames given back.
		keepsMS:    f64,
		given:      [2]int,
	}
	// 1024 samples are SDL's default, and 4096 a slow Bluetooth device's.
	for bufferSamples in ([]int{0, 480, 1024, 2048, 4096}) {
		for testCase in ([]Case {
				{path = {name = "steady"}, keepsMS = 1},
				{
					path = {
						name = "30 ms of jitter",
						laterMS = proc(sequence: int, _: f64) -> f64 {
							return f64(sequence * 7 % 31)
						},
					},
					keepsMS = 25,
				},
				{
					path = {
						name = "one stall",
						laterMS = proc(_: int, sentMS: f64) -> f64 {
							return voiceTestStall(sentMS, 0)
						},
					},
					keepsMS = 25,
					given = {0, 4},
				},
				{
					path = {
						name = "a stall every 40 s",
						laterMS = proc(_: int, sentMS: f64) -> f64 {
							return voiceTestStall(sentMS, 40_000)
						},
					},
					keepsMS = 105,
				},
				{
					path = {
						name = "a stall every 2 min",
						laterMS = proc(_: int, sentMS: f64) -> f64 {
							return voiceTestStall(sentMS, 120_000)
						},
					},
					keepsMS = 105,
					given = {4, 10},
				},
				{
					path = {name = "slower, then not", laterMS = voiceTestSlowerForTenMinutes},
					keepsMS = 25,
					given = {7, 10},
				},
				{
					path = {name = "the sender's clock is fast", fasterPPM = 200},
					keepsMS = 45,
					given = {9, 12},
				},
			}) {
			path := testCase.path
			path.bufferSamples = bufferSamples
			path.phase = 3
			path.frames = 20 * 60 * 50
			before := voiceTestPlayPath(path)
			path.givesBack = true
			result := voiceTestPlayPath(path)
			givenBack := int(result.stats.givenBack)
			extraHeld := int(result.stats.held) - int(before.stats.held)
			testing.expectf(
				t,
				result.lastMS <= result.firstMS + testCase.keepsMS &&
				givenBack >= testCase.given[0] &&
				givenBack <= testCase.given[1] &&
				extraHeld <= givenBack &&
				result.closestGiven >= jitterPeriodFrames &&
				result.underruns == before.underruns &&
				voiceTestMissing(result.stats) == voiceTestMissing(before.stats),
				"buffer %d, %s: delay %.0f ms at the start, %.0f at the end (%.0f without), %v " +
				"and before %v",
				bufferSamples,
				path.name,
				result.firstMS,
				result.lastMS,
				before.lastMS,
				result,
				before.stats,
			)
		}
	}
}

// An open microphone, for the rules that decide whether its delay is needed: every frame is played
// JITTER_TALK_WAIT_MS after it was sent, or later when the buffer waited, and earlier when it gave
// delay back.
@(private = "file")
JITTER_TALK_WAIT_MS :: 160

@(private = "file")
JitterTestTalk :: struct {
	jb:       JitterBuffer,
	// How much later than on a steady path a frame arrives; negative: never.
	laterMS:  proc(sequence: u32) -> f64,
	nowMS:    f64,
}

@(private = "file")
JitterTestTalk_init :: proc(talk: ^JitterTestTalk) {
	JitterBuffer_init(&talk.jb)
	// The buffer's own pre-roll is the rest.
	talk.nowMS = -VOICE_FRAME_MS
	for talk.nowMS < JITTER_TALK_WAIT_MS - (JITTER_DEFAULT_DEPTH + 1) * VOICE_FRAME_MS {
		JitterTestTalk_receive(talk)
	}
}

// Receives what arrives in the next 20 ms.
@(private = "file")
JitterTestTalk_receive :: proc(talk: ^JitterTestTalk) {
	LATEST_FRAMES :: 20
	before := talk.nowMS
	talk.nowMS += VOICE_FRAME_MS
	newest := int(talk.nowMS / VOICE_FRAME_MS)
	for sequence in max(newest - LATEST_FRAMES, 0) ..= newest {
		later := talk.laterMS(u32(sequence))
		arrival := f64(sequence) * VOICE_FRAME_MS + later
		if later >= 0 && arrival > before && arrival <= talk.nowMS {
			_ = jitterPush(&talk.jb, u32(sequence), arrivalMS = arrival)
		}
	}
}

@(private = "file")
JitterTestTalk_next :: proc(talk: ^JitterTestTalk) -> JitterOutput {
	JitterTestTalk_receive(talk)
	return JitterBuffer_next(&talk.jb, talk.nowMS)
}

// What was measured before a frame of delay went says nothing about the next one: here the frames
// that come late have 5 ms more than they need after the first, and would be 15 ms short after a
// second. The background comes late, so the period that measured the first is nearly over.
@(test)
testJitterBufferMeasuresAPeriodAfterEachFrameGivenBack :: proc(t: ^testing.T) {
	// Every 100th frame is late, among them the one left out.
	BACKGROUND_FROM :: 2 * JITTER_HELD_DECAY_FRAMES - 100
	NEEDED_MS :: JITTER_DEFAULT_DEPTH * VOICE_FRAME_MS
	talk := JitterTestTalk {
		laterMS = proc(sequence: u32) -> f64 {
			return sequence > 0 && sequence % 100 == 0 ? 75 : 0
		},
	}
	JitterTestTalk_init(&talk)
	given: [dynamic; 8]u32
	shortest := f64(JITTER_TALK_WAIT_MS)
	for sequence := u32(0); sequence < 5 * JITTER_HELD_DECAY_FRAMES; {
		output := JitterTestTalk_next(&talk)
		if output.action != .Decode {
			continue
		}
		if output.sequence >= BACKGROUND_FROM && JitterBuffer_canGiveBack(&talk.jb) {
			append(&given, output.sequence)
			output = JitterBuffer_giveBack(&talk.jb, talk.nowMS, 0)
		}
		sequence = output.sequence
		shortest = min(shortest, talk.nowMS - output.arrivalMS)
	}
	testing.expectf(
		t,
		len(given) == 1 && given[0] == BACKGROUND_FROM && shortest >= NEEDED_MS,
		"expected only frame %d given back, and no frame with less than %.0f ms: %v, %.0f ms",
		BACKGROUND_FROM,
		NEEDED_MS,
		given,
		shortest,
	)
}

// Delay that was just needed, or just added, is not given back before a whole period without that.
@(test)
testJitterBufferKeepsDelayForAPeriodAfterItWasNeeded :: proc(t: ^testing.T) {
	PERIOD :: JITTER_HELD_DECAY_FRAMES
	Case :: struct {
		name:     string,
		// The first frame that did not come in time.
		needed:   u32,
		laterMS:  proc(sequence: u32) -> f64,
		late:     u64,
		held:     u64,
	}
	for testCase in ([]Case {
			{
				name = "a frame too late, before there is delay to spare",
				needed = 1000,
				laterMS = proc(sequence: u32) -> f64 {return sequence == 1000 ? 210 : 0},
				late = 1,
			},
			{
				name = "a frame too late, with delay to spare",
				needed = PERIOD + 500,
				laterMS = proc(sequence: u32) -> f64 {return sequence == PERIOD + 500 ? 210 : 0},
				late = 1,
			},
			{
				// More than the buffer holds, so it waits twice for them.
				name = "ten lost frames, with delay to spare",
				needed = PERIOD + 500,
				laterMS = proc(sequence: u32) -> f64 {
					return sequence >= PERIOD + 500 && sequence < PERIOD + 510 ? -1 : 0
				},
				held = 2,
			},
		}) {
		talk := JitterTestTalk {
			laterMS = testCase.laterMS,
		}
		JitterTestTalk_init(&talk)
		sparedBefore, sparedSoon, sparedAfter := false, false, false
		for sequence := u32(0); sequence < 4 * PERIOD; {
			output := JitterTestTalk_next(&talk)
			if output.action != .Decode {
				continue
			}
			sequence = output.sequence
			spare := JitterBuffer_canGiveBack(&talk.jb)
			// A frame that comes too late does so some frames after its place.
			switch {
			case sequence < testCase.needed:
				sparedBefore |= spare
			case sequence >= testCase.needed + 10 && sequence < testCase.needed + PERIOD:
				sparedSoon |= spare
			case sequence >= testCase.needed + PERIOD:
				sparedAfter |= spare
			}
		}
		stats := talk.jb.stats
		testing.expectf(
			t,
			sparedBefore == (testCase.needed > PERIOD) &&
			!sparedSoon &&
			sparedAfter &&
			stats.late == testCase.late &&
			stats.held == testCase.held,
			"%s: to spare before %v, within a period %v, after it %v, %v",
			testCase.name,
			sparedBefore,
			sparedSoon,
			sparedAfter,
			stats,
		)
	}
}

// A frame can only be left out when the one it fades into is there: not before a gap, and not at
// the end of a spurt.
@(test)
testJitterBufferGivesNoDelayBackWithoutTheNextFrame :: proc(t: ^testing.T) {
	for endsSpurt in ([2]bool{false, true}) {
		jb := JitterBuffer{}
		JitterBuffer_init(&jb)
		// Every frame waits for 200 ms, three times what it needs.
		last := u32(2 * JITTER_HELD_DECAY_FRAMES)
		for sequence in 0 ..= last {
			if sequence >= 10 {
				_ = JitterBuffer_next(&jb, f64(sequence) * VOICE_FRAME_MS)
			}
			flags := endsSpurt && sequence == last ? common.VOICE_FRAME_FLAG_END_OF_SPURT : 0
			assert(jitterPush(&jb, sequence, flags), "expected every frame to be taken")
		}
		assert(jb.delaySpare, "expected delay to spare after a long talk")
		output := JitterOutput{}
		for now := f64(last + 1) * VOICE_FRAME_MS; output.sequence != last; now += VOICE_FRAME_MS {
			assert(
				output.action != .Decode || JitterBuffer_canGiveBack(&jb),
				fmt.tprintf("expected frame %d to be one that may go", output.sequence),
			)
			output = JitterBuffer_next(&jb, now)
		}
		assert(output.action == .Decode, "expected the last frame to be decoded")
		assert(
			!JitterBuffer_canGiveBack(&jb),
			fmt.tprintf("nothing follows frame %d (end of spurt %v)", last, endsSpurt),
		)
	}
}

@(test)
testJitterBufferLimitsConcealmentInsideASpurt :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100)
	_ = jitterPush(&jb, 109)
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	for sequence in u32(101) ..< 101 + JITTER_MAX_PLC_RUN {
		jitterExpect(&jb, .Conceal, sequence)
	}
	for sequence in u32(101 + JITTER_MAX_PLC_RUN) ..< 108 {
		jitterExpect(&jb, .Silence, sequence)
	}
	jitterExpect(&jb, .DecodeFEC, 108)
	jitterExpect(&jb, .Decode, 109)
	assert(jb.stats.silent == 2, fmt.tprintf("expected 2 silent frames, got %d", jb.stats.silent))
	// Five concealed and two silent frames in a row; the FEC-rebuilt one ends the run.
	assert(
		jb.stats.maxGapRun == 7,
		fmt.tprintf("expected a gap run of 7, got %d", jb.stats.maxGapRun),
	)
}

@(test)
testJitterBufferEndsAndRestartsSpurts :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100)
	_ = jitterPush(&jb, 101, common.VOICE_FRAME_FLAG_END_OF_SPURT)
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .Decode, 101)
	assert(!jb.inSpurt, "expected END_OF_SPURT to end the spurt")
	jitterExpect(&jb, .Idle, 0)
	jitterExpect(&jb, .Idle, 0)
	assert(!jitterPush(&jb, 99), "expected a straggler from the ended spurt to be late")
	// The sender's clock kept counting through the silence.
	assert(jitterPush(&jb, 150), "expected a new spurt to start")
	assert(jitterPush(&jb, 151), "expected the second frame of the new spurt")
	jitterExpectPreroll(&jb, 150)
	jitterExpect(&jb, .Decode, 150)
	jitterExpect(&jb, .Decode, 151)
	assert(jb.stats.spurts == 2, fmt.tprintf("expected 2 spurts, got %d", jb.stats.spurts))
	assert(jb.stats.plc == 0, "expected no concealment across the silence")
}

@(test)
testJitterBufferResetsOnAFarAheadFrame :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100)
	_ = jitterPush(&jb, 101)
	jitterExpectPreroll(&jb, 100)
	// A restarted sender, or a stall longer than the ring.
	far := u32(100 + JITTER_SLOT_COUNT + 10)
	assert(jitterPush(&jb, far), "expected the far-ahead frame to restart the buffer")
	assert(jb.stats.resets == 1, "expected one reset")
	jitterExpectPreroll(&jb, far)
	jitterExpect(&jb, .Decode, far)
}

@(test)
testJitterBufferWrapsSequenceNumbers :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	sequences := []u32{0xFFFF_FFFE, 0, 0xFFFF_FFFF, 1}
	for sequence, index in sequences {
		assert(
			jitterPush(&jb, sequence, 0, f64(index) * VOICE_FRAME_MS),
			fmt.tprintf("expected frame %d to be accepted across the wrap", sequence),
		)
	}
	jitterExpectPreroll(&jb, 0xFFFF_FFFE)
	jitterExpect(&jb, .Decode, 0xFFFF_FFFE)
	jitterExpect(&jb, .Decode, 0xFFFF_FFFF)
	jitterExpect(&jb, .Decode, 0)
	jitterExpect(&jb, .Decode, 1)
	assert(voiceSequenceDiff(2, 0xFFFF_FFFF) == 3, "expected wrapping difference")
	assert(voiceSequenceDiff(0xFFFF_FFFF, 2) == -3, "expected negative wrapping difference")
}

@(test)
testJitterBufferAdaptsDepthBetweenSpurts :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	// A steady spurt: no jitter, so the next spurt may use the minimum depth.
	for sequence in u32(0) ..< 20 {
		flags := sequence == 19 ? common.VOICE_FRAME_FLAG_END_OF_SPURT : 0
		_ = jitterPush(&jb, sequence, flags, f64(sequence) * VOICE_FRAME_MS)
	}
	for JitterBuffer_next(&jb).action != .Idle {}
	assert(jb.targetDepth == JITTER_DEFAULT_DEPTH, "expected the first spurt to keep the default")

	// A jittery spurt: arrivals swing ±30 ms around their media time.
	base := u32(100)
	_ = jitterPush(&jb, base, 0, f64(base) * VOICE_FRAME_MS)
	assert(
		jb.targetDepth == JITTER_MIN_DEPTH,
		fmt.tprintf(
			"expected depth %d after a steady spurt, got %d",
			JITTER_MIN_DEPTH,
			jb.targetDepth,
		),
	)
	for offset in u32(1) ..< 40 {
		sequence := base + offset
		swing := offset % 2 == 0 ? 30.0 : -30.0
		flags := offset == 39 ? common.VOICE_FRAME_FLAG_END_OF_SPURT : 0
		_ = jitterPush(&jb, sequence, flags, f64(sequence) * VOICE_FRAME_MS + 40 + swing)
		assert(jb.targetDepth == JITTER_MIN_DEPTH, "expected the depth to hold during a spurt")
		// Play one frame per arrival, so the playout position keeps pace with the sender.
		_ = JitterBuffer_next(&jb)
	}
	for JitterBuffer_next(&jb).action != .Idle {}
	assert(
		jb.jitterMS > 20,
		fmt.tprintf("expected measured jitter above 20 ms, got %f", jb.jitterMS),
	)

	_ = jitterPush(&jb, 200, 0, 200 * VOICE_FRAME_MS + 40)
	assert(
		jb.targetDepth > JITTER_DEFAULT_DEPTH && jb.targetDepth <= JITTER_MAX_DEPTH,
		fmt.tprintf("expected a deeper buffer after a jittery spurt, got %d", jb.targetDepth),
	)
	assert(jitterDepthForJitter(0) == JITTER_MIN_DEPTH, "expected the minimum depth for no jitter")
	assert(jitterDepthForJitter(1000) == JITTER_MAX_DEPTH, "expected the depth to be capped")
}

// A talk spurt from voice activity: the gate held its first frame back until the second one opened
// it (#35), so both come at once. The spurt must not play later for it than the same spurt
// without that frame, and the jitter estimate must not take the gate for a slow path.
@(test)
testJitterBufferPlaysASpurtWithLookBackAsEarly :: proc(t: ^testing.T) {
	SPURT :: 8
	PAUSE :: 12
	// How many calls after the opening frame came it plays, and the depth in the end. secondLateMS
	// is how much later than the first of the two the opening frame came, played how many calls
	// happened between them (a device takes two frames of pre-roll at once).
	run :: proc(
		lookBack: bool,
		spurts: int,
		secondLateMS := 0.0,
		played := 0,
	) -> (
		calls, depth: int,
	) {
		jb: JitterBuffer
		JitterBuffer_init(&jb)
		sequence := u32(1000)
		for spurt in 0 ..< spurts {
			opening := sequence
			openedMS := f64(opening) * VOICE_FRAME_MS
			if lookBack {
				_ = jitterPush(&jb, opening - 1, 0, openedMS)
				for _ in 0 ..< played {
					_ = JitterBuffer_next(&jb)
				}
			}
			_ = jitterPush(&jb, opening, 0, openedMS + secondLateMS)
			calls = lookBack ? played : 0
			for frame in u32(1) ..< SPURT {
				flags := frame == SPURT - 1 ? u8(common.VOICE_FRAME_FLAG_END_OF_SPURT) : 0
				_ = jitterPush(&jb, opening + frame, flags)
			}
			for {
				output := JitterBuffer_next(&jb)
				assert(output.action == .Silence || output.action == .Decode, "expected no loss")
				if output.action == .Decode && output.sequence == opening {
					break
				}
				calls += 1
			}
			for jb.inSpurt {
				assert(JitterBuffer_next(&jb).action == .Decode, "expected every frame to play")
			}
			assert(
				jb.stats.played == u64(spurt + 1) * (lookBack ? SPURT + 1 : SPURT),
				fmt.tprintf("expected every frame to play, got %v", jb.stats),
			)
			sequence += SPURT + PAUSE
		}
		depth = jitterDepthForJitter(jb.jitterMS)
		return
	}
	for spurts in ([]int{1, 2, 20}) {
		calls, depth := run(false, spurts)
		withCalls, withDepth := run(true, spurts)
		assert(
			withCalls == calls && withDepth == depth,
			fmt.tprintf(
				"%d spurts: expected the opening frame after %d calls and depth %d, got %d and %d",
				spurts,
				calls,
				depth,
				withCalls,
				withDepth,
			),
		)
	}
	// The second one came with the voice thread's next pass, after the device took two frames.
	calls, _ := run(false, 1)
	withCalls, _ := run(true, 1, 5, 2)
	assert(withCalls == calls, fmt.tprintf("expected %d calls, got %d", calls, withCalls))
}

// The next talk may start while the end of the one before still waits in the buffer, right after
// its last frame or one later. Its first two frames come at once too, and that must not count as
// jitter either. Nothing moves: every frame plays as long after its place in the stream as before.
@(test)
testJitterBufferLeavesALookBackDuringASpurtOut :: proc(t: ^testing.T) {
	SPURT :: 8
	for pause in ([]u32{0, 1}) {
		jb: JitterBuffer
		JitterBuffer_init(&jb)
		sequence := u32(1000)
		played := 0
		next :: proc(jb: ^JitterBuffer, played: ^int, now: u32) {
			output := JitterBuffer_next(jb)
			assert(
				output.sequence == now - JITTER_DEFAULT_DEPTH,
				fmt.tprintf("at %d: expected no shift, got %d", now, output.sequence),
			)
			assert(output.action == .Silence || output.action == .Decode, "expected no loss")
			if output.action == .Decode {
				played^ += 1
			}
		}
		for spurt in 0 ..< 20 {
			if spurt > 0 {
				// The first frame, held back until the second one's time.
				next(&jb, &played, sequence)
				_ = jitterPush(&jb, sequence, 0, f64(sequence + 1) * VOICE_FRAME_MS)
				sequence += 1
			}
			for frame in 0 ..< SPURT {
				flags := frame == SPURT - 1 ? u8(common.VOICE_FRAME_FLAG_END_OF_SPURT) : 0
				_ = jitterPush(&jb, sequence, flags)
				next(&jb, &played, sequence)
				sequence += 1
			}
			for _ in 0 ..< pause {
				next(&jb, &played, sequence)
				sequence += 1
			}
		}
		assert(
			jb.jitterMS == 0 && jb.stats.late == 0 && jb.inSpurt,
			fmt.tprintf("pause %d: expected no jitter, got %v, %v", pause, jb.jitterMS, jb.stats),
		)
		assert(played > 19 * SPURT, "expected the frames to play")
	}
}

// The same without a look-back: a first frame that was a little late, or whose follower came first,
// keeps the whole pre-roll.
@(test)
testJitterBufferKeepsThePrerollWithoutLookBack :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100, 0, 100 * VOICE_FRAME_MS + 8)
	_ = jitterPush(&jb, 101)
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)

	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 101, 0, 2020)
	_ = jitterPush(&jb, 100, 0, 2020)
	_ = jitterPush(&jb, 102, 0, 2020)
	assert(jb.playoutSeq == 101 - JITTER_DEFAULT_DEPTH, "expected the pre-roll as it was")
}

@(test)
testJitterBufferRejectsInvalidPayloads :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	oversize: [common.VOICE_OPUS_MAX_BYTES + 1]u8
	assert(!JitterBuffer_push(&jb, 1, 0, nil, 0), "expected an empty payload to be rejected")
	assert(
		!JitterBuffer_push(&jb, 1, 0, oversize[:], 0),
		"expected an oversize payload to be rejected",
	)
	assert(jb.stats.invalid == 2 && !jb.inSpurt, "expected invalid frames not to start a spurt")
}

// PR #17 edge (a): a fast push-to-talk re-press. The next spurt's first frames arrive while
// the END_OF_SPURT frame is still waiting its turn (the buffer holds targetDepth frames), and
// ending the spurt must not throw them away.
@(test)
testJitterBufferKeepsTheNextSpurtQueuedBehindAnEndOfSpurt :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	for sequence in u32(100) ..< 105 {
		flags := sequence == 104 ? common.VOICE_FRAME_FLAG_END_OF_SPURT : 0
		_ = jitterPush(&jb, sequence, flags)
	}
	// Released at 104 and pressed again two frames later, before 104 has played.
	assert(jitterPush(&jb, 107), "expected the re-press's first frame to be accepted")
	assert(jitterPush(&jb, 108), "expected the re-press's second frame to be accepted")
	jitterExpectPreroll(&jb, 100)
	for sequence in u32(100) ..< 105 {
		jitterExpect(&jb, .Decode, sequence)
	}
	assert(jb.inSpurt, "expected the queued frames to start the next spurt at once")
	// The gap the sender's gate left closed is pre-roll silence, not loss.
	jitterExpect(&jb, .Silence, 105)
	jitterExpect(&jb, .Silence, 106)
	jitterExpect(&jb, .Decode, 107)
	jitterExpect(&jb, .Decode, 108)
	assert(jb.stats.spurts == 2, fmt.tprintf("expected 2 spurts, got %d", jb.stats.spurts))
	assert(
		jb.stats.plc == 0 && jb.stats.fec == 0,
		fmt.tprintf("expected no repair, got fec %d plc %d", jb.stats.fec, jb.stats.plc),
	)
	// Stragglers from before the end are still late, and a frame of the new spurt is not.
	assert(!jitterPush(&jb, 103), "expected a straggler from the ended spurt to be late")
	assert(jitterPush(&jb, 109), "expected the new spurt to keep accepting frames")
	jitterExpect(&jb, .Decode, 109)
}

// The end of a spurt still discards what belongs to it: a duplicate of an earlier frame that
// sits in the ring must not start a spurt of its own.
@(test)
testJitterBufferEndOfSpurtDropsItsOwnLeftovers :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	_ = jitterPush(&jb, 100)
	_ = jitterPush(&jb, 101)
	_ = jitterPush(&jb, 102, common.VOICE_FRAME_FLAG_END_OF_SPURT)
	jitterExpectPreroll(&jb, 100)
	jitterExpect(&jb, .Decode, 100)
	jitterExpect(&jb, .Decode, 101)
	jitterExpect(&jb, .Decode, 102)
	assert(!jb.inSpurt, "expected the spurt to end with nothing queued after it")
	jitterExpect(&jb, .Idle, 0)
	assert(jb.stats.spurts == 1, fmt.tprintf("expected 1 spurt, got %d", jb.stats.spurts))
}

// PR #17 edge (b): the sender restarts (a re-join, or a client restart) while this receiver
// still holds its speaker, so the next spurt starts from idle at a sequence far behind the
// old one. That jump in transit time is a new clock, not network jitter, and must not push
// the depth of the following spurts to the maximum.
@(test)
testJitterBufferIgnoresASenderRestartInTheJitterEstimate :: proc(t: ^testing.T) {
	jb: JitterBuffer
	JitterBuffer_init(&jb)
	// Arrival is the sender's media time plus a constant offset: a perfectly steady network.
	// The offset changes only when the sender restarts and its clock starts over.
	spurt :: proc(jb: ^JitterBuffer, first: u32, count: u32, offsetMS: f64) {
		for offset in u32(0) ..< count {
			sequence := first + offset
			flags := offset == count - 1 ? common.VOICE_FRAME_FLAG_END_OF_SPURT : 0
			_ = jitterPush(jb, sequence, flags, f64(sequence) * VOICE_FRAME_MS + offsetMS)
			_ = JitterBuffer_next(jb)
		}
		for JitterBuffer_next(jb).action != .Idle {}
	}
	// Two steady spurts with silence between them.
	spurt(&jb, 5000, 30, 0)
	spurt(&jb, 5100, 30, 0)
	steadyJitter := jb.jitterMS
	assert(steadyJitter < 1, fmt.tprintf("expected no jitter yet, got %f ms", steadyJitter))
	// The sender restarts at real time 5200 frames and counts from 0 again.
	clock := 5200 * VOICE_FRAME_MS
	spurt(&jb, 0, 30, clock)
	assert(
		jb.jitterMS < 1,
		fmt.tprintf("expected the restart not to count as jitter, got %f ms", jb.jitterMS),
	)
	_ = jitterPush(&jb, 100, 0, clock + 100 * VOICE_FRAME_MS)
	assert(
		jb.targetDepth == JITTER_MIN_DEPTH,
		fmt.tprintf(
			"expected depth %d after a restart, got %d",
			JITTER_MIN_DEPTH,
			jb.targetDepth,
		),
	)

	// A sender restart that jumps forward (a long-running sender's clock seen for the first
	// time after a short one) is the same step the other way.
	for JitterBuffer_next(&jb).action != .Idle {}
	spurt(&jb, 900_000, 30, clock - 900_000 * VOICE_FRAME_MS + 200 * VOICE_FRAME_MS)
	assert(
		jb.jitterMS < 1,
		fmt.tprintf("expected a forward clock step not to count, got %f ms", jb.jitterMS),
	)
}
