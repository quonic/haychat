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
	KEYS :: `cache_files.ended_at
cache_files.erase_at
cache_files.file_id
cache_files.last_sequence
cache_files.peer_user_id
cache_files.room_id
direct_conversations.encrypted
direct_conversations.peer_user_id
format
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
users.identity_public_key
users.kem_algorithm
users.kem_public_key_sha256
users.older_device_lists
users.user_id
users.verified`
	keys := make([dynamic]string, 0, 64, context.temp_allocator)
	collectKeys(KeyStoreFile, "", &keys)
	slice.sort(keys[:])
	testing.expect_value(t, KEY_STORE_FORMAT, 9)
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
	testing.expect(t, strings.contains(string(data), `"format": 9`), "expected format 9 written")
	again := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&again)
	testing.expectf(t, again.writable, "expected a writable store, got %q", again.loadError)
	expectFormat6(t, &again, "the same as format 9")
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
