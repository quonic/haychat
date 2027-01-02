package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "ui"
import SDL "vendor:sdl3"

// What the window says and asks about the account's passphrase (#86 MD6, docs/plan/
// 2026-12-24-multi-device.md 4.2 and 4.4): three pages of Settings → Devices, and what the notices
// about it depend on (State_ownDeviceNotice). Drawn by view_account_passphrase.odin; what a
// passphrase does is in account_passphrase.odin. The page that removes a computer asks for it as
// well (removal_window.odin).

// What the account key is needed for.
AccountKeyUse :: enum u8 {
	None,
	Protect, // The account's first passphrase, or another one
	Try, // Do you still know it?
	Remove, // device
	RemoveLost, // The same, because it was lost or stolen (lost_devices.odin)
	Replace, // The computer that was chosen goes, and this one takes its place
	BecomeDevice, // Yes, there is a copy of this profile
	AddAgain, // This computer was removed, or there is a place for it now
	Join, // The account has more lists than a signature can name
	RemoveGone, // A computer that the user said is gone is still on the list
}

AccountPassphrase :: struct {
	use:        AccountKeyUse, // Of the page on screen
	device:     common.DevicePublicKeyBytes, // Remove and RemoveLost
	since:      u64, // RemoveLost: from when on somebody else may have had it, or 0
	// The passphrase of now, or that of the key backup at backupPath; the new one, twice. All
	// three are ui.passwordInput's buffers.
	current:    [dynamic]u8,
	fresh:      [dynamic]u8,
	repeat:     [dynamic]u8,
	suggested:  bool, // fresh has words that HayChat suggested, and they are on screen
	// The user does not know the passphrase of now, and may have a key backup with another one.
	fromBackup: bool,
	backupPath: string, // owned
	problem:    string, // static
	job:        ^AccountKeyJob,
	// Not before then State_accountLockTick tries again what could not be written.
	retryMS:    i64,
	// Tests set cheaper ones; zero is KEY_BACKUP_ARGON2ID.
	parameters: KeyBackupParameters,
}

// Waits for a running job, so nothing of it outlives State.
AccountPassphrase_deinit :: proc(form: ^AccountPassphrase) {
	if form.job != nil {
		accountKeyJobFree(form.job)
	}
	AccountPassphrase_forget(form)
	form^ = {}
}

// Drops what the pages hold. A running job goes on: what the user asked for is done.
@(private = "file")
AccountPassphrase_forget :: proc(form: ^AccountPassphrase) {
	ui.wipePassword(&form.current)
	ui.wipePassword(&form.fresh)
	ui.wipePassword(&form.repeat)
	delete(form.current)
	delete(form.fresh)
	delete(form.repeat)
	delete(form.backupPath)
	form^ = {
		job        = form.job,
		retryMS    = form.retryMS,
		parameters = form.parameters,
	}
}

ACCOUNT_PASSPHRASE_WRONG_TEXT :: "This is not your account's passphrase."
ACCOUNT_PASSPHRASE_OTHER_TEXT ::
	"Another of your computers has set a new passphrase in this moment. It is the one that counts."
ACCOUNT_PASSPHRASE_SET_TEXT :: "Your account has its passphrase now."
ACCOUNT_PASSPHRASE_RIGHT_TEXT :: "That is your passphrase."
ACCOUNT_PASSPHRASE_JOINED_TEXT :: "Everything is in order again."
ACCOUNT_KEY_MISSING_TEXT ::
	"The file account.dat in HayChat's folder is missing or damaged, and your account's key was " +
	"in it. If you have another computer, it gives the key back when both are running. A key " +
	"backup has it too: choose one below."

ACCOUNT_PASSPHRASE_NO_PLACE_TEXT ::
	"No passphrase can be set on this computer. It would need a key of its own for that, and your " +
	"account has had 64 of them, which is as many as it can have. Only a new account can have a " +
	"passphrase here."

// How long a notice stays away that was put off, and until the user is asked whether they still
// know the passphrase.
ACCOUNT_PASSPHRASE_PAUSE_SECONDS :: 30 * 24 * 60 * 60
ACCOUNT_PASSPHRASE_TRY_SECONDS :: 365 * 24 * 60 * 60
// The other computers ask about the passphrase when they are started. Only after a day is it worth
// a notice that one of them has not got it.
ACCOUNT_PASSPHRASE_ELSEWHERE_SECONDS :: 24 * 60 * 60

// Why a job did not work, for the user (static).
accountKeyErrorText :: proc(err: KeyBackupError, fromBackup: bool) -> string {
	#partial switch err {
	case .WrongPassphrase:
		if !fromBackup {
			return ACCOUNT_PASSPHRASE_WRONG_TEXT
		}
	case .BadContents:
		if !fromBackup {
			return "The file account.dat is damaged."
		}
	case .OutOfMemory:
		return "There is not enough memory for this."
	}
	return keyBackupErrorText(err)
}

// Whether the account key was locked, and its locked form is lost.
State_accountKeyIsMissing :: proc(state: ^State) -> bool {
	return Config_isLocked(state.config) && state.config.lockedKey == {}
}

// Why the account cannot have a passphrase that is set on this computer (static), or "". With one
// this computer needs a key of its own, and each takes one of the places that an account has for
// good. Without a place the account key would stay here as it is, whatever the user typed.
State_newPassphraseRefusal :: proc(state: ^State) -> string {
	if state.config.device.isSet ||
	   len(State_ownDeviceLists(state).devices) < common.DEVICES_EVER_MAX {
		return ""
	}
	return ACCOUNT_PASSPHRASE_NO_PLACE_TEXT
}

// ── The pages ────────────────────────────────────────────────────

State_passphraseShown :: proc(state: ^State) -> bool {
	#partial switch state.devices.page {
	case .Protect, .Passphrase, .Remove:
		return State_devicesTabShown(state)
	}
	return false
}

// Nothing is left of what was typed before. A key backup is asked for at once when there is nothing
// here that the passphrase could open.
State_passphraseBegin :: proc(state: ^State, use: AccountKeyUse) {
	AccountPassphrase_forget(&state.passphrase)
	state.passphrase.use = use
	state.passphrase.fromBackup = State_accountKeyIsMissing(state)
}

@(private = "file")
State_passphraseShowPage :: proc(state: ^State, page: DevicesPage, use: AccountKeyUse) {
	if !state.settingsOpen || state.settings.tab != .Devices {
		State_openDevices(state)
	}
	State_devicesShowPage(state, page)
	State_passphraseBegin(state, use)
}

// Protect this account…, or another passphrase.
State_askNewPassphrase :: proc(state: ^State) {
	if refusal := State_newPassphraseRefusal(state); len(refusal) > 0 {
		State_openDevices(state)
		State_devicesShowPage(state, .List)
		state.devices.problem = refusal
		return
	}
	State_passphraseShowPage(state, .Protect, .Protect)
	State_passphraseSuggest(state)
}

// What the user wants needs the account key, and that is locked: the passphrase comes first. When
// there is nothing here that it could open, a key backup comes before that.
State_askPassphrase :: proc(
	state: ^State,
	use: AccountKeyUse,
	device := common.DevicePublicKeyBytes{},
) {
	if State_accountKeyIsMissing(state) {
		State_askNewPassphrase(state)
		return
	}
	State_passphraseShowPage(state, .Passphrase, use)
	state.passphrase.device = device
}

// Other words.
State_passphraseSuggest :: proc(state: ^State) {
	form := &state.passphrase
	if form.job != nil {
		return
	}
	suggestPassphrase(&form.fresh)
	ui.wipePassword(&form.repeat)
	form.suggested = true
	form.problem = ""
}

// Choose my own: the user types both.
State_passphraseOwn :: proc(state: ^State) {
	form := &state.passphrase
	if form.job != nil {
		return
	}
	ui.wipePassword(&form.fresh)
	ui.wipePassword(&form.repeat)
	form.suggested = false
	form.problem = ""
}

// I do not know it any more, and back.
State_passphraseForgotten :: proc(state: ^State, isForgotten: bool) {
	form := &state.passphrase
	if form.job != nil {
		return
	}
	// Setting a new one, unless there is a computer to remove: that is more urgent, and the key
	// backup is enough for it.
	if state.devices.page == .Passphrase {
		State_askNewPassphrase(state)
	}
	ui.wipePassword(&form.current)
	form.fromBackup = isForgotten
	form.problem = ""
	state.devices.scrollToTop = true
}

// Choose file…: the answer goes to State_passphraseChooseBackup. window is nil in tests.
State_requestPassphraseBackup :: proc(state: ^State, window: ^SDL.Window) {
	if form := &state.passphrase; form.job == nil {
		form.problem = fileDialogShowOpen(State_fileDialogs(state), window, {}, .OpenKeyBackup)
	}
}

// The key backup was picked that still opens with another passphrase, or it was dropped on the
// window.
State_passphraseChooseBackup :: proc(state: ^State, path: string) {
	form := &state.passphrase
	if form.job != nil || !State_passphraseShown(state) || !form.fromBackup {
		return
	}
	delete(form.backupPath)
	form.backupPath = strings.clone(path)
	form.problem = ""
}

State_passphraseChoosesBackup :: proc(state: ^State) -> bool {
	return State_passphraseShown(state) && state.passphrase.fromBackup
}

// Why two passphrases cannot be a new one (static), or "".
newPassphraseProblem :: proc(fresh, repeat: []u8, suggested: bool) -> string {
	if err := keyBackupCheckPassphrase(string(fresh)); err != .None {
		return keyBackupErrorText(err)
	}
	if string(fresh) != string(repeat) {
		return(
			suggested \
			? "These are not the five words above, with one space between them." \
			: KEY_BACKUP_PASSPHRASES_DIFFER_MESSAGE \
		)
	}
	return ""
}

@(private = "file")
State_passphraseProblem :: proc(state: ^State) -> string {
	form := &state.passphrase
	if state.devices.page == .Protect {
		// The lists can have changed since the page was opened.
		if refusal := State_newPassphraseRefusal(state); len(refusal) > 0 {
			return refusal
		}
	}
	if form.fromBackup && len(form.backupPath) == 0 {
		return "Choose the backup file first."
	}
	if state.devices.page == .Protect {
		if problem := newPassphraseProblem(form.fresh[:], form.repeat[:], form.suggested);
		   len(problem) > 0 {
			return problem
		}
		if !Config_hasPassphrase(state.config) {
			return ""
		}
	}
	return len(form.current) == 0 ? "Type the passphrase first." : ""
}

// The button of the page: starts the job, once everything that it needs is there.
State_passphraseConfirm :: proc(state: ^State) {
	form := &state.passphrase
	if form.job != nil || !State_passphraseShown(state) {
		return
	}
	form.problem = State_passphraseProblem(state)
	if len(form.problem) > 0 {
		return
	}
	job := State_newAccountKeyJob(
		state,
		string(form.current[:]),
		state.devices.page == .Protect ? string(form.fresh[:]) : "",
		form.fromBackup ? form.backupPath : "",
	)
	job.use, job.device, job.since = form.use, form.device, form.since
	State_startAccountKeyJob(state, job)
}

// The UI loop calls this once per pass. Takes the result of a job that has ended, and wipes what
// was typed once its page is off the screen, however that happened. Returns whether the window
// needs a new frame.
State_pollAccountPassphrase :: proc(state: ^State) -> bool {
	form := &state.passphrase
	shown := State_passphraseShown(state)
	if !shown && cap(form.current) + cap(form.fresh) + cap(form.repeat) > 0 {
		AccountPassphrase_forget(form)
	}
	if form.job == nil || !sync.atomic_load(&form.job.done) {
		return false
	}
	job := form.job
	form.job = nil
	defer accountKeyJobFree(job)
	change, problem := State_finishAccountKeyJob(state, job)
	if job.use == .Remove || job.use == .RemoveLost {
		ui.wipePassword(&form.current) // Asked again after a wrong one
		if change == .Done {
			AccountPassphrase_forget(form)
		}
		State_removalEnded(state, job.device, job.use == .RemoveLost, change, problem)
		return true
	}
	if !shown {
		return true
	}
	if job.err != .None || change == .NotSaved {
		// Asked again on the same page: a wrong passphrase costs nothing.
		ui.wipePassword(&form.current)
		form.problem = problem
		return true
	}
	AccountPassphrase_forget(form)
	State_devicesShowPage(state, .List)
	state.devices.problem = problem
	if change == .Done {
		state.devices.done = accountKeyDoneText(job.use)
		if job.use == .Replace {
			state.devices.chosen = nil
		}
	}
	return true
}

@(private = "file")
accountKeyDoneText :: proc(use: AccountKeyUse) -> string {
	switch use {
	case .None:
	case .Protect:
		return ACCOUNT_PASSPHRASE_SET_TEXT
	case .Try:
		return ACCOUNT_PASSPHRASE_RIGHT_TEXT
	case .Remove, .RemoveLost: // State_removalEnded says it
	case .RemoveGone:
		return DEVICES_GONE_TEXT
	case .Replace:
		return DEVICES_REPLACED_TEXT
	case .BecomeDevice, .AddAgain:
		return DEVICES_RETURNED_TEXT
	case .Join:
		return ACCOUNT_PASSPHRASE_JOINED_TEXT
	}
	return ""
}

// ── Notices ──────────────────────────────────────────────────────

// Whether the copy of the locked key that is here came from another computer and took the place of
// another one, and the user has not said OK to that yet. A version before #463 took it without
// asking, and its profile can still have this to say.
State_passphraseWasChanged :: proc(state: ^State) -> bool {
	changedAt := state.config.passphrase_changed_at
	return changedAt != 0 && changedAt == LockedAccountKey_lockedAt(state.config.lockedKey)
}

// Not now, or Later: the notice comes back. OK: it does not.
State_passphrasePutOff :: proc(state: ^State, kind: OwnDeviceNoticeKind) {
	until := e2eeNowUnix() + ACCOUNT_PASSPHRASE_PAUSE_SECONDS
	#partial switch kind {
	case .Changed:
		state.config.passphrase_changed_at = 0
	case .Protect, .KeyMissing, .Elsewhere:
		state.config.passphrase_ask_after = until
	case .OldFiles:
		state.config.passphrase_files_after = until
	case .Try:
		state.config.passphrase_try_after = until
	}
	State_saveConfig(state)
}

// What to say about the passphrase now, after all that is more urgent. devices are the account's
// active ones.
State_passphraseNotice :: proc(state: ^State, devices: []common.DeviceEntry) -> OwnDeviceNotice {
	now := e2eeNowUnix()
	config := &state.config
	_, offered := Config_offeredKey(config^)
	if !Config_hasPassphrase(config^) {
		if State_passphraseIsDue(state) {
			return {
				kind = .Protect,
				stays = true,
				title = "Protect your account with a passphrase.",
				text = "You have lost a computer, and your account's key was on it. With a " +
				"passphrase the key is of no use to whoever gets the next one.",
			}
		}
		if len(devices) < 2 ||
		   now < config.passphrase_ask_after ||
		   offered == .Refused || // They are to make a new account
		   len(State_newPassphraseRefusal(state)) > 0 {
			return {}
		}
		return {
			kind = .Protect,
			title = "Protect your account with a passphrase.",
			text = "Whoever steals one of your computers has your account for good, because its " +
			"key is on each of them. With a passphrase it is of no use to them.",
		}
	}
	if config.lockedKey == {} {
		// Settings → Devices goes on saying it.
		if now < config.passphrase_ask_after {
			return {}
		}
		return {
			kind = .KeyMissing,
			title = "Your account's key is missing on this computer.",
			text = "The file account.dat in HayChat's folder is missing or damaged. Everything " +
			"works without it, but this computer can add and remove no other ones. If you have " +
			"another computer, it gives the key back when both are running.",
		}
	}
	lockedAt := i64(min(LockedAccountKey_lockedAt(config.lockedKey), u64(max(i64) / 2)))
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	others := State_unprotectedDevices(state, &buffer)
	if len(others) > 0 &&
	   now >= config.passphrase_ask_after &&
	   now >= lockedAt + ACCOUNT_PASSPHRASE_ELSEWHERE_SECONDS {
		title := State_deviceTitle(state, others[0].deviceKey)
		if len(others) > 1 {
			title = fmt.tprintf("%d of your computers", len(others))
		}
		return {
			kind = .Elsewhere,
			title = fmt.tprintf("%s: not protected by the passphrase yet.", title),
			text = "Start HayChat there, while this one is running or after it, and say that it " +
			"was you who set it. If nobody uses that computer any more, remove it.",
		}
	}
	if now >= config.passphrase_files_after && len(State_olderKeyBackups(state)) > 0 {
		return {
			kind = .OldFiles,
			title = "Older key backups still open your account.",
			text = "They open with the passphrase that you gave them then, and not with the one " +
			"of your account. Delete them, and make a new one.",
		}
	}
	if now >= config.passphrase_try_after {
		return {
			kind = .Try,
			title = "Do you still know your account's passphrase?",
			text = "Nobody can reset it, and without it you cannot add or remove a computer.",
		}
	}
	return {}
}

// The key backups that this computer wrote with an older passphrase than the one of now, oldest
// first: each still opens the account with that one. The key in the file says it, and not when it
// was written: the passphrase of now can have been set on another computer while this one still had
// the old one. Borrowed.
State_olderKeyBackups :: proc(state: ^State) -> []ConfigKeyBackup {
	if state.config.lockedKey == {} {
		return nil
	}
	lockedAt := LockedAccountKey_lockedAt(state.config.lockedKey)
	count := 0
	for backup in state.config.key_backups {
		if backup.locked_at >= lockedAt {
			break
		}
		count += 1
	}
	return state.config.key_backups[:count]
}

// They are deleted: HayChat forgets them.
State_forgetOlderKeyBackups :: proc(state: ^State) {
	count := len(State_olderKeyBackups(state))
	for backup in state.config.key_backups[:count] {
		delete(backup.path)
	}
	remove_range(&state.config.key_backups, 0, count)
	State_saveConfig(state)
}

// Whether another of the account's computers was seen on a server that this one is on too: then the
// two can tell each other something. If not, this one does not hear whether that has the
// passphrase, though a third computer may have given it the locked key.
State_sharesServer :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	if seen := State_deviceSeen(state, deviceKey); seen.isOnline || seen.lastSeenDay > 0 {
		return true
	}
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	for &e2ee in state.e2ee {
		pin := KeyStore_pinOfAccount(&e2ee.store, accountKey)
		if pin != nil && KeyPin_bundle(pin, deviceKey) != nil {
			return true
		}
	}
	return false
}

// The account's other computers that, as far as this one knows, do not have the passphrase of now,
// and that would tell it if they had. In the front of buffer.
State_unprotectedDevices :: proc(
	state: ^State,
	buffer: ^[common.DEVICES_ACTIVE_MAX]common.DeviceEntry,
) -> []common.DeviceEntry {
	if state.config.lockedKey == {} {
		return nil
	}
	own, _ := Config_deviceKey(state.config)
	devices := State_activeDevices(state, buffer)
	count := 0
	for device in devices {
		protection := Config_deviceKeyProtection(state.config, device.deviceKey)
		if device.deviceKey != own &&
		   (protection == .Unprotected || protection == .OlderPassphrase) &&
		   State_sharesServer(state, device.deviceKey) {
			devices[count] = device
			count += 1
		}
	}
	return devices[:count]
}

// The config of a very old HayChat, which this profile was made from and which still has the
// account key: its path, or "". In the temporary allocator.
State_oldConfigWithKey :: proc(state: ^State) -> string {
	when ODIN_OS == .Windows {
		return ""
	} else {
		if state.config.lockedKey == {} || !State_keepsProfile(state) {
			return ""
		}
		path := getLegacyLinuxConfigPath()
		defer delete(path)
		current := getConfigPath()
		defer delete(current)
		if path == current || !os.exists(path) {
			return ""
		}
		return strings.clone(path, context.temp_allocator)
	}
}
