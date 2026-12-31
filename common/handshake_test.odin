package common

import "core:crypto"
import "core:crypto/_mlkem"
import "core:crypto/chacha20poly1305"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:encoding/endian"
import "core:fmt"
import "core:strings"
import "core:testing"

// The handshake of protocol 56 (#290) against known answers, and what nobody on the way, no other
// server and no other client can do with it.

// Vectors from dev/tools/e2ee-vectors.py (handshake_vectors), an independent implementation. If
// they change, clients and servers built before and after cannot talk to each other.
@(private = "file")
KAT_HANDSHAKE_HELLO_HASH :: "90b1b6a0336164ef1668f8e8b2bb85784974a3f133e4ac6b6b499dc72aab4b36"
@(private = "file")
KAT_HANDSHAKE_SERVER_SIGNATURE ::
	"1bc5ed98e901696dac5053e1f45b821aa04c51eed392cb8458649b2f3b5fa149abd1e271fb89a2a3" +
	"d67905edd71e2d35b4dc7a8b090c12b497f1c57ab49fb007"
@(private = "file")
KAT_HANDSHAKE_IDENTITY ::
	"a3686e69636b6e616d6567686179736565646f636c69656e744465766963654b657958208239ea23" +
	"5e73ae3ce85bcdc1916819cfe43516e89d9d2d4f2afb64f4350fb5f366636c61696d73a36a616363" +
	"6f756e744b657958205b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f41527192" +
	"456b7265676973746572696e67f46d72656e616d654163636f756e74f5"
@(private = "file")
KAT_HANDSHAKE_CLIENT_SIGNATURE ::
	"93c3600d50ce241f1deee260a8d7a965b144063fe8ccd1725ee0ac6d06ebcb56c8c509a1cf0f3596" +
	"88d666dfc434b5d0d0a690dfbcf32e0b665842d62ed82e08"
@(private = "file")
KAT_HANDSHAKE_IDENTITY_KEY :: "6642fcc18baef6a15b288d21a9013dbf63f431b01b6d1a170ff01e60fb5e6f59"
@(private = "file")
KAT_HANDSHAKE_SEALED_IDENTITY ::
	"f8b322a7acaa3fc5596822b4c0c2dd81ad8fb79f1fda6b2ae619cf0f6d2d5370472aad307e4f4915" +
	"b9dcabf614395154d42f3bd93f9aa6e68fb27008728823e9ae318917d89e9f808d15fb3a87d7831f" +
	"9cd7f0baa72b7d8a89e0b68002153cad29263226dd550de29ee9256ab40df0e5385fff8375075622" +
	"5f50569ad7eda371de6da22144e63521f55e077550356e472f07ece422da197de476ddc3af397443" +
	"df0fd7e9e5f22c9c9d2886dff78181d8ae526aa81641c8e313f946b342ecd3b06a9286397f698a23" +
	"995876838bc5dfb8e51e51d44375222d233164490fb2c317cbf5f7790519d92e1a401e79af25297d" +
	"7c587503710578ea5bec4aa4e13bc85f0695e5fd1915efa8d1a076d8b7823f77af228d6b9c645dff" +
	"f140ab1e9cb7751b9c8678ae12ef7171c1c5cd8ac0c9c2a298731d70f9e560b632dae25d3dc7a5d9" +
	"3e083fd1c1561bf768c51028b5e2dac4aed56e81b4db442b431dfd46a3cd3ba276b18a616b987e03" +
	"460031f93ba1ef25d9b515b184d4cc10af9be1a177c750767dc88f1e37c7345b618156e2e125e982" +
	"7bcb29c01462b58a61cb31fd62a18f2151eb365fb20dcb0d6f865ade15c6890412fa669ec962bf47" +
	"6df83b4a7f572ebfccc613f8f4eea2518de0885f2ec94d6bcc2f60920b25b454801a2adec6221e74" +
	"b5683f8919e8cf47253cf6cc429e25890226e9adb5451641e59ef1b44e0217b66aa95b329c850f12" +
	"cb4eda1af07a5e64"
@(private = "file")
KAT_HANDSHAKE_SESSION_KEYS ::
	"4a92a5a774972fc0a299949acbc5911b8e017c99cc83d280c99a163b5301172d57ca19213c0aba01" +
	"52e9212a2491012b464a831a416edca413093e3130bf08b8ef930e9f92f0ae0dc521d10129b06ff5" +
	"c095ab9b9071e0c5b9f0c5d39a7855bc676bbb7006d023c469d008907fb7969f5e32391958532cab" +
	"0f04597147e1626532251739fc7848e2406cf94e5e33d66a5d5349d2f3f55cf3a4266b0d5b3630d2" +
	"e125728fe029e2b35b9d286682942cb764244cfaa58b51d05000a87cbb4ba0bb5c544f26b3a4e86d" +
	"7691b29db676556cff6feab6a67c17832af70036e2de431b0970f46b4d7852a02f1c502a2ef61f07" +
	"013e6ae4d2f458cbf3acffcb8d7bf45c"

@(private = "file")
handshakeTestHex :: proc(text: string, $N: int) -> (bytes: [N]u8) {
	ok := decodeHexIntoBuffer(text, bytes[:])
	assert(ok, fmt.tprintf("expected %d bytes of hex", N))
	return bytes
}

@(private = "file")
handshakeTestLabel :: proc(label: string) -> [32]u8 {
	return hashBytes(transmute([]u8)label)
}

@(private = "file")
handshakeTestEphemeral :: proc(
	privateKey: ^ecdh.Private_Key,
	label: string,
) -> (
	publicKeyBytes: KeyExchangePublicKeyBytes,
) {
	bytes := handshakeTestLabel(label)
	ok := ecdh.private_key_set_bytes(privateKey, .X25519, bytes[:])
	assert(ok, "expected an X25519 key from a label")
	publicKey: ecdh.Public_Key
	ecdh.public_key_set_priv(&publicKey, privateKey)
	ecdh.public_key_bytes(&publicKey, publicKeyBytes[:])
	return publicKeyBytes
}

@(private = "file")
handshakeTestIsZero :: proc(value: ^$T) -> bool {
	return isZeroPadding(([^]u8)(value)[:size_of(T)])
}

// The keys in the order in which they are derived.
@(private = "file")
handshakeTestKeysInOrder :: proc(client: DirectionalTransportKeys) -> (keys: [8][32]u8) {
	for channel in ([4]TransportChannel{.Control, .Voice, .File, .Video}) {
		index := 0
		switch channel {
		case .Control:
			index = 0
		case .Voice:
			index = 2
		case .File:
			index = 4
		case .Video:
			index = 6
		}
		keys[index] = client.sendKey[channel]
		keys[index + 1] = client.receiveKey[channel]
	}
	return keys
}

@(private = "file")
handshakeTestKeysMatch :: proc(client, server: DirectionalTransportKeys) -> bool {
	return client.sendKey == server.receiveKey && client.receiveKey == server.sendKey
}

// Both halves with the vector's keys and fresh values: the hash over the hellos, the signatures,
// the sealed bytes and all eight keys are the ones that Python computes from the documentation.
@(test)
testHandshakeKnownAnswers :: proc(t: ^testing.T) {
	_ = t
	serverPrivate := IdentityPrivateKeyBytes(
		handshakeTestLabel("haychat-e2ee-test-server-identity"),
	)
	devicePrivate := IdentityPrivateKeyBytes(handshakeTestLabel("haychat-e2ee-test-bob-identity"))
	accountPrivate := IdentityPrivateKeyBytes(
		handshakeTestLabel("haychat-e2ee-test-alice-identity"),
	)
	serverPublic, serverOK := identityPublicKeyFromPrivateKey(serverPrivate)
	devicePublic, deviceOK := identityPublicKeyFromPrivateKey(devicePrivate)
	accountPublic, accountOK := identityPublicKeyFromPrivateKey(accountPrivate)
	assert(serverOK && deviceOK && accountOK, "expected the vector's identity keys")

	clientEphemeral, serverEphemeral: ecdh.Private_Key
	defer ecdh.private_key_clear(&clientEphemeral)
	defer ecdh.private_key_clear(&serverEphemeral)
	clientKem: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&clientKem)
	seed: KEMSeedBytes
	d := handshakeTestLabel("haychat-handshake-test-client-kem-d")
	z := handshakeTestLabel("haychat-handshake-test-client-kem-z")
	copy(seed[:32], d[:])
	copy(seed[32:], z[:])
	clientKemPublic, kemOK := kemKeyPairFromSeed(seed, &clientKem)
	assert(kemOK, "expected the vector's ML-KEM key")
	clientHello := ClientHello {
		version                  = 56,
		clientEphemeralPublicKey = handshakeTestEphemeral(
			&clientEphemeral,
			"haychat-handshake-test-client-x25519",
		),
		clientKemPublicKey       = TransportKemPublicKeyBytes(clientKemPublic),
	}

	serverHello := ServerHello {
		version                  = 56,
		serverIdentityPublicKey  = serverPublic,
		serverEphemeralPublicKey = handshakeTestEphemeral(
			&serverEphemeral,
			"haychat-handshake-test-server-x25519",
		),
	}
	sessionLabel := handshakeTestLabel("haychat-handshake-test-session-id")
	copy(serverHello.sessionID[:], sessionLabel[:])
	encapsulation: mlkem.Encapsulation_Key
	mlkem.encapsulation_key_set_decaps(&encapsulation, &clientKem)
	kemSecret: TransportKemSharedSecretBytes
	m := handshakeTestLabel("haychat-handshake-test-kem-m")
	_mlkem.kem_encaps_internal(
		kemSecret[:],
		serverHello.serverKemCiphertext[:],
		&encapsulation,
		m[:],
	)

	signed, helloHash, signOK := signServerHello(serverPrivate, clientHello, serverHello)
	assert(signOK, "expected the server to sign")
	assert(
		helloHash == FingerprintBytes(handshakeTestHex(KAT_HANDSHAKE_HELLO_HASH, 32)),
		"expected the vector's hash over both hellos",
	)
	assert(
		signed.signature == SignatureBytes(handshakeTestHex(KAT_HANDSHAKE_SERVER_SIGNATURE, 64)),
		"expected the vector's server signature",
	)

	identity := ClientIdentityPayload {
		nickname = "hayseed",
		clientDeviceKey = DevicePublicKeyBytes(devicePublic),
		claims = {accountKey = accountPublic, renameAccount = true},
	}
	encoded, encodeErr := cbor.marshal(identity)
	assert(encodeErr == nil, "expected the identity to encode")
	defer delete(encoded)
	expectedIdentity := handshakeTestHex(KAT_HANDSHAKE_IDENTITY, len(KAT_HANDSHAKE_IDENTITY) / 2)
	assert(string(encoded) == string(expectedIdentity[:]), "expected the vector's identity bytes")

	verified, verifyOK := verifyServerHello(clientHello, signed)
	assert(verifyOK, "expected the client to accept the server's hello")
	request, clientKeys, answerOK := answerServerHello(
		verified,
		&clientEphemeral,
		&clientKem,
		devicePrivate,
		identity,
	)
	assert(answerOK, "expected the client to seal its identity")
	assert(
		request.sealedIdentity ==
		handshakeTestHex(KAT_HANDSHAKE_SEALED_IDENTITY, CLIENT_IDENTITY_SEALED_SIZE),
		"expected the vector's sealed identity",
	)
	expectedKeys := transmute([8][32]u8)handshakeTestHex(KAT_HANDSHAKE_SESSION_KEYS, 256)
	for key, index in handshakeTestKeysInOrder(clientKeys) {
		assert(key == expectedKeys[index], fmt.tprintf("expected the vector's key %d", index))
	}

	handshake := ServerHandshake {
		clientEphemeralPublicKey = clientHello.clientEphemeralPublicKey,
		ephemeralPrivateKey      = serverEphemeral,
		kemSharedSecret          = kemSecret,
		helloHash                = helloHash,
		serverSignature          = signed.signature,
	}
	secret := handshakeTestSecret(&handshake)
	assert(
		deriveClientIdentityKey(&secret) ==
		TransportKey(handshakeTestHex(KAT_HANDSHAKE_IDENTITY_KEY, 32)),
		"expected the vector's identity key",
	)
	opened, serverKeys, openError := openClientAuthRequest(&handshake, request)
	defer delete(opened.nickname)
	assert(openError == .None, fmt.tprintf("expected the server to open it, got %v", openError))
	assert(
		opened.nickname == identity.nickname &&
		opened.clientDeviceKey == identity.clientDeviceKey &&
		opened.claims == identity.claims,
		"expected the identity as the client gave it",
	)
	assert(handshakeTestKeysMatch(clientKeys, serverKeys), "expected the same keys on both sides")

	// The sealed plaintext is the signature, the length and the identity, and the rest is zeros.
	plaintext, plaintextOK := handshakeTestOpen(&secret, request)
	assert(plaintextOK, "expected the plaintext")
	clientSignature := handshakeTestHex(KAT_HANDSHAKE_CLIENT_SIGNATURE, 64)
	assert(
		string(plaintext[:64]) == string(clientSignature[:]) &&
		endian.unchecked_get_u16le(plaintext[64:]) == u16(len(encoded)) &&
		string(plaintext[66:][:len(encoded)]) == string(encoded) &&
		isZeroPadding(plaintext[66 + len(encoded):]),
		"expected the documented layout",
	)
}

// The secret that a server's handshake leads to, for a test that seals or opens by hand.
@(private = "file")
handshakeTestSecret :: proc(handshake: ^ServerHandshake) -> HandshakeSecretBytes {
	sharedSecret, ok := deriveSharedSecret(
		&handshake.ephemeralPrivateKey,
		handshake.clientEphemeralPublicKey,
	)
	assert(ok, "expected the X25519 secret")
	return deriveHandshakeSecret(handshake.helloHash, handshake.kemSharedSecret, sharedSecret)
}

@(private = "file")
handshakeTestOpen :: proc(
	secret: ^HandshakeSecretBytes,
	request: ClientAuthRequestPayload,
) -> (
	plaintext: [CLIENT_IDENTITY_PLAINTEXT_SIZE]u8,
	ok: bool,
) {
	sealed := request.sealedIdentity
	key := deriveClientIdentityKey(secret)
	nonce: TransportNonce
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	ok = chacha20poly1305.open(
		&ctx,
		plaintext[:],
		nonce[:],
		nil,
		sealed[:CLIENT_IDENTITY_PLAINTEXT_SIZE],
		sealed[CLIENT_IDENTITY_PLAINTEXT_SIZE:],
	)
	return plaintext, ok
}

// Seals any plaintext as a client with the session's secret could.
@(private = "file")
handshakeTestSeal :: proc(
	secret: ^HandshakeSecretBytes,
	plaintext: [CLIENT_IDENTITY_PLAINTEXT_SIZE]u8,
) -> (
	request: ClientAuthRequestPayload,
) {
	plaintextCopy := plaintext
	key := deriveClientIdentityKey(secret)
	nonce: TransportNonce
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	chacha20poly1305.seal(
		&ctx,
		request.sealedIdentity[:CLIENT_IDENTITY_PLAINTEXT_SIZE],
		request.sealedIdentity[CLIENT_IDENTITY_PLAINTEXT_SIZE:],
		nonce[:],
		nil,
		plaintextCopy[:],
	)
	return request
}

// One client that connects: its keys, the hello it sent and who it is.
@(private = "file")
TestClient :: struct {
	devicePrivate: IdentityPrivateKeyBytes,
	ephemeral:     ecdh.Private_Key,
	kem:           mlkem.Decapsulation_Key,
	hello:         ClientHello,
	identity:      ClientIdentityPayload,
}

@(private = "file")
TestServer :: struct {
	private: IdentityPrivateKeyBytes,
	public:  IdentityPublicKeyBytes,
}

@(private = "file")
handshakeTestClient :: proc(client: ^TestClient) {
	public: IdentityPublicKeyBytes
	ephemeralOK, identityOK, kemOK: bool
	client.devicePrivate, public, identityOK = generateIdentityKeyPair()
	client.hello.version = protocolVersion
	client.ephemeral, client.hello.clientEphemeralPublicKey, ephemeralOK =
		generateKeyExchangeKeyPair()
	client.hello.clientKemPublicKey, kemOK = generateTransportKemKeyPair(&client.kem)
	assert(identityOK && ephemeralOK && kemOK, "expected the client's keys")
	client.identity = ClientIdentityPayload {
		nickname = "hayseed",
		clientDeviceKey = DevicePublicKeyBytes(public),
		claims = {accountKey = public},
	}
}

@(private = "file")
handshakeTestClientEnd :: proc(client: ^TestClient) {
	ecdh.private_key_clear(&client.ephemeral)
	mlkem.decapsulation_key_clear(&client.kem)
	crypto.zero_explicit(client, size_of(client^))
}

@(private = "file")
handshakeTestServer :: proc() -> (server: TestServer) {
	ok: bool
	server.private, server.public, ok = generateIdentityKeyPair()
	assert(ok, "expected the server's identity key")
	return server
}

@(private = "file")
handshakeTestAnswerHello :: proc(
	server: TestServer,
	hello: ClientHello,
) -> (
	ServerHello,
	ServerHandshake,
) {
	serverHello, handshake, error := answerClientHello(hello, server.private, server.public)
	assert(error == .None, fmt.tprintf("expected the server to answer, got %v", error))
	return serverHello, handshake
}

@(private = "file")
handshakeTestAnswerServer :: proc(
	client: ^TestClient,
	verified: VerifiedServerHello,
) -> (
	ClientAuthRequestPayload,
	DirectionalTransportKeys,
) {
	request, keys, ok := answerServerHello(
		verified,
		&client.ephemeral,
		&client.kem,
		client.devicePrivate,
		client.identity,
	)
	assert(ok, "expected the client to seal its identity")
	return request, keys
}

// What a client would go on with if it did not check the server's signature. The tests below use
// it to show that the server refuses on its own whatever was changed on the way.
@(private = "file")
handshakeTestUnchecked :: proc(client: ^TestClient, hello: ServerHello) -> VerifiedServerHello {
	return VerifiedServerHello{hello = hello, helloHash = hashHandshakeHellos(client.hello, hello)}
}

@(private = "file")
handshakeTestExpectRefusal :: proc(
	handshake: ^ServerHandshake,
	request: ClientAuthRequestPayload,
	expected: ClientAuthRequestError,
	what: string,
) {
	identity, keys, error := openClientAuthRequest(handshake, request)
	assert(error == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, error))
	assert(
		handshakeTestIsZero(&identity) && handshakeTestIsZero(&keys),
		fmt.tprintf("%s: expected no identity and no keys from a refusal", what),
	)
	assert(
		handshakeTestIsZero(handshake),
		fmt.tprintf("%s: expected the handshake to be wiped", what),
	)
}

@(test)
testHandshakeGivesBothSidesTheSameKeys :: proc(t: ^testing.T) {
	_ = t
	client := new(TestClient)
	defer free(client)
	handshakeTestClient(client)
	defer handshakeTestClientEnd(client)
	server := handshakeTestServer()

	serverHello, handshake := handshakeTestAnswerHello(server, client.hello)
	verified, verifyOK := verifyServerHello(client.hello, serverHello)
	assert(verifyOK, "expected the client to accept the hello")
	assert(verified.hello == serverHello, "expected the hello that was checked")
	request, clientKeys := handshakeTestAnswerServer(client, verified)
	assert(
		handshakeTestIsZero(&client.ephemeral) && handshakeTestIsZero(&client.kem),
		"expected the client's ephemeral private keys to be gone",
	)
	identity, serverKeys, error := openClientAuthRequest(&handshake, request)
	defer delete(identity.nickname)
	assert(error == .None, fmt.tprintf("expected the server to open it, got %v", error))
	assert(
		identity.nickname == client.identity.nickname &&
		identity.clientDeviceKey == client.identity.clientDeviceKey &&
		identity.claims == client.identity.claims,
		"expected the client's identity",
	)
	assert(handshakeTestKeysMatch(clientKeys, serverKeys), "expected the same keys")
	assert(handshakeTestIsZero(&handshake), "expected nothing of the handshake to be left")

	// Neither side goes on with a handshake that was used: a second try opens nothing, and no
	// second identity is sealed under the same key.
	handshakeTestExpectRefusal(&handshake, request, .BadKeyExchangeKey, "a second try")
	_, _, again := answerServerHello(
		verified,
		&client.ephemeral,
		&client.kem,
		client.devicePrivate,
		client.identity,
	)
	assert(!again, "expected no second identity for one hello")
}

// Each field of both hellos, changed on the way: the client sees it in the server's signature. One
// that did not look would seal an identity that the server cannot open.
@(test)
testHandshakeCoversEveryFieldOfBothHellos :: proc(t: ^testing.T) {
	_ = t
	Change :: struct {
		name:  string,
		apply: proc(hello: ^ClientHello, answer: ^ServerHello, server: TestServer),
	}
	changes := [?]Change {
		{"version", proc(hello: ^ClientHello, answer: ^ServerHello, server: TestServer) {
				hello.version += 1
			}},
		{"clientEphemeralPublicKey", proc(
				hello: ^ClientHello,
				answer: ^ServerHello,
				server: TestServer,
			) {
				hello.clientEphemeralPublicKey[3] ~= 1
			}},
		{"clientKemPublicKey", proc(
				hello: ^ClientHello,
				answer: ^ServerHello,
				server: TestServer,
			) {
				// The last 32 bytes are a seed, so this is a key like any other.
				hello.clientKemPublicKey[TRANSPORT_KEM_PUBLIC_KEY_SIZE - 1] ~= 1
			}},
		{"ServerHello.version", proc(
				hello: ^ClientHello,
				answer: ^ServerHello,
				server: TestServer,
			) {
				answer.version += 1
			}},
		{"sessionID", proc(hello: ^ClientHello, answer: ^ServerHello, server: TestServer) {
				answer.sessionID[0] ~= 1
			}},
		{"serverIdentityPublicKey", proc(
				hello: ^ClientHello,
				answer: ^ServerHello,
				server: TestServer,
			) {
				answer.serverIdentityPublicKey = server.public
			}},
		{"serverEphemeralPublicKey", proc(
				hello: ^ClientHello,
				answer: ^ServerHello,
				server: TestServer,
			) {
				answer.serverEphemeralPublicKey[3] ~= 1
			}},
		{"serverKemCiphertext", proc(
				hello: ^ClientHello,
				answer: ^ServerHello,
				server: TestServer,
			) {
				answer.serverKemCiphertext[100] ~= 1
			}},
		{"signature", proc(hello: ^ClientHello, answer: ^ServerHello, server: TestServer) {
				answer.signature[5] ~= 1
			}},
	}
	server := handshakeTestServer()
	other := handshakeTestServer()
	for change in changes {
		client := new(TestClient)
		defer free(client)
		handshakeTestClient(client)
		defer handshakeTestClientEnd(client)

		// Once before the server reads it, once on the way back.
		seenByServer := client.hello
		scratch: ServerHello
		change.apply(&seenByServer, &scratch, other)
		serverHello, handshake := handshakeTestAnswerHello(server, seenByServer)
		seenByClient := serverHello
		scratchHello: ClientHello
		change.apply(&scratchHello, &seenByClient, other)
		assert(
			seenByServer != client.hello || seenByClient != serverHello,
			fmt.tprintf("expected %s to be changed", change.name),
		)

		_, verifyOK := verifyServerHello(client.hello, seenByClient)
		assert(!verifyOK, fmt.tprintf("expected the client to see the changed %s", change.name))
		request, _ := handshakeTestAnswerServer(
			client,
			handshakeTestUnchecked(client, seenByClient),
		)
		// The answer's version and signature go into no key, only into what the client signs or
		// checks: the version of the answer is the client's own, so only the client can refuse it.
		switch change.name {
		case "ServerHello.version":
			identity, _, error := openClientAuthRequest(&handshake, request)
			delete(identity.nickname)
			assert(error == .None, "expected the answer's version to be the client's to check")
		case "signature":
			handshakeTestExpectRefusal(&handshake, request, .BadSignature, change.name)
		case:
			handshakeTestExpectRefusal(&handshake, request, .NotOpened, change.name)
		}
	}
}

// Nothing of the identity can be exchanged by somebody who could seal: the device's signature
// covers its bytes, and so do the keys.
@(test)
testHandshakeCoversEveryFieldOfTheIdentity :: proc(t: ^testing.T) {
	_ = t
	changes := [?]proc(identity: ^ClientIdentityPayload) {
		proc(identity: ^ClientIdentityPayload) {identity.nickname = "hayseeD"},
		proc(identity: ^ClientIdentityPayload) {identity.clientDeviceKey[0] ~= 1},
		proc(identity: ^ClientIdentityPayload) {identity.claims.accountKey[0] ~= 1},
		proc(identity: ^ClientIdentityPayload) {identity.claims.registering = true},
		proc(identity: ^ClientIdentityPayload) {identity.claims.renameAccount = true},
	}
	server := handshakeTestServer()
	for change, index in changes {
		client := new(TestClient)
		defer free(client)
		handshakeTestClient(client)
		defer handshakeTestClientEnd(client)
		serverHello, handshake := handshakeTestAnswerHello(server, client.hello)
		verified, verifyOK := verifyServerHello(client.hello, serverHello)
		assert(verifyOK, "expected the client to accept the hello")
		request, _ := handshakeTestAnswerServer(client, verified)

		secret := handshakeTestSecret(&handshake)
		plaintext, openOK := handshakeTestOpen(&secret, request)
		assert(openOK, "expected the plaintext")
		changed := client.identity
		change(&changed)
		encoded, encodeErr := cbor.marshal(changed)
		assert(encodeErr == nil, "expected the changed identity to encode")
		defer delete(encoded)
		assert(
			int(endian.unchecked_get_u16le(plaintext[64:])) == len(encoded) &&
			string(plaintext[66:][:len(encoded)]) != string(encoded),
			fmt.tprintf("expected change %d to change the bytes and not their number", index),
		)
		copy(plaintext[66:], encoded)
		handshakeTestExpectRefusal(
			&handshake,
			handshakeTestSeal(&secret, plaintext),
			.BadSignature,
			fmt.tprintf("identity change %d", index),
		)
	}
}

// Unknown key share: a server that a person signs in to cannot use that sign-in at another server,
// and nobody can make a session of theirs look like somebody else's.
@(test)
testHandshakeCannotBeMovedToAnotherServer :: proc(t: ^testing.T) {
	_ = t
	victim := new(TestClient)
	defer free(victim)
	handshakeTestClient(victim)
	defer handshakeTestClientEnd(victim)
	evil := handshakeTestServer()
	honest := handshakeTestServer()

	// 1. The server passes the honest server's answer on under its own name and signature.
	honestHello, honestHandshake := handshakeTestAnswerHello(honest, victim.hello)
	relayed := honestHello
	relayed.serverIdentityPublicKey = evil.public
	signed, _, signOK := signServerHello(evil.private, victim.hello, relayed)
	assert(signOK, "expected the evil server to sign what it likes")
	verified, verifyOK := verifyServerHello(victim.hello, signed)
	assert(verifyOK, "expected a client that wants the evil server to accept it")
	request, _ := handshakeTestAnswerServer(victim, verified)
	handshakeTestExpectRefusal(&honestHandshake, request, .NotOpened, "a relayed answer")

	// 2. It answers itself, opens the identity, and seals it with the victim's signature for a
	// connection of its own to the honest server.
	second := new(TestClient)
	defer free(second)
	handshakeTestClient(second)
	defer handshakeTestClientEnd(second)
	evilHello, evilHandshake := handshakeTestAnswerHello(evil, second.hello)
	secondVerified, secondOK := verifyServerHello(second.hello, evilHello)
	assert(secondOK, "expected the evil server's own hello to be good")
	secondRequest, _ := handshakeTestAnswerServer(second, secondVerified)
	evilSecret := handshakeTestSecret(&evilHandshake)
	stolen, stolenOK := handshakeTestOpen(&evilSecret, secondRequest)
	assert(stolenOK, "expected the evil server to read who signs in to it")

	attacker := new(TestClient)
	defer free(attacker)
	handshakeTestClient(attacker)
	defer handshakeTestClientEnd(attacker)
	_, attackerHandshake := handshakeTestAnswerHello(honest, attacker.hello)
	attackerSecret := handshakeTestSecret(&attackerHandshake)
	handshakeTestExpectRefusal(
		&attackerHandshake,
		handshakeTestSeal(&attackerSecret, stolen),
		.BadSignature,
		"a stolen identity",
	)

	// 3. A client that names somebody else's device, signed with its own.
	thirdHello, thirdHandshake := handshakeTestAnswerHello(honest, attacker.hello)
	thirdVerified, thirdOK := verifyServerHello(attacker.hello, thirdHello)
	assert(thirdOK, "expected the honest server's hello to be good")
	attacker.identity.clientDeviceKey = second.identity.clientDeviceKey
	thirdRequest, _ := handshakeTestAnswerServer(attacker, thirdVerified)
	handshakeTestExpectRefusal(&thirdHandshake, thirdRequest, .BadSignature, "another's device")
}

// What was recorded is worth nothing later: not to the same server, which answers the same hello
// with other values, not to another one, and not to a client, whose hello is new.
@(test)
testHandshakeReplaysAreRefused :: proc(t: ^testing.T) {
	_ = t
	client := new(TestClient)
	defer free(client)
	handshakeTestClient(client)
	defer handshakeTestClientEnd(client)
	server := handshakeTestServer()
	other := handshakeTestServer()
	recordedHello := client.hello
	recordedAnswer, handshake := handshakeTestAnswerHello(server, client.hello)
	verified, verifyOK := verifyServerHello(client.hello, recordedAnswer)
	assert(verifyOK, "expected the client to accept the hello")
	recordedRequest, _ := handshakeTestAnswerServer(client, verified)
	identity, _, error := openClientAuthRequest(&handshake, recordedRequest)
	delete(identity.nickname)
	assert(error == .None, "expected the first one to be good")

	_, again := handshakeTestAnswerHello(server, recordedHello)
	handshakeTestExpectRefusal(&again, recordedRequest, .NotOpened, "the same server")
	_, elsewhere := handshakeTestAnswerHello(other, recordedHello)
	handshakeTestExpectRefusal(&elsewhere, recordedRequest, .NotOpened, "another server")

	later := new(TestClient)
	defer free(later)
	handshakeTestClient(later)
	defer handshakeTestClientEnd(later)
	_, laterOK := verifyServerHello(later.hello, recordedAnswer)
	assert(!laterOK, "expected a recorded answer to fail for another hello")
}

// A peer that holds the session's secret and seals something else gets a refusal, no crash, and
// nothing is left allocated.
@(test)
testHandshakeRefusesMalformedIdentities :: proc(t: ^testing.T) {
	_ = t
	Change :: struct {
		name:  string,
		apply: proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int),
	}
	changes := [?]Change {
		{
			"a length past the end",
			proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				endian.unchecked_put_u16le(plaintext[64:], CLIENT_IDENTITY_PLAINTEXT_SIZE - 66 + 1)
			},
		},
		{
			"the largest length",
			proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				endian.unchecked_put_u16le(plaintext[64:], max(u16))
			},
		},
		{"no identity", proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				endian.unchecked_put_u16le(plaintext[64:], 0)
				crypto.zero_explicit(&plaintext[66], length)
			}},
		{
			"something after the identity",
			proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				plaintext[66 + length] = 1
			},
		},
		{
			"something in the last byte",
			proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				plaintext[CLIENT_IDENTITY_PLAINTEXT_SIZE - 1] = 1
			},
		},
		{
			// The name was decoded, and what follows breaks off.
			"half an identity",
			proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				endian.unchecked_put_u16le(plaintext[64:], u16(length / 2))
				for index in 66 + length / 2 ..< CLIENT_IDENTITY_PLAINTEXT_SIZE {
					plaintext[index] = 0
				}
			},
		},
		{"no CBOR", proc(plaintext: ^[CLIENT_IDENTITY_PLAINTEXT_SIZE]u8, length: int) {
				plaintext[66] = 0xff
			}},
	}
	server := handshakeTestServer()
	for change in changes {
		client := new(TestClient)
		defer free(client)
		handshakeTestClient(client)
		defer handshakeTestClientEnd(client)
		serverHello, handshake := handshakeTestAnswerHello(server, client.hello)
		verified, verifyOK := verifyServerHello(client.hello, serverHello)
		assert(verifyOK, "expected the client to accept the hello")
		request, _ := handshakeTestAnswerServer(client, verified)
		secret := handshakeTestSecret(&handshake)
		plaintext, openOK := handshakeTestOpen(&secret, request)
		assert(openOK, "expected the plaintext")
		change.apply(&plaintext, int(endian.unchecked_get_u16le(plaintext[64:])))
		handshakeTestExpectRefusal(
			&handshake,
			handshakeTestSeal(&secret, plaintext),
			.Malformed,
			change.name,
		)
	}

	// One flipped bit anywhere in the packet does not open.
	for index in ([3]int{0, CLIENT_IDENTITY_PLAINTEXT_SIZE, CLIENT_IDENTITY_SEALED_SIZE - 1}) {
		client := new(TestClient)
		defer free(client)
		handshakeTestClient(client)
		defer handshakeTestClientEnd(client)
		serverHello, handshake := handshakeTestAnswerHello(server, client.hello)
		verified, _ := verifyServerHello(client.hello, serverHello)
		request, _ := handshakeTestAnswerServer(client, verified)
		request.sealedIdentity[index] ~= 0x80
		handshakeTestExpectRefusal(&handshake, request, .NotOpened, fmt.tprintf("byte %d", index))
	}
}

// The packet that says who signs in has one size, whatever the name's length and the claims are.
@(test)
testSealedIdentityHasOneSize :: proc(t: ^testing.T) {
	_ = t
	server := handshakeTestServer()
	expected := 0
	largest := 0
	for length in NICKNAME_MIN_BYTES ..= NICKNAME_MAX_BYTES {
		client := new(TestClient)
		defer free(client)
		handshakeTestClient(client)
		defer handshakeTestClientEnd(client)
		client.identity.nickname = strings.repeat("n", length, context.temp_allocator)
		client.identity.claims.registering = length % 2 == 0
		client.identity.claims.renameAccount = length % 3 == 0
		encoded, encodeErr := cbor.marshal(client.identity)
		assert(encodeErr == nil, "expected the identity to encode")
		largest = max(largest, 66 + len(encoded))
		delete(encoded)

		serverHello, handshake := handshakeTestAnswerHello(server, client.hello)
		defer ServerHandshake_wipe(&handshake)
		verified, verifyOK := verifyServerHello(client.hello, serverHello)
		assert(verifyOK, "expected the client to accept the hello")
		request, _ := handshakeTestAnswerServer(client, verified)
		packet, packetOK := buildPacketBytes(.ClientAuthRequest, request)
		assert(packetOK, "expected the packet")
		defer delete(packet)
		if expected == 0 {
			expected = len(packet)
		}
		assert(
			len(packet) == expected,
			fmt.tprintf("a name of %d bytes: %d, others %d", length, len(packet), expected),
		)
		assert(len(packet) <= PRE_AUTH_PACKET_MAX_BYTES, "expected it to fit the server's bound")
	}
	// Half is free for what later versions add. Past that, the size has to grow for everybody.
	assert(
		largest <= CLIENT_IDENTITY_PLAINTEXT_SIZE / 2,
		fmt.tprintf("expected the largest identity in half the room, got %d", largest),
	)

	// What does not fit is not sent at all, and the keys are gone as after a success.
	client := new(TestClient)
	defer free(client)
	handshakeTestClient(client)
	defer handshakeTestClientEnd(client)
	client.identity.nickname = strings.repeat("n", 512, context.temp_allocator)
	serverHello, handshake := handshakeTestAnswerHello(server, client.hello)
	defer ServerHandshake_wipe(&handshake)
	verified, _ := verifyServerHello(client.hello, serverHello)
	request, keys, ok := answerServerHello(
		verified,
		&client.ephemeral,
		&client.kem,
		client.devicePrivate,
		client.identity,
	)
	assert(!ok, "expected an identity that is too large to be refused")
	assert(
		handshakeTestIsZero(&request) &&
		handshakeTestIsZero(&keys) &&
		handshakeTestIsZero(&client.ephemeral) &&
		handshakeTestIsZero(&client.kem),
		"expected nothing sent and nothing left",
	)
}

// The size of a sealed packet for a session that is not signed in.
@(private = "file")
handshakeTestAnswerSize :: proc(
	state: ^TransportState,
	messageType: MessageType,
	payload: $T,
	padded := true,
) -> int {
	sealed, ok := sealPacketForSession(state, messageType, payload, padded)
	assert(ok, "expected the answer to seal")
	defer delete(sealed.payload)
	return len(sealed.payload)
}

// A ban, its reason, an approval that is still waiting and a name that is taken look the same from
// outside: every answer up to the padded size has one size.
@(test)
testAnswersToASignInHaveOneSize :: proc(t: ^testing.T) {
	_ = t
	secret := HandshakeSecretBytes {
		0 = 9,
	}
	sender := TransportState_init(.Server)
	receiver := TransportState_init(.Client)
	defer TransportState_deinit(&sender)
	defer TransportState_deinit(&receiver)
	TransportState_activate(
		&sender,
		{},
		deriveDirectionalTransportKeys(.Server, &secret, {}),
		.Trusted,
	)
	TransportState_activate(
		&receiver,
		{},
		deriveDirectionalTransportKeys(.Client, &secret, {}),
		.Trusted,
	)

	expected := handshakeTestAnswerSize(&sender, .ServerAuthFailure, ServerAuthFailurePayload{})
	// As long as the reason of a declined sign-up request gets, in characters of three bytes. A
	// ban's has at most ADMIN_REASON_MAX_BYTES.
	longest := fmt.tprintf(
		"Your sign-up request was declined: %s",
		strings.repeat("李", REGISTRATION_REASON_MAX_CHARS, context.temp_allocator),
	)
	for length in ([5]int{1, 23, 24, 35 + ADMIN_REASON_MAX_BYTES, len(longest)}) {
		size := handshakeTestAnswerSize(
			&sender,
			.ServerAuthFailure,
			ServerAuthFailurePayload{message = longest[:length]},
		)
		assert(
			size == expected,
			fmt.tprintf("a reason of %d bytes: %d, others %d", length, size, expected),
		)
	}
	success := handshakeTestAnswerSize(
		&sender,
		.ServerAuthSuccess,
		ServerAuthSuccessPayload{userId = 7, message = "Welcome"},
	)
	assert(success == expected, fmt.tprintf("a success: %d, others %d", success, expected))
	plain := handshakeTestAnswerSize(
		&sender,
		.ServerAuthFailure,
		ServerAuthFailurePayload{message = longest[:1]},
		false,
	)
	assert(plain < expected / 4, "expected a packet after the sign-in to have its own size")

	assert(
		signInAnswerPaddedSize(0) == 2048 &&
		signInAnswerPaddedSize(2048) == 2048 &&
		signInAnswerPaddedSize(2049) == 4096 &&
		signInAnswerPaddedSize(8193) == 16384,
		"expected the size to double until the answer fits",
	)

	// The client reads a padded answer as if there were no padding, a larger one too.
	for text in ([2]string{"banned", strings.repeat("x", 3000, context.temp_allocator)}) {
		sealed, sealOK := sealPacketForSession(
			&sender,
			.ServerAuthFailure,
			ServerAuthFailurePayload{message = text},
			true,
		)
		assert(sealOK, "expected the answer to seal")
		defer delete(sealed.payload)
		receiver.controlReceive.nextSequence = sender.controlSend.nextSequence - 1
		opened, openOK := openPacketForSession(&receiver, sealed)
		assert(openOK, "expected the client to open a padded answer")
		defer delete(opened.payload)
		failure: ServerAuthFailurePayload
		assert(
			opened.messageType == .ServerAuthFailure &&
			cbor.unmarshal(opened.payload, &failure) == nil,
			"expected the refusal",
		)
		defer delete(failure.message)
		assert(failure.message == text, "expected the text of the refusal")
	}
}

// Zeros may follow a sealed packet, and nothing else: whatever is there is under the seal, so the
// other side put it there, and it is no HayChat of this protocol.
@(test)
testSealedPacketRefusesAnythingButZerosAfterIt :: proc(t: ^testing.T) {
	_ = t
	secret := HandshakeSecretBytes {
		0 = 9,
	}
	for last in ([2]u8{0, 1}) {
		sender := TransportState_init(.Server)
		receiver := TransportState_init(.Client)
		defer TransportState_deinit(&sender)
		defer TransportState_deinit(&receiver)
		TransportState_activate(
			&sender,
			{},
			deriveDirectionalTransportKeys(.Server, &secret, {}),
			.Trusted,
		)
		TransportState_activate(
			&receiver,
			{},
			deriveDirectionalTransportKeys(.Client, &secret, {}),
			.Trusted,
		)
		inner, innerOK := buildPacketBytes(
			.ServerAuthFailure,
			ServerAuthFailurePayload{message = "no"},
		)
		assert(innerOK, "expected the inner packet")
		defer delete(inner)
		plaintext := make([]u8, len(inner) + 100)
		defer delete(plaintext)
		copy(plaintext, inner)
		plaintext[len(plaintext) - 1] = last
		sequence, sequenceOK := TransportState_nextSendSequence(&sender)
		assert(sequenceOK, "expected a sequence")
		nonce, tag, ciphertext, sealOK := sealTransportPayload(
			sender.controlSend.key,
			{},
			.Control,
			sequence,
			plaintext,
		)
		assert(sealOK, "expected it to seal")
		defer delete(ciphertext)
		payload, encodeErr := cbor.marshal(
			EncryptedPacket {
				sequence = sequence,
				nonce = nonce,
				tag = tag,
				ciphertext = ciphertext,
			},
		)
		assert(encodeErr == nil, "expected the envelope")
		defer delete(payload)
		opened, openOK := openPacketForSession(
			&receiver,
			Packet{messageType = .EncryptedPacket, payload = payload},
		)
		defer delete(opened.payload)
		assert(
			openOK == (last == 0),
			fmt.tprintf("a last byte of %d: expected %v, got %v", last, last == 0, openOK),
		)
	}
}

// ── Other versions ────────────────────────────────────────────────

// ClientHello as protocol 55 had it. It stays as it is, whatever this version's becomes.
@(private)
TestClientHelloV55 :: struct {
	version:                  u32,
	nickname:                 string,
	clientDeviceKey:          [32]u8,
	clientEphemeralPublicKey: [32]u8,
	clientKemPublicKey:       [1184]u8,
}

// The packet with which a client of protocol 55 starts: the bytes that the code of 6d9641e0 made of
// these values.
@(private)
testClientHelloV55Packet :: proc() -> []u8 {
	hello := TestClientHelloV55 {
		version  = 55,
		nickname = "hayseed",
	}
	for index in 0 ..< 32 {
		hello.clientDeviceKey[index] = u8(0x10 + index)
		hello.clientEphemeralPublicKey[index] = u8(0x40 + index)
	}
	for index in 0 ..< len(hello.clientKemPublicKey) {
		hello.clientKemPublicKey[index] = u8(index)
	}
	packet, ok := buildPacketBytes(.ClientHello, hello)
	assert(ok, "expected protocol 55's hello to encode")
	digest := hashBytes(packet)
	expected := handshakeTestHex(
		"b43bb9413f38776b15b0440fd77d7168f209d61989642a7316cff70ea3fc1e0a",
		32,
	)
	assert(len(packet) == 1369 && digest == expected, "expected the bytes of protocol 55")
	return packet
}

// A server of this version reads the version of an older client's hello, and one of protocol 55
// that of this version's: both get as far as saying that the versions differ.
@(test)
testHelloVersionsAreReadAcrossVersions :: proc(t: ^testing.T) {
	_ = t
	old := testClientHelloV55Packet()
	defer delete(old)
	oldPacket: Packet
	assert(cbor.unmarshal(old, &oldPacket) == nil, "expected the old packet")
	defer delete(oldPacket.payload)
	assert(oldPacket.messageType == .ClientHello, "expected a hello")
	decoded: ClientHello
	assert(
		cbor.unmarshal(oldPacket.payload, &decoded) == nil && decoded.version == 55,
		"expected version 55 to be read",
	)

	ephemeral: ecdh.Private_Key
	defer ecdh.private_key_clear(&ephemeral)
	hello := ClientHello {
		version = protocolVersion,
	}
	hello.clientEphemeralPublicKey = handshakeTestEphemeral(&ephemeral, "old server")
	hello.clientKemPublicKey[1183] = 7
	new, newOK := buildPacketBytes(.ClientHello, hello)
	assert(newOK, "expected this version's hello to encode")
	defer delete(new)
	newPacket: Packet
	assert(cbor.unmarshal(new, &newPacket) == nil, "expected this version's packet")
	defer delete(newPacket.payload)
	// Protocol 55's server decoded the whole hello before it compared the version.
	read: TestClientHelloV55
	assert(
		cbor.unmarshal(newPacket.payload, &read) == nil && read.version == protocolVersion,
		"expected protocol 55 to read this version",
	)
	defer delete(read.nickname)
	assert(read.version != 55, "expected it to be another version")
}
