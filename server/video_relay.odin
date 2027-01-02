package server

import "../common"
import "core:sync"

// The video data plane (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md 2.1, 3
// and 5.2). The network thread owns one VideoRelay. It holds each peer's video crypto halves,
// which the router hands over once at auth success (NetworkVideoSessionOpen), and every room's
// video route (NetworkVideoRoute: the voice participants, the active streams and who watches each
// at which layer), which the router replaces whole on every change. Each datagram on ENet channel
// 3 is checked, opened and resealed for each viewer here, so video never enters the IPC queues,
// the router loop or the database.
//
// Per datagram, in design 5.2's order, each failure counted by reason (VideoRelayDropReason):
//   1. the peer is known and in a room with video; its packet and byte buckets (before any AEAD)
//   2. open with the peer's video receive key (1024-entry replay window)
//   3. decode the fragment; the room is the peer's; the stream (peer, kind) is in the route; the
//      codec is the stream's
//   4. sealed rule: in an encrypted room SEALED is set and a first fragment starts with the
//      sealed version byte; in a plaintext room SEALED is clear
//   5. the stream's byte bucket (1.5 x its target)
//   6. ingress loss accounting (gaps in frameNumber and fragmentIndex)
//   7. per viewer: the keyframe gate and the layer filter, decided once per frame, then the
//      ServerVideoFragment sealed with that viewer's video send key; never back to the sender
//   8. a copy into the stream's caches (video_relay_cache.odin), if any viewer got it
//
// The sound of a shared screen (ScreenSound, protocol 61, #226) goes another way after step 4
// (VideoRelay__handleSound). Each frame is one datagram and comes twice, and none refers to
// another: a frame that was seen before ends there, without a drop reason; every other one, also a
// late one, goes to every viewer and into the caches, without gate, layers or decisions.
//
// A NACK (VideoNack, protocol 44, #223) comes on the same channel as a datagram kind of its own:
//   1. the peer, its room and its two buckets as above, then its NACK bucket, before any AEAD
//   2. open with the same key and replay window, decode, the room is the peer's, and the peer is a
//      viewer of the named stream. Whether the stream does not exist or the peer may not see it,
//      the NACK is dropped the same way and nobody is told.
//   3. every fragment it names that the caches still hold, whose frame was forwarded to this
//      viewer at a layer it still receives, and that it was sent again fewer than
//      VIDEO_RELAY_REPEATS_MAX times, goes to this viewer alone: the cached plaintext sealed as
//      a new datagram with the viewer's next sequence number, so a nonce never repeats. The
//      end-to-end seal of an encrypted room is inside that plaintext and untouched. Nothing is
//      decided for sound: that the caches hold the frame is enough.
//
// Repairs never take a viewer or the server over their budgets: each viewer of each stream has a
// byte bucket at the stream's own cap, and the relay one at the admin's maxTotalKbps. Originals
// always pass and are charged to both, below zero if need be; a repair needs the tokens.
//
// Frame decisions: a viewer's forwarding is decided at the first fragment of each frame the
// relay sees and kept for the frame's other fragments (a 64-frame history per viewer), so a frame
// is forwarded whole or not at all, also across route changes: a viewer added in the middle of a
// frame gets nothing of it. A gated viewer (just started, or resumed) is admitted only at a
// KEYFRAME frame, and a viewer moves up a temporal layer only at a LAYER_SYNC frame; moving down
// takes effect at the next frame. Fragments of a frame whose first fragment arrives after a newer
// frame's (reordered across frames) go to nobody.
//
// The relay is a pure state machine: sending and the clock are injected, so tests drive it
// without ENet. Only the network thread touches it, so it has no mutex. Routes allocate when they
// are applied; a datagram costs no allocation (fixed scratch buffers) but for the few with which a
// stream at a high bitrate grows to its size: one more cache, at most VIDEO_RELAY_STREAM_CACHES_MAX
// in all, or a viewer's first repair from one (video_relay_cache.odin). Peers and rooms are
// heap allocated one by one, so a map rehash never copies key material; each peer is wiped
// before it is freed.

// Sends one sealed datagram to peerId, unreliable and unsequenced on the video channel. The
// datagram is a scratch buffer the relay reuses, so the sender must copy it (ENet does). Returns
// false when it could not be queued.
VideoRelaySendProc :: #type proc(userData: rawptr, peerId: u32, datagram: []u8) -> bool

// A monotonic time in nanoseconds; only differences matter.
VideoRelayClockProc :: #type proc(userData: rawptr) -> i64

// Operator caps (HAYCHAT_VIDEO_*, design 4.2), per peer whatever the admin settings say.
VideoRelayConfig :: struct {
	maxPacketsPerSecond: int, // per-peer packet bucket; the burst is one second's worth
	maxKbpsPerSession:   int, // per-peer byte bucket over whole datagrams; one second's burst
}

// Why a datagram was dropped (common.VideoDropReason, because the sender is told: #232). None of
// them disconnects the peer.
VideoRelayDropReason :: common.VideoDropReason

// Why a whole NACK went unanswered. One that fails a check every datagram gets (the peer's
// buckets, the replay window, the tag, the room) is counted in drops like a fragment.
VideoRelayNackDropReason :: enum u8 {
	RateLimited, // over common.VIDEO_NACKS_PER_SECOND; never opened
	Malformed,
	NotWatching, // no such stream, or the peer is not a viewer of it
}

// Why something a NACK asked for was not sent again. The first three count NACK entries (up to
// 64 fragments of one frame each), since what is not cached cannot be counted in fragments.
VideoRelayRepairSkip :: enum u8 {
	NotForwarded, // the viewer never got this frame: gated, above its layer, or too old
	AboveLayer, // the viewer's layer has dropped below the frame's since
	NotCached, // expired, or pushed out by newer fragments
	Repeated, // sent again VIDEO_RELAY_REPEATS_MAX times already
	ViewerBudget, // the viewer's bucket for this stream was empty
	ServerBudget, // the server's bucket (maxTotalKbps) was empty
}

VideoRelayStats :: struct {
	datagramsIn:       u64, // every datagram received on the video channel
	fragmentsAccepted: u64, // fragments that passed every check before the viewers
	datagramsOut:      u64, // sealed datagrams handed to the sender
	bytesOut:          u64, // their bytes
	sendFailures:      u64, // seals or sends that failed for one viewer
	enetDrops:         u64, // of datagramsOut, as in VoiceRelayStats
	gateSkips:         u64, // (viewer, fragment) pairs held back by a keyframe gate
	layerSkips:        u64, // (viewer, fragment) pairs above the viewer's temporal layer
	soundCopies:       u64, // sound frames that were seen before, which the sender sends twice
	drops:             [VideoRelayDropReason]u64,
	// NACKs and repairs (#223). datagramsOut and bytesOut include the repairs.
	nacksIn:           u64, // NACK datagrams from peers in a room, before their checks
	nackDrops:         [VideoRelayNackDropReason]u64,
	fragmentsResent:   u64,
	bytesResent:       u64, // sealed datagram bytes
	repairSkips:       [VideoRelayRepairSkip]u64,
}

// One stream's counters since it entered the route, published to the router through
// videoRelayPublishedStreams[statsSlot] for the allocator (design 4.3 step 2) and the status
// line. generation names the stream the slot holds; a reader ignores a slot whose generation is
// not the one it assigned.
VideoRelayStreamCounters :: struct {
	generation:    u64,
	fragmentsIn:   u64,
	bytesIn:       u64, // payload bytes
	fragmentsLost: u64, // estimated from gaps (design 4.3 step 2)
	fragmentsOut:  u64, // repairs included
	bytesOut:      u64, // sealed datagram bytes to viewers, repairs included
	// What was dropped since the stream entered the route (#232, ServerVideoDrops): its own
	// fragments, and the sender's datagrams dropped before their stream was known.
	streamDrops:   [VideoRelayDropReason]u64,
	sessionDrops:  [VideoRelayDropReason]u64,
}

// The router assigns slots below this; it is also the most streams the server tracks at once
// (above VIDEO_SETTINGS_STREAMS_MAX, the largest per-server limit an admin may set, and as many
// again for the sound of shared screens, which that limit leaves out).
VIDEO_RELAY_STREAM_SLOTS :: 2048
#assert(VIDEO_RELAY_STREAM_SLOTS > 2 * common.VIDEO_SETTINGS_STREAMS_MAX)

// A token bucket refilled continuously at a rate per second, with a burst of one second's worth.
VideoTokenBucket :: struct {
	tokens:      f64,
	lastNanos:   i64,
	initialized: bool,
}

@(private = "file")
VideoTokenBucket__refill :: proc(
	bucket: ^VideoTokenBucket,
	nowNanos: i64,
	ratePerSecond: f64,
) -> (
	rate: f64,
) {
	rate = max(ratePerSecond, 1)
	if !bucket.initialized {
		bucket.initialized = true
		bucket.tokens = rate
		bucket.lastNanos = nowNanos
	}
	elapsed := nowNanos - bucket.lastNanos
	if elapsed > 0 {
		bucket.tokens = min(rate, bucket.tokens + f64(elapsed) * rate / 1e9)
		bucket.lastNanos = nowNanos
	}
	return rate
}

// Takes amount tokens, or none and false when the bucket holds fewer.
VideoTokenBucket_take :: proc(
	bucket: ^VideoTokenBucket,
	nowNanos: i64,
	ratePerSecond: f64,
	amount: f64,
) -> bool {
	VideoTokenBucket__refill(bucket, nowNanos, ratePerSecond)
	if bucket.tokens < amount {
		return false
	}
	bucket.tokens -= amount
	return true
}

// Takes amount tokens whether they are there or not, for traffic that must pass but counts
// against what may share its budget. At most one second's worth is owed.
VideoTokenBucket_charge :: proc(
	bucket: ^VideoTokenBucket,
	nowNanos: i64,
	ratePerSecond: f64,
	amount: f64,
) {
	rate := VideoTokenBucket__refill(bucket, nowNanos, ratePerSecond)
	bucket.tokens = max(bucket.tokens - amount, -rate)
}

// Whether a take of amount would succeed.
VideoTokenBucket_has :: proc(
	bucket: ^VideoTokenBucket,
	nowNanos: i64,
	ratePerSecond: f64,
	amount: f64,
) -> bool {
	VideoTokenBucket__refill(bucket, nowNanos, ratePerSecond)
	return bucket.tokens >= amount
}

VideoRelayPeer :: struct {
	userId:       int,
	sessionID:    common.SessionID,
	// The only live copy of this peer's video send state: the router's copy was zeroed by
	// TransportState_takeVideoState and the IPC message's copy is wiped when it is freed. A
	// second copy in use would reuse video nonces.
	send:         common.ChannelSendState,
	receive:      common.VideoReceiveState,
	roomId:       int, // the room whose video route lists the peer; 0 for none
	packetBucket: VideoTokenBucket,
	byteBucket:   VideoTokenBucket,
	nackBucket:   VideoTokenBucket,
	// Its datagrams dropped before the stream was known, since the session opened (#232).
	drops:        [VideoRelayDropReason]u64,
}

// One viewer of one stream. Its gate and decisions survive route changes that keep the stream
// run and the viewer.
VideoRelayViewer :: struct {
	peerId:       u32,
	maxLayer:     u8, // the highest temporal layer the router allows (0 for Low)
	currentLayer: u8, // the highest layer the viewer is decoding now
	gated:        bool, // waiting for a keyframe
	hasDecision:  bool,
	decisionTop:  u32, // the newest frame decided
	decisions:    u64, // bit i: frame decisionTop - i was forwarded
	// The bytes this viewer gets of this stream, originals and repairs, at the stream's cap.
	bucket:       VideoTokenBucket,
}

VideoRelayStream :: struct {
	senderPeerId:      u32,
	senderUserId:      int,
	kind:              common.VideoStreamKind,
	codec:             common.VideoCodec,
	streamSessionId:   common.VideoStreamSessionID,
	maxBytesPerSecond: int,
	statsSlot:         int,
	bucket:            VideoTokenBucket,
	// Ingress accounting: the newest frame seen and the one before it, with how many of their
	// fragments arrived. A frame's missing fragments count as lost once two newer frames have
	// started; a frame never seen counts as one lost fragment.
	hasFrame:          bool,
	currentFrame:      u32,
	currentCount:      u16,
	currentReceived:   u16,
	hasPrevious:       bool,
	previousFrame:     u32,
	previousCount:     u16,
	previousReceived:  u16,
	// The same for sound, which uses none of the above.
	sound:             VideoRelaySoundWindow,
	counters:          VideoRelayStreamCounters,
	sessionDropsBase:  [VideoRelayDropReason]u64, // the sender's drops when counters started
	viewers:           [dynamic]VideoRelayViewer,
	// The last fragments, for repairs; none without viewers or past VIDEO_RELAY_CACHES_MAX. Owned
	// (VideoRelay__freeStream).
	caches:            VideoRelayStreamCaches,
}

VideoRelayRoom :: struct {
	encrypted: bool,
	members:   [dynamic]u32,
	streams:   [dynamic]VideoRelayStream,
}

VideoRelay :: struct {
	config:     VideoRelayConfig,
	send:       VideoRelaySendProc,
	clock:      VideoRelayClockProc,
	userData:   rawptr,
	peers:      map[u32]^VideoRelayPeer,
	rooms:      map[int]^VideoRelayRoom,
	// The admin's egress budget, from the last route (0: no limit), and its bucket.
	maxTotalKbps: int,
	egressBucket: VideoTokenBucket,
	// The caches of all streams, never more than VIDEO_RELAY_CACHES_MAX.
	cacheCount: int,
	// Scratch buffers, so a fragment costs no allocation. plaintext holds the opened client
	// fragment and then, rewritten in place, the server fragment.
	plaintext:  [common.SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8,
	sealed:     [common.VIDEO_DATAGRAM_MAX_SIZE]u8,
	stats:      VideoRelayStats,
	// Set whenever stats change, so the network loop publishes only when needed.
	statsDirty: bool,
}

VideoRelay_init :: proc(
	relay: ^VideoRelay,
	config: VideoRelayConfig = {},
	send: VideoRelaySendProc = nil,
	clock: VideoRelayClockProc = nil,
	userData: rawptr = nil,
) {
	relay^ = VideoRelay {
		config   = config,
		send     = send,
		clock    = clock,
		userData = userData,
		peers    = make(map[u32]^VideoRelayPeer),
		rooms    = make(map[int]^VideoRelayRoom),
	}
}

VideoRelay_deinit :: proc(relay: ^VideoRelay) {
	VideoRelay_reset(relay)
	delete(relay.peers)
	delete(relay.rooms)
	relay.peers = nil
	relay.rooms = nil
}

@(private = "file")
VideoRelay__freePeer :: proc(peer: ^VideoRelayPeer) {
	common.ChannelSendState_wipe(&peer.send)
	common.VideoReceiveState_wipe(&peer.receive)
	free(peer)
}

// Frees what stream owns. A stream carried over to a new route gives its caches away first.
@(private = "file")
VideoRelay__freeStream :: proc(relay: ^VideoRelay, stream: ^VideoRelayStream) {
	delete(stream.viewers)
	stream.viewers = nil
	VideoRelay__limitCaches(relay, stream, 0)
}

// Frees stream's caches until it has at most this many, those that are missed least first.
@(private = "file")
VideoRelay__limitCaches :: proc(relay: ^VideoRelay, stream: ^VideoRelayStream, most: int) {
	for stream.caches.count > most {
		VideoRelayCache_destroy(VideoRelayStreamCaches_remove(&stream.caches))
		relay.cacheCount -= 1
	}
}

// Gives stream one more cache, which it must be allowed. nil when all are in use.
@(private = "file")
VideoRelay__addCache :: proc(relay: ^VideoRelay, stream: ^VideoRelayStream) -> ^VideoRelayCache {
	if relay.cacheCount >= VIDEO_RELAY_CACHES_MAX {
		return nil
	}
	cache := VideoRelayCache_create()
	VideoRelayStreamCaches_add(&stream.caches, cache)
	relay.cacheCount += 1
	return cache
}

// Frees one cache of the stream that has the most, if any has more than one, so that streams at
// high bitrates never keep another from having its first.
@(private = "file")
VideoRelay__reclaimCache :: proc(relay: ^VideoRelay) {
	largest: ^VideoRelayStream
	for _, room in relay.rooms {
		for &stream in room.streams {
			if stream.caches.count > 1 &&
			   (largest == nil || stream.caches.count > largest.caches.count) {
				largest = &stream
			}
		}
	}
	if largest != nil {
		VideoRelay__limitCaches(relay, largest, largest.caches.count - 1)
	}
}

@(private = "file")
VideoRelay__freeRoom :: proc(relay: ^VideoRelay, room: ^VideoRelayRoom) {
	for &stream in room.streams {
		VideoRelay__freeStream(relay, &stream)
	}
	delete(room.streams)
	delete(room.members)
	free(room)
}

// Forgets every peer and route and wipes every key. Used when the network service restarts
// (NetworkVoiceReset).
VideoRelay_reset :: proc(relay: ^VideoRelay) {
	for _, peer in relay.peers {
		VideoRelay__freePeer(peer)
	}
	clear(&relay.peers)
	for _, room in relay.rooms {
		VideoRelay__freeRoom(relay, room)
	}
	clear(&relay.rooms)
	relay.egressBucket = {}
	// The scratch buffers held the last fragment relayed.
	relay.plaintext = {}
	relay.sealed = {}
}

// Takes over the video halves in msg and wipes them there, so the relay's copy is the only one.
// A second open for the same peer replaces the first, wiping its keys and leaving its route.
VideoRelay_openSession :: proc(relay: ^VideoRelay, msg: ^NetworkVideoSessionOpen) {
	VideoRelay_removePeer(relay, msg.peerId)

	peer := new(VideoRelayPeer)
	peer.userId = msg.userId
	peer.sessionID = msg.sessionID
	peer.send = msg.send
	peer.receive = msg.receive
	common.ChannelSendState_wipe(&msg.send)
	common.VideoReceiveState_wipe(&msg.receive)
	relay.peers[msg.peerId] = peer
}

// Takes peerId out of roomId's route: its membership, the streams it sends and its viewer
// entries. Drops the room when no member is left.
@(private = "file")
VideoRelay__removeFromRoom :: proc(relay: ^VideoRelay, roomId: int, peerId: u32) {
	room, ok := relay.rooms[roomId]
	if !ok {
		return
	}
	for index := 0; index < len(room.members); index += 1 {
		if room.members[index] == peerId {
			ordered_remove(&room.members, index)
			index -= 1
		}
	}
	for index := 0; index < len(room.streams); index += 1 {
		stream := &room.streams[index]
		if stream.senderPeerId == peerId {
			VideoRelay__freeStream(relay, stream)
			ordered_remove(&room.streams, index)
			index -= 1
			continue
		}
		for viewerIndex := 0; viewerIndex < len(stream.viewers); viewerIndex += 1 {
			if stream.viewers[viewerIndex].peerId == peerId {
				ordered_remove(&stream.viewers, viewerIndex)
				viewerIndex -= 1
			}
		}
		if len(stream.viewers) == 0 {
			VideoRelay__limitCaches(relay, stream, 0)
		}
	}
	if len(room.members) == 0 {
		VideoRelay__freeRoom(relay, room)
		delete_key(&relay.rooms, roomId)
	}
}

// Forgets peerId at once, wiping its keys and taking it out of its route, so fragments stop
// flowing to and from it. Called on disconnect, before the router hears of it.
VideoRelay_removePeer :: proc(relay: ^VideoRelay, peerId: u32) {
	peer, ok := relay.peers[peerId]
	if !ok {
		return
	}
	if peer.roomId != 0 {
		VideoRelay__removeFromRoom(relay, peer.roomId, peerId)
	}
	delete_key(&relay.peers, peerId)
	VideoRelay__freePeer(peer)
}

VideoRelay_hasPeer :: proc(relay: ^VideoRelay, peerId: u32) -> bool {
	return peerId in relay.peers
}

@(private = "file")
VideoRelay__findStream :: proc(
	room: ^VideoRelayRoom,
	senderPeerId: u32,
	kind: common.VideoStreamKind,
) -> ^VideoRelayStream {
	for &stream in room.streams {
		if stream.senderPeerId == senderPeerId && stream.kind == kind {
			return &stream
		}
	}
	return nil
}

// Forgets what was sent again to viewers stream no longer has. A keyframe does that for a picture;
// sound has none, so its list would grow with everybody who ever listened.
@(private = "file")
VideoRelayStream__forgetRepeats :: proc(stream: ^VideoRelayStream) {
	for cache in stream.caches.items[:stream.caches.count] {
		for index := len(cache.repeats) - 1; index >= 0; index -= 1 {
			listens := false
			for viewer in stream.viewers {
				listens |= viewer.peerId == cache.repeats[index].peerId
			}
			if !listens {
				unordered_remove(&cache.repeats, index)
			}
		}
	}
}

// Replaces roomId's video route with msg's. Members without a video session (a peer that
// disconnected after the router built the route) are skipped, and so are their streams and
// viewer entries. A member that was in another room's route leaves it. A stream listed again with
// the same sender, kind and streamSessionId keeps its byte bucket, ingress accounting, counters
// and caches (fewer when its cap fell), and each viewer listed again keeps its keyframe gate and
// frame decisions with the new layer cap; a new viewer starts gated. A stream has a cache while it
// has viewers, and takes more when its fragments need them.
VideoRelay_applyRoute :: proc(relay: ^VideoRelay, msg: NetworkVideoRoute) {
	if msg.roomId <= 0 {
		return
	}
	relay.maxTotalKbps = msg.maxTotalKbps
	previous, hadPrevious := relay.rooms[msg.roomId]
	if hadPrevious {
		delete_key(&relay.rooms, msg.roomId)
		for peerId in previous.members {
			if peer, ok := relay.peers[peerId]; ok && peer.roomId == msg.roomId {
				peer.roomId = 0
			}
		}
	}
	defer if hadPrevious {
		VideoRelay__freeRoom(relay, previous)
	}

	// Members still in another room's route leave it first.
	for peerId in msg.members {
		if peer, ok := relay.peers[peerId]; ok && peer.roomId != 0 && peer.roomId != msg.roomId {
			VideoRelay__removeFromRoom(relay, peer.roomId, peerId)
			peer.roomId = 0
		}
	}

	room := new(VideoRelayRoom)
	room.encrypted = msg.encrypted
	room.members = make([dynamic]u32, 0, len(msg.members))
	for peerId in msg.members {
		peer, ok := relay.peers[peerId]
		if !ok || peer.roomId == msg.roomId {
			continue // no video session, or listed twice
		}
		peer.roomId = msg.roomId
		append(&room.members, peerId)
	}
	if len(room.members) == 0 {
		VideoRelay__freeRoom(relay, room)
		return
	}

	isMember :: proc(room: ^VideoRelayRoom, peerId: u32) -> bool {
		for member in room.members {
			if member == peerId {
				return true
			}
		}
		return false
	}

	// msg.streams index -> room.streams index, -1 for a stream that was skipped.
	streamIndex := make([]int, len(msg.streams))
	defer delete(streamIndex)
	room.streams = make([dynamic]VideoRelayStream, 0, len(msg.streams))
	for source, index in msg.streams {
		streamIndex[index] = -1
		if !isMember(room, source.senderPeerId) ||
		   VideoRelay__findStream(room, source.senderPeerId, source.kind) != nil ||
		   source.statsSlot < 0 ||
		   source.statsSlot >= VIDEO_RELAY_STREAM_SLOTS {
			continue
		}
		stream := VideoRelayStream {
			senderPeerId      = source.senderPeerId,
			senderUserId      = source.senderUserId,
			kind              = source.kind,
			codec             = source.codec,
			streamSessionId   = source.streamSessionId,
			maxBytesPerSecond = source.maxBytesPerSecond,
			statsSlot         = source.statsSlot,
		}
		stream.counters.generation = source.statsGeneration
		sender := relay.peers[source.senderPeerId]
		stream.sessionDropsBase = sender.drops
		if hadPrevious {
			if old := VideoRelay__findStream(previous, source.senderPeerId, source.kind);
			   old != nil && old.streamSessionId == source.streamSessionId {
				viewers := stream.viewers
				stream = old^
				old.caches = {} // moved, not freed with the previous room
				stream.viewers = viewers
				stream.senderUserId = source.senderUserId
				stream.codec = source.codec
				stream.maxBytesPerSecond = source.maxBytesPerSecond
				stream.statsSlot = source.statsSlot
				if old.counters.generation != source.statsGeneration {
					stream.counters = {generation = source.statsGeneration}
					stream.sessionDropsBase = sender.drops
				}
			}
		}
		stream.viewers = make([dynamic]VideoRelayViewer, 0, 4)
		streamIndex[index] = len(room.streams)
		append(&room.streams, stream)
	}

	for source in msg.viewers {
		if source.stream < 0 ||
		   source.stream >= len(streamIndex) ||
		   streamIndex[source.stream] < 0 {
			continue
		}
		stream := &room.streams[streamIndex[source.stream]]
		if source.peerId == stream.senderPeerId || !isMember(room, source.peerId) {
			continue // never echo; a viewer must be in the room
		}
		duplicate := false
		for existing in stream.viewers {
			if existing.peerId == source.peerId {
				duplicate = true
			}
		}
		if duplicate {
			continue
		}
		maxLayer := min(source.maxTemporalLayer, common.VIDEO_LAYER_ID_MAX)
		viewer := VideoRelayViewer {
			peerId   = source.peerId,
			maxLayer = maxLayer,
			gated    = true,
		}
		if hadPrevious {
			if old := VideoRelay__findStream(previous, stream.senderPeerId, stream.kind);
			   old != nil && old.streamSessionId == stream.streamSessionId {
				for oldViewer in old.viewers {
					if oldViewer.peerId == source.peerId {
						viewer = oldViewer
						viewer.maxLayer = maxLayer
					}
				}
			}
		}
		append(&stream.viewers, viewer)
	}
	relay.rooms[msg.roomId] = room

	// What the route no longer needs goes first, so that it is there for the streams without.
	if hadPrevious {
		VideoRelay__freeRoom(relay, previous)
		hadPrevious = false
	}
	for &stream in room.streams {
		stream.caches.allowed = 0
		if len(stream.viewers) > 0 {
			stream.caches.allowed = videoRelayStreamCachesFor(stream.maxBytesPerSecond)
		}
		VideoRelay__limitCaches(relay, &stream, stream.caches.allowed)
		if stream.kind == .ScreenSound {
			VideoRelayStream__forgetRepeats(&stream)
		}
	}
	for &stream in room.streams {
		if stream.caches.count > 0 || stream.caches.allowed == 0 {
			continue
		}
		if relay.cacheCount >= VIDEO_RELAY_CACHES_MAX {
			VideoRelay__reclaimCache(relay)
		}
		VideoRelay__addCache(relay, &stream)
	}
	// So a new stream's generation reaches its slot even before its first fragment.
	relay.statsDirty = true
}

// Counts one dropped datagram, also for its sender when the session is known and the stream is
// not (peer), or for the stream it belongs to (stream).
@(private = "file")
VideoRelay__drop :: proc(
	relay: ^VideoRelay,
	reason: VideoRelayDropReason,
	peer: ^VideoRelayPeer = nil,
	stream: ^VideoRelayStream = nil,
) {
	relay.stats.drops[reason] += 1
	if stream != nil {
		stream.counters.streamDrops[reason] += 1
	} else if peer != nil {
		peer.drops[reason] += 1
	}
}

// Ingress accounting for one fragment of stream (design 4.3 step 2). Returns whether it is the
// first fragment the relay has seen of a frame newer than every frame before it: the only kind
// of fragment at which a viewer's forwarding of a frame may be decided.
@(private = "file")
VideoRelayStream__account :: proc(
	stream: ^VideoRelayStream,
	fragment: common.ClientVideoFragment,
) -> (
	newFrame: bool,
) {
	frame := fragment.frameNumber
	switch {
	case !stream.hasFrame:
		stream.hasFrame = true
	case frame > stream.currentFrame:
		if stream.hasPrevious {
			stream.counters.fragmentsLost += u64(
				stream.previousCount - min(stream.previousReceived, stream.previousCount),
			)
		}
		if frame == stream.currentFrame + 1 {
			stream.hasPrevious = true
			stream.previousFrame = stream.currentFrame
			stream.previousCount = stream.currentCount
			stream.previousReceived = stream.currentReceived
		} else {
			// The current frame is two behind now too, and every frame in the gap is lost.
			stream.counters.fragmentsLost += u64(
				stream.currentCount - min(stream.currentReceived, stream.currentCount),
			)
			stream.counters.fragmentsLost += u64(frame - stream.currentFrame - 1)
			stream.hasPrevious = false
		}
	case frame == stream.currentFrame:
		stream.currentReceived += 1
		return false
	case stream.hasPrevious && frame == stream.previousFrame:
		stream.previousReceived += 1
		return false
	case:
		return false // older still: counted lost already
	}
	stream.currentFrame = frame
	stream.currentCount = fragment.fragmentCount
	stream.currentReceived = 1
	return true
}

// Whether a gated or layered viewer takes a new frame with these flags and layer, updating its
// gate and current layer.
@(private = "file")
VideoRelayViewer__admit :: proc(
	viewer: ^VideoRelayViewer,
	flags: u8,
	layer: u8,
	stats: ^VideoRelayStats,
) -> bool {
	temporal := common.videoLayerTemporalID(layer)
	keyframe := flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0
	if viewer.gated {
		if !keyframe {
			stats.gateSkips += 1
			return false
		}
		viewer.gated = false
	}
	if keyframe {
		// Nothing after a keyframe refers to anything before it, so every allowed layer decodes.
		viewer.currentLayer = viewer.maxLayer
	}
	viewer.currentLayer = min(viewer.currentLayer, viewer.maxLayer)
	if temporal > viewer.maxLayer {
		stats.layerSkips += 1
		return false
	}
	if temporal > viewer.currentLayer {
		if flags & common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC == 0 {
			stats.layerSkips += 1
			return false
		}
		viewer.currentLayer = temporal
	}
	return true
}

// Whether viewer gets this fragment. The decision for a frame is made at its first fragment
// (newFrame) and kept for the rest.
@(private = "file")
VideoRelayViewer__decide :: proc(
	viewer: ^VideoRelayViewer,
	fragment: common.ClientVideoFragment,
	newFrame: bool,
	stats: ^VideoRelayStats,
) -> bool {
	frame := fragment.frameNumber
	if viewer.hasDecision && frame <= viewer.decisionTop {
		age := viewer.decisionTop - frame
		return age < 64 && (viewer.decisions >> age) & 1 == 1
	}
	forward := false
	if newFrame {
		forward = VideoRelayViewer__admit(viewer, fragment.flags, fragment.layer, stats)
	} else {
		// A frame that began before this viewer was listed: never forward its tail.
		stats.gateSkips += 1
	}
	if viewer.hasDecision {
		shift := frame - viewer.decisionTop
		viewer.decisions = shift >= 64 ? 0 : viewer.decisions << shift
	} else {
		viewer.decisions = 0
	}
	viewer.hasDecision = true
	viewer.decisionTop = frame
	if forward {
		viewer.decisions |= 1
	}
	return forward
}

// Handles one datagram peerId sent on the video channel. It never logs, never allocates and
// never disconnects anyone; every outcome is counted. datagram is borrowed.
VideoRelay_handleDatagram :: proc(relay: ^VideoRelay, peerId: u32, datagram: []u8) {
	relay.stats.datagramsIn += 1
	relay.statsDirty = true

	sender, senderOK := relay.peers[peerId]
	if !senderOK {
		VideoRelay__drop(relay, .UnknownPeer)
		return
	}
	room, roomOK := relay.rooms[sender.roomId]
	if sender.roomId == 0 || !roomOK {
		VideoRelay__drop(relay, .NotInRoom, sender)
		return
	}
	// Both buckets before decryption, so a flood costs the server no AEAD work.
	now := relay.clock(relay.userData)
	if !VideoTokenBucket_take(
		&sender.packetBucket,
		now,
		f64(relay.config.maxPacketsPerSecond),
		1,
	) {
		VideoRelay__drop(relay, .RateLimited, sender)
		return
	}
	if !VideoTokenBucket_take(
		&sender.byteBucket,
		now,
		f64(relay.config.maxKbpsPerSession) * 1000 / 8,
		f64(len(datagram)),
	) {
		VideoRelay__drop(relay, .ByteLimited, sender)
		return
	}

	if len(datagram) > 0 && datagram[0] == common.VIDEO_DATAGRAM_KIND_NACK {
		VideoRelay__handleNack(relay, room, sender, peerId, datagram, now)
		return
	}

	plaintextLength, openResult := common.openVideoDatagram(
		&sender.receive,
		sender.sessionID,
		datagram,
		relay.plaintext[:],
	)
	if !VideoRelay__opened(relay, sender, openResult) {
		return
	}

	fragment, decodeResult := common.decodeClientVideoFragment(
		relay.plaintext[:plaintextLength],
	)
	switch decodeResult {
	case .Ok:
	case .Truncated, .EmptyPayload, .PayloadTooLarge, .BadFragmentIndex, .BadSoundHeader:
		VideoRelay__drop(relay, .MalformedFragment, sender)
		return
	case .UnknownKind:
		VideoRelay__drop(relay, .UnknownKind, sender)
		return
	case .UnknownCodec:
		VideoRelay__drop(relay, .UnknownCodec, sender)
		return
	}
	// Only the relay says that a fragment is a repair.
	fragment.flags &~= common.VIDEO_FRAGMENT_FLAG_RESENT
	// A fragment sent before a room switch must not leak into the new room.
	if int(fragment.roomId) != sender.roomId {
		VideoRelay__drop(relay, .WrongRoom, sender)
		return
	}
	stream := VideoRelay__findStream(room, peerId, fragment.kind)
	if stream == nil {
		VideoRelay__drop(relay, .NoStream, sender)
		return
	}
	if fragment.codec != stream.codec {
		VideoRelay__drop(relay, .WrongCodec, stream = stream)
		return
	}
	sealedFlag := fragment.flags & common.VIDEO_FRAGMENT_FLAG_SEALED != 0
	if room.encrypted {
		if !sealedFlag ||
		   (fragment.fragmentIndex == 0 && !common.videoFragmentLooksSealed(fragment.payload)) {
			VideoRelay__drop(relay, .NotSealed, stream = stream)
			return
		}
	} else if sealedFlag {
		VideoRelay__drop(relay, .UnexpectedSeal, stream = stream)
		return
	}
	if fragment.kind == .ScreenSound {
		VideoRelay__handleSound(relay, sender, peerId, stream, fragment, now)
		return
	}
	if !VideoTokenBucket_take(
		&stream.bucket,
		now,
		f64(stream.maxBytesPerSecond),
		f64(len(fragment.payload)),
	) {
		VideoRelay__drop(relay, .StreamRateLimited, stream = stream)
		return
	}

	newFrame := VideoRelayStream__account(stream, fragment)
	stream.counters.fragmentsIn += 1
	stream.counters.bytesIn += u64(len(fragment.payload))
	relay.stats.fragmentsAccepted += 1

	// Rewrite the plaintext in place as the fragment every viewer gets; fragment.payload is a
	// slice of the same buffer, and the encoder moves it before writing the longer header.
	outgoingLength, encodeOK := common.encodeServerVideoFragment(
		common.serverVideoFragmentFromClient(fragment, u32(sender.userId)),
		relay.plaintext[:],
	)
	if !encodeOK {
		// Unreachable: the fragment decoded, and the buffer fits the largest server fragment.
		VideoRelay__drop(relay, .MalformedFragment, stream = stream)
		return
	}

	if newFrame && fragment.flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0 {
		VideoRelayStreamCaches_clear(&stream.caches)
	}
	forwarded := false
	for &viewer in stream.viewers {
		if viewer.peerId == peerId {
			continue // never echo a fragment to its sender
		}
		if !VideoRelayViewer__decide(&viewer, fragment, newFrame, &relay.stats) {
			continue
		}
		if VideoRelay__forward(relay, stream, &viewer, sender.roomId, outgoingLength, now) {
			forwarded = true
		}
	}
	if forwarded {
		VideoRelay__cache(relay, stream, fragment, outgoingLength, now)
	}
}

// Handles one frame of a shared screen's sound, past every check but the stream's byte bucket.
@(private = "file")
VideoRelay__handleSound :: proc(
	relay: ^VideoRelay,
	sender: ^VideoRelayPeer,
	senderPeerId: u32,
	stream: ^VideoRelayStream,
	fragment: common.ClientVideoFragment,
	now: i64,
) {
	// Before the bucket, which the copies would overdraw, and under no drop reason: each second's
	// 50 would be reported to the sender (#232).
	if !VideoRelaySoundWindow_isNew(stream.sound, fragment.frameNumber) {
		relay.stats.soundCopies += 1
		return
	}
	// Not the payload alone as for a picture: a flood of tiny frames would pass, and each costs
	// every listener a whole datagram's headers.
	if !VideoTokenBucket_take(
		&stream.bucket,
		now,
		f64(stream.maxBytesPerSecond),
		f64(
			common.VIDEO_DATAGRAM_OVERHEAD +
			common.SERVER_VIDEO_FRAGMENT_HEADER_SIZE +
			len(fragment.payload),
		),
	) {
		VideoRelay__drop(relay, .StreamRateLimited, stream = stream)
		return
	}
	stream.counters.fragmentsLost += VideoRelaySoundWindow_add(
		&stream.sound,
		fragment.frameNumber,
	)
	stream.counters.fragmentsIn += 1
	stream.counters.bytesIn += u64(len(fragment.payload))
	relay.stats.fragmentsAccepted += 1

	outgoingLength, encodeOK := common.encodeServerVideoFragment(
		common.serverVideoFragmentFromClient(fragment, u32(sender.userId)),
		relay.plaintext[:],
	)
	if !encodeOK {
		// Unreachable, as for a picture.
		VideoRelay__drop(relay, .MalformedFragment, stream = stream)
		return
	}
	forwarded := false
	for &viewer in stream.viewers {
		if viewer.peerId != senderPeerId &&
		   VideoRelay__forward(relay, stream, &viewer, sender.roomId, outgoingLength, now) {
			forwarded = true
		}
	}
	if forwarded {
		VideoRelay__cache(relay, stream, fragment, outgoingLength, now)
	}
}

// Seals relay.plaintext[:length], an encoded ServerVideoFragment of stream, for viewer, sends it
// and charges the budgets it counts against. false when the viewer is no longer in roomId.
@(private = "file")
VideoRelay__forward :: proc(
	relay: ^VideoRelay,
	stream: ^VideoRelayStream,
	viewer: ^VideoRelayViewer,
	roomId: int,
	length: int,
	now: i64,
) -> bool {
	recipient, recipientOK := relay.peers[viewer.peerId]
	if !recipientOK || recipient.roomId != roomId {
		return false
	}
	sealedLength := VideoRelay__sendTo(
		relay,
		stream,
		viewer.peerId,
		recipient,
		relay.plaintext[:length],
	)
	if sealedLength == 0 {
		return true
	}
	VideoTokenBucket_charge(
		&viewer.bucket,
		now,
		f64(stream.maxBytesPerSecond),
		f64(sealedLength),
	)
	if relay.maxTotalKbps > 0 {
		VideoTokenBucket_charge(
			&relay.egressBucket,
			now,
			f64(relay.maxTotalKbps) * 1000 / 8,
			f64(sealedLength),
		)
	}
	return true
}

// Keeps relay.plaintext[:length], the encoded ServerVideoFragment of fragment, for repairs.
@(private = "file")
VideoRelay__cache :: proc(
	relay: ^VideoRelay,
	stream: ^VideoRelayStream,
	fragment: common.ClientVideoFragment,
	length: int,
	now: i64,
) {
	if stream.caches.count == 0 {
		return
	}
	cache := VideoRelayStreamCaches_select(&stream.caches, length, now)
	if cache == nil {
		cache = VideoRelay__addCache(relay, stream)
	}
	if cache == nil {
		cache = VideoRelayStreamCaches_oldest(&stream.caches)
	}
	VideoRelayCache_store(cache, fragment, relay.plaintext[:length], now)
}

// Counts the result of opening a datagram of sender's. Returns whether it opened.
@(private = "file")
VideoRelay__opened :: proc(
	relay: ^VideoRelay,
	sender: ^VideoRelayPeer,
	result: common.VideoOpenResult,
) -> bool {
	switch result {
	case .Ok:
		return true
	case .Malformed:
		VideoRelay__drop(relay, .Malformed, sender)
	case .Replayed:
		VideoRelay__drop(relay, .Replayed, sender)
	case .TooOld:
		VideoRelay__drop(relay, .TooOld, sender)
	case .BadTag:
		VideoRelay__drop(relay, .BadTag, sender)
	case .Inactive:
		VideoRelay__drop(relay, .Inactive, sender)
	}
	return false
}

// Seals plaintext, an encoded ServerVideoFragment of stream, with recipient's next sequence number
// and sends it. Returns the datagram's size, 0 when it did not go out.
@(private = "file")
VideoRelay__sendTo :: proc(
	relay: ^VideoRelay,
	stream: ^VideoRelayStream,
	recipientPeerId: u32,
	recipient: ^VideoRelayPeer,
	plaintext: []u8,
) -> int {
	sealedLength, sealOK := common.sealVideoDatagram(
		&recipient.send,
		recipient.sessionID,
		plaintext,
		relay.sealed[:],
	)
	if !sealOK || !relay.send(relay.userData, recipientPeerId, relay.sealed[:sealedLength]) {
		relay.stats.sendFailures += 1
		return 0
	}
	relay.stats.datagramsOut += 1
	relay.stats.bytesOut += u64(sealedLength)
	stream.counters.fragmentsOut += 1
	stream.counters.bytesOut += u64(sealedLength)
	return sealedLength
}

// Answers one NACK datagram of viewerPeer's, past the checks every datagram gets.
@(private = "file")
VideoRelay__handleNack :: proc(
	relay: ^VideoRelay,
	room: ^VideoRelayRoom,
	viewerPeer: ^VideoRelayPeer,
	viewerPeerId: u32,
	datagram: []u8,
	now: i64,
) {
	stats := &relay.stats
	stats.nacksIn += 1
	if !VideoTokenBucket_take(
		&viewerPeer.nackBucket,
		now,
		f64(common.VIDEO_NACKS_PER_SECOND),
		1,
	) {
		stats.nackDrops[.RateLimited] += 1
		return
	}
	plaintextLength, openResult := common.openVideoNackDatagram(
		&viewerPeer.receive,
		viewerPeer.sessionID,
		datagram,
		relay.plaintext[:],
	)
	if !VideoRelay__opened(relay, viewerPeer, openResult) {
		return
	}
	nack, decodeOK := common.decodeVideoNack(relay.plaintext[:plaintextLength])
	if !decodeOK {
		stats.nackDrops[.Malformed] += 1
		return
	}
	if int(nack.roomId) != viewerPeer.roomId {
		VideoRelay__drop(relay, .WrongRoom, viewerPeer)
		return
	}
	stream: ^VideoRelayStream
	viewer: ^VideoRelayViewer
	for &candidate in room.streams {
		if candidate.senderUserId != int(nack.senderUserId) || candidate.kind != nack.kind {
			continue
		}
		for &watching in candidate.viewers {
			if watching.peerId == viewerPeerId {
				stream = &candidate
				viewer = &watching
			}
		}
	}
	if viewer == nil {
		stats.nackDrops[.NotWatching] += 1
		return
	}
	for cache in stream.caches.items[:stream.caches.count] {
		VideoRelayCache_expire(cache, now)
	}
	for entry in nack.entries[:nack.entryCount] {
		if !VideoRelay__repair(relay, stream, viewer, viewerPeer, entry, now) {
			return // out of budget: the rest would be too
		}
	}
}

// Whether frame was forwarded to viewer, as far back as its decisions go.
@(private = "file")
VideoRelayViewer__wasSent :: proc(viewer: ^VideoRelayViewer, frame: u32) -> bool {
	if !viewer.hasDecision || frame > viewer.decisionTop {
		return false
	}
	age := viewer.decisionTop - frame
	return age < 64 && (viewer.decisions >> age) & 1 == 1
}

// Sends viewer the fragments of entry it may have and the caches still hold. Returns false once
// a budget is empty.
@(private = "file")
VideoRelay__repair :: proc(
	relay: ^VideoRelay,
	stream: ^VideoRelayStream,
	viewer: ^VideoRelayViewer,
	viewerPeer: ^VideoRelayPeer,
	entry: common.VideoNackEntry,
	now: i64,
) -> bool {
	stats := &relay.stats
	// Sound is decided for no viewer: what is cached was for all of them.
	if stream.kind != .ScreenSound && !VideoRelayViewer__wasSent(viewer, entry.frameNumber) {
		stats.repairSkips[.NotForwarded] += 1
		return true
	}
	// A frame may be in several caches.
	cached := false
	for cache in stream.caches.items[:stream.caches.count] {
		first, end, layer, found := VideoRelayCache_findFrame(cache, entry.frameNumber)
		if !found {
			continue
		}
		cached = true
		if layer > viewer.maxLayer {
			stats.repairSkips[.AboveLayer] += 1
			return true
		}
		if !VideoRelay__repairFrom(
			relay,
			stream,
			viewer,
			viewerPeer,
			entry,
			cache,
			first,
			end,
			now,
		) {
			return false
		}
	}
	if !cached {
		stats.repairSkips[.NotCached] += 1
	}
	return true
}

// VideoRelay__repair for the fragments at first ..< end of cache.
@(private = "file")
VideoRelay__repairFrom :: proc(
	relay: ^VideoRelay,
	stream: ^VideoRelayStream,
	viewer: ^VideoRelayViewer,
	viewerPeer: ^VideoRelayPeer,
	entry: common.VideoNackEntry,
	cache: ^VideoRelayCache,
	first: u64,
	end: u64,
	now: i64,
) -> bool {
	stats := &relay.stats
	repeats := VideoRelayCache_repeatsOf(cache, viewer.peerId)
	firstFragment := int(entry.block) * common.VIDEO_NACK_BLOCK_FRAGMENTS
	for position in first ..< end {
		fragment, encoded := VideoRelayCache_at(cache, position)
		offset := int(fragment.fragmentIndex) - firstFragment
		if fragment.frameNumber != entry.frameNumber ||
		   offset < 0 ||
		   offset >= common.VIDEO_NACK_BLOCK_FRAGMENTS ||
		   (entry.mask >> uint(offset)) & 1 == 0 {
			continue
		}
		slot := int(position % VIDEO_RELAY_CACHE_FRAGMENTS)
		if videoRelayRepeatCount(repeats, slot) >= VIDEO_RELAY_REPEATS_MAX {
			stats.repairSkips[.Repeated] += 1
			continue
		}
		size := f64(len(encoded) + common.VIDEO_DATAGRAM_OVERHEAD)
		egressRate := f64(relay.maxTotalKbps) * 1000 / 8
		if relay.maxTotalKbps > 0 &&
		   !VideoTokenBucket_has(&relay.egressBucket, now, egressRate, size) {
			stats.repairSkips[.ServerBudget] += 1
			return false
		}
		if !VideoTokenBucket_take(&viewer.bucket, now, f64(stream.maxBytesPerSecond), size) {
			stats.repairSkips[.ViewerBudget] += 1
			return false
		}
		if relay.maxTotalKbps > 0 {
			VideoTokenBucket_charge(&relay.egressBucket, now, egressRate, size)
		}
		videoRelayRepeatAdd(repeats, slot)
		sealedLength := VideoRelay__sendTo(relay, stream, viewer.peerId, viewerPeer, encoded)
		if sealedLength > 0 {
			stats.fragmentsResent += 1
			stats.bytesResent += u64(sealedLength)
		}
	}
	return true
}

// The counters the network thread last published, read by the main thread: the relay's totals
// for the [Status] line and, per stream slot, what the allocator reads once a second. Every
// field is written and read with atomics and no lock; a reader may see one pass's datagramsIn
// with the previous pass's drops, which is fine for counters.
videoRelayPublishedStats: VideoRelayStats
videoRelayPublishedStreams: [VIDEO_RELAY_STREAM_SLOTS]VideoRelayStreamCounters

VideoRelayStats_publish :: proc(destination: ^VideoRelayStats, stats: VideoRelayStats) {
	sync.atomic_store_explicit(&destination.datagramsIn, stats.datagramsIn, .Relaxed)
	sync.atomic_store_explicit(&destination.fragmentsAccepted, stats.fragmentsAccepted, .Relaxed)
	sync.atomic_store_explicit(&destination.datagramsOut, stats.datagramsOut, .Relaxed)
	sync.atomic_store_explicit(&destination.bytesOut, stats.bytesOut, .Relaxed)
	sync.atomic_store_explicit(&destination.sendFailures, stats.sendFailures, .Relaxed)
	sync.atomic_store_explicit(&destination.enetDrops, stats.enetDrops, .Relaxed)
	sync.atomic_store_explicit(&destination.gateSkips, stats.gateSkips, .Relaxed)
	sync.atomic_store_explicit(&destination.layerSkips, stats.layerSkips, .Relaxed)
	sync.atomic_store_explicit(&destination.soundCopies, stats.soundCopies, .Relaxed)
	for reason in VideoRelayDropReason {
		sync.atomic_store_explicit(&destination.drops[reason], stats.drops[reason], .Relaxed)
	}
	sync.atomic_store_explicit(&destination.nacksIn, stats.nacksIn, .Relaxed)
	for reason in VideoRelayNackDropReason {
		sync.atomic_store_explicit(
			&destination.nackDrops[reason],
			stats.nackDrops[reason],
			.Relaxed,
		)
	}
	sync.atomic_store_explicit(&destination.fragmentsResent, stats.fragmentsResent, .Relaxed)
	sync.atomic_store_explicit(&destination.bytesResent, stats.bytesResent, .Relaxed)
	for skip in VideoRelayRepairSkip {
		sync.atomic_store_explicit(
			&destination.repairSkips[skip],
			stats.repairSkips[skip],
			.Relaxed,
		)
	}
}

VideoRelayStats_load :: proc(source: ^VideoRelayStats) -> VideoRelayStats {
	stats: VideoRelayStats
	stats.datagramsIn = sync.atomic_load_explicit(&source.datagramsIn, .Relaxed)
	stats.fragmentsAccepted = sync.atomic_load_explicit(&source.fragmentsAccepted, .Relaxed)
	stats.datagramsOut = sync.atomic_load_explicit(&source.datagramsOut, .Relaxed)
	stats.bytesOut = sync.atomic_load_explicit(&source.bytesOut, .Relaxed)
	stats.sendFailures = sync.atomic_load_explicit(&source.sendFailures, .Relaxed)
	stats.enetDrops = sync.atomic_load_explicit(&source.enetDrops, .Relaxed)
	stats.gateSkips = sync.atomic_load_explicit(&source.gateSkips, .Relaxed)
	stats.layerSkips = sync.atomic_load_explicit(&source.layerSkips, .Relaxed)
	stats.soundCopies = sync.atomic_load_explicit(&source.soundCopies, .Relaxed)
	for reason in VideoRelayDropReason {
		stats.drops[reason] = sync.atomic_load_explicit(&source.drops[reason], .Relaxed)
	}
	stats.nacksIn = sync.atomic_load_explicit(&source.nacksIn, .Relaxed)
	for reason in VideoRelayNackDropReason {
		stats.nackDrops[reason] = sync.atomic_load_explicit(&source.nackDrops[reason], .Relaxed)
	}
	stats.fragmentsResent = sync.atomic_load_explicit(&source.fragmentsResent, .Relaxed)
	stats.bytesResent = sync.atomic_load_explicit(&source.bytesResent, .Relaxed)
	for skip in VideoRelayRepairSkip {
		stats.repairSkips[skip] = sync.atomic_load_explicit(&source.repairSkips[skip], .Relaxed)
	}
	return stats
}

// Writes one stream's counters into its slot: the counters first, then the generation with
// release order, so a reader that sees the generation (acquire) sees counters of that stream.
VideoRelayStreamCounters_publish :: proc(
	destination: ^VideoRelayStreamCounters,
	counters: VideoRelayStreamCounters,
) {
	sync.atomic_store_explicit(&destination.fragmentsIn, counters.fragmentsIn, .Relaxed)
	sync.atomic_store_explicit(&destination.bytesIn, counters.bytesIn, .Relaxed)
	sync.atomic_store_explicit(&destination.fragmentsLost, counters.fragmentsLost, .Relaxed)
	sync.atomic_store_explicit(&destination.fragmentsOut, counters.fragmentsOut, .Relaxed)
	sync.atomic_store_explicit(&destination.bytesOut, counters.bytesOut, .Relaxed)
	for reason in VideoRelayDropReason {
		sync.atomic_store_explicit(
			&destination.streamDrops[reason],
			counters.streamDrops[reason],
			.Relaxed,
		)
		sync.atomic_store_explicit(
			&destination.sessionDrops[reason],
			counters.sessionDrops[reason],
			.Relaxed,
		)
	}
	sync.atomic_store_explicit(&destination.generation, counters.generation, .Release)
}

// Reads one slot. ok is false when the slot does not hold generation (the relay has not applied
// the stream's route yet, or a newer stream took the slot while it was read).
VideoRelayStreamCounters_load :: proc(
	source: ^VideoRelayStreamCounters,
	generation: u64,
) -> (
	counters: VideoRelayStreamCounters,
	ok: bool,
) {
	if sync.atomic_load_explicit(&source.generation, .Acquire) != generation {
		return {}, false
	}
	counters.generation = generation
	counters.fragmentsIn = sync.atomic_load_explicit(&source.fragmentsIn, .Relaxed)
	counters.bytesIn = sync.atomic_load_explicit(&source.bytesIn, .Relaxed)
	counters.fragmentsLost = sync.atomic_load_explicit(&source.fragmentsLost, .Relaxed)
	counters.fragmentsOut = sync.atomic_load_explicit(&source.fragmentsOut, .Relaxed)
	counters.bytesOut = sync.atomic_load_explicit(&source.bytesOut, .Relaxed)
	for reason in VideoRelayDropReason {
		counters.streamDrops[reason] = sync.atomic_load_explicit(
			&source.streamDrops[reason],
			.Relaxed,
		)
		counters.sessionDrops[reason] = sync.atomic_load_explicit(
			&source.sessionDrops[reason],
			.Relaxed,
		)
	}
	if sync.atomic_load_explicit(&source.generation, .Acquire) != generation {
		return {}, false
	}
	return counters, true
}

// Publishes the relay's totals and every routed stream's counters, if anything changed since
// the last call.
VideoRelay_publishStats :: proc(
	relay: ^VideoRelay,
	destination: ^VideoRelayStats,
	streams: ^[VIDEO_RELAY_STREAM_SLOTS]VideoRelayStreamCounters,
) {
	if !relay.statsDirty {
		return
	}
	relay.statsDirty = false
	VideoRelayStats_publish(destination, relay.stats)
	for _, room in relay.rooms {
		for &stream in room.streams {
			if sender, ok := relay.peers[stream.senderPeerId]; ok {
				for reason in VideoRelayDropReason {
					stream.counters.sessionDrops[reason] =
						sender.drops[reason] - stream.sessionDropsBase[reason]
				}
			}
			VideoRelayStreamCounters_publish(&streams[stream.statsSlot], stream.counters)
		}
	}
}
