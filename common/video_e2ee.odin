package common

import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:crypto/hkdf"
import "core:encoding/endian"

// End-to-end encrypted video frames (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md
// section 6, V16-V17).
//
// In an encrypted room each encoded frame is sealed once, whole, and then cut into fragments
// (video_wire.odin); every fragment carries VIDEO_FRAGMENT_FLAG_SEALED. The relay forwards the
// fragments unchanged and cannot read the frame; it checks only the flag and that the first
// fragment's payload starts with the version byte.
//
// Video key (V16): no envelope of its own. A sender derives each stream's key from its current
// E6 voice key (voice_e2ee.odin), so whoever holds the voice key can open the video:
//
//   videoKey = HKDF-SHA256(ikm = voiceKey (32), salt = streamSessionId (16),
//                          info = "haychat-video-key-v1" || kind (u8)), 32 bytes
//
// SealedVideoFrame, version 1:
//
//   offset size field
//   0      1    version = 1
//   1      1    keyId u8 = generation & 0xFF (the voice key's generation)
//   2      m    ciphertext: XChaCha20-Poly1305(videoKey, nonce, frame, AAD), m = len(frame)
//   2+m    16   tag
//
//   nonce = frameNumber (u32 LE) || 20 zero bytes
//   AAD   = "haychat-video-frame-v1" || serverIdentityPublicKey (32) || roomId (i64)
//           || senderUserId (i64) || epoch (i64) || voiceSessionId (16) || generation (u32)
//           || streamSessionId (16) || kind (u8) || codec (u8) || frameNumber (u32)
//           || timestamp (u32) || flags (u8, without SEALED) || layer (u8) || version (u8)
//           || keyId (u8): 128 bytes
//
// Nonces: frameNumber never repeats within a stream run (it counts from 0 and never wraps), and
// the derived key is unique per run (a fresh random streamSessionId on every start) and per
// voice key (a new generation on every engine open and rotation), so (key, nonce) never
// repeats. The kind in the info keeps a sender's camera and screen streams apart even if they
// shared a streamSessionId.
//
// Every clear fragment header field the relay reads is in the AAD except fragmentIndex and
// fragmentCount, which only place the bytes (a wrong placement fails the tag), and the SEALED
// flag, which the seal itself decides. So the server cannot change a frame's kind, codec,
// layer, keyframe or other flags, number or timestamp, or replay it in another stream, without
// the frame failing to open. Sizes, keyframes, layers and timing stay visible to it (V17).
//
// sealVideoFrame and openVideoFrame work in caller buffers and never allocate.

VIDEO_E2EE_VERSION :: u8(1)
VIDEO_E2EE_HEADER_SIZE :: 2
// Bytes a sealed frame adds to the encoded frame: version, keyId and the tag.
VIDEO_E2EE_OVERHEAD :: VIDEO_E2EE_HEADER_SIZE + E2EE_TAG_SIZE
// The largest encoded frame an encrypted room's encoder may produce, so the sealed frame still
// fits VIDEO_FRAME_MAX_BYTES.
VIDEO_E2EE_FRAME_MAX_BYTES :: VIDEO_FRAME_MAX_BYTES - VIDEO_E2EE_OVERHEAD
VIDEO_E2EE_NONCE_SIZE :: E2EE_NONCE_SIZE
VIDEO_KEY_SIZE :: E2EE_KEY_SIZE

VIDEO_FRAME_AAD_SIZE :: len(VIDEO_FRAME_AAD_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 + 8 +
	VOICE_SESSION_ID_SIZE + 4 + VIDEO_STREAM_SESSION_ID_SIZE + 1 + 1 + 4 + 4 + 1 + 1 + 1 + 1
VideoFrameAAD :: [VIDEO_FRAME_AAD_SIZE]u8

// A stream's derived key. Memory only, like the voice key it comes from: wiped when replaced or
// when the stream ends (VideoKey_wipe).
VideoKey :: distinct [VIDEO_KEY_SIZE]u8

// Everything a frame's AAD binds besides the seal's own version and keyId. The sender seals with
// its own fields; a viewer rebuilds them from the ServerVideoFragment headers (room, sender,
// kind, codec, frame number, timestamp, flags, layer), its verified epoch, the sender's voice
// key (session, generation) and the stream's streamSessionId from ServerVideoStreams.
VideoFrameAADFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	senderUserID:            int,
	epoch:                   int,
	voiceSessionID:          VoiceSessionID,
	generation:              u32,
	streamSessionID:         VideoStreamSessionID,
	kind:                    VideoStreamKind,
	codec:                   VideoCodec,
	frameNumber:             u32,
	timestamp:               u32,
	flags:                   u8, // VIDEO_FRAGMENT_FLAG_SEALED is left out of the AAD
	layer:                   u8,
}

VideoFrameSealResult :: enum u8 {
	Ok,
	BufferTooSmall, // dst cannot hold the result
	EmptyFrame, // seal: no frame bytes
	FrameTooLarge, // seal: more than VIDEO_E2EE_FRAME_MAX_BYTES
	Truncated, // open: not even the header, one byte and the tag
	UnsupportedVersion, // open: a version byte other than VIDEO_E2EE_VERSION
	WrongKeyID, // open: the keyId byte does not match the key's generation
	BadTag, // open: authentication failed
	BuffersOverlap, // dst overlaps the input
}

// Derives a stream's video key from the sender's voice key (V16). Allocates nothing.
deriveVideoKey :: proc(
	voiceKey: ^VoiceKey,
	streamSessionID: VideoStreamSessionID,
	kind: VideoStreamKind,
) -> VideoKey {
	salt := streamSessionID
	info: [len(VIDEO_KEY_INFO) + 1]u8
	copy(info[:], VIDEO_KEY_INFO)
	info[len(VIDEO_KEY_INFO)] = u8(kind)
	key: VideoKey
	hkdf.extract_and_expand(.SHA256, salt[:], voiceKey[:], info[:], key[:])
	return key
}

// The keyId a frame sealed under a voice key of generation carries.
videoKeyIDForGeneration :: proc(generation: u32) -> u8 {
	return u8(generation & 0xFF)
}

// The sealed frame's version and keyId without checking anything else, so a viewer can pick
// the voice key to derive from. ok is false for a frame shorter than the header.
peekVideoFrameHeader :: proc(sealed: []u8) -> (version: u8, keyID: u8, ok: bool) {
	if len(sealed) < VIDEO_E2EE_HEADER_SIZE {
		return 0, 0, false
	}
	return sealed[0], sealed[1], true
}

// Whether a frame's first fragment payload starts like a version 1 sealed frame: the relay's
// check (design 5.2 step 4). The relay sees only the first fragment's start, so this reads only
// the version byte; the length is the receiver's to check after reassembly.
videoFragmentLooksSealed :: proc(firstFragmentPayload: []u8) -> bool {
	return len(firstFragmentPayload) >= 1 && firstFragmentPayload[0] == VIDEO_E2EE_VERSION
}

makeVideoFrameAAD :: proc(fields: VideoFrameAADFields) -> VideoFrameAAD {
	fields := fields
	aad: VideoFrameAAD
	offset := 0
	copy(aad[offset:], VIDEO_FRAME_AAD_DOMAIN)
	offset += len(VIDEO_FRAME_AAD_DOMAIN)
	copy(aad[offset:], fields.serverIdentityPublicKey[:])
	offset += AUTH_IDENTITY_PUBLIC_KEY_SIZE
	endian.unchecked_put_u64le(aad[offset:offset + 8], u64(i64(fields.roomID)))
	offset += 8
	endian.unchecked_put_u64le(aad[offset:offset + 8], u64(i64(fields.senderUserID)))
	offset += 8
	endian.unchecked_put_u64le(aad[offset:offset + 8], u64(i64(fields.epoch)))
	offset += 8
	copy(aad[offset:], fields.voiceSessionID[:])
	offset += VOICE_SESSION_ID_SIZE
	endian.unchecked_put_u32le(aad[offset:offset + 4], fields.generation)
	offset += 4
	copy(aad[offset:], fields.streamSessionID[:])
	offset += VIDEO_STREAM_SESSION_ID_SIZE
	aad[offset] = u8(fields.kind)
	aad[offset + 1] = u8(fields.codec)
	offset += 2
	endian.unchecked_put_u32le(aad[offset:offset + 4], fields.frameNumber)
	offset += 4
	endian.unchecked_put_u32le(aad[offset:offset + 4], fields.timestamp)
	offset += 4
	aad[offset] = fields.flags & ~VIDEO_FRAGMENT_FLAG_SEALED
	aad[offset + 1] = fields.layer
	aad[offset + 2] = VIDEO_E2EE_VERSION
	aad[offset + 3] = videoKeyIDForGeneration(fields.generation)
	offset += 4
	assert(offset == VIDEO_FRAME_AAD_SIZE, "video frame AAD size mismatch")
	return aad
}

// frameNumber (u32 LE) followed by 20 zero bytes.
makeVideoFrameNonce :: proc(frameNumber: u32) -> [VIDEO_E2EE_NONCE_SIZE]u8 {
	nonce: [VIDEO_E2EE_NONCE_SIZE]u8
	endian.unchecked_put_u32le(nonce[0:4], frameNumber)
	return nonce
}

// Seals an encoded frame into dst as a SealedVideoFrame under key and the AAD built from fields,
// and returns its length (len(frame) + VIDEO_E2EE_OVERHEAD). dst must not overlap frame
// (.BuffersOverlap). Allocates nothing. The caller guarantees that (key, fields.frameNumber) is
// never sealed twice.
sealVideoFrame :: proc(
	key: ^VideoKey,
	fields: VideoFrameAADFields,
	frame: []u8,
	dst: []u8,
) -> (
	n: int,
	result: VideoFrameSealResult,
) {
	if len(frame) == 0 {
		return 0, .EmptyFrame
	}
	if len(frame) > VIDEO_E2EE_FRAME_MAX_BYTES {
		return 0, .FrameTooLarge
	}
	total := len(frame) + VIDEO_E2EE_OVERHEAD
	if len(dst) < total {
		return 0, .BufferTooSmall
	}
	if bytesOverlap(frame, dst[:total]) {
		return 0, .BuffersOverlap
	}
	aad := makeVideoFrameAAD(fields)
	nonce := makeVideoFrameNonce(fields.frameNumber)
	dst[0] = VIDEO_E2EE_VERSION
	dst[1] = videoKeyIDForGeneration(fields.generation)
	ciphertext := dst[VIDEO_E2EE_HEADER_SIZE:VIDEO_E2EE_HEADER_SIZE + len(frame)]
	tag := dst[VIDEO_E2EE_HEADER_SIZE + len(frame):total]
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	chacha20poly1305.seal(&ctx, ciphertext, tag, nonce[:], aad[:], frame)
	chacha20poly1305.reset(&ctx)
	return total, .Ok
}

// Opens a reassembled SealedVideoFrame sealed under key and the AAD built from fields, writing
// the encoded frame into dst and returning it as a slice of dst. dst must not overlap sealed
// (.BuffersOverlap). On failure dst holds no plaintext. Allocates nothing.
openVideoFrame :: proc(
	key: ^VideoKey,
	fields: VideoFrameAADFields,
	sealed: []u8,
	dst: []u8,
) -> (
	frame: []u8,
	result: VideoFrameSealResult,
) {
	if len(sealed) < VIDEO_E2EE_OVERHEAD + 1 {
		return nil, .Truncated
	}
	if sealed[0] != VIDEO_E2EE_VERSION {
		return nil, .UnsupportedVersion
	}
	if sealed[1] != videoKeyIDForGeneration(fields.generation) {
		return nil, .WrongKeyID
	}
	length := len(sealed) - VIDEO_E2EE_OVERHEAD
	if len(dst) < length {
		return nil, .BufferTooSmall
	}
	if bytesOverlap(sealed, dst[:length]) {
		return nil, .BuffersOverlap
	}
	aad := makeVideoFrameAAD(fields)
	nonce := makeVideoFrameNonce(fields.frameNumber)
	ciphertext := sealed[VIDEO_E2EE_HEADER_SIZE:VIDEO_E2EE_HEADER_SIZE + length]
	tag := sealed[VIDEO_E2EE_HEADER_SIZE + length:]
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	ok := chacha20poly1305.open(&ctx, dst[:length], nonce[:], aad[:], ciphertext, tag)
	chacha20poly1305.reset(&ctx)
	if !ok {
		crypto.zero_explicit(raw_data(dst), length)
		return nil, .BadTag
	}
	return dst[:length], .Ok
}

VideoKey_wipe :: proc(key: ^VideoKey) {
	crypto.zero_explicit(key, size_of(key^))
}
