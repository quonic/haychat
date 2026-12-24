package server

import "../common"
import "core:encoding/cbor"

// Messages and devices in the router (#86 package MD3, protocol 54,
// docs/plan/2026-12-24-multi-device.md, sections 5.4 and 7.2): with which key a session's messages
// are checked, and which part of a sealed direct message each session gets. What only the database
// knows (the device lists, the keys of both accounts' devices) is asked in the statements
// (database_message_devices.odin).

// The key that a message, an edit or an author's delete of this session has to be signed with:
// its device's, for its account, in the wrapper that names the lists of signer. False for one
// without a signer, as clients signed before protocol 54, and for one that names another device.
RouterPeerSession_signerKey :: proc(
	session: RouterPeerSession,
	signer: common.MessageSigner,
) -> (
	common.MessageSignerKey,
	bool,
) {
	return common.messageSignerKeyOfDevice(
		signer,
		session.clientIdentityPublicKey,
		session.clientDeviceKey,
	)
}

// For whom the database picks the wraps of a page. Owned by the request that takes it.
RouterPeerSession_reader :: proc(session: RouterPeerSession) -> common.MessageReaderDevice {
	session := session
	reader := common.MessageReaderDevice {
		deviceKey = session.clientDeviceKey,
	}
	for keyID in session.heldKeys[:session.heldKeyCount] {
		append(&reader.heldKeys, keyID)
	}
	return reader
}

// The refusal of a message or edit whose signer the database did not take. invalidMessage is the
// sentence for a signature that does not fit.
messageSignerRefusal :: proc(
	verdict: common.MessageSignerVerdict,
	invalidMessage: string,
) -> string {
	switch verdict {
	case .Known:
		return ""
	case .UnknownList:
		return common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE
	case .Refused:
	}
	return invalidMessage
}

// ClientHeldKeys (common/direct_message_wraps.odin): kept with the session, never stored.
MainRouterState_handleClientHeldKeys :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientHeldKeysPayload
	err := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	defer common.ClientHeldKeysPayload_deinit(&req)
	if err != nil || len(req.keyIds) > common.HELD_KEYS_MAX {
		MainRouterState_sendProtocolError(pm, state, peerID, common.HELD_KEYS_INVALID_MESSAGE)
		return
	}
	if _, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		"Unauthenticated list of older encryption keys",
	); !ok {
		return
	}
	session := &state.peerSessions[peerID]
	session.heldKeyCount = copy(session.heldKeys[:], req.keyIds[:])
}

// Sends an edited direct message to every session of both sides, each with its own device's part of
// a sealed edit.
MainRouterState_sendDirectMessageEdited :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	changed: common.DatabaseMessageChangeResult,
	notice: common.ServerDirectMessageEditedPayload,
) {
	notice := notice
	for recipientPeerID, session in state.peerSessions {
		if !session.isAuthenticated ||
		   !MainRouterState_hasRecipientUserID(
				   changed.readerUserIds[:],
				   session.authenticatedUserID,
			   ) {
			continue
		}
		notice.change = messageChangeOf(
			changed.changeId,
			changed.readerUserIds[:],
			changed.previousChangeIds[:],
			session.authenticatedUserID,
		)
		notice.edit.ownWrap = common.directMessageWrapOf(
			changed.wraps[:],
			session.authenticatedUserID,
			session.clientDeviceKey,
		)
		MainRouterState_sendPeerMessage(
			pm,
			state,
			recipientPeerID,
			.ServerDirectMessageEdited,
			notice,
		)
	}
}
