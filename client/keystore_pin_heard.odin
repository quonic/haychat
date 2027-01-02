package client

import "../common"

// When this computer heard of a contact's devices (#442). An account signs the day on which each of
// its devices came, and whoever has its key can sign any. So a pin keeps two things of its own:
//
// - until when the server has said all that it knows of the account, and the pin had it
//   (KeyPin.heardAt). The account's digest at a sign-in says so, or an answer with all its keys. As
//   long as that session lasts the server tells of every change (KeyPin.isCurrent), so heardAt
//   follows its last packet: once an hour, and when it ends (State_e2eeHeardUntil).
// - of each device whose date is from before that, when it was heard of (KeyPin.heardLate). Its
//   line in the conversation stands there, and not where its date would put it: the user has read
//   on from there, and there may be no message from that time at all.
//
// A device with a date from after that came while this computer was not looking, and its date is as
// good as any. Those that were there when the pin was made are nothing new either.

// The key store is written for heardAt no sooner than this after the last time, except when a
// session ends.
KEY_PIN_HEARD_STEP_SECONDS :: 60 * 60

KeyPinHeardLate :: struct {
	deviceKey: common.DevicePublicKeyBytes,
	heardAt:   i64, // Unix seconds
}

// The server has just said that the pin has all that it knows of the account. Whether heardAt
// changed, which the caller writes when it suits. It goes back too, when the clock was ahead.
KeyPin_heardWhole :: proc(pin: ^KeyPin) -> (changed: bool) {
	now := e2eeNowUnix()
	wasCurrent := pin.isCurrent
	pin.isCurrent = true
	if pin.heardAt <= now &&
	   (wasCurrent || now - pin.heardAt < KEY_PIN_HEARD_STEP_SECONDS) {
		return false
	}
	pin.heardAt = now
	return true
}

// Moves heardAt of the pins that are current up to the last packet of the server's session. Not to
// now: when a computer wakes up, its sessions end only then, and it heard nothing while it slept.
State_e2eeHeardUntil :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	connectionIndex := State_serverConnectionIndex(state^, serverID)
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if index < 0 || connectionIndex < 0 || transportIndex < 0 {
		return
	}
	ClientNetworkWorker_lock(state.networkWorker)
	transport := &state.serverTransports[transportIndex]
	heardAt, session := transport.heardAt, transport.sessionGeneration
	ClientNetworkWorker_unlock(state.networkWorker)
	if session != state.serverConnections[connectionIndex].sessionGeneration {
		return // The worker is in the next session already
	}
	e2ee := &state.e2ee[index]
	for &pin in e2ee.store.pins {
		if pin.isCurrent && pin.heardAt < heardAt {
			pin.heardAt = heardAt
			e2ee.saveDue ||= e2ee.store.writable
		}
	}
}

// When this computer heard of a device whose date is from before it knew the account without it, or
// 0.
KeyPin_heardLateAt :: proc(pin: KeyPin, deviceKey: common.DevicePublicKeyBytes) -> i64 {
	for late in pin.heardLate {
		if late.deviceKey == deviceKey {
			return late.heardAt
		}
	}
	return 0
}

// After lists were taken in: notes which of the devices that the pin did not have before are dated
// from before known, when it had heard all of the account. What another pin of the account noted of
// them (told) counts here too.
//
// A device that is known can get an earlier date, as the earliest of all lists counts. Its line
// stays where it was: otherwise whoever added it could take the line away with a second list.
KeyPin_noteHeardLate :: proc(
	pin: ^KeyPin,
	before: []common.DeviceEntry,
	known: i64,
	told: []KeyPinHeardLate = nil,
) {
	devices: for device in pin.known.devices {
		if device.deviceKey == common.DevicePublicKeyBytes(pin.known.accountKey) ||
		   device.deviceKey == pin.known.successor ||
		   KeyPin_heardLateAt(pin^, device.deviceKey) != 0 {
			continue // no line of this kind, or it has its place
		}
		late := KeyPinHeardLate {
			deviceKey = device.deviceKey,
		}
		for earlier in before {
			if earlier.deviceKey == device.deviceKey {
				if device.addedAt < earlier.addedAt {
					late.heardAt = contactDeviceTime(earlier.addedAt)
					append(&pin.heardLate, late)
				}
				continue devices
			}
		}
		if contactDeviceTime(device.addedAt) < known {
			// Not before that, should this computer's clock have gone back since.
			late.heardAt = max(e2eeNowUnix(), known)
		}
		for other in told {
			if other.deviceKey == device.deviceKey {
				late.heardAt = other.heardAt
			}
		}
		if late.heardAt != 0 {
			append(&pin.heardLate, late)
		}
	}
}

// After lists were taken in: where the line stands about the device that took the account key's
// place (#453). That is decided once, when this computer hears that the account key is removed;
// knew says whether it had heard so before. The place is the device's date, or now if that is from
// before known, as for every other device. Where another pin of the account that has told it
// (other) heard of it counts here too, as in KeyPin_noteHeardLate. That the date fitted there does
// not: this pin's server may have been heard at that time, and have said nothing.
//
// A pin from before key store format 16 that knew of the device has no such time, and so there is
// no line: the user has read on from wherever it would stand. The dialog that compares keys says
// it.
KeyPin_noteReplaced :: proc(pin: ^KeyPin, knew: bool, known: i64, other: ^KeyPin = nil) {
	device, _, found := common.KnownDeviceLists_deviceAfterAccountKey(&pin.known)
	if knew || !found {
		return
	}
	dated := contactDeviceTime(device.addedAt)
	if other != nil &&
	   other.known.successor == device.deviceKey &&
	   other.replacedAt != dated {
		pin.replacedAt = other.replacedAt // or 0, for one from before format 16
		return
	}
	pin.replacedAt = dated
	if pin.replacedAt < known {
		pin.replacedAt = max(e2eeNowUnix(), known)
	}
}
