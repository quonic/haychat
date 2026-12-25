package server

import "../common"
import "core:crypto/hash"
import "core:encoding/cbor"
import "core:time"

// Account encryption keys (protocol 16, e2ee-design.md 3.1-3.2):
//
// - ClientPublishEncryptionKey: the bundle is verified against the session's own device key for
//   its account and this server (common.checkDeviceKeyBundleOf, protocol 50, #86), so a device
//   can only publish a key signed by itself. It has an ML-KEM-768 key that passes its encoding
//   check. Then it is stored (database_encryption_keys.odin) unless the database refuses it
//   (common.EncryptionKeyRefusal): an identical bundle changes nothing, and a first or different
//   bundle is sent to every authenticated session as ServerUserKeyChanged. Protocol 49 (#85,
//   forward secrecy design 7.1): since that also makes everybody in a call with the account send
//   a new voice key, a device has an allowance of common.ENCRYPTION_KEY_CHANGES_MAX changes,
//   which grows back by one a minute (MainRouterState_takeEncryptionKeyChange). A bundle in
//   ClientStoreDeviceLists counts for the same allowance. Past it the publish is refused with
//   ENCRYPTION_KEY_RATE_MESSAGE, which clients answer by publishing again a minute later.
// - ClientFetchUserKeys: 1..USER_KEYS_FETCH_MAX distinct positive IDs, answered with
//   ServerUserKeys (the bundles, and the requested IDs that have none). Protocol 25 (D17,
//   #103): an account the requester may not see is listed in missingUserIds exactly like an
//   unknown ID (DATABASE_FETCH_USER_KEYS_VISIBLE_SQL). Protocol 43 (#260): a visible account
//   whose stored bundle is version 1 is in outdatedUserIds instead.
// - ClientFetchUserKeyDigests (protocol 43, #259): the same request and rules, answered with the
//   bundles' digests (ServerUserKeyDigests). The database statement is the fetch's own with
//   other columns, so it shows nothing a fetch would not.
//
// All decode with the heap as CBOR's temporary allocator: fixed-size byte strings are decoded
// through it, and the router never frees the temporary allocator.

ENCRYPTION_KEY_UNAUTHENTICATED_MESSAGE :: "Unauthenticated encryption key request"

// Whose key changes are counted: the account's device that signed the bundle, whoever sent it.
EncryptionKeyDevice :: struct {
	userID:    int,
	deviceKey: common.DevicePublicKeyBytes,
}

// A change taken from a device's allowance for a bundle that waits for the database: the device,
// and the SHA-256 over the bundle (everything signed and the signature). Zero for a bundle that
// cost nothing.
EncryptionKeyChange :: struct {
	device:    EncryptionKeyDevice,
	published: [32]u8,
}

// A device's publish allowance: the bundle of it that was stored last, as in EncryptionKeyChange,
// and the changes it has left. In memory only, one entry for each device that stored a bundle since
// the server started. One that has its full allowance back because nothing was stored is dropped,
// so made-up devices leave nothing behind.
EncryptionKeyChanges :: struct {
	published:  [32]u8,
	left:       int,
	// When the allowance last grew, or was last full.
	refilledAt: time.Tick,
}

// Takes one change from device's allowance at now, unless bundle is the one it stored last. ok is
// false when none is left; then nothing changes. taken goes to
// MainRouterState_settleEncryptionKeyChange once the database has answered: only then does the
// bundle cost nothing to send again.
MainRouterState_takeEncryptionKeyChange :: proc(
	state: ^MainRouterState,
	device: EncryptionKeyDevice,
	bundle: common.UserKeyBundle,
	now: time.Tick,
) -> (
	taken: EncryptionKeyChange,
	ok: bool,
) {
	// The names and the signature count as part of the bundle, as they do for the statement that
	// stores it: a client could otherwise send the same keys signed ever anew for nothing.
	digest := common.encryptionKeyBundleDigest(
		common.IdentityPublicKeyBytes(device.deviceKey),
		bundle.encryptionPublicKey,
		bundle.kemAlgorithm,
		common.kemPublicKeyDigest(bundle.kemPublicKey),
		bundle.createdAt,
	)
	signature, names := bundle.signature, bundle.deviceLists.names
	hashed: [size_of(digest) + size_of(signature) + size_of(names)]u8
	copy(hashed[:], digest[:])
	copy(hashed[size_of(digest):], signature[:])
	for name, index in names {
		name := name
		copy(hashed[size_of(digest) + size_of(signature) + index * size_of(name):], name[:])
	}
	published: [32]u8
	hash.hash_bytes_to_buffer(.SHA256, hashed[:], published[:])

	changes, known := &state.encryptionKeyChanges[device]
	if !known {
		state.encryptionKeyChanges[device] = EncryptionKeyChanges {
			left       = common.ENCRYPTION_KEY_CHANGES_MAX - 1,
			refilledAt = now,
		}
		return {device, published}, true
	}
	if changes.published == published {
		return {}, true
	}
	interval := common.ENCRYPTION_KEY_RETRY_SECONDS * time.Second
	grown := int(time.tick_diff(changes.refilledAt, now) / interval)
	if changes.left + grown >= common.ENCRYPTION_KEY_CHANGES_MAX {
		changes.left = common.ENCRYPTION_KEY_CHANGES_MAX
		changes.refilledAt = now
	} else if grown > 0 {
		changes.left += grown
		changes.refilledAt = time.tick_add(changes.refilledAt, time.Duration(grown) * interval)
	}
	if changes.left <= 0 {
		return {}, false
	}
	changes.left -= 1
	return {device, published}, true
}

// The database has answered for the bundle that change was taken for, or never will. Only one that
// was stored costs anything, so that another device of the account cannot use up a device's changes
// by sending its old bundles.
MainRouterState_settleEncryptionKeyChange :: proc(
	state: ^MainRouterState,
	change: EncryptionKeyChange,
	stored: bool,
) {
	if !stored {
		MainRouterState_returnEncryptionKeyChange(state, change.device)
	} else if changes, known := &state.encryptionKeyChanges[change.device]; known {
		changes.published = change.published
	}
}

// Gives device one change back; the zero device has none to get.
MainRouterState_returnEncryptionKeyChange :: proc(
	state: ^MainRouterState,
	device: EncryptionKeyDevice,
) {
	changes, known := &state.encryptionKeyChanges[device]
	if !known {
		return
	}
	changes.left += 1
	if changes.left >= common.ENCRYPTION_KEY_CHANGES_MAX {
		// As good as a device that has never published.
		delete_key(&state.encryptionKeyChanges, device)
	}
}

MainRouterState_handleClientPublishEncryptionKey :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		ENCRYPTION_KEY_UNAUTHENTICATED_MESSAGE,
	)
	if !ok {
		return
	}
	session, sessionOK := MainRouterState_getPeerSession(state, peerID)
	if !sessionOK {
		return
	}
	req: common.ClientPublishEncryptionKeyPayload
	if cbor.unmarshal(payload, &req, temp_allocator = context.allocator) != nil ||
	   req.createdAt > u64(max(i64)) {
		MainRouterState_sendProtocolError(pm, state, peerID, common.ENCRYPTION_KEY_INVALID_MESSAGE)
		return
	}
	bundle := common.DeviceKeyBundle {
		encryptionPublicKey = req.encryptionPublicKey,
		kemAlgorithm = req.kemAlgorithm,
		kemPublicKey = req.kemPublicKey,
		createdAt = req.createdAt,
		signed = common.DeviceSignature {
			tag = common.deviceTag(session.clientDeviceKey),
			lists = req.deviceLists,
			signature = req.signature,
		},
	}
	if common.checkDeviceKeyBundleOf(
		   &bundle,
		   state.serverIdentityPublicKey,
		   session.clientIdentityPublicKey,
		   session.clientDeviceKey,
	   ) !=
	   .None {
		MainRouterState_sendProtocolError(pm, state, peerID, common.ENCRYPTION_KEY_INVALID_MESSAGE)
		return
	}
	userBundle := common.UserKeyBundle_fromDeviceKeyBundle(
		bundle,
		session.clientIdentityPublicKey,
		userID,
	)
	keyChange, allowed := MainRouterState_takeEncryptionKeyChange(
		state,
		{userID, session.clientDeviceKey},
		userBundle,
		time.tick_now(),
	)
	if !allowed {
		MainRouterState_sendProtocolError(pm, state, peerID, common.ENCRYPTION_KEY_RATE_MESSAGE)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabasePublishEncryptionKeyRequest {
			deviceKey = session.clientDeviceKey,
			bundle = userBundle,
		},
		PendingDBRequest{requestType = .PublishEncryptionKey, keyChange = keyChange},
	)
}

MainRouterState_handleClientFetchUserKeys :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		ENCRYPTION_KEY_UNAUTHENTICATED_MESSAGE,
	)
	if !ok {
		return
	}
	req: common.ClientFetchUserKeysPayload
	decodeErr := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	if decodeErr != nil || !common.userKeysFetchIsValid(req.userIds[:]) {
		common.ClientFetchUserKeysPayload_deinit(&req)
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.USER_KEYS_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	// The request takes the decoded array; the database side frees it.
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseFetchUserKeysRequest{requesterUserId = userID, userIds = req.userIds},
		PendingDBRequest{requestType = .FetchUserKeys},
	)
}

MainRouterState_handleClientFetchUserKeyDigests :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	userID, ok := MainRouterState_authenticatedUserID(
		pm,
		state,
		peerID,
		ENCRYPTION_KEY_UNAUTHENTICATED_MESSAGE,
	)
	if !ok {
		return
	}
	req: common.ClientFetchUserKeyDigestsPayload
	decodeErr := cbor.unmarshal(payload, &req, temp_allocator = context.allocator)
	if decodeErr != nil || !common.userKeysFetchIsValid(req.userIds[:]) {
		common.ClientFetchUserKeyDigestsPayload_deinit(&req)
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.USER_KEYS_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	// The request takes the decoded array; the database side frees it.
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseFetchUserKeysRequest {
			requesterUserId = userID,
			userIds = req.userIds,
			digestsOnly = true,
		},
		PendingDBRequest{requestType = .FetchUserKeyDigests},
	)
}

MainRouterState_handlePublishEncryptionKeyResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	published, publishedOK := response.result.(common.DatabasePublishEncryptionKeyResult)
	MainRouterState_settleEncryptionKeyChange(state, request.keyChange, published.stored)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, publishedOK) {
		return
	}
	MainRouterState_sendBundleRefusal(pm, state, request.peerID, published.refusal)
	MainRouterState_noteEncryptionKey(state, published)
	MainRouterState_sendKeyChanged(pm, state, published)
}

// Remembers the key of a bundle that is stored now for the sessions of its device: which of an
// account's wraps the router hands them (voice.odin).
MainRouterState_noteEncryptionKey :: proc(
	state: ^MainRouterState,
	published: common.DatabasePublishEncryptionKeyResult,
) {
	if published.refusal != .None || published.bundle.userId == 0 {
		return
	}
	keyID := common.encryptionKeyID(
		published.bundle.encryptionPublicKey,
		common.kemPublicKeyDigest(published.bundle.kemPublicKey),
	)
	for _, &session in state.peerSessions {
		if session.isAuthenticated &&
		   session.authenticatedUserID == published.bundle.userId &&
		   common.deviceTag(session.clientDeviceKey) == published.bundle.deviceTag {
			session.encryptionKeyID = keyID
		}
	}
}

// Tells the session that its bundle was refused, and why. A device that was removed a moment ago
// hears of that instead (MainRouterState_devicesChanged).
MainRouterState_sendBundleRefusal :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	refusal: common.EncryptionKeyRefusal,
) {
	message := ""
	switch refusal {
	case .None:
		return
	case .OtherDevice:
		message = common.ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE
	case .Lists:
		message = common.ENCRYPTION_KEY_LISTS_MESSAGE
	case .Older:
		message = common.ENCRYPTION_KEY_OLDER_MESSAGE
	case .NotADevice:
		message = common.ENCRYPTION_KEY_INVALID_MESSAGE
	}
	MainRouterState_sendProtocolError(pm, state, peerID, message)
}

// Sends a stored bundle to the sessions that may see the account (protocol 25, D17). Does nothing
// if none was stored.
MainRouterState_sendKeyChanged :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	published: common.DatabasePublishEncryptionKeyResult,
) {
	if !published.stored {
		return
	}
	userID := published.bundle.userId
	MainRouterState_sendAboutUser(
		pm,
		state,
		userID,
		MainRouterState_userIsRestricted(state, userID),
		0,
		MainRouterVisibilityPayload{kind = .KeyChanged, keyBundle = published.bundle},
	)
}

MainRouterState_handleFetchUserKeysResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	fetched, fetchedOK := response.result.(common.DatabaseFetchUserKeysResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, fetchedOK) {
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerUserKeys,
		common.ServerUserKeysPayload {
			keys = fetched.keys,
			missingUserIds = fetched.missingUserIds,
			outdatedUserIds = fetched.outdatedUserIds,
			deviceLists = fetched.deviceLists,
		},
	)
}

MainRouterState_handleFetchUserKeyDigestsResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	fetched, fetchedOK := response.result.(common.DatabaseFetchUserKeysResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, fetchedOK) {
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerUserKeyDigests,
		common.ServerUserKeyDigestsPayload {
			digests = fetched.digests,
			missingUserIds = fetched.missingUserIds,
			outdatedUserIds = fetched.outdatedUserIds,
		},
	)
}
