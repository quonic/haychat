package client

import "../common"
import "core:fmt"
import "core:strings"

// Sealing again what the server refused because it was sealed to an outdated key (protocol 49,
// #85, forward secrecy design 7.1).
//
// Every wrap of an envelope names the encryption key it is for. The server stores a direct
// message, an edit of one, or a room key envelope only while every name is a current key of its
// account, and otherwise answers ServerSealRefused with the accounts whose keys are outdated.
// Nothing was stored then and nobody else heard of it, so the same message goes out again:
//
// - The named accounts' bundles are fetched first (State_e2eeKeysOutdated), and what the client
//   does then follows from the answer, by the same rules as before every other message
//   (State_e2eePeerKeyInfo). A newer bundle under the pinned identity key, or the pinned one:
//   sealed again. A bundle that fails a check, or none: not tried again, and the message goes
//   back to where it was typed, with the reason. This account's own ID: the profile's bundle is
//   published again first, and the keys of the account's other devices are fetched. A device that
//   the server has a key of and this client left out for a reason of its own is named the next
//   time (State_directRecipients), so a refusal never adds a key.
// - A refused direct message goes back into its conversation's queue, in front of what was queued
//   later (State_directFlushQueued sends it), and a refused edit waits here. Both keep their
//   client message IDs: should the server have stored the refused copy after all, the recipient
//   sees the second one as the replay it is.
// - Each is sealed at most SEAL_TRIES_MAX times. After that it goes back to the draft or the edit
//   bar. A server that refuses every key can stop messages in any case, but it cannot keep the
//   client busy, and it never gets one sealed to a key the pin does not vouch for.
// - A room's key envelopes are room_chains.odin's (State_roomChainsSealRefused). Voice keys are
//   never refused like this.

DIRECT_SEAL_GIVEN_UP_FORMAT ::
	"Your message to %s was not sent because the encryption keys kept changing. " +
	"Try again in a moment."
DIRECT_EDIT_SEAL_GIVEN_UP_TEXT ::
	"Your edit was not saved because the encryption keys kept changing. Try again in a moment."

// seal_refused (the headless harness): what the server refused, and whose keys were outdated.
// clientMessageID is the message or edit ("" for a chain), roomID, epoch and chainID the chain.
HeadlessSealRefusedJSON :: struct {
	event:           string,
	serverID:        int,
	clientMessageID: string,
	roomID:          int,
	epoch:           int,
	chainID:         string,
	userIDs:         []int,
}

// A sealed edit of a direct message between its send and the server's answer, or, while
// waitsForKey, refused for an outdated key and not sealed again yet. content is owned and wiped.
DirectEditSent :: struct {
	serverID:         int,
	peerUserID:       int,
	messageID:        int,
	original, editID: common.ClientMessageID,
	content:          string,
	seals:            int, // how often it was sealed
	waitsForKey:      bool,
}

DirectEditSent_deinit :: proc(edit: ^DirectEditSent) {
	common.wipeAndDeleteString(&edit.content)
	edit^ = {}
}

State_directEditsDeinit :: proc(state: ^State) {
	for &edit in state.directEditsSent {
		DirectEditSent_deinit(&edit)
	}
	delete(state.directEditsSent)
	state.directEditsSent = nil
}

@(private = "file")
State_directEditRemove :: proc(state: ^State, index: int) {
	DirectEditSent_deinit(&state.directEditsSent[index])
	ordered_remove(&state.directEditsSent, index)
}

// The transport took a sealed edit; content is borrowed.
State_noteDirectEdit :: proc(
	state: ^State,
	serverID, peerUserID, messageID: int,
	original, editID: common.ClientMessageID,
	content: string,
	seals: int,
) {
	append(
		&state.directEditsSent,
		DirectEditSent {
			serverID = serverID,
			peerUserID = peerUserID,
			messageID = messageID,
			original = original,
			editID = editID,
			content = strings.clone(content),
			seals = seals,
		},
	)
}

// This account's own edit came back: it is stored.
State_directEditEchoed :: proc(state: ^State, serverID: int, editID: common.ClientMessageID) {
	#reverse for edit, index in state.directEditsSent {
		if edit.serverID == serverID && edit.editID == editID {
			State_directEditRemove(state, index)
		}
	}
}

// messageID was deleted: nothing of it can be edited any more.
State_directEditsMessageDeleted :: proc(state: ^State, serverID, messageID: int) {
	#reverse for edit, index in state.directEditsSent {
		if edit.serverID == serverID && edit.messageID == messageID {
			State_directEditRemove(state, index)
		}
	}
}

// The server refused an edit for another reason (common.messageRefusal names the message). Its text
// goes back into the edit bar when the reason passes by itself: the device lists it named.
State_directEditProtocolError :: proc(state: ^State, serverID: int, message: string) {
	#reverse for edit, index in state.directEditsSent {
		if edit.serverID == serverID &&
		   !edit.waitsForKey &&
		   messageRefusalNames(message, edit.messageID) {
			if messageDeviceListRefused(message) {
				State_directEditGiveBack(state, index, MESSAGE_DEVICE_LIST_UNKNOWN_TEXT)
			} else {
				State_directEditRemove(state, index)
			}
		}
	}
}

// The connection ended: an edit in flight may have been stored, and the next history page shows
// it, but one that waits for a key was refused and goes out in the next session. With removed
// the server itself is gone, and everything with it.
State_directEditsReset :: proc(state: ^State, serverID: int, removed: bool) {
	#reverse for edit, index in state.directEditsSent {
		if edit.serverID == serverID && (removed || !edit.waitsForKey) {
			State_directEditRemove(state, index)
		}
	}
}

// ServerSealRefused. A refusal of something this session does not wait for changes nothing.
State_sealRefused :: proc(
	state: ^State,
	serverID: int,
	refused: common.ServerSealRefusedPayload,
) {
	if !common.clientMessageIDIsSet(refused.clientMessageId) {
		State_roomChainsSealRefused(state, serverID, refused)
		return
	}
	if index := State_sentMessageIndex(state, serverID, refused.clientMessageId);
	   index >= 0 && state.sentMessages[index].seals > 0 {
		State_directMessageSealRefused(state, serverID, index, refused.userIds[:])
		return
	}
	for edit, index in state.directEditsSent {
		if edit.serverID == serverID &&
		   edit.editID == refused.clientMessageId &&
		   !edit.waitsForKey {
			State_directEditSealRefused(state, serverID, index, refused.userIds[:])
			return
		}
	}
}

// Of the accounts a refusal names, the two a direct message to peerUserID was sealed to; the peer
// when it names neither.
@(private = "file")
State_directSealRefusedAccounts :: proc(
	state: ^State,
	serverID, peerUserID: int,
	userIDs: []int,
) -> [dynamic; 2]int {
	selfUserID := State_selfUserID(state, serverID)
	accounts: [dynamic; 2]int
	for userID in userIDs {
		if (userID == peerUserID || userID == selfUserID) && len(accounts) < cap(accounts) {
			append(&accounts, userID)
		}
	}
	if len(accounts) == 0 {
		append(&accounts, peerUserID)
	}
	return accounts
}

@(private = "file")
State_directMessageSealRefused :: proc(
	state: ^State,
	serverID, index: int,
	userIDs: []int,
) {
	sent := state.sentMessages[index]
	ordered_remove(&state.sentMessages, index)
	defer SentMessage_deinit(&sent)
	accounts := State_directSealRefusedAccounts(state, serverID, sent.peerUserID, userIDs)
	if sent.seals >= common.SEAL_TRIES_MAX {
		State_returnToDraft(
			state,
			serverID,
			0,
			sent.peerUserID,
			{{content = sent.content, files = sent.files[:]}},
		)
		State_setChatStatus(
			state,
			fmt.tprintf(
				DIRECT_SEAL_GIVEN_UP_FORMAT,
				common.nameInText(State_e2eeUserName(state, serverID, sent.peerUserID)),
			),
		)
		// The next message is sealed to a key asked for after this refusal.
		State_e2eeKeysOutdated(state, serverID, accounts[:])
		return
	}
	conversation := ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		sent.peerUserID,
	)
	// After the ones refused before it, in front of what never went out.
	position := 0
	for position < len(conversation.queued) && conversation.queued[position].seals > 0 {
		position += 1
	}
	files := len(sent.files)
	inject_at(
		&conversation.queued,
		position,
		DirectQueuedMessage {
			content = sent.content,
			files = sent.files,
			clientMessageID = sent.clientMessageID,
			seals = sent.seals,
		},
	)
	sent.content = ""
	sent.files = nil
	State_directNote(state, .Queued, serverID, sent.peerUserID, 0, files)
	State_e2eeKeysOutdated(state, serverID, accounts[:])
	// When only this account's own key was outdated nothing else has to arrive.
	State_directFlushQueued(state, serverID)
}

@(private = "file")
State_directEditSealRefused :: proc(
	state: ^State,
	serverID, index: int,
	userIDs: []int,
) {
	edit := &state.directEditsSent[index]
	accounts := State_directSealRefusedAccounts(state, serverID, edit.peerUserID, userIDs)
	if edit.seals >= common.SEAL_TRIES_MAX {
		State_directEditGiveBack(state, index, DIRECT_EDIT_SEAL_GIVEN_UP_TEXT)
	} else {
		edit.waitsForKey = true
	}
	State_e2eeKeysOutdated(state, serverID, accounts[:])
	State_directResealEdits(state, serverID)
}

// The edit's text goes back into the edit bar with the reason (borrowed).
@(private = "file")
State_directEditGiveBack :: proc(state: ^State, index: int, reason: string) {
	edit := state.directEditsSent[index]
	ordered_remove(&state.directEditsSent, index)
	defer DirectEditSent_deinit(&edit)
	State_returnMessageEdit(
		state,
		edit.serverID,
		.Direct,
		edit.peerUserID,
		edit.messageID,
		edit.content,
		reason,
	)
	State_setChatStatus(state, reason)
}

// Seals the refused edits on serverID again whose peers' keys have been answered for, in order,
// or gives them back when that key cannot be sealed to.
State_directResealEdits :: proc(state: ^State, serverID: int) {
	// An edit that goes out again is appended at the end, not waiting.
	for index := 0; index < len(state.directEditsSent); {
		waiting := state.directEditsSent[index]
		if waiting.serverID != serverID || !waiting.waitsForKey {
			index += 1
			continue
		}
		info := State_directKeyInfo(state, serverID, waiting.peerUserID)
		if !info.canEncrypt && directWaitsForPeer(info) {
			index += 1
			continue
		}
		failure := ""
		if info.canEncrypt {
			failure = State_directSendEditAgain(state, waiting)
		} else {
			failure = e2eeKeyStateText(
				info,
				State_e2eeUserName(state, serverID, waiting.peerUserID),
			)
		}
		if len(failure) > 0 {
			State_directEditGiveBack(state, index, failure)
		} else {
			State_directEditRemove(state, index)
		}
	}
}
