package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:time"

// Sender chains in encrypted rooms (protocol 19, e2ee-design.md 6.4): ClientRoomKeyEnvelope,
// ClientFetchRoomKeys and ClientRequestRoomKey. The router checks what needs no database (the
// shape, the envelope's structure and kind, and its signature against the session's identity
// key over every field of the room key AAD) and the database worker decides the rest in one
// statement (database_room_keys.odin):
//
// - A stored envelope goes out as ServerRoomKeyEnvelope to every session of the accounts its
//   wraps name, and to nobody else.
// - A fetch is answered with ServerRoomKeys to the requester only, with the envelopes that hold
//   a wrap for it.
// - Protocol 40 (#247, post-quantum design 5.3, PQ2): the database keeps the core and each wrap
//   apart, and every recipient gets the core and its own wrap (RoomKeyEnvelope.wrap), never
//   another's. The server never runs ML-KEM.
// - Protocol 49 (#85, forward secrecy design 7.1): only version 3 envelopes are taken
//   (common.checkEnvelopeV3Structure: the core, and the wraps' order and the root over them). A
//   wrap goes out with its position and its path to that root. The database stores an envelope
//   only while every wrap names a current key of its account; otherwise the session gets
//   ServerSealRefused with the accounts, and nobody else hears of it.
// - A key request that passes its check (both accounts members of the encrypted room, the
//   chain stored) is relayed as ServerRoomKeyRequest to every session of the chain's sender.
//   One that does not is dropped without an answer: the requester keeps waiting, which is all
//   it could do with a refusal.
// - Full history (protocol 20, design 6.6): a ClientRoomKeyEnvelope whose senderId names
//   another account is a RoomKeyForward of that account's chain, signed by the session under
//   makeRoomKeyForwardAAD, with exactly one wrap (the recipient the AAD names); the database
//   stores it only in a Full history room for a stored chain, and drops it silently when the
//   recipient already holds the chain. In a Full history room a key request goes to every
//   session of every other member, so whoever holds the chain can forward it.
// - Protocol 34 (#78): ClientRejectRoomKeyEnvelope takes the session's account off the wraps of
//   one stored envelope of a chain it did not send (the database checks that in the statement
//   that changes it), so the next forward or re-seal for it is stored. At most
//   ROOM_KEY_REJECTS_PER_MINUTE per session; nothing is answered.
//
// Fixed-size byte fields decode through CBOR's temporary allocator, so it is the heap here.

MainRouterState_handleClientRoomKeyEnvelope :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientRoomKeyEnvelopePayload
	err := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	defer common.ClientRoomKeyEnvelopePayload_deinit(&req)
	if err != nil {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE,
		)
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	forward := req.senderId != 0 && req.senderId != session.authenticatedUserID
	recipients: [dynamic]int
	valid: bool
	coreLength: int
	if forward {
		recipients, coreLength, valid = MainRouterState_checkRoomKeyForward(
			state,
			req,
			session.authenticatedUserID,
			session.clientIdentityPublicKey,
		)
	} else {
		recipients, coreLength, valid = MainRouterState_checkRoomKeyEnvelope(
			state,
			req,
			session.authenticatedUserID,
			session.clientIdentityPublicKey,
		)
	}
	if !valid {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE,
		)
		return
	}
	request := common.DatabaseStoreRoomKeyEnvelopeRequest {
		senderId         = session.authenticatedUserID,
		roomId           = req.roomId,
		epoch            = req.epoch,
		chainId          = req.chainId,
		envelope         = req.envelope,
		recipientUserIDs = recipients,
		coreLength       = coreLength,
	}
	if forward {
		request.senderId = req.senderId
		request.forwarderId = session.authenticatedUserID
	}
	// The request takes the decoded envelope; the database side frees it.
	req.envelope = nil
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .StoreRoomKeyEnvelope,
			roomID = req.roomId,
			sealEpoch = req.epoch,
			sealChainID = req.chainId,
		},
	)
}

// The router's check of a key envelope (pure but for the server key): a positive room and
// epoch, 1..SEALED_ENVELOPE_MAX_BYTES of a valid version 3 SenderKey envelope (its wraps in
// order and under the root), and a signature by senderIdentityPublicKey over this server, the
// room, the epoch, senderUserID and the chain. Returns the user IDs the wraps name (owned), one
// per wrap in wrap order, and the core's length when it is valid.
MainRouterState_checkRoomKeyEnvelope :: proc(
	state: ^MainRouterState,
	req: common.ClientRoomKeyEnvelopePayload,
	senderUserID: int,
	senderIdentityPublicKey: common.IdentityPublicKeyBytes,
) -> (
	recipients: [dynamic]int,
	coreLength: int,
	valid: bool,
) {
	if req.roomId <= 0 ||
	   req.epoch <= 0 ||
	   len(req.envelope) == 0 ||
	   len(req.envelope) > common.SEALED_ENVELOPE_MAX_BYTES {
		return nil, 0, false
	}
	envelope, structureErr := common.checkEnvelopeV3Structure(req.envelope)
	if structureErr != .None || envelope.kind != .SenderKey {
		return nil, 0, false
	}
	aad := common.makeRoomKeyAAD(
		common.RoomKeyAADFields {
			serverIdentityPublicKey = state.serverIdentityPublicKey,
			roomID = req.roomId,
			epoch = req.epoch,
			senderUserID = senderUserID,
			chainID = req.chainId,
		},
	)
	if common.verifySealedEnvelopeSignature(envelope, aad[:], senderIdentityPublicKey) != .None {
		return nil, 0, false
	}
	return MainRouterState_envelopeRecipients(envelope), len(envelope.core), true
}

// The user IDs a whole version 3 envelope's wraps name (owned), one per wrap in wrap order.
@(private = "file")
MainRouterState_envelopeRecipients :: proc(envelope: common.SealedEnvelope) -> [dynamic]int {
	recipients := make([dynamic]int, 0, envelope.wrapCount)
	for index in 0 ..< envelope.wrapCount {
		append(&recipients, common.SealedEnvelope_recipientUserID(envelope, index))
	}
	return recipients
}

// The router's check of a forward (protocol 20, pure but for the server key): a positive room,
// epoch and chain sender, 1..SEALED_ENVELOPE_MAX_BYTES of a valid version 3 RoomKeyForward
// envelope whose wraps all name one recipient, and a signature by forwarderIdentityPublicKey over
// this server, the room, the epoch, the chain's sender, the chain, forwarderUserID and that
// recipient. Returns the recipient (owned, once per wrap) and the core's length when it is valid.
MainRouterState_checkRoomKeyForward :: proc(
	state: ^MainRouterState,
	req: common.ClientRoomKeyEnvelopePayload,
	forwarderUserID: int,
	forwarderIdentityPublicKey: common.IdentityPublicKeyBytes,
) -> (
	recipients: [dynamic]int,
	coreLength: int,
	valid: bool,
) {
	if req.roomId <= 0 ||
	   req.epoch <= 0 ||
	   req.senderId <= 0 ||
	   req.senderId == forwarderUserID ||
	   len(req.envelope) == 0 ||
	   len(req.envelope) > common.SEALED_ENVELOPE_MAX_BYTES {
		return nil, 0, false
	}
	envelope, structureErr := common.checkEnvelopeV3Structure(req.envelope)
	if structureErr != .None || envelope.kind != .RoomKeyForward {
		return nil, 0, false
	}
	recipientUserID := common.SealedEnvelope_recipientUserID(envelope, 0)
	fields := common.RoomKeyForwardAADFields {
		serverIdentityPublicKey = state.serverIdentityPublicKey,
		roomID                  = req.roomId,
		epoch                   = req.epoch,
		senderUserID            = req.senderId,
		chainID                 = req.chainId,
		forwarderUserID         = forwarderUserID,
		recipientUserID         = recipientUserID,
	}
	if common.verifyRoomKeyForwardEnvelope(envelope, fields, forwarderIdentityPublicKey) != .None {
		return nil, 0, false
	}
	return MainRouterState_envelopeRecipients(envelope), len(envelope.core), true
}

MainRouterState_handleClientFetchRoomKeys :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientFetchRoomKeysPayload
	if cbor.unmarshal(payload, &req) != nil ||
	   req.roomId <= 0 ||
	   req.sinceEpoch < 0 ||
	   req.afterId < 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room key request")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseFetchRoomKeysRequest {
			userId = session.authenticatedUserID,
			roomId = req.roomId,
			sinceEpoch = req.sinceEpoch,
			afterId = req.afterId,
		},
		PendingDBRequest{requestType = .FetchRoomKeys, roomID = req.roomId},
	)
}

MainRouterState_handleClientRequestRoomKey :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientRequestRoomKeyPayload
	err := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	if err != nil ||
	   req.roomId <= 0 ||
	   req.epoch <= 0 ||
	   req.senderId <= 0 ||
	   req.senderId == session.authenticatedUserID {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ROOM_KEY_REQUEST_INVALID_MESSAGE,
		)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoomKeyRequestCheckRequest {
			requesterId = session.authenticatedUserID,
			roomId = req.roomId,
			epoch = req.epoch,
			senderId = req.senderId,
			chainId = req.chainId,
		},
		PendingDBRequest{requestType = .RoomKeyRequestCheck, roomID = req.roomId},
	)
}

// Protocol 34 (#78): the session rejects its copy of one envelope. Only the session's own
// account is ever taken off a wrap, so the limit is per session and only keeps a client from
// looping: past ROOM_KEY_REJECTS_PER_MINUTE in a minute it is refused.
MainRouterState_handleClientRejectRoomKeyEnvelope :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientRejectRoomKeyEnvelopePayload
	err := cbor.unmarshal(payload, &req)
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room request")
		return
	}
	if err != nil || req.envelopeId <= 0 {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ROOM_KEY_REQUEST_INVALID_MESSAGE,
		)
		return
	}
	if !MainRouterState_takeRoomKeyReject(session, time.tick_now()) {
		MainRouterState_sendProtocolError(pm, state, peerID, common.ROOM_KEY_REJECT_LIMIT_MESSAGE)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRejectRoomKeyEnvelopeRequest {
			userId = session.authenticatedUserID,
			envelopeId = req.envelopeId,
		},
		PendingDBRequest {
			requestType = .RejectRoomKeyEnvelope,
			targetUserID = session.authenticatedUserID,
		},
	)
}

// Counts one reject against session's limit at now: false when the minute's are used up.
MainRouterState_takeRoomKeyReject :: proc(session: ^RouterPeerSession, now: time.Tick) -> bool {
	if session.roomKeyRejects == 0 ||
	   time.tick_diff(session.roomKeyRejectWindow, now) >= time.Minute {
		session.roomKeyRejectWindow = now
		session.roomKeyRejects = 0
	}
	if session.roomKeyRejects >= common.ROOM_KEY_REJECTS_PER_MINUTE {
		return false
	}
	session.roomKeyRejects += 1
	return true
}

MainRouterState_handleRejectRoomKeyEnvelopeResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRejectRoomKeyEnvelopeResult)
	if !response.success || !resultOK || !result.rejected {
		return
	}
	// No key material, only who rejected which copy, for an operator who wonders why a chain
	// was forwarded again.
	fmt.printfln(
		"[RoomKeys] User %d rejected a key envelope of room %d (epoch %d, sender %d, " +
		"forwarder %d)",
		request.targetUserID,
		result.roomId,
		result.epoch,
		result.senderId,
		result.forwarderId,
	)
}

// The sentence for a refused envelope.
MainRouterState_roomKeyEnvelopeRefusalMessage :: proc(
	outcome: common.RoomKeyEnvelopeOutcome,
) -> string {
	switch outcome {
	case .NotMember:
		return ROOM_NOT_MEMBER_MESSAGE
	case .NotEncrypted:
		return common.ROOM_LOG_NOT_ENCRYPTED_MESSAGE
	case .StaleEpoch:
		return common.ROOM_KEY_OUT_OF_DATE_MESSAGE
	case .WrongRecipients:
		return common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE
	case .NotFullHistory:
		return common.ROOM_KEY_FORWARD_NOT_ALLOWED_MESSAGE
	case .Stored, .AlreadyHeld, .OutdatedKeys:
	}
	return ""
}

MainRouterState_handleStoreRoomKeyEnvelopeResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if result.outcome == .AlreadyHeld {
		// Another member's forward came first (design 6.6): nothing to store or answer.
		return
	}
	if result.outcome == .OutdatedKeys {
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerSealRefused,
			common.ServerSealRefusedPayload {
				roomId = request.roomID,
				epoch = request.sealEpoch,
				chainId = request.sealChainID,
				userIds = result.outdatedUserIDs,
			},
		)
		return
	}
	if result.outcome != .Stored {
		MainRouterState_sendProtocolError(
			pm,
			state,
			request.peerID,
			MainRouterState_roomKeyEnvelopeRefusalMessage(result.outcome),
		)
		return
	}
	// Each recipient's sessions get the core and that recipient's own wrap (PQ2) with its path, one
	// message for each wrap.
	leaves: [common.SEALED_ENVELOPE_MAX_WRAPS * common.ENVELOPE_TREE_HASH_SIZE]u8
	leafHashes := leaves[:len(result.recipientUserIDs) * common.ENVELOPE_TREE_HASH_SIZE]
	common.envelopeV3LeafHashes(result.wraps, leafHashes)
	tree: common.EnvelopeTree
	if !common.EnvelopeTree_build(&tree, leafHashes) {
		return
	}
	for userID, index in result.recipientUserIDs {
		path: [common.ENVELOPE_V3_PATH_MAX_BYTES]u8
		payload := common.ServerRoomKeyEnvelopePayload {
			envelope = result.stored,
		}
		payload.envelope.wrap = common.envelopeV3Wrap(result.wraps, index)
		payload.envelope.wrapPosition = u16(index)
		payload.envelope.wrapPath = common.EnvelopeTree_path(&tree, index, &path)
		MainRouterState_sendMessageToUserID(pm, state, userID, .ServerRoomKeyEnvelope, payload)
	}
}

MainRouterState_handleFetchRoomKeysResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseFetchRoomKeysResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if !result.isMember {
		MainRouterState_sendProtocolError(pm, state, request.peerID, ROOM_NOT_MEMBER_MESSAGE)
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerRoomKeys,
		common.ServerRoomKeysPayload {
			roomId = request.roomID,
			sinceEpoch = result.sinceEpoch,
			afterId = result.afterId,
			envelopes = result.envelopes,
			hasMore = result.hasMore,
			upTo = result.upTo,
		},
	)
}

MainRouterState_handleRoomKeyRequestCheckResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRoomKeyRequestCheckResult)
	if !response.success || !resultOK || !result.allowed {
		return
	}
	payload := common.ServerRoomKeyRequestPayload {
		roomId      = result.request.roomId,
		epoch       = result.request.epoch,
		chainId     = result.request.chainId,
		requesterId = result.request.requesterId,
		senderId    = result.request.senderId,
	}
	for recipientPeerID, recipientSession in state.peerSessions {
		if !recipientSession.isAuthenticated {
			continue
		}
		// From join: only the chain's sender. Full history: every member but the requester.
		asked := recipientSession.authenticatedUserID == result.request.senderId
		if result.fullHistory {
			asked = MainRouterState_hasRecipientUserID(
				result.memberUserIDs[:],
				recipientSession.authenticatedUserID,
			)
		}
		if asked {
			MainRouterState_sendPeerMessage(
				pm,
				state,
				recipientPeerID,
				.ServerRoomKeyRequest,
				payload,
			)
		}
	}
}
