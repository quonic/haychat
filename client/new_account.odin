package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// Make a new account… (#468): this computer leaves its account and goes on as somebody new, on
// the same servers and with the same settings. Settings → Devices has it, and the page for a user
// who did not set a passphrase (offered_key.odin). Drawn by view_new_account.odin.
//
// - On disk and in the running client it is a restore (key_backup_profile.odin,
//   State_applyKeyBackup) of an account that nobody has used yet: new keys, this computer's
//   servers, and nothing else. What a restore of another account leaves of the old one, this
//   leaves too: nothing.
// - Before that the computer takes itself off the old account's list, if the account has others
//   and its key is here: in the clear, or because the user has just typed the passphrase for a
//   backup, which signs the removal as well. config.json gets it first, so a full disk stops
//   everything before a server hears of it. Then the servers have a moment to answer.
// - Nobody is stopped by that step. Without the key, or without an answer, the new account is made
//   all the same, and the last page says where to remove this computer.
// - A client that ends in between has the old account, and may have taken itself off its list. It
//   says so at the next start, and the new account can be made then.

// How long the servers have to take the list without this computer.
NEW_ACCOUNT_LEAVE_MS :: 3_000
// How often the window looks whether that time is over.
NEW_ACCOUNT_POLL_MS :: 200

NEW_ACCOUNT_BUSY_TEXT ::
	"HayChat is still busy with a backup. Wait until that is done, and try again."
NEW_ACCOUNT_NAME_TEXT :: "This name cannot be used. It needs 2 to 32 characters."
NEW_ACCOUNT_FAILED_TEXT ::
	"HayChat could not save the new account, so you still have the old one. Check that the disk is " +
	"not full, and try again."
// The same after this computer was taken off the old account's list.
NEW_ACCOUNT_FAILED_LATE_TEXT ::
	"HayChat could not save the new account. The old one is still on this computer, but cannot sign " +
	"in here any more. Check that the disk is not full, and try again."

NewAccountForm :: struct {
	name:     [dynamic]u8,
	// As on the restore's page (KeyBackupConfirmation.accepted).
	accepted: bool,
	// The old account was backed up from here: the file, and the signed list in hex that takes this
	// computer off the account, "" for none. Both owned.
	backup:   string,
	removal:  string,
	skipped:  int, // Conversations that could not be read, and are not in the file
	chosen:   string, // The name when it was confirmed. Owned
	// It is confirmed, and the servers have until then to take that list. 0 if nothing is going on.
	untilMS:  i64,
	// The servers that were told.
	told:     [dynamic]int,
	// config.json has that list, and a server. Both stay after the page is left: until there is a
	// new account, this computer has none that it can sign in with.
	isOff:    bool,
	isStored: bool,
	problem:  string, // Static
	// Why there is no new account, after the time that it took. Static
	failure:  string,
	made:     NewAccountMade,
}

// What the last page says.
NewAccountMade :: struct {
	isDone:        bool, // It was tried
	err:           KeyBackupError, // Then there is no new account
	backup:        string, // Of the old one. Owned
	// The old account goes on on other computers, and as far as this one knows, they still have it
	// on their list.
	isStillListed: bool,
}

NewAccountForm_deinit :: proc(form: ^NewAccountForm) {
	delete(form.name)
	delete(form.backup)
	delete(form.removal)
	delete(form.chosen)
	delete(form.told)
	delete(form.made.backup)
	form^ = {}
}

// ── The account ──────────────────────────────────────────────────

// An account that nobody has used yet, with config's servers, as something to restore. name is for
// the servers where the old account has no name of its own. contents must be empty. The caller
// frees it, also after an error.
newAccountContents :: proc(
	contents: ^KeyBackupContents,
	config: Config,
	name: string,
) -> KeyBackupError {
	privateKey, publicKey, keyOK := common.generateIdentityKeyPair()
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	keyPair, pairOK := common.generateEncryptionKeyPair()
	defer common.EncryptionKeyPair_wipe(&keyPair)
	seed, seedOK := common.generateKEMSeed()
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !keyOK || !pairOK || !seedOK {
		return .NoRandomness
	}
	contents.isNew = true
	contents.accountKey = publicKey
	contents.identityPrivateKey = privateKey
	contents.encryptionPrivateKey = keyPair.privateKey
	contents.kemSeed = seed
	contents.device = common.DevicePublicKeyBytes(publicKey)
	contents.createdAt = time.time_to_unix(time.now())
	contents.displayName = strings.clone(name)
	if !keyBackupCollectServers(contents, config) {
		return .BadServerPin
	}
	for &server in contents.servers {
		if len(server.displayName) > 0 {
			next := newAccountName(server.displayName)
			delete(server.displayName)
			server.displayName = strings.clone(next)
		}
	}
	return .None
}

// A name for the new account beside the old one, which keeps its own on every server: "anna 2" after
// "anna", "anna 3" after "anna 2". In the temporary allocator.
newAccountName :: proc(old: string) -> string {
	base, number := common.nameCleaned(old), 2
	if space := strings.last_index_byte(base, ' '); space > 0 {
		digits := base[space + 1:]
		if count, ok := strconv.parse_int(digits, 10);
		   ok && len(digits) < 4 && count >= 2 && digits[0] != '0' && digits[0] != '+' {
			base, number = base[:space], count + 1
		}
	}
	ending := fmt.tprintf(" %d", number)
	for len(base) + len(ending) > common.NICKNAME_MAX_BYTES {
		_, size := utf8.decode_last_rune_in_string(base)
		base = base[:len(base) - size]
	}
	// The cut can leave half of a character that is made of several.
	name := common.nameCleaned(strings.concatenate({base, ending}, context.temp_allocator))
	return common.nicknameIsValid(name) ? name : ""
}

// The name that the new account goes by on server. Borrowed or in the temporary allocator.
newAccountNameOn :: proc(server: Server, name: string) -> string {
	return len(server.display_name) > 0 ? newAccountName(server.display_name) : name
}

// ── Off the old account's list ───────────────────────────────────

// Whether the old account goes on on other computers.
State_newAccountHasOthers :: proc(state: ^State) -> bool {
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	own, _ := Config_deviceKey(state.config)
	for device in State_activeDevices(state, &buffer) {
		if device.deviceKey != own {
			return true
		}
	}
	return false
}

// Whether this computer can take itself off the list.
State_newAccountCanLeave :: proc(state: ^State) -> bool {
	return(
		State_ownDeviceStanding(state) == .Active &&
		State_newAccountHasOthers(state) &&
		(Config_canSignLists(state.config) || len(state.newAccount.removal) > 0) \
	)
}

// Signs the list that takes the computer that wrote contents off its account, in hex; "" if it is the
// only one. contents has the account key. The caller owns it.
newAccountSignRemoval :: proc(contents: KeyBackupContents) -> string {
	known := common.KnownDeviceLists_init(contents.accountKey)
	defer common.KnownDeviceLists_deinit(&known)
	for list in contents.deviceLists {
		common.KnownDeviceLists_learn(&known, list)
	}
	now := deviceNow()
	at := common.deviceRemovalTime(known.accountKey, known.devices[:], contents.device, now)
	if common.removeDevice(&known.devices, contents.device, at) != .None {
		return ""
	}
	buffer: [common.DEVICE_LIST_MAX_BYTES]u8
	size, err := common.signDeviceList(
		contents.identityPrivateKey,
		now,
		known.devices[:],
		buffer[:],
	)
	return err == .None ? common.encodeBytesToHex(buffer[:size]) : ""
}

// Takes this computer off the list in config.json. False when that could not be written: nothing is
// different then. What else can go wrong leaves it on the list, which stops nobody.
@(private = "file")
State_newAccountLeaveList :: proc(state: ^State) -> bool {
	form := &state.newAccount
	own, _ := Config_deviceKey(state.config)
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	err: common.DeviceListError
	if Config_canSignLists(next) {
		err = Config_removeDevice(&next, own, deviceNow())
	} else {
		err = Config_takeRemoval(&next, form.removal, deviceNow())
	}
	known, _ := Config_deviceLists(next)
	defer common.KnownDeviceLists_deinit(&known)
	if _, isActive := common.deviceStatus(known.accountKey, known.devices[:], own);
	   err != .None || isActive {
		fmt.println("[Warning] This computer stays on the old account's list:", err)
		return true
	}
	form.isOff = State_changeDevices(state, &next)
	return form.isOff
}

// Gives every server that is connected the list. It ends the session when it has stored it.
@(private = "file")
State_newAccountTellServers :: proc(state: ^State) {
	lists := Config_deviceListBytes(state.config)
	for &transport in state.serverTransports {
		if !State_isServerConnected(state, transport.serverID) {
			continue
		}
		ClientNetworkWorker_lock(state.networkWorker)
		defer ClientNetworkWorker_unlock(state.networkWorker)
		isSent := len(lists) > 0
		for rest := lists[:]; isSent && len(rest) > 0; {
			count := min(len(rest), common.DEVICE_LISTS_PER_PACKET_MAX)
			isSent = e2eeStoreListsBridge(&transport, rest[:count], nil)
			rest = rest[count:]
		}
		if isSent {
			append(&state.newAccount.told, transport.serverID)
		}
	}
}

// How many of the servers that were told have not answered yet, and whether one has the list.
@(private = "file")
State_newAccountAnswers :: proc(state: ^State) -> (waiting: int, isStored: bool) {
	for serverID in state.newAccount.told {
		index := State_serverConnectionIndex(state^, serverID)
		if index < 0 {
			continue
		}
		connection := &state.serverConnections[index]
		if connection.status == .Failed && connection.failureKind == .DeviceRefused {
			isStored = true
		} else {
			waiting += 1
		}
	}
	return
}

// ── Making it ────────────────────────────────────────────────────

// Opens the page, with a name that the servers can take.
State_askNewAccount :: proc(state: ^State) {
	if State_newAccountIsBusy(state) {
		return
	}
	State_newAccountForget(state)
	append(&state.newAccount.name, newAccountName(state.config.display_name))
	State_devicesShowPage(state, .NewAccount)
	State_messageCacheRequestUsage(state)
}

// What was typed and said on the page, but not that this computer has left the old account.
@(private = "file")
State_newAccountForget :: proc(state: ^State) {
	form := &state.newAccount
	isOff, isStored := form.isOff, form.isStored
	NewAccountForm_deinit(form)
	form.isOff, form.isStored = isOff, isStored
}

// Whether this computer took itself off the old account's list, and has no new account: that could
// not be saved. Only for as long as HayChat runs. Later the list says only that somebody removed
// this computer.
State_newAccountIsMissing :: proc(state: ^State) -> bool {
	return state.newAccount.isOff && !State_newAccountIsBusy(state)
}

// Whether the new account is being made.
State_newAccountIsBusy :: proc(state: ^State) -> bool {
	return state.newAccount.untilMS != 0
}

// Back up the old account first…: the export of a key backup, with a way back.
State_newAccountAskBackup :: proc(state: ^State) {
	if State_newAccountIsBusy(state) {
		return
	}
	// What the user accepted was to go on without the backup.
	state.newAccount.accepted = false
	State_keyBackupForget(state)
	State_devicesShowPage(state, .NewAccountBackup)
	State_messageCacheRequestUsage(state)
	State_keyBackupSuggest(state)
}

// The backup that was written on that page, without the messages of skipped conversations. Takes
// removal.
State_newAccountBackedUp :: proc(
	state: ^State,
	path: string,
	skipped: int,
	removal: ^string,
) {
	form := &state.newAccount
	delete(form.backup)
	delete(form.removal)
	form.backup = strings.clone(path)
	form.removal, removal^ = removal^, ""
	form.skipped = skipped
}

// Why the name cannot be used (static), or "".
State_newAccountNameProblem :: proc(state: ^State) -> string {
	name := strings.trim_space(string(state.newAccount.name[:]))
	return common.nicknameIsValid(name) ? "" : NEW_ACCOUNT_NAME_TEXT
}

// Make the new account, once the box is ticked. It is made by State_pollNewAccount.
State_confirmNewAccount :: proc(state: ^State) {
	form := &state.newAccount
	if State_newAccountIsBusy(state) || !form.accepted {
		return
	}
	form.failure = ""
	form.problem = State_newAccountNameProblem(state)
	if len(form.problem) == 0 && state.keyBackup.job != nil {
		form.problem = NEW_ACCOUNT_BUSY_TEXT
	}
	if len(form.problem) > 0 {
		return
	}
	if !form.isOff && State_newAccountCanLeave(state) && !State_newAccountLeaveList(state) {
		form.problem = DEVICE_CHANGE_NOT_SAVED_TEXT
		return
	}
	delete(form.chosen)
	form.chosen = strings.clone(strings.trim_space(string(form.name[:])))
	form.made = {} // Of a try that failed: it has no backup then
	form.untilMS = State_e2eeNowMS(state) + NEW_ACCOUNT_LEAVE_MS
	if form.isOff {
		clear(&form.told)
		State_newAccountTellServers(state)
	}
}

// The UI loop and the harness call this once per pass. Makes the new account as soon as the servers
// have answered, or had their time. What was typed on the page goes once it has left the screen.
// Returns whether the window needs a new frame.
State_pollNewAccount :: proc(state: ^State) -> bool {
	form := &state.newAccount
	if !State_newAccountIsBusy(state) {
		if form.isOff && State_ownDeviceStanding(state) != .Removed {
			form.isOff, form.isStored = false, false // It was added again
		}
		if (form.made.isDone || len(form.name) > 0) && !State_newAccountShown(state) {
			State_newAccountForget(state)
		}
		return false
	}
	waiting, isStored := State_newAccountAnswers(state)
	if waiting > 0 && State_e2eeNowMS(state) < form.untilMS {
		return false
	}
	form.isStored ||= isStored
	State_makeNewAccount(state)
	return true
}

@(private = "file")
State_newAccountShown :: proc(state: ^State) -> bool {
	#partial switch state.devices.page {
	case .NewAccount, .NewAccountBackup, .NewAccountDone:
		return state.settingsOpen && state.settings.tab == .Devices
	}
	return false
}

@(private = "file")
State_makeNewAccount :: proc(state: ^State) {
	form := &state.newAccount
	form.untilMS = 0
	wasRemoved := State_ownDeviceStanding(state) == .Removed && !form.isOff
	made := NewAccountMade {
		isDone        = true,
		isStillListed = !form.isStored && !wasRemoved && State_newAccountHasOthers(state),
	}
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	made.err = newAccountContents(&contents, state.config, form.chosen)
	if made.err == .None {
		made.backup, form.backup = form.backup, ""
		// On success nothing of state is left, form included.
		made.err = State_applyKeyBackup(state, &contents)
	}
	if made.err != .None {
		fmt.println("[Error] The new account could not be made:", made.err)
		form.failure = form.isOff ? NEW_ACCOUNT_FAILED_LATE_TEXT : NEW_ACCOUNT_FAILED_TEXT
		if len(made.backup) > 0 {
			form.backup, made.backup = made.backup, ""
		}
		form.made = made
		// The user may have looked at something else in the meantime.
		State_openDevices(state)
		State_devicesShowPage(state, .NewAccount)
		return
	}
	fmt.println("[Info] This computer has a new account")
	state.newAccount.made = made
	State_openDevices(state)
	State_devicesShowPage(state, .NewAccountDone)
}

// The servers in the list on which the account that is signed in is an admin, for the page. In the
// temporary allocator.
State_newAccountAdminServers :: proc(state: ^State) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for server in state.config.servers {
		if State_isServerAdmin(state, server.id) {
			append(&names, server.name)
		}
	}
	return common.namesInText(names[:])
}
