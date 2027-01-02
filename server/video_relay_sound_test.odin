package server

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:testing"
import "core:time"

// The sound of a shared screen in the relay (protocol 61, #226,
// docs/plan/2027-01-02-shared-sound.md 3). The peers, the sink and the clock are
// video_relay_test.odin's, the NACKs video_relay_repair_test.odin's.

// The window against a plain list of what was seen: every answer and every loss.
@(test)
testVideoRelaySoundWindowMatchesAList :: proc(t: ^testing.T) {
	FRAMES :: 600
	// How far a frame may jump ahead: inside the window, past it, and both at its edge.
	jumps := [?]int{2, 8, VIDEO_RELAY_SOUND_WINDOW + 3, 200}
	for jump in jumps {
		for start in ([]int{0, 5, 100}) {
			window: VideoRelaySoundWindow
			seen: [FRAMES]bool
			top, lost := -1, 0
			frame := start
			for frame < FRAMES {
				// Every second one is an older frame, or the one that just came.
				expectedNew := top < 0 || frame > top || top - frame < 64 && !seen[frame]
				isNew := VideoRelaySoundWindow_isNew(window, u32(frame))
				if !testing.expectf(
					t,
					isNew == expectedNew,
					"jump %d from %d: frame %d at top %d: expected new %v",
					jump,
					start,
					frame,
					top,
					expectedNew,
				) {
					return
				}
				if isNew {
					lost += int(VideoRelaySoundWindow_add(&window, u32(frame)))
					seen[frame] = true
					top = max(top, frame)
				}
				expectedLost := 0
				for index in start ..= top - VIDEO_RELAY_SOUND_WINDOW {
					expectedLost += int(!seen[index])
				}
				if !testing.expectf(
					t,
					lost == expectedLost,
					"jump %d from %d: top %d: expected %d lost, got %d",
					jump,
					start,
					top,
					expectedLost,
					lost,
				) {
					return
				}
				frame = top + 1 + rand.int_max(jump)
				if rand.int_max(2) == 0 {
					frame = max(0, top - rand.int_max(70))
				}
			}
		}
	}
}

@(private = "file")
SOUND :: common.VideoStreamKind.ScreenSound

@(private = "file")
soundTestRoute :: proc(
	relay: ^VideoRelay,
	viewers: []VideoRelayTestViewer,
	maxBytesPerSecond := 24_000, // what the router gives 128 kbps
	encrypted := false,
	session := VIDEO_RELAY_TEST_SESSION_A,
) {
	stream := videoRelayTestStream(
		1,
		101,
		SOUND,
		session = session,
		maxBytesPerSecond = maxBytesPerSecond,
		codec = .Opus,
	)
	videoRelayTestRoute(relay, {1, 2, 3}, {stream}, viewers, encrypted = encrypted)
}

@(private = "file")
soundTestSend :: proc(setup: ^VideoNackTestSetup, frame: u32, length := 320) {
	videoRelayTestSend1(
		&setup.relay,
		&setup.a,
		{frame = frame, kind = SOUND, length = length},
	)
}

// No gate and no layers: whoever listens gets the next frame, and nobody else gets any.
@(test)
testVideoRelaySoundHasNoGateAndNoLayers :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	soundTestRoute(relay, {})
	soundTestSend(&setup, 7)
	testing.expect_value(t, len(sink.sent), 0)
	testing.expect_value(t, relay.stats.fragmentsAccepted, 1)

	soundTestRoute(relay, {{peerId = 2}})
	soundTestSend(&setup, 8)
	got := videoRelayTestTake(sink, &setup.b)
	testing.expect_value(t, videoRelayTestFrames(got[:]), "8.0")
	testing.expect_value(
		t,
		got[0],
		VideoRelayTestReceived {
			frame = 8,
			senderUserId = 101,
			kind = SOUND,
			first = 0x55,
			length = 320,
		},
	)
	testing.expect_value(t, len(sink.sent), 0)
	testing.expect(t, relay.stats.gateSkips == 0 && relay.stats.layerSkips == 0, "nothing held")
}

// The copy of a frame ends at the relay, costs the stream's byte bucket nothing and is no drop: the
// sender is told of its drops every second (#232).
@(test)
testVideoRelaySoundForwardsAFrameOnce :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	// Room for ten frames of 320 bytes and 49 of headers, and not for eleven.
	soundTestRoute(relay, {{peerId = 2}, {peerId = 3}}, maxBytesPerSecond = 3700)
	for frame in u32(0) ..< 10 {
		soundTestSend(&setup, frame)
		if frame > 0 { // as the sender does, one frame later
			soundTestSend(&setup, frame - 1)
		}
	}
	soundTestSend(&setup, 9)
	for client in ([]^VideoRelayTestClient{&setup.b, &setup.c}) {
		got := videoRelayTestTake(sink, client)
		testing.expect_value(
			t,
			videoRelayTestFrames(got[:]),
			"0.0,1.0,2.0,3.0,4.0,5.0,6.0,7.0,8.0,9.0",
		)
	}
	testing.expect_value(t, relay.stats.soundCopies, 10)
	testing.expect_value(t, relay.stats.fragmentsAccepted, 10)
	testing.expect_value(t, relay.stats.drops, [VideoRelayDropReason]u64{})

	// A frame the bucket refused is not one that was seen: its copy may still come through.
	soundTestSend(&setup, 10)
	testing.expect_value(t, relay.stats.drops[.StreamRateLimited], 1)
	sink.nowNanos += i64(time.Second)
	soundTestSend(&setup, 10)
	got := videoRelayTestTake(sink, &setup.b)
	testing.expect_value(t, videoRelayTestFrames(got[:]), "10.0")
	testing.expect_value(t, relay.stats.soundCopies, 10)
}

// A frame that comes after a newer one is forwarded to everybody who listens, cached and repaired.
// One whose place in the window is gone is not.
@(test)
testVideoRelaySoundForwardsLateFrames :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	soundTestRoute(relay, {{peerId = 2}, {peerId = 3}}, maxBytesPerSecond = 1_000_000)
	for frame in ([]u32{100, 104, 101, 163, 102, 164, 99}) {
		soundTestSend(&setup, frame)
	}
	for client in ([]^VideoRelayTestClient{&setup.b, &setup.c}) {
		got := videoRelayTestTake(sink, client)
		testing.expect_value(
			t,
			videoRelayTestFrames(got[:]),
			"100.0,104.0,101.0,163.0,102.0,164.0",
		)
	}
	videoNackTestSend(relay, &setup.b, 101, {{101, 0}, {102, 0}, {103, 0}}, kind = SOUND)
	got := videoRelayTestTake(sink, &setup.b)
	testing.expect_value(t, videoRelayTestFrames(got[:]), "101.0,102.0")
	testing.expect_value(t, got[0].flags, VRT_RESENT)
	testing.expect_value(t, len(sink.sent), 0) // C did not ask
	testing.expect_value(t, relay.stats.repairSkips[.NotForwarded], 0)
	testing.expect_value(t, relay.stats.repairSkips[.NotCached], 1)
	// Who does not listen gets no repair either.
	soundTestRoute(relay, {{peerId = 3}}, maxBytesPerSecond = 1_000_000)
	videoNackTestSend(relay, &setup.b, 101, {{101, 0}}, kind = SOUND)
	testing.expect_value(t, len(sink.sent), 0)
	testing.expect_value(t, relay.stats.nackDrops[.NotWatching], 1)
}

// A frame counts as lost once, when its number leaves the window, and one that came late never.
@(test)
testVideoRelaySoundCountsLossAfterTheWindow :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay := &setup.relay
	soundTestRoute(relay, {{peerId = 2}}, maxBytesPerSecond = 1_000_000)
	stream := &relay.rooms[VIDEO_RELAY_TEST_ROOM].streams[0]
	for frame in u32(0) ..= 64 {
		if frame != 1 && frame != 2 {
			soundTestSend(&setup, frame)
		}
	}
	testing.expect_value(t, stream.counters.fragmentsLost, 0)
	soundTestSend(&setup, 2) // late
	soundTestSend(&setup, 65) // and with that 1 is gone
	testing.expect_value(t, stream.counters.fragmentsLost, 1)
	soundTestSend(&setup, 66)
	testing.expect_value(t, stream.counters.fragmentsLost, 1)
	// A route that keeps the stream keeps its window, and another session has one of its own.
	soundTestRoute(relay, {{peerId = 2}, {peerId = 3}}, maxBytesPerSecond = 1_000_000)
	soundTestSend(&setup, 66)
	testing.expect_value(t, relay.stats.soundCopies, 1)
	soundTestRoute(relay, {{peerId = 2}}, session = VIDEO_RELAY_TEST_SESSION_B)
	soundTestSend(&setup, 3)
	testing.expect_value(t, relay.stats.soundCopies, 1)
}

// At the least that an admin may set there is room for repairs beside the sound, also in an
// encrypted room: what the relay may send a listener is 1.5 times the payload.
@(test)
testVideoRelaySoundHasRoomForRepairs :: proc(t: ^testing.T) {
	Case :: struct {
		kbps, repairs: int,
	}
	for item in ([]Case{{64, 2}, {128, 10}}) {
		setup: VideoNackTestSetup
		videoNackTestInit(&setup)
		defer videoNackTestDeinit(&setup)
		relay, sink := &setup.relay, &setup.sink
		soundTestRoute(
			relay,
			{{peerId = 2}},
			maxBytesPerSecond = item.kbps * 1000 / 8 * 3 / 2,
			encrypted = true,
		)
		length := item.kbps * 1000 / 8 / 50 + common.VIDEO_E2EE_OVERHEAD
		SECONDS :: 20
		for frame in u32(0) ..< SECONDS * 50 {
			sink.nowNanos += i64(20 * time.Millisecond)
			videoRelayTestSend1(
				relay,
				&setup.a,
				{
					frame = frame,
					kind = SOUND,
					flags = VRT_SEALED,
					first = u8(common.VIDEO_E2EE_VERSION),
					length = length,
				},
			)
			clear(&sink.sent)
			if int(frame) % 50 < item.repairs {
				videoNackTestSend(relay, &setup.b, 101, {{frame, 0}}, kind = SOUND)
				clear(&sink.sent)
			}
		}
		testing.expect_value(t, relay.stats.drops, [VideoRelayDropReason]u64{})
		testing.expectf(
			t,
			relay.stats.fragmentsResent == u64(SECONDS * item.repairs),
			"%d kbps: expected %d repairs a second, got %d in %d s (%v)",
			item.kbps,
			item.repairs,
			relay.stats.fragmentsResent,
			SECONDS,
			relay.stats.repairSkips,
		)
	}
}

// The stream's bucket pays for what goes out to one listener, headers too. What an honest sender
// sends still fits at every bitrate, sealed or not: 50 frames a second, a whole second of them at
// once after a pause of one, and then bunches of 10 that come 200 ms late.
@(test)
testVideoRelaySoundFitsItsBucket :: proc(t: ^testing.T) {
	for kbps in ([]int{common.VIDEO_SETTINGS_SOUND_KBPS_MIN, 128, 256}) {
		for encrypted in ([2]bool{false, true}) {
			setup: VideoNackTestSetup
			videoNackTestInit(&setup)
			defer videoNackTestDeinit(&setup)
			relay, sink := &setup.relay, &setup.sink
			rate := kbps * 1000 / 8 * 3 / 2 // as videoStreamMaxBytesPerSecond
			soundTestRoute(
				relay,
				{{peerId = 2}},
				maxBytesPerSecond = rate,
				encrypted = encrypted,
			)
			spec := VideoRelayTestFrame {
				kind   = SOUND,
				length = kbps * 1000 / 8 / common.VIDEO_SOUND_FRAMES_PER_SECOND,
			}
			if encrypted {
				spec.flags = VRT_SEALED
				spec.first = u8(common.VIDEO_E2EE_VERSION)
				spec.length += common.VIDEO_E2EE_OVERHEAD
			}
			// count frames that were made since the last ones, all at once.
			bunch :: proc(setup: ^VideoNackTestSetup, spec: ^VideoRelayTestFrame, count: int) {
				setup.sink.nowNanos += i64(count) * i64(20 * time.Millisecond)
				for _ in 0 ..< count {
					videoRelayTestSend1(&setup.relay, &setup.a, spec^)
					spec.frame += 1
				}
			}
			for _ in 0 ..< 500 {
				bunch(&setup, &spec, 1)
			}
			bunch(&setup, &spec, 50)
			for _ in 0 ..< 50 {
				bunch(&setup, &spec, 10)
			}
			testing.expectf(
				t,
				relay.stats.drops == {} && len(sink.sent) == int(spec.frame),
				"%d kbps, encrypted %v: %d of %d frames went out, drops %v",
				kbps,
				encrypted,
				len(sink.sent),
				spec.frame,
				relay.stats.drops,
			)
		}
	}
}

// Many tiny frames cost a listener mostly headers. They get through up to the stream's rate, 1.5
// times the sound, which at 128 kbps is a quarter more than the budget planned with its headers.
@(test)
testVideoRelaySoundFloodStaysNearThePlan :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	RATE :: 24_000
	PLANNED :: (128 + common.VIDEO_SOUND_HEADERS_KBPS) * 1000 / 8
	soundTestRoute(relay, {{peerId = 2}}, maxBytesPerSecond = RATE)
	sentBytes :: proc(sink: ^VideoRelayTestSink) -> (bytes: int) {
		for entry in sink.sent {
			bytes += entry.length
		}
		clear(&sink.sent)
		return bytes
	}
	frame := u32(0)
	for _ in 0 ..< 3000 {
		soundTestSend(&setup, frame, length = 8)
		frame += 1
	}
	atOnce := sentBytes(sink)
	testing.expectf(
		t,
		atOnce > RATE - 100 && atOnce <= RATE,
		"expected one second's worth at once, %d bytes, got %d",
		RATE,
		atOnce,
	)
	// And it goes on: 2500 a second for five seconds.
	for second in 1 ..= 5 {
		for _ in 0 ..< 50 {
			sink.nowNanos += i64(20 * time.Millisecond)
			for _ in 0 ..< 50 {
				soundTestSend(&setup, frame, length = 8)
				frame += 1
			}
		}
		bytes := sentBytes(sink)
		testing.expectf(
			t,
			bytes <= PLANNED * 5 / 4,
			"second %d: a listener got %d bytes, %d were planned",
			second,
			bytes,
			PLANNED,
		)
	}
	testing.expect(t, relay.stats.drops[.StreamRateLimited] > 0, "expected refused frames")
}

// A keyframe empties the list of what was sent again to whom. Sound has none, so those who no
// longer listen are taken out of it with the next route.
@(test)
testVideoRelaySoundForgetsWhoLeft :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay := &setup.relay
	soundTestRoute(relay, {{peerId = 2}, {peerId = 3}})
	soundTestSend(&setup, 1)
	for client in ([]^VideoRelayTestClient{&setup.b, &setup.c}) {
		videoNackTestSend(relay, client, 101, {{1, 0}}, kind = SOUND)
	}
	repeats :: proc(relay: ^VideoRelay) -> int {
		stream := relay.rooms[VIDEO_RELAY_TEST_ROOM].streams[0]
		count := 0
		for cache in stream.caches.items[:stream.caches.count] {
			count += len(cache.repeats)
		}
		return count
	}
	testing.expect_value(t, repeats(relay), 2)
	soundTestRoute(relay, {{peerId = 3}})
	testing.expect_value(t, repeats(relay), 1)
}

// The header of a sound frame is checked like any other, and its codec belongs to its kind.
@(test)
testVideoRelaySoundRefusesPictureHeaders :: proc(t: ^testing.T) {
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	soundTestRoute(relay, {{peerId = 2}})
	good: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	n, ok := common.encodeClientVideoFragment(
		common.ClientVideoFragment {
			roomId = VIDEO_RELAY_TEST_ROOM,
			kind = SOUND,
			codec = .Opus,
			fragmentCount = 1,
			payload = []u8{1, 2, 3},
		},
		good[:],
	)
	testing.expect(t, ok, "expected the frame to encode")
	send :: proc(setup: ^VideoNackTestSetup, plaintext: []u8) {
		datagram: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
		length, sealed := common.sealVideoDatagram(
			&setup.a.transport.videoSend,
			setup.a.sessionID,
			plaintext,
			datagram[:],
		)
		assert(sealed, "expected the frame to seal")
		VideoRelay_handleDatagram(&setup.relay, 1, datagram[:length])
	}
	send(&setup, good[:n])
	testing.expect_value(t, len(sink.sent), 1)
	// Every byte of the header changed alone: none of these reaches the listener as sound with a
	// keyframe, a layer, a second fragment or another codec.
	// Each has a frame number of its own, or it would end as a copy whatever its header says.
	FRAME_NUMBER_AT :: 8
	frameNumber := u32(0)
	for index in 0 ..< n - 3 {
		if index >= FRAME_NUMBER_AT && index < FRAME_NUMBER_AT + 4 {
			continue // any number is a good one
		}
		for value in ([]u8{1, 2, 3, 0x20, 0x40, 0x80, 255}) {
			frameNumber += 1
			changed := good
			changed[FRAME_NUMBER_AT] = u8(frameNumber)
			changed[index] = value
			send(&setup, changed[:n])
		}
	}
	got := videoRelayTestTake(sink, &setup.b)
	for frame in got {
		testing.expectf(
			t,
			frame.kind == SOUND &&
			frame.flags & ~u8(VRT_RESENT) == 0 &&
			frame.layer == 0 &&
			frame.index == 0,
			"expected only whole sound frames, got %v",
			frame,
		)
	}
	testing.expect_value(t, relay.stats.soundCopies, 0)
	testing.expect(
		t,
		relay.stats.drops[.MalformedFragment] > 0 && relay.stats.drops[.UnknownCodec] > 0,
		fmt.tprintf("expected refusals, got %v", relay.stats.drops),
	)
}
