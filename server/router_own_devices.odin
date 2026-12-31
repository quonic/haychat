package server

import "../common"
import "core:fmt"
import "core:time"

// Messages between the computers of one account in the router (#86 package MD6, protocol 59,
// docs/plan/2026-12-24-multi-device.md, sections 11.4 and 12.2). The rules are
// common/own_device_protocol.odin's, the statements database_own_devices.odin's.
//
// The router checks what needs no database: that a message is one, signed by the session's device
// for the account's own user ID. It cannot read any of them, and nobody but the account's devices
// hears that they exist. A message that was stored goes at once to the sessions of the devices that
// it is for. They confirm it like one that they asked for, and until then it waits for them.

OWN_DEVICES_EXPIRE_INTERVAL :: time.Hour

MainRouterState_handleClientOwnDeviceMessage :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientOwnDeviceMessagePayload
	decoded := routerDecode(payload, &req)
	defer common.ClientOwnDeviceMessagePayload_deinit(&req)
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated || !decoded {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.OWN_DEVICE_REQUEST_INVALID_MESSAGE,
		)
		return
	}
	refusal := common.OwnDeviceMessageResult.Stored
	if !RequestBucket_take(
		&session.ownDeviceMessages,
		common.OWN_DEVICE_MESSAGES_BURST,
		common.OWN_DEVICE_MESSAGES_PER_SECOND,
		time.tick_now(),
	) {
		refusal = .TooFast
	} else if !RouterPeerSession_sentOwnDeviceMessage(session^, state, req) {
		refusal = .Invalid
	}
	if refusal != .Stored {
		MainRouterState_sendPeerMessage(
			pm,
			state,
			peerID,
			.ServerOwnDeviceMessageResult,
			common.ServerOwnDeviceMessageResultPayload{number = req.number, result = refusal},
		)
		return
	}
	// The request takes the envelope; the database side frees it.
	envelope := req.envelope
	req.envelope = nil
	MainRouterState_askForOwnDevices(
		pm,
		state,
		peerID,
		common.DatabaseOwnDevicesRequest {
			action = .Store,
			urgent = req.urgent,
			envelope = envelope,
			signer = req.signer,
		},
		req.number,
	)
}

// Whether req is a whole message that the session's device signed, for devices of its account.
@(private = "file")
RouterPeerSession_sentOwnDeviceMessage :: proc(
	session: RouterPeerSession,
	state: ^MainRouterState,
	req: common.ClientOwnDeviceMessagePayload,
) -> bool {
	if len(req.envelope) > common.OWN_DEVICE_ENVELOPE_MAX_BYTES {
		return false
	}
	signer, signerOK := RouterPeerSession_signerKey(session, req.signer)
	envelope, err := common.checkEnvelopeV3Structure(req.envelope)
	if !signerOK || err != .None {
		return false
	}
	fields := common.OwnDeviceAADFields {
		serverIdentityPublicKey = state.serverIdentityPublicKey,
		accountKey              = session.clientIdentityPublicKey,
		deviceKey               = session.clientDeviceKey,
	}
	return(
		common.verifyOwnDeviceEnvelope(envelope, fields, signer, session.authenticatedUserID) ==
		.None \
	)
}

MainRouterState_handleClientFetchOwnDeviceMessages :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientFetchOwnDeviceMessagesPayload
	decoded := routerDecode(payload, &req)
	if !MainRouterState_admitOwnDevicesRequest(pm, state, peerID, decoded && req.afterId >= 0) {
		return
	}
	MainRouterState_askForOwnDevices(
		pm,
		state,
		peerID,
		common.DatabaseOwnDevicesRequest{action = .Fetch, afterId = req.afterId},
	)
}

MainRouterState_handleClientConfirmOwnDeviceMessages :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientConfirmOwnDeviceMessagesPayload
	decoded := routerDecode(payload, &req)
	defer common.ClientConfirmOwnDeviceMessagesPayload_deinit(&req)
	valid :=
		decoded &&
		len(req.ids) <= common.OWN_DEVICE_CONFIRMED_MAX &&
		(len(req.ids) > 0 || req.missed)
	if !MainRouterState_admitOwnDevicesRequest(pm, state, peerID, valid) {
		return
	}
	ids := req.ids
	req.ids = nil
	MainRouterState_askForOwnDevices(
		pm,
		state,
		peerID,
		common.DatabaseOwnDevicesRequest{action = .Confirm, ids = ids, missed = req.missed},
	)
}

// The limits of a request that has no answer of its own to be refused with. One that comes too fast
// is dropped without a word: the client asks and confirms again.
@(private = "file")
MainRouterState_admitOwnDevicesRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	valid: bool,
) -> bool {
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated || !valid {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.OWN_DEVICE_REQUEST_INVALID_MESSAGE,
		)
		return false
	}
	return RequestBucket_take(
		&session.ownDeviceRequests,
		common.OWN_DEVICE_REQUESTS_BURST,
		common.OWN_DEVICE_REQUESTS_PER_SECOND,
		time.tick_now(),
	)
}

// Takes what request owns, and names the session's device in it. The answer comes even if the
// session is gone by then: the other devices must hear of a stored message.
@(private = "file")
MainRouterState_askForOwnDevices :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	request: common.DatabaseOwnDevicesRequest,
	number: u64 = 0,
) {
	session := &state.peerSessions[peerID]
	request := request
	request.userId = session.authenticatedUserID
	request.deviceKey = session.clientDeviceKey
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .OwnDevices,
			sessionID = session.sessionID,
			requesterUserID = session.authenticatedUserID,
			ownDevicesAction = request.action,
			ownDeviceMessage = number,
		},
	)
}

// The sender keeps its message and tries again later. Nothing else about these is answered: whoever
// asked for what waits asks again.
MainRouterState_ownDevicesFailed :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
) {
	if request.ownDevicesAction != .Store {
		return
	}
	session, asking := MainRouterState_askingSession(state, request.peerID, request.sessionID)
	if asking && session.isAuthenticated {
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerOwnDeviceMessageResult,
			common.ServerOwnDeviceMessageResultPayload {
				number = request.ownDeviceMessage,
				result = .Failed,
			},
		)
	}
}

MainRouterState_handleOwnDevicesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseOwnDevicesResult)
	if !response.success || !resultOK {
		MainRouterState_ownDevicesFailed(pm, state, request)
		return
	}
	session, asking := MainRouterState_askingSession(state, request.peerID, request.sessionID)
	asking &&= session.isAuthenticated
	switch request.ownDevicesAction {
	case .Store:
		if asking {
			MainRouterState_sendPeerMessage(
				pm,
				state,
				request.peerID,
				.ServerOwnDeviceMessageResult,
				common.ServerOwnDeviceMessageResultPayload {
					number = request.ownDeviceMessage,
					result = result.result,
					full = result.full,
				},
			)
		}
		if result.result == .Stored {
			MainRouterState_sendOwnDeviceMessage(pm, state, request.requesterUserID, result)
		}
	case .Fetch:
		if asking {
			MainRouterState_sendPeerMessage(
				pm,
				state,
				request.peerID,
				.ServerOwnDeviceMessages,
				common.ServerOwnDeviceMessagesPayload {
					messages = result.messages,
					isPage = true,
					hasMore = result.hasMore,
					missed = result.missed,
				},
			)
		}
	case .Confirm:
	case .Expire:
		if result.expired > 0 && serverLogLevelIsDebug(pm.config.logLevel) {
			fmt.printfln(
				"[Main] Dropped %d messages between computers of one account that nobody " +
				"came for in %d days",
				result.expired,
				common.OWN_DEVICE_MESSAGE_DAYS_MAX,
			)
		}
		if result.expired >= DATABASE_OWN_DEVICES_EXPIRE_MAX {
			state.nextOwnDevicesExpiry = time.tick_now()
		}
	}
}

// A message that was just stored, to the sessions of the devices that it is for.
@(private = "file")
MainRouterState_sendOwnDeviceMessage :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	stored: common.DatabaseOwnDevicesResult,
) {
	messages := make([dynamic]common.OwnDeviceMessage, 1, context.temp_allocator)
	messages[0] = {
		id       = stored.id,
		envelope = stored.core,
		signer   = stored.signer,
	}
	for peerID, session in state.peerSessions {
		if !session.isAuthenticated || session.authenticatedUserID != userID {
			continue
		}
		messages[0].ownWrap = common.directMessageWrapOf(
			stored.recipients[:],
			userID,
			session.clientDeviceKey,
		)
		if len(messages[0].ownWrap) == 0 {
			continue
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			peerID,
			.ServerOwnDeviceMessages,
			common.ServerOwnDeviceMessagesPayload{messages = messages},
		)
	}
}

// Runs on every main loop pass: drops what is too old at startup and then hourly, but not while
// there is no database to do it in.
MainRouterState_ownDevicesTick :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
) {
	if state.databaseDisconnected || time.tick_diff(state.nextOwnDevicesExpiry, now) < 0 {
		return
	}
	state.nextOwnDevicesExpiry = time.tick_add(now, OWN_DEVICES_EXPIRE_INTERVAL)
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		common.DatabaseOwnDevicesRequest{action = .Expire},
		PendingDBRequest{requestType = .OwnDevices, ownDevicesAction = .Expire},
	)
}
