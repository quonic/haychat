package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// The message cache's thread (#85, docs/plan/2026-12-24-forward-secrecy.md 4.4). It alone writes
// the profile's cache files (message_cache_file.odin) and storage.key, so that no fsync ever runs
// on the UI thread. For the same reason it writes the key stores, flushed, in the order the UI
// thread hands them over (KeyStore_save, MessageCacheWorker_saveKeyStore).
//
// The UI thread queues commands and polls events (message_cache_state.odin); both queues are under
// mutex. Conversations are made by the UI thread, filled by this one, and freed with the worker.
//
// A key backup's job works with the same files on a thread of its own, since it may take long:
// it copies them (key_backup_messages.odin), and adds messages to them
// (message_cache_import.odin). filesMutex is held by whichever of the two touches the files, the
// conversations or the storage key, so for the rest of this module the job is this thread. The
// UI thread never takes it, and this one does not wait for it: the key stores go on being
// written, which the UI thread may wait for, and commands stay queued until the job lets go.

// How long appends are collected before they are written with one fsync.
MESSAGE_CACHE_COLLECT_TIME :: 50 * time.Millisecond
// How often at most the key store hears of new file ends (design 4.4).
MESSAGE_CACHE_REPORT_INTERVAL :: 10 * time.Second
// How often hidden messages, and copies of what did not read, are looked at whose time may be up;
// also when the worker starts.
MESSAGE_CACHE_EXPIRE_INTERVAL :: time.Hour
// How long until this thread tries again while a key backup's job has the files.
@(private = "file")
MESSAGE_CACHE_BUSY_INTERVAL :: 20 * time.Millisecond

MessageCacheCommandKind :: enum u8 {
	Load,
	Put,
	Mark,
	Remove,
	Page,
	Relist,
	Cursor,
	Release,
	DeleteConversation,
	DeleteServer,
	Usage,
	Stats,
}

@(private = "file")
MessageCacheCommand :: struct {
	kind:         MessageCacheCommandKind,
	conversation: ^MessageCacheConversation, // Not for DeleteServer and Usage
	// Put: owned, wiped when freed. forget is the record that did not read.
	message:      ^MessageCacheMessage,
	forget:       Maybe(u64),
	remove:       MessageCacheRemove,
	page:         MessageCachePage, // rows is owned
	marked:       []MessageCacheMessageRef, // Mark: owned
	ref:          MessageCacheMessageRef, // Relist
	cursor:       MessageCacheCursorChange, // Its list is owned
	fingerprint:  string, // DeleteServer: owned
}

MessageCacheEventKind :: enum u8 {
	Loaded, // key's file was read; damage says what was wrong with it
	Imported, // key's file got messages from a key backup
	Report, // How far key's file is flushed, for the key store
	// A cursor for key's file was not taken: something it covers was lost. The file's own counts.
	CursorRefused,
	WriteFailed, // The disk is full, or refuses for another reason: reason
	Usage,
	Stats,
	// A key store could not be written: reason. again: nor could the last one of this file. The UI
	// thread tries it again (MessageCacheWorker_takeFailedKeyStores).
	KeyStoreFailed,
	KeyStoreRecovered, // One that had failed is on the disk
	// The key store of key.serverKey is on the disk with the sign-in number signInNumber.
	SignInStored,
}

MessageCacheReport :: struct {
	// Zero when there is no file (any more).
	fileID:       MessageCacheFileID,
	lastSequence: u64,
	// When the first hidden message is due to be erased, Unix µs.
	eraseAt:      Maybe(i64),
	// How far the file is complete, and what of that the server may be told. The numbers are
	// historyID's.
	historyID:    common.HistoryID,
	cursor:       int,
	mark:         int,
}

// One server's part of the cache on the disk.
MessageCacheUsage :: struct {
	fingerprint: string, // Owned
	bytes:       i64,
	files:       int,
}

MessageCacheStats :: struct {
	state:   MessageCacheState,
	damage:  MessageCacheDamage, // Of the last time the file was read
	counts:  MessageCacheCounts,
	records: u64, // Sequences given out
	bytes:   i64,
	fileID:  MessageCacheFileID,
}

MessageCacheEvent :: struct {
	kind:         MessageCacheEventKind,
	key:          MessageCacheKey,
	damage:       MessageCacheDamage,
	report:       MessageCacheReport,
	usage:        []MessageCacheUsage, // Owned
	stats:        MessageCacheStats,
	reason:       string, // Not owned
	again:        bool,
	signInNumber: u64,
}

MessageCacheEvent_deinit :: proc(event: ^MessageCacheEvent) {
	for usage in event.usage {
		delete(usage.fingerprint)
	}
	delete(event.usage)
	event^ = {}
}

// What a key store's file is to say. One that could not be written is kept until it is, or until a
// newer one of the same file is (keystore_unsaved.odin).
KeyStoreWrite :: struct {
	path:         string, // Owned
	data:         []u8, // Owned; it holds chain keys
	serverKey:    common.IdentityPublicKeyBytes,
	signInNumber: u64, // Reported once it is written; 0 for none
	failures:     int, // How often in a row this file could not be written
	tryAtMS:      i64, // While the UI thread has it: when it is tried again (State_e2eeNowMS)
}

KeyStoreWrite_deinit :: proc(write: ^KeyStoreWrite) {
	wipeBytes(write.data)
	delete(write.data)
	delete(write.path)
	write^ = {}
}

MessageCacheWorker :: struct {
	mutex:           sync.Mutex,
	cond:            sync.Cond,
	commands:        [dynamic]MessageCacheCommand,
	events:          [dynamic]MessageCacheEvent,
	// At most one per path, the latest. keyStoreBusy: one that was taken off is being written.
	keyStoreWrites:  [dynamic]KeyStoreWrite,
	keyStoreBusy:    bool,
	// Those that could not be written, until the UI thread takes them. At most one per path, and
	// none that a newer write is there for.
	keyStoresFailed: [dynamic]KeyStoreWrite,
	stopping:        bool,
	// MessageCacheWorker_sync: how often it was asked for, and how much of that is done.
	syncsWanted:     u64,
	syncsDone:       u64,
	// nil in tests that run the worker themselves (MessageCacheWorker_pump).
	thread:          ^thread.Thread,
	wake:            proc(userdata: rawptr),
	wakeData:        rawptr,
	directory:       string, // Owned: <profile>/cache, or an import's
	storageKeyPath:  string, // Owned

	// The worker thread's own, and a key backup job's while it holds filesMutex. Taken before
	// mutex and before a conversation's.
	filesMutex:      sync.Mutex,
	conversations:   [dynamic]^MessageCacheConversation,
	storageKey:      StorageKey,
	storageKeyState: StorageKeyState,
	dirty:           [dynamic]^MessageCacheConversation,
	dirtySince:      time.Tick,
	// A write failed and none has worked since: it is said once. The UI thread reads it too
	// (MessageCacheWorker_canWrite).
	writeFailed:     bool,
	lastReport:      time.Tick,
	lastExpire:      time.Tick,
	// Tests: the wall clock.
	clockUS:         Maybe(i64),
}

@(private = "file")
StorageKeyState :: enum u8 {
	NotRead,
	Missing, // Made with the first cache file
	Loaded,
	Unusable, // A newer client's, or it does not read: no cache in this run
}

// directory is where the cache files are; storage.key is next to it, in the profile. Without a
// thread the caller pumps.
MessageCacheWorker_start :: proc(
	directory: string,
	wake: proc(userdata: rawptr) = nil,
	wakeData: rawptr = nil,
	threaded := true,
) -> ^MessageCacheWorker {
	worker := new(MessageCacheWorker)
	worker.directory = strings.clone(directory)
	worker.storageKeyPath = messageCacheJoinPath(
		messageCacheDirectoryOf(directory),
		STORAGE_KEY_FILE_NAME,
	)
	worker.wake = wake
	worker.wakeData = wakeData
	if threaded {
		worker.thread = thread.create_and_start_with_data(worker, messageCacheRun, context)
	}
	return worker
}

// Does everything that was asked for, reports, and ends the thread. The caller then polls the
// last events and frees the worker.
MessageCacheWorker_finish :: proc(worker: ^MessageCacheWorker) {
	if worker.thread == nil {
		MessageCacheWorker_pump(worker, true)
		return
	}
	{
		sync.guard(&worker.mutex)
		worker.stopping = true
		sync.cond_broadcast(&worker.cond)
	}
	thread.join(worker.thread)
	thread.destroy(worker.thread)
	worker.thread = nil
}

// Only after MessageCacheWorker_finish.
MessageCacheWorker_free :: proc(worker: ^MessageCacheWorker) {
	for conversation in worker.conversations {
		MessageCacheConversation_reset(conversation)
		delete(conversation.path)
		free(conversation)
	}
	delete(worker.conversations)
	delete(worker.dirty)
	for &command in worker.commands {
		MessageCacheCommand_deinit(&command)
	}
	delete(worker.commands)
	for &event in worker.events {
		MessageCacheEvent_deinit(&event)
	}
	delete(worker.events)
	for &write in worker.keyStoreWrites {
		KeyStoreWrite_deinit(&write)
	}
	delete(worker.keyStoreWrites)
	for &write in worker.keyStoresFailed {
		KeyStoreWrite_deinit(&write)
	}
	delete(worker.keyStoresFailed)
	delete(worker.directory)
	delete(worker.storageKeyPath)
	crypto.zero_explicit(&worker.storageKey, size_of(worker.storageKey))
	free(worker)
}

@(private = "file")
MessageCacheCommand_deinit :: proc(command: ^MessageCacheCommand) {
	if command.message != nil {
		delete(command.message.evidence)
		crypto.zero_explicit(command.message, size_of(MessageCacheMessage))
		free(command.message)
	}
	delete(command.page.rows)
	delete(command.marked)
	delete(command.cursor.cursor.leftBehind)
	delete(command.fingerprint)
	command^ = {}
}

// ── The UI thread's side ─────────────────────────────────────────

// The path of a conversation's file. The caller frees it.
MessageCacheWorker_path :: proc(
	worker: ^MessageCacheWorker,
	fingerprint: string,
	kind: MessageCacheConversationKind,
	id: int,
) -> string {
	directory := messageCacheJoinPath(worker.directory, fingerprint)
	defer delete(directory)
	name := messageCacheFileName(kind, id)
	defer delete(name)
	return messageCacheJoinPath(directory, name)
}

@(private = "file")
MessageCacheWorker_queue :: proc(worker: ^MessageCacheWorker, command: MessageCacheCommand) {
	sync.guard(&worker.mutex)
	append(&worker.commands, command)
	sync.cond_broadcast(&worker.cond)
}

// Makes conversation the worker's and reads its file. It must not be read before Loaded.
MessageCacheWorker_load :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) {
	MessageCacheWorker_queue(worker, {kind = .Load, conversation = conversation})
}

// Caches message, unless the file has it. message is copied. forget names its record in the file
// that did not read (MessageCacheFound.sequence).
MessageCacheWorker_put :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	message: MessageCacheMessage,
	forget: Maybe(u64) = nil,
) {
	owned := new(MessageCacheMessage)
	owned^ = message
	owned.evidence = slice.clone(message.evidence)
	MessageCacheWorker_queue(
		worker,
		{kind = .Put, conversation = conversation, message = owned, forget = forget},
	)
}

// Marks messages and edits that were put there in this run (MessageCacheConversation_mark). refs is
// copied.
MessageCacheWorker_mark :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	refs: []MessageCacheMessageRef,
) {
	MessageCacheWorker_queue(
		worker,
		{kind = .Mark, conversation = conversation, marked = slice.clone(refs)},
	)
}

MessageCacheWorker_remove :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	remove: MessageCacheRemove,
) {
	MessageCacheWorker_queue(
		worker,
		{kind = .Remove, conversation = conversation, remove = remove},
	)
}

// page.rows is copied.
MessageCacheWorker_page :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	page: MessageCachePage,
) {
	owned := page
	owned.rows = slice.clone(page.rows)
	MessageCacheWorker_queue(worker, {kind = .Page, conversation = conversation, page = owned})
}

MessageCacheWorker_relist :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
) {
	MessageCacheWorker_queue(worker, {kind = .Relist, conversation = conversation, ref = ref})
}

// The file is complete up to change.cursor once everything that was queued before this is in it.
// The cursor's list is copied.
MessageCacheWorker_moveCursor :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	change: MessageCacheCursorChange,
) {
	owned := change
	owned.cursor.leftBehind = slice.clone(change.cursor.leftBehind)
	MessageCacheWorker_queue(worker, {kind = .Cursor, conversation = conversation, cursor = owned})
}

// Gives conversation back: the worker closes its file and frees it once everything that was asked
// for before is done. The caller has forgotten it, and nobody else may hold it.
MessageCacheWorker_release :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) {
	MessageCacheWorker_queue(worker, {kind = .Release, conversation = conversation})
}

MessageCacheWorker_deleteConversation :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) {
	MessageCacheWorker_queue(worker, {kind = .DeleteConversation, conversation = conversation})
}

// Deletes every cache file of the server with fingerprint.
MessageCacheWorker_deleteServer :: proc(worker: ^MessageCacheWorker, fingerprint: string) {
	if !keyStoreFingerprintIsValid(fingerprint) {
		return
	}
	MessageCacheWorker_queue(
		worker,
		{kind = .DeleteServer, fingerprint = strings.clone(fingerprint)},
	)
}

MessageCacheWorker_requestUsage :: proc(worker: ^MessageCacheWorker) {
	MessageCacheWorker_queue(worker, {kind = .Usage})
}

// Answered once everything asked for before is on the disk.
MessageCacheWorker_requestStats :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) {
	MessageCacheWorker_queue(worker, {kind = .Stats, conversation = conversation})
}

// The caller owns the event.
MessageCacheWorker_pollEvent :: proc(
	worker: ^MessageCacheWorker,
) -> (
	event: MessageCacheEvent,
	ok: bool,
) {
	sync.guard(&worker.mutex)
	if len(worker.events) == 0 {
		return {}, false
	}
	event = worker.events[0]
	ordered_remove(&worker.events, 0)
	return event, true
}

// Writes data to the key store file at path, in place of an earlier write that did not start yet or
// that failed. Takes data. If it has a sign-in number that is not confirmed yet (signInNumber, else
// 0), SignInStored says when it is on the disk. failures is how often this file could not be
// written before.
MessageCacheWorker_saveKeyStore :: proc(
	worker: ^MessageCacheWorker,
	path: string,
	data: []u8,
	serverKey := common.IdentityPublicKeyBytes{},
	signInNumber := u64(0),
	failures := 0,
) {
	sync.guard(&worker.mutex)
	failures := failures
	if index := keyStoreWriteIndex(worker.keyStoresFailed[:], path); index >= 0 {
		failures = max(failures, worker.keyStoresFailed[index].failures)
		KeyStoreWrite_deinit(&worker.keyStoresFailed[index])
		ordered_remove(&worker.keyStoresFailed, index)
	}
	if index := keyStoreWriteIndex(worker.keyStoreWrites[:], path); index >= 0 {
		write := &worker.keyStoreWrites[index]
		wipeBytes(write.data)
		delete(write.data)
		write.data = data
		write.signInNumber = signInNumber
		write.failures = max(failures, write.failures)
		return
	}
	append(
		&worker.keyStoreWrites,
		KeyStoreWrite {
			path = strings.clone(path),
			data = data,
			serverKey = serverKey,
			signInNumber = signInNumber,
			failures = failures,
		},
	)
	sync.cond_broadcast(&worker.cond)
}

// The write for the file at path, or -1.
keyStoreWriteIndex :: proc(writes: []KeyStoreWrite, path: string) -> int {
	for write, index in writes {
		if write.path == path {
			return index
		}
	}
	return -1
}

// Moves the key stores that could not be written to failed. The caller owns them then.
MessageCacheWorker_takeFailedKeyStores :: proc(
	worker: ^MessageCacheWorker,
	failed: ^[dynamic]KeyStoreWrite,
) {
	sync.guard(&worker.mutex)
	append(failed, ..worker.keyStoresFailed[:])
	clear(&worker.keyStoresFailed)
}

// Waits until every key store handed over is on the disk or has failed, for whoever reads one from
// there.
MessageCacheWorker_waitForKeyStores :: proc(worker: ^MessageCacheWorker) {
	if worker.thread == nil {
		messageCacheWriteKeyStores(worker)
		return
	}
	sync.guard(&worker.mutex)
	for (len(worker.keyStoreWrites) > 0 || worker.keyStoreBusy) && !worker.stopping {
		sync.cond_wait(&worker.cond, &worker.mutex)
	}
}

// Whether every key store handed over is on the disk, and none failed that the UI thread has not
// heard of yet (KeyStoreFailed).
MessageCacheWorker_keyStoresAreWritten :: proc(worker: ^MessageCacheWorker) -> bool {
	sync.guard(&worker.mutex)
	for event in worker.events {
		if event.kind == .KeyStoreFailed {
			return false
		}
	}
	return(
		len(worker.keyStoreWrites) == 0 &&
		len(worker.keyStoresFailed) == 0 &&
		!worker.keyStoreBusy \
	)
}

// ── A key backup job's side ──────────────────────────────────────

// Waits until everything that was asked for so far is in the files. Not on the UI thread: a file
// may have to be read first.
MessageCacheWorker_sync :: proc(worker: ^MessageCacheWorker) {
	if worker.thread == nil {
		MessageCacheWorker_pump(worker, true)
		return
	}
	sync.guard(&worker.mutex)
	worker.syncsWanted += 1
	wanted := worker.syncsWanted
	sync.cond_broadcast(&worker.cond)
	for worker.syncsDone < wanted && !worker.stopping {
		sync.cond_wait(&worker.cond, &worker.mutex)
	}
}

// The profile's storage key, which with make is made when there is none. False without one, or
// when it cannot be used. The caller wipes it.
MessageCacheWorker_storageKey :: proc(
	worker: ^MessageCacheWorker,
	make := false,
) -> (
	key: StorageKey,
	ok: bool,
) {
	sync.guard(&worker.filesMutex)
	messageCacheReadStorageKey(worker)
	if make {
		if err := messageCacheMakeStorageKey(worker); err != nil {
			fmt.println("[Error] storage.key could not be made:", err)
		}
	}
	return worker.storageKey, worker.storageKeyState == .Loaded
}

// Adds messages to conversation's file, in one append. The caller holds filesMutex and has
// verified them. Those that repeat another one's chain position are not taken.
MessageCacheWorker_add :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
	messages: []MessageCacheMessage,
) -> os.Error {
	messageCacheMakeStorageKey(worker) or_return
	// What the worker had queued itself.
	MessageCacheConversation_flush(conversation) or_return
	for message in messages {
		MessageCacheConversation_put(conversation, message, worker.storageKey) or_return
	}
	return MessageCacheConversation_flush(conversation)
}

// Tells the UI thread that conversation has new messages, and the worker's that there is
// something to report.
MessageCacheWorker_imported :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) {
	messageCacheEmit(worker, {kind = .Imported, key = conversation.key})
	sync.guard(&worker.mutex)
	sync.cond_broadcast(&worker.cond)
}

// ── The worker's thread ──────────────────────────────────────────

@(private = "file")
messageCacheRun :: proc(data: rawptr) {
	worker := (^MessageCacheWorker)(data)
	common.setThreadName("hc-msgcache")
	messageCacheDeleteTemporaryFiles(worker)
	for {
		wait := MESSAGE_CACHE_BUSY_INTERVAL
		hasFiles := sync.try_lock(&worker.filesMutex)
		if hasFiles {
			wait = messageCacheNextDeadline(worker)
			sync.unlock(&worker.filesMutex)
		}
		{
			sync.guard(&worker.mutex)
			isAsked := len(worker.commands) > 0 || worker.syncsDone != worker.syncsWanted
			if len(worker.keyStoreWrites) == 0 &&
			   !(isAsked && hasFiles) &&
			   !worker.stopping &&
			   wait > 0 {
				sync.cond_wait_with_timeout(&worker.cond, &worker.mutex, wait)
			}
		}
		stopping := sync.atomic_load(&worker.stopping)
		MessageCacheWorker_pump(worker, stopping)
		free_all(context.temp_allocator)
		if stopping {
			return
		}
	}
}

// How long until something is due that no command announces.
@(private = "file")
messageCacheNextDeadline :: proc(worker: ^MessageCacheWorker) -> time.Duration {
	if worker.lastExpire == {} {
		return 0
	}
	wait := MESSAGE_CACHE_EXPIRE_INTERVAL - time.tick_since(worker.lastExpire)
	if len(worker.dirty) > 0 {
		wait = min(wait, MESSAGE_CACHE_COLLECT_TIME - time.tick_since(worker.dirtySince))
	}
	for conversation in worker.conversations {
		if conversation.reportDue {
			wait = min(wait, messageCacheUntilReport(worker))
			break
		}
	}
	return wait
}

@(private = "file")
messageCacheUntilReport :: proc(worker: ^MessageCacheWorker) -> time.Duration {
	if worker.lastReport == {} {
		return 0
	}
	return MESSAGE_CACHE_REPORT_INTERVAL - time.tick_since(worker.lastReport)
}

// One round: every queued command, and what became due. everything also does what would wait. The
// key stores come first, and again after every command: a pin, a trust decision or a room's head
// must not wait while a large file is read or written anew.
MessageCacheWorker_pump :: proc(worker: ^MessageCacheWorker, everything: bool) {
	messageCacheWriteKeyStores(worker)
	if everything {
		sync.lock(&worker.filesMutex)
	} else if !sync.try_lock(&worker.filesMutex) {
		return
	}
	defer sync.unlock(&worker.filesMutex)
	commands: [dynamic]MessageCacheCommand
	defer delete(commands)
	syncs: u64
	{
		sync.guard(&worker.mutex)
		commands, worker.commands = worker.commands, nil
		syncs = worker.syncsWanted
	}
	for &command in commands {
		// In the order they were asked for: a page or a report finds what was put before it. A
		// delete looks to that itself (MessageCacheConversation_remove). A cursor goes into the
		// same append as what it covers.
		if command.kind != .Put && command.kind != .Remove && command.kind != .Cursor {
			messageCacheFlushDirty(worker)
		}
		messageCacheHandle(worker, &command)
		MessageCacheCommand_deinit(&command)
		messageCacheWriteKeyStores(worker)
	}
	if everything ||
	   syncs != worker.syncsDone ||
	   time.tick_since(worker.dirtySince) >= MESSAGE_CACHE_COLLECT_TIME {
		messageCacheFlushDirty(worker)
	}
	isExpireDue :=
		worker.lastExpire == {} ||
		time.tick_since(worker.lastExpire) >= MESSAGE_CACHE_EXPIRE_INTERVAL
	if isExpireDue {
		worker.lastExpire = time.tick_now()
		messageCacheExpireCopies(worker)
		for conversation in worker.conversations {
			MessageCacheConversation_expire(conversation, messageCacheNowUS(worker))
			MessageCacheConversation_rewriteWhenDue(conversation, worker.storageKey)
			messageCacheWriteKeyStores(worker)
		}
	}
	if everything || isExpireDue {
		messageCacheWriteOwed(worker)
	}
	for conversation in worker.conversations {
		if conversation.cursorRefused {
			conversation.cursorRefused = false
			messageCacheEmit(worker, {kind = .CursorRefused, key = conversation.key})
		}
	}
	if everything || messageCacheUntilReport(worker) <= 0 {
		messageCacheReport(worker)
	}
	if syncs != worker.syncsDone {
		sync.guard(&worker.mutex)
		worker.syncsDone = syncs
		sync.cond_broadcast(&worker.cond)
	}
}

messageCacheNowUS :: proc(worker: ^MessageCacheWorker) -> i64 {
	return worker.clockUS.? or_else time.time_to_unix_nano(time.now()) / 1000
}

@(private = "file")
messageCacheEmit :: proc(worker: ^MessageCacheWorker, event: MessageCacheEvent) {
	{
		sync.guard(&worker.mutex)
		append(&worker.events, event)
	}
	if worker.wake != nil {
		worker.wake(worker.wakeData)
	}
}

@(private = "file")
messageCacheHandle :: proc(worker: ^MessageCacheWorker, command: ^MessageCacheCommand) {
	conversation := command.conversation
	if conversation != nil && !slice.contains(worker.conversations[:], conversation) {
		append(&worker.conversations, conversation)
	}
	now := messageCacheNowUS(worker)
	err: os.Error
	switch command.kind {
	case .Load:
		messageCacheReadStorageKey(worker)
		if worker.storageKeyState == .Unusable ||
		   !messageCacheReleaseOther(worker, conversation) {
			sync.guard(&conversation.mutex)
			conversation.state = .Unavailable
		} else {
			key: Maybe(StorageKey)
			if worker.storageKeyState == .Loaded {
				key = worker.storageKey
			}
			MessageCacheConversation_load(conversation, key, now)
		}
		damage := conversation.damage
		if damage != {} {
			fmt.println("[Warning] A message cache file was damaged:", damage)
		}
		messageCacheEmit(worker, {kind = .Loaded, key = conversation.key, damage = damage})
	case .Put:
		if conversation.state != .Ready || conversation.readOnly {
			return
		}
		if sequence, isSet := command.forget.?; isSet {
			ref := MessageCacheMessageRef {
				command.message.senderUserID,
				command.message.clientMessageID,
			}
			MessageCacheConversation_forgetRecord(conversation, ref, sequence)
		}
		err = messageCacheMakeStorageKey(worker)
		if err == nil {
			err = MessageCacheConversation_put(conversation, command.message^, worker.storageKey)
		}
		if err != nil {
			MessageCacheConversation_noteLoss(conversation)
		}
		messageCacheCollect(worker, conversation)
	case .Mark:
		err = MessageCacheConversation_mark(conversation, command.marked)
	case .Remove:
		if conversation.handle == nil && command.remove.signature != {} {
			// It may have to be noted, in a new file.
			err = messageCacheMakeStorageKey(worker)
		}
		key: Maybe(StorageKey)
		if worker.storageKeyState == .Loaded {
			key = worker.storageKey
		}
		removeErr := MessageCacheConversation_remove(conversation, command.remove, now, key)
		err = err != nil ? err : removeErr
		if err != nil {
			MessageCacheConversation_noteLoss(conversation)
		}
		MessageCacheConversation_rewriteWhenDue(conversation, worker.storageKey)
		messageCacheCollect(worker, conversation)
	case .Page:
		err = MessageCacheConversation_applyPage(conversation, command.page, now)
	case .Relist:
		err = MessageCacheConversation_relist(conversation, command.ref, now)
	case .Cursor:
		// Cursor records are small and there are many of them.
		MessageCacheConversation_rewriteWhenDue(conversation, worker.storageKey)
		err = messageCacheMakeStorageKey(worker)
		taken := false
		if err == nil {
			taken, err = MessageCacheConversation_moveCursor(
				conversation,
				command.cursor,
				worker.storageKey,
			)
		}
		conversation.cursorRefused ||= !taken
		messageCacheCollect(worker, conversation)
	case .Release:
		messageCacheRelease(worker, conversation)
		return
	case .DeleteConversation:
		messageCacheReadStorageKey(worker)
		MessageCacheConversation_deleteFiles(
			conversation,
			worker.storageKeyState == .Unusable ? .Unavailable : .Ready,
		)
	case .DeleteServer:
		messageCacheDeleteServer(worker, command.fingerprint)
	case .Usage:
		messageCacheEmit(worker, {kind = .Usage, usage = messageCacheMeasure(worker)})
	case .Stats:
		stats := MessageCacheStats {
			state   = conversation.state,
			damage  = conversation.damage,
			counts  = MessageCacheIndex_counts(conversation.index),
			records = conversation.nextSequence,
			bytes   = conversation.end,
			fileID  = conversation.header.fileID,
		}
		messageCacheEmit(worker, {kind = .Stats, key = conversation.key, stats = stats})
	}
	messageCacheNoteWrite(worker, err)
}

// What conversation has queued is written MESSAGE_CACHE_COLLECT_TIME after the first of it.
@(private = "file")
messageCacheCollect :: proc(worker: ^MessageCacheWorker, conversation: ^MessageCacheConversation) {
	if len(conversation.pendingRecords) == 0 || slice.contains(worker.dirty[:], conversation) {
		return
	}
	if len(worker.dirty) == 0 {
		worker.dirtySince = time.tick_now()
	}
	append(&worker.dirty, conversation)
}

// A failed write is said once, until one works again. What could not be cached is still on the
// server and is taken the next time it is shown, and so is what could not be hidden. An erased
// message's Removed record is owed (messageCacheWriteOwed).
@(private = "file")
messageCacheNoteWrite :: proc(worker: ^MessageCacheWorker, err: os.Error) {
	if err == nil {
		return
	}
	if !worker.writeFailed {
		fmt.println("[Warning] The message cache could not be written:", err)
		reason := fileErrorIsDiskFull(err) ? "the disk is full" : "the disk refused it"
		messageCacheEmit(worker, {kind = .WriteFailed, reason = reason})
	}
	sync.atomic_store(&worker.writeFailed, true)
}

// Whether the last write to a cache file worked. For any thread.
MessageCacheWorker_canWrite :: proc(worker: ^MessageCacheWorker) -> bool {
	return !sync.atomic_load(&worker.writeFailed)
}

@(private = "file")
messageCacheFlushDirty :: proc(worker: ^MessageCacheWorker) {
	for conversation in worker.dirty {
		hadRecords := len(conversation.pendingRecords) > 0
		err := MessageCacheConversation_flush(conversation)
		if err == nil && hadRecords && worker.writeFailed {
			// There is room again.
			sync.atomic_store(&worker.writeFailed, false)
			messageCacheWriteOwed(worker)
		}
		messageCacheNoteWrite(worker, err)
	}
	clear(&worker.dirty)
}

// Writes the Removed records that the disk did not take when their messages were erased.
@(private = "file")
messageCacheWriteOwed :: proc(worker: ^MessageCacheWorker) {
	for conversation in worker.conversations {
		if MessageCacheConversation_owes(conversation) {
			messageCacheNoteWrite(worker, MessageCacheConversation_flush(conversation))
		}
	}
}

@(private = "file")
messageCacheReport :: proc(worker: ^MessageCacheWorker) {
	for conversation in worker.conversations {
		if !conversation.reportDue {
			continue
		}
		worker.lastReport = time.tick_now()
		messageCacheReportOne(worker, conversation)
	}
}

@(private = "file")
messageCacheReportOne :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) {
	conversation.reportDue = false
	conversation.isReported = conversation.handle != nil
	report := MessageCacheReport {
		fileID       = conversation.header.fileID,
		lastSequence = max(conversation.nextSequence, 1) - 1,
		eraseAt      = MessageCacheConversation_eraseAt(conversation),
		historyID    = conversation.cursor.historyID,
		cursor       = conversation.cursor.changeID,
		mark         = messageCacheCursorMark(conversation.cursor),
	}
	messageCacheEmit(worker, {kind = .Report, key = conversation.key, report = report})
}

// Closes the file of a conversation that the UI thread gave back, and frees it. What was queued is
// in the file by now (MessageCacheWorker_pump). A delete that the disk did not take is still owed,
// and its messages stay readable until it is written: such a conversation is kept, which is
// tried again when it is wanted again (messageCacheReleaseOther).
@(private = "file")
messageCacheRelease :: proc(worker: ^MessageCacheWorker, conversation: ^MessageCacheConversation) {
	if MessageCacheConversation_owes(conversation) {
		messageCacheNoteWrite(worker, MessageCacheConversation_flush(conversation))
		if MessageCacheConversation_owes(conversation) {
			return
		}
	}
	if conversation.reportDue {
		messageCacheReportOne(worker, conversation)
	}
	if conversation.cursorRefused {
		messageCacheEmit(worker, {kind = .CursorRefused, key = conversation.key})
	}
	for candidate, index in worker.conversations {
		if candidate == conversation {
			unordered_remove(&worker.conversations, index)
			break
		}
	}
	MessageCacheConversation_reset(conversation)
	delete(conversation.path)
	free(conversation)
}

// Before the file of conversation is read: false when one that was given back still has it.
@(private = "file")
messageCacheReleaseOther :: proc(
	worker: ^MessageCacheWorker,
	conversation: ^MessageCacheConversation,
) -> bool {
	for other in worker.conversations {
		if other != conversation && other.path == conversation.path {
			messageCacheRelease(worker, other)
			break
		}
	}
	for other in worker.conversations {
		if other != conversation && other.path == conversation.path {
			return false
		}
	}
	return true
}

@(private = "file")
messageCacheWriteKeyStores :: proc(worker: ^MessageCacheWorker) {
	for {
		write: KeyStoreWrite
		{
			sync.guard(&worker.mutex)
			worker.keyStoreBusy = false
			if len(worker.keyStoreWrites) == 0 {
				sync.cond_broadcast(&worker.cond)
				return
			}
			write = worker.keyStoreWrites[0]
			ordered_remove(&worker.keyStoreWrites, 0)
			worker.keyStoreBusy = true
		}
		options := KeyStoreWrite_options(write) + {.Flush}
		if ok, reason := keyStoreWriteFile(write.path, write.data, options); !ok {
			again := write.failures > 0
			messageCacheKeepFailed(worker, &write)
			messageCacheEmit(worker, {kind = .KeyStoreFailed, reason = reason, again = again})
			continue
		}
		if write.failures > 0 {
			KeyStoreWrite_logRecovered(write)
			messageCacheEmit(worker, {kind = .KeyStoreRecovered})
		}
		if write.signInNumber > 0 {
			event := MessageCacheEvent {
				kind         = .SignInStored,
				signInNumber = write.signInNumber,
			}
			event.key.serverKey = write.serverKey
			messageCacheEmit(worker, event)
		}
		KeyStoreWrite_deinit(&write)
	}
}

// Keeps a write that failed for the UI thread, unless a newer one of its file has come meanwhile.
// Takes write.
@(private = "file")
messageCacheKeepFailed :: proc(worker: ^MessageCacheWorker, write: ^KeyStoreWrite) {
	sync.guard(&worker.mutex)
	write.failures += 1
	if index := keyStoreWriteIndex(worker.keyStoreWrites[:], write.path); index >= 0 {
		newer := &worker.keyStoreWrites[index]
		newer.failures = max(newer.failures, write.failures)
		KeyStoreWrite_deinit(write)
		return
	}
	append(&worker.keyStoresFailed, write^)
	write^ = {}
}

// ── storage.key ──────────────────────────────────────────────────

STORAGE_KEY_DAMAGED_SUFFIX :: ".damaged-"

// The client writes it 0600. A copied profile, or an archive that was unpacked, may have made it
// readable for others.
@(private = "file")
messageCacheTightenStorageKey :: proc(path: string) {
	when ODIN_OS != .Windows {
		info, statErr := os.stat(path, context.temp_allocator)
		if statErr != nil || info.mode & os.perm(0o077) == {} {
			return
		}
		if err := os.change_mode(path, os.perm(0o600)); err != nil {
			fmt.println("[Warning] Others on this computer may be able to read storage.key:", err)
			return
		}
		fmt.println("[Warning] Others on this computer could read storage.key; not any more")
	}
}

@(private = "file")
messageCacheReadStorageKey :: proc(worker: ^MessageCacheWorker) {
	if worker.storageKeyState != .NotRead {
		return
	}
	data, state, readErr := startFileRead(worker.storageKeyPath)
	if state == .Missing {
		worker.storageKeyState = .Missing
		return
	}
	defer {
		wipeBytes(data)
		delete(data)
	}
	if state != .Read {
		fmt.println("[Warning] storage.key could not be read; messages are not cached:", readErr)
		worker.storageKeyState = .Unusable
		return
	}
	messageCacheTightenStorageKey(worker.storageKeyPath)
	problem: StorageKeyProblem
	worker.storageKey, problem = storageKeyDecode(data)
	switch problem {
	case .None:
		worker.storageKeyState = .Loaded
	case .Newer:
		fmt.println("[Info] A newer HayChat wrote storage.key; messages are not cached")
		worker.storageKeyState = .Unusable
	case .Damaged:
		// Kept for a week: somebody may still make sense of it. The cache files it opened are
		// moved aside when they are wanted, and kept as long.
		random, randomOK := newRandomName()
		defer delete(random)
		aside := strings.concatenate({worker.storageKeyPath, STORAGE_KEY_DAMAGED_SUFFIX, random})
		defer delete(aside)
		if !randomOK ||
		   messageCacheStampCopy(worker.storageKeyPath, messageCacheNowUS(worker)) != nil ||
		   os.rename(worker.storageKeyPath, aside) != nil {
			worker.storageKeyState = .Unusable
			return
		}
		fmt.println("[Warning] storage.key was damaged and was moved to", aside)
		worker.storageKeyState = .Missing
	}
}

// Makes the profile's storage key when it has none. It is on the disk before anything is sealed
// with it.
@(private = "file")
messageCacheMakeStorageKey :: proc(worker: ^MessageCacheWorker) -> os.Error {
	messageCacheReadStorageKey(worker)
	if worker.storageKeyState != .Missing {
		return worker.storageKeyState == .Loaded ? nil : .Unsupported
	}
	key: StorageKey
	defer crypto.zero_explicit(&key, size_of(key))
	if !common.generateRandomBytes(key[:]) {
		return .Unsupported
	}
	data := storageKeyEncode(key)
	defer crypto.zero_explicit(&data, size_of(data))
	writeFileAtomically(worker.storageKeyPath, data[:], {.Flush}) or_return
	syncDirectory(messageCacheDirectoryOf(worker.storageKeyPath)) or_return
	worker.storageKey = key
	worker.storageKeyState = .Loaded
	return nil
}

// ── The directory ────────────────────────────────────────────────

// Calls visit for every server directory of the cache.
@(private = "file")
messageCacheEachServer :: proc(
	worker: ^MessageCacheWorker,
	data: rawptr,
	visit: proc(data: rawptr, fingerprint, path: string),
) {
	entries, readErr := os.read_all_directory_by_path(worker.directory, context.allocator)
	if readErr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		if entry.type == .Directory && keyStoreFingerprintIsValid(entry.name) {
			path := messageCacheJoinPath(worker.directory, entry.name)
			defer delete(path)
			visit(data, entry.name, path)
		}
	}
}

// What rewrites and new files that a crash cut short left behind.
@(private = "file")
messageCacheDeleteTemporaryFiles :: proc(worker: ^MessageCacheWorker) {
	messageCacheEachServer(worker, nil, proc(data: rawptr, fingerprint, path: string) {
		removeLeftoverTemporaryFiles(path)
	})
}

// Deletes the copies of what did not read (message_cache_file.odin) and of a damaged storage.key,
// MESSAGE_CACHE_HOLD_US after they were made. One from the future says that the clock was wrong
// then or is now, and the time starts again.
@(private = "file")
messageCacheExpireCopies :: proc(worker: ^MessageCacheWorker) {
	expireIn :: proc(directory: string, nowUS: i64, isCopy: proc(name: string) -> bool) {
		entries, readErr := os.read_all_directory_by_path(directory, context.allocator)
		if readErr != nil {
			return
		}
		defer os.file_info_slice_delete(entries, context.allocator)
		for entry in entries {
			madeUS := time.time_to_unix_nano(entry.modification_time) / 1000
			age := nowUS - madeUS
			if entry.type != .Regular ||
			   !isCopy(entry.name) ||
			   (age >= 0 && age < MESSAGE_CACHE_HOLD_US) {
				continue
			}
			path := messageCacheJoinPath(directory, entry.name)
			defer delete(path)
			err: os.Error
			if age < 0 {
				err = messageCacheStampCopy(path, nowUS)
			} else {
				fmt.println("[Info] Deleting what did not read a week ago:", path)
				err = os.remove(path)
			}
			if err != nil {
				fmt.println("[Warning] An old copy of a message cache file is left:", err)
			}
		}
	}
	nowUS := messageCacheNowUS(worker)
	messageCacheEachServer(worker, &nowUS, proc(data: rawptr, fingerprint, path: string) {
		expireIn(path, (^i64)(data)^, proc(name: string) -> bool {
			_, _, isCopy, _ := messageCacheParseFileName(name)
			return isCopy
		})
	})
	expireIn(
		messageCacheDirectoryOf(worker.storageKeyPath),
		nowUS,
		proc(name: string) -> bool {
			PREFIX :: STORAGE_KEY_FILE_NAME + STORAGE_KEY_DAMAGED_SUFFIX
			random := strings.trim_prefix(name, PREFIX)
			return len(random) < len(name) && randomNameIsValid(random)
		},
	)
}

@(private = "file")
messageCacheMeasure :: proc(worker: ^MessageCacheWorker) -> []MessageCacheUsage {
	usages: [dynamic]MessageCacheUsage
	messageCacheEachServer(worker, &usages, proc(data: rawptr, fingerprint, path: string) {
		entries, readErr := os.read_all_directory_by_path(path, context.allocator)
		if readErr != nil {
			return
		}
		defer os.file_info_slice_delete(entries, context.allocator)
		usage: MessageCacheUsage
		for entry in entries {
			if _, _, _, ok := messageCacheParseFileName(entry.name); ok {
				usage.files += 1
				usage.bytes += entry.size
			}
		}
		if usage.files > 0 {
			usage.fingerprint = strings.clone(fingerprint)
			append((^[dynamic]MessageCacheUsage)(data), usage)
		}
	})
	return usages[:]
}

@(private = "file")
messageCacheDeleteServer :: proc(worker: ^MessageCacheWorker, fingerprint: string) {
	directory := messageCacheJoinPath(worker.directory, fingerprint)
	defer delete(directory)
	for conversation in worker.conversations {
		if messageCacheDirectoryOf(conversation.path) == directory {
			// Closed first: Windows does not delete an open file.
			sync.guard(&conversation.mutex)
			MessageCacheConversation_reset(conversation)
			conversation.hadFile = false
			conversation.expected = {}
			conversation.damage = {}
			conversation.reportDue = true
			conversation.deletions += 1
			conversation.losses += 1
		}
	}
	entries, readErr := os.read_all_directory_by_path(directory, context.allocator)
	if readErr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		if _, _, _, ok := messageCacheParseFileName(entry.name); ok {
			path := messageCacheJoinPath(directory, entry.name)
			defer delete(path)
			if err := os.remove(path); err != nil {
				fmt.println("[Warning] A message cache file could not be deleted:", err)
			}
		}
	}
	removeLeftoverTemporaryFiles(directory)
	// Only when nothing else is in it.
	_ = os.remove(directory)
	_ = syncDirectory(worker.directory)
}
