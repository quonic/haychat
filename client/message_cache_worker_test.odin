package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The message cache's worker (message_cache_worker.odin) on its own thread, as the client runs it:
// what it was asked for is on the disk when it ends, key stores are written in order, and what it
// cannot write it says once.

@(private = "file")
CACHE_WORKER_TEST_TIMEOUT :: 20 * time.Second

@(private = "file")
CacheWorkerTest :: struct {
	root:   string,
	worker: ^MessageCacheWorker,
	source: MessageCacheTest, // Makes the messages; its own file is not used
	wakes:  int,
}

@(private = "file")
cacheWorkerTestStart :: proc(test: ^CacheWorkerTest) {
	test.worker = MessageCacheWorker_start(
		keyBackupTestJoin(test.root, "cache"),
		proc(userdata: rawptr) {
			sync.atomic_add((^int)(userdata), 1)
		},
		&test.wakes,
	)
}

@(private = "file")
cacheWorkerTestInit :: proc(test: ^CacheWorkerTest, name: string) {
	messageCacheTestInit(&test.source, name)
	test.root = test.source.root
	cacheWorkerTestStart(test)
}

@(private = "file")
cacheWorkerTestStop :: proc(test: ^CacheWorkerTest) {
	MessageCacheWorker_finish(test.worker)
	MessageCacheWorker_free(test.worker)
	test.worker = nil
}

@(private = "file")
cacheWorkerTestDeinit :: proc(test: ^CacheWorkerTest) {
	if test.worker != nil {
		cacheWorkerTestStop(test)
	}
	messageCacheTestDeinit(&test.source)
	free_all(context.temp_allocator)
}

@(private = "file")
cacheWorkerTestFingerprint :: proc(digit: string) -> string {
	return strings.repeat(digit, 2 * common.FINGERPRINT_SIZE, context.temp_allocator)
}

// The conversation of a room on the server with fingerprint; the worker frees it.
@(private = "file")
cacheWorkerTestConversation :: proc(
	test: ^CacheWorkerTest,
	fingerprint: string,
	roomID := MESSAGE_CACHE_TEST_ROOM,
) -> ^MessageCacheConversation {
	conversation := new(MessageCacheConversation)
	conversation^ = {
		key           = {test.source.serverKey, .Room, roomID},
		accountUserID = MESSAGE_CACHE_TEST_ACCOUNT,
		path          = MessageCacheWorker_path(test.worker, fingerprint, .Room, roomID),
	}
	MessageCacheWorker_load(test.worker, conversation)
	return conversation
}

// The next event of kind; others are dropped. The caller frees it.
@(private = "file")
cacheWorkerTestEvent :: proc(
	test: ^CacheWorkerTest,
	kind: MessageCacheEventKind,
	loc := #caller_location,
) -> MessageCacheEvent {
	start := time.tick_now()
	for time.tick_since(start) < CACHE_WORKER_TEST_TIMEOUT {
		event, ok := MessageCacheWorker_pollEvent(test.worker)
		if !ok {
			time.sleep(time.Millisecond)
			continue
		}
		if event.kind == kind {
			return event
		}
		MessageCacheEvent_deinit(&event)
	}
	assert(false, fmt.tprintf("expected a %v event", kind), loc)
	return {}
}

@(test)
testMessageCacheWorkerWritesEverythingBeforeItEnds :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	cacheWorkerTestInit(&test, "hc85_worker")
	defer cacheWorkerTestDeinit(&test)
	COUNT :: 200
	first, second := cacheWorkerTestFingerprint("a"), cacheWorkerTestFingerprint("b")
	conversations := [2]^MessageCacheConversation {
		cacheWorkerTestConversation(&test, first),
		cacheWorkerTestConversation(&test, second),
	}
	for number in 1 ..= COUNT {
		message := messageCacheTestMessage(&test.source, number)
		for conversation in conversations {
			MessageCacheWorker_put(test.worker, conversation, message)
		}
	}
	// Ended while it is at it: nothing asked for is lost.
	MessageCacheWorker_finish(test.worker)
	testing.expect(t, sync.atomic_load(&test.wakes) > 0, "expected the client woken")
	reports := 0
	for {
		event, ok := MessageCacheWorker_pollEvent(test.worker)
		if !ok {
			break
		}
		if event.kind == .Report && event.report.lastSequence == COUNT - 1 {
			reports += 1
		}
		MessageCacheEvent_deinit(&event)
	}
	testing.expect_value(t, reports, 2)
	MessageCacheWorker_free(test.worker)

	cacheWorkerTestStart(&test)
	conversation := cacheWorkerTestConversation(&test, second)
	loaded := cacheWorkerTestEvent(&test, .Loaded)
	testing.expect_value(t, loaded.damage, MessageCacheDamage{})
	MessageCacheWorker_requestStats(test.worker, conversation)
	stats := cacheWorkerTestEvent(&test, .Stats).stats
	testing.expect_value(t, stats.state, MessageCacheState.Ready)
	testing.expect_value(t, stats.counts.messages, COUNT)
	result, found := MessageCacheConversation_lookup(
		conversation,
		messageCacheTestRef(COUNT),
		1000 + COUNT,
		false,
	)
	testing.expect_value(t, result, MessageCacheLookup.Found)
	MessageCacheFound_deinit(&found)

	// Settings → Storage: the sizes, and deleting one server's files.
	cacheDir := keyBackupTestJoin(test.root, "cache")
	stray := keyBackupTestJoin(cacheDir, second, "not ours.txt")
	assert(os.write_entire_file(stray, "keep") == nil, "expected a stray file")
	MessageCacheWorker_requestUsage(test.worker)
	usage := cacheWorkerTestEvent(&test, .Usage)
	testing.expect_value(t, len(usage.usage), 2)
	for entry in usage.usage {
		size := len(
			keyBackupTestReadFile(keyBackupTestJoin(cacheDir, entry.fingerprint, "r5.hcmsgs")),
		)
		testing.expect_value(t, entry.files, 1)
		testing.expect_value(t, entry.bytes, i64(size))
	}
	MessageCacheEvent_deinit(&usage)
	MessageCacheWorker_deleteServer(test.worker, "../../somewhere")
	MessageCacheWorker_deleteServer(test.worker, first)
	MessageCacheWorker_deleteServer(test.worker, second)
	MessageCacheWorker_requestStats(test.worker, conversation)
	stats = cacheWorkerTestEvent(&test, .Stats).stats
	testing.expect_value(t, stats.counts, MessageCacheCounts{})
	testing.expect(
		t,
		slice.equal(keyBackupTestNames(cacheDir), []string{second}) &&
		slice.equal(
			keyBackupTestNames(keyBackupTestJoin(cacheDir, second)),
			[]string{"not ours.txt"},
		),
		"expected only what is not the cache's left",
	)
	// And the conversation goes on in a new file.
	message := messageCacheTestMessage(&test.source, COUNT + 1)
	MessageCacheWorker_put(test.worker, conversation, message)
	MessageCacheWorker_requestStats(test.worker, conversation)
	stats = cacheWorkerTestEvent(&test, .Stats).stats
	testing.expect_value(t, stats.counts.messages, 1)
	testing.expect(
		t,
		os.exists(keyBackupTestJoin(cacheDir, second, "r5.hcmsgs")),
		"expected a new file",
	)
}

@(test)
testMessageCacheWorkerWritesKeyStoresInOrder :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	cacheWorkerTestInit(&test, "hc85_worker_stores")
	defer cacheWorkerTestDeinit(&test)
	names := [2]string{"one.json", "two.json"}
	for round in 0 ..< 20 {
		for name in names {
			path := keyBackupTestJoin(test.root, "keys", name)
			for version in 0 ..< 5 {
				data := fmt.aprintf("%s %d %d", name, round, version)
				MessageCacheWorker_saveKeyStore(test.worker, path, transmute([]u8)data)
			}
		}
		MessageCacheWorker_waitForKeyStores(test.worker)
		for name in names {
			path := keyBackupTestJoin(test.root, "keys", name)
			expected := fmt.tprintf("%s %d 4", name, round)
			testing.expect_value(t, string(keyBackupTestReadFile(path)), expected)
		}
	}
	// A key store that cannot be written is said, with the reason.
	blocked := keyBackupTestJoin(test.root, "keys", "one.json", "below a file.json")
	MessageCacheWorker_saveKeyStore(test.worker, blocked, slice.clone([]u8{1}))
	failed := cacheWorkerTestEvent(&test, .KeyStoreFailed)
	testing.expect(t, len(failed.reason) > 0, "expected a reason")
	MessageCacheWorker_waitForKeyStores(test.worker)
}

@(private = "file", thread_local)
cacheWorkerTestDiskIsFull: bool

// A disk that takes nothing is said once, the client goes on without the cache, and once there is
// room again the messages are cached the next time they are shown.
@(test)
testMessageCacheWorkerSaysOnceThatItCannotWrite :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	messageCacheTestInit(&test.source, "hc85_worker_full")
	test.root = test.source.root
	defer cacheWorkerTestDeinit(&test)
	// On this thread, which the hook belongs to.
	cacheDir := keyBackupTestJoin(test.root, "cache")
	test.worker = MessageCacheWorker_start(cacheDir, threaded = false)
	conversation := cacheWorkerTestConversation(&test, cacheWorkerTestFingerprint("c"))
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return cacheWorkerTestDiskIsFull && step != .SyncDirectory
	}
	defer fileWriteTestHook = nil

	failures :: proc(worker: ^MessageCacheWorker) -> (count: int) {
		MessageCacheWorker_pump(worker, true)
		for {
			event := MessageCacheWorker_pollEvent(worker) or_break
			count += int(event.kind == .WriteFailed)
			MessageCacheEvent_deinit(&event)
		}
		return
	}
	put :: proc(test: ^CacheWorkerTest, conversation: ^MessageCacheConversation, number: int) {
		message := messageCacheTestMessage(&test.source, number)
		MessageCacheWorker_put(test.worker, conversation, message)
	}
	cacheWorkerTestDiskIsFull = true
	put(&test, conversation, 1)
	testing.expect_value(t, failures(test.worker), 1)
	put(&test, conversation, 2)
	testing.expect_value(t, failures(test.worker), 0)
	testing.expect(t, conversation.state == .Ready, "expected the conversation still usable")
	result, _ := MessageCacheConversation_lookup(conversation, messageCacheTestRef(1), 1001, false)
	testing.expect_value(t, result, MessageCacheLookup.Missing)

	cacheWorkerTestDiskIsFull = false
	put(&test, conversation, 1)
	put(&test, conversation, 2)
	testing.expect_value(t, failures(test.worker), 0)
	testing.expect_value(t, MessageCacheIndex_counts(conversation.index).messages, 2)
	// The next failure is news again.
	cacheWorkerTestDiskIsFull = true
	put(&test, conversation, 3)
	testing.expect_value(t, failures(test.worker), 1)
	cacheWorkerTestDiskIsFull = false
}
