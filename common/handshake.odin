package common

import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:crypto/ecdh"
import crypto_hash "core:crypto/hash"
import "core:crypto/hkdf"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:encoding/endian"

// The transport handshake, version 6 (protocol 56, #290). docs/protocol.md, "The Handshake", says
// what it does and docs/plan/2026-12-30-private-sign-in.md why.
//
//   ClientHello        readable: version and the client's two ephemeral keys
//   ServerHello        readable: the server's key and ephemeral values, signed over both hellos
//   ClientAuthRequest  sealed: who signs in, signed by their device over both hellos
//
// Integers are little-endian:
//
//   helloHash       = SHA-256("haychat transport v6 hello" || version u32 || sessionID (16)
//                     || clientEphemeralPublicKey (32) || clientKemPublicKey (1184)
//                     || serverIdentityPublicKey (32) || serverEphemeralPublicKey (32)
//                     || serverKemCiphertext (1088))
//   serverSignature = Ed25519(server key, "haychat transport v6 server signature" || helloHash)
//   identityHash    = SHA-256("haychat transport v6 client identity" || helloHash
//                     || serverSignature || identity)
//   clientSignature = Ed25519(device key, "haychat transport v6 client signature" || identityHash)
//
//   secret      = HKDF-Extract(salt = helloHash, ikm = ML-KEM secret (32) || X25519 secret (32))
//   identityKey = HKDF-Expand(secret, "haychat transport v6 identity key", 32)
//   sessionKeys = HKDF-Expand(secret, "haychat transport v6 session keys" || identityHash, 256)
//
// identity is a ClientIdentityPayload as CBOR: the signature and the session keys cover the bytes
// that the client sent, so a field added to it is under both without a change here. The sealed
// plaintext has one length, whoever signs in:
//
//   0    64  clientSignature
//   64    2  length n of identity, u16
//   66    n  identity
//   66+n     zeros, up to CLIENT_IDENTITY_PLAINTEXT_SIZE
//
// It is sealed with XChaCha20-Poly1305 under identityKey with a nonce of zeros and no additional
// data. The key seals one packet, ever: it comes from the ephemeral private keys of one attempt,
// which are wiped with it (answerServerHello), and from the whole hello.

HANDSHAKE_HELLO_DOMAIN :: "haychat transport v6 hello"
HANDSHAKE_SERVER_SIGNATURE_DOMAIN :: "haychat transport v6 server signature"
HANDSHAKE_IDENTITY_DOMAIN :: "haychat transport v6 client identity"
HANDSHAKE_CLIENT_SIGNATURE_DOMAIN :: "haychat transport v6 client signature"
HANDSHAKE_IDENTITY_KEY_INFO :: "haychat transport v6 identity key"
HANDSHAKE_SESSION_KEYS_INFO :: "haychat transport v6 session keys"
HANDSHAKE_SECRET_SIZE :: 32

// The largest identity of today needs less than half of it.
CLIENT_IDENTITY_PLAINTEXT_SIZE :: 512
CLIENT_IDENTITY_SEALED_SIZE :: CLIENT_IDENTITY_PLAINTEXT_SIZE + TRANSPORT_TAG_SIZE
@(private = "file")
CLIENT_IDENTITY_HEADER_SIZE :: AUTH_SIGNATURE_SIZE + 2

HandshakeSecretBytes :: [HANDSHAKE_SECRET_SIZE]u8
SealedClientIdentityBytes :: [CLIENT_IDENTITY_SEALED_SIZE]u8

// A ServerHello whose signature over the client's own hello was checked. Only verifyServerHello
// makes one, and a client can seal its identity for nothing else (answerServerHello).
VerifiedServerHello :: struct {
	hello:     ServerHello,
	helloHash: FingerprintBytes,
}

// What the server keeps from its ServerHello until the client says who it is. It names nobody, and
// is wiped with the first ClientAuthRequest, good or bad, or with the session.
ServerHandshake :: struct {
	clientEphemeralPublicKey: KeyExchangePublicKeyBytes,
	ephemeralPrivateKey:      ecdh.Private_Key,
	kemSharedSecret:          TransportKemSharedSecretBytes,
	helloHash:                FingerprintBytes,
	serverSignature:          SignatureBytes,
}

ServerHandshake_wipe :: proc(handshake: ^ServerHandshake) {
	ecdh.private_key_clear(&handshake.ephemeralPrivateKey)
	crypto.zero_explicit(handshake, size_of(handshake^))
}

ClientHelloError :: enum u8 {
	None,
	BadKeyExchangeKey, // the ML-KEM key fails FIPS 203's modulus check
	Failed, // no random bytes, or the server's own key does not sign
}

ClientAuthRequestError :: enum u8 {
	None,
	// The hello's X25519 key gives no secret, or the handshake was used before.
	BadKeyExchangeKey,
	// The identity does not open: made for another hello or another server, or changed on the way.
	NotOpened,
	Malformed, // it opens, and is not what a client seals
	BadSignature, // the device key in it did not sign it for this hello
}

@(private = "file")
hashHandshakeParts :: proc(parts: ..[]u8) -> FingerprintBytes {
	ctx: crypto_hash.Context
	crypto_hash.init(&ctx, .SHA256)
	for part in parts {
		crypto_hash.update(&ctx, part)
	}
	digest: FingerprintBytes
	crypto_hash.final(&ctx, digest[:])
	return digest
}

// What both signatures and every key rest on: each field of both hellos but the signature.
hashHandshakeHellos :: proc(
	clientHello: ClientHello,
	serverHello: ServerHello,
) -> FingerprintBytes {
	client, server := clientHello, serverHello
	domain := HANDSHAKE_HELLO_DOMAIN
	version: [4]u8
	endian.unchecked_put_u32le(version[:], client.version)
	return hashHandshakeParts(
		transmute([]u8)domain,
		version[:],
		server.sessionID[:],
		client.clientEphemeralPublicKey[:],
		client.clientKemPublicKey[:],
		server.serverIdentityPublicKey[:],
		server.serverEphemeralPublicKey[:],
		server.serverKemCiphertext[:],
	)
}

@(private = "file")
hashClientIdentity :: proc(
	helloHash: FingerprintBytes,
	serverSignature: SignatureBytes,
	identity: []u8,
) -> FingerprintBytes {
	helloHashCopy, serverSignatureCopy := helloHash, serverSignature
	domain := HANDSHAKE_IDENTITY_DOMAIN
	return hashHandshakeParts(
		transmute([]u8)domain,
		helloHashCopy[:],
		serverSignatureCopy[:],
		identity,
	)
}

@(private = "file")
HandshakeSignedMessage :: struct {
	bytes:  [64 + FINGERPRINT_SIZE]u8,
	length: int,
}
#assert(len(HANDSHAKE_SERVER_SIGNATURE_DOMAIN) <= 64)
#assert(len(HANDSHAKE_CLIENT_SIGNATURE_DOMAIN) <= 64)

@(private = "file")
handshakeSignedMessage :: proc(
	domain: string,
	hash: FingerprintBytes,
) -> (
	message: HandshakeSignedMessage,
) {
	hashCopy := hash
	message.length = copy(message.bytes[:], domain)
	message.length += copy(message.bytes[message.length:], hashCopy[:])
	return message
}

// Server: fills in serverHello's signature, over the hello that it answers.
signServerHello :: proc(
	privateKeyBytes: IdentityPrivateKeyBytes,
	clientHello: ClientHello,
	serverHello: ServerHello,
) -> (
	signed: ServerHello,
	helloHash: FingerprintBytes,
	ok: bool,
) {
	signed = serverHello
	helloHash = hashHandshakeHellos(clientHello, serverHello)
	message := handshakeSignedMessage(HANDSHAKE_SERVER_SIGNATURE_DOMAIN, helloHash)
	signature, signOK := signBytes(privateKeyBytes, message.bytes[:message.length])
	if !signOK {
		return {}, {}, false
	}
	signed.signature = signature
	return signed, helloHash, true
}

// Client: whether the holder of the key in serverHello answered this clientHello. It does not say
// whether that is the server the client wants: compare the key with the pin before you send
// anything.
verifyServerHello :: proc(
	clientHello: ClientHello,
	serverHello: ServerHello,
) -> (
	verified: VerifiedServerHello,
	ok: bool,
) {
	if serverHello.version != clientHello.version {
		return {}, false
	}
	helloHash := hashHandshakeHellos(clientHello, serverHello)
	message := handshakeSignedMessage(HANDSHAKE_SERVER_SIGNATURE_DOMAIN, helloHash)
	if !verifySignature(
		serverHello.serverIdentityPublicKey,
		message.bytes[:message.length],
		serverHello.signature,
	) {
		return {}, false
	}
	return VerifiedServerHello{hello = serverHello, helloHash = helloHash}, true
}

// The caller wipes the secret. The two shared secrets are the caller's too.
deriveHandshakeSecret :: proc(
	helloHash: FingerprintBytes,
	kemSharedSecret: TransportKemSharedSecretBytes,
	sharedSecret: SharedSecretBytes,
) -> (
	secret: HandshakeSecretBytes,
) {
	salt := helloHash
	kemSharedSecretCopy, sharedSecretCopy := kemSharedSecret, sharedSecret
	ikm: [TRANSPORT_KEM_SHARED_SECRET_SIZE + SHARED_SECRET_SIZE]u8
	copy(ikm[:TRANSPORT_KEM_SHARED_SECRET_SIZE], kemSharedSecretCopy[:])
	copy(ikm[TRANSPORT_KEM_SHARED_SECRET_SIZE:], sharedSecretCopy[:])
	hkdf.extract(.SHA256, salt[:], ikm[:], secret[:])
	crypto.zero_explicit(&ikm, size_of(ikm))
	crypto.zero_explicit(&kemSharedSecretCopy, size_of(kemSharedSecretCopy))
	crypto.zero_explicit(&sharedSecretCopy, size_of(sharedSecretCopy))
	return secret
}

// The key of the one sealed ClientAuthRequest.
deriveClientIdentityKey :: proc(secret: ^HandshakeSecretBytes) -> (key: TransportKey) {
	info := HANDSHAKE_IDENTITY_KEY_INFO
	hkdf.expand(.SHA256, secret[:], transmute([]u8)info, key[:])
	return key
}

// Expands the handshake's secret into eight keys, in this fixed order: control client→server,
// control server→client, voice client→server, voice server→client, file client→server, file
// server→client, video client→server, video server→client. identityHash makes them depend on who
// signed in, and on what they claimed.
deriveTransportKeySet :: proc(
	secret: ^HandshakeSecretBytes,
	identityHash: FingerprintBytes,
) -> (
	keySet: TransportKeySet,
) {
	identityHashCopy := identityHash
	info: [len(HANDSHAKE_SESSION_KEYS_INFO) + FINGERPRINT_SIZE]u8
	copy(info[:], HANDSHAKE_SESSION_KEYS_INFO)
	copy(info[len(HANDSHAKE_SESSION_KEYS_INFO):], identityHashCopy[:])
	okm: [TRANSPORT_KEY_COUNT][TRANSPORT_KEY_SIZE]u8
	defer crypto.zero_explicit(&okm, size_of(okm))
	hkdf.expand(.SHA256, secret[:], info[:], (cast([^]u8)&okm)[:size_of(okm)])

	keySet.clientToServer[.Control] = okm[0]
	keySet.serverToClient[.Control] = okm[1]
	keySet.clientToServer[.Voice] = okm[2]
	keySet.serverToClient[.Voice] = okm[3]
	keySet.clientToServer[.File] = okm[4]
	keySet.serverToClient[.File] = okm[5]
	keySet.clientToServer[.Video] = okm[6]
	keySet.serverToClient[.Video] = okm[7]
	return keySet
}

deriveDirectionalTransportKeys :: proc(
	role: SessionRole,
	secret: ^HandshakeSecretBytes,
	identityHash: FingerprintBytes,
) -> (
	keys: DirectionalTransportKeys,
) {
	keySet := deriveTransportKeySet(secret, identityHash)
	defer crypto.zero_explicit(&keySet, size_of(keySet))
	switch role {
	case .Client:
		keys.sendKey = keySet.clientToServer
		keys.receiveKey = keySet.serverToClient
	case .Server:
		keys.sendKey = keySet.serverToClient
		keys.receiveKey = keySet.clientToServer
	}
	return keys
}

// Client: says who signs in, to the server that verified names, and derives the session's keys.
// Both ephemeral private keys are cleared, also when it fails: nothing after this needs them, and
// no second identity can be sealed under the same key. The caller has compared the server's key
// with its pin.
answerServerHello :: proc(
	verified: VerifiedServerHello,
	ephemeralPrivateKey: ^ecdh.Private_Key,
	kemPrivateKey: ^mlkem.Decapsulation_Key,
	devicePrivateKey: IdentityPrivateKeyBytes,
	identity: ClientIdentityPayload,
) -> (
	request: ClientAuthRequestPayload,
	keys: DirectionalTransportKeys,
	ok: bool,
) {
	sharedSecret, sharedSecretOK := deriveSharedSecret(
		ephemeralPrivateKey,
		verified.hello.serverEphemeralPublicKey,
	)
	defer crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
	ecdh.private_key_clear(ephemeralPrivateKey)
	kemSharedSecret, kemSharedSecretOK := transportKemDecapsulate(
		kemPrivateKey,
		verified.hello.serverKemCiphertext,
	)
	defer crypto.zero_explicit(&kemSharedSecret, size_of(kemSharedSecret))
	if !sharedSecretOK || !kemSharedSecretOK {
		return {}, {}, false
	}
	secret := deriveHandshakeSecret(verified.helloHash, kemSharedSecret, sharedSecret)
	defer crypto.zero_explicit(&secret, size_of(secret))

	identityBytes, encodeErr := cbor.marshal(identity)
	if encodeErr != nil {
		return {}, {}, false
	}
	defer delete(identityBytes)
	if len(identityBytes) > CLIENT_IDENTITY_PLAINTEXT_SIZE - CLIENT_IDENTITY_HEADER_SIZE {
		return {}, {}, false
	}
	identityHash := hashClientIdentity(
		verified.helloHash,
		verified.hello.signature,
		identityBytes,
	)
	message := handshakeSignedMessage(HANDSHAKE_CLIENT_SIGNATURE_DOMAIN, identityHash)
	signature, signOK := signBytes(devicePrivateKey, message.bytes[:message.length])
	if !signOK {
		return {}, {}, false
	}

	plaintext: [CLIENT_IDENTITY_PLAINTEXT_SIZE]u8
	copy(plaintext[:AUTH_SIGNATURE_SIZE], signature[:])
	endian.unchecked_put_u16le(plaintext[AUTH_SIGNATURE_SIZE:], u16(len(identityBytes)))
	copy(plaintext[CLIENT_IDENTITY_HEADER_SIZE:], identityBytes)
	identityKey := deriveClientIdentityKey(&secret)
	defer crypto.zero_explicit(&identityKey, size_of(identityKey))
	nonce: TransportNonce
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, identityKey[:])
	defer chacha20poly1305.reset(&ctx)
	chacha20poly1305.seal(
		&ctx,
		request.sealedIdentity[:CLIENT_IDENTITY_PLAINTEXT_SIZE],
		request.sealedIdentity[CLIENT_IDENTITY_PLAINTEXT_SIZE:],
		nonce[:],
		nil,
		plaintext[:],
	)
	return request, deriveDirectionalTransportKeys(.Client, &secret, identityHash), true
}

// Server: answers a hello of this protocol version with fresh values. handshake is the caller's to
// wipe; after an error there is nothing in it.
answerClientHello :: proc(
	clientHello: ClientHello,
	serverIdentityPrivateKey: IdentityPrivateKeyBytes,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
) -> (
	serverHello: ServerHello,
	handshake: ServerHandshake,
	error: ClientHelloError,
) {
	// First: a key that is no ML-KEM key ends it before the server makes anything else.
	kemCiphertext, kemSharedSecret, kemOK := transportKemEncapsulate(clientHello.clientKemPublicKey)
	defer crypto.zero_explicit(&kemSharedSecret, size_of(kemSharedSecret))
	if !kemOK {
		return {}, {}, .BadKeyExchangeKey
	}
	sessionID, sessionIDOK := generateSessionID()
	if !sessionIDOK {
		return {}, {}, .Failed
	}
	ephemeralPrivateKey, ephemeralPublicKey, ephemeralOK := generateKeyExchangeKeyPair()
	defer ecdh.private_key_clear(&ephemeralPrivateKey)
	if !ephemeralOK {
		return {}, {}, .Failed
	}
	signed, helloHash, signOK := signServerHello(
		serverIdentityPrivateKey,
		clientHello,
		ServerHello {
			version = clientHello.version,
			sessionID = sessionID,
			serverIdentityPublicKey = serverIdentityPublicKey,
			serverEphemeralPublicKey = ephemeralPublicKey,
			serverKemCiphertext = kemCiphertext,
		},
	)
	if !signOK {
		return {}, {}, .Failed
	}
	return signed,
		ServerHandshake {
			clientEphemeralPublicKey = clientHello.clientEphemeralPublicKey,
			ephemeralPrivateKey = ephemeralPrivateKey,
			kemSharedSecret = kemSharedSecret,
			helloHash = helloHash,
			serverSignature = signed.signature,
		},
		.None
}

// Server: opens the identity, checks that its device signed it for this hello, and derives the
// session's keys. handshake is wiped whatever comes out, so a hello allows one try. identity's
// name is the caller's to delete; after an error there is none.
//
// The signature proves that the peer has the device key, and says which account it claims. Whether
// the device may speak for that account is for the database to say.
openClientAuthRequest :: proc(
	handshake: ^ServerHandshake,
	request: ClientAuthRequestPayload,
) -> (
	identity: ClientIdentityPayload,
	keys: DirectionalTransportKeys,
	error: ClientAuthRequestError,
) {
	defer ServerHandshake_wipe(handshake)
	sharedSecret, sharedSecretOK := deriveSharedSecret(
		&handshake.ephemeralPrivateKey,
		handshake.clientEphemeralPublicKey,
	)
	defer crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
	if !sharedSecretOK {
		return {}, {}, .BadKeyExchangeKey
	}
	secret := deriveHandshakeSecret(handshake.helloHash, handshake.kemSharedSecret, sharedSecret)
	defer crypto.zero_explicit(&secret, size_of(secret))

	sealed := request.sealedIdentity
	plaintext: [CLIENT_IDENTITY_PLAINTEXT_SIZE]u8
	identityKey := deriveClientIdentityKey(&secret)
	defer crypto.zero_explicit(&identityKey, size_of(identityKey))
	nonce: TransportNonce
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, identityKey[:])
	defer chacha20poly1305.reset(&ctx)
	if !chacha20poly1305.open(
		&ctx,
		plaintext[:],
		nonce[:],
		nil,
		sealed[:CLIENT_IDENTITY_PLAINTEXT_SIZE],
		sealed[CLIENT_IDENTITY_PLAINTEXT_SIZE:],
	) {
		return {}, {}, .NotOpened
	}

	signature: SignatureBytes
	copy(signature[:], plaintext[:AUTH_SIGNATURE_SIZE])
	length := int(endian.unchecked_get_u16le(plaintext[AUTH_SIGNATURE_SIZE:]))
	if length > CLIENT_IDENTITY_PLAINTEXT_SIZE - CLIENT_IDENTITY_HEADER_SIZE {
		return {}, {}, .Malformed
	}
	identityBytes := plaintext[CLIENT_IDENTITY_HEADER_SIZE:][:length]
	if !isZeroPadding(plaintext[CLIENT_IDENTITY_HEADER_SIZE + length:]) {
		return {}, {}, .Malformed
	}
	decodeErr := cbor.unmarshal(identityBytes, &identity, temp_allocator = context.allocator)
	if decodeErr != nil {
		delete(identity.nickname)
		return {}, {}, .Malformed
	}
	identityHash := hashClientIdentity(
		handshake.helloHash,
		handshake.serverSignature,
		identityBytes,
	)
	message := handshakeSignedMessage(HANDSHAKE_CLIENT_SIGNATURE_DOMAIN, identityHash)
	if !verifySignature(
		IdentityPublicKeyBytes(identity.clientDeviceKey),
		message.bytes[:message.length],
		signature,
	) {
		delete(identity.nickname)
		return {}, {}, .BadSignature
	}
	return identity, deriveDirectionalTransportKeys(.Server, &secret, identityHash), .None
}

// Padding is zeros, and what holds anything else was not made by a HayChat that keeps to this
// protocol. It is only looked at after the seal opened, so there is no secret in how long it takes.
isZeroPadding :: proc(padding: []u8) -> bool {
	for value in padding {
		if value != 0 {
			return false
		}
	}
	return true
}

// The smallest size of the plaintext of what the server says to a session that is not signed in.
// Every ban fits (ADMIN_REASON_MAX_BYTES and its sentence), and so does the reason of a declined
// sign-up request (at most REGISTRATION_REASON_MAX_CHARS characters) up to about 1,900 bytes.
SIGN_IN_ANSWER_PADDED_SIZE :: 2048

// The size that a plaintext of length bytes is padded to: SIGN_IN_ANSWER_PADDED_SIZE, doubled until
// it fits. So an answer's size says neither which refusal it is nor how long its text is, and one
// that is larger (a device refusal with the account's lists) says only the doubling.
signInAnswerPaddedSize :: proc(length: int) -> int {
	size := SIGN_IN_ANSWER_PADDED_SIZE
	for size < length {
		size *= 2
	}
	return size
}
