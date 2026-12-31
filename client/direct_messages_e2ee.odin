package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:strings"

// Encrypted direct messages on the client (protocol 17, e2ee-design.md 4.5, 4.6, 7.2-7.4).
//
// Rules:
//
// - Only pinned keys are used (e2ee_state.odin): a message is encrypted to the peer's pinned
//   encryption key and bound to both pinned identity keys; an incoming envelope or signed
//   plaintext is checked against the sender's pin (this profile's own key for its own
//   messages). A key the server sent is never used directly.
// - Sending: encrypt whenever State_e2eePeerKeyInfo.canEncrypt. While the peer's key is still
//   being fetched (blockReason Pending) a message waits in DirectConversationCache.queued
//   ("Setting up encryption…", design 7.2), with its files, and goes out when encryption
//   becomes possible, or back into the draft when it does not. Otherwise sending is refused
//   unless the user turned on the per-conversation "Send without encryption" switch (design
//   4.6), which sends a signed plaintext message. A sent message still appears only through the
//   server's echo, and one the server refuses goes back into the draft (sent_messages.odin).
// - No silent downgrade: a conversation is marked encrypted in the key store after the first
//   encrypted message sent or opened (KeyStore_markConversationEncrypted); plaintext then goes
//   out only through the switch, like in any other conversation that cannot be encrypted.
// - Receiving: every envelope and every signed plaintext message is opened or checked once,
//   with the keys of its pins. A message whose pin is not there yet waits (Pending) for the
//   fetch the client starts; every other failure is final, shown ("This message could not be
//   decrypted", "Unencrypted, sender not verified"), and never retried with other keys.
// - Plaintext of encrypted messages is never logged, and wiped from memory when it is freed.

DIRECT_SETTING_UP_TEXT :: "Setting up encryption…"
// While a restored computer waits (State_ownDevicesAwaited).
DIRECT_ASKING_OWN_TEXT ::
	"Set up from a backup: asking your other computers for news. Your messages go out within a " +
	"minute."
DIRECT_UNDECRYPTABLE_TEXT :: "This message could not be decrypted"
// Protocol 49 (UnknownWrapKey): the wrap names a key of this account that is not this profile's.
DIRECT_UNKNOWN_KEY_TEXT :: "This message was sealed to a key this device no longer has."
// Protocol 54 (NoWrapForRecipient, #86): the message is this account's, but not for this device.
// The sender alone decides which devices it is for.
DIRECT_NOT_FOR_DEVICE_TEXT ::
	"This message was not encrypted for this computer. Either it is from before the computer was " +
	"on this account, or the sender left the computer out."
DIRECT_OPENING_TEXT :: "Opening encrypted message…"
DIRECT_FALLBACK_LABEL :: "Unencrypted: the server can read this"
DIRECT_FALLBACK_SEND_LABEL :: "Send unencrypted"
DIRECT_FALLBACK_SWITCH_LABEL :: "Send without encryption"
DIRECT_FALLBACK_CONFIRM_TEXT ::
	"Messages you send without encryption can be read by the server and its operator. They " +
	"are still signed, so nobody can change them or send them in your name. The switch turns " +
	"off when you close this conversation, restart HayChat, or encryption works again."

// The keys a batch of messages is opened with. Wipe it with DirectOpenKeys_wipe.
DirectOpenKeys :: struct {
	// The server's pinned key is known (it is part of every AAD) and this account is signed in.
	ready:                   bool,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	ownUserID:               int,
	ownIdentityPublicKey:    common.IdentityPublicKeyBytes,
	ownKeyPair:              common.EncryptionKeyPair,
	hasOwnKeyPair:           bool,
	// Protocol 40: this profile's ML-KEM-768 decapsulation key (config.kem, never copied),
	// which opens version 2 envelopes; nil without one (version 1 envelopes still open).
	ownKEMKey:               ^mlkem.Decapsulation_Key,
	// The keys this device had before, for opening only (#86). They stay the config's.
	olderKeys:               []common.OpeningKey,
}

DirectOpenKeys_wipe :: proc(keys: ^DirectOpenKeys) {
	common.EncryptionKeyPair_wipe(&keys.ownKeyPair)
	keys^ = {}
}

// keys without the secret ones, for checking signatures: reading the profile's own encryption key
// costs a signature check each time.
State_directCheckKeys :: proc(state: ^State, serverID: int) -> (keys: DirectOpenKeys) {
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	ownIdentity, ownOK := common.identityPublicKeyFromHex(state.config.public_key)
	if !storeOK || e2ee == nil || selfUserID <= 0 || !ownOK {
		return
	}
	keys.ready = true
	keys.serverIdentityPublicKey = e2ee.store.serverPublicKey
	keys.ownUserID = selfUserID
	keys.ownIdentityPublicKey = ownIdentity
	return
}

State_directOpenKeys :: proc(state: ^State, serverID: int) -> (keys: DirectOpenKeys) {
	keys = State_directCheckKeys(state, serverID)
	if !keys.ready {
		return
	}
	keyPair, _, keyOK := Config_encryptionKey(state.config)
	keys.ownKeyPair = keyPair
	keys.hasOwnKeyPair = keyOK
	keys.ownKEMKey, _ = Config_kemDecapsulationKey(state.config)
	keys.olderKeys = state.config.openingKeys[:]
	return
}

// The identity key a message from or to userID is checked against: this profile's own for
// itself, otherwise the pin. nil without a pin.
State_directIdentityFor :: proc(
	state: ^State,
	serverID: int,
	keys: DirectOpenKeys,
	userID: int,
) -> Maybe(common.IdentityPublicKeyBytes) {
	if userID <= 0 {
		return nil
	}
	if userID == keys.ownUserID {
		return keys.ownIdentityPublicKey
	}
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	if pin, ok := KeyStore_pin(&state.e2ee[index].store, userID); ok {
		return pin.known.accountKey
	}
	return nil
}

// Opens or checks one message (pure). content is owned (allocator): the opened plaintext of an
// envelope, a copy of a verified plaintext message's content, or a copy of a plaintext
// message's content still Pending (kept to be checked once the pin arrives, never shown), and
// empty for Failed and Hidden messages and waiting envelopes. Every message must be signed by
// its sender (#82): an unsigned one, one whose signature does not verify against the pin, and
// an envelope that fails at or before its signature check are Hidden.
//
// Protocol 54 (#86): senderAccount says which of the sender's devices may have signed it. A message
// by a device or with a list that is not known here is Pending with security.device Waiting, and
// says nothing until that is here (State_directSignerSettle).
//
// Protocol 27: when files is set it receives the message's checked files (owned) once it is
// Signed or Encrypted (attachments.odin): a plaintext message's references verified by its v2
// signature, or the list inside the seal compared with the outer one (changed when they differ).
//
// openedOut, when set, receives what the message cache keeps of an opened envelope; wipe it.
openDirectMessageContent :: proc(
	keys: DirectOpenKeys,
	senderAccount: Maybe(common.KnownDeviceLists),
	recipientIdentity: Maybe(common.IdentityPublicKeyBytes),
	message: common.StoredDirectMessage,
	allocator := context.allocator,
	files: ^MessageFilesResult = nil,
	openedOut: ^MessageCacheOpened = nil,
) -> (
	content: string,
	security: DirectMessageSecurity,
) {
	// Protocol 30 (D6, D7): a tombstone has nothing to open; message_edits.odin settles who
	// deleted it. It is shown, as "Message deleted" or "Removed by the server".
	if message.deleted {
		return "", {protection = .Signed}
	}
	account, hasSender := senderAccount.?
	sender := account.accountKey
	signedBy: MessageSignedBy
	if keys.ready && hasSender {
		signedBy = messageSignedBy(account, message.signer)
	}
	if len(message.envelope) > 0 {
		recipient, hasRecipient := recipientIdentity.?
		if !keys.ready || !hasSender || !hasRecipient {
			return "", {protection = .Pending}
		}
		if signedBy.verdict != .Check {
			return "", directSignerSecurity(signedBy)
		}
		aadFields := common.DirectMessageAADFields {
			serverIdentityPublicKey    = keys.serverIdentityPublicKey,
			senderUserID               = message.senderId,
			recipientUserID            = message.recipientId,
			senderIdentityPublicKey    = sender,
			recipientIdentityPublicKey = recipient,
			clientMessageID            = message.clientMessageId,
		}
		if !keys.hasOwnKeyPair || signedBy.device.state == .Waiting {
			// Without a key of its own the client cannot open anything, but it still tells a
			// message its sender signed from one the server made up. Since protocol 54 the server
			// hands out the signed core alone.
			evidence, _ := common.directMessageEvidence(message.envelope)
			verifyErr := common.verifyDirectMessageEvidence(evidence, aadFields, signedBy.key)
			if verifyErr != .None {
				return "", directEnvelopeSecurity(verifyErr)
			}
			if signedBy.device.state == .Waiting {
				return "", {protection = .Pending, device = signedBy.device}
			}
			return "", {protection = .Failed, failure = .OwnKey, device = signedBy.device}
		}
		messageKey: common.MessageKey
		defer crypto.zero_explicit(&messageKey, size_of(messageKey))
		plaintext, err := common.openDirectMessage(
			message.envelope,
			aadFields,
			keys.ownUserID,
			keys.ownKeyPair,
			allocator,
			keys.ownKEMKey,
			&messageKey,
			common.directMessageOwnWrap(message.ownWrap),
			signedBy.key,
			keys.olderKeys,
		)
		if err == .None && plaintext.hasReplaces {
			// #76 M2: an edit's envelope presented as a new message is not a message.
			wipeString(plaintext.content)
			common.SealedDirectMessagePlaintext_deinit(&plaintext, allocator)
			err = .BadPlaintext
		}
		if err != .None {
			security = directEnvelopeSecurity(err)
			if security.protection == .Failed {
				security.device = signedBy.device
			}
			return "", security
		}
		content = plaintext.content
		plaintext.content = ""
		if files != nil {
			files.files, files.changed = messageFilesFromSealed(
				message.attachments[:],
				plaintext.attachments[:],
			)
		}
		common.SealedDirectMessagePlaintext_deinit(&plaintext, allocator)
		if openedOut != nil {
			openedOut^ = {
				isSet                = true,
				messageKey           = messageKey,
				identityKey          = sender,
				recipientIdentityKey = recipient,
				signedBy             = signedBy.key,
			}
		}
		return content, {protection = .Encrypted, device = signedBy.device}
	}
	if message.signature == {} {
		return "", {protection = .Hidden, failure = .Unsigned}
	}
	if !keys.ready || !hasSender {
		return strings.clone(message.content, allocator), {protection = .Pending}
	}
	if signedBy.verdict != .Check {
		security = directSignerSecurity(signedBy)
		return security.protection == .Pending ? strings.clone(message.content, allocator) : "",
			security
	}
	verified := common.verifyPlaintextDirectMessage(
		common.PlaintextDirectMessageFields {
			serverIdentityPublicKey = keys.serverIdentityPublicKey,
			senderUserID = message.senderId,
			recipientUserID = message.recipientId,
			clientMessageID = message.clientMessageId,
		},
		message.content,
		signedBy.key,
		message.signature,
		message.attachments[:],
	)
	if !verified {
		return "", {protection = .Hidden, failure = .BadSignature}
	}
	content = strings.clone(message.content, allocator)
	if signedBy.device.state == .Waiting {
		return content, {protection = .Pending, device = signedBy.device}
	}
	if files != nil {
		files.files = messageFilesFromPlain(message.attachments[:])
	}
	return content, {protection = .Signed, device = signedBy.device}
}

// What a message is whose signature was not looked at yet, or never will be (messageSignedBy).
directSignerSecurity :: proc(signedBy: MessageSignedBy) -> DirectMessageSecurity {
	if signedBy.verdict == .Refused {
		return {protection = .Hidden, failure = .Device}
	}
	return {protection = .Pending, device = signedBy.device}
}

// After openDirectMessageContent: asks the server for what a Pending message by a device or with a
// list that is not known here waits for, or settles it as Hidden when nothing more can come. One by
// a removed device is marked (messageDeviceSettle).
State_directSignerSettle :: proc(
	state: ^State,
	serverID, senderID: int,
	signer: common.MessageSigner,
	timestamp: string,
	isLive: bool,
	security: ^DirectMessageSecurity,
) {
	if security.protection == .Pending && security.device.state == .Waiting {
		if !State_messageSignerWaits(state, serverID, senderID, signer) {
			security^ = {
				protection = .Hidden,
				failure    = .Device,
			}
		}
		return
	}
	messageDeviceSettle(&security.device, timestamp, isLive)
}

// What an envelope that did not open is (#82): Failed ("could not be decrypted") only when
// openDirectMessage got past the signature, which verified, and the shape checks that follow
// it; Hidden for every error at or before them, since then nobody is known to have sent it.
directEnvelopeSecurity :: proc(err: common.E2EEError) -> DirectMessageSecurity {
	#partial switch err {
	case .NoWrapForRecipient, .UnknownWrapKey, .BadEphemeralKey, .BadWrap, .BadKeyCommitment,
	     .BadCiphertext, .BadPadding, .BadPlaintext:
		return {protection = .Failed, failure = .Envelope, envelopeError = err}
	}
	return {protection = .Hidden, failure = .Envelope, envelopeError = err}
}

// A cache entry for a borrowed message, opened with keys.
State_openDirectEntry :: proc(
	state: ^State,
	serverID: int,
	keys: DirectOpenKeys,
	message: common.StoredDirectMessage,
	isLive := false,
) -> DirectMessageEntry {
	withoutContent := message
	withoutContent.content = ""
	entry := DirectMessageEntry {
		message = StoredDirectMessage_clone(withoutContent),
		isLive  = isLive,
	}
	State_directOpenContent(state, serverID, keys, &entry, message)
	if entry.security.protection == .Encrypted {
		State_rememberName(state, serverID, .Direct, entry.senderId, entry.senderNickname)
		State_rememberName(state, serverID, .Direct, entry.recipientId, entry.recipientNickname)
	}
	// Protocol 30: the tombstone, or the latest edit once the message itself is shown.
	State_directEntrySettleEdits(state, serverID, &entry)
	return entry
}

// Sets entry's content, files and security: from the message cache (#85) when that has the
// message, and from message (entry's own, or what the server sent of it) otherwise.
@(private = "file")
State_directOpenContent :: proc(
	state: ^State,
	serverID: int,
	keys: DirectOpenKeys,
	entry: ^DirectMessageEntry,
	message: common.StoredDirectMessage,
) {
	defer {
		entry.earlierIdentity = State_messageSentEarlierIdentity(
			state,
			serverID,
			0,
			entry.senderId,
			entry.signedWith,
		)
		entry.isOwn = messageIsOwn(
			keys.ownUserID,
			keys.ownIdentityPublicKey,
			entry.senderId,
			entry.signedWith,
		)
	}
	if !message.deleted && State_messageCacheDirectEntry(state, serverID, entry) {
		return
	}
	files: MessageFilesResult
	opened: MessageCacheOpened
	defer MessageCacheOpened_wipe(&opened)
	content: string
	content, entry.security = openDirectMessageContent(
		keys,
		State_accountDevices(state, serverID, message.senderId),
		State_directIdentityFor(state, serverID, keys, message.recipientId),
		message,
		files = &files,
		openedOut = &opened,
	)
	State_directSignerSettle(
		state,
		serverID,
		message.senderId,
		message.signer,
		message.timestamp,
		entry.isLive,
		&entry.security,
	)
	#partial switch entry.security.protection {
	case .Hidden:
		wipeString(content)
		delete(content)
		content = ""
	case .Signed, .Encrypted, .Failed:
		isHeard := entry.security.protection != .Failed
		isEarly := false
		if !message.deleted {
			isEarly = State_messageWasChecked(
				state,
				serverID,
				message.senderId,
				{
					kind = .Direct,
					conversationID = directMessagePeerUserID(message, keys.ownUserID),
					clientMessageID = message.clientMessageId,
				},
				message.signer,
				message.timestamp,
				entry.isLive,
				entry.security.device,
				isHeard,
			)
		}
		if isHeard && !isEarly && entry.security.device.state == .Current {
			State_contactHeard(state, serverID, message.senderId, message.timestamp)
		}
	}
	wipeString(entry.content)
	delete(entry.content)
	entry.content = content
	MessageFiles_deinit(&entry.files)
	entry.files = files.files
	entry.filesChanged = files.changed
	entry.signedWith = opened.identityKey
	// #142: only what was opened from the page just now, against the keys that are pinned now. A
	// message from the cache opens with the keys kept with it, and says nothing about today's.
	State_pictureNoteOwnMessage(
		state,
		serverID,
		keys.ownUserID,
		message,
		entry.security.protection,
	)
	if !message.deleted {
		State_messageCacheDirectOpened(state, serverID, entry, opened)
	}
}

// Opens a conversation entry's newest message in place: lastContent becomes its preview.
State_openDirectPreview :: proc(
	state: ^State,
	serverID: int,
	keys: DirectOpenKeys,
	entry: ^DirectConversationEntry,
) {
	// A message this profile has seen before (#85): cheap, unless its conversation's file was not
	// read yet, and that waits until the message does not open without it.
	if State_messageCacheDirectPreview(state, serverID, entry, false) {
		State_directPreviewSettleEdits(state, serverID, keys, entry)
		return
	}
	selfUserID := keys.ownUserID
	recipientID := entry.peerUserId
	if entry.lastSenderId == entry.peerUserId {
		recipientID = selfUserID
	}
	message := common.StoredDirectMessage {
		id              = entry.lastMessageID,
		senderId        = entry.lastSenderId,
		recipientId     = recipientID,
		content         = entry.lastContent,
		clientMessageId = entry.lastClientMessageId,
		envelope        = entry.lastEnvelope,
		signature       = entry.lastSignature,
		attachments     = entry.lastAttachments,
		signer          = entry.lastSigner,
		ownWrap         = entry.lastOwnWrap,
	}
	opened: MessageFilesResult
	defer MessageFiles_deinit(&opened.files)
	content, security := openDirectMessageContent(
		keys,
		State_accountDevices(state, serverID, message.senderId),
		State_directIdentityFor(state, serverID, keys, message.recipientId),
		message,
		files = &opened,
	)
	State_directSignerSettle(
		state,
		serverID,
		message.senderId,
		message.signer,
		entry.lastTimestamp,
		false,
		&security,
	)
	if security.protection == .Hidden {
		wipeString(content)
		delete(content)
		content = ""
	}
	DirectConversationEntry_setFiles(entry, opened.files[:], opened.changed)
	if !entry.lastDeleted {
		State_pictureNoteOwnMessage(state, serverID, selfUserID, message, security.protection)
	}
	wipeString(entry.lastContent)
	delete(entry.lastContent)
	entry.lastContent = content
	entry.security = security
	if security.protection == .Failed || security.protection == .Hidden {
		State_messageCacheDirectPreview(state, serverID, entry, true)
	}
	// Protocol 30: the preview is the tombstone, or the latest edit when it verifies.
	State_directPreviewSettleEdits(state, serverID, keys, entry)
}

// What follows from a message just opened: an encrypted one marks the conversation encrypted,
// one that waits for a key asks for it (or, when no key can come, is settled at once).
State_directEntryOpened :: proc(
	state: ^State,
	serverID, peerUserID: int,
	security: DirectMessageSecurity,
) {
	#partial switch security.protection {
	case .Encrypted:
		State_directMarkEncrypted(state, serverID, peerUserID)
	case .Pending:
		if security.waitsCache {
			return
		}
		if security.device.state == .Waiting {
			return // Asked for when it was checked (State_messageSignerWaits)
		}
		info := State_e2eePeerKeyInfo(state, serverID, peerUserID)
		if info.state == .Unknown {
			ids := [1]int{peerUserID}
			State_e2eeRequestUserKeys(state, serverID, ids[:])
		} else if !info.hasPin {
			State_directReopenPending(state, serverID)
		}
	}
}

// Whether the conversation with peerUserID was ever encrypted (the no-downgrade flag).
State_directConversationEncrypted :: proc(state: ^State, serverID, peerUserID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	return index >= 0 && KeyStore_conversationEncrypted(state.e2ee[index].store, peerUserID)
}

State_directMarkEncrypted :: proc(state: ^State, serverID, peerUserID: int) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || peerUserID == State_selfUserID(state, serverID) {
		return
	}
	if KeyStore_markConversationEncrypted(&e2ee.store, peerUserID) {
		State_e2eeSaveStore(state, e2ee)
		State_directDeletesRecheck(state, serverID, peerUserID)
	}
}

// Opens every message still waiting for a key (after keys arrived). A message whose key can
// no longer come (the server has none and none was ever pinned) is settled: its signature
// cannot be checked, so it is Hidden.
State_directReopenPending :: proc(state: ^State, serverID: int) {
	cacheIndex := State_serverDirectCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	for conversationIndex in 0 ..< len(state.serverDirectCaches[cacheIndex].caches) {
		conversation := &state.serverDirectCaches[cacheIndex].caches[conversationIndex]
		peerUserID := conversation.peerUserID
		for entryIndex in 0 ..< len(conversation.messages) {
			entry := &conversation.messages[entryIndex]
			if !directMayOpenNow(entry.security) {
				continue
			}
			State_directOpenContent(state, serverID, keys, entry, entry.message)
			if entry.security.protection == .Pending &&
			   !entry.security.waitsCache &&
			   !State_directKeyMayArrive(state, serverID, peerUserID) {
				entry.security = DIRECT_SETTLED_WITHOUT_KEY
				wipeString(entry.content)
				delete(entry.content)
				entry.content = ""
			}
			if entry.security.protection == .Pending {
				continue
			}
			State_directEntrySettleEdits(state, serverID, entry)
			DirectConversationCache_checkReplay(conversation, entryIndex)
			State_directNote(state, .Opened, serverID, peerUserID, entry.id)
			if entry.security.protection == .Encrypted {
				State_directMarkEncrypted(state, serverID, peerUserID)
			}
		}
	}
	for &entry in state.serverDirectCaches[cacheIndex].conversations {
		if !directMayOpenNow(entry.security) {
			continue
		}
		State_openDirectPreview(state, serverID, keys, &entry)
		if entry.security.protection == .Pending &&
		   !entry.security.waitsCache &&
		   !State_directKeyMayArrive(state, serverID, entry.peerUserId) {
			wipeString(entry.lastContent)
			delete(entry.lastContent)
			entry.lastContent = ""
			entry.security = DIRECT_SETTLED_WITHOUT_KEY
		}
		if entry.security.protection == .Encrypted {
			State_directMarkEncrypted(state, serverID, entry.peerUserId)
		}
	}
}

// Whether a message may say more after keys or lists arrived: one that waits, and one by a device
// that nobody had heard of when it was settled.
@(private = "file")
directMayOpenNow :: proc(security: DirectMessageSecurity) -> bool {
	return(
		security.protection == .Pending ||
		(security.protection == .Hidden && security.failure == .Device) \
	)
}

// What a message is when its sender's key can never be checked: its signature cannot be
// verified, so it is not shown (#82).
DIRECT_SETTLED_WITHOUT_KEY :: DirectMessageSecurity {
	protection = .Hidden,
	failure    = .NoKey,
}

// Whether a pin for userID may still arrive: the client has none and has not heard from the
// server that there is no valid key.
State_directKeyMayArrive :: proc(state: ^State, serverID, userID: int) -> bool {
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	return info.hasPin || info.state == .Unknown
}

// After the key state of any user on serverID changed (keys fetched or pushed, a key trusted,
// a new session): opens what waited for a key, sends or gives back queued messages, and turns
// the plaintext switch off wherever encryption works again.
State_directKeysChanged :: proc(state: ^State, serverID: int) {
	State_earlyMessagesSettle(state)
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		state.e2ee[index].deletesDue = false
	}
	State_directReopenPending(state, serverID)
	State_messageSyncKeysChanged(state, serverID)
	State_directClearQueueStatus(state, serverID)
	State_messageIdentitiesChanged(state, serverID)
	State_directFlushQueued(state, serverID)
	State_directResealEdits(state, serverID)
	// Encrypted rooms (room_log.odin): verified logs are checked against the new pins, and
	// changes and creates that waited for a key go out.
	State_roomLogsPinsChanged(state, serverID)
	// Sender chains (room_chains.odin): distributions and key answers that waited for keys.
	State_roomChainsKeysChanged(state, serverID)
	// Plaintext room messages (room_signatures.odin) that waited for their senders' keys.
	State_roomMessagesKeysChanged(state, serverID)
	// Reports (message_reports.odin) that waited for their senders' keys.
	State_messageReportsKeysChanged(state, serverID)
	// Encrypted voice (voice_e2ee.odin): rotations and voice keys that waited for pins.
	State_voiceE2EEKeysChanged(state, serverID)
	cacheIndex := State_serverDirectCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	for &conversation in state.serverDirectCaches[cacheIndex].caches {
		if !conversation.fallbackOn && !conversation.fallbackConfirmOpen {
			continue
		}
		if State_e2eePeerKeyInfo(state, serverID, conversation.peerUserID).canEncrypt {
			conversation.fallbackOn = false
			conversation.fallbackConfirmOpen = false
		}
	}
}

// #285: when the open conversation's queued messages go out now, the refusal their key fetch got
// earlier no longer says anything, so it leaves the chat status, as for a message sent at once.
@(private = "file")
State_directClearQueueStatus :: proc(state: ^State, serverID: int) {
	cacheIndex := State_serverDirectCacheIndex(state^, serverID)
	peerUserID := state.selected_dm_peer_id
	if cacheIndex < 0 || state.selected_server_id != serverID || peerUserID <= 0 {
		return
	}
	cache := &state.serverDirectCaches[cacheIndex]
	index := ServerDirectCache_conversationCacheIndex(cache^, peerUserID)
	if index >= 0 &&
	   len(cache.caches[index].queued) > 0 &&
	   State_directKeyInfo(state, serverID, peerUserID).canEncrypt {
		State_clearChatStatus(state)
	}
}

// ── Sending ───────────────────────────────────────────────────────

// How a message to a peer goes out now (pure).
DirectSendMode :: enum u8 {
	Encrypt,
	Queue, // The peer's keys are still being fetched, or a device list of theirs, or this account's
	Plaintext, // Encryption is not possible and the user turned the switch on
	Blocked, // Encryption is not possible; the composer says why
}

// Whether a message waits in the queue: for the peer's key, or (protocol 50, #86) for a device list
// that says whether one of the peer's devices was removed, or after a removal for a new key.
directWaitsForPeer :: proc(info: E2EEPeerKeyInfo) -> bool {
	#partial switch info.blockReason {
	case .Pending, .AwaitingLists, .AwaitingNewKey:
		return true
	}
	return false
}

directSendMode :: proc(info: E2EEPeerKeyInfo, fallbackOn: bool) -> DirectSendMode {
	if info.canEncrypt {
		return .Encrypt
	}
	if directWaitsForPeer(info) {
		return .Queue
	}
	return fallbackOn ? .Plaintext : .Blocked
}

// Whether a message to peerUserID can be sent or queued now, by whichever way is on.
State_directCanSend :: proc(state: ^State, serverID, peerUserID: int) -> bool {
	conversation := ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		peerUserID,
	)
	info := State_directKeyInfo(state, serverID, peerUserID)
	return directSendMode(info, conversation.fallbackOn) != .Blocked
}

// Sends the draft of the conversation with peerUserID on serverID: encrypted when possible,
// queued while the peer's key is fetched, as a signed plaintext message only through the
// switch. The draft is cleared (and wiped) once the message went out or was queued; nothing
// is added to the transcript, which shows the message when the server echoes it.
//
// Protocol 27: attachments names finished uploads to this conversation (attachments.odin),
// sealed when the message is and signed when it is the plaintext fallback; with them the text
// may be empty. A queued message keeps its files (#136); they were uploaded sealed, since the
// conversation will be encrypted (State_attachmentShouldEncrypt).
State_sendDirectMessageTo :: proc(
	state: ^State,
	serverID, peerUserID: int,
	attachments: []common.AttachmentBlobID = nil,
) -> bool {
	if peerUserID <= 0 {
		State_setChatStatus(state, "No conversation selected")
		return false
	}
	if peerUserID == State_selfUserID(state, serverID) {
		State_setChatStatus(state, "Cannot send a direct message to yourself")
		return false
	}
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		State_setChatStatus(state, "No server transport selected")
		return false
	}
	// Somebody waits for the peer's key now: a pause after a failed fetch gets shorter (#285).
	State_e2eeRetrySooner(state, serverID)
	cache := State_serverDirectCache(state, serverID)
	conversation := ServerDirectCache_conversationCache(cache, peerUserID)
	content := normalizeTabs(string(conversation.draft[:]))
	defer {
		wipeString(content)
		delete(content)
	}
	if len(strings.trim_space(content)) == 0 {
		if len(attachments) == 0 {
			State_setChatStatus(state, "Cannot send an empty message")
			return false
		}
		wipeString(content)
		delete(content)
		content = strings.clone("")
	}
	if len(content) > common.CHAT_MESSAGE_MAX_BYTES {
		State_setChatStatus(state, "Message is too long")
		return false
	}

	info := State_directKeyInfo(state, serverID, peerUserID)
	switch directSendMode(info, conversation.fallbackOn) {
	case .Queue:
		// Refused now if it could never be sent sealed, rather than once the key is there.
		_, entries, attachError := State_attachmentsForMessage(
			state,
			serverID,
			0,
			peerUserID,
			attachments,
			sealed = true,
		)
		attachmentEntriesWipe(entries)
		if len(attachError) > 0 {
			State_setChatStatus(state, attachError)
			return false
		}
		queued := DirectQueuedMessage {
			content = strings.clone(content),
			files   = State_sentFiles(state, serverID, attachments),
		}
		append(&conversation.queued, queued)
		wipeBytes(conversation.draft[:])
		clear(&conversation.draft)
		State_clearChatStatus(state)
		State_directRequestKeys(state, serverID, peerUserID)
		State_directNote(state, .Queued, serverID, peerUserID, 0, len(attachments))
		return true
	case .Blocked:
		name := State_e2eeUserName(state, serverID, peerUserID)
		State_setChatStatus(state, e2eeKeyStateText(info, name))
	case .Encrypt, .Plaintext:
		sent, sendError := State_directSend(
			state,
			serverID,
			peerUserID,
			content,
			info,
			attachments,
		)
		if !sent {
			State_setChatStatus(state, sendError)
			return false
		}
		cache = State_serverDirectCache(state, serverID)
		conversation = ServerDirectCache_conversationCache(cache, peerUserID)
		wipeBytes(conversation.draft[:])
		clear(&conversation.draft)
		State_clearChatStatus(state)
		return true
	}
	return false
}

// Sends text that is not the conversation's draft, encrypted or not at all. True when it went out
// or waits for the person's key.
State_sendDirectText :: proc(
	state: ^State,
	serverID, peerUserID: int,
	text: string,
) -> (
	isSent: bool,
) {
	content := strings.trim_space(text)
	if len(content) == 0 ||
	   len(content) > common.CHAT_MESSAGE_MAX_BYTES ||
	   peerUserID <= 0 ||
	   peerUserID == State_selfUserID(state, serverID) ||
	   State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return false
	}
	info := State_directKeyInfo(state, serverID, peerUserID)
	switch directSendMode(info, false) {
	case .Queue:
		cache := State_serverDirectCache(state, serverID)
		conversation := ServerDirectCache_conversationCache(cache, peerUserID)
		append(&conversation.queued, DirectQueuedMessage{content = strings.clone(content)})
		State_directRequestKeys(state, serverID, peerUserID)
		State_directNote(state, .Queued, serverID, peerUserID, 0, 0)
		return true
	case .Encrypt:
		isSent, _ = State_directSend(state, serverID, peerUserID, content, info)
	case .Plaintext, .Blocked:
	}
	return isSent
}

// Seals (canEncrypt) or signs content and sends it. sendError (temp) says why it failed.
// attachments (protocol 27) go inside the seal, or are signed with the fallback. A message the
// server refused before for an outdated key (seal_refused.odin) keeps its clientMessageID, and
// seals says how often it was sealed.
State_directSend :: proc(
	state: ^State,
	serverID, peerUserID: int,
	content: string,
	info: E2EEPeerKeyInfo,
	attachments: []common.AttachmentBlobID = nil,
	clientMessageID := common.ClientMessageID{},
	seals := 0,
) -> (
	sent: bool,
	sendError: string,
) {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	selfUserID := State_selfUserID(state, serverID)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if transportIndex < 0 || selfUserID <= 0 || !storeOK {
		return false, NOT_CONNECTED_MESSAGE
	}
	signingKey, signingError := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signingError) > 0 {
		return false, signingError
	}
	send := DirectMessageSend {
		recipientUserID = peerUserID,
		clientMessageID = clientMessageID,
		signer          = common.MessageSigningKey_signer(signingKey),
	}
	if !common.clientMessageIDIsSet(clientMessageID) &&
	   !common.generateRandomBytes(send.clientMessageID[:]) {
		return false, "Could not prepare the message"
	}
	envelope: [common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	defer crypto.zero_explicit(&envelope, size_of(envelope))
	refs, entries, attachError := State_attachmentsForMessage(
		state,
		serverID,
		0,
		peerUserID,
		attachments,
		sealed = info.canEncrypt,
	)
	defer attachmentEntriesWipe(entries)
	if len(attachError) > 0 {
		return false, attachError
	}
	send.attachments = refs
	if info.canEncrypt {
		sealing, sealingOK := State_directRecipients(state, serverID, peerUserID)
		if !sealingOK {
			return false, "Could not encrypt the message"
		}
		send.leftOutKeys = DirectRecipients_leftOutPayload(&sealing)
		n, err := common.sealDirectMessage(
			common.DirectMessageAADFields {
				serverIdentityPublicKey = e2ee.store.serverPublicKey,
				senderUserID = selfUserID,
				recipientUserID = peerUserID,
				senderIdentityPublicKey = signingKey.accountKey,
				recipientIdentityPublicKey = info.identityPublicKey,
				clientMessageID = send.clientMessageID,
			},
			content,
			sealing.recipients[:],
			signingKey,
			envelope[:],
			entries,
		)
		if err != .None {
			return false, "Could not encrypt the message"
		}
		send.envelope = envelope[:n]
	} else {
		signature, signOK := common.signPlaintextDirectMessage(
			common.PlaintextDirectMessageFields {
				serverIdentityPublicKey = e2ee.store.serverPublicKey,
				senderUserID = selfUserID,
				recipientUserID = peerUserID,
				clientMessageID = send.clientMessageID,
			},
			content,
			signingKey,
			refs,
		)
		if !signOK {
			return false, "Could not sign the message"
		}
		send.content = content
		send.signature = signature
	}

	transport := &state.serverTransports[transportIndex]
	// The worker may replace lastError at any time, so copy it while holding the lock.
	ClientNetworkWorker_lock(state.networkWorker)
	sent = directMessageSendBridge(transport, send)
	if !sent {
		sendError = strings.clone(transport.lastError, context.temp_allocator)
	}
	ClientNetworkWorker_unlock(state.networkWorker)
	if !sent {
		if len(sendError) == 0 {
			sendError = "Failed to send direct message"
		}
		return false, sendError
	}
	State_noteSentMessage(
		state,
		serverID,
		0,
		peerUserID,
		send.clientMessageID,
		content,
		attachments,
		seals = info.canEncrypt ? seals + 1 : 0,
	)
	if info.canEncrypt {
		State_directMarkEncrypted(state, serverID, peerUserID)
	}
	return true, ""
}

// Sends the queued messages of every conversation on serverID whose peer can now be encrypted
// to, in order; gives them back to the draft when encryption turned out not to be possible
// (never as plaintext: the switch applies only to messages sent with it on).
State_directFlushQueued :: proc(state: ^State, serverID: int) {
	cacheIndex := State_serverDirectCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	for conversationIndex := 0;
	    conversationIndex < len(state.serverDirectCaches[cacheIndex].caches);
	    conversationIndex += 1 {
		conversation := &state.serverDirectCaches[cacheIndex].caches[conversationIndex]
		if len(conversation.queued) == 0 {
			continue
		}
		peerUserID := conversation.peerUserID
		info := State_directKeyInfo(state, serverID, peerUserID)
		switch directSendMode(info, false) {
		case .Queue:
			continue
		case .Encrypt:
			sentCount, sentFiles := 0, 0
			for sentCount < len(conversation.queued) {
				queued := conversation.queued[sentCount]
				blobIds := make(
					[]common.AttachmentBlobID,
					len(queued.files),
					context.temp_allocator,
				)
				for file, index in queued.files {
					blobIds[index] = file.blobId
				}
				sent, sendError := State_directSend(
					state,
					serverID,
					peerUserID,
					queued.content,
					info,
					blobIds,
					queued.clientMessageID,
					queued.seals,
				)
				conversation = &state.serverDirectCaches[cacheIndex].caches[conversationIndex]
				if !sent {
					State_setChatStatus(state, sendError)
					break
				}
				sentCount += 1
				sentFiles += len(blobIds)
			}
			for index in 0 ..< sentCount {
				DirectQueuedMessage_deinit(&conversation.queued[index])
			}
			remove_range(&conversation.queued, 0, sentCount)
			State_directNote(state, .QueueSent, serverID, peerUserID, sentCount, sentFiles)
			State_directRestoreQueued(state, serverID, conversation)
		case .Blocked, .Plaintext:
			State_directRestoreQueued(state, serverID, conversation)
			name := State_e2eeUserName(state, serverID, peerUserID)
			State_setChatStatus(state, e2eeKeyStateText(info, name))
		}
	}
}

// Puts what is still queued back into the draft (State_returnToDraft): the texts in front of
// what is typed, so nothing is lost, and the files among its chips.
@(private = "file")
State_directRestoreQueued :: proc(
	state: ^State,
	serverID: int,
	conversation: ^DirectConversationCache,
) {
	if len(conversation.queued) == 0 {
		return
	}
	returned := make([]ReturnedMessage, len(conversation.queued), context.temp_allocator)
	files := 0
	for message, index in conversation.queued {
		returned[index] = ReturnedMessage {
			content = message.content,
			files   = message.files[:],
		}
		files += len(message.files)
	}
	State_returnToDraft(state, serverID, 0, conversation.peerUserID, returned)
	for &message in conversation.queued {
		DirectQueuedMessage_deinit(&message)
	}
	clear(&conversation.queued)
	State_directNote(state, .QueueRefused, serverID, conversation.peerUserID, 0, files)
}

// After a new session: queued messages wait for keys again (the fetch died with the session), and
// so does the open conversation when its peer's key is not in memory (#259).
State_directRequestQueuedKeys :: proc(state: ^State, serverID: int) {
	cacheIndex := State_serverDirectCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	for conversation in state.serverDirectCaches[cacheIndex].caches {
		if len(conversation.queued) > 0 {
			State_directRequestKeys(state, serverID, conversation.peerUserID)
		}
	}
	State_directFetchOpenPeerKey(state, serverID)
	State_directKeysChanged(state, serverID)
}

// Fetches the open conversation's peer's bundle when encrypting to them waits for it, so the
// first message need not. Pending is a peer the client knows nothing about, also one who had no
// usable bundle until ServerUserKeyChanged said otherwise, and since #259 a pinned peer whose
// ML-KEM key is not in memory. A fetch that is under way is not repeated.
State_directFetchOpenPeerKey :: proc(state: ^State, serverID: int) {
	if state.selected_server_id != serverID || state.selected_dm_peer_id <= 0 {
		return
	}
	peerUserID := state.selected_dm_peer_id
	if State_directKeyInfo(state, serverID, peerUserID).blockReason == .Pending {
		State_directRequestKeys(state, serverID, peerUserID)
	}
}

// ── The plaintext fallback switch (design 4.6) ────────────────────

DirectFallbackResult :: enum u8 {
	Unavailable, // Encryption is possible, or not known yet: the switch is not offered
	NeedsConfirmation, // First time in this conversation: the confirmation is showing
	On,
	Off,
}

// Whether the switch is offered: only while encryption is not possible for a known reason.
directFallbackAvailable :: proc(info: E2EEPeerKeyInfo) -> bool {
	return !info.canEncrypt && !directWaitsForPeer(info)
}

// Turns the conversation's "Send without encryption" switch on or off. The first time in a
// conversation turning it on shows the confirmation instead.
State_setDirectFallback :: proc(
	state: ^State,
	serverID, peerUserID: int,
	on: bool,
) -> DirectFallbackResult {
	if peerUserID <= 0 || peerUserID == State_selfUserID(state, serverID) {
		return .Unavailable
	}
	conversation := ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		peerUserID,
	)
	if !on {
		conversation.fallbackOn = false
		conversation.fallbackConfirmOpen = false
		return .Off
	}
	if !directFallbackAvailable(State_e2eePeerKeyInfo(state, serverID, peerUserID)) {
		conversation.fallbackOn = false
		return .Unavailable
	}
	if !conversation.fallbackConfirmed {
		conversation.fallbackConfirmOpen = true
		return .NeedsConfirmation
	}
	conversation.fallbackOn = true
	return .On
}

// The confirmation's "Turn on": the switch goes on, and later times in this conversation (this
// run) need no confirmation.
State_confirmDirectFallback :: proc(state: ^State, serverID, peerUserID: int) -> bool {
	conversation := ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		peerUserID,
	)
	if !conversation.fallbackConfirmOpen ||
	   !directFallbackAvailable(State_e2eePeerKeyInfo(state, serverID, peerUserID)) {
		conversation.fallbackConfirmOpen = false
		return false
	}
	conversation.fallbackConfirmOpen = false
	conversation.fallbackConfirmed = true
	conversation.fallbackOn = true
	return true
}

State_cancelDirectFallback :: proc(state: ^State, serverID, peerUserID: int) {
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		cache := &state.serverDirectCaches[index]
		if conversationIndex := ServerDirectCache_conversationCacheIndex(cache^, peerUserID);
		   conversationIndex >= 0 {
			cache.caches[conversationIndex].fallbackConfirmOpen = false
		}
	}
}

// Closes the open conversation (selected_dm_peer_id back to 0): its plaintext switch turns off.
State_closeDirectConversation :: proc(state: ^State) {
	peerUserID := state.selected_dm_peer_id
	state.selected_dm_peer_id = 0
	if peerUserID == 0 {
		return
	}
	if index := State_serverDirectCacheIndex(state^, state.selected_server_id); index >= 0 {
		cache := &state.serverDirectCaches[index]
		if conversationIndex := ServerDirectCache_conversationCacheIndex(cache^, peerUserID);
		   conversationIndex >= 0 {
			cache.caches[conversationIndex].fallbackOn = false
			cache.caches[conversationIndex].fallbackConfirmOpen = false
		}
	}
}

// ── Notes for the headless harness ────────────────────────────────

// Changes that happen after the event that caused them (a message opened once its key arrived,
// queued messages sent or given back), recorded only while State.recordDirectNotes is set so
// the harness can print them. The GUI shows them through the view models instead.
DirectNoteKind :: enum u8 {
	Opened, // messageID was waiting for a key and is now opened or settled
	Queued, // A message was queued for the key
	QueueSent, // messageID holds how many queued messages went out
	QueueRefused, // Queued messages went back into the draft
}

DirectNote :: struct {
	kind:       DirectNoteKind,
	serverID:   int,
	peerUserID: int,
	messageID:  int,
	files:      int, // Queued, QueueSent, QueueRefused: how many files the messages carry
}

State_directNote :: proc(
	state: ^State,
	kind: DirectNoteKind,
	serverID, peerUserID, messageID: int,
	files := 0,
) {
	if state.recordDirectNotes {
		append(
			&state.directNotes,
			DirectNote {
				kind = kind,
				serverID = serverID,
				peerUserID = peerUserID,
				messageID = messageID,
				files = files,
			},
		)
	}
}
