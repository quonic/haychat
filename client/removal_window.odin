package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// Taking a computer off the account (#86 package MD6, docs/plan/2026-12-24-multi-device.md, section
// 12): what the window asks before it, what it says after one was lost or stolen, and the list of
// those that were removed. Pages of Settings → Devices (devices_window.odin), drawn by
// view_removal.odin.
//
// Whoever has just lost a computer is in a hurry. So one page asks only what changes what happens:
// was it lost, since when, and the passphrase. It says before the click what happens at once and
// what can still be changed, and everything else after it. An account without a passphrase sets one
// after that as well: the thief of this computer has the account's key already, and typing five
// words first would only cost time.

RemovalWhy :: enum u8 {
	Unanswered,
	Lost, // Or stolen, or nobody knows whose it is
	Unused,
}

// What the user says about the computer that goes. The passphrase is typed into
// State.passphrase, like everywhere else.
DeviceRemoval :: struct {
	why:     RemovalWhy,
	// It was off the account when the page came, so there is only one thing to say.
	isLater: bool,
	// That was said already, and only the day is another one.
	isAgain: bool,
	// Since when might somebody else have had it? The user names a day, else they do not know.
	isDay:   bool,
	day:     [dynamic]u8, // "YYYY-MM-DD", as typed
}

DEVICE_REMOVAL_TEXT ::
	"At once it can no longer sign in or read new messages. That cannot be undone: to use it " +
	"again, you add it like a new one. If you find out later that it was lost, you can still say so."
DEVICE_REMOVAL_SELL_TEXT ::
	"It keeps what it already has. Before you sell it or give it away, start HayChat on it once " +
	"more: it then offers to delete everything."
DEVICE_REMOVAL_LOST_TEXT ::
	"At once it can no longer sign in or read new messages. That cannot be undone, and that it was " +
	"lost cannot be taken back. If you find it again, you add it like a new one."
// HayChat asks about what it did in rooms with a day as without one.
DEVICE_LOST_DAY_NOTE ::
	"What it said about your contacts before that day stays. The server can then also help to take " +
	"out people whom it let into rooms since that day. You can change the day later."
DEVICE_LOST_NO_DAY_NOTE ::
	"All that it said about your contacts is then taken back, and the server cannot help with " +
	"people whom it let into rooms. You can name a day later."
DEVICE_LOST_LATER_TEXT ::
	"It is off your account already. At once HayChat takes back what was said on it about your " +
	"contacts, and asks you what it changed in encrypted rooms. That it was lost cannot be taken " +
	"back."
DEVICE_LOST_AGAIN_TEXT ::
	"HayChat then goes by that day. What you have answered already stays, and so does what was " +
	"taken back."
DEVICE_LOST_AGAIN_DONE_TEXT :: "HayChat goes by that day now."
DEVICE_ONLY_ONE_TEXT ::
	"This computer is then the only one with your account, and you have no key backup. Make one " +
	"afterwards under Keys. Without it your account is lost when this computer is."
DEVICE_ONLY_ONE_NOW_TEXT ::
	"This computer is now the only one with your account, and you have no key backup. Make one " +
	"under Keys. Without it your account is lost when this computer is."
DEVICE_REMOVAL_UNANSWERED_TEXT :: "Say first whether it was lost or stolen."
DEVICE_DAY_BAD_TEXT :: "Write the day like this: 2027-01-03."
DEVICE_DAY_FUTURE_TEXT :: "That day has not come yet."

DEVICE_LOCKED_OUT_TEXT ::
	"It can no longer sign in or read new messages. Whoever has it can read what is already on it."
// The same while that is not so, or not for good (State_deviceIsLockedOut).
DEVICE_NOT_LOCKED_OUT_TEXT :: "Whoever has it can read what is already on it."
// A computer that has the account key without a passphrase can always come back.
DEVICE_REMOVAL_WARNING ::
	"Your account's key is on it without a passphrase, so whoever has it can add it again. If it " +
	"is in somebody else's hands, this account is no longer safe: make a new one, and ask an admin " +
	"to ban this one."
// The account has a passphrase, and nobody said here that the computer has the key only locked, nor
// is it sure that it has the open one (Config_removedWithOpenKey). The first key backup of an
// account cannot say it either: it is written with the passphrase that it sets, just before the
// open key goes from there (State_accountLockTick).
DEVICE_REMOVAL_UNSURE_WARNING ::
	"This computer does not know whether your account's key is locked there. It is if HayChat was " +
	"signed in there after you set your passphrase. If not, whoever has it can add it again, and " +
	"this account is no longer safe: make a new one, and ask an admin to ban this one."
DEVICE_REMOVAL_LOCKED_WARNING ::
	"Your account's key is on it too, locked with your passphrase. Whoever has the computer can " +
	"try passphrases for as long as they like. If yours is short or used elsewhere, your account " +
	"is only safe until they find it."
DEVICE_REMOVAL_OLDER_WARNING ::
	"Your account's key is on it too, locked with the passphrase that you had before. Whoever has " +
	"the computer and knows or finds that one can add it again."
// It has a later one, which this computer has not taken (offered_key.odin).
DEVICE_REMOVAL_OTHER_WARNING ::
	"Your account's key is on it too, locked with a passphrase that this computer does not have. " +
	"Whoever knows that one can add it again. If that is somebody else, this account is no longer " +
	"safe: make a new one, and ask an admin to ban this one."

// After a restore. The file can be from an earlier computer than the one that was lost.
DEVICES_OTHERS_TEXT ::
	"These are still on your account. If one of them is gone too, remove it now."
DEVICES_OTHERS_AWAITED_TEXT ::
	"HayChat hears of your other computers when it has signed in to your servers. Then they come " +
	"here."
DEVICES_OTHERS_NONE_TEXT :: "HayChat knows of no other one."
// On the page about a lost computer while there is nobody to write to, and why that may be.
DEVICE_LOST_TELL_LATER_TEXT ::
	"Once HayChat is signed in, you can send your contacts a message from this page. Later you find " +
	"it under Removed computers…, with Tell your contacts…."
DEVICES_CONTACTS_MESSAGE ::
	"One of my computers was lost, and I have removed it from my account. If a message from me " +
	"looks odd to you, ask me another way."

// What a computer that is removed can still do with the account key that it has (static).
State_deviceRemovalWarning :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
) -> string {
	protection := Config_deviceKeyProtection(state.config, deviceKey)
	if protection == .OtherPassphrase {
		return DEVICE_REMOVAL_OTHER_WARNING
	}
	if state.config.lockedKey == {} {
		return DEVICE_REMOVAL_WARNING
	}
	#partial switch protection {
	case .Protected:
		return DEVICE_REMOVAL_LOCKED_WARNING
	case .OlderPassphrase:
		return DEVICE_REMOVAL_OLDER_WARNING
	}
	known := State_ownDeviceLists(state)
	// Without a server nobody has told anything.
	hearsAll := len(state.config.servers) > 0 && State_hasHeardOfDevices(state)
	if Config_removedWithOpenKey(state.config, known, deviceKey, hearsAll) {
		return DEVICE_REMOVAL_WARNING
	}
	return DEVICE_REMOVAL_UNSURE_WARNING
}

// ── The page that asks ───────────────────────────────────────────

// why is what the user has said already on the way here.
State_devicesAskRemove :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
	why := RemovalWhy.Unanswered,
) {
	State_devicesShowPage(state, .Remove)
	State_passphraseBegin(state, .Remove)
	form := &state.devices
	form.device = deviceKey
	DeviceRemoval_begin(&form.removal, why)
	form.removal.isLater = State_ownDeviceIsRemoved(state, deviceKey)
	if lost, isLost := State_lostDevice(state, deviceKey); isLost {
		form.removal.isAgain = form.removal.isLater
		if lost.since != 0 {
			DeviceRemoval_setDay(&form.removal, lost.since)
		}
	}
}

// Nobody has to know the day. Whoever does finds today in the field, which is right for somebody
// who has just been robbed.
DeviceRemoval_begin :: proc(removal: ^DeviceRemoval, why: RemovalWhy) {
	DeviceRemoval_setDay(removal, u64(e2eeNowUnix()))
	removal.why = why
	removal.isLater = false
	removal.isAgain = false
	removal.isDay = false
}

DeviceRemoval_setDay :: proc(removal: ^DeviceRemoval, since: u64) {
	removal.isDay = true
	clear(&removal.day)
	append(&removal.day, localDayText(i64(min(since, u64(max(i64))))))
}

// Whether a computer of this account is off its list.
State_ownDeviceIsRemoved :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	for device in State_ownDeviceLists(state).devices {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0
		}
	}
	return false
}

// Whether the page asks for the passphrase. Not for a removal that was signed when the account key
// was here (State_signGoneRemovals).
State_removalNeedsPassphrase :: proc(state: ^State) -> bool {
	form := &state.devices
	if Config_canSignLists(state.config) {
		return false
	}
	return form.removal.why != .Unused || len(Config_signedRemoval(state.config, form.device)) == 0
}

// Since when somebody else may have had the computer (Unix seconds), 0 if the user does not know.
// problem is static.
DeviceRemoval_since :: proc(removal: DeviceRemoval) -> (since: u64, problem: string) {
	if removal.why != .Lost || !removal.isDay {
		return 0, ""
	}
	start, ok := localDayStart(strings.trim_space(string(removal.day[:])))
	switch {
	case !ok:
		return 0, DEVICE_DAY_BAD_TEXT
	case start > e2eeNowUnix():
		return 0, DEVICE_DAY_FUTURE_TEXT
	}
	return u64(max(start, 1)), ""
}

// The button of the page.
State_devicesRemove :: proc(state: ^State) {
	form := &state.devices
	ask := &state.passphrase
	if form.page != .Remove || ask.job != nil {
		return
	}
	ask.problem = ""
	if form.removal.why == .Unanswered {
		form.problem = DEVICE_REMOVAL_UNANSWERED_TEXT
		return
	}
	since: u64
	since, form.problem = DeviceRemoval_since(form.removal)
	if len(form.problem) > 0 {
		return
	}
	isLost := form.removal.why == .Lost
	if State_removalNeedsPassphrase(state) {
		ask.use = isLost ? .RemoveLost : .Remove
		ask.device, ask.since = form.device, since
		State_passphraseConfirm(state)
		return
	}
	change := DeviceChange.Done
	if isLost {
		change = State_removeLostDevice(state, form.device, since)
	} else {
		change = State_removeDevice(state, form.device)
	}
	State_removalEnded(state, form.device, isLost, change, deviceChangeText(change))
}

// What came of it, with the passphrase (State_pollAccountPassphrase) or without. problem is static.
//
// Whoever has closed the page while the passphrase was tried has not closed the matter of a lost
// computer: the page comes back.
State_removalEnded :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
	isLost: bool,
	change: DeviceChange,
	problem: string,
) {
	form := &state.devices
	isShown := State_devicesTabShown(state) && form.page == .Remove && form.device == deviceKey
	isAgain := isShown && form.removal.isAgain
	if !isShown {
		if !isLost {
			return
		}
		State_openDevices(state)
		State_devicesAskRemove(state, deviceKey, .Lost)
	}
	switch {
	case change != .Done:
		state.passphrase.problem = problem
	case isAgain:
		State_devicesAfterLost(state)
		form.done = DEVICE_LOST_AGAIN_DONE_TEXT
	case isLost:
		State_showLockedOut(state, deviceKey)
	case:
		State_devicesShowPage(state, .List)
		form.done = DEVICES_REMOVED_TEXT
	}
}

// The page about a computer that was lost and is off the account. It comes after the removal, and
// again from the list of those that were removed: at first there was perhaps no server to tell
// anybody through.
State_showLockedOut :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) {
	State_devicesShowPage(state, .LockedOut)
	form := &state.devices
	form.device = deviceKey
	clear(&form.message)
	append(&form.message, DEVICES_CONTACTS_MESSAGE)
}

State_devicesTabShown :: proc(state: ^State) -> bool {
	return state.settingsOpen && state.settings.tab == .Devices
}

// ── After one was lost ───────────────────────────────────────────

// What there is to say of the servers that do not hear of a removal, because this computer is not
// signed in there, or "". It was perhaps removed long ago, and they have heard of it since.
// Temporary.
State_serversNotToldText :: proc(state: ^State) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for server in state.config.servers {
		if !State_isServerConnected(state, server.id) {
			append(&names, server.name)
		}
	}
	if len(names) == 0 {
		return ""
	}
	return fmt.tprintf(
		"HayChat is not signed in to %s right now. Until this computer has done so, the other one " +
		"may still be able to sign in there.",
		common.namesInText(names[:]),
	)
}

// The same of the servers that were sent the removal and have not said yet that they have it.
State_serversToConfirmText :: proc(state: ^State) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for server in state.config.servers {
		if State_isServerConnected(state, server.id) && !State_serverHasOwnLists(state, server.id) {
			append(&names, server.name)
		}
	}
	if len(names) == 0 {
		return ""
	}
	return fmt.tprintf(
		"HayChat is waiting for an answer from %s. Until then the other computer can still sign in " +
		"there.",
		common.namesInText(names[:]),
	)
}

// Whether a computer that is off the account cannot come back: every server knows of it, and
// whoever has it has the account's key only behind a passphrase, as far as is known here.
State_deviceIsLockedOut :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	for server in state.config.servers {
		if !State_serverHasOwnLists(state, server.id) {
			return false
		}
	}
	protection := Config_deviceKeyProtection(state.config, deviceKey)
	return(
		state.config.lockedKey != {} &&
		(protection == .Protected || protection == .OlderPassphrase) \
	)
}

// Whether every server has said which computers the account has. A restored backup may be older
// than some of them.
State_hasHeardOfDevices :: proc(state: ^State) -> bool {
	for server in state.config.servers {
		if !State_isServerConnected(state, server.id) || !State_ownDevicesKnown(state, server.id) {
			return false
		}
	}
	return true
}

// Whether this computer is the last one with the account once the page's one is off it, and HayChat
// knows of no key backup either.
State_isOnlyOneAfterwards :: proc(state: ^State) -> bool {
	own, _ := Config_deviceKey(state.config)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	others := 0
	for device in State_activeDevices(state, &buffer) {
		if device.deviceKey != own && device.deviceKey != state.devices.device {
			others += 1
		}
	}
	return others == 0 && len(state.config.key_backups) == 0
}

// Contacts that the user has written with lately: who else would believe the lost computer.
CONTACTS_TOLD_DAYS :: 90
CONTACTS_TOLD_MAX :: 50 // On each server

ContactToTell :: struct {
	serverID, userID: int,
}

// Whom the user can tell now, those written with last first on each server. Temporary.
State_contactsToTell :: proc(state: ^State) -> [dynamic]ContactToTell {
	contacts := make([dynamic]ContactToTell, context.temp_allocator)
	oldest := e2eeNowUnix() - CONTACTS_TOLD_DAYS * DEVICE_DAY_SECONDS
	for &cache in state.serverDirectCaches {
		if !State_isServerConnected(state, cache.serverID) {
			continue
		}
		earlier := len(contacts)
		for conversation in cache.conversations {
			at, ok := parseServerTimestampUnix(conversation.lastTimestamp)
			if len(contacts) - earlier == CONTACTS_TOLD_MAX || (ok && at < oldest) {
				break
			}
			userID := conversation.peerUserId
			if userID == State_selfUserID(state, cache.serverID) ||
			   ServerDirectCache_isBanned(cache, userID) {
				continue
			}
			info := State_directKeyInfo(state, cache.serverID, userID)
			if directSendMode(info, false) != .Blocked {
				append(&contacts, ContactToTell{cache.serverID, userID})
			}
		}
	}
	return contacts
}

@(private = "file")
ServerDirectCache_isBanned :: proc(cache: ServerDirectCache, userID: int) -> bool {
	for user in cache.users {
		if user.id == userID {
			return user.isBanned
		}
	}
	return false
}

// "alice, bob, carol", or how many there are when that would be a list to scroll. Temporary.
State_contactsInText :: proc(state: ^State, contacts: []ContactToTell) -> string {
	names := make([dynamic]string, 0, len(contacts), context.temp_allocator)
	for contact in contacts {
		append(&names, State_e2eeUserName(state, contact.serverID, contact.userID))
	}
	return namesInShortText(names[:])
}

// Send, on the page after the removal.
State_tellContacts :: proc(state: ^State) {
	form := &state.devices
	if form.page != .LockedOut {
		return
	}
	text := strings.trim_space(string(form.message[:]))
	if len(text) == 0 {
		form.problem = "Write something first."
		return
	}
	contacts := State_contactsToTell(state)
	sent := 0
	for contact in contacts {
		sent += int(State_sendDirectText(state, contact.serverID, contact.userID, text))
	}
	State_devicesAfterLost(state)
	if sent == len(contacts) {
		form.done = DEVICES_TOLD_ALL_TEXT
	} else {
		form.problem = "HayChat could not write to all of them. Tell them another way."
	}
}

// What is next after a computer was lost, by itself: what it did, or a passphrase for an account
// that has none, or the list, which has a notice about both.
State_devicesAfterLost :: proc(state: ^State) {
	_, offeredKey := Config_offeredKey(state.config)
	switch {
	case State_hasLostToShow(state):
		State_devicesShowPage(state, .Lost)
	case offeredKey == .Refused:
		State_showNotMine(state)
	case State_passphraseIsDue(state):
		State_askNewPassphrase(state)
	case:
		State_devicesShowPage(state, .List)
	}
}

// Whether the notice about a passphrase stays until there is one (section 4.2): a computer of the
// account was lost, and the next one shall not be worth as much.
State_passphraseIsDue :: proc(state: ^State) -> bool {
	_, answer := Config_offeredKey(state.config)
	return(
		len(state.config.lost_devices) > 0 &&
		answer != .Refused && // They are to make a new account
		!Config_hasPassphrase(state.config) &&
		len(State_newPassphraseRefusal(state)) == 0 \
	)
}

// ── Those that were removed ──────────────────────────────────────

// The computers that are off the account, the last one first: one that was not used any more can
// turn out to be stolen. Texts are temporary.
buildRemovedDeviceRows :: proc(state: ^State) -> [dynamic]DeviceRowView {
	rows := make([dynamic]DeviceRowView, context.temp_allocator)
	known := State_ownDeviceLists(state)
	own, _ := Config_deviceKey(state.config)
	removed := make([dynamic]common.DeviceEntry, 0, len(known.devices), context.temp_allocator)
	for device in known.devices {
		// The account key's own entry goes when the account gets a passphrase. That computer is
		// still there, by another key.
		if device.removedAt != 0 &&
		   device.deviceKey != own &&
		   common.KnownDeviceLists_currentDevice(known, device.deviceKey) == device.deviceKey {
			append(&removed, device)
		}
	}
	slice.sort_by(removed[:], proc(a, b: common.DeviceEntry) -> bool {
		return a.removedAt > b.removedAt
	})
	for device in removed {
		parts: [dynamic; 4]string
		since := common.KnownDeviceLists_deviceKnownSince(known, device.deviceKey)
		if day := messageDeviceDate(since); len(day) > 0 {
			append(&parts, fmt.tprintf("added on %s", day))
		}
		if namedOn := State_deviceNamedOn(state, device.deviceKey); len(namedOn) > 0 {
			append(&parts, fmt.tprintf("named on %s", namedOn))
		}
		if day := messageDeviceDate(device.removedAt); len(day) > 0 {
			append(&parts, fmt.tprintf("removed on %s", day))
		}
		row := DeviceRowView {
			deviceKey = device.deviceKey,
			title     = State_deviceTitle(state, device.deviceKey),
		}
		if lost, isLost := State_lostDevice(state, device.deviceKey); isLost {
			row.isLost = true
			day := localDayText(i64(min(lost.since, u64(max(i64)))))
			append(
				&parts,
				lost.since == 0 ? "lost or stolen" : fmt.tprintf("lost or stolen since %s", day),
			)
		}
		row.about = strings.join(parts[:], " · ", context.temp_allocator)
		append(&rows, row)
	}
	return rows
}
