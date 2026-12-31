package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// "Only add the messages this computer lacks" (#85, docs/plan/2026-12-24-forward-secrecy.md 9):
// the messages of a key backup of this account come into the message cache, next to what is there.
// It takes nothing else out of the backup and changes nothing of what this computer has.
//
// Another computer wrote these records, or somebody who knows the passphrase. So nothing in them
// counts but the messages themselves, and each is checked again as if the server had just sent it
// (messageCacheImportCheck): against the account and the devices this computer knows of its sender
// (protocol 54: one by a device that was removed since is taken and marked, as from the server),
// and in a room against the member log this computer has verified. No device list is learned here.
// What the backup says of deletions is not taken over either, only that a message is not added
// which the backup's own computer had to delete. What was deleted or hidden here is not added
// again (MessageCacheConversation_mayAdd).
//
// Two things in a record are nobody's word but the backup's, since no signature covers them: the
// server's ID of the message, and its time. A wrong ID makes the message a copy of another one,
// which is not shown.
//
// This runs on the thread of a key backup's job (key_backup_state.odin):
//
//   1. The backup's files are written into a directory of their own, under a key that only this
//      run has, and read there.
//   2. The UI thread is asked what this computer knows of each conversation: who wrote in it, the
//      member log, its own file. It fetches what it does not have, and after
//      MESSAGE_CACHE_IMPORT_PATIENCE goes on without (State_messageCacheImportAnswer).
//   3. Conversation by conversation, what is lacking is checked and appended. The files belong to
//      this job while it holds MessageCacheWorker.filesMutex, for one append at a time.
//
// Stopping it leaves what was added so far, and the next time goes on from there.

// How long the servers have to say who wrote the messages, and to connect after a restore.
MESSAGE_CACHE_IMPORT_PATIENCE :: 30 * time.Second
// What is appended with one fsync.
@(private = "file")
MESSAGE_CACHE_IMPORT_BATCH_BYTES :: 1024 * 1024
@(private = "file")
MESSAGE_CACHE_IMPORT_WAIT :: 50 * time.Millisecond

// Why a conversation's messages were not added.
MessageCacheImportProblem :: enum u8 {
	None,
	NoServer, // Its server is not in the list
	NotConnected, // Its server did not answer in time
	OtherAccount, // This identity is another account there
	NotInRoom,
	BadRoomLog, // The room's member log did not verify
	Unusable, // This computer's own file cannot be used in this run
	Deleted, // Its messages were deleted here meanwhile
}

MessageCacheImportResult :: struct {
	messages:    int, // Added
	edits:       int,
	present:     int, // Were here
	removed:     int, // Deleted here
	refused:     int, // Not checked successfully
	// Conversations that were left out, and what they have in the backup.
	skipped:     [MessageCacheImportProblem]int,
	skippedSize: int,
	// Part of the backup did not read.
	isDamaged:   bool,
}

@(private = "file")
MessageCacheImportSender :: struct {
	userID:   int,
	// The UI thread's: a copy of what this computer knows of the account.
	account:  common.KnownDeviceLists,
	isKnown:  bool,
	// Of a room: copied from its log (common.roomLogSpansInclude).
	spans:    []common.RoomLogDeviceSpan,
}

// An account that was looked up and is not known here, and whose key the server may still send.
@(private = "file")
MessageCacheImportMissing :: struct {
	serverID: int,
	userID:   int,
}

@(private = "file")
MessageCacheImportConversation :: struct {
	key:           MessageCacheKey,
	accountUserID: int,
	path:          string, // Of the backup's file, owned
	size:          int, // Messages and edits
	// Everybody who wrote in it, and in a direct conversation both sides.
	senders:       [dynamic]MessageCacheImportSender,
	// From here on the UI thread's answer.
	isSettled:     bool,
	serverID:      int,
	problem:       MessageCacheImportProblem,
	conversation:  ^MessageCacheConversation, // The worker's
	deletions:     u64, // Its count then
	memberships:   [dynamic]RoomLogMembership,
	epoch:         int, // How far they go
}

@(private = "file")
MessageCacheImportStep :: enum u8 {
	Working,
	Asking, // conversations is the UI thread's
	Answered,
}

MessageCacheImport :: struct {
	worker:        ^MessageCacheWorker,
	messages:      ^KeyBackupMessages, // Borrowed
	directory:     string, // Borrowed: where the backup's files go, which this deletes
	progress:      ^KeyBackupProgress, // Borrowed
	wake:          proc(userdata: rawptr),
	wakeData:      rawptr,
	patience:      time.Duration, // 0: MESSAGE_CACHE_IMPORT_PATIENCE
	beforeWrite:   proc(task: ^MessageCacheImport), // Tests
	result:        MessageCacheImportResult,
	// Below: this file's own.
	storageKey:    StorageKey, // Of directory
	mutex:         sync.Mutex,
	cond:          sync.Cond,
	step:          MessageCacheImportStep, // Under mutex
	askedAt:       time.Tick,
	conversations: [dynamic]MessageCacheImportConversation,
}

MessageCacheImport_deinit :: proc(task: ^MessageCacheImport) {
	for &item in task.conversations {
		delete(item.path)
		for &sender in item.senders {
			common.KnownDeviceLists_deinit(&sender.account)
			delete(sender.spans)
		}
		delete(item.senders)
		delete(item.memberships)
	}
	delete(task.conversations)
	task.conversations = nil
	crypto.zero_explicit(&task.storageKey, size_of(task.storageKey))
}

// ── The job's side ───────────────────────────────────────────────

// Does all of it. result is right also after an error, for what was added before.
MessageCacheImport_run :: proc(task: ^MessageCacheImport) -> KeyBackupError {
	if !common.generateRandomBytes(task.storageKey[:]) {
		return .NoRandomness
	}
	// Whoever frees the job deletes it too, but that is the UI thread, and this can take a while.
	defer os.remove_all(task.directory)
	summary := keyBackupStageMessages(
		task.messages,
		task.directory,
		task.storageKey,
		task.progress,
	) or_return
	task.result.isDamaged = !keyBackupMessagesAreWhole(summary)
	for file in keyBackupListCacheFiles(task.directory) {
		if keyBackupIsCancelled(task.progress) {
			return .Cancelled
		}
		MessageCacheImport_list(task, file.path)
	}
	// Deletions that were asked for before this one are done, so that a later one shows.
	MessageCacheWorker_sync(task.worker)
	if !MessageCacheImport_ask(task) {
		return .Cancelled
	}
	// The conversations it named are read.
	MessageCacheWorker_sync(task.worker)
	total := 0
	for item in task.conversations {
		total += item.size
	}
	keyBackupProgressBegin(task.progress, i64(total))
	for &item in task.conversations {
		MessageCacheImport_add(task, &item) or_return
	}
	return .None
}

// The backup's file at path, read. The caller resets it and frees its path.
messageCacheImportOpen :: proc(
	task: ^MessageCacheImport,
	path: string,
	opened: ^MessageCacheConversation,
) -> bool {
	data: [MESSAGE_CACHE_HEADER_SIZE]u8
	handle, openErr := os.open(path)
	if openErr != nil {
		return false
	}
	count, _ := os.read_full_at(handle, data[:], 0)
	os.close(handle)
	header, fileKey, problem := messageCacheDecodeHeader(data[:count], task.storageKey)
	crypto.zero_explicit(&fileKey, size_of(fileKey))
	if problem != .None {
		return false
	}
	opened.key = messageCacheKeyOf(header)
	opened.accountUserID = header.accountUserID
	opened.path = path
	// What its own computer would have erased by now is erased here too.
	MessageCacheConversation_load(opened, task.storageKey, messageCacheNowUS(task.worker))
	return opened.state == .Ready && opened.handle != nil
}

@(private = "file")
MessageCacheImport_list :: proc(task: ^MessageCacheImport, path: string) {
	opened: MessageCacheConversation
	defer MessageCacheConversation_reset(&opened)
	if !messageCacheImportOpen(task, path, &opened) {
		task.result.isDamaged = true
		return
	}
	task.result.isDamaged ||= .Records in opened.damage
	item := MessageCacheImportConversation {
		key           = opened.key,
		accountUserID = opened.accountUserID,
	}
	if item.key.kind == .Direct {
		append(&item.senders, MessageCacheImportSender{userID = item.accountUserID})
		append(&item.senders, MessageCacheImportSender{userID = item.key.id})
	}
	for entry in opened.index.entries {
		if !entry.hasRecord {
			continue
		}
		item.size += 1
		if messageCacheImportSenderOf(&item, entry.ref.senderUserID) == nil {
			append(&item.senders, MessageCacheImportSender{userID = entry.ref.senderUserID})
		}
	}
	if item.size == 0 {
		delete(item.senders)
		return
	}
	item.path = strings.clone(path)
	append(&task.conversations, item)
}

@(private = "file")
messageCacheImportSenderOf :: proc(
	item: ^MessageCacheImportConversation,
	userID: int,
) -> ^MessageCacheImportSender {
	for &sender in item.senders {
		if sender.userID == userID {
			return &sender
		}
	}
	return nil
}

// Hands the conversations to the UI thread and waits for its answer. False when cancelled.
@(private = "file")
MessageCacheImport_ask :: proc(task: ^MessageCacheImport) -> bool {
	sync.guard(&task.mutex)
	task.step = .Asking
	task.askedAt = time.tick_now()
	for task.step == .Asking {
		if keyBackupIsCancelled(task.progress) {
			task.step = .Working
			return false
		}
		// Again and again: nothing else tells the UI thread that the time is up.
		if task.wake != nil {
			task.wake(task.wakeData)
		}
		sync.cond_wait_with_timeout(&task.cond, &task.mutex, MESSAGE_CACHE_IMPORT_WAIT)
	}
	return true
}

// Whether the messages of item may go on coming in; the caller holds filesMutex.
@(private = "file")
messageCacheImportIsOpen :: proc(item: ^MessageCacheImportConversation) -> bool {
	conversation := item.conversation
	if conversation.deletions != item.deletions {
		item.problem = .Deleted
	} else if conversation.state != .Ready || conversation.readOnly {
		item.problem = .Unusable
	}
	return item.problem == .None
}

// Adds what one conversation lacks.
@(private = "file")
MessageCacheImport_add :: proc(
	task: ^MessageCacheImport,
	item: ^MessageCacheImportConversation,
) -> KeyBackupError {
	result := &task.result
	looked := 0
	defer {
		// What was not reached.
		left := item.size - looked
		if item.problem != .None {
			result.skipped[item.problem] += 1
			result.skippedSize += left
		}
		keyBackupProgressAdd(task.progress, i64(left))
	}
	if item.problem != .None {
		return .None
	}
	staged: MessageCacheConversation
	defer MessageCacheConversation_reset(&staged)
	if !messageCacheImportOpen(task, item.path, &staged) {
		return .ReadFailed
	}
	lacking: [dynamic]MessageCacheEntry
	defer delete(lacking)
	{
		sync.guard(&task.worker.filesMutex)
		if !messageCacheImportIsOpen(item) {
			return .None
		}
		for entry in staged.index.entries {
			if entry.hasRecord && MessageCacheImport_isLacking(task, item, entry) {
				append(&lacking, entry)
			}
		}
	}
	looked = item.size - len(lacking)
	keyBackupProgressAdd(task.progress, i64(looked))

	batch: MessageCacheImportBatch
	defer {
		if batch.isWritten {
			MessageCacheWorker_imported(task.worker, item.conversation)
		}
		MessageCacheImportBatch_clear(&batch)
		delete(batch.entries)
		delete(batch.found)
	}
	for entry, index in lacking {
		if keyBackupIsCancelled(task.progress) {
			return .Cancelled
		}
		look, found := MessageCacheConversation_lookup(
			&staged,
			entry.ref,
			entry.messageID,
			entry.isEdit,
		)
		if look == .Found && messageCacheImportCheck(item, &found.message) {
			append(&batch.entries, entry)
			append(&batch.found, found)
			batch.bytes += len(found.data)
		} else {
			MessageCacheFound_deinit(&found)
			result.refused += 1
			looked += 1
			keyBackupProgressAdd(task.progress, 1)
		}
		if batch.bytes < MESSAGE_CACHE_IMPORT_BATCH_BYTES && index < len(lacking) - 1 {
			continue
		}
		count := len(batch.found)
		if !(MessageCacheImport_write(task, item, &batch) or_return) {
			return .None
		}
		looked += count
		keyBackupProgressAdd(task.progress, i64(count))
	}
	return .None
}

// Whether item's own file lacks entry, counting why when it does not. The caller holds
// filesMutex.
@(private = "file")
MessageCacheImport_isLacking :: proc(
	task: ^MessageCacheImport,
	item: ^MessageCacheImportConversation,
	entry: MessageCacheEntry,
) -> bool {
	sync.guard(&item.conversation.mutex)
	switch MessageCacheConversation_mayAdd(item.conversation, entry) {
	case .Lacking:
		return true
	case .Present:
		task.result.present += 1
	case .Removed:
		task.result.removed += 1
	}
	return false
}

// Checked messages that go into the file together.
@(private = "file")
MessageCacheImportBatch :: struct {
	entries:   [dynamic]MessageCacheEntry, // The backup's
	found:     [dynamic]MessageCacheFound,
	bytes:     int,
	isWritten: bool, // One was
}

@(private = "file")
MessageCacheImportBatch_clear :: proc(batch: ^MessageCacheImportBatch) {
	for &found in batch.found {
		MessageCacheFound_deinit(&found)
	}
	clear(&batch.entries)
	clear(&batch.found)
	batch.bytes = 0
}

// Appends batch to item's file, and empties it. False when the file takes no more, and then
// item.problem says why. What came or was deleted since the last look is left out.
@(private = "file")
MessageCacheImport_write :: proc(
	task: ^MessageCacheImport,
	item: ^MessageCacheImportConversation,
	batch: ^MessageCacheImportBatch,
) -> (
	ok: bool,
	err: KeyBackupError,
) {
	defer MessageCacheImportBatch_clear(batch)
	if len(batch.found) == 0 {
		return true, .None
	}
	messages := make([dynamic]MessageCacheMessage, 0, len(batch.found))
	defer {
		crypto.zero_explicit(raw_data(messages), len(messages) * size_of(MessageCacheMessage))
		delete(messages)
	}
	conversation := item.conversation
	if task.beforeWrite != nil {
		task.beforeWrite(task)
	}
	sync.guard(&task.worker.filesMutex)
	if !messageCacheImportIsOpen(item) {
		return false, .None
	}
	for found, index in batch.found {
		if MessageCacheImport_isLacking(task, item, batch.entries[index]) {
			append(&messages, found.message)
		}
	}
	keyBackupStagingError(
		MessageCacheWorker_add(task.worker, conversation, messages[:]),
	) or_return
	sync.guard(&conversation.mutex)
	for message in messages {
		ref := MessageCacheMessageRef{message.senderUserID, message.clientMessageID}
		entry := MessageCacheIndex_find(&conversation.index, ref)
		switch {
		case entry == nil || !entry.hasRecord:
			// It says that it has another message's place in its sender's chain.
			task.result.refused += 1
		case message.isEdit:
			task.result.edits += 1
			batch.isWritten = true
		case:
			task.result.messages += 1
			batch.isWritten = true
		}
	}
	return true, .None
}

// Whether message is what its sender wrote, as far as this computer can tell: the rules by which
// a row from the server is shown, and nothing of what the backup says of itself.
@(private = "file")
messageCacheImportCheck :: proc(
	item: ^MessageCacheImportConversation,
	message: ^MessageCacheMessage,
) -> bool {
	if !messageCacheImportKeyIs(item, message.senderUserID, message.identityKey) {
		return false
	}
	if item.key.kind == .Direct {
		recipientID := item.key.id
		if message.senderUserID == recipientID {
			recipientID = item.accountUserID
		} else if message.senderUserID != item.accountUserID {
			return false
		}
		if !messageCacheImportKeyIs(item, recipientID, message.recipientIdentityKey) {
			return false
		}
	}
	signer: common.MessageSigner
	if messageCacheEvidenceIsByDevice(message.evidenceKind) {
		signer = common.makeMessageSigner(common.deviceTag(message.deviceKey), message.lists)
	}
	sender := messageCacheImportSenderOf(item, message.senderUserID)
	signedBy := messageSignedBy(sender.account, signer)
	if signedBy.verdict != .Check ||
	   signedBy.device.state == .Waiting ||
	   signedBy.key != MessageCacheMessage_signer(message^) {
		return false
	}
	// Whether the message is marked is this computer's to say, and not the backup's.
	messageDeviceSettleAt(
		&signedBy.device,
		message.timeUS > 0 ? message.timeUS : -1,
		isLive = false,
	)
	message.isMarked = signedBy.device.state == .Removed
	// It verifies the signature, by the key that was just compared, first.
	content, header, err := messageCacheOpenEvidence(item.key, item.accountUserID, message)
	defer messageCachePlaintextFree(&content)
	if err != .None || content.hasReplaces != message.isEdit {
		return false
	}
	if message.isEdit &&
	   (content.replaces != message.originalClientMessageID ||
			   message.clientMessageID == message.originalClientMessageID) {
		return false
	}
	if item.key.kind == .Direct {
		return true
	}
	return(
		header.epoch <= item.epoch &&
		roomLogMembershipsInclude(item.memberships[:], message.senderUserID, header.epoch) &&
		common.roomLogSpansInclude(
			sender.spans,
			sender.account.accountKey,
			signedBy.deviceKey,
			header.epoch,
		) \
	)
}

@(private = "file")
messageCacheImportKeyIs :: proc(
	item: ^MessageCacheImportConversation,
	userID: int,
	key: common.IdentityPublicKeyBytes,
) -> bool {
	sender := messageCacheImportSenderOf(item, userID)
	if sender == nil {
		return false
	}
	return sender.isKnown && sender.account.accountKey == key
}

// ── The UI thread's side ─────────────────────────────────────────

// Answers a job that asks what this computer knows of its conversations, as soon as that is
// known, or the time is up. Called often (State_pollKeyBackup); asks the servers for what is
// missing.
State_messageCacheImportAnswer :: proc(state: ^State, task: ^MessageCacheImport) {
	sync.guard(&task.mutex)
	if task.step != .Asking {
		return
	}
	patience := task.patience > 0 ? task.patience : MESSAGE_CACHE_IMPORT_PATIENCE
	isLate := time.tick_since(task.askedAt) >= patience
	isDone := true
	missing := make([dynamic]MessageCacheImportMissing, context.temp_allocator)
	for &item in task.conversations {
		if !item.isSettled {
			State_messageCacheImportSettle(state, task, &item, isLate, &missing)
		}
		isDone &&= item.isSettled
	}
	if isDone {
		task.step = .Answered
		sync.cond_broadcast(&task.cond)
		return
	}
	for server in state.config.servers {
		userIDs := make([dynamic]int, context.temp_allocator)
		for sender in missing {
			if sender.serverID == server.id {
				append(&userIDs, sender.userID)
			}
		}
		if len(userIDs) > 0 {
			State_e2eeRequestUserKeys(state, server.id, userIDs[:])
		}
	}
}

// The server with this identity key: one this account is signed in to, if there is one.
@(private = "file")
State_messageCacheImportServer :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
) -> (
	serverID: int,
	isKnown: bool,
) {
	for server in state.config.servers {
		key, ok := common.identityPublicKeyFromHex(server.pinned_server_public_key)
		if !ok || key != serverKey {
			continue
		}
		if State_selfUserID(state, server.id) > 0 {
			return server.id, true
		}
		if !isKnown {
			serverID, isKnown = server.id, true
		}
	}
	return
}

// Fills in what the job needs of item, or why it is left out. Leaves it unsettled while something
// may still come from the server. Appends to missing whose bundles that takes: nobody before the
// senders are looked up, which is after the room's list and log are here. A pinned account's
// bundle is not fetched for this (#259), and one the server does not have is not asked for again.
@(private = "file")
State_messageCacheImportSettle :: proc(
	state: ^State,
	task: ^MessageCacheImport,
	item: ^MessageCacheImportConversation,
	isLate: bool,
	missing: ^[dynamic]MessageCacheImportMissing,
) {
	leaveOut :: proc(
		item: ^MessageCacheImportConversation,
		problem: MessageCacheImportProblem,
		isFinal := true,
	) {
		if isFinal {
			item.isSettled = true
			item.problem = problem
		}
	}

	isKnown: bool
	item.serverID, isKnown = State_messageCacheImportServer(state, item.key.serverKey)
	if !isKnown {
		leaveOut(item, .NoServer)
		return
	}
	selfUserID := State_selfUserID(state, item.serverID)
	if selfUserID <= 0 {
		leaveOut(item, .NotConnected, isLate)
		return
	}
	if selfUserID != item.accountUserID {
		leaveOut(item, .OtherAccount)
		return
	}
	roomID := 0
	if item.key.kind == .Room {
		roomID = item.key.id
		summary := State_roomSummary(state, item.serverID, roomID)
		if summary == nil || !summary.encrypted {
			if State_messageCacheHasRoomList(state, item.serverID) {
				leaveOut(item, .NotInRoom)
			} else {
				leaveOut(item, .NotConnected, isLate)
			}
			return
		}
		room := State_findRoomLog(state, item.serverID, roomID)
		if room != nil && room.status == .Failed {
			leaveOut(item, .BadRoomLog)
			return
		}
		if room == nil || room.status != .Verified || room.state.version < summary.logVersion {
			_ = State_requestRoomLog(state, item.serverID, roomID)
			leaveOut(item, .NotConnected, isLate)
			return
		}
	}

	isMissing := false
	for sender in item.senders {
		if State_senderDevices(state, item.serverID, roomID, sender.userID) == nil &&
		   State_directKeyMayArrive(state, item.serverID, sender.userID) {
			append(missing, MessageCacheImportMissing{item.serverID, sender.userID})
			isMissing = true
		}
	}
	if isMissing && !isLate {
		return
	}
	item.conversation = State_messageCacheConversation(
		state,
		item.serverID,
		item.key.kind,
		item.key.id,
	)
	// Another one: the state was made anew, with a worker of its own.
	if item.conversation == nil || state.messageCache.worker != task.worker {
		leaveOut(item, .Unusable)
		return
	}
	item.isSettled = true
	State_rememberServerName(state, item.serverID, item.key.kind, item.key.id)
	for &sender in item.senders {
		State_rememberServerName(state, item.serverID, .Direct, sender.userID)
		known := State_senderDevices(state, item.serverID, roomID, sender.userID).? or_continue
		sender.account = common.KnownDeviceLists_clone(known)
		sender.isKnown = true
	}
	if roomID > 0 {
		room := State_findRoomLog(state, item.serverID, roomID)
		append(&item.memberships, ..room.memberships[:])
		item.epoch = room.state.version
		for &sender in item.senders {
			sender.spans = slice.clone(room.state.spans[sender.userID][:])
		}
	}
	sync.guard(&item.conversation.mutex)
	item.deletions = item.conversation.deletions
}

// What was done, for the user (temp-allocated).
messageCacheImportText :: proc(result: MessageCacheImportResult) -> string {
	builder := strings.builder_make(context.temp_allocator)
	switch {
	case result.messages + result.edits == 0:
		strings.write_string(&builder, "No messages were added.")
	case result.messages == 0:
		strings.write_string(&builder, "Newer versions of messages were added, no new messages.")
	case:
		fmt.sbprintf(
			&builder,
			"%d %s added.",
			result.messages,
			result.messages == 1 ? "message was" : "messages were",
		)
	}
	if result.present > 0 && result.messages + result.edits == 0 && result.refused == 0 {
		strings.write_string(&builder, " This computer has them already.")
	}
	if result.removed > 0 {
		strings.write_string(&builder, " Messages that were deleted here stay deleted.")
	}
	if result.refused > 0 {
		fmt.sbprintf(
			&builder,
			" %d could not be checked against the contacts this computer knows, and were left out.",
			result.refused,
		)
	}
	for count, problem in result.skipped {
		if count > 0 {
			strings.write_string(&builder, " ")
			fmt.sbprintf(
				&builder,
				MESSAGE_CACHE_IMPORT_PROBLEM_TEXTS[problem],
				count,
				count == 1 ? "conversation was" : "conversations were",
			)
		}
	}
	if result.isDamaged {
		strings.write_string(&builder, " A part of the backup is damaged; the rest was read.")
	}
	return strings.to_string(builder)
}

@(private = "file", rodata)
MESSAGE_CACHE_IMPORT_PROBLEM_TEXTS := [MessageCacheImportProblem]string {
	.None         = "%d %s left out.",
	.NoServer     = "%d %s left out: their server is not in your list.",
	.NotConnected = "%d %s left out: their server did not answer. Try again once it is " +
	"connected.",
	.OtherAccount = "%d %s left out: they belong to another account on that server.",
	.NotInRoom    = "%d %s left out: you are not in the room any more.",
	.BadRoomLog   = "%d %s left out: the room's member list was changed on the server.",
	.Unusable     = "%d %s left out: this computer's own file cannot be used now.",
	.Deleted      = "%d %s left out: the messages were deleted here meanwhile.",
}
