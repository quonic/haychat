package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:fmt"
import "core:slice"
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
// - A new encryption key of one of the account's devices, correctly signed and newer than the
//   pinned one, replaces it. "Verified" stays and there is no notice, because the pinned account
//   key vouches for the device (protocol 50, #86, keystore_pins.odin). An older one is refused
//   (no rollback).
// - This device's own keys come from config.json. The account itself has a pin only once it has a
//   device list (protocol 50, #86, State_ownPin); until then it is never fetched either.
// - Protocol 39 (#246, post-quantum design 4.4): every bundle carries an ML-KEM-768 key. A pin
//   holds the key's SHA-256 digest and, in memory only, the parsed key (KeyPinBundle.kemKey),
//   filled from a fetched bundle whose key hashes to the digest. A pin with a digest is never
//   replaced by a bundle without an ML-KEM key: such a bundle does not verify at all.
//   State_e2eePeerKEMKeyLoaded is how the envelope v2 code (Q3) gets a peer's key.
// - Protocol 50 (#86): an account can have several devices, each with a bundle of its own, and
//   lists that say which. What an answer means for the pin is in e2ee_devices.odin.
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
//   (KeyPinBundle_keyID), and the server stores nothing with a wrap for a key that is no
//   longer its account's. State_e2eeKeysOutdated takes the accounts such a refusal names
//   (seal_refused.odin).
// - A key change or an invalid key is cleared only by a bundle that verifies against the pin, or
//   by the user trusting the new key. "No bundle" does not clear it either, whether a fetch, a
//   digest answer or the user list says so (E2EEUser_markWithoutBundle): it is as unsigned as a
//   digest, and once it had replaced the warning, a digest naming the pin would read as Matches.
// - #445: that the server does not provide a pinned account's key is known once it has answered
//   about the account in this session. The user list is no such answer: it comes first after a
//   sign-in, and does not say why there is no key, as the device lists in an answer do.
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
	// Protocol 50 (#86): pinned, and one of the account's devices named a device list that nobody
	// has sent yet. It may say that a device was removed, so nothing is sealed until it is here.
	AwaitingLists,
	// Pinned, and the account removed a device, but none of the others has made a new key since:
	// they are switched off. What the server says it has does not matter then.
	AwaitingNewKey,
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
	AwaitingLists, // Asked for as long as something waits for it (State_e2eeSendDeviceLists)
	AwaitingNewKey, // The server tells everybody of the new key when it comes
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

// The query E2 builds on. The keys are the pin's (zero without one): the account key, and the
// encryption keys of the device that is sealed to (KeyPin_sealingBundle).
E2EEPeerKeyInfo :: struct {
	state:               E2EEKeyState,
	canEncrypt:          bool,
	blockReason:         E2EEBlockReason,
	hasPin:              bool,
	identityPublicKey:   common.IdentityPublicKeyBytes,
	encryptionPublicKey: common.EncryptionPublicKeyBytes,
	createdAt:           u64,
	verified:            bool,
	// KeyChanged: whether the server sent a valid bundle under the new identity key, which
	// Trust the new key would pin.
	hasOfferedKey:       bool,
	offeredKey:          common.IdentityPublicKeyBytes,
	// Protocol 39: the pin's ML-KEM algorithm (None for a version 1 pin) and whether its key
	// is in memory (State_e2eePeerKEMKeyLoaded), or those of all its devices.
	kemAlgorithm:        common.KEMAlgorithm,
	kemKeyLoaded:        bool,
}

E2EEUser :: struct {
	userID:     int,
	status:     E2EEServerKeyStatus,
	// Changed: what the server sent for the new account key, checked, when it sent something that
	// can be pinned. Owned.
	offered:    KeyPin,
	hasOffered: bool,
	// A ClientFetchUserKeys for this user is on its way.
	fetching:   bool,
	// #285: somebody asked for the bundle and the server has not answered (e2ee_retry.odin).
	wanted:     bool,
	// The same for the digest sign-in asks for.
	digestFetching, digestWanted: bool,
	// The same for the lists that the account's pin waits for (e2ee_devices.odin).
	listsFetching, listsWanted: bool,
	// The account's newest device lists that the server's last full answer did not have. Owned.
	serverLacks: [dynamic]common.DeviceListHash,
	// Protocol 54: the names of every key in that answer, of whatever device. Those that a direct
	// message is not sealed to are named in it (State_directRecipients). Owned.
	servedKeys: [dynamic]common.EncryptionKeyID,
	// Who signed messages of this account that nobody here knows: asked about, and still unknown
	// after the server's answer (State_messageSignerWaits). In this session. Owned.
	askedSigners, unknownSigners: [dynamic]common.DeviceTag,
	// Messages and edits of this account that were checked while an answer about it was due, and
	// those that were marked afterwards (early_messages.odin). Owned.
	early:        map[EarlyMessageRef]EarlyMessage,
	marked:       map[EarlyMessageRef]struct{},
	earlyDeletes: map[EarlyDeleteRef]EarlyDelete,
	earlyUntilMS: i64, // When the oldest of them is over (State_e2eeNowMS)
}

E2EEUser_deinit :: proc(user: ^E2EEUser) {
	E2EEUser_clearOffered(user)
	delete(user.serverLacks)
	delete(user.servedKeys)
	delete(user.askedSigners)
	delete(user.unknownSigners)
	delete(user.early)
	delete(user.marked)
	delete(user.earlyDeletes)
	user^ = {}
}

E2EEUser_clearOffered :: proc(user: ^E2EEUser) {
	KeyPin_deinit(&user.offered)
	user.hasOffered = false
}

// Takes offered.
E2EEUser_setOffered :: proc(user: ^E2EEUser, offered: KeyPin) {
	E2EEUser_clearOffered(user)
	user.offered = offered
	user.hasOffered = true
}

ServerE2EEState :: struct {
	serverID:           int,
	store:              KeyStore,
	// Its file was there and could not be read, because another program had it open for instance:
	// it is not loaded, and there is no sign-in until it can be
	// (ClientServerTransport.awaitsKeyStore).
	storeUnread:        bool,
	// How many sessions in a row ended for that, for the time to the next one.
	storeUnreadEnds:    int,
	users:              [dynamic]E2EEUser,
	// This session's bundle went out (once per session, design 3.1, and again when the server
	// says that it holds another one, State_e2eeKeysOutdated).
	published:          bool,
	// It was refused as older than the server's, signed again and sent again (once per session).
	publishedAgain:     bool,
	// The device lists that it names (State_e2eeOwnListsChanged).
	publishedLists:     common.DeviceListNames,
	// This account's newest device lists are not the ones that the server has, as far as is known:
	// nothing is published until they are.
	ownListsDiffer:     bool,
	// Protocol 49: when the bundle goes out again after ENCRYPTION_KEY_RATE_MESSAGE, or after the
	// config with a new key could not be saved (State_e2eeNowMS); 0 while nothing waits.
	publishRetryMS:     i64,
	// The server has not heard yet which older encryption keys this device has
	// (State_sendHeldKeys).
	heldKeysDue:        bool,
	// A copy of this profile gave the server a newer key of this device. Nothing is published or
	// sealed here until the user has said what it is (State_answerCopyQuestion).
	ownKeyOutdated:     bool,
	// #285 (e2ee_retry.odin): the pause after failed key requests, and since when the ones on
	// their way have had no answer (0: none is on its way).
	keyRetry:           E2EERetry,
	keysWaitingSinceMS: i64,
	// Deletes that waited for an answer are to be looked at again (State_earlyMessagesSettle).
	deletesDue:         bool,
	// The account whose lists are on their way to the server, and when the next may go
	// (e2ee_devices.odin).
	listUploadUserID:   int,
	listUploadDueMS:    i64,
	// What the server says of this account's devices (devices_seen.odin).
	accountDevices:     [dynamic]common.AccountDevice,
	// This session's sign-in number, until the key store with it is on the disk and it was
	// confirmed (State_e2eeSignInStored); 0 for none.
	signInToConfirm:    u64,
	// The user wants the account to take the display name that is set here, until a sign-in went
	// through or the server refused the name (State_useDisplayNameOnServer).
	renameAsked:        bool,
	// The user was told that the store is read-only.
	readOnlyShown:      bool,
	// The store has something new that can wait for the end of the frame (State_e2eeSaveLater).
	saveDue:            bool,
	// When the pins' heardAt moves up next while the session lasts (State_e2eeNowMS).
	heardDueMS:         i64,
	// It has something from another computer of the account, whose message is confirmed once it is
	// written (own_messages_receive.odin).
	toldChanged:        bool,
}

ServerE2EEState_deinit :: proc(server: ^ServerE2EEState) {
	KeyStore_deinit(&server.store)
	ServerE2EEState_forgetUsers(server)
	delete(server.accountDevices)
	server^ = {}
}

ServerE2EEState_forgetUsers :: proc(server: ^ServerE2EEState) {
	for &user in server.users {
		E2EEUser_deinit(&user)
	}
	delete(server.users)
	server.users = nil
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

// What could not be written stays with the client (keystore_unsaved.odin): the server's next store
// goes on from it.
State_removeServerE2EE :: proc(state: ^State, serverID: int) {
	State_e2eeHeardUntil(state, serverID)
	State_e2eeSaveDueStores(state)
	State_ownMessagesReset(state, serverID)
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

ServerE2EEState_findUser :: proc(server: ^ServerE2EEState, userID: int) -> (^E2EEUser, bool) {
	for &user in server.users {
		if user.userID == userID {
			return &user, true
		}
	}
	return nil, false
}

// Loads the server's key store for its pinned key, or reloads it when the pin changed (the
// server key was trusted again: a fresh store, design 3.3). False while the server has no pin. The
// user is told of a store that cannot be written, but not yet with quiet, for a server that is not
// in use.
State_e2eeEnsureStore :: proc(
	state: ^State,
	serverID: int,
	quiet := false,
) -> (
	^ServerE2EEState,
	bool,
) {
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
	if !e2ee.store.loaded || e2ee.store.serverPublicKey != serverKey {
		State_e2eeSaveDueStores(state)
		KeyStore_deinit(&e2ee.store)
		ServerE2EEState_forgetUsers(e2ee)
		canRead: bool
		e2ee.store, canRead = State_loadKeyStore(
			state,
			keyStorePath(state.keyStoreDir, fingerprint),
			serverKey,
		)
		e2ee.storeUnread = !canRead
		if !canRead {
			return e2ee, false
		}
		e2ee.storeUnreadEnds = 0
		e2ee.readOnlyShown = false
		deviceKey, hasKey := Config_deviceKey(state.config)
		changed := KeyStore_sourcesFollow(&e2ee.store, State_ownDeviceLists(state))
		changed |= hasKey && KeyStore_marksAreOwn(&e2ee.store, deviceKey)
		changed |= State_takeBackLost(state, e2ee)
		if changed && e2ee.store.writable {
			e2ee.saveDue = true
		}
	}
	if !e2ee.store.writable && !quiet && !e2ee.readOnlyShown {
		e2ee.readOnlyShown = true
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
// would take too long on this thread (message_cache_worker.odin). The sign-in number that waits for
// that is confirmed once it is there (State_e2eeSignInStored). One that cannot be written is tried
// again until it is (keystore_unsaved.odin).
State_e2eeSaveStore :: proc(state: ^State, e2ee: ^ServerE2EEState) {
	e2ee.saveDue = false
	State_ownFactsChanged(state)
	store := &e2ee.store
	signInNumber := State_e2eeSignInToConfirm(state^, store.serverPublicKey)
	if len(store.path) == 0 {
		State_e2eeSignInStored(state, store.serverPublicKey, signInNumber)
		return
	}
	reason := store.loadError
	if store.writable {
		if data, ok := keyStoreEncode(store^); ok {
			State_writeKeyStore(
				state,
				{
					path = strings.clone(store.path),
					data = data,
					serverKey = store.serverPublicKey,
					signInNumber = signInNumber,
				},
			)
			return
		}
		reason = "the key store could not be encoded"
	}
	State_setChatStatus(state, fmt.tprintf("%s%s", KEY_STORE_NOT_SAVED_TEXT, reason))
}

// Writes the store at the end of this frame, once for everything that asked for it (#79): encoding
// it takes as long as it has chains, and one page of messages can prove 50 of them. Only for what
// the client gets again when it is lost, which is a sender chain that came from the server.
// Everything that must be on the disk before something goes out is written at once.
State_e2eeSaveLater :: proc(state: ^State, serverID: int) {
	if e2ee, ok := State_e2eeEnsureStore(state, serverID); ok && e2ee != nil {
		e2ee.saveDue = true
	}
}

// The end of a frame, and before a store is read from the disk, replaced or closed.
State_e2eeSaveDueStores :: proc(state: ^State) {
	for &e2ee in state.e2ee {
		if e2ee.saveDue {
			State_e2eeSaveStore(state, &e2ee)
		}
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
//
// Protocol 50 (#86): device and signedInName are what State_e2eeSignedIn stores, and the lists that
// a pin still waits for are asked for again.
State_e2eeConnected :: proc(
	state: ^State,
	serverID: int,
	device: common.SignInDevice = {},
	signedInName := "",
) {
	State_e2eeLoadStores(state)
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if e2ee == nil {
		return
	}
	State_e2eeConnectionReset(state, serverID)
	State_e2eeSignedIn(state, serverID, device, signedInName)
	for &user in e2ee.users {
		// What the server said in the last session is no answer in this one. A warning stays.
		#partial switch user.status {
		case .Matches, .NoBundle, .Outdated:
			user.status = .Unknown
		}
	}
	State_e2eeOwnConnected(state, serverID, device)
	State_e2eePublish(state, serverID)
	for pin in e2ee.store.pins {
		if len(pin.awaited) > 0 {
			ServerE2EEState_user(e2ee, pin.userID).listsWanted = true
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
	e2ee := State_e2eeServer(state, serverID)
	pinned := make([dynamic]int, 0, len(e2ee.store.pins))
	defer delete(pinned)
	for pin in e2ee.store.pins {
		// This account's own pin too: its other devices may have new keys.
		if pin.userID > 0 {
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
	State_ownMessagesReset(state, serverID)
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	e2ee := &state.e2ee[index]
	State_e2eeHeardUntil(state, serverID)
	e2ee.heardDueMS = State_e2eeNowMS(state) + KEY_PIN_HEARD_STEP_SECONDS * 1_000
	e2ee.published = false
	e2ee.publishedAgain = false
	e2ee.ownListsDiffer = false
	e2ee.publishRetryMS = 0
	e2ee.keyRetry = {}
	e2ee.keysWaitingSinceMS = 0
	for &user in e2ee.users {
		// wanted stays: the next session asks again.
		user.fetching = false
		user.digestFetching = false
		user.digestWanted = false
		user.listsFetching = false
		clear(&user.unknownSigners)
	}
	for &pin in e2ee.store.pins {
		pin.isCurrent = false
	}
	e2ee.listUploadUserID = 0
	e2ee.listUploadDueMS = 0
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
	if !e2ee.store.loaded || !State_keepPinnedOwnLists(state, serverID) {
		return false
	}
	if e2ee.published {
		return true // with the new key that a list brought
	}
	if e2ee.ownListsDiffer || e2ee.ownKeyOutdated {
		return false
	}
	lists, listsOK := State_ownListNames(state, serverID)
	bundle, ok := Config_deviceKeyBundle(state.config, e2ee.store.serverPublicKey, lists)
	if !ok || !listsOK {
		if !Config_listsNeedJoining(state.config) {
			State_setChatStatus(state, "This profile has no valid encryption key")
		}
		return false
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	e2ee.published = e2eePublishBridge(transport, bundle)
	e2ee.publishedLists = lists
	return e2ee.published
}

// ENCRYPTION_KEY_OLDER_MESSAGE (protocol 50, #86): for this device the server has other keys, which
// are at least as new, and the user said that there is no other copy of the profile
// (State_answerCopyQuestion). As long as they stay there, what others seal cannot be opened here.
// So this one's keys are signed again as of now and sent again. Once per session: with a clock that
// is behind they are still older. Returns false in that case, and the user is told what to do
// (ENCRYPTION_KEY_CLOCK_TEXT).
State_e2eePublishAsNewer :: proc(state: ^State, serverID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 || state.e2ee[index].publishedAgain {
		return false
	}
	state.e2ee[index].publishedAgain = true
	if !Config_signKeysAgain(&state.config) {
		return false
	}
	State_saveConfig(state)
	state.e2ee[index].published = false
	if !State_e2eePublish(state, serverID) {
		return false
	}
	State_setChatStatus(state, ENCRYPTION_KEY_AGAIN_TEXT)
	return true
}

ENCRYPTION_KEY_AGAIN_TEXT :: "People encrypt for the keys of this computer again."
ENCRYPTION_KEY_CLOCK_TEXT ::
	"This server has a newer encryption key of this computer, so people cannot send it encrypted " +
	"messages. Check the clock of this computer, then connect again."

// The server refused an envelope because its wraps name keys of userIDs that are not theirs any
// more (ServerSealRefused): those pins are not sealed to until their bundles arrived again
// (State_e2eePeerKeyInfo says Pending), and they are fetched now, not waiting for a digest. The
// answer decides as always: a newer bundle or the pinned one can be sealed to, one that fails its
// checks or none blocks for its own reason. This account's own ID means that the server holds
// another bundle than this profile's, or that another device of the account has a new key: this
// device's bundle is published again, in front of whatever is sealed next, and an account with
// device lists fetches its own keys as well.
State_e2eeKeysOutdated :: proc(state: ^State, serverID: int, userIDs: []int) {
	selfUserID := State_selfUserID(state, serverID)
	e2ee := State_e2eeServer(state, serverID)
	fetch := make([dynamic]int, 0, len(userIDs))
	defer delete(fetch)
	for userID in userIDs {
		if userID == selfUserID {
			e2ee.published = false
			State_e2eePublish(state, serverID)
			if State_ownPin(state, serverID) == nil {
				continue
			}
		}
		user := ServerE2EEState_user(e2ee, userID)
		if user.status == .Matches {
			user.status = .Unknown
		}
		append(&fetch, userID)
	}
	State_e2eeRequestUserKeys(state, serverID, fetch[:], forceBundle = true)
}

// Fetches the bundles of userIDs (in batches of USER_KEYS_FETCH_MAX), skipping this account while
// it has no device list, invalid IDs, repeats, and users whose fetch is already on its way.
// Answers arrive as ServerUserKeys (State_e2eeReceiveUserKeys). Returns how many IDs were
// requested.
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
	skippedUserID := State_selfUserID(state, serverID)
	if State_ownPin(state, serverID) != nil {
		skippedUserID = 0
	}
	e2ee := State_e2eeServer(state, serverID)
	for userID in userIDs {
		if userID > 0 && userID != skippedUserID {
			ServerE2EEState_user(e2ee, userID).wanted = true
		}
	}
	return State_e2eeSendWantedKeys(state, serverID, forceBundle)
}

// What the server said of the account's key in this session. This account's own always matches.
State_e2eeServerKeyStatus :: proc(state: ^State, serverID, userID: int) -> E2EEServerKeyStatus {
	if userID == State_selfUserID(state, serverID) {
		return .Matches
	}
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		if user, found := ServerE2EEState_findUser(&state.e2ee[index], userID); found {
			return user.status
		}
	}
	return .Unknown
}

// Whether a fetch of the account's bundle is on its way (the harness's user_key_digests).
State_e2eeIsFetching :: proc(state: ^State, serverID, userID: int) -> bool {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		user, found := ServerE2EEState_findUser(&state.e2ee[index], userID)
		return found && user.fetching
	}
	return false
}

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

// ServerUserKeys: applies the bundles and device lists of every account in it, and marks the
// requested users without a bundle.
State_e2eeReceiveUserKeys :: proc(
	state: ^State,
	serverID: int,
	keys: []common.UserKeyBundle,
	missingUserIDs: []int,
	outdatedUserIDs: []int = nil,
	deviceLists: []common.UserDeviceList = nil,
) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return
	}
	userIDs := make([dynamic]int, 0, len(keys), context.temp_allocator)
	for bundle in keys {
		if !slice.contains(userIDs[:], bundle.userId) {
			append(&userIDs, bundle.userId)
		}
	}
	for list in deviceLists {
		if !slice.contains(userIDs[:], list.userId) {
			append(&userIDs, list.userId)
		}
	}
	for userID in userIDs {
		bundles := make([dynamic]common.UserKeyBundle, 0, 1, context.temp_allocator)
		for bundle in keys {
			if bundle.userId == userID {
				append(&bundles, bundle)
			}
		}
		lists := make([dynamic][]u8, 0, 1, context.temp_allocator)
		for list in deviceLists {
			if list.userId == userID {
				append(&lists, list.list)
			}
		}
		State_e2eeApplyKeys(state, serverID, userID, bundles[:], lists[:], complete = true)
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok {
		return
	}
	for ids in ([2][]int{missingUserIDs, outdatedUserIDs}) {
		for userID in ids {
			if user, found := ServerE2EEState_findUser(e2ee, userID); found {
				E2EEUser_answered(user)
				clear(&user.servedKeys)
				E2EEUser_signersAnswered(user)
			}
		}
	}
	State_e2eeMarkWithoutBundle(state, serverID, e2ee, missingUserIDs, outdatedUserIDs)
	// This account's lists were taken in above, while it was not known here that the server has no
	// key with them: the one computer that had one was removed. This one's may go there now.
	selfUserID := State_selfUserID(state, serverID)
	if slice.contains(userIDs[:], selfUserID) &&
	   (slice.contains(missingUserIDs, selfUserID) ||
			   slice.contains(outdatedUserIDs, selfUserID)) {
		State_e2eeOwnListsChanged(state, serverID)
	}
	State_e2eeKeysAnswered(state, e2ee)
}

// The server answered for the account with its bundle, or that it has none it can send: there is
// nothing left to ask, whatever the answer means for the pin (#285).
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
	heard := false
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
		matches := KeyPin_matchesDigest(pin^, digest)
		if matches {
			KeyPin_allServed(pin)
			heard |= KeyPin_heardWhole(pin)
		}
		if matches &&
		   KeyPin_sealingBundle(pin) != nil &&
		   user.status != .Changed &&
		   user.status != .Invalid {
			user.status = .Matches
			if KeyPin_sealingKeysLoaded(pin) {
				// The key kept from the last session is the server's: nothing to fetch.
				user.wanted &&= user.fetching
			}
		} else {
			append(&fetch, digest.userId)
		}
	}
	State_e2eeMarkWithoutBundle(state, serverID, e2ee, missingUserIDs, outdatedUserIDs, &fetch)
	State_e2eeKeysAnswered(state, e2ee)
	if heard && e2ee.store.writable {
		e2ee.saveDue = true
	}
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
			if userID <= 0 ||
			   (userID == selfUserID && State_ownPin(state, serverID) == nil) {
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
	if !ok {
		return
	}
	if bundle.userId == State_selfUserID(state, serverID) {
		State_e2eeOwnKeyChanged(state, serverID, bundle)
		return
	}
	if KeyStore_pinIndex(e2ee.store, bundle.userId) >= 0 {
		State_e2eeApplyKeys(state, serverID, bundle.userId, {bundle}, nil, complete = false)
		State_e2eeKeysAnswered(state, e2ee)
		return
	}
	if user, found := ServerE2EEState_findUser(e2ee, bundle.userId); found {
		user.status = .Unknown
	}
}

// Checks one directory entry (from ServerUserList or ServerUserUpdated, which carry the
// account's identity key and what the server holds of its bundle) against the pin: another
// identity key than the pin is a key change and asks for the bundle. A current bundle for a pinned
// user who had none, or an outdated one, is fetched (#285): only the bundle says whether it is the
// pinned one. So is that of a pinned user whom the entry says to have none, or only a version 1
// bundle after a version 2 one (#445): until the server answers, whoever writes to them waits.
// Neither replaces a key change or an invalid key. Where the entry can be true as it is, for a user
// without a pin and for a version 1 bundle of one who never had another, it counts.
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
	if user.identityPublicKey != {} && user.identityPublicKey != pin.known.accountKey {
		if entry.offered.known.accountKey != user.identityPublicKey {
			E2EEUser_clearOffered(entry)
		}
		entry.status = .Changed
		return true
	}
	switch user.encryptionKey {
	case .Current:
		// Only the bundle or its digest says whether it is the pinned one.
		return entry.status == .NoBundle || entry.status == .Outdated
	case .Outdated:
		if !KeyPin_hasKEM(pin^) {
			E2EEUser_markWithoutBundle(entry, .Outdated)
			return false
		}
		fallthrough
	case .None:
		fallthrough
	case:
		if entry.status != .Unknown && entry.status != .Matches {
			return false // The server has said so, or there is a warning
		}
		entry.status = .Unknown
		return !entry.wanted && !entry.digestWanted
	}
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
// key and keeps its warning (#260). awaitsLists: KeyPin.awaited is not empty. awaitsNewKey:
// KeyPin_awaitsNewKey.
e2eeKeyStateFor :: proc(
	hasPin, pinHasKEM, verified: bool,
	status: E2EEServerKeyStatus,
	awaitsLists := false,
	awaitsNewKey := false,
) -> E2EEKeyState {
	if hasPin {
		if awaitsNewKey && !awaitsLists {
			// Also after an invalid key: only one that verifies ends the wait.
			#partial switch status {
			case .Matches, .NoBundle, .Outdated, .Invalid:
				return .AwaitingNewKey
			}
		}
		switch status {
		case .Unknown, .Matches:
			if awaitsLists {
				return .AwaitingLists
			}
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
	case .AwaitingLists:
		return .AwaitingLists
	case .AwaitingNewKey:
		return .AwaitingNewKey
	}
	return .Pending
}

// Whether encryption to userID on serverID is possible, why not, and the pinned keys (E2's
// entry point). Pure: never fetches; a Pending peer needs State_e2eeRequestUserKeys.
State_e2eePeerKeyInfo :: proc(state: ^State, serverID, userID: int) -> (info: E2EEPeerKeyInfo) {
	status := E2EEServerKeyStatus.Unknown
	pinHasKEM, awaitsLists, awaitsNewKey := false, false, false
	index := State_e2eeServerIndex(state^, serverID)
	if index >= 0 {
		e2ee := &state.e2ee[index]
		if pin, hasPin := KeyStore_pin(&e2ee.store, userID); hasPin {
			info.hasPin = true
			info.identityPublicKey = pin.known.accountKey
			info.verified = KeyPin_isVerified(pin^)
			pinHasKEM = KeyPin_hasKEM(pin^)
			awaitsLists = len(pin.awaited) > 0
			awaitsNewKey = KeyPin_awaitsNewKey(pin)
			if sealing := KeyPin_sealingBundle(pin); sealing != nil {
				info.encryptionPublicKey = sealing.encryptionPublicKey
				info.createdAt = sealing.createdAt
				info.kemAlgorithm = sealing.kemAlgorithm
				info.kemKeyLoaded = KeyPin_sealingKeysLoaded(pin)
			}
		}
		if user, found := ServerE2EEState_findUser(e2ee, userID); found {
			status = user.status
			info.hasOfferedKey = user.status == .Changed && user.hasOffered
			if info.hasOfferedKey {
				info.offeredKey = user.offered.known.accountKey
			}
		}
	}
	info.state = e2eeKeyStateFor(
		info.hasPin,
		pinHasKEM,
		info.verified,
		status,
		awaitsLists,
		awaitsNewKey,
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

// The sentence for a peer's key state, for banners and the harness; "" when there is nothing to say
// (Unverified, Verified). name is the peer's display name.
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
	case .AwaitingLists:
		return fmt.aprintf("Waiting for %s's device list", name, allocator = allocator)
	case .AwaitingNewKey:
		return fmt.aprintf("%s has to start HayChat once", name, allocator = allocator)
	case .Unverified, .Verified:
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
	case .AwaitingLists:
		return "awaiting_device_list"
	case .AwaitingNewKey:
		return "awaiting_new_key"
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
	accountKey := user.offered.known.accountKey
	user.offered.verified = verified
	user.offered.firstSeen = e2eeNowUnix()
	user.offered.keyChanged = true
	user.offered.isCurrent = false // The offer may be from an earlier session
	KeyStore_setPin(&e2ee.store, user.offered)
	KeyStore_settleTakenBack(&e2ee.store)
	user.offered = {}
	// #285: with a question about the account still open, the offered bundle may be one from
	// before a reconnect, so its answer comes first.
	user.status = user.wanted || user.digestWanted ? .Unknown : .Matches
	user.hasOffered = false
	State_e2eeShareLists(state, accountKey)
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
			KeyStore_settleTakenBack(&e2ee.store)
			State_e2eeSaveStore(state, e2ee)
		}
		return true
	case .Unknown, .NotSetUp, .NotProvided, .InvalidKey, .Outdated, .AwaitingLists,
	     .AwaitingNewKey:
	}
	return false
}

// userID signed a message that the server dates timestamp, with a device that this profile knows
// as active. If the pin came with a key backup and the message is from after it was made, this
// computer now knows as much of the account's devices as one that was on the whole time: the
// signature names the account's newest lists. (A message says nothing of its own time that its
// sender signed. A server that lies about it hides the same removal from everybody.)
State_contactHeard :: proc(state: ^State, serverID, userID: int, timestamp: string) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	e2ee := &state.e2ee[index]
	pin, pinned := KeyStore_pin(&e2ee.store, userID)
	if !pinned || pin.restoredFrom == 0 {
		return
	}
	if entry := KeyStore_takenBackOf(&e2ee.store, userID); entry != nil && entry.key {
		return // whose key it is no message can say
	}
	if sentUS, ok := parseServerTimestampUS(timestamp);
	   ok && sentUS / 1_000_000 > pin.restoredFrom {
		pin.restoredFrom = 0
		State_e2eeSaveStore(state, e2ee)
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
		peerKey = user.offered.known.accountKey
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
	State_ownMessagesClose(state)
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
	if !hasPin {
		return nil
	}
	sealing := KeyPin_sealingBundle(pin)
	return sealing != nil ? sealing.kemKey : nil
}
