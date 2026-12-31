package client

import "../common"
import "core:slice"

// What the account's other devices said of a contact (#86 package MD6,
// docs/plan/2026-12-24-multi-device.md, sections 11.4 and 12.2).
//
// - Only the account key counts. A pin with another one is never replaced and learns nothing.
// - A device can give this one a pin that it does not have, say that a pin from a key backup is
//   still so, and pass on that the user compared the numbers. Which device said it, whose word it
//   had itself, and when it arrived stay with the pin. So it can all be taken back once one of
//   these devices turns out to have been stolen (part 6C).
// - What was compared on this computer is KeyPin.verified and no other device's to take. What came
//   with a copy of a profile or a key backup was not compared here: it is the word of the device
//   that it came from (KeyStore_marksCameFrom).
// - Nothing that is said later takes anything back. So it does no harm when the server hands
//   messages out twice, late, or in another order. Only the user's word that a computer was lost
//   does (keystore_lost.odin).

// One device's word. Nothing else about the pin came from it.
KeyPinSource :: struct {
	deviceKey:  common.DevicePublicKeyBytes,
	// Unix seconds, when it arrived. vouchedAt: that this is the contact's account key. It is 0 if
	// this computer knew that without another one. verifiedAt: that the user compared the numbers.
	vouchedAt:  i64,
	verifiedAt: i64,
	// The devices that deviceKey had it from: via[:viaCount]. None if it was there first-hand.
	via:        [common.OWN_CONTACT_VIA_MAX]common.DevicePublicKeyBytes,
	viaCount:   int,
}

// Whether the user compared the numbers of the pinned account key, here or on another computer.
KeyPin_isVerified :: proc(pin: KeyPin) -> bool {
	return pin.verified || KeyPin_verifiedBy(pin) != nil
}

// The device whose word it is that the user compared the numbers, or nil: also when they were
// compared here. Of several the one that had it from the fewest others. Points into the pin.
KeyPin_verifiedBy :: proc(pin: KeyPin) -> ^KeyPinSource {
	return pin.verified ? nil : keyPinBestSource(pin.sources[:], ofMark = true)
}

@(private = "file")
keyPinBestSource :: proc(sources: []KeyPinSource, ofMark: bool) -> (best: ^KeyPinSource) {
	for &source in sources {
		if (ofMark ? source.verifiedAt : source.vouchedAt) != 0 &&
		   (best == nil || source.viaCount < best.viaCount) {
			best = &source
		}
	}
	return best
}

// Whether the pin is here on the word of another device, and of no other sign.
KeyPin_isVouched :: proc(pin: KeyPin) -> bool {
	return keyPinBestSource(pin.sources[:], ofMark = false) != nil
}

// What this computer tells the others of the pin, without its lists. The account key always, or a
// computer could keep the news of a contact from the others by naming as many devices as fit.
KeyPin_ownContact :: proc(
	pin: KeyPin,
	serverKey: common.IdentityPublicKeyBytes,
) -> (
	contact: common.OwnContact,
) {
	contact = {
		serverIdentityPublicKey = serverKey,
		userID                  = pin.userID,
		accountKey              = pin.known.accountKey,
	}
	if pin.restoredFrom != 0 {
		contact.flags += {.NotConfirmed}
	}
	if pin.keyChanged {
		contact.flags += {.KeyChanged}
	}
	if pin.verified {
		contact.flags += {.Verified}
		return contact // whoever compared the numbers knows the key too
	}
	// The word of too many devices to name them all is not passed on: nobody could take it back.
	source := keyPinBestSource(pin.sources[:], ofMark = true)
	if source != nil && source.viaCount < common.OWN_CONTACT_VIA_MAX {
		contact.flags += {.Verified}
	} else if source = keyPinBestSource(pin.sources[:], ofMark = false); source == nil {
		return contact
	} else if source.viaCount >= common.OWN_CONTACT_VIA_MAX {
		contact.flags += {.NotConfirmed}
		return contact
	}
	contact.via[0] = source.deviceKey
	copy(contact.via[1:], source.via[:source.viaCount])
	contact.viaCount = 1 + source.viaCount
	return contact
}

// Takes in what the device from, not this one (ownDevice), said at saidAt (Unix milliseconds) of
// the pin's account key. isNew: the pin was made for it. Whether the pin has to be saved.
KeyPin_hear :: proc(
	pin: ^KeyPin,
	contact: common.OwnContact,
	from, ownDevice: common.DevicePublicKeyBytes,
	saidAt: u64,
	now: i64,
	isNew := false,
) -> (
	changed: bool,
) {
	contact := contact
	via := contact.via[:contact.viaCount]
	if contact.accountKey != pin.known.accountKey ||
	   from == ownDevice ||
	   slice.contains(via, ownDevice) {
		return false // or it is this computer's own word that comes back
	}
	vouches := isNew || (.NotConfirmed not_in contact.flags && KeyPin_isVouched(pin^))
	if pin.restoredFrom != 0 &&
	   !isNew &&
	   .NotConfirmed not_in contact.flags &&
	   saidAt / 1_000 > u64(max(pin.restoredFrom, 0)) {
		pin.restoredFrom = 0
		vouches, changed = true, true
	}
	marks := .Verified in contact.flags && !pin.verified
	if !vouches && !marks {
		return changed
	}
	source := KeyPin_source(pin, from)
	if source == nil {
		append(&pin.sources, KeyPinSource{deviceKey = from, viaCount = max(int)})
		source = &pin.sources[len(pin.sources) - 1]
	}
	// The word that says more, and of two that say the same the one from fewer devices.
	hadMark := source.verifiedAt != 0
	if (marks && !hadMark) || (marks == hadMark && contact.viaCount < source.viaCount) {
		source.via = contact.via
		source.viaCount = contact.viaCount
		changed = true
	}
	if vouches && source.vouchedAt == 0 {
		source.vouchedAt = now
		changed = true
	}
	if marks && !hadMark {
		source.verifiedAt = now
		changed = true
	}
	return changed
}

@(private = "file")
KeyPin_source :: proc(pin: ^KeyPin, deviceKey: common.DevicePublicKeyBytes) -> ^KeyPinSource {
	for &source in pin.sources {
		if source.deviceKey == deviceKey {
			return &source
		}
	}
	return nil
}

// What the devices said that another pin of the same account key has and this one lacks.
KeyPin_takeSources :: proc(pin: ^KeyPin, other: KeyPin) {
	for source in other.sources {
		known := KeyPin_source(pin, source.deviceKey)
		if known == nil {
			append(&pin.sources, source)
		} else if known.verifiedAt == 0 && source.verifiedAt != 0 {
			known.verifiedAt = source.verifiedAt
			known.via, known.viaCount = source.via, source.viaCount
		}
	}
}

// The store came from the device from, as a copy or in a key backup of the time at (Unix seconds).
// What the user compared there is that one's word from now on, and counts as before. If the device
// turns out to have been stolen, these marks can be told from those that were made here.
KeyStore_marksCameFrom :: proc(
	store: ^KeyStore,
	from: common.DevicePublicKeyBytes,
	at: i64,
) -> (
	changed: bool,
) {
	for &pin in store.pins {
		if !pin.verified {
			continue
		}
		source := KeyPin_source(&pin, from)
		if source == nil {
			append(&pin.sources, KeyPinSource{deviceKey = from})
			source = &pin.sources[len(pin.sources) - 1]
		}
		if source.verifiedAt == 0 {
			source.verifiedAt = max(at, 1)
		}
		source.via, source.viaCount = {}, 0
		pin.verified = false
		changed = true
	}
	return KeyStore_answersCameFrom(store, from, at, ownNowMS()) || changed
}

// What the device ownDevice itself is said to have compared was compared here. That is left when
// this computer was to get a key of its own and did not (State_becomeDevice).
KeyStore_marksAreOwn :: proc(
	store: ^KeyStore,
	ownDevice: common.DevicePublicKeyBytes,
) -> (
	changed: bool,
) {
	for &pin in store.pins {
		#reverse for source, index in pin.sources {
			if source.deviceKey == ownDevice {
				pin.verified ||= source.verifiedAt != 0
				ordered_remove(&pin.sources, index)
				changed = true
			}
		}
	}
	return KeyStore_answersAreOwn(store, ownDevice) || changed
}

// A computer that went by the account key has another key since the account got its passphrase
// (common.KnownDeviceLists_currentDevice), and what it had said stays its word: the key store names
// it by the new key from then on. So a mark does not look as if it came from two computers, and
// what a stolen one said can be found by the key that is removed. Done whenever a store is read or
// the successor becomes known; the second time changes nothing.
KeyStore_sourcesFollow :: proc(
	store: ^KeyStore,
	known: ^common.KnownDeviceLists,
) -> (
	changed: bool,
) {
	account := common.DevicePublicKeyBytes(known.accountKey)
	current := common.KnownDeviceLists_currentDevice(known, account)
	if current == account {
		return false
	}
	for &pin in store.pins {
		#reverse for &source, index in pin.sources {
			if slice.contains(source.via[:source.viaCount], account) {
				source.viaCount = keyPinFollowVia(known, &source.via, source.viaCount)
				changed = true
			}
			if source.deviceKey != account {
				continue
			}
			changed = true
			other := KeyPin_source(&pin, current)
			if other == nil {
				source.deviceKey = current
				continue
			}
			// What the computer said first is what counts: it was so since then.
			keyPinSourceJoin(other, source)
			ordered_remove(&pin.sources, index)
		}
	}
	return KeyStore_answersFollow(store, account, current) || changed
}

// Two words of one computer about the same pin.
@(private = "file")
keyPinSourceJoin :: proc(source: ^KeyPinSource, other: KeyPinSource) {
	earlier :: proc(a, b: i64) -> i64 {
		return a == 0 || (b != 0 && b < a) ? b : a
	}
	// The word that says more, and of two that say the same the one from fewer devices.
	hasMark, otherHas := source.verifiedAt != 0, other.verifiedAt != 0
	if (otherHas && !hasMark) || (otherHas == hasMark && other.viaCount < source.viaCount) {
		source.via, source.viaCount = other.via, other.viaCount
	}
	source.vouchedAt = earlier(source.vouchedAt, other.vouchedAt)
	source.verifiedAt = earlier(source.verifiedAt, other.verifiedAt)
}

// The devices in via by the keys that they have now, each one once. How many they are.
keyPinFollowVia :: proc(
	known: ^common.KnownDeviceLists,
	via: ^[common.OWN_CONTACT_VIA_MAX]common.DevicePublicKeyBytes,
	viaCount: int,
) -> (
	count: int,
) {
	for index in 0 ..< viaCount {
		deviceKey := common.KnownDeviceLists_currentDevice(known, via[index])
		if !slice.contains(via[:count], deviceKey) {
			via[count] = deviceKey
			count += 1
		}
	}
	for &rest in via[count:viaCount] {
		rest = {}
	}
	return count
}

// ── In the key store ─────────────────────────────────────────────

// Format 11, hex. The times are Unix seconds, left out when they are 0.
KeyStoreFileSource :: struct {
	device_key:  string,
	vouched_at:  Maybe(i64) `json:"vouched_at,omitempty"`,
	verified_at: Maybe(i64) `json:"verified_at,omitempty"`,
	via:         string `json:"via,omitempty"`, // 32 bytes for each device
}

keyPinSourceFromFile :: proc(file: KeyStoreFileSource) -> (source: KeyPinSource, ok: bool) {
	common.decodeHexIntoBuffer(file.device_key, source.deviceKey[:]) or_return
	source.vouchedAt = file.vouched_at.? or_else 0
	source.verifiedAt = file.verified_at.? or_else 0
	source.viaCount = len(file.via) / (2 * size_of(common.DevicePublicKeyBytes))
	if source.viaCount > common.OWN_CONTACT_VIA_MAX ||
	   source.vouchedAt < 0 ||
	   source.verifiedAt < 0 ||
	   (source.vouchedAt == 0 && source.verifiedAt == 0) {
		return {}, false
	}
	via := slice.reinterpret([]u8, source.via[:source.viaCount])
	common.decodeHexIntoBuffer(file.via, via) or_return
	return source, true
}

keyPinSourceToFile :: proc(source: KeyPinSource) -> (file: KeyStoreFileSource) {
	source := source
	file.device_key = common.encodeBytesToHex(source.deviceKey[:])
	if source.vouchedAt != 0 {
		file.vouched_at = source.vouchedAt
	}
	if source.verifiedAt != 0 {
		file.verified_at = source.verifiedAt
	}
	if source.viaCount > 0 {
		via := slice.reinterpret([]u8, source.via[:source.viaCount])
		file.via = common.encodeBytesToHex(via)
	}
	return
}
