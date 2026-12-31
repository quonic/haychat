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
	Remove, // The confirmation
	Add, // A key backup for another computer (view_key_backup.odin)
}

DevicesForm :: struct {
	page:        DevicesPage,
	// Rename and Remove: which one.
	device:      common.DevicePublicKeyBytes,
	name:        [dynamic]u8,
	// Which one do you not use any more? (State_devicesAsksWhich)
	chosen:      Maybe(common.DevicePublicKeyBytes),
	// How the last change went. Both static.
	problem:     string,
	done:        string,
	contentH:    f32,
	scrollToTop: bool, // It shows something else now
}

DevicesForm_deinit :: proc(form: ^DevicesForm) {
	delete(form.name)
	form^ = {}
}

DEVICES_REMOVED_TEXT :: "It is removed. Your contacts hear of it from the server."
DEVICES_RETURNED_TEXT :: "This computer is a device of your account again."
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

// The computer on which the device got the name that is shown, if that is not this one, else "":
// another computer can be a stolen one, and call itself like any other. So this says the name that
// the user gave it here, and without one the day on which it was added. Temporary or static.
@(private = "file")
State_deviceNamedOn :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> string {
	_, from := Config_deviceNameFrom(state.config, deviceKey)
	teller, isTold := from.?
	if !isTold {
		return ""
	}
	if teller == deviceKey {
		return "that computer itself"
	}
	if index := Config_ownDeviceIndex(state.config, teller); index >= 0 {
		if given := state.config.own_devices[index].name; len(given) > 0 {
			return common.nameInText(given)
		}
	}
	for device in State_ownDeviceLists(state).devices {
		if day := messageDeviceDate(device.addedAt); device.deviceKey == teller && len(day) > 0 {
			return fmt.tprintf("the computer added on %s", day)
		}
	}
	return "another computer"
}

// The account's computers in the order they are listed: this one, then by when they were added. In
// the front of buffer.
State_activeDevices :: proc(
	state: ^State,
	buffer: ^[common.DEVICES_ACTIVE_MAX]common.DeviceEntry,
) -> []common.DeviceEntry {
	known := State_ownDeviceLists(state)
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	devices := common.activeDevices(accountKey, known.devices[:], buffer)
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
		}
		row.about = strings.join(parts[:], " · ", context.temp_allocator)
		append(&rows, row)
	}
	return rows
}

DEVICE_DAY_SECONDS :: 24 * 60 * 60

DEVICE_REMOVAL_TEXT ::
	"It can then no longer sign in or read new messages. It keeps what it already has."
// A device has the account key without a passphrase until MD6, so it can always come back.
DEVICE_REMOVAL_WARNING ::
	"Remove only a computer that nobody uses any more. It has your account's key, so whoever has " +
	"it can add it again. If it is in somebody else's hands, this account is no longer safe: make " +
	"a new one, and ask an admin to ban this one."

// ── The notice ───────────────────────────────────────────────────

OwnDeviceNoticeKind :: enum u8 {
	None,
	Removed, // This computer was
	Returnable, // The same, and nobody else is left on the list
	WhichGoes, // Five computers are there already
	Copy, // Is HayChat also running on another computer with a copy of this profile?
	BecameDevice, // This computer did, by itself
	Added, // Another one was, and nobody said so here
}

// What the user has to know of or answer, one at a time and the most urgent first.
OwnDeviceNotice :: struct {
	kind:   OwnDeviceNoticeKind,
	device: common.DevicePublicKeyBytes, // Added
	title:  string,
	text:   string,
}

// Which one do you not use any more? This computer needs one of the five places: it is a copy that
// cannot become a device of its own, or one that was added when there was no place left.
State_devicesAsksWhich :: proc(state: ^State) -> bool {
	return state.ownDevices.choosing || State_ownDeviceStanding(state) == .NoRoom
}

// Texts are temporary or static.
State_ownDeviceNotice :: proc(state: ^State) -> (notice: OwnDeviceNotice) {
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	devices := State_activeDevices(state, &buffer)
	if State_ownDeviceStanding(state) == .Removed {
		notice.title = "This computer was removed from your account."
		if len(devices) == 0 {
			notice.kind = .Returnable
			notice.text =
				"So were all the others: nobody can write to you, and you cannot sign in. The " +
				"messages that are on this computer stay here."
			return
		}
		notice.kind = .Removed
		notice.text =
			"It can no longer sign in. The messages that are on it stay here. To use it again, " +
			"make a file with Add a computer… on one of your other computers, and restore it here."
		return
	}
	if State_devicesAsksWhich(state) {
		notice.kind = .WhichGoes
		notice.title = "Your account is already on five computers."
		notice.text =
			"There can be no more, so this one cannot sign in. Which one do you not use any more?"
		if state.ownDevices.choosing {
			notice.text =
				"This one is a copy of another computer's HayChat, and both need a place of " +
				"their own. Which one do you not use any more?"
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
	own, _ := Config_deviceKey(state.config)
	if len(State_ownDeviceLists(state).devices) == 0 {
		return
	}
	if state.config.device.isSet && Config_ownDeviceIndex(state.config, own) < 0 {
		notice.kind = .BecameDevice
		notice.title = "This computer is now a device of its own."
		notice.text =
			"Your account is also in use on another computer. Both can go on using it. If you use " +
			"HayChat on more computers, start it there once as well."
		return
	}
	for device in devices {
		if device.deviceKey == own ||
		   Config_ownDeviceIndex(state.config, device.deviceKey) >= 0 {
			continue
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
	return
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
	case .No:
		change = State_answerCopyQuestion(state, false)
	case .AddAgain:
		State_openDevices(state)
		if change = State_becomeDevice(state); change == .Done {
			state.devices.done = DEVICES_RETURNED_TEXT
		}
	case .Choose:
		State_openDevices(state)
	case .ShowDevices, .OtherIsGone:
		if notice.kind == .BecameDevice && !State_nameDevice(state, own, "") {
			change = .NotSaved
		}
		State_openDevices(state)
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		// This one is the first. With more than one other the user picks it in the list.
		if devices := State_activeDevices(state, &buffer);
		   answer == .OtherIsGone && len(devices) == 2 {
			State_devicesAskRemove(state, devices[1].deviceKey)
		}
	case .ItWasMe:
		if !State_nameDevice(state, notice.device, "") {
			change = .NotSaved
		}
	case .RemoveIt:
		State_openDevices(state)
		State_devicesAskRemove(state, notice.device)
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
}

State_devicesShowPage :: proc(state: ^State, page: DevicesPage) {
	form := &state.devices
	form.page = page
	form.problem = ""
	form.done = ""
	form.scrollToTop = true
}

State_devicesAskRemove :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) {
	State_devicesShowPage(state, .Remove)
	state.devices.device = deviceKey
}

State_devicesRemove :: proc(state: ^State) {
	form := &state.devices
	if form.page != .Remove {
		return
	}
	change := State_removeDevice(state, form.device)
	State_devicesShowPage(state, .List)
	form.problem = deviceChangeText(change)
	if change == .Done {
		form.done = DEVICES_REMOVED_TEXT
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
	chosen, hasChosen := form.chosen.?
	if !hasChosen || !State_devicesAsksWhich(state) {
		return
	}
	change: DeviceChange
	if State_ownDeviceStanding(state) == .NoRoom {
		// It is on the list and only waits for a place.
		if change = State_removeDevice(state, chosen); change == .Done {
			State_reconnectRefusedDevice(state)
		}
	} else {
		change = State_becomeDevice(state, {chosen})
	}
	form.problem = deviceChangeText(change)
	if change == .Done {
		form.chosen = nil
		form.done = "This computer has its place now, and the other one is removed."
	}
}

// Signs in again on every server that refused this computer.
State_reconnectRefusedDevice :: proc(state: ^State) {
	for connection in state.serverConnections {
		if connection.status == .Failed && connection.failureKind == .DeviceRefused {
			State_retryConnection(state, connection.serverID)
		}
	}
}
