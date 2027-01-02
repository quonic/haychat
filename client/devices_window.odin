package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// What the window says and asks about this account's computers (#86 MD5,
// docs/plan/2026-12-24-multi-device.md, sections 5.6, 10.2 and 12): Settings → Devices and the
// notice above the panes. Drawn by view_devices.odin; what the answers do is in
// device_changes.odin. Nothing here is asked of a user with one computer.
//
// A device has no name of its own. What the user calls it is told to the account's other computers
// (own_messages.odin) and to nobody else. Those without a name are told apart by their dates.

DevicesPage :: enum u8 {
	List,
	Rename,
	Remove, // What is asked before that (removal_window.odin)
	LockedOut, // What there is to know and to do after one was lost
	Removed, // Those that are off the account
	Add, // A key backup for another computer (view_key_backup.odin)
	Protect, // The account's passphrase, the first one or another (passphrase_window.odin)
	Passphrase, // It is needed for something
	OldFiles, // Key backups that open with an older one
	Lost, // What a lost computer did, and what may stay (lost_window.odin)
	Tell, // A message to the members of an encrypted room about it
	Delete, // Everything on this computer, which was removed (view_delete_everything.odin)
	Kept, // Its messages, for reading (view_kept_messages.odin)
	NotMine, // What to do after somebody else set a passphrase (view_offered_key.odin)
	NewAccount, // What is asked before this computer gets another one (view_new_account.odin)
	NewAccountBackup, // The old one is saved first
	NewAccountDone, // And what there is to do then
}

DevicesForm :: struct {
	page:        DevicesPage,
	// Rename, Remove and LockedOut: which one.
	device:      common.DevicePublicKeyBytes,
	// LockedOut, after a restore: the page asks whether others are gone too.
	asksOthers:  bool,
	removal:     DeviceRemoval,
	name:        [dynamic]u8,
	// Which one do you not use any more? (State_devicesAsksWhich)
	chosen:      Maybe(common.DevicePublicKeyBytes),
	// How the last change went. Both static.
	problem:     string,
	done:        string,
	contentH:    f32,
	scrollToTop: bool, // It shows something else now
	// Tell: the room. What its members are to read, or with LockedOut the user's contacts.
	tellServerID, tellRoomID: int,
	message:     [dynamic]u8,
}

DevicesForm_deinit :: proc(form: ^DevicesForm) {
	delete(form.name)
	delete(form.message)
	delete(form.removal.day)
	form^ = {}
}

DEVICES_REMOVED_TEXT :: "It is removed. Your contacts hear of it from the server."
DEVICES_GONE_TEXT ::
	"The computer that you do not use any more is removed as soon as everything that was sent to " +
	"it is here."
DEVICES_RETURNED_TEXT :: "This computer is a device of your account."
DEVICES_REPLACED_TEXT :: "This computer has its place now, and the other one is removed."
DEVICE_WITHOUT_NAME :: "A device without a name"
THIS_DEVICE_NAME :: "This computer"
// A device that nobody has seen for this long gets a hint: six months.
DEVICE_UNUSED_DAYS :: 183

when ODIN_OS == .Windows {
	THIS_DEVICE_SYSTEM :: "Windows"
} else {
	THIS_DEVICE_SYSTEM :: "Linux"
}

// What the user calls a device, for a line or a sentence. Temporary or static.
State_deviceTitle :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> string {
	if name := Config_deviceName(state.config, deviceKey); len(name) > 0 {
		return common.nameInText(name)
	}
	if own, ok := Config_deviceKey(state.config); ok && own == deviceKey {
		return THIS_DEVICE_NAME
	}
	return DEVICE_WITHOUT_NAME
}

// What another computer of the account is called in a sentence. Temporary or static.
State_otherDeviceTitle :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> string {
	title := State_deviceTitle(state, deviceKey)
	return title == DEVICE_WITHOUT_NAME ? "another of your computers" : title
}

// The computer on which the device got the name that is shown, if that is not this one, else "":
// another computer can be a stolen one, and call itself like any other. So this says the name that
// the user gave it here, and without one the day on which it was added. Temporary or static.
State_deviceNamedOn :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> string {
	_, from := Config_deviceNameFrom(state.config, deviceKey)
	teller, isTold := from.?
	if !isTold {
		return ""
	}
	if teller == deviceKey {
		return "that computer itself"
	}
	if index := Config_deviceNamedIndex(state.config, teller); index >= 0 {
		if given := state.config.own_devices[index].name; len(given) > 0 {
			return common.nameInText(given)
		}
	}
	since := common.KnownDeviceLists_deviceKnownSince(State_ownDeviceLists(state), teller)
	if day := messageDeviceDate(since); len(day) > 0 {
		return fmt.tprintf("the computer added on %s", day)
	}
	return "another computer"
}

// The account's computers in the order they are listed: this one, then by when they were added,
// which is what their addedAt says (common.KnownDeviceLists_deviceKnownSince). In the front of
// buffer.
State_activeDevices :: proc(
	state: ^State,
	buffer: ^[common.DEVICES_ACTIVE_MAX]common.DeviceEntry,
) -> []common.DeviceEntry {
	known := State_ownDeviceLists(state)
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	devices := common.activeDevices(accountKey, known.devices[:], buffer)
	for &device in devices {
		device.addedAt = common.KnownDeviceLists_deviceKnownSince(known, device.deviceKey)
	}
	slice.sort_by(devices, proc(a, b: common.DeviceEntry) -> bool {
		return a.addedAt < b.addedAt
	})
	own, _ := Config_deviceKey(state.config)
	for device, index in devices {
		if device.deviceKey == own {
			copy(devices[1:index + 1], devices[:index])
			devices[0] = device
			break
		}
	}
	return devices
}

DeviceRowView :: struct {
	deviceKey: common.DevicePublicKeyBytes,
	title:     string,
	about:     string,
	hint:      string,
	isThis:    bool,
	isLost:    bool, // Of a removed one: the user said so
}

// Settings → Devices, one row for each computer. Texts are temporary.
buildDeviceRows :: proc(state: ^State) -> [dynamic]DeviceRowView {
	rows := make([dynamic]DeviceRowView, context.temp_allocator)
	own, _ := Config_deviceKey(state.config)
	today := int(e2eeNowUnix() / DEVICE_DAY_SECONDS)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	for device in State_activeDevices(state, &buffer) {
		row := DeviceRowView {
			deviceKey = device.deviceKey,
			title     = State_deviceTitle(state, device.deviceKey),
			isThis    = device.deviceKey == own,
		}
		parts: [dynamic; 5]string
		if row.isThis {
			if row.title != THIS_DEVICE_NAME {
				append(&parts, "this computer")
			}
			append(&parts, THIS_DEVICE_SYSTEM)
		}
		if day := messageDeviceDate(device.addedAt); len(day) > 0 {
			append(&parts, fmt.tprintf("added on %s", day))
		}
		if namedOn := State_deviceNamedOn(state, device.deviceKey); len(namedOn) > 0 {
			append(&parts, fmt.tprintf("named on %s", namedOn))
		}
		if seen := State_deviceSeen(state, device.deviceKey); !row.isThis {
			// A server can say any day.
			seenDay := clamp(seen.lastSeenDay, 0, today)
			if seen.isOnline {
				append(&parts, "online now")
			} else if seenDay > 0 {
				day := messageDeviceDate(u64(seenDay) * DEVICE_DAY_SECONDS)
				append(&parts, fmt.tprintf("last seen on %s", day))
				if today - seenDay >= DEVICE_UNUSED_DAYS {
					row.hint =
						"Not seen for more than six months. If nobody uses it any more, remove it."
				}
			}
			if hint := State_deviceKeyHint(state, device.deviceKey); len(row.hint) == 0 {
				row.hint = hint
			}
		}
		row.about = strings.join(parts[:], " · ", context.temp_allocator)
		append(&rows, row)
	}
	return rows
}

DEVICE_DAY_SECONDS :: 24 * 60 * 60

// What another computer does not have yet of the account's passphrase, or "" (static).
@(private = "file")
State_deviceKeyHint :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> string {
	protection := Config_deviceKeyProtection(state.config, deviceKey)
	if protection == .OtherPassphrase {
		// Only while this computer has not taken that one.
		switch _, answer := Config_offeredKey(state.config); answer {
		case .None:
		case .Open:
			return "It has a passphrase that does not work on this computer. Say first whether it was you who set the new one."
		case .Refused:
			return "It has a passphrase that does not work on this computer. If it is not your computer, remove it."
		}
		return ""
	}
	if state.config.lockedKey == {} {
		return ""
	}
	if protection != .Protected && !State_sharesServer(state, deviceKey) {
		return "It is on none of this computer's servers. Look there whether it has the passphrase."
	}
	switch protection {
	case .Protected:
	case .OlderPassphrase:
		return "The passphrase from before still works there. Start HayChat there, and say that it was you who set the new one."
	case .Unprotected:
		// It may have it since, and have been off or not yet told of this one.
		return "As far as this computer knows, your passphrase does not protect that one yet. Start HayChat there, and say that it was you who set it."
	case .OtherPassphrase:
	}
	return ""
}

// ── The notice ───────────────────────────────────────────────────

OwnDeviceNoticeKind :: enum u8 {
	None,
	Removed, // This computer was
	Returnable, // The same, and nobody else is left on the list
	Offered, // Another computer has a new passphrase. Was that the user? (offered_key.odin)
	WhichGoes, // Five computers are there already
	Copy, // Is HayChat also running on another computer with a copy of this profile?
	BecameDevice, // This computer did, by itself
	Added, // Another one was, and nobody said so here
	NewKey, // Another one got a key of its own in the place of the account's (MD6)
	Changed, // Another one has set another passphrase
	PlaceFree, // This copy waited for one of the five places, and there is one now
	Join, // Nothing can be signed before the account key joins the lists
	Gone, // A computer that the user said is gone cannot be removed without the passphrase
	Protect, // There are two computers and no passphrase
	KeyMissing, // account.dat is lost, and the account key was in it
	Elsewhere, // Another computer does not have the passphrase
	OldFiles, // Key backups still open the account with an older one
	Try, // Do you still know it?
	Lost, // A lost computer changed who can read in encrypted rooms (lost_window.odin)
	LostMarks, // It had marked contacts as verified
}

// What the user has to know of or answer, one at a time and the most urgent first.
OwnDeviceNotice :: struct {
	kind:   OwnDeviceNoticeKind,
	device: common.DevicePublicKeyBytes, // Gone, Added and NewKey, and Offered if there is one
	// Offered, and NewKey after the user has said no to it: the copy that they are asked about.
	offered: LockedAccountKey,
	stays:  bool, // Protect: it cannot be put off
	canReturn: bool, // Removed: it has the account key, and can add itself (State_canReturnWithKey)
	needsNew: bool, // Removed: for a new account, which is missing (State_newAccountIsMissing)
	title:  string,
	text:   string,
}

// Which one do you not use any more? This computer needs one of the five places: it is a copy that
// cannot become a device of its own, or one that was added when there was no place left.
State_devicesAsksWhich :: proc(state: ^State) -> bool {
	return(
		(state.ownDevices.choosing && !State_placeIsFree(state)) ||
		State_ownDeviceStanding(state) == .NoRoom \
	)
}

// Whether this copy waited for a place, there is one, and only the passphrase is missing.
@(private = "file")
State_placeIsFree :: proc(state: ^State) -> bool {
	if !state.ownDevices.choosing || Config_canSignLists(state.config) {
		return false
	}
	known := State_ownDeviceLists(state)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := common.activeDevices(known.accountKey, known.devices[:], &buffer)
	return len(active) < common.DEVICES_ACTIVE_MAX
}

// Texts are temporary or static.
State_ownDeviceNotice :: proc(state: ^State) -> (notice: OwnDeviceNotice) {
	if State_newAccountIsBusy(state) {
		return // Nothing of this account matters any more
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	devices := State_activeDevices(state, &buffer)
	// Not a computer that somebody removed (State_wasRemoved).
	isLeft := state.ownDevices.choosing && State_accountKeyWasLeft(state)
	if State_ownDeviceStanding(state) == .Removed && !isLeft {
		notice.title = "This computer was removed from your account."
		if len(devices) == 0 {
			notice.kind = .Returnable
			notice.text =
				"So were all the others: nobody can write to you, and you cannot sign in. The " +
				"messages that are on this computer stay here, and you can read them."
			return
		}
		notice.kind = .Removed
		if State_newAccountIsMissing(state) {
			notice.needsNew = true
			notice.title = NEW_ACCOUNT_MISSING_TITLE
			notice.text = NEW_ACCOUNT_MISSING_TEXT
			return
		}
		notice.canReturn = State_canReturnWithKey(state)
		if notice.canReturn {
			notice.text =
				"It can no longer sign in. Did you not remove it yourself? Then somebody else can " +
				"use your account: add this computer again, and then remove every computer that " +
				"is not yours. Your messages stay here until you delete them."
			return
		}
		notice.text =
			"It can no longer sign in. The messages that are on it stay here until you delete them. " +
			"To use it again, make a file with Add a computer… on one of your other computers, and " +
			"restore it here."
		return
	}
	// Before everything else: what the user does next can depend on it, and until they answer,
	// the key stays here as it was. So it cannot be put off.
	if notice = State_offeredKeyNotice(state, devices); notice.kind != .None {
		return
	}
	if State_passphraseWasChanged(state) {
		// Only in a profile of a version that took the passphrase without asking.
		lockedAt := LockedAccountKey_lockedAt(state.config.lockedKey)
		day := messageDeviceDate(lockedAt)
		notice.kind = .Changed
		notice.title = "Your account has a new passphrase."
		notice.text = fmt.tprintf(
			"It was set on another of your computers%s%s. Use that one from now on, also if you " +
			"have set one here. If that was not you, " +
			DEVICE_KEY_TAKEN_TEXT,
			len(day) > 0 ? " on " : "",
			day,
		)
		return
	}
	if State_devicesAsksWhich(state) {
		notice.kind = .WhichGoes
		notice.title = "Your account is already on five computers."
		notice.text =
			"There can be no more, so this one cannot sign in. Which one do you not use any more?"
		if state.ownDevices.choosing {
			notice.text =
				"This computer and another one have copies of the same HayChat folder, and both " +
				"need a place of their own. Which one do you not use any more?"
		}
		return
	}
	if serverID := state.ownDevices.copyServerID; serverID != 0 {
		notice.kind = .Copy
		notice.title =
			"Is HayChat also running on another computer with a copy of this profile?"
		notice.text = "Somebody has signed in with the keys of this computer, and it was not this one."
		if State_ownKeyOutdated(state, serverID) {
			notice.text =
				"Somebody has signed in with the keys of this computer, and it was not this one. " +
				"Until you answer, encrypted messages wait."
		}
		return
	}
	if State_placeIsFree(state) {
		notice.kind = .PlaceFree
		notice.title = "There is a place for this computer now."
		notice.text =
			"With your account's passphrase it becomes a device of its own. Until then it has the " +
			"same keys as another one."
		return
	}
	if Config_listsWaitForPassphrase(state.config) {
		notice.kind = .Join
		notice.title = "Your account needs its passphrase once."
		notice.text =
			"Its computers were changed in several places at the same time. Until you type the " +
			"passphrase, this computer cannot send any message."
		return
	}
	if gone, found := State_goneDevice(state, needsPassphrase = true); found {
		notice.kind = .Gone
		notice.device = gone
		title := State_deviceTitle(state, gone)
		notice.title = fmt.tprintf(
			"%s is still on your account.",
			title == DEVICE_WITHOUT_NAME ? "A computer that you do not use any more" : title,
		)
		notice.text =
			"When you restored the key backup, you said that it is gone. It can only be removed " +
			"with your account's passphrase. Until then it can read what is written to you."
		return
	}
	own, _ := Config_deviceKey(state.config)
	known := State_ownDeviceLists(state)
	if len(known.devices) == 0 {
		return
	}
	becameDevice := state.config.device.isSet && Config_ownDeviceIndex(state.config, own) < 0
	after, _, isReplaced := common.KnownDeviceLists_deviceAfterAccountKey(known)
	if becameDevice && isReplaced && State_deviceIsNews(state, devices, after.deviceKey) {
		// This computer went by the account key, and another one has its place now. Either one can
		// be the copy of the other, and the user set a passphrase there, or somebody else did that
		// (#453). The other one goes by the name that the user gave to this one, so the name is not
		// said. This comes before "Both can go on using it", which would be wrong then.
		notice.kind = .NewKey
		notice.device = after.deviceKey
		notice.title = "Another computer has taken this one's place in your account."
		notice.text =
			"That happens when this computer and another one have copies of the same HayChat " +
			"folder, and you have set a passphrase on the other one. If that was not you, " +
			DEVICE_KEY_TAKEN_TEXT
		State_newKeyAfterNo(state, devices, &notice)
		return
	}
	if becameDevice {
		notice.kind = .BecameDevice
		notice.title = "This computer is now a device of its own."
		notice.text =
			"Your account is also in use on another computer. Both can go on using it. If you use " +
			"HayChat on more computers, start it there once as well."
		return
	}
	for device in devices {
		if !State_deviceIsNews(state, devices, device.deviceKey) {
			continue
		}
		if isReplaced && after.deviceKey == device.deviceKey {
			notice.kind = .NewKey
			notice.device = device.deviceKey
			title := State_deviceTitle(state, device.deviceKey)
			notice.title = fmt.tprintf(
				"%s got a key of its own, because your account has a passphrase now.",
				title == DEVICE_WITHOUT_NAME ? "One of your computers" : title,
			)
			notice.text =
				"Every computer that had only the account's key gets one. If nobody set a " +
				"passphrase, " +
				DEVICE_KEY_TAKEN_TEXT
			State_newKeyAfterNo(state, devices, &notice)
			return
		}
		notice.kind = .Added
		notice.device = device.deviceKey
		notice.title = "A device was added to your account."
		notice.text = fmt.tprintf(
			"On %s. It can read what is written to you from now on. If that was not you, somebody " +
			"has your account's key.",
			formatUnixTimeUTC(i64(min(device.addedAt, u64(max(i64))))),
		)
		return
	}
	if notice = State_lostNotice(state); notice.kind != .None {
		return
	}
	return State_passphraseNotice(state, devices)
}

// The user has said that the passphrase was not theirs, and the device of notice came with it: they
// are not asked again, but told what is to be done with that one.
@(private = "file")
State_newKeyAfterNo :: proc(
	state: ^State,
	devices: []common.DeviceEntry,
	notice: ^OwnDeviceNotice,
) {
	offered, answer := Config_offeredKey(state.config)
	if answer != .Refused {
		return
	}
	if device, found := State_offeredKeyDevice(state, offered, devices);
	   found && device == notice.device {
		notice.offered = offered
		notice.title = OFFERED_KEY_REFUSED_TITLE
		notice.text = OFFERED_KEY_REFUSED_NOTICE_TEXT
	}
}

// A removal alone does not help: whoever has the key can add a computer again.
@(private = "file")
DEVICE_KEY_TAKEN_TEXT ::
	"somebody else has your account's key, and this account is no longer safe: make a new one, " +
	"and ask an admin to ban this one."

// Whether the device is another active one that the user has not said they know.
State_deviceIsNews :: proc(
	state: ^State,
	devices: []common.DeviceEntry,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	own, _ := Config_deviceKey(state.config)
	isActive := false
	for device in devices {
		isActive ||= device.deviceKey == deviceKey
	}
	return(
		isActive &&
		deviceKey != own &&
		Config_ownDeviceIndex(state.config, deviceKey) < 0 &&
		!State_deviceIsGone(state, deviceKey) \
	)
}

OwnDeviceAnswer :: enum u8 {
	None,
	Yes, // Make this one a device of its own
	No, // This is the only one
	AddAgain,
	Choose,
	ShowDevices,
	OtherIsGone, // The other one no longer exists
	ItWasMe,
	RemoveIt,
	EnterPassphrase,
	Protect,
	NotNow, // Also Later, and OK for what the user only has to know
	ShowFiles,
	Try,
	ShowLost,
	DeleteAll, // Delete everything on this computer
	ReadKept, // Keep the messages and read them
	NewAccount,
}

// Does what a button of the notice says.
State_answerDeviceNotice :: proc(
	state: ^State,
	notice: OwnDeviceNotice,
	answer: OwnDeviceAnswer,
) {
	own, _ := Config_deviceKey(state.config)
	change := DeviceChange.Done
	switch answer {
	case .None:
		return
	case .Yes:
		change = State_answerCopyQuestion(state, true)
		if change == .TooManyActive {
			State_openDevices(state)
			return
		}
		if change == .Locked {
			State_askPassphrase(state, .BecomeDevice)
			return
		}
	case .No:
		if notice.kind == .Offered {
			change = State_answerOfferedKey(state, notice.offered, false)
			if change == .Done {
				State_openDevices(state)
				State_showNotMine(state)
			}
			break
		}
		change = State_answerCopyQuestion(state, false)
	case .AddAgain:
		State_openDevices(state)
		change = State_becomeDevice(state)
		if change == .Locked {
			State_askPassphrase(state, .AddAgain)
			return
		}
		if change == .Done {
			state.devices.done = DEVICES_RETURNED_TEXT
		}
	case .EnterPassphrase:
		#partial switch notice.kind {
		case .Join:
			State_askPassphrase(state, .Join)
		case .Gone:
			State_askPassphrase(state, .RemoveGone, notice.device)
		case:
			State_askPassphrase(state, .AddAgain)
		}
	case .Protect:
		State_askNewPassphrase(state)
	case .NotNow:
		if notice.kind == .LostMarks {
			State_lostMarksRead(state)
			return
		}
		State_passphrasePutOff(state, notice.kind)
	case .ShowLost:
		State_openLost(state)
	case .ShowFiles:
		State_openDevices(state)
		State_devicesShowPage(state, .OldFiles)
	case .Try:
		State_askPassphrase(state, .Try)
	case .Choose:
		State_openDevices(state)
	case .NewAccount:
		State_openDevices(state)
		State_askNewAccount(state)
		return
	case .ShowDevices, .OtherIsGone:
		if notice.kind == .BecameDevice && !State_nameDevice(state, own, "") {
			change = .NotSaved
		}
		State_openDevices(state)
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		// This one is the first. With more than one other the user picks it in the list.
		if devices := State_activeDevices(state, &buffer);
		   answer == .OtherIsGone && len(devices) == 2 {
			State_devicesAskRemove(state, devices[1].deviceKey, .Unused)
		}
	case .ItWasMe:
		if notice.offered != {} {
			change = State_offeredKeyWasMine(state, notice.offered, notice.device)
		} else if !State_knowDevice(state, notice.device) {
			change = .NotSaved
		}
	case .RemoveIt:
		// It is on the account, and it was not the user.
		State_openDevices(state)
		State_devicesAskRemove(state, notice.device, .Lost)
	case .DeleteAll:
		State_askDeleteEverything(state)
	case .ReadKept:
		State_showKept(state)
	}
	if text := deviceChangeText(change); len(text) > 0 {
		if !state.settingsOpen {
			State_openDevices(state)
		}
		state.devices.problem = text
	}
}

// ── Settings → Devices ───────────────────────────────────────────

State_openDevices :: proc(state: ^State) {
	State_openSettings(state, .Devices)
}

// The tab comes on screen: with the list, and nothing of what was said the last time.
State_devicesShown :: proc(state: ^State) {
	State_devicesShowPage(state, .List)
	state.devices.chosen = nil
	state.devices.asksOthers = false
}

State_devicesShowPage :: proc(state: ^State, page: DevicesPage) {
	form := &state.devices
	KeptMessages_close(&state.kept)
	form.page = page
	form.problem = ""
	form.done = ""
	form.scrollToTop = true
}

// What there is to do for somebody who did not set the passphrase, while there is something: the
// question may be another one by now.
State_showNotMine :: proc(state: ^State) {
	if _, answer := Config_offeredKey(state.config); answer == .Refused {
		State_devicesShowPage(state, .NotMine)
	}
}

State_devicesAskName :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) {
	State_devicesShowPage(state, .Rename)
	form := &state.devices
	form.device = deviceKey
	clear(&form.name)
	append(&form.name, Config_deviceName(state.config, deviceKey))
}

State_devicesSaveName :: proc(state: ^State) {
	form := &state.devices
	if form.page != .Rename {
		return
	}
	name := strings.trim_space(string(form.name[:]))
	if problem := deviceNameProblem(name); len(problem) > 0 {
		form.problem = problem
		return
	}
	if !State_nameDevice(state, form.device, name) {
		form.problem = DEVICE_CHANGE_NOT_SAVED_TEXT
		return
	}
	State_devicesShowPage(state, .List)
}

// Add a computer…, with a passphrase that nobody can guess.
State_devicesAdd :: proc(state: ^State) {
	State_keyBackupForget(state)
	State_devicesShowPage(state, .Add)
	State_messageCacheRequestUsage(state)
	State_keyBackupSuggest(state)
}

// The chosen computer goes, and this one takes its place.
State_devicesReplaceChosen :: proc(state: ^State) {
	form := &state.devices
	if form.chosen == nil || !State_devicesAsksWhich(state) {
		return
	}
	change := State_replaceChosenDevice(state)
	if change == .Locked {
		State_askPassphrase(state, .Replace)
		return
	}
	form.problem = deviceChangeText(change)
	if change == .Done {
		form.chosen = nil
		form.done = DEVICES_REPLACED_TEXT
	}
}

State_replaceChosenDevice :: proc(state: ^State) -> DeviceChange {
	chosen, hasChosen := state.devices.chosen.?
	if !hasChosen {
		return .NotPossible
	}
	if State_ownDeviceStanding(state) != .NoRoom {
		return State_becomeDevice(state, {chosen})
	}
	// It is on the list and only waits for a place.
	State_removeDevice(state, chosen) or_return
	State_reconnectRefusedDevice(state)
	return .Done
}

// Signs in again on every server that refused this computer.
State_reconnectRefusedDevice :: proc(state: ^State) {
	for connection in state.serverConnections {
		if connection.status == .Failed && connection.failureKind == .DeviceRefused {
			State_retryConnection(state, connection.serverID)
		}
	}
}
