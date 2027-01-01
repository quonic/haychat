package client

import "../common"

// When this computer heard of a contact's devices (#442). An account signs the day on which each of
// its devices came, and whoever has its key can sign any. So a pin keeps two things of its own:
//
// - when the server last said all that it knows of the account, and the pin had it
//   (KeyPin.heardAt). The account's digest at a sign-in says so, or an answer with all its keys. As
//   long as that session lasts the server tells of every change (KeyPin.isCurrent).
// - of each device whose date is from before that, when it was heard of (KeyPin.heardLate). Its
//   line in the conversation stands there, and not where its date would put it: the user has read
//   on from there, and there may be no message from that time at all.
//
// A device with a date from after that came while this computer was not looking, and its date is as
// good as any. Those that were there when the pin was made are nothing new either.

// heardAt goes up in steps of this, and is written with each: at most once an hour for a server.
KEY_PIN_HEARD_STEP_SECONDS :: 60 * 60

KeyPinHeardLate :: struct {
	deviceKey: common.DevicePublicKeyBytes,
	heardAt:   i64, // Unix seconds
}

// The server has just said that the pin has all that it knows of the account. Whether heardAt
// changed, which the caller writes when it suits. It goes back too, when the clock was ahead.
KeyPin_heardWhole :: proc(pin: ^KeyPin) -> (changed: bool) {
	now := e2eeNowUnix()
	pin.isCurrent = true
	if pin.heardAt <= now && now - pin.heardAt < KEY_PIN_HEARD_STEP_SECONDS {
		return false
	}
	pin.heardAt = now
	return true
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
			continue // no line, or it has its place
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
