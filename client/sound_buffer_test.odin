package client

// The buffer of a shared screen's sound (sound_buffer.odin, #226) on a clock of the test's own: no
// test here waits, and none depends on how fast the machine is.

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:testing"

SOUND_BUFFER_TEST_TURN_MS :: 10.0

// One listener: what SoundPlayer does with the buffer, with the converter as a plain number.
SoundBufferTest :: struct {
	buffer:       SoundBuffer,
	nowMS:        f64,
	// Given out by the buffer and not played.
	leftMS:       f64,
	// Of the frame that was decoded last.
	lastNumber:   u32,
	lastAtMS:     f64,
	decoded:      int,
	concealed:    int,
	outOfOrder:   int,
	silentTurns:  int,
	// The sharer: frame number n was captured at n * frameMS on the listener's clock, and its stamp
	// says n * 20 ms.
	frameMS:      f64,
	// Each frame is this much later in media time than its number says (a pause before it).
	pausedMS:     f64,
}

SoundBufferTest_init :: proc(test: ^SoundBufferTest) {
	test^ = {}
	SoundBuffer_init(&test.buffer)
	test.nowMS = 1000
	test.frameMS = SOUND_FRAME_MS
}

SoundBufferTest_push :: proc(
	test: ^SoundBufferTest,
	number: u32,
	nowMS: f64,
	repair := false,
) -> bool {
	stampMS := f64(number) * SOUND_FRAME_MS + test.pausedMS
	packet := [4]u8{u8(number), u8(number >> 8), u8(number >> 16), 1}
	stamp := u32(i64(stampMS * SOUND_TICKS_PER_MS))
	return SoundBuffer_push(&test.buffer, number, stamp, packet[:], repair, nowMS)
}

// One turn of the voice thread: plays the next SOUND_BUFFER_TEST_TURN_MS.
SoundBufferTest_turn :: proc(test: ^SoundBufferTest) {
	TURN :: SOUND_BUFFER_TEST_TURN_MS
	buffer := &test.buffer
	for test.leftMS < TURN * buffer.ratio {
		order := SoundBuffer_next(buffer, test.nowMS, TURN)
		switch order.action {
		case .Nothing:
			test.leftMS = 0
			test.silentTurns += 1
			test.nowMS += TURN
			return
		case .Decode:
			number := u32(order.packet[0]) | u32(order.packet[1]) << 8 | u32(order.packet[2]) << 16
			if test.decoded > 0 && number <= test.lastNumber {
				test.outOfOrder += 1
			}
			test.lastNumber = number
			test.lastAtMS = test.nowMS + test.leftMS
			test.decoded += 1
			test.leftMS += SOUND_FRAME_MS
		case .Conceal:
			test.concealed += 1
			test.leftMS += SOUND_FRAME_MS
		case .Silence:
			test.leftMS += f64(order.samples) / SOUND_SAMPLES_PER_MS
		}
	}
	test.leftMS -= TURN * buffer.ratio
	_ = SoundBuffer_steer(buffer, test.nowMS, test.leftMS)
	test.nowMS += TURN
}

// Steady sound that takes wayMS plus up to jitterMS, from frame first up to frame end.
SoundBufferTest_run :: proc(test: ^SoundBufferTest, first, end: u32, wayMS: f64, jitterMS := 0.0) {
	next := first
	for next < end {
		for next < end {
			arrivesMS := 1000 + f64(next + 1) * test.frameMS + test.pausedMS + wayMS
			arrivesMS += jitterMS * f64((next * 7919) % 101) / 100
			if arrivesMS > test.nowMS {
				break
			}
			SoundBufferTest_push(test, next, arrivesMS)
			next += 1
		}
		SoundBufferTest_turn(test)
	}
}

@(private = "file")
expectNear :: proc(
	t: ^testing.T,
	got, want, slack: f64,
	what: string,
	loc := #caller_location,
) {
	testing.expectf(
		t,
		abs(got - want) <= slack,
		"%s: got %.3f, want %.3f",
		what,
		got,
		want,
		loc = loc,
	)
}

// Without loss every frame plays once, in order, with the least delay that leaves time for a
// repair.
@(test)
testSoundBufferPlaysSteadySound :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	SoundBufferTest_run(test, 0, 1500, 30)
	stats := test.buffer.stats
	testing.expect_value(t, stats.received, 1500)
	testing.expect_value(t, stats.concealed, 0)
	testing.expect_value(t, stats.held, 0)
	testing.expect_value(t, stats.skipped, 0)
	testing.expect_value(t, stats.pauses, 0)
	testing.expect_value(t, test.outOfOrder, 0)
	// What is not played yet is in the buffer.
	testing.expectf(t, test.decoded >= 1500 - 5, "played %d of 1500", test.decoded)
	expectNear(t, test.buffer.delayMS, 60, 1, "the delay before any round trip is known")
}

// A lost frame is asked for 10 ms after the next one shows the gap, and plays in its place when the
// answer comes in time. Without an answer 20 ms are made up, and the sound goes on.
@(test)
testSoundBufferRepairsAndConceals :: proc(t: ^testing.T) {
	for answered in ([2]bool{true, false}) {
		test := new(SoundBufferTest)
		defer free(test)
		SoundBufferTest_init(test)
		WAY_MS :: 30.0
		RTT_MS :: 25.0
		LOST :: 60
		askedMS, showedMS := 0.0, 0.0
		next := u32(0)
		repaired := false
		for next < 120 {
			for {
				arrivesMS := 1000 + f64(next + 1) * SOUND_FRAME_MS + WAY_MS
				if arrivesMS > test.nowMS {
					break
				}
				if next == LOST + 1 {
					showedMS = arrivesMS
				}
				if next != LOST {
					SoundBufferTest_push(test, next, arrivesMS)
				}
				next += 1
			}
			nack: common.VideoNack
			if SoundBuffer_collectNack(&test.buffer, test.nowMS, &nack) {
				testing.expect_value(t, nack.entryCount, 1)
				testing.expect_value(t, nack.entries[0].frameNumber, LOST)
				if askedMS == 0 {
					askedMS = test.nowMS
				}
				SoundBuffer_asked(&test.buffer, test.nowMS, &nack)
			}
			if answered && !repaired && askedMS > 0 && test.nowMS >= askedMS + RTT_MS {
				repaired = true
				ok := SoundBufferTest_push(test, LOST, askedMS + RTT_MS, repair = true)
				testing.expect(t, ok, "the repair came in time")
				// The relay answers a second time: nothing plays twice.
				again := SoundBufferTest_push(test, LOST, askedMS + RTT_MS + 1, repair = true)
				testing.expect(t, !again, "the same repair again")
			}
			SoundBufferTest_turn(test)
		}
		waited := askedMS - showedMS
		testing.expectf(t, waited >= 10 && waited <= 20, "asked %.1f ms after the gap", waited)
		stats := test.buffer.stats
		testing.expect_value(t, stats.repaired, answered ? 1 : 0)
		testing.expect_value(t, stats.duplicates, answered ? 1 : 0)
		testing.expect_value(t, stats.concealed, answered ? 0 : 1)
		testing.expect_value(t, stats.held, 0)
		testing.expect_value(t, test.outOfOrder, 0)
		if answered {
			expectNear(t, test.buffer.rttMS, RTT_MS, 0.5, "the measured round trip")
		}
	}
}

// At a longer round trip the first repairs come too late. The buffer learns from those and grows,
// so later ones are in time.
@(test)
testSoundBufferGrowsWithTheRoundTrip :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	WAY_MS :: 40.0
	RTT_MS :: 50.0
	Answer :: struct {
		atMS:   f64,
		number: u32,
	}
	answers: [dynamic]Answer
	defer delete(answers)
	COUNT :: 3000
	concealedLate := u64(0)
	for next := u32(0); next < COUNT; {
		for {
			arrivesMS := 1000 + f64(next + 1) * SOUND_FRAME_MS + WAY_MS
			if arrivesMS > test.nowMS {
				break
			}
			if next % 25 != 24 {
				SoundBufferTest_push(test, next, arrivesMS)
			}
			next += 1
			if next == COUNT / 2 {
				concealedLate = test.buffer.stats.concealed
			}
		}
		for len(answers) > 0 && answers[0].atMS <= test.nowMS {
			SoundBufferTest_push(test, answers[0].number, answers[0].atMS, repair = true)
			ordered_remove(&answers, 0)
		}
		nack: common.VideoNack
		if SoundBuffer_collectNack(&test.buffer, test.nowMS, &nack) {
			SoundBuffer_asked(&test.buffer, test.nowMS, &nack)
			for entry in nack.entries[:nack.entryCount] {
				append(&answers, Answer{test.nowMS + RTT_MS, entry.frameNumber})
			}
		}
		SoundBufferTest_turn(test)
	}
	expectNear(t, test.buffer.rttMS, RTT_MS, 0.5, "the measured round trip")
	expectNear(t, test.buffer.delayMS, 35 + RTT_MS, 2, "the delay")
	stats := test.buffer.stats
	testing.expectf(
		t,
		stats.concealed == concealedLate && stats.concealed < 15,
		"%d frames were lost for good, %d of them in the second half",
		stats.concealed,
		stats.concealed - concealedLate,
	)
	testing.expect_value(t, test.outOfOrder, 0)
}

// The sharer leaves silence out. The listener hears nothing meanwhile, and the sound after it at
// the time it was captured, not at once.
@(test)
testSoundBufferKeepsTheTimeOfAPause :: proc(t: ^testing.T) {
	for pauseMS in ([?]f64{40, 90, 3000, 61_000}) {
		test := new(SoundBufferTest)
		defer free(test)
		SoundBufferTest_init(test)
		SoundBufferTest_run(test, 0, 200, 30)
		// Play what is left, so that lastAtMS is the last frame's.
		for test.lastNumber < 199 {
			SoundBufferTest_turn(test)
		}
		beforeMS := test.lastAtMS
		test.pausedMS = pauseMS
		for test.nowMS < 1000 + 201 * SOUND_FRAME_MS + pauseMS + 30 {
			SoundBufferTest_turn(test)
		}
		silent := test.silentTurns
		SoundBufferTest_push(test, 200, 1000 + 201 * SOUND_FRAME_MS + pauseMS + 30)
		for test.lastNumber < 200 {
			SoundBufferTest_turn(test)
		}
		expectNear(
			t,
			test.lastAtMS - beforeMS,
			SOUND_FRAME_MS + pauseMS,
			3,
			fmt.tprintf("from the last frame before %v ms of silence to the next one", pauseMS),
		)
		testing.expect_value(t, test.buffer.stats.concealed, 0)
		if pauseMS >= 3000 {
			testing.expect_value(t, test.buffer.stats.pauses, 1)
			testing.expectf(t, silent > 250, "%d turns were silent", silent)
		}
	}
}

// Two sound cards never run at the same speed. 300 ppm are more than any real pair has; after ten
// minutes that would be 180 ms too many or too few, and the steering takes them up.
@(test)
testSoundBufferFollowsTheSharersClock :: proc(t: ^testing.T) {
	for ppm in ([?]f64{-300, -100, 100, 300}) {
		test := new(SoundBufferTest)
		defer free(test)
		SoundBufferTest_init(test)
		// A faster clock captures 20 ms of sound in less than that.
		test.frameMS = SOUND_FRAME_MS / (1 + ppm / 1e6)
		SoundBufferTest_run(test, 0, 30_000, 30)
		stats := test.buffer.stats
		what := fmt.tprintf("%v ppm", ppm)
		testing.expect_value(t, stats.concealed + stats.held + stats.skipped + stats.pauses, 0)
		testing.expect_value(t, test.outOfOrder, 0)
		expectNear(t, test.buffer.delayMS, 60, 3, what)
		expectNear(t, (test.buffer.ratio - 1) * 1e6, ppm, 60, what)
	}
}

// Frames that take up to 40 ms longer than others: after the first seconds the buffer is long
// enough for all of them.
@(test)
testSoundBufferGrowsWithJitter :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	SoundBufferTest_run(test, 0, 500, 30, 40)
	early := test.buffer.stats
	SoundBufferTest_run(test, 500, 5000, 30, 40)
	late := test.buffer.stats
	testing.expect_value(t, late.concealed - early.concealed, 0)
	testing.expect_value(t, late.held - early.held, 0)
	testing.expect_value(t, late.late, 0)
	testing.expect_value(t, test.outOfOrder, 0)
	wanted := SoundBuffer_wantedMS(&test.buffer)
	testing.expectf(t, wanted > 75 && wanted < 105, "a delay of %.1f ms", wanted)
}

// A sound that is ahead of its picture waits for it, as far as 300 ms, and gives that back when the
// picture becomes faster. It is never asked to be earlier than the network lets it.
@(test)
testSoundBufferWaitsForThePicture :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	// The picture's own way from capture to the window, and how early the sound is at the end.
	Case :: struct {
		pictureMS, delayMS, earlyMS: f64,
	}
	WAY_MS :: 30.0
	cases := [?]Case {
		{100, 60, -10}, // the sound takes longer: nothing to do
		{250, 160, 40},
		{900, 300, 550}, // a picture this slow is not waited for
		{100, 60, -10},
	}
	next := u32(0)
	for testCase in cases {
		// Long enough for the steering to go 240 ms: half a percent is 5 ms in a second.
		for end := next + 4000; next < end; {
			for {
				arrivesMS := 1000 + f64(next + 1) * SOUND_FRAME_MS + WAY_MS
				if arrivesMS > test.nowMS {
					break
				}
				SoundBufferTest_push(test, next, arrivesMS)
				next += 1
			}
			// A picture each 40 ms: the one that is on show since now.
			if int(test.nowMS) % 40 == 0 {
				capturedMS := test.nowMS - testCase.pictureMS - 1000
				if capturedMS > 0 {
					SoundBuffer_comparePicture(
						&test.buffer,
						u32(capturedMS * SOUND_TICKS_PER_MS),
						test.nowMS,
						test.nowMS,
						test.leftMS,
					)
				}
			}
			SoundBufferTest_turn(test)
		}
		what := fmt.tprintf("a picture that takes %v ms", testCase.pictureMS)
		expectNear(t, test.buffer.delayMS, testCase.delayMS, 12, what)
		expectNear(t, test.buffer.earlyMS, testCase.earlyMS, 15, what)
	}
	stats := test.buffer.stats
	testing.expect_value(t, stats.concealed + stats.held + stats.skipped + stats.pauses, 0)
}

// An old picture, or the same one again, says nothing.
@(test)
testSoundBufferIgnoresAStillPicture :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	SoundBufferTest_run(test, 0, 500, 30)
	shownMS := test.nowMS - SOUND_SYNC_PICTURE_AGE_MAX_MS - 1
	SoundBuffer_comparePicture(&test.buffer, 0, shownMS, test.nowMS, test.leftMS)
	testing.expect(t, !test.buffer.hasEarly, "an old picture")
	stamp := u32((test.nowMS - 1000 - 400) * SOUND_TICKS_PER_MS)
	SoundBuffer_comparePicture(&test.buffer, stamp, test.nowMS, test.nowMS, test.leftMS)
	testing.expect(t, test.buffer.hasEarly, "a picture of now")
	sync := test.buffer.syncMS
	later := test.nowMS + 2 * SOUND_SYNC_INTERVAL_MS
	SoundBuffer_comparePicture(&test.buffer, stamp, test.nowMS, later, test.leftMS)
	testing.expect_value(t, test.buffer.syncMS, sync)
}

// Nothing comes for half a second and then everything at once. The listener is not half a second
// behind from then on.
@(test)
testSoundBufferCatchesUpAfterAStall :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	SoundBufferTest_run(test, 0, 200, 30)
	STALL_MS :: 500.0
	endMS := test.nowMS + STALL_MS
	for test.nowMS < endMS {
		SoundBufferTest_turn(test)
	}
	next := u32(200)
	for ; 1000 + f64(next + 1) * SOUND_FRAME_MS + 30 <= test.nowMS; next += 1 {
		SoundBufferTest_push(test, next, test.nowMS)
	}
	SoundBufferTest_run(test, next, next + 100, 30)
	stats := test.buffer.stats
	testing.expect_value(t, stats.pauses, 1)
	testing.expect(t, stats.skipped > 10, "expected the oldest frames to be left out")
	testing.expect_value(t, test.outOfOrder, 0)
	over := test.buffer.delayMS - SoundBuffer_wantedMS(&test.buffer)
	testing.expectf(t, over < SOUND_SURPLUS_MS + SOUND_FRAME_MS, "%.1f ms too many remain", over)
}

// Loss at the very beginning: what is missing before the first frame that plays is no gap.
@(test)
testSoundBufferBeginsAfterLostFrames :: proc(t: ^testing.T) {
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	SoundBufferTest_push(test, 7, test.nowMS)
	SoundBufferTest_push(test, 9, test.nowMS + 40)
	test.nowMS += 40
	for test.lastNumber < 9 && test.silentTurns < 20 {
		SoundBufferTest_turn(test)
	}
	testing.expect_value(t, test.decoded, 2)
	testing.expect_value(t, test.buffer.stats.concealed, 1)
	testing.expect_value(t, test.outOfOrder, 0)
}

// The sharer's client counts from 0 again under the same run only in a plain room, where nobody can
// tell; frames from far below are one straggler or the new beginning.
@(test)
testSoundBufferGoesBackOnlyWhereItMay :: proc(t: ^testing.T) {
	for mayGoBack in ([2]bool{true, false}) {
		test := new(SoundBufferTest)
		defer free(test)
		SoundBufferTest_init(test)
		test.buffer.mayGoBack = mayGoBack
		SoundBufferTest_run(test, 5000, 5200, 30 - 5000 * SOUND_FRAME_MS)
		decoded := test.decoded
		testing.expect(t, decoded > 150, "sound before the change")
		test.lastNumber = 0
		for number in u32(0) ..< 100 {
			test.nowMS += 0
			SoundBufferTest_push(test, number, test.nowMS)
			SoundBufferTest_turn(test)
			SoundBufferTest_turn(test)
		}
		testing.expect_value(t, test.buffer.stats.restarts, mayGoBack ? 1 : 0)
		testing.expectf(
			t,
			mayGoBack ? test.lastNumber > 80 && test.lastNumber < 100 : test.lastNumber >= 5199,
			"the last frame that played was %d",
			test.lastNumber,
		)
	}
}

// Whatever comes in whatever order: no frame twice, none out of order, and the buffer goes on.
@(test)
testSoundBufferTakesAnyOrder :: proc(t: ^testing.T) {
	state := rand.create(226)
	context.random_generator = rand.default_random_generator(&state)
	test := new(SoundBufferTest)
	defer free(test)
	SoundBufferTest_init(test)
	COUNT :: 20_000
	for number in u32(0) ..< COUNT {
		arrivesMS := 1000 + f64(number + 1) * SOUND_FRAME_MS + 30
		for test.nowMS < arrivesMS {
			SoundBufferTest_turn(test)
		}
		for _ in 0 ..< rand.int_max(4) {
			back := u32(rand.int_max(40))
			SoundBufferTest_push(test, number - min(back, number), arrivesMS, rand.int_max(3) == 0)
		}
	}
	stats := test.buffer.stats
	testing.expect_value(t, test.outOfOrder, 0)
	testing.expect_value(t, u64(test.decoded), stats.played)
	testing.expectf(t, test.decoded > COUNT / 4, "only %d frames played", test.decoded)
	testing.expect(t, test.lastNumber > COUNT - 100, "the buffer stood still")
}
