package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// The message cache as the client uses it (#85, docs/plan/2026-12-24-forward-secrecy.md 4.5 to
// 4.7, 5). Encrypted rooms and direct messages only: a verified and opened message is put into
// its conversation's file with its evidence and its message key, and is shown from there the next
// time. The server's page stays the list of what is shown, in its order.
//
// - A row is looked up before it is verified: found, its content comes from the cache and the
//   sealed bytes on the page are not looked at (State_roomOpenEntry, State_openDirectEntry,
//   State_messageEditVerdict).
// - A conversation's file is read on the worker's thread when the first of its rows or a request
//   for its history needs it. Rows never wait for that: they are opened from the page as if there
//   were no cache, and are compared with it when it is there (State_messageCacheLoaded). Only
//   what does not open without the cache waits.
// - Whether something may be removed is decided on the worker's thread
//   (message_cache_file.odin): the author's signature erases, the server's word only hides.
//
// A state without messageCacheDir (every state a test builds) caches nothing.

// How often the key stores are looked at for files whose time is up.
MESSAGE_CACHE_CHECK_INTERVAL :: time.Hour

// A history page that was asked for. The server answers in order, and its answer does not say
// what was asked.
MessageCacheHistoryRequest :: struct {
	serverID:        int,
	kind:            MessageCacheConversationKind,
	id:              int,
	beforeMessageID: int, // 0 for the newest page
	serial:          u64, // MessageCacheConversation.serial at that moment
}

// What opening a message or an edit yielded, for the cache.
MessageCacheOpened :: struct {
	isSet:                bool,
	messageKey:           common.MessageKey,
	identityKey:          common.IdentityPublicKeyBytes, // The account's
	recipientIdentityKey: common.IdentityPublicKeyBytes, // Direct messages
	signedBy:             common.VerifyingKey, // Whose signature it had
}

MessageCacheOpened_wipe :: proc(opened: ^MessageCacheOpened) {
	crypto.zero_explicit(&opened.messageKey, size_of(opened.messageKey))
	opened^ = {}
}

// Something the harness prints (recordNotes).
MessageCacheNote :: struct {
	kind:   MessageCacheEventKind, // Loaded, WriteFailed or Stats
	key:    MessageCacheKey,
	damage: MessageCacheDamage,
	stats:  MessageCacheStats,
	reason: string, // Not owned
}

ClientMessageCache :: struct {
	worker:          ^MessageCacheWorker,
	// The worker frees them.
	conversations:   map[MessageCacheKey]^MessageCacheConversation,
	historyRequests: [dynamic]MessageCacheHistoryRequest,
	// Rooms this user asked to leave: their files go at once, not after a week.
	leaving:         [dynamic]MessageCacheLeaving,
	// Servers whose cache directory was compared with the room list in this session.
	listedServers:   [dynamic]int,
	lastCheck:       time.Tick,
	// Settings → Storage (view_storage.odin).
	usage:           []MessageCacheUsage,
	usageLoaded:     bool,
	recordNotes:     bool,
	notes:           [dynamic]MessageCacheNote,
	// Tests run the worker themselves (message_cache_state_test.odin, cacheTestPump).
	unthreaded:      bool,
}

MessageCacheLeaving :: struct {
	serverID: int,
	roomID:   int,
}

// The cache's worker, started when it is first needed; nil without a cache.
State_messageCacheWorker :: proc(state: ^State) -> ^MessageCacheWorker {
	cache := &state.messageCache
	if cache.worker == nil && len(state.messageCacheDir) > 0 {
		cache.worker = MessageCacheWorker_start(
			state.messageCacheDir,
			state.networkWake,
			state.networkWakeData,
			!cache.unthreaded,
		)
		cache.lastCheck = time.tick_now()
	}
	return cache.worker
}

// Starts the worker when there is a cache. What it deletes when it starts has a time limit
// (messageCacheExpireCopies), also when no conversation is opened and no server ever answers: the
// client calls this when it starts.
State_messageCacheStart :: proc(state: ^State) {
	if len(state.messageCacheDir) > 0 && os.exists(state.messageCacheDir) {
		_ = State_messageCacheWorker(state)
	}
}

// Writes everything down and stops the worker, before the key stores and the profile go.
State_messageCacheStop :: proc(state: ^State) {
	State_messageSyncsDeinit(state)
	cache := &state.messageCache
	if cache.worker != nil {
		State_keyBackupLeaveWorker(state)
		MessageCacheWorker_finish(cache.worker)
		State_pollMessageCache(state)
		// What the last reports changed in the key stores.
		State_waitForKeyStores(state)
		MessageCacheWorker_free(cache.worker)
		cache.worker = nil
	}
	delete(cache.conversations)
	cache.conversations = nil
	clear(&cache.historyRequests)
	clear(&cache.leaving)
	clear(&cache.listedServers)
}

State_messageCacheDeinit :: proc(state: ^State) {
	State_messageCacheStop(state)
	cache := &state.messageCache
	delete(cache.historyRequests)
	delete(cache.leaving)
	delete(cache.listedServers)
	messageCacheUsageFree(cache)
	delete(cache.notes)
	cache^ = {}
	delete(state.messageCacheDir)
	state.messageCacheDir = ""
}

@(private = "file")
messageCacheUsageFree :: proc(cache: ^ClientMessageCache) {
	for usage in cache.usage {
		delete(usage.fingerprint)
	}
	delete(cache.usage)
	cache.usage = nil
	cache.usageLoaded = false
}

// Waits until the key stores the worker was given are on the disk, for whoever reads them there.
// Those that could not be written are in State.unsavedKeyStores then.
State_waitForKeyStores :: proc(state: ^State) {
	State_e2eeSaveDueStores(state)
	if state.messageCache.worker != nil {
		MessageCacheWorker_waitForKeyStores(state.messageCache.worker)
		State_takeFailedKeyStores(state)
	}
}

// ── Conversations ────────────────────────────────────────────────

// The cache of a room or of the direct conversation with a peer, and asks the worker to read its
// file when nobody did yet. nil when nothing is cached: no cache directory, or the server's key or
// this account's ID is not known.
State_messageCacheConversation :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
	load := true,
) -> ^MessageCacheConversation {
	if len(state.messageCacheDir) == 0 || id <= 0 {
		return nil
	}
	selfUserID := State_selfUserID(state, serverID)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if !storeOK || selfUserID <= 0 {
		return nil
	}
	key := MessageCacheKey{e2ee.store.serverPublicKey, kind, id}
	conversation := state.messageCache.conversations[key]
	if conversation == nil && load {
		conversation = State_messageCacheRead(state, serverID, key, selfUserID)
	}
	if conversation != nil && conversation.accountUserID != selfUserID {
		return nil // The server started over and gave this identity another account
	}
	return conversation
}

// Asks the worker to read the file of key, which nobody did yet, with the messages of
// accountUserID.
State_messageCacheRead :: proc(
	state: ^State,
	serverID: int,
	key: MessageCacheKey,
	accountUserID: int,
) -> ^MessageCacheConversation {
	server, _ := State_serverConfig(state, serverID)
	worker := State_messageCacheWorker(state)
	path := MessageCacheWorker_path(worker, server.pinned_server_fingerprint, key.kind, key.id)
	conversation := new(MessageCacheConversation)
	conversation^ = {
		key           = key,
		accountUserID = accountUserID,
		path          = path,
		hadFile       = os.exists(path),
	}
	if e2ee, ok := State_e2eeEnsureStore(state, serverID); ok {
		if file, known := KeyStore_cacheFile(&e2ee.store, key.kind, key.id); known {
			conversation.expected = {true, file.fileID, file.lastSequence}
		}
	}
	state.messageCache.conversations[key] = conversation
	MessageCacheWorker_load(worker, conversation)
	return conversation
}

// Closes the conversation's file until it is wanted again. False when it is in use: a history page
// that was asked for is compared with what the file had then.
State_messageCacheClose :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) -> bool {
	conversation := State_messageCacheConversation(state, serverID, kind, id, false)
	worker := state.messageCache.worker
	if conversation == nil || worker == nil || !MessageCacheWorker_canWrite(worker) {
		return false
	}
	for request in state.messageCache.historyRequests {
		if request.serverID == serverID && request.kind == kind && request.id == id {
			return false
		}
	}
	delete_key(&state.messageCache.conversations, conversation.key)
	MessageCacheWorker_release(worker, conversation)
	return true
}

// The direct conversation's, when it has ever been encrypted: others are not cached.
State_messageCacheDirect :: proc(
	state: ^State,
	serverID, peerUserID: int,
	isSealed: bool,
	load := true,
) -> ^MessageCacheConversation {
	if !isSealed && !State_directConversationEncrypted(state, serverID, peerUserID) {
		return nil
	}
	return State_messageCacheConversation(state, serverID, .Direct, peerUserID, load)
}

// Whether something that did not open may still be in the file, which is being read.
messageCacheMayKnow :: proc(conversation: ^MessageCacheConversation) -> bool {
	if conversation == nil || !conversation.hadFile {
		return false
	}
	sync.guard(&conversation.mutex)
	return conversation.state == .Loading
}

MessageCacheAnswer :: struct {
	result:  MessageCacheLookup,
	content: common.SealedDirectMessagePlaintext, // Found: the opened text; deinit it
	header:  common.RoomMessageHeader, // Found, rooms
	found:   MessageCacheFound, // Without its bytes and its message key
}

// Looks a row up and opens its evidence, with the openers that a message report's reader uses:
// the signature against the identity key the message was verified with when it was stored, the
// message's commitment to its key, then the body. A record that does not open is not there, and
// neither is one in a format this build does not know. Whether to go by that identity key is the
// caller's question.
State_messageCacheAsk :: proc(
	state: ^State,
	serverID: int,
	conversation: ^MessageCacheConversation,
	ref: MessageCacheMessageRef,
	messageID: int,
	isEdit: bool,
	position: Maybe(common.RoomMessageHeader),
) -> (
	answer: MessageCacheAnswer,
) {
	found: MessageCacheFound
	answer.result, found = MessageCacheConversation_lookup(
		conversation,
		ref,
		messageID,
		isEdit,
		position,
	)
	defer MessageCacheFound_deinit(&found)
	if answer.result == .Found {
		State_earlyMessageFound(
			state,
			serverID,
			ref.senderUserID,
			{conversation.key.kind, conversation.key.id, ref.clientMessageID, isEdit},
			&found,
		)
	}
	answer.found = found
	answer.found.data = nil
	answer.found.message.evidence = nil
	crypto.zero_explicit(&answer.found.message.messageKey, size_of(common.MessageKey))
	if answer.result != .Found {
		return
	}
	err: common.E2EEError
	answer.content, answer.header, err = messageCacheOpenEvidence(
		conversation.key,
		conversation.accountUserID,
		&found.message,
	)
	if err != .None || answer.content.hasReplaces != isEdit {
		fmt.println("[Warning] A cached message did not open:", err)
		messageCachePlaintextFree(&answer.content)
		answer.result = .Missing
	}
	return
}

// Opens what a record keeps of a message of the conversation key, as accountUserID has it. The
// caller frees content with messageCachePlaintextFree.
messageCacheOpenEvidence :: proc(
	key: MessageCacheKey,
	accountUserID: int,
	message: ^MessageCacheMessage,
) -> (
	content: common.SealedDirectMessagePlaintext,
	header: common.RoomMessageHeader,
	err: common.E2EEError,
) {
	if key.kind == .Room {
		content, err = common.openRoomMessageEvidence(
			message.evidence,
			{
				serverIdentityPublicKey = key.serverKey,
				roomID = key.id,
				senderUserID = message.senderUserID,
				clientMessageID = message.clientMessageID,
			},
			MessageCacheMessage_signer(message^),
			message.messageKey,
		)
		if err == .None {
			sealed, _ := common.decodeSealedRoomMessage(message.evidence)
			header = sealed.header
		}
		return
	}
	recipientID := key.id if message.senderUserID != key.id else accountUserID
	content, err = common.openDirectMessageEvidence(
		message.evidence,
		{
			serverIdentityPublicKey = key.serverKey,
			senderUserID = message.senderUserID,
			recipientUserID = recipientID,
			senderIdentityPublicKey = message.identityKey,
			recipientIdentityPublicKey = message.recipientIdentityKey,
			clientMessageID = message.clientMessageID,
		},
		message.messageKey,
		signer = MessageCacheMessage_signer(message^),
	)
	return
}

messageCachePlaintextFree :: proc(plaintext: ^common.SealedDirectMessagePlaintext) {
	wipeString(plaintext.content)
	common.SealedDirectMessagePlaintext_deinit(plaintext)
}

// What the first sight of a message said about its time stays (design 4.5).
messageCacheKeepTime :: proc(timestamp: ^string, firstUS: i64) {
	givenUS, ok := parseServerTimestampUS(timestamp^)
	if firstUS == 0 || !ok || givenUS == firstUS {
		return
	}
	first := formatServerTimestampUS(firstUS)
	fmt.printfln("[Info] The server dates a message %s that was %s first", timestamp^, first)
	delete(timestamp^)
	timestamp^ = first
}

// ── Rooms ────────────────────────────────────────────────────────

// Takes an encrypted room's row from the cache: its content, or that it is a copy of another
// message, or that its author deleted it. False when it has to be opened from the page.
State_messageCacheRoomEntry :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: ^RoomMessageEntry,
) -> bool {
	conversation := State_messageCacheConversation(state, serverID, .Room, roomID)
	if conversation == nil {
		return false
	}
	position: Maybe(common.RoomMessageHeader)
	if decoded, err := common.decodeSealedRoomMessage(entry.sealed); err == .None {
		position = decoded.header
	}
	ref := MessageCacheMessageRef{entry.senderId, entry.clientMessageId}
	answer := State_messageCacheAsk(state, serverID, conversation, ref, entry.id, false, position)
	defer messageCachePlaintextFree(&answer.content)
	entry.cacheSequence = answer.found.sequence
	#partial switch answer.result {
	case .Found:
		messageCacheKeepTime(&entry.timestamp, answer.found.message.timeUS)
		if answer.found.hidden {
			MessageCacheWorker_relist(state.messageCache.worker, conversation, ref)
		}
		device := messageDeviceCached(
			State_senderDevices(state, serverID, roomID, entry.senderId),
			answer.found.message,
		)
		if entry.security.protection == .Encrypted {
			// Opened from the page before the file was read: the same bytes. Whether the device was
			// removed when they were first seen is for the file to say.
			if !answer.found.isOfThisRun {
				entry.security.device = device
			}
			return true
		}
		wipeString(entry.content)
		delete(entry.content)
		entry.content = answer.content.content
		answer.content.content = ""
		MessageFiles_deinit(&entry.files)
		entry.files, entry.filesChanged = messageFilesFromSealed(
			entry.attachments[:],
			answer.content.attachments[:],
		)
		entry.security = {
			protection = .Encrypted,
			header     = answer.header,
			device     = device,
		}
		entry.signedWith = answer.found.message.identityKey
		return true
	case .OtherMessage:
		roomEntryHide(entry, {})
		entry.security = {
			protection = .Failed,
			failure    = .Replayed,
			header     = position.? or_else {},
		}
		return true
	case .DeletedByAuthor:
		entry.deleted = true
		entry.edit.authorDeleteSeen = true
		entry.security = {
			protection = .Encrypted,
		}
		return true
	}
	return false
}

// After an encrypted room's row was opened from the page: caches it, or lets it wait for the file
// when it did not open.
State_messageCacheRoomOpened :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: ^RoomMessageEntry,
	opened: MessageCacheOpened,
) {
	conversation := State_messageCacheConversation(state, serverID, .Room, roomID)
	if conversation == nil {
		return
	}
	#partial switch entry.security.protection {
	case .Encrypted:
		if !opened.isSet {
			return
		}
		timeUS, _ := parseServerTimestampUS(entry.timestamp)
		message := MessageCacheMessage {
			messageID       = entry.id,
			senderUserID    = entry.senderId,
			timeUS          = timeUS,
			clientMessageID = entry.clientMessageId,
			identityKey     = opened.identityKey,
			evidenceKind    = .RoomMessage,
			messageKey      = opened.messageKey,
			evidence        = entry.sealed,
		}
		MessageCacheMessage_setSigner(
			&message,
			opened.signedBy,
			entry.security.device.state == .Removed,
		)
		defer crypto.zero_explicit(&message.messageKey, size_of(message.messageKey))
		MessageCacheWorker_put(
			state.messageCache.worker,
			conversation,
			message,
			entry.cacheSequence,
		)
	case .Failed, .Hidden, .Pending:
		if messageCacheMayKnow(conversation) {
			entry.security.protection = .Pending
			entry.security.wait = .Cache
		}
	}
}

// ── Direct messages ──────────────────────────────────────────────

// The same for a direct message.
State_messageCacheDirectEntry :: proc(
	state: ^State,
	serverID: int,
	entry: ^DirectMessageEntry,
) -> bool {
	peerUserID := directMessagePeerUserID(entry.message, State_selfUserID(state, serverID))
	conversation := State_messageCacheDirect(state, serverID, peerUserID, len(entry.envelope) > 0)
	if conversation == nil {
		return false
	}
	ref := MessageCacheMessageRef{entry.senderId, entry.clientMessageId}
	answer := State_messageCacheAsk(state, serverID, conversation, ref, entry.id, false, nil)
	defer messageCachePlaintextFree(&answer.content)
	entry.cacheSequence = answer.found.sequence
	#partial switch answer.result {
	case .Found:
		messageCacheKeepTime(&entry.timestamp, answer.found.message.timeUS)
		if answer.found.hidden {
			MessageCacheWorker_relist(state.messageCache.worker, conversation, ref)
		}
		device := messageDeviceCached(
			State_accountDevices(state, serverID, entry.senderId),
			answer.found.message,
		)
		if entry.security.protection == .Encrypted {
			if !answer.found.isOfThisRun {
				entry.security.device = device
			}
			return true
		}
		wipeString(entry.content)
		delete(entry.content)
		entry.content = answer.content.content
		answer.content.content = ""
		MessageFiles_deinit(&entry.files)
		entry.files, entry.filesChanged = messageFilesFromSealed(
			entry.attachments[:],
			answer.content.attachments[:],
		)
		entry.security = {
			protection = .Encrypted,
			device     = device,
		}
		entry.signedWith = answer.found.message.identityKey
		return true
	case .OtherMessage:
		wipeString(entry.content)
		delete(entry.content)
		entry.content = ""
		entry.security = {
			protection = .Failed,
			failure    = .Replayed,
		}
		return true
	case .DeletedByAuthor:
		entry.deleted = true
		entry.edit.authorDeleteSeen = true
		entry.security = {
			protection = .Signed,
		}
		return true
	}
	return false
}

State_messageCacheDirectOpened :: proc(
	state: ^State,
	serverID: int,
	entry: ^DirectMessageEntry,
	opened: MessageCacheOpened,
) {
	peerUserID := directMessagePeerUserID(entry.message, State_selfUserID(state, serverID))
	conversation := State_messageCacheDirect(state, serverID, peerUserID, len(entry.envelope) > 0)
	if conversation == nil {
		return
	}
	#partial switch entry.security.protection {
	case .Encrypted:
		kind, evidence := messageCacheDirectEvidence(entry.envelope)
		if !opened.isSet || evidence == nil {
			return
		}
		timeUS, _ := parseServerTimestampUS(entry.timestamp)
		message := MessageCacheMessage {
			messageID            = entry.id,
			senderUserID         = entry.senderId,
			timeUS               = timeUS,
			clientMessageID      = entry.clientMessageId,
			identityKey          = opened.identityKey,
			recipientIdentityKey = opened.recipientIdentityKey,
			evidenceKind         = kind,
			messageKey           = opened.messageKey,
			evidence             = evidence,
		}
		MessageCacheMessage_setSigner(
			&message,
			opened.signedBy,
			entry.security.device.state == .Removed,
		)
		defer crypto.zero_explicit(&message.messageKey, size_of(message.messageKey))
		MessageCacheWorker_put(
			state.messageCache.worker,
			conversation,
			message,
			entry.cacheSequence,
		)
	case .Failed, .Hidden:
		if messageCacheMayKnow(conversation) {
			entry.security = {
				protection = .Pending,
				waitsCache = true,
			}
		}
	}
}

// What of a direct message's envelope is kept: a version 1 one whole, of later ones the core. The
// envelope was opened, so it has a version byte.
@(private = "file")
messageCacheDirectEvidence :: proc(
	envelope: []u8,
) -> (
	kind: MessageCacheEvidenceKind,
	evidence: []u8,
) {
	ok: bool
	evidence, ok = common.directMessageEvidence(envelope)
	if !ok {
		return {}, nil
	}
	return evidence[0] == common.SEALED_ENVELOPE_VERSION ? .DirectV1 : .DirectCore, evidence
}

// The newest message of a conversation, for the list. Its file is only read when the envelope did
// not open (needed), so that a sign-in reads none.
State_messageCacheDirectPreview :: proc(
	state: ^State,
	serverID: int,
	entry: ^DirectConversationEntry,
	needed: bool,
) -> bool {
	conversation := State_messageCacheDirect(
		state,
		serverID,
		entry.peerUserId,
		len(entry.lastEnvelope) > 0,
		needed,
	)
	if conversation == nil || entry.lastDeleted {
		return false
	}
	ref := MessageCacheMessageRef{entry.lastSenderId, entry.lastClientMessageId}
	answer := State_messageCacheAsk(
		state,
		serverID,
		conversation,
		ref,
		entry.lastMessageID,
		false,
		nil,
	)
	defer messageCachePlaintextFree(&answer.content)
	#partial switch answer.result {
	case .Found:
		files, changed := messageFilesFromSealed(
			entry.lastAttachments[:],
			answer.content.attachments[:],
		)
		defer MessageFiles_deinit(&files)
		DirectConversationEntry_setFiles(entry, files[:], changed)
		wipeString(entry.lastContent)
		delete(entry.lastContent)
		entry.lastContent = answer.content.content
		answer.content.content = ""
		entry.security = {
			protection = .Encrypted,
			device     = messageDeviceCached(
				State_accountDevices(state, serverID, entry.lastSenderId),
				answer.found.message,
			),
		}
		return true
	case .OtherMessage:
		wipeString(entry.lastContent)
		delete(entry.lastContent)
		entry.lastContent = ""
		entry.security = {
			protection = .Failed,
			failure    = .Replayed,
		}
		return true
	case .DeletedByAuthor:
		entry.lastDeleted = true
		entry.security = {
			protection = .Signed,
		}
		return true
	case .Loading:
		if needed && messageCacheMayKnow(conversation) {
			entry.security = {
				protection = .Pending,
				waitsCache = true,
			}
			return true
		}
	}
	return false
}

// ── Reports ──────────────────────────────────────────────────────

// The key and the signed bytes of a message for a report of it. version.sealed is borrowed, and
// keeps pointing into the same bytes. False when the file does not have exactly this message.
State_messageCacheDisclose :: proc(
	state: ^State,
	source: MessageReportSource,
	version: ^MessageReportVersion,
	messageID: int,
	isEdit: bool,
) -> bool {
	kind := source.kind == .Room ? MessageCacheConversationKind.Room : .Direct
	conversation := State_messageCacheConversation(
		state,
		source.serverID,
		kind,
		source.conversationID,
		false,
	)
	if conversation == nil {
		return false
	}
	ref := MessageCacheMessageRef{source.senderID, version.clientMessageID}
	result, found := MessageCacheConversation_lookup(conversation, ref, messageID, isEdit)
	defer MessageCacheFound_deinit(&found)
	if result != .Found {
		return false
	}
	evidence := version.sealed
	if kind == .Direct {
		ok: bool
		if evidence, ok = common.directMessageEvidence(version.sealed); !ok {
			return false
		}
	}
	if !slice.equal(evidence, found.message.evidence) {
		return false
	}
	version.sealed = evidence
	version.messageKey = found.message.messageKey
	return true
}

// ── Edits ────────────────────────────────────────────────────────

@(private = "file")
messageCacheEditConversation :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	load := true,
) -> ^MessageCacheConversation {
	if check.kind == .Room {
		return State_messageCacheConversation(state, serverID, .Room, check.conversationID, load)
	}
	peerUserID := messageChangePeerUserID(state, serverID, check)
	return State_messageCacheDirect(state, serverID, peerUserID, true, load)
}

// The verdict on a sealed message's edit from the cache; false when it is not there.
State_messageCacheEdit :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	load := true,
) -> (
	verdict: MessageEditVerdict,
	ok: bool,
) {
	conversation := messageCacheEditConversation(state, serverID, check, load)
	if conversation == nil {
		return {}, false
	}
	position: Maybe(common.RoomMessageHeader)
	if check.kind == .Room {
		if decoded, err := common.decodeSealedRoomMessage(edit.sealed); err == .None {
			position = decoded.header
		}
	}
	ref := MessageCacheMessageRef{check.senderUserID, edit.clientMessageId}
	answer := State_messageCacheAsk(state, serverID, conversation, ref, edit.id, true, position)
	defer messageCachePlaintextFree(&answer.content)
	#partial switch answer.result {
	case .Found:
		verdict = messageEditCheckOpened(check, edit, &answer.content)
		verdict.header = answer.header
		verdict.device = messageDeviceCached(check.sender, answer.found.message)
		verdict.firstTimeUS = answer.found.message.timeUS
		return verdict, true
	case .OtherMessage, .DeletedByAuthor:
		return {status = .Failed, failure = .Replayed}, true
	}
	return {}, false
}

// What the file remembers of the device that signed an edit, when it has the edit from an earlier
// run; device stays as it is otherwise.
State_messageCacheEditDevice :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	editID: int,
	clientMessageID: common.ClientMessageID,
	device: ^MessageDeviceView,
) {
	conversation := messageCacheEditConversation(state, serverID, check, load = false)
	if conversation == nil {
		return
	}
	ref := MessageCacheMessageRef{check.senderUserID, clientMessageID}
	answer := State_messageCacheAsk(state, serverID, conversation, ref, editID, true, nil)
	defer messageCachePlaintextFree(&answer.content)
	if answer.result == .Found && !answer.found.isOfThisRun {
		device^ = messageDeviceCached(check.sender, answer.found.message)
	}
}

// After an edit was opened from the page: caches a verified one. One that did not open waits for
// the file, when that may have it.
State_messageCacheEditOpened :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	opened: MessageCacheOpened,
	verdict: ^MessageEditVerdict,
) {
	conversation := messageCacheEditConversation(state, serverID, check)
	if conversation == nil {
		return
	}
	#partial switch verdict.status {
	case .Verified:
		if !opened.isSet {
			return
		}
		kind, evidence := MessageCacheEvidenceKind.RoomMessage, edit.sealed
		if check.kind == .Direct {
			kind, evidence = messageCacheDirectEvidence(edit.sealed)
		}
		if evidence == nil {
			return
		}
		timeUS, _ := parseServerTimestampUS(edit.timestamp)
		message := MessageCacheMessage {
			isEdit                  = true,
			messageID               = edit.id,
			senderUserID            = check.senderUserID,
			timeUS                  = timeUS,
			clientMessageID         = edit.clientMessageId,
			identityKey             = opened.identityKey,
			recipientIdentityKey    = opened.recipientIdentityKey,
			evidenceKind            = kind,
			messageKey              = opened.messageKey,
			originalMessageID       = check.messageID,
			originalClientMessageID = check.original,
			evidence                = evidence,
		}
		MessageCacheMessage_setSigner(
			&message,
			opened.signedBy,
			verdict.device.state == .Removed,
		)
		defer crypto.zero_explicit(&message.messageKey, size_of(message.messageKey))
		MessageCacheWorker_put(state.messageCache.worker, conversation, message)
	case .Failed:
		if messageCacheMayKnow(conversation) {
			MessageEditVerdict_wipe(verdict)
			verdict^ = {
				status = .Pending,
			}
		}
	}
}

// ── Deletes and history pages ────────────────────────────────────

// A message of the conversation is a tombstone now. clientMessageID may be zero when the message
// is not loaded; identity is the author's, as far as it is known.
State_messageCacheRemove :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
	remove: MessageCacheRemove,
) {
	conversation: ^MessageCacheConversation
	if kind == .Room {
		if !State_roomIsEncrypted(state, serverID, id) {
			return
		}
		conversation = State_messageCacheConversation(state, serverID, .Room, id)
	} else {
		conversation = State_messageCacheDirect(state, serverID, id, false)
	}
	if conversation != nil {
		MessageCacheWorker_remove(state.messageCache.worker, conversation, remove)
	}
}

// The same for a live notice about a message that is not loaded, so that only its message ID is
// known.
State_messageCacheRemoveUnloaded :: proc(
	state: ^State,
	event: ^ClientTransportRuntimeEvent,
	kind: MessageCacheConversationKind,
	id: int,
	deletion: common.MessageDeletion,
) {
	if len(state.messageCacheDir) == 0 {
		return
	}
	roomID := kind == .Room ? id : 0
	signedBy: MessageSignedBy
	if known, ok := State_senderDevices(state, event.serverID, roomID, event.senderID).?; ok {
		signedBy = messageSignedBy(known, deletion.signer)
		messageDeviceSettle(&signedBy.device, deletion.deletedAt, isLive = true)
		// Nobody looks at this notice again: the sync has the delete too, or the next page.
		ref := EarlyDeleteRef{kind, id, event.messageID}
		if State_deleteIsEarly(state, event.serverID, event.senderID, ref, signedBy) {
			signedBy = {}
		}
	}
	remove := MessageCacheRemove {
		senderUserID = event.senderID,
		messageID    = event.messageID,
		signature    = deletion.signature,
		signedBy     = messageDeleteKey(signedBy),
	}
	State_messageCacheRemove(state, event.serverID, kind, id, remove)
}

// Notes that a history page was asked for, and has the conversation's file read meanwhile.
State_messageCacheHistoryRequested :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id, beforeMessageID: int,
) {
	// A room is encrypted from the beginning or never, and nobody asks after a page of the others.
	if len(state.messageCacheDir) == 0 ||
	   (kind == .Room && !State_roomIsEncrypted(state, serverID, id)) {
		return
	}
	request := MessageCacheHistoryRequest {
		serverID        = serverID,
		kind            = kind,
		id              = id,
		beforeMessageID = beforeMessageID,
	}
	conversation: ^MessageCacheConversation
	if kind == .Direct {
		conversation = State_messageCacheDirect(state, serverID, id, false)
	} else {
		conversation = State_messageCacheConversation(state, serverID, .Room, id)
	}
	if conversation != nil {
		sync.guard(&conversation.mutex)
		request.serial = conversation.serial
	}
	append(&state.messageCache.historyRequests, request)
}

@(private = "file")
messageCacheTakeRequest :: proc(
	cache: ^ClientMessageCache,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) -> (
	request: MessageCacheHistoryRequest,
	ok: bool,
) {
	for candidate, index in cache.historyRequests {
		if candidate.serverID == serverID && candidate.kind == kind && candidate.id == id {
			ordered_remove(&cache.historyRequests, index)
			return candidate, true
		}
	}
	return {}, false
}

// Forgets the request for the page that just arrived, which is asked for again
// (message_sync_pages.odin).
State_messageCacheTakeRequest :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) -> (
	beforeMessageID: int,
	ok: bool,
) {
	request: MessageCacheHistoryRequest
	request, ok = messageCacheTakeRequest(&state.messageCache, serverID, kind, id)
	return request.beforeMessageID, ok
}

// Compares a history page, oldest row first, with the cache: what the page should list and does
// not is gone from the server (design 4.6). rows is borrowed.
State_messageCacheHistoryReceived :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
	rows: []MessageCachePageRow,
) {
	if len(state.messageCacheDir) == 0 {
		return
	}
	request, wasRequested := messageCacheTakeRequest(&state.messageCache, serverID, kind, id)
	conversation := State_messageCacheConversation(state, serverID, kind, id, false)
	if !wasRequested || conversation == nil || len(rows) == 0 {
		return
	}
	page := MessageCachePage {
		low    = max(int),
		high   = 0,
		serial = request.serial,
		rows   = rows,
	}
	for row in rows {
		page.low = min(page.low, row.messageID)
		page.high = max(page.high, row.messageID)
	}
	if request.beforeMessageID == 0 {
		page.high = max(int)
	} else if page.high >= request.beforeMessageID {
		return // Not an answer to that
	}
	MessageCacheWorker_page(state.messageCache.worker, conversation, page)
}

// The session ended: what the next one lists is compared with the files again.
State_messageCacheSessionEnded :: proc(state: ^State, serverID: int) {
	State_messageSyncSessionEnded(state, serverID)
	State_messageCacheForgetRequests(state, serverID)
	for listed, index in state.messageCache.listedServers {
		if listed == serverID {
			unordered_remove(&state.messageCache.listedServers, index)
			break
		}
	}
}

// The session ended, or the server refused something without saying what: no page can be matched
// with its request any more.
State_messageCacheForgetRequests :: proc(state: ^State, serverID: int) {
	requests := &state.messageCache.historyRequests
	for index := len(requests) - 1; index >= 0; index -= 1 {
		if requests[index].serverID == serverID {
			ordered_remove(requests, index)
		}
	}
	leaving := &state.messageCache.leaving
	for index := len(leaving) - 1; index >= 0; index -= 1 {
		if leaving[index].serverID == serverID {
			ordered_remove(leaving, index)
		}
	}
}

// ── Rooms that ended ─────────────────────────────────────────────

// This user asked to leave the room: when that happens, its messages go from this device.
State_messageCacheLeaving :: proc(state: ^State, serverID, roomID: int) {
	if len(state.messageCacheDir) > 0 {
		append(&state.messageCache.leaving, MessageCacheLeaving{serverID, roomID})
	}
}

// Whether leaving the room deletes messages from this device: what the confirmations say.
State_messageCacheGoesWithRoom :: proc(state: ^State, serverID, roomID: int) -> bool {
	return len(state.messageCacheDir) > 0 && State_roomIsEncrypted(state, serverID, roomID)
}

// This account is not in the room any more (the next room list says so too).
State_messageCacheRoomLeft :: proc(state: ^State, serverID, roomID: int) {
	for leaving, index in state.messageCache.leaving {
		if leaving == {serverID, roomID} {
			unordered_remove(&state.messageCache.leaving, index)
			State_messageCacheDelete(state, serverID, .Room, roomID)
			return
		}
	}
}

// Deletes the conversation's file.
State_messageCacheDelete :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) {
	conversation := State_messageCacheConversation(state, serverID, kind, id)
	if conversation != nil {
		MessageCacheWorker_deleteConversation(state.messageCache.worker, conversation)
	}
}

// The room list of serverID arrived: a room that is not in it has ended for this account, and its
// file goes MESSAGE_CACHE_HOLD_US later unless the room comes back.
State_messageCacheRoomsListed :: proc(state: ^State, serverID: int) {
	if len(state.messageCacheDir) == 0 {
		return
	}
	State_messageCacheStart(state)
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || State_selfUserID(state, serverID) <= 0 {
		return
	}
	changed := false
	if !messageCacheContains(state.messageCache.listedServers[:], serverID) {
		append(&state.messageCache.listedServers, serverID)
		// Files the key store does not know, from a run that ended before it was told.
		changed = State_messageCacheListFiles(state, serverID, &e2ee.store)
	}
	rooms := State_serverRoomCache(state, serverID)
	now := messageCacheNowSeconds(state)
	for &file in e2ee.store.cacheFiles {
		if file.kind != .Room {
			continue
		}
		isJoined := ServerRoomCache_roomIsJoined(rooms, file.id)
		if isJoined && file.endedAt != 0 {
			file.endedAt = 0
			changed = true
		} else if !isJoined && file.endedAt == 0 {
			file.endedAt = now
			changed = true
		}
	}
	if changed && e2ee.store.writable {
		State_e2eeSaveStore(state, e2ee)
	}
	State_messageCacheCheckServer(state, serverID)
}

// Whether the server sent its room list in this session.
State_messageCacheHasRoomList :: proc(state: ^State, serverID: int) -> bool {
	return messageCacheContains(state.messageCache.listedServers[:], serverID)
}

@(private = "file")
messageCacheContains :: proc(serverIDs: []int, serverID: int) -> bool {
	for candidate in serverIDs {
		if candidate == serverID {
			return true
		}
	}
	return false
}

@(private = "file")
State_messageCacheListFiles :: proc(
	state: ^State,
	serverID: int,
	store: ^KeyStore,
) -> (
	changed: bool,
) {
	server, _ := State_serverConfig(state, serverID)
	directory := messageCacheJoinPath(state.messageCacheDir, server.pinned_server_fingerprint)
	defer delete(directory)
	entries, readErr := os.read_all_directory_by_path(directory, context.allocator)
	if readErr != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	rooms := State_serverRoomCache(state, serverID)
	for entry in entries {
		kind, id, _, isOurs := messageCacheParseFileName(entry.name)
		if !isOurs || kind != .Room || ServerRoomCache_roomIsJoined(rooms, id) {
			continue
		}
		if _, known := KeyStore_cacheFile(store, .Room, id); !known {
			file := KeyStoreCacheFile {
				kind    = .Room,
				id      = id,
				endedAt = messageCacheNowSeconds(state),
			}
			KeyStore_setCacheFile(store, file)
			changed = true
		}
	}
	return
}

@(private = "file")
messageCacheNowSeconds :: proc(state: ^State) -> i64 {
	if worker := state.messageCache.worker; worker != nil {
		if nowUS, isSet := worker.clockUS.?; isSet {
			return nowUS / 1_000_000
		}
	}
	return e2eeNowUnix()
}

// Deletes the files of rooms that ended long enough ago, and has those read in which a hidden
// message is due (reading a file erases them).
@(private = "file")
State_messageCacheCheckServer :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	// Only once this session's room list is there: a room that ended may be back in it.
	if index < 0 ||
	   State_selfUserID(state, serverID) <= 0 ||
	   !messageCacheContains(state.messageCache.listedServers[:], serverID) {
		return
	}
	store := &state.e2ee[index].store
	now := messageCacheNowSeconds(state)
	due := make([dynamic]KeyStoreCacheFile, context.temp_allocator)
	changed := false
	for &file in store.cacheFiles {
		if file.endedAt != 0 && now < file.endedAt {
			// The clock was wrong then or is now: the time starts again.
			file.endedAt = now
			changed = true
		}
		isOver := file.endedAt != 0 && now - file.endedAt >= MESSAGE_CACHE_HOLD_US / 1_000_000
		if isOver || (file.eraseAt != 0 && now >= file.eraseAt) {
			append(&due, file)
			if !isOver {
				due[len(due) - 1].endedAt = 0
			}
		}
	}
	for file in due {
		if file.endedAt == 0 {
			_ = State_messageCacheConversation(state, serverID, file.kind, file.id)
			continue
		}
		State_messageCacheDelete(state, serverID, file.kind, file.id)
		KeyStore_setCacheFile(store, KeyStoreCacheFile{kind = file.kind, id = file.id})
		changed = true
	}
	if changed && store.writable {
		State_e2eeSaveStore(state, &state.e2ee[index])
	}
}

// Deletes everything cached from the server with fingerprint.
State_messageCacheDeleteServer :: proc(state: ^State, fingerprint: string) {
	worker := State_messageCacheWorker(state)
	if worker == nil {
		return
	}
	MessageCacheWorker_deleteServer(worker, fingerprint)
	for &server in state.config.servers {
		if server.pinned_server_fingerprint != fingerprint {
			continue
		}
		e2ee, ok := State_e2eeEnsureStore(state, server.id)
		// Also when no file was heard of yet: a page may be on its way.
		State_messageSyncDeleted(state, server.id)
		if ok && len(e2ee.store.cacheFiles) > 0 {
			clear(&e2ee.store.cacheFiles)
			KeyStore_dropNames(&e2ee.store)
			if e2ee.store.writable {
				State_e2eeSaveStore(state, e2ee)
			}
		}
	}
	MessageCacheWorker_requestUsage(worker)
}

// ── Events ───────────────────────────────────────────────────────

// Applies what the worker did. Returns whether something on screen may have changed.
State_pollMessageCache :: proc(state: ^State) -> (changed: bool) {
	cache := &state.messageCache
	if cache.worker == nil {
		return false
	}
	reported := make([dynamic]int, context.temp_allocator)
	for {
		event, hasEvent := MessageCacheWorker_pollEvent(cache.worker)
		if !hasEvent {
			break
		}
		defer MessageCacheEvent_deinit(&event)
		#partial switch event.kind {
		case .Loaded, .WriteFailed, .Stats:
			if cache.recordNotes {
				note := MessageCacheNote {
					event.kind,
					event.key,
					event.damage,
					event.stats,
					event.reason,
				}
				append(&cache.notes, note)
			}
		}
		switch event.kind {
		case .Loaded:
			State_messageCacheLoaded(state, event.key)
			changed = true
		case .Imported:
			State_messageCacheImported(state, event.key)
			changed = true
		case .Report:
			State_messageCacheReported(state, event.key, event.report, &reported)
			State_storageFilesChanged(state)
		case .CursorRefused:
			State_messageSyncCursorRefused(state, event.key)
		case .WriteFailed:
			State_setChatStatus(
				state,
				fmt.tprintf("Messages are not being kept on this device: %s", event.reason),
			)
			changed = true
		case .Usage:
			messageCacheUsageFree(cache)
			cache.usage = event.usage
			event.usage = nil
			cache.usageLoaded = true
			changed = true
		case .Stats:
		case .KeyStoreFailed:
			State_takeFailedKeyStores(state)
			// Not when something else has written it meanwhile (State_writeKeyStoreNow).
			if !event.again && !State_keyStoresAreSaved(state) {
				State_keyStoreNotSaved(state, event.reason)
				changed = true
			}
			State_ownReceivedNotStored(state)
		case .KeyStoreRecovered:
			State_keyStoreRecovered(state)
			changed = true
		case .SignInStored:
			State_e2eeSignInStored(state, event.key.serverKey, event.signInNumber)
		}
	}
	for serverID in reported {
		if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
			State_e2eeSaveStore(state, &state.e2ee[index])
		}
	}
	if time.tick_since(cache.lastCheck) >= MESSAGE_CACHE_CHECK_INTERVAL {
		cache.lastCheck = time.tick_now()
		for index in 0 ..< len(state.config.servers) {
			State_messageCacheCheckServer(state, state.config.servers[index].id)
		}
	}
	return
}

@(private = "file")
State_messageCacheReported :: proc(
	state: ^State,
	key: MessageCacheKey,
	report: MessageCacheReport,
	reported: ^[dynamic]int,
) {
	for &server in state.e2ee {
		if !server.store.loaded || server.store.serverPublicKey != key.serverKey {
			continue
		}
		file := KeyStoreCacheFile {
			kind         = key.kind,
			id           = key.id,
			fileID       = report.fileID,
			lastSequence = report.lastSequence,
		}
		existing: KeyStoreCacheFile
		if known, isKnown := KeyStore_cacheFile(&server.store, key.kind, key.id); isKnown {
			existing = known^
		}
		file.endedAt = existing.endedAt
		State_messageSyncFileReported(
			state,
			server.serverID,
			&server.store,
			{key.kind, key.id},
			report,
			existing,
			&file,
		)
		if eraseAt, isSet := report.eraseAt.?; isSet {
			file.eraseAt = eraseAt / 1_000_000 + 1
		}
		if KeyStore_setCacheFile(&server.store, file) &&
		   server.store.writable &&
		   !messageCacheContains(reported[:], server.serverID) {
			append(reported, server.serverID)
		}
	}
}

// The file of key was read: what was opened from the page is compared with it, and what waited
// for it is opened.
State_messageCacheLoaded :: proc(state: ^State, key: MessageCacheKey) {
	State_messageCacheApply(state, key, false)
}

// Messages from a key backup were added to the file of key: also what did not open before may be
// in it. Tombstones that are loaded are told again, for what came after them.
@(private = "file")
State_messageCacheImported :: proc(state: ^State, key: MessageCacheKey) {
	State_messageCacheApply(state, key, true)
	State_messageSyncImported(state, key)
}

@(private = "file")
State_messageCacheApply :: proc(state: ^State, key: MessageCacheKey, isNew: bool) {
	serverIDs := make([dynamic]int, context.temp_allocator)
	for &server in state.e2ee {
		if server.store.loaded && server.store.serverPublicKey == key.serverKey {
			append(&serverIDs, server.serverID)
		}
	}
	for serverID in serverIDs {
		if key.kind == .Room {
			State_roomChainsCompareWithCache(state, serverID, key.id, isNew)
			State_roomChainsReopenLater(state, serverID, key.id)
		} else {
			State_directCompareWithCache(state, serverID, key.id, isNew)
			State_directReopenPending(state, serverID)
			State_messageEditsKeysChanged(state, serverID)
		}
	}
}

// What was opened from pages before the file was read, compared with it: a copy of another message,
// one its author deleted, and the time it had first. With isNew also what did not open.
@(private = "file")
State_directCompareWithCache :: proc(
	state: ^State,
	serverID, peerUserID: int,
	isNew: bool,
) {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	for &summary in state.serverDirectCaches[index].conversations {
		if summary.peerUserId == peerUserID &&
		   (isNew || summary.security.protection == .Encrypted) &&
		   State_messageCacheDirectPreview(state, serverID, &summary, false) {
			State_directPreviewSettleEdits(state, serverID, keys, &summary)
			State_directEntryOpened(state, serverID, peerUserID, summary.security)
		}
	}
	for &conversation in state.serverDirectCaches[index].caches {
		if conversation.peerUserID != peerUserID {
			continue
		}
		for &entry in conversation.messages {
			wasEncrypted := entry.security.protection == .Encrypted
			if entry.deleted && isNew {
				State_directEntrySettleEdits(state, serverID, &entry)
			}
			if entry.deleted || (!wasEncrypted && !isNew) {
				continue
			}
			isFound := State_messageCacheDirectEntry(state, serverID, &entry)
			if isFound && !entry.deleted && !isNew {
				State_directEntryEditsRemembered(state, serverID, &entry)
			}
			if isFound && !entry.deleted && !wasEncrypted {
				entry.earlierIdentity = State_messageSentEarlierIdentity(
					state,
					serverID,
					0,
					entry.senderId,
					entry.signedWith,
				)
				State_directEntryOpened(state, serverID, peerUserID, entry.security)
				State_directNote(state, .Opened, serverID, peerUserID, entry.id)
			}
			if isNew {
				MessageEditView_retryFailed(&entry.edit)
			}
			if isNew || (isFound && entry.deleted) {
				State_directEntrySettleEdits(state, serverID, &entry)
			}
		}
	}
}
