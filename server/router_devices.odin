package server

import "../common"
import "core:fmt"
import "core:strings"
import "core:time"

// Devices in the router (#86, protocol 50, docs/plan/2026-12-24-multi-device.md, section 6). The
// rules are common/device_list.odin's and the statements database_devices.odin's.
//
// Sign-in: the signature in ClientAuthRequest is the device's and covers the account key it names
// (ClientSignInClaims), so the database is asked for both. A device that the server does not know
// for this account hears ServerDeviceListRequired and may send the lists
// (RouterPeerSession.isBringingLists); one that it knows not to count hears why in
// ServerDeviceRefused. Both are sealed, and an account that does not exist gets the same answers
// as a device that is not on the list. A session that brings lists is as good as a registering
// one: it counts against the same limits (router_registration_limits.odin) and is expired by the
// same sweep.
//
// When a list was stored, whoever stored it: the sessions of the account's devices that no longer
// count end at once, and everybody who may see the account hears ServerUserDevicesChanged.
//
// When a device of an account with several signs in or leaves, the account's sessions hear which
// of them are online and when each was here last (MainRouterState_tellAccountDevices).
//
// Until DEVICE_LISTS_ENABLED every device key has to be the account key, and no list is taken.

// Asks the database for the account and the device of the session at peerID. The answer is
// ResolveUserIdentity's.
MainRouterState_askForAccount :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	registering: bool,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseUserIdentityRequest {
			nickname = strings.clone(session.clientNickname),
			publicKey = session.clientIdentityPublicKey,
			adminPublicKey = state.adminPublicKey,
			hasAdminPublicKey = state.hasAdminPublicKey,
			registering = registering,
			deviceKey = session.clientDeviceKey,
			renameAccount = session.renameAccount,
			deviceLists = common.deviceListsClone(session.deviceLists[:]),
			serverIdentityPublicKey = state.serverIdentityPublicKey,
		},
		MainRouterState_identityPendingRequest(session^),
	)
}

// The device does not sign in: a last sealed ServerDeviceRefused, then the disconnect. lists is
// borrowed.
MainRouterState_refuseDevice :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	refusal: common.DeviceRefusal,
	lists: [dynamic][]u8 = nil,
) {
	if serverLogLevelIsDebug(pm.config.logLevel) {
		fmt.printfln("[Main] Device refused on peer %d: %v", peerID, refusal)
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		.ServerDeviceRefused,
		common.ServerDeviceRefusedPayload{refusal = refusal, lists = lists},
	)
	if session, ok := &state.peerSessions[peerID]; ok {
		session.isRegistering = false
		session.isBringingLists = false
		session.transport.phase = .Failed
	}
	MainRouterState_disconnectPeer(pm, peerID)
}

// The identity statement did not accept the device.
MainRouterState_handleDeviceNotAccepted :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	device: common.DatabaseSignInDevice,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok {
		return
	}
	session.deviceListsInFlight = false
	switch device.status {
	case .Accepted:
	case .Removed:
		MainRouterState_refuseDevice(pm, state, peerID, .Removed, device.lists)
	case .TooMany:
		MainRouterState_refuseDevice(pm, state, peerID, .TooManyDevices, device.lists)
	case .NotListed:
		if !common.DEVICE_LISTS_ENABLED {
			// Not reached while the gate is closed: the device that signs in has to be the account
			// key, and without a list that is always a device of the account.
			MainRouterState_refuseDevice(pm, state, peerID, .NotSupported)
			return
		}
		// A registering session's device was accepted before, so nothing it could bring helps.
		if session.isRegistering ||
		   (session.isBringingLists &&
				   session.deviceListPackets >= common.DEVICE_LIST_SIGN_IN_PACKETS_MAX) {
			MainRouterState_refuseDevice(pm, state, peerID, .NotListed)
			return
		}
		if !session.isBringingLists {
			if !MainRouterState_admitWaitingSession(pm, state, peerID) {
				return
			}
			session.isBringingLists = true
			session.bringingListsSince = time.tick_now()
			session.deviceListPackets = 0
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			peerID,
			.ServerDeviceListRequired,
			common.ServerDeviceListRequiredPayload{},
		)
	}
}

// Ends sessions that have taken too long to bring their lists. now is a parameter so tests need no
// clock.
MainRouterState_expireBringingLists :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
) {
	expired := make([dynamic]u32)
	defer delete(expired)
	for peerID, session in state.peerSessions {
		if session.isBringingLists &&
		   time.tick_diff(session.bringingListsSince, now) >=
			   common.DEVICE_LIST_SIGN_IN_SECONDS * time.Second {
			append(&expired, peerID)
		}
	}
	for peerID in expired {
		MainRouterState_refuseDevice(pm, state, peerID, .NotListed)
	}
}

// A packet from a session that was asked for its lists: only encrypted, and only
// ClientStoreDeviceLists and Ping.
MainRouterState_handleBringingListsPacket :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	packet: common.Packet,
) {
	if packet.messageType != .EncryptedPacket {
		MainRouterState_protocolViolation(pm, state, peerID, "Encrypted transport required")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isBringingLists || !common.TransportState_canEncrypt(&session.transport) {
		return
	}
	innerPacket, openOK := common.openPacketForSession(&session.transport, packet)
	if !openOK {
		MainRouterState_protocolViolation(pm, state, peerID, "Failed to open encrypted packet")
		return
	}
	defer common.wipeAndDeleteBytes(&innerPacket.payload)
	MainRouterState_setPeerSession(state, peerID, session)
	#partial switch innerPacket.messageType {
	case .ClientStoreDeviceLists:
		MainRouterState_handleSignInDeviceLists(pm, state, peerID, innerPacket.payload)
	case .Ping:
	case:
		MainRouterState_protocolViolation(
			pm,
			state,
			peerID,
			"Send the device lists before anything else",
		)
	}
}

@(private = "file")
MainRouterState_handleSignInDeviceLists :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok ||
	   session.deviceListsInFlight ||
	   session.deviceListPackets >= common.DEVICE_LIST_SIGN_IN_PACKETS_MAX {
		MainRouterState_protocolViolation(pm, state, peerID, "Unexpected device lists")
		return
	}
	req: common.ClientStoreDeviceListsPayload
	decoded := routerDecode(payload, &req)
	defer common.ClientStoreDeviceListsPayload_deinit(&req)
	accountKey, valid := common.deviceListsAccount(req.lists[:])
	if !decoded ||
	   req.hasBundle ||
	   !valid ||
	   accountKey != session.clientIdentityPublicKey {
		MainRouterState_protocolViolation(pm, state, peerID, common.DEVICE_LISTS_INVALID_MESSAGE)
		return
	}
	session.deviceListPackets += 1
	session.deviceListsInFlight = true
	for list in req.lists {
		append(&session.deviceLists, list)
	}
	clear(&req.lists)
	MainRouterState_askForAccount(pm, state, peerID, session.registering)
}

// ---------------------------------------------------------------------------------------------
// Authenticated sessions.

// Takes one of the session's DEVICE_LIST_PACKETS_PER_MINUTE.
@(private = "file")
MainRouterState_takeDeviceListPacket :: proc(session: ^RouterPeerSession, now: time.Tick) -> bool {
	if session.deviceListPackets == 0 ||
	   time.tick_diff(session.deviceListWindow, now) >= time.Minute {
		session.deviceListWindow = now
		session.deviceListPackets = 0
	}
	if session.deviceListPackets >= common.DEVICE_LIST_PACKETS_PER_MINUTE {
		return false
	}
	session.deviceListPackets += 1
	return true
}

// The bundle in ClientStoreDeviceLists: of a device of the session's own account that is active in
// the lists of the same packet, which are all the lists that it may name.
@(private = "file")
MainRouterState_checkBundleWithLists :: proc(
	state: ^MainRouterState,
	session: ^RouterPeerSession,
	accountKey: common.IdentityPublicKeyBytes,
	req: ^common.ClientStoreDeviceListsPayload,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	ok: bool,
) {
	if accountKey != session.clientIdentityPublicKey ||
	   req.bundle.bundleVersion != common.KEY_BUNDLE_VERSION_DEVICE ||
	   req.bundle.createdAt > u64(max(i64)) {
		return {}, false
	}
	req.bundle.userId = session.authenticatedUserID
	known := common.KnownDeviceLists_init(accountKey)
	defer common.KnownDeviceLists_deinit(&known)
	for list in req.lists {
		if _, err := common.KnownDeviceLists_learn(&known, list); err != .None {
			return {}, false
		}
	}
	result, device, err := common.checkUserKeyBundle(
		&req.bundle,
		state.serverIdentityPublicKey,
		&known,
	)
	return device.deviceKey, err == .None && result == .Valid
}

MainRouterState_handleClientStoreDeviceLists :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated device request")
		return
	}
	refusal := ""
	req: common.ClientStoreDeviceListsPayload
	defer common.ClientStoreDeviceListsPayload_deinit(&req)
	accountKey: common.IdentityPublicKeyBytes
	deviceKey: common.DevicePublicKeyBytes
	if !common.DEVICE_LISTS_ENABLED {
		refusal = common.DEVICE_LISTS_NOT_SUPPORTED_MESSAGE
	} else if !MainRouterState_takeDeviceListPacket(session, time.tick_now()) {
		refusal = common.DEVICE_LISTS_RATE_MESSAGE
	} else {
		valid := routerDecode(payload, &req)
		if valid {
			accountKey, valid = common.deviceListsAccount(req.lists[:])
		}
		if valid && req.hasBundle {
			deviceKey, valid = MainRouterState_checkBundleWithLists(
				state,
				session,
				accountKey,
				&req,
			)
		}
		if !valid {
			refusal = common.DEVICE_LISTS_INVALID_MESSAGE
		}
	}
	if len(refusal) > 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, refusal)
		return
	}
	// Too many key changes do not keep a list out: it may remove a device. The bundle can come
	// again alone.
	keyChange: EncryptionKeyChange
	if req.hasBundle {
		keyChange, req.hasBundle = MainRouterState_takeEncryptionKeyChange(
			state,
			{session.authenticatedUserID, deviceKey},
			req.bundle,
			time.tick_now(),
		)
		if !req.hasBundle {
			MainRouterState_sendProtocolError(
				pm,
				state,
				peerID,
				common.ENCRYPTION_KEY_RATE_MESSAGE,
			)
		}
	}
	// The request takes the lists; the database side frees them.
	lists := req.lists
	req.lists = nil
	MainRouterState_askForDevices(
		pm,
		state,
		peerID,
		common.DatabaseDevicesRequest {
			action = .Store,
			requesterUserId = session.authenticatedUserID,
			accountKey = accountKey,
			lists = lists,
			bundle = req.bundle,
			hasBundle = req.hasBundle,
			deviceKey = deviceKey,
			serverIdentityPublicKey = state.serverIdentityPublicKey,
		},
		keyChange,
	)
}

MainRouterState_handleClientFetchDeviceLists :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated device request")
		return
	}
	if !RequestBucket_take(
		&session.deviceListFetches,
		common.DEVICE_LIST_FETCHES_BURST,
		common.DEVICE_LIST_FETCHES_PER_SECOND,
		time.tick_now(),
	) {
		MainRouterState_sendProtocolError(pm, state, peerID, common.DEVICE_LISTS_RATE_MESSAGE)
		return
	}
	req: common.ClientFetchDeviceListsPayload
	decoded := routerDecode(payload, &req)
	if !decoded ||
	   req.userId <= 0 ||
	   len(req.names) == 0 ||
	   len(req.names) > common.DEVICE_LISTS_SERVED_MAX {
		common.ClientFetchDeviceListsPayload_deinit(&req)
		MainRouterState_sendProtocolError(pm, state, peerID, common.DEVICE_LISTS_INVALID_MESSAGE)
		return
	}
	MainRouterState_askForDevices(
		pm,
		state,
		peerID,
		common.DatabaseDevicesRequest {
			action = .Fetch,
			requesterUserId = session.authenticatedUserID,
			userId = req.userId,
			names = req.names,
		},
	)
}

// Once for each sign-in, which gives one number: every confirmation is a write.
MainRouterState_handleClientConfirmSignIn :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated device request")
		return
	}
	req: common.ClientConfirmSignInPayload
	if session.signInConfirmed ||
	   !routerDecode(payload, &req) ||
	   req.number == 0 ||
	   req.number > common.SIGN_IN_NUMBER_MAX {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.SIGN_IN_NUMBER_INVALID_MESSAGE,
		)
		return
	}
	session.signInConfirmed = true
	MainRouterState_askForDevices(
		pm,
		state,
		peerID,
		common.DatabaseDevicesRequest {
			action = .ConfirmSignIn,
			requesterUserId = session.authenticatedUserID,
			deviceKey = session.clientDeviceKey,
			number = req.number,
		},
	)
}

// Takes what request owns. The answer comes even if the session is gone by then: others must hear
// of a stored list.
@(private = "file")
MainRouterState_askForDevices :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	request: common.DatabaseDevicesRequest,
	keyChange := EncryptionKeyChange{},
) {
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .Devices,
			sessionID = state.peerSessions[peerID].sessionID,
			devicesAction = request.action,
			keyChange = keyChange,
		},
	)
}

MainRouterState_handleDevicesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseDevicesResult)
	failed := !response.success || !resultOK
	if request.devicesAction == .Left {
		if !failed {
			MainRouterState_tellAccountDevices(pm, state, result.userId, result.seen)
		}
		return
	}
	MainRouterState_settleEncryptionKeyChange(state, request.keyChange, result.published.stored)
	session, asking := MainRouterState_askingSession(state, request.peerID, request.sessionID)
	// A confirmation has no answer, not even that it failed: the next sign-in's follows.
	if asking && session.isAuthenticated && request.devicesAction != .ConfirmSignIn {
		if failed {
			MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK)
			return
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerDeviceLists,
			common.ServerDeviceListsPayload {
				userId = result.userId,
				result = result.result,
				lists = result.lists,
			},
		)
		MainRouterState_sendBundleRefusal(pm, state, request.peerID, result.published.refusal)
	}
	if failed {
		return
	}
	MainRouterState_devicesChanged(pm, state, result.changed)
	MainRouterState_noteEncryptionKey(state, result.published)
	MainRouterState_sendKeyChanged(pm, state, result.published)
}

// Protocol 57: tells every session of the account which of its devices are online and when each was
// here last. seen (borrowed) is what the database says of them.
MainRouterState_tellAccountDevices :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	seen: [dynamic]common.AccountDevice,
) {
	if len(seen) < 2 {
		return
	}
	peerIDs := make([dynamic]u32)
	defer delete(peerIDs)
	for peerID, &session in state.peerSessions {
		if !session.isAuthenticated || session.authenticatedUserID != userID {
			continue
		}
		session.sharesAccount = true
		append(&peerIDs, peerID)
		for &device in seen {
			device.isOnline ||= device.deviceKey == session.clientDeviceKey
		}
	}
	for peerID in peerIDs {
		MainRouterState_sendPeerMessage(
			pm,
			state,
			peerID,
			.ServerAccountDevices,
			common.ServerAccountDevicesPayload{devices = seen},
		)
	}
}

// ended (borrowed) was signed in and is no longer: the account's other devices are told when that
// device was here last. An account with one device costs nothing.
MainRouterState_noteDeviceLeft :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	ended: RouterPeerSession,
) {
	if !ended.sharesAccount {
		return
	}
	for _, session in state.peerSessions {
		if session.isAuthenticated &&
		   session.authenticatedUserID == ended.authenticatedUserID &&
		   session.clientDeviceKey == ended.clientDeviceKey {
			return
		}
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		common.DatabaseDevicesRequest {
			action = .Left,
			requesterUserId = ended.authenticatedUserID,
			deviceKey = ended.clientDeviceKey,
		},
		PendingDBRequest{requestType = .Devices, devicesAction = .Left},
	)
}

// A list was stored: ends the sessions of the account's devices that no longer count, and tells
// everybody who may see the account. Does nothing if none was.
MainRouterState_devicesChanged :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	change: common.DatabaseDevicesChange,
) {
	if !change.stored {
		return
	}
	if change.droppedBundles {
		// Every device that is left has to publish new keys now, which must not cost it a change.
		// The account cannot make many of these: each takes a removal, or a device's place.
		for device in change.devices {
			MainRouterState_returnEncryptionKeyChange(state, {change.userId, device.deviceKey})
		}
	}
	refusals := [?]struct {
		status:  common.DatabaseDeviceStatus,
		refusal: common.DeviceRefusal,
	}{{.Removed, .Removed}, {.TooMany, .TooManyDevices}, {.NotListed, .NotListed}}
	for refused in refusals {
		peerIDs := make([dynamic]u32)
		defer delete(peerIDs)
		for peerID, session in state.peerSessions {
			if session.isAuthenticated &&
			   session.authenticatedUserID == change.userId &&
			   common.signInDeviceStatus(
				   change.accountKey,
				   change.devices[:],
				   session.clientDeviceKey,
			   ) ==
				   refused.status {
				append(&peerIDs, peerID)
			}
		}
		MainRouterState_endSessions(
			pm,
			state,
			change.userId,
			peerIDs[:],
			.ServerDeviceRefused,
			common.ServerDeviceRefusedPayload{refusal = refused.refusal, lists = change.lists},
		)
	}
	// Protocol 55: with the lists, so that whoever is in a room with the account need not ask for
	// them.
	for update in change.roomUpdates {
		MainRouterState_sendRoomLogUpdate(pm, state, update)
	}
	MainRouterState_sendAboutUser(
		pm,
		state,
		change.userId,
		MainRouterState_userIsRestricted(state, change.userId),
		0,
		MainRouterVisibilityPayload{kind = .DevicesChanged, devicesUserID = change.userId},
	)
}

// Protocol 55 (docs/plan/2026-12-24-multi-device.md, 8.1): how long before the connection was lost
// a device list can have been stored whose answer was lost with it. Much longer than any request
// takes; what everybody has heard of already costs only another look at the account's keys.
DEVICES_LOST_ANSWER_SECONDS :: 3600

// At a start and whenever the database is back: has the member logs told about devices, and after a
// lost connection finds out which accounts have new device lists.
MainRouterState_repairDevices :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	changedWithinSeconds := 0
	if state.databaseLostAt != {} {
		lost := time.tick_since(state.databaseLostAt)
		changedWithinSeconds = int(time.duration_seconds(lost)) + DEVICES_LOST_ANSWER_SECONDS
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		common.DatabaseRepairDevicesRequest {
			changedWithinSeconds = changedWithinSeconds,
			serverIdentityPublicKey = state.serverIdentityPublicKey,
		},
		PendingDBRequest{requestType = .RepairDevices},
	)
}

MainRouterState_handleRepairDevicesResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRepairDevicesResult)
	for update in result.roomUpdates {
		MainRouterState_sendRoomLogUpdate(pm, state, update)
	}
	if !response.success || !resultOK || result.incomplete {
		MainRouterState_databaseChangesFailed(state, request, response.message)
		return
	}
	MainRouterState_databaseChangesWorked(state)
	for change in result.changes {
		MainRouterState_devicesChanged(pm, state, change)
	}
	state.databaseLostAt = {}
}
