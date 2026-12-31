# End-to-End Encryption Measurements

What HayChat's encryption costs in CPU time, bytes and latency, measured with the tools that the
post-quantum round (#243, design `docs/plan/2026-12-04-post-quantum.md`, section 7) added in Q0
(#244). Later packages run the same tools and record their numbers next to the baseline, so
before and after can be compared row by row against the budgets in the design's section 7.1.
The round's result, every budget with its outcome, is [After (protocol 40)](#after-protocol-40)
(Q4, #248); the Q1 to Q3 sections are what each package measured when it merged. What new messages
use today is envelope version 3: [F0](#f0-envelope-v3).

## Tools

| Tool | What it measures | How to run it |
| --- | --- | --- |
| `common.testCryptoBench` | µs per operation and bytes: the transport handshake's client and server halves, bundle signing and verification, sealing, opening and the server's check of every envelope kind at 2, 10, 50 and 100 wraps, and opening a 50-message direct history page | `HAYCHAT_CRYPTO_BENCH=1 odin test common -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=common.testCryptoBench` |
| `client.testKeyStoreBench` | Key store save (encode, write, rename), encode alone and load with 100 and 1000 pins. It runs the real code of the current format (5 since Q2, #246; 7 since protocol 50, #86): pins without an ML-KEM digest (what a format 4 file holds) and pins with one, plus "Fill", parsing and checking every pin's ML-KEM key against its digest as a sign-in's fetch does (the baseline below projected format 5 with full keys) | `HAYCHAT_CRYPTO_BENCH=1 odin test client -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=client.testKeyStoreBench` |
| `common.testCryptoSizes` | The exact encoded sizes of the handshake packets, the key bundle and the envelopes. It always runs (in `./check.sh` and CI), so a layout change that grows them fails | `odin test common -define:ODIN_TEST_NAMES=common.testCryptoSizes` |
| `dev/e2ee-measure.sh` | Live: reconnects, direct messages, an encrypted Full history room, encrypted voice, database sizes (see [testing-harness.md](testing-harness.md#e2ee-measurements)) | `./dev.sh live --e2ee-measure` |
| `dev/e2ee-signin-measure.sh` | Live: the bytes of a sign-in with 100 and 1000 pinned contacts, against the same sign-in with none (#259) | The same command runs it last; alone: `HAYCHAT_E2EE_MEASURE_ONLY=sign-in ./dev.sh live --e2ee-measure` |
| `client.testMessageCacheBench` | The message cache (#85) with 1000, 10,000 and 100,000 messages in one room: reading the file, a page from it and the same page without it, an append, writing the file anew. Set `TMPDIR` to a directory on a real disk, or the fsyncs cost nothing | `HAYCHAT_CRYPTO_BENCH=1 TMPDIR=/var/tmp odin test client -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=client.testMessageCacheBench` |
| `client.testKeyBackupMessagesBench` | The same messages in a key backup (#85, F1b): export, opening, restoring, "Only add the messages this computer lacks", and the memory for them | As above with `-define:ODIN_TEST_NAMES=client.testKeyBackupMessagesBench` |
| `dev/message-cache-measure.sh` | Live: starting the client and showing a room's first page with 0, 60 and 100,000 cached messages (#85) | The same command as `dev/e2ee-measure.sh`; alone: `HAYCHAT_E2EE_MEASURE_ONLY=message-cache ./dev.sh live --e2ee-measure` |
| `dev/message-sync-measure.sh` | Live: the first sync of 10,000 room messages and 2000 direct ones, the bytes of a sign-in with nothing new, and of a page of a direct conversation, each beside a client that does not sync (#85) | The same command as `dev/e2ee-measure.sh`; alone: `HAYCHAT_E2EE_MEASURE_ONLY=message-sync ./dev.sh live --e2ee-measure` |
| `dev/key-forwards-measure.sh` | Live: joining an encrypted Full history room with 200 and 1000 sender chains, and a second device of an account (#79) | `HAYCHAT_E2EE_MEASURE_ONLY=key-forwards ./dev.sh live --e2ee-measure`; it does not run without that |

The bench tests print Markdown table rows prefixed `[crypto-bench]` or `[keystore-bench]`; they
warn when they were not built with `-o:speed`. Both are table-driven: a later package adds its
v2 or v5 rows to the same table, so one run prints both versions. Timing is never checked in
CI; sizes are.

`dev/e2ee-measure.sh` builds the server and the clients `-o:speed` in a throwaway pod, runs
every client as a headless process on the same host, and counts bytes with the harness's
`net-stats` (the payloads handed to ENet, without ENet, UDP or IP headers, except where a row
says "wire"). Counts: `HAYCHAT_E2EE_MEASURE_RECONNECTS` (50), `_DMS` (500), `_MEMBERS` (30),
`_VOICE` (5), and `_PINS` ("100 1000") for `dev/e2ee-signin-measure.sh`.

## Baseline

`main` at b31da04 (protocol 37, migration 20, transport v4, SealedEnvelope v1), 2026-12-04.

- **Machine:** AMD Ryzen Threadripper 7960X (24 cores, 48 logical CPUs), 125 GiB, Fedora 45,
  Linux 7.3.6-300.fc45.x86_64. The bench tests ran on the host; the live run ran in the dev image
  (Fedora 44) under podman on the same host, server, PostgreSQL and every client together.
- **Odin:** dev-2026-12-nightly:709b1cf (the pin in `dev/toolchain.env`), everything built
  `-o:speed`.
- **Windows:** not run for the baseline. It was measured later, see
  [Windows (protocol 44)](#windows-protocol-44).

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

## After (protocol 40)

`main` at adab45c with Q4's measurement script (protocol 40, migration 22: transport v5, key
bundle v2, SealedEnvelope v2), 2026-12-04, #248. Every post-quantum package has merged; this is
design 7.4, the same tools as the [Baseline](#baseline) on the same machine.

- **Machine and Odin:** as the baseline (Threadripper 7960X, Fedora 45 host, Odin
  dev-2026-12-nightly:709b1cf, everything `-o:speed`). Unlike the baseline, the bench tests ran
  in the dev image (Fedora 44) under podman, as Q3's did; their version 1 rows, measured in the
  same run, match the baseline's within its own run-to-run noise.
- **Runs:** both bench tests twice, at a load average of 3.3 and then 0.7. The live script
  three times with the default counts: once on this branch, then the baseline commit
  (`pq-baseline`, 33a0e4c, an export run with `./dev.sh live --e2ee-measure`) and this branch
  again, one right after the other. Live "baseline" columns below are that same-session run of
  33a0e4c; it matched the morning's baseline within 3 % on the reconnect, direct message and
  voice times and within 2 bytes on every count (the room step's times vary more between runs:
  its Add took 11.7 ms in the morning and 6.7 ms here).
- **Windows** was not measured in this round, but afterwards in a VM:
  [Windows (protocol 44)](#windows-protocol-44).

### Budgets

Design 7.1. "Change" is after minus baseline; µs from the bench, ms from the live script.

| Budget | Limit | Baseline | After (runs 1, 2) | Change | Result |
| --- | --- | --- | --- | --- | --- |
| Handshake CPU, client half | at most +0.5 ms | 190.3 µs (v4) | 264.7, 260.8 µs (v5) | +72 µs | met |
| Handshake CPU, server half | at most +0.5 ms | 190.4 µs (v4) | 224.8, 215.9 µs (v5) | +30 µs | met |
| Connect to `connected` (reconnect, p50) | within +5 % | 30.88 ms | 30.90, 30.92 ms | +0.1 % | met |
| Direct message seal | at most +0.2 ms | 159.6, 164.4 µs (v1) | 250.1, 256.6 µs (v2) | +91 µs | met |
| Direct message open | at most +0.2 ms | 98.1, 95.6 µs (v1) | 138.6, 135.9 µs (v2) | +40 µs | met |
| Opening a 50-message direct history page | at most +5 ms | 5.10, 4.97 ms (v1) | 7.19, 6.97 ms (v2) | +2.0 ms | met (see below for the live page load) |
| SenderKey seal, 100 wraps (UI thread) | under 16 ms | 4.05, 3.89 ms (v1) | 7.78, 7.63 ms (v2) | +3.7 ms | met, on Windows too (9.3 ms) |
| VoiceKey seal, 100 wraps (UI thread) | under 16 ms | 3.95, 3.89 ms (v1) | 7.69, 7.64 ms (v2) | +3.7 ms | met, on Windows too (9.3 ms) |
| One recipient's download per chain or voice key, 100 wraps | at most 1.1 × v1 | 6000 B | 5545 B | 0.92 × | met |
| The same, 50 wraps | at most 1.1 × v1 | 3200 B | 3545 B | 1.11 × | missed by 1 % (the crossing is at 52 wraps), with the small rooms |
| The same, 10 wraps | at most 1.1 × v1 | 960 B | 1945 B | 2.03 × | **missed, accepted by the lead** |
| The same, 2 wraps | at most 1.1 × v1 | 512 B | 1625 B | 3.17 × | **missed, accepted by the lead** |
| Encrypted voice join to first decoded frame (p50, 4 joiners) | within +50 ms | 88.4 ms | 88.5, 92.9 ms | +0.1, +4.5 ms | met |
| Room message send, voice and video frames | unchanged (PQ9) | send to read p50 19.4 ms | 21.1, 12.9 ms | noise | met: no code on these paths changed |
| Key store save, 1000 pins | at most 20 ms | 3.97 ms (format 4) | 6.25, 6.41 ms (format 5, v2 pins) | +2.4 ms | met |

The v1 seal and open rows are from the same runs as v2 (the baseline's own host run gave 192.9
and 103.9 µs, so the change against it is smaller still). The handshake baseline is the
baseline's v4 row, since v4 is gone from the code; Q1 measured both in one session (+88 and +43
µs).

- **Per-recipient download in small rooms: missed, accepted by the lead.** Below about 52
  wraps a version 2 envelope costs one recipient more than a whole version 1 envelope, because
  one ML-KEM-768 ciphertext (1088 bytes) is larger than a small version 1 envelope: 2.0 × at
  10 wraps and 3.2 × at 2. Design section 2's own size table predicted it (about 1.9 KB at 10
  recipients). Small rooms pay at most about 1.6 KB more per chain or voice key; large rooms,
  where the bytes add up, are at or under v1. Live: each of 4 voice listeners received 1967
  bytes per key rotation instead of 878 (2.2 ×), and each existing member of the 30-member
  room 5985 instead of 4094 bytes for the Add step (1.5 ×, of which about 1.2 KB is the
  newcomer's larger key bundle, see below).
- **The live history page is slower than its CPU budget.** The bench's open of 50 messages,
  which is what the budget names, grew by 2.0 ms. The live load of a page, request to
  everything applied, grew more: p50 27.9 to 40.0 and 41.8 ms per page (+12 to +14 ms, +45 %),
  and 501 messages from 283 to 412 and 425 ms. The rest is bytes: a page is about 138 KB
  instead of 26 KB (2769 instead of 512 bytes per envelope) on the reliable control channel, at
  ENet's window and both sides' polling. Shrinking direct message envelopes (a direct message
  sender chain, a follow-up) is what would bring it back; neither the router nor the database
  changed.
- **Seal time on the UI thread:** 7.6 to 7.8 ms for 100 recipients, half a 60 Hz frame on this
  machine, so sealing stays on the UI thread (design 5.4); on Windows it is 9.3 ms. A slower machine
  could exceed a frame; the client seals once per chain or voice key generation, not
  per message.

### Bytes per session

`net-stats` (control channel payloads; "wire" is ENet's host totals with its headers and
acknowledgements). Same-session baseline and after; the two after runs gave the same bytes.

| What | Baseline | After | Change |
| --- | --- | --- | --- |
| One sign-in, handshake and the lists after it (2 s), sent | 1586 B in 9 packets | 4009 B in 9 packets | +2423 B: the ClientHello +1207 (Q1) and `ClientPublishEncryptionKey` +1214 (Q2), and their length bytes |
| The same, received | 2570 B in 9 packets | 3682 B in 9 packets | +1112 B: ServerHello (Q1) |
| The same on the wire, sent / received | 1896 B in 22 / 2860 B in 21 datagrams | 4429 B in 25 / 4048 B in 26, and 4431 in 26 / 4046 in 25 | about +2530 / +1190 B, 3 to 5 more datagrams each way (ENet fragments and their acknowledgements) |
| One encrypted direct message, sent by A | 745 B | 3002 B | 4.0 × |
| A fresh client's history of 501 direct messages, received | 531 319 B (1060 per message) | 1 662 129 B (3318 per message) | 3.1 × |
| 30-member room, Add step: each of the 28 other existing members, received | 4094 B | 5985 B | 1.46 × |
| The same: the newcomer, received (the log, 8 forwarded chains, the message) | 21 679 B | 65 517 B | 3.0 × |
| The same: A, sent / received | 8927 / 5762 B | 50 671 / 7653 B | 5.7 × / 1.3 × |
| Voice key rotation (5 participants), sent by A per rotation | 869 B | 5382 B | 6.2 × |
| The same, received by each listener per rotation | 878 B | 1967 B | 2.2 × |

- The sign-in grows by the two post-quantum fields and nothing else. This account had pinned
  nobody; a client that has pinned others refetches every pinned account's bundle after
  signing in, now 1420 bytes each instead of 206 (about 1.4 MB at 1000 pins, a follow-up: done
  in [protocol 43](#sign-in-with-pinned-contacts-protocol-43)).
- The newcomer's 44 KB more is mostly key bundles: it fetches the members' bundles to replay the
  member log (about 1.2 KB more each since Q2) and receives 8 forwarded chains of 1585 instead of
  456 bytes. A sends its new SenderKey distribution whole (30 wraps, about 36 KB) and 8 forwards.
- Time did not follow the bytes in the room step: the Add to A's verified log took 6.7 ms
  before and 13.7 and 7.1 ms after; the Add to every member reading the message 27.8 ms before
  and 36.2 and 24.2 ms after (run-to-run noise of a 30-process step on one host). Server CPU
  for the step: 30 ms before, 30 and 40 ms after.
- Encrypted direct message send to echo: p50 6.06 ms before, 6.26 and 6.24 ms after.

### Storage

The database after each live run (501 direct messages; 15 room key envelopes from the room and
voice steps).

| What | Baseline | After | Change |
| --- | --- | --- | --- |
| `direct_messages` envelope bytes, average per message | 512 | 2769 | 5.4 × |
| `direct_messages` table (with TOAST and indexes), 501 rows | 512 kB (about 1.0 KB per message) | 1832 kB (about 3.7 KB per message) | 3.6 × |
| `room_key_envelopes` envelope bytes, 15 rows | 19 440 (whole v1 envelopes) | 15 615 (cores) | 0.80 × |
| `room_key_envelope_wraps`, 240 rows | - | 274 560 | new |
| Room key envelope bytes in all | 19 440 | 290 175 | 14.9 × |
| Room key tables | 120 kB | 104 kB + 368 kB | 3.9 × |

A version 2 direct message is 2257 bytes more than a version 1 one (two 1144-byte wraps less
the 2 × 56-byte v1 wraps, plus the directory), as design section 5.3 estimated. Room key
storage grows by 1128 bytes per recipient per chain; an active 100-member room stores about
12 MB of key envelopes per epoch (design section 11).

### Bench rows (after)

Both runs, dev image. Version 1 rows are the same procedures in the same run.

| Group | Operation | Version | Wraps | µs/op run 1 | µs/op run 2 | Bytes |
| --- | --- | --- | --- | --- | --- | --- |
| handshake | client half | v5 | - | 264.7 | 260.8 | 1521 |
| handshake | server half | v5 | - | 224.8 | 215.9 | 1464 |
| bundle | sign | v2 | - | 123.3 | - | 1360 |
| bundle | verify | v2 | - | 101.3 | - | 1420 |
| envelope DirectMessage | seal | v2 | 2 | 250.1 | 256.6 | 2769 |
| envelope DirectMessage | open | v2 | 2 | 138.6 | 135.9 | 2769 |
| envelope DirectMessage | server check | v2 | 2 | 58.9 | 60.9 | 2769 |
| envelope SenderKey | seal | v2 | 10 | 817.2 | 797.8 | 12241 |
| envelope SenderKey | seal | v2 | 100 | 7780.6 | 7629.7 | 118801 |
| envelope SenderKey | open | v2 | 100 | 155.6 | 159.4 | 5545 |
| envelope SenderKey | server check | v2 | 100 | 135.1 | 138.4 | 118801 |
| envelope VoiceKey | seal | v2 | 100 | 7692.1 | 7640.1 | 118801 |
| envelope VoiceKey | open | v2 | 100 | 163.0 | 151.5 | 5545 |
| history | open 50 direct messages | v2 | 2 | 7191.2 | 6972.9 | 138450 |

Every other row (bundles, RoomKeyForward, the other wrap counts) was within 10 % of
[Q3's table](#crypto-bench-q3) and [Q2's](#crypto-bench-q2), most within 5 % (the largest
differences were the 100-wrap server checks, 7 and 9 %).

Key store (`client.testKeyStoreBench`, dev image; its temporary directory is in the container):

| Format | Pins | File bytes | Save ms (runs 1, 2) | Load ms | Fill ms |
| --- | --- | --- | --- | --- | --- |
| 5, v1 pins | 1000 | 312080 | 4.27, 4.28 | 2.18, 2.17 | - |
| 5, v2 pins | 100 | 43178 | 0.72, 0.72 | 0.25, 0.24 | 0.67, 0.66 |
| 5, v2 pins | 1000 | 431080 | 6.25, 6.41 | 2.95, 2.77 | 6.36, 6.30 |

## Windows (protocol 44)

Both bench tests on Windows (#261), 2026-12-24, branch `test/windows-vm` (the crypto and key store
code of `main`, protocol 44).

- **Machine:** the [Windows test VM](windows-vm.md), Windows Server 2025 Standard Evaluation 24H2
  (build 26100.32230), 8 virtual CPUs and 10 GB on the same Threadripper 7960X host as the
  baseline. It is a virtual machine on a fast desktop processor, not a typical Windows laptop.
- **Build:** cross-built on Linux with `-o:speed` and the pinned Odin (dev-2026-12-nightly:709b1cf),
  as the release is.
- **Runs:** the host had other work, so the crypto bench ran ten times with nothing else in the
  VM, while the host's load average (48 logical CPUs) fell from 57 to 8. The table gives the
  median, lowest and highest of the ten. "Linux beside it" is the same bench on the host right
  after, three runs at a load of 19 to 49.

| Group | Operation | Version | Wraps | µs/op, median | Lowest to highest | Linux beside it, median of 3 | Bytes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| handshake | client half | v5 | - | 316.6 | 310.7 to 382.6 | 310.2 | 1521 |
| handshake | server half | v5 | - | 258.8 | 254.9 to 308.0 | 242.7 | 1464 |
| bundle | sign | v2 | - | 139.6 | 136.3 to 164.1 | 132.2 | 1360 |
| bundle | verify | v2 | - | 114.7 | 112.5 to 141.5 | 106.9 | 1420 |
| bundle | ML-KEM key from seed | v2 | - | 48.5 | 47.5 to 54.9 | 39.8 | 64 |
| bundle | pin ML-KEM key | v2 | - | 7.8 | 7.6 to 9.4 | 6.5 | 1184 |
| envelope DirectMessage | seal | v2 | 2 | 293.0 | 287.4 to 344.8 | 269.7 | 2769 |
| envelope DirectMessage | open | v2 | 2 | 168.0 | 165.4 to 199.6 | 160.7 | 2769 |
| envelope DirectMessage | server check | v2 | 2 | 66.0 | 64.4 to 82.7 | 76.8 | 2769 |
| envelope SenderKey | seal | v2 | 2 | 265.0 | 257.5 to 331.7 | 253.7 | 2769 |
| envelope SenderKey | seal | v2 | 10 | 970.5 | 961.8 to 1158.4 | 1061.5 | 12241 |
| envelope SenderKey | seal | v2 | 50 | 4651.0 | 4622.2 to 5374.2 | 4915.0 | 59601 |
| envelope SenderKey | seal | v2 | 100 | 9274.4 | 9052.2 to 10058.0 | 8817.6 | 118801 |
| envelope SenderKey | seal | v1 | 100 | 4370.4 | 4295.9 to 4648.3 | 5243.2 | 6000 |
| envelope SenderKey | open | v2 | 100 | 188.8 | 185.9 to 191.6 | 213.4 | 5545 |
| envelope SenderKey | server check | v2 | 100 | 157.9 | 156.8 to 159.3 | 158.1 | 118801 |
| envelope RoomKeyForward | seal | v2 | 1 | 175.3 | 171.8 to 179.8 | 188.5 | 1585 |
| envelope RoomKeyForward | open | v2 | 1 | 168.2 | 164.8 to 188.6 | 189.5 | 1585 |
| envelope VoiceKey | seal | v2 | 10 | 971.1 | 948.3 to 1000.3 | 1052.9 | 12241 |
| envelope VoiceKey | seal | v2 | 100 | 9316.0 | 9097.3 to 9723.5 | 9472.9 | 118801 |
| envelope VoiceKey | open | v2 | 100 | 191.2 | 187.1 to 214.9 | 211.6 | 5545 |
| envelope VoiceKey | server check | v2 | 100 | 160.8 | 157.9 to 173.4 | 166.4 | 118801 |
| history | open 50 direct messages | v2 | 2 | 8383.5 | 8338.7 to 9891.3 | 9010.4 | 138450 |

**The 16 ms budget for sealing to 100 recipients is met:** SenderKey 9.3 ms (9.1 to 10.1), VoiceKey
9.3 ms (9.1 to 9.7), so sealing stays on the UI thread on Windows too. Fourteen earlier runs on a host
at a load of 47 to 209 had medians of 9.9 and 11.1 ms; one of their 28 values was above the budget
(VoiceKey 16.6 ms, while the load rose from 59 to 116), which measures the host and not HayChat. A
processor half as fast would be over it: nobody has measured one yet.

Key store (`client.testKeyStoreBench`), ten runs at a host load of 40 to 88, median with lowest to
highest. The save of 1000 pins stays under its 20 ms:

| Format | Pins | File bytes | Save ms | Encode ms | Load ms | Fill ms |
| --- | --- | --- | --- | --- | --- | --- |
| 5, v1 pins | 100 | 31278 | 1.25 (1.01 to 1.76) | 0.70 (0.65 to 0.82) | 0.39 (0.26 to 0.65) | - |
| 5, v2 pins | 100 | 43178 | 1.67 (1.26 to 2.23) | 1.02 (0.91 to 1.48) | 0.41 (0.32 to 0.73) | 0.83 (0.77 to 1.31) |
| 5, v1 pins | 1000 | 312080 | 7.74 (6.83 to 14.99) | 6.75 (6.28 to 8.64) | 3.53 (2.96 to 6.11) | - |
| 5, v2 pins | 1000 | 431080 | 10.95 (9.70 to 17.49) | 9.46 (9.11 to 12.88) | 4.50 (3.93 to 5.68) | 8.46 (7.80 to 11.53) |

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

## Sizes with devices (protocol 50)

`common.testCryptoSizes`, for an account with one device and no device list (#86). The times
were not measured again. The bundle still has one Ed25519 signature, now over 189 bytes in place of
1287, because it names the ML-KEM key by its SHA-256.

| What | Before | Protocol 50 |
| --- | --- | --- |
| ClientHello packet | 1380 | 1372 |
| ClientAuthRequest packet | 141 | 209 |
| `ClientPublishEncryptionKey` payload | 1360 | 1455 |
| `UserKeyBundle` (CBOR, as in `ServerUserKeys`) | 1420 | 1549 |

`dev/tools/key-seed` signs its bundles for one server, so it takes the server's key as its third
argument.

### Key store (protocol 50)

`client.testKeyStoreBench` on 2026-12-24, on the host at a load of 116 to 130. Format 7 keeps a
pin's keys for each device in a list, here with one entry, which is what every account has until
servers take device lists. Both formats were built and run in turn, five times each, because the
machine was much busier than for the tables above; median with lowest to highest. (The bench still
called the new one format 6 then. Only the number has changed since.)

| Format | Pins | File bytes | Save ms | Encode ms | Load ms | Fill ms |
| --- | --- | --- | --- | --- | --- | --- |
| 5, v1 pins | 100 | 31278 | 0.75 (0.48 to 0.83) | 0.65 (0.57 to 0.72) | 0.27 (0.24 to 0.36) | - |
| 7, v1 pins | 100 | 33523 | 0.83 (0.74 to 0.94) | 0.76 (0.71 to 1.09) | 0.42 (0.40 to 0.59) | - |
| 5, v2 pins | 100 | 43178 | 1.01 (0.88 to 1.18) | 0.95 (0.81 to 1.03) | 0.33 (0.29 to 0.41) | 0.87 (0.85 to 1.21) |
| 7, v2 pins | 100 | 45823 | 1.22 (1.04 to 1.64) | 1.17 (1.00 to 2.20) | 0.66 (0.47 to 1.84) | 1.28 (0.82 to 1.66) |
| 5, v1 pins | 1000 | 312080 | 7.42 (7.20 to 7.93) | 6.80 (6.65 to 12.43) | 3.14 (2.98 to 3.16) | - |
| 7, v1 pins | 1000 | 334125 | 9.24 (8.03 to 11.86) | 9.53 (8.21 to 13.05) | 4.57 (4.35 to 5.21) | - |
| 5, v2 pins | 1000 | 431080 | 11.05 (10.47 to 13.41) | 10.21 (9.66 to 12.32) | 4.25 (4.02 to 9.92) | 9.42 (9.34 to 9.94) |
| 7, v2 pins | 1000 | 457125 | 12.38 (11.66 to 16.97) | 11.28 (10.70 to 12.03) | 6.15 (5.14 to 8.29) | 10.35 (9.40 to 18.62) |

- **Budget (key store save, 1000 pins, at most 20 ms):** 12.4 ms on the busy machine, met, also by
  the slowest of the five runs. In the same minutes format 5 took 11.1 ms.
- A pin is 26 bytes longer (457 instead of 431). A load takes about 2 ms longer with 1000 pins; it
  happens once for each server, at the first connection.

## Sign-in with pinned contacts (protocol 43)

Branch `feat/key-digests` (#259), protocol 43, migration 22, 2026-12-24. Before it a client fetched
the bundle of every account it had pinned at every sign-in; now it asks for their digests and
fetches only what differs (docs/protocol.md, "Key digests and outdated accounts").

`dev/e2ee-signin-measure.sh`, on this branch and on an export of `main` before it (79e3bcd,
protocol 41) with the script and `dev/tools/key-seed` copied in. Each run has its own throwaway pod.
The contacts are accounts with real signed version 2 bundles, written into the database. Bytes are
the control channel's payloads (`net-stats`) from the connection attempt until nothing arrived for
two seconds. "No pins" is the same client on the same server before it pinned anyone: the user
list, which every sign-in downloads, already names all contacts.

| Contacts | Pins | Before: received | After: received | Before: sent | After: sent |
| --- | --- | --- | --- | --- | --- |
| 100 | none | 19 286 | 18 977 | 3843 | 3843 |
| 100 | 100 | 161 731 | 25 956 | 4350 | 4350 |
| 1000 | none | 164 200 | 161 188 | 3844 | 3844 |
| 1000 | 1000 | 1 588 897 | 231 115 | 9210 | 9210 |

What the pins alone add to a sign-in (the row with pins minus the row without):

| Pins | Before: received | After: received | Change | Sent, before and after |
| --- | --- | --- | --- | --- |
| 100 | 142 445 (1424 per pin) | 6 979 (70 per pin) | −95 % | 507 |
| 1000 | 1 424 697 (1425 per pin) | 69 927 (70 per pin) | −95 % | 5366 |

- The requests are as large as before: the same IDs, 64 per request, in 2 and 16 packets. The
  answers come in as many packets.
- A digest entry is about 70 bytes: the 32-byte digest, the account's ID and the bundle's
  `createdAt`, with CBOR's field names.
- The "no pins" rows are a little smaller after because `UserSummary.encryptionKey` has a shorter
  name than `hasEncryptionKey`. With 1000 contacts the user list is now most of a sign-in.
- **What moved instead of vanishing:** a bundle (1.4 KB) is fetched the first time after a start
  that something is sealed to its account, or its conversation is opened. A client that writes to
  every one of its contacts in one run downloads as much as before, only later.

The same at protocol 55 (#86 MD4 with the message sync, 2026-12-24), with bundles of version 3 and
nothing to sync:

| Contacts | Pins | Received | Sent | What the pins add |
| --- | --- | --- | --- | --- |
| 100 | none | 19 566 | 4341 | |
| 100 | 100 | 25 046 | 4849 | received 5480 (55 per pin), sent 508 |
| 1000 | none | 161 778 | 4342 | |
| 1000 | 1000 | 216 707 | 9710 | received 54 929 (55 per pin), sent 5368 |

## F0 (envelope v3)

Branch `feat/envelope-v3`, protocol 49, migration 27, 2026-12-24 (#85, package F0 of
`docs/plan/2026-12-24-forward-secrecy.md`): every new envelope is version 3. Its wraps name the
encryption key they were made for, the signed core holds the root of a hash tree over the wraps
instead of a directory of them, and a commitment to the message key
([protocol.md](protocol.md#named-keys-and-envelope-version-3-protocol-49)).
`HAYCHAT_CRYPTO_BENCH=1 odin test common -o:speed -define:ODIN_TEST_THREADS=1
-define:ODIN_TEST_NAMES=common.testCryptoBench` on the host, the same machine as before.

### Crypto bench (F0)

**The machine was busy** (a load average of about 100 from other work), so all times are longer
than in Q3's table and vary by a fifth and more from run to run. Compare the two versions here,
which ran in one process, and not with the tables above. "Open" is again one recipient with what
the server hands it: the core, its own wrap and, for version 3, the hashes from its wrap to the
root (the bench takes the last recipient, whose path is short). "Server check" is the structure
check (`checkEnvelopeV2Structure`, `checkEnvelopeV3Structure`) plus the signature check.

| Group | Operation | Wraps | Iterations | v2 µs/op | v2 bytes | v3 µs/op | v3 bytes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| envelope DirectMessage | seal | 2 | 2000 | 296.6 | 2769 | 352.1 | 2769 |
| envelope DirectMessage | open | 2 | 2000 | 192.0 | 2769 | 200.5 | 2769 |
| envelope DirectMessage | server check | 2 | 2000 | 71.1 | 2769 | 77.5 | 2769 |
| envelope SenderKey | seal | 2 | 1000 | 301.1 | 2769 | 275.4 | 2769 |
| envelope SenderKey | seal | 10 | 500 | 865.9 | 12241 | 1047.2 | 11985 |
| envelope SenderKey | seal | 50 | 200 | 4467.4 | 59601 | 5055.4 | 58065 |
| envelope SenderKey | seal | 100 | 100 | 9863.9 | 118801 | 9860.4 | 115665 |
| envelope SenderKey | open | 2 | 2000 | 155.5 | 1625 | 152.9 | 1649 |
| envelope SenderKey | open | 10 | 2000 | 186.5 | 1945 | 202.1 | 1681 |
| envelope SenderKey | open | 50 | 2000 | 194.4 | 3545 | 182.5 | 1713 |
| envelope SenderKey | open | 100 | 2000 | 167.9 | 5545 | 156.6 | 1745 |
| envelope SenderKey | server check | 100 | 2000 | 145.5 | 118801 | 133.7 | 115665 |
| envelope RoomKeyForward | seal | 1 | 2000 | 163.1 | 1585 | 166.3 | 1617 |
| envelope RoomKeyForward | open | 1 | 2000 | 151.8 | 1585 | 154.8 | 1617 |
| envelope VoiceKey | seal | 2 | 1000 | 239.1 | 2769 | 240.8 | 2769 |
| envelope VoiceKey | seal | 10 | 500 | 858.7 | 12241 | 877.7 | 11985 |
| envelope VoiceKey | seal | 50 | 200 | 5028.5 | 59601 | 4464.9 | 58065 |
| envelope VoiceKey | seal | 100 | 100 | 8049.6 | 118801 | 8131.4 | 115665 |
| envelope VoiceKey | open | 2 | 2000 | 150.1 | 1625 | 149.5 | 1649 |
| envelope VoiceKey | open | 10 | 2000 | 149.8 | 1945 | 153.3 | 1681 |
| envelope VoiceKey | open | 50 | 2000 | 190.2 | 3545 | 170.8 | 1713 |
| envelope VoiceKey | open | 100 | 2000 | 301.2 | 5545 | 245.5 | 1745 |
| envelope VoiceKey | server check | 100 | 2000 | 234.3 | 118801 | 163.5 | 115665 |
| history | open 50 direct messages | 2 | 100 | 10374.0 | 138450 | 10733.6 | 138450 |

- **Budget (SenderKey or VoiceKey seal, 100 wraps, on the UI thread, under 16 ms):** 9.9 ms and
  8.1 ms on the busy machine, met. The time is ML-KEM and X25519 per wrap, as before.
- The tree, the key's name in each wrap and the commitment do not stand out from the noise: version
  3 is faster in about half of the rows. They are a few SHA-256 calls per wrap and one HKDF.
- The server's check does no more than before: it hashes every wrap, and now combines the hashes.
  The new question to the database, whether every named key is current, is part of the statement
  that stores the envelope and is not in this table.

### Sizes (F0)

`common.testCryptoSizes` pins these. For a plaintext that pads to 256 bytes a version 3 envelope is
`465 + 1152 × wraps` bytes whole. One recipient downloads `1617 + 32 × path` bytes, where the path
is at most ⌈log2(wraps)⌉ hashes long. The table has the longest path.

| What | v2 whole | v3 whole | v2, one recipient | v3, one recipient (at most) |
| --- | --- | --- | --- | --- |
| DirectMessage (2 wraps) | 2769 | 2769 | 2769 | 2769 (both sides keep it all) |
| RoomKeyForward (1 wrap) | 1585 | 1617 | 1585 | 1617 |
| SenderKey or VoiceKey, 1 wrap | 1585 | 1617 | 1585 | 1617 |
| SenderKey or VoiceKey, 2 wraps | 2769 | 2769 | 1625 | 1649 |
| SenderKey or VoiceKey, 10 wraps | 12241 | 11985 | 1945 | 1745 |
| SenderKey or VoiceKey, 50 wraps | 59601 | 58065 | 3545 | 1809 |
| SenderKey or VoiceKey, 100 wraps | 118801 | 115665 | 5545 | 1841 |
| `ClientRoomKeyEnvelope` with 100 wraps, as a sealed control packet | 119028 | 115892 | - | - |

- A room or voice key for 100 members costs each of them a third of what it did, because the core
  no longer lists everybody. This is what several devices per account (#86) need: more wraps, and
  almost no more bytes for each of them.
- The commitment is 32 of these bytes in every envelope. An encrypted room message has one of its
  own (`SealedRoomMessage` version 2): 169 instead of 137 bytes besides the padded text, so a short
  message is 425 instead of 393 bytes.
- Storage per chain: the core (465 bytes, no longer growing with the members) and 32 bytes per
  recipient in `room_key_envelopes`, and 1152 bytes per recipient in `room_key_envelope_wraps`.

## Message cache (#85, F1)

Branch `feat/message-cache`, 2026-12-24, on the machine of the [baseline](#baseline). It was busy
with other builds and test runs (load average 80 to 140 on 48 logical CPUs), so the absolute times
are on the high side; every comparison was made within one run.

### Bench (message cache)

`client.testMessageCacheBench`, built `-o:speed`, on btrfs over LUKS, with protocol 49. One
encrypted room, messages of 68 characters.

| Messages | File MB | Index MB | Load ms | Page ms | Verify ms | Append ms | Anew ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1000 | 0.6 | 0.3 | 2 | 4.45 | 4.14 | 12.26 | 33 |
| 10 000 | 5.7 | 3.6 | 13 | 4.04 | 3.90 | 16.26 | 89 |
| 100 000 | 56.7 | 44.0 | 222 | 5.00 | 4.44 | 6.13 | 751 |

- **Page** is 50 rows of a history page taken from the cache, on the UI thread. **Verify** is what
  the same rows cost without it. They cost the same, however large the file is: nearly all of it is
  the senders' signatures, which are checked again whenever a message is opened. With protocol 47
  the cache left that check out, and a page took 0.2 ms. A direct message still saves its ML-KEM
  and X25519 work, which is more than half of what opening one costs.
- **Load** (the whole file read and every record checked), **Append** (50 messages, one write, one
  fsync) and **Anew** (the file written again after a quarter of it was erased) run on the
  cache's own thread. Nothing on screen waits for them.
- **Index** is the memory for the IDs and chain positions of every message, about 440 bytes each.
  The design estimated 10 MB for 100,000 messages. It is only there for conversations opened since
  the start.

### Starting the client

`dev/message-cache-measure.sh` in a throwaway pod, with protocol 47: the same account and room with
three copies of the profile, 15 starts each, in turn. The room's newest page has 50 messages.
Milliseconds from the start of the process, median / largest; memory is the process's peak.

| Messages in the room's file | Signed in | First page shown | File read | Peak memory, KiB |
| --- | --- | --- | --- | --- |
| none | 38 / 56 | 78 / 100 | 46 / 89 | 19 944 / 20 144 |
| 60 | 36 / 49 | 66 / 87 | 48 / 72 | 19 892 / 20 064 |
| 100 000 (56.2 MB) | 38 / 48 | 82 / 110 | 281 / 329 | 70 908 / 71 700 |

- **Starting costs nothing more:** no cache file is read before a conversation needs it.
- **The first page does not wait for the file.** With 100,000 messages the page is on screen about
  200 ms before the file has been read: its rows are verified like without a cache and compared
  with the file afterwards. The 4 ms more than without a cache are within the scatter.
- **Budgets** (design section 11): no fsync on the UI thread: met for the cache and the
  key stores, whose files the cache's thread writes. (`config.json` is still flushed where it is
  saved, #298.) A conversation with 10,000 cached messages opens within 50 ms: met, its file
  takes 15 ms to read, and the page does not wait for it.
- **Not measured on Windows.**

### Messages in a key backup

`client.testKeyBackupMessagesBench`, built `-o:speed`, on btrfs over LUKS, with protocol 50, branch
`feat/key-backup-messages`, 2026-12-24 (load average about 130). The same messages in one encrypted
room. Deriving the key from the passphrase (0.1 s) comes on top once for each export and opening.

| Messages | Backup MB | Export ms | Open ms | Restore ms | Only add ms | Again ms | Only add, memory MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1000 | 0.6 | 16 | 1 | 24 | 201 | 33 | 9.6 |
| 10 000 | 5.7 | 28 | 14 | 38 | 1208 | 80 | 14.9 |
| 100 000 | 56.7 | 126 | 52 | 144 | 10 451 | 532 | 120.1 |

- All of it runs on the job's own thread. **Export**, **Open** (the backup read through once, before
  the confirmation) and **Restore** (over another account, or into a new profile) copy sealed
  records in pieces of 64 KiB. The process did not grow by a measurable amount for them.
- **Only add** opens every message that is lacking, about 0.1 ms each, nearly all of it for the
  sender's signature. **Again** is the same when nothing is lacking. The page shows how far it is
  and has a Stop button.
- Its memory is the index of both files, the backup's and this computer's (44 MB each with 100,000
  messages), and the list of what is lacking. The messages themselves are in memory 1 MB at a time.

## Message sync, the server's part (#85, F2, protocol 53)

Branch `feat/message-sync`, 2026-12-24. The statements ran with `EXPLAIN ANALYZE` or `pgbench` on a
throwaway PostgreSQL 17 with its data in memory and `fsync` off, while other builds used the
machine. So they show what the statements cost and not what a disk costs. The database: 1,000,000
messages (600,000 in 50 rooms, the largest with 12,000; 400,000 direct with envelopes of 3.3 KB)
and 50,000 edits.

| What | Time |
| --- | --- |
| Migration 31 on this database | 23 to 25 s, of which numbering the rows 20.6 to 23.0 s |
| A page of 50 from a room | 0.4 to 0.7 ms |
| A page of 50 from a direct conversation | 1.6 to 2 ms, from the beginning 4 ms |
| Which direct conversations changed: 40 conversations | about 1 ms |
| The same: 5,000 conversations with 150,000 messages | from 0: 123 ms; with nothing new: 91 ms |
| For comparison, `ServerDirectConversations` for those 5,000 | 165 to 246 ms |
| The number before a change, for a room's 50 members | 0.5 ms |
| Storing a message in a room of 50 members, before and after | 1.5 to 1.7 ms and 2.1 to 2.3 ms |
| `ServerListRooms`, before and after | 40.8 ms and 41.9 ms |

**What the lock costs** (change numbers become visible in their order). One
connection, which is what the server has: 2.13 ms per message with it and 2.00 ms without it, within
the scatter. Four connections that post to one room at once, which the server never does: 1587
messages a second with it and 1901 without it. The lock call alone takes 0.13 µs.

The client's part is the next section.

## Message sync, the client's part (#85, F2)

`HAYCHAT_E2EE_MEASURE_ONLY=message-sync ./dev.sh live --e2ee-measure`
(`dev/message-sync-measure.sh`), branch `feat/message-sync-client` with protocol 54, 2026-12-24.
One run, with client and server on one machine beside other builds (load average 50 to 90 on 48
cores): the time says nothing about a slow line. Bytes are the payloads of the control channel.

**The first sync.** Bob was away while alice wrote 10,000 messages in an encrypted room and 2000
direct ones to him.

| What | Value |
| --- | --- |
| From the sign-in until all 12,000 are on the disk | 10.1 s, 240 pages |
| Received | 12.8 MB, about 1060 bytes a message |
| Sent | 54 KB |
| Largest memory use of the client | 26 MB |

**A sign-in**, until nothing comes any more. "Without the sync" is the same profile with a key store
that this build may read but not write, which it does not sync.

| Sign-in | Sent | Received |
| --- | --- | --- |
| Nothing new, 1 room and 1 direct conversation | 4956 | 7369 |
| The same without the sync | 4344 | 7136 |
| 100 more direct conversations, each with one deleted message | 29,499 | 162,027 |
| Nothing new, with these 102 conversations | 9731 | 91,051 |
| The same without the sync | 4344 | 87,862 |

So a sign-in with nothing new costs about 50 bytes up and 30 down for each conversation, most of it
for the marks, which are all told again. The other 80 KB that 100 more conversations and their
accounts add come without the sync as well.

**The newest page of a direct conversation**, 50 messages: 30.8 KB for a client that has them, and
113.5 KB for one that needs the sealed bytes.

## Messages from several devices (#86, MD3, protocol 54)

Branch `feat/device-messages`, 2026-12-24.

### Sizes (protocol 54)

`common.testCryptoSizes` pins these for a direct message whose text pads to 256 bytes. A wrap is for
one device, so two people with one device each have 2 of them. A device downloads
`465 + 2 + 1152 + 32 × path` bytes.

| Devices of both sides | Uploaded once | Before, one device | Protocol 54, one device |
| --- | --- | --- | --- |
| 2 | 2769 | 2769 | 1651 |
| 3 | 3921 | - | at most 1683 |
| 4 | 5073 | - | 1683 |
| 10 (the most there can be) | 11985 | - | at most 1747 |

- A page of 50 encrypted messages between two people with one device each is 83 KB of sealed bytes
  in place of 138 KB.
- Every message, edit and author's delete has 8 bytes more for its `signer`, and 16 for each device
  list that it names, which is one for an account that has changed its devices at all.
- Sealing takes as long as a room key for as many wraps: see
  [Crypto bench (F0)](#crypto-bench-f0), 2 and 10 wraps.

### Pages and storage (protocol 54)

`EXPLAIN (ANALYZE, SERIALIZE TEXT)` of the server's own statement for the newest 50 messages of a
direct conversation, on a throwaway PostgreSQL 18 with its data in memory and `fsync` off, while
other builds used the machine (load average about 190). One database held 100,000 direct messages in
one piece, as they were stored before, and 100,000 as a core and two wraps, in 200 conversations
each. The times are medians of 21 runs, measured three times.

| What | In one piece | Core and wraps |
| --- | --- | --- |
| A page | 1.55 to 1.57 ms | 1.45 to 1.75 ms |
| What the statement gives the server for it, as hex | 287 kB | 179 kB |
| Stored for one message, with indexes | 3531 bytes | 3772 bytes |

- The page costs the same: fetching a wrap for each message takes about what the shorter envelope
  saves.
- A message takes 7 % more on the disk, and each further device about 1.4 KB.

## Rooms and voice from several devices (#86, MD4, protocol 55)

Branch `feat/device-rooms`, 2026-12-24.

### Sizes (protocol 55)

`common.testCryptoSizes` pins the first three. They are sealed packets on the control channel.

| What | Bytes |
| --- | --- |
| A chain for 100 wraps in one piece, as it went up before | 116,025 |
| The first packet of the same in parts: the core and the hashes of all wraps | 4,019 |
| A packet with 28 wraps, the largest there is | 32,434 |
| All of it for 100 wraps, 4 packets with wraps | about 119,900 |
| The same for 300 wraps (100 members with 3 devices each, computed) | about 358,000 |

A room key or voice key is 133 bytes larger than before when it goes up (the log's hash, the
chain's device and the signer), whoever sends it.

### One device per account

`./dev.sh live --e2ee-measure`, `-o:speed`, once, while other builds used the machine (load average
about 50 on 48 threads), so the times are upper limits. Nothing here depends on how many devices
there could be.

| What | Protocol 40 | Protocol 55 |
| --- | --- | --- |
| 30-member room, message to read (p50) | 12.9 to 21.1 ms | 26.0 ms |
| The same room: Add to every member reading the message | 24.2 to 36.2 ms | 41.8 ms |
| Each of the 28 other members, received | 5985 B | 5456 B |
| The newcomer, received | 65,517 B | 71,739 B |
| The adding client, sent | 50,671 B | 52,366 B |
| Encrypted voice, join to the first decoded frame (p50) | 88.5 to 92.9 ms | 94.0 ms |
| A voice key's rotation, 5 participants: sent / received by each | 5382 / 1967 B | 5390 / 2028 B |

The room's chains have 30 wraps, so they went up in parts.

### Storing a device list (protocol 55)

The server writes a new list into the member log of every encrypted room of the account, in the
transaction that stores it. Until that is done its one database connection does nothing else.
`server.testRoomDevicesBenchAgainstPostgreSQL`, `-o:speed`, on the busy machine of above and a
throwaway PostgreSQL 18 without `fsync`, four lists each:

| An account in 50 encrypted rooms of | One list | For each room |
| --- | --- | --- |
| 3 members | 131 to 151 ms | 2.8 ms |
| 30 members | 234 to 283 ms | 5.0 ms |

- **The design wanted less than 100 ms (section 15.1). That holds for about 20 such rooms.** Two
  things take the time: about 2.6 ms for each room's statements, and about 0.08 ms for every entry
  that the log already has, because the server checks the whole log with all its signatures before
  it writes to it, as it does for every change since protocol 18.
- It happens when somebody adds or removes a computer, at most 128 times for an account. Chat waits
  that long; voice and video do not go through the database.
- What would help if it ever matters: remember in memory up to which hash a log has been checked.
  The entries name each other's hashes, so the older signatures need no second check.
- A start, and the first moment after a lost connection, costs 1.4 ms if no list is missing in 50
  rooms, because the logs are not read then.

## A sign-in that names nobody (#290, protocol 56)

Transport v6 against v5, 2026-12-30, on the same machine as the baseline with Odin dev-2026-12a, both
built with `-o:speed`. The two builds ran in turn, eight times each, 2000 handshakes for each half
and run (`common.testCryptoBench`). The computer was busy with other work (load average about 150),
so the times are higher than in the tables above and vary by a quarter: only the two columns can be
compared with each other.

| What | v5: median (lowest to highest) | v6: median (lowest to highest) |
| --- | --- | --- |
| Client half | 403 µs (316 to 444) | 390 µs (340 to 440) |
| Server half | 334 µs (288 to 418) | 333 µs (285 to 426) |
| Refusing a junk `ClientAuthRequest`, server, 5000 for each run | 75 µs (57 to 82) | 62 µs (56 to 77) |

No difference is larger than the noise: the same operations run, and one of them, the server's X25519
step, now also runs for a junk request, in place of an Ed25519 check. What a connection costs the
server in memory before it says who it is went down, because the hello's keys are kept as one hash:
`RouterPeerSession` is 1832 bytes, and was 4104 and a name.

| What | v5 | v6 |
| --- | --- | --- |
| ClientHello packet | 1372 | 1302 |
| ServerHello packet | 1368 | 1368 |
| ServerAuthChallenge packet | 96 | gone |
| ClientAuthRequest packet | 209 | 572 |
| Client sends, both packets | 1581 | 1874 |

## Joining a room with many sender chains (#79)

`main` at ee65946f (protocol 55, migration 36), 2026-12-30, the machine of the baseline, Odin
dev-2026-12-nightly:0cb00f8, `-o:speed`, everything in one pod with PostgreSQL 17 on a tmpfs. Other
builds used the machine (load average 30 to 85, for 5000 chains 9 to 26, on 48 threads), so the times
are upper limits. `dev/key-forwards-measure.sh`; every chain has one message.

**What is real:** every chain was started, sealed, stored and used by a client the normal way. The
writers only dropped the chain before each message instead of starting the program anew, and four
members wrote all of them. The first 200 of the 1000 chains are of one epoch and the other 800 of a
later one, because everybody added between the sizes raises it; the 5000 are of one. The second device
needs `HAYCHAT_TEST_DEVICE_LISTS`.

### Before the change

A adds somebody. "Online": they are signed in, and the time starts with the Add. "Offline": they sign
in when the server has all forwards. "Device": A's own second device signs in for the first time and
asks for each chain. For these two the time starts when the sign-in is done, while the newcomer's CPU
time, UI thread and bytes count from the start of the program. 50 members for 200 and 1000 chains, 10
for 5000. Online is three runs for 200 and 1000 chains, everything else one.

| | 200 online | 200 offline | 200 device | 1000 online | 1000 offline | 1000 device | 5000 online | 5000 offline |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Envelopes for the newcomer | 200 | 200 | 200 | 1000 | 1000 | 1000 | 5000 | 5000 |
| Newest page readable, ms | 672 to 732 | 232 | 282 | 3275 to 3623 | 908 | 310 | 22,052 | 19,193 |
| Everything readable, ms | 730 to 826 | 312 | 531 | 5929 to 6013 | 2545 | 3829 | 52,283 | 28,844 |
| Newcomer's CPU, ms | 570 to 700 | 290 | 470 | 5210 to 5430 | 2320 | 3220 | 50,970 | 29,480 |
| Newcomer's UI thread busy, ms | 579 to 680 | 265 | 430 | 5480 to 5640 | 2345 | 3516 | 50,953 | 28,345 |
| Its longest step, ms | 137 to 157 | 61 | 109 | 189 to 202 | 229 | 124 | 553 | 799 |
| A's CPU, ms | 80 to 100 | 80 | 80 | 290 to 370 | 360 | 420 | 1520 | 1520 |
| A's longest step, ms | 79 to 103 | 83 | 11 | 262 to 401 | 451 | 29 | 1350 | 1386 |
| Server's CPU without PostgreSQL, ms | 80 to 90 | 70 | 80 | 280 to 320 | 260 | 310 | 1260 | 1140 |
| A sent, MB | 0.39 | 0.39 | 0.40 | 1.97 | 1.97 | 1.98 | 9.77 | 9.77 |
| Newcomer received, MB (messages, log and keys too) | 1.09 | 0.70 | 0.74 | 4.89 | 2.89 | 3.06 | 14.4 | 13.6 |
| Chains the newcomer asked the members for (`requested`) | 0 | 0 | 200 | 0 | 0 | 1000 | 79 | 0 |

- **An envelope is 1649 bytes in the database** (core, leaf hash and wrap), and the two tables grow by
  2.2 kB for each with indexes: 2.2 MB for a newcomer at 1000 chains, 11 MB at 5000. On the wire it is
  just under 2 kB.
- **The server had all forwards about 0.5, 1.6 and 6.4 s after the Add.** They go through its one
  database connection one after the other. A disk with `fsync` makes that longer; not measured.
- **A newcomer who is online gets most forwards twice:** 1.09 MB against 0.70 at 200 chains, 4.89
  against 2.89 at 1000. As soon as a message waits for a key the client fetches the room's envelopes
  from the first one (`State_roomChainsFollowUp`), while the live ones are still coming.
- **Sometimes the newcomer asks the members for chains that the server has:** 79 of 5000 here, 50 of 110
  online and 18 of 50 and 11 of 110 offline in runs of the review. The reason is below.
- **Four more members who are signed in made no clear difference** when the newcomer is online (200 and
  1000 chains, once each); nothing was asked for in those two runs. When something is asked for, every
  member who is there seals an answer, and the server keeps the first.
- **The online times are lower bounds for a window.** The harness takes at most 32 events every 5 ms, a
  window at most 32 for each frame: at 60 Hz it cannot take 1000 live envelopes in less than 0.5 s, or
  5000 in less than 2.6 s.

### Where the newcomer's time went

A build with timers around the three procedures below, which is not in the repository; 10 members, 1000
chains, online, two runs. Opening the envelopes is the small part.

| What | ms |
| --- | --- |
| Opening 1000 envelopes | 181, 217 |
| Encoding the key store 1000 times, once for each chain that a message proves (`State_roomChainsKeepChecked`) | 1106, 1877 |
| Looking at the waiting messages again after every envelope (`State_roomChainsReopenPending`), with the saves in it | 3632, 4403 |
| UI thread in all | 5347, 7112 |

- The key store holds every chain, so saving it for each of them grows with the square.
- A waiting message's signature is checked before its chain is looked for, so each live envelope
  verifies the whole newest page again, about 4 ms.
- The forwards go out by epoch and then by the sender's user ID, not by age. The newest page, which
  somebody looks at, has the newest chains of every sender, so it opens late.
- Nearly all forwards come twice when the newcomer is online (above).

### With the changes in the client

`main` at d11e0801 (protocol 56, migration 37) and the same with the change, 2026-12-30, on the same
machine with other work on it (load average 28 to 97), 10 members, `dev/key-forwards-measure.sh`.
The change has no part in the protocol or in the files:

- The key store is saved, and waiting messages are looked at, once per frame.
- A seals the newest chains first, at most 16 in a frame.
- While older chains come live, the newcomer neither fetches the room's envelopes nor asks the members,
  until no new one came for half a second, and in one session for 30 s at most. Nobody is asked for a
  chain that is here: the message sync looks at its waiting items a few at a time, and the client asked
  for the others.

| 1000 chains | Online before (three runs) | Online after (four runs) | Offline before | Offline after | Device before | Device after |
| --- | --- | --- | --- | --- | --- | --- |
| Newest page readable, ms | 3598 to 3760 | 84 to 150 | 834 | 48 | 312 | 132 |
| Everything readable, ms | 5651 to 6027 | 1478 to 1989 | 2306 | 631 | 3305 | 1612 |
| Newcomer's UI thread busy, ms | 5316 to 5671 | 593 to 992 | 2027 | 372 | 2973 | 837 |
| Its longest step, ms | 171 to 230 | 12 to 56 | 132 | 21 | 143 | 12 |
| A's longest step, ms | 407 to 423 | 7 to 17 | 415 | 7 | 29 | 11 |
| Newcomer received, MB | 4.77 | 2.93 to 2.99 | 2.78 | 2.78 | 2.97 | 2.97 |
| Chains asked for | 0 | 0 | 0 | 0 | 1000 | 1000 |

| 5000 chains | Online before | Online after (two runs) | Offline before | Offline after |
| --- | --- | --- | --- | --- |
| Newest page readable, ms | 25,643 | 102, 139 | 3541 | 47 |
| Everything readable, ms | 57,970 | 9081, 10,680 | 38,833 | 3581 |
| Newcomer's UI thread busy, ms | 56,572 | 4368, 5926 | 37,640 | 2286 |
| Its longest step, ms | 686 | 31, 75 | 857 | 21 |
| A's longest step, ms | 1621 | 19, 30 | 1332 | 20 |
| Newcomer received, MB | 14.4 | 14.4 | 13.6 | 13.6 |
| Chains asked for | 137 | 0 | 0 | 0 |

The "after" runs for 1000 chains, and those for 5000 in the table, ran after the "before" ones and with
less load (35 to 50). Runs at the same time gave 143 to 164 ms and 2025 to 2178 ms for 1000 online, and
206 ms and 10,479 ms for 5000 online, with a limit of 10 s instead of 30: it ran out while the chains
still came, and the newcomer asked for 100 that were on their way.

What is left online is the server storing the forwards one by one, 500 to 700 in a second. That is about
10 for each frame at 60 Hz, so a window's limit of 32 events does not hold it up.

**What one envelope for many chains would still save** (computed, not built): about 90 % of the forwards'
bytes, 0.15 MB instead of 2 MB for a newcomer at 1000 chains, the same on A's side and in the database,
and most of the time that the server takes to store them, about 1.5 s at 1000 and 7 s at 5000.
