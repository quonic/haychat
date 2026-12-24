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
//   bundle without an ML-KEM key: such a bundle does not verify at all.
//   State_e2eePeerKEMKeyLoaded is how the envelope v2 code (Q3) gets a peer's key.
// - Protocol 43 (#259): sign-in asks only for the digests of the pinned accounts' bundles
//   (State_e2eeRequestKeyDigests), and fetches a bundle when its digest is not the pin's. A
//   digest is the server's unsigned word: it decides whether a bundle is fetched and nothing
//   else. It never changes a pin, never loads a key, and never clears a key change or an invalid
//   key (those fetch the bundle). ML-KEM keys are loaded when something is about to be sealed to
//   the account: until then a pinned peer reads blockReason Pending, and every caller that seals
//   fetches a Pending peer and waits for it, so nobody is left out for a key not loaded yet.
// - A request the server does not answer is sent again after a pause (#285, e2ee_retry.odin),
//   and every session confirms the pins before anything is sealed to them.
// - Protocol 49 (#85, forward secrecy design 7.1): every wrap names the key it is for
//   (KeyPin_encryptionKeyID), and the server stores nothing with a wrap for a key that is no
//   longer its account's. State_e2eeKeysOutdated takes the accounts such a refusal names
//   (seal_refused.odin).
// - A key change or an invalid key is cleared only by a bundle that verifies against the pin, or
//   by the user trusting the new key. "No bundle" does not clear it either, whether a fetch, a
//   digest answer or the user list says so (E2EEUser_markWithoutBundle): it is as unsigned as a
//   digest, and once it had replaced the warning, a digest naming the pin would read as Matches.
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
	// Not known yet, or pinned with its ML-KEM key not in memory or not confirmed by this session;
	// a fetch is on its way or needed (State_e2eeRequestUserKeys)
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
	offeredKey:          common.IdentityPublicKeyBytes,
	// Protocol 39: the pin's ML-KEM algorithm (None for a version 1 pin) and whether its key
	// is in memory (State_e2eePeerKEMKeyLoaded).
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
	// #285: somebody asked for the bundle and the server has not answered (e2ee_retry.odin).
	wanted:     bool,
	// The same for the digest sign-in asks for.
	digestFetching, digestWanted: bool,
}

ServerE2EEState :: struct {
	serverID:           int,
	store:              KeyStore,
	users:              [dynamic]E2EEUser,
	// This session's bundle went out (once per session, design 3.1, and again when the server
	// says that it holds another one, State_e2eeKeysOutdated).
	published:          bool,
	// Protocol 49: when the bundle goes out again after ENCRYPTION_KEY_RATE_MESSAGE
	// (State_e2eeNowMS); 0 while nothing waits.
	publishRetryMS:     i64,
	// #285 (e2ee_retry.odin): the pause after failed key requests, and since when the ones on
	// their way have had no answer (0: none is on its way).
	keyRetry:           E2EERetry,
	keysWaitingSinceMS: i64,
}

ServerE2EEState_deinit :: proc(server: ^ServerE2EEState) {
	KeyStore_deinit(&server.store)
	delete(server.users)
	server^ = {}
}

// Sends go through these; tests swap them under e2eeSendBridgeTestMutex.
E2EEPublishBridge :: proc(
	transport: ^ClientServerTransport,
	bundle: common.DeviceKeyBundle,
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
	State_waitForKeyStores(state)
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

// Writes the store to its file. With a message cache its worker does, flushed to the disk, which
// would take too long on this thread (message_cache_worker.odin).
State_e2eeSaveStore :: proc(state: ^State, e2ee: ^ServerE2EEState) {
	store := &e2ee.store
	if worker := State_messageCacheWorker(state);
	   worker != nil && len(store.path) > 0 && store.writable {
		if data, ok := keyStoreEncode(store^); ok {
			MessageCacheWorker_saveKeyStore(worker, store.path, data)
			return
		}
	}
	if ok, reason := KeyStore_save(&e2ee.store); !ok {
		State_setChatStatus(state, fmt.tprintf("Could not save encryption pins: %s", reason))
	}
}

// Called on Connected: loads the key store, publishes this profile's bundle once for the
// session, and asks for the digest of every pinned user's bundle (protocol 43, #259), so a key
// the server changed behind the client's back shows as soon as possible. A bundle that was
// wanted when the last session ended is asked for again.
//
// #285: until this session's digest or bundle confirms them, the pins are not sealed to, also
// when their ML-KEM keys are still in memory: the peer may have a new key by now, and could
// not open what is sealed to the old one (State_e2eePeerKeyInfo).
State_e2eeConnected :: proc(state: ^State, serverID: int) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if e2ee == nil {
		return
	}
	State_e2eeConnectionReset(state, serverID)
	State_e2eePublish(state, serverID)
	for &user in e2ee.users {
		if user.status == .Matches {
			user.status = .Unknown
		}
	}
	if ok {
		State_e2eeRequestKeyDigests(state, serverID)
		State_e2eeSendWantedKeys(state, serverID)
	}
}

// Asks for the digests of every pinned user's bundle, in batches of USER_KEYS_FETCH_MAX. Answers
// arrive as ServerUserKeyDigests (State_e2eeReceiveKeyDigests); a request without one is sent
// again (e2ee_retry.odin).
State_e2eeRequestKeyDigests :: proc(state: ^State, serverID: int) {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return
	}
	selfUserID := State_selfUserID(state, serverID)
	e2ee := State_e2eeServer(state, serverID)
	pinned := make([dynamic]int, 0, len(e2ee.store.pins))
	defer delete(pinned)
	for pin in e2ee.store.pins {
		if pin.userID > 0 && pin.userID != selfUserID {
			append(&pinned, pin.userID)
			ServerE2EEState_user(e2ee, pin.userID).digestWanted = true
		}
	}
	State_e2eeSendDigestRequests(
		state,
		e2ee,
		&state.serverTransports[transportIndex],
		pinned[:],
	)
}

// Requests in flight died with the session; the next one publishes again.
State_e2eeConnectionReset :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	e2ee := &state.e2ee[index]
	e2ee.published = false
	e2ee.publishRetryMS = 0
	e2ee.keyRetry = {}
	e2ee.keysWaitingSinceMS = 0
	for &user in e2ee.users {
		// wanted stays: the next session asks again.
		user.fetching = false
		user.digestFetching = false
		user.digestWanted = false
	}
}

// Signs this device's bundle for the server and sends it, once per session. Returns whether it went
// out (now or before).
State_e2eePublish :: proc(state: ^State, serverID: int) -> bool {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return false
	}
	e2ee := State_e2eeServer(state, serverID)
	if e2ee.published {
		return true
	}
	if !e2ee.store.loaded {
		return false
	}
	bundle, ok := Config_deviceKeyBundle(state.config, e2ee.store.serverPublicKey)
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

// The server refused an envelope because its wraps name keys of userIDs that are not theirs any
// more (ServerSealRefused): those pins are not sealed to until their bundles arrived again
// (State_e2eePeerKeyInfo says Pending), and they are fetched now, not waiting for a digest. The
// answer decides as always: a newer bundle or the pinned one can be sealed to, one that fails its
// checks or none blocks for its own reason. This account's own ID means that the server holds
// another bundle than this profile's: it is published again, in front of whatever is sealed next.
State_e2eeKeysOutdated :: proc(state: ^State, serverID: int, userIDs: []int) {
	selfUserID := State_selfUserID(state, serverID)
	e2ee := State_e2eeServer(state, serverID)
	fetch := make([dynamic]int, 0, len(userIDs))
	defer delete(fetch)
	for userID in userIDs {
		if userID == selfUserID {
			e2ee.published = false
			State_e2eePublish(state, serverID)
			continue
		}
		user := ServerE2EEState_user(e2ee, userID)
		if user.status == .Matches {
			user.status = .Unknown
		}
		append(&fetch, userID)
	}
	State_e2eeRequestUserKeys(state, serverID, fetch[:], forceBundle = true)
}

// Fetches the bundles of userIDs (in batches of USER_KEYS_FETCH_MAX), skipping this account,
// invalid IDs, repeats, and users whose fetch is already on its way. Answers arrive as
// ServerUserKeys (State_e2eeReceiveUserKeys). Returns how many IDs were requested.
//
// #285: what is not requested now is asked for later without another call: after the pause that
// follows a failed request, or, for a pin whose ML-KEM key is in memory, once the digest that is
// on its way does not match or does not come (e2ee_retry.odin). forceBundle does not wait for
// that digest.
State_e2eeRequestUserKeys :: proc(
	state: ^State,
	serverID: int,
	userIDs: []int,
	forceBundle := false,
) -> int {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 ||
	   !State_isServerConnected(state, serverID) {
		return 0
	}
	selfUserID := State_selfUserID(state, serverID)
	e2ee := State_e2eeServer(state, serverID)
	for userID in userIDs {
		if userID > 0 && userID != selfUserID {
			ServerE2EEState_user(e2ee, userID).wanted = true
		}
	}
	return State_e2eeSendWantedKeys(state, serverID, forceBundle)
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
	Invalid, // The signature does not verify for this server and the bundle's own identity key, or
	         // the key is unusable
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

// directoryIdentity is the directory's identity key for the account, zero when unknown. A bundle
// without an ML-KEM key is Invalid, so a pin with an ML-KEM digest is never downgraded.
//
// Version 3 bundles (protocol 50, #86) are for the server with serverKey only. This client has no
// device lists yet, so one of any device but the account key itself is Invalid.
e2eeEvaluateBundle :: proc(
	pin: ^KeyPin,
	directoryIdentity, serverKey: common.IdentityPublicKeyBytes,
	bundle: ^common.UserKeyBundle,
) -> E2EEBundleVerdict {
	if bundle.identityPublicKey == {} {
		return .Invalid
	}
	known := common.KnownDeviceLists{accountKey = bundle.identityPublicKey}
	result, _, err := common.checkUserKeyBundle(bundle, serverKey, &known)
	if err != .None || result != .Valid {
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
	E2EEUser_answered(user)
	bundleCopy := bundle
	pinned, hasPin := KeyStore_pin(&e2ee.store, bundle.userId)
	verdict := e2eeEvaluateBundle(
		hasPin ? pinned : nil,
		State_e2eeDirectoryIdentity(state, serverID, bundle.userId),
		e2ee.store.serverPublicKey,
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
		// Signed again, for instance after a key backup was restored. The digest covers createdAt
		// (KeyPin_matchesDigest), so with the old one every sign-in would fetch the bundle again.
		if bundle.createdAt > pinned.createdAt {
			pinned.createdAt = bundle.createdAt
			State_e2eeSaveStore(state, e2ee)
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
				E2EEUser_answered(user)
			}
		}
	}
	State_e2eeMarkWithoutBundle(state, serverID, e2ee, missingUserIDs, outdatedUserIDs)
	State_e2eeKeysAnswered(state, e2ee)
}

// The server answered for the account with its bundle, or that it has none it can send: there is
// nothing left to ask, whatever the answer means for the pin (#285).
@(private = "file")
E2EEUser_answered :: proc(user: ^E2EEUser) {
	user.fetching = false
	user.wanted = false
	user.digestFetching = false
	user.digestWanted = false
}

// ServerUserKeyDigests (protocol 43, #259): what the server holds for the pinned accounts, by
// digest. A bundle whose digest is the pin's is not fetched until its ML-KEM key is needed
// (State_e2eePeerKeyInfo says Pending until then). Any other is fetched now, which shows a
// changed key at sign-in. So is one whose last bundle this client refused or found under
// another identity key, also when the server now says it has no bundle for it: only a bundle may
// clear that. Accounts without a pin are skipped, since a digest pins nothing.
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
	for ids in ([2][]int{missingUserIDs, outdatedUserIDs}) {
		for userID in ids {
			if user, found := ServerE2EEState_findUser(e2ee, userID); found {
				E2EEUser_digestAnswered(user)
				// "No bundle" is what a fetch would say too, unless one is on its way.
				user.wanted &&= user.fetching
			}
		}
	}
	for digest in digests {
		pin, hasPin := KeyStore_pin(&e2ee.store, digest.userId)
		if !hasPin {
			continue
		}
		user := ServerE2EEState_user(e2ee, digest.userId)
		E2EEUser_digestAnswered(user)
		if KeyPin_matchesDigest(pin^, digest) &&
		   user.status != .Changed &&
		   user.status != .Invalid {
			user.status = .Matches
			if pin.kemKeyLoaded {
				// The key kept from the last session is the server's: nothing to fetch.
				user.wanted &&= user.fetching
			}
		} else {
			append(&fetch, digest.userId)
		}
	}
	State_e2eeMarkWithoutBundle(state, serverID, e2ee, missingUserIDs, outdatedUserIDs, &fetch)
	State_e2eeKeysAnswered(state, e2ee)
	if len(fetch) > 0 {
		State_e2eeRequestUserKeys(state, serverID, fetch[:])
	}
}

@(private = "file")
E2EEUser_digestAnswered :: proc(user: ^E2EEUser) {
	user.digestFetching = false
	user.digestWanted = false
}

// Records that the server has no version 2 bundle for these accounts: none at all, or (protocol
// 43, #260) only a version 1 bundle. Those that keep a key change or an invalid key instead are
// appended to warned, when the caller wants to fetch them.
@(private = "file")
State_e2eeMarkWithoutBundle :: proc(
	state: ^State,
	serverID: int,
	e2ee: ^ServerE2EEState,
	missingUserIDs, outdatedUserIDs: []int,
	warned: ^[dynamic]int = nil,
) {
	selfUserID := State_selfUserID(state, serverID)
	for userIDs, index in ([2][]int{missingUserIDs, outdatedUserIDs}) {
		status := index == 0 ? E2EEServerKeyStatus.NoBundle : .Outdated
		for userID in userIDs {
			if userID <= 0 || userID == selfUserID {
				continue
			}
			marked := E2EEUser_markWithoutBundle(ServerE2EEState_user(e2ee, userID), status)
			if !marked && warned != nil {
				append(warned, userID)
			}
		}
	}
}

// The server says it has no bundle for the account (NoBundle), or only a version 1 one
// (Outdated). Every message that says so goes through here, because it must not soften what the
// server sent before: a key change or an invalid key stays until a bundle that verifies clears
// it, and the result is then false.
@(private = "file")
E2EEUser_markWithoutBundle :: proc(user: ^E2EEUser, status: E2EEServerKeyStatus) -> bool {
	if user.status == .Changed || user.status == .Invalid {
		return false
	}
	user.status = status
	return true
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
		State_e2eeKeysAnswered(state, e2ee)
		return
	}
	if user, found := ServerE2EEState_findUser(e2ee, bundle.userId); found {
		user.status = .Unknown
	}
}

// Checks one directory entry (from ServerUserList or ServerUserUpdated, which carry the
// account's identity key and what the server holds of its bundle) against the pin: another
// identity key than the pin is a key change and asks for the bundle; no bundle for a pinned user
// is "the server is not providing the key", and only a version 1 bundle is Outdated. Neither of
// those two replaces a key change or an invalid key. A current bundle for a pinned user who had
// none, or an outdated one, is fetched (#285): only the bundle says whether it is the pinned one.
State_e2eeCheckDirectoryEntry :: proc(state: ^State, serverID: int, user: common.UserSummary) {
	if State_e2eeDirectoryEntryNeedsBundle(state, serverID, user) {
		State_e2eeRequestUserKeys(state, serverID, {user.id})
	}
}

// State_e2eeCheckDirectoryEntry without the fetch: whether the account's bundle must be fetched.
@(private = "file")
State_e2eeDirectoryEntryNeedsBundle :: proc(
	state: ^State,
	serverID: int,
	user: common.UserSummary,
) -> bool {
	if user.id <= 0 || user.id == State_selfUserID(state, serverID) {
		return false
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok {
		return false
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, user.id)
	if !hasPin {
		switch user.encryptionKey {
		case .Outdated:
			E2EEUser_markWithoutBundle(ServerE2EEState_user(e2ee, user.id), .Outdated)
		case .Current:
			if entry, found := ServerE2EEState_findUser(e2ee, user.id);
			   found && (entry.status == .NoBundle || entry.status == .Outdated) {
				entry.status = .Unknown
			}
		case .None:
			fallthrough
		case:
			E2EEUser_markWithoutBundle(ServerE2EEState_user(e2ee, user.id), .NoBundle)
		}
		return false
	}
	entry := ServerE2EEState_user(e2ee, user.id)
	if user.identityPublicKey != {} && user.identityPublicKey != pin.identityPublicKey {
		if !entry.hasOffered || entry.offered.identityPublicKey != user.identityPublicKey {
			entry.hasOffered = false
		}
		entry.status = .Changed
		return true
	}
	switch user.encryptionKey {
	case .Current:
		// Only the bundle or its digest says whether it is the pinned one.
		return entry.status == .NoBundle || entry.status == .Outdated
	case .Outdated:
		E2EEUser_markWithoutBundle(entry, .Outdated)
	case .None:
		fallthrough
	case:
		E2EEUser_markWithoutBundle(entry, .NoBundle)
	}
	return false
}

// After ServerUserList replaced the directory.
State_e2eeDirectoryReceived :: proc(state: ^State, serverID: int) {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	fetch := make([dynamic]int, 0, 4)
	defer delete(fetch)
	for user in state.serverDirectCaches[index].users {
		if State_e2eeDirectoryEntryNeedsBundle(state, serverID, user) {
			append(&fetch, user.id)
		}
	}
	if len(fetch) > 0 {
		State_e2eeRequestUserKeys(state, serverID, fetch[:])
	}
	// The list is read from the database, so requests refused for the database work again too.
	State_e2eeRetryAllSooner(state, serverID)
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
			if info.hasOfferedKey {
				info.offeredKey = user.offered.identityPublicKey
			}
		}
	}
	info.state = e2eeKeyStateFor(
		info.hasPin,
		info.kemAlgorithm != .None,
		info.verified,
		status,
	)
	info.blockReason = e2eeBlockReasonFor(info.state)
	// Protocol 40 (#247, PQ1): envelopes wrap to the pin's ML-KEM key, so a pin without one, or
	// whose key is not in memory yet, cannot be encrypted to: a fetch loads or adds it (Pending).
	// Since protocol 43 (#259) this is every pinned peer nothing was sealed to in this run, also
	// after its digest matched. It never fetches in a loop: each answer to a fetch either loads
	// the key (a bundle that matches or replaces the pin) or sets a status that blocks for its
	// own reason (no bundle, outdated, changed, invalid).
	//
	// #285: nor can one this session has not confirmed (State_e2eeConnected): the digest that
	// matches or the bundle sets Matches. The digest is on its way, or asked for again, so this
	// ends too.
	if info.blockReason == .None && (!info.kemKeyLoaded || status != .Matches) {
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
	name := common.nameInText(name)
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
	// #285: with a question about the account still open, the offered bundle may be one from
	// before a reconnect, so its answer comes first.
	user.status = user.wanted || user.digestWanted ? .Unknown : .Matches
	user.hasOffered = false
	user.notice = .None
	State_e2eeSaveStore(state, e2ee)
	// Messages that waited for a key open with the new pin, and so do, this once, the ones of
	// this contact whose signature the old one did not verify (#85): the user just said whose
	// key it is. Everything already opened stays as it is, sent with an earlier identity key.
	State_messagesIdentityTrusted(state, serverID, userID)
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

// A heap buffer for an envelope (version 3, protocol 49) of wrapCount wraps around
// plaintextLength bytes: a 100-wrap SenderKey or VoiceKey envelope is about 116 KiB, too much
// for a stack frame. Free it with e2eeEnvelopeBufferFree, which wipes it.
e2eeEnvelopeBufferMake :: proc(wrapCount, plaintextLength: int) -> []u8 {
	return make([]u8, common.sealedEnvelopeV3Size(wrapCount, plaintextLength))
}

e2eeEnvelopeBufferFree :: proc(buffer: []u8) {
	if len(buffer) > 0 {
		crypto.zero_explicit(raw_data(buffer), len(buffer))
	}
	delete(buffer)
}

// The name of userID's pinned encryption key (protocol 49); zero without a pin.
State_e2eePeerKeyID :: proc(state: ^State, serverID, userID: int) -> common.EncryptionKeyID {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		if pin, hasPin := KeyStore_pin(&state.e2ee[index].store, userID); hasPin {
			return KeyPin_encryptionKeyID(pin^)
		}
	}
	return {}
}

// The pinned ML-KEM-768 key of userID when it is in memory, the key an envelope wraps to
// (protocol 40); nil otherwise. Pure (State_e2eeRequestUserKeys fetches a missing one). Owned by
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
