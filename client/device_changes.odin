package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// Changes of this account's devices in the running client (#86 MD5,
// docs/plan/2026-12-24-multi-device.md, sections 5.4, 10 and 12). What they do to the profile is in
// config_devices.odin.
//
// - config.json comes first. Every change is made on a copy of the config, which is saved and only
//   then used (State_changeDevices). A client that ends anywhere in between starts again either
//   without the change, and makes it again, or with all of it.
// - Then the servers get it: the new list and this device's new bundle in one packet
//   (State_storeOwnLists). A server that is not connected, or that did not take it, gets it with
//   the next session, where this profile's lists are compared with the server's
//   (State_e2eeOwnConnected).
// - A list from anywhere goes into the config before anything is signed with it
//   (State_keepOwnLists). If it removes a device, the config gets a new encryption key in the same
//   write, so no bundle names a removal and has a key from before it. While the config cannot be
//   saved nothing is published.
// - A new device key is another device for the servers: every session ends and signs in again
//   (State_becomeDevice). What is typed or queued stays.

E2EEHeldKeysBridge :: proc(
	transport: ^ClientServerTransport,
	names: []common.EncryptionKeyID,
) -> bool

// Sends go through it; tests swap it under e2eeSendBridgeTestMutex.
e2eeHeldKeysBridge: E2EEHeldKeysBridge = ClientServerTransport_sendHeldKeys

DEVICE_CHANGE_NOT_SAVED_TEXT ::
	"HayChat could not save its config file, so nothing was changed. Check that the disk is not " +
	"full, and try again."

// How long after a failed write the config is tried again (State_e2eeTick).
DEVICE_CHANGE_RETRY_MS :: 60_000

// How a change of the devices went.
DeviceChange :: enum u8 {
	Done,
	NotSaved, // config.json or a key store could not be written: nothing changed
	TooManyActive, // There are five, and the user has to say which one is not used any more
	TooManyEver, // The account has had 64
	LastDevice,
	NotPossible, // Not a device of the account, or no key could be made
	Locked, // It needs the account's passphrase (account_passphrase.odin)
}

deviceChangeOf :: proc(err: common.DeviceListError) -> DeviceChange {
	#partial switch err {
	case .None:
		return .Done
	case .TooManyActive:
		return .TooManyActive
	case .TooManyDevices:
		return .TooManyEver
	case .LastDevice, .NoActiveDevice:
		return .LastDevice
	}
	return .NotPossible
}

// For the user (static); "" when it worked.
deviceChangeText :: proc(change: DeviceChange) -> string {
	switch change {
	case .Done:
	case .NotSaved:
		return DEVICE_CHANGE_NOT_SAVED_TEXT
	case .TooManyActive:
		return "Your account is already on five computers. Remove one that you do not use any more."
	case .TooManyEver:
		return(
			"Your account has been on 64 computers, which is as many as it can have. " +
			"This computer cannot be added." \
		)
	case .LastDevice:
		return "This is the only computer of your account, so it cannot be removed."
	case .NotPossible:
		return "That did not work. Start HayChat again and try once more."
	case .Locked:
		return "This needs your account's passphrase."
	}
	return ""
}

deviceNow :: proc() -> u64 {
	return u64(max(e2eeNowUnix(), 1))
}

// Saves next, a changed copy of the config, and then uses its devices and keys. next then has the
// old ones, for Config_deinit. False, and nothing has changed, when it cannot be saved.
State_changeDevices :: proc(state: ^State, next: ^Config) -> bool {
	Config_takeBackAllNames(next)
	lostBefore := slice.clone(State_lostDevices(state), context.temp_allocator)
	if State_keepsProfile(state) && !saveConfig(next^) {
		return false
	}
	Config_swapDevices(&state.config, next)
	State_followAccountFile(state)
	if state.config.account_key_successor != next.account_key_successor {
		// If the client ends before that is written, it is done again when the stores are read.
		for &e2ee in state.e2ee {
			// Also for a store that is to be written already.
			changed := KeyStore_sourcesFollow(&e2ee.store, State_ownDeviceLists(state))
			e2ee.saveDue ||= changed && e2ee.store.writable
		}
	}
	State_ownFactsChanged(state)
	State_roomLostChanged(state)
	{
		ClientNetworkWorker_lock(state.networkWorker)
		defer ClientNetworkWorker_unlock(state.networkWorker)
		for &transport in state.serverTransports {
			ClientServerTransport_setDeviceLists(&transport, state.config)
		}
	}
	if !slice.equal(State_lostDevices(state), lostBefore) {
		State_lostDevicesChanged(state)
	}
	return true
}

// ── The lists ────────────────────────────────────────────────────

// Takes lists of this account into the profile, wherever they came from. False when they could not
// be kept: then nothing may be signed that names them.
State_keepOwnLists :: proc(state: ^State, lists: [][]u8) -> bool {
	if Config_hasDeviceLists(state.config, lists) {
		return true
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	learned, ok := Config_learnDeviceLists(&next, lists, deviceNow())
	if !ok || !learned.changed {
		return ok
	}
	if !State_changeDevices(state, &next) {
		State_setChatStatus(state, DEVICE_CHANGE_NOT_SAVED_TEXT)
		return false
	}
	if learned.newKey {
		fmt.println("[Info] A device was removed from the account: this one has a new key")
		State_ownKeyReplaced(state)
	}
	// Every pin learns them, also the one list that more than a signature can name became. Its
	// server may lack them and is asked. Only then does a server get a bundle: one that names a
	// list which the server does not have is refused.
	own := Config_deviceListBytes(state.config)
	for &e2ee in state.e2ee {
		if pin := State_ownPin(state, e2ee.serverID);
		   pin != nil && State_ownListsLearn(state, e2ee.serverID, own[:]) {
			State_e2eeSaveStore(state, &e2ee)
			State_e2eeAskAgain(state, e2ee.serverID, pin.userID)
		}
	}
	for index in 0 ..< len(state.e2ee) {
		State_e2eeOwnListsChanged(state, state.e2ee[index].serverID)
	}
	return true
}

// State_keepOwnLists for what this account's pin on serverID knows. When the config cannot be
// saved it is tried again after a while (State_e2eeTick).
State_keepPinnedOwnLists :: proc(state: ^State, serverID: int) -> bool {
	pin := State_ownPin(state, serverID)
	if pin == nil {
		return true
	}
	lists := make([dynamic][]u8, 0, len(pin.known.lists), context.temp_allocator)
	for list in pin.known.lists {
		if list.isNewest {
			append(&lists, list.data)
		}
	}
	if !State_keepOwnLists(state, lists[:]) {
		State_e2eeServer(state, serverID).publishRetryMS =
			State_e2eeNowMS(state) + DEVICE_CHANGE_RETRY_MS
		return false
	}
	return true
}

// The config has another encryption key than before: the servers hear which older ones this device
// still has, and get its new bundle after that (State_e2eeOwnListsChanged).
@(private = "file")
State_ownKeyReplaced :: proc(state: ^State) {
	for &e2ee in state.e2ee {
		e2ee.published = false
		e2ee.heldKeysDue = true
		State_sendHeldKeys(state, e2ee.serverID)
	}
}

// Tells the server which older encryption keys this device has, so that it hands out what was
// sealed for those (common/direct_message_wraps.odin). In a session it comes before every request
// for messages. State_e2eeTick tries again.
State_sendHeldKeys :: proc(state: ^State, serverID: int) {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return
	}
	e2ee := State_e2eeServer(state, serverID)
	if !e2ee.heldKeysDue {
		return
	}
	names := Config_heldKeys(state.config)
	if len(names) == 0 {
		e2ee.heldKeysDue = false
		return
	}
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	e2ee.heldKeysDue = !e2eeHeldKeysBridge(&state.serverTransports[transportIndex], names[:])
}

// Gives a connected server the account's newest lists and, in the same packet, this device's
// bundle, which names them. False when that cannot be done now: they then go the longer way, after
// the server was asked what it has.
State_storeOwnLists :: proc(state: ^State, serverID: int) -> bool {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return false
	}
	e2ee := State_e2eeServer(state, serverID)
	nowMS := State_e2eeNowMS(state)
	if !e2ee.store.loaded ||
	   e2ee.ownKeyOutdated ||
	   e2ee.listUploadUserID != 0 ||
	   nowMS < e2ee.listUploadDueMS ||
	   !State_keepPinnedOwnLists(state, serverID) {
		return false
	}
	pin := State_ownPin(state, serverID)
	names, namesOK := State_ownListNames(state, serverID)
	if pin == nil || !namesOK {
		return false
	}
	bundle, bundleOK := Config_deviceKeyBundle(state.config, e2ee.store.serverPublicKey, names)
	if !bundleOK {
		return false
	}
	lists: [dynamic; common.DEVICE_LISTS_PER_PACKET_MAX][]u8
	for list in pin.known.lists {
		if list.isNewest && len(lists) < cap(lists) {
			append(&lists, list.data)
		}
	}
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	if !e2eeStoreListsBridge(&state.serverTransports[transportIndex], lists[:], bundle) {
		return false
	}
	user := ServerE2EEState_user(e2ee, pin.userID)
	clear(&user.serverLacks)
	e2ee.published = true
	e2ee.publishedLists = names
	e2ee.ownListsDiffer = false
	e2ee.listUploadUserID = pin.userID
	e2ee.listUploadDueMS = nowMS + E2EE_LIST_UPLOAD_INTERVAL_MS
	return true
}

// After this computer changed the account's list: every pin learns it, and every server that is
// connected gets it.
State_shareOwnChange :: proc(state: ^State) {
	lists := Config_deviceListBytes(state.config)
	for &e2ee in state.e2ee {
		e2ee.published = false
		e2ee.heldKeysDue = true
		State_sendHeldKeys(state, e2ee.serverID)
		if State_ownListsLearn(state, e2ee.serverID, lists[:]) {
			State_e2eeSaveStore(state, &e2ee)
		}
		selfUserID := State_selfUserID(state, e2ee.serverID)
		if selfUserID > 0 && !State_storeOwnLists(state, e2ee.serverID) {
			State_e2eeAskAgain(state, e2ee.serverID, selfUserID)
			State_e2eeOwnListsChanged(state, e2ee.serverID)
		}
	}
}

// ── Adding and removing ──────────────────────────────────────────

// Notes in all key stores that what was compared so far was compared under this computer's old key,
// before the config has the new one. If the client ends in between, the next start finds marks by
// the key that it still has, and they count as made here again (State_e2eeEnsureStore). False when
// a store could not be written. One that this build only reads stays as it is.
@(private = "file")
State_marksCameFrom :: proc(state: ^State, from: common.DevicePublicKeyBytes) -> bool {
	State_e2eeLoadStores(state)
	State_waitForKeyStores(state)
	for &e2ee in state.e2ee {
		store := &e2ee.store
		if !store.loaded ||
		   !store.writable ||
		   !KeyStore_marksCameFrom(store, from, e2eeNowUnix()) {
			continue
		}
		if ok, reason := State_writeKeyStoreNow(state, store, {.Flush}); !ok {
			fmt.println("[Warning] The marks of this computer's old key are not stored:", reason)
			return false
		}
	}
	return true
}

// This computer keeps its key after all.
@(private = "file")
State_marksAreOwn :: proc(state: ^State) {
	deviceKey, _ := Config_deviceKey(state.config)
	for &e2ee in state.e2ee {
		if KeyStore_marksAreOwn(&e2ee.store, deviceKey) {
			State_e2eeSaveStore(state, &e2ee)
		}
	}
}

// Makes this computer a device of its own (sections 10.2 and 10.4). removed are devices that the
// user does not use any more; they make room for it. byItself: the user did not ask for it, so this
// computer is missing from own_devices, and that is how they are told.
State_becomeDevice :: proc(
	state: ^State,
	removed: []common.DevicePublicKeyBytes = nil,
	byItself := false,
) -> DeviceChange {
	if !Config_canSignLists(state.config) {
		// Which one goes comes before the passphrase.
		return len(removed) == 0 && Config_isFull(state.config) ? .TooManyActive : .Locked
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	if err := Config_becomeDevice(&next, deviceNow(), removed); err != .None {
		fmt.println("[Warning] This computer cannot become a device of its own:", err)
		return deviceChangeOf(err)
	}
	before, hadKey := Config_deviceKey(state.config)
	if hadKey {
		// The first computer may have another key by now than the one that this copy has of it.
		before = Config_currentDevice(state.config, before)
		Config_namesCameFrom(&next, before, ownNowMS())
	}
	if !byItself {
		Config_knowDevice(&next, next.device.publicKey)
	}
	if hadKey && !State_marksCameFrom(state, before) || !State_changeDevices(state, &next) {
		State_marksAreOwn(state)
		return .NotSaved
	}
	fmt.println("[Info] This computer is a device of its own now")
	State_deviceKeyChanged(state)
	return .Done
}

// This computer has another key to sign with: what was asked about the old one is over, and every
// server gets the new one with a new session.
State_deviceKeyChanged :: proc(state: ^State) {
	for &e2ee in state.e2ee {
		e2ee.ownKeyOutdated = false
	}
	state.ownDevices.copyServerID = 0
	state.ownDevices.choosing = false
	State_roomChainsDeviceChanged(state)
	State_reconfigureNetwork(state)
}

// Takes one of the account's other devices off its list (section 12). This one gets a new
// encryption key, as every device that is left does (section 10.5). It is done as well when another
// device has removed it meanwhile: this one got its new key when it learned of that.
State_removeDevice :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> DeviceChange {
	if own, ok := Config_deviceKey(state.config); !ok || own == deviceKey {
		return .NotPossible
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	removal := ""
	if !Config_canSignLists(state.config) {
		// Signed when the user said that the computer is gone.
		removal = Config_signedRemoval(state.config, deviceKey)
	}
	err := common.DeviceListError.None
	if len(removal) > 0 {
		if err = Config_takeRemoval(&next, removal, deviceNow()); err != .None {
			return .Locked
		}
	} else if err = Config_removeDevice(&next, deviceKey, deviceNow());
	   err != .None && err != .AlreadyRemoved {
		if err == .BadSigningKey && !Config_canSignLists(state.config) {
			return .Locked
		}
		return deviceChangeOf(err)
	}
	Config_goneIsDone(&next, deviceKey)
	if !State_changeDevices(state, &next) {
		return .NotSaved
	}
	if err == .None {
		State_shareOwnChange(state)
	}
	return .Done
}

// How long a computer that is not used any more stays on the list while something that this one is
// signed in for has not come yet. The servers hand it out after the removal too.
OWN_DEVICE_GONE_PATIENCE_MS :: 10 * 60 * 1000

// Makes a copy that waited for a place a device of its own once there is one, takes the account key
// away once it is locked, and removes the computers that are gone.
State_ownDevicesTick :: proc(state: ^State) -> (changed: bool) {
	if State_newAccountIsBusy(state) {
		return false // It is leaving this account
	}
	if state.ownDevices.choosing &&
	   !Config_isFull(state.config) &&
	   Config_canSignLists(state.config) {
		// Somebody made room for this copy on another computer. With a passphrase the user is
		// asked (OwnDeviceNoticeKind.PlaceFree).
		state.ownDevices.choosing = false
		State_copyBecomesDevice(state)
		changed = true
	}
	if State_accountKeyWasLeft(state) && !state.ownDevices.choosing {
		// A copy of the profile from before the account had its passphrase, which was away since
		// (section 10.3): the account key that it signs in with is no computer's any more.
		fmt.println("[Info] The account has a passphrase now: this copy gets a key of its own")
		changed |= State_copyBecomesDevice(state) || state.ownDevices.choosing
	}
	changed |= State_accountLockTick(state)
	changed |= State_removeGoneTick(state)
	return
}

// Removes the computers that the user said are gone when they restored a backup (section 10.4),
// once this one has what was sent to them. So their own messages are here, without a mark, before
// anybody calls them a removed computer's. The mark is kept until the computer is off the list: in
// a locked account that can take until the user gives the passphrase (OwnDeviceNoticeKind.Gone).
@(private = "file")
State_removeGoneTick :: proc(state: ^State) -> (changed: bool) {
	nowMS := State_e2eeNowMS(state)
	deviceKey, isGone := State_goneDevice(state, needsPassphrase = false)
	if !isGone || nowMS < state.ownDevices.goneDueMS {
		return false
	}
	isSignedIn, isComplete := false, true
	for server in state.config.servers {
		if !State_isServerConnected(state, server.id) {
			continue
		}
		isSignedIn = true
		serverSync := State_messageSync(state, server.id)
		isComplete &&=
			serverSync == nil || !serverSync.isOn || ServerMessageSync_isComplete(serverSync)
		// Lists that this computer does not have yet may say that the gone one has another key.
		isComplete &&= !State_e2eeServer(state, server.id).ownListsDiffer
	}
	own := &state.ownDevices
	if !isSignedIn {
		own.goneSinceMS = 0
		return false
	}
	if own.goneSinceMS == 0 {
		own.goneSinceMS = nowMS
	}
	if !isComplete && nowMS - own.goneSinceMS < OWN_DEVICE_GONE_PATIENCE_MS {
		return false
	}
	own.goneDueMS = nowMS + DEVICE_CHANGE_RETRY_MS
	change := State_removeDevice(state, deviceKey)
	if change == .Done || change == .NotSaved {
		return true
	}
	known := State_ownDeviceLists(state)
	if _, active := common.deviceStatus(known.accountKey, known.devices[:], deviceKey); active {
		fmt.println("[Warning] A computer that is not used any more cannot be removed yet:", change)
		return false
	}
	// It is on no list that is here, so there is nothing to remove.
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	Config_goneIsDone(&next, deviceKey)
	return State_changeDevices(state, &next)
}

// A computer that the user said is gone and that is still to be dealt with: the key that it has now
// (common.KnownDeviceLists_currentDevice). Either one that cannot be removed before the user gives
// the passphrase, because its removal was not signed while the account key was here, or another.
State_goneDevice :: proc(
	state: ^State,
	needsPassphrase: bool,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	found: bool,
) {
	for device in state.config.own_devices {
		marked: common.DevicePublicKeyBytes
		if !device.gone || !common.decodeHexIntoBuffer(device.device_key, marked[:]) {
			continue
		}
		known := State_ownDeviceLists(state)
		current := common.KnownDeviceLists_currentDevice(known, marked)
		_, active := common.deviceStatus(known.accountKey, known.devices[:], current)
		waits :=
			active &&
			!Config_canSignLists(state.config) &&
			len(Config_signedRemoval(state.config, current)) == 0
		if waits == needsPassphrase {
			return current, true
		}
	}
	return {}, false
}

// Whether the user said that the computer that goes by deviceKey now is gone, and it is going to
// be removed.
State_deviceIsGone :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	for device in state.config.own_devices {
		marked: common.DevicePublicKeyBytes
		if device.gone &&
		   common.decodeHexIntoBuffer(device.device_key, marked[:]) &&
		   common.KnownDeviceLists_currentDevice(State_ownDeviceLists(state), marked) ==
			   deviceKey {
			return true
		}
	}
	return false
}

// Signs the removal of the computers that are gone, with the account key that the user has just
// opened. They go when it is their time (State_removeGoneTick).
State_signGoneRemovals :: proc(state: ^State) -> DeviceChange {
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	if !Config_signRemovals(&next, deviceNow()) {
		return .NotPossible
	}
	if !State_changeDevices(state, &next) {
		return .NotSaved
	}
	state.ownDevices.goneDueMS = 0
	return .Done
}

// Whether this computer goes by the account key while the account's lists say that another device
// has taken its place.
State_accountKeyWasLeft :: proc(state: ^State) -> bool {
	if state.config.device.isSet || !Config_canSignLists(state.config) {
		return false
	}
	known := State_ownDeviceLists(state)
	return common.accountKeyWasReplaced(known.accountKey, known.devices[:])
}

// The user knows of the device.
State_knowDevice :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	return !Config_knowDevice(&next, deviceKey) || State_changeDevices(state, &next)
}

// The user calls the device name from now on. The account's other computers are told the name
// (own_messages.odin).
State_nameDevice :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
	name: string,
) -> bool {
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	return(
		!Config_nameDevice(&next, deviceKey, name, ownNowMS()) ||
		State_changeDevices(state, &next) \
	)
}

// ── Copies of this profile (section 10.2) ────────────────────────

// Whether a session of serverID is this device's. It is not while events of the last sessions are
// still taken in after this computer got a new key.
@(private = "file")
State_sessionIsThisDevice :: proc(state: ^State, serverID: int) -> bool {
	index := State_selectedTransportIndexForServerID(state^, serverID)
	deviceKey, ok := Config_deviceKey(state.config)
	return ok && index >= 0 && state.serverTransports[index].clientDeviceKey == deviceKey
}

@(private = "file")
State_deviceIsAccountKey :: proc(state: ^State) -> bool {
	return !state.config.device.isSet
}

// Called on Connected before anything else is done with the session. If the server's sign-in
// numbers say that a copy of this profile has signed in since, and this one has no key of its own
// yet, it gets one now, without a question. That can only happen once to a profile, whatever
// servers claim. Returns true then: the session is over, and the next one is on its way.
State_copyConnected :: proc(
	state: ^State,
	serverID: int,
	device: common.SignInDevice,
) -> (
	becameDevice: bool,
) {
	if !State_deviceIsAccountKey(state) || !State_sessionIsThisDevice(state, serverID) {
		return false
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || !e2ee.store.writable {
		return false
	}
	stored := State_storedSignInNumber(state, e2ee.store.serverPublicKey)
	if _, isCopy := common.signInNumberToConfirm(device, stored); !isCopy {
		return false
	}
	return State_copyBecomesDevice(state)
}

@(private = "file")
State_copyBecomesDevice :: proc(state: ^State) -> bool {
	change := State_becomeDevice(state, byItself = true)
	#partial switch change {
	case .Done:
		return true
	case .TooManyActive:
		// The user says which one goes, and this one then takes its place.
		state.ownDevices.choosing = true
	case:
		State_setChatStatus(state, deviceChangeText(change))
	}
	return false
}

// How long No, this is the only one ends the question for a server.
COPY_QUESTION_PAUSE_SECONDS :: 30 * 24 * 60 * 60
// And how long when the server says that it has a newer key of this device (State_ownKeyIsOlder).
COPY_QUESTION_KEY_PAUSE_SECONDS :: 24 * 60 * 60
// A new encryption key because another device has this one's: not if this one is newer than that
// (State_ownKeyIsShared).
SHARED_KEY_PAUSE_SECONDS :: 24 * 60 * 60

// The server's sign-in numbers say that a copy of this profile, which has a key of its own, has
// signed in to serverID since. Asks the user what it is, unless they answered lately. Returns
// whether the sign-in counts as a copy's: its number is then neither stored nor confirmed.
State_copySignedIn :: proc(
	state: ^State,
	serverID: int,
	device: common.SignInDevice,
	stored: u64,
) -> bool {
	fmt.printfln(
		"[Warning] A copy of this profile has signed in to server %d since: the server has seen " +
		"sign-in %d, and the last one here was %d",
		serverID,
		device.confirmed,
		stored,
	)
	if !State_sessionIsThisDevice(state, serverID) {
		return true
	}
	if server, ok := State_serverConfig(state, serverID);
	   ok && server.copy_question_after > e2eeNowUnix() {
		return false
	}
	state.ownDevices.copyServerID = serverID
	state.ownDevices.copyNumber = max(device.number, device.confirmed)
	return true
}

// ENCRYPTION_KEY_OLDER_MESSAGE: the server has a newer encryption key of this very device, which
// this profile did not make. So there is another copy of it, and this one's keys are out of date.
// It becomes a device of its own, or asks and sends nothing encrypted until there is an answer.
// False when neither can be done, and the caller goes on (State_e2eePublishAsNewer).
//
// No, this is the only one holds for a day here, not for the 30 of State_copySignedIn: the caller
// then signs the keys as of now without a question, so a server that repeats the message holds up
// messages once a day at most. Longer would not be safe. If the answer was wrong, the other copy
// does the same, and each time one of the two cannot open what is sealed for the other's key. That
// must not go on for a month without a word.
State_ownKeyIsOlder :: proc(state: ^State, serverID: int) -> bool {
	if !State_sessionIsThisDevice(state, serverID) {
		return false
	}
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 || state.e2ee[index].publishedAgain {
		return false
	}
	if State_deviceIsAccountKey(state) && State_copyBecomesDevice(state) {
		return true
	}
	if server, ok := State_serverConfig(state, serverID); ok && server.copy_question_after > 0 {
		answeredAt := server.copy_question_after - COPY_QUESTION_PAUSE_SECONDS
		now := e2eeNowUnix()
		if answeredAt <= now && now - answeredAt < COPY_QUESTION_KEY_PAUSE_SECONDS {
			return false
		}
	}
	state.e2ee[index].ownKeyOutdated = true
	state.ownDevices.copyServerID = serverID
	return true
}

// ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE: another active device of the account has this one's
// encryption key, as after a file of the profile was put back by hand. Each needs its own, so this
// one makes a new one and keeps the old for opening. False when that cannot be done, and the user
// reads the refusal.
//
// Only the server says so, and it can say it again of every new key. Each one stays in the config
// for good, and a key backup holds KEY_BACKUP_OLDER_KEYS_MAX of them. So there is no new key while
// this one is less than a day old, or is from the future because the clock was wrong. That is the
// only place where a server's word alone makes one: a list with a removal is signed by the account
// and names one of its 64 devices, and a profile gets a key of its own by itself only once.
State_ownKeyIsShared :: proc(state: ^State, serverID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 || state.e2ee[index].publishedAgain {
		return false
	}
	now, madeAt := deviceNow(), state.config.encryption_key_created_at
	if madeAt > now || now - madeAt < SHARED_KEY_PAUSE_SECONDS {
		return false
	}
	state.e2ee[index].publishedAgain = true
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	if !Config_replaceEncryptionKey(&next) || !State_changeDevices(state, &next) {
		return false
	}
	fmt.println("[Info] Another device of the account has this one's key: it has a new one now")
	State_ownKeyReplaced(state)
	for &e2ee in state.e2ee {
		State_e2eeOwnListsChanged(state, e2ee.serverID)
	}
	return true
}

// Whether what this device seals for others on serverID has to wait for the user's answer.
State_ownKeyOutdated :: proc(state: ^State, serverID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	return index >= 0 && state.e2ee[index].ownKeyOutdated
}

// Is HayChat also running on another computer with a copy of this profile? isCopied: Yes, make this
// one a device of its own. Else: No, this is the only one.
State_answerCopyQuestion :: proc(state: ^State, isCopied: bool) -> DeviceChange {
	serverID := state.ownDevices.copyServerID
	if serverID == 0 {
		return .Done
	}
	if isCopied {
		change := State_becomeDevice(state)
		if change == .TooManyActive {
			state.ownDevices.choosing = true
			state.ownDevices.copyServerID = 0
		}
		return change
	}
	state.ownDevices.copyServerID = 0
	if server, ok := State_serverConfig(state, serverID); ok {
		server.copy_question_after = e2eeNowUnix() + COPY_QUESTION_PAUSE_SECONDS
		State_saveConfig(state)
	}
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return .Done
	}
	e2ee := &state.e2ee[index]
	if number := state.ownDevices.copyNumber; number > 0 {
		State_e2eeKeepSignInNumber(state, e2ee, number)
		State_e2eeSaveStore(state, e2ee)
		state.ownDevices.copyNumber = 0
	}
	if e2ee.ownKeyOutdated {
		e2ee.ownKeyOutdated = false
		State_e2eePublishAsNewer(state, serverID)
	}
	return .Done
}

// ── Refused by a server ──────────────────────────────────────────

// Where this computer stands among the account's devices, by the account's own signed lists.
OwnDeviceStanding :: enum u8 {
	Active, // Also for an account without a list
	Removed,
	NoRoom, // Five others were there first
}

State_ownDeviceStanding :: proc(state: ^State) -> OwnDeviceStanding {
	deviceKey, ok := Config_deviceKey(state.config)
	known := State_ownDeviceLists(state)
	if !ok || len(known.devices) == 0 {
		return .Active
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.activeDevices(known.accountKey, known.devices[:], &buffer) {
		if device.deviceKey == deviceKey {
			return .Active
		}
	}
	for device in known.devices {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0 ? .Removed : .NoRoom
		}
	}
	return .Active
}

// What a server that refuses this device gave as the reason goes into the profile. The user is
// told what the lists show and not what the server says (State_ownDeviceStanding).
State_deviceRefused :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	if len(event.deviceLists) > 0 && State_sessionIsThisDevice(state, event.serverID) {
		State_keepOwnLists(state, event.deviceLists[:])
	}
}

// The account's lists in this profile, checked. Borrowed, until the config's lists change.
State_ownDeviceLists :: proc(state: ^State) -> ^common.KnownDeviceLists {
	own := &state.ownDevices
	if own.isLoaded &&
	   own.successor == state.config.account_key_successor &&
	   slice.equal(own.source[:], state.config.device_lists[:]) {
		return &own.known
	}
	OwnDevices_forgetLists(own)
	for list in state.config.device_lists {
		append(&own.source, strings.clone(list))
	}
	own.successor = strings.clone(state.config.account_key_successor)
	own.known, _ = Config_deviceLists(state.config)
	own.isLoaded = true
	return &own.known
}

// This account's devices as the running client sees them, and what the user is asked about them.
OwnDevices :: struct {
	// The config's lists, checked, and the texts they were made from (State_ownDeviceLists).
	known:        common.KnownDeviceLists,
	source:       [dynamic]string,
	successor:    string,
	isLoaded:     bool,
	// The same for those that were lost (State_lostDevices).
	lost:         [dynamic]common.LostDevice,
	lostSource:   [dynamic]string,
	// Goes up with every change of them, of the lists and of the answers (State_roomLost).
	lostRevision: int,
	// Is HayChat also running on another computer with a copy of this profile? About a sign-in to
	// this server, 0 without a question; and the number that No confirms, if that is why.
	copyServerID: int,
	copyNumber:   u64,
	// The account is on five computers, and this one is to take the place of one of them.
	choosing:     bool,
	// State_ownDevicesTick: since when there is a session, and when to look again.
	goneSinceMS:  i64,
	goneDueMS:    i64,
}

OwnDevices_forgetLists :: proc(own: ^OwnDevices) {
	OwnDevices_forgetLost(own) // which of them count goes by the lists
	common.KnownDeviceLists_deinit(&own.known)
	for text in own.source {
		delete(text)
	}
	delete(own.source)
	own.source = nil
	delete(own.successor)
	own.successor = ""
	own.isLoaded = false
}

OwnDevices_deinit :: proc(own: ^OwnDevices) {
	OwnDevices_forgetLists(own)
	own^ = {}
}
