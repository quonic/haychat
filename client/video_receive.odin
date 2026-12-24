package client

// Video receive (#89 design 3, 6 and 8.1, V14-V15, #207): the receive thread of one video
// session. The network worker opens channel 3 datagrams and copies each fragment into the
// inbound ring here (VideoReceiver_pushFragment, never borrowing the datagram); the receive
// thread takes them out, reassembles each stream's frames, opens the end-to-end seal in
// encrypted rooms, decodes and publishes the pictures to the frame store, asks for keyframes and
// writes one receiver report a second.
//
// Reassembly (VideoReassembler, pure): fragments are placed by fragmentIndex into the frame's
// slot (out of order is fine, duplicates are counted and ignored, a fragment whose header
// differs from the frame's is dropped); a frame is complete when every fragment arrived. A frame
// still incomplete VIDEO_REASSEMBLY_TIMEOUT_MS after its first fragment, or older than a frame
// that completed, is given up, and any later fragment of it (or of an older frame) is late.
//
// Loss and decodability (VideoFrameTracker, pure): the stream list says how many temporal layers
// a stream has (VideoStreamInfo.temporalLayers, #233) and each count has one pattern after a
// keyframe (client/vpx: three layers repeat 0, 2, 1, 2, two repeat 0, 1, one is all base layer),
// so a viewer knows each frame number's layer from the last keyframe's number. Frames of a layer
// this viewer receives (the base layer always, a higher one while its frames keep coming) that
// never arrived count as lost, with those given up incomplete; the relay's layer filter (design
// 4.4) and Low quality are therefore not loss. A lost base-layer frame breaks every later frame
// until a keyframe (which is asked for); a lost layer 1 frame breaks the layer 2 frame after it,
// until the next frame of layer 1 or below; layer 2 frames are discardable. A frame whose layer
// is not the one its number says means a keyframe was missed: the stream waits for the next one.
//
// Keyframe requests (design 3): when a stream needs a keyframe, at once and then every
// VIDEO_KEYFRAME_RETRY_MS while it still needs one, at most VIDEO_KEYFRAME_REQUESTS_PER_SECOND a
// second for the whole session (the server's limit per viewer), and never for a picture above
// the size limit (a keyframe would be as large), while the sender's voice key is missing (the
// voice e2ee code asks for that key; the request follows once it arrived), or without the video
// library (nothing would decode it).
//
// Threads: the worker pushes under the ring's mutex (lock order: worker mutex, then the ring's);
// the UI thread changes the stream list and the sinks under controlMutex and reads the published
// statistics under statsMutex. Everything else belongs to the receive thread. Buffers are
// allocated when a stream first needs them and grow only with a larger frame.

import "../common"
import "base:runtime"
import "core:crypto"
import "core:math"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

VIDEO_INBOUND_CAPACITY :: 2048
VIDEO_REASSEMBLY_SLOTS :: 4
VIDEO_REASSEMBLY_TIMEOUT_MS :: 500
VIDEO_FRAGMENT_BITMAP_WORDS :: (common.VIDEO_FRAME_FRAGMENTS_MAX + 63) / 64
// Two kinds for every speaker the voice engine can hear.
VIDEO_RECEIVE_STREAMS_MAX :: 2 * VOICE_MAX_SPEAKERS
VIDEO_KEYFRAME_RETRY_MS :: 1000
VIDEO_RECEIVER_REPORT_INTERVAL_MS :: 1000
// The most temporal layers the tracker follows (L1T3).
VIDEO_TRACKED_LAYERS :: common.VIDEO_TEMPORAL_LAYERS_MAX
// How long the receive thread waits for fragments before it looks at its timers.
VIDEO_RECEIVE_POLL_MS :: 20
VIDEO_SINK_PATH_MAX :: 512

// What a sink does with each decoded picture of a stream (the harness's video-sink).
VideoSinkMode :: enum u8 {
	Count, // only count (the default)
	Pattern, // read the test pattern's frame number back (video_source.odin)
	File, // append the raw I420 picture to a file
	// Read a synthetic source's marks (video_synthetic.odin): the frame index into the
	// pattern counters and the capture time into the latency histogram (#212).
	Synthetic,
}

// Capture-to-decode latency of a synthetic sink, in buckets of VIDEO_LATENCY_BUCKET_US up to
// VIDEO_LATENCY_BUCKETS of them (the last bucket takes everything longer). Allocated by the
// receive thread at the sink's first picture; setting the sink again starts it over.
VIDEO_LATENCY_BUCKET_US :: 250
VIDEO_LATENCY_BUCKETS :: 4000
// Marks further apart than this are not a latency (another host's clock, a wrapped stamp).
VIDEO_LATENCY_MAX_US :: 10_000_000

VideoLatencyHistogram :: struct {
	buckets: [VIDEO_LATENCY_BUCKETS]u32,
	count:   u64,
	totalUS: u64,
	maxUS:   u32,
}

VideoLatencyHistogram_add :: proc(histogram: ^VideoLatencyHistogram, latencyUS: u32) {
	bucket := min(int(latencyUS / VIDEO_LATENCY_BUCKET_US), VIDEO_LATENCY_BUCKETS - 1)
	histogram.buckets[bucket] += 1
	histogram.count += 1
	histogram.totalUS += u64(latencyUS)
	histogram.maxUS = max(histogram.maxUS, latencyUS)
}

// The latency at or below which share (0..1) of the samples lie: the upper edge of the bucket
// that holds it, at most the largest sample. 0 without samples.
videoLatencyPercentileUS :: proc(histogram: ^VideoLatencyHistogram, share: f64) -> u32 {
	if histogram.count == 0 {
		return 0
	}
	wanted := u64(math.ceil(share * f64(histogram.count)))
	wanted = clamp(wanted, 1, histogram.count)
	seen: u64
	for count, bucket in histogram.buckets {
		seen += u64(count)
		if seen >= wanted {
			return min(u32(bucket + 1) * VIDEO_LATENCY_BUCKET_US, histogram.maxUS)
		}
	}
	return histogram.maxUS
}

// ── Inbound ring (worker → receive thread) ────────────────────────

VideoInboundFragment :: struct {
	senderUserID:  u32,
	kind:          common.VideoStreamKind,
	flags:         u8,
	layer:         u8,
	codec:         common.VideoCodec,
	frameNumber:   u32,
	fragmentIndex: u16,
	fragmentCount: u16,
	timestamp:     u32,
	length:        u16,
	payload:       [common.VIDEO_FRAGMENT_PAYLOAD_MAX]u8,
}

VideoInboundRing :: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	items:    [VIDEO_INBOUND_CAPACITY]VideoInboundFragment,
	head:     int,
	count:    int,
	// Fragments dropped because the receive thread fell behind (the oldest go first).
	overflow: u64,
	pushed:   u64,
}

// Copies fragment into the ring, dropping the oldest when it is full. Any thread.
VideoInboundRing_push :: proc(ring: ^VideoInboundRing, fragment: ^common.ServerVideoFragment) {
	sync.mutex_lock(&ring.mutex)
	if ring.count == VIDEO_INBOUND_CAPACITY {
		ring.head = (ring.head + 1) % VIDEO_INBOUND_CAPACITY
		ring.count -= 1
		ring.overflow += 1
	}
	item := &ring.items[(ring.head + ring.count) % VIDEO_INBOUND_CAPACITY]
	item.senderUserID = fragment.senderUserId
	item.kind = fragment.kind
	item.flags = fragment.flags
	item.layer = fragment.layer
	item.codec = fragment.codec
	item.frameNumber = fragment.frameNumber
	item.fragmentIndex = fragment.fragmentIndex
	item.fragmentCount = fragment.fragmentCount
	item.timestamp = fragment.timestamp
	item.length = u16(copy(item.payload[:], fragment.payload))
	ring.count += 1
	ring.pushed += 1
	sync.mutex_unlock(&ring.mutex)
	sync.cond_signal(&ring.cond)
}

// Moves the oldest fragment into out, waiting up to timeoutMS when the ring is empty.
VideoInboundRing_pop :: proc(
	ring: ^VideoInboundRing,
	out: ^VideoInboundFragment,
	timeoutMS: int,
) -> bool {
	sync.mutex_lock(&ring.mutex)
	defer sync.mutex_unlock(&ring.mutex)
	if ring.count == 0 && timeoutMS > 0 {
		_ = sync.cond_wait_with_timeout(
			&ring.cond,
			&ring.mutex,
			time.Duration(timeoutMS) * time.Millisecond,
		)
	}
	if ring.count == 0 {
		return false
	}
	item := &ring.items[ring.head]
	out^ = item^
	item.length = 0
	ring.head = (ring.head + 1) % VIDEO_INBOUND_CAPACITY
	ring.count -= 1
	return true
}

VideoInboundRing_wake :: proc(ring: ^VideoInboundRing) {
	sync.cond_broadcast(&ring.cond)
}

// ── Reassembly (pure) ─────────────────────────────────────────────

VideoAssemblySlot :: struct {
	used:          bool,
	frameNumber:   u32,
	flags:         u8,
	layer:         u8,
	codec:         common.VideoCodec,
	timestamp:     u32,
	fragmentCount: u16,
	received:      u16,
	// The last fragment's payload length (the only one that may be short); -1 until it came.
	lastLength:    int,
	bitmap:        [VIDEO_FRAGMENT_BITMAP_WORDS]u64,
	firstAtMS:     i64,
	buffer:        []u8,
}

// A frame the reassembler is done with: complete, or given up incomplete.
VideoResolvedFrame :: struct {
	frameNumber: u32,
	flags:       u8,
	layer:       u8,
	complete:    bool,
}

// A complete frame. data borrows the reassembler's slot until the next call.
VideoAssembledFrame :: struct {
	frameNumber: u32,
	flags:       u8,
	layer:       u8,
	codec:       common.VideoCodec,
	timestamp:   u32,
	data:        []u8,
}

// What one add or expire resolved: frames given up (oldest first), then at most one complete.
VideoReassemblyOutput :: struct {
	dropped:      [VIDEO_REASSEMBLY_SLOTS + 1]VideoResolvedFrame,
	droppedCount: int,
	complete:     bool,
	frame:        VideoAssembledFrame,
}

VideoFragmentOutcome :: enum u8 {
	Accepted,
	Completed,
	Duplicate, // that fragment of the frame already arrived
	Late, // a frame already completed or given up, or older than every frame in progress
	Mismatched, // a header that differs from the frame's, or a short fragment before the last
}

VideoReassemblyStats :: struct {
	fragments:        u64,
	duplicates:       u64,
	late:             u64,
	mismatched:       u64,
	framesComplete:   u64,
	framesIncomplete: u64,
}

VideoReassembler :: struct {
	slots:     [VIDEO_REASSEMBLY_SLOTS]VideoAssemblySlot,
	// The newest frame completed or given up: fragments of it or older are late.
	hasDone:   bool,
	doneUpTo:  u32,
	stats:     VideoReassemblyStats,
	allocator: runtime.Allocator,
}

VideoReassembler_init :: proc(assembler: ^VideoReassembler, allocator := context.allocator) {
	assembler^ = {}
	assembler.allocator = allocator
}

VideoReassembler_destroy :: proc(assembler: ^VideoReassembler) {
	for &slot in assembler.slots {
		if slot.buffer != nil {
			delete(slot.buffer, assembler.allocator)
		}
	}
	assembler^ = {}
}

// Forgets every frame in progress (a new stream run); keeps the buffers and the counters.
VideoReassembler_reset :: proc(assembler: ^VideoReassembler) {
	for &slot in assembler.slots {
		slot.used = false
	}
	assembler.hasDone = false
	assembler.doneUpTo = 0
}

@(private = "file")
VideoReassembler_giveUp :: proc(
	assembler: ^VideoReassembler,
	slot: ^VideoAssemblySlot,
	out: ^VideoReassemblyOutput,
) {
	if out.droppedCount < len(out.dropped) {
		out.dropped[out.droppedCount] = VideoResolvedFrame {
			frameNumber = slot.frameNumber,
			flags       = slot.flags,
			layer       = slot.layer,
			complete    = false,
		}
		out.droppedCount += 1
	}
	assembler.stats.framesIncomplete += 1
	if !assembler.hasDone || slot.frameNumber > assembler.doneUpTo {
		assembler.hasDone = true
		assembler.doneUpTo = slot.frameNumber
	}
	slot.used = false
}

// Gives up every slot holding a frame older than frameNumber, oldest first.
@(private = "file")
VideoReassembler_giveUpOlder :: proc(
	assembler: ^VideoReassembler,
	frameNumber: u32,
	out: ^VideoReassemblyOutput,
) {
	for {
		oldest: ^VideoAssemblySlot
		for &slot in assembler.slots {
			if slot.used &&
			   slot.frameNumber < frameNumber &&
			   (oldest == nil || slot.frameNumber < oldest.frameNumber) {
				oldest = &slot
			}
		}
		if oldest == nil {
			return
		}
		VideoReassembler_giveUp(assembler, oldest, out)
	}
}

// Adds one fragment at nowMS. out receives what it resolved (out is cleared first).
VideoReassembler_add :: proc(
	assembler: ^VideoReassembler,
	fragment: ^VideoInboundFragment,
	nowMS: i64,
	out: ^VideoReassemblyOutput,
) -> VideoFragmentOutcome {
	out^ = {}
	assembler.stats.fragments += 1
	frameNumber := fragment.frameNumber
	if assembler.hasDone && frameNumber <= assembler.doneUpTo {
		assembler.stats.late += 1
		return .Late
	}
	count := int(fragment.fragmentCount)
	index := int(fragment.fragmentIndex)
	length := int(fragment.length)
	if count < 1 ||
	   count > common.VIDEO_FRAME_FRAGMENTS_MAX ||
	   index >= count ||
	   length < 1 ||
	   length > common.VIDEO_FRAGMENT_PAYLOAD_MAX ||
	   (index < count - 1 && length != common.VIDEO_FRAGMENT_PAYLOAD_MAX) {
		assembler.stats.mismatched += 1
		return .Mismatched
	}
	slot: ^VideoAssemblySlot
	for &candidate in assembler.slots {
		if candidate.used && candidate.frameNumber == frameNumber {
			slot = &candidate
			break
		}
	}
	if slot == nil {
		freeSlot: ^VideoAssemblySlot
		oldest: ^VideoAssemblySlot
		for &candidate in assembler.slots {
			if !candidate.used {
				if freeSlot == nil {
					freeSlot = &candidate
				}
			} else if oldest == nil || candidate.frameNumber < oldest.frameNumber {
				oldest = &candidate
			}
		}
		if freeSlot == nil {
			if frameNumber < oldest.frameNumber {
				// Older than every frame in progress: resolving it now would go backwards.
				assembler.stats.late += 1
				return .Late
			}
			VideoReassembler_giveUp(assembler, oldest, out)
			freeSlot = oldest
		}
		slot = freeSlot
		needed := count * common.VIDEO_FRAGMENT_PAYLOAD_MAX
		if len(slot.buffer) < needed {
			if slot.buffer != nil {
				delete(slot.buffer, assembler.allocator)
			}
			slot.buffer = make([]u8, needed, assembler.allocator)
		}
		slot.used = true
		slot.frameNumber = frameNumber
		slot.flags = fragment.flags
		slot.layer = fragment.layer
		slot.codec = fragment.codec
		slot.timestamp = fragment.timestamp
		slot.fragmentCount = fragment.fragmentCount
		slot.received = 0
		slot.lastLength = -1
		slot.bitmap = {}
		slot.firstAtMS = nowMS
	}
	if slot.fragmentCount != fragment.fragmentCount ||
	   slot.flags != fragment.flags ||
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
		return .Duplicate
	}
	slot.bitmap[word] |= bit
	offset := index * common.VIDEO_FRAGMENT_PAYLOAD_MAX
	copy(slot.buffer[offset:offset + length], fragment.payload[:length])
	if index == count - 1 {
		slot.lastLength = length
	}
	slot.received += 1
	if int(slot.received) < count {
		return .Accepted
	}
	VideoReassembler_giveUpOlder(assembler, frameNumber, out)
	total := (count - 1) * common.VIDEO_FRAGMENT_PAYLOAD_MAX + slot.lastLength
	out.complete = true
	out.frame = VideoAssembledFrame {
		frameNumber = frameNumber,
		flags       = slot.flags,
		layer       = slot.layer,
		codec       = slot.codec,
		timestamp   = slot.timestamp,
		data        = slot.buffer[:total],
	}
	slot.used = false
	assembler.hasDone = true
	if frameNumber > assembler.doneUpTo {
		assembler.doneUpTo = frameNumber
	}
	assembler.stats.framesComplete += 1
	return .Completed
}

// Gives up every frame still incomplete VIDEO_REASSEMBLY_TIMEOUT_MS after its first fragment.
VideoReassembler_expire :: proc(
	assembler: ^VideoReassembler,
	nowMS: i64,
	out: ^VideoReassemblyOutput,
) {
	out^ = {}
	for {
		oldest: ^VideoAssemblySlot
		for &slot in assembler.slots {
			if slot.used &&
			   nowMS - slot.firstAtMS >= VIDEO_REASSEMBLY_TIMEOUT_MS &&
			   (oldest == nil || slot.frameNumber < oldest.frameNumber) {
				oldest = &slot
			}
		}
		if oldest == nil {
			return
		}
		// Frames in progress older than the expired one go with it, so frames resolve in order.
		VideoReassembler_giveUpOlder(assembler, oldest.frameNumber, out)
		VideoReassembler_giveUp(assembler, oldest, out)
	}
}

// ── Loss and decodability (pure) ──────────────────────────────────

// The temporal layer of the frame offset frames after a keyframe, in the period the wrapper
// encodes for a stream of layers temporal layers (client/vpx/native layerForFrame: 0, 2, 1, 2
// for three, 0, 1 for two, all 0 for one).
videoTemporalLayer :: proc(offset: i64, layers: int) -> int {
	switch layers {
	case 1:
		return 0
	case 2:
		return int(offset % 2)
	}
	switch offset % 4 {
	case 0:
		return 0
	case 2:
		return 1
	}
	return 2
}

// The frames of layer (below layers) are those whose offset % spacing is remainder.
@(private = "file")
videoLayerSpacing :: proc(layer, layers: int) -> (spacing: i64, remainder: i64) {
	switch layers {
	case 1:
		return 1, 0
	case 2:
		return 2, i64(layer)
	}
	switch layer {
	case 0:
		return 4, 0
	case 1:
		return 4, 2
	}
	return 2, 1
}

@(private = "file")
videoFloorDiv :: proc(a, b: i64) -> i64 {
	quotient := a / b
	if (a % b != 0) && ((a < 0) != (b < 0)) {
		quotient -= 1
	}
	return quotient
}

// How many frames of layer lie strictly between after and before (frame numbers), for a pattern
// of layers that started at the keyframe base. after >= base.
videoLayerFramesBetween :: proc(after, before, base: u32, layer, layers: int) -> int {
	if before <= after + 1 {
		return 0
	}
	spacing, remainder := videoLayerSpacing(layer, layers)
	first := i64(after) + 1 - i64(base)
	last := i64(before) - 1 - i64(base)
	first = max(first, 1)
	if last < first {
		return 0
	}
	count :=
		videoFloorDiv(last - remainder, spacing) - videoFloorDiv(first - 1 - remainder, spacing)
	return int(max(count, 0))
}

// The newest frame number of layer before before, for a pattern of layers that started at base,
// or ok false when there is none after base.
videoLayerLastBefore :: proc(
	before, base: u32,
	layer, layers: int,
) -> (
	frameNumber: u32,
	ok: bool,
) {
	if before <= base + 1 {
		return 0, false
	}
	spacing, remainder := videoLayerSpacing(layer, layers)
	offset := i64(before) - 1 - i64(base)
	offset -= ((offset - remainder) % spacing + spacing) % spacing
	if offset < 1 {
		return 0, false
	}
	return u32(i64(base) + offset), true
}

VideoTrackDecision :: enum u8 {
	Decode,
	// A frame given up incomplete: lost.
	Dropped,
	// Complete, but it follows a lost base-layer frame (or the stream's start): not decodable
	// until a keyframe.
	WaitingKeyframe,
	// Complete, but it references a lost higher-layer frame.
	Broken,
	// A frame already counted as lost (it arrived after a newer one).
	Late,
}

VideoFrameTracker :: struct {
	// The stream's temporal layers, 1..VIDEO_TRACKED_LAYERS.
	layers:       int,
	patternKnown: bool,
	patternBase:  u32,
	// Frames of each layer up to checked are accounted for (seen or counted lost).
	hasChecked:   [VIDEO_TRACKED_LAYERS]bool,
	checked:      [VIDEO_TRACKED_LAYERS]u32,
	// The newest frame of each layer that arrived.
	hasReal:      [VIDEO_TRACKED_LAYERS]bool,
	lastReal:     [VIDEO_TRACKED_LAYERS]u32,
	needKeyframe: bool,
	// -1: nothing broken; else frames above this layer are skipped until one at or below it.
	brokenLayer:  int,
	// Frames counted lost since the last VideoFrameTracker_takeLost.
	lost:         int,
	complete:     int,
}

VideoFrameTracker_init :: proc(tracker: ^VideoFrameTracker, layers: int) {
	tracker^ = {}
	tracker.layers = clamp(layers, 1, VIDEO_TRACKED_LAYERS)
	tracker.needKeyframe = true
	tracker.brokenLayer = -1
}

@(private = "file")
VideoFrameTracker_markLost :: proc(tracker: ^VideoFrameTracker, layer: int, count: int) {
	if count <= 0 {
		return
	}
	tracker.lost += count
	switch layer {
	case 0:
		tracker.needKeyframe = true
	case 1:
		tracker.brokenLayer = tracker.brokenLayer < 0 ? 1 : min(tracker.brokenLayer, 1)
	}
}

// Whether a layer above the base still reaches this viewer: its newest frame is within two of
// its periods, so a layer the relay stopped forwarding stops counting as lost at once.
@(private = "file")
VideoFrameTracker_layerActive :: proc(
	tracker: ^VideoFrameTracker,
	layer: int,
	frameNumber: u32,
) -> bool {
	if layer == 0 {
		return true
	}
	if !tracker.hasReal[layer] {
		return false
	}
	spacing, _ := videoLayerSpacing(layer, tracker.layers)
	return i64(frameNumber) - i64(tracker.lastReal[layer]) <= 2 * spacing
}

// Accounts one resolved frame and decides what to do with it.
VideoFrameTracker_resolve :: proc(
	tracker: ^VideoFrameTracker,
	frame: VideoResolvedFrame,
) -> VideoTrackDecision {
	n := frame.frameNumber
	layer := int(common.videoLayerTemporalID(frame.layer))
	if layer >= VIDEO_TRACKED_LAYERS {
		layer = VIDEO_TRACKED_LAYERS - 1
	}
	isKeyframe := frame.flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0
	if isKeyframe {
		if tracker.patternKnown && tracker.hasChecked[0] && n > tracker.checked[0] {
			// Base frames of the old pattern that never came; the keyframe repairs them.
			tracker.lost += videoLayerFramesBetween(
				tracker.checked[0],
				n,
				tracker.patternBase,
				0,
				tracker.layers,
			)
		}
		tracker.patternKnown = true
		tracker.patternBase = n
		for l in 0 ..< VIDEO_TRACKED_LAYERS {
			tracker.hasChecked[l] = true
			tracker.checked[l] = n
		}
		tracker.hasReal[0] = true
		tracker.lastReal[0] = n
	} else if tracker.patternKnown {
		if videoTemporalLayer(i64(n) - i64(tracker.patternBase), tracker.layers) != layer {
			// The layer is not the one this number has since the last keyframe: a keyframe was
			// missed, so nothing decodes until the next.
			tracker.patternKnown = false
			tracker.needKeyframe = true
			tracker.lost += 1
		} else if tracker.hasChecked[layer] && n <= tracker.checked[layer] {
			return .Late
		} else {
			for l in 0 ..< tracker.layers {
				last, hasLast := videoLayerLastBefore(n, tracker.patternBase, l, tracker.layers)
				if !hasLast || (tracker.hasChecked[l] && last <= tracker.checked[l]) {
					continue
				}
				if l == layer || VideoFrameTracker_layerActive(tracker, l, n) {
					from := tracker.hasChecked[l] ? tracker.checked[l] : tracker.patternBase
					VideoFrameTracker_markLost(
						tracker,
						l,
						videoLayerFramesBetween(from, n, tracker.patternBase, l, tracker.layers),
					)
				}
				tracker.hasChecked[l] = true
				tracker.checked[l] = last
			}
			tracker.hasChecked[layer] = true
			tracker.checked[layer] = n
			tracker.hasReal[layer] = true
			tracker.lastReal[layer] = n
		}
	}
	if !frame.complete {
		VideoFrameTracker_markLost(tracker, layer, 1)
		return .Dropped
	}
	tracker.complete += 1
	if isKeyframe {
		tracker.needKeyframe = false
		tracker.brokenLayer = -1
		return .Decode
	}
	if tracker.needKeyframe {
		return .WaitingKeyframe
	}
	if tracker.brokenLayer >= 0 {
		if layer > tracker.brokenLayer {
			return .Broken
		}
		tracker.brokenLayer = -1
	}
	return .Decode
}

// A frame that resolved complete could not be used (it did not open or decode): the stream
// needs a keyframe if it was a base frame, or its dependants are broken.
VideoFrameTracker_frameUnusable :: proc(tracker: ^VideoFrameTracker, layer: u8) {
	temporal := int(common.videoLayerTemporalID(layer))
	switch temporal {
	case 0:
		tracker.needKeyframe = true
	case 1:
		tracker.brokenLayer = tracker.brokenLayer < 0 ? 1 : min(tracker.brokenLayer, 1)
	}
}

// The frames counted complete and lost since the last call, for the receiver report.
VideoFrameTracker_take :: proc(tracker: ^VideoFrameTracker) -> (complete, lost: int) {
	complete, lost = tracker.complete, tracker.lost
	tracker.complete = 0
	tracker.lost = 0
	return
}

// ── Streams (UI thread → receive thread) ──────────────────────────

// One stream the server listed for the room, as the receive thread needs it.
VideoReceiveStreamConfig :: struct {
	userID:          int,
	kind:            common.VideoStreamKind,
	streamSessionID: common.VideoStreamSessionID,
	codec:           common.VideoCodec,
	temporalLayers:  int,
}

VideoSinkConfig :: struct {
	userID:     int,
	kind:       common.VideoStreamKind,
	mode:       VideoSinkMode,
	path:       [VIDEO_SINK_PATH_MAX]u8,
	pathLength: int,
	// Counts VideoReceiver_setSink calls: a new one starts a synthetic sink's latency over.
	generation: u64,
}

// What one received stream did, published by the receive thread for the UI and the harness.
VideoReceiveStreamStats :: struct {
	userID:             int,
	kind:               common.VideoStreamKind,
	streamSessionID:    common.VideoStreamSessionID,
	fragments:          u64,
	bytes:              u64,
	duplicates:         u64,
	late:               u64,
	mismatched:         u64,
	framesComplete:     u64,
	framesIncomplete:   u64,
	// Frames lost: never arrived (of the layers received) or given up incomplete.
	framesLost:         u64,
	keyframes:          u64,
	framesDecoded:      u64,
	framesSkipped:      u64, // complete, but not decodable (waiting for a keyframe, broken)
	decodeErrors:       u64, // Error or Corrupted outcomes
	tooLarge:           u64,
	openFailures:       u64, // sealed frames that did not open
	notSealed:          u64, // an encrypted room's frame without the seal, or a seal elsewhere
	noKey:              u64, // sealed frames whose sender's voice key is not held
	keyframeRequests:   u64,
	// The highest temporal layer received in the last report interval (-1: none).
	layer:              int,
	// Receive rate over the last report interval, kbit/s of fragment payload.
	kbps:               int,
	width:              int,
	height:             int,
	waitingForKeyframe: bool,
	waitingForKey:      bool,
	decoderUnavailable: bool,
	// Pattern sinks: the frame numbers read back.
	patternFirst:       i64,
	patternLast:        i64,
	patternCount:       u64,
	patternGaps:        u64, // jumps over at least one number
	patternMissing:     u64, // numbers jumped over
	patternOutOfOrder:  u64,
	patternUnreadable:  u64,
	sinkErrors:         u64,
	// Synthetic sinks: capture-to-decode latency since the sink was set (microseconds).
	latencyCount:       u64,
	latencyMeanUS:      u32,
	latencyP50US:       u32,
	latencyP95US:       u32,
	latencyMaxUS:       u32,
	// The decoder's time (wall clock of the decode calls, libvpx's threads included).
	decodeTotalUS:      u64,
	decodeMaxUS:        u64,
}

// The receive thread's own state of one stream.
@(private = "file")
VideoReceiveStream :: struct {
	active:          bool,
	config:          VideoReceiveStreamConfig,
	key:             VideoStreamKey,
	assembler:       VideoReassembler,
	tracker:         VideoFrameTracker,
	decoder:         VideoDecoderStage,
	decoderOpen:     bool,
	derived:         VideoDerivedKeys,
	// Keyframe requests: a resolved frame left the stream needing a keyframe (not merely the
	// start, whose first frame the relay makes a keyframe); when the last went out; held while a
	// picture is too large.
	requestNeeded:   bool,
	requestedAtMS:   i64,
	tooLargeHold:    bool,
	// The key table version when the voice key was found missing.
	noKeyVersion:    u64,
	// The report window.
	windowBytes:     u64,
	windowMaxLayer:  int,
	lastFragmentMS:  i64,
	sink:            VideoSinkConfig,
	sinkFile:        ^os.File,
	latency:         ^VideoLatencyHistogram,
	// latency.count when the published percentiles were last worked out.
	latencyPublished: u64,
	stats:           VideoReceiveStreamStats,
	receiver:        ^VideoReceiver,
}

// The receive half of one video session. Allocated inside the VideoSession; must not move.
VideoReceiver :: struct {
	session:        ^VideoSession,
	ring:           VideoInboundRing,
	thread:         ^thread.Thread,
	stopping:       bool,
	// Written by the UI thread under controlMutex; the receive thread copies on a new version.
	controlMutex:   sync.Mutex,
	controlVersion: u64,
	streamConfigs:  [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStreamConfig,
	streamCount:    int,
	sinks:          [VIDEO_RECEIVE_STREAMS_MAX]VideoSinkConfig,
	sinkCount:      int,
	sinkGeneration: u64,
	// Receive thread only.
	appliedVersion: u64,
	streams:        [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStream,
	current:        VideoInboundFragment,
	openBuffer:     []u8,
	requestTimes:   [common.VIDEO_KEYFRAME_REQUESTS_PER_SECOND]i64,
	requestNext:    int,
	reportAtMS:     i64,
	lastReportMS:   i64,
	reportsSent:    u64,
	// Fragments for no listed stream.
	unknownStream:  u64,
	// Published under statsMutex.
	statsMutex:     sync.Mutex,
	published:      [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStreamStats,
	publishedCount: int,
	publishedReports: u64,
	publishedUnknown: u64,
	allocator:      runtime.Allocator,
}

videoMonotonicMS :: proc() -> i64 {
	return time.tick_now()._nsec / 1_000_000
}

// The UI thread's stream list (ServerVideoStreams minus this account's own). Streams that are
// not in it any more are closed by the receive thread; a stream whose streamSessionId changed
// starts over.
VideoReceiver_setStreams :: proc(receiver: ^VideoReceiver, streams: []VideoReceiveStreamConfig) {
	sync.mutex_lock(&receiver.controlMutex)
	receiver.streamCount = min(len(streams), VIDEO_RECEIVE_STREAMS_MAX)
	copy(receiver.streamConfigs[:], streams[:receiver.streamCount])
	receiver.controlVersion += 1
	sync.mutex_unlock(&receiver.controlMutex)
	VideoInboundRing_wake(&receiver.ring)
}

// Sets what the sink of userID's stream of kind does (before or while it runs). path is copied.
VideoReceiver_setSink :: proc(
	receiver: ^VideoReceiver,
	userID: int,
	kind: common.VideoStreamKind,
	mode: VideoSinkMode,
	path: string,
) -> bool {
	if len(path) > VIDEO_SINK_PATH_MAX {
		return false
	}
	sync.mutex_lock(&receiver.controlMutex)
	defer sync.mutex_unlock(&receiver.controlMutex)
	index := -1
	for sink, at in receiver.sinks[:receiver.sinkCount] {
		if sink.userID == userID && sink.kind == kind {
			index = at
		}
	}
	if index < 0 {
		if receiver.sinkCount == VIDEO_RECEIVE_STREAMS_MAX {
			return false
		}
		index = receiver.sinkCount
		receiver.sinkCount += 1
	}
	sink := &receiver.sinks[index]
	receiver.sinkGeneration += 1
	sink^ = {userID = userID, kind = kind, mode = mode, generation = receiver.sinkGeneration}
	sink.pathLength = copy(sink.path[:], path)
	receiver.controlVersion += 1
	return true
}

// Copies the published per-stream statistics into out; returns how many.
VideoReceiver_snapshot :: proc(
	receiver: ^VideoReceiver,
	out: []VideoReceiveStreamStats,
) -> (
	count: int,
	reportsSent: u64,
	unknownStream: u64,
) {
	sync.mutex_lock(&receiver.statsMutex)
	defer sync.mutex_unlock(&receiver.statsMutex)
	count = min(len(out), receiver.publishedCount)
	copy(out, receiver.published[:count])
	return count, receiver.publishedReports, receiver.publishedUnknown
}

VideoReceiver_pushFragment :: proc(
	receiver: ^VideoReceiver,
	fragment: ^common.ServerVideoFragment,
) {
	VideoInboundRing_push(&receiver.ring, fragment)
}

VideoReceiver_overflow :: proc(receiver: ^VideoReceiver) -> u64 {
	sync.mutex_lock(&receiver.ring.mutex)
	defer sync.mutex_unlock(&receiver.ring.mutex)
	return receiver.ring.overflow
}

// ── Receive thread ────────────────────────────────────────────────

@(private = "file")
VideoReceiveStream_closeSink :: proc(stream: ^VideoReceiveStream) {
	if stream.sinkFile != nil {
		_ = os.close(stream.sinkFile)
		stream.sinkFile = nil
	}
	if stream.latency != nil {
		free(stream.latency, stream.receiver.allocator)
		stream.latency = nil
	}
	stream.latencyPublished = 0
	stream.stats.latencyCount = 0
	stream.stats.latencyMeanUS = 0
	stream.stats.latencyP50US = 0
	stream.stats.latencyP95US = 0
	stream.stats.latencyMaxUS = 0
}

@(private = "file")
VideoReceiveStream_close :: proc(stream: ^VideoReceiveStream) {
	if stream.decoderOpen {
		VideoDecoderStage_close(&stream.decoder)
		stream.decoderOpen = false
	}
	VideoReassembler_destroy(&stream.assembler)
	VideoDerivedKeys_wipe(&stream.derived)
	VideoReceiveStream_closeSink(stream)
	stream^ = {}
}

@(private = "file")
VideoReceiveStream_open :: proc(
	receiver: ^VideoReceiver,
	stream: ^VideoReceiveStream,
	config: VideoReceiveStreamConfig,
) {
	stream^ = {}
	stream.active = true
	stream.receiver = receiver
	stream.config = config
	stream.key = VideoStreamKey {
		serverID = receiver.session.serverID,
		roomID   = receiver.session.roomID,
		userID   = config.userID,
		kind     = config.kind,
	}
	VideoReassembler_init(&stream.assembler, receiver.allocator)
	VideoFrameTracker_init(&stream.tracker, config.temporalLayers)
	stream.windowMaxLayer = -1
	stream.stats.userID = config.userID
	stream.stats.kind = config.kind
	stream.stats.streamSessionID = config.streamSessionID
	stream.stats.layer = -1
	stream.stats.patternFirst = -1
	stream.stats.patternLast = -1
	stream.stats.waitingForKeyframe = true
}

@(private = "file")
VideoReceiver_findStream :: proc(
	receiver: ^VideoReceiver,
	userID: int,
	kind: common.VideoStreamKind,
) -> ^VideoReceiveStream {
	for &stream in receiver.streams {
		if stream.active && stream.config.userID == userID && stream.config.kind == kind {
			return &stream
		}
	}
	return nil
}

// Takes the UI thread's stream list and sinks when they changed.
@(private = "file")
VideoReceiver_applyControl :: proc(receiver: ^VideoReceiver) {
	if sync.atomic_load(&receiver.controlVersion) == receiver.appliedVersion {
		return
	}
	configs: [VIDEO_RECEIVE_STREAMS_MAX]VideoReceiveStreamConfig
	sinks: [VIDEO_RECEIVE_STREAMS_MAX]VideoSinkConfig
	sync.mutex_lock(&receiver.controlMutex)
	configCount := receiver.streamCount
	copy(configs[:], receiver.streamConfigs[:configCount])
	sinkCount := receiver.sinkCount
	copy(sinks[:], receiver.sinks[:sinkCount])
	receiver.appliedVersion = receiver.controlVersion
	sync.mutex_unlock(&receiver.controlMutex)

	// Close streams that left the list or started a new run.
	for &stream in receiver.streams {
		if !stream.active {
			continue
		}
		keep := false
		for config in configs[:configCount] {
			if config.userID == stream.config.userID &&
			   config.kind == stream.config.kind &&
			   config.streamSessionID == stream.config.streamSessionID &&
			   config.codec == stream.config.codec &&
			   config.temporalLayers == stream.config.temporalLayers {
				keep = true
				break
			}
		}
		if !keep {
			VideoReceiveStream_close(&stream)
		}
	}
	for config in configs[:configCount] {
		if VideoReceiver_findStream(receiver, config.userID, config.kind) != nil {
			continue
		}
		for &stream in receiver.streams {
			if !stream.active {
				VideoReceiveStream_open(receiver, &stream, config)
				break
			}
		}
	}
	for &stream in receiver.streams {
		if !stream.active {
			continue
		}
		next := VideoSinkConfig {
			userID = stream.config.userID,
			kind   = stream.config.kind,
			mode   = .Count,
		}
		for sink in sinks[:sinkCount] {
			if sink.userID == stream.config.userID && sink.kind == stream.config.kind {
				next = sink
			}
		}
		nextPath := string(next.path[:next.pathLength])
		if next.mode != stream.sink.mode ||
		   nextPath != string(stream.sink.path[:stream.sink.pathLength]) ||
		   (next.mode == .Synthetic && next.generation != stream.sink.generation) {
			VideoReceiveStream_closeSink(&stream)
		}
		stream.sink = next
	}
}

// Sends a control request through the session's transport, under the worker lock, while the
// binding is still this session's. Receive thread and UI thread.
@(private = "file")
VideoReceiver_sendControl :: proc(receiver: ^VideoReceiver, request: VideoControlRequest) -> bool {
	return VideoSession_sendControl(receiver.session, request)
}

// Whether the session-wide keyframe request budget allows one more now (and takes it).
@(private = "file")
VideoReceiver_takeRequestToken :: proc(receiver: ^VideoReceiver, nowMS: i64) -> bool {
	oldest := receiver.requestTimes[receiver.requestNext]
	if oldest != 0 && nowMS - oldest < 1000 {
		return false
	}
	receiver.requestTimes[receiver.requestNext] = max(nowMS, 1)
	receiver.requestNext = (receiver.requestNext + 1) % len(receiver.requestTimes)
	return true
}

@(private = "file")
VideoReceiver_maybeRequestKeyframe :: proc(
	receiver: ^VideoReceiver,
	stream: ^VideoReceiveStream,
	nowMS: i64,
) {
	if !stream.tracker.needKeyframe {
		stream.requestNeeded = false
		return
	}
	// Without the video library nothing decodes, whatever the sender sends.
	if !stream.requestNeeded || stream.tooLargeHold || stream.stats.decoderUnavailable {
		return
	}
	if stream.stats.waitingForKey &&
	   VideoKeyTable_version(&receiver.session.keys) == stream.noKeyVersion {
		return
	}
	// Only while the stream reaches this viewer: a paused or unwatched one sends nothing.
	if stream.lastFragmentMS == 0 || nowMS - stream.lastFragmentMS > 2 * VIDEO_KEYFRAME_RETRY_MS {
		return
	}
	if stream.requestedAtMS != 0 && nowMS - stream.requestedAtMS < VIDEO_KEYFRAME_RETRY_MS {
		return
	}
	if !VideoReceiver_takeRequestToken(receiver, nowMS) {
		return
	}
	stream.requestedAtMS = nowMS
	if VideoReceiver_sendControl(
		receiver,
		VideoControlRequest {
			kind = .KeyframeRequest,
			roomID = receiver.session.roomID,
			userID = stream.config.userID,
			streamKind = stream.config.kind,
		},
	) {
		stream.stats.keyframeRequests += 1
	}
}

@(private = "file")
videoReceivePicture :: proc(userdata: rawptr, key: VideoStreamKey, picture: ^VideoPicture) {
	stream := (^VideoReceiveStream)(userdata)
	switch stream.sink.mode {
	case .Count:
	case .Pattern, .Synthetic:
		number: u32
		ok: bool
		if stream.sink.mode == .Pattern {
			number, ok = videoPatternReadPicture(picture)
		} else {
			captureUS: u32
			number, captureUS, ok = videoSyntheticReadPicture(picture)
			if ok {
				videoReceiveAddLatency(stream, videoSyntheticClockUS() - captureUS)
			}
		}
		if !ok {
			stream.stats.patternUnreadable += 1
			return
		}
		value := i64(number)
		stream.stats.patternCount += 1
		if stream.stats.patternFirst < 0 {
			stream.stats.patternFirst = value
		} else if value <= stream.stats.patternLast {
			stream.stats.patternOutOfOrder += 1
			return
		} else if value > stream.stats.patternLast + 1 {
			stream.stats.patternGaps += 1
			stream.stats.patternMissing += u64(value - stream.stats.patternLast - 1)
		}
		stream.stats.patternLast = value
	case .File:
		if stream.sinkFile == nil {
			path := string(stream.sink.path[:stream.sink.pathLength])
			file, err := os.create(path)
			if err != nil {
				stream.stats.sinkErrors += 1
				return
			}
			stream.sinkFile = file
		}
		size := videoI420Size(picture.width, picture.height)
		if _, err := os.write(stream.sinkFile, picture.buffer[:size]); err != nil {
			stream.stats.sinkErrors += 1
		}
	}
}

@(private = "file")
videoReceiveAddLatency :: proc(stream: ^VideoReceiveStream, latencyUS: u32) {
	if latencyUS > VIDEO_LATENCY_MAX_US {
		return
	}
	if stream.latency == nil {
		stream.latency = new(VideoLatencyHistogram, stream.receiver.allocator)
		if stream.latency == nil {
			stream.stats.sinkErrors += 1
			return
		}
	}
	VideoLatencyHistogram_add(stream.latency, latencyUS)
}

// Opens a sealed frame in place of decoding it raw. Returns the encoded frame (a slice of the
// receiver's open buffer) or nil.
@(private = "file")
VideoReceiver_openFrame :: proc(
	receiver: ^VideoReceiver,
	stream: ^VideoReceiveStream,
	frame: ^VideoAssembledFrame,
) -> []u8 {
	encryption := &receiver.session.encryption
	if frame.flags & common.VIDEO_FRAGMENT_FLAG_SEALED == 0 {
		stream.stats.notSealed += 1
		return nil
	}
	_, keyID, headerOK := common.peekVideoFrameHeader(frame.data)
	if !headerOK {
		stream.stats.openFailures += 1
		return nil
	}
	speakerKeys, version := VideoKeyTable_copySpeakerKeys(
		&receiver.session.keys,
		u32(stream.config.userID),
	)
	defer crypto.zero_explicit(&speakerKeys, size_of(speakerKeys))
	voiceKey := videoSpeakerKeyForKeyID(&speakerKeys, keyID)
	if voiceKey == nil {
		stream.stats.noKey += 1
		stream.stats.waitingForKey = true
		stream.noKeyVersion = version
		return nil
	}
	stream.stats.waitingForKey = false
	derived := VideoDerivedKeys_get(
		&stream.derived,
		voiceKey,
		stream.config.streamSessionID,
		stream.config.kind,
	)
	fields := common.VideoFrameAADFields {
		serverIdentityPublicKey = encryption.serverIdentityPublicKey,
		roomID                  = receiver.session.roomID,
		senderUserID            = stream.config.userID,
		epoch                   = voiceKey.epoch,
		voiceSessionID          = voiceKey.voiceSessionID,
		generation              = voiceKey.generation,
		streamSessionID         = stream.config.streamSessionID,
		kind                    = stream.config.kind,
		codec                   = frame.codec,
		frameNumber             = frame.frameNumber,
		timestamp               = frame.timestamp,
		flags                   = frame.flags,
		layer                   = frame.layer,
	}
	if len(receiver.openBuffer) < len(frame.data) {
		if receiver.openBuffer != nil {
			delete(receiver.openBuffer, receiver.allocator)
		}
		receiver.openBuffer = make([]u8, common.VIDEO_FRAME_MAX_BYTES, receiver.allocator)
	}
	opened, result := common.openVideoFrame(&derived.key, fields, frame.data, receiver.openBuffer)
	if result != .Ok {
		stream.stats.openFailures += 1
		return nil
	}
	return opened
}

// Decodes or skips one frame the tracker accepted.
@(private = "file")
VideoReceiver_useFrame :: proc(
	receiver: ^VideoReceiver,
	stream: ^VideoReceiveStream,
	frame: ^VideoAssembledFrame,
) {
	data := frame.data
	if receiver.session.encryption.enabled {
		data = VideoReceiver_openFrame(receiver, stream, frame)
		if data == nil {
			VideoFrameTracker_frameUnusable(&stream.tracker, frame.layer)
			return
		}
	} else if frame.flags & common.VIDEO_FRAGMENT_FLAG_SEALED != 0 {
		// A seal in a plaintext room: nothing could open it, and nothing may be shown of it.
		stream.stats.notSealed += 1
		VideoFrameTracker_frameUnusable(&stream.tracker, frame.layer)
		return
	}
	if !stream.decoderOpen {
		if stream.stats.decoderUnavailable {
			return
		}
		store := receiver.session.store
		if !VideoDecoderStage_open(&stream.decoder, stream.key, store, 0, receiver.allocator) {
			stream.stats.decoderUnavailable = true
			VideoFrameTracker_frameUnusable(&stream.tracker, frame.layer)
			return
		}
		stream.decoderOpen = true
		stream.decoder.onPicture = videoReceivePicture
		stream.decoder.onPictureUserdata = stream
	}
	switch VideoDecoderStage_decode(
		&stream.decoder,
		data,
		u64(frame.frameNumber),
		i64(frame.timestamp),
	) {
	case .Picture:
		stream.stats.framesDecoded += 1
		stream.stats.width = stream.decoder.stats.width
		stream.stats.height = stream.decoder.stats.height
		stream.tooLargeHold = false
	case .NoPicture:
	case .Corrupted, .Error:
		stream.stats.decodeErrors += 1
		stream.tracker.needKeyframe = true
	case .TooLarge:
		// A keyframe would be as large: the stream waits for the sender to send a smaller one.
		stream.stats.tooLarge += 1
		stream.tracker.needKeyframe = true
		stream.tooLargeHold = true
	}
}

@(private = "file")
VideoReceiver_resolve :: proc(
	receiver: ^VideoReceiver,
	stream: ^VideoReceiveStream,
	resolved: VideoResolvedFrame,
	frame: ^VideoAssembledFrame,
	nowMS: i64,
) {
	decision := VideoFrameTracker_resolve(&stream.tracker, resolved)
	if resolved.flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0 && resolved.complete {
		stream.stats.keyframes += 1
	}
	switch decision {
	case .Decode:
		VideoReceiver_useFrame(receiver, stream, frame)
	case .WaitingKeyframe, .Broken:
		stream.stats.framesSkipped += 1
	case .Dropped, .Late:
	}
	stream.stats.waitingForKeyframe = stream.tracker.needKeyframe
	if stream.tracker.needKeyframe {
		stream.requestNeeded = true
	}
	VideoReceiver_maybeRequestKeyframe(receiver, stream, nowMS)
}

@(private = "file")
VideoReceiver_handleOutput :: proc(
	receiver: ^VideoReceiver,
	stream: ^VideoReceiveStream,
	out: ^VideoReassemblyOutput,
	nowMS: i64,
) {
	for index in 0 ..< out.droppedCount {
		VideoReceiver_resolve(receiver, stream, out.dropped[index], nil, nowMS)
	}
	if out.complete {
		VideoReceiver_resolve(
			receiver,
			stream,
			VideoResolvedFrame {
				frameNumber = out.frame.frameNumber,
				flags = out.frame.flags,
				layer = out.frame.layer,
				complete = true,
			},
			&out.frame,
			nowMS,
		)
	}
}

@(private = "file")
VideoReceiver_handleFragment :: proc(receiver: ^VideoReceiver, nowMS: i64) {
	fragment := &receiver.current
	stream := VideoReceiver_findStream(receiver, int(fragment.senderUserID), fragment.kind)
	if stream == nil || fragment.codec != stream.config.codec {
		receiver.unknownStream += 1
		return
	}
	stream.stats.fragments += 1
	stream.stats.bytes += u64(fragment.length)
	stream.windowBytes += u64(fragment.length)
	stream.lastFragmentMS = nowMS
	stream.windowMaxLayer = max(
		stream.windowMaxLayer,
		int(common.videoLayerTemporalID(fragment.layer)),
	)
	out: VideoReassemblyOutput
	_ = VideoReassembler_add(&stream.assembler, fragment, nowMS, &out)
	VideoReceiver_handleOutput(receiver, stream, &out, nowMS)
}

@(private = "file")
VideoReceiver_tick :: proc(receiver: ^VideoReceiver, nowMS: i64) {
	for &stream in receiver.streams {
		if !stream.active {
			continue
		}
		out: VideoReassemblyOutput
		VideoReassembler_expire(&stream.assembler, nowMS, &out)
		VideoReceiver_handleOutput(receiver, &stream, &out, nowMS)
		VideoReceiver_maybeRequestKeyframe(receiver, &stream, nowMS)
	}
	if receiver.reportAtMS == 0 {
		receiver.reportAtMS = nowMS + VIDEO_RECEIVER_REPORT_INTERVAL_MS
		receiver.lastReportMS = nowMS
	}
	if nowMS >= receiver.reportAtMS {
		VideoReceiver_report(receiver, nowMS)
		receiver.reportAtMS = nowMS + VIDEO_RECEIVER_REPORT_INTERVAL_MS
	}
	VideoReceiver_publish(receiver)
}

// Writes one receiver report: every stream that sent or lost anything since the last one.
@(private = "file")
VideoReceiver_report :: proc(receiver: ^VideoReceiver, nowMS: i64) {
	intervalMS := int(nowMS - receiver.lastReportMS)
	receiver.lastReportMS = nowMS
	if intervalMS <= 0 {
		return
	}
	entries: [VIDEO_RECEIVE_STREAMS_MAX]common.VideoReceiverReportEntry
	count := 0
	for &stream in receiver.streams {
		if !stream.active {
			continue
		}
		complete, lost := VideoFrameTracker_take(&stream.tracker)
		bytes := stream.windowBytes
		stream.stats.framesLost += u64(lost)
		stream.stats.kbps = int(bytes * 8 / u64(intervalMS))
		stream.stats.layer = stream.windowMaxLayer
		stream.windowBytes = 0
		stream.windowMaxLayer = -1
		if complete + lost == 0 && bytes == 0 {
			continue
		}
		if count < common.VIDEO_RECEIVER_REPORT_ENTRIES_MAX {
			entries[count] = common.VideoReceiverReportEntry {
				userId         = stream.config.userID,
				kind           = stream.config.kind,
				framesComplete = complete,
				framesLost     = lost,
				bytes          = bytes,
				intervalMs     = intervalMS,
			}
			count += 1
		}
	}
	if count == 0 {
		return
	}
	if VideoReceiver_sendControl(
		receiver,
		VideoControlRequest {
			kind = .ReceiverReport,
			roomID = receiver.session.roomID,
			reportEntries = entries[:count],
		},
	) {
		receiver.reportsSent += 1
	}
}

@(private = "file")
VideoReceiver_publish :: proc(receiver: ^VideoReceiver) {
	sync.mutex_lock(&receiver.statsMutex)
	defer sync.mutex_unlock(&receiver.statsMutex)
	count := 0
	for &stream in receiver.streams {
		if !stream.active {
			continue
		}
		stats := stream.stats
		stats.duplicates = stream.assembler.stats.duplicates
		stats.late = stream.assembler.stats.late
		stats.mismatched = stream.assembler.stats.mismatched
		stats.framesComplete = stream.assembler.stats.framesComplete
		stats.framesIncomplete = stream.assembler.stats.framesIncomplete
		stats.framesLost += u64(stream.tracker.lost)
		stats.decodeTotalUS = stream.decoder.stats.decodeTotalUS
		stats.decodeMaxUS = stream.decoder.stats.decodeMaxUS
		histogram := stream.latency
		if histogram != nil && histogram.count != stream.latencyPublished {
			// Worked out once per new sample, not on every pass.
			stream.latencyPublished = histogram.count
			stream.stats.latencyCount = histogram.count
			stream.stats.latencyMeanUS = u32(histogram.totalUS / histogram.count)
			stream.stats.latencyP50US = videoLatencyPercentileUS(histogram, 0.5)
			stream.stats.latencyP95US = videoLatencyPercentileUS(histogram, 0.95)
			stream.stats.latencyMaxUS = histogram.maxUS
			stats.latencyCount = stream.stats.latencyCount
			stats.latencyMeanUS = stream.stats.latencyMeanUS
			stats.latencyP50US = stream.stats.latencyP50US
			stats.latencyP95US = stream.stats.latencyP95US
			stats.latencyMaxUS = stream.stats.latencyMaxUS
		}
		receiver.published[count] = stats
		count += 1
	}
	receiver.publishedCount = count
	receiver.publishedReports = receiver.reportsSent
	receiver.publishedUnknown = receiver.unknownStream
}

@(private = "file")
videoReceiveThread :: proc(data: rawptr) {
	receiver := (^VideoReceiver)(data)
	common.setThreadName("hc-vreceive")
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
	nextTickMS := videoMonotonicMS()
	for !sync.atomic_load(&receiver.stopping) {
		VideoReceiver_applyControl(receiver)
		if VideoInboundRing_pop(&receiver.ring, &receiver.current, VIDEO_RECEIVE_POLL_MS) {
			VideoReceiver_handleFragment(receiver, videoMonotonicMS())
		}
		nowMS := videoMonotonicMS()
		if nowMS >= nextTickMS {
			VideoReceiver_tick(receiver, nowMS)
			free_all(context.temp_allocator)
			nextTickMS = nowMS + VIDEO_RECEIVE_POLL_MS
		}
	}
}

VideoReceiver_start :: proc(receiver: ^VideoReceiver, session: ^VideoSession) -> bool {
	receiver.session = session
	receiver.allocator = session.allocator
	sync.atomic_store(&receiver.stopping, false)
	receiver.thread = thread.create_and_start_with_data(receiver, videoReceiveThread, context)
	return receiver.thread != nil
}

// Joins the thread and closes every stream (their frame store writers too).
VideoReceiver_stop :: proc(receiver: ^VideoReceiver) {
	sync.atomic_store(&receiver.stopping, true)
	VideoInboundRing_wake(&receiver.ring)
	if receiver.thread != nil {
		thread.join(receiver.thread)
		thread.destroy(receiver.thread)
		receiver.thread = nil
	}
	for &stream in receiver.streams {
		if stream.active {
			VideoReceiveStream_close(&stream)
		}
	}
	if receiver.openBuffer != nil {
		crypto.zero_explicit(raw_data(receiver.openBuffer), len(receiver.openBuffer))
		delete(receiver.openBuffer, receiver.allocator)
		receiver.openBuffer = nil
	}
}
