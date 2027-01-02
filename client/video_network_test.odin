#+feature dynamic-literals
package client

// Video networking and state (#207): loss tracking (reassembly and repair are in
// video_reassembly_test.odin), fragmenting, pacing, the derived keys, channel 3 send and receive
// against a server-side TransportState, the receive thread's NACKs, keyframe requests and
// receiver report, and State.video's subscriptions.

import "../common"
import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "vpx"

// ── Helpers ───────────────────────────────────────────────────────

videoControlSendBridgeTestMutex: sync.Mutex
VIDEO_CONTROL_TEST_CAPACITY :: 64
videoControlTestRequests: [VIDEO_CONTROL_TEST_CAPACITY]VideoControlRequest
// Receiver report entries copied out of the borrowed request.
videoControlTestEntries: [VIDEO_CONTROL_TEST_CAPACITY][4]common.VideoReceiverReportEntry
videoControlTestCount: int
videoControlTestLock: sync.Mutex

videoControlSendBridgeTestStub :: proc(
	transport: ^ClientServerTransport,
	request: VideoControlRequest,
) -> bool {
	sync.mutex_lock(&videoControlTestLock)
	defer sync.mutex_unlock(&videoControlTestLock)
	if videoControlTestCount < VIDEO_CONTROL_TEST_CAPACITY {
		stored := request
		count := copy(videoControlTestEntries[videoControlTestCount][:], request.reportEntries)
		stored.reportEntries = videoControlTestEntries[videoControlTestCount][:count]
		videoControlTestRequests[videoControlTestCount] = stored
	}
	videoControlTestCount += 1
	return true
}

@(private = "file")
testVideoControlUseStub :: proc() {
	sync.mutex_lock(&videoControlTestLock)
	videoControlTestCount = 0
	sync.mutex_unlock(&videoControlTestLock)
	videoControlSendBridge = videoControlSendBridgeTestStub
}

@(private = "file")
testVideoControlRestore :: proc() {
	videoControlSendBridge = ClientServerTransport_sendVideoControl
}

// The requests of kind sent so far (copies).
@(private = "file")
testVideoControlRequests :: proc(
	kind: VideoControlRequestKind,
	allocator := context.temp_allocator,
) -> []VideoControlRequest {
	sync.mutex_lock(&videoControlTestLock)
	defer sync.mutex_unlock(&videoControlTestLock)
	found := make([dynamic]VideoControlRequest, 0, 8, allocator)
	count := min(videoControlTestCount, VIDEO_CONTROL_TEST_CAPACITY)
	for request in videoControlTestRequests[:count] {
		if request.kind == kind {
			append(&found, request)
		}
	}
	return found[:]
}

// Also used by video_reassembly_test.odin.
testVideoFragment :: proc(
	frameNumber: u32,
	index, count: int,
	length: int,
	flags: u8 = 0,
	layer: u8 = 0,
	senderUserID: u32 = 7,
	kind := common.VideoStreamKind.Camera,
	fill: u8 = 0,
) -> VideoInboundFragment {
	fragment := VideoInboundFragment {
		senderUserID  = senderUserID,
		kind          = kind,
		flags         = flags,
		layer         = layer,
		codec         = .VP9,
		frameNumber   = frameNumber,
		fragmentIndex = u16(index),
		fragmentCount = u16(count),
		timestamp     = frameNumber * 6000,
		length        = u16(length),
	}
	for at in 0 ..< length {
		fragment.payload[at] = fill + u8(index)
	}
	return fragment
}

// The L1T3 frame of number n after a keyframe at 0: its layer and flags.
@(private = "file")
testL1T3Frame :: proc(n: u32, complete := true) -> VideoResolvedFrame {
	layer := u8(videoTemporalLayer(i64(n), 3))
	flags: u8
	if n == 0 {
		flags = common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	}
	return {frameNumber = n, flags = flags, layer = layer, complete = complete}
}

// ── Loss and decodability ─────────────────────────────────────────

@(test)
testVideoLayerArithmetic :: proc(t: ^testing.T) {
	// L1T3 after a keyframe at 100: 100 TL0, 101 TL2, 102 TL1, 103 TL2, 104 TL0 ...
	assert(
		videoTemporalLayer(0, 3) == 0 &&
		videoTemporalLayer(1, 3) == 2 &&
		videoTemporalLayer(2, 3) == 1,
		"L1T3",
	)
	assert(videoLayerFramesBetween(100, 112, 100, 0, 3) == 2, "expected TL0 104 and 108")
	assert(videoLayerFramesBetween(100, 112, 100, 1, 3) == 3, "expected TL1 102, 106, 110")
	assert(videoLayerFramesBetween(101, 105, 100, 2, 3) == 1, "expected TL2 103")
	assert(videoLayerFramesBetween(104, 105, 100, 2, 3) == 0, "expected nothing between neighbours")
	last, ok := videoLayerLastBefore(107, 100, 1, 3)
	assert(ok && last == 106, fmt.tprintf("expected TL1 106 before 107, got %d", last))
	_, ok = videoLayerLastBefore(102, 100, 1, 3)
	assert(!ok, "expected no TL1 before 102")
	last, ok = videoLayerLastBefore(105, 100, 0, 3)
	assert(ok && last == 104, "expected TL0 104 before 105")

	// L1T2 (#233): TL0 at even offsets, TL1 at odd ones.
	assert(videoTemporalLayer(6, 2) == 0 && videoTemporalLayer(7, 2) == 1, "L1T2")
	assert(videoLayerFramesBetween(100, 106, 100, 0, 2) == 2, "expected TL0 102 and 104")
	assert(videoLayerFramesBetween(100, 106, 100, 1, 2) == 3, "expected TL1 101, 103, 105")
	last, ok = videoLayerLastBefore(106, 100, 1, 2)
	assert(ok && last == 105, fmt.tprintf("expected TL1 105 before 106, got %d", last))
	// One layer: every frame is base.
	assert(videoTemporalLayer(7, 1) == 0, "L1T1")
	assert(videoLayerFramesBetween(100, 106, 100, 0, 1) == 5, "expected TL0 101 to 105")
	last, ok = videoLayerLastBefore(106, 100, 0, 1)
	assert(ok && last == 105, fmt.tprintf("expected TL0 105 before 106, got %d", last))
}

// At Full: a lost layer 2 frame costs nothing else; a lost layer 1 frame breaks the layer 2
// frame after it until the next base frame; a lost base frame stops decoding until a keyframe.
@(test)
testVideoFrameTrackerFollowsTheLayers :: proc(t: ^testing.T) {
	tracker: VideoFrameTracker
	VideoFrameTracker_init(&tracker, 3)
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(0)) == .Decode, "keyframe decodes")
	for n in u32(1) ..= 4 {
		assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(n)) == .Decode, "in order")
	}
	// 5 (TL2) never arrives: 6 (TL1) still decodes, the loss counts.
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(6)) == .Decode, "TL1 after a lost TL2")
	_, lost, _ := VideoFrameTracker_take(&tracker)
	assert(lost == 1, fmt.tprintf("expected one TL2 lost, got %d", lost))
	// 7, 8 fine; 10 (TL1) lost: 11 (TL2, references it) is broken, 12 (TL0) repairs.
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(7)) == .Decode, "7")
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(8)) == .Decode, "8")
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(9)) == .Decode, "9")
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(11)) == .Broken, "11 broken")
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(12)) == .Decode, "12 repairs")
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(13)) == .Decode, "13")
	// 14 (TL1) arrives incomplete: dropped, 15 broken.
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(14, false)) == .Dropped, "14 dropped")
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(15)) == .Broken, "15 broken")
	// 16 (TL0) never arrives: everything waits for a keyframe.
	assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(17)) == .WaitingKeyframe, "17 waits")
	assert(tracker.needKeyframe, "expected a keyframe needed after a lost base frame")
	keyframe := VideoResolvedFrame {
		frameNumber = 20,
		flags       = common.VIDEO_FRAGMENT_FLAG_KEYFRAME,
		complete    = true,
	}
	assert(VideoFrameTracker_resolve(&tracker, keyframe) == .Decode, "a keyframe decodes")
	assert(!tracker.needKeyframe, "expected the keyframe to end the wait")
	// The new pattern starts at 20: 21 is TL2.
	next := VideoResolvedFrame{frameNumber = 21, layer = 2, complete = true}
	assert(VideoFrameTracker_resolve(&tracker, next) == .Decode, "21 decodes in the new pattern")
	complete, lostAfter, _ := VideoFrameTracker_take(&tracker)
	// 10, 14, 16 (and 18, 19 of the old pattern's base before the keyframe only counts 16).
	assert(
		lostAfter >= 3,
		fmt.tprintf("expected the TL1 and TL0 losses counted, got %d", lostAfter),
	)
	assert(complete > 0, "expected complete frames counted")
}

// At Low the relay sends only the base layer: the missing layers are not loss. A layer the relay
// stops forwarding counts at most one frame lost.
@(test)
testVideoFrameTrackerIgnoresLayersNotForwarded :: proc(t: ^testing.T) {
	tracker: VideoFrameTracker
	VideoFrameTracker_init(&tracker, 3)
	for n := u32(0); n <= 40; n += 4 {
		assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(n)) == .Decode, "base frames")
	}
	_, lost, _ := VideoFrameTracker_take(&tracker)
	assert(lost == 0, fmt.tprintf("expected no loss at Low, got %d", lost))

	// Every layer up to 48, then layer 2 stops (the viewer's layer fell).
	for n in u32(41) ..= 48 {
		_ = VideoFrameTracker_resolve(&tracker, testL1T3Frame(n))
	}
	for n in u32(49) ..= 80 {
		if videoTemporalLayer(i64(n), 3) < 2 {
			assert(VideoFrameTracker_resolve(&tracker, testL1T3Frame(n)) == .Decode, "TL0/TL1")
		}
	}
	_, lost, _ = VideoFrameTracker_take(&tracker)
	assert(lost <= 1, fmt.tprintf("expected at most one frame lost when TL2 stopped, got %d", lost))

	// A frame whose layer is not the one its number has means a missed keyframe.
	odd := VideoResolvedFrame{frameNumber = 82, layer = 0, complete = true}
	assert(VideoFrameTracker_resolve(&tracker, odd) == .WaitingKeyframe, "expected a resync")
}

// A viewer that comes back to a stream (#376): what the relay did not send it meanwhile is not
// lost, however much that was. What it loses from the keyframe on is, and so is that keyframe.
@(test)
testVideoFrameTrackerStartsOver :: proc(t: ^testing.T) {
	// Frame n of the pattern that started at the keyframe base.
	frame :: proc(n, base: u32) -> VideoResolvedFrame {
		resolved := testL1T3Frame(n - base)
		resolved.frameNumber = n
		return resolved
	}
	expectCounts :: proc(
		tracker: ^VideoFrameTracker,
		wantComplete, wantLost, wantUnseen: int,
		what: string,
		loc := #caller_location,
	) {
		complete, lost, unseen := VideoFrameTracker_take(tracker)
		assert(
			complete == wantComplete && lost == wantLost && unseen == wantUnseen,
			fmt.tprintf(
				"%s: expected %d complete, %d lost, %d unseen, got %d, %d, %d",
				what,
				wantComplete,
				wantLost,
				wantUnseen,
				complete,
				lost,
				unseen,
			),
			loc,
		)
	}
	tracker: VideoFrameTracker
	VideoFrameTracker_init(&tracker, 3)
	for n in u32(0) ..= 40 {
		if n != 37 {
			_ = VideoFrameTracker_resolve(&tracker, frame(n, 0))
		}
	}
	VideoFrameTracker_startOver(&tracker)
	assert(tracker.needKeyframe, "expected to wait for the keyframe the relay starts with")
	expectCounts(&tracker, 40, 1, 1, "frame 37, lost before the pause")

	assert(VideoFrameTracker_resolve(&tracker, frame(1841, 1841)) == .Decode, "the keyframe")
	expectCounts(&tracker, 1, 0, 0, "the keyframe after 1800 frames for others")
	for n in u32(1842) ..= 1850 {
		if n != 1849 {
			_ = VideoFrameTracker_resolve(&tracker, frame(n, 1841))
		}
	}
	expectCounts(&tracker, 8, 1, 1, "base frame 1849, lost right after coming back")
	assert(tracker.needKeyframe, "expected a lost base frame to need a keyframe")

	// Nothing came of the keyframe: that is one lost frame, once, whatever the pattern before the
	// pause would say about the frames after it.
	for base in u32(1900) ..= 1903 {
		VideoFrameTracker_startOver(&tracker)
		for n in base + 1 ..= base + 6 {
			decision := VideoFrameTracker_resolve(&tracker, frame(n, base))
			assert(
				decision == .WaitingKeyframe,
				fmt.tprintf("expected frame %d to wait for a keyframe, got %v", n, decision),
			)
		}
		expectCounts(&tracker, 6, 1, 1, "the lost keyframe")
		_ = VideoFrameTracker_resolve(&tracker, frame(base + 20, base + 20))
		_ = VideoFrameTracker_resolve(&tracker, frame(base + 21, base + 20))
		expectCounts(&tracker, 2, 0, 0, "the keyframe that was asked for")
	}

	// A short pause, and then the relay forwards the base layer only: the layers above it, which
	// came until just before the pause, are not missing.
	VideoFrameTracker_init(&tracker, 3)
	for n in u32(0) ..= 40 {
		_ = VideoFrameTracker_resolve(&tracker, frame(n, 0))
	}
	VideoFrameTracker_startOver(&tracker)
	for n := u32(41); n <= 81; n += 4 {
		assert(VideoFrameTracker_resolve(&tracker, frame(n, 41)) == .Decode, "base frames")
	}
	expectCounts(&tracker, 41 + 11, 0, 0, "only the base layer after a short pause")
}

// A stream of one or two temporal layers (#233) follows its own pattern: nothing of it counts as
// lost or as a missed keyframe while every frame arrives, a lost layer 1 frame of two costs only
// itself, and a lost base frame waits for a keyframe.
@(test)
testVideoFrameTrackerFollowsFewerLayers :: proc(t: ^testing.T) {
	frame :: proc(n: u32, layers: int) -> VideoResolvedFrame {
		return {
			frameNumber = n,
			flags = n == 0 ? common.VIDEO_FRAGMENT_FLAG_KEYFRAME : 0,
			layer = u8(videoTemporalLayer(i64(n), layers)),
			complete = true,
		}
	}
	for layers in 1 ..= 2 {
		tracker: VideoFrameTracker
		VideoFrameTracker_init(&tracker, layers)
		for n in u32(0) ..= 20 {
			decision := VideoFrameTracker_resolve(&tracker, frame(n, layers))
			assert(
				decision == .Decode,
				fmt.tprintf("%d layers: expected frame %d to decode, got %v", layers, n, decision),
			)
		}
		complete, lost, _ := VideoFrameTracker_take(&tracker)
		assert(
			complete == 21 && lost == 0,
			fmt.tprintf("%d layers: expected 21 and 0 lost, got %d, %d", layers, complete, lost),
		)
		// 21 is layer 1 of two, or a base frame of one.
		decision := VideoFrameTracker_resolve(&tracker, frame(22, layers))
		_, lost, _ = VideoFrameTracker_take(&tracker)
		assert(lost == 1, fmt.tprintf("%d layers: expected frame 21 lost, got %d", layers, lost))
		expected: VideoTrackDecision = layers == 2 ? .Decode : .WaitingKeyframe
		assert(
			decision == expected,
			fmt.tprintf("%d layers: want %v after a lost 21, got %v", layers, expected, decision),
		)
	}
	// Of two layers at Low only the base arrives, which is not loss; a lost base frame is.
	tracker: VideoFrameTracker
	VideoFrameTracker_init(&tracker, 2)
	for n := u32(0); n <= 20; n += 2 {
		assert(VideoFrameTracker_resolve(&tracker, frame(n, 2)) == .Decode, "base frames")
	}
	_, lost, _ := VideoFrameTracker_take(&tracker)
	assert(lost == 0, fmt.tprintf("expected no loss at Low, got %d", lost))
	assert(
		VideoFrameTracker_resolve(&tracker, frame(24, 2)) == .WaitingKeyframe,
		"expected a keyframe needed after a lost base frame",
	)
}

// ── Fragmenting and pacing ────────────────────────────────────────

@(test)
testVideoFrameFragmentCutsAFrame :: proc(t: ^testing.T) {
	data := make([]u8, 2 * common.VIDEO_FRAGMENT_PAYLOAD_MAX + 100, context.temp_allocator)
	header := VideoFrameHeader {
		roomID      = 4,
		kind        = .Screen,
		flags       = common.VIDEO_FRAGMENT_FLAG_KEYFRAME,
		layer       = common.makeVideoLayer(0, 0),
		codec       = .VP9,
		frameNumber = 77,
		timestamp   = 9000,
	}
	sizes := [3]int{common.VIDEO_FRAGMENT_PAYLOAD_MAX, common.VIDEO_FRAGMENT_PAYLOAD_MAX, 100}
	for index in 0 ..< 3 {
		fragment, ok := videoFrameFragment(header, data, index)
		assert(ok, "expected a fragment")
		assert(
			fragment.roomId == 4 &&
			fragment.kind == .Screen &&
			fragment.frameNumber == 77 &&
			fragment.fragmentIndex == u16(index) &&
			fragment.fragmentCount == 3 &&
			fragment.timestamp == 9000 &&
			len(fragment.payload) == sizes[index],
			fmt.tprintf("unexpected fragment %d: %v", index, fragment),
		)
		buffer: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
		_, encoded := common.encodeClientVideoFragment(fragment, buffer[:])
		assert(encoded, "expected every fragment to encode")
	}
	_, past := videoFrameFragment(header, data, 3)
	assert(!past, "expected no fourth fragment")
	_, empty := videoFrameFragment(header, nil, 0)
	assert(!empty, "expected no fragment of an empty frame")

	encodedFrame := VideoEncodedFrame{flags = {.Keyframe, .LayerSync}}
	assert(
		videoFrameFlags(&encodedFrame, true) ==
		common.VIDEO_FRAGMENT_FLAG_KEYFRAME |
			common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC |
			common.VIDEO_FRAGMENT_FLAG_SEALED,
		"expected the encoder's flags and SEALED",
	)
	assert(
		videoFrameFlags(&encodedFrame, false) & common.VIDEO_FRAGMENT_FLAG_SEALED == 0,
		"expected no SEALED in a plaintext room",
	)
}

// The pacer allows one second's worth at once, then the rate; a frame's fragments spread over
// half its interval.
@(test)
testVideoPacerHoldsToTheRate :: proc(t: ^testing.T) {
	pacer: VideoPacer
	rate := videoPaceRateBytes(800) // 150 000 bytes a second
	assert(rate == 150_000, fmt.tprintf("expected 1.5 x 800 kbps in bytes, got %f", rate))
	sent := 0
	for VideoPacer_take(&pacer, 0, rate, 1200) {
		sent += 1200
	}
	assert(
		sent == 150_000 - 150_000 % 1200,
		fmt.tprintf("expected one second's burst, got %d", sent),
	)
	wait := VideoPacer_waitNS(&pacer, 0, rate, 1200)
	assert(
		wait > 0 && wait <= 8_000_000 + 1,
		fmt.tprintf("expected under 8 ms to wait, got %d", wait),
	)
	assert(VideoPacer_take(&pacer, wait, rate, 1200), "expected the fragment after the wait")
	// A lower rate shrinks what is saved up at once.
	later := i64(2_000_000_000)
	_ = VideoPacer_waitNS(&pacer, later, rate, 0)
	assert(pacer.tokens <= rate, "expected at most one second saved")
	_ = VideoPacer_waitNS(&pacer, later, rate / 10, 0)
	assert(pacer.tokens <= rate / 10, "expected the burst to follow a lower rate")

	interval := i64(66_000_000)
	assert(videoFragmentDueNS(1000, interval, 0, 10) == 1000, "the first at once")
	assert(videoFragmentDueNS(1000, interval, 5, 10) == 1000 + interval / 4, "the middle")
	assert(videoFragmentDueNS(1000, interval, 9, 10) < 1000 + interval / 2, "all within half")
	assert(videoFragmentDueNS(1000, interval, 0, 1) == 1000, "a one-fragment frame at once")
}

// time.sleep drops the part of a millisecond on Windows (Sleep): a wait must be rounded up there,
// or the send loop spins through the end of each.
@(test)
testVideoPaceSleepIsNeverCutShort :: proc(t: ^testing.T) {
	for wait in ([]time.Duration{1, 999_999, time.Millisecond, 2_100_000, 19_999_999}) {
		whole := videoPaceSleepDuration(wait, true)
		assert(
			whole % time.Millisecond == 0 && whole >= wait && whole < wait + time.Millisecond,
			fmt.tprintf("expected %v rounded up to a whole millisecond, got %v", wait, whole),
		)
		exact := videoPaceSleepDuration(wait, false)
		assert(exact == wait, fmt.tprintf("expected %v unchanged, got %v", wait, exact))
	}
	assert(videoPaceSleepDuration(0, true) == 0, "expected no wait to stay none")
}

// The wait between fragments lasts as long as asked, with the timer Windows has for it and
// without one (a Windows before 10 1803: the zero value).
@(test)
testVideoPaceTimerWaitsLongEnough :: proc(t: ^testing.T) {
	timer, none: VideoPaceTimer
	VideoPaceTimer_open(&timer)
	defer VideoPaceTimer_close(&timer)
	when ODIN_OS == .Windows {
		assert(timer.handle != nil, "expected a high resolution timer")
	}
	for used in ([?]^VideoPaceTimer{&timer, &none}) {
		start := time.tick_now()
		for _ in 0 ..< 5 {
			VideoPaceTimer_sleep(used, 2_100 * time.Microsecond)
		}
		VideoPaceTimer_sleep(used, 0)
		waited := time.tick_since(start)
		assert(waited >= 10 * time.Millisecond, fmt.tprintf("expected 10.5 ms, got %v", waited))
	}
}

// The session's rates stay under the caps the server announced (#231), so that the relay's
// bucket, which has the caps' own rate and burst, drops nothing although datagrams take up to
// 40 ms more or less to arrive.
@(test)
testVideoSessionPacesUnderTheAnnouncedCaps :: proc(t: ^testing.T) {
	limits := common.VideoSessionLimits {
		maxPacketsPerSecond = 100,
		maxKbps             = 500,
	}
	packets, bytes := videoSessionPaceRates(limits)
	assert(
		packets == 95 && bytes == 62_500 * 0.95,
		fmt.tprintf("expected 95%% of the caps, got %f and %f", packets, bytes),
	)
	sender, relay: VideoPacer
	now := i64(0)
	sent := 0
	for now < 10_000_000_000 {
		if wait := VideoPacer_waitNS(&sender, now, packets, 1); wait > 0 {
			now += wait
			continue
		}
		_ = VideoPacer_take(&sender, now, packets, 1)
		// The first datagrams take longest, the worst case for the relay's bucket.
		delay := sent < 10 ? i64(40_000_000) : 0
		arrival := max(now + delay, relay.lastNS)
		assert(
			VideoPacer_take(&relay, arrival, f64(limits.maxPacketsPerSecond), 1),
			fmt.tprintf("expected the relay to take datagram %d at %d ns", sent, now),
		)
		sent += 1
	}
	assert(sent >= 95 * 10, fmt.tprintf("expected the paced rate used, got %d packets", sent))
	// Without usable caps the session's buckets hold nothing back.
	packets, bytes = videoSessionPaceRates({})
	none: VideoPacer
	assert(
		packets == 0 && bytes == 0 && VideoPacer_waitNS(&none, 0, packets, 1) == 0,
		"expected no wait without caps",
	)
}

// The encoders' targets fit what the session may send (#231): unchanged under the default caps,
// scaled by one factor under low ones, whichever cap binds, and a kind that sends nothing takes
// no share.
@(test)
testVideoSessionFitsTheTargets :: proc(t: ^testing.T) {
	both := #partial [common.VideoStreamKind]int {
		.Camera = 1500,
		.Screen = 3000,
	}
	packets, bytes := videoSessionPaceRates({maxPacketsPerSecond = 3000, maxKbps = 20_000})
	assert(videoSessionFitTargets(both, packets, bytes) == both, "expected the defaults to fit")
	assert(videoSessionFitTargets(both, 0, 0) == both, "expected no caps to change nothing")

	// 2000 kbps x 0.95 x 0.85 = 1615, split 1 : 2.
	packets, bytes = videoSessionPaceRates({maxPacketsPerSecond = 3000, maxKbps = 2000})
	fitted := videoSessionFitTargets(both, packets, bytes)
	assert(
		fitted == #partial {.Camera = 538, .Screen = 1076},
		fmt.tprintf("expected 538 and 1076, got %v", fitted),
	)
	fitted = videoSessionFitTargets(#partial {.Camera = 1500, .Screen = 0}, packets, bytes)
	assert(
		fitted == #partial {.Camera = 1500, .Screen = 0},
		fmt.tprintf("expected the camera alone to fit, got %v", fitted),
	)
	// 100 packets a second x 0.95 x 1200 bytes = 912 kbps, x 0.85.
	packets, bytes = videoSessionPaceRates({maxPacketsPerSecond = 100, maxKbps = 20_000})
	fitted = videoSessionFitTargets(#partial {.Camera = 1500, .Screen = 0}, packets, bytes)
	assert(
		fitted == #partial {.Camera = 775, .Screen = 0},
		fmt.tprintf("expected the packet cap to give 775, got %v", fitted),
	)
}

// ── Keys ──────────────────────────────────────────────────────────

testVideoVoiceKey :: proc(generation: u32, fill: u8, epoch := 2) -> VoiceEngineKey {
	key := VoiceEngineKey {
		set        = true,
		epoch      = epoch,
		generation = generation,
	}
	for &b in key.key {
		b = fill
	}
	for &b in key.voiceSessionID {
		b = 0x40
	}
	return key
}

// A stream key is derived once per voice key; a new voice key (generation) switches to a new
// derived key, the previous one stays usable for frames in flight, and a frame's keyId picks
// the speaker's matching voice key.
@(test)
testVideoDerivedKeysFollowTheVoiceKey :: proc(t: ^testing.T) {
	keys: VideoDerivedKeys
	defer VideoDerivedKeys_wipe(&keys)
	sessionID: common.VideoStreamSessionID
	sessionID[0] = 9
	first := testVideoVoiceKey(1, 0x11)
	second := testVideoVoiceKey(2, 0x22)
	third := testVideoVoiceKey(3, 0x33)
	derived := VideoDerivedKeys_get(&keys, &first, sessionID, .Camera)
	expected := common.deriveVideoKey(&first.key, sessionID, .Camera)
	assert(derived.key == expected, "expected the design's derivation")
	again := VideoDerivedKeys_get(&keys, &first, sessionID, .Camera)
	assert(again == derived, "expected the same slot for the same voice key")
	next := VideoDerivedKeys_get(&keys, &second, sessionID, .Camera)
	assert(next.key != expected && next.generation == 2, "expected a new key for generation 2")
	assert(VideoDerivedKeys_get(&keys, &first, sessionID, .Camera).key == expected, "previous kept")
	_ = VideoDerivedKeys_get(&keys, &third, sessionID, .Camera)
	// Generation 3 pushes out the oldest derived (1); 2 stays as the previous one.
	for slot in keys.slots {
		assert(slot.generation == 2 || slot.generation == 3, "expected the oldest pushed out")
	}
	screenKey := common.deriveVideoKey(&first.key, sessionID, .Screen)
	assert(screenKey != expected, "expected camera and screen keys to differ")

	speaker := VoiceEngineSpeakerKeys{userID = 5, current = second, previous = first}
	assert(videoSpeakerKeyForKeyID(&speaker, 2) == &speaker.current, "keyId 2 is current")
	assert(videoSpeakerKeyForKeyID(&speaker, 1) == &speaker.previous, "keyId 1 is previous")
	assert(videoSpeakerKeyForKeyID(&speaker, 3) == nil, "keyId 3 is unknown")
	crypto.zero_explicit(&speaker, size_of(speaker))
}

@(test)
testVideoKeyTableTracksTheVoiceKeys :: proc(t: ^testing.T) {
	table: VideoKeyTable
	defer VideoKeyTable_wipe(&table)
	start := VideoKeyTable_version(&table)
	VideoKeyTable_setSendKey(&table, testVideoVoiceKey(4, 0x44))
	key, version := VideoKeyTable_copySendKey(&table)
	assert(key.set && key.generation == 4 && version > start, "expected the send key")
	VideoKeyTable_clearSendKey(&table)
	key, _ = VideoKeyTable_copySendKey(&table)
	assert(!key.set, "expected no send key after a clear")
	assert(
		VideoKeyTable_setSpeakerKeys(&table, 8, testVideoVoiceKey(1, 1), {}),
		"expected a speaker",
	)
	speaker, _ := VideoKeyTable_copySpeakerKeys(&table, 8)
	assert(speaker.current.set && speaker.current.generation == 1, "expected speaker 8's key")
	_ = VideoKeyTable_setSpeakerKeys(&table, 8, {}, {})
	speaker, _ = VideoKeyTable_copySpeakerKeys(&table, 8)
	assert(!speaker.current.set && table.speakerCount == 0, "expected speaker 8 removed")
	crypto.zero_explicit(&key, size_of(key))
}

// ── Channel 3 ─────────────────────────────────────────────────────

videoDatagramSendBridgeTestMutex: sync.Mutex
videoDatagramTestCaptured: [4][common.VIDEO_DATAGRAM_MAX_SIZE]u8
videoDatagramTestLengths: [4]int
videoDatagramTestCount: int

videoDatagramSendBridgeTestStub :: proc(transport: ^ClientServerTransport, datagram: []u8) -> bool {
	if videoDatagramTestCount < len(videoDatagramTestCaptured) {
		videoDatagramTestLengths[videoDatagramTestCount] = copy(
			videoDatagramTestCaptured[videoDatagramTestCount][:],
			datagram,
		)
	}
	videoDatagramTestCount += 1
	return true
}

testVideoDatagramRestore :: proc() {
	videoDatagramSendBridge = ClientServerTransport_sendVideoDatagram
}

// Also used by the sound tests (sound_send_test.odin, sound_playout_test.odin).
testVideoTransportPair :: proc(
	serverID: int,
) -> (
	config: Config,
	transport: ClientServerTransport,
	serverTransport: common.TransportState,
) {
	server := Server {
		id   = serverID,
		name = "Video Net",
		host = "localhost",
		port = common.DEFAULT_SERVER_PORT,
	}
	config = testConfigWithServers({server})
	ok: bool
	transport, serverTransport, ok = buildEstablishedTransportPair(server, config)
	assert(ok, "expected transport pair setup to succeed")
	transport.connection.status = .Established
	transport.sessionGeneration = 1
	return
}

// The datagram the relay sends for this fragment, in dst.
testSealServerFragment :: proc(
	server: ^common.TransportState,
	fragment: common.ServerVideoFragment,
	dst: []u8,
) -> []u8 {
	plain: [common.SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8
	length, ok := common.encodeServerVideoFragment(fragment, plain[:])
	assert(ok, "expected the server fragment to encode")
	sealed, sealOK := common.sealVideoDatagram(
		&server.videoSend,
		server.sessionID,
		plain[:length],
		dst,
	)
	assert(sealOK, "expected the server seal")
	return dst[:sealed]
}

// A fragment the client seals opens with the server's video receive state; a fragment the
// server seals reaches the bound session's ring, and drops are counted by reason.
@(test)
testVideoChannelSendsAndReceivesFragments :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(401)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	session := new(VideoSession)
	defer free(session)
	session.transport = &transport
	session.roomID = 6

	testHoldLock(t, &videoDatagramSendBridgeTestMutex, testVideoDatagramRestore)
	videoDatagramTestCount = 0
	videoDatagramSendBridge = videoDatagramSendBridgeTestStub
	payload := [5]u8{1, 2, 3, 4, 5}
	fragment := common.ClientVideoFragment {
		roomId        = 6,
		kind          = .Camera,
		flags         = common.VIDEO_FRAGMENT_FLAG_KEYFRAME,
		codec         = .VP9,
		frameNumber   = 3,
		fragmentCount = 1,
		payload       = payload[:],
	}
	plaintext: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	datagram: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	sent := ClientServerTransport_sendVideoFragment(&transport, fragment, plaintext[:], datagram[:])
	videoDatagramSendBridge = ClientServerTransport_sendVideoDatagram
	captured := videoDatagramTestCaptured[0][:videoDatagramTestLengths[0]]
	assert(sent && videoDatagramTestCount == 1, "expected one datagram sent")
	opened: [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	length, openResult := common.openVideoDatagram(
		&serverTransport.videoReceive,
		serverTransport.sessionID,
		captured,
		opened[:],
	)
	assert(openResult == .Ok, fmt.tprintf("expected the server to open it, got %v", openResult))
	decoded, decodeResult := common.decodeClientVideoFragment(opened[:length])
	assert(
		decodeResult == .Ok &&
		decoded.frameNumber == 3 &&
		string(decoded.payload) == string(payload[:]),
		"expected the fragment back",
	)

	// Receive: not bound, then bound, then another room and a replay.
	serverFragment := common.serverVideoFragmentFromClient(fragment, 9)
	buffer: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	early := testSealServerFragment(&serverTransport, serverFragment, buffer[:])
	ClientServerTransport_receiveVideoDatagram(&transport, early)
	transport.video = {session = session, roomID = 6, sessionGeneration = 1}
	inbound := testSealServerFragment(&serverTransport, serverFragment, buffer[:])
	ClientServerTransport_receiveVideoDatagram(&transport, inbound)
	ClientServerTransport_receiveVideoDatagram(&transport, inbound)
	otherRoom := serverFragment
	otherRoom.roomId = 7
	misrouted := testSealServerFragment(&serverTransport, otherRoom, buffer[:])
	ClientServerTransport_receiveVideoDatagram(&transport, misrouted)
	ClientServerTransport_receiveVideoDatagram(&transport, {0x02, 0x01})
	stats := transport.videoStats
	assert(
		stats.fragmentsDelivered == 1,
		fmt.tprintf("expected one delivered, got %d", stats.fragmentsDelivered),
	)
	assert(
		stats.receiveDropped[.NotJoined] == 1 &&
		stats.receiveDropped[.Replayed] == 1 &&
		stats.receiveDropped[.WrongRoom] == 1 &&
		stats.receiveDropped[.Malformed] == 1,
		fmt.tprintf("unexpected drops %v", stats.receiveDropped),
	)
	queued: VideoInboundFragment
	assert(VideoInboundRing_pop(&session.receiver.ring, &queued, 0), "expected the fragment queued")
	assert(
		queued.senderUserID == 9 && queued.frameNumber == 3 && queued.length == 5,
		"expected the queued copy to keep the sender, number and payload",
	)
	transport.video = {}
}

// check.sh runs this one in a HAYCHAT_TEST_FAULTS build. Even loss counts the fragments the relay
// sends for the first time and no repairs, which it tells apart by their flag: one of 20 is lost,
// however many repairs come between them.
@(test)
testVideoFaultsKnowRepairsByTheirFlag :: proc(t: ^testing.T) {
	when HAYCHAT_TEST_FAULTS {
		ORIGINALS :: 20
		config, transport, serverTransport := testVideoTransportPair(402)
		defer Config_deinit(&config)
		defer ClientServerTransport_deinit(&transport)
		session := new(VideoSession)
		defer free(session)
		session.transport = &transport
		session.roomID = 6
		transport.video = {session = session, roomID = 6, sessionGeneration = 1}
		defer transport.video = {}
		transport.videoFaults = {initialized = true, random = 1}
		videoFaultsSetLoss(&transport.videoFaults, 0.05, true)
		payload := [1]u8{1}
		fragment := common.ServerVideoFragment {
			roomId        = 6,
			senderUserId  = 9,
			kind          = .Camera,
			codec         = .VP9,
			fragmentCount = 1,
			payload       = payload[:],
		}
		buffer: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
		dropped := &transport.videoStats.receiveDropped[.FaultDropped]
		repairsLost: u64
		for block in 0 ..< 40 {
			originalsLost: u64
			for index in 0 ..< ORIGINALS {
				fragment.frameNumber += 1
				fragment.flags = 0
				before := dropped^
				ClientServerTransport_receiveVideoDatagram(
					&transport,
					testSealServerFragment(&serverTransport, fragment, buffer[:]),
				)
				originalsLost += dropped^ - before
				fragment.flags = common.VIDEO_FRAGMENT_FLAG_RESENT
				before = dropped^
				for _ in 0 ..< (block + index) % 3 {
					ClientServerTransport_receiveVideoDatagram(
						&transport,
						testSealServerFragment(&serverTransport, fragment, buffer[:]),
					)
				}
				repairsLost += dropped^ - before
			}
			assert(
				originalsLost == 1,
				fmt.tprintf("block %d: expected one original lost, got %d", block, originalsLost),
			)
		}
		assert(repairsLost > 0, "expected repairs to be lost by chance")
	} else {
		_ = t
	}
}

// ── Frames that are too large ─────────────────────────────────────

// What follows a frame that is too large (#351): everything waits for a keyframe that fits,
// which is asked for at once and then twice a second, and the user is told after three seconds of
// it. A frame of a higher layer costs only itself.
@(test)
testVideoOversizeGateWaitsForAKeyframe :: proc(t: ^testing.T) {
	LIMIT :: 1000
	MS :: i64(1_000_000)
	gate: VideoOversizeGate
	check :: proc(
		gate: ^VideoOversizeGate,
		size: int,
		keyframe: bool,
		layer: int,
		ms: i64,
		want: VideoOversizeVerdict,
		loc := #caller_location,
	) {
		verdict := VideoOversizeGate_check(gate, size, LIMIT, keyframe, layer, ms * MS)
		assert(verdict == want, fmt.tprintf("expected %v, got %v", want, verdict), loc)
	}
	check(&gate, LIMIT, true, 0, 0, .Send)
	check(&gate, LIMIT + 1, false, 2, 10, .TooLarge)
	check(&gate, 10, false, 1, 20, .Send)
	assert(!VideoOversizeGate_takeRequest(&gate, 20 * MS), "expected no request for a top layer")

	// A base layer frame: a request at once, the next frames wait.
	check(&gate, LIMIT + 1, false, 0, 100, .TooLarge)
	assert(VideoOversizeGate_takeRequest(&gate, 100 * MS), "expected a request at once")
	assert(!VideoOversizeGate_takeRequest(&gate, 100 * MS), "expected one request only")
	for layer in 0 ..= 2 {
		check(&gate, 10, false, layer, 133, .Undecodable)
	}
	// The keyframe fits, but does not go out (a reconnect): still waiting.
	check(&gate, LIMIT, true, 0, 150, .Send)
	check(&gate, 10, false, 2, 183, .Undecodable)
	assert(!VideoOversizeGate_takeRequest(&gate, 599 * MS), "expected at most two a second")
	assert(VideoOversizeGate_takeRequest(&gate, 600 * MS), "expected the next after 500 ms")
	check(&gate, LIMIT, true, 0, 633, .Send)
	VideoOversizeGate_keyframeSent(&gate)
	check(&gate, 10, false, 2, 666, .Send)
	assert(!VideoOversizeGate_takeRequest(&gate, 5000 * MS), "expected nothing left to ask for")

	// Nothing fits: thirty frames a second for ten seconds.
	requests := 0
	requestedAtMS := i64(-1)
	for index in 0 ..< i64(300) {
		ms := 10_000 + index * 33
		keyframe := requestedAtMS >= 0 && ms - requestedAtMS == 33
		check(&gate, LIMIT + 1, keyframe, keyframe ? 0 : int(index % 2), ms, .TooLarge)
		// Three seconds: no message for a frame or two, but one before the user gives up.
		assert(
			gate.stuck == (ms - 10_000 >= 3000),
			fmt.tprintf("stuck is %v after %d ms", gate.stuck, ms - 10_000),
		)
		if VideoOversizeGate_takeRequest(&gate, ms * MS) {
			requests += 1
			requestedAtMS = ms
		}
	}
	assert(
		requests >= 18 && requests <= 20,
		fmt.tprintf("expected two requests a second for ten seconds, got %d", requests),
	)
	VideoOversizeGate_keyframeSent(&gate)
	assert(!gate.waiting && !gate.stuck, "expected a keyframe to end it")
}

// The stream sender with that gate (#351): in a plaintext room as in an encrypted one, a frame
// over the limit is dropped, the encoder is asked for a keyframe, nothing goes out until that
// keyframe, and the largest frame that is allowed does go out.
@(test)
testVideoSenderDropsFramesThatAreTooLarge :: proc(t: ^testing.T) {
	config, transport, _ := testVideoTransportPair(407)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	session := new(VideoSession)
	defer free(session)
	session.transport = &transport
	session.roomID = 6
	transport.video = {session = session, roomID = 6, sessionGeneration = 1}
	defer transport.video = {}
	defer VideoKeyTable_wipe(&session.keys)
	VideoKeyTable_setSendKey(&session.keys, testVideoVoiceKey(1, 0x11))

	testHoldLock(t, &videoDatagramSendBridgeTestMutex, testVideoDatagramRestore)
	videoDatagramSendBridge = videoDatagramSendBridgeTestStub

	data := make([]u8, common.VIDEO_FRAME_MAX_BYTES + 1)
	defer delete(data)
	for encrypted in ([?]bool{false, true}) {
		session.encryption.enabled = encrypted
		limit := encrypted ? common.VIDEO_E2EE_FRAME_MAX_BYTES : common.VIDEO_FRAME_MAX_BYTES
		stream := new(VideoStreamSender)
		defer free(stream)
		defer VideoStreamSender_close(stream)
		stream.session = session
		stream.allocator = context.allocator
		// A burst of a second at this rate is far more than the frames here.
		stream.targetKbps = 100_000
		stream.sender.encoderConfig.fps = 120

		Step :: struct {
			size:       int,
			flags:      vpx.FrameFlags,
			temporalID: int,
			sent:       bool,
			requested:  bool,
			// The connection is gone while this frame goes out.
			offline:    bool,
			// The user is told that nothing gets through.
			told:       bool,
		}
		// The keyframe asked for: by then it has been too large for as long as the notice takes.
		NOTICE_STEP :: 4
		steps := [?]Step {
			{limit, {.Keyframe, .LayerSync}, 0, true, false, false, false},
			{limit + 1, {.Discardable}, 2, false, false, false, false},
			{100, {.LayerSync}, 1, true, false, false, false},
			{limit + 1, {}, 0, false, true, false, false},
			// The keyframe asked for is too large as well, and the next request has to wait.
			{limit + 1, {.Keyframe, .LayerSync}, 0, false, false, false, true},
			{100, {.LayerSync, .Discardable}, 2, false, false, false, true},
			{100, {.Keyframe, .LayerSync}, 0, false, false, true, true},
			{100, {}, 0, false, false, false, true},
			{100, {.Keyframe, .LayerSync}, 0, true, false, false, false},
			{100, {.LayerSync, .Discardable}, 2, true, false, false, false},
		}
		framesSent, tooLarge, undecodable: u64
		for step, index in steps {
			transport.video.sessionGeneration = step.offline ? 0 : 1
			videoDatagramTestCount = 0
			if index == NOTICE_STEP {
				stream.oversize.sinceNS -= VIDEO_OVERSIZE_NOTICE_MS * 1_000_000
			}
			frame := VideoEncodedFrame {
				frameNumber = u32(index),
				flags       = step.flags,
				temporalID  = step.temporalID,
				data        = data[:step.size],
			}
			videoStreamOnEncoded(stream, &frame)
			fragments, _ := common.videoFrameFragmentCount(
				encrypted ? step.size + common.VIDEO_E2EE_OVERHEAD : step.size,
			)
			want := step.sent ? fragments : 0
			assert(
				videoDatagramTestCount == want,
				fmt.tprintf(
					"encrypted %v, frame %d: expected %d fragments, got %d",
					encrypted,
					index,
					want,
					videoDatagramTestCount,
				),
			)
			requested := sync.atomic_exchange(&stream.sender.keyframeWanted, false)
			assert(
				requested == step.requested,
				fmt.tprintf("encrypted %v, frame %d: asked %v", encrypted, index, requested),
			)
			told := sync.atomic_load(&stream.tooDetailed)
			assert(
				told == step.told,
				fmt.tprintf("encrypted %v, frame %d: told %v", encrypted, index, told),
			)
			framesSent += step.sent ? 1 : 0
			tooLarge += step.size > limit ? 1 : 0
			undecodable += !step.sent && !step.offline && step.size <= limit ? 1 : 0
		}
		stats := VideoStreamSender_stats(stream)
		assert(
			stats.framesSent == framesSent &&
			stats.framesTooLarge == tooLarge &&
			stats.framesUndecodable == undecodable &&
			stats.keyframesSent == 2,
			fmt.tprintf("unexpected counts %v", stats),
		)
	}
}

// ── The receive thread ────────────────────────────────────────────

// A receiver sends both control requests and NACKs, through bridges every test shares: one that
// runs a receiver takes both, or its traffic ends up in another test's counts.
@(private = "file")
testVideoReceiverUseStubs :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex)
	testHoldLock(t, &videoDatagramSendBridgeTestMutex, testVideoReceiverRestore)
	testVideoControlUseStub()
	videoDatagramTestCount = 0
	videoDatagramSendBridge = videoDatagramSendBridgeTestStub
}

@(private = "file")
testVideoReceiverRestore :: proc() {
	videoDatagramSendBridge = ClientServerTransport_sendVideoDatagram
	testVideoControlRestore()
}

@(private = "file")
testVideoPushFragment :: proc(receiver: ^VideoReceiver, fragment: VideoInboundFragment) {
	server := common.ServerVideoFragment {
		roomId        = 6,
		senderUserId  = fragment.senderUserID,
		kind          = fragment.kind,
		flags         = fragment.flags,
		layer         = fragment.layer,
		codec         = fragment.codec,
		frameNumber   = fragment.frameNumber,
		fragmentIndex = fragment.fragmentIndex,
		fragmentCount = fragment.fragmentCount,
		timestamp     = fragment.timestamp,
	}
	fragment := fragment
	server.payload = fragment.payload[:fragment.length]
	VideoReceiver_pushFragment(receiver, &server, videoMonotonicMS())
}

// The receive thread asks the relay for a lost fragment in a sealed VideoNack naming the stream,
// takes the repair, and reports the fragment as lost all the same.
@(test)
testVideoReceiverAsksForLostFragments :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(403)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	session := new(VideoSession)
	defer free(session)
	session.transport = &transport
	session.serverID = 403
	session.roomID = 6
	session.selfUserID = 1
	session.allocator = context.allocator
	transport.video = {session = session, roomID = 6, sessionGeneration = 1}

	testVideoReceiverUseStubs(t)

	assert(VideoReceiver_start(&session.receiver, session), "expected the receive thread")
	streams := [1]VideoReceiveStreamConfig {
		{
			userID = 7,
			kind = .Screen,
			codec = .VP9,
			temporalLayers = 3,
			forwardedSinceMS = videoMonotonicMS(),
		},
	}
	VideoReceiver_setStreams(&session.receiver, streams[:])
	time.sleep(50 * time.Millisecond)
	flags := common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	full := common.VIDEO_FRAGMENT_PAYLOAD_MAX
	fragment := testVideoFragment(0, 0, 3, full, flags = flags, kind = .Screen)
	testVideoPushFragment(&session.receiver, fragment)
	fragment = testVideoFragment(0, 2, 3, 40, flags = flags, kind = .Screen)
	testVideoPushFragment(&session.receiver, fragment)
	time.sleep(60 * time.Millisecond)
	flags |= common.VIDEO_FRAGMENT_FLAG_RESENT
	fragment = testVideoFragment(0, 1, 3, full, flags = flags, kind = .Screen)
	testVideoPushFragment(&session.receiver, fragment)
	time.sleep(1200 * time.Millisecond)
	VideoReceiver_stop(&session.receiver)
	transport.video = {}

	// The thread is gone: nothing else touches the captured datagrams.
	assert(videoDatagramTestCount >= 1, "expected a NACK sent")
	plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
	length, openResult := common.openVideoNackDatagram(
		&serverTransport.videoReceive,
		serverTransport.sessionID,
		videoDatagramTestCaptured[0][:videoDatagramTestLengths[0]],
		plaintext[:],
	)
	assert(openResult == .Ok, fmt.tprintf("expected the NACK to open, got %v", openResult))
	nack, decodeOK := common.decodeVideoNack(plaintext[:length])
	assert(decodeOK, "expected a valid NACK")
	assert(
		nack.roomId == 6 && nack.senderUserId == 7 && nack.kind == .Screen,
		fmt.tprintf("expected the NACK to name the stream, got %v", nack),
	)
	assert(
		nack.entryCount == 1 && nack.entries[0] == {frameNumber = 0, block = 0, mask = 2},
		fmt.tprintf("expected fragment 1 of frame 0 asked for, got %v", nack.entries[0]),
	)
	received, lost, complete := 0, 0, 0
	for report in testVideoControlRequests(.ReceiverReport) {
		for entry in report.reportEntries {
			received += entry.fragmentsReceived
			lost += entry.fragmentsLost
			complete += entry.framesComplete
		}
	}
	assert(
		received == 2 && lost == 1 && complete == 1,
		fmt.tprintf(
			"expected 2 fragments received, 1 lost, 1 frame complete, got %d, %d, %d",
			received,
			lost,
			complete,
		),
	)
}

// A session bound to transport's room 6 whose receiver has streams but no thread: the caller takes
// the thread's steps on a clock of its own. End it with VideoReceiver_stop.
@(private = "file")
testVideoReceiverWithoutThread :: proc(
	transport: ^ClientServerTransport,
	streams: []VideoReceiveStreamConfig,
) -> ^VideoSession {
	session := new(VideoSession)
	session.transport = transport
	session.serverID = transport.serverID
	session.roomID = 6
	session.selfUserID = 1
	session.allocator = context.allocator
	transport.video = {session = session, roomID = 6, sessionGeneration = 1}
	session.receiver.session = session
	session.receiver.allocator = session.allocator
	VideoReceiver_setStreams(&session.receiver, streams)
	VideoReceiver_applyControl(&session.receiver)
	return session
}

@(private = "file")
testVideoReceiverTake :: proc(
	receiver: ^VideoReceiver,
	fragment: VideoInboundFragment,
	nowMS: i64,
) {
	receiver.current = fragment
	receiver.current.arrivedAtMS = nowMS
	VideoReceiver_handleFragment(receiver)
}

// However much is missing, all streams together ask within the NACKs a second the relay takes from
// a session; it drops what is over that, and then the ones that matter with the rest.
@(test)
testVideoReceiverPacesNacks :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(404)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	START_MS :: 1000
	streams: [8]VideoReceiveStreamConfig
	for &stream, index in streams {
		stream = {
			userID           = 10 + index,
			kind             = .Camera,
			codec            = .VP9,
			temporalLayers   = 3,
			forwardedSinceMS = START_MS,
		}
	}
	session := testVideoReceiverWithoutThread(&transport, streams[:])
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)
	// Every stream's keyframe misses every other fragment, so each has a new one to ask for with
	// every fragment that arrives: 8 a millisecond.
	DURATION_MS :: 250
	flags := common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	for step in 0 ..< DURATION_MS {
		for stream in streams {
			fragment := testVideoFragment(
				0,
				2 * step,
				common.VIDEO_FRAME_FRAGMENTS_MAX,
				common.VIDEO_FRAGMENT_PAYLOAD_MAX,
				flags = flags,
				senderUserID = u32(stream.userID),
			)
			testVideoReceiverTake(&session.receiver, fragment, i64(START_MS + step))
		}
	}
	// One second's worth at once, and the rate from then on.
	burst := int(VIDEO_NACK_RATE)
	most := burst + burst * DURATION_MS / 1000 + 1
	assert(
		videoDatagramTestCount > burst && videoDatagramTestCount <= most,
		fmt.tprintf("expected up to %d NACKs, got %d", most, videoDatagramTestCount),
	)
}

// No second keyframe is asked for while one is arriving or being repaired, which is when it is
// largest and most likely to miss something; only once that one is given up.
@(test)
testVideoReceiverWaitsForAnArrivingKeyframe :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(405)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	START_MS :: i64(1000)
	streams := [1]VideoReceiveStreamConfig {
		{
			userID = 7,
			kind = .Camera,
			codec = .VP9,
			temporalLayers = 3,
			forwardedSinceMS = START_MS,
		},
	}
	session := testVideoReceiverWithoutThread(&transport, streams[:])
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)
	receiver := &session.receiver
	expectRequests :: proc(want: int, what: string, loc := #caller_location) {
		got := len(testVideoControlRequests(.KeyframeRequest))
		assert(got == want, fmt.tprintf("%s: expected %d requests, got %d", what, want, got), loc)
	}

	// Nothing decodes before a keyframe: the first frame asks for one, and as long as none comes
	// the request is repeated every VIDEO_KEYFRAME_RETRY_MS.
	testVideoReceiverTake(receiver, testVideoFragment(1, 0, 1, 64), START_MS)
	expectRequests(1, "a frame that needs a keyframe")
	retryMS := START_MS + VIDEO_KEYFRAME_RETRY_MS
	VideoReceiver_tick(receiver, retryMS - 1)
	expectRequests(1, "before the retry")
	VideoReceiver_tick(receiver, retryMS)
	expectRequests(2, "the retry")

	// The keyframe's first fragment comes 10 ms before the next retry is due.
	retryMS += VIDEO_KEYFRAME_RETRY_MS
	arrivedMS := retryMS - 10
	flags := common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	full := common.VIDEO_FRAGMENT_PAYLOAD_MAX
	testVideoReceiverTake(receiver, testVideoFragment(2, 0, 3, full, flags = flags), arrivedMS)
	nowMS := arrivedMS
	for VideoReceiver_serviceAll(receiver, nowMS) {
		VideoReceiver_tick(receiver, nowMS)
		expectRequests(2, fmt.tprintf("%d ms into the keyframe", nowMS - arrivedMS))
		nowMS += VIDEO_REPAIR_POLL_MS
	}
	assert(
		nowMS > retryMS + 100 && nowMS <= arrivedMS + VIDEO_REASSEMBLY_TIMEOUT_MS,
		fmt.tprintf("expected the keyframe given up later, got %d ms", nowMS - arrivedMS),
	)
	expectRequests(3, "the keyframe given up")
}

// The first frame of a small camera stream, which is a keyframe, encoded for real. ok is false
// without the video library.
@(private = "file")
testVideoEncodedKeyframe :: proc() -> (data: []u8, ok: bool) {
	if !vpx.load() {
		return nil, false
	}
	source, opened, _ := videoOpenPatternSource(160, 120, 30, false)
	assert(opened, "expected the pattern source")
	copyFirst :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
		first := (^[]u8)(userdata)
		if len(first^) == 0 && .Keyframe in frame.flags {
			first^ = make([]u8, len(frame.data), context.temp_allocator)
			copy(first^, frame.data)
		}
	}
	config := VideoSenderConfig {
		kind              = .Camera,
		targetKbps        = 200,
		onEncoded         = copyFirst,
		onEncodedUserdata = &data,
	}
	sender: VideoSender
	assert(VideoSender_open(&sender, config, source), "expected the encoder")
	defer VideoSender_close(&sender)
	_ = VideoSender_step(&sender)
	assert(len(data) > 0, "expected a keyframe first")
	return data, true
}

// How long testVideoExpectRequests runs, and when a viewer that nothing reaches asks in that time.
@(private = "file")
TEST_VIDEO_RUN_MS :: i64(45_000)
@(private = "file")
testVideoStarvedRequests := [?]i64{2000, 4000, 8000, 16_000, 24_000, 32_000, 40_000}

// Runs the thread's timers for TEST_VIDEO_RUN_MS from startMS and compares when keyframe requests
// for user 7's camera went out, in milliseconds after startMS.
@(private = "file")
testVideoExpectRequests :: proc(
	receiver: ^VideoReceiver,
	startMS: i64,
	want: []i64,
	what: string,
	loc := #caller_location,
) {
	got := make([dynamic]i64, context.temp_allocator)
	count := len(testVideoControlRequests(.KeyframeRequest))
	for passedMS := i64(0); passedMS < TEST_VIDEO_RUN_MS; passedMS += VIDEO_RECEIVE_POLL_MS {
		nowMS := startMS + passedMS
		VideoReceiver_applyControl(receiver)
		VideoReceiver_serviceAll(receiver, nowMS)
		VideoReceiver_tick(receiver, nowMS)
		requests := testVideoControlRequests(.KeyframeRequest)
		for request in requests[count:] {
			assert(
				request.userID == 7 && request.streamKind == .Camera && request.roomID == 6,
				"expected the request to name the stream",
				loc,
			)
			append(&got, passedMS)
		}
		count = len(requests)
	}
	same := len(got) == len(want)
	for index := 0; same && index < len(want); index += 1 {
		same = got[index] == want[index]
	}
	assert(same, fmt.tprintf("%s: expected requests at %v ms, got %v", what, want, got), loc)
}

// The server stops forwarding user 7's camera and starts again at nowMS.
@(private = "file")
testVideoPauseAndResume :: proc(receiver: ^VideoReceiver, nowMS: i64) {
	VideoReceiver_setForwarded(receiver, 7, .Camera, 0)
	VideoReceiver_applyControl(receiver)
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	VideoReceiver_applyControl(receiver)
}

// Ten small frames that no viewer can decode without a keyframe, one every 100 ms after fromMS,
// from frame number first on. Returns when the last one came.
@(private = "file")
testVideoTakeUndecodable :: proc(
	receiver: ^VideoReceiver,
	first: u32,
	flags: u8,
	fromMS: i64,
) -> i64 {
	nowMS := fromMS
	for number in first ..< first + 10 {
		nowMS += 100
		layer := u8(videoTemporalLayer(i64(number), 3))
		testVideoReceiverTake(
			receiver,
			testVideoFragment(number, 0, 1, 64, flags = flags, layer = layer),
			nowMS,
		)
		VideoReceiver_tick(receiver, nowMS)
	}
	return nowMS
}

// A viewer that the server forwards a stream to and that no keyframe reaches gets nothing at all,
// because the relay holds everything else back: it asks for one after 2 s, and then less and less
// often (#358). It never asks for a stream that is Off or Paused, nor because a stream is silent
// whose keyframe came.
@(test)
testVideoReceiverAsksForTheFirstKeyframe :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(407)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	streams := [1]VideoReceiveStreamConfig {
		{userID = 7, kind = .Camera, codec = .VP9, temporalLayers = 3},
	}
	session := testVideoReceiverWithoutThread(&transport, streams[:])
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)
	receiver := &session.receiver

	nowMS := i64(10_000)
	testVideoExpectRequests(receiver, nowMS, {}, "a stream that is Off")
	nowMS += TEST_VIDEO_RUN_MS
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	testVideoExpectRequests(
		receiver,
		nowMS,
		testVideoStarvedRequests[:],
		"watched, and nothing arrives",
	)

	// Paused: nothing, not even for a frame that was on its way and needs a keyframe.
	nowMS += TEST_VIDEO_RUN_MS
	VideoReceiver_setForwarded(receiver, 7, .Camera, 0)
	VideoReceiver_applyControl(receiver)
	before := len(testVideoControlRequests(.KeyframeRequest))
	testVideoReceiverTake(receiver, testVideoFragment(1, 0, 1, 64), nowMS)
	assert(
		len(testVideoControlRequests(.KeyframeRequest)) == before,
		"expected no request for a late frame of a paused stream",
	)
	testVideoExpectRequests(receiver, nowMS, {}, "a paused stream")

	keyframe, encoded := testVideoEncodedKeyframe()
	if !encoded {
		return // nothing decodes without the video library
	}
	nowMS += TEST_VIDEO_RUN_MS
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	VideoReceiver_applyControl(receiver)
	header := VideoFrameHeader {
		roomID      = 6,
		kind        = .Camera,
		flags       = common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC,
		codec       = .VP9,
		frameNumber = 2,
	}
	for index := 0; ; index += 1 {
		part, more := videoFrameFragment(header, keyframe, index)
		if !more {
			break
		}
		fragment := testVideoFragment(
			2,
			index,
			int(part.fragmentCount),
			len(part.payload),
			flags = header.flags,
		)
		copy(fragment.payload[:], part.payload)
		testVideoReceiverTake(receiver, fragment, nowMS)
	}
	stats: [1]VideoReceiveStreamStats
	VideoReceiver_tick(receiver, nowMS)
	_, _, _ = VideoReceiver_snapshot(receiver, stats[:])
	assert(
		stats[0].framesDecoded == 1 && !stats[0].waitingForKeyframe,
		fmt.tprintf("expected the keyframe decoded, got %v", stats[0]),
	)
	testVideoExpectRequests(receiver, nowMS, {}, "a still stream whose keyframe came")

	// Watching again starts over at the relay too, whatever was decoded before.
	nowMS += TEST_VIDEO_RUN_MS
	testVideoPauseAndResume(receiver, nowMS)
	VideoReceiver_tick(receiver, nowMS)
	_, _, _ = VideoReceiver_snapshot(receiver, stats[:])
	assert(stats[0].waitingForKeyframe, "expected the statistics to say it waits for a keyframe")
	testVideoExpectRequests(
		receiver,
		nowMS,
		testVideoStarvedRequests[:],
		"resumed, and nothing arrives",
	)

	// Only a keyframe ends that wait, not a late frame from before the pause.
	nowMS += TEST_VIDEO_RUN_MS
	testVideoPauseAndResume(receiver, nowMS)
	testVideoReceiverTake(receiver, testVideoFragment(1, 0, 1, 64), nowMS)
	testVideoExpectRequests(
		receiver,
		nowMS,
		testVideoStarvedRequests[:],
		"resumed, and only a late frame arrives",
	)
}

// A stream that the server already forwards when it is listed, as a camera that appears, gets the
// same 2 s: its viewers do not ask the moment it appears.
@(test)
testVideoReceiverWaitsForAStreamThatAppears :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(408)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	START_MS :: i64(10_000)
	streams := [1]VideoReceiveStreamConfig {
		{
			userID = 7,
			kind = .Camera,
			codec = .VP9,
			temporalLayers = 3,
			forwardedSinceMS = START_MS,
		},
	}
	session := testVideoReceiverWithoutThread(&transport, streams[:])
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)
	testVideoExpectRequests(
		&session.receiver,
		START_MS,
		testVideoStarvedRequests[:],
		"a stream that is forwarded from the start",
	)
}

// No keyframe is asked for that could not be used: not after a picture above the size limit, not
// while the sender's voice key is missing, not without the video library; neither when frames
// arrive that need one nor when nothing arrives.
@(test)
testVideoReceiverDoesNotAskInVain :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(409)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	START_MS :: i64(10_000)
	streams := [1]VideoReceiveStreamConfig {
		{
			userID = 7,
			kind = .Camera,
			codec = .VP9,
			temporalLayers = 3,
			forwardedSinceMS = START_MS,
		},
	}
	expectNone :: proc(before: int, what: string, loc := #caller_location) {
		got := len(testVideoControlRequests(.KeyframeRequest)) - before
		assert(got == 0, fmt.tprintf("%s: expected no request, got %d", what, got), loc)
	}
	keyframeFlags := common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC

	if vpx.load() {
		session := testVideoReceiverWithoutThread(&transport, streams[:])
		defer free(session)
		defer transport.video = {}
		defer VideoReceiver_stop(&session.receiver)
		receiver := &session.receiver
		// The header of a VP9 keyframe that claims 16384x16384.
		header := [?]u8{0x82, 0x49, 0x83, 0x42, 0x23, 0xff, 0xf3, 0xff, 0xf0, 0, 0, 0}
		fragment := testVideoFragment(0, 0, 1, len(header), flags = keyframeFlags)
		copy(fragment.payload[:], header[:])
		before := len(testVideoControlRequests(.KeyframeRequest))
		testVideoReceiverTake(receiver, fragment, START_MS)
		stream := &receiver.streams[0]
		assert(stream.stats.tooLarge == 1, fmt.tprintf("expected a refusal: %v", stream.stats))
		nowMS := testVideoTakeUndecodable(receiver, 1, 0, START_MS) + TEST_VIDEO_RUN_MS
		expectNone(before, "after a picture that is too large")
		// Resumed, the relay waits for another keyframe, which may be smaller.
		testVideoPauseAndResume(receiver, nowMS)
		testVideoExpectRequests(
			receiver,
			nowMS,
			testVideoStarvedRequests[:],
			"resumed after a picture that was too large",
		)
	}
	{
		session := testVideoReceiverWithoutThread(&transport, streams[:])
		defer free(session)
		defer transport.video = {}
		defer VideoReceiver_stop(&session.receiver)
		receiver := &session.receiver
		session.encryption.enabled = true
		sealed := u8(common.VIDEO_FRAGMENT_FLAG_SEALED)
		fragment := testVideoFragment(0, 0, 1, 64, flags = keyframeFlags | sealed)
		fragment.payload[0] = common.VIDEO_E2EE_VERSION
		before := len(testVideoControlRequests(.KeyframeRequest))
		testVideoReceiverTake(receiver, fragment, START_MS)
		stream := &receiver.streams[0]
		assert(stream.stats.waitingForKey, fmt.tprintf("expected no key: %v", stream.stats))
		nowMS := testVideoTakeUndecodable(receiver, 1, sealed, START_MS) + TEST_VIDEO_RUN_MS
		expectNone(before, "without the sender's key")
		testVideoPauseAndResume(receiver, nowMS)
		testVideoExpectRequests(receiver, nowMS, {}, "resumed without the sender's key")
		// Once there is a key, the wait for the keyframe is long over.
		nowMS += TEST_VIDEO_RUN_MS
		assert(
			VideoKeyTable_setSpeakerKeys(&session.keys, 7, {set = true}, {}),
			"expected room for the key",
		)
		testVideoExpectRequests(
			receiver,
			nowMS,
			{0, 2000, 6000, 14_000, 22_000, 30_000, 38_000},
			"the sender's key came",
		)
	}
	{
		session := testVideoReceiverWithoutThread(&transport, streams[:])
		defer free(session)
		defer transport.video = {}
		defer VideoReceiver_stop(&session.receiver)
		receiver := &session.receiver
		receiver.streams[0].stats.decoderUnavailable = true
		testVideoExpectRequests(receiver, START_MS, {}, "without the video library")
		before := len(testVideoControlRequests(.KeyframeRequest))
		_ = testVideoTakeUndecodable(receiver, 1, 0, START_MS + TEST_VIDEO_RUN_MS)
		expectNone(before, "frames without the video library")
	}
}

// A stream that is paused while its sender goes on for others, and watched again (#376): the half
// frame the pause cut off, what was still on its way and everything that was never sent cost
// nothing, in the reports (by which the server lowers a viewer's layer) and in the statistics.
// What gets lost after coming back is counted.
@(test)
testVideoReceiverDoesNotCountAPauseAsLoss :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(408)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	FRAME_MS :: i64(66)
	nowMS := i64(1000)
	streams := [1]VideoReceiveStreamConfig {
		{userID = 7, kind = .Camera, codec = .VP9, temporalLayers = 3, forwardedSinceMS = nowMS},
	}
	session := testVideoReceiverWithoutThread(&transport, streams[:])
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)
	receiver := &session.receiver

	// Runs the thread's timers for durationMS from nowMS.
	wait :: proc(receiver: ^VideoReceiver, nowMS: ^i64, durationMS: i64) {
		for endMS := nowMS^ + durationMS; nowMS^ < endMS; nowMS^ += 2 {
			VideoReceiver_applyControl(receiver)
			VideoReceiver_serviceAll(receiver, nowMS^)
			VideoReceiver_tick(receiver, nowMS^)
		}
	}
	take :: proc(receiver: ^VideoReceiver, nowMS: i64, n, base: u32, index, count: int) {
		flags: u8
		if n == base {
			flags = common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
		}
		length := common.VIDEO_FRAGMENT_PAYLOAD_MAX if index < count - 1 else 64
		layer := u8(videoTemporalLayer(i64(n - base), 3))
		fragment := testVideoFragment(n, index, count, length, flags = flags, layer = layer)
		testVideoReceiverTake(receiver, fragment, nowMS)
	}
	// What the reports and the statistics count since the start.
	expectCounts :: proc(
		receiver: ^VideoReceiver,
		wantFramesLost, wantFragmentsLost, wantFragments: int,
		what: string,
		loc := #caller_location,
	) -> VideoReceiveStreamStats {
		framesLost, fragmentsLost := 0, 0
		for report in testVideoControlRequests(.ReceiverReport) {
			for entry in report.reportEntries {
				framesLost += entry.framesLost
				fragmentsLost += entry.fragmentsLost
			}
		}
		assert(
			framesLost == wantFramesLost && fragmentsLost == wantFragmentsLost,
			fmt.tprintf(
				"%s: expected %d frames, %d fragments reported lost, got %d, %d",
				what,
				wantFramesLost,
				wantFragmentsLost,
				framesLost,
				fragmentsLost,
			),
			loc,
		)
		stats: [1]VideoReceiveStreamStats
		_, _, _ = VideoReceiver_snapshot(receiver, stats[:])
		assert(
			stats[0].framesLost == u64(wantFramesLost) &&
			stats[0].fragmentsLost == u64(wantFragmentsLost) &&
			stats[0].fragments == u64(wantFragments),
			fmt.tprintf(
				"%s: expected the statistics to say %d, %d of %d fragments, got %d, %d of %d",
				what,
				wantFramesLost,
				wantFragmentsLost,
				wantFragments,
				stats[0].framesLost,
				stats[0].fragmentsLost,
				stats[0].fragments,
			),
			loc,
		)
		return stats[0]
	}

	for n in u32(0) ..= 40 {
		take(receiver, nowMS, n, 0, 0, 1)
		wait(receiver, &nowMS, FRAME_MS)
	}
	take(receiver, nowMS, 41, 0, 0, 3)
	VideoReceiver_setForwarded(receiver, 7, .Camera, 0)
	VideoReceiver_applyControl(receiver)
	take(receiver, nowMS, 41, 0, 1, 3)
	take(receiver, nowMS, 44, 0, 0, 3)
	nacksBefore := videoDatagramTestCount
	wait(receiver, &nowMS, 10_000)
	stats := expectCounts(receiver, 0, 0, 44, "paused")
	assert(stats.waitingForKeyframe, "expected the paused stream to wait for a keyframe")
	assert(
		videoDatagramTestCount == nacksBefore,
		"expected nothing asked for that the relay will not send",
	)

	// Back at frame 192, a keyframe whose second fragment is lost, as base frame 200 is.
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	wait(receiver, &nowMS, 200)
	take(receiver, nowMS, 192, 192, 0, 3)
	take(receiver, nowMS, 192, 192, 2, 3)
	for n in u32(193) ..= 210 {
		wait(receiver, &nowMS, FRAME_MS)
		if n != 200 {
			take(receiver, nowMS, n, 192, 0, 1)
		}
	}
	wait(receiver, &nowMS, 2000)
	stats = expectCounts(receiver, 2, 2, 44 + 2 + 17, "lost after coming back")
	// Without the video library nothing is asked for: nothing would decode.
	assert(
		stats.decoderUnavailable || videoDatagramTestCount > nacksBefore,
		"expected the keyframe's lost fragment to be asked for",
	)

	// A short pause of a stream that needs a keyframe: the server asks for the one that the relay
	// starts with, so this viewer does not ask as well.
	take(receiver, nowMS, 211, 192, 0, 1)
	VideoReceiver_setForwarded(receiver, 7, .Camera, 0)
	wait(receiver, &nowMS, 600)
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	requestsBefore := len(testVideoControlRequests(.KeyframeRequest))
	wait(receiver, &nowMS, 1200)
	assert(
		len(testVideoControlRequests(.KeyframeRequest)) == requestsBefore,
		"expected no request for a keyframe that the server asks for",
	)

	// A pause and its end between two looks of the thread, which never sees the stream paused.
	take(receiver, nowMS, 300, 300, 0, 1)
	take(receiver, nowMS, 304, 300, 0, 1)
	nowMS += 1000
	VideoReceiver_setForwarded(receiver, 7, .Camera, 0)
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	VideoReceiver_applyControl(receiver)
	take(receiver, nowMS, 700, 700, 0, 1)
	wait(receiver, &nowMS, 1200)
	_ = expectCounts(receiver, 2, 2, 63 + 1 + 3, "a pause the thread did not see")
}

// The UI thread says that a stream is forwarded again, or no longer, while the thread waits for the
// next fragment: that one already belongs to what was said. The first one of a still screen is its
// whole keyframe, and one dropped as paused would be the lost frame that a pause never is.
@(test)
testVideoReceiverTakesAResumeBeforeItsKeyframe :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(414)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)

	streams := [1]VideoReceiveStreamConfig {
		{userID = 7, kind = .Camera, codec = .VP9, temporalLayers = 3},
	}
	session := testVideoReceiverWithoutThread(&transport, streams[:])
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)
	receiver := &session.receiver

	flags := common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	nowMS := i64(1000)
	VideoReceiver_tick(receiver, nowMS)
	VideoReceiver_setForwarded(receiver, 7, .Camera, nowMS)
	testVideoReceiverTake(receiver, testVideoFragment(50, 0, 1, 64, flags = flags), nowMS)
	testVideoReceiverTake(receiver, testVideoFragment(51, 0, 1, 64, layer = 2), nowMS + 66)
	VideoReceiver_setForwarded(receiver, 7, .Camera, 0)
	testVideoReceiverTake(receiver, testVideoFragment(52, 0, 1, 64, layer = 1), nowMS + 133)
	VideoReceiver_tick(receiver, nowMS + VIDEO_RECEIVER_REPORT_INTERVAL_MS)
	stats: [1]VideoReceiveStreamStats
	_, _, _ = VideoReceiver_snapshot(receiver, stats[:])
	assert(
		stats[0].framesComplete == 2 && stats[0].framesLost == 0 && stats[0].fragments == 3,
		fmt.tprintf(
			"expected frames 50 and 51 of 3 fragments and none lost, got %d of %d, %d lost",
			stats[0].framesComplete,
			stats[0].fragments,
			stats[0].framesLost,
		),
	)
}

// The receive thread does not sleep on when a stream is forwarded again, or no longer.
@(test)
testVideoReceiverIsWokenByAResume :: proc(t: ^testing.T) {
	Waiter :: struct {
		receiver: VideoReceiver,
		woken:    bool,
	}
	waiter := new(Waiter)
	defer free(waiter)
	receiver := &waiter.receiver
	receiver.streamConfigs[0] = {userID = 7, kind = .Camera}
	receiver.streamCount = 1
	waiting := thread.create_and_start_with_poly_data(waiter, proc(waiter: ^Waiter) {
		fragment := new(VideoInboundFragment)
		defer free(fragment)
		_ = VideoInboundRing_pop(&waiter.receiver.ring, fragment, 60_000)
		sync.atomic_store(&waiter.woken, true)
	}, context)
	assert(waiting != nil, "expected a thread")
	defer thread.destroy(waiting)
	startedMS := videoMonotonicMS()
	for sinceMS := i64(1); videoMonotonicMS() - startedMS < 10_000; sinceMS += 1 {
		VideoReceiver_setForwarded(receiver, 7, .Camera, sinceMS)
		time.sleep(time.Millisecond)
		if sync.atomic_load(&waiter.woken) {
			break
		}
	}
	wokenInTime := sync.atomic_load(&waiter.woken)
	for !sync.atomic_load(&waiter.woken) {
		VideoInboundRing_wake(&receiver.ring)
		time.sleep(time.Millisecond)
	}
	thread.join(waiting)
	assert(wokenInTime, "expected the wait for a fragment to end when the stream is resumed")
}

// A NACK counts against the session's packet and byte limits, which the relay enforces over all
// a session sends, and waits when they are used up: it must not cost the user's own video.
@(test)
testVideoNacksStayInTheSessionsLimits :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(406)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	testVideoReceiverUseStubs(t)
	session := testVideoReceiverWithoutThread(&transport, {})
	defer free(session)
	defer transport.video = {}
	defer VideoReceiver_stop(&session.receiver)

	nack := common.VideoNack {
		roomId       = 6,
		senderUserId = 7,
	}
	assert(common.VideoNack_add(&nack, 3, 1), "expected room in the NACK")
	// The pacers go by the real clock: each limit has what one NACK needs, and takes about a
	// second to have it again.
	session.packetsPerSecond = 1
	assert(VideoSession_sendNack(session, nack), "expected the first NACK to go out")
	assert(!VideoSession_sendNack(session, nack), "expected the second to wait for a packet")
	assert(videoDatagramTestCount == 1, "expected one datagram")
	session.packetsPerSecond = 0 // no limit
	session.bytesPerSecond = f64(videoDatagramTestLengths[0])
	session.bytePacer = {} // full again
	assert(VideoSession_sendNack(session, nack), "expected one within the byte limit")
	assert(!VideoSession_sendNack(session, nack), "expected the next to wait for its bytes")
	assert(videoDatagramTestCount == 2, "expected two datagrams")
	assert(transport.videoStats.nacksSent == 2, "expected two NACKs counted")
}

// Frames of a listed stream are reassembled and accounted: a lost base frame (or one that
// cannot be decoded) asks the sender for a keyframe through the server, and once a second the
// thread reports what it received and lost.
@(test)
testVideoReceiverRequestsKeyframesAndReports :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(402)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	_ = serverTransport
	session := new(VideoSession)
	defer free(session)
	session.transport = &transport
	session.serverID = 402
	session.roomID = 6
	session.selfUserID = 1
	session.allocator = context.allocator
	transport.video = {session = session, roomID = 6, sessionGeneration = 1}

	testVideoReceiverUseStubs(t)
	assert(VideoReceiver_start(&session.receiver, session), "expected the receive thread")
	streams := [1]VideoReceiveStreamConfig {
		{
			userID = 7,
			kind = .Camera,
			codec = .VP9,
			temporalLayers = 3,
			forwardedSinceMS = videoMonotonicMS(),
		},
	}
	VideoReceiver_setStreams(&session.receiver, streams[:])
	time.sleep(50 * time.Millisecond)

	// 0 keyframe (2 fragments), 1..4 whole, 5 lost, 6 whole, 8 (TL0) lost, 9 whole. Nobody
	// answers the NACKs, so both stay lost.
	push := testVideoPushFragment
	keyflags := common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	full := common.VIDEO_FRAGMENT_PAYLOAD_MAX
	push(&session.receiver, testVideoFragment(0, 0, 2, full, flags = keyflags))
	push(&session.receiver, testVideoFragment(0, 1, 2, 40, flags = keyflags))
	for n in u32(1) ..= 9 {
		if n == 5 || n == 8 {
			continue
		}
		layer := u8(videoTemporalLayer(i64(n), 3))
		push(&session.receiver, testVideoFragment(n, 0, 1, 64, layer = layer))
	}
	time.sleep(1300 * time.Millisecond)
	VideoReceiver_stop(&session.receiver)
	transport.video = {}

	reports := testVideoControlRequests(.ReceiverReport)
	assert(len(reports) >= 1, "expected a receiver report within a second")
	complete, lost, fragmentsReceived, fragmentsLost := 0, 0, 0, 0
	for report in reports {
		assert(report.roomID == 6, "expected the session's room")
		for entry in report.reportEntries {
			assert(entry.userId == 7 && entry.kind == .Camera && entry.intervalMs > 0, "entry")
			complete += entry.framesComplete
			lost += entry.framesLost
			fragmentsReceived += entry.fragmentsReceived
			fragmentsLost += entry.fragmentsLost
		}
	}
	assert(complete == 8, fmt.tprintf("expected 8 complete frames reported, got %d", complete))
	assert(lost == 2, fmt.tprintf("expected frames 5 and 8 reported lost, got %d", lost))
	// Nobody knows how many fragments a frame had of which none came: at least one each.
	assert(
		fragmentsReceived == 9 && fragmentsLost == 2,
		fmt.tprintf(
			"expected 9 fragments received and 2 lost, got %d and %d",
			fragmentsReceived,
			fragmentsLost,
		),
	)
	requests := testVideoControlRequests(.KeyframeRequest)
	if !vpx.load() {
		// Without the video library nothing decodes, so nothing is asked for.
		assert(len(requests) == 0, "expected no keyframe request without the video library")
		return
	}
	assert(len(requests) >= 1, "expected a keyframe request after the lost base frame")
	assert(
		requests[0].userID == 7 && requests[0].streamKind == .Camera && requests[0].roomID == 6,
		"expected the request to name the stream",
	)
}

// ── State ─────────────────────────────────────────────────────────

TEST_VIDEO_SELF_USER_ID :: 3

// A state signed in on serverID with a video session bound (no threads) to room roomID.
@(private = "file")
testVideoState :: proc(serverID, roomID: int) -> State {
	server := Server {
		id   = serverID,
		name = fmt.tprintf("Video %d", serverID),
		host = "localhost",
		port = 1,
	}
	state := testUpdateStateForServer(server)
	testApplyConnected(&state, serverID, TEST_VIDEO_SELF_USER_ID)
	index := State_selectedTransportIndexForServerID(state, serverID)
	transport := &state.serverTransports[index]
	transport.connection.status = .Established
	transport.transport.phase = .Established
	transport.sessionGeneration = 1
	session := new(VideoSession)
	session.transport = transport
	session.serverID = serverID
	session.roomID = roomID
	session.selfUserID = TEST_VIDEO_SELF_USER_ID
	session.allocator = context.allocator
	transport.video = {session = session, roomID = roomID, sessionGeneration = 1}
	state.video.session = session
	return state
}

@(private = "file")
testApplyVideoStreams :: proc(
	state: ^State,
	serverID, roomID: int,
	streams: ..common.VideoStreamInfo,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .VideoStreamsReceived,
		serverID = serverID,
		roomID   = roomID,
	}
	for stream in streams {
		append(&event.videoStreams, stream)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// ServerVideoDrops (protocol 44, #232) decodes with its owned lists, is refused when malformed,
// and replaces the counts of the run it names; one about another run or room changes nothing.
@(test)
testVideoDropsReachTheLocalStream :: proc(t: ^testing.T) {
	transport := testAdminTransport(412)
	defer common.TransportState_deinit(&transport.transport)
	defer delete(transport.lastError)
	state := testVideoState(412, 2)
	defer State_deinit(&state)
	sender := new(VideoStreamSender)
	defer free(sender)
	sender.streamSessionID = {0 = 5, 15 = 9}
	local := &state.video.local[.Screen]
	local.sender = sender
	defer local.sender = nil

	apply :: proc(
		state: ^State,
		transport: ^ClientServerTransport,
		roomID: int,
		streamSessionID: common.VideoStreamSessionID,
		streamDrops, sessionDrops: []common.VideoDropCount,
	) -> ClientTransportRuntimeEventKind {
		payload := common.ServerVideoDropsPayload {
			roomId          = roomID,
			kind            = .Screen,
			streamSessionId = streamSessionID,
		}
		payload.streamDrops = make([dynamic]common.VideoDropCount, context.temp_allocator)
		append(&payload.streamDrops, ..streamDrops)
		payload.sessionDrops = make([dynamic]common.VideoDropCount, context.temp_allocator)
		append(&payload.sessionDrops, ..sessionDrops)
		event := testAdminTranslate(transport, .ServerVideoDrops, payload)
		defer ClientTransportRuntimeEvent_deinit(&event)
		if event.kind == .VideoDropsReceived {
			State_applyRuntimeEvent(state, &event)
		}
		return event.kind
	}
	first := []common.VideoDropCount{{.StreamRateLimited, 12}, {.UnexpectedSeal, 1}}
	kind := apply(&state, &transport, 2, sender.streamSessionID, first, {{.ByteLimited, 4}})
	assert(kind == .VideoDropsReceived, fmt.tprintf("expected the drops event, got %v", kind))
	assert(
		local.streamDrops[.StreamRateLimited] == 12 &&
		local.streamDrops[.UnexpectedSeal] == 1 &&
		local.sessionDrops[.ByteLimited] == 4,
		"expected the counts by reason",
	)
	second := []common.VideoDropCount{{.StreamRateLimited, 20}}
	_ = apply(&state, &transport, 2, sender.streamSessionID, second, {})
	assert(
		local.streamDrops[.StreamRateLimited] == 20 &&
		local.streamDrops[.UnexpectedSeal] == 0 &&
		local.sessionDrops[.ByteLimited] == 0,
		"expected totals to replace the earlier ones",
	)
	other := []common.VideoDropCount{{.StreamRateLimited, 99}}
	_ = apply(&state, &transport, 2, {0 = 6}, other, {})
	_ = apply(&state, &transport, 3, sender.streamSessionID, other, {})
	assert(
		local.streamDrops[.StreamRateLimited] == 20,
		"expected another run's and another room's counts ignored",
	)
	twice := []common.VideoDropCount{{.BadTag, 1}, {.BadTag, 2}}
	kind = apply(&state, &transport, 2, sender.streamSessionID, twice, {})
	assert(kind == .ProtocolError, fmt.tprintf("expected a repeated reason refused, got %v", kind))
	free_all(context.temp_allocator)
}

// Cameras start at Low as the server does (nothing to send), screens at Off; Watch goes out at
// once; the placement layer's wish waits VIDEO_WANTED_DEBOUNCE_MS; looking at another room
// sends Paused (V11); a stream's new run starts over from the server's default.
@(test)
testVideoSubscriptionsFollowTheStreamsAndDebounce :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoControlRestore)
	testVideoControlUseStub()
	state := testVideoState(410, 2)
	defer State_deinit(&state)
	state.video.nowOverrideMS = 1000

	camera := common.VideoStreamInfo {
		userId = 7,
		kind   = .Camera,
		codec  = .VP9,
		width  = 640,
		height = 360,
		fps    = 15,
	}
	screen := camera
	screen.kind = .Screen
	own := common.VideoStreamInfo{userId = TEST_VIDEO_SELF_USER_ID, kind = .Camera, codec = .VP9}
	testApplyVideoStreams(&state, 410, 2, camera, screen, own)
	assert(len(state.video.subscriptions) == 2, "expected two subscriptions, none to my own stream")
	assert(len(testVideoControlRequests(.Subscribe)) == 0, "expected nothing sent for the defaults")

	screenKey := VideoStreamKey{410, 2, 7, .Screen}
	cameraKey := VideoStreamKey{410, 2, 7, .Camera}
	assert(State_videoWatch(&state, screenKey), "expected Watch")
	sent := testVideoControlRequests(.Subscribe)
	assert(
		len(sent) == 1 &&
		sent[0].quality == .Full &&
		sent[0].streamKind == .Screen &&
		sent[0].userID == 7,
		"expected Watch sent at Full at once",
	)

	State_videoSetWanted(&state, cameraKey, .Full)
	assert(len(testVideoControlRequests(.Subscribe)) == 1, "expected the wish to wait")
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS - 1
	State_videoTick(&state)
	assert(len(testVideoControlRequests(.Subscribe)) == 1, "expected it still waiting")
	assert(State_videoNextDeadlineMS(&state) == 1, "expected the tick due in 1 ms")
	state.video.nowOverrideMS += 1
	State_videoTick(&state)
	sent = testVideoControlRequests(.Subscribe)
	assert(
		len(sent) == 2 && sent[1].quality == .Full && sent[1].streamKind == .Camera,
		"expected the camera at Full after the debounce",
	)

	// Looking at another room pauses both once the debounce passed; coming back resumes.
	State_videoSetViewing(&state, 410, 9)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	sent = testVideoControlRequests(.Subscribe)
	assert(len(sent) == 4 && sent[2].quality == .Paused && sent[3].quality == .Paused, "paused")
	State_videoSetViewing(&state, 410, 2)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	sent = testVideoControlRequests(.Subscribe)
	assert(len(sent) == 6 && sent[4].quality == .Full && sent[5].quality == .Full, "resumed")

	// A new run of the screen: the server has it at Off again, so Watch is sent again.
	restarted := screen
	restarted.streamSessionId[0] = 1
	testApplyVideoStreams(&state, 410, 2, camera, restarted)
	sent = testVideoControlRequests(.Subscribe)
	assert(len(sent) == 7 && sent[6].quality == .Full && sent[6].streamKind == .Screen, "rewatched")
	// The camera's stream ended: its subscription goes.
	testApplyVideoStreams(&state, 410, 2, restarted)
	assert(len(state.video.subscriptions) == 1, "expected the camera's subscription gone")
	assert(State_videoSubscription(&state, cameraKey) == nil, "expected no camera subscription")
}

// The receiver knows since when the server forwards each stream (#358): from the list for what
// starts at Low by itself, from the subscription for the rest, not at all while Off or Paused.
// Another quality or another list is no new beginning, a new run of the stream is one.
@(test)
testVideoReceiverKnowsWhatIsForwarded :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoControlRestore)
	testVideoControlUseStub()
	state := testVideoState(413, 2)
	defer State_deinit(&state)
	expectSince :: proc(
		state: ^State,
		kind: common.VideoStreamKind,
		wantMS: i64,
		what: string,
		userID := 7,
		loc := #caller_location,
	) {
		receiver := &state.video.session.receiver
		for config in receiver.streamConfigs[:receiver.streamCount] {
			if config.kind == kind && config.userID == userID {
				assert(
					config.forwardedSinceMS == wantMS,
					fmt.tprintf(
						"%s: expected forwarded since %d, got %d",
						what,
						wantMS,
						config.forwardedSinceMS,
					),
					loc,
				)
				return
			}
		}
		assert(false, fmt.tprintf("%s: expected the stream listed", what), loc)
	}

	camera := common.VideoStreamInfo{userId = 7, kind = .Camera, codec = .VP9}
	screen := common.VideoStreamInfo{userId = 7, kind = .Screen, codec = .VP9}
	cameraKey := VideoStreamKey{413, 2, 7, .Camera}
	screenKey := VideoStreamKey{413, 2, 7, .Screen}
	state.video.nowOverrideMS = 1000
	testApplyVideoStreams(&state, 413, 2, camera, screen)
	expectSince(&state, .Camera, 1000, "a camera starts at Low")
	expectSince(&state, .Screen, 0, "a screen starts at Off")
	state.video.nowOverrideMS = 2000
	assert(State_videoWatch(&state, screenKey), "expected Watch")
	expectSince(&state, .Screen, 2000, "watching the screen")
	expectSince(&state, .Camera, 1000, "the camera beside the watched screen")

	state.video.nowOverrideMS = 3000
	assert(State_videoWatch(&state, cameraKey), "expected Watch")
	expectSince(&state, .Camera, 1000, "the camera at Full instead of Low")
	other := camera
	other.userId = 8
	testApplyVideoStreams(&state, 413, 2, other, camera, screen)
	expectSince(&state, .Screen, 2000, "a list with another stream")
	assert(State_videoStopWatching(&state, cameraKey), "expected Stop watching")
	expectSince(&state, .Camera, 0, "the camera at Off")
	expectSince(&state, .Camera, 3000, "another account's camera", userID = 8)
	assert(State_videoWatch(&state, cameraKey), "expected Watch")

	State_videoSetViewing(&state, 413, 9)
	state.video.nowOverrideMS = 4000
	State_videoTick(&state)
	expectSince(&state, .Screen, 0, "paused while another room is shown")
	testApplyVideoStreams(&state, 413, 2, camera, screen)
	expectSince(&state, .Screen, 0, "a list while paused")
	State_videoSetViewing(&state, 413, 2)
	state.video.nowOverrideMS = 5000
	State_videoTick(&state)
	expectSince(&state, .Screen, 5000, "resumed")
	expectSince(&state, .Camera, 5000, "resumed")

	state.video.nowOverrideMS = 6000
	camera.streamSessionId[0] = 1
	screen.streamSessionId[0] = 1
	testApplyVideoStreams(&state, 413, 2, camera, screen)
	expectSince(&state, .Camera, 6000, "a new run of the camera")
	expectSince(&state, .Screen, 6000, "a new run of the watched screen")
	assert(State_videoStopWatching(&state, screenKey), "expected Stop watching")
	expectSince(&state, .Screen, 0, "no longer watched")
}

// What the receiver knew of user 7's screen when the last subscription went out, and whether that
// one goes out. Under videoControlSendBridgeTestMutex.
@(private = "file")
videoSubscribeTestSinceMS: i64
@(private = "file")
videoSubscribeTestRefuse: bool

@(private = "file")
videoSubscribeTestStub :: proc(
	transport: ^ClientServerTransport,
	request: VideoControlRequest,
) -> bool {
	if request.kind == .Subscribe {
		videoSubscribeTestSinceMS = testVideoScreenSince(&transport.video.session.receiver)
		if videoSubscribeTestRefuse {
			return false
		}
	}
	return videoControlSendBridgeTestStub(transport, request)
}

@(private = "file")
testVideoScreenSince :: proc(receiver: ^VideoReceiver) -> i64 {
	for config in receiver.streamConfigs[:receiver.streamCount] {
		if config.userID == 7 && config.kind == .Screen {
			return config.forwardedSinceMS
		}
	}
	return -1
}

// The receiver hears that a stream begins before the server does, whose keyframe may be here at
// once, and that it ends only when the server was asked; a subscription that does not go out
// changes nothing, and is tried again.
@(test)
testVideoReceiverKnowsOfAResumeBeforeTheServer :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoControlRestore)
	testVideoControlUseStub()
	videoControlSendBridge = videoSubscribeTestStub
	videoSubscribeTestRefuse = false
	state := testVideoState(415, 2)
	defer State_deinit(&state)
	expect :: proc(
		state: ^State,
		wantAtSendMS, wantAfterMS: i64,
		what: string,
		loc := #caller_location,
	) {
		after := testVideoScreenSince(&state.video.session.receiver)
		assert(
			videoSubscribeTestSinceMS == wantAtSendMS && after == wantAfterMS,
			fmt.tprintf(
				"%s: expected %d when it was asked for and %d after, got %d and %d",
				what,
				wantAtSendMS,
				wantAfterMS,
				videoSubscribeTestSinceMS,
				after,
			),
			loc,
		)
	}

	screen := common.VideoStreamInfo{userId = 7, kind = .Screen, codec = .VP9}
	screenKey := VideoStreamKey{415, 2, 7, .Screen}
	state.video.nowOverrideMS = 1000
	testApplyVideoStreams(&state, 415, 2, screen)
	videoSubscribeTestRefuse = true
	assert(State_videoWatch(&state, screenKey), "expected Watch")
	expect(&state, 1000, 0, "a Watch that did not go out")
	videoSubscribeTestRefuse = false
	state.video.nowOverrideMS = 2000
	State_videoTick(&state)
	expect(&state, 2000, 2000, "the Watch that did")
	videoSubscribeTestRefuse = true
	state.video.nowOverrideMS = 3000
	assert(State_videoStopWatching(&state, screenKey), "expected Stop watching")
	expect(&state, 2000, 2000, "a Stop watching that did not go out")
	videoSubscribeTestRefuse = false
	State_videoTick(&state)
	expect(&state, 2000, 0, "the Stop watching that did")
	sent := testVideoControlRequests(.Subscribe)
	assert(
		len(sent) == 2 && sent[0].quality == .Full && sent[1].quality == .Off,
		fmt.tprintf("expected Full and Off sent once each, got %v", sent),
	)
}

// With video_receive_cameras off a new camera is asked for Off at once.
@(test)
testVideoReceiveCamerasOffUnsubscribes :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoControlRestore)
	testVideoControlUseStub()
	state := testVideoState(411, 2)
	defer State_deinit(&state)
	Config_setVideoReceiveCameras(&state.config, false)
	camera := common.VideoStreamInfo{userId = 7, kind = .Camera, codec = .VP9}
	testApplyVideoStreams(&state, 411, 2, camera)
	sent := testVideoControlRequests(.Subscribe)
	assert(len(sent) == 1 && sent[0].quality == .Off, "expected the camera turned Off")
}

// The gates: not in voice, the server's switch, the room's bit.
@(test)
testVideoCanStartNamesTheReason :: proc(t: ^testing.T) {
	state := testVideoState(412, 2)
	defer State_deinit(&state)
	ok, reason := State_videoCanStart(&state, .Camera)
	assert(
		!ok && reason == VIDEO_NOT_IN_VOICE_MESSAGE,
		fmt.tprintf("expected not in voice, got %q", reason),
	)
	state.voice.status = .Joined
	state.voice.serverID = 412
	state.voice.roomID = 2
	settings := common.VIDEO_SETTINGS_DEFAULT
	settings.screenEnabled = false
	State_videoSettingsChanged(&state, 412, settings)
	ok, reason = State_videoCanStart(&state, .Screen)
	assert(
		!ok && reason == VIDEO_SCREEN_OFF_MESSAGE,
		fmt.tprintf("expected screen off, got %q", reason),
	)
	state.voice.status = .Idle
	state.voice.serverID = 0
	state.voice.roomID = 0
}

// The screen settings cap a screen the settings open; a spec set with video-source (the
// harness, a UI script) replaces them and is sent at its own size and rate (#212).
@(test)
testVideoUserLimitsYieldToASourceSpec :: proc(t: ^testing.T) {
	state := testVideoState(413, 2)
	defer State_deinit(&state)
	maxWidth, maxHeight, maxFps := State_videoUserLimits(&state, .Screen)
	assert(
		maxWidth == 1920 && maxHeight == 1080 && maxFps == VIDEO_SCREEN_FPS_DEFAULT,
		fmt.tprintf("expected the settings' 1080p at the default rate, got %dx%d@%d",
			maxWidth, maxHeight, maxFps),
	)
	assert(
		State_videoSetSourceSpec(&state, .Screen, "synthetic:screen:1920x1080@30"),
		"expected the spec to parse",
	)
	maxWidth, maxHeight, maxFps = State_videoUserLimits(&state, .Screen)
	assert(
		maxWidth == 0 && maxHeight == 0 && maxFps == 0,
		fmt.tprintf("expected no caps of the user's with a spec, got %dx%d@%d",
			maxWidth, maxHeight, maxFps),
	)
	maxWidth, maxHeight, maxFps = State_videoUserLimits(&state, .Camera)
	assert(maxWidth == 0 && maxFps == 0, "expected cameras never capped by the user here")
}

// A sign-in's announced caps reach the video session's rates when voice is joined (#231).
@(test)
testVideoSessionTakesTheServersCaps :: proc(t: ^testing.T) {
	state := testVideoState(414, 6)
	defer State_deinit(&state)
	// Only the state's shape is wanted: State_videoVoiceJoined makes the real session.
	free(state.video.session)
	state.video.session = nil
	index := State_selectedTransportIndexForServerID(state, 414)
	transport := &state.serverTransports[index]
	transport.video = {}
	event := ClientTransportRuntimeEvent {
		kind = .Connected,
		serverID = 414,
		userID = TEST_VIDEO_SELF_USER_ID,
		nickname = strings.clone("tester"),
		videoSessionLimits = {maxPacketsPerSecond = 200, maxKbps = 1000},
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	state.voice.serverID = 414
	state.voice.roomID = 6
	State_videoVoiceJoined(&state, transport, 1, {})
	defer State_videoVoiceStopped(&state)
	session := state.video.session
	assert(session != nil, "expected a video session")
	assert(
		session.packetsPerSecond == 190 && session.bytesPerSecond == 125_000 * 0.95,
		fmt.tprintf(
			"expected 95%% of the announced caps, got %f and %f",
			session.packetsPerSecond,
			session.bytesPerSecond,
		),
	)
}

// The sound of a shared screen (#226), should it come unasked, ends at the network worker with a
// count of its own, and the receiver never hears of it.
@(test)
testVideoSoundEndsAtTheNetworkWorker :: proc(t: ^testing.T) {
	config, transport, serverTransport := testVideoTransportPair(404)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	session := new(VideoSession)
	defer free(session)
	session.transport = &transport
	session.roomID = 6
	transport.video = {session = session, roomID = 6, sessionGeneration = 1}
	defer transport.video = {}
	payload := [3]u8{1, 2, 3}
	fragment := common.ServerVideoFragment {
		roomId        = 6,
		senderUserId  = 9,
		kind          = .ScreenSound,
		codec         = .Opus,
		fragmentCount = 1,
		payload       = payload[:],
	}
	buffer: [common.VIDEO_DATAGRAM_MAX_SIZE]u8
	for _ in 0 ..< 3 {
		fragment.frameNumber += 1
		ClientServerTransport_receiveVideoDatagram(
			&transport,
			testSealServerFragment(&serverTransport, fragment, buffer[:]),
		)
	}
	testing.expect_value(t, transport.videoStats.receiveDropped[.SoundNotPlayed], 3)
	testing.expect_value(t, transport.videoStats.fragmentsDelivered, 0)
	testing.expect_value(t, VideoReceiver_overflow(&session.receiver), 0)
}

// The user is told while a stream's frames are all too large (#351), until one gets through or
// the stream ends, and never loses an error that came later.
@(test)
testVideoTooDetailedIsShownAndGoesAway :: proc(t: ^testing.T) {
	state := testVideoState(415, 2)
	defer State_deinit(&state)
	expect :: proc(state: ^State, want: string, what: string, loc := #caller_location) {
		State_videoTick(state)
		assert(
			state.video.lastError == want,
			fmt.tprintf("%s: expected %q, got %q", what, want, state.video.lastError),
			loc,
		)
	}
	messages := #partial [common.VideoStreamKind]string {
		.Camera = VIDEO_CAMERA_TOO_DETAILED_MESSAGE,
		.Screen = VIDEO_SCREEN_TOO_DETAILED_MESSAGE,
	}
	for kind in VIDEO_PICTURE_KINDS {
		message := messages[kind]
		local := &state.video.local[kind]
		local.sender = new(VideoStreamSender)
		local.status = .Live
		expect(&state, "", "a stream that works")
		sync.atomic_store(&local.sender.tooDetailed, true)
		expect(&state, message, "frames that are too large")
		// The voice bar shows it.
		state.voice.status = .Joined
		view := buildVoiceBarView(&state)
		assert(view.videoError == message, "expected the message in the voice bar")
		state.voice.status = .Idle
		sync.atomic_store(&local.sender.tooDetailed, false)
		expect(&state, "", "a frame that got through")

		// An error from before does not hide it; one from after it stays.
		delete(state.video.lastError)
		state.video.lastError = strings.clone("an older error")
		sync.atomic_store(&local.sender.tooDetailed, true)
		expect(&state, message, "too large after another error")
		delete(state.video.lastError)
		state.video.lastError = strings.clone("a newer error")
		expect(&state, "a newer error", "another error while too large")
		sync.atomic_store(&local.sender.tooDetailed, false)
		expect(&state, "a newer error", "a frame that got through after another error")

		// Clearing the error (a start of the other kind) brings it back; the end takes it away.
		delete(state.video.lastError)
		state.video.lastError = ""
		sync.atomic_store(&local.sender.tooDetailed, true)
		expect(&state, message, "too large again")
		delete(state.video.lastError)
		state.video.lastError = ""
		expect(&state, message, "too large after the error was cleared")
		State_videoStop(&state, kind)
		expect(&state, "", "a stream that was stopped")
	}
}
