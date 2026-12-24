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
// testMessageCacheFill below grows a profile's file for dev/message-cache-measure.sh.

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
	}
	keyOK: bool
	test.privateKey, test.publicKey, keyOK = common.generateIdentityKeyPair()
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
