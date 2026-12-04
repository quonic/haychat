# HayChat: post-quantum key agreement (2026-12-04)

> **Status (2026-12-04).** This is the design as written before the round; it is a historical
> record and is not kept up to date. Every package has merged: Q0 baseline #244 (PR #250, no
> protocol change), Q1 hybrid transport #245 (PR #251, protocol 38), Q2 key bundle v2 #246
> (PR #252, protocol 39, migration 21; PQ6's fallback: the key store pins the ML-KEM key's
> SHA-256), Q3 envelope v2 #247 (PR #253, protocol 40, migration 22), and Q4 measurements and
> docs #248 (its pull request, no protocol change). Budgets (7.1), Linux workstation only
> (Windows was not measured; runepad-win was off): handshake CPU +72 µs client, +30 µs server,
> met; connect time unchanged, met; direct message seal +91 µs and open +40 µs, met; a
> 50-message history page +2.0 ms to open, met (its live load grew by 12 to 14 ms, from 27.9 to
> about 41 ms p50, mostly the 2.8 KB envelopes on the wire); a 100-wrap seal 7.6 to 7.8 ms, met (sealing stays on
> the UI thread); what one recipient downloads per chain or voice key 0.92 × v1 at 100 wraps
> but 2.0 × at 10 and 3.2 × at 2, **missed for small rooms and accepted by the lead** (one
> ML-KEM ciphertext outweighs a whole small v1 envelope, as section 2's table predicted);
> encrypted voice join unchanged, met; key store save with 1000 pins 6.3 ms, met. The numbers
> are in `docs/e2ee-measurements.md` (After (protocol 40)). Section 10's follow-ups, and those
> the packages found (a per-address limit on `ClientHello`, the sign-in refetch of every pinned
> bundle, the "key problem" shown for contacts who have not updated, Windows measurements), are
> filed as issues from the list in Q4's pull request. The behaviour as built is described in
> `docs/protocol.md` (Transport Encryption, Encryption key bundle version 2, Sealed envelope
> version 2), `docs/plan/e2ee-design.md` (sections 1, 2.2, 3.3, 4.1), `client/AGENTS.md`,
> `server/AGENTS.md` and `docs/user-guide.md` (Encryption Keys).

`main` is at protocol 37 and schema migration 20. Every key agreement in HayChat is X25519: the
transport handshake (`common/auth.odin`) and the key wrap of every end-to-end encrypted envelope
(`common/e2ee.odin`, design `docs/plan/e2ee-design.md` 4.1). This document adds ML-KEM-768
(FIPS 203) next to X25519 in both places, as a hybrid: a session or a wrap stays secure while
either X25519 or ML-KEM-768 holds. It also records what does not change and why, how the
performance cost is measured before and after, and the work packages.

Read this whole file, `AGENTS.md`, `client/AGENTS.md`, `server/AGENTS.md`,
`docs/plan/e2ee-design.md` (sections 2-4 and 6.3-6.6) and `docs/plan/e2ee-voice-design.md`
before starting a package. Protocol and migration numbers are placeholders: each package takes
the next free number when it merges.

## Goals

1. **Harvest now, decrypt later.** Someone who records HayChat's traffic, or copies its database
   or backups, today must not be able to read it with a quantum computer later. Two things are
   exposed:
   - **Stored envelopes.** The client keeps no message cache and opens every stored envelope
     with one long-term X25519 key (e2ee-design.md 3.3). Every direct message, sender chain key
     (and through it every encrypted room message and its file keys) and forwarded room key sits
     on the server in an envelope whose only protection is X25519.
   - **Recorded traffic.** The transport protects everything the server is allowed to read
     (unencrypted rooms, the plaintext direct message fallback, voice, video and files in
     unencrypted rooms, invite codes, all metadata) and every envelope in transit. Its only
     protection is the handshake's X25519.
2. **No significant performance decline**, measured: a baseline on `main` before any change,
   the same measurements after, and budgets agreed up front (section 7).
3. **No downgrade.** Once a peer has a post-quantum key, nothing sealed to it falls back to
   X25519 only, and a server cannot make it.

## Non-goals

- **Post-quantum signatures (ML-DSA).** A signature can only be forged by someone who has a
  quantum computer at the time it is checked; a recording made today gives nothing to forge
  later. ML-DSA-65 signatures are 3309 bytes and public keys 1952 bytes, on every message, log
  entry and edit. The versioned layouts make a hybrid signature a later, separate change
  (section 10).
- **Re-sealing history.** Envelopes stored before Q3 stay X25519 only. Protection starts with
  what is sealed after the upgrade (section 6.3).
- **Forward secrecy and key rotation.** Unchanged from e2ee-design.md 1.3.
- **Symmetric cryptography.** XChaCha20-Poly1305 with 256-bit keys, HKDF-SHA256 and SHA-256
  already keep a large margin against Grover's algorithm. Nothing changes.

## What exists today

- `core:crypto/mlkem` (FIPS 203: ML-KEM-512, -768, -1024) and `core:crypto/mldsa` are in the
  pinned Odin (`dev/toolchain.env`). There is no X-Wing and no HPKE; the combiner is written out,
  as the v1 envelope already is. `core:crypto/_mlkem` has the derandomized
  `kem_keygen_internal` and `kem_encaps_internal` that known-answer tests need.
- **Transport** (`common/auth.odin`, protocol 36's `"haychat transport v4"`): `ClientHello` and
  `ServerHello` carry one ephemeral X25519 key each; `ServerHelloProof` (signed by the server)
  and `ClientAuthProof` (signed by the client) name both, and `deriveTransportKeySet` expands the
  X25519 secret with HKDF under `sessionID || transcriptHash` into eight keys.
- **Encryption key bundle** (protocol 16): one X25519 key per profile in `config.json`
  (`encryption_*`), signed by the identity key under `"haychat-e2ee-encryption-key-v1"`,
  published with `ClientPublishEncryptionKey`, stored in `user_encryption_keys` (32-byte key
  check), fetched as `UserKeyBundle` and pinned in the key store (format 4).
- **SealedEnvelope v1** (e2ee-design.md 4.1): one ephemeral X25519 key per envelope, one 56-byte
  wrap per recipient, at most 8192 bytes and 100 wraps. Kinds: DirectMessage (exactly 2 wraps,
  sender and recipient), SenderKey (one wrap per member of the epoch), RoomKeyForward (1 wrap),
  VoiceKey (one wrap per other member of the epoch). `room_key_envelopes.envelope` and
  `direct_messages.envelope` check 8192 bytes; voice key envelopes are kept in router memory.
- SenderKey and VoiceKey envelopes are sealed on the client's UI thread
  (`client/e2ee_state.odin`, `client/voice_e2ee.odin`).

### Measured cost of the primitives

`-o:speed`, Odin dev-2026-11a, AMD Ryzen Threadripper 7960X (one core), 2000 iterations:

| Operation | µs |
| --- | --- |
| X25519 scalar multiplication | 38.0 |
| Ed25519 sign / verify (200 bytes) | 26.5 / 52.1 |
| ML-KEM-768 key generation / encapsulation / decapsulation | 37.4 / 33.2 / 44.4 |
| ML-KEM-768 encapsulation key parse (with its modulus check) | 6.0 |
| ML-KEM-768 decapsulation key from its 64-byte seed | 33.8 |
| ML-KEM-1024 encapsulation / decapsulation | 53.0 / 67.2 |

CPU is not the problem: a hybrid wrap costs about twice an X25519 wrap. **Size is**: every wrap
gains a 1088-byte ML-KEM ciphertext.

| Envelope | v1 | v2, one blob | v2, what one recipient downloads (5.3) |
| --- | --- | --- | --- |
| Direct message (2 wraps, short text) | ~0.5 KB | ~2.7 KB | ~2.7 KB (both sides keep it all) |
| SenderKey, 10 recipients | ~1.0 KB | ~11.8 KB | ~1.9 KB |
| SenderKey or VoiceKey, 100 recipients | ~6.0 KB | ~115 KB | ~5.5 KB |

## Decisions

Maintainer (2026-12-04):

- **PQ1. Recipients without a post-quantum key get no wrap.** No mixed X25519-only wraps in a v2
  envelope. Such a member asks for the key later through the existing paths (a missing chain,
  `ClientRequestRoomKey`, `ClientRequestVoiceKey`); a direct message to such a peer waits as it
  does for a peer without a usable key today.
- **PQ2. Split delivery.** A v2 envelope is a signed core plus separate wraps; the server stores
  the wraps apart and sends each recipient the core and its own wrap (5.3).
- **PQ3. The transport handshake is hybrid too, and goes first** (Q1).
- **PQ4. ML-KEM-768** everywhere (the parameter set TLS's X25519MLKEM768 and SSH's
  mlkem768x25519-sha256 use). One algorithm byte in every layout leaves room for another.

Lead:

- **PQ5. Our own HKDF combiner, not X-Wing.** X-Wing is one X25519 and one ML-KEM per
  encapsulation; the envelope shares one ephemeral X25519 key across all wraps, and its HKDF
  info already binds the kind and AAD. The combiner (2) puts both secrets in the IKM and binds
  the X25519 keys, the ML-KEM ciphertext and the recipient's ML-KEM key.
- **PQ6. The key store keeps the full ML-KEM public key** in each pin (1184 bytes), so a client
  can seal without a fetch, as it does today. Q0 measures key store load and save at 1000 pins;
  if a save takes more than 20 ms there, Q2 pins `SHA-256(kemPublicKey)` instead and keeps the
  keys in memory, refilled with `ClientFetchUserKeys`.
- **PQ7. The configuration keeps the 64-byte seed** (`d || z`, FIPS 203), not the 2400-byte
  expanded key; the client expands it once at load (34 µs) and keeps the decapsulation key in
  memory like the X25519 private key.
- **PQ8. Test vectors stay dependency-free.** `dev/tools/e2ee-vectors.py` (hashlib only today)
  gets a small pure-Python ML-KEM-768 written from FIPS 203 (hashlib has SHA3 and SHAKE), checked
  against a handful of NIST ACVP ML-KEM-768 keyGen and encapDecap vectors kept as test data.
- **PQ9. The hot paths do not change.** Room messages (sender chains), voice frames, video
  frames and attachment chunks are symmetric and untouched; only key distribution and the
  handshake change. Section 7 measures them anyway, to show it.

## 1. Threat model changes

Added to e2ee-design.md 1.1 (protects against):

- **A recording opened later.** Someone who records the traffic or copies the database today and
  gets a cryptographically relevant quantum computer later reads no envelope sealed after Q3 and
  no session started after Q1.

Added to 1.2 (does not protect against):

- **An active attacker with a quantum computer at the time.** Identity keys, the server's pinned
  key, every message and log signature and the key bundles are Ed25519. Such an attacker could
  forge a server's handshake or a bundle for a peer who is not pinned yet. Pins made before then
  still catch a changed key.
- **History sealed before Q3** stays X25519 only.

## 2. The hybrid combiner

Both uses take an X25519 secret and an ML-KEM-768 secret and feed them, in this order, to
HKDF-SHA256 as the IKM: `ss_mlkem (32) || ss_x25519 (32)`. The salt and info bind the public
values, so neither secret can be moved to another context:

- **Transport (3):** salt and info as today, with the transcript hash covering the ML-KEM key
  and ciphertext.
- **Envelope wrap (5.2):**

  ```
  ss_x       = X25519(ephemeralPrivate, R.encryptionPublicKey)    (all zeros is refused)
  ct, ss_pq  = ML-KEM-768.Encaps(R.kemPublicKey)
  wrapKey_R  = HKDF-SHA256(ikm  = ss_pq || ss_x,
                           salt = ephemeralKey || R.encryptionPublicKey,
                           info = "haychat-e2ee-wrap-v2" || kind (1) || kemAlgorithm (1)
                                  || SHA-256(ct) || SHA-256(R.kemPublicKey) || AAD)
  ```

  ML-KEM's own ciphertext binding is not relied on: the ciphertext and the recipient's ML-KEM key
  are hashed into the info. An attacker who breaks one of the two still has to break the other
  to learn `wrapKey_R`.

## 3. Transport handshake v5 (Q1)

- `ClientHello` gains `clientKemPublicKey` (1184 bytes): a fresh ML-KEM-768 encapsulation key per
  connection, made alongside the ephemeral X25519 key.
- The server parses it (`mlkem.encapsulation_key_set_bytes`; a key that fails the modulus check
  refuses the hello like a bad X25519 key), encapsulates, and sends `serverKemCiphertext` (1088
  bytes) in `ServerHello`.
- `ServerHelloProof` and `ClientAuthProof` gain both fields, so the server's signature, the
  client's signature and `deriveHandshakeTranscriptHash` cover them.
- `deriveTransportKeySet` takes `ss_mlkem || ss_x25519` as its IKM and the info
  `"haychat transport v5"`; the eight keys and their order do not change.
- The client clears the decapsulation key as soon as it has decapsulated, like the X25519
  ephemeral key.
- Cost per connection: client +37 µs (key generation) +44 µs (decapsulation); server +6 µs
  (parse) +33 µs (encapsulation), on top of about 100 µs today. Bytes: +1184 up, +1088 down.
- `ClientHello` (about 1.3 KB) no longer fits in one datagram. ENet fragments reliable packets;
  Q1 checks that nothing limits an unauthenticated peer's first packet below that size, and
  that the per-address limits (#105) still apply before the server encapsulates.
- Protocol bump. An older client is refused by the existing version check.

## 4. Encryption key bundle v2 (Q2)

### 4.1 Configuration

`config.json` gains `encryption_kem_seed` (64 bytes, hex, secret like `encryption_private_key`).
A profile without one generates it at start, signs a v2 bundle with a new
`encryption_key_created_at`, and stores the new `encryption_key_signature`. The X25519 key does
not change. `docs/client-configuration.md` and `client/config_test.odin` cover the key.

### 4.2 Signed bundle

```
"haychat-e2ee-encryption-key-v2" || identityPublicKey (32) || encryptionPublicKey (32)
|| kemAlgorithm (1, 1 = ML-KEM-768) || kemPublicKey (1184) || createdAtUnixSeconds (u64 LE)
```

### 4.3 Wire and server

- `ClientPublishEncryptionKeyPayload` and `UserKeyBundle` gain `kemAlgorithm` and
  `kemPublicKey`. The server verifies the v2 signature against the session's identity key and
  the ML-KEM key's encoding, and refuses a bundle without an ML-KEM key ("Invalid encryption
  key").
- Migration: `user_encryption_keys` gains `kem_algorithm SMALLINT NULL` and
  `kem_public_key BYTEA NULL` (both or neither; 1184 bytes for algorithm 1). Rows stored before
  stay until their account's client publishes again.
- `UserSummary.hasEncryptionKey` and `ServerUserKeys` report only v2 bundles: an account whose
  stored bundle is v1 is listed like one with no bundle (`missingUserIds`). Clients then treat it
  exactly as they treat an account without a key today (PQ1), with no new state.

### 4.4 Pins

- Key store format 5: each pinned user gains `kem_algorithm` and `kem_public_key` (PQ6).
- A v2 bundle with the pinned identity and X25519 keys and a newer `createdAt` replaces a v1 pin
  without the "new encryption key" notice. A different X25519 key keeps today's rules.
- A pin that has an ML-KEM key is never replaced by a bundle without one, whatever its
  `createdAt` (no downgrade).
- The safety number is unchanged (it is computed from identity keys).
- Clients parse each pinned ML-KEM key once and keep the parsed key with the pin in memory.

## 5. SealedEnvelope v2 (Q3)

### 5.1 Layout

A v2 envelope is a **core** followed by its **wraps**. The signature covers the core only; the
core names every wrap by its digest, so the signature still fixes the exact recipients and wraps.

```
core
  offset        size   field
  0             1      version = 2
  1             1      kind (EnvelopeKind, unchanged)
  2             1      kemAlgorithm = 1 (ML-KEM-768)
  3             32     ephemeralKey: X25519 public key, fresh per envelope
  35            2      wrapCount u16 (1..SEALED_ENVELOPE_MAX_WRAPS)
  37            40*n   directory, in wrap order, each:
                         +0  8   recipientUserId i64 (> 0, unique)
                         +8  32  wrapDigest = SHA-256(the wrap's 1144 bytes)
  d = 37+40n    24     nonce (random)
  d+24          4      ciphertextLength u32 = 16 + 256*k, k >= 1
  d+28          m      ciphertext: XChaCha20-Poly1305(K, nonce, pad(plaintext), AAD) || tag
  d+28+m        64     signature: Ed25519(sender identity key,
                         "haychat-e2ee-envelope-v2" || AAD || core [0, d+28+m))

wrap, 1144 bytes, one per directory entry, in its order
  0     8      recipientUserId i64 (equal to its directory entry)
  8     1088   kemCiphertext
  1096  48     wrappedKey: XChaCha20-Poly1305 of K under wrapKey_R (section 2), all-zero nonce,
               no AAD: ciphertext (32) || tag (16)

full envelope = core || wrap_1 || ... || wrap_n
```

- Limits: the ciphertext keeps v1's limit (the largest direct message with four attachments
  fits); the core is at most `SEALED_ENVELOPE_CORE_MAX_BYTES` (12 KiB, room for 100 directory
  entries); a full envelope at most `SEALED_ENVELOPE_MAX_BYTES` raised to 128 KiB. A direct
  message envelope (exactly 2 wraps) is at most 16 KiB.
- The AADs (`makeDirectMessageAAD`, `makeRoomKeyAAD`, `makeRoomKeyForwardAAD`,
  `makeVoiceKeyAAD`) and the plaintext layouts do not change.

### 5.2 Sealing and opening

- `sealEnvelopeV2(kind, aad, plaintext, recipients, ...)`: each `EnvelopeRecipient` carries its
  parsed ML-KEM key; a recipient without one is a caller error (the callers leave such members
  out, PQ1). `sealEnvelopeV2WithRandomness` takes the ephemeral key, K, the nonce and each
  wrap's ML-KEM randomness for known-answer tests (through `_mlkem.kem_encaps_internal`).
- `openEnvelopeV2(core, wrap, aad, senderPin, ownKeys)` needs only the core and the caller's own
  wrap: rebuild the AAD, verify the signature against the sender's **pinned** identity key
  first, find the caller's directory entry, check `SHA-256(wrap)` against it and the wrap's user
  ID, decapsulate, derive, unwrap K, open, strip the padding. Every failure is final and has its
  own error value, as in v1.
- `openEnvelope` keeps opening v1 envelopes, forever: stored history needs them. After Q3 no
  client seals v1.
- Structure checks the server runs without keys (`checkEnvelopeV2Structure`): sizes, unique
  positive directory IDs, `wrapCount` wraps, each wrap's digest and user ID matching its entry.

### 5.3 Server storage and delivery (PQ2)

- **Direct messages:** `direct_messages.envelope` stores the full envelope (its check raised to
  16 KiB by migration). Both sides receive it whole.
- **Room key envelopes (SenderKey, RoomKeyForward):** `ClientRoomKeyEnvelope.envelope` carries
  the full envelope. The router checks its structure and the database worker its signature
  (over the core only), as today. The core goes in `room_key_envelopes.envelope` (check raised
  to 12 KiB) and each wrap in a new `room_key_envelope_wraps(envelope_id, recipient_user_id,
  wrap)` table (primary key on both IDs, `ON DELETE CASCADE`, 1144-byte check), in the same
  statement. `recipient_user_ids` stays and lists the same IDs, so the existing fetch, `held`
  and reject statements keep working; `ClientRejectRoomKeyEnvelope` also deletes the wrap row.
  `RoomKeyEnvelope` (in `ServerRoomKeyEnvelope` and `ClientFetchRoomKeys` pages) gains `wrap`:
  the recipient's own wrap, empty for a v1 row.
- **Voice keys:** `ClientVoiceKey.envelope` carries the full envelope; the router keeps the core
  and the wraps in memory and sends each recipient `ServerVoiceKey` with the core and its own
  wrap (`wrap`). A room with 20 speakers in a 100-member room holds about 2.3 MB of voice key
  envelopes in router memory.
- The server never runs ML-KEM for envelopes; it hashes the wraps (about 0.1-0.3 ms for 100).

### 5.4 Client

- `client/direct_messages_e2ee.odin`, `client/e2ee_state.odin` (SenderKey, forwards, key
  answers) and `client/voice_e2ee.odin` seal v2 to the members whose pin has an ML-KEM key and
  leave the rest out (PQ1), through the code paths that already leave out members without a
  usable key.
- Opening takes `(core, wrap)` from the new `wrap` fields, or the full envelope for direct
  messages.
- If Q0 or Q4 shows a 100-wrap seal above the UI budget (section 7), sealing SenderKey and
  VoiceKey envelopes moves to a worker in Q3.

## 6. Compatibility and rollout

1. **Q1** changes only the transport: every client and server of that protocol speak v5.
2. **Q2:** each client publishes its v2 bundle at its next connection. Until then its account
   reads as "no key" to others (4.3).
3. **Q3:** new envelopes are v2 and go only to members with a v2 pin (PQ1). A member who has not
   connected since Q2 asks for the keys when it does, as members without a key do today.
4. **History:** envelopes stored before Q3 stay v1 and keep opening. Nothing re-seals them.
   Operators who need the old envelopes gone can delete encrypted history; this plan adds no
   tool for it.

## 7. Performance

### 7.1 Budgets

| What | Budget |
| --- | --- |
| Handshake CPU, each side | at most +0.5 ms |
| Connect to `ServerAuthSuccess`, local server | within +5 % (noise) |
| Direct message seal or open | at most +0.2 ms |
| Opening a 50-message direct history page | at most +5 ms |
| SenderKey or VoiceKey seal, 100 wraps (UI thread) | under 16 ms on every measured machine, else moved off the UI thread (5.4) |
| What one recipient downloads per chain or voice key | at most 1.1 × v1 |
| Encrypted voice join to first decoded frame | within +50 ms |
| Room message send, voice and video frames | unchanged (PQ9) |
| Key store save, 1000 pins | at most 20 ms (else PQ6's fallback) |

### 7.2 Q0: baseline on `main`, before any other package

- **Bench test** `common.testCryptoBench`, skipped unless `HAYCHAT_CRYPTO_BENCH=1` (like
  `client.testVideoSweepCpuUsed`), run with `-o:speed`: the handshake's client and server halves,
  `sealEnvelope`/`openEnvelope` per kind at 2, 10, 50 and 100 wraps, bundle verification, opening
  50 direct message envelopes, with µs per operation and bytes. Later packages add their v2
  rows to the same test so before and after print side by side. A client test does the same for
  key store load and save with 100 and 1000 pins.
- **Harness counters:** a `net-stats` command (bytes and packets sent and received per channel,
  since connect), so live measurements can count bytes.
- **Live measurement** `dev/e2ee-measure.sh` (manual, `./dev.sh live --e2ee-measure`, like
  `dev/video-measure.sh`): against a throwaway `-o:speed` server, 50 reconnects (connect to
  `connected`), 500 direct messages (send to echo, then loading the history), an encrypted Full
  history room with 30 headless members (an Add to everyone reading a new message; bytes per
  member), encrypted voice with 5 participants (join to first decoded frame; key rotation
  bytes), and the database's `room_key_envelopes` and `direct_messages` sizes.
- **Machines:** the maintainer's workstation and runepad-win (Windows build, CPU only).
- Results go in a new `docs/e2ee-measurements.md` (Baseline), like `docs/video-manual-test.md`'s
  Measurements.

### 7.3 In CI

Timing is not checked in CI (too noisy). Sizes are: unit tests assert the exact encoded size of
handshake messages, bundles and v2 envelopes at 1, 2, 10 and 100 wraps, and the per-recipient
view, so a layout change that grows them fails.

### 7.4 Q4: after

The same bench, harness and script on the same machines, recorded next to the baseline with the
budgets' outcome. A budget that fails blocks the round until it is fixed or the maintainer
accepts it.

## 8. Test plan

### 8.1 Unit (`odin test common`)

- Combiner and envelope v2 known-answer vectors from `dev/tools/e2ee-vectors.py` (PQ8), and the
  Python ML-KEM against the NIST ACVP vectors.
- Envelope v2: round trips per kind and wrap count; each failure value (bad signature first,
  wrong digest, swapped wraps, a wrap for another user, a truncated or extended core, a wrong
  algorithm byte, a flipped ML-KEM ciphertext bit, a zero X25519 secret); v1 still opens.
- Bundle v2: signature, encoding, the algorithm byte, a bad ML-KEM key.
- Transport v5: both halves agree; a changed ML-KEM key or ciphertext breaks the transcript; a
  bad encapsulation key is refused.
- The size assertions (7.3).

### 8.2 Server (`odin test server -define:ODIN_TEST_THREADS=1`)

- Bundle publish v2 and refusal of v1; `ServerUserKeys` hiding v1 rows.
- Room key envelope v2 stored as core plus wraps; fetch pages carry the requester's wrap only;
  the reject deletes the wrap; a v1 row still served whole.
- Voice key relay sends each recipient its own wrap.
- Migrations: column and table checks in `DATABASE_SCHEMA_VALIDATION_SQL`.

### 8.3 Client (`odin test client`)

- Config: the seed is generated once, survives a reload, and the v2 bundle is re-signed.
- Pins: v1 to v2 upgrade without a notice, no downgrade, format 4 key store loads.
- Sealing leaves out members without an ML-KEM pin, and they get keys after they publish.

### 8.4 Live

`dev/e2ee-proof.sh`, `dev/voice-proof.sh` (encrypted voice) and `dev/message-edit-proof.sh`
(sealed edits) pass unchanged in behaviour. `dev/e2ee-proof.sh` adds: an account whose client
has not published v2 yet gets no wrap and receives the keys after it connects with v2, and a
v1-sealed history from before the upgrade still opens.

## 9. Work packages

| Package | Contents | Protocol / migration | Depends on |
| --- | --- | --- | --- |
| **Q0** Baseline | 7.2: bench test, `net-stats`, `dev/e2ee-measure.sh`, `docs/e2ee-measurements.md` Baseline, size assertions for today's layouts | none | none |
| **Q1** Hybrid transport | Section 3, its tests, `docs/protocol.md` (Transport Encryption) | protocol +1 | Q0 merged |
| **Q2** Bundle v2 | Section 4: config seed, bundle, publish, server column, pins (format 5), docs | protocol +1, migration +1 | Q0 merged; parallel with Q1 |
| **Q3** Envelope v2 | Section 5: layout, combiner, vectors (PQ8), server storage and delivery, client sealing and opening, docs | protocol +1, migration +1 | Q2 |
| **Q4** Measurements and docs | 7.4, `docs/e2ee-measurements.md` After, e2ee-design.md and `docs/protocol.md` updated, follow-ups filed | none | Q1, Q3 |

Q1 and Q2 touch different files (`common/auth.odin` and the handshake code; `common/e2ee.odin`
bundle code, config and key store) and can run in parallel; whichever merges second takes the
next protocol number.

## 10. Follow-ups (file after the round)

- Hybrid signatures (Ed25519 + ML-DSA-65) for the long-lived trust anchors first: key bundles
  and member log entries, where a later forgery would matter most.
- A direct message sender chain, if the 2.2 KB per direct message (5.3) matters for storage.
- An operator tool to delete encrypted history sealed before the upgrade (6.4).

## 11. Risks

- **Odin's ML-KEM.** It is new in `core:crypto`. Q3's vectors check it against an independent
  implementation and NIST's vectors; a pinned Odin update reruns them.
- **Size on the control channel.** A 100-member SenderKey or VoiceKey upload is about 120 KB on
  the reliable control channel, behind which chat waits. Q0/Q4 measure send-to-echo latency
  during one.
- **UI thread.** A 100-wrap seal is about 8 ms on the workstation; slower machines may exceed a
  frame (5.4).
- **Storage.** A fully active 100-member encrypted room stores about 12 MB of key envelopes per
  epoch instead of 0.6 MB; direct messages grow by about 2.2 KB each.
- **Downgrade by the server.** A server that hides a peer's v2 bundle makes that peer look
  keyless (PQ1): the peer gets no wrap, never an X25519-only one. Pins already holding an
  ML-KEM key cannot be downgraded (4.4).
