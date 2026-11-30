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
// without ENet. Only the network thread touches it, so it has no mutex. It allocates nothing per
// datagram (fixed scratch buffers); routes allocate when they are applied. Peers and rooms are
// heap allocated one by one, so a map rehash never copies key material; each peer is wiped
// before it is freed.

// Sends one sealed datagram to peerId, unreliable and unsequenced on the video channel. The
// datagram is a scratch buffer the relay reuses, so the sender must copy it (ENet's
// packet_create does). Returns false when it could not be queued.
VideoRelaySendProc :: #type proc(userData: rawptr, peerId: u32, datagram: []u8) -> bool

// A monotonic time in nanoseconds; only differences matter.
VideoRelayClockProc :: #type proc(userData: rawptr) -> i64

// Operator caps (HAYCHAT_VIDEO_*, design 4.2), per peer whatever the admin settings say.
VideoRelayConfig :: struct {
	maxPacketsPerSecond: int, // per-peer packet bucket; the burst is one second's worth
	maxKbpsPerSession:   int, // per-peer byte bucket over whole datagrams; one second's burst
}

// Why a datagram was dropped. None of them disconnects the peer: ENet does not authenticate
// datagrams, so a spoofer must not be able to end a session.
VideoRelayDropReason :: enum u8 {
	UnknownPeer, // no video session for the sending peer
	NotInRoom, // the sender is in no room with a video route
	RateLimited, // the sender's packet bucket was empty
	ByteLimited, // the sender's byte bucket (HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION) was empty
	Malformed, // the datagram envelope was too short or of another kind
	Replayed, // the sequence was already accepted
	TooOld, // the sequence is behind the replay window
	BadTag, // authentication failed
	Inactive, // the peer's video receive state has no key
	MalformedFragment, // truncated, no payload, oversized payload or a bad fragment index
	UnknownKind, // a kind other than Camera or Screen
	UnknownCodec, // a codec other than VP9
	WrongRoom, // the fragment names a room other than the sender's
	NoStream, // the sender has no active stream of this kind in the route
	WrongCodec, // the fragment's codec is not the stream's
	// In an encrypted room: SEALED is clear, or a first fragment does not start with the sealed
	// version byte, so plaintext never reaches viewers.
	NotSealed,
	UnexpectedSeal, // SEALED in a plaintext room
	StreamRateLimited, // the stream's byte bucket (1.5 x its target) was empty
}

VideoRelayStats :: struct {
	datagramsIn:       u64, // every datagram received on the video channel
	fragmentsAccepted: u64, // fragments that passed every check before the viewers
	datagramsOut:      u64, // sealed datagrams handed to the sender
	bytesOut:          u64, // their bytes
	sendFailures:      u64, // seals or sends that failed for one viewer
	gateSkips:         u64, // (viewer, fragment) pairs held back by a keyframe gate
	layerSkips:        u64, // (viewer, fragment) pairs above the viewer's temporal layer
	drops:             [VideoRelayDropReason]u64,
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
	fragmentsOut:  u64,
	bytesOut:      u64, // sealed datagram bytes to viewers
}

// The router assigns slots below this; it is also the most streams the server tracks at once
// (above VIDEO_SETTINGS_STREAMS_MAX, the largest per-server limit an admin may set).
VIDEO_RELAY_STREAM_SLOTS :: 1024
#assert(VIDEO_RELAY_STREAM_SLOTS > common.VIDEO_SETTINGS_STREAMS_MAX)

// A token bucket refilled continuously at a rate per second, with a burst of one second's worth.
VideoTokenBucket :: struct {
	tokens:      f64,
	lastNanos:   i64,
	initialized: bool,
}

VideoTokenBucket_take :: proc(
	bucket: ^VideoTokenBucket,
	nowNanos: i64,
	ratePerSecond: f64,
	amount: f64,
) -> bool {
	rate := max(ratePerSecond, 1)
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
	if bucket.tokens < amount {
		return false
	}
	bucket.tokens -= amount
	return true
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
	counters:          VideoRelayStreamCounters,
	viewers:           [dynamic]VideoRelayViewer,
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

@(private = "file")
VideoRelay__freeRoom :: proc(room: ^VideoRelayRoom) {
	for &stream in room.streams {
		delete(stream.viewers)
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
		VideoRelay__freeRoom(room)
	}
	clear(&relay.rooms)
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
			delete(stream.viewers)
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
	}
	if len(room.members) == 0 {
		VideoRelay__freeRoom(room)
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

// Replaces roomId's video route with msg's. Members without a video session (a peer that
// disconnected after the router built the route) are skipped, and so are their streams and
// viewer entries. A member that was in another room's route leaves it. A stream listed again with
// the same sender, kind and streamSessionId keeps its byte bucket, ingress accounting and
// counters, and each viewer listed again keeps its keyframe gate and frame decisions with the new
// layer cap; a new viewer starts gated.
VideoRelay_applyRoute :: proc(relay: ^VideoRelay, msg: NetworkVideoRoute) {
	if msg.roomId <= 0 {
		return
	}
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
		VideoRelay__freeRoom(previous)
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
		VideoRelay__freeRoom(room)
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
		if hadPrevious {
			if old := VideoRelay__findStream(previous, source.senderPeerId, source.kind);
			   old != nil && old.streamSessionId == source.streamSessionId {
				viewers := stream.viewers
				stream = old^
				stream.viewers = viewers
				stream.senderUserId = source.senderUserId
				stream.codec = source.codec
				stream.maxBytesPerSecond = source.maxBytesPerSecond
				stream.statsSlot = source.statsSlot
				if old.counters.generation != source.statsGeneration {
					stream.counters = {generation = source.statsGeneration}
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
	// So a new stream's generation reaches its slot even before its first fragment.
	relay.statsDirty = true
}

@(private = "file")
VideoRelay__drop :: proc(relay: ^VideoRelay, reason: VideoRelayDropReason) {
	relay.stats.drops[reason] += 1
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
		VideoRelay__drop(relay, .NotInRoom)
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
		VideoRelay__drop(relay, .RateLimited)
		return
	}
	if !VideoTokenBucket_take(
		&sender.byteBucket,
		now,
		f64(relay.config.maxKbpsPerSession) * 1000 / 8,
		f64(len(datagram)),
	) {
		VideoRelay__drop(relay, .ByteLimited)
		return
	}

	plaintextLength, openResult := common.openVideoDatagram(
		&sender.receive,
		sender.sessionID,
		datagram,
		relay.plaintext[:],
	)
	switch openResult {
	case .Ok:
	case .Malformed:
		VideoRelay__drop(relay, .Malformed)
		return
	case .Replayed:
		VideoRelay__drop(relay, .Replayed)
		return
	case .TooOld:
		VideoRelay__drop(relay, .TooOld)
		return
	case .BadTag:
		VideoRelay__drop(relay, .BadTag)
		return
	case .Inactive:
		VideoRelay__drop(relay, .Inactive)
		return
	}

	fragment, decodeResult := common.decodeClientVideoFragment(
		relay.plaintext[:plaintextLength],
	)
	switch decodeResult {
	case .Ok:
	case .Truncated, .EmptyPayload, .PayloadTooLarge, .BadFragmentIndex:
		VideoRelay__drop(relay, .MalformedFragment)
		return
	case .UnknownKind:
		VideoRelay__drop(relay, .UnknownKind)
		return
	case .UnknownCodec:
		VideoRelay__drop(relay, .UnknownCodec)
		return
	}
	// A fragment sent before a room switch must not leak into the new room.
	if int(fragment.roomId) != sender.roomId {
		VideoRelay__drop(relay, .WrongRoom)
		return
	}
	stream := VideoRelay__findStream(room, peerId, fragment.kind)
	if stream == nil {
		VideoRelay__drop(relay, .NoStream)
		return
	}
	if fragment.codec != stream.codec {
		VideoRelay__drop(relay, .WrongCodec)
		return
	}
	sealedFlag := fragment.flags & common.VIDEO_FRAGMENT_FLAG_SEALED != 0
	if room.encrypted {
		if !sealedFlag ||
		   (fragment.fragmentIndex == 0 && !common.videoFragmentLooksSealed(fragment.payload)) {
			VideoRelay__drop(relay, .NotSealed)
			return
		}
	} else if sealedFlag {
		VideoRelay__drop(relay, .UnexpectedSeal)
		return
	}
	if !VideoTokenBucket_take(
		&stream.bucket,
		now,
		f64(stream.maxBytesPerSecond),
		f64(len(fragment.payload)),
	) {
		VideoRelay__drop(relay, .StreamRateLimited)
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
		VideoRelay__drop(relay, .MalformedFragment)
		return
	}

	for &viewer in stream.viewers {
		if viewer.peerId == peerId {
			continue // never echo a fragment to its sender
		}
		if !VideoRelayViewer__decide(&viewer, fragment, newFrame, &relay.stats) {
			continue
		}
		recipient, recipientOK := relay.peers[viewer.peerId]
		if !recipientOK || recipient.roomId != sender.roomId {
			continue
		}
		sealedLength, sealOK := common.sealVideoDatagram(
			&recipient.send,
			recipient.sessionID,
			relay.plaintext[:outgoingLength],
			relay.sealed[:],
		)
		if !sealOK || !relay.send(relay.userData, viewer.peerId, relay.sealed[:sealedLength]) {
			relay.stats.sendFailures += 1
			continue
		}
		relay.stats.datagramsOut += 1
		relay.stats.bytesOut += u64(sealedLength)
		stream.counters.fragmentsOut += 1
		stream.counters.bytesOut += u64(sealedLength)
	}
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
	sync.atomic_store_explicit(&destination.gateSkips, stats.gateSkips, .Relaxed)
	sync.atomic_store_explicit(&destination.layerSkips, stats.layerSkips, .Relaxed)
	for reason in VideoRelayDropReason {
		sync.atomic_store_explicit(&destination.drops[reason], stats.drops[reason], .Relaxed)
	}
}

VideoRelayStats_load :: proc(source: ^VideoRelayStats) -> VideoRelayStats {
	stats: VideoRelayStats
	stats.datagramsIn = sync.atomic_load_explicit(&source.datagramsIn, .Relaxed)
	stats.fragmentsAccepted = sync.atomic_load_explicit(&source.fragmentsAccepted, .Relaxed)
	stats.datagramsOut = sync.atomic_load_explicit(&source.datagramsOut, .Relaxed)
	stats.bytesOut = sync.atomic_load_explicit(&source.bytesOut, .Relaxed)
	stats.sendFailures = sync.atomic_load_explicit(&source.sendFailures, .Relaxed)
	stats.gateSkips = sync.atomic_load_explicit(&source.gateSkips, .Relaxed)
	stats.layerSkips = sync.atomic_load_explicit(&source.layerSkips, .Relaxed)
	for reason in VideoRelayDropReason {
		stats.drops[reason] = sync.atomic_load_explicit(&source.drops[reason], .Relaxed)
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
		for stream in room.streams {
			VideoRelayStreamCounters_publish(&streams[stream.statsSlot], stream.counters)
		}
	}
}
