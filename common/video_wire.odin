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
// - kind: VideoStreamKind (Camera 0, Screen 1). codec: VideoCodec (VP9 1).
// - layer: the temporal layer ID in bits 0..2 and the spatial layer ID in bits 3..5 (always 0
//   this round); bits 6..7 are zero.
// - frameNumber counts the frames of one stream run (one streamSessionId) from 0 and never
//   wraps: the sender ends the stream before it would.
// - fragmentCount is 1..VIDEO_FRAME_FRAGMENTS_MAX, fragmentIndex < fragmentCount, and every
//   fragment of a frame carries the same header except fragmentIndex.
// - timestamp is the capture time on a 90 kHz clock.
//
// There is no length field: the payload runs to the end of the plaintext, whose length the AEAD
// authenticates. The header is in clear to the server (V17), so the relay can select layers and
// gate on keyframes; in encrypted rooms the frame seal's AAD binds it end to end.

// Flag bits. Readers test single bits and ignore unknown ones; decoders keep the byte as sent.
VIDEO_FRAGMENT_FLAG_KEYFRAME :: u8(1 << 0) // on every fragment of a keyframe
// A frame that depends only on the base layer, where a viewer may move up a temporal layer.
VIDEO_FRAGMENT_FLAG_LAYER_SYNC :: u8(1 << 1)
VIDEO_FRAGMENT_FLAG_DISCARDABLE :: u8(1 << 2) // no later frame references this one
// End-to-end sealed (video_e2ee.odin): set on every fragment in encrypted rooms, never in others.
// The only flag the frame seal's AAD leaves out, because the seal itself decides it.
VIDEO_FRAGMENT_FLAG_SEALED :: u8(1 << 3)

// The largest payload one fragment carries. A server datagram is then at most
// VIDEO_DATAGRAM_OVERHEAD + 24 + 1200 = 1249 bytes, under ENet's 1392-byte MTU with room for its
// own headers, so ENet never fragments video (and never turns it reliable).
VIDEO_FRAGMENT_PAYLOAD_MAX :: 1200
// The most fragments a frame may have, so a frame is at most VIDEO_FRAME_MAX_BYTES (1 MiB).
VIDEO_FRAME_FRAGMENTS_MAX :: 874
VIDEO_FRAME_MAX_BYTES :: 1024 * 1024
#assert(VIDEO_FRAME_FRAGMENTS_MAX * VIDEO_FRAGMENT_PAYLOAD_MAX >= VIDEO_FRAME_MAX_BYTES)
#assert((VIDEO_FRAME_FRAGMENTS_MAX - 1) * VIDEO_FRAGMENT_PAYLOAD_MAX < VIDEO_FRAME_MAX_BYTES)

CLIENT_VIDEO_FRAGMENT_HEADER_SIZE :: 20
SERVER_VIDEO_FRAGMENT_HEADER_SIZE :: 24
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
	Camera = 0,
	Screen = 1,
}

// The codec of a stream's frames (V2). On the wire so another codec can be added without a new
// frame layout; pinned in protocol_test.odin. 0 is never a codec.
VideoCodec :: enum u8 {
	VP9 = 1,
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
	return kind == .Camera || kind == .Screen
}

videoCodecIsKnown :: proc(codec: VideoCodec) -> bool {
	return codec == .VP9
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
	UnknownKind, // a kind other than Camera or Screen
	UnknownCodec, // a codec other than VP9
}

// The checks every fragment passes, in the order decode reports them after the length.
@(private = "file")
videoFragmentCheck :: proc(
	payloadLength: int,
	fragmentIndex: u16,
	fragmentCount: u16,
	kind: u8,
	codec: u8,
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
	if !videoCodecIsKnown(VideoCodec(codec)) {
		return .UnknownCodec
	}
	return .Ok
}

// Writes fragment into dst and returns the byte count. Fails, writing nothing, when the fragment
// would not decode (an empty or oversized payload, a bad index or count, an unknown kind or
// codec), or when dst is shorter than CLIENT_VIDEO_FRAGMENT_HEADER_SIZE + len(payload).
// Allocates nothing. dst may overlap fragment.payload: the payload is moved before the header is
// written.
encodeClientVideoFragment :: proc(fragment: ClientVideoFragment, dst: []u8) -> (n: int, ok: bool) {
	check := videoFragmentCheck(
		len(fragment.payload),
		fragment.fragmentIndex,
		fragment.fragmentCount,
		u8(fragment.kind),
		u8(fragment.codec),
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
	dst[9] = fragment.flags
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
	)
	if result != .Ok {
		return {}, result
	}

	fragment = ServerVideoFragment {
		roomId        = endian.unchecked_get_u32le(data[0:4]),
		senderUserId  = endian.unchecked_get_u32le(data[4:8]),
		kind          = VideoStreamKind(data[8]),
		flags         = data[9],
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
