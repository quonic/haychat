package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

// Account encryption keys on the client (e2ee-design.md 3.1-3.5): publishing this profile's
// bundle, fetching and verifying other accounts' bundles, pinning them on first use in the
// per-server key store (keystore.odin), key changes, and verification.
//
// Rules:
//
// - The pin is the trust anchor. A bundle from the server is used only after its signature
//   verifies against its own identity key and that identity key equals the pin (or, on first
//   use, the directory's identity key, and is then pinned). Callers that encrypt or verify use
//   E2EEPeerKeyInfo's pinned keys, never a bundle the server sent.
// - Every failed check is final for that bundle: it is never retried with another key, and the
//   pin is never changed by it. Only the user changes a pin to another identity key (Trust the
//   new key, or Mark as verified in the key-changed state).
// - A new encryption key under the pinned identity key, correctly signed and newer than the
//   pinned one, replaces the pinned encryption key, clears verified and shows a notice ("<name>
//   set up encryption again"). An older one is refused (no rollback).
// - This account itself is never pinned or fetched; its own keys come from config.json.
// - Protocol 39 (#246, post-quantum design 4.4): every bundle is version 2 and carries an
//   ML-KEM-768 key. A pin holds the key's SHA-256 digest (key store format 5) and, in memory
//   only, the parsed key (KeyPin.kemKey), filled from a fetched bundle whose key hashes to the
//   digest. A version 2 bundle with the pinned identity and X25519 keys and a newer createdAt
//   upgrades a version 1 pin (format 4) without a notice; a different ML-KEM key under the
//   pinned identity key is a new encryption key like a different X25519 key (newer: replaces
//   the pin with the notice; not newer: refused). A pin with a digest is never replaced by a
//   bundle without an ML-KEM key: such a bundle does not verify at all. State_e2eePeerKEMKey
//   is how the envelope v2 code (Q3) gets a peer's key.
// - Protocol 43 (#259): sign-in asks only for the digests of the pinned accounts' bundles
//   (State_e2eeRequestKeyDigests), and fetches a bundle when its digest is not the pin's. A
//   digest is the server's unsigned word: it decides whether a bundle is fetched and nothing
//   else. It never changes a pin, never loads a key, and never clears a key change or an invalid
//   key (those fetch the bundle). ML-KEM keys are loaded when something is about to be sealed to
//   the account: until then a pinned peer reads blockReason Pending, and every caller that seals
//   fetches a Pending peer and waits for it, so nobody is left out for a key not loaded yet.
// - Protocol 43 (#260): an account whose client has not published a version 2 bundle is
//   Outdated, not "the server is not providing the key". That too is the server's word, so it
//   counts only where it can be true: a pin that already holds an ML-KEM digest proves the
//   account published version 2, and stays NotProvided; and it never replaces a key change or
//   an invalid key.

// What the client knows about a peer's key on one server.
E2EEKeyState :: enum u8 {
	Unknown, // No pin, and the server has not said yet: fetch first
	NotSetUp, // No pin, and the server has no bundle: "<name> has not set up encryption yet"
	Unverified, // Pinned on first use; the server's bundle matches the pin
	Verified, // Pinned and verified by safety number
	KeyChanged, // The server names another identity key than the pin: sending is blocked
	NotProvided, // Pinned, but the server now says there is no bundle: sending is blocked
	InvalidKey, // The server sent a bundle that does not verify or is older than the pin
	// Protocol 43 (#260): not pinned, or pinned from a version 1 bundle, and the server has only
	// a version 1 bundle: the account's client has not signed in since protocol 39.
	Outdated,
}

// Why encryption to a peer is not possible now (design 4.6, plus Pending and InvalidKey).
E2EEBlockReason :: enum u8 {
	None,
	// Not known yet, or pinned with its ML-KEM key not in memory; a fetch is on its way or needed
	// (State_e2eeRequestUserKeys)
	Pending,
	NotSetUp,
	KeyChanged,
	NotProvided,
	InvalidKey,
	Outdated,
}

// A notice the conversation shows once, then the user dismisses it.
E2EEKeyNotice :: enum u8 {
	None,
	// A new encryption key under the same identity key: "<name> set up encryption again".
	KeySetUpAgain,
}

// The server's side of a peer's key, from this session's answers.
E2EEServerKeyStatus :: enum u8 {
	Unknown,
	Matches, // The last bundle, or its digest, matched (or the bundle was) the pin
	NoBundle, // The server has no bundle for the account
	Changed, // The server named another identity key than the pin
	Invalid, // The last bundle failed a check
	Outdated, // The server has only a version 1 bundle for the account
}

// The query E2 builds on. The keys are the pin's (zero without one).
E2EEPeerKeyInfo :: struct {
	state:               E2EEKeyState,
	canEncrypt:          bool,
	blockReason:         E2EEBlockReason,
	hasPin:              bool,
	identityPublicKey:   common.IdentityPublicKeyBytes,
	encryptionPublicKey: common.EncryptionPublicKeyBytes,
	createdAt:           u64,
	verified:            bool,
	notice:              E2EEKeyNotice,
	// KeyChanged: whether the server sent a valid bundle under the new identity key, which
	// Trust the new key would pin.
	hasOfferedKey:       bool,
	// Protocol 39: the pin's ML-KEM algorithm (None for a version 1 pin) and whether its key
	// is in memory (State_e2eePeerKEMKey).
	kemAlgorithm:        common.KEMAlgorithm,
	kemKeyLoaded:        bool,
}

E2EEUser :: struct {
	userID:     int,
	status:     E2EEServerKeyStatus,
	// Changed: the server's verified bundle under the new identity key, when it sent one.
	offered:    common.UserKeyBundle,
	hasOffered: bool,
	notice:     E2EEKeyNotice,
	// A ClientFetchUserKeys for this user is on its way.
	fetching:   bool,
}

ServerE2EEState :: struct {
	serverID:  int,
	store:     KeyStore,
	users:     [dynamic]E2EEUser,
	// This session's bundle went out (once per session, design 3.1).
	published: bool,
}

ServerE2EEState_deinit :: proc(server: ^ServerE2EEState) {
	KeyStore_deinit(&server.store)
	delete(server.users)
	server^ = {}
}

// Sends go through these; tests swap them under e2eeSendBridgeTestMutex.
E2EEPublishBridge :: proc(
	transport: ^ClientServerTransport,
	bundle: common.EncryptionKeyBundle,
) -> bool
E2EEFetchBridge :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool

e2eePublishBridge: E2EEPublishBridge = ClientServerTransport_publishEncryptionKey
e2eeFetchBridge: E2EEFetchBridge = ClientServerTransport_fetchUserKeys
e2eeFetchDigestsBridge: E2EEFetchBridge = ClientServerTransport_fetchUserKeyDigests
e2eeSendBridgeTestMutex: sync.Mutex

State_e2eeServerIndex :: proc(state: State, serverID: int) -> int {
	for server, index in state.e2ee {
		if server.serverID == serverID {
			return index
		}
	}
	return -1
}

// The server's E2EE state, created when missing. Valid until the next server is added.
State_e2eeServer :: proc(state: ^State, serverID: int) -> ^ServerE2EEState {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		return &state.e2ee[index]
	}
	append(&state.e2ee, ServerE2EEState{serverID = serverID})
	return &state.e2ee[len(state.e2ee) - 1]
}

State_removeServerE2EE :: proc(state: ^State, serverID: int) {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		ServerE2EEState_deinit(&state.e2ee[index])
		ordered_remove(&state.e2ee, index)
	}
	if state.verifyDialog.serverID == serverID {
		State_closeVerifyDialog(state)
	}
}

ServerE2EEState_user :: proc(server: ^ServerE2EEState, userID: int) -> ^E2EEUser {
	for &user in server.users {
		if user.userID == userID {
			return &user
		}
	}
	append(&server.users, E2EEUser{userID = userID})
	return &server.users[len(server.users) - 1]
}

@(private = "file")
ServerE2EEState_findUser :: proc(server: ^ServerE2EEState, userID: int) -> (^E2EEUser, bool) {
	for &user in server.users {
		if user.userID == userID {
			return &user, true
		}
	}
	return nil, false
}

// Loads the server's key store for its pinned key, or reloads it when the pin changed (the
// server key was trusted again: a fresh store, design 3.3). False while the server has no pin.
State_e2eeEnsureStore :: proc(state: ^State, serverID: int) -> (^ServerE2EEState, bool) {
	server, configOK := State_serverConfig(state, serverID)
	if !configOK {
		return nil, false
	}
	serverKey, keyOK := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	fingerprint := server.pinned_server_fingerprint
	e2ee := State_e2eeServer(state, serverID)
	if !keyOK {
		return e2ee, false
	}
	if e2ee.store.loaded && e2ee.store.serverPublicKey == serverKey {
		return e2ee, true
	}
	KeyStore_deinit(&e2ee.store)
	delete(e2ee.users)
	e2ee.users = nil
	e2ee.store = keyStoreLoad(keyStorePath(state.keyStoreDir, fingerprint), serverKey)
	if !e2ee.store.writable {
		State_setChatStatus(
			state,
			fmt.tprintf(
				"Encryption pins are read-only on this server: %s",
				e2ee.store.loadError,
			),
		)
	}
	return e2ee, true
}

State_e2eeSaveStore :: proc(state: ^State, e2ee: ^ServerE2EEState) {
	if ok, reason := KeyStore_save(&e2ee.store); !ok {
		State_setChatStatus(state, fmt.tprintf("Could not save encryption pins: %s", reason))
	}
}

// Called on Connected: loads the key store, publishes this profile's bundle once for the
// session, and asks for the digest of every pinned user's bundle (protocol 43, #259), so a key
// the server changed behind the client's back shows as soon as possible.
State_e2eeConnected :: proc(state: ^State, serverID: int) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if e2ee == nil {
		return
	}
	State_e2eeConnectionReset(state, serverID)
	State_e2eePublish(state, serverID)
	if ok {
		State_e2eeRequestKeyDigests(state, serverID)
	}
}

// Asks for the digests of every pinned user's bundle, in batches of USER_KEYS_FETCH_MAX. Answers
// arrive as ServerUserKeyDigests (State_e2eeReceiveKeyDigests). Returns how many IDs were
// requested.
State_e2eeRequestKeyDigests :: proc(state: ^State, serverID: int) -> int {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return 0
	}
	selfUserID := State_selfUserID(state, serverID)
	e2ee := State_e2eeServer(state, serverID)
	pinned := make([dynamic]int, 0, len(e2ee.store.pins))
	defer delete(pinned)
	for pin in e2ee.store.pins {
		if pin.userID > 0 && pin.userID != selfUserID {
			append(&pinned, pin.userID)
		}
	}
	transport := &state.serverTransports[transportIndex]
	requested := 0
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	for start := 0; start < len(pinned); start += common.USER_KEYS_FETCH_MAX {
		batch := pinned[start:min(start + common.USER_KEYS_FETCH_MAX, len(pinned))]
		if !e2eeFetchDigestsBridge(transport, batch) {
			break
		}
		requested += len(batch)
	}
	return requested
}

// Requests in flight died with the session; the next one publishes again.
State_e2eeConnectionReset :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	e2ee := &state.e2ee[index]
	e2ee.published = false
	for &user in e2ee.users {
		user.fetching = false
	}
}

// Protocol errors do not say which request failed, so fetches in flight are forgotten and the
// next request for those users goes out again. The publish is not repeated: a refused bundle
// ("Invalid encryption key") would be refused again.
State_e2eeProtocolError :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	for &user in state.e2ee[index].users {
		user.fetching = false
	}
}

// Sends this profile's bundle once per session. Returns whether it went out (now or before).
State_e2eePublish :: proc(state: ^State, serverID: int) -> bool {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return false
	}
	e2ee := State_e2eeServer(state, serverID)
	if e2ee.published {
		return true
	}
	keyPair, bundle, ok := Config_encryptionKey(state.config)
	common.EncryptionKeyPair_wipe(&keyPair)
	if !ok {
		State_setChatStatus(state, "This profile has no valid encryption key")
		return false
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	e2ee.published = e2eePublishBridge(transport, bundle)
	return e2ee.published
}

// Fetches the bundles of userIDs (in batches of USER_KEYS_FETCH_MAX), skipping this account,
// invalid IDs, repeats, and users whose fetch is already on its way. Answers arrive as
// ServerUserKeys (State_e2eeReceiveUserKeys). Returns how many IDs were requested.
State_e2eeRequestUserKeys :: proc(state: ^State, serverID: int, userIDs: []int) -> int {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return 0
	}
	selfUserID := State_selfUserID(state, serverID)
	e2ee := State_e2eeServer(state, serverID)
	wanted := make([dynamic]int, 0, len(userIDs))
	defer delete(wanted)
	for userID, index in userIDs {
		if userID <= 0 || userID == selfUserID {
			continue
		}
		repeated := false
		for earlier in userIDs[:index] {
			repeated ||= earlier == userID
		}
		if repeated {
			continue
		}
		if user, found := ServerE2EEState_findUser(e2ee, userID); found && user.fetching {
			continue
		}
		append(&wanted, userID)
	}

	transport := &state.serverTransports[transportIndex]
	requested := 0
	ClientNetworkWorker_lock(state.networkWorker)
	for start := 0; start < len(wanted); start += common.USER_KEYS_FETCH_MAX {
		batch := wanted[start:min(start + common.USER_KEYS_FETCH_MAX, len(wanted))]
		if !e2eeFetchBridge(transport, batch) {
			break
		}
		for userID in batch {
			ServerE2EEState_user(e2ee, userID).fetching = true
		}
		requested += len(batch)
	}
	ClientNetworkWorker_unlock(state.networkWorker)
	return requested
}

// Whether a fetch of the account's bundle is on its way (the harness's user_key_digests).
State_e2eeIsFetching :: proc(state: ^State, serverID, userID: int) -> bool {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		user, found := ServerE2EEState_findUser(&state.e2ee[index], userID)
		return found && user.fetching
	}
	return false
}

// What a bundle from the server means against the pin (pure; design 3.4).
E2EEBundleVerdict :: enum u8 {
	Invalid, // The signature does not verify against the bundle's own identity key, or the key is
	         // unusable
	Rollback, // A different encryption key under the pinned identity key, not newer than the pin
	Inconsistent, // No pin, and the bundle's identity key is not the directory's
	FirstUse, // No pin: pin it, unverified
	Same, // The pinned keys
	NewEncryptionKey, // A newer encryption key (X25519 or ML-KEM) under the pinned identity key
	IdentityChanged, // Another identity key than the pin
	// Protocol 39: a version 2 bundle with a version 1 pin's identity and X25519 keys and a newer
	// createdAt: the pin gains the ML-KEM digest, without a notice.
	KEMKeyAdded,
}

// directoryIdentity is the directory's identity key for the account, zero when unknown. Only
// version 2 bundles verify (a bundle without an ML-KEM key is Invalid), so a pin with an ML-KEM
// digest is never downgraded.
e2eeEvaluateBundle :: proc(
	pin: ^KeyPin,
	directoryIdentity: common.IdentityPublicKeyBytes,
	bundle: ^common.UserKeyBundle,
) -> E2EEBundleVerdict {
	if bundle.identityPublicKey == {} ||
	   !common.verifyEncryptionKeyBundle(common.UserKeyBundle_toEncryptionKeyBundle(bundle^)) {
		return .Invalid
	}
	if pin != nil {
		if bundle.identityPublicKey != pin.identityPublicKey {
			return .IdentityChanged
		}
		sameEncryptionKey := bundle.encryptionPublicKey == pin.encryptionPublicKey
		if !KeyPin_hasKEM(pin^) {
			// A version 1 pin: the same X25519 key, newer, only adds the ML-KEM key.
			if bundle.createdAt <= pin.createdAt {
				return .Rollback
			}
			return sameEncryptionKey ? .KEMKeyAdded : .NewEncryptionKey
		}
		if sameEncryptionKey &&
		   bundle.kemAlgorithm == pin.kemAlgorithm &&
		   common.kemPublicKeyDigest(bundle.kemPublicKey) == pin.kemDigest {
			return .Same
		}
		if bundle.createdAt <= pin.createdAt {
			return .Rollback
		}
		return .NewEncryptionKey
	}
	if directoryIdentity != {} && directoryIdentity != bundle.identityPublicKey {
		return .Inconsistent
	}
	return .FirstUse
}

@(private = "file")
State_e2eeDirectoryIdentity :: proc(
	state: ^State,
	serverID, userID: int,
) -> common.IdentityPublicKeyBytes {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return {}
	}
	cache := &state.serverDirectCaches[index]
	if userIndex := ServerDirectCache_userIndex(cache^, userID); userIndex >= 0 {
		return cache.users[userIndex].identityPublicKey
	}
	return {}
}

@(private = "file")
e2eeNowUnix :: proc() -> i64 {
	return time.time_to_unix(time.now())
}

// Applies one bundle the server sent (fetched or pushed). Returns the verdict.
State_e2eeApplyBundle :: proc(
	state: ^State,
	serverID: int,
	bundle: common.UserKeyBundle,
) -> E2EEBundleVerdict {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || bundle.userId <= 0 || bundle.userId == State_selfUserID(state, serverID) {
		return .Invalid
	}
	user := ServerE2EEState_user(e2ee, bundle.userId)
	user.fetching = false
	bundleCopy := bundle
	pinned, hasPin := KeyStore_pin(&e2ee.store, bundle.userId)
	verdict := e2eeEvaluateBundle(
		hasPin ? pinned : nil,
		State_e2eeDirectoryIdentity(state, serverID, bundle.userId),
		&bundleCopy,
	)
	switch verdict {
	case .Invalid, .Rollback, .Inconsistent:
		user.status = .Invalid
	case .FirstUse:
		pin := KeyPin {
			userID              = bundle.userId,
			identityPublicKey   = bundle.identityPublicKey,
			encryptionPublicKey = bundle.encryptionPublicKey,
			createdAt           = bundle.createdAt,
			firstSeen           = e2eeNowUnix(),
		}
		keyPinTakeKEMKey(&pin, &bundleCopy)
		KeyStore_setPin(&e2ee.store, pin)
		State_e2eeSaveStore(state, e2ee)
		user.status = .Matches
		user.hasOffered = false
	case .Same:
		// The digest matched: the key may be kept in memory.
		if !pinned.kemKeyLoaded {
			keyPinTakeKEMKey(pinned, &bundleCopy)
		}
		user.status = .Matches
		user.hasOffered = false
	case .KEMKeyAdded:
		// A version 1 pin upgraded to the same keys plus the ML-KEM key: no notice, and a
		// verified pin stays verified (the safety number is the identity keys').
		pinned.createdAt = bundle.createdAt
		keyPinTakeKEMKey(pinned, &bundleCopy)
		State_e2eeSaveStore(state, e2ee)
		user.status = .Matches
		user.hasOffered = false
	case .NewEncryptionKey:
		pinned.encryptionPublicKey = bundle.encryptionPublicKey
		pinned.createdAt = bundle.createdAt
		pinned.verified = false
		keyPinTakeKEMKey(pinned, &bundleCopy)
		State_e2eeSaveStore(state, e2ee)
		user.status = .Matches
		user.hasOffered = false
		user.notice = .KeySetUpAgain
	case .IdentityChanged:
		user.status = .Changed
		user.offered = bundle
		user.hasOffered = true
	}
	return verdict
}

// Pins bundle's ML-KEM key on pin: its algorithm and digest, and the parsed key in memory. The
// bundle verified (e2eeEvaluateBundle), so its key passed the same parse already.
@(private = "file")
keyPinTakeKEMKey :: proc(pin: ^KeyPin, bundle: ^common.UserKeyBundle) {
	pin.kemAlgorithm = bundle.kemAlgorithm
	pin.kemDigest = common.kemPublicKeyDigest(bundle.kemPublicKey)
	pin.kemKeyLoaded = common.kemPublicKeyParse(bundle.kemAlgorithm, bundle.kemPublicKey,
		&pin.kemKey)
}

// ServerUserKeys: applies every bundle, and marks the requested users without one.
State_e2eeReceiveUserKeys :: proc(
	state: ^State,
	serverID: int,
	keys: []common.UserKeyBundle,
	missingUserIDs: []int,
	outdatedUserIDs: []int = nil,
) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return
	}
	for bundle in keys {
		State_e2eeApplyBundle(state, serverID, bundle)
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok {
		return
	}
	for ids in ([2][]int{missingUserIDs, outdatedUserIDs}) {
		for userID in ids {
			if user, found := ServerE2EEState_findUser(e2ee, userID); found {
				user.fetching = false
			}
		}
	}
	State_e2eeMarkWithoutBundle(state, serverID, e2ee, missingUserIDs, outdatedUserIDs)
}

// ServerUserKeyDigests (protocol 43, #259): what the server holds for the pinned accounts, by
// digest. A bundle whose digest is the pin's is not fetched until its ML-KEM key is needed
// (State_e2eePeerKeyInfo says Pending until then). Any other is fetched now, which shows a
// changed key at sign-in. So is one whose last bundle this client refused or found under
// another identity key: only a bundle may clear that. Accounts without a pin are skipped, since
// a digest pins nothing.
State_e2eeReceiveKeyDigests :: proc(
	state: ^State,
	serverID: int,
	digests: []common.UserKeyDigest,
	missingUserIDs, outdatedUserIDs: []int,
) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok {
		return
	}
	fetch := make([dynamic]int, 0, 4)
	defer delete(fetch)
	for digest in digests {
		pin, hasPin := KeyStore_pin(&e2ee.store, digest.userId)
		if !hasPin {
			continue
		}
		user := ServerE2EEState_user(e2ee, digest.userId)
		if KeyPin_matchesDigest(pin^, digest) &&
		   user.status != .Changed &&
		   user.status != .Invalid {
			user.status = .Matches
		} else {
			append(&fetch, digest.userId)
		}
	}
	State_e2eeMarkWithoutBundle(state, serverID, e2ee, missingUserIDs, outdatedUserIDs)
	if len(fetch) > 0 {
		State_e2eeRequestUserKeys(state, serverID, fetch[:])
	}
}

// Records that the server has no version 2 bundle for these accounts: none at all, or (protocol
// 43, #260) only a version 1 bundle.
@(private = "file")
State_e2eeMarkWithoutBundle :: proc(
	state: ^State,
	serverID: int,
	e2ee: ^ServerE2EEState,
	missingUserIDs, outdatedUserIDs: []int,
) {
	selfUserID := State_selfUserID(state, serverID)
	for userID in missingUserIDs {
		if userID > 0 && userID != selfUserID {
			user := ServerE2EEState_user(e2ee, userID)
			user.status = .NoBundle
			user.hasOffered = false
		}
	}
	for userID in outdatedUserIDs {
		if userID > 0 && userID != selfUserID {
			E2EEUser_markOutdated(ServerE2EEState_user(e2ee, userID))
		}
	}
}

// The server says the account's bundle is version 1. That must not soften what it said before: a
// key change or an invalid key stays until a bundle that verifies clears it.
@(private = "file")
E2EEUser_markOutdated :: proc(user: ^E2EEUser) {
	if user.status != .Changed && user.status != .Invalid {
		user.status = .Outdated
	}
}

// ServerUserKeyChanged: an account stored a new bundle. The directory learns it has one; a
// pinned user's bundle is checked against the pin at once, and an unpinned user is only marked
// for a fetch when someone needs the key (it is not pinned from a broadcast).
State_e2eeUserKeyChanged :: proc(state: ^State, serverID: int, bundle: common.UserKeyBundle) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 || bundle.userId <= 0 {
		return
	}
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		cache := &state.serverDirectCaches[index]
		if userIndex := ServerDirectCache_userIndex(cache^, bundle.userId); userIndex >= 0 {
			cache.users[userIndex].encryptionKey = .Current
		}
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || bundle.userId == State_selfUserID(state, serverID) {
		return
	}
	if KeyStore_pinIndex(e2ee.store, bundle.userId) >= 0 {
		State_e2eeApplyBundle(state, serverID, bundle)
		return
	}
	if user, found := ServerE2EEState_findUser(e2ee, bundle.userId); found {
		user.status = .Unknown
	}
}

// Checks one directory entry (from ServerUserList or ServerUserUpdated, which carry the
// account's identity key and what the server holds of its bundle) against the pin: another
// identity key than the pin is a key change and asks for the bundle; no bundle for a pinned user
// is "the server is not providing the key", and only a version 1 bundle is Outdated.
State_e2eeCheckDirectoryEntry :: proc(state: ^State, serverID: int, user: common.UserSummary) {
	if user.id <= 0 || user.id == State_selfUserID(state, serverID) {
		return
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok {
		return
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, user.id)
	if !hasPin {
		switch user.encryptionKey {
		case .Outdated:
			E2EEUser_markOutdated(ServerE2EEState_user(e2ee, user.id))
		case .Current:
			if entry, found := ServerE2EEState_findUser(e2ee, user.id);
			   found && (entry.status == .NoBundle || entry.status == .Outdated) {
				entry.status = .Unknown
			}
		case .None:
			fallthrough
		case:
			ServerE2EEState_user(e2ee, user.id).status = .NoBundle
		}
		return
	}
	entry := ServerE2EEState_user(e2ee, user.id)
	if user.identityPublicKey != {} && user.identityPublicKey != pin.identityPublicKey {
		if !entry.hasOffered || entry.offered.identityPublicKey != user.identityPublicKey {
			entry.hasOffered = false
		}
		entry.status = .Changed
		ids := [1]int{user.id}
		State_e2eeRequestUserKeys(state, serverID, ids[:])
		return
	}
	switch user.encryptionKey {
	case .Current:
		// Only the bundle or its digest says whether it is the pinned one.
	case .Outdated:
		E2EEUser_markOutdated(entry)
	case .None:
		fallthrough
	case:
		entry.status = .NoBundle
		entry.hasOffered = false
	}
}

// After ServerUserList replaced the directory.
State_e2eeDirectoryReceived :: proc(state: ^State, serverID: int) {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	// By index: a check may request keys, which never touches the directory.
	for userIndex in 0 ..< len(state.serverDirectCaches[index].users) {
		user := state.serverDirectCaches[index].users[userIndex]
		State_e2eeCheckDirectoryEntry(state, serverID, user)
	}
}

// pinHasKEM: the pin was made from a version 2 bundle. The account's client published one then,
// and the server never goes back to version 1, so an answer that says otherwise is a withheld
// key and keeps its warning (#260).
e2eeKeyStateFor :: proc(
	hasPin, pinHasKEM, verified: bool,
	status: E2EEServerKeyStatus,
) -> E2EEKeyState {
	if hasPin {
		switch status {
		case .Unknown, .Matches:
			return verified ? .Verified : .Unverified
		case .NoBundle:
			return .NotProvided
		case .Changed:
			return .KeyChanged
		case .Invalid:
			return .InvalidKey
		case .Outdated:
			return pinHasKEM ? .NotProvided : .Outdated
		}
	}
	#partial switch status {
	case .NoBundle:
		return .NotSetUp
	case .Invalid:
		return .InvalidKey
	case .Outdated:
		return .Outdated
	}
	return .Unknown
}

e2eeBlockReasonFor :: proc(keyState: E2EEKeyState) -> E2EEBlockReason {
	switch keyState {
	case .Unverified, .Verified:
		return .None
	case .Unknown:
		return .Pending
	case .NotSetUp:
		return .NotSetUp
	case .KeyChanged:
		return .KeyChanged
	case .NotProvided:
		return .NotProvided
	case .InvalidKey:
		return .InvalidKey
	case .Outdated:
		return .Outdated
	}
	return .Pending
}

// Whether encryption to userID on serverID is possible, why not, and the pinned keys (E2's
// entry point). Pure: never fetches; a Pending peer needs State_e2eeRequestUserKeys.
State_e2eePeerKeyInfo :: proc(state: ^State, serverID, userID: int) -> (info: E2EEPeerKeyInfo) {
	status := E2EEServerKeyStatus.Unknown
	index := State_e2eeServerIndex(state^, serverID)
	if index >= 0 {
		e2ee := &state.e2ee[index]
		if pin, hasPin := KeyStore_pin(&e2ee.store, userID); hasPin {
			info.hasPin = true
			info.identityPublicKey = pin.identityPublicKey
			info.encryptionPublicKey = pin.encryptionPublicKey
			info.createdAt = pin.createdAt
			info.verified = pin.verified
			info.kemAlgorithm = pin.kemAlgorithm
			info.kemKeyLoaded = pin.kemKeyLoaded
		}
		if user, found := ServerE2EEState_findUser(e2ee, userID); found {
			status = user.status
			info.notice = user.notice
			info.hasOfferedKey = user.status == .Changed && user.hasOffered
		}
	}
	info.state = e2eeKeyStateFor(
		info.hasPin,
		info.kemAlgorithm != .None,
		info.verified,
		status,
	)
	info.blockReason = e2eeBlockReasonFor(info.state)
	// Protocol 40 (#247, PQ1): envelopes are v2 and wrap to the pin's ML-KEM key, so a pin
	// without one, or whose key is not in memory yet, cannot be encrypted to: a fetch loads or
	// adds it (Pending). Since protocol 43 (#259) this is every pinned peer nothing was sealed to
	// in this run, also after its digest matched. It never fetches in a loop: each answer to a
	// fetch either loads the key (a bundle that matches or replaces the pin) or sets a status
	// that blocks for its own reason (no bundle, outdated, changed, invalid).
	if info.blockReason == .None && !info.kemKeyLoaded {
		info.blockReason = .Pending
	}
	info.canEncrypt = info.blockReason == .None
	return
}

// The sentence for a peer's key state or notice, for banners and the harness; "" when there is
// nothing to say (Unverified, Verified). name is the peer's display name.
e2eeKeyStateText :: proc(
	info: E2EEPeerKeyInfo,
	name: string,
	allocator := context.temp_allocator,
) -> string {
	switch info.state {
	case .Unknown:
		return fmt.aprintf("Checking %s's encryption key…", name, allocator = allocator)
	case .NotSetUp:
		return fmt.aprintf("%s has not set up encryption yet", name, allocator = allocator)
	case .KeyChanged:
		return fmt.aprintf("%s's key changed", name, allocator = allocator)
	case .NotProvided:
		return fmt.aprintf("The server is not providing %s's key", name, allocator = allocator)
	case .InvalidKey:
		return fmt.aprintf("The server sent an invalid key for %s", name, allocator = allocator)
	case .Outdated:
		return fmt.aprintf(
			"%s needs to update HayChat before you can send encrypted messages",
			name,
			allocator = allocator,
		)
	case .Unverified, .Verified:
		if info.notice == .KeySetUpAgain {
			return fmt.aprintf("%s set up encryption again", name, allocator = allocator)
		}
	}
	return ""
}

// The harness's and the logs' name for a state.
e2eeKeyStateName :: proc(keyState: E2EEKeyState) -> string {
	switch keyState {
	case .Unknown:
		return "unknown"
	case .NotSetUp:
		return "not_set_up"
	case .Unverified:
		return "unverified"
	case .Verified:
		return "verified"
	case .KeyChanged:
		return "key_changed"
	case .NotProvided:
		return "not_provided"
	case .InvalidKey:
		return "invalid_key"
	case .Outdated:
		return "outdated"
	}
	return "unknown"
}

// Trust the new key (design 3.4): pins the bundle the server sent under the new identity key,
// unverified. Only in KeyChanged with a valid offered bundle; otherwise it asks the server for
// the bundle and returns false.
State_e2eeTrustNewKey :: proc(state: ^State, serverID, userID: int, verified := false) -> bool {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok {
		return false
	}
	user, found := ServerE2EEState_findUser(e2ee, userID)
	if !found || user.status != .Changed {
		return false
	}
	if !user.hasOffered {
		ids := [1]int{userID}
		State_e2eeRequestUserKeys(state, serverID, ids[:])
		return false
	}
	pin := KeyPin {
		userID              = userID,
		identityPublicKey   = user.offered.identityPublicKey,
		encryptionPublicKey = user.offered.encryptionPublicKey,
		createdAt           = user.offered.createdAt,
		verified            = verified,
		firstSeen           = e2eeNowUnix(),
	}
	keyPinTakeKEMKey(&pin, &user.offered)
	KeyStore_setPin(&e2ee.store, pin)
	user.status = .Matches
	user.hasOffered = false
	user.notice = .None
	State_e2eeSaveStore(state, e2ee)
	// Messages that waited for a key open with the new pin; ones already opened or refused
	// under the old one stay as they are (never retried with another key).
	State_directKeysChanged(state, serverID)
	return true
}

// Mark as verified: the user compared safety numbers. For a matching pin it sets verified; in
// KeyChanged it trusts the offered key and marks it verified, because the number shown was the
// new key's. Refused while the server's key is invalid or missing.
State_e2eeMarkVerified :: proc(state: ^State, serverID, userID: int) -> bool {
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	switch info.state {
	case .KeyChanged:
		return State_e2eeTrustNewKey(state, serverID, userID, verified = true)
	case .Unverified, .Verified:
		e2ee, ok := State_e2eeEnsureStore(state, serverID)
		if !ok {
			return false
		}
		pin, _ := KeyStore_pin(&e2ee.store, userID)
		if !pin.verified {
			pin.verified = true
			State_e2eeSaveStore(state, e2ee)
		}
		if user, found := ServerE2EEState_findUser(e2ee, userID); found {
			user.notice = .None
		}
		return true
	case .Unknown, .NotSetUp, .NotProvided, .InvalidKey, .Outdated:
	}
	return false
}

State_e2eeDismissNotice :: proc(state: ^State, serverID, userID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	if user, found := ServerE2EEState_findUser(&state.e2ee[index], userID); found {
		user.notice = .None
	}
}

// What State_e2eePeerKEMKey found (protocol 39, post-quantum design 4.4).
E2EEKEMKeyStatus :: enum u8 {
	Loaded, // the pinned ML-KEM key is in memory: seal to it
	// The pin has an ML-KEM digest but the key is not in memory yet: a ClientFetchUserKeys
	// went out (or was already on its way). Wait for .UserKeysReceived and ask again.
	NotLoaded,
	// A version 1 pin (no ML-KEM key): the peer's client has not published a version 2 bundle.
	// Leave it out (PQ1); its upgrade arrives as ServerUserKeyChanged.
	NoKEMKey,
	// Nothing pinned: State_e2eePeerKeyInfo and State_e2eeRequestUserKeys come first.
	NoPin,
}

// A peer's pinned ML-KEM-768 key, parsed, for sealing (envelope v2, Q3). Only the key the pin's
// digest names is ever loaded. Check State_e2eePeerKeyInfo(...).canEncrypt as for X25519: this
// reports only whether the key is in memory, and fetches it (batched with any other fetch in
// flight) when it is not. The pointer is valid until the key store changes (the next bundle
// applied, store reload); copy the key to keep it. Callers with several peers use
// State_e2eeRequestPeerKEMKeys first, so the fetches go out as one request.
State_e2eePeerKEMKey :: proc(
	state: ^State,
	serverID, userID: int,
) -> (
	key: ^mlkem.Encapsulation_Key,
	status: E2EEKEMKeyStatus,
) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return nil, .NoPin
	}
	pin, hasPin := KeyStore_pin(&state.e2ee[index].store, userID)
	switch {
	case !hasPin:
		return nil, .NoPin
	case !KeyPin_hasKEM(pin^):
		return nil, .NoKEMKey
	case pin.kemKeyLoaded:
		return &pin.kemKey, .Loaded
	}
	ids := [1]int{userID}
	State_e2eeRequestPeerKEMKeys(state, serverID, ids[:])
	return nil, .NotLoaded
}

// Fetches, in batches of USER_KEYS_FETCH_MAX, the bundles of every peer in userIDs whose pin
// has an ML-KEM digest but whose key is not in memory (State_e2eeRequestUserKeys skips those
// already on their way). Returns how many of userIDs are still not loaded.
State_e2eeRequestPeerKEMKeys :: proc(state: ^State, serverID: int, userIDs: []int) -> int {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return 0
	}
	wanted := make([dynamic]int, 0, len(userIDs))
	defer delete(wanted)
	for userID in userIDs {
		if pin, ok := KeyStore_pin(&state.e2ee[index].store, userID);
		   ok && KeyPin_hasKEM(pin^) && !pin.kemKeyLoaded {
			append(&wanted, userID)
		}
	}
	if len(wanted) > 0 {
		State_e2eeRequestUserKeys(state, serverID, wanted[:])
	}
	return len(wanted)
}

// The safety number between this profile and userID (design 3.5), as "12345 67890 ...", for
// the pinned identity key, or in KeyChanged for the key the server now offers (what Mark as
// verified would trust). ok is false without a key to compare.
State_e2eeSafetyNumber :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> (
	text: string,
	ok: bool,
) {
	ownKey, ownOK := common.identityPublicKeyFromHex(state.config.public_key)
	if !ownOK {
		return "", false
	}
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	peerKey := info.identityPublicKey
	if info.state == .KeyChanged {
		if !info.hasOfferedKey {
			return "", false
		}
		e2ee := &state.e2ee[State_e2eeServerIndex(state^, serverID)]
		user, _ := ServerE2EEState_findUser(e2ee, userID)
		peerKey = user.offered.identityPublicKey
	} else if !info.hasPin {
		return "", false
	}
	formatted := common.formatSafetyNumber(common.computeSafetyNumber(ownKey, peerKey))
	return strings.clone(string(formatted[:]), allocator), true
}

// The store holds only public keys, so there is nothing to wipe.
State_e2eeDeinit :: proc(state: ^State) {
	for index in 0 ..< len(state.e2ee) {
		ServerE2EEState_deinit(&state.e2ee[index])
	}
	delete(state.e2ee)
	state.e2ee = nil
	delete(state.keyStoreDir)
	state.keyStoreDir = ""
}

// A heap buffer for a version 2 envelope (protocol 40) of wrapCount wraps around
// plaintextLength bytes: a 100-wrap SenderKey or VoiceKey envelope is about 116 KiB, too much
// for a stack frame. Free it with e2eeEnvelopeBufferFree, which wipes it.
e2eeEnvelopeBufferMake :: proc(wrapCount, plaintextLength: int) -> []u8 {
	return make([]u8, common.sealedEnvelopeV2Size(wrapCount, plaintextLength))
}

e2eeEnvelopeBufferFree :: proc(buffer: []u8) {
	if len(buffer) > 0 {
		crypto.zero_explicit(raw_data(buffer), len(buffer))
	}
	delete(buffer)
}

// The pinned ML-KEM-768 key of userID when it is in memory, the key a version 2 envelope wraps
// to (protocol 40); nil otherwise. Pure (State_e2eePeerKEMKey fetches a missing one). Owned by
// the key store: use it before anything changes the store's pins. State_e2eePeerKeyInfo's
// canEncrypt implies it is there.
State_e2eePeerKEMKeyLoaded :: proc(
	state: ^State,
	serverID, userID: int,
) -> ^mlkem.Encapsulation_Key {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	pin, hasPin := KeyStore_pin(&state.e2ee[index].store, userID)
	if !hasPin || !KeyPin_hasKEM(pin^) || !pin.kemKeyLoaded {
		return nil
	}
	return &pin.kemKey
}
