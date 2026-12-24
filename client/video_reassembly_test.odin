package client

// Video reassembly and repair (protocol 44, #223): fragment placement and frame order, when a
// fragment counts as missing, when and how often it is asked for, when a frame is given up, what
// counts as lost, and a simulated camera stream over a lossy path with a real round trip.

import "../common"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:testing"

@(private = "file")
FULL :: common.VIDEO_FRAGMENT_PAYLOAD_MAX
@(private = "file")
KEYFRAME :: common.VIDEO_FRAGMENT_FLAG_KEYFRAME | common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC
@(private = "file")
RESENT :: common.VIDEO_FRAGMENT_FLAG_RESENT

// Fragment index of frame n of an L1T3 stream that started with a keyframe at 0.
@(private = "file")
testL1T3Fragment :: proc(n: u32, index, count: int, resent := false) -> VideoInboundFragment {
	flags: u8
	if n == 0 {
		flags = KEYFRAME
	}
	if resent {
		flags |= RESENT
	}
	layer := u8(videoTemporalLayer(i64(n), 3))
	length := FULL if index < count - 1 else 100
	return testVideoFragment(n, index, count, length, flags = flags, layer = layer)
}

@(private = "file")
testAdd :: proc(
	assembler: ^VideoReassembler,
	nowMS: i64,
	n: u32,
	index, count: int,
	resent := false,
) -> VideoFragmentOutcome {
	fragment := testL1T3Fragment(n, index, count, resent)
	return VideoReassembler_add(assembler, &fragment, nowMS)
}

// The frames resolved by nowMS, as "+5" for a complete frame 5 and "-5" for one given up.
@(private = "file")
testResolved :: proc(
	assembler: ^VideoReassembler,
	nowMS: i64,
	keyframeOnly := false,
) -> string {
	text := ""
	frame: VideoAssembledFrame
	for {
		resolved, ok := VideoReassembler_next(assembler, nowMS, keyframeOnly, &frame)
		if !ok {
			return text
		}
		sign := "+" if resolved.complete else "-"
		text = fmt.tprintf("%s%s%d", text, sign, resolved.frameNumber)
	}
}

// What is asked for at nowMS, as "frame/block:mask" entries.
@(private = "file")
testAsked :: proc(assembler: ^VideoReassembler, nowMS: i64, keyframeOnly := false) -> string {
	nack: common.VideoNack
	if !VideoReassembler_collectNack(assembler, nowMS, keyframeOnly, &nack) {
		return ""
	}
	text := ""
	for entry in nack.entries[:nack.entryCount] {
		text = fmt.tprintf("%s %d/%d:%x", text, entry.frameNumber, entry.block, entry.mask)
	}
	return text[1:]
}

@(private = "file")
expectText :: proc(got, want, what: string, loc := #caller_location) {
	assert(got == want, fmt.tprintf("%s: expected %q, got %q", what, want, got), loc)
}

// A reassembler that has taken frames 0 to last whole, one fragment each, by time 0.
@(private = "file")
testStarted :: proc(assembler: ^VideoReassembler, last: u32) {
	VideoReassembler_init(assembler, 3)
	for n in 0 ..= last {
		assert(testAdd(assembler, 0, n, 0, 1) == .Completed, "expected a whole frame")
		_ = testResolved(assembler, 0)
	}
	_, _ = VideoReassembler_takeLoss(assembler)
}

// ── Reassembly ────────────────────────────────────────────────────

// Fragments in any order make the frame, byte for byte; a duplicate, a fragment whose header
// differs and a short fragment before the last are dropped.
@(test)
testVideoReassemblerPlacesFragmentsInAnyOrder :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	VideoReassembler_init(&assembler, 3)
	defer VideoReassembler_destroy(&assembler)

	last := testVideoFragment(5, 2, 3, 100, fill = 10)
	assert(VideoReassembler_add(&assembler, &last, 0) == .Accepted, "expected the last first")
	first := testVideoFragment(5, 0, 3, FULL, fill = 10)
	assert(VideoReassembler_add(&assembler, &first, 1) == .Accepted, "expected the first")
	duplicate := first
	assert(VideoReassembler_add(&assembler, &duplicate, 2) == .Duplicate, "expected a duplicate")
	other := testVideoFragment(5, 1, 3, FULL, flags = 1, fill = 10)
	assert(VideoReassembler_add(&assembler, &other, 3) == .Mismatched, "expected flags to differ")
	short := testVideoFragment(5, 1, 3, 10, fill = 10)
	outcome := VideoReassembler_add(&assembler, &short, 3)
	assert(outcome == .Mismatched, "expected a short fragment refused")
	middle := testVideoFragment(5, 1, 3, FULL, fill = 10)
	assert(VideoReassembler_add(&assembler, &middle, 4) == .Completed, "expected the frame")
	frame: VideoAssembledFrame
	resolved, ok := VideoReassembler_next(&assembler, 4, false, &frame)
	assert(ok && resolved.complete && resolved.frameNumber == 5, "expected frame 5")
	total := 2 * FULL + 100
	assert(
		len(frame.data) == total,
		fmt.tprintf("expected %d bytes, got %d", total, len(frame.data)),
	)
	assert(
		frame.data[0] == 10 && frame.data[FULL] == 11 && frame.data[total - 1] == 12,
		"expected each fragment at its index",
	)
	// The frame is done: another fragment of it is late.
	again := testVideoFragment(5, 0, 3, FULL)
	assert(VideoReassembler_add(&assembler, &again, 5) == .Late, "expected a late fragment")
	stats := assembler.stats
	assert(
		stats.duplicates == 1 &&
		stats.mismatched == 2 &&
		stats.late == 1 &&
		stats.framesComplete == 1 &&
		stats.fragmentsLost == 0,
		fmt.tprintf("unexpected counters %v", stats),
	)
}

// Without loss a frame is handed out with its last fragment; one that completes before an older
// frame waits for it, and both then come in order.
@(test)
testVideoReassemblerKeepsFrameOrder :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 4)
	defer VideoReassembler_destroy(&assembler)
	assert(testAdd(&assembler, 33, 5, 0, 2) == .Accepted, "first half of 5")
	assert(testAdd(&assembler, 34, 6, 0, 1) == .Completed, "6 overtook the rest of 5")
	expectText(testResolved(&assembler, 34), "", "6 waits for 5")
	assert(testAdd(&assembler, 36, 5, 1, 2) == .Completed, "the rest of 5")
	expectText(testResolved(&assembler, 36), "+5+6", "both in order")
	received, lost := VideoReassembler_takeLoss(&assembler)
	assert(
		received == 3 && lost == 0,
		fmt.tprintf("expected reordering not to be loss, got %d and %d", received, lost),
	)
	assert(!VideoReassembler_isWaiting(&assembler), "expected nothing left")
}

// With every slot in use the oldest frame goes, so there is always room for a newer one, and a
// fragment older than what was given up is late.
@(test)
testVideoReassemblerGivesUpWhenSlotsRunOut :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	VideoReassembler_init(&assembler, 1)
	defer VideoReassembler_destroy(&assembler)
	for n in 0 ..< VIDEO_REASSEMBLY_SLOTS {
		expectText(testResolved(&assembler, 0), "", "frames kept while there is room")
		fragment := testVideoFragment(u32(10 + n), 0, 2, FULL)
		assert(VideoReassembler_add(&assembler, &fragment, 0) == .Accepted, "expected room")
	}
	expectText(testResolved(&assembler, 0), "-10", "the oldest given up for the last slot")
	older := testVideoFragment(9, 0, 2, FULL)
	assert(VideoReassembler_add(&assembler, &older, 0) == .Late, "expected frame 9 late")
	newer := testVideoFragment(10 + VIDEO_REASSEMBLY_SLOTS, 0, 2, FULL)
	assert(VideoReassembler_add(&assembler, &newer, 0) == .Accepted, "expected room for another")
}

// Memory follows what arrives, not what a sender claims: one fragment each of the largest frames
// there are costs next to nothing. A sender that really sends them reaches the store's limit, and
// only then does the oldest frame go. Nothing is allocated any more once the buffers are there.
@(test)
testVideoReassemblerBoundsItsMemory :: proc(t: ^testing.T) {
	MAX :: common.VIDEO_FRAME_FRAGMENTS_MAX
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	assembler: VideoReassembler
	VideoReassembler_init(&assembler, 1, mem.tracking_allocator(&tracking))
	defer VideoReassembler_destroy(&assembler)
	expectMemory :: proc(tracking: ^mem.Tracking_Allocator, limit: i64, what: string) {
		got := tracking.current_memory_allocated
		assert(got <= limit, fmt.tprintf("%s: expected %d bytes at most, got %d", what, limit, got))
	}

	n := u32(0)
	for ; n < 3 * VIDEO_REASSEMBLY_SLOTS; n += 1 {
		fragment := testVideoFragment(n, 0, MAX, FULL)
		assert(VideoReassembler_add(&assembler, &fragment, 0) == .Accepted, "expected room")
		_ = testResolved(&assembler, 0)
	}
	expectMemory(&tracking, 550_000, "a fragment each")

	// Whole but for one fragment. The first makes the 19 frames held so far obsolete.
	first := n
	given := ""
	sent := 0
	for ; given == ""; n += 1 {
		assert(n < first + 5, "expected the store full with the fifth frame")
		for index in 1 ..< MAX {
			flags := KEYFRAME if n == first else u8(0)
			fragment := testVideoFragment(n, index, MAX, FULL, flags = flags)
			assert(VideoReassembler_add(&assembler, &fragment, 0) == .Accepted, "expected room")
			sent += 1
			resolved := testResolved(&assembler, 0)
			if n > first && resolved != "" {
				given = resolved
				break
			}
		}
	}
	expectText(given, fmt.tprintf("-%d", first), "only the oldest given up")
	assert(
		sent == VIDEO_REASSEMBLY_FRAGMENTS_MAX,
		fmt.tprintf("expected it given up when the store is full, got %d fragments", sent),
	)

	// The largest frame, last fragment first, comes out whole, from a store used many times over.
	frame: VideoAssembledFrame
	for index := MAX - 1; index >= 0; index -= 1 {
		length := FULL if index < MAX - 1 else 7
		fragment := testVideoFragment(n, index, MAX, length, flags = KEYFRAME, fill = 3)
		_ = VideoReassembler_add(&assembler, &fragment, 0)
		if index > 0 {
			_ = testResolved(&assembler, 0)
		}
	}
	resolved, ok := VideoReassembler_next(&assembler, 0, false, &frame)
	assert(ok && resolved.complete, "expected the large frame whole")
	assert(frame.frameNumber == n && len(frame.data) == (MAX - 1) * FULL + 7, "its length")
	for value, at in frame.data {
		if value != 3 + u8(at / FULL) { // formatting a message for every byte would take seconds
			panic(fmt.tprintf("byte %d of the large frame is %d", at, value))
		}
	}
	assert(assembler.store.used == 0, "expected every fragment's place free again")
	expectMemory(&tracking, 5_750_000, "everything in use at once")

	allocations := tracking.total_allocation_count
	for step in 0 ..< 5000 {
		// Every size, large and small in turn.
		count := 2 + step * 397 % (MAX - 1)
		fragment := testVideoFragment(n + 1 + u32(step / 3), step % 3 % count, count, FULL)
		_ = VideoReassembler_add(&assembler, &fragment, 0)
		_ = testResolved(&assembler, 0)
	}
	assert(
		tracking.total_allocation_count == allocations,
		fmt.tprintf("%d more allocations", tracking.total_allocation_count - allocations),
	)
}

// Large frames wait for a repair of an older one as small ones do: a keyframe of 100 fragments
// that misses one is still there when its repair comes a round trip of 100 ms later, with three
// frames as large behind it.
@(test)
testVideoRepairReachesLargeFrames :: proc(t: ^testing.T) {
	COUNT :: 100
	assembler: VideoReassembler
	VideoReassembler_init(&assembler, 3)
	defer VideoReassembler_destroy(&assembler)
	resolved := ""
	asked := ""
	for nowMS := i64(0); nowMS <= 130; nowMS += 1 {
		if nowMS % 33 == 0 {
			n := u32(nowMS / 33)
			for index in 0 ..< COUNT {
				if n == 0 && index == 5 {
					continue
				}
				_ = testAdd(&assembler, nowMS, n, index, COUNT)
				resolved = fmt.tprintf("%s%s", resolved, testResolved(&assembler, nowMS))
			}
		}
		if nowMS == 111 {
			outcome := testAdd(&assembler, nowMS, 0, 5, COUNT, resent = true)
			assert(outcome == .Completed, fmt.tprintf("expected the repair used, got %v", outcome))
		}
		if nowMS % VIDEO_REPAIR_POLL_MS == 0 {
			asked = fmt.tprintf("%s%s", asked, testAsked(&assembler, nowMS))
		}
		resolved = fmt.tprintf("%s%s", resolved, testResolved(&assembler, nowMS))
	}
	expectText(asked, "0/0:20", "fragment 5 asked for once")
	expectText(resolved, "+0+1+2+3", "every frame, in order")
}

// ── Asking ────────────────────────────────────────────────────────

// A gap in a frame is asked for after the reordering delay, again once an answer is overdue, at
// most VIDEO_REPAIR_TRIES_MAX times, and then the frame is given up.
@(test)
testVideoRepairAsksBoundedly :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	// 8 is a base frame of four fragments; 1 and 2 are lost.
	_ = testAdd(&assembler, 100, 8, 0, 4)
	_ = testAdd(&assembler, 102, 8, 3, 4)
	expectText(testAsked(&assembler, 102 + VIDEO_REPAIR_REORDER_MS - 1), "", "might be reordered")
	expectText(testAsked(&assembler, 102 + VIDEO_REPAIR_REORDER_MS), "8/0:6", "both asked for")
	expectText(testAsked(&assembler, 113), "", "not again at once")
	// The first round trip is assumed to be 100 ms: overdue 125 ms after the first try.
	expectText(testAsked(&assembler, 236), "", "not overdue yet")
	assert(testAdd(&assembler, 236, 8, 2, 4, resent = true) == .Accepted, "one repair")
	assert(!assembler.rttMeasured, "expected only the first fragment asked for to be timed")
	expectText(testAsked(&assembler, 112 + 125), "8/0:2", "the other again")
	expectText(testResolved(&assembler, 300), "", "still worth waiting for")
	// A third try at 237 + 125 would be answered after the deadline (102 + 300 ms).
	expectText(testAsked(&assembler, 362), "", "too late to ask")
	expectText(testResolved(&assembler, 362), "-8", "given up")
	received, lost := VideoReassembler_takeLoss(&assembler)
	assert(
		received == 2 && lost == 2,
		fmt.tprintf("expected 2 fragments received and 2 lost, got %d and %d", received, lost),
	)
	assert(
		assembler.stats.fragmentsAsked == 3 && assembler.stats.fragmentsRepaired == 1,
		"expected three asks and one repair",
	)
}

// On a short round trip all three tries fit, and none follows them.
@(test)
testVideoRepairStopsAfterThreeTries :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	assembler.rttMS = 5
	_ = testAdd(&assembler, 100, 8, 1, 2)
	asks := 0
	gaveUpAtMS := i64(0)
	for nowMS := i64(100); nowMS < 300; nowMS += 1 {
		if testAsked(&assembler, nowMS) != "" {
			asks += 1
		}
		if gaveUpAtMS == 0 && testResolved(&assembler, nowMS) == "-8" {
			gaveUpAtMS = nowMS
		}
	}
	assert(
		asks == VIDEO_REPAIR_TRIES_MAX,
		fmt.tprintf("expected %d tries, got %d", VIDEO_REPAIR_TRIES_MAX, asks),
	)
	// 110, 130 and 150, and the last answer overdue at 170.
	want := i64(100 + VIDEO_REPAIR_REORDER_MS + 3 * VIDEO_REPAIR_RETRY_MIN_MS)
	assert(
		gaveUpAtMS == want,
		fmt.tprintf("expected frame 8 given up at %d, got %d", want, gaveUpAtMS),
	)
}

// The tail of a frame is missing as soon as a newer frame starts; the newest frame's only after
// a silence, since it may still be on its way.
@(test)
testVideoRepairNoticesTails :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	_ = testAdd(&assembler, 100, 8, 0, 3)
	expectText(testResolved(&assembler, 100 + VIDEO_REPAIR_SILENCE_MS - 1), "", "still coming")
	expectText(testAsked(&assembler, 100 + VIDEO_REPAIR_SILENCE_MS + 20), "", "not noticed yet")
	expectText(testResolved(&assembler, 200), "", "noticed by the silence at 200")
	expectText(testAsked(&assembler, 209), "", "the reordering delay")
	expectText(testAsked(&assembler, 210), "8/0:6", "the tail")

	other: VideoReassembler
	testStarted(&other, 7)
	defer VideoReassembler_destroy(&other)
	_ = testAdd(&other, 100, 8, 0, 3)
	_ = testAdd(&other, 120, 9, 0, 2)
	expectText(testAsked(&other, 130), "8/0:6", "the tail, once 9 started")
}

// A frame nothing arrived of is asked for whole when a newer one starts, but only if this viewer
// gets its layer; its fragments then come one by one, and those of a longer frame are asked for
// separately.
@(test)
testVideoRepairAsksForUnseenFrames :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	assembler.rttMS = 40
	assert(testAdd(&assembler, 100, 9, 0, 1) == .Completed, "9")
	expectText(testResolved(&assembler, 100), "", "9 waits for 8")
	expectText(testAsked(&assembler, 110), "8/0:ffffffffffffffff", "8 whole")
	_ = testAdd(&assembler, 150, 8, 0, 3, resent = true)
	assert(
		assembler.rttMeasured && assembler.rttMS == 40,
		fmt.tprintf("expected 40 ms measured, got %v", assembler.rttMS),
	)
	_ = testAdd(&assembler, 151, 8, 2, 3, resent = true)
	expectText(testAsked(&assembler, 159), "", "the answer may still be coming")
	expectText(testAsked(&assembler, 160), "8/0:2", "only what is still missing")
	assert(testAdd(&assembler, 200, 8, 1, 3, resent = true) == .Completed, "8 complete")
	expectText(testResolved(&assembler, 200), "+8+9", "both in order")
	received, lost := VideoReassembler_takeLoss(&assembler)
	assert(
		received == 1 && lost == 3,
		fmt.tprintf("expected all of 8 counted lost, got %d received, %d lost", received, lost),
	)
	assert(assembler.stats.framesRepaired == 1, "expected one repaired frame")

	// A viewer at Low gets only the base layer: the frames between are not missing, a base
	// frame is.
	low: VideoReassembler
	VideoReassembler_init(&low, 3)
	defer VideoReassembler_destroy(&low)
	for n := u32(0); n <= 8; n += 4 {
		assert(testAdd(&low, 0, n, 0, 1) == .Completed, "base frames")
	}
	expectText(testResolved(&low, 0), "+0+4+8", "nothing waits for layers not received")
	_ = testAdd(&low, 100, 16, 0, 1)
	expectText(testAsked(&low, 110), "12/0:ffffffffffffffff", "only base frame 12")
}

// A whole frame above the base layer is asked for once: the relay may have stopped forwarding that
// layer, and then no answer ever comes. A base-layer frame, without which the stream stops, gets
// every try.
@(test)
testVideoRepairAsksOnceForUnseenUpperFrames :: proc(t: ^testing.T) {
	cases := [?]struct {
		last:  u32, // taken whole before the gap
		tries: int,
	}{{last = 8, tries = 1}, {last = 9, tries = 1}, {last = 11, tries = VIDEO_REPAIR_TRIES_MAX}}
	for entry in cases {
		assembler: VideoReassembler
		testStarted(&assembler, entry.last)
		defer VideoReassembler_destroy(&assembler)
		assembler.rttMS = 40
		missing := entry.last + 1 // of layers 2, 1 and 0
		_ = testAdd(&assembler, 100, missing + 1, 0, 1)
		text := fmt.tprintf("%d/0:ffffffffffffffff", missing)
		tries := 0
		resolved := ""
		nowMS := i64(100)
		for ; resolved == "" && nowMS < 600; nowMS += VIDEO_REPAIR_POLL_MS {
			resolved = testResolved(&assembler, nowMS)
			if asked := testAsked(&assembler, nowMS); asked != "" {
				expectText(asked, text, "the missing frame")
				tries += 1
			}
		}
		expectText(resolved, fmt.tprintf("+%d", missing + 1), "the next frame, not held for ever")
		assert(
			tries == entry.tries,
			fmt.tprintf("frame %d: expected %d tries, got %d", missing, entry.tries, tries),
		)
	}
}

// An outage of more frames than a keyframe costs is not asked for piece by piece.
@(test)
testVideoRepairLeavesOutagesToKeyframes :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	_ = testAdd(&assembler, 600, 7 + VIDEO_REPAIR_GAP_FRAMES_MAX + 2, 0, 1)
	expectText(testAsked(&assembler, 700), "", "a gap too long to repair")
	expectText(testResolved(&assembler, 700), "+21", "the frame after it handed out at once")
}

// More missing than one NACK holds: the rest follows in the next.
@(test)
testVideoRepairSplitsLargeRequests :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	VideoReassembler_init(&assembler, 3)
	defer VideoReassembler_destroy(&assembler)
	// The last fragment of a keyframe as large as they get, then of the next frame.
	count := common.VIDEO_FRAME_FRAGMENTS_MAX
	keyframe := testVideoFragment(0, count - 1, count, 10, flags = KEYFRAME)
	assert(VideoReassembler_add(&assembler, &keyframe, 0) == .Accepted, "the keyframe's last")
	next := testL1T3Fragment(1, 199, 200)
	assert(VideoReassembler_add(&assembler, &next, 0) == .Accepted, "the next frame's last")
	nack: common.VideoNack
	asked := 0
	rounds := 0
	for VideoReassembler_collectNack(&assembler, 20, true, &nack) {
		rounds += 1
		assert(rounds < 10, "expected the requests to end")
		assert(nack.entryCount <= common.VIDEO_NACK_ENTRIES_MAX, "expected a bounded NACK")
		for entry in nack.entries[:nack.entryCount] {
			for bit in 0 ..< 64 {
				asked += int((entry.mask >> uint(bit)) & 1)
			}
		}
	}
	// The next frame is layer 2, which a 100 ms round trip does not repair.
	assert(
		asked == count - 1,
		fmt.tprintf("expected %d fragments asked for, got %d", count - 1, asked),
	)
	assembler.rttMS = 20
	rounds = 0
	for VideoReassembler_collectNack(&assembler, 21, true, &nack) {
		rounds += 1
	}
	assert(rounds == 1, fmt.tprintf("expected frame 1 asked for at 20 ms, got %d", rounds))
}

// ── Giving up, and what is not worth repairing ────────────────────

// A keyframe that began to arrive makes every older frame useless; while the stream needs a
// keyframe nothing before one is asked for, but the keyframe itself is.
@(test)
testVideoRepairFollowsKeyframes :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	_ = testAdd(&assembler, 100, 8, 1, 3)
	expectText(testAsked(&assembler, 150, keyframeOnly = true), "", "8 would not decode")
	keyframe := testVideoFragment(9, 1, 3, FULL, flags = KEYFRAME)
	_ = VideoReassembler_add(&assembler, &keyframe, 160)
	assert(VideoReassembler_hasKeyframe(&assembler), "expected the keyframe seen")
	expectText(testResolved(&assembler, 160, keyframeOnly = true), "-8", "8 is useless now")
	expectText(testAsked(&assembler, 170, keyframeOnly = true), "9/0:1", "the keyframe's gap")
	for index in ([2]int{0, 2}) {
		length := FULL if index == 0 else 10
		flags := u8(KEYFRAME | RESENT)
		repair := testVideoFragment(9, index, 3, length, flags = flags)
		_ = VideoReassembler_add(&assembler, &repair, 200)
	}
	expectText(testResolved(&assembler, 200, keyframeOnly = true), "+9", "the keyframe")
	assert(!VideoReassembler_hasKeyframe(&assembler), "expected none left")
}

// Frames of a higher layer are not held for on a long round trip: the next complete frame ends
// the wait. A base frame is, whatever the round trip up to the deadline.
@(test)
testVideoRepairWeighsTheRoundTrip :: proc(t: ^testing.T) {
	assert(
		videoRepairMaxRTT(0, 3) == VIDEO_REPAIR_DEADLINE_MS &&
		videoRepairMaxRTT(1, 3) == VIDEO_REPAIR_MIDDLE_RTT_MAX_MS &&
		videoRepairMaxRTT(2, 3) == VIDEO_REPAIR_TOP_RTT_MAX_MS &&
		videoRepairMaxRTT(1, 2) == VIDEO_REPAIR_TOP_RTT_MAX_MS &&
		videoRepairMaxRTT(0, 1) == VIDEO_REPAIR_DEADLINE_MS,
		"expected the layers no frame needs to be repaired on short round trips only",
	)
	for rttMS in ([2]f64{40, 100}) {
		assembler: VideoReassembler
		testStarted(&assembler, 8)
		defer VideoReassembler_destroy(&assembler)
		assembler.rttMS = rttMS
		_ = testAdd(&assembler, 100, 9, 0, 2)
		_ = testAdd(&assembler, 133, 10, 0, 1)
		if rttMS < VIDEO_REPAIR_TOP_RTT_MAX_MS {
			expectText(testResolved(&assembler, 133), "", "10 waits for 9")
			expectText(testAsked(&assembler, 143), "9/0:2", "9 is asked for")
		} else {
			expectText(testResolved(&assembler, 142), "", "9 might be reordered")
			expectText(testAsked(&assembler, 143), "", "9 is not worth a request")
			expectText(testResolved(&assembler, 143), "-9+10", "nor the wait")
		}
	}
}

// A frame whose repairs never come is given up in time for the relay's cache, whatever the
// polling; an unfinished stream that went quiet does not keep its last frame for ever.
@(test)
testVideoRepairGivesUpInTime :: proc(t: ^testing.T) {
	for rttMS in ([5]f64{5, 40, 100, 200, 290}) {
		assembler: VideoReassembler
		testStarted(&assembler, 7)
		defer VideoReassembler_destroy(&assembler)
		assembler.rttMS = rttMS
		_ = testAdd(&assembler, 100, 8, 1, 2)
		_ = testAdd(&assembler, 105, 9, 0, 1)
		doneAtMS := i64(0)
		for nowMS := i64(105); nowMS < 1000 && doneAtMS == 0; nowMS += VIDEO_REPAIR_POLL_MS {
			if testResolved(&assembler, nowMS) == "-8+9" {
				doneAtMS = nowMS
			}
			_ = testAsked(&assembler, nowMS)
		}
		limit := i64(100 + VIDEO_REPAIR_DEADLINE_MS + VIDEO_REPAIR_RETRY_MAX_MS)
		assert(
			doneAtMS > 0 && doneAtMS <= limit,
			fmt.tprintf("round trip %v: expected an end by %d, got %d", rttMS, limit, doneAtMS),
		)
	}
	quiet: VideoReassembler
	testStarted(&quiet, 7)
	defer VideoReassembler_destroy(&quiet)
	_ = testAdd(&quiet, 100, 8, 0, 2)
	expectText(
		testResolved(&quiet, 100 + VIDEO_REASSEMBLY_TIMEOUT_MS),
		"-8",
		"given up at the timeout even when nothing was ever asked for",
	)
	assert(!VideoReassembler_isWaiting(&quiet), "expected nothing left to time")
}

// ── What counts as lost ───────────────────────────────────────────

// Loss is what the network lost: a repaired fragment counts as lost, one that was only slow does
// not even when its repair came first, and the duplicate of a repair does not count at all.
@(test)
testVideoRepairCountsNetworkLoss :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	assembler.rttMS = 40
	_ = testAdd(&assembler, 100, 8, 3, 4)
	expectText(testAsked(&assembler, 110), "8/0:7", "three asked for")
	assert(testAdd(&assembler, 150, 8, 0, 4, resent = true) == .Accepted, "repair of 0")
	assert(testAdd(&assembler, 151, 8, 1, 4, resent = true) == .Accepted, "repair of 1")
	assert(testAdd(&assembler, 152, 8, 1, 4) == .Duplicate, "1 was only slow")
	assert(testAdd(&assembler, 153, 8, 0, 4, resent = true) == .Duplicate, "0 repaired twice")
	assert(testAdd(&assembler, 154, 8, 2, 4, resent = true) == .Completed, "repair of 2")
	expectText(testResolved(&assembler, 154), "+8", "the frame")
	assert(testAdd(&assembler, 155, 8, 2, 4, resent = true) == .Late, "a repair too late")
	received, lost := VideoReassembler_takeLoss(&assembler)
	assert(
		received == 2 && lost == 2,
		fmt.tprintf("expected 2 received and 2 lost, got %d and %d", received, lost),
	)
	received, lost = VideoReassembler_takeLoss(&assembler)
	assert(received == 0 && lost == 0, "expected the window to start over")
	stats := assembler.stats
	assert(
		stats.fragmentsRepaired == 3 &&
		stats.repairsUnused == 2 &&
		stats.framesRepaired == 1 &&
		stats.fragmentsLost == 2,
		fmt.tprintf("unexpected counters %v", stats),
	)
}

@(private = "file")
expectRTT :: proc(assembler: ^VideoReassembler, want: f64, what: string, loc := #caller_location) {
	got := assembler.rttMS
	assert(got == want, fmt.tprintf("%s: expected %v ms, got %v", what, want, got), loc)
}

// The relay stopped forwarding, or starts again (#376): unfinished frames go without counting as
// lost, their late fragments too, and nothing before the next keyframe is missing. What was
// counted before stays, and what the network loses afterwards counts.
@(test)
testVideoReassemblerStartsOver :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	defer VideoReassembler_destroy(&assembler)
	testStarted(&assembler, 8)
	// 9 comes with one fragment lost; of 10 the first of two; 11 nothing; 12, a base frame, whole.
	_ = testAdd(&assembler, 10, 9, 0, 3)
	_ = testAdd(&assembler, 10, 9, 2, 3)
	_ = testAdd(&assembler, 10, 9, 1, 3, resent = true)
	expectText(testResolved(&assembler, 10), "+9", "a repaired frame")
	_ = testAdd(&assembler, 20, 10, 0, 2)
	_ = testAdd(&assembler, 20, 12, 0, 1)
	expectText(testResolved(&assembler, 20), "", "12 waits for 10")

	VideoReassembler_startOver(&assembler)
	assert(!VideoReassembler_isWaiting(&assembler), "expected nothing unfinished")
	assert(assembler.store.used == 0, fmt.tprintf("%d payloads left", assembler.store.used))
	expectText(testResolved(&assembler, 1000), "", "nothing to hand out or give up")
	assert(testAdd(&assembler, 1000, 10, 1, 2) == .Late, "expected the rest of 10 late")
	assert(testAdd(&assembler, 1000, 11, 0, 1) == .Late, "expected 11 late")
	received, lost := VideoReassembler_takeLoss(&assembler)
	assert(
		received == 2 && lost == 1 && assembler.stats.fragmentsLost == 1,
		fmt.tprintf("expected frame 9 alone counted, 2 and 1 lost, got %d and %d", received, lost),
	)

	// The keyframe the relay started with never came: the frames before 20, fewer than are asked
	// for after a gap, were not sent.
	_ = testAdd(&assembler, 1000, 20, 0, 1)
	expectText(testResolved(&assembler, 1000), "+20", "the first frame after the pause")
	expectText(testAsked(&assembler, 1100), "", "nothing asked for of before it")
	// Nor after it: 20 fits the old keyframe's pattern by chance, which would miss 24 here.
	_ = testAdd(&assembler, 1100, 25, 0, 1)
	expectText(testResolved(&assembler, 1100), "+25", "nobody knows what is missing between them")

	VideoReassembler_startOver(&assembler)
	fragment := testVideoFragment(30, 0, 2, FULL, flags = KEYFRAME)
	_ = VideoReassembler_add(&assembler, &fragment, 2000)
	fragment = testVideoFragment(34, 0, 1, 100)
	_ = VideoReassembler_add(&assembler, &fragment, 2010)
	expectText(testAsked(&assembler, 2030), "30/0:2", "the keyframe's lost fragment")
	expectText(testResolved(&assembler, 3000), "-30+34", "the keyframe given up")
	received, lost = VideoReassembler_takeLoss(&assembler)
	assert(
		received == 4 && lost == 1,
		fmt.tprintf("expected 4 fragments and 1 lost after the pause, got %d, %d", received, lost),
	)

	// A pause so short that the last frame of layer 2 is recent: the layers the relay sends now are
	// not known yet, and only the base layer came.
	fragment = testVideoFragment(35, 0, 1, 100, layer = 2)
	_ = VideoReassembler_add(&assembler, &fragment, 3000)
	expectText(testResolved(&assembler, 3000), "+35", "the last frame before the pause")
	VideoReassembler_startOver(&assembler)
	fragment = testVideoFragment(38, 0, 1, 100, flags = KEYFRAME)
	_ = VideoReassembler_add(&assembler, &fragment, 3100)
	fragment = testVideoFragment(42, 0, 1, 100)
	_ = VideoReassembler_add(&assembler, &fragment, 3110)
	expectText(testResolved(&assembler, 3110), "+38+42", "the base layer")
	expectText(testAsked(&assembler, 3130), "", "nothing asked for of the layers above")
}

// The round trip follows its measurements, down slowly and up quickly. An answer to a fragment
// asked for twice only says the round trip is at least the time since the second try; a second
// answer shows the first was to the first try, none that it was to the second.
@(test)
testVideoRepairMeasuresTheRoundTrip :: proc(t: ^testing.T) {
	assembler: VideoReassembler
	testStarted(&assembler, 7)
	defer VideoReassembler_destroy(&assembler)
	_ = testAdd(&assembler, 100, 8, 1, 2)
	expectText(testAsked(&assembler, 110), "8/0:1", "first try")
	_ = testAdd(&assembler, 150, 8, 0, 2, resent = true)
	expectRTT(&assembler, 40, "the first measurement")
	_ = testResolved(&assembler, 150)

	// It grows to 170 ms: 9 is asked for at 210, 260 and 310 and given up at 360.
	_ = testAdd(&assembler, 200, 9, 1, 2)
	for nowMS := i64(205); nowMS <= 360; nowMS += VIDEO_REPAIR_POLL_MS {
		_ = testAsked(&assembler, nowMS)
		_ = testResolved(&assembler, nowMS)
	}
	assert(assembler.stats.fragmentsAsked == 4, "expected three more tries")
	assert(testAdd(&assembler, 380, 9, 0, 2, resent = true) == .Late, "the first answer")
	expectRTT(&assembler, 70, "at least the time since the last try")
	assert(testAdd(&assembler, 430, 9, 0, 2, resent = true) == .Late, "the second answer")
	expectRTT(&assembler, 120, "halfway to the 170 ms the second answer proves")

	// A first try that was lost: one answer, and nothing after it.
	for n in u32(10) ..= 11 {
		_ = testAdd(&assembler, 900, n, 0, 1)
	}
	expectText(testResolved(&assembler, 900), "+10+11", "10 and 11")
	_ = testAdd(&assembler, 1000, 12, 1, 2)
	_ = testAsked(&assembler, 1010)
	_ = testResolved(&assembler, 1010)
	expectText(testAsked(&assembler, 1160), "12/0:1", "the second try")
	_ = testAdd(&assembler, 1200, 12, 0, 2, resent = true)
	_ = testResolved(&assembler, 1200)
	expectRTT(&assembler, 120, "ambiguous, and no more than the estimate")
	_ = testAsked(&assembler, 1200 + VIDEO_REPAIR_PROBE_SECOND_MS + 1)
	expectRTT(&assembler, 120 + (40 - 120) / 8.0, "the second try's 40 ms, smoothed")
}

// ── A stream over a lossy path ────────────────────────────────────

// A stream in fragments: what each layer's frame and a keyframe take.
@(private = "file")
VideoSimulatedStream :: struct {
	name:      string,
	fps:       int,
	fragments: [3]int,
	keyframe:  int,
}

@(private = "file")
SIMULATED_CAMERA :: VideoSimulatedStream{"720p30, 1.5 Mbit/s", 30, {9, 6, 4}, 40}
@(private = "file")
SIMULATED_SECONDS :: 60
@(private = "file")
SIMULATED_JITTER_MS :: 4

@(private = "file")
VideoSimulatedPacket :: struct {
	dueMS:       i64,
	frameNumber: u32,
	index:       int,
	resent:      bool,
}

@(private = "file")
VideoSimulatedFrame :: struct {
	flags:   u8,
	layer:   u8,
	count:   int,
	sentMS:  i64,
	first:   int, // how many fragments were sent before it
	repeats: [common.VIDEO_FRAME_FRAGMENTS_MAX]u8,
}

@(private = "file")
VideoSimulation :: struct {
	stream:        VideoSimulatedStream,
	seconds:       int,
	// How many fragments the relay keeps for repairs besides their 300 ms, 0 for any number.
	relayKeeps:    int,
	rttMS:         i64,
	laterRTTMS:    i64, // the round trip in the second half
	loss:          f64,
	random:        u64,
	frames:        [dynamic]VideoSimulatedFrame,
	keyframeAsked: bool,
	toRelay:       [dynamic]VideoSimulatedPacket, // the sender's fragments, by send time
	toViewer:      [dynamic]VideoSimulatedPacket,
	nacks:         [dynamic]common.VideoNack,
	nackDueMS:     [dynamic]i64,
	requestDueMS:  i64, // a keyframe request on its way, 0 without
	// Results.
	decoded:       int,
	keyframes:     int,
	nackCount:     int,
	resent:        int,
	originals:     int,
	longestGapMS:  i64,
	mostHeld:      int, // fragments in the reassembler's store at once
}

// splitmix64, as the faults build's generator.
@(private = "file")
VideoSimulation_random :: proc(simulation: ^VideoSimulation) -> f64 {
	simulation.random += 0x9E3779B97F4A7C15
	z := simulation.random
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	z = z ~ (z >> 31)
	return f64(z >> 11) / f64(u64(1) << 53)
}

@(private = "file")
VideoSimulation_forward :: proc(
	simulation: ^VideoSimulation,
	nowMS: i64,
	frameNumber: u32,
	index: int,
	resent: bool,
) {
	if VideoSimulation_random(simulation) < simulation.loss {
		return
	}
	jitter := i64(VideoSimulation_random(simulation) * SIMULATED_JITTER_MS)
	dueMS := nowMS + simulation.rttMS / 2 + jitter
	append(&simulation.toViewer, VideoSimulatedPacket{dueMS, frameNumber, index, resent})
}

// The sender encodes a frame and spreads its fragments over half the frame interval.
@(private = "file")
VideoSimulation_encode :: proc(simulation: ^VideoSimulation, nowMS: i64, base: ^u32) {
	number := u32(len(simulation.frames))
	frame := VideoSimulatedFrame{sentMS = nowMS}
	if number > 0 {
		last := simulation.frames[number - 1]
		frame.first = last.first + last.count
	}
	if number == 0 || simulation.keyframeAsked {
		simulation.keyframeAsked = false
		simulation.keyframes += 1
		base^ = number
		frame.flags = KEYFRAME
		frame.count = simulation.stream.keyframe
	} else {
		frame.layer = u8(videoTemporalLayer(i64(number) - i64(base^), 3))
		frame.count = simulation.stream.fragments[frame.layer]
	}
	append(&simulation.frames, frame)
	for index in 0 ..< frame.count {
		dueMS := nowMS + i64(index * (1000 / simulation.stream.fps / 2) / frame.count)
		append(&simulation.toRelay, VideoSimulatedPacket{dueMS, number, index, false})
	}
}

// Runs simulation.seconds of the stream through a relay that keeps fragments for 300 ms and
// repeats each at most three times, as server/video_relay_cache.odin does, into the real
// reassembler and tracker, in steps of a millisecond.
@(private = "file")
VideoSimulation_run :: proc(simulation: ^VideoSimulation) {
	assembler: VideoReassembler
	VideoReassembler_init(&assembler, 3)
	defer VideoReassembler_destroy(&assembler)
	tracker: VideoFrameTracker
	VideoFrameTracker_init(&tracker, 3)
	base: u32
	lastDecodedMS := simulation.rttMS
	requestedMS := i64(-VIDEO_KEYFRAME_RETRY_MS)
	totalMS := i64(simulation.seconds * 1000)
	for nowMS := i64(0); nowMS < totalMS; nowMS += 1 {
		if nowMS == totalMS / 2 {
			simulation.rttMS = simulation.laterRTTMS
		}
		if simulation.requestDueMS != 0 && nowMS >= simulation.requestDueMS {
			simulation.requestDueMS = 0
			simulation.keyframeAsked = true
		}
		if nowMS * i64(simulation.stream.fps) / 1000 >= i64(len(simulation.frames)) {
			VideoSimulation_encode(simulation, nowMS, &base)
		}
		for len(simulation.toRelay) > 0 && simulation.toRelay[0].dueMS <= nowMS {
			packet := simulation.toRelay[0]
			ordered_remove(&simulation.toRelay, 0)
			simulation.originals += 1
			VideoSimulation_forward(simulation, nowMS, packet.frameNumber, packet.index, false)
		}
		for len(simulation.nacks) > 0 && simulation.nackDueMS[0] <= nowMS {
			nack := simulation.nacks[0]
			ordered_remove(&simulation.nacks, 0)
			ordered_remove(&simulation.nackDueMS, 0)
			for entry in nack.entries[:nack.entryCount] {
				frame := &simulation.frames[entry.frameNumber]
				start := int(entry.block) * common.VIDEO_NACK_BLOCK_FRAGMENTS
				end := min(start + common.VIDEO_NACK_BLOCK_FRAGMENTS, frame.count)
				for index in start ..< end {
					behind := simulation.originals - (frame.first + index)
					if (entry.mask >> uint(index - start)) & 1 == 0 ||
					   frame.repeats[index] >= 3 ||
					   nowMS - frame.sentMS > 300 ||
					   (simulation.relayKeeps > 0 && behind > simulation.relayKeeps) {
						continue
					}
					frame.repeats[index] += 1
					simulation.resent += 1
					number := entry.frameNumber
					VideoSimulation_forward(simulation, nowMS, number, index, true)
				}
			}
		}

		for at := 0; at < len(simulation.toViewer); {
			packet := simulation.toViewer[at]
			if packet.dueMS > nowMS {
				at += 1
				continue
			}
			ordered_remove(&simulation.toViewer, at)
			sent := simulation.frames[packet.frameNumber]
			length := FULL if packet.index < sent.count - 1 else 100
			fragment := VideoInboundFragment {
				flags         = sent.flags | (RESENT if packet.resent else 0),
				layer         = sent.layer,
				codec         = .VP9,
				frameNumber   = packet.frameNumber,
				fragmentIndex = u16(packet.index),
				fragmentCount = u16(sent.count),
				length        = u16(length),
			}
			_ = VideoReassembler_add(&assembler, &fragment, nowMS)
			simulation.mostHeld = max(simulation.mostHeld, assembler.store.used)
			VideoSimulation_take(simulation, &assembler, &tracker, nowMS, &lastDecodedMS)
		}
		if nowMS % VIDEO_REPAIR_POLL_MS != 0 {
			continue
		}
		VideoSimulation_take(simulation, &assembler, &tracker, nowMS, &lastDecodedMS)
		nack: common.VideoNack
		if VideoReassembler_collectNack(&assembler, nowMS, tracker.needKeyframe, &nack) {
			simulation.nackCount += 1
			if VideoSimulation_random(simulation) >= simulation.loss {
				append(&simulation.nacks, nack)
				append(&simulation.nackDueMS, nowMS + simulation.rttMS / 2)
			}
		}
		// The control channel is reliable; the server passes the request on to the sender.
		if tracker.needKeyframe &&
		   !VideoReassembler_hasKeyframe(&assembler) &&
		   nowMS > simulation.rttMS + 100 &&
		   nowMS - requestedMS >= VIDEO_KEYFRAME_RETRY_MS {
			requestedMS = nowMS
			simulation.requestDueMS = nowMS + simulation.rttMS
		}
	}
	simulation.longestGapMS = max(simulation.longestGapMS, totalMS - lastDecodedMS)
}

@(private = "file")
VideoSimulation_destroy :: proc(simulation: ^VideoSimulation) {
	delete(simulation.frames)
	delete(simulation.toRelay)
	delete(simulation.toViewer)
	delete(simulation.nacks)
	delete(simulation.nackDueMS)
}

@(private = "file")
VideoSimulation_take :: proc(
	simulation: ^VideoSimulation,
	assembler: ^VideoReassembler,
	tracker: ^VideoFrameTracker,
	nowMS: i64,
	lastDecodedMS: ^i64,
) {
	frame: VideoAssembledFrame
	for {
		resolved, ok := VideoReassembler_next(assembler, nowMS, tracker.needKeyframe, &frame)
		if !ok {
			return
		}
		if VideoFrameTracker_resolve(tracker, resolved) == .Decode {
			simulation.decoded += 1
			simulation.longestGapMS = max(simulation.longestGapMS, nowMS - lastDecodedMS^)
			lastDecodedMS^ = nowMS
		}
	}
}

// The targets of #223 on real round trips: at least 25 of 30 frames a second at 1 % loss, and
// usable video at 5 %. The loss hits originals, repairs and NACKs alike. With
// HAYCHAT_VIDEO_REPAIR_TABLE=1 the test logs every row, also at 10 % and at a 200 ms round trip
// (docs/video-manual-test.md, Measurements).
@(test)
testVideoRepairOverARoundTrip :: proc(t: ^testing.T) {
	_, table := os.lookup_env("HAYCHAT_VIDEO_REPAIR_TABLE", context.temp_allocator)
	for rttMS in ([4]i64{10, 50, 100, 200}) {
		for loss in ([3]f64{0.01, 0.05, 0.1}) {
			if !table && (rttMS == 200 || loss == 0.1) {
				continue
			}
			simulation := VideoSimulation {
				stream     = SIMULATED_CAMERA,
				seconds    = SIMULATED_SECONDS,
				rttMS      = rttMS,
				laterRTTMS = rttMS,
				loss       = loss,
				random     = 7,
			}
			VideoSimulation_run(&simulation)
			VideoSimulation_destroy(&simulation)
			fps := f64(simulation.decoded) / SIMULATED_SECONDS
			if table {
				log.infof(
					"| %d ms | %.0f %% | %.1f | %d | %d | %.1f %% | %d ms |",
					rttMS,
					loss * 100,
					fps,
					simulation.keyframes,
					simulation.nackCount,
					100 * f64(simulation.resent) / f64(simulation.originals),
					simulation.longestGapMS,
				)
			}
			if rttMS > 100 || loss > 0.05 {
				continue
			}
			wantFPS := 25.0 if loss == 0.01 else 20.0
			assert(
				fps >= wantFPS,
				fmt.tprintf(
					"%d ms, %v loss: expected at least %v fps, got %.1f",
					rttMS,
					loss,
					wantFPS,
					fps,
				),
			)
		}
	}
}

// How many full fragments the relay keeps of a stream with this target, whatever their age: 512 KiB
// for every begun 512 KiB of 700 ms at the target, 4 MiB at most (videoRelayStreamCachesFor in
// server/video_relay_cache.odin). Until #284 it was 512 KiB for every stream.
@(private = "file")
SIMULATED_RELAY_CACHE_BYTES :: 512 * 1024
@(private = "file")
simulatedRelayKeeps :: proc(kbps: int) -> int {
	bytes := kbps * 1000 / 8 * 700 / 1000
	caches := clamp((bytes + SIMULATED_RELAY_CACHE_BYTES - 1) / SIMULATED_RELAY_CACHE_BYTES, 1, 8)
	return caches * (SIMULATED_RELAY_CACHE_BYTES / common.SERVER_VIDEO_FRAGMENT_MAX_SIZE)
}

// Repairs work up to the 50 Mbit/s an admin may allow a stream, with frames and keyframes many
// times the default's: the relay keeps enough of them, and the frames that wait for one always fit
// the receiver's store, so its limit, which is there for a sender that means harm, changes nothing.
// Until the viewer has measured the round trip, which it takes for 100 ms at first, it repairs no
// top layer, so the frame rate is taken over 20 s. With HAYCHAT_VIDEO_REPAIR_TABLE=1 the test logs
// a minute of each, also with a relay that keeps every fragment for 300 ms and with one that keeps
// 512 KiB.
@(test)
testVideoRepairAtHighBitrates :: proc(t: ^testing.T) {
	_, table := os.lookup_env("HAYCHAT_VIDEO_REPAIR_TABLE", context.temp_allocator)
	// The keyframes are the largest that testVideoKeyframeSizes measured, at 50 Mbit/s the largest
	// that is ever sent. The base layer has 40 % of the bits, as the encoder is told, except in the
	// second: a stream whose base-layer frames alone are large.
	Case :: struct {
		stream: VideoSimulatedStream,
		kbps:   int,
	}
	cases := [?]Case {
		{{"screen 1080p30", 30, {16, 11, 7}, 105}, 3000},
		{{"screen 1440p30, large base", 30, {80, 16, 8}, 307}, 8000},
		{{"camera 1440p30", 30, {109, 72, 48}, 120}, 20000},
		{{"screen 1440p30", 30, {109, 72, 48}, 567}, 20000},
		{{"screen 1440p60", 60, {55, 36, 24}, 821}, 20000},
		{{"screen 2160p30", 30, {272, 180, 121}, common.VIDEO_FRAME_FRAGMENTS_MAX}, 50000},
		{{"screen 2160p60", 60, {136, 90, 60}, common.VIDEO_FRAME_FRAGMENTS_MAX}, 50000},
	}
	fixed := SIMULATED_RELAY_CACHE_BYTES / common.SERVER_VIDEO_FRAGMENT_MAX_SIZE
	assert(simulatedRelayKeeps(3000) == fixed, "expected the default's cache as before")
	for testCase in cases {
		stream := testCase.stream
		sized := simulatedRelayKeeps(testCase.kbps)
		for rttMS in ([3]i64{50, 100, 200}) {
			for loss in ([2]f64{0.01, 0.05}) {
				unlimited: VideoSimulation
				for relayKeeps, relay in ([3]int{0, sized, fixed}) {
					if !table && (rttMS == 100 || relay == 2 || rttMS == 50 && relay == 0) {
						continue
					}
					seconds := 20 if rttMS == 50 else 5
					simulation := VideoSimulation {
						stream     = stream,
						seconds    = SIMULATED_SECONDS if table else seconds,
						relayKeeps = relayKeeps,
						rttMS      = rttMS,
						laterRTTMS = rttMS,
						loss       = loss,
						random     = 7,
					}
					VideoSimulation_run(&simulation)
					VideoSimulation_destroy(&simulation)
					fps := f64(simulation.decoded) / f64(simulation.seconds)
					if relay == 0 {
						unlimited = simulation
					} else if relay == 1 && unlimited.seconds > 0 {
						assert(
							simulation.decoded == unlimited.decoded &&
							simulation.resent == unlimited.resent &&
							simulation.keyframes == unlimited.keyframes,
							fmt.tprintf(
								"%s, %d ms, %v loss: expected the relay to keep enough",
								stream.name,
								rttMS,
								loss,
							),
						)
					}
					if table {
						log.infof(
							"| %s, %d Mbit/s | %d ms, %.0f %% | %d fragments | %.1f, %d | %d |",
							stream.name,
							testCase.kbps / 1000,
							rttMS,
							loss * 100,
							relayKeeps,
							fps,
							simulation.keyframes,
							simulation.mostHeld,
						)
					}
					assert(
						simulation.mostHeld < VIDEO_REASSEMBLY_FRAGMENTS_MAX,
						fmt.tprintf(
							"%s, %d ms, %v loss: expected the store never full, got %d",
							stream.name,
							rttMS,
							loss,
							simulation.mostHeld,
						),
					)
					assert(
						rttMS != 50 || relay != 1 || fps >= f64(stream.fps) * 0.9,
						fmt.tprintf("%s, %v loss: got only %.1f fps", stream.name, loss, fps),
					)
				}
			}
		}
	}
}

// A round trip that grows or shrinks at once (another route, a queue filling up) costs a few
// frames, not the repairs from then on.
@(test)
testVideoRepairFollowsAChangedRoundTrip :: proc(t: ^testing.T) {
	for change in ([4][2]i64{{4, 84}, {10, 200}, {100, 10}, {200, 50}}) {
		simulation := VideoSimulation {
			stream     = SIMULATED_CAMERA,
			seconds    = SIMULATED_SECONDS,
			rttMS      = change[0],
			laterRTTMS = change[1],
			loss       = 0.02,
			random     = 11,
		}
		VideoSimulation_run(&simulation)
		VideoSimulation_destroy(&simulation)
		fps := f64(simulation.decoded) / SIMULATED_SECONDS
		assert(
			fps >= 26 && simulation.keyframes <= 8,
			fmt.tprintf(
				"%d to %d ms: expected at least 26 fps and 8 keyframes at most, got %.1f and %d",
				change[0],
				change[1],
				fps,
				simulation.keyframes,
			),
		)
	}
}

// Whatever arrives, in any order, frames come out in order, whole ones with every byte, and the
// NACKs are ones the relay takes.
@(test)
testVideoReassemblerSurvivesArbitraryFragments :: proc(t: ^testing.T) {
	simulation: VideoSimulation // for its random numbers
	below :: proc(simulation: ^VideoSimulation, limit: int) -> int {
		return min(int(VideoSimulation_random(simulation) * f64(limit)), limit - 1)
	}
	frame := new(VideoAssembledFrame)
	defer free(frame)
	joined := 0
	for run in 0 ..< 40 {
		simulation.random = u64(run)
		assembler: VideoReassembler
		VideoReassembler_init(&assembler, 1 + run % 3)
		defer VideoReassembler_destroy(&assembler)
		// Some runs reach the last frame number there is.
		newest := u32(0) if run % 4 != 0 else max(u32) - 100
		nowMS := i64(0)
		last := i64(-1)
		asked := 0
		for step in 0 ..< 1500 {
			nowMS += i64(below(&simulation, 12))
			if below(&simulation, 3) == 0 {
				newest = max(newest, newest + u32(below(&simulation, 4)))
			}
			if below(&simulation, 400) == 0 {
				newest = max(newest, newest + 1000)
			}
			// Usually what a frame of this number would have, else anything.
			n := newest - min(newest, u32(below(&simulation, 6)))
			// Small ones in half of the runs, or hardly any larger frame would be complete.
			count := 1 + int(n % 5) * (40 if run % 2 == 0 else 1)
			flags := u8(0)
			if n % 50 == 0 || step == 0 {
				flags = KEYFRAME
			}
			layer := u8(videoTemporalLayer(i64(n % 50), assembler.layers))
			if below(&simulation, 20) == 0 {
				count = below(&simulation, common.VIDEO_FRAME_FRAGMENTS_MAX + 2)
				flags = u8(below(&simulation, 256))
				layer = u8(below(&simulation, 256))
			}
			if below(&simulation, 4) == 0 {
				flags |= RESENT
			}
			index := below(&simulation, max(count, 1) + 1)
			length := FULL if index != count - 1 else 1 + below(&simulation, FULL)
			fragment := testVideoFragment(
				n,
				index,
				count,
				length,
				flags = flags,
				layer = layer,
				fill = u8(n),
			)
			_ = VideoReassembler_add(&assembler, &fragment, nowMS)
			keyframeOnly := below(&simulation, 5) == 0
			for {
				resolved, ok := VideoReassembler_next(&assembler, nowMS, keyframeOnly, frame)
				if !ok {
					break
				}
				assert(
					i64(resolved.frameNumber) > last,
					fmt.tprintf("run %d: frame %d after %d", run, resolved.frameNumber, last),
				)
				last = i64(resolved.frameNumber)
				if resolved.complete {
					assert(len(frame.data) > 0, "expected a complete frame to have its bytes")
					joined += int(len(frame.data) > FULL)
					for at := 0; at < len(frame.data); at += FULL {
						end := min(at + FULL, len(frame.data)) - 1
						expected := u8(resolved.frameNumber) + u8(at / FULL)
						assert(
							frame.data[at] == expected && frame.data[end] == expected,
							"expected every fragment where it belongs",
						)
					}
				}
			}
			held := 0
			for slot in assembler.slots {
				if slot.state == .Assembling || slot.state == .Complete {
					held += int(slot.received)
				}
			}
			assert(held == assembler.store.used, "expected only held fragments in the store")
			nack: common.VideoNack
			if VideoReassembler_collectNack(&assembler, nowMS, keyframeOnly, &nack) {
				plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
				_, encoded := common.encodeVideoNack(nack, plaintext[:])
				assert(encoded, fmt.tprintf("run %d: %v does not encode", run, nack))
				asked += 1
			}
			received, lost := VideoReassembler_takeLoss(&assembler)
			assert(received >= 0 && lost >= 0, "expected no negative counts")
		}
		assert(asked > 10, fmt.tprintf("run %d: expected NACKs, got %d", run, asked))
	}
	assert(joined > 100, fmt.tprintf("expected frames of several fragments, got %d", joined))
}
