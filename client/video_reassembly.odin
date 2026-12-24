package client

// Video reassembly and repair (#89 design 3, V14; protocol 44, #223): the pure half of one
// received stream, driven by the receive thread (video_receive.odin) with arrival times.
//
// Reassembly: fragments are placed by fragmentIndex into the frame's slot (out of order is fine,
// duplicates are counted and ignored, a fragment whose header differs from the frame's is
// dropped). VideoReassembler_next hands out resolved frames, complete or given up, strictly in
// frame order; a complete frame waits in its slot while an older one is still worth waiting for,
// because decoding needs that one first. Without loss nothing ever waits.
//
// Noticing: a fragment is missing once a later original of its frame arrived, once an original
// of a newer frame did, or once the newest frame has been silent for VIDEO_REPAIR_SILENCE_MS. A
// frame of which nothing arrived is missing when a newer one starts and the stream's temporal
// pattern says this viewer should have got it (a layer the relay does not forward is not
// missing). Only originals count: a repair says nothing about what else was lost.
//
// Asking (VideoReassembler_collectNack → common.VideoNack): VIDEO_REPAIR_REORDER_MS after it was
// noticed, since it may only have been overtaken; again when an answer is overdue by the round
// trip time measured from earlier repairs, or when it would be too late after that; at most
// VIDEO_REPAIR_TRIES_MAX times (once for a whole frame above the base layer, which the relay may
// simply have stopped forwarding), and never when the answer would come more than
// VIDEO_REPAIR_DEADLINE_MS after the notice.
//
// Memory: how large a frame is, is its sender's claim, made with whichever fragment comes first,
// so nothing is set aside for it. The payloads that arrived are kept one by one in a store all
// slots share (VideoFragmentStore) and put together when the frame is complete. A sender can
// then only make a viewer hold what it really sends, and the relay forwards no more than 1.5
// times the stream's target; the store's own limit is above what the highest target needs.
//
// Not worth asking or waiting for: frames older than a keyframe that began to arrive; anything
// but a keyframe (and what follows it) while the stream needs one; and frames of a higher
// layer when the round trip is long, where the pause would hurt more than the lost frames, which
// the frames after them do not need (videoRepairMaxRTT).
//
// Giving up: when a missing fragment's tries are used up, or the frame is not worth repairing, a
// newer one is complete and the reordering delay is over, or nothing of the frame came for
// VIDEO_REASSEMBLY_TIMEOUT_MS, or the slots run out. The tracker then says whether that needs a
// keyframe.
//
// Loss (VideoReassembler_takeLoss) is counted per fragment as the network lost it, before any
// repair: a fragment that came only as a repair counts as lost. What the relay never sent, because
// the viewer had paused the stream, is not lost (VideoReassembler_startOver).

import "../common"
import "base:runtime"
import "core:math"

// A third of a second at 60 frames a second: what can wait for one repair within its deadline.
VIDEO_REASSEMBLY_SLOTS :: 20
// The most fragments a stream's unfinished frames may hold together, 4.2 MB of payload: a third of
// a second (every slot in use at 60 frames a second) at the 50 Mbit/s an admin may allow a stream
// is 2.1 MB, and the largest keyframe 1 MB. When they are all in use the oldest frame goes. With
// the frame being handed out (1 MB) and the slots' repairs and places (23 KB each) a stream takes
// at most 5.7 MB, and one that sends a single fragment of each frame 0.5 MB, whatever it claims.
VIDEO_REASSEMBLY_CHUNK_FRAGMENTS :: 64
VIDEO_REASSEMBLY_CHUNKS :: 55
VIDEO_REASSEMBLY_FRAGMENTS_MAX :: VIDEO_REASSEMBLY_CHUNKS * VIDEO_REASSEMBLY_CHUNK_FRAGMENTS
VIDEO_REASSEMBLY_TIMEOUT_MS :: 500
VIDEO_FRAGMENT_BITMAP_WORDS :: (common.VIDEO_FRAME_FRAGMENTS_MAX + 63) / 64
#assert(VIDEO_FRAGMENT_BITMAP_WORDS == common.VIDEO_NACK_BLOCKS_MAX)

VIDEO_REPAIR_REORDER_MS :: 10
// Longer than the pacer's gap between two fragments at the lowest camera target.
VIDEO_REPAIR_SILENCE_MS :: 60
VIDEO_REPAIR_TRIES_MAX :: 3
// How long a frame may hold up the ones after it. The relay keeps fragments as long
// (VIDEO_RELAY_CACHE_MAX_AGE_NANOS).
VIDEO_REPAIR_DEADLINE_MS :: 300
// The round trip assumed before the first repair arrived.
VIDEO_REPAIR_RTT_START_MS :: 100
VIDEO_REPAIR_RETRY_MIN_MS :: 20
VIDEO_REPAIR_RETRY_MAX_MS :: 250
// On a long round trip the answer to the first NACK is overdue only when it is too late for
// another. The next one then goes out before that, this long before the last moment (the relay
// had the fragment before this client noticed): a repair for nothing costs less than a keyframe.
VIDEO_REPAIR_LAST_MARGIN_MS :: 40
// The longest round trips at which frames above the base layer are repaired: those that later
// frames refer to, and the top layer's, which none does.
VIDEO_REPAIR_MIDDLE_RTT_MAX_MS :: 150
VIDEO_REPAIR_TOP_RTT_MAX_MS :: 60
// A longer gap is an outage, not loss: a keyframe is cheaper than all of it again.
VIDEO_REPAIR_GAP_FRAMES_MAX :: 12
// How long an answer, and then a second one, is waited for to measure the round trip.
VIDEO_REPAIR_PROBE_MAX_MS :: 2000
VIDEO_REPAIR_PROBE_SECOND_MS :: 250

// When one missing fragment (or a whole unseen frame) was noticed and asked for.
VideoFragmentRepair :: struct {
	noticedAtMS: i64,
	askedAtMS:   i64,
	tries:       int,
}

VideoAssemblyState :: enum u8 {
	Free,
	Unseen, // nothing of the frame arrived, but it should have
	Assembling,
	Complete, // waiting for older frames
}

VideoAssemblySlot :: struct {
	state:         VideoAssemblyState,
	frameNumber:   u32,
	flags:         u8, // without VIDEO_FRAGMENT_FLAG_RESENT
	layer:         u8,
	codec:         common.VideoCodec,
	timestamp:     u32,
	fragmentCount: u16,
	received:      u16,
	originals:     u16, // of those received, the ones the network did not lose
	// The last fragment's payload length (the only one that may be short); -1 until it came.
	lastLength:    int,
	// One bit a fragment: arrived; arrived only as a repair; noticed as missing at some time.
	bitmap:        [VIDEO_FRAGMENT_BITMAP_WORDS]u64,
	repaired:      [VIDEO_FRAGMENT_BITMAP_WORDS]u64,
	noticed:       [VIDEO_FRAGMENT_BITMAP_WORDS]u64,
	allNoticed:    bool,
	// When its last fragment arrived; for an unseen frame, when it was noticed.
	lastAtMS:      i64,
	unseen:        VideoFragmentRepair, // the whole frame's, while Unseen
	repairs:       []VideoFragmentRepair, // by fragmentIndex, meaningful where noticed
	places:        []u16, // by fragmentIndex, in the store, meaningful where it arrived
}

VideoFragmentChunk :: struct {
	payloads: [VIDEO_REASSEMBLY_CHUNK_FRAGMENTS][common.VIDEO_FRAGMENT_PAYLOAD_MAX]u8,
	nextFree: [VIDEO_REASSEMBLY_CHUNK_FRAGMENTS]u16, // of a free place
}

// The payloads of the fragments that arrived, each at a place from 1 up (0 is none). It grows by a
// chunk when no place is free and never shrinks, so allocating soon ends.
VideoFragmentStore :: struct {
	chunks:     [VIDEO_REASSEMBLY_CHUNKS]^VideoFragmentChunk,
	chunkCount: int,
	firstFree:  u16,
	used:       int,
}

// A frame the reassembler is done with: complete, or given up incomplete.
VideoResolvedFrame :: struct {
	frameNumber: u32,
	flags:       u8,
	layer:       u8,
	complete:    bool,
}

// A complete frame. data borrows the reassembler's buffer until the next VideoReassembler_next.
VideoAssembledFrame :: struct {
	frameNumber: u32,
	flags:       u8,
	layer:       u8,
	codec:       common.VideoCodec,
	timestamp:   u32,
	data:        []u8,
}

VideoFragmentOutcome :: enum u8 {
	Accepted,
	Completed,
	Duplicate, // that fragment of the frame already arrived
	Late, // of a frame already handed out or given up
	Mismatched, // a header that differs from the frame's, or a short fragment before the last
}

VideoReassemblyStats :: struct {
	fragments:         u64,
	duplicates:        u64,
	late:              u64,
	mismatched:        u64,
	framesComplete:    u64,
	framesIncomplete:  u64,
	// Repairs: fragments asked for (each try counts), those that arrived in time, those that
	// did not (their frame was done, or the original came after all), and complete frames that
	// needed one.
	fragmentsAsked:    u64,
	fragmentsRepaired: u64,
	repairsUnused:     u64,
	framesRepaired:    u64,
	// Lost by the network, before repair (VideoReassembler_takeLoss).
	fragmentsLost:     u64,
}

// One fragment whose repair is being timed. index -1 is a whole frame.
@(private = "file")
VideoRepairProbe :: struct {
	active:       bool,
	frameNumber:  u32,
	index:        int,
	askedAtMS:    i64,
	againAtMS:    i64, // when it was last asked for again, 0 if it was not
	answeredAtMS: i64, // the first answer, 0 before it and when that ended the measurement
}

VideoReassembler :: struct {
	slots:        [VIDEO_REASSEMBLY_SLOTS]VideoAssemblySlot,
	store:        VideoFragmentStore,
	frame:        []u8, // the last complete frame, put together
	// The newest frame handed out or given up: fragments of it or older are late.
	hasDone:      bool,
	doneUpTo:     u32,
	// The newest frame an original arrived of, the last keyframe seen, and the newest frame of
	// each layer: what says which frame numbers this viewer should get.
	hasNewest:    bool,
	newest:       u32,
	layers:       int,
	patternKnown: bool,
	patternBase:  u32,
	hasSeen:      [VIDEO_TRACKED_LAYERS]bool,
	seen:         [VIDEO_TRACKED_LAYERS]u32,
	// The measured time from a NACK to its repair, smoothed.
	rttMS:        f64,
	rttMeasured:  bool,
	probe:        VideoRepairProbe,
	// Since the last VideoReassembler_takeLoss.
	windowReceived: int,
	windowLost:   int,
	stats:        VideoReassemblyStats,
	allocator:    runtime.Allocator,
}

VideoReassembler_init :: proc(
	assembler: ^VideoReassembler,
	layers: int,
	allocator := context.allocator,
) {
	assembler^ = {}
	assembler.layers = clamp(layers, 1, VIDEO_TRACKED_LAYERS)
	assembler.rttMS = VIDEO_REPAIR_RTT_START_MS
	assembler.allocator = allocator
}

VideoReassembler_destroy :: proc(assembler: ^VideoReassembler) {
	for &slot in assembler.slots {
		delete(slot.repairs, assembler.allocator)
		delete(slot.places, assembler.allocator)
	}
	for chunk in assembler.store.chunks[:assembler.store.chunkCount] {
		free(chunk, assembler.allocator)
	}
	delete(assembler.frame, assembler.allocator)
	assembler^ = {}
}

// ── The store ─────────────────────────────────────────────────────

// Takes a free place, or returns 0 when VIDEO_REASSEMBLY_FRAGMENTS_MAX are in use (or there is no
// memory for more).
@(private = "file")
VideoFragmentStore_take :: proc(
	store: ^VideoFragmentStore,
	allocator: runtime.Allocator,
) -> (
	place: u16,
) {
	if store.firstFree == 0 {
		if store.chunkCount == VIDEO_REASSEMBLY_CHUNKS {
			return 0
		}
		chunk := new(VideoFragmentChunk, allocator)
		if chunk == nil {
			return 0
		}
		first := store.chunkCount * VIDEO_REASSEMBLY_CHUNK_FRAGMENTS + 1
		for &next, index in chunk.nextFree[:VIDEO_REASSEMBLY_CHUNK_FRAGMENTS - 1] {
			next = u16(first + index + 1)
		}
		store.chunks[store.chunkCount] = chunk
		store.chunkCount += 1
		store.firstFree = u16(first)
	}
	place = store.firstFree
	chunk, index := VideoFragmentStore_at(store, place)
	store.firstFree = chunk.nextFree[index]
	store.used += 1
	return place
}

@(private = "file")
VideoFragmentStore_release :: proc(store: ^VideoFragmentStore, place: u16) {
	chunk, index := VideoFragmentStore_at(store, place)
	chunk.nextFree[index] = store.firstFree
	store.firstFree = place
	store.used -= 1
}

@(private = "file")
VideoFragmentStore_at :: proc(
	store: ^VideoFragmentStore,
	place: u16,
) -> (
	chunk: ^VideoFragmentChunk,
	index: int,
) {
	at := int(place) - 1
	return store.chunks[at / VIDEO_REASSEMBLY_CHUNK_FRAGMENTS],
		at % VIDEO_REASSEMBLY_CHUNK_FRAGMENTS
}

// ── Slots ─────────────────────────────────────────────────────────

@(private = "file")
VideoReassembler_find :: proc(
	assembler: ^VideoReassembler,
	frameNumber: u32,
) -> ^VideoAssemblySlot {
	for &slot in assembler.slots {
		if slot.state != .Free && slot.frameNumber == frameNumber {
			return &slot
		}
	}
	return nil
}

@(private = "file")
VideoReassembler_freeSlot :: proc(assembler: ^VideoReassembler) -> ^VideoAssemblySlot {
	for &slot in assembler.slots {
		if slot.state == .Free {
			return &slot
		}
	}
	return nil
}

// Whether anything of slot's frame arrived.
@(private = "file")
VideoAssemblySlot_holdsFrame :: proc(slot: ^VideoAssemblySlot) -> bool {
	return slot.state == .Assembling || slot.state == .Complete
}

// Grows buffer, whose content is not needed any more, to hold perFragment elements for each of
// count fragments. Sizes go up in powers of two, so growing soon ends whatever the frame sizes.
@(private = "file")
videoReassemblyGrow :: proc(
	buffer: ^[]$T,
	count, perFragment: int,
	allocator: runtime.Allocator,
) {
	if len(buffer) >= count * perFragment {
		return
	}
	delete(buffer^, allocator)
	fragments := min(math.next_power_of_two(count), common.VIDEO_FRAME_FRAGMENTS_MAX)
	buffer^ = make([]T, fragments * perFragment, allocator)
}

// The slot with the lowest frame number above after (or of all, with any set).
@(private = "file")
VideoReassembler_oldest :: proc(
	assembler: ^VideoReassembler,
	after: u32 = 0,
	any := true,
) -> ^VideoAssemblySlot {
	oldest: ^VideoAssemblySlot
	for &slot in assembler.slots {
		if slot.state != .Free &&
		   (any || slot.frameNumber > after) &&
		   (oldest == nil || slot.frameNumber < oldest.frameNumber) {
			oldest = &slot
		}
	}
	return oldest
}

// The newest frame in a slot that is known to be a keyframe.
@(private = "file")
VideoReassembler_keyframe :: proc(
	assembler: ^VideoReassembler,
) -> (
	frameNumber: u32,
	ok: bool,
) {
	for &slot in assembler.slots {
		if VideoAssemblySlot_holdsFrame(&slot) &&
		   slot.flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0 &&
		   (!ok || slot.frameNumber > frameNumber) {
			frameNumber, ok = slot.frameNumber, true
		}
	}
	return
}

// Whether a keyframe is arriving or waits for its turn, so asking for another is pointless.
VideoReassembler_hasKeyframe :: proc(assembler: ^VideoReassembler) -> bool {
	_, ok := VideoReassembler_keyframe(assembler)
	return ok
}

// Whether any frame is unfinished: only then is there anything to time.
VideoReassembler_isWaiting :: proc(assembler: ^VideoReassembler) -> bool {
	return VideoReassembler_oldest(assembler) != nil
}

// Empties the slot, whose frame is done with: later fragments of it, and of older frames, are late.
@(private = "file")
VideoReassembler_empty :: proc(assembler: ^VideoReassembler, slot: ^VideoAssemblySlot) {
	if VideoAssemblySlot_holdsFrame(slot) {
		for index in 0 ..< int(slot.fragmentCount) {
			if slot.bitmap[index / 64] & (u64(1) << uint(index % 64)) != 0 {
				VideoFragmentStore_release(&assembler.store, slot.places[index])
			}
		}
	}
	slot.state = .Free
	if !assembler.hasDone || slot.frameNumber > assembler.doneUpTo {
		assembler.hasDone = true
		assembler.doneUpTo = slot.frameNumber
	}
}

// The slot's frame is complete or given up: counts what the network lost of it and empties the
// slot.
@(private = "file")
VideoReassembler_finish :: proc(assembler: ^VideoReassembler, slot: ^VideoAssemblySlot) {
	if slot.state != .Unseen {
		lost := int(slot.fragmentCount) - int(slot.originals)
		assembler.windowReceived += int(slot.originals)
		assembler.windowLost += lost
		assembler.stats.fragmentsLost += u64(lost)
	}
	VideoReassembler_empty(assembler, slot)
}

// The relay stopped forwarding the stream, or starts again, which it does at a keyframe (#376):
// what is unfinished will never get its rest, and no gap says anything about the network. Counts
// nothing, also not what was lost of the frames it drops. What was counted before stays, and so do
// the measured round trip, the buffers and the newest frame, which is done with like every other.
VideoReassembler_startOver :: proc(assembler: ^VideoReassembler) {
	for &slot in assembler.slots {
		if slot.state != .Free {
			VideoReassembler_empty(assembler, &slot)
		}
	}
	assembler.patternKnown = false
	assembler.hasSeen = {}
}

// ── Noticing ──────────────────────────────────────────────────────

// Notes every fragment of slot below end that has not arrived and was not noticed before.
@(private = "file")
VideoAssemblySlot_notice :: proc(slot: ^VideoAssemblySlot, end: int, nowMS: i64) {
	for word in 0 ..< (end + 63) / 64 {
		covered := max(u64)
		if bits := end - word * 64; bits < 64 {
			covered = (u64(1) << uint(bits)) - 1
		}
		missing := covered &~ slot.bitmap[word] &~ slot.noticed[word]
		slot.noticed[word] |= missing
		for bit in 0 ..< 64 {
			if missing == 0 {
				break
			}
			if missing & 1 != 0 {
				slot.repairs[word * 64 + bit] = {
					noticedAtMS = nowMS,
				}
			}
			missing >>= 1
		}
	}
}

@(private = "file")
VideoAssemblySlot_noticeAll :: proc(slot: ^VideoAssemblySlot, nowMS: i64) {
	if slot.state == .Assembling && !slot.allNoticed {
		slot.allNoticed = true
		VideoAssemblySlot_notice(slot, int(slot.fragmentCount), nowMS)
	}
}

// The layer frameNumber has in the pattern, and whether this viewer should be getting it: the
// base layer, or one it got a frame of within two of its periods.
@(private = "file")
VideoReassembler_expects :: proc(
	assembler: ^VideoReassembler,
	frameNumber: u32,
) -> (
	layer: int,
	expected: bool,
) {
	if !assembler.patternKnown || frameNumber <= assembler.patternBase {
		return 0, false
	}
	layer = videoTemporalLayer(
		i64(frameNumber) - i64(assembler.patternBase),
		assembler.layers,
	)
	if layer == 0 {
		return 0, true
	}
	spacing, _ := videoLayerSpacing(layer, assembler.layers)
	distance := i64(frameNumber) - i64(assembler.seen[layer])
	return layer, assembler.hasSeen[layer] && distance <= 2 * spacing
}

// An original of frameNumber arrived: updates what is expected, and notices what it says is
// missing of the frames before it.
@(private = "file")
VideoReassembler_noticeBefore :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	nowMS: i64,
) {
	frameNumber := slot.frameNumber
	for &older in assembler.slots {
		if older.state == .Assembling && older.frameNumber < frameNumber {
			VideoAssemblySlot_noticeAll(&older, nowMS)
		}
	}
	keyframe := slot.flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0
	layer := min(int(common.videoLayerTemporalID(slot.layer)), VIDEO_TRACKED_LAYERS - 1)
	if keyframe {
		if !assembler.patternKnown || frameNumber > assembler.patternBase {
			assembler.patternKnown = true
			assembler.patternBase = frameNumber
		}
	} else if assembler.patternKnown &&
	   frameNumber > assembler.patternBase &&
	   videoTemporalLayer(i64(frameNumber) - i64(assembler.patternBase), assembler.layers) !=
		   layer {
		// A whole keyframe was missed; nobody knows which frames the gap had.
		assembler.patternKnown = false
	}
	if assembler.hasNewest &&
	   frameNumber > assembler.newest + 1 &&
	   frameNumber - assembler.newest - 1 <= VIDEO_REPAIR_GAP_FRAMES_MAX &&
	   !keyframe {
		for missing in assembler.newest + 1 ..< frameNumber {
			missingLayer, expected := VideoReassembler_expects(assembler, missing)
			if !expected ||
			   (assembler.hasDone && missing <= assembler.doneUpTo) ||
			   VideoReassembler_find(assembler, missing) != nil {
				continue
			}
			unseen := VideoReassembler_freeSlot(assembler)
			if unseen == nil {
				break
			}
			unseen.state = .Unseen
			unseen.frameNumber = missing
			unseen.flags = 0
			unseen.layer = common.makeVideoLayer(u8(missingLayer), 0)
			unseen.lastAtMS = nowMS
			unseen.unseen = {
				noticedAtMS = nowMS,
			}
		}
	}
	if !assembler.hasNewest || frameNumber > assembler.newest {
		assembler.hasNewest = true
		assembler.newest = frameNumber
	}
	if !assembler.hasSeen[layer] || frameNumber > assembler.seen[layer] {
		assembler.hasSeen[layer] = true
		assembler.seen[layer] = frameNumber
	}
}

// ── Adding ────────────────────────────────────────────────────────

// Makes slot an assembling one for fragment's frame. An unseen frame that was already asked for
// whole counts as asked for in each of the fragments that covered.
@(private = "file")
VideoReassembler_beginFrame :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	fragment: ^VideoInboundFragment,
	flags: u8,
) {
	count := int(fragment.fragmentCount)
	videoReassemblyGrow(&slot.repairs, count, 1, assembler.allocator)
	videoReassemblyGrow(&slot.places, count, 1, assembler.allocator)
	wasUnseen := slot.state == .Unseen
	slot.state = .Assembling
	slot.frameNumber = fragment.frameNumber
	slot.flags = flags
	slot.layer = fragment.layer
	slot.codec = fragment.codec
	slot.timestamp = fragment.timestamp
	slot.fragmentCount = fragment.fragmentCount
	slot.received = 0
	slot.originals = 0
	slot.lastLength = -1
	slot.bitmap = {}
	slot.repaired = {}
	slot.noticed = {}
	slot.allNoticed = false
	if wasUnseen {
		VideoAssemblySlot_noticeAll(slot, slot.unseen.noticedAtMS)
		for index in 0 ..< min(count, common.VIDEO_NACK_BLOCK_FRAGMENTS) {
			slot.repairs[index] = slot.unseen
		}
	}
}

// Adds one fragment that arrived at nowMS. Call VideoReassembler_next until it has nothing
// after every add.
VideoReassembler_add :: proc(
	assembler: ^VideoReassembler,
	fragment: ^VideoInboundFragment,
	nowMS: i64,
) -> VideoFragmentOutcome {
	assembler.stats.fragments += 1
	resent := fragment.flags & common.VIDEO_FRAGMENT_FLAG_RESENT != 0
	flags := fragment.flags &~ common.VIDEO_FRAGMENT_FLAG_RESENT
	frameNumber := fragment.frameNumber
	count := int(fragment.fragmentCount)
	index := int(fragment.fragmentIndex)
	length := int(fragment.length)
	if resent {
		VideoReassembler_measure(assembler, frameNumber, index, nowMS)
	}
	if assembler.hasDone && frameNumber <= assembler.doneUpTo {
		assembler.stats.late += 1
		if resent {
			assembler.stats.repairsUnused += 1
		}
		return .Late
	}
	if count < 1 ||
	   count > common.VIDEO_FRAME_FRAGMENTS_MAX ||
	   index >= count ||
	   length < 1 ||
	   length > common.VIDEO_FRAGMENT_PAYLOAD_MAX ||
	   (index < count - 1 && length != common.VIDEO_FRAGMENT_PAYLOAD_MAX) {
		assembler.stats.mismatched += 1
		return .Mismatched
	}
	slot := VideoReassembler_find(assembler, frameNumber)
	if slot == nil {
		slot = VideoReassembler_freeSlot(assembler)
		if slot == nil {
			// Never, while the caller takes what next has: it always leaves a slot free.
			assembler.stats.late += 1
			return .Late
		}
	}
	if !VideoAssemblySlot_holdsFrame(slot) {
		VideoReassembler_beginFrame(assembler, slot, fragment, flags)
	}
	if slot.fragmentCount != fragment.fragmentCount ||
	   slot.flags != flags ||
	   slot.layer != fragment.layer ||
	   slot.codec != fragment.codec ||
	   slot.timestamp != fragment.timestamp {
		assembler.stats.mismatched += 1
		return .Mismatched
	}
	word := index / 64
	bit := u64(1) << uint(index % 64)
	if slot.bitmap[word] & bit != 0 {
		assembler.stats.duplicates += 1
		if resent {
			assembler.stats.repairsUnused += 1
		} else if slot.repaired[word] & bit != 0 {
			// The original was only slow: it was not lost after all.
			slot.repaired[word] &~= bit
			slot.originals += 1
		}
		return .Duplicate
	}
	place := VideoFragmentStore_take(&assembler.store, assembler.allocator)
	if place == 0 {
		// Nor this: next leaves a place free too.
		assembler.stats.late += 1
		return .Late
	}
	slot.places[index] = place
	slot.bitmap[word] |= bit
	chunk, at := VideoFragmentStore_at(&assembler.store, place)
	copy(chunk.payloads[at][:length], fragment.payload[:length])
	if index == count - 1 {
		slot.lastLength = length
	}
	slot.received += 1
	slot.lastAtMS = nowMS
	if resent {
		slot.repaired[word] |= bit
		assembler.stats.fragmentsRepaired += 1
	} else {
		slot.originals += 1
		VideoAssemblySlot_notice(slot, index, nowMS)
		VideoReassembler_noticeBefore(assembler, slot, nowMS)
	}
	if int(slot.received) < count {
		return .Accepted
	}
	slot.state = .Complete
	return .Completed
}

// ── Repair ────────────────────────────────────────────────────────

// The longest round trip at which a frame of layer is worth a repair, in milliseconds.
videoRepairMaxRTT :: proc(layer, layers: int) -> f64 {
	switch {
	case layer == 0:
		return VIDEO_REPAIR_DEADLINE_MS
	case layer < layers - 1:
		return VIDEO_REPAIR_MIDDLE_RTT_MAX_MS
	}
	return VIDEO_REPAIR_TOP_RTT_MAX_MS
}

// How long after a NACK its answer is overdue.
@(private = "file")
VideoReassembler_retryMS :: proc(assembler: ^VideoReassembler) -> i64 {
	interval := assembler.rttMS + max(10, assembler.rttMS / 4)
	return i64(clamp(interval, VIDEO_REPAIR_RETRY_MIN_MS, VIDEO_REPAIR_RETRY_MAX_MS))
}

// A repair arrived, in time or not: if it is the one being timed, takes its round trip.
//
// An answer to a fragment asked for more than once could be to any of the NACKs. It proves only
// that the round trip is at least the time since the last of them, which is what matters when
// the round trip grew and every repair now comes after the retries: the estimate follows at once.
// A second answer then proves that the first was to the first NACK; without one, the first NACK
// or its answer was lost (VideoReassembler_settleProbe).
@(private = "file")
VideoReassembler_measure :: proc(
	assembler: ^VideoReassembler,
	frameNumber: u32,
	index: int,
	nowMS: i64,
) {
	probe := &assembler.probe
	if !probe.active ||
	   probe.frameNumber != frameNumber ||
	   (probe.index >= 0 && probe.index != index) {
		return
	}
	if probe.answeredAtMS != 0 {
		probe.active = false
		VideoReassembler_takeRTT(assembler, probe.answeredAtMS - probe.askedAtMS)
	} else if probe.againAtMS == 0 {
		probe.active = false
		VideoReassembler_takeRTT(assembler, nowMS - probe.askedAtMS)
	} else {
		probe.index = index
		probe.answeredAtMS = nowMS
		assembler.rttMS = max(assembler.rttMS, f64(nowMS - probe.againAtMS))
	}
}

// Ends a measurement whose answer, or second answer, is not coming any more.
@(private = "file")
VideoReassembler_settleProbe :: proc(assembler: ^VideoReassembler, nowMS: i64) {
	probe := &assembler.probe
	if !probe.active {
		return
	}
	if probe.answeredAtMS != 0 {
		if nowMS - probe.answeredAtMS > VIDEO_REPAIR_PROBE_SECOND_MS {
			probe.active = false
			VideoReassembler_takeRTT(assembler, probe.answeredAtMS - probe.againAtMS)
		}
	} else if nowMS - probe.askedAtMS > VIDEO_REPAIR_PROBE_MAX_MS {
		probe.active = false
	}
}

// Smooths a measured round trip into the estimate, quicker upwards: one that is too low makes
// every repair come too late, one that is too high only delays the retries.
@(private = "file")
VideoReassembler_takeRTT :: proc(assembler: ^VideoReassembler, sampleMS: i64) {
	sample := f64(sampleMS)
	if !assembler.rttMeasured {
		assembler.rttMeasured = true
		assembler.rttMS = sample
	} else if sample > assembler.rttMS {
		assembler.rttMS += (sample - assembler.rttMS) / 2
	} else {
		assembler.rttMS += (sample - assembler.rttMS) / 8
	}
}

@(private = "file")
VideoRepairStatus :: enum u8 {
	Idle, // nothing is missing that anyone noticed
	Waiting, // for the reordering delay, or for an answer
	Due, // to be asked for now
	Failed, // no tries or no time left
}

@(private = "file")
VideoReassembler_repairStatus :: proc(
	assembler: ^VideoReassembler,
	repair: VideoFragmentRepair,
	triesMax: int,
	nowMS: i64,
) -> VideoRepairStatus {
	deadlineMS := repair.noticedAtMS + VIDEO_REPAIR_DEADLINE_MS
	canAsk := repair.tries < triesMax && nowMS + i64(assembler.rttMS) <= deadlineMS
	if repair.tries == 0 {
		if nowMS < repair.noticedAtMS + VIDEO_REPAIR_REORDER_MS {
			return .Waiting
		}
		return .Due if canAsk else .Failed
	}
	overdueMS := repair.askedAtMS + VideoReassembler_retryMS(assembler)
	if canAsk {
		dueMS := overdueMS
		lastMS := deadlineMS - i64(assembler.rttMS) - VIDEO_REPAIR_LAST_MARGIN_MS
		if lastMS - repair.askedAtMS >= VIDEO_REPAIR_RETRY_MIN_MS {
			dueMS = min(dueMS, lastMS)
		}
		return .Due if nowMS >= dueMS else .Waiting
	}
	// The last answer may still be on its way.
	overdueMS = min(overdueMS, deadlineMS + VIDEO_REPAIR_RETRY_MIN_MS)
	return .Failed if nowMS >= overdueMS else .Waiting
}

@(private = "file")
VideoReassembler_unseenTries :: proc(slot: ^VideoAssemblySlot) -> int {
	return VIDEO_REPAIR_TRIES_MAX if common.videoLayerTemporalID(slot.layer) == 0 else 1
}

// Whether anything in slot, which is not complete, is past saving, or can still be saved. With
// reorderOnly nothing is asked for: what is missing is only given the reordering delay.
@(private = "file")
VideoReassembler_slotStatus :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	nowMS: i64,
	reorderOnly := false,
) -> VideoRepairStatus {
	if slot.state == .Unseen {
		tries := 0 if reorderOnly else VideoReassembler_unseenTries(slot)
		return VideoReassembler_repairStatus(assembler, slot.unseen, tries, nowMS)
	}
	tries := 0 if reorderOnly else VIDEO_REPAIR_TRIES_MAX
	worst := VideoRepairStatus.Idle
	for noticed, word in slot.noticed {
		missing := noticed &~ slot.bitmap[word]
		for index := word * 64; missing != 0; index += 1 {
			if missing & 1 != 0 {
				repair := slot.repairs[index]
				status := VideoReassembler_repairStatus(assembler, repair, tries, nowMS)
				worst = max(worst, status)
			}
			missing >>= 1
		}
	}
	return worst
}

// Whether slot's frame is worth asking and waiting for. keyframeOnly: the stream needs a
// keyframe, so only that and what follows it decodes.
@(private = "file")
VideoReassembler_worthRepair :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	keyframeOnly: bool,
) -> bool {
	keyframe, hasKeyframe := VideoReassembler_keyframe(assembler)
	if hasKeyframe && slot.frameNumber < keyframe {
		return false
	}
	if keyframeOnly && !hasKeyframe {
		return false
	}
	layer := int(common.videoLayerTemporalID(slot.layer))
	return assembler.rttMS <= videoRepairMaxRTT(layer, assembler.layers)
}

// Puts slot's complete frame together in the assembler's one buffer for that.
@(private = "file")
VideoReassembler_join :: proc(assembler: ^VideoReassembler, slot: ^VideoAssemblySlot) -> []u8 {
	PAYLOAD_MAX :: common.VIDEO_FRAGMENT_PAYLOAD_MAX
	count := int(slot.fragmentCount)
	videoReassemblyGrow(&assembler.frame, count, PAYLOAD_MAX, assembler.allocator)
	for index in 0 ..< count {
		chunk, at := VideoFragmentStore_at(&assembler.store, slot.places[index])
		length := PAYLOAD_MAX if index < count - 1 else slot.lastLength
		copy(assembler.frame[index * PAYLOAD_MAX:], chunk.payloads[at][:length])
	}
	return assembler.frame[:(count - 1) * PAYLOAD_MAX + slot.lastLength]
}

// Takes the next resolved frame, in frame order. resolved.complete says whether frame holds it
// or it was given up. Returns false when there is none yet; time alone can change that, so it is
// also called without new fragments while VideoReassembler_isWaiting.
VideoReassembler_next :: proc(
	assembler: ^VideoReassembler,
	nowMS: i64,
	keyframeOnly: bool,
	frame: ^VideoAssembledFrame,
) -> (
	resolved: VideoResolvedFrame,
	ok: bool,
) {
	// Only the newest frame may still be arriving; it is missing something once it is silent.
	if assembler.hasNewest {
		newest := VideoReassembler_find(assembler, assembler.newest)
		if newest != nil && nowMS - newest.lastAtMS >= VIDEO_REPAIR_SILENCE_MS {
			VideoAssemblySlot_noticeAll(newest, nowMS)
		}
	}
	for {
		slot := VideoReassembler_oldest(assembler)
		if slot == nil {
			return {}, false
		}
		resolved = VideoResolvedFrame {
			frameNumber = slot.frameNumber,
			flags       = slot.flags,
			layer       = slot.layer,
			complete    = slot.state == .Complete,
		}
		if slot.state == .Complete {
			frame^ = VideoAssembledFrame {
				frameNumber = slot.frameNumber,
				flags       = slot.flags,
				layer       = slot.layer,
				codec       = slot.codec,
				timestamp   = slot.timestamp,
				data        = VideoReassembler_join(assembler, slot),
			}
			assembler.stats.framesComplete += 1
			if slot.originals < slot.fragmentCount {
				assembler.stats.framesRepaired += 1
			}
			VideoReassembler_finish(assembler, slot)
			return resolved, true
		}

		giveUp: bool
		keyframe, hasKeyframe := VideoReassembler_keyframe(assembler)
		switch {
		case hasKeyframe && slot.frameNumber < keyframe:
			giveUp = true
		case VideoReassembler_freeSlot(assembler) == nil,
		     assembler.store.used == VIDEO_REASSEMBLY_FRAGMENTS_MAX:
			giveUp = true
		case nowMS - slot.lastAtMS >= VIDEO_REASSEMBLY_TIMEOUT_MS:
			giveUp = true
		case VideoReassembler_worthRepair(assembler, slot, keyframeOnly):
			giveUp = VideoReassembler_slotStatus(assembler, slot, nowMS) == .Failed
		case VideoReassembler_slotStatus(assembler, slot, nowMS, reorderOnly = true) != .Waiting:
			for other in assembler.slots {
				giveUp = giveUp || other.state == .Complete
			}
		}
		if !giveUp {
			return {}, false
		}
		unseen := slot.state == .Unseen
		VideoReassembler_finish(assembler, slot)
		if !unseen {
			assembler.stats.framesIncomplete += 1
			return resolved, true
		}
		// Nothing of it ever came: the tracker finds the gap at the next frame.
	}
}

// Fills nack's entries with every fragment that is to be asked for now, oldest frame first, and
// notes them as asked. The rest waits for the next call when it is full. Returns whether there
// is anything to send; the caller fills in whose stream it is.
VideoReassembler_collectNack :: proc(
	assembler: ^VideoReassembler,
	nowMS: i64,
	keyframeOnly: bool,
	nack: ^common.VideoNack,
) -> bool {
	nack.entryCount = 0
	VideoReassembler_settleProbe(assembler, nowMS)
	slot := VideoReassembler_oldest(assembler)
	for slot != nil {
		if slot.state != .Complete &&
		   VideoReassembler_worthRepair(assembler, slot, keyframeOnly) &&
		   !VideoReassembler_askSlot(assembler, slot, nowMS, nack) {
			break
		}
		slot = VideoReassembler_oldest(assembler, slot.frameNumber, any = false)
	}
	return nack.entryCount > 0
}

// Adds what slot is due to ask for. Returns false when nack is full.
@(private = "file")
VideoReassembler_askSlot :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	nowMS: i64,
	nack: ^common.VideoNack,
) -> bool {
	if slot.state == .Unseen {
		tries := VideoReassembler_unseenTries(slot)
		if VideoReassembler_repairStatus(assembler, slot.unseen, tries, nowMS) != .Due {
			return true
		}
		if !common.VideoNack_addMask(nack, slot.frameNumber, 0, max(u64)) {
			return false
		}
		VideoReassembler_asked(assembler, slot, &slot.unseen, -1, nowMS)
		return true
	}
	for noticed, word in slot.noticed {
		missing := noticed &~ slot.bitmap[word]
		due: u64
		for bit in 0 ..< 64 {
			if missing >> uint(bit) == 0 {
				break
			}
			if (missing >> uint(bit)) & 1 == 0 {
				continue
			}
			repair := slot.repairs[word * 64 + bit]
			tries := VIDEO_REPAIR_TRIES_MAX
			if VideoReassembler_repairStatus(assembler, repair, tries, nowMS) == .Due {
				due |= u64(1) << uint(bit)
			}
		}
		if due == 0 {
			continue
		}
		if !common.VideoNack_addMask(nack, slot.frameNumber, u8(word), due) {
			return false
		}
		for bit in 0 ..< 64 {
			if (due >> uint(bit)) & 1 != 0 {
				index := word * 64 + bit
				VideoReassembler_asked(assembler, slot, &slot.repairs[index], index, nowMS)
			}
		}
	}
	return true
}

@(private = "file")
VideoReassembler_asked :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	repair: ^VideoFragmentRepair,
	index: int,
	nowMS: i64,
) {
	probe := &assembler.probe
	if repair.tries == 0 && !probe.active {
		probe^ = {
			active      = true,
			frameNumber = slot.frameNumber,
			index       = index,
			askedAtMS   = nowMS,
		}
	} else if probe.active &&
	   probe.answeredAtMS == 0 &&
	   probe.frameNumber == slot.frameNumber &&
	   (probe.index < 0 || probe.index == index) {
		// Below zero the whole frame was asked for, and any fragment of it may be asked again.
		probe.againAtMS = nowMS
	}
	repair.tries += 1
	repair.askedAtMS = nowMS
	assembler.stats.fragmentsAsked += 1
}

// The fragments of the frames resolved since the last call: those that arrived by themselves,
// and those the network lost, repaired or not. Frames of which nothing ever came are not in it
// (VideoFrameTracker.unseen counts them).
VideoReassembler_takeLoss :: proc(assembler: ^VideoReassembler) -> (received, lost: int) {
	received, lost = assembler.windowReceived, assembler.windowLost
	assembler.windowReceived = 0
	assembler.windowLost = 0
	return
}
