package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// The per-server key store (e2ee-design.md 3.3): who this profile pinned on one server, and
// later (E2, E4) which conversations are encrypted and the room key material it holds.
//
// One file per server, keys/<server fingerprint>.json next to config.json (on Linux
// $XDG_CONFIG_HOME/haychat/keys/, on Windows %APPDATA%\haychat\keys\), mode 0600, written
// atomically (writeFileAtomically). The fingerprint is the server's pinned key's, so a server
// whose key changed and was trusted again gets a fresh store and its users are pinned again.
//
// Format 6, JSON (format 1 is the same without direct_conversations, rooms and room_chains
// entries, format 2 without rooms and room_chains, format 3 without room_chains, format 4
// without the users' kem_* fields, format 5 without cache_files; an older file loads as is and
// is written back as format 6, which an older build reads only read-only, so it never drops
// what it does not know):
//
//   {
//     "format": 6,
//     "server_public_key": "<hex identity key of the server>",
//     "users": [{"user_id": 2, "identity_public_key": "<hex>", "encryption_public_key": "<hex>",
//                "encryption_key_created_at": 1731600000, "kem_algorithm": 1,
//                "kem_public_key_sha256": "<hex SHA-256 of the ML-KEM key>",
//                "verified": false, "first_seen": 1731600000}],
//     "rooms": [{"room_id": 5, "log_version": 3, "log_head_hash": "<hex SHA-256>"}],
//     "room_chains": [{"room_id": 5, "epoch": 3, "sender_user_id": 2, "chain_id": "<hex 16>",
//                      "start_index": 0, "chain_key": "<hex 32>"}],
//     "direct_conversations": [{"peer_user_id": 2, "encrypted": true}],
//     "cache_files": [{"room_id": 5, "file_id": "<hex 16>", "last_sequence": 812,
//                      "erase_at": 1731600000, "ended_at": 1731600000}]
//   }
//
// cache_files (#85, docs/plan/2026-12-24-forward-secrecy.md 4.4) says of each conversation's
// message cache file (message_cache_file.odin) which file it is and how far it was flushed, since
// the file itself cannot show that its end is missing. It is brought up to date at most every 10
// seconds, always after the file's own fsync, so the file may be ahead of it. A direct
// conversation has peer_user_id in place of room_id. erase_at (Unix seconds) is when the first
// hidden message in the file is due to be erased, and ended_at when this profile learned that the
// account is not in the room any more; both are left out when there is nothing. A key backup does
// not have the list: the files it speaks of stay on this computer.
//
// room_chains (E4b, design 6.3, 6.4) holds the sender chains this profile opened from verified
// SenderKey distributions (its own included): the chain key at start_index, from which every
// later message key of the chain is derived. It is a cache: the server keeps every envelope
// sealed to its recipients, so a lost store is rebuilt by fetching them again
// (ClientFetchRoomKeys). It is secret like the private keys in config.json; chain keys are
// wiped from memory when the store is freed. The sending side of a chain is never stored:
// every run starts new chains (room_chains.odin), so a message index is never used twice.
//
// rooms (E4a, design 6.2) holds, per encrypted room, the head of its member log this profile
// last verified: the newest entry's version and hash. A log that rewrites that entry (a fork)
// or ends before it (a rollback) is refused (room_log.odin). Heads only move forward and are
// never removed, not even when the room is deleted, so a server that presents a deleted room's
// ID again cannot start its log over.
//
// users (design 3.4): one pin per account. Since format 5 (protocol 39, #246, post-quantum
// design 4.4 and PQ6) a pin made from a version 2 bundle also holds kem_algorithm (1,
// ML-KEM-768) and kem_public_key_sha256, the SHA-256 of the account's ML-KEM public key, not
// the 1184-byte key itself: Q0 measured a save of 1000 pins with full keys at 38 ms, over the
// 20 ms budget. The keys live in memory only (KeyPin.kemKey), filled from fetched bundles
// whose key hashes to the pinned digest; a pin without the fields is a version 1 pin (format 4
// files have only those), which the next version 2 bundle with the same keys upgrades.
//
// direct_conversations (E2, design 4.5) lists the peers with whom an encrypted message was
// sent or opened on this server. It only ever gains entries: once a conversation is encrypted
// the client never treats a plaintext message in it as normal (no silent downgrade).
//
// Pins are security state and are never overwritten silently: a file that does not parse, has
// an entry that does not validate, names another server, or has a newer format than this build
// knows is used read-only (KeyStore.writable false, KeyStore.loadError says why) and never
// written back, so a newer client's data and a damaged file both survive this build. A later
// package that adds data an older client would drop on rewrite bumps KEY_STORE_FORMAT.
//
// The GUI and the headless harness both write it (State.keyStoreDir); tests keep it in memory.

KEY_STORE_FORMAT :: 6
KEY_STORE_DIR_NAME :: "keys"

// One pinned account (design 3.4): first seen with these keys, verified by comparing safety
// numbers or not.
KeyPin :: struct {
	userID:              int,
	identityPublicKey:   common.IdentityPublicKeyBytes,
	encryptionPublicKey: common.EncryptionPublicKeyBytes,
	// The pinned bundle's createdAt; a bundle older than this is refused (no rollback).
	createdAt:           u64,
	verified:            bool,
	firstSeen:           i64, // Unix seconds
	// Format 5 (protocol 39): the pinned ML-KEM key's algorithm and SHA-256 digest. None for a
	// version 1 pin, which has no digest.
	kemAlgorithm:        common.KEMAlgorithm,
	kemDigest:           common.KEMPublicKeyDigest,
	// In memory only: the ML-KEM key itself, parsed once from a fetched bundle whose key hashes
	// to kemDigest (e2ee_state.odin). kemKeyLoaded is false until then, and after a load;
	// whoever seals to the account fetches it first (blockReason Pending).
	kemKey:              mlkem.Encapsulation_Key,
	kemKeyLoaded:        bool,
}

// Whether the pin holds an ML-KEM key digest (made from a version 2 bundle).
KeyPin_hasKEM :: proc(pin: KeyPin) -> bool {
	return pin.kemAlgorithm != .None
}

// The name of the pinned encryption key, as a wrap sealed to it carries it (protocol 49). Zero for
// a pin without an ML-KEM key, which nothing is sealed to.
KeyPin_encryptionKeyID :: proc(pin: KeyPin) -> common.EncryptionKeyID {
	if !KeyPin_hasKEM(pin) {
		return {}
	}
	return common.encryptionKeyID(pin.encryptionPublicKey, pin.kemDigest)
}

// Whether digest, from ServerUserKeyDigests (protocol 43, #259), is that of an account with exactly
// the pinned bundle: one device, whose key is the account key, and no device list (protocol 50,
// #86, common.accountKeyDigest). It covers createdAt, so a bundle with the pinned keys and another
// createdAt is fetched, and e2eeEvaluateBundle says Same. Always false for a version 1 pin, which
// has no ML-KEM digest to compare.
KeyPin_matchesDigest :: proc(pin: KeyPin, digest: common.UserKeyDigest) -> bool {
	bundle := common.DeviceBundleDigest {
		deviceKey = common.DevicePublicKeyBytes(pin.identityPublicKey),
		digest = common.encryptionKeyBundleDigest(
			pin.identityPublicKey,
			pin.encryptionPublicKey,
			pin.kemAlgorithm,
			pin.kemDigest,
			pin.createdAt,
		),
	}
	return KeyPin_hasKEM(pin) &&
		digest.digest == common.accountKeyDigest(pin.identityPublicKey, nil, {bundle})
}

// The file's shape. Strings are hex; every value is owned while it is decoded.
KeyStoreFileUser :: struct {
	user_id:                   int,
	identity_public_key:       string,
	encryption_public_key:     string,
	encryption_key_created_at: u64,
	// Format 5: absent (0, "") for a version 1 pin.
	// Maybe so that a version 1 pin leaves the key out: omitempty never omits a number.
	kem_algorithm:             Maybe(int) `json:"kem_algorithm,omitempty"`,
	kem_public_key_sha256:     string `json:"kem_public_key_sha256,omitempty"`,
	verified:                  bool,
	first_seen:                i64,
}

// An encrypted room's verified member log head (format 3). log_head_hash is hex.
KeyStoreFileRoom :: struct {
	room_id:       int,
	log_version:   int,
	log_head_hash: string,
}

// The same in memory.
KeyStoreRoom :: struct {
	roomID: int,
	head:   common.RoomLogHead,
}

// One received sender chain (format 4): the key of chainID at startIndex, sealed by
// senderUserID for roomID's epoch. Hex in the file.
KeyStoreFileRoomChain :: struct {
	room_id:        int,
	epoch:          int,
	sender_user_id: int,
	chain_id:       string,
	start_index:    u32,
	chain_key:      string,
}

// The same in memory. chainKey is secret: KeyStore_deinit wipes it.
//
// #78: unchecked is set for a chain someone else sent whose key no message of the chain has
// opened yet (room_chains.odin). It is never written to the file, so after a restart the
// chain is fetched and checked again; envelopeID and forwarderID name the envelope it came
// from, for the reject.
KeyStoreRoomChain :: struct {
	roomID:       int,
	epoch:        int,
	senderUserID: int,
	chainID:      common.ChainID,
	startIndex:   u32,
	chainKey:     common.ChainKey,
	unchecked:    bool,
	envelopeID:   int,
	forwarderID:  int,
}

// Whether a direct conversation has been encrypted (no downgrade, design 4.5).
KeyStoreFileDirectConversation :: struct {
	peer_user_id: int,
	encrypted:    bool,
}

// A conversation's cache file (format 6): exactly one of room_id and peer_user_id. file_id is hex.
KeyStoreFileCacheFile :: struct {
	room_id:       Maybe(int) `json:"room_id,omitempty"`,
	peer_user_id:  Maybe(int) `json:"peer_user_id,omitempty"`,
	file_id:       string,
	last_sequence: u64,
	erase_at:      Maybe(i64) `json:"erase_at,omitempty"`,
	ended_at:      Maybe(i64) `json:"ended_at,omitempty"`,
}

// The same in memory.
KeyStoreCacheFile :: struct {
	kind:         MessageCacheConversationKind,
	id:           int, // The room, or the peer's user ID
	fileID:       MessageCacheFileID, // Zero while only endedAt is known
	lastSequence: u64,
	eraseAt:      i64, // Unix seconds, 0 for never
	endedAt:      i64, // Unix seconds, 0 while the account is in the room
}

KeyStoreFile :: struct {
	format:               int,
	server_public_key:    string,
	users:                [dynamic]KeyStoreFileUser,
	rooms:                [dynamic]KeyStoreFileRoom,
	room_chains:          [dynamic]KeyStoreFileRoomChain,
	direct_conversations: [dynamic]KeyStoreFileDirectConversation,
	cache_files:          [dynamic]KeyStoreFileCacheFile,
}

KeyStoreFile_deinit :: proc(file: ^KeyStoreFile) {
	for chain in file.room_chains {
		delete(chain.chain_id)
		wipeString(chain.chain_key)
		delete(chain.chain_key)
	}
	delete(file.room_chains)
	delete(file.server_public_key)
	for user in file.users {
		delete(user.identity_public_key)
		delete(user.encryption_public_key)
		delete(user.kem_public_key_sha256)
	}
	delete(file.users)
	for room in file.rooms {
		delete(room.log_head_hash)
	}
	delete(file.rooms)
	delete(file.direct_conversations)
	for cacheFile in file.cache_files {
		delete(cacheFile.file_id)
	}
	delete(file.cache_files)
	file^ = {}
}

// One server's key store in memory.
KeyStore :: struct {
	loaded:              bool,
	serverPublicKey:     common.IdentityPublicKeyBytes,
	// The file, or empty for a store that lives only in memory (tests, or no config dir).
	path:                string,
	// False when the file could not be used as is (see the top of this file); then it is never
	// written. loadError (owned) says why.
	writable:            bool,
	loadError:           string,
	// The file's format is newer than KEY_STORE_FORMAT (writable is false then).
	newerFormat:         bool,
	pins:                [dynamic]KeyPin,
	rooms:               [dynamic]KeyStoreRoom,
	roomChains:          [dynamic]KeyStoreRoomChain,
	directConversations: [dynamic]KeyStoreFileDirectConversation,
	cacheFiles:          [dynamic]KeyStoreCacheFile,
}

KeyStore_deinit :: proc(store: ^KeyStore) {
	KeyStore_dropRoomChains(store)
	delete(store.path)
	delete(store.loadError)
	delete(store.pins)
	delete(store.rooms)
	delete(store.directConversations)
	delete(store.cacheFiles)
	store^ = {}
}

// Wipes and frees the received-chain cache, which the server's envelopes rebuild.
KeyStore_dropRoomChains :: proc(store: ^KeyStore) {
	if len(store.roomChains) > 0 {
		crypto.zero_explicit(
			raw_data(store.roomChains),
			len(store.roomChains) * size_of(KeyStoreRoomChain),
		)
	}
	delete(store.roomChains)
	store.roomChains = nil
}

// A copy of what a key backup keeps of a store (key_backup.odin): everything but its room
// chains, its path and the ML-KEM keys in memory (the pins keep their digests).
KeyStore_cloneForBackup :: proc(store: KeyStore) -> KeyStore {
	clone := KeyStore {
		loaded          = true,
		serverPublicKey = store.serverPublicKey,
		writable        = true,
	}
	reserve(&clone.pins, len(store.pins))
	for pin in store.pins {
		append(&clone.pins, pin)
		copied := &clone.pins[len(clone.pins) - 1]
		copied.kemKey = {}
		copied.kemKeyLoaded = false
	}
	append(&clone.rooms, ..store.rooms[:])
	append(&clone.directConversations, ..store.directConversations[:])
	append(&clone.cacheFiles, ..store.cacheFiles[:])
	return clone
}

KeyStore_pinIndex :: proc(store: KeyStore, userID: int) -> int {
	for pin, index in store.pins {
		if pin.userID == userID {
			return index
		}
	}
	return -1
}

KeyStore_pin :: proc(store: ^KeyStore, userID: int) -> (^KeyPin, bool) {
	if index := KeyStore_pinIndex(store^, userID); index >= 0 {
		return &store.pins[index], true
	}
	return nil, false
}

// Adds or replaces userID's pin. Callers decide when a replacement is allowed (design 3.4);
// this only stores it, with whatever in-memory ML-KEM key the given pin carries.
KeyStore_setPin :: proc(store: ^KeyStore, pin: KeyPin) {
	if existing, ok := KeyStore_pin(store, pin.userID); ok {
		existing^ = pin
		return
	}
	append(&store.pins, pin)
}

// The verified member log head of roomID, version 0 when this profile never verified one.
KeyStore_roomHead :: proc(store: KeyStore, roomID: int) -> common.RoomLogHead {
	for room in store.rooms {
		if room.roomID == roomID {
			return room.head
		}
	}
	return {}
}

// Records a newly verified head for roomID. Heads only move forward: an older version than
// the stored one is refused. Returns true when that changed something (the caller saves then).
KeyStore_setRoomHead :: proc(store: ^KeyStore, roomID: int, head: common.RoomLogHead) -> bool {
	if roomID <= 0 || head.version <= 0 {
		return false
	}
	for &room in store.rooms {
		if room.roomID == roomID {
			if head.version < room.head.version || room.head == head {
				return false
			}
			room.head = head
			return true
		}
	}
	append(&store.rooms, KeyStoreRoom{roomID = roomID, head = head})
	return true
}

// The chain senderUserID sealed for roomID's epoch under chainID, if this profile holds it.
KeyStore_roomChain :: proc(
	store: ^KeyStore,
	roomID, epoch, senderUserID: int,
	chainID: common.ChainID,
) -> (
	^KeyStoreRoomChain,
	bool,
) {
	for &chain in store.roomChains {
		if chain.roomID == roomID &&
		   chain.epoch == epoch &&
		   chain.senderUserID == senderUserID &&
		   chain.chainID == chainID {
			return &chain, true
		}
	}
	return nil, false
}

// Keeps a chain opened from a verified distribution. The first one kept for a chain stays:
// another distribution of the same chain changes nothing. Returns true when it was added (the
// caller saves the store then).
KeyStore_addRoomChain :: proc(store: ^KeyStore, chain: KeyStoreRoomChain) -> bool {
	if chain.roomID <= 0 ||
	   chain.epoch <= 0 ||
	   chain.senderUserID <= 0 ||
	   chain.startIndex >= common.SENDER_CHAIN_MAX_MESSAGES {
		return false
	}
	if _, found := KeyStore_roomChain(
		store,
		chain.roomID,
		chain.epoch,
		chain.senderUserID,
		chain.chainID,
	); found {
		return false
	}
	common.appendWiping(&store.roomChains, chain)
	return true
}

// Drops the chain senderUserID sealed for roomID's epoch under chainID (#78: an unchecked one
// whose key did not open its message), wiping its key. Returns whether it was held.
KeyStore_removeRoomChain :: proc(
	store: ^KeyStore,
	roomID, epoch, senderUserID: int,
	chainID: common.ChainID,
) -> bool {
	for &chain, index in store.roomChains {
		if chain.roomID == roomID &&
		   chain.epoch == epoch &&
		   chain.senderUserID == senderUserID &&
		   chain.chainID == chainID {
			crypto.zero_explicit(&chain, size_of(chain))
			common.orderedRemoveWiping(&store.roomChains, index)
			return true
		}
	}
	return false
}

// How many chains this profile holds for roomID (diagnostics).
KeyStore_roomChainCount :: proc(store: KeyStore, roomID: int) -> int {
	count := 0
	for chain in store.roomChains {
		if chain.roomID == roomID {
			count += 1
		}
	}
	return count
}

// Whether an encrypted message was sent to or opened from peerUserID on this server.
KeyStore_conversationEncrypted :: proc(store: KeyStore, peerUserID: int) -> bool {
	for conversation in store.directConversations {
		if conversation.peer_user_id == peerUserID {
			return conversation.encrypted
		}
	}
	return false
}

// Marks the conversation with peerUserID encrypted. Returns true when that changed something
// (the caller saves the store then).
KeyStore_markConversationEncrypted :: proc(store: ^KeyStore, peerUserID: int) -> bool {
	if peerUserID <= 0 {
		return false
	}
	for &conversation in store.directConversations {
		if conversation.peer_user_id == peerUserID {
			if conversation.encrypted {
				return false
			}
			conversation.encrypted = true
			return true
		}
	}
	append(
		&store.directConversations,
		KeyStoreFileDirectConversation{peer_user_id = peerUserID, encrypted = true},
	)
	return true
}

KeyStore_cacheFile :: proc(
	store: ^KeyStore,
	kind: MessageCacheConversationKind,
	id: int,
) -> (
	^KeyStoreCacheFile,
	bool,
) {
	for &file in store.cacheFiles {
		if file.kind == kind && file.id == id {
			return &file, true
		}
	}
	return nil, false
}

// Adds or replaces what is known of a cache file, and drops an entry that says nothing. Returns
// true when that changed something (the caller saves then).
KeyStore_setCacheFile :: proc(store: ^KeyStore, file: KeyStoreCacheFile) -> bool {
	saysNothing := file.fileID == {} && file.endedAt == 0
	for existing, index in store.cacheFiles {
		if existing.kind != file.kind || existing.id != file.id {
			continue
		}
		if saysNothing {
			ordered_remove(&store.cacheFiles, index)
			return true
		}
		store.cacheFiles[index] = file
		return existing != file
	}
	if saysNothing {
		return false
	}
	append(&store.cacheFiles, file)
	return true
}

// The key store file for a server fingerprint (64 hex characters) under dir, or "" when the
// fingerprint is not one, so nothing outside dir can be named.
keyStorePath :: proc(dir: string, fingerprint: string) -> string {
	if len(dir) == 0 || !keyStoreFingerprintIsValid(fingerprint) {
		return ""
	}
	when ODIN_OS == .Windows {
		return strings.concatenate({dir, "\\", fingerprint, ".json"})
	} else {
		return strings.concatenate({dir, "/", fingerprint, ".json"})
	}
}

keyStoreFingerprintIsValid :: proc(fingerprint: string) -> bool {
	if len(fingerprint) != 2 * common.FINGERPRINT_SIZE {
		return false
	}
	for character in transmute([]u8)fingerprint {
		isDigit := character >= '0' && character <= '9'
		isLower := character >= 'a' && character <= 'f'
		if !isDigit && !isLower {
			return false
		}
	}
	return true
}

// Parses a file's contents into a store for serverPublicKey. A problem makes the store
// read-only with loadError set; whatever validated is still used.
keyStoreParse :: proc(data: []u8, serverPublicKey: common.IdentityPublicKeyBytes) -> KeyStore {
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverPublicKey,
		writable        = true,
	}
	file: KeyStoreFile
	defer KeyStoreFile_deinit(&file)
	if json.unmarshal(data, &file) != nil {
		KeyStore_refuseWrites(&store, "the key store file is not valid JSON")
		return store
	}
	if file.format <= 0 || file.format > KEY_STORE_FORMAT {
		KeyStore_refuseWrites(
			&store,
			fmt.tprintf("the key store file has format %d; this build knows %d", file.format,
				KEY_STORE_FORMAT),
		)
		if file.format <= 0 {
			return store
		}
		store.newerFormat = true
	}
	fileServerKey, serverKeyOK := common.identityPublicKeyFromHex(file.server_public_key)
	if !serverKeyOK || fileServerKey != serverPublicKey {
		KeyStore_refuseWrites(&store, "the key store file belongs to another server key")
		return store
	}
	for user in file.users {
		pin := KeyPin {
			userID    = user.user_id,
			createdAt = user.encryption_key_created_at,
			verified  = user.verified,
			firstSeen = user.first_seen,
		}
		identityOK := common.decodeHexIntoBuffer(user.identity_public_key, pin.identityPublicKey[:])
		encryptionOK := common.decodeHexIntoBuffer(
			user.encryption_public_key,
			pin.encryptionPublicKey[:],
		)
		// Format 5: both kem fields or neither, the algorithm one this build knows.
		kemAlgorithm, hasKEMAlgorithm := user.kem_algorithm.?
		kemOK := !hasKEMAlgorithm && len(user.kem_public_key_sha256) == 0
		if hasKEMAlgorithm && kemAlgorithm == int(common.KEMAlgorithm.MLKEM768) {
			pin.kemAlgorithm = .MLKEM768
			kemOK = common.decodeHexIntoBuffer(user.kem_public_key_sha256, pin.kemDigest[:])
		}
		if user.user_id <= 0 ||
		   !identityOK ||
		   !encryptionOK ||
		   !kemOK ||
		   KeyStore_pinIndex(store, user.user_id) >= 0 {
			KeyStore_refuseWrites(&store, "the key store file has an invalid user entry")
			continue
		}
		append(&store.pins, pin)
	}
	for room in file.rooms {
		entry := KeyStoreRoom {
			roomID = room.room_id,
			head = {version = room.log_version},
		}
		hashOK := common.decodeHexIntoBuffer(room.log_head_hash, entry.head.hash[:])
		duplicate := KeyStore_roomHead(store, room.room_id).version > 0
		if room.room_id <= 0 || room.log_version <= 0 || !hashOK || duplicate {
			KeyStore_refuseWrites(&store, "the key store file has an invalid room entry")
			continue
		}
		append(&store.rooms, entry)
	}
	for fileChain in file.room_chains {
		chain := KeyStoreRoomChain {
			roomID       = fileChain.room_id,
			epoch        = fileChain.epoch,
			senderUserID = fileChain.sender_user_id,
			startIndex   = fileChain.start_index,
		}
		idOK := common.decodeHexIntoBuffer(fileChain.chain_id, chain.chainID[:])
		keyOK := common.decodeHexIntoBuffer(fileChain.chain_key, chain.chainKey[:])
		added := idOK && keyOK && KeyStore_addRoomChain(&store, chain)
		crypto.zero_explicit(&chain, size_of(chain))
		if !added {
			KeyStore_refuseWrites(&store, "the key store file has an invalid room chain entry")
		}
	}
	for conversation in file.direct_conversations {
		if conversation.peer_user_id <= 0 {
			KeyStore_refuseWrites(&store, "the key store file has an invalid conversation entry")
			continue
		}
		if conversation.encrypted {
			KeyStore_markConversationEncrypted(&store, conversation.peer_user_id)
		}
	}
	for cacheFile in file.cache_files {
		roomID, isRoom := cacheFile.room_id.?
		peerUserID, isDirect := cacheFile.peer_user_id.?
		entry := KeyStoreCacheFile {
			kind         = isRoom ? .Room : .Direct,
			id           = isRoom ? roomID : peerUserID,
			lastSequence = cacheFile.last_sequence,
			eraseAt      = cacheFile.erase_at.? or_else 0,
			endedAt      = cacheFile.ended_at.? or_else 0,
		}
		idOK := common.decodeHexIntoBuffer(cacheFile.file_id, entry.fileID[:])
		_, isDuplicate := KeyStore_cacheFile(&store, entry.kind, entry.id)
		if isRoom == isDirect || entry.id <= 0 || !idOK || isDuplicate {
			KeyStore_refuseWrites(&store, "the key store file has an invalid cache file entry")
			continue
		}
		append(&store.cacheFiles, entry)
	}
	return store
}

// The server identity key a key store file names, for a file whose server is not known yet
// (key_backup_profile.odin). keyStoreParse still checks everything.
keyStoreFileServerKey :: proc(data: []u8) -> (key: common.IdentityPublicKeyBytes, ok: bool) {
	file: struct {
		server_public_key: string,
	}
	defer delete(file.server_public_key)
	if json.unmarshal(data, &file) != nil {
		return {}, false
	}
	return common.identityPublicKeyFromHex(file.server_public_key)
}

@(private = "file")
KeyStore_refuseWrites :: proc(store: ^KeyStore, reason: string) {
	store.writable = false
	if len(store.loadError) == 0 {
		store.loadError = strings.clone(reason)
	}
}

// Loads the store at path for serverPublicKey. A missing file is an empty, writable store;
// path "" is a store kept in memory only. Takes ownership of path.
keyStoreLoad :: proc(path: string, serverPublicKey: common.IdentityPublicKeyBytes) -> KeyStore {
	if len(path) == 0 || !os.exists(path) {
		return KeyStore {
			loaded = true,
			serverPublicKey = serverPublicKey,
			path = path,
			writable = true,
		}
	}
	data, readErr := os.read_entire_file_from_path(path, context.allocator)
	if readErr != nil {
		store := KeyStore {
			loaded          = true,
			serverPublicKey = serverPublicKey,
			path            = path,
		}
		KeyStore_refuseWrites(&store, "the key store file could not be read")
		return store
	}
	defer {
		wipeBytes(data)
		delete(data)
	}
	store := keyStoreParse(data, serverPublicKey)
	store.path = path
	if !store.writable {
		fmt.printfln("[Warning] Key store %s is used read-only: %s", path, store.loadError)
	}
	return store
}

// The file's bytes for store. The caller frees them.
keyStoreEncode :: proc(store: KeyStore) -> ([]u8, bool) {
	serverKey := store.serverPublicKey
	file := KeyStoreFile {
		format               = KEY_STORE_FORMAT,
		server_public_key    = common.encodeBytesToHex(serverKey[:]),
		users                = make([dynamic]KeyStoreFileUser, 0, len(store.pins)),
		rooms                = make([dynamic]KeyStoreFileRoom, 0, len(store.rooms)),
		room_chains          = make([dynamic]KeyStoreFileRoomChain, 0, len(store.roomChains)),
		direct_conversations = make(
			[dynamic]KeyStoreFileDirectConversation,
			0,
			len(store.directConversations),
		),
		cache_files          = make([dynamic]KeyStoreFileCacheFile, 0, len(store.cacheFiles)),
	}
	defer KeyStoreFile_deinit(&file)
	for &pin in store.pins {
		user := KeyStoreFileUser {
			user_id                   = pin.userID,
			identity_public_key       = common.encodeBytesToHex(pin.identityPublicKey[:]),
			encryption_public_key     = common.encodeBytesToHex(pin.encryptionPublicKey[:]),
			encryption_key_created_at = pin.createdAt,
			verified                  = pin.verified,
			first_seen                = pin.firstSeen,
		}
		if KeyPin_hasKEM(pin) {
			user.kem_algorithm = int(pin.kemAlgorithm)
			user.kem_public_key_sha256 = common.encodeBytesToHex(pin.kemDigest[:])
		}
		append(&file.users, user)
	}
	for room in store.rooms {
		hash := room.head.hash
		append(
			&file.rooms,
			KeyStoreFileRoom {
				room_id = room.roomID,
				log_version = room.head.version,
				log_head_hash = common.encodeBytesToHex(hash[:]),
			},
		)
	}
	for chain in store.roomChains {
		if chain.unchecked {
			// #78: only a chain a message opened is kept across runs.
			continue
		}
		chainID := chain.chainID
		chainKey := chain.chainKey
		append(
			&file.room_chains,
			KeyStoreFileRoomChain {
				room_id = chain.roomID,
				epoch = chain.epoch,
				sender_user_id = chain.senderUserID,
				chain_id = common.encodeBytesToHex(chainID[:]),
				start_index = chain.startIndex,
				chain_key = common.encodeBytesToHex(chainKey[:]),
			},
		)
		crypto.zero_explicit(&chainKey, size_of(chainKey))
	}
	append(&file.direct_conversations, ..store.directConversations[:])
	for &cacheFile in store.cacheFiles {
		entry := KeyStoreFileCacheFile {
			file_id       = common.encodeBytesToHex(cacheFile.fileID[:]),
			last_sequence = cacheFile.lastSequence,
		}
		if cacheFile.kind == .Room {
			entry.room_id = cacheFile.id
		} else {
			entry.peer_user_id = cacheFile.id
		}
		if cacheFile.eraseAt != 0 {
			entry.erase_at = cacheFile.eraseAt
		}
		if cacheFile.endedAt != 0 {
			entry.ended_at = cacheFile.endedAt
		}
		append(&file.cache_files, entry)
	}
	data, err := marshalSecretJSON(file, {pretty = true})
	if err != nil {
		return nil, false
	}
	return data, true
}

// Writes the store to its file. A store kept in memory needs no write and returns true; a
// read-only one is never written and returns false with why.
KeyStore_save :: proc(store: ^KeyStore) -> (ok: bool, reason: string) {
	if len(store.path) == 0 {
		return true, ""
	}
	if !store.writable {
		return false, store.loadError
	}
	data, encodeOK := keyStoreEncode(store^)
	if !encodeOK {
		return false, "the key store could not be encoded"
	}
	// The file holds chain keys (format 4): wipe the bytes before they are freed.
	defer {
		wipeBytes(data)
		delete(data)
	}
	return keyStoreWriteFile(store.path, data)
}

// Writes an encoded store to path. reason is not owned.
keyStoreWriteFile :: proc(
	path: string,
	data: []u8,
	options := FileWriteOptions{},
) -> (
	ok: bool,
	reason: string,
) {
	if !keyStoreEnsureDir(path) {
		return false, "the key store directory could not be created"
	}
	if err := writeFileAtomically(path, data, options); err != nil {
		fmt.println("[Error] Failed to write the key store:", err)
		return false, "the key store file could not be written"
	}
	return true, ""
}

// Creates the directory that holds path (mode 0700), if needed.
@(private = "file")
keyStoreEnsureDir :: proc(path: string) -> bool {
	separator := strings.last_index_any(path, "/\\")
	if separator <= 0 {
		return false
	}
	dir := path[:separator]
	if os.exists(dir) {
		return true
	}
	return os.make_directory(dir, os.perm(0o700)) == nil
}
