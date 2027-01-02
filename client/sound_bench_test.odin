package client

// What a shared screen's sound costs (#226): the voice thread's turn without one and with one to
// four, in an encrypted room, and the sharer's encoder. Skipped unless HAYCHAT_CRYPTO_BENCH=1, like
// common.testCryptoBench:
//
//   HAYCHAT_CRYPTO_BENCH=1 odin test client -o:speed -define:ODIN_TEST_THREADS=1 \
//     -define:ODIN_TEST_NAMES=client.testSoundBench

import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// A minute of sound.
@(private = "file")
SOUND_BENCH_TURNS :: 3000

@(test)
testSoundBench :: proc(t: ^testing.T) {
	if os.get_env("HAYCHAT_CRYPTO_BENCH", context.temp_allocator) != "1" {
		return
	}
	if !voiceTestOpusAvailable(t) {
		return
	}
	when ODIN_OPTIMIZATION_MODE != .Speed && ODIN_OPTIMIZATION_MODE != .Aggressive {
		fmt.println("[sound-bench] warning: not built with -o:speed; numbers are not comparable")
	}
	// What each of four sharers sends, taken down beforehand.
	sent: [SOUND_LISTENS_MAX][]SoundTestSent
	defer for frames in sent {
		delete(frames)
	}
	listens: [SOUND_LISTENS_MAX]SoundListen
	for &frames, index in sent {
		sharer := new(SoundTestSharer)
		defer free(sharer)
		SoundTestSharer_init(sharer, t, true, "tone:440:660")
		sharer.session.encryption.selfUserID = SOUND_TEST_SHARER_USER_ID + index
		SoundSender_setTarget(sharer.sender, 128, false, false)
		frames = slice.clone(SoundTestSharer_run(sharer, SOUND_BENCH_TURNS * 20 + 100))
		listens[index] = {SOUND_TEST_SHARER_USER_ID + index, sharer.sender.streamSessionID, 1}
		stats := SoundSender_stats(sharer.sender)
		if index == 0 {
			fmt.printfln(
				"[sound-bench] one frame of 20 ms at 128 kbit/s: %.0f us to encode (most %d us)",
				f64(stats.encodeTotalUS) / f64(stats.framesSent),
				stats.encodeMaxUS,
			)
		}
		SoundTestSharer_deinit(sharer)
		testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	}
	fmt.println("[sound-bench] | Sounds | Median us | Mean us | 99 % us | Most us |")
	fmt.println("[sound-bench] | --- | --- | --- | --- | --- |")
	for count in ([?]int{0, 1, 4}) {
		soundBenchTurns(t, sent, listens[:count])
	}
}

@(private = "file")
soundBenchTurns :: proc(
	t: ^testing.T,
	sent: [SOUND_LISTENS_MAX][]SoundTestSent,
	listens: []SoundListen,
) {
	testHoldLock(t, &videoDatagramSendBridgeTestMutex, testVideoDatagramRestore)
	defer testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	listener := new(SoundTestListener)
	defer free(listener)
	SoundTestListener_init(listener, t, true)
	defer SoundTestListener_deinit(listener)
	playout := &listener.session.sound
	for listen in listens {
		key := testVideoVoiceKey(1, 0x11)
		_ = VideoKeyTable_setSpeakerKeys(&listener.session.keys, u32(listen.userID), key, {})
	}
	engine := VoiceEngine_create(
		{source = {kind = .Silence}, sink = {kind = .Null}, unpaced = true},
	)
	defer VoiceEngine_destroy(engine)
	assert(VoiceEngine_open(engine), VoiceEngine_lastError(engine))
	defer VoiceEngine_close(engine)
	if len(listens) > 0 {
		SoundPlayout_setListens(playout, listens, 1)
		VoiceEngine_bindSound(engine, playout, nil)
	}
	turnUS := make([]f64, SOUND_BENCH_TURNS)
	defer delete(turnUS)
	total := 0.0
	for &turn, at in turnUS {
		for listen, index in listens {
			fragment := soundTestRelay(&sent[index][at], userID = u32(listen.userID))
			SoundPlayout_push(playout, &fragment, engine.mediaClockMS)
		}
		started := time.tick_now()
		VoiceEngine_step(engine)
		turn = time.duration_microseconds(time.tick_since(started))
		total += turn
	}
	stats: [SOUND_LISTENS_MAX]SoundPlayStats
	for &played in stats[:SoundPlayout_stats(playout, &stats)] {
		testing.expect(t, played.played > SOUND_BENCH_TURNS - 20, "the sound did not play")
	}
	slice.sort(turnUS)
	fmt.printfln(
		"[sound-bench] | %d | %.1f | %.1f | %.1f | %.1f |",
		len(listens),
		turnUS[SOUND_BENCH_TURNS / 2],
		total / SOUND_BENCH_TURNS,
		turnUS[SOUND_BENCH_TURNS * 99 / 100],
		turnUS[SOUND_BENCH_TURNS - 1],
	)
}
