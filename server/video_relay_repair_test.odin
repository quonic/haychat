package server

import "../common"
import "core:fmt"
import "core:mem"
import "core:testing"
import "core:time"

// The relay's fragment cache and its answers to NACKs (protocol 44, #223), and the drops it
// counts for the sender (#232). The peers, the sink and the clock are video_relay_test.odin's.

VRT_RESENT :: common.VIDEO_FRAGMENT_FLAG_RESENT

@(private = "file")
videoCacheTestStore :: proc(
	cache: ^VideoRelayCache,
	frame: u32,
	index: u16,
	length: int,
	now: i64 = 0,
	layer: u8 = 0,
) {
	encoded: [common.SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8
	for &value, position in encoded {
		value = u8(int(frame) * 7 + int(index) * 13 + position)
	}
	encoded[common.SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET] = 0
	VideoRelayCache_store(
		cache,
		common.ClientVideoFragment{frameNumber = frame, fragmentIndex = index, layer = layer},
		encoded[:length],
		now,
	)
}

// What the router gives the relay for a target of megabits a second.
@(private = "file")
videoCacheTestRate :: proc(megabits: int) -> int {
	return megabits * 1_000_000 / 8 * 3 / 2
}

// Every kept fragment is whole, at bytes no other kept fragment uses.
@(private = "file")
videoCacheTestVerify :: proc(cache: ^VideoRelayCache) {
	used: u32
	for position in cache.tail ..< cache.head {
		fragment, encoded := VideoRelayCache_at(cache, position)
		used += fragment.span
		for value, index in encoded {
			expected := u8(
				int(fragment.frameNumber) * 7 + int(fragment.fragmentIndex) * 13 + index,
			)
			if index == common.SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET {
				expected = VRT_RESENT
			}
			if value != expected { // formatting a message for every byte would take seconds
				place := fmt.tprintf("position %d byte %d", position, index)
				panic(fmt.tprintf("%s: %d, not %d", place, value, expected))
			}
		}
	}
	assert(
		used == cache.usedBytes && used <= VIDEO_RELAY_CACHE_BYTES,
		fmt.tprintf("expected %d bytes accounted, got %d", used, cache.usedBytes),
	)
}

@(test)
testVideoRelayCacheIsBounded :: proc(t: ^testing.T) {
	_ = t
	cache := VideoRelayCache_create()
	defer VideoRelayCache_destroy(cache)

	// By fragments: small ones fill the table long before the bytes.
	for index in 0 ..< VIDEO_RELAY_CACHE_FRAGMENTS + 100 {
		videoCacheTestStore(cache, u32(index / 50), u16(index % 50), 30)
	}
	assert(
		cache.head - cache.tail == VIDEO_RELAY_CACHE_FRAGMENTS && cache.tail == 100,
		fmt.tprintf("expected the oldest 100 dropped, got tail %d", cache.tail),
	)
	videoCacheTestVerify(cache)
	_, _, _, found := VideoRelayCache_findFrame(cache, 1)
	assert(!found, "expected frame 1 pushed out")
	first, end, _, partFound := VideoRelayCache_findFrame(cache, 2)
	assert(
		partFound && first == 100 && end == 150,
		fmt.tprintf("expected frame 2 whole, got %d ..< %d", first, end),
	)

	// By bytes: full-size fragments wrap around the ring many times, sizes mixed so the end is
	// hit at different offsets.
	VideoRelayCache_clear(cache)
	stored := 0
	for index in 0 ..< 4000 {
		length := common.SERVER_VIDEO_FRAGMENT_MAX_SIZE - index % 97
		videoCacheTestStore(cache, u32(1000 + index / 20), u16(index % 20), length)
		stored += length
		if index % 131 == 0 {
			videoCacheTestVerify(cache)
		}
	}
	assert(stored > 8 * VIDEO_RELAY_CACHE_BYTES, "expected the ring to have wrapped")
	kept := cache.head - cache.tail
	assert(
		kept >= 435 && kept <= 455,
		fmt.tprintf("expected 512 KiB of fragments of about 1176 bytes, got %d", kept),
	)
	videoCacheTestVerify(cache)
	// The frame half pushed out is found with only what is left of it.
	oldest := cache.fragments[cache.tail % VIDEO_RELAY_CACHE_FRAGMENTS]
	first, end, _, partFound = VideoRelayCache_findFrame(cache, oldest.frameNumber)
	assert(
		partFound && first == cache.tail && end > first,
		"expected the oldest frame clipped to what is kept",
	)

	VideoRelayCache_clear(cache)
	assert(cache.usedBytes == 0 && cache.head == cache.tail, "expected an empty cache")
	_, _, _, found = VideoRelayCache_findFrame(cache, oldest.frameNumber)
	assert(!found, "expected nothing found in an empty cache")
}

// A cleared cache keeps nothing of a plaintext room's video, wherever the ring was.
@(test)
testVideoRelayCacheClearZeroesTheVideo :: proc(t: ^testing.T) {
	_ = t
	cache := VideoRelayCache_create()
	defer VideoRelayCache_destroy(cache)
	written :: proc(cache: ^VideoRelayCache) -> int {
		count := 0
		for value in cache.bytes {
			count += int(value != 0)
		}
		return count
	}
	MAX :: common.SERVER_VIDEO_FRAGMENT_MAX_SIZE
	// A few fragments; a ring filled to its end; one that wrapped, so the newest are at its
	// start; and one that ran empty by age, which starts writing at the front again.
	counts := [?]int{3, VIDEO_RELAY_CACHE_BYTES / MAX, VIDEO_RELAY_CACHE_BYTES / MAX * 2 + 7, 40}
	for count, round in counts {
		for index in 0 ..< count {
			videoCacheTestStore(cache, u32(index / 20), u16(index % 20), MAX)
		}
		if round == len(counts) - 1 {
			VideoRelayCache_expire(cache, VIDEO_RELAY_CACHE_MAX_AGE_NANOS + 1)
			assert(cache.head == cache.tail, "expected everything expired")
			videoCacheTestStore(cache, 9, 0, MAX, VIDEO_RELAY_CACHE_MAX_AGE_NANOS + 1)
		}
		assert(written(cache) > MAX / 2, "expected video in the cache")
		VideoRelayCache_clear(cache)
		left := written(cache)
		assert(left == 0, fmt.tprintf("round %d: %d bytes of video left", round, left))
	}
}

// The write offset may stop anywhere before the ring's end, also exactly on it (that once wrote
// past the buffer and took the server down).
@(test)
testVideoRelayCacheWrapsAtEveryDistance :: proc(t: ^testing.T) {
	_ = t
	MAX :: common.SERVER_VIDEO_FRAGMENT_MAX_SIZE
	cache := VideoRelayCache_create()
	defer VideoRelayCache_destroy(cache)
	distances := [?]int{0, 1, 24, 25, 500, MAX - 1, MAX, MAX + 1}
	for distance in distances {
		VideoRelayCache_clear(cache)
		index := 0
		// The first round fills an empty ring, the others one whose oldest are in the way.
		for round in 0 ..< 3 {
			for {
				left := VIDEO_RELAY_CACHE_BYTES - distance - int(cache.writeOffset)
				if left <= 0 {
					break
				}
				// Never leave a rest too small for a fragment's header.
				length := MAX if left >= 2 * MAX else (left / 2 if left > MAX else left)
				videoCacheTestStore(cache, u32(index / 20), u16(index % 20), length)
				index += 1
			}
			assert(
				int(cache.writeOffset) == VIDEO_RELAY_CACHE_BYTES - distance,
				fmt.tprintf("expected to stop %d bytes before the end", distance),
			)
			videoCacheTestStore(cache, u32(index / 20), u16(index % 20), MAX)
			index += 1
			expected := MAX if distance < MAX else VIDEO_RELAY_CACHE_BYTES - distance + MAX
			assert(
				int(cache.writeOffset) == expected,
				fmt.tprintf(
					"round %d, %d bytes left: expected offset %d after, got %d",
					round,
					distance,
					expected,
					cache.writeOffset,
				),
			)
			videoCacheTestVerify(cache)
			if distance >= MAX { // it fitted; the next one wraps
				videoCacheTestStore(cache, u32(index / 20), u16(index % 20), MAX)
				index += 1
				videoCacheTestVerify(cache)
			}
		}
	}
	// Sizes that divide the ring land on its end every time round.
	VideoRelayCache_clear(cache)
	for index in 0 ..< 3 * VIDEO_RELAY_CACHE_BYTES / 1024 + 5 {
		videoCacheTestStore(cache, u32(index / 20), u16(index % 20), 1024)
	}
	kept := cache.head - cache.tail
	assert(
		kept == VIDEO_RELAY_CACHE_BYTES / 1024,
		fmt.tprintf("expected the ring full to the last byte, got %d fragments", kept),
	)
	videoCacheTestVerify(cache)
}

@(test)
testVideoRelayCacheExpiresByAge :: proc(t: ^testing.T) {
	_ = t
	cache := VideoRelayCache_create()
	defer VideoRelayCache_destroy(cache)
	interval := i64(33 * time.Millisecond)
	for frame in 0 ..< 60 {
		for index in 0 ..< 3 {
			videoCacheTestStore(cache, u32(frame), u16(index), 500, i64(frame) * interval)
		}
	}
	// 300 ms at 33 ms a frame: the newest and the nine before it.
	frames := int(VIDEO_RELAY_CACHE_MAX_AGE_NANOS / interval) + 1
	assert(
		cache.head - cache.tail == u64(frames * 3),
		fmt.tprintf("expected %d frames kept, got %d", frames, (cache.head - cache.tail) / 3),
	)
	_, _, _, found := VideoRelayCache_findFrame(cache, u32(59 - frames))
	assert(!found, "expected an old frame expired")
	_, _, _, found = VideoRelayCache_findFrame(cache, u32(60 - frames))
	assert(found, "expected the oldest young frame kept")
	// Nothing new arrives: the rest expires when it is asked for.
	VideoRelayCache_expire(cache, 59 * interval + VIDEO_RELAY_CACHE_MAX_AGE_NANOS + 1)
	assert(cache.head == cache.tail && cache.usedBytes == 0, "expected everything expired")

	// A late fragment of a frame 64 back never hides the frame that has its table entry now.
	videoCacheTestStore(cache, 164, 0, 100, 100 * interval, layer = 2)
	videoCacheTestStore(cache, 100, 0, 100, 100 * interval)
	first, end, layer, frameFound := VideoRelayCache_findFrame(cache, 164)
	assert(
		frameFound && end - first == 1 && layer == 2,
		"expected the newer frame kept in the table",
	)
}

@(test)
testVideoRelayRepeatCounts :: proc(t: ^testing.T) {
	_ = t
	counts: VideoRelayRepeatCounts
	for slot in ([?]int{0, 31, 32, VIDEO_RELAY_CACHE_FRAGMENTS - 1}) {
		for expected in 1 ..= VIDEO_RELAY_REPEATS_MAX {
			videoRelayRepeatAdd(&counts, slot)
			got := videoRelayRepeatCount(&counts, slot)
			assert(got == expected, fmt.tprintf("slot %d: %d, not %d", slot, got, expected))
		}
	}
	videoRelayRepeatClear(&counts, 31)
	assert(
		videoRelayRepeatCount(&counts, 31) == 0 &&
		videoRelayRepeatCount(&counts, 0) == VIDEO_RELAY_REPEATS_MAX &&
		videoRelayRepeatCount(&counts, 32) == VIDEO_RELAY_REPEATS_MAX &&
		videoRelayRepeatCount(&counts, 1) == 0,
		"expected each slot counted by itself",
	)
}

// ── NACKs ────────────────────────────────────────────────────────

// Sends a NACK of client's for fragments (frame, index) of senderUserId's stream.
@(private = "file")
videoNackTestSend :: proc(
	relay: ^VideoRelay,
	client: ^VideoRelayTestClient,
	senderUserId: u32,
	fragments: [][2]u32,
	kind: common.VideoStreamKind = .Camera,
	roomId: u32 = VIDEO_RELAY_TEST_ROOM,
) {
	nack := common.VideoNack {
		roomId       = roomId,
		senderUserId = senderUserId,
		kind         = kind,
	}
	for fragment in fragments {
		assert(common.VideoNack_add(&nack, fragment[0], int(fragment[1])), "expected room")
	}
	plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
	n, ok := common.encodeVideoNack(nack, plaintext[:])
	assert(ok, "expected the test NACK to encode")
	videoNackTestSendPlaintext(relay, client, plaintext[:n])
}

@(private = "file")
videoNackTestSendPlaintext :: proc(
	relay: ^VideoRelay,
	client: ^VideoRelayTestClient,
	plaintext: []u8,
) {
	datagram: [common.VIDEO_NACK_DATAGRAM_MAX_SIZE]u8
	n, ok := common.sealVideoNackDatagram(
		&client.transport.videoSend,
		client.sessionID,
		plaintext,
		datagram[:],
	)
	assert(ok, "expected the test NACK to seal")
	VideoRelay_handleDatagram(relay, client.peerId, datagram[:n])
}

@(private = "file")
VideoNackTestSetup :: struct {
	relay:   VideoRelay,
	sink:    VideoRelayTestSink,
	a, b, c: VideoRelayTestClient, // A sends; B and C may watch
}

@(private = "file")
videoNackTestInit :: proc(setup: ^VideoNackTestSetup) {
	videoRelayTestInit(&setup.relay, &setup.sink)
	setup.a = videoRelayTestOpenPeer(&setup.relay, 1, 101)
	setup.b = videoRelayTestOpenPeer(&setup.relay, 2, 102)
	setup.c = videoRelayTestOpenPeer(&setup.relay, 3, 103)
}

@(private = "file")
videoNackTestDeinit :: proc(setup: ^VideoNackTestSetup) {
	VideoRelayTestClient_deinit(&setup.a)
	VideoRelayTestClient_deinit(&setup.b)
	VideoRelayTestClient_deinit(&setup.c)
	videoRelayTestDeinit(&setup.relay, &setup.sink)
}

@(private = "file")
videoNackTestFrame :: proc(setup: ^VideoNackTestSetup, spec: VideoRelayTestFrame) {
	spec := spec
	spec.count = max(spec.count, 1)
	for index in 0 ..< spec.count {
		spec.index = index
		videoRelayTestSend1(&setup.relay, &setup.a, spec)
	}
}

// A repair goes to the viewer that asked and nobody else, with the same bytes, the RESENT flag
// and that viewer's next sequence number.
@(test)
testVideoRelayRepairsForTheAskerOnly :: proc(t: ^testing.T) {
	_ = t
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	videoRelayTestRoute(
		relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101)},
		{{peerId = 2, layer = 2}, {peerId = 3, layer = 2}},
		encrypted = true,
	)
	flags := VRT_KEY | VRT_SEALED
	version := u8(common.VIDEO_E2EE_VERSION)
	videoNackTestFrame(
		&setup,
		{frame = 0, count = 3, flags = flags, first = version, length = 1200},
	)
	lastSequence: u64
	for entry in sink.sent {
		if entry.peerId == 2 {
			lastSequence = u64(entry.data[1])
		}
	}
	_ = videoRelayTestTake(sink, &setup.b)
	_ = videoRelayTestTake(sink, &setup.c)
	assert(len(sink.sent) == 0, "expected the originals taken")

	bytesBefore := relay.stats.bytesOut
	videoNackTestSend(relay, &setup.b, 101, {{0, 1}, {0, 2}})
	assert(len(sink.sent) == 2, fmt.tprintf("expected two repairs, got %d", len(sink.sent)))
	for entry, index in sink.sent {
		assert(entry.peerId == 2, "expected repairs only for the viewer that asked")
		assert(
			u64(entry.data[1]) == lastSequence + 1 + u64(index),
			"expected a fresh sequence number for every repair",
		)
	}
	got := videoRelayTestTake(sink, &setup.b)
	assert(
		len(got) == 2 && got[0].index == 1 && got[1].index == 2,
		fmt.tprintf("expected fragments 1 and 2, got %s", videoRelayTestFrames(got[:])),
	)
	for repaired in got {
		assert(
			repaired.flags == flags | VRT_RESENT &&
			repaired.first == version &&
			repaired.length == 1200 &&
			repaired.senderUserId == 101,
			fmt.tprintf("expected the fragment as it was, marked RESENT, got %v", repaired),
		)
	}
	datagramBytes := u64(common.VIDEO_DATAGRAM_MAX_SIZE)
	assert(
		relay.stats.nacksIn == 1 &&
		relay.stats.fragmentsResent == 2 &&
		relay.stats.bytesResent == 2 * datagramBytes &&
		relay.stats.bytesOut == bytesBefore + 2 * datagramBytes,
		fmt.tprintf("expected the repairs counted as egress, got %v", relay.stats),
	)

	// A sender cannot mark its own fragments as repairs.
	videoNackTestFrame(&setup, {frame = 1, flags = VRT_SEALED | VRT_RESENT, first = version})
	got = videoRelayTestTake(sink, &setup.c)
	assert(
		len(got) == 1 && got[0].flags == VRT_SEALED,
		"expected the RESENT flag cleared on ingress",
	)
}

// What a viewer never got, or no longer gets, is never sent for the asking, and asking for a
// stream one may not see looks the same as asking for one that does not exist.
@(test)
testVideoRelayRefusesNacksItMustNotAnswer :: proc(t: ^testing.T) {
	_ = t
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	route :: proc(relay: ^VideoRelay, layer: u8) {
		videoRelayTestRoute(
			relay,
			{1, 2, 3},
			{videoRelayTestStream(1, 101)},
			{{peerId = 2, layer = layer}},
		)
	}
	route(relay, 1)
	videoNackTestFrame(&setup, {frame = 0}) // B is still gated: no keyframe yet
	videoNackTestFrame(&setup, {frame = 1, flags = VRT_KEY})
	videoNackTestFrame(&setup, {frame = 2, layer = 2}) // above B's layer
	videoNackTestFrame(&setup, {frame = 3, layer = 1, flags = VRT_SYNC})
	got := videoRelayTestTake(sink, &setup.b)
	assert(videoRelayTestFrames(got[:]) == "1.0,3.0", "expected B to get frames 1 and 3")

	skips := &relay.stats.repairSkips
	videoNackTestSend(relay, &setup.b, 101, {{0, 0}, {2, 0}, {9, 0}})
	assert(
		len(sink.sent) == 0 && skips[.NotForwarded] == 3,
		fmt.tprintf("expected frames B never got refused, got %v", skips),
	)
	// B dropped to the base layer since: frame 3 is above it now, frame 1 is not.
	route(relay, 0)
	videoNackTestSend(relay, &setup.b, 101, {{1, 0}, {3, 0}})
	got = videoRelayTestTake(sink, &setup.b)
	assert(
		videoRelayTestFrames(got[:]) == "1.0" && skips[.AboveLayer] == 1,
		fmt.tprintf("expected only the base layer repaired, got %v", skips),
	)

	// C watches nothing: an existing stream and one that does not exist go the same way, with
	// no answer.
	drops := &relay.stats.nackDrops
	videoNackTestSend(relay, &setup.c, 101, {{1, 0}})
	assert(drops[.NotWatching] == 1 && len(sink.sent) == 0, "expected no answer to C")
	videoNackTestSend(relay, &setup.c, 999, {{1, 0}})
	videoNackTestSend(relay, &setup.c, 101, {{1, 0}}, kind = .Screen)
	assert(
		drops[.NotWatching] == 3 && len(sink.sent) == 0 && skips[.NotForwarded] == 3,
		"expected a missing stream to be dropped like a hidden one",
	)
	// Nor does the sender repair its own stream.
	videoNackTestSend(relay, &setup.a, 101, {{1, 0}})
	assert(drops[.NotWatching] == 4 && len(sink.sent) == 0, "expected no echo to the sender")

	videoNackTestSend(relay, &setup.b, 101, {{1, 0}}, roomId = VIDEO_RELAY_TEST_ROOM + 1)
	assert(relay.stats.drops[.WrongRoom] == 1, "expected another room's NACK dropped")
	videoNackTestSendPlaintext(relay, &setup.b, {1, 2, 3})
	assert(drops[.Malformed] == 1, "expected a malformed NACK dropped")

	// A replayed NACK and one under the wrong key open as badly as a fragment would.
	plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
	nack := common.VideoNack {
		roomId       = VIDEO_RELAY_TEST_ROOM,
		senderUserId = 101,
	}
	_ = common.VideoNack_add(&nack, 1, 0)
	n, _ := common.encodeVideoNack(nack, plaintext[:])
	datagram: [common.VIDEO_NACK_DATAGRAM_MAX_SIZE]u8
	sealed, _ := common.sealVideoNackDatagram(
		&setup.b.transport.videoSend,
		setup.b.sessionID,
		plaintext[:n],
		datagram[:],
	)
	VideoRelay_handleDatagram(relay, 3, datagram[:sealed])
	assert(relay.stats.drops[.BadTag] == 1, "expected B's NACK refused from C")
	VideoRelay_handleDatagram(relay, 2, datagram[:sealed])
	assert(len(sink.sent) == 1, "expected B's NACK answered")
	VideoRelay_handleDatagram(relay, 2, datagram[:sealed])
	assert(
		len(sink.sent) == 1 && relay.stats.drops[.Replayed] == 1,
		"expected a replayed NACK dropped",
	)
}

// The limits: a fragment goes to one viewer at most VIDEO_RELAY_REPEATS_MAX times again, also
// across routes, and only while it is cached; a session's NACKs are counted out per second.
@(test)
testVideoRelayRepairLimits :: proc(t: ^testing.T) {
	_ = t
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	route :: proc(relay: ^VideoRelay) {
		videoRelayTestRoute(
			relay,
			{1, 2, 3},
			{videoRelayTestStream(1, 101)},
			{{peerId = 2, layer = 2}, {peerId = 3, layer = 2}},
		)
	}
	route(relay)
	videoNackTestFrame(&setup, {frame = 0, count = 2, flags = VRT_KEY})
	clear(&sink.sent)
	skips := &relay.stats.repairSkips
	for attempt in 1 ..= VIDEO_RELAY_REPEATS_MAX + 2 {
		videoNackTestSend(relay, &setup.b, 101, {{0, 1}})
		if attempt == 1 {
			route(relay) // the counts and the cache survive a new route
		}
	}
	assert(
		len(sink.sent) == VIDEO_RELAY_REPEATS_MAX && skips[.Repeated] == 2,
		fmt.tprintf("expected 3 repairs of one fragment, got %d", len(sink.sent)),
	)
	// The other viewer and the other fragment have counts of their own.
	videoNackTestSend(relay, &setup.c, 101, {{0, 1}})
	videoNackTestSend(relay, &setup.b, 101, {{0, 0}})
	assert(len(sink.sent) == VIDEO_RELAY_REPEATS_MAX + 2, "expected both answered")
	clear(&sink.sent)

	// Every fragment of a frame, asked for without knowing how many there are.
	videoNackTestFrame(&setup, {frame = 1, count = 5})
	clear(&sink.sent)
	{
		nack := common.VideoNack {
			roomId       = VIDEO_RELAY_TEST_ROOM,
			senderUserId = 101,
		}
		_ = common.VideoNack_addMask(&nack, 1, 0, max(u64))
		plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
		n, _ := common.encodeVideoNack(nack, plaintext[:])
		videoNackTestSendPlaintext(relay, &setup.b, plaintext[:n])
	}
	assert(len(sink.sent) == 5, fmt.tprintf("expected the whole frame, got %d", len(sink.sent)))
	clear(&sink.sent)

	// A keyframe empties the cache: what came before it is useless.
	videoNackTestFrame(&setup, {frame = 2, flags = VRT_KEY})
	clear(&sink.sent)
	videoNackTestSend(relay, &setup.c, 101, {{1, 0}, {2, 0}})
	assert(
		len(sink.sent) == 1 && skips[.NotCached] == 1,
		fmt.tprintf("expected only the keyframe left, got %v", skips),
	)
	// And so does time.
	clear(&sink.sent)
	sink.nowNanos += VIDEO_RELAY_CACHE_MAX_AGE_NANOS + 1
	videoNackTestSend(relay, &setup.c, 101, {{2, 0}})
	assert(len(sink.sent) == 0 && skips[.NotCached] == 2, "expected the keyframe expired")

	// NACKs over the rate are dropped before they are opened.
	sink.nowNanos += i64(time.Second)
	for _ in 0 ..< common.VIDEO_NACKS_PER_SECOND + 25 {
		videoNackTestSend(relay, &setup.c, 101, {{2, 0}})
	}
	assert(
		relay.stats.nackDrops[.RateLimited] == 25,
		fmt.tprintf("expected 25 over the rate, got %v", relay.stats.nackDrops),
	)
	videoNackTestSend(relay, &setup.b, 101, {{2, 0}})
	assert(relay.stats.nackDrops[.RateLimited] == 25, "expected the limit per viewer")
}

// The repeats counted for a fragment end with it: not before its slot is taken, and then for every
// viewer. The stream is at a target that gives it one cache.
@(test)
testVideoRelayRepeatsEndWithTheFragment :: proc(t: ^testing.T) {
	_ = t
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	videoRelayTestRoute(
		relay,
		{1, 2, 3},
		{videoRelayTestStream(1, 101, maxBytesPerSecond = videoCacheTestRate(3))},
		{{peerId = 2, layer = 1}, {peerId = 3, layer = 1}},
	)
	FRAME_FRAGMENTS :: 32
	FRAMES :: VIDEO_RELAY_CACHE_FRAGMENTS / FRAME_FRAGMENTS
	for frame in u32(0) ..< FRAMES {
		flags := VRT_KEY if frame == 0 else u8(0)
		videoNackTestFrame(&setup, {frame = frame, count = FRAME_FRAGMENTS, flags = flags})
	}
	cache := relay.rooms[VIDEO_RELAY_TEST_ROOM].streams[0].caches.items[0]
	assert(cache.head - cache.tail == VIDEO_RELAY_CACHE_FRAGMENTS, "expected a full table")
	clear(&sink.sent)
	ask :: proc(setup: ^VideoNackTestSetup, frame: u32) -> (sent: int) {
		clear(&setup.sink.sent)
		for _ in 0 ..= VIDEO_RELAY_REPEATS_MAX {
			videoNackTestSend(&setup.relay, &setup.b, 101, {{frame, 0}})
			videoNackTestSend(&setup.relay, &setup.c, 101, {{frame, 0}})
		}
		return len(setup.sink.sent)
	}
	sent := ask(&setup, 0)
	assert(
		sent == 2 * VIDEO_RELAY_REPEATS_MAX,
		fmt.tprintf("expected three repairs for each viewer, got %d", sent),
	)

	// A fragment above both viewers' layer is not stored, so the oldest is still there, and still
	// used up.
	videoNackTestFrame(&setup, {frame = FRAMES, layer = 2})
	sent = ask(&setup, 0)
	assert(
		sent == 0 && relay.stats.repairSkips[.NotCached] == 0,
		fmt.tprintf("expected the oldest fragment kept and used up, got %d repairs", sent),
	)

	// The next one stored takes its slot, with repairs of its own for both.
	videoNackTestFrame(&setup, {frame = FRAMES + 1})
	sent = ask(&setup, FRAMES + 1)
	assert(
		sent == 2 * VIDEO_RELAY_REPEATS_MAX,
		fmt.tprintf("expected three repairs of the new fragment each, got %d", sent),
	)
}

// Repairs fit what the viewer's and the server's budgets have left after the originals.
@(test)
testVideoRelayRepairsStayInTheBudgets :: proc(t: ^testing.T) {
	_ = t
	datagramBytes := common.VIDEO_DATAGRAM_MAX_SIZE
	askForAll :: proc(setup: ^VideoNackTestSetup, client: ^VideoRelayTestClient, count: int) {
		for index in 0 ..< count {
			videoNackTestSend(&setup.relay, client, 101, {{0, u32(index)}})
		}
	}
	{
		// The viewer's: the stream may send 20 datagrams a second, and 12 originals leave 8.
		setup: VideoNackTestSetup
		videoNackTestInit(&setup)
		defer videoNackTestDeinit(&setup)
		stream := videoRelayTestStream(1, 101, maxBytesPerSecond = 20 * datagramBytes)
		videoRelayTestRoute(
			&setup.relay,
			{1, 2, 3},
			{stream},
			{{peerId = 2, layer = 2}, {peerId = 3, layer = 2}},
		)
		videoNackTestFrame(&setup, {frame = 0, count = 12, flags = VRT_KEY, length = 1200})
		clear(&setup.sink.sent)
		askForAll(&setup, &setup.b, 12)
		assert(
			len(setup.sink.sent) == 8 && setup.relay.stats.repairSkips[.ViewerBudget] == 4,
			fmt.tprintf("expected 8 repairs in B's budget, got %d", len(setup.sink.sent)),
		)
		clear(&setup.sink.sent)
		askForAll(&setup, &setup.c, 12)
		assert(len(setup.sink.sent) == 8, "expected C's budget its own")
		// It refills at the stream's rate: 5 datagrams in a quarter of a second.
		clear(&setup.sink.sent)
		setup.sink.nowNanos += i64(250 * time.Millisecond)
		askForAll(&setup, &setup.b, 12)
		assert(
			len(setup.sink.sent) == 5,
			fmt.tprintf("expected 5 more after 250 ms, got %d", len(setup.sink.sent)),
		)
	}
	{
		// The server's: 30 datagrams a second for everyone, of which the originals take 24.
		setup: VideoNackTestSetup
		videoNackTestInit(&setup)
		defer videoNackTestDeinit(&setup)
		videoRelayTestRoute(
			&setup.relay,
			{1, 2, 3},
			{videoRelayTestStream(1, 101)},
			{{peerId = 2, layer = 2}, {peerId = 3, layer = 2}},
			maxTotalKbps = 30 * datagramBytes * 8 / 1000 + 1,
		)
		videoNackTestFrame(&setup, {frame = 0, count = 12, flags = VRT_KEY, length = 1200})
		assert(len(setup.sink.sent) == 24, "expected both viewers' originals")
		clear(&setup.sink.sent)
		askForAll(&setup, &setup.b, 4)
		askForAll(&setup, &setup.c, 4)
		assert(
			len(setup.sink.sent) == 6 && setup.relay.stats.repairSkips[.ServerBudget] == 2,
			fmt.tprintf("expected 6 repairs in what is left, got %d", len(setup.sink.sent)),
		)
		// Originals pass whatever the bucket holds, and what they owe is paid before repairs.
		clear(&setup.sink.sent)
		videoNackTestFrame(&setup, {frame = 1, count = 12, length = 1200})
		assert(len(setup.sink.sent) == 24, "expected originals never held back")
		clear(&setup.sink.sent)
		setup.sink.nowNanos += i64(200 * time.Millisecond)
		videoNackTestSend(&setup.relay, &setup.b, 101, {{1, 0}})
		assert(len(setup.sink.sent) == 0, "expected no repair while the budget is owed")
	}
}

// One cache at first per stream that has viewers, freed with the last of them or the stream, and
// never more than VIDEO_RELAY_CACHES_MAX; without one, NACKs go unanswered.
@(test)
testVideoRelayCacheLifetime :: proc(t: ^testing.T) {
	_ = t
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	camera := videoRelayTestStream(1, 101)
	screen := videoRelayTestStream(1, 101, .Screen, VIDEO_RELAY_TEST_SESSION_B, slot = 1)
	videoRelayTestRoute(relay, {1, 2}, {camera, screen}, {{peerId = 2}})
	assert(relay.cacheCount == 1, "expected a cache only for the watched stream")
	videoRelayTestRoute(relay, {1, 2}, {camera, screen}, {{peerId = 2}, {peerId = 2, stream = 1}})
	assert(relay.cacheCount == 2, "expected a cache for each watched stream")
	videoNackTestFrame(&setup, {frame = 0, flags = VRT_KEY})
	clear(&sink.sent)

	// The camera starts again under another session: its old fragments go.
	camera.streamSessionId = VIDEO_RELAY_TEST_SESSION_B
	videoRelayTestRoute(relay, {1, 2}, {camera, screen}, {{peerId = 2}, {peerId = 2, stream = 1}})
	assert(relay.cacheCount == 2, "expected the old run's cache replaced")
	videoNackTestSend(relay, &setup.b, 101, {{0, 0}})
	assert(len(sink.sent) == 0, "expected nothing of the old run")

	videoRelayTestRoute(relay, {1, 2}, {camera}, {})
	assert(relay.cacheCount == 0, "expected no cache without viewers")
	videoRelayTestRoute(relay, {1, 2}, {camera}, {{peerId = 2}})
	assert(relay.cacheCount == 1, "expected a cache for the viewer that came back")
	VideoRelay_removePeer(relay, 2)
	assert(relay.cacheCount == 0, "expected the cache gone with its last viewer")
	setup.b = videoRelayTestOpenPeer(relay, 2, 102)
	videoRelayTestRoute(relay, {1, 2}, {camera}, {{peerId = 2}})
	VideoRelay_removePeer(relay, 1)
	assert(relay.cacheCount == 0, "expected the cache gone with its sender")
	setup.a = videoRelayTestOpenPeer(relay, 1, 101)

	// Past the total there is none, and video flows without it.
	relay.cacheCount = VIDEO_RELAY_CACHES_MAX
	videoRelayTestRoute(relay, {1, 2}, {camera}, {{peerId = 2}})
	assert(relay.cacheCount == VIDEO_RELAY_CACHES_MAX, "expected no cache past the total")
	videoNackTestFrame(&setup, {frame = 0, flags = VRT_KEY})
	assert(len(sink.sent) == 1, "expected the frame forwarded without a cache")
	videoNackTestSend(relay, &setup.b, 101, {{0, 0}})
	assert(
		len(sink.sent) == 1 && relay.stats.repairSkips[.NotCached] == 1,
		"expected the NACK unanswered",
	)
	relay.cacheCount = 0
	videoRelayTestRoute(relay, {1, 2}, {camera}, {{peerId = 2}})
	assert(relay.cacheCount == 1, "expected a cache once there is room")
	VideoRelay_reset(relay)
	assert(relay.cacheCount == 0, "expected a reset to free every cache")
}

// #232: the stream's own drops, and the session's before the stream was known, counted from
// the start of the run.
@(test)
testVideoRelayCountsDropsForTheSender :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink, maxPacketsPerSecond = 20)
	defer videoRelayTestDeinit(&relay, &sink)
	a := videoRelayTestOpenPeer(&relay, 1, 101)
	defer VideoRelayTestClient_deinit(&a)
	b := videoRelayTestOpenPeer(&relay, 2, 102)
	defer VideoRelayTestClient_deinit(&b)

	// Before any stream: these are nobody's.
	videoRelayTestRoute(&relay, {1, 2}, {videoRelayTestStream(2, 102)}, {})
	videoRelayTestSend1(&relay, &a, {frame = 0, flags = VRT_KEY})
	assert(relay.stats.drops[.NoStream] == 1, "expected a fragment without a stream dropped")

	slot := VIDEO_RELAY_STREAM_SLOTS - 2
	defer videoRelayPublishedStreams[slot] = {}
	stream := videoRelayTestStream(1, 101, slot = slot, generation = 88)
	stream.maxBytesPerSecond = 1000
	videoRelayTestRoute(&relay, {1, 2}, {stream}, {{peerId = 2}})
	for frame in u32(0) ..< 5 {
		videoRelayTestSend1(&relay, &a, {frame = frame, flags = VRT_KEY, length = 400})
	}
	videoRelayTestSend1(&relay, &a, {frame = 9, flags = VRT_KEY | VRT_SEALED})
	for frame in u32(10) ..< 27 {
		videoRelayTestSend1(&relay, &a, {frame = frame, flags = VRT_KEY, length = 400})
	}
	VideoRelay_publishStats(&relay, &videoRelayPublishedStats, &videoRelayPublishedStreams)
	counters, ok := VideoRelayStreamCounters_load(&videoRelayPublishedStreams[slot], 88)
	assert(ok, "expected the slot to hold generation 88")
	// 20 packets a second: one went before the stream, 5 + 1 + 13 reach it and 4 do not.
	assert(
		counters.streamDrops[.StreamRateLimited] == 16 &&
		counters.streamDrops[.UnexpectedSeal] == 1 &&
		counters.streamDrops[.NoStream] == 0,
		fmt.tprintf("expected the stream's own drops, got %v", counters.streamDrops),
	)
	assert(
		counters.sessionDrops[.RateLimited] == 4 && counters.sessionDrops[.NoStream] == 0,
		fmt.tprintf("expected the session's drops of this run, got %v", counters.sessionDrops),
	)
}

// Whatever a sender sends and a viewer asks for, in any order and size, the relay neither fails
// (a failed bounds check ends the whole server) nor repairs what it did not forward.
@(test)
testVideoRelaySurvivesArbitraryTraffic :: proc(t: ^testing.T) {
	_ = t
	next :: proc(random: ^u64, below: int) -> int {
		random^ += 0x9E3779B97F4A7C15 // splitmix64, as the faults builds
		z := random^
		z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
		z = (z ~ (z >> 27)) * 0x94D049BB133111EB
		return int((z ~ (z >> 31)) % u64(below))
	}
	for seed in 1 ..= 4 {
		setup: VideoNackTestSetup
		videoNackTestInit(&setup)
		defer videoNackTestDeinit(&setup)
		relay, sink := &setup.relay, &setup.sink
		random := u64(seed)
		forwarded := make(map[u32]bool, context.temp_allocator)
		// Odd runs go past the last frame number there is, after which nothing is newer.
		frame := u32(1000) if seed % 2 == 0 else max(u32) - 400
		for step in 0 ..< 3000 {
			if step % 500 == 0 {
				viewers := []VideoRelayTestViewer {
					{peerId = 2, layer = u8(next(&random, 3))},
					{peerId = 3, layer = 2},
				}
				targets := [?]int{3, 8, 20, 50}
				rate := videoCacheTestRate(targets[next(&random, len(targets))])
				videoRelayTestRoute(
					relay,
					{1, 2, 3},
					{videoRelayTestStream(1, 101, maxBytesPerSecond = rate)},
					viewers[:1 + next(&random, 2)],
				)
			}
			sink.nowNanos += i64(next(&random, 4)) * i64(time.Millisecond)
			if next(&random, 4) == 0 {
				frame += u32(next(&random, 3))
			}
			count := 1 + next(&random, common.VIDEO_FRAME_FRAGMENTS_MAX)
			flags := u8(0)
			if next(&random, 200) == 0 || step == 0 {
				flags |= VRT_KEY | VRT_SYNC
			}
			// Half of the runs use the one size that divides the ring.
			length := 1000 if seed > 2 else 1 + next(&random, common.VIDEO_FRAGMENT_PAYLOAD_MAX)
			videoRelayTestSend1(
				relay,
				&setup.a,
				{
					frame = frame - u32(next(&random, 5)),
					index = u16(next(&random, count)),
					count = u16(count),
					flags = flags,
					layer = u8(next(&random, 3)),
					length = length,
				},
			)
			if next(&random, 3) == 0 {
				nack := common.VideoNack {
					roomId       = VIDEO_RELAY_TEST_ROOM,
					senderUserId = 101,
				}
				for _ in 0 ..< 1 + next(&random, common.VIDEO_NACK_ENTRIES_MAX) {
					mask := u64(next(&random, max(int))) | 1
					block := u8(next(&random, common.VIDEO_NACK_BLOCKS_MAX))
					wanted := frame + 2 - u32(next(&random, 80))
					_ = common.VideoNack_addMask(&nack, wanted, block, mask)
				}
				plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
				n, ok := common.encodeVideoNack(nack, plaintext[:])
				assert(ok, "expected the random NACK to encode")
				videoNackTestSendPlaintext(relay, &setup.b, plaintext[:n])
			}
			for got in videoRelayTestTake(sink, &setup.b) {
				if got.flags & VRT_RESENT == 0 {
					forwarded[got.frame] = true
				}
				assert(
					forwarded[got.frame],
					fmt.tprintf("seed %d: frame %d repaired, never forwarded", seed, got.frame),
				)
			}
			clear(&sink.sent)
		}
		assert(
			relay.stats.fragmentsResent > 50,
			fmt.tprintf("seed %d: expected repairs, got %v", seed, relay.stats),
		)
		videoCacheTestCount(relay)
	}
}

// ── Streams at high bitrates (#284) ──────────────────────────────

// Checks what must always hold of the caches: no stream has more than it may, one with viewers
// has some unless none are left, and all together are the number that the total goes by, besides
// elsewhere.
@(private = "file")
videoCacheTestCount :: proc(relay: ^VideoRelay, elsewhere := 0) -> (total: int) {
	for roomId, room in relay.rooms {
		for &stream in room.streams {
			caches := &stream.caches
			total += caches.count
			assert(
				caches.count <= caches.allowed && (caches.count > 0) == (len(stream.viewers) > 0),
				fmt.tprintf("room %d: %d of %d caches", roomId, caches.count, caches.allowed),
			)
			for cache, index in caches.items {
				assert((cache != nil) == (index < caches.count), "expected the caches in front")
			}
		}
	}
	assert(
		total + elsewhere == relay.cacheCount && relay.cacheCount <= VIDEO_RELAY_CACHES_MAX,
		fmt.tprintf("expected %d caches counted, got %d", total + elsewhere, relay.cacheCount),
	)
	return total
}

// A room of its own for sender's camera at a target, with one viewer or none.
@(private = "file")
videoCacheTestRoom :: proc(
	relay: ^VideoRelay,
	roomId: int,
	sender: VideoRelayTestClient,
	viewerPeerId: u32,
	megabits: int,
	session := VIDEO_RELAY_TEST_SESSION_A,
) {
	members := []u32{sender.peerId, viewerPeerId}
	streams := []NetworkVideoRouteStream {
		videoRelayTestStream(
			sender.peerId,
			sender.userId,
			session = session,
			maxBytesPerSecond = videoCacheTestRate(megabits),
			slot = roomId,
		),
	}
	viewers := []NetworkVideoRouteViewer{{peerId = viewerPeerId, maxTemporalLayer = 2}}
	VideoRelay_applyRoute(
		relay,
		NetworkVideoRoute {
			roomId = roomId,
			members = members[:1 if viewerPeerId == 0 else 2],
			streams = streams,
			viewers = viewers[:0 if viewerPeerId == 0 else 1],
		},
	)
}

// Sends count full fragments of one frame of client's to its room.
@(private = "file")
videoCacheTestSend :: proc(
	relay: ^VideoRelay,
	client: ^VideoRelayTestClient,
	roomId: int,
	frame: u32,
	count: int,
	flags: u8 = 0,
) {
	for index in 0 ..< count {
		videoRelayTestSend1(
			relay,
			client,
			{
				frame = frame,
				index = u16(index),
				count = u16(count),
				flags = flags,
				length = common.VIDEO_FRAGMENT_PAYLOAD_MAX,
				roomId = u32(roomId),
			},
		)
	}
}

// How many full fragments one cache holds.
@(private = "file")
VIDEO_CACHE_TEST_FULL :: VIDEO_RELAY_CACHE_BYTES / common.SERVER_VIDEO_FRAGMENT_MAX_SIZE

// The default's streams have the one cache they always had, and more is taken only for fragments
// that need it, never past what the target calls for. All of it goes back.
@(test)
testVideoRelayCachesFollowTheTarget :: proc(t: ^testing.T) {
	_ = t
	for want in ([?][2]int{{0, 1}, {1, 1}, {3, 1}, {5, 1}, {8, 2}, {20, 4}, {50, 8}, {1000, 8}}) {
		got := videoRelayStreamCachesFor(videoCacheTestRate(want[0]))
		assert(got == want[1], fmt.tprintf("%d Mbit/s: expected %d, got %d", want[0], want[1], got))
	}

	// Everything the relay allocates, so that what is freed is known to be.
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	context.allocator = mem.tracking_allocator(&tracking)
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	ROOM :: VIDEO_RELAY_TEST_ROOM
	cacheBytes := i64(size_of(VideoRelayCache))
	videoCacheTestRoom(relay, ROOM, setup.a, 0, 20)
	reserve(&sink.sent, VIDEO_CACHE_TEST_FULL * 8)
	unwatched := tracking.current_memory_allocated
	expect :: proc(relay: ^VideoRelay, want: int, why: string) {
		got := videoCacheTestCount(relay)
		assert(got == want, fmt.tprintf("%s: expected %d caches, got %d", why, want, got))
	}
	repaired :: proc(setup: ^VideoNackTestSetup, frame: u32, index: int) -> bool {
		clear(&setup.sink.sent)
		videoNackTestSend(&setup.relay, &setup.b, 101, {{frame, u32(index)}})
		got := videoRelayTestTake(&setup.sink, &setup.b)
		assert(
			len(got) == 0 || got[0].frame == frame && int(got[0].index) == index,
			"expected the fragment that was asked for",
		)
		return len(got) == 1
	}

	videoCacheTestRoom(relay, ROOM, setup.a, 2, 20)
	expect(relay, 1, "a watched stream")
	// 10 seconds of a stream that sends far less than it may.
	for frame in u32(0) ..< 100 {
		sink.nowNanos += i64(100 * time.Millisecond)
		videoCacheTestSend(relay, &setup.a, ROOM, frame, 50, VRT_KEY if frame == 0 else 0)
		clear(&sink.sent)
	}
	expect(relay, 1, "little video at a high target")

	// A keyframe over two caches, whole; the repeats of its parts are counted alike.
	videoCacheTestSend(relay, &setup.a, ROOM, 100, 600, VRT_KEY)
	expect(relay, 2, "a large keyframe")
	for index in ([?]int{0, VIDEO_CACHE_TEST_FULL - 1, VIDEO_CACHE_TEST_FULL, 599}) {
		for repeat in 0 ..= VIDEO_RELAY_REPEATS_MAX {
			assert(
				repaired(&setup, 100, index) == (repeat < VIDEO_RELAY_REPEATS_MAX),
				fmt.tprintf("fragment %d, repeat %d", index, repeat),
			)
		}
	}
	// After a pause nothing in them is in the way.
	sink.nowNanos += i64(time.Second)
	videoCacheTestSend(relay, &setup.a, ROOM, 101, 700)
	expect(relay, 2, "a large frame after a pause")

	// The next keyframe empties both, also of the video itself.
	videoCacheTestSend(relay, &setup.a, ROOM, 102, 1, VRT_KEY)
	stored := 0
	for cache in relay.rooms[ROOM].streams[0].caches.items[:2] {
		stored += int(cache.head - cache.tail)
		assert(
			cache.dirtyBytes <= common.SERVER_VIDEO_FRAGMENT_MAX_SIZE && cache.bytes[4096] == 0,
			"expected the video before a keyframe zeroed",
		)
		assert(len(cache.repeats) == 0, "expected the repeats before a keyframe gone")
	}
	assert(stored == 1, fmt.tprintf("expected only the keyframe, got %d fragments", stored))

	// It ends at four, which hold 1712 of these 2400 fragments: the oldest go.
	sink.nowNanos += i64(time.Second) // the byte buckets fill up
	for frame in u32(200) ..< 204 {
		videoCacheTestSend(relay, &setup.a, ROOM, frame, 600)
		sink.nowNanos += i64(time.Millisecond)
	}
	expect(relay, 4, "more than the target calls for")
	oldest := 4 * 600 - 4 * VIDEO_CACHE_TEST_FULL - 600 // of frame 201
	assert(!repaired(&setup, 201, oldest - 1), "expected the oldest fragments gone")
	assert(
		repaired(&setup, 201, oldest) &&
		repaired(&setup, 202, 0) &&
		repaired(&setup, 203, 0) &&
		repaired(&setup, 203, 599),
		"expected the rest kept",
	)

	// A lower target leaves the cache with the newest; a higher one grows again.
	videoCacheTestRoom(relay, ROOM, setup.a, 2, 3)
	expect(relay, 1, "the target fell")
	assert(repaired(&setup, 203, 599), "expected the newest fragments kept")
	assert(!repaired(&setup, 202, 0), "expected the others freed")
	videoCacheTestSend(relay, &setup.a, ROOM, 204, 600)
	expect(relay, 1, "a large frame at a low target")
	videoCacheTestRoom(relay, ROOM, setup.a, 2, 50)
	clear(&sink.sent)
	sink.nowNanos += i64(time.Second)
	for frame in u32(205) ..< 211 {
		videoCacheTestSend(relay, &setup.a, ROOM, frame, 700)
		clear(&sink.sent)
	}
	expect(relay, 8, "the target rose")
	held := tracking.current_memory_allocated - unwatched
	assert(
		held >= 8 * cacheBytes && held < 8 * cacheBytes + 4096,
		fmt.tprintf("expected 8 caches of %d bytes and little else, got %d", cacheBytes, held),
	)

	videoCacheTestRoom(relay, ROOM, setup.a, 0, 50)
	expect(relay, 0, "the last viewer left")
	assert(
		tracking.current_memory_allocated == unwatched,
		fmt.tprintf("expected all of it back, got %d", tracking.current_memory_allocated),
	)
	videoCacheTestRoom(relay, ROOM, setup.a, 2, 50)
	videoCacheTestSend(relay, &setup.a, ROOM, 211, 700, VRT_KEY)
	expect(relay, 2, "watched again")
	VideoRelay_removePeer(relay, 1)
	expect(relay, 0, "the sender left")
	assert(
		tracking.current_memory_allocated < unwatched,
		"expected everything back with the stream",
	)
}

// All streams together stay under the total: one that would grow makes do with what it has, and
// one that comes new gets its first from the largest.
@(test)
testVideoRelayCachesStayUnderTheTotal :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	SENDERS :: 6
	clients: [2 * SENDERS]VideoRelayTestClient // each sender and its viewer
	for &client, index in clients {
		client = videoRelayTestOpenPeer(&relay, u32(index + 1), 101 + index)
	}
	defer for &client in clients {
		VideoRelayTestClient_deinit(&client)
	}
	// Filling all 128 would take a minute, so the rest are said to be in use by others.
	LEFT :: 12
	ELSEWHERE :: VIDEO_RELAY_CACHES_MAX - LEFT
	relay.cacheCount = ELSEWHERE
	route :: proc(relay: ^VideoRelay, clients: []VideoRelayTestClient, room, megabits: int) {
		viewer := clients[2 * room - 1].peerId if megabits > 0 else 0
		videoCacheTestRoom(relay, room, clients[2 * room - 2], viewer, megabits)
	}
	send :: proc(
		relay: ^VideoRelay,
		clients: []VideoRelayTestClient,
		room: int,
		frame: u32,
		count: int,
		flags: u8 = 0,
	) {
		sink := cast(^VideoRelayTestSink)relay.userData
		sink.nowNanos += i64(time.Millisecond)
		videoCacheTestSend(relay, &clients[2 * room - 2], room, frame, count, flags)
		clear(&sink.sent)
	}
	repaired :: proc(
		relay: ^VideoRelay,
		clients: []VideoRelayTestClient,
		room: int,
		frame: u32,
	) -> bool {
		sink := cast(^VideoRelayTestSink)relay.userData
		viewer := &clients[2 * room - 1]
		user := u32(clients[2 * room - 2].userId)
		videoNackTestSend(relay, viewer, user, {{frame, 0}}, roomId = u32(room))
		return len(videoRelayTestTake(sink, viewer)) == 1
	}
	expect :: proc(relay: ^VideoRelay, want: []int, why: string) {
		videoCacheTestCount(relay, ELSEWHERE)
		for count, index in want {
			got := relay.rooms[index + 1].streams[0].caches.count
			assert(
				got == count,
				fmt.tprintf("%s: room %d: expected %d, got %d", why, index + 1, count, got),
			)
		}
	}

	route(&relay, clients[:], 1, 50)
	route(&relay, clients[:], 2, 50)
	for frame in u32(0) ..< 5 {
		send(&relay, clients[:], 1, frame, 800, VRT_KEY if frame == 0 else 0)
	}
	expect(&relay, {8, 1}, "the first at its most")
	for frame in u32(0) ..< 4 {
		send(&relay, clients[:], 2, frame, 800, VRT_KEY if frame == 0 else 0)
	}
	expect(&relay, {8, 4}, "the second with what is left")
	assert(relay.cacheCount == VIDEO_RELAY_CACHES_MAX, "expected all in use")
	assert(
		repaired(&relay, clients[:], 2, 3) && !repaired(&relay, clients[:], 2, 0),
		"expected the second to keep its newest fragments",
	)

	// New ones take theirs from the largest, at any target, and repair from it at once.
	for room in 3 ..= 5 {
		route(&relay, clients[:], room, 3 if room == 3 else 50)
		send(&relay, clients[:], room, 0, 10, VRT_KEY)
		assert(repaired(&relay, clients[:], room, 0), "expected a new stream's repairs")
	}
	expect(&relay, {5, 4, 1, 1, 1}, "three more")
	send(&relay, clients[:], 4, 1, 800)
	expect(&relay, {5, 4, 1, 1, 1}, "nothing left to grow into")
	assert(repaired(&relay, clients[:], 1, 4), "expected the first to keep its newest fragments")

	// A stream that starts again takes the cache it had, not another stream's.
	videoCacheTestRoom(&relay, 3, clients[4], clients[5].peerId, 3, VIDEO_RELAY_TEST_SESSION_B)
	expect(&relay, {5, 4, 1, 1, 1}, "the third started again")

	// What one gives back is there for the others.
	route(&relay, clients[:], 2, 0)
	send(&relay, clients[:], 4, 2, 800)
	expect(&relay, {5, 0, 1, 3, 1}, "the second stopped")

	// Targets, viewers and senders that change all the time, and more video than fits.
	for step in 0 ..< 400 {
		room := 1 + step * 7 % SENDERS
		megabits := [?]int{50, 0, 3, 20, 50, 8, 50}
		route(&relay, clients[:], room, megabits[step * 5 % 7])
		videoCacheTestCount(&relay, ELSEWHERE)
		if step % 4 == 0 {
			sink.nowNanos += i64(20 * time.Millisecond)
			send(&relay, clients[:], room, u32(100 + step), 120, VRT_KEY if step % 40 == 0 else 0)
			videoCacheTestCount(&relay, ELSEWHERE)
		}
	}
	VideoRelay_reset(&relay)
	assert(relay.cacheCount == ELSEWHERE, "expected every cache back")
}

// With as many streams as caches there is nothing to give: a new stream gets none, and never
// another's only one, until a cache is free.
@(test)
testVideoRelayLeavesEveryStreamItsOnlyCache :: proc(t: ^testing.T) {
	_ = t
	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	clients: [6]VideoRelayTestClient // each room's sender and its viewer
	for &client, index in clients {
		client = videoRelayTestOpenPeer(&relay, u32(index + 1), 101 + index)
	}
	defer for &client in clients {
		VideoRelayTestClient_deinit(&client)
	}
	ELSEWHERE :: VIDEO_RELAY_CACHES_MAX - 2
	relay.cacheCount = ELSEWHERE
	expect :: proc(relay: ^VideoRelay, want: [3]int, why: string) {
		total := 0
		for count, index in want {
			got := relay.rooms[index + 1].streams[0].caches.count
			total += got
			assert(
				got == count,
				fmt.tprintf("%s: room %d: expected %d, got %d", why, index + 1, count, got),
			)
		}
		assert(relay.cacheCount == ELSEWHERE + total, "expected the caches counted")
	}

	first, second: ^VideoRelayCache
	for room in 1 ..= 3 {
		sender, viewer := &clients[2 * room - 2], clients[2 * room - 1].peerId
		videoCacheTestRoom(&relay, room, sender^, viewer, 50)
		videoCacheTestSend(&relay, sender, room, 0, 3, VRT_KEY)
		if room == 2 {
			first = relay.rooms[1].streams[0].caches.items[0]
			second = relay.rooms[2].streams[0].caches.items[0]
		}
	}
	expect(&relay, {1, 1, 0}, "one stream too many")
	assert(
		relay.rooms[1].streams[0].caches.items[0] == first &&
		relay.rooms[2].streams[0].caches.items[0] == second &&
		first.head - first.tail == 3 &&
		second.head - second.tail == 3,
		"expected the other two to keep their caches and what is in them",
	)

	videoCacheTestRoom(&relay, 2, clients[2], 0, 50)
	videoCacheTestRoom(&relay, 3, clients[4], clients[5].peerId, 50)
	expect(&relay, {1, 0, 1}, "once one is free")
}

// Remembers every cache that is allocated through it, and looks for what is left in one when it is
// freed. Everything else goes straight through.
@(private = "file")
VideoCacheTestAllocator :: struct {
	backing: mem.Allocator,
	live:    [dynamic]rawptr,
	freed:   int,
	left:    int, // bytes that were not zero in the freed ones
}

@(private = "file")
videoCacheTestAllocatorProc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	location := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	self := cast(^VideoCacheTestAllocator)data
	if mode == .Free {
		for pointer, index in self.live {
			if pointer == oldMemory {
				for value in mem.byte_slice(oldMemory, size_of(VideoRelayCache)) {
					self.left += int(value != 0)
				}
				self.freed += 1
				unordered_remove(&self.live, index)
				break
			}
		}
	}
	memory, error := self.backing.procedure(
		self.backing.data,
		mode,
		size,
		alignment,
		oldMemory,
		oldSize,
		location,
	)
	if mode == .Alloc && error == nil && size == size_of(VideoRelayCache) {
		append(&self.live, raw_data(memory))
	}
	return memory, error
}

// The caches hold plaintext rooms' video, so nothing of it may stay in memory that is freed,
// whichever way a cache goes.
@(test)
testVideoRelayFreedCachesAreZeroed :: proc(t: ^testing.T) {
	_ = t
	checking := VideoCacheTestAllocator {
		backing = context.allocator,
	}
	checking.live = make([dynamic]rawptr, context.allocator)
	defer delete(checking.live)
	context.allocator = {videoCacheTestAllocatorProc, &checking}

	relay: VideoRelay
	sink: VideoRelayTestSink
	videoRelayTestInit(&relay, &sink)
	defer videoRelayTestDeinit(&relay, &sink)
	clients: [4]VideoRelayTestClient
	for &client, index in clients {
		client = videoRelayTestOpenPeer(&relay, u32(index + 1), 101 + index)
	}
	defer for &client in clients {
		VideoRelayTestClient_deinit(&client)
	}
	// Room 1 with four full caches. A stream's frame numbers only rise.
	fill :: proc(relay: ^VideoRelay, clients: []VideoRelayTestClient, firstFrame: u32) {
		sink := cast(^VideoRelayTestSink)relay.userData
		videoCacheTestRoom(relay, 1, clients[0], clients[1].peerId, 20)
		sink.nowNanos += i64(time.Second)
		for index in u32(0) ..< 3 {
			flags := u8(VRT_KEY if index == 0 else 0)
			videoCacheTestSend(relay, &clients[0], 1, firstFrame + index, 700, flags)
			clear(&sink.sent)
		}
		caches := &relay.rooms[1].streams[0].caches
		assert(caches.count == 4, fmt.tprintf("expected 4 caches, got %d", caches.count))
		for cache in caches.items[:caches.count] {
			assert(cache.dirtyBytes > VIDEO_RELAY_CACHE_BYTES / 2, "expected it full of video")
		}
	}
	expect :: proc(checking: ^VideoCacheTestAllocator, freed: int, why: string) {
		assert(
			checking.freed == freed && checking.left == 0,
			fmt.tprintf(
				"%s: expected %d caches freed and zeroed, got %d with %d bytes left",
				why,
				freed,
				checking.freed,
				checking.left,
			),
		)
		checking.freed = 0
	}

	fill(&relay, clients[:], 0)
	videoCacheTestRoom(&relay, 1, clients[0], clients[1].peerId, 3)
	expect(&checking, 3, "the target fell")
	fill(&relay, clients[:], 10)
	elsewhere := VIDEO_RELAY_CACHES_MAX - relay.cacheCount
	relay.cacheCount += elsewhere
	videoCacheTestRoom(&relay, 2, clients[2], clients[3].peerId, 3)
	expect(&checking, 1, "one went to a new stream")
	relay.cacheCount -= elsewhere
	videoCacheTestRoom(&relay, 1, clients[0], 0, 20)
	expect(&checking, 3, "the last viewer left")
	fill(&relay, clients[:], 20)
	session := VIDEO_RELAY_TEST_SESSION_B
	videoCacheTestRoom(&relay, 1, clients[0], clients[1].peerId, 20, session)
	expect(&checking, 4, "the stream started again")
	videoCacheTestRoom(&relay, 1, clients[0], 0, 20, session)
	expect(&checking, 1, "stopped")
	fill(&relay, clients[:], 30)
	VideoRelay_removePeer(&relay, clients[0].peerId)
	expect(&checking, 4, "the sender left")
	VideoRelayTestClient_deinit(&clients[0])
	clients[0] = videoRelayTestOpenPeer(&relay, 1, 101)
	fill(&relay, clients[:], 40)
	VideoRelay_reset(&relay)
	expect(&checking, 5, "a reset")
}

// A 1440p30 screen at 20 Mbit/s with its real keyframes (567 fragments, docs/video-manual-test.md)
// through the relay to a viewer 50 ms away (there and back) that loses 5 % of everything: it gets
// every keyframe whole by asking, and nearly every frame, except for the few just before a
// keyframe, which empties the caches. With one cache, all it had before #284 and all it gets when
// the server has none left, it cannot get a keyframe whole.
@(test)
testVideoRelayRepairsAHighBitrateStream :: proc(t: ^testing.T) {
	_ = t
	keyframes, whole, frames := videoCacheTestLossyViewer(VIDEO_RELAY_CACHES_MAX)
	assert(
		keyframes == 3 && whole >= frames * 95 / 100,
		fmt.tprintf("expected 3 keyframes, got %d and %d of %d frames", keyframes, whole, frames),
	)
	keyframes, whole, frames = videoCacheTestLossyViewer(1)
	assert(
		keyframes == 0,
		fmt.tprintf("one cache: expected no keyframe whole, got %d", keyframes),
	)
}

// Runs testVideoRelayRepairsAHighBitrateStream's 3 seconds with this many caches free. Returns
// how many keyframes and frames were whole within 300 ms of their first fragment.
@(private = "file")
videoCacheTestLossyViewer :: proc(cachesFree: int) -> (keyframes, whole, frames: int) {
	FRAMES :: 90
	KEYFRAME_EVERY :: 30
	KEYFRAME_FRAGMENTS :: 567
	ONE_WAY_MS :: 25
	ASK_AGAIN_MS :: 2 * ONE_WAY_MS + 10
	DEADLINE_MS :: 300
	Frame :: struct {
		count:   int,
		arrived: int, // how many
		highest: int, // the newest that arrived, -1 before any
		firstMS: int,
		wholeMS: int,
		got:     [KEYFRAME_FRAGMENTS]bool,
		askedMS: [KEYFRAME_FRAGMENTS]int,
	}
	Packet :: struct {
		dueMS: int,
		frame: u32,
		index: int,
	}
	lost :: proc(random: ^u64) -> bool {
		random^ = random^ * 6364136223846793005 + 1442695040888963407
		return (random^ >> 33) % 100 < 5
	}
	setup: VideoNackTestSetup
	videoNackTestInit(&setup)
	defer videoNackTestDeinit(&setup)
	relay, sink := &setup.relay, &setup.sink
	relay.cacheCount = VIDEO_RELAY_CACHES_MAX - cachesFree
	videoRelayTestRoute(
		relay,
		{1, 2},
		{videoRelayTestStream(1, 101, .Screen, maxBytesPerSecond = videoCacheTestRate(20))},
		{{peerId = 2, layer = 2}},
	)
	random := u64(284)
	layers := [?]int{109, 48, 72, 48}
	sent := make([]Frame, FRAMES)
	defer delete(sent)
	for &frame, number in sent {
		frame.count = layers[number % 4]
		if number % KEYFRAME_EVERY == 0 {
			frame.count = KEYFRAME_FRAGMENTS
		}
		frame.highest = -1
	}
	toViewer: [dynamic]Packet
	defer delete(toViewer)
	nacks: [dynamic]Packet // each fragment that was asked for, in the NACK due at dueMS
	defer delete(nacks)

	for nowMS in 0 ..< FRAMES * 100 / 3 + DEADLINE_MS + 100 {
		sink.nowNanos = i64(nowMS) * i64(time.Millisecond)
		// A frame's fragments go out over half its interval.
		if number := nowMS * 3 / 100; number < FRAMES {
			frame := &sent[number]
			since := nowMS - (number * 100 + 2) / 3
			for index in 0 ..< frame.count {
				if index * 16 / frame.count == since {
					videoRelayTestSend1(
						relay,
						&setup.a,
						{
							frame = u32(number),
							index = u16(index),
							count = u16(frame.count),
							kind = .Screen,
							flags = VRT_KEY if number % KEYFRAME_EVERY == 0 else 0,
							length = common.VIDEO_FRAGMENT_PAYLOAD_MAX,
						},
					)
				}
			}
		}
		for len(nacks) > 0 && nacks[0].dueMS <= nowMS {
			nack := common.VideoNack {
				roomId       = VIDEO_RELAY_TEST_ROOM,
				senderUserId = 101,
				kind         = .Screen,
			}
			taken := 0
			for ask in nacks {
				if ask.dueMS > nowMS || !common.VideoNack_add(&nack, ask.frame, ask.index) {
					break
				}
				taken += 1
			}
			remove_range(&nacks, 0, taken)
			plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
			n, ok := common.encodeVideoNack(nack, plaintext[:])
			assert(ok, "expected the NACK to encode")
			if !lost(&random) {
				videoNackTestSendPlaintext(relay, &setup.b, plaintext[:n])
			}
		}
		for got in videoRelayTestTake(sink, &setup.b) {
			if !lost(&random) {
				append(&toViewer, Packet{nowMS + ONE_WAY_MS, got.frame, int(got.index)})
			}
		}

		arrived := 0
		for packet in toViewer {
			if packet.dueMS > nowMS {
				break
			}
			arrived += 1
			frame := &sent[packet.frame]
			if frame.arrived == 0 {
				frame.firstMS = nowMS
			}
			if !frame.got[packet.index] {
				frame.got[packet.index] = true
				frame.arrived += 1
				frame.highest = max(frame.highest, packet.index)
				if frame.arrived == frame.count {
					frame.wholeMS = nowMS
				}
			}
		}
		remove_range(&toViewer, 0, arrived)
		// Every 10 ms it asks for what is missing before the newest fragment that arrived.
		if nowMS % 10 != 0 {
			continue
		}
		newerArrived := false
		#reverse for &frame, number in sent {
			end := frame.count if newerArrived else frame.highest + 1
			newerArrived ||= frame.arrived > 0
			if frame.arrived == frame.count || nowMS - frame.firstMS > DEADLINE_MS {
				continue
			}
			for index in 0 ..< end {
				if !frame.got[index] &&
				   (frame.askedMS[index] == 0 || nowMS - frame.askedMS[index] >= ASK_AGAIN_MS) {
					frame.askedMS[index] = nowMS
					append(&nacks, Packet{nowMS + ONE_WAY_MS, u32(number), index})
				}
			}
		}
	}
	for frame, number in sent {
		if frame.wholeMS > 0 && frame.wholeMS - frame.firstMS <= DEADLINE_MS {
			whole += 1
			keyframes += int(number % KEYFRAME_EVERY == 0)
		}
	}
	return keyframes, whole, FRAMES
}
