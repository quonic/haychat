package client

import "../common"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:testing"

// The key store's format number and what belongs to it (keystore.odin). Two branches that both add
// something take the same next number, and merge without a conflict: a build of the one then reads
// the other's file as its own and drops what it does not know. That nearly happened between the
// message cache's format 6 (#85) and the devices' (#86), which is 7 for that reason.

// A format 6 file as the build that brought it in wrote it (a44347b2).
@(private = "file")
FORMAT_6_FILE :: `{
	"format": 6,
	"server_public_key": "1111111111111111111111111111111111111111111111111111111111111111",
	"users": [
		{
			"user_id": 2,
			"identity_public_key": "2222222222222222222222222222222222222222222222222222222222222222",
			"encryption_public_key": "3333333333333333333333333333333333333333333333333333333333333333",
			"encryption_key_created_at": 1731600000,
			"kem_algorithm": 1,
			"kem_public_key_sha256": "4444444444444444444444444444444444444444444444444444444444444444",
			"verified": true,
			"first_seen": 1731500000
		}
	],
	"rooms": [
		{
			"room_id": 5,
			"log_version": 3,
			"log_head_hash": "5555555555555555555555555555555555555555555555555555555555555555"
		}
	],
	"room_chains": [
		{
			"room_id": 5,
			"epoch": 3,
			"sender_user_id": 2,
			"chain_id": "66666666666666666666666666666666",
			"start_index": 0,
			"chain_key": "7777777777777777777777777777777777777777777777777777777777777777"
		}
	],
	"direct_conversations": [
		{
			"peer_user_id": 2,
			"encrypted": true
		}
	],
	"cache_files": [
		{
			"room_id": 5,
			"file_id": "88888888888888888888888888888888",
			"last_sequence": 812,
			"erase_at": 1731700000,
			"ended_at": 1731700001
		},
		{
			"peer_user_id": 2,
			"file_id": "99999999999999999999999999999999",
			"last_sequence": 3
		}
	]
}
`

// The files of FORMAT_6_FILE.
@(private = "file")
format6CacheFiles := []KeyStoreCacheFile {
	{
		kind = .Room,
		id = 5,
		fileID = 0x88,
		lastSequence = 812,
		eraseAt = 1_731_700_000,
		endedAt = 1_731_700_001,
	},
	{kind = .Direct, id = 2, fileID = 0x99, lastSequence = 3},
}

// Every key that a file of KEY_STORE_FORMAT can have. Whoever changes this list needs a new format
// number, and whoever merges two such changes has to look at both.
@(test)
testKeyStoreFormatHasTheseFields :: proc(t: ^testing.T) {
	KEYS :: `cache_files.cursor
cache_files.ended_at
cache_files.erase_at
cache_files.file_id
cache_files.last_sequence
cache_files.mark
cache_files.peer_user_id
cache_files.room_id
cache_files.sync_again
direct_conversations.encrypted
direct_conversations.peer_user_id
format
lost_answers.answered_at
lost_answers.device_key
lost_answers.did
lost_answers.heard_at
lost_answers.room_id
lost_answers.stays
lost_answers.told_by
lost_answers.user_id
lost_devices
names.name
names.room_id
names.user_id
room_chains.chain_id
room_chains.chain_key
room_chains.device_key
room_chains.epoch
room_chains.room_id
room_chains.sender_user_id
room_chains.start_index
rooms.log_head_hash
rooms.log_version
rooms.room_id
server_public_key
sign_in_number
signed_in_name
sync.direct_cursor
sync.history_id
sync.seen.change_id
sync.seen.peer_user_id
sync.seen.room_id
sync.seen.seconds
sync.signed_in_seconds
taken_back.at
taken_back.device_key
taken_back.key
taken_back.mark
taken_back.user_id
users.account_key_replaced_at
users.account_key_successor
users.awaited_device_lists.device_key
users.awaited_device_lists.name
users.bundles.created_at
users.bundles.device_key
users.bundles.device_lists
users.bundles.encryption_public_key
users.bundles.kem_algorithm
users.bundles.kem_public_key_sha256
users.device_lists
users.devices
users.encryption_key_created_at
users.encryption_public_key
users.first_seen
users.heard_at
users.heard_late.device_key
users.heard_late.heard_at
users.identity_public_key
users.kem_algorithm
users.kem_public_key_sha256
users.key_changed
users.older_device_lists
users.restored_from
users.told_by.device_key
users.told_by.verified_at
users.told_by.via
users.told_by.vouched_at
users.user_id
users.verified`
	keys := make([dynamic]string, 0, 64, context.temp_allocator)
	collectKeys(KeyStoreFile, "", &keys)
	slice.sort(keys[:])
	testing.expect_value(t, KEY_STORE_FORMAT, 16)
	testing.expect_value(t, strings.join(keys[:], "\n", context.temp_allocator), KEYS)
}

@(private = "file")
collectKeys :: proc(type: typeid, prefix: string, keys: ^[dynamic]string) {
	for field in reflect.struct_fields_zipped(type) {
		name := field.name
		if tag := reflect.struct_tag_get(field.tag, "json"); len(tag) > 0 {
			name = strings.split(tag, ",", context.temp_allocator)[0]
		}
		name = fmt.tprintf("%s%s", prefix, name)
		base := reflect.type_info_base(field.type)
		list, isList := base.variant.(^reflect.Type_Info_Dynamic_Array)
		if isList && reflect.is_struct(list.elem) {
			collectKeys(list.elem.id, fmt.tprintf("%s.", name), keys)
		} else if reflect.is_struct(base) {
			collectKeys(base.id, fmt.tprintf("%s.", name), keys)
		} else {
			append(keys, name)
		}
	}
}

// A file from before the devices loads with its cache files, and keeps them when it is written as
// the current format.
@(test)
testKeyStoreFormat6FileKeepsItsCacheFiles :: proc(t: ^testing.T) {
	file := FORMAT_6_FILE
	serverKey, _ := keyStoreFileServerKey(transmute([]u8)file)
	store := keyStoreParse(transmute([]u8)file, serverKey)
	defer KeyStore_deinit(&store)
	testing.expectf(t, store.writable, "expected a writable store, got %q", store.loadError)
	expectFormat6(t, &store, "the format 6 file")

	data, encoded := keyStoreEncode(store)
	testing.expect(t, encoded, "expected the store to encode")
	defer delete(data)
	testing.expect(t, strings.contains(string(data), `"format": 16`), "expected format 16 written")
	again := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&again)
	testing.expectf(t, again.writable, "expected a writable store, got %q", again.loadError)
	expectFormat6(t, &again, "the same as format 16")
}

@(private = "file")
expectFormat6 :: proc(t: ^testing.T, store: ^KeyStore, what: string) {
	testing.expectf(
		t,
		slice.equal(store.cacheFiles[:], format6CacheFiles),
		"%s: expected its cache files, got %v",
		what,
		store.cacheFiles,
	)
	pin, hasPin := KeyStore_pin(store, 2)
	testing.expectf(
		t,
		hasPin &&
		pin.verified &&
		pin.known.accountKey[0] == 0x22 &&
		len(pin.bundles) == 1 &&
		pin.bundles[0].deviceKey == common.DevicePublicKeyBytes(pin.known.accountKey) &&
		pin.bundles[0].encryptionPublicKey[0] == 0x33 &&
		pin.bundles[0].kemDigest[0] == 0x44 &&
		pin.bundles[0].createdAt == 1_731_600_000,
		"%s: expected its pin, got %v",
		what,
		pin,
	)
	testing.expectf(
		t,
		KeyStore_roomHead(store^, 5).version == 3 &&
		len(store.roomChains) == 1 &&
		KeyStore_conversationEncrypted(store^, 2) &&
		store.signInNumber == 0 &&
		store.signedInName == "",
		"%s: expected its room, its chain, its conversation and no sign-in",
		what,
	)
}

// The current format has the cache's side and the devices' at once. A file of the build that had
// only the devices, and so no cache_files at all, loads as well.
@(test)
testKeyStoreFormat7HasBothSides :: proc(t: ^testing.T) {
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := testDeviceAccount(2)
	phone := TestDeviceAccount_add(&bob, 1_500)
	both := TestDeviceAccount_list(bob, 1_500)
	TestDeviceAccount_add(&bob, 1_800)
	keptBack := TestDeviceAccount_list(bob, 1_800)
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
		signInNumber    = 12,
		signedInName    = strings.clone("alice"),
	}
	defer KeyStore_deinit(&store)
	pin := KeyPin_init(2, TestDeviceAccount_key(bob))
	first := testBundleOf(bob, bob.first, serverKey, 1_600, both)
	ofPhone := testBundleOf(bob, phone, serverKey, 1_900, keptBack)
	KeyPin_takeKeys(&pin, serverKey, {first, ofPhone}, {both}, true)
	testing.expect(
		t,
		len(pin.known.lists) == 1 && len(pin.awaited) == 1,
		"expected a list and a wait in the pin",
	)
	KeyStore_setPin(&store, pin)

	expectSame :: proc(t: ^testing.T, store: ^KeyStore, data: []u8, what: string) {
		parsed := keyStoreParse(data, store.serverPublicKey)
		defer KeyStore_deinit(&parsed)
		read, _ := KeyStore_pin(&parsed, 2)
		kept, _ := KeyStore_pin(store, 2)
		testing.expectf(
			t,
			parsed.writable &&
			parsed.signInNumber == 12 &&
			parsed.signedInName == "alice" &&
			testKeyPinText(read) == testKeyPinText(kept),
			"%s: expected the devices' side back, got %v (%q)",
			what,
			read,
			parsed.loadError,
		)
		testing.expectf(
			t,
			slice.equal(parsed.cacheFiles[:], store.cacheFiles[:]),
			"%s: expected the cache's side back, got %v",
			what,
			parsed.cacheFiles,
		)
	}

	// Without the cache's side: as that build wrote it.
	data, encoded := keyStoreEncode(store)
	testing.expect(t, encoded, "expected the store to encode")
	defer delete(data)
	withoutKey, wasThere := strings.replace(
		string(data),
		",\n\t\"cache_files\": []",
		"",
		1,
		context.temp_allocator,
	)
	testing.expect(t, wasThere, "expected an empty cache_files list at the end of the file")
	expectSame(t, &store, transmute([]u8)withoutKey, "a file without cache_files")

	for file in format6CacheFiles {
		KeyStore_setCacheFile(&store, file)
	}
	full, fullEncoded := keyStoreEncode(store)
	testing.expect(t, fullEncoded, "expected the store to encode")
	defer delete(full)
	expectSame(t, &store, full, "both sides")
}

// How far the message sync is (format 8, #85 F2) comes back as it was, and a file without it, of an
// older build, says that nothing was fetched yet.
@(test)
testKeyStoreFormat8HasTheSync :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	_, serverKey, _ := common.generateIdentityKeyPair()
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	files := [?]KeyStoreCacheFile {
		{kind = .Room, id = 5, fileID = 0x55, lastSequence = 812, cursor = 40210, mark = 40198},
		{kind = .Direct, id = 2, fileID = 0x22, lastSequence = 3, syncAgain = true},
		// Only that it has to be read again, before the first file.
		{kind = .Direct, id = 3, syncAgain = true},
	}
	for file in files {
		KeyStore_setCacheFile(&store, file)
	}
	store.sync.historyID = 0x77
	store.sync.directCursor = 40180
	store.sync.signedInSeconds = 90210
	append(
		&store.sync.seen,
		KeyStoreSeen{kind = .Room, id = 5, changeID = 40215, atSeconds = 86_400},
		KeyStoreSeen{kind = .Room, id = 5, changeID = 40220, atSeconds = 90_000},
		KeyStoreSeen{kind = .Direct, id = 2, changeID = 7, atSeconds = 90_100},
	)
	data, encoded := keyStoreEncode(store)
	testing.expect(t, encoded, "expected the store to encode")
	defer delete(data)
	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	testing.expectf(t, parsed.writable, "expected a writable store, got %q", parsed.loadError)
	testing.expectf(t, slice.equal(parsed.cacheFiles[:], files[:]), "got %v", parsed.cacheFiles)
	testing.expect_value(t, parsed.sync.historyID, store.sync.historyID)
	testing.expect_value(t, parsed.sync.directCursor, 40180)
	testing.expect_value(t, parsed.sync.signedInSeconds, 90210)
	testing.expectf(
		t,
		slice.equal(parsed.sync.seen[:], store.sync.seen[:]),
		"got %v",
		parsed.sync.seen,
	)

	// As the build before wrote it.
	text := string(data)
	at := strings.index(text, ",\n\t\"sync\": {")
	testing.expect(t, at > 0, "expected sync at the end of the file")
	older := fmt.tprintf("%s\n}", text[:at])
	wasThere: bool
	older, wasThere = strings.replace(
		older,
		`"format": 16`,
		`"format": 7`,
		1,
		context.temp_allocator,
	)
	testing.expect(t, wasThere, "expected the format in the file")
	without := keyStoreParse(transmute([]u8)older, serverKey)
	defer KeyStore_deinit(&without)
	testing.expectf(t, without.writable, "expected a writable store, got %q", without.loadError)
	testing.expect(
		t,
		without.sync.historyID == {} &&
		without.sync.directCursor == 0 &&
		without.sync.signedInSeconds == 0 &&
		len(without.sync.seen) == 0,
		"expected nothing of a sync",
	)

	// What cannot be is not written over.
	for change in ([][2]string {
			{`"direct_cursor": 40180`, `"direct_cursor": -1`},
			{`"signed_in_seconds": 90210`, `"signed_in_seconds": -1`},
			{`"change_id": 7`, `"change_id": 0`},
			{`"seconds": 90100`, `"seconds": -5`},
			{`"cursor": 40210`, `"cursor": -1`},
			{`"mark": 40198`, `"mark": 40211`},
			{`"mark": 40198`, `"mark": -1`},
			{`"history_id": "`, `"history_id": "0`},
		}) {
		changed, isThere := strings.replace(text, change[0], change[1], 1, context.temp_allocator)
		testing.expectf(t, isThere, "expected %s in the file", change[0])
		refused := keyStoreParse(transmute([]u8)changed, serverKey)
		testing.expectf(t, !refused.writable, "expected %s refused", change[1])
		KeyStore_deinit(&refused)
	}
}

// A format 8 file (protocol 54) keeps its cursors, its marks and what the sync knows, so nothing is
// read a second time: every message up to there was judged as it would be now, because until then
// only the account key wrote in encrypted rooms. Its chains are the account key's.
@(test)
testKeyStoreFormat8FileKeepsItsSync :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	_, serverKey, _ := common.generateIdentityKeyPair()
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	file := KeyStoreCacheFile {
		kind         = .Room,
		id           = 5,
		fileID       = 0x55,
		lastSequence = 812,
		cursor       = 40210,
		mark         = 40198,
	}
	KeyStore_setCacheFile(&store, file)
	store.sync.historyID = 0x77
	store.sync.directCursor = 40180
	store.sync.signedInSeconds = 90210
	seen := KeyStoreSeen{kind = .Room, id = 5, changeID = 40215, atSeconds = 86_400}
	append(&store.sync.seen, seen)
	chain := KeyStoreRoomChain {
		roomID       = 5,
		epoch        = 3,
		senderUserID = 2,
		chainID      = 0x66,
		startIndex   = 4,
		chainKey     = 0x99,
	}
	KeyStore_addRoomChain(&store, chain)
	data, encoded := keyStoreEncode(store)
	testing.expect(t, encoded, "expected the store to encode")
	defer delete(data)
	testing.expect(t, !strings.contains(string(data), "device_key"), "expected nothing of format 9")
	text, wasThere := strings.replace(
		string(data),
		`"format": 16`,
		`"format": 8`,
		1,
		context.temp_allocator,
	)
	testing.expect(t, wasThere, "expected the format in the file")

	parsed := keyStoreParse(transmute([]u8)text, serverKey)
	defer KeyStore_deinit(&parsed)
	testing.expectf(t, parsed.writable, "expected a writable store, got %q", parsed.loadError)
	testing.expectf(
		t,
		len(parsed.cacheFiles) == 1 && parsed.cacheFiles[0] == file,
		"expected the cursor and the mark, got %v",
		parsed.cacheFiles,
	)
	testing.expect(
		t,
		parsed.sync.historyID == store.sync.historyID &&
		parsed.sync.directCursor == 40180 &&
		parsed.sync.signedInSeconds == 90210 &&
		len(parsed.sync.seen) == 1 &&
		parsed.sync.seen[0] == seen,
		"expected the sync as it was",
	)
	testing.expectf(
		t,
		len(parsed.roomChains) == 1 && parsed.roomChains[0] == chain,
		"expected the account key's chain, got %v",
		parsed.roomChains,
	)
	again, againEncoded := keyStoreEncode(parsed)
	defer delete(again)
	testing.expect(t, againEncoded && string(again) == string(data), "expected format 16 written")
}

// A pin that came with a key backup says when that was made, until the contact was heard from. A
// file from before has no such date, and a pin without one writes none.
@(test)
testKeyStoreKeepsTheBackupDate :: proc(t: ^testing.T) {
	older := FORMAT_6_FILE
	serverKey, _ := keyStoreFileServerKey(transmute([]u8)older)
	store := keyStoreParse(transmute([]u8)older, serverKey)
	defer KeyStore_deinit(&store)
	if !testing.expect(t, len(store.pins) > 0, "expected a pin") {
		return
	}
	testing.expect_value(t, store.pins[0].restoredFrom, 0)
	without, _ := keyStoreEncode(store)
	defer delete(without)
	testing.expect(t, !strings.contains(string(without), "restored_from"), "expected no date")

	store.pins[0].restoredFrom = 1_766_534_400
	data, _ := keyStoreEncode(store)
	defer delete(data)
	again := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&again)
	testing.expect_value(t, again.pins[0].restoredFrom, 1_766_534_400)
}

// What the account's other devices said of a contact, and a pin that has nothing else yet. A file
// of format 10 has neither and is written back as the newest one.
@(test)
testKeyStoreKeepsWhatOtherDevicesSaid :: proc(t: ^testing.T) {
	serverKey := common.IdentityPublicKeyBytes{0 = 0x11}
	store := KeyStore {
		loaded          = true,
		writable        = true,
		serverPublicKey = serverKey,
	}
	defer KeyStore_deinit(&store)
	pin := KeyPin_init(7, common.IdentityPublicKeyBytes{0 = 0x22}, 1_731_600_000)
	pin.keyChanged = true
	direct := KeyPinSource {
		deviceKey = {0 = 0x33},
		vouchedAt = 1_731_600_001,
	}
	passedOn := KeyPinSource {
		deviceKey  = {0 = 0x44},
		verifiedAt = 1_731_600_002,
		viaCount   = 2,
	}
	passedOn.via[0], passedOn.via[1] = {0 = 0x33}, {0 = 0x55}
	append(&pin.sources, direct, passedOn)
	KeyStore_setPin(&store, pin)

	data, encoded := keyStoreEncode(store)
	testing.expect(t, encoded, "expected the store to encode")
	defer delete(data)
	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	testing.expectf(t, parsed.writable, "expected a writable store, got %q", parsed.loadError)
	if testing.expect_value(t, len(parsed.pins), 1) {
		again := parsed.pins[0]
		testing.expect(t, again.keyChanged && !again.verified, "expected the key as changed")
		testing.expectf(
			t,
			len(again.sources) == 2 && again.sources[0] == direct && again.sources[1] == passedOn,
			"expected both devices, got %v",
			again.sources,
		)
	}

	// None of these can come from this build.
	for change in ([][2]string {
		{`"verified_at": 1731600002`, `"verified_at": -1`},
		{`"vouched_at": 1731600001`, `"vouched_at": 0`},
		{`"via": "33`, `"via": "zz`},
		{`"via": "33`, `"via": "3`},
	}) {
		text, wasThere := strings.replace(
			string(data),
			change[0],
			change[1],
			1,
			context.temp_allocator,
		)
		testing.expectf(t, wasThere, "expected %s in the file", change[0])
		damaged := keyStoreParse(transmute([]u8)text, serverKey)
		testing.expectf(t, !damaged.writable, "expected %s to be refused", change[1])
		KeyStore_deinit(&damaged)
	}

	older := FORMAT_6_FILE
	olderKey, _ := keyStoreFileServerKey(transmute([]u8)older)
	without := keyStoreParse(transmute([]u8)older, olderKey)
	defer KeyStore_deinit(&without)
	written, _ := keyStoreEncode(without)
	defer delete(written)
	testing.expect(
		t,
		!strings.contains(string(written), "told_by") &&
		!strings.contains(string(written), "key_changed"),
		"expected nothing of format 11 for a pin that has none of it",
	)
}
