package client

import "../common"

// Messages that are read before it is known whether the device that signed them was removed (#444).
//
// After a sign-in the pages of messages, the server's answers about the accounts and this account's
// mailbox come in any order. A message by a device that was removed long ago may be read first, and
// would stay without its mark (message_devices.odin). What was verified before this computer heard
// of a removal has none for good (docs/plan/2026-12-24-multi-device.md, 5.5), but that means what
// it had verified with the server's answer at hand, and not in the moment in which that is due.
//
// - A message, or an edit, whose device is fine as far as is known, is early while an answer about
//   its sender is due (State_accountAnswerIsDue). One that the message cache remembers from an
//   earlier run is not.
// - A list that comes meanwhile and says that its device was removed marks it, on the screen and in
//   the message cache, as if the list had come first (State_earlyMessagesHearLists).
// - Once nothing is due any more, it counts as verified before any removal that is heard of later
//   (State_earlyMessagesSettle). So it does after EARLY_MESSAGE_MAX_MS: a server that stays silent
//   must not keep everything that is read early, since a computer that a contact replaces a month
//   later would mark all of it.
//
// A delete waits in the same way, and as long: what a device deleted that was removed is the
// server's word, and must not erase anything from the message cache. Until the answer is here it
// counts as that, and then it is looked at again (State_deleteIsEarly).
//
// Nor does an early message say that a contact from a key backup is confirmed (State_contactHeard).
// It does when it is not early any more, unless it was marked.

// How long a message can be early.
EARLY_MESSAGE_MAX_MS :: 60_000

EarlyMessageRef :: struct {
	kind:            MessageCacheConversationKind,
	conversationID:  int, // The room, or the other account
	clientMessageID: common.ClientMessageID, // The edit's own
	isEdit:          bool,
}

EarlyMessage :: struct {
	signer:    common.MessageSigner,
	sentUS:    i64, // By the server, Unix µs; negative when it is not known
	isLive:    bool, // It came as it was sent, and not with a page (messageDeviceSettle)
	isHeard:   bool, // It is a message that opened, which State_contactHeard takes
	checkedMS: i64, // State_e2eeNowMS
}

EarlyDeleteRef :: struct {
	kind:           MessageCacheConversationKind,
	conversationID: int, // The room, or the other account
	messageID:      int,
}

EarlyDelete :: struct {
	checkedMS: i64,
	isOver:    bool, // Its time is over. It stays here, or it would begin again
}

@(private = "file")
EarlyMessage_isOver :: proc(message: EarlyMessage, nowMS: i64) -> bool {
	return nowMS - message.checkedMS >= EARLY_MESSAGE_MAX_MS
}

// Whether an answer is on its way, or will be asked for, that may name a removal of one of the
// devices of userID: from a server that knows the account, or from this account's mailbox.
@(private = "file")
State_accountAnswerIsDue :: proc(state: ^State, e2ee: ^ServerE2EEState, userID: int) -> bool {
	isDue :: proc(e2ee: ^ServerE2EEState, userID: int) -> bool {
		user, found := ServerE2EEState_findUser(e2ee, userID)
		return found && (user.wanted || user.digestWanted || user.listsWanted)
	}
	if isDue(e2ee, userID) {
		return true
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, userID)
	for &other in state.e2ee {
		if !State_isServerConnected(state, other.serverID) {
			continue
		}
		if State_ownMailboxIsUnread(state, other.serverID) {
			return true
		}
		if hasPin && other.serverID != e2ee.serverID {
			theirs := KeyStore_pinOfAccount(&other.store, pin.known.accountKey)
			if theirs != nil && isDue(&other, theirs.userID) {
				return true
			}
		}
	}
	return false
}

// Whether other computers of this account may have left something in the mailbox that was not read
// in this session.
@(private = "file")
State_ownMailboxIsUnread :: proc(state: ^State, serverID: int) -> bool {
	if !State_ownHasOtherDevices(state, serverID) {
		return false
	}
	for session in state.ownMessages.sessions {
		if session.serverID == serverID {
			return !session.isRead
		}
	}
	return true
}

// A message or an edit by userID was checked against what is known now, and is shown. timestamp is
// the server's. isHeard: State_contactHeard is told of it when it is not early any more. Checked
// again it stays early for no longer.
State_messageWasChecked :: proc(
	state: ^State,
	serverID, userID: int,
	ref: EarlyMessageRef,
	signer: common.MessageSigner,
	timestamp: string,
	isLive: bool,
	device: MessageDeviceView,
	isHeard := false,
) -> (
	isEarly: bool,
) {
	index := State_e2eeServerIndex(state^, serverID)
	if device.state != .Current ||
	   index < 0 ||
	   !State_accountAnswerIsDue(state, &state.e2ee[index], userID) {
		return false
	}
	user := ServerE2EEState_user(&state.e2ee[index], userID)
	if known, found := &user.early[ref]; found {
		known.isHeard ||= isHeard
		return true
	}
	sentUS, ok := parseServerTimestampUS(timestamp)
	message := EarlyMessage {
		signer    = signer,
		sentUS    = ok ? sentUS : -1,
		isLive    = isLive,
		isHeard   = isHeard,
		checkedMS = State_e2eeNowMS(state),
	}
	E2EEUser_earlyBegins(user, message.checkedMS)
	user.early[ref] = message
	return true
}

// Whether a message that comes from the message cache is one that this run put there, and is early.
State_messageIsEarly :: proc(state: ^State, serverID, userID: int, ref: EarlyMessageRef) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return false
	}
	user, found := ServerE2EEState_findUser(&state.e2ee[index], userID)
	return found && ref in user.early
}

@(private = "file")
E2EEUser_earlyBegins :: proc(user: ^E2EEUser, nowMS: i64) {
	untilMS := nowMS + EARLY_MESSAGE_MAX_MS
	hasOlder := len(user.early) > 0 || len(user.earlyDeletes) > 0
	user.earlyUntilMS = hasOlder ? min(user.earlyUntilMS, untilMS) : untilMS
}

// Whether a delete by userID, whose device may delete as far as is known, has to wait for an answer
// that may say otherwise. This computer's own never does. When one does not any more, it is looked
// at again (State_directKeysChanged).
State_deleteIsEarly :: proc(
	state: ^State,
	serverID, userID: int,
	ref: EarlyDeleteRef,
	signedBy: MessageSignedBy,
) -> bool {
	if signedBy.verdict != .Check || signedBy.device.state != .Current {
		return false
	}
	if ownKey, ok := Config_deviceKey(state.config); ok && signedBy.deviceKey == ownKey {
		return false
	}
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 || !State_accountAnswerIsDue(state, &state.e2ee[index], userID) {
		return false
	}
	nowMS := State_e2eeNowMS(state)
	user := ServerE2EEState_user(&state.e2ee[index], userID)
	if known, found := user.earlyDeletes[ref]; found {
		return !known.isOver && nowMS - known.checkedMS < EARLY_MESSAGE_MAX_MS
	}
	E2EEUser_earlyBegins(user, nowMS)
	user.earlyDeletes[ref] = {
		checkedMS = nowMS,
	}
	return true
}

// Whether a delete that was early still waits.
State_deleteWaits :: proc(state: ^State, serverID, userID: int, ref: EarlyDeleteRef) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return false
	}
	user, found := ServerE2EEState_findUser(&state.e2ee[index], userID)
	if !found {
		return false
	}
	early, isKnown := user.earlyDeletes[ref]
	return isKnown && !early.isOver
}

// The message cache has the message or the edit. One that it remembers from an earlier run was
// verified then. One of this run is marked if it was early, also when the file does not say so yet.
State_earlyMessageFound :: proc(
	state: ^State,
	serverID, userID: int,
	ref: EarlyMessageRef,
	found: ^MessageCacheFound,
) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	user, hasUser := ServerE2EEState_findUser(&state.e2ee[index], userID)
	if !hasUser {
		return
	}
	if !found.isOfThisRun {
		delete_key(&user.early, ref)
		delete_key(&user.marked, ref)
	} else if ref in user.marked {
		found.message.isMarked = true
	}
}

// The conversations of serverID with early messages (temporary). Their cache files stay open: the
// mark goes only to what this run put there, which a file that is read again does not say.
State_earlyConversations :: proc(
	state: ^State,
	serverID: int,
) -> (
	conversations: map[MessageSyncKey]struct{},
) {
	conversations = make(map[MessageSyncKey]struct{}, context.temp_allocator)
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		for user in state.e2ee[index].users {
			for ref in user.early {
				conversations[{ref.kind, ref.conversationID}] = {}
			}
		}
	}
	return
}

// Drops the early messages of accounts about which nothing is due any more, and those whose time is
// over. Deletes that waited for it have to be looked at again then (ServerE2EEState.deletesDue).
State_earlyMessagesSettle :: proc(state: ^State) {
	nowMS := State_e2eeNowMS(state)
	for &e2ee in state.e2ee {
		// Without a connection nothing was answered: the next session asks again.
		isConnected := State_isServerConnected(state, e2ee.serverID)
		for &user in e2ee.users {
			if len(user.early) == 0 && len(user.earlyDeletes) == 0 {
				continue
			}
			heardUS := i64(-1) // The newest
			if isConnected && !State_accountAnswerIsDue(state, &e2ee, user.userID) {
				for _, message in user.early {
					heardUS = message.isHeard ? max(heardUS, message.sentUS) : heardUS
				}
				for _, early in user.earlyDeletes {
					e2ee.deletesDue ||= !early.isOver
				}
				delete(user.early)
				delete(user.earlyDeletes)
				user.early, user.earlyDeletes = nil, nil
			} else if nowMS >= user.earlyUntilMS {
				hasDeletes: bool
				heardUS, hasDeletes = E2EEUser_dropEarlyOver(&user, nowMS)
				e2ee.deletesDue ||= hasDeletes
			}
			if heardUS >= 0 {
				timestamp := formatServerTimestampUS(heardUS)
				defer delete(timestamp)
				State_contactHeard(state, e2ee.serverID, user.userID, timestamp)
			}
		}
	}
}

@(private = "file")
E2EEUser_dropEarlyOver :: proc(
	user: ^E2EEUser,
	nowMS: i64,
) -> (
	heardUS: i64,
	hasDeletes: bool,
) {
	heardUS = -1
	over := make([dynamic]EarlyMessageRef, context.temp_allocator)
	user.earlyUntilMS = max(i64)
	for ref, message in user.early {
		if EarlyMessage_isOver(message, nowMS) {
			append(&over, ref)
			heardUS = message.isHeard ? max(heardUS, message.sentUS) : heardUS
		} else {
			user.earlyUntilMS = min(user.earlyUntilMS, message.checkedMS + EARLY_MESSAGE_MAX_MS)
		}
	}
	for ref in over {
		delete_key(&user.early, ref)
	}
	for _, &early in user.earlyDeletes {
		if early.isOver {
			continue
		}
		untilMS := early.checkedMS + EARLY_MESSAGE_MAX_MS
		if nowMS >= untilMS {
			early.isOver, hasDeletes = true, true
		} else {
			user.earlyUntilMS = min(user.earlyUntilMS, untilMS)
		}
	}
	return
}

// The pins of accountKey, on any server, learned lists (State_e2eeShareLists): marks the early
// messages whose device is removed by now, and has the deletes that wait looked at again. Their
// device may be one that another server has just said is removed.
State_earlyMessagesHearLists :: proc(state: ^State, accountKey: common.IdentityPublicKeyBytes) {
	nowMS := State_e2eeNowMS(state)
	for &e2ee in state.e2ee {
		pin := KeyStore_pinOfAccount(&e2ee.store, accountKey)
		if pin == nil {
			continue
		}
		user, found := ServerE2EEState_findUser(&e2ee, pin.userID)
		if !found {
			continue
		}
		for _, early in user.earlyDeletes {
			e2ee.deletesDue ||= !early.isOver
		}
		if len(user.early) == 0 {
			continue
		}
		removed := make(map[EarlyMessageRef]MessageDeviceView, context.temp_allocator)
		signers := make(map[common.MessageSigner]MessageDeviceView, context.temp_allocator)
		for ref, message in user.early {
			if EarlyMessage_isOver(message, nowMS) {
				continue
			}
			device, isKnown := signers[message.signer]
			if !isKnown {
				device = messageSignedBy(pin.known, message.signer).device
				signers[message.signer] = device
			}
			#partial switch device.state {
			case .Removed, .AccountKeyRemoved:
				messageDeviceSettleAt(&device, message.sentUS, message.isLive)
				removed[ref] = device
			}
		}
		if len(removed) == 0 {
			continue
		}
		for ref, device in removed {
			delete_key(&user.early, ref)
			if device.state == .Removed {
				user.marked[ref] = {}
			}
		}
		State_earlyMessagesMarkRows(state, e2ee.serverID, pin.userID, removed)
		State_earlyMessagesMarkCached(state, &e2ee, pin.userID, removed)
	}
}

@(private = "file")
State_earlyMessagesMarkRows :: proc(
	state: ^State,
	serverID, userID: int,
	removed: map[EarlyMessageRef]MessageDeviceView,
) {
	mark :: proc(
		removed: map[EarlyMessageRef]MessageDeviceView,
		kind: MessageCacheConversationKind,
		conversationID: int,
		clientMessageID: common.ClientMessageID,
		device: ^MessageDeviceView,
		edit: ^MessageEditView,
	) {
		if view, ok := removed[{kind, conversationID, clientMessageID, false}]; ok {
			device^ = view
		}
		if edit.shownEditID > 0 {
			if view, ok := removed[{kind, conversationID, edit.shownEditClientID, true}]; ok {
				edit.shownDevice = view
			}
		}
		for listed, index in edit.edits {
			view, ok := removed[{kind, conversationID, listed.clientMessageId, true}]
			if ok && edit.editStatuses[index] == .Verified {
				edit.editDevices[index] = view
			}
		}
	}
	if index := State_serverRoomCacheIndex(state^, serverID); index >= 0 {
		for &room in state.server_room_caches[index].roomCaches {
			for &entry in room.messages {
				if entry.senderId == userID {
					id, device := entry.clientMessageId, &entry.security.device
					mark(removed, .Room, room.roomID, id, device, &entry.edit)
				}
			}
		}
	}
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		for &conversation in state.serverDirectCaches[index].caches {
			for &entry in conversation.messages {
				if entry.senderId == userID {
					id, device := entry.clientMessageId, &entry.security.device
					mark(removed, .Direct, conversation.peerUserID, id, device, &entry.edit)
				}
			}
		}
	}
}

@(private = "file")
State_earlyMessagesMarkCached :: proc(
	state: ^State,
	e2ee: ^ServerE2EEState,
	userID: int,
	removed: map[EarlyMessageRef]MessageDeviceView,
) {
	refs := make(
		map[^MessageCacheConversation][dynamic]MessageCacheMessageRef,
		context.temp_allocator,
	)
	for ref, device in removed {
		// Also without a connection, unlike State_messageCacheConversation.
		key := MessageCacheKey{e2ee.store.serverPublicKey, ref.kind, ref.conversationID}
		conversation := state.messageCache.conversations[key]
		if conversation == nil || device.state != .Removed {
			continue
		}
		if conversation not_in refs {
			refs[conversation] = make([dynamic]MessageCacheMessageRef, context.temp_allocator)
		}
		append(&refs[conversation], MessageCacheMessageRef{userID, ref.clientMessageID})
	}
	for conversation, marked in refs {
		MessageCacheWorker_mark(state.messageCache.worker, conversation, marked[:])
	}
}
