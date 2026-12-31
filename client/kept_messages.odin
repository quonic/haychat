package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// Keep my messages for reading, on a computer that was removed from the account (#86 MD6,
// docs/plan/2026-12-24-multi-device.md, 12.2). HayChat deletes nothing there by itself. But every
// list and every page that the window shows comes from a server, and none lets this computer in any
// more. So the messages are read here from the message cache alone (message_cache_file.odin), with
// the names that the key store has (keystore_names.odin). Only what was encrypted is in there.
//
// Drawn by view_kept_messages.odin.

// How many messages are opened at once. Each one is read from the disk, on the window's thread.
KEPT_PAGE_SIZE :: 100

KeptConversation :: struct {
	serverID:      int,
	key:           MessageCacheKey,
	// This account's own on the server, as the file says it: without a sign-in nobody else does.
	accountUserID: int,
	changedAt:     time.Time, // The file
}

// Where one is in the cache.
KeptPlace :: struct {
	ref:       MessageCacheMessageRef,
	messageID: int,
}

KeptMessage :: struct {
	place:    KeptPlace,
	timeUS:   i64,
	text:     string, // Owned, with the names of its files; "" when isBroken
	device:   MessageDeviceView,
	isEdited: bool,
	isBroken: bool, // It does not open
}

KeptMessages :: struct {
	conversations: [dynamic]KeptConversation, // The one that changed last first
	selected:      Maybe(int),
	// What the selected one has, oldest first, once its file was read.
	isListed:      bool,
	places:        [dynamic]KeptPlace,
	edits:         map[MessageCacheMessageRef]KeptPlace, // By the message: its newest
	// The last of places that are open.
	messages:      [dynamic]KeptMessage,
	contentH:      f32,
}

KeptProgress :: enum u8 {
	None, // No conversation is selected
	Reading,
	Ready,
	Failed,
}

KeptMessages_deinit :: proc(kept: ^KeptMessages) {
	KeptMessages_close(kept)
	delete(kept.conversations)
	kept^ = {}
}

// Forgets the selected conversation, and wipes what was read of it.
KeptMessages_close :: proc(kept: ^KeptMessages) {
	for message in kept.messages {
		wipeString(message.text)
		delete(message.text)
	}
	delete(kept.messages)
	delete(kept.places)
	delete(kept.edits)
	kept.messages, kept.places, kept.edits = nil, nil, nil
	kept.isListed = false
	kept.selected = nil
}

// Only on a computer that was removed. On every other one the messages are where they always are.
State_canReadKept :: proc(state: ^State) -> bool {
	if State_isDeleted(state) {
		return false
	}
	kind := State_ownDeviceNotice(state).kind
	return kind == .Removed || kind == .Returnable
}

// Opens the page with everything that there is to read.
State_showKept :: proc(state: ^State) {
	if !State_canReadKept(state) {
		return
	}
	State_openDevices(state)
	State_devicesShowPage(state, .Kept)
	State_listKept(state)
}

State_listKept :: proc(state: ^State) {
	kept := &state.kept
	KeptMessages_close(kept)
	clear(&kept.conversations)
	for server in state.config.servers {
		e2ee, ok := State_e2eeEnsureStore(state, server.id, quiet = true)
		if !ok || len(state.messageCacheDir) == 0 {
			continue
		}
		serverKey := e2ee.store.serverPublicKey
		directory := messageCacheJoinPath(state.messageCacheDir, server.pinned_server_fingerprint)
		defer delete(directory)
		files, readErr := os.read_all_directory_by_path(directory, context.allocator)
		if readErr != nil {
			continue
		}
		defer os.file_info_slice_delete(files, context.allocator)
		for file in files {
			kind, id, isCopy, isOurs := messageCacheParseFileName(file.name)
			if !isOurs || isCopy {
				continue
			}
			key := MessageCacheKey{serverKey, kind, id}
			accountUserID, isKnown := keptFileAccount(directory, file.name, key)
			if !isKnown || KeptMessages_has(kept^, key) {
				continue
			}
			append(
				&kept.conversations,
				KeptConversation{server.id, key, accountUserID, file.modification_time},
			)
		}
	}
	slice.sort_by(kept.conversations[:], proc(a, b: KeptConversation) -> bool {
		return time.diff(b.changedAt, a.changedAt) > 0
	})
}

@(private = "file")
KeptMessages_has :: proc(kept: KeptMessages, key: MessageCacheKey) -> bool {
	for conversation in kept.conversations {
		if conversation.key == key {
			return true
		}
	}
	return false
}

// The account whose messages the file has, if it is one of the conversation key. Nothing vouches
// for that before the file is read (MessageCacheConversation_load).
@(private = "file")
keptFileAccount :: proc(
	directory, name: string,
	key: MessageCacheKey,
) -> (
	accountUserID: int,
	ok: bool,
) {
	path := messageCacheJoinPath(directory, name)
	defer delete(path)
	file, openErr := os.open(path)
	if openErr != nil {
		return
	}
	defer os.close(file)
	fields: [MESSAGE_CACHE_HEADER_FIELDS_SIZE]u8
	count, _ := os.read_full_at(file, fields[:], 0)
	header, problem := messageCacheReadHeaderFields(fields[:max(count, 0)])
	return header.accountUserID,
		problem == .None &&
		header.accountUserID > 0 &&
		header.conversation == key.kind &&
		header.conversationID == key.id &&
		header.serverKey == key.serverKey
}

// Has the file of one read. State_pollKept says when it is.
State_openKept :: proc(state: ^State, index: int) {
	kept := &state.kept
	KeptMessages_close(kept)
	if index < 0 || index >= len(kept.conversations) || !State_canReadKept(state) {
		return
	}
	kept.selected = index
	conversation := kept.conversations[index]
	if state.messageCache.conversations[conversation.key] == nil {
		State_messageCacheRead(
			state,
			conversation.serverID,
			conversation.key,
			conversation.accountUserID,
		)
	}
}

// How far the selected one is. Opens the newest messages once the file was read.
State_pollKept :: proc(state: ^State) -> KeptProgress {
	kept := &state.kept
	index, isSelected := kept.selected.?
	if !isSelected {
		return .None
	}
	conversation := kept.conversations[index]
	cached := state.messageCache.conversations[conversation.key]
	if cached == nil || cached.accountUserID != conversation.accountUserID {
		return .Failed
	}
	if !kept.isListed {
		switch KeptMessages_list(kept, cached) {
		case .Loading:
			return .Reading
		case .Unavailable:
			return .Failed
		case .Ready:
		}
		State_openOlderKept(state)
	}
	return .Ready
}

// Notes what the file has: not what was deleted, nor what the server says is gone.
@(private = "file")
KeptMessages_list :: proc(
	kept: ^KeptMessages,
	cached: ^MessageCacheConversation,
) -> MessageCacheState {
	sync.guard(&cached.mutex)
	if cached.state != .Ready {
		return cached.state
	}
	for entry in cached.index.entries {
		if entry.status != .Live || !entry.hasRecord || !entry.readable {
			continue
		}
		place := KeptPlace{entry.ref, entry.messageID}
		if !entry.isEdit {
			append(&kept.places, place)
			continue
		}
		original := MessageCacheMessageRef{entry.ref.senderUserID, entry.original}
		if known, isKnown := kept.edits[original]; !isKnown || known.messageID < place.messageID {
			kept.edits[original] = place
		}
	}
	slice.sort_by(kept.places[:], proc(a, b: KeptPlace) -> bool {
		return a.messageID < b.messageID
	})
	kept.isListed = true
	return .Ready
}

KeptMessages_hasOlder :: proc(kept: KeptMessages) -> bool {
	return len(kept.messages) < len(kept.places)
}

// Opens the messages before those that are open.
State_openOlderKept :: proc(state: ^State) {
	kept := &state.kept
	index, isSelected := kept.selected.?
	if !isSelected || !kept.isListed {
		return
	}
	conversation := kept.conversations[index]
	cached := state.messageCache.conversations[conversation.key]
	if cached == nil {
		return
	}
	end := len(kept.places) - len(kept.messages)
	start := max(end - KEPT_PAGE_SIZE, 0)
	messages := make([dynamic]KeptMessage, 0, len(kept.places) - start)
	for place in kept.places[start:end] {
		append(&messages, State_openKeptMessage(state, conversation, cached, place))
	}
	append(&messages, ..kept.messages[:])
	delete(kept.messages)
	kept.messages = messages
}

@(private = "file")
State_openKeptMessage :: proc(
	state: ^State,
	conversation: KeptConversation,
	cached: ^MessageCacheConversation,
	place: KeptPlace,
) -> (
	message: KeptMessage,
) {
	message.place = place
	serverID := conversation.serverID
	answer := State_messageCacheAsk(
		state,
		serverID,
		cached,
		place.ref,
		place.messageID,
		false,
		nil,
	)
	defer messageCachePlaintextFree(&answer.content)
	message.timeUS = answer.found.message.timeUS
	if answer.result != .Found {
		message.isBroken = true
		return
	}
	devices := State_accountDevices(state, serverID, place.ref.senderUserID)
	message.device = messageDeviceCached(devices, answer.found.message)
	text := strings.builder_make()
	defer {
		wipeString(string(text.buf[:]))
		strings.builder_destroy(&text)
	}
	edit, isEdited := state.kept.edits[place.ref]
	if isEdited {
		newer := State_messageCacheAsk(
			state,
			serverID,
			cached,
			edit.ref,
			edit.messageID,
			true,
			nil,
		)
		defer messageCachePlaintextFree(&newer.content)
		isEdited = newer.result == .Found
		if isEdited {
			strings.write_string(&text, newer.content.content)
			message.device = messageDeviceCached(devices, newer.found.message)
		}
	}
	message.isEdited = isEdited
	if !isEdited {
		strings.write_string(&text, answer.content.content)
	}
	for file in answer.content.attachments {
		if strings.builder_len(text) > 0 {
			strings.write_byte(&text, '\n')
		}
		fmt.sbprintf(&text, "File: %s (not on this computer)", common.nameInText(file.name))
	}
	message.text = strings.clone(strings.to_string(text))
	return
}

// ── What the user reads ──────────────────────────────────────────

// "#Garden" or "Bob", temporary.
State_keptTitle :: proc(state: ^State, conversation: KeptConversation) -> string {
	key := conversation.key
	name := State_keptName(state, conversation, key.kind, key.id)
	if key.kind == .Direct {
		return userLabel(name, key.id)
	}
	if len(name) == 0 {
		return fmt.tprintf("Room %d", key.id)
	}
	return fmt.tprintf("#%s", common.nameInText(name))
}

@(private = "file")
State_keptName :: proc(
	state: ^State,
	conversation: KeptConversation,
	kind: MessageCacheConversationKind,
	id: int,
) -> string {
	index := State_e2eeServerIndex(state^, conversation.serverID)
	return KeyStore_name(state.e2ee[index].store, kind, id) if index >= 0 else ""
}

// What is open of the selected conversation, with a line for each day. Temporary, and the texts are
// borrowed.
buildKeptLines :: proc(state: ^State) -> []TranscriptLine {
	kept := &state.kept
	index, isSelected := kept.selected.?
	if !isSelected {
		return nil
	}
	conversation := kept.conversations[index]
	lines := make([dynamic]TranscriptLine, 0, len(kept.messages), context.temp_allocator)
	lastDay := ""
	for message in kept.messages {
		senderID := message.place.ref.senderUserID
		if day := messageDeviceDate(u64(max(message.timeUS, 0)) / 1_000_000); day != lastDay {
			lastDay = day
			// Messages have positive numbers.
			append(&lines, transcriptEventLine(-message.place.messageID, day))
		}
		isSelf := senderID == conversation.accountUserID
		name := State_keptName(state, conversation, .Direct, senderID)
		line := TranscriptLine {
			messageID    = message.place.messageID,
			senderUserID = senderID,
			senderLabel  = "You" if isSelf else userLabel(name, senderID),
			isSelf       = isSelf,
			content      = message.text,
			marker       = "(edited)" if message.isEdited else "",
		}
		line.deviceNote = messageDeviceNote(message.device, isSelf, line.senderLabel)
		if message.isBroken {
			line.content = "This message cannot be read any more."
			line.placeholder = true
		}
		append(&lines, line)
	}
	return lines[:]
}
