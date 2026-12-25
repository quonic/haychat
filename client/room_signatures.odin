package client

import "../common"

// Signed plaintext room messages (protocol 22, #90). Every message in an unencrypted room is
// signed by its sender: State_signRoomChat signs what this profile sends, and
// State_roomCheckPlain checks every message that arrives against the sender's pinned identity
// key (this profile's own for itself), never a key the server sent. A message without a
// signature, with one that does not verify, or from a sender who has no key to check it with
// is Hidden: it is never shown, counted as unread, or printed with its content by the harness.
// One whose sender is not pinned yet waits (Pending, wait Sender) without showing its text
// while the sender's bundle is fetched, and is checked once it arrives
// (State_roomMessagesKeysChanged). Sealed messages in encrypted rooms (room_chains.odin)
// follow the same rule: one that fails at or before its signature check is Hidden.

// Whether a room message is shown at all.
roomMessageShown :: proc(security: RoomMessageSecurity) -> bool {
	return security.protection != .Hidden
}

// Whether the cached message messageID of roomID is shown (false when it is not cached).
State_roomMessageShown :: proc(state: ^State, serverID, roomID, messageID: int) -> bool {
	cacheIndex := State_serverRoomCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return false
	}
	cache := &state.server_room_caches[cacheIndex]
	roomIndex := ServerRoomCache_roomCacheIndex(cache^, roomID)
	if roomIndex < 0 {
		return false
	}
	for entry in cache.roomCaches[roomIndex].messages {
		if entry.id == messageID {
			return roomMessageShown(entry.security)
		}
	}
	return false
}

// Settles entry as not shown: its text is wiped and freed, and it is never opened again.
roomEntryHide :: proc(entry: ^RoomMessageEntry, security: RoomMessageSecurity) {
	wipeString(entry.content)
	delete(entry.content)
	entry.content = ""
	entry.security = security
	entry.security.protection = .Hidden
}

// What a plaintext message of an unencrypted room is (pure but for the key store): Plain when
// its sender's signature verifies, Pending (wait Sender) while the sender's key may still be
// pinned, Hidden otherwise. The caller hides a Hidden entry.
State_roomCheckPlain :: proc(
	state: ^State,
	serverID, roomID: int,
	keys: RoomChainKeys,
	entry: RoomMessageEntry,
) -> RoomMessageSecurity {
	if entry.signature == {} || !common.clientMessageIDIsSet(entry.clientMessageId) {
		return {protection = .Hidden, failure = .Unsigned}
	}
	if !keys.ready {
		return {protection = .Pending, wait = .Sender}
	}
	account, hasAccount := State_accountDevices(state, serverID, entry.senderId).?
	if !hasAccount {
		if State_directKeyMayArrive(state, serverID, entry.senderId) {
			return {protection = .Pending, wait = .Sender}
		}
		return {protection = .Hidden, failure = .NoKey}
	}
	signedBy := messageSignedBy(account, entry.signer)
	if signedBy.verdict != .Check {
		return State_roomSignerSecurity(state, serverID, entry, signedBy)
	}
	verified := common.verifyPlaintextRoomMessage(
		common.PlaintextRoomMessageFields {
			serverIdentityPublicKey = keys.serverIdentityPublicKey,
			roomID = roomID,
			senderUserID = entry.senderId,
			clientMessageID = entry.clientMessageId,
		},
		entry.content,
		signedBy.key,
		entry.signature,
		entry.attachments[:],
	)
	if !verified {
		return {protection = .Hidden, failure = .BadSignature}
	}
	if signedBy.device.state == .Waiting {
		return State_roomSignerSecurity(state, serverID, entry, signedBy)
	}
	messageDeviceSettle(&signedBy.device, entry.timestamp, entry.isLive, isKept = false)
	return {protection = .Plain, device = signedBy.device}
}

// What a room message is that says nothing yet, or never will, because of the device that signed
// it: asks the server for the device or the list that is missing here (State_messageSignerWaits).
State_roomSignerSecurity :: proc(
	state: ^State,
	serverID: int,
	entry: RoomMessageEntry,
	signedBy: MessageSignedBy,
) -> RoomMessageSecurity {
	if signedBy.verdict != .Refused &&
	   State_messageSignerWaits(state, serverID, entry.senderId, entry.signer) {
		return {protection = .Pending, wait = .Device, device = signedBy.device}
	}
	return {protection = .Hidden, failure = .Device}
}

// Keys of users on serverID changed (fetched, pushed, trusted, or reported missing): checks
// again every cached plaintext message that waited for its sender's key.
State_roomMessagesKeysChanged :: proc(state: ^State, serverID: int) {
	cacheIndex := State_serverRoomCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	waiting := make([dynamic]int, 0, 4, context.temp_allocator)
	for roomCache in state.server_room_caches[cacheIndex].roomCaches {
		for entry in roomCache.messages {
			waits := entry.security.wait == .Sender || entry.security.wait == .Device
			if (entry.security.protection == .Pending && waits) ||
			   entry.security.failure == .Device {
				append(&waiting, roomCache.roomID)
				break
			}
		}
	}
	for roomID in waiting {
		State_roomChainsReopenPending(state, serverID, roomID)
	}
	// Protocol 30: edits and signed tombstones that waited for an author's key.
	State_messageEditsKeysChanged(state, serverID)
}

// Signs content for roomID as this profile (protocol 22). errorMessage (static) says why it
// cannot be sent. attachments (protocol 27, borrowed for the send) are signed with it under
// the v2 or v3 label (e2ee.odin), and the content may then be empty.
State_signRoomChat :: proc(
	state: ^State,
	serverID, roomID: int,
	content: string,
	attachments: []common.AttachmentRef = nil,
) -> (
	send: RoomChatSend,
	errorMessage: string,
) {
	if len(content) == 0 && len(attachments) == 0 {
		return {}, "Cannot send an empty message"
	}
	if len(content) > common.CHAT_MESSAGE_MAX_BYTES {
		return {}, "Message is too long"
	}
	selfUserID := State_selfUserID(state, serverID)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if selfUserID <= 0 || !storeOK || e2ee == nil {
		return {}, NOT_CONNECTED_MESSAGE
	}
	signingKey, signingError := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signingError) > 0 {
		return {}, signingError
	}
	send = RoomChatSend {
		roomID      = ClientServerTransport_runtimeRoomID(roomID),
		content     = content,
		attachments = attachments,
		signer      = common.MessageSigningKey_signer(signingKey),
	}
	if !common.generateRandomBytes(send.clientMessageID[:]) {
		return {}, "Could not prepare the message"
	}
	// A random ID of all zeros would read as none.
	send.clientMessageID[0] |= 1
	signature, signOK := common.signPlaintextRoomMessage(
		common.PlaintextRoomMessageFields {
			serverIdentityPublicKey = e2ee.store.serverPublicKey,
			roomID = send.roomID,
			senderUserID = selfUserID,
			clientMessageID = send.clientMessageID,
		},
		content,
		signingKey,
		attachments,
	)
	if !signOK {
		return {}, "Could not sign the message"
	}
	send.signature = signature
	return send, ""
}
