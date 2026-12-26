package common

import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:crypto/ecdh"
import "core:crypto/ed25519"
import crypto_hash "core:crypto/hash"
import "core:crypto/hkdf"
import "core:crypto/mlkem"
import "core:crypto/x25519"
import "core:encoding/cbor"
import "core:encoding/endian"
import encoding_hex "core:encoding/hex"

AUTH_IDENTITY_PRIVATE_KEY_SIZE :: ed25519.PRIVATE_KEY_SIZE
AUTH_IDENTITY_PUBLIC_KEY_SIZE :: ed25519.PUBLIC_KEY_SIZE
AUTH_SIGNATURE_SIZE :: ed25519.SIGNATURE_SIZE
KEY_EXCHANGE_PRIVATE_KEY_SIZE :: x25519.SCALAR_SIZE
KEY_EXCHANGE_PUBLIC_KEY_SIZE :: x25519.POINT_SIZE
SHARED_SECRET_SIZE :: x25519.POINT_SIZE
SESSION_ID_SIZE :: 16
AUTH_CHALLENGE_SIZE :: 32
TRANSPORT_KEY_SIZE :: chacha20poly1305.KEY_SIZE
TRANSPORT_NONCE_SIZE :: chacha20poly1305.XIV_SIZE
TRANSPORT_TAG_SIZE :: chacha20poly1305.TAG_SIZE
// sessionID || channel || sequence (LE). Binding the channel means a packet sealed for one
// channel can never be opened as a packet of another, even with the same sequence.
TRANSPORT_AAD_SIZE :: SESSION_ID_SIZE + 1 + 8
FINGERPRINT_SIZE :: 32
// Protocol 38 (#245, docs/plan/2026-12-04-post-quantum.md 3): the handshake's ML-KEM-768
// (FIPS 203) half. The client sends a fresh encapsulation key in ClientHello, the server
// encapsulates to it and sends the ciphertext in ServerHello, and both secrets go into the key
// schedule (deriveTransportKeySet), so a session stays secret while either X25519 or ML-KEM-768
// holds.
TRANSPORT_KEM_PARAMETERS :: mlkem.Parameters.ML_KEM_768
TRANSPORT_KEM_PUBLIC_KEY_SIZE :: 1184
TRANSPORT_KEM_CIPHERTEXT_SIZE :: 1088
TRANSPORT_KEM_SHARED_SECRET_SIZE :: mlkem.SHARED_SECRET_SIZE

// HKDF info for the transport key schedule. Protocol 9 changed the key schedule from two keys
// (no info) to four, protocol 26 to six (the file channel's pair), protocol 36 to eight (the
// video channel's pair) and protocol 38 to the hybrid IKM (ML-KEM-768 and X25519), so the label
// names the version; a peer on an older schedule derives different keys and cannot open
// anything.
TRANSPORT_HKDF_INFO :: "haychat transport v5"
TRANSPORT_KEY_COUNT :: 8

// How far behind the highest accepted voice sequence a datagram may arrive. 64 frames are
// 1.28 s of voice at 50 packets per second, longer than any jitter buffer waits.
REPLAY_WINDOW_SIZE :: 64

// Voice datagram envelope (voice-rooms-design.md 3.3): kind (1) || sequence LE (8) ||
// ciphertext (n) || tag (16). The nonce is derived from the sequence and never sent.
VOICE_DATAGRAM_KIND_FRAME :: u8(0x01)
VOICE_DATAGRAM_HEADER_SIZE :: 1 + 8
VOICE_DATAGRAM_OVERHEAD :: VOICE_DATAGRAM_HEADER_SIZE + TRANSPORT_TAG_SIZE
// Voice datagrams only: the transport AAD followed by the datagram's kind byte (makeVoiceAAD).
// Control packets keep TRANSPORT_AAD_SIZE.
VOICE_AAD_SIZE :: TRANSPORT_AAD_SIZE + 1

// Video datagram envelope (protocol 36, video design 2.1): the voice datagram's layout, nonce
// scheme and AAD (makeVoiceNonce and makeVoiceAAD with TransportChannel.Video), under the video
// keys, with their own send counter and replay window. The plaintext is a ClientVideoFragment
// or ServerVideoFragment (video_wire.odin), or for the NACK kind (protocol 44, client to server
// only) a VideoNack.
VIDEO_DATAGRAM_KIND_FRAGMENT :: u8(0x02)
VIDEO_DATAGRAM_KIND_NACK :: u8(0x03)
VIDEO_DATAGRAM_HEADER_SIZE :: VOICE_DATAGRAM_HEADER_SIZE
VIDEO_DATAGRAM_OVERHEAD :: VOICE_DATAGRAM_OVERHEAD
// How far behind the highest accepted video sequence a datagram may arrive. A keyframe is
// hundreds of datagrams and the server interleaves several streams to one viewer, so the video
// window is far wider than voice's.
VIDEO_REPLAY_WINDOW_SIZE :: 1024
VIDEO_REPLAY_WINDOW_WORDS :: VIDEO_REPLAY_WINDOW_SIZE / 64

// File packet envelope (protocol 26, attachments plan D6-D7): kind (1) || sequence LE (8) ||
// ciphertext (n) || tag (16). The plaintext is an attachment packet (attachment_wire.odin)
// whose first byte is its kind; the kind travels in clear at offset 0 and is bound into the AAD
// (makeFileAAD), and the rest is encrypted. The nonce is derived from the sequence.
FILE_PACKET_HEADER_SIZE :: 1 + 8
// Bytes a sealed file packet adds to its plaintext: the sequence and the tag (the kind byte is
// part of the plaintext).
FILE_PACKET_OVERHEAD :: 8 + TRANSPORT_TAG_SIZE
FILE_AAD_SIZE :: TRANSPORT_AAD_SIZE + 1

IdentityPrivateKeyBytes :: [AUTH_IDENTITY_PRIVATE_KEY_SIZE]u8
IdentityPublicKeyBytes :: [AUTH_IDENTITY_PUBLIC_KEY_SIZE]u8
SignatureBytes :: [AUTH_SIGNATURE_SIZE]u8
KeyExchangePrivateKeyBytes :: [KEY_EXCHANGE_PRIVATE_KEY_SIZE]u8
KeyExchangePublicKeyBytes :: [KEY_EXCHANGE_PUBLIC_KEY_SIZE]u8
SharedSecretBytes :: [SHARED_SECRET_SIZE]u8
SessionID :: [SESSION_ID_SIZE]u8
AuthChallengeBytes :: [AUTH_CHALLENGE_SIZE]u8
TransportKey :: [TRANSPORT_KEY_SIZE]u8
TransportNonce :: [TRANSPORT_NONCE_SIZE]u8
TransportTag :: [TRANSPORT_TAG_SIZE]u8
TransportAAD :: [TRANSPORT_AAD_SIZE]u8
VoiceAAD :: [VOICE_AAD_SIZE]u8
FileAAD :: [FILE_AAD_SIZE]u8
FingerprintBytes :: [FINGERPRINT_SIZE]u8
TransportKemPublicKeyBytes :: [TRANSPORT_KEM_PUBLIC_KEY_SIZE]u8
TransportKemCiphertextBytes :: [TRANSPORT_KEM_CIPHERTEXT_SIZE]u8
TransportKemSharedSecretBytes :: [TRANSPORT_KEM_SHARED_SECRET_SIZE]u8

SessionRole :: enum u8 {
	Client,
	Server,
}

HandshakePhase :: enum u8 {
	Disconnected,
	ClientHelloSent,
	ServerHelloSent,
	AwaitingChallengeResponse,
	AwaitingAuthResult,
	Established,
	Failed,
}

PeerTrustState :: enum u8 {
	Unknown,
	Trusted,
	Changed,
}

// The transport channels that carry encrypted traffic. The values are the ENet channel IDs:
// the server's NetworkChannel and the client's STARTUP_AUTH_CHANNEL_* constants use the same
// numbers (both sides assert it at compile time).
TransportChannel :: enum u8 {
	Control = 1, // reliable and ordered; every CBOR packet
	Voice   = 2, // unsequenced datagrams; voice frames only
	Video   = 3, // unsequenced datagrams; video fragments only, camera and screen (protocol 36)
	File    = 5, // reliable and ordered; attachment chunks and acks only (protocol 26)
}

// One key per channel and direction. Separate keys per channel give domain separation: the
// voice, video and file channels' deterministic nonces and the control channel's random nonces
// never share a key, so they cannot collide.
TransportKeySet :: struct {
	clientToServer: #sparse[TransportChannel]TransportKey,
	serverToClient: #sparse[TransportChannel]TransportKey,
}

DirectionalTransportKeys :: struct {
	sendKey:    #sparse[TransportChannel]TransportKey,
	receiveKey: #sparse[TransportChannel]TransportKey,
}

// The send half of one channel. active is false until TransportState_activate fills the key,
// and again after a wipe, so a zeroed state can never seal with the all-zero key.
ChannelSendState :: struct {
	key:          TransportKey,
	nextSequence: u64,
	active:       bool,
}

ControlReceiveState :: struct {
	key:          TransportKey,
	nextSequence: u64, // strict: reliable and ordered, so any gap is an attack or a bug
	active:       bool,
}

// Sliding replay window over the most recent REPLAY_WINDOW_SIZE sequences.
ReplayWindow :: struct {
	highest: u64, // highest accepted sequence
	bitmap:  u64, // bit i set: sequence (highest - i) was accepted
	hasAny:  bool,
}

ReplayCheckResult :: enum u8 {
	Fresh, // not seen, and inside or ahead of the window
	Duplicate, // already accepted
	TooOld, // at or below highest - REPLAY_WINDOW_SIZE
}

VoiceOpenResult :: enum u8 {
	Ok,
	Malformed, // short datagram, unknown kind, or a destination buffer that is too small
	Replayed,
	TooOld,
	BadTag,
	Inactive, // no voice key: never activated, or the state was taken or wiped
}

// Why voice datagrams were dropped. A bad voice datagram is counted, never fatal: ENet does
// not authenticate datagrams, so tearing the session down would let a spoofer disconnect
// people.
VoiceReceiveStats :: struct {
	accepted:  u64,
	malformed: u64,
	replayed:  u64,
	tooOld:    u64,
	badTag:    u64,
	inactive:  u64,
}

VoiceReceiveState :: struct {
	key:    TransportKey,
	window: ReplayWindow,
	stats:  VoiceReceiveStats,
	active: bool,
}

// The video replay window (protocol 36): VIDEO_REPLAY_WINDOW_SIZE sequences in a bitmap of
// VIDEO_REPLAY_WINDOW_WORDS words. Bit i (word i / 64, bit i % 64) set: sequence (highest - i)
// was accepted.
VideoReplayWindow :: struct {
	highest: u64,
	bitmap:  [VIDEO_REPLAY_WINDOW_WORDS]u64,
	hasAny:  bool,
}

// Video datagrams are dropped and counted for the same reasons as voice ones, never fatal.
VideoOpenResult :: VoiceOpenResult
VideoReceiveStats :: VoiceReceiveStats

VideoReceiveState :: struct {
	key:    TransportKey,
	window: VideoReplayWindow,
	stats:  VideoReceiveStats,
	active: bool,
}

// Each channel half is its own struct so that different threads can own them: the control
// halves stay with the code that runs the handshake (the server router, the client network
// worker), and the voice halves move to whoever handles voice (TransportState_takeVoiceState).
TransportState :: struct {
	role:           SessionRole,
	phase:          HandshakePhase,
	peerTrustState: PeerTrustState,
	sessionID:      SessionID,
	controlSend:    ChannelSendState,
	controlReceive: ControlReceiveState,
	// Moved out to the thread that owns voice after activation; see
	// TransportState_takeVoiceState.
	voiceSend:      ChannelSendState,
	voiceReceive:   VoiceReceiveState,
	// Protocol 26: the file channel (attachment chunks). Strict receive counter like control,
	// because ENet channel 5 is reliable and ordered. Owned by whoever moves file packets: the
	// server's router, the client's network worker (receive) and transfer worker (send), both
	// under the worker lock.
	fileSend:       ChannelSendState,
	fileReceive:    ControlReceiveState,
	// Protocol 36: the video channel (ENet channel 3). Moved out like the voice halves; see
	// TransportState_takeVideoState.
	videoSend:      ChannelSendState,
	videoReceive:   VideoReceiveState,
}

HandshakeTranscript :: struct {
	serverHelloProof: ServerHelloProof,
	clientAuthProof:  ClientAuthProof,
}

generateRandomBytes :: proc(dst: []u8) -> bool {
	if !crypto.HAS_RAND_BYTES {
		return false
	}

	crypto.rand_bytes(dst)
	return true
}

generateSessionID :: proc() -> (SessionID, bool) {
	sessionID: SessionID
	if !generateRandomBytes(sessionID[:]) {
		return {}, false
	}
	return sessionID, true
}

generateAuthChallenge :: proc() -> (AuthChallengeBytes, bool) {
	challenge: AuthChallengeBytes
	if !generateRandomBytes(challenge[:]) {
		return {}, false
	}
	return challenge, true
}

generateTransportNonce :: proc() -> (TransportNonce, bool) {
	nonce: TransportNonce
	if !generateRandomBytes(nonce[:]) {
		return {}, false
	}
	return nonce, true
}

generateIdentityKeyPair :: proc() -> (IdentityPrivateKeyBytes, IdentityPublicKeyBytes, bool) {
	privateKey: ed25519.Private_Key
	defer ed25519.private_key_clear(&privateKey)

	if !ed25519.private_key_generate(&privateKey) {
		return {}, {}, false
	}

	privateKeyBytes: IdentityPrivateKeyBytes
	publicKeyBytes: IdentityPublicKeyBytes
	ed25519.private_key_bytes(&privateKey, privateKeyBytes[:])
	ed25519.private_key_public_bytes(&privateKey, publicKeyBytes[:])

	return privateKeyBytes, publicKeyBytes, true
}

identityPrivateKeyFromBytes :: proc(
	privateKeyBytes: IdentityPrivateKeyBytes,
) -> (
	ed25519.Private_Key,
	bool,
) {
	privateKeyBytesCopy := privateKeyBytes
	privateKey: ed25519.Private_Key
	if !ed25519.private_key_set_bytes(&privateKey, privateKeyBytesCopy[:]) {
		return {}, false
	}
	return privateKey, true
}

identityPublicKeyFromBytes :: proc(
	publicKeyBytes: IdentityPublicKeyBytes,
) -> (
	ed25519.Public_Key,
	bool,
) {
	publicKeyBytesCopy := publicKeyBytes
	publicKey: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&publicKey, publicKeyBytesCopy[:]) {
		return {}, false
	}
	return publicKey, true
}

identityPublicKeyBytes :: proc(publicKey: ^ed25519.Public_Key) -> IdentityPublicKeyBytes {
	publicKeyBytes: IdentityPublicKeyBytes
	ed25519.public_key_bytes(publicKey, publicKeyBytes[:])
	return publicKeyBytes
}

signBytes :: proc(
	privateKeyBytes: IdentityPrivateKeyBytes,
	payload: []u8,
) -> (
	SignatureBytes,
	bool,
) {
	privateKey, ok := identityPrivateKeyFromBytes(privateKeyBytes)
	if !ok {
		return {}, false
	}
	defer ed25519.private_key_clear(&privateKey)

	signature: SignatureBytes
	ed25519.sign(&privateKey, payload, signature[:])
	return signature, true
}

verifySignature :: proc(
	publicKeyBytes: IdentityPublicKeyBytes,
	payload: []u8,
	signature: SignatureBytes,
) -> bool {
	publicKey, ok := identityPublicKeyFromBytes(publicKeyBytes)
	if !ok {
		return false
	}
	defer ed25519.public_key_clear(&publicKey)

	signatureBytesCopy := signature
	return ed25519.verify(&publicKey, payload, signatureBytesCopy[:])
}

generateKeyExchangeKeyPair :: proc() -> (ecdh.Private_Key, KeyExchangePublicKeyBytes, bool) {
	privateKey: ecdh.Private_Key
	if !ecdh.private_key_generate(&privateKey, .X25519) {
		return {}, {}, false
	}

	publicKeyBytes: KeyExchangePublicKeyBytes
	ecdh.private_key_public_bytes(&privateKey, publicKeyBytes[:])
	return privateKey, publicKeyBytes, true
}

keyExchangePublicKeyFromBytes :: proc(
	publicKeyBytes: KeyExchangePublicKeyBytes,
) -> (
	ecdh.Public_Key,
	bool,
) {
	publicKeyBytesCopy := publicKeyBytes
	publicKey: ecdh.Public_Key
	if !ecdh.public_key_set_bytes(&publicKey, .X25519, publicKeyBytesCopy[:]) {
		return {}, false
	}
	return publicKey, true
}

keyExchangePublicKeyBytes :: proc(publicKey: ^ecdh.Public_Key) -> KeyExchangePublicKeyBytes {
	publicKeyBytes: KeyExchangePublicKeyBytes
	ecdh.public_key_bytes(publicKey, publicKeyBytes[:])
	return publicKeyBytes
}

deriveSharedSecret :: proc(
	privateKey: ^ecdh.Private_Key,
	peerPublicKeyBytes: KeyExchangePublicKeyBytes,
) -> (
	SharedSecretBytes,
	bool,
) {
	peerPublicKey, ok := keyExchangePublicKeyFromBytes(peerPublicKeyBytes)
	if !ok {
		return {}, false
	}
	defer ecdh.public_key_clear(&peerPublicKey)

	sharedSecret: SharedSecretBytes
	if !ecdh.ecdh(privateKey, &peerPublicKey, sharedSecret[:]) {
		return {}, false
	}

	return sharedSecret, true
}

// Client: a fresh ML-KEM-768 key pair for one handshake. The decapsulation key goes into dk,
// which transportKemDecapsulate clears once it has used it; the caller clears it on any other
// path.
generateTransportKemKeyPair :: proc(
	dk: ^mlkem.Decapsulation_Key,
) -> (
	TransportKemPublicKeyBytes,
	bool,
) {
	if !mlkem.decapsulation_key_generate(dk, TRANSPORT_KEM_PARAMETERS) {
		return {}, false
	}
	publicKeyBytes: TransportKemPublicKeyBytes
	mlkem.decapsulation_key_encaps_bytes(dk, publicKeyBytes[:])
	return publicKeyBytes, true
}

// Server: parses the client's encapsulation key and encapsulates to it. A key that fails
// FIPS 203's modulus check is refused (false), as a bad X25519 key is.
transportKemEncapsulate :: proc(
	publicKeyBytes: TransportKemPublicKeyBytes,
) -> (
	ciphertext: TransportKemCiphertextBytes,
	sharedSecret: TransportKemSharedSecretBytes,
	ok: bool,
) {
	publicKeyCopy := publicKeyBytes
	publicKey: mlkem.Encapsulation_Key
	if !mlkem.encapsulation_key_set_bytes(&publicKey, TRANSPORT_KEM_PARAMETERS, publicKeyCopy[:]) {
		return {}, {}, false
	}
	defer mlkem.encapsulation_key_clear(&publicKey)

	if !mlkem.encaps_ek(&publicKey, sharedSecret[:], ciphertext[:]) {
		crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
		return {}, {}, false
	}
	return ciphertext, sharedSecret, true
}

// Client: decapsulates the server's ciphertext and clears dk, used or not, so the decapsulation
// key never outlives the handshake. ML-KEM rejects implicitly: a changed ciphertext yields a
// different secret, not an error, and the keys then differ from the server's.
transportKemDecapsulate :: proc(
	dk: ^mlkem.Decapsulation_Key,
	ciphertext: TransportKemCiphertextBytes,
) -> (
	TransportKemSharedSecretBytes,
	bool,
) {
	defer mlkem.decapsulation_key_clear(dk)
	ciphertextCopy := ciphertext
	sharedSecret: TransportKemSharedSecretBytes
	if !mlkem.decaps(dk, ciphertextCopy[:], sharedSecret[:]) {
		crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
		return {}, false
	}
	return sharedSecret, true
}

hashBytes :: proc(data: []u8) -> FingerprintBytes {
	digest: FingerprintBytes
	crypto_hash.hash_bytes_to_buffer(.SHA256, data, digest[:])
	return digest
}

hashCborValue :: proc(value: any) -> (FingerprintBytes, bool) {
	encoded, err := cbor.marshal(value)
	if err != nil {
		return {}, false
	}
	defer delete(encoded)

	return hashBytes(encoded), true
}

buildServerHelloProof :: proc(
	sessionID: SessionID,
	nickname: string,
	clientDeviceKey: DevicePublicKeyBytes,
	clientEphemeralPublicKey: KeyExchangePublicKeyBytes,
	clientKemPublicKey: TransportKemPublicKeyBytes,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	serverEphemeralPublicKey: KeyExchangePublicKeyBytes,
	serverKemCiphertext: TransportKemCiphertextBytes,
) -> ServerHelloProof {
	return ServerHelloProof {
		version = protocolVersion,
		sessionID = sessionID,
		nickname = nickname,
		clientDeviceKey = clientDeviceKey,
		clientEphemeralPublicKey = clientEphemeralPublicKey,
		clientKemPublicKey = clientKemPublicKey,
		serverIdentityPublicKey = serverIdentityPublicKey,
		serverEphemeralPublicKey = serverEphemeralPublicKey,
		serverKemCiphertext = serverKemCiphertext,
	}
}

signServerHello :: proc(
	privateKeyBytes: IdentityPrivateKeyBytes,
	proof: ServerHelloProof,
) -> (
	ServerHello,
	bool,
) {
	proofHash, hashOK := hashCborValue(proof)
	if !hashOK {
		return {}, false
	}

	signature, signOK := signBytes(privateKeyBytes, proofHash[:])
	if !signOK {
		return {}, false
	}

	return ServerHello {
			version = proof.version,
			sessionID = proof.sessionID,
			serverIdentityPublicKey = proof.serverIdentityPublicKey,
			serverEphemeralPublicKey = proof.serverEphemeralPublicKey,
			serverKemCiphertext = proof.serverKemCiphertext,
			signature = signature,
		},
		true
}

verifyServerHello :: proc(serverHello: ServerHello, clientHello: ClientHello) -> bool {
	proof := buildServerHelloProof(
		serverHello.sessionID,
		clientHello.nickname,
		clientHello.clientDeviceKey,
		clientHello.clientEphemeralPublicKey,
		clientHello.clientKemPublicKey,
		serverHello.serverIdentityPublicKey,
		serverHello.serverEphemeralPublicKey,
		serverHello.serverKemCiphertext,
	)
	proof.version = serverHello.version

	proofHash, hashOK := hashCborValue(proof)
	if !hashOK {
		return false
	}

	return verifySignature(
		serverHello.serverIdentityPublicKey,
		proofHash[:],
		serverHello.signature,
	)
}

buildClientAuthProof :: proc(
	sessionID: SessionID,
	challenge: AuthChallengeBytes,
	nickname: string,
	clientDeviceKey: DevicePublicKeyBytes,
	clientEphemeralPublicKey: KeyExchangePublicKeyBytes,
	clientKemPublicKey: TransportKemPublicKeyBytes,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	serverEphemeralPublicKey: KeyExchangePublicKeyBytes,
	serverKemCiphertext: TransportKemCiphertextBytes,
	claims: ClientSignInClaims,
) -> ClientAuthProof {
	return ClientAuthProof {
		sessionID = sessionID,
		challenge = challenge,
		nickname = nickname,
		clientDeviceKey = clientDeviceKey,
		clientEphemeralPublicKey = clientEphemeralPublicKey,
		clientKemPublicKey = clientKemPublicKey,
		serverIdentityPublicKey = serverIdentityPublicKey,
		serverEphemeralPublicKey = serverEphemeralPublicKey,
		serverKemCiphertext = serverKemCiphertext,
		claims = claims,
	}
}

deriveHandshakeTranscriptHash :: proc(
	serverHelloProof: ServerHelloProof,
	clientAuthProof: ClientAuthProof,
) -> (
	FingerprintBytes,
	bool,
) {
	return hashCborValue(
		HandshakeTranscript {
			serverHelloProof = serverHelloProof,
			clientAuthProof = clientAuthProof,
		},
	)
}

// The device that signs in signs, not the account key.
signClientAuthRequest :: proc(
	privateKeyBytes: IdentityPrivateKeyBytes,
	proof: ClientAuthProof,
) -> (
	ClientAuthRequestPayload,
	bool,
) {
	proofHash, hashOK := hashCborValue(proof)
	if !hashOK {
		return {}, false
	}

	signature, signOK := signBytes(privateKeyBytes, proofHash[:])
	if !signOK {
		return {}, false
	}

	return ClientAuthRequestPayload {
			sessionID = proof.sessionID,
			signature = signature,
			claims = proof.claims,
		},
		true
}

// proof has to be built with the request's own claims.
verifyClientAuthRequestSignature :: proc(
	deviceKey: DevicePublicKeyBytes,
	proof: ClientAuthProof,
	request: ClientAuthRequestPayload,
) -> bool {
	requestSessionID := request.sessionID
	proofSessionID := proof.sessionID
	if !constantTimeEqual(requestSessionID[:], proofSessionID[:]) ||
	   request.claims != proof.claims {
		return false
	}

	proofHash, hashOK := hashCborValue(proof)
	if !hashOK {
		return false
	}

	return verifySignature(IdentityPublicKeyBytes(deviceKey), proofHash[:], request.signature)
}

marshalCborValue :: proc(value: any) -> ([]u8, bool) {
	encoded, err := cbor.marshal(value)
	if err != nil {
		return nil, false
	}
	return encoded, true
}

fingerprintIdentityPublicKey :: proc(publicKeyBytes: IdentityPublicKeyBytes) -> FingerprintBytes {
	publicKeyBytesCopy := publicKeyBytes
	return hashBytes(publicKeyBytesCopy[:])
}

constantTimeEqual :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	return crypto.compare_constant_time(a, b) == 1
}

// Lowercase hex. Private keys go through here on their way to config.json, so the text is
// written straight into the returned string: no second copy goes back to the heap unwiped.
encodeBytesToHex :: proc(data: []u8) -> string {
	digits := "0123456789abcdef"
	encoded := make([]u8, 2 * len(data))
	for value, index in data {
		encoded[2 * index] = digits[value >> 4]
		encoded[2 * index + 1] = digits[value & 0xf]
	}
	return string(encoded)
}

// Decodes hexValue into dst. dst stays untouched unless the whole value is valid hex of exactly
// its length. Like encodeBytesToHex it makes no copy, since what it decodes may be a private key.
decodeHexIntoBuffer :: proc(hexValue: string, dst: []u8) -> bool {
	if len(hexValue) != 2 * len(dst) {
		return false
	}
	for character in transmute([]u8)hexValue {
		switch character {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	_, decoded := encoding_hex.decode_into_buffer(transmute([]u8)hexValue, dst)
	return decoded
}

identityPrivateKeyToHex :: proc(privateKeyBytes: IdentityPrivateKeyBytes) -> string {
	privateKeyBytesCopy := privateKeyBytes
	return encodeBytesToHex(privateKeyBytesCopy[:])
}

identityPublicKeyToHex :: proc(publicKeyBytes: IdentityPublicKeyBytes) -> string {
	publicKeyBytesCopy := publicKeyBytes
	return encodeBytesToHex(publicKeyBytesCopy[:])
}

fingerprintToHex :: proc(fingerprint: FingerprintBytes) -> string {
	fingerprintCopy := fingerprint
	return encodeBytesToHex(fingerprintCopy[:])
}

identityPrivateKeyFromHex :: proc(hexValue: string) -> (IdentityPrivateKeyBytes, bool) {
	privateKeyBytes: IdentityPrivateKeyBytes
	if !decodeHexIntoBuffer(hexValue, privateKeyBytes[:]) {
		return {}, false
	}
	return privateKeyBytes, true
}

identityPublicKeyFromHex :: proc(hexValue: string) -> (IdentityPublicKeyBytes, bool) {
	publicKeyBytes: IdentityPublicKeyBytes
	if !decodeHexIntoBuffer(hexValue, publicKeyBytes[:]) {
		return {}, false
	}
	return publicKeyBytes, true
}

// Expands the handshake secrets into eight keys, in this fixed order: control client→server,
// control server→client, voice client→server, voice server→client, file client→server, file
// server→client, video client→server, video server→client. Client and server must agree on the
// order byte for byte; testTransportKeyDerivationVector pins it.
//
// Protocol 38 (transport v5): the IKM is the ML-KEM-768 secret followed by the X25519 secret
// (64 bytes, design 2), and the salt binds both through the transcript hash, which covers the
// X25519 keys, the ML-KEM key and its ciphertext.
deriveTransportKeySet :: proc(
	sessionID: SessionID,
	kemSharedSecret: TransportKemSharedSecretBytes,
	sharedSecret: SharedSecretBytes,
	transcriptHash: FingerprintBytes,
) -> TransportKeySet {
	sessionIDCopy := sessionID
	transcriptHashCopy := transcriptHash
	ikm: [TRANSPORT_KEM_SHARED_SECRET_SIZE + SHARED_SECRET_SIZE]u8
	defer crypto.zero_explicit(&ikm, size_of(ikm))
	kemSharedSecretCopy := kemSharedSecret
	sharedSecretCopy := sharedSecret
	copy(ikm[:TRANSPORT_KEM_SHARED_SECRET_SIZE], kemSharedSecretCopy[:])
	copy(ikm[TRANSPORT_KEM_SHARED_SECRET_SIZE:], sharedSecretCopy[:])
	crypto.zero_explicit(&kemSharedSecretCopy, size_of(kemSharedSecretCopy))
	crypto.zero_explicit(&sharedSecretCopy, size_of(sharedSecretCopy))

	salt: [SESSION_ID_SIZE + FINGERPRINT_SIZE]u8
	copy(salt[:SESSION_ID_SIZE], sessionIDCopy[:])
	copy(salt[SESSION_ID_SIZE:], transcriptHashCopy[:])

	okm: [TRANSPORT_KEY_SIZE * TRANSPORT_KEY_COUNT]u8
	defer crypto.zero_explicit(&okm, size_of(okm))

	info := TRANSPORT_HKDF_INFO
	hkdf.extract_and_expand(
		.SHA256,
		salt[:],
		ikm[:],
		transmute([]u8)info,
		okm[:],
	)

	keySet: TransportKeySet
	copy(keySet.clientToServer[.Control][:], okm[0 * TRANSPORT_KEY_SIZE:1 * TRANSPORT_KEY_SIZE])
	copy(keySet.serverToClient[.Control][:], okm[1 * TRANSPORT_KEY_SIZE:2 * TRANSPORT_KEY_SIZE])
	copy(keySet.clientToServer[.Voice][:], okm[2 * TRANSPORT_KEY_SIZE:3 * TRANSPORT_KEY_SIZE])
	copy(keySet.serverToClient[.Voice][:], okm[3 * TRANSPORT_KEY_SIZE:4 * TRANSPORT_KEY_SIZE])
	copy(keySet.clientToServer[.File][:], okm[4 * TRANSPORT_KEY_SIZE:5 * TRANSPORT_KEY_SIZE])
	copy(keySet.serverToClient[.File][:], okm[5 * TRANSPORT_KEY_SIZE:6 * TRANSPORT_KEY_SIZE])
	copy(keySet.clientToServer[.Video][:], okm[6 * TRANSPORT_KEY_SIZE:7 * TRANSPORT_KEY_SIZE])
	copy(keySet.serverToClient[.Video][:], okm[7 * TRANSPORT_KEY_SIZE:8 * TRANSPORT_KEY_SIZE])
	return keySet
}

deriveDirectionalTransportKeys :: proc(
	role: SessionRole,
	sessionID: SessionID,
	kemSharedSecret: TransportKemSharedSecretBytes,
	sharedSecret: SharedSecretBytes,
	transcriptHash: FingerprintBytes,
) -> DirectionalTransportKeys {
	keySet := deriveTransportKeySet(sessionID, kemSharedSecret, sharedSecret, transcriptHash)
	defer crypto.zero_explicit(&keySet, size_of(keySet))
	keys: DirectionalTransportKeys

	switch role {
	case .Client:
		keys.sendKey = keySet.clientToServer
		keys.receiveKey = keySet.serverToClient
	case .Server:
		keys.sendKey = keySet.serverToClient
		keys.receiveKey = keySet.clientToServer
	case:
	}

	return keys
}

// Wipes keys that were derived but not (or no longer) needed, such as the client's pending
// keys after activation.
DirectionalTransportKeys_wipe :: proc(keys: ^DirectionalTransportKeys) {
	crypto.zero_explicit(keys, size_of(keys^))
}

makeTransportAAD :: proc(
	sessionID: SessionID,
	channel: TransportChannel,
	sequence: u64,
) -> TransportAAD {
	sessionIDCopy := sessionID
	aad: TransportAAD
	copy(aad[:SESSION_ID_SIZE], sessionIDCopy[:])
	aad[SESSION_ID_SIZE] = u8(channel)
	endian.unchecked_put_u64le(aad[SESSION_ID_SIZE + 1:], sequence)
	return aad
}

// Voice datagrams only: sessionID || channel || sequence LE || kind. The kind byte travels in
// clear at datagram offset 0, so it is bound into the tag: once a second kind exists, nobody
// can relabel a datagram of one kind as the other. This is deliberately a separate helper and
// a separate type from makeTransportAAD, which control packets use unchanged (the two cannot
// be passed for each other), so the control channel's AAD and its test vectors stay as they
// were in protocol 9.
makeVoiceAAD :: proc(
	sessionID: SessionID,
	channel: TransportChannel,
	sequence: u64,
	kind: u8,
) -> VoiceAAD {
	transportAAD := makeTransportAAD(sessionID, channel, sequence)
	aad: VoiceAAD
	copy(aad[:TRANSPORT_AAD_SIZE], transportAAD[:])
	aad[TRANSPORT_AAD_SIZE] = kind
	return aad
}

// Voice only: the XChaCha20 24-byte nonce is channel (1) || sequence LE (8) || zeros (15).
//
// Why this nonce never repeats under a key: every voice key belongs to exactly one session
// and one direction (HKDF over a fresh X25519 secret and the session's transcript, then split
// by channel and direction), and the only sender under that key is that direction's
// ChannelSendState. Its counter starts at 0 on activation, only ever increments, and refuses
// to wrap (ChannelSendState_nextSequence), so each (key, sequence) pair is used at most once.
// A sealed state is never copied back after TransportState_takeVoiceState zeroes the source,
// so two senders cannot share a counter. The control channel uses random nonces, but under
// a different key, so it cannot collide with these. The channel byte is redundant with the
// key separation; it is there so a future channel that reuses this scheme stays distinct.
makeVoiceNonce :: proc(channel: TransportChannel, sequence: u64) -> TransportNonce {
	nonce: TransportNonce
	nonce[0] = u8(channel)
	endian.unchecked_put_u64le(nonce[1:9], sequence)
	return nonce
}

sealTransportPayload :: proc(
	key: TransportKey,
	sessionID: SessionID,
	channel: TransportChannel,
	sequence: u64,
	plaintext: []u8,
) -> (
	TransportNonce,
	TransportTag,
	[]u8,
	bool,
) {
	nonce, ok := generateTransportNonce()
	if !ok {
		return {}, {}, nil, false
	}

	keyCopy := key
	defer crypto.zero_explicit(&keyCopy, size_of(keyCopy))
	ciphertext := make([dynamic]u8, len(plaintext))
	tag: TransportTag
	aad := makeTransportAAD(sessionID, channel, sequence)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, keyCopy[:])
	defer chacha20poly1305.reset(&ctx)

	chacha20poly1305.seal(&ctx, ciphertext[:], tag[:], nonce[:], aad[:], plaintext)
	return nonce, tag, ciphertext[:], true
}

openTransportPayload :: proc(
	key: TransportKey,
	sessionID: SessionID,
	channel: TransportChannel,
	sequence: u64,
	nonce: TransportNonce,
	tag: TransportTag,
	ciphertext: []u8,
) -> (
	[]u8,
	bool,
) {
	keyCopy := key
	defer crypto.zero_explicit(&keyCopy, size_of(keyCopy))
	nonceCopy := nonce
	tagCopy := tag
	plaintext := make([dynamic]u8, len(ciphertext))
	aad := makeTransportAAD(sessionID, channel, sequence)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, keyCopy[:])
	defer chacha20poly1305.reset(&ctx)

	if !chacha20poly1305.open(&ctx, plaintext[:], nonceCopy[:], aad[:], ciphertext, tagCopy[:]) {
		delete(plaintext)
		return nil, false
	}

	return plaintext[:], true
}

// Pure check: never mutates the window, so a datagram whose tag later fails cannot move it.
ReplayWindow_check :: proc(window: ^ReplayWindow, sequence: u64) -> ReplayCheckResult {
	if !window.hasAny || sequence > window.highest {
		return .Fresh
	}

	behind := window.highest - sequence
	if behind >= REPLAY_WINDOW_SIZE {
		return .TooOld
	}
	if window.bitmap & (u64(1) << behind) != 0 {
		return .Duplicate
	}
	return .Fresh
}

// Records an accepted sequence. Call it only after the AEAD open succeeded, and only for a
// sequence ReplayWindow_check called Fresh; anything else is ignored.
ReplayWindow_commit :: proc(window: ^ReplayWindow, sequence: u64) {
	if ReplayWindow_check(window, sequence) != .Fresh {
		return
	}

	if !window.hasAny {
		window.highest = sequence
		window.bitmap = 1
		window.hasAny = true
		return
	}

	if sequence > window.highest {
		shift := sequence - window.highest
		// Shifting a u64 by 64 or more is not a useful operation; spell out the result.
		if shift >= REPLAY_WINDOW_SIZE {
			window.bitmap = 1
		} else {
			window.bitmap = (window.bitmap << shift) | 1
		}
		window.highest = sequence
		return
	}

	window.bitmap |= u64(1) << (window.highest - sequence)
}

// Hands out the next send sequence. Refuses once the counter reaches max(u64): the counter
// must never wrap, because a wrapped voice counter would reuse a deterministic nonce.
ChannelSendState_nextSequence :: proc(send: ^ChannelSendState) -> (u64, bool) {
	if !send.active || send.nextSequence == max(u64) {
		return 0, false
	}

	sequence := send.nextSequence
	send.nextSequence += 1
	return sequence, true
}

ChannelSendState_wipe :: proc(send: ^ChannelSendState) {
	crypto.zero_explicit(send, size_of(send^))
}

ControlReceiveState_wipe :: proc(receive: ^ControlReceiveState) {
	crypto.zero_explicit(receive, size_of(receive^))
}

VoiceReceiveState_wipe :: proc(receive: ^VoiceReceiveState) {
	crypto.zero_explicit(receive, size_of(receive^))
}

VideoReceiveState_wipe :: proc(receive: ^VideoReceiveState) {
	crypto.zero_explicit(receive, size_of(receive^))
}

// Pure check of the video window: never mutates it, so a datagram whose tag later fails cannot
// move it.
VideoReplayWindow_check :: proc(window: ^VideoReplayWindow, sequence: u64) -> ReplayCheckResult {
	if !window.hasAny || sequence > window.highest {
		return .Fresh
	}

	behind := window.highest - sequence
	if behind >= VIDEO_REPLAY_WINDOW_SIZE {
		return .TooOld
	}
	if window.bitmap[behind / 64] & (u64(1) << (behind % 64)) != 0 {
		return .Duplicate
	}
	return .Fresh
}

// Records an accepted video sequence. Call it only after the AEAD open succeeded, and only for a
// sequence VideoReplayWindow_check called Fresh; anything else is ignored.
VideoReplayWindow_commit :: proc(window: ^VideoReplayWindow, sequence: u64) {
	if VideoReplayWindow_check(window, sequence) != .Fresh {
		return
	}

	if !window.hasAny {
		window.highest = sequence
		window.bitmap = {}
		window.bitmap[0] = 1
		window.hasAny = true
		return
	}

	if sequence > window.highest {
		shift := sequence - window.highest
		if shift >= VIDEO_REPLAY_WINDOW_SIZE {
			window.bitmap = {}
		} else {
			// Moves bit i to bit i + shift across the words, from the top word down so every
			// source word is read before it is overwritten.
			wordShift := int(shift / 64)
			bitShift := shift % 64
			for word := VIDEO_REPLAY_WINDOW_WORDS - 1; word >= 0; word -= 1 {
				source := word - wordShift
				value: u64
				if source >= 0 {
					value = window.bitmap[source] << bitShift
					if bitShift > 0 && source > 0 {
						value |= window.bitmap[source - 1] >> (64 - bitShift)
					}
				}
				window.bitmap[word] = value
			}
		}
		window.bitmap[0] |= 1
		window.highest = sequence
		return
	}

	behind := window.highest - sequence
	window.bitmap[behind / 64] |= u64(1) << (behind % 64)
}

// Reports whether two byte slices share any memory. The AEAD needs its input and output to
// alias exactly or not at all, and the voice and video procedures never want them to alias.
@(private)
bytesOverlap :: proc(a, b: []u8) -> bool {
	if len(a) == 0 || len(b) == 0 {
		return false
	}
	aStart := uintptr(raw_data(a))
	bStart := uintptr(raw_data(b))
	return aStart < bStart + uintptr(len(b)) && bStart < aStart + uintptr(len(a))
}

// Seals plaintext into dst as a voice datagram: kind || sequence LE || ciphertext || tag.
// Allocates nothing, so the voice thread can call it every 20 ms. dst needs
// len(plaintext) + VOICE_DATAGRAM_OVERHEAD bytes and must not overlap plaintext. Fails without
// consuming a sequence when dst is too small, and fails once the send counter is exhausted.
sealVoiceDatagram :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	plaintext: []u8,
	dst: []u8,
) -> (
	n: int,
	ok: bool,
) {
	return sealVoiceDatagramOfKind(send, sessionID, VOICE_DATAGRAM_KIND_FRAME, plaintext, dst)
}

// sealVoiceDatagram with an explicit kind byte, written at offset 0 and bound into the AAD.
// Package-private: sealVoiceDatagram and sealVideoDatagram are its only callers outside the
// tests, which use other kinds to prove that relabelling a datagram breaks its tag. channel
// picks the nonce and AAD channel byte (Voice, or Video for sealVideoDatagram).
@(private)
sealVoiceDatagramOfKind :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	kind: u8,
	plaintext: []u8,
	dst: []u8,
	channel := TransportChannel.Voice,
) -> (
	n: int,
	ok: bool,
) {
	if !send.active {
		return 0, false
	}
	total := VOICE_DATAGRAM_OVERHEAD + len(plaintext)
	if len(dst) < total || bytesOverlap(plaintext, dst[:total]) {
		return 0, false
	}

	sequence, sequenceOK := ChannelSendState_nextSequence(send)
	if !sequenceOK {
		return 0, false
	}

	ciphertextEnd := VOICE_DATAGRAM_HEADER_SIZE + len(plaintext)
	dst[0] = kind
	endian.unchecked_put_u64le(dst[1:VOICE_DATAGRAM_HEADER_SIZE], sequence)

	nonce := makeVoiceNonce(channel, sequence)
	aad := makeVoiceAAD(sessionID, channel, sequence, kind)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, send.key[:])
	defer chacha20poly1305.reset(&ctx)

	chacha20poly1305.seal(
		&ctx,
		dst[VOICE_DATAGRAM_HEADER_SIZE:ciphertextEnd],
		dst[ciphertextEnd:total],
		nonce[:],
		aad[:],
		plaintext,
	)
	return total, true
}

// Opens a voice datagram into dst: check the replay window, open with the derived nonce, and
// only then commit the window, so a forged datagram cannot move it. Allocates nothing. Every
// outcome is counted in receive.stats; none of them should end the session.
openVoiceDatagram :: proc(
	receive: ^VoiceReceiveState,
	sessionID: SessionID,
	datagram: []u8,
	dst: []u8,
) -> (
	n: int,
	result: VoiceOpenResult,
) {
	n, result = voiceOpenDatagramUncounted(receive, sessionID, datagram, dst)
	switch result {
	case .Ok:
		receive.stats.accepted += 1
	case .Malformed:
		receive.stats.malformed += 1
	case .Replayed:
		receive.stats.replayed += 1
	case .TooOld:
		receive.stats.tooOld += 1
	case .BadTag:
		receive.stats.badTag += 1
	case .Inactive:
		receive.stats.inactive += 1
	}
	return n, result
}

@(private = "file")
voiceOpenDatagramUncounted :: proc(
	receive: ^VoiceReceiveState,
	sessionID: SessionID,
	datagram: []u8,
	dst: []u8,
) -> (
	int,
	VoiceOpenResult,
) {
	if !receive.active {
		return 0, .Inactive
	}
	if len(datagram) < VOICE_DATAGRAM_OVERHEAD || datagram[0] != VOICE_DATAGRAM_KIND_FRAME {
		return 0, .Malformed
	}

	ciphertextLength := len(datagram) - VOICE_DATAGRAM_OVERHEAD
	if len(dst) < ciphertextLength || bytesOverlap(datagram, dst[:ciphertextLength]) {
		return 0, .Malformed
	}

	sequence := endian.unchecked_get_u64le(datagram[1:VOICE_DATAGRAM_HEADER_SIZE])
	switch ReplayWindow_check(&receive.window, sequence) {
	case .Fresh:
	case .Duplicate:
		return 0, .Replayed
	case .TooOld:
		return 0, .TooOld
	}

	ciphertextEnd := VOICE_DATAGRAM_HEADER_SIZE + ciphertextLength
	nonce := makeVoiceNonce(.Voice, sequence)
	aad := makeVoiceAAD(sessionID, .Voice, sequence, datagram[0])
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, receive.key[:])
	defer chacha20poly1305.reset(&ctx)

	if !chacha20poly1305.open(
		&ctx,
		dst[:ciphertextLength],
		nonce[:],
		aad[:],
		datagram[VOICE_DATAGRAM_HEADER_SIZE:ciphertextEnd],
		datagram[ciphertextEnd:],
	) {
		return 0, .BadTag
	}

	ReplayWindow_commit(&receive.window, sequence)
	return ciphertextLength, .Ok
}

// Seals plaintext (a ClientVideoFragment or ServerVideoFragment) into dst as a video datagram
// (protocol 36): VIDEO_DATAGRAM_KIND_FRAGMENT || sequence LE || ciphertext || tag, with the voice
// datagram's nonce and AAD scheme on TransportChannel.Video, under the video send key. The same
// rules as sealVoiceDatagram: allocates nothing, dst needs len(plaintext) +
// VIDEO_DATAGRAM_OVERHEAD bytes and must not overlap plaintext, and a failure consumes no
// sequence unless the counter is exhausted.
//
// The nonce never repeats under a key for the reason makeVoiceNonce gives: the video keys belong
// to one session and direction, and only that direction's ChannelSendState seals under them.
sealVideoDatagram :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	plaintext: []u8,
	dst: []u8,
) -> (
	n: int,
	ok: bool,
) {
	return sealVoiceDatagramOfKind(
		send,
		sessionID,
		VIDEO_DATAGRAM_KIND_FRAGMENT,
		plaintext,
		dst,
		.Video,
	)
}

// sealVideoDatagram for a VideoNack plaintext (VIDEO_DATAGRAM_KIND_NACK): the same key and send
// counter, so its nonce is as unique as a fragment's, with its own kind byte bound into the tag.
sealVideoNackDatagram :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	plaintext: []u8,
	dst: []u8,
) -> (
	n: int,
	ok: bool,
) {
	return sealVoiceDatagramOfKind(
		send,
		sessionID,
		VIDEO_DATAGRAM_KIND_NACK,
		plaintext,
		dst,
		.Video,
	)
}

// Opens a video datagram into dst: the kind must be VIDEO_DATAGRAM_KIND_FRAGMENT, the 1024-entry
// window is checked first and committed only after the tag verifies, and every outcome is
// counted in receive.stats. A datagram older than the window is TooOld, a counted drop like any
// other; none of them should end the session. Allocates nothing.
openVideoDatagram :: proc(
	receive: ^VideoReceiveState,
	sessionID: SessionID,
	datagram: []u8,
	dst: []u8,
) -> (
	n: int,
	result: VideoOpenResult,
) {
	return videoOpenDatagramOfKind(
		receive,
		sessionID,
		VIDEO_DATAGRAM_KIND_FRAGMENT,
		datagram,
		dst,
	)
}

// openVideoDatagram for a NACK (VIDEO_DATAGRAM_KIND_NACK) and nothing else, under the same key,
// replay window and counters.
openVideoNackDatagram :: proc(
	receive: ^VideoReceiveState,
	sessionID: SessionID,
	datagram: []u8,
	dst: []u8,
) -> (
	n: int,
	result: VideoOpenResult,
) {
	return videoOpenDatagramOfKind(receive, sessionID, VIDEO_DATAGRAM_KIND_NACK, datagram, dst)
}

@(private = "file")
videoOpenDatagramOfKind :: proc(
	receive: ^VideoReceiveState,
	sessionID: SessionID,
	kind: u8,
	datagram: []u8,
	dst: []u8,
) -> (
	n: int,
	result: VideoOpenResult,
) {
	n, result = videoOpenDatagramUncounted(receive, sessionID, kind, datagram, dst)
	switch result {
	case .Ok:
		receive.stats.accepted += 1
	case .Malformed:
		receive.stats.malformed += 1
	case .Replayed:
		receive.stats.replayed += 1
	case .TooOld:
		receive.stats.tooOld += 1
	case .BadTag:
		receive.stats.badTag += 1
	case .Inactive:
		receive.stats.inactive += 1
	}
	return n, result
}

@(private = "file")
videoOpenDatagramUncounted :: proc(
	receive: ^VideoReceiveState,
	sessionID: SessionID,
	kind: u8,
	datagram: []u8,
	dst: []u8,
) -> (
	int,
	VideoOpenResult,
) {
	if !receive.active {
		return 0, .Inactive
	}
	if len(datagram) < VIDEO_DATAGRAM_OVERHEAD || datagram[0] != kind {
		return 0, .Malformed
	}

	ciphertextLength := len(datagram) - VIDEO_DATAGRAM_OVERHEAD
	if len(dst) < ciphertextLength || bytesOverlap(datagram, dst[:ciphertextLength]) {
		return 0, .Malformed
	}

	sequence := endian.unchecked_get_u64le(datagram[1:VIDEO_DATAGRAM_HEADER_SIZE])
	switch VideoReplayWindow_check(&receive.window, sequence) {
	case .Fresh:
	case .Duplicate:
		return 0, .Replayed
	case .TooOld:
		return 0, .TooOld
	}

	ciphertextEnd := VIDEO_DATAGRAM_HEADER_SIZE + ciphertextLength
	nonce := makeVoiceNonce(.Video, sequence)
	aad := makeVoiceAAD(sessionID, .Video, sequence, datagram[0])
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, receive.key[:])
	defer chacha20poly1305.reset(&ctx)

	if !chacha20poly1305.open(
		&ctx,
		dst[:ciphertextLength],
		nonce[:],
		aad[:],
		datagram[VIDEO_DATAGRAM_HEADER_SIZE:ciphertextEnd],
		datagram[ciphertextEnd:],
	) {
		return 0, .BadTag
	}

	VideoReplayWindow_commit(&receive.window, sequence)
	return ciphertextLength, .Ok
}

// File packets only: sessionID || channel (5) || sequence LE || kind. The kind byte travels in
// clear at offset 0, so it is bound into the tag: nobody can relabel an upload chunk as a
// download chunk or an ack. A separate type from makeTransportAAD and makeVoiceAAD, like the
// voice AAD.
makeFileAAD :: proc(sessionID: SessionID, sequence: u64, kind: u8) -> FileAAD {
	transportAAD := makeTransportAAD(sessionID, .File, sequence)
	aad: FileAAD
	copy(aad[:TRANSPORT_AAD_SIZE], transportAAD[:])
	aad[TRANSPORT_AAD_SIZE] = kind
	return aad
}

FileOpenResult :: enum u8 {
	Ok,
	Malformed, // shorter than the envelope, or a destination buffer that is too small
	OutOfOrder, // not the next sequence: the channel is reliable and ordered, so never fine
	BadTag,
	Inactive, // no file key: never activated, or the state was wiped
}

// Seals an attachment packet (plaintext[0] is its kind) into dst as a file packet:
// kind || sequence LE || ciphertext of plaintext[1:] || tag. The nonce is
// makeVoiceNonce(.File, sequence): the file keys belong to one session and direction and the
// send counter never repeats or wraps (ChannelSendState_nextSequence), so each (key, nonce)
// pair is used once. Allocates nothing. dst needs len(plaintext) + FILE_PACKET_OVERHEAD bytes
// and must not overlap plaintext. Fails without consuming a sequence when dst is too small.
sealFilePacket :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	plaintext: []u8,
	dst: []u8,
) -> (
	n: int,
	ok: bool,
) {
	if !send.active || len(plaintext) < 1 {
		return 0, false
	}
	total := len(plaintext) + FILE_PACKET_OVERHEAD
	if len(dst) < total || bytesOverlap(plaintext, dst[:total]) {
		return 0, false
	}
	sequence, sequenceOK := ChannelSendState_nextSequence(send)
	if !sequenceOK {
		return 0, false
	}

	kind := plaintext[0]
	ciphertextEnd := FILE_PACKET_HEADER_SIZE + len(plaintext) - 1
	dst[0] = kind
	endian.unchecked_put_u64le(dst[1:FILE_PACKET_HEADER_SIZE], sequence)
	nonce := makeVoiceNonce(.File, sequence)
	aad := makeFileAAD(sessionID, sequence, kind)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, send.key[:])
	defer chacha20poly1305.reset(&ctx)
	chacha20poly1305.seal(
		&ctx,
		dst[FILE_PACKET_HEADER_SIZE:ciphertextEnd],
		dst[ciphertextEnd:total],
		nonce[:],
		aad[:],
		plaintext[1:],
	)
	return total, true
}

// Opens a file packet into dst as kind || plaintext, the attachment packet sealFilePacket was
// given. The strict counter accepts only the next sequence and moves only after the tag
// verifies. Allocates nothing. Every failure should end the session, as a control packet's
// does: the channel is reliable and ordered, so a gap or a bad tag is an attack or a bug.
openFilePacket :: proc(
	receive: ^ControlReceiveState,
	sessionID: SessionID,
	packet: []u8,
	dst: []u8,
) -> (
	n: int,
	result: FileOpenResult,
) {
	if !receive.active {
		return 0, .Inactive
	}
	if len(packet) < FILE_PACKET_HEADER_SIZE + TRANSPORT_TAG_SIZE {
		return 0, .Malformed
	}
	plaintextLength := len(packet) - FILE_PACKET_OVERHEAD
	if len(dst) < plaintextLength || bytesOverlap(packet, dst[:plaintextLength]) {
		return 0, .Malformed
	}
	sequence := endian.unchecked_get_u64le(packet[1:FILE_PACKET_HEADER_SIZE])
	if sequence != receive.nextSequence {
		return 0, .OutOfOrder
	}
	kind := packet[0]
	ciphertextEnd := len(packet) - TRANSPORT_TAG_SIZE
	nonce := makeVoiceNonce(.File, sequence)
	aad := makeFileAAD(sessionID, sequence, kind)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, receive.key[:])
	defer chacha20poly1305.reset(&ctx)
	if !chacha20poly1305.open(
		&ctx,
		dst[1:plaintextLength],
		nonce[:],
		aad[:],
		packet[FILE_PACKET_HEADER_SIZE:ciphertextEnd],
		packet[ciphertextEnd:],
	) {
		return 0, .BadTag
	}
	dst[0] = kind
	receive.nextSequence += 1
	return plaintextLength, .Ok
}

TransportState_init :: proc(role: SessionRole) -> TransportState {
	return TransportState{role = role, phase = .Disconnected, peerTrustState = .Unknown}
}

// Fills all eight channel halves from the derived keys and starts every counter at zero.
TransportState_activate :: proc(
	state: ^TransportState,
	sessionID: SessionID,
	keys: DirectionalTransportKeys,
	peerTrustState: PeerTrustState,
) {
	keysCopy := keys
	defer DirectionalTransportKeys_wipe(&keysCopy)

	TransportState_wipeKeys(state)
	state.phase = .Established
	state.peerTrustState = peerTrustState
	state.sessionID = sessionID
	state.controlSend = ChannelSendState {
		key    = keysCopy.sendKey[.Control],
		active = true,
	}
	state.controlReceive = ControlReceiveState {
		key    = keysCopy.receiveKey[.Control],
		active = true,
	}
	state.voiceSend = ChannelSendState {
		key    = keysCopy.sendKey[.Voice],
		active = true,
	}
	state.voiceReceive = VoiceReceiveState {
		key    = keysCopy.receiveKey[.Voice],
		active = true,
	}
	state.fileSend = ChannelSendState {
		key    = keysCopy.sendKey[.File],
		active = true,
	}
	state.fileReceive = ControlReceiveState {
		key    = keysCopy.receiveKey[.File],
		active = true,
	}
	state.videoSend = ChannelSendState {
		key    = keysCopy.sendKey[.Video],
		active = true,
	}
	state.videoReceive = VideoReceiveState {
		key    = keysCopy.receiveKey[.Video],
		active = true,
	}
}

// Moves the voice halves out to the thread that will own them and zeroes them here, so the
// control side can never seal or open voice traffic afterwards (and two copies of one send
// counter can never both be in use).
TransportState_takeVoiceState :: proc(
	state: ^TransportState,
) -> (
	send: ChannelSendState,
	receive: VoiceReceiveState,
) {
	send = state.voiceSend
	receive = state.voiceReceive
	ChannelSendState_wipe(&state.voiceSend)
	VoiceReceiveState_wipe(&state.voiceReceive)
	return send, receive
}

// Moves the video halves out to the thread that will own them (protocol 36: the server's network
// thread, NetworkVideoSessionOpen) and zeroes them here, for the same reason as
// TransportState_takeVoiceState: only one copy of a video send counter may ever be in use.
TransportState_takeVideoState :: proc(
	state: ^TransportState,
) -> (
	send: ChannelSendState,
	receive: VideoReceiveState,
) {
	send = state.videoSend
	receive = state.videoReceive
	ChannelSendState_wipe(&state.videoSend)
	VideoReceiveState_wipe(&state.videoReceive)
	return send, receive
}

// Moves the file halves out to the code that will own them for the session and zeroes them
// here (protocol 26). The server's router keeps them apart from its session copies, so no copy
// of a session written back can rewind the file send counter.
TransportState_takeFileState :: proc(
	state: ^TransportState,
) -> (
	send: ChannelSendState,
	receive: ControlReceiveState,
) {
	send = state.fileSend
	receive = state.fileReceive
	ChannelSendState_wipe(&state.fileSend)
	ControlReceiveState_wipe(&state.fileReceive)
	return send, receive
}

@(private = "file")
TransportState_wipeKeys :: proc(state: ^TransportState) {
	ChannelSendState_wipe(&state.controlSend)
	ControlReceiveState_wipe(&state.controlReceive)
	ChannelSendState_wipe(&state.voiceSend)
	VoiceReceiveState_wipe(&state.voiceReceive)
	ChannelSendState_wipe(&state.fileSend)
	ControlReceiveState_wipe(&state.fileReceive)
	ChannelSendState_wipe(&state.videoSend)
	VideoReceiveState_wipe(&state.videoReceive)
}

// Wipes every key and counter and returns to Disconnected, keeping only the role.
TransportState_reset :: proc(state: ^TransportState) {
	role := state.role
	crypto.zero_explicit(state, size_of(state^))
	state^ = TransportState_init(role)
}

// Wipes the state before its owner goes away. The struct owns no allocations.
TransportState_deinit :: proc(state: ^TransportState) {
	crypto.zero_explicit(state, size_of(state^))
}

TransportState_canEncrypt :: proc(state: ^TransportState) -> bool {
	return state.phase == .Established
}

// Whether the state holds session keys: from TransportState_activate until it is reset or wiped,
// also after the session ended (phase Failed). A state that has keys never goes back to
// readable packets (protocol 46, #290).
TransportState_hasKeys :: proc(state: ^TransportState) -> bool {
	return state.controlSend.active || state.controlReceive.active
}

TransportState_nextSendSequence :: proc(state: ^TransportState) -> (u64, bool) {
	if !TransportState_canEncrypt(state) {
		return 0, false
	}
	return ChannelSendState_nextSequence(&state.controlSend)
}

// Pure check of the strict control counter; openPacketForSession commits it after the tag
// verifies.
TransportState_checkReceiveSequence :: proc(state: ^TransportState, sequence: u64) -> bool {
	if !TransportState_canEncrypt(state) || !state.controlReceive.active {
		return false
	}
	return sequence == state.controlReceive.nextSequence
}

// The allocator is used for the encoding and its outgrown buffers too (cbor.marshal grows its
// output as it writes), so a WipingAllocator's wipes every copy.
buildPacket :: proc(
	messageType: MessageType,
	payload: any,
	allocator := context.allocator,
) -> (
	Packet,
	bool,
) {
	payloadBytes, err := cbor.marshal_into_bytes(payload, cbor.ENCODE_SMALL, allocator, allocator)
	if err != nil {
		return {}, false
	}

	return Packet{messageType = messageType, payload = payloadBytes}, true
}

marshalPacket :: proc(packet: Packet, allocator := context.allocator) -> ([]u8, bool) {
	packetBytes, err := cbor.marshal_into_bytes(packet, cbor.ENCODE_SMALL, allocator, allocator)
	if err != nil {
		return nil, false
	}
	return packetBytes, true
}

buildPacketBytes :: proc(messageType: MessageType, payload: any) -> ([]u8, bool) {
	packet, ok := buildPacket(messageType, payload)
	if !ok {
		return nil, false
	}
	defer delete(packet.payload)

	return marshalPacket(packet)
}

sealPacketForSession :: proc(
	state: ^TransportState,
	messageType: MessageType,
	payload: any,
) -> (
	Packet,
	bool,
) {
	if !TransportState_canEncrypt(state) {
		return {}, false
	}

	// Both CBOR buffers hold the plaintext (an invite code in ClientRegister, a message's text,
	// key material), so they are encoded with a WipingAllocator: the copies cbor.marshal
	// outgrows are wiped as it grows them (#111), and the buffers themselves when they are
	// freed through it here. The bytes past len were never written.
	wiping := WipingAllocator {
		backing = context.allocator,
	}
	wipingAllocator := WipingAllocator_allocator(&wiping)
	innerPacket, buildOK := buildPacket(messageType, payload, wipingAllocator)
	if !buildOK {
		return {}, false
	}
	defer delete(innerPacket.payload, wipingAllocator)

	innerPacketBytes, marshalOK := marshalPacket(innerPacket, wipingAllocator)
	if !marshalOK {
		return {}, false
	}
	defer delete(innerPacketBytes, wipingAllocator)

	sequence, sequenceOK := TransportState_nextSendSequence(state)
	if !sequenceOK {
		return {}, false
	}

	nonce, tag, ciphertext, sealOK := sealTransportPayload(
		state.controlSend.key,
		state.sessionID,
		.Control,
		sequence,
		innerPacketBytes,
	)
	if !sealOK {
		return {}, false
	}

	envelope := EncryptedPacket {
		sessionID  = state.sessionID,
		sequence   = sequence,
		nonce      = nonce,
		tag        = tag,
		ciphertext = ciphertext,
	}

	envelopeBytes, envelopeOK := marshalCborValue(envelope)
	if !envelopeOK {
		delete(ciphertext)
		return {}, false
	}
	delete(ciphertext)

	return Packet{messageType = .EncryptedPacket, payload = envelopeBytes}, true
}

// Opens a control-channel packet. The strict counter accepts only the next sequence.
//
// The decrypted CBOR is wiped before it is freed, and the inner packet is decoded with a
// WipingAllocator, so the copies cbor.unmarshal outgrows while it reads a payload of more than
// 1 KiB are wiped too (#111). The returned payload is a block of the caller's context
// allocator; the caller frees it with wipeAndDeleteBytes once its handler is done, and decodes
// payloads that carry secrets with unmarshalSecretPayload (#189). An inner packet that does not
// decode is freed and wiped here, with the part of its payload that did (#197).
openPacketForSession :: proc(state: ^TransportState, outerPacket: Packet) -> (Packet, bool) {
	if !TransportState_canEncrypt(state) {
		return {}, false
	}
	if outerPacket.messageType != .EncryptedPacket {
		return {}, false
	}

	envelope: EncryptedPacket
	envelopeErr := cbor.unmarshal(
		outerPacket.payload,
		&envelope,
		temp_allocator = context.allocator,
	)
	defer delete(envelope.ciphertext)
	if envelopeErr != nil {
		return {}, false
	}

	if !constantTimeEqual(envelope.sessionID[:], state.sessionID[:]) {
		return {}, false
	}
	// Check first, commit only after the tag verifies, so a forged packet cannot advance the
	// counter. (A forged control packet ends the session anyway, but the order is the same
	// on every channel.)
	if !TransportState_checkReceiveSequence(state, envelope.sequence) {
		return {}, false
	}

	innerPacketBytes, ok := openTransportPayload(
		state.controlReceive.key,
		state.sessionID,
		.Control,
		envelope.sequence,
		envelope.nonce,
		envelope.tag,
		envelope.ciphertext,
	)
	if !ok {
		return {}, false
	}
	defer {
		crypto.zero_explicit(raw_data(innerPacketBytes), len(innerPacketBytes))
		delete(innerPacketBytes)
	}
	state.controlReceive.nextSequence += 1

	wiping := WipingAllocator {
		backing = context.allocator,
	}
	wipingAllocator := WipingAllocator_allocator(&wiping)
	innerPacket: Packet
	decodeErr := cbor.unmarshal_from_bytes(
		innerPacketBytes,
		&innerPacket,
		allocator = wipingAllocator,
		temp_allocator = wipingAllocator,
	)
	if decodeErr != nil {
		wipeAndDeleteBytes(&innerPacket.payload)
		return {}, false
	}

	return innerPacket, true
}
