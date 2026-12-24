package server

import "../common"
import "core:crypto"

// The relay's short memory of each stream (protocol 44, #223), from which it sends a viewer the
// fragments it reports missing (VideoNack). A VideoRelayCache is a ring of encoded
// ServerVideoFragments of the last 300 ms, exactly as they are sealed for viewers but with
// VIDEO_FRAGMENT_FLAG_RESENT already set, so a repair is one seal of cached bytes.
//
// Each is one fixed heap block, so storing a fragment is a copy. What it holds is bounded three
// ways, whichever comes first: VIDEO_RELAY_CACHE_MAX_AGE_NANOS, VIDEO_RELAY_CACHE_BYTES and
// VIDEO_RELAY_CACHE_FRAGMENTS, and a new keyframe empties it, because nothing after a keyframe
// refers to anything before it.
//
// A stream that has viewers has one, which is enough up to about 6 Mbit/s, and may take more, up
// to what its bitrate target calls for (videoRelayStreamCachesFor, #284). VideoRelayStreamCaches
// is one stream's: a fragment goes where nothing that can still be asked for is in its way, so
// another cache is taken only when all of them are full of such fragments, by their bytes or by
// their number. A stream that sends less than one cache holds in 300 ms keeps one, whatever its
// target; many small fragments fill a cache as large ones do.
//
// All streams' caches together stay under VIDEO_RELAY_CACHES_MAX. When that many are in use, a
// stream that has some makes do with them, dropping its oldest fragments, and one that has none
// gets one from the stream that has the most (video_relay.odin), never another's only one. Only
// with more streams than VIDEO_RELAY_CACHES_MAX are there some without any, whose viewers fall
// back to keyframe requests as if everything had expired. Nothing else takes a cache back while
// its stream has viewers and its target stays, however long the cache has been idle.
//
// Fragments are numbered by position, counting up for the cache's lifetime: position p lives in
// fragments[p % VIDEO_RELAY_CACHE_FRAGMENTS] while tail <= p < head.

// How long a fragment can be asked for. An answer older than this comes too late: the viewer
// has given the frame up (VIDEO_REPAIR_DEADLINE_MS in client/video_reassembly.odin).
VIDEO_RELAY_CACHE_MAX_AGE_NANOS :: i64(300 * 1_000_000)
// Several times what the default settings let one stream send in 300 ms.
VIDEO_RELAY_CACHE_BYTES :: 512 * 1024
VIDEO_RELAY_CACHE_FRAGMENTS :: 1024
// Frames that can be looked up; a viewer's decision history is as long.
VIDEO_RELAY_CACHE_FRAMES :: 64
// The most caches at once: 64 MiB of them (68 MiB with their tables). That leaves out their
// repeats: 264 bytes (VideoRelayRepeats) for each viewer in each cache it was answered from, with
// room for 8 viewers at first. A cache never has more of them than the last keyframe had viewers,
// because a new viewer gets nothing before the next one, which clears them.
VIDEO_RELAY_CACHES_MAX :: 64 * 1024 * 1024 / VIDEO_RELAY_CACHE_BYTES

// How much video a stream's caches must hold, as time at its target: a keyframe, which takes up to
// about 400 ms of it (docs/video-manual-test.md, Keyframe sizes), and the 300 ms from its first
// fragment, in which the rest of it and the frames after it arrive.
VIDEO_RELAY_CACHE_TARGET_MS :: 700
// The most caches of one stream. 50 Mbit/s, the most an admin may allow one, needs no more: its
// 300 ms, half as much again as the sender may go over it, and the largest frame there is.
VIDEO_RELAY_STREAM_CACHES_MAX :: 8
#assert(
	300 * common.VIDEO_SETTINGS_STREAM_KBPS_MAX / 8 * 3 / 2 +
		common.VIDEO_FRAME_FRAGMENTS_MAX * common.SERVER_VIDEO_FRAGMENT_MAX_SIZE <=
	VIDEO_RELAY_STREAM_CACHES_MAX * VIDEO_RELAY_CACHE_BYTES,
)

VideoRelayCachedFragment :: struct {
	storedNanos:   i64,
	frameNumber:   u32,
	offset:        u32, // into bytes
	// Ring bytes this fragment holds: its own and any skipped at the ring's end before it.
	span:          u32,
	length:        u16,
	fragmentIndex: u16,
}

// Where a frame's fragments are: some of the positions first ..= last, among other frames'
// fragments when they arrived mixed.
VideoRelayCachedFrame :: struct {
	valid:       bool,
	layer:       u8, // the temporal layer
	frameNumber: u32,
	first:       u64,
	last:        u64,
}

VideoRelayCache :: struct {
	head:        u64, // the next fragment's position
	tail:        u64, // the oldest kept fragment's position
	writeOffset: u32,
	usedBytes:   u32,
	dirtyBytes:  u32, // bytes[:dirtyBytes] may hold video; the rest is zero
	frames:      [VIDEO_RELAY_CACHE_FRAMES]VideoRelayCachedFrame, // by frameNumber
	fragments:   [VIDEO_RELAY_CACHE_FRAGMENTS]VideoRelayCachedFragment,
	bytes:       [VIDEO_RELAY_CACHE_BYTES]u8,
	// Who was sent fragments of this cache again since the last keyframe, and how often each.
	repeats:     [dynamic]VideoRelayRepeats,
}
#assert(common.SERVER_VIDEO_FRAGMENT_MAX_SIZE <= VIDEO_RELAY_CACHE_BYTES)

VideoRelayCache_create :: proc() -> ^VideoRelayCache {
	return new(VideoRelayCache)
}

// Zeroes the cached video, which is plaintext in a plaintext room, and frees the cache.
VideoRelayCache_destroy :: proc(cache: ^VideoRelayCache) {
	if cache == nil {
		return
	}
	delete(cache.repeats)
	crypto.zero_explicit(cache, size_of(cache^))
	free(cache)
}

// Drops every fragment and zeroes the video, which would otherwise stay in memory for as long as
// the stream runs. Only what was written since the last time is zeroed, so clearing for every
// frame, as a sender of nothing but keyframes makes the relay do, costs no more than storing.
VideoRelayCache_clear :: proc(cache: ^VideoRelayCache) {
	if cache.dirtyBytes > 0 {
		crypto.zero_explicit(&cache.bytes, int(cache.dirtyBytes))
		cache.dirtyBytes = 0
	}
	cache.tail = cache.head
	cache.writeOffset = 0
	cache.usedBytes = 0
	cache.frames = {}
	clear(&cache.repeats)
}

@(private = "file")
VideoRelayCache__dropOldest :: proc(cache: ^VideoRelayCache) {
	oldest := cache.fragments[cache.tail % VIDEO_RELAY_CACHE_FRAGMENTS]
	cache.usedBytes -= oldest.span
	cache.tail += 1
	if cache.tail == cache.head {
		cache.writeOffset = 0
		cache.usedBytes = 0
	}
}

// Drops the fragments stored more than VIDEO_RELAY_CACHE_MAX_AGE_NANOS ago.
VideoRelayCache_expire :: proc(cache: ^VideoRelayCache, now: i64) {
	for cache.tail < cache.head {
		oldest := &cache.fragments[cache.tail % VIDEO_RELAY_CACHE_FRAGMENTS]
		if now - oldest.storedNanos <= VIDEO_RELAY_CACHE_MAX_AGE_NANOS {
			return
		}
		VideoRelayCache__dropOldest(cache)
	}
}

// Where the next fragment, of length bytes, goes, the bytes it skips to get there, and whether it
// fits without dropping an older one. A fragment is never split across the ring's end; it skips
// the bytes that are left there. The offset may be the end itself, with none left to skip, so it
// is never told from skipped.
@(private = "file")
VideoRelayCache__place :: proc(
	cache: ^VideoRelayCache,
	length: u32,
) -> (
	offset: u32,
	skipped: u32,
	fits: bool,
) {
	offset = cache.writeOffset
	if cache.writeOffset + length > VIDEO_RELAY_CACHE_BYTES {
		offset, skipped = 0, VIDEO_RELAY_CACHE_BYTES - cache.writeOffset
	}
	fits =
		cache.head - cache.tail < VIDEO_RELAY_CACHE_FRAGMENTS &&
		cache.usedBytes + skipped + length <= VIDEO_RELAY_CACHE_BYTES
	return offset, skipped, fits
}

// Stores encoded, a ServerVideoFragment, as a copy marked VIDEO_FRAGMENT_FLAG_RESENT, dropping
// the oldest fragments that are too old or in its way.
VideoRelayCache_store :: proc(
	cache: ^VideoRelayCache,
	fragment: common.ClientVideoFragment,
	encoded: []u8,
	now: i64,
) {
	VideoRelayCache_expire(cache, now)
	length := u32(len(encoded))
	offset, skipped, fits := VideoRelayCache__place(cache, length)
	for !fits {
		VideoRelayCache__dropOldest(cache)
		offset, skipped, fits = VideoRelayCache__place(cache, length)
	}
	copy(cache.bytes[offset:offset + length], encoded)
	cache.bytes[offset + common.SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET] |=
		common.VIDEO_FRAGMENT_FLAG_RESENT
	cache.writeOffset = offset + length
	cache.dirtyBytes = max(cache.dirtyBytes, cache.writeOffset)
	cache.usedBytes += skipped + length

	position := cache.head
	slot := int(position % VIDEO_RELAY_CACHE_FRAGMENTS)
	// The repeats counted so far were of the fragment the slot held before.
	for &viewer in cache.repeats {
		videoRelayRepeatClear(&viewer.counts, slot)
	}
	cache.fragments[slot] = VideoRelayCachedFragment {
		storedNanos   = now,
		frameNumber   = fragment.frameNumber,
		offset        = offset,
		span          = skipped + length,
		length        = u16(length),
		fragmentIndex = fragment.fragmentIndex,
	}
	cache.head += 1

	frame := &cache.frames[fragment.frameNumber % VIDEO_RELAY_CACHE_FRAMES]
	if !frame.valid || frame.frameNumber != fragment.frameNumber {
		// Never let a late fragment of an old frame take a newer frame's entry.
		if frame.valid && frame.frameNumber > fragment.frameNumber && frame.last >= cache.tail {
			return
		}
		frame^ = VideoRelayCachedFrame {
			valid       = true,
			layer       = common.videoLayerTemporalID(fragment.layer),
			frameNumber = fragment.frameNumber,
			first       = position,
		}
	}
	frame.last = position
}

// The positions that may hold frameNumber's fragments, first ..< end, and its temporal layer. ok
// is false when none of it is left.
VideoRelayCache_findFrame :: proc(
	cache: ^VideoRelayCache,
	frameNumber: u32,
) -> (
	first: u64,
	end: u64,
	layer: u8,
	ok: bool,
) {
	frame := cache.frames[frameNumber % VIDEO_RELAY_CACHE_FRAMES]
	if !frame.valid || frame.frameNumber != frameNumber || frame.last < cache.tail {
		return 0, 0, 0, false
	}
	return max(frame.first, cache.tail), frame.last + 1, frame.layer, true
}

// The fragment at position, which must be in tail ..< head, and its encoded bytes.
VideoRelayCache_at :: proc(
	cache: ^VideoRelayCache,
	position: u64,
) -> (
	fragment: VideoRelayCachedFragment,
	encoded: []u8,
) {
	fragment = cache.fragments[position % VIDEO_RELAY_CACHE_FRAGMENTS]
	return fragment, cache.bytes[fragment.offset:fragment.offset + u32(fragment.length)]
}

// How often one viewer was sent each fragment of a cache again, two bits a slot.
VIDEO_RELAY_REPEATS_MAX :: 3
VideoRelayRepeatCounts :: [VIDEO_RELAY_CACHE_FRAGMENTS / 32]u64

VideoRelayRepeats :: struct {
	peerId: u32,
	counts: VideoRelayRepeatCounts,
}

// peerId's counts in cache, all zero the first time. Valid until the next call. A peer that took
// the ID of one that left finds only counts of fragments that were never forwarded to it.
VideoRelayCache_repeatsOf :: proc(
	cache: ^VideoRelayCache,
	peerId: u32,
) -> ^VideoRelayRepeatCounts {
	for &viewer in cache.repeats {
		if viewer.peerId == peerId {
			return &viewer.counts
		}
	}
	append(&cache.repeats, VideoRelayRepeats{peerId = peerId})
	return &cache.repeats[len(cache.repeats) - 1].counts
}

videoRelayRepeatCount :: proc(counts: ^VideoRelayRepeatCounts, slot: int) -> int {
	return int(counts[slot / 32] >> uint(slot % 32 * 2)) & 3
}

videoRelayRepeatAdd :: proc(counts: ^VideoRelayRepeatCounts, slot: int) {
	assert(videoRelayRepeatCount(counts, slot) < VIDEO_RELAY_REPEATS_MAX)
	counts[slot / 32] += u64(1) << uint(slot % 32 * 2)
}

videoRelayRepeatClear :: proc(counts: ^VideoRelayRepeatCounts, slot: int) {
	counts[slot / 32] &~= u64(3) << uint(slot % 32 * 2)
}

// ── A stream's caches ─────────────────────────────────────────────

VideoRelayStreamCaches :: struct {
	items:   [VIDEO_RELAY_STREAM_CACHES_MAX]^VideoRelayCache,
	count:   int,
	allowed: int, // how many it may have at its target
	current: int, // where the last fragment went
}

// How many caches a stream may have whose bucket has maxBytesPerSecond, 1.5 times its target.
videoRelayStreamCachesFor :: proc(maxBytesPerSecond: int) -> int {
	bytes := maxBytesPerSecond * 2 / 3 * VIDEO_RELAY_CACHE_TARGET_MS / 1000
	caches := (bytes + VIDEO_RELAY_CACHE_BYTES - 1) / VIDEO_RELAY_CACHE_BYTES
	return clamp(caches, 1, VIDEO_RELAY_STREAM_CACHES_MAX)
}

// The cache to store a fragment of length bytes in, or nil when that needs another one: every
// cache is full of fragments that can still be asked for, and the stream may have more.
VideoRelayStreamCaches_select :: proc(
	caches: ^VideoRelayStreamCaches,
	length: int,
	now: i64,
) -> ^VideoRelayCache {
	if caches.count == 1 && caches.allowed == 1 {
		return caches.items[0]
	}
	// The current one first, so that a stream that sends little stays in one.
	for step in 0 ..< caches.count {
		index := (caches.current + step) % caches.count
		cache := caches.items[index]
		VideoRelayCache_expire(cache, now)
		if _, _, fits := VideoRelayCache__place(cache, u32(length)); fits {
			caches.current = index
			return cache
		}
	}
	if caches.count < caches.allowed {
		return nil
	}
	return VideoRelayStreamCaches_oldest(caches)
}

// The cache whose oldest fragment is the oldest: where the next one goes when all are full. There
// must be one.
VideoRelayStreamCaches_oldest :: proc(caches: ^VideoRelayStreamCaches) -> ^VideoRelayCache {
	oldestNanos := max(i64)
	for cache, index in caches.items[:caches.count] {
		stored := cache.fragments[cache.tail % VIDEO_RELAY_CACHE_FRAGMENTS].storedNanos
		if stored < oldestNanos {
			caches.current, oldestNanos = index, stored
		}
	}
	return caches.items[caches.current]
}

// Adds cache, an empty one, and makes it the current one.
VideoRelayStreamCaches_add :: proc(caches: ^VideoRelayStreamCaches, cache: ^VideoRelayCache) {
	caches.items[caches.count] = cache
	caches.current = caches.count
	caches.count += 1
}

// Takes out the cache that is missed least: an empty one, or the one whose newest fragment is the
// oldest. (Its oldest says little: the one written last may still hold the oldest of all.) There
// must be one.
VideoRelayStreamCaches_remove :: proc(caches: ^VideoRelayStreamCaches) -> ^VideoRelayCache {
	index := 0
	oldestNanos := max(i64)
	for cache, candidate in caches.items[:caches.count] {
		stored := min(i64)
		if cache.head > cache.tail {
			newest := (cache.head - 1) % VIDEO_RELAY_CACHE_FRAGMENTS
			stored = cache.fragments[newest].storedNanos
		}
		if stored < oldestNanos {
			index, oldestNanos = candidate, stored
		}
	}
	cache := caches.items[index]
	caches.count -= 1
	caches.items[index] = caches.items[caches.count]
	caches.items[caches.count] = nil
	caches.current = 0
	return cache
}

VideoRelayStreamCaches_clear :: proc(caches: ^VideoRelayStreamCaches) {
	for cache in caches.items[:caches.count] {
		VideoRelayCache_clear(cache)
	}
	caches.current = 0
}
