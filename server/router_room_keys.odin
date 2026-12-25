package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:time"

// Sender chains in encrypted rooms (protocol 19, e2ee-design.md 6.4): ClientRoomKeyEnvelope,
// ClientFetchRoomKeys and ClientRequestRoomKey. The router checks what needs no database (the
// shape, the envelope's structure and kind, and its signature by the session's device over every
// field of the room key AAD) and the database worker decides the rest in one statement
// (database_room_keys.odin):
//
// - A stored envelope goes out as ServerRoomKeyEnvelope to every session of the devices its wraps
//   are for, and to nobody else.
// - A fetch is answered with ServerRoomKeys to the requester only, with the envelopes that hold
//   a wrap for its device.
// - Protocol 40 (#247, post-quantum design 5.3, PQ2): the database keeps the core and each wrap
//   apart, and every recipient gets the core and its own wrap (RoomKeyEnvelope.wrap), never
//   another's. The server never runs ML-KEM.
// - Protocol 49 (#85, forward secrecy design 7.1): only version 3 envelopes are taken
//   (common.checkEnvelopeV3Structure: the core, and the wraps' order and the root over them). A
//   wrap goes out with its position and its path to that root. The database stores an envelope
//   only while every wrap names a current key of its account; otherwise the session gets
//   ServerSealRefused with the accounts, and nobody else hears of it.
// - A key request that passes its check (both accounts members of the encrypted room, the
//   chain stored) is relayed as ServerRoomKeyRequest to the device whose chain it is. One that does
//   not is dropped without an answer: the requester keeps waiting, which is all it could do with a
//   refusal.
// - Full history (protocol 20, design 6.6): a ClientRoomKeyEnvelope whose senderId names
//   another account is a RoomKeyForward of that account's chain, signed by the session under
//   the forward AAD, with wraps for one account only (the recipient the AAD names); the database
//   stores it only in a Full history room for a stored chain, and drops it silently when every
//   device it is for already holds the chain. In a Full history room a key request goes to every
//   session of every member, so whoever holds the chain can forward it.
// - Protocol 34 (#78): ClientRejectRoomKeyEnvelope takes the session's device off the wraps of
//   one stored envelope of a chain that is not its own (the database checks that in the statement
//   that changes it), so the next forward or re-seal for it is stored. At most
//   ROOM_KEY_REJECTS_PER_MINUTE per session; nothing is answered.
// - Protocol 55 (#86, docs/plan/2026-12-24-multi-device.md, 7.1 and 8.2): every chain is one
//   device's, and an envelope names it and the entry that the member log has at its epoch. One with
//   more wraps than ENVELOPE_PART_WRAPS_MAX comes in parts (router_envelope_parts.odin).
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
	valid: bool
	if len(req.leafHashes) > 0 {
		valid = MainRouterState_beginRoomKeyUpload(state, peerID, &req)
	} else {
		valid = MainRouterState_storeRoomKeyEnvelope(
			pm,
			state,
			peerID,
			&req,
			common.ENVELOPE_PART_WRAPS_MAX,
		)
	}
	if !valid {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE,
		)
	}
}

// Checks a whole envelope of at most wrapsMax wraps and hands it to the database, which takes
// req.envelope. False when it is refused.
MainRouterState_storeRoomKeyEnvelope :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	req: ^common.ClientRoomKeyEnvelopePayload,
	wrapsMax: int,
) -> bool {
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok {
		return false
	}
	coreLength := MainRouterState_checkRoomKeyEnvelope(state, req^, session, wrapsMax) or_return
	forward := req.senderId != 0 && req.senderId != session.authenticatedUserID
	request := common.DatabaseStoreRoomKeyEnvelopeRequest {
		senderId         = forward ? req.senderId : session.authenticatedUserID,
		roomId           = req.roomId,
		epoch            = req.epoch,
		chainId          = req.chainId,
		envelope         = req.envelope,
		forwarderId      = forward ? session.authenticatedUserID : 0,
		coreLength       = coreLength,
		logHash          = req.logHash,
		deviceKey        = req.deviceKey,
		sessionDeviceKey = session.clientDeviceKey,
		signer           = req.signer,
	}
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
	return true
}

// The first packet of an envelope that comes in parts (router_envelope_parts.odin), which ends an
// upload before it. A forward is for one account and always small enough to come whole. False when
// it is refused.
@(private = "file")
MainRouterState_beginRoomKeyUpload :: proc(
	state: ^MainRouterState,
	peerID: u32,
	req: ^common.ClientRoomKeyEnvelopePayload,
) -> bool {
	session, ok := &state.peerSessions[peerID]
	if !ok {
		return false
	}
	EnvelopeUpload_deinit(&session.upload)
	if req.senderId != 0 && req.senderId != session.authenticatedUserID {
		return false
	}
	parts, envelope, err := common.EnvelopeParts_begin(
		req.envelope,
		req.leafHashes,
		keepWraps = true,
	)
	if err != .None {
		return false
	}
	if !MainRouterState_checkRoomKeySignature(state, req^, envelope, session^) {
		common.EnvelopeParts_deinit(&parts)
		return false
	}
	header := req^
	header.envelope = nil
	header.leafHashes = nil
	session.upload = EnvelopeUpload {
		kind    = .RoomKey,
		lastAt  = time.tick_now(),
		roomKey = header,
		parts   = parts,
	}
	return true
}

// The router's check of a whole key envelope (pure but for the server key): a positive room and
// epoch, a valid version 3 envelope (its wraps in order and under the root) of not more wraps than
// one packet may have (wrapsMax) unless it came in parts, and the signature. A forward (protocol
// 20: senderId names another account) has wraps for one account only. Returns the core's length
// when it is valid.
MainRouterState_checkRoomKeyEnvelope :: proc(
	state: ^MainRouterState,
	req: common.ClientRoomKeyEnvelopePayload,
	session: RouterPeerSession,
	wrapsMax: int,
) -> (
	coreLength: int,
	valid: bool,
) {
	if len(req.envelope) == 0 || len(req.envelope) > common.SEALED_ENVELOPE_MAX_BYTES {
		return 0, false
	}
	envelope, structureErr := common.checkEnvelopeV3Structure(req.envelope)
	if structureErr != .None ||
	   envelope.wrapCount > wrapsMax ||
	   !MainRouterState_checkRoomKeySignature(state, req, envelope, session) {
		return 0, false
	}
	return len(envelope.core), true
}

// The fields and the signature over the core, by the session's device: for a chain of the session's
// account a SenderKey envelope over this server, the room, the epoch, the account and the chain,
// for another's a RoomKeyForward, which also names the forwarder and the only recipient. Both name
// the log's entry at the epoch and the device whose chain it is (protocol 55).
@(private = "file")
MainRouterState_checkRoomKeySignature :: proc(
	state: ^MainRouterState,
	req: common.ClientRoomKeyEnvelopePayload,
	envelope: common.SealedEnvelope,
	session: RouterPeerSession,
) -> bool {
	if req.roomId <= 0 ||
	   req.epoch <= 0 ||
	   req.senderId < 0 ||
	   req.logHash == {} ||
	   req.deviceKey == {} {
		return false
	}
	signer := RouterPeerSession_signerKey(session, req.signer) or_return
	binding := common.RoomKeyBinding {
		logHash        = req.logHash,
		chainDeviceKey = req.deviceKey,
	}
	if req.senderId != 0 && req.senderId != session.authenticatedUserID {
		fields := common.RoomKeyForwardAADFields {
			serverIdentityPublicKey = state.serverIdentityPublicKey,
			roomID                  = req.roomId,
			epoch                   = req.epoch,
			senderUserID            = req.senderId,
			chainID                 = req.chainId,
			forwarderUserID         = session.authenticatedUserID,
			recipientUserID         = common.SealedEnvelope_recipientUserID(envelope, 0),
			binding                 = binding,
		}
		return common.verifyRoomKeyForwardEnvelope(envelope, fields, signer) == .None
	}
	fields := common.RoomKeyAADFields {
		serverIdentityPublicKey = state.serverIdentityPublicKey,
		roomID                  = req.roomId,
		epoch                   = req.epoch,
		senderUserID            = session.authenticatedUserID,
		chainID                 = req.chainId,
		binding                 = binding,
	}
	buffer: common.E2EEAADBuffer
	aad := common.writeRoomKeyAAD(fields, &buffer)
	return(
		envelope.kind == .SenderKey &&
		common.verifySealedEnvelopeSignature(envelope, aad, signer) == .None \
	)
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
			reader = RouterPeerSession_reader(session),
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
	   req.senderId <= 0 {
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

// Protocol 34 (#78): the session rejects its copy of one envelope. Only wraps for the session's own
// device are ever taken off, so the limit is per session and only keeps a client from looping: past
// ROOM_KEY_REJECTS_PER_MINUTE in a minute it is refused.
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
			reader = RouterPeerSession_reader(session^),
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
	case .WrongRecipients, .OtherDevice:
		return common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE
	case .UnknownDevice:
		return common.ROOM_DEVICE_UNKNOWN_MESSAGE
	case .UnknownSigner:
		return common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE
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
		// Every device that it is for has the chain, by another member's forward (design 6.6):
		// nothing to store or answer.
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
	// Every device that is connected gets the core and its own wrap (PQ2) with its path.
	leaves: [common.SEALED_ENVELOPE_MAX_WRAPS * common.ENVELOPE_TREE_HASH_SIZE]u8
	wrapCount := len(result.wraps) / common.ENVELOPE_V3_WRAP_SIZE
	leafHashes := leaves[:wrapCount * common.ENVELOPE_TREE_HASH_SIZE]
	common.envelopeV3LeafHashes(result.wraps, leafHashes)
	tree: common.EnvelopeTree
	if !common.EnvelopeTree_build(&tree, leafHashes) {
		return
	}
	payload := common.ServerRoomKeyEnvelopePayload {
		envelope = result.stored,
	}
	for recipientPeerID, session in state.peerSessions {
		if !session.isAuthenticated {
			continue
		}
		for recipient in result.recipients {
			if recipient.userId != session.authenticatedUserID ||
			   recipient.deviceKey != session.clientDeviceKey ||
			   recipient.position >= wrapCount {
				continue
			}
			path: [common.ENVELOPE_V3_PATH_MAX_BYTES]u8
			payload.envelope.wrap = common.envelopeV3Wrap(result.wraps, recipient.position)
			payload.envelope.wrapPosition = u16(recipient.position)
			payload.envelope.wrapPath = common.EnvelopeTree_path(&tree, recipient.position, &path)
			MainRouterState_sendPeerMessage(
				pm,
				state,
				recipientPeerID,
				.ServerRoomKeyEnvelope,
				payload,
			)
		}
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

// Protocol 55: in a From join room the device whose chain it is is asked, or, while it is not
// connected, the other devices of its account, which have the chain too. In a Full history room
// every member's devices are. The device that asks is not, but others of its account are.
MainRouterState_handleRoomKeyRequestCheckResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRoomKeyRequestCheckResult)
	requester, asking := MainRouterState_getPeerSession(state, request.peerID)
	if !response.success || !resultOK || !result.allowed || !asking {
		return
	}
	payload := common.ServerRoomKeyRequestPayload {
		roomId      = result.request.roomId,
		epoch       = result.request.epoch,
		chainId     = result.request.chainId,
		requesterId = result.request.requesterId,
		senderId    = result.request.senderId,
		deviceKey   = requester.clientDeviceKey,
	}
	mayHaveChain :: proc(
		session: RouterPeerSession,
		requester: RouterPeerSession,
		result: common.DatabaseRoomKeyRequestCheckResult,
	) -> bool {
		if !session.isAuthenticated ||
		   (session.authenticatedUserID == requester.authenticatedUserID &&
				   session.clientDeviceKey == requester.clientDeviceKey) {
			return false
		}
		if result.fullHistory {
			return MainRouterState_hasRecipientUserID(
				result.memberUserIDs[:],
				session.authenticatedUserID,
			)
		}
		return session.authenticatedUserID == result.request.senderId
	}
	ownerIsHere := false
	for _, session in state.peerSessions {
		if !result.fullHistory &&
		   mayHaveChain(session, requester, result) &&
		   session.clientDeviceKey == result.chainDeviceKey {
			ownerIsHere = true
		}
	}
	for recipientPeerID, session in state.peerSessions {
		if mayHaveChain(session, requester, result) &&
		   (!ownerIsHere || session.clientDeviceKey == result.chainDeviceKey) {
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
