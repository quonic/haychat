# HayChat: forward secrecy for chat (2026-12-24)

> **Status (2026-12-24).** Design for #85, no code yet. The maintainer answered the issue's six
> questions, the five questions of this document's first draft and four more from its review, all
> on 2026-12-24. Section 14 lists the answers; nothing is open at the moment. Protocol and
> migration numbers are placeholders: each package takes the next free number when it merges.

`main` is at protocol 43 and schema migration 24 (01748d6). Chat is end-to-end encrypted, but
every encrypted message stays readable for as long as the profile's keys exist: the server keeps
each message with the wrapped key that opens it, and each profile has one encryption key for life.
Whoever gets that key later can read everything ever sent to it.

This document designs the way out: keep the readable history on the user's own device, then
delete the keys that open the old ciphertext. That property is called **forward secrecy**: a key
stolen today does not open yesterday's messages.

Read this file, `AGENTS.md`, `client/AGENTS.md`, `server/AGENTS.md`, `docs/plan/e2ee-design.md`
(sections 3 to 6) and `docs/plan/2026-12-04-post-quantum.md` (sections 4 and 5) before starting a
package.

**The short version**

- **F0, named keys.** Every wrapped key says which encryption key it was made for, and the server
  refuses one made for an outdated key. This closes a gap that exists today.
- **F1, the message cache.** The client keeps every encrypted message it has verified in an
  encrypted file on disk.
- **F2, sync.** The client fetches everything it is missing, in order, and tells the server how
  far its cache reaches.
- **F3, chain keys.** The key store no longer keeps the keys of room messages that are in the
  cache, and sending chains get shorter.
- **F4, key rotation.** The encryption key is replaced every 7 days. The old one is deleted as
  soon as the client has everything that was sealed to it, usually within a minute. This is the
  step that gives real forward secrecy.
- **F5, retention.** The server deletes encrypted messages and room keys after 7 days, once every
  reader has them, or after 30 days at the latest. In rooms with a member who is rarely there,
  30 days is the usual case.
- **F6, a double ratchet for direct messages.** Every direct message gets its own key, and a
  stolen key stops working after the next reply.

## Goals

1. Someone who obtains a profile's keys must not be able to open encrypted messages that were
   sent and received before, not even with copies of everything the server ever stored. Two
   exceptions stay: the time since the last key rotation, and Full history rooms (section 3).
2. History stays readable for its owner, and no message is lost because its key was deleted too
   early. Where a loss cannot be avoided, section 12 lists it, and the user is told.
3. The post-quantum protection of protocols 38 to 40 is kept in every step.
4. The steps can be merged one at a time, in order, and the program is safe after each.

## Non-goals

- **Protecting the history on a stolen device.** The cache is readable history. Whoever has the
  device and its profile reads it (section 3).
- **Deniability.** Messages stay signed (decided with #87 and #267 on 2026-12-24).
- **Several devices per account** (#86). This design must not make it harder, and section 9 says
  what happens until it exists.
- **Recovery of rooms after a break-in** beyond what key rotation gives. That is MLS (#87).
- **Unencrypted rooms and unencrypted direct messages.** The server reads them anyway. Nothing
  changes for them, and they are not cached.

## 1. What exists today

Every line number is from 917734b, one merge before protocol 43 (PR #272), unless it says
otherwise.

- **Direct messages** are envelopes with one wrapped key for the recipient and one for the sender,
  each made for a long-term encryption key (`State_directSend`,
  `client/direct_messages_e2ee.odin:547`). The sender reads its own history through its own wrap.
- **Rooms** use sender chains. The server stores each chain's key envelope for good
  (`room_key_envelopes`), and a client asks for all of a room's envelopes once per session
  (`State_roomChainsFollowUp`, `client/room_chains.odin:1185`).
- **The key store keeps each chain's first key** (`room_chains`, `client/keystore.odin:32`), and
  every message key is derived from it again (`client/room_chains.odin:786`). One leaked entry
  opens the whole chain.
- **A chain** lasts for 1000 messages or 7 days (`common/e2ee.odin:289-290`), or until the
  sender's client restarts, since the sending side is never stored
  (`client/room_chains.odin:29-33`).
- **The encryption key** (X25519 and an ML-KEM-768 seed) is in `config.json` and never changes.
  e2ee-design.md Q5 postponed rotation until a message cache exists.
- **There is no message cache.** History pages of 50 (`common/protocol.odin:16`) come from the
  server and live in memory only.
- **The replay check only sees messages that are loaded** (`RoomCache_checkReplay`,
  `client/room_chains.odin:993`). A replay of a message that is not loaded goes unnoticed.
- **The server's message ID and time are not signed.** The signature covers the server, the
  conversation, the sender, the chain position and the client message ID
  (`makeRoomMessageAAD`, `common/e2ee.odin:943`).
- **The server stores any valid key bundle, also an older one**
  (`DATABASE_PUBLISH_ENCRYPTION_KEY_SQL`, `server/database_encryption_keys.odin:19`; the router
  checks only the signature, `server/router_encryption_keys.odin:25`).
- **A contact's new encryption key** replaces the pin, clears "verified" and shows a notice
  (`client/e2ee_state.odin:459-467`). The safety number covers identity keys only
  (`computeSafetyNumber`, `common/e2ee.odin:3935`).
- **A wrapped key does not say which key it was made for.** The server compares times instead
  (`server/database_room_keys.odin:32-36`).
- **Files are replaced without an fsync** (`writeFileAtomically`, `client/config.odin:247-262`).
  After a power cut the file can be old or damaged. That is acceptable for a cache and not for
  keys that exist only once. PR #278 adds the fsync.
- **Voice** uses keys that never reach a disk, but the envelopes that carry them are made for the
  same long-term encryption keys. A server that recorded a call and its key envelopes can open it
  with a stolen key today. F4 fixes that too.

### A gap that exists today

A client that reconnects still has its contacts' keys in memory, and uses them before it asks
whether they changed. `State_connectionEstablished` (`client/connection_state.odin:271`) requests
the keys and sends the queued messages in the same step (`:301-304`), and
`State_e2eeConnectionReset` (`client/e2ee_state.odin:239`) does not reset the keys' status.
Protocol 43 (PR #272, merged as 01748d6) replaces the full key fetch with a comparison of digests,
but does not close this. Its own text names the case (`docs/protocol.md:894-898` there).

**Tested** with a throwaway client test on that code (293f520, the last commit of the PR): Alice
disconnects, Bob's encryption key is made again under the same identity key, Alice reconnects and
writes. Her client reports the pin as ready, seals the message to the key Bob no longer has and
sends it. Bob gets a message he cannot open, and nothing tells Alice.

Today this needs a contact who lost their encryption key but not their identity key, which is
rare. With a rotation every week it would happen all the time. F0 closes it. A client that was
just started is not affected, since the ML-KEM key is not on disk and has to be fetched first.

### Measured for this design

A throwaway Odin program (not in the repository), built `-o:speed` with the pinned compiler
against `common/`, on the workstation of `docs/e2ee-measurements.md` (Threadripper 7960X, NVMe,
Fedora 45). Sealed room messages with a mean text of 62 bytes, in the record format of section 4.
Windows and hard disks were not measured.

| What | Result |
| --- | --- |
| One record: sealed message as delivered, its key, metadata | 572 B (403 B of it the sealed message) |
| 100,000 records | 57.2 MB |
| Read the file, open all 100,000 records and build the index | 151 to 187 ms |
| Show the newest 50 messages from the cache | 0.2 ms (3.2 to 4.5 ms if each signature is checked again) |
| Append one record and fsync (btrfs on LUKS) | p50 5.3 ms, p95 5.6 ms |
| Append 50 records and fsync once | p50 5.3 ms, p95 5.8 ms |
| Overwrite one record and fsync | p50 5.3 ms, p95 6.9 ms |
| Replace a 6 KB file (write, fsync, rename) | p50 5.5 ms, p95 6.8 ms |
| Rewrite the whole 57 MB file under a new key, on tmpfs | 352 ms, 322 of it cryptography |
| A smaller record that rebuilds the ciphertext from the text | 357 B, and 2000 of 2000 rebuilt exactly |

Compared with today: opening 50 direct messages costs 7.0 to 7.2 ms of CPU and loading such a page
takes 40 ms (`docs/e2ee-measurements.md`, After).

Three results decide things. An fsync costs the same for 1 and for 50 records, so writes are
grouped on a worker thread. Reading a whole conversation is fast enough that no index file is
needed. Search can read everything without an index later.

Three more tests are described where they matter: a model of the rules for deleting keys (section
7.6), the retention SQL (section 8.3) and a prototype of the ratchet (section 10.2).

## 2. Where a decision causes a problem

The issue's six decisions are followed. These are the places where one has a consequence the issue
did not mention, and what the maintainer decided about it.

| Decision | Problem | What this design does |
| --- | --- | --- |
| 1. Cache key derived from the profile | `config.json` lies next to the cache. The encryption helps only when the cache leaks without `config.json`. | Follows it, says so in the user guide, and leaves room for the OS keychain in the file header (D3) |
| 2. Cache in the backup, on by default | PR #278's file is one block of at most 32 MiB; 100,000 messages are 57 MB. It also leaves out room keys "because the server keeps every envelope", which stops being true. | A second backup version with a streamed section (section 9) |
| 3 and 5. Full history rooms | Decision 5 says that envelopes are deleted after a time. In a Full history room members need them to give old messages to newcomers. | No retention there at all, **decided** (D23). The guides for users and operators say it plainly. |
| 4. Chains of 100 messages or 24 hours | In Full history rooms the chains are kept anyway (decision 3), so shorter chains protect nothing there. They cost storage for good: about 870 MB instead of 124 MB a year with 100 members and 20 daily writers whose clients keep running. | Shorter chains in From join rooms only, **decided** (D13) |
| 5. Delete "after a time or after a recipient has fetched" | Two separate problems. Deleting on fetch loses messages when a client crashes before saving them, and takes them from a second copy of the account. Deleting after a flat 7 days loses the messages of anyone on a two-week holiday. | Both conditions together, with an upper limit of 30 days, **decided** (D22) |
| 5. "Envelopes and sealed direct message rows" | Without its key envelope, a sealed room message is ciphertext nobody can open. | Deletes those too, **decided** (D23) |
| 6. A double ratchet | Its state belongs to one installation. Two copies of one profile cannot share it. Key rotation already has the same problem. | Rotation may end reading on a second copy, with a clear notice; the ratchet waits for #86 and #83. Both **decided** (section 9, D16; section 10.4). |

## 3. Threat model in plain words

Four attackers matter:

- **Device thief:** has the whole profile directory: `config.json`, the key store and the cache.
- **Key thief:** has the keys but not the cache (a leaked `config.json` and key store, or an old
  backup without messages), and can read the server's database as it is today.
- **Key thief with recordings:** the same, and the server or the network kept a copy of
  everything that ever passed.
- **The server alone:** never had a key and never gets one. Nothing here changes that. What it
  can do is withhold: section 7.3 limits what it gains by it.

What each can read of the messages that were **already received** when the theft happens:

| After | Device thief | Key thief | Key thief with recordings |
| --- | --- | --- | --- |
| today, F0 | everything (by asking the server) | everything | everything |
| F1, F2 | everything (now also offline) | everything | everything |
| F3 | everything in the cache | everything: the server still has the chain keys | everything |
| **F4** | everything in the cache | about the last 7 days, and Full history rooms | the same: about the last 7 days, and Full history rooms |
| F5 | everything in the cache | the same, and the server holds less to take | the same as F4 |
| F6 | everything in the cache | rooms: about 7 days. Direct messages: only those sent before the first answer of a session, for about 7 days | the same |

"About 7 days" is the time since the last rotation (D15), plus the minutes until the old key is
deleted (D17). In the model of section 7.6 the oldest message that a stolen key store still opened
was 7.1 to 7.3 days old, for clients that were always connected. A client that has been off for a
month has a key that is a month old. From F4 on the encryption keys live in the key store, so a
leaked `config.json` by itself opens no message at all.

**F3 and F5 alone do not protect against a server that keeps copies.** They rely on the server
really deleting. Only F4 and F6 delete the key that opens those copies. That is why rotation
comes before retention in this plan.

What is **not** protected, whatever is built:

- **The device with its cache.** Deleting messages is the only thing that helps there. A deleted
  message is erased from the cache (D8), and so are its earlier versions.
- **What comes after the theft.** A thief with the identity key can sign in as the user. Rotation
  stops a *passive* thief after the next rotation: the new key is random and was not stolen. It
  does not stop one who takes the account over.
- **The other side.** A contact, or a room member, keeps their own readable copy and may pass it
  on.
- **Full history rooms.** Members keep the keys so that they can give them to newcomers
  (decision 3), and the server keeps the messages without a time limit (D23). These rooms have no
  forward secrecy, and the room's info dialog says so.
- **Metadata.** Who wrote to whom and when, message sizes in steps of 256 bytes, file sizes. The
  server keeps those rows after the content is gone.
- **Attachments.** A file's key is inside its message, so it is as safe as the message: gone from
  the keys, present in the cache. The encrypted file itself stays on the server until its message
  is deleted. Files the user saved are ordinary files.
- **Remains on the disk.** SSDs, copy-on-write filesystems (btrfs, Fedora's default), filesystem
  snapshots, swap, core dumps and backups of the home directory can all keep old blocks. A program
  cannot reliably erase them. The Double Ratchet specification leaves the same problem out of its
  scope ([DR] 8.1).
- **The operator's database backups.** Retention deletes from the live database. Backups and WAL
  archives keep what they have. After F4 the keys to it no longer exist.

## Decisions

The numbers are in the order in which the decisions were made. "**M**" marks what the maintainer
decided (section 14).

| # | Question | Decision |
| --- | --- | --- |
| **Named keys (F0)** | | |
| D29 | How a key is named | By 8 bytes of a hash of the public keys, never by its creation time. Every wrap carries the name (envelope version 3). |
| D30 | A wrap for an outdated key | Refused by the server in the statement that would store it. No grace time: the sender fetches the new key and seals again. |
| D31 | Contacts' keys after a reconnect | Not used for sealing until the server has confirmed them in this session |
| D32 | A wrap for a key the client no longer has | Its own failure, shown as such. No other key is tried. |
| **The cache (F1)** | | |
| D1 | What is cached | Encrypted room and direct messages the client verified and opened, and their edits. Plaintext conversations are not. |
| D2 | What a record holds | The signed bytes as the server delivered them, plus the one message key that opens them |
| D3 | Cache key | A random key per file, wrapped with a key derived from the identity seed; the header names the key source |
| D4 | Files | One per conversation, append-only, written by a worker thread that fsyncs in groups. The key store records how far each file reaches, so a shortened or older file is noticed. |
| D5 | Who decides which messages exist | The server's list, as today. The cache only supplies content. |
| D6 | Size (**M**) | No limit and no automatic pruning. Settings shows the size. |
| D7 | A verified message | Stays verified. The record names the identity key it was checked against. |
| D8 | Deletes (**M**) | Signed by the author: erased at once. Only the server's word: hidden at once, erased after 7 days. |
| **Sync (F2)** | | |
| D9 | How a client catches up | A change number per message and per edit, fetched upwards from the client's cursor |
| D10 | "Fetched" | Everything up to the cursor is *settled*: written to the cache and flushed, or certain never to open (section 6.3). Reported per account and conversation. |
| **Chain keys (F3)** | | |
| D11 | Which keys stay | Only the position after the last flushed message of each chain. Keys of skipped messages are never stored. |
| D12 | Order | Verify, show, flush to the cache, then advance the stored key, then report. The same for one's own messages. |
| D13 | Shorter chains (**M**) | 100 messages or 24 hours in From join rooms. Unchanged in Full history rooms. |
| D14 | Requests for keys | A sender keeps the first key of its own chains until the encryption key they were wrapped for is deleted, and answers every member of that epoch who asks. Full history rooms are unchanged. |
| **Encryption key rotation (F4)** | | |
| D15 | When | Every 7 days on a timer of its own, whatever the server says; before a backup is written and after one is imported |
| D16 | Which key (**M**) | A fresh random one, per server, not derived from the old one |
| D17 | Old key | Deleted once the client has settled everything the server held when it confirmed the new key. If a server prevents that, after 48 hours of being signed in. |
| D18 | Contacts (**M**) | Accept a newer bundle signed by the pinned identity silently; "verified" stays |
| D19 | Two copies that both rotate | A new bundle names the key it replaces. If that is not the server's current one, it is refused, and the answer contains the signed bundle the server has. |
| D33 | What the bundle signature covers | Also the server it was made for (bundle version 3) |
| D34 | The sender's newest chain | The server accepts messages only on it. "Newest" goes by the chain's *first* envelope. |
| D35 | Backups (**M**) | The app reminds people to make one. Automatic backups are a follow-up. |
| **Server retention (F5)** | | |
| D20 | Setting | Days to keep, default 7, 0 for ever, 1 to 365; changed by admins, announced to everyone |
| D21 | What stays | The row: ID, sender, time, client message ID, chain position, edits' numbers, file links |
| D22 | When content goes (**M**) | Older than the setting **and** cached by every reader, or older than the hold time (default 30 days, adjustable) |
| D23 | Which content (**M**) | Direct messages, room messages, edits, room key wraps and envelopes. Never in Full history rooms. |
| D24 | Upgraded servers | The clock starts when the migration runs, not when the message was sent |
| **Direct message ratchet (F6)** | | |
| D25 | Construction | A double ratchet whose every step mixes X25519 and ML-KEM-768 |
| D26 | Prekeys | The rotated bundle of F4 is the prekey; no one-time prekeys |
| D27 | Where the public keys go | Their own signed record per step, not in the messages |
| D28 | Lost state | A signed reset and a new session. Nothing is re-sent automatically. |

## 4. The message cache (F1)

### 4.1 What is in it

A record holds the **evidence**: the sealed bytes exactly as they arrived, the sender's signature
included, and the message key (D2). The text is not stored a second time; showing a message means
opening the record and the evidence in it, which takes about 4 µs together.

- One message key opens exactly one message. No other key can be derived from it, so keeping it
  gives away nothing beyond the text next to it ([DR] 2.2 says the same).
- **Report message (#267) needs exactly this.** It sends the message's signed bytes and its key.
  Once the chain key is deleted (F3) and the row is empty (F5), the cache is the only place that
  still has them.

*Rejected:* storing only the text and a "verified" mark. It is smaller, but a report would have no
proof. *Rejected:* storing the text, the nonce and the signature and rebuilding the ciphertext.
That works, because the padding has only one valid form (`padPlaintext`,
`common/e2ee.odin:1008`), and saves 38 %. But every later change to a layout would have to
keep old rebuilds exact. 57 MB for 100,000 messages does not justify that.

### 4.2 Keys

Today no key is derived from the identity key; the encryption keys are random and stored beside
it. The cache adds the first derived one:

```
cacheWrapKey = HKDF-SHA256(ikm  = identity private key (32-byte Ed25519 seed), salt = none,
                           info = "haychat-message-cache-key-v1" || serverIdentityKey (32))
fileKey      = 32 random bytes, new for every file and for every rewrite of a file
```

The identity key is the right source because it is in the key backup and does not rotate. The
encryption key is not: F4 deletes it every week.

The random `fileKey` in between has two uses. The OS keychain can be added later by wrapping the
same `fileKey` differently, without rewriting 57 MB. And a file rewritten after deletions has a
new key.

### 4.3 File layout, version 1

`cache/<server fingerprint>/r<roomId>.hcmsgs` and `d<peerUserId>.hcmsgs` next to `config.json`,
mode 0600, in a directory with mode 0700. Integers are little-endian.

```
Header, 176 bytes
  0   8   magic "HCMSGLOG"
  8   1   version = 1
  9   1   keySource: 1 = derived from the identity key (2 = OS keychain, later)
  10  1   conversation: 1 = room, 2 = direct
  11  5   zero
  16  8   this account's user ID
  24  8   room ID, or the other account's user ID
  32  32  server identity key
  64  16  fileId, random
  80  16  replacesFileId: the file this one was rewritten from, or zero
  96  8   replacesSequence: that file's last sequence when it was rewritten
  104 24  nonce
  128 48  XChaCha20-Poly1305(cacheWrapKey, nonce, fileKey,
                             AAD = "haychat-message-cache-v1" || bytes 0..104)

Record, 60 bytes and its body
  0   4   "HCR1"
  4   4   bodyLength, tag included
  8   1   kind: 1 = message, 2 = edit, 3 = removed, 4 = cursor
  9   3   zero
  12  8   sequence, 0, 1, 2, ...
  20  24  nonce, random
  44  n   XChaCha20-Poly1305(fileKey, nonce, body,
                             AAD = "haychat-message-cache-record-v1" || fileId || sequence
                                   || kind || bodyLength), then the 16-byte tag

Body of a message
  0   8   message ID          |
  8   8   sender's user ID    | as the server first gave them
  16  8   time, Unix µs       |
  24  16  client message ID
  40  32  the identity key its signature was verified with
  72  1   evidence: 1 = sealed room message, 2 = direct envelope v1,
                    3 = direct envelope v2 or v3 core, 4 = ratchet message (F6)
  73  32  message key
  105 4   length
  109 n   evidence; for direct messages the recipient's identity key (32) comes first,
          because the signature covers it
```

- An **edit** has the edit's ID, client message ID and time in those fields, and before the
  evidence the original's message ID (8) and client message ID (16).
- **Removed** holds the message ID, the sender, the client message IDs of the message and its
  edits, who removed it (1 author, verified; 2 the server), the delete's signature, when the
  client learned of it, and the sequence numbers of the records that are erased. While a message is
  only hidden (section 4.6) that last list is empty; a second Removed record with the list is
  written when it is erased.
- A **cursor** holds how far the file is complete: the change number (F2), the server's
  `historyId` (section 8.4) and, for a room, the position of every chain that moved since the last
  cursor record (F3). It is written in the same append as the messages it covers, after them.

A record is therefore bound to the server, the account, the conversation, its place in the file,
and through the evidence's own signature to its sender, chain position and edit. The reader compares
the header with the account, server and conversation it wanted to open. A file under another
file's name is refused.

*Rejected:* SQLite. It would be a new dependency, it writes a journal and temporary files that
also have to be encrypted, and the measurements show that nothing here needs a database.
*Rejected:* one file per server. Leaving a room would mean rewriting everything.

### 4.4 Writing, crashes and damage

- **One worker thread** owns the files, like the attachment worker
  (`client/attachment_transfer.odin`). It collects what arrives for up to 50 ms, appends it with
  one write and calls fsync once. The UI thread never waits.
- **A crash in the middle of an append** leaves an incomplete last record. Opening the file cuts
  it off. Nothing was reported or deleted for it yet (D12), so the message is fetched again.
- **A shortened or older file** (D4). The records alone cannot show that the *end* of a file is
  missing. The key store therefore holds, per conversation, the `fileId`, the last flushed
  sequence and the cursor. They are written in step 4 of D12, in the same write that moves the
  chain keys forward. The file may be ahead of the key store: that is an ordinary crash, and the
  file's own cursor record wins. If it ends before the recorded sequence, or has another `fileId`
  that does not name the recorded one in `replacesFileId`, it is **damaged**.
- **A record that does not open** is damage too, unless a Removed record names its sequence as
  erased. The reader looks for the next `"HCR1"` whose record opens, so one bad block loses the
  messages in it and not the rest.
- **After damage** the client copies the file to `.damaged` once and goes back to the last cursor
  record before the damage: it lowers its mark on the server (section 6.2), asks for the room's
  key envelopes from the beginning, and syncs again. It gets back what the server still has and
  an encryption key it still holds can open. It then says how many messages are missing:
  "39 messages of this conversation were damaged on this device and could not be fetched again."
- **A full disk** stops the worker. The client says so, keeps its keys and reports nothing, so the
  server keeps the messages up to the hold time.
- **Two clients on one profile** are already excluded by the profile lock
  (`client/profile_lock.odin`).
- F1 uses the fsync that PR #278 adds to `writeFileAtomically`
  (`FileWriteOption.Flush`, `client/atomic_file.odin` there) for the key store and the header.
  From F4 on, the key store holds keys that nobody else has.

### 4.5 Reading and history pages

The server's page stays the list of messages, with their order, times, edit counts and tombstones
(D5). For each encrypted row the client looks in the cache by sender and client message ID, which
the signature covers. The server's message ID is only recorded.

- **Not found:** the client verifies and opens the row as today, and appends it.
- **Found under the same message ID:** the content comes from the cache, and the sealed bytes in
  the page are ignored. If the server now gives another time, the first one stays and the
  difference is logged. A server can no longer re-date a message once it has been seen.
- **Found under another message ID:** the row is a replay, and is marked as one.

Paging, scrolling and read state therefore work as they do now. The worker reads a conversation's
file when the user opens it or the first message for it arrives, and builds the index of client
message IDs and chain positions. For 100,000 messages this takes under 0.2 s and an estimated
10 MB of memory. Nothing is read at startup.

**The replay check becomes permanent**, since it no longer depends on what is loaded: a repeated
client message ID or chain position is noticed also years later.

*Rejected:* letting the cache be the list. It would allow reading offline, but then every rule
about order, gaps, deletes and access would exist twice.

### 4.6 Edits, deletes and endings

| Event | What happens to the cache |
| --- | --- |
| A verified edit | A new record. Earlier versions stay, for the edit history. |
| Deleted by its author, signature valid | The message and all its edits are erased at once |
| Removed by an admin, an operator, or a tombstone without a valid signature | Hidden at once, erased 7 days later |
| The server no longer lists a message, without a tombstone (a truncated room log, an operator's SQL) | Treated as removed by the server, once a complete history page of the same history (section 8.4) covers its place without it |
| An admin removes a file | Nothing. The file's key is part of the signed message. The file is gone from the server. |
| The user leaves a room | The room's file is deleted. The confirmation says so. |
| The user is removed from a room | Hidden with the room, as today; the file is deleted 7 days later |
| The room is deleted | Like being removed: hidden, and erased 7 days later. A room deleted by mistake can be read until then. |
| A ban | Nothing on the device. Rooms the ban removed the account from follow the line above once the client learns of it. |
| A server is removed from the client | Its cache is deleted. The confirmation says so and names the size. |

**Erasing** first appends the Removed record that names the message's records and calls fsync, then
overwrites their nonces and bodies with zeros and calls fsync again: about 10 ms, whatever the size
of the file. In this order a crash leaves readable bytes that the next start erases, and never an
unreadable record that nobody announced. When erased records make up more than a quarter of a file
and at least 1 MB, the worker rewrites it under a new file key. A rewrite keeps the Removed records.
Their client message IDs keep the replay check working for messages that no longer exist.

**Why 7 days for the server's word** (D8): an unsigned removal is something the server claims.
Before F5 a server that wrongly removes messages destroys nothing. Afterwards the caches are the
only copies, and one bad SQL statement could empty them all. Hidden for a week and then erased
does what moderation needs and leaves time to notice. The 7 days are counted on the device from
the moment it learned of the removal. If its clock turns out to be before that moment, they start
again.

### 4.7 The rest

- **Attachments:** file names, keys and hashes are inside the evidence, so a card still works years
  later as long as the server has the file. Downloaded files are not cached (that belongs to
  #142).
- **Unread counts and read markers** stay on the server and do not use the cache.
- **Search** is not part of F1. Reading 100,000 records takes under 0.2 s, and opening the evidence
  in them should take about as long again (an estimate), so a search can go through everything.
- **Wiping:** message keys and opened text are zeroed after use. Text that is on screen stays in
  memory as today (#197).
- **Settings → Storage** shows the size per server and has **Delete messages from this device…**.
  From F4 on its confirmation says that they cannot be fetched again.

**Is F1 useful and safe alone?** Yes. It gives fast history, a permanent replay check, fixed
message times, the evidence #267 needs, and messages that survive a contact's identity change. The
server still has everything, so a lost or damaged cache only costs time. It has one new risk, which
the user guide must name: a stolen disk now holds readable history without asking the server.

## 5. What "verified" means once the envelope is gone

The rule "never show a message whose signature was not verified against the sender's pin" stays.
The cache does not weaken it, because only verified messages enter it (D7).

- **The check is not repeated on display.** A record that opens was written by this profile after
  the check. Repeating it would cost 3 to 4 ms per page and prove nothing new.
- **A changed encryption key** (F4) does not matter. Signatures use the identity key.
- **A new identity key that the user has not accepted yet.** Its messages are checked against the
  offered key and cached with it, but not shown until the user accepts it. The keys that open them
  are deleted like all others, so waiting would lose them. Today such a message is refused, and
  stays refused in the running client even after the user accepts the key
  (`client/e2ee_state.odin:747`).
- **A changed identity key.** Today, trusting a contact's new identity makes the old envelopes
  unreadable, because their AAD names the old key (`State_directIdentityFor`,
  `client/direct_messages_e2ee.odin:82`). With the cache they stay readable. When the record's key
  is not the current pin, the message says "Sent with an earlier identity key". If the earlier key
  was an impostor's, this is how the user sees which messages came from them.
- **Report message** sends the evidence and the message key. The admin's client checks the
  signature with the identity key the *server* has for the account, never with the one in the
  report. For an edit it sends the version the reporter saw. The report must carry the signed
  bytes itself, because after F5 the server may no longer have them. #267 should be built that way
  from the start.

F1 therefore needs variants of the open procedures that also return the message key.
`openEnvelopeV2` (`common/e2ee.odin:1431`) keeps it to itself today; `openRoomMessage` already
gets it from its caller.

## 6. Sync (F2)

A key can only be deleted when every message it opens has been saved. Today a client only loads
what the user scrolls to. F2 makes it fetch everything, with a definite end.

### 6.1 Change numbers

Every message and every edit gets a `change_id` from one sequence. A deleted message gets a new
one. "What changed since my last visit" is then one question with one number as its answer, and
it includes the edit of a two-year-old message. Message IDs alone cannot do that.

```sql
CREATE SEQUENCE message_changes;
ALTER TABLE chat_messages ADD COLUMN change_id BIGINT;
ALTER TABLE chat_message_edits ADD COLUMN change_id BIGINT, ADD COLUMN room_id BIGINT;
-- filled in the order of created_at over both tables, then NOT NULL and
-- DEFAULT nextval('message_changes')
CREATE FUNCTION message_change_id() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.change_id := nextval('message_changes'); RETURN NEW; END $$;
CREATE TRIGGER chat_messages_change BEFORE UPDATE ON chat_messages FOR EACH ROW
  WHEN (OLD.deleted_at IS DISTINCT FROM NEW.deleted_at OR NEW.edit_count < OLD.edit_count)
  EXECUTE FUNCTION message_change_id();
CREATE INDEX chat_messages_room_change ON chat_messages (room_id, change_id);
CREATE INDEX chat_message_edits_room_change ON chat_message_edits (room_id, change_id);
CREATE TABLE room_sync_marks (user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
  change_id BIGINT NOT NULL CHECK (change_id >= 0),
  envelope_id BIGINT NOT NULL DEFAULT 0 CHECK (envelope_id >= 0),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (user_id, room_id));
-- direct messages the same way: direct_message_edits gets recipient_user_id, and
-- direct_sync_marks (user_id, peer_user_id, change_id) has no envelope_id
```

**Each edit has its own number**, and the message keeps the one it had. All versions reach the
cache, in the order they were written, which is also the order of the chain's indexes. If only the
latest version were delivered, the earlier ones could never be opened later, because their keys
would be gone (section 7.2).

A sequence number is taken before the commit, so two writers could commit in the wrong order and a
reader could skip one. The database worker is one connection that runs one statement at a time
(`server/database.odin:974`), so this can only happen with an operator's SQL. The `deploy/sql`
helpers that change messages therefore start with `LOCK TABLE ... IN SHARE ROW EXCLUSIVE MODE`.

### 6.2 Messages

- `ClientSyncMessages{room or peer, afterChangeId, limit}` → `ServerSyncedMessages{items, upTo,
  historyId}`, ascending, at most 50 items, with the same access checks as history pages
  (membership and the From join cut). An item is a message, an edit or a tombstone. `upTo` says
  "you now know everything up to this number": the last item's number if there are more, otherwise
  the newest number the server has given out.
- `ClientFetchRoomKeys` is answered with an `upTo` too, for envelope IDs.
- `RoomSummary` and `DirectConversationSummary` get `lastChangeId`, so a client asks only where it
  is behind.
- Live messages, edits and deletes carry their own number and the conversation's previous one. A
  client whose cursor is at the previous one moves on without asking.
- `ClientSyncMark{room or peer, historyId, changeId, envelopeId}` reports "my cache is flushed up
  to here" (D10), at most every 10 seconds per conversation and on connect. The server ignores a
  mark with another `historyId` (section 8.4).
- History requests get `omitSealed`. A client whose cache is complete asks for pages without the
  sealed bytes, which removes most of the 138 KB of a direct message page.

The client syncs encrypted conversations only, one page at a time, the open conversation first. The
first sync after the upgrade reads everything once: about 3.3 KB per direct message.

**The mark can go down.** A restored backup or a damaged file (section 4.4) knows less than the
account's last mark. It reports its own, lower cursor, and the server keeps what is still there
until it is fetched. *Rejected:* one mark per device. The server has no trustworthy idea of a
device; `device_id` is a random value in a file that gets copied (`docs/client-configuration.md`).
That belongs to #86.

### 6.3 The cursor, and messages that do not open

Everything that deletes keys or content asks one question: has the client finished with this
message? So this needs an exact answer. An item is **settled** when it is written to the cache and
flushed, or when it is certain that it will never open. **The cursor only moves past settled
items.** Items after a waiting one are still opened and cached, but the cursor stays in front of
the one that waits.

| What the client finds | Settled? | What happens |
| --- | --- | --- |
| It opens | once flushed | |
| A tombstone, or a row whose content the server has deleted | yes | |
| The signature does not fit the pinned key, nor a key offered but not yet accepted | yes | Not shown, as today |
| Signed with a new identity key the user has not accepted yet | once flushed | Cached, shown after the user accepts the key (section 5) |
| The sender was not a member in that epoch; a chain index out of range; a copy of an earlier message; an edit that names another message | yes | As today |
| The message key is right and the text still does not decrypt, or its padding is wrong | yes | "This message could not be decrypted" |
| Sealed to a key this device no longer has (D32) | yes for a direct message | The row says so. For a room key, the client asks for the key again. |
| The key of the chain is missing | **no** | Fetch envelopes, ask the sender, ask again whenever a member who can answer comes online |
| The chain key is unchecked and does not fit (protocol 34) | **no** | Rejected and asked for again, as today |
| The room's member log is not verified up to that epoch | **no** | Fetch the log |
| The room's member log failed its check | **no** | The room's cursor stands still until the log is repaired |
| The sender's key bundle has not arrived | **no** | Fetch it |
| The cache worker cannot write | **no** | Nothing moves (section 4.4) |

**Waiting ends.** After 24 hours of *signed-in time* since the client first saw it, a waiting item
is given up and counts as settled. The row then says: "You can't read this message. Its key never
reached this device." Signed-in time is the time during which the client is signed in to that
server and its cache worker can write. It is measured with the monotonic clock and added up in the
key store, so neither a wrong date nor three weeks of holiday count. The one exception is a
room whose log failed: it is never given up, and the limits of section 7.4 apply.

**Can one member block a room with junk?** A member can send messages on a chain whose key they
never hand out. Every client then waits up to 24 hours of its own signed-in time, and the server
keeps the room's messages for that much longer, at most until the hold time. This is bounded, and
better than losing messages whose key is only late.

**F2 alone** gives a complete local copy, deletes and edits that arrive after being away, and
smaller pages.

## 7. Keys

### 7.1 Named keys (F0)

**The name** (D29). An encryption key is named by

```
keyId = the first 8 bytes of SHA-256("haychat-e2ee-key-id-v1" || X25519 public key (32)
                                      || SHA-256(ML-KEM-768 public key) (32))
```

A client can compute it from a pin, which holds the hash of the ML-KEM key. The server gets it as a
generated column, so no code has to keep it up to date (tested on PostgreSQL 17):

```sql
ALTER TABLE user_encryption_keys ADD COLUMN key_id BYTEA GENERATED ALWAYS AS (substring(
  sha256('haychat-e2ee-key-id-v1'::bytea || encryption_public_key || sha256(kem_public_key))
  FROM 1 FOR 8)) STORED;
```

Eight bytes are enough: the only one who could produce two keys with the same name is their
owner. *Rejected:* the bundle's `createdAt` as the name. The same keys can be signed again
with a newer time (importing a backup does that in PR #278), and a contact's pin does not follow
that time. The server would refuse a perfectly good key, and the client would fetch the same
bundle again and again.

**Envelope version 3** is version 2 with the domain `"haychat-e2ee-envelope-v3"` and a wrap that
begins with the name:

```
wrap, 1152 bytes
  0    8     recipientUserId
  8    8     recipientKeyId
  16   1088  ML-KEM-768 ciphertext
  1104 48    wrapped message key
```

The signed core already contains a hash of every wrap (`common/e2ee.odin:117`), so the name
is part of what the sender signs. The key derivation stays as it is, since it already includes the
recipient's public keys (`:111-115`). A short direct message grows from 2769 to 2785 bytes.

**The server checks the name** (D30) in the statement that stores the message or envelope: every
wrap must name its account's *current* key. This covers direct messages and their edits (the
sender's own wrap too), room keys, answers to key requests and forwards. If one does not fit,
nothing is stored, and the answer `ServerSealRefused{clientMessageId, or room, epoch and chain,
userIds}` says whose keys are outdated. The client fetches those bundles, compares them with its
pins as always, and seals again. The text is still in memory at that point (`State.sentMessages`,
`client/sent_messages.odin`). After three refusals of the same message it goes back to the draft.

*Rejected:* accepting an outdated key during a grace time. A sender who gets the answer is online
and needs one more round trip, so a grace time helps nobody. Without one, "no new message can be
sealed to the old key" is true from the moment the server has the new key, and 7.3 builds on that.

**After a reconnect** (D31), `State_e2eeConnectionReset` also marks every pin as unconfirmed, and
an unconfirmed pin counts as Pending: messages wait in the queue until protocol 43's digest answer
says that the pin is current, or the new bundle has arrived. The server check alone would already
prevent the loss. This rule adds that a changed *identity* key is noticed before anything is
sealed, and it saves the refused attempt.

**Opening** (D32). The name in the wrap decides which own key opens it. No other key is tried, so
the rule "every failure is final and never retried" (`client/e2ee_state.odin:21`) stays true when
there are several keys. If the client does not have the key:

- A direct message shows: "This message was sealed to a key this device no longer has."
- A room key is asked for again. The sender still has it (D14).
- A **voice key** is asked for once more. Today any failure ends that (`speaker.requested`,
  `client/voice_e2ee.odin:755`); this one failure gets an exception, inside the existing rate
  limit. The server cannot check voice keys, because the router keeps them in memory and does
  not know the accounts' keys.

**Envelopes from before F0** (versions 1 and 2) have no name. They were all made for the
profile's first key, since nothing rotates before F4. The client opens them with that key only,
and from the moment it is deleted they count as "a key this device no longer has". From F0 on the
server accepts only version 3, and the size check of `room_key_envelope_wraps` allows both sizes.
The check "this member already has the chain" compares names instead of times, except for old
wraps, where the times still decide.

**F0 alone** is useful: it closes the gap of section 1. It builds on protocol 43, which is merged,
so it can start now, at the same time as F1.

### 7.2 Chain keys (F3)

The key store entry of a chain in a From join room changes from "first key" to "where I am" (D11),
key store format 6:

```
{"room_id", "epoch", "sender_user_id", "chain_id",
 "next_index": 57, "chain_key": "<chainKey_57>", "unchecked": false}
```

Moving forward is one-way: `chainKey_57` does not give `chainKey_56`.

- **The position is always the one after the last item before the room's cursor.** Because sync
  delivers messages and edits in the order the server stored them, a chain's indexes arrive in
  ascending order, and one position is enough. Entries from key store format 5 start at index 0
  and move when the first sync passes their messages.
- **No keys of skipped messages are stored.** A missing index below the position is a message the
  server refused or whose author deleted it. A live message that arrives while the client is still
  catching up is opened from the stored position by deriving ahead in memory, and the stored
  position stays. This also answers how many skipped keys a member could force others to keep:
  none.
- **Late edits** need nothing special. An edit is sealed on the author's current chain
  (`State_roomSealedEditOpen`, `client/room_chains.odin:882`), so editing an old message never
  needs an old key.
- **Key envelopes are not opened twice.** The client stores a cursor of envelope IDs per room and
  uses the existing `afterId` (`ClientFetchRoomKeysPayload`, `common/protocol.odin:1368`). The
  cursor moves only after the chain keys are in the key store, unchecked ones included (today
  those are in memory only). A second envelope for a chain the client already has never moves the
  position back. Only after damage (section 4.4) does the client start from 0 again.
- **One's own chain is a received chain too.** The sender opens its own wrap when the server sends
  the envelope back, and stores the position like everyone else. Its own messages reach the cache
  from the server's echo or from sync. What the client uses for *sending* is still never stored,
  so no index is ever used twice.

**The order of steps** (D12), and what a crash after each one costs:

| Step | A message from someone else | One's own message |
| --- | --- | --- |
| 0. Typed, not yet sent | – | Lost with the program, as today |
| 1. Sent and stored by the server; the echo has not arrived | – | Sync brings it after the restart. The chain key is in the key store or still in front of the envelope cursor. |
| 2. Verified, opened, shown | Nothing was written. Fetched again. | The same |
| 3. Appended to the cache, with a cursor record, fsync | It is in the cache. The key store's position is behind; the next start takes the file's. | The same |
| 4. Key store: positions, cursors and how far the file reaches (grouped, at most every 10 s, fsync) | Done | Done |
| 5. Mark reported to the server | Without it the server keeps the message longer | The same |

In memory the chain moves on at once. What is *stored* never moves past an item that is not
flushed. Writing the key store costs up to 6.3 ms with 1000 contacts, which is why step 4 is
grouped.

**Shorter chains** (D13): 100 messages or 24 hours. This is only a change of the sender's limits
(`SenderChain_needsReplacement`, `common/e2ee.odin:3284`). Receivers and the database keep
accepting indexes up to 999. A new chain costs its sender one envelope: 118.8 KB and about 7.7 ms
with 100 members, 12.2 KB with 10.

**Answering key requests** (D14). A sender waits for the keys of all members before it hands out a
chain. It leaves out only members without a usable key, or whose changed key it has not accepted
(`State_roomChainsDistribute`, `client/room_chains.odin:2266`), and they may ask later. The sender
keeps the first key of each of its own chains, and answers every current member who was a member
in that epoch: also one who had a wrap and lost the key. The first key is deleted together with
the encryption key that the sender's own wrap was made for, so after about a week. Keeping it that
long costs no protection, because that encryption key and the envelope on the server open the
chain anyway. In Full history rooms nothing changes: chains keep their first key, and forwards and
requests (protocols 20 and 34) work as they do today.

In the model of section 7.6, members who had been left out could read 27 % of the messages this
way afterwards. With a limit of 24 hours it was 9 %.

*Rejected:* deleting a chain key on a timer regardless of the cache. It would lose messages.

### 7.3 Encryption key rotation (F4)

**When** (D15). Every 7 days, on the client's own timer. Rotating deletes nothing, so it does not
have to wait for sync, and no server can stop it by claiming that there is more to fetch. The key
store has a `rotated_at` of its own for this. The signed `createdAt` is not used, because it can be
far in the future. If the clock shows a time before `rotated_at`, the client rotates too.
It also rotates before it writes a backup and after it imports one (section 9).

**Per server** (D16). The key is per profile today and published to every server. From F4 on, each
server's key store has its own keys (format 7). Identity keys stay per profile, and contacts
already pin per server.

```
"own_keys": [{"key_id", "created_at", "x25519_private", "kem_seed"}, ...],  newest last
"rotated_at": 1798156800, "last_confirmed": {"key_id", "created_at"},
"signed_in_since_rotation": 5400
```

**At the upgrade** the client copies the profile's key from `config.json` into the key store of
every configured server, as that server's first key. When all those files are flushed, it removes
the key from `config.json`. Each server then deals with it on its own, however long it has
been unreachable. A server added later starts with a fresh key.

**The bundle** gets version 3 (D33), signed under `"haychat-e2ee-encryption-key-v3"`, with the
server's identity key in the signed bytes. Now that every server has a different key, a hostile
server could otherwise take the account's bundle from another server and hand it out as the
newest. A client accepts a version 2 bundle for a contact only as long as it has not pinned a
version 3 one. `createdAt` is the largest of the clock, the previous value plus 1 and the replaced
bundle's value plus 1.

**Order:** write the new key to disk and fsync, publish, wait for the answer, use it. Publishing
the same bundle again is harmless, and the client does it once per session, as today. Nothing is
sealed in a session before the answer has arrived. Until then messages wait in the queue, and after
a few seconds the composer says "Waiting for the server to accept this device's encryption key".

**The answer is a line in time.** Today a publish is not answered. F4 adds
`ServerEncryptionKeyConfirmed{keyId, changeId, envelopeId, historyId}`: the newest change number
and the newest room key envelope ID at the moment the key became, or was confirmed as, the
current one. Because the database worker runs one statement at a time and refuses wraps for any
other key (D30), **nothing after this line is sealed to an older key**. That is what makes the
next rule exact.

**Deleting the old keys** (D17). In the same session, the client waits until

1. the cursor of every encrypted direct conversation has reached `changeId`, and
2. the envelope cursor of every encrypted room has reached `envelopeId`.

A conversation also counts when the server's list says that nothing in it is newer than the
cursor. Then one atomic write of the key store removes all older keys, the first keys of own chains
that hang on them (D14), and the received chains that are finished (below). With a connection this
takes seconds to minutes. If the program crashes or the connection breaks, nothing is lost: the
next session publishes again and gets a later line, which covers everything the earlier one did. So
the line does not have to be stored.

Room *messages* are not in the list, because they do not need the encryption key once their chain
key is in the key store.

**Finished chains** (D34). A received chain is removed in the same write if the same sender has a
newer chain in that room, and the room's message cursor has reached `changeId`. "Newer" must be
exact, so F4 adds two rules:

- The server accepts a sealed message only on its sender's newest chain in the room. Otherwise it
  answers "Room key is out of date", and the sender uses its existing path: new chain, send again.
- Chains are ordered by the ID of their *first* envelope, and every envelope the server sends
  names it (`RoomKeyEnvelope.chainFirstId`). The ID of the envelope itself is wrong, because the
  answer to a key request stores a new envelope for an old chain. The model found this: the old
  chain then looked like the newest, and a member dropped the one still in use.

**If the server prevents it.** A server decides when it says "that is all". Sesame asks that a
malicious server must not be able to keep old keys alive ([Sesame] 6.2). So there are limits, both
in signed-in time (section 6.3), not in days of the calendar: a client that was switched off for a
month must first be able to fetch its messages.

- **The new key is confirmed, but the client does not get to the end:** the old keys are deleted
  after 48 hours of signed-in time. The user is told which conversations are incomplete.
- **The server does not confirm the new key:** after 24 hours of signed-in time the client warns:
  "example.org does not accept this device's new encryption key. Tell its operator." After 7 days
  of signed-in time the old keys are deleted all the same. From then on, new messages cannot be
  read on that server until it accepts the key, and the warning says so beforehand. A server that
  wants to stop somebody's messages can do that anyway. What it does not get is an old key that
  stays for ever.

**A new bundle names the key it replaces** (D19): `ClientPublishEncryptionKey{bundle, replaces}`.
The server stores it only if its current key is the one named, or already the new one. With
today's statement, an old copy of a profile silently puts its old key back, and contacts refuse that
as a rollback and cannot write to the account any more. Comparing `createdAt` alone would not be
enough: a second copy that was off while the first one rotated makes a key of its own when its
timer runs out, and that key *is* newer. The two would take turns, and each would lose messages
without noticing.

A refusal contains the *signed* bundle that the server has, and the same line in time. The client
checks the signature with its own identity key, so a server cannot invent anything. Then it
compares the bundle with the last key the server had confirmed to this client:

| The server's bundle is | Meaning | What the client does |
| --- | --- | --- |
| newer, and not one of its own | Another copy of the account made it | It is the stale copy (section 9). After an import it takes over at once instead, as the dialog has announced. |
| the same or older | The operator restored an older database | Publishes again and names that bundle |
| not signed by this account, or refused again | The server is broken or lying | Counts as not confirmed (R7) |

**Contacts** (D18). `e2eeEvaluateBundle` (`client/e2ee_state.odin:351`) already sorts out the
cases. Only the reaction to `NewEncryptionKey` changes: the pin is replaced, "verified" stays, and
there is no notice. The key dialog shows "Encryption key renewed on …". This is safe because
"verified" is a statement about the identity key, and only that key can sign a new bundle. A
rollback and a changed identity key are treated as they are today. The user guide has to explain
the change, because it tells people today that "verified" is lost.

Since protocol 43, contacts compare digests (about 70 bytes) and fetch the new bundle (about 1.4 KB)
only when they want to send. A server with 1000 accounts sees about 143 rotations a day.

**Full history rooms.** The wraps stored on the server become unreadable for their recipient. The
client has the chains' first keys in its key store. One that lost it asks the members, and the
server lets a new forward through, because the wrap it has stored names an older key (7.1).

*Rejected:* **deriving each key from the previous one** (`seed' = HKDF(seed)`, then deleting
`seed`). It has a real advantage: two copies of a profile and an old backup would always find the
current key. But one leak of any copy opens everything from then on, for ever, without the thief
ever having to connect. *Rejected:* daily rotation. It narrows the window from 7 days to 1 and has
seven times the traffic. F6 is the better tool for direct messages. *Rejected:* deleting the old
key 48 hours after the rotation, by the clock. It is longer than needed when all is well, and wrong
when the clock jumps.

### 7.4 All rules in one place

What may be deleted, when, and by which clock. Each line is meant to become a test.

| # | What | May be deleted when | Clock |
| --- | --- | --- | --- |
| R1 | The chain key at position *i*, by moving to *j* (From join rooms) | Every item of that chain below *j* is before the room's cursor, and the cursor is flushed | none |
| R2 | The key of a skipped message | It is never stored | none |
| R3 | A whole received chain | R5 happens **and** its sender has a chain in this room with a higher first envelope ID, not above the line's `envelopeId`, **and** the room's cursor has reached the line's `changeId`; or the user has left the room | none |
| R4 | The first key of one's own chain | Together with the encryption key its own wrap names | none |
| R5 | One's older encryption keys | The server has confirmed the newest one **and**, in the same session, all direct cursors have reached `changeId` and all envelope cursors `envelopeId`, flushed | none |
| R6 | The same, if R5 does not come about | 48 h after the confirmation | signed-in time |
| R7 | The same, if the newest key is never confirmed | 168 h after it was made, with a warning from 24 h on | signed-in time |
| R8 | A new key is *made* | 7 days after `rotated_at`, or when the clock is before it; before a backup; after an import | wall clock; it deletes nothing |
| R9 | A waiting item is given up | 24 h after it was first seen; never in a room whose log failed | signed-in time |
| R10 | The profile's key in `config.json` | Every configured server's key store has it and is flushed | none |
| R11 | A message key in the cache | With its record: at once when the author deleted it, 7 days after the server removed it | wall clock, starts again if it goes back |
| R12 | Content, wraps and envelopes on the server | Section 8.1 | the database's |

In Full history rooms R1 to R4 do not apply. The chains keep their first keys. In a stale copy of
the account (section 9) *all* of its encryption keys count as older ones, and the refusal's line
takes the place of the confirmation's.

**What "caught up" means** is therefore R5's second half, and nothing else. It contains no "about"
and no time: every item up to a fixed number is settled in the sense of section 6.3.

### 7.5 Crashes around a rotation

| Crash after | State on disk | What the next start does |
| --- | --- | --- |
| The new key is written | Old and new key, not confirmed | Publishes the new one |
| The server stored it; the answer is lost | The same | Publishes again. The same bundle is confirmed with a later line. |
| The answer arrived; still catching up | The same, confirmed | Publishes again, continues from its cursors |
| The last item is flushed; keys not yet deleted | The same | Publishes again. The cursors are there already, so the keys go at once. |
| The keys are deleted | Only the new key | Nothing |

### 7.6 Checked with a model

These rules have many orders of events, so they were tried in a model: a throwaway Python
program with symbolic keys, a server and four clients who write direct messages and in two rooms.
At random moments they edit, delete, crash (also in the middle of an append), lose the
connection, rotate, and change the room's members. The server's retention runs along. At the end,
every message must be readable for everyone who was allowed to read it, unless section 12 allows
the loss.

| Runs | What they contained | Result |
| --- | --- | --- |
| 780 mixed | 137,143 messages and edits, 19,578 crashes, 17,461 lost connections, 21,840 membership changes | Nothing lost. 8 of the runs reached the 48-hour limit R6. |
| 390 with long absences | Members away for up to 25 or 37 days | 11 messages lost in 3 runs, all by members who had not caught up for 30 days (the hold time) |
| 260 with members left out of chains | 12,011 rows without a key at first | 3,309 read after a request. 80 still waited at the end. The others were given up (R9). |
| 130 with shortened cache files | 5,773 records cut off, 1,440 times | 2,951 fetched back. The others' keys were gone. |
| 260 always connected | 72,957 messages and edits | Nothing lost. A stolen key store and full recordings opened nothing older than 7.3 days. |
| 130 with a restored database | 1,828 restores | 71 messages lost in 31 runs, all after a restore (section 8.4) |

**Does the model notice mistakes?** Each rule was broken on purpose, in 60 runs each:

| Broken rule | Runs with lost messages |
| --- | --- |
| Neither the server's check (D30) nor the wait after a reconnect (D31) | 23 |
| Only the wait after a reconnect | 6 |
| Only the server's check | 0 |
| The cursor passes waiting items | 59 |
| The chain key moves before the flush | 26 |
| Encryption keys deleted without looking at the envelope cursor | 16 |
| Confirmation without a line in time | 60 |
| One's own chain is not stored | 60 |
| Readers counted by the wraps that still exist (section 8.2) | 4 |
| A received chain dropped 48 hours after it arrived | 5 |
| "Newest chain" by the last envelope instead of the first | 1 in 520 runs |

The last line shows the limits of random tests. That mistake needs its own test case. Three of the
rules are in this document because the model failed without them: the order of chains (D34),
counting readers by the recipient list (section 8.1), and marks that name the server's history
(6.2).

**Not covered:** a server that lies, voice keys, forwards and Full history rooms, unchecked chain
keys, a changed identity, a failed room log, two copies of an account, and backups. Those rules are
reasoned, not tried. F4 should bring the model into the repository as a test that drives the
real client state (section 11).

## 8. Server retention (F5)

### 8.1 The rule

Content is deleted when it is older than **N days** and every account that may read it has reported
it as cached, or when it is older than the **hold time**, whatever happened (D22).

- N is the admin's setting: default 7, 0 keeps everything, otherwise 1 to 365.
- The hold time defaults to 30 days, 1 to 365, and is never less than N.

**Who counts as a reader** of a room message: a current member who joined no later than the message
was sent, and to whom somebody has given the key of its chain. Who joined later, or never had a
usable key, cannot read the message and holds nothing up. "Has been given the key" goes by
`room_key_envelopes.recipient_user_ids` and not by the wraps that are still stored. A wrap is
deleted once its member has the key, and that member may still have messages to fetch. (Counting
wraps lost messages in the model.) A member who rejects a broken copy of a key (protocol 34) counts
again as soon as the next copy is stored.

| Reader | What happens with the defaults |
| --- | --- |
| Connects at least weekly | Reads everything. |
| Is away for 3 weeks | Reads everything on return. Their messages and their own room key wraps are held for them; the wraps of members who are up to date go. |
| Is away for 6 weeks | Has lost the first 2 weeks of encrypted messages. The rows show that they existed. |
| A second copy of the account | Cannot read new messages from F4 on, whatever the setting (section 9) |

**What this means in practice.** Direct messages between two active people leave the server after 7
days. In a room, one member who does not sign in keeps the content until the hold time. In larger
rooms somebody is almost always away, so **30 days is the usual case there**. The admin's setting
and the operator guide have to say this. Whoever wants a hard limit of 7 days sets the hold time to
7, and then members lose what they do not fetch within a week.

*Rejected:* **deleting as soon as it is fetched.** It protects against nobody new, since after F4
the ciphertext is useless without a key that is gone. It would take messages from a backup restored
within the week, and later from a second device (#86). *Rejected:* **a flat 7 days.** Losing
messages to a holiday is not what people expect of a chat program. *Rejected:* **not counting
members who have been away for long.** That is what the hold time does, with one number that can
be explained.

### 8.2 What is deleted and what stays

| Table | Deleted (D23) | Stays (D21) |
| --- | --- | --- |
| `direct_messages`, `direct_message_edits` | `envelope` | the row |
| `chat_messages`, `chat_message_edits` in From join rooms | `sealed` | the row, with chain ID and index |
| `room_key_envelope_wraps` | a member's wrap after N days, once its *envelope* mark has passed it, or after the hold time | |
| `room_key_envelopes` | all rows of a chain together, once no message or edit of it has content, no wrap is left and its sender has a newer chain | the sender's newest chain |
| Everything in Full history rooms | nothing | everything |

The rows have to stay. They hold the unique client message IDs and chain positions that stop
replays (`DATABASE_USED_DIRECT_EDITS_SQL` and its room twin), the newest message of each
conversation, the unread counts, the read markers' targets and the links that keep attachments
alive. An empty row costs about 100 bytes.

A chain's envelope rows stay while any of its messages has content, because storing and requesting
keys both check that the server knows the chain (`server/database_room_keys.odin:40` and `:101`).
They go together, so that a chain's first envelope ID never changes (D34).

### 8.3 Statements

A new column `expired_at` marks a row whose content was deleted. It is not a tombstone. The CHECK
constraints that demand an envelope or a content (`direct_messages_content_or_envelope`,
`direct_messages_signed`, `chat_messages_content_or_sealed`, `chat_messages_sealed_fields` and the
edit tables' own) get a case for it: no content, no envelope, no signature, and the client message
ID and chain position still there. History pages, sync and the conversation list say `expired` for
such a row, so a client can tell it from a damaged one. The hourly sweep runs one statement per
table, in batches of 1000. For room messages:

```sql
WITH s AS (SELECT message_retention_days AS keep,
    GREATEST(message_retention_days, message_hold_days) AS hold,
    message_retention_since AS since FROM server_settings WHERE id = 1),
due AS (SELECT c.id FROM chat_messages c JOIN rooms r ON r.id = c.room_id, s
  WHERE s.keep > 0 AND r.history_visibility = 1 AND c.sealed IS NOT NULL
  AND c.created_at < now() - make_interval(days => s.keep)
  AND s.since < now() - make_interval(days => s.keep)
  AND ((c.created_at < now() - make_interval(days => s.hold)
      AND s.since < now() - make_interval(days => s.hold))
    OR NOT EXISTS (SELECT 1 FROM room_members m            -- a reader who is still behind
      LEFT JOIN room_sync_marks k ON k.room_id = m.room_id AND k.user_id = m.user_id
      WHERE m.room_id = c.room_id AND m.joined_at <= c.created_at
      AND COALESCE(k.change_id, 0) < c.change_id
      AND EXISTS (SELECT 1 FROM room_key_envelopes e WHERE e.room_id = c.room_id
        AND e.sender_user_id = c.sender_user_id AND e.chain_id = c.chain_id
        AND m.user_id = ANY (e.recipient_user_ids))))
  ORDER BY c.created_at LIMIT 1000)
UPDATE chat_messages c SET sealed = NULL, expired_at = now() FROM due WHERE c.id = due.id;
```

**Edits** use their own `created_at`, `change_id` and chain, and the original's `created_at` for the
question who had joined. **Direct messages** have two readers, and both marks must have reached
the row. Partial indexes on `created_at` and on `(sender_user_id, chain_id)`, where the content is
not NULL, keep the sweep cheap.

**Tested** on a throwaway PostgreSQL 17 with the real schema (migrations 1 to 24 and the planned
columns and constraints): 200,000 room messages and 7,803 edits over 100 days, 10,000 chains with
174,200 wraps, 20 rooms of 20 members. Four rooms were Full history. The others had members who
never synced, were away for 3 or 6 weeks, joined five days ago, or were left out of every third
chain. A separate program, which decides row by row in Python, compared the result: no message,
edit, wrap or envelope was deleted too early or kept too long, in two different sets of members.
Full history rooms kept everything. A second pass found nothing. The sweep used no change number. A
batch of 1000 messages took 49 to 100 ms, a batch of 1000 edits 75 to 116 ms, 10,000 wraps 262 to
298 ms. Deleting everything that was due took less than 4 s. PostgreSQL ran without fsync, so real
times are higher.

The sync query returned 50 items in 1 to 10 ms, and paging through a room of 10,418 items gave each
of them once. The statement for direct messages was tested earlier, on simplified tables with
40,000 messages. It deleted nothing while the setting was 6 days old, or with a setting of 0.

### 8.4 The rest of the server

- **Who is told.** `ServerAuthSuccess.messageRetention{days, holdDays, historyId}`, and
  `ServerMessageRetention` to everyone when an admin changes it
  (`ClientAdminSetMessageRetention`, built like `ClientAdminSetVideoSettings`). The conversation
  info says "The server deletes encrypted messages after 7 to 30 days. Your copy stays on this
  device." In a Full history room it says "The server keeps the encrypted messages of this room
  without a time limit, so that new members can read them." `docs/user-guide.md` and
  `docs/server-configuration.md` say the same (decided, D23).
- **Existing data** (D24). `message_retention_since` is set by the migration and again when the
  setting goes from 0 to a number. Every old message counts as sent at that moment, so nothing is
  deleted in the first N days and nothing uncached in the first 30.
- **The conversation list.** `lastEnvelope` is empty for an expired message. The client takes the
  preview from its cache, or shows "Encrypted message".
- **Unread counts** do not change.
- **Attachments** keep their lifecycle: the row stays, so the file stays bound to it and counts
  towards the quota. Deleting files after a time is a separate setting for later (section 13).
- **Edits** count from their own time. Editing an old message whose original has expired works,
  because the edit is a complete sealed message.
- **Restored databases.** `historyId` is 16 random bytes made by the migration. After restoring an
  older backup, change numbers and envelope IDs are handed out a second time, so the operator has to
  run a small helper that makes a new ID; the restore instructions must say so. When it differs
  from the one a client knows, the client sets its change and envelope cursors to 0 and syncs
  again. The cache files stay, because content is found by its signed client message ID and never by
  the server's number. A mark or a line (section 7.3) with another ID is ignored. A cursor above
  the server's newest number is treated the same way without the helper.
- **What a restore costs.** The server then also has older key bundles. Until an account signs in
  again and publishes its current key, others seal to a key its owner has deleted, and those
  messages are lost to the owner (they see D32's text). *Rejected:* deleting all bundles at a
  restore. Members would then be left out of new chains, and in the model that lost about nine
  times as many messages. A restore can also bring back messages that their authors had deleted.
  The clients' caches know better and keep them hidden.
- **`deploy/sql`:** a new `set-message-retention.sql`, which reaches a running server by the
  existing notifications, and `message-retention-status.sql`: how many rows have content, how many
  wait for whom. `delete-v1-history.sql` (#257) is still useful on servers with retention 0.

## 9. Two copies of an account, and backups

This is the largest change for users. Today every copy of a profile can read everything, because
the server has it all. `docs/client-configuration.md` even describes what happens to `device_id`
when a profile is copied to another machine. The history on the device becomes the history.

**What a user sees for a message that cannot be read any more.** The row keeps its place, sender
and time. The text is "This message is no longer on the server, and this device has no copy." Many
in a row are folded into one line, "128 messages are no longer available", with a link to the
explanation in the user guide. It never looks like "could not be decrypted" or "deleted", which
mean something else.

**One account on two computers at the same time:**

| Until | What the second copy can read |
| --- | --- |
| F0 to F3 | Everything |
| F4 | Only what was sealed before the first copy's next rotation |
| F5 | The same |

From F4 on, the account's current key belongs to one installation. The other one is refused when it
publishes or rotates (D19) and shows: "Another copy of this account renewed its encryption keys on
3 January. New encrypted messages can't be read here. **Use this copy instead**". That button makes
a new key and swaps the roles.

**The stale copy is read-only for encrypted conversations.** It keeps its cache and shows new rows
without their text. It cannot send there, because the server refuses the wrap it makes for itself
(D30), and it must not ask other members for room keys: they would seal them to a key it does not
have. It does not rotate on its timer and reports no marks. Unencrypted rooms and messages keep
working on both copies. The copy knows its state for certain, since the refusal contains a bundle
signed with the account's own identity key. It still fetches what was sealed to the keys it has, and
then deletes all of them by the same rules (R5 and R6). Otherwise a forgotten laptop would keep the
old keys for ever.

This is honest but strict. #86 (a key per device) is the real answer. The maintainer decided on
2026-12-24 that F4 does not have to wait for it. "Fetched" has the same limit: a mark is per
account, so one copy's report counts for both. That is why nothing is ever deleted before N days,
whoever has fetched it.

**The key backup** (PR #278) gets version 2:

- After the version 1 block follows a stream of sealed 64 KiB chunks, built like
  `common/attachment_e2ee.odin`, under
  `HKDF-SHA256(argon2id key, "haychat-key-backup-cache-v1")`. It contains the cache files as they
  are, each with its server, conversation and length. They open after an import because the
  identity key is in the same backup.
- A checkbox **Include my messages (57 MB)**, on by default (decision 2).
- The key stores in it contain the account's current encryption key per server and `room_chains` of
  Full history rooms. Older keys, the keys of other rooms and all ratchet states stay out: they
  would undo the deletion.
- **From F4 on the client rotates just before it writes the file**, and waits for the servers'
  answers, so that the key in the file stays the current one for up to 7 days. A restored backup
  can then read what was sent in that time. *Rejected:* rotating right after the export, so that
  the file's key receives nothing more. It protects little, because the file is encrypted with a
  passphrase and contains the identity key anyway, and it would make every restored backup blind
  from the first minute.
- The user guide says today that keys do not change, that an old backup still opens everything and
  that old messages are on the server (PR #278's text). This has to change with F4.

**What a restored backup can read:**

| Messages | With the cache in the backup | Without |
| --- | --- | --- |
| Before the backup | All | Full history rooms, and what the server still has that was sealed to the key in the backup |
| Between the backup and the loss, before the next rotation | Those the server still has | The same |
| Between the backup and the loss, after a rotation | None: that key died with the device. Full history rooms: yes, from other members | The same |
| After the import | All. It makes a new key at once. | All |

**The app reminds people** (D35, with F4 at the latest). When F4 first rotates, and after that when
the last backup is older than 30 days and new encrypted messages have arrived since, a line above
the conversation list says: "Your last backup is 5 weeks old. If you lose this computer, the
messages since then are lost too. **Back up now** · **Remind me in a week**". It never covers
anything and can be turned off in Settings → Keys (`backup_reminder_days`, default 30, 0 for never).
The client stores the time of the last backup. Automatic backups come later (section 13), and
they need answers of their own, first of all where the passphrase comes from.

With a weekly backup, a lost computer costs at most about a week. An old backup in the wrong hands,
with its passphrase, opens its own messages and those sealed to the key it contains, and nothing
later (as long as the thief does not take over the account).

## 10. The double ratchet for direct messages (F6)

### 10.1 What the published designs say

- **Double Ratchet** ([DR]): both sides advance a chain key per message and mix a new
  Diffie-Hellman result into a root key whenever the conversation changes direction. Old keys are
  deleted, and a session recovers from a stolen state after a round trip.
- **PQXDH** ([PQXDH]): starts a session with someone who is offline, using keys they published
  before: a signed prekey, replaced "once a week or once a month", a last-resort ML-KEM key and
  one-time prekeys. The old prekey is kept for a while and then deleted.
- **SPQR and the Triple Ratchet** ([DR] 5 and 6, [Braid]): run a second, post-quantum ratchet next
  to the first and combine both message keys. ML-KEM keys are large, so the *ML-KEM Braid* cuts
  them into pieces spread over many messages, with an erasure code. That is for "bandwidth-limited
  applications".
- **Sesame** ([Sesame]): manages many sessions between devices. If both sides start one at once,
  each sends on the session it last received on, and they converge.

### 10.2 The construction (D25)

HayChat is not short of bandwidth in that sense: a direct message is 2769 bytes today. So both
kinds of keys go into **one** ratchet, whole, at every step. The specification calls putting a KEM
into the Double Ratchet "elegant" and rejects it only for its size ([DR] 5).

```
Step s of a session. The initiator makes the even steps, the other side the odd ones.
  own    = fresh X25519 pair and fresh ML-KEM-768 pair
  peer   = the public keys of step s-1; for s = 0 the recipient's key bundle (F4)
  (ct, ss_mlkem) = Encaps(peer ML-KEM key);  ss_x25519 = X25519(own private, peer X25519 key)

  RK_s || CK_s = HKDF-SHA256(salt = RK_(s-1), or 32 zero bytes for s = 0,
                             ikm  = ss_mlkem || ss_x25519,
                             info = "haychat-dm-ratchet-step-v1" || sessionId (16) || s (u32)
                                    || SHA-256(context || step record without its signature),
                             length 64)
  messageKey_i = HKDF-SHA256(CK_i, info = "haychat-dm-ratchet-msg-v1")
  CK_(i+1)     = HKDF-SHA256(CK_i, info = "haychat-dm-ratchet-chain-v1")
  context      = serverIdentityKey || senderId || recipientId || both identity keys
```

Each side sends its next step only after it has received the other's latest, so the steps form one
line without branches. A step's private keys are deleted when the other side's next step has been
received. As in the envelope, an attacker has to break both X25519 and ML-KEM.

```
Step record, 2402 bytes                        Message, 133 + ciphertext (405 for a short one)
  0     1    version = 1                         0   1   version = 1
  1     1    kemAlgorithm = 1                    1   16  clientMessageId
  2     16   sessionId                           17  16  sessionId
  18    4    step                                33  4   step
  22    4    previousCount                       37  4   index
  26    8    the recipient's keyId (7.1)         41  24  nonce, random
             (step 0, else 0)                    65  4   length
  34    32   X25519 public key                   69  n   padded text and tag
  66    1184 ML-KEM-768 public key                   64  Ed25519 signature,
  1250  1088 ML-KEM-768 ciphertext                       "haychat-dm-ratchet-message-v1"
  2338  64   Ed25519 signature,
             "haychat-dm-ratchet-step-v1"
```

Both signatures cover their label, the context and every byte before them. The text is sealed with
AAD = `"haychat-dm-ratchet-body-v1" || context || bytes 0..69`. The client message ID is in the
clear, as in today's direct messages, because the server's uniqueness check, the cache's index,
edits and deletes all use it. The server refuses a step 0 that does not name the recipient's current
key, as it does for every wrap (D30).

**The step record is stored on its own** (D27), like a room key envelope, in
`direct_ratchet_steps`. Signal puts the public key into every message and repeats the first
handshake until an answer comes, because messages can get lost. Here the server stores and orders
everything, so once is enough, and a deleted message does not take the key of the others with it. A
step is deleted by retention when none of its messages has content left.

**Prototype.** A throwaway Odin program ran this schedule (without signatures and context) through
200 random conversations, three times, with 9,018 to 9,253 messages each time. Both sides sent
without waiting, both started at once in more than half of the conversations, and some messages
were read only at the very end. Every message key matched on both sides, and every pair was on one
session after two quiet turns each. Making a step took 146 µs and receiving one 125 µs, plus the
signature.

### 10.3 The practical questions

- **What replaces prekeys** (D26)? The bundle that F4 rotates weekly. That is PQXDH's case without
  one-time prekeys: messages before the first answer are only as safe as that key, so for up to
  about 7 days ([PQXDH] 4.6). The first answer ends that. One-time prekeys would need a stock per
  account on the server, limits against someone emptying it, and refills. Not worth it at first.
- **Messages on step 0 are weaker, and a server can try to keep a conversation there.** Whoever has
  the recipient's bundle key and the stored step record can compute their keys. Sesame names the
  attack: a server that makes every message start a new session ([Sesame] 6.2). Three rules limit
  it. A reset is signed over the server, both accounts and the `sessionId`, and is honoured once.
  The client starts a further session only for a reset or after 7 days without an answer. And the
  key dialog shows since when a conversation has had no answered session.
- **Replays.** The client keeps 4 sessions, so a copy of an old step 0 whose session is long gone
  would look new. The cache notices it by the client message IDs, which stay even when a message is
  erased (section 4.6).
- **Sending before an answer** works: all messages go on step 0. If no answer comes for 7 days and
  the other side has a newer bundle, the sender starts a new session.
- **Both start at once:** each side keeps up to 4 sessions per contact and sends on the one it last
  received on (Sesame's rule).
- **Skipped keys:** [DR] 8.4 asks for a limit. Here none are stored, as for rooms (R2): sync brings
  messages in order, and the state keeps its place in every receiving chain that the cursor has not
  passed yet. The prototype still stored skipped keys, so this variant has to be tried first.
- **The sender's own copy.** There is no wrap for the sender any more. The message goes into the
  cache *before* it is sent, and the new state is on disk before the packet leaves. A key is thus
  never used twice, even after a crash. This costs one fsync, about 5 ms, on the worker.
- **State:** about 1.5 KB per session, one small file per contact, never in a backup.
- **Two copies of a profile** would each hold half of the sessions. This is section 9's problem
  again, and the reason why the order matters (10.4). For #86 the layout already fits: one
  session per device, told apart by `sessionId`.
- **Lost state** (D28): the client sends a signed `ClientDirectSessionReset{sessionId}`
  (`"haychat-dm-session-reset-v1"`), and the other side starts a new session. Messages the client
  never read stay unread, and the sender sees "Not read by Bob. Send again?". **Nothing is sent
  again by itself:** otherwise a thief with the identity key could ask for the old messages, and
  every contact's client would encrypt them for the thief.
- **No downgrade.** The key store marks a conversation as ratcheted. After that a static envelope
  or a plaintext from the contact is refused, as with today's encrypted flag. Both sides know the
  ratchet because the server accepts only clients of its own protocol version
  (`server/main.odin:1046`).
- **Edits** are ordinary messages on the current chain with `"replaces"`. **Deletes** stay as they
  are. **Signatures** stay on every message and step.
- **#256** (smaller direct messages) is solved by this. It should not be built separately.

### 10.4 Compared with rotation alone

| | Rotation (F4) | Ratchet (F6) on top |
| --- | --- | --- |
| A stolen key opens recorded direct messages of | about 7 days | only those sent before the first answer of a session, about 7 days; otherwise none already read |
| A passive thief is locked out after | the next rotation, up to 7 days | the next reply |
| Also protects | rooms and voice | nothing else |
| Bytes of a short message | 2785 | 405, plus 2402 when the direction changes |
| New state | one key per server | a session per contact that must never be lost or copied |
| New failure modes | few | lost state, reset, several sessions |
| Two copies of a profile | the second one stops | the second one stops |

**The ratchet does not make rotation needless.** Room keys, voice keys and the first message of
every session still use the bundle key. Rotation in turn covers most of what is gained, for all
kinds of messages, with little new code. **Decided:** F0 to F5 come first. F6 waits for #86, so
that its state is per device from the start, and for the outside review (#83) of its layout.

*Rejected:* the ML-KEM Braid: an erasure code and an ML-KEM split into halves, which
`core:crypto/mlkem` does not offer, to save bytes HayChat already spends. *Rejected:* a classical
Double Ratchet only. Its healing gives nothing against recordings and a later quantum computer
([DR] 8.11), so it would undo part of the post-quantum work.

## 11. Order of work

Each package is one pull request that can be reviewed and merged alone.

| Package | Contents | Protocol | Migration | What the user gets |
| --- | --- | --- | --- | --- |
| **F0** Named keys | 7.1, on top of protocol 43 | yes: envelope version 3, `ServerSealRefused` | yes: `key_id`, wrap size | No message is sealed to a key its reader lost |
| **F1** Message cache | Sections 4 and 5, Settings → Storage, backup version 2; after PR #278, which brings the fsync | no | no | Instant history, lasting replay check |
| **F2** Sync | Section 6 | yes | yes: `change_id`, marks | Complete local copy, smaller pages |
| **F3** Chain keys | 7.2, key store format 6 | no | no | Room keys no longer pile up |
| **F4** Key rotation | 7.3 to 7.5, key store format 7, bundle version 3, stale-copy notice, backup reminder | yes: confirmation with a line, signed refusal, newest chain | yes: the bundle's version | **Forward secrecy** for direct messages, From join rooms and voice |
| **F5** Retention | Section 8, admin setting, SQL helpers | yes | yes: `expired_at`, settings | Encrypted content leaves the server |
| **F6** Ratchet | Section 10, after #86 and #83 | yes | yes: `direct_ratchet_steps` | Per-message forward secrecy in direct messages |

**Why this order.** F0 closes a gap that exists already, and F4 depends on it. It touches nothing
that F1 touches, so both can start at once. (The brief for this design expected the cache to be the
first package. It still is the first step of the main line.) F2 needs a place to put the messages.
F3 and F4 delete keys and need a complete cache. F4 before F5, because retention protects only
against an honest server, and because after F4 the rows it deletes are useless to everyone who has
caught up: retention then takes nothing from anybody but absent members, whom the hold time covers.

F3 moves chain keys forward but never removes a chain. Removing needs the exact order of chains
and the line from the server, which come with F4.

**What an upgrade does to existing history.** F0: old envelopes stay readable. F1 and F2: the first
sync copies everything the account can still read into the cache. F3 and F4 wait for that to finish.
From then on the old rows open only from the cache, and a user who never starts the new client
loses nothing until F5's hold time ends. **After F4, going back to an older client loses access** to
everything sealed to the new keys, and the release notes have to say it.

### Tests and proofs

| Package | Unit tests | Live proof |
| --- | --- | --- |
| F0 | Vectors for the key ID and version 3 wraps, the ID the same in client and SQL; the server refuses an outdated name in every kind of envelope; a reconnecting client seals nothing before the digests (the test of section 1); no fetch loop when the same keys are signed again | A contact makes a new encryption key while the other client is offline with a message in the queue; the message arrives and opens |
| F1 | Known-answer vectors for both layouts (`dev/tools/e2ee-vectors.py`); a wrong key, a changed byte, a swapped record, another server's file, another conversation's file; a cut-off tail at every length; a file that ends at a record boundary but too early; an older copy; damage in the middle; an erased record without a Removed record; erase and rewrite, with the replay check afterwards; survives restarts | Restart, history shows with the server's sealed bytes removed by SQL; an edit and a delete reach the cache; the file replaced by an older copy, and the messages come back |
| F2 | Every line of 6.3's table; marks with another `historyId`; From join cut; several edits of an old message, all versions; the lock against skipped numbers | A client that was away gets messages, edits and deletes in order; a second client under the same account |
| F3 | After use, the key is neither in the key store nor in memory (recording allocator); both columns of the crash table in 7.2; one's own message after a crash before the echo; a second envelope does not move a position back; R1, R2 | Kill the client between showing and flushing, restart, compare all messages, the sender's too |
| F4 | R3 to R10 and the crash table in 7.5, each with a clock that jumps both ways; every bundle case with "verified"; a server that never finishes, one that refuses, one that invents a refusal; two copies whose timers both run out; an answer to a key request for an older chain (D34) | Rotate with messages and voice in flight; an old copy is refused and says so; a copied database and the new profile no longer open an old message |
| F5 | Every row of the table in 8.1; the constraints; an upgraded database with old rows; 0 keeps everything; the comparison program of 8.3 | Rows aged by SQL; an absent member; Full history untouched; the conversation list and unread counts; a restored database |
| F6 | The prototype's random conversations as a test; vectors; reset, also replayed; no downgrade; no key used twice after a crash | Both offline in turn, both starting at once, lost state |

**A random test comes with F4.** It plays section 7.6's events against the real client state and
fails when a message is lost that section 12 does not list. It should include what the model left
out: a lying server, voice keys, unchecked chain keys, a changed identity, and Full history rooms.
Random events alone found one of the mistakes only once in 520 runs, so each rule also gets a
test of its own.

The harness needs `cache-stats`, `key-rotate`, `retention-set DAYS HOLD` and `sync-status`.

**Measurements** to add to `docs/e2ee-measurements.md`: section 1's rows on Linux and Windows, the
first sync of 10,000 messages, bytes per sign-in, and the direct message page. Budgets: no fsync
on the UI thread; opening a conversation with 10,000 cached messages within 50 ms; a rotation adds
at most 5 ms to a sign-in.

**Documentation** per package: `docs/protocol.md`, `docs/user-guide.md` (what is kept where, what
a lost device means, what "verified" means after a renewed key), `docs/client-configuration.md`,
`docs/server-configuration.md` and `docs/rooms-and-accounts.md` (retention, and that Full history
rooms have none), `docs/testing-harness.md`, the `AGENTS.md` files, and the limitation in
`docs/plan/e2ee-design.md` 1.3.

## 12. What can go wrong

### 12.1 What a user can lose, and what they are told

A loss that is not in this table is a bug. F0 to F3 lose nothing: the server still has
everything, and the client still has the keys. They only add clearer messages.

| From | What is lost | When | What the user sees |
| --- | --- | --- | --- |
| F0 | Nothing new. Messages sealed to a key that no longer exists (as today) | The encryption key was lost, or sealed before F0 | "This message was sealed to a key this device no longer has." |
| F4 | All direct messages and From join history since the last backup | The computer or the profile is lost | Before: the backup reminder. After an import: "This message is no longer on the server, and this device has no copy", many in a row folded into one line |
| F4 | Messages sent after a rotation that followed the backup, until the import | A backup is restored | The same line; the import dialog says it beforehand |
| F4 | Reading and writing encrypted messages | A second copy of the account is not the one with the newest key | The notice of section 9, with **Use this copy instead** |
| F4 | Room messages from a chain whose key the member never got | Left out when the chain began (no usable key, or a changed key the sender had not accepted), and nobody answered within 24 h of signed-in time, or asked after about a week | "You can't read this message. Its key never reached this device." |
| F4 | What was not fetched within 48 h of signed-in time | The server never lets the client finish (R6), a damaged room log is not repaired in time | "Some messages from before 3 January could not be fetched in time", with the conversations |
| F4 | New encrypted messages on one server | That server has refused the client's new key for 7 days of signed-in time (R7) | A warning from the first day on, which names the consequence |
| F4 | Messages in the damaged part of a cache file whose keys are gone | A damaged disk, or a file replaced by an older copy | "39 messages of this conversation were damaged on this device and could not be fetched again." |
| F4 | Messages that arrived but were not yet opened | The key store file is lost or damaged. The cached messages stay readable, because their key comes from the identity key. | The client makes a new key and says so; the rows show D32's text |
| F4 | Messages sent between a database restore and the owner's next sign-in | The operator restored an older backup, which has older key bundles | D32's text |
| F5 | Messages older than the hold time | The user was away for longer than that (30 days by default), or their disk was full for that long | "This message is no longer on the server, and this device has no copy." |
| F5 | Messages in a damaged part of a cache file, also with the key at hand | They are older than N days and everyone had them | The damage text above |
| F6 | Direct messages that were not yet read | The session state is lost | The row's text; the sender sees "Not read by Bob. Send again?" |

Two losses exist today and stay: a message that was typed but not yet stored by the server when the
program ends, and messages of a room that a member had not fetched before they were removed from it.

### 12.2 Risks

| Risk | Answer |
| --- | --- |
| **A bug in the cache destroys the only copy of somebody's history.** The most serious one. | F1 and F2 run while the server still has everything. F3 to F5 should not ship in the same release as F1. |
| Keys are deleted although the disk only pretended to write | The server keeps the content for at least N days, but after the deletion nobody can open it. Damage is noticed and named (section 4.4). The user guide recommends backups. |
| Users expect their history on a new computer | The backup includes messages by default, and the client reminds people to make one (D35) |
| "Forward secrecy" is read as "a stolen laptop is harmless" | Section 3's table goes into the user guide in plain words |
| Someone keeps two copies running | A clear notice with one button. #86. |
| A server claims mass deletions | Hidden, erased only after 7 days |
| People no longer hear about renewed encryption keys (D18), so a client bug that swaps keys goes unnoticed | The key dialog shows the date of the last renewal, and a changed identity key still warns |
| Hand-built cryptography | F1's and F6's layouts go into #83's scope. F6 waits for it. |

## 13. Follow-ups, not in this plan

- Automatic backups (decided on 2026-12-24 to come after the reminder).
- The cache key in the OS keychain (decision 1's second half).
- Deleting messages from the device after a time, per conversation. This is the only real
  protection against a device thief, and the cache makes it simple.
- Retention for attachments.
- Search, and reading offline.
- A key per device (#86).
- One-time prekeys, if F6 shows a need for them.

## 14. What the maintainer decided

All on 2026-12-24. There are no open questions at the moment. The last column says what a decision
means for users as far as it goes beyond the question.

| # | Question | Decision | Worth knowing |
| --- | --- | --- | --- |
| 1 | How long does the server keep messages for someone who has not fetched them? | 7 days once everyone has them, at most 30 days otherwise, both adjustable (D22) | In rooms with a member who is rarely there, 30 days is the usual case (8.1) |
| 2 | May key rotation end the use of one account on two computers until #86 exists? | Yes, with a clear notice (D16) | The other copy cannot write encrypted messages either, and one button swaps the roles (section 9) |
| 3 | May Full history rooms keep their longer chains (1000 messages or 7 days)? | Yes (D13) | |
| 4 | Does retention also delete sealed room messages and edits in From join rooms? | Yes (D23) | |
| 5 | Does the ratchet wait for #86 and the outside review (#83)? | Yes (10.4) | Until then a stolen key opens about 7 days of direct messages |
| 6 | Does a contact stay "verified" when their encryption key is replaced? | Yes, if their identity key signed the new one (D18) | |
| 7 | Who makes sure that there is a backup? | The app reminds people, with F4 at the latest. Automatic backups are a follow-up. (D35) | |
| 8 | Is there a time limit in Full history rooms? | No. The docs for users and operators say so clearly (D23) | |
| 9 | Is the cache limited, and what happens to messages the server removes? | No size limit. They stay in the cache for 7 more days, hidden (D6, D8) | A message its *author* deletes is erased at once |

## Sources

- **[DR]** T. Perrin, M. Marlinspike, R. Schmidt, *The Double Ratchet Algorithm*, revision 4,
  2025-11-04: <https://signal.org/docs/specifications/doubleratchet/>. Section 2.2 (message keys
  may be stored), 5 (Sparse Post-Quantum Ratchet), 6 (Triple Ratchet), 8.1 (secure deletion), 8.4
  (skipped keys), 8.11 (recordings).
- **[PQXDH]** E. Kret, R. Schmidt, *The PQXDH Key Agreement Protocol*, revision 3, updated
  2024-01-23: <https://signal.org/docs/specifications/pqxdh/>. Section 3.2 (replacing prekeys),
  4.6 (key compromise without one-time prekeys).
- **[Braid]** R. Schmidt, *The ML-KEM Braid Protocol*, revision 1, updated 2025-09-26:
  <https://signal.org/docs/specifications/mlkembraid/>.
- **[Sesame]** M. Marlinspike, T. Perrin, *The Sesame Algorithm*, revision 2, 2017-04-14:
  <https://signal.org/docs/specifications/sesame/>. Section 4.2 (old sessions expire), 6.2 (deleting
  prekeys although the server objects; forced new sessions).
