package client

import "../common"
import "core:sync"

// The server's part in who signed a message (protocol 54, #86): it hands out the signer that came
// with a message, an edit or a delete, and of a sealed direct message the core with the reader's
// own wrap. The stubbed bridges note what was sent (testNoteSigner), and testServerHandsOut puts it
// into an event that a test made from a message's ID and bytes alone. What no bridge has seen
// stays without a signer, as from before protocol 54: the account key signed it.

@(private = "file")
TestSignerNote :: struct {
	id:       common.ClientMessageID,
	isDelete: bool, // id is then the deleted message's
	signer:   common.MessageSigner,
}

// The last ones only. Tests run at the same time, and their IDs are random.
@(private = "file")
testSignerNotes: [1 << 13]TestSignerNote
@(private = "file")
testSignerNoteCount: int
@(private = "file")
testSignerMutex: sync.Mutex

testNoteSigner :: proc(
	id: common.ClientMessageID,
	signer: common.MessageSigner,
	isDelete := false,
) {
	if !common.clientMessageIDIsSet(id) || signer.length == 0 {
		return
	}
	sync.mutex_lock(&testSignerMutex)
	testSignerNotes[testSignerNoteCount % len(testSignerNotes)] = {id, isDelete, signer}
	testSignerNoteCount += 1
	sync.mutex_unlock(&testSignerMutex)
}

// The last one: a message that is sealed again may name other lists.
testSignerOf :: proc(
	id: common.ClientMessageID,
	isDelete := false,
) -> (
	signer: common.MessageSigner,
) {
	sync.mutex_lock(&testSignerMutex)
	for age in 1 ..= min(testSignerNoteCount, len(testSignerNotes)) {
		note := testSignerNotes[(testSignerNoteCount - age) % len(testSignerNotes)]
		if note.id == id && note.isDelete == isDelete {
			signer = note.signer
			break
		}
	}
	sync.mutex_unlock(&testSignerMutex)
	return
}

// What a stubbed bridge took.
testNoteChangeSigner :: proc(send: MessageChangeSend) {
	testNoteSigner(send.roomEdit.clientMessageId, send.roomEdit.signer)
	testNoteSigner(send.directEdit.clientMessageId, send.directEdit.signer)
	testNoteSigner(send.roomDelete.originalClientMessageId, send.roomDelete.signer, true)
	testNoteSigner(send.directDelete.originalClientMessageId, send.directDelete.signer, true)
}

// Completes event as the server sends it to state.
testServerHandsOut :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	#partial switch event.kind {
	case .RoomChatReceived:
		testFillSigner(&event.signer, event.clientMessageID)
	case .RoomHistoryReceived:
		for &message in event.messages {
			testFillSigner(&message.signer, message.clientMessageId)
			testFillEdit(nil, event.serverID, &message.lastEdit)
			testFillDeletion(&message.deletion, message.clientMessageId)
		}
	case .DirectMessageReceived:
		testFillDirect(state, event.serverID, &event.directMessage)
	case .DirectHistoryReceived:
		for &message in event.directMessages {
			testFillDirect(state, event.serverID, &message)
		}
	case .DirectConversationsReceived:
		for &summary in event.conversations {
			testFillSigner(&summary.lastSigner, summary.lastClientMessageId)
			testFillWrap(
				state,
				event.serverID,
				summary.lastSigner,
				&summary.lastEnvelope,
				&summary.lastOwnWrap,
			)
			testFillEdit(state, event.serverID, &summary.lastEdit)
			testFillDeletion(&summary.lastDeletion, summary.lastClientMessageId)
		}
	case .MessageEdited:
		testFillEdit(
			event.editKind == .Direct ? state : nil,
			event.serverID,
			&event.messageEdit,
		)
	case .MessageDeleted:
		// The event has no client message ID, so the test says whose delete it is.
	case .MessagesSynced:
		isDirect := event.syncedMessages.peerUserId > 0
		for &item in event.syncedMessages.items {
			testFillSigner(&item.signer, item.clientMessageId)
			if isDirect {
				testFillWrap(state, event.serverID, item.signer, &item.sealed, &item.ownWrap)
			}
			testFillEdit(isDirect ? state : nil, event.serverID, &item.edit)
			testFillDeletion(&item.deletion, item.clientMessageId)
		}
	case .MessageEditsReceived:
		for &edit in event.messageEdits {
			testFillEdit(event.editKind == .Direct ? state : nil, event.serverID, &edit)
		}
	}
}

@(private = "file")
testFillDirect :: proc(state: ^State, serverID: int, message: ^common.StoredDirectMessage) {
	testFillSigner(&message.signer, message.clientMessageId)
	testFillWrap(state, serverID, message.signer, &message.envelope, &message.ownWrap)
	testFillEdit(state, serverID, &message.lastEdit)
	testFillDeletion(&message.deletion, message.clientMessageId)
}

@(private = "file")
testFillSigner :: proc(signer: ^common.MessageSigner, id: common.ClientMessageID) {
	if signer.length == 0 {
		signer^ = testSignerOf(id)
	}
}

// reader is nil for a room's edit, which has no wraps.
@(private = "file")
testFillEdit :: proc(reader: ^State, serverID: int, edit: ^common.MessageEdit) {
	testFillSigner(&edit.signer, edit.clientMessageId)
	if reader != nil {
		testFillWrap(reader, serverID, edit.signer, &edit.sealed, &edit.ownWrap)
	}
}

@(private = "file")
testFillDeletion :: proc(deletion: ^common.MessageDeletion, original: common.ClientMessageID) {
	if deletion.signer.length == 0 && deletion.signature != {} {
		deletion.signer = testSignerOf(original, true)
	}
}

// Whose signature what state sent on serverID has to have, by what it knows of its own devices.
testOwnVerifyingKey :: proc(
	state: ^State,
	serverID: int,
	signer: common.MessageSigner,
	loc := #caller_location,
) -> common.VerifyingKey {
	assert(common.messageSignerIsSet(signer), "expected the device named", loc)
	known, ok := State_accountDevices(state, serverID, State_selfUserID(state, serverID)).?
	assert(ok, "expected the own account known", loc)
	signedBy := messageSignedBy(known, signer)
	assert(signedBy.verdict == .Check, "expected a device of the own account", loc)
	return signedBy.key
}

// Takes a whole envelope that a device signed apart: the core, and the wrap for state's key.
@(private = "file")
testFillWrap :: proc(
	state: ^State,
	serverID: int,
	signer: common.MessageSigner,
	envelope, ownWrap: ^[]u8,
) {
	sealed, err := common.checkEnvelopeV3Structure(envelope^)
	if signer.length == 0 || err != .None || len(ownWrap^) > 0 {
		return
	}
	ownKeyID := Config_encryptionKeyID(state.config)
	for index in 0 ..< sealed.wrapCount {
		userID := common.SealedEnvelope_recipientUserID(sealed, index)
		wrap := common.envelopeV3Wrap(sealed.wraps, index)
		if ownKeyID != {} &&
		   userID == State_selfUserID(state, serverID) &&
		   common.envelopeV3WrapKeyID(wrap) == ownKeyID {
			ownWrap^ = common.directMessageWrapAt(sealed.wraps, index)
		}
	}
	core := make([]u8, len(sealed.core))
	copy(core, sealed.core)
	delete(envelope^)
	envelope^ = core
}
