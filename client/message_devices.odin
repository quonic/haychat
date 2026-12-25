package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:slice"

// Messages and the devices that sign them (#86 package MD3, protocol 54,
// docs/plan/2026-12-24-multi-device.md, sections 5.4, 5.5 and 7).
//
// - Every message, edit and delete is signed by this device's key, for the account and with the
//   names of the newest device lists that this profile knows of it (State_messageSigningKey).
// - Every reader of one goes through messageSignedBy: what the profile knows of the sender's
//   account, its pin with the merged device lists, says which key the signature must be by and what
//   it is worth. A key that the server names is never used.
// - A signature by a device that nobody here has heard of, or one that names a list that is not
//   here, waits, and the server is asked (State_messageSignerWaits). Only the second kind is known
//   to be the account's, so only that one keeps anything from being sealed to it until the list is
//   here. The first is over once the server has answered.
// - A message by a removed device is shown and its row is marked: only the server's word says that
//   it is from before the removal. What this profile had verified before it heard of the removal
//   stays unmarked, in memory and in the message cache. The cache keeps nothing of unencrypted
//   rooms and of direct conversations that were never encrypted: there only what cannot be from
//   before is marked, and for the rest the message's menu says it quietly (messageDeviceSettle).
// - Sealed direct messages go to every device of both accounts whose keys may be used, this
//   account's others and this device included (State_directRecipients).
//
// Room keys, voice keys and the member log know no devices until MD4: there the account key signs,
// and an account has one encryption key.

// What a message's row, or an edit's, says about the device that signed it.
MessageDeviceState :: enum u8 {
	Current, // Nothing to say
	// The device had been removed when this profile first saw the message: the row is marked.
	Removed,
	// The same in a conversation of which the cache keeps nothing, of a message that the server
	// dates before the removal. This profile may have read it then, so this is a quiet line in the
	// message's menu and no mark.
	RemovedLater,
	// Signed by the account key itself, which signs nothing any more since the account was locked
	// (design 4.2). Everything from before that is, so this is a quiet line too.
	AccountKeyRemoved,
	// Not shown yet: the device or a list it names is not known here.
	Waiting,
}

MessageDeviceView :: struct {
	state:     MessageDeviceState,
	removedAt: u64, // Unix seconds, by the list that removed the device; 0 when that is not known
}

// What the reader of a message does with its signature.
MessageSignedByVerdict :: enum u8 {
	Refused, // By nobody who may sign for the account
	Unknown, // By a device that is not known here: nothing can be checked yet
	Check, // It has to be by key, and then device says what it is worth
}

MessageSignedBy :: struct {
	verdict: MessageSignedByVerdict,
	key:     common.VerifyingKey,
	device:  MessageDeviceView,
}

// Whose signature a message with signer has to have, for an account of which this profile knows
// known (borrowed).
messageSignedBy :: proc(
	known: common.KnownDeviceLists,
	signer: common.MessageSigner,
) -> (
	signedBy: MessageSignedBy,
) {
	known := known
	key, device, result := common.findMessageSigner(&known, signer)
	if result == .Valid {
		// Whether the signature fits is asked by the caller, who knows what was signed.
		result = common.judgeMessageSigner(&known, signer, device, true)
	}
	switch result {
	case .BadFormat, .NoListAllowed, .BadSignature:
		return {verdict = .Refused}
	case .UnknownDevice:
		return {verdict = .Unknown, device = {state = .Waiting}}
	case .WaitingForLists:
		return {.Check, key, {state = .Waiting}}
	case .RemovedDevice:
		return {.Check, key, {.Removed, device.removedAt}}
	case .AccountKeyRemoved:
		return {.Check, key, {.AccountKeyRemoved, device.removedAt}}
	case .Valid:
	}
	return {.Check, key, {}}
}

// Whether a message by a removed device is marked, or only its menu says so. It is marked when it
// cannot be from before the removal: it arrives live, or the server itself dates it afterwards.
// Dated before, two kinds are not marked, because a warning on everything old would teach people to
// ignore warnings: what the account key of a locked account signed, and what is said in
// conversations of which the message cache keeps nothing (isKept false: unencrypted rooms and
// direct conversations that were never encrypted), where nothing here remembers what was read
// before the removal. timestamp is the server's.
messageDeviceSettle :: proc(
	device: ^MessageDeviceView,
	timestamp: string,
	isLive, isKept: bool,
) {
	#partial switch device.state {
	case .Removed, .AccountKeyRemoved:
		sentUS, ok := parseServerTimestampUS(timestamp)
		messageDeviceSettleAt(device, ok ? sentUS : -1, isLive, isKept)
	}
}

// The same with the time in Unix µs, negative when it is not known.
messageDeviceSettleAt :: proc(device: ^MessageDeviceView, sentUS: i64, isLive, isKept: bool) {
	// In seconds: the date is the account's word and can be any number.
	isLate := isLive || sentUS < 0 || u64(sentUS / 1_000_000) >= device.removedAt
	switch {
	case device.state == .AccountKeyRemoved && isLate:
		device.state = .Removed
	case device.state == .Removed && !isLate && !isKept:
		device.state = .RemovedLater
	}
}

// Whether the message's menu says it (messageDeviceText), because its row does not.
messageDeviceIsQuiet :: proc(device: MessageDeviceView) -> bool {
	return device.state == .RemovedLater || device.state == .AccountKeyRemoved
}

// What is said of the device that signed a message or an edit which comes from the message cache.
// It was marked when it was stored, or never is: what this computer had verified before it heard
// of a removal stays unmarked. known is what is known of the sender's account today.
messageDeviceCached :: proc(
	known: Maybe(common.KnownDeviceLists),
	message: MessageCacheMessage,
) -> MessageDeviceView {
	deviceKey := common.DevicePublicKeyBytes(message.identityKey)
	if messageCacheEvidenceIsByDevice(message.evidenceKind) {
		deviceKey = message.deviceKey
	}
	removedAt := u64(0)
	if account, ok := known.?; ok && account.accountKey == message.identityKey {
		for device in account.devices {
			if device.deviceKey == deviceKey {
				removedAt = device.removedAt
			}
		}
	}
	switch {
	case message.isMarked:
		return {.Removed, removedAt}
	case removedAt != 0 && common.IdentityPublicKeyBytes(deviceKey) == message.identityKey:
		return {.AccountKeyRemoved, removedAt}
	}
	return {}
}

// ── Accounts ─────────────────────────────────────────────────────

// What this profile knows of the account that userID is on serverID: the pin's account key and
// device lists, for this account its own, and nil for an account without a pin. Borrowed and only
// to read, until the pins change.
State_accountDevices :: proc(
	state: ^State,
	serverID, userID: int,
) -> Maybe(common.KnownDeviceLists) {
	if userID <= 0 {
		return nil
	}
	index := State_e2eeServerIndex(state^, serverID)
	pin: ^KeyPin
	hasPin := false
	if index >= 0 {
		pin, hasPin = KeyStore_pin(&state.e2ee[index].store, userID)
	}
	if userID != State_selfUserID(state, serverID) {
		return hasPin ? pin.known : nil
	}
	ownKey, ok := common.identityPublicKeyFromHex(state.config.public_key)
	if !ok {
		return nil
	}
	if hasPin && pin.known.accountKey == ownKey {
		return pin.known
	}
	// No list is known, so the account key is its only device.
	return common.KnownDeviceLists{accountKey = ownKey}
}

// The same for the sender of a message in roomID: in an encrypted room the verified member log also
// names the account keys of members without a pin.
State_senderDevices :: proc(
	state: ^State,
	serverID, roomID, userID: int,
) -> Maybe(common.KnownDeviceLists) {
	if known, ok := State_accountDevices(state, serverID, userID).?; ok {
		return known
	}
	if roomID > 0 {
		if verified := State_roomLogVerified(state, serverID, roomID); verified != nil {
			if accountKey, ok := verified.identities[userID]; ok {
				return common.KnownDeviceLists{accountKey = accountKey}
			}
		}
	}
	return nil
}

// ── Signing ──────────────────────────────────────────────────────

MESSAGE_NO_IDENTITY_TEXT :: "This profile has no valid identity key"
MESSAGE_NO_DEVICE_LIST_TEXT :: "This computer is not on your account's device list"

// What this device signs messages on serverID with. The caller wipes it (MessageSigningKey_wipe).
// errorMessage (static) says why there is none.
State_messageSigningKey :: proc(
	state: ^State,
	serverID: int,
) -> (
	key: common.MessageSigningKey,
	errorMessage: string,
) {
	privateKey, deviceKey, accountKey, ok := Config_deviceKeys(state.config)
	if !ok {
		return {}, MESSAGE_NO_IDENTITY_TEXT
	}
	key = {
		privateKey = privateKey,
		accountKey = accountKey,
	}
	crypto.zero_explicit(&privateKey, size_of(privateKey))
	key.lists, ok = State_ownListNames(state, serverID)
	if !ok || (key.lists.count == 0 && common.IdentityPublicKeyBytes(deviceKey) != accountKey) {
		MessageSigningKey_wipe(&key)
		return {}, MESSAGE_NO_DEVICE_LIST_TEXT
	}
	return key, ""
}

MessageSigningKey_wipe :: proc(key: ^common.MessageSigningKey) {
	crypto.zero_explicit(&key.privateKey, size_of(key.privateKey))
	key^ = {}
}

// The names of the newest device lists that this profile knows of its own account, as what it signs
// for serverID names them. False when there are more than a signature can name: they have to be
// joined first, which needs the account key.
State_ownListNames :: proc(
	state: ^State,
	serverID: int,
) -> (
	names: common.DeviceListNames,
	ok: bool,
) {
	pin := State_ownPin(state, serverID)
	if pin == nil {
		return {}, true
	}
	return common.KnownDeviceLists_names(&pin.known)
}

// ── Waiting for a device or a list ───────────────────────────────

// How many signers that the server could not explain are remembered for an account. It cannot have
// more devices, so what else it names is made up.
MESSAGE_UNKNOWN_SIGNERS_MAX :: common.DEVICES_EVER_MAX

// A message, edit or delete by userID was checked and has to wait (MessageDeviceState.Waiting):
// asks the server for what is missing. False when nothing more can come, because the server
// answered and the device is still unknown.
State_messageSignerWaits :: proc(
	state: ^State,
	serverID, userID: int,
	signer: common.MessageSigner,
) -> bool {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || userID <= 0 {
		return false
	}
	tag, lists, isDevice, _ := common.MessageSigner_read(signer)
	if !isDevice {
		return false
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, userID)
	if hasPin {
		device, found := common.findDeviceByTag(pin.known.accountKey, pin.known.devices[:], tag)
		if found {
			// The caller has checked the signature, so the account has a list that is not here.
			// Until it is, nothing is sealed to the account, also after a restart.
			if KeyPin_awaitLists(pin, device.deviceKey, lists.names[:lists.count]) {
				State_e2eeSaveStore(state, e2ee)
			}
			ServerE2EEState_user(e2ee, userID).listsWanted = len(pin.awaited) > 0
			State_e2eeSendWantedKeys(state, serverID)
			return true
		}
	}
	user := ServerE2EEState_user(e2ee, userID)
	if slice.contains(user.unknownSigners[:], tag) {
		return false
	}
	if !slice.contains(user.askedSigners[:], tag) {
		if len(user.askedSigners) + len(user.unknownSigners) >= MESSAGE_UNKNOWN_SIGNERS_MAX {
			return false
		}
		append(&user.askedSigners, tag)
		State_e2eeAskAgain(state, serverID, userID)
	}
	return true
}

// The server's complete answer about the account was taken in: whoever it does not explain is
// nobody.
E2EEUser_signersAnswered :: proc(user: ^E2EEUser) {
	append(&user.unknownSigners, ..user.askedSigners[:])
	clear(&user.askedSigners)
}

// What a contact is told of the removed device that signed a message, and the user of one of their
// own.
messageDeviceText :: proc(
	device: MessageDeviceView,
	isOwn: bool,
	senderName: string,
	allocator := context.temp_allocator,
) -> string {
	who := isOwn ? "you" : common.nameInText(senderName)
	date := messageDeviceDate(device.removedAt)
	#partial switch device.state {
	case .Removed:
		if len(date) == 0 {
			return fmt.aprintf(
				"⚠ From a device that %s removed. It arrived afterwards.",
				who,
				allocator = allocator,
			)
		}
		return fmt.aprintf(
			"⚠ From a device that %s removed on %s. It arrived afterwards.",
			who,
			date,
			allocator = allocator,
		)
	case .RemovedLater:
		// There is a date, or the message could not be from before it. It may be none to print.
		return fmt.aprintf(
			"Signed by a device that %s removed %s%s.",
			who,
			len(date) > 0 ? "on " : "later",
			date,
			allocator = allocator,
		)
	case .AccountKeyRemoved:
		return fmt.aprintf(
			"Signed with the account key that %s used before%s%s.",
			who,
			len(date) > 0 ? " " : "",
			date,
			allocator = allocator,
		)
	}
	return ""
}

// What a message's row says of who signed it: the version it shows, and the message itself. Marked
// when either is.
messageRowDevice :: proc(
	original: MessageDeviceView,
	edit: MessageEditView,
) -> MessageDeviceView {
	shown := edit.shownEditID > 0 ? edit.shownDevice : MessageDeviceView{}
	switch {
	case shown.state == .Removed:
		return shown
	case original.state == .Removed || shown.state == .Current:
		return original
	}
	return shown
}

// The line under a marked message, or "" (messageRowDevice).
messageDeviceNote :: proc(
	device: MessageDeviceView,
	isOwn: bool,
	senderName: string,
	allocator := context.temp_allocator,
) -> string {
	if device.state != .Removed {
		return ""
	}
	return messageDeviceText(device, isOwn, senderName, allocator)
}

// The day of a removal, "2026-12-24" (temporary), or "" when it is not known. The time is the
// account's word and can be any number.
messageDeviceDate :: proc(seconds: u64) -> string {
	LAST :: 253_402_300_799 // The end of the year 9999
	if seconds == 0 || seconds > LAST {
		return ""
	}
	text := formatUnixTimeUTC(i64(seconds), context.temp_allocator)
	return text[:min(len("2026-12-24"), len(text))]
}
