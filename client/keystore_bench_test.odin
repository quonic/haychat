package client

import "../common"
import "core:crypto/mlkem"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Key store load and save cost (docs/plan/2026-12-04-post-quantum.md 7.2 and PQ6, #244).
// Skipped unless HAYCHAT_CRYPTO_BENCH=1, like common.testCryptoBench:
//
//   HAYCHAT_CRYPTO_BENCH=1 odin test client -o:speed -define:ODIN_TEST_THREADS=1 \
//       -define:ODIN_TEST_NAMES=client.testKeyStoreBench
//
// Rows "format 4" time today's KeyStore_save (encode, write, rename) and keyStoreLoad (read,
// parse) with 100 and 1000 pins in a temporary directory. Rows "format 5 (projected)" write and
// read the same file with what Q2's pins add (4.4: kem_algorithm and a 1184-byte ML-KEM-768
// public key in hex per pin) through the same JSON encoder and atomic write, and parse every
// pinned ML-KEM key on load as 4.4 says clients will; PQ6 moves Q2 to pinning a digest if such
// a save takes more than 20 ms at 1000 pins. Q2 replaces the projection with its real format.

KEY_STORE_BENCH_ITERATIONS :: 20
KEY_STORE_BENCH_PIN_COUNTS := [?]int{100, 1000}

@(private = "file")
KeyStoreBenchUserV5 :: struct {
	user_id:                   int,
	identity_public_key:       string,
	encryption_public_key:     string,
	encryption_key_created_at: u64,
	kem_algorithm:             int,
	kem_public_key:            string,
	verified:                  bool,
	first_seen:                i64,
}

@(private = "file")
KeyStoreBenchFileV5 :: struct {
	format:            int,
	server_public_key: string,
	users:             [dynamic]KeyStoreBenchUserV5,
}

@(private = "file")
keyStoreBenchFileV5_deinit :: proc(file: ^KeyStoreBenchFileV5) {
	delete(file.server_public_key)
	for user in file.users {
		delete(user.identity_public_key)
		delete(user.encryption_public_key)
		delete(user.kem_public_key)
	}
	delete(file.users)
	file^ = {}
}

@(test)
testKeyStoreBench :: proc(t: ^testing.T) {
	if os.get_env("HAYCHAT_CRYPTO_BENCH", context.temp_allocator) != "1" {
		return
	}
	tempRoot, tempErr := os.temp_directory(context.temp_allocator)
	assert(tempErr == nil, "expected a temp directory")
	dir := fmt.tprintf("%s/haychat-keystore-bench-%d", tempRoot, os.get_pid())
	_ = os.remove_all(dir)
	assert(os.make_directory_all(dir, os.perm(0o700)) == nil, "expected the bench directory")
	defer os.remove_all(dir)

	serverKey: common.IdentityPublicKeyBytes
	serverKey[0] = 0x5a
	maxPins := KEY_STORE_BENCH_PIN_COUNTS[len(KEY_STORE_BENCH_PIN_COUNTS) - 1]
	kemKeys := make([][1184]u8, maxPins)
	defer delete(kemKeys)
	for &key in kemKeys {
		decapsulation: mlkem.Decapsulation_Key
		assert(
			mlkem.decapsulation_key_generate(&decapsulation, .ML_KEM_768),
			"expected an ML-KEM-768 key",
		)
		mlkem.decapsulation_key_encaps_bytes(&decapsulation, key[:])
		mlkem.decapsulation_key_clear(&decapsulation)
	}

	when ODIN_OPTIMIZATION_MODE != .Speed && ODIN_OPTIMIZATION_MODE != .Aggressive {
		fmt.println("[keystore-bench] warning: not built with -o:speed; numbers are not comparable")
	}
	fmt.println("[keystore-bench] | Format | Pins | File bytes | Save ms | Encode ms | Load ms |")
	fmt.println("[keystore-bench] | --- | --- | --- | --- | --- | --- |")
	for pins in KEY_STORE_BENCH_PIN_COUNTS {
		keyStoreBenchFormat4(dir, serverKey, pins)
		keyStoreBenchFormat5(dir, serverKey, kemKeys[:pins])
	}
}

@(private = "file")
keyStoreBenchPin :: proc(index: int) -> KeyPin {
	pin := KeyPin {
		userID    = index + 2,
		createdAt = 1_764_806_400,
		firstSeen = 1_764_806_400,
	}
	// Distinct, non-trivial keys: hex encoding costs the same for any value.
	for &b, position in pin.identityPublicKey {
		b = u8(index * 31 + position * 7)
	}
	for &b, position in pin.encryptionPublicKey {
		b = u8(index * 17 + position * 13 + 1)
	}
	return pin
}

@(private = "file")
keyStoreBenchFormat4 :: proc(dir: string, serverKey: common.IdentityPublicKeyBytes, pins: int) {
	path := fmt.aprintf("%s/format4-%d.json", dir, pins)
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		path            = path,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	for index in 0 ..< pins {
		append(&store.pins, keyStoreBenchPin(index))
	}

	saved, reason := KeyStore_save(&store)
	assert(saved, fmt.tprintf("expected the store to save, got %q", reason))
	started := time.tick_now()
	for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
		ok, _ := KeyStore_save(&store)
		assert(ok, "expected the store to save")
	}
	saveMS := time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS

	// The part of a save that is not the write: building and encoding the JSON.
	started = time.tick_now()
	for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
		data, ok := keyStoreEncode(store)
		assert(ok, "expected the store to encode")
		delete(data)
	}
	encodeMS := time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS

	started = time.tick_now()
	for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
		loaded := keyStoreLoad(strings.clone(path), serverKey)
		assert(
			loaded.writable && len(loaded.pins) == pins,
			fmt.tprintf("expected %d pins loaded, got %d (%s)", pins, len(loaded.pins),
				loaded.loadError),
		)
		KeyStore_deinit(&loaded)
	}
	loadMS := time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS
	fmt.printfln(
		"[keystore-bench] | 4 | %d | %d | %.2f | %.2f | %.2f |",
		pins,
		keyStoreBenchFileSize(path),
		saveMS,
		encodeMS,
		loadMS,
	)
}

// Format 5 as section 4.4 describes it, encoded and written like format 4.
@(private = "file")
keyStoreBenchFormat5 :: proc(
	dir: string,
	serverKey: common.IdentityPublicKeyBytes,
	kemKeys: [][1184]u8,
) {
	path := fmt.tprintf("%s/format5-%d.json", dir, len(kemKeys))
	serverKeyCopy := serverKey
	encode :: proc(serverKey: []u8, kemKeys: [][1184]u8) -> []u8 {
		file := KeyStoreBenchFileV5 {
			format            = 5,
			server_public_key = common.encodeBytesToHex(serverKey),
			users             = make([dynamic]KeyStoreBenchUserV5, 0, len(kemKeys)),
		}
		defer keyStoreBenchFileV5_deinit(&file)
		for &kemKey, index in kemKeys {
			pin := keyStoreBenchPin(index)
			append(
				&file.users,
				KeyStoreBenchUserV5 {
					user_id = pin.userID,
					identity_public_key = common.encodeBytesToHex(pin.identityPublicKey[:]),
					encryption_public_key = common.encodeBytesToHex(pin.encryptionPublicKey[:]),
					encryption_key_created_at = pin.createdAt,
					kem_algorithm = 1,
					kem_public_key = common.encodeBytesToHex(kemKey[:]),
					first_seen = pin.firstSeen,
				},
			)
		}
		data, err := json.marshal(file, {pretty = true})
		assert(err == nil, "expected the projected store to encode")
		return data
	}
	save :: proc(path: string, serverKey: []u8, kemKeys: [][1184]u8) {
		data := encode(serverKey, kemKeys)
		defer delete(data)
		assert(writeFileAtomically(path, data) == nil, "expected the projected store written")
	}

	save(path, serverKeyCopy[:], kemKeys)
	started := time.tick_now()
	for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
		save(path, serverKeyCopy[:], kemKeys)
	}
	saveMS := time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS

	started = time.tick_now()
	for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
		delete(encode(serverKeyCopy[:], kemKeys))
	}
	encodeMS := time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS

	started = time.tick_now()
	for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
		data, readErr := os.read_entire_file_from_path(path, context.allocator)
		assert(readErr == nil, "expected the projected store read")
		file: KeyStoreBenchFileV5
		assert(json.unmarshal(data, &file) == nil, "expected the projected store to parse")
		delete(data)
		parsed := 0
		for user in file.users {
			pin: KeyPin
			kemKey: [1184]u8
			ok := common.decodeHexIntoBuffer(user.identity_public_key, pin.identityPublicKey[:])
			ok =
				ok &&
				common.decodeHexIntoBuffer(user.encryption_public_key, pin.encryptionPublicKey[:])
			ok = ok && common.decodeHexIntoBuffer(user.kem_public_key, kemKey[:])
			encapsulation: mlkem.Encapsulation_Key
			ok = ok && mlkem.encapsulation_key_set_bytes(&encapsulation, .ML_KEM_768, kemKey[:])
			if ok {
				parsed += 1
			}
		}
		assert(
			parsed == len(kemKeys),
			fmt.tprintf("expected %d pins parsed, got %d", len(kemKeys), parsed),
		)
		keyStoreBenchFileV5_deinit(&file)
	}
	loadMS := time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS
	fmt.printfln(
		"[keystore-bench] | 5 (projected) | %d | %d | %.2f | %.2f | %.2f |",
		len(kemKeys),
		keyStoreBenchFileSize(path),
		saveMS,
		encodeMS,
		loadMS,
	)
}

@(private = "file")
keyStoreBenchFileSize :: proc(path: string) -> i64 {
	info, err := os.stat(path, context.temp_allocator)
	assert(err == nil, fmt.tprintf("expected %s to exist", path))
	return info.size
}
