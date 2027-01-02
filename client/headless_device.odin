package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"

// The harness's part in several devices for an account (#86; docs/testing-harness.md "Devices"):
// what Settings → Devices and the questions about this computer do, by the same procedures
// (device_changes.odin). Only device-add is the harness's own: it writes the profile that a copy
// of this one becomes on another computer (section 10.2 of docs/plan/2026-12-24-multi-device.md),
// so that a proof has several computers without waiting for each to notice that it is a copy.

HeadlessDeviceJSON :: struct {
	key:         string,
	name:        string `json:"name,omitempty"`, // This account's: given here or on another computer
	addedAt:     u64,
	removedAt:   u64, // 0 while active
	self:        bool, // This computer
	online:      bool, // By what the servers say, like lastSeenDay (State_deviceSeen)
	lastSeenDay: int,
}

HeadlessDevicesJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	userID:   int,
	devices:  []HeadlessDeviceJSON,
}

HeadlessDeviceChangeJSON :: struct {
	ok:        bool,
	cmd:       string,
	key:       string,
	directory: string `json:"directory,omitempty"`,
}

HeadlessDeviceStatusJSON :: struct {
	ok:            bool,
	cmd:           string,
	key:           string, // This computer's
	isAccountKey:  bool,
	standing:      string, // "active", "removed" or "no_room"
	copyQuestion:  bool, // It asks whether a copy of its profile is in use
	choosing:      bool, // It asks which of five computers is not used any more
	olderKeys:     int, // Encryption keys that only open what was sent to them
	encryptionKey: string,
	hasPassphrase: bool, // The account has one, as far as this computer knows
	isLocked:      bool, // The account's key is here only behind it
	lockedAt:      u64, // When it was set
	// A passphrase that another computer has and this one has not taken: "open" while it asks
	// whether that was the user, "refused" after they said no, else "". And when it was set.
	offered:       string,
	offeredAt:     u64,
	notice:        string, // What the window would say now (OwnDeviceNoticeKind)
}

// One of the account's computers that said something of a contact (KeyPinSource).
HeadlessDeviceWordJSON :: struct {
	device:     string,
	vouchedAt:  i64, // When it arrived here that the pin is right, 0 if that did not come from it
	verifiedAt: i64, // When it arrived that the numbers were compared, or 0
	via:        []string, // Whom that computer has it from, the one that saw it itself last
}

HeadlessDeviceToldJSON :: struct {
	ok:           bool,
	cmd:          string,
	userID:       int,
	pinned:       bool,
	verified:     bool,
	verifiedHere: bool,
	told:         []HeadlessDeviceWordJSON,
}

// A direct conversation as the window shows it, without the details of the messages.
HeadlessDirectLinesJSON :: struct {
	ok:      bool,
	cmd:     string,
	userID:  int,
	lines:   []string, // With "* " before what nobody wrote
	devices: string, // What the dialog that compares keys says of the peer's devices
}

HeadlessOwnMessagesJSON :: struct {
	ok:      bool,
	cmd:     string,
	awaited: bool, // Nothing is encrypted on this server yet (State_ownDevicesAwaited)
	// Computers that the servers have not everything for yet, room heads aside: these are
	// looked through only every half a minute.
	unsent:  int,
	unread:  int, // Messages that are not confirmed yet
	whole:   []string, // Computers that have said everything in this run
}

HEADLESS_DEVICE_STANDING_NAMES := [OwnDeviceStanding]string {
	.Active  = "active",
	.Removed = "removed",
	.NoRoom  = "no_room",
}

HEADLESS_OFFERED_KEY_NAMES := [OfferedKeyAnswer]string {
	.None    = "",
	.Open    = "open",
	.Refused = "refused",
}

headlessDeviceHex :: proc(key: common.DevicePublicKeyBytes) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for value in key {
		fmt.sbprintf(&builder, "%02x", value)
	}
	return strings.to_string(builder)
}

@(private = "file")
headlessDeviceEntry :: proc(
	state: ^State,
	device: common.DeviceEntry,
	ownKey: common.DevicePublicKeyBytes,
) -> HeadlessDeviceJSON {
	seen := State_deviceSeen(state, device.deviceKey)
	return {
		headlessDeviceHex(device.deviceKey),
		Config_deviceName(state.config, device.deviceKey),
		device.addedAt,
		device.removedAt,
		device.deviceKey == ownKey,
		seen.isOnline,
		seen.lastSeenDay,
	}
}

headlessCommandDeviceList :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.selected_server_id
	userID := State_selfUserID(state, serverID)
	if command.argCount > 0 {
		ok: bool
		if userID, ok = headlessParseNumber(command.args[0]); !ok || userID == 0 {
			headlessWriteError(harness, command.name, "usage: device-list [USER_ID]")
			return
		}
	}
	known, hasAccount := State_accountDevices(state, serverID, userID).?
	if !hasAccount {
		headlessWriteError(harness, command.name, "nothing is known of this account")
		return
	}
	ownKey, _ := Config_deviceKey(state.config)
	devices := make([dynamic]HeadlessDeviceJSON, context.temp_allocator)
	if len(known.devices) == 0 {
		account := common.accountKeyDevice(known.accountKey)
		append(&devices, headlessDeviceEntry(state, account, ownKey))
	}
	for device in known.devices {
		append(&devices, headlessDeviceEntry(state, device, ownKey))
	}
	headlessWriteJSON(
		harness,
		HeadlessDevicesJSON{true, command.name, serverID, userID, devices[:]},
	)
}

headlessCommandDeviceStatus :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	ownKey, _ := Config_deviceKey(state.config)
	offered, answer := Config_offeredKey(state.config)
	headlessWriteJSON(
		harness,
		HeadlessDeviceStatusJSON {
			ok = true,
			cmd = command.name,
			key = headlessDeviceHex(ownKey),
			isAccountKey = !state.config.device.isSet,
			standing = HEADLESS_DEVICE_STANDING_NAMES[State_ownDeviceStanding(state)],
			copyQuestion = state.ownDevices.copyServerID != 0,
			choosing = state.ownDevices.choosing,
			olderKeys = len(state.config.older_encryption_keys),
			encryptionKey = state.config.encryption_public_key,
			hasPassphrase = Config_hasPassphrase(state.config),
			isLocked = Config_isLocked(state.config),
			lockedAt = LockedAccountKey_lockedAt(state.config.lockedKey),
			offered = HEADLESS_OFFERED_KEY_NAMES[answer],
			offeredAt = LockedAccountKey_lockedAt(offered),
			notice = fmt.tprint(State_ownDeviceNotice(state).kind),
		},
	)
}

// ── The passphrase ───────────────────────────────────────────────

headlessCommandDevicePassphrase :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	common.wipeAndDeleteString(&harness.accountPassphrase)
	harness.accountPassphrase = strings.clone(command.args[0])
	headlessWriteDeviceChange(harness, command, .Done)
}

headlessCommandDeviceLock :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	passphrase := command.args[0]
	problem := keyBackupErrorText(keyBackupCheckPassphrase(passphrase))
	if len(problem) == 0 {
		problem = headlessUseAccountKey(harness, .Protect, newPassphrase = passphrase)
	}
	if len(problem) > 0 {
		headlessWriteError(harness, command.name, problem)
		return
	}
	headlessWriteDeviceChange(harness, command, .Done)
}

// The answer to OwnDeviceNoticeKind.Offered. After a no, yes is "It was me after all".
headlessCommandDeviceOffered :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	isMine := command.args[0] == "yes"
	if !isMine && command.args[0] != "no" {
		headlessWriteError(harness, command.name, "usage: device-offered yes|no")
		return
	}
	state := &harness.state
	offered, answer := Config_offeredKey(state.config)
	if answer == .None {
		headlessWriteError(harness, command.name, "nothing is asked")
		return
	}
	if !isMine {
		change := State_answerOfferedKey(state, offered, false)
		headlessWriteDeviceChange(harness, command, change)
		return
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	device, _ := State_offeredKeyDevice(state, offered, State_activeDevices(state, &buffer))
	headlessWriteDeviceChange(harness, command, State_offeredKeyWasMine(state, offered, device))
}

// What the window does once the passphrase was typed (passphrase_window.odin), on this thread: a
// script waits for the answer anyway. Uses up the one from device-passphrase. problem is static.
headlessUseAccountKey :: proc(
	harness: ^HeadlessHarness,
	use: AccountKeyUse,
	device := common.DevicePublicKeyBytes{},
	newPassphrase := "",
	since: u64 = 0,
) -> (
	problem: string,
) {
	state := &harness.state
	if refusal := State_newPassphraseRefusal(state);
	   len(refusal) > 0 && len(newPassphrase) > 0 {
		return refusal
	}
	if Config_hasPassphrase(state.config) && len(harness.accountPassphrase) == 0 {
		return deviceChangeText(.Locked)
	}
	job := State_newAccountKeyJob(state, harness.accountPassphrase, newPassphrase)
	defer accountKeyJobFree(job)
	common.wipeAndDeleteString(&harness.accountPassphrase)
	job.use, job.device, job.since = use, device, since
	accountKeyJobWork(job)
	_, problem = State_finishAccountKeyJob(state, job)
	return problem
}

// ── The devices ──────────────────────────────────────────────────

headlessCommandDeviceAdd :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessAddDevice(harness, command, command.args[0], deviceNow())
}

// What somebody can do who has the account's key: the day on the list is any that they like.
headlessCommandDeviceAddDated :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	addedAt, ok := headlessParseNumber(command.args[0])
	if !ok || addedAt <= 0 {
		headlessWriteError(harness, command.name, "usage: device-add-dated SECONDS DIRECTORY")
		return
	}
	headlessAddDevice(harness, command, command.args[1], u64(addedAt))
}

@(private = "file")
headlessAddDevice :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	directory: string,
	addedAt: u64,
) {
	state := &harness.state
	if !Config_canSignLists(state.config) {
		// The copy is written with the key open, which the harness alone does.
		job := State_newAccountKeyJob(state, harness.accountPassphrase)
		defer accountKeyJobFree(job)
		common.wipeAndDeleteString(&harness.accountPassphrase)
		accountKeyJobWork(job)
		if job.err != .None {
			headlessWriteError(harness, command.name, deviceChangeText(.Locked))
			return
		}
		Config_openAccountKey(&state.config, &job.privateKey)
	}
	defer Config_closeAccountKey(&state.config)
	key, errorText := State_writeCopyAsDevice(state, directory, addedAt)
	if len(errorText) > 0 {
		headlessWriteError(harness, command.name, errorText)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), directory},
	)
}

// Writes into dir, which is what XDG_CONFIG_HOME/haychat is for the client that will use it, the
// profile that a copy of this one is after it became a device of its own: the account, its
// servers and new keys, with this computer's for opening what was sent to it. The list with it is
// kept here too, and goes to the servers.
State_writeCopyAsDevice :: proc(
	state: ^State,
	dir: string,
	addedAt: u64,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	errorText: string,
) {
	if os.exists(dir) {
		return {}, "the directory is there already"
	}
	copied := Config_clone(state.config)
	defer Config_deinit(&copied)
	if err := Config_becomeDevice(&copied, addedAt); err != .None {
		return {}, fmt.tprintf("the device cannot be added: %v", err)
	}
	if own, ok := Config_deviceKey(state.config); ok {
		Config_namesCameFrom(&copied, own, ownNowMS())
	}
	deviceKey, _ = Config_deviceKey(copied)
	Config_knowDevice(&copied, deviceKey)
	if os.make_directory_all(dir) != nil ||
	   (copied.lockedKey != {} && !accountFileSave(dir, copied)) ||
	   !writeConfigFile(fmt.tprintf("%s/config.json", dir), copied, {.Flush}) {
		return {}, "the profile cannot be written"
	}
	lists := Config_deviceListBytes(copied)
	if !State_keepOwnLists(state, lists[:]) {
		return {}, DEVICE_CHANGE_NOT_SAVED_TEXT
	}
	State_shareOwnChange(state)
	return deviceKey, ""
}

// The active device whose key starts with prefix, or with removedToo any.
headlessFindDevice :: proc(
	state: ^State,
	prefix: string,
	removedToo := false,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	errorText: string,
) {
	count := 0
	for device in State_ownDeviceLists(state).devices {
		if (device.removedAt == 0 || removedToo) &&
		   strings.has_prefix(headlessDeviceHex(device.deviceKey), prefix) {
			deviceKey = device.deviceKey
			count += 1
		}
	}
	if count != 1 {
		what := removedToo ? "devices" : "active devices"
		return {}, fmt.tprintf("%d %s have a key that starts so", count, what)
	}
	return deviceKey, ""
}

headlessCommandDeviceRemove :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	key, errorText := headlessFindDevice(state, command.args[0])
	if len(errorText) == 0 {
		change := State_removeDevice(state, key)
		errorText = deviceChangeText(change)
		if change == .Locked {
			errorText = headlessUseAccountKey(harness, .Remove, key)
		}
	}
	if len(errorText) > 0 {
		headlessWriteError(harness, command.name, errorText)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), ""},
	)
}

headlessCommandDeviceBecome :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	removed: [dynamic; 1]common.DevicePublicKeyBytes
	if command.argCount > 0 {
		key, errorText := headlessFindDevice(state, command.args[0])
		if len(errorText) > 0 {
			headlessWriteError(harness, command.name, errorText)
			return
		}
		append(&removed, key)
	}
	change := State_becomeDevice(state, removed[:])
	if change == .Locked {
		if len(removed) > 0 {
			state.devices.chosen = removed[0]
		}
		use := len(removed) > 0 ? AccountKeyUse.Replace : .AddAgain
		if problem := headlessUseAccountKey(harness, use); len(problem) > 0 {
			headlessWriteError(harness, command.name, problem)
			return
		}
		change = .Done
	}
	headlessWriteDeviceChange(harness, command, change)
}

headlessCommandDeviceCopy :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	isCopied := command.args[0] == "yes"
	if !isCopied && command.args[0] != "no" {
		headlessWriteError(harness, command.name, "usage: device-copy yes|no")
		return
	}
	state := &harness.state
	if state.ownDevices.copyServerID == 0 {
		headlessWriteError(harness, command.name, "nothing is asked")
		return
	}
	change := State_answerCopyQuestion(state, isCopied)
	if change == .Locked {
		if problem := headlessUseAccountKey(harness, .BecomeDevice); len(problem) > 0 {
			headlessWriteError(harness, command.name, problem)
			return
		}
		change = .Done
	}
	headlessWriteDeviceChange(harness, command, change)
}

headlessCommandDeviceName :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	key, errorText := headlessFindDevice(state, command.args[0])
	if len(errorText) == 0 {
		errorText = deviceNameProblem(command.args[1])
	}
	if len(errorText) == 0 && !State_nameDevice(state, key, command.args[1]) {
		errorText = DEVICE_CHANGE_NOT_SAVED_TEXT
	}
	if len(errorText) > 0 {
		headlessWriteError(harness, command.name, errorText)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), ""},
	)
}

headlessCommandDeviceTold :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	userID, ok := headlessParseNumber(command.args[0])
	if !ok || userID <= 0 {
		headlessWriteError(harness, command.name, "usage: device-told USER_ID")
		return
	}
	answer := HeadlessDeviceToldJSON {
		ok     = true,
		cmd    = command.name,
		userID = userID,
	}
	words := make([dynamic]HeadlessDeviceWordJSON, context.temp_allocator)
	if pin := State_contactPin(state, state.selected_server_id, userID); pin != nil {
		answer.pinned = true
		answer.verified = KeyPin_isVerified(pin^)
		answer.verifiedHere = pin.verified
		for source in pin.sources {
			via := make([]string, source.viaCount, context.temp_allocator)
			for &text, index in via {
				text = headlessDeviceHex(source.via[index])
			}
			append(
				&words,
				HeadlessDeviceWordJSON {
					headlessDeviceHex(source.deviceKey),
					source.vouchedAt,
					source.verifiedAt,
					via,
				},
			)
		}
	}
	answer.told = words[:]
	headlessWriteJSON(harness, answer)
}

headlessCommandDirectLines :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	userID, ok := headlessParseNumber(command.args[0])
	if !ok || userID <= 0 {
		headlessWriteError(harness, command.name, "usage: dm-lines USER_ID")
		return
	}
	openPeerID := state.selected_dm_peer_id
	defer state.selected_dm_peer_id = openPeerID
	state.selected_dm_peer_id = userID
	view := buildDirectConversationView(state)
	lines := make([]string, len(view.lines), context.temp_allocator)
	for line, index in view.lines {
		lines[index] = line.isEvent ? fmt.tprintf("* %s", line.content) : line.content
	}
	devices := contactDevicesText(state, state.selected_server_id, userID)
	headlessWriteJSON(
		harness,
		HeadlessDirectLinesJSON{true, command.name, userID, lines, devices},
	)
}

headlessCommandOwnMessages :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	own := &state.ownMessages
	answer := HeadlessOwnMessagesJSON {
		ok      = true,
		cmd     = command.name,
		awaited = State_ownDevicesAwaited(state, state.selected_server_id),
	}
	if State_ownHasOtherDevices(state, state.selected_server_id) {
		// Just started, or something changed that it has not looked through yet.
		answer.unsent = int(!own.isLoaded || own.contactsMS != 0 || len(own.routes) == 0)
	}
	for route in own.routes {
		answer.unsent += int(
			OwnMessages_lacks(own, route, .News) || OwnMessages_lacks(own, route, .Urgent),
		)
	}
	for session in own.sessions {
		answer.unread += len(session.done)
	}
	whole := make([dynamic]string, context.temp_allocator)
	for read in own.sets {
		if read.isWhole {
			append(&whole, headlessDeviceHex(read.deviceKey))
		}
	}
	answer.whole = whole[:]
	headlessWriteJSON(harness, answer)
}

// The answer to a command that changed what this computer is.
@(private = "file")
headlessWriteDeviceChange :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	change: DeviceChange,
) {
	if change != .Done {
		headlessWriteError(harness, command.name, deviceChangeText(change))
		return
	}
	key, _ := Config_deviceKey(harness.state.config)
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), ""},
	)
}
