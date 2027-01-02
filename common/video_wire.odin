package common

import "core:encoding/endian"

// Video fragments (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md 2.2, V13-V14,
// V17). These are the bytes sealed inside a video datagram (sealVideoDatagram/openVideoDatagram)
// on ENet channel 3, camera and screen alike. Each encoded frame (in an encrypted room, the
// whole frame sealed end to end first: video_e2ee.odin) is cut into fragments of at most
// VIDEO_FRAGMENT_PAYLOAD_MAX bytes, each its own unsequenced datagram; the server forwards them
// without reassembling, and the receiver reassembles. Binary and never CBOR, like voice frames,
// and decoded without allocating. All integers are little-endian.
//
//   ClientVideoFragment (client -> server)    ServerVideoFragment (server -> client)
//   offset size field                         offset size field
//   0      4    roomId         u32            0      4    roomId         u32
//                                             4      4    senderUserId   u32
//   4      1    kind           u8             8      1    kind           u8
//   5      1    flags          u8             9      1    flags          u8
//   6      1    layer          u8             10     1    layer          u8
//   7      1    codec          u8             11     1    codec          u8
//   8      4    frameNumber    u32            12     4    frameNumber    u32
//   12     2    fragmentIndex  u16            16     2    fragmentIndex  u16
//   14     2    fragmentCount  u16            18     2    fragmentCount  u16
//   16     4    timestamp      u32            20     4    timestamp      u32
//   20     m    payload (1..1200 bytes)       24     m    payload (1..1200 bytes)
//
// - kind: VideoStreamKind (Camera 0, Screen 1, ScreenSound 2). codec: VideoCodec (VP9 1, Opus 2).
//   Only pictures with VP9 and sound with Opus are valid.
// - layer: the temporal layer ID in bits 0..2 and the spatial layer ID in bits 3..5 (always 0
//   this round); bits 6..7 are zero.
// - frameNumber counts the frames of one stream run (one streamSessionId) from 0 and never
//   wraps: the sender ends the stream before it would.
// - fragmentCount is 1..VIDEO_FRAME_FRAGMENTS_MAX, fragmentIndex < fragmentCount, and every
//   fragment of a frame carries the same header except fragmentIndex.
// - timestamp is the capture time on a 90 kHz clock.
//
// The sound of a shared screen (protocol 61, #226, docs/plan/2027-01-02-shared-sound.md 2) is a
// stream of its own, and its fragments are stricter:
// - A frame is one Opus packet of 20 ms, at most VIDEO_SOUND_PACKET_MAX_BYTES, or the same sealed,
//   and always one fragment (index 0 of 1).
// - layer is 0, and every flag but SEALED and RESENT is refused, those without a name too.
// - frameNumber is one more for each frame that is sent, so a silence makes no gap in it. The gap
//   is in timestamp, which is that of the frame's first sample.
// - The sender sends each frame twice (S19): the same bytes again, without a mark. The relay
//   forwards the one that comes first.
//
// There is no length field: the payload runs to the end of the plaintext, whose length the AEAD
// authenticates. The header is in clear to the server (V17), so the relay can select layers and
// gate on keyframes; in encrypted rooms the frame seal's AAD binds it end to end.

// Flag bits. Readers test single bits and ignore unknown ones; decoders keep the byte as sent. Of
// ScreenSound they refuse unknown ones.
VIDEO_FRAGMENT_FLAG_KEYFRAME :: u8(1 << 0) // on every fragment of a keyframe
// A frame that depends only on the base layer, where a viewer may move up a temporal layer.
VIDEO_FRAGMENT_FLAG_LAYER_SYNC :: u8(1 << 1)
VIDEO_FRAGMENT_FLAG_DISCARDABLE :: u8(1 << 2) // no later frame references this one
// End-to-end sealed (video_e2ee.odin): set on every fragment in encrypted rooms, never in others.
// The only flag the frame seal's AAD leaves out, because the seal itself decides it.
VIDEO_FRAGMENT_FLAG_SEALED :: u8(1 << 3)
// Set by the relay on a fragment it sends again for a ServerVideoFragment's viewer that asked
// (VideoNack, protocol 44), and only there: the relay clears it on what a sender sends. It tells
// the viewer a repair from a late original, which its loss count and round trip measurement need.
// The viewer clears it before it uses the header, so the frame seal's AAD never holds it.
VIDEO_FRAGMENT_FLAG_RESENT :: u8(1 << 4)

// The largest payload one fragment carries. A server datagram is then at most
// VIDEO_DATAGRAM_OVERHEAD + 24 + 1200 = 1249 bytes, under ENet's 1392-byte MTU with room for its
// own headers, so ENet never fragments video (and never turns it reliable).
VIDEO_FRAGMENT_PAYLOAD_MAX :: 1200
// The most fragments a frame may have, so a frame is at most VIDEO_FRAME_MAX_BYTES (1 MiB).
VIDEO_FRAME_FRAGMENTS_MAX :: 874
VIDEO_FRAME_MAX_BYTES :: 1024 * 1024
#assert(VIDEO_FRAME_FRAGMENTS_MAX * VIDEO_FRAGMENT_PAYLOAD_MAX >= VIDEO_FRAME_MAX_BYTES)
#assert((VIDEO_FRAME_FRAGMENTS_MAX - 1) * VIDEO_FRAGMENT_PAYLOAD_MAX < VIDEO_FRAME_MAX_BYTES)

// The sound of a shared screen: 20 ms in each frame, and the largest Opus packet one may hold.
VIDEO_SOUND_FRAMES_PER_SECOND :: 50
VIDEO_SOUND_PACKET_MAX_BYTES :: 700
#assert(
	VIDEO_SETTINGS_SOUND_KBPS_MAX * 1000 / 8 / VIDEO_SOUND_FRAMES_PER_SECOND <=
	VIDEO_SOUND_PACKET_MAX_BYTES,
)
#assert(VIDEO_SOUND_PACKET_MAX_BYTES + VIDEO_E2EE_OVERHEAD <= VIDEO_FRAGMENT_PAYLOAD_MAX)

CLIENT_VIDEO_FRAGMENT_HEADER_SIZE :: 20
SERVER_VIDEO_FRAGMENT_HEADER_SIZE :: 24
// Where the flags are in an encoded ServerVideoFragment (the relay marks its cached copies).
SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET :: 9
CLIENT_VIDEO_FRAGMENT_MAX_SIZE :: CLIENT_VIDEO_FRAGMENT_HEADER_SIZE + VIDEO_FRAGMENT_PAYLOAD_MAX
SERVER_VIDEO_FRAGMENT_MAX_SIZE :: SERVER_VIDEO_FRAGMENT_HEADER_SIZE + VIDEO_FRAGMENT_PAYLOAD_MAX
// Largest sealed video datagram in either direction (1249 bytes), for sizing fixed buffers.
VIDEO_DATAGRAM_MAX_SIZE :: VIDEO_DATAGRAM_OVERHEAD + SERVER_VIDEO_FRAGMENT_MAX_SIZE

// The capture clock fragments carry, as in RTP video.
VIDEO_TIMESTAMP_RATE :: 90_000

// Layer byte layout (bits 0..2 temporal, 3..5 spatial).
VIDEO_LAYER_TEMPORAL_MASK :: u8(0x07)
VIDEO_LAYER_SPATIAL_SHIFT :: 3
VIDEO_LAYER_ID_MAX :: 7

// Which source a stream comes from (V1). The value is the wire's, in fragments and in every
// video control payload; pinned in protocol_test.odin.
VideoStreamKind :: enum u8 {
	Camera      = 0,
	Screen      = 1,
	// The sound of a shared screen (protocol 61, #226): beside the same user's Screen stream only,
	// and it ends with that.
	ScreenSound = 2,
}

// The codec of a stream's frames (V2). On the wire so another codec can be added without a new
// frame layout; pinned in protocol_test.odin. 0 is never a codec.
VideoCodec :: enum u8 {
	VP9  = 1,
	Opus = 2, // ScreenSound only
}

// Names one run of a stream (section 1): 16 random bytes the sender picks on every start, so a
// restarted stream never reuses an encryption key and nonce (video_e2ee.odin) and viewers can
// discard fragments of an earlier run. Carried in ClientVideoStart and VideoStreamInfo.
VIDEO_STREAM_SESSION_ID_SIZE :: 16
VideoStreamSessionID :: [VIDEO_STREAM_SESSION_ID_SIZE]u8

// A fresh random stream session ID.
generateVideoStreamSessionID :: proc() -> (id: VideoStreamSessionID, ok: bool) {
	if !generateRandomBytes(id[:]) {
		return {}, false
	}
	return id, true
}

videoStreamKindIsKnown :: proc(kind: VideoStreamKind) -> bool {
	return kind == .Camera || kind == .Screen || kind == .ScreenSound
}

// Whether a stream of kind may have codec: pictures VP9, sound Opus. false for an unknown kind.
videoKindTakesCodec :: proc(kind: VideoStreamKind, codec: VideoCodec) -> bool {
	switch kind {
	case .Camera, .Screen:
		return codec == .VP9
	case .ScreenSound:
		return codec == .Opus
	}
	return false
}

// The layer byte for a temporal and a spatial layer ID, each 0..VIDEO_LAYER_ID_MAX.
makeVideoLayer :: proc(temporalID: u8, spatialID: u8) -> u8 {
	return (temporalID & VIDEO_LAYER_TEMPORAL_MASK) |
		((spatialID & VIDEO_LAYER_TEMPORAL_MASK) << VIDEO_LAYER_SPATIAL_SHIFT)
}

videoLayerTemporalID :: proc(layer: u8) -> u8 {
	return layer & VIDEO_LAYER_TEMPORAL_MASK
}

videoLayerSpatialID :: proc(layer: u8) -> u8 {
	return (layer >> VIDEO_LAYER_SPATIAL_SHIFT) & VIDEO_LAYER_TEMPORAL_MASK
}

// payload borrows the buffer the fragment was decoded from (or will be encoded from): it is only
// valid while that buffer is, and must be copied to outlive it.
ClientVideoFragment :: struct {
	roomId:        u32,
	kind:          VideoStreamKind,
	flags:         u8,
	layer:         u8,
	codec:         VideoCodec,
	frameNumber:   u32,
	fragmentIndex: u16,
	fragmentCount: u16,
	timestamp:     u32,
	payload:       []u8,
}

// payload borrows the buffer the fragment was decoded from; see ClientVideoFragment. The relay
// copies every field but senderUserId from the sender's ClientVideoFragment unchanged.
ServerVideoFragment :: struct {
	roomId:        u32,
	senderUserId:  u32,
	kind:          VideoStreamKind,
	flags:         u8,
	layer:         u8,
	codec:         VideoCodec,
	frameNumber:   u32,
	fragmentIndex: u16,
	fragmentCount: u16,
	timestamp:     u32,
	payload:       []u8,
}

// Why a fragment failed to decode. The relay counts drops by reason.
VideoFragmentDecodeResult :: enum u8 {
	Ok,
	Truncated, // shorter than the header
	EmptyPayload, // a header and no payload bytes
	PayloadTooLarge, // more than VIDEO_FRAGMENT_PAYLOAD_MAX payload bytes
	// fragmentCount is 0 or over VIDEO_FRAME_FRAGMENTS_MAX, or fragmentIndex >= fragmentCount
	BadFragmentIndex,
	UnknownKind, // not a VideoStreamKind
	UnknownCodec, // a codec that streams of this kind do not have
	BadSoundHeader, // ScreenSound with a layer, or with a flag other than SEALED and RESENT
}

// The checks every fragment passes, in the order decode reports them after the length.
@(private = "file")
videoFragmentCheck :: proc(
	payloadLength: int,
	fragmentIndex: u16,
	fragmentCount: u16,
	kind: u8,
	codec: u8,
	flags: u8,
	layer: u8,
) -> VideoFragmentDecodeResult {
	if payloadLength == 0 {
		return .EmptyPayload
	}
	if payloadLength > VIDEO_FRAGMENT_PAYLOAD_MAX {
		return .PayloadTooLarge
	}
	if fragmentCount == 0 ||
	   int(fragmentCount) > VIDEO_FRAME_FRAGMENTS_MAX ||
	   fragmentIndex >= fragmentCount {
		return .BadFragmentIndex
	}
	if !videoStreamKindIsKnown(VideoStreamKind(kind)) {
		return .UnknownKind
	}
	if !videoKindTakesCodec(VideoStreamKind(kind), VideoCodec(codec)) {
		return .UnknownCodec
	}
	if VideoStreamKind(kind) == .ScreenSound {
		return videoSoundFragmentCheck(payloadLength, fragmentCount, flags, layer)
	}
	return .Ok
}

// What ScreenSound asks of a fragment on top of that.
@(private = "file")
videoSoundFragmentCheck :: proc(
	payloadLength: int,
	fragmentCount: u16,
	flags: u8,
	layer: u8,
) -> VideoFragmentDecodeResult {
	SOUND_FLAGS :: VIDEO_FRAGMENT_FLAG_SEALED | VIDEO_FRAGMENT_FLAG_RESENT
	longest := VIDEO_SOUND_PACKET_MAX_BYTES
	if flags & VIDEO_FRAGMENT_FLAG_SEALED != 0 {
		longest += VIDEO_E2EE_OVERHEAD
	}
	switch {
	case fragmentCount != 1:
		return .BadFragmentIndex
	case payloadLength > longest:
		return .PayloadTooLarge
	case layer != 0 || flags &~ SOUND_FLAGS != 0:
		return .BadSoundHeader
	}
	return .Ok
}

// Writes fragment into dst and returns the byte count. Fails, writing nothing, when the fragment
// would not decode (VideoFragmentDecodeResult), or when dst is shorter than
// CLIENT_VIDEO_FRAGMENT_HEADER_SIZE + len(payload). Allocates nothing. dst may overlap
// fragment.payload: the payload is moved before the header is written.
encodeClientVideoFragment :: proc(fragment: ClientVideoFragment, dst: []u8) -> (n: int, ok: bool) {
	check := videoFragmentCheck(
		len(fragment.payload),
		fragment.fragmentIndex,
		fragment.fragmentCount,
		u8(fragment.kind),
		u8(fragment.codec),
		fragment.flags,
		fragment.layer,
	)
	if check != .Ok {
		return 0, false
	}
	total := CLIENT_VIDEO_FRAGMENT_HEADER_SIZE + len(fragment.payload)
	if len(dst) < total {
		return 0, false
	}

	copy(dst[CLIENT_VIDEO_FRAGMENT_HEADER_SIZE:total], fragment.payload)
	endian.unchecked_put_u32le(dst[0:4], fragment.roomId)
	dst[4] = u8(fragment.kind)
	dst[5] = fragment.flags
	dst[6] = fragment.layer
	dst[7] = u8(fragment.codec)
	endian.unchecked_put_u32le(dst[8:12], fragment.frameNumber)
	endian.unchecked_put_u16le(dst[12:14], fragment.fragmentIndex)
	endian.unchecked_put_u16le(dst[14:16], fragment.fragmentCount)
	endian.unchecked_put_u32le(dst[16:20], fragment.timestamp)
	return total, true
}

// Reads a ClientVideoFragment from data. Allocates nothing: fragment.payload is a slice of data,
// valid only while data is.
decodeClientVideoFragment :: proc(
	data: []u8,
) -> (
	fragment: ClientVideoFragment,
	result: VideoFragmentDecodeResult,
) {
	if len(data) < CLIENT_VIDEO_FRAGMENT_HEADER_SIZE {
		return {}, .Truncated
	}
	fragmentIndex := endian.unchecked_get_u16le(data[12:14])
	fragmentCount := endian.unchecked_get_u16le(data[14:16])
	result = videoFragmentCheck(
		len(data) - CLIENT_VIDEO_FRAGMENT_HEADER_SIZE,
		fragmentIndex,
		fragmentCount,
		data[4],
		data[7],
		data[5],
		data[6],
	)
	if result != .Ok {
		return {}, result
	}

	fragment = ClientVideoFragment {
		roomId        = endian.unchecked_get_u32le(data[0:4]),
		kind          = VideoStreamKind(data[4]),
		flags         = data[5],
		layer         = data[6],
		codec         = VideoCodec(data[7]),
		frameNumber   = endian.unchecked_get_u32le(data[8:12]),
		fragmentIndex = fragmentIndex,
		fragmentCount = fragmentCount,
		timestamp     = endian.unchecked_get_u32le(data[16:20]),
		payload       = data[CLIENT_VIDEO_FRAGMENT_HEADER_SIZE:],
	}
	return fragment, .Ok
}

// Writes fragment into dst; the same rules as encodeClientVideoFragment, with
// SERVER_VIDEO_FRAGMENT_HEADER_SIZE. The relay can decode a ClientVideoFragment and encode the
// ServerVideoFragment into the same buffer.
encodeServerVideoFragment :: proc(fragment: ServerVideoFragment, dst: []u8) -> (n: int, ok: bool) {
	check := videoFragmentCheck(
		len(fragment.payload),
		fragment.fragmentIndex,
		fragment.fragmentCount,
		u8(fragment.kind),
		u8(fragment.codec),
		fragment.flags,
		fragment.layer,
	)
	if check != .Ok {
		return 0, false
	}
	total := SERVER_VIDEO_FRAGMENT_HEADER_SIZE + len(fragment.payload)
	if len(dst) < total {
		return 0, false
	}

	copy(dst[SERVER_VIDEO_FRAGMENT_HEADER_SIZE:total], fragment.payload)
	endian.unchecked_put_u32le(dst[0:4], fragment.roomId)
	endian.unchecked_put_u32le(dst[4:8], fragment.senderUserId)
	dst[8] = u8(fragment.kind)
	dst[SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET] = fragment.flags
	dst[10] = fragment.layer
	dst[11] = u8(fragment.codec)
	endian.unchecked_put_u32le(dst[12:16], fragment.frameNumber)
	endian.unchecked_put_u16le(dst[16:18], fragment.fragmentIndex)
	endian.unchecked_put_u16le(dst[18:20], fragment.fragmentCount)
	endian.unchecked_put_u32le(dst[20:24], fragment.timestamp)
	return total, true
}

// Reads a ServerVideoFragment from data. Allocates nothing: fragment.payload is a slice of data,
// valid only while data is.
decodeServerVideoFragment :: proc(
	data: []u8,
) -> (
	fragment: ServerVideoFragment,
	result: VideoFragmentDecodeResult,
) {
	if len(data) < SERVER_VIDEO_FRAGMENT_HEADER_SIZE {
		return {}, .Truncated
	}
	fragmentIndex := endian.unchecked_get_u16le(data[16:18])
	fragmentCount := endian.unchecked_get_u16le(data[18:20])
	result = videoFragmentCheck(
		len(data) - SERVER_VIDEO_FRAGMENT_HEADER_SIZE,
		fragmentIndex,
		fragmentCount,
		data[8],
		data[11],
		data[SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET],
		data[10],
	)
	if result != .Ok {
		return {}, result
	}

	fragment = ServerVideoFragment {
		roomId        = endian.unchecked_get_u32le(data[0:4]),
		senderUserId  = endian.unchecked_get_u32le(data[4:8]),
		kind          = VideoStreamKind(data[8]),
		flags         = data[SERVER_VIDEO_FRAGMENT_FLAGS_OFFSET],
		layer         = data[10],
		codec         = VideoCodec(data[11]),
		frameNumber   = endian.unchecked_get_u32le(data[12:16]),
		fragmentIndex = fragmentIndex,
		fragmentCount = fragmentCount,
		timestamp     = endian.unchecked_get_u32le(data[20:24]),
		payload       = data[SERVER_VIDEO_FRAGMENT_HEADER_SIZE:],
	}
	return fragment, .Ok
}

// The ServerVideoFragment the relay forwards for a sender's fragment: every field unchanged,
// senderUserId added. payload borrows fragment.payload.
serverVideoFragmentFromClient :: proc(
	fragment: ClientVideoFragment,
	senderUserId: u32,
) -> ServerVideoFragment {
	return ServerVideoFragment {
		roomId = fragment.roomId,
		senderUserId = senderUserId,
		kind = fragment.kind,
		flags = fragment.flags,
		layer = fragment.layer,
		codec = fragment.codec,
		frameNumber = fragment.frameNumber,
		fragmentIndex = fragment.fragmentIndex,
		fragmentCount = fragment.fragmentCount,
		timestamp = fragment.timestamp,
		payload = fragment.payload,
	}
}

// How many fragments a frame of frameBytes needs: 1..VIDEO_FRAME_FRAGMENTS_MAX, or ok false for
// an empty frame or one over VIDEO_FRAME_MAX_BYTES.
videoFrameFragmentCount :: proc(frameBytes: int) -> (count: int, ok: bool) {
	if frameBytes <= 0 || frameBytes > VIDEO_FRAME_MAX_BYTES {
		return 0, false
	}
	return (frameBytes + VIDEO_FRAGMENT_PAYLOAD_MAX - 1) / VIDEO_FRAGMENT_PAYLOAD_MAX, true
}

// ── Asking for lost fragments again (protocol 44, #223) ──
//
// A VideoNack names fragments of one stream this viewer is missing. It is the plaintext of a
// video datagram of its own kind (VIDEO_DATAGRAM_KIND_NACK, client -> server only), so it goes
// straight to the relay that holds the fragments: no router hop, and no waiting behind a control
// packet that is itself being resent. It is as unreliable as the fragments; a lost one is
// covered by the next try. The relay answers with the fragments it still has, each a new datagram
// with VIDEO_FRAGMENT_FLAG_RESENT, and says nothing about the rest.
//
//   VideoNack (client -> server)
//   offset size field
//   0      4    roomId         u32
//   4      4    senderUserId   u32   whose stream
//   8      1    kind           u8    VideoStreamKind
//   9      1    entryCount     u8    1..VIDEO_NACK_ENTRIES_MAX
//   10     13*n entries: frameNumber u32, block u8, mask u64
//
// An entry covers VIDEO_NACK_BLOCK_FRAGMENTS consecutive fragments of a frame: bit i of mask is
// fragment block * 64 + i. A mask is never 0. A viewer that saw nothing of a frame does not know
// how many fragments it has and asks for block 0 with every bit set; bits past the frame's last
// fragment mean nothing.

VIDEO_NACK_BLOCK_FRAGMENTS :: 64
VIDEO_NACK_BLOCKS_MAX ::
	(VIDEO_FRAME_FRAGMENTS_MAX + VIDEO_NACK_BLOCK_FRAGMENTS - 1) / VIDEO_NACK_BLOCK_FRAGMENTS
VIDEO_NACK_ENTRIES_MAX :: 16
// The most NACKs a session may send a second, for all its streams together: the relay drops the
// rest unopened, and the client stays under it.
VIDEO_NACKS_PER_SECOND :: 300
VIDEO_NACK_HEADER_SIZE :: 10
VIDEO_NACK_ENTRY_SIZE :: 13
VIDEO_NACK_MAX_SIZE :: VIDEO_NACK_HEADER_SIZE + VIDEO_NACK_ENTRIES_MAX * VIDEO_NACK_ENTRY_SIZE
VIDEO_NACK_DATAGRAM_MAX_SIZE :: VIDEO_DATAGRAM_OVERHEAD + VIDEO_NACK_MAX_SIZE

VideoNackEntry :: struct {
	frameNumber: u32,
	block:       u8,
	mask:        u64,
}

VideoNack :: struct {
	roomId:       u32,
	senderUserId: u32,
	kind:         VideoStreamKind,
	entryCount:   int,
	entries:      [VIDEO_NACK_ENTRIES_MAX]VideoNackEntry,
}

// Adds one missing fragment, into the last entry when that covers it. Returns false when the
// NACK is full. Callers add a frame's fragments in order, so they share entries.
VideoNack_add :: proc(nack: ^VideoNack, frameNumber: u32, fragmentIndex: int) -> bool {
	block := u8(fragmentIndex / VIDEO_NACK_BLOCK_FRAGMENTS)
	bit := u64(1) << uint(fragmentIndex % VIDEO_NACK_BLOCK_FRAGMENTS)
	if nack.entryCount > 0 {
		last := &nack.entries[nack.entryCount - 1]
		if last.frameNumber == frameNumber && last.block == block {
			last.mask |= bit
			return true
		}
	}
	return VideoNack_addMask(nack, frameNumber, block, bit)
}

// Adds a whole entry. Returns false when the NACK is full.
VideoNack_addMask :: proc(nack: ^VideoNack, frameNumber: u32, block: u8, mask: u64) -> bool {
	if nack.entryCount >= VIDEO_NACK_ENTRIES_MAX {
		return false
	}
	nack.entries[nack.entryCount] = {frameNumber, block, mask}
	nack.entryCount += 1
	return true
}

@(private = "file")
videoNackEntryIsValid :: proc(entry: VideoNackEntry) -> bool {
	return int(entry.block) < VIDEO_NACK_BLOCKS_MAX && entry.mask != 0
}

// Writes nack into dst and returns the byte count. Fails, writing nothing, when it would not
// decode or dst is too short. Allocates nothing.
encodeVideoNack :: proc(nack: VideoNack, dst: []u8) -> (n: int, ok: bool) {
	if nack.entryCount < 1 ||
	   nack.entryCount > VIDEO_NACK_ENTRIES_MAX ||
	   !videoStreamKindIsKnown(nack.kind) {
		return 0, false
	}
	total := VIDEO_NACK_HEADER_SIZE + nack.entryCount * VIDEO_NACK_ENTRY_SIZE
	if len(dst) < total {
		return 0, false
	}
	for index in 0 ..< nack.entryCount {
		if !videoNackEntryIsValid(nack.entries[index]) {
			return 0, false
		}
	}

	endian.unchecked_put_u32le(dst[0:4], nack.roomId)
	endian.unchecked_put_u32le(dst[4:8], nack.senderUserId)
	dst[8] = u8(nack.kind)
	dst[9] = u8(nack.entryCount)
	for index in 0 ..< nack.entryCount {
		entry := nack.entries[index]
		start := VIDEO_NACK_HEADER_SIZE + index * VIDEO_NACK_ENTRY_SIZE
		endian.unchecked_put_u32le(dst[start:start + 4], entry.frameNumber)
		dst[start + 4] = entry.block
		endian.unchecked_put_u64le(dst[start + 5:start + 13], entry.mask)
	}
	return total, true
}

// Reads a VideoNack. Anything but exactly the announced entries, each with a block a frame can
// have and a mask that asks for something, is refused whole. Allocates nothing.
decodeVideoNack :: proc(data: []u8) -> (nack: VideoNack, ok: bool) {
	if len(data) < VIDEO_NACK_HEADER_SIZE {
		return {}, false
	}
	count := int(data[9])
	if count < 1 ||
	   count > VIDEO_NACK_ENTRIES_MAX ||
	   len(data) != VIDEO_NACK_HEADER_SIZE + count * VIDEO_NACK_ENTRY_SIZE ||
	   !videoStreamKindIsKnown(VideoStreamKind(data[8])) {
		return {}, false
	}
	nack.roomId = endian.unchecked_get_u32le(data[0:4])
	nack.senderUserId = endian.unchecked_get_u32le(data[4:8])
	nack.kind = VideoStreamKind(data[8])
	nack.entryCount = count
	for index in 0 ..< count {
		start := VIDEO_NACK_HEADER_SIZE + index * VIDEO_NACK_ENTRY_SIZE
		entry := VideoNackEntry {
			frameNumber = endian.unchecked_get_u32le(data[start:start + 4]),
			block       = data[start + 4],
			mask        = endian.unchecked_get_u64le(data[start + 5:start + 13]),
		}
		if !videoNackEntryIsValid(entry) {
			return {}, false
		}
		nack.entries[index] = entry
	}
	return nack, true
}
