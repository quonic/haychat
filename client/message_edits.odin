package client

import "../common"
import "core:crypto"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"

// Editing and deleting messages (protocol 30, #76, docs/plan/2026-11-19-message-edit-delete.md).
//
// The server keeps every edit and tombstone; history pages and live messages carry the latest
// edit (StoredChatMessage.lastEdit / StoredDirectMessage.lastEdit) and the count (D14), and
// ServerRoomMessageEdited, ServerRoomMessageDeleted and their DM twins arrive live. The client
// never trusts them on their own:
//
// - an edit is shown only once its signature verified against a device of the author's PINNED
//   account (this profile's own for itself; State_senderDevices, message_devices.odin), over this
//   server, the conversation, the author and the message's own client message ID, so the server can
//   neither forge one nor move it to another message. One that fails keeps the last good version on
//   screen and is marked (MessageEditStatus.Failed, "An edit could not be verified"); one whose
//   author is not pinned yet waits (Pending) and is checked again when keys change.
// - a sealed edit (#76 M2, an encrypted conversation) is opened like a new sealed message of
//   the same author: a room's on the author's chain (State_roomSealedEditOpen, room_chains.odin:
//   the verified log, the author's membership of the edit's epoch, the signature against the
//   pin before any key is looked for, then the chain key), a DM's envelope with this profile's
//   key against both pins (messageEditOpenDirect). Its plaintext must name the original
//   ("replaces" equal to the message's client message ID), carry no files, and be empty only
//   when the message has files (messageEditCheckOpened). One whose chain key or log has not
//   arrived waits (Pending) and is opened again when it does (State_roomChainsReopenPending).
//   Every failure is final for that edit and never retried (MessageEditView.checkedEditID).
// - a copy of an edit (the same client message ID as the version shown, an earlier edit in the
//   list, or the message itself; for a room also the same chain position) is a replay: Failed.
// - a tombstone always hides the content (D6). It reads "Message deleted" when its signature
//   verifies against the author's pin, and "Removed by the server" otherwise: a moderator's
//   delete, a missing signature or one that does not verify, and one by a device that the author
//   had removed (protocol 54): only the server says that it is from before.
// - the cached edit list (ClientFetchMessageEdits, fetched once per session on demand) is
//   checked edit by edit the same way; a sealed edit's opened text replaces its (empty)
//   content in the list.
//
// Sending: State_editRoomMessage, State_deleteRoomMessage, State_editDirectMessage,
// State_deleteDirectMessage and State_fetchMessageEdits sign with this device's key and go through
// messageChangeSendBridge (tests swap it under messageChangeSendBridgeTestMutex). Nothing changes
// locally until the server's notice arrives. A sealed room message's edit goes
// through the room's sender chain queue (State_roomChainsSendEdit: the next index of the
// current chain, distributed like a new message's), a sealed DM's as an envelope to the pinned
// keys (State_directSendEdit); deletes are signed everywhere, encrypted conversations included.

MESSAGE_DELETED_TEXT :: "Message deleted"
MESSAGE_REMOVED_BY_SERVER_TEXT :: "Removed by the server"
MESSAGE_EDIT_NOT_OPENED_MESSAGE :: "That message could not be opened, so it cannot be edited"
MESSAGE_EDIT_NOT_OWN_MESSAGE :: "You can only edit your own messages"
MESSAGE_DELETE_NOT_OWN_MESSAGE :: "You can only delete your own messages"
MESSAGE_DELETE_NOT_MODERATOR_MESSAGE :: "You may not delete other people's messages in this room"
MESSAGE_NOT_LOADED_MESSAGE :: "That message is not loaded"
MESSAGE_ALREADY_DELETED_TEXT :: "That message was deleted"

// What the client concluded about a message's latest edit.
MessageEditStatus :: enum u8 {
	None, // Never edited, or not looked at yet
	Verified, // shownContent is the latest edit, signed by the author
	// Waiting for the author's pin, or (a sealed edit) the room's log or the chain's key
	Pending,
	Failed, // The latest edit did not verify; shownContent is the last good version
}

// Why an edit Failed (MessageEditView.failure; None otherwise).
MessageEditFailure :: enum u8 {
	None,
	Signature, // Not signed by the author over this message (or unsigned)
	NoKey, // No identity key to check it with, and none can arrive
	Kind, // A plaintext edit of a sealed message or a sealed edit of a plaintext one (D11)
	Sealed, // The sealed edit did not decode, verify or open (sealedError)
	NotEdit, // A sealed plaintext without "replaces"
	Moved, // "replaces" names another message
	Attachments, // The edit carries files (D9)
	Empty, // Empty text, but the message has no files
	Replayed, // A copy of an earlier edit, or of a message
	Device, // Protocol 54: by a device that is not one of the author's, as far as anybody can tell
	NotMember, // Room: the author was not a member of the edit's epoch
	NotInLog, // Room: the member list did not have the device at the edit's epoch (protocol 55)
	BadIndex, // Room: the index is outside the chain
	LogFailed, // Room: the member log failed verification
}

MessageDeleteStatus :: enum u8 {
	None,
	Author, // Signed by the author (verified against the pin): "Message deleted"
	// No valid signature by a device of the author (D6), or not known yet: "Removed by the server"
	Server,
}

// The client's view of a message's edits and tombstone, kept on RoomMessageEntry and
// DirectMessageEntry next to the server's fields (editCount, lastEdit, deleted, deletion).
// shownContent and shownAt are owned; shownContent is wiped before it is freed. edits is the
// cached list (ClientFetchMessageEdits, oldest first) with editStatuses its verdicts, editFailures
// why each Failed one failed and editDevices what is said of who signed it; the four always have
// the same length.
//
// #76 M2: failure (and for a sealed edit sealedError) says why the latest edit Failed;
// checkedEditID is the edit status and failure are about, so a failure is never checked again;
// shownEditClientID is the shown edit's client message ID (a copy under another ID is a
// replay).
MessageEditView :: struct {
	shownContent:      string,
	shownAt:           string,
	shownEditID:       int,
	shownEditClientID: common.ClientMessageID,
	shownDevice:       MessageDeviceView, // Protocol 54: what the row says of who signed it
	status:            MessageEditStatus,
	failure:           MessageEditFailure,
	sealedError:       common.E2EEError,
	checkedEditID:     int,
	// The last edit that came as it was made, and not with a page, and the same for the delete
	// (messageDeviceSettle).
	liveEditID:        int,
	deletedLive:       bool,
	deleteStatus:      MessageDeleteStatus,
	// It is Author by the server's date alone: a device signed it that was known as removed then
	// (messageDeleteCheck).
	deletedByDate:     bool,
	// It is Server only until it is known whether the device that signed it was removed
	// (State_deleteIsEarly). Nothing is erased yet, but the server removed nothing either.
	deleteIsEarly:     bool,
	// #85: the author's signed delete was checked when the message cache was told of it, and the
	// server lists the message again.
	authorDeleteSeen:  bool,
	// D13: this message was counted unread live, so its delete may take the count back.
	countedUnread:     bool,
	edits:             [dynamic]common.MessageEdit,
	editStatuses:      [dynamic]MessageEditStatus,
	editFailures:      [dynamic]MessageEditFailure,
	editDevices:       [dynamic]MessageDeviceView,
	editsLoaded:       bool,
	editsLoading:      bool,
}

MessageEditView_clearEdits :: proc(view: ^MessageEditView) {
	for &edit in view.edits {
		wipeString(edit.content)
		common.MessageEdit_deinit(&edit)
	}
	delete(view.edits)
	view.edits = nil
	delete(view.editStatuses)
	view.editStatuses = nil
	delete(view.editFailures)
	view.editFailures = nil
	delete(view.editDevices)
	view.editDevices = nil
	view.editsLoaded = false
	view.editsLoading = false
}

MessageEditView_deinit :: proc(view: ^MessageEditView) {
	wipeString(view.shownContent)
	delete(view.shownContent)
	delete(view.shownAt)
	MessageEditView_clearEdits(view)
	view^ = {}
}

// Whether a tombstone is said to be the server's.
messageDeletedByServer :: proc(view: MessageEditView) -> bool {
	return view.deleteStatus != .Author && !view.deleteIsEarly
}

// The tombstone's text (D6).
messageDeletedText :: proc(view: MessageEditView) -> string {
	return messageDeletedByServer(view) ? MESSAGE_REMOVED_BY_SERVER_TEXT : MESSAGE_DELETED_TEXT
}

// ── Verification (pure) ──────────────────────────────────────────

// What an edit or delete of one message is checked against.
MessageChangeCheck :: struct {
	kind:                    common.MessageEditsKind,
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	conversationID:          int, // The room, or the direct message's recipient
	senderUserID:            int,
	original:                common.ClientMessageID,
	// What is known of the author's account and its devices (State_senderDevices), nil without a
	// pin. Borrowed.
	sender:                  Maybe(common.KnownDeviceLists),
	// A pin may still arrive (the bundle is being fetched).
	identityMayArrive:       bool,
	// The message itself is sealed: its edits must be sealed too (D11).
	sealed:                  bool,
	// The message cache keeps the conversation: an encrypted room, or a direct conversation that
	// was ever encrypted. Then a delete by a removed device is the server's word, whatever its date
	// (messageDeleteCheck); a tombstone does not even say whether what was deleted was sealed.
	isKept:                  bool,
	messageID:               int, // The message's, for the message cache
	liveEditID:              int, // MessageEditView's
	// #76 M2: the message has files, so an edit's text may be empty (D9).
	hasAttachments:          bool,
	// A sealed DM edit: the recipient's pinned identity key (own key when this profile is the
	// recipient), nil without one, and whether one may still arrive.
	recipientIdentity:       Maybe(common.IdentityPublicKeyBytes),
	recipientMayArrive:      bool,
	// A sealed room edit: the message's own chain position, which no edit may repeat.
	originalHeader:          common.RoomMessageHeader,
}

// One edit's verdict and, once Verified, its text (owned: MessageEditVerdict_wipe frees it).
MessageEditVerdict :: struct {
	status:      MessageEditStatus,
	failure:     MessageEditFailure,
	sealedError: common.E2EEError,
	content:     string,
	// A sealed room edit, once decoded: its chain position.
	header:      common.RoomMessageHeader,
	// Protocol 54: what is said of the device that signed it.
	device:      MessageDeviceView,
	// From the message cache: the time the edit had when it was first seen, Unix µs, or 0.
	firstTimeUS: i64,
}

MessageEditVerdict_wipe :: proc(verdict: ^MessageEditVerdict) {
	wipeString(verdict.content)
	delete(verdict.content)
	verdict.content = ""
}

@(private = "file")
messageEditFailed :: proc(
	failure: MessageEditFailure,
	sealedError := common.E2EEError.None,
) -> MessageEditVerdict {
	return {status = .Failed, failure = failure, sealedError = sealedError}
}

// One plaintext edit's verdict (pure). A sealed edit is Pending here: opening it needs the
// conversation's keys (State_messageEditVerdict). A plaintext edit of a sealed message (D11),
// one with the message's own ID, and an empty one of a message without files fail.
messageEditCheck :: proc(check: MessageChangeCheck, edit: common.MessageEdit) -> MessageEditStatus {
	return messageEditCheckPlain(check, edit).status
}

@(private = "file")
messageEditCheckPlain :: proc(
	check: MessageChangeCheck,
	edit: common.MessageEdit,
) -> MessageEditVerdict {
	if len(edit.sealed) > 0 {
		if !check.sealed {
			return messageEditFailed(.Kind)
		}
		return {status = .Pending}
	}
	if check.sealed {
		return messageEditFailed(.Kind)
	}
	if edit.signature == {} {
		return messageEditFailed(.Signature)
	}
	if edit.clientMessageId == check.original {
		return messageEditFailed(.Replayed)
	}
	if len(edit.content) == 0 && !check.hasAttachments {
		return messageEditFailed(.Empty)
	}
	account, hasAccount := check.sender.?
	if !hasAccount {
		if check.identityMayArrive {
			return {status = .Pending}
		}
		return messageEditFailed(.NoKey)
	}
	signedBy := messageSignedBy(account, edit.signer)
	if signedBy.verdict != .Check {
		return messageEditSignerVerdict(signedBy)
	}
	fields := common.MessageChangeFields {
		serverIdentityPublicKey = check.serverIdentityPublicKey,
		conversationID          = check.conversationID,
		senderUserID            = check.senderUserID,
		original                = check.original,
		edit                    = edit.clientMessageId,
	}
	verified := false
	if check.kind == .Room {
		verified = common.verifyRoomMessageEdit(
			fields,
			edit.content,
			signedBy.key,
			edit.signature,
		)
	} else {
		verified = common.verifyDirectMessageEdit(
			fields,
			edit.content,
			signedBy.key,
			edit.signature,
		)
	}
	if !verified {
		return messageEditFailed(.Signature)
	}
	if signedBy.device.state == .Waiting {
		return messageEditSignerVerdict(signedBy)
	}
	return {
		status = .Verified,
		content = strings.clone(edit.content),
		device = signedBy.device,
	}
}

// What an edit is that says nothing yet, or never will, because of the device that signed it.
// State_messageEditVerdict asks the server about one that waits.
messageEditSignerVerdict :: proc(signedBy: MessageSignedBy) -> MessageEditVerdict {
	if signedBy.verdict == .Refused {
		return messageEditFailed(.Device)
	}
	return {status = .Pending, device = signedBy.device}
}

// The checks an opened sealed edit's plaintext must pass (pure): it names the original, has no
// files, is empty only when the message has files, and is not under the message's own ID.
// Takes the plaintext's content into the verdict when it passes; the caller frees opened.
messageEditCheckOpened :: proc(
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	opened: ^common.SealedDirectMessagePlaintext,
) -> MessageEditVerdict {
	switch {
	case !opened.hasReplaces:
		return messageEditFailed(.NotEdit)
	case opened.replaces != check.original:
		return messageEditFailed(.Moved)
	case len(opened.attachments) > 0:
		return messageEditFailed(.Attachments)
	case len(opened.content) == 0 && !check.hasAttachments:
		return messageEditFailed(.Empty)
	case edit.clientMessageId == check.original:
		return messageEditFailed(.Replayed)
	}
	verdict := MessageEditVerdict {
		status  = .Verified,
		content = opened.content,
	}
	opened.content = ""
	return verdict
}

// Opens a sealed DM edit (pure): the envelope bound to the edit's client message ID and both
// pinned identity keys, signed by the author, opened with this profile's key pair. Pending
// while a pin may still arrive; every other failure is final.
messageEditOpenDirect :: proc(
	check: MessageChangeCheck,
	keys: DirectOpenKeys,
	edit: common.MessageEdit,
	openedOut: ^MessageCacheOpened = nil,
) -> MessageEditVerdict {
	account, hasSender := check.sender.?
	recipient, hasRecipient := check.recipientIdentity.?
	if !keys.ready || !hasSender || !hasRecipient {
		if (!hasSender && !check.identityMayArrive) ||
		   (!hasRecipient && !check.recipientMayArrive) {
			return messageEditFailed(.NoKey)
		}
		return {status = .Pending}
	}
	signedBy := messageSignedBy(account, edit.signer)
	if signedBy.verdict != .Check {
		return messageEditSignerVerdict(signedBy)
	}
	aadFields := common.DirectMessageAADFields {
		serverIdentityPublicKey    = keys.serverIdentityPublicKey,
		senderUserID               = check.senderUserID,
		recipientUserID            = check.conversationID,
		senderIdentityPublicKey    = account.accountKey,
		recipientIdentityPublicKey = recipient,
		clientMessageID            = edit.clientMessageId,
	}
	if signedBy.device.state == .Waiting {
		// Only what the account signed may make it wait for a list. The server hands out the
		// signed core, not the whole envelope.
		evidence, _ := common.directMessageEvidence(edit.sealed)
		verifyErr := common.verifyDirectMessageEvidence(evidence, aadFields, signedBy.key)
		if verifyErr != .None {
			return messageEditFailed(.Sealed, verifyErr)
		}
		return messageEditSignerVerdict(signedBy)
	}
	if !keys.hasOwnKeyPair {
		return messageEditFailed(.Sealed, .NoWrapForRecipient)
	}
	messageKey: common.MessageKey
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	opened, err := common.openDirectMessage(
		edit.sealed,
		aadFields,
		keys.ownUserID,
		keys.ownKeyPair,
		ownKEMKey = keys.ownKEMKey,
		disclosedKey = &messageKey,
		own = common.directMessageOwnWrap(edit.ownWrap),
		signer = signedBy.key,
		olderKeys = keys.olderKeys,
	)
	defer {
		wipeString(opened.content)
		common.SealedDirectMessagePlaintext_deinit(&opened)
	}
	if err != .None {
		return messageEditFailed(.Sealed, err)
	}
	if openedOut != nil {
		openedOut^ = {
			isSet                = true,
			messageKey           = messageKey,
			identityKey          = account.accountKey,
			recipientIdentityKey = recipient,
			signedBy             = signedBy.key,
		}
	}
	verdict := messageEditCheckOpened(check, edit, &opened)
	verdict.device = signedBy.device
	return verdict
}

// One edit's verdict with the keys it needs: a plaintext edit checked against the pin, a
// sealed DM edit opened with this profile's key, a sealed room edit opened on its chain. One of a
// sealed message comes from the message cache when that has it (#85), and goes there once it is
// verified.
State_messageEditVerdict :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	shown: ^MessageEditView = nil,
) -> (
	verdict: MessageEditVerdict,
) {
	if !check.sealed {
		verdict = messageEditCheckPlain(check, edit)
		State_messageEditSignerSettle(state, serverID, check, edit, &verdict)
		if !messageEditTakeShown(shown, edit, &verdict) {
			State_messageEditWasChecked(state, serverID, check, edit, verdict)
		}
		return
	}
	if cached, ok := State_messageCacheEdit(state, serverID, check, edit); ok {
		return cached
	}
	opened: MessageCacheOpened
	defer MessageCacheOpened_wipe(&opened)
	if len(edit.sealed) == 0 {
		verdict = messageEditCheckPlain(check, edit)
	} else if check.kind == .Room {
		verdict = State_roomSealedEditOpen(state, serverID, check, edit, &opened)
	} else {
		keys := State_directOpenKeys(state, serverID)
		defer DirectOpenKeys_wipe(&keys)
		verdict = messageEditOpenDirect(check, keys, edit, &opened)
	}
	State_messageEditSignerSettle(state, serverID, check, edit, &verdict)
	isShown := messageEditTakeShown(shown, edit, &verdict)
	State_messageCacheEditOpened(state, serverID, check, edit, opened, &verdict)
	if !isShown {
		State_messageEditWasChecked(state, serverID, check, edit, verdict)
	}
	return
}

// An edit that shown (nil for none) already shows was checked when it came, and what is said of its
// device was settled then. The server may give another text the same IDs: that is another edit.
messageEditTakeShown :: proc(
	shown: ^MessageEditView,
	edit: common.MessageEdit,
	verdict: ^MessageEditVerdict,
) -> bool {
	if shown == nil ||
	   shown.shownEditID <= 0 || // It shows none
	   verdict.status != .Verified ||
	   shown.shownEditID != edit.id ||
	   shown.shownEditClientID != edit.clientMessageId ||
	   shown.shownContent != verdict.content {
		return false
	}
	verdict.device = shown.shownDevice
	return true
}

// The other account of a direct message, whose sender and recipient check has.
messageChangePeerUserID :: proc(state: ^State, serverID: int, check: MessageChangeCheck) -> int {
	isOwn := check.senderUserID == State_selfUserID(state, serverID)
	return isOwn ? check.conversationID : check.senderUserID
}

@(private = "file")
State_messageEditWasChecked :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	verdict: MessageEditVerdict,
) {
	if verdict.status != .Verified {
		return
	}
	isRoom := check.kind == .Room
	State_messageWasChecked(
		state,
		serverID,
		check.senderUserID,
		{
			kind = isRoom ? .Room : .Direct,
			conversationID = isRoom \
			? check.conversationID \
			: messageChangePeerUserID(state, serverID, check),
			clientMessageID = edit.clientMessageId,
			isEdit = true,
		},
		edit.signer,
		edit.timestamp,
		edit.id == check.liveEditID,
		verdict.device,
	)
}

// Asks the server for what a Pending edit by a device or with a list that is not known here waits
// for, or fails it when nothing more can come. One by a removed device is marked
// (messageDeviceSettle).
@(private = "file")
State_messageEditSignerSettle :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	verdict: ^MessageEditVerdict,
) {
	if verdict.status == .Pending && verdict.device.state == .Waiting {
		// In an encrypted room the member log says whether it can still come
		// (State_roomSealedEditOpen).
		if !(check.sealed && check.kind == .Room) &&
		   !State_messageSignerWaits(state, serverID, check.senderUserID, edit.signer) {
			verdict^ = messageEditFailed(.Device)
		}
		return
	}
	messageDeviceSettle(&verdict.device, edit.timestamp, edit.id == check.liveEditID)
}

// Whether edit repeats one of earlier (the same client message ID, or for a sealed room edit
// the same chain position as one of their headers).
@(private = "file")
messageEditRepeats :: proc(
	edit: common.MessageEdit,
	header: common.RoomMessageHeader,
	earlier: []common.MessageEdit,
	earlierHeaders: []common.RoomMessageHeader,
) -> bool {
	for other, index in earlier {
		if other.clientMessageId == edit.clientMessageId {
			return true
		}
		if index < len(earlierHeaders) &&
		   header.chainID != {} &&
		   earlierHeaders[index] == header {
			return true
		}
	}
	return false
}

// Applies the server's latest edit to view: a verified one replaces what is shown, a failed one
// keeps the last good version, a pending one waits. A failure is final: the same edit is never
// checked again.
State_messageEditViewApply :: proc(
	state: ^State,
	serverID: int,
	view: ^MessageEditView,
	check: MessageChangeCheck,
	lastEdit: common.MessageEdit,
) {
	if !common.messageEditIsSet(lastEdit) {
		return
	}
	if lastEdit.id == view.checkedEditID && view.status != .Pending {
		return
	}
	verdict := State_messageEditVerdict(state, serverID, check, lastEdit)
	defer MessageEditVerdict_wipe(&verdict)
	messageEditViewTake(view, check, lastEdit, &verdict)
}

// messageEditViewApply with a verdict already reached (pure but for allocation): records it,
// marks a copy of the shown edit or of the message's position a replay, and shows a verified
// edit. Takes verdict.content.
messageEditViewTake :: proc(
	view: ^MessageEditView,
	check: MessageChangeCheck,
	lastEdit: common.MessageEdit,
	verdict: ^MessageEditVerdict,
) {
	if verdict.status == .Verified {
		replayed :=
			(view.shownEditID > 0 &&
				lastEdit.id != view.shownEditID &&
				lastEdit.clientMessageId == view.shownEditClientID) ||
			(verdict.header.chainID != {} && verdict.header == check.originalHeader)
		if replayed {
			MessageEditVerdict_wipe(verdict)
			verdict^ = messageEditFailed(.Replayed)
		}
	}
	view.status = verdict.status
	view.failure = verdict.failure
	view.sealedError = verdict.sealedError
	view.checkedEditID = lastEdit.id
	if verdict.status != .Verified {
		return
	}
	wipeString(view.shownContent)
	delete(view.shownContent)
	delete(view.shownAt)
	view.shownContent = verdict.content
	verdict.content = ""
	view.shownAt = strings.clone(lastEdit.timestamp)
	messageCacheKeepTime(&view.shownAt, verdict.firstTimeUS)
	view.shownEditID = lastEdit.id
	view.shownEditClientID = lastEdit.clientMessageId
	view.shownDevice = verdict.device
}

// Checks every edit of a loaded list that has no final verdict yet (None or Pending), oldest
// first: a sealed one's opened text replaces its content in the list, and a copy of an earlier
// edit (or of the message's own position) fails as a replay.
State_messageEditListCheck :: proc(
	state: ^State,
	serverID: int,
	view: ^MessageEditView,
	check: MessageChangeCheck,
) {
	if !view.editsLoaded && len(view.edits) == 0 {
		return
	}
	headers := make([]common.RoomMessageHeader, len(view.edits), context.temp_allocator)
	for &edit, index in view.edits {
		if len(edit.sealed) > 0 && check.kind == .Room {
			if decoded, err := common.decodeSealedRoomMessage(edit.sealed); err == .None {
				headers[index] = decoded.header
			}
		}
		status := view.editStatuses[index]
		if status == .Verified || status == .Failed {
			continue
		}
		verdict := State_messageEditVerdict(state, serverID, check, edit, shown = view)
		defer MessageEditVerdict_wipe(&verdict)
		if verdict.status == .Verified &&
		   (messageEditRepeats(edit, headers[index], view.edits[:index], headers[:index]) ||
				   (headers[index].chainID != {} && headers[index] == check.originalHeader)) {
			MessageEditVerdict_wipe(&verdict)
			verdict = messageEditFailed(.Replayed)
		}
		view.editStatuses[index] = verdict.status
		view.editFailures[index] = verdict.failure
		view.editDevices[index] = verdict.device
		messageCacheKeepTime(&edit.timestamp, verdict.firstTimeUS)
		if verdict.status == .Verified && check.sealed {
			wipeString(edit.content)
			delete(edit.content)
			edit.content = verdict.content
			verdict.content = ""
		}
	}
}

// A key backup's messages came into the cache, and an edit that could not be read may be among
// them: it is checked once more. What failed for another reason fails again.
MessageEditView_retryFailed :: proc(view: ^MessageEditView) {
	if view.status == .Failed {
		view.status = .Pending
	}
	for &status in view.editStatuses {
		status = .None if status == .Failed else status
	}
}

// Whether a view still has an edit waiting (the latest or one of the list).
messageEditViewHasPending :: proc(view: MessageEditView) -> bool {
	if view.status == .Pending {
		return true
	}
	for status in view.editStatuses {
		if status == .Pending || status == .None {
			return true
		}
	}
	return false
}

// A tombstone's verdict (D6): Author only for a signature that verifies against the pin, by a
// device that may delete the author's messages now, as far as this profile knows
// (messageDeleteKey), or that might when the server says it did, in a conversation that the
// message cache does not keep. isLive: it came as it was made, and not with a page. signedBy says
// whether a list or the device itself is still missing here.
messageDeleteCheck :: proc(
	check: MessageChangeCheck,
	deletion: common.MessageDeletion,
	isLive := false,
) -> (
	status: MessageDeleteStatus,
	signedBy: MessageSignedBy,
) {
	account, hasAccount := check.sender.?
	if deletion.signature == {} || !hasAccount {
		return .Server, {}
	}
	signedBy = messageSignedBy(account, deletion.signer)
	messageDeviceSettle(&signedBy.device, deletion.deletedAt, isLive)
	if signedBy.verdict != .Check {
		return .Server, signedBy
	}
	fields := common.MessageChangeFields {
		serverIdentityPublicKey = check.serverIdentityPublicKey,
		conversationID          = check.conversationID,
		senderUserID            = check.senderUserID,
		original                = check.original,
	}
	verified := false
	if check.kind == .Room {
		verified = common.verifyRoomMessageDelete(fields, signedBy.key, deletion.signature)
	} else {
		verified = common.verifyDirectMessageDelete(fields, signedBy.key, deletion.signature)
	}
	if !verified {
		return .Server, {verdict = .Refused}
	}
	isAuthors := messageDeleteKey(signedBy) != nil
	if signedBy.device.state == .Removed && !check.sealed && !check.isKept {
		isAuthors = signedBy.device.timing == .Before
	}
	return isAuthors ? .Author : .Server, signedBy
}

// The key that a delete must be signed by to erase a message from the message cache, or nil when
// it is the server's word. A device that was removed, whatever its date, or that names a list which
// is not here, may no longer have been the author's.
messageDeleteKey :: proc(signedBy: MessageSignedBy) -> Maybe(common.VerifyingKey) {
	if signedBy.verdict != .Check {
		return nil
	}
	#partial switch signedBy.device.state {
	case .Current, .AccountKeyRemoved:
		return signedBy.key
	}
	return nil
}

// messageDeleteCheck, asking the server for the device or the list that is missing here. waits: its
// answer may still make the delete the author's. While it may also say that the device was removed,
// the delete is the server's word, and isEarly (early_messages.odin).
State_messageDeleteVerdict :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	deletion: common.MessageDeletion,
	isLive: bool,
) -> (
	status: MessageDeleteStatus,
	key: Maybe(common.VerifyingKey),
	waits, isEarly: bool,
) {
	signedBy: MessageSignedBy
	status, signedBy = messageDeleteCheck(check, deletion, isLive)
	if signedBy.device.state == .Waiting {
		waits = State_messageSignerWaits(state, serverID, check.senderUserID, deletion.signer)
	}
	isRoom := check.kind == .Room
	ref := EarlyDeleteRef {
		kind           = isRoom ? .Room : .Direct,
		conversationID = isRoom \
		? check.conversationID \
		: messageChangePeerUserID(state, serverID, check),
		messageID      = check.messageID,
	}
	if State_deleteIsEarly(state, serverID, check.senderUserID, ref, signedBy) {
		return .Server, nil, true, true
	}
	return status, messageDeleteKey(signedBy), waits, false
}

// Whether a tombstone that read as the server's turns out to be the author's: only then does the
// message cache hear of it again. Otherwise only what is said of it may be another now.
@(private = "file")
State_messageDeleteIsAuthors :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	deletion: common.MessageDeletion,
	view: ^MessageEditView,
) -> bool {
	status, _, _, isEarly := State_messageDeleteVerdict(
		state,
		serverID,
		check,
		deletion,
		view.deletedLive,
	)
	view.deleteIsEarly = isEarly
	return status == .Author
}

// ── State: checking cached entries ───────────────────────────────

// The account key that this computer goes by for a message's sender (State_senderDevices).
State_messageSenderIdentity :: proc(
	state: ^State,
	serverID, roomID, senderID: int,
) -> Maybe(common.IdentityPublicKeyBytes) {
	if known, ok := State_senderDevices(state, serverID, roomID, senderID).?; ok {
		return known.accountKey
	}
	return nil
}

@(private = "file")
State_roomMessageCheck :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: RoomMessageEntry,
) -> MessageChangeCheck {
	keys := State_directCheckKeys(state, serverID)
	isEncrypted := State_roomIsEncrypted(state, serverID, roomID)
	return MessageChangeCheck {
		kind = .Room,
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		conversationID = roomID,
		senderUserID = entry.senderId,
		original = entry.clientMessageId,
		sender = State_senderDevices(state, serverID, roomID, entry.senderId),
		identityMayArrive = State_directKeyMayArrive(state, serverID, entry.senderId),
		sealed = len(entry.sealed) > 0 || isEncrypted,
		isKept = isEncrypted,
		messageID = entry.id,
		liveEditID = entry.edit.liveEditID,
		hasAttachments = len(entry.attachments) > 0,
		originalHeader = entry.security.header,
	}
}

@(private = "file")
State_directMessageCheck :: proc(
	state: ^State,
	serverID: int,
	entry: DirectMessageEntry,
) -> MessageChangeCheck {
	keys := State_directCheckKeys(state, serverID)
	peerUserID := directMessagePeerUserID(entry.message, State_selfUserID(state, serverID))
	return MessageChangeCheck {
		kind = .Direct,
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		conversationID = entry.recipientId,
		senderUserID = entry.senderId,
		original = entry.clientMessageId,
		sender = State_accountDevices(state, serverID, entry.senderId),
		identityMayArrive = State_directKeyMayArrive(state, serverID, entry.senderId),
		sealed = len(entry.envelope) > 0 || entry.security.protection == .Encrypted,
		isKept = State_directConversationEncrypted(state, serverID, peerUserID),
		messageID = entry.id,
		liveEditID = entry.edit.liveEditID,
		hasAttachments = len(entry.attachments) > 0,
		recipientIdentity = State_directIdentityFor(state, serverID, keys, entry.recipientId),
		recipientMayArrive = State_directKeyMayArrive(state, serverID, entry.recipientId),
	}
}

// The conversation with peerUserID was not encrypted until now: from here on the server's date does
// not make a removed device's delete the author's there, as after a restart (messageDeleteCheck).
// What was judged before this profile heard of the removal stays.
State_directDeletesRecheck :: proc(state: ^State, serverID, peerUserID: int) {
	cacheIndex := State_serverDirectCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	for &conversation in state.serverDirectCaches[cacheIndex].caches {
		if conversation.peerUserID != peerUserID {
			continue
		}
		for &entry in conversation.messages {
			if entry.deleted && entry.edit.deletedByDate {
				entry.edit.deleteStatus, entry.edit.deletedByDate = .Server, false
			}
		}
	}
}

// Erases a deleted room message's content in place (D7): text, sealed bytes, signature, files
// and edits. The ID, sender, time and client message ID stay.
roomEntryTombstone :: proc(entry: ^RoomMessageEntry) {
	wipeString(entry.content)
	delete(entry.content)
	entry.content = ""
	if len(entry.sealed) > 0 {
		delete(entry.sealed)
		entry.sealed = nil
	}
	entry.signature = {}
	entry.signer = {}
	common.AttachmentRefs_deinit(&entry.attachments)
	MessageFiles_deinit(&entry.files)
	entry.filesChanged = false
	common.MessageEdit_deinit(&entry.lastEdit)
	entry.editCount = 0
	MessageEditView_clearForTombstone(&entry.edit)
}

directEntryTombstone :: proc(entry: ^DirectMessageEntry) {
	wipeString(entry.content)
	delete(entry.content)
	entry.content = ""
	if len(entry.envelope) > 0 {
		delete(entry.envelope)
		entry.envelope = nil
	}
	delete(entry.ownWrap)
	entry.ownWrap = nil
	entry.signature = {}
	entry.signer = {}
	common.AttachmentRefs_deinit(&entry.attachments)
	MessageFiles_deinit(&entry.files)
	entry.filesChanged = false
	common.MessageEdit_deinit(&entry.lastEdit)
	entry.editCount = 0
	MessageEditView_clearForTombstone(&entry.edit)
}

// Frees the edits; what says something about the delete stays.
@(private = "file")
MessageEditView_clearForTombstone :: proc(view: ^MessageEditView) {
	kept := MessageEditView {
		countedUnread    = view.countedUnread,
		deletedLive      = view.deletedLive,
		deleteStatus     = view.deleteStatus,
		deletedByDate    = view.deletedByDate,
		deleteIsEarly    = view.deleteIsEarly,
		authorDeleteSeen = view.authorDeleteSeen,
	}
	MessageEditView_deinit(view)
	view^ = kept
}

// Settles a cached room message's tombstone, or its latest edit once the message itself is
// shown. Called after every open (State_roomOpenEntry) and when keys change.
State_roomEntrySettleEdits :: proc(state: ^State, serverID, roomID: int, entry: ^RoomMessageEntry) {
	if entry.deleted {
		check := State_roomMessageCheck(state, serverID, roomID, entry^)
		roomEntryTombstone(entry)
		eraser: Maybe(common.VerifyingKey)
		entry.edit.deleteStatus, eraser, _, entry.edit.deleteIsEarly = State_messageDeleteVerdict(
			state,
			serverID,
			check,
			entry.deletion,
			entry.edit.deletedLive,
		)
		entry.edit.deletedByDate = entry.edit.deleteStatus == .Author && eraser == nil
		if entry.edit.authorDeleteSeen {
			entry.edit.deleteStatus, entry.edit.deletedByDate = .Author, false
			entry.edit.deleteIsEarly = false
		}
		remove := MessageCacheRemove {
			senderUserID    = entry.senderId,
			messageID       = entry.id,
			clientMessageID = entry.clientMessageId,
			signature       = entry.deletion.signature,
			signedBy        = eraser,
		}
		State_messageCacheRemove(state, serverID, .Room, roomID, remove)
		return
	}
	#partial switch entry.security.protection {
	case .Plain, .Encrypted:
	case:
		return
	}
	check := State_roomMessageCheck(state, serverID, roomID, entry^)
	if common.messageEditIsSet(entry.lastEdit) {
		before := entry.edit.status
		State_messageEditViewApply(state, serverID, &entry.edit, check, entry.lastEdit)
		if messageEditSettled(before, entry.edit.status) {
			State_messageEditNote(state, {.Room, serverID, roomID, entry.id})
		}
	}
	State_messageEditListCheck(state, serverID, &entry.edit, check)
}

State_directEntrySettleEdits :: proc(state: ^State, serverID: int, entry: ^DirectMessageEntry) {
	if entry.deleted {
		check := State_directMessageCheck(state, serverID, entry^)
		directEntryTombstone(entry)
		eraser: Maybe(common.VerifyingKey)
		entry.edit.deleteStatus, eraser, _, entry.edit.deleteIsEarly = State_messageDeleteVerdict(
			state,
			serverID,
			check,
			entry.deletion,
			entry.edit.deletedLive,
		)
		entry.edit.deletedByDate = entry.edit.deleteStatus == .Author && eraser == nil
		if entry.edit.authorDeleteSeen {
			entry.edit.deleteStatus, entry.edit.deletedByDate = .Author, false
			entry.edit.deleteIsEarly = false
		}
		peerUserID := directMessagePeerUserID(entry.message, State_selfUserID(state, serverID))
		remove := MessageCacheRemove {
			senderUserID    = entry.senderId,
			messageID       = entry.id,
			clientMessageID = entry.clientMessageId,
			signature       = entry.deletion.signature,
			signedBy        = eraser,
		}
		State_messageCacheRemove(state, serverID, .Direct, peerUserID, remove)
		return
	}
	#partial switch entry.security.protection {
	case .Signed, .Encrypted:
	case:
		return
	}
	check := State_directMessageCheck(state, serverID, entry^)
	if common.messageEditIsSet(entry.lastEdit) {
		before := entry.edit.status
		State_messageEditViewApply(state, serverID, &entry.edit, check, entry.lastEdit)
		if messageEditSettled(before, entry.edit.status) {
			peerUserID := directMessagePeerUserID(
				entry.message,
				State_selfUserID(state, serverID),
			)
			State_messageEditNote(state, {.Direct, serverID, peerUserID, entry.id})
		}
	}
	State_messageEditListCheck(state, serverID, &entry.edit, check)
}

// The message cache's file was read after the entry's edits were checked: what is said of their
// devices is what the file remembers, if it has them from an earlier run.
State_roomEntryEditsRemembered :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: ^RoomMessageEntry,
) {
	if messageEditViewHasDevices(entry.edit) {
		check := State_roomMessageCheck(state, serverID, roomID, entry^)
		State_messageEditsRemembered(state, serverID, check, &entry.edit)
	}
}

State_directEntryEditsRemembered :: proc(
	state: ^State,
	serverID: int,
	entry: ^DirectMessageEntry,
) {
	if messageEditViewHasDevices(entry.edit) {
		check := State_directMessageCheck(state, serverID, entry^)
		State_messageEditsRemembered(state, serverID, check, &entry.edit)
	}
}

@(private = "file")
messageEditViewHasDevices :: proc(view: MessageEditView) -> bool {
	return view.shownEditID > 0 || len(view.edits) > 0
}

@(private = "file")
State_messageEditsRemembered :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	view: ^MessageEditView,
) {
	if view.shownEditID > 0 {
		State_messageCacheEditDevice(
			state,
			serverID,
			check,
			view.shownEditID,
			view.shownEditClientID,
			&view.shownDevice,
		)
	}
	for edit, index in view.edits {
		if view.editStatuses[index] == .Verified {
			State_messageCacheEditDevice(
				state,
				serverID,
				check,
				edit.id,
				edit.clientMessageId,
				&view.editDevices[index],
			)
		}
	}
}

// Whether an entry's verdicts may change when keys arrive: an edit waiting for the author's
// pin (or a sealed one for its keys), or a signed tombstone read as the server's for want of
// one.
@(private = "file")
messageEditViewWaits :: proc(view: MessageEditView, deleted: bool, signed: bool) -> bool {
	if deleted {
		return signed && view.deleteStatus == .Server
	}
	return messageEditViewHasPending(view)
}

// Keys changed on serverID: checks again every edit and signed tombstone that waited for one.
State_messageEditsKeysChanged :: proc(state: ^State, serverID: int) {
	if cacheIndex := State_serverRoomCacheIndex(state^, serverID); cacheIndex >= 0 {
		for &roomCache in state.server_room_caches[cacheIndex].roomCaches {
			for &entry in roomCache.messages {
				hasDeleteSignature := entry.deletion.signature != {}
				if !messageEditViewWaits(entry.edit, entry.deleted, hasDeleteSignature) {
					continue
				}
				check := State_roomMessageCheck(state, serverID, roomCache.roomID, entry)
				if !entry.deleted ||
				   State_messageDeleteIsAuthors(
						   state,
						   serverID,
						   check,
						   entry.deletion,
						   &entry.edit,
					   ) {
					State_roomEntrySettleEdits(state, serverID, roomCache.roomID, &entry)
				}
			}
		}
	}
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		for &conversation in state.serverDirectCaches[index].caches {
			for &entry in conversation.messages {
				hasDeleteSignature := entry.deletion.signature != {}
				if !messageEditViewWaits(entry.edit, entry.deleted, hasDeleteSignature) {
					continue
				}
				check := State_directMessageCheck(state, serverID, entry)
				if !entry.deleted ||
				   State_messageDeleteIsAuthors(
						   state,
						   serverID,
						   check,
						   entry.deletion,
						   &entry.edit,
					   ) {
					State_directEntrySettleEdits(state, serverID, &entry)
				}
			}
		}
	}
}

// A history page brought a message already cached: the server is the source of truth for its
// latest edit, count and tombstone (an edit or delete this session missed).
State_roomEntryMergeServer :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: ^RoomMessageEntry,
	message: common.StoredChatMessage,
) {
	if entry.deleted {
		return
	}
	if message.deleted {
		entry.deleted = true
		common.MessageDeletion_deinit(&entry.deletion)
		entry.deletion = common.MessageDeletion_clone(message.deletion)
		State_roomEntrySettleEdits(state, serverID, roomID, entry)
		return
	}
	if message.editCount > entry.editCount && common.messageEditIsSet(message.lastEdit) {
		common.MessageEdit_deinit(&entry.lastEdit)
		entry.lastEdit = common.MessageEdit_clone(message.lastEdit)
		entry.editCount = message.editCount
		State_roomEntrySettleEdits(state, serverID, roomID, entry)
	}
}

State_directEntryMergeServer :: proc(
	state: ^State,
	serverID: int,
	entry: ^DirectMessageEntry,
	message: common.StoredDirectMessage,
) {
	if entry.deleted {
		return
	}
	if message.deleted {
		entry.deleted = true
		common.MessageDeletion_deinit(&entry.deletion)
		entry.deletion = common.MessageDeletion_clone(message.deletion)
		State_directEntrySettleEdits(state, serverID, entry)
		return
	}
	if message.editCount > entry.editCount && common.messageEditIsSet(message.lastEdit) {
		common.MessageEdit_deinit(&entry.lastEdit)
		entry.lastEdit = common.MessageEdit_clone(message.lastEdit)
		entry.editCount = message.editCount
		State_directEntrySettleEdits(state, serverID, entry)
	}
}

// The cached room entry messageID, or nil.
State_roomMessageEntry :: proc(
	state: ^State,
	serverID, roomID, messageID: int,
) -> ^RoomMessageEntry {
	cacheIndex := State_serverRoomCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return nil
	}
	serverCache := &state.server_room_caches[cacheIndex]
	roomIndex := ServerRoomCache_roomCacheIndex(serverCache^, roomID)
	if roomIndex < 0 {
		return nil
	}
	for &entry in serverCache.roomCaches[roomIndex].messages {
		if entry.id == messageID {
			return &entry
		}
	}
	return nil
}

// The cached direct message messageID of the conversation with peerUserID, or nil.
State_directMessageEntry :: proc(
	state: ^State,
	serverID, peerUserID, messageID: int,
) -> ^DirectMessageEntry {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	cache := &state.serverDirectCaches[index]
	conversationIndex := ServerDirectCache_conversationCacheIndex(cache^, peerUserID)
	if conversationIndex < 0 {
		return nil
	}
	return DirectConversationCache_entry(&cache.caches[conversationIndex], messageID)
}

// ── Notes for the headless harness ───────────────────────────────

// A message whose latest edit waited (Pending) and is now Verified or Failed (#156), whatever
// settled it: a chain key, the room's log or the author's pin. Recorded only while
// State.recordMessageEditNotes is set, so the harness can print message_edited again; the GUI
// shows it through the view models. An edit that a later one replaced while it waited is not
// checked any more and leaves no note of its own.
MessageEditNote :: struct {
	kind:           common.MessageEditsKind,
	serverID:       int,
	conversationID: int, // The room, or the direct conversation's peer
	messageID:      int,
}

messageEditSettled :: proc(before, after: MessageEditStatus) -> bool {
	return before == .Pending && (after == .Verified || after == .Failed)
}

@(private = "file")
State_messageEditNote :: proc(state: ^State, note: MessageEditNote) {
	if state.recordMessageEditNotes {
		append(&state.messageEditNotes, note)
	}
}

// ── State: live notices ──────────────────────────────────────────

// ServerRoomMessageEdited / ServerDirectMessageEdited: takes event.messageEdit. A message
// this session has not loaded is left to its next history page.
State_messageEdited :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	edit := event.messageEdit
	event.messageEdit = {}
	defer {
		wipeString(edit.content)
		common.MessageEdit_deinit(&edit)
	}
	if event.editKind == .Room {
		// #76 M2: a sealed edit this session sent leaves the chain's in-flight list.
		State_roomChainsMessageEchoed(
			state,
			event.serverID,
			event.roomID,
			event.senderID,
			edit.clientMessageId,
		)
		entry := State_roomMessageEntry(state, event.serverID, event.roomID, event.messageID)
		if entry == nil || entry.deleted || entry.senderId != event.senderID {
			return
		}
		State_messageEditRecord(
			&entry.message.lastEdit,
			&entry.message.editCount,
			&entry.edit,
			edit,
			event.editCount,
		)
		State_roomEntrySettleEdits(state, event.serverID, event.roomID, entry)
		// A sealed edit waiting for its chain or the log fetches or asks for it.
		State_roomChainsEditsFollowUp(state, event.serverID, event.roomID)
		return
	}
	peerUserID := directMessagePeerUserID(
		common.StoredDirectMessage{senderId = event.senderID, recipientId = event.peerUserID},
		State_selfUserID(state, event.serverID),
	)
	State_directEditEchoed(state, event.serverID, edit.clientMessageId)
	entry := State_directMessageEntry(state, event.serverID, peerUserID, event.messageID)
	if entry != nil && !entry.deleted && entry.senderId == event.senderID {
		State_messageEditRecord(
			&entry.message.lastEdit,
			&entry.message.editCount,
			&entry.edit,
			edit,
			event.editCount,
		)
		State_directEntrySettleEdits(state, event.serverID, entry)
	}
	State_directPreviewEdited(
		state,
		event.serverID,
		peerUserID,
		event.messageID,
		entry,
		edit,
		event.editCount,
	)
}

// Records a newer edit as the message's latest and in a loaded edit list.
@(private = "file")
State_messageEditRecord :: proc(
	lastEdit: ^common.MessageEdit,
	editCount: ^int,
	view: ^MessageEditView,
	edit: common.MessageEdit,
	count: int,
) {
	if edit.id <= lastEdit.id {
		return
	}
	common.MessageEdit_deinit(lastEdit)
	lastEdit^ = common.MessageEdit_clone(edit)
	editCount^ = max(count, editCount^ + 1)
	if view.editsLoaded {
		append(&view.edits, common.MessageEdit_clone(edit))
		append(&view.editStatuses, MessageEditStatus.None)
		append(&view.editFailures, MessageEditFailure.None)
		append(&view.editDevices, MessageDeviceView{})
	}
	view.liveEditID = edit.id
}

// The conversation list's preview of the edited message, when it is the conversation's latest.
@(private = "file")
State_directPreviewEdited :: proc(
	state: ^State,
	serverID, peerUserID, messageID: int,
	entry: ^DirectMessageEntry,
	edit: common.MessageEdit,
	count: int,
) {
	cache := State_serverDirectCache(state, serverID)
	index := ServerDirectCache_conversationIndex(cache^, peerUserID)
	if index < 0 || cache.conversations[index].lastMessageID != messageID {
		return
	}
	summary := &cache.conversations[index]
	if summary.lastDeleted || edit.id <= summary.lastEdit.id {
		return
	}
	common.MessageEdit_deinit(&summary.lastEdit)
	summary.lastEdit = common.MessageEdit_clone(edit)
	summary.lastEditCount = count
	if entry != nil && entry.edit.status == .Verified && entry.edit.shownEditID == edit.id {
		wipeString(summary.lastContent)
		delete(summary.lastContent)
		summary.lastContent = strings.clone(entry.edit.shownContent)
		return
	}
	// #76 M2: a preview whose message is not loaded checks (or opens) the edit itself.
	if entry == nil {
		keys := State_directOpenKeys(state, serverID)
		defer DirectOpenKeys_wipe(&keys)
		State_directPreviewSettleEdits(state, serverID, keys, summary)
	}
}

// ServerRoomMessageDeleted / ServerDirectMessageDeleted: takes event.messageDeletion. The
// cached message becomes a tombstone; one this client counted unread live is taken back out of
// the count (D13), the only time the client lowers a count itself.
State_messageDeleted :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	deletion := event.messageDeletion
	event.messageDeletion = {}
	defer common.MessageDeletion_deinit(&deletion)
	if event.editKind == .Room {
		entry := State_roomMessageEntry(state, event.serverID, event.roomID, event.messageID)
		if entry == nil {
			State_messageCacheRemoveUnloaded(state, event, .Room, event.roomID, deletion)
			return
		}
		if entry.deleted || entry.senderId != event.senderID {
			return
		}
		entry.deleted = true
		entry.edit.deletedLive = true
		common.MessageDeletion_deinit(&entry.deletion)
		entry.deletion = common.MessageDeletion_clone(deletion)
		counted := entry.edit.countedUnread
		State_roomEntrySettleEdits(state, event.serverID, event.roomID, entry)
		if summary := State_roomSummary(state, event.serverID, event.roomID);
		   counted && summary != nil && summary.unreadCount > 0 &&
		   event.messageID > summary.lastReadMessageId {
			summary.unreadCount -= 1
		}
		return
	}
	peerUserID := directMessagePeerUserID(
		common.StoredDirectMessage{senderId = event.senderID, recipientId = event.peerUserID},
		State_selfUserID(state, event.serverID),
	)
	State_directEditsMessageDeleted(state, event.serverID, event.messageID)
	counted := false
	if entry := State_directMessageEntry(state, event.serverID, peerUserID, event.messageID);
	   entry != nil && !entry.deleted && entry.senderId == event.senderID {
		entry.deleted = true
		entry.edit.deletedLive = true
		common.MessageDeletion_deinit(&entry.deletion)
		entry.deletion = common.MessageDeletion_clone(deletion)
		counted = entry.edit.countedUnread
		State_directEntrySettleEdits(state, event.serverID, entry)
	} else if entry == nil {
		State_messageCacheRemoveUnloaded(state, event, .Direct, peerUserID, deletion)
	}
	cache := State_serverDirectCache(state, event.serverID)
	index := ServerDirectCache_conversationIndex(cache^, peerUserID)
	if index < 0 {
		return
	}
	summary := &cache.conversations[index]
	if counted && summary.unreadCount > 0 && event.messageID > summary.lastReadMessageId {
		summary.unreadCount -= 1
	}
	if summary.lastMessageID == event.messageID && !summary.lastDeleted {
		summary.lastDeleted = true
		summary.lastDeletedLive = true
		common.MessageDeletion_deinit(&summary.lastDeletion)
		summary.lastDeletion = common.MessageDeletion_clone(deletion)
		directPreviewTombstone(summary)
	}
}

// Erases a conversation preview's content (its newest message was deleted).
directPreviewTombstone :: proc(summary: ^DirectConversationEntry) {
	wipeString(summary.lastContent)
	delete(summary.lastContent)
	summary.lastContent = ""
	delete(summary.lastEnvelope)
	summary.lastEnvelope = nil
	delete(summary.lastOwnWrap)
	summary.lastOwnWrap = nil
	summary.lastSignature = {}
	summary.lastSigner = {}
	common.AttachmentRefs_deinit(&summary.lastAttachments)
	DirectConversationEntry_setFiles(summary, nil, false)
	common.MessageEdit_deinit(&summary.lastEdit)
	summary.lastEditCount = 0
	summary.security = {protection = .Signed}
}

// A conversation preview once its newest message opened: the tombstone, or its latest edit
// when that verifies (State_openDirectPreview).
State_directPreviewSettleEdits :: proc(
	state: ^State,
	serverID: int,
	keys: DirectOpenKeys,
	summary: ^DirectConversationEntry,
) {
	if summary.lastDeleted {
		directPreviewTombstone(summary)
		return
	}
	#partial switch summary.security.protection {
	case .Signed, .Encrypted:
	case:
		return
	}
	if !common.messageEditIsSet(summary.lastEdit) {
		return
	}
	recipientID := summary.peerUserId
	if summary.lastSenderId == summary.peerUserId {
		recipientID = keys.ownUserID
	}
	check := MessageChangeCheck {
		kind                    = .Direct,
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		conversationID          = recipientID,
		senderUserID            = summary.lastSenderId,
		original                = summary.lastClientMessageId,
		sender                  = State_accountDevices(state, serverID, summary.lastSenderId),
		sealed                  = len(summary.lastEnvelope) > 0 ||
		summary.security.protection == .Encrypted,
		hasAttachments          = len(summary.lastAttachments) > 0,
		recipientIdentity       = State_directIdentityFor(state, serverID, keys, recipientID),
	}
	// #76 M2: a sealed edit opens with this profile's key, like the preview's message.
	verdict: MessageEditVerdict
	if cached, ok := State_messageCacheEdit(state, serverID, check, summary.lastEdit, false); ok {
		verdict = cached
	} else if len(summary.lastEdit.sealed) > 0 && check.sealed {
		verdict = messageEditOpenDirect(check, keys, summary.lastEdit)
	} else {
		verdict = messageEditCheckPlain(check, summary.lastEdit)
	}
	defer MessageEditVerdict_wipe(&verdict)
	if verdict.status == .Verified {
		wipeString(summary.lastContent)
		delete(summary.lastContent)
		summary.lastContent = verdict.content
		verdict.content = ""
	}
}

// ServerMessageEdits: takes event.messageEdits as the message's cached list and checks each.
State_messageEditsReceived :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	edits := event.messageEdits
	event.messageEdits = nil
	view: ^MessageEditView
	check: MessageChangeCheck
	if event.editKind == .Room {
		if entry := State_roomMessageEntry(state, event.serverID, event.roomID, event.messageID);
		   entry != nil && !entry.deleted {
			view = &entry.edit
			check = State_roomMessageCheck(state, event.serverID, event.roomID, entry^)
		}
	} else {
		if entry := State_directMessageEntry(
			state,
			event.serverID,
			event.peerUserID,
			event.messageID,
		); entry != nil && !entry.deleted {
			view = &entry.edit
			check = State_directMessageCheck(state, event.serverID, entry^)
		}
	}
	if view == nil {
		for &edit in edits {
			wipeString(edit.content)
		}
		common.MessageEdits_deinit(&edits)
		return
	}
	MessageEditView_clearEdits(view)
	view.edits = edits
	view.editStatuses = make([dynamic]MessageEditStatus, len(edits))
	view.editFailures = make([dynamic]MessageEditFailure, len(edits))
	view.editDevices = make([dynamic]MessageDeviceView, len(edits))
	view.editsLoaded = true
	view.editsLoading = false
	State_messageEditListCheck(state, event.serverID, view, check)
	// #76 M2: sealed edits still waiting fetch or ask for their chains.
	if event.editKind == .Room {
		State_roomChainsEditsFollowUp(state, event.serverID, event.roomID)
	}
}

// ── State: sending ───────────────────────────────────────────────

// One edit, delete or edit fetch ready to go out, borrowed for the send.
MessageChangeSend :: struct {
	messageType:  common.MessageType,
	roomEdit:     common.ClientEditRoomMessagePayload,
	roomDelete:   common.ClientDeleteRoomMessagePayload,
	directEdit:   common.ClientEditDirectMessagePayload,
	directDelete: common.ClientDeleteDirectMessagePayload,
	fetch:        common.ClientFetchMessageEditsPayload,
}

MessageChangeSendBridge :: proc(transport: ^ClientServerTransport, send: MessageChangeSend) -> bool

// Tests swap this to observe sends without a live session.
messageChangeSendBridge: MessageChangeSendBridge = ClientServerTransport_sendMessageChange

ClientServerTransport_sendMessageChange :: proc(
	transport: ^ClientServerTransport,
	send: MessageChangeSend,
) -> bool {
	#partial switch send.messageType {
	case .ClientEditRoomMessage:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.roomEdit,
		)
	case .ClientDeleteRoomMessage:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.roomDelete,
		)
	case .ClientEditDirectMessage:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.directEdit,
		)
	case .ClientDeleteDirectMessage:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.directDelete,
		)
	case .ClientFetchMessageEdits:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.fetch,
		)
	}
	return false
}

// Sends through the bridge under the worker lock. "" on success, else why (static or the
// transport's error, copied to the temp allocator).
@(private = "file")
State_sendMessageChange :: proc(state: ^State, serverID: int, send: MessageChangeSend) -> string {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	if messageChangeSendBridge(transport, send) {
		return ""
	}
	if len(transport.lastError) > 0 {
		return strings.clone(transport.lastError, context.temp_allocator)
	}
	return "Could not send the request"
}

// This device's key and the pinned server key, for signing. The caller wipes key. "" or why not.
@(private = "file")
State_messageChangeSigner :: proc(
	state: ^State,
	serverID: int,
) -> (
	selfUserID: int,
	serverKey: common.IdentityPublicKeyBytes,
	key: common.MessageSigningKey,
	errorMessage: string,
) {
	selfUserID = State_selfUserID(state, serverID)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if selfUserID <= 0 || !storeOK || e2ee == nil {
		return 0, {}, {}, NOT_CONNECTED_MESSAGE
	}
	key, errorMessage = State_messageSigningKey(state, serverID)
	if len(errorMessage) > 0 {
		return 0, {}, {}, errorMessage
	}
	return selfUserID, e2ee.store.serverPublicKey, key, ""
}

// A fresh random client message ID for an edit (never all zero).
@(private = "file")
messageEditNewID :: proc() -> (common.ClientMessageID, bool) {
	id: common.ClientMessageID
	if !common.generateRandomBytes(id[:]) {
		return {}, false
	}
	id[0] |= 1
	return id, true
}

// The author edits room message messageID to content (protocol 30): a plaintext message's edit
// is signed, an encrypted room's is sealed on this session's sender chain (#76 M2,
// State_roomChainsSendEdit), so it may wait for the chain's distribution. forgeSignature (a
// test hook for the live proof) sends a signature or seal the server must refuse, and
// checkRights false (the harness) skips the own-message check so the server's refusal shows.
// "" on success (sent or queued), else why.
State_editRoomMessage :: proc(
	state: ^State,
	serverID, roomID, messageID: int,
	content: string,
	forgeSignature := false,
	checkRights := true,
) -> string {
	entry := State_roomMessageEntry(state, serverID, roomID, messageID)
	if entry == nil {
		return MESSAGE_NOT_LOADED_MESSAGE
	}
	if entry.deleted {
		return MESSAGE_ALREADY_DELETED_TEXT
	}
	sealed := len(entry.sealed) > 0 || State_roomIsEncrypted(state, serverID, roomID)
	if sealed && entry.security.protection != .Encrypted {
		// A message that is not shown opened cannot be edited: D11 needs a sealed one.
		return MESSAGE_EDIT_NOT_OPENED_MESSAGE
	}
	if len(content) > common.CHAT_MESSAGE_MAX_BYTES {
		return "Message is too long"
	}
	if len(content) == 0 && len(entry.attachments) == 0 {
		return "Cannot send an empty message"
	}
	selfUserID, serverKey, signingKey, signerError := State_messageChangeSigner(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signerError) > 0 {
		return signerError
	}
	if checkRights && entry.senderId != selfUserID {
		return MESSAGE_EDIT_NOT_OWN_MESSAGE
	}
	if sealed {
		return State_roomChainsSendEdit(
			state,
			serverID,
			roomID,
			messageID,
			entry.clientMessageId,
			content,
			forge = forgeSignature,
		)
	}
	editID, idOK := messageEditNewID()
	if !idOK {
		return "Could not prepare the edit"
	}
	signature, signOK := common.signRoomMessageEdit(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = roomID,
			senderUserID = selfUserID,
			original = entry.clientMessageId,
			edit = editID,
		},
		content,
		signingKey,
	)
	if !signOK {
		return "Could not sign the edit"
	}
	if forgeSignature {
		signature[0] ~= 0x01
	}
	return State_sendMessageChange(
		state,
		serverID,
		MessageChangeSend {
			messageType = .ClientEditRoomMessage,
			roomEdit = common.ClientEditRoomMessagePayload {
				roomId = roomID,
				messageId = messageID,
				originalClientMessageId = entry.clientMessageId,
				clientMessageId = editID,
				content = content,
				signature = signature,
				signer = common.MessageSigningKey_signer(signingKey),
			},
		},
	)
}

// Seals an edit of the encrypted direct message messageID (its client message ID original) as a
// DirectMessage envelope to the PINNED keys of both accounts' devices (#76 M2,
// State_directRecipients), bound to the edit's own client message ID editID, and sends it. The
// peer's key must allow encryption now
// (D10: the server stores it only while the recipient keeps that key); an edit never falls back
// to plaintext (D11) and is never queued, except one the server refused for an outdated key
// (seal_refused.odin; seals says how often it was sealed). "" on success, else why (static or
// temp).
@(private = "file")
State_directSendEdit :: proc(
	state: ^State,
	serverID, peerUserID, messageID: int,
	original, editID: common.ClientMessageID,
	content: string,
	signingKey: common.MessageSigningKey,
	forge := false,
	seals := 0,
) -> string {
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	if !keys.ready {
		return NOT_CONNECTED_MESSAGE
	}
	if !keys.hasOwnKeyPair {
		return ROOM_NO_ENCRYPTION_KEY_NOTE
	}
	info := State_directKeyInfo(state, serverID, peerUserID)
	if !info.canEncrypt {
		if info.blockReason == .Pending {
			State_e2eeRetrySooner(state, serverID)
			State_directRequestKeys(state, serverID, peerUserID)
			return DIRECT_SETTING_UP_TEXT
		}
		return e2eeKeyStateText(info, State_e2eeUserName(state, serverID, peerUserID))
	}
	sealing, sealingOK := State_directRecipients(state, serverID, peerUserID)
	if !sealingOK {
		// canEncrypt says that the keys are there.
		return "Could not encrypt the edit"
	}
	envelope: [common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	defer crypto.zero_explicit(&envelope, size_of(envelope))
	n, err := common.sealDirectMessage(
		common.DirectMessageAADFields {
			serverIdentityPublicKey = keys.serverIdentityPublicKey,
			senderUserID = keys.ownUserID,
			recipientUserID = peerUserID,
			senderIdentityPublicKey = keys.ownIdentityPublicKey,
			recipientIdentityPublicKey = info.identityPublicKey,
			clientMessageID = editID,
		},
		content,
		sealing.recipients[:],
		signingKey,
		envelope[:],
		nil,
		original,
	)
	if err != .None {
		return "Could not encrypt the edit"
	}
	if forge {
		// The signature's last byte: the core's last byte, before the wraps (protocol 40).
		sealed, _ := common.checkEnvelopeV3Structure(envelope[:n])
		envelope[len(sealed.core) - 1] ~= 0x01
	}
	failure := State_sendMessageChange(
		state,
		serverID,
		MessageChangeSend {
			messageType = .ClientEditDirectMessage,
			directEdit = common.ClientEditDirectMessagePayload {
				peerUserId = peerUserID,
				messageId = messageID,
				originalClientMessageId = original,
				clientMessageId = editID,
				envelope = envelope[:n],
				signer = common.MessageSigningKey_signer(signingKey),
				leftOutKeys = DirectRecipients_leftOutPayload(&sealing),
			},
		},
	)
	if len(failure) == 0 && !forge {
		State_noteDirectEdit(
			state,
			serverID,
			peerUserID,
			messageID,
			original,
			editID,
			content,
			seals + 1,
		)
	}
	return failure
}

// Seals an edit the server refused for an outdated key again, to the pin's key now. "" on success,
// else why.
State_directSendEditAgain :: proc(state: ^State, edit: DirectEditSent) -> string {
	_, _, signingKey, signerError := State_messageChangeSigner(state, edit.serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signerError) > 0 {
		return signerError
	}
	return State_directSendEdit(
		state,
		edit.serverID,
		edit.peerUserID,
		edit.messageID,
		edit.original,
		edit.editID,
		edit.content,
		signingKey,
		seals = edit.seals,
	)
}

// Deletes room message messageID: the author's signed delete (encrypted rooms too), or with
// asAdmin the unsigned moderation delete (D5) of an admin or, since protocol 45 (#154), of an
// account that may moderate the room's messages (State_moderatesRoomMessages). checkRights false
// (the harness) sends what the server must refuse. "" on success, else why.
State_deleteRoomMessage :: proc(
	state: ^State,
	serverID, roomID, messageID: int,
	asAdmin := false,
	checkRights := true,
) -> string {
	if asAdmin {
		if checkRights {
			if !State_moderatesRoomMessages(state, serverID, roomID) {
				return MESSAGE_DELETE_NOT_MODERATOR_MESSAGE
			}
			entry := State_roomMessageEntry(state, serverID, roomID, messageID)
			if entry != nil &&
			   !State_moderatesRoomMessagesOf(state, serverID, roomID, entry.senderId) {
				return common.MESSAGE_OUTRANKED_MESSAGE
			}
		}
		return State_sendMessageChange(
			state,
			serverID,
			MessageChangeSend {
				messageType = .ClientDeleteRoomMessage,
				roomDelete = common.ClientDeleteRoomMessagePayload {
					roomId = roomID,
					messageId = messageID,
				},
			},
		)
	}
	entry := State_roomMessageEntry(state, serverID, roomID, messageID)
	if entry == nil {
		return MESSAGE_NOT_LOADED_MESSAGE
	}
	if entry.deleted {
		return MESSAGE_ALREADY_DELETED_TEXT
	}
	selfUserID, serverKey, signingKey, signerError := State_messageChangeSigner(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signerError) > 0 {
		return signerError
	}
	if checkRights && entry.senderId != selfUserID {
		return MESSAGE_DELETE_NOT_OWN_MESSAGE
	}
	signature, signOK := common.signRoomMessageDelete(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = roomID,
			senderUserID = selfUserID,
			original = entry.clientMessageId,
		},
		signingKey,
	)
	if !signOK {
		return "Could not sign the delete"
	}
	return State_sendMessageChange(
		state,
		serverID,
		MessageChangeSend {
			messageType = .ClientDeleteRoomMessage,
			roomDelete = common.ClientDeleteRoomMessagePayload {
				roomId = roomID,
				messageId = messageID,
				originalClientMessageId = entry.clientMessageId,
				signature = signature,
				signer = common.MessageSigningKey_signer(signingKey),
			},
		},
	)
}

// The sender edits direct message messageID of the conversation with peerUserID: a signed
// plaintext edit of a plaintext message, an envelope to the pinned keys for an encrypted one
// (#76 M2, State_directSendEdit). "" on success, else why.
State_editDirectMessage :: proc(
	state: ^State,
	serverID, peerUserID, messageID: int,
	content: string,
	forgeSignature := false,
	checkRights := true,
) -> string {
	entry := State_directMessageEntry(state, serverID, peerUserID, messageID)
	if entry == nil {
		return MESSAGE_NOT_LOADED_MESSAGE
	}
	if entry.deleted {
		return MESSAGE_ALREADY_DELETED_TEXT
	}
	sealed := len(entry.envelope) > 0 || entry.security.protection == .Encrypted
	if sealed && entry.security.protection != .Encrypted {
		return MESSAGE_EDIT_NOT_OPENED_MESSAGE
	}
	if len(content) > common.CHAT_MESSAGE_MAX_BYTES {
		return "Message is too long"
	}
	if len(content) == 0 && len(entry.attachments) == 0 {
		return "Cannot send an empty message"
	}
	selfUserID, serverKey, signingKey, signerError := State_messageChangeSigner(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signerError) > 0 {
		return signerError
	}
	if checkRights && entry.senderId != selfUserID {
		return MESSAGE_EDIT_NOT_OWN_MESSAGE
	}
	editID, idOK := messageEditNewID()
	if !idOK {
		return "Could not prepare the edit"
	}
	if sealed {
		return State_directSendEdit(
			state,
			serverID,
			peerUserID,
			messageID,
			entry.clientMessageId,
			editID,
			content,
			signingKey,
			forgeSignature,
		)
	}
	signature, signOK := common.signDirectMessageEdit(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = peerUserID,
			senderUserID = selfUserID,
			original = entry.clientMessageId,
			edit = editID,
		},
		content,
		signingKey,
	)
	if !signOK {
		return "Could not sign the edit"
	}
	if forgeSignature {
		signature[0] ~= 0x01
	}
	return State_sendMessageChange(
		state,
		serverID,
		MessageChangeSend {
			messageType = .ClientEditDirectMessage,
			directEdit = common.ClientEditDirectMessagePayload {
				peerUserId = peerUserID,
				messageId = messageID,
				originalClientMessageId = entry.clientMessageId,
				clientMessageId = editID,
				content = content,
				signature = signature,
				signer = common.MessageSigningKey_signer(signingKey),
			},
		},
	)
}

// The sender deletes direct message messageID (always signed, D5). checkRights false sends a
// delete of the peer's message, which the server refuses. "" on success, else why.
State_deleteDirectMessage :: proc(
	state: ^State,
	serverID, peerUserID, messageID: int,
	checkRights := true,
) -> string {
	entry := State_directMessageEntry(state, serverID, peerUserID, messageID)
	if entry == nil {
		return MESSAGE_NOT_LOADED_MESSAGE
	}
	if entry.deleted {
		return MESSAGE_ALREADY_DELETED_TEXT
	}
	selfUserID, serverKey, signingKey, signerError := State_messageChangeSigner(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signerError) > 0 {
		return signerError
	}
	if checkRights && entry.senderId != selfUserID {
		return MESSAGE_DELETE_NOT_OWN_MESSAGE
	}
	signature, signOK := common.signDirectMessageDelete(
		common.MessageChangeFields {
			serverIdentityPublicKey = serverKey,
			conversationID = peerUserID,
			senderUserID = selfUserID,
			original = entry.clientMessageId,
		},
		signingKey,
	)
	if !signOK {
		return "Could not sign the delete"
	}
	return State_sendMessageChange(
		state,
		serverID,
		MessageChangeSend {
			messageType = .ClientDeleteDirectMessage,
			directDelete = common.ClientDeleteDirectMessagePayload {
				peerUserId = peerUserID,
				messageId = messageID,
				originalClientMessageId = entry.clientMessageId,
				signature = signature,
				signer = common.MessageSigningKey_signer(signingKey),
			},
		},
	)
}

// Asks for messageID's edit list (D14: once per session, on demand; force asks again).
// conversationID is the room or the peer's user ID. "" on success (or already loaded or
// loading), else why.
State_fetchMessageEdits :: proc(
	state: ^State,
	serverID: int,
	kind: common.MessageEditsKind,
	conversationID, messageID: int,
	force := false,
) -> string {
	view: ^MessageEditView
	if kind == .Room {
		if entry := State_roomMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			view = &entry.edit
		}
	} else if kind == .Direct {
		if entry := State_directMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			view = &entry.edit
		}
	} else {
		return "Unknown conversation kind"
	}
	if view != nil && !force && (view.editsLoaded || view.editsLoading) {
		return ""
	}
	sent := State_sendMessageChange(
		state,
		serverID,
		MessageChangeSend {
			messageType = .ClientFetchMessageEdits,
			fetch = common.ClientFetchMessageEditsPayload {
				kind = kind,
				conversationId = conversationID,
				messageId = messageID,
			},
		},
	)
	if len(sent) == 0 && view != nil {
		view.editsLoading = true
	}
	return sent
}

// The cached edit list of a message, oldest first, with each edit's verdict and why a Failed
// one failed; loaded false until ServerMessageEdits arrived. Borrowed until the entry changes.
State_messageEdits :: proc(
	state: ^State,
	serverID: int,
	kind: common.MessageEditsKind,
	conversationID, messageID: int,
) -> (
	edits: []common.MessageEdit,
	statuses: []MessageEditStatus,
	failures: []MessageEditFailure,
	loaded: bool,
) {
	view: ^MessageEditView
	if kind == .Room {
		if entry := State_roomMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			view = &entry.edit
		}
	} else {
		if entry := State_directMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			view = &entry.edit
		}
	}
	if view == nil {
		return nil, nil, nil, false
	}
	return view.edits[:], view.editStatuses[:], view.editFailures[:], view.editsLoaded
}

// Marks a live message counted unread (D13), so its delete can take the count back.
State_messageNoteCountedUnread :: proc(
	state: ^State,
	serverID: int,
	kind: common.MessageEditsKind,
	conversationID, messageID: int,
) {
	if kind == .Room {
		if entry := State_roomMessageEntry(state, serverID, conversationID, messageID);
		   entry != nil {
			entry.edit.countedUnread = true
		}
		return
	}
	if entry := State_directMessageEntry(state, serverID, conversationID, messageID); entry != nil {
		entry.edit.countedUnread = true
	}
}

// ── Transport: decoding the notices ──────────────────────────────

// The protocol 30 server packets as runtime events (MessageEdited, MessageDeleted,
// MessageEditsReceived). Fixed-size byte fields decode through the heap.
ClientServerTransport_translateMessageEditPacket :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	event := ClientTransportRuntimeEvent {
		serverID = transport.serverID,
	}
	#partial switch innerPacket.messageType {
	case .ServerRoomMessageEdited:
		payload: common.ServerRoomMessageEditedPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   payload.roomId <= 0 ||
		   payload.messageId <= 0 ||
		   !common.messageEditIsSet(payload.edit) {
			common.ServerRoomMessageEditedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message edit payload",
				),
				true
		}
		event.kind = .MessageEdited
		event.editKind = .Room
		event.roomID = payload.roomId
		event.messageID = payload.messageId
		event.senderID = payload.senderId
		event.editCount = payload.editCount
		event.messageEdit = payload.edit
		event.change = payload.change
	case .ServerDirectMessageEdited:
		payload: common.ServerDirectMessageEditedPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   payload.messageId <= 0 ||
		   !common.messageEditIsSet(payload.edit) {
			common.ServerDirectMessageEditedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message edit payload",
				),
				true
		}
		event.kind = .MessageEdited
		event.editKind = .Direct
		event.messageID = payload.messageId
		event.senderID = payload.senderId
		event.peerUserID = payload.recipientId
		event.editCount = payload.editCount
		event.messageEdit = payload.edit
		event.change = payload.change
	case .ServerRoomMessageDeleted:
		payload: common.ServerRoomMessageDeletedPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   payload.roomId <= 0 ||
		   payload.messageId <= 0 {
			common.ServerRoomMessageDeletedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message delete payload",
				),
				true
		}
		event.kind = .MessageDeleted
		event.editKind = .Room
		event.roomID = payload.roomId
		event.messageID = payload.messageId
		event.senderID = payload.senderId
		event.messageDeletion = payload.deletion
		event.change = payload.change
	case .ServerDirectMessageDeleted:
		payload: common.ServerDirectMessageDeletedPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   payload.messageId <= 0 {
			common.ServerDirectMessageDeletedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message delete payload",
				),
				true
		}
		event.kind = .MessageDeleted
		event.editKind = .Direct
		event.messageID = payload.messageId
		event.senderID = payload.senderId
		event.peerUserID = payload.recipientId
		event.messageDeletion = payload.deletion
		event.change = payload.change
	case .ServerMessageEdits:
		payload: common.ServerMessageEditsPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   (payload.kind != .Room && payload.kind != .Direct) ||
		   payload.messageId <= 0 ||
		   len(payload.edits) > common.MESSAGE_EDITS_MAX {
			common.ServerMessageEditsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message edits payload",
				),
				true
		}
		event.kind = .MessageEditsReceived
		event.editKind = payload.kind
		if payload.kind == .Room {
			event.roomID = payload.conversationId
		} else {
			event.peerUserID = payload.conversationId
		}
		event.messageID = payload.messageId
		event.messageEdits = payload.edits
	case:
		return {}, false
	}
	return event, true
}
