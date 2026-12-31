package common

import "core:crypto"
import "core:crypto/_mlkem"
import "core:crypto/chacha20poly1305"
import "core:crypto/ed25519"
import crypto_hash "core:crypto/hash"
import "core:crypto/hkdf"
import "core:crypto/mlkem"
import "core:crypto/sha2"
import "core:crypto/x25519"
import "core:encoding/endian"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// End-to-end encryption primitives (docs/plan/e2ee-design.md, sections 2.2, 3.5, 4, 6.2-6.5).
//
// Pure procedures on caller buffers: no globals, no protocol messages, no I/O. The server's
// validation and both clients share them. The protocol carries these byte strings inside CBOR
// byte strings (design 9.1), so the signed bytes never depend on a CBOR encoder's choices.
//
// Conventions for every layout below:
//
// - Integers are little-endian. Fields the protocol holds as `int` (user, room IDs, epochs,
//   log versions) are i64. Fixed-size fields have no length prefix; variable fields are preceded
//   by their count or byte length. Decoders refuse trailing bytes, so each value has exactly one
//   encoding.
// - Every signature is Ed25519 by an identity key over DOMAIN || ... . The domain strings are
//   prefix-free among themselves and all longer than 32 bytes once their fields follow, so none
//   can be read as another, nor as the 32-byte transcript hashes the transport handshake signs.
// - Every failure returns its own error value. Opening procedures verify the signature against
//   the caller's pinned identity key before they touch any key material, and never retry with
//   another key (design 4.1).
// - Every plaintext that is sealed is padded first (padPlaintext): a 0x80 byte, then zeros to the
//   next multiple of E2EE_PADDING_BLOCK. A ciphertext is the padded plaintext followed by the
//   16-byte Poly1305 tag.
//
// Encryption key bundle, version 2 (protocol 39, docs/plan/2026-12-04-post-quantum.md 4.2):
// the identity key's Ed25519 signature over
//
//   "haychat-e2ee-encryption-key-v2" || identityPublicKey (32) || encryptionPublicKey (32)
//   || kemAlgorithm (1, KEMAlgorithm: 1 = ML-KEM-768) || kemPublicKey (1184, the FIPS 203
//   encapsulation key) || createdAtUnixSeconds (u64)
//
//   1287 bytes (ENCRYPTION_KEY_BUNDLE_V2_SIGNED_SIZE). A valid bundle has an X25519 key that is
//   not of small order and an ML-KEM key that passes FIPS 203's encoding (modulus) check
//   (checkEncryptionKeyBundle). Version 1 ("haychat-e2ee-encryption-key-v1" || identity ||
//   encryption key || createdAt, 102 bytes) had no ML-KEM key; only the benchmarks still sign
//   it. A profile keeps its ML-KEM key as the 64-byte FIPS 203 seed d || z (PQ7).
//
// Encryption key bundle digest (protocol 43, #259): what a client compares with its pins at
// sign-in instead of fetching every bundle. SHA-256 over
//
//   "haychat-e2ee-key-digest-v1" || identityPublicKey (32) || encryptionPublicKey (32)
//   || kemAlgorithm (1) || SHA-256(kemPublicKey) (32) || createdAtUnixSeconds (u64)
//
//   131 bytes. It covers every field the bundle's signature does, the ML-KEM key through its own
//   SHA-256, because that hash is all a pin keeps of the key (key store format 5). It is not
//   signed and proves nothing: it only tells a client whether fetching the bundle is worth it.
//
// Encryption key ID (protocol 49, forward secrecy design 7.1, D29): the name of one encryption
// key of an account, which every version 3 wrap carries. The first 8 bytes of SHA-256 over
//
//   "haychat-e2ee-key-id-v1" || encryptionPublicKey (32) || SHA-256(kemPublicKey) (32)
//
//   A client computes it from a pin; the server has it as a generated column
//   (user_encryption_keys.key_id). It names the key, not the bundle: signing the same keys again
//   with another createdAt keeps the ID.
//
// SealedEnvelope, version 1 (design 4.1). At most SEALED_ENVELOPE_V1_MAX_BYTES (8192) in
// total. No client seals version 1 since protocol 40 and the server takes none; openEnvelope
// opens it forever, for stored history.
//
//   offset        size   field
//   0             1      version = 1
//   1             1      kind (EnvelopeKind: 1 DirectMessage, 2 SenderKey, 3 RoomKeyForward,
//                          4 VoiceKey)
//   2             32     ephemeralKey: X25519 public key, fresh per envelope
//   34            2      wrapCount u16 (1..SEALED_ENVELOPE_MAX_WRAPS)
//   36            56*n   wraps, each KeyWrap:
//                          +0  8   recipientUserId i64 (> 0, unique within the envelope)
//                          +8  48  wrappedKey: XChaCha20-Poly1305 of the 32-byte message key
//                                  under wrapKey_R with the all-zero nonce and no AAD,
//                                  ciphertext (32) || tag (16)
//   w = 36+56n    24     nonce (random)
//   w+24          4      ciphertextLength u32 = 16 + 256*k, k >= 1
//   w+28          m      ciphertext: XChaCha20-Poly1305(K, nonce, pad(plaintext), AAD) || tag
//   w+28+m        64     signature: Ed25519(sender identity key,
//                          "haychat-e2ee-envelope-v1" || AAD || bytes [0, w+28+m))
//
//   ss_R      = X25519(ephemeralPrivate, R.encryptionPublicKey)   (all zeros is refused)
//   wrapKey_R = HKDF-SHA256(ikm = ss_R, salt = ephemeralKey || R.encryptionPublicKey,
//                           info = "haychat-e2ee-wrap-v1" || kind (1) || AAD), 32 bytes
//
//   The AAD is not carried; both sides rebuild it (makeDirectMessageAAD, makeRoomKeyAAD,
//   makeRoomKeyForwardAAD, makeVoiceKeyAAD) and it is at most E2EE_AAD_MAX_BYTES.
//
// SealedEnvelope, version 2 (protocol 40, docs/plan/2026-12-04-post-quantum.md 2, 5.1): a
// signed core and one hybrid ML-KEM-768 + X25519 wrap per recipient after it. The whole
// envelope is core || wraps (at most SEALED_ENVELOPE_MAX_BYTES, 640 KiB); the core alone is at
// most SEALED_ENVELOPE_CORE_MAX_BYTES (12 KiB). The server stores and relays a room key or
// voice key envelope split (PQ2): each recipient gets the core and its own wrap. Direct
// messages (at most SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES, 20 KiB) go up whole, and since
// protocol 54 come back split as well (direct_message_wraps.odin).
//
//   core:
//   offset        size   field
//   0             1      version = 2
//   1             1      kind (EnvelopeKind, as in version 1)
//   2             1      kemAlgorithm (KEMAlgorithm: 1 = ML-KEM-768)
//   3             32     ephemeralKey: X25519 public key, fresh per envelope
//   35            2      wrapCount u16 (1..SEALED_ENVELOPE_MAX_WRAPS)
//   37            40*n   directory, one entry per wrap in wrap order:
//                          +0  8   recipientUserId i64 (> 0, unique within the envelope)
//                          +8  32  SHA-256 of that recipient's whole wrap
//   d = 37+40n    24     nonce (random)
//   d+24          4      ciphertextLength u32 = 16 + 256*k, k >= 1, at most
//                          SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES
//   d+28          m      ciphertext: XChaCha20-Poly1305(K, nonce, pad(plaintext), AAD) || tag
//   d+28+m        64     signature: Ed25519(sender identity key,
//                          "haychat-e2ee-envelope-v2" || AAD || bytes [0, d+28+m))
//
//   wrap (ENVELOPE_V2_WRAP_SIZE, 1144 bytes):
//   0     8     recipientUserId i64 (equal to its directory entry's)
//   8     1088  kemCiphertext: ML-KEM-768 encapsulation to R.kemPublicKey
//   1096  48    wrappedKey: XChaCha20-Poly1305 of the 32-byte message key under wrapKey_R
//                 with the all-zero nonce and no AAD, ciphertext (32) || tag (16)
//
//   (kemCiphertext, ss_mlkem) = ML-KEM-768.Encaps(R.kemPublicKey)
//   ss_x25519 = X25519(ephemeralPrivate, R.encryptionPublicKey)   (all zeros is refused)
//   wrapKey_R = HKDF-SHA256(ikm = ss_mlkem || ss_x25519,
//                           salt = ephemeralKey || R.encryptionPublicKey,
//                           info = "haychat-e2ee-wrap-v2" || kind (1) || kemAlgorithm (1)
//                                  || SHA-256(kemCiphertext) || SHA-256(R.kemPublicKey) || AAD),
//               32 bytes
//
//   The signature covers the directory, so the digests bind every wrap to the signed core: the
//   server checks each wrap against its entry without any key (checkEnvelopeV2Structure), and
//   a recipient checks its own before decapsulating (openEnvelopeV2). Recipients without an
//   ML-KEM key get no wrap (PQ1). No client seals version 2 since protocol 49 and the server takes
//   none; openEnvelope opens it forever, for stored history.
//
// Key commitment (protocol 49, forward secrecy design D39): what ties a sealed body to one message
//   key, SHA-256 based and inside the signed bytes of a version 3 envelope and a version 2
//   SealedRoomMessage:
//
//     keyCommitment = HKDF-SHA256(ikm = messageKey, salt = none,
//                                 info = "haychat-e2ee-key-commitment-v1")
//
//   XChaCha20-Poly1305 authenticates a body under a key but does not commit to the key. Everyone
//   who holds a message key compares it with the commitment before opening the body, so all who
//   can open one signed message read the same text.
//
// SealedEnvelope, version 3 (protocol 49, forward secrecy design 7.1, D36): version 2 with four
// differences. A wrap begins with the account *and* the ID of the key it was made for; the wraps
// are in ascending order of the two, no pair twice; and the core names them all by the root of a
// hash tree instead of a directory, so a recipient needs only the core, its own wrap and the
// hashes from that wrap to the root; and the core has the key commitment above. An account may
// have several wraps, one per key: today it has one key, and nothing here says so. The same
// limits as version 2.
//
//   core:
//   offset        size   field
//   0             1      version = 3
//   1             1      kind (EnvelopeKind, as in version 1)
//   2             1      kemAlgorithm (KEMAlgorithm: 1 = ML-KEM-768)
//   3             32     ephemeralKey: X25519 public key, fresh per envelope
//   35            2      wrapCount u16 (1..SEALED_ENVELOPE_MAX_WRAPS)
//   37            32     wrapRoot: the root of the tree over all wraps
//   69            32     keyCommitment, of the message key
//   101           24     nonce (random)
//   125           4      ciphertextLength u32, as in version 2
//   129           m      ciphertext, as in version 2
//   129+m         64     signature: Ed25519(sender identity key,
//                          "haychat-e2ee-envelope-v3" || AAD || bytes [0, 129+m))
//
//   wrap (ENVELOPE_V3_WRAP_SIZE, 1152 bytes):
//   0     8     recipientUserId i64 (> 0)
//   8     8     recipientKeyId: the encryption key ID above
//   16    1088  kemCiphertext, as in version 2
//   1104  48    wrappedKey, as in version 2 (the same derivation and the same label,
//                 "haychat-e2ee-wrap-v2")
//
//   tree (RFC 9162, 2.1.1): leaf = SHA-256(0x00 || wrap), node = SHA-256(0x01 || left || right).
//   wrapPath (RFC 9162, 2.1.3): the 32-byte hashes that lead from a wrap's leaf to the root, the
//   leaf's neighbour first, at most ENVELOPE_V3_PATH_MAX_BYTES; wrapPosition counts from 0.
//
//   The server checks a whole envelope without any key (checkEnvelopeV3Structure), keeps the leaf
//   hashes and computes a recipient's path when it sends its wrap. A recipient checks the
//   signature, the kind, its wrap's path and, with the key from the wrap, the commitment
//   (openEnvelope). The key ID in the wrap says which of the recipient's keys opens it; no other
//   key is tried (UnknownWrapKey).
//
//   Protocol 59 (#86, MD6) has kind 5, OwnDevice, only in this version: from one device to the
//   others of its account. Its AAD and what is in it are in common/own_device_messages.odin.
//
// SealedDirectMessagePlaintext (design 4.4): CBOR map {"content": text}, content 1..
//   CHAT_MESSAGE_MAX_BYTES bytes of UTF-8. encodeSealedDirectMessagePlaintext writes the one
//   canonical encoding A1 67 "content" <text header> <bytes>; the decoder accepts a map of up to
//   16 unique text keys in any order and skips unknown ones, so later fields (replies, edits)
//   can be added inside. It refuses indefinite lengths and trailing bytes. Sealed room messages
//   carry the same plaintext.
//
//   Protocol 27 (attachments plan D12, D15): an optional "attachments" key, an array of 1..
//   ATTACHMENTS_PER_MESSAGE_MAX maps, each with exactly these keys (unknown ones skipped):
//
//     "blobId" bytes(16)   the server's blob ID, which the outer attachment list repeats
//     "key"    bytes(32)   the file key (common/attachment_e2ee.odin)
//     "sha256" bytes(32)   SHA-256 of the stored blob (header and every sealed chunk)
//     "size"   uint        the file's size before padding
//     "name"   text        attachmentNameIsValid
//     "type"   text        attachmentMediaTypeIsValid
//
//   Protocol 52 (#142): a picture may have its size as shown after them, the way
//   attachmentPictureSizeIsValid says, and an entry without one leaves both keys out:
//
//     "width"  uint        1..65535
//     "height" uint        1..65535
//
//   A size the rule does not allow, or half of one, reads as none and the message stays valid. A
//   side that is no unsigned integer is malformed, like any other key's value of a wrong type:
//   the message does not open.
//
//   With attachments the content may be empty (0..CHAT_MESSAGE_MAX_BYTES bytes); without them
//   it may not. encodeSealedMessagePlaintext writes the canonical form: the map A1 or A2 with
//   "content" first, every entry map A6 (A8 with a size) with its keys in the order above, and
//   every head in its shortest form. Old messages have no "attachments" key and decode as before.
//   Blob IDs are distinct within a message.
//
//   Protocol 30 (#76 M2, docs/plan/2026-11-19-message-edit-delete.md): a sealed edit is an
//   ordinary sealed room message or direct message envelope, whose clientMessageId is the
//   edit's, with an optional key in its plaintext:
//
//     "replaces" bytes(16)   the edited message's clientMessageId (never all zero)
//
//   An edit's plaintext has no "attachments" (D9: an edit changes the text only), and its
//   content is 0..CHAT_MESSAGE_MAX_BYTES bytes: it may be empty only when the edited message
//   has files, which the client checks against the original. The canonical form is A2
//   "content" <text> "replaces" 50 <16 bytes>. The decoder refuses a "replaces" of another
//   type or length, and a plaintext with both "replaces" and "attachments". A new message has
//   no "replaces" and encodes byte for byte as before; a client treats a new message that has
//   one, and an edit without one, as invalid.
//
// SenderKeyDistribution plaintext, version 1 (design 6.4), 69 bytes, sealed in a SenderKey
//   envelope:
//
//   0   1   version = 1
//   1   8   roomId i64 (> 0)
//   9   8   epoch i64 (> 0)
//   17  16  chainId
//   33  4   startIndex u32 (< SENDER_CHAIN_MAX_MESSAGES): the index chainKey belongs to
//   37  32  chainKey
//
//   The same plaintext travels in a RoomKeyForward envelope (design 6.6, Full history rooms):
//   one member forwards a chain it holds, its own or another member's, to one newcomer. The
//   envelope has exactly one wrap, for the recipient, is signed by the forwarder, and is sealed
//   under makeRoomKeyForwardAAD, which names the chain's original sender, the forwarder and the
//   recipient. Messages of the chain are still signed by the original sender, so a forwarder
//   can give access to a chain but never forge a message in it.
//
// VoiceKeyPlaintext, version 1 (e2ee-voice-design.md 3.1), 77 bytes, sealed in a VoiceKey
//   envelope with one wrap per member of the epoch in the sender's verified log, the sender
//   excluded, under makeVoiceKeyAAD:
//
//   0   1   version = 1
//   1   8   roomId i64 (> 0)
//   9   8   epoch i64 (> 0): the verified log version the key is for
//   17  16  voiceSessionId: random, one per voice join
//   33  4   generation u32: from 0, one more on every rotation within the voice session
//   37  8   createdAtUnix i64: seconds by the sender's clock
//   45  32  voiceKey: 32 random bytes, used by one voice engine only (common/voice_e2ee.odin)
//
//   The opener checks that the plaintext repeats the AAD's fields. Voice keys are never stored
//   or forwarded by anyone: the server keeps the latest envelope per voice participant in
//   memory only.
//
// Signed plaintext messages with attachments (protocol 27, attachments plan D14). A message
//   with no attachment signs the v1 bytes (signPlaintextDirectMessage,
//   signPlaintextRoomMessage), so stored history still verifies; one with 1..
//   ATTACHMENTS_PER_MESSAGE_MAX attachments signs, under "haychat-dm-plain-v2" or
//   "haychat-room-plain-v2", the same fields prefix as v1 followed by
//
//     contentLength u32 || content (0..CHAT_MESSAGE_MAX_BYTES bytes)
//     || count u8 (1..ATTACHMENTS_PER_MESSAGE_MAX)
//     || for each attachment, in the message's order:
//          blobId (16) || sha256 (32) || size u64 || nameLength u16 || name
//          || typeLength u16 || type
//
//   Protocol 52 (#142): when any of the attachments states a picture's size, the labels are
//   "haychat-dm-plain-v3" and "haychat-room-plain-v3", and every attachment, also one without a
//   size, ends with
//
//          || width u16 || height u16
//
//   The verifier picks the label from the attachments (none v1, no size v2, else v3), so there is
//   one form for each message, and a server that adds, changes or strips an attachment or a size
//   makes the signature fail. AttachmentRef.removed and removalKind are the server's and are not
//   signed.
//
// Signed edits and deletes (protocol 30, #76, docs/plan/2026-11-19-message-edit-delete.md).
//   Every one is signed by the author's identity key. original is the edited or deleted
//   message's clientMessageId and edit the edit's own new random one (never equal); content is
//   0..CHAT_MESSAGE_MAX_BYTES bytes (empty only for a message with attachments, which the
//   server checks):
//
//     "haychat-room-edit-v1" || serverIdentityPublicKey (32) || roomId (i64)
//       || senderUserId (i64) || original (16) || edit (16) || contentLength u32 || content
//     "haychat-dm-edit-v1" || serverIdentityPublicKey (32) || senderUserId (i64)
//       || recipientUserId (i64) || original (16) || edit (16) || contentLength u32 || content
//     "haychat-room-delete-v1" || serverIdentityPublicKey (32) || roomId (i64)
//       || senderUserId (i64) || original (16)
//     "haychat-dm-delete-v1" || serverIdentityPublicKey (32) || senderUserId (i64)
//       || recipientUserId (i64) || original (16)
//
//   The labels are their own (no label is a prefix of another), so an edit's signature is
//   never a message's, a delete's or the other conversation kind's. Binding original, the
//   conversation and the sender, they cannot be moved to another message. An edit of a sealed
//   message is a SealedRoomMessage or a direct message envelope instead (D11), signed as those
//   are.
//
// SealedRoomMessage, version 1 (design 6.5). At most SEALED_ROOM_MESSAGE_MAX_BYTES in total.
//
//   0       1   version = 1
//   1       8   epoch i64 (> 0)
//   9       16  chainId
//   25      4   index u32 (< SENDER_CHAIN_MAX_MESSAGES)
//   29      24  nonce (random)
//   53      4   ciphertextLength u32 = 16 + 256*k, k >= 1
//   57      m   ciphertext: XChaCha20-Poly1305(messageKey_index, nonce, pad(plaintext), AAD)
//   57+m    64  signature: Ed25519(sender identity key,
//                 "haychat-room-message-v1" || AAD || bytes [0, 57+m))
//
// SealedRoomMessage, version 2 (protocol 49): version 1 with the key commitment of
// messageKey_index after the index. The signature's label is the same; the version byte is signed.
//
//   0       29  as version 1, with version = 2
//   29      32  keyCommitment
//   61      24  nonce (random)
//   85      4   ciphertextLength u32, as in version 1
//   89      m   ciphertext, as in version 1
//   89+m    64  signature, over the bytes [0, 89+m)
//
// RoomLogEntry, format 1 (design 6.2). At most ROOM_LOG_ENTRY_MAX_BYTES.
//
//   0     1   format = 1
//   1     8   roomId i64 (> 0)
//   9     8   version i64 (>= 1); also the room's epoch from this entry on
//   17    32  prevHash: SHA-256 of the previous entry's full bytes; zeros for version 1
//   49    1   action (RoomLogAction: 1 Create, 2 Add, 3 Remove, 4 AddManager,
//               5 RemoveManager, 6 Leave, 7 SetAccess)
//   50    8   targetUserId i64 (> 0; 0 for SetAccess)
//   58    32  targetIdentityKey (zeros for SetAccess)
//   90    8   actorUserId i64 (> 0; 0 only for a server Remove or RemoveManager)
//   98    32  actorIdentityKey (zeros for a server entry)
//   130   8   createdAt u64, Unix seconds
//   138   1   hasSettings: 1 for Create and SetAccess, 0 otherwise
//   139   (settings, only when hasSettings is 1)
//         1   access (RoomLogAccess: 2 MemberInvite, 3 AdminInvite)
//         1   historyVisibility (RoomLogHistoryVisibility: 1 FromJoin, 2 Full)
//         1   creatorJoins (0 or 1; 0 for SetAccess)
//         2   managerCount u16 (Create: 1..ROOM_LOG_MANAGERS_MAX; SetAccess: 0)
//         40n managers: userId i64 (> 0, unique) || identityKey (32)
//   s     64  signature: Ed25519(actor identity key,
//               "haychat-room-log-v1" || serverIdentityPublicKey || bytes [0, s));
//               zeros for a server entry
//
//   A server entry (actor 0, zero key, zero signature) is a Remove, or (protocol 33, #195) a
//   RemoveManager of an account that is no longer a member; LastManager never refuses it.
//
//   The entry hash (hashRoomLogEntry) is SHA-256 over all bytes, signature included.
//
// The AAD builders below have fixed layouts; see each one.

// Limits (design 3.2, 4.5, 6.1, 6.3; post-quantum design 5.1).
// A whole envelope of any version: SEALED_ENVELOPE_MAX_WRAPS version 3 wraps and the largest core
// are 584,145 bytes. Never a stack buffer: size one with sealedEnvelopeV3Size.
SEALED_ENVELOPE_MAX_BYTES :: 640 * 1024
// A version 1 envelope (protocol 17..39), which stored history still holds.
SEALED_ENVELOPE_V1_MAX_BYTES :: 8192
// A version 2 or 3 envelope's core (its signed part, without the wraps): room for the largest
// ciphertext and, in version 2, the 100 directory entries it had at most.
SEALED_ENVELOPE_CORE_MAX_BYTES :: 12 * 1024
// A version 2 or 3 DirectMessage envelope, core and wraps: the largest core and a wrap for each of
// five devices on both sides are 19,665 bytes (protocol 54; two wraps and 16 KiB before).
SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES :: 20 * 1024
// The largest ciphertext (padded plaintext and tag) of any version: the most a version 1
// direct message envelope could carry, kept by the later ones (31 padding blocks, 7952 bytes).
SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES :: E2EE_TAG_SIZE + 31 * E2EE_PADDING_BLOCK
SEALED_ROOM_MESSAGE_MAX_BYTES :: 8192
ENCRYPTED_ROOM_MEMBERS_MAX :: 100
USER_KEYS_FETCH_MAX :: 64
SENDER_CHAIN_MAX_MESSAGES :: 1000
SENDER_CHAIN_MAX_AGE_SECONDS :: 7 * 24 * 60 * 60
SENDER_CHAIN_MAX_AGE :: SENDER_CHAIN_MAX_AGE_SECONDS * time.Second
// One wrap for each device of each member, the sender's included (protocol 55; one per member
// before); managers who are not members get no wraps.
SEALED_ENVELOPE_MAX_WRAPS :: ENCRYPTED_ROOM_MEMBERS_MAX * DEVICES_ACTIVE_MAX
// Managers a member log may name at once (Create plus AddManager).
ROOM_LOG_MANAGERS_MAX :: 100

ENCRYPTION_PRIVATE_KEY_SIZE :: x25519.SCALAR_SIZE
ENCRYPTION_PUBLIC_KEY_SIZE :: x25519.POINT_SIZE
E2EE_KEY_SIZE :: chacha20poly1305.KEY_SIZE
E2EE_NONCE_SIZE :: chacha20poly1305.XIV_SIZE
E2EE_TAG_SIZE :: chacha20poly1305.TAG_SIZE
E2EE_PADDING_BLOCK :: 256
// Longest AAD an envelope may be sealed with. Every AAD builder below is shorter.
E2EE_AAD_MAX_BYTES :: 256
E2EEAADBuffer :: [E2EE_AAD_MAX_BYTES]u8
CLIENT_MESSAGE_ID_SIZE :: 16
CHAIN_ID_SIZE :: 16
ROOM_LOG_HASH_SIZE :: 32
VOICE_SESSION_ID_SIZE :: 16

EncryptionPrivateKeyBytes :: distinct [ENCRYPTION_PRIVATE_KEY_SIZE]u8
EncryptionPublicKeyBytes :: distinct [ENCRYPTION_PUBLIC_KEY_SIZE]u8
// The random per-envelope key K, and a sender chain's per-message key.
MessageKey :: distinct [E2EE_KEY_SIZE]u8
ChainKey :: distinct [E2EE_KEY_SIZE]u8
E2EENonce :: [E2EE_NONCE_SIZE]u8
ClientMessageID :: [CLIENT_MESSAGE_ID_SIZE]u8
ChainID :: [CHAIN_ID_SIZE]u8
RoomLogHash :: [ROOM_LOG_HASH_SIZE]u8
// A voice participant's random per-join ID, and one of its voice keys (e2ee-voice-design.md 3).
VoiceSessionID :: [VOICE_SESSION_ID_SIZE]u8
VoiceKey :: distinct [E2EE_KEY_SIZE]u8

// Domain strings and HKDF labels. Changing one changes every vector in e2ee_test.odin.
ENCRYPTION_KEY_BUNDLE_DOMAIN :: "haychat-e2ee-encryption-key-v1"
// Protocol 39 (post-quantum design 4.2): the bundle with an ML-KEM-768 key.
ENCRYPTION_KEY_BUNDLE_V2_DOMAIN :: "haychat-e2ee-encryption-key-v2"
// Protocol 43 (#259).
ENCRYPTION_KEY_BUNDLE_DIGEST_DOMAIN :: "haychat-e2ee-key-digest-v1"
ENVELOPE_SIGNATURE_DOMAIN :: "haychat-e2ee-envelope-v1"
ENVELOPE_WRAP_INFO :: "haychat-e2ee-wrap-v1"
// Protocol 40 (post-quantum design 2, 5.1): the version 2 envelope's signature and its hybrid
// wrap key's HKDF info.
ENVELOPE_V2_SIGNATURE_DOMAIN :: "haychat-e2ee-envelope-v2"
ENVELOPE_V2_WRAP_INFO :: "haychat-e2ee-wrap-v2"
KEY_COMMITMENT_INFO :: "haychat-e2ee-key-commitment-v1"
// Protocol 49 (forward secrecy design 7.1): the version 3 envelope's signature, whose wrap keys
// keep ENVELOPE_V2_WRAP_INFO, and the name of an encryption key.
ENVELOPE_V3_SIGNATURE_DOMAIN :: "haychat-e2ee-envelope-v3"
ENCRYPTION_KEY_ID_DOMAIN :: "haychat-e2ee-key-id-v1"
DIRECT_MESSAGE_AAD_DOMAIN :: "haychat-dm-v1"
PLAINTEXT_DIRECT_MESSAGE_DOMAIN :: "haychat-dm-plain-v1"
// Protocol 22 (#90): a plaintext room message's signature. Prefix-free against every label.
PLAINTEXT_ROOM_MESSAGE_DOMAIN :: "haychat-room-plain-v1"
// Protocol 27 (attachments plan D14): the same messages when they carry attachments.
PLAINTEXT_DIRECT_MESSAGE_V2_DOMAIN :: "haychat-dm-plain-v2"
PLAINTEXT_ROOM_MESSAGE_V2_DOMAIN :: "haychat-room-plain-v2"
// Protocol 52 (#142): when one of them states the size of a picture.
PLAINTEXT_DIRECT_MESSAGE_V3_DOMAIN :: "haychat-dm-plain-v3"
PLAINTEXT_ROOM_MESSAGE_V3_DOMAIN :: "haychat-room-plain-v3"
ROOM_KEY_AAD_DOMAIN :: "haychat-room-key-v1"
// Its own label (E0's note): no AAD label is a prefix of another.
ROOM_KEY_FORWARD_AAD_DOMAIN :: "haychat-room-key-forward-v1"
ROOM_MESSAGE_AAD_DOMAIN :: "haychat-room-v1"
ROOM_MESSAGE_SIGNATURE_DOMAIN :: "haychat-room-message-v1"
ROOM_LOG_SIGNATURE_DOMAIN :: "haychat-room-log-v1"
SENDER_CHAIN_MESSAGE_INFO :: "haychat-room-msg-v1"
SENDER_CHAIN_STEP_INFO :: "haychat-room-chain-v1"
SAFETY_NUMBER_DOMAIN :: "haychat-safety-number-v1"
// Protocol 21 (e2ee-voice-design.md 3.1, 5.1): the voice key envelope's AAD and the voice frame
// AAD (common/voice_e2ee.odin). Prefix-free against every label above.
VOICE_KEY_AAD_DOMAIN :: "haychat-voice-key-v1"
VOICE_FRAME_AAD_DOMAIN :: "haychat-voice-frame-v1"
// Protocol 36 (video design 6): the video key derivation's HKDF info (followed by the stream
// kind) and the video frame AAD (common/video_e2ee.odin). Prefix-free against every label.
VIDEO_KEY_INFO :: "haychat-video-key-v1"
VIDEO_FRAME_AAD_DOMAIN :: "haychat-video-frame-v1"
// Protocol 30 (#76): signed edits and deletes. Prefix-free against every label above.
ROOM_MESSAGE_EDIT_DOMAIN :: "haychat-room-edit-v1"
DIRECT_MESSAGE_EDIT_DOMAIN :: "haychat-dm-edit-v1"
ROOM_MESSAGE_DELETE_DOMAIN :: "haychat-room-delete-v1"
DIRECT_MESSAGE_DELETE_DOMAIN :: "haychat-dm-delete-v1"

// Every failure of the envelope, room message, padding and plaintext procedures. Each has its
// own value so tests and logs can tell them apart; the UI shows one message for all of them
// ("This message could not be decrypted").
E2EEError :: enum u8 {
	None,
	// Encoding and buffers.
	BufferTooSmall, // dst cannot hold the result
	TooLarge, // over SEALED_ENVELOPE_MAX_BYTES or SEALED_ROOM_MESSAGE_MAX_BYTES
	Truncated, // ends inside a field, or a length runs past the end
	TrailingBytes, // bytes after the signature or the last field
	UnsupportedVersion,
	UnknownKind,
	BadWrapCount, // zero wraps, or more than SEALED_ENVELOPE_MAX_WRAPS
	BadRecipientUserID, // a recipient user ID that is not positive
	BadSenderUserID, // a sender user ID that is not positive
	DuplicateRecipient, // two wraps (or recipients) for one user ID
	BadCiphertextLength, // not the tag plus a positive multiple of E2EE_PADDING_BLOCK
	BadRoomID, // a room ID that is not positive
	BadEpoch, // an epoch that is not positive
	BadIndex, // a chain index at or past SENDER_CHAIN_MAX_MESSAGES
	AADTooLarge,
	PlaintextTooLarge, // the sealed result would exceed its maximum size
	// Sealing inputs.
	NoRecipients,
	BadSigningKey, // the identity private key does not match the identity key the AAD names
	BadRecipientKey, // a recipient's X25519 key is of small order
	RandomUnavailable,
	// Opening.
	WrongKind, // a valid envelope of another kind than the caller expects
	WrongRecipients, // a direct message envelope whose wraps are not exactly sender and recipient
	BadSenderKey, // the pinned identity key is not a valid Ed25519 key
	BadSignature,
	NoWrapForRecipient,
	BadEphemeralKey, // the ephemeral key gives an all-zero shared secret
	BadWrap, // the wrap's tag does not verify
	BadCiphertext, // the body's tag does not verify
	BadPadding,
	BadPlaintext, // the opened plaintext is not the expected structure
	MismatchedKeyDistribution, // a SenderKey plaintext names another room, epoch or chain
	// Appended (protocol 20): a RoomKeyForward's forwarder is not positive or is the chain's
	// sender (who re-seals its own chain as a SenderKey envelope).
	BadForwarderUserID,
	// Appended (protocol 21): a VoiceKey plaintext names another room, epoch, voice session,
	// generation or creation time than its AAD.
	MismatchedVoiceKey,
	// Appended (protocol 40, version 2 envelopes):
	UnsupportedKEMAlgorithm, // the core's kemAlgorithm is not MLKEM768
	BadWrapSize, // the caller's wrap is missing or not ENVELOPE_V2_WRAP_SIZE bytes
	BadWrapDigest, // SHA-256 of a wrap is not the digest its directory entry names
	WrongWrapRecipient, // a wrap's user ID is not its directory entry's
	MissingKEMKey, // no ML-KEM-768 key: a recipient's to seal to, or the caller's own to open
	BadRecipientKEMKey, // a recipient's ML-KEM key is not an ML-KEM-768 key
	// Appended (protocol 49, version 3 envelopes):
	BadWrapOrder, // the wraps are not in ascending order of account and key ID, or one is twice
	BadWrapRoot, // the wraps, or one wrap with its position and path, do not lead to the root
	UnknownWrapKey, // the wrap names a key of this account that the caller does not hold
	BadKeyCommitment, // the message key is not the one the signed bytes commit to
}

EnvelopeKind :: enum u8 {
	DirectMessage  = 1,
	SenderKey      = 2,
	RoomKeyForward = 3,
	VoiceKey       = 4, // protocol 21: a voice participant's key (e2ee-voice-design.md 3.1)
	OwnDevice      = 5, // protocol 59: to the account's own devices (own_device_messages.odin)
}

EncryptionKeyPair :: struct {
	privateKey: EncryptionPrivateKeyBytes,
	publicKey:  EncryptionPublicKeyBytes,
}

// One recipient of an envelope: a wrap is made for userID under encryptionPublicKey and, in a
// version 2 envelope, kemPublicKey (the recipient's parsed ML-KEM-768 key; sealEnvelope, version
// 1, ignores it). Callers pass keys that verifyEncryptionKeyBundle accepted and that match their
// pins, and leave out members without an ML-KEM key (post-quantum design PQ1).
EnvelopeRecipient :: struct {
	userID:              int,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemPublicKey:        ^mlkem.Encapsulation_Key,
}

KEY_WRAP_WRAPPED_KEY_SIZE :: E2EE_KEY_SIZE + E2EE_TAG_SIZE
KEY_WRAP_SIZE :: 8 + KEY_WRAP_WRAPPED_KEY_SIZE

KeyWrap :: struct {
	recipientUserID: int,
	wrappedKey:      [KEY_WRAP_WRAPPED_KEY_SIZE]u8,
}

SEALED_ENVELOPE_VERSION :: u8(1)
SEALED_ENVELOPE_HEADER_SIZE :: 1 + 1 + ENCRYPTION_PUBLIC_KEY_SIZE + 2
// Everything but the wraps and the padded plaintext.
SEALED_ENVELOPE_OVERHEAD :: SEALED_ENVELOPE_HEADER_SIZE + E2EE_NONCE_SIZE + 4 + E2EE_TAG_SIZE +
	AUTH_SIGNATURE_SIZE

// Version 2 (protocol 40, post-quantum design 5.1).
SEALED_ENVELOPE_V2_VERSION :: u8(2)
SEALED_ENVELOPE_V2_HEADER_SIZE :: 1 + 1 + 1 + ENCRYPTION_PUBLIC_KEY_SIZE + 2
ENVELOPE_V2_DIGEST_SIZE :: 32 // SHA-256
ENVELOPE_V2_DIRECTORY_ENTRY_SIZE :: 8 + ENVELOPE_V2_DIGEST_SIZE
KEM_CIPHERTEXT_SIZE :: 1088 // ML-KEM-768 (FIPS 203)
KEM_SHARED_SECRET_SIZE :: mlkem.SHARED_SECRET_SIZE
// The 32-byte message m FIPS 203's ML-KEM.Encaps_internal takes; random except in tests.
KEM_ENCAPSULATION_RANDOMNESS_SIZE :: 32
ENVELOPE_V2_WRAP_SIZE :: 8 + KEM_CIPHERTEXT_SIZE + KEY_WRAP_WRAPPED_KEY_SIZE
// Everything in a core but the directory and the padded plaintext.
SEALED_ENVELOPE_V2_CORE_OVERHEAD :: SEALED_ENVELOPE_V2_HEADER_SIZE + E2EE_NONCE_SIZE + 4 +
	E2EE_TAG_SIZE + AUTH_SIGNATURE_SIZE

KEMEncapsulationRandomness :: [KEM_ENCAPSULATION_RANDOMNESS_SIZE]u8
EnvelopeV2Digest :: [ENVELOPE_V2_DIGEST_SIZE]u8

// Version 3 (protocol 49, forward secrecy design 7.1).
SEALED_ENVELOPE_V3_VERSION :: u8(3)
ENCRYPTION_KEY_ID_SIZE :: 8
KEY_COMMITMENT_SIZE :: 32
ENVELOPE_TREE_HASH_SIZE :: 32 // SHA-256
ENVELOPE_V3_WRAP_HEADER_SIZE :: 8 + ENCRYPTION_KEY_ID_SIZE
ENVELOPE_V3_WRAP_SIZE :: ENVELOPE_V3_WRAP_HEADER_SIZE + KEM_CIPHERTEXT_SIZE +
	KEY_WRAP_WRAPPED_KEY_SIZE
// Everything before the nonce: the fields of version 2's header and the root.
SEALED_ENVELOPE_V3_HEADER_SIZE :: SEALED_ENVELOPE_V2_HEADER_SIZE + ENVELOPE_TREE_HASH_SIZE +
	KEY_COMMITMENT_SIZE
// Everything in a core but the padded plaintext.
SEALED_ENVELOPE_V3_CORE_OVERHEAD :: SEALED_ENVELOPE_V3_HEADER_SIZE + E2EE_NONCE_SIZE + 4 +
	E2EE_TAG_SIZE + AUTH_SIGNATURE_SIZE
// The longest path: one hash per level of the tree over SEALED_ENVELOPE_MAX_WRAPS wraps.
ENVELOPE_V3_PATH_MAX_HASHES :: 9
ENVELOPE_V3_PATH_MAX_BYTES :: ENVELOPE_V3_PATH_MAX_HASHES * ENVELOPE_TREE_HASH_SIZE
#assert(SEALED_ENVELOPE_MAX_WRAPS <= 1 << ENVELOPE_V3_PATH_MAX_HASHES)

// The name of an encryption key (encryptionKeyID).
EncryptionKeyID :: distinct [ENCRYPTION_KEY_ID_SIZE]u8
KeyCommitment :: [KEY_COMMITMENT_SIZE]u8
EnvelopeTreeHash :: [ENVELOPE_TREE_HASH_SIZE]u8

// A decoded envelope of any version. It borrows the bytes it was decoded from: wraps,
// directory, ciphertext and signedBytes are slices of them, valid only while they are. Read
// recipients with SealedEnvelope_recipientUserID or SealedEnvelope_recipientIndex, and version
// 1 wraps with SealedEnvelope_wrap or SealedEnvelope_findWrap. A version 3 core on its own does
// not say who its recipients are (SealedEnvelope_recipientsKnown).
SealedEnvelope :: struct {
	version:      u8,
	kind:         EnvelopeKind,
	// Versions 2 and 3: MLKEM768. None for version 1.
	kemAlgorithm: KEMAlgorithm,
	ephemeralKey: EncryptionPublicKeyBytes,
	wrapCount:    int,
	// Version 1: wrapCount * KEY_WRAP_SIZE bytes. Version 3: wrapCount * ENVELOPE_V3_WRAP_SIZE
	// bytes of a whole envelope, nil for a core. nil for version 2.
	wraps:        []u8,
	// Version 2: wrapCount * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE bytes; nil for the others.
	directory:    []u8,
	wrapRoot:     EnvelopeTreeHash, // version 3
	commitment:   KeyCommitment, // version 3
	nonce:        E2EENonce,
	ciphertext:   []u8, // padded plaintext and tag
	signature:    SignatureBytes,
	signedBytes:  []u8, // every byte before the signature
	// The whole version 1 envelope, or the version 2 or 3 core, signature included.
	core:         []u8,
}

// What the server hands a recipient of a room or voice key besides the core: its own wrap and,
// for version 3, where the wrap is in the tree and the hashes from there to the root. Empty for a
// whole envelope and for version 1. Borrowed.
EnvelopeRecipientWrap :: struct {
	wrap:     []u8,
	position: int,
	path:     []u8,
}

// A version 2 or 3 envelope's sealing inputs, random except in known-answer tests: the message
// key, the ephemeral X25519 key, the body's nonce and one ML-KEM encapsulation message per wrap,
// in wrap order (version 2: the recipients' order). Wipe with EnvelopeV2Randomness_wipe.
EnvelopeV2Randomness :: struct {
	messageKey:          MessageKey,
	ephemeralPrivateKey: EncryptionPrivateKeyBytes,
	nonce:               E2EENonce,
	kem:                 [SEALED_ENVELOPE_MAX_WRAPS]KEMEncapsulationRandomness,
}

EnvelopeV2Randomness_wipe :: proc(randomness: ^EnvelopeV2Randomness) {
	crypto.zero_explicit(randomness, size_of(randomness^))
}

// ---------------------------------------------------------------------------------------------
// Encryption keys and the signed bundle (design 2.2; version 2, post-quantum design 4.2).

// The post-quantum KEM a bundle carries next to its X25519 key (one byte in every layout,
// post-quantum design PQ4). None is a version 1 bundle's, which the server no longer reports.
KEMAlgorithm :: enum u8 {
	None     = 0,
	MLKEM768 = 1,
}

KEM_PUBLIC_KEY_SIZE :: 1184 // ML-KEM-768 encapsulation key (FIPS 203)
KEM_SEED_SIZE :: mlkem.DECAPSULATION_KEY_SEED_SIZE // d || z, 64 bytes
KEM_PUBLIC_KEY_DIGEST_SIZE :: 32 // SHA-256

KEMPublicKeyBytes :: distinct [KEM_PUBLIC_KEY_SIZE]u8
KEMSeedBytes :: distinct [KEM_SEED_SIZE]u8
KEMPublicKeyDigest :: [KEM_PUBLIC_KEY_DIGEST_SIZE]u8

// SHA-256 naming one bundle's contents (encryptionKeyBundleDigest).
EncryptionKeyBundleDigest :: distinct [32]u8
ENCRYPTION_KEY_BUNDLE_DIGEST_INPUT_SIZE :: len(ENCRYPTION_KEY_BUNDLE_DIGEST_DOMAIN) +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE + ENCRYPTION_PUBLIC_KEY_SIZE + 1 +
	KEM_PUBLIC_KEY_DIGEST_SIZE + 8

ENCRYPTION_KEY_BUNDLE_SIGNED_SIZE :: len(ENCRYPTION_KEY_BUNDLE_DOMAIN) +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE + ENCRYPTION_PUBLIC_KEY_SIZE + 8
// Protocol 39 (post-quantum design 4.2).
ENCRYPTION_KEY_BUNDLE_V2_SIGNED_SIZE :: len(ENCRYPTION_KEY_BUNDLE_V2_DOMAIN) +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE + ENCRYPTION_PUBLIC_KEY_SIZE + 1 + KEM_PUBLIC_KEY_SIZE + 8

EncryptionKeyBundleSignedBytes :: [ENCRYPTION_KEY_BUNDLE_SIGNED_SIZE]u8
EncryptionKeyBundleV2SignedBytes :: [ENCRYPTION_KEY_BUNDLE_V2_SIGNED_SIZE]u8

// What a profile publishes (ClientPublishEncryptionKey) and peers fetch (UserKeyBundle). Since
// protocol 39 every bundle on the wire is version 2: kemAlgorithm is MLKEM768 and kemPublicKey
// the profile's ML-KEM-768 encapsulation key. A version 1 bundle (kemAlgorithm None, no ML-KEM
// key) is what signEncryptionKeyBundleV1 makes, for tests and benchmarks only.
EncryptionKeyBundle :: struct {
	identityPublicKey:   IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemAlgorithm:        KEMAlgorithm,
	kemPublicKey:        KEMPublicKeyBytes,
	createdAt:           u64, // Unix seconds
	signature:           SignatureBytes,
}

// Why a bundle was refused (checkEncryptionKeyBundle). Each failure has its own value.
EncryptionKeyBundleError :: enum u8 {
	None,
	BadEncryptionKey, // the X25519 key is of small order
	UnsupportedKEMAlgorithm, // not MLKEM768 (a version 1 bundle included)
	BadKEMPublicKey, // the ML-KEM key fails its encoding (modulus) check
	BadIdentityKey, // the identity key is not a valid Ed25519 key, or the private key's is not
	BadSignature,
	SigningFailed,
}

generateEncryptionKeyPair :: proc() -> (EncryptionKeyPair, bool) {
	privateKey: EncryptionPrivateKeyBytes
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	if !generateRandomBytes(privateKey[:]) {
		return {}, false
	}
	return encryptionKeyPairFromPrivateKey(privateKey), true
}

// Derives the public half. Every 32-byte string is a valid X25519 private key (it is clamped).
encryptionKeyPairFromPrivateKey :: proc(
	privateKey: EncryptionPrivateKeyBytes,
) -> EncryptionKeyPair {
	keyPair := EncryptionKeyPair {
		privateKey = privateKey,
	}
	x25519.scalarmult_basepoint(keyPair.publicKey[:], keyPair.privateKey[:])
	return keyPair
}

EncryptionKeyPair_wipe :: proc(keyPair: ^EncryptionKeyPair) {
	crypto.zero_explicit(keyPair, size_of(keyPair^))
}

// False for a key of small order (including all zeros), for which every shared secret is
// zero. Multiplying by a clamped scalar (a multiple of 8) maps exactly those points to zero.
encryptionPublicKeyIsValid :: proc(publicKey: EncryptionPublicKeyBytes) -> bool {
	publicKeyCopy := publicKey
	probeScalar: [ENCRYPTION_PRIVATE_KEY_SIZE]u8
	probeScalar[0] = 9
	result: [ENCRYPTION_PUBLIC_KEY_SIZE]u8
	x25519.scalarmult(result[:], probeScalar[:], publicKeyCopy[:])
	return crypto.is_zero_constant_time(result[:]) == 0
}

// A fresh ML-KEM-768 seed (d || z) from the system's random source.
generateKEMSeed :: proc() -> (KEMSeedBytes, bool) {
	seed: KEMSeedBytes
	if !generateRandomBytes(seed[:]) {
		return {}, false
	}
	return seed, true
}

// Expands seed into its ML-KEM-768 decapsulation key (FIPS 203 ML-KEM.KeyGen_internal, about
// 35 µs) and its public key. The caller clears decapsulationKey (mlkem.decapsulation_key_clear)
// when done.
kemKeyPairFromSeed :: proc(
	seed: KEMSeedBytes,
	decapsulationKey: ^mlkem.Decapsulation_Key,
) -> (
	publicKey: KEMPublicKeyBytes,
	ok: bool,
) {
	seedCopy := seed
	defer crypto.zero_explicit(&seedCopy, size_of(seedCopy))
	if !mlkem.decapsulation_key_set_bytes(decapsulationKey, .ML_KEM_768, seedCopy[:]) {
		return {}, false
	}
	mlkem.decapsulation_key_encaps_bytes(decapsulationKey, publicKey[:])
	return publicKey, true
}

// Parses an ML-KEM public key of algorithm into encapsulationKey, with FIPS 203's encoding
// (modulus) check. False for an unknown algorithm or a key that fails the check.
kemPublicKeyParse :: proc(
	algorithm: KEMAlgorithm,
	publicKey: KEMPublicKeyBytes,
	encapsulationKey: ^mlkem.Encapsulation_Key,
) -> bool {
	if algorithm != .MLKEM768 {
		return false
	}
	publicKeyCopy := publicKey
	return mlkem.encapsulation_key_set_bytes(encapsulationKey, .ML_KEM_768, publicKeyCopy[:])
}

// Whether publicKey is a valid key of algorithm (kemPublicKeyParse, discarding the result).
kemPublicKeyIsValid :: proc(algorithm: KEMAlgorithm, publicKey: KEMPublicKeyBytes) -> bool {
	parsed: mlkem.Encapsulation_Key
	return kemPublicKeyParse(algorithm, publicKey, &parsed)
}

// SHA-256 of the ML-KEM public key: what the key store pins (post-quantum design PQ6).
kemPublicKeyDigest :: proc(publicKey: KEMPublicKeyBytes) -> KEMPublicKeyDigest {
	publicKeyCopy := publicKey
	digest: KEMPublicKeyDigest
	crypto_hash.hash_bytes_to_buffer(.SHA256, publicKeyCopy[:], digest[:])
	return digest
}

// The name of an encryption key (protocol 49; layout at the top of this file), from its X25519
// key and the SHA-256 of its ML-KEM key, which is what a pin holds.
encryptionKeyID :: proc(
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemDigest: KEMPublicKeyDigest,
) -> EncryptionKeyID {
	encryptionCopy := encryptionPublicKey
	kemDigestCopy := kemDigest
	input: [len(ENCRYPTION_KEY_ID_DOMAIN) +
	ENCRYPTION_PUBLIC_KEY_SIZE +
	KEM_PUBLIC_KEY_DIGEST_SIZE]u8
	writer := e2eeWriter(input[:])
	e2eeWriteString(&writer, ENCRYPTION_KEY_ID_DOMAIN)
	e2eeWriteBytes(&writer, encryptionCopy[:])
	e2eeWriteBytes(&writer, kemDigestCopy[:])
	hash: [32]u8
	crypto_hash.hash_bytes_to_buffer(.SHA256, input[:], hash[:])
	id: EncryptionKeyID
	copy(id[:], hash[:ENCRYPTION_KEY_ID_SIZE])
	return id
}

// The digest of a version 2 bundle (protocol 43, #259; layout at the top of this file). It takes
// the ML-KEM key's own digest, so the server computes it from a stored bundle and a client from a
// pin, which does not hold the key itself.
encryptionKeyBundleDigest :: proc(
	identityPublicKey: IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemAlgorithm: KEMAlgorithm,
	kemDigest: KEMPublicKeyDigest,
	createdAt: u64,
) -> EncryptionKeyBundleDigest {
	identityCopy := identityPublicKey
	encryptionCopy := encryptionPublicKey
	kemDigestCopy := kemDigest
	input: [ENCRYPTION_KEY_BUNDLE_DIGEST_INPUT_SIZE]u8
	writer := e2eeWriter(input[:])
	e2eeWriteString(&writer, ENCRYPTION_KEY_BUNDLE_DIGEST_DOMAIN)
	e2eeWriteBytes(&writer, identityCopy[:])
	e2eeWriteBytes(&writer, encryptionCopy[:])
	e2eeWriteU8(&writer, u8(kemAlgorithm))
	e2eeWriteBytes(&writer, kemDigestCopy[:])
	e2eeWriteU64(&writer, createdAt)
	digest: EncryptionKeyBundleDigest
	crypto_hash.hash_bytes_to_buffer(.SHA256, input[:], digest[:])
	return digest
}

// "haychat-e2ee-encryption-key-v1" || identityPublicKey (32) || encryptionPublicKey (32)
// || createdAt (u64 LE): 102 bytes. Version 1; only the benchmarks sign it since protocol 39.
makeEncryptionKeyBundleSignedBytes :: proc(
	identityPublicKey: IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	createdAt: u64,
) -> EncryptionKeyBundleSignedBytes {
	identityCopy := identityPublicKey
	encryptionCopy := encryptionPublicKey
	signed: EncryptionKeyBundleSignedBytes
	writer := e2eeWriter(signed[:])
	e2eeWriteString(&writer, ENCRYPTION_KEY_BUNDLE_DOMAIN)
	e2eeWriteBytes(&writer, identityCopy[:])
	e2eeWriteBytes(&writer, encryptionCopy[:])
	e2eeWriteU64(&writer, createdAt)
	return signed
}

// "haychat-e2ee-encryption-key-v2" || identityPublicKey (32) || encryptionPublicKey (32)
// || kemAlgorithm (1) || kemPublicKey (1184) || createdAt (u64 LE): 1287 bytes.
makeEncryptionKeyBundleV2SignedBytes :: proc(
	bundle: ^EncryptionKeyBundle,
	signed: ^EncryptionKeyBundleV2SignedBytes,
) {
	writer := e2eeWriter(signed[:])
	e2eeWriteString(&writer, ENCRYPTION_KEY_BUNDLE_V2_DOMAIN)
	e2eeWriteBytes(&writer, bundle.identityPublicKey[:])
	e2eeWriteBytes(&writer, bundle.encryptionPublicKey[:])
	e2eeWriteU8(&writer, u8(bundle.kemAlgorithm))
	e2eeWriteBytes(&writer, bundle.kemPublicKey[:])
	e2eeWriteU64(&writer, bundle.createdAt)
}

// Signs a version 2 bundle (post-quantum design 4.2) with the identity key: encryptionPublicKey
// and the ML-KEM-768 kemPublicKey. The bundle's identityPublicKey is derived from
// identityPrivateKey. Both keys are checked first (a small-order X25519 key, an ML-KEM key that
// fails its encoding check).
signEncryptionKeyBundle :: proc(
	identityPrivateKey: IdentityPrivateKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemPublicKey: KEMPublicKeyBytes,
	createdAt: u64,
) -> (
	EncryptionKeyBundle,
	EncryptionKeyBundleError,
) {
	identityPublicKey, ok := identityPublicKeyFromPrivateKey(identityPrivateKey)
	if !ok {
		return {}, .BadIdentityKey
	}
	if !encryptionPublicKeyIsValid(encryptionPublicKey) {
		return {}, .BadEncryptionKey
	}
	if !kemPublicKeyIsValid(.MLKEM768, kemPublicKey) {
		return {}, .BadKEMPublicKey
	}
	bundle := EncryptionKeyBundle {
		identityPublicKey   = identityPublicKey,
		encryptionPublicKey = encryptionPublicKey,
		kemAlgorithm        = .MLKEM768,
		kemPublicKey        = kemPublicKey,
		createdAt           = createdAt,
	}
	signed: EncryptionKeyBundleV2SignedBytes
	makeEncryptionKeyBundleV2SignedBytes(&bundle, &signed)
	signature, signOK := signBytes(identityPrivateKey, signed[:])
	if !signOK {
		return {}, .SigningFailed
	}
	bundle.signature = signature
	return bundle, .None
}

// signEncryptionKeyBundle with the ML-KEM key that kemSeed expands to (kemKeyPairFromSeed).
signEncryptionKeyBundleFromSeed :: proc(
	identityPrivateKey: IdentityPrivateKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	kemSeed: KEMSeedBytes,
	createdAt: u64,
) -> (
	EncryptionKeyBundle,
	EncryptionKeyBundleError,
) {
	decapsulationKey: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&decapsulationKey)
	kemPublicKey, ok := kemKeyPairFromSeed(kemSeed, &decapsulationKey)
	if !ok {
		return {}, .BadKEMPublicKey
	}
	return signEncryptionKeyBundle(identityPrivateKey, encryptionPublicKey, kemPublicKey, createdAt)
}

// Checks a version 2 bundle: the X25519 key is not of small order, the algorithm is MLKEM768,
// the ML-KEM key passes its encoding check, and the signature verifies against the bundle's own
// identity key. The caller still compares identityPublicKey with its pin (design 3.2), and the
// server with the session's identity key. A version 1 bundle is UnsupportedKEMAlgorithm.
checkEncryptionKeyBundle :: proc(bundle: EncryptionKeyBundle) -> EncryptionKeyBundleError {
	bundleCopy := bundle
	if !encryptionPublicKeyIsValid(bundleCopy.encryptionPublicKey) {
		return .BadEncryptionKey
	}
	if bundleCopy.kemAlgorithm != .MLKEM768 {
		return .UnsupportedKEMAlgorithm
	}
	if !kemPublicKeyIsValid(bundleCopy.kemAlgorithm, bundleCopy.kemPublicKey) {
		return .BadKEMPublicKey
	}
	signed: EncryptionKeyBundleV2SignedBytes
	makeEncryptionKeyBundleV2SignedBytes(&bundleCopy, &signed)
	if !verifySignature(bundleCopy.identityPublicKey, signed[:], bundleCopy.signature) {
		return .BadSignature
	}
	return .None
}

// True when checkEncryptionKeyBundle accepts the (version 2) bundle.
verifyEncryptionKeyBundle :: proc(bundle: EncryptionKeyBundle) -> bool {
	return checkEncryptionKeyBundle(bundle) == .None
}

// Version 1 (protocol 16..38): signs only the X25519 key. Nothing on the wire uses it since
// protocol 39; the benchmarks keep it to compare the two versions.
signEncryptionKeyBundleV1 :: proc(
	identityPrivateKey: IdentityPrivateKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	createdAt: u64,
) -> (
	EncryptionKeyBundle,
	bool,
) {
	identityPublicKey, ok := identityPublicKeyFromPrivateKey(identityPrivateKey)
	if !ok || !encryptionPublicKeyIsValid(encryptionPublicKey) {
		return {}, false
	}
	signed := makeEncryptionKeyBundleSignedBytes(identityPublicKey, encryptionPublicKey, createdAt)
	signature, signOK := signBytes(identityPrivateKey, signed[:])
	if !signOK {
		return {}, false
	}
	return EncryptionKeyBundle {
			identityPublicKey = identityPublicKey,
			encryptionPublicKey = encryptionPublicKey,
			createdAt = createdAt,
			signature = signature,
		},
		true
}

// Version 1's check (see signEncryptionKeyBundleV1). The client checks a profile from then with it
// before it signs the key again (configCheckKeys).
verifyEncryptionKeyBundleV1 :: proc(bundle: EncryptionKeyBundle) -> bool {
	if !encryptionPublicKeyIsValid(bundle.encryptionPublicKey) {
		return false
	}
	signed := makeEncryptionKeyBundleSignedBytes(
		bundle.identityPublicKey,
		bundle.encryptionPublicKey,
		bundle.createdAt,
	)
	return verifySignature(bundle.identityPublicKey, signed[:], bundle.signature)
}

identityPublicKeyFromPrivateKey :: proc(
	privateKeyBytes: IdentityPrivateKeyBytes,
) -> (
	IdentityPublicKeyBytes,
	bool,
) {
	privateKey, ok := identityPrivateKeyFromBytes(privateKeyBytes)
	if !ok {
		return {}, false
	}
	defer ed25519.private_key_clear(&privateKey)
	publicKey: IdentityPublicKeyBytes
	ed25519.private_key_public_bytes(&privateKey, publicKey[:])
	return publicKey, true
}

// ---------------------------------------------------------------------------------------------
// AAD builders (design 4.2, 6.4, 6.5). Each binds the server's identity key, so nothing sealed
// for one server opens as if it came from another.

DIRECT_MESSAGE_AAD_SIZE :: len(DIRECT_MESSAGE_AAD_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 +
	2 * AUTH_IDENTITY_PUBLIC_KEY_SIZE + CLIENT_MESSAGE_ID_SIZE
DirectMessageAAD :: [DIRECT_MESSAGE_AAD_SIZE]u8

// The fields of a direct message's AAD. senderIdentityPublicKey and recipientIdentityPublicKey
// are the keys the client has pinned for the two users.
DirectMessageAADFields :: struct {
	serverIdentityPublicKey:    IdentityPublicKeyBytes,
	senderUserID:               int,
	recipientUserID:            int,
	senderIdentityPublicKey:    IdentityPublicKeyBytes,
	recipientIdentityPublicKey: IdentityPublicKeyBytes,
	clientMessageID:            ClientMessageID,
}

// "haychat-dm-v1" || serverIdentityPublicKey (32) || senderUserId (i64) || recipientUserId (i64)
// || senderIdentityKey (32) || recipientIdentityKey (32) || clientMessageId (16): 141 bytes.
makeDirectMessageAAD :: proc(fields: DirectMessageAADFields) -> DirectMessageAAD {
	fields := fields
	aad: DirectMessageAAD
	writer := e2eeWriter(aad[:])
	e2eeWriteString(&writer, DIRECT_MESSAGE_AAD_DOMAIN)
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, fields.senderUserID)
	e2eeWriteInt(&writer, fields.recipientUserID)
	e2eeWriteBytes(&writer, fields.senderIdentityPublicKey[:])
	e2eeWriteBytes(&writer, fields.recipientIdentityPublicKey[:])
	e2eeWriteBytes(&writer, fields.clientMessageID[:])
	return aad
}

ROOM_KEY_AAD_SIZE :: len(ROOM_KEY_AAD_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 + 8 +
	CHAIN_ID_SIZE
RoomKeyAAD :: [ROOM_KEY_AAD_SIZE]u8

RoomKeyAADFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	epoch:                   int,
	senderUserID:            int, // the chain's owner, who seals the distribution
	chainID:                 ChainID,
	using binding:           RoomKeyBinding,
}

// What the envelope of a chain names since protocol 55 (#86, section 18.2 of the multi-device
// design), for both kinds of them. All zeros: an older envelope, under the first labels, which
// only an account key signed.
RoomKeyBinding :: struct {
	// The hash of the member log's entry at the epoch. Whoever has another one there, under a valid
	// signature, was shown another log (D35).
	logHash:        RoomLogHash,
	// Whose chain it is among the devices of senderUserID. Only messages that this device signed
	// belong on it (D42).
	chainDeviceKey: DevicePublicKeyBytes,
}

// "haychat-room-key-v1" || serverIdentityPublicKey (32) || roomId (i64) || epoch (i64)
// || senderUserId (i64) || chainId (16): 91 bytes.
makeRoomKeyAAD :: proc(fields: RoomKeyAADFields) -> RoomKeyAAD {
	fields := fields
	aad: RoomKeyAAD
	writer := e2eeWriter(aad[:])
	e2eeWriteString(&writer, ROOM_KEY_AAD_DOMAIN)
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, fields.roomID)
	e2eeWriteInt(&writer, fields.epoch)
	e2eeWriteInt(&writer, fields.senderUserID)
	e2eeWriteBytes(&writer, fields.chainID[:])
	return aad
}

ROOM_KEY_FORWARD_AAD_SIZE :: len(ROOM_KEY_FORWARD_AAD_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE +
	8 + 8 + 8 + CHAIN_ID_SIZE + 8 + 8
RoomKeyForwardAAD :: [ROOM_KEY_FORWARD_AAD_SIZE]u8

// The fields of a RoomKeyForward envelope's AAD (design 6.6): which chain (room, epoch, its
// original sender, chain ID), who forwards it, and to whom.
RoomKeyForwardAADFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	epoch:                   int,
	senderUserID:            int, // the chain's original sender, who signs its messages
	chainID:                 ChainID,
	forwarderUserID:         int, // the member who seals and signs the forward
	recipientUserID:         int, // the newcomer: every wrap is for one of its devices
	using binding:           RoomKeyBinding,
}

// "haychat-room-key-forward-v1" || serverIdentityPublicKey (32) || roomId (i64) || epoch (i64)
// || senderUserId (i64) || chainId (16) || forwarderUserId (i64) || recipientUserId (i64):
// 115 bytes.
makeRoomKeyForwardAAD :: proc(fields: RoomKeyForwardAADFields) -> RoomKeyForwardAAD {
	fields := fields
	aad: RoomKeyForwardAAD
	writer := e2eeWriter(aad[:])
	e2eeWriteString(&writer, ROOM_KEY_FORWARD_AAD_DOMAIN)
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, fields.roomID)
	e2eeWriteInt(&writer, fields.epoch)
	e2eeWriteInt(&writer, fields.senderUserID)
	e2eeWriteBytes(&writer, fields.chainID[:])
	e2eeWriteInt(&writer, fields.forwarderUserID)
	e2eeWriteInt(&writer, fields.recipientUserID)
	return aad
}

ROOM_MESSAGE_AAD_SIZE :: len(ROOM_MESSAGE_AAD_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 + 8 +
	CHAIN_ID_SIZE + 4 + CLIENT_MESSAGE_ID_SIZE
RoomMessageAAD :: [ROOM_MESSAGE_AAD_SIZE]u8

// What a room message's reader knows from outside the sealed bytes: the server, the room, the
// sender the server names, and the client message ID carried next to the sealed message.
RoomMessageContext :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	senderUserID:            int,
	clientMessageID:         ClientMessageID,
}

// The chain position a room message is sealed under; it travels in the SealedRoomMessage.
RoomMessageHeader :: struct {
	epoch:   int,
	chainID: ChainID,
	index:   u32,
}

// "haychat-room-v1" || serverIdentityPublicKey (32) || roomId (i64) || senderUserId (i64)
// || epoch (i64) || chainId (16) || index (u32) || clientMessageId (16): 107 bytes.
makeRoomMessageAAD :: proc(
	roomContext: RoomMessageContext,
	header: RoomMessageHeader,
) -> RoomMessageAAD {
	roomContext := roomContext
	header := header
	aad: RoomMessageAAD
	writer := e2eeWriter(aad[:])
	e2eeWriteString(&writer, ROOM_MESSAGE_AAD_DOMAIN)
	e2eeWriteBytes(&writer, roomContext.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, roomContext.roomID)
	e2eeWriteInt(&writer, roomContext.senderUserID)
	e2eeWriteInt(&writer, header.epoch)
	e2eeWriteBytes(&writer, header.chainID[:])
	e2eeWriteU32(&writer, header.index)
	e2eeWriteBytes(&writer, roomContext.clientMessageID[:])
	return aad
}

VOICE_KEY_AAD_SIZE :: len(VOICE_KEY_AAD_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 + 8 +
	VOICE_SESSION_ID_SIZE + 4 + 8
VoiceKeyAAD :: [VOICE_KEY_AAD_SIZE]u8

// The fields of a VoiceKey envelope's AAD (e2ee-voice-design.md 3.1). Every one but the server
// key is repeated in the plaintext, and travels next to the envelope in ClientVoiceKey and
// ServerVoiceKey so the server can check the signature.
VoiceKeyAADFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	epoch:                   int,
	senderUserID:            int, // the voice participant who made, seals and signs the key
	voiceSessionID:          VoiceSessionID,
	generation:              u32,
	createdAtUnix:           i64,
	// As in RoomKeyBinding. The device that speaks signs its keys itself, and nobody passes them
	// on, so they name no other one.
	logHash:                 RoomLogHash,
}

// "haychat-voice-key-v1" || serverIdentityPublicKey (32) || roomId (i64) || epoch (i64)
// || senderUserId (i64) || voiceSessionId (16) || generation (u32) || createdAtUnix (i64):
// 104 bytes.
makeVoiceKeyAAD :: proc(fields: VoiceKeyAADFields) -> VoiceKeyAAD {
	fields := fields
	aad: VoiceKeyAAD
	writer := e2eeWriter(aad[:])
	e2eeWriteString(&writer, VOICE_KEY_AAD_DOMAIN)
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, fields.roomID)
	e2eeWriteInt(&writer, fields.epoch)
	e2eeWriteInt(&writer, fields.senderUserID)
	e2eeWriteBytes(&writer, fields.voiceSessionID[:])
	e2eeWriteU32(&writer, fields.generation)
	e2eeWriteU64(&writer, u64(fields.createdAtUnix))
	return aad
}

// ---------------------------------------------------------------------------------------------
// Padding (design 4.4).

// Length of plaintextLength bytes after padding: the next multiple of E2EE_PADDING_BLOCK that
// leaves room for the 0x80 byte, so a full block gains a whole block of padding.
paddedLength :: proc(plaintextLength: int) -> int {
	return (plaintextLength / E2EE_PADDING_BLOCK + 1) * E2EE_PADDING_BLOCK
}

// Writes plaintext, 0x80, then zeros up to paddedLength(len(plaintext)) into dst, and returns
// that length. dst may start at plaintext (padding in place) but must not otherwise overlap it.
padPlaintext :: proc(plaintext: []u8, dst: []u8) -> (n: int, err: E2EEError) {
	total := paddedLength(len(plaintext))
	if len(dst) < total {
		return 0, .BufferTooSmall
	}
	copy(dst[:len(plaintext)], plaintext)
	dst[len(plaintext)] = 0x80
	for index in len(plaintext) + 1 ..< total {
		dst[index] = 0
	}
	return total, .None
}

// Strips the padding and returns the plaintext as a slice of padded. Strict: the length must
// be a positive multiple of E2EE_PADDING_BLOCK, and the padding must be one 0x80 byte followed
// only by zeros, all inside the last block.
unpadPlaintext :: proc(padded: []u8) -> (plaintext: []u8, err: E2EEError) {
	if len(padded) == 0 || len(padded) % E2EE_PADDING_BLOCK != 0 {
		return nil, .BadPadding
	}
	lastBlockStart := len(padded) - E2EE_PADDING_BLOCK
	for index := len(padded) - 1; index >= lastBlockStart; index -= 1 {
		switch padded[index] {
		case 0x00:
			continue
		case 0x80:
			return padded[:index], .None
		case:
			return nil, .BadPadding
		}
	}
	return nil, .BadPadding
}

// ---------------------------------------------------------------------------------------------
// Sealed envelopes (design 4.1).

// Size of a version 1 envelope with wrapCount wraps around plaintextLength bytes of unpadded
// plaintext.
sealedEnvelopeSize :: proc(wrapCount: int, plaintextLength: int) -> int {
	return SEALED_ENVELOPE_OVERHEAD + wrapCount * KEY_WRAP_SIZE + paddedLength(plaintextLength)
}

// Seals plaintext as a version 1 envelope (design 4.1) for every recipient and signs it with
// the sender's identity key, writing it into dst. No client seals version 1 since protocol 40
// (sealEnvelopeV2); tests and benchmarks keep it, and openEnvelope opens it forever. The sender
// reads its own envelopes later only if it is one of the recipients. aad must be the builder's
// output for this conversation. dst must not overlap plaintext or aad. On failure dst holds no
// partial envelope.
sealEnvelope :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	senderIdentityPrivateKey: IdentityPrivateKeyBytes,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	messageKey: MessageKey
	ephemeralPrivateKey: EncryptionPrivateKeyBytes
	nonce: E2EENonce
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	defer crypto.zero_explicit(&ephemeralPrivateKey, size_of(ephemeralPrivateKey))
	if !generateRandomBytes(messageKey[:]) ||
	   !generateRandomBytes(ephemeralPrivateKey[:]) ||
	   !generateRandomBytes(nonce[:]) {
		return 0, .RandomUnavailable
	}
	return sealEnvelopeWithRandomness(
		kind,
		aad,
		plaintext,
		recipients,
		senderIdentityPrivateKey,
		messageKey,
		ephemeralPrivateKey,
		nonce,
		dst,
	)
}

// sealEnvelope with its random inputs supplied, for known-answer tests only.
@(private)
sealEnvelopeWithRandomness :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	senderIdentityPrivateKey: IdentityPrivateKeyBytes,
	messageKey: MessageKey,
	ephemeralPrivateKey: EncryptionPrivateKeyBytes,
	nonce: E2EENonce,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	if !envelopeKindIsValid(u8(kind)) {
		return 0, .UnknownKind
	}
	if len(aad) > E2EE_AAD_MAX_BYTES {
		return 0, .AADTooLarge
	}
	if len(recipients) == 0 {
		return 0, .NoRecipients
	}
	if len(recipients) > SEALED_ENVELOPE_MAX_WRAPS {
		return 0, .BadWrapCount
	}
	for recipient, index in recipients {
		if recipient.userID <= 0 {
			return 0, .BadRecipientUserID
		}
		for other in recipients[:index] {
			if other.userID == recipient.userID {
				return 0, .DuplicateRecipient
			}
		}
	}
	total := sealedEnvelopeSize(len(recipients), len(plaintext))
	if total > SEALED_ENVELOPE_V1_MAX_BYTES {
		return 0, .PlaintextTooLarge
	}
	if len(dst) < total {
		return 0, .BufferTooSmall
	}

	messageKey := messageKey
	ephemeralPrivateKey := ephemeralPrivateKey
	nonce := nonce
	ephemeralPublicKey: EncryptionPublicKeyBytes
	x25519.scalarmult_basepoint(ephemeralPublicKey[:], ephemeralPrivateKey[:])

	out := dst[:total]
	writer := e2eeWriter(out)
	e2eeWriteU8(&writer, SEALED_ENVELOPE_VERSION)
	e2eeWriteU8(&writer, u8(kind))
	e2eeWriteBytes(&writer, ephemeralPublicKey[:])
	e2eeWriteU16(&writer, u16(len(recipients)))
	for recipient in recipients {
		e2eeWriteInt(&writer, recipient.userID)
		wrapped := out[writer.offset:writer.offset + KEY_WRAP_WRAPPED_KEY_SIZE]
		if !envelopeWrapKey(
			kind,
			aad,
			ephemeralPrivateKey,
			ephemeralPublicKey,
			recipient.encryptionPublicKey,
			messageKey,
			wrapped,
		) {
			crypto.zero_explicit(raw_data(out), len(out))
			return 0, .BadRecipientKey
		}
		writer.offset += KEY_WRAP_WRAPPED_KEY_SIZE
	}
	e2eeWriteBytes(&writer, nonce[:])
	paddedSize := paddedLength(len(plaintext))
	e2eeWriteU32(&writer, u32(paddedSize + E2EE_TAG_SIZE))
	body := out[writer.offset:writer.offset + paddedSize]
	tag := out[writer.offset + paddedSize:writer.offset + paddedSize + E2EE_TAG_SIZE]
	_, _ = padPlaintext(plaintext, body)
	e2eeSeal(messageKey[:], nonce, aad, body, tag, body)
	writer.offset += paddedSize + E2EE_TAG_SIZE

	signedBytes := out[:writer.offset]
	signature, signOK := signWithDomain(
		senderIdentityPrivateKey,
		ENVELOPE_SIGNATURE_DOMAIN,
		aad,
		signedBytes,
	)
	if !signOK {
		crypto.zero_explicit(raw_data(out), len(out))
		return 0, .BadSigningKey
	}
	e2eeWriteBytes(&writer, signature[:])
	assert(writer.offset == total, "sealed envelope size mismatch")
	return total, .None
}

// ---------------------------------------------------------------------------------------------
// Sealed envelopes, version 2 (protocol 40, post-quantum design 2, 5.1, 5.2).

// Size of a version 2 core with wrapCount directory entries around plaintextLength bytes.
sealedEnvelopeV2CoreSize :: proc(wrapCount: int, plaintextLength: int) -> int {
	return SEALED_ENVELOPE_V2_CORE_OVERHEAD + wrapCount * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE +
		paddedLength(plaintextLength)
}

// Size of a whole version 2 envelope: the core and wrapCount wraps.
sealedEnvelopeV2Size :: proc(wrapCount: int, plaintextLength: int) -> int {
	return sealedEnvelopeV2CoreSize(wrapCount, plaintextLength) +
		wrapCount * ENVELOPE_V2_WRAP_SIZE
}

// What one recipient downloads of a version 2 envelope: the core and its own wrap.
sealedEnvelopeV2RecipientSize :: proc(wrapCount: int, plaintextLength: int) -> int {
	return sealedEnvelopeV2CoreSize(wrapCount, plaintextLength) + ENVELOPE_V2_WRAP_SIZE
}

// No client seals version 2 since protocol 49 (sealEnvelopeV3); tests and benchmarks keep it.
//
// Seals plaintext as a version 2 envelope for every recipient (each with its ML-KEM-768 key) and
// signs the core with the sender's identity key, writing core || wraps into dst
// (sealedEnvelopeV2Size bytes). Every recipient needs kemPublicKey: callers leave members
// without one out (PQ1). The same rules as sealEnvelope otherwise; on failure dst holds no
// partial envelope.
sealEnvelopeV2 :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	senderIdentityPrivateKey: IdentityPrivateKeyBytes,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	randomness: EnvelopeV2Randomness
	defer EnvelopeV2Randomness_wipe(&randomness)
	if !generateRandomBytes(randomness.messageKey[:]) ||
	   !generateRandomBytes(randomness.ephemeralPrivateKey[:]) ||
	   !generateRandomBytes(randomness.nonce[:]) {
		return 0, .RandomUnavailable
	}
	for index in 0 ..< min(len(recipients), SEALED_ENVELOPE_MAX_WRAPS) {
		if !generateRandomBytes(randomness.kem[index][:]) {
			return 0, .RandomUnavailable
		}
	}
	return sealEnvelopeV2WithRandomness(
		kind,
		aad,
		plaintext,
		recipients,
		senderIdentityPrivateKey,
		&randomness,
		dst,
	)
}

// sealEnvelopeV2 with its random inputs supplied, for known-answer tests only: the ML-KEM
// encapsulations go through FIPS 203's derandomized ML-KEM.Encaps_internal.
@(private)
sealEnvelopeV2WithRandomness :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	senderIdentityPrivateKey: IdentityPrivateKeyBytes,
	randomness: ^EnvelopeV2Randomness,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	if !envelopeKindIsValid(u8(kind)) {
		return 0, .UnknownKind
	}
	if len(aad) > E2EE_AAD_MAX_BYTES {
		return 0, .AADTooLarge
	}
	if len(recipients) == 0 {
		return 0, .NoRecipients
	}
	if len(recipients) > SEALED_ENVELOPE_MAX_WRAPS {
		return 0, .BadWrapCount
	}
	for recipient, index in recipients {
		if recipient.userID <= 0 {
			return 0, .BadRecipientUserID
		}
		for other in recipients[:index] {
			if other.userID == recipient.userID {
				return 0, .DuplicateRecipient
			}
		}
		if recipient.kemPublicKey == nil {
			return 0, .MissingKEMKey
		}
		if recipient.kemPublicKey.pke_ek.k != _mlkem.K_768 {
			return 0, .BadRecipientKEMKey
		}
	}
	if paddedLength(len(plaintext)) + E2EE_TAG_SIZE > SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES {
		return 0, .PlaintextTooLarge
	}
	coreSize := sealedEnvelopeV2CoreSize(len(recipients), len(plaintext))
	total := coreSize + len(recipients) * ENVELOPE_V2_WRAP_SIZE
	if coreSize > SEALED_ENVELOPE_CORE_MAX_BYTES || total > SEALED_ENVELOPE_MAX_BYTES {
		return 0, .PlaintextTooLarge
	}
	if len(dst) < total {
		return 0, .BufferTooSmall
	}

	ephemeralPublicKey: EncryptionPublicKeyBytes
	x25519.scalarmult_basepoint(ephemeralPublicKey[:], randomness.ephemeralPrivateKey[:])

	out := dst[:total]
	core := out[:coreSize]
	writer := e2eeWriter(core)
	e2eeWriteU8(&writer, SEALED_ENVELOPE_V2_VERSION)
	e2eeWriteU8(&writer, u8(kind))
	e2eeWriteU8(&writer, u8(KEMAlgorithm.MLKEM768))
	e2eeWriteBytes(&writer, ephemeralPublicKey[:])
	e2eeWriteU16(&writer, u16(len(recipients)))
	directoryStart := writer.offset
	for recipient, index in recipients {
		wrap := out[coreSize + index * ENVELOPE_V2_WRAP_SIZE:][:ENVELOPE_V2_WRAP_SIZE]
		endian.unchecked_put_u64le(wrap[:8], u64(i64(recipient.userID)))
		wrapErr := envelopeWrapKeyV2(
			kind,
			aad,
			randomness.ephemeralPrivateKey,
			ephemeralPublicKey,
			recipient,
			envelopeRecipientKEMDigest(recipient),
			randomness.kem[index],
			randomness.messageKey,
			wrap[8:],
		)
		if wrapErr != .None {
			crypto.zero_explicit(raw_data(out), len(out))
			return 0, wrapErr
		}
		e2eeWriteInt(&writer, recipient.userID)
		digest := envelopeV2WrapDigest(wrap)
		e2eeWriteBytes(&writer, digest[:])
	}
	assert(
		writer.offset == directoryStart + len(recipients) * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE,
		"envelope directory size mismatch",
	)
	e2eeWriteBytes(&writer, randomness.nonce[:])
	paddedSize := paddedLength(len(plaintext))
	e2eeWriteU32(&writer, u32(paddedSize + E2EE_TAG_SIZE))
	body := core[writer.offset:writer.offset + paddedSize]
	tag := core[writer.offset + paddedSize:writer.offset + paddedSize + E2EE_TAG_SIZE]
	_, _ = padPlaintext(plaintext, body)
	e2eeSeal(randomness.messageKey[:], randomness.nonce, aad, body, tag, body)
	writer.offset += paddedSize + E2EE_TAG_SIZE

	signature, signOK := signWithDomain(
		senderIdentityPrivateKey,
		ENVELOPE_V2_SIGNATURE_DOMAIN,
		aad,
		core[:writer.offset],
	)
	if !signOK {
		crypto.zero_explicit(raw_data(out), len(out))
		return 0, .BadSigningKey
	}
	e2eeWriteBytes(&writer, signature[:])
	assert(writer.offset == coreSize, "sealed envelope core size mismatch")
	return total, .None
}

// SHA-256 of one version 2 wrap: what its directory entry names.
envelopeV2WrapDigest :: proc(wrap: []u8) -> EnvelopeV2Digest {
	digest: EnvelopeV2Digest
	crypto_hash.hash_bytes_to_buffer(.SHA256, wrap, digest[:])
	return digest
}

// The wrap at index in a version 2 envelope's wraps (wrapCount * ENVELOPE_V2_WRAP_SIZE bytes).
envelopeV2Wrap :: proc(wraps: []u8, index: int) -> []u8 {
	return wraps[index * ENVELOPE_V2_WRAP_SIZE:][:ENVELOPE_V2_WRAP_SIZE]
}

// The user ID a version 2 wrap names (its first 8 bytes).
envelopeV2WrapUserID :: proc(wrap: []u8) -> int {
	return int(i64(endian.unchecked_get_u64le(wrap[:8])))
}

// The structure check the server runs on a whole version 2 envelope before it stores or relays
// it, without any key: the core's structure (decodeSealedEnvelope's checks), exactly wrapCount
// wraps after it, and each wrap's user ID and SHA-256 equal to its directory entry. A version 1
// envelope is UnsupportedVersion (nothing seals one since protocol 40). Returns the decoded
// core, which borrows data, and the wraps (a slice of data, in directory order). The caller
// still checks the signature over the core (verifySealedEnvelopeSignature).
checkEnvelopeV2Structure :: proc(
	data: []u8,
) -> (
	envelope: SealedEnvelope,
	wraps: []u8,
	err: E2EEError,
) {
	if len(data) > SEALED_ENVELOPE_MAX_BYTES {
		return {}, nil, .TooLarge
	}
	if len(data) > 0 && data[0] != SEALED_ENVELOPE_V2_VERSION {
		return {}, nil, .UnsupportedVersion
	}
	coreLength: int
	envelope, coreLength = decodeEnvelopePrefix(data) or_return
	wraps = data[coreLength:]
	wantedLength := envelope.wrapCount * ENVELOPE_V2_WRAP_SIZE
	if len(wraps) < wantedLength {
		return {}, nil, .Truncated
	}
	if len(wraps) > wantedLength {
		return {}, nil, .TrailingBytes
	}
	for index in 0 ..< envelope.wrapCount {
		wrap := envelopeV2Wrap(wraps, index)
		offset := index * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE
		entry := envelope.directory[offset:][:ENVELOPE_V2_DIRECTORY_ENTRY_SIZE]
		if envelopeV2WrapUserID(wrap) != SealedEnvelope_recipientUserID(envelope, index) {
			return {}, nil, .WrongWrapRecipient
		}
		digest := envelopeV2WrapDigest(wrap)
		if crypto.compare_constant_time(digest[:], entry[8:]) != 1 {
			return {}, nil, .BadWrapDigest
		}
	}
	return envelope, wraps, .None
}

// Opens a version 2 envelope from its core and the caller's own wrap, as a room key or voice
// key recipient gets them from the server (post-quantum design 5.2, 5.3). Order: the core's
// structure, the signature against the pinned senderIdentityPublicKey, the kind, the caller's
// directory entry, the wrap's size, SHA-256 and user ID against it, the ML-KEM decapsulation and
// X25519 agreement, the wrap, the body and the padding. ownKEMKey is the caller's ML-KEM-768
// decapsulation key. dst needs SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES. A version 1 envelope is
// UnsupportedVersion here (openEnvelope opens every version). Every failure is final.
openEnvelopeV2 :: proc(
	core: []u8,
	wrap: []u8,
	expectedKind: EnvelopeKind,
	aad: []u8,
	senderIdentityPublicKey: IdentityPublicKeyBytes,
	recipientUserID: int,
	recipientKeyPair: EncryptionKeyPair,
	ownKEMKey: ^mlkem.Decapsulation_Key,
	dst: []u8,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	if len(core) > 0 && core[0] != SEALED_ENVELOPE_V2_VERSION {
		return nil, .UnsupportedVersion
	}
	return openEnvelope(
		core,
		expectedKind,
		aad,
		senderIdentityPublicKey,
		recipientUserID,
		recipientKeyPair,
		dst,
		{wrap = wrap},
		ownKEMKey,
	)
}

@(private = "file")
envelopeRecipientKEMDigest :: proc(recipient: EnvelopeRecipient) -> KEMPublicKeyDigest {
	publicKey: KEMPublicKeyBytes
	mlkem.encapsulation_key_bytes(recipient.kemPublicKey, publicKey[:])
	return kemPublicKeyDigest(publicKey)
}

// The hybrid wrap of K for one recipient (post-quantum design section 2) of a version 2 or 3
// envelope, written into sealed (the wrap after its header): kemCiphertext || wrappedKey.
@(private = "file")
envelopeWrapKeyV2 :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	ephemeralPrivateKey: EncryptionPrivateKeyBytes,
	ephemeralPublicKey: EncryptionPublicKeyBytes,
	recipient: EnvelopeRecipient,
	recipientKEMDigest: KEMPublicKeyDigest,
	kemRandomness: KEMEncapsulationRandomness,
	messageKey: MessageKey,
	sealed: []u8,
) -> E2EEError {
	ephemeralPrivateKey := ephemeralPrivateKey
	recipientPublicKey := recipient.encryptionPublicKey
	kemRandomness := kemRandomness
	messageKey := messageKey
	defer crypto.zero_explicit(&ephemeralPrivateKey, size_of(ephemeralPrivateKey))
	defer crypto.zero_explicit(&kemRandomness, size_of(kemRandomness))
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	x25519Secret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8
	defer crypto.zero_explicit(&x25519Secret, size_of(x25519Secret))
	x25519.scalarmult(x25519Secret[:], ephemeralPrivateKey[:], recipientPublicKey[:])
	if crypto.is_zero_constant_time(x25519Secret[:]) == 1 {
		return .BadRecipientKey
	}
	kemCiphertext := sealed[:KEM_CIPHERTEXT_SIZE]
	kemSecret: [KEM_SHARED_SECRET_SIZE]u8
	defer crypto.zero_explicit(&kemSecret, size_of(kemSecret))
	_mlkem.kem_encaps_internal(
		kemSecret[:],
		kemCiphertext,
		recipient.kemPublicKey,
		kemRandomness[:],
	)
	wrapKey := deriveEnvelopeWrapKeyV2(
		kemSecret,
		x25519Secret,
		ephemeralPublicKey,
		recipientPublicKey,
		kind,
		kemCiphertext,
		recipientKEMDigest,
		aad,
	)
	defer crypto.zero_explicit(&wrapKey, size_of(wrapKey))
	wrapped := sealed[KEM_CIPHERTEXT_SIZE:]
	zeroNonce: E2EENonce
	e2eeSeal(
		wrapKey[:],
		zeroNonce,
		nil,
		wrapped[:E2EE_KEY_SIZE],
		wrapped[E2EE_KEY_SIZE:KEY_WRAP_WRAPPED_KEY_SIZE],
		messageKey[:],
	)
	return .None
}

// Whether ownKEMKey can open a version 2 or 3 wrap.
@(private = "file")
decapsulationKeyIsUsable :: proc(ownKEMKey: ^mlkem.Decapsulation_Key) -> bool {
	return ownKEMKey != nil && ownKEMKey.pke_dk.k == _mlkem.K_768
}

@(private = "file")
ownKEMPublicKeyDigest :: proc(ownKEMKey: ^mlkem.Decapsulation_Key) -> KEMPublicKeyDigest {
	publicKey: KEMPublicKeyBytes
	mlkem.decapsulation_key_encaps_bytes(ownKEMKey, publicKey[:])
	return kemPublicKeyDigest(publicKey)
}

// Unwraps K from the caller's own version 2 or 3 wrap, already checked against the signed core.
// sealed is the wrap after its header, ownKEMDigest the SHA-256 of ownKEMKey's public key.
@(private = "file")
unwrapEnvelopeKeyV2 :: proc(
	envelope: SealedEnvelope,
	sealed: []u8,
	aad: []u8,
	recipientKeyPair: EncryptionKeyPair,
	ownKEMKey: ^mlkem.Decapsulation_Key,
	ownKEMDigest: KEMPublicKeyDigest,
	messageKey: ^MessageKey,
) -> E2EEError {
	recipientKeyPair := recipientKeyPair
	defer EncryptionKeyPair_wipe(&recipientKeyPair)
	ephemeralKey := envelope.ephemeralKey
	x25519Secret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8
	defer crypto.zero_explicit(&x25519Secret, size_of(x25519Secret))
	x25519.scalarmult(x25519Secret[:], recipientKeyPair.privateKey[:], ephemeralKey[:])
	if crypto.is_zero_constant_time(x25519Secret[:]) == 1 {
		return .BadEphemeralKey
	}
	kemCiphertext := sealed[:KEM_CIPHERTEXT_SIZE]
	kemSecret: [KEM_SHARED_SECRET_SIZE]u8
	defer crypto.zero_explicit(&kemSecret, size_of(kemSecret))
	// Implicit rejection: a changed ciphertext gives another secret, and the wrap fails below.
	_mlkem.kem_decaps_internal(kemSecret[:], ownKEMKey, kemCiphertext)
	wrapKey := deriveEnvelopeWrapKeyV2(
		kemSecret,
		x25519Secret,
		envelope.ephemeralKey,
		recipientKeyPair.publicKey,
		envelope.kind,
		kemCiphertext,
		ownKEMDigest,
		aad,
	)
	defer crypto.zero_explicit(&wrapKey, size_of(wrapKey))
	wrapped := sealed[KEM_CIPHERTEXT_SIZE:]
	zeroNonce: E2EENonce
	if !e2eeOpen(
		wrapKey[:],
		zeroNonce,
		nil,
		wrapped[:E2EE_KEY_SIZE],
		wrapped[E2EE_KEY_SIZE:KEY_WRAP_WRAPPED_KEY_SIZE],
		messageKey^[:],
	) {
		return .BadWrap
	}
	return .None
}

// wrapKey_R = HKDF-SHA256(ikm = ss_mlkem || ss_x25519, salt = ephemeralKey || R.x25519,
// info = "haychat-e2ee-wrap-v2" || kind || kemAlgorithm || SHA-256(kemCiphertext)
// || SHA-256(R.kemPublicKey) || AAD), 32 bytes (post-quantum design 2).
@(private)
deriveEnvelopeWrapKeyV2 :: proc(
	kemSecret: [KEM_SHARED_SECRET_SIZE]u8,
	x25519Secret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8,
	ephemeralPublicKey: EncryptionPublicKeyBytes,
	recipientPublicKey: EncryptionPublicKeyBytes,
	kind: EnvelopeKind,
	kemCiphertext: []u8,
	recipientKEMPublicKeyDigest: KEMPublicKeyDigest,
	aad: []u8,
) -> [E2EE_KEY_SIZE]u8 {
	kemSecret := kemSecret
	x25519Secret := x25519Secret
	defer crypto.zero_explicit(&kemSecret, size_of(kemSecret))
	defer crypto.zero_explicit(&x25519Secret, size_of(x25519Secret))
	ephemeralPublicKey := ephemeralPublicKey
	recipientPublicKey := recipientPublicKey
	recipientKEMPublicKeyDigest := recipientKEMPublicKeyDigest
	ikm: [KEM_SHARED_SECRET_SIZE + ENCRYPTION_PUBLIC_KEY_SIZE]u8
	defer crypto.zero_explicit(&ikm, size_of(ikm))
	copy(ikm[:KEM_SHARED_SECRET_SIZE], kemSecret[:])
	copy(ikm[KEM_SHARED_SECRET_SIZE:], x25519Secret[:])
	salt: [2 * ENCRYPTION_PUBLIC_KEY_SIZE]u8
	copy(salt[:ENCRYPTION_PUBLIC_KEY_SIZE], ephemeralPublicKey[:])
	copy(salt[ENCRYPTION_PUBLIC_KEY_SIZE:], recipientPublicKey[:])
	ciphertextDigest: EnvelopeV2Digest
	crypto_hash.hash_bytes_to_buffer(.SHA256, kemCiphertext, ciphertextDigest[:])
	info: [len(ENVELOPE_V2_WRAP_INFO) + 2 + 2 * ENVELOPE_V2_DIGEST_SIZE + E2EE_AAD_MAX_BYTES]u8
	assert(len(aad) <= E2EE_AAD_MAX_BYTES, "envelope AAD too long")
	writer := e2eeWriter(info[:])
	e2eeWriteString(&writer, ENVELOPE_V2_WRAP_INFO)
	e2eeWriteU8(&writer, u8(kind))
	e2eeWriteU8(&writer, u8(KEMAlgorithm.MLKEM768))
	e2eeWriteBytes(&writer, ciphertextDigest[:])
	e2eeWriteBytes(&writer, recipientKEMPublicKeyDigest[:])
	e2eeWriteBytes(&writer, aad)
	wrapKey: [E2EE_KEY_SIZE]u8
	hkdf.extract_and_expand(.SHA256, salt[:], ikm[:], info[:writer.offset], wrapKey[:])
	return wrapKey
}

// ---------------------------------------------------------------------------------------------
// Sealed envelopes, version 3 (protocol 49, forward secrecy design 7.1).

// The tree over a version 3 envelope's wraps (RFC 9162, 2.1.1). Its input is always the list of
// leaf hashes, ENVELOPE_TREE_HASH_SIZE bytes each: that is what the server keeps of the wraps.

envelopeTreeLeafHash :: proc(wrap: []u8) -> EnvelopeTreeHash {
	hash: EnvelopeTreeHash
	prefix := [1]u8{0x00}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, prefix[:])
	sha2.update(&ctx, wrap)
	sha2.final(&ctx, hash[:])
	return hash
}

envelopeTreeNodeHash :: proc(left, right: EnvelopeTreeHash) -> EnvelopeTreeHash {
	left, right := left, right
	input: [1 + 2 * ENVELOPE_TREE_HASH_SIZE]u8
	input[0] = 0x01
	copy(input[1:], left[:])
	copy(input[1 + ENVELOPE_TREE_HASH_SIZE:], right[:])
	hash: EnvelopeTreeHash
	crypto_hash.hash_bytes_to_buffer(.SHA256, input[:], hash[:])
	return hash
}

// The leaf hashes of wraps (n * ENVELOPE_V3_WRAP_SIZE bytes) into leaves (n hashes).
envelopeV3LeafHashes :: proc(wraps: []u8, leaves: []u8) {
	count := len(wraps) / ENVELOPE_V3_WRAP_SIZE
	assert(len(leaves) == count * ENVELOPE_TREE_HASH_SIZE, "wrong size for the leaf hashes")
	for index in 0 ..< count {
		hash := envelopeTreeLeafHash(envelopeV3Wrap(wraps, index))
		copy(leaves[index * ENVELOPE_TREE_HASH_SIZE:], hash[:])
	}
}

// The root over wraps (1..SEALED_ENVELOPE_MAX_WRAPS of ENVELOPE_V3_WRAP_SIZE bytes).
@(private = "file")
envelopeV3WrapRoot :: proc(wraps: []u8) -> EnvelopeTreeHash {
	leaves: [SEALED_ENVELOPE_MAX_WRAPS * ENVELOPE_TREE_HASH_SIZE]u8
	leafHashes := leaves[:len(wraps) / ENVELOPE_V3_WRAP_SIZE * ENVELOPE_TREE_HASH_SIZE]
	envelopeV3LeafHashes(wraps, leafHashes)
	tree: EnvelopeTree
	built := EnvelopeTree_build(&tree, leafHashes)
	assert(built, "no wraps to hash")
	return EnvelopeTree_root(&tree)
}

// Every hash of a tree over an envelope's wraps, level by level from the leaves to the root, so
// that the server hashes once and then reads a path for each recipient. Zero until built.
EnvelopeTree :: struct {
	count:  int, // leaves
	// 0 ..< count the leaves, then each level after the one below it, the root last.
	hashes: [2 * SEALED_ENVELOPE_MAX_WRAPS + ENVELOPE_V3_PATH_MAX_HASHES]EnvelopeTreeHash,
}

// The tree over leaves (ENVELOPE_TREE_HASH_SIZE bytes each). False for none, for more than
// SEALED_ENVELOPE_MAX_WRAPS and for a part of one.
EnvelopeTree_build :: proc(tree: ^EnvelopeTree, leaves: []u8) -> bool {
	count := len(leaves) / ENVELOPE_TREE_HASH_SIZE
	if count == 0 ||
	   count > SEALED_ENVELOPE_MAX_WRAPS ||
	   len(leaves) != count * ENVELOPE_TREE_HASH_SIZE {
		tree.count = 0
		return false
	}
	tree.count = count
	for &hash, index in tree.hashes[:count] {
		copy(hash[:], leaves[index * ENVELOPE_TREE_HASH_SIZE:][:ENVELOPE_TREE_HASH_SIZE])
	}
	// Neighbours are hashed together, and a last one without a neighbour moves up as it is: the
	// same tree as RFC 9162's recursive definition.
	start := 0
	for count > 1 {
		level := tree.hashes[start:start + count]
		above := tree.hashes[start + count:]
		for index in 0 ..< count / 2 {
			above[index] = envelopeTreeNodeHash(level[2 * index], level[2 * index + 1])
		}
		if count % 2 == 1 {
			above[count / 2] = level[count - 1]
		}
		start += count
		count = (count + 1) / 2
	}
	return true
}

EnvelopeTree_root :: proc(tree: ^EnvelopeTree) -> EnvelopeTreeHash {
	start := 0
	for count := tree.count; count > 1; count = (count + 1) / 2 {
		start += count
	}
	return tree.hashes[start]
}

// Writes the hashes that lead from the leaf at position to the root into path, the leaf's
// neighbour first, and returns that part of it. Nothing for a position outside the tree.
EnvelopeTree_path :: proc(
	tree: ^EnvelopeTree,
	position: int,
	path: ^[ENVELOPE_V3_PATH_MAX_BYTES]u8,
) -> []u8 {
	if position < 0 || position >= tree.count {
		return nil
	}
	length, start, at := 0, 0, position
	for count := tree.count; count > 1; count = (count + 1) / 2 {
		if neighbour := at ~ 1; neighbour < count {
			copy(path[length:], tree.hashes[start + neighbour][:])
			length += ENVELOPE_TREE_HASH_SIZE
		}
		start += count
		at /= 2
	}
	return path[:length]
}

// The root that leaf at position among wrapCount leaves leads to with path. ok is false when path
// is not exactly as long as position and wrapCount require. The caller compares the root.
envelopeTreePathRoot :: proc(
	leaf: EnvelopeTreeHash,
	position, wrapCount: int,
	path: []u8,
) -> (
	root: EnvelopeTreeHash,
	ok: bool,
) {
	if wrapCount <= 0 ||
	   wrapCount > SEALED_ENVELOPE_MAX_WRAPS ||
	   position < 0 ||
	   position >= wrapCount {
		return {}, false
	}
	root = leaf
	rest := path
	at, count := position, wrapCount
	for count > 1 {
		if at ~ 1 < count {
			if len(rest) < ENVELOPE_TREE_HASH_SIZE {
				return {}, false
			}
			neighbour: EnvelopeTreeHash
			copy(neighbour[:], rest[:ENVELOPE_TREE_HASH_SIZE])
			rest = rest[ENVELOPE_TREE_HASH_SIZE:]
			if at % 2 == 0 {
				root = envelopeTreeNodeHash(root, neighbour)
			} else {
				root = envelopeTreeNodeHash(neighbour, root)
			}
		}
		at /= 2
		count = (count + 1) / 2
	}
	if len(rest) != 0 {
		return {}, false
	}
	return root, true
}

// Size of a version 3 core around plaintextLength bytes; the wraps do not change it.
sealedEnvelopeV3CoreSize :: proc(plaintextLength: int) -> int {
	return SEALED_ENVELOPE_V3_CORE_OVERHEAD + paddedLength(plaintextLength)
}

// Size of a whole version 3 envelope: the core and wrapCount wraps.
sealedEnvelopeV3Size :: proc(wrapCount: int, plaintextLength: int) -> int {
	return sealedEnvelopeV3CoreSize(plaintextLength) + wrapCount * ENVELOPE_V3_WRAP_SIZE
}

// The most one recipient downloads of a version 3 envelope: the core, its own wrap and the
// longest path in a tree of wrapCount leaves.
sealedEnvelopeV3RecipientSize :: proc(wrapCount: int, plaintextLength: int) -> int {
	hashes := 0
	for count := wrapCount; count > 1; count = (count + 1) / 2 {
		hashes += 1
	}
	return(
		sealedEnvelopeV3CoreSize(plaintextLength) +
		ENVELOPE_V3_WRAP_SIZE +
		hashes * ENVELOPE_TREE_HASH_SIZE \
	)
}

// The wrap at index in a version 3 envelope's wraps (wrapCount * ENVELOPE_V3_WRAP_SIZE bytes).
envelopeV3Wrap :: proc(wraps: []u8, index: int) -> []u8 {
	return wraps[index * ENVELOPE_V3_WRAP_SIZE:][:ENVELOPE_V3_WRAP_SIZE]
}

// The user ID a version 3 wrap names (its first 8 bytes).
envelopeV3WrapUserID :: proc(wrap: []u8) -> int {
	return int(i64(endian.unchecked_get_u64le(wrap[:8])))
}

// The ID of the key a version 3 wrap was made for (the 8 bytes after the user ID).
envelopeV3WrapKeyID :: proc(wrap: []u8) -> EncryptionKeyID {
	id: EncryptionKeyID
	copy(id[:], wrap[8:ENVELOPE_V3_WRAP_HEADER_SIZE])
	return id
}

// The order of version 3 wraps: by account, then by key ID.
@(private = "file")
envelopeV3WrapCompare :: proc(
	userA: int,
	keyA: EncryptionKeyID,
	userB: int,
	keyB: EncryptionKeyID,
) -> int {
	if userA != userB {
		return userA < userB ? -1 : 1
	}
	keyA, keyB := keyA, keyB
	return bytesCompare(keyA[:], keyB[:])
}

// Seals plaintext as a version 3 envelope for every recipient (each with its ML-KEM-768 key) and
// signs the core with the sender's identity key, writing core || wraps into dst
// (sealedEnvelopeV3Size bytes). Recipients may come in any order and one account with several
// keys; the same key twice is a DuplicateRecipient. Every recipient needs kemPublicKey: callers
// leave members without one out (PQ1). On failure dst holds no partial envelope.
sealEnvelopeV3 :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	signingKey: SigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	randomness: EnvelopeV2Randomness
	defer EnvelopeV2Randomness_wipe(&randomness)
	if !generateRandomBytes(randomness.messageKey[:]) ||
	   !generateRandomBytes(randomness.ephemeralPrivateKey[:]) ||
	   !generateRandomBytes(randomness.nonce[:]) {
		return 0, .RandomUnavailable
	}
	for index in 0 ..< min(len(recipients), SEALED_ENVELOPE_MAX_WRAPS) {
		if !generateRandomBytes(randomness.kem[index][:]) {
			return 0, .RandomUnavailable
		}
	}
	return sealEnvelopeV3WithRandomness(
		kind,
		aad,
		plaintext,
		recipients,
		signingKey,
		&randomness,
		dst,
	)
}

// The commitment to a message key that signed bytes carry (see the top of this file).
messageKeyCommitment :: proc(messageKey: MessageKey) -> KeyCommitment {
	messageKey := messageKey
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	commitment: KeyCommitment
	info := KEY_COMMITMENT_INFO
	hkdf.extract_and_expand(.SHA256, nil, messageKey[:], transmute([]u8)info, commitment[:])
	return commitment
}

// Whether messageKey is the key that commitment names. Whoever holds a message key checks this
// before opening the body: a recipient, and anyone a key is disclosed to (a message report).
messageKeyIsCommitted :: proc(messageKey: MessageKey, commitment: KeyCommitment) -> bool {
	commitment := commitment
	computed := messageKeyCommitment(messageKey)
	return crypto.compare_constant_time(computed[:], commitment[:]) == 1
}

// sealEnvelopeV3 with its random inputs supplied, for known-answer tests only.
@(private)
sealEnvelopeV3WithRandomness :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	signingKey: SigningKey,
	randomness: ^EnvelopeV2Randomness,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	if !envelopeKindIsValid(u8(kind)) {
		return 0, .UnknownKind
	}
	if len(aad) > E2EE_AAD_MAX_BYTES {
		return 0, .AADTooLarge
	}
	if len(recipients) == 0 {
		return 0, .NoRecipients
	}
	if len(recipients) > SEALED_ENVELOPE_MAX_WRAPS {
		return 0, .BadWrapCount
	}
	// The recipients in wrap order, each with what names its key.
	Ordered :: struct {
		recipient: EnvelopeRecipient,
		kemDigest: KEMPublicKeyDigest,
		keyID:     EncryptionKeyID,
	}
	ordered: [SEALED_ENVELOPE_MAX_WRAPS]Ordered
	for recipient, index in recipients {
		if recipient.userID <= 0 {
			return 0, .BadRecipientUserID
		}
		if recipient.kemPublicKey == nil {
			return 0, .MissingKEMKey
		}
		if recipient.kemPublicKey.pke_ek.k != _mlkem.K_768 {
			return 0, .BadRecipientKEMKey
		}
		entry := Ordered {
			recipient = recipient,
			kemDigest = envelopeRecipientKEMDigest(recipient),
		}
		entry.keyID = encryptionKeyID(recipient.encryptionPublicKey, entry.kemDigest)
		at := index
		for ; at > 0; at -= 1 {
			before := &ordered[at - 1]
			order := envelopeV3WrapCompare(
				before.recipient.userID,
				before.keyID,
				recipient.userID,
				entry.keyID,
			)
			if order == 0 {
				return 0, .DuplicateRecipient
			}
			if order < 0 {
				break
			}
			ordered[at] = before^
		}
		ordered[at] = entry
	}
	if paddedLength(len(plaintext)) + E2EE_TAG_SIZE > SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES {
		return 0, .PlaintextTooLarge
	}
	coreSize := sealedEnvelopeV3CoreSize(len(plaintext))
	total := coreSize + len(recipients) * ENVELOPE_V3_WRAP_SIZE
	if coreSize > SEALED_ENVELOPE_CORE_MAX_BYTES || total > SEALED_ENVELOPE_MAX_BYTES {
		return 0, .PlaintextTooLarge
	}
	if len(dst) < total {
		return 0, .BufferTooSmall
	}

	ephemeralPublicKey: EncryptionPublicKeyBytes
	x25519.scalarmult_basepoint(ephemeralPublicKey[:], randomness.ephemeralPrivateKey[:])

	out := dst[:total]
	core := out[:coreSize]
	wraps := out[coreSize:]
	for &entry, index in ordered[:len(recipients)] {
		wrap := envelopeV3Wrap(wraps, index)
		endian.unchecked_put_u64le(wrap[:8], u64(i64(entry.recipient.userID)))
		copy(wrap[8:ENVELOPE_V3_WRAP_HEADER_SIZE], entry.keyID[:])
		wrapErr := envelopeWrapKeyV2(
			kind,
			aad,
			randomness.ephemeralPrivateKey,
			ephemeralPublicKey,
			entry.recipient,
			entry.kemDigest,
			randomness.kem[index],
			randomness.messageKey,
			wrap[ENVELOPE_V3_WRAP_HEADER_SIZE:],
		)
		if wrapErr != .None {
			crypto.zero_explicit(raw_data(out), len(out))
			return 0, wrapErr
		}
	}
	root := envelopeV3WrapRoot(wraps)
	commitment := messageKeyCommitment(randomness.messageKey)

	writer := e2eeWriter(core)
	e2eeWriteU8(&writer, SEALED_ENVELOPE_V3_VERSION)
	e2eeWriteU8(&writer, u8(kind))
	e2eeWriteU8(&writer, u8(KEMAlgorithm.MLKEM768))
	e2eeWriteBytes(&writer, ephemeralPublicKey[:])
	e2eeWriteU16(&writer, u16(len(recipients)))
	e2eeWriteBytes(&writer, root[:])
	e2eeWriteBytes(&writer, commitment[:])
	e2eeWriteBytes(&writer, randomness.nonce[:])
	paddedSize := paddedLength(len(plaintext))
	e2eeWriteU32(&writer, u32(paddedSize + E2EE_TAG_SIZE))
	body := core[writer.offset:writer.offset + paddedSize]
	tag := core[writer.offset + paddedSize:writer.offset + paddedSize + E2EE_TAG_SIZE]
	_, _ = padPlaintext(plaintext, body)
	e2eeSeal(randomness.messageKey[:], randomness.nonce, aad, body, tag, body)
	writer.offset += paddedSize + E2EE_TAG_SIZE

	signature, signOK := signWithDomain(
		signingKey,
		ENVELOPE_V3_SIGNATURE_DOMAIN,
		aad,
		core[:writer.offset],
	)
	if !signOK {
		crypto.zero_explicit(raw_data(out), len(out))
		return 0, .BadSigningKey
	}
	e2eeWriteBytes(&writer, signature[:])
	assert(writer.offset == coreSize, "sealed envelope core size mismatch")
	return total, .None
}

// The structure check the server runs on a whole version 3 envelope before it stores or relays
// it, without any key: the core's structure, exactly wrapCount wraps after it, their order, none
// twice, and the root over them. An older envelope is UnsupportedVersion (nothing seals one since
// protocol 49). The result borrows data: its core, and its wraps in tree order. The caller still
// checks the signature over the core (verifySealedEnvelopeSignature) and that the wraps name
// current keys, which only the database knows.
checkEnvelopeV3Structure :: proc(data: []u8) -> (envelope: SealedEnvelope, err: E2EEError) {
	if len(data) > SEALED_ENVELOPE_MAX_BYTES {
		return {}, .TooLarge
	}
	if len(data) > 0 && data[0] != SEALED_ENVELOPE_V3_VERSION {
		return {}, .UnsupportedVersion
	}
	coreLength: int
	envelope, coreLength = decodeEnvelopePrefix(data) or_return
	wantedLength := coreLength + envelope.wrapCount * ENVELOPE_V3_WRAP_SIZE
	if len(data) < wantedLength {
		return {}, .Truncated
	}
	if len(data) > wantedLength {
		return {}, .TrailingBytes
	}
	envelope.wraps = data[coreLength:]
	checkEnvelopeV3Wraps(envelope) or_return
	return envelope, .None
}

// The wraps of a whole version 3 envelope: positive accounts, ascending by account and key ID
// with no pair twice, and together the root in the core.
@(private = "file")
checkEnvelopeV3Wraps :: proc(envelope: SealedEnvelope) -> E2EEError {
	for index in 0 ..< envelope.wrapCount {
		wrap := envelopeV3Wrap(envelope.wraps, index)
		if envelopeV3WrapUserID(wrap) <= 0 {
			return .BadRecipientUserID
		}
		if index == 0 {
			continue
		}
		before := envelopeV3Wrap(envelope.wraps, index - 1)
		order := envelopeV3WrapCompare(
			envelopeV3WrapUserID(before),
			envelopeV3WrapKeyID(before),
			envelopeV3WrapUserID(wrap),
			envelopeV3WrapKeyID(wrap),
		)
		if order >= 0 {
			return .BadWrapOrder
		}
	}
	if envelopeV3WrapRoot(envelope.wraps) != envelope.wrapRoot {
		return .BadWrapRoot
	}
	return .None
}

// ---------------------------------------------------------------------------------------------
// Decoding and opening, every version.

// Reads an envelope's structure without verifying anything cryptographic: a whole version 1
// envelope, or exactly a version 2 or 3 core (no wraps; checkEnvelopeV2Structure and
// checkEnvelopeV3Structure read a whole one). The result borrows data. Refuses unknown versions,
// kinds and ML-KEM algorithms, zero or too many wraps, non-positive or repeated recipient IDs,
// impossible ciphertext lengths and trailing bytes.
decodeSealedEnvelope :: proc(data: []u8) -> (envelope: SealedEnvelope, err: E2EEError) {
	length: int
	envelope, length = decodeEnvelopePrefix(data) or_return
	if length != len(data) {
		return {}, .TrailingBytes
	}
	return envelope, .None
}

// Decodes a version 1 envelope (all of data) or the version 2 or 3 core data starts with, and
// returns the core's length; bytes after such a core are left to the caller.
@(private = "file")
decodeEnvelopePrefix :: proc(
	data: []u8,
) -> (
	envelope: SealedEnvelope,
	length: int,
	err: E2EEError,
) {
	if len(data) == 0 {
		return {}, 0, .Truncated
	}
	switch data[0] {
	case SEALED_ENVELOPE_VERSION:
		envelope = decodeSealedEnvelopeV1(data) or_return
		return envelope, len(data), .None
	case SEALED_ENVELOPE_V2_VERSION, SEALED_ENVELOPE_V3_VERSION:
	case:
		return {}, 0, .UnsupportedVersion
	}
	// Both versions have the same fields up to the wrap count.
	if len(data) < SEALED_ENVELOPE_V2_HEADER_SIZE {
		return {}, 0, .Truncated
	}
	envelope.version = data[0]
	if !envelopeKindIsValid(data[1]) {
		return {}, 0, .UnknownKind
	}
	envelope.kind = EnvelopeKind(data[1])
	if data[2] != u8(KEMAlgorithm.MLKEM768) {
		return {}, 0, .UnsupportedKEMAlgorithm
	}
	envelope.kemAlgorithm = .MLKEM768
	copy(envelope.ephemeralKey[:], data[3:3 + ENCRYPTION_PUBLIC_KEY_SIZE])
	envelope.wrapCount = int(endian.unchecked_get_u16le(data[35:37]))
	if envelope.wrapCount == 0 || envelope.wrapCount > SEALED_ENVELOPE_MAX_WRAPS {
		return {}, 0, .BadWrapCount
	}
	// How the core names its wraps: version 2 a directory, version 3 the tree's root, which the
	// key commitment follows.
	recipientsEnd :=
		SEALED_ENVELOPE_V2_HEADER_SIZE + envelope.wrapCount * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE
	if envelope.version == SEALED_ENVELOPE_V3_VERSION {
		recipientsEnd = SEALED_ENVELOPE_V3_HEADER_SIZE
	}
	if len(data) < recipientsEnd + E2EE_NONCE_SIZE + 4 {
		return {}, 0, .Truncated
	}
	if envelope.version == SEALED_ENVELOPE_V3_VERSION {
		commitmentStart := recipientsEnd - KEY_COMMITMENT_SIZE
		copy(envelope.wrapRoot[:], data[SEALED_ENVELOPE_V2_HEADER_SIZE:commitmentStart])
		copy(envelope.commitment[:], data[commitmentStart:recipientsEnd])
	} else {
		envelope.directory = data[SEALED_ENVELOPE_V2_HEADER_SIZE:recipientsEnd]
		for index in 0 ..< envelope.wrapCount {
			userID := SealedEnvelope_recipientUserID(envelope, index)
			if userID <= 0 {
				return {}, 0, .BadRecipientUserID
			}
			for other in 0 ..< index {
				if SealedEnvelope_recipientUserID(envelope, other) == userID {
					return {}, 0, .DuplicateRecipient
				}
			}
		}
	}
	copy(envelope.nonce[:], data[recipientsEnd:recipientsEnd + E2EE_NONCE_SIZE])
	ciphertextLength := int(
		endian.unchecked_get_u32le(
			data[recipientsEnd + E2EE_NONCE_SIZE:recipientsEnd + E2EE_NONCE_SIZE + 4],
		),
	)
	if ciphertextLength > SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES {
		return {}, 0, .TooLarge
	}
	if !ciphertextLengthIsValid(ciphertextLength) {
		return {}, 0, .BadCiphertextLength
	}
	ciphertextStart := recipientsEnd + E2EE_NONCE_SIZE + 4
	end := ciphertextStart + ciphertextLength + AUTH_SIGNATURE_SIZE
	if end > SEALED_ENVELOPE_CORE_MAX_BYTES {
		return {}, 0, .TooLarge
	}
	if len(data) < end {
		return {}, 0, .Truncated
	}
	envelope.ciphertext = data[ciphertextStart:ciphertextStart + ciphertextLength]
	envelope.signedBytes = data[:ciphertextStart + ciphertextLength]
	copy(envelope.signature[:], data[ciphertextStart + ciphertextLength:end])
	envelope.core = data[:end]
	return envelope, end, .None
}

// A whole version 1 envelope (design 4.1).
@(private = "file")
decodeSealedEnvelopeV1 :: proc(data: []u8) -> (envelope: SealedEnvelope, err: E2EEError) {
	if len(data) > SEALED_ENVELOPE_V1_MAX_BYTES {
		return {}, .TooLarge
	}
	if len(data) < SEALED_ENVELOPE_HEADER_SIZE {
		return {}, .Truncated
	}
	envelope.version = data[0]
	if envelope.version != SEALED_ENVELOPE_VERSION {
		return {}, .UnsupportedVersion
	}
	if !envelopeKindIsValid(data[1]) {
		return {}, .UnknownKind
	}
	envelope.kind = EnvelopeKind(data[1])
	copy(envelope.ephemeralKey[:], data[2:2 + ENCRYPTION_PUBLIC_KEY_SIZE])
	envelope.wrapCount = int(endian.unchecked_get_u16le(data[34:36]))
	if envelope.wrapCount == 0 || envelope.wrapCount > SEALED_ENVELOPE_MAX_WRAPS {
		return {}, .BadWrapCount
	}
	wrapsEnd := SEALED_ENVELOPE_HEADER_SIZE + envelope.wrapCount * KEY_WRAP_SIZE
	if len(data) < wrapsEnd + E2EE_NONCE_SIZE + 4 {
		return {}, .Truncated
	}
	envelope.wraps = data[SEALED_ENVELOPE_HEADER_SIZE:wrapsEnd]
	for index in 0 ..< envelope.wrapCount {
		userID := envelopeWrapUserID(envelope.wraps, index)
		if userID <= 0 {
			return {}, .BadRecipientUserID
		}
		for other in 0 ..< index {
			if envelopeWrapUserID(envelope.wraps, other) == userID {
				return {}, .DuplicateRecipient
			}
		}
	}
	copy(envelope.nonce[:], data[wrapsEnd:wrapsEnd + E2EE_NONCE_SIZE])
	ciphertextLength := int(
		endian.unchecked_get_u32le(data[wrapsEnd + E2EE_NONCE_SIZE:wrapsEnd + E2EE_NONCE_SIZE + 4]),
	)
	ciphertextStart := wrapsEnd + E2EE_NONCE_SIZE + 4
	end := ciphertextStart + ciphertextLength + AUTH_SIGNATURE_SIZE
	if len(data) < end {
		return {}, .Truncated
	}
	if len(data) > end {
		return {}, .TrailingBytes
	}
	if !ciphertextLengthIsValid(ciphertextLength) {
		return {}, .BadCiphertextLength
	}
	envelope.ciphertext = data[ciphertextStart:ciphertextStart + ciphertextLength]
	envelope.signedBytes = data[:ciphertextStart + ciphertextLength]
	copy(envelope.signature[:], data[ciphertextStart + ciphertextLength:end])
	envelope.core = data
	return envelope, .None
}

// Whether the envelope says who its recipients are. A version 3 core on its own does not: that is
// known from the whole envelope only.
SealedEnvelope_recipientsKnown :: proc(envelope: SealedEnvelope) -> bool {
	return envelope.version != SEALED_ENVELOPE_V3_VERSION || len(envelope.wraps) > 0
}

// The recipient user ID at index (0 ..< wrapCount): a version 1 or 3 wrap's, a version 2 directory
// entry's. Only when SealedEnvelope_recipientsKnown.
SealedEnvelope_recipientUserID :: proc(envelope: SealedEnvelope, index: int) -> int {
	assert(index >= 0 && index < envelope.wrapCount, "envelope recipient index out of range")
	switch envelope.version {
	case SEALED_ENVELOPE_V2_VERSION:
		start := index * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE
		return int(i64(endian.unchecked_get_u64le(envelope.directory[start:start + 8])))
	case SEALED_ENVELOPE_V3_VERSION:
		assert(len(envelope.wraps) > 0, "a version 3 core does not name its recipients")
		return envelopeV3WrapUserID(envelopeV3Wrap(envelope.wraps, index))
	}
	return envelopeWrapUserID(envelope.wraps, index)
}

// The index of userID's (first) wrap (versions 1 and 3) or directory entry (version 2). Not found
// in a version 3 core.
SealedEnvelope_recipientIndex :: proc(envelope: SealedEnvelope, userID: int) -> (int, bool) {
	if !SealedEnvelope_recipientsKnown(envelope) {
		return -1, false
	}
	for index in 0 ..< envelope.wrapCount {
		if SealedEnvelope_recipientUserID(envelope, index) == userID {
			return index, true
		}
	}
	return -1, false
}

SealedEnvelope_hasRecipient :: proc(envelope: SealedEnvelope, userID: int) -> bool {
	_, found := SealedEnvelope_recipientIndex(envelope, userID)
	return found
}

// The version 1 wrap at index (0 ..< wrapCount).
SealedEnvelope_wrap :: proc(envelope: SealedEnvelope, index: int) -> KeyWrap {
	assert(envelope.version == SEALED_ENVELOPE_VERSION, "only version 1 carries its wraps")
	assert(index >= 0 && index < envelope.wrapCount, "envelope wrap index out of range")
	wrap := KeyWrap {
		recipientUserID = envelopeWrapUserID(envelope.wraps, index),
	}
	start := index * KEY_WRAP_SIZE + 8
	copy(wrap.wrappedKey[:], envelope.wraps[start:start + KEY_WRAP_WRAPPED_KEY_SIZE])
	return wrap
}

// userID's version 1 wrap. False for the later versions (their wraps travel apart).
SealedEnvelope_findWrap :: proc(envelope: SealedEnvelope, userID: int) -> (KeyWrap, bool) {
	if envelope.version != SEALED_ENVELOPE_VERSION {
		return {}, false
	}
	for index in 0 ..< envelope.wrapCount {
		if envelopeWrapUserID(envelope.wraps, index) == userID {
			return SealedEnvelope_wrap(envelope, index), true
		}
	}
	return {}, false
}

// Checks a decoded envelope's signature against the sender's pinned identity key and the AAD,
// under its version's domain (since version 2 it covers the core). The server can call this
// too: it knows every AAD field.
verifySealedEnvelopeSignature :: proc(
	envelope: SealedEnvelope,
	aad: []u8,
	signer: VerifyingKey,
) -> E2EEError {
	if len(aad) > E2EE_AAD_MAX_BYTES {
		return .AADTooLarge
	}
	domain := ENVELOPE_SIGNATURE_DOMAIN
	switch envelope.version {
	case SEALED_ENVELOPE_V2_VERSION:
		domain = ENVELOPE_V2_SIGNATURE_DOMAIN
	case SEALED_ENVELOPE_V3_VERSION:
		domain = ENVELOPE_V3_SIGNATURE_DOMAIN
	}
	return verifyWithDomain(
		signer,
		domain,
		aad,
		envelope.signedBytes,
		envelope.signature,
	)
}

// Decodes what a recipient was given: a version 1 envelope (own is ignored), a version 2 or 3
// core with the recipient's wrap in own (room and voice keys), or a whole version 2 or 3
// envelope with own empty (direct messages). Of a whole version 2 envelope recipientUserID's wrap
// is cut out into ownWrap, which stays empty when there is none; a whole version 3 envelope has
// its wraps in envelope.wraps. Nothing here is verified yet, the wraps against the root neither.
@(private = "file")
decodeEnvelopeForRecipient :: proc(
	data: []u8,
	own: EnvelopeRecipientWrap,
	recipientUserID: int,
) -> (
	envelope: SealedEnvelope,
	ownWrap: EnvelopeRecipientWrap,
	err: E2EEError,
) {
	if len(data) > SEALED_ENVELOPE_MAX_BYTES {
		return {}, {}, .TooLarge
	}
	coreLength: int
	envelope, coreLength = decodeEnvelopePrefix(data) or_return
	if envelope.version == SEALED_ENVELOPE_VERSION {
		return envelope, {}, .None
	}
	if coreLength == len(data) {
		return envelope, own, .None
	}
	if len(own.wrap) != 0 {
		return {}, {}, .TrailingBytes
	}
	wraps := data[coreLength:]
	wrapSize := ENVELOPE_V2_WRAP_SIZE
	if envelope.version == SEALED_ENVELOPE_V3_VERSION {
		wrapSize = ENVELOPE_V3_WRAP_SIZE
	}
	wantedLength := envelope.wrapCount * wrapSize
	if len(wraps) < wantedLength {
		return {}, {}, .Truncated
	}
	if len(wraps) > wantedLength {
		return {}, {}, .TrailingBytes
	}
	if envelope.version == SEALED_ENVELOPE_V3_VERSION {
		envelope.wraps = wraps
		return envelope, {}, .None
	}
	if index, found := SealedEnvelope_recipientIndex(envelope, recipientUserID); found {
		ownWrap.wrap = envelopeV2Wrap(wraps, index)
	}
	return envelope, ownWrap, .None
}

// Opens an envelope of any version for recipientUserID. Order: structure, then the
// signature against the pinned senderIdentityPublicKey, then the kind, then this recipient's
// wrap, the body and the padding. data is a whole version 1 envelope, a whole version 2 or 3
// envelope, or a version 2 or 3 core with the recipient's own wrap in own (post-quantum design
// 5.3, forward secrecy design 7.1); ownKEMKey, the caller's ML-KEM-768 decapsulation key, is
// needed from version 2 on (MissingKEMKey without it). A version 3 wrap names the key it was
// made for: UnknownWrapKey when the caller holds no such key. olderKeys are the keys that this
// device had before and keeps for opening only (OpeningKey). The plaintext is written into dst
// (which needs len(ciphertext) - 16 bytes; SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES always suffices)
// and returned as a slice of it. On failure dst holds no plaintext.
openEnvelope :: proc(
	data: []u8,
	expectedKind: EnvelopeKind,
	aad: []u8,
	signer: VerifyingKey,
	recipientUserID: int,
	recipientKeyPair: EncryptionKeyPair,
	dst: []u8,
	own: EnvelopeRecipientWrap = {},
	ownKEMKey: ^mlkem.Decapsulation_Key = nil,
	olderKeys: []OpeningKey = nil,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	if len(aad) > E2EE_AAD_MAX_BYTES {
		return nil, .AADTooLarge
	}
	envelope, ownWrap := decodeEnvelopeForRecipient(data, own, recipientUserID) or_return
	verifySealedEnvelopeSignature(envelope, aad, signer) or_return
	if envelope.kind != expectedKind {
		return nil, .WrongKind
	}
	return openVerifiedEnvelope(
		envelope,
		aad,
		recipientUserID,
		recipientKeyPair,
		ownWrap,
		ownKEMKey,
		dst,
		olderKeys = olderKeys,
	)
}

// A key that this device had before its current one and keeps for reading what was sealed to it
// (#86, docs/plan/2026-12-24-multi-device.md, section 10.5): nothing is sealed to it, and nobody
// is told of it. keyPair and kemKey are secret.
OpeningKey :: struct {
	id:        EncryptionKeyID,
	kemDigest: KEMPublicKeyDigest,
	keyPair:   EncryptionKeyPair,
	kemKey:    ^mlkem.Decapsulation_Key,
}

makeOpeningKey :: proc(
	keyPair: EncryptionKeyPair,
	kemKey: ^mlkem.Decapsulation_Key,
) -> OpeningKey {
	digest := ownKEMPublicKeyDigest(kemKey)
	return OpeningKey {
		id = encryptionKeyID(keyPair.publicKey, digest),
		kemDigest = digest,
		keyPair = keyPair,
		kemKey = kemKey,
	}
}

OpeningKey_wipe :: proc(key: ^OpeningKey) {
	EncryptionKeyPair_wipe(&key.keyPair)
	key^ = {}
}

// The caller's version 3 wrap, checked against the root the signature covers: found among the
// wraps of a whole envelope, or handed over with its position and path. The key ID in it must be
// ownKeyID or that of one of olderKeys, which key then says (-1 for the current one): another one
// names a key the caller does not hold, and no key is tried on it.
@(private = "file")
envelopeV3OwnWrap :: proc(
	envelope: SealedEnvelope,
	own: EnvelopeRecipientWrap,
	recipientUserID: int,
	ownKeyID: EncryptionKeyID,
	olderKeys: []OpeningKey,
) -> (
	wrap: []u8,
	key: int,
	err: E2EEError,
) {
	if len(envelope.wraps) > 0 {
		checkEnvelopeV3Wraps(envelope) or_return
		err = .NoWrapForRecipient
		for index in 0 ..< envelope.wrapCount {
			candidate := envelopeV3Wrap(envelope.wraps, index)
			if envelopeV3WrapUserID(candidate) != recipientUserID {
				continue
			}
			held: bool
			if key, held = heldKeyIndex(envelopeV3WrapKeyID(candidate), ownKeyID, olderKeys);
			   held {
				return candidate, key, .None
			}
			err = .UnknownWrapKey
		}
		return nil, 0, err
	}
	if len(own.wrap) == 0 {
		return nil, 0, .NoWrapForRecipient
	}
	if len(own.wrap) != ENVELOPE_V3_WRAP_SIZE {
		return nil, 0, .BadWrapSize
	}
	root, rootOK := envelopeTreePathRoot(
		envelopeTreeLeafHash(own.wrap),
		own.position,
		envelope.wrapCount,
		own.path,
	)
	if !rootOK || root != envelope.wrapRoot {
		return nil, 0, .BadWrapRoot
	}
	if envelopeV3WrapUserID(own.wrap) != recipientUserID {
		return nil, 0, .WrongWrapRecipient
	}
	held: bool
	if key, held = heldKeyIndex(envelopeV3WrapKeyID(own.wrap), ownKeyID, olderKeys); !held {
		return nil, 0, .UnknownWrapKey
	}
	return own.wrap, key, .None
}

// Which of the caller's keys id names: -1 for the current one, else its place in olderKeys.
@(private = "file")
heldKeyIndex :: proc(
	id: EncryptionKeyID,
	ownKeyID: EncryptionKeyID,
	olderKeys: []OpeningKey,
) -> (
	index: int,
	held: bool,
) {
	if id == ownKeyID {
		return -1, true
	}
	for &older, position in olderKeys {
		if older.id == id {
			return position, true
		}
	}
	return 0, false
}

// The second half of openEnvelope, for an envelope whose signature and kind were checked.
// ownWrap is the recipient's version 2 or 3 wrap (empty for version 1 and for a whole version 3
// envelope). disclosedKey, when set, receives the envelope's message key once the envelope
// opened (protocol 48, a message report); the caller wipes it.
@(private = "file")
openVerifiedEnvelope :: proc(
	envelope: SealedEnvelope,
	aad: []u8,
	recipientUserID: int,
	recipientKeyPair: EncryptionKeyPair,
	ownWrap: EnvelopeRecipientWrap,
	ownKEMKey: ^mlkem.Decapsulation_Key,
	dst: []u8,
	disclosedKey: ^MessageKey = nil,
	olderKeys: []OpeningKey = nil,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	messageKey: MessageKey
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	switch envelope.version {
	case SEALED_ENVELOPE_V2_VERSION:
		index, found := SealedEnvelope_recipientIndex(envelope, recipientUserID)
		if !found {
			return nil, .NoWrapForRecipient
		}
		if len(ownWrap.wrap) != ENVELOPE_V2_WRAP_SIZE {
			return nil, .BadWrapSize
		}
		offset := index * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE
		entry := envelope.directory[offset:][:ENVELOPE_V2_DIRECTORY_ENTRY_SIZE]
		digest := envelopeV2WrapDigest(ownWrap.wrap)
		if crypto.compare_constant_time(digest[:], entry[8:]) != 1 {
			return nil, .BadWrapDigest
		}
		if envelopeV2WrapUserID(ownWrap.wrap) != recipientUserID {
			return nil, .WrongWrapRecipient
		}
		if !decapsulationKeyIsUsable(ownKEMKey) {
			return nil, .MissingKEMKey
		}
		// The wrap does not say which key it is for.
		sealed := ownWrap.wrap[8:]
		err = unwrapEnvelopeKeyV2(
			envelope,
			sealed,
			aad,
			recipientKeyPair,
			ownKEMKey,
			ownKEMPublicKeyDigest(ownKEMKey),
			&messageKey,
		)
		for &older in olderKeys {
			if err != .BadWrap {
				break
			}
			err = unwrapEnvelopeKeyV2(
				envelope,
				sealed,
				aad,
				older.keyPair,
				older.kemKey,
				older.kemDigest,
				&messageKey,
			)
		}
		if err != .None {
			return nil, err
		}
	case SEALED_ENVELOPE_V3_VERSION:
		if !decapsulationKeyIsUsable(ownKEMKey) {
			return nil, .MissingKEMKey
		}
		ownKEMDigest := ownKEMPublicKeyDigest(ownKEMKey)
		wrap, older := envelopeV3OwnWrap(
			envelope,
			ownWrap,
			recipientUserID,
			encryptionKeyID(recipientKeyPair.publicKey, ownKEMDigest),
			olderKeys,
		) or_return
		unwrapEnvelopeKeyV2(
			envelope,
			wrap[ENVELOPE_V3_WRAP_HEADER_SIZE:],
			aad,
			older < 0 ? recipientKeyPair : olderKeys[older].keyPair,
			older < 0 ? ownKEMKey : olderKeys[older].kemKey,
			older < 0 ? ownKEMDigest : olderKeys[older].kemDigest,
			&messageKey,
		) or_return
	case:
		wrap, found := SealedEnvelope_findWrap(envelope, recipientUserID)
		if !found {
			return nil, .NoWrapForRecipient
		}
		err = unwrapEnvelopeKey(envelope, wrap, aad, recipientKeyPair, &messageKey)
		for &older in olderKeys {
			if err != .BadWrap {
				break
			}
			err = unwrapEnvelopeKey(envelope, wrap, aad, older.keyPair, &messageKey)
		}
		if err != .None {
			return nil, err
		}
	}
	plaintext = openEnvelopeBody(envelope, aad, &messageKey, dst) or_return
	if disclosedKey != nil {
		disclosedKey^ = messageKey
	}
	return plaintext, .None
}

// Opens the body of an envelope whose signature was checked, with its message key: a recipient's
// own (openVerifiedEnvelope) or a disclosed one (openDirectMessageEvidence). Every version but
// the first two commits to the key.
@(private = "file")
openEnvelopeBody :: proc(
	envelope: SealedEnvelope,
	aad: []u8,
	messageKey: ^MessageKey,
	dst: []u8,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	commitment: Maybe(KeyCommitment)
	if envelope.version != SEALED_ENVELOPE_VERSION &&
	   envelope.version != SEALED_ENVELOPE_V2_VERSION {
		commitment = envelope.commitment
	}
	return openMessageBody(messageKey, commitment, envelope.nonce, aad, envelope.ciphertext, dst)
}

// Opens the body of an envelope or a room message and strips the padding. The only procedure that
// opens one, so that no caller can leave out the first step: messageKey must be the key that the
// signed bytes commit to. commitment is nil only for formats without one (envelope versions 1 and
// 2, room message version 1). dst needs len(ciphertext) - 16 bytes and holds no plaintext after a
// failure.
@(private = "file")
openMessageBody :: proc(
	messageKey: ^MessageKey,
	commitment: Maybe(KeyCommitment),
	nonce: E2EENonce,
	aad: []u8,
	ciphertext: []u8,
	dst: []u8,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	if committed, hasCommitment := commitment.?; hasCommitment {
		if !messageKeyIsCommitted(messageKey^, committed) {
			return nil, .BadKeyCommitment
		}
	}
	paddedSize := len(ciphertext) - E2EE_TAG_SIZE
	if paddedSize <= 0 {
		return nil, .BadCiphertextLength
	}
	if len(dst) < paddedSize {
		return nil, .BufferTooSmall
	}
	body := dst[:paddedSize]
	if !e2eeOpen(
		messageKey[:],
		nonce,
		aad,
		ciphertext[:paddedSize],
		ciphertext[paddedSize:],
		body,
	) {
		return nil, .BadCiphertext
	}
	unpadded, padErr := unpadPlaintext(body)
	if padErr != .None {
		crypto.zero_explicit(raw_data(body), len(body))
		return nil, padErr
	}
	return unpadded, .None
}

// ---------------------------------------------------------------------------------------------
// Encrypted direct messages (design 4.4, 4.5).

// One file of a sealed message (protocol 27): what the "attachments" entries carry. size is
// the file's size before padding; sha256 is the stored blob's. width and height (protocol 52) are
// a picture's size as shown, or 0 and 0, as in AttachmentRef. key is wiped by
// SealedDirectMessagePlaintext_deinit.
SealedAttachment :: struct {
	blobId:    AttachmentBlobID,
	key:       AttachmentFileKey,
	sha256:    AttachmentSHA256,
	size:      u64,
	name:      string,
	mediaType: string,
	width:     u16,
	height:    u16,
}

// The opened plaintext of a sealed direct or room message. content and the attachments' names
// and media types are owned (allocator); attachments is nil for a message without them.
// Protocol 30 (#76 M2): replaces is the edited message's clientMessageId when the plaintext is
// an edit's (hasReplaces), which then has no attachments.
SealedDirectMessagePlaintext :: struct {
	content:     string,
	attachments: [dynamic]SealedAttachment,
	replaces:    ClientMessageID,
	hasReplaces: bool,
}

SealedDirectMessagePlaintext_deinit :: proc(
	plaintext: ^SealedDirectMessagePlaintext,
	allocator := context.allocator,
) {
	wipeAndDeleteString(&plaintext.content, allocator)
	for &attachment in plaintext.attachments {
		crypto.zero_explicit(&attachment.key, size_of(attachment.key))
		wipeAndDeleteString(&attachment.name, allocator)
		wipeAndDeleteString(&attachment.mediaType, allocator)
	}
	delete(plaintext.attachments)
	plaintext.attachments = nil
	plaintext.replaces = {}
	plaintext.hasReplaces = false
}

// The canonical CBOR of one "attachments" entry at its largest: the map head (1), "blobId"
// (7 + 17), "key" (4 + 34), "sha256" (7 + 34), "size" (5 + 9), "name" (5 + 2 + 255), "type"
// (5 + 2 + 100), "width" (6 + 3) and "height" (7 + 3).
SEALED_ATTACHMENT_ENTRY_MAX_SIZE :: 1 + 24 + 38 + 41 + 14 + (7 + ATTACHMENT_NAME_MAX_BYTES) +
	(7 + ATTACHMENT_MEDIA_TYPE_MAX_BYTES) + 9 + 10

// The canonical CBOR of a sealed message plaintext at its largest: the map head (1),
// "content" (1 + 7) with its text head (3) and CHAT_MESSAGE_MAX_BYTES of content, and (protocol
// 27) "attachments" (1 + 11), the array head (1) and ATTACHMENTS_PER_MESSAGE_MAX entries. A
// sealed message of this size still fits SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES (about 6.4 KB).
DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE :: 1 + 8 + 3 + CHAT_MESSAGE_MAX_BYTES + 12 + 1 +
	ATTACHMENTS_PER_MESSAGE_MAX * SEALED_ATTACHMENT_ENTRY_MAX_SIZE

// Writes CBOR {"content": content} into dst. content must be 1..CHAT_MESSAGE_MAX_BYTES bytes of
// valid UTF-8.
encodeSealedDirectMessagePlaintext :: proc(content: string, dst: []u8) -> (n: int, ok: bool) {
	return encodeSealedMessagePlaintext(content, nil, dst)
}

// Writes the canonical CBOR of a sealed message plaintext (see the top of this file) into dst:
// {"content": content}, plus "attachments" when there are any. content is valid UTF-8 of 1..
// CHAT_MESSAGE_MAX_BYTES bytes, or empty with attachments; at most ATTACHMENTS_PER_MESSAGE_MAX
// attachments with set, distinct blob IDs, valid names and valid media types.
//
// Protocol 30 (#76 M2): replaces, when set, makes it an edit's plaintext {"content": content,
// "replaces": replaces}: no attachments, and content 0..CHAT_MESSAGE_MAX_BYTES bytes (whether
// it may be empty depends on the edited message, which the caller checks).
encodeSealedMessagePlaintext :: proc(
	content: string,
	attachments: []SealedAttachment,
	dst: []u8,
	replaces: Maybe(ClientMessageID) = nil,
) -> (
	n: int,
	ok: bool,
) {
	replacesID, isEdit := replaces.?
	if !sealedMessageFieldsAreValid(content, attachments, isEdit, replacesID) {
		return 0, false
	}
	total := 1 + 8 + cborHeadSize(u64(len(content))) + len(content)
	if isEdit {
		total += 1 + len("replaces") + 1 + CLIENT_MESSAGE_ID_SIZE
	}
	if len(attachments) > 0 {
		total += 12 + 1
		for attachment in attachments {
			total += sealedAttachmentEntrySize(attachment)
		}
	}
	if len(dst) < total {
		return 0, false
	}
	writer := e2eeWriter(dst[:total])
	e2eeWriteU8(&writer, len(attachments) > 0 || isEdit ? 0xA2 : 0xA1)
	cborWriteText(&writer, "content")
	cborWriteText(&writer, content)
	if isEdit {
		cborWriteText(&writer, "replaces")
		cborWriteHead(&writer, 2, CLIENT_MESSAGE_ID_SIZE)
		e2eeWriteBytes(&writer, replacesID[:])
	}
	if len(attachments) > 0 {
		cborWriteText(&writer, "attachments")
		cborWriteHead(&writer, 4, u64(len(attachments)))
		for attachment in attachments {
			attachment := attachment
			hasSize := attachment.width != 0
			e2eeWriteU8(&writer, hasSize ? 0xA8 : 0xA6)
			cborWriteText(&writer, "blobId")
			cborWriteHead(&writer, 2, ATTACHMENT_BLOB_ID_SIZE)
			e2eeWriteBytes(&writer, attachment.blobId[:])
			cborWriteText(&writer, "key")
			cborWriteHead(&writer, 2, ATTACHMENT_FILE_KEY_SIZE)
			e2eeWriteBytes(&writer, attachment.key[:])
			cborWriteText(&writer, "sha256")
			cborWriteHead(&writer, 2, ATTACHMENT_SHA256_SIZE)
			e2eeWriteBytes(&writer, attachment.sha256[:])
			cborWriteText(&writer, "size")
			cborWriteHead(&writer, 0, attachment.size)
			cborWriteText(&writer, "name")
			cborWriteText(&writer, attachment.name)
			cborWriteText(&writer, "type")
			cborWriteText(&writer, attachment.mediaType)
			if hasSize {
				cborWriteText(&writer, "width")
				cborWriteHead(&writer, 0, u64(attachment.width))
				cborWriteText(&writer, "height")
				cborWriteHead(&writer, 0, u64(attachment.height))
			}
		}
	}
	return total, writer.offset == total
}

// Decodes an opened direct message plaintext with a strict CBOR reader: one definite-length map
// with unique text keys and no trailing bytes. Unknown keys are skipped, so later fields can be
// added. The content is copied with allocator; free it with
// SealedDirectMessagePlaintext_deinit. (core:encoding/cbor is not used here: it accepts trailing
// bytes and leaks the first value of a repeated key, which a peer could repeat at will.)
//
// Protocol 27: an "attachments" array is decoded too (see the top of this file); the content
// may then be empty. Anything malformed in it refuses the whole plaintext.
//
// Protocol 30 (#76 M2): a "replaces" byte string of CLIENT_MESSAGE_ID_SIZE bytes makes it an
// edit's plaintext (hasReplaces); its content may be empty and it may not have "attachments".
decodeSealedDirectMessagePlaintext :: proc(
	data: []u8,
	allocator := context.allocator,
) -> (
	plaintext: SealedDirectMessagePlaintext,
	err: E2EEError,
) {
	fields, ok := cborFindMessageFields(data)
	defer crypto.zero_explicit(&fields.attachments, size_of(fields.attachments))
	attachments := fields.attachments[:fields.attachmentCount]
	if !ok ||
	   !sealedMessageFieldsAreValid(
		   string(fields.content),
		   attachments,
		   fields.hasReplaces,
		   fields.replaces,
	   ) {
		return {}, .BadPlaintext
	}
	plaintext.replaces = fields.replaces
	plaintext.hasReplaces = fields.hasReplaces
	cloned, cloneErr := make([]u8, len(fields.content), allocator)
	if cloneErr != nil {
		return {}, .BadPlaintext
	}
	copy(cloned, fields.content)
	plaintext.content = string(cloned)
	if len(attachments) > 0 {
		plaintext.attachments = make([dynamic]SealedAttachment, 0, len(attachments), allocator)
		for attachment in attachments {
			copied := attachment
			copied.name = strings.clone(attachment.name, allocator)
			copied.mediaType = strings.clone(attachment.mediaType, allocator)
			append(&plaintext.attachments, copied)
		}
	}
	return plaintext, .None
}

// The checks both the encoder and the decoder apply (D15, D16). An edit's plaintext (#76 M2,
// isEdit) names a set original, has no attachments, and may have empty content.
@(private = "file")
sealedMessageFieldsAreValid :: proc(
	content: string,
	attachments: []SealedAttachment,
	isEdit := false,
	replaces: ClientMessageID = {},
) -> bool {
	if isEdit {
		if len(attachments) > 0 ||
		   replaces == {} ||
		   !messageEditContentLengthIsValid(len(content)) ||
		   !utf8.valid_string(content) {
			return false
		}
		return true
	}
	if !messageContentLengthIsValid(len(content), len(attachments)) ||
	   !utf8.valid_string(content) {
		return false
	}
	for attachment, index in attachments {
		if !attachmentBlobIDIsSet(attachment.blobId) ||
		   !attachmentNameIsValid(attachment.name) ||
		   !attachmentMediaTypeIsValid(attachment.mediaType) ||
		   !attachmentPictureSizeIsValid(attachment.width, attachment.height) {
			return false
		}
		for earlier in attachments[:index] {
			if earlier.blobId == attachment.blobId {
				return false
			}
		}
	}
	return true
}

// The canonical size of one "attachments" entry: the map head, six keys or (with a picture's
// size) eight, and their values.
@(private = "file")
sealedAttachmentEntrySize :: proc(attachment: SealedAttachment) -> int {
	size := 1
	size += 1 + len("blobId") + 1 + ATTACHMENT_BLOB_ID_SIZE
	size += 1 + len("key") + 2 + ATTACHMENT_FILE_KEY_SIZE
	size += 1 + len("sha256") + 2 + ATTACHMENT_SHA256_SIZE
	size += 1 + len("size") + cborHeadSize(attachment.size)
	size += 1 + len("name") + cborHeadSize(u64(len(attachment.name))) + len(attachment.name)
	size += 1 + len("type") + cborHeadSize(u64(len(attachment.mediaType)))
	size += len(attachment.mediaType)
	if attachment.width != 0 {
		size += 1 + len("width") + cborHeadSize(u64(attachment.width))
		size += 1 + len("height") + cborHeadSize(u64(attachment.height))
	}
	return size
}

// The size of a CBOR head whose argument is value, in its shortest form.
@(private = "file")
cborHeadSize :: proc(value: u64) -> int {
	switch {
	case value < 24:
		return 1
	case value < 0x100:
		return 2
	case value < 0x10000:
		return 3
	case value < 0x1_0000_0000:
		return 5
	}
	return 9
}

// Writes a CBOR head of the major type with value as its argument, in its shortest form.
@(private = "file")
cborWriteHead :: proc(writer: ^E2EEWriter, major: u8, value: u64) {
	head := major << 5
	switch cborHeadSize(value) {
	case 1:
		e2eeWriteU8(writer, head | u8(value))
	case 2:
		e2eeWriteU8(writer, head | 24)
		e2eeWriteU8(writer, u8(value))
	case 3:
		e2eeWriteU8(writer, head | 25)
		endian.unchecked_put_u16be(writer.buffer[writer.offset:], u16(value))
		writer.offset += 2
	case 5:
		e2eeWriteU8(writer, head | 26)
		endian.unchecked_put_u32be(writer.buffer[writer.offset:], u32(value))
		writer.offset += 4
	case:
		e2eeWriteU8(writer, head | 27)
		endian.unchecked_put_u64be(writer.buffer[writer.offset:], value)
		writer.offset += 8
	}
}

@(private = "file")
cborWriteText :: proc(writer: ^E2EEWriter, text: string) {
	cborWriteHead(writer, 3, u64(len(text)))
	e2eeWriteString(writer, text)
}

// Most keys a plaintext map may have, and how deep a skipped value may nest.
@(private = "file")
CBOR_PLAINTEXT_MAX_KEYS :: 16
@(private = "file")
CBOR_SKIP_MAX_DEPTH :: 8

@(private = "file")
CborCursor :: struct {
	data:   []u8,
	offset: int,
}

@(private = "file")
cborRemaining :: proc(cursor: ^CborCursor) -> int {
	return len(cursor.data) - cursor.offset
}

// Reads one item head. Refuses indefinite lengths (31) and the reserved values 28..30.
@(private = "file")
cborReadHead :: proc(cursor: ^CborCursor) -> (major: u8, argument: u64, ok: bool) {
	if cborRemaining(cursor) < 1 {
		return 0, 0, false
	}
	initial := cursor.data[cursor.offset]
	cursor.offset += 1
	major = initial >> 5
	info := initial & 0x1F
	size := 0
	switch info {
	case 0 ..= 23:
		return major, u64(info), true
	case 24:
		size = 1
	case 25:
		size = 2
	case 26:
		size = 4
	case 27:
		size = 8
	case:
		return 0, 0, false
	}
	if cborRemaining(cursor) < size {
		return 0, 0, false
	}
	for byteValue in cursor.data[cursor.offset:cursor.offset + size] {
		argument = argument << 8 | u64(byteValue)
	}
	cursor.offset += size
	return major, argument, true
}

// Reads a text or byte string of the given major type and returns its bytes (borrowed).
@(private = "file")
cborReadString :: proc(cursor: ^CborCursor, expectedMajor: u8) -> ([]u8, bool) {
	major, length, ok := cborReadHead(cursor)
	if !ok || major != expectedMajor || length > u64(cborRemaining(cursor)) {
		return nil, false
	}
	bytes := cursor.data[cursor.offset:cursor.offset + int(length)]
	cursor.offset += int(length)
	return bytes, true
}

@(private = "file")
cborSkipValue :: proc(cursor: ^CborCursor, depth: int) -> bool {
	if depth > CBOR_SKIP_MAX_DEPTH {
		return false
	}
	start := cursor.offset
	major, argument, ok := cborReadHead(cursor)
	if !ok {
		return false
	}
	switch major {
	case 0, 1, 7:
		// Integers, simple values and floats: the head is the whole item.
		return true
	case 2, 3:
		cursor.offset = start
		_, stringOK := cborReadString(cursor, major)
		return stringOK
	case 4, 5:
		// Every item takes at least one byte, which bounds the count by what is left.
		items := argument
		if major == 5 {
			if items > u64(cborRemaining(cursor)) {
				return false
			}
			items *= 2
		}
		if items > u64(cborRemaining(cursor)) {
			return false
		}
		for _ in 0 ..< items {
			if !cborSkipValue(cursor, depth + 1) {
				return false
			}
		}
		return true
	case 6:
		return cborSkipValue(cursor, depth + 1)
	}
	return false
}

// What a sealed message plaintext map holds: its "content" text, its "attachments" and (#76
// M2) the "replaces" of an edit, all borrowing data.
@(private = "file")
CborMessageFields :: struct {
	content:         []u8,
	attachments:     [ATTACHMENTS_PER_MESSAGE_MAX]SealedAttachment,
	attachmentCount: int,
	replaces:        ClientMessageID,
	hasReplaces:     bool,
}

// The "content" text (required) and the "attachments" array (optional, 1..
// ATTACHMENTS_PER_MESSAGE_MAX entries) of a CBOR map that is exactly data, or false. Only the
// structure is checked here; sealedMessageFieldsAreValid checks the values.
@(private = "file")
cborFindMessageFields :: proc(data: []u8) -> (fields: CborMessageFields, ok: bool) {
	cursor := CborCursor {
		data = data,
	}
	major, count, headOK := cborReadHead(&cursor)
	if !headOK || major != 5 || count > CBOR_PLAINTEXT_MAX_KEYS {
		return {}, false
	}
	keys: [CBOR_PLAINTEXT_MAX_KEYS]string
	found := false
	for index in 0 ..< int(count) {
		key, keyOK := cborReadString(&cursor, 3)
		if !keyOK {
			return {}, false
		}
		keys[index] = string(key)
		for earlier in keys[:index] {
			if earlier == keys[index] {
				return {}, false
			}
		}
		switch keys[index] {
		case "content":
			fields.content, found = cborReadString(&cursor, 3)
			if !found {
				return {}, false
			}
		case "attachments":
			arrayMajor, entries, arrayOK := cborReadHead(&cursor)
			if !arrayOK ||
			   arrayMajor != 4 ||
			   entries == 0 ||
			   entries > ATTACHMENTS_PER_MESSAGE_MAX {
				return {}, false
			}
			for entry in 0 ..< int(entries) {
				if !cborReadSealedAttachment(&cursor, &fields.attachments[entry]) {
					return {}, false
				}
			}
			fields.attachmentCount = int(entries)
		case "replaces":
			bytes, bytesOK := cborReadString(&cursor, 2)
			if !bytesOK || len(bytes) != CLIENT_MESSAGE_ID_SIZE {
				return {}, false
			}
			copy(fields.replaces[:], bytes)
			fields.hasReplaces = true
		case:
			if !cborSkipValue(&cursor, 1) {
				return {}, false
			}
		}
	}
	if !found || cursor.offset != len(data) {
		return {}, false
	}
	return fields, true
}

@(private = "file")
SealedAttachmentField :: enum {
	BlobID,
	Key,
	SHA256,
	Size,
	Name,
	Type,
}

// One "attachments" entry: a map with unique text keys holding exactly one each of blobId,
// key, sha256 (byte strings of their sizes), size (an unsigned integer), name and type (text), and
// at most one each of width and height (unsigned integers); unknown keys are skipped. A picture's
// size that is not valid is left out, since the file itself is all right. The strings borrow the
// cursor's data.
@(private = "file")
cborReadSealedAttachment :: proc(cursor: ^CborCursor, attachment: ^SealedAttachment) -> bool {
	major, count, headOK := cborReadHead(cursor)
	if !headOK || major != 5 || count > CBOR_PLAINTEXT_MAX_KEYS {
		return false
	}
	keys: [CBOR_PLAINTEXT_MAX_KEYS]string
	seen: bit_set[SealedAttachmentField]
	width, height: u64
	for index in 0 ..< int(count) {
		key, keyOK := cborReadString(cursor, 3)
		if !keyOK {
			return false
		}
		keys[index] = string(key)
		for earlier in keys[:index] {
			if earlier == keys[index] {
				return false
			}
		}
		switch keys[index] {
		case "blobId":
			bytes, bytesOK := cborReadString(cursor, 2)
			if !bytesOK || len(bytes) != ATTACHMENT_BLOB_ID_SIZE {
				return false
			}
			copy(attachment.blobId[:], bytes)
			seen += {.BlobID}
		case "key":
			bytes, bytesOK := cborReadString(cursor, 2)
			if !bytesOK || len(bytes) != ATTACHMENT_FILE_KEY_SIZE {
				return false
			}
			copy(attachment.key[:], bytes)
			seen += {.Key}
		case "sha256":
			bytes, bytesOK := cborReadString(cursor, 2)
			if !bytesOK || len(bytes) != ATTACHMENT_SHA256_SIZE {
				return false
			}
			copy(attachment.sha256[:], bytes)
			seen += {.SHA256}
		case "size":
			sizeMajor, size, sizeOK := cborReadHead(cursor)
			if !sizeOK || sizeMajor != 0 {
				return false
			}
			attachment.size = size
			seen += {.Size}
		case "name":
			text, textOK := cborReadString(cursor, 3)
			if !textOK {
				return false
			}
			attachment.name = string(text)
			seen += {.Name}
		case "type":
			text, textOK := cborReadString(cursor, 3)
			if !textOK {
				return false
			}
			attachment.mediaType = string(text)
			seen += {.Type}
		case "width", "height":
			sideMajor, side, sideOK := cborReadHead(cursor)
			if !sideOK || sideMajor != 0 {
				return false
			}
			if keys[index] == "width" {
				width = side
			} else {
				height = side
			}
		case:
			if !cborSkipValue(cursor, 2) {
				return false
			}
		}
	}
	if attachmentPictureSizeIsValid(width, height) {
		attachment.width = u16(width)
		attachment.height = u16(height)
	}
	return seen == {.BlobID, .Key, .SHA256, .Size, .Name, .Type}
}

// Seals content as a version 3 DirectMessage envelope (protocol 49) for recipients: every device of
// both sides (protocol 54), so the sender's own devices can read it too, each with its X25519 key
// and its parsed ML-KEM-768 key. signingKey must be aadFields.senderIdentityPublicKey's own or a
// device's of that account.
// attachments (protocol 27) go inside the seal; with them the content may be empty. replaces
// (protocol 30, #76 M2) seals an edit of the message with that clientMessageId instead
// (aadFields.clientMessageID is the edit's own), without attachments. dst needs
// SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES.
sealDirectMessage :: proc(
	aadFields: DirectMessageAADFields,
	content: string,
	recipients: []EnvelopeRecipient,
	signingKey: SigningKey,
	dst: []u8,
	attachments: []SealedAttachment = nil,
	replaces: Maybe(ClientMessageID) = nil,
) -> (
	n: int,
	err: E2EEError,
) {
	account, ok := SigningKey_account(signingKey)
	if !ok || account != aadFields.senderIdentityPublicKey {
		return 0, .BadSigningKey
	}
	checkDirectMessageRecipients(recipients, aadFields) or_return
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	defer crypto.zero_explicit(&plaintext, size_of(plaintext))
	plaintextLength, encodeOK := encodeSealedMessagePlaintext(
		content,
		attachments,
		plaintext[:],
		replaces,
	)
	if !encodeOK {
		return 0, .BadPlaintext
	}
	aad := makeDirectMessageAAD(aadFields)
	return sealEnvelopeV3(
		.DirectMessage,
		aad[:],
		plaintext[:plaintextLength],
		recipients,
		signingKey,
		dst,
	)
}

// Both sides have to get a wrap, and nobody else: without one of its own account the sender could
// not read what it wrote.
@(private = "file")
checkDirectMessageRecipients :: proc(
	recipients: []EnvelopeRecipient,
	aadFields: DirectMessageAADFields,
) -> E2EEError {
	hasSender, hasRecipient := false, false
	for recipient in recipients {
		switch recipient.userID {
		case aadFields.senderUserID:
			hasSender = true
		case aadFields.recipientUserID:
			hasRecipient = true
		case:
			return .WrongRecipients
		}
	}
	return hasSender && hasRecipient ? .None : .WrongRecipients
}

// Whose signature a direct message has to have: signer's, which has to be the sender's account's
// (protocol 54), or without one the account key's own, as before.
@(private = "file")
directMessageSigner :: proc(
	aadFields: DirectMessageAADFields,
	signer: Maybe(VerifyingKey),
) -> (
	signedBy: VerifyingKey,
	err: E2EEError,
) {
	signedBy = signer.? or_else VerifyingKey(aadFields.senderIdentityPublicKey)
	if VerifyingKey_account(signedBy) != aadFields.senderIdentityPublicKey {
		return {}, .BadSenderKey
	}
	return signedBy, .None
}

// The server's check of a ClientSealedDirectMessage (design 4.5): size, version, kind, wraps for
// the sender and the recipient and nobody else, and the signature against the sender's identity
// key (aadFields.senderIdentityPublicKey). It learns nothing about the content. A whole envelope
// of any version: a version 2 or 3 one (at most SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES) has its
// wraps checked against the core too (checkEnvelopeV2Structure, checkEnvelopeV3Structure). The
// server takes only version 3 from clients since protocol 49.
verifyDirectMessageEnvelope :: proc(
	data: []u8,
	aadFields: DirectMessageAADFields,
	signer: Maybe(VerifyingKey) = nil,
) -> E2EEError {
	envelope := decodeDirectMessageEnvelope(data) or_return
	aad := makeDirectMessageAAD(aadFields)
	signedBy := directMessageSigner(aadFields, signer) or_return
	verifySealedEnvelopeSignature(envelope, aad[:], signedBy) or_return
	if envelope.kind != .DirectMessage {
		return .WrongKind
	}
	return checkDirectMessageWraps(envelope, aadFields)
}

// Opens a direct message envelope (a whole one, of any version) as ownUserID (the sender or
// the recipient) and decodes its plaintext. aadFields.senderIdentityPublicKey must be the
// client's pin for the sender: the signature is checked against it. ownKEMKey, this profile's
// ML-KEM-768 decapsulation key, opens versions 2 and 3. disclosedKey, when set, receives the
// message key of an envelope that opened, for a message report (protocol 48); the caller wipes
// it. olderKeys are as openEnvelope takes them. Free the result with
// SealedDirectMessagePlaintext_deinit.
openDirectMessage :: proc(
	data: []u8,
	aadFields: DirectMessageAADFields,
	ownUserID: int,
	ownKeyPair: EncryptionKeyPair,
	allocator := context.allocator,
	ownKEMKey: ^mlkem.Decapsulation_Key = nil,
	disclosedKey: ^MessageKey = nil,
	own: EnvelopeRecipientWrap = {},
	signer: Maybe(VerifyingKey) = nil,
	olderKeys: []OpeningKey = nil,
) -> (
	plaintext: SealedDirectMessagePlaintext,
	err: E2EEError,
) {
	if len(data) > SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES {
		return {}, .TooLarge
	}
	envelope, ownWrap := decodeEnvelopeForRecipient(data, own, ownUserID) or_return
	aad := makeDirectMessageAAD(aadFields)
	signedBy := directMessageSigner(aadFields, signer) or_return
	verifySealedEnvelopeSignature(envelope, aad[:], signedBy) or_return
	if envelope.kind != .DirectMessage {
		return {}, .WrongKind
	}
	if SealedEnvelope_recipientsKnown(envelope) {
		checkDirectMessageWraps(envelope, aadFields) or_return
	} else if aadFields.senderUserID == aadFields.recipientUserID {
		return {}, .WrongRecipients
	}
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	opened := openVerifiedEnvelope(
		envelope,
		aad[:],
		ownUserID,
		ownKeyPair,
		ownWrap,
		ownKEMKey,
		buffer[:],
		disclosedKey,
		olderKeys,
	) or_return
	return decodeSealedDirectMessagePlaintext(opened, allocator)
}

// ── A direct message as evidence (protocol 48, #267) ─────────────────────────────────────────
//
// A message report hands a direct message to somebody without a wrap in its envelope, together
// with the envelope's message key K. K is random per envelope and used for one thing, the body:
// it opens that message and no other. It says nothing about the wraps either, which seal K under
// keys agreed with each recipient, so the recipients' keys stay as secret as before. An edit is
// an envelope of its own with its own K.

// What of a stored direct message envelope a report keeps: exactly the bytes the sender's
// signature covers and the signature. The wraps of version 2 and 3 come after the signed core and
// are left out; a version 1 signature covers its wraps, so all of it is needed. The result
// borrows data; false for anything that is not a direct message envelope.
directMessageEvidence :: proc(data: []u8) -> (evidence: []u8, ok: bool) {
	envelope, length, err := decodeEnvelopePrefix(data)
	if err != .None || envelope.kind != .DirectMessage {
		return nil, false
	}
	return data[:length], true
}

// Whether evidence (directMessageEvidence's) is a direct message its sender signed: the size,
// structure and kind, wraps for exactly the two sides where the core names them (versions 1 and
// 2), and the signature against aadFields.senderIdentityPublicKey. Needs no key that opens
// anything, so the server can check what a reporter sends for a message it no longer has.
//
// A version 3 core has only the root over its wraps, and the wraps are no evidence. That leaves
// no gap: the signature covers both accounts and both identity keys, and the server took the
// message only with wraps for exactly these two (checkEnvelopeV3Structure and
// verifyDirectMessageEnvelope).
verifyDirectMessageEvidence :: proc(
	evidence: []u8,
	aadFields: DirectMessageAADFields,
	signer: Maybe(VerifyingKey) = nil,
) -> E2EEError {
	_ = checkDirectMessageEvidence(evidence, aadFields, signer) or_return
	return .None
}

@(private = "file")
checkDirectMessageEvidence :: proc(
	evidence: []u8,
	aadFields: DirectMessageAADFields,
	signer: Maybe(VerifyingKey),
) -> (
	envelope: SealedEnvelope,
	err: E2EEError,
) {
	envelope = decodeSealedEnvelope(evidence) or_return
	aad := makeDirectMessageAAD(aadFields)
	signedBy := directMessageSigner(aadFields, signer) or_return
	verifySealedEnvelopeSignature(envelope, aad[:], signedBy) or_return
	if envelope.kind != .DirectMessage {
		return {}, .WrongKind
	}
	if SealedEnvelope_recipientsKnown(envelope) {
		checkDirectMessageWraps(envelope, aadFields) or_return
	} else if aadFields.senderUserID == aadFields.recipientUserID {
		return {}, .WrongRecipients
	}
	return envelope, .None
}

// Opens evidence with the message key its recipient disclosed, in openDirectMessage's order: the
// signature against the sender's pin (aadFields.senderIdentityPublicKey) first, then (version 3)
// that the key is the one the core commits to, then the body. The signature covers the
// ciphertext and the commitment, so a key that opens it opens what the sender sealed, and for
// version 3 it is the key every recipient had. Free the result with
// SealedDirectMessagePlaintext_deinit.
openDirectMessageEvidence :: proc(
	evidence: []u8,
	aadFields: DirectMessageAADFields,
	messageKey: MessageKey,
	allocator := context.allocator,
	signer: Maybe(VerifyingKey) = nil,
) -> (
	plaintext: SealedDirectMessagePlaintext,
	err: E2EEError,
) {
	envelope := checkDirectMessageEvidence(evidence, aadFields, signer) or_return
	messageKey := messageKey
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	aad := makeDirectMessageAAD(aadFields)
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	opened := openEnvelopeBody(envelope, aad[:], &messageKey, buffer[:]) or_return
	return decodeSealedDirectMessagePlaintext(opened, allocator)
}

// A whole direct message envelope of any version, for the server's and the no-key check: a
// version 2 or 3 one with its wraps checked against the core and at most
// SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES.
@(private = "file")
decodeDirectMessageEnvelope :: proc(data: []u8) -> (envelope: SealedEnvelope, err: E2EEError) {
	if len(data) > SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES {
		return {}, .TooLarge
	}
	if len(data) > 0 {
		switch data[0] {
		case SEALED_ENVELOPE_V2_VERSION:
			envelope, _ = checkEnvelopeV2Structure(data) or_return
			return envelope, .None
		case SEALED_ENVELOPE_V3_VERSION:
			return checkEnvelopeV3Structure(data)
		}
	}
	return decodeSealedEnvelope(data)
}

// ---------------------------------------------------------------------------------------------
// Signed plaintext fallback direct messages (design 4.6).

PlaintextDirectMessageFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	senderUserID:            int,
	recipientUserID:         int,
	clientMessageID:         ClientMessageID,
}

PLAINTEXT_DIRECT_MESSAGE_FIELDS_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 +
	CLIENT_MESSAGE_ID_SIZE

// Signs "haychat-dm-plain-v1" || serverIdentityPublicKey (32) || senderUserId (i64)
// || recipientUserId (i64) || clientMessageId (16) || content. content must be
// 1..CHAT_MESSAGE_MAX_BYTES bytes.
//
// Protocol 27 (D14): with attachments the label is "haychat-dm-plain-v2", or (protocol 52) v3 when
// one states a picture's size, and the body is that label's (see the top of this file); content
// may then be empty, and the attachments must pass attachmentRefsAreValid for a plaintext message.
signPlaintextDirectMessage :: proc(
	fields: PlaintextDirectMessageFields,
	content: string,
	signingKey: SigningKey,
	attachments: []AttachmentRef = nil,
) -> (
	SignatureBytes,
	bool,
) {
	prefix := makePlaintextDirectMessagePrefix(fields)
	if len(attachments) > 0 {
		body: [PLAINTEXT_FILES_BODY_MAX_SIZE]u8
		bodyLength, sized, ok := makePlaintextFilesBody(content, attachments, body[:])
		if !ok {
			return {}, false
		}
		return signWithDomain(
			signingKey,
			sized ? PLAINTEXT_DIRECT_MESSAGE_V3_DOMAIN : PLAINTEXT_DIRECT_MESSAGE_V2_DOMAIN,
			prefix[:],
			body[:bodyLength],
		)
	}
	if len(content) == 0 || len(content) > CHAT_MESSAGE_MAX_BYTES {
		return {}, false
	}
	return signWithDomain(
		signingKey,
		PLAINTEXT_DIRECT_MESSAGE_DOMAIN,
		prefix[:],
		transmute([]u8)content,
	)
}

// True when signature is the sender's (senderIdentityPublicKey, the client's pin) over these
// fields, content and (protocol 27, the v2 or v3 label) attachments.
verifyPlaintextDirectMessage :: proc(
	fields: PlaintextDirectMessageFields,
	content: string,
	signer: VerifyingKey,
	signature: SignatureBytes,
	attachments: []AttachmentRef = nil,
) -> bool {
	prefix := makePlaintextDirectMessagePrefix(fields)
	if len(attachments) > 0 {
		body: [PLAINTEXT_FILES_BODY_MAX_SIZE]u8
		bodyLength, sized, ok := makePlaintextFilesBody(content, attachments, body[:])
		if !ok {
			return false
		}
		filesResult := verifyWithDomain(
			signer,
			sized ? PLAINTEXT_DIRECT_MESSAGE_V3_DOMAIN : PLAINTEXT_DIRECT_MESSAGE_V2_DOMAIN,
			prefix[:],
			body[:bodyLength],
			signature,
		)
		return filesResult == .None
	}
	if len(content) == 0 || len(content) > CHAT_MESSAGE_MAX_BYTES {
		return false
	}
	result := verifyWithDomain(
		signer,
		PLAINTEXT_DIRECT_MESSAGE_DOMAIN,
		prefix[:],
		transmute([]u8)content,
		signature,
	)
	return result == .None
}

// The largest v3 body: the content with its length, the count, and four entries at their
// largest.
PLAINTEXT_FILES_ENTRY_MAX_SIZE :: ATTACHMENT_BLOB_ID_SIZE + ATTACHMENT_SHA256_SIZE + 8 + 2 +
	ATTACHMENT_NAME_MAX_BYTES + 2 + ATTACHMENT_MEDIA_TYPE_MAX_BYTES + 2 + 2
PLAINTEXT_FILES_BODY_MAX_SIZE :: 4 + CHAT_MESSAGE_MAX_BYTES + 1 +
	ATTACHMENTS_PER_MESSAGE_MAX * PLAINTEXT_FILES_ENTRY_MAX_SIZE

// Writes the body of a message with attachments (see the top of this file) into dst:
// contentLength u32 || content || count u8 || each attachment's blobId, sha256, size u64, name
// and type, the strings with u16 lengths. When one of them states a picture's size it is a v3
// body (sized), in which each attachment ends with its width and height, u16. False for content
// or attachments a plaintext message may not carry.
@(private = "file")
makePlaintextFilesBody :: proc(
	content: string,
	attachments: []AttachmentRef,
	dst: []u8,
) -> (
	n: int,
	sized: bool,
	ok: bool,
) {
	if len(attachments) == 0 ||
	   !messageContentLengthIsValid(len(content), len(attachments)) ||
	   !attachmentRefsAreValid(attachments, sealed = false, fromServer = true) {
		return 0, false, false
	}
	total := 4 + len(content) + 1
	for attachment in attachments {
		total += ATTACHMENT_BLOB_ID_SIZE + ATTACHMENT_SHA256_SIZE + 8 + 2 + len(attachment.name)
		total += 2 + len(attachment.mediaType)
		sized ||= attachment.width != 0
	}
	if sized {
		total += len(attachments) * (2 + 2)
	}
	if len(dst) < total {
		return 0, sized, false
	}
	writer := e2eeWriter(dst[:total])
	e2eeWriteU32(&writer, u32(len(content)))
	e2eeWriteString(&writer, content)
	e2eeWriteU8(&writer, u8(len(attachments)))
	for attachment in attachments {
		attachment := attachment
		e2eeWriteBytes(&writer, attachment.blobId[:])
		e2eeWriteBytes(&writer, attachment.sha256[:])
		e2eeWriteU64(&writer, attachment.size)
		e2eeWriteU16(&writer, u16(len(attachment.name)))
		e2eeWriteString(&writer, attachment.name)
		e2eeWriteU16(&writer, u16(len(attachment.mediaType)))
		e2eeWriteString(&writer, attachment.mediaType)
		if sized {
			e2eeWriteU16(&writer, attachment.width)
			e2eeWriteU16(&writer, attachment.height)
		}
	}
	return total, sized, true
}

// ---------------------------------------------------------------------------------------------
// Signed plaintext room messages (protocol 22, #90): every message in an unencrypted room is
// signed by its sender, so a server cannot write one in anyone's name.

PlaintextRoomMessageFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	roomID:                  int,
	senderUserID:            int,
	clientMessageID:         ClientMessageID,
}

PLAINTEXT_ROOM_MESSAGE_FIELDS_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 +
	CLIENT_MESSAGE_ID_SIZE

// Signs "haychat-room-plain-v1" || serverIdentityPublicKey (32) || roomId (i64)
// || senderUserId (i64) || clientMessageId (16) || content. content must be
// 1..CHAT_MESSAGE_MAX_BYTES bytes, the room ID and sender positive and clientMessageId set.
//
// Protocol 27 (D14): with attachments the label is "haychat-room-plain-v2", or (protocol 52) v3
// when one states a picture's size, and the body is that label's (see the top of this file);
// content may then be empty.
signPlaintextRoomMessage :: proc(
	fields: PlaintextRoomMessageFields,
	content: string,
	signingKey: SigningKey,
	attachments: []AttachmentRef = nil,
) -> (
	SignatureBytes,
	bool,
) {
	if !plaintextRoomMessageInputsValid(fields, content, len(attachments)) {
		return {}, false
	}
	prefix := makePlaintextRoomMessagePrefix(fields)
	if len(attachments) > 0 {
		body: [PLAINTEXT_FILES_BODY_MAX_SIZE]u8
		bodyLength, sized, ok := makePlaintextFilesBody(content, attachments, body[:])
		if !ok {
			return {}, false
		}
		return signWithDomain(
			signingKey,
			sized ? PLAINTEXT_ROOM_MESSAGE_V3_DOMAIN : PLAINTEXT_ROOM_MESSAGE_V2_DOMAIN,
			prefix[:],
			body[:bodyLength],
		)
	}
	return signWithDomain(
		signingKey,
		PLAINTEXT_ROOM_MESSAGE_DOMAIN,
		prefix[:],
		transmute([]u8)content,
	)
}

// True when signature is the sender's (senderIdentityPublicKey: the session's for the server,
// the pin for a client) over these fields, content and (protocol 27, the v2 or v3 label)
// attachments.
verifyPlaintextRoomMessage :: proc(
	fields: PlaintextRoomMessageFields,
	content: string,
	signer: VerifyingKey,
	signature: SignatureBytes,
	attachments: []AttachmentRef = nil,
) -> bool {
	if !plaintextRoomMessageInputsValid(fields, content, len(attachments)) {
		return false
	}
	prefix := makePlaintextRoomMessagePrefix(fields)
	if len(attachments) > 0 {
		body: [PLAINTEXT_FILES_BODY_MAX_SIZE]u8
		bodyLength, sized, ok := makePlaintextFilesBody(content, attachments, body[:])
		if !ok {
			return false
		}
		result := verifyWithDomain(
			signer,
			sized ? PLAINTEXT_ROOM_MESSAGE_V3_DOMAIN : PLAINTEXT_ROOM_MESSAGE_V2_DOMAIN,
			prefix[:],
			body[:bodyLength],
			signature,
		)
		return result == .None
	}
	result := verifyWithDomain(
		signer,
		PLAINTEXT_ROOM_MESSAGE_DOMAIN,
		prefix[:],
		transmute([]u8)content,
		signature,
	)
	return result == .None
}

@(private = "file")
plaintextRoomMessageInputsValid :: proc(
	fields: PlaintextRoomMessageFields,
	content: string,
	attachmentCount: int,
) -> bool {
	return(
		messageContentLengthIsValid(len(content), attachmentCount) &&
		fields.roomID > 0 &&
		fields.senderUserID > 0 &&
		clientMessageIDIsSet(fields.clientMessageID) \
	)
}

@(private = "file")
makePlaintextRoomMessagePrefix :: proc(
	fields: PlaintextRoomMessageFields,
) -> [PLAINTEXT_ROOM_MESSAGE_FIELDS_SIZE]u8 {
	fields := fields
	prefix: [PLAINTEXT_ROOM_MESSAGE_FIELDS_SIZE]u8
	writer := e2eeWriter(prefix[:])
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, fields.roomID)
	e2eeWriteInt(&writer, fields.senderUserID)
	e2eeWriteBytes(&writer, fields.clientMessageID[:])
	return prefix
}

// ---------------------------------------------------------------------------------------------
// Signed edits and deletes (protocol 30, #76; layouts at the top of this file). The server
// checks them against the session's identity key, clients against the author's pin.

// The fields an edit or a delete binds. conversationID is the room for a room message and the
// recipient for a direct message; edit is zero for a delete.
MessageChangeFields :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	conversationID:          int,
	senderUserID:            int,
	original:                ClientMessageID,
	edit:                    ClientMessageID,
}

MESSAGE_CHANGE_PREFIX_MAX_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8 +
	2 * CLIENT_MESSAGE_ID_SIZE
MESSAGE_EDIT_BODY_MAX_SIZE :: 4 + CHAT_MESSAGE_MAX_BYTES

// Signs a room message edit (ROOM_MESSAGE_EDIT_DOMAIN): conversationID is the room.
signRoomMessageEdit :: proc(
	fields: MessageChangeFields,
	content: string,
	signingKey: SigningKey,
) -> (
	SignatureBytes,
	bool,
) {
	return signMessageEdit(ROOM_MESSAGE_EDIT_DOMAIN, fields, content, signingKey)
}

verifyRoomMessageEdit :: proc(
	fields: MessageChangeFields,
	content: string,
	signer: VerifyingKey,
	signature: SignatureBytes,
) -> bool {
	return verifyMessageEdit(
		ROOM_MESSAGE_EDIT_DOMAIN,
		fields,
		content,
		signer,
		signature,
	)
}

// Signs a direct message edit (DIRECT_MESSAGE_EDIT_DOMAIN): conversationID is the recipient.
signDirectMessageEdit :: proc(
	fields: MessageChangeFields,
	content: string,
	signingKey: SigningKey,
) -> (
	SignatureBytes,
	bool,
) {
	return signMessageEdit(DIRECT_MESSAGE_EDIT_DOMAIN, fields, content, signingKey)
}

verifyDirectMessageEdit :: proc(
	fields: MessageChangeFields,
	content: string,
	signer: VerifyingKey,
	signature: SignatureBytes,
) -> bool {
	return verifyMessageEdit(
		DIRECT_MESSAGE_EDIT_DOMAIN,
		fields,
		content,
		signer,
		signature,
	)
}

// Signs the author's delete of a room message (ROOM_MESSAGE_DELETE_DOMAIN). fields.edit is
// ignored.
signRoomMessageDelete :: proc(
	fields: MessageChangeFields,
	signingKey: SigningKey,
) -> (
	SignatureBytes,
	bool,
) {
	return signMessageDelete(ROOM_MESSAGE_DELETE_DOMAIN, fields, signingKey)
}

verifyRoomMessageDelete :: proc(
	fields: MessageChangeFields,
	signer: VerifyingKey,
	signature: SignatureBytes,
) -> bool {
	return verifyMessageDelete(
		ROOM_MESSAGE_DELETE_DOMAIN,
		fields,
		signer,
		signature,
	)
}

// Signs the author's delete of a direct message (DIRECT_MESSAGE_DELETE_DOMAIN).
signDirectMessageDelete :: proc(
	fields: MessageChangeFields,
	signingKey: SigningKey,
) -> (
	SignatureBytes,
	bool,
) {
	return signMessageDelete(DIRECT_MESSAGE_DELETE_DOMAIN, fields, signingKey)
}

verifyDirectMessageDelete :: proc(
	fields: MessageChangeFields,
	signer: VerifyingKey,
	signature: SignatureBytes,
) -> bool {
	return verifyMessageDelete(
		DIRECT_MESSAGE_DELETE_DOMAIN,
		fields,
		signer,
		signature,
	)
}

@(private = "file")
messageChangeFieldsValid :: proc(fields: MessageChangeFields, isEdit: bool) -> bool {
	if fields.conversationID <= 0 ||
	   fields.senderUserID <= 0 ||
	   !clientMessageIDIsSet(fields.original) {
		return false
	}
	return !isEdit || (clientMessageIDIsSet(fields.edit) && fields.edit != fields.original)
}

// serverKey || roomId || senderUserID (a room) or serverKey || senderUserID || recipientId (a
// direct message, the domain says which) || original, and edit for an edit. Returns the
// prefix's length.
@(private = "file")
makeMessageChangePrefix :: proc(
	domain: string,
	fields: MessageChangeFields,
	isEdit: bool,
	dst: ^[MESSAGE_CHANGE_PREFIX_MAX_SIZE]u8,
) -> int {
	fields := fields
	size := MESSAGE_CHANGE_PREFIX_MAX_SIZE
	if !isEdit {
		size -= CLIENT_MESSAGE_ID_SIZE
	}
	writer := e2eeWriter(dst[:size])
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	if domain == DIRECT_MESSAGE_EDIT_DOMAIN || domain == DIRECT_MESSAGE_DELETE_DOMAIN {
		e2eeWriteInt(&writer, fields.senderUserID)
		e2eeWriteInt(&writer, fields.conversationID)
	} else {
		e2eeWriteInt(&writer, fields.conversationID)
		e2eeWriteInt(&writer, fields.senderUserID)
	}
	e2eeWriteBytes(&writer, fields.original[:])
	if isEdit {
		e2eeWriteBytes(&writer, fields.edit[:])
	}
	return size
}

// contentLength u32 || content. False for content an edit may never carry.
@(private = "file")
makeMessageEditBody :: proc(
	content: string,
	dst: ^[MESSAGE_EDIT_BODY_MAX_SIZE]u8,
) -> (
	int,
	bool,
) {
	if len(content) > CHAT_MESSAGE_MAX_BYTES {
		return 0, false
	}
	size := 4 + len(content)
	writer := e2eeWriter(dst[:size])
	e2eeWriteU32(&writer, u32(len(content)))
	e2eeWriteString(&writer, content)
	return size, true
}

@(private = "file")
signMessageEdit :: proc(
	domain: string,
	fields: MessageChangeFields,
	content: string,
	signingKey: SigningKey,
) -> (
	SignatureBytes,
	bool,
) {
	if !messageChangeFieldsValid(fields, true) {
		return {}, false
	}
	prefix: [MESSAGE_CHANGE_PREFIX_MAX_SIZE]u8
	prefixLength := makeMessageChangePrefix(domain, fields, true, &prefix)
	body: [MESSAGE_EDIT_BODY_MAX_SIZE]u8
	bodyLength, ok := makeMessageEditBody(content, &body)
	if !ok {
		return {}, false
	}
	return signWithDomain(signingKey, domain, prefix[:prefixLength], body[:bodyLength])
}

@(private = "file")
verifyMessageEdit :: proc(
	domain: string,
	fields: MessageChangeFields,
	content: string,
	signer: VerifyingKey,
	signature: SignatureBytes,
) -> bool {
	if !messageChangeFieldsValid(fields, true) {
		return false
	}
	prefix: [MESSAGE_CHANGE_PREFIX_MAX_SIZE]u8
	prefixLength := makeMessageChangePrefix(domain, fields, true, &prefix)
	body: [MESSAGE_EDIT_BODY_MAX_SIZE]u8
	bodyLength, ok := makeMessageEditBody(content, &body)
	if !ok {
		return false
	}
	result := verifyWithDomain(
		signer,
		domain,
		prefix[:prefixLength],
		body[:bodyLength],
		signature,
	)
	return result == .None
}

@(private = "file")
signMessageDelete :: proc(
	domain: string,
	fields: MessageChangeFields,
	signingKey: SigningKey,
) -> (
	SignatureBytes,
	bool,
) {
	if !messageChangeFieldsValid(fields, false) {
		return {}, false
	}
	prefix: [MESSAGE_CHANGE_PREFIX_MAX_SIZE]u8
	prefixLength := makeMessageChangePrefix(domain, fields, false, &prefix)
	return signWithDomain(signingKey, domain, prefix[:prefixLength], nil)
}

@(private = "file")
verifyMessageDelete :: proc(
	domain: string,
	fields: MessageChangeFields,
	signer: VerifyingKey,
	signature: SignatureBytes,
) -> bool {
	if !messageChangeFieldsValid(fields, false) || signature == {} {
		return false
	}
	prefix: [MESSAGE_CHANGE_PREFIX_MAX_SIZE]u8
	prefixLength := makeMessageChangePrefix(domain, fields, false, &prefix)
	return verifyWithDomain(signer, domain, prefix[:prefixLength], nil, signature) == .None
}

// ---------------------------------------------------------------------------------------------
// Sender chains (design 6.3).

// messageKey_i = HKDF-SHA256(ikm = chainKey_i, salt = none, info = "haychat-room-msg-v1")
deriveSenderMessageKey :: proc(chainKey: ChainKey) -> MessageKey {
	chainKey := chainKey
	defer crypto.zero_explicit(&chainKey, size_of(chainKey))
	messageKey: MessageKey
	info := SENDER_CHAIN_MESSAGE_INFO
	hkdf.extract_and_expand(.SHA256, nil, chainKey[:], transmute([]u8)info, messageKey[:])
	return messageKey
}

// chainKey_{i+1} = HKDF-SHA256(ikm = chainKey_i, salt = none, info = "haychat-room-chain-v1")
advanceSenderChainKey :: proc(chainKey: ChainKey) -> ChainKey {
	chainKey := chainKey
	defer crypto.zero_explicit(&chainKey, size_of(chainKey))
	next: ChainKey
	info := SENDER_CHAIN_STEP_INFO
	hkdf.extract_and_expand(.SHA256, nil, chainKey[:], transmute([]u8)info, next[:])
	return next
}

// messageKey_index from the chain key at startIndex (chainKey_0 with startIndex 0, or the key a
// distribution carried). False when index is before startIndex or at or past
// SENDER_CHAIN_MAX_MESSAGES; at most SENDER_CHAIN_MAX_MESSAGES - 1 steps otherwise.
deriveSenderChainMessageKey :: proc(
	startChainKey: ChainKey,
	startIndex: u32,
	index: u32,
) -> (
	MessageKey,
	bool,
) {
	if index < startIndex || index >= SENDER_CHAIN_MAX_MESSAGES {
		return {}, false
	}
	chainKey := startChainKey
	defer crypto.zero_explicit(&chainKey, size_of(chainKey))
	for _ in startIndex ..< index {
		chainKey = advanceSenderChainKey(chainKey)
	}
	return deriveSenderMessageKey(chainKey), true
}

// The sending side of one chain. startKey is what the distribution carries (startIndex 0);
// currentKey steps forward with every message so sending costs one derivation per message.
SenderChain :: struct {
	chainID:     ChainID,
	startKey:    ChainKey, // chainKey_0
	currentKey:  ChainKey, // chainKey_nextIndex
	nextIndex:   u32,
	createdAt:   i64, // Unix seconds
}

SenderChain_create :: proc(createdAtUnixSeconds: i64) -> (chain: SenderChain, ok: bool) {
	if !generateRandomBytes(chain.chainID[:]) || !generateRandomBytes(chain.startKey[:]) {
		SenderChain_wipe(&chain)
		return {}, false
	}
	chain.currentKey = chain.startKey
	chain.createdAt = createdAtUnixSeconds
	return chain, true
}

// The index and key for the next message, advancing the chain. False once the chain has sealed
// SENDER_CHAIN_MAX_MESSAGES messages: start a new chain.
SenderChain_nextMessageKey :: proc(
	chain: ^SenderChain,
) -> (
	index: u32,
	key: MessageKey,
	ok: bool,
) {
	if chain.nextIndex >= SENDER_CHAIN_MAX_MESSAGES {
		return 0, {}, false
	}
	index = chain.nextIndex
	key = deriveSenderMessageKey(chain.currentKey)
	chain.currentKey = advanceSenderChainKey(chain.currentKey)
	chain.nextIndex += 1
	return index, key, true
}

// True when the chain must not seal another message: it is used up or SENDER_CHAIN_MAX_AGE old.
// The chain also ends with its epoch, which the caller tracks.
SenderChain_needsReplacement :: proc(chain: SenderChain, nowUnixSeconds: i64) -> bool {
	exhausted := chain.nextIndex >= SENDER_CHAIN_MAX_MESSAGES
	expired := nowUnixSeconds - chain.createdAt >= SENDER_CHAIN_MAX_AGE_SECONDS
	// A clock that went back cannot prove the chain's age, so it is replaced too.
	clockWentBack := nowUnixSeconds < chain.createdAt
	return exhausted || expired || clockWentBack
}

SenderChain_wipe :: proc(chain: ^SenderChain) {
	crypto.zero_explicit(chain, size_of(chain^))
}

// ---------------------------------------------------------------------------------------------
// Sender key distribution (design 6.4).

SENDER_KEY_DISTRIBUTION_VERSION :: u8(1)
SENDER_KEY_DISTRIBUTION_SIZE :: 1 + 8 + 8 + CHAIN_ID_SIZE + 4 + E2EE_KEY_SIZE

SenderKeyDistribution :: struct {
	roomID:     int,
	epoch:      int,
	chainID:    ChainID,
	startIndex: u32,
	chainKey:   ChainKey, // the chain key at startIndex
}

encodeSenderKeyDistribution :: proc(
	distribution: SenderKeyDistribution,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	distribution := distribution
	checkSenderKeyDistribution(distribution) or_return
	if len(dst) < SENDER_KEY_DISTRIBUTION_SIZE {
		return 0, .BufferTooSmall
	}
	writer := e2eeWriter(dst[:SENDER_KEY_DISTRIBUTION_SIZE])
	e2eeWriteU8(&writer, SENDER_KEY_DISTRIBUTION_VERSION)
	e2eeWriteInt(&writer, distribution.roomID)
	e2eeWriteInt(&writer, distribution.epoch)
	e2eeWriteBytes(&writer, distribution.chainID[:])
	e2eeWriteU32(&writer, distribution.startIndex)
	e2eeWriteBytes(&writer, distribution.chainKey[:])
	return SENDER_KEY_DISTRIBUTION_SIZE, .None
}

decodeSenderKeyDistribution :: proc(
	data: []u8,
) -> (
	distribution: SenderKeyDistribution,
	err: E2EEError,
) {
	if len(data) < SENDER_KEY_DISTRIBUTION_SIZE {
		return {}, .Truncated
	}
	if len(data) > SENDER_KEY_DISTRIBUTION_SIZE {
		return {}, .TrailingBytes
	}
	if data[0] != SENDER_KEY_DISTRIBUTION_VERSION {
		return {}, .UnsupportedVersion
	}
	reader := e2eeReader(data[1:])
	distribution.roomID = e2eeReadInt(&reader)
	distribution.epoch = e2eeReadInt(&reader)
	copy(distribution.chainID[:], e2eeReadBytes(&reader, CHAIN_ID_SIZE))
	distribution.startIndex = e2eeReadU32(&reader)
	copy(distribution.chainKey[:], e2eeReadBytes(&reader, E2EE_KEY_SIZE))
	if err = checkSenderKeyDistribution(distribution); err != .None {
		crypto.zero_explicit(&distribution, size_of(distribution))
		return {}, err
	}
	return distribution, .None
}

// Seals a chain to every recipient (every member of the epoch as the verified log shows them,
// the sender included, each with its ML-KEM-768 key) as one version 3 SenderKey envelope. The
// AAD is built from aadFields; the distribution names the same room, epoch and chain. dst needs
// sealedEnvelopeV3Size(len(recipients), SENDER_KEY_DISTRIBUTION_SIZE) bytes.
sealSenderKeyDistribution :: proc(
	aadFields: RoomKeyAADFields,
	startIndex: u32,
	chainKey: ChainKey,
	recipients: []EnvelopeRecipient,
	signingKey: SigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	if aadFields.senderUserID <= 0 {
		return 0, .BadSenderUserID
	}
	plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
	defer crypto.zero_explicit(&plaintext, size_of(plaintext))
	encodeSenderKeyDistribution(
		SenderKeyDistribution {
			roomID = aadFields.roomID,
			epoch = aadFields.epoch,
			chainID = aadFields.chainID,
			startIndex = startIndex,
			chainKey = chainKey,
		},
		plaintext[:],
	) or_return
	aad: E2EEAADBuffer
	return sealEnvelopeV3(
		.SenderKey,
		writeRoomKeyAAD(aadFields, &aad),
		plaintext[:],
		recipients,
		signingKey,
		dst,
	)
}

// Opens a SenderKey envelope sealed by aadFields.senderUserID, whose signature signer is (the
// account's pinned identity key, or one of its devices, findMessageSigner), and checks that the
// distribution names the AAD's room, epoch and chain. The caller also checks that the sender is a
// member of that epoch in its verified log.
// data and own are what openEnvelope takes: a version 1 envelope, a version 2 or 3 core and this
// account's wrap (RoomKeyEnvelope_ownWrap), or a whole version 2 or 3 envelope.
openSenderKeyDistribution :: proc(
	data: []u8,
	aadFields: RoomKeyAADFields,
	signer: VerifyingKey,
	ownUserID: int,
	ownKeyPair: EncryptionKeyPair,
	own: EnvelopeRecipientWrap = {},
	ownKEMKey: ^mlkem.Decapsulation_Key = nil,
	olderKeys: []OpeningKey = nil,
) -> (
	distribution: SenderKeyDistribution,
	err: E2EEError,
) {
	aad: E2EEAADBuffer
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	opened := openEnvelope(
		data,
		.SenderKey,
		writeRoomKeyAAD(aadFields, &aad),
		signer,
		ownUserID,
		ownKeyPair,
		buffer[:],
		own,
		ownKEMKey,
		olderKeys,
	) or_return
	distribution, err = decodeSenderKeyDistribution(opened)
	if err != .None {
		return {}, .BadPlaintext
	}
	if distribution.roomID != aadFields.roomID ||
	   distribution.epoch != aadFields.epoch ||
	   distribution.chainID != aadFields.chainID {
		crypto.zero_explicit(&distribution, size_of(distribution))
		return {}, .MismatchedKeyDistribution
	}
	return distribution, .None
}

// ---------------------------------------------------------------------------------------------
// Forwarded chains (design 6.6, Full history rooms).

// Seals a chain the forwarder holds (startIndex and the chain key there, as the forwarder
// received it) to the devices of one recipient (recipients, all of aadFields.recipientUserID, each
// with its ML-KEM-768 key) as a RoomKeyForward envelope, signed by the forwarder. The plaintext is
// the SenderKeyDistribution layout and names the AAD's room, epoch and chain. The forwarder is
// never the chain's sender: a sender's devices re-seal its chains as SenderKey.
sealRoomKeyForward :: proc(
	aadFields: RoomKeyForwardAADFields,
	startIndex: u32,
	chainKey: ChainKey,
	recipients: []EnvelopeRecipient,
	signingKey: SigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	checkRoomKeyForwardFields(aadFields) or_return
	for recipient in recipients {
		if recipient.userID != aadFields.recipientUserID {
			return 0, .WrongRecipients
		}
	}
	plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
	defer crypto.zero_explicit(&plaintext, size_of(plaintext))
	encodeSenderKeyDistribution(
		SenderKeyDistribution {
			roomID = aadFields.roomID,
			epoch = aadFields.epoch,
			chainID = aadFields.chainID,
			startIndex = startIndex,
			chainKey = chainKey,
		},
		plaintext[:],
	) or_return
	aad: E2EEAADBuffer
	return sealEnvelopeV3(
		.RoomKeyForward,
		writeRoomKeyForwardAAD(aadFields, &aad),
		plaintext[:],
		recipients,
		signingKey,
		dst,
	)
}

// Checks a decoded RoomKeyForward envelope without opening it, as the server does: the kind,
// that every wrap names aadFields.recipientUserID (one wrap before version 3), the fields, and
// the signature against the forwarder's key over the forward AAD. A version 3 core does
// not name its recipients: the recipient checks its own wrap when it opens the envelope.
verifyRoomKeyForwardEnvelope :: proc(
	envelope: SealedEnvelope,
	aadFields: RoomKeyForwardAADFields,
	signer: VerifyingKey,
) -> E2EEError {
	checkRoomKeyForwardFields(aadFields) or_return
	aad: E2EEAADBuffer
	verifySealedEnvelopeSignature(
		envelope,
		writeRoomKeyForwardAAD(aadFields, &aad),
		signer,
	) or_return
	if envelope.kind != .RoomKeyForward {
		return .WrongKind
	}
	if envelope.version != SEALED_ENVELOPE_V3_VERSION && envelope.wrapCount != 1 {
		return .WrongRecipients
	}
	if SealedEnvelope_recipientsKnown(envelope) {
		for index in 0 ..< envelope.wrapCount {
			if SealedEnvelope_recipientUserID(envelope, index) != aadFields.recipientUserID {
				return .WrongRecipients
			}
		}
	}
	return .None
}

// Opens a RoomKeyForward envelope for aadFields.recipientUserID (this profile) with its key
// pair (and, since version 2, its wrap and ML-KEM key as openEnvelope takes them). Order:
// structure, the signature by the forwarder (signer), the kind, this profile's
// wrap, the body, and that the plaintext names the AAD's room, epoch and chain. The
// caller also checks, in its verified log, that the room has Full history, that the original
// sender was a member of the epoch, and that the forwarder may forward to it.
openRoomKeyForward :: proc(
	data: []u8,
	aadFields: RoomKeyForwardAADFields,
	signer: VerifyingKey,
	ownKeyPair: EncryptionKeyPair,
	own: EnvelopeRecipientWrap = {},
	ownKEMKey: ^mlkem.Decapsulation_Key = nil,
	olderKeys: []OpeningKey = nil,
) -> (
	distribution: SenderKeyDistribution,
	err: E2EEError,
) {
	envelope, ownWrap := decodeEnvelopeForRecipient(data, own, aadFields.recipientUserID) or_return
	verifyRoomKeyForwardEnvelope(envelope, aadFields, signer) or_return
	aad: E2EEAADBuffer
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	opened := openVerifiedEnvelope(
		envelope,
		writeRoomKeyForwardAAD(aadFields, &aad),
		aadFields.recipientUserID,
		ownKeyPair,
		ownWrap,
		ownKEMKey,
		buffer[:],
		olderKeys = olderKeys,
	) or_return
	distribution, err = decodeSenderKeyDistribution(opened)
	if err != .None {
		return {}, .BadPlaintext
	}
	if distribution.roomID != aadFields.roomID ||
	   distribution.epoch != aadFields.epoch ||
	   distribution.chainID != aadFields.chainID {
		crypto.zero_explicit(&distribution, size_of(distribution))
		return {}, .MismatchedKeyDistribution
	}
	return distribution, .None
}

// ---------------------------------------------------------------------------------------------
// Voice keys (e2ee-voice-design.md 3.1, protocol 21).

VOICE_KEY_PLAINTEXT_VERSION :: u8(1)
VOICE_KEY_PLAINTEXT_SIZE :: 1 + 8 + 8 + VOICE_SESSION_ID_SIZE + 4 + 8 + E2EE_KEY_SIZE

@(private)
encodeVoiceKeyPlaintext :: proc(
	fields: VoiceKeyAADFields,
	voiceKey: VoiceKey,
) -> [VOICE_KEY_PLAINTEXT_SIZE]u8 {
	fields := fields
	voiceKey := voiceKey
	defer crypto.zero_explicit(&voiceKey, size_of(voiceKey))
	plaintext: [VOICE_KEY_PLAINTEXT_SIZE]u8
	writer := e2eeWriter(plaintext[:])
	e2eeWriteU8(&writer, VOICE_KEY_PLAINTEXT_VERSION)
	e2eeWriteInt(&writer, fields.roomID)
	e2eeWriteInt(&writer, fields.epoch)
	e2eeWriteBytes(&writer, fields.voiceSessionID[:])
	e2eeWriteU32(&writer, fields.generation)
	e2eeWriteU64(&writer, u64(fields.createdAtUnix))
	e2eeWriteBytes(&writer, voiceKey[:])
	return plaintext
}

@(private = "file")
checkVoiceKeyFields :: proc(fields: VoiceKeyAADFields) -> E2EEError {
	if fields.roomID <= 0 {
		return .BadRoomID
	}
	if fields.epoch <= 0 {
		return .BadEpoch
	}
	if fields.senderUserID <= 0 {
		return .BadSenderUserID
	}
	return .None
}

// Seals voiceKey for every recipient (the devices of the members of aadFields.epoch in the sender's
// verified log, the sender's account excluded) as one VoiceKey envelope signed by the device that
// speaks. A recipient of the sender's account is refused (WrongRecipients): it has one voice
// session, so none of its devices needs the key.
sealVoiceKey :: proc(
	aadFields: VoiceKeyAADFields,
	voiceKey: VoiceKey,
	recipients: []EnvelopeRecipient,
	signingKey: SigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	checkVoiceKeyFields(aadFields) or_return
	for recipient in recipients {
		if recipient.userID == aadFields.senderUserID {
			return 0, .WrongRecipients
		}
	}
	plaintext := encodeVoiceKeyPlaintext(aadFields, voiceKey)
	defer crypto.zero_explicit(&plaintext, size_of(plaintext))
	aad: E2EEAADBuffer
	return sealEnvelopeV3(
		.VoiceKey,
		writeVoiceKeyAAD(aadFields, &aad),
		plaintext[:],
		recipients,
		signingKey,
		dst,
	)
}

// Checks a decoded VoiceKey envelope without opening it, as the server does: the fields, the
// signature by the sender over the voice key AAD, the kind, and that no wrap names the sender. The
// wrap count is already bounded by the decoder (SEALED_ENVELOPE_MAX_WRAPS).
verifyVoiceKeyEnvelope :: proc(
	envelope: SealedEnvelope,
	aadFields: VoiceKeyAADFields,
	signer: VerifyingKey,
) -> E2EEError {
	checkVoiceKeyFields(aadFields) or_return
	aad: E2EEAADBuffer
	verifySealedEnvelopeSignature(envelope, writeVoiceKeyAAD(aadFields, &aad), signer) or_return
	if envelope.kind != .VoiceKey {
		return .WrongKind
	}
	if SealedEnvelope_hasRecipient(envelope, aadFields.senderUserID) {
		return .WrongRecipients
	}
	return .None
}

// Opens a VoiceKey envelope for ownUserID (this profile) with its key pair, the core with its wrap
// from ServerVoiceKey and its ML-KEM key, as openEnvelope takes them. Only version 3: nobody
// stores a voice key, so an older one that arrives was made now, and without a commitment its
// key could be another one for each listener. Order: structure and version, the signature (signer
// is the speaking device's, from the sender's pin), the kind and the wraps, this recipient's wrap,
// the body, and that the plaintext repeats every AAD field. The caller also checks, in its verified
// log, that the sender is a member of the epoch, and the key's freshness (e2ee-voice-design.md
// 4.2, 4.3). Every failure is final for the envelope.
openVoiceKey :: proc(
	data: []u8,
	aadFields: VoiceKeyAADFields,
	signer: VerifyingKey,
	ownUserID: int,
	ownKeyPair: EncryptionKeyPair,
	own: EnvelopeRecipientWrap = {},
	ownKEMKey: ^mlkem.Decapsulation_Key = nil,
	olderKeys: []OpeningKey = nil,
) -> (
	voiceKey: VoiceKey,
	err: E2EEError,
) {
	envelope, ownWrap := decodeEnvelopeForRecipient(data, own, ownUserID) or_return
	if envelope.version != SEALED_ENVELOPE_V3_VERSION {
		return {}, .UnsupportedVersion
	}
	verifyVoiceKeyEnvelope(envelope, aadFields, signer) or_return
	aad: E2EEAADBuffer
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	opened := openVerifiedEnvelope(
		envelope,
		writeVoiceKeyAAD(aadFields, &aad),
		ownUserID,
		ownKeyPair,
		ownWrap,
		ownKEMKey,
		buffer[:],
		olderKeys = olderKeys,
	) or_return
	if len(opened) != VOICE_KEY_PLAINTEXT_SIZE {
		return {}, .BadPlaintext
	}
	if opened[0] != VOICE_KEY_PLAINTEXT_VERSION {
		return {}, .BadPlaintext
	}
	reader := e2eeReader(opened[1:])
	roomID := e2eeReadInt(&reader)
	epoch := e2eeReadInt(&reader)
	voiceSessionID: VoiceSessionID
	copy(voiceSessionID[:], e2eeReadBytes(&reader, VOICE_SESSION_ID_SIZE))
	generation := e2eeReadU32(&reader)
	createdAtUnix := i64(e2eeReadU64(&reader))
	copy(voiceKey[:], e2eeReadBytes(&reader, E2EE_KEY_SIZE))
	if reader.failed ||
	   roomID != aadFields.roomID ||
	   epoch != aadFields.epoch ||
	   voiceSessionID != aadFields.voiceSessionID ||
	   generation != aadFields.generation ||
	   createdAtUnix != aadFields.createdAtUnix {
		crypto.zero_explicit(&voiceKey, size_of(voiceKey))
		return {}, .MismatchedVoiceKey
	}
	return voiceKey, .None
}

// ---------------------------------------------------------------------------------------------
// Sealed room messages (design 6.5).

// Version 1 (protocol 19..48) has no key commitment. No client seals it any more, and the server
// takes only version 2; decodeSealedRoomMessage and openRoomMessage read both forever.
SEALED_ROOM_MESSAGE_V1_VERSION :: u8(1)
SEALED_ROOM_MESSAGE_V1_HEADER_SIZE :: 1 + 8 + CHAIN_ID_SIZE + 4 + E2EE_NONCE_SIZE + 4
SEALED_ROOM_MESSAGE_VERSION :: u8(2)
SEALED_ROOM_MESSAGE_HEADER_SIZE :: SEALED_ROOM_MESSAGE_V1_HEADER_SIZE + KEY_COMMITMENT_SIZE
SEALED_ROOM_MESSAGE_OVERHEAD :: SEALED_ROOM_MESSAGE_HEADER_SIZE + E2EE_TAG_SIZE +
	AUTH_SIGNATURE_SIZE

// A decoded room message. ciphertext and signedBytes borrow the bytes it was decoded from.
SealedRoomMessage :: struct {
	version:     u8,
	header:      RoomMessageHeader,
	commitment:  KeyCommitment, // version 2
	nonce:       E2EENonce,
	ciphertext:  []u8, // padded plaintext and tag
	signature:   SignatureBytes,
	signedBytes: []u8, // every byte before the signature
}

sealedRoomMessageSize :: proc(plaintextLength: int) -> int {
	return SEALED_ROOM_MESSAGE_OVERHEAD + paddedLength(plaintextLength)
}

// Seals plaintext (the same CBOR as a direct message, encodeSealedDirectMessagePlaintext) under
// messageKey, the key of header.index in the sender's chain, and signs it. On failure dst
// holds no partial message. dst must not overlap plaintext.
sealRoomMessage :: proc(
	roomContext: RoomMessageContext,
	header: RoomMessageHeader,
	messageKey: MessageKey,
	plaintext: []u8,
	signingKey: SigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	nonce: E2EENonce
	if !generateRandomBytes(nonce[:]) {
		return 0, .RandomUnavailable
	}
	return sealRoomMessageWithNonce(
		roomContext,
		header,
		messageKey,
		plaintext,
		signingKey,
		nonce,
		dst,
	)
}

// A version 1 message (no key commitment), as clients sealed before protocol 49. Only for tests of
// stored messages: servers refuse it from a client.
sealRoomMessageV1 :: proc(
	roomContext: RoomMessageContext,
	header: RoomMessageHeader,
	messageKey: MessageKey,
	plaintext: []u8,
	signingKey: SigningKey,
	dst: []u8,
) -> (
	n: int,
	err: E2EEError,
) {
	nonce: E2EENonce
	if !generateRandomBytes(nonce[:]) {
		return 0, .RandomUnavailable
	}
	return sealRoomMessageWithNonce(
		roomContext,
		header,
		messageKey,
		plaintext,
		signingKey,
		nonce,
		dst,
		SEALED_ROOM_MESSAGE_V1_VERSION,
	)
}

// sealRoomMessage with its nonce supplied, for known-answer tests, and with the version.
@(private)
sealRoomMessageWithNonce :: proc(
	roomContext: RoomMessageContext,
	header: RoomMessageHeader,
	messageKey: MessageKey,
	plaintext: []u8,
	signingKey: SigningKey,
	nonce: E2EENonce,
	dst: []u8,
	version := SEALED_ROOM_MESSAGE_VERSION,
) -> (
	n: int,
	err: E2EEError,
) {
	checkRoomMessageInputs(roomContext, header) or_return
	total := sealedRoomMessageSize(len(plaintext))
	if version == SEALED_ROOM_MESSAGE_V1_VERSION {
		total -= KEY_COMMITMENT_SIZE
	}
	if total > SEALED_ROOM_MESSAGE_MAX_BYTES {
		return 0, .PlaintextTooLarge
	}
	if len(dst) < total {
		return 0, .BufferTooSmall
	}
	header := header
	nonce := nonce
	messageKey := messageKey
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	aad := makeRoomMessageAAD(roomContext, header)
	out := dst[:total]
	writer := e2eeWriter(out)
	e2eeWriteU8(&writer, version)
	e2eeWriteInt(&writer, header.epoch)
	e2eeWriteBytes(&writer, header.chainID[:])
	e2eeWriteU32(&writer, header.index)
	if version != SEALED_ROOM_MESSAGE_V1_VERSION {
		commitment := messageKeyCommitment(messageKey)
		e2eeWriteBytes(&writer, commitment[:])
	}
	e2eeWriteBytes(&writer, nonce[:])
	paddedSize := paddedLength(len(plaintext))
	e2eeWriteU32(&writer, u32(paddedSize + E2EE_TAG_SIZE))
	body := out[writer.offset:writer.offset + paddedSize]
	tag := out[writer.offset + paddedSize:writer.offset + paddedSize + E2EE_TAG_SIZE]
	_, _ = padPlaintext(plaintext, body)
	e2eeSeal(messageKey[:], nonce, aad[:], body, tag, body)
	writer.offset += paddedSize + E2EE_TAG_SIZE

	signature, signOK := signWithDomain(
		signingKey,
		ROOM_MESSAGE_SIGNATURE_DOMAIN,
		aad[:],
		out[:writer.offset],
	)
	if !signOK {
		crypto.zero_explicit(raw_data(out), len(out))
		return 0, .BadSigningKey
	}
	e2eeWriteBytes(&writer, signature[:])
	assert(writer.offset == total, "sealed room message size mismatch")
	return total, .None
}

// Reads a room message's structure. The result borrows data. A reader decodes first to learn
// which chain and index the message needs, then calls openRoomMessage with that key.
decodeSealedRoomMessage :: proc(data: []u8) -> (message: SealedRoomMessage, err: E2EEError) {
	if len(data) > SEALED_ROOM_MESSAGE_MAX_BYTES {
		return {}, .TooLarge
	}
	if len(data) == 0 {
		return {}, .Truncated
	}
	message.version = data[0]
	headerSize: int
	switch message.version {
	case SEALED_ROOM_MESSAGE_V1_VERSION:
		headerSize = SEALED_ROOM_MESSAGE_V1_HEADER_SIZE
	case SEALED_ROOM_MESSAGE_VERSION:
		headerSize = SEALED_ROOM_MESSAGE_HEADER_SIZE
	case:
		return {}, .UnsupportedVersion
	}
	if len(data) < headerSize {
		return {}, .Truncated
	}
	reader := e2eeReader(data[:headerSize])
	reader.offset = 1
	message.header.epoch = e2eeReadInt(&reader)
	copy(message.header.chainID[:], e2eeReadBytes(&reader, CHAIN_ID_SIZE))
	message.header.index = e2eeReadU32(&reader)
	if message.version == SEALED_ROOM_MESSAGE_VERSION {
		copy(message.commitment[:], e2eeReadBytes(&reader, KEY_COMMITMENT_SIZE))
	}
	copy(message.nonce[:], e2eeReadBytes(&reader, E2EE_NONCE_SIZE))
	ciphertextLength := int(e2eeReadU32(&reader))
	end := headerSize + ciphertextLength + AUTH_SIGNATURE_SIZE
	if len(data) < end {
		return {}, .Truncated
	}
	if len(data) > end {
		return {}, .TrailingBytes
	}
	if message.header.epoch <= 0 {
		return {}, .BadEpoch
	}
	if message.header.index >= SENDER_CHAIN_MAX_MESSAGES {
		return {}, .BadIndex
	}
	if !ciphertextLengthIsValid(ciphertextLength) {
		return {}, .BadCiphertextLength
	}
	signatureStart := headerSize + ciphertextLength
	message.ciphertext = data[headerSize:signatureStart]
	message.signedBytes = data[:signatureStart]
	copy(message.signature[:], data[signatureStart:end])
	return message, .None
}

// Checks a decoded room message's signature against the sender's pinned identity key. The
// server can call this too: it knows the context.
verifyRoomMessageSignature :: proc(
	message: SealedRoomMessage,
	roomContext: RoomMessageContext,
	signer: VerifyingKey,
) -> E2EEError {
	checkRoomMessageInputs(roomContext, message.header) or_return
	aad := makeRoomMessageAAD(roomContext, message.header)
	return verifyWithDomain(
		signer,
		ROOM_MESSAGE_SIGNATURE_DOMAIN,
		aad[:],
		message.signedBytes,
		message.signature,
	)
}

// Verifies the signature first, then that messageKey (the key of message.header.index in the
// sender's chain) is the one the message commits to (version 2), opens the body into dst, which
// needs len(ciphertext) - 16 bytes, and strips the padding. Returns the plaintext as a slice of
// dst.
openRoomMessage :: proc(
	message: SealedRoomMessage,
	roomContext: RoomMessageContext,
	signer: VerifyingKey,
	messageKey: MessageKey,
	dst: []u8,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	verifyRoomMessageSignature(message, roomContext, signer) or_return
	messageKey := messageKey
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	return openRoomMessageBody(message, roomContext, &messageKey, dst)
}

// The second half of openRoomMessage, for a message whose signature was checked. Every version but
// the first commits to the key.
@(private = "file")
openRoomMessageBody :: proc(
	message: SealedRoomMessage,
	roomContext: RoomMessageContext,
	messageKey: ^MessageKey,
	dst: []u8,
) -> (
	plaintext: []u8,
	err: E2EEError,
) {
	commitment: Maybe(KeyCommitment)
	if message.version != SEALED_ROOM_MESSAGE_V1_VERSION {
		commitment = message.commitment
	}
	aad := makeRoomMessageAAD(roomContext, message.header)
	return openMessageBody(
		messageKey,
		commitment,
		message.nonce,
		aad[:],
		message.ciphertext,
		dst,
	)
}

// ---------------------------------------------------------------------------------------------
// Safety numbers (design 3.5).

SAFETY_NUMBER_GROUPS :: 12
SAFETY_NUMBER_GROUP_DIGITS :: 5
// Twelve groups of five digits separated by single spaces.
SAFETY_NUMBER_TEXT_SIZE :: SAFETY_NUMBER_GROUPS * (SAFETY_NUMBER_GROUP_DIGITS + 1) - 1

// Each group is 0..99999.
SafetyNumber :: [SAFETY_NUMBER_GROUPS]u32

// SHA-512("haychat-safety-number-v1" || min(a, b) || max(a, b)), keys compared bytewise; each of
// the first twelve 5-byte chunks, read big-endian, mod 100000. Symmetric in a and b.
computeSafetyNumber :: proc(a, b: IdentityPublicKeyBytes) -> SafetyNumber {
	a := a
	b := b
	first, second := a[:], b[:]
	if bytesCompare(first, second) > 0 {
		first, second = second, first
	}
	input: [len(SAFETY_NUMBER_DOMAIN) + 2 * AUTH_IDENTITY_PUBLIC_KEY_SIZE]u8
	writer := e2eeWriter(input[:])
	e2eeWriteString(&writer, SAFETY_NUMBER_DOMAIN)
	e2eeWriteBytes(&writer, first)
	e2eeWriteBytes(&writer, second)
	digest: [64]u8
	crypto_hash.hash_bytes_to_buffer(.SHA512, input[:], digest[:])

	number: SafetyNumber
	for group in 0 ..< SAFETY_NUMBER_GROUPS {
		chunk: u64
		for byteValue in digest[group * 5:group * 5 + 5] {
			chunk = chunk << 8 | u64(byteValue)
		}
		number[group] = u32(chunk % 100_000)
	}
	return number
}

// "12345 67890 ..." in ASCII; string(text[:]) is the display form.
formatSafetyNumber :: proc(number: SafetyNumber) -> [SAFETY_NUMBER_TEXT_SIZE]u8 {
	text: [SAFETY_NUMBER_TEXT_SIZE]u8
	offset := 0
	for group, groupIndex in number {
		if groupIndex > 0 {
			text[offset] = ' '
			offset += 1
		}
		value := group
		for digit := SAFETY_NUMBER_GROUP_DIGITS - 1; digit >= 0; digit -= 1 {
			text[offset + digit] = '0' + u8(value % 10)
			value /= 10
		}
		offset += SAFETY_NUMBER_GROUP_DIGITS
	}
	return text
}

// ---------------------------------------------------------------------------------------------
// The member log (design 6.2).

RoomLogAction :: enum u8 {
	Create        = 1,
	Add           = 2,
	Remove        = 3,
	AddManager    = 4,
	RemoveManager = 5,
	Leave         = 6,
	SetAccess     = 7,
	// Format 2 only (common/room_log_devices.odin), written by the server.
	SetDevices    = 8,
}

// The log's own wire values. They follow the schema numbers of design 9.2 (1 Public, 2 Member
// invite, 3 Admin invite; 1 From join, 2 Full), but an encrypted room is never Public.
RoomLogAccess :: enum u8 {
	MemberInvite = 2,
	AdminInvite  = 3,
}

RoomLogHistoryVisibility :: enum u8 {
	FromJoin = 1,
	Full     = 2,
}

RoomLogManager :: struct {
	userID:      int,
	identityKey: IdentityPublicKeyBytes,
}

// Create and SetAccess only. On SetAccess, historyVisibility repeats the room's (it never
// changes), creatorJoins is false and managers is empty.
RoomLogSettings :: struct {
	access:            RoomLogAccess,
	historyVisibility: RoomLogHistoryVisibility,
	creatorJoins:      bool,
	// Borrowed: the caller's slice when encoding, the decoder's buffer when decoding.
	managers:          []RoomLogManager,
}

RoomLogEntry :: struct {
	roomID:            int,
	version:           int,
	prevHash:          RoomLogHash,
	action:            RoomLogAction,
	targetUserID:      int,
	targetIdentityKey: IdentityPublicKeyBytes,
	actorUserID:       int, // 0 for a server removal
	actorIdentityKey:  IdentityPublicKeyBytes, // zeros for a server removal
	createdAt:         u64, // Unix seconds
	settings:          RoomLogSettings, // read only for Create and SetAccess
	signature:         SignatureBytes, // zeros for a server removal
}

// The head a client keeps per room in its key store. version 0 means none.
RoomLogHead :: struct {
	version: int,
	hash:    RoomLogHash,
}

RoomLogError :: enum u8 {
	None,
	// Encoding.
	BufferTooSmall,
	TooLarge, // over ROOM_LOG_ENTRY_MAX_BYTES
	Truncated,
	TrailingBytes,
	UnsupportedFormat,
	UnknownAction,
	BadRoomID, // not positive
	BadVersion, // below 1
	BadUserID, // a negative actor, a non-positive target or manager
	BadTarget, // SetAccess with a target, or another action without one
	BadSettings, // settings on the wrong action, missing, or with fields their action forbids
	BadAccess,
	BadHistoryVisibility,
	TooManyManagers,
	DuplicateManager,
	BadSigningKey, // signRoomLogEntry: the private key does not decode
	// Replay.
	WrongRoom,
	VersionNotNext, // version is not the head's plus one
	BadPrevHash,
	FirstEntryNotCreate,
	UnexpectedCreate, // a Create after version 1
	Unsigned, // an action that needs a signature has actor 0
	MalformedUnsigned, // a server entry with an actor key or a signature
	BadActorKey, // the actor's identity key is not a valid Ed25519 key
	BadSignature,
	PinMismatch, // a named identity key differs from the client's pin
	IdentityKeyMismatch, // the log names one user with two identity keys
	CreatorNotTarget, // Create's target is not its actor
	CreatorNotManager, // Create does not name its creator as a manager
	NotAuthorized, // the actor may not make this change
	AlreadyMember,
	NotMember,
	AlreadyManager,
	NotManager,
	LastManager, // removing the last manager while the room has members
	RoomFull, // an Add past ENCRYPTED_ROOM_MEMBERS_MAX
	LeaveNotSelf, // a Leave signed by someone other than its target
	HistoryVisibilityChanged, // a SetAccess with another history visibility
	EmptyLog,
	Fork, // the entry at the known head's version has another hash
	Rollback, // the log ends before the known head
	// Protocol 33 (#195): a server RemoveManager whose target is still a member (the server
	// removes the member first).
	ManagerStillMember,
	// Format 2, several devices per account (common/room_log_devices.odin, #86, protocol 55).
	FormatNotAllowed, // a format 1 entry after the first one of format 2
	BadListNames, // more than DEVICE_LISTS_NAMED_MAX names, or not in ascending order
	BadTargetList, // a list where none belongs, none where one must be, or two for the creator
	SignedSetDevices, // only the server writes SetDevices
	NoListAllowed, // an entry that names no list, signed by another key than the account key
	UnknownDevice, // the signing device is on no list that the log names for the actor
	RemovedDevice, // a list that the log names removes the signing device
	UnknownList, // the caller has no list with a hash the entry names: fetch it and try again
	BadList, // the list is not a valid one of the account the entry names it for
	NoDeviceChange, // a SetDevices whose list has no device and no removal that the log lacks
}

ROOM_LOG_ENTRY_FORMAT :: u8(1)
// Everything up to and including the hasSettings byte.
ROOM_LOG_ENTRY_FIXED_SIZE :: 1 + 8 + 8 + ROOM_LOG_HASH_SIZE + 1 + 8 +
	AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 1
ROOM_LOG_SETTINGS_FIXED_SIZE :: 1 + 1 + 1 + 2
ROOM_LOG_MANAGER_SIZE :: 8 + AUTH_IDENTITY_PUBLIC_KEY_SIZE
ROOM_LOG_ENTRY_MIN_BYTES :: ROOM_LOG_ENTRY_FIXED_SIZE + AUTH_SIGNATURE_SIZE
ROOM_LOG_ENTRY_MAX_BYTES :: ROOM_LOG_ENTRY_FIXED_SIZE + ROOM_LOG_SETTINGS_FIXED_SIZE +
	ROOM_LOG_MANAGERS_MAX * ROOM_LOG_MANAGER_SIZE + AUTH_SIGNATURE_SIZE

roomLogActionHasSettings :: proc(action: RoomLogAction) -> bool {
	return action == .Create || action == .SetAccess
}

roomLogEntrySize :: proc(entry: RoomLogEntry) -> int {
	size := ROOM_LOG_ENTRY_MIN_BYTES
	if roomLogActionHasSettings(entry.action) {
		size += ROOM_LOG_SETTINGS_FIXED_SIZE + len(entry.settings.managers) * ROOM_LOG_MANAGER_SIZE
	}
	return size
}

// Writes entry, signature included as it stands, into dst. Refuses an entry that the decoder
// would refuse, so nothing malformed can be produced. The server writes its own unsigned Remove
// and RemoveManager with this (actor 0, zero key, zero signature).
encodeRoomLogEntry :: proc(entry: RoomLogEntry, dst: []u8) -> (n: int, err: RoomLogError) {
	checkRoomLogEntryShape(entry) or_return
	total := roomLogEntrySize(entry)
	if len(dst) < total {
		return 0, .BufferTooSmall
	}
	writeRoomLogEntryUnsigned(entry, dst[:total])
	signature := entry.signature
	copy(dst[total - AUTH_SIGNATURE_SIZE:total], signature[:])
	return total, .None
}

// Sets entry.actorIdentityKey to the key of actorIdentityPrivateKey and entry.signature to that
// key's signature over "haychat-room-log-v1" || serverIdentityPublicKey || the entry's bytes
// before the signature. The caller sets every other field (actorUserID included) first.
signRoomLogEntry :: proc(
	entry: ^RoomLogEntry,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	actorIdentityPrivateKey: IdentityPrivateKeyBytes,
) -> RoomLogError {
	actorKey, ok := identityPublicKeyFromPrivateKey(actorIdentityPrivateKey)
	if !ok {
		return .BadSigningKey
	}
	entry.actorIdentityKey = actorKey
	checkRoomLogEntryShape(entry^) or_return
	if entry.actorUserID == 0 {
		return .Unsigned
	}
	buffer: [ROOM_LOG_ENTRY_MAX_BYTES]u8
	total := roomLogEntrySize(entry^)
	writeRoomLogEntryUnsigned(entry^, buffer[:total])
	serverKey := serverIdentityPublicKey
	signature, signOK := signWithDomain(
		actorIdentityPrivateKey,
		ROOM_LOG_SIGNATURE_DOMAIN,
		serverKey[:],
		buffer[:total - AUTH_SIGNATURE_SIZE],
	)
	if !signOK {
		return .BadSigningKey
	}
	entry.signature = signature
	return .None
}

// Decodes an entry's structure. managers receives Create's manager list
// (ROOM_LOG_MANAGERS_MAX entries always suffice) and entry.settings.managers is a slice of it.
// Verifies no signature: replay does that.
decodeRoomLogEntry :: proc(
	data: []u8,
	managers: []RoomLogManager,
) -> (
	entry: RoomLogEntry,
	err: RoomLogError,
) {
	if len(data) > ROOM_LOG_ENTRY_MAX_BYTES {
		return {}, .TooLarge
	}
	if len(data) < ROOM_LOG_ENTRY_MIN_BYTES {
		return {}, .Truncated
	}
	if data[0] != ROOM_LOG_ENTRY_FORMAT {
		return {}, .UnsupportedFormat
	}
	reader := e2eeReader(data[:len(data) - AUTH_SIGNATURE_SIZE])
	reader.offset = 1
	entry.roomID = e2eeReadInt(&reader)
	entry.version = e2eeReadInt(&reader)
	copy(entry.prevHash[:], e2eeReadBytes(&reader, ROOM_LOG_HASH_SIZE))
	actionByte := e2eeReadU8(&reader)
	if actionByte < u8(RoomLogAction.Create) || actionByte > u8(RoomLogAction.SetAccess) {
		return {}, .UnknownAction
	}
	entry.action = RoomLogAction(actionByte)
	entry.targetUserID = e2eeReadInt(&reader)
	copy(entry.targetIdentityKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	entry.actorUserID = e2eeReadInt(&reader)
	copy(entry.actorIdentityKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	entry.createdAt = e2eeReadU64(&reader)
	hasSettings := e2eeReadU8(&reader)
	if hasSettings > 1 || (hasSettings == 1) != roomLogActionHasSettings(entry.action) {
		return {}, .BadSettings
	}
	if hasSettings == 1 {
		settingsBytes := e2eeReadBytes(&reader, ROOM_LOG_SETTINGS_FIXED_SIZE)
		if reader.failed {
			return {}, .Truncated
		}
		if settingsBytes[0] != u8(RoomLogAccess.MemberInvite) &&
		   settingsBytes[0] != u8(RoomLogAccess.AdminInvite) {
			return {}, .BadAccess
		}
		if settingsBytes[1] != u8(RoomLogHistoryVisibility.FromJoin) &&
		   settingsBytes[1] != u8(RoomLogHistoryVisibility.Full) {
			return {}, .BadHistoryVisibility
		}
		if settingsBytes[2] > 1 {
			return {}, .BadSettings
		}
		entry.settings.access = RoomLogAccess(settingsBytes[0])
		entry.settings.historyVisibility = RoomLogHistoryVisibility(settingsBytes[1])
		entry.settings.creatorJoins = settingsBytes[2] == 1
		managerCount := int(endian.unchecked_get_u16le(settingsBytes[3:5]))
		if managerCount > ROOM_LOG_MANAGERS_MAX {
			return {}, .TooManyManagers
		}
		if managerCount > len(managers) {
			return {}, .BufferTooSmall
		}
		for index in 0 ..< managerCount {
			managers[index].userID = e2eeReadInt(&reader)
			copy(
				managers[index].identityKey[:],
				e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE),
			)
		}
		entry.settings.managers = managers[:managerCount]
	}
	if reader.failed {
		return {}, .Truncated
	}
	if reader.offset != len(reader.data) {
		return {}, .TrailingBytes
	}
	copy(entry.signature[:], data[len(data) - AUTH_SIGNATURE_SIZE:])
	checkRoomLogEntryShape(entry) or_return
	return entry, .None
}

// SHA-256 over the entry's full bytes, signature included: the next entry's prevHash.
hashRoomLogEntry :: proc(data: []u8) -> RoomLogHash {
	return RoomLogHash(hashBytes(data))
}

// Looks up the client's pin for userID. pinned is false when the client has no pin, which is a
// first use: replay accepts the key the log names and reports it in RoomLogState.identities,
// and the caller pins it after the replay succeeds. A lookup must not change pins itself.
RoomLogPinLookup :: #type proc(userData: rawptr, userID: int) -> (
	identityKey: IdentityPublicKeyBytes,
	pinned: bool,
)

RoomLogContext :: struct {
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	lookupPin:               RoomLogPinLookup, // nil: no pins (every key is a first use)
	pinUserData:             rawptr,
}

// The state a verified log proves. Free it with RoomLogState_deinit.
RoomLogState :: struct {
	roomID:            int,
	version:           int, // the head's version: the room's current epoch; 0 before Create
	headHash:          RoomLogHash,
	access:            RoomLogAccess,
	historyVisibility: RoomLogHistoryVisibility,
	members:           map[int]IdentityPublicKeyBytes,
	managers:          map[int]IdentityPublicKeyBytes,
	// Every user the log has named (target, actor or manager) with the key it named. The caller
	// pins the ones it had no pin for.
	identities:        map[int]IdentityPublicKeyBytes,
}

RoomLogState_init :: proc(roomID: int, allocator := context.allocator) -> RoomLogState {
	return RoomLogState {
		roomID = roomID,
		members = make(map[int]IdentityPublicKeyBytes, allocator),
		managers = make(map[int]IdentityPublicKeyBytes, allocator),
		identities = make(map[int]IdentityPublicKeyBytes, allocator),
	}
}

RoomLogState_deinit :: proc(state: ^RoomLogState) {
	delete(state.members)
	delete(state.managers)
	delete(state.identities)
	state^ = {}
}

RoomLogState_head :: proc(state: RoomLogState) -> RoomLogHead {
	return RoomLogHead{version = state.version, hash = state.headHash}
}

RoomLogState_isMember :: proc(state: RoomLogState, userID: int) -> bool {
	return userID in state.members
}

RoomLogState_isManager :: proc(state: RoomLogState, userID: int) -> bool {
	return userID in state.managers
}

// Checks that data is the valid next entry for state without changing state, and returns it
// decoded (settings.managers is cleared: it pointed into a buffer of this procedure; the
// managers are in the state after RoomLogState_apply). A client can run it on an entry before
// sending it, and the server on an entry before storing it.
RoomLogState_validate :: proc(
	state: ^RoomLogState,
	data: []u8,
	ctx: RoomLogContext,
) -> (
	entry: RoomLogEntry,
	err: RoomLogError,
) {
	managers: [ROOM_LOG_MANAGERS_MAX]RoomLogManager
	entry = validateRoomLogEntry(state, data, ctx, managers[:]) or_return
	entry.settings.managers = nil
	return entry, .None
}

// Validates data as the next entry and applies it. On failure state is unchanged. A live entry
// whose version is the head's own is a duplicate when hashRoomLogEntry(data) == state.headHash
// and a fork otherwise; this procedure refuses both with VersionNotNext.
RoomLogState_apply :: proc(
	state: ^RoomLogState,
	data: []u8,
	ctx: RoomLogContext,
) -> (
	entry: RoomLogEntry,
	err: RoomLogError,
) {
	managers: [ROOM_LOG_MANAGERS_MAX]RoomLogManager
	entry = validateRoomLogEntry(state, data, ctx, managers[:]) or_return
	RoomLogState_commit(state, entry, hashRoomLogEntry(data))
	entry.settings.managers = nil
	return entry, .None
}

// What a validated entry with this hash changes. The same for both formats.
@(private)
RoomLogState_commit :: proc(state: ^RoomLogState, entry: RoomLogEntry, hash: RoomLogHash) {
	switch entry.action {
	case .Create:
		state.access = entry.settings.access
		state.historyVisibility = entry.settings.historyVisibility
		for manager in entry.settings.managers {
			state.managers[manager.userID] = manager.identityKey
			state.identities[manager.userID] = manager.identityKey
		}
		if entry.settings.creatorJoins {
			state.members[entry.actorUserID] = entry.actorIdentityKey
		}
	case .Add:
		state.members[entry.targetUserID] = entry.targetIdentityKey
	case .Remove, .Leave:
		delete_key(&state.members, entry.targetUserID)
	case .AddManager:
		state.managers[entry.targetUserID] = entry.targetIdentityKey
	case .RemoveManager:
		delete_key(&state.managers, entry.targetUserID)
	case .SetAccess:
		state.access = entry.settings.access
	case .SetDevices:
		// It changes only what RoomLogDeviceState adds.
	}
	if entry.targetUserID != 0 {
		state.identities[entry.targetUserID] = entry.targetIdentityKey
	}
	if entry.actorUserID != 0 {
		state.identities[entry.actorUserID] = entry.actorIdentityKey
	}
	state.version = entry.version
	state.headHash = hash
}

// Replays a whole log (every entry from version 1, in order) and returns the state it proves.
// With knownHead (the head verified earlier, from the key store), a log whose entry at that
// version has another hash is a Fork and a log that ends before it is a Rollback. On failure the
// state is freed and failedIndex names the entry (len(entries) for a Rollback).
replayRoomLog :: proc(
	roomID: int,
	entries: [][]u8,
	ctx: RoomLogContext,
	knownHead := RoomLogHead{},
	allocator := context.allocator,
) -> (
	state: RoomLogState,
	err: RoomLogError,
	failedIndex: int,
) {
	if len(entries) == 0 {
		return {}, .EmptyLog, 0
	}
	state = RoomLogState_init(roomID, allocator)
	for data, index in entries {
		if _, applyErr := RoomLogState_apply(&state, data, ctx); applyErr != .None {
			RoomLogState_deinit(&state)
			return {}, applyErr, index
		}
		if knownHead.version > 0 &&
		   state.version == knownHead.version &&
		   state.headHash != knownHead.hash {
			RoomLogState_deinit(&state)
			return {}, .Fork, index
		}
	}
	if knownHead.version > state.version {
		RoomLogState_deinit(&state)
		return {}, .Rollback, len(entries)
	}
	return state, .None, 0
}

@(private)
validateRoomLogEntry :: proc(
	state: ^RoomLogState,
	data: []u8,
	ctx: RoomLogContext,
	managers: []RoomLogManager,
) -> (
	entry: RoomLogEntry,
	err: RoomLogError,
) {
	entry = decodeRoomLogEntry(data, managers) or_return
	checkRoomLogEntryPosition(state, entry) or_return

	// The signature. Only a Remove or (protocol 33, #195) a RemoveManager may be unsigned: the
	// server's own entry, which carries no actor at all.
	zeroKey: IdentityPublicKeyBytes
	zeroSignature: SignatureBytes
	signed := entry.actorUserID != 0
	if !signed {
		if entry.action != .Remove && entry.action != .RemoveManager {
			return {}, .Unsigned
		}
		if entry.actorIdentityKey != zeroKey || entry.signature != zeroSignature {
			return {}, .MalformedUnsigned
		}
	} else {
		serverKey := ctx.serverIdentityPublicKey
		#partial switch verifyWithDomain(
			entry.actorIdentityKey,
			ROOM_LOG_SIGNATURE_DOMAIN,
			serverKey[:],
			data[:len(data) - AUTH_SIGNATURE_SIZE],
			entry.signature,
		) {
		case .None:
		case .BadSenderKey:
			return {}, .BadActorKey
		case:
			return {}, .BadSignature
		}
	}

	checkRoomLogEntryNames(state, entry, ctx) or_return
	checkRoomLogEntryRules(state, entry) or_return
	return entry, .None
}

// The checks below do not depend on the entry's format: room_log_devices.odin uses them for
// format 2 as well.

// The entry is the next one of this room's log.
@(private)
checkRoomLogEntryPosition :: proc(state: ^RoomLogState, entry: RoomLogEntry) -> RoomLogError {
	if entry.roomID != state.roomID {
		return .WrongRoom
	}
	if entry.version != state.version + 1 {
		return .VersionNotNext
	}
	if entry.prevHash != state.headHash {
		return .BadPrevHash
	}
	if state.version == 0 && entry.action != .Create {
		return .FirstEntryNotCreate
	}
	if state.version > 0 && entry.action == .Create {
		return .UnexpectedCreate
	}
	return .None
}

@(private)
checkRoomLogEntryNames :: proc(
	state: ^RoomLogState,
	entry: RoomLogEntry,
	ctx: RoomLogContext,
) -> RoomLogError {
	// Every identity key the entry names must agree with the log so far, with the client's pins
	// and with the entry's other mentions of the same user.
	named: [ROOM_LOG_MANAGERS_MAX + 2]RoomLogManager
	namedCount := 0
	if entry.actorUserID != 0 {
		named[namedCount] = {entry.actorUserID, entry.actorIdentityKey}
		namedCount += 1
	}
	if entry.targetUserID != 0 {
		named[namedCount] = {entry.targetUserID, entry.targetIdentityKey}
		namedCount += 1
	}
	if entry.action == .Create {
		for manager in entry.settings.managers {
			named[namedCount] = manager
			namedCount += 1
		}
	}
	for mention, index in named[:namedCount] {
		for earlier in named[:index] {
			if earlier.userID == mention.userID && earlier.identityKey != mention.identityKey {
				return .IdentityKeyMismatch
			}
		}
		if known, found := state.identities[mention.userID]; found {
			if known != mention.identityKey {
				return .IdentityKeyMismatch
			}
		}
		if ctx.lookupPin != nil {
			pin, pinned := ctx.lookupPin(ctx.pinUserData, mention.userID)
			if pinned && pin != mention.identityKey {
				return .PinMismatch
			}
		}
	}
	return .None
}

// Who may do what.
@(private)
checkRoomLogEntryRules :: proc(state: ^RoomLogState, entry: RoomLogEntry) -> RoomLogError {
	signed := entry.actorUserID != 0
	actorIsManager := signed && entry.actorUserID in state.managers
	actorIsMember := signed && entry.actorUserID in state.members
	switch entry.action {
	case .Create:
		if entry.targetUserID != entry.actorUserID {
			return .CreatorNotTarget
		}
		creatorListed := false
		for manager in entry.settings.managers {
			if manager.userID == entry.actorUserID {
				creatorListed = true
			}
		}
		if !creatorListed {
			return .CreatorNotManager
		}
	case .Add:
		if entry.targetUserID in state.members {
			return .AlreadyMember
		}
		if !actorIsManager && !(state.access == .MemberInvite && actorIsMember) {
			return .NotAuthorized
		}
		if len(state.members) >= ENCRYPTED_ROOM_MEMBERS_MAX {
			return .RoomFull
		}
	case .Remove:
		if signed && !actorIsManager {
			return .NotAuthorized
		}
		if entry.targetUserID not_in state.members {
			return .NotMember
		}
	case .AddManager:
		if !actorIsManager {
			return .NotAuthorized
		}
		if entry.targetUserID in state.managers {
			return .AlreadyManager
		}
		if len(state.managers) >= ROOM_LOG_MANAGERS_MAX {
			return .TooManyManagers
		}
	case .RemoveManager:
		if signed && !actorIsManager {
			return .NotAuthorized
		}
		if entry.targetUserID not_in state.managers {
			return .NotManager
		}
		if !signed {
			// Protocol 33 (#195): the server's RemoveManager (a ban) only of an account it has
			// already removed as a member, so a demotion is never quieter than a removal. It
			// may leave the room with no manager: nothing can then add members (Admin invite),
			// change the managers or the access, and members still talk.
			if entry.targetUserID in state.members {
				return .ManagerStillMember
			}
		} else if len(state.managers) == 1 && len(state.members) > 0 {
			return .LastManager
		}
	case .Leave:
		if entry.actorUserID != entry.targetUserID {
			return .LeaveNotSelf
		}
		if entry.targetUserID not_in state.members {
			return .NotMember
		}
	case .SetAccess:
		if !actorIsManager {
			return .NotAuthorized
		}
		if entry.settings.historyVisibility != state.historyVisibility {
			return .HistoryVisibilityChanged
		}
	case .SetDevices:
		if signed {
			return .SignedSetDevices
		}
		if entry.targetUserID not_in state.members && entry.targetUserID not_in state.managers {
			return .NotMember
		}
	}
	return .None
}

// The structural rules shared by the encoder and the decoder.
@(private)
checkRoomLogEntryShape :: proc(entry: RoomLogEntry) -> RoomLogError {
	if entry.action < .Create || entry.action > .SetDevices {
		return .UnknownAction
	}
	if entry.roomID <= 0 {
		return .BadRoomID
	}
	if entry.version < 1 {
		return .BadVersion
	}
	if entry.actorUserID < 0 {
		return .BadUserID
	}
	zeroKey: IdentityPublicKeyBytes
	if entry.action == .SetAccess {
		if entry.targetUserID != 0 || entry.targetIdentityKey != zeroKey {
			return .BadTarget
		}
	} else if entry.targetUserID == 0 {
		return .BadTarget
	} else if entry.targetUserID < 0 {
		return .BadUserID
	}
	if !roomLogActionHasSettings(entry.action) {
		return .None
	}
	settings := entry.settings
	if settings.access != .MemberInvite && settings.access != .AdminInvite {
		return .BadAccess
	}
	if settings.historyVisibility != .FromJoin && settings.historyVisibility != .Full {
		return .BadHistoryVisibility
	}
	if len(settings.managers) > ROOM_LOG_MANAGERS_MAX {
		return .TooManyManagers
	}
	if entry.action == .SetAccess {
		if settings.creatorJoins || len(settings.managers) != 0 {
			return .BadSettings
		}
		return .None
	}
	if len(settings.managers) == 0 {
		return .BadSettings
	}
	for manager, index in settings.managers {
		if manager.userID <= 0 {
			return .BadUserID
		}
		for other in settings.managers[:index] {
			if other.userID == manager.userID {
				return .DuplicateManager
			}
		}
	}
	return .None
}

// Writes every field but the signature, and zeros in its place. out is exactly the entry size.
@(private = "file")
writeRoomLogEntryUnsigned :: proc(entry: RoomLogEntry, out: []u8) {
	entry := entry
	writer := e2eeWriter(out)
	e2eeWriteU8(&writer, ROOM_LOG_ENTRY_FORMAT)
	e2eeWriteInt(&writer, entry.roomID)
	e2eeWriteInt(&writer, entry.version)
	e2eeWriteBytes(&writer, entry.prevHash[:])
	e2eeWriteU8(&writer, u8(entry.action))
	e2eeWriteInt(&writer, entry.targetUserID)
	e2eeWriteBytes(&writer, entry.targetIdentityKey[:])
	e2eeWriteInt(&writer, entry.actorUserID)
	e2eeWriteBytes(&writer, entry.actorIdentityKey[:])
	e2eeWriteU64(&writer, entry.createdAt)
	if roomLogActionHasSettings(entry.action) {
		e2eeWriteU8(&writer, 1)
		e2eeWriteU8(&writer, u8(entry.settings.access))
		e2eeWriteU8(&writer, u8(entry.settings.historyVisibility))
		e2eeWriteU8(&writer, entry.settings.creatorJoins ? 1 : 0)
		e2eeWriteU16(&writer, u16(len(entry.settings.managers)))
		for manager in entry.settings.managers {
			manager := manager
			e2eeWriteInt(&writer, manager.userID)
			e2eeWriteBytes(&writer, manager.identityKey[:])
		}
	} else {
		e2eeWriteU8(&writer, 0)
	}
	for index in writer.offset ..< len(out) {
		out[index] = 0
	}
	assert(writer.offset + AUTH_SIGNATURE_SIZE == len(out), "room log entry size mismatch")
}

// ---------------------------------------------------------------------------------------------
// Internals.

@(private = "file")
envelopeKindIsValid :: proc(kind: u8) -> bool {
	return kind >= u8(EnvelopeKind.DirectMessage) && kind <= u8(EnvelopeKind.OwnDevice)
}

@(private = "file")
ciphertextLengthIsValid :: proc(length: int) -> bool {
	padded := length - E2EE_TAG_SIZE
	return padded >= E2EE_PADDING_BLOCK && padded % E2EE_PADDING_BLOCK == 0
}

@(private = "file")
envelopeWrapUserID :: proc(wraps: []u8, index: int) -> int {
	start := index * KEY_WRAP_SIZE
	return int(i64(endian.unchecked_get_u64le(wraps[start:start + 8])))
}

@(private = "file")
checkDirectMessageWraps :: proc(
	envelope: SealedEnvelope,
	aadFields: DirectMessageAADFields,
) -> E2EEError {
	if aadFields.senderUserID == aadFields.recipientUserID {
		return .WrongRecipients
	}
	// Version 3 may have several wraps for one account, one per key; nobody else has any.
	if envelope.version != SEALED_ENVELOPE_V3_VERSION && envelope.wrapCount != 2 {
		return .WrongRecipients
	}
	for index in 0 ..< envelope.wrapCount {
		userID := SealedEnvelope_recipientUserID(envelope, index)
		if userID != aadFields.senderUserID && userID != aadFields.recipientUserID {
			return .WrongRecipients
		}
	}
	hasSender := SealedEnvelope_hasRecipient(envelope, aadFields.senderUserID)
	hasRecipient := SealedEnvelope_hasRecipient(envelope, aadFields.recipientUserID)
	if !hasSender || !hasRecipient {
		return .WrongRecipients
	}
	return .None
}

@(private = "file")
checkSenderKeyDistribution :: proc(distribution: SenderKeyDistribution) -> E2EEError {
	if distribution.roomID <= 0 {
		return .BadRoomID
	}
	if distribution.epoch <= 0 {
		return .BadEpoch
	}
	if distribution.startIndex >= SENDER_CHAIN_MAX_MESSAGES {
		return .BadIndex
	}
	return .None
}

@(private = "file")
checkRoomKeyForwardFields :: proc(fields: RoomKeyForwardAADFields) -> E2EEError {
	if fields.roomID <= 0 {
		return .BadRoomID
	}
	if fields.epoch <= 0 {
		return .BadEpoch
	}
	if fields.senderUserID <= 0 {
		return .BadSenderUserID
	}
	if fields.forwarderUserID <= 0 || fields.forwarderUserID == fields.senderUserID {
		return .BadForwarderUserID
	}
	if fields.recipientUserID <= 0 {
		return .BadRecipientUserID
	}
	// To another device of the forwarder's own account since protocol 55, whose envelopes name one.
	if fields.recipientUserID == fields.forwarderUserID && fields.binding == {} {
		return .DuplicateRecipient
	}
	return .None
}

@(private = "file")
checkRoomMessageInputs :: proc(
	roomContext: RoomMessageContext,
	header: RoomMessageHeader,
) -> E2EEError {
	if roomContext.roomID <= 0 {
		return .BadRoomID
	}
	if roomContext.senderUserID <= 0 {
		return .BadSenderUserID
	}
	if header.epoch <= 0 {
		return .BadEpoch
	}
	if header.index >= SENDER_CHAIN_MAX_MESSAGES {
		return .BadIndex
	}
	return .None
}

@(private = "file")
directMessageContentIsValid :: proc(content: string) -> bool {
	if len(content) == 0 || len(content) > CHAT_MESSAGE_MAX_BYTES {
		return false
	}
	return utf8.valid_string(content)
}

@(private = "file")
makePlaintextDirectMessagePrefix :: proc(
	fields: PlaintextDirectMessageFields,
) -> [PLAINTEXT_DIRECT_MESSAGE_FIELDS_SIZE]u8 {
	fields := fields
	prefix: [PLAINTEXT_DIRECT_MESSAGE_FIELDS_SIZE]u8
	writer := e2eeWriter(prefix[:])
	e2eeWriteBytes(&writer, fields.serverIdentityPublicKey[:])
	e2eeWriteInt(&writer, fields.senderUserID)
	e2eeWriteInt(&writer, fields.recipientUserID)
	e2eeWriteBytes(&writer, fields.clientMessageID[:])
	return prefix
}

// wrapKey_R = HKDF-SHA256(ikm = X25519(ephemeralPrivate, R), salt = ephemeralPublic || R,
// info = "haychat-e2ee-wrap-v1" || kind || AAD), and wrapped = XChaCha20-Poly1305(wrapKey_R,
// 0^24, K) with no AAD. False for a recipient key of small order.
@(private = "file")
envelopeWrapKey :: proc(
	kind: EnvelopeKind,
	aad: []u8,
	ephemeralPrivateKey: EncryptionPrivateKeyBytes,
	ephemeralPublicKey: EncryptionPublicKeyBytes,
	recipientPublicKey: EncryptionPublicKeyBytes,
	messageKey: MessageKey,
	wrapped: []u8,
) -> bool {
	ephemeralPrivateKey := ephemeralPrivateKey
	recipientPublicKey := recipientPublicKey
	messageKey := messageKey
	defer crypto.zero_explicit(&ephemeralPrivateKey, size_of(ephemeralPrivateKey))
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	sharedSecret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8
	defer crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
	x25519.scalarmult(sharedSecret[:], ephemeralPrivateKey[:], recipientPublicKey[:])
	if crypto.is_zero_constant_time(sharedSecret[:]) == 1 {
		return false
	}
	wrapKey := deriveEnvelopeWrapKey(
		sharedSecret,
		ephemeralPublicKey,
		recipientPublicKey,
		kind,
		aad,
	)
	defer crypto.zero_explicit(&wrapKey, size_of(wrapKey))
	zeroNonce: E2EENonce
	e2eeSeal(
		wrapKey[:],
		zeroNonce,
		nil,
		wrapped[:E2EE_KEY_SIZE],
		wrapped[E2EE_KEY_SIZE:KEY_WRAP_WRAPPED_KEY_SIZE],
		messageKey[:],
	)
	return true
}

@(private = "file")
unwrapEnvelopeKey :: proc(
	envelope: SealedEnvelope,
	wrap: KeyWrap,
	aad: []u8,
	recipientKeyPair: EncryptionKeyPair,
	messageKey: ^MessageKey,
) -> E2EEError {
	recipientKeyPair := recipientKeyPair
	wrap := wrap
	defer EncryptionKeyPair_wipe(&recipientKeyPair)
	ephemeralKey := envelope.ephemeralKey
	sharedSecret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8
	defer crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
	x25519.scalarmult(sharedSecret[:], recipientKeyPair.privateKey[:], ephemeralKey[:])
	if crypto.is_zero_constant_time(sharedSecret[:]) == 1 {
		return .BadEphemeralKey
	}
	wrapKey := deriveEnvelopeWrapKey(
		sharedSecret,
		envelope.ephemeralKey,
		recipientKeyPair.publicKey,
		envelope.kind,
		aad,
	)
	defer crypto.zero_explicit(&wrapKey, size_of(wrapKey))
	zeroNonce: E2EENonce
	if !e2eeOpen(
		wrapKey[:],
		zeroNonce,
		nil,
		wrap.wrappedKey[:E2EE_KEY_SIZE],
		wrap.wrappedKey[E2EE_KEY_SIZE:],
		messageKey^[:],
	) {
		return .BadWrap
	}
	return .None
}

@(private)
deriveEnvelopeWrapKey :: proc(
	sharedSecret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8,
	ephemeralPublicKey: EncryptionPublicKeyBytes,
	recipientPublicKey: EncryptionPublicKeyBytes,
	kind: EnvelopeKind,
	aad: []u8,
) -> [E2EE_KEY_SIZE]u8 {
	sharedSecret := sharedSecret
	ephemeralPublicKey := ephemeralPublicKey
	recipientPublicKey := recipientPublicKey
	defer crypto.zero_explicit(&sharedSecret, size_of(sharedSecret))
	salt: [2 * ENCRYPTION_PUBLIC_KEY_SIZE]u8
	copy(salt[:ENCRYPTION_PUBLIC_KEY_SIZE], ephemeralPublicKey[:])
	copy(salt[ENCRYPTION_PUBLIC_KEY_SIZE:], recipientPublicKey[:])
	info: [len(ENVELOPE_WRAP_INFO) + 1 + E2EE_AAD_MAX_BYTES]u8
	assert(len(aad) <= E2EE_AAD_MAX_BYTES, "envelope AAD too long")
	writer := e2eeWriter(info[:])
	e2eeWriteString(&writer, ENVELOPE_WRAP_INFO)
	e2eeWriteU8(&writer, u8(kind))
	e2eeWriteBytes(&writer, aad)
	wrapKey: [E2EE_KEY_SIZE]u8
	hkdf.extract_and_expand(.SHA256, salt[:], sharedSecret[:], info[:writer.offset], wrapKey[:])
	return wrapKey
}

// XChaCha20-Poly1305 seal of plaintext into ciphertext (same length; may alias exactly).
@(private = "file")
e2eeSeal :: proc(
	key: []u8,
	nonce: E2EENonce,
	aad: []u8,
	ciphertext: []u8,
	tag: []u8,
	plaintext: []u8,
) {
	nonce := nonce
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key)
	defer chacha20poly1305.reset(&ctx)
	chacha20poly1305.seal(&ctx, ciphertext, tag, nonce[:], aad, plaintext)
}

// XChaCha20-Poly1305 open of ciphertext into plaintext (same length; may alias exactly).
@(private = "file")
e2eeOpen :: proc(
	key: []u8,
	nonce: E2EENonce,
	aad: []u8,
	ciphertext: []u8,
	tag: []u8,
	plaintext: []u8,
) -> bool {
	nonce := nonce
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key)
	defer chacha20poly1305.reset(&ctx)
	return chacha20poly1305.open(&ctx, plaintext, nonce[:], aad, ciphertext, tag)
}

// The longest byte string any of these procedures signs: a domain, an AAD (or the server key,
// or a plaintext message's fields) and an envelope's bytes before the signature.
@(private = "file")
E2EE_SIGNED_BYTES_MAX :: 32 + E2EE_AAD_MAX_BYTES + SEALED_ENVELOPE_CORE_MAX_BYTES

@(private = "file")
signWithDomain :: proc(
	signingKey: SigningKey,
	domain: string,
	aad: []u8,
	body: []u8,
) -> (
	SignatureBytes,
	bool,
) {
	privateKey: IdentityPrivateKeyBytes
	switch by in signingKey {
	case IdentityPrivateKeyBytes:
		privateKey = by
	case MessageSigningKey:
		signed, ok := signWithDevice(
			by.privateKey,
			by.accountKey,
			by.lists,
			transmute([]u8)domain,
			aad,
			body,
		)
		return signed.signature, ok
	}
	buffer: [E2EE_SIGNED_BYTES_MAX]u8
	total := len(domain) + len(aad) + len(body)
	if total > len(buffer) {
		return {}, false
	}
	writer := e2eeWriter(buffer[:total])
	e2eeWriteString(&writer, domain)
	e2eeWriteBytes(&writer, aad)
	e2eeWriteBytes(&writer, body)
	return signBytes(privateKey, buffer[:total])
}

@(private = "file")
verifyWithDomain :: proc(
	signer: VerifyingKey,
	domain: string,
	aad: []u8,
	body: []u8,
	signature: SignatureBytes,
) -> E2EEError {
	publicKeyBytes: IdentityPublicKeyBytes
	switch by in signer {
	case IdentityPublicKeyBytes:
		publicKeyBytes = by
	case MessageSignerKey:
		lists := by.lists
		fits :=
			DeviceListNames_areValid(lists) &&
			verifyWithDeviceKey(
				by.deviceKey,
				by.accountKey,
				lists.names[:lists.count],
				signature,
				transmute([]u8)domain,
				aad,
				body,
			)
		return fits ? .None : .BadSignature
	}
	publicKey, ok := identityPublicKeyFromBytes(publicKeyBytes)
	if !ok {
		return .BadSenderKey
	}
	defer ed25519.public_key_clear(&publicKey)
	buffer: [E2EE_SIGNED_BYTES_MAX]u8
	total := len(domain) + len(aad) + len(body)
	if total > len(buffer) {
		return .TooLarge
	}
	writer := e2eeWriter(buffer[:total])
	e2eeWriteString(&writer, domain)
	e2eeWriteBytes(&writer, aad)
	e2eeWriteBytes(&writer, body)
	signatureCopy := signature
	if !ed25519.verify(&publicKey, buffer[:total], signatureCopy[:]) {
		return .BadSignature
	}
	return .None
}

@(private)
bytesCompare :: proc(a, b: []u8) -> int {
	for index in 0 ..< min(len(a), len(b)) {
		if a[index] != b[index] {
			return a[index] < b[index] ? -1 : 1
		}
	}
	return len(a) - len(b)
}

// A cursor over a buffer whose size the caller has already checked; writes are unchecked
// beyond the slice bounds check.
@(private)
E2EEWriter :: struct {
	buffer: []u8,
	offset: int,
}

@(private)
e2eeWriter :: proc(buffer: []u8) -> E2EEWriter {
	return E2EEWriter{buffer = buffer}
}

@(private)
e2eeWriteU8 :: proc(writer: ^E2EEWriter, value: u8) {
	writer.buffer[writer.offset] = value
	writer.offset += 1
}

@(private)
e2eeWriteU16 :: proc(writer: ^E2EEWriter, value: u16) {
	endian.unchecked_put_u16le(writer.buffer[writer.offset:writer.offset + 2], value)
	writer.offset += 2
}

@(private = "file")
e2eeWriteU32 :: proc(writer: ^E2EEWriter, value: u32) {
	endian.unchecked_put_u32le(writer.buffer[writer.offset:writer.offset + 4], value)
	writer.offset += 4
}

@(private)
e2eeWriteU64 :: proc(writer: ^E2EEWriter, value: u64) {
	endian.unchecked_put_u64le(writer.buffer[writer.offset:writer.offset + 8], value)
	writer.offset += 8
}

@(private)
e2eeWriteInt :: proc(writer: ^E2EEWriter, value: int) {
	e2eeWriteU64(writer, u64(i64(value)))
}

@(private)
e2eeWriteBytes :: proc(writer: ^E2EEWriter, bytes: []u8) {
	copy(writer.buffer[writer.offset:writer.offset + len(bytes)], bytes)
	writer.offset += len(bytes)
}

@(private)
e2eeWriteString :: proc(writer: ^E2EEWriter, text: string) {
	copy(writer.buffer[writer.offset:writer.offset + len(text)], text)
	writer.offset += len(text)
}

// A cursor that records a short read in failed and returns zeros from then on, so a decoder
// can read every field and check once.
@(private)
E2EEReader :: struct {
	data:   []u8,
	offset: int,
	failed: bool,
}

@(private = "file", rodata)
E2EE_READER_ZEROS: [64]u8

@(private)
e2eeReader :: proc(data: []u8) -> E2EEReader {
	return E2EEReader{data = data}
}

@(private)
e2eeReadBytes :: proc(reader: ^E2EEReader, count: int) -> []u8 {
	if reader.failed || len(reader.data) - reader.offset < count {
		reader.failed = true
		assert(count <= len(E2EE_READER_ZEROS), "e2ee reader field too long")
		return E2EE_READER_ZEROS[:count]
	}
	bytes := reader.data[reader.offset:reader.offset + count]
	reader.offset += count
	return bytes
}

@(private)
e2eeReadU8 :: proc(reader: ^E2EEReader) -> u8 {
	return e2eeReadBytes(reader, 1)[0]
}

@(private = "file")
e2eeReadU32 :: proc(reader: ^E2EEReader) -> u32 {
	return endian.unchecked_get_u32le(e2eeReadBytes(reader, 4))
}

@(private)
e2eeReadU64 :: proc(reader: ^E2EEReader) -> u64 {
	return endian.unchecked_get_u64le(e2eeReadBytes(reader, 8))
}

@(private)
e2eeReadInt :: proc(reader: ^E2EEReader) -> int {
	return int(i64(e2eeReadU64(reader)))
}
