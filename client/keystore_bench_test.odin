package client

import "../common"
import "core:crypto/mlkem"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Key store load and save cost (docs/plan/2026-12-04-post-quantum.md 7.2 and PQ6, #244, #246).
// Skipped unless HAYCHAT_CRYPTO_BENCH=1, like common.testCryptoBench:
//
//   HAYCHAT_CRYPTO_BENCH=1 odin test client -o:speed -define:ODIN_TEST_THREADS=1 \
//       -define:ODIN_TEST_NAMES=client.testKeyStoreBench
//
// Every row times the real KeyStore_save (encode, write, rename), keyStoreEncode alone and
// keyStoreLoad (read, parse) of KEY_STORE_FORMAT with 100 and 1000 pins in a temporary directory.
// "v1 pins" are pins without an ML-KEM digest (what a format 4 file holds), "v2 pins" pins with one
// bundle that has it (kem_algorithm and the key's SHA-256 digest, PQ6's fallback
// after Q0 measured 38 ms for full keys). "Fill ms" is what keeping the ML-KEM keys in memory
// costs once per run: parsing every pinned key from fetched bundles and checking its digest.

KEY_STORE_BENCH_ITERATIONS :: 20
KEY_STORE_BENCH_PIN_COUNTS := [?]int{100, 1000}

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
	fmt.println(
		"[keystore-bench] | Format | Pins | File bytes | Save ms | Encode ms | Load ms | Fill ms |",
	)
	fmt.println("[keystore-bench] | --- | --- | --- | --- | --- | --- | --- |")
	for pins in KEY_STORE_BENCH_PIN_COUNTS {
		keyStoreBenchRun(dir, serverKey, kemKeys[:pins], false)
		keyStoreBenchRun(dir, serverKey, kemKeys[:pins], true)
	}
}

@(private = "file")
keyStoreBenchPin :: proc(index: int) -> KeyPin {
	bundle := common.UserKeyBundle {
		userId    = index + 2,
		createdAt = 1_764_806_400,
	}
	// Distinct, non-trivial keys: hex encoding costs the same for any value.
	for &b, position in bundle.identityPublicKey {
		b = u8(index * 31 + position * 7)
	}
	for &b, position in bundle.encryptionPublicKey {
		b = u8(index * 17 + position * 13 + 1)
	}
	return testKeyPin(bundle)
}

// One row: a store of len(kemKeys) pins, with ML-KEM digests when withKEM is set.
@(private = "file")
keyStoreBenchRun :: proc(
	dir: string,
	serverKey: common.IdentityPublicKeyBytes,
	kemKeys: [][1184]u8,
	withKEM: bool,
) {
	pins := len(kemKeys)
	path := fmt.aprintf("%s/store-%d-%v.json", dir, pins, withKEM)
	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		path            = path,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	for index in 0 ..< pins {
		pin := keyStoreBenchPin(index)
		if withKEM {
			bundle := &pin.bundles[0]
			bundle.kemAlgorithm = .MLKEM768
			bundle.kemDigest = common.kemPublicKeyDigest(common.KEMPublicKeyBytes(kemKeys[index]))
		}
		append(&store.pins, pin)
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

	// What filling the in-memory keys costs (KeyPin_takeKeys for every pin):
	// one parse with its modulus check and one digest per key.
	fillMS := 0.0
	if withKEM {
		started = time.tick_now()
		for _ in 0 ..< KEY_STORE_BENCH_ITERATIONS {
			for &pin, index in store.pins {
				key := common.KEMPublicKeyBytes(kemKeys[index])
				bundle := &pin.bundles[0]
				assert(common.kemPublicKeyDigest(key) == bundle.kemDigest, "expected the digest")
				if bundle.kemKey == nil {
					bundle.kemKey = new(mlkem.Encapsulation_Key)
				}
				parsed := common.kemPublicKeyParse(.MLKEM768, key, bundle.kemKey)
				assert(parsed, "expected the ML-KEM key to parse")
			}
		}
		fillMS =
			time.duration_milliseconds(time.tick_since(started)) / KEY_STORE_BENCH_ITERATIONS
	}
	fmt.printfln(
		"[keystore-bench] | %d, %s | %d | %d | %.2f | %.2f | %.2f | %s |",
		KEY_STORE_FORMAT,
		withKEM ? "v2 pins" : "v1 pins",
		pins,
		keyStoreBenchFileSize(path),
		saveMS,
		encodeMS,
		loadMS,
		withKEM ? fmt.tprintf("%.2f", fillMS) : "-",
	)
}

@(private = "file")
keyStoreBenchFileSize :: proc(path: string) -> i64 {
	info, err := os.stat(path, context.temp_allocator)
	assert(err == nil, fmt.tprintf("expected %s to exist", path))
	return info.size
}
