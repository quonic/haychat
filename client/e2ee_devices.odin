package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// The devices of accounts (protocol 50, #86, docs/plan/2026-12-24-multi-device.md, sections 5.5
// and 5.6): what a key answer says of an account, its device lists on every server this profile
// knows it from, this account's own devices (own_devices.odin), and this profile's own sign-in
// numbers. The pins are in keystore_pins.odin.
//
// - ServerUserKeys has the bundles of an account's devices, the lists that those name and the
//   account's newest ones. ServerUserDevicesChanged only says that a list was stored: the client
//   then asks for the keys again.
// - A list is signed by the account key, which is the same on every server. So what is learned of a
//   contact on one server counts for the pins of the same account key on all of them, also on those
//   that are not connected: their key stores are loaded with the first connection. A server that
//   does not have a list gets it from here (ClientStoreDeviceLists).
// - A list that a device named and that nobody has sent yet is asked for by its name
//   (ClientFetchDeviceLists) until it is here or the device is known to be removed. Nothing is
//   sealed to the account meanwhile (E2EEKeyState.AwaitingLists), also after a restart.

// bundle is this device's, which names the lists, or nil.
E2EEStoreListsBridge :: proc(
	transport: ^ClientServerTransport,
	lists: [][]u8,
	bundle: Maybe(common.DeviceKeyBundle),
) -> bool
E2EEFetchListsBridge :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	names: []common.DeviceListName,
) -> bool
E2EEConfirmSignInBridge :: proc(transport: ^ClientServerTransport, number: u64) -> bool

// Sends go through these; tests swap them under e2eeSendBridgeTestMutex.
e2eeStoreListsBridge: E2EEStoreListsBridge = ClientServerTransport_storeDeviceLists
e2eeFetchListsBridge: E2EEFetchListsBridge = ClientServerTransport_fetchDeviceLists
e2eeConfirmSignInBridge: E2EEConfirmSignInBridge = ClientServerTransport_confirmSignIn

// Between two uploads of lists to one server, which takes DEVICE_LIST_PACKETS_PER_MINUTE.
E2EE_LIST_UPLOAD_INTERVAL_MS :: 60_000 / common.DEVICE_LIST_PACKETS_PER_MINUTE

// The account that an answer is about, or false if it is about none. The first bundle says it, or
// without one the first list: what is of another account is refused when it is taken in.
e2eeAnswerAccount :: proc(
	bundles: []common.UserKeyBundle,
	lists: [][]u8,
) -> (
	accountKey: common.IdentityPublicKeyBytes,
	ok: bool,
) {
	if len(bundles) > 0 {
		return bundles[0].identityPublicKey, true
	}
	if len(lists) == 0 {
		return {}, false
	}
	buffer: [common.DEVICES_EVER_MAX]common.DeviceEntry
	list, err := common.decodeDeviceList(lists[0], buffer[:])
	return list.accountKey, err == .None
}

// Applies what the server sent of one account. complete: these are all its bundles (an answer to a
// fetch), else one that was just stored. An answer without bundles changes no status: the server
// lists the account as one without a key as well (State_e2eeMarkWithoutBundle).
State_e2eeApplyKeys :: proc(
	state: ^State,
	serverID, userID: int,
	bundles: []common.UserKeyBundle,
	lists: [][]u8,
	complete: bool,
) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || userID <= 0 {
		return
	}
	user := ServerE2EEState_user(e2ee, userID)
	E2EEUser_answered(user)
	if complete {
		clear(&user.servedKeys)
		for &bundle in bundles {
			append(&user.servedKeys, userKeyBundleKeyID(&bundle))
		}
		E2EEUser_signersAnswered(user)
	}
	if userID == State_selfUserID(state, serverID) {
		State_e2eeApplyOwnKeys(state, serverID, bundles, lists, complete)
		return
	}
	accountKey, hasAccount := e2eeAnswerAccount(bundles, lists)
	if !hasAccount {
		user.status = .Invalid
		return
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, userID)
	if hasPin && pin.known.accountKey == accountKey {
		State_e2eeApplyToPin(state, serverID, userID, bundles, lists, complete)
		return
	}
	if len(bundles) == 0 {
		return
	}

	// Another account key than the pinned one, or no pin: what the server sent has to stand by
	// itself.
	fresh := KeyPin_init(userID, accountKey, e2eeNowUnix())
	answer := KeyPin_takeKeys(&fresh, e2ee.store.serverPublicKey, bundles, lists, complete)
	directoryKey := State_e2eeDirectoryIdentity(state, serverID, userID)
	switch {
	case answer.refused || answer.unknownDevice || len(fresh.awaited) > 0:
		// The answer has to have the lists that its bundles name.
		user.status = .Invalid
	case !hasPin && directoryKey != {} && directoryKey != accountKey:
		user.status = .Invalid
	case KeyPin_sealingBundle(&fresh) == nil:
		E2EEUser_markWithoutBundle(user, .NoBundle)
	case hasPin:
		user.status = .Changed
		E2EEUser_setOffered(user, fresh)
		return
	case:
		KeyStore_setPin(&e2ee.store, fresh)
		E2EEUser_clearOffered(user)
		user.status = .Matches
		State_e2eeShareLists(state, accountKey)
		State_e2eeSaveStore(state, e2ee)
		return
	}
	KeyPin_deinit(&fresh)
}

@(private = "file")
userKeyBundleKeyID :: proc(bundle: ^common.UserKeyBundle) -> common.EncryptionKeyID {
	if bundle.kemAlgorithm == .None {
		return {}
	}
	return common.encryptionKeyID(
		bundle.encryptionPublicKey,
		common.kemPublicKeyDigest(bundle.kemPublicKey),
	)
}

// State_e2eeApplyKeys for a pin whose account key is the answer's.
State_e2eeApplyToPin :: proc(
	state: ^State,
	serverID, userID: int,
	bundles: []common.UserKeyBundle,
	lists: [][]u8,
	complete: bool,
) {
	e2ee := State_e2eeServer(state, serverID)
	pin, _ := KeyStore_pin(&e2ee.store, userID)
	answer := KeyPin_takeKeys(pin, e2ee.store.serverPublicKey, bundles, lists, complete)
	if answer.changed {
		State_e2eeSaveStore(state, e2ee)
	} else if answer.heard && e2ee.store.writable {
		e2ee.saveDue = true
	}
	if answer.learned {
		State_e2eeShareLists(state, pin.known.accountKey)
	}
	user := ServerE2EEState_user(e2ee, userID)
	if complete {
		clear(&user.serverLacks)
		for known in pin.known.lists {
			if known.isNewest && !listsHaveHash(lists, known.hash) {
				append(&user.serverLacks, known.hash)
			}
		}
	}
	user.listsWanted = len(pin.awaited) > 0
	switch {
	case answer.refused || (complete && answer.unknownDevice):
		user.status = .Invalid
	case len(bundles) == 0:
	case !complete && (answer.unknownDevice || len(pin.known.devices) > 0):
		// One bundle does not say what the account's other devices have. If it verifies, a
		// warning about an earlier one is over, and what is queued waits for the answer.
		if !answer.unknownDevice {
			user.status = .Unknown
			E2EEUser_clearOffered(user)
		}
		State_e2eeAskAgain(state, serverID, userID)
	case KeyPin_sealingBundle(pin) == nil && len(pin.awaited) == 0:
		// Nothing that may be used, for instance only keys from before a removal.
		user.status = .NoBundle
		E2EEUser_clearOffered(user)
	case:
		user.status = .Matches
		E2EEUser_clearOffered(user)
	}
	State_e2eeSendWantedKeys(state, serverID)
}

@(private = "file")
listsHaveHash :: proc(lists: [][]u8, hash: common.DeviceListHash) -> bool {
	for list in lists {
		if common.hashDeviceList(list) == hash {
			return true
		}
	}
	return false
}

// What was confirmed about a pinned account no longer counts: its keys are asked for again, and
// until then nothing is sealed to it. A warning stays.
State_e2eeAskAgain :: proc(state: ^State, serverID, userID: int) {
	user := ServerE2EEState_user(State_e2eeServer(state, serverID), userID)
	if user.status != .Changed && user.status != .Invalid {
		user.status = .Unknown
	}
	user.wanted = true
	State_e2eeSendWantedKeys(state, serverID, forceBundle = true)
}

// A pin of accountKey learned lists: tells every other one, on all servers, what it does not know.
// The pins that learned something are saved, and their servers are asked for the keys again: the
// answers say which of the lists they lack. Messages that were read before are marked if one of the
// lists says that their device was removed (early_messages.odin).
State_e2eeShareLists :: proc(state: ^State, accountKey: common.IdentityPublicKeyBytes) {
	for &to in state.e2ee {
		pin := KeyStore_pinOfAccount(&to.store, accountKey)
		if pin == nil {
			continue
		}
		learned := false
		State_e2eeHeardUntil(state, to.serverID) // What KeyPin_learnFrom goes by
		for &from in state.e2ee {
			if from.serverID == to.serverID {
				continue
			}
			if other := KeyStore_pinOfAccount(&from.store, accountKey); other != nil {
				learned |= KeyPin_learnFrom(pin, other^)
			}
		}
		if learned {
			State_e2eeSaveStore(state, &to)
			State_e2eeAskAgain(state, to.serverID, pin.userID)
			if pin == State_ownPin(state, to.serverID) {
				State_e2eeOwnListsChanged(state, to.serverID)
			}
		}
	}
	State_earlyMessagesHearLists(state, accountKey)
}

KeyStore_pinOfAccount :: proc(
	store: ^KeyStore,
	accountKey: common.IdentityPublicKeyBytes,
) -> ^KeyPin {
	for &pin in store.pins {
		if pin.known.accountKey == accountKey {
			return &pin
		}
	}
	return nil
}

// Loads the key stores of all configured servers, so that what one of them knows of a contact's
// lists counts for all, and tells the pins what the others know. Loading them again does nothing.
State_e2eeLoadStores :: proc(state: ^State) {
	loaded := false
	for server in state.config.servers {
		index := State_e2eeServerIndex(state^, server.id)
		wasLoaded := index >= 0 && state.e2ee[index].store.loaded
		_, ok := State_e2eeEnsureStore(state, server.id, quiet = true)
		loaded ||= ok && !wasLoaded
	}
	if !loaded {
		return
	}
	accountKeys := make(map[common.IdentityPublicKeyBytes]struct{}, context.temp_allocator)
	for e2ee in state.e2ee {
		for pin in e2ee.store.pins {
			if len(pin.known.lists) > 0 {
				accountKeys[pin.known.accountKey] = {}
			}
		}
	}
	for accountKey in accountKeys {
		State_e2eeShareLists(state, accountKey)
	}
}

// ServerUserDevicesChanged: the server stored a list of the account. A pinned account's keys are
// asked for again, and this account's own; anybody else's when they are needed.
State_e2eeUserDevicesChanged :: proc(state: ^State, serverID, userID: int) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 || userID <= 0 {
		return
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if ok &&
	   (KeyStore_pinIndex(e2ee.store, userID) >= 0 ||
			   userID == State_selfUserID(state, serverID)) {
		State_e2eeAskAgain(state, serverID, userID)
	}
}

// ServerDeviceLists: the lists that were asked for, or what became of an upload with the lists that
// the server has besides.
State_e2eeReceiveDeviceLists :: proc(
	state: ^State,
	serverID, userID: int,
	result: common.DeviceListsResult,
	lists: [][]u8,
) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return
	}
	if result == .Fetched || result == .Unknown {
		// One request at a time is on its way. The lists that the server does not have are asked
		// for again in the next session, or when something new is heard of the account.
		for &user in e2ee.users {
			if user.listsFetching {
				user.listsFetching = false
				user.listsWanted = false
			}
		}
	}
	if result != .Fetched {
		e2ee.listUploadUserID = 0
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, userID)
	if hasPin && len(lists) > 0 {
		answer := KeyPin_takeKeys(pin, e2ee.store.serverPublicKey, nil, lists, false)
		if answer.changed {
			State_e2eeSaveStore(state, e2ee)
		}
		if answer.learned {
			State_e2eeShareLists(state, pin.known.accountKey)
			State_e2eeAskAgain(state, serverID, userID)
		}
	}
	if userID > 0 && userID == State_selfUserID(state, serverID) {
		State_e2eeOwnListsChanged(state, serverID)
	}
	State_e2eeKeysAnswered(state, e2ee)
}

// Whether the server has the lists that this profile knows of an account: it answered with all of
// the account's keys, and what that showed to be missing has been uploaded.
State_e2eeListsUploaded :: proc(state: ^State, serverID, userID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return false
	}
	e2ee := &state.e2ee[index]
	user := ServerE2EEState_user(e2ee, userID)
	return(
		!user.wanted &&
		!user.fetching &&
		len(user.serverLacks) == 0 &&
		e2ee.listUploadUserID != userID \
	)
}

// Whether the server has the newest lists of this account, as far as it said in this session: at
// the sign-in it names those that it has, and it answers when it has stored others.
State_serverHasOwnLists :: proc(state: ^State, serverID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	selfUserID := State_selfUserID(state, serverID)
	if index < 0 || selfUserID <= 0 || state.e2ee[index].ownListsDiffer {
		return false
	}
	return State_e2eeListsUploaded(state, serverID, selfUserID)
}

// Asks for the awaited lists of one account, and gives the server lists that it lacks, one request
// of each kind at a time. ok is false when the transport did not take one.
State_e2eeSendDeviceLists :: proc(
	state: ^State,
	e2ee: ^ServerE2EEState,
	transport: ^ClientServerTransport,
) -> (
	ok: bool,
) {
	nowMS := State_e2eeNowMS(state)
	fetching := false
	for user in e2ee.users {
		fetching ||= user.listsFetching
	}
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	for &user in e2ee.users {
		pin, hasPin := KeyStore_pin(&e2ee.store, user.userID)
		if !hasPin {
			user.listsWanted = false
			clear(&user.serverLacks)
			continue
		}
		if user.listsWanted && !fetching {
			names := KeyPin_awaitedNames(pin^)
			if len(names) == 0 {
				user.listsWanted = false
			} else if e2eeFetchListsBridge(transport, user.userID, names[:]) {
				user.listsFetching = true
				fetching = true
				e2ee.keysWaitingSinceMS = nowMS
			} else {
				return false
			}
		}
		if len(user.serverLacks) > 0 &&
		   e2ee.listUploadUserID == 0 &&
		   nowMS >= e2ee.listUploadDueMS {
			count := min(len(user.serverLacks), common.DEVICE_LISTS_PER_PACKET_MAX)
			lists := make([dynamic][]u8, 0, count, context.temp_allocator)
			for list in pin.known.lists {
				if slice.contains(user.serverLacks[:count], list.hash) {
					append(&lists, list.data)
				}
			}
			if len(lists) > 0 {
				if !e2eeStoreListsBridge(transport, lists[:], nil) {
					return false
				}
				e2ee.listUploadUserID = user.userID
				e2ee.listUploadDueMS = nowMS + E2EE_LIST_UPLOAD_INTERVAL_MS
			}
			remove_range(&user.serverLacks, 0, count)
		}
	}
	return true
}

// After a sign-in: stores its number and the display name that it went out with, and then confirms
// the number (common.SignInDevice). If the server says that a later number was confirmed than the
// one stored here, a copy of this profile has signed in since, and the user is asked
// (State_copySignedIn). One without a key of its own does not get here (State_copyConnected).
State_e2eeSignedIn :: proc(
	state: ^State,
	serverID: int,
	device: common.SignInDevice,
	signedInName: string,
) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	e2ee := &state.e2ee[index]
	// One that an earlier session left behind is not this session's.
	e2ee.signInToConfirm = 0
	e2ee.renameAsked = false
	store := &e2ee.store
	if !store.loaded || !store.writable {
		// Nothing can be kept, so nothing is confirmed either.
		return
	}
	changed := false
	for &other in state.e2ee {
		if other.store.loaded &&
		   other.store.serverPublicKey == store.serverPublicKey &&
		   len(signedInName) > 0 &&
		   signedInName != other.store.signedInName {
			delete(other.store.signedInName)
			other.store.signedInName = strings.clone(signedInName)
			changed = true
		}
	}
	if device.number > 0 {
		stored := State_storedSignInNumber(state, store.serverPublicKey)
		number, isCopy := common.signInNumberToConfirm(device, stored)
		if isCopy && !State_copySignedIn(state, serverID, device, stored) {
			// The user said that there is no other one.
			number, isCopy = max(device.number, device.confirmed), false
		}
		if !isCopy {
			State_e2eeKeepSignInNumber(state, e2ee, number)
			changed = true
		}
	}
	if changed {
		State_e2eeSaveStore(state, e2ee)
	}
}

// The last sign-in number that this profile stored for the server. The same server can be in the
// list twice, under two addresses: then both entries are this one device, and use one file.
// Whichever of them writes it next must not put an older number back, so every store of this
// server gets the number and the name.
State_storedSignInNumber :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
) -> (
	stored: u64,
) {
	for e2ee in state.e2ee {
		if e2ee.store.loaded && e2ee.store.serverPublicKey == serverKey {
			stored = max(stored, e2ee.store.signInNumber)
		}
	}
	return
}

// Puts number into the stores of e2ee's server. It is confirmed once one of them is on the disk;
// the caller saves e2ee's.
State_e2eeKeepSignInNumber :: proc(state: ^State, e2ee: ^ServerE2EEState, number: u64) {
	for &other in state.e2ee {
		if other.store.loaded && other.store.serverPublicKey == e2ee.store.serverPublicKey {
			other.store.signInNumber = number
		}
	}
	e2ee.signInToConfirm = number
}

// The newest sign-in number that waits for this server's key store to be on the disk, 0 for none.
// It may be that of the same server's other entry, whose write this one's can replace.
State_e2eeSignInToConfirm :: proc(
	state: State,
	serverKey: common.IdentityPublicKeyBytes,
) -> (
	number: u64,
) {
	for e2ee in state.e2ee {
		if e2ee.store.serverPublicKey == serverKey {
			number = max(number, e2ee.signInToConfirm)
		}
	}
	return
}

// The server's key store is on the disk with this sign-in number. The session that waited for that
// confirms it. Before, a crash would leave a lower number here than the server has, and the next
// start would take this profile for a copy of itself.
State_e2eeSignInStored :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
	number: u64,
) {
	for &e2ee in state.e2ee {
		waiting := e2ee.signInToConfirm
		if waiting == 0 || waiting > number || e2ee.store.serverPublicKey != serverKey {
			continue
		}
		e2ee.signInToConfirm = 0
		transportIndex := State_selectedTransportIndexForServerID(state^, e2ee.serverID)
		if transportIndex < 0 {
			continue
		}
		ClientNetworkWorker_lock(state.networkWorker)
		e2eeConfirmSignInBridge(&state.serverTransports[transportIndex], waiting)
		ClientNetworkWorker_unlock(state.networkWorker)
	}
}

// Whether the next sign-in asks the server to give the account the display name that is set here:
// only when the user has changed it on this device since the last sign-in there. Two computers with
// different names no longer rename the account back and forth. A server where this profile has not
// signed in with a name yet keeps the account's; a new account gets the name in any case. The user
// can also ask for it (State_useDisplayNameOnServer). False for a server whose key is not pinned:
// the handshake decides then (ClientServerTransport_pinServerIdentity).
State_e2eeWantsRename :: proc(state: ^State, server: Server) -> bool {
	e2ee, ok := State_e2eeEnsureStore(state, server.id, quiet = true)
	if e2ee != nil && e2ee.renameAsked {
		return true
	}
	return ok && KeyStore_wantsRename(e2ee.store, Server_displayName(server, state.config))
}

// The name that the server has for this account and the one that is set here, when they differ and
// the account can take it: after somebody renamed the account without locking the name, or on a
// server where this profile has not asked for a name yet, such as one from before protocol 50 or
// with a restored key. Saving the same name again changes nothing, so the user needs another way
// to ask. Borrowed.
State_displayNameOnServer :: proc(
	state: ^State,
	server: Server,
) -> (
	onServer, here: string,
	differs: bool,
) {
	index := State_serverConnectionIndex(state^, server.id)
	if index < 0 || !State_isServerConnected(state, server.id) {
		return
	}
	connection := state.serverConnections[index]
	// The server cleans the name of a sign-in (#304).
	here = common.nameCleaned(Server_displayName(server, state.config))
	onServer = connection.nickname
	differs =
		!connection.nicknameLocked &&
		len(onServer) > 0 &&
		onServer != here &&
		common.nicknameIsValid(here)
	return
}

// Signs in to the server again and asks it to give the account the display name that is set here.
State_useDisplayNameOnServer :: proc(state: ^State, serverID: int) -> bool {
	server, found := State_serverConfig(state, serverID)
	if !found {
		return false
	}
	if _, _, differs := State_displayNameOnServer(state, server^); !differs {
		return false
	}
	State_reconfigureNetwork(state, renameServerID = serverID)
	return true
}

// The server refused a sign-in because of its name. If the user only wanted that name for the
// account that is there, the next try asks for none, so that they get in again. A name that was
// changed here is still asked for: it is the one that has to change.
State_displayNameRefused :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	server, found := State_serverConfig(state, serverID)
	if index < 0 || transportIndex < 0 || !found || !state.e2ee[index].renameAsked {
		return
	}
	state.e2ee[index].renameAsked = false
	wants := State_e2eeWantsRename(state, server^)
	ClientNetworkWorker_lock(state.networkWorker)
	state.serverTransports[transportIndex].renameAccount = wants
	ClientNetworkWorker_unlock(state.networkWorker)
}

KeyStore_wantsRename :: proc(store: KeyStore, displayName: string) -> bool {
	return len(store.signedInName) > 0 && store.signedInName != displayName
}
