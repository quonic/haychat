package common

import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// Crypto and end-to-end encryption costs (docs/plan/2026-12-04-post-quantum.md 7.2, #244).
//
// testCryptoBench is skipped unless HAYCHAT_CRYPTO_BENCH=1; run it built for speed, alone:
//
//   HAYCHAT_CRYPTO_BENCH=1 odin test common -o:speed -define:ODIN_TEST_THREADS=1 \
//       -define:ODIN_TEST_NAMES=common.testCryptoBench
//
// It prints one "[crypto-bench]" Markdown table row per CRYPTO_BENCH_ROWS entry: microseconds
// per operation (the mean over its iterations, after a warm-up of a tenth of them) and the
// bytes the operation puts on the wire or reads. docs/e2ee-measurements.md records the output.
//
// The rows are a table so the post-quantum packages add theirs next to today's: a later
// layout adds rows with its own version ("v5" handshake, "v2" bundle or envelope) and the same
// operation names, so before and after print side by side from one run. Every measure procedure
// does the operation the client or the server does, through the same procedures, and checks
// that it succeeded, so a row never times a failure path.
//
// testCryptoSizes (always run, in CI) pins the encoded sizes of today's layouts (7.3): a layout
// change that grows them fails until the numbers here are updated on purpose.

CRYPTO_BENCH_ENV :: "HAYCHAT_CRYPTO_BENCH"
CRYPTO_BENCH_MAX_WRAPS :: ENCRYPTED_ROOM_MEMBERS_MAX
// One direct message history page (HISTORY_PAGE_MAX_MESSAGES).
CRYPTO_BENCH_HISTORY_PAGE :: HISTORY_PAGE_MAX_MESSAGES
// A direct message as people write them: 100 bytes of text.
CRYPTO_BENCH_MESSAGE :: "The quick brown fox jumps over the lazy dog, then checks the encrypted " +
	"history page for fifty notes."
CRYPTO_BENCH_NICKNAME :: "bench-user"

CryptoBenchMeasure :: #type proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow)

// One line of the table. measure runs the operation row.iterations times (after a warm-up) and
// fills usPerOp and bytes.
CryptoBenchRow :: struct {
	group:      string,
	operation:  string,
	version:    string, // the layout: "v5" (transport), "v1" (bundle, envelope)
	wraps:      int, // 0 when wraps do not apply
	iterations: int,
	measure:    CryptoBenchMeasure,
	usPerOp:    f64,
	bytes:      int,
}

// Keys and buffers shared by every row. Account 1 is the sender (or the opener's peer), 2..101
// the recipients; recipients[i] is account i + 1.
CryptoBenchFixture :: struct {
	serverPrivate:   IdentityPrivateKeyBytes,
	serverPublic:    IdentityPublicKeyBytes,
	identityPrivate: [CRYPTO_BENCH_MAX_WRAPS + 1]IdentityPrivateKeyBytes,
	identityPublic:  [CRYPTO_BENCH_MAX_WRAPS + 1]IdentityPublicKeyBytes,
	encryption:      [CRYPTO_BENCH_MAX_WRAPS + 1]EncryptionKeyPair,
	// Envelope recipients: v2 and v3 with each account's ML-KEM key (kem), v1 without.
	recipients:      [CRYPTO_BENCH_MAX_WRAPS + 1]EnvelopeRecipient,
	recipientsV1:    [CRYPTO_BENCH_MAX_WRAPS + 1]EnvelopeRecipient,
	// Each account's ML-KEM-768 key from kemSeeds, as the client keeps it (heap, about 1 MB).
	kem:             []CryptoBenchKEMKey,
	// Version 1 bundles (X25519 only) and, protocol 39, version 2 bundles with each account's
	// ML-KEM-768 key, made from kemSeeds.
	bundlesV1:       [CRYPTO_BENCH_MAX_WRAPS + 1]EncryptionKeyBundle,
	bundles:         [CRYPTO_BENCH_MAX_WRAPS + 1]EncryptionKeyBundle,
	kemSeeds:        [CRYPTO_BENCH_MAX_WRAPS + 1]KEMSeedBytes,
	envelope:        [SEALED_ENVELOPE_MAX_BYTES]u8,
	plaintext:       [SEALED_ENVELOPE_MAX_BYTES]u8,
	// A direct message history page: envelopes between accounts 1 and 2, alternately sent by
	// each, opened by account 2; the v1 page, then the same messages sealed v2 and v3.
	history:         [][SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8,
	historyLength:   [3 * CRYPTO_BENCH_HISTORY_PAGE]int,
	historyAAD:      [CRYPTO_BENCH_HISTORY_PAGE]DirectMessageAADFields,
}

CryptoBenchKEMKey :: struct {
	decapsulation: mlkem.Decapsulation_Key,
	encapsulation: mlkem.Encapsulation_Key,
}

CRYPTO_BENCH_ROWS := [?]CryptoBenchRow {
	// Transport v5 (protocol 38, #245). The v4 rows are gone with v4's code; the baseline's
	// numbers are in docs/e2ee-measurements.md.
	{"handshake", "client half", "v5", 0, 2000, cryptoBenchHandshakeClient, 0, 0},
	{"handshake", "server half", "v5", 0, 2000, cryptoBenchHandshakeServer, 0, 0},
	{"bundle", "sign", "v1", 0, 2000, cryptoBenchBundleSignV1, 0, 0},
	{"bundle", "verify", "v1", 0, 2000, cryptoBenchBundleVerifyV1, 0, 0},
	// Protocol 39 (#246): the bundle with an ML-KEM-768 key. "ML-KEM key from seed" is what a
	// client does once at start (config.json keeps the seed); "pin ML-KEM key" what it does for
	// every fetched bundle it keeps in memory (parse with the modulus check, SHA-256 digest).
	{"bundle", "sign", "v2", 0, 2000, cryptoBenchBundleSign, 0, 0},
	{"bundle", "verify", "v2", 0, 2000, cryptoBenchBundleVerify, 0, 0},
	{"bundle", "ML-KEM key from seed", "v2", 0, 2000, cryptoBenchKEMFromSeed, 0, 0},
	{"bundle", "pin ML-KEM key", "v2", 0, 2000, cryptoBenchKEMPin, 0, 0},
	// Protocol 40 (#247) and 49 (#85): every envelope row in all three layouts. A v2 or v3
	// SenderKey, RoomKeyForward or VoiceKey open reads one core and one wrap (v3 also the wrap's
	// path), which its bytes count (split delivery, PQ2).
	{"envelope DirectMessage", "seal", "v1", 2, 2000, cryptoBenchDirectSeal, 0, 0},
	{"envelope DirectMessage", "seal", "v2", 2, 2000, cryptoBenchDirectSeal, 0, 0},
	{"envelope DirectMessage", "seal", "v3", 2, 2000, cryptoBenchDirectSeal, 0, 0},
	{"envelope DirectMessage", "open", "v1", 2, 2000, cryptoBenchDirectOpen, 0, 0},
	{"envelope DirectMessage", "open", "v2", 2, 2000, cryptoBenchDirectOpen, 0, 0},
	{"envelope DirectMessage", "open", "v3", 2, 2000, cryptoBenchDirectOpen, 0, 0},
	{"envelope DirectMessage", "server check", "v1", 2, 2000, cryptoBenchDirectCheck, 0, 0},
	{"envelope DirectMessage", "server check", "v2", 2, 2000, cryptoBenchDirectCheck, 0, 0},
	{"envelope DirectMessage", "server check", "v3", 2, 2000, cryptoBenchDirectCheck, 0, 0},
	{"envelope SenderKey", "seal", "v1", 2, 1000, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v2", 2, 1000, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v3", 2, 1000, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v1", 10, 500, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v2", 10, 500, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v3", 10, 500, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v1", 50, 200, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v2", 50, 200, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v3", 50, 200, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v1", 100, 100, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v2", 100, 100, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "seal", "v3", 100, 100, cryptoBenchSenderKeySeal, 0, 0},
	{"envelope SenderKey", "open", "v1", 2, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v2", 2, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v3", 2, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v1", 10, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v2", 10, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v3", 10, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v1", 50, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v2", 50, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v3", 50, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v1", 100, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v2", 100, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "open", "v3", 100, 2000, cryptoBenchSenderKeyOpen, 0, 0},
	{"envelope SenderKey", "server check", "v1", 100, 2000, cryptoBenchSenderKeyCheck, 0, 0},
	{"envelope SenderKey", "server check", "v2", 100, 2000, cryptoBenchSenderKeyCheck, 0, 0},
	{"envelope SenderKey", "server check", "v3", 100, 2000, cryptoBenchSenderKeyCheck, 0, 0},
	{"envelope RoomKeyForward", "seal", "v1", 1, 2000, cryptoBenchForwardSeal, 0, 0},
	{"envelope RoomKeyForward", "seal", "v2", 1, 2000, cryptoBenchForwardSeal, 0, 0},
	{"envelope RoomKeyForward", "seal", "v3", 1, 2000, cryptoBenchForwardSeal, 0, 0},
	{"envelope RoomKeyForward", "open", "v1", 1, 2000, cryptoBenchForwardOpen, 0, 0},
	{"envelope RoomKeyForward", "open", "v2", 1, 2000, cryptoBenchForwardOpen, 0, 0},
	{"envelope RoomKeyForward", "open", "v3", 1, 2000, cryptoBenchForwardOpen, 0, 0},
	{"envelope VoiceKey", "seal", "v1", 2, 1000, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v2", 2, 1000, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v3", 2, 1000, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v1", 10, 500, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v2", 10, 500, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v3", 10, 500, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v1", 50, 200, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v2", 50, 200, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v3", 50, 200, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v1", 100, 100, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v2", 100, 100, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "seal", "v3", 100, 100, cryptoBenchVoiceKeySeal, 0, 0},
	{"envelope VoiceKey", "open", "v1", 2, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v2", 2, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v3", 2, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v1", 10, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v2", 10, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v3", 10, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v1", 50, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v2", 50, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v3", 50, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v1", 100, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v2", 100, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "open", "v3", 100, 2000, cryptoBenchVoiceKeyOpen, 0, 0},
	{"envelope VoiceKey", "server check", "v1", 100, 2000, cryptoBenchVoiceKeyCheck, 0, 0},
	{"envelope VoiceKey", "server check", "v2", 100, 2000, cryptoBenchVoiceKeyCheck, 0, 0},
	{"envelope VoiceKey", "server check", "v3", 100, 2000, cryptoBenchVoiceKeyCheck, 0, 0},
	{"history", "open 50 direct messages", "v1", 2, 100, cryptoBenchHistoryOpen, 0, 0},
	{"history", "open 50 direct messages", "v2", 2, 100, cryptoBenchHistoryOpen, 0, 0},
	{"history", "open 50 direct messages", "v3", 2, 100, cryptoBenchHistoryOpen, 0, 0},
}

@(test)
testCryptoBench :: proc(t: ^testing.T) {
	if os.get_env(CRYPTO_BENCH_ENV, context.temp_allocator) != "1" {
		return
	}
	fixture := new(CryptoBenchFixture)
	defer free(fixture)
	cryptoBenchFixtureInit(fixture)
	defer cryptoBenchFixtureDestroy(fixture)

	when ODIN_OPTIMIZATION_MODE != .Speed && ODIN_OPTIMIZATION_MODE != .Aggressive {
		fmt.println("[crypto-bench] warning: not built with -o:speed; numbers are not comparable")
	}
	fmt.println(
		"[crypto-bench] | Group | Operation | Version | Wraps | Iterations | µs/op | Bytes |",
	)
	fmt.println("[crypto-bench] | --- | --- | --- | --- | --- | --- | --- |")
	for &row in CRYPTO_BENCH_ROWS {
		row.measure(fixture, &row)
		wraps := row.wraps > 0 ? fmt.tprintf("%d", row.wraps) : "-"
		fmt.printfln(
			"[crypto-bench] | %s | %s | %s | %s | %d | %.1f | %d |",
			row.group,
			row.operation,
			row.version,
			wraps,
			row.iterations,
			row.usPerOp,
			row.bytes,
		)
	}
}

// Fills every key and the history page. Sealing the page is setup, not measured.
@(private = "file")
cryptoBenchFixtureInit :: proc(fixture: ^CryptoBenchFixture) {
	ok: bool
	fixture.serverPrivate, fixture.serverPublic, ok = generateIdentityKeyPair()
	assert(ok, "expected a server identity key")
	fixture.kem = make([]CryptoBenchKEMKey, CRYPTO_BENCH_MAX_WRAPS + 1)
	for index in 0 ..= CRYPTO_BENCH_MAX_WRAPS {
		fixture.identityPrivate[index], fixture.identityPublic[index], ok =
			generateIdentityKeyPair()
		assert(ok, "expected an identity key")
		fixture.encryption[index], ok = generateEncryptionKeyPair()
		assert(ok, "expected an encryption key")
		fixture.recipientsV1[index] = EnvelopeRecipient {
			userID              = index + 1,
			encryptionPublicKey = fixture.encryption[index].publicKey,
		}
		fixture.bundlesV1[index], ok = signEncryptionKeyBundleV1(
			fixture.identityPrivate[index],
			fixture.encryption[index].publicKey,
			1_764_806_400,
		)
		assert(ok, "expected a signed bundle")
		fixture.kemSeeds[index], ok = generateKEMSeed()
		assert(ok, "expected an ML-KEM seed")
		kem := &fixture.kem[index]
		kemPublic, kemOK := kemKeyPairFromSeed(fixture.kemSeeds[index], &kem.decapsulation)
		assert(kemOK, "expected an ML-KEM key")
		mlkem.encapsulation_key_set_decaps(&kem.encapsulation, &kem.decapsulation)
		fixture.recipients[index] = EnvelopeRecipient {
			userID              = index + 1,
			encryptionPublicKey = fixture.encryption[index].publicKey,
			kemPublicKey        = &kem.encapsulation,
		}
		signErr: EncryptionKeyBundleError
		fixture.bundles[index], signErr = signEncryptionKeyBundle(
			fixture.identityPrivate[index],
			fixture.encryption[index].publicKey,
			kemPublic,
			1_764_806_400,
		)
		assert(signErr == .None, fmt.tprintf("expected a signed v2 bundle, got %v", signErr))
	}
	fixture.history = make(
		[][SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8,
		3 * CRYPTO_BENCH_HISTORY_PAGE,
	)
	for index in 0 ..< CRYPTO_BENCH_HISTORY_PAGE {
		sender := index % 2
		fields := cryptoBenchDirectFields(fixture, sender, 1 - sender, u8(index))
		fixture.historyAAD[index] = fields
		for layout in 1 ..= 3 {
			slot := (layout - 1) * CRYPTO_BENCH_HISTORY_PAGE + index
			fixture.historyLength[slot] = cryptoBenchDirectSealAs(
				fixture,
				layout,
				sender,
				1 - sender,
				fields,
				fixture.history[slot][:],
			)
		}
	}
}

@(private = "file")
cryptoBenchFixtureDestroy :: proc(fixture: ^CryptoBenchFixture) {
	for &kem in fixture.kem {
		mlkem.decapsulation_key_clear(&kem.decapsulation)
		mlkem.encapsulation_key_clear(&kem.encapsulation)
	}
	delete(fixture.kem)
	delete(fixture.history)
}

// The AAD fields of a direct message from account index sender + 1 to recipient + 1.
@(private = "file")
cryptoBenchDirectFields :: proc(
	fixture: ^CryptoBenchFixture,
	sender, recipient: int,
	messageTag: u8,
) -> DirectMessageAADFields {
	fields := DirectMessageAADFields {
		serverIdentityPublicKey    = fixture.serverPublic,
		senderUserID               = sender + 1,
		recipientUserID            = recipient + 1,
		senderIdentityPublicKey    = fixture.identityPublic[sender],
		recipientIdentityPublicKey = fixture.identityPublic[recipient],
	}
	fields.clientMessageID[0] = messageTag + 1
	return fields
}

@(private = "file")
cryptoBenchRoomKeyFields :: proc(fixture: ^CryptoBenchFixture) -> RoomKeyAADFields {
	return RoomKeyAADFields {
		serverIdentityPublicKey = fixture.serverPublic,
		roomID = 7,
		epoch = 3,
		senderUserID = 1,
		chainID = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
	}
}

@(private = "file")
cryptoBenchForwardFields :: proc(fixture: ^CryptoBenchFixture) -> RoomKeyForwardAADFields {
	return RoomKeyForwardAADFields {
		serverIdentityPublicKey = fixture.serverPublic,
		roomID = 7,
		epoch = 3,
		senderUserID = 3,
		chainID = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
		forwarderUserID = 1,
		recipientUserID = 2,
	}
}

@(private = "file")
cryptoBenchVoiceKeyFields :: proc(fixture: ^CryptoBenchFixture) -> VoiceKeyAADFields {
	return VoiceKeyAADFields {
		serverIdentityPublicKey = fixture.serverPublic,
		roomID = 7,
		epoch = 3,
		senderUserID = 1,
		voiceSessionID = {9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2, 3, 4, 5, 6},
		generation = 2,
		createdAtUnix = 1_764_806_400,
	}
}

@(private = "file")
cryptoBenchFinish :: proc(row: ^CryptoBenchRow, elapsed: time.Duration, bytes: int) {
	row.usPerOp = time.duration_microseconds(elapsed) / f64(row.iterations)
	row.bytes = bytes
}

@(private = "file")
cryptoBenchWarmup :: proc(row: ^CryptoBenchRow) -> int {
	return max(1, row.iterations / 10)
}

// ── Transport handshake ───────────────────────────────────────────

// What one handshake cost each side and what each sent.
@(private = "file")
CryptoBenchHandshake :: struct {
	client:      time.Duration,
	server:      time.Duration,
	clientBytes: int, // ClientHello and ClientAuthRequest packets
	serverBytes: int, // ServerHello and ServerAuthChallenge packets
}

// One complete handshake, as client/transport.odin and server/main.odin run it, minus ENet:
// each side's steps are timed apart and added up. Packets are encoded and decoded as on the
// wire, and both sides must derive the same keys.
@(private = "file")
cryptoBenchHandshake :: proc(fixture: ^CryptoBenchFixture) -> (result: CryptoBenchHandshake) {
	clientIdentityPrivate := fixture.identityPrivate[0]
	clientIdentityPublic := fixture.identityPublic[0]

	// Client: fresh ephemeral X25519 and ML-KEM-768 keys per connection, then ClientHello.
	started := time.tick_now()
	clientEphemeral, clientEphemeralPublic, ok := generateKeyExchangeKeyPair()
	assert(ok, "expected a client ephemeral key")
	defer ecdh.private_key_clear(&clientEphemeral)
	clientKem: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&clientKem)
	clientKemPublic, clientKemOK := generateTransportKemKeyPair(&clientKem)
	assert(clientKemOK, "expected a client ML-KEM key")
	clientHello := ClientHello {
		version                  = protocolVersion,
		nickname                 = CRYPTO_BENCH_NICKNAME,
		clientDeviceKey          = DevicePublicKeyBytes(clientIdentityPublic),
		clientEphemeralPublicKey = clientEphemeralPublic,
		clientKemPublicKey       = clientKemPublic,
	}
	helloBytes, helloOK := buildPacketBytes(.ClientHello, clientHello)
	assert(helloOK, "expected a ClientHello packet")
	defer delete(helloBytes)
	result.client += time.tick_since(started)
	result.clientBytes += len(helloBytes)

	// Server: decode the hello, make the session and its ephemeral key, encapsulate to the
	// client's ML-KEM key, sign ServerHello.
	started = time.tick_now()
	helloPacket: Packet
	assert(cbor.unmarshal(helloBytes, &helloPacket) == nil, "expected the hello packet to decode")
	received: ClientHello
	assert(cbor.unmarshal(helloPacket.payload, &received) == nil, "expected ClientHello to decode")
	delete(helloPacket.payload)
	defer delete(received.nickname)
	sessionID, sessionOK := generateSessionID()
	challenge, challengeOK := generateAuthChallenge()
	serverEphemeral, serverEphemeralPublic, serverEphemeralOK := generateKeyExchangeKeyPair()
	assert(sessionOK && challengeOK && serverEphemeralOK, "expected the server's session values")
	defer ecdh.private_key_clear(&serverEphemeral)
	serverKemCiphertext, serverKemSecret, encapsulateOK := transportKemEncapsulate(
		received.clientKemPublicKey,
	)
	assert(encapsulateOK, "expected the server to encapsulate")
	serverProof := buildServerHelloProof(
		sessionID,
		received.nickname,
		received.clientDeviceKey,
		received.clientEphemeralPublicKey,
		received.clientKemPublicKey,
		fixture.serverPublic,
		serverEphemeralPublic,
		serverKemCiphertext,
	)
	serverHello, signOK := signServerHello(fixture.serverPrivate, serverProof)
	assert(signOK, "expected a signed ServerHello")
	serverHelloBytes, serverHelloOK := buildPacketBytes(.ServerHello, serverHello)
	challengeBytes, challengeBytesOK := buildPacketBytes(
		.ServerAuthChallenge,
		ServerAuthChallengePayload{sessionID = sessionID, challenge = challenge},
	)
	assert(serverHelloOK && challengeBytesOK, "expected the server's packets")
	defer delete(serverHelloBytes)
	defer delete(challengeBytes)
	result.server += time.tick_since(started)
	result.serverBytes += len(serverHelloBytes) + len(challengeBytes)

	// Client: verify ServerHello, answer the challenge, derive the keys.
	started = time.tick_now()
	serverPacket: Packet
	assert(cbor.unmarshal(serverHelloBytes, &serverPacket) == nil, "expected ServerHello's packet")
	clientSeen: ServerHello
	assert(cbor.unmarshal(serverPacket.payload, &clientSeen) == nil, "expected ServerHello")
	delete(serverPacket.payload)
	assert(verifyServerHello(clientSeen, clientHello), "expected ServerHello to verify")
	challengePacket: Packet
	assert(cbor.unmarshal(challengeBytes, &challengePacket) == nil, "expected the challenge packet")
	challengeSeen: ServerAuthChallengePayload
	assert(
		cbor.unmarshal(challengePacket.payload, &challengeSeen) == nil,
		"expected the challenge to decode",
	)
	delete(challengePacket.payload)
	clientProof := buildClientAuthProof(
		challengeSeen.sessionID,
		challengeSeen.challenge,
		clientHello.nickname,
		clientHello.clientDeviceKey,
		clientEphemeralPublic,
		clientKemPublic,
		clientSeen.serverIdentityPublicKey,
		clientSeen.serverEphemeralPublicKey,
		clientSeen.serverKemCiphertext,
		ClientSignInClaims{accountKey = clientIdentityPublic},
	)
	authRequest, authOK := signClientAuthRequest(clientIdentityPrivate, clientProof)
	assert(authOK, "expected a signed auth request")
	clientSecret, clientSecretOK := deriveSharedSecret(
		&clientEphemeral,
		clientSeen.serverEphemeralPublicKey,
	)
	assert(clientSecretOK, "expected the client's shared secret")
	clientKemSecret, clientKemSecretOK := transportKemDecapsulate(
		&clientKem,
		clientSeen.serverKemCiphertext,
	)
	assert(clientKemSecretOK, "expected the client to decapsulate")
	clientTranscript, clientTranscriptOK := deriveHandshakeTranscriptHash(
		buildServerHelloProof(
			challengeSeen.sessionID,
			clientHello.nickname,
			clientHello.clientDeviceKey,
			clientEphemeralPublic,
			clientKemPublic,
			clientSeen.serverIdentityPublicKey,
			clientSeen.serverEphemeralPublicKey,
			clientSeen.serverKemCiphertext,
		),
		clientProof,
	)
	assert(clientTranscriptOK, "expected the client's transcript hash")
	clientKeys := deriveDirectionalTransportKeys(
		.Client,
		challengeSeen.sessionID,
		clientKemSecret,
		clientSecret,
		clientTranscript,
	)
	defer DirectionalTransportKeys_wipe(&clientKeys)
	authBytes, authBytesOK := buildPacketBytes(.ClientAuthRequest, authRequest)
	assert(authBytesOK, "expected the auth request packet")
	defer delete(authBytes)
	result.client += time.tick_since(started)
	result.clientBytes += len(authBytes)

	// Server: verify the auth request, derive the keys, activate the transport.
	started = time.tick_now()
	authPacket: Packet
	assert(cbor.unmarshal(authBytes, &authPacket) == nil, "expected the auth request packet")
	authSeen: ClientAuthRequestPayload
	assert(cbor.unmarshal(authPacket.payload, &authSeen) == nil, "expected the auth request")
	delete(authPacket.payload)
	serverClientProof := buildClientAuthProof(
		sessionID,
		challenge,
		received.nickname,
		received.clientDeviceKey,
		received.clientEphemeralPublicKey,
		received.clientKemPublicKey,
		fixture.serverPublic,
		serverEphemeralPublic,
		serverKemCiphertext,
		authSeen.claims,
	)
	assert(
		verifyClientAuthRequestSignature(
			received.clientDeviceKey,
			serverClientProof,
			authSeen,
		),
		"expected the auth request to verify",
	)
	serverSecret, serverSecretOK := deriveSharedSecret(
		&serverEphemeral,
		received.clientEphemeralPublicKey,
	)
	assert(serverSecretOK, "expected the server's shared secret")
	serverTranscript, serverTranscriptOK := deriveHandshakeTranscriptHash(
		serverProof,
		serverClientProof,
	)
	assert(serverTranscriptOK, "expected the server's transcript hash")
	serverKeys := deriveDirectionalTransportKeys(
		.Server,
		sessionID,
		serverKemSecret,
		serverSecret,
		serverTranscript,
	)
	transport := TransportState_init(.Server)
	TransportState_activate(&transport, sessionID, serverKeys, .Trusted)
	TransportState_deinit(&transport)
	result.server += time.tick_since(started)

	assert(
		serverKeys.receiveKey == clientKeys.sendKey && serverKeys.sendKey == clientKeys.receiveKey,
		"expected both sides of the handshake to derive the same keys",
	)
	DirectionalTransportKeys_wipe(&serverKeys)
	return result
}

@(private = "file")
cryptoBenchHandshakeRun :: proc(
	fixture: ^CryptoBenchFixture,
	row: ^CryptoBenchRow,
	clientSide: bool,
) {
	for _ in 0 ..< cryptoBenchWarmup(row) {
		_ = cryptoBenchHandshake(fixture)
	}
	elapsed: time.Duration
	last: CryptoBenchHandshake
	for _ in 0 ..< row.iterations {
		last = cryptoBenchHandshake(fixture)
		elapsed += clientSide ? last.client : last.server
	}
	cryptoBenchFinish(row, elapsed, clientSide ? last.clientBytes : last.serverBytes)
}

@(private = "file")
cryptoBenchHandshakeClient :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	cryptoBenchHandshakeRun(fixture, row, true)
}

@(private = "file")
cryptoBenchHandshakeServer :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	cryptoBenchHandshakeRun(fixture, row, false)
}

// ── Encryption key bundle ─────────────────────────────────────────

// Signing happens once per profile key; bytes are ClientPublishEncryptionKey's payload (for
// v1 the protocol 38 payload, without the ML-KEM fields).
@(private = "file")
CryptoBenchPublishV1 :: struct {
	encryptionPublicKey: EncryptionPublicKeyBytes,
	createdAt:           u64,
	signature:           SignatureBytes,
}

@(private = "file")
CryptoBenchUserKeyBundleV1 :: struct {
	userId:              int,
	identityPublicKey:   IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	createdAt:           u64,
	signature:           SignatureBytes,
}

@(private = "file")
cryptoBenchBundleSignV1 :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	bundle: EncryptionKeyBundle
	ok: bool
	for _ in 0 ..< cryptoBenchWarmup(row) {
		bundle, ok = signEncryptionKeyBundleV1(
			fixture.identityPrivate[0],
			fixture.encryption[0].publicKey,
			1_764_806_400,
		)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		bundle, ok = signEncryptionKeyBundleV1(
			fixture.identityPrivate[0],
			fixture.encryption[0].publicKey,
			1_764_806_400,
		)
		assert(ok, "expected a signed bundle")
	}
	elapsed := time.tick_since(started)
	payload, payloadOK := marshalCborValue(
		CryptoBenchPublishV1 {
			encryptionPublicKey = bundle.encryptionPublicKey,
			createdAt = bundle.createdAt,
			signature = bundle.signature,
		},
	)
	assert(payloadOK, "expected the publish payload to encode")
	defer delete(payload)
	cryptoBenchFinish(row, elapsed, len(payload))
}

// What a client did for every fetched bundle and the server for every published one before
// protocol 39; bytes are one UserKeyBundle as ServerUserKeys carried it.
@(private = "file")
cryptoBenchBundleVerifyV1 :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	for index in 0 ..< cryptoBenchWarmup(row) {
		_ = verifyEncryptionKeyBundleV1(fixture.bundlesV1[index % len(fixture.bundlesV1)])
	}
	started := time.tick_now()
	for index in 0 ..< row.iterations {
		ok := verifyEncryptionKeyBundleV1(fixture.bundlesV1[index % len(fixture.bundlesV1)])
		assert(ok, "expected the bundle to verify")
	}
	elapsed := time.tick_since(started)
	bundle := fixture.bundlesV1[1]
	encoded, encodedOK := marshalCborValue(
		CryptoBenchUserKeyBundleV1 {
			userId = 2,
			identityPublicKey = bundle.identityPublicKey,
			encryptionPublicKey = bundle.encryptionPublicKey,
			createdAt = bundle.createdAt,
			signature = bundle.signature,
		},
	)
	assert(encodedOK, "expected the bundle to encode")
	defer delete(encoded)
	cryptoBenchFinish(row, elapsed, len(encoded))
}

// The publish payload of a version 2 bundle.
@(private = "file")
cryptoBenchPublishPayload :: proc(
	bundle: EncryptionKeyBundle,
) -> ClientPublishEncryptionKeyPayload {
	return ClientPublishEncryptionKeyPayload {
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signature,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
	}
}

// A version 2 bundle as ServerUserKeys carries it.
@(private = "file")
cryptoBenchUserKeyBundle :: proc(bundle: EncryptionKeyBundle, userID: int) -> UserKeyBundle {
	return UserKeyBundle {
		userId = userID,
		identityPublicKey = bundle.identityPublicKey,
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signature,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
	}
}

// Version 2: the ML-KEM key's encoding check and the longer signed bytes on top of v1.
@(private = "file")
cryptoBenchBundleSign :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	bundle: EncryptionKeyBundle
	err: EncryptionKeyBundleError
	kemPublic := fixture.bundles[0].kemPublicKey
	for _ in 0 ..< cryptoBenchWarmup(row) {
		bundle, err = signEncryptionKeyBundle(
			fixture.identityPrivate[0],
			fixture.encryption[0].publicKey,
			kemPublic,
			1_764_806_400,
		)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		bundle, err = signEncryptionKeyBundle(
			fixture.identityPrivate[0],
			fixture.encryption[0].publicKey,
			kemPublic,
			1_764_806_400,
		)
		assert(err == .None, "expected a signed bundle")
	}
	elapsed := time.tick_since(started)
	payload, payloadOK := marshalCborValue(cryptoBenchPublishPayload(bundle))
	assert(payloadOK, "expected the publish payload to encode")
	defer delete(payload)
	cryptoBenchFinish(row, elapsed, len(payload))
}

@(private = "file")
cryptoBenchBundleVerify :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	for index in 0 ..< cryptoBenchWarmup(row) {
		_ = verifyEncryptionKeyBundle(fixture.bundles[index % len(fixture.bundles)])
	}
	started := time.tick_now()
	for index in 0 ..< row.iterations {
		ok := verifyEncryptionKeyBundle(fixture.bundles[index % len(fixture.bundles)])
		assert(ok, "expected the bundle to verify")
	}
	elapsed := time.tick_since(started)
	encoded, encodedOK := marshalCborValue(cryptoBenchUserKeyBundle(fixture.bundles[1], 2))
	assert(encodedOK, "expected the bundle to encode")
	defer delete(encoded)
	cryptoBenchFinish(row, elapsed, len(encoded))
}

// A profile's ML-KEM decapsulation key from config.json's 64-byte seed; bytes are the seed.
@(private = "file")
cryptoBenchKEMFromSeed :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	decapsulationKey: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&decapsulationKey)
	for index in 0 ..< cryptoBenchWarmup(row) {
		_, _ = kemKeyPairFromSeed(fixture.kemSeeds[index % len(fixture.kemSeeds)],
			&decapsulationKey)
	}
	started := time.tick_now()
	for index in 0 ..< row.iterations {
		_, ok := kemKeyPairFromSeed(fixture.kemSeeds[index % len(fixture.kemSeeds)],
			&decapsulationKey)
		assert(ok, "expected an ML-KEM key from its seed")
	}
	cryptoBenchFinish(row, time.tick_since(started), KEM_SEED_SIZE)
}

// A pinned peer's ML-KEM key kept in memory: parsed once (with its modulus check) and checked
// against the pinned digest. Bytes are the key.
@(private = "file")
cryptoBenchKEMPin :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	parsed: mlkem.Encapsulation_Key
	for index in 0 ..< cryptoBenchWarmup(row) {
		bundle := &fixture.bundles[index % len(fixture.bundles)]
		_ = kemPublicKeyParse(bundle.kemAlgorithm, bundle.kemPublicKey, &parsed)
		_ = kemPublicKeyDigest(bundle.kemPublicKey)
	}
	started := time.tick_now()
	for index in 0 ..< row.iterations {
		bundle := &fixture.bundles[index % len(fixture.bundles)]
		ok := kemPublicKeyParse(bundle.kemAlgorithm, bundle.kemPublicKey, &parsed)
		digest := kemPublicKeyDigest(bundle.kemPublicKey)
		assert(ok && digest != {}, "expected the ML-KEM key to parse")
	}
	cryptoBenchFinish(row, time.tick_since(started), KEM_PUBLIC_KEY_SIZE)
}

// ── Envelopes ─────────────────────────────────────────────────────
//
// Every envelope row runs in all three layouts. "v1" and "v2" seal through sealEnvelope and
// sealEnvelopeV2 directly (no client seals them since protocol 40 and 49, but openEnvelope opens
// them forever); "v3" through the procedures the client calls. A v2 or v3 SenderKey or VoiceKey
// open is what a room member downloads and opens: the core and its own wrap, in v3 with its path
// (split delivery, PQ2), and its bytes are that download; a v1 open reads the whole envelope.

@(private = "file")
cryptoBenchLayout :: proc(row: ^CryptoBenchRow) -> int {
	switch row.version {
	case "v1":
		return 1
	case "v2":
		return 2
	case "v3":
		return 3
	}
	panic("expected an envelope row of version v1, v2 or v3")
}

// An envelope of version 1 or 2, signed by account 1, for the accounts first + 1 ..= last.
@(private = "file")
cryptoBenchSealOlder :: proc(
	fixture: ^CryptoBenchFixture,
	layout: int,
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	first, last: int,
) -> int {
	n: int
	err: E2EEError
	signer := fixture.identityPrivate[0]
	if layout == 1 {
		recipients := fixture.recipientsV1[first:last]
		n, err = sealEnvelope(kind, aad, plaintext, recipients, signer, fixture.envelope[:])
	} else {
		recipients := fixture.recipients[first:last]
		n, err = sealEnvelopeV2(kind, aad, plaintext, recipients, signer, fixture.envelope[:])
	}
	assert(err == .None, fmt.tprintf("expected a v%d %v envelope, got %v", layout, kind, err))
	return n
}

// A direct message envelope of the given version from sender + 1 to recipient + 1 into dst.
@(private = "file")
cryptoBenchDirectSealAs :: proc(
	fixture: ^CryptoBenchFixture,
	layout: int,
	sender, recipient: int,
	fields: DirectMessageAADFields,
	dst: []u8,
) -> int {
	n: int
	err: E2EEError
	if layout == 3 {
		n, err = sealDirectMessage(
			fields,
			CRYPTO_BENCH_MESSAGE,
			{
				{
					fields.senderUserID,
					fixture.encryption[sender].publicKey,
					&fixture.kem[sender].encapsulation,
				},
				{
					fields.recipientUserID,
					fixture.encryption[recipient].publicKey,
					&fixture.kem[recipient].encapsulation,
				},
			},
			fixture.identityPrivate[sender],
			dst,
		)
		assert(err == .None, fmt.tprintf("expected a direct message envelope, got %v", err))
		return n
	}
	buffer: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, ok := encodeSealedMessagePlaintext(CRYPTO_BENCH_MESSAGE, nil, buffer[:])
	assert(ok, "expected the message plaintext to encode")
	plaintext := buffer[:length]
	aad := makeDirectMessageAAD(fields)
	signer := fixture.identityPrivate[sender]
	if layout == 1 {
		recipients := [2]EnvelopeRecipient {
			fixture.recipientsV1[sender],
			fixture.recipientsV1[recipient],
		}
		n, err = sealEnvelope(.DirectMessage, aad[:], plaintext, recipients[:], signer, dst)
	} else {
		recipients := [2]EnvelopeRecipient {
			fixture.recipients[sender],
			fixture.recipients[recipient],
		}
		n, err = sealEnvelopeV2(.DirectMessage, aad[:], plaintext, recipients[:], signer, dst)
	}
	assert(err == .None, fmt.tprintf("expected a v%d direct message, got %v", layout, err))
	return n
}

@(private = "file")
cryptoBenchDirectSealOnce :: proc(fixture: ^CryptoBenchFixture, layout: int) -> int {
	fields := cryptoBenchDirectFields(fixture, 0, 1, 0)
	return cryptoBenchDirectSealAs(fixture, layout, 0, 1, fields, fixture.envelope[:])
}

@(private = "file")
cryptoBenchDirectSeal :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := 0
	for _ in 0 ..< cryptoBenchWarmup(row) {
		n = cryptoBenchDirectSealOnce(fixture, layout)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		n = cryptoBenchDirectSealOnce(fixture, layout)
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

// The recipient opens it (the second wrap) and decodes the plaintext, as a live message. Direct
// messages are stored and delivered whole in every layout.
@(private = "file")
cryptoBenchDirectOpen :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	n := cryptoBenchDirectSealOnce(fixture, cryptoBenchLayout(row))
	fields := cryptoBenchDirectFields(fixture, 0, 1, 0)
	for _ in 0 ..< cryptoBenchWarmup(row) {
		opened, err := openDirectMessage(
			fixture.envelope[:n],
			fields,
			2,
			fixture.encryption[1],
			ownKEMKey = &fixture.kem[1].decapsulation,
		)
		assert(err == .None, fmt.tprintf("expected the direct message to open, got %v", err))
		SealedDirectMessagePlaintext_deinit(&opened)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		opened, err := openDirectMessage(
			fixture.envelope[:n],
			fields,
			2,
			fixture.encryption[1],
			ownKEMKey = &fixture.kem[1].decapsulation,
		)
		assert(err == .None, fmt.tprintf("expected the direct message to open, got %v", err))
		SealedDirectMessagePlaintext_deinit(&opened)
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

// The server's check of a ClientSealedDirectMessage (structure, signature, wraps; v2 also the
// directory's digests, v3 the tree's root).
@(private = "file")
cryptoBenchDirectCheck :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	n := cryptoBenchDirectSealOnce(fixture, cryptoBenchLayout(row))
	fields := cryptoBenchDirectFields(fixture, 0, 1, 0)
	for _ in 0 ..< cryptoBenchWarmup(row) {
		_ = verifyDirectMessageEnvelope(fixture.envelope[:n], fields)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		err := verifyDirectMessageEnvelope(fixture.envelope[:n], fields)
		assert(err == .None, fmt.tprintf("expected the server's check to pass, got %v", err))
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

// A SenderKey envelope to `wraps` members, the sender (account 1) first as the client seals
// them (every member of the epoch, itself included).
@(private = "file")
cryptoBenchSenderKeySealOnce :: proc(fixture: ^CryptoBenchFixture, wraps: int, layout: int) -> int {
	chainKey: ChainKey
	chainKey[0] = 1
	fields := cryptoBenchRoomKeyFields(fixture)
	if layout != 3 {
		plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
		_, err := encodeSenderKeyDistribution(
			SenderKeyDistribution {
				roomID = fields.roomID,
				epoch = fields.epoch,
				chainID = fields.chainID,
				startIndex = 0,
				chainKey = chainKey,
			},
			plaintext[:],
		)
		assert(err == .None, "expected the distribution to encode")
		aad := makeRoomKeyAAD(fields)
		return cryptoBenchSealOlder(
			fixture,
			layout,
			.SenderKey,
			aad[:],
			plaintext[:],
			0,
			wraps,
		)
	}
	n, err := sealSenderKeyDistribution(
		fields,
		0,
		chainKey,
		fixture.recipients[:wraps],
		fixture.identityPrivate[0],
		fixture.envelope[:],
	)
	assert(err == .None, fmt.tprintf("expected a SenderKey envelope, got %v", err))
	return n
}

@(private = "file")
cryptoBenchSenderKeySeal :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := 0
	for _ in 0 ..< cryptoBenchWarmup(row) {
		n = cryptoBenchSenderKeySealOnce(fixture, row.wraps, layout)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		n = cryptoBenchSenderKeySealOnce(fixture, row.wraps, layout)
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

// What account index + 1 downloads of the envelope in fixture.envelope[:n]: v1 the whole
// envelope, v2 the core and its own wrap, v3 also the wrap's path, as the server splits them
// (PQ2). The path is allocated with the temporary allocator.
@(private = "file")
cryptoBenchRecipientView :: proc(
	fixture: ^CryptoBenchFixture,
	n: int,
	index: int,
	layout: int,
) -> (
	data: []u8,
	own: EnvelopeRecipientWrap,
) {
	switch layout {
	case 1:
		return fixture.envelope[:n], {}
	case 2:
		envelope, wraps, err := checkEnvelopeV2Structure(fixture.envelope[:n])
		assert(err == .None, fmt.tprintf("expected a v2 envelope, got %v", err))
		position, found := SealedEnvelope_recipientIndex(envelope, index + 1)
		assert(found, "expected a wrap for the recipient")
		return envelope.core, {wrap = envelopeV2Wrap(wraps, position)}
	}
	envelope, err := checkEnvelopeV3Structure(fixture.envelope[:n])
	assert(err == .None, fmt.tprintf("expected a v3 envelope, got %v", err))
	leaves := make([]u8, envelope.wrapCount * ENVELOPE_TREE_HASH_SIZE, context.temp_allocator)
	envelopeV3LeafHashes(envelope.wraps, leaves)
	tree := new(EnvelopeTree, context.temp_allocator)
	assert(EnvelopeTree_build(tree, leaves), "expected a tree over the wraps")
	path := new([ENVELOPE_V3_PATH_MAX_BYTES]u8, context.temp_allocator)
	for position in 0 ..< envelope.wrapCount {
		wrap := envelopeV3Wrap(envelope.wraps, position)
		if envelopeV3WrapUserID(wrap) == index + 1 {
			return envelope.core, {wrap, position, EnvelopeTree_path(tree, position, path)}
		}
	}
	panic("expected a wrap for the recipient")
}

// Opened by the last recipient, whose wrap is found last.
@(private = "file")
cryptoBenchSenderKeyOpen :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := cryptoBenchSenderKeySealOnce(fixture, row.wraps, layout)
	last := row.wraps - 1
	fields := cryptoBenchRoomKeyFields(fixture)
	data, own := cryptoBenchRecipientView(fixture, n, last, layout)
	for _ in 0 ..< cryptoBenchWarmup(row) {
		_, _ = openSenderKeyDistribution(
			data,
			fields,
			fixture.identityPublic[0],
			last + 1,
			fixture.encryption[last],
			own,
			&fixture.kem[last].decapsulation,
		)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		_, err := openSenderKeyDistribution(
			data,
			fields,
			fixture.identityPublic[0],
			last + 1,
			fixture.encryption[last],
			own,
			&fixture.kem[last].decapsulation,
		)
		assert(err == .None, fmt.tprintf("expected the SenderKey envelope to open, got %v", err))
	}
	cryptoBenchFinish(row, time.tick_since(started), len(data) + len(own.wrap) + len(own.path))
}

// The server's check of a ClientRoomKeyEnvelope: structure (v2: every wrap against the
// directory, v3: the root over all wraps) and the signature.
@(private = "file")
cryptoBenchSenderKeyCheck :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := cryptoBenchSenderKeySealOnce(fixture, row.wraps, layout)
	aad := makeRoomKeyAAD(cryptoBenchRoomKeyFields(fixture))
	for _ in 0 ..< cryptoBenchWarmup(row) {
		envelope, _ := cryptoBenchServerDecode(fixture.envelope[:n], layout)
		_ = verifySealedEnvelopeSignature(envelope, aad[:], fixture.identityPublic[0])
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		envelope, err := cryptoBenchServerDecode(fixture.envelope[:n], layout)
		assert(err == .None, fmt.tprintf("expected the envelope to decode, got %v", err))
		err = verifySealedEnvelopeSignature(envelope, aad[:], fixture.identityPublic[0])
		assert(err == .None, fmt.tprintf("expected the signature to verify, got %v", err))
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

// How the server decodes an uploaded envelope: v2 and v3 through the structure check.
@(private = "file")
cryptoBenchServerDecode :: proc(data: []u8, layout: int) -> (SealedEnvelope, E2EEError) {
	switch layout {
	case 1:
		return decodeSealedEnvelope(data)
	case 2:
		envelope, _, err := checkEnvelopeV2Structure(data)
		return envelope, err
	}
	return checkEnvelopeV3Structure(data)
}

@(private = "file")
cryptoBenchForwardSealOnce :: proc(fixture: ^CryptoBenchFixture, layout: int) -> int {
	chainKey: ChainKey
	chainKey[0] = 2
	fields := cryptoBenchForwardFields(fixture)
	if layout != 3 {
		plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
		_, err := encodeSenderKeyDistribution(
			SenderKeyDistribution {
				roomID = fields.roomID,
				epoch = fields.epoch,
				chainID = fields.chainID,
				startIndex = 5,
				chainKey = chainKey,
			},
			plaintext[:],
		)
		assert(err == .None, "expected the distribution to encode")
		aad := makeRoomKeyForwardAAD(fields)
		return cryptoBenchSealOlder(
			fixture,
			layout,
			.RoomKeyForward,
			aad[:],
			plaintext[:],
			1,
			2,
		)
	}
	recipients := [1]EnvelopeRecipient {
		{
			fields.recipientUserID,
			fixture.encryption[1].publicKey,
			&fixture.kem[1].encapsulation,
		},
	}
	n, err := sealRoomKeyForward(
		fields,
		5,
		chainKey,
		recipients[:],
		fixture.identityPrivate[0],
		fixture.envelope[:],
	)
	assert(err == .None, fmt.tprintf("expected a RoomKeyForward envelope, got %v", err))
	return n
}

@(private = "file")
cryptoBenchForwardSeal :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := 0
	for _ in 0 ..< cryptoBenchWarmup(row) {
		n = cryptoBenchForwardSealOnce(fixture, layout)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		n = cryptoBenchForwardSealOnce(fixture, layout)
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

@(private = "file")
cryptoBenchForwardOpen :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := cryptoBenchForwardSealOnce(fixture, layout)
	fields := cryptoBenchForwardFields(fixture)
	data, own := cryptoBenchRecipientView(fixture, n, 1, layout)
	for _ in 0 ..< cryptoBenchWarmup(row) {
		_, _ = openRoomKeyForward(
			data,
			fields,
			fixture.identityPublic[0],
			fixture.encryption[1],
			own,
			&fixture.kem[1].decapsulation,
		)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		_, err := openRoomKeyForward(
			data,
			fields,
			fixture.identityPublic[0],
			fixture.encryption[1],
			own,
			&fixture.kem[1].decapsulation,
		)
		assert(err == .None, fmt.tprintf("expected the forward to open, got %v", err))
	}
	cryptoBenchFinish(row, time.tick_since(started), len(data) + len(own.wrap) + len(own.path))
}

// A VoiceKey envelope from account 1 to `wraps` other members (accounts 2..).
@(private = "file")
cryptoBenchVoiceKeySealOnce :: proc(fixture: ^CryptoBenchFixture, wraps: int, layout: int) -> int {
	voiceKey: VoiceKey
	voiceKey[0] = 3
	fields := cryptoBenchVoiceKeyFields(fixture)
	if layout != 3 {
		plaintext := encodeVoiceKeyPlaintext(fields, voiceKey)
		aad := makeVoiceKeyAAD(fields)
		return cryptoBenchSealOlder(
			fixture,
			layout,
			.VoiceKey,
			aad[:],
			plaintext[:],
			1,
			wraps + 1,
		)
	}
	n, err := sealVoiceKey(
		fields,
		voiceKey,
		fixture.recipients[1:wraps + 1],
		fixture.identityPrivate[0],
		fixture.envelope[:],
	)
	assert(err == .None, fmt.tprintf("expected a VoiceKey envelope, got %v", err))
	return n
}

@(private = "file")
cryptoBenchVoiceKeySeal :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := 0
	for _ in 0 ..< cryptoBenchWarmup(row) {
		n = cryptoBenchVoiceKeySealOnce(fixture, row.wraps, layout)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		n = cryptoBenchVoiceKeySealOnce(fixture, row.wraps, layout)
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

@(private = "file")
cryptoBenchVoiceKeyOpen :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := cryptoBenchVoiceKeySealOnce(fixture, row.wraps, layout)
	last := row.wraps
	data, own := cryptoBenchRecipientView(fixture, n, last, layout)
	for _ in 0 ..< cryptoBenchWarmup(row) {
		cryptoBenchVoiceKeyOpenOnce(fixture, data, own, last, layout)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		cryptoBenchVoiceKeyOpenOnce(fixture, data, own, last, layout)
	}
	cryptoBenchFinish(row, time.tick_since(started), len(data) + len(own.wrap) + len(own.path))
}

// openVoiceKey takes only version 3, so the rows of the older ones open the envelope alone.
@(private = "file")
cryptoBenchVoiceKeyOpenOnce :: proc(
	fixture: ^CryptoBenchFixture,
	data: []u8,
	own: EnvelopeRecipientWrap,
	recipient, layout: int,
) {
	fields := cryptoBenchVoiceKeyFields(fixture)
	err: E2EEError
	if layout == 3 {
		_, err = openVoiceKey(
			data,
			fields,
			fixture.identityPublic[0],
			recipient + 1,
			fixture.encryption[recipient],
			own,
			&fixture.kem[recipient].decapsulation,
		)
	} else {
		aad := makeVoiceKeyAAD(fields)
		buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
		_, err = openEnvelope(
			data,
			.VoiceKey,
			aad[:],
			fixture.identityPublic[0],
			recipient + 1,
			fixture.encryption[recipient],
			buffer[:],
			own,
			&fixture.kem[recipient].decapsulation,
		)
	}
	assert(err == .None, fmt.tprintf("expected the voice key to open, got %v", err))
}

// The router's check of a ClientVoiceKey before it keeps and fans it out.
@(private = "file")
cryptoBenchVoiceKeyCheck :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	n := cryptoBenchVoiceKeySealOnce(fixture, row.wraps, layout)
	fields := cryptoBenchVoiceKeyFields(fixture)
	for _ in 0 ..< cryptoBenchWarmup(row) {
		envelope, _ := cryptoBenchServerDecode(fixture.envelope[:n], layout)
		_ = verifyVoiceKeyEnvelope(envelope, fields, fixture.identityPublic[0])
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		envelope, err := cryptoBenchServerDecode(fixture.envelope[:n], layout)
		assert(err == .None, fmt.tprintf("expected the envelope to decode, got %v", err))
		err = verifyVoiceKeyEnvelope(envelope, fields, fixture.identityPublic[0])
		assert(err == .None, fmt.tprintf("expected the router's check to pass, got %v", err))
	}
	cryptoBenchFinish(row, time.tick_since(started), n)
}

// ── Direct message history ────────────────────────────────────────

// Opening one history page of 50 envelopes as account 2 (half sent by it, half to it);
// µs per page, bytes for the page's envelopes. history holds the v1, v2 and v3 pages.
@(private = "file")
cryptoBenchHistoryOpenPage :: proc(fixture: ^CryptoBenchFixture, layout: int) -> int {
	bytes := 0
	base := (layout - 1) * CRYPTO_BENCH_HISTORY_PAGE
	for index in 0 ..< CRYPTO_BENCH_HISTORY_PAGE {
		length := fixture.historyLength[base + index]
		opened, err := openDirectMessage(
			fixture.history[base + index][:length],
			fixture.historyAAD[index],
			2,
			fixture.encryption[1],
			ownKEMKey = &fixture.kem[1].decapsulation,
		)
		assert(err == .None, fmt.tprintf("expected history message %d to open, got %v", index, err))
		SealedDirectMessagePlaintext_deinit(&opened)
		bytes += length
	}
	return bytes
}

@(private = "file")
cryptoBenchHistoryOpen :: proc(fixture: ^CryptoBenchFixture, row: ^CryptoBenchRow) {
	layout := cryptoBenchLayout(row)
	bytes := 0
	for _ in 0 ..< cryptoBenchWarmup(row) {
		bytes = cryptoBenchHistoryOpenPage(fixture, layout)
	}
	started := time.tick_now()
	for _ in 0 ..< row.iterations {
		bytes = cryptoBenchHistoryOpenPage(fixture, layout)
	}
	cryptoBenchFinish(row, time.tick_since(started), bytes)
}

// ── Encoded sizes (7.3, in CI) ────────────────────────────────────

// Protocol 39: the bundle v2 payloads (v1: 146 and 206 bytes).
CRYPTO_SIZE_PUBLISH_V2 :: 1455
CRYPTO_SIZE_USER_KEY_BUNDLE_V2 :: 1549

// One pinned size: what was measured and what this layout must produce.
@(private = "file")
CryptoSizeCheck :: struct {
	name:     string,
	actual:   int,
	expected: int,
}

// Every size is fixed by the layouts: CBOR maps with fixed field names around fixed-size byte
// strings, a 10-byte nickname, protocolVersion below 256 and a first sequence number of 0. Keys
// are random; their values never change a size.
@(test)
testCryptoSizes :: proc(t: ^testing.T) {
	fixture := new(CryptoBenchFixture)
	defer free(fixture)
	cryptoBenchFixtureInit(fixture)
	defer cryptoBenchFixtureDestroy(fixture)
	checks := make([dynamic]CryptoSizeCheck, context.temp_allocator)

	// Handshake (transport v5, protocol 38). v4's ClientHello was 173 bytes and its ServerHello
	// 256: v5 adds the ML-KEM-768 key (1184 bytes) and ciphertext (1088 bytes), each with its
	// CBOR field name and byte string header, and one byte of the outer packet's length.
	_, ephemeralPublic, ok := generateKeyExchangeKeyPair()
	assert(ok, "expected an ephemeral key")
	kemKey: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&kemKey)
	kemPublic, kemOK := generateTransportKemKeyPair(&kemKey)
	assert(kemOK, "expected an ML-KEM key")
	kemCiphertext, _, encapsulateOK := transportKemEncapsulate(kemPublic)
	assert(encapsulateOK, "expected an ML-KEM ciphertext")
	hello := ClientHello {
		version                  = protocolVersion,
		nickname                 = CRYPTO_BENCH_NICKNAME,
		clientDeviceKey          = DevicePublicKeyBytes(fixture.identityPublic[0]),
		clientEphemeralPublicKey = ephemeralPublic,
		clientKemPublicKey       = kemPublic,
	}
	serverHello := ServerHello {
		version                  = protocolVersion,
		serverIdentityPublicKey  = fixture.serverPublic,
		serverEphemeralPublicKey = ephemeralPublic,
		serverKemCiphertext      = kemCiphertext,
	}
	append(&checks, cryptoSizePacket("ClientHello packet", .ClientHello, hello, 1372))
	append(&checks, cryptoSizePacket("ServerHello packet", .ServerHello, serverHello, 1368))
	append(
		&checks,
		cryptoSizePacket(
			"ServerAuthChallenge packet",
			.ServerAuthChallenge,
			ServerAuthChallengePayload{},
			96,
		),
	)
	append(
		&checks,
		cryptoSizePacket(
			"ClientAuthRequest packet",
			.ClientAuthRequest,
			ClientAuthRequestPayload{},
			209,
		),
	)

	// Encryption key bundle v1 (signed bytes only: nothing sends it since protocol 39) and v2.
	append(
		&checks,
		CryptoSizeCheck{"bundle signed bytes v1", ENCRYPTION_KEY_BUNDLE_SIGNED_SIZE, 102},
	)
	append(
		&checks,
		CryptoSizeCheck{"bundle signed bytes v2", ENCRYPTION_KEY_BUNDLE_V2_SIGNED_SIZE, 1287},
	)
	bundle := fixture.bundles[0]
	append(
		&checks,
		cryptoSizeValue(
			"ClientPublishEncryptionKey payload",
			cryptoBenchPublishPayload(bundle),
			CRYPTO_SIZE_PUBLISH_V2,
		),
	)
	append(
		&checks,
		cryptoSizeValue(
			"UserKeyBundle",
			cryptoBenchUserKeyBundle(bundle, 2),
			CRYPTO_SIZE_USER_KEY_BUNDLE_V2,
		),
	)

	// SealedEnvelope v1: 400 + 56 per wrap around a plaintext that pads to 256 bytes.
	for wraps in ([?][2]int{{1, 456}, {2, 512}, {10, 960}, {100, 6000}}) {
		n := cryptoBenchSenderKeySealOnce(fixture, wraps[0], 1)
		append(
			&checks,
			CryptoSizeCheck{fmt.tprintf("SenderKey envelope, %d wraps", wraps[0]), n, wraps[1]},
		)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("sealedEnvelopeSize, %d wraps", wraps[0]),
				sealedEnvelopeSize(wraps[0], SENDER_KEY_DISTRIBUTION_SIZE),
				wraps[1],
			},
		)
		n = cryptoBenchVoiceKeySealOnce(fixture, wraps[0], 1)
		append(
			&checks,
			CryptoSizeCheck{fmt.tprintf("VoiceKey envelope, %d wraps", wraps[0]), n, wraps[1]},
		)
	}
	append(
		&checks,
		CryptoSizeCheck {
			"DirectMessage envelope, 100-byte text",
			cryptoBenchDirectSealOnce(fixture, 1),
			512,
		},
	)
	append(
		&checks,
		CryptoSizeCheck {
			"RoomKeyForward envelope",
			cryptoBenchForwardSealOnce(fixture, 1),
			456,
		},
	)

	// SealedEnvelope v2 (protocol 40): a core of 401 + 40 per wrap and 1144 bytes per wrap. A
	// room member downloads the core and its own wrap (split delivery): 1545 + 40 per wrap.
	for wraps in ([?][3]int {
			{1, 1585, 1585},
			{2, 2769, 1625},
			{10, 12241, 1945},
			{50, 59601, 3545},
			{100, 118801, 5545},
		}) {
		n := cryptoBenchSenderKeySealOnce(fixture, wraps[0], 2)
		append(
			&checks,
			CryptoSizeCheck{fmt.tprintf("SenderKey envelope v2, %d wraps", wraps[0]), n, wraps[1]},
		)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("sealedEnvelopeV2Size, %d wraps", wraps[0]),
				sealedEnvelopeV2Size(wraps[0], SENDER_KEY_DISTRIBUTION_SIZE),
				wraps[1],
			},
		)
		data, own := cryptoBenchRecipientView(fixture, n, wraps[0] - 1, 2)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("SenderKey v2 recipient download, %d wraps", wraps[0]),
				len(data) + len(own.wrap),
				wraps[2],
			},
		)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("sealedEnvelopeV2RecipientSize, %d wraps", wraps[0]),
				sealedEnvelopeV2RecipientSize(wraps[0], SENDER_KEY_DISTRIBUTION_SIZE),
				wraps[2],
			},
		)
		n = cryptoBenchVoiceKeySealOnce(fixture, wraps[0], 2)
		append(
			&checks,
			CryptoSizeCheck{fmt.tprintf("VoiceKey envelope v2, %d wraps", wraps[0]), n, wraps[1]},
		)
	}
	append(
		&checks,
		CryptoSizeCheck {
			"DirectMessage envelope v2, 100-byte text",
			cryptoBenchDirectSealOnce(fixture, 2),
			2769,
		},
	)
	append(
		&checks,
		CryptoSizeCheck {
			"RoomKeyForward envelope v2",
			cryptoBenchForwardSealOnce(fixture, 2),
			1585,
		},
	)

	// SealedEnvelope v3 (protocol 49): a core of 465 and 1152 bytes per wrap. A room member
	// downloads the core, its own wrap and that wrap's path, 32 bytes for each level of the tree.
	// The last wrap's path is the shortest one (3 hashes of 100 wraps), the first's the longest.
	for wraps in ([?][3]int {
			{1, 1617, 1617},
			{2, 2769, 1649},
			{10, 11985, 1745},
			{50, 58065, 1809},
			{100, 115665, 1841},
		}) {
		n := cryptoBenchSenderKeySealOnce(fixture, wraps[0], 3)
		append(
			&checks,
			CryptoSizeCheck{fmt.tprintf("SenderKey envelope v3, %d wraps", wraps[0]), n, wraps[1]},
		)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("sealedEnvelopeV3Size, %d wraps", wraps[0]),
				sealedEnvelopeV3Size(wraps[0], SENDER_KEY_DISTRIBUTION_SIZE),
				wraps[1],
			},
		)
		data, own := cryptoBenchRecipientView(fixture, n, 0, 3)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("SenderKey v3 recipient download, %d wraps", wraps[0]),
				len(data) + len(own.wrap) + len(own.path),
				wraps[2],
			},
		)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("sealedEnvelopeV3RecipientSize, %d wraps", wraps[0]),
				sealedEnvelopeV3RecipientSize(wraps[0], SENDER_KEY_DISTRIBUTION_SIZE),
				wraps[2],
			},
		)
		n = cryptoBenchVoiceKeySealOnce(fixture, wraps[0], 3)
		append(
			&checks,
			CryptoSizeCheck{fmt.tprintf("VoiceKey envelope v3, %d wraps", wraps[0]), n, wraps[1]},
		)
	}
	append(
		&checks,
		CryptoSizeCheck {
			"DirectMessage envelope v3, 100-byte text",
			cryptoBenchDirectSealOnce(fixture, 3),
			2769,
		},
	)
	// What one device downloads of it (protocol 54): the core and its own wrap with its position
	// and its path. 10 wraps are five devices on each side.
	for wraps in ([?][2]int{{2, 1651}, {3, 1683}, {4, 1683}, {10, 1747}}) {
		n := cryptoBenchSenderKeySealOnce(fixture, wraps[0], 3)
		all := fixture.envelope[n - wraps[0] * ENVELOPE_V3_WRAP_SIZE:n]
		own := directMessageWrapAt(all, 0, context.temp_allocator)
		append(
			&checks,
			CryptoSizeCheck {
				fmt.tprintf("DirectMessage v3 for one device, %d wraps", wraps[0]),
				n - len(all) + len(own),
				wraps[1],
			},
		)
	}
	append(
		&checks,
		CryptoSizeCheck {
			"RoomKeyForward envelope v3",
			cryptoBenchForwardSealOnce(fixture, 3),
			1617,
		},
	)

	// The largest key upload on the control channel: a 100-wrap SenderKey envelope in
	// ClientRoomKeyEnvelope, as the sealed packet ENet carries (v1, v2, v3).
	// Protocol 55: every one names the log's entry, the chain's device and the signer's lists, and
	// none of these goes up in one packet any more.
	n := cryptoBenchSenderKeySealOnce(fixture, 100, 1)
	upload := ClientRoomKeyEnvelopePayload {
		roomId   = 7,
		epoch    = 3,
		chainId  = cryptoBenchRoomKeyFields(fixture).chainID,
		envelope = fixture.envelope[:n],
		signer   = makeMessageSigner({}, {count = 1}),
	}
	append(&checks, cryptoSizeSealed("ClientRoomKeyEnvelope, 100 wraps", .ClientRoomKeyEnvelope,
		upload, 6352))
	n = cryptoBenchSenderKeySealOnce(fixture, 100, 2)
	upload.envelope = fixture.envelope[:n]
	append(&checks, cryptoSizeSealed("ClientRoomKeyEnvelope v2, 100 wraps",
		.ClientRoomKeyEnvelope, upload, 119161))
	n = cryptoBenchSenderKeySealOnce(fixture, 100, 3)
	upload.envelope = fixture.envelope[:n]
	append(&checks, cryptoSizeSealed("ClientRoomKeyEnvelope v3, 100 wraps",
		.ClientRoomKeyEnvelope, upload, 116025))
	// What goes up instead: the core with the hashes of its wraps, and the largest part.
	core := fixture.envelope[:n - 100 * ENVELOPE_V3_WRAP_SIZE]
	leafHashes: [100 * ENVELOPE_TREE_HASH_SIZE]u8
	envelopeV3LeafHashes(fixture.envelope[len(core):n], leafHashes[:])
	upload.envelope, upload.leafHashes = core, leafHashes[:]
	append(&checks, cryptoSizeSealed("ClientRoomKeyEnvelope in parts, 100 wraps",
		.ClientRoomKeyEnvelope, upload, 4019))
	part := ClientEnvelopeWrapsPayload {
		position = 28,
		wraps    = fixture.envelope[len(core):][:ENVELOPE_PART_WRAPS_MAX * ENVELOPE_V3_WRAP_SIZE],
	}
	append(&checks, cryptoSizeSealed("ClientEnvelopeWraps, 28 wraps", .ClientEnvelopeWraps, part,
		32434))

	mismatches := 0
	for check in checks {
		if check.actual != check.expected {
			fmt.printfln("[crypto-sizes] %s: expected %d bytes, got %d", check.name, check.expected,
				check.actual)
			mismatches += 1
		}
	}
	assert(
		mismatches == 0,
		fmt.tprintf("expected every pinned size to match, %d differ (listed above)", mismatches),
	)
}

@(private = "file")
cryptoSizePacket :: proc(
	name: string,
	messageType: MessageType,
	payload: any,
	expected: int,
) -> CryptoSizeCheck {
	bytes, ok := buildPacketBytes(messageType, payload)
	assert(ok, fmt.tprintf("expected %s to encode", name))
	defer delete(bytes)
	return CryptoSizeCheck{name, len(bytes), expected}
}

@(private = "file")
cryptoSizeValue :: proc(name: string, value: any, expected: int) -> CryptoSizeCheck {
	bytes, ok := marshalCborValue(value)
	assert(ok, fmt.tprintf("expected %s to encode", name))
	defer delete(bytes)
	return CryptoSizeCheck{name, len(bytes), expected}
}

// The control packet as ENet carries it: sealed in a session's first EncryptedPacket.
@(private = "file")
cryptoSizeSealed :: proc(
	name: string,
	messageType: MessageType,
	payload: any,
	expected: int,
) -> CryptoSizeCheck {
	transport := TransportState_init(.Client)
	defer TransportState_deinit(&transport)
	keys: DirectionalTransportKeys
	keys.sendKey[.Control][0] = 1
	sessionID: SessionID
	sessionID[0] = 1
	TransportState_activate(&transport, sessionID, keys, .Trusted)
	packet, ok := sealPacketForSession(&transport, messageType, payload)
	assert(ok, fmt.tprintf("expected %s to seal", name))
	defer delete(packet.payload)
	bytes, marshalOK := marshalPacket(packet)
	assert(marshalOK, fmt.tprintf("expected %s's packet to encode", name))
	defer delete(bytes)
	return CryptoSizeCheck{name, len(bytes), expected}
}
