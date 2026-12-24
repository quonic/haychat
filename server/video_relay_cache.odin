package server

import "../common"
import "core:crypto"

// The relay's short memory of each stream (protocol 44, #223), from which it sends a viewer the
// fragments it reports missing (VideoNack). One VideoRelayCache per stream that has viewers: a
// ring of the encoded ServerVideoFragments of about the last quarter second, exactly as they
// are sealed for viewers but with VIDEO_FRAGMENT_FLAG_RESENT already set, so a repair is one
// seal of cached bytes.
//
// Everything is one fixed heap block, allocated when a route first gives the stream a viewer
// and freed with the stream, so storing a fragment is a copy and no allocation. What it holds is
// bounded three ways, whichever comes first: VIDEO_RELAY_CACHE_MAX_AGE_NANOS,
// VIDEO_RELAY_CACHE_BYTES and VIDEO_RELAY_CACHE_FRAGMENTS, and a new keyframe empties it, because
// nothing after a keyframe refers to anything before it. All streams' caches together stay under
// VIDEO_RELAY_CACHES_MAX; a stream past that has none, and its viewers fall back to keyframe
// requests as if everything had expired.
//
// Fragments are numbered by position, counting up for the cache's lifetime: position p lives in
// fragments[p % VIDEO_RELAY_CACHE_FRAGMENTS] while tail <= p < head.

// How long a fragment can be asked for. An answer older than this comes too late: the viewer
// has given the frame up (VIDEO_REPAIR_DEADLINE_MS in client/video_reassembly.odin).
VIDEO_RELAY_CACHE_MAX_AGE_NANOS :: i64(300 * 1_000_000)
// 300 ms at 13 Mbit/s, several times what the default settings let one stream send.
VIDEO_RELAY_CACHE_BYTES :: 512 * 1024
VIDEO_RELAY_CACHE_FRAGMENTS :: 1024
// Frames that can be looked up; a viewer's decision history is as long.
VIDEO_RELAY_CACHE_FRAMES :: 64
// The most streams that have a cache at once: 64 MiB of them.
VIDEO_RELAY_CACHES_MAX :: 64 * 1024 * 1024 / VIDEO_RELAY_CACHE_BYTES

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

// Stores encoded, a ServerVideoFragment, as a copy marked VIDEO_FRAGMENT_FLAG_RESENT, dropping
// the oldest fragments that are too old or in its way. Returns the slot it took, for the viewers'
// repeat counts.
VideoRelayCache_store :: proc(
	cache: ^VideoRelayCache,
	fragment: common.ClientVideoFragment,
	encoded: []u8,
	now: i64,
) -> (
	slot: int,
) {
	VideoRelayCache_expire(cache, now)
	length := u32(len(encoded))
	if cache.head - cache.tail >= VIDEO_RELAY_CACHE_FRAGMENTS {
		VideoRelayCache__dropOldest(cache)
	}
	// A fragment is never split across the ring's end; it skips the bytes that are left there.
	// The offset may be the end itself, with none left to skip, so it is chosen here and not told
	// from skipped.
	offset, skipped: u32
	for {
		offset, skipped = cache.writeOffset, 0
		if cache.writeOffset + length > VIDEO_RELAY_CACHE_BYTES {
			offset, skipped = 0, VIDEO_RELAY_CACHE_BYTES - cache.writeOffset
		}
		if cache.usedBytes + skipped + length <= VIDEO_RELAY_CACHE_BYTES {
			break
		}
		VideoRelayCache__dropOldest(cache)
	}
	copy(cache.bytes[offset:offset + length], encoded)
	cache.bytes[offset + common.SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET] |=
		common.VIDEO_FRAGMENT_FLAG_RESENT
	cache.writeOffset = offset + length
	cache.dirtyBytes = max(cache.dirtyBytes, cache.writeOffset)
	cache.usedBytes += skipped + length

	position := cache.head
	slot = int(position % VIDEO_RELAY_CACHE_FRAGMENTS)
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
			return slot
		}
		frame^ = VideoRelayCachedFrame {
			valid       = true,
			layer       = common.videoLayerTemporalID(fragment.layer),
			frameNumber = fragment.frameNumber,
			first       = position,
		}
	}
	frame.last = position
	return slot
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

// How often one viewer was sent each cached fragment again, two bits a slot, so it stays cheap to
// carry a viewer over to a new route.
VIDEO_RELAY_REPEATS_MAX :: 3
VideoRelayRepeatCounts :: [VIDEO_RELAY_CACHE_FRAGMENTS / 32]u64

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
