package client

// The sharer's side of a shared screen's sound (#226): the capture's rings (sound_capture.odin),
// what sound costs, frames and their time stamps, and the send thread's turns (sound_send.odin) on
// a clock of the test's own. What is sent goes into a list instead of to a server.

import "../common"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:thread"
import "core:time"
import "opus"

// ── The rings ─────────────────────────────────────────────────────

// Samples that say which one they are.
@(private = "file")
soundTestNumbered :: proc(samples: []f32, first: int) {
	for &sample, index in samples {
		sample = f32(first + index)
	}
}

// What goes in comes out, in pieces of any length and over the ring's end, with each piece's stamp;
// both readers get all of it, each in its own time.
@(test)
testSoundRingsCarryAllPiecesToBothReaders :: proc(t: ^testing.T) {
	capture := new(SoundCapture)
	defer free(capture)
	lengths := [?]int{32, 480, 1024, 8192, 7, 441, 21, 2048}
	read: [SoundRingReader]int
	written := 0
	pushed := 0
	piece: [8192 * SOUND_CHANNELS]f32
	out: [700 * SOUND_CHANNELS]f32
	expected := true
	for round in 0 ..< 400 {
		length := lengths[round % len(lengths)]
		soundTestNumbered(piece[:length * SOUND_CHANNELS], written)
		SoundCapture_push(capture, piece[:length * SOUND_CHANNELS], i64(written))
		written += length * SOUND_CHANNELS
		pushed += 1
		for &ring, reader in capture.rings {
			// The echo canceller's reader comes half as often.
			if reader == .EchoReference && round % 2 == 0 {
				continue
			}
			for {
				piece := SoundRing_peek(&ring) or_break
				expected &&= piece.stampNS == i64(read[reader])
				for offset := 0; offset < piece.count; {
					count := SoundRing_copy(&ring, piece, offset, out[:])
					for sample, index in out[:count * SOUND_CHANNELS] {
						expected &&= sample == f32(read[reader] + index)
					}
					offset += count
					read[reader] += count * SOUND_CHANNELS
				}
				SoundRing_done(&ring)
			}
		}
	}
	testing.expect(t, expected, "a sample or a stamp was not the one that was pushed")
	for &ring, reader in capture.rings {
		testing.expectf(t, read[reader] == written, "%v read %d of %d", reader, read, written)
		testing.expect_value(t, ring.dropped, 0)
	}
}

// A reader that stops loses what is new, whole pieces of it, and the other one does not notice.
@(test)
testSoundRingsDoNotWaitForAReader :: proc(t: ^testing.T) {
	capture := new(SoundCapture)
	defer free(capture)
	piece: [480 * SOUND_CHANNELS]f32
	out: [480 * SOUND_CHANNELS]f32
	got := 0
	PUSHED :: 200
	for index in 0 ..< PUSHED {
		SoundCapture_push(capture, piece[:], i64(index))
		for {
			piece := SoundRing_peek(&capture.rings[.Send]) or_break
			got += SoundRing_copy(&capture.rings[.Send], piece, 0, out[:])
			SoundRing_done(&capture.rings[.Send])
		}
	}
	testing.expect_value(t, got, PUSHED * 480)
	stopped := &capture.rings[.EchoReference]
	FIT :: SOUND_RING_SAMPLES / 480
	testing.expect_value(t, stopped.dropped, PUSHED - FIT)
	oldest, _ := SoundRing_peek(stopped)
	testing.expect_value(t, oldest.stampNS, 0)
	SoundRing_clear(stopped)
	_, left := SoundRing_peek(stopped)
	testing.expect(t, !left, "expected an empty ring")
	SoundCapture_push(capture, piece[:], 1000)
	newest, _ := SoundRing_peek(stopped)
	testing.expect_value(t, newest.stampNS, 1000)
	// More short pieces than it has places for.
	for index in 0 ..< 2 * SOUND_RING_PIECES {
		SoundCapture_push(capture, piece[:2], i64(index))
	}
	testing.expect_value(t, stopped.piecesWritten - stopped.piecesRead, SOUND_RING_PIECES)
}

@(private = "file")
SoundRingWriter :: struct {
	capture: ^SoundCapture,
	count:   int,
}

// A writer and a reader at once, without a lock.
@(test)
testSoundRingBetweenTwoThreads :: proc(t: ^testing.T) {
	capture := new(SoundCapture)
	defer free(capture)
	writer := SoundRingWriter {
		capture = capture,
		count   = 20_000,
	}
	worker := thread.create_and_start_with_data(&writer, proc(data: rawptr) {
		writer := (^SoundRingWriter)(data)
		piece: [96 * SOUND_CHANNELS]f32
		ring := &writer.capture.rings[.Send]
		for index := 0; index < writer.count; {
			for &sample in piece {
				sample = f32(index)
			}
			if SoundRing_push(ring, piece[:], i64(index)) {
				index += 1
			} else {
				thread.yield()
			}
		}
	})
	ring := &capture.rings[.Send]
	out: [96 * SOUND_CHANNELS]f32
	wrong := 0
	for index := 0; index < writer.count; {
		piece, ok := SoundRing_peek(ring)
		if !ok {
			thread.yield()
			continue
		}
		count := SoundRing_copy(ring, piece, 0, out[:])
		if piece.stampNS != i64(index) || count != 96 {
			wrong += 1
		}
		for sample in out {
			if sample != f32(index) {
				wrong += 1
			}
		}
		SoundRing_done(ring)
		index += 1
	}
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, wrong, 0)
}

// ── Specs and times ───────────────────────────────────────────────

@(test)
testSoundSourceSpecs :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		spec: SoundSourceSpec,
	}
	cases := [?]Case {
		{"none", {kind = .None}},
		{"system", {kind = .System}},
		{"file:/tmp/a:b.f32", {kind = .File, path = "/tmp/a:b.f32"}},
		{"gaps:/tmp/a.f32", {kind = .File, path = "/tmp/a.f32", gaps = true}},
		{"tone:440", {kind = .Tone, toneHz = {440, 440}, amplitude = 0.5}},
		{"tone:440:660", {kind = .Tone, toneHz = {440, 660}, amplitude = 0.5}},
		{"tone:440:0.25", {kind = .Tone, toneHz = {440, 440}, amplitude = 0.25}},
		{"tone:440:660:1", {kind = .Tone, toneHz = {440, 660}, amplitude = 1}},
	}
	for testCase in cases {
		spec, ok := soundParseSourceSpec(testCase.text)
		testing.expectf(t, ok && spec == testCase.spec, "%s: %v %v", testCase.text, ok, spec)
	}
	refused := [?]string {
		"", "none:", "system:x", "file:", "gaps:", "tone", "tone:", "tone:x", "tone:0.5", "tone:-3",
		"tone:440:660:880", "tone:440:660:0.5:0.5", "tone:440:0.5:660", "tone:30000", "music",
	}
	for text in refused {
		_, ok := soundParseSourceSpec(text)
		testing.expectf(t, !ok, "%q was taken", text)
	}
}

// The system's stamps come to the client's clock whatever both show.
@(test)
testSoundStampsFromAnotherClock :: proc(t: ^testing.T) {
	testing.expect_value(t, soundConvertStamp(700, 1000, 50_000), 49_700)
	testing.expect_value(t, soundConvertStamp(1100, 1000, 50_000), 50_100)
	before := time.tick_now()._nsec
	now := soundStampFromSystem(soundSystemClockNS())
	after := time.tick_now()._nsec
	testing.expectf(t, now >= before - 1e6 && now <= after + 1e6, "%d, %d, %d", before, now, after)
}

@(test)
testSoundProblemsHaveSentences :: proc(t: ^testing.T) {
	for problem in SoundProblem {
		text := soundProblemText(problem)
		testing.expectf(t, (len(text) > 0) == (problem != .None), "%v says %q", problem, text)
	}
}

// ── What sound costs ──────────────────────────────────────────────

// Each frame goes out twice where that takes at most a quarter of each cap. At the highest quality
// that is 400 packets a second, and 1226 kbit/s in an encrypted room, as the server counts them.
@(test)
testSoundCopiesNeedAQuarterOfTheCaps :: proc(t: ^testing.T) {
	testing.expect_value(t, soundPacketBytes(128), 320)
	testing.expect_value(t, soundDatagramBytes(320, true), 383)
	testing.expect_value(t, soundDatagramBytes(320, false), 365)
	Case :: struct {
		kbps, packets, capKbps: int,
		sealed, twice:          bool,
	}
	cases := [?]Case {
		{128, 400, 1226, true, true},
		{128, 400, 1225, true, false},
		{128, 399, 1226, true, false},
		{128, 400, 1168, false, true},
		{128, 400, 1167, false, false},
		{64, 400, 714, true, true},
		{64, 400, 713, true, false},
		{128, 0, 0, true, true}, // no caps
	}
	for testCase in cases {
		limits := common.VideoSessionLimits {
			maxPacketsPerSecond = testCase.packets,
			maxKbps             = testCase.capKbps,
		}
		fits := soundCopyFits(testCase.kbps, testCase.sealed, limits)
		testing.expectf(t, fits == testCase.twice, "%v: %v", testCase, fits)
	}
}

// What sound takes comes off before the pictures share the rest.
@(test)
testSoundComesOffBeforeThePictures :: proc(t: ^testing.T) {
	targets := [common.VideoStreamKind]int{.Camera = 1000, .Screen = 3000, .ScreenSound = 0}
	limits := common.VideoSessionLimits {
		maxPacketsPerSecond = 500,
		maxKbps             = 3000,
	}
	packets, bytes := videoSessionPaceRates(limits)
	without := videoSessionFitTargets(targets, packets, bytes)
	with := videoSessionFitTargets(targets, packets, bytes, soundRates(128, true, true))
	for kind in VIDEO_PICTURE_KINDS {
		testing.expectf(
			t,
			with[kind] > 0 && with[kind] < without[kind],
			"%v: %d with sound, %d without",
			kind,
			with[kind],
			without[kind],
		)
	}
	// What the pictures give up is what the sound takes, but for the part that they never use.
	given := f64(without[.Camera] + without[.Screen] - with[.Camera] - with[.Screen])
	rates := soundRates(128, true, true)
	taken := rates.bytes * 8 / 1000 * VIDEO_SESSION_TARGET_SHARE
	testing.expectf(t, abs(given - taken) <= 2, "the pictures gave %.1f for %.1f", given, taken)
	// With room for all of it nobody gives up anything.
	packets, bytes = videoSessionPaceRates({maxPacketsPerSecond = 5000, maxKbps = 40_000})
	roomy := videoSessionFitTargets(targets, packets, bytes, rates)
	testing.expect_value(t, roomy, targets)
}

// ── Frames and time stamps ────────────────────────────────────────

@(private = "file")
SOUND_TEST_ORIGIN_NS :: i64(5_000_000_000)

// Stamps count from the session's start, go on by 20 ms with each frame, and jump where the
// computer played nothing; a few ms of the capture's own trembling do not show.
@(test)
testSoundFramerStampsFrames :: proc(t: ^testing.T) {
	ring := new(SoundRing)
	defer free(ring)
	framer := new(SoundFramer)
	defer free(framer)
	framer.originNS = SOUND_TEST_ORIGIN_NS
	MS :: i64(1_000_000)
	piece: [480 * SOUND_CHANNELS]f32
	for &sample in piece {
		sample = 0.25
	}
	stampNS := SOUND_TEST_ORIGIN_NS + 3000 * MS
	TICKS_PER_MS :: i64(common.VIDEO_TIMESTAMP_RATE / 1000)
	// 300 ms with up to 9 ms of trembling.
	for index in 0 ..< 30 {
		trembling := i64(index % 4) * 3 * MS
		SoundRing_push(ring, piece[:], stampNS + i64(index) * 10 * MS + trembling)
	}
	nowNS := stampNS + 300 * MS
	for frame in 0 ..< 15 {
		testing.expect(t, SoundFramer_next(framer, ring, nowNS), "expected a whole frame")
		want := (3000 + i64(frame) * 20) * TICKS_PER_MS
		testing.expect_value(t, framer.timestamp, want)
	}
	testing.expect(t, !SoundFramer_next(framer, ring, nowNS), "expected no more")
	// Half a frame, and the next piece is from 40 ms later: that half goes out with silence.
	stampNS += 300 * MS
	nowNS += 60 * MS
	SoundRing_push(ring, piece[:], stampNS)
	testing.expect(t, !SoundFramer_next(framer, ring, nowNS), "expected to wait for the other half")
	SoundRing_push(ring, piece[:], stampNS + 50 * MS)
	SoundRing_push(ring, piece[:], stampNS + 60 * MS)
	testing.expect(t, SoundFramer_next(framer, ring, nowNS), "expected the half frame")
	testing.expect_value(t, framer.timestamp, 3300 * TICKS_PER_MS)
	testing.expect_value(t, framer.samples[480 * SOUND_CHANNELS - 1], 0.25)
	testing.expect_value(t, framer.samples[480 * SOUND_CHANNELS], 0)
	testing.expect(t, SoundFramer_next(framer, ring, nowNS), "expected the frame after the gap")
	testing.expect_value(t, framer.timestamp, 3350 * TICKS_PER_MS)
	testing.expect_value(t, framer.samples[SOUND_FRAME_SAMPLES * SOUND_CHANNELS - 1], 0.25)
}

// A computer that falls quiet delivers nothing at all. What is left of its sound goes out then, and
// one frame of silence, as soon as the next piece is overdue, and nothing after that. How long a
// piece takes is known from the last one: a capture with long ones is not cut to pieces.
@(test)
testSoundFramerEndsASoundByItself :: proc(t: ^testing.T) {
	MS :: i64(1_000_000)
	TICKS_PER_MS :: i64(common.VIDEO_TIMESTAMP_RATE / 1000)
	Case :: struct {
		pieceMS: int,
		pieces:  int,
		// What is left after the whole frames.
		restMS:  int,
	}
	for testCase in ([?]Case{{10, 51, 10}, {10, 50, 0}, {170, 3, 10}, {2, 7, 14}}) {
		ring := new(SoundRing)
		defer free(ring)
		framer := new(SoundFramer)
		defer free(framer)
		framer.originNS = SOUND_TEST_ORIGIN_NS
		piece := make([]f32, testCase.pieceMS * 48 * SOUND_CHANNELS)
		defer delete(piece)
		for &sample in piece {
			sample = 0.25
		}
		// Each piece is there when it ends, and up to 30 ms late.
		lengthNS := i64(testCase.pieceMS) * MS
		startNS := SOUND_TEST_ORIGIN_NS + 1000 * MS
		nowNS := startNS
		frames := 0
		for index in 0 ..< testCase.pieces {
			arrivesNS := startNS + i64(index + 1) * lengthNS + i64(index % 2) * 30 * MS
			for ; nowNS < arrivesNS; nowNS += MS {
				for SoundFramer_next(framer, ring, nowNS) {
					frames += 1
				}
			}
			SoundRing_push(ring, piece, startNS + i64(index) * lengthNS)
		}
		for SoundFramer_next(framer, ring, nowNS) {
			frames += 1
		}
		totalMS := testCase.pieceMS * testCase.pieces
		testing.expectf(t, frames == totalMS / 20, "%v: %d whole frames", testCase, frames)

		endNS := nowNS + lengthNS + SOUND_QUIET_NS
		for ; nowNS <= endNS; nowNS += MS {
			early := SoundFramer_next(framer, ring, nowNS)
			testing.expectf(t, !early, "%v: cut off before the next one was due", testCase)
		}
		if testCase.restMS > 0 {
			testing.expectf(t, SoundFramer_next(framer, ring, nowNS), "%v: the rest stayed", testCase)
			last := testCase.restMS * 48 * SOUND_CHANNELS - 1
			testing.expect_value(t, framer.samples[last], 0.25)
			testing.expect_value(t, framer.samples[last + 1], 0)
			testing.expect_value(t, framer.timestamp, i64(1000 + frames * 20) * TICKS_PER_MS)
			frames += 1
		}
		testing.expectf(t, SoundFramer_next(framer, ring, nowNS), "%v: no silence", testCase)
		testing.expect(t, soundIsSilent(framer.samples[:]), "expected silence")
		testing.expect_value(t, framer.timestamp, i64(1000 + frames * 20) * TICKS_PER_MS)
		for _ in 0 ..< 100 {
			nowNS += 10 * MS
			testing.expect(t, !SoundFramer_next(framer, ring, nowNS), "nothing more may come")
		}
		// The next sound has the time at which it began.
		stampNS := nowNS - 20 * MS
		for at := i64(0); at < 20 * MS; at += lengthNS {
			SoundRing_push(ring, piece, stampNS + at)
		}
		testing.expect(t, SoundFramer_next(framer, ring, nowNS), "expected the next sound")
		want := (stampNS - SOUND_TEST_ORIGIN_NS) / MS * TICKS_PER_MS
		testing.expect_value(t, framer.timestamp, want)
		testing.expect_value(t, framer.samples[0], 0.25)
	}
}

// ── What is sent ──────────────────────────────────────────────────

// One datagram of sound as the server opened it.
SoundTestSent :: struct {
	atNS:     i64,
	number:   u32,
	stamp:    u32,
	flags:    u8,
	length:   int,
	payload:  [common.VIDEO_SOUND_PACKET_MAX_BYTES + common.VIDEO_E2EE_OVERHEAD]u8,
}

// Written by the stub, under videoDatagramSendBridgeTestMutex.
@(private = "file")
soundTestSent: [dynamic]SoundTestSent
@(private = "file")
soundTestServer: ^common.TransportState
@(private = "file")
soundTestNowNS: i64
@(private = "file")
soundTestUnexpected: int

@(private = "file")
soundTestSendStub :: proc(transport: ^ClientServerTransport, datagram: []u8) -> bool {
	opened: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	length, openResult := common.openVideoDatagram(
		&soundTestServer.videoReceive,
		soundTestServer.sessionID,
		datagram,
		opened[:],
	)
	if openResult != .Ok {
		soundTestUnexpected += 1
		return false
	}
	fragment, decodeResult := common.decodeClientVideoFragment(opened[:length])
	if decodeResult != .Ok ||
	   fragment.kind != .ScreenSound ||
	   fragment.codec != .Opus ||
	   fragment.fragmentCount != 1 {
		soundTestUnexpected += 1
		return false
	}
	sent := SoundTestSent {
		atNS   = soundTestNowNS,
		number = fragment.frameNumber,
		stamp  = fragment.timestamp,
		flags  = fragment.flags,
		length = len(fragment.payload),
	}
	copy(sent.payload[:], fragment.payload)
	append(&soundTestSent, sent)
	return true
}

// A sharer's client whose send thread the test steps.
SoundTestSharer :: struct {
	config:    Config,
	transport: ClientServerTransport,
	server:    common.TransportState,
	session:   ^VideoSession,
	sender:    ^SoundSender,
	nowNS:     i64,
}

SOUND_TEST_SHARER_USER_ID :: 9
SOUND_TEST_ROOM_ID :: 6

// Takes videoDatagramSendBridgeTestMutex until the test's end.
SoundTestSharer_init :: proc(
	sharer: ^SoundTestSharer,
	t: ^testing.T,
	sealed: bool,
	source: string,
) {
	testHoldLock(t, &videoDatagramSendBridgeTestMutex, testVideoDatagramRestore)
	sharer.config, sharer.transport, sharer.server = testVideoTransportPair(405)
	session := new(VideoSession)
	sharer.session = session
	session.transport = &sharer.transport
	session.roomID = SOUND_TEST_ROOM_ID
	session.startNS = SOUND_TEST_ORIGIN_NS
	session.encryption.enabled = sealed
	session.encryption.selfUserID = SOUND_TEST_SHARER_USER_ID
	if sealed {
		VideoKeyTable_setSendKey(&session.keys, testVideoVoiceKey(1, 0x11))
	}
	sharer.transport.video = {
		session           = session,
		roomID            = SOUND_TEST_ROOM_ID,
		sessionGeneration = 1,
	}
	soundTestServer = &sharer.server
	soundTestSent = nil
	soundTestUnexpected = 0
	videoDatagramSendBridge = soundTestSendStub

	sharer.nowNS = SOUND_TEST_ORIGIN_NS + 3_000_000_000
	sharer.sender = new(SoundSender)
	spec, specOK := soundParseSourceSpec(source)
	assert(specOK, source)
	assert(SoundSender_init(sharer.sender, session, spec), "no randomness")
	assert(SoundSender_open(sharer.sender), soundProblemText(sharer.sender.capture.problem))
}

SoundTestSharer_deinit :: proc(sharer: ^SoundTestSharer) {
	SoundSender_finish(sharer.sender)
	free(sharer.sender)
	sharer.transport.video = {}
	VideoKeyTable_wipe(&sharer.session.keys)
	free(sharer.session)
	ClientServerTransport_deinit(&sharer.transport)
	Config_deinit(&sharer.config)
	delete(soundTestSent)
	soundTestSent = nil
}

// The send thread's turns for durationMS, and what went out in them.
SoundTestSharer_run :: proc(sharer: ^SoundTestSharer, durationMS: int) -> []SoundTestSent {
	first := len(soundTestSent)
	for endNS := sharer.nowNS + i64(durationMS) * 1_000_000; sharer.nowNS < endNS; {
		sharer.nowNS += i64(SOUND_SEND_INTERVAL)
		soundTestNowNS = sharer.nowNS
		SoundSource_poll(&sharer.sender.source, sharer.nowNS)
		SoundSender_step(sharer.sender, sharer.nowNS)
	}
	return soundTestSent[first:]
}

// Each frame goes out twice with the same bytes, which were sealed once, the second time about
// 20 ms later and before the next one. Nothing marks the copy. Without room for it each goes once.
@(test)
testSoundSenderSendsEachFrameTwice :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	for sealed in ([2]bool{false, true}) {
		sharer := new(SoundTestSharer)
		defer free(sharer)
		SoundTestSharer_init(sharer, t, sealed, "tone:440:660")
		sent := SoundTestSharer_run(sharer, 200)
		testing.expect_value(t, len(sent), 0) // the server has not answered yet
		SoundSender_setTarget(sharer.sender, 128, true, false)
		sent = SoundTestSharer_run(sharer, 2000)
		testing.expect_value(t, soundTestUnexpected, 0)
		testing.expect(t, len(sent) >= 198 && len(sent) <= 201, "expected 100 frames twice")
		flags: u8 = sealed ? common.VIDEO_FRAGMENT_FLAG_SEALED : 0
		length := 320 + (sealed ? common.VIDEO_E2EE_OVERHEAD : 0)
		for &datagram, index in sent {
			testing.expect_value(t, datagram.number, u32(index / 2))
			testing.expect_value(t, datagram.flags, flags)
			testing.expect_value(t, datagram.length, length)
			if index % 2 == 1 {
				original := &sent[index - 1]
				testing.expect(t, datagram.payload == original.payload, "the copy differs")
				testing.expect_value(t, datagram.stamp, original.stamp)
				later := datagram.atNS - original.atNS
				testing.expectf(t, later >= 15e6 && later <= 25e6, "the copy came %d ns later", later)
			} else if index > 0 {
				testing.expect_value(t, datagram.stamp - sent[index - 2].stamp, SOUND_FRAME_TICKS)
			}
		}
		// The source began 3 s after the session, and 200 ms of it were not sent.
		firstMS := f64(sent[0].stamp) / SOUND_TICKS_PER_MS
		testing.expectf(t, firstMS >= 3180 && firstMS <= 3205, "the first stamp is %.1f ms", firstMS)
		// Without the copies, from the next frame on.
		SoundSender_setTarget(sharer.sender, 128, false, false)
		_ = SoundTestSharer_run(sharer, 40)
		once := SoundTestSharer_run(sharer, 1000)
		testing.expectf(t, len(once) >= 49 && len(once) <= 51, "%d datagrams", len(once))
		stats := SoundSender_stats(sharer.sender)
		testing.expect_value(t, stats.sendsFailed + stats.encodeErrors + stats.framesTooFast, 0)
		testing.expectf(t, stats.framesPaused >= 9 && stats.framesPaused <= 10, "%v", stats)
		SoundTestSharer_deinit(sharer)
		testReleaseLock(t, &videoDatagramSendBridgeTestMutex)
	}
}

// check.sh runs this one in a HAYCHAT_TEST_FAULTS build: what dev/sound-proof.sh loses on the way
// to the server (`sound-loss`), and the packet that it must not find in what went over the network.
@(test)
testSoundFaultsLoseSomeOfWhatIsSent :: proc(t: ^testing.T) {
	when HAYCHAT_TEST_FAULTS {
		if !voiceTestOpusAvailable(t) {
			return
		}
		sharer := new(SoundTestSharer)
		defer free(sharer)
		SoundTestSharer_init(sharer, t, false, "tone:440:660")
		defer SoundTestSharer_deinit(sharer)
		SoundSender_setTarget(sharer.sender, 128, true, false)
		sent := SoundTestSharer_run(sharer, 1000)
		stats := SoundSender_stats(sharer.sender)
		testing.expect_value(t, stats.framesLost + stats.copiesLost, 0)
		last := &sent[len(sent) - 1]
		beginning: u64be
		copy(mem.ptr_to_bytes(&beginning), last.payload[:])
		testing.expect_value(t, stats.lastPacket, u64(beginning))

		videoFaultsSetSoundLoss(&sharer.transport.videoFaults, 0.05)
		SoundSender_setTarget(sharer.sender, 128, true, false)
		before := len(soundTestSent)
		_ = SoundTestSharer_run(sharer, 60_000)
		stats = SoundSender_stats(sharer.sender)
		lost := [2]u64{stats.framesLost, stats.copiesLost}
		for count in lost {
			testing.expectf(t, count >= 100 && count <= 200, "%v of 3000 each are lost", lost)
		}
		arrived: map[u32]bool
		defer delete(arrived)
		for datagram in soundTestSent[before:] {
			arrived[datagram.number] = true
		}
		// Gone are only the frames that were lost both times, one in 400.
		gone := 3000 - len(arrived)
		testing.expectf(t, gone >= -1 && gone <= 20, "%d of 3000 frames never went out", gone)
	} else {
		_ = t
	}
}

// Both of the session's pacers count what sound sends, so that the pictures make room, and sound
// itself does not wait for them.
@(test)
testSoundSenderIsPaidForByThePictures :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, true, "tone:440:660")
	defer SoundTestSharer_deinit(sharer)
	session := sharer.session
	session.packetsPerSecond = 400
	session.bytesPerSecond = 100_000
	// A picture has just used up both.
	session.packetPacer = {initialized = true, tokens = 0, lastNS = sharer.nowNS}
	session.bytePacer = {initialized = true, tokens = 0, lastNS = sharer.nowNS}
	SoundSender_setTarget(sharer.sender, 128, true, false)
	sent := SoundTestSharer_run(sharer, 500)
	testing.expectf(t, len(sent) >= 47 && len(sent) <= 51, "%d datagrams", len(sent))
	waitNS := VideoPacer_waitNS(&session.packetPacer, sharer.nowNS, session.packetsPerSecond, 200)
	testing.expectf(t, waitNS > 0, "the packets of sound were not counted: %v", session.packetPacer)
	expected := 100_000 * 0.5 - f64(len(sent)) * 383
	_ = VideoPacer_waitNS(&session.bytePacer, sharer.nowNS, session.bytesPerSecond, 0) // refills
	left := session.bytePacer.tokens
	testing.expectf(t, abs(left - expected) < 1, "%.0f bytes are left, not %.0f", left, expected)
}

// After a second of complete silence nothing goes out. The sound after it has the stamp of when it
// was captured.
@(test)
testSoundSenderLeavesSilenceOut :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	dir := configTestCreateTempDir("haychat_sound_silence")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "in.f32"})
	// Half a second of sound, 3 s of silence, half a second of sound.
	samples := make([]f32, 4 * SOUND_SAMPLE_RATE * SOUND_CHANNELS)
	defer delete(samples)
	for &sample, index in samples {
		at := index / SOUND_CHANNELS
		if at < SOUND_SAMPLE_RATE / 2 || at >= 7 * SOUND_SAMPLE_RATE / 2 {
			sample = at / 40 % 2 == 0 ? 0.3 : -0.3
		}
	}
	written := os.write_entire_file(path, mem.slice_to_bytes(samples)) == nil
	testing.expect(t, written, "expected to write the sound")
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(
		sharer,
		t,
		false,
		fmt.tprintf("file:%s", path),
	)
	defer SoundTestSharer_deinit(sharer)
	SoundSender_setTarget(sharer.sender, 128, true, false)
	first := SoundTestSharer_run(sharer, 1550)
	testing.expectf(t, len(first) >= 149 && len(first) <= 152, "%d datagrams", len(first))
	last := first[len(first) - 1]
	silent := SoundTestSharer_run(sharer, 1900)
	testing.expectf(t, len(silent) <= 4, "%d datagrams of silence", len(silent))
	if len(silent) > 0 {
		last = silent[len(silent) - 1]
	}
	again := SoundTestSharer_run(sharer, 400)
	testing.expectf(t, len(again) > 30, "%d datagrams after the silence", len(again))
	next := again[0]
	testing.expect_value(t, next.number, last.number + 1)
	// From 1.5 s, where the second of silence ended, to 3.5 s.
	gapMS := f64(next.stamp - last.stamp) / SOUND_TICKS_PER_MS
	testing.expectf(t, abs(gapMS - 2000) <= 25, "a step of %.1f ms in the stamps", gapMS)
	testing.expect(t, SoundSender_stats(sharer.sender).framesSilent >= 98, "counted")
}

// While nobody listens the capture goes on and nothing is encoded; the numbers do not go on. So it
// is without a key in an encrypted room.
@(test)
testSoundSenderWaitsForListenersAndKeys :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, true, "tone:440:660")
	defer SoundTestSharer_deinit(sharer)
	sender := sharer.sender
	VideoKeyTable_clearSendKey(&sharer.session.keys)
	SoundSender_setTarget(sender, 64, true, false)
	testing.expect_value(t, len(SoundTestSharer_run(sharer, 500)), 0)
	stats := SoundSender_stats(sender)
	testing.expectf(t, stats.framesNoKey >= 24, "%d frames without a key", stats.framesNoKey)
	VideoKeyTable_setSendKey(&sharer.session.keys, testVideoVoiceKey(1, 0x11))
	sent := SoundTestSharer_run(sharer, 500)
	testing.expect(t, len(sent) >= 48 && sent[0].number == 0, "expected sound with the key")
	lastNumber := sent[len(sent) - 1].number
	SoundSender_setTarget(sender, 64, true, true)
	paused := SoundTestSharer_run(sharer, 3000)
	testing.expectf(t, len(paused) <= 1, "%d datagrams while nobody listens", len(paused))
	testing.expect_value(t, sender.capture.rings[.Send].dropped, 0)
	SoundSender_setTarget(sender, 64, true, false)
	sent = SoundTestSharer_run(sharer, 100)
	testing.expect_value(t, sent[0].number, lastNumber + 1)
}

// A capture whose clock runs much too fast cannot make this client send more than the relay lets
// through, and another bitrate changes the packets.
@(test)
testSoundSenderKeepsToFiftyFrames :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, false, "none")
	defer SoundTestSharer_deinit(sharer)
	sender := sharer.sender
	SoundSender_setTarget(sender, 128, true, false)
	piece: [480 * SOUND_CHANNELS]f32
	for &sample, index in piece {
		sample = index / 80 % 2 == 0 ? 0.3 : -0.3
	}
	sent := 0
	SECONDS :: 10
	for turn in 0 ..< SECONDS * 200 {
		// 12 ms of sound in each 10 ms.
		if turn % 2 == 0 {
			SoundCapture_push(&sender.capture, piece[:], sharer.nowNS)
			if turn % 10 == 0 {
				SoundCapture_push(&sender.capture, piece[:], sharer.nowNS)
			}
		}
		sent += len(SoundTestSharer_run(sharer, 5))
	}
	frames := sent / 2
	most := int((SECONDS + 1) * SOUND_SEND_FRAMES_PER_SECOND)
	testing.expectf(t, frames <= most && frames > 50 * SECONDS, "%d frames went out", frames)
	testing.expect(t, SoundSender_stats(sender).framesTooFast > 0, "expected some to be left out")

	SoundSender_setTarget(sender, 64, true, false)
	_ = SoundTestSharer_run(sharer, 100) // with the end of that sound
	SoundCapture_push(&sender.capture, piece[:], sharer.nowNS)
	SoundCapture_push(&sender.capture, piece[:], sharer.nowNS + 10_000_000)
	smaller := SoundTestSharer_run(sharer, 5)
	testing.expect(t, len(smaller) == 1 && smaller[0].length == 160, "expected 64 kbit/s")
}

// The thread: it opens, says so, and ends when asked, also for a source that cannot open.
@(test)
testSoundSenderStartsAndStops :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	Case :: struct {
		source:  string,
		problem: SoundProblem,
	}
	cases := [?]Case {
		{"tone:440", .None},
		{"file:/nowhere/at/all.f32", .CaptureEnded},
		{"system", soundSystemProblem()},
	}
	for testCase in cases {
		session := new(VideoSession)
		defer free(session)
		sender := new(SoundSender)
		defer free(sender)
		spec, _ := soundParseSourceSpec(testCase.source)
		if spec.kind == .System && testCase.problem == .None {
			continue // never this computer's own sound in a test
		}
		testing.expect(t, SoundSender_init(sender, session, spec), "randomness")
		testing.expect(t, SoundSender_start(sender), "expected a thread")
		for !SoundSender_isOpen(sender) && SoundCapture_problem(&sender.capture) == .None {
			time.sleep(time.Millisecond)
		}
		SoundSender_stop(sender)
		testing.expect_value(t, SoundCapture_problem(&sender.capture), testCase.problem)
		testing.expect_value(t, SoundSender_isOpen(sender), testCase.problem == .None)
	}
}

// Another frame than the last one that was encoded is decoded as it is: the encoder starts over
// after what it did not see.
@(test)
testSoundSendsStereo :: proc(t: ^testing.T) {
	if !voiceTestOpusAvailable(t) {
		return
	}
	sharer := new(SoundTestSharer)
	defer free(sharer)
	SoundTestSharer_init(sharer, t, false, "tone:440:660")
	defer SoundTestSharer_deinit(sharer)
	SoundSender_setTarget(sharer.sender, 128, false, false)
	sent := SoundTestSharer_run(sharer, 1000)
	decoder, _ := opus.createDecoder(SOUND_SAMPLE_RATE, SOUND_CHANNELS)
	defer opus.destroyDecoder(decoder)
	sides: [SOUND_CHANNELS][dynamic]f32
	defer for side in sides {
		delete(side)
	}
	pcm: [SOUND_FRAME_SAMPLES * SOUND_CHANNELS]f32
	for &datagram in sent {
		decoded := opus.decodeFloat(
			decoder,
			datagram.payload[:datagram.length],
			pcm[:],
			channels = SOUND_CHANNELS,
		)
		testing.expect_value(t, int(decoded), SOUND_FRAME_SAMPLES)
		for sample, index in pcm {
			append(&sides[index % SOUND_CHANNELS], sample)
		}
	}
	soundTestExpectSides(t, sides[0][:], sides[1][:], "decoded")
}
