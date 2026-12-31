# HayChat: forward secrecy for chat (2026-12-24)

> **Status (2026-12-24).** Design for #85. All questions are answered (section 14). **F0 is built**
> (protocol 49, section 7.1 and `docs/protocol.md`), with the key commitment (D39) added while
> building it. **F1 to F3 are approved for building.** On the same day the maintainer decided the
> order: F0 to F3 come first, then several devices per account (#86, packages MD1 to MD6 of PR #288,
> which is merged and has the two rules that F4 needs, section 9), then F4, F5 and F6. So F4 to F6
> are written here for accounts with several devices, and F0 to F3 so that devices only have to be
> added. Protocol and migration numbers are placeholders: each package takes the next free number
> when it merges.
>
> **F1 is built as two pull requests:** F1a, the cache itself (section 4 without the backup), and
> F1b, backup version 2 with the messages (section 9). Where building it showed that this text was
> wrong or left something open, the text was corrected; section 4.9 lists what changed.
>
> **F2 is built as two pull requests:** the server with the whole protocol (protocol 53, #355), and
> the client. Section 6.4 lists what building the client settled or changed.
>
> **The work may rest after F2. There is no forward secrecy yet:** nothing deletes a key or a message
> on the server. Section 15 says what is there, what is missing, and what to know before going on.

`main` is at protocol 44 and schema migration 24 (4c7c1b5). Chat is end-to-end encrypted, but
every encrypted message stays readable for as long as the profile's keys exist: the server keeps
each message with the wrapped key that opens it, and each profile has one encryption key for life.
Whoever gets that key later can read everything ever sent to it.

This document designs the way out: keep the readable history on the user's own device, then
delete the keys that open the old ciphertext. That property is called **forward secrecy**: a key
stolen today does not open yesterday's messages.

Read this file, `AGENTS.md`, `client/AGENTS.md`, `server/AGENTS.md`, `docs/plan/e2ee-design.md`
(sections 3 to 6) and `docs/plan/2026-12-04-post-quantum.md` (sections 4 and 5) before starting a
package. For F4 and later, read `docs/plan/2026-12-24-multi-device.md` (PR #288) too. It is cited
here as **[MD]** with its section numbers, and its rules are not repeated here. Where the two differ
on devices, it is right.

**The short version**

- **F0, named keys.** Every wrapped key says which encryption key it was made for, and the server
  refuses one made for an outdated key. This closes a gap that exists today.
- **F1, the message cache.** The client keeps every encrypted message it has verified in an
  encrypted file on disk.
- **F2, sync.** The client fetches everything it is missing, in order, and tells the server how
  far its cache reaches.
- **F3, chain keys.** The key store no longer keeps the keys of room messages that are in the
  cache, and sending chains get shorter.
- **MD1 to MD6, devices** (PR #288). Every computer of an account gets keys of its own.
- **F4, key rotation.** Each device replaces its encryption key every 7 days. The old one is deleted
  as soon as the device has everything that was sealed to it, usually within a minute. This is the
  step that gives real forward secrecy.
- **F5, retention.** The server deletes encrypted messages and room keys after 7 days, once every
  device of every reader has them, or after 30 days at the latest. Where somebody has a computer
  that is rarely on, 30 days is the usual case.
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
- **Several devices per account** (#86). That is [MD]. This document says what each package needs
  from it (section 9).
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
| 1. Cache key derived from the profile | The key lies next to the cache. The encryption helps only when the cache leaks without the rest of the profile. | Follows it and says so in the user guide. The key is a random one kept in the profile and not computed from the identity key, because [MD] locks that one away (D3). Later it can move to the OS keychain. |
| 2. Cache in the backup, on by default | PR #278's file is one block of at most 32 MiB; 100,000 messages are 57 MB. It also leaves out room keys "because the server keeps every envelope", which stops being true. | A second backup version with a streamed section (section 9) |
| 3 and 5. Full history rooms | Decision 5 says that envelopes are deleted after a time. In a Full history room members need them to give old messages to newcomers. | No retention there at all, **decided** (D23). The guides for users and operators say it plainly. |
| 4. Chains of 100 messages or 24 hours | In Full history rooms the chains are kept anyway (decision 3), so shorter chains protect nothing there. They cost storage for good: about 870 MB instead of 124 MB a year with 100 members and 20 daily writers whose clients keep running. | Shorter chains in From join rooms only, **decided** (D13) |
| 5. Delete "after a time or after a recipient has fetched" | Two separate problems. Deleting on fetch loses messages when a client crashes before saving them, and takes them from the account's other computers. Deleting after a flat 7 days loses the messages of anyone on a two-week holiday. | Both conditions together, with an upper limit of 30 days, **decided** (D22) |
| 5. "Envelopes and sealed direct message rows" | Without its key envelope, a sealed room message is ciphertext nobody can open. | Deletes those too, **decided** (D23) |
| 6. A double ratchet | Its state belongs to one installation. Two copies of one profile cannot share it. Key rotation already has the same problem. | Devices with keys of their own come before the rotation, and the ratchet also waits for the outside review (#83). Both **decided** (sections 9, 10.4 and 11). |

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

**Where "about 7 days" does not hold.** Three cases are left, and this design does not solve them:

- **A server that never comes back.** The time limits for deleting old keys (R6 and R7 in section
  7.4) count only time spent signed in, so that a holiday costs no messages. The last keys for a
  server that is gone therefore stay on the device until the user removes that server.
- **A server that works together with a key thief.** It can confirm the user's new key and go on
  handing the old one to contacts. They cannot tell, since the old bundle was once genuine. The
  thief then reads new messages, and the user does not. The user's client warns when it receives
  such a message (section 7.3). If the server holds them back as well, nobody notices.
- **A room whose member log failed its check.** Its room keys cannot be processed, so every rotation
  ends by the 48-hour limit until the log is repaired. The old key lives up to two days of
  signed-in time longer each week, and what had not been fetched in that room by then is lost.

**F3 and F5 alone do not protect against a server that keeps copies.** They rely on the server
really deleting. Only F4 and F6 delete the key that opens those copies. That is why rotation
comes before retention in this plan.

What is **not** protected, whatever is built:

- **The device with its cache.** Deleting messages is the only thing that helps there. A deleted
  message is erased from the cache (D8), and so are its earlier versions.
- **What comes after the theft.** A thief who can sign in reads what comes next. Rotation stops a
  *passive* thief after the next rotation: the new key is random and was not stolen. Against one who
  signs in with a stolen computer's keys, removing that device helps ([MD] 12, package MD6).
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
| D30 | A wrap for an outdated key | Refused by the server in the statement that would store it: every wrap must name *a* current key of its account. No grace time: the sender fetches the new key and seals again. |
| D31 | Contacts' keys after a reconnect | Not used for sealing until the server has confirmed them in this session |
| D32 | A wrap for a key the client does not have | Its own failure, shown as such. No other key is tried, and the wrap is not reported as broken. |
| D36 | How the signed part names its wraps | By the root of a hash tree, not by a list. Wraps are ordered by account and key name. Several devices (#86) then need no further version. |
| D39 | What ties a message to one key | 32 bytes derived from the message key, inside the signed part of every version 3 envelope and version 2 room message. Everyone who opens a message compares them first. |
| **The cache (F1)** | | |
| D1 | What is cached | Encrypted room and direct messages the client verified and opened, and their edits. Plaintext conversations are not. |
| D2 | What a record holds | The signed bytes as the server delivered them, plus the one message key that opens them |
| D3 | Cache key | A random key per file, wrapped under a random *storage key* of the profile. Not derived from the identity key. |
| D4 | Files | One per conversation, append-only, written by a worker thread that fsyncs in groups. The key store records how far each file reaches, so a shortened or older file is noticed. |
| D5 | Who decides which messages exist | The server's list, as today. The cache only supplies content. |
| D6 | Size (**M**) | No limit and no automatic pruning. Settings shows the size. |
| D7 | A verified message | Stays verified. The record names the identity key it was checked against. |
| D8 | Deletes (**M**) | Signed by the author: erased at once. Only the server's word: hidden at once, erased after 7 days. |
| **Sync (F2)** | | |
| D9 | How a client catches up | A change number per message and per edit, fetched upwards from the client's cursor |
| D37 | How it learns *where* something changed | Rooms: from the room list, which has no limit. Direct conversations: from a paged question "which ones changed after X?". Never from the conversation list, which ends after 100. |
| D10 | "Fetched" | Two numbers per device. The *cursor* says how far this device has finished, and decides which keys go. The *mark* stops in front of the first message that the server still has for it and it could not read. Only the mark is reported (section 6.3). |
| **Chain keys (F3)** | | |
| D11 | Which keys stay | Only the position after the last flushed message of each chain. Keys of skipped messages are never stored. |
| D38 | Order within a chain | The server refuses an index that is not above the highest one it has seen on that chain |
| D12 | Order | Verify, show, flush to the cache, then advance the stored key, then report. The same for one's own messages. |
| D13 | Shorter chains (**M**) | 100 messages or 24 hours in From join rooms. Unchanged in Full history rooms. The *verified* log says which kind a room is. |
| D14 | Requests for keys | A sender keeps the first key of its own chains until the encryption key they were wrapped for is deleted, and answers every current member who was a member in that epoch (from MD4 on, each of their devices). Full history rooms are unchanged. |
| **Encryption key rotation (F4)** | | |
| D15 | When | Every 7 days, each device on a timer of its own, whatever the server says; and before a backup is written (**M**) |
| D16 | Which key | A fresh random one, per device and server, not derived from the old one |
| D17 | Old key | Deleted once the device has finished with everything the server held when it confirmed the new key. If a server prevents that, after 48 hours of being signed in. |
| D18 | Contacts (**M**) | Accept a newer bundle from a device on the account's list silently; "verified" stays. MD2 builds this, because MD5 already renews keys. |
| D19 | Two copies of *one* device that both rotate | A new bundle names the key it replaces. If that is not the server's current one for this device, it is refused, and the answer contains the signed bundle the server has. The copy then asks the user and becomes a device of its own ([MD] 10.2). |
| D33 | What the bundle signature covers | Also the server it was made for. MD2's bundle does that ([MD] 5.4). |
| D34 | The newest chain | Per sending *device*. The server accepts its messages only on that one. "Newest" goes by the chain's *first* envelope. |
| D35 | Backups (**M**) | The app reminds people to make one. Automatic backups are a follow-up. |
| **Server retention (F5)** | | |
| D20 | Setting | Days to keep, default 7, 0 for ever, 1 to 365; changed by admins, announced to everyone |
| D21 | What stays | The row: ID, sender, time, client message ID, chain position, edits' numbers, file links |
| D22 | When content goes (**M**) | Older than the setting **and** cached by every device of every reader, or older than the hold time (default 30 days, adjustable) |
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
opening the record and the evidence in it: about 4 µs together, and some 70 µs for the signature
(section 5).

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

```
storageKey   = 32 random bytes, one per profile, made once
cacheWrapKey = HKDF-SHA256(ikm  = storageKey, salt = none,
                           info = "haychat-message-cache-key-v1" || serverIdentityKey (32))
fileKey      = 32 random bytes, new for every file and for every rewrite of a file
```

**The storage key** (D3) has a file of its own, `storage.key` next to `config.json`, mode 0600, 48
bytes: magic `"HCSTORKY"`, version 1 (one byte), seven zero bytes, the key. It is written and
flushed before the first cache file and never changed. It is not a field in `config.json`, because
`loadConfig` and `saveConfig` go through one struct (`client/config.odin:199` and `:225`), so an
older build would drop the field the next time it saves, and with it all cached messages.

*Rejected:* deriving the key from the identity key, as the first draft had it. It would save the
file, since the identity key is in the profile and in every backup anyway. But with several devices
the identity key becomes the account key, which is locked with a passphrase and is not on the disk
in the clear ([MD] 4.2). The cache must open without it, and every file would then need a new
header.
*Rejected:* the encryption key. F4 deletes it every week.

Protection is the same as with a derived key: whoever has the whole profile directory can read the
cache. The random `fileKey` in between has a use of its own: a file rewritten after deletions gets
a new key. If the storage key moves to the OS keychain later, only `storage.key` changes.

If `storage.key` is missing or damaged while cache files exist, they cannot be opened. They are
moved aside and the client starts new ones (section 4.4).

### 4.3 File layout, version 1

`cache/<server fingerprint>/r<roomId>.hcmsgs` and `d<peerUserId>.hcmsgs` next to `config.json`,
mode 0600, in a directory with mode 0700. Integers are little-endian.

```
Header, 176 bytes
  0   8   magic "HCMSGLOG"
  8   1   version = 1
  9   1   keySource: 1 = the profile's storage key
  10  1   conversation: 1 = room, 2 = direct
  11  5   zero
  16  8   this account's user ID
  24  8   room ID, or the other account's user ID
  32  32  server identity key
  64  16  fileId, random
  80  16  replacesFileId: the file this one was rewritten from, or zero (section 4.9)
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

Body of a message (kind 1)
  0   8   message ID          |
  8   8   sender's user ID    | as the server first gave them
  16  8   time, Unix µs       |
  24  16  client message ID
  40  32  the identity key its signature was verified with
  72  1   evidence: 1 = sealed room message (v1 or v2), 2 = direct envelope v1,
                    3 = direct envelope v2 or v3 core
  73  32  message key
  105 4   length
  109 n   evidence; for direct messages the recipient's identity key (32) comes first,
          because the signature covers it

Body of an edit (kind 2)
  0   105 as above, with the edit's own ID, time and client message ID
  105 8   the original's message ID
  113 16  the original's client message ID
  129 4   length
  133 n   evidence, as above

Evidence that a device signed (since MD3; F1 did not write it):
                    4 = room message, 5 = direct envelope core, 6 = ratchet message (F6)
  0   32  device key          | the signature covers them ([MD] 5.4); the "identity key" at
  32  1   h, the named lists  | offset 40 is then the account key. The top bit of the byte with
  33  16h their names, 16     | h says that the row has the mark of [MD] 5.5.
          bytes each
  ..      the evidence as for kinds 1 and 3: of a direct message the recipient's identity key,
          then the core

Body of a Removed record (kind 3)
  0   8   message ID
  8   8   sender's user ID
  16  16  client message ID
  32  1   who: 1 = the author, signature verified; 2 = the server; 3 = the server lists it again
  33  8   when this client learned of it, Unix µs
  41  64  the delete's signature, or zero
  105 2   e = number of edits
  107 2   r = number of erased records; 0 while the message is only hidden (section 4.6)
  109 16e the edits' client message IDs
  ..  8r  the sequences of the erased records

Body of a cursor record (kind 4), first written by F2
  0   16  historyId (section 8.4)
  16  16  fileId, the file that the record was written for
  32  8   change number of the cursor (section 6.3)
  40  4   p = number of entries left behind (section 6.3)
  44  4   q = number of chains that moved since the last cursor record; 0 before F3
  48  44p sender's user ID (8), epoch (8), chain ID (16), first change number (8), count (4);
          epoch and chain are zero in a direct conversation
  ..  36q sender's user ID (8), epoch (8), chain ID (16), next index (4)
```

- A **cursor record** says how far the file is complete. It is written in the same append as the
  messages it covers, after them. It holds chain *indexes*, never chain keys: the file only grows,
  so an old key in it would open everything after it. The key store has the key at an index that
  is at most behind, and the client derives forward from there.
- **A cursor record names its file,** and in a file with another ID it says nothing. A client from
  before F2 that finds damage writes the readable records into a new file, and copies those of
  kinds it does not know as they are. The cursor would come out of that behind a gap, and a newer
  client could not see the gap any more. Whoever writes a file anew and knows cursors writes a new
  cursor record with the new ID.
- A Removed record has the delete's signature and not its `signer` ([MD] 5.4): the signature is
  checked before the record is written and never again.
- While a message is only hidden, r is 0. A second Removed record with the list is written when it
  is erased. One with `who` 3 takes the hiding back (section 4.6).
- A reader skips record kinds it does not know. A change that older builds must not skip gets a new
  version in the header, and they then leave the file alone.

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
  missing. So F1 adds to the key store, per conversation, the `fileId` and the last flushed
  sequence (`cache_files`, section 4.8), when the first hidden message is due to be erased, and
  when the account was found to be out of the room (section 4.6). F2 adds the cursor there. They
  are written after the file's fsync, grouped, at most every 10 seconds, from F3 on in the same
  write that moves the chain keys forward (step 4 of D12). The file may be ahead of the key store:
  that is an ordinary crash, and the file's own records win. If it ends before the recorded
  sequence, or has another `fileId` and does not name the recorded one in `replacesFileId`, it is
  **damaged**.
- **A record that does not open** is damage too, unless a Removed record names its sequence as
  erased. The reader looks for the next `"HCR1"` whose record opens, so one bad block loses the
  messages in it and not the rest.
- **After damage** the client writes the parts that do not read to `<file>.<file ID>.damaged` and
  goes on with the records that open, in a new file. (Not a copy of the whole file: it would keep
  the text of messages that are deleted later.) A file whose header does not open, or that belongs
  to another account, server or conversation, is moved to `<file>.unreadable-1`, and a
  `storage.key` that does not read to `storage.key.damaged-<random>`. **These copies stay for 7
  days**, counted from when they were made (their modification time), because they too may hold a
  message that is deleted later, and nobody can look for it in them. The client looks when it
  starts, for every server's directory, also when no server answers. A delete whose author's
  signature it could check takes the conversation's `.damaged` copies at once, also when the file
  does not know the message: its record may be what did not read. (A live notice names only the
  server's message ID. For a message that is neither in the file nor on screen the signature cannot
  be checked then, and only the author's word may erase: the copy goes with the next history page
  that lists the tombstone, or after its week.) What happens to the missing ones depends on the package:
  - *F1:* nothing needs to be done. The server has every message, and a missing one is verified,
    opened and appended again when its history page is shown. Nobody sees a notice.
  - *From F2 on:* the client goes back to the last cursor record before the damage, sets the direct
    cursor (section 6.2) back to the same number, lowers its mark on the server, and syncs again.
    It gets back what the server still has and a key it still holds can open.
  - *From F3 on* it also reads the room's key envelopes from the beginning, into memory only
    (section 7.2).
  - When it is done, it says how many messages are missing: "39 messages of this conversation were
    damaged on this device and could not be fetched again." (Not in F2, section 6.4.)

- **A full disk** stops the worker. The client says so, keeps its keys and reports nothing, so the
  server keeps the messages up to the hold time. Only erasing goes on (section 4.6).
- **Each device has a cache of its own.** Nothing in it is shared between computers.
- **Two clients on one profile** are already excluded by the profile lock
  (`client/profile_lock.odin`).
- **The key stores** are written by the same worker, since they are flushed from now on and no
  fsync may run on the UI thread. They go first, and again between any two things the worker does,
  so that a pin or a room's head never waits behind a file that is written anew. Whoever reads one
  from the disk waits for the worker first.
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
message IDs and chain positions. For 100,000 messages this takes 0.2 s and 44 MB of memory
(measured). Nothing is read at startup.

**The page does not wait for the file.** While the file is being read, its rows are verified and
opened as without a cache, and compared with it afterwards. Only a row that does *not* open waits,
because the file may have it. So a large file never delays the first page.

**The replay check becomes permanent**, since it no longer depends on what is loaded: a repeated
client message ID or chain position is noticed also years later.

*Rejected:* letting the cache be the list. It would allow reading offline, but then every rule
about order, gaps, deletes and access would exist twice.

### 4.6 Edits, deletes and endings

| Event | What happens to the cache |
| --- | --- |
| A verified edit | A new record. Earlier versions stay, for the edit history. |
| Deleted by its author, signature valid under the author's pin | The message and all its edits are erased at once, every record of them, and so are the `.damaged` copies of the conversation (section 4.4) |
| The same, for a message the file does not have | A Removed record is written, once. The message is not taken if it comes later, and the next page that lists the tombstone says nothing new, so it takes no `.damaged` copy that was made since. |
| Deleted with a key the author has replaced since | Like the next line. Whoever has the old key must not be able to empty the file. |
| Removed by an admin, an operator, or a tombstone without a valid signature | Hidden at once, erased 7 days later |
| The server no longer lists a message, without a tombstone (a truncated room log, an operator's SQL) | Treated as removed by the server, once a history page covers its place without it (below) |
| An admin removes a file | Nothing. The file's key is part of the signed message. The file is gone from the server. |
| The user leaves a room | The room's file is deleted. The confirmation says so. |
| The user is removed from a room | Hidden with the room, as today; the file is deleted 7 days later |
| The room is deleted | Like being removed: hidden, and erased 7 days later. A room deleted by mistake can be read until then. |
| A ban | Nothing on the device. Rooms the ban removed the account from follow the line above once the client learns of it. |
| A server is removed from the client | Its cache is deleted, and from F4 on the encryption keys for it. Pins and the name of the last confirmed key stay (so that adding the server again works). The confirmation says so and names the size. |

**"Covers its place"** means: the page was asked for after the message was cached, and the message's
ID lies between the page's oldest and newest row, or above the oldest row of the *newest* page.
Nothing *below* a page's oldest row is ever covered, also when the server says that there is nothing
older. A member who was removed from a From join room and added again gets pages that begin at the
second addition (`DATABASE_HISTORY_SINCE_*`, `server/database.odin:823`), and that must not erase
what they had read before. Such messages stay in the file and are not shown, because the server's
list decides what is (D5). From F2 on, the page must also be from the same history (section 8.4).

**Listed again.** If a page or a live update lists a hidden message as a message and not as a
tombstone, the server has taken its word back, for example after its database was restored. The
message is shown again, and a Removed record with `who` 3 stops the erasing. A message its author
deleted never comes back this way.

**A room that ended** is noticed from the room list, and only from one that arrived in this
session: a client that is offline, or whose sign-in fails, never takes a missing list for an
empty one.

**Erasing** first appends the Removed record that names the message's records and calls fsync, then
overwrites their nonces and bodies with zeros and calls fsync again: about 10 ms, whatever the size
of the file. In this order a crash leaves readable bytes that the next start erases, and never an
unreadable record that nobody announced. **When the disk does not take the Removed record**, the
zeros are written all the same, since on most file systems they need no room. The record is kept in
memory and goes with the next append that works. If the client ends before that, the next start
finds a record of zeros that nothing explains. That counts as damage, and costs nothing but the
message that was erased.

When erased records make up more than a quarter of a file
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
- **Search** is not part of F1. Reading 100,000 records takes under 0.2 s, but opening the evidence
  in them some 7 s on one core, nearly all of it for the signatures (section 5): a search through
  everything needs a thread of its own.
- **Wiping:** message keys and opened text are zeroed after use. Text that is on screen stays in
  memory as today (#197).
- **Settings → Storage** shows the size per server and has **Delete messages from this device…**.
  From F4 on its confirmation says that they cannot be fetched again.

**Is F1 useful and safe alone?** Yes. It gives history that needs no key of the account any more, a
permanent replay check, fixed message times, the evidence #267 needs, and messages that survive a
contact's identity change. The server still has everything, so a lost or damaged cache only costs
time. It has one new risk, which the user guide must name: a stolen disk now holds readable history
without asking the server.

### 4.8 What F1 builds, and what later packages add

| | F1 | Later |
| --- | --- | --- |
| Records | Messages, edits, Removed | F2 writes cursor records, F3 fills in the chain indexes |
| Key store | Format 6: `"cache_files": [{"room_id" or "peer_user_id", "file_id", "last_sequence", "erase_at", "ended_at"}]` | Each package that changes the key store takes the next format: F2 for cursors, F3 for chain positions, F4 for encryption keys |
| What gets into the cache | What the client shows: history pages, live messages, edits | F2: everything |
| After damage | The history pages fill the gap | Section 4.4 |
| Leaving a room, removal, server deletion | Section 4.6 | – |
| Key backup (F1b) | Version 2: the cache files with their keys, and the import **Only add the messages this computer lacks** (section 9) | Cursors travel inside the cache files, chain positions and encryption keys inside the key stores. No further version is needed. |

### 4.9 What building it changed

- **A removal can be taken back** (`who` 3, section 4.6). Without it a message the server listed
  again would be shown for a week and then be erased.
- **Messages under a new identity key that is not accepted yet are not cached** (section 5). F4
  has to add it.
- **`.damaged` holds only what did not read,** and whole files that do not open are moved to
  `.unreadable-N` (section 4.4). Both go after a week, and `.damaged` with the next delete by an
  author: until the review of F1 they stayed for good, and a deleted text could be read out of them.
- **A delete under a key the author has replaced** hides and does not erase (section 4.6).
- **Deletes of messages the file never had are recorded too** (section 4.6), about 170 bytes each.
  Every history page lists its old tombstones again, and without a record each of them would look
  new and take the `.damaged` copy with it. A direct conversation is cached from its first encrypted
  message on, so tombstones listed before that are recorded at the next start.
- **A message can have two records:** one that did not read when it was wanted, and the one written
  when the message was taken again. A delete erases both.
- **`replacesFileId` names the last file the key store was told of,** not the one before: a file can
  be written anew twice before the key store hears of it.
- **`cache_files` also has `erase_at` and `ended_at`** (Unix seconds), so that a week can pass
  while the conversation is never opened.
- **Rows never wait for the file** (section 4.5), and the index is four times larger than estimated.
- **A key import over another account** puts a new cache in place of the old one, in the same steps
  as the key stores (`cache.import-<random>`, `cache.old-<random>`), with the backup's messages
  when it has any.
- **The storage key is not in the backup** (F1b, section 9), and is no secret of the account: only
  this computer's files need it. Each file's own key is in the backup next to the file.
- **A second thread works on the files** while a backup is written or its messages are added: the
  backup's job. It holds a lock that the cache's thread otherwise has (`filesMutex`), for one file
  or one append at a time. The UI thread never waits for it.
- **Only conversations that are encrypted are cached.** Messages sent with "Send without encryption"
  are not: they have no sealed evidence, and the server can read them anyway. A signed plaintext
  message could be kept with an evidence kind of its own later.
- **A Full history room's member who joins late** gets old messages into the cache with the keys
  that other members forwarded, like everybody else.

### 4.10 Known gaps, to settle before later packages

- **A server that reports another account ID** (its database started over, or it lies) orphans the
  cache: the files name the old account, are moved aside as not belonging to this one, and since
  they are only kept for 7 days there, are then gone. In F1 the server has the messages, or had them
  and lost them itself. **From F4 on this must not happen on the server's word:** the client has to
  keep such files, and ask.
- **An account that was banned, or a server that cannot be reached any more,** never sends a room
  list. Nothing that waits for one happens then: ended rooms and hidden messages of that server stay
  in the files (section 4.6, "a room that ended").
- **There is no cap on the size, no switch to turn the cache off,** and the index of a conversation
  that was opened once stays in memory until the client ends.
- **Reporting a message** takes the message's key from the cache since F2
  (`State_messageReportDisclose`, `client/message_reports.odin`), and otherwise from the chain or
  the envelope. The signed bytes come from the server's own row. After F5 the reporter has to send
  them.
- **The file can hold a message that its author deleted.** **Only add the messages this computer
  lacks** (F1b) puts one back when this computer could not check the author's delete, or forgot it
  with **Delete messages from this device…**. It is not shown today, only because the server lists a
  tombstone in its place. A later package that shows messages the server no longer lists or has
  (F5) must not take "it is in the file" for "it was not deleted": it needs the server's tombstones,
  or the signed deletes, for the time before the import.

## 5. What "verified" means once the envelope is gone

The rule "never show a message whose signature was not verified against the sender's pin" stays.
The cache does not weaken it, because only verified messages enter it (D7). "Identity key" below
means the key that is pinned. With devices that is the account key, and a message is signed by a
device on the list which that key signed ([MD] 5.4). The rules stay the same.

- **The check is repeated on display,** with the identity key in the record. It proves nothing new: a
  record that opens was written by this profile after the check. But then a message has one way to
  be opened, whether it comes from the server, from the file or from a report (#267): the signature,
  the commitment to the message key (D39), the body, and no version that the client does not know.
  Whoever adds a check there does not have to think of the cache. It costs 3 to 4 ms per page, what
  a page costs without a cache too (`docs/e2ee-measurements.md`). Until protocol 49 was merged F1
  left the check out.
- **A changed encryption key** (F4) does not matter. Signatures use the identity key.
- **A new identity key that the user has not accepted yet.** Its messages are checked against the
  offered key and cached with it, but not shown until the user accepts it. The keys that open them
  are deleted like all others, so waiting would lose them. *This comes with F4, which deletes those
  keys.* F1 caches only what it shows: such a message is not cached, and is opened from the server
  once the user has accepted the key, which F1 makes work without a restart. Before F1 such a
  message is refused, and stayed refused in the running client even after the user accepted the key
  (`client/e2ee_state.odin:747`).
- **A changed identity key.** Today, trusting a contact's new identity makes the old envelopes
  unreadable, because their AAD names the old key (`State_directIdentityFor`,
  `client/direct_messages_e2ee.odin:82`). With the cache they stay readable. When the record's key
  is not the current pin, the message says "Sent with an earlier identity key". If the earlier key
  was an impostor's, this is how the user sees which messages came from them.
- **Report message** sends the evidence and the message key. The admin's client checks the
  signature with the identity key the *server* has for the account, never with the one in the
  report, and the key with the signed commitment (D39). For an edit it sends the version the
  reporter saw. The report must carry the signed bytes itself, because after F5 the server may no
  longer have them. #267 should be built that way from the start.

F1 therefore needs an open procedure that also returns the message key, and one that opens the
evidence with it. #267 (protocol 48) needed the same two and was merged first, so the cache uses
those: `openDirectMessage` with `disclosedKey`, `directMessageEvidence`, `openDirectMessageEvidence`
and `openRoomMessageEvidence`. Since F0 they all end in `openMessageBody`.

## 6. Sync (F2)

A key can only be deleted when every message it opens has been saved. Today a client only loads
what the user scrolls to. F2 makes it fetch everything, with a definite end.

### 6.1 Change numbers

Every message and every edit gets a `change_id` from one sequence. A deleted message gets a new
one. "What changed since my last visit" is then one question with one number as its answer, and
it includes the edit of a two-year-old message. Message IDs alone cannot do that.

Migration 31, shortened (the whole of it is in `server/database_migrations.odin`):

```sql
CREATE SEQUENCE message_changes AS BIGINT;
CREATE FUNCTION haychat_next_message_change() ...    -- takes the advisory lock, then nextval
CREATE FUNCTION haychat_newest_message_change() ...  -- waits for that lock, then the last value
ALTER TABLE chat_messages ADD COLUMN change_id BIGINT;
ALTER TABLE chat_message_edits ADD COLUMN change_id BIGINT, ADD COLUMN room_id BIGINT;
-- direct_messages and direct_message_edits the same way, with recipient_user_id instead of room_id.
-- The old rows are numbered in one statement; then NOT NULL, and
-- DEFAULT haychat_next_message_change().
CREATE TRIGGER chat_messages_changed BEFORE UPDATE ON chat_messages FOR EACH ROW  -- a new number
  WHEN (OLD.deleted_at IS DISTINCT FROM NEW.deleted_at OR NEW.edit_count < OLD.edit_count) ...
CREATE INDEX ON chat_messages (room_id, change_id);
CREATE INDEX ON chat_message_edits (room_id, change_id);
CREATE INDEX ON direct_messages (sender_user_id, recipient_user_id, change_id)
  WHERE envelope IS NOT NULL OR deleted_at IS NOT NULL;
CREATE INDEX ON direct_message_edits (sender_user_id, recipient_user_id, change_id)
  WHERE envelope IS NOT NULL;
ALTER TABLE room_members ADD COLUMN joined_change_id BIGINT NOT NULL DEFAULT 0;  -- by a trigger
CREATE TABLE room_sync_marks (
  device_id BIGINT NOT NULL REFERENCES user_devices(id) ON DELETE CASCADE,
  room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
  change_id BIGINT NOT NULL, envelope_id BIGINT NOT NULL DEFAULT 0,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (device_id, room_id));
-- direct_sync_marks (device_id, peer_user_id, change_id) has no envelope_id.
ALTER TABLE server_settings ADD COLUMN history_id BYTEA ...;  -- 16 random bytes (section 8.4)
```

**Each edit has its own number**, and the message keeps the one it had. All versions reach the
cache, in the order they were written, which is also the order of the chain's indexes. If only the
latest version were delivered, the earlier ones could never be opened later, because their keys
would be gone (section 7.2).

**Numbers become visible in their order.** A number is taken before the commit. Two writers could
therefore commit in the wrong order, and a reader who sees 12 while 11 is still to come would step
over 11 for good. So whoever takes a number holds an advisory lock until their transaction ends,
and the newest number is given out by a function that waits for this lock. The server asks for the
newest number in a statement of its own, *before* the one that reads the messages: that one then
sees everything up to it. (An earlier version of this section wanted it in the same statement. That
is wrong with the lock: the statement's snapshot is from before the wait.) A test commits two
sessions in the other order, and fails without either half of the lock.

The server has one connection that runs one statement at a time, so in normal operation nobody
ever waits. The lock is for an operator's SQL, which takes its numbers from the same function,
whatever it is written like. It costs 0.13 µs. With four connections that all post to one room of 50
members, which the server never has, it cost a sixth of the throughput (1587 messages a second
instead of 1901).

**The number before.** A live message, edit or delete also says which number the conversation had
before (section 6.2). The statement that makes the change reads it from its own snapshot. Two
sessions at once could give the same "before" to two changes. The server is one session. The
`deploy/sql` helpers that change messages begin with `LOCK TABLE chat_messages, chat_message_edits,
direct_messages, direct_message_edits IN SHARE ROW EXCLUSIVE MODE`, which stops writers and lets
readers go on.

Somebody's own SQL without that line breaks this, however fast it commits. A message that the server
stores at the same time waits for the lock on the numbers, but its statement read the number before
from a snapshot that is older than the wait. So it names a number from before the operator's change,
and its own is above it. A connected client that had everything up to the former moves its cursor to
the latter and has stepped over the change. No sync names it again. Only a history page that has the
message repairs what the client shows. (An earlier version of this section said that nothing can be
missed for good this way. The review of PR #355 showed that it can.)

In F2 this does no harm beyond that: the cursor decides nothing yet, and everything is still on the
server. **It is a condition for F4**, which deletes keys because the cursor has passed what they
open. Before the cursor is trusted, such a change has to be impossible and not only forbidden: the
triggers refuse a change by another session that has not locked the table first, or the server takes
the lock on the numbers in a statement of its own before the one that stores a message, so that the
snapshot is from after the wait, or something as strong.

**An open transaction stops everyone.** The lock on the numbers is held until the commit, so an
operator who deletes a message in an open `psql` and does not commit holds up every message, edit,
delete and sync, and every new member of an encrypted From join room. After the statement limit
(#291) the server counts its connection as lost, again and again. That is the price of numbers that
are visible in their order. `deploy/README.md` says to commit at once, and the helpers let
PostgreSQL end a transaction that stalls (`idle_in_transaction_session_timeout`).

**What the numbers say to whom.** A member of a From join room is never told that something from
before they joined has changed. `lastChangeId`, the number before, and the pages are computed for
each recipient from what they may read. For them an edit or a delete of an older message does not
exist. `room_members.joined_change_id` is a number below everything a From join member may see, so
that finding out that there is nothing does not read the whole room. It counts the edits of the
messages after `joined_at` too: a message that lost an edit has a number above those of the edits it
still has (#420, migration 37). The rule itself stays `joined_at`. The one number that is the same
for everybody is `upTo`: it counts all messages of the server. That tells an account how much is
written on the whole server, which message IDs have always told it.

**The rows from before** are numbered by their time over all four tables, but within a table never
against the order of their IDs, also where the server's clock once went back, and an edit never
before its message. This writes every message once. With a million messages of about 3 KB (600,000 in
rooms, 400,000 direct) and 50,000 edits it took 23 to 25 seconds on a PostgreSQL 17 in memory, and
the tables needed twice their space until the next vacuum.

**The marks belong to a device.** This was planned with a `device_id` of 0 until devices exist. They
came first (#318), so the tables refer to `user_devices` at once, and have no user ID: a device has
one account. A trigger deletes the marks of a device that is removed or gets another key, as the
first device does when an account's key is replaced in SQL.

### 6.2 Messages

**One conversation:**

- `ClientSyncMessages{room or peer, afterChangeId, limit}` → `ServerSyncedMessages{items, upTo,
  hasMore, historyId}`, ascending, at most 50 items, with the same access checks as history pages
  (membership and the From join cut). An item is an encrypted message, an edit of one, or a
  tombstone. (A direct tombstone no longer says whether its message was encrypted, so all of them
  count.) `upTo` says "you now know everything up to this number": the last item's number if
  there are more, otherwise the newest number the server has given out. A conversation that is not
  there for the account is answered with `refused` and not with an error: the client visits many by
  itself and has to know which one is meant. For the same reason a question that the database could
  not answer comes back with `failed`, and the client asks it again later. From MD3 on an item
  brings only the wrap of the device that asks ([MD] 7.2), or one for an older key it still has
  (section 9).
- `ClientFetchRoomKeys` is answered with an `upTo` too, for envelope IDs.
- Live messages, edits and deletes carry their own number and the conversation's previous one, both
  as the recipient may know them. A client whose cursor is not below the previous one moves on
  without asking; one whose cursor is below it asks from its cursor.
- History requests get `omitSealed`. A client whose cache is complete asks for pages without the
  sealed bytes, which removes most of the 138 KB of a direct message page. Such rows say
  `sealedOmitted`. If one of them turns out not to be in the cache, the client asks for that page
  again in full, and the harness counts how often.

**Which conversations have something new** (D37). The client must hear of every one, because F4
deletes keys on the strength of it.

- **Rooms:** `RoomSummary` gets `lastChangeId`. The room list is complete: its statement has no
  limit (`DATABASE_LIST_ROOMS_FOR_USER_SQL`, `server/database.odin:476`). A room the client has no
  cursor for, such as one it was just added to, starts at 0, however old its messages are.
- **Direct conversations:** the conversation list cannot do this. It names the 100 with the newest
  messages (`DIRECT_CONVERSATIONS_MAX`, `common/protocol.odin:18`), and an edit or a delete in an
  old conversation does not move it up. So there is a question of its own:
  `ClientFetchChangedDirects{afterChangeId}` → `ServerChangedDirects{entries: {peerUserId,
  lastChangeId}, upTo, historyId}`, ascending by `lastChangeId`, at most 200 entries, with `upTo` as
  above and `hasMore`. The client asks until there is no more. A conversation that changes between two
  pages moves to the end and is named again, never left out.
- The client keeps one **direct cursor** per server: up to this number it has finished with every
  direct conversation. It moves only by this list, never by a live message: to an answer's `upTo`
  when all conversations named in it have been caught up, and otherwise it stops before the first
  that is still behind. After an upgrade it is 0, so
  the first answer names every conversation. When a conversation's own cursor is set back (damage,
  section 4.4), the direct cursor goes back at least as far.

The statement does not search for changes. It goes through the account's conversations, one peer
after the other, in the two indexes by pair, and looks up the newest item of each
(`DATABASE_CHANGED_DIRECTS_SQL`, `server/database_message_sync.odin`). So it costs the same however
long a client was away. Every page goes through all of them again: a client that begins at 0 with
5,000 conversations asks for 25 pages of about 100 ms each. That is accepted, because it happens
once per device and history. In the database above it took:

| Question | Time |
| --- | --- |
| Which of 40 direct conversations changed | about 1 ms |
| The same with 5,000 conversations and 150,000 messages, from 0 and from the newest number | 123 and 91 ms |
| For comparison, today's conversation list with the 5,000 | 165 to 246 ms |
| A page of 50 from a direct conversation | about 2 ms |
| A page of 50 from a room of 12,000 messages | 0.4 to 0.7 ms |
| The number before a change, for the 50 members of a room | 0.5 ms |

(The first draft searched for the changes after X. That was as slow for a client that begins at 0
and much faster near the end, but it needed two more indexes on each message table. An account with
thousands of conversations already pays more for the list that every sign-in asks for.)

*Rejected:* **one feed with everything the account can read**, and one cursor for it. It is
complete by its nature, but one message that has to wait would hold up all conversations, and with
them the marks that retention needs. The open conversation could not go first, and a room joined
later would still need a cursor of its own. *Rejected:* raising the limit of the conversation list.
The list is sent at every sign-in, with names, previews and unread counts, and would still miss
edits.

**Restricted accounts** (protocol 25) need no rule of their own, if both direct requests use the
condition of today's direct history: an account knows everyone it has a conversation with, also
after the last shared room is gone (`DATABASE_DIRECT_PEER_KNOWN_*`,
`server/database_registration.odin:46`; the key bundles follow it too,
`server/database_encryption_keys.odin:128` on `main`). So a conversation that is named can always be
fetched and checked. Any narrower condition in one of the two would hold up the direct cursor for
ever, and a test should make sure of that.

**The mark.** `ClientSyncMarks{historyId, marks: {room or peer, changeId, envelopeId}}` reports
"everything up to here that I will ever read is in my cache" (D10, section 6.3), at most every 10
seconds per conversation and on connect, up to 100 conversations in one message. They are the marks
of the device whose key signed the sign-in; a client cannot name another. Nothing answers them. The
server ignores them all with another `historyId` (section 8.4), and each one that is above its
newest number, for a room that is not encrypted or that the account is not in, or for an account
without a conversation. An `envelopeId` above the newest envelope counts as that one's. A session
may send 5 such messages at once and 3 more every ten seconds, and the rest is dropped, so the
client collects its marks. A mark that says what is stored already writes nothing; `updated_at` is
when it last changed. (F5's rule needs no "last heard of": it goes by the mark and the age of the
message, section 8.1.)

**The mark is per device** and can go down. A damaged file (section 4.4) knows less than the
device's last mark. The client then reports its new, lower one, and the server keeps what is still
there until it is fetched. A restored backup is a new device with marks of its own ([MD] 10.4). When
an account is locked (MD6), its first device gets a new device key and with it a new row in
`user_devices`. The client then reports its marks for that row, from its cache.

The client syncs encrypted conversations only, one page at a time, the open conversation first. The
first sync after the upgrade reads everything once: about 3.3 KB per direct message.

### 6.3 The cursor, the mark, and messages that do not open

Two questions depend on what the client has done with a message, and they are not the same:

- **May this device delete a key?** Only if it is finished with everything the key opens. The
  **cursor** answers this. It stays on the device.
- **May the server delete the message?** Only if nobody who has not read it could still open it. The
  **mark** answers this. It is reported.

An item is **finished** when it is written to the cache and flushed, or when it is certain that this
device will never open it. It is **left behind** when the device gave up on it although the server
still has its content for this device, and a key that comes late might open it. Otherwise it
**waits**.

- The cursor moves past finished items and items left behind, never past a waiting one. Items after
  a waiting one are still opened and cached.
- The mark moves past finished items only. It is the smaller of the cursor and the number just
  before the first item left behind.

| What the client finds | Result | What happens |
| --- | --- | --- |
| It opens, or is in the cache already | finished once flushed | |
| A tombstone, or a row whose content the server has deleted | finished | |
| The signature does not fit the pinned key, nor a key offered but not yet accepted, and the pin is confirmed in this session (section 7.1) | finished | Not shown, as today |
| The same, but the pin is not confirmed yet | waits | Checked again when it is, or when a new key has arrived |
| Signed with a new identity key the user has not accepted yet | finished once flushed | Cached, shown after the user accepts the key (section 5) |
| The sender was not a member in that epoch; a chain index out of range; a copy of an earlier message; an edit that names another message | finished | As today |
| The message key is right and the text still does not decrypt, or its padding is wrong | finished | "This message could not be decrypted" |
| A direct message with a wrap for this device, but for a key it does not have (D32) | **left behind** | The row says so |
| A message without any wrap for this device, because it was written before the device could receive it (from MD3 on) | finished | [MD] 7.2 has the text. The server knows that this device has no wrap and does not count it as a reader. |
| The sender's device list has not arrived, or the signing device is unknown (from MD3 on) | waits | Fetch it ([MD] 5.5). The wait for an unknown device ends with the server's answer: if nothing there explains the device, the item counts as finished and is not shown. |
| A tombstone whose signature waits like that | waits | The message is hidden meanwhile, as on the server's word, and erased when the delete turns out to be its author's |
| The key of the chain is missing, or the index is below the stored position and the message is not in the cache | waits | Fetch envelopes, ask the sender, ask again whenever a member who can answer comes online |
| The chain key is unchecked and does not fit (protocol 34) | waits | Rejected and asked for again, as today |
| The room's member log is not verified up to that epoch | waits | Fetch the log |
| The room's member log failed its check | waits, without a limit | The room's cursor stands still until the log is repaired. The 24 hours begin only then, because no key could be asked for before. |
| The sender's key bundle has not arrived | waits | Fetch it |
| The cache worker cannot write | waits, without a limit | Nothing moves (section 4.4) |
| It has waited 24 hours of signed-in time (R9) | **left behind** | "You can't read this message. Its key never reached this device." |

**Signed-in time** is the time during which the client is signed in to that server and its cache
worker can write. It is measured with the monotonic clock and added up in the key store, so neither
a wrong date nor three weeks of holiday count. The client does not keep a time for every message. At
most once an hour it notes "everything up to number N had been seen at signed-in time T", so giving
up can come up to an hour late, never early.

**A key that comes late still opens what was left behind**, as long as the server has the content.
The cursor record lists what was left behind per chain, with the first change number. When the key
arrives, the client fetches those items again, caches the ones that open and takes the entry off
the list. This happens most in Full history rooms, where any member may answer much later, and in
From join rooms when the sender comes back (D14). The list holds up to 1000 chains per conversation.
When it is full, one entry stands for all further chains: its sender, epoch and chain are zero, and
it has the first change number and the count. So the cursor never stands still for lack of room. If
a key arrives for a chain that is not in the list, the client fetches again from that entry's
number.

**How the mark gets free again.** Once per session, and once a day in a long one, the client asks
for the first item left behind once more. When its content is gone, the server has let go of it,
and the entry goes.

**Why two numbers.** With one number, a device that gave up on a message whose key is late reports
it as fetched, and the server deletes it after 7 days, just before the key arrives. Marks per device
keep one computer from speaking for another. They do not help here. Section 7.6 has the figures.

**Can one member block a room with junk?** A member can send messages on a chain whose key they
never hand out. Every client then waits up to 24 hours of its own signed-in time and leaves them
behind, and the server keeps the room's messages until the hold time (section 8.1) instead of 7
days. This is bounded, and better than losing messages whose key is only late.

**F2 alone** gives a complete local copy, deletes and edits that arrive after being away, and
smaller pages.

### 6.4 What building the client settled

- **The cursor is a record in the cache file** (section 4.3), appended by the cache's worker behind
  everything it covers. The worker does not write it when anything before it could not be written.
  The client then goes back to the cursor in the file. The numbers in the key store are copies, for
  comparing without reading the file.
- **Damage is found when a file is read,** not at sign-in, which only sees that a file is there. So
  until a damaged file is read, the server keeps the old mark. F5 has to live with that: it is one
  more reason for the hold time.
- **Items that wait are held in memory** with their sealed bytes, up to 2000 in a conversation, and
  opened there when the key comes. Above that they are read again.
- **An item left behind is read again by going back:** the client fetches from the first one of the
  chain whose key came, up to the old cursor. The file keeps its cursor meanwhile, so a crash costs
  nothing.
- **A room that is left, deleted or that this account is removed from goes out of the sync at once,**
  not with the next room list. The cache takes nothing more for it, so a message whose key arrived in
  between would open and count as finished without being kept.
- **What only another key or a newer client could open** (a wrap for a key this profile does not
  have, no encryption key of its own, an unknown version) is left behind at once, not after a day.
- **Messages, edits and deletes by a device that is not known here,** or that name a device list
  which is missing, wait like the others ([MD] 5.5), and are looked at again when the server has
  answered or a list has come. The list of what was left behind is looked at again too, when more is
  known of who may sign for its sender. A message without a wrap for this device is finished: it was
  sealed before the device was added, and no wrap comes later.
- **Messages signed with a new identity key** that the user has not accepted yet wait in F2, and
  are not cached. Caching them comes with F4 (section 5). If the user does not decide within 24
  hours of signed-in time they are left behind, and read again once the key is accepted.
- **The direct cursor may be above the cursor of a conversation** that was set back after
  everything was caught up: it only has to be below that conversation's newest item, by which the
  server names it.
- **A history that begins again under the same name** (the server's newest number is below the
  client's): all cursors of that server go to 0, and an entry in `cache_files` says `sync_again`
  until the file has a cursor from after that. Otherwise the old cursor in the file would count
  after a restart.
- **A key backup never brings a cursor of its own.** Its cache files have theirs, behind what they
  cover. Over the same account this computer keeps its files and its numbers.
- **"Delete messages from this device…"** also resets the numbers. Everything is fetched again
  after the next sign-in, not at once, or the button would seem to do nothing. Whether a user who
  presses it wants that at all is a question for the maintainer, and one for a setting.
- **Not built:** the sentence that counts messages lost to damage (section 4.4). While the server
  has everything nothing is lost. It belongs to F3 at the earliest. `envelopeId` in marks is 0
  until F3.
- **History pages without the sealed bytes** are filled from the file before anything else in the
  client sees them. A page that comes while the file is still being read waits for it.
- **The condition for F4 stands** (section 6.1): the cursor is not trusted for deleting anything
  before the triggers refuse a change whose lock was not taken first.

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

**Envelope version 3** has the version byte 3. It differs from version 2 in four places: wraps
begin with the name of the key, they are ordered by account *and* key name, the signed core names
them by the root of a hash tree (D36), and it holds the key commitment (D39, below).

```
core, 193 bytes and the ciphertext            wrap, 1152 bytes
  0    1    version = 3                         0    8     recipientUserId
  1    1    kind                                8    8     recipientKeyId
  2    1    kemAlgorithm                        16   1088  ML-KEM-768 ciphertext
  3    32   ephemeral X25519 public key         1104 48    wrapped message key
  35   2    wrapCount, 1..100
  37   32   root of the tree over all wraps
  69   32   key commitment
  101  24   nonce
  125  4    ciphertext length m
  129  m    ciphertext
  129+m 64  Ed25519("haychat-e2ee-envelope-v3" || AAD || bytes 0..129+m)

tree: RFC 9162, 2.1.1.  leaf = SHA-256(0x00 || wrap), node = SHA-256(0x01 || left || right)
order: ascending by recipientUserId, then recipientKeyId (as bytes); no pair twice
```

The key derivation stays as it is, with the label `"haychat-e2ee-wrap-v2"`, since it already
includes the recipient's public keys (`common/e2ee.odin:111-115`).

- **Direct messages** travel and are stored whole, core and wraps, as today. The recipient computes
  the root from the wraps. A short message stays at 2769 bytes: the tree saves what the
  commitment costs.
- **Room and voice keys** are split, as today. A recipient gets the core, its own wrap, that wrap's
  `wrapPosition`, and `wrapPath`: the hashes from its leaf to the root, at most 224 bytes for 100
  wraps. It checks the signature first, then the kind, then the path.
  On the wire `wrapPosition` is a CBOR unsigned integer (`u16`), counted from 0, and `wrapPath` is
  one byte string: the 32-byte hashes one after the other, the leaf's neighbour first. A path that
  is not exactly as long as the position and the signed `wrapCount` require is refused.
- **The server** checks the whole envelope when it arrives: length, order, no pair twice, and the
  root (`checkEnvelopeV3Structure`, in place of `checkEnvelopeV2Structure`). It stores the leaf
  hashes with the core, `room_key_envelopes.wrap_hashes` (32 bytes per wrap), and computes a path
  when it sends one. A member's wrap can therefore be deleted without breaking the others' paths.
  The router keeps voice key envelopes in memory and does the same there.

**Why the tree already in F0.** Several devices need it ([MD] 7.1), because one envelope can then
have 500 wraps. The alternative for F0 is version 2's directory with its 40 bytes per wrap, and a
further version later. The tree is the better choice for F0 alone, too:

- With 100 members, one download falls from 5545 to 1841 bytes, with 10 from 1945 to 1745. F3 makes
  new chains up to ten times as frequent, so this counts.
- Old history is opened for ever, so every version of the envelope stays in the code for ever. One
  version less is worth more than the tree costs, about 150 lines and its test vectors.
- The server stores as much as today: the hashes move from the core into a column.

What is given up: a recipient no longer sees who else has a wrap, and cannot tell "none for me" from
"the server kept mine back". The client uses neither today, and in both cases it asks for the key.
**Checked** with a throwaway program: for every position in envelopes of 1 to 100, 150, 300 and 500
wraps the right path was accepted (6,000 cases), and a changed wrap, a wrong position, a missing or
an additional hash were refused (24,000). PR #288 has built and measured it in Odin.

**The key commitment** (D39). XChaCha20-Poly1305 proves that a body was sealed under a key. It
does not promise that the body opens under that key only (this property is called key commitment,
[RFC 9771] 4.3.3). So the signature alone does not prove that two readers who were given keys for
one message were given the same key, or that somebody who later receives the key, to judge a
reported message (#267), reads what the others read. Version 3 closes that:

```
keyCommitment = HKDF-SHA256(ikm = message key, salt = none,
                            info = "haychat-e2ee-key-commitment-v1", length 32)
```

The commitment is in the signed bytes. Whoever holds a message key, from a wrap, from a chain or
from a report, compares it before opening the body, and refuses the message if it differs
(`BadKeyCommitment`). The signature therefore stands for one key and one text.

- **Room messages need their own.** The commitment in a room key envelope ties together only the
  readers of *that* envelope. The same chain also travels in answers to key requests and in
  forwards, each an envelope of its own. So `SealedRoomMessage` gets version 2, with the commitment
  after the index: 169 bytes besides the padded text instead of 137. This belongs in F0 and not in
  F3, because F0 changes the protocol anyway, F3 does not, and F1's records then hold the final
  format.
- **Costs.** 32 bytes per envelope, whatever the number of wraps, and 32 per room message: a short
  direct message has 2769 bytes instead of 2737, an envelope for 100 members 115,665 (one download
  1841), and a short room message 425 instead of 393. One HKDF per message opened, which does not
  show next to the signature check.
- **Files need nothing.** A file's key and the hash of its ciphertext are inside the sealed
  text, which is now committed. **Voice and video frames** need nothing either: they are not
  kept, and nobody hands a frame's key to a third person.
- **Older material has none.** Stored version 1 and 2 envelopes and version 1 room messages stay
  as they are, and what a reported one proves stays as limited as [e2ee-design.md](e2ee-design.md)
  6.8 says.
- **Checking a report** (#267, PR #296, done in F0). The evidence of a direct message is the core
  alone, so its wraps cannot be compared with the two sides; the AAD already names both. After the
  signature and *before* opening, the disclosed key is compared with the commitment; a difference
  reads like any other wrong key. All bodies are opened by one procedure that compares first
  (`openMessageBody`), so no opener can leave it out.
- **Who enforces it.** The server takes only the new versions. A client that gets an old one cannot
  tell whether it is history, and opens it. Only voice keys are never stored, so there the client
  refuses older versions itself.

*Rejected:* another cipher that commits to its key by itself. `core:crypto` has none, and 32 bytes
are cheap next to a wrap of 1152.

With F0 every account has one key, so one wrap per account. Nothing in the format, the order or the
server's rule says so. MD2 to MD4 add a key per device in `user_encryption_keys`, more rows in the
wrap tables and larger constants (`SEALED_ENVELOPE_MAX_WRAPS`), but no new envelope. The recipient
finds its wrap by the key's name, not by the account alone.

**The server checks the name** (D30) in the statement that stores the message or envelope: every
wrap must name *a* current key of its account. This covers direct messages and their edits (the
sender's own wrap too), room keys, answers to key requests and forwards. The router has read the
wraps for the structure check, so it passes two lists, accounts and names, and all four statements
share one piece of SQL (tested with 100 wraps: 0.3 ms):

```sql
outdated AS (SELECT w.user_id FROM unnest($n::bigint[], $m::bytea[]) AS w(user_id, key_id)
  WHERE NOT EXISTS (SELECT 1 FROM user_encryption_keys k
                    WHERE k.user_id = w.user_id AND k.key_id = w.key_id))

ALTER TABLE room_key_envelopes ADD COLUMN wrap_hashes BYTEA;               -- version 3 only
ALTER TABLE room_key_envelope_wraps ADD COLUMN position SMALLINT,          -- version 3 only
  ADD COLUMN key_id BYTEA GENERATED ALWAYS AS (CASE WHEN octet_length(wrap) = 1152
                                               THEN substring(wrap FROM 9 FOR 8) END) STORED;
```

The check "this member already has the chain" (`held`, `server/database_room_keys.odin:48`) uses
that column: a stored wrap counts for the key it names, if that is a current one. Wraps without a
name are from before F0, and for them the times still decide.

**If a wrap is refused**, nothing is stored. The answer `ServerSealRefused{clientMessageId, roomId,
epoch, chainId, userIds}` names the message or edit, or else the chain, and the accounts whose keys
are outdated. The client fetches their bundles, compares them with its pins as always, and then:

| What it finds | What it does |
| --- | --- |
| A newer bundle that it accepts | Seals again with the new key |
| The same key as in the pin | Seals again. The key changed twice in a row, or the server contradicts itself. |
| A bundle it refuses (older than the pin, another identity, a bad signature), or none | Does not try again for this account. The conversation shows what it shows today in that case. A direct message goes back to the draft. In a room this member gets no wrap, and the user is told. |
| Its own account is named | Publishes its own bundle again, then seals again. With devices it first fetches the bundles of its own account, since another of the user's devices may have renewed its key. |

From MD3 on the same answer also says that a device of one of the two accounts has no wrap, or an
outdated one ([MD] 7.2). The client fetches keys and lists alike, because one answer has both.

There are three tries for each message and edit, and for each account in a chain. A refused message
waits at the front of its conversation's queue under the same client message ID, so messages keep
their order and a lost connection does not lose it; a refused edit waits in the same way. After the
third try, a direct message or edit goes back to where it was typed. A new chain is sent without a
wrap for an account named three times (or named at all after nine envelopes), so that one member
cannot stop a whole room; that account asks for the key later. An answer to a key request or a
forward is dropped, and the other side asks again.

The sender's *own* account is never left out of a chain: the server hands an envelope only to the
accounts in it, and the messages wait for the sender's copy. (F0 did leave it out at first, and the
messages then waited for good. The review of PR #314 found it.) When the own key is refused three
times, the chain waits a minute until the bundle may go out again, at most twice, and then the
messages go back to where they were typed.

*Rejected:* accepting an outdated key during a grace time. A sender who gets the answer is online
and needs one more round trip, so a grace time helps nobody. Without one, "no new message can be
sealed to the old key" is true from the moment the server has the new key, and 7.3 builds on that.

**After a reconnect** (D31), `State_e2eeConnectionReset` also marks every pin as unconfirmed, and
an unconfirmed pin counts as Pending: messages wait in the queue. The server check alone would
already prevent the loss. This rule adds that a changed *identity* key is noticed before anything is
sealed, and it saves the refused attempt. What confirms a pin for the rest of the session:

- protocol 43's digest answer, if the digest fits the pin,
- or a bundle that verifies and that the client accepts, fetched or pushed.
- If the answer lists the account as missing or outdated (`missingUserIds`, `outdatedUserIds`),
  **nothing** confirms the pin. Nothing is sealed to it, which is already so today
  (`E2EEUser_markWithoutBundle`, `client/e2ee_state.odin:644` on `main`).
- To check *signatures*, the identity key is enough. For that, a pin also counts as confirmed when
  this session's user list names the same identity key.

**A limit for publishing.** `ClientPublishEncryptionKey` has none today
(`server/router_encryption_keys.odin`), although every changed bundle goes to all sessions, and from
F0 on makes everyone in the same call send a new voice key: 115 KB each with 100 members. The
router therefore keeps, per account, a digest of the last bundle with its signature and a small
allowance of 10 changes, which grows back by one a minute. The bundle a client publishes again at
every sign-in costs nothing. Past the allowance the server refuses, and the client tries again a
minute later. MD2 has to count per *device*: after a removal all devices of an account publish at
once (section 7.3), and there may be more than 10.

**Opening** (D32). The name in the wrap decides which own key opens it. No other key is tried, so
the rule "every failure is final and never retried" (`client/e2ee_state.odin:21`) stays true when
there are several keys. If the client does not have the key:

- A direct message shows: "This message was sealed to a key this device no longer has."
- A room key is asked for again. The sender still has it (D14).
- A **voice key** is asked for once more. Today any failure ends that (`speaker.requested`,
  `client/voice_e2ee.odin:755`); this one failure gets an exception, inside the existing rate
  limit. The server cannot check voice keys, because the router keeps them in memory and does
  not know the accounts' keys. So that the second answer is not sealed to an old pin again, every
  participant sends a new voice key when the encryption key of another *participant* changes during
  the call: `State_voiceE2EEKeysChanged` (`client/voice_e2ee.odin:861`) then rotates, at most once
  every 10 seconds (`VOICE_KEY_REQUEST_INTERVAL_SECONDS`). Only a new key *name* counts. The same
  key signed again changes nothing.
- **The wrap is not rejected.** Today a client that cannot open its wrap tells the server to delete
  it (`State_roomChainsReject` for any failure, `client/room_chains.odin:1629`), so that a
  good copy can take its place. For this failure it must not. Another copy of the profile may hold
  the key. And from MD2 on the wrap may have been made for another device of the account, although
  the server then hands out only wraps for keys whose names a device has sent ([MD] 6.3). A wrap for
  an outdated key no longer blocks a new one anyway.

**Envelopes from before F0** (versions 1 and 2) have no name. They were all made for the
profile's first key: from F0 on the server takes only version 3, and no key is renewed before MD5
([MD] 10.5). The client opens them with that key only, and from the moment it is deleted they count
as "a key this device no longer has". The size check of `room_key_envelope_wraps` allows both sizes.

**F0 alone** is useful: it closes the gap of section 1. It builds on protocol 43, which is merged,
so it can start now, at the same time as F1.

### 7.2 Chain keys (F3)

The key store entry of a chain in a From join room changes from "first key" to "where I am" (D11),
in the next key store format:

```
{"room_id", "epoch", "sender_user_id", "chain_id",
 "next_index": 57, "chain_key": "<chainKey_57>", "unchecked": false}
```

Moving forward is one-way: `chainKey_57` does not give `chainKey_56`.

- **The position is the one after the last item before the room's cursor**, unless an item of this
  chain was left behind (section 6.3). Then it stays at the first of those. Because sync delivers
  messages and edits in the order the server stored them, a chain's indexes arrive in ascending
  order, and one position is enough. Entries from the older key store format start at index 0 and
  move when the first sync passes their messages.
- **The server makes sure of the order** (D38). Today it only refuses an index that is already used
  (`chat_messages_sender_chain_index` and its two siblings). From F3 on it refuses every index that
  is not *above* the highest one of that chain, counting messages, edits, tombstones and the edits
  of deleted messages (`chat_message_removed_edits`): the same three lookups with `>=` in place of
  `=`, and the same refusal as for a repeated index, after which the client drops the chain
  (`State_roomChainsDistrustChain`, `client/room_chains.odin:2551`). No new message, no migration.
- **Honest clients always keep it.** Checked in the code: messages and edits of a room go through
  one queue, the index is taken right before sealing (`State_roomChainsSendQueued`, `:2358`), and
  all of them travel on the one reliable, ordered control channel to a server with one database
  worker. A refused message is sealed again with a *new* index. "Room key is out of date" puts
  the later ones back in the queue too, for a new chain that begins at 0
  (`State_roomChainsResendFrom`, `:2604`). A chain is never continued after a restart. Two copies
  of a profile have different chains.
- **An index below the position** that is not in the cache can therefore only come from before F3, a
  restored database or a damaged cache. It waits like a missing key: the client reads the chain's
  envelopes again and asks the sender (6.3).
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
  position back.
- **Reading a chain again.** After damage, for an index below the position, or for an item left
  behind, the client reads the room's envelopes from 0 once more. The first key it gets this way
  stays in memory, opens the missing messages, and is wiped when the sync is through. The stored
  position and the envelope cursor do not change.

- **One's own chain is a received chain too.** The sender opens its own wrap when the server sends
  the envelope back, and stores the position like everyone else. Its own messages reach the cache
  from the server's echo or from sync. What the client uses for *sending* is still never stored,
  so no index is ever used twice.

**When an envelope is finished.** The envelope cursor decides when an encryption key is deleted
(R5), so it needs rules as exact as those for messages:

| What the client finds | Result | What happens |
| --- | --- | --- |
| It opens | finished once the chain key is in the key store and flushed | |
| The chain is known already | finished | |
| The wrap names a key this device does not have | finished | Not rejected (7.1). The sender is asked for the chain (D14). |
| By the verified log, the sender was not a member in that epoch, or a forward comes from somebody who may not send one | finished | As today |
| The signature does not fit a pin that is confirmed in this session | finished | Rejected at the server, as today, so that a good copy can follow |
| The right key does not open the wrap, or the content is broken | finished | The same |
| The signature does not fit, and the pin is not confirmed yet | waits | |
| The sender's pin or bundle has not arrived | waits | Fetch it |
| The log is not verified up to that epoch | waits | Fetch it |
| The log failed its check | waits, without a limit | Until the log is repaired. R6 ends it for the encryption key. |
| The key store cannot be written | waits, without a limit | |
| It has waited 24 hours of signed-in time (R9) | passed over, its ID is remembered | If the reason goes away while the key still exists, it is opened after all. Otherwise the chain is a missing key like any other. |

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
accepting indexes up to 999. A new chain costs its sender one envelope: 115.6 KB and about 7.7 ms
with 100 members, 12.0 KB with 10. Whether a room is From join or Full history is decided by the
room's *verified* log, here and everywhere in this section, never by the flag the server sends.
Otherwise the server could call a From join room Full history and make clients keep its keys.

**Answering key requests** (D14). A sender waits for the keys of all members before it hands out a
chain. It leaves out only members without a usable key, or whose changed key it has not accepted
(`State_roomChainsDistribute`, `client/room_chains.odin:2266`), and they may ask later. The sender
keeps the first key of each of its own chains, and answers every current member who was a member
in that epoch: also one who had a wrap and lost the key. The first key is deleted together with
the encryption key that the sender's own wrap was made for. Keeping it that long costs no
protection, because that encryption key and the envelope on the server open the chain anyway. How
long a member can still ask therefore depends on the sender's next rotation: up to 7 days for a
chain that began right after one, only minutes for a chain that began right before. In Full history
rooms nothing changes: chains keep their first key, and forwards and requests (protocols 20 and
34) work as they do today.

**With devices** (MD4) "member" becomes "device" where keys are handed out: a chain is wrapped for
every device of every member, also the author's others, and a request is answered for a device
([MD] 8.2 has the rules). F3 therefore keeps the check "may this requester have the key?" in one
procedure. Positions, cursors and the tables above need no change, because each device has its
own key store.

In the model of section 7.6, members who had been left out could read 27 % of the messages this
way afterwards. With a limit of 24 hours it was 9 %.

*Rejected:* deleting a chain key on a timer regardless of the cache. It would lose messages.

### 7.3 Encryption key rotation (F4)

F4 comes after MD1 to MD6. Every computer is then a device with its own encryption key, and
everything in this section happens **for each device separately**. The user's other devices play no
part in it.

**The first new keys come before F4.** When a device is removed, MD5 makes every remaining device of
the account publish a new encryption key at once and keep the old one for opening ([MD] 10.5), since
the removed computer may hold a copy of it. That fits the rules of F0 and F4:

- **Until the new key is there,** whoever knows of the removal seals nothing for that device, also
  not to its old key ([MD] 10.5). A computer that is switched off therefore gets a gap in its direct
  messages, from the removal until its next start.
- **Sealing.** F0's server refuses a wrap for the replaced key by its name. The sender fetches the
  new bundle and seals again (7.1). What is waiting to be sent goes the same way.
- **Rooms and calls.** The members of its encrypted rooms start one more chain (MD5's rule). In a
  call the new key name makes every participant send a new voice key (7.1). When several devices of
  an account renew within seconds, the limit of one voice key per 10 seconds makes it one or two.
- **Deleting.** Before F4 the device deletes no key. Its older keys go by R5 (section 7.4) like
  every other one, once F4's server has confirmed the newest.
- **The timer.** After F4, such a renewal counts as a rotation and sets `rotated_at`. The change
  after the removal is then an early weekly one, with the same confirmation.

**When** (D15). Every 7 days, on the device's own timer. Rotating deletes nothing, so it does not
have to wait for sync, and no server can stop it by claiming that there is more to fetch. The key
store has a `rotated_at` of its own for this. The signed `createdAt` is not used, because it can be
far in the future. If the clock shows a time before `rotated_at`, the client rotates too.
It also rotates before it writes a backup (section 9). A computer that restores a backup is a new
device and begins with a fresh key.

**The timer in detail.** `rotated_at` is set when a key is *made*, in the same write as the key.
While the newest key is not confirmed, no further one is made. The client publishes the same one
again in each session. At the upgrade to F4, `rotated_at` is the time of the upgrade, so the first
rotation comes a week later. The first full sync has that week, and so has the user for a first
backup.

**Per server** (D16). A device has one key for all servers until then. From F4 on, each
server's key store has its own keys (its next format). Identity keys stay per profile, and contacts
already pin per server.

```
"own_keys": [{"key_id", "created_at", "x25519_private", "kem_seed"}, ...],  newest last
"rotated_at": 1798156800, "last_confirmed": {"key_id", "created_at"},
"signed_in_since_rotation": 5400
```

**At the upgrade** the client copies the device's key, and the older ones it keeps for opening, from
where MD5 has them into the key store of every configured server. When all those files are flushed,
it removes them from the old place. Each server then deals with it on its own, however long it has
been unreachable. A server added later starts with a fresh key. A computer that was once a copy of
another also has the key they shared, kept for opening old messages ([MD] 10.2). It counts as one
of the older keys, and goes by the same rule.

**The bundle** is MD2's version 3: signed by the device, with the server's identity key in the
signed bytes ([MD] 5.4, D33). F4 needs the second part. Once every server has a different key, a
hostile server could otherwise take a device's bundle from another server and hand it out as the
newest. `createdAt` is the largest of the clock, the previous value plus 1 and the replaced
bundle's value plus 1.

**Order:** write the new key to disk and fsync, publish, wait for the answer, use it. Publishing
the same bundle again is harmless, and the client does it once per session, as today. Nothing is
sealed in a session before the answer has arrived. Until then messages wait in the queue, and after
a few seconds the composer says "Waiting for the server to accept this device's encryption key".

**The answer is a line in time.** Today a publish is not answered. F4 adds
`ServerEncryptionKeyConfirmed{keyId, changeId, envelopeId, historyId}`: the newest change number
and the newest room key envelope ID at the moment the key became, or was confirmed as, the
device's current one. Because the database worker runs one statement at a time and refuses wraps
that do not name a current key (D30), **nothing after this line is sealed to an older key of this
device**. That is what makes the next rule exact.

**Deleting the old keys** (D17). *After* the confirmation has arrived, and in the same session, the
client asks for the room list and for the changed direct conversations (section 6.2). An answer
that was already on its way does not count: a room or a conversation may have appeared between it
and the line. Then the client waits until

1. the direct cursor has reached `changeId`, which means that every direct conversation has, also
   those beyond the 100 in the conversation list, and
2. the envelope cursor of every encrypted room in that list has reached `envelopeId`.

Then one atomic write of the key store removes all older keys, the first keys of own chains that
hang on them (D14), and the received chains that are finished (below). The client keeps the *names*
of its deleted keys, 8 bytes each, to tell "deleted" from "never had". With a connection
this takes seconds to minutes. If the program crashes or the connection breaks, nothing is lost: the
next session publishes again and gets a later line, which covers everything the earlier one did. So
the line does not have to be stored.

Room *messages* are not in the list, because they do not need the encryption key once their chain
key is in the key store.

**Finished chains** (D34). A received chain is removed in the same write if the same sending
*device* has a newer chain in that room, and the room's message cursor has reached `changeId`.
"Newer" must be exact, so F4 adds two rules:

- The server accepts a sealed message only on the newest chain that its *device* has in the room.
  Otherwise it answers "Room key is out of date", and the sender uses its existing path: new chain,
  send again. If this went by account, a user's two computers would lock each other out.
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
- **The server confirms the new key and gives contacts the old one.** The client notices when a
  message with a change number *above* the line is sealed to a key that the line had replaced. An
  honest server cannot store one (D30). The client then warns: "example.org still gives your
  contacts an outdated key of yours. Somebody who has that key can read what they write to you.
  Tell them, and the server's operator." If the server holds such messages back, nobody notices
  (section 3).

**A new bundle names the key it replaces** (D19): `ClientPublishEncryptionKey{bundle, replaces}`.
The server stores it only if the device's current key is the one named, or already the new one, or
if the device has none yet. If it is already the new one, a bundle with an older `createdAt`
changes nothing and is confirmed all the same.

Normally nobody but the device itself publishes for it. The exception is a copied profile folder:
two computers with the same device key. The sign-in number ([MD] 10.1) notices that after a few
sign-ins, but a rotation can come first. Comparing `createdAt` alone would not be enough then: a
copy that was off while the other one rotated makes a key of its own when its timer runs out, and
that key *is* newer. The two would take turns, and each would lose messages without noticing.

A refusal contains the *signed* bundle that the server has, and the same line in time. The client
checks the signature with its own device key, so a server cannot invent anything. Then it
compares the bundle with the last key the server had confirmed to this client:

| The server's bundle is | Meaning | What the client does |
| --- | --- | --- |
| newer, and not one of its own | A copy of this device made it | It asks the user whether HayChat also runs on another computer ([MD] 10.2), and sends nothing encrypted until there is an answer. After **Yes** it becomes a device of its own with a fresh key. The key they shared counts as an older one (R5). (Only the very first conversion of a copy, in MD5, happens without a question.) |
| the same or older | The operator restored an older database | Publishes again and names that bundle |
| not signed by this device, or refused again | The server is broken or lying | Counts as not confirmed (R7) |

A copy can notice earlier: when it gets a wrap that names a key this device has *never* had, or when
the server refuses the device's own wrap. It then reports no marks and seals nothing until it has
published and got an answer. If the server confirms its key, it goes on, so neither a contact nor
a faulty server can switch a device off with one message.

**Contacts** (D18). MD2 already builds this ([MD] 5.6), because MD5 renews keys after a removal. F4
finds it done. `e2eeEvaluateBundle` (`client/e2ee_state.odin:351`) already sorts out the cases. Only
the reaction to `NewEncryptionKey` changes: the pin is replaced, "verified" stays, and there is no
notice. The key dialog shows "Encryption key renewed on …". This is safe because "verified" is a
statement about the account key, and only a device on the list which that key signed can sign a new
bundle ([MD] 5.4). A rollback and a changed identity key are treated as they are today. The user
guide has to explain the change, because it tells people today that "verified" is lost.

Since protocol 43, contacts compare digests (about 70 bytes) and fetch the new bundle (about 1.4 KB)
only when they want to send. A server with 1000 accounts sees about 143 rotations a day.

**Full history rooms.** The wraps stored on the server become unreadable for their recipient. The
client has the chains' first keys in its key store. One that lost it asks the members, and the
server lets a new forward through, because the wrap it has stored names an older key (7.1).

*Rejected:* **deriving each key from the previous one** (`seed' = HKDF(seed)`, then deleting
`seed`). It has a real advantage: a copied profile and an old backup would always find the
current key. But one leak of any copy opens everything from then on, for ever, without the thief
ever having to connect. *Rejected:* daily rotation. It narrows the window from 7 days to 1 and has
seven times the traffic. F6 is the better tool for direct messages. *Rejected:* deleting the old
key 48 hours after the rotation, by the clock. It is longer than needed when all is well, and wrong
when the clock jumps.

### 7.4 All rules in one place

What may be deleted, when, and by which clock. Each line is meant to become a test.

| # | What | May be deleted when | Clock |
| --- | --- | --- | --- |
| R1 | The chain key at position *i*, by moving to *j* (From join rooms) | Every item of that chain below *j* is before the room's cursor and none of them was left behind (6.3), and the cursor is flushed | none |
| R2 | The key of a skipped message | It is never stored | none |
| R3 | A whole received chain | R5 happens **and** its sending device has a chain in this room with a higher first envelope ID, not above the line's `envelopeId`, **and** the room's cursor has reached the line's `changeId`; or the user has left the room | none |
| R4 | The first key of one's own chain | Together with the encryption key its own wrap names | none |
| R5 | The device's older encryption keys | The server has confirmed the newest one **and**, by lists asked for *after* that in the same session, the direct cursor has reached `changeId` and the envelope cursor of every encrypted room `envelopeId`, flushed | none |
| R6 | The same, if R5 does not come about | 48 h after the confirmation | signed-in time |
| R7 | The same, if the newest key is never confirmed | 168 h after it was made, with a warning from 24 h on | signed-in time |
| R8 | A new key is *made* | 7 days after `rotated_at`, or when the clock is before it; before a backup | wall clock; it deletes nothing |
| R9 | A waiting message or envelope stops holding up the *cursor* | 24 h after it was first seen; never in a room whose log failed. This deletes nothing: the message is left behind, the mark stays in front of it, and a late key still opens it. | signed-in time |
| R10 | The device's keys outside the key stores (`config.json`) | Every configured server's key store has them and is flushed | none |
| R11 | A message key in the cache | With its record: at once when the author deleted it, 7 days after the server removed it | wall clock, starts again if it goes back |
| R12 | Content, wraps and envelopes on the server | Section 8.1 | the database's |

In Full history rooms R1 to R4 do not apply. The chains keep their first keys. All rules are per
device: no device waits for another, and none can delete a key for another. What a removed device
does with its keys is in [MD] 12.

**What "caught up" means** is therefore R5's second half, and nothing else. It contains no "about"
and no time: every item up to a fixed number is before the cursor, by the tables in sections 6.3
and 7.2.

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

**A second model** has what the first left out: accounts with several devices, room keys that arrive
late, and more direct conversations than the list shows. An account starts with one to three
devices, each with its own keys, cache, mark and weekly rotation. Now and then one is added (up to
four) or removed, and each is off at times, for up to 24 days. Contacts write in ten direct
conversations, some of them rarely. A room's chain begins every day, and one key in five reaches a
device up to 6 days late. N is 7, the hold time 30. In 720 runs of 150 days with 1.08 million
messages and 2,741 devices, the server deleted nothing before the hold time that a device could
still have opened and had not cached, and no device deleted a key before it had read everything
sealed to it. 32,914 times a device opened a message with a key that came after it had given up.
With one rule changed, in 90 runs each:

| Broken rule | Result |
| --- | --- |
| One mark per account instead of per device | 52,503 messages lost, in 83 runs |
| The device reports its cursor as its mark | 242 lost, in 71 runs |
| Conversations taken from a list with only the newest ones | Keys deleted that still opened 23,898 unread messages, in all 90 runs |
| A late chain key does not open what was left behind | 3,691 messages stay unread although the server had them |

The first line is why devices have to come before F5 and not only before F4.

**Not covered by either:** a server that lies, voice keys, forwards, unchecked chain keys, a changed
identity, a failed room log, a copied device, device lists that arrive late, and backups. Those
rules are reasoned, not tried. F4 should bring both models into the repository as a test that drives
the real client state (section 11).

## 8. Server retention (F5)

### 8.1 The rule

Content is deleted when it is older than **N days** and the mark (section 6.3) of every device that
may read it has passed it, or when it is older than the **hold time**, whatever happened (D22).

- N is the admin's setting: default 7, 0 keeps everything, otherwise 1 to 365.
- The hold time defaults to 30 days, 1 to 365, and is never less than N.

**Who counts as a reader** of a room message: a *device* that has not been removed, of a current
member who joined no later than the message was sent, and to which somebody has given the key of its
chain. Who joined later, or never had a usable key, cannot read the message and holds nothing up.
"Has been given the key" goes by the list of recipients in `room_key_envelopes`
(`recipient_device_ids` from MD4 on) and not by the wraps that are still stored. A wrap is deleted
once its device has the key, and that device may still have messages to fetch. (Counting wraps lost
messages in the model.) A device that rejects a broken copy of a key (protocol 34) counts
again as soon as the next copy is stored.

The readers of a direct message are the devices with a wrap for it (`direct_message_wraps`, [MD]
7.2). What was written before devices existed names only accounts. For such rows all devices of the
account count, which can only keep a message longer. The device of an account that gets locked (MD6)
goes on under a new device key ([MD] 4.2). The old row is a removed device and holds nothing up; the
new one counts as a reader of the wraps for the keys it has told the server.

| Reader | What happens with the defaults |
| --- | --- |
| Connects at least weekly | Reads everything. |
| Is away for 3 weeks | Reads everything on return. Their messages and their own room key wraps are held for them; the wraps of members who are up to date go. |
| Is away for 6 weeks | Has lost the first 2 weeks of encrypted messages. The rows show that they existed. |
| Has a computer that is on once a month | That computer reads everything, and holds the account's messages for that long. |
| Has a lost computer that was not removed | It holds messages until the hold time, until the user removes it (MD6). |
| Has a message whose key never came | Holds the messages from there on until the hold time, or until the key comes. |

**What this means in practice.** Direct messages between two people who are active on all their
computers leave the server after 7 days. One laptop in a drawer keeps them until the hold time. In a
room, one such device of any member does the same. In larger rooms somebody is almost always away,
so **30 days is the usual case there**, and not rare in direct messages. The admin's setting
and the operator guide have to say this. Whoever wants a hard limit of 7 days sets the hold time to
7, and then members lose what they do not fetch within a week.

*Rejected:* **deleting as soon as it is fetched.** It protects against nobody new, since after F4
the ciphertext is useless without a key that is gone. It would take messages from a backup restored
within the week. *Rejected:* **a flat 7 days.** Losing
messages to a holiday is not what people expect of a chat program. *Rejected:* **not counting
members who have been away for long.** That is what the hold time does, with one number that can
be explained.

### 8.2 What is deleted and what stays

| Table | Deleted (D23) | Stays (D21) |
| --- | --- | --- |
| `direct_messages`, `direct_message_edits` and their wraps | `envelope`, all wraps of the message together | the row |
| `chat_messages`, `chat_message_edits` in From join rooms | `sealed` | the row, with chain ID and index |
| `room_key_envelope_wraps` | a device's wrap after N days, once its *envelope* mark has passed it, or 7 days after the hold time | |
| `room_key_envelopes` | all rows of a chain together, once no message or edit of it has content, no wrap is left and its sender has a newer chain | the sender's newest chain |
| Everything in Full history rooms | nothing | everything |

The rows have to stay. They hold the unique client message IDs and chain positions that stop
replays (`DATABASE_USED_DIRECT_EDITS_SQL` and its room twin), the newest message of each
conversation, the unread counts, the read markers' targets and the links that keep attachments
alive. An empty row costs about 100 bytes.

**Why 7 days more for a wrap.** A wrap is older than the messages it opens: up to 24 hours in a From
join room, up to 7 days in general (`SENDER_CHAIN_MAX_AGE_SECONDS`, `common/e2ee.odin:290`). With
the same limit for both, an absent device would lose the key of messages the server still holds. The
envelope mark follows the same rule as the message mark: it stops in front of a wrap that the device
could not open and that names a key it does not have, until the wrap is gone.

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
    OR NOT EXISTS (SELECT 1 FROM room_members m            -- a device that is still behind
      JOIN user_devices d ON d.user_id = m.user_id AND d.removed_at = 0
      LEFT JOIN room_sync_marks k ON k.device_id = d.id AND k.room_id = m.room_id
      WHERE m.room_id = c.room_id AND m.joined_at <= c.created_at
      AND COALESCE(k.change_id, 0) < c.change_id
      AND EXISTS (SELECT 1 FROM room_key_envelopes e WHERE e.room_id = c.room_id
        AND e.sender_user_id = c.sender_user_id AND e.chain_id = c.chain_id
        AND (d.id = ANY (e.recipient_device_ids)
          OR e.recipient_device_ids IS NULL AND d.user_id = ANY (e.recipient_user_ids)))))
  ORDER BY c.created_at LIMIT 1000)
UPDATE chat_messages c SET sealed = NULL, expired_at = now() FROM due WHERE c.id = due.id;
```

**Edits** use their own `created_at`, `change_id` and chain, and the original's `created_at` for the
question who had joined. **Direct messages** ask for the devices of both accounts, with
`EXISTS (... direct_message_wraps w WHERE w.message_id = c.id AND w.device_id = d.id)` in place of
the key, or all their devices if the message has no rows there. Partial indexes on `created_at` and
on `(sender_user_id, chain_id)`, where the content is not NULL, keep the sweep cheap.

**What F5 has to do for sync.** Emptying a row gives it no new number, and it must not: every client
that has the message would ask for it again. But sync has to go on naming the row, as `expired`, for
a client that has not seen it yet. The indexes of direct messages
(`direct_messages_by_pair_and_change` and the one for edits) hold only rows with an envelope and
tombstones, and an emptied row would vanish from them. So F5 makes both indexes anew with
`expired_at` in the condition, and changes the statements that repeat it.

**Tested per device** on a throwaway PostgreSQL 17, with simplified tables: twice 48,000 room
messages and 30,000 direct messages over 100 days, 120 accounts with 193 and 195 devices, some of
them removed, never signed in, away for 20 or 45 days, or with a mark that is stuck, and rows from
before devices. A separate Python program decided row by row. Both statements emptied exactly the
rows it named (24,594 and 24,638 in rooms, 23,825 and 23,096 direct). A batch of 1000 took at most
218 ms for rooms and 46 ms for direct messages.

**Tested earlier, per account,** with the real schema (migrations 1 to 24 and the planned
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

- **Who is told.** `ServerAuthSuccess.messageRetention{days, holdDays}`, and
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
- **Restored databases** (built in F2). `historyId` is 16 random bytes made by the migration, and
  every sign-in, every page and every list of changed conversations names it
  (`ServerAuthSuccess.historyId`). After restoring an older backup, and after a failover to a
  standby that was behind, change numbers and envelope IDs are handed out a second time, so the
  operator has to run a small helper that makes a new ID (`deploy/sql/new-history-id.sql`; the
  restore instructions say so). It needs no restart. The marks in the restored database stay:
  whatever they speak of is in the backup too. When the ID differs from the one a client knows, the
  client sets its change and envelope cursors to 0 and syncs again. The cache files stay, because content is found by its signed client message ID and never by
  the server's number. A mark or a line (section 7.3) with another ID is ignored. A cursor above
  the server's newest number is treated the same way without the helper.
- **What a restore costs.** The server then also has older key bundles, and calls those the current
  ones. Until an account signs in again and publishes its key, one of two things happens to
  what others send it:
  - A contact who still has the *older* key pinned seals to it. The owner has deleted it, and the
    message is lost to them (they see D32's text).
  - A contact who already has the *newer* key pinned cannot send. The server refuses their wrap, and
    the bundle it offers instead is older than the pin, which their client refuses as a rollback. A
    direct message goes back to the draft at once: "Bob's encryption key on this server is out of
    date. You can write again after Bob has signed in." In a room Bob gets no wrap and the others
    are told: "Bob can't read new messages until he signs in". As a member of that epoch he can
    ask for the chains afterwards (D14). If Bob has another device whose key is up to date, the
    message is sealed for that one, and only the outdated device goes without.

  *Rejected:* deleting all bundles at a
  restore. Members would then be left out of new chains, and in the model that lost about nine
  times as many messages. A restore can also bring back messages that their authors had deleted.
  The clients' caches know better and keep them hidden.
- **`deploy/sql`:** a new `set-message-retention.sql`, which reaches a running server by the
  existing notifications, and `message-retention-status.sql`: how many rows have content, how many
  wait for whom. `delete-v1-history.sql` (#257) is still useful on servers with retention 0.

## 9. Several devices, and backups

This is the largest change for users. Today every copy of a profile can read everything, because
the server has it all. `docs/client-configuration.md` even describes what happens to `device_id`
when a profile is copied to another machine. From F4 on a computer can read what is in its cache and
what was sealed for it.

**What a user sees for a message that cannot be read any more.** The row keeps its place, sender
and time. The text is "This message is no longer on the server, and this device has no copy." Many
in a row are folded into one line, "128 messages are no longer available", with a link to the
explanation in the user guide. It never looks like "could not be decrypted" or "deleted", which
mean something else. A row that was never sealed for this device has the text of [MD] 7.2: "This
message was written before this device could receive it."

**One account on several computers:**

| After | What each computer can read and send |
| --- | --- |
| F0 to F3 | Everything. All copies of the profile still share one key, and the server deletes nothing. |
| MD1 to MD6 | Everything. A copy becomes a device with keys of its own when it signs in ([MD] 10.1, 10.2). |
| F4 | Everything written since it became a device, and what it had fetched before |
| F5 | The same, if it is on at least once within the hold time (30 days) |

No computer is ever switched off in favour of another, and there is nothing to choose.

**The limit that stays: a computer that has not signed in since devices came in.** Say a user has a
desktop, and a laptop with a copy of the profile that has been in a drawer since before MD5. The
server knows of one device only. One week after its upgrade to F4 the desktop makes a new key, and
from then on contacts seal to a key the laptop has never had. When the laptop is started at last,
it is updated, signs in, is recognised as a copy and becomes a device.

**The gap can begin before F4:** on the day the user removes any device of the account, because all
the others then renew their keys at once ([MD] 10.5, 13.1). Either way, when the laptop is back

- it reads everything written **from that moment on**,
- it reads what was written before the desktop's first key change, with the old shared key, as long
  as the server has it (all of it until F5, afterwards for as long as section 8.1 says),
- **it never reads what was written in between.** That was not sealed for it, and no other member
  can help. The rows say so. The desktop has these messages.

Nobody can seal for a computer they do not know of, so this cannot be designed away. Four things
make it rare:

- The release notes of MD5 say: "Start HayChat once on every computer you use." MD5's notice about a
  new device ([MD] 10.2) should repeat it.
- F4 does not ship in the same release as MD5, so there is time to do it, unless the user removes a
  device before.
- The first weekly change comes a week after the upgrade to F4 (section 7.3).
- A backup made on the desktop can be imported on the laptop with **Only add the messages this
  computer lacks** (below).

**A computer that was off for longer than the hold time** has a gap too, from F5 on. Its other
devices still have the messages, and a backup from one of them closes it in the same way.

**Adding a computer.** Pairing by code and moving the history over directly are left out for now
([MD] 17). Until they exist there are two ways: copy the profile directory, or restore a backup.
Both bring the cache with them, so the old messages are there. Without a cache, a new computer
starts with Full history rooms and what comes from then on. From F5 on the server no longer has the
old messages either, so F5 needs MD6 and backups that contain the messages. Both are there by then.

**The key backup** (#84) has version 2 since F1b. The layouts are at the top of
`client/key_backup.odin` and `client/key_backup_messages.odin`:

```
header, 68 bytes                 as version 1, with version = 2, and then the block's length (4)
block                            as version 1; after the last key store:
  1   messages: 1 if a stream follows, else 0
stream, only if messages = 1     chunks of 64 KiB, the last one shorter, each with a 16-byte tag
  key   = HKDF-SHA256(ikm = the block's argon2id key, salt = none,
                      info = "haychat-key-backup-cache-v1")
  nonce = chunk number (u64) || 1 for the last chunk, else 0 (u8) || 15 zero bytes
  AAD   = the 68-byte header
  plaintext: pieces of cache files, each whole within its chunk, then zeros:
              what the file's header says in the clear (104), the file's key (32),
              where in the file the data belongs (8), its length (4), the data
```

- The counter nonces are safe because the salt, and with it the key, is new for every backup. A
  chunk opens only in its own backup and in its own place, and a file that was cut has no last
  chunk.
- **Every chunk stands alone,** so a damaged one costs what is in it. The first draft had each file
  in one row with its length in front, where one damaged chunk would have cost everything after it.
  The cache file's own records then say what is missing.
- **The storage key stays at home.** The first draft put it into the block. Then the importing
  profile would have had to open every header with a foreign key, and the key of all the exporting
  computer's files would have been in a file that people carry around. Each piece has its file's own
  key instead.
- The 32 MiB limit applies to the block, whose length is in the header. The stream has none, and is
  written and read chunk by chunk: of 100,000 messages only the index is ever in memory, and only
  while messages are added. The free space is not checked before: "The disk is full." comes when it
  is, and the unfinished file is deleted.
- **Files that do not open are left out,** and the page says of how many conversations. A file that
  cannot be read from the disk fails the export: the backup may be made because the disk is going.
  `.damaged` and `.unreadable-N` copies are never included.
- `KEY_BACKUP_VERSION` is 2, also for a backup without messages. `CONFIG_VERSION` stays: nothing in
  `config.json` changed. An older client says "This backup was made by a newer version of HayChat.
  Update HayChat to import it."
- A checkbox **Include my messages (57 MB)**, on by default (decision 2). The copy is made between
  two appends, up to the last flushed record.
- From MD5 on the same dialog also opens from **Add a computer…**. Whoever removes the tick then
  reads: "A computer that you set up with this file will not have your encrypted messages."
  ([MD] 11.2)
- **On import** the client wraps each file's key again under the *importing* profile's own storage
  key while it writes the file. Only the header changes. Into a new profile, or over another
  account, the files go into a directory next to the key stores' and become valid in the same step
  (`restored_key_stores` in PR #278). Over the *same* account, the files on the computer stay and
  get the records they lack, by client message ID, after the restore and in the same way as below.
  A message that arrives this way no longer counts as left behind. When this profile's
  `storage.key` cannot be used, a restore with messages changes nothing, and the dialog asks whether
  to restore the rest without them. Whoever has only this backup must not lose the account over it,
  and **Only add** brings the messages once the file can be used again.
- **The file is read twice,** for the question and for the restore. If fewer conversations or bytes,
  or more damage, come out the second time, the restore stops before anything changes: the user
  agreed to replace an account by what the first reading found.
- **Importing only the messages.** When the file belongs to the account that is signed in, the
  dialog asks: **Only add the messages this computer lacks** · **Replace everything with the
  backup**. The first one takes the cache files and nothing else: no keys, no settings, no contacts.
  So it makes no new device either, also after MD5. **F1b built it**
  (`client/message_cache_import.odin`), with these rules:
  - Another computer wrote the records, or somebody who knows the passphrase. Each one is checked
    as if the server had just sent it: the sender's identity key is this computer's **pin** (both
    sides' in a direct conversation), the signature and the commitment to the message key hold, an
    edit names its message, and in a room the sender was a member of that epoch in the log this
    computer verified. Without a pin the client fetches the sender's bundle first, and the room's
    log if it is older than the room; after 30 seconds it goes on without them.
  - What does not pass is left out and counted. So are rooms the user is not in, and servers that
    are not in the list, not connected, or know this identity as another account.
  - **It never deletes, and takes nothing over about deletions.** What this computer has as deleted,
    by its author or on the server's word, is not added, and neither are edits of it. A message
    that the exporting computer had hidden for less than a week is added like any other, and the
    next page hides it again.
  - The message's ID and time are only the backup's word: no signature covers them. A wrong ID makes
    the message a copy of another one, which is not shown.
  - Messages the server does not list stay unseen, as always. They are in the file.
  - Stopping it, or a full disk, leaves what was added. The next time goes on from there.
  - An added message of the user's own does not switch pictures on for the other person (#142):
    from the cache it says nothing about the key that person has now.
- **From MD5 on** the second choice is not offered on a computer that is an active device of the
  account ([MD] 10.4). It would only make one more device.
- **Cursors after an import:** each conversation's cursor is the one in its cache file, or 0 without
  a file. The direct cursor and the envelope cursors start at 0. The key stores' `cache_files` are
  made anew from the files.

What the key stores in it contain changes with the packages:

| Package | In the backup |
| --- | --- |
| F1, F2 | As in version 1: the profile's one encryption key, no `room_chains`. The server still has every envelope. |
| F3 | Also `room_chains`: first keys in Full history rooms, current positions in From join rooms. A position opens nothing before it, and without it up to 24 hours of messages would be unreadable: the chain's envelope may name a key that the next line deletes. |
| MD5, until F4 | The exporting device's own encryption key, and the older ones it keeps for opening. On a former copy that includes the key that all copies shared, which is the one that opens the old messages on the server ([MD] 10.4, 10.5). |
| MD6 | The account key only in its locked form ([MD] 10.4) |
| F4 | The current encryption key of the exporting device for each server, only for opening. Older keys, first keys of own From join chains and all ratchet states stay out: they would undo the deletion. |

**From MD5 on, restoring makes a new device** ([MD] 10.4); before that it makes a copy that shares
the one key, as today. A backup is also MD5's way to add a computer. The new device has keys, marks
and a timer of its own and never uses the exporting device's key for anything but opening. So a
backup can be restored next to a computer that is still in use, and neither takes anything from the
other.

**From F4 on the client replaces the key just before it writes the file** (decided, section 14), and
waits up to 30 seconds for the servers' answers. The key in the file is then the current one until
the device's next rotation, so a restored backup can read what was sent to that device in that time.
The price: **whoever gets the file and its passphrase can read new messages for up to 7 days.** The
export dialog says it: "Until your keys are next renewed, in up to 7 days, this file can also open
new messages. Keep the file and its passphrase safe." The user guide says it too, and adds what is
true of every backup: the file contains the account key (from MD6 on behind a passphrase), so its
finder can also sign in as the user, as one more device in the user's list.

A server that does not answer in time, or cannot be reached, does not stop the backup. For that
server the file contains the newest key and the last confirmed one, and the dialog names the server.

**F4 needs two rules from [MD]. Both are in its section 6.3** and built with MD2, so decision 11
stands. Messages between the backup and the loss were sealed for the *old* device, so without these
rules a restored backup could read them only if that device was the account's first. That reading is
the whole benefit of replacing the key before the export.

- **The new device gets the old one's wraps.** The server gives a device its own wrap of a message,
  or else one of the same account whose key name is on a short list the client has sent
  (`ClientHeldKeys`, at most 16 names). The list has the names of the older keys the device still
  has. This covers former copies and restored backups with one rule. It gives nothing away: a wrap
  is of no use without the key. And a wrap for a key this device never had then always means that a
  copy of the device exists (section 7.3), never just an older wrap of another device.
- **They are still there.** Removing a device deletes no wraps. The server keeps them until
  retention deletes the messages, whether the user removes the old computer in the restore dialog
  ("No, it is gone") or has done it earlier from another one. The removed device cannot fetch them,
  because it can no longer sign in.

*Rejected:* rotating right after the export, so that the file's key receives nothing more. It
protects little, because the file is encrypted with a passphrase and contains the identity key
anyway, and it would make every restored backup blind from the first minute.

The user guide says today that keys do not change, that an old backup still opens everything and
that old messages are on the server (PR #278's text). This has to change with F4.

**What a restored backup can read:**

| Messages | With the cache in the backup | Without |
| --- | --- | --- |
| Before the backup | All | Full history rooms, and what the server still has that was sealed to the key in the backup |
| Between the backup and the import, before the old device's next rotation | Those the server still has, also on room chains that began before the backup (their position is in it) | The same |
| Between the backup and the import, after a rotation | None: that key never was in the file. Exceptions: the rest of a room chain that began before the rotation, and Full history rooms, from other members | The same |
| After the import | All, as a device of its own | All |

**The app reminds people** (D35, with F4 at the latest). When F4 first rotates, and after that when
the last backup is older than 30 days and new encrypted messages have arrived since, a line above
the conversation list says: "Your last backup is 5 weeks old. If you lose this computer, the
messages since then are lost too. **Back up now** · **Remind me in a week**". If the account has
another device that has signed in within that time, the second sentence is "If you lose this
computer, the messages since then are only on your other one." The line never covers anything and
can be turned off in Settings → Keys (`backup_reminder_days`, default 30, 0 for never). The client
stores the time of the last backup. Automatic backups come later (section 13), and they need answers
of their own, first of all where the passphrase comes from.

With a weekly backup, a lost computer costs at most about a week. An old backup in the wrong hands,
with its passphrase, opens its own messages and those sealed to the key it contains, and nothing
later (as long as its finder does not sign in as a new device).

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
  context      = serverIdentityKey || senderId || recipientId || both account keys
                 || both device keys
```

Each side sends its next step only after it has received the other's latest, so the steps form one
line without branches. A step's private keys are deleted when the other side's next step has been
received. As in the envelope, an attacker has to break both X25519 and ML-KEM.

```
Step record, 2402 bytes                        Message, 165 + ciphertext (437 for a short one)
  0     1    version = 1                         0   1   version = 1
  1     1    kemAlgorithm = 1                    1   16  clientMessageId
  2     16   sessionId                           17  16  sessionId
  18    4    step                                33  4   step
  22    4    previousCount                       37  4   index
  26    8    the recipient's keyId (7.1)         41  32  key commitment (D39)
             (step 0, else 0)                    73  24  nonce, random
  34    32   X25519 public key                   97  4   length
                                                 101 n   padded text and tag
  66    1184 ML-KEM-768 public key                   64  Ed25519 signature,
  1250  1088 ML-KEM-768 ciphertext                       "haychat-dm-ratchet-message-v1"
  2338  64   Ed25519 signature,
             "haychat-dm-ratchet-step-v1"
```

Both signatures cover their label, the context and every byte before them. The text is sealed with
AAD = `"haychat-dm-ratchet-body-v1" || context || bytes 0..101`. The client message ID is in the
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
- **The sender's own copy.** The sending device makes no key for itself. The message goes into its
  cache *before* it is sent, and the new state is on disk before the packet leaves. A key is thus
  never used twice, even after a crash. This costs one fsync, about 5 ms, on the worker.
- **State:** about 1.5 KB per session, one small file per contact, never in a backup.
- **Several devices.** There is one session per *pair of devices*, also between a user's own. With
  three devices on each side a message has five recipients. The text is then sealed once, under a
  random message key, and each session adds an entry with that key sealed under its next ratchet
  key: about 72 bytes. The layout above is for one device on each side; F6's own plan gives the
  final bytes. A change of direction costs one step record per pair, up to 12 KB here. For
  comparison, F4's envelope has 7.3 KB in *every* message with six devices.
- **A copied profile** must not go on with the same state. It becomes a device of its own
  ([MD] 10.2) and starts new sessions, and so does a restored backup.
- **Lost state** (D28): the client sends a signed `ClientDirectSessionReset{sessionId}`
  (`"haychat-dm-session-reset-v1"`), and the other side starts a new session. Messages the client
  never read stay unread there. If the message went to no other device of Bob, the sender
  sees "Not read by Bob. Send again?". **Nothing is sent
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
| Bytes of a short message, one device on each side | 2769 | 437, plus 2402 when the direction changes |
| New state | one key per device and server | a session per pair of devices that must never be lost or copied |
| New failure modes | few | lost state, reset, several sessions |
| Several devices | one more wrap for each | one more session for each |

**The ratchet does not make rotation needless.** Room keys, voice keys and the first message of
every session still use the bundle key. Rotation in turn covers most of what is gained, for all
kinds of messages, with little new code. **Decided:** F6 comes last. By then every device has its
own keys, so its state is per device from the start. It also waits for the outside review (#83) of
its layout.

*Rejected:* the ML-KEM Braid: an erasure code and an ML-KEM split into halves, which
`core:crypto/mlkem` does not offer, to save bytes HayChat already spends. *Rejected:* a classical
Double Ratchet only. Its healing gives nothing against recordings and a later quantum computer
([DR] 8.11), so it would undo part of the post-quantum work.

## 11. Order of work

Each package is one pull request that can be reviewed and merged alone.

| Package | Contents | Protocol | Migration | What the user gets |
| --- | --- | --- | --- | --- |
| **F0** Named keys (built) | 7.1, publish limit | yes: envelope version 3 with the hash tree and the key commitment, room message version 2, `ServerSealRefused` | yes: `key_id`, wrap size, position and hashes | No message is sealed to a key its reader lost; smaller room keys |
| **F1** Message cache | F1a: sections 4 and 5, `storage.key`, key store format 6, Settings → Storage. F1b: backup version 2 and the import of messages only (section 9); after PR #278, which brings the fsync | no | no | A copy of the history of its own, lasting replay check |
| **F2** Sync | Section 6, in two parts, both built: the server with the whole protocol, then the client | yes: 53 | yes: 31, `change_id`, marks, `history_id` | Complete local copy, smaller pages |
| **F3** Chain keys | 7.2 with its two tables, positions in the backup, ascending indexes checked by the server (D38) | no: one more case of an existing refusal | no | The client no longer keeps the keys that open other people's old room messages (it keeps those of its own chains until F4, D14, and the server has all of them until F5) |
| **MD1 to MD6** Devices | [MD] 15 | yes | yes | Every computer has its own keys, and a lost one can be locked out |
| **F4** Key rotation | 7.3 to 7.5 per device, backup reminder, export dialog, both models as a test. First: no change can get past the cursor (6.1, "The number before") | yes: confirmation with a line, signed refusal, newest chain | no: bundle version 3 is MD2's | **Forward secrecy** for direct messages, From join rooms and voice |
| **F5** Retention | Section 8 with readers per device, admin setting, SQL helpers | yes | yes: `expired_at`, settings | Encrypted content leaves the server |
| **F6** Ratchet | Section 10, after #83 | yes | yes: `direct_ratchet_steps` | Per-message forward secrecy in direct messages |

**Why this order.** F0 closes a gap that exists already, and F4 depends on it. It touches nothing
that F1 touches, so both can start at once. (The brief for this design expected the cache to be the
first package. It still is the first step of the main line.) F2 needs a place to put the messages.
F3 and F4 delete keys and need a complete cache.

**Devices before F4** (decided). With a new key every week, one key per account can serve only one
computer. If F4 came first, a user's second computer could neither read nor send encrypted messages
for as long as six packages take ([MD] 13.1), and F4 would have to be written twice. The price is
that forward secrecy comes later: until F4 a stolen key opens everything, as today. F5 needs the
devices as well. It asks which of them have a message, and without MD6 nobody could remove a lost
one, which would then hold everything for 30 days.

**F4 before F5,** because retention protects only against an honest server, and because after F4 the
rows it deletes are useless to everyone who has caught up. Retention then takes nothing from
anybody but absent devices, which the hold time covers.

F3 moves chain keys forward but never removes a chain, so the number of entries in the key store
still grows. Removing needs the exact order of chains and the line from the server, which come with
F4.

**What F0 to F3 prepare,** so that the devices only have to be added ([MD] 13.2 has the same list
from the other side, with the points that concern F4 to F6):

| Package | Made ready | What the device packages then do |
| --- | --- | --- |
| F0 | Wraps ordered by account *and* key name, in a hash tree; "a current key of the account" (7.1) | Several wraps per account, no new envelope version |
| F1 | A random storage key instead of one from the identity key (4.2); evidence kinds 4 to 6 kept free for a signing device (4.3) | Write those kinds. No file is written again. |
| F2 | Marks per device from the start, because the devices came first (6.1); a waiting line for a missing device list (6.3) | Nothing |
| F3 | The check "may this requester have the key?" in one procedure (7.2) | MD4 asks it for a device instead of a member |

**What an upgrade does to existing history.** F0: old envelopes stay readable. F1 and F2: the first
sync copies everything the account can still read into the cache. F3 and F4 wait for that to finish.
From then on the old rows open only from the cache. A user who starts the new client much later
loses nothing before F5's hold time ends, if it is their only computer; for a second one see
section 9. **After F4, going back to an older client loses access** to everything sealed to the new
keys, and the release notes have to say it.

### Tests and proofs

| Package | Unit tests | Live proof |
| --- | --- | --- |
| F0 | Vectors for the key ID, the tree and version 3 envelopes; the ID the same in client and SQL; the tree at every position for 1 to 100 wraps, with a changed wrap, position and path; wraps out of order or twice; the server refuses an outdated name in every kind of envelope; every line of the refusal table, and the end after three tries; a room key goes out although one member is always refused; a wrap for an unknown key is not rejected; a reconnecting client seals nothing before the digests (the test of section 1), nor for a missing or outdated bundle; no fetch loop when the same keys are signed again; an envelope and a room message, validly signed, whose commitment is not their key's are refused by everyone who opens them | A contact makes a new encryption key while the other client is offline with a message in the queue; the message arrives and opens |
| F1 | Known-answer vectors for both layouts (`dev/tools/e2ee-vectors.py`); a wrong key, a changed byte, a swapped record, another server's file, another conversation's file; a cut-off tail at every length; a file that ends at a record boundary but too early; an older copy; damage in the middle; an erased record without a Removed record; erase and rewrite, with the replay check afterwards; survives restarts; `storage.key` missing, damaged, and kept when an older build saves `config.json`; pages that do and do not cover a message's place, also for a member added again; backup version 2 into a new profile, over another account and over the same one, and version 1 as before | Restart, history shows with the server's sealed bytes removed by SQL; an edit and a delete reach the cache; the file replaced by an older copy, and the messages come back |
| F2 | Every line of 6.3's table, with the cursor *and* the mark after it; a signature that fails before the pin is confirmed; the mark set free when the content is gone; 250 changed direct conversations, one of them changing between two pages; marks with another `historyId`; From join cut; several edits of an old message, all versions; the lock against skipped numbers | A client that was away gets messages, edits and deletes in order, also in more than 100 direct conversations; a second client under the same account |
| F3 | After use, the key is neither in the key store nor in memory (recording allocator); both columns of the crash table in 7.2; one's own message after a crash before the echo; a second envelope does not move a position back, and reading a chain again opens old messages without moving it; a key that comes after 24 hours opens what was left behind; every line of 7.2's envelope table; the server refuses an index at or below the highest, also after a delete, and never one from a client that sends, edits, is refused and starts new chains at random; R1, R2 | Kill the client between showing and flushing, restart, compare all messages, the sender's too |
| F4 | R3 to R10 and the crash table in 7.5, each with a clock that jumps both ways; a conversation that appears between a list and the line; every bundle case with "verified"; a server that never finishes, one that refuses, one that invents a refusal, one that goes on handing out the old key; two devices of an account that rotate independently; a copied profile folder whose timers both run out; a wrap naming a key this device never had; a computer first started after the other one's rotation, which reads what section 9 says and nothing less; an answer to a key request for an older chain (D34); a contact with the newer pin after a database restore | Rotate with messages and voice in flight, with two devices per account; a copied folder is refused and becomes a device; a restored backup reads what was sent to the old device after it, and the old device is removed only then; a copied database and the new profile no longer open an old message |
| F5 | Every row of the table in 8.1; the constraints; an upgraded database with old rows, also from before devices; 0 keeps everything; the comparison program of 8.3, now also for edits and wraps per device | Rows aged by SQL; an absent member; an absent device of an active member; a removed device; Full history untouched; the conversation list and unread counts; a restored database |
| F6 | The prototype's random conversations as a test, also with several devices on each side; vectors; reset, also replayed; no downgrade; no key used twice after a crash | Both offline in turn, both starting at once, lost state, a second device |

**A random test comes with F4.** It plays section 7.6's events against the real client state and
fails when a message is lost that section 12 does not list. It should include what the model left
out: a lying server, voice keys, unchecked chain keys, a changed identity, and Full history rooms.
Random events alone found one of the mistakes only once in 520 runs, so each rule also gets a
test of its own.

The harness needs `cache-stats`, `key-rotate`, `retention-set DAYS HOLD` and `sync-status` (cursor,
mark and what was left behind).

**Measurements** to add to `docs/e2ee-measurements.md`: section 1's rows on Linux and Windows, the
first sync of 10,000 messages, bytes per sign-in, and the direct message page. Budgets: no fsync
on the UI thread; opening a conversation with 10,000 cached messages within 50 ms; a rotation adds
at most 5 ms to a sign-in.

**Documentation** per package: `docs/protocol.md`, `docs/user-guide.md` (what is kept where, what
a lost device means, what "verified" means after a renewed key, why every computer should be started
once after the devices came in, that a new backup file opens new messages for up to 7 days),
`docs/client-configuration.md`, `docs/server-configuration.md` and `docs/rooms-and-accounts.md`
(retention, and that Full history rooms have none), `docs/testing-harness.md`, the `AGENTS.md`
files, and the limitation in `docs/plan/e2ee-design.md` 1.3.

## 12. What can go wrong

### 12.1 What a user can lose, and what they are told

A loss that is not in this table is a bug. F0 to F3 lose nothing: the server still has
everything, and the client still has the keys. They only add clearer messages. What MD1 to MD6 can
lose is in [MD] 15.2.

| From | What is lost | When | What the user sees |
| --- | --- | --- | --- |
| F0 | Nothing new. Messages sealed to a key that no longer exists (as today) | The encryption key was lost, or sealed before F0 | "This message was sealed to a key this device no longer has." |
| F4 | All direct messages and From join history since the last backup | The computer or the profile is lost, and the account has no other device | Before: the backup reminder. After an import: "This message is no longer on the server, and this device has no copy", many in a row folded into one line |
| F4 | Messages sent after a rotation that followed the backup, until the import | A backup is restored | The same line; the import dialog says it beforehand |
| MD5 | On one computer: what was sent between the first key change of the account's other computer and its own next start | It has not been started since devices came in. The key change comes with the first removal of a device, at the latest a week after F4 (section 9). | "This message was written before this device could receive it." The other computer has these messages, and a backup from it closes the gap: **Only add the messages this computer lacks**. |
| F4 | Room messages from a chain whose key the member never got | Left out when the chain began (no usable key, or a changed key the sender had not accepted), and nobody answered before the sending device's next rotation, which comes between minutes and 7 days later (D14) | "You can't read this message. Its key never reached this device." |
| F4 | A message that could not be checked | The server did not deliver the sender's key bundle within 24 h of signed-in time, and the encryption key was deleted after that | "This message could not be checked in time." |
| F4 | What was not fetched within 48 h of signed-in time | The server never lets the client finish (R6), a damaged room log is not repaired in time | "Some messages from before 3 January could not be fetched in time", with the conversations |
| F4 | New encrypted messages on one server | That server has refused the client's new key for 7 days of signed-in time (R7) | A warning from the first day on, which names the consequence |
| F4 | Messages in the damaged part of a cache file whose keys are gone | A damaged disk, or a file replaced by an older copy | "39 messages of this conversation were damaged on this device and could not be fetched again." |
| F4 | Messages that arrived but were not yet opened | The key store file is lost or damaged. The cached messages stay readable, because their key is in `storage.key`. | The client makes a new key and says so; the rows show D32's text |
| F4 | All cached messages | `storage.key` alone is lost or damaged. It is written once and never changed, and it is in the backup. | "The messages on this device can't be opened any more. You can restore them from a backup." |
| F4 | Messages sent between a database restore and the owner's next sign-in | The operator restored an older backup, which has older key bundles, and the sender still had the older key pinned | D32's text. A sender with the newer pin cannot send, and is told so (section 8.4). |
| F5 | Messages older than the hold time, on this device | It was off for longer than that (30 days by default), or its disk was full for that long | "This message is no longer on the server, and this device has no copy." Other devices of the account that were on have them. |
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
| Someone forgets a computer, and starts it months after MD5 | Release notes, MD5's notice, a week before the first weekly key change; a backup from the other computer closes the gap (section 9) |
| F4 waits for six packages, one of them the largest of all ([MD] 15) | F0 to F3 are useful alone. If the devices take too long, [MD] 13.1 describes a way to rotate earlier for accounts with one computer only. |
| A backup file gets into the wrong hands | It opens new messages for up to 7 days, which the export dialog says. With the identity key in it, its finder can do more than that anyway. |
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
- Adding a computer by code, and moving the history to it ([MD] 17). Once F5 is there, moving the
  history is the only way to a complete second computer without a backup file.
- One-time prekeys, if F6 shows a need for them.

## 14. What the maintainer decided

All on 2026-12-24. One small question came up later and is open (section 15.5). The last column says
what a decision means for users as far as it goes beyond the question. Decision 12 came last and
overtakes 2 and 10.

| # | Question | Decision | Worth knowing |
| --- | --- | --- | --- |
| 1 | How long does the server keep messages for someone who has not fetched them? | 7 days once everyone has them, at most 30 days otherwise, both adjustable (D22) | In rooms with a member who is rarely there, 30 days is the usual case (8.1) |
| 2 | May key rotation end the use of one account on two computers until #86 exists? | Yes, with a clear notice | Does not arise any more, see 12 |
| 3 | May Full history rooms keep their longer chains (1000 messages or 7 days)? | Yes (D13) | |
| 4 | Does retention also delete sealed room messages and edits in From join rooms? | Yes (D23) | |
| 5 | Does the ratchet wait for #86 and the outside review (#83)? | Yes (10.4) | #86 now comes before F4 anyway. Between F4 and F6 a stolen key opens about 7 days of direct messages. |
| 6 | Does a contact stay "verified" when their encryption key is replaced? | Yes, if their identity key signed the new one (D18) | |
| 7 | Who makes sure that there is a backup? | The app reminds people, with F4 at the latest. Automatic backups are a follow-up. (D35) | |
| 8 | Is there a time limit in Full history rooms? | No. The docs for users and operators say so clearly (D23) | |
| 9 | Is the cache limited, and what happens to messages the server removes? | No size limit. They stay in the cache for 7 more days, hidden (D6, D8) | A message its *author* deletes is erased at once |
| 10 | After the weekly key change, can the second computer still *send* encrypted messages? | No, neither read nor send, until #86 is built | Does not arise any more, see 12: every computer reads and sends |
| 11 | Is the key replaced before or after a backup is written? | Just before (D15). The file then holds a live key: whoever gets the file and its passphrase can read new messages for up to 7 days. The user guide and the export dialog say so (section 9). | A restored backup can read what was sent to the old computer in those days. This depends on two rules, which [MD] 6.3 has (section 9). |
| 12 | Do several devices per account (#86) come before the weekly key change? | Yes: F0 to F3, then MD1 to MD6 of PR #288, then F4, F5 and F6. Pairing by code and moving the history are left out for now. | No computer stops working. Until F4 a stolen key opens everything, as today. A computer that is not started between MD5 and the first key change misses the messages in between (section 9). |

## 15. Where this stands after F2

As of 2026-12-24, for whoever goes on, perhaps much later.

**HayChat has no forward secrecy yet.** The client keeps a complete copy of what it can read, which
is what everything else here needs. But no key and no message has been deleted for it anywhere:
whoever gets a profile's keys, and what the server stored, can read everything ever sealed to them,
as before F0. Forward secrecy comes with F4, and only then may a text for users promise it.

### 15.1 What is there

| Package | Merged as | What it does today |
| --- | --- | --- |
| F0 | #314, protocol 49, migration 27 | Every wrap names the key it was made for. The server refuses one for an outdated key, and the client seals again. Envelopes and room messages commit to their key. |
| F1 | #315 (F1a) and #336 (F1b), no protocol change | The encrypted message cache, `storage.key`, Settings → Storage. Key backups with the messages, and an import that only adds messages. |
| F2, server | #355, protocol 53, migration 31 | Change numbers, `ClientSyncMessages`, `ClientFetchChangedDirects`, `omitSealed`, marks per device, `historyId` with `deploy/sql/new-history-id.sql` |
| F2, client | the pull request with this section, key store format 8 | After every sign-in the client fetches what it lacks in all encrypted conversations. It has a cursor for each, tells the server its marks, waits for keys that are late, and asks for history pages without the sealed bytes. |
| MD1 to MD3 of [MD] | #300, #318, #334, #385; protocols 50 and 54 | Devices sign, and direct messages are sealed for each device. The server still refuses a second device. |

Nothing of this is half finished: every package works without the next one, and none of them waits
for a date. The live proofs `--message-cache` and `--message-sync` show F1 and F2 end to end.

### 15.2 What is there and has no use yet

- **The marks.** `room_sync_marks` and `direct_sync_marks` are written, and nothing reads them
  before F5. `envelope_id` in them is always 0 until F3.
- **The cursor** decides what is asked for next, and whether pages come without the sealed bytes. No
  key is deleted because of it.
- **`ServerRoomKeys.upTo`** and **`ClientHeldKeys`** are in the protocol. The client uses the one
  with F3, and sends the other with F4.
- **The list of chain positions** in the cursor's record (4.3) is empty until F3. A list from a
  later client is passed over.

### 15.3 What is missing

| Package | What is missing until then |
| --- | --- |
| **F3** (7.2) | The key store has the first key of every room chain. The server takes an index that is below the highest one of its chain. Chains have up to 1000 messages. |
| **MD4 to MD6** | Room keys, voice keys and the member log do not know devices. Nobody can use two devices with keys of their own, or lock out a lost one. |
| **F4** (7.3 to 7.5) | An encryption key lives as long as its profile. No backup reminder. The random test against the real client. |
| **F5** (section 8) | The server keeps every sealed message and room key for good. |
| **F6** (section 10) | Direct messages have no ratchet. It waits for the outside review (#83). |

F3 is next in the decided order, and needs nothing of MD4 to MD6. If MD4 is built first, F3's check
of who may have a key has to ask for the device from the start.

**If F3 to F6 never come,** F0 to F2 still are worth having: messages are not sealed to keys their
readers lost, the history is on the user's own computer and in the backup, edits and deletes arrive
after being away, and pages are smaller.

### 15.4 What has to be settled first

These points are spread over this document. None of them does harm today, because the server has
everything.

**Before F3**

- After damage the client has to read a room's key envelopes from the beginning (4.4), because the
  key store no longer has the first keys. It also has to say how many messages could not be fetched
  again. F2 does neither, and needs neither.
- F3 to F5 should not be in the same release as F1 (12.2).

**Before F4**

1. **No change may get past a cursor** (6.1). Today a change by hand in SQL that does not lock the
   tables first can be stepped over for good. It has to become impossible, not only forbidden.
2. **`ClientHeldKeys` goes out before the first question of the sync** in every session. Otherwise a
   message sealed to an older key of this device comes without a wrap, and counts as finished.
3. **Messages under a new identity key** that the user has not accepted have to be cached
   (section 5). In F2 they wait, are left behind after a day, and are read again once the key is
   accepted.
4. **A server that reports another account ID** must not make the client put its files aside for a
   week and then delete them (4.10).

**Before F5**

1. **Damage in a file is found when the file is read,** so the server may have too high a mark until
   then (6.4). The same goes for a file that was replaced by an older copy of itself. The time that
   messages are kept has to allow for that, or the files are read in turn, or `cache_files` keeps
   each file's length and the client compares it at sign-in.
2. **A report brings the signed bytes with it** (4.10).
3. **"It is in the file" does not mean "it was not deleted"** (4.10).

**Whenever there is a reason**

- **A server that lies can make the client use memory.** Each answer has a limit, but not what many
  answers add up to: direct conversations that `ServerChangedDirects` names, history pages that wait
  for a file to be read, and items that wait for a key, of which only the number is kept above 2000
  in a conversation. It lasts at most until the client is closed. A limit has to tell a lie from a
  long absence, because what it drops is missing from the copy.

### 15.5 The open question

After **Delete messages from this device…** the client fetches everything again from the next
sign-in on, as far as the server still has it. The dialog and the user guide say so. So whoever
wants the space back, or the messages off this computer, has them again after the next start. The
other way is to remember the choice and to fetch only what comes afterwards, perhaps as a setting.
That has to be settled before F5 at the latest, because from then on what was not fetched is gone.

### 15.6 What other work has to keep up meanwhile

- **A statement that changes messages** takes its change number under the lock. SQL by hand locks
  the four tables first and commits at once (`server/AGENTS.md`, `deploy/README.md`).
- **A number that is sent to a client** never tells a member of a From join room of something from
  before their time (6.1).
- **A new reason why a message does not open** gets its line in `messageSyncJudge`
  (`client/message_sync.odin`) and in the table of section 6.3: finished, waits, or left behind. The
  wrong one is harmless today and loses messages from F4 on.
- **A new place that opens encrypted messages** asks the cache first, and gives it what it opened.
- **After a database is restored,** the operator runs `deploy/sql/new-history-id.sql`.
- **The files only grow.** There is no limit on the cache's size (4.10).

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
- **[RFC 9771]** *Properties of Authenticated Encryption with Associated Data (AEAD) Algorithms*,
  2025-05: <https://www.rfc-editor.org/rfc/rfc9771>. Section 4.3.3 (key commitment).
- **[RFC 9162]** *Certificate Transparency Version 2.0*, 2021-12:
  <https://www.rfc-editor.org/rfc/rfc9162>. Section 2.1.1 (hash tree), 2.1.3 (proof that a leaf
  is in the tree).
- **[Sesame]** M. Marlinspike, T. Perrin, *The Sesame Algorithm*, revision 2, 2017-04-14:
  <https://signal.org/docs/specifications/sesame/>. Section 4.2 (old sessions expire), 6.2 (deleting
  prekeys although the server objects; forced new sessions).
