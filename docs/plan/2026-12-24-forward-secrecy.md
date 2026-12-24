# HayChat: forward secrecy for chat (2026-12-24)

> **Status (2026-12-24).** Design for #85, no code yet. The maintainer answered the issue's six
> questions on 2026-12-24; this document builds on those answers and says where one causes a
> problem (section 2). The open questions are in section 14. Protocol and migration numbers are
> placeholders: each package takes the next free number when it merges.

`main` is at protocol 42 and schema migration 24 (917734b). Chat is end-to-end encrypted, but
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

1. **F1, the message cache.** The client keeps every encrypted message it has verified in an
   encrypted file on disk.
2. **F2, sync.** The client fetches everything it is missing, in order, and tells the server how
   far its cache reaches.
3. **F3, chain keys.** Room keys are deleted after use, and sending chains get shorter.
4. **F4, key rotation.** The encryption key is replaced every 7 days and the old one deleted about
   2 days later. This is the step that gives real forward secrecy.
5. **F5, retention.** The server deletes encrypted messages and room keys after 7 days, once every
   reader has them, or after 30 days at the latest.
6. **F6, a double ratchet for direct messages.** Every direct message gets its own key, and a
   stolen key stops working after the next reply.

## Goals

1. Someone who obtains a profile's keys must not be able to open encrypted messages that were
   sent and received before, not even with copies of everything the server ever stored.
2. History stays readable for its owner, and no message is lost because its key was deleted too
   early.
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

Every line number is from 917734b.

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
- **Files are replaced without an fsync** (`writeFileAtomically`, `client/config.odin:247-262`).
  After a power cut the file can be old or damaged. That is acceptable for a cache and not for
  keys that exist only once.
- **Voice** uses keys that never reach a disk, but the envelopes that carry them are made for the
  same long-term encryption keys. A server that recorded a call and its key envelopes can open it
  with a stolen key today. F4 fixes that too.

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

Two more tests are described where they matter: the retention SQL (section 8) and a prototype of
the ratchet (section 10).

## 2. Where a decision causes a problem

The six decisions are followed. These are the places where one has a consequence the issue did not
mention.

| Decision | Problem | What this design does |
| --- | --- | --- |
| 1. Cache key derived from the profile | `config.json` lies next to the cache. The encryption helps only when the cache leaks without `config.json`. | Follows it, says so in the user guide, and leaves room for the OS keychain in the file header (D3) |
| 2. Cache in the backup, on by default | PR #278's file is one block of at most 32 MiB; 100,000 messages are 57 MB. It also leaves out room keys "because the server keeps every envelope", which stops being true. | A second backup version with a streamed section (section 9) |
| 4. Chains of 100 messages or 24 hours | In Full history rooms the chains are kept anyway (decision 3), so shorter chains protect nothing there. They cost storage for good: about 870 MB instead of 124 MB a year with 100 members and 20 daily writers whose clients keep running. | Shorter chains in From join rooms only (D13, question 3) |
| 5. Delete "after a time or after a recipient has fetched" | Two separate problems. Deleting on fetch loses messages when a client crashes before saving them, and takes them from a second copy of the account. Deleting after a flat 7 days loses the messages of anyone on a two-week holiday. | Both conditions together, with an upper limit (D22, question 1) |
| 5. "Envelopes and sealed direct message rows" | Without its key envelope, a sealed room message is ciphertext nobody can open. | Deletes those too (D23, question 4) |
| 6. A double ratchet | Its state belongs to one installation. Two copies of one profile cannot share it. Key rotation already has the same problem. | Section 9, and a recommended order (questions 2 and 5) |

## 3. Threat model in plain words

Four attackers matter:

- **Device thief:** has the whole profile directory: `config.json`, the key store and the cache.
- **Key thief:** has the keys but not the cache (a leaked `config.json` and key store, or an old
  backup without messages), and can read the server's database as it is today.
- **Key thief with recordings:** the same, and the server or the network kept a copy of
  everything that ever passed.
- **The server alone:** never had a key and never gets one. Nothing here changes that.

What each can read of the messages that were **already received** when the theft happens:

| After | Device thief | Key thief | Key thief with recordings |
| --- | --- | --- | --- |
| today | everything (by asking the server) | everything | everything |
| F1, F2 | everything (now also offline) | everything | everything |
| F3 | everything in the cache | everything: the server still has the chain keys | everything |
| **F4** | everything in the cache | about the last 9 days, and Full history rooms | the same: about the last 9 days, and Full history rooms |
| F5 | everything in the cache | the same, and the server holds less to take | the same as F4 |
| F6 | everything in the cache | rooms: about 9 days. Direct messages: none already read | the same |

"About 9 days" is the rotation period of 7 days and the 2 days an old key is kept (D17). A client
that has been off for a month has a key that is a month old. The encryption keys then live in the
key store, so a leaked `config.json` by itself opens no message at all.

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
  (decision 3). These rooms have no forward secrecy, and the room's info dialog says so.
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

| # | Question | Decision |
| --- | --- | --- |
| **The cache (F1)** | | |
| D1 | What is cached | Encrypted room and direct messages the client verified and opened, and their edits. Plaintext conversations are not. |
| D2 | What a record holds | The signed bytes as the server delivered them, plus the one message key that opens them |
| D3 | Cache key | A random key per file, wrapped with a key derived from the identity seed; the header names the key source |
| D4 | Files | One per conversation, append-only, written by a worker thread that fsyncs in groups |
| D5 | Who decides which messages exist | The server's list, as today. The cache only supplies content. |
| D6 | Size | No limit and no automatic pruning. Settings shows the size. |
| D7 | A verified message | Stays verified. The record names the identity key it was checked against. |
| D8 | Deletes | Signed by the author: erased at once. Only the server's word: hidden at once, erased after 7 days. |
| **Sync (F2)** | | |
| D9 | How a client catches up | A change number per message, fetched upwards from the client's cursor |
| D10 | "Fetched" | Means written to the cache and flushed. Reported per account and conversation. |
| **Chain keys (F3)** | | |
| D11 | Which keys stay | Only the next chain key and the keys of skipped messages |
| D12 | Order | Verify, show, flush to the cache, then advance the stored key, then report |
| D13 | Rotation | 100 messages or 24 hours in From join rooms. Unchanged in Full history rooms. |
| D14 | Requests for old keys | A sender keeps its own chain's first key only if a member was left out, for 24 hours. Full history rooms are unchanged. |
| **Encryption key rotation (F4)** | | |
| D15 | When | Every 7 days, after the client has caught up, and at once after a backup is imported |
| D16 | Which key | A fresh random one, per server, not derived from the old one |
| D17 | Old key | Deleted 48 hours after the rotation, once the client has caught up past that moment |
| D18 | Contacts | Accept a newer bundle signed by the pinned identity silently; "verified" stays |
| D19 | An older bundle | Refused by the server |
| **Server retention (F5)** | | |
| D20 | Setting | Days to keep, default 7, 0 for ever, 1 to 365; changed by admins, announced to everyone |
| D21 | What stays | The row: ID, sender, time, client message ID, chain position, edits' numbers, file links |
| D22 | When content goes | Older than the setting **and** cached by every reader, or older than the hold time (default 30 days) |
| D23 | Which content | Direct messages, room messages, edits, room key wraps and envelopes. Never in Full history rooms. |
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
Header, 152 bytes
  0   8   magic "HCMSGLOG"
  8   1   version = 1
  9   1   keySource: 1 = derived from the identity key (2 = OS keychain, later)
  10  1   conversation: 1 = room, 2 = direct
  11  5   zero
  16  8   this account's user ID
  24  8   room ID, or the other account's user ID
  32  32  server identity key
  64  16  fileId, random
  80  24  nonce
  104 48  XChaCha20-Poly1305(cacheWrapKey, nonce, fileKey,
                             AAD = "haychat-message-cache-v1" || bytes 0..80)

Record, 60 bytes and its body
  0   4   "HCR1"
  4   4   bodyLength, tag included
  8   1   state: 1 = live, 0 = erased (the only field outside the AAD)
  9   1   kind: 1 = message, 2 = edit, 3 = removed, 4 = cursor
  10  2   zero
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
                    3 = direct envelope v2 core, 4 = ratchet message (F6)
  73  32  message key
  105 4   length
  109 n   evidence; for direct messages the recipient's identity key (32) comes first,
          because the signature covers it
```

- An **edit** has the edit's ID, client message ID and time in those fields, and before the
  evidence the original's message ID (8) and client message ID (16).
- **Removed** holds the message ID, the client message ID, who removed it (1 author, verified;
  2 the server), the delete's signature and when the client learned of it.
- A **cursor** holds the change number up to which the file is complete (F2) and the server's
  `historyId` (section 8.4). It is written in the same append as the messages it covers, after them.
  The key store holds a copy that may lag behind, so that a client can compare its cursors at
  startup without reading any file.

A record is therefore bound to the server, the account, the conversation, its place in the file,
and through the evidence's own signature to its sender, chain position and edit.

*Rejected:* SQLite. It would be a new dependency, it writes a journal and temporary files that
also have to be encrypted, and the measurements show that nothing here needs a database.
*Rejected:* one file per server. Leaving a room would mean rewriting everything.

### 4.4 Writing, crashes and damage

- **One worker thread** owns the files, like the attachment worker
  (`client/attachment_transfer.odin`). It collects what arrives for up to 50 ms, appends it with
  one write and calls fsync once. The UI thread never waits.
- **A crash in the middle of an append** leaves an incomplete last record. Opening the file cuts
  it off. Nothing was reported or deleted for it yet (D12), so the message is fetched again.
- **A record that does not open** is skipped. The reader looks for the next `"HCR1"` whose record
  opens, so one bad block loses the messages in it and not the rest. The file is copied to
  `.damaged` once, and the client fetches what the server still has.
- **A full disk** stops the worker. The client says so, keeps its keys and reports nothing, so the
  server keeps the messages up to the hold time.
- **Two clients on one profile** are already excluded by the profile lock
  (`client/profile_lock.odin`).
- F1 also adds the missing fsync, of the file and of its directory, to `writeFileAtomically`.
  From F3 on, the key store holds keys that nobody else has.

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
| An admin removes a file | Nothing. The file's key is part of the signed message. The file is gone from the server. |
| The user leaves a room | The room's file is deleted. The confirmation says so. |
| The user is removed from a room | Hidden with the room, as today; the file is deleted 7 days later |
| A ban | Nothing on the device. Rooms the ban removed the account from follow the line above once the client learns of it. |
| A server is removed from the client | Its cache is deleted. The confirmation says so and names the size. |

**Erasing** sets the state byte to 0, overwrites the nonce and body with zeros, and calls fsync:
5 ms, whatever the size of the file. When erased records make up more than a quarter of a file and
at least 1 MB, the worker rewrites it under a new file key.

**Why 7 days for the server's word** (D8): an unsigned removal is something the server claims.
Before F5 a server that wrongly removes messages destroys nothing. Afterwards the caches are the
only copies, and one bad SQL statement could empty them all. Hidden for a week and then erased
does what moderation needs and leaves time to notice.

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

Every message row gets a `change_id` from one sequence, on insert and again on every edit and
delete. "What changed since my last visit" is then one question with one number as its answer, and
it includes the edit of a two-year-old message. Message IDs alone cannot do that.

```sql
CREATE SEQUENCE message_changes;
ALTER TABLE chat_messages ADD COLUMN change_id BIGINT;
-- filled in ID order, then NOT NULL DEFAULT nextval('message_changes')
CREATE FUNCTION message_change_id() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.change_id := nextval('message_changes'); RETURN NEW; END $$;
CREATE TRIGGER chat_messages_change BEFORE UPDATE ON chat_messages FOR EACH ROW
  WHEN ((OLD.edit_count, OLD.deleted_at) IS DISTINCT FROM (NEW.edit_count, NEW.deleted_at))
  EXECUTE FUNCTION message_change_id();
CREATE INDEX chat_messages_room_change ON chat_messages (room_id, change_id);
CREATE TABLE room_sync_marks (user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
  change_id BIGINT NOT NULL CHECK (change_id >= 0),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (user_id, room_id));
-- direct_messages and direct_sync_marks (user_id, peer_user_id) the same way
```

A sequence number is taken before the commit, so two writers could commit in the wrong order and a
reader could skip one. The database worker is one connection that runs one statement at a time
(`server/database.odin:974`), so this can only happen with an operator's SQL. The `deploy/sql`
helpers that change messages therefore start with `LOCK TABLE ... IN SHARE ROW EXCLUSIVE MODE`.

### 6.2 Messages

- `ClientSyncMessages{room or peer, afterChangeId, limit}` → `ServerSyncedMessages{rows with their
  changeId, hasMore}`, ascending, at most 50 rows, with the same access checks as history pages
  (membership and the From join cut).
- `RoomSummary` and `DirectConversationSummary` get `lastChangeId`, so a client asks only where it
  is behind.
- `ClientSyncMark{room or peer, changeId}` reports "my cache is flushed up to here" (D10), at most
  every 10 seconds per conversation and on connect.
- History requests get `omitSealed`. A client whose cache is complete asks for pages without the
  sealed bytes, which removes most of the 138 KB of a direct message page.

The client syncs encrypted conversations only, one page at a time, the open conversation first. The
first sync after the upgrade reads everything once: about 3.3 KB per direct message. A message
edited several times while the client was away arrives with its latest version only. The earlier
ones are fetched when the user opens the edit history, as today, and are gone once F5 has deleted
them.

**The mark can go down.** A restored backup knows less than the account's last mark. It reports its
own, lower cursor, and the server keeps what is still there until it is fetched. *Rejected:*
one mark per device. The server has no trustworthy idea of a device; `device_id` is a random
value in a file that gets copied (`docs/client-configuration.md`). That belongs to #86.

**F2 alone** gives a complete local copy, deletes and edits that arrive after being away, and
smaller pages.

## 7. Keys

### 7.1 Chain keys (F3)

The key store entry of a chain in a From join room changes from "first key" to "where I am" (D11),
key store format 6:

```
{"room_id", "epoch", "sender_user_id", "chain_id",
 "next_index": 57, "chain_key": "<chainKey_57>",
 "skipped": [{"index": 41, "message_key": "<hex>"}]}
```

Moving forward is one-way: `chainKey_57` does not give `chainKey_56`. The keys of messages that
were passed over are kept one by one.

- **Skipped keys** are bounded by the chain: at most 99 with chains of 100, at most 999 for a
  chain of an older client. A chain and its skipped keys are dropped once the client has caught up
  and the sender has a newer chain, or the chain is 48 hours old. By then a missing index is a
  message the server refused or its author deleted.
- **Several messages in flight** and **late edits** need nothing special. An edit is sealed on the
  author's current chain (`State_roomSealedEditOpen`, `client/room_chains.odin:882`), so editing an
  old message never needs an old key.
- **Key envelopes are not opened twice.** The client stores the last envelope ID per room and uses
  the existing `afterId` (`ClientFetchRoomKeysPayload`, `common/protocol.odin:1368`). Without this
  the next session would bring every deleted key back. Only a client whose cache was lost starts
  from 0 again.

**The order of steps** (D12) for a received message, and what a crash after each one costs:

| Step | A crash after it |
| --- | --- |
| 1. Verify the signature and open the message | Nothing was written. It is fetched again. |
| 2. Show it | The same |
| 3. Append it to the cache, fsync | It is in the cache. The old chain key is still stored, which does no harm. |
| 4. Advance the chain in the key store (grouped, at most every 10 s) | Done |
| 5. Report the mark to the server | Without it the server keeps the message longer |

In memory the chain moves on at once. What is *stored* never moves past a message that is not
flushed. Writing the key store costs up to 6.3 ms with 1000 contacts, which is why step 4 is
grouped.

**Shorter chains** (D13): 100 messages or 24 hours. This is only a change of the sender's limits
(`SenderChain_needsReplacement`, `common/e2ee.odin:3284`). Receivers and the database keep
accepting indexes up to 999. A new chain costs its sender one envelope: 118.8 KB and about 7.7 ms
with 100 members, 12.2 KB with 10.

**Answering key requests** (D14). A sender waits for the keys of all members before it hands out a
chain. It leaves out only members without a usable key, or whose changed key it has not accepted
(`State_roomChainsDistribute`, `client/room_chains.odin:2266`), and they may ask later. If nobody
was left out, the sender never stores its chain's first key. If somebody was, it keeps that key in
the key store for 24 hours after the chain started, to answer them. Whoever asks later than that
cannot read that chain and is included in the next one. This is a small loss compared with today,
where such a member could still get old chains weeks later. In Full history rooms nothing changes:
chains keep their first key, and forwards and requests (protocols 20 and 34) work as they do today.

*Rejected:* deleting a chain key on a timer regardless of the cache. It would lose messages.

### 7.2 Encryption key rotation (F4)

**When** (D15). Every 7 days, counted from the key's `createdAt`, and only after the client has
caught up on that server. A client that was away for three weeks first reads what was sent to its
old key, then rotates.

**Per server** (D16). The key is per profile today and published to every server. Rotating it
would have to wait for the slowest server. From F4 on, each server's key store has its own
encryption keys. Identity keys stay per profile, and contacts already pin per server.

```
"own_keys": [{"created_at", "x25519_private", "kem_seed", "retire_after": 0},
             {"created_at", "x25519_private", "kem_seed", "retire_after": 1798156800}]
```

The key in `config.json` is the "old key" of every server's first rotation. It is deleted when all
configured servers have rotated and passed the grace time, or 45 days after the first rotation.
45 days is more than the default hold time. On a server that was unreachable for longer, messages
sealed to the old key are lost to this client.

**The bundle** keeps its version 2 format: a new X25519 key and a new ML-KEM-768 key, signed
together. `createdAt` is the largest of the clock, the previous value plus 1 and the server's value
plus 1.

**Order:** write both keys to disk and fsync, publish, use the new one. If the publish fails, the
next connection repeats it.

**The old private key** (D17) opens what was sealed before contacts heard of the new one. Online
clients hear at once, others when they next connect, before they can send. 48 hours is far more
than that needs. The second condition is the important one: the client must have caught up past
the end of those 48 hours. Sesame uses the same rule for old sessions, and
PQXDH for old prekeys ([Sesame] 4.2, [PQXDH] 3.2).

**Contacts** (D18). `e2eeEvaluateBundle` (`client/e2ee_state.odin:351`) already sorts out the
cases. Only the reaction to `NewEncryptionKey` changes: the pin is replaced, "verified" stays, and
there is no notice. The key dialog shows "Encryption key renewed on …". This is safe because
"verified" is a statement about the identity key, and only that key can sign a new bundle. A
rollback and a changed identity key are treated as they are today.

With PR #272, contacts compare digests (about 70 bytes) and fetch the new bundle (about 1.4 KB)
only when they want to send. A server with 1000 accounts sees about 143 rotations a day.

**The server** (D19) refuses a bundle that is not newer than the stored one, which needs one more
condition in the upsert, and answers with the stored `createdAt`. With today's statement, an old
copy of a profile would silently put its old key back, and contacts would refuse it as a rollback
and could not write to the account any more.

**Things in flight:** room key and voice key envelopes made for the old key open during the grace
time. A current chain does not have to be handed out again, since members already have its key. In
Full history rooms the wraps stored on the server become unreadable for their recipient. A client
that lost its key store asks the members, and the server lets a new forward through because it
ignores wraps older than the recipient's key (protocol 34).

A server can hide a new bundle from a contact, who then keeps sealing to the old key. The owner
cannot read those messages, and neither can anyone else. Withholding messages was always possible.

*Rejected:* **deriving each key from the previous one** (`seed' = HKDF(seed)`, then deleting
`seed`). It has a real advantage: two copies of a profile and an old backup would always find the
current key. But one leak of any copy opens everything from then on, for ever, without the thief
ever having to connect. Question 2 asks about this choice.
*Rejected:* daily rotation. It narrows the window from 9 days to 3 and has seven times the
traffic. F6 is the better tool for direct messages.

## 8. Server retention (F5)

### 8.1 The rule

Content is deleted when it is older than **N days** and every account that may read it has reported
it as cached, or when it is older than the **hold time**, whatever happened (D22).

- N is the admin's setting: default 7, 0 keeps everything, otherwise 1 to 365.
- The hold time defaults to 30 days, 1 to 365, and is never less than N.

| Reader | What happens with the defaults |
| --- | --- |
| Connects at least weekly | Reads everything. The server's copy goes after 7 days. |
| Is away for 3 weeks | Reads everything on return. Their messages and their own room key wraps are held for them; the wraps of members who are up to date go. |
| Is away for 6 weeks | Has lost the first 2 weeks of encrypted messages. The rows show that they existed. |
| A second copy of the account | Cannot read new messages from F4 on, whatever the setting (section 9) |

*Rejected:* **deleting as soon as it is fetched.** It protects against nobody new, since after F4
the ciphertext is useless without a key that is gone. It would take messages from a backup restored
within the week, and later from a second device (#86). *Rejected:* **a flat 7 days.** Losing
messages to a holiday is not what people expect of a chat program.

### 8.2 What is deleted and what stays

| Table | Deleted (D23) | Stays (D21) |
| --- | --- | --- |
| `direct_messages`, `direct_message_edits` | `envelope` | the row |
| `chat_messages`, `chat_message_edits` in From join rooms | `sealed` | the row, with chain ID and index |
| `room_key_envelope_wraps` | a member's wrap, once it has cached the chain's messages | |
| `room_key_envelopes` | the row, once no message of the chain has content left | |
| Everything in Full history rooms | nothing | everything |

The rows have to stay. They hold the unique client message IDs and chain positions that stop
replays (`DATABASE_USED_DIRECT_EDITS_SQL` and its room twin), the newest message of each
conversation, the unread counts, the read markers' targets and the links that keep attachments
alive. An empty row costs about 100 bytes.

A chain's envelope row stays while any of its messages has content, because storing and requesting
keys both check that the server knows the chain (`server/database_room_keys.odin:40` and `:101`).

### 8.3 Statements

A new column `expired_at` marks a row whose content was deleted. It is not a tombstone. The CHECK
constraints that demand an envelope or a content (`direct_messages_content_or_envelope`,
`direct_messages_signed`, `chat_messages_content_or_sealed`, `chat_messages_sealed_fields` and the
edit tables' own) get `OR expired_at IS NOT NULL`. History pages, sync and the conversation list
say `expired` for such a row, so a client can tell it from a damaged one. The hourly sweep runs one
statement per table, in batches of 1000. For direct messages:

```sql
WITH s AS (SELECT message_retention_days AS keep,
    GREATEST(message_retention_days, message_hold_days) AS hold,
    message_retention_since AS since FROM server_settings WHERE id = 1),
due AS (SELECT d.id FROM direct_messages d, s
  WHERE s.keep > 0 AND d.envelope IS NOT NULL
  AND d.created_at < now() - make_interval(days => s.keep)
  AND s.since < now() - make_interval(days => s.keep)
  AND ((d.created_at < now() - make_interval(days => s.hold)
      AND s.since < now() - make_interval(days => s.hold))
    OR (d.change_id <= (SELECT m.change_id FROM direct_sync_marks m
          WHERE m.user_id = d.recipient_user_id AND m.peer_user_id = d.sender_user_id)
    AND d.change_id <= (SELECT m.change_id FROM direct_sync_marks m
          WHERE m.user_id = d.sender_user_id AND m.peer_user_id = d.recipient_user_id)))
  ORDER BY d.created_at LIMIT 1000)
UPDATE direct_messages d SET envelope = NULL, expired_at = now() FROM due WHERE d.id = due.id;
```

Rooms use the lowest mark of all current members. A partial index on `created_at` where the content
is not NULL keeps the sweep cheap.

**Tested** on a throwaway PostgreSQL 17 with simplified tables: 200,000 direct and 200,000 room
messages over 100 days, 40 rooms of 50 members, a quarter of them Full history, one member who
never synced. In conversations where both sides had synced, nothing with content was older than
7 days. Where someone never synced, nothing was older than 30 days. Full history rooms kept all
50,000 messages. A synced member's wraps were gone after 7 days while the absent member's stayed
for 30. A second pass found nothing, and the sweep changed no `change_id`. The statement above,
exactly as printed, gave the same result on 40,000 messages. It deleted nothing while the setting
was 6 days old, or with a setting of 0. The helper's lock of section 6.1 made a concurrent insert
wait.

A batch of 1000 took 18 to 73 ms, and 216 ms in one run on a busy machine. Filling `change_id` took
about 2 s per 200,000 rows, once. PostgreSQL ran without fsync, so real times are higher. The test
did not include edits, the changed constraints or the real schema.

### 8.4 The rest of the server

- **Who is told.** `ServerAuthSuccess.messageRetention{days, holdDays, historyId}`, and
  `ServerMessageRetention` to everyone when an admin changes it
  (`ClientAdminSetMessageRetention`, built like `ClientAdminSetVideoSettings`). The conversation
  info says "The server deletes encrypted messages after 7 days. Your copy stays on this device."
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
- **Restored databases.** `historyId` is 16 random bytes made by the migration. When it differs from
  the one in a client's cursor, the change numbers mean something else, and the client syncs that
  conversation again from 0. The cache file stays, because content is found by its signed client
  message ID and never by the server's number. A new database gets a new ID by itself. After
  restoring an older backup, change numbers are handed out a second time, so the operator has to
  run a small helper that makes a new ID; the restore instructions must say so. A cursor above the
  server's newest change is treated the same way without it.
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
| F1 to F3 | Everything |
| F4 | Only what was sealed before the first copy's next rotation. Each copy would replace the other's key. |
| F5 | The same |

From F4 on, the account's newest key belongs to one installation. The other one is refused when it
publishes (D19) and shows: "Another copy of this account renewed its encryption keys on 3 January.
New encrypted messages can't be read here. **Use this copy instead**". That button makes a new key
and swaps the roles. Unencrypted rooms keep working on both. Encrypted conversations are read-only
on the stale copy, since the other copy could not read what it sends. It must not ask other
members for room keys either: they would seal them to a key it does not have.

This is honest but strict. #86 (a key per device) is the real answer. Question 2 asks whether F4
should wait for it. "Fetched" has the same limit: a mark is per account, so one copy's report counts
for both. That is why nothing is ever deleted before N days, whoever has fetched it.

**The key backup** (PR #278) gets version 2:

- After the version 1 block follows a stream of sealed 64 KiB chunks, built like
  `common/attachment_e2ee.odin`, under
  `HKDF-SHA256(argon2id key, "haychat-key-backup-cache-v1")`. It contains the cache files as they
  are, each with its server, conversation and length. They open after an import because the
  identity key is in the same backup.
- A checkbox **Include my messages (57 MB)**, on by default (decision 2).
- The key stores in it keep `room_chains` of Full history rooms. The keys of other rooms and all
  ratchet states stay out: they would undo the deletion.
- The user guide's sentence that old messages are on the server and the restored keys open them
  has to change with F4.

**What a restored backup can read:**

| Messages | With the cache in the backup | Without |
| --- | --- | --- |
| Before the backup | All | Full history rooms, and what the server still has that was sealed to the key in the backup |
| Between the backup and the loss, before the next rotation | Those the server still has | The same |
| Between the backup and the loss, after a rotation | None: that key died with the device. Full history rooms: yes, from other members | The same |
| After the import | All. It makes a new key at once. | All |

A weekly backup therefore loses at most about a week. An old backup in the wrong hands, with its
passphrase, opens its own messages and those sealed to the key it contains, and nothing later
(as long as the thief does not take over the account).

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
Step record, 2402 bytes                        Message, 117 + ciphertext (389 for a short one)
  0     1    version = 1                         0   1   version = 1
  1     1    kemAlgorithm = 1                    1   16  sessionId
  2     16   sessionId                           17  4   step
  18    4    step                                21  4   index
  22    4    previousCount                       25  24  nonce, random
  26    8    recipient bundle's createdAt        49  4   length
             (step 0, else 0)                    53  n   padded text and tag
  34    32   X25519 public key                       64  Ed25519 signature,
  66    1184 ML-KEM-768 public key                       "haychat-dm-ratchet-message-v1"
  1250  1088 ML-KEM-768 ciphertext
  2338  64   Ed25519 signature, "haychat-dm-ratchet-step-v1"
```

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
  about 9 days ([PQXDH] 4.6). The first answer ends that. One-time prekeys would need a stock per
  account on the server, limits against someone emptying it, and refills. Not worth it at first.
- **Sending before an answer** works: all messages go on step 0. If no answer comes for 7 days and
  the other side has a newer bundle, the sender starts a new session.
- **Both start at once:** each side keeps up to 4 sessions per contact and sends on the one it last
  received on (Sesame's rule).
- **Skipped keys:** at most 1000 per session, deleted when the client has caught up.
- **The sender's own copy.** There is no wrap for the sender any more. The message goes into the
  cache *before* it is sent, and the new state is on disk before the packet leaves. A key is thus
  never used twice, even after a crash. This costs one fsync, about 5 ms, on the worker.
- **State:** about 1.5 KB per session, one small file per contact, never in a backup.
- **Two copies of a profile** would each hold half of the sessions. This is section 9's problem
  again, and the reason why the order matters (question 5). For #86 the layout already fits: one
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
| A stolen key opens recorded direct messages of | about 9 days | none already read |
| A passive thief is locked out after | the next rotation, up to 7 days | the next reply |
| Also protects | rooms and voice | nothing else |
| Bytes of a short message | 2769 | 389, plus 2402 when the direction changes |
| New state | one key per server | a session per contact that must never be lost or copied |
| New failure modes | few | lost state, reset, several sessions |
| Two copies of a profile | the second one stops | the second one stops |

**The ratchet does not make rotation needless.** Room keys, voice keys and the first message of
every session still use the bundle key. Rotation in turn covers most of what is gained, for all
kinds of messages, with little new code. **Recommendation:** build F1 to F5 first. Build F6 after
the decision on #86, so that its state is per device from the start, and put its layout in front
of the outside reviewer (#83) before it ships.

*Rejected:* the ML-KEM Braid: an erasure code and an ML-KEM split into halves, which
`core:crypto/mlkem` does not offer, to save bytes HayChat already spends. *Rejected:* a classical
Double Ratchet only. Its healing gives nothing against recordings and a later quantum computer
([DR] 8.11), so it would undo part of the post-quantum work.

## 11. Order of work

Each package is one pull request that can be reviewed and merged alone.

| Package | Contents | Protocol | Migration | What the user gets |
| --- | --- | --- | --- | --- |
| **F1** Message cache | Sections 4 and 5, fsync in `writeFileAtomically`, Settings → Storage, backup version 2 (after PR #278) | no | no | Instant history, lasting replay check |
| **F2** Sync | Section 6 | yes | yes: `change_id`, marks | Complete local copy, smaller pages |
| **F3** Chain keys | 7.1, key store format 6 | no | no | Room keys no longer pile up |
| **F4** Key rotation | 7.2, stale-copy notice, after PR #272 | yes: refusal of old bundles | no | **Forward secrecy** for direct messages, From join rooms and voice |
| **F5** Retention | Section 8, admin setting, SQL helpers | yes | yes: `expired_at`, settings | Encrypted content leaves the server |
| **F6** Ratchet | Section 10 | yes | yes: `direct_ratchet_steps` | Per-message forward secrecy in direct messages |

**Why this order.** F2 needs a place to put the messages. F3 and F4 delete keys and need a complete
cache. F4 before F5, because retention protects only against an honest server, and because after F4
the rows it deletes are useless to everyone who has caught up: retention then takes nothing from
anybody but absent members, whom the hold time covers.

**What an upgrade does to existing history.** F1 and F2: the first sync copies everything the
account can still read into the cache. F3 and F4 wait for that to finish. From then on the old rows
open only from the cache, and a user who never starts the new client loses nothing until F5's hold
time ends. **After F4, going back to an older client loses access** to everything sealed to the new
keys, and the release notes have to say it.

### Tests and proofs

| Package | Unit tests | Live proof |
| --- | --- | --- |
| F1 | Known-answer vectors for both layouts (`dev/tools/e2ee-vectors.py`); a wrong key, a changed byte, a swapped record, another server's file; a cut-off tail at every length; damage in the middle; erase and rewrite; survives restarts | Restart, history shows with the server's sealed bytes removed by SQL; an edit and a delete reach the cache |
| F2 | Marks, From join cut, an edit of an old message, the lock against skipped numbers | A client that was away gets messages, edits and deletes in order; a second client under the same account |
| F3 | After use, the key is neither in the key store nor in memory (recording allocator); out-of-order arrival; a crash simulated after every step of 7.1 loses nothing | Kill the client between showing and flushing, restart, compare all messages |
| F4 | Every bundle case with "verified"; the old key is gone from disk; a clock that goes back; publishing fails half-way | Rotate with messages and voice in flight; an old copy is refused and says so; a copied database and the new profile no longer open an old message |
| F5 | Every row of the table in 8.1; the constraints; an upgraded database with old rows; 0 keeps everything | Rows aged by SQL; an absent member; Full history untouched; the conversation list and unread counts |
| F6 | The prototype's random conversations as a test; vectors; reset; no downgrade; no key used twice after a crash | Both offline in turn, both starting at once, lost state |

The harness needs `cache-stats`, `key-rotate`, `retention-set DAYS HOLD` and `sync-status`.

**Measurements** to add to `docs/e2ee-measurements.md`: section 1's rows on Linux and Windows, the
first sync of 10,000 messages, bytes per sign-in, and the direct message page. Budgets: no fsync
on the UI thread; opening a conversation with 10,000 cached messages within 50 ms; a rotation adds
at most 5 ms to a sign-in.

**Documentation** per package: `docs/protocol.md`, `docs/user-guide.md` (what is kept where, what
a lost device means), `docs/client-configuration.md`, `docs/server-configuration.md` and
`docs/rooms-and-accounts.md` (retention), `docs/testing-harness.md`, the `AGENTS.md` files, and
the limitation in `docs/plan/e2ee-design.md` 1.3.

## 12. Risks

| Risk | Answer |
| --- | --- |
| **A bug in the cache destroys the only copy of somebody's history.** The most serious one. | F1 and F2 run while the server still has everything. F3 to F5 should not ship in the same release as F1. |
| Keys are deleted although the disk only pretended to write | The server keeps the content for at least N days, and the 48-hour grace time covers the key |
| Users expect their history on a new computer | The backup includes messages by default. The client reminds the user if there is no backup when F4 first rotates. |
| "Forward secrecy" is read as "a stolen laptop is harmless" | Section 3's table goes into the user guide in plain words |
| Someone keeps two copies running | A clear notice with one button. #86. |
| A server claims mass deletions | Hidden, erased only after 7 days |
| Hand-built cryptography | F1's and F6's layouts go into #83's scope. F6 waits for it. |

## 13. Follow-ups, not in this plan

- The cache key in the OS keychain (decision 1's second half).
- Deleting messages from the device after a time, per conversation. This is the only real
  protection against a device thief, and the cache makes it simple.
- Retention for attachments.
- Search, and reading offline.
- A key per device (#86).
- One-time prekeys, if F6 shows a need for them.

## 14. Open questions for the maintainer

1. **How long should the server keep messages for someone who has not fetched them?** Decision 5
   can be read as a flat 7 days, which loses messages during a longer holiday.
   *Recommendation:* 7 days once everyone has them, at most 30 days otherwise, both adjustable.
2. **May key rotation end the use of one account on two computers** until #86 exists? The
   alternative, keys derived from each other, keeps both copies working, but then one leaked copy
   opens everything that follows. *Recommendation:* yes, with the notice from section 9.
3. **May Full history rooms keep their longer chains** (1000 messages or 7 days)? This departs from
   decision 4. Shorter chains protect nothing there and cost about seven times the storage.
   *Recommendation:* yes.
4. **Should retention also delete sealed room messages and edits in From join rooms?** Decision 5
   names only envelopes and direct messages. *Recommendation:* yes. Without their keys nobody can
   open them.
5. **Should the ratchet (F6) wait for #86 and the outside review (#83)?** *Recommendation:* yes.
   F4 already gives direct messages forward secrecy of about 9 days.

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
  <https://signal.org/docs/specifications/sesame/>.
