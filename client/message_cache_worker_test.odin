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
// what it was asked for is on the disk when it ends, key stores are written in order and before
// anything else, what it cannot write it says once, and what did not read is deleted after a week.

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

// Given a newer write of the same file while the first one fails.
@(private = "file", thread_local)
cacheWorkerTestOvertaken: ^MessageCacheWorker

// A key store that could not be written is not kept when a newer write of its file is there,
// whether that came while it failed or before anybody took it. The newer one counts as another try.
@(test)
testMessageCacheWorkerKeepsNoOlderKeyStore :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	messageCacheTestInit(&test.source, "hc460_worker_newer")
	test.root = test.source.root
	defer cacheWorkerTestDeinit(&test)
	test.worker = MessageCacheWorker_start(keyBackupTestJoin(test.root, "cache"), threaded = false)
	path := keyBackupTestJoin(test.root, "keys", "one.json")
	expectSaved :: proc(t: ^testing.T, test: ^CacheWorkerTest, path: string, byte: u8) {
		failed: [dynamic]KeyStoreWrite
		defer delete(failed)
		MessageCacheWorker_takeFailedKeyStores(test.worker, &failed)
		testing.expect_value(t, len(failed), 0)
		for &write in failed {
			KeyStoreWrite_deinit(&write)
		}
		testing.expect(t, slice.equal(keyBackupTestReadFile(path), []u8{byte}))
		event, _ := MessageCacheWorker_pollEvent(test.worker)
		testing.expect_value(t, event.kind, MessageCacheEventKind.KeyStoreFailed)
		event, _ = MessageCacheWorker_pollEvent(test.worker)
		testing.expect_value(t, event.kind, MessageCacheEventKind.KeyStoreRecovered)
	}

	// While it fails.
	cacheWorkerTestOvertaken = test.worker
	defer cacheWorkerTestOvertaken = nil
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		if step != .Rename || cacheWorkerTestOvertaken == nil {
			return false
		}
		worker := cacheWorkerTestOvertaken
		cacheWorkerTestOvertaken = nil
		MessageCacheWorker_saveKeyStore(worker, path, slice.clone([]u8{2}))
		return true
	}
	defer fileWriteTestHook = nil
	MessageCacheWorker_saveKeyStore(test.worker, path, slice.clone([]u8{1}))
	MessageCacheWorker_waitForKeyStores(test.worker)
	expectSaved(t, &test, path, 2)

	// After it failed.
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Rename
	}
	MessageCacheWorker_saveKeyStore(test.worker, path, slice.clone([]u8{3}))
	MessageCacheWorker_waitForKeyStores(test.worker)
	fileWriteTestHook = nil
	MessageCacheWorker_saveKeyStore(test.worker, path, slice.clone([]u8{4}))
	MessageCacheWorker_waitForKeyStores(test.worker)
	expectSaved(t, &test, path, 4)
}

@(private = "file", thread_local)
cacheWorkerTestFlushed: [dynamic]string // Temp-allocated
// Given a key store in the middle of the first append to a cache file.
@(private = "file", thread_local)
cacheWorkerTestInterrupted: ^MessageCacheWorker

// A pin or a room's head never waits behind the cache's own work: key stores are written before
// the first of what is queued, and between any two of it.
@(test)
testMessageCacheWorkerWritesKeyStoresFirst :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	messageCacheTestInit(&test.source, "hc85_worker_stores_first")
	test.root = test.source.root
	defer cacheWorkerTestDeinit(&test)
	test.worker = MessageCacheWorker_start(keyBackupTestJoin(test.root, "cache"), threaded = false)
	cacheWorkerTestFlushed = make([dynamic]string, context.temp_allocator)
	defer cacheWorkerTestFlushed = {}
	for digit, index in ([]string{"a", "b"}) {
		conversation := cacheWorkerTestConversation(&test, cacheWorkerTestFingerprint(digit))
		message := messageCacheTestMessage(&test.source, index + 1)
		MessageCacheWorker_put(test.worker, conversation, message)
		MessageCacheWorker_requestStats(test.worker, conversation)
	}
	first := keyBackupTestJoin(test.root, "keys", "first.json")
	MessageCacheWorker_saveKeyStore(test.worker, first, slice.clone([]u8{1}))
	cacheWorkerTestInterrupted = test.worker
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		if step != .Flush {
			return false
		}
		// A new cache file is flushed once with its header, then with its first append.
		isAppend :=
			strings.has_suffix(path, MESSAGE_CACHE_FILE_SUFFIX) &&
			slice.contains(cacheWorkerTestFlushed[:], path)
		append(&cacheWorkerTestFlushed, strings.clone(path, context.temp_allocator))
		if isAppend && cacheWorkerTestInterrupted != nil {
			worker := cacheWorkerTestInterrupted
			cacheWorkerTestInterrupted = nil
			directory := messageCacheDirectoryOf(cacheWorkerTestFlushed[0])
			second := keyBackupTestJoin(directory, "second.json")
			MessageCacheWorker_saveKeyStore(worker, second, slice.clone([]u8{2}))
		}
		return false
	}
	defer fileWriteTestHook = nil
	MessageCacheWorker_pump(test.worker, true)
	names := make([dynamic]string, context.temp_allocator)
	for path in cacheWorkerTestFlushed {
		name, _ := strings.replace_all(path[len(test.root) + 1:][:6], "\\", "/", context.temp_allocator)
		append(&names, name)
	}
	expected := []string {
		"keys/f",
		"storag",
		"cache/",
		"cache/",
		"keys/s",
		"cache/",
		"cache/",
	}
	testing.expectf(t, slice.equal(names[:], expected), "got %v", names)
}

// What did not read, and a damaged storage.key, go a week after they were made; files of the
// user's never do. A storage.key that others can read is closed to them.
@(test)
testMessageCacheWorkerDeletesOldCopies :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	messageCacheTestInit(&test.source, "hc85_worker_copies")
	test.root = test.source.root
	defer cacheWorkerTestDeinit(&test)
	fingerprint := cacheWorkerTestFingerprint("d")
	directory := keyBackupTestJoin(test.root, "cache", fingerprint)
	assert(os.make_directory_all(directory) == nil, "expected a directory")
	random := strings.repeat("0123456789abcdef", 2, context.temp_allocator)
	names := []string {
		"r5.hcmsgs.0a1b2c3d.damaged",
		"d7.hcmsgs.unreadable-12",
		"r5.hcmsgs.mine.damaged",
		"notes.txt",
	}
	keys := []string{fmt.tprintf("storage.key.damaged-%s", random), "storage.key.damaged-mine"}
	now := i64(MESSAGE_CACHE_TEST_NOW)
	start :: proc(test: ^CacheWorkerTest, nowUS: i64) {
		if test.worker != nil {
			cacheWorkerTestStop(test)
		}
		cacheDir := keyBackupTestJoin(test.root, "cache")
		test.worker = MessageCacheWorker_start(cacheDir, threaded = false)
		test.worker.clockUS = nowUS
		MessageCacheWorker_pump(test.worker, false)
	}
	for madeUS in ([]i64{now, now + 3 * MESSAGE_CACHE_HOLD_US}) {
		for name in names {
			path := keyBackupTestJoin(directory, name)
			assert(os.write_entire_file(path, "old") == nil, "expected a file")
			assert(messageCacheStampCopy(path, madeUS) == nil, "expected its time")
		}
		for name in keys {
			path := keyBackupTestJoin(test.root, name)
			assert(os.write_entire_file(path, "old") == nil, "expected a file")
			assert(messageCacheStampCopy(path, madeUS) == nil, "expected its time")
		}
		// Made in the future says that the clock was wrong: the week starts again.
		start(&test, now)
		start(&test, now + MESSAGE_CACHE_HOLD_US - 1_000_000)
		testing.expect_value(t, len(keyBackupTestNames(directory)), 4)
		testing.expect_value(t, len(keyBackupTestNames(test.root)), 3)
		start(&test, now + MESSAGE_CACHE_HOLD_US)
		testing.expect(
			t,
			slice.equal(keyBackupTestNames(directory), []string{"notes.txt", names[2]}) &&
			slice.equal(keyBackupTestNames(test.root), []string{"cache", keys[1]}),
			"expected only what is not the client's left",
		)
	}

	conversation := cacheWorkerTestConversation(&test, fingerprint)
	MessageCacheWorker_put(test.worker, conversation, messageCacheTestMessage(&test.source, 1))
	storageKeyPath := keyBackupTestJoin(test.root, STORAGE_KEY_FILE_NAME)
	when ODIN_OS != .Windows {
		cacheWorkerTestStop(&test)
		assert(os.change_mode(storageKeyPath, os.perm(0o644)) == nil, "expected its mode")
		start(&test, now)
		conversation = cacheWorkerTestConversation(&test, fingerprint)
		MessageCacheWorker_pump(test.worker, true)
		info, statErr := os.stat(storageKeyPath, context.temp_allocator)
		testing.expect_value(t, statErr, nil)
		testing.expect_value(t, info.mode, os.perm(0o600))
	} else {
		MessageCacheWorker_pump(test.worker, true)
	}
	testing.expect_value(t, MessageCacheIndex_counts(conversation.index).messages, 1)
	// A damaged one is moved aside, and its week begins then.
	cacheWorkerTestStop(&test)
	assert(os.write_entire_file(storageKeyPath, "damaged") == nil, "expected it written")
	start(&test, now)
	cacheWorkerTestConversation(&test, fingerprint)
	start(&test, now + MESSAGE_CACHE_HOLD_US - 1_000_000)
	testing.expect_value(t, len(keyBackupTestNames(test.root)), 3)
	start(&test, now + MESSAGE_CACHE_HOLD_US)
	testing.expect(
		t,
		slice.equal(keyBackupTestNames(test.root), []string{"cache", keys[1]}),
		"expected the damaged storage key deleted after a week",
	)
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
	// No cursor may say that the file has it (MessageCacheCursorChange).
	testing.expect_value(t, conversation.losses, 1)
	put(&test, conversation, 2)
	testing.expect_value(t, failures(test.worker), 0)
	testing.expect_value(t, conversation.losses, 2)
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

	// A message that is deleted now is erased, and that is written down once anything is written
	// again, in another conversation too.
	remove := messageCacheTestRemove(&test.source, 1, true)
	MessageCacheWorker_remove(test.worker, conversation, remove)
	testing.expect_value(t, failures(test.worker), 0)
	testing.expect_value(t, MessageCacheIndex_counts(conversation.index).erased, 1)
	testing.expect(t, MessageCacheConversation_owes(conversation), "expected its record owed")
	other := cacheWorkerTestConversation(&test, cacheWorkerTestFingerprint("d"))
	MessageCacheWorker_remove(test.worker, other, remove)
	testing.expect_value(t, failures(test.worker), 0)
	testing.expect_value(t, other.losses, 1)
	cacheWorkerTestDiskIsFull = false
	put(&test, other, 4)
	MessageCacheWorker_requestStats(test.worker, other)
	MessageCacheWorker_pump(test.worker, false)
	testing.expect(t, !MessageCacheConversation_owes(conversation), "expected it written")
}

// The user deletes the messages, of the conversation or of the whole server, while the client makes
// a cursor: that says of the new file that it has what the old one had, and is refused.
@(test)
testMessageCacheWorkerRefusesACursorAfterADelete :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	messageCacheTestInit(&test.source, "hc85_worker_delete_cursor")
	test.root = test.source.root
	defer cacheWorkerTestDeinit(&test)
	cacheDir := keyBackupTestJoin(test.root, "cache")
	test.worker = MessageCacheWorker_start(cacheDir, threaded = false)
	for digit in ([]string{"c", "d"}) {
		fingerprint := cacheWorkerTestFingerprint(digit)
		conversation := cacheWorkerTestConversation(&test, fingerprint)
		put :: proc(test: ^CacheWorkerTest, conversation: ^MessageCacheConversation, number: int) {
			message := messageCacheTestMessage(&test.source, number)
			MessageCacheWorker_put(test.worker, conversation, message)
		}
		move :: proc(
			test: ^CacheWorkerTest,
			conversation: ^MessageCacheConversation,
			changeID: int,
			losses: u64,
		) -> (
			refused: int,
		) {
			change := MessageCacheCursorChange {
				{historyID = {0 = 7}, changeID = changeID},
				losses,
			}
			MessageCacheWorker_moveCursor(test.worker, conversation, change)
			MessageCacheWorker_pump(test.worker, true)
			for {
				event := MessageCacheWorker_pollEvent(test.worker) or_break
				refused += int(event.kind == .CursorRefused)
				MessageCacheEvent_deinit(&event)
			}
			return
		}
		MessageCacheWorker_pump(test.worker, true)
		losses := conversation.losses
		put(&test, conversation, 1)
		testing.expect_value(t, move(&test, conversation, 10, losses), 0)
		testing.expect_value(t, conversation.cursor.changeID, 10)
		if digit == "c" {
			MessageCacheWorker_deleteConversation(test.worker, conversation)
		} else {
			MessageCacheWorker_deleteServer(test.worker, fingerprint)
		}
		put(&test, conversation, 2)
		testing.expect_value(t, move(&test, conversation, 20, losses), 1)
		testing.expect_value(t, conversation.cursor.changeID, 0)
		testing.expect_value(t, MessageCacheIndex_counts(conversation.index).messages, 1)
		// One that knows of it counts.
		testing.expect_value(t, move(&test, conversation, 20, conversation.losses), 0)
		testing.expect_value(t, conversation.cursor.changeID, 20)
	}
}

@(private = "file", thread_local)
cacheWorkerTestFlushes: int

// A page of nothing but deletes, for a conversation without a file: they start one, and are
// written together. The messages are not taken when they come after all.
@(test)
testMessageCacheWorkerCollectsDeletes :: proc(t: ^testing.T) {
	test: CacheWorkerTest
	messageCacheTestInit(&test.source, "hc85_worker_deletes")
	test.root = test.source.root
	defer cacheWorkerTestDeinit(&test)
	cacheDir := keyBackupTestJoin(test.root, "cache")
	test.worker = MessageCacheWorker_start(cacheDir, threaded = false)
	conversation := cacheWorkerTestConversation(&test, cacheWorkerTestFingerprint("c"))
	cacheWorkerTestFlushes = 0
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		cacheWorkerTestFlushes += int(step == .Flush && strings.has_suffix(path, ".hcmsgs"))
		return false
	}
	defer fileWriteTestHook = nil
	for number in 1 ..= 50 {
		remove := messageCacheTestRemove(&test.source, number, true)
		MessageCacheWorker_remove(test.worker, conversation, remove)
	}
	MessageCacheWorker_pump(test.worker, true)
	testing.expect_value(t, MessageCacheIndex_counts(conversation.index).erased, 50)
	testing.expect_value(t, cacheWorkerTestFlushes, 2) // The new file, and the deletes
	MessageCacheWorker_put(test.worker, conversation, messageCacheTestMessage(&test.source, 7))
	MessageCacheWorker_put(test.worker, conversation, messageCacheTestMessage(&test.source, 51))
	MessageCacheWorker_pump(test.worker, true)
	testing.expect_value(
		t,
		MessageCacheIndex_counts(conversation.index),
		MessageCacheCounts{messages = 1, erased = 50},
	)
}
