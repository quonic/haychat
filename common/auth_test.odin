package common

import "core:crypto/chacha20poly1305"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/endian"
import "core:encoding/cbor"
import "core:fmt"
import "core:testing"

@(test)
testIdentityKeyEncodingAndSignatures :: proc(t: ^testing.T) {
	_ = t

	privateKeyBytes, publicKeyBytes, ok := generateIdentityKeyPair()
	assert(ok, "expected identity key generation to succeed")

	privateKeyHex := identityPrivateKeyToHex(privateKeyBytes)
	publicKeyHex := identityPublicKeyToHex(publicKeyBytes)
	defer delete(privateKeyHex)
	defer delete(publicKeyHex)

	decodedPrivateKeyBytes, privateKeyDecodeOK := identityPrivateKeyFromHex(privateKeyHex)
	decodedPublicKeyBytes, publicKeyDecodeOK := identityPublicKeyFromHex(publicKeyHex)
	assert(privateKeyDecodeOK, "expected private key hex decode to succeed")
	assert(publicKeyDecodeOK, "expected public key hex decode to succeed")
	assert(
		constantTimeEqual(privateKeyBytes[:], decodedPrivateKeyBytes[:]),
		"expected decoded private key bytes to match original bytes",
	)
	assert(
		constantTimeEqual(publicKeyBytes[:], decodedPublicKeyBytes[:]),
		"expected decoded public key bytes to match original bytes",
	)

	payloadText := "haychat-auth-test"
	payload := transmute([]u8)(payloadText)
	signature, signOK := signBytes(privateKeyBytes, payload)
	assert(signOK, "expected signing to succeed")
	assert(
		verifySignature(publicKeyBytes, payload, signature),
		"expected signature verification to succeed",
	)
}

@(test)
testClientAuthProofBindsNickname :: proc(t: ^testing.T) {
	_ = t

	privateKey, publicKey, identityOK := generateIdentityKeyPair()
	assert(identityOK, "expected client identity key generation to succeed")
	sessionID, sessionIDOK := generateSessionID()
	assert(sessionIDOK, "expected session ID generation to succeed")
	challenge, challengeOK := generateAuthChallenge()
	assert(challengeOK, "expected auth challenge generation to succeed")
	_, ephemeralPublicKey, ephemeralOK := generateKeyExchangeKeyPair()
	assert(ephemeralOK, "expected client ephemeral key generation to succeed")
	_, serverEphemeralPublicKey, serverEphemeralOK := generateKeyExchangeKeyPair()
	assert(serverEphemeralOK, "expected server ephemeral key generation to succeed")
	deviceKey := DevicePublicKeyBytes(publicKey)

	proof := buildClientAuthProof(
		sessionID,
		challenge,
		"hayseed",
		deviceKey,
		ephemeralPublicKey,
		{},
		{},
		serverEphemeralPublicKey,
		{},
		ClientSignInClaims{accountKey = publicKey},
	)
	request, requestOK := signClientAuthRequest(privateKey, proof)
	assert(requestOK, "expected client auth request signing to succeed")
	assert(
		verifyClientAuthRequestSignature(deviceKey, proof, request),
		"expected original nickname proof to verify",
	)

	tamperedProof := proof
	tamperedProof.nickname = "other-user"
	assert(
		!verifyClientAuthRequestSignature(deviceKey, tamperedProof, request),
		"expected changed nickname to invalidate client auth signature",
	)

	// Protocol 50 (#86): nobody on the way can change what the device claims, neither in the
	// request alone nor in what the server makes of it.
	changes := [?]proc(claims: ^ClientSignInClaims) {
		proc(claims: ^ClientSignInClaims) {claims.accountKey[0] ~= 1},
		proc(claims: ^ClientSignInClaims) {claims.registering = !claims.registering},
		proc(claims: ^ClientSignInClaims) {claims.renameAccount = !claims.renameAccount},
	}
	for change, index in changes {
		changed := request
		change(&changed.claims)
		assert(
			!verifyClientAuthRequestSignature(deviceKey, proof, changed),
			fmt.tprintf("expected claim %d to be the proof's", index),
		)
		serverProof := proof
		serverProof.claims = changed.claims
		assert(
			!verifyClientAuthRequestSignature(deviceKey, serverProof, changed),
			fmt.tprintf("expected the signature to cover claim %d", index),
		)
	}
	other := deviceKey
	other[0] ~= 1
	assert(
		!verifyClientAuthRequestSignature(other, proof, request),
		"expected another device's key to refuse the signature",
	)
}

@(test)
testSharedSecretDerivationMatches :: proc(t: ^testing.T) {
	_ = t

	clientPrivateKey, clientPublicKey, clientOK := generateKeyExchangeKeyPair()
	assert(clientOK, "expected client key exchange generation to succeed")
	defer ecdh.private_key_clear(&clientPrivateKey)

	serverPrivateKey, serverPublicKey, serverOK := generateKeyExchangeKeyPair()
	assert(serverOK, "expected server key exchange generation to succeed")
	defer ecdh.private_key_clear(&serverPrivateKey)

	clientSharedSecret, clientSharedSecretOK := deriveSharedSecret(
		&clientPrivateKey,
		serverPublicKey,
	)
	serverSharedSecret, serverSharedSecretOK := deriveSharedSecret(
		&serverPrivateKey,
		clientPublicKey,
	)
	assert(clientSharedSecretOK, "expected client shared secret derivation to succeed")
	assert(serverSharedSecretOK, "expected server shared secret derivation to succeed")
	assert(
		constantTimeEqual(clientSharedSecret[:], serverSharedSecret[:]),
		"expected both peers to derive the same shared secret",
	)
}

@(test)
testEncryptedPacketRoundTripAndReplayProtection :: proc(t: ^testing.T) {
	_ = t

	clientPrivateKey, clientPublicKey, clientOK := generateKeyExchangeKeyPair()
	assert(clientOK, "expected client key exchange generation to succeed")
	defer ecdh.private_key_clear(&clientPrivateKey)

	serverPrivateKey, serverPublicKey, serverOK := generateKeyExchangeKeyPair()
	assert(serverOK, "expected server key exchange generation to succeed")
	defer ecdh.private_key_clear(&serverPrivateKey)

	clientSharedSecret, clientSharedSecretOK := deriveSharedSecret(
		&clientPrivateKey,
		serverPublicKey,
	)
	serverSharedSecret, serverSharedSecretOK := deriveSharedSecret(
		&serverPrivateKey,
		clientPublicKey,
	)
	assert(clientSharedSecretOK, "expected client shared secret derivation to succeed")
	assert(serverSharedSecretOK, "expected server shared secret derivation to succeed")

	sessionID, sessionIDOK := generateSessionID()
	assert(sessionIDOK, "expected session ID generation to succeed")

	transcriptText := "transport-transcript"
	transcriptHash := hashBytes(transmute([]u8)(transcriptText))
	kemSharedSecret: TransportKemSharedSecretBytes
	kemSharedSecret[0] = 1
	clientKeys := deriveDirectionalTransportKeys(
		.Client,
		sessionID,
		kemSharedSecret,
		clientSharedSecret,
		transcriptHash,
	)
	serverKeys := deriveDirectionalTransportKeys(
		.Server,
		sessionID,
		kemSharedSecret,
		serverSharedSecret,
		transcriptHash,
	)

	clientState := TransportState_init(.Client)
	serverState := TransportState_init(.Server)
	TransportState_activate(&clientState, sessionID, clientKeys, .Trusted)
	TransportState_activate(&serverState, sessionID, serverKeys, .Trusted)

	sealedPacket, sealOK := sealPacketForSession(
		&clientState,
		.ServerAuthSuccess,
		ServerAuthSuccessPayload{userId = 42, message = "ok"},
	)
	assert(sealOK, "expected packet sealing to succeed")
	defer delete(sealedPacket.payload)
	assert(
		sealedPacket.messageType == .EncryptedPacket,
		"expected outer packet to use encrypted packet message type",
	)

	openedPacket, openOK := openPacketForSession(&serverState, sealedPacket)
	assert(openOK, "expected packet opening to succeed")
	defer delete(openedPacket.payload)
	assert(
		openedPacket.messageType == .ServerAuthSuccess,
		"expected inner packet message type to match original type",
	)

	payload: ServerAuthSuccessPayload
	payloadErr := cbor.unmarshal(openedPacket.payload, &payload)
	assert(payloadErr == nil, "expected decrypted payload CBOR decode to succeed")
	defer ServerAuthSuccessPayload_deinit(&payload)
	assert(payload.userId == 42, "expected decrypted payload user ID to match original value")
	assert(payload.message == "ok", "expected decrypted payload message to match original value")

	_, replayOK := openPacketForSession(&serverState, sealedPacket)
	assert(!replayOK, "expected replayed packet to be rejected by sequence checks")
}

// Fixed handshake outputs for the transport key tests: session ID 00..0f, ML-KEM shared secret
// 60..7f, X25519 shared secret 20..3f, transcript hash 40..5f.
@(private = "file")
testFixedKeyInputs :: proc() -> (
	SessionID,
	TransportKemSharedSecretBytes,
	SharedSecretBytes,
	FingerprintBytes,
) {
	sessionID: SessionID
	kemSharedSecret: TransportKemSharedSecretBytes
	sharedSecret: SharedSecretBytes
	transcriptHash: FingerprintBytes
	for index in 0 ..< SESSION_ID_SIZE {
		sessionID[index] = u8(index)
	}
	for index in 0 ..< TRANSPORT_KEM_SHARED_SECRET_SIZE {
		kemSharedSecret[index] = u8(0x60 + index)
	}
	for index in 0 ..< SHARED_SECRET_SIZE {
		sharedSecret[index] = u8(0x20 + index)
	}
	for index in 0 ..< FINGERPRINT_SIZE {
		transcriptHash[index] = u8(0x40 + index)
	}
	return sessionID, kemSharedSecret, sharedSecret, transcriptHash
}

// A client and a server transport activated from the fixed inputs, as after a handshake.
@(private = "file")
testActivatedTransportPair :: proc() -> (client: TransportState, server: TransportState) {
	sessionID, kemSharedSecret, sharedSecret, transcriptHash := testFixedKeyInputs()
	clientKeys := deriveDirectionalTransportKeys(
		.Client,
		sessionID,
		kemSharedSecret,
		sharedSecret,
		transcriptHash,
	)
	serverKeys := deriveDirectionalTransportKeys(
		.Server,
		sessionID,
		kemSharedSecret,
		sharedSecret,
		transcriptHash,
	)
	client = TransportState_init(.Client)
	server = TransportState_init(.Server)
	TransportState_activate(&client, sessionID, clientKeys, .Trusted)
	TransportState_activate(&server, sessionID, serverKeys, .Trusted)
	return client, server
}

@(private = "file")
testBytesAreZero :: proc(data: []u8) -> bool {
	for value in data {
		if value != 0 {
			return false
		}
	}
	return true
}

@(private = "file")
testStructIsZero :: proc(value: ^$T) -> bool {
	return testBytesAreZero(([^]u8)(value)[:size_of(T)])
}

@(private = "file")
testKeyFromHex :: proc(hexValue: string) -> TransportKey {
	key: TransportKey
	ok := decodeHexIntoBuffer(hexValue, key[:])
	assert(ok, fmt.tprintf("expected test vector %q to be a 32-byte hex key", hexValue))
	return key
}

@(private = "file")
testKeysEqual :: proc(a, b: TransportKey) -> bool {
	aCopy, bCopy := a, b
	return constantTimeEqual(aCopy[:], bCopy[:])
}

// Seals one voice datagram from send and returns it in a fixed buffer.
@(private = "file")
testSealVoice :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	plaintext: []u8,
) -> (
	datagram: [128]u8,
	length: int,
) {
	n, ok := sealVoiceDatagram(send, sessionID, plaintext, datagram[:])
	assert(ok, "expected sealing a voice datagram to succeed")
	return datagram, n
}

// Opens a voice datagram with a transport's own voice receive half and session ID.
@(private = "file")
testOpenVoice :: proc(
	state: ^TransportState,
	datagram: []u8,
	dst: []u8,
) -> (
	int,
	VoiceOpenResult,
) {
	return openVoiceDatagram(&state.voiceReceive, state.sessionID, datagram, dst)
}

// Opens voice ciphertext with an explicit nonce and AAD, bypassing openVoiceDatagram, so tests
// can show which inputs the tag binds.
@(private = "file")
testOpenVoiceRaw :: proc(
	key: TransportKey,
	nonce: TransportNonce,
	aad: []u8,
	ciphertext: []u8,
	tag: []u8,
) -> bool {
	keyCopy, nonceCopy := key, nonce
	opened: [128]u8
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, keyCopy[:])
	defer chacha20poly1305.reset(&ctx)
	return chacha20poly1305.open(&ctx, opened[:len(ciphertext)], nonceCopy[:], aad, ciphertext, tag)
}

@(test)
testTransportKeyDerivationVector :: proc(t: ^testing.T) {
	_ = t
	sessionID, kemSharedSecret, sharedSecret, transcriptHash := testFixedKeyInputs()
	keySet := deriveTransportKeySet(sessionID, kemSharedSecret, sharedSecret, transcriptHash)

	// HKDF-SHA256(salt = sessionID || transcriptHash, ikm = kemSharedSecret || sharedSecret,
	// info = "haychat transport v5", 256 bytes), computed independently of this code (Python's
	// hmac and hashlib). If this changes, clients and servers built before and after cannot
	// talk to each other.
	expected := [8]string {
		"f9e2d7045cd3cb56cca726684af6fc661d90307471ff3f3e79aeea173d30bc09",
		"da87a9c30ce67cc53e3df5146363f8afc4857a7da3f44c833a457f2c820c3d45",
		"5970033536b8a5f9653c0fd3b30ce2b8f6e0930677660e3832618315808bb150",
		"e6881534da788a2dba3b09886d405841d7ad52ebd3c87820f2e71cdca1835f2e",
		"6d2064079293243285bafc514a701aeca3aa1cea255d8841d5b2ccc04a274b8c",
		"f7153ed59755a01e685ebed9345caf856419a410b551ad1334bd74bc429a81ff",
		"2b8d429b62b9bfa5d69473dd94ae644337f707b2adb3702d38453f97262b1dce",
		"9d2f4dc29ced1f9224e7838c23c4e9e20091a8995b23338bc24cec7a22778bb3",
	}
	derived := [8]TransportKey {
		keySet.clientToServer[.Control],
		keySet.serverToClient[.Control],
		keySet.clientToServer[.Voice],
		keySet.serverToClient[.Voice],
		keySet.clientToServer[.File],
		keySet.serverToClient[.File],
		keySet.clientToServer[.Video],
		keySet.serverToClient[.Video],
	}
	names := [8]string {
		"control client->server",
		"control server->client",
		"voice client->server",
		"voice server->client",
		"file client->server",
		"file server->client",
		"video client->server",
		"video server->client",
	}
	for index in 0 ..< 8 {
		assert(
			testKeysEqual(derived[index], testKeyFromHex(expected[index])),
			fmt.tprintf("expected the %s key to match the fixed test vector", names[index]),
		)
	}

	clientKeys := deriveDirectionalTransportKeys(
		.Client,
		sessionID,
		kemSharedSecret,
		sharedSecret,
		transcriptHash,
	)
	serverKeys := deriveDirectionalTransportKeys(
		.Server,
		sessionID,
		kemSharedSecret,
		sharedSecret,
		transcriptHash,
	)
	for channel in TransportChannel {
		assert(
			testKeysEqual(clientKeys.sendKey[channel], keySet.clientToServer[channel]),
			fmt.tprintf("expected the client to send with the %v client->server key", channel),
		)
		assert(
			testKeysEqual(clientKeys.receiveKey[channel], keySet.serverToClient[channel]),
			fmt.tprintf("expected the client to receive with the %v server->client key", channel),
		)
		assert(
			testKeysEqual(clientKeys.sendKey[channel], serverKeys.receiveKey[channel]),
			fmt.tprintf("expected client send and server receive %v keys to match", channel),
		)
		assert(
			testKeysEqual(serverKeys.sendKey[channel], clientKeys.receiveKey[channel]),
			fmt.tprintf("expected server send and client receive %v keys to match", channel),
		)
	}
}

@(test)
testTransportKeysAreDistinct :: proc(t: ^testing.T) {
	_ = t
	sessionID, kemSharedSecret, sharedSecret, transcriptHash := testFixedKeyInputs()
	randomSessionID, sessionIDOK := generateSessionID()
	assert(sessionIDOK, "expected session ID generation to succeed")

	for id in ([]SessionID{sessionID, randomSessionID}) {
		keySet := deriveTransportKeySet(id, kemSharedSecret, sharedSecret, transcriptHash)
		keys := [8]TransportKey {
			keySet.clientToServer[.Control],
			keySet.serverToClient[.Control],
			keySet.clientToServer[.Voice],
			keySet.serverToClient[.Voice],
			keySet.clientToServer[.File],
			keySet.serverToClient[.File],
			keySet.clientToServer[.Video],
			keySet.serverToClient[.Video],
		}
		for a in 0 ..< 8 {
			assert(!testBytesAreZero(keys[a][:]), fmt.tprintf("expected key %d to be non-zero", a))
			for b in a + 1 ..< 8 {
				assert(
					!testKeysEqual(keys[a], keys[b]),
					fmt.tprintf("expected derived keys %d and %d to differ", a, b),
				)
			}
		}
	}

	otherSessionKeys := deriveTransportKeySet(
		randomSessionID,
		kemSharedSecret,
		sharedSecret,
		transcriptHash,
	)
	fixedKeys := deriveTransportKeySet(sessionID, kemSharedSecret, sharedSecret, transcriptHash)
	assert(
		!testKeysEqual(otherSessionKeys.clientToServer[.Voice], fixedKeys.clientToServer[.Voice]),
		"expected a different session ID to derive a different voice key",
	)
}

@(test)
testTransportNonceAndAADLayout :: proc(t: ^testing.T) {
	_ = t
	assert(u8(TransportChannel.Control) == 1, "expected the control channel to be ENet channel 1")
	assert(u8(TransportChannel.Voice) == 2, "expected the voice channel to be ENet channel 2")
	assert(u8(TransportChannel.Video) == 3, "expected the video channel to be ENet channel 3")
	assert(
		TRANSPORT_HKDF_INFO == "haychat transport v5",
		fmt.tprintf("expected key schedule v5, got %q", TRANSPORT_HKDF_INFO),
	)
	assert(TRANSPORT_KEY_COUNT == 8, "expected eight transport keys")
	assert(TRANSPORT_NONCE_SIZE == 24, "expected a 24-byte XChaCha20 nonce")
	assert(TRANSPORT_AAD_SIZE == 25, "expected a 25-byte AAD (session, channel, sequence)")
	assert(VOICE_DATAGRAM_OVERHEAD == 25, "expected 25 bytes of voice envelope overhead")

	nonce := makeVoiceNonce(.Voice, 0x0807060504030201)
	expectedNonce := TransportNonce{0 = 2, 1 = 1, 2 = 2, 3 = 3, 4 = 4, 5 = 5, 6 = 6, 7 = 7, 8 = 8}
	assert(
		nonce == expectedNonce,
		fmt.tprintf("expected nonce channel || sequence LE || zeros, got %v", nonce),
	)
	controlNonce := makeVoiceNonce(.Control, 0x0807060504030201)
	assert(controlNonce[0] == 1, "expected the nonce to start with the channel byte")

	sessionID, _, _, _ := testFixedKeyInputs()
	aad := makeTransportAAD(sessionID, .Voice, 0x0807060504030201)
	for index in 0 ..< SESSION_ID_SIZE {
		assert(
			aad[index] == u8(index),
			fmt.tprintf("expected AAD byte %d to be the session ID", index),
		)
	}
	assert(aad[SESSION_ID_SIZE] == 2, "expected the AAD channel byte after the session ID")
	for index in 0 ..< 8 {
		assert(
			aad[SESSION_ID_SIZE + 1 + index] == u8(index + 1),
			fmt.tprintf("expected AAD sequence byte %d to be little-endian", index),
		)
	}

	// The voice AAD is the transport AAD with the datagram's kind byte appended (protocol 10).
	assert(VOICE_AAD_SIZE == 26, "expected a 26-byte voice AAD (session, channel, sequence, kind)")
	voiceAAD := makeVoiceAAD(sessionID, .Voice, 0x0807060504030201, VOICE_DATAGRAM_KIND_FRAME)
	assert(
		string(voiceAAD[:TRANSPORT_AAD_SIZE]) == string(aad[:]),
		"expected the voice AAD to start with the transport AAD",
	)
	assert(
		voiceAAD[TRANSPORT_AAD_SIZE] == VOICE_DATAGRAM_KIND_FRAME,
		"expected the voice AAD to end with the kind byte",
	)
	otherKind := makeVoiceAAD(sessionID, .Voice, 0x0807060504030201, 0x02)
	assert(otherKind[TRANSPORT_AAD_SIZE] == 0x02, "expected the kind byte to come from the caller")
}

@(test)
testVoiceDatagramRoundTripBothDirections :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	plaintextText := "opus frame bytes"
	plaintext := transmute([]u8)plaintextText

	datagram, length := testSealVoice(&client.voiceSend, client.sessionID, plaintext)
	assert(
		length == len(plaintext) + VOICE_DATAGRAM_OVERHEAD,
		fmt.tprintf("expected a %d-byte datagram, got %d", len(plaintext) + 25, length),
	)
	assert(datagram[0] == VOICE_DATAGRAM_KIND_FRAME, "expected kind 0x01 first")
	assert(
		testBytesAreZero(datagram[1:9]),
		"expected the first datagram to carry sequence 0 in bytes 1..8",
	)

	opened: [128]u8
	n, result := testOpenVoice(&server, datagram[:length], opened[:])
	assert(result == .Ok, fmt.tprintf("expected the server to open the datagram, got %v", result))
	assert(string(opened[:n]) == plaintextText, "expected the opened plaintext to match")
	assert(server.voiceReceive.stats.accepted == 1, "expected one accepted datagram counted")

	// The same voice datagram must not open in the other direction: the keys differ.
	_, result = testOpenVoice(&client, datagram[:length], opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a reflected datagram to fail, got %v", result))

	reply, replyLength := testSealVoice(&server.voiceSend, server.sessionID, plaintext)
	n, result = testOpenVoice(&client, reply[:replyLength], opened[:])
	assert(result == .Ok, fmt.tprintf("expected the client to open the reply, got %v", result))
	assert(string(opened[:n]) == plaintextText, "expected the reply plaintext to match")
	assert(
		client.controlSend.nextSequence == 0 && server.controlReceive.nextSequence == 0,
		"expected voice traffic to leave the control counters alone",
	)
}

@(test)
testControlPacketRoundTripBothDirections :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()

	for round in 0 ..< 3 {
		toServer, sealOK := sealPacketForSession(
			&client,
			.ClientListRooms,
			ClientListRoomsPayload{},
		)
		assert(sealOK, "expected sealing a client control packet to succeed")
		defer delete(toServer.payload)
		opened, openOK := openPacketForSession(&server, toServer)
		assert(openOK, fmt.tprintf("expected the server to open control packet %d", round))
		defer delete(opened.payload)
		assert(opened.messageType == .ClientListRooms, "expected the inner message type")

		toClient, replyOK := sealPacketForSession(
			&server,
			.ServerAuthSuccess,
			ServerAuthSuccessPayload{userId = 7, message = "hi"},
		)
		assert(replyOK, "expected sealing a server control packet to succeed")
		defer delete(toClient.payload)
		reply, replyOpenOK := openPacketForSession(&client, toClient)
		assert(replyOpenOK, fmt.tprintf("expected the client to open control packet %d", round))
		defer delete(reply.payload)
		assert(reply.messageType == .ServerAuthSuccess, "expected the reply message type")
	}
	assert(
		client.controlSend.nextSequence == 3 && server.controlReceive.nextSequence == 3,
		"expected three control packets to advance both counters to 3",
	)
	assert(
		client.voiceSend.nextSequence == 0 && !server.voiceReceive.window.hasAny,
		"expected control traffic to leave the voice state alone",
	)
}

@(test)
testReplayWindowCheckAndCommit :: proc(t: ^testing.T) {
	_ = t
	window: ReplayWindow
	assert(ReplayWindow_check(&window, 5) == .Fresh, "expected an empty window to accept 5")
	assert(!window.hasAny, "expected check to leave the window untouched")

	ReplayWindow_commit(&window, 5)
	assert(window.highest == 5 && window.bitmap == 1, "expected commit to record 5")
	assert(ReplayWindow_check(&window, 5) == .Duplicate, "expected 5 to be a duplicate")
	assert(ReplayWindow_check(&window, 0) == .Fresh, "expected 0 to fit inside the window")

	ReplayWindow_commit(&window, 100)
	assert(window.highest == 100 && window.bitmap == 1, "expected a jump of 95 to reset the bitmap")
	// The window at 100 covers 37..100: 100 - 36 = 64 behind is too old.
	assert(ReplayWindow_check(&window, 36) == .TooOld, "expected 36 to be outside the window")
	assert(ReplayWindow_check(&window, 37) == .Fresh, "expected 37 to be the oldest fresh slot")
	ReplayWindow_commit(&window, 37)
	assert(ReplayWindow_check(&window, 37) == .Duplicate, "expected 37 to be recorded")
	assert(ReplayWindow_check(&window, 5) == .TooOld, "expected 5 to be outside the window")

	ReplayWindow_commit(&window, 101)
	assert(window.bitmap & 1 == 1 && window.bitmap & 2 == 2, "expected 101 and 100 recorded")
	assert(ReplayWindow_check(&window, 37) == .TooOld, "expected 37 to leave the window at 101")

	// Committing something check would refuse is ignored rather than corrupting the window.
	before := window
	ReplayWindow_commit(&window, 3)
	ReplayWindow_commit(&window, 100)
	assert(window == before, "expected commits of rejected sequences to be ignored")
}

@(test)
testVoiceReplayWindowReorderDuplicateAndAge :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{0xAA, 0xBB, 0xCC}

	datagrams: [81][128]u8
	lengths: [81]int
	for index in 0 ..< len(datagrams) {
		datagrams[index], lengths[index] = testSealVoice(
			&client.voiceSend,
			client.sessionID,
			payload,
		)
	}

	opened: [128]u8
	for index in ([]int{3, 1, 2, 0, 5, 4}) {
		_, result := openVoiceDatagram(
			&server.voiceReceive,
			server.sessionID,
			datagrams[index][:lengths[index]],
			opened[:],
		)
		assert(
			result == .Ok,
			fmt.tprintf("expected reordered sequence %d to open, got %v", index, result),
		)
	}
	for index in ([]int{3, 0, 5}) {
		_, result := openVoiceDatagram(
			&server.voiceReceive,
			server.sessionID,
			datagrams[index][:lengths[index]],
			opened[:],
		)
		assert(
			result == .Replayed,
			fmt.tprintf("expected duplicate %d to be replayed, got %v", index, result),
		)
	}

	_, result := testOpenVoice(&server, datagrams[80][:lengths[80]], opened[:])
	assert(result == .Ok, "expected sequence 80 to open")
	_, result = testOpenVoice(&server, datagrams[16][:lengths[16]], opened[:])
	assert(
		result == .TooOld,
		fmt.tprintf("expected 80 - 16 = 64 behind to be too old, got %v", result),
	)
	_, result = testOpenVoice(&server, datagrams[17][:lengths[17]], opened[:])
	assert(result == .Ok, fmt.tprintf("expected 63 behind to be accepted late, got %v", result))
	_, result = testOpenVoice(&server, datagrams[2][:lengths[2]], opened[:])
	assert(result == .TooOld, "expected an old duplicate to be too old")

	stats := server.voiceReceive.stats
	assert(
		stats.accepted == 8 && stats.replayed == 3 && stats.tooOld == 2 && stats.badTag == 0,
		fmt.tprintf("expected 8 accepted, 3 replayed, 2 too old, got %v", stats),
	)
}

@(test)
testForgedVoiceSequenceDoesNotMoveWindow :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{1, 2, 3, 4}
	first, firstLength := testSealVoice(&client.voiceSend, client.sessionID, payload)
	second, secondLength := testSealVoice(&client.voiceSend, client.sessionID, payload)

	opened: [128]u8
	_, result := testOpenVoice(&server, first[:firstLength], opened[:])
	assert(result == .Ok, "expected the first datagram to open")

	// An off-path attacker rewrites a real datagram's sequence far ahead. If the window moved
	// before the tag check, every real datagram after this one would be too old.
	forged := second
	endian.unchecked_put_u64le(forged[1:9], 1_000_000)
	_, result = testOpenVoice(&server, forged[:secondLength], opened[:])
	assert(
		result == .BadTag,
		fmt.tprintf("expected the forged datagram to fail its tag, got %v", result),
	)
	assert(
		server.voiceReceive.window.highest == 0 && server.voiceReceive.window.bitmap == 1,
		"expected the forged high sequence to leave the window at 0",
	)

	_, result = testOpenVoice(&server, second[:secondLength], opened[:])
	assert(result == .Ok, "expected the real datagram to open after the forgery")
	assert(server.voiceReceive.stats.badTag == 1, "expected one bad tag counted")
}

@(test)
testVoiceAndControlAreChannelBound :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	plaintextText := "same bytes, same sequence"
	plaintext := transmute([]u8)plaintextText

	// Control packet with sequence 0, sealed with the raw transport procedure so the
	// ciphertext covers the same plaintext as the voice datagram below.
	controlNonce, controlTag, controlCiphertext, sealOK := sealTransportPayload(
		client.controlSend.key,
		client.sessionID,
		.Control,
		0,
		plaintext,
	)
	assert(sealOK, "expected sealing a control payload to succeed")
	defer delete(controlCiphertext)

	voice, voiceLength := testSealVoice(&client.voiceSend, client.sessionID, plaintext)
	voiceCiphertext := voice[VOICE_DATAGRAM_HEADER_SIZE:voiceLength - TRANSPORT_TAG_SIZE]
	voiceTag: TransportTag
	copy(voiceTag[:], voice[voiceLength - TRANSPORT_TAG_SIZE:voiceLength])

	// Control bytes wrapped in the voice envelope do not open on the voice channel.
	wrapped: [128]u8
	wrapped[0] = VOICE_DATAGRAM_KIND_FRAME
	copy(wrapped[VOICE_DATAGRAM_HEADER_SIZE:], controlCiphertext)
	wrappedLength := VOICE_DATAGRAM_HEADER_SIZE + len(controlCiphertext)
	copy(wrapped[wrappedLength:], controlTag[:])
	wrappedLength += TRANSPORT_TAG_SIZE
	opened: [128]u8
	_, result := testOpenVoice(&server, wrapped[:wrappedLength], opened[:])
	assert(
		result == .BadTag,
		fmt.tprintf("expected control bytes to fail on voice, got %v", result),
	)

	// The voice ciphertext does not open with the control key, nor with the control AAD.
	voiceNonce := makeVoiceNonce(.Voice, 0)
	asControl, controlOK := openTransportPayload(
		server.controlReceive.key,
		server.sessionID,
		.Control,
		0,
		voiceNonce,
		voiceTag,
		voiceCiphertext,
	)
	assert(!controlOK && asControl == nil, "expected voice bytes to fail with the control key")
	withControlAAD, controlAADOK := openTransportPayload(
		server.voiceReceive.key,
		server.sessionID,
		.Control,
		0,
		voiceNonce,
		voiceTag,
		voiceCiphertext,
	)
	assert(!controlAADOK && withControlAAD == nil, "expected the AAD channel byte to bind voice")

	// The control ciphertext does not open with the voice key or the voice AAD.
	asVoice, voiceOK := openTransportPayload(
		server.voiceReceive.key,
		server.sessionID,
		.Voice,
		0,
		controlNonce,
		controlTag,
		controlCiphertext,
	)
	assert(!voiceOK && asVoice == nil, "expected control bytes to fail with the voice key")
	withVoiceAAD, voiceAADOK := openTransportPayload(
		server.controlReceive.key,
		server.sessionID,
		.Voice,
		0,
		controlNonce,
		controlTag,
		controlCiphertext,
	)
	assert(!voiceAADOK && withVoiceAAD == nil, "expected the AAD channel byte to bind control")

	// Both still open on their own channel.
	onControl, onControlOK := openTransportPayload(
		server.controlReceive.key,
		server.sessionID,
		.Control,
		0,
		controlNonce,
		controlTag,
		controlCiphertext,
	)
	assert(onControlOK, "expected the control payload to open on the control channel")
	defer delete(onControl)
	assert(string(onControl) == plaintextText, "expected the control plaintext to match")
	n, voiceResult := testOpenVoice(&server, voice[:voiceLength], opened[:])
	assert(voiceResult == .Ok, "expected the voice datagram to open on the voice channel")
	assert(string(opened[:n]) == plaintextText, "expected the voice plaintext to match")
}

@(test)
testVoiceTamperingBreaksTag :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{9, 8, 7, 6, 5, 4, 3, 2, 1}
	datagram, length := testSealVoice(&client.voiceSend, client.sessionID, payload)
	opened: [128]u8

	ciphertext := datagram[VOICE_DATAGRAM_HEADER_SIZE:length - TRANSPORT_TAG_SIZE]
	tag: TransportTag
	copy(tag[:], datagram[length - TRANSPORT_TAG_SIZE:length])

	// Channel byte: the receiver derives the nonce and AAD with channel 2. With channel 1 in
	// the nonce (and the right AAD), or channel 1 in the AAD (and the right nonce), it fails.
	voiceAAD := makeVoiceAAD(server.sessionID, .Voice, 0, VOICE_DATAGRAM_KIND_FRAME)
	controlChannelAAD := makeVoiceAAD(server.sessionID, .Control, 0, VOICE_DATAGRAM_KIND_FRAME)
	assert(
		!testOpenVoiceRaw(
			server.voiceReceive.key,
			makeVoiceNonce(.Control, 0),
			voiceAAD[:],
			ciphertext,
			tag[:],
		),
		"expected the nonce channel byte to bind the tag",
	)
	assert(
		!testOpenVoiceRaw(
			server.voiceReceive.key,
			makeVoiceNonce(.Voice, 0),
			controlChannelAAD[:],
			ciphertext,
			tag[:],
		),
		"expected the AAD channel byte to bind the tag",
	)
	// The kind byte: the protocol 9 AAD without it, or another kind, fails.
	transportAAD := makeTransportAAD(server.sessionID, .Voice, 0)
	assert(
		!testOpenVoiceRaw(
			server.voiceReceive.key,
			makeVoiceNonce(.Voice, 0),
			transportAAD[:],
			ciphertext,
			tag[:],
		),
		"expected the AAD without the kind byte to fail the tag",
	)
	otherKindAAD := makeVoiceAAD(server.sessionID, .Voice, 0, 0x02)
	assert(
		!testOpenVoiceRaw(
			server.voiceReceive.key,
			makeVoiceNonce(.Voice, 0),
			otherKindAAD[:],
			ciphertext,
			tag[:],
		),
		"expected another kind byte in the AAD to fail the tag",
	)
	assert(
		testOpenVoiceRaw(
			server.voiceReceive.key,
			makeVoiceNonce(.Voice, 0),
			voiceAAD[:],
			ciphertext,
			tag[:],
		),
		"expected the datagram to open with the channel 2 nonce and the kind-bound voice AAD",
	)

	// The kind byte itself: an unknown kind is refused before the AEAD.
	unknownKind := datagram
	unknownKind[0] ~= 0x01
	_, unknownKindResult := testOpenVoice(&server, unknownKind[:length], opened[:])
	assert(
		unknownKindResult == .Malformed,
		fmt.tprintf("expected kind 0x00 to be malformed, got %v", unknownKindResult),
	)

	// Every other byte the receiver checks: sequence, ciphertext, tag.
	tagStart := length - TRANSPORT_TAG_SIZE
	for offset in ([]int{1, 8, VOICE_DATAGRAM_HEADER_SIZE, tagStart - 1, tagStart, length - 1}) {
		tampered := datagram
		tampered[offset] ~= 0x01
		_, result := testOpenVoice(&server, tampered[:length], opened[:])
		assert(
			result == .BadTag,
			fmt.tprintf("expected flipping byte %d to fail, got %v", offset, result),
		)
	}

	// Session ID: the receiver binds its own session ID into the AAD.
	otherSessionID := server.sessionID
	otherSessionID[SESSION_ID_SIZE - 1] ~= 0x80
	_, sessionResult := openVoiceDatagram(
		&server.voiceReceive,
		otherSessionID,
		datagram[:length],
		opened[:],
	)
	assert(sessionResult == .BadTag, "expected a different session ID byte to fail the tag")

	assert(!server.voiceReceive.window.hasAny, "expected no tampered datagram to move the window")
	n, result := testOpenVoice(&server, datagram[:length], opened[:])
	assert(result == .Ok, "expected the untouched datagram to open after the tampering")
	assert(n == len(payload), "expected the plaintext length to match")
}

// Only kind 0x01 is accepted today, so the relabelling attack needs a second kind: seal a
// datagram as kind 0x02 with the package-private sealer, then relabel it 0x01. It passes the
// kind check and must fail on the tag, which proves the kind byte is authenticated.
@(test)
testVoiceKindByteIsBoundIntoTheTag :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{0x08, 1, 2, 3}
	datagram: [128]u8
	n, ok := sealVoiceDatagramOfKind(
		&client.voiceSend,
		client.sessionID,
		0x02,
		payload,
		datagram[:],
	)
	assert(ok && datagram[0] == 0x02, "expected the test sealer to write kind 0x02")
	opened: [128]u8

	_, result := testOpenVoice(&server, datagram[:n], opened[:])
	assert(result == .Malformed, fmt.tprintf("expected kind 0x02 to be refused, got %v", result))

	relabelled := datagram
	relabelled[0] = VOICE_DATAGRAM_KIND_FRAME
	_, result = testOpenVoice(&server, relabelled[:n], opened[:])
	assert(
		result == .BadTag,
		fmt.tprintf("expected a datagram relabelled 0x02 -> 0x01 to fail its tag, got %v", result),
	)
	assert(!server.voiceReceive.window.hasAny, "expected the relabelled datagram to move nothing")

	// The control: the same sealer with kind 0x01 is exactly sealVoiceDatagram, and opens.
	n, ok = sealVoiceDatagramOfKind(
		&client.voiceSend,
		client.sessionID,
		VOICE_DATAGRAM_KIND_FRAME,
		payload,
		datagram[:],
	)
	assert(ok, "expected sealing kind 0x01 to succeed")
	length: int
	length, result = testOpenVoice(&server, datagram[:n], opened[:])
	assert(result == .Ok, fmt.tprintf("expected kind 0x01 to open, got %v", result))
	assert(string(opened[:length]) == string(payload), "expected the payload to match")
}

@(test)
testControlChannelBindsTheChannelByte :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	plaintext := []u8{1, 2, 3}
	nonce, tag, ciphertext, ok := sealTransportPayload(
		client.controlSend.key,
		client.sessionID,
		.Control,
		4,
		plaintext,
	)
	assert(ok, "expected sealing a control payload to succeed")
	defer delete(ciphertext)

	wrongChannel, wrongChannelOK := openTransportPayload(
		server.controlReceive.key,
		server.sessionID,
		.Voice,
		4,
		nonce,
		tag,
		ciphertext,
	)
	assert(!wrongChannelOK && wrongChannel == nil, "expected the channel byte to bind control")
	wrongSequence, wrongSequenceOK := openTransportPayload(
		server.controlReceive.key,
		server.sessionID,
		.Control,
		5,
		nonce,
		tag,
		ciphertext,
	)
	assert(!wrongSequenceOK && wrongSequence == nil, "expected the sequence to bind control")
}

@(test)
testSendCountersRefuseToWrap :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{0x42}
	buffer: [64]u8

	client.voiceSend.nextSequence = max(u64) - 1
	n, ok := sealVoiceDatagram(&client.voiceSend, client.sessionID, payload, buffer[:])
	assert(ok, "expected the last usable voice sequence to seal")
	sequence := endian.unchecked_get_u64le(buffer[1:9])
	assert(sequence == max(u64) - 1, fmt.tprintf("expected sequence max-1, got %d", sequence))
	opened: [64]u8
	_, result := testOpenVoice(&server, buffer[:n], opened[:])
	assert(result == .Ok, "expected the last voice sequence to open")

	_, ok = sealVoiceDatagram(&client.voiceSend, client.sessionID, payload, buffer[:])
	assert(!ok, "expected the voice send counter to refuse to wrap")
	_, ok = sealVoiceDatagram(&client.voiceSend, client.sessionID, payload, buffer[:])
	assert(!ok, "expected the voice send counter to stay exhausted")
	assert(client.voiceSend.nextSequence == max(u64), "expected the counter to stay at max")

	client.controlSend.nextSequence = max(u64)
	_, controlOK := sealPacketForSession(&client, .ClientListRooms, ClientListRoomsPayload{})
	assert(!controlOK, "expected the control send counter to refuse to wrap")
	assert(client.controlSend.nextSequence == max(u64), "expected the control counter at max")
}

@(test)
testTakeVoiceStateZeroesTheSource :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	expectedSendKey := client.voiceSend.key
	expectedReceiveKey := client.voiceReceive.key

	send, receive := TransportState_takeVoiceState(&client)
	assert(send.active && receive.active, "expected the taken voice halves to be active")
	assert(testKeysEqual(send.key, expectedSendKey), "expected the taken send key")
	assert(testKeysEqual(receive.key, expectedReceiveKey), "expected the taken receive key")
	assert(testStructIsZero(&client.voiceSend), "expected the source voice send half zeroed")
	assert(testStructIsZero(&client.voiceReceive), "expected the source voice receive half zeroed")
	assert(client.controlSend.active, "expected the control halves to stay in place")

	payload := []u8{1, 2}
	buffer: [64]u8
	_, staleOK := sealVoiceDatagram(&client.voiceSend, client.sessionID, payload, buffer[:])
	assert(!staleOK, "expected the zeroed source to refuse to seal with an all-zero key")

	n, ok := sealVoiceDatagram(&send, client.sessionID, payload, buffer[:])
	assert(ok, "expected the taken send half to seal")
	opened: [64]u8
	_, result := testOpenVoice(&server, buffer[:n], opened[:])
	assert(result == .Ok, "expected the server to open what the taken half sealed")

	reply, replyOK := sealVoiceDatagram(&server.voiceSend, server.sessionID, payload, buffer[:])
	assert(replyOK, "expected the server to seal a reply")
	_, stale := testOpenVoice(&client, buffer[:reply], opened[:])
	assert(
		stale == .Inactive,
		fmt.tprintf("expected the zeroed half to be inactive, got %v", stale),
	)
	assert(client.voiceReceive.stats.inactive == 1, "expected the inactive drop counted")
	_, result = openVoiceDatagram(&receive, client.sessionID, buffer[:reply], opened[:])
	assert(result == .Ok, "expected the taken receive half to open the reply")

	ChannelSendState_wipe(&send)
	VoiceReceiveState_wipe(&receive)
	assert(testStructIsZero(&send) && testStructIsZero(&receive), "expected wipes to zero")
}

@(test)
testVoiceDatagramMalformed :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{1, 2, 3, 4, 5, 6, 7, 8}
	datagram, length := testSealVoice(&client.voiceSend, client.sessionID, payload)
	opened: [128]u8

	for truncated in ([]int{0, 1, VOICE_DATAGRAM_HEADER_SIZE, VOICE_DATAGRAM_OVERHEAD - 1}) {
		_, result := testOpenVoice(&server, datagram[:truncated], opened[:])
		assert(
			result == .Malformed,
			fmt.tprintf("expected a %d-byte datagram to be malformed, got %v", truncated, result),
		)
	}

	for kind in ([]u8{0x00, 0x02, 0xFF}) {
		unknown := datagram
		unknown[0] = kind
		_, result := testOpenVoice(&server, unknown[:length], opened[:])
		assert(
			result == .Malformed,
			fmt.tprintf("expected kind %d to be malformed, got %v", kind, result),
		)
	}

	_, smallResult := openVoiceDatagram(
		&server.voiceReceive,
		server.sessionID,
		datagram[:length],
		opened[:len(payload) - 1],
	)
	assert(smallResult == .Malformed, "expected a too-small destination to be malformed")

	// The datagram must not overlap the destination.
	inPlace := datagram
	_, overlapResult := testOpenVoice(&server, inPlace[:length], inPlace[:])
	assert(overlapResult == .Malformed, "expected an overlapping destination to be refused")

	stats := server.voiceReceive.stats
	assert(stats.malformed == 9, fmt.tprintf("expected 9 malformed drops, got %d", stats.malformed))
	assert(
		!server.voiceReceive.window.hasAny,
		"expected malformed datagrams not to move the window",
	)
	_, result := testOpenVoice(&server, datagram[:length], opened[:])
	assert(result == .Ok, "expected the intact datagram to open after the malformed ones")

	// A destination that is too small for sealing fails without consuming a sequence.
	small: [VOICE_DATAGRAM_OVERHEAD + 7]u8
	_, sealOK := sealVoiceDatagram(&client.voiceSend, client.sessionID, payload, small[:])
	assert(!sealOK, "expected sealing into a too-small buffer to fail")
	assert(client.voiceSend.nextSequence == 1, "expected the failed seal to keep the sequence")
	exact: [VOICE_DATAGRAM_OVERHEAD + 8]u8
	n, exactOK := sealVoiceDatagram(&client.voiceSend, client.sessionID, payload, exact[:])
	assert(exactOK && n == len(exact), "expected sealing into an exact-size buffer to succeed")
}

@(test)
testControlOpenChecksBeforeCommitting :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	sealed, sealOK := sealPacketForSession(&client, .ClientListRooms, ClientListRoomsPayload{})
	assert(sealOK, "expected sealing a control packet to succeed")
	defer delete(sealed.payload)

	envelope: EncryptedPacket
	assert(cbor.unmarshal(sealed.payload, &envelope) == nil, "expected the envelope to decode")
	defer delete(envelope.ciphertext)
	envelope.tag[0] ~= 0x01
	forgedPayload, marshalOK := marshalCborValue(envelope)
	assert(marshalOK, "expected the forged envelope to encode")
	defer delete(forgedPayload)

	_, forgedOK := openPacketForSession(
		&server,
		Packet{messageType = .EncryptedPacket, payload = forgedPayload},
	)
	assert(!forgedOK, "expected a bad tag to be rejected")
	assert(
		server.controlReceive.nextSequence == 0,
		fmt.tprintf(
			"expected a bad tag to leave the control counter at 0, got %d",
			server.controlReceive.nextSequence,
		),
	)

	opened, openOK := openPacketForSession(&server, sealed)
	assert(openOK, "expected the real packet to open after the forgery")
	defer delete(opened.payload)
	assert(server.controlReceive.nextSequence == 1, "expected the real packet to advance to 1")
}

@(test)
testTransportResetWipesEveryChannel :: proc(t: ^testing.T) {
	_ = t
	client, _ := testActivatedTransportPair()
	client.voiceReceive.stats.accepted = 3

	TransportState_reset(&client)
	assert(client.role == .Client, "expected reset to keep the role")
	assert(client.phase == .Disconnected, "expected reset to return to Disconnected")
	assert(testStructIsZero(&client.controlSend), "expected the control send half wiped")
	assert(testStructIsZero(&client.controlReceive), "expected the control receive half wiped")
	assert(testStructIsZero(&client.voiceSend), "expected the voice send half wiped")
	assert(testStructIsZero(&client.voiceReceive), "expected the voice receive half wiped")
	assert(testStructIsZero(&client.fileSend), "expected the file send half wiped")
	assert(testStructIsZero(&client.fileReceive), "expected the file receive half wiped")
	assert(testStructIsZero(&client.videoSend), "expected the video send half wiped")
	assert(testStructIsZero(&client.videoReceive), "expected the video receive half wiped")
	assert(testBytesAreZero(client.sessionID[:]), "expected the session ID cleared")

	_, sealOK := sealPacketForSession(&client, .ClientListRooms, ClientListRoomsPayload{})
	assert(!sealOK, "expected a reset transport to refuse to seal")

	server: TransportState
	_, server = testActivatedTransportPair()
	TransportState_deinit(&server)
	assert(testStructIsZero(&server), "expected deinit to wipe the whole state")
}

// ── File packets (protocol 26) ────────────────────────────────────

@(test)
testFilePacketLayoutIsPinned :: proc(t: ^testing.T) {
	_ = t
	assert(u8(TransportChannel.File) == 5, "expected the file channel to be ENet channel 5")
	assert(FILE_PACKET_HEADER_SIZE == 9, "expected kind || sequence as the file packet header")
	assert(FILE_PACKET_OVERHEAD == 24, "expected a sealed file packet to add 24 bytes")
	sessionID, _, _, _ := testFixedKeyInputs()
	aad := makeFileAAD(sessionID, 0x0807060504030201, 3)
	transportAAD := makeTransportAAD(sessionID, .File, 0x0807060504030201)
	for index in 0 ..< TRANSPORT_AAD_SIZE {
		assert(
			aad[index] == transportAAD[index],
			fmt.tprintf("expected file AAD byte %d to be the transport AAD", index),
		)
	}
	assert(aad[SESSION_ID_SIZE] == 5, "expected the file AAD to name channel 5")
	assert(aad[TRANSPORT_AAD_SIZE] == 3, "expected the file AAD to end with the kind byte")
}

@(test)
testFilePacketRoundTripBothDirectionsWithStrictCounter :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	plaintext := [?]u8{1, 0xAA, 0xBB, 0xCC, 0xDD}
	sealed: [64]u8
	opened: [64]u8

	for round in 0 ..< 3 {
		n, ok := sealFilePacket(&client.fileSend, client.sessionID, plaintext[:], sealed[:])
		assert(ok && n == len(plaintext) + FILE_PACKET_OVERHEAD, "expected a sealed file packet")
		assert(sealed[0] == 1, "expected the kind in clear at offset 0")
		assert(
			endian.unchecked_get_u64le(sealed[1:9]) == u64(round),
			fmt.tprintf("expected sequence %d", round),
		)
		length, result := openFilePacket(
			&server.fileReceive,
			server.sessionID,
			sealed[:n],
			opened[:],
		)
		assert(result == .Ok, fmt.tprintf("expected the server to open it, got %v", result))
		assert(length == len(plaintext), "expected the plaintext length back")
		for value, index in plaintext {
			assert(opened[index] == value, fmt.tprintf("expected byte %d to round-trip", index))
		}
		// A replay of the same packet is out of order and moves nothing.
		_, replay := openFilePacket(&server.fileReceive, server.sessionID, sealed[:n], opened[:])
		assert(replay == .OutOfOrder, fmt.tprintf("expected a replay refused, got %v", replay))
	}

	// The other direction uses the other key.
	n, ok := sealFilePacket(&server.fileSend, server.sessionID, plaintext[:], sealed[:])
	assert(ok, "expected the server to seal")
	_, wrongKey := openFilePacket(&server.fileReceive, server.sessionID, sealed[:n], opened[:])
	assert(wrongKey == .OutOfOrder || wrongKey == .BadTag, "expected the server's own key refused")
	_, result := openFilePacket(&client.fileReceive, client.sessionID, sealed[:n], opened[:])
	assert(result == .Ok, fmt.tprintf("expected the client to open it, got %v", result))

	// Control and voice keys never open file packets.
	assert(
		!testKeysEqual(client.fileSend.key, client.controlSend.key) &&
		!testKeysEqual(client.fileSend.key, client.voiceSend.key),
		"expected the file key to differ from the control and voice keys",
	)
}

@(test)
testFilePacketTamperingIsRefused :: proc(t: ^testing.T) {
	_ = t
	plaintext := [?]u8{3, 1, 2, 3, 4, 5, 6, 7, 8}
	for target in 0 ..< len(plaintext) + FILE_PACKET_OVERHEAD {
		client, server := testActivatedTransportPair()
		sealed: [64]u8
		opened: [64]u8
		n, ok := sealFilePacket(&client.fileSend, client.sessionID, plaintext[:], sealed[:])
		assert(ok, "expected a sealed file packet")
		sealed[target] ~= 0x01
		_, result := openFilePacket(&server.fileReceive, server.sessionID, sealed[:n], opened[:])
		// Flipping a sequence byte makes it out of order; anything else breaks the tag (the kind
		// byte included, since it is in the AAD).
		assert(
			result == .BadTag || result == .OutOfOrder,
			fmt.tprintf("expected byte %d tampering refused, got %v", target, result),
		)
		assert(server.fileReceive.nextSequence == 0, "expected a refused packet to move nothing")
	}

	client, server := testActivatedTransportPair()
	sealed: [64]u8
	opened: [64]u8
	_, small := sealFilePacket(&client.fileSend, client.sessionID, plaintext[:], sealed[:10])
	assert(!small && client.fileSend.nextSequence == 0, "expected a short dst to consume nothing")
	_, short := openFilePacket(&server.fileReceive, server.sessionID, sealed[:20], opened[:])
	assert(short == .Malformed, "expected a short packet refused as malformed")
	TransportState_deinit(&server)
	_, inactive := openFilePacket(&server.fileReceive, server.sessionID, sealed[:], opened[:])
	assert(inactive == .Inactive, "expected a wiped state refused as inactive")
}

// ── Video datagrams (protocol 36) ─────────────────────────────────

// Seals one video datagram from send and returns it in a fixed buffer.
@(private = "file")
testSealVideo :: proc(
	send: ^ChannelSendState,
	sessionID: SessionID,
	plaintext: []u8,
) -> (
	datagram: [128]u8,
	length: int,
) {
	n, ok := sealVideoDatagram(send, sessionID, plaintext, datagram[:])
	assert(ok, "expected sealing a video datagram to succeed")
	return datagram, n
}

@(test)
testVideoDatagramLayoutAndRoundTripBothDirections :: proc(t: ^testing.T) {
	_ = t
	assert(VIDEO_DATAGRAM_KIND_FRAGMENT == 0x02, "expected video datagram kind 0x02")
	assert(VIDEO_DATAGRAM_OVERHEAD == 25, "expected 25 bytes of video envelope overhead")
	assert(VIDEO_REPLAY_WINDOW_SIZE == 1024, "expected a 1024-entry video replay window")
	client, server := testActivatedTransportPair()
	assert(client.videoSend.active && server.videoReceive.active, "expected video halves active")
	assert(
		testKeysEqual(client.videoSend.key, server.videoReceive.key) &&
		testKeysEqual(server.videoSend.key, client.videoReceive.key),
		"expected each side's video send key to be the other's receive key",
	)
	assert(
		!testKeysEqual(client.videoSend.key, client.voiceSend.key),
		"expected the video key to differ from the voice key",
	)

	payload := []u8{9, 8, 7, 6, 5}
	datagram, n := testSealVideo(&client.videoSend, client.sessionID, payload)
	assert(n == len(payload) + VIDEO_DATAGRAM_OVERHEAD, "expected payload plus 25 bytes")
	assert(datagram[0] == VIDEO_DATAGRAM_KIND_FRAGMENT, "expected the kind byte first")
	assert(datagram[1] == 0, "expected the first video sequence to be 0")

	// The layout is the voice datagram's under the video channel: rebuild nonce and AAD.
	nonce := makeVoiceNonce(.Video, 0)
	aad := makeVoiceAAD(client.sessionID, .Video, 0, VIDEO_DATAGRAM_KIND_FRAGMENT)
	assert(nonce[0] == 3, "expected the video nonce to start with channel 3")
	assert(
		testOpenVoiceRaw(
			client.videoSend.key,
			nonce,
			aad[:],
			datagram[VIDEO_DATAGRAM_HEADER_SIZE:n - TRANSPORT_TAG_SIZE],
			datagram[n - TRANSPORT_TAG_SIZE:n],
		),
		"expected the datagram to open with the channel-3 nonce and voice-style AAD",
	)

	opened: [128]u8
	length, result := openVideoDatagram(
		&server.videoReceive,
		server.sessionID,
		datagram[:n],
		opened[:],
	)
	assert(result == .Ok, fmt.tprintf("expected the video datagram to open, got %v", result))
	assert(string(opened[:length]) == string(payload), "expected the payload back")
	assert(server.videoReceive.stats.accepted == 1, "expected one accepted datagram counted")

	back, backN := testSealVideo(&server.videoSend, server.sessionID, payload)
	length, result = openVideoDatagram(
		&client.videoReceive,
		client.sessionID,
		back[:backN],
		opened[:],
	)
	assert(result == .Ok, fmt.tprintf("expected server->client video to open, got %v", result))
	assert(string(opened[:length]) == string(payload), "expected the payload back")
}

// Voice and video openers accept only their own kind, and the channel byte in nonce and AAD
// keeps a datagram sealed for one channel from opening on the other.
@(test)
testVideoAndVoiceDatagramKindsAreSeparate :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{1, 2, 3}
	opened: [128]u8

	video, videoN := testSealVideo(&client.videoSend, client.sessionID, payload)
	_, result := openVoiceDatagram(
		&server.voiceReceive,
		server.sessionID,
		video[:videoN],
		opened[:],
	)
	assert(result == .Malformed, fmt.tprintf("expected voice to refuse kind 0x02, got %v", result))

	voice, voiceN := testSealVoice(&client.voiceSend, client.sessionID, payload)
	_, result = openVideoDatagram(
		&server.videoReceive,
		server.sessionID,
		voice[:voiceN],
		opened[:],
	)
	assert(result == .Malformed, fmt.tprintf("expected video to refuse kind 0x01, got %v", result))

	// Sealed under the video key with kind 0x01, then relabelled 0x02: the tag binds the kind.
	relabel: [128]u8
	relabelN, ok := sealVoiceDatagramOfKind(
		&client.videoSend,
		client.sessionID,
		VOICE_DATAGRAM_KIND_FRAME,
		payload,
		relabel[:],
		.Video,
	)
	assert(ok, "expected the test sealer to seal kind 0x01 on the video channel")
	relabel[0] = VIDEO_DATAGRAM_KIND_FRAGMENT
	_, result = openVideoDatagram(
		&server.videoReceive,
		server.sessionID,
		relabel[:relabelN],
		opened[:],
	)
	assert(result == .BadTag, fmt.tprintf("expected a relabelled kind to fail, got %v", result))

	// Sealed with kind 0x02 under the video key but the voice channel byte: the tag binds the
	// channel too.
	wrongChannel: [128]u8
	wrongN, wrongOK := sealVoiceDatagramOfKind(
		&client.videoSend,
		client.sessionID,
		VIDEO_DATAGRAM_KIND_FRAGMENT,
		payload,
		wrongChannel[:],
		.Voice,
	)
	assert(wrongOK, "expected the test sealer to seal on the voice channel byte")
	_, result = openVideoDatagram(
		&server.videoReceive,
		server.sessionID,
		wrongChannel[:wrongN],
		opened[:],
	)
	assert(result == .BadTag, fmt.tprintf("expected the channel byte to be bound, got %v", result))
	assert(server.videoReceive.stats.badTag == 2, "expected both bad tags counted")
	assert(server.videoReceive.stats.malformed == 1, "expected the voice datagram counted")
}

@(test)
testVideoReplayWindowCheckAndCommit :: proc(t: ^testing.T) {
	_ = t
	window: VideoReplayWindow
	assert(VideoReplayWindow_check(&window, 0) == .Fresh, "expected an empty window to be fresh")
	VideoReplayWindow_commit(&window, 0)
	assert(VideoReplayWindow_check(&window, 0) == .Duplicate, "expected 0 to be a duplicate")

	// Every sequence up to 1500, then a few gaps filled late, out of order.
	for sequence in u64(1) ..= 1500 {
		if sequence % 97 == 0 {
			continue
		}
		VideoReplayWindow_commit(&window, sequence)
	}
	assert(window.highest == 1500, fmt.tprintf("expected highest 1500, got %d", window.highest))
	// 1455 (15 * 97) is inside the window (45 behind) and was skipped: still fresh.
	assert(VideoReplayWindow_check(&window, 1455) == .Fresh, "expected a skipped one fresh")
	VideoReplayWindow_commit(&window, 1455)
	assert(VideoReplayWindow_check(&window, 1455) == .Duplicate, "expected it accepted once")
	// 485 (5 * 97) is 1015 behind, the last word of the window, also skipped.
	assert(VideoReplayWindow_check(&window, 485) == .Fresh, "expected 1015 behind to be fresh")
	assert(VideoReplayWindow_check(&window, 486) == .Duplicate, "expected 486 recorded")
	// Exactly 1023 behind is the oldest slot; 1024 behind is too old.
	assert(VideoReplayWindow_check(&window, 1500 - 1023) == .Duplicate, "expected 477 recorded")
	assert(VideoReplayWindow_check(&window, 1500 - 1024) == .TooOld, "expected 476 too old")
	assert(VideoReplayWindow_check(&window, 0) == .TooOld, "expected 0 too old")

	// A jump of 70 moves every bit across a word boundary.
	VideoReplayWindow_commit(&window, 1570)
	assert(VideoReplayWindow_check(&window, 1500) == .Duplicate, "expected 1500 kept after a jump")
	assert(VideoReplayWindow_check(&window, 1455) == .Duplicate, "expected 1455 kept after a jump")
	assert(VideoReplayWindow_check(&window, 1552) == .Fresh, "expected the gap to be fresh")
	assert(VideoReplayWindow_check(&window, 1552 - 97) == .Duplicate, "expected 1455 still")
	assert(VideoReplayWindow_check(&window, 1358) == .Fresh, "expected 1358 (14 * 97) fresh")
	assert(VideoReplayWindow_check(&window, 1570 - 1024) == .TooOld, "expected 546 too old")

	// A jump past the whole window clears it.
	VideoReplayWindow_commit(&window, 1570 + 5000)
	assert(VideoReplayWindow_check(&window, 1570) == .TooOld, "expected the old range too old")
	assert(VideoReplayWindow_check(&window, 6569) == .Fresh, "expected 1 behind fresh")
	assert(window.bitmap[0] == 1, "expected only the new highest recorded")
	for word in 1 ..< VIDEO_REPLAY_WINDOW_WORDS {
		assert(window.bitmap[word] == 0, "expected every other word cleared")
	}
}

@(test)
testVideoReplayWindowThroughTheOpener :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{0x42}
	opened: [128]u8
	datagrams: [1100][32]u8
	lengths: [1100]int
	for index in 0 ..< len(datagrams) {
		n, ok := sealVideoDatagram(
			&client.videoSend,
			client.sessionID,
			payload,
			datagrams[index][:],
		)
		assert(ok, "expected sealing a video datagram to succeed")
		lengths[index] = n
	}

	// The newest first, then the rest backwards: 1023 behind still opens, older is TooOld.
	for index := len(datagrams) - 1; index >= 0; index -= 1 {
		_, result := openVideoDatagram(
			&server.videoReceive,
			server.sessionID,
			datagrams[index][:lengths[index]],
			opened[:],
		)
		behind := len(datagrams) - 1 - index
		if behind < VIDEO_REPLAY_WINDOW_SIZE {
			assert(result == .Ok, fmt.tprintf("expected %d behind to open, got %v", behind, result))
		} else {
			assert(
				result == .TooOld,
				fmt.tprintf("expected %d behind to be TooOld, got %v", behind, result),
			)
		}
	}
	stats := server.videoReceive.stats
	assert(stats.accepted == VIDEO_REPLAY_WINDOW_SIZE, "expected 1024 accepted")
	assert(stats.tooOld == u64(len(datagrams) - VIDEO_REPLAY_WINDOW_SIZE), "expected 76 too old")

	last := len(datagrams) - 1
	_, result := openVideoDatagram(
		&server.videoReceive,
		server.sessionID,
		datagrams[last][:lengths[last]],
		opened[:],
	)
	assert(result == .Replayed, fmt.tprintf("expected a replay to be refused, got %v", result))
	assert(server.videoReceive.stats.replayed == 1, "expected the replay counted")
}

@(test)
testForgedVideoSequenceDoesNotMoveWindow :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	payload := []u8{1, 2, 3, 4}
	opened: [128]u8
	datagram, n := testSealVideo(&client.videoSend, client.sessionID, payload)

	forged := datagram
	forged[1] = 0xFF // sequence 255: the tag no longer matches
	_, result := openVideoDatagram(&server.videoReceive, server.sessionID, forged[:n], opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a forged sequence to fail, got %v", result))
	assert(!server.videoReceive.window.hasAny, "expected the forged datagram to move nothing")

	_, result = openVideoDatagram(&server.videoReceive, server.sessionID, datagram[:n], opened[:])
	assert(result == .Ok, fmt.tprintf("expected the real datagram to open, got %v", result))
}

// Protocol 44 (#223): a NACK is a video datagram of its own kind under the client's video key and
// counter, and neither kind opens as the other.
@(test)
testVideoNackDatagramKindIsBound :: proc(t: ^testing.T) {
	_ = t
	assert(VIDEO_DATAGRAM_KIND_NACK == 0x03, "expected NACK datagram kind 0x03")
	client, server := testActivatedTransportPair()
	payload := []u8{1, 2, 3, 4}
	datagram: [128]u8
	opened: [128]u8
	n, ok := sealVideoNackDatagram(&client.videoSend, client.sessionID, payload, datagram[:])
	assert(ok && n == len(payload) + VIDEO_DATAGRAM_OVERHEAD, "expected the NACK to seal")
	assert(datagram[0] == VIDEO_DATAGRAM_KIND_NACK, "expected the NACK kind byte first")

	_, result := openVideoDatagram(&server.videoReceive, server.sessionID, datagram[:n], opened[:])
	assert(result == .Malformed, fmt.tprintf("expected a NACK refused as a fragment: %v", result))
	relabelled := datagram
	relabelled[0] = VIDEO_DATAGRAM_KIND_FRAGMENT
	_, result = openVideoDatagram(&server.videoReceive, server.sessionID, relabelled[:n], opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a relabelled NACK refused: %v", result))

	length: int
	length, result = openVideoNackDatagram(
		&server.videoReceive,
		server.sessionID,
		datagram[:n],
		opened[:],
	)
	assert(result == .Ok && string(opened[:length]) == string(payload), "expected the NACK back")
	_, result = openVideoNackDatagram(
		&server.videoReceive,
		server.sessionID,
		datagram[:n],
		opened[:],
	)
	assert(result == .Replayed, fmt.tprintf("expected a repeated NACK refused: %v", result))

	// The next fragment takes the next sequence of the same counter, so no nonce repeats.
	fragment, fragmentN := testSealVideo(&client.videoSend, client.sessionID, payload)
	assert(fragment[1] == 1, "expected the fragment after the NACK to have sequence 1")
	_, result = openVideoNackDatagram(
		&server.videoReceive,
		server.sessionID,
		fragment[:fragmentN],
		opened[:],
	)
	assert(result == .Malformed, fmt.tprintf("expected a fragment refused as a NACK: %v", result))
	_, result = openVideoDatagram(
		&server.videoReceive,
		server.sessionID,
		fragment[:fragmentN],
		opened[:],
	)
	assert(result == .Ok, fmt.tprintf("expected the fragment to open: %v", result))
}

@(test)
testVideoDatagramMalformedAndInactive :: proc(t: ^testing.T) {
	_ = t
	client, server := testActivatedTransportPair()
	opened: [128]u8
	short := [VIDEO_DATAGRAM_OVERHEAD - 1]u8{0 = VIDEO_DATAGRAM_KIND_FRAGMENT}
	_, result := openVideoDatagram(&server.videoReceive, server.sessionID, short[:], opened[:])
	assert(result == .Malformed, fmt.tprintf("expected a short datagram refused, got %v", result))

	datagram, n := testSealVideo(&client.videoSend, client.sessionID, []u8{1, 2, 3})
	tiny: [2]u8
	_, result = openVideoDatagram(&server.videoReceive, server.sessionID, datagram[:n], tiny[:])
	assert(result == .Malformed, fmt.tprintf("expected a small dst refused, got %v", result))

	small: [VIDEO_DATAGRAM_OVERHEAD + 2]u8
	_, ok := sealVideoDatagram(&client.videoSend, client.sessionID, []u8{1, 2, 3}, small[:])
	assert(!ok, "expected sealing into a small buffer to fail")
	assert(client.videoSend.nextSequence == 1, "expected a failed seal to consume no sequence")

	send, receive := TransportState_takeVideoState(&server)
	_ = send
	_, result = openVideoDatagram(&server.videoReceive, server.sessionID, datagram[:n], opened[:])
	assert(result == .Inactive, fmt.tprintf("expected a taken state inactive, got %v", result))
	_, ok = sealVideoDatagram(&server.videoSend, server.sessionID, []u8{1}, opened[:])
	assert(!ok, "expected a taken send state to refuse to seal")

	_, result = openVideoDatagram(&receive, server.sessionID, datagram[:n], opened[:])
	assert(result == .Ok, fmt.tprintf("expected the moved state to open, got %v", result))
	ChannelSendState_wipe(&send)
	VideoReceiveState_wipe(&receive)
}

@(test)
testTakeVideoStateZeroesTheSource :: proc(t: ^testing.T) {
	_ = t
	client, _ := testActivatedTransportPair()
	expectedKey := client.videoSend.key
	send, receive := TransportState_takeVideoState(&client)
	assert(testKeysEqual(send.key, expectedKey), "expected the moved send key")
	assert(send.active && receive.active, "expected the moved halves active")
	assert(testStructIsZero(&client.videoSend), "expected the source send half zeroed")
	assert(testStructIsZero(&client.videoReceive), "expected the source receive half zeroed")
	assert(client.voiceSend.active, "expected the voice halves untouched")
	ChannelSendState_wipe(&send)
	VideoReceiveState_wipe(&receive)
	assert(testStructIsZero(&send) && testStructIsZero(&receive), "expected wipes to zero")
}

// ── Transport v5: the hybrid handshake (protocol 38, #245) ─────────

// Both halves of one handshake as client/transport.odin and server/main.odin run them, with
// the values each side saw. A test changes what one side sees between the steps.
@(private = "file")
TestHandshakeV5 :: struct {
	serverIdentityPrivate: IdentityPrivateKeyBytes,
	serverIdentityPublic:  IdentityPublicKeyBytes,
	clientIdentityPrivate: IdentityPrivateKeyBytes,
	clientIdentityPublic:  IdentityPublicKeyBytes,
	clientEphemeral:       ecdh.Private_Key,
	clientKem:             mlkem.Decapsulation_Key,
	serverEphemeral:       ecdh.Private_Key,
	clientHello:           ClientHello,
	// What the server received: clientHello unless a test changes it.
	serverSeenHello:       ClientHello,
	serverHello:           ServerHello,
	serverKemSecret:       TransportKemSharedSecretBytes,
	sessionID:             SessionID,
	challenge:             AuthChallengeBytes,
}

@(private = "file")
testHandshakeV5Begin :: proc(handshake: ^TestHandshakeV5) {
	ok: bool
	handshake.serverIdentityPrivate, handshake.serverIdentityPublic, ok = generateIdentityKeyPair()
	assert(ok, "expected a server identity key")
	handshake.clientIdentityPrivate, handshake.clientIdentityPublic, ok = generateIdentityKeyPair()
	assert(ok, "expected a client identity key")

	clientEphemeralPublic: KeyExchangePublicKeyBytes
	handshake.clientEphemeral, clientEphemeralPublic, ok = generateKeyExchangeKeyPair()
	assert(ok, "expected a client ephemeral key")
	clientKemPublic, kemOK := generateTransportKemKeyPair(&handshake.clientKem)
	assert(kemOK, "expected a client ML-KEM key")
	handshake.clientHello = ClientHello {
		version                  = protocolVersion,
		nickname                 = "hayseed",
		clientDeviceKey          = DevicePublicKeyBytes(handshake.clientIdentityPublic),
		clientEphemeralPublicKey = clientEphemeralPublic,
		clientKemPublicKey       = clientKemPublic,
	}
	handshake.serverSeenHello = handshake.clientHello
	handshake.sessionID, ok = generateSessionID()
	assert(ok, "expected a session ID")
	handshake.challenge, ok = generateAuthChallenge()
	assert(ok, "expected a challenge")
}

// The server's half up to ServerHello, from serverSeenHello.
@(private = "file")
testHandshakeV5ServerHello :: proc(handshake: ^TestHandshakeV5) {
	serverEphemeralPublic: KeyExchangePublicKeyBytes
	ok: bool
	handshake.serverEphemeral, serverEphemeralPublic, ok = generateKeyExchangeKeyPair()
	assert(ok, "expected a server ephemeral key")
	kemCiphertext: TransportKemCiphertextBytes
	kemCiphertext, handshake.serverKemSecret, ok = transportKemEncapsulate(
		handshake.serverSeenHello.clientKemPublicKey,
	)
	assert(ok, "expected the server to encapsulate to the client's ML-KEM key")
	hello := handshake.serverSeenHello
	handshake.serverHello, ok = signServerHello(
		handshake.serverIdentityPrivate,
		buildServerHelloProof(
			handshake.sessionID,
			hello.nickname,
			hello.clientDeviceKey,
			hello.clientEphemeralPublicKey,
			hello.clientKemPublicKey,
			handshake.serverIdentityPublic,
			serverEphemeralPublic,
			kemCiphertext,
		),
	)
	assert(ok, "expected a signed ServerHello")
}

// The client's proof and keys from the ServerHello it received.
@(private = "file")
testHandshakeV5Client :: proc(
	handshake: ^TestHandshakeV5,
	serverHello: ServerHello,
) -> (
	ClientAuthRequestPayload,
	DirectionalTransportKeys,
) {
	hello := handshake.clientHello
	proof := buildClientAuthProof(
		handshake.sessionID,
		handshake.challenge,
		hello.nickname,
		hello.clientDeviceKey,
		hello.clientEphemeralPublicKey,
		hello.clientKemPublicKey,
		serverHello.serverIdentityPublicKey,
		serverHello.serverEphemeralPublicKey,
		serverHello.serverKemCiphertext,
		ClientSignInClaims{accountKey = handshake.clientIdentityPublic},
	)
	request, signOK := signClientAuthRequest(handshake.clientIdentityPrivate, proof)
	assert(signOK, "expected a signed auth request")
	secret, secretOK := deriveSharedSecret(
		&handshake.clientEphemeral,
		serverHello.serverEphemeralPublicKey,
	)
	assert(secretOK, "expected the client's X25519 secret")
	kemSecret, kemOK := transportKemDecapsulate(
		&handshake.clientKem,
		serverHello.serverKemCiphertext,
	)
	assert(kemOK, "expected the client to decapsulate")
	transcript, transcriptOK := deriveHandshakeTranscriptHash(
		buildServerHelloProof(
			handshake.sessionID,
			hello.nickname,
			hello.clientDeviceKey,
			hello.clientEphemeralPublicKey,
			hello.clientKemPublicKey,
			serverHello.serverIdentityPublicKey,
			serverHello.serverEphemeralPublicKey,
			serverHello.serverKemCiphertext,
		),
		proof,
	)
	assert(transcriptOK, "expected the client's transcript hash")
	return request,
		deriveDirectionalTransportKeys(
			.Client,
			handshake.sessionID,
			kemSecret,
			secret,
			transcript,
		)
}

// The server's half after ClientAuthRequest: whether the client's signature verified, and the
// keys it derives either way.
@(private = "file")
testHandshakeV5Server :: proc(
	handshake: ^TestHandshakeV5,
	request: ClientAuthRequestPayload,
) -> (
	bool,
	DirectionalTransportKeys,
) {
	hello := handshake.serverSeenHello
	serverHello := handshake.serverHello
	serverProof := buildServerHelloProof(
		handshake.sessionID,
		hello.nickname,
		hello.clientDeviceKey,
		hello.clientEphemeralPublicKey,
		hello.clientKemPublicKey,
		serverHello.serverIdentityPublicKey,
		serverHello.serverEphemeralPublicKey,
		serverHello.serverKemCiphertext,
	)
	clientProof := buildClientAuthProof(
		handshake.sessionID,
		handshake.challenge,
		hello.nickname,
		hello.clientDeviceKey,
		hello.clientEphemeralPublicKey,
		hello.clientKemPublicKey,
		serverHello.serverIdentityPublicKey,
		serverHello.serverEphemeralPublicKey,
		serverHello.serverKemCiphertext,
		request.claims,
	)
	verified := verifyClientAuthRequestSignature(
		hello.clientDeviceKey,
		clientProof,
		request,
	)
	secret, secretOK := deriveSharedSecret(
		&handshake.serverEphemeral,
		hello.clientEphemeralPublicKey,
	)
	assert(secretOK, "expected the server's X25519 secret")
	transcript, transcriptOK := deriveHandshakeTranscriptHash(serverProof, clientProof)
	assert(transcriptOK, "expected the server's transcript hash")
	return verified,
		deriveDirectionalTransportKeys(
			.Server,
			handshake.sessionID,
			handshake.serverKemSecret,
			secret,
			transcript,
		)
}

@(private = "file")
testHandshakeV5End :: proc(handshake: ^TestHandshakeV5) {
	ecdh.private_key_clear(&handshake.clientEphemeral)
	ecdh.private_key_clear(&handshake.serverEphemeral)
	mlkem.decapsulation_key_clear(&handshake.clientKem)
}

@(private = "file")
testDirectionalKeysMatch :: proc(client, server: DirectionalTransportKeys) -> bool {
	return client.sendKey == server.receiveKey && client.receiveKey == server.sendKey
}

@(test)
testTransportHandshakeV5DerivesEqualKeys :: proc(t: ^testing.T) {
	_ = t
	handshake := new(TestHandshakeV5)
	defer free(handshake)
	testHandshakeV5Begin(handshake)
	defer testHandshakeV5End(handshake)
	testHandshakeV5ServerHello(handshake)

	assert(
		verifyServerHello(handshake.serverHello, handshake.clientHello),
		"expected the client to verify the server's v5 hello",
	)
	request, clientKeys := testHandshakeV5Client(handshake, handshake.serverHello)
	defer DirectionalTransportKeys_wipe(&clientKeys)
	verified, serverKeys := testHandshakeV5Server(handshake, request)
	defer DirectionalTransportKeys_wipe(&serverKeys)
	assert(verified, "expected the server to verify the client's v5 auth request")
	assert(
		testDirectionalKeysMatch(clientKeys, serverKeys),
		"expected both halves of a v5 handshake to derive the same keys",
	)
	assert(
		testStructIsZero(&handshake.clientKem),
		"expected decapsulation to clear the client's ML-KEM decapsulation key",
	)
	_, again := transportKemDecapsulate(
		&handshake.clientKem,
		handshake.serverHello.serverKemCiphertext,
	)
	assert(!again, "expected a cleared decapsulation key to refuse a second decapsulation")
}

// A server (or anyone between) that swaps the client's ML-KEM key fails the server's signature
// at the client and the client's signature at the server, and the keys differ.
@(test)
testTransportHandshakeV5BindsKemPublicKey :: proc(t: ^testing.T) {
	_ = t
	handshake := new(TestHandshakeV5)
	defer free(handshake)
	testHandshakeV5Begin(handshake)
	defer testHandshakeV5End(handshake)

	substitute: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&substitute)
	substitutePublic, ok := generateTransportKemKeyPair(&substitute)
	assert(ok, "expected a substitute ML-KEM key")
	handshake.serverSeenHello.clientKemPublicKey = substitutePublic
	testHandshakeV5ServerHello(handshake)

	assert(
		!verifyServerHello(handshake.serverHello, handshake.clientHello),
		"expected a ServerHello signed over another ML-KEM key to fail at the client",
	)
	request, clientKeys := testHandshakeV5Client(handshake, handshake.serverHello)
	defer DirectionalTransportKeys_wipe(&clientKeys)
	verified, serverKeys := testHandshakeV5Server(handshake, request)
	defer DirectionalTransportKeys_wipe(&serverKeys)
	assert(!verified, "expected the client's signature to fail over a swapped ML-KEM key")
	assert(
		!testDirectionalKeysMatch(clientKeys, serverKeys),
		"expected a swapped ML-KEM key to give the two sides different keys",
	)
}

// A changed ciphertext fails the server's signature, the client's signature and the keys
// (ML-KEM's implicit rejection gives the client a different secret, not an error).
@(test)
testTransportHandshakeV5BindsKemCiphertext :: proc(t: ^testing.T) {
	_ = t
	handshake := new(TestHandshakeV5)
	defer free(handshake)
	testHandshakeV5Begin(handshake)
	defer testHandshakeV5End(handshake)
	testHandshakeV5ServerHello(handshake)

	tampered := handshake.serverHello
	tampered.serverKemCiphertext[100] ~= 0x01
	assert(
		!verifyServerHello(tampered, handshake.clientHello),
		"expected a changed ML-KEM ciphertext to fail the server's signature",
	)
	request, clientKeys := testHandshakeV5Client(handshake, tampered)
	defer DirectionalTransportKeys_wipe(&clientKeys)
	verified, serverKeys := testHandshakeV5Server(handshake, request)
	defer DirectionalTransportKeys_wipe(&serverKeys)
	assert(!verified, "expected the client's signature over a changed ciphertext to fail")
	assert(
		!testDirectionalKeysMatch(clientKeys, serverKeys),
		"expected a changed ML-KEM ciphertext to give the two sides different keys",
	)

	// The transcript itself covers both fields.
	hello := handshake.clientHello
	proof := buildServerHelloProof(
		handshake.sessionID,
		hello.nickname,
		hello.clientDeviceKey,
		hello.clientEphemeralPublicKey,
		hello.clientKemPublicKey,
		handshake.serverIdentityPublic,
		handshake.serverHello.serverEphemeralPublicKey,
		handshake.serverHello.serverKemCiphertext,
	)
	authProof: ClientAuthProof
	original, originalOK := deriveHandshakeTranscriptHash(proof, authProof)
	changedKey := proof
	changedKey.clientKemPublicKey[0] ~= 0x01
	withKey, keyOK := deriveHandshakeTranscriptHash(changedKey, authProof)
	changedCiphertext := proof
	changedCiphertext.serverKemCiphertext[0] ~= 0x01
	withCiphertext, ciphertextOK := deriveHandshakeTranscriptHash(changedCiphertext, authProof)
	assert(originalOK && keyOK && ciphertextOK, "expected every transcript hash to encode")
	assert(original != withKey, "expected the transcript hash to cover the ML-KEM key")
	assert(original != withCiphertext, "expected the transcript hash to cover the ciphertext")
}

// An encapsulation key whose coefficients are not below the modulus (FIPS 203 7.2) is refused
// before anything is encapsulated, as the server refuses such a hello.
@(test)
testTransportKemRefusesMalformedKey :: proc(t: ^testing.T) {
	_ = t
	malformed: TransportKemPublicKeyBytes
	for index in 0 ..< len(malformed) {
		malformed[index] = 0xff
	}
	ciphertext, secret, ok := transportKemEncapsulate(malformed)
	assert(!ok, "expected an encapsulation key with coefficients of 4095 to be refused")
	assert(
		testBytesAreZero(ciphertext[:]) && testBytesAreZero(secret[:]),
		"expected a refused key to return no ciphertext and no secret",
	)

	// One coefficient out of range is enough: 0xff 0x0f encodes 4095 in the first one.
	key: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&key)
	valid, validOK := generateTransportKemKeyPair(&key)
	assert(validOK, "expected an ML-KEM key")
	_, _, encapsulateOK := transportKemEncapsulate(valid)
	assert(encapsulateOK, "expected a generated ML-KEM key to be accepted")
	valid[0] = 0xff
	valid[1] |= 0x0f
	_, _, oneOK := transportKemEncapsulate(valid)
	assert(!oneOK, "expected a key with one coefficient above the modulus to be refused")
}

@(test)
testTransportKemSizes :: proc(t: ^testing.T) {
	_ = t
	assert(
		TRANSPORT_KEM_PUBLIC_KEY_SIZE == mlkem.ENCAPSULATION_KEY_SIZES[.ML_KEM_768],
		fmt.tprintf(
			"expected the ML-KEM-768 key size %d, got %d",
			mlkem.ENCAPSULATION_KEY_SIZES[.ML_KEM_768],
			TRANSPORT_KEM_PUBLIC_KEY_SIZE,
		),
	)
	assert(
		TRANSPORT_KEM_CIPHERTEXT_SIZE == mlkem.CIPHERTEXT_SIZES[.ML_KEM_768],
		fmt.tprintf(
			"expected the ML-KEM-768 ciphertext size %d, got %d",
			mlkem.CIPHERTEXT_SIZES[.ML_KEM_768],
			TRANSPORT_KEM_CIPHERTEXT_SIZE,
		),
	)

	// The largest ClientHello (a 32-byte nickname) fits the server's pre-auth packet bound.
	hello := ClientHello {
		version  = protocolVersion,
		nickname = "abcdefghijklmnopqrstuvwxyz012345",
	}
	for index in 0 ..< len(hello.clientKemPublicKey) {
		hello.clientKemPublicKey[index] = 0xff
	}
	bytes, ok := buildPacketBytes(.ClientHello, hello)
	assert(ok, "expected the ClientHello packet to encode")
	defer delete(bytes)
	assert(
		len(bytes) <= PRE_AUTH_PACKET_MAX_BYTES,
		fmt.tprintf(
			"expected a ClientHello of at most %d bytes, got %d",
			PRE_AUTH_PACKET_MAX_BYTES,
			len(bytes),
		),
	)
}
