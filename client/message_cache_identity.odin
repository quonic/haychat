package client

import "../common"

// Which identity key a message was verified with, and what follows when a contact has another one
// now (#85, docs/plan/2026-12-24-forward-secrecy.md 5). A cached message keeps the key it was
// verified with, so a contact's old messages stay readable after they start over; they are shown
// with MESSAGE_EARLIER_IDENTITY_TEXT, because "verified" then speaks of that key and not of the
// contact's present one.

MESSAGE_EARLIER_IDENTITY_TEXT :: "Sent with an earlier identity key"

// What a loaded room or direct message says about the cache and its signature. Part of
// RoomMessageEntry and DirectMessageEntry.
MessageCacheEntryView :: struct {
	// The identity key the message was verified with; zero while it was not, and for messages
	// that are not cached.
	signedWith:      common.IdentityPublicKeyBytes,
	// That is not the sender's identity key any more.
	earlierIdentity: bool,
	// It is this account's, and was verified with this profile's own identity key: the server's
	// word for who sent it is not enough. Says nothing while the message is not opened.
	isOwn:           bool,
	// The message's record in the file, when that could not be read.
	cacheSequence:   Maybe(u64),
}

// Whether a message verified with signedWith was sent under an identity key its sender does not
// have any more, as far as this profile knows.
State_messageSentEarlierIdentity :: proc(
	state: ^State,
	serverID, roomID, senderID: int,
	signedWith: common.IdentityPublicKeyBytes,
) -> bool {
	if signedWith == {} {
		return false
	}
	identity, known := State_messageSenderIdentity(state, serverID, roomID, senderID).?
	return known && identity != signedWith
}

// MessageCacheEntryView.isOwn of a message that was just looked at with these keys: every message
// from ownUserID is checked with ownIdentity, except one the cache had (#85), which says in
// signedWith what it was verified with.
messageIsOwn :: proc(
	ownUserID: int,
	ownIdentity: common.IdentityPublicKeyBytes,
	senderID: int,
	signedWith: common.IdentityPublicKeyBytes,
) -> bool {
	return(
		ownUserID > 0 &&
		senderID == ownUserID &&
		(signedWith == {} || signedWith == ownIdentity) \
	)
}

// Puts MESSAGE_EARLIER_IDENTITY_TEXT into the message's badge, when that is so.
messageIdentityBadge :: proc(line: ^TranscriptLine, cached: MessageCacheEntryView) {
	if cached.earlierIdentity && len(line.badge) > 0 {
		line.badge = "🔒 " + MESSAGE_EARLIER_IDENTITY_TEXT
		line.badgeTone = .Warning
	}
}

// After pins on serverID changed: says again which of the loaded messages were sent under an
// earlier identity key.
State_messageIdentitiesChanged :: proc(state: ^State, serverID: int) {
	if index := State_serverRoomCacheIndex(state^, serverID); index >= 0 {
		for &room in state.server_room_caches[index].roomCaches {
			for &entry in room.messages {
				entry.earlierIdentity = State_messageSentEarlierIdentity(
					state,
					serverID,
					room.roomID,
					entry.senderId,
					entry.signedWith,
				)
			}
		}
	}
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		for &conversation in state.serverDirectCaches[index].caches {
			for &entry in conversation.messages {
				entry.earlierIdentity = State_messageSentEarlierIdentity(
					state,
					serverID,
					0,
					entry.senderId,
					entry.signedWith,
				)
			}
		}
	}
}

// The user accepted userID's new identity key: the loaded messages whose signature the old pin did
// not verify wait again, for the keys that State_directKeysChanged then opens them with. Only
// sealed ones, whose bytes are still there, and only those: every other failure stays final.
State_messagesIdentityTrusted :: proc(state: ^State, serverID, userID: int) {
	if index := State_serverRoomCacheIndex(state^, serverID); index >= 0 {
		for &room in state.server_room_caches[index].roomCaches {
			for &entry in room.messages {
				if entry.senderId != userID {
					continue
				}
				isForgotten :=
					entry.security.failure == .Device ||
					(entry.security.failure == .Sealed &&
							entry.security.sealedError == .BadSignature)
				if entry.security.protection == .Hidden && isForgotten && len(entry.sealed) > 0 {
					entry.security = {
						protection = .Pending,
						header     = entry.security.header,
					}
				}
				messageEditForgetBadSignature(&entry.edit)
			}
		}
	}
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	cache := &state.serverDirectCaches[index]
	for &conversation in cache.caches {
		if conversation.peerUserID != userID {
			continue
		}
		// Both sides': an envelope is bound to its recipient's identity key too.
		for &entry in conversation.messages {
			if directRefusedForSignature(entry.security) {
				entry.security = {
					protection = .Pending,
				}
			}
			messageEditForgetBadSignature(&entry.edit)
		}
	}
	for &entry in cache.conversations {
		if entry.peerUserId == userID && directRefusedForSignature(entry.security) {
			entry.security = {
				protection = .Pending,
			}
		}
	}
}

@(private = "file")
directRefusedForSignature :: proc(security: DirectMessageSecurity) -> bool {
	return(
		security.protection == .Hidden &&
		(security.failure == .Device ||
				(security.failure == .Envelope && security.envelopeError == .BadSignature)) \
	)
}

// Lets edits that failed their signature check be checked again.
@(private = "file")
messageEditForgetBadSignature :: proc(view: ^MessageEditView) {
	isForgotten :: proc(status: MessageEditStatus, failure: MessageEditFailure) -> bool {
		return status == .Failed && (failure == .Signature || failure == .Device)
	}

	if isForgotten(view.status, view.failure) {
		view.status = .Pending
	}
	for &status, index in view.editStatuses {
		if isForgotten(status, view.editFailures[index]) {
			status = .Pending
		}
	}
}
