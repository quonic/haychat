# End-to-End Encryption Measurements

What HayChat's encryption costs in CPU time, bytes and latency, measured with the tools that the
post-quantum round (#243, design `docs/plan/2026-12-04-post-quantum.md`, section 7) added in Q0
(#244). Later packages run the same tools and record their numbers next to the baseline, so
before and after can be compared row by row against the budgets in the design's section 7.1.

## Tools

| Tool | What it measures | How to run it |
| --- | --- | --- |
| `common.testCryptoBench` | µs per operation and bytes: the transport handshake's client and server halves, bundle signing and verification, sealing, opening and the server's check of every envelope kind at 2, 10, 50 and 100 wraps, and opening a 50-message direct history page | `HAYCHAT_CRYPTO_BENCH=1 odin test common -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=common.testCryptoBench` |
| `client.testKeyStoreBench` | Key store save (encode, write, rename), encode alone and load with 100 and 1000 pins. Since Q2 (#246) it runs the real format 5 code: pins without an ML-KEM digest (what a format 4 file holds) and pins with one, plus "Fill", parsing and checking every pin's ML-KEM key against its digest as a sign-in's fetch does (the baseline below projected format 5 with full keys) | `HAYCHAT_CRYPTO_BENCH=1 odin test client -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=client.testKeyStoreBench` |
| `common.testCryptoSizes` | The exact encoded sizes of the handshake packets, the key bundle and the envelopes. It always runs (in `./check.sh` and CI), so a layout change that grows them fails | `odin test common -define:ODIN_TEST_NAMES=common.testCryptoSizes` |
| `dev/e2ee-measure.sh` | Live: reconnects, direct messages, an encrypted Full history room, encrypted voice, database sizes (see [testing-harness.md](testing-harness.md#e2ee-measurements)) | `./dev.sh live --e2ee-measure` |

The bench tests print Markdown table rows prefixed `[crypto-bench]` or `[keystore-bench]`; they
warn when they were not built with `-o:speed`. Both are table-driven: a later package adds its
v2 or v5 rows to the same table, so one run prints both versions. Timing is never checked in
CI; sizes are.

`dev/e2ee-measure.sh` builds the server and the clients `-o:speed` in a throwaway pod, runs
every client as a headless process on the same host, and counts bytes with the harness's
`net-stats` (the payloads handed to ENet, without ENet, UDP or IP headers, except where a row
says "wire"). Counts: `HAYCHAT_E2EE_MEASURE_RECONNECTS` (50), `_DMS` (500), `_MEMBERS` (30),
`_VOICE` (5).

## Baseline

`main` at b31da04 (protocol 37, migration 20, transport v4, SealedEnvelope v1), 2026-12-04.

- **Machine:** AMD Ryzen Threadripper 7960X (24 cores, 48 logical CPUs), 125 GiB, Fedora 45,
  Linux 7.3.6-300.fc45.x86_64. The bench tests ran on the host; the live run ran in the dev image
  (Fedora 44) under podman on the same host, server, PostgreSQL and every client together.
- **Odin:** dev-2026-12-nightly:709b1cf (the pin in `dev/toolchain.env`), everything built
  `-o:speed`.
- **Windows (runepad-win):** not run. The VM was shut off on 2026-12-04, and it is another
  project's CI runner, so it was not started for this. Both bench tests compile for Windows
  (`odin test common` and `odin test client` with `-target:windows_amd64 -build-mode:obj`); run them
  there with the same commands when the VM is up, and record the numbers here.

### Crypto bench

`common.testCryptoBench`. "Server check" is what the server does with an envelope it stores
(structure and the sender's signature: `verifyDirectMessageEnvelope`, `decodeSealedEnvelope` with
`verifySealedEnvelopeSignature`, `verifyVoiceKeyEnvelope`); "open" runs as one recipient,
the last one of the wraps. Bytes are the envelope, or for the handshake the packets that side
sends.

| Group | Operation | Version | Wraps | Iterations | µs/op | Bytes |
| --- | --- | --- | --- | --- | --- | --- |
| handshake | client half | v4 | - | 2000 | 190.3 | 314 |
| handshake | server half | v4 | - | 2000 | 190.4 | 352 |
| bundle | sign | v1 | - | 2000 | 120.0 | 146 |
| bundle | verify | v1 | - | 2000 | 99.7 | 206 |
| envelope DirectMessage | seal | v1 | 2 | 2000 | 192.9 | 512 |
| envelope DirectMessage | open | v1 | 2 | 2000 | 103.9 | 512 |
| envelope DirectMessage | server check | v1 | 2 | 2000 | 60.2 | 512 |
| envelope SenderKey | seal | v1 | 2 | 1000 | 167.6 | 512 |
| envelope SenderKey | seal | v1 | 10 | 500 | 492.8 | 960 |
| envelope SenderKey | seal | v1 | 50 | 200 | 2141.3 | 3200 |
| envelope SenderKey | seal | v1 | 100 | 100 | 4162.3 | 6000 |
| envelope SenderKey | open | v1 | 2 | 2000 | 110.8 | 512 |
| envelope SenderKey | open | v1 | 10 | 2000 | 114.1 | 960 |
| envelope SenderKey | open | v1 | 50 | 2000 | 107.6 | 3200 |
| envelope SenderKey | open | v1 | 100 | 2000 | 115.0 | 6000 |
| envelope SenderKey | server check | v1 | 100 | 2000 | 72.6 | 6000 |
| envelope RoomKeyForward | seal | v1 | 1 | 2000 | 124.7 | 456 |
| envelope RoomKeyForward | open | v1 | 1 | 2000 | 104.1 | 456 |
| envelope VoiceKey | seal | v1 | 2 | 1000 | 164.4 | 512 |
| envelope VoiceKey | seal | v1 | 10 | 500 | 490.5 | 960 |
| envelope VoiceKey | seal | v1 | 50 | 200 | 2150.9 | 3200 |
| envelope VoiceKey | seal | v1 | 100 | 100 | 4179.5 | 6000 |
| envelope VoiceKey | open | v1 | 2 | 2000 | 103.8 | 512 |
| envelope VoiceKey | open | v1 | 10 | 2000 | 102.1 | 960 |
| envelope VoiceKey | open | v1 | 50 | 2000 | 107.6 | 3200 |
| envelope VoiceKey | open | v1 | 100 | 2000 | 113.4 | 6000 |
| envelope VoiceKey | server check | v1 | 100 | 2000 | 73.4 | 6000 |
| history | open 50 direct messages | v1 | 2 | 100 | 5185.0 | 25600 |

A first run on the same machine was within 8 % of every row (most within 3 %).

- The two handshake halves cost the same because they do the same work: one X25519 key
  generation, one Ed25519 signature, one Ed25519 verification and one X25519 shared secret each,
  plus CBOR and HKDF.
- Sealing costs about 40 µs per wrap (one X25519 per recipient) on top of about 85 µs (the
  signature and the AEAD), so a SenderKey or VoiceKey for 100 recipients takes about 4.2 ms. The
  client seals SenderKey and RoomKeyForward envelopes on the UI thread (`client/room_chains.odin`),
  and VoiceKeys in the voice e2ee code's UI thread half (`client/voice_e2ee.odin`).
- Opening does not depend on the number of wraps (one signature check, one X25519, one AEAD):
  about 105 µs. Opening a 50-message direct history page is 50 opens, about 5.2 ms.
- Bundle verification includes a full X25519 scalar multiplication (the small-order check), so it
  costs nearly as much as an open.

### Sizes

`common.testCryptoSizes` pins these; every one is checked in CI.

| What | Bytes |
| --- | --- |
| ClientHello packet | 173 |
| ServerHello packet | 256 |
| ServerAuthChallenge packet | 96 |
| ClientAuthRequest packet | 141 |
| Bundle signed bytes | 102 |
| `ClientPublishEncryptionKey` payload | 146 |
| `UserKeyBundle` (CBOR, as in `ServerUserKeys`) | 206 |
| SealedEnvelope v1, SenderKey or VoiceKey, 1 / 2 / 10 / 100 wraps | 456 / 512 / 960 / 6000 |
| SealedEnvelope v1, DirectMessage (2 wraps) | 512 |
| SealedEnvelope v1, RoomKeyForward (1 wrap) | 456 |
| `ClientRoomKeyEnvelope` with 100 wraps, as a sealed control packet | 6219 |

A v1 envelope is 400 + 56 × wraps bytes for a plaintext that pads to 256 bytes.

### Key store

`client.testKeyStoreBench`, 20 iterations each, in the system's temporary directory, which is a
tmpfs on this machine, so the write costs less than it would on a disk. Format 5 is a projection
of design 4.4, not Q2's code.

| Format | Pins | File bytes | Save ms | Encode ms | Load ms |
| --- | --- | --- | --- | --- | --- |
| 4 | 100 | 31278 | 0.40 | 0.37 | 0.14 |
| 4 | 1000 | 312080 | 3.97 | 3.74 | 1.60 |
| 5 (projected) | 100 | 272815 | 3.80 | 3.63 | 1.45 |
| 5 (projected) | 1000 | 2728017 | 37.70 | 36.53 | 14.26 |

**PQ6:** a format 5 save with 1000 pins takes about 38 ms, over the 20 ms budget, so by PQ6 Q2
pins a digest of the ML-KEM key instead of the full key, or encodes the key store some other way.
Almost all of a save is building and encoding the pretty-printed JSON (36.5 of 37.7 ms); the
write and rename are about 1 ms (on tmpfs). The format 4 file grows 312 bytes per pin, the projected
format 5 file 2728 bytes per pin, almost all of it the hex-encoded 1184-byte key.

### Live

`./dev.sh live --e2ee-measure` with the default counts. Every client and the server are on one
host, so network time is loopback only.

**Reconnects (50 of A):**

| What | Value |
| --- | --- |
| Request to `connected` (ENet connect, handshake v4, sign-in) | p50 30.88 ms, p95 31.10 ms, max 31.21 ms, mean 30.89 ms |
| Control bytes of one sign-in, handshake and the lists after it (2 s) | sent 1586 in 9 packets, received 2570 in 9 packets |
| The same on the wire (ENet's host totals, with its headers and acknowledgements) | sent 1906 in 23 packets, received 2872 in 24 packets |

The handshake itself is about 0.4 ms of CPU; the rest of the 31 ms is the ENet connect and the
client's and server's polling.

**Direct messages (500 encrypted, A to B, 20 ms apart):**

| What | Value |
| --- | --- |
| Send to echo (sealed, stored, delivered back and opened) | p50 6.03 ms, p95 11.09 ms, max 11.55 ms, mean 8.12 ms |
| Control bytes A sent per message | 745 (a 512-byte envelope plus the packet, its fields and the transport seal) |
| History load in a fresh process (B): 501 messages in 11 pages | 298.3 ms in all, first page 28.5 ms, p50 28.5 ms, p95 29.3 ms, mean 27.1 ms per page |
| Control bytes B received for the history | 531324 (about 1060 per message) |

A page of 50 is about 28 ms, of which about 5 ms is opening the envelopes (the bench's
history row); the rest is the request, the database and the client applying the page.

**Encrypted Full history room (30 members):** A adds a newcomer (a signed Add, forwarding every
chain it holds from before the Add), then sends a message; seven other members had written
first, so the newcomer is forwarded eight chains. The times come from the clients' own
timestamps (`line-times`).

| What | Value |
| --- | --- |
| Add requested to A holding the verified log entry | 11.7 ms |
| A's send to each of the 30 members reading the message | min 14.2, p50 17.4, mean 17.8, max 21.8 ms |
| Add to every member reading the message (the two above, to the last reader) | 33.5 ms |
| Control bytes received by each of the 28 other existing members | 4096 each |
| Control bytes received by the newcomer | 21681 (the log, eight forwarded chains, the message) |
| Control bytes sent and received by A | 8927 sent, 5764 received |
| Server CPU for the step | 30 ms |

**Encrypted voice (5 participants):** A speaks a tone; each other participant joins in turn. The
join times come from a second run (`HAYCHAT_E2EE_MEASURE_MEMBERS=8`, the voice step unchanged)
after a fix to the script's check; the rotation bytes were the same in both runs.
Encryption adds no measurable time to a join: both are dominated by the jitter buffer's
playout delay (76 ms in the one `voice-stats` read of it).

| What | Value |
| --- | --- |
| Join request to the first decoded frame, encrypted room | min 87.9, p50 88.2, mean 90.6, max 93.7 ms (4 joiners) |
| The same, unencrypted room | min 86.4, p50 91.5, mean 95.3, max 106.8 ms (4 joiners) |
| Key rotation (A rotating every 2 s for 10 s, 6 rotations, over an idle 10 s) | A sent 869 control bytes per rotation; each listener received 878 |

A VoiceKey for 4 recipients is a 624-byte envelope; the rest is the control packet around it.

**Database after the run:**

| Table | Rows | Envelope bytes | Average | Table size |
| --- | --- | --- | --- | --- |
| `room_key_envelopes` | 15 | 19440 | 1296 | 120 kB |
| `direct_messages` | 501 | 256512 | 512 | 512 kB |

### For the post-quantum packages

- **Q1 (transport v5):** nothing limits the size of the first packet (Q1 added the bound: see
  [Q1 (transport v5)](#q1-transport-v5) below). The ClientHello travels as
  a reliable ENet packet on the control channel after ENet's own connect; ENet fragments a
  reliable packet larger than its MTU (1392 bytes, so a ClientHello of about 1.36 KB becomes two
  fragments) up to its 32 MiB maximum, and the server's network thread copies any packet into
  the router's queue without a size check of its own. A larger ClientHello costs one more UDP
  datagram, not a protocol change.
- **Q3 (envelope v2):** SenderKey and VoiceKey envelopes are sealed on the client's UI thread;
  100 wraps take 4.2 ms today, against the 16 ms budget for v2 (7.6 ms with v2: see
  [Q3](#q3-envelope-v2) below).
- **Q2 (bundle v2):** see PQ6 above, and [Q2](#q2-key-bundle-v2) below.

## Q1 (transport v5)

Protocol 38 (#245): the hybrid X25519 + ML-KEM-768 handshake, 2026-12-04, on the same machine
and Odin as the baseline. The v4 handshake's code is gone, so the v4 numbers below come from
running the baseline commit (`pq-baseline`, 33a0e4c) again in the same session, one run after
the other: the bench twice each, the live reconnects once each.

### Handshake CPU

`common.testCryptoBench`, 2000 iterations per row, two runs each. Bytes are the packets that
side sends (ClientHello and ClientAuthRequest; ServerHello and ServerAuthChallenge).

| Operation | v4 µs/op (runs 1, 2) | v5 µs/op (runs 1, 2) | Change | v4 bytes | v5 bytes |
| --- | --- | --- | --- | --- | --- |
| handshake client half | 185.0, 186.0 | 274.9, 273.0 | +88 µs | 314 | 1521 |
| handshake server half | 189.6, 187.8 | 230.5, 232.9 | +43 µs | 352 | 1464 |

The client adds an ML-KEM-768 key generation (about 37 µs) and a decapsulation (about 44 µs),
the server a key parse and an encapsulation (about 39 µs), as the design's section 3 estimated.
The bench's other rows (bundles, envelopes, history) do not touch the transport and stayed
within 6 % of the same session's v4 run (run to run noise; the baseline saw up to 8 %).

**Budget (at most +0.5 ms per side): holds**, with +0.09 ms on the client and +0.04 ms on the
server.

### Sizes

`common.testCryptoSizes`:

| What | v4 bytes | v5 bytes |
| --- | --- | --- |
| ClientHello packet | 173 | 1380 |
| ServerHello packet | 256 | 1368 |
| ServerAuthChallenge packet | 96 | 96 |
| ClientAuthRequest packet | 141 | 141 |

Each grows by its ML-KEM field (1184 or 1088 bytes), the field's CBOR name and byte string
header, and one byte of the outer packet's length. With a 32-byte name the ClientHello is under
1.5 KB; the router now refuses any packet over `PRE_AUTH_PACKET_MAX_BYTES` (4096 bytes) from a
peer that has no session keys, before decoding it.

### Reconnects

`dev/e2ee-measure.sh`'s reconnect step (50 reconnects of A; the other steps shrunk with
`HAYCHAT_E2EE_MEASURE_DMS=5`, `_MEMBERS=3`, `_VOICE=2`), v4 and v5 in the same session:

| What | v4 | v5 |
| --- | --- | --- |
| Request to `connected` | p50 30.97 ms, p95 36.43 ms, max 38.32 ms, mean 32.19 ms | p50 30.86 ms, p95 30.99 ms, max 36.32 ms, mean 30.98 ms |
| Control bytes of one sign-in (2 s) | sent 1586 in 9 packets, received 2570 in 9 packets | sent 2793 in 9 packets, received 3682 in 9 packets |
| On the wire (ENet's host totals) | sent 1906 in 23 packets, received 2872 in 24 packets | sent 3169 in 25 packets, received 4038 in 25 packets |

The baseline's run earlier that day had a p50 of 30.88 ms. The connect time is the ENet connect
and both sides' polling; the handshake's extra 0.13 ms of CPU does not show in it. ENet sends
the ClientHello and the ServerHello as two fragments each, one more datagram per direction.

**Budget (connect to `ServerAuthSuccess` within +5 %): holds**: the p50 moved by −0.4 %
against the same session's v4 run and −0.1 % against the baseline.

The live run's other steps (direct messages, the room, voice) do not use the handshake and are
not compared here; Q4 measures them again at full size.

## Q2 (key bundle v2)

Branch `pq-bundle` on `pq-baseline` (33a0e4c), protocol 39, migration 21, 2026-12-04 (#246): the
encryption key bundle carries an ML-KEM-768 public key, and the key store (format 5) pins its
SHA-256 (PQ6's fallback). Same machine and Odin as the baseline. The bench tests ran on the host,
this branch and an export of the baseline commit one after the other, at a load average of
about 4 (other work on the host); the live run used reduced counts
(`HAYCHAT_E2EE_MEASURE_RECONNECTS=20`, `_DMS=20`, `_MEMBERS=4`, `_VOICE=2`), so only its
reconnect step compares with the baseline's.

### Crypto bench (Q2)

| Group | Operation | Version | Wraps | Iterations | µs/op | Bytes |
| --- | --- | --- | --- | --- | --- | --- |
| bundle | sign | v1 | - | 2000 | 119.0 | 146 |
| bundle | verify | v1 | - | 2000 | 98.6 | 206 |
| bundle | sign | v2 | - | 2000 | 126.0 | 1360 |
| bundle | verify | v2 | - | 2000 | 104.6 | 1420 |
| bundle | ML-KEM key from seed | v2 | - | 2000 | 36.4 | 64 |
| bundle | pin ML-KEM key | v2 | - | 2000 | 6.3 | 1184 |

The baseline export in the same session: sign v1 121.0 µs, verify v1 97.0 µs.

- Signing and verifying a version 2 bundle costs about 6 µs more than version 1: Ed25519 over
  1287 instead of 102 bytes, and on verification FIPS 203's modulus check of the ML-KEM key.
  Bytes are the CBOR `ClientPublishEncryptionKey` (sign) and `UserKeyBundle` (verify).
- "ML-KEM key from seed" is the client's start (`Config_ensureKEMKey`, once per run). "Pin
  ML-KEM key" is what a fetched bundle adds to an existing pin: the SHA-256 of the key, compared
  with the digest, and the parse into an `mlkem.Encapsulation_Key`.
- The handshake rows are unchanged (Q2 does not touch the transport).

### Sizes (Q2)

| What | Bytes |
| --- | --- |
| Bundle signed bytes v1 / v2 | 102 / 1287 |
| `ClientPublishEncryptionKey` payload v1 / v2 | 146 / 1360 |
| `UserKeyBundle` (CBOR, as in `ServerUserKeys`) v1 / v2 | 206 / 1420 |

### Key store (Q2)

`client.testKeyStoreBench` now runs the real format 5 code. "v1 pins" have no ML-KEM fields
(what a format 4 file holds, and what it saves as); "v2 pins" have `kem_algorithm` and
`kem_public_key_sha256`. "Fill" is parsing every pin's ML-KEM key from a bundle and checking it
against the digest, the work a sign-in's refetch of every pinned account adds.

| Format | Pins | File bytes | Save ms | Encode ms | Load ms | Fill ms |
| --- | --- | --- | --- | --- | --- | --- |
| 4 (baseline export) | 100 | 31278 | 0.41 | 0.37 | 0.14 | - |
| 5, v1 pins | 100 | 31278 | 0.41 | 0.38 | 0.18 | - |
| 5, v2 pins | 100 | 43178 | 0.58 | 0.54 | 0.24 | 0.65 |
| 4 (baseline export) | 1000 | 312080 | 3.86 | 3.75 | 1.56 | - |
| 5, v1 pins | 1000 | 312080 | 3.89 | 3.83 | 2.05 | - |
| 5, v2 pins | 1000 | 431080 | 5.79 | 5.58 | 2.97 | 6.49 |
| 5 projected with full keys (baseline export) | 1000 | 2728017 | 37.50 | 36.59 | 14.08 | - |

- **Budget (key store save, 1000 pins, at most 20 ms):** 5.8 ms, met. The digest adds 119
  bytes per pin (431 instead of 312), against 2416 for the full key.
- A first run during heavier load (a load average of about 15) gave 7.8 ms for the same save.

### Live (Q2)

**Reconnects (20 of A):**

| What | Value |
| --- | --- |
| Request to `connected` | p50 30.89 ms, p95 31.00 ms, max 31.18 ms, mean 30.91 ms (baseline p50 30.88 ms) |
| Control bytes of one sign-in, handshake and the lists after it (2 s) | sent 2802 in 9 packets, received 2570 in 9 packets (baseline: sent 1586, received 2570) |
| The same on the wire | sent 3158 in 23 packets, received 2872 in 23 packets (baseline: 1906 and 2872) |

- **Budget (connect to `ServerAuthSuccess`, within +5 %):** unchanged, met.
- A sign-in sends 1216 bytes more: the `ClientPublishEncryptionKey` grows from 146 to 1360
  bytes. Nothing else in the sign-in grows. A in this step has pinned nobody yet; a client
  that has pinned others refetches every pinned account after signing in, which now costs about
  1420 bytes per account instead of 206 (about 1.4 MB for 1000 pins, in batches of 64).
- The other steps ran with reduced counts and passed: 20 encrypted direct messages (744
  control bytes sent per message, as before: envelopes are unchanged), a 4-member Full history
  room, encrypted voice between 2 participants (join to first decoded frame 87.8 ms).

## Q3 (envelope v2)

Branch `pq-envelope` on `main` after Q2 (ed9157e), protocol 40, migration 22, 2026-12-04 (#247):
every new envelope is version 2, a signed core plus one hybrid ML-KEM-768 + X25519 wrap per
recipient, and the server delivers room key and voice key envelopes split (each recipient gets the
core and its own wrap). `HAYCHAT_CRYPTO_BENCH=1 odin test common -o:speed
-define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=common.testCryptoBench` in the dev image, same
machine as the baseline, at a load average of about 4 (other work on the host).

### Crypto bench (Q3)

The v1 rows are the same procedures as before, measured in the same run. For version 2, "open"
runs as one recipient with the core and its own wrap, as the server delivers it (a direct message:
the whole envelope), and its bytes are what that recipient downloads. "Server check" for version 2
is the structure check (`checkEnvelopeV2Structure`: every wrap's SHA-256 against the signed
directory) plus the signature check the server already ran; no ML-KEM.

| Group | Operation | Version | Wraps | Iterations | µs/op | Bytes |
| --- | --- | --- | --- | --- | --- | --- |
| envelope DirectMessage | seal | v1 | 2 | 2000 | 158.7 | 512 |
| envelope DirectMessage | seal | v2 | 2 | 2000 | 247.8 | 2769 |
| envelope DirectMessage | open | v1 | 2 | 2000 | 96.6 | 512 |
| envelope DirectMessage | open | v2 | 2 | 2000 | 141.5 | 2769 |
| envelope DirectMessage | server check | v1 | 2 | 2000 | 57.8 | 512 |
| envelope DirectMessage | server check | v2 | 2 | 2000 | 56.5 | 2769 |
| envelope SenderKey | seal | v1 | 2 | 1000 | 158.6 | 512 |
| envelope SenderKey | seal | v2 | 2 | 1000 | 227.8 | 2769 |
| envelope SenderKey | seal | v1 | 10 | 500 | 464.0 | 960 |
| envelope SenderKey | seal | v2 | 10 | 500 | 795.8 | 12241 |
| envelope SenderKey | seal | v1 | 50 | 200 | 2005.3 | 3200 |
| envelope SenderKey | seal | v2 | 50 | 200 | 3914.3 | 59601 |
| envelope SenderKey | seal | v1 | 100 | 100 | 3963.9 | 6000 |
| envelope SenderKey | seal | v2 | 100 | 100 | 7646.0 | 118801 |
| envelope SenderKey | open | v1 | 2 | 2000 | 97.4 | 512 |
| envelope SenderKey | open | v2 | 2 | 2000 | 138.9 | 1625 |
| envelope SenderKey | open | v1 | 10 | 2000 | 94.5 | 960 |
| envelope SenderKey | open | v2 | 10 | 2000 | 139.2 | 1945 |
| envelope SenderKey | open | v1 | 50 | 2000 | 104.2 | 3200 |
| envelope SenderKey | open | v2 | 50 | 2000 | 145.5 | 3545 |
| envelope SenderKey | open | v1 | 100 | 2000 | 110.0 | 6000 |
| envelope SenderKey | open | v2 | 100 | 2000 | 150.2 | 5545 |
| envelope SenderKey | server check | v1 | 100 | 2000 | 66.9 | 6000 |
| envelope SenderKey | server check | v2 | 100 | 2000 | 130.8 | 118801 |
| envelope RoomKeyForward | seal | v1 | 1 | 2000 | 117.1 | 456 |
| envelope RoomKeyForward | seal | v2 | 1 | 2000 | 153.5 | 1585 |
| envelope RoomKeyForward | open | v1 | 1 | 2000 | 94.3 | 456 |
| envelope RoomKeyForward | open | v2 | 1 | 2000 | 137.1 | 1585 |
| envelope VoiceKey | seal | v1 | 2 | 1000 | 157.9 | 512 |
| envelope VoiceKey | seal | v2 | 2 | 1000 | 225.2 | 2769 |
| envelope VoiceKey | seal | v1 | 10 | 500 | 468.8 | 960 |
| envelope VoiceKey | seal | v2 | 10 | 500 | 801.0 | 12241 |
| envelope VoiceKey | seal | v1 | 50 | 200 | 2013.1 | 3200 |
| envelope VoiceKey | seal | v2 | 50 | 200 | 3815.2 | 59601 |
| envelope VoiceKey | seal | v1 | 100 | 100 | 3885.7 | 6000 |
| envelope VoiceKey | seal | v2 | 100 | 100 | 7480.4 | 118801 |
| envelope VoiceKey | open | v1 | 2 | 2000 | 97.1 | 512 |
| envelope VoiceKey | open | v2 | 2 | 2000 | 138.5 | 1625 |
| envelope VoiceKey | open | v1 | 10 | 2000 | 95.5 | 960 |
| envelope VoiceKey | open | v2 | 10 | 2000 | 139.5 | 1945 |
| envelope VoiceKey | open | v1 | 50 | 2000 | 100.0 | 3200 |
| envelope VoiceKey | open | v2 | 50 | 2000 | 144.7 | 3545 |
| envelope VoiceKey | open | v1 | 100 | 2000 | 108.8 | 6000 |
| envelope VoiceKey | open | v2 | 100 | 2000 | 153.9 | 5545 |
| envelope VoiceKey | server check | v1 | 100 | 2000 | 69.7 | 6000 |
| envelope VoiceKey | server check | v2 | 100 | 2000 | 132.3 | 118801 |
| history | open 50 direct messages | v1 | 2 | 100 | 4841.4 | 25600 |
| history | open 50 direct messages | v2 | 2 | 100 | 6901.0 | 138450 |

- **Budget (SenderKey or VoiceKey seal, 100 wraps, on the UI thread, under 16 ms):** 7.6 ms
  (SenderKey) and 7.5 ms (VoiceKey), met, so sealing stays on the UI thread (5.4). A hybrid wrap
  costs about 75 µs (an ML-KEM-768 encapsulation and an X25519) against 40 µs for version 1.
- **Budget (direct message seal or open, at most +0.2 ms):** seal +89 µs, open +45 µs (one
  decapsulation), met.
- **Budget (a 50-message direct history page, at most +5 ms):** +2.1 ms, met.
- The server's check of a 100-wrap envelope takes 131 µs instead of 67 µs: hashing the 114 KB of
  wraps. It runs on the router thread once per upload, not per recipient.
- Opening does not depend on the number of wraps: about 140 µs against 97 µs.

### Sizes (Q3)

`common.testCryptoSizes` pins these. A version 2 envelope is `401 + 1184 × wraps` bytes whole and
`1545 + 40 × wraps` for one recipient (the core with its directory, plus 1144 bytes of its own
wrap), for a plaintext that pads to 256 bytes; version 1 is `400 + 56 × wraps`.

| What | v1 | v2 whole | v2, what one recipient downloads |
| --- | --- | --- | --- |
| DirectMessage (2 wraps) | 512 | 2769 | 2769 (both sides keep it all) |
| RoomKeyForward (1 wrap) | 456 | 1585 | 1585 |
| SenderKey or VoiceKey, 1 wrap | 456 | 1585 | 1585 |
| SenderKey or VoiceKey, 2 wraps | 512 | 2769 | 1625 |
| SenderKey or VoiceKey, 10 wraps | 960 | 12241 | 1945 |
| SenderKey or VoiceKey, 50 wraps | 3200 | 59601 | 3545 |
| SenderKey or VoiceKey, 100 wraps | 6000 | 118801 | 5545 |
| `ClientRoomKeyEnvelope` with 100 wraps, as a sealed control packet | 6219 | 119028 | - |

- **Budget (what one recipient downloads per chain or voice key, at most 1.1 × v1):** 0.92 × at
  100 wraps and 1.11 × at 50 (the crossing is at 52 wraps); below that the ratio is larger,
  2.0 × at 10 wraps and 3.2 × at 2, because one ML-KEM ciphertext (1088 bytes) is already twice
  a whole small version 1 envelope. The design's own table (section 2) expects about 1.9 KB at
  10 recipients, which is what this is: the budget holds for large rooms, where the bytes add up,
  and small rooms pay at most about 1.6 KB more per chain or voice key.
- The uploader sends the whole envelope once: about 116 KB for 100 recipients, on the reliable
  control channel (no post-authentication size limit applies there; ENet fragments it).
- Storage per chain: the core (`145 + 40 × wraps` bytes plus the padded plaintext) in
  `room_key_envelopes.envelope` and 1144 bytes per recipient in `room_key_envelope_wraps`.
