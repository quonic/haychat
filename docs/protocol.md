# Transport and Protocol Versions

How a HayChat client and server talk to each other, and what changed in each protocol version.
The wire rules that code must follow are in the comments of `common/protocol.odin` and
`common/voice_wire.odin`, and `dev/lint.sh` holds the numbering and the version.

## Transport Encryption

- **Identities.** Every client and server has an Ed25519 identity key. Since protocol 50 a client
  signs in with the key of its *device*, which today is always the account's identity key
  ([below](#several-devices-per-account-protocol-50)). The client pins the
  server's key on its first connection and refuses a different one later (see "Failures that
  stop retrying" in the [user guide](user-guide.md#connection-status-and-reconnecting)).
- **Key exchange and packets.** Since protocol 38 the handshake is hybrid: X25519 and
  ML-KEM-768 (FIPS 203) together, so a recording of a session stays secret while either one
  holds, also against someone who has a quantum computer later. Both sides make fresh keys for every
  connection. The client says who it is only once it has checked the server and has a key to seal
  that with (protocol 56, [below](#the-handshake-protocol-56)). Packets are sealed with
  XChaCha20-Poly1305. Identities and signatures are Ed25519.
- **Handshake packet size.** Until a session has keys, the server reads no packet larger than
  `PRE_AUTH_PACKET_MAX_BYTES` (4096 bytes) and drops the peer with "Handshake packet too
  large". A `ClientHello` is 1302 bytes, which ENet sends as one datagram, and a `ServerHello`
  1368, which it sends as two fragments.
- **Handshake rate.** Each `ClientHello` takes a token from its network address's bucket
  (#258, no protocol change). With none left the server answers `ServerAuthFailure` "Too many
  connections from your network; try again later" and disconnects, before it decodes the hello
  or does any key exchange work. Clients retry it by themselves with their usual back-off, as
  any failure that is not about their key, name or version
  ([server-configuration.md](server-configuration.md#handshake-limit)).
- **The answer to a sign-in.** Since protocol 46 everything the server says once the session has
  keys is sealed, the answer to `ClientAuthRequest` included, and since protocol 56 it is padded
  ([below](#what-a-sign-in-shows-protocol-56)).
- **Channels.** Everything runs over ENet on one UDP port. The control channel (ENet channel 1)
  carries CBOR packets and keeps a strict sequence counter; the voice channel (ENet channel 2)
  carries binary voice datagrams with a 64-packet replay window, and each datagram's kind byte
  is bound into its authentication tag. The file channel (ENet channel 5, protocol 26) carries
  binary attachment chunks and acknowledgements, reliable and ordered, with a strict sequence
  counter like control ([below](#attachment-transfers-protocol-26)). The video channel (ENet
  channel 3, protocol 36) carries binary video fragments, camera and screen alike, as voice-style
  datagrams with a 1024-packet replay window ([below](#video-protocol-36)). Channel 4 stays
  reserved and unused.
- **What limits each channel.** ENet has a packet throttle: when acknowledgements come back
  later than in the last seconds, it silently drops a share of the unreliable packets and
  narrows the window of reliable ones. HayChat uses only the second half of it (#335). Voice and
  video datagrams always leave, on both sides, because a longer round trip is mostly somebody
  else's download or a busy computer, and because they have limits of their own that go by what
  really gets lost: voice its bitrate, at most one small datagram every 20 ms for each speaker,
  and the relay's packet limit for each sender; video the sender's pace, the relay's limits for
  each session, stream and viewer, and the layer and bitrate that follow the viewers' reports.
  Chat and files are reliable: at most 64 KB unacknowledged on a connection (ENet's window, which
  the throttle narrows, except that sending voice or video opens it again), and for a file 8
  chunks and the session's pace. A client or server that sets the other side's throttle, which
  ENet allows before the sign-in too, changes nothing for voice and video. One that announces a
  limit for its own incoming bandwidth, which HayChat never does, loses some of its own datagrams.
- **End-to-end for direct messages and encrypted rooms.** Since protocol 17 a direct message is
  end-to-end encrypted whenever both sides can: the sender's client seals it to the recipient's
  pinned key, and the server stores and forwards an envelope it cannot open
  ([below](#encrypted-direct-messages-protocol-17)). When the recipient cannot receive
  encrypted messages, sending is refused unless the user turns on **Send without encryption**
  for that conversation; such a message is signed but the server can read it, and both
  clients mark it "Unencrypted". Since protocol 19 every message in an encrypted room is
  end-to-end encrypted with its sender's chain key, which only the members the room's signed
  member list names receive ([below](#sender-chains-in-encrypted-rooms-protocol-19)); the
  server stores sealed bytes only; since protocol 20 members of a Full history encrypted room
  hand the older keys to a new member ([below](#full-history-in-encrypted-rooms-protocol-20)).
  Unencrypted rooms (every Public room, and invite rooms
  created without **Encrypt this room**) are not end-to-end encrypted: the server decrypts
  their messages and stores them unencrypted in its PostgreSQL database, so the server and its
  operator can read them; since protocol 22 each one is signed by its sender (since protocol 54 by
  the sender's device), so the server
  cannot forge one ([below](#signed-messages-protocol-22)). Voice is relayed and
  never stored or logged; since protocol 21 voice in an encrypted room is end-to-end encrypted
  too ([below](#encrypted-voice-protocol-21)), while voice in an unencrypted room is readable
  by the server as it relays it. Invite-only rooms
  (protocol 15) limit which accounts the server lets read a room; without encryption they do
  not hide it from the server. The server always sees who writes to whom and when.

No TLS certificate is involved: the pinned identity key takes its place.

### The Handshake (protocol 56)

Transport v6 (#290, `common/handshake.odin`; the reasons are in
[the design note](plan/2026-12-30-private-sign-in.md)):

| Packet | Form | Contents |
| --- | --- | --- |
| `ClientHello` | readable | `version`, an X25519 key and an ML-KEM-768 encapsulation key (1184 bytes), both made for this attempt |
| `ServerHello` | readable | `version`, `sessionID`, the server's identity key, its X25519 key for this session, the ML-KEM ciphertext (1088 bytes) and the server's signature |
| `ClientAuthRequest` | **sealed** | `sealedIdentity`, always 528 bytes: who signs in (`ClientIdentityPayload{nickname, clientDeviceKey, claims}`) and the device's signature |
| The answer: `ServerAuthSuccess`, `ServerRegistrationRequired`, `ServerDeviceListRequired`, `ServerDeviceRefused`, `ServerAuthFailure` or `ServerProtocolError` | **sealed**, padded | |
| Everything after it | **sealed** | |

What is signed and how the keys are made. Integers are little-endian, `||` joins bytes:

```
helloHash       = SHA-256("haychat transport v6 hello" || version (u32) || sessionID (16)
                          || client X25519 key (32) || client ML-KEM key (1184)
                          || server identity key (32) || server X25519 key (32)
                          || ML-KEM ciphertext (1088))
serverSignature = Ed25519(server identity key,
                          "haychat transport v6 server signature" || helloHash)
identity        = ClientIdentityPayload as CBOR
identityHash    = SHA-256("haychat transport v6 client identity" || helloHash
                          || serverSignature || identity)
clientSignature = Ed25519(device key, "haychat transport v6 client signature" || identityHash)

secret          = HKDF-Extract(SHA-256, salt = helloHash,
                               ikm = ML-KEM secret (32) || X25519 secret (32))
identityKey     = HKDF-Expand(secret, "haychat transport v6 identity key", 32)
sessionKeys     = HKDF-Expand(secret, "haychat transport v6 session keys" || identityHash, 256)

plaintext       = clientSignature (64) || length of identity (u16) || identity || zeros,
                  512 bytes
sealedIdentity  = XChaCha20-Poly1305(identityKey, nonce of zeros, no additional data, plaintext),
                  the tag last
```

The eight session keys are control, voice, file and video, one per direction, in that order,
client to server first. `dev/tools/e2ee-vectors.py` (`handshake_vectors`) computes a whole handshake
in Python, and `common/handshake_test.odin` compares both halves with it.

1. **The server** takes a token of the peer's address, reads `version` and refuses another one, then
   refuses an ML-KEM key that fails FIPS 203's modulus check ("Invalid key exchange key"). It
   encapsulates to the key, makes the session ID and its X25519 key, signs, and keeps `helloHash`,
   the signature and the secrets. It knows nothing about the peer but its address.
2. **The client** checks the version, the signature and then the server's key against its pin. Only
   then does it seal its identity: code cannot get at a `ServerHello` that is good for this without
   the check (`VerifiedServerHello`). With another key than the pinned one it stops there and has
   not said who it is.
3. **The server** opens the identity, checks the device's signature over the bytes it opened, and
   has the session keys. It gets one try for each hello: what could open a second is wiped, whatever
   came out. Then it asks its database about the account and the device.

Each side clears its ephemeral private keys and both secrets as soon as the keys are derived. A
recorded `ClientAuthRequest` opens in no other session, with this server or another, because it takes
that session's ephemeral keys. The client's signature names the server's key and both sides'
ephemeral keys, so a server cannot use a sign-in at another server, and nobody can put their own
name on somebody else's session. A change to any field on the way ends the attempt.

`ServerAuthChallenge` (wire value 16), with which the server sent a random value to sign, is retired:
the server's own fresh values, all under the signature, do the same.

**Other versions.** `ClientHello.version` keeps its name and type for ever, and the server reads it
before the rest. So a client and a server of different versions still tell each other
"Unsupported protocol version", in both directions, whatever else has changed.

### What a Sign-in Shows (protocol 56)

Until protocol 45 all of it was readable, until protocol 55 everything but the answer: the display
name, the device's and the account's key, which are the same on every server, and what the client
asked for.

**The server** picks the form from the session, never from the message type
(`RouterPeerSession_packetForm`): a session with keys gets sealed packets only, and one that had
keys and ended, or should have them and does not, gets nothing rather than a readable packet. A
session without keys can only be sent `ServerHello` and a refusal.

**Padding.** The identity has one size for everybody. What the server sends to a session that is not
signed in yet is filled with zeros to 2048 bytes before it is sealed, or to the next doubling if it is
larger (`signInAnswerPaddedSize`). So a ban, its reason, a name in use, a request that waits and a
success up to that size have the same size. Only an answer with the account's device lists, or the
reason of a declined sign-up request beyond about 1,900 bytes, is larger. The zeros follow the
packet's CBOR, which says itself where it ends, and both sides refuse a sealed packet with anything
else there. Nothing is padded after the sign-in, and neither is `ClientRegister`: its size says how
much an applicant wrote.

**Counters.** The answer is packet 0 of the server's control counter, and the client's first
sealed packet is packet 0 of the client's: both sides start at 0 when they activate the keys,
which each does once per session. The server activates them when it has checked
`ClientAuthRequest`, the client when the first sealed packet arrives. Signing up in the same
session, and being approved live in it, keep counting where they were. Until protocol 45 the
answer was outside the counters and packet 0 was the first packet after it.

**The client** takes the answer only sealed. An unencrypted `ServerAuthSuccess` or
`ServerRegistrationRequired` is a protocol error, and so is a sealed answer that does not open;
both end the attempt, which is then retried.

**Time.** From the connection on a peer has `HAYCHAT_SIGN_IN_SECONDS` (15) to sign in (#419). After
that the server refuses it with `ServerAuthFailure` "Sign-in took too long", sealed if the session
has keys, and disconnects. Another `ClientHello` does not start the time again. HayChat's client
waits 10 seconds for the answer to its hello, so it has given up by then. A session that signs up has
its [own time](#registration-protocol-25), and so has one that brings its device lists. A peer past
the server's [limits for connections that are not signed
in](server-configuration.md#connections-that-are-not-signed-in) gets no answer to its connection
request at all.

**Unencrypted refusals.** A `ServerAuthFailure` or `ServerProtocolError` can still arrive
unencrypted, because a server without keys has no other way to refuse. Nothing vouches for such a
packet: anybody who can send datagrams to the client under the server's address can make one. The
client's rule (`unsealedRefusalText` in `client/connection.odin`):

- Its text is neither shown nor believed. The client says in its own words that the sign-in was
  refused before the connection was encrypted, and retries with the usual back-off. A made-up
  "banned", "name in use" or "key does not match" is then worth no more than a dropped
  connection, which the same person could cause anyway. Before protocol 46 it stopped the client
  until the user pressed **Retry now**.
- Two sentences are read, compared as a whole and only as the first answer to `ClientHello`:
  "Unsupported protocol version" and "Too many connections from your network; try again later".
  Both sides must be able to say them without sharing keys or even a protocol version. The client
  shows them, and does not stop for them either: after the first it waits the longest back-off
  (24 to 30 seconds), since only an update helps, after the second the usual one. A made-up
  version refusal so delays a client once and no longer stops it.
- An honest refusal loses nothing by this. What the server says about an account (a ban and its
  reason, a name in use, a key that does not match, sign-ups that are busy, a database it cannot
  reach) it decides after the keys exist, so it comes sealed, is believed, and stops the client
  where retrying cannot help.
  What it still refuses unencrypted after the hello (an identity that does not open or that its
  device did not sign, a packet it cannot read) an unmodified client does not cause.
- The server logs the reason of every unencrypted refusal, once per connection: `[Main] Refused a
  sign-in on peer N before it had keys: REASON`. (The rate limit's has its own line, with
  `HAYCHAT_LOG_LEVEL=debug`.) A client that reports such a refusal while the server's log has
  none got it from somebody else.
- The client ends the attempt instead of ignoring the packet and waiting: a forged reliable
  packet has already taken the place of the real one in ENet's order, so the real answer would
  not arrive.

**What the network can still see:**

- that a client signs in to this server, when, from which address, and the sizes and times of
  all packets;
- from what follows, how the sign-in ended: a client that is signed in fetches its lists, one that
  has to sign up waits, and one that is refused is disconnected. Not why it was refused;
- in `ClientHello` the protocol version, in `ServerHello` the server's public identity key, and the
  readable refusals above. The ephemeral keys next to them are new for every attempt, so they do not
  connect one sign-in with another.

It can no longer read who signs in, whether they want to sign up or have changed their name, nor
anything of the answer: the account's ID, its roles and restrictions, the server's settings and
limits, the names of its device lists and its sign-in number, the reason of a ban, or the text of any
other refusal.

**At the first contact** a client has no pin yet and says who it is to whoever answers. Somebody who
is on the path at that moment and answers in the server's place learns the name and the key, as they
could learn everything else in that session. An [invite link](user-guide.md#invite-links) carries the
server's key, so a client that starts with one is not open to this. The client keeps the key that
`ServerHello` was signed with once it opens the server's sealed answer, whether that is the account,
the sign-up notice or a refusal. A refusal in the clear, or no answer at all, leaves no key behind:
after a restart or a changed setting the next contact is a first one again.

Somebody who can change packets, not only read them, can still stop a client until the user acts:
with a `ServerHello` signed by another key, which the client reports as a changed server key. It
does not get past the pin, and learns nothing about the client.

`dev/sign-in-proof.sh` (`./dev.sh live --sign-in`, part of CI) records the datagrams of real
sign-ins and searches them for what must not be readable.

## Protocol Versions

A client and a server must speak the same protocol version (`protocolVersion` in
`common/protocol.odin`). Otherwise they refuse each other with "Unsupported protocol version",
which the client shows as "This client and the server speak different protocol versions" and
tries again every half minute, so it connects by itself once the server is updated. Every
version below therefore needs clients and servers rebuilt together.

| Version | What it added |
| --- | --- |
| 7 | Direct messages, the user list and presence |
| 8 | `ServerAuthSuccess.isAdmin`, which tells a client to show the room management controls |
| 9 | The per-channel key schedule: four HKDF keys, the control sequence counter, and the voice replay window |
| 10 | Voice control messages (join, leave, mute and deafen state, participant lists), and the voice datagram's kind byte in its authentication tag |
| 11 | Server-side read state: read markers and unread counts (schema migration 2) |
| 12 | `ServerVoiceParticipants.recipientJoined`, so a client completes a voice join only on the acknowledgement of its own session, not on any list that names its account |
| 13 | One voice session per account: every voice join carries the profile's device ID and whether it is the automatic re-join after a reconnect; a join without a device ID is refused |
| 14 | Admin actions on accounts (role, rename with name lock, kick, ban and unban) and room types (text, voice, or both), with schema migration 3 |
| 15 | Room access modes (Public, Member invite, Admin invite) and history for new members (From join or Full), creating a room without joining it, `ClientLeaveRoom`, member adds by members of Member invite rooms, `ClientFetchRoomMembers`/`ServerRoomMembers`, `ClientAdminListRooms`/`ServerAdminRooms`, and `ServerRoomMembershipChanged.userId`, with schema migration 4 |
| 16 | Account encryption keys (end-to-end encryption, part 1): `ClientPublishEncryptionKey` (each profile's X25519 key, signed by its identity key, sent once per session), `ClientFetchUserKeys`/`ServerUserKeys` (at most 64 accounts per request; accounts without a key are listed as missing), `ServerUserKeyChanged` (an account stored a new key), and `UserSummary.identityPublicKey`/`hasEncryptionKey`, with schema migration 5 (`user_encryption_keys`). No message is encrypted yet |
| 17 | Encrypted direct messages (end-to-end encryption, part 2): `ClientSealedDirectMessage`/`ServerSealedDirectMessage` (an envelope the sender sealed for itself and the recipient, carried byte for byte), the envelope, client message ID and signature fields of `StoredDirectMessage` and `DirectConversationSummary`, and the signed plaintext fallback (`ClientDirectMessage` now needs `clientMessageId` and `signature`; unsigned messages are refused), with schema migration 6 |
| 18 | Encrypted rooms and their signed member log (end-to-end encryption, part 3a): `ClientAppendRoomLog`, `ClientFetchRoomLog`, `ServerRoomLog`, `RoomSummary.encrypted`/`logVersion`, `ClientCreateRoomPayload.encrypted` and `ClientEditRoomPayload.encrypted`, with schema migration 7 (`rooms.encrypted`, `rooms.log_version`, `room_log_entries`, `room_log_managers`). Encrypted rooms take no message and no voice yet |
| 19 | Sender chains in encrypted rooms (end-to-end encryption, part 3b): sealed room messages (`ClientChatMessagePayload`, `ServerChatMessagePayload` and `StoredChatMessage` gain `clientMessageId` and `sealed`), `ClientRoomKeyEnvelope`/`ServerRoomKeyEnvelope`, `ClientFetchRoomKeys`/`ServerRoomKeys`, `ClientRequestRoomKey`/`ServerRoomKeyRequest`, with schema migration 8 (sealed `chat_messages` columns, `room_key_envelopes`). Plaintext in an encrypted room is refused |
| 20 | Full history in encrypted rooms (end-to-end encryption, part 4): `RoomKeyForward` envelopes (`ClientRoomKeyEnvelopePayload.senderId` names the chain's sender, `RoomKeyEnvelope.forwarderId` the forwarding account), `ServerRoomKeyRequest.senderId`, and key requests relayed to every member of a Full history room, with schema migration 9 (`room_key_envelopes.forwarder_user_id`) |
| 21 | Encrypted voice in encrypted rooms (end-to-end encryption, part 5): voice joins of encrypted rooms are accepted, `ClientVoiceKey`/`ServerVoiceKey` (a participant's `VoiceKey` envelope, kind 4), `ClientRequestVoiceKey`/`ServerVoiceKeyRequest`, and sealed voice payloads in the frames of encrypted rooms. No schema migration: voice keys are never stored |
| 22 | Signed room messages (#90): `ClientChatMessagePayload`, `ServerChatMessagePayload` and `StoredChatMessage` gain `signature`, and every plaintext room message carries a random `clientMessageId` and its sender's signature (`signPlaintextRoomMessage`); the server refuses unsigned plaintext ("Invalid room message signature") and a reused client message ID, and clients show no room or direct message without its sender's valid signature (#82). Schema migration 10 deletes every unsigned message ([below](#signed-messages-protocol-22)) |
| 23 | Roles and server permissions (#95, [below](#roles-and-server-permissions-protocol-23)): `ServerPermission`/`ServerPermissions`, `RoleSummary`, `UserSummary.roleIds`, `permissions` in `ServerAuthSuccess` and `ServerAccountUpdated`, `ClientAdminListRoles`/`ServerRoleList`, `ClientAdminSaveRole`, `ClientAdminDeleteRole`, `ClientAdminSetUserRoles`, `ServerRoleUpdated`, `ServerRoleDeleted`, the `SaveRole`, `DeleteRole` and `SetUserRoles` admin actions with `ServerAdminActionResult.roleId`, with schema migration 11. Room management and member management check the permissions instead of the admin role. The never-sent role placeholders `ClientGetRoles` … `ServerRemovedRole` are retired |
| 24 | Room permissions and role rooms (#96, [below](#room-permissions-and-role-rooms-protocol-24)): `RoomPermission`/`RoomPermissions`, `RoomSummary.myPermissions`, `RoomAccess.Role` (4) with `accessRoleIds` on `ClientCreateRoom` and `ClientEditRoom`, `ClientAdminSetRoomPermissions`, `ClientAdminFetchRoomPermissions`/`ServerAdminRoomPermissions`, with schema migration 12. Posts, voice, member changes and edits check room permissions; role changes add and remove Role room members |
| 25 | Registration (#43 G1, [below](#registration-protocol-25)): the handshake answer `ServerRegistrationRequired` (plaintext until protocol 46), `ClientAuthRequestPayload.registering`, encrypted `ClientRegister{inviteCode, reason}` and `ServerRegisterResponse{status, message, auth}` (wire values 14 and 15 kept), the registration mode, invite codes, sign-up requests, restricted accounts (`UserSummary.isRestricted`, `registrationMode` and `isRestricted` in `ServerAuthSuccess`, `isRestricted` in `ServerAccountUpdated`), with schema migration 13. Restricted accounts see and message only accounts they share a room with |
| 26 | Attachment transfers (attachments F1, [below](#attachment-transfers-protocol-26)): the transport key schedule `"haychat transport v3"` (six keys, adding the file channel's pair), ENet channel 5 on both sides (six channels), `ClientAttachmentUploadBegin` … `ServerAttachmentRefused` (wire values 203 to 211) and the binary chunks of `common/attachment_wire.odin`, with schema migration 14 (`attachments`). The never-sent `ClientUploadFile` … `ServerDeleteFileResponse` (123 to 128) are retired. Files are not on messages yet: only a blob's owner may download it |
| 27 | Attachments on messages (attachments F2, [below](#attachments-on-messages-protocol-27)): `AttachmentRef` on every room and direct message payload (`attachments`) and `DirectConversationSummary.lastAttachments`, the v2 plaintext signatures (`"haychat-room-plain-v2"`, `"haychat-dm-plain-v2"`) for messages with files, the sealed plaintext's `"attachments"` key and the encrypted file format (`common/attachment_e2ee.odin`), `RoomPermission.AttachFiles` (4), `ServerAuthSuccess.attachments` (`AttachmentLimits`), the refusals "Invalid message attachments", "An attachment cannot be sent with this message" and "You cannot attach files in this room", with schema migration 15 (`attachment_count` on both message tables, the `attachments.position`/`name`/`media_type` columns, and Attach files added to every room's Everyone grant). The message inserts bind the listed blobs, and whoever may read a message may download its files |
| 28 | Attachment moderation (attachments F3, [below](#attachment-moderation-protocol-28)): `ClientAdminAttachmentUsage`, `ServerAdminAttachmentUsage`, `ClientAdminRemoveAttachment` and `ServerAttachmentRemoved` (wire values 212 to 215), `AdminAction.RemoveAttachment` (11) and `ServerAdminActionResult.blobId`. Admins see storage use per account and remove any file; the message stays and lists it as removed, and a reader's download of it is refused with "Attachment removed by an admin". No schema migration |
| 29 | Attachment removal log (#138, [below](#attachment-removal-log-protocol-29)): `ClientAdminListAttachmentRemovals{beforeId}` and `ServerAdminAttachmentRemovals{beforeId, entries, hasMore}` (wire values 216 and 217, `AttachmentRemovalEntry`), and `chatMessageId`/`directMessageId` in `ServerAttachmentRemoved`, with schema migration 16 (`attachment_removals`). Every removal, by an admin or `deploy/sql/remove-attachment.sql`, keeps a row with its reason that admins list in the client |
| 30 | Editing and deleting messages (#76, [below](#editing-and-deleting-messages-protocol-30)): `ClientEditRoomMessage` … `ServerMessageEdits` (wire values 218 to 227), `MessageEdit`, `MessageDeletion` and `MessageEditsKind`, `editCount`/`lastEdit`/`deleted`/`deletion` on `StoredChatMessage` and `StoredDirectMessage` and `lastEditCount`/`lastEdit`/`lastDeleted`/`lastDeletion` on `DirectConversationSummary`, and the signatures `"haychat-room-edit-v1"`, `"haychat-dm-edit-v1"`, `"haychat-room-delete-v1"` and `"haychat-dm-delete-v1"`, with schema migration 17 (edit and tombstone columns on both message tables, `chat_message_edits`, `direct_message_edits`). Authors edit and delete their messages, admins delete any room message, and a deleted message leaves a tombstone with its ID |
| 31 | Room changes for room managers (#73, [below](#room-changes-for-room-managers-protocol-31)): `ServerAdminRoomChanged{roomId, change}` (wire value 228) and `AdminRoomChange` (Created 0, Edited 1, Deleted 2, Members 3, Permissions 4). Holders of ManageRooms or ManageRoomMembers hear of every change to every room, so their list of every room and an open Permissions page follow other managers' changes. No schema migration |
| 32 | Bans leave encrypted rooms (#72, [below](#bans-and-encrypted-rooms-protocol-32)): a ban removes the account from every encrypted room it is a member of with the server's unsigned Remove, in the ban's transaction, and `ServerAdminActionResult.failedRoomIds` names the encrypted rooms whose member log the ban could not change. No new message type and no schema migration |
| 33 | Bans and log managers (#195, [below](#bans-and-log-managers-protocol-33)): the member log accepts the server's unsigned `RemoveManager` of an account that is no longer a member, which `LastManager` never refuses, and a ban writes it into every encrypted room whose log names the account as a manager, also the last one (the room is left with no manager). Only the log's validation rules change: no entry layout, label, message type or schema migration |
| 34 | Rejecting a key envelope that does not open (#78, [below](#rejecting-a-key-envelope-protocol-34)): `ClientRejectRoomKeyEnvelope{envelopeId}` (wire value 229) and the refusal "Too many room key rejections". A client keeps another member's chain key only after a message of the chain opens with it, and rejects a copy that does not; the server then stores the next forward. A wrap stored before the recipient's current encryption key no longer counts as held. No schema migration and no envelope layout change |
| 35 | Repairing a damaged member log (#196, [below](#repairing-a-damaged-member-log-protocol-35)): `ClientAdminRoomLogStatus{roomId}`, `ServerAdminRoomLogStatus{roomId, rooms, checkedRooms, damagedRooms}` and `ClientAdminTruncateRoomLog{roomId, toVersion}` (wire values 230 to 232), `RoomLogStatus` (with a `RoomLogError` as a number), `AdminAction.TruncateRoomLog` (12) and `ServerAdminActionResult.roomId`. Admins see which encrypted rooms' logs do not replay and why, and truncate one to the last version that does; clients fail a room whose head goes below the version they verified. No schema migration |
| 36 | Video wire (#89 V-A, [below](#video-protocol-36)): the transport key schedule `"haychat transport v4"` (eight keys, adding the video channel's pair), ENet channel 3 video datagrams (kind `0x02`) and fragments (`common/video_wire.odin`), the video frame seal (`common/video_e2ee.odin`), `ClientVideoStart` … `ServerVideoSettings` (wire values 233 to 244; reserved in V-A, live since V-B #205 with no wire change: the server relays channel 3 and handles every video control message, and schema migration 20 stores the admin's video settings), `RoomPermission.ShareCamera` (5) and `ShareScreen` (6) in the default everyone grant (schema migration 19 adds both to every room), `AdminAction.SetVideoSettings` (13) and `ServerAuthSuccess.video` (the stored video settings since migration 20) |
| 37 | The server's video load for admins (#237, in [Video](#video-protocol-36)): `ClientAdminVideoLoad` and `ServerAdminVideoLoad{load}` (wire values 245 and 246) with `VideoLoad` |
| 38 | Hybrid post-quantum transport handshake (#245, [above](#transport-encryption)): `ClientHello.clientKemPublicKey` (ML-KEM-768) and `ServerHello.serverKemCiphertext`, both also in `ServerHelloProof` and `ClientAuthProof`, and the key schedule `"haychat transport v5"` (the ML-KEM secret and the X25519 secret as its input; the same eight keys in the same order). The server refuses a malformed ML-KEM key and any handshake packet over 4096 bytes. No new message type and no schema migration |
| 39 | Encryption key bundle version 2 (#246, post-quantum plan Q2, [below](#encryption-key-bundle-version-2-protocol-39)): `ClientPublishEncryptionKey` and `UserKeyBundle` carry `kemAlgorithm` (1, ML-KEM-768) and `kemPublicKey` (1184 bytes) beside the X25519 key, under one signature (domain `"haychat-e2ee-encryption-key-v2"`); the server refuses a bundle without an ML-KEM key ("Invalid encryption key") and serves only version 2 bundles (a version 1 row reads as no key), with schema migration 21 (`user_encryption_keys.kem_algorithm`, `kem_public_key`). Nothing was sealed with ML-KEM until protocol 40. Version 38 is the hybrid transport (Q1) |
| 40 | Sealed envelope version 2 (#247, post-quantum plan Q3, [below](#sealed-envelope-version-2-protocol-40)): every new direct message, sealed edit, SenderKey distribution, `RoomKeyForward` and voice key is a version 2 envelope, a signed core plus one hybrid ML-KEM-768 + X25519 wrap (1144 bytes) per recipient whose pin has an ML-KEM key; members without one get no wrap. The server refuses version 1 uploads, checks each wrap against the core's signed directory without any key, and delivers room key and voice key envelopes split: `RoomKeyEnvelope.wrap` and `ServerVoiceKeyPayload.wrap` carry the recipient's own wrap beside the core. Schema migration 22 (`room_key_envelope_wraps`, direct message envelopes up to 16 KiB, room key cores up to 12 KiB). No new message type. Stored version 1 envelopes keep opening |
| 41 | Video limits and layers (#231, #233, in [Video](#video-protocol-36)): `ServerAuthSuccess.videoSession` (`VideoSessionLimits{maxPacketsPerSecond, maxKbps}`, the relay's per-session caps) and `VideoStreamInfo.temporalLayers` in `ServerVideoStreams`. No new message type and no schema migration |
| 42 | Why a file was removed (#153, #167, [below](#why-a-file-was-removed-protocol-42)): `AttachmentRemovalKind` in `AttachmentRef.removalKind`, `ServerAttachmentRemoved.kind` and `ServerAttachmentRefused` (`removed`, `removalKind`), with schema migration 24 (`attachments.removal_kind`). The refusal of a message names it (#137, [below](#refused-messages-protocol-42)): `ServerProtocolError.clientMessageId`. No new message type |
| 43 | Key digests and outdated accounts (#259, #260, [below](#key-digests-and-outdated-accounts-protocol-43)): `ClientFetchUserKeyDigests{userIds}` and `ServerUserKeyDigests{digests, missingUserIds, outdatedUserIds}` (wire values 247 and 248), so a sign-in no longer downloads every pinned bundle; `ServerUserKeys.outdatedUserIds`, the accounts with only a version 1 bundle (in `missingUserIds` before); and `UserSummary.encryptionKey` (`EncryptionKeyStatus`: None 0, Outdated 1, Current 2) in place of `hasEncryptionKey`. No schema migration |
| 44 | Lost video fragments asked for again (#223) and the relay's drops told to the sender (#232, both in [Video](#video-protocol-36)): the channel 3 datagram kind `VIDEO_DATAGRAM_KIND_NACK` (`0x03`, client to server) carrying a `VideoNack`, the fragment flag `RESENT` (16), `fragmentsReceived` and `fragmentsLost` in `ClientVideoReceiverReport`, and `ServerVideoDrops` (wire value 249) with `VideoDropReason`. No schema migration |
| 45 | Deleting other people's room messages as a permission (#154): `ServerPermission.ManageMessages` (9, [assignable](#roles-and-server-permissions-protocol-23)) and `RoomPermission.ManageMessages` (7, [for roles only](#room-permissions-and-role-rooms-protocol-24)); a [moderation delete](#editing-and-deleting-messages-protocol-30) is an admin's or a holder's. No new message type and no schema migration |
| 46 | The answer to a sign-in is sealed (#290 step 1, [above](#what-a-sign-in-shows-protocol-56)): `ServerAuthSuccess`, `ServerRegistrationRequired`, `ServerAuthFailure` and `ServerProtocolError` are sent sealed as soon as the session has keys, so the answer is packet 0 of the server's control counter, and clients neither accept an unencrypted answer nor believe an unencrypted refusal; "Unsupported protocol version" no longer stops a client, which tries again every half minute. No payload, message type or schema migration changed. A version refusal still comes before any keys and is readable in both directions |
| 47 | Role hierarchy (#113, [below](#role-hierarchy-and-moderation-log-protocol-47)): `RoleSummary.position` is the role's rank, `ServerPermission` ManageRoles 4, KickMembers 6, BanMembers 7 and RenameMembers 8 can be given to roles, `ClientAdminMoveRole` (`AdminAction.MoveRole` 14; `ClientAdminSaveRole` lost `position`), `ClientAdminListModerationLog`/`ServerAdminModerationLog` and `ClientAdminListBans`/`ServerAdminBans` (wire values 250 to 254), with schema migration 25 |
| 48 | Reporting a message to those who moderate, with the sender's signature as proof (#267, [below](#message-reports-protocol-48)): `ClientReportMessage`, `ServerMessageReportResult`, `ClientListMessageReports`, `ServerMessageReports`, `ClientCloseMessageReport` and `ServerMessageReportChanged` (wire values 255 to 260), with schema migration 26 (`message_reports`, `message_report_files`) |
| 49 | Named encryption keys (#85, forward secrecy package F0, [below](#named-keys-and-envelope-version-3-protocol-49)): every new envelope is version 3, whose wraps name the encryption key they were made for, whose signed core holds a hash tree root over the wraps instead of a directory, and a commitment to the message key; every new sealed room message is version 2, with the same commitment. The server refuses an envelope with a wrap for an outdated key with `ServerSealRefused{clientMessageId, roomId, epoch, chainId, userIds}` (wire value 261), and the client seals again. `RoomKeyEnvelope` and `ServerVoiceKeyPayload` gain `wrapPosition` and `wrapPath`. Changing an encryption key is limited per account. Schema migration 27. Stored version 1 and 2 envelopes and version 1 room messages keep opening |
| 50 | Several devices per account, the server's part (#86, [below](#several-devices-per-account-protocol-50)): `ClientHello.clientDeviceKey` in place of `clientIdentityPublicKey`, `ClientAuthRequest.claims` (`ClientSignInClaims{accountKey, registering, renameAccount}`) under the signature, `ServerAuthSuccess.device` (`SignInDevice{listNames, number, confirmed}`); key bundle version 3, signed by a device for one server (`ClientPublishEncryptionKey.deviceLists`, `UserKeyBundle.bundleVersion`, `deviceTag` and `deviceLists`, `ServerUserKeys.deviceLists`); the digest of a whole account (`UserKeyDigest` lost `createdAt`); and `ClientConfirmSignIn`, `ServerDeviceListRequired`, `ServerDeviceRefused`, `ClientStoreDeviceLists`, `ClientFetchDeviceLists`, `ServerDeviceLists`, `ServerUserDevicesChanged` (wire values 262 to 268), with schema migration 28. A server refuses every device list and every second device until the last part of #86 is there |
| 51 | The moderation log of one person and every ban (#303, [below](#role-hierarchy-and-moderation-log-protocol-47)): `filter` (`ModerationLogFilter{targetUserId, actorUserId}`) in `ClientAdminListModerationLog` and `ServerAdminModerationLog`, `ModerationAction.InviteRoles` 14 for the roles an invite code gave, and `beforeId` in `ClientAdminListBans` and `ServerAdminBans`, which now come in pages by account ID; no new message, with schema migration 29 (an index) |
| 52 | The size of a picture in the message (#142, [below](#a-pictures-size-protocol-52)): `AttachmentRef` gains `width` and `height`, signed under the labels `"haychat-room-plain-v3"` and `"haychat-dm-plain-v3"` when a file has a size, and the entries of the sealed `"attachments"` array the optional keys `"width"` and `"height"`. No new message types. Schema migration 30. Stored messages keep their v1 and v2 signatures |
| 53 | [Message sync](#message-sync-protocol-53) (#85): `ClientSyncMessages`, `ServerSyncedMessages`, `ClientFetchChangedDirects`, `ServerChangedDirects` and `ClientSyncMarks` (269 to 273); `change` on live messages, edits and deletes, `RoomSummary.lastChangeId`, `ServerAuthSuccess.historyId`, `ServerRoomKeys.upTo`, `omitSealed` on the history requests and `sealedOmitted` on their rows (schema migration 31) |
| 54 | [Messages from several devices](#messages-from-several-devices-protocol-54) (#86): `signer` (`MessageSigner`: the signing device's tag and the device lists it knew) beside every signature of a message, an edit, an author's delete and a report, which are now made by the device; `leftOutKeys` on `ClientSealedDirectMessage` and `ClientEditDirectMessage`; `ownWrap` wherever an encrypted direct message or its edit goes to a client, which gets the core and its own wrap; `ClientHeldKeys` (274). `ServerSealRefused` also comes when a device has no wrap (schema migration 34) |
| 55 | [Rooms and voice with several devices](#rooms-and-voice-with-several-devices-protocol-55) (#86): member log entries of format 2, which a device signs, and the server's `SetDevices`; `lists` in `ServerRoomLog`; `logHash`, `deviceKey`, `signer` and `leafHashes` in `ClientRoomKeyEnvelope`, `logHash`, `signer` and `leafHashes` in `ClientVoiceKey`, the first three or two of them in what the server passes on; `ServerRoomKeyRequest.deviceKey`; `ClientEnvelopeWraps` (275) for large key envelopes; up to 500 wraps (schema migration 35). Stored entries and envelopes stay as they are |
| 56 | [A sign-in that names nobody](#the-handshake-protocol-56) (#290 step 2, transport v6): `ClientAuthRequest` is only `sealedIdentity`, 528 bytes, with `ClientIdentityPayload{nickname, clientDeviceKey, claims}` and the device's signature inside; `ClientHello` lost `nickname` and `clientDeviceKey`; `ServerAuthChallenge` (16) is retired; new labels and layouts for both signatures and all keys; answers to a sign-in are padded to 2048 bytes or a doubling of it. No schema migration |
| 57 | An account can have several devices (#86, [below](#several-devices-per-account-protocol-50)): the server takes device lists and second devices, and `ServerAccountDevices` (276) tells an account's own devices which of them are online and when each was last here. `ClientJoinVoice` lost `deviceId`: a re-join is of the same device when its session signed in with the same key. No schema migration |
| 58 | Stopping someone's video (#230, [below](#stopping-someones-video-protocol-58)): `ClientAdminStopVideo{userId, reason}` (277) ends the camera and screen share of an account and keeps it from sharing for ten minutes, by the rules of a kick; `AdminAction.StopVideo` 15 and `ModerationAction.StopVideo` 15. No schema migration |
| 59 | [Messages between an account's own computers](#messages-between-an-accounts-own-computers-protocol-59) (#86): `ClientOwnDeviceMessage`, `ServerOwnDeviceMessageResult`, `ClientFetchOwnDeviceMessages`, `ServerOwnDeviceMessages` and `ClientConfirmOwnDeviceMessages` (278 to 282), and the envelope kind `OwnDevice` (5) in version 3. An account with one computer never sends or gets any of them. Schema migration 38 |
| 60 | [A computer that was lost](#a-computer-that-was-lost-protocol-60) (#86): the user's signed word that a removed computer was lost or stolen goes to the account's other computers (item kind 7), and `ClientRemoveAddedByLost` (283) and `ServerRemoveAddedByLostResult` (284) let a member who is not a manager take somebody out of an encrypted room whom that computer had let in. No schema migration |
| 61 | [The sound of a shared screen](#the-sound-of-a-shared-screen-protocol-61) (#226): `VideoStreamKind.ScreenSound` (2) and `VideoCodec.Opus` (2), and `screenSoundEnabled` and `screenSoundMaxKbps` in `VideoSettings`, with schema migration 39 (the same two in `server_settings`). No new message. HayChat clients change these settings and can send and play such sound, but nothing in the interface asks for it yet |
| 62 | [A new account in the place of an old one](#a-new-account-in-the-place-of-an-old-one-protocol-62) (#467): `ClientAdminListNewAccounts` (285) and `ServerAdminNewAccounts` (286) say when the newest accounts were made, `ClientAdminReplaceAccount` (287) asks what would change or does it, and `ServerAdminReplacedAccount` (288) answers; `AdminAction.ReplaceAccount` 16 and `ModerationAction.ReplaceAccount` 16, and `newUserId`, `newUserName` and `roomsAdded` in `ModerationLogEntry`. Schema migration 40 |

**Retired message types.** `MessageType` numbers its members itself, so a member that is not
needed keeps its place and its wire value. About 90 of the early members (`ClientChangeNickname`,
`ClientRequestCreateRoom`, the forum messages, `ClientKickUser`, `ClientStoreFile`,
`ServerError`, …) were never sent or lost their handler (#31, #33). `messageTypeIsRetired` in
`common/protocol.odin` lists them, and the comment on each group names the messages that do the
job today. The server answers any of them with "Unsupported message type" (a session that is
still registering ends), and a client treats one as an unexpected message. Tests keep every
other member pinned.

Wire values 10 and 11 (`Ping`, `Pong`, #106): nothing answers a `Ping`. ENet keeps the
connection alive and measures round-trip time (`peer.roundTripTime`) on both sides, so that is
the latency source. The server accepts a sealed `Ping` with any payload from a registering or
an authenticated session as a keepalive and sends nothing back (an authenticated session's
`Ping` was answered with "Unsupported message type" before; no client sends one). `Pong` is a
retired placeholder, never sent: the server answers it with "Unsupported message type", and a
registering session's ends the session. Neither payload nor enum changed, so the protocol
version stayed 31.

The behaviour behind these versions is described in [rooms-and-accounts.md](rooms-and-accounts.md)
(rooms, admins, direct messages, read state) and the [user guide](user-guide.md#voice) (voice).

## Attachments

Files on room and direct messages, in three protocol versions (design and history in
`docs/plan/2026-11-19-file-attachments.md`): transfers (26), files on messages (27) and
moderation (28). The user-facing behaviour is in
[rooms-and-accounts.md](rooms-and-accounts.md#attachments) and the
[user guide](user-guide.md#files), the server variables in
[server-configuration.md](server-configuration.md#attachments).

### Attachment transfers (protocol 26)

The first part of attachments (`docs/plan/2026-11-19-file-attachments.md`, F1): a client uploads
a file and gets a blob ID. Protocol 27 (below) attaches blobs to messages and lets the
conversation's readers download them.

- **Control** (CBOR, encrypted, channel 1). `ClientAttachmentUploadBegin{requestId, roomId |
  recipientUserId, size, encrypted}` asks to upload `size` bytes to a room or a direct
  conversation. One database statement checks membership and SendMessages (or, for a direct
  message, a recipient the sender may message), the size, the account's quota and hourly upload
  limit and the server's capacity, and reserves the size; the storage worker then checks the
  free-disk reserve. The answer is `ServerAttachmentUploadReady{requestId, blobId, received,
  chunkBytes, windowChunks}`: a new random 16-byte blob ID. `ClientAttachmentUploadResume{blobId}`
  asks to continue an upload (answered by Ready with the bytes the server holds),
  `ClientAttachmentUploadFinish{blobId, sha256}` ends one (the server compares size and hash and
  answers `ServerAttachmentUploadDone{blobId, size, sha256}`), `ClientAttachmentDownload{blobId,
  offset}` is answered by `ServerAttachmentDownloadBegin{blobId, size, offset}`, and
  `ClientAttachmentCancel{blobId}` stops an upload (for good: it becomes a tombstone) or a
  download, with no answer. The server opens a download only once it has checked the request, so
  a cancel that arrives before then stops nothing: a client that no longer wants the file
  cancels when `ServerAttachmentDownloadBegin` comes. Every refusal is
  `ServerAttachmentRefused{requestId, blobId, message, removed, removalKind}` (the sentences are
  under [Attachment lifecycle](#attachment-lifecycle); `removed` and `removalKind`, protocol 42,
  are set when a download is refused or ended because the file was removed).
  `ServerAttachmentDownloadBegin` carries no hash: the downloading client checks the one in the
  signed or sealed message. Since protocol 27 an upload to a room needs AttachFiles too ("You
  cannot attach files in this room"), and a download is allowed to whoever may read the message
  the blob is bound to (below), or to its owner before then.
- **Chunks** (binary, channel 5). `kind u8 ‖ blobId 16 ‖ offset u64 LE ‖ data`, kinds
  UploadChunk 1, UploadAck 2, DownloadChunk 3, DownloadAck 4; a chunk carries 1 to 65536 bytes
  and an ack none. Each is sealed as `kind ‖ sequence u64 LE ‖ ciphertext ‖ tag` with the
  session's file key for its direction, the nonce derived from the sequence, and the transport
  AAD for channel 5 followed by the kind byte. A packet that does not open, or arrives out of
  sequence, ends the session.
- **Flow control.** At most 8 unacknowledged chunks per transfer (the server acknowledges an
  upload chunk only once it is on disk; the client acknowledges each download chunk), at most 2
  uploads and 4 downloads per session, and a per-session pace for both directions together
  (`HAYCHAT_ATTACHMENT_SESSION_BYTES_PER_SECOND`), so chat packets never wait behind a file. A
  chunk outside the window or out of order ends that transfer. A session's transfers end with
  it, and its upload's part file stays: the owner may resume it from another session (see
  [Attachment lifecycle](#attachment-lifecycle) for what the client does).

### Attachments on messages (protocol 27)

The second part of attachments (`docs/plan/2026-11-19-file-attachments.md`, F2: D10-D16, D18,
D20). A message lists up to four uploaded blobs; the text may then be empty.

- **References.** `AttachmentRef{blobId, size, sha256, name, mediaType, removed}` (since protocol
  42 with `removalKind`, since [protocol 52](#a-pictures-size-protocol-52) with `width` and
  `height`) in
  `ClientChatMessage`, `ServerChatMessage`, `StoredChatMessage` (history), `ClientDirectMessage`,
  `ClientSealedDirectMessage`, `ServerDirectMessage`, `ServerSealedDirectMessage`,
  `StoredDirectMessage` and `DirectConversationSummary.lastAttachments`, in the message's order.
  A plaintext message (an unencrypted room, or the direct message fallback) fills every field
  but `removed`: `size` and `sha256` are the stored file's, `name` is 1..255 bytes of UTF-8 with
  no control character, `/` or `\` (and not `.` or `..`), `mediaType` 1..100 bytes of ASCII
  `type/subtype`, a label only. A sealed message (encrypted room or direct message) fills only
  `blobId` and `size` (the stored ciphertext's); the rest is inside the seal. `removed` is the
  server's (an admin removed the file, F3) and is never signed. The router refuses a list that
  does not have this shape ("Invalid message attachments").
- **Binding.** The statement that stores the message binds the blobs it lists, or stores
  nothing: each must be the sender's, finished and bound to no message, uploaded to this room
  (or to a direct conversation with this recipient), encrypted exactly when the message is
  sealed, and have the size and (plaintext) hash the message names; no blob twice. A refusal is
  "An attachment cannot be sent with this message"; in a room without AttachFiles it is "You
  cannot attach files in this room". Echoes and history carry the bound list.
- **Signatures (D14).** A plaintext message without files keeps the v1 bytes (below, protocol
  22 and 17), so stored history still verifies. One with files is signed under
  `"haychat-room-plain-v2"` (or `"haychat-dm-plain-v2"`) over the v1 fields prefix followed by
  `contentLength u32 LE ‖ content ‖ count u8 ‖` for each file `blobId (16) ‖ sha256 (32) ‖
  size u64 LE ‖ nameLength u16 LE ‖ name ‖ typeLength u16 LE ‖ type`. The verifier picks the
  label from the count, so adding, dropping, reordering or changing a file fails the signature
  either way and the message is not shown. A message that states a picture's size has the
  [v3 label](#a-pictures-size-protocol-52).
- **Sealed messages (D12, D15).** The sealed plaintext map gains an optional `"attachments"`
  array of 1..4 maps `{"blobId": bytes(16), "key": bytes(32), "sha256": bytes(32), "size": uint,
  "name": text, "type": text}` (`size` is the file's own size, `sha256` the stored blob's).
  `content` may be empty only with it. A client compares the outer list with the inner one
  (same blob IDs in the same order, each outer size the sealed layout of the inner size) and
  otherwise shows the files as unavailable ("This message's attachments were changed on the
  server").
- **Encrypted files** (`common/attachment_e2ee.odin`): the stored blob is `version u8 (1) ‖
  chunkBytes u32 LE (65536) ‖ chunk_0 ‖ … ‖ chunk_{n-1}`, the file zero-padded to its Padmé
  length and sealed in 64 KiB chunks with XChaCha20-Poly1305 under a fresh 32-byte file key,
  nonce `index u64 LE ‖ 16 zero bytes`, AAD `"haychat-attachment-v1" ‖ version ‖ chunkBytes u32
  LE ‖ index u64 LE ‖ last u8`. Each chunk is sealed exactly once. A downloading client opens
  chunk by chunk, writes only authenticated bytes, checks that the padding is zero and the
  whole blob's SHA-256 is the sealed one, and otherwise deletes what it wrote ("This attachment
  was changed on the server"). The same hash check applies to plaintext files.
- **Downloads (D10).** `ClientAttachmentDownload` is allowed for a blob bound to a room message
  when the requester is a member of the room and may read the message (a From join member only
  messages created after it joined, as for history), for a blob of a direct message when the
  requester is its sender or recipient (also a restricted account whose shared rooms are gone),
  and for the owner's own blob before it is bound. Admins get no bypass; a removed blob is never
  downloadable.
- **Limits (D18).** `ServerAuthSuccess.attachments` is `AttachmentLimits{enabled, maxBytes,
  quotaBytes, usedBytes}`: whether uploads are on, the largest stored blob, the account quota
  (0 = none) and the account's stored bytes. Clients refuse a file early with them; the server
  checks every limit again at begin.

### A picture's size (protocol 52)

A message states how large its pictures are shown, so that a client can keep the space free before
a picture arrives (#142, `docs/plan/2026-12-24-image-previews.md`, section 7).

- **Which size.** The width and height in pixels as the picture is shown, after the turn that its
  file asks for (EXIF orientation), of the file as it is sent. The sender's client reads them from
  the file's header. Both are 1 to 65,535, or both are 0: no picture, or not known, as in every
  message from before protocol 52.
- **Plaintext messages.** `AttachmentRef.width` and `height`, signed. A message in which any file
  has a size is signed under `"haychat-room-plain-v3"` (or `"haychat-dm-plain-v3"`): the bytes of
  v2 with `width u16 LE ‖ height u16 LE` after each file's type, 0 and 0 for a file without one.
  When all are 0 and 0 the message is signed as v2, and without files as v1. So the content alone
  decides the label, older signatures still verify, and a size that the server adds, changes or
  drops fails the signature.
- **Sealed messages.** Two optional keys after `"type"` in an entry of the sealed `"attachments"`
  array, `"width": uint, "height": uint`, left out when both are 0. The outer reference must have
  0 and 0, so the server does not learn the size. A size out of range is read as 0 and 0 and does
  not make the files unavailable. A side that is no unsigned integer is malformed, like a wrong
  type in any other key: the message cannot be opened.
- **The server** refuses any other pair, and a size outside a sealed message ("Invalid message
  attachments"). It stores the size with the file's name (`attachments`, and the copy a
  [report](#message-reports-protocol-48) keeps in `message_report_files`, migration 30) and keeps
  it when the file is removed: without it the message would no longer verify.
- **It is a claim.** Only the sender vouches for it, so a client uses it for the space in the chat
  and to leave out a picture that says it is too large. What it decodes goes by the file's own
  header.

### Attachment moderation (protocol 28)

The third part of attachments (`docs/plan/2026-11-19-file-attachments.md`, F3: D22). Admins
only, like kick and ban: there is no assignable permission, and the server checks the admin
role in the statement that reads or changes, so a holder of every other permission is refused
("Admin permission required").

- **Removal.** `ClientAdminRemoveAttachment{blobId, reason}` makes a Ready or Bound blob a
  Removed tombstone and deletes its file. The row keeps every field a plaintext message's v2
  signature covers (size, hash, name, media type, position) and its message link, so the
  message still verifies and lists the file with `removed` set. An unknown, uploading or already
  removed blob is "Attachment not found". `reason` is optional: at most 500 bytes of UTF-8
  without control characters (otherwise "The reason must be at most 500 bytes, without control
  characters"). The server logs it with the blob, the admin and the owner and (protocol 29)
  keeps it in the removal log, which only admins list; it is never sent to anyone else. The
  answer is `ServerAdminActionResult{action = RemoveAttachment (11), userId = the owner,
  blobId}`.
- **Who hears.** `ServerAttachmentRemoved{blobId, roomId, senderId, recipientId,
  chatMessageId, directMessageId, kind}` goes to every
  session of each account that may read the message: a room message's members who may read
  its history (a From join member who joined after the message hears nothing), both sides of a
  direct message, and the owner of a blob no message lists. For a room message `roomId` is the
  room and `senderId` the owner; for a direct message `senderId` and `recipientId` are its two
  sides; an unbound blob names the conversation it was uploaded to. Since protocol 29
  `chatMessageId` or `directMessageId` is the message the file was on (both 0 for an unbound
  blob), so a client marks that entry without scanning its caches; it scans only when both are
  0. Clients mark the file removed wherever they show it. The restricted-account rules hide this
  from nobody who could already read the message. `kind` (protocol 42) says
  [why](#why-a-file-was-removed-protocol-42).
- **Downloads.** Every running download of the blob ends with `ServerAttachmentRefused{blobId,
  "Attachment removed by an admin", removed, removalKind}`. A later download by a reader of the
  message is refused the same way, and by anyone else with "Attachment not found". A file
  removed for another reason is refused with that reason's sentence.
- **Quota.** A tombstone counts toward no quota, capacity or `ServerAuthSuccess.attachments
  .usedBytes`; it still counts toward the hourly upload limit for the hour after its upload. The
  capacity does count a tombstone whose file is kept for a
  [report](#message-reports-protocol-48).
- **Usage.** `ClientAdminAttachmentUsage{}` is answered by `ServerAdminAttachmentUsage{usedBytes,
  capacityBytes, freeBytes, freeBytesKnown, accounts}`: every stored byte that is not a tombstone
  (an upload in progress counts with the size it reserved) and the files kept for a
  [report](#message-reports-protocol-48), except those of the admin who asks,
  `HAYCHAT_ATTACHMENT_CAPACITY_BYTES` (0 = no cap), the free space on the blob directory's volume
  (`freeBytesKnown` false when the server could not read it), and the top 100 accounts by the
  bytes their quota counts as `AttachmentAccountUsage{userId, bytes, count}`, largest first.
- **Removal without a client.** `deploy/sql/remove-attachment.sql` makes the same tombstone
  (with no `removed_by_user_id`, kind Operator, and since protocol 29 a removal log row with no
  admin and an optional `-v reason=...`) but cannot reach the server: the server's hourly pass
  deletes the file of every bound tombstone whose `file_deleted_at` is empty (and cuts off a
  download of one) and then sets it, its startup scan deletes every Removed blob's file, and
  clients see the file as removed on their next history fetch. `deploy/sql/attachment-usage.sql` shows the usage. See `deploy/README.md`.

### Attachment removal log (protocol 29)

Issue #138. Admins see past removals and their reasons in the client.

- **The log.** `attachment_removals` (migration 16) keeps one row per removal: the blob, its
  owner, the removing admin, or since protocol 45 the account that deleted its message with
  ManageMessages (none for `deploy/sql/remove-attachment.sql`, or for an admin
  account deleted since), the time, the reason, the room or whether it was for a direct
  conversation, the message the file was on, and a plaintext file's name. An encrypted file's
  name is inside its message's seal, which the server cannot open, so it has none. The admin
  removal statement writes its row in the same statement as the tombstone, so a removal never
  happens without its row; a refused removal writes none. Rows are kept until they are
  `HAYCHAT_ATTACHMENT_REMOVAL_LOG_DAYS` old, for ever by default, and are not tied to
  `attachments`, so a row outlives the sweeper deleting a tombstone's row; its room and message
  links turn empty when those go. A page is found by row ID, so rows that go meanwhile leave no
  gap that a client could notice. Migration 16
  backfilled a row, without a reason, for every earlier removal (a tombstone that had been Ready
  or Bound), and none for cancelled or mismatched uploads.
- **Listing.** `ClientAdminListAttachmentRemovals{beforeId}` (admins only, checked in the
  statement; anyone else gets "Admin permission required", a negative cursor "Invalid admin
  request") is answered by `ServerAdminAttachmentRemovals{beforeId, entries, hasMore}`: at most
  50 entries, newest first, with IDs below `beforeId` (0 for the newest page), the cursor history
  uses; `hasMore` says older entries follow. Each `AttachmentRemovalEntry{id, blobId,
  ownerUserId, removedByUserId, removedAt, reason, roomId, direct, encrypted, chatMessageId,
  directMessageId, name}` has `removedByUserId` 0 for a removal made in SQL, `removedAt` as
  PostgreSQL `timestamptz` text, `roomId` 0 for a direct message or a deleted room, and `name`
  empty for an encrypted file or one never sent.

### Why a file was removed (protocol 42)

Issues #153 and #167. Up to protocol 41 every removed file read "Attachment removed by an
admin", also one the server had lost and one whose message was deleted.

- **The kind.** `AttachmentRemovalKind` is a `u8` with fixed values. The statement that makes a
  blob a tombstone stores it with the row (`attachments.removal_kind`), and nothing changes it
  afterwards.

  | Value | Kind | Set by | What clients show |
  | --- | --- | --- | --- |
  | 0 | Unknown | cancelled and mismatched uploads, and tombstones from before protocol 42 whose cause is not certain | Attachment removed |
  | 1 | Admin | an admin's removal | Attachment removed by an admin |
  | 2 | Operator | `deploy/sql/remove-attachment.sql` | Attachment removed |
  | 3 | Missing | a download that found the file gone from the server's storage (#132) | This file is no longer on the server |
  | 4 | MessageDeleted | the deletion of the message with the file, by its author, an admin or `deploy/sql/delete-v1-history.sql` | The message with this file was deleted |

- **Where it travels.** In `ServerAttachmentRemoved.kind`, in `AttachmentRef.removalKind` next to
  `removed` (history pages, the conversation list), and in `ServerAttachmentRefused.removalKind`
  with `removed` set. Clients take the sentence from the kind (`common.attachmentRemovedMessage`)
  in all three, so a card reads the same live, after a history fetch and when a save is refused.
- **Not signed.** Like `removed`, the kind is the server's word: no signature or seal covers it,
  so a message with a removed file still verifies. It means nothing while `removed` is false.
- **Newer servers.** A value a client does not know decodes and shows the neutral sentence.
- **Older tombstones.** Migration 24 fills in what the database proves: MessageDeleted when the
  message was deleted in the same transaction, Missing for the server's own removal log entry,
  Admin when the log names the admin. A log entry with no admin and any other reason stays
  Unknown: the SQL helper leaves one, but so does an admin whose account was deleted since.

### Attachment lifecycle

- **States.** A blob is Uploading (0) until its finish matches, then Ready (1), Bound (2) once a
  message names it, and Removed (3) as a tombstone. A cancelled upload and one whose finish did
  not match ("Upload did not match") become tombstones too, so they stop counting toward the
  quota at once but still count toward the hourly limit. A begin the storage worker refuses
  (the free-disk reserve: "Server storage is full") leaves no row, since nothing was stored.
- **Begin refusals**, as `ServerAttachmentRefused`: "Attachments are disabled on this server",
  "Attachment is too large", "Attachment storage quota exceeded", "Attachment upload limit
  reached; try again later", "Server storage is full" (the capacity or the free-disk reserve),
  "Not a room member", "You cannot send messages in this room", "You cannot attach files in this
  room", "Chat is disabled in this room" (voice only), "Attachment encryption does not match
  the room" (begin
  checks the room's encryption flag, so a plaintext blob never enters an encrypted room),
  "Unknown direct message recipient", "You no longer share a room with this person" (a
  restricted account's direct message rule), and "Too many uploads at once".
- **Resume (D9).** While a blob is Uploading, its owner may resume it from any session at the
  offset the server holds (`ClientAttachmentUploadResume`): the storage worker rebuilds the hash
  from the part file. The client resumes only uploads its own process started, because it keeps
  each transfer's file path, its acknowledged offset and, for an encrypted upload, the sealed
  chunks still in flight in memory and never re-encrypts a chunk. An upload whose client process
  ended (it quit, crashed or was killed) is therefore never resumed: attaching the file again
  starts a new blob, and the old one is deleted by the sweeper as a stalled upload.
  `dev/attachment-proof.sh` proves both a resume after a reconnect and a killed uploader.
- **Sweeper (D17).** Hourly and at startup, one statement deletes the rows (then the storage
  worker the files) of blobs at least an hour old that no message holds and that are an upload
  without data for an hour, an upload or a Ready blob older than
  `HAYCHAT_ATTACHMENT_PENDING_HOURS`, a Bound blob whose message is gone (`ON DELETE SET NULL`:
  a deleted room's files), or an unbound tombstone. Rows go before files, so a blob whose row is
  gone can no longer be bound, resumed or downloaded; a blob with a transfer in progress is
  never swept. At startup the storage worker also lists every file older than an hour, and the
  server deletes those without a row, or whose row is in a state that has no such file (a part
  file of a finished blob, any file of a tombstone that is not kept for a
  [report](#message-reports-protocol-48)). It lists and looks up about 1000 files at a time and
  deletes at the end. Two guards against a wrong restore order
  (#131) keep every such file instead, with a warning: the `attachments` table has no row at
  all, or more than 10% of the listed files and more than 10 of them are orphans (the files that
  the startup sweep deletes meanwhile and those of tombstones count as neither, and a tombstone's
  go in any case).
  `HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE` lifts both for one start
  (`docs/server-configuration.md`, Attachments). The sweeper is not guarded: it deletes files
  only with their rows.
- **Missing files (#132).** A download whose row passes the check but whose file is not in the
  blob directory (a database restored without it) is refused with "Attachment not found", the
  same sentence as a blob the reader may not have, so the client shows "Attachment unavailable";
  the server logs the blob ID ("File of attachment … is missing from storage"). Any other read
  failure (a file that exists but cannot be read) is "Server storage error" and changes nothing.
  The server is not a backup of its files, so it then makes the row the same Removed tombstone
  an admin removal leaves (one statement, only while the row is still Ready or Bound: a removal,
  a message delete or a sweep that came first wins): the signed fields and the message link
  stay, so history lists the file as removed; every reader the statement names gets
  `ServerAttachmentRemoved` (with the message's ID); the removal log gets a row with no admin
  and the reason "File missing from storage", which admins see under Server settings → Removed
  files (removed by "an operator"); and later downloads are refused at the check without a disk
  read. The tombstone's kind is Missing (protocol 42), so clients show the card as "This file is
  no longer on the server"; the download that found out is still answered "Attachment not
  found". Two guards keep a volume that did not mount from turning many rows into
  tombstones at once; when one holds, nothing is marked, the download is still "Attachment not
  found", and the row stays as it is for the next download to try again:
  - **The blob directory looks absent or incomplete:** `blobs/` is missing, unreadable or
    empty, or the blob's shard directory `blobs/<2 hex>` is missing (the server never deletes
    shard directories, so a row's file always had one). The server logs a warning naming
    `HAYCHAT_ATTACHMENT_DIR` each time.
  - **Too many marks:** at most 10 marks in an hour (a window that starts with the first mark
    and is kept in memory, so a restart starts a new one). Past it the server logs one warning
    for the hour and marks nothing more until the hour ends.
- **Room deletion.** Deleting a room deletes its messages, which unlinks their files (and the
  room's unsent uploads). The first sweep pass after the deletion deletes them, so they leave
  the blob directory within an hour of it (or at the server's next start); a file uploaded less
  than an hour before the deletion waits for a later pass. The room's unsent uploads go after
  `HAYCHAT_ATTACHMENT_PENDING_HOURS`.

## Editing and deleting messages (protocol 30)

Issue #76, plan `docs/plan/2026-11-19-message-edit-delete.md` (decisions D1-D14). The author
edits and deletes their own room and direct messages; admins and (protocol 45, #154) holders of
ManageMessages delete other people's room messages. A delete leaves a tombstone with the same
ID, so history pagination and read markers stay stable.

- **Edits.** `ClientEditRoomMessage{roomId, messageId, originalClientMessageId,
  clientMessageId, content, signature, sealed}` and `ClientEditDirectMessage{peerUserId,
  messageId, originalClientMessageId, clientMessageId, content, signature, envelope}`.
  `clientMessageId` is the edit's own new random ID; `originalClientMessageId` repeats the
  message's, which the signature covers and the server compares with the stored message. A
  plaintext edit is signed by the author (`signRoomMessageEdit`, `signDirectMessageEdit`;
  layouts at the top of `common/e2ee.odin`) and checked by the router against the session's
  identity key, since [protocol 54](#messages-from-several-devices-protocol-54) its device key: any
  device of the author edits and deletes what another one wrote, and every payload here with a
  signature has a `signer`. An edit of a sealed message must be sealed (D11): a `SealedRoomMessage`
  at the room's current epoch on the sender's chain, checked like a new sealed message, or a direct
  message envelope, verified by the database worker against the recipient's current identity key;
  the server stores it byte for byte. An edit changes the text only (D9): the message keeps its
  files, and an edit may be empty only when the message has some. At most `MESSAGE_EDITS_MAX` (100)
  edits per message (D12), with no time limit.
- **Sealed edits.** A sealed edit's `clientMessageId` is the edit's own, bound into the seal's
  AAD like a new message's, and its plaintext (the sealed message plaintext at the top of
  `common/e2ee.odin`) carries `"replaces": bytes(16)`, the edited message's `clientMessageId`,
  after `"content"` and never `"attachments"`; its content may be empty only when the message
  has files, which the reader checks. A room edit takes the next index on the sender's current
  chain, so it is distributed exactly as a new message (it may wait for the chain's
  distribution); a DM edit is a `DirectMessage` envelope to the sender's and the recipient's
  pinned keys. New messages have no `"replaces"`, and a reader treats a new message with one, or
  an edit without one, as invalid. No protocol change was needed for this (no wire or enum
  change; plan package M2).
- **What an edit needs (D10).** What a new message there needs at the time of the edit:
  membership, SendMessages, a room type with chat and, sealed, the room's current log version;
  in a direct conversation the restricted-account rule and, sealed, the recipient's current
  key. The message must be the author's, not deleted, and one the author can still read (the
  From join cut). A client message ID or chain index the sender used before, for a message or an
  edit, is refused, and so is a new message reusing an edit's, also after the edit was deleted
  with its message (#155, below).
- **Deletes.** `ClientDeleteRoomMessage{roomId, messageId, originalClientMessageId,
  signature}`: the author signs (`signRoomMessageDelete`), in encrypted rooms too, and needs
  only to be able to read the message; a zero signature asks for a moderation delete (D5),
  whose rules are below. `ClientDeleteDirectMessage{peerUserId, messageId,
  originalClientMessageId, signature}`: only the sender, always signed
  (`signDirectMessageDelete`). A delete erases the content, sealed bytes, signature and every
  edit (D7); the tombstone keeps the ID, sender, time, client message ID and chain position, so
  replay checks still hold. The client message IDs and chain positions of its edits stay
  reserved in tables of their own (`chat_message_removed_edits`, `direct_message_removed_edits`,
  schema migration 23, #155), which hold nothing else but, since protocol 54, the tag of the device
  that signed (for [reports](#messages-from-several-devices-protocol-54), as on the tombstone), so
  they appear in no edit history or count; edits deleted before
  that migration left no IDs to reserve. Its files become Removed tombstones in the
  same statement (D8), kind MessageDeleted: their downloads end with "The message with this file
  was deleted", the files are deleted, and every reader hears `ServerAttachmentRemoved` for each
  before the tombstone. (The files of a reported message may stay on the server's disk for those
  who handle the [report](#message-reports-protocol-48); what is sent is the same.) A moderation
  delete also writes the files to the removal log (reason "Message deleted"), with the account
  that deleted the message as the one that removed them.
- **Moderation deletes** (protocol 45, #154). Everything is checked in the statement that
  deletes. An admin deletes any room message and need not be a member. Any other account needs
  `RoomPermission.ManageMessages` in that room, from a role's grant there or from
  `ServerPermission.ManageMessages`, and membership of the room, also with the server
  permission. It deletes only what it can read, so a message from before its From join cut is
  "Message not found" like one that does not exist, and (protocol 47) only its own messages and
  those of accounts it [outranks](#role-hierarchy-and-moderation-log-protocol-47) ("You can only
  delete messages of people who rank below you"). The permission allows no edit, nothing in direct
  conversations and no `ClientAdminRemoveAttachment`. Encrypted rooms work the same: the delete
  is unsigned there too. Who deleted the message is in the server's log and database only.
- **Notices.** `ServerRoomMessageEdited{roomId, messageId, senderId, editCount, edit}` and
  `ServerRoomMessageDeleted{roomId, messageId, senderId, deletion}` go to every session of each
  account that may read the message (room members past the From join cut) and to the session
  that deleted it, also an admin's outside the room; `ServerDirectMessageEdited{senderId,
  recipientId, messageId, editCount, edit}` and `ServerDirectMessageDeleted{senderId,
  recipientId, messageId, deletion}` to both sides. `MessageEdit{id, clientMessageId, timestamp,
  content, signature, sealed}` is one version; `MessageDeletion{deletedAt, signature}` has a
  zero signature for a moderation delete.
- **History.** Room and direct history pages carry each message's `editCount`, its latest edit
  (`lastEdit`, D14) and whether it is a tombstone (`deleted`, `deletion`); a tombstone carries
  no content, sealed bytes, signature, attachments or edit. The conversation list carries the
  same for its newest message. `ClientFetchMessageEdits{kind, conversationId, messageId}` (kind
  Room 1 with the room, Direct 2 with the peer) is answered by `ServerMessageEdits{kind,
  conversationId, messageId, edits}`, oldest first; the original is the message itself, and a
  deleted message has none.
- **Unread counts.** Edits do not count as unread and do not move read markers; a deleted
  message does not count as unread (D13).
- **Refusals.** `ServerProtocolError` with the refused message named: "Invalid message edit
  (message N)", "Invalid message edit signature (message N)", "Invalid message delete signature
  (message N)", "Message not found (message N)", "You can only edit or delete your own messages
  (message N)", "This message was deleted (message N)", "An edit must be sealed exactly when its
  message is (message N)", "This message cannot be edited again (message N)", "Duplicate
  message edit (message N)", "Manage messages permission required (message N)" (a member's
  moderation delete without the permission; anyone else's is "Not a room member (message N)"),
  "You can only delete messages of people who rank below you (message N)", and the D10 refusals
  of a new message ("Not a room member", "You cannot send messages in this room", "Chat is
  disabled in this room", "Room key is out of date", "You no longer share a room with this
  person", "Invalid encrypted direct message") with " (message N)" added.
- **Clients.** A client shows an edit only when its signature verifies against the author's
  pinned identity key; one that does not is not shown, and the last good version stays, marked
  "An edit could not be verified". A sealed edit is opened like a new sealed message of the
  same author (a room's after the verified log reaches its epoch and the author's membership of
  it, its signature checked before any key is looked for, then the chain key; a DM's with both
  pinned identity keys), and is shown only when its `"replaces"` names this message and it has
  no files. One whose chain key or log has not arrived waits ("edited, not verified yet") and
  opens when it does; a Full history newcomer reads edits through the chains forwarded to it.
  Every failure is final. A copy of an edit (the same client message ID, or chain position, as
  an earlier edit or as the message) is a replay and fails. A tombstone always hides the
  content: it reads "Message deleted" when the author's signature verifies, and "Removed by the
  server" otherwise (D6). Clients cannot tell who removed a message, nor whether it was an
  admin.

The server can still withhold edits, reorder them, show an older version as the latest, or
delete a message and show it as "Removed by the server". It cannot forge an edit or an author's
delete, or move either to another message.

## Refused messages (protocol 42)

Issue #137. `ServerProtocolError{message, clientMessageId}` answers a request the server refused.
It used to carry only the sentence, so a client with several messages in flight could not tell
which one it was about.

- **The field.** When the refused request is a new message (`ClientChatMessage`, plaintext or
  sealed, `ClientDirectMessage` or `ClientSealedDirectMessage`), `clientMessageId` repeats the 16
  bytes that request carried, whatever the reason: a bad signature, a missing permission, "Room
  key is out of date", files that cannot be bound, or a database failure. It is zero when the
  refused request is anything else (a fetch, an admin action, an edit or delete, a room key
  envelope), when the message carried no ID and when its payload did not decode. A refusal goes
  only to the session that sent the request, so a client never hears an ID it did not send.
- **Clients.** A refusal that names a message is about that message alone. The client puts its
  text back in the draft of its room or conversation, in front of what was typed since and after
  messages returned before it, with its files as chips, and shows the reason; other messages in
  flight and other requests go on. A message stops being in flight with its own echo or its
  refusal.
- **When nobody knows (#329).** One sentence names a message and refuses nothing: "The server does
  not know yet whether this message was stored; it will appear in its conversation if it was". The
  server sends it when it loses its database connection while PostgreSQL works on the message, when
  its database thread is started again, or when it stops. The client keeps the message in flight
  and out of the draft, because a text that is stored and in the draft as well is soon there twice.
  Once the server has a new database session, which it gets only after the old one has ended, it looks the message up by
  its sender and `clientMessageId`. If it was stored, it goes to its readers, the sender among
  them, as any new message does, also when the sender has gone; if it was edited since, the edit
  follows. If not, a second refusal says so: "This message was not stored; you can send it again".
  "This message was deleted" as the answer means that it was stored, found in the history and
  deleted before the server could announce it: the client drops the text.
- **When the connection ends** with a message in flight, the client has no answer to wait for, and
  the history has it: every message is there with its client message ID. After the next sign-in
  the client asks for the newest page of each conversation it waits for, and for older ones until
  it is past the newest message it knew when it sent. Found: the message is stored, and nothing
  else happens. Not found: it was not stored, and its text and files return to the draft. After 10
  pages the client gives the text back too, and says that it does not know. The client does not
  keep any of this on its disk: a client that is closed meanwhile forgets the message.
- **Edits, deletes, removed files, the registration mode.** Whoever made one whose answer was lost
  hears "The server lost its database connection before it knew whether this worked; check before
  you try again", in a refusal without a message (or, of a server that stops, "The server is
  stopping and does not know whether this worked; check before you try again"). The server looks
  these up as well: everybody concerned gets the usual notice if it was stored, and whoever made it
  hears "This change was not stored; you can try it again" if not. Whoever could not have made the
  change learns no more from that than from the change itself: a message they may not edit or delete
  is not found, and a registration mode asked for by somebody who is no admin is refused.
- **Limits.** The server keeps 64 such requests, 8 for each account, in memory (IDs, never a text).
  A sender past them gets the sentence above ("... check before you try again") for a message too,
  and it is not looked up: the text returns to the draft, and readers find a stored message in the
  history. An outage leaves one request open, so this takes many outages within moments. A server
  that stops forgets them, and clients read the history.
- **"Room key is out of date".** The room's member log moved on while sealed messages were on
  their way. The server handles a session's messages in order, so it refuses the later ones of
  that epoch too: the client queues the named message and the later ones, fetches the log, and
  sends them again on a new chain with new client message IDs. The refusals of the later ones
  then name messages that are no longer in flight and change nothing.
- **Duplicates.** "Duplicate room message" and "Duplicate message edit" mean the server has seen
  the client message ID or the position on the sender chain before, so the client's count of used
  positions cannot be trusted. It drops the chain it sealed the message on, and what it sends
  next, the returned message included, goes on a new chain. No other refusal ends a chain, and
  the position of a refused message is never used again.
- **Refusals without a message** keep their older meaning: the client clears the requests that
  were waiting. "Room key is out of date" and "Invalid room key envelope" without a message can
  only answer a room key envelope, and do not say which. A client distributes a chain before it
  sends a message on it, so they concern only what waits in the rooms whose chain is being
  distributed: it waits for a new chain in the first case and goes back to the draft in the
  second. Messages in flight, in those rooms or in others, stay in flight, so none is sent twice.

## Message reports (protocol 48)

Issue #267. A reader hands one message to the people who moderate, who can check for themselves
who wrote it, also when it was encrypted and they were never in the conversation. Every message
is signed by its sender, and neither the reporter nor the server can make that signature, so a
report needs no new cryptography: it carries the signed bytes and, for a sealed message, the key
that opens them (`common/message_reports.odin`).

**One version of one message.** A report is about the original text or about one edit, named by
its client message ID (`originalClientMessageId` is the message's, `clientMessageId` the
version's; they are equal for the original). It holds:

| | Plaintext version | Sealed version |
| --- | --- | --- |
| Signed bytes | `content` and `signature` | A room's `SealedRoomMessage`; a direct message's envelope, version 1 as it is, versions 2 and 3 without their wraps (`directMessageEvidence`) |
| Key | None | `messageKey`, 32 bytes |

- **What the key opens.** In a room, the message key of one index of a sender chain: the chain
  key, and so every other index, does not follow from it (`deriveSenderMessageKey` is one-way). In
  a direct message, the random key of that one envelope. An edit has its own index or envelope,
  so the key of an edit does not open the original, nor the other way round. The one thing that
  goes with it is the message's files: their keys are inside the original's plaintext.
- **Where the bytes come from.** The server copies them, the version's time and the file list from
  its own rows. The reporter's client sends the bytes it has as well; the server looks at them
  only when its row holds none, because the message was deleted in the meantime, and stores them
  only after checking the sender's signature, the client message ID, the
  [device](#messages-from-several-devices-protocol-54) that signed and, for a sealed room message,
  the position on the sender chain, which the row still holds. The server never opens a
  message and does not check the key.

**Filing.** `ClientReportMessage{kind, conversationId, messageId, originalClientMessageId,
clientMessageId, messageKey, reason, content, signature, sealed}`, with `conversationId` the room
or the peer. The answer is `ServerMessageReportResult{kind, conversationId, messageId,
clientMessageId, status, noHandler}`, to the asking session only. The router refuses a malformed
one as `Invalid`; everything else one statement decides, in this order:

| Status | Meaning |
| --- | --- |
| `OwnMessage` (4) | The reporter sent it |
| `NotFound` (3) | No such message or version, or none this account can read: a member of the room past the From join cut, or a side of the direct conversation |
| `AlreadyReported` (5) | This account has an open report on this version |
| `TooMany` (6) | 10 reports in 60 minutes (`MESSAGE_REPORTS_PER_HOUR`) |
| `TooManyOpen` (7) | 50 open reports (`MESSAGE_REPORTS_OPEN_MAX`) |
| `NoEvidence` (8) | The message is deleted and the bytes sent along are not what its sender signed, or (protocol 54) another device signed them than the message |
| `Invalid` (2) | A key for a plaintext version, or none for a sealed one |
| `Filed` (1) | Stored. `noHandler` says that nobody can read it as things are, because it is about the server's only admin (a banned one does not count) |

The reason is optional: at most 500 bytes of UTF-8 without control characters.

**Who handles a report.** One rule (`DATABASE_HANDLES_REPORT_SQL`) decides who lists it, closes
it, downloads its files and is told about it, each time from the roles and memberships of that
moment:

- never the account the report is about, admin or not;
- never a banned account, whose request may still be waiting when the ban goes through (it cannot
  file a report then either: `NotFound`);
- an admin every other report;
- a holder of [Manage messages](#room-permissions-and-role-rooms-protocol-24) in the message's
  room those on messages it could delete: it is a member, the message is past its From join cut,
  and it [outranks](#role-hierarchy-and-moderation-log-protocol-47) the sender.

So the admins handle the reports about each other, two moderators of the same rank not those about
each other, and reports on direct messages, and on messages of a room deleted since, are for
admins only.

- `ClientListMessageReports{closed, beforeId, countOnly}` is answered by
  `ServerMessageReports{closed, beforeId, countOnly, entries, hasMore, openCount}`: at most 20
  `MessageReportEntry`, newest first, paged by report ID like history. `countOnly` asks for
  `openCount` alone, for a badge. An account that handles nothing gets an empty page and 0, not a
  refusal.
- `ClientCloseMessageReport{reportId, note}` closes an open report. It is refused with "Report not
  found" (also for one this account does not handle), "This report is already closed" or "The note
  must be at most 500 bytes, without control characters". A closed report stays closed; the
  message can be reported again.
- `ServerMessageReportChanged{reportId, closed, closedById, closedAt, note}` goes to every session
  of the accounts that handle the report when it is filed and when it is closed. It moves their
  open count by one. Nobody else is told: the reported account hears of no message, no count and
  no change to its message, and the reporter hears nothing after the answer.
- After the server lost its database connection and has it back (#276), it sends every session a
  `ServerMessageReports` with `countOnly` that nobody asked for: 0 for an account that handles
  nothing, the reported one included.
- A handler may download the files of a reported original while the report and the files exist,
  through the ordinary `ClientAttachmentDownloadBegin`; the download check has this as one more
  case. A sealed file opens with the key inside the message.

**Files that stay for a report** (#316, schema migration 33; no new field or message type). When a
message's sender deletes it while a report that lists its files is open, they stay on the server
for those who handle such a report. So does a single file when its sender, an admin, removes it
from their own message with `ClientAdminRemoveAttachment`.

- They are Removed tombstones like those of every other delete, with the kind MessageDeleted. All
  readers get the same `ServerAttachmentRemoved` and `ServerRoomMessageDeleted` or
  `ServerDirectMessageDeleted`, every running download ends (a handler's too, who may start again),
  and later ones are refused. They do not count toward the sender's quota. The server's capacity
  counts them, so a server at its limit does not get their space back yet. That names nobody.
- A file that its sender removed is a tombstone like that of every other removal, with the kind
  Admin: the same `ServerAttachmentRemoved` to the readers, the same `ServerAdminActionResult` and
  the same row in the removal log. If that admin deletes the message as well, or did so before,
  whichever came first holds the file.
- For a handler the download is allowed, and `MessageReportEntry.attachments` lists the file
  without `removed`. `removalKind` then says how it went for everybody else: MessageDeleted or
  Admin (0 for a file that is simply there). For everyone else, and for a handler once the file is
  gone, it is removed. `ServerAttachmentRemoved` does not say who removed the file, so a handler's
  client that hears the kind Admin asks for the list again.
- Only a report of the original lists files (above), so a report of an edit keeps none.
- They go when the last open report that lists them is closed (in that statement), when another
  admin removes one (`ClientAdminRemoveAttachment`), with the message's room, and 30 days after the
  delete or the removal, by the hourly pass, also while a report is open. No reader hears of any of
  this, because for them the file is gone already. The removal log gets its row for the other
  admin's removal. An admin who owns the file is not shown that row (the entry IDs have a gap
  there), and gets "Attachment not found" for a removal of their own.
- A moderator's delete of somebody else's message, or another admin's removal of its file, keeps
  nothing, and neither does a report that is filed after the delete. The delete looks for open
  reports in the statement that deletes, so of two that arrive together the one that is committed
  first decides. A report that comes second is still filed, without its files.

**Checking.** The handler's client runs `checkMessageReport` with its own pin of the sender's
identity key and the pinned server key. A sender it has not met is fetched and pinned as for any
message. Nothing the server says replaces a step of this:

1. The signature, by a device of the sender's since [protocol
   54](#messages-from-several-devices-protocol-54). It covers the server, the room or both sides of
   a direct conversation, the sender, the client message ID, a plaintext message's files, a
   plaintext edit's original and, in a room's sealed message, its epoch, chain and index. If it does
   not verify, the report is `NotSigned`.
2. For a sealed version, the disclosed key must fit the key commitment inside the signed bytes
   (since protocol 49) and then open the body, else `WrongKey`. A direct message's envelope of
   version 3 comes without its wraps, so its signature alone says whose conversation it is.
3. A sealed edit names its original in its `"replaces"`: that must be the original the report
   names, and an original must have none, else `WrongVersion`.
4. Only then is it `Verified` and its text shown. The text of any other report is never shown,
   and neither is that of a report whose sender's key the client cannot get.

**How often.** The limits above count reports that were filed. Besides them, a session has 60
requests about reports (`ClientReportMessage`, `ClientListMessageReports` and
`ClientCloseMessageReport` together, refused ones included; `MESSAGE_REPORT_REQUESTS_BURST`), and
gets one back every second. Without one left, a request is refused unread with a
`ServerProtocolError` "Too many report requests; try again in a minute". The session stays.

A verified report does not prove when the message was sent, that others received it, that the
sender was still a member then, or what was said around it; and the reporter's name and both
times are the server's word. Nor does a report of a message from before protocol 49 prove that
everybody read the same text
([History](#named-keys-and-envelope-version-3-protocol-49)).

**How long it is kept.** Until a handler closes it, then 90 days; the hourly pass then deletes the
row with the copied bytes and the key. Deleting the message or the room does not touch the report.
Files are not part of it (above).
Deleting the reported account deletes the reports about it; the reports an account filed or closed
stay without its name.

## Message sync (protocol 53)

A client can fetch everything it is missing from its encrypted conversations, in order and with a
definite end, also from conversations nobody opens. The design is
[section 6](plan/2026-12-24-forward-secrecy.md#6-sync-f2) of the forward secrecy plan. Types and
checks are in `common/message_sync.odin`.

**Change numbers.** Every message, every edit and every deletion gets a number from one counter of
the server, which only goes up. "What changed since my last visit" is therefore one number. What a
sync hands out are *items*, known by their number:

| Kind | Item | Carries |
| --- | --- | --- |
| 1 | Message | The sealed bytes, as they were sent. It may have been edited since. |
| 2 | Edit | One edit with its sealed bytes. Every edit is an item, not only the latest. |
| 3 | Tombstone | When the message was deleted, and the author's signature if there is one. A deleted message has a new number and no other item is left of it. |

Items exist in encrypted rooms and for encrypted direct messages. A tombstone in a direct
conversation counts even if its message was not encrypted, because nothing shows that any more.

**One conversation.** `ClientSyncMessages{roomId or peerUserId, afterChangeId, limit}` asks for the
items above `afterChangeId`, at most 50. `ServerSyncedMessages` repeats the question and has the
items in the order of their numbers:

- `upTo`: with this page the client knows everything up to this number. With `hasMore` it is the
  last item's; otherwise it is the newest number the server has given out, in any conversation.
- `refused`: the conversation is not there for this account (not a member, not encrypted, an account
  it does not know). It is no error, so that a client that visits many conversations by itself knows
  which one is meant. Only the question and `historyId` are set beside it.
- `failed`: the server could not answer this time, because its database is away or gave an error, or
  because one of the items cannot be read. Nothing but the question is set beside it. The client
  knows no more than before and asks again later, with a pause that grows. The server's log says
  why, for an unreadable item with the room or the two accounts and the change number (`[Sync]
  Change … cannot be read`).
- `historyId`: see below.

A question that is not well formed is refused with a `ServerProtocolError` "Invalid sync request",
which names nothing.

The rules are those of the history: only members read a room, and in a From join room only messages
from after they joined, with their edits and deletions.

**Which conversations changed.** Rooms: `RoomSummary.lastChangeId` in `ServerListRooms` is the
number of the room's newest item that the recipient may read, 0 in an unencrypted room. Direct
conversations: `ClientFetchChangedDirects{afterChangeId}` is answered by `ServerChangedDirects`,
which names at most 200 conversations with an item above that number, ordered by their newest one,
with `failed`, `upTo`, `hasMore` and `historyId` as above. A conversation that changes between two
pages is named again at the end. (The conversation list cannot answer this. It ends after 100, and
an edit in an old conversation does not move it up.)

**Live.** `ServerChatMessage`, `ServerSealedDirectMessage` and the four notices of an edit or a
deletion carry `change{id, previousId}`: the item's number, and that of the item before it in the
conversation. Both are what *this* recipient may know. A client that has everything up to
`previousId` has now everything up to `id`; any other asks. Both are 0 for what is not an item, and
for an admin who deletes a message of a room they are not in.

**Marks.** `ClientSyncMarks{historyId, marks}` tells the server how far this device has come:
"everything up to `changeId` that I will ever read in this conversation is on my disk", and for a
room the same for the IDs of its key envelopes (`envelopeId`, from `ServerRoomKeys.upTo`). At most
100 conversations in one message, none twice. They count for the device whose key signed the
sign-in. A mark may be lower than the one before. Nothing answers it. The server ignores marks for
another `historyId`, with a `changeId` above its newest number, for a room that is not encrypted or
that the account is not in, and for an account without a conversation. An `envelopeId` above the
newest envelope there is counts as that one's, because an admin who truncates a damaged member log
can delete the newest ones. A session may send 5 of these messages at once and 3 more every ten
seconds (`SYNC_MARKS_REQUESTS_BURST`). The server drops what is above that without a word, so a
client puts many conversations into one message and paces itself. Nothing uses the marks yet. They
are for the retention of a later version: a message can only leave the server when every device has
it.

**Room keys.** `ServerRoomKeys.upTo` says the same for key envelopes: with this page the client has
every envelope up to this ID that is meant for it (from `sinceEpoch` on).

**History pages without the sealed bytes.** With `omitSealed` in `ClientFetchRoomHistory` or
`ClientFetchDirectHistory` the server leaves out the sealed bytes of the messages and of their
latest edits. Such rows have `sealedOmitted` set. It is for a client that has them on its own disk.
A client that lacks the bytes of such a row after all asks for the same page again without
`omitSealed`.

**What the client does.** After every sign-in it asks which direct conversations changed since the
number it noted for all of them, compares each encrypted room's `lastChangeId` with that room's own
number, and asks for what came after it, one question at a time, the open conversation first. What it
verified and opened goes into its
[message cache](client-configuration.md#message-cache), and the conversation's number (its
*cursor*) into the same file behind it. An item is one of three things:

- *Finished*: it is in the cache, or this client can say for certain that it will never open it.
  That is also so for a message without a wrap for this device, which was added to the account later
  ([Messages from several devices](#messages-from-several-devices-protocol-54)).
- *Waiting*: its chain's key, the member log, its sender's keys, or word of the device that signed
  it are not here yet. The client asks for them, and the cursor stays before the item. What comes
  after it is fetched all the same.
- *Left behind*: the client gave up, after 24 hours of being signed in without the key, or because
  only another key or a newer client could open it. The cursor goes on, but the mark that the
  server is told stays before the item, because a late key still opens it. Once in every session,
  and once a day in a long one, the client asks whether the first such item is still there. If the
  server has let go of it, the mark moves on.

A room whose member log failed its check stands still until the log is repaired. The rules and
their reasons are in [section 6.3](plan/2026-12-24-forward-secrecy.md#63-the-cursor-the-mark-and-messages-that-do-not-open)
of the plan.

**The history's name.** `historyId` is 16 random bytes that belong to one database. Change numbers
and envelope IDs mean something only together with it. After a restore from a backup, or a failover
to a standby that was behind, the server gives the numbers after that point a second time, so the
operator makes a new name
([`deploy/sql/new-history-id.sql`](../deploy/sql/new-history-id.sql), see
[Backups](../deploy/README.md#backups)). A client that is told another name starts again from 0. So
does one whose own number is above `upTo`: that is a database restored without a new name.

**What this shows.** `upTo` counts the messages, edits and deletions of the whole server, as message
IDs already do. Everything else is about what the recipient may read. A member of a From join room
is never told that something from before they joined was edited or deleted.

## Roles and server permissions (protocol 23)

The rules are in [rooms-and-accounts.md](rooms-and-accounts.md#roles-and-permissions).

- **Permissions** are `common.ServerPermission` bit numbers carried as one unsigned integer, the
  `ServerPermissions` `bit_set` (u64), and stored as `server_roles.permissions` (BIGINT). Pinned
  values: ManageRooms 0, ManageRoomMembers 1, CreateInvites 2, ApproveRegistrations 3,
  ManageRoles 4, ManageRegistration 5, KickMembers 6, BanMembers 7, RenameMembers 8, and
  (protocol 45) ManageMessages 9. All but ManageRegistration can be given to a role other than
  admin (4, 6, 7 and 8 since protocol 47). Receivers drop unknown bits.
- `ServerAuthSuccess.permissions` and `ServerAccountUpdated.permissions` are the account's
  effective set (every bit for an admin). `ServerAccountUpdated` now also goes out when only the
  set changed. `isAdmin` stays.
- `RoleSummary{id, name, permissions, builtin, position}`: `builtin` is true only for `admin`,
  whose permissions read as every bit; `position` is the role's
  [rank](#role-hierarchy-and-moderation-log-protocol-47) (since protocol 47; before, only the
  order of the list).
  `UserSummary.roleIds` lists every role an account holds, `admin` included.
- `ClientAdminListRoles` (any account) is answered by `ServerRoleList`. `ClientAdminSaveRole`
  (role ID 0 creates), `ClientAdminDeleteRole` and `ClientAdminSetUserRoles` (every role of one
  account other than admin) need ManageRoles and are answered by `ServerAdminActionResult` (action
  `SaveRole` 4, `DeleteRole` 5 or `SetUserRoles` 6, with `roleId`) or a `ServerProtocolError`.
  A change sends `ServerRoleUpdated` or `ServerRoleDeleted` (no `ServerUserUpdated` follows for
  the deleted role's holders: clients drop the ID themselves) or `ServerUserUpdated` to every
  session, and `ServerAccountUpdated` to the sessions of each account whose set changed.
- Room create, edit and delete need ManageRooms ("Room management permission required"); member
  adds and removals, member lists of rooms one is not in, the admin room list and encrypted
  room logs need ManageRoomMembers (ManageRooms for a log's Create and SetAccess).
- Wire values: `ClientAdminListRoles` 180, `ServerRoleList` 181, `ClientAdminSaveRole` 182,
  `ClientAdminDeleteRole` 183, `ClientAdminSetUserRoles` 184, `ServerRoleUpdated` 185,
  `ServerRoleDeleted` 186. The retired placeholders `ClientGetRoles` … `ServerRemovedRole` keep
  24..31 and are never sent.

## Role hierarchy and moderation log (protocol 47)

The rules are in [rooms-and-accounts.md](rooms-and-accounts.md#rank).

- **Rank.** `RoleSummary.position`: 0 is `admin`, alone, and of two roles the one with the smaller
  position ranks higher. Positions are unique but not consecutive (a deleted role leaves a gap). An
  account's rank is the smallest position among `UserSummary.roleIds`, and an account without roles
  ranks below every role (`common.ACCOUNT_RANK_NONE`). A client takes a role ID that it does not
  know as out of reach on another account, and as nothing on its own.
- **Accounts.** `ClientAdminKickUser` needs KickMembers, `ClientAdminBanUser` (ban and unban)
  BanMembers, `ClientAdminRenameUser` RenameMembers, and every one of them, from an account that is
  no admin, a rank strictly above the target's. `ClientAdminSetRole` and
  `ClientAdminSetRestricted` stay with admins. Refusals (`ServerProtocolError`): "You do not have
  permission to kick people" (likewise "ban or unban", "rename"), "Unknown user" (also for a target
  that the requester may not see), "You cannot kick yourself" and so on, "You can only kick people
  who rank below you", and "A ban needs a reason" for a ban without one by someone who is no admin.
  `ClientAdminStopVideo` (protocol 58) is checked like a kick, by the same statement:
  [Stopping someone's video](#stopping-someones-video-protocol-58).
- **Reasons** are at most 256 bytes without control characters (`common.adminReasonIsValid`); the
  server cleans them as below, and one of only spaces and invisible characters is empty. An unban
  carries one too; it is only logged.
- **Names, reasons and notes** (#304, `common/name_text.odin`; no version of its own, since neither
  a payload nor a message type changed). A room's, a role's and an admin's new name for an account
  that has characters that do not show, or spaces that do not show for what they are, is refused
  with a `ServerProtocolError` that says which (`common.nameProblem`). The nickname of a
  sign-in is taken as sent, since the device's signature covers it, and cleaned before it
  is stored (`common.nameCleaned`): `ServerAuthSuccess.nickname` is the account's name. It has at
  least 2 characters (3 before migration 32) and at most 32 bytes (`common.nicknameIsValid`); a
  sign-in whose cleaned name is shorter counts as one without a name, which keeps the name of an
  account and makes no new one, and `ClientRegister` is refused with a sentence that says so.
  Reasons, notes and room descriptions are stored as `common.reasonNormalized` makes them, so what
  comes back may be shorter than what was sent. Clients must still expect any text in all of them: a
  database may hold older ones. A name in a sentence of the server's
  (`ServerAdminActionResult.message`) stands between U+2068 and U+2069 when it has a letter from
  right to left or an old name's U+200E or U+200F (#333).
- **Limits.** Kicks, bans, unbans and (protocol 58) video stops count together,
  `common.ADMIN_REMOVALS_PER_MINUTE` (30) a minute per session; the rest is refused with "Too many
  kicks, bans and video stops at once; wait a minute".
  A requester who is banned while a request waits in the server's queue holds no permission and no
  rank and is in no room for the statement that carries it out, which refuses the change like one
  from an account that never had them. Requests that need no permission are refused as well: a
  direct message ("Unknown direct message recipient"), its edit or delete ("Message not found", or
  "Invalid encrypted direct message" for a sealed edit), a report (`NotFound`), an upload to an
  account, a read marker and a room key; an encryption key and the rejection of a room key are dropped without an answer.
- **Roles.** `ClientAdminSaveRole` creates a role below every other and never moves one.
  `ClientAdminMoveRole{roleId, belowRoleId}` puts a role just below another (the ID of `admin`: at
  the top), answered by `ServerAdminActionResult{MoveRole, roleId}`; a move that changes the order
  sends the whole `ServerRoleList` to every session, since it may have renumbered every role. The
  checks for a requester who is no admin, all in the statement, and their refusals: "You can only
  manage roles that rank below your own" (the role, or its new place), "You can only add or remove
  permissions that you have yourself", "This would change what someone who does not rank below you
  may do", "This role gives something you do not have yourself, so you cannot delete it", "Someone
  who does not rank below you has this role", and for `ClientAdminSetUserRoles` "You cannot change
  your own roles", "You can only change the roles of people who rank below you", "You can only give
  roles that rank below your own", "You can only give a role if you have all of its permissions and
  rooms yourself" and "This account is restricted, and the role opens a room whose members you do
  not manage".
- **Encrypted rooms.** A ban by a holder of BanMembers writes the server's Remove and RemoveManager
  entries like an admin's (protocols [32](#bans-and-encrypted-rooms-protocol-32) and
  [33](#bans-and-log-managers-protocol-33)). `ServerAdminActionResult.failedRoomIds` and the rooms
  in its message are sent only to a requester who holds ManageRoomMembers; admins read the rooms'
  names in the ban's moderation log entry, whoever made the ban.
- **Moderation log.** `ClientAdminListModerationLog{beforeId, filter}` (admins; 0 for the newest
  page, otherwise the oldest entry ID held) is answered by
  `ServerAdminModerationLog{beforeId, filter, entries, hasMore}`, at most 50 entries newest first.
  `filter` (protocol 51, #303) is `ModerationLogFilter{targetUserId, actorUserId}`: only entries
  about the one account, only those of what the other did, or with both what one did to the
  other; 0 is anybody. Accounts are matched by ID, so a renamed one keeps its entries, and an
  operator's entries cannot be asked for by themselves. `hasMore` counts what passes the filter.
  The answer repeats `beforeId` and `filter`, by which a client that changed its filter meanwhile
  drops it. A negative cursor or ID is refused with "Invalid admin request".
  `ModerationLogEntry{id, action, createdAt, actorUserId, actorName, targetUserId, targetName,
  roleId, roleName, newName, nameLocked, reason, permissionsBefore, permissionsAfter, rolesAdded,
  rolesRemoved, placeBefore, placeAfter, roomsFailed, newUserId, newUserName, roomsAdded}`:
  `actorUserId` is 0 for an operator's SQL
  helper and for the admin role claimed with `HAYCHAT_ADMIN_PUBLIC_KEY` (GrantAdmin, with that as
  its reason), `roomsFailed` holds the names of the encrypted rooms that a ban could not change and
  that still listed the account, and a field that the action has no use for is empty.
  `ModerationAction` is pinned: GrantAdmin 1,
  RevokeAdmin 2, Rename 3, Kick 4, Ban 5, Unban 6, Restrict 7, Unrestrict 8, CreateRole 9, EditRole
  10, DeleteRole 11, MoveRole 12, SetRoles 13, InviteRoles 14, StopVideo 15, ReplaceAccount 16; a
  client shows a newer value neutrally. ReplaceAccount is described
  [below](#a-new-account-in-the-place-of-an-old-one-protocol-62).
  StopVideo (protocol 58) has the target and the reason, as Kick does. InviteRoles (protocol 51) is written when a new account gets roles from its invite code, at the sign-up or,
  with approval, when the approved account is made: the account is the target, whoever made the code
  the actor (0 for a code made in SQL), with `rolesAdded` and the permissions before and after. The
  entry names neither the code nor who approved the request.
- **Bans.** `ClientAdminListBans{beforeId}` (BanMembers) is answered by
  `ServerAdminBans{beforeId, bans, hasMore}`, at most 500 bans of accounts the requester may see:
  `AdminBan{userId, reason, bannedAt, bannedByUserId, bannedByName}`, the last two 0 and empty for
  a ban made in SQL or before the log. Since protocol 51 they come in pages, the highest account
  ID first: `beforeId` 0 asks for the first page and the last `userId` of a page for the one after
  it. (Until then the answer was the 500 newest bans.) An account's ID stays what it is, so that a
  ban or unban between two pages neither repeats nor skips anybody else. A client asks for the
  pages one after the other, since it shows the reason beside each banned account, but takes only
  the page it asked for last and stops after 20 of them (10,000 bans), whatever `hasMore` says; it
  then tells the user that some are missing. The banned account itself learns the reason only.
- Wire values: `ClientAdminMoveRole` 250, `ClientAdminListModerationLog` 251,
  `ServerAdminModerationLog` 252, `ClientAdminListBans` 253, `ServerAdminBans` 254.

### A new account in the place of an old one (protocol 62)

For somebody who lost their account, made a new one and told an admin so (#467). The rules are in
[rooms-and-accounts.md](rooms-and-accounts.md#a-new-account-for-an-old-one). Only admins may send
either request ("Admin permission required").

- **The newest accounts.** `ClientAdminListNewAccounts{}` (285) is answered by
  `ServerAdminNewAccounts{accounts}` (286): `AdminNewAccount{userId, createdAt}`, newest first, at
  most 200 (`common.ADMIN_NEW_ACCOUNTS_MAX`). Accounts from before migration 40 have no time and are
  not in it. `UserSummary` does not say when an account was made, since everybody gets that.
- **The question and the change** are one message, `ClientAdminReplaceAccount{oldUserId, newUserId,
  confirmed}` (287). With `confirmed` false the server does everything in a transaction and takes it
  back, so its answer is what the change would say; nobody else hears of it. With `confirmed` true it
  goes by what is true at that moment, whatever an earlier question said. Both count as one of the
  kicks, bans and video stops of a minute.
- **The answer** to both is `ServerAdminReplacedAccount` (288), and never `ServerAdminActionResult`:
  `{oldUserId, newUserId, confirmed, name, oldName, roleIds, becomesAdmin, isRestricted,
  restrictedChanged, roomsAdded, wasBanned, inviteCodes, encryptedRooms, failedRoomIds}`. `name` is what the new account is
  called from then on, `oldName` the old one; `roleIds` are the roles that the new account did not
  have, without `admin`, which is `becomesAdmin`; `roomsAdded` counts rooms that are not encrypted.
  `encryptedRooms` are those of the old account in which the new one is not:
  `AdminReplacedAccountRoom{roomId, name, managerIds, membersCanAdd, youCanAdd}` names who can add it
  there with `ClientAddRoomMember`, which for an encrypted room carries a signed entry of the member
  log. With `wasBanned` the old account was banned before and left its encrypted rooms then, which are
  not among them. `failedRoomIds` is as for a ban. `inviteCodes` counts the codes of the old account
  that still work; they stay as they are.
- **Refusals** (`ServerProtocolError`), after which nothing has changed: "Unknown user", "This is one
  account. Choose the new account of the same person.", "This is the account you are using right
  now. Sign in with your new account and do it there, or ask another admin.", "The new account is
  banned. Unban it first.", "That name is already in use on this server" when no free name is left for
  the old account, and "This account has a new one already: bob. Choose that one's row instead." for
  a banned account that the moderation log has a ReplaceAccount entry about since its ban (without the
  name when that account is gone).
  `newUserId` may be the sender's own account.
- **What the others get** is what they get when somebody changes the accounts in the database: the
  ban and the new name of the old account, then name, roles, rooms and restriction of the new one.
  `ServerAuthSuccess` and the other messages do not say that the two belong together, no verification
  moves from one to the other, and the server sends no message in anybody's name.
- **Moderation log:** one entry, ReplaceAccount 16. The target is the old account, `newName` its name
  from then on; `newUserId` and `newUserName` (its name until then) are the new one, and
  `permissionsBefore`, `permissionsAfter`, `rolesAdded` and `roomsAdded` what that one got. A filter
  by `targetUserId` finds it for either of the two.

## Room permissions and role rooms (protocol 24)

The rules are in [rooms-and-accounts.md](rooms-and-accounts.md#room-permissions).

- **Room permissions** are `common.RoomPermission` bit numbers carried as one unsigned integer,
  the `RoomPermissions` `bit_set` (u64), and stored as `rooms.everyone_permissions` and
  `room_role_permissions.permissions` (BIGINT). Pinned values: SendMessages 0, SpeakInVoice 1,
  ManageMembers 2, EditRoom 3, (protocol 27) AttachFiles 4, (protocol 36) ShareCamera 5 and
  ShareScreen 6, and (protocol 45) ManageMessages 7. The default everyone grant is SendMessages
  + SpeakInVoice + AttachFiles + ShareCamera + ShareScreen (migration 15 added AttachFiles to
  every room, migration 19 the two share bits). Nothing checks the share bits until video
  streams exist (#89). Receivers drop unknown bits.
- `RoomSummary.myPermissions` is the receiving account's set in the room (server permissions
  included: ManageRoomMembers gives ManageMembers, ManageRooms EditRoom, ManageMessages the
  room's ManageMessages, an admin every bit). It
  is filled in `ServerListRooms`, `ServerAdminRooms` and the creator's `ServerCreateRoom`; other
  payloads carry an empty set and a client keeps the one it has. A change of a room's grants,
  an account's roles, a role's deletion, the admin role or a role's server permissions sends
  the accounts concerned a fresh `ServerListRooms`.
- `ClientAdminFetchRoomPermissions{roomId}` and `ClientAdminSetRoomPermissions{roomId,
  everyone, roles: [{roleId, permissions}]}` need ManageRooms or the room's EditRoom ("Room
  management permission required"). A set replaces every grant (a role sent without
  permissions loses its grant), refuses a grant to an unknown or the built-in role ("Invalid
  role request") and any bit added or taken away that the requester may not grant ("You cannot
  grant a room permission you do not hold"; ManageRooms may grant SendMessages, SpeakInVoice,
  EditRoom, AttachFiles, ShareCamera and ShareScreen). ManageMessages goes to roles only: an
  `everyone` set with it is refused, also from an admin ("Only roles can be given Manage
  messages"). Both are answered by
  `ServerAdminRoomPermissions{roomId, everyone, roles, accessRoleIds, myPermissions}` with the
  room's grants after the request, so an applied set is answered with exactly the grants it
  set. The answers come in the order of the requests; nothing in one says which it answers.
- Checks: a message (plaintext or sealed) needs SendMessages ("You cannot send messages in this
  room"). A voice join needs only membership; without SpeakInVoice the relay drops the session's
  frames (the `[Status]` counter `voice_drops_no_speak_permission`). Adds and removals need
  ManageMembers in the room (or, to add, membership of a Member invite room), also for an
  encrypted room's signed Add. An edit needs ManageRooms, or EditRoom with the room's own
  access and access roles.
- **Role rooms** (`RoomAccess.Role`, 4): `accessRoleIds` are 1..32 distinct role IDs for a Role
  room and none otherwise ("Invalid room metadata" or "Invalid room edit"); an unknown or
  built-in role is "Unknown access role". The members become exactly the roles' holders;
  `ClientAdminSetUserRoles`, `ClientAdminDeleteRole` and a change of a room's access roles add
  and remove members in the same statement, each announced with `ServerRoomMembershipChanged`
  (a removal also ends the account's voice in that room). `ClientAddRoomMember`,
  `ClientRemoveRoomMember` and `ClientLeaveRoom` are refused ("This room's members come from
  its access roles"), and so is an encrypted Role room ("Encrypted rooms cannot take their
  members from roles").
- Wire values: `ClientAdminSetRoomPermissions` 187, `ClientAdminFetchRoomPermissions` 188,
  `ServerAdminRoomPermissions` 189. The older never-sent placeholders `ClientChangeRoomPermissions`,
  `ServerRoomPermissions` and `ServerRoomPermissionsChange` stay unused.

## Room changes for room managers (protocol 31)

Room managers (holders of ManageRooms or ManageRoomMembers; admins hold both) list every room
with `ClientAdminListRooms`, also rooms they are not in, and so get no room events for those
(#73). Since protocol 31 the server also sends them `ServerAdminRoomChanged{roomId, change}`:

- To every session whose account holds ManageRooms or ManageRoomMembers, whether it is in the
  room or not, after a room is created (`Created`), edited (`Edited`), deleted (`Deleted`), or
  someone joins or leaves it (`Members`: adds, removals, leaves, a switch to Public, Role room
  changes, the member log of an encrypted room; not a new account joining every Public room as
  it signs up). The sessions' permissions follow role and admin
  changes, so an account that gains or loses them hears of the next change or stops hearing.
- After `ClientAdminSetRoomPermissions` changes a room's grants (`Permissions`), to those
  sessions and to every session of the room's members, since a member holding the room's
  EditRoom may show its Permissions page.
- It carries no room data. A client that keeps the list of every room fetches it again
  (`ClientAdminListRooms`); one that keeps the room's grants or shows its Permissions page
  fetches them (`ClientAdminFetchRoomPermissions`), so each recipient reads only what the server
  lets it read. A client fetches the list once more when a change arrives while a fetch is out,
  takes a deleted room off its lists at once, and closes an Edit form open on an edited room (as
  `ServerEditRoom` does for members).
- The event says neither who changed the grants nor what they were, and the requester of a
  change gets it like everyone, after its `ServerAdminRoomPermissions`. A Permissions page
  therefore fetches the grants on every event and compares: unchanged ones (its own save, an
  edit of the room) leave it alone, changed ones replace what it shows, with "Changed by another
  manager. Reloaded." when that drops unsaved changes. A save waits for every fetch of the
  room's grants that is out, whatever asked for it. A `ServerProtocolError` does not say which
  request it answers, so a page waiting for grants asks for them once more after one.
  `ClientAdminSetRoomPermissions` carries no expected version, so a save that crosses another
  one still replaces it; the event arriving before the save's own answer tells the page, which
  says so.
- The events members already get (`ServerEditRoom`, `ServerDeleteRoom`,
  `ServerRoomMembershipChanged`, a fresh `ServerListRooms`) are unchanged; a manager who is a
  member gets both.

## Registration (protocol 25)

Packages G1 (server), G2 (client and harness) and G3 (proof and documentation) of
[the roles and registration plan](plan/2026-11-18-roles-and-registration.md) (decisions
D7-D19). The rules in user terms are in
[rooms-and-accounts.md](rooms-and-accounts.md#registration), and `dev/registration-proof.sh`
(`./dev.sh live --registration`, part of CI) proves them end to end.

- **Handshake (D12, D13).** `ClientHello` → `ServerHello` → `ClientAuthRequest`, whose claims say
  `registering`, as in [every sign-in](#the-handshake-protocol-56). The server activates its
  transport, then runs the identity statement. A key that owns an account signs in with
  `ServerAuthSuccess` whatever the mode and `registering` say. A key without one gets an
  account at once only when the server is Open and `registering` is false, the key has an
  approved request, or it is `HAYCHAT_ADMIN_PUBLIC_KEY` (D15: never restricted, never pending,
  in every mode). Otherwise the answer is
  `ServerRegistrationRequired{mode, status, message}` (`status`: None 0, Pending 1, Declined 3
  with the approver's reason in `message`), sealed like every answer to a sign-in since
  protocol 46 ([above](#what-a-sign-in-shows-protocol-56); before that it was plaintext), and it
  leaves the client's keys active exactly as `ServerAuthSuccess` does. `registering` itself is
  sealed since protocol 56. The session is then registering: the server accepts only
  encrypted `ClientRegister` and `Ping` (a keepalive it never answers); anything else ends the
  session with a sealed `ServerProtocolError`, and a plaintext `ClientRegister` is refused. The
  invite code never travels in plaintext.
- **`ClientRegister{inviteCode, reason}`** (sealed; the name is the one the session signed in
  with, cleaned): `inviteCode` at most 64 bytes, read by `common.parseInviteCode` (spaces and dashes
  ignored, either case, O for 0, I and L for 1); empty only on an Open server, which then creates a
  plain account. `reason` 0..500 characters, needed (1..) when the code needs approval; clients
  leave that check to the server, since only it knows whether the code skips approval. One at a
  time.
  The client wipes the sealed packet's CBOR plaintext before freeing it, and the copies
  `cbor.marshal` outgrew while encoding it (#111). The server wipes the opened payload, and
  decodes the code and reason with `common.unmarshalSecretPayload` and wipes them when it frees
  them (#189); it passes on only the code's hash and the reason, whose copy for the database is
  wiped too (#197) and which the database then keeps in clear.
- **`ServerRegisterResponse{status, message, auth}`** (sealed): `Created` 0 (the session is
  authenticated now; `auth` holds the `ServerAuthSuccess` fields, and the `NetworkVoiceSession`,
  the new account's `ServerUserUpdated` and its presence follow as after a sign-in, with no
  second handshake), `Pending` 1 (a request
  waits; the session stays registering and gets `Created` or `Declined` when an approver
  decides), `Refused` 2 (`message` says why; the session stays registering), `Declined` 3 (an
  approver declined; the session is disconnected). A session gets 5 answers and a time (10
  minutes unless the operator says otherwise, `HAYCHAT_SIGN_UP_SECONDS`) before it is ended with `Refused` ("Too many sign-up attempts" or "Sign-up took too long");
  at most 64 sessions register at once, more get `ServerAuthFailure` "Too many sign-ups are in
  progress; try again later". Per-address limits (#105, no protocol change) answer in the same
  shapes: past an address's share of those sessions or its attempts, the session gets
  `ServerAuthFailure` "Too many sign-ups from your network; try again later" or "Too many
  sign-up attempts from your network; try again later" and a disconnect; a `ClientRegister`
  past its attempts or (Invite + approval) its requests gets `Refused` with that sentence or
  "Too many sign-up requests from your network; try again later" and stays registering
  ([server-configuration.md](server-configuration.md#sign-up-limits)). An invalid code is
  always "This invite code is not valid", whether it is unknown, revoked, expired or used up.
- **Modes (D7, D8):** `RegistrationMode` Open 1, InviteOnly 2, InviteApproval 3
  (`server_settings.registration_mode`, migrated as Open). `ClientAdminSetRegistrationMode{mode}`
  (admins) is answered by `ServerAdminActionResult{SetRegistrationMode 8}`; a change sends
  `ServerRegistrationMode{mode}` to every session. `ServerAuthSuccess.registrationMode` carries
  it at sign-in. `deploy/sql/set-registration-mode.sql` sets it without a client.
- **Invite codes (D9, D10):** 20 random bytes shown as 8 groups of 4 Crockford base32 symbols;
  the server stores only their sha256. `ClientCreateInvite{note, expiresInSeconds, maxUses,
  roleIds, roomId, skipApproval}` (CreateInvites; note ≤ 200 bytes, expiry 0 = never or ≤ 365
  days, uses 0 = unlimited or ≤ 1000) is answered by `ServerInviteCreated{invite, code}`, the
  only time the code is sent. Non-admins must set an expiry of at most 7 days, may not attach
  roles, a room or skip approval, and hold at most 25 usable codes. A room code targets an
  unencrypted Member or Admin invite room, and accounts it creates are restricted to it.
  `ClientListInvites` (every code for admins, one's own otherwise) → `ServerInviteList{invites}`;
  `ClientRevokeInvite{inviteId}` (admins any, others their own) → `ServerAdminActionResult
  {RevokeInvite 7, inviteId}`. A use is counted when a sign-up or a request is accepted.
  Deleting a room, or an edit that leaves it Public or Role, revokes the room's codes in the
  same statement (#164, no protocol change), and turning the room back later does not bring
  them back. The server then sends `ServerInviteList`, unasked, to every session that may list
  one of those codes: admins, and the CreateInvites holders who made them.
- **Requests (D14, D18):** in Invite + approval mode a valid code without skip approval makes a
  request (one per key). `ClientListRegistrationRequests{includeDecided}` (ApproveRegistrations)
  → `ServerRegistrationRequests{requests, pendingCount}`; an approver's client sends it after
  sign-in for the badge. `ClientDecideRegistration{id, approve, reason}` → `ServerAdminActionResult
  {DecideRegistration 9, requestId}`. A new request and every decision send
  `ServerRegistrationRequestUpdated{request, pendingCount}` to every approver session. Approval
  creates nothing: the key's next sign-in (or at once, a still-registering session of it)
  creates the account with the code's roles, room and restriction and the name it signs in
  with then. A room code's request cannot be approved once its room is deleted or is no longer
  an unencrypted Member or Admin invite room (`ServerProtocolError` "The room this invite was
  for is no longer available"; declining still works, #115). When that happens after the
  approval, the sign-in creates no account: the server declines the request itself with the
  reason "The room this invite was for is no longer available; ask for a new invite", so the
  applicant gets `ServerRegistrationRequired{status Declined}` or, still registering,
  `ServerRegisterResponse{Declined}` and is disconnected. Approvers get the declined request
  as `ServerRegistrationRequestUpdated`, as for an approver's decline, even when the applicant
  left before the server answered (#165).
- **Restricted accounts (D11, D17):** `UserSummary.isRestricted`. A restricted account never
  joins Public rooms automatically; only holders of ManageMembers in a room add it there
  ("Only a member manager can add this restricted account"). It sees, and exchanges direct
  messages with, only accounts it shares a room with and admins, and only those, admins and
  approvers see it: `ServerUserList`, `ServerUserPresence`, `ServerUserUpdated` and
  `ServerUserKeyChanged` are filtered per recipient, and a membership change involving a
  restricted account sends the affected sessions a fresh `ServerUserList`, one per session,
  including a room edit to Public or to Role access that adds accounts to a room with a
  restricted member (#104). A newly created account (any sign-up or Open sign-in, or a claimed
  keyless account) reaches every other session allowed to see it as a full `ServerUserUpdated`
  before its `ServerUserPresence` (#102), so clients add it with its restriction, identity key
  and roles. An account whose session ended before the server finished creating it is
  announced the same way, offline and without presence (#166). A refused direct
  message is "You no longer share a room with this person"; older history stays readable.
  Nothing tells an account it may not see from one that does not exist (#103, no protocol
  change): `ServerUserKeys` lists it in `missingUserIds`, and a direct message (plaintext or
  sealed), a direct message upload, direct history and a direct `ClientMarkRead` naming it get
  the same refusal as an unknown ID ("Unknown direct message recipient", "Unknown user").
  The restricted refusal is only for a peer the account already has a conversation with. Keys
  stay available for the accounts the server already shows the requester: those it may see,
  old conversation peers, the authors of room messages it can read (past the From join cut),
  whose signatures it must check, and, in an encrypted room whose member log it reads (as a
  member or a log manager), every account an entry names as actor or target and every current
  manager, since the client replays the log against pinned keys, plus the sender and forwarder
  of each room key envelope wrapped for it in a room it is a member of. `ServerUserKeyChanged`
  follows that same rule rather than the shared room rule (#190, no protocol change): every
  account that may fetch the key hears that it changed.
  `ClientAdminSetRestricted{userId, restricted}` (admins; never an admin) is answered by
  `ServerAdminActionResult{SetRestricted 10}` and `ServerAccountUpdated.isRestricted`; lifting
  it joins the Public rooms.
- **Invite links (D19, client only):** `haychat://HOST:PORT/invite/CODE?key=SERVER_PUBLIC_KEY_HEX`
  (and `haychat://HOST:PORT/join[?key=…]`), built by the client next to a new code. The client
  pins the link's key for the address (refusing a key that differs from an existing pin),
  connects with `registering` set and fills in the code, and signs up only when the user asks.
  Nothing about links is on the wire.
- Wire values: `ServerRegistrationRequired` 190, `ClientAdminSetRegistrationMode` 191,
  `ServerRegistrationMode` 192, `ClientCreateInvite` 193, `ServerInviteCreated` 194,
  `ClientListInvites` 195, `ServerInviteList` 196, `ClientRevokeInvite` 197,
  `ClientListRegistrationRequests` 198, `ServerRegistrationRequests` 199,
  `ClientDecideRegistration` 200, `ServerRegistrationRequestUpdated` 201,
  `ClientAdminSetRestricted` 202; `ClientRegister` 14 and `ServerRegisterResponse` 15 keep theirs.

## Account encryption keys (protocol 16)

The first part of end-to-end encryption ([plan/e2ee-design.md](plan/e2ee-design.md), sections
2 and 3). Protocol 17 encrypts direct messages with these keys
([below](#encrypted-direct-messages-protocol-17)).

- **Publishing.** Every profile has one X25519 encryption key in its `config.json` (and since
  protocol 39 an ML-KEM-768 key beside it, [below](#encryption-key-bundle-version-2-protocol-39)),
  signed by its identity key ([client configuration](client-configuration.md#keys)). After
  `ServerAuthSuccess` the client sends the bundle (`ClientPublishEncryptionKey`: the key,
  `createdAt`, the signature) once per session. The server verifies the signature against the
  session's own identity key and refuses anything else ("Invalid encryption key"), so an account
  can only publish a key it signed. It stores one bundle per account (`user_encryption_keys`):
  the same bundle again changes nothing, and a first or different one is announced to every
  session as `ServerUserKeyChanged`.
- **Fetching.** `ServerUserList` and `ServerUserUpdated` carry each account's identity key and
  whether it has a bundle (`UserSummary.encryptionKey` since protocol 43). `ClientFetchUserKeys`
  asks for 1 to 64 distinct accounts' bundles; `ServerUserKeys` answers with the bundles and the
  IDs that have none, since protocol 43 with those that have only a version 1 bundle apart
  (`outdatedUserIds`). Since #103 (no protocol change) an account the requester may not see is
  listed in `missingUserIds`, exactly like an ID with no account: see
  [Restricted accounts](#registration-protocol-25).
- **Pinning.** The client checks every bundle's signature against the bundle's identity key and
  that identity key against its pin. The first bundle it sees for an account is pinned,
  unverified, in the per-server [key store](client-configuration.md#key-store). Another identity
  key later is a hard "key changed" state that blocks encryption to that account until the user
  verifies or trusts the new key. A newer encryption key under the same identity key is accepted.
  Until protocol 50 the client said so and took the verified mark away; since then it stays, because
  the mark belongs to the identity key, which signed the new one. An older encryption key, or one
  that does not verify, is refused and the pin stays.
- **Verification.** Two people compare a safety number (12 groups of 5 digits, the same for both
  and on every server) from **Verify encryption…** in the account's menu; see the
  [user guide](user-guide.md#encryption-keys).

Since protocol 39 the bundle also carries an ML-KEM-768 key
([below](#encryption-key-bundle-version-2-protocol-39)), and since protocol 50 it belongs to a device
and is signed for one server ([below](#several-devices-per-account-protocol-50)).

### Encryption key bundle version 2 (protocol 39)

The second part of the post-quantum plan ([plan/2026-12-04-post-quantum.md](plan/2026-12-04-post-quantum.md),
section 4, #246). Every account publishes an ML-KEM-768 public key next to its X25519 key, so a
later protocol can wrap message keys with both (hybrid). Protocol 40 does: see
[Sealed envelope version 2](#sealed-envelope-version-2-protocol-40).

- **The bundle.** One signature covers both keys: `"haychat-e2ee-encryption-key-v2" ‖ identity
  key (32) ‖ X25519 key (32) ‖ kemAlgorithm (1 byte, 1 = ML-KEM-768) ‖ ML-KEM public key (1184) ‖
  createdAt (u64 LE)`, signed with Ed25519 by the identity key (the layout is at the top of
  `common/e2ee.odin`). `ClientPublishEncryptionKey` and `UserKeyBundle` gain `kemAlgorithm` and
  `kemPublicKey` (a CBOR byte string of 1184 bytes); a published bundle is 1360 bytes of CBOR, a
  fetched one 1420 (146 and 206 before).
- **Publishing.** The server verifies the version 2 signature against the session's identity
  key, checks the ML-KEM key's encoding (FIPS 203's modulus check) and refuses a bundle without
  an ML-KEM key, with an unknown algorithm or with a bad key ("Invalid encryption key"). Schema
  migration 21 adds `user_encryption_keys.kem_algorithm` and `kem_public_key` (both NULL, or
  algorithm 1 and 1184 bytes). A bundle that differs only in its ML-KEM key replaces the stored
  one and is announced like any other change.
- **Version 1 is no key.** A row without an ML-KEM key (published before protocol 39) is never
  served, and nothing is sealed to its account (protocol 40, PQ1), until its client signs in
  with protocol 39 or newer and publishes a version 2 bundle. Until protocol 43 such an account
  was listed like one with no bundle; now the server names it as outdated, and clients say that
  it needs to update ([below](#key-digests-and-outdated-accounts-protocol-43)). Clients of
  protocol 38 or older cannot connect at all (the version check).
- **Making the key.** Each profile keeps a 64-byte ML-KEM seed (`encryption_kem_seed`,
  [client configuration](client-configuration.md#keys)). A profile without one makes it at
  start, keeps its X25519 key and signs a version 2 bundle with a newer `createdAt`.
- **Pinning.** The [key store](client-configuration.md#key-store) (since format 5) pins the ML-KEM
  key's algorithm and SHA-256, not the key; the key itself is kept in memory only, taken from
  `ServerUserKeys` once its digest matches the pin. A version 2 bundle with the pinned identity
  and X25519 keys and a newer `createdAt` upgrades a version 1 pin and keeps it verified. Another
  ML-KEM key under the same keys follows the encryption key rules (newer: accepted; not newer:
  refused). A pin with an ML-KEM key never goes back to a
  bundle without one. The safety number covers the identity key only and does not change.
- **Refilling the keys.** The pins name the ML-KEM keys only by digest, so a client has to
  fetch them again after a start. Until protocol 43 it fetched the bundle of every pinned
  account at every sign-in, about 1.4 KB each; now it compares digests at sign-in and fetches a
  bundle when it differs or when its key is needed.

### Key digests and outdated accounts (protocol 43)

A client with 1000 pinned accounts downloaded 1.4 MB of bundles at every sign-in, nearly all of
which it already had (#259). It now asks for their digests, and loads a key when it is about to
seal something to its account.

- **The digest** of a version 2 bundle is `SHA-256("haychat-e2ee-key-digest-v1" ‖ identity key
  (32) ‖ X25519 key (32) ‖ kemAlgorithm (1) ‖ SHA-256(ML-KEM key) (32) ‖ createdAt (u64 LE))`
  (`common.encryptionKeyBundleDigest`, 131 bytes of input). It covers every field the bundle's
  signature covers, but takes the ML-KEM key by its own SHA-256 instead of whole: that hash is
  what a pin holds, so a client can compute the digest from its key store, and format 5 needed
  no change. (A hash of the signed bytes themselves could not be compared with a pin.)
- **At sign-in** the client sends `ClientFetchUserKeyDigests` with every account it has pinned
  on that server, 1 to 64 distinct IDs per request. `ServerUserKeyDigests` answers with
  `digests` (`userId`, `digest`; until protocol 50 also `createdAt`), `missingUserIds` and
  `outdatedUserIds`; every requested ID is in exactly one of them. The client hashes what it
  **pinned**; since protocol 50 that is the
  [digest of the account](#several-devices-per-account-protocol-50). A match means the bundle is
  not fetched; a different digest fetches it at once (`ClientFetchUserKeys`), so a changed key is
  still noticed at sign-in.
- **Refused or unanswered requests** (#285). A refusal (`ServerProtocolError`) does not name the
  request, so every bundle and digest request on its way counts as failed, and so does one without
  an answer for 20 seconds. The client sends what it still needs again after 2, 5, 15, 30 and then
  every 60 seconds, each pause lengthened by a random part of up to half of it, in batches as
  before, and nothing in between, whoever asks. The user list, which the server sends unasked when
  its database is back, or another message of the user's brings the next try forward, but never
  closer than 2 seconds to the last failure. An account in `missingUserIds` or `outdatedUserIds` is
  answered and not asked for again. The same pauses apply to a refused `ClientFetchRoomLog`,
  `ClientFetchRoomKeys` and `ClientRoomKeyEnvelope`, but without a time limit: the client waits for
  the server's answer or refusal, or for the end of the session.
- **Same rules as the bundles.** The two requests share the limit, the validity check, the
  refusal ("Invalid user key request") and the SQL statement that decides which accounts the
  requester may see; only the last columns differ. An account it may not see is in
  `missingUserIds` of both (#103), so a digest shows nothing a bundle fetch would not.
- **Keys are loaded when they are needed:** when a direct conversation is opened or written to,
  when a client seals a sender chain, a forward or a key answer for an encrypted room, and when
  it makes a voice key. Until its ML-KEM key is in memory a pinned account reads as pending, and
  every path that seals fetches a pending account and waits for the answer before it seals. A
  member is left out of an envelope only when there is no key to trust for it (no version 2
  bundle, or a changed or invalid key), never because its key was not loaded yet.
- **What a digest cannot do.** It is not signed, so it is only the server's word. The client
  decides from it whether to fetch a bundle and nothing else: a digest never changes or adds a
  pin, never loads a key, and never clears a key change or an invalid key it already found (for
  those the bundle is always fetched). Encryption uses the pin and a fetched bundle that
  verifies against it, as before. "No bundle" is just as unsigned: whether it comes in a digest
  answer, in `ServerUserKeys` or in the user list, it does not replace a key change or an
  invalid key either, and a digest answer that says it for such an account makes the client
  fetch the bundle. Without that rule "no bundle", followed by the expected digest, would have
  cleared the warning. Only a bundle that verifies against the pin, or the user trusting the new
  key, does. When the user list says it for a pinned account, the client asks for the bundle, and
  calls the key missing only after that answer or the one to its digest request (#445). The answer
  with the bundle also has the device lists that say why there is no key, and a digest answer never
  calls the bundle of an account with lists missing. **A lying server** can answer with the
  digest the client expects and so hide that an account's key changed, or name a different one and
  cause a needless download. The hidden change shows as soon as the bundle is next fetched: before
  anything is sealed to the account, unless the client still has the pinned key in memory from
  before a reconnect. Whatever is sealed meanwhile goes to the pinned keys and nobody else, and the
  server could always hold back a new bundle by sending the old one.
- **Outdated accounts (#260).** An account whose client has not signed in since protocol 39 has
  only a version 1 bundle. `ServerUserKeys` and `ServerUserKeyDigests` list it in
  `outdatedUserIds`, and `UserSummary.encryptionKey` is `Outdated`. The client says "<name>
  needs to update HayChat before you can send encrypted messages", without the warning colours
  and the **key problem** badge of a key the server withholds. Encryption stays blocked in both
  cases, and both end when the account publishes a version 2 bundle (`ServerUserKeyChanged`).
- **What "outdated" cannot hide.** This too is the server's word, so a server that withholds a
  key can use it to make that look harmless. The client believes it only where it can be true:
  for an account it never pinned, or pinned from a version 1 bundle. A pin made from a version 2
  bundle proves that the account has updated, so for it the answer still reads "The server is
  not providing <name>'s key", with the warning. Like "no bundle", "outdated" never replaces a
  key change or an invalid key, and the **Verify encryption…** dialog of a pinned account keeps
  showing its safety number and whether it is verified. What remains: for an account never
  pinned, or pinned before protocol 39 and not since, a server that withholds a version 2 bundle
  can make the client ask for an update instead of showing the warning. It gains no more than
  that: the account still gets nothing encrypted, and nothing goes out unencrypted without the
  user's switch.

Measurements are in [e2ee-measurements.md](e2ee-measurements.md#sign-in-with-pinned-contacts-protocol-43).

### Several devices per account (protocol 50)

The server's part of #86 ([plan/2026-12-24-multi-device.md](plan/2026-12-24-multi-device.md),
sections 5, 6 and 10). An account stays its identity key, here called the **account key**. Each
computer is a **device** with an Ed25519 key of its own, and lists that the account key signs say
which devices an account has. The first device's key is the account key itself, so an account that
has never had another device looks as it always did.

**An account with a passphrase** (#86) has the account key on none of its computers in the clear, only
locked (`account.dat`, [client-configuration.md](client-configuration.md#accountdat)). No packet and
no column says so. The computers give each other the locked key in
[messages of their own](#messages-between-an-accounts-own-computers-protocol-59). The computer that used the account key as its own signs a list with a new key added
and the account key removed, both with the same second, and signs in with the new key. That second is
how others tell it from a removal: when exactly one device was added in the second in which the
account key was removed, it takes the account key's place (`common.deviceAfterAccountKey`). Contacts
read that in one line of the conversation, and not that a device was added and another one removed. The
line does not say that it is the same computer, because whoever has the account key in the clear can
sign that too (#453). A client therefore gives no other device that second. The list that says for the
first time that the account key was removed decides which device that is, and a client keeps the answer
(`account_key_successor`): somebody who has the account key can sign a later list with an earlier
removal and a device of their own in that second, and that one is a device that was added.

Servers take lists since protocol 57. The versions before it built the parts one by one: messages
know devices since [protocol 54](#messages-from-several-devices-protocol-54), rooms and voice since
[protocol 55](#rooms-and-voice-with-several-devices-protocol-55).

**Signing in.** `ClientIdentityPayload.clientDeviceKey` (until protocol 55 in `ClientHello`) is the
device's key. It signs the identity, whose `claims` name the account. `registering` is as before
protocol 50. `renameAccount` asks the server to give the account the identity's `nickname`. Without it, an account that has a name keeps
it, and `ServerAuthSuccess.nickname` says which one that is. So two devices with different display
names no longer rename the account back and forth. A client sets it when the user has changed the
name on that device since the last sign-in; one that is the account's only device may always set it.

The server looks up the account by its key and then the device. Every answer is sealed:

| The device | Answer |
| --- | --- |
| counts for the account, or there is no account and it is the account key | `ServerAuthSuccess`, or `ServerRegistrationRequired`, as before |
| is not known for this account key, whether the account exists or not | `ServerDeviceListRequired`: the client sends the account's lists |
| was removed by a list | `ServerDeviceRefused` Removed, with the account's newest lists, so that the client can check it |
| is active, but five others come before it | `ServerDeviceRefused` TooManyDevices, with the newest lists |

After `ServerDeviceListRequired` the session may send only `ClientStoreDeviceLists`, at most 3 times
and within a minute, without a bundle, and it counts as a
[registering session](#registration-protocol-25) for every limit. The lists have to be the
account's own. If they are not enough, the answer is `ServerDeviceListRequired` again, and after the
last one `ServerDeviceRefused` NotListed. That is one answer for every case, so nobody learns with a
public key alone whether an account exists. With enough of them, a known account is signed in, and a
new one is created or has to register; its lists are stored with it. If one of them does not fit
(64 devices), what was stored decides, and a new account without this device is not made.

The lists for a known account are stored *before* the server decides about the device, and stay
stored when the device is not let in. That is harmless. The account key signed them, so they say
only what the account's owner said, and anybody who can see the account may bring them after a
sign-in, too. A removal in them has to count from the moment the server knows it, whoever brings it.
Old lists change nothing, and the sender learns nothing: the answer is the same one, and the lists
that the server has are only in a refusal for a device that they name.

**The sign-in number** finds copies of a profile directory, which have the same keys. The server
counts each device's sign-ins. `ServerAuthSuccess.device.number` is this one's, and `confirmed` is
the highest one that this device key has confirmed. The client stores the number and then confirms
it (`ClientConfirmSignIn`, no answer). If `confirmed` is higher than what the client has stored,
somebody else has used the key in between, and the client stores and confirms nothing
(`common.signInNumberToConfirm`). A session can confirm once. A thief can copy the number too, and a
server can claim any, so a client must do nothing drastic because of it. For now it writes a line to
its log. A client whose key store cannot be written stores nothing, so it confirms nothing either.

**Storing and fetching lists.** `ClientStoreDeviceLists` brings 1 to 4 lists of one account. Anybody
who can see the account may send it, because the account key signed them; the server checks every
signature, and takes 10 of these packets a minute from a session. `ClientFetchDeviceLists` asks for
1 to 16 lists of an account by name, 60 times at once and then once a second. Past either limit the
answer is "Too many device lists. Try again in a minute." `ServerDeviceLists` answers both: `result`
is Fetched 0, Stored 1, NothingNew 2 (the server's lists say all of it already, which for a client's
own change means that it is done), Full 3 (the account has had 64 devices or has 256 lists) or
Unknown 4 (no such account, or one the requester may not see), and `lists` are the ones asked for,
or the account's newest ones that were not in the request. A list that removes an active device is
always stored, whatever the limits say and whoever is banned.

When a list was stored, the sessions of devices that no longer count end (`ServerDeviceRefused`), the
bundles of those devices and of those that do not name every known removal are deleted, and everybody
who can see the account gets `ServerUserDevicesChanged{userId}` and fetches its keys.

**Which of them are online** (protocol 57). When a device of an account with several signs in or
its last session ends, every session of that account gets `ServerAccountDevices{devices}`: of each
device that was not removed `deviceKey`, `lastSeenDay` (days since 1 January 1970 in UTC, 0 if it
was never here) and `isOnline`. Nobody else gets it. The client shows it in Settings → Devices, and
asks a device that has just come for the room keys of its own account that it lacks. It takes no
device from there: which ones there are is what the signed lists say.

With `hasBundle`, the packet also carries the bundle of a device that is active in these lists, for
the session's own account. The server stores the lists and then the bundle in one transaction. An
account that gets a new device key, which is what locking it does, thereby has no moment without a
key that contacts may encrypt for.

**Key bundles, version 3.** The same two keys and `createdAt` as in version 2, but signed by the
device in the wrapper for everything a device signs (`common/device_signature.odin`, domain
`"haychat-e2ee-encryption-key-v3"`): the signature covers the account key, the device, the names of
the newest lists the device knew (`deviceLists`, at most 4 names of 16 bytes) and the **server's
key**. So a bundle is good on one server only, and a client signs one for each. `deviceTag` (8 bytes)
says which device it is.

- The server stores one bundle for each device (`user_encryption_keys.device_id`). It refuses a
  bundle whose lists it does not know or that lack a removal it knows ("This encryption key does not
  name the newest device lists"), and one with a key that another *active* device of the account has
  ("This encryption key belongs to another device").
- It also refuses other keys than the device has if their `createdAt` is not later ("This device has
  a newer encryption key on this server"). Contacts refuse them as well, so nobody could write to
  the device any more. Signed again as of now the keys are fine. A client does that, once a session,
  only after the user said that there is no other copy of the profile. Otherwise it becomes a device
  of its own. A stored bundle without an ML-KEM key (from before protocol 39) never stands in the
  way, because nobody gets it. The *same* keys with an earlier `createdAt`
  change nothing, and nobody hears of them: that is a second copy of a profile, and what the
  contacts have is right for both.
- A device may change its bundle 10 times at once and then once a minute
  (`ENCRYPTION_KEY_CHANGES_MAX`, in memory; "Too many encryption key changes; try again in a
  minute"). It counts for the device that signed the bundle, whether it comes in
  `ClientPublishEncryptionKey` or with lists, and only if it is stored. When a list makes the
  server delete bundles, every device of the account gets one change back, because it has to publish
  again. Lists are stored also when the bundle that came with them has to wait.
- `ServerUserKeys` carries the bundles of all devices that count, and in `deviceLists` the lists that
  they name and the account's newest ones, at most 16.
- Version 2 bundles that clients published before protocol 50 stay and are served as they are
  (`bundleVersion` 2, no device), until the client's next sign-in replaces them. They count as the
  account key's device. Clients accept both.
- `user_encryption_keys.updated_at` moves only when one of the two keys changed, not for a new
  signature. Wraps stored before it count as made for an older key
  ([below](#rejecting-a-key-envelope-protocol-34)), and the first sign-in after the upgrade signs
  every bundle again.

**The digest** at sign-in covers the whole account now: `SHA-256("haychat-e2ee-key-digest-v2" ‖
account key (32) ‖ number of merged devices (u16) ‖ each device's key, addedAt and removedAt (48) ‖
number of bundles (u8) ‖ each bundle's version 1 digest (32))`, with the devices, and the bundles of
those that count, in ascending order of the device key (`common.accountKeyDigest`). In a bundle's
version 1 digest the device's key takes the place of the identity key. For an account without a list
the number of devices is 0 and there is one bundle. `UserKeyDigest` no longer names `createdAt`,
since there is one for each device, so the same keys signed again cost each contact one fetch, once.

**What a client makes of all this** (`client/keystore_pins.odin`, `client/e2ee_devices.odin`). It
pins the account key, the merged devices and one bundle for each device in the
[key store](client-configuration.md#key-store).

- **The verified mark belongs to the account key.** A new device, a removed one and a new encryption
  key are all signed by it, or by a device that it signed for. They change nothing about the mark,
  and the client says nothing about them.
- **Every device's bundles only go forward.** Other keys than the pinned ones of the same device,
  with a `createdAt` that is not later, are refused.
- **A removal is final.** The device's keys are dropped, and another device's bundle is used only if
  its signature names lists that contain every removal the client knows.
- **A list that is named but missing is waited for.** A server that keeps a list back can thereby
  stop messages to the account, but cannot hide a removal. The client asks for the list by its name,
  seals nothing to the account until it has the list or knows that the device which named it is
  removed, and remembers the wait and that device in the key store. Direct messages wait in their
  queue, without the choice to send them unencrypted; a room's or a call's key leaves the account
  out until then.
- **Lists are shared between servers.** They are signed by the account key, which is the same
  everywhere, so what one server says about a contact counts for the pins of that account key on
  all. A server whose answer lacks one of the newest lists gets it (`ClientStoreDeviceLists`, at most
  4 lists every 6 seconds).
- **`ServerDeviceRefused`** ends the connection for good: the client shows the reason and does not
  sign in again until the user asks.

A client is its account's only device so far: it makes no lists, answers `ServerDeviceListRequired`
like a refusal, and its device key is its account key.

### Sealed envelope version 2 (protocol 40)

Since protocol 49 clients seal [version 3](#named-keys-and-envelope-version-3-protocol-49) and
the server takes nothing older. What follows still holds for stored envelopes and, except for the
points listed there, for version 3.

The third part of the post-quantum plan ([plan/2026-12-04-post-quantum.md](plan/2026-12-04-post-quantum.md),
sections 2 and 5, #247). Message keys are now wrapped with ML-KEM-768 and X25519 together, so a
recording of today's traffic stays closed to a later quantum computer unless both break.

- **Layout.** A version 2 envelope is a signed **core** followed by one **wrap** per recipient
  (byte for byte at the top of `common/e2ee.odin`). The core is `version 2 ‖ kind ‖
  kemAlgorithm (1) ‖ ephemeral X25519 key (32) ‖ wrapCount (u16) ‖ directory ‖ nonce (24) ‖
  ciphertextLength (u32) ‖ ciphertext ‖ signature (64)`; the directory names, for each wrap in
  order, its recipient's user ID and the SHA-256 of the whole wrap, and the Ed25519 signature
  (domain `"haychat-e2ee-envelope-v2"`) covers the AAD and the core, so every wrap is bound to
  it. A wrap is `recipient user ID (8) ‖ ML-KEM-768 ciphertext (1088) ‖ wrapped message key
  (48)`, 1144 bytes.
- **The wrap key** is HKDF-SHA256 with `ikm = ss_mlkem ‖ ss_x25519`, `salt = ephemeral key ‖
  recipient's X25519 key` and `info = "haychat-e2ee-wrap-v2" ‖ kind ‖ kemAlgorithm ‖
  SHA-256(ML-KEM ciphertext) ‖ SHA-256(recipient's ML-KEM key) ‖ AAD`. The message key it
  wraps seals the body with XChaCha20-Poly1305 as in version 1.
- **Who gets a wrap (PQ1).** Clients seal only to members whose **pin** has an ML-KEM key
  that is in memory. Since protocol 43 the sealing client first fetches the keys that are not
  ([above](#key-digests-and-outdated-accounts-protocol-43)). A member whose account has no
  version 2 bundle gets no wrap and no X25519-only wrap either: it asks for the key later through
  the existing paths (a missing chain, `ClientRequestRoomKey`, `ClientRequestVoiceKey`), and a
  direct message to such a peer waits or offers the plaintext switch as for a peer without a key.
- **Server checks.** The router runs the structure check (`checkEnvelopeV2Structure`: version,
  kind, algorithm, sizes, one wrap per directory entry in order, each wrap's user ID and
  SHA-256 against its entry) and the signature checks it ran before; the server never runs
  ML-KEM. It refuses version 1 uploads with the refusals it already had for a bad envelope.
  Limits: a direct message envelope (two wraps, whole) at most 16 KiB, a core at most 12 KiB,
  a whole envelope at most 128 KiB (100 wraps is 118 801 bytes for a SenderKey distribution).
- **Split delivery (PQ2).** A SenderKey distribution or forward is stored as its core in
  `room_key_envelopes.envelope` and its wraps in `room_key_envelope_wraps(envelope_id,
  user_id, wrap)` (migration 22). `ServerRoomKeyEnvelope` and `ServerRoomKeys` carry the core
  in `envelope` and the recipient's own wrap in `wrap`; a version 1 row has no wraps and is
  served whole with an empty `wrap`. `ClientRejectRoomKeyEnvelope` also deletes the
  requester's wrap row. Voice keys stay in router memory: each participant gets
  `ServerVoiceKey` with the core and its own wrap (empty when the key names none). Direct
  messages and their sealed edits are stored and delivered whole: both sides hold a wrap.
- **Sizes.** One recipient downloads `1545 + 40n` bytes of an n-wrap SenderKey or VoiceKey
  envelope (version 1: `400 + 56n` of the whole envelope); a direct message envelope grows from
  about 0.5 KB to 2.8 KB. Measurements are in [e2ee-measurements.md](e2ee-measurements.md#q3-envelope-v2).
- **History.** Envelopes stored before protocol 40 stay version 1 and keep opening; nothing
  re-seals them. An operator who does not want to keep them can delete them with
  [`deploy/sql/delete-v1-history.sql`](../deploy/sql/delete-v1-history.sql) (#257): version 1
  direct messages, and the sealed room messages whose chain has no envelope left once the
  version 1 `room_key_envelopes` are gone, become tombstones with no deleter and no signature,
  so clients show "Removed by the server"; sealed edits of the same age go, their IDs reserved
  as after any delete ([deploy/README.md](../deploy/README.md#deleting-encrypted-history-from-before-protocol-40)).

### Named keys and envelope version 3 (protocol 49)

Package F0 of the forward secrecy plan
([plan/2026-12-24-forward-secrecy.md](plan/2026-12-24-forward-secrecy.md), section 7.1, #85). A
contact who makes a new encryption key can no longer be sent messages sealed to the old one: every
wrap names the key it was made for, and the server refuses an outdated name.

- **Key ID.** An encryption key is named by the first 8 bytes of `SHA-256("haychat-e2ee-key-id-v1"
  ‖ X25519 public key ‖ SHA-256(ML-KEM-768 public key))` (`encryptionKeyID`). A client computes it
  from its pin, the server has it as the generated column `user_encryption_keys.key_id`. It names
  the keys, not the bundle: the same keys signed again with a newer `createdAt` keep their ID.
- **Envelope layout.** Version 3 keeps version 2's core and wraps (above) with four changes. A
  wrap starts with `recipient user ID (8) ‖ key ID (8)` and is 1152 bytes long. The wraps are in
  ascending order of the two, no pair twice. The core has a 32-byte root in place of the
  directory: the RFC 9162 hash tree over all wraps (leaf `SHA-256(0x00 ‖ wrap)`, node
  `SHA-256(0x01 ‖ left ‖ right)`). After the root comes the key commitment. The core is `version 3 ‖
  kind ‖ kemAlgorithm ‖ ephemeral X25519 key (32) ‖ wrapCount (u16) ‖ root (32) ‖ key
  commitment (32) ‖ nonce (24) ‖ ciphertextLength (u32) ‖ ciphertext ‖ signature (64)`, signed
  under `"haychat-e2ee-envelope-v3"`. The wrap keys are derived as in version 2, with its label.
  Neither the format nor the server's check needs an account to have one key only: since protocol
  50 it has [one for each device](#several-devices-per-account-protocol-50).
- **Key commitment.** `HKDF-SHA256(ikm = message key, no salt, info =
  "haychat-e2ee-key-commitment-v1")`, 32 bytes, inside the signed bytes. XChaCha20-Poly1305 alone
  does not bind a ciphertext to one key, so whoever holds a message key compares it with the
  commitment before opening the body and refuses the message if they differ. All readers of one
  signed message therefore read the same text, and so does anyone who is given its key later.
- **Room messages.** `SealedRoomMessage` version 2 has the commitment to its own message key after
  the index (`version 2 ‖ epoch ‖ chainId ‖ index ‖ key commitment (32) ‖ nonce ‖ length ‖
  ciphertext ‖ signature`; the label stays `"haychat-room-message-v1"`), because one chain travels
  in several envelopes. The server takes only version 2. File keys and hashes are inside the sealed
  text; voice and video frames are not kept. Neither needs a commitment of its own.
- **Split delivery.** Room keys and voice keys still go out as the core and the recipient's own
  wrap, now with `wrapPosition` (an unsigned integer from 0) and `wrapPath` (one byte string: the
  32-byte hashes from the wrap's leaf to the root, the leaf's neighbour first, at most 224 bytes
  for 100 wraps, 288 for the 500 that protocol 55 allows). The recipient checks the signature, the
  kind, the path and then the commitment. A path of any other length than the position and
  `wrapCount` ask for is refused. The server stores the leaf hashes
  (`room_key_envelopes.wrap_hashes`) and each wrap's `position` and `key_id`
  (`room_key_envelope_wraps`), so a rejected wrap can be deleted and the other paths stay right.
  Direct messages travel whole, and the recipient computes the root; since
  [protocol 54](#messages-from-several-devices-protocol-54) they are split in the same way.
- **Server checks.** The router checks the structure and the root without any key
  (`checkEnvelopeV3Structure`) and refuses versions 1 and 2. The statement that stores a direct
  message, a direct message edit, a chain, an answer to a key request or a forward stores nothing
  unless every wrap names a current key of its account, the sender's own included. Since protocol
  50 the current keys are those of all the account's devices, and a removed device's key goes in
  the transaction that stores the removal. A stored wrap counts as "this member already holds the
  chain" only if it names a current key.
- **`ServerSealRefused`** is the answer then. It names a direct message or an edit (the edit's own
  ID) by `clientMessageId`, or else a chain by `roomId`, `epoch` and `chainId`, and in `userIds`
  the accounts with an outdated name, ascending. The client fetches their bundles and decides by
  the rules it always follows:

  | What the fetch brings | What the client does |
  | --- | --- |
  | A newer bundle it accepts, or the pinned one again | Seals the same message (same client message ID), edit or chain again |
  | A bundle it refuses, or none | A direct message or edit goes back to where it was typed, with the reason. A chain goes out without a wrap for that member, and the room says so |
  | Its own account was named | Publishes its own bundle again and seals again |

  There are three tries for each message and edit (`SEAL_TRIES_MAX`). After that it goes back too.
  While it waits, a message keeps its place in the queue, also over a lost connection. A refused
  answer to a key request or forward is dropped after three tries, and the other side asks again.
- **A refused chain** counts the tries for each account. One named for the third time, or named at
  all once the chain was sealed nine times, gets no wrap in the next envelope and asks for the key
  later, so one member cannot stop a room. The sender's own account always gets its wrap, because
  the messages wait for the sender's own copy of the envelope to come back. While the server keeps
  refusing that one (two profiles of one account that publish different keys can use up the
  allowance below, and since protocol 50 the older key of the two is refused), the chain waits a
  minute, publishes the bundle and is sealed again, at most twice. Then the messages go back to
  where they were typed, with the reason.
- **Opening.** The wrap's key ID says which key opens it, and no other is tried. A wrap for a key
  that this profile does not have is a failure of its own: a direct message reads "This message was
  sealed to a key this device no longer has.", a room key is asked for from its sender, and a voice
  key is asked for once more. Such a room key is **not** rejected at the server
  ([below](#rejecting-a-key-envelope-protocol-34)), since another copy of the profile may have the
  key.
- **Voice keys** stay in router memory, and the router does not know the accounts' keys, so an
  outdated wrap is not refused there. Instead, every participant makes a new voice key when the
  encryption key (its ID) of another participant changes, at most once every 10 seconds; since
  protocol 55 that is the key of any of their devices, a first usable one included. A voice
  key is never stored, so a listener refuses one in an older envelope (`openVoiceKey`).
- **Publishing.** An account (since protocol 50 each of its devices) may change its encryption key
  10 times, and gets one change back per minute (`ENCRYPTION_KEY_CHANGES_MAX`, in memory). The
  bundle a client publishes again at every sign-in costs nothing. Past that the server refuses
  with "Too many encryption key changes; try again in a minute", and the client publishes again a
  minute later by itself.
- **Sizes.** A short direct message is 2769 bytes, as in version 2 (since protocol 54 a device
  downloads 1,651 of them). A recipient downloads at most
  `1617 + 32 × ⌈log2 n⌉` bytes of an envelope with n wraps: 1841 for 100, where version 2 had
  5545. A short room message grows from 393 to 425 bytes. Measurements are in
  [e2ee-measurements.md](e2ee-measurements.md#f0-envelope-v3).
- **History.** Nothing stored is sealed again. Version 1 and 2 envelopes name no key; they open
  with the profile's own key, as before. They and version 1 room messages have no commitment.

  That a *new* message has one is enforced by the server only: it takes nothing but version 3
  envelopes and version 2 room messages, while a client that gets an older version cannot tell
  whether it is history, and opens it. "All readers of one message read the same text" therefore
  holds for every message with a commitment, and for new messages in general as long as the server
  keeps to the rule. A report of a message in an old version proves that the sender signed exactly
  these bytes, and that the text shown is one that the disclosed key opens. It does not prove that
  another reader's key opens the same text. If two keys open them, only the sender can have made
  them that way: nobody else can sign for that sender. So nobody can be blamed for words that
  somebody else put there.

### Messages from several devices (protocol 54)

Package MD3 of #86 ([plan/2026-12-24-multi-device.md](plan/2026-12-24-multi-device.md), sections
5.4, 5.5, 7.2 and 18.4). Every device of an account writes, edits and deletes, and every device of
both sides reads direct messages. For an account with one device only the signatures and the size of
a download change. Room keys, voice keys and the member log followed with
[protocol 55](#rooms-and-voice-with-several-devices-protocol-55).

**The device signs.** What the account key signed until now (a message, encrypted or not, an edit,
an author's delete), the device signs, in the wrapper for everything a device signs
(`common/device_signature.odin`): the account key and the names of the newest device lists that the
device knows come before the bytes that were signed before, which stay the same. Beside every such
signature travels its `signer` (`common/message_signer.odin`), a byte string:

| `signer` | Who signed |
| --- | --- |
| Empty | The account key, without the wrapper: everything from before protocol 54. Also a moderator's delete, which has no signature. |
| `deviceTag (8) ‖ n × list name (16)`, n from 0 to 4 | The device with this tag, which knew these lists |

In a packet it is a CBOR byte string under tag 240 (`MESSAGE_SIGNER_CBOR_TAG`), a number that IANA's
registry has not given to anybody. A length that no `signer` has is refused with the packet, and a
value without the tag counts as an empty `signer`.

It is not signed itself, but nobody can change it unnoticed: the names are inside the wrapper, and
another tag names another key. An account without a list signs with its account key and n = 0, so
its messages carry 8 bytes more.

**What the server checks.** The signature must be the session's device's
(`messageSignerKeyOfDevice`); an empty `signer` is refused like a bad signature. The statement that
stores the message then asks whether the device still counts, so nothing of a device that is removed
meanwhile is stored, and whether the server has every list that is named. If not, or if none is
named although the account has some, the answer is "Unknown device list" (with the message's
number for an edit or a delete). The client gives the text back at once, says why, and asks for its
account's keys: the answer brings the lists it lacks, and it uploads those that the server lacks.

**What a reader makes of it** (`messageSignedBy` in `client/message_devices.odin`). Its own pin of
the sender says which key a tag names, never the server:

| The signature is | What the client does |
| --- | --- |
| by a device of the account, and every named list is known | Shows it, as before |
| by a device it does not know, or names a list it does not have | Holds it back ("Checking who sent this message…"), asks for the lists, and looks again when they are here. If it knows the device, it also seals nothing to the account until then |
| by a device that a known list removes | Shows it with a mark on the row: "⚠ From a device that Alice removed on 2026-03-03.", in every kind of conversation. "It arrived afterwards." follows when it arrives live or the server itself dates it after the removal, else "This computer cannot tell whether Alice wrote it.": only the server says when it was written. What this computer had shown before it heard of the removal stays unmarked: in encrypted conversations its message cache remembers that, in others only its memory until it is closed. What it shows while the server's answer about the sender is still due gets the mark when that answer names the removal |
| by the account key, which a known list removes (the account has a passphrase) | Older messages are shown without a mark, and a quiet line in the message's menu says so. One that arrives live, or that the server itself does not date before the removal, is marked |
| anything else | Not shown (#82) |

**One wrap for each device.** A direct message is sealed for every active device of the contact and
of the sender, the writing one included, as far as the sender's pins have keys that may be used.
The server compares the wraps with the keys it has:

- A wrap for a key that no active device has now, or an active device with a key and without a wrap:
  nothing is stored, and `ServerSealRefused` names the accounts. The client fetches their keys and
  seals the same message again, [three times at
  most](#named-keys-and-envelope-version-3-protocol-49). So a device that was added a minute ago
  gets the next message.
- **The refusal never adds a key.** The client decides from device lists that it checked itself. A
  device that the server has keys of and that the client leaves out on purpose, above all one whose
  removal it knows and the server does not, it names by its key in `leftOutKeys` (at most 10).
  The server then takes the message without it. It does not store these names, and nobody else
  hears of them.
- A device without a bundle gets no wrap. It shows "This message was not encrypted for this
  computer. Either it is from before the computer was on this account, or the sender left the
  computer out." The second also covers a changed client that names a contact's device in
  `leftOutKeys`: the server lets the sender decide whom a message is for.

**What a device downloads.** The server stores the envelope's core with the leaf hashes of its wraps
(`direct_messages.envelope`, `wrap_hashes`) and every wrap in a row of its own
(`direct_message_wraps`, `direct_message_edit_wraps`). A device gets the core and in `ownWrap` its
own part: `position (u16) ‖ wrap (1152) ‖ the hashes from there to the root (32 each)`, live (also
when the server lost its database while it stored the message and announces it afterwards), in
history pages, in the conversation list, in edit histories and in
[message sync](#message-sync-protocol-53). It checks the path against the root that the sender
signed. An empty `ownWrap` means that there is none for this device, or that the message is from
before protocol 54: those stay in one piece, and `envelope` has all of it.

**Older keys.** With `ClientHeldKeys{keyIds}` (274, at most 128, no answer, until the session ends)
a device names older encryption keys of its account that it still has, for instance from a key
backup. A client sends it before it asks for messages. For a message without a wrap for the device
itself the server then hands it the one for such a key, and since protocol 55 for a room key and a
voice key too. It is of no use without the key, so claiming one gains nothing.

**Reports.** A [report](#message-reports-protocol-48) carries the `signer` too, and the handler's
client checks with its own pin which device signed. A device that has been removed by now is named
beside the text: "Somebody else may have used it." A deleted message has no `signer` any more, but
the server keeps the tag of the device that had signed the original and each of its edits
(`signer_tag`, 8 bytes, empty for the account key without a wrapper), and takes a report of it only
with evidence by that device. Otherwise whoever has the key of a removed device could make up what a
deleted message said. The tag goes to nobody. Messages deleted before schema migration 34 have none,
which means the account key too: until then it signed everything.

**What the server learns:** which device wrote a message, and how many devices both sides have. It
stores the device lists and one key bundle for each device anyway. **What is stored from before**
keeps its signatures and wraps; nothing is signed or sealed again.

### Messages between an account's own computers (protocol 59)

The first part of package MD6 of #86
([plan/2026-12-24-multi-device.md](plan/2026-12-24-multi-device.md), sections 11.4 and 12.2). The
computers of one account tell each other what they know about contacts, about the member logs of
encrypted rooms, and what the user calls each computer. They also give each other the account key
that is locked with the user's passphrase. The server stores these messages and cannot read them. An account with one computer never sends or gets any.

**The message** (`common/own_device_messages.odin`) is a version 3 envelope of the kind `OwnDevice`
(5). It has one wrap for each computer it is for, at most four, all for the account's own user ID,
and the sending device signs it like every other message. The authenticated data are
`"haychat-own-device-v1" ‖ server identity key ‖ account key ‖ sending device's key` (117 bytes), so
no other server can hand it on and nobody can put another sender on it. The plaintext is a version
(1), the time on the sending device, and items to the end: kind (1), length (2), content.

| Kind | What it says |
| --- | --- |
| 1 `SetPart` | This message is part n of everything that the sender had to say, and whether it is the last part |
| 2 `SendEverything` | The sender missed something. Tell it everything again |
| 3 `Contact` | A contact on one server: account key, newest device lists, whether it is verified, whether its key replaced another one, whether the sender is still waiting for a sign of life after a restore, and the devices whose word that is |
| 4 `RoomHead` | How far the sender has checked a room's member log: version and hash |
| 5 `DeviceName` | What the user calls one of the account's computers, and since when. The time only puts the names from one sender in order. The receiver takes no name for newer than the moment it came, and a name that a computer gives itself goes before what others call it |
| 6 `LockedAccountKey` | The account key locked with the passphrase, 176 bytes as in [`account.dat`](client-configuration.md#accountdat). The sender has it in no other form any more. If the account key has signed it and it is newer than its own, the receiver asks its user whether it was them, and takes it after a yes. Until then it sends no `LockedAccountKey` of that one. It opens it only when the user has typed the passphrase |
| 7 `RemovedDeviceAnswers` | The user's word that a computer was lost, and what the user answered about the people whom it had let into one server's encrypted rooms ([below](#a-computer-that-was-lost-protocol-60)). Since protocol 60 |

Every item stands for itself. A reader may get the items in any order and more than once, and skips
a kind that it does not know, so a new kind needs no new protocol version. A plaintext that is cut
off or has something left over says nothing at all.

**Sending.** `ClientOwnDeviceMessage{number, urgent, envelope, signer}` is answered with
`ServerOwnDeviceMessageResult{number, result, full}`:

| `result` | What it means | What the client does |
| --- | --- | --- |
| Stored | The server has it for every computer it names | Counts it as told |
| MailboxFull | No room for the devices in `full`. Nothing was stored | Goes on with the others, tries these again later |
| OutdatedKeys | A wrap is not for the current key of another active device of the account | Fetches the account's keys and seals again |
| UnknownDeviceList | The signature names a list that the server does not have, or none although it has some | Exchanges the account's lists first |
| TooFast | More than 4 a second after the first 32 | Counts along and so does not get this. If it does, it waits for a second, and twice as long each further time |
| Invalid | Not a message that this device may send: too long, another kind, a wrap for another account or for itself, a bad signature | Does not send it again as it is |
| Failed | The database did not take it | Tries again later |

The router checks the structure, the kind, the user IDs and the signature. The statement that stores
the message checks the rest at the same moment: that the sender still counts and is not banned, the
lists, the keys and the room.

**Fetching.** A stored message goes at once to those of the devices that are online, as
`ServerOwnDeviceMessages` with one message. A client asks with
`ClientFetchOwnDeviceMessages{afterId}` after each sign-in and gets pages (`isPage`) of up to 8,
oldest first, until `hasMore` is false. Each device gets the signed core and only its own wrap
(`ownWrap`, as in [direct messages](#messages-from-several-devices-protocol-54)). With
`ClientConfirmOwnDeviceMessages{ids, missed}` it says that it has written down what the messages
said, or that it will never be able to read them. The server then deletes its wrap, and with the last
wrap the message. Fetches and confirmations have no answer when they come too fast (8 a second after
the first 64). So the client counts along, confirms at most four times a second with up to 64 messages
each, and asks for a page again after 20 seconds. Half a minute after its last confirmation it fetches
once more from the beginning: what is still there was not confirmed, and is confirmed again.

**How long and how much.**

- **30 days.** Older messages are dropped at the server's start and then every hour. A device that had
  not come for one gets `missed` with its next page, until it confirms that. Its client then asks the
  others for everything (`SendEverything`).
- **4 MB for each device,** a quarter of it for each of the up to four senders, so no computer can use
  up the room of another. The last 256 KB of each quarter take only messages with `urgent`: a request
  for everything, the locked account key, and the word about a lost computer with its answers. So a flood
  of news about contacts never keeps those out. The server cannot check the mark and need not: a
  device can only misuse its own quarter with it.
- **With the account, a list or a computer.** Deleting the account deletes them. The transaction that
  stores a list which removes a device deletes everything that this device sent and everything that
  waits for it.

**What the server learns:** which of an account's computers tells which others something, when, and
how much, in steps of 256 bytes. The first message after a computer was added shows roughly how much
its account knows. It does not learn which contact or room a message is about. What a dishonest server
can do with the messages is in section 12.2 of the plan.

### A computer that was lost (protocol 60)

The last part of package MD6 of #86 (sections 8.1, 11.4 and 12.2 of the
[plan](plan/2026-12-24-multi-device.md)). A device list says that a computer was removed, but not
why. When it was lost or stolen, more has to happen: what it had said is taken back, and the user is
asked about the people whom it had let into encrypted rooms.

**The user's word** (`common/lost_device.odin`, `LostDevice`, 112 bytes) is signed by the account
key, which is open for the removal anyway. So a thief cannot say it of another computer.

```
0   32  the computer's device key
32  8   since: Unix seconds from when on somebody else may have had it, 0 if the user does not know
40  8   when the user said so: Unix milliseconds
48  64  Ed25519(account key, "haychat-lost-device-v1" ‖ account key ‖ bytes 0 to 48)
```

Of two about one computer the later one counts. It is never taken back. **It has no effect as long as
the account's merged lists do not have the computer as removed:** a server can hand out the word and
keep the list back. A client drops one that names itself.

**Between the account's computers** it goes as an item of kind 7, in the lane for urgent messages:
the word, a server's identity key, and answers of 26 bytes each about that server's rooms: room,
account (0: the room's rule about who may invite), what the lost computer did to that account (let
in 1, made a manager 2, took out 4, took the manager role 8, changed the rule 16), whether it stays
so, and when the user said it. Without answers the server's key is zeros. A computer passes on the
word, and only those answers that were given on itself and that the user has not changed on another
one since. The word counts whoever sent it. The answers count as the word of the computer that sent
them, and none is later than when it arrived. If that one is lost too, they are gone.

**The server's help.** Only a manager can sign somebody out of an encrypted room. A member who is
none sends `ClientRemoveAddedByLost{roomId, userId, lost}`, and the server writes its own unsigned
`Remove` into the log ([Bans and encrypted rooms](#bans-and-encrypted-rooms-protocol-32)) if all of
this is so:

- the account that asks has signed the word, it names a day, and the server has a list that removes
  that computer;
- the person is a member and not a manager, because of an `Add` that this computer signed for the
  account that asks;
- the server received that entry on the named day or later, by its own clock, and at most 90 days
  before it stored the removal.

`ServerRemoveAddedByLostResult{roomId, userId, result}` comes after the entry went out to the room:

| `result` | What it means |
| --- | --- |
| 0 Removed | Done |
| 1 NotMember | The person is not in the room any more |
| 2 NotAllowed | The one who asks is not in such a room |
| 3 RequesterManages | A manager signs the removal without the server |
| 4 TargetManages | The person is a manager. Only another manager can help |
| 5 OtherAdded | Somebody else, or another computer, let the person in |
| 6 DayUnknown | The word names no day |
| 7 AddedBefore | The person was let in before that day |
| 8 AddedTooLongAgo | More than 90 days before the removal |
| 9 DeviceNotRemoved | The server has no list yet that removes the computer. The client asks again later |
| 10 Invalid | The account did not sign that word |
| 11 Failed | The log is damaged, the database did not take the entry, or the session asks too often: at most 20 at once, and one more every two seconds. The client asks again later |

The entry itself does not say who asked for it. The server writes that into its own log, a line that
begins with `[RoomLog]`.

Nobody can check the day that the user names. Without the last rule a member could call an old
computer of theirs stolen, and throw out everybody whom they ever invited. People whom such a person
invited in turn stay, and so does somebody whom the account key itself had signed in, before the
computer got a key of its own with the account's passphrase: the server cannot tell from the entry
which computer that was. For those the user has to ask a manager.

## Encrypted direct messages (protocol 17)

The second part of end-to-end encryption ([plan/e2ee-design.md](plan/e2ee-design.md), sections
4.5, 4.6 and 7). Room chat is still not encrypted.

- **Sealing.** The sender's client encrypts a message whenever it has a pinned, unchanged key
  for the peer (since protocol 40 also the pinned ML-KEM key, loaded this session: see
  [Sealed envelope version 2](#sealed-envelope-version-2-protocol-40)). It picks 16 random bytes as
  the message's client message ID and seals the text with `sealDirectMessage` (`common/e2ee.odin`):
  one random message key, wrapped for the sender's and the recipient's encryption keys (since
  [protocol 54](#messages-from-several-devices-protocol-54) those of every device of both), the body
  padded to 256-byte steps, and the envelope signed by the sender's identity key (since protocol 54
  the device's). The envelope's AAD
  binds the server's identity key, both user IDs, both pinned identity keys and the client message
  ID, so it opens in no other conversation and on no other server. While the peer's key is still
  being fetched the message waits ("Setting up encryption…") and goes out as soon as the key
  arrives. A key the client kept in memory over a reconnect is not sealed to before the new
  session's digest or bundle confirms it (#285).
- **The server.** `ClientSealedDirectMessage` carries the recipient, the client message ID and
  the envelope (at most 16 KiB; version 3 only since protocol 49). The server
  checks its structure, then verifies its signature (`verifyDirectMessageEnvelope`) against the
  session's device key and the recipient's identity key from its database, and stores it byte
  for byte (since protocol 54 the core and the wraps apart) with an empty content, only while the
  recipient still has that key and the wraps are for the current encryption keys
  (`ServerSealRefused` otherwise, protocol 49). It refuses an
  envelope that does not verify ("Invalid encrypted direct message") and a client message ID the
  sender used before ("Duplicate direct message"); a refusal names its message ([Refused
  messages](#refused-messages-protocol-42)). The stored message goes to every session of both
  users as `ServerSealedDirectMessage`; history pages and the conversation list carry the
  envelope, and the sender reads its own messages through its own wrap.
- **Opening.** A client opens an envelope only with the pinned identity key of its sender (its
  own for its own messages) and its own encryption key. One that does not open shows "This
  message could not be decrypted" (or that it was sealed to a key this device no longer has,
  protocol 49) and is never retried with another key. One whose sender is
  not pinned yet waits for the fetch the client starts. A second message from the same sender
  with the same client message ID (a replay by the server) is shown the same way. The newest
  message of each conversation is opened for the conversation list's preview.
- **No downgrade.** After the first encrypted message either way, the key store marks the
  conversation encrypted ([key store](client-configuration.md#key-store)); a plaintext message
  goes out only through the switch below, there or anywhere else.
- **The plaintext fallback.** When encryption to the peer is not possible (the peer has not set
  up encryption, their key changed, or the server no longer provides a key the client pinned)
  the composer is replaced by a banner saying why, with **Send without encryption**, off by
  default. With it on, `ClientDirectMessage` carries the text, a client message ID and the
  sender's signature (`signPlaintextDirectMessage`: the server's identity key, both user IDs,
  the client message ID and the text); the server verifies it against the session's identity
  key and refuses a message without a valid one ("Invalid direct message signature"). Both
  clients check it against the sender's pin. Badges: a lock on encrypted messages and
  "Unencrypted" on signed plaintext. See the [user guide](user-guide.md#encrypted-direct-messages).
- **Only signed messages are shown** (protocol 22, #82). A client never shows a direct message
  whose sender's signature it did not verify against its pin: one without a signature, one
  whose signature does not verify, one whose sender has no key to check it with, and an
  envelope that fails at or before its signature check are left out of the conversation, its
  preview and its unread count. An envelope whose signature verified but which does not open
  still shows "This message could not be decrypted". Migration 10 deleted the unsigned
  messages from before protocol 17.
- **What the server still learns.** Who writes to whom, when, and each message's length in
  256-byte steps. It can also withhold or delete messages; it cannot read, change, forge or
  insert one a client shows.

## Signed messages (protocol 22)

Every message a client shows is signed by its sender (#82, #90), so a server can no longer
write a message in anyone's name. Since
[protocol 54](#messages-from-several-devices-protocol-54) it is the sender's device that signs, and
"identity key" below means the key that the message's `signer` names.

- **Room messages.** A plaintext room message carries a random, non-zero client message ID and
  the sender's signature (`signPlaintextRoomMessage`: `"haychat-room-plain-v1"`, the server's
  identity key, the room ID, the sender's user ID, the client message ID and the text). The
  server checks it against the session's identity key and refuses a message without a valid
  one ("Invalid room message signature") and a client message ID the sender used before
  ("Duplicate room message"). It stores the signature with the message and sends it with the
  live message and in history pages. A message with files is signed under the v2 label
  ([protocol 27](#attachments-on-messages-protocol-27)), one that states a picture's size under
  the v3 label ([protocol 52](#a-pictures-size-protocol-52)).
- **What clients show.** A client checks every room message against the sender's pinned
  identity key (its own key for its own messages); a sender it has not pinned yet is fetched
  first, and the message shows "Checking who sent this message…" meanwhile, never its text.
  A message without a signature, with one that does not verify, or from a sender who has no
  key is not shown at all: no line, no unread count. The same holds for direct messages, and
  for sealed messages in encrypted rooms, where a message that fails at or before its
  signature check is left out and one whose signature verified but which cannot be opened
  shows "This message could not be decrypted".
- **Migration 10** deleted every unsigned message: every plaintext room message (none had a
  signature before protocol 22) and every direct message from before protocol 17. Clients
  would never show them again.

## Encrypted rooms and the member log (protocol 18)

The third part of end-to-end encryption, first half ([plan/e2ee-design.md](plan/e2ee-design.md),
sections 6.1, 6.2 and 6.7): encrypted rooms and their membership as a signed log. Their
messages are sealed with sender chains since protocol 19
([below](#sender-chains-in-encrypted-rooms-protocol-19)); the server never stores anything
readable in one. Voice in one is end-to-end encrypted since protocol 21
([below](#encrypted-voice-protocol-21)); protocols 18 to 20 refused voice joins there.

- **Creating one.** An admin creates an encrypted room with `ClientCreateRoom{encrypted}`; it
  must be Member invite or Admin invite ("Public rooms cannot be encrypted"). The server
  creates it with no members and answers `ServerCreateRoom` with `logVersion` 0. Because the
  room ID is part of every signed entry, only then does the creator's client sign the log's
  first entry, `Create`, which names the room's access, its history setting, whether the
  creator joins, and its managers (every admin the creator's client sees, checked by default,
  with their pinned identity keys; the creator always is one). It sends it with
  `ClientAppendRoomLog`. The flag never changes: an edit that would set or clear it, or change
  an encrypted room's access, is refused.
- **The log.** Each entry is `common/e2ee.odin`'s `RoomLogEntry`, carried as a CBOR byte
  string: a version (also the room's epoch), the previous entry's SHA-256, an action (Create,
  Add, Remove, AddManager, RemoveManager, Leave, SetAccess), the target and actor with their
  identity keys, and the actor's Ed25519 signature over the server's identity key and the entry.
  Adds need a manager (or, in a Member invite room, a member); manager changes and access
  switches need a manager; a Leave is signed by whoever leaves; a Remove is signed by a manager
  or written unsigned by the server (it can always take readers away, never add one). New entries
  have [format 2](#rooms-and-voice-with-several-devices-protocol-55) since protocol 55. Since
  protocol 33 a RemoveManager may also be written unsigned by the server, for an account that is
  no longer a member ([below](#bans-and-log-managers-protocol-33)). The last manager cannot be
  removed while the room has members, except by the server's RemoveManager; an encrypted room
  holds at most 100 members ("This encrypted room is full").
- **The server.** It replays the stored log on every append, validates the new entry as the
  next one (version and previous hash must follow the head, so concurrent appends cannot both
  win: "The member list changed on the server; try again"), requires every identity key it
  names to be the named account's own, applies its own rules on top (an add needs an admin or a
  member of a Member invite room as well as a valid signature; an access switch needs an admin;
  the actor must be the sender), and stores the entry and applies it to `room_members` in one
  transaction. Every stored entry goes out as `ServerRoomLog` to the room's members and
  managers and to whoever it removed. An admin's `ClientRemoveRoomMember` on an encrypted room
  becomes an unsigned Remove the server writes, and so does a ban for every encrypted room the
  banned account is in (protocol 32, [below](#bans-and-encrypted-rooms-protocol-32)), followed by
  an unsigned RemoveManager where it is a manager (protocol 33);
  `ClientAddRoomMember` and `ClientLeaveRoom` are refused for encrypted rooms in favour of the
  log. `ClientFetchRoomLog` serves members,
  managers and admins.
- **Clients.** A client replays the whole log against its own pins, keeps the verified head
  (version and hash) per room in its [key store](client-configuration.md#key-store), and
  refuses a log that rewrites a verified entry (a fork), ends before it (a rollback), or has any
  entry that does not verify. Every such failure is final for the session: the room shows
  "This room's member list was changed on the server" and nothing is signed for it. Accounts
  the log names that the client has not pinned are fetched and pinned on first use, and the
  log is checked against those pins once they arrive. Verified changes show in the room as
  event lines ("alice added carol", "the server removed dave").
- **What the server still can do.** Remove members, remove managers who are not members
  (protocol 33), delete the room, refuse appends and withhold entries (a client then sees an
  older log, or a rollback once it has seen a newer one). It cannot add a member or a manager to
  a log that clients accept.

### Bans and encrypted rooms (protocol 32)

Before protocol 32 a ban left the account in every encrypted room's member log (#72): members'
clients kept wrapping new chains for it, and once unbanned it read everything sent during the
ban. Since protocol 32:

- **A ban removes the account.** `ClientAdminBanUser{banned = true}` (also of an account
  already banned) is one transaction: the ban statement's guards decide and the ban applies
  first, then the server writes its unsigned Remove of the account into every encrypted room
  `room_members` lists it in, exactly as for an admin's `ClientRemoveRoomMember`, and applies
  it. A refused ban changes no room. Each removal goes out as for a manual one: `ServerRoomLog`
  with the entry to the room's remaining members and managers and to the admin who banned, and
  `ServerRoomMembershipChanged`; the remaining members' next messages are in the new epoch, so
  nothing sent after the ban has a wrap for the account. A room whose verified log does not
  name the account (a row added to `room_members` behind the log) is left alone.
- **Rooms it could not change.** A room whose stored log does not replay (damaged), or whose
  row another database connection holds locked (the ban does not wait), keeps the account; the
  ban still applies. `ServerAdminActionResult{action = Ban}` lists those rooms in
  `failedRoomIds` (ascending, empty when there are none or for any other action), and its
  `message` counts the removals and the failures ("Banned bob; removed from 2 encrypted rooms;
  1 encrypted room could not be changed"). Banning the account again retries them.
- **An unban adds nothing back.** `ClientAdminBanUser{banned = false}` only lifts the ban.
  To return to an encrypted room the account needs a new signed `Add`, after which it reads
  what any new member reads: in a From join room nothing from before the `Add`, and in a Full
  history room the room's history as members forward it, the ban's time included.
- **Managers.** Since protocol 33 a ban also takes the account out of every log's manager set
  ([below](#bans-and-log-managers-protocol-33)).

### Bans and log managers (protocol 33)

Under protocol 32 a ban left the account in encrypted rooms' log manager sets (#195): the
server never accepted an entry from it, since it could not sign in, but clients would still
accept its signature on an entry a compromised server stored, or after an unban. Since
protocol 33:

- **The log rule.** An unsigned entry (actor 0, a zero actor key and a zero signature) may be a
  `RemoveManager` as well as a `Remove`. It is valid only when its target is a manager and no
  longer a member (`ManagerStillMember` otherwise), and `LastManager` never refuses it. A signed
  `RemoveManager` keeps every rule it had: a manager signs it, and the last manager cannot be
  removed while the room has members. The entry layout and the signature label are unchanged.
  The server refuses an unsigned one sent in `ClientAppendRoomLog`, like every entry its sender
  did not sign.
- **A ban writes it.** In the ban's transaction and the same per-room savepoint as its Remove,
  the server writes an unsigned `RemoveManager` of the account into every encrypted room whose
  verified log names it as a manager (`room_log_managers` lists those rooms, including rooms it
  is a manager of but no member), after the Remove when it is a member too. It removes the last
  manager as well: the room is then left with **no manager**, and the server never promotes
  anyone. A room's Remove and RemoveManager go out in one `ServerRoomLog` (two entries, the
  Remove first) to the room's remaining members and managers and the admin who banned, so
  clients move to the last epoch at once; `ServerRoomMembershipChanged` follows only when the
  account was a member. The ban's `message` also counts the manager sets ("Banned bob; removed
  from 1 encrypted room; no longer a manager of 2 encrypted rooms (1 now with no manager)").
  Rooms it could not change are in `failedRoomIds` as before.
- **A room with no manager.** Its members still read and send, and admins still remove members
  (the server's Remove). Nobody can add members to an Admin invite room (members of a Member
  invite room still can), change the managers or switch the access, until an admin deletes the
  room (members who want to invite someone move to a new room). Clients show "the server removed bob as a
  manager", and the Members page says "This room has no manager left, so nobody can add
  members." in place of whom to ask.
- **What a malicious server gains.** Nothing in the entry ties it to a ban: the server is not
  trusted, so clients cannot tell a ban from any other reason. The rule only makes it act in the
  open: a manager who is a member must first be removed, which shows as "the server removed
  bob", and every demotion shows as an event line too. The server can therefore take any
  manager away, up to leaving the room with no manager, which freezes its membership. It could
  already freeze membership by refusing every append, and do more harm by removing every member
  or deleting the room. What changes is that a demotion is final in the verified log: an honest
  server later cannot bring a demoted manager's signatures back. It still cannot add a member or
  a manager, give anyone a key, or read a message.

### Repairing a damaged member log (protocol 35)

A stored log is damaged when it does not replay from version 1 (an entry a rule refuses, a row
that is not an entry, a gap in the versions) or does not end at the room's head
(`rooms.log_version`), for example after a bad restore or a change made in SQL. The server then
refuses every change to the room's members ("This room's member list is damaged on the
server"), a ban lists the room in `failedRoomIds`, and the server writes a line to its log
naming the room, the version that fails and why, and the version to truncate to:

```text
[RoomLog] Room 12's member log is damaged: version 5 does not replay (BadSignature); it
replays to version 4 of 6 stored entries, and the room's head is version 6. Truncate it to
version 4 (Server settings, Admin, Member logs; or deploy/sql/truncate-room-log.sql
-v room_id=12 -v to_version=4, then restart the server).
```

Since protocol 35 admins (checked in the statement, like attachment moderation) can do this
from a client (#196; the maintainer chose truncation over deleting the room):

- **Diagnose.** `ClientAdminRoomLogStatus{roomId}` replays one encrypted room's stored log
  (`roomId` > 0) or every encrypted room's (`roomId` 0), each with its row locked as for an
  append, and answers `ServerAdminRoomLogStatus{roomId, rooms, checkedRooms, damagedRooms}`.
  Each `RoomLogStatus` has `storedVersion` (the room's head), `entryCount` (the stored rows),
  `goodVersion` (the last version that replays from version 1), `failingVersion` (the stored
  version that does not, 0 when every entry replays) and `error` (the `RoomLogError`:
  `VersionNotNext` for a gap, `Truncated` for a row that is not an entry). A room is damaged
  when `goodVersion` differs from `storedVersion` or from `entryCount`. For one room the answer
  holds its status, damaged or not; for every room it lists only the damaged ones, at most
  `ROOM_LOG_STATUS_ROOMS_MAX` (50). Refusals are `ServerProtocolError`: "Admin permission
  required", "Room not found", "This room is not encrypted". Replaying costs a signature check
  per entry, on the database worker, so checking every room of a large server takes a moment.
- **Truncate.** `ClientAdminTruncateRoomLog{roomId, toVersion}` runs in one transaction with
  the room's row locked: the stored log is replayed again, and the truncation is refused for a
  log that is not damaged ("This room's member list is not damaged": a healthy log must never
  be rolled back, which would undo removals), for a `toVersion` that is not its `goodVersion`
  ("The member list can only be truncated to the last version that replays; check it again":
  the smallest loss, and a log that changed since the admin looked is refused rather than cut
  somewhere else), and when not even the Create replays ("No version of this room's member list
  replays; delete the room instead": only the creator's client could set it up again).
  Otherwise it deletes the entries after `toVersion` and everything that belongs to the later
  epochs, whose numbers the next entries will use again for other members: their room key
  envelopes (so no chain of those epochs can be requested or forwarded again), the device lists
  that only those entries named (protocol 55), their sealed
  messages, tombstones included (with their edits; their files lose their message and the
  sweeper deletes them within the hour), and sealed edits of older messages made on a later
  chain (the message's edit count and time follow). It makes `room_members` the members of the
  replayed state at `toVersion` (a member the rebuild removes loses its read marker, as for a
  removal; one it adds starts with nothing unread), `room_log_managers` its managers, the
  room's access its access, and the head `toVersion`. The answer is
  `ServerAdminActionResult{action = TruncateRoomLog, roomId, message}`.
- **Fan-out.** The room's voice ends (`ServerVoiceLeft{"the room's member list was
  repaired"}`): its keys name a later epoch, and its participants may no longer be members. Every
  session of the members and managers before and after the truncation, and the admin's, gets
  `ServerRoomLog{roomId, afterVersion = toVersion, entries = [], headVersion = toVersion}`, and
  `ServerRoomMembershipChanged` goes out for each member the rebuild added or removed (with
  `ServerAdminRoomChanged{Members}` to room managers). A truncation the database applied is fanned
  out even when the admin has disconnected.
- **Clients.** `ServerRoomLog` arrives in order, so its `headVersion` is the server's head. A
  client that verified a later version than that head fails the room as a rollback and shows
  "This room's member list was changed on the server" for it, for the session; after a restart
  it replays the log against the head it stored, which fails the same way. A client that had
  verified no further than `toVersion` carries on, and a whole-log fetch whose next page reports
  a lower head ends the log there. A client that refused the damaged log in this session
  (which every member's does once it fetches it) keeps the room failed until it restarts; it
  then verifies the truncated log and carries on. The admin UI is Server settings, Admin,
  Member logs.
- **SQL.** [`deploy/sql/truncate-room-log.sql`](../deploy/sql/truncate-room-log.sql) does the
  same in the database for a server no admin can reach. SQL cannot check signatures, so it takes
  the `to_version` the server reported and reads the members, managers and access at it from
  the entries' fixed layout. It cannot reach a running server: restart the server afterwards.
  The database change notifications of #116 would need a migration with a trigger for this,
  which a rare manual repair does not justify. See [deploy/README.md](../deploy/README.md).

## Sender chains in encrypted rooms (protocol 19)

The third part of end-to-end encryption, second half ([plan/e2ee-design.md](plan/e2ee-design.md),
sections 6.3 to 6.6): the messages of encrypted rooms. Full history for new members came with
protocol 20 ([below](#full-history-in-encrypted-rooms-protocol-20)). Since protocol 55 a chain
belongs to a device, and its key goes to every device of every member
([below](#rooms-and-voice-with-several-devices-protocol-55)).

- **Chains.** Each member that sends in an epoch (the member log's version) has a sender chain:
  a random 32-byte chain key and a 16-byte chain ID. Message `i` is sealed with the key derived
  from the chain at index `i` (HKDF-SHA256), and a chain ends after 1000 messages, after seven
  days, or with its epoch. A client keeps the sending side of a chain only in memory and starts
  a new chain in every run, so no index is ever used twice (a restart, a crash or a copy of the
  profile cannot reuse one); the server refuses a reused `(sender, chain, index)` as well.
- **Distribution.** Before its first message with a chain the sender seals it in one
  `SenderKey` envelope with a wrap for every member of the epoch as its verified member log
  shows them, itself included, each to the encryption key it pinned, and signs it
  (`ClientRoomKeyEnvelope`). The server checks the envelope's structure and its signature
  against the sender's identity key, that the sender is a member, that every wrap names a
  member, and that the epoch is the room's current log version (an older epoch only for a chain
  it already stores, which is how key requests are answered), and stores it once. It sends it
  as `ServerRoomKeyEnvelope` to the accounts its wraps name. Since protocol 49 it stores it only
  if every wrap names a current encryption key (`ServerSealRefused`). A message waits on the
  sender's side ("Setting up encryption…") until the server stored the distribution.
- **Messages.** A sealed message is `common/e2ee.odin`'s `SealedRoomMessage` in
  `ClientChatMessagePayload.sealed` with an empty `content` and a random `clientMessageId`: the
  epoch, chain ID and index, since protocol 49 a commitment to the message key, the body sealed
  with that key, and the sender's signature
  over the AAD (this server, the room, the sender, the chain position and the client message ID)
  and the bytes. The server checks the structure and the signature, membership, and that the
  epoch is the room's current log version; a stale one is refused with "Room key is out of
  date", and the client then fetches the member log, starts a chain in the new epoch and sends
  again (the refusal names its message, see [Refused
  messages](#refused-messages-protocol-42)). Every removal therefore takes effect at the server:
  nothing sent after it is sealed to the removed member. The server stores the bytes unchanged
  and serves them in history, which for a From join member starts when they joined.
- **Receiving.** A client opens a distribution only when its verified log shows the sender as
  a member of that epoch, with the sender's pinned identity key, and keeps the chain key in its
  [key store](client-configuration.md#key-store). The key store is a cache: `ClientFetchRoomKeys`
  returns the envelopes with a wrap for the requester (members only), so a lost key store is
  rebuilt from the server. A message whose chain the client lacks shows "Waiting for this
  message's key from <name>"; after a fetch the client asks the sender with
  `ClientRequestRoomKey`, which the server relays to the sender's online sessions as
  `ServerRoomKeyRequest` when both are members and the chain is stored. The sender re-seals the
  chain to the requester only if the requester was a member of that epoch in its verified log; a
  request that arrives before the sender's client has verified the log waits until it has.
  Every other failure (a bad signature, a sender who was not a member, plaintext in an encrypted
  room, a replayed message) shows "This message could not be decrypted" and is never retried.
- **What the server still can do.** Withhold, delay or delete messages and envelopes, refuse
  sends, and see who sends how much and when (lengths in 256-byte steps). A row it inserts
  into `room_members` behind the log gives that account the history's sealed bytes but no key
  to open them.

## Full history in encrypted rooms (protocol 20)

The fourth part of end-to-end encryption ([plan/e2ee-design.md](plan/e2ee-design.md), section
6.6). In an encrypted room created with **Full history**, a new member reads the messages from
before they joined; members' clients hand them the older chains. A From join encrypted room
never does any of this. Since [protocol 55](#rooms-and-voice-with-several-devices-protocol-55) a
forward names the device whose chain it is and has a wrap for each device of the new member, and
the server keeps the first copy for each of them. What follows is protocol 20.

- **Who decides.** Every client decides from the history setting its *verified* member log
  names (the `Create` entry fixes it), never from the server's room list. The server enforces
  its own copy (`rooms.history_visibility`) on top.
- **Forwards.** A member hands a chain it holds (its own or another member's) to one other
  member as a `RoomKeyForward` envelope: the same plaintext as a distribution (the chain key at
  the index the forwarder holds it from), exactly one wrap for the recipient's pinned encryption
  key, signed by the forwarder, under its own AAD (`"haychat-room-key-forward-v1"`, this server,
  the room, the epoch, the chain's original sender, the chain ID, the forwarder and the
  recipient). A member re-seals its own chain as an ordinary `SenderKey` envelope instead. It is
  sent as `ClientRoomKeyEnvelope` with `senderId` set to the chain's sender; the server checks
  the structure and the forwarder's signature, then stores it only in a Full history encrypted
  room, from a member to a member, for a chain it already stores (any epoch), and drops it
  without an answer when the recipient already has a wrap for that chain, so the first copy
  wins. A forward elsewhere is refused with "This room does not share its history with new
  members". Stored forwards carry `forwarderId` in `ServerRoomKeyEnvelope` and
  `ServerRoomKeys`, and a lost key store fetches them again like any envelope.
- **When.** The client that signs an `Add` forwards every chain it holds from before the
  addition right after the server confirms it, one envelope per chain. For the rest (the
  inviter may have joined later itself, or be a manager who is not a member and holds
  nothing), the newcomer asks: in a Full history room the server relays `ClientRequestRoomKey`
  to every online member, not only the chain's sender (`ServerRoomKeyRequest.senderId` names
  the chain), and any member whose verified log shows the requester as a current member and
  the sender as a member of that epoch answers with what it holds. The requests go out again
  when another member of the room comes online. A chain that no online member holds stays
  "Waiting for this message's key".
- **Checks on the newcomer's side.** A forward is accepted only in a Full history room, from a
  forwarder who was a member at the same time as the recipient, for a chain whose sender was a
  member of its epoch, and only when its signature verifies against the forwarder's pin (or the
  identity the log names). Messages are still verified against their real senders' keys, so a
  forwarder can give access to history but never forge a message in it. Since protocol 34 the
  newcomer also checks the key itself ([below](#rejecting-a-key-envelope-protocol-34)).

## Rejecting a key envelope (protocol 34)

A member could forward a wrong chain key, validly signed, ahead of the real one, and the server
would keep that first copy and drop every later one. A wrap made for an encryption key that the
recipient has since replaced blocked later copies in the same way. Neither can forge a message,
because every message is checked against its sender's pin, but both hide messages from a
newcomer (#78, [plan/e2ee-design.md](plan/e2ee-design.md) section 6.6).

- **Checking a key.** A client keeps a chain that someone else sent (a forward, or another
  member's distribution or re-seal) **unchecked** until a message or sealed edit of that chain
  opens with it. The message's signature is verified against the sender's pin before that, as
  always. An unchecked chain is kept in memory only and never written to the key store. A key
  that does not fit the message's commitment (version 1 messages: whose message fails the AEAD),
  or that starts after the message's index, is dropped and its envelope rejected. So is an
  envelope addressed to the client that does not open or that the client may not take, except one
  for another key of the account (protocol 49). The message keeps waiting for its key.
- **`ClientRejectRoomKeyEnvelope{envelopeId}`.** The server takes the requester off the wraps of
  that envelope in the statement that checks it. The envelope must have a wrap for the requester
  and must be of a chain the requester did not send. The row is deleted when the requester was
  its only recipient (every forward and every re-seal answering the requester). Otherwise only
  the requester's ID leaves the row, so the other recipients keep their copies. The requester
  then no longer fetches the envelope, and the next forward or re-seal for it is stored.
  Nothing is answered. An envelope ID of 0 or below is refused with "Invalid room key request".
  A session may reject at most 20 envelopes a minute; past that the server refuses with "Too
  many room key rejections".
- **What the client does next.** It never opens a rejected envelope again. After a back-off of
  2, 8 and then 30 seconds it fetches the room's envelopes again and sends `ClientRequestRoomKey`
  again. It does this at most three times per chain and session, and sends at most four rejects
  per chain and session. A member answers the same request again only 1.5 seconds after its
  last answer. A reject is logged on the client (stderr, no key material) and reported to
  nobody.
- **Old encryption keys.** When the server decides whether a recipient already holds a chain
  (the first copy wins), it ignores a wrap stored before the recipient's current encryption key
  was stored (`user_encryption_keys.updated_at`). Since protocol 49 a wrap counts if it names a
  current key, whenever it was stored, and the times decide only for older wraps, which name none.

## Encrypted voice (protocol 21)

The fifth part of end-to-end encryption ([plan/e2ee-voice-design.md](plan/e2ee-voice-design.md)):
voice in an encrypted room is end-to-end encrypted. The relay forwards Opus it cannot read. An
encrypted room's voice is encrypted or silent; there is no plaintext fallback. Unencrypted
rooms keep their voice exactly as before.

- **Voice keys.** Every participant makes its own voice key: 32 random bytes per voice session
  (a random 16-byte `voiceSessionId` per join) and *generation* (from 0, one more on every
  rotation). It is sealed as a `VoiceKey` envelope (kind 4 of the end-to-end envelope) with a
  wrap for every other member of the current epoch in the sender's verified member log, each
  to the encryption key the sender pinned, and signed by the sender under its own AAD
  (`"haychat-voice-key-v1"`, this server, the room, the epoch, the sender, the voice session,
  the generation and the creation time). The plaintext repeats those fields. A voice key is
  never derived from a text sender chain, so Full history never reaches calls.
- **Wire.** `ClientVoiceKey{roomId, epoch, voiceSessionId, generation, createdAt, envelope}` and
  `ServerVoiceKey` (the same plus `senderId`); `ClientRequestVoiceKey{roomId, senderId}` and
  `ServerVoiceKeyRequest{roomId, requesterId}`. `createdAt` (Unix seconds by the sender's clock)
  travels next to the envelope because the AAD binds it and the server checks the signature.
- **Server.** The router accepts a `ClientVoiceKey` only from a session in that room's voice,
  for an encrypted room, at the room's current member log version ("Voice key is out of date"
  for an older one, so the client fetches the log and makes a new key; "Invalid voice key"
  otherwise), with a valid `VoiceKey` envelope (version 3 since protocol 49, for listeners too)
  without a wrap for its sender, signed by the session's identity key. It keeps the latest key per
  participant **in memory only** (never in the database), sends it as `ServerVoiceKey` to every
  other session in the room's voice, and hands each joiner every other participant's current key
  right after its participant list. It forgets a key when its participant leaves voice, is taken
  over by another device, is evicted or disconnects, and drops keys of an older epoch when the
  member log moves on. A key request goes to the speaker's voice session at most once per requester
  and speaker every 10 seconds.
- **Rotation.** A participant makes a new generation when its join is acknowledged, whenever
  its voice engine is reopened (a device change), when its verified log reaches a new epoch (a
  member added or removed: frames wait for the new key, and the old one is never used again),
  every 30 minutes, and when a member asks (at most once every 10 seconds; one that asks earlier
  is answered then).
- **Freshness.** A listener accepts a key only from a member of its epoch in the verified log,
  checked against the sender's pin; for the epoch it has verified (a later one waits for the
  log, an earlier one is accepted only within 10 seconds of the log moving on); made no more
  than an hour before and no more than 5 minutes after the listener's own clock; and newer than
  the last key it accepted from that sender. A user whose clock is off by more than about half
  an hour cannot be heard in encrypted rooms.
- **Frames.** In an encrypted room the `opus` field of `ClientVoiceFrame`/`ServerVoiceFrame`
  holds `version (1) ‖ keyId (1) ‖ ciphertext ‖ tag (16)`: XChaCha20-Poly1305 under the
  sender's voice key, the nonce is the frame sequence followed by 20 zero bytes, and the AAD
  (`"haychat-voice-frame-v1"`) binds the server, the room, the sender, the epoch, the voice
  session, the generation, the sequence, the flags, the version and the key ID. The relay skips
  its Opus duration check there, drops a payload that is not sealed, applies
  `HAYCHAT_VOICE_MAX_FRAME_BYTES` to the Opus bytes inside, and forwards the payload unchanged.
  In encrypted rooms every Opus packet is padded with Opus's own padding to one size per
  bitrate (1.6 times the nominal 20 ms frame), so the packet lengths the server sees do not
  follow the speech.
- **What the server still sees.** Who is in voice, who talks and when (nothing is sent in
  silence), and the bitrate. A member who controls or colludes with the server can speak under
  another member's key (there are no per-frame signatures), and the server can replay a
  recording less than an hour old to a listener that has not seen a newer key from that
  speaker. See section 1 of the design note.

## Rooms and voice with several devices (protocol 55)

Package MD4 of #86 ([plan/2026-12-24-multi-device.md](plan/2026-12-24-multi-device.md), sections
7.1, 8 and 18.2). In an encrypted room every device of every member reads and writes, and an account
can take a call over from one device to another. For accounts with one device, what changes is that
the server can no longer show two members different logs without anybody noticing. What the sections
above say about a member's key holds for each of the member's devices.

**The member log, format 2** (`common/room_log_devices.odin`). A new entry names the actor's device
and the newest device lists that it knew, and the device signs it (domain `"haychat-room-log-v2"`,
at most 7,537 bytes). `Create`, `Add` and `AddManager` name the target's device list by its full
hash. Entries of format 1 stay valid up to the first one of format 2, and count as signed by the
account key.

- **`SetDevices`** (action 8) names an account and one of its lists. Only the server writes it, and
  without a signature: the account key signed the list. It is valid only if the list has a device or
  a removal that the log lacks for that account, so the server cannot start new epochs with it at
  will.
- **When the server writes one:** when it stores a list, in every encrypted room where the account
  is a member or manager; before and after every other entry; after a log was truncated; at every
  start; and after a lost database connection. `room_log_lists` remembers which lists a log has been
  compared with, and keeps a copy of those that it names.
- **`ServerRoomLog.lists`** has the lists that the entries of the page name. A page ends with the
  entry that brings it over 128 KB. A client that lacks one of them cannot check the entry, and
  fetches the log again after a pause. That is the only failure that is not final.
- **Who may write:** a device that the log has as active at that version. This holds for entries,
  messages, edits and room keys, at the server (`room_log_devices`) and for every reader. The server
  answers "This device is not in the room's member list" otherwise, and the client reads the log and
  tries again as long as it has grown. For a voice key only the listeners check it. The server
  compares the session's device, the epoch and `logHash` (below). A log keeps at most 64 devices of
  an account.
- An entry that names a list which the server does not have is refused with "The member list entry
  names an unknown device list". The client uploads the list and sends the change once more.

**A message by a device outside the log is not shown.** The reader looks at the epoch of the message
or edit. If the device was in the log then and has been removed since, the message has the
[mark](#messages-from-several-devices-protocol-54) of a removed device.

**Every key envelope names the log.** `logHash` is the SHA-256 of the log's entry at the envelope's
epoch, and the signature covers it (labels `"haychat-room-key-v2"`, `"haychat-room-key-forward-v2"`
and `"haychat-voice-key-v2"`). A reader whose log has another entry there, under a valid signature
by a device in good standing, knows that the server has shown them different logs. The room fails
for that client, as after a rewritten log. The server compares it too and refuses another hash with
"Room key is out of date" or "Voice key is out of date". Otherwise one dishonest member could make
the room fail for everybody else.

**A chain belongs to one device.** `deviceKey` names it, also when somebody else signs the envelope,
and the signature covers it.

- The server stores a new chain only from its own device, and a known one only under the same name.
  It takes a message or edit only on a chain that it has, and only from that chain's device
  ("Invalid encrypted room message").
- The reader compares the two as well. While no message of the chain has opened, an envelope that
  names another device is rejected and asked for again, like a wrong key
  ([protocol 34](#rejecting-a-key-envelope-protocol-34)), and the message waits for its key. After
  that, nobody else can write on the chain.

**One wrap for each device.** A chain or voice key is sealed for every device that is active in the
log at the epoch, that the sender does not know as removed, and whose key may be used.

- `ClientFetchRoomKeys` returns what is there for the session's device: one row for each envelope,
  with the wrap for its current key or for one that it named in `ClientHeldKeys`. Wraps from before
  protocol 49, which name no key, go to every device of the account.
- `ClientRequestRoomKey` goes to the chain's device, or if that is not signed in, to the author's
  other devices. In a Full history room it goes to every member's sessions. The requester's own
  account is asked too, so `senderId` may be the requester. `ServerRoomKeyRequest.deviceKey` says
  whom the answer is for. It is given to a device that the log had at the chain's epoch, to the
  user's own devices, and in a Full history room to any device that is active now; never to one
  that is known to be removed.
- A forward in a Full history room goes to all devices of one account in one envelope. The server
  stores only the wraps for keys that do not have the chain yet, so the first copy wins for each
  key. **It may also go to another device of the forwarder's own account:** a user's new computer
  gets other people's older keys from the user's other one.
- `ClientRejectRoomKeyEnvelope` takes away the wraps of the session's device only, and not for a
  chain of its own. Wraps without a key's name are taken away only by the account key's device.

**Large envelopes go up in parts** (`common/envelope_parts.odin`). An envelope can have 500 wraps,
576 KB. With more than 28 the first packet has only the core in `envelope`, and in `leafHashes` the
hash of every wrap. The wraps follow in `ClientEnvelopeWraps{position, wraps}`, at most 28 in each,
in any order and with other packets in between. The server checks the signature and the root with
the first packet and each wrap when it comes. A session has one upload at a time: a new first packet
ends the one before it. One that stands still for 30 seconds is dropped, and so are wraps without an
upload, without an answer. A room key is stored and passed on when all of it is there. A forward
never comes in parts.

**Voice.** An account is in a call with one device, and a voice key still has a wrap for every
device of every *other* member, so that another one can listen as soon as it takes the call over.

- The router passes on the wraps of a large key as they come; the client sends those for the
  accounts in the call first. It keeps at most 64 MB of wraps for all rooms together. Above that it
  drops the wraps of devices that are not signed in, and then those of devices that are not in the
  call. A listener without a wrap asks for a new key.
- A participant makes a new key at once when it hears that a member removed a device, also at the
  same version of the log (`removal`), and does not hear the removed one any more. It also makes one
  when a device of another participant gets a new key or its first usable one, at most every 10
  seconds. That is the usual case after a removal, because the account's other devices then have to
  sign their keys again. A question that comes less than 10 seconds after the last answered one is
  answered when they are over.
- The automatic re-join after a lost connection (`rejoin`) replaces a session of the same device
  key (until protocol 56 it also had to have the same `deviceId`, for copies of a profile that
  shared the key).

**When a removal is not in the log.** Whoever has heard that a member removed a device, before the
log shows it, starts new keys at once at the same version. If the log then goes on without showing
it, this client writes nothing and gives out no key in the room. After 30 seconds the room says
"This server has not recorded that Alice removed a device. Your messages wait until it does." An
honest server writes the `SetDevices` as soon as it has the list, which the client uploads.

**After a lost database connection** the answer to a request that stored a list may be lost. So the
server reads the lists again, writes what the logs lack, ends the sessions of removed devices and
sends `ServerUserDevicesChanged` for every account with a list from the time of the outage or the
hour before.

## Video (protocol 36)

Camera video and screen sharing in voice rooms (#89, design
[plan/2026-11-29-video-and-screen-sharing.md](plan/2026-11-29-video-and-screen-sharing.md)).
Protocol 36 fixes the wire (V-A); the server's control plane and relay (V-B, #205,
`server/video.odin`, `server/video_relay.odin`) and the client's networking (V-D, #207,
`client/video_network.odin`, `video_send.odin`, `video_receive.odin`, `video_state.odin`) are
live with no wire change. Only voice participants send and watch; a participant sends at most one
camera and one screen stream.

- **Transport.** ENet channel 3 (`TransportChannel.Video`) carries every video datagram, camera
  and screen alike, unreliable and unsequenced; channel 4 stays reserved. A video datagram has
  the voice datagram's layout, `kind ‖ sequence u64 LE ‖ ciphertext ‖ tag (16)`, with kind
  `VIDEO_DATAGRAM_KIND_FRAGMENT` (`0x02`), the nonce `channel (3) ‖ sequence LE ‖ zeros` and the
  AAD `sessionID ‖ channel ‖ sequence ‖ kind`, under the video keys (the last two of the eight)
  with their own send counter and a 1024-packet replay window. `openVideoDatagram` accepts only
  kind `0x02` and `openVoiceDatagram` only `0x01`. Since protocol 44 a client also sends kind
  `VIDEO_DATAGRAM_KIND_NACK` (`0x03`, `openVideoNackDatagram`) with the same keys, counter and
  window. A datagram older than the window, a replay or
  a bad tag is dropped and counted, never a reason to end the session. The server's router
  hands each session's video halves to the network thread at sign-in
  (`NetworkVideoSessionOpen`, after the voice halves) and keeps no copy; the network thread's
  relay opens each channel 3 datagram and reseals it for every viewer (below). Clients before
  V-D count server video as `WrongChannel`.
- **Fragments** (`common/video_wire.odin`, little-endian, decoded without allocating). An encoded
  frame (sealed first in an encrypted room) is cut into fragments of at most 1200 bytes, each its
  own datagram, so a server datagram is at most 1249 bytes and ENet never fragments it. The
  server forwards fragments without reassembling them.

  | Field | `ClientVideoFragment` | `ServerVideoFragment` |
  | --- | --- | --- |
  | `roomId` u32 | 0 | 0 |
  | `senderUserId` u32 | – | 4 |
  | `kind` u8 (Camera 0, Screen 1, ScreenSound 2) | 4 | 8 |
  | `flags` u8 | 5 | 9 |
  | `layer` u8 (temporal ID bits 0-2, spatial ID bits 3-5) | 6 | 10 |
  | `codec` u8 (VP9 1, Opus 2) | 7 | 11 |
  | `frameNumber` u32 | 8 | 12 |
  | `fragmentIndex` u16 | 12 | 16 |
  | `fragmentCount` u16 | 14 | 18 |
  | `timestamp` u32 (90 kHz) | 16 | 20 |
  | payload (1..1200 bytes) | 20 | 24 |

  Flags: `KEYFRAME` 1, `LAYER_SYNC` 2, `DISCARDABLE` 4, `SEALED` 8 (every fragment in an
  encrypted room, never in others), and since protocol 44 `RESENT` 16, set only by the relay on a
  fragment it repeats for a `VideoNack`; readers ignore unknown bits, except that sound with one does not decode. `RESENT` is not part of the
  frame: the relay clears it on what a sender sends, and a viewer before it opens the frame. `frameNumber` counts one stream
  run's frames from 0 and never wraps; `fragmentCount` is 1..874 (a frame is at most 1 MiB),
  `fragmentIndex` is below it, and every fragment of a frame repeats the header but its index.
  A fragment that is too short, has no or too much payload, a bad index or count, or an unknown
  kind or codec does not decode. Opus goes with ScreenSound and VP9 with the other two
  ([below](#the-sound-of-a-shared-screen-protocol-61)).
- **Encryption in encrypted rooms** (`common/video_e2ee.odin`). No key of its own: the sender
  derives each stream's key from its current voice key (protocol 21),
  `HKDF-SHA256(ikm = voice key, salt = streamSessionId, info = "haychat-video-key-v1" ‖ kind)`,
  where `streamSessionId` is 16 random bytes picked at every start. The whole frame is sealed
  once as `version (1) ‖ keyId (1, the voice generation's low byte) ‖ ciphertext ‖ tag (16)`,
  XChaCha20-Poly1305 with the nonce `frameNumber u32 LE ‖ 20 zero bytes` and the AAD
  `"haychat-video-frame-v1" ‖ server identity key ‖ roomId ‖ senderUserId ‖ epoch (i64 each) ‖
  voiceSessionId ‖ generation ‖ streamSessionId ‖ kind ‖ codec ‖ frameNumber ‖ timestamp ‖ flags
  without SEALED ‖ layer ‖ version ‖ keyId` (128 bytes). A changed kind, codec, layer, flag,
  frame number, timestamp or stream run fails to open. The server still sees frame sizes,
  keyframes, layers and timing.
- **Control messages** (CBOR, wire values 233 to 244; 245 and 246 since protocol 37, below):
  `ClientVideoStart{roomId, kind, streamSessionId, codec, width, height, fps, temporalLayers}`,
  `ClientVideoStop{roomId, kind}`, `ServerVideoStartRejected{roomId, kind, reason}`,
  `ServerVideoStreams{roomId, streams: [{userId, kind, streamSessionId, codec, width, height,
  fps, startedAt, temporalLayers}]}`, `ServerVideoStreamEnded{roomId, kind, reason}`,
  `ClientVideoSubscribe{roomId, userId, kind, quality}` (`VideoQuality` Off 0, Paused 1, Low 2,
  Full 3), `ClientVideoKeyframeRequest{roomId, userId, kind}`,
  `ServerVideoKeyframeRequest{roomId, kind}`, `ServerVideoBitrate{roomId, kind, targetKbps,
  maxWidth, maxHeight, maxFps, paused}`, `ClientVideoReceiverReport{roomId, entries: [{userId,
  kind, framesComplete, framesLost, bytes, intervalMs, fragmentsReceived, fragmentsLost}]}`,
  `ClientAdminSetVideoSettings{settings}` (answered by `ServerAdminActionResult{SetVideoSettings}`)
  and `ServerVideoSettings{settings}`.
- **Settings.** `VideoSettings{cameraEnabled, screenEnabled, maxStreamsPerRoom,
  maxStreamsPerServer, maxTotalKbps, camera, screen}` with `VideoKindLimits{maxKbps, maxWidth,
  maxHeight, maxFps}` per kind, stored in `server_settings` (migration 20) with the defaults
  both kinds on, 10 streams per room, 32 per server, 100000 kbps in all, camera 1500 kbps at
  1280×720 and 30 fps, screen 3000 kbps at 1920×1080 and 30 fps, and bounded (by the router and
  by CHECK constraints) to streams 0..1000 (0: none may start), total 0..10000000 kbps (0: no
  limit), per-kind bitrate 100..50000 kbps, width 160..3840, height 120..2160, frame rate 1..60.
  The server loads them at startup and sends them in `ServerAuthSuccess.video`; an admin's
  `ClientAdminSetVideoSettings` (the shape checked by the router, refused with "Invalid video
  settings"; the admin checked in the statement, refused with "Admin permission required") is
  answered by `ServerAdminActionResult{SetVideoSettings}` ("Saved the video settings" or "Kept
  the video settings") and, when the row changed, `ServerVideoSettings` to every signed-in
  session. A change made in SQL applies at the next start. On a change, a kind turned off ends
  its streams ("Camera video is turned off on this server", "Screen sharing is turned off on this
  server"), lower caps reach running senders as a new `ServerVideoBitrate` (and a stream listed
  larger than the new caps is listed again at the clamped size), and lower stream limits refuse
  only new starts. Since protocol 61 there are two more settings, for the sound of a shared screen.
- **Starting a stream.** `ClientVideoStart` must name a room, a known kind with its codec
  (VP9 for a picture; [sound](#the-sound-of-a-shared-screen-protocol-61) has other rules), 1..8192 pixels
  each way, 1..240 fps and 1..3 temporal layers (else "Invalid video stream"). The checks, in
  order, each refused with `ServerVideoStartRejected{reason}` to the sender only: the session is
  in that room's voice ("Join this room's voice to share video"); the room allows voice ("Voice is
  disabled in this room"); `HAYCHAT_VIDEO_ENABLED` ("Video is disabled on this server"); the kind
  is on (above); the sender holds ShareCamera or ShareScreen in the room ("You may not share your
  camera in this room", "... your screen ..."); no moderator stopped the account's video in the last
  ten minutes ([below](#stopping-someones-video-protocol-58)); fewer than `maxStreamsPerRoom` streams
  in the room
  ("This room has as many video streams as it allows") and `maxStreamsPerServer` on the server
  ("This server has as many video streams as it allows"); and, with a budget, the floors of every
  watched stream plus the new stream's floor times the room's other voice participants within
  `maxTotalKbps` ("Server video bandwidth is full"). A start of a kind the session already sends
  replaces that stream (it does not count against the limits) and gates every viewer on the new
  run's keyframe. The size and rate are clamped to the kind's caps, keeping the aspect ratio
  with even sides. An accepted start sends the sender `ServerVideoBitrate` (its first target, the
  kind's caps, and `paused` while nobody watches) and then every session in the room's voice
  `ServerVideoStreams` with the room's complete list (the clamped size); a session that joins the
  room's voice later gets the list right after its acknowledging `ServerVoiceParticipants` (and
  its voice keys), when the room has streams. A voice re-join never restarts streams.
- **Ending a stream.** `ClientVideoStop` ends it quietly (nothing to stop is a no-op). The server
  ends it, and tells the sender with `ServerVideoStreamEnded{reason}` first, when the session
  leaves voice ("You left voice", also on `ClientLeaveVoice` or a switch to another room), is
  removed from the room or the room is deleted or made text-only (the voice reason), joins voice
  on another device ("joined voice on another device"), loses the kind's room bit ("You may no
  longer share your camera in this room", "... your screen ..."), a moderator stops the account's
  video ([below](#stopping-someones-video-protocol-58)) or the kind is turned off. A disconnect ends
  it with no message. Every end sends the room's voice sessions the list again.
- **Watching.** Every other session in the room's voice is a viewer of each stream: cameras start
  at Low, screens at Off. `ClientVideoSubscribe{quality}` changes this session's quality of one
  stream (its own and missing streams are ignored; an unknown quality is a protocol error); Off
  and Paused forward nothing, Low the base temporal layer, Full every layer the viewer's reports
  allow. A viewer that starts receiving (from Off or Paused, or by joining voice while a camera
  runs) makes the server ask the sender for a keyframe, and the relay forwards that viewer
  nothing of the stream until a `KEYFRAME` frame begins. A stream with no viewer at Low or Full
  is `paused`: the sender should stop encoding until a `ServerVideoBitrate` says otherwise.
- **Keyframe requests.** `ClientVideoKeyframeRequest` reaches the sender as
  `ServerVideoKeyframeRequest{roomId, kind}`: at most one per stream every 500 ms (a request in
  between waits for the interval, so the sender gets one, not none), and each viewer session may
  ask 4 times a second; the rest are dropped. A sender should still send a keyframe every 10 s
  (camera) or 30 s (screen). A viewer whose first keyframe did not get through, because the sender
  or the relay dropped it, receives nothing at all, whatever the sender sends after it: a client
  that gets no keyframe after it started to receive a stream should ask for one (#358).
- **Lost fragments** (protocol 44, #223). A viewer asks the relay for fragments it is missing
  with a `VideoNack` (`common/video_wire.odin`), a channel 3 datagram of its own kind: it reaches
  the network thread, which holds the fragments, without the router and without waiting behind
  the control channel's reliable packets, and one that is lost is simply sent again.

  | Field | Offset |
  | --- | --- |
  | `roomId` u32 | 0 |
  | `senderUserId` u32 (whose stream) | 4 |
  | `kind` u8 | 8 |
  | entry count u8 (1..16) | 9 |
  | entries of 13 bytes: `frameNumber` u32, `block` u8 (0..13), `mask` u64 | 10 |

  Bit *n* of an entry's mask is fragment `block × 64 + n` of that frame; an entry with every bit
  set asks for a frame the viewer saw nothing of. Any other length or count, an unknown kind, a
  block above 13 or an empty mask does not decode, and nothing in it is trusted further.

  The relay keeps the fragments of each stream it forwarded in the last 300 ms, while somebody
  watches (at most 1024 fragments and 512 KiB, and one more such cache for every further 6 Mbit/s
  of the stream's target, up to eight, #284; 128 caches at once for all streams; a new keyframe
  clears them, and the end of the stream frees them). It sends a missing one again only to the
  viewer that asked, only of a stream that viewer watches and a frame the relay forwarded to it,
  at or below its current layer: the same bytes with `RESENT` set, in a new datagram with that
  viewer's key and next sequence number. The end-to-end seal of an encrypted room is inside those
  bytes and stays as it is. Limits: 300 NACKs a second per session, which also count against its
  packet and byte limits; each fragment at most three times to one viewer; and repairs must fit
  the viewer's budget for the stream (1.5 × the target, which originals are charged to first) and
  the server's `maxTotalKbps`, so asking never brings more traffic than the budgets allow. What is
  not sent is counted and not answered. A NACK for a stream the viewer does not watch, that does
  not exist, or in another room gets the same silence.

  A repaired fragment still counts as lost: `fragmentsLost` in the receiver report is what the
  network lost before any repair, `fragmentsReceived` the ones that came by themselves (a frame
  the viewer never saw anything of counts as one lost fragment), while `framesLost` is what
  stayed lost. Were repaired ones left out, a link that is too small would look fine until the
  repairs failed too.
- **Receiver reports.** `ClientVideoReceiverReport` (at most 64 entries, counts not negative and
  at most 10,000,000, `intervalMs` 1..60000, else "Invalid video receiver report"; one a second
  per session counts, a report sooner than 900 ms after the last is ignored) moves each Full
  viewer's highest temporal layer by the fragments the network lost over its last three reports:
  above 10% it drops a layer (after at least two reports at the layer), below 6% for five seconds
  it adds one back. Until protocol 44 it went by one report's frames, 10% and 2%; with repair a
  few percent of lost fragments cost no frames, so they cost no layer either.
  The relay moves a viewer up only at a `LAYER_SYNC` frame and down at once.
- **Targets.** Once a second and on every change, each stream's target starts at its kind's
  `maxKbps`; the stream's loss at the server (fragments missing from gaps in `frameNumber` and
  `fragmentIndex`) lowers its ceiling to 85% of what the stream may send above 5% over two
  seconds and raises it by 5% below 1% for five seconds, and the target is the lower of the
  ceiling and the kind's cap (so a cap lowered and raised again brings the target straight
  back); while `Σ target × viewers` (Low and Full; a viewer that reports *p*% of its fragments
  lost counts 100 / (100 − *p*) times, at most twice, for its repairs) exceeds `maxTotalKbps`, every
  watched stream is scaled by one factor, never below its floor (camera 150 kbps, screen 300 kbps,
  or the kind's cap if lower). A sender hears a new `ServerVideoBitrate` when its target moves by
  more than 10%, when the budget's scaling lowers it at all (#238), when `paused` flips or when
  the caps change, at most once per 500 ms per stream.
- **The admin's video load** (protocol 37, #237).
  `ClientAdminVideoLoad{}` asks for the server's video load right now; the server answers the
  asking session alone with `ServerAdminVideoLoad{load}`, `VideoLoad{rooms, cameraStreams,
  screenStreams, pausedStreams, viewers, maxTotalKbps, demandKbps, allocatedKbps, scaledStreams,
  floorStreams, measuredKbps}`: the rooms with streams, the streams of each kind, those no viewer
  watches at Low or Full (paused, outside the budget), the forwarded (stream, viewer) pairs, the
  budget, `Σ target × viewers` (counted as under Targets) before (`demandKbps`) and after
  (`allocatedKbps`) the budget scaled the targets, the streams the budget lowered and how many of
  them sit at their floor, and the video bytes the relay sent in the last second the router
  measured, in kbps. Only
  admins may ask (refused with "Admin permission required"); the answer comes from the router's
  memory, so the check is the session's permissions, which a role change updates at once, made
  from a client or in SQL (#75). A client checks the counts are
  consistent (`common.videoLoadIsValid`) and treats anything else as a protocol error. HayChat
  clients ask when Server settings opens on an admin's server and every 2 seconds while it stays
  open.
- **What the relay forwards.** Per datagram: a known peer in a room with streams, its packet and
  byte buckets (`HAYCHAT_VIDEO_MAX_PACKETS_PER_SECOND`, `HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION`,
  each with one second's burst), the video key and replay window, a fragment that decodes, names
  the sender's voice room and an active stream of the sender with its codec; `SEALED` on every
  fragment in an encrypted room, with a first fragment (index 0) starting with the sealed version
  byte, and never in a plaintext room; the stream's byte bucket of 1.5 × the target the sender was
  last told (payload bytes, for sound the headers too; one second's burst); then each viewer's keyframe gate and layer
  filter, decided once per frame at its first fragment so a frame is forwarded whole or not at
  all (fragments of a frame whose first fragment arrives after a newer frame's go to nobody).
  The server announces the two per-session caps in `ServerAuthSuccess.videoSession`
  (`VideoSessionLimits{maxPacketsPerSecond, maxKbps}`, protocol 41, #231), fixed while it runs,
  so that senders can stay under them.
  Every drop is counted by reason and none ends a session. Fragments go to each viewer unchanged
  but for `senderUserId`, never back to the sender.
- **The relay's drops** (protocol 44, #232). When the relay dropped datagrams of a stream, its
  sender gets `ServerVideoDrops{roomId, kind, streamSessionId, streamDrops: [{reason, count}],
  sessionDrops: [{reason, count}]}`, at most once a second per stream and only when a count rose.
  The counts are totals since the run began, each reason (`VideoDropReason`, pinned 0 to 17) at
  most once. `streamDrops` are fragments the relay knew to be this stream's (`StreamRateLimited`,
  `WrongCodec`, `NotSealed`, `UnexpectedSeal`); `sessionDrops` are datagrams of the whole session
  dropped before the stream was known, such as over its packet or byte limit (`RateLimited`,
  `ByteLimited`), which are never opened. A client refuses an unknown or repeated reason and
  ignores a report about an earlier run.
- **What a HayChat client does** (V-D). *Sending:* `ClientVideoStart` only after its own voice
  join was acknowledged, with a fresh `streamSessionId`, the encoder's size and rate and three
  temporal layers (L1T3); nothing is sent before the first `ServerVideoBitrate`, which sets the
  encoder's target, the caps (with the user's own, the smaller wins) and `paused`; every run and
  every resumption begins with a keyframe, as does the answer to a `ServerVideoKeyframeRequest`.
  A frame's fragments go out before the next frame's, spread over half a frame interval and held
  to 1.5 × the target by a token bucket with one second's burst (the relay's own); all of a
  session's streams together are held to 95% of `ServerAuthSuccess.videoSession`'s caps, over
  whole datagrams, and their encoder targets are scaled down together when they would not fit,
  so a server with low caps gets a lower quality rather than frames the relay drops. In an
  encrypted room every frame is sealed under the key derived from the sender's current voice key
  (a new voice key switches at the next frame), and a frame without a key is dropped, never sent
  unsealed. A source that ends or fails ends the stream with `ClientVideoStop`; a voice re-join
  after a reconnect starts the wanted streams again with new `streamSessionId`s, and leaving
  voice drops them. *Receiving:* fragments are reassembled per stream and frames decoded in
  order. A missing fragment is asked for 10 ms after a later one arrived, again when the answer
  is overdue by the measured round trip, at most three times and never when the answer would come
  more than 300 ms after it was missed; frames after it wait that long at most. The top layer is
  repaired only up to a round trip of 60 ms and a middle one up to 150 ms, since waiting for
  frames others do not need would stall the ones that arrived. A frame that cannot be repaired is
  given up, as is one older than a keyframe that began to arrive. Unfinished frames hold at most
  3520 fragments a stream (4.2 MB; the oldest goes when they are used up), and a frame's
  `fragmentCount` alone reserves nothing, so a viewer's memory is bounded by what a sender sends:
  5.7 MB a stream at most, 0.5 MB for one fragment each of the largest frames. From the
  stream's `temporalLayers` (protocol 41, #233) and the frames since the last keyframe a client
  knows each frame number's layer (three layers repeat 0, 2, 1, 2 after a keyframe, two repeat
  0, 1, one has only layer 0; a sender must follow these patterns), so frames of the
  layers it receives that never came count as lost and the layers the relay filters do not, nor
  what other viewers were sent while the stream was Off or Paused here: after it the count starts
  over at the keyframe the relay starts with (#376), which counts itself when nothing of it comes. A
  lost base frame (or one that does not decode or open) stops decoding until a keyframe, which
  it asks for at once and then once a second while it waits and none is arriving, at most four a second in all, but
  never for a picture above the size limit or while the sender's voice key is missing (the voice
  key request covers that). When no keyframe arrives at all after the server began to forward a
  stream (a subscription at Low or Full, also after Paused; a camera's first list; a new run), it
  asks after 2 s and again 2, 4 and then every 8 s later (#358). It asks for nothing of a stream
  that is Off or Paused. Once a second it reports every stream that sent or lost anything.
  Cameras are left at the server's Low unless `video_receive_cameras` is off (then Off); screens
  stay Off until the user watches; while the main pane shows another room every subscription is
  sent as Paused (V11), and a placement layer's wish waits 500 ms before it is sent.

### Stopping someone's video (protocol 58)

`ClientAdminStopVideo{userId, reason}` (277, #230) ends every stream the account sends, camera and
screen, and lets it start none for ten minutes (`common.VIDEO_STOP_BLOCK_MINUTES`), in every room and
from every device. Voice and chat go on.

- **Who may** is who may kick the account: an admin, or a holder of KickMembers who ranks above it.
  The checks, the reason (at most 256 bytes, cleaned the same way) and the count per minute are the
  kick's. The refusals: "You do not have permission to stop people's video", "You cannot stop your own
  video this way", "Remove the admin role before stopping an admin's video", "You can only stop the
  video of people who rank below you" and "Unknown user".
- **The answer** is `ServerAdminActionResult{StopVideo, userId}` ("bob cannot share video for 10
  minutes"). It is the same when the account shares nothing or is offline, and the ten minutes start
  then too. Every stop is in the moderation log (StopVideo 15).
- **The account's session** that was sharing gets `ServerVideoStreamEnded` for each stream: "A
  moderator stopped your video. You can share again in 10 minutes. Reason: …", without the last
  sentence when no reason was given. A start meanwhile is refused with `ServerVideoStartRejected` and
  the same text, with the minutes that are left, rounded up. Neither says who it was. An account that
  shared nothing learns of the stop only from such a refusal.
- **The ten minutes** belong to the account: a voice re-join, another room or device, a new
  connection and a kick do not end them. Another stop starts them again; there is no way to end them
  early. They are kept in the server's memory only, so a restart of the server forgets them.

### The sound of a shared screen (protocol 61)

The sound of what somebody shares is a third kind of stream on the video channel (#226,
[plan](plan/2027-01-02-shared-sound.md)): `ScreenSound` (2) with the codec `Opus` (2), 48 kHz in
frames of 20 ms. It belongs to its sender's screen share, and only who asks for it gets it. What the
[video protocol](#video-protocol-36) says holds for it too, with these differences:

- **Fragments.** One frame is one fragment: `fragmentIndex` 0 of `fragmentCount` 1, `layer` 0, and no
  flags but `SEALED` and `RESENT`. The payload is one Opus packet of at most 700 bytes, in an
  encrypted room sealed (18 bytes more). Anything else, and a codec that does not belong to the kind,
  does not decode. `frameNumber` counts the frames that are sent, so a pause leaves no gap.
  `timestamp` is when the frame's first sample was played at the sharer, on the screen's 90 kHz
  clock: 1800 more with each frame, and a step of 3600 or more is a pause. The stream key has the
  kind in it like the others.
- **Twice.** A sender sends each frame again with the next one, the same bytes without a mark (`S19`
  in the plan). In an encrypted room it is the same sealed frame: nothing is sealed twice under one
  nonce.
- **Starting.** `ClientVideoStart` has width, height and fps 0, one temporal layer and Opus. The
  checks are those of a screen (ShareScreen), and the session's own screen must run in the same room
  ("Share your screen first"), and sound must be on ("Sharing sound is turned off on this server").
  `ServerVideoStreams` lists it with the same zeros. It does not count against
  `maxStreamsPerRoom` and `maxStreamsPerServer`.
- **Ending.** It ends with its screen: whatever ends that one, also a new start that replaces it, ends
  the sound first, with the same reason. Its own stop or its setting ends it alone.
- **Watching.** Everybody starts at Off, and the only other quality is Full: Low and Paused are
  refused like an unknown one. It has no keyframes, so the relay forwards it from the next frame on,
  and `ClientVideoKeyframeRequest` for it is a protocol error.
- **What the relay does.** It keeps the last 64 frame numbers of each stream of sound. A frame that it
  has seen goes no further: that is not a drop, `ServerVideoDrops` does not name it, and the stream's
  byte bucket does not pay for it (the session's two buckets have). For a new one that bucket pays
  what goes out to one viewer, the payload and 49 bytes of headers. One that is new goes to every
  viewer at Full, also when a newer one went before it, and into the cache for repairs. A frame counts
  as lost when its number leaves those 64 without having come. A `VideoNack` gets any frame that the
  cache has.
- **Targets.** Its floor is its cap, so the budget is never met by scaling it, only the pictures. In
  the budget each viewer of it counts 27 kbps more, for the headers of 50 datagrams a second.
  `VideoLoad` has it in the three sums in kbps and in no count.
- **HayChat's client** sends and plays it (`client/sound_send.odin`, `client/sound_playout.odin`). It
  has no capture of what the computer plays and no button yet: only the harness shares a tone or a
  file (`sound-source`) and listens (`sound-sink`), and any other client asks for nothing. It leaves
  the copy out when sound would take more than a quarter of one of the session's caps, sends nothing
  after a second of silence, and asks for lost frames with at most 60 `VideoNack`s a second, which
  its pictures do not get meanwhile.
- **Settings.** `VideoSettings.screenSoundEnabled` (default on) and `screenSoundMaxKbps` (default 128,
  64..256), stored in `server_settings` (migration 39).

## End-to-end encryption primitives

`common/e2ee.odin` holds the building blocks of the end-to-end encryption design
([plan/e2ee-design.md](plan/e2ee-design.md)). Protocol 16 uses the encryption key bundle and
safety numbers, protocol 17 the direct message envelopes and the signed plaintext fallback,
protocol 18 the member log, protocol 19 the sender chains, their distributions and sealed
room messages, protocol 20 the forwarded chains of Full history rooms, protocol 21 the
voice key envelopes (sealed voice payloads are in `common/voice_e2ee.odin`), protocol 22
the signed plaintext room messages, protocol 39 the version 2 encryption key bundle, and
protocol 40 the version 2 sealed envelope (hybrid ML-KEM-768 + X25519 wraps).

- **What is there.** The signed encryption key bundle (version 2: the X25519 and ML-KEM-768
  keys, signed by the identity key; version 1, X25519 only, is kept for measurements),
  sealed envelopes (one random message key wrapped per recipient, the body sealed with
  XChaCha20-Poly1305, the whole envelope signed with Ed25519; version 2 wraps with ML-KEM-768
  and X25519 and signs a core that names each wrap's SHA-256, and version 1 still opens), the AAD builders for direct
  messages, room key distributions and room messages, the signed plaintext fallback and signed
  plaintext room messages, padding to
  256-byte blocks, sender chains, sealed room messages, the signed member log with its replay
  rules, and safety numbers.
- **Byte layouts.** Every structure has a fixed, versioned, little-endian layout, documented byte
  for byte at the top of the file. Later protocol versions carry them as CBOR byte strings, so
  signed bytes never depend on a CBOR encoder.
- **Opening.** Every procedure that opens or verifies checks the signature against the caller's
  pinned identity key before it touches key material, and each failure has its own error value
  (`E2EEError`, `RoomLogError`); nothing is retried with another key.
- **Known answers.** `common/e2ee_test.odin` and `common/voice_e2ee_test.odin` pin vectors
  produced by `dev/tools/e2ee-vectors.py`, an independent implementation with Python's
  `cryptography` package and its own pure-Python ML-KEM-768 (checked against NIST ACVP vectors
  in `dev/tools/acvp-ml-kem-768.json`). Rerun it after changing a layout, a domain string or an HKDF label.
