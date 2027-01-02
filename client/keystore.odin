package client

import "../common"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// The per-server key store (e2ee-design.md 3.3): who this profile pinned on one server, and
// later (E2, E4) which conversations are encrypted and the room key material it holds.
//
// One file per server, keys/<server fingerprint>.json next to config.json (on Linux
// $XDG_CONFIG_HOME/haychat/keys/, on Windows %APPDATA%\haychat\keys\), mode 0600, written
// atomically (writeFileAtomically). The fingerprint is the server's pinned key's, so a server
// whose key changed and was trusted again gets a fresh store and its users are pinned again.
//
// Format 16, JSON (format 1 is the same without direct_conversations, rooms and room_chains
// entries, format 2 without rooms and room_chains, format 3 without room_chains, format 4
// without ML-KEM keys, format 5 without cache_files, format 6 without devices, sign_in_number and
// signed_in_name, format 7 without sync and what cache_files says of cursors, format 8 without the
// device_key of room_chains, format 9 without restored_from, format 10 without key_changed and
// told_by, format 11 without account_key_successor, format 12 without lost_devices, taken_back and
// lost_answers, format 13 without names, format 14 without heard_at and heard_late, and format 15
// without account_key_replaced_at; an older file loads as is and is written back as format 16,
// which an older build reads only read-only, so it never drops what it does not know):
//
//   {
//     "format": 16,
//     "server_public_key": "<hex identity key of the server>",
//     "sign_in_number": 12, "signed_in_name": "alice",
//     "users": [{"user_id": 2, "identity_public_key": "<hex>", "verified": false,
//                "first_seen": 1731600000, "restored_from": 1731600000,
//                "bundles": [{"device_key": "<hex>", "encryption_public_key": "<hex>",
//                             "created_at": 1731600000, "kem_algorithm": 1,
//                             "kem_public_key_sha256": "<hex SHA-256 of the ML-KEM key>",
//                             "device_lists": "<hex, 16 bytes for each name>"}],
//                "devices": "<hex, 48 bytes for each device>", "device_lists": ["<hex>"],
//                "account_key_successor": "<hex>", "account_key_replaced_at": 1731600000,
//                "older_device_lists": "<hex, 16 bytes for each name>",
//                "awaited_device_lists": [{"name": "<hex 16>", "device_key": "<hex>"}],
//                "key_changed": true, "heard_at": 1731600000,
//                "heard_late": [{"device_key": "<hex>", "heard_at": 1731600000}],
//                "told_by": [{"device_key": "<hex>", "vouched_at": 1731600000,
//                             "verified_at": 1731600000, "via": "<hex, 32 bytes each>"}]}],
//     "rooms": [{"room_id": 5, "log_version": 3, "log_head_hash": "<hex SHA-256>"}],
//     "room_chains": [{"room_id": 5, "epoch": 3, "sender_user_id": 2, "device_key": "<hex>",
//                      "chain_id": "<hex 16>", "start_index": 0, "chain_key": "<hex 32>"}],
//     "direct_conversations": [{"peer_user_id": 2, "encrypted": true}],
//     "cache_files": [{"room_id": 5, "file_id": "<hex 16>", "last_sequence": 812,
//                      "erase_at": 1731600000, "ended_at": 1731600000,
//                      "cursor": 40210, "mark": 40198, "sync_again": true}],
//     "sync": {"history_id": "<hex 16>", "direct_cursor": 40180, "signed_in_seconds": 90210,
//              "seen": [{"room_id": 5, "change_id": 40215, "seconds": 86400}]},
//     "lost_devices": ["<hex, 112 bytes>"],
//     "taken_back": [{"user_id": 2, "device_key": "<hex>", "at": 1731600000,
//                     "mark": true, "key": false}],
//     "lost_answers": [{"device_key": "<hex>", "room_id": 5, "user_id": 2, "did": 1,
//                       "stays": false, "answered_at": 1731600000000,
//                       "told_by": "<hex>", "heard_at": 1731600000000}],
//     "names": [{"room_id": 5, "name": "Garden"}, {"user_id": 2, "name": "Bob"}]
//   }
//
// cache_files (#85, docs/plan/2026-12-24-forward-secrecy.md 4.4) says of each conversation's
// message cache file (message_cache_file.odin) which file it is and how far it was flushed, since
// the file itself cannot show that its end is missing. It is brought up to date at most every 10
// seconds, always after the file's own fsync, so the file may be ahead of it. A direct
// conversation has peer_user_id in place of room_id. erase_at (Unix seconds) is when the first
// hidden message in the file is due to be erased, and ended_at when this profile learned that the
// account is not in the room any more; both are left out when there is nothing. A key backup has
// the list only together with the messages, and a restore makes it true of the files that the
// profile then has (keyBackupSettleCacheFiles).
//
// cursor and mark (#85 F2, message_sync.odin) are copies of what the file's last cursor record
// says: how far the file is complete, and what of that the server may be told. They belong to
// history_id and are left out when they are 0. They tell whether a conversation has something new
// without reading its file; the file's own record is what counts. sync_again says that it does not
// count: the server's change numbers began again under the same history_id, and the conversation
// has to be read from the beginning.
//
// sync has what belongs to the whole server: the history the numbers belong to, how far every
// direct conversation is finished (direct_cursor), and how long this profile was signed in while it
// could write its message cache (signed_in_seconds). seen notes that everything in a conversation
// up to change_id had arrived when signed_in_seconds was seconds, while something in it waits for
// its key. Nothing of the four goes into a key backup: a cursor there comes from the cache file.
//
// room_chains (E4b, design 6.3, 6.4) holds the sender chains this profile opened from verified
// SenderKey distributions (its own included): the chain key at start_index, from which every
// later message key of the chain is derived. It is a cache: the server keeps every envelope
// sealed to its recipients, so a lost store is rebuilt by fetching them again
// (ClientFetchRoomKeys). It is secret like the private keys in config.json; chain keys are
// wiped from memory when the store is freed. The sending side of a chain is never stored:
// every run starts new chains (room_chains.odin), so a message index is never used twice.
// device_key (protocol 55, #86) is the sender's device whose chain it is, the only one whose
// messages count on it. It is left out when that is the account key.
//
// rooms (E4a, design 6.2) holds, per encrypted room, the head of its member log this profile
// last verified: the newest entry's version and hash. A log that rewrites that entry (a fork)
// or ends before it (a rollback) is refused (room_log.odin). Heads only move forward and are
// never removed, not even when the room is deleted, so a server that presents a deleted room's
// ID again cannot start its log over. A hash of zeros fits no log and refuses the room for good:
// a restored key backup had another entry at this version (keyBackupLaterHead).
//
// users (design 3.4): one pin per account (keystore_pins.odin). bundles are the encryption keys of
// its devices; device_key is left out for the device whose key is the account key, and
// device_lists when the bundle names none. A bundle holds kem_algorithm (1, ML-KEM-768) and
// kem_public_key_sha256, not the 1184-byte ML-KEM key itself (post-quantum design PQ6: Q0 measured
// a save of 1000 pins with full keys at 38 ms, over the 20 ms budget). The keys live in memory
// only. Without the two fields it is from before protocol 39.
//
// restored_from (#86, docs/plan/2026-12-24-multi-device.md 10.4) is there while the pin is only as
// new as the key backup it came from: when that was made (KeyPin.restoredFrom).
//
// told_by (#86, sections 11.4 and 12.2) is what this account's other devices said of the pinned
// account key: which device, when it arrived, and which other ones that had it from
// (keystore_pin_sources.odin). verified says only that the numbers were compared on this computer:
// a mark from a key backup or from a copied profile is in told_by, unless the file does not name
// its computer.
// key_changed is there when the user accepted this account key here in place of another one. A
// user with told_by may have nothing else: the server has not been asked for the keys yet.
//
// heard_at (#442, keystore_pin_heard.odin) is until when the server has said all that it knows
// of the account, and heard_late when this computer heard of devices that are dated from before
// that. An older file has neither: whoever has bundles there was heard of in full at first_seen at
// least.
//
// The other fields of a user are there once the account has a device list (protocol 50, #86,
// docs/plan/2026-12-24-multi-device.md 5.6). devices are the merged devices as they are, which are
// never made again from the lists: that could lose a removal. device_lists are the lists kept in
// full, the newest and those that a bundle names, older_device_lists the names of the others, and
// awaited_device_lists the lists that a device named and that are not here yet: nothing is sealed
// to the account until they are, also after a restart. account_key_successor is there once the
// account key is removed: which device goes on in its place, or "none" (accountKeySuccessorText).
// account_key_replaced_at (#453) is where the line about that stands in the conversation. It is
// left out when there is none: an older file does not say it.
//
// sign_in_number (protocol 50, section 10.1) is this profile's last sign-in on the server, 0 for
// none: a higher number confirmed on the server means that a copy of the profile has signed in
// since. signed_in_name is the display name that this profile last signed in with. A client asks
// for another name only when the user has changed it here since.
//
// direct_conversations (E2, design 4.5) lists the peers with whom an encrypted message was
// sent or opened on this server. It only ever gains entries: once a conversation is encrypted
// the client never treats a plaintext message in it as normal (no silent downgrade).
//
// The last three are about lost or stolen computers of this account (keystore_lost.odin).
//
// Pins are security state and are never overwritten silently: a file that does not parse, has
// an entry that does not validate, names another server, or has a newer format than this build
// knows is used read-only (KeyStore.writable false, KeyStore.loadError says why) and never
// written back, so a newer client's data and a damaged file both survive this build. A later
// package that adds data an older client would drop on rewrite bumps KEY_STORE_FORMAT.
//
// The GUI and the headless harness both write it (State.keyStoreDir); tests keep it in memory.

KEY_STORE_FORMAT :: 16
KEY_STORE_DIR_NAME :: "keys"

// The file's shape. Strings are hex; every value is owned while it is decoded.
KeyStoreFileUser :: struct {
	user_id:                   int,
	identity_public_key:       string,
	verified:                  bool,
	first_seen:                i64,
	restored_from:             Maybe(i64) `json:"restored_from,omitempty"`, // Format 10
	// Format 7.
	bundles:                   [dynamic]KeyStoreFileBundle `json:"bundles,omitempty"`,
	devices:                   string `json:"devices,omitempty"`,
	account_key_successor:     string `json:"account_key_successor,omitempty"`, // Format 12
	device_lists:              [dynamic]string `json:"device_lists,omitempty"`,
	older_device_lists:        string `json:"older_device_lists,omitempty"`,
	awaited_device_lists:      [dynamic]KeyStoreFileAwaited `json:"awaited_device_lists,omitempty"`,
	// Format 11.
	key_changed:               Maybe(bool) `json:"key_changed,omitempty"`,
	told_by:                   [dynamic]KeyStoreFileSource `json:"told_by,omitempty"`,
	// Format 15.
	heard_at:                  Maybe(i64) `json:"heard_at,omitempty"`,
	heard_late:                [dynamic]KeyStoreFileHeardLate `json:"heard_late,omitempty"`,
	account_key_replaced_at:   Maybe(i64) `json:"account_key_replaced_at,omitempty"`, // Format 16
	// Up to format 6, where an account had one bundle: read, and never written.
	encryption_public_key:     string `json:"encryption_public_key,omitempty"`,
	encryption_key_created_at: Maybe(u64) `json:"encryption_key_created_at,omitempty"`,
	kem_algorithm:             Maybe(int) `json:"kem_algorithm,omitempty"`,
	kem_public_key_sha256:     string `json:"kem_public_key_sha256,omitempty"`,
}

// kem_algorithm is a Maybe so that a bundle from before protocol 39 leaves the key out: omitempty
// never omits a number.
KeyStoreFileBundle :: struct {
	device_key:            string `json:"device_key,omitempty"`,
	encryption_public_key: string,
	created_at:            u64,
	kem_algorithm:         Maybe(int) `json:"kem_algorithm,omitempty"`,
	kem_public_key_sha256: string `json:"kem_public_key_sha256,omitempty"`,
	device_lists:          string `json:"device_lists,omitempty"`,
}

KeyStoreFileAwaited :: struct {
	name:       string,
	device_key: string,
}

KeyStoreFileHeardLate :: struct {
	device_key: string,
	heard_at:   i64,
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
	device_key:     string `json:"device_key,omitempty"`, // Format 9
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
	// The sender's device whose chain it is; zeros for the account key (roomChainDevice).
	deviceKey:    common.DevicePublicKeyBytes,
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
	// Format 8.
	cursor:        Maybe(int) `json:"cursor,omitempty"`,
	mark:          Maybe(int) `json:"mark,omitempty"`,
	sync_again:    Maybe(bool) `json:"sync_again,omitempty"`,
}

// The same in memory.
KeyStoreCacheFile :: struct {
	kind:         MessageCacheConversationKind,
	id:           int, // The room, or the peer's user ID
	fileID:       MessageCacheFileID, // Zero while only endedAt is known
	lastSequence: u64,
	eraseAt:      i64, // Unix seconds, 0 for never
	endedAt:      i64, // Unix seconds, 0 while the account is in the room
	// What the file's last cursor record said when this was last brought up to date.
	cursor:       int,
	mark:         int,
	// The file's cursor does not count: the conversation has to be read from the beginning.
	syncAgain:    bool,
}

// What the message sync keeps for the whole server (format 8).
KeyStoreFileSync :: struct {
	history_id:        string,
	direct_cursor:     int,
	signed_in_seconds: i64,
	seen:              [dynamic]KeyStoreFileSeen,
}

KeyStoreFileSeen :: struct {
	room_id:      Maybe(int) `json:"room_id,omitempty"`,
	peer_user_id: Maybe(int) `json:"peer_user_id,omitempty"`,
	change_id:    int,
	seconds:      i64,
}

// The same in memory.
KeyStoreSync :: struct {
	historyID:       common.HistoryID,
	directCursor:    int,
	signedInSeconds: i64,
	seen:            [dynamic]KeyStoreSeen, // Per conversation, ascending
}

// Everything in the conversation up to changeID had arrived when signedInSeconds was atSeconds.
KeyStoreSeen :: struct {
	kind:      MessageCacheConversationKind,
	id:        int,
	changeID:  int,
	atSeconds: i64,
}

KeyStoreFile :: struct {
	format:               int,
	server_public_key:    string,
	sign_in_number:       u64,
	signed_in_name:       string,
	users:                [dynamic]KeyStoreFileUser,
	rooms:                [dynamic]KeyStoreFileRoom,
	room_chains:          [dynamic]KeyStoreFileRoomChain,
	direct_conversations: [dynamic]KeyStoreFileDirectConversation,
	cache_files:          [dynamic]KeyStoreFileCacheFile,
	sync:                 KeyStoreFileSync,
	// Format 13.
	lost_devices:         [dynamic]string `json:"lost_devices,omitempty"`,
	taken_back:           [dynamic]KeyStoreFileTakenBack `json:"taken_back,omitempty"`,
	lost_answers:         [dynamic]KeyStoreFileLostAnswer `json:"lost_answers,omitempty"`,
	// Format 14.
	names:                [dynamic]KeyStoreFileName `json:"names,omitempty"`,
}

KeyStoreFile_deinit :: proc(file: ^KeyStoreFile) {
	for chain in file.room_chains {
		delete(chain.chain_id)
		delete(chain.device_key)
		wipeString(chain.chain_key)
		delete(chain.chain_key)
	}
	delete(file.room_chains)
	delete(file.server_public_key)
	delete(file.signed_in_name)
	for &user in file.users {
		KeyStoreFileUser_deinit(&user)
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
	delete(file.sync.history_id)
	delete(file.sync.seen)
	for lost in file.lost_devices {
		delete(lost)
	}
	delete(file.lost_devices)
	for entry in file.taken_back {
		delete(entry.device_key)
	}
	delete(file.taken_back)
	for answer in file.lost_answers {
		delete(answer.device_key)
		delete(answer.told_by)
	}
	delete(file.lost_answers)
	for entry in file.names {
		delete(entry.name)
	}
	delete(file.names)
	file^ = {}
}

@(private = "file")
KeyStoreFileUser_deinit :: proc(user: ^KeyStoreFileUser) {
	delete(user.identity_public_key)
	for bundle in user.bundles {
		delete(bundle.device_key)
		delete(bundle.encryption_public_key)
		delete(bundle.kem_public_key_sha256)
		delete(bundle.device_lists)
	}
	delete(user.bundles)
	delete(user.devices)
	for list in user.device_lists {
		delete(list)
	}
	delete(user.device_lists)
	delete(user.older_device_lists)
	for awaited in user.awaited_device_lists {
		delete(awaited.name)
		delete(awaited.device_key)
	}
	delete(user.awaited_device_lists)
	delete(user.account_key_successor)
	for source in user.told_by {
		delete(source.device_key)
		delete(source.via)
	}
	delete(user.told_by)
	for late in user.heard_late {
		delete(late.device_key)
	}
	delete(user.heard_late)
	delete(user.encryption_public_key)
	delete(user.kem_public_key_sha256)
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
	// Protocol 50: see the top of this file. signedInName is owned.
	signInNumber:        u64,
	signedInName:        string,
	pins:                [dynamic]KeyPin,
	rooms:               [dynamic]KeyStoreRoom,
	roomChains:          [dynamic]KeyStoreRoomChain,
	directConversations: [dynamic]KeyStoreFileDirectConversation,
	cacheFiles:          [dynamic]KeyStoreCacheFile,
	sync:                KeyStoreSync,
	// Computers of this account that were lost (keystore_lost.odin).
	lostDevices:         [dynamic]common.LostDevice,
	takenBack:           [dynamic]KeyStoreTakenBack,
	lostAnswers:         [dynamic]KeyStoreLostAnswer,
	names:               [dynamic]KeyStoreName, // keystore_names.odin
}

KeyStore_deinit :: proc(store: ^KeyStore) {
	KeyStore_dropRoomChains(store)
	delete(store.path)
	delete(store.loadError)
	delete(store.signedInName)
	for &pin in store.pins {
		KeyPin_deinit(&pin)
	}
	delete(store.pins)
	delete(store.rooms)
	delete(store.directConversations)
	delete(store.cacheFiles)
	delete(store.sync.seen)
	delete(store.lostDevices)
	delete(store.takenBack)
	delete(store.lostAnswers)
	KeyStore_dropNames(store)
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
// chains, its path and the ML-KEM keys in memory (the pins keep their digests). The sign-in number
// goes with it: a profile restored from the backup is a copy if the first one has signed in since.
// Over the same account's profile the higher number counts (keyBackupKeepLearned). The sync's part
// stays here, so a restored profile asks which direct conversations changed from the beginning.
// What is known of lost computers goes with it (keystore_lost.odin): without that nobody would ask
// about the people whom a thief let into the rooms.
KeyStore_cloneForBackup :: proc(store: KeyStore) -> KeyStore {
	clone := KeyStore {
		loaded          = true,
		serverPublicKey = store.serverPublicKey,
		writable        = true,
		signInNumber    = store.signInNumber,
		signedInName    = strings.clone(store.signedInName),
	}
	reserve(&clone.pins, len(store.pins))
	for pin in store.pins {
		append(&clone.pins, KeyPin_clone(pin))
	}
	append(&clone.rooms, ..store.rooms[:])
	append(&clone.directConversations, ..store.directConversations[:])
	append(&clone.cacheFiles, ..store.cacheFiles[:])
	append(&clone.lostDevices, ..store.lostDevices[:])
	append(&clone.takenBack, ..store.takenBack[:])
	append(&clone.lostAnswers, ..store.lostAnswers[:])
	for entry in store.names {
		KeyStore_setName(&clone, entry.kind, entry.id, entry.name)
	}
	// The cache file that goes with it says how far it is complete, and this may be ahead of it.
	KeyStore_forgetSync(&clone)
	return clone
}

// Forgets how far the messages of store's server are fetched, but not which files there are.
KeyStore_forgetSync :: proc(store: ^KeyStore) {
	for &file in store.cacheFiles {
		file.cursor, file.mark, file.syncAgain = 0, 0, false
	}
	delete(store.sync.seen)
	store.sync = {}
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

// Adds or replaces userID's pin, and takes it over. Callers decide when a replacement is allowed
// (design 3.4); this only stores it, with the ML-KEM keys that the given pin has in memory.
KeyStore_setPin :: proc(store: ^KeyStore, pin: KeyPin) {
	if existing, ok := KeyStore_pin(store, pin.userID); ok {
		KeyPin_deinit(existing)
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
	saysNothing := file.fileID == {} && file.endedAt == 0 && !file.syncAgain
	for existing, index in store.cacheFiles {
		if existing.kind != file.kind || existing.id != file.id {
			continue
		}
		if saysNothing {
			ordered_remove(&store.cacheFiles, index)
			KeyStore_dropUnusedNames(store)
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
	store.signInNumber = file.sign_in_number
	store.signedInName = strings.clone(file.signed_in_name)
	reserve(&store.pins, len(file.users))
	for user in file.users {
		pin, pinOK := keyPinFromFile(user)
		if !pinOK || KeyStore_pinIndex(store, user.user_id) >= 0 {
			KeyPin_deinit(&pin)
			KeyStore_refuseWrites(&store, "the key store file has an invalid user entry")
			continue
		}
		if file.format < 15 && len(pin.bundles) > 0 {
			pin.heardAt = pin.firstSeen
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
		if len(fileChain.device_key) > 0 {
			idOK &&= common.decodeHexIntoBuffer(fileChain.device_key, chain.deviceKey[:])
		}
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
			cursor       = cacheFile.cursor.? or_else 0,
			mark         = cacheFile.mark.? or_else 0,
			syncAgain    = cacheFile.sync_again.? or_else false,
		}
		idOK := common.decodeHexIntoBuffer(cacheFile.file_id, entry.fileID[:])
		_, isDuplicate := KeyStore_cacheFile(&store, entry.kind, entry.id)
		cursorOK := entry.mark >= 0 && entry.mark <= entry.cursor
		if isRoom == isDirect || entry.id <= 0 || !idOK || !cursorOK || isDuplicate {
			KeyStore_refuseWrites(&store, "the key store file has an invalid cache file entry")
			continue
		}
		append(&store.cacheFiles, entry)
	}
	if !keyStoreSyncFromFile(file.sync, &store.sync) {
		KeyStore_refuseWrites(&store, "the key store file has an invalid sync entry")
	}
	for text in file.lost_devices {
		data: [common.LOST_DEVICE_SIZE]u8
		lost, lostOK := common.LostDevice{}, common.decodeHexIntoBuffer(text, data[:])
		if lostOK {
			lost, lostOK = common.decodeLostDevice(data[:])
		}
		if !lostOK || len(store.lostDevices) >= LOST_DEVICES_MAX {
			KeyStore_refuseWrites(&store, "the key store file has an invalid lost device")
			continue
		}
		append(&store.lostDevices, lost)
	}
	for fileEntry in file.taken_back {
		entry, entryOK := keyStoreTakenBackFromFile(fileEntry)
		if !entryOK || KeyStore_takenBackOf(&store, entry.userID) != nil {
			KeyStore_refuseWrites(&store, "the key store file has an invalid taken back entry")
			continue
		}
		append(&store.takenBack, entry)
	}
	for fileAnswer in file.lost_answers {
		answer, answerOK := keyStoreLostAnswerFromFile(fileAnswer)
		if !answerOK || !KeyStore_hearLostAnswer(&store, answer) {
			KeyStore_refuseWrites(&store, "the key store file has an invalid answer")
		}
	}
	for fileName in file.names {
		if !keyStoreNameFromFile(&store, fileName) {
			KeyStore_refuseWrites(&store, "the key store file has an invalid name")
		}
	}
	return store
}

@(private = "file")
keyStoreSyncFromFile :: proc(file: KeyStoreFileSync, sync: ^KeyStoreSync) -> bool {
	if len(file.history_id) == 0 {
		return true // An older format, or a server that was never asked
	}
	if file.direct_cursor < 0 || file.signed_in_seconds < 0 {
		return false
	}
	common.decodeHexIntoBuffer(file.history_id, sync.historyID[:]) or_return
	sync.directCursor = file.direct_cursor
	sync.signedInSeconds = file.signed_in_seconds
	for entry in file.seen {
		roomID, isRoom := entry.room_id.?
		peerUserID, isDirect := entry.peer_user_id.?
		seen := KeyStoreSeen {
			kind      = isRoom ? .Room : .Direct,
			id        = isRoom ? roomID : peerUserID,
			changeID  = entry.change_id,
			atSeconds = entry.seconds,
		}
		if isRoom == isDirect || seen.id <= 0 || seen.changeID <= 0 || seen.atSeconds < 0 {
			return false
		}
		append(&sync.seen, seen)
	}
	return true
}

@(private = "file")
keyStoreSyncToFile :: proc(sync: KeyStoreSync) -> (file: KeyStoreFileSync) {
	historyID := sync.historyID
	file = {
		history_id        = common.encodeBytesToHex(historyID[:]),
		direct_cursor     = sync.directCursor,
		signed_in_seconds = sync.signedInSeconds,
		seen              = make([dynamic]KeyStoreFileSeen, 0, len(sync.seen)),
	}
	for seen in sync.seen {
		entry := KeyStoreFileSeen {
			change_id = seen.changeID,
			seconds   = seen.atSeconds,
		}
		if seen.kind == .Room {
			entry.room_id = seen.id
		} else {
			entry.peer_user_id = seen.id
		}
		append(&file.seen, entry)
	}
	return
}

// One user entry of any format. The pin is owned, also when ok is false.
@(private = "file")
keyPinFromFile :: proc(user: KeyStoreFileUser) -> (pin: KeyPin, ok: bool) {
	accountKey := common.identityPublicKeyFromHex(user.identity_public_key) or_return
	pin.userID = user.user_id
	pin.verified = user.verified
	pin.firstSeen = user.first_seen
	pin.restoredFrom = user.restored_from.? or_else 0
	pin.known = keyPinListsFromFile(user, accountKey) or_return
	if createdAt, isOlderFormat := user.encryption_key_created_at.?; isOlderFormat {
		append(
			&pin.bundles,
			keyPinBundleFromFile(
				KeyStoreFileBundle {
					encryption_public_key = user.encryption_public_key,
					created_at = createdAt,
					kem_algorithm = user.kem_algorithm,
					kem_public_key_sha256 = user.kem_public_key_sha256,
				},
				accountKey,
			) or_return,
		)
	}
	for fileBundle in user.bundles {
		bundle := keyPinBundleFromFile(fileBundle, accountKey) or_return
		if KeyPin_bundle(&pin, bundle.deviceKey) != nil ||
		   len(pin.bundles) >= common.DEVICES_EVER_MAX {
			return pin, false
		}
		reserve(&pin.bundles, len(user.bundles))
		append(&pin.bundles, bundle)
	}
	for fileAwaited in user.awaited_device_lists {
		awaited: KeyPinAwaitedList
		common.decodeHexIntoBuffer(fileAwaited.name, awaited.name[:]) or_return
		common.decodeHexIntoBuffer(fileAwaited.device_key, awaited.deviceKey[:]) or_return
		append(&pin.awaited, awaited)
	}
	pin.keyChanged = user.key_changed.? or_else false
	for fileSource in user.told_by {
		source := keyPinSourceFromFile(fileSource) or_return
		if len(pin.sources) >= common.DEVICES_EVER_MAX {
			return pin, false
		}
		append(&pin.sources, source)
	}
	pin.heardAt = user.heard_at.? or_else 0
	pin.replacedAt = user.account_key_replaced_at.? or_else 0
	if pin.heardAt < 0 || pin.replacedAt < 0 {
		return pin, false
	}
	for fileLate in user.heard_late {
		late := KeyPinHeardLate {
			heardAt = fileLate.heard_at,
		}
		common.decodeHexIntoBuffer(fileLate.device_key, late.deviceKey[:]) or_return
		if late.heardAt <= 0 || len(pin.heardLate) >= common.DEVICES_EVER_MAX {
			return pin, false
		}
		append(&pin.heardLate, late)
	}
	// A pin without a bundle has a device list: the account has a new device key and no bundle by
	// it yet. Or another device of this account knew the account key, and that is all so far.
	return pin,
		user.user_id > 0 &&
		(len(pin.bundles) > 0 || len(pin.known.devices) > 0 || len(pin.sources) > 0)
}

@(private = "file")
keyPinBundleFromFile :: proc(
	file: KeyStoreFileBundle,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	bundle: KeyPinBundle,
	ok: bool,
) {
	bundle.deviceKey = common.DevicePublicKeyBytes(accountKey)
	bundle.createdAt = file.created_at
	if len(file.device_key) > 0 {
		common.decodeHexIntoBuffer(file.device_key, bundle.deviceKey[:]) or_return
	}
	common.decodeHexIntoBuffer(
		file.encryption_public_key,
		bundle.encryptionPublicKey[:],
	) or_return
	// Both kem fields or neither, the algorithm one this build knows.
	if algorithm, hasAlgorithm := file.kem_algorithm.?; hasAlgorithm {
		if algorithm != int(common.KEMAlgorithm.MLKEM768) {
			return bundle, false
		}
		bundle.kemAlgorithm = .MLKEM768
		common.decodeHexIntoBuffer(file.kem_public_key_sha256, bundle.kemDigest[:]) or_return
	} else if len(file.kem_public_key_sha256) > 0 {
		return bundle, false
	}
	names: [common.DEVICE_LISTS_NAMED_MAX]common.DeviceListName
	decoded := deviceListNamesFromHex(file.device_lists, names[:]) or_return
	bundle.lists = common.DeviceListNames {
		names = names,
		count = len(decoded),
	}
	return bundle, common.deviceListNamesAreValid(decoded)
}

@(private = "file")
keyPinListsFromFile :: proc(
	user: KeyStoreFileUser,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	known: common.KnownDeviceLists,
	ok: bool,
) {
	if len(user.devices) == 0 &&
	   len(user.device_lists) == 0 &&
	   len(user.older_device_lists) == 0 {
		return common.KnownDeviceLists_init(accountKey), true
	}
	entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
	entryBytes := keyStoreHexTemp(user.devices) or_return
	devices := common.decodeDeviceEntries(entryBytes, entries[:]) or_return
	lists := make([dynamic][]u8, 0, len(user.device_lists), context.temp_allocator)
	for list in user.device_lists {
		append(&lists, keyStoreHexTemp(list) or_return)
	}
	older: [common.DEVICE_LISTS_KNOWN_MAX]common.DeviceListName
	olderNames := deviceListNamesFromHex(user.older_device_lists, older[:]) or_return
	held := make([dynamic]common.DeviceListName, 0, 4, context.temp_allocator)
	for bundle in user.bundles {
		names: [common.DEVICE_LISTS_NAMED_MAX]common.DeviceListName
		for name in deviceListNamesFromHex(bundle.device_lists, names[:]) or_return {
			if len(held) < common.DEVICE_LISTS_HELD_MAX &&
			   !common.deviceListNamesHave(held[:], name) {
				append(&held, name)
			}
		}
	}
	known = common.KnownDeviceLists_restore(
		accountKey,
		devices,
		lists[:],
		olderNames,
		held[:],
	) or_return
	if !readAccountKeySuccessor(&known, user.account_key_successor) {
		common.KnownDeviceLists_deinit(&known)
		return known, false
	}
	return known, true
}

// The bytes of text in the temp allocator.
@(private = "file")
keyStoreHexTemp :: proc(text: string) -> (data: []u8, ok: bool) {
	data = make([]u8, len(text) / 2, context.temp_allocator)
	return data, common.decodeHexIntoBuffer(text, data)
}

// Names one after another in hex. False if they are not whole or more than names can take.
@(private = "file")
deviceListNamesFromHex :: proc(
	text: string,
	names: []common.DeviceListName,
) -> (
	decoded: []common.DeviceListName,
	ok: bool,
) {
	HEX_SIZE :: 2 * common.DEVICE_LIST_NAME_SIZE
	count := len(text) / HEX_SIZE
	if len(text) % HEX_SIZE != 0 || count > len(names) {
		return nil, false
	}
	for index in 0 ..< count {
		common.decodeHexIntoBuffer(
			text[index * HEX_SIZE:][:HEX_SIZE],
			names[index][:],
		) or_return
	}
	return names[:count], true
}

@(private = "file")
deviceListNamesToHex :: proc(names: []common.DeviceListName) -> string {
	names := names
	if len(names) == 0 {
		return ""
	}
	return common.encodeBytesToHex(slice.to_bytes(names))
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

// Loads the store at path for serverPublicKey. Only a missing file is an empty, writable store;
// path "" is a store kept in memory only. Takes ownership of path. One that was read and is damaged
// is used read-only. Not ok: the file is there and cannot be read, because another program has it
// open for instance, so nobody knows what is in it, and store is not loaded.
keyStoreLoad :: proc(
	path: string,
	serverPublicKey: common.IdentityPublicKeyBytes,
) -> (
	store: KeyStore,
	ok: bool,
) #optional_ok {
	data: []u8
	state := StartFileState.Missing
	if len(path) > 0 {
		data, state, _ = startFileRead(path)
	}
	switch state {
	case .Read:
	case .Missing:
		store = {
			loaded          = true,
			serverPublicKey = serverPublicKey,
			path            = path,
			writable        = true,
		}
		return store, true
	case .InUse, .Failed:
		delete(path)
		return {}, false
	}
	defer {
		wipeBytes(data)
		delete(data)
	}
	store = keyStoreParse(data, serverPublicKey)
	store.path = path
	if !store.writable {
		fmt.printfln("[Warning] Key store %s is used read-only: %s", path, store.loadError)
	}
	return store, true
}

// What there is to say of a key store of the servers in config that is there and cannot be read,
// also after waiting for it; kind .None without one. The caller frees it.
Config_unreadKeyStore :: proc(config: Config, profileDir: string) -> ConfigError {
	directory := keyStoreDirForProfile(profileDir, config)
	defer delete(directory)
	for server in config.servers {
		if len(server.pinned_server_fingerprint) == 0 {
			continue
		}
		path := keyStorePath(directory, server.pinned_server_fingerprint)
		defer delete(path)
		if err := startFileError(path, startFileLook(path)); err.kind != .None {
			return err
		}
	}
	return {}
}

// The file's bytes for store. The caller frees them.
keyStoreEncode :: proc(store: KeyStore) -> ([]u8, bool) {
	serverKey := store.serverPublicKey
	file := KeyStoreFile {
		format               = KEY_STORE_FORMAT,
		server_public_key    = common.encodeBytesToHex(serverKey[:]),
		sign_in_number       = store.signInNumber,
		signed_in_name       = strings.clone(store.signedInName),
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
	for pin in store.pins {
		append(&file.users, keyPinToFile(pin))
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
		deviceKey := chain.deviceKey
		append(
			&file.room_chains,
			KeyStoreFileRoomChain {
				room_id = chain.roomID,
				epoch = chain.epoch,
				sender_user_id = chain.senderUserID,
				device_key = deviceKey == {} ? "" : common.encodeBytesToHex(deviceKey[:]),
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
		if cacheFile.cursor != 0 {
			entry.cursor = cacheFile.cursor
		}
		if cacheFile.mark != 0 {
			entry.mark = cacheFile.mark
		}
		if cacheFile.syncAgain {
			entry.sync_again = true
		}
		append(&file.cache_files, entry)
	}
	file.sync = keyStoreSyncToFile(store.sync)
	for lost in store.lostDevices {
		append(&file.lost_devices, lostDeviceToHex(lost))
	}
	for entry in store.takenBack {
		append(&file.taken_back, keyStoreTakenBackToFile(entry))
	}
	for answer in store.lostAnswers {
		append(&file.lost_answers, keyStoreLostAnswerToFile(answer))
	}
	for entry in store.names {
		append(&file.names, keyStoreNameToFile(entry))
	}
	data, err := marshalSecretJSON(file, {pretty = true})
	if err != nil {
		return nil, false
	}
	return data, true
}

@(private = "file")
keyPinToFile :: proc(pin: KeyPin) -> KeyStoreFileUser {
	accountKey := pin.known.accountKey
	user := KeyStoreFileUser {
		user_id             = pin.userID,
		identity_public_key = common.encodeBytesToHex(accountKey[:]),
		verified            = pin.verified,
		first_seen          = pin.firstSeen,
		bundles             = make([dynamic]KeyStoreFileBundle, 0, len(pin.bundles)),
		older_device_lists  = deviceListNamesToHex(pin.known.older[:]),
	}
	if pin.restoredFrom != 0 {
		user.restored_from = pin.restoredFrom
	}
	known := pin.known
	user.account_key_successor = accountKeySuccessorText(&known)
	for pinned in pin.bundles {
		bundle := pinned
		file := KeyStoreFileBundle {
			encryption_public_key = common.encodeBytesToHex(bundle.encryptionPublicKey[:]),
			created_at            = bundle.createdAt,
			device_lists          = deviceListNamesToHex(bundle.lists.names[:bundle.lists.count]),
		}
		if common.IdentityPublicKeyBytes(bundle.deviceKey) != accountKey {
			file.device_key = common.encodeBytesToHex(bundle.deviceKey[:])
		}
		if bundle.kemAlgorithm != .None {
			file.kem_algorithm = int(bundle.kemAlgorithm)
			file.kem_public_key_sha256 = common.encodeBytesToHex(bundle.kemDigest[:])
		}
		append(&user.bundles, file)
	}
	if len(pin.known.devices) > 0 {
		buffer: [common.DEVICES_EVER_MAX * common.DEVICE_ENTRY_SIZE]u8
		user.devices = common.encodeBytesToHex(
			common.encodeDeviceEntries(pin.known.devices[:], buffer[:]),
		)
	}
	for list in pin.known.lists {
		append(&user.device_lists, common.encodeBytesToHex(list.data))
	}
	for pinAwaited in pin.awaited {
		awaited := pinAwaited
		append(
			&user.awaited_device_lists,
			KeyStoreFileAwaited {
				name = common.encodeBytesToHex(awaited.name[:]),
				device_key = common.encodeBytesToHex(awaited.deviceKey[:]),
			},
		)
	}
	if pin.keyChanged {
		user.key_changed = true
	}
	for source in pin.sources {
		append(&user.told_by, keyPinSourceToFile(source))
	}
	if pin.heardAt != 0 {
		user.heard_at = pin.heardAt
	}
	if pin.replacedAt != 0 {
		user.account_key_replaced_at = pin.replacedAt
	}
	for pinLate in pin.heardLate {
		late := pinLate
		append(
			&user.heard_late,
			KeyStoreFileHeardLate {
				device_key = common.encodeBytesToHex(late.deviceKey[:]),
				heard_at = late.heardAt,
			},
		)
	}
	return user
}

// Writes the store to its file. A store kept in memory needs no write and returns true; a
// read-only one is never written and returns false with why.
KeyStore_save :: proc(
	store: ^KeyStore,
	options := FileWriteOptions{},
) -> (
	ok: bool,
	reason: string,
) {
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
	return keyStoreWriteFile(store.path, data, options)
}

// Whether the store's file says what the store does. A store kept in memory needs none.
KeyStore_isOnDisk :: proc(store: KeyStore) -> bool {
	if len(store.path) == 0 {
		return true
	}
	onDisk, state, _ := startFileRead(store.path, waits = false)
	defer common.wipeAndDeleteBytes(&onDisk)
	data, encodeOK := keyStoreEncode(store)
	defer common.wipeAndDeleteBytes(&data)
	return encodeOK && state == .Read && slice.equal(data, onDisk)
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
		if .Quiet not_in options {
			fmt.println("[Error] Failed to write the key store:", err)
		}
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
