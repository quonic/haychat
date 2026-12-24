package client

import "../common"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// What the message cache costs (docs/plan/2026-12-24-forward-secrecy.md 11, #85). Skipped unless
// HAYCHAT_CRYPTO_BENCH=1, like common.testCryptoBench:
//
//   HAYCHAT_CRYPTO_BENCH=1 odin test client -o:speed -define:ODIN_TEST_THREADS=1 \
//       -define:ODIN_TEST_NAMES=client.testMessageCacheBench
//
// Each row is one encrypted room whose file holds that many messages (68 characters each):
//
//   Load ms    reading and checking the whole file, on the worker's thread, once per run and
//              conversation (the best of three, so from the system's file cache)
//   Page ms    50 rows of a history page from the cache, on the UI thread
//   Verify ms  the same rows as without a cache: signature and decryption, before their keys
//   Append ms  50 new messages in one write and one fsync, on the worker's thread
//   Anew ms    writing the file anew (after a quarter of it was erased), on the worker's thread
//
// testMessageCacheFill below grows a profile's file for dev/message-cache-measure.sh, and
// testKeyBackupMessagesBench has the same messages in a key backup.

MESSAGE_CACHE_BENCH_PAGE :: 50
MESSAGE_CACHE_BENCH_ROUNDS :: 20

@(private = "file")
benchMilliseconds :: proc(started: time.Tick, rounds := 1) -> f64 {
	return time.duration_milliseconds(time.tick_since(started)) / f64(rounds)
}

@(test)
testMessageCacheBench :: proc(t: ^testing.T) {
	if os.get_env("HAYCHAT_CRYPTO_BENCH", context.temp_allocator) != "1" {
		return
	}
	when ODIN_OPTIMIZATION_MODE != .Speed && ODIN_OPTIMIZATION_MODE != .Aggressive {
		fmt.println("[cache-bench] warning: not built with -o:speed; numbers are not comparable")
	}
	fmt.println(
		"[cache-bench] | Messages | File MB | Index MB | Load ms | Page ms | " +
		"Verify ms | Append ms | Anew ms |",
	)
	fmt.println("[cache-bench] | --- | --- | --- | --- | --- | --- | --- | --- |")
	for count in ([?]int{1000, 10_000, 100_000}) {
		messageCacheBenchRun(t, count)
	}
}

@(private = "file")
messageCacheBenchRun :: proc(t: ^testing.T, count: int) {
	test: MessageCacheTest
	messageCacheTestInit(&test, fmt.tprintf("hc_cache_bench_%d", count))
	defer messageCacheTestDeinit(&test)
	for first := 1; first <= count; first += 1000 {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		messageCacheTestPut(&test, first, min(first + 999, count), 1000)
	}

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	messageCacheTestClose(&test)
	{
		context.allocator = mem.tracking_allocator(&tracking)
		messageCacheTestOpen(&test)
	}
	indexBytes := tracking.current_memory_allocated
	testing.expect_value(t, len(test.conversation.index.entries), count)
	{
		// Freed by the allocator that counted it.
		context.allocator = mem.tracking_allocator(&tracking)
		messageCacheTestClose(&test)
	}

	loadMS := max(f64)
	for _ in 0 ..< 3 {
		messageCacheTestClose(&test)
		started := time.tick_now()
		messageCacheTestOpen(&test)
		loadMS = min(loadMS, benchMilliseconds(started))
	}

	// The newest page, as a conversation is opened.
	started := time.tick_now()
	for _ in 0 ..< MESSAGE_CACHE_BENCH_ROUNDS {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		for number in count - MESSAGE_CACHE_BENCH_PAGE + 1 ..= count {
			result, text, _ := messageCacheTestLookup(&test, number)
			assert(result == .Found && len(text) > 0, "expected the message from the cache")
		}
	}
	pageMS := benchMilliseconds(started, MESSAGE_CACHE_BENCH_ROUNDS)

	messages: [MESSAGE_CACHE_BENCH_PAGE]MessageCacheMessage
	for &message, index in messages {
		message = messageCacheTestMessage(&test, count + 1 + index)
	}
	started = time.tick_now()
	for _ in 0 ..< MESSAGE_CACHE_BENCH_ROUNDS {
		for message in messages {
			sealed, decodeErr := common.decodeSealedRoomMessage(message.evidence)
			dst: [1024]u8
			_, err := common.openRoomMessage(
				sealed,
				{
					test.serverKey,
					MESSAGE_CACHE_TEST_ROOM,
					message.senderUserID,
					message.clientMessageID,
				},
				test.publicKey,
				message.messageKey,
				dst[:],
			)
			assert(decodeErr == .None && err == .None, "expected the message opened")
		}
	}
	verifyMS := benchMilliseconds(started, MESSAGE_CACHE_BENCH_ROUNDS)

	started = time.tick_now()
	for message in messages {
		err := MessageCacheConversation_put(&test.conversation, message, test.storageKey)
		assert(err == nil, "expected the message queued")
	}
	assert(MessageCacheConversation_flush(&test.conversation) == nil, "expected the append")
	appendMS := benchMilliseconds(started)

	fileMB := f64(test.conversation.end) / (1024 * 1024)
	started = time.tick_now()
	assert(MessageCacheConversation_rewrite(&test.conversation, test.storageKey), "expected it")
	anewMS := benchMilliseconds(started)
	testing.expect_value(
		t,
		len(test.conversation.index.entries),
		count + MESSAGE_CACHE_BENCH_PAGE,
	)
	fmt.printfln(
		"[cache-bench] | %d | %.1f | %.1f | %.0f | %.2f | %.2f | %.2f | %.0f |",
		count,
		fileMB,
		f64(indexBytes) / (1024 * 1024),
		loadMS,
		pageMS,
		verifyMS,
		appendMS,
		anewMS,
	)
}

// What messages cost in a key backup (docs/plan/2026-12-24-forward-secrecy.md 9). It is run like
// testMessageCacheBench. The first messages are alice's in one encrypted room, on bob's computer:
//
//   Export ms  copying the cache into the backup, with its fsync
//   Open ms    reading the backup once through, before the confirmation
//   Restore ms writing its messages into a new cache, with their fsyncs
//   Add ms     "Only add" into a cache that has none of them: every message is checked and appended
//   Again ms   the same once more, when nothing is lacking
//
// None of it is on the UI thread, and argon2id is not in it. The MB after Export, Restore and Add
// are how much more memory the process held at most than before (Linux only).
@(test)
testKeyBackupMessagesBench :: proc(t: ^testing.T) {
	if os.get_env("HAYCHAT_CRYPTO_BENCH", context.temp_allocator) != "1" {
		return
	}
	fmt.println(
		"[backup-bench] | Messages | Backup MB | Export ms | MB | Open ms | Restore ms | MB | " +
		"Add ms | MB | Again ms |",
	)
	fmt.println("[backup-bench] | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
	for count in ([?]int{1000, 10_000, 100_000}) {
		keyBackupMessagesBenchRun(t, count)
	}
}

@(private = "file")
keyBackupMessagesBenchRun :: proc(t: ^testing.T, count: int) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc_backup_bench")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	room := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	file := strings.clone(room.path)
	defer delete(file)
	State_messageCacheStop(bob)
	identity, identityOK := common.identityPrivateKeyFromHex(test.pair.alice.config.private_key)
	assert(identityOK, "expected alice's key")
	messageCacheBenchFill(t, file, count, ROOM_CHAIN_TEST_ALICE, identity)
	cacheTestStart(bob, test.root)

	path := keyBackupTestJoin(test.root, "bob.hckeys")
	peak := benchPeakBegin()
	started := time.tick_now()
	importTestExport(bob, path)
	exportMS, exportMB := benchMilliseconds(started), benchPeakMB(peak)

	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err := keyBackupReadFile(path, KEY_BACKUP_TEST_PASSPHRASE, &contents)
	assert(err == .None, "expected the backup to open")
	started = time.tick_now()
	err = keyBackupCheckMessages(&contents.messages, nil)
	openMS := benchMilliseconds(started)
	assert(err == .None && contents.messages.summary.conversations == 1, "expected the room")
	backupMB := f64(contents.messages.summary.bytes) / (1024 * 1024)
	peak = benchPeakBegin()
	started = time.tick_now()
	staged := keyBackupTestJoin(test.root, "staged")
	_, err = keyBackupStageMessages(&contents.messages, staged, 0x55, nil)
	restoreMS, restoreMB := benchMilliseconds(started), benchPeakMB(peak)
	assert(err == .None, "expected the messages staged")

	importTestForget(bob, test.root)
	cacheTestRoomSignIn(&test)
	// messageCacheTestHeader has all of them in this epoch.
	State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).state.version = 4
	add :: proc(t: ^testing.T, bob: ^State, path: string, added, present: int) -> f64 {
		started := time.tick_now()
		assert(importTestStart(bob, path) == .None, "expected the job to start")
		result := importTestFinish(bob).result
		elapsed := benchMilliseconds(started)
		testing.expect_value(t, result.messages, added)
		testing.expect_value(t, result.present, present)
		return elapsed
	}
	peak = benchPeakBegin()
	addMS := add(t, bob, path, count + 2, 0)
	addMB := benchPeakMB(peak)
	againMS := add(t, bob, path, 0, count + 3) // And the edit
	fmt.printfln(
		"[backup-bench] | %d | %.1f | %.0f | %.1f | %.0f | %.0f | %.1f | %.0f | %.1f | %.0f |",
		count,
		backupMB,
		exportMS,
		exportMB,
		openMS,
		restoreMS,
		restoreMB,
		addMS,
		addMB,
		againMS,
	)
}

// What the process holds now, after telling the kernel to count its peak from here.
@(private = "file")
benchPeakBegin :: proc() -> int {
	_ = os.write_entire_file("/proc/self/clear_refs", "5")
	return benchStatusKiB("VmRSS:")
}

@(private = "file")
benchPeakMB :: proc(before: int) -> f64 {
	return f64(benchStatusKiB("VmHWM:") - before) / 1024
}

@(private = "file")
benchStatusKiB :: proc(name: string) -> int {
	status, _ := os.read_entire_file("/proc/self/status", context.temp_allocator)
	_, _, rest := strings.partition(string(status), name)
	value, _, _ := strings.partition(strings.trim_left_space(rest), " ")
	kib, _ := strconv.parse_int(value)
	return kib
}

// Appends messages to the cache file of a profile that is not running, for
// dev/message-cache-measure.sh: HAYCHAT_CACHE_FILL="COUNT FILE". Their message IDs are 1001 and
// up, and nothing but the cache ever has them.
@(test)
testMessageCacheFill :: proc(t: ^testing.T) {
	fill := os.get_env("HAYCHAT_CACHE_FILL", context.temp_allocator)
	countText, _, path := strings.partition(fill, " ")
	count, countOK := strconv.parse_int(countText)
	if !countOK || len(path) == 0 {
		return
	}
	privateKey, _, keyOK := common.generateIdentityKeyPair()
	assert(keyOK, "expected an identity key")
	messageCacheBenchFill(t, path, count, 0, privateKey)
}

// Appends count messages of senderID, signed with privateKey, to the cache file at path.
@(private = "file")
messageCacheBenchFill :: proc(
	t: ^testing.T,
	path: string,
	count, senderID: int,
	privateKey: common.IdentityPrivateKeyBytes,
) {
	// PROFILE/cache/FINGERPRINT/FILE, next to PROFILE/storage.key.
	profile := messageCacheDirectoryOf(messageCacheDirectoryOf(messageCacheDirectoryOf(path)))
	keyPath := messageCacheJoinPath(profile, STORAGE_KEY_FILE_NAME, context.temp_allocator)
	keyBytes, keyErr := os.read_entire_file(keyPath, context.temp_allocator)
	assert(keyErr == nil, "expected the profile's storage key")
	storageKey, keyProblem := storageKeyDecode(keyBytes)
	assert(keyProblem == .None, "expected the storage key to decode")
	file, fileErr := os.read_entire_file(path, context.temp_allocator)
	assert(fileErr == nil && len(file) > MESSAGE_CACHE_HEADER_SIZE, "expected the cache file")
	header, _, problem := messageCacheDecodeHeader(file[:MESSAGE_CACHE_HEADER_SIZE], storageKey)
	assert(problem == .None, "expected the cache file's header to decode")

	test := MessageCacheTest {
		serverKey  = header.serverKey,
		storageKey = storageKey,
		chainID    = 0x54,
		senderID   = senderID,
		roomID     = header.conversationID,
		privateKey = privateKey,
	}
	keyOK: bool
	test.publicKey, keyOK = common.identityPublicKeyFromPrivateKey(privateKey)
	assert(keyOK, "expected an identity key")
	test.conversation = {
		key = {header.serverKey, header.conversation, header.conversationID},
		accountUserID = header.accountUserID,
		path = strings.clone(path),
	}
	defer messageCacheTestClose(&test)
	MessageCacheConversation_load(&test.conversation, storageKey, MESSAGE_CACHE_TEST_NOW)
	before := len(test.conversation.index.entries)
	for first := 1; first <= count; first += 1000 {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		messageCacheTestPut(&test, first, min(first + 999, count), 1000)
	}
	testing.expect_value(t, len(test.conversation.index.entries), before + count)
}
