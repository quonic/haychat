package client

import "../common"
import "core:slice"

// Whom a room key or a voice key is sealed for (protocol 55, #86 package MD4,
// docs/plan/2026-12-24-multi-device.md, sections 8.2 and 8.3).
//
// - One wrap for every device that counts for a member in the verified member log at the current
//   version, unless this profile knows of its removal, and as far as the pin has a key of it that
//   may be used (KeyPin_usableBundle). A device without one gets no wrap and asks later.
// - A chain is for this account's other devices too, and always for this one: the queue goes out
//   when this device's own copy comes back. A voice key is for the other members only, because an
//   account is in a call with one device.
// - Nothing is made while something about these keys is being asked for.

// One wrap. The ML-KEM key belongs to a pin or to this profile, so use it before the pins change.
RoomKeyRecipient :: struct {
	deviceKey:     common.DevicePublicKeyBytes,
	keyID:         common.EncryptionKeyID,
	using wrapFor: common.EnvelopeRecipient,
}

// The recipients of a key of roomID's current epoch, by account and device, in the temporary
// allocator. leftOut are the accounts that get none; of this account only its other devices can be
// left out. waits: some keys were just asked for, and nothing is to be sealed before they are here
// (State_directKeysChanged). ok is false without a verified log or this profile's own keys.
State_roomKeyRecipients :: proc(
	state: ^State,
	serverID, roomID: int,
	forOwnAccount: bool,
	leftOut: []int = nil,
) -> (
	recipients: [dynamic]RoomKeyRecipient,
	waits: bool,
	ok: bool,
) {
	verified := State_roomLogVerified(state, serverID, roomID)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	if verified == nil || !storeOK || selfUserID <= 0 {
		return nil, false, false
	}
	if State_ownDevicesAwaited(state, serverID) {
		return nil, true, true // for up to a minute (State_ownDevicesAwaitedTick)
	}
	members := make([dynamic]int, 0, len(verified.members), context.temp_allocator)
	for userID in verified.members {
		append(&members, userID)
	}
	slice.sort(members[:])
	recipients = make([dynamic]RoomKeyRecipient, 0, len(members), context.temp_allocator)
	fetch := make([dynamic]int, 0, 4, context.temp_allocator)
	for userID in members {
		isLeftOut := slice.contains(leftOut, userID)
		if userID == selfUserID {
			if !forOwnAccount {
				continue
			}
			append(&recipients, State_ownRoomKeyRecipient(state, selfUserID) or_return)
			if isLeftOut {
				continue
			}
			if !State_ownDevicesReady(state, serverID) {
				append(&fetch, userID)
				continue
			}
			if pin := State_ownPin(state, serverID); pin != nil {
				roomKeyRecipientsOf(verified, pin, &recipients)
			}
			continue
		}
		if isLeftOut {
			continue
		}
		info := State_e2eePeerKeyInfo(state, serverID, userID)
		if !info.canEncrypt {
			// Anyone who is not Pending (no key, no ML-KEM key (PQ1), a changed key, a device list
			// that nobody has) gets no wrap and can ask for the key later.
			if info.blockReason == .Pending {
				append(&fetch, userID)
			}
			continue
		}
		if info.identityPublicKey == verified.members[userID] {
			pin, _ := KeyStore_pin(&e2ee.store, userID)
			roomKeyRecipientsOf(verified, pin, &recipients)
		}
	}
	if len(fetch) > 0 {
		State_e2eeRequestUserKeys(state, serverID, fetch[:])
	}
	return recipients, len(fetch) > 0, true
}

// The recipients of a key of roomID that goes to userID alone, who asked for it or was just added:
// to deviceKey, or with zeros to every device that counts now. The caller has checked who may have
// the key, and that the account's keys are here (State_e2eePeerKeyInfo).
State_roomKeyRecipientsFor :: proc(
	state: ^State,
	serverID, roomID, userID: int,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	recipients: [dynamic]RoomKeyRecipient,
) {
	recipients = make([dynamic]RoomKeyRecipient, 0, 1, context.temp_allocator)
	verified := State_roomLogVerified(state, serverID, roomID)
	index := State_e2eeServerIndex(state^, serverID)
	if verified == nil || index < 0 {
		return recipients
	}
	pin, hasPin := KeyStore_pin(&state.e2ee[index].store, userID)
	if !hasPin {
		return recipients
	}
	if deviceKey != {} {
		RoomKeyRecipients_add(&recipients, pin, deviceKey)
		return recipients
	}
	roomKeyRecipientsOf(verified, pin, &recipients)
	return recipients
}

// Whether deviceKey counts for userID in roomID's verified log now, and this profile does not know
// it as removed.
State_roomDeviceCounts :: proc(
	state: ^State,
	serverID, roomID, userID: int,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	verified := State_roomLogVerified(state, serverID, roomID)
	known, ok := State_senderDevices(state, serverID, roomID, userID).?
	if verified == nil || !ok {
		return false
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.RoomLogDeviceState_recipients(
		verified,
		userID,
		known.devices[:],
		&buffer,
	) {
		if device.deviceKey == deviceKey {
			return true
		}
	}
	return false
}

// Whether this profile knows that the account removed the device.
State_deviceIsRemoved :: proc(
	state: ^State,
	serverID, userID: int,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	known, ok := State_accountDevices(state, serverID, userID).?
	if !ok {
		return false
	}
	for device in known.devices {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0
		}
	}
	return false
}

// Whether the key of another member's chain can never come to this device (#86, section 13.3): in a
// From join room its sender alone gives it out, and only to devices that the member log had at the
// chain's epoch (State_roomChainsMayAnswer). This device came later, and the server had no wrap of
// the chain for any of its keys. The account's own chains may still come from its other devices.
// Nothing is said of a device that the log does not have at all: the server may still write it.
State_roomKeyNeverComes :: proc(
	state: ^State,
	serverID, roomID, senderUserID, epoch: int,
) -> bool {
	log := State_findRoomLog(state, serverID, roomID)
	chains := State_findRoomChains(state, serverID, roomID)
	selfUserID := State_selfUserID(state, serverID)
	if log == nil ||
	   log.status != .Verified ||
	   log.state.historyVisibility == .Full ||
	   epoch > log.state.version ||
	   chains == nil ||
	   !chains.keysFetched ||
	   selfUserID <= 0 ||
	   senderUserID == selfUserID {
		return false
	}
	for pending in chains.pendingEnvelopes {
		if pending.senderId == senderUserID && pending.epoch == epoch {
			return false // It is here, and waits for a device list
		}
	}
	ownDevice := Config_deviceKey(state.config) or_return
	mayWriteAt := common.RoomLogDeviceState_mayWriteAt
	return(
		mayWriteAt(&log.state, selfUserID, ownDevice, log.state.version) &&
		!mayWriteAt(&log.state, selfUserID, ownDevice, epoch) \
	)
}

// This device, with config.json's keys whatever the server has for it.
@(private = "file")
State_ownRoomKeyRecipient :: proc(
	state: ^State,
	selfUserID: int,
) -> (
	recipient: RoomKeyRecipient,
	ok: bool,
) {
	keyPair, _ := Config_encryptionKey(state.config) or_return
	publicKey := keyPair.publicKey
	common.EncryptionKeyPair_wipe(&keyPair)
	recipient = {
		deviceKey = Config_deviceKey(state.config) or_return,
		keyID = Config_encryptionKeyID(state.config),
		wrapFor = {selfUserID, publicKey, Config_kemEncapsulationKey(state.config) or_return},
	}
	return recipient, true
}

// Adds the devices of pin's account that count in the log, except those that are there already.
@(private = "file")
roomKeyRecipientsOf :: proc(
	verified: ^common.RoomLogDeviceState,
	pin: ^KeyPin,
	recipients: ^[dynamic]RoomKeyRecipient,
) {
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in common.RoomLogDeviceState_recipients(
		verified,
		pin.userID,
		pin.known.devices[:],
		&buffer,
	) {
		RoomKeyRecipients_add(recipients, pin, device.deviceKey)
	}
}

// Two devices with one encryption key (a copied profile) share a wrap.
@(private = "file")
RoomKeyRecipients_add :: proc(
	recipients: ^[dynamic]RoomKeyRecipient,
	pin: ^KeyPin,
	deviceKey: common.DevicePublicKeyBytes,
) {
	bundle := KeyPin_usableBundle(pin, deviceKey)
	if bundle == nil || bundle.kemKey == nil {
		return
	}
	keyID := KeyPinBundle_keyID(bundle)
	for recipient in recipients {
		if recipient.userID == pin.userID &&
		   (recipient.deviceKey == deviceKey || recipient.keyID == keyID) {
			return
		}
	}
	append(
		recipients,
		RoomKeyRecipient {
			deviceKey = deviceKey,
			keyID = keyID,
			wrapFor = {pin.userID, bundle.encryptionPublicKey, bundle.kemKey},
		},
	)
}
