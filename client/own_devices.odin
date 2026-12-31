package client

import "../common"
import "core:fmt"
import "core:slice"

// This account's own devices (#86, docs/plan/2026-12-24-multi-device.md, sections 5.4 and 7.2):
// its device lists, its other devices' keys, and whom a direct message is sealed for.
//
// - config.json has the account's lists (config_devices.odin), and device_changes.odin has what
//   changes them. On every server the account also has a pin in the key store like any contact
//   (State_ownPin): the same merged lists, the same rules for bundles, the same digest at sign-in.
//   Its account key is this profile's own and never the server's word.
// - This device's own keys are always config.json's, whatever the server has for it.
// - What this device publishes and signs names the newest of these lists, so they have to be on
//   the server: a list that it lacks is uploaded (State_e2eeSendDeviceLists).
// - An account without a list has one device, the account key, and nothing here applies to it.

// This account's own pin on serverID, or nil while no device list of the account is known. Valid
// until the store's pins change.
State_ownPin :: proc(state: ^State, serverID: int) -> ^KeyPin {
	index := State_e2eeServerIndex(state^, serverID)
	selfUserID := State_selfUserID(state, serverID)
	ownKey, ok := common.identityPublicKeyFromHex(state.config.public_key)
	if index < 0 || selfUserID <= 0 || !ok {
		return nil
	}
	pin, hasPin := KeyStore_pin(&state.e2ee[index].store, selfUserID)
	if !hasPin || pin.known.accountKey != ownKey || len(pin.known.devices) == 0 {
		return nil
	}
	return pin
}

// Whether the account has another device than this one that counts, as far as this one knows.
State_ownHasOtherDevices :: proc(state: ^State, serverID: int) -> bool {
	pin := State_ownPin(state, serverID)
	deviceKey, ok := Config_deviceKey(state.config)
	if pin == nil || !ok {
		return false
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.activeDevices(pin.known.accountKey, pin.known.devices[:], &buffer) {
		if device.deviceKey != deviceKey {
			return true
		}
	}
	return false
}

// Learns lists of this account, from an answer, another server's store or a file. Those that the
// account key did not sign are left out. Whether something was new; the caller saves the store.
State_ownListsLearn :: proc(state: ^State, serverID: int, lists: [][]u8) -> (learned: bool) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	ownKey, keyOK := common.identityPublicKeyFromHex(state.config.public_key)
	if !ok || !keyOK || selfUserID <= 0 || len(lists) == 0 {
		return false
	}
	if pin := State_ownPin(state, serverID); pin != nil {
		return KeyPin_takeKeys(pin, e2ee.store.serverPublicKey, nil, lists, false).learned
	}
	fresh := KeyPin_init(selfUserID, ownKey, e2eeNowUnix())
	if !KeyPin_takeKeys(&fresh, e2ee.store.serverPublicKey, nil, lists, false).learned {
		KeyPin_deinit(&fresh)
		return false
	}
	KeyStore_setPin(&e2ee.store, fresh)
	return true
}

// Called on Connected, with what the server says of this device: the pin takes over the lists that
// this profile has, and those that it knows from its other servers. A server that only lacks some
// gets them at once, with this device's bundle: that is how the first list gets everywhere. If it
// has one that is not known here, the account's keys are asked for. The answer brings what is
// missing here, and says which ones the server lacks.
State_e2eeOwnConnected :: proc(state: ^State, serverID: int, device: common.SignInDevice) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	ownKey, keyOK := common.identityPublicKeyFromHex(state.config.public_key)
	if !ok || !keyOK || selfUserID <= 0 {
		return
	}
	own := Config_deviceListBytes(state.config)
	learned := State_ownListsLearn(state, serverID, own[:])
	for &from in state.e2ee {
		if from.serverID == serverID {
			continue
		}
		other := KeyStore_pinOfAccount(&from.store, ownKey)
		if other == nil {
			continue
		}
		lists := make([dynamic][]u8, 0, len(other.known.lists), context.temp_allocator)
		for list in other.known.lists {
			if list.isNewest {
				append(&lists, list.data)
			}
		}
		learned |= State_ownListsLearn(state, serverID, lists[:])
	}
	if learned {
		State_e2eeSaveStore(state, e2ee)
	}
	names, _ := State_ownListNames(state, serverID)
	if slice.equal(names.names[:names.count], device.listNames[:]) {
		return
	}
	pin := State_ownPin(state, serverID)
	knowsAll := pin != nil
	for name in device.listNames {
		knowsAll &&= common.KnownDeviceLists_has(&pin.known, name)
	}
	if !knowsAll || !State_storeOwnLists(state, serverID) {
		e2ee.ownListsDiffer = true
		ServerE2EEState_user(e2ee, selfUserID).wanted = true
	}
}

// State_e2eeApplyKeys for this account. It gets a pin with the first valid list, and never one from
// a server that names another account key.
State_e2eeApplyOwnKeys :: proc(
	state: ^State,
	serverID: int,
	bundles: []common.UserKeyBundle,
	lists: [][]u8,
	complete: bool,
) {
	e2ee := State_e2eeServer(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	ownKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	accountKey, hasAccount := e2eeAnswerAccount(bundles, lists)
	if !hasAccount || accountKey != ownKey {
		fmt.printfln("[Warning] Server %d sent keys of another account as this one's", serverID)
		ServerE2EEState_user(e2ee, selfUserID).status = .Invalid
		return
	}
	State_ownListsLearn(state, serverID, lists)
	if State_ownPin(state, serverID) == nil {
		// Without a list there is only this device, whose keys are here.
		ServerE2EEState_user(e2ee, selfUserID).status = .Matches
		State_e2eeOwnListsChanged(state, serverID)
		return
	}
	State_e2eeSaveStore(state, e2ee)
	State_e2eeApplyToPin(state, serverID, selfUserID, bundles, lists, complete)
	State_e2eeShareLists(state, ownKey)
	State_e2eeOwnListsChanged(state, serverID)
}

// ServerUserKeyChanged for this account: one of its devices stored a bundle. This one's own comes
// back too and says nothing new. Another one's shows that the server works, so it is fetched soon,
// also when earlier questions got no answer: what is urgent for that device waits for its key.
State_e2eeOwnKeyChanged :: proc(state: ^State, serverID: int, bundle: common.UserKeyBundle) {
	deviceKey, ok := Config_deviceKey(state.config)
	if !ok {
		return
	}
	isOwnDevice :=
		bundle.bundleVersion != common.KEY_BUNDLE_VERSION_DEVICE ||
		bundle.deviceTag == common.deviceTag(deviceKey)
	if !isOwnDevice {
		State_e2eeRetrySooner(state, serverID)
		State_e2eeAskAgain(state, serverID, State_selfUserID(state, serverID))
	}
}

// After this account's lists may have changed: they go into the profile, which gets a new
// encryption key with a removal, and this device signs its bundle again when the one it published
// names other lists. After a removal its old signature counts for nothing (design 10.5). The
// server refuses a bundle that names a list it does not have, so this waits until it has them all:
// its answer had them, or it answered to the upload of those that it lacked.
State_e2eeOwnListsChanged :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	selfUserID := State_selfUserID(state, serverID)
	if index < 0 || selfUserID <= 0 {
		return
	}
	State_keepPinnedOwnLists(state, serverID)
	State_ownMessagesListsChanged(state, serverID)
	e2ee := &state.e2ee[index]
	names, ok := State_ownListNames(state, serverID)
	if ok && names != e2ee.publishedLists {
		e2ee.published = false
	}
	user := ServerE2EEState_user(e2ee, selfUserID)
	e2ee.ownListsDiffer =
		user.wanted ||
		user.fetching ||
		user.status == .Unknown ||
		len(user.serverLacks) > 0 ||
		e2ee.listUploadUserID == selfUserID
	State_e2eePublish(state, serverID)
}

// What the user reads when a message, an edit or a delete was refused for the lists it names.
MESSAGE_DEVICE_LIST_UNKNOWN_TEXT ::
	"This server and this computer did not know the same devices of your account. " +
	"Try again in a moment."

// Whether a refusal says that: of a message, or of an edit or a delete, which it names.
messageDeviceListRefused :: proc(refusal: string) -> bool {
	_, base, named := messageRefusalParse(refusal)
	return (named ? base : refusal) == common.MESSAGE_DEVICE_LIST_UNKNOWN_MESSAGE
}

// The server refused something for the device lists it names: one of them came or went between
// this device's last answer and the message, or the server's database was restored. Asks for the
// account's own keys again. The answer brings what is missing here, and what the server lacks is
// uploaded then. Nothing is sent again by itself: the user has the text.
State_ownListsRefused :: proc(state: ^State, serverID: int) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if selfUserID := State_selfUserID(state, serverID); ok && selfUserID > 0 {
		e2ee.ownListsDiffer = true
		State_e2eeAskAgain(state, serverID, selfUserID)
	}
}

// ── Whom a direct message is sealed for ──────────────────────────

// Whether what this device writes can be sealed for the account's other devices now. False while
// something about them is asked for: a list, their keys, or whether those are still theirs. What
// the server cannot or does not want to say does not hold anything up: a device without a key that
// was checked gets no wrap. False as well while the user is asked about a copy of this profile
// whose keys are newer, and while a restored computer waits for the others.
State_ownDevicesReady :: proc(state: ^State, serverID: int) -> bool {
	return !State_ownDevicesAwaited(state, serverID) &&
		State_ownDevicesKnown(state, serverID) &&
		State_ownDevicesLoaded(state, serverID)
}

// The part of State_ownDevicesReady that asking for this account's keys can change.
@(private = "file")
State_ownKeysReady :: proc(state: ^State, serverID: int) -> bool {
	return State_ownDevicesKnown(state, serverID) && State_ownDevicesLoaded(state, serverID)
}

// Whether this device knows which others the account has.
State_ownDevicesKnown :: proc(state: ^State, serverID: int) -> bool {
	index := State_e2eeServerIndex(state^, serverID)
	selfUserID := State_selfUserID(state, serverID)
	if index < 0 || selfUserID <= 0 {
		return true
	}
	if state.e2ee[index].ownKeyOutdated {
		return false
	}
	e2ee := &state.e2ee[index]
	user := ServerE2EEState_user(e2ee, selfUserID)
	pin := State_ownPin(state, serverID)
	if pin == nil {
		// The server knows lists of this account that are not here yet.
		return !user.wanted
	}
	if len(pin.awaited) > 0 ||
	   len(user.serverLacks) > 0 ||
	   e2ee.listUploadUserID == selfUserID {
		return false
	}
	return user.status != .Unknown
}

// Whether their keys are in memory. When the server does not have them all, they need not be.
@(private = "file")
State_ownDevicesLoaded :: proc(state: ^State, serverID: int) -> bool {
	pin := State_ownPin(state, serverID)
	if pin == nil {
		return true
	}
	e2ee := State_e2eeServer(state, serverID)
	if ServerE2EEState_user(e2ee, pin.userID).status != .Matches {
		return true
	}
	deviceKey, _ := Config_deviceKey(state.config)
	buffer: [common.DEVICES_ACTIVE_MAX]^KeyPinBundle
	for bundle in KeyPin_sealingBundles(pin, &buffer) {
		if bundle.deviceKey != deviceKey && bundle.kemKey == nil {
			return false
		}
	}
	return true
}

// State_e2eePeerKeyInfo for a direct message to userID: it is sealed for this account's other
// devices too, and waits for their keys as it waits for the peer's.
State_directKeyInfo :: proc(state: ^State, serverID, userID: int) -> E2EEPeerKeyInfo {
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	if info.canEncrypt && !State_ownDevicesReady(state, serverID) {
		info.canEncrypt = false
		info.blockReason = .Pending
	}
	return info
}

// Asks for the keys that a direct message to userID waits for.
State_directRequestKeys :: proc(state: ^State, serverID, userID: int) {
	ids: [dynamic; 2]int
	if !State_e2eePeerKeyInfo(state, serverID, userID).canEncrypt {
		append(&ids, userID)
	}
	if !State_ownKeysReady(state, serverID) {
		append(&ids, State_selfUserID(state, serverID))
	}
	State_e2eeRequestUserKeys(state, serverID, ids[:])
}

// Whom a direct message is sealed for, and the keys that it leaves out.
DirectRecipients :: struct {
	// This device first. The ML-KEM keys are the pins' and this profile's.
	recipients: [dynamic; 2 * common.DEVICES_ACTIVE_MAX]common.EnvelopeRecipient,
	leftOut:    [dynamic; common.DIRECT_MESSAGE_LEFT_OUT_KEYS_MAX]common.EncryptionKeyID,
}

// Every device of the peer and of this account whose keys may be used, from the pins alone. The
// server compares that with the keys it has. Those that it had in its last answer and that the
// message is not sealed to are named, and it takes the message without them: the client leaves
// them out because it knows more than the server (a removal, for instance after the server's
// database was restored), or because they failed a check. Of a key it has never heard of it hears
// by a refusal, which only makes it fetch (seal_refused.odin). False without this profile's own
// keys, or when the peer has none that may be used.
State_directRecipients :: proc(
	state: ^State,
	serverID, peerUserID: int,
) -> (
	sealing: DirectRecipients,
	ok: bool,
) {
	index := State_e2eeServerIndex(state^, serverID)
	selfUserID := State_selfUserID(state, serverID)
	if index < 0 || selfUserID <= 0 {
		return {}, false
	}
	keyPair, _ := Config_encryptionKey(state.config) or_return
	publicKey := keyPair.publicKey
	common.EncryptionKeyPair_wipe(&keyPair)
	ownKEMKey := Config_kemEncapsulationKey(state.config) or_return
	deviceKey := Config_deviceKey(state.config) or_return
	append(&sealing.recipients, common.EnvelopeRecipient{selfUserID, publicKey, ownKEMKey})
	sealed: [dynamic; 2 * common.DEVICES_ACTIVE_MAX]common.EncryptionKeyID
	append(&sealed, Config_encryptionKeyID(state.config))

	e2ee := &state.e2ee[index]
	peerPin := KeyStore_pin(&e2ee.store, peerUserID) or_return
	for pin in ([2]^KeyPin{State_ownPin(state, serverID), peerPin}) {
		if pin == nil {
			continue
		}
		buffer: [common.DEVICES_ACTIVE_MAX]^KeyPinBundle
		for bundle in KeyPin_sealingBundles(pin, &buffer) {
			if bundle.kemKey == nil || (pin != peerPin && bundle.deviceKey == deviceKey) {
				continue
			}
			append(
				&sealing.recipients,
				common.EnvelopeRecipient{pin.userID, bundle.encryptionPublicKey, bundle.kemKey},
			)
			append(&sealed, KeyPinBundle_keyID(bundle))
		}
	}
	if sealing.recipients[len(sealing.recipients) - 1].userID != peerUserID {
		return {}, false
	}
	for userID in ([2]int{selfUserID, peerUserID}) {
		for keyID in ServerE2EEState_user(e2ee, userID).servedKeys {
			if keyID != {} &&
			   !slice.contains(sealed[:], keyID) &&
			   len(sealing.leftOut) < cap(sealing.leftOut) {
				append(&sealing.leftOut, keyID)
			}
		}
	}
	return sealing, true
}

// The left-out keys as a payload carries them, in the temporary allocator.
DirectRecipients_leftOutPayload :: proc(
	sealing: ^DirectRecipients,
) -> [dynamic]common.EncryptionKeyID {
	if len(sealing.leftOut) == 0 {
		return nil
	}
	list := make(
		[dynamic]common.EncryptionKeyID,
		0,
		len(sealing.leftOut),
		context.temp_allocator,
	)
	append(&list, ..sealing.leftOut[:])
	return list
}
