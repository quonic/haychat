package client

import "../common"
import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

// The account's passphrase in the running client (#86 MD6, docs/plan/2026-12-24-multi-device.md
// 4.2 and 4.4). What it does to the profile is in config_account.odin.
//
// - Making a key from a passphrase takes 0.1 to 1.2 s and 64 MiB, so it runs on a thread of its own
//   (AccountKeyJob), one at a time. The job has copies of all that it reads and writes nothing.
// - With the account key that a job opened, one thing is done, and then it is wiped
//   (State_useAccountKey). What needs it says so by DeviceChange.Locked, and the window asks for
//   the passphrase (State_askPassphrase) and goes on where it was.
// - A new locked key comes from here or from another computer of the account. One from there waits
//   until the user has said that it was them (offered_key.odin). Both go one way from then on:
//   State_takeLockedKey writes it, State_accountLockTick takes the clear key away, and
//   then the account's other computers are told (State_retellLockedKey).

AccountKeyJob :: struct {
	accountKey:    common.IdentityPublicKeyBytes,
	// Where the account key comes from: from here, or from the locked key or an old key backup by
	// a passphrase.
	privateKey:    common.IdentityPrivateKeyBytes,
	locked:        LockedAccountKey,
	backupPath:    string, // owned
	passphrase:    string, // owned, wiped as soon as it was used
	// With a new passphrase the key is locked with that, and opened again once.
	newPassphrase: string, // owned, wiped as soon as it was used
	lockedAt:      u64,
	parameters:    KeyBackupParameters,
	// What the user asked for, to be done with the key.
	use:           AccountKeyUse,
	device:        common.DevicePublicKeyBytes, // Remove and RemoveLost
	since:         u64, // RemoveLost
	// What became of it: privateKey is the account key, and newLocked has it.
	err:           KeyBackupError,
	newLocked:     LockedAccountKey,
	thread:        ^thread.Thread,
	done:          bool, // atomic, set last
	wake:          NetworkWorkerEventQueuedProc,
	wakeData:      rawptr,
}

accountKeyJobWork :: proc(job: ^AccountKeyJob) {
	job.err = accountKeyJobSteps(job)
	common.wipeAndDeleteString(&job.passphrase)
	common.wipeAndDeleteString(&job.newPassphrase)
	if job.err != .None {
		crypto.zero_explicit(&job.privateKey, size_of(job.privateKey))
	}
}

@(private = "file")
accountKeyJobSteps :: proc(job: ^AccountKeyJob) -> KeyBackupError {
	switch {
	case len(job.backupPath) > 0:
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		keyBackupReadFile(job.backupPath, job.passphrase, &contents) or_return
		if contents.accountKey != job.accountKey {
			return .OtherAccount
		}
		keyBackupOpenAccountKey(&contents, job.passphrase) or_return
		job.privateKey = contents.identityPrivateKey
	case job.privateKey == {}:
		openLockedAccountKey(
			job.locked,
			job.accountKey,
			job.passphrase,
			&job.privateKey,
		) or_return
	}
	if len(job.newPassphrase) == 0 {
		return .None
	}
	job.newLocked = lockAccountKey(
		&job.privateKey,
		job.newPassphrase,
		job.lockedAt,
		job.parameters,
	) or_return
	// Before anything is deleted because of it.
	opened: common.IdentityPrivateKeyBytes
	defer crypto.zero_explicit(&opened, size_of(opened))
	openLockedAccountKey(job.newLocked, job.accountKey, job.newPassphrase, &opened) or_return
	return opened == job.privateKey ? .None : .BadContents
}

@(private = "file")
accountKeyJobRun :: proc(data: rawptr) {
	job := (^AccountKeyJob)(data)
	common.setThreadName("hc-accountkey")
	// As in keyBackupJobRun.
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
	accountKeyJobWork(job)
	wake, wakeData := job.wake, job.wakeData
	sync.atomic_store(&job.done, true)
	if wake != nil {
		wake(wakeData)
	}
}

accountKeyJobFree :: proc(job: ^AccountKeyJob) {
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
	}
	common.wipeAndDeleteString(&job.passphrase)
	common.wipeAndDeleteString(&job.newPassphrase)
	delete(job.backupPath)
	crypto.zero_explicit(job, size_of(AccountKeyJob))
	free(job)
}

// ── Taking a locked key ──────────────────────────────────────────

LockedKeyTaken :: enum u8 {
	Taken,
	NotNew, // The one that is here is the same, or counts for more (lockedKeyCountsMore)
	Refused, // Not a locked key of this account
	NotSaved,
}

// Whether a locked key can take the place of the one that is here, if there is one. Taken: it can.
@(private = "file")
State_weighLockedKey :: proc(state: ^State, locked: LockedAccountKey) -> LockedKeyTaken {
	if !State_lookForLockedKey(state) {
		return .NotSaved
	}
	accountKey, ok := common.identityPublicKeyFromHex(state.config.public_key)
	if ok && locked != {} && locked == state.config.lockedKey {
		return .NotNew
	}
	if !ok || !lockedAccountKeyIsValid(locked, accountKey) {
		return .Refused
	}
	return lockedKeyCountsMore(locked, state.config.lockedKey) ? .Taken : .NotNew
}

// Takes a locked key in the place of the one that is here, if there is one: it is written, and the
// old one is gone with that. So is a copy that waits for an answer, if it does not count for more.
// The clear key in config.json goes by the steps of State_accountLockTick, which begin at once, or
// isLater with the next tick: the first one can end the sessions, whose messages are being read
// while a key from another computer is taken.
State_takeLockedKey :: proc(
	state: ^State,
	locked: LockedAccountKey,
	isLater := false,
) -> LockedKeyTaken {
	if taken := State_weighLockedKey(state, locked); taken != .Taken {
		return taken
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	lockedAt := LockedAccountKey_lockedAt(locked)
	marksChange := lockedAt == LockedAccountKey_lockedAt(state.config.lockedKey)
	Config_setLockedKey(&next, locked)
	if State_keepsProfile(state) {
		directory := getConfigDir()
		defer delete(directory)
		// What config.json says about this copy goes first. If the client ends in between, the
		// copy comes again, or still waits for the answer. The other way round this computer would
		// think that the others have this copy.
		if marksChange && !saveConfig(next) {
			return .NotSaved
		}
		if !accountFileSave(directory, next) {
			return .NotSaved
		}
	}
	Config_setLockedKey(&state.config, locked)
	Config_tidyOfferedKey(&state.config)
	// The user has set it, or said that they did: it is no news.
	state.config.passphrase_changed_at = 0
	// What was put off was about another passphrase, and whoever set this one knows it.
	state.config.passphrase_ask_after = 0
	state.config.passphrase_files_after = 0
	state.config.passphrase_seek_after = 0
	state.config.passphrase_try_after = e2eeNowUnix() + ACCOUNT_PASSPHRASE_TRY_SECONDS
	state.passphrase.retryMS = 0
	if !isLater {
		State_accountLockTick(state)
	}
	State_saveConfig(state)
	return .Taken
}

// account.dat could not be used at the start, and the account's locked key is missing since. If the
// file can be read by now, its key and its device lists count: what takes the place of the file is
// then compared with them, so that an older copy never does. False when they could not be kept, or
// while the file still cannot be read: it can have a newer key.
State_lookForLockedKey :: proc(state: ^State) -> bool {
	if state.config.lockedKey != {} || !State_keepsProfile(state) {
		return true
	}
	directory := getConfigDir()
	defer delete(directory)
	#partial switch accountFileCheck(directory, state.config) {
	case .InUse, .Unread:
		return false
	case .None, .OtherAccount, .Damaged:
		return true
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	if read, _, _ := accountFileLoad(directory, &next, deviceNow()); read != .Loaded {
		return false // Not any more.
	}
	state.config.lockedKey = next.lockedKey
	lists := Config_deviceListBytes(next)
	return State_keepOwnLists(state, lists[:])
}

// Whether changes of the account and its computers go to the disk.
State_keepsProfile :: proc(state: ^State) -> bool {
	return state.persistConfig || state.persistDevices
}

// account.dat follows the device lists of config.json. When that does not work now, the next start
// does it.
State_followAccountFile :: proc(state: ^State) {
	if state.config.lockedKey == {} || !State_keepsProfile(state) {
		return
	}
	directory := getConfigDir()
	defer delete(directory)
	if !accountFileIsCurrent(directory, state.config) {
		accountFileSave(directory, state.config)
	}
}

// ── The account key goes from here ───────────────────────────────

// The steps that are left of locking the account on this computer (config_account.odin). It has the
// locked key, so it needs no passphrase, and it goes on after a restart.
State_accountLockTick :: proc(state: ^State) -> (changed: bool) {
	form := &state.passphrase
	if state.config.lockedKey == {} || Config_isLocked(state.config) {
		return false
	}
	nowMS := State_e2eeNowMS(state)
	if nowMS < form.retryMS || State_ownDeviceStanding(state) == .Removed {
		// A computer that was removed is a copy, or nobody's (State_ownDevicesTick).
		return false
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	if !state.config.device.isSet {
		if err := Config_leaveAccountKey(&next, deviceNow()); err != .None {
			fmt.println("[Warning] This computer cannot get a key of its own yet:", err)
			form.retryMS = nowMS + DEVICE_CHANGE_RETRY_MS
			return false
		}
		if !State_changeDevices(state, &next) {
			form.retryMS = nowMS + DEVICE_CHANGE_RETRY_MS
			return false
		}
		fmt.println("[Info] The account has a passphrase: this computer has a key of its own now")
		State_deviceKeyChanged(state)
		return true
	}
	if !State_isSignedInAsThisDevice(state) {
		return false
	}
	if !State_lockedKeyIsSafe(state) ||
	   !Config_dropAccountKey(&next, deviceNow()) ||
	   !State_changeDevices(state, &next) {
		form.retryMS = nowMS + DEVICE_CHANGE_RETRY_MS
		return false
	}
	fmt.println("[Info] The account key is on this computer only behind the passphrase now")
	return true
}

// Whether a server has this computer's own key on the account's list: it has let it in.
@(private = "file")
State_isSignedInAsThisDevice :: proc(state: ^State) -> bool {
	deviceKey, ok := Config_deviceKey(state.config)
	if !ok {
		return false
	}
	for transport in state.serverTransports {
		if transport.clientDeviceKey == deviceKey &&
		   State_isServerConnected(state, transport.serverID) {
			return true
		}
	}
	return false
}

// Whether the locked key is on the disk to stay, so that the clear one can go.
@(private = "file")
State_lockedKeyIsSafe :: proc(state: ^State) -> bool {
	if !State_keepsProfile(state) {
		return true
	}
	directory := getConfigDir()
	defer delete(directory)
	if !accountFileIsCurrent(directory, state.config) &&
	   !accountFileSave(directory, state.config) {
		return false
	}
	if err := syncDirectory(directory); err != nil {
		fmt.println("[Warning] The account's locked key may not be on the disk yet:", err)
		return false
	}
	return true
}

// ── The account's other computers ────────────────────────────────
//
// Each of them tells the others the copy that it has, once it has the account key in no other form
// (State_retellLockedKey). So nothing is noted here of who was sent what: own_messages.odin knows
// that. What comes from another computer says two things: a locked key, which the user is asked
// about if it counts for more (offered_key.odin), and that the other computer has just that one
// (ConfigLockedKeyDevice.confirmed_at). A computer that waits for the answer tells nothing, so no
// other one thinks that it has the copy.

// A locked key as another computer of the account sent it. Nothing of it was checked.
OwnHeardKey :: struct {
	from:    common.DevicePublicKeyBytes,
	message: int, // OwnItemFrom.message
	locked:  LockedAccountKey,
}

// Notes a locked key from a message, for State_takeHeardKeys.
//
// Of all that come together only one of each computer is looked at, the one that says that it
// counts most: a computer has only one, so the others are out of date, or a stolen computer sends
// as many as it can.
OwnMessages_hearLockedKey :: proc(own: ^OwnMessages, from: OwnItemFrom, data: []u8) {
	if len(data) != LOCKED_ACCOUNT_KEY_SIZE {
		return
	}
	heard := OwnHeardKey {
		from    = from.deviceKey,
		message = from.message,
	}
	copy(heard.locked[:], data)
	for &other in own.heardKeys {
		if other.from == heard.from {
			if lockedKeyCountsMore(heard.locked, other.locked) {
				other = heard
			}
			return
		}
	}
	if len(own.heardKeys) < cap(own.heardKeys) {
		append(&own.heardKeys, heard)
	}
}

// Looks at the locked keys that came together (OwnMessages_hearLockedKey), the one that counts most
// first. So a computer that was away while the passphrase was set and changed asks only about the
// last one. Returns which of the messages have to come again, because the disk was full. In the
// temporary allocator.
State_takeHeardKeys :: proc(state: ^State) -> (notStored: [dynamic]int) {
	heardKeys := state.ownMessages.heardKeys
	clear(&state.ownMessages.heardKeys)
	slice.sort_by(heardKeys[:], proc(a, b: OwnHeardKey) -> bool {
		return lockedKeyCountsMore(a.locked, b.locked)
	})
	notStored = make([dynamic]int, 0, len(heardKeys), context.temp_allocator)
	for heard in heardKeys {
		if !State_receivedLockedKey(state, heard.from, heard.locked) {
			append(&notStored, heard.message)
		}
	}
	return
}

// A locked key that another computer of the account sent. Whether it is done with; if not, it has
// to come again, because the disk was full.
//
// What it costs whoever sends it: a signature by the sender, and this computer at most one more
// check of a signature. No key is made from a passphrase, whatever the item says that it takes. The
// disk is written once for a copy that the account key signed and that counts for more than the one
// here, and once for the first word of a computer about each copy.
State_receivedLockedKey :: proc(
	state: ^State,
	from: common.DevicePublicKeyBytes,
	locked: LockedAccountKey,
) -> (
	isDone: bool,
) {
	switch State_weighLockedKey(state, locked) {
	case .NotSaved:
		return false
	case .Refused:
		fmt.println("[Warning] Another computer of the account sent a locked key that is not one")
		return true
	case .Taken:
		if !State_takesUnasked(state, from, locked) {
			if !State_offerLockedKey(state, locked) {
				return false
			}
			break
		}
		if State_takeLockedKey(state, locked, isLater = true) != .Taken {
			return false
		}
		fmt.println("[Info] The account has a new passphrase, set on another computer")
	case .NotNew:
	}
	lockedAt := LockedAccountKey_lockedAt(locked)
	if locked != state.config.lockedKey &&
	   lockedAt == LockedAccountKey_lockedAt(state.config.lockedKey) {
		// Its copy is from the same second and not the one of here, so it is told as an older one.
		lockedAt -= 1
	}
	if index := Config_lockedKeyDeviceIndex(state.config, from);
	   index >= 0 && state.config.locked_key_devices[index].confirmed_at >= lockedAt {
		return true
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	Config_lockedKeyDevice(&next, from).confirmed_at = lockedAt
	return State_changeDevices(state, &next)
}

// ── Asking for the passphrase ────────────────────────────────────

// Does what the account key is needed for, with a key that a job opened. Wipes it.
State_useAccountKey :: proc(
	state: ^State,
	privateKey: ^common.IdentityPrivateKeyBytes,
	use: AccountKeyUse,
	device := common.DevicePublicKeyBytes{},
	since: u64 = 0,
) -> DeviceChange {
	Config_openAccountKey(&state.config, privateKey)
	crypto.zero_explicit(privateKey, size_of(privateKey^))
	defer Config_closeAccountKey(&state.config)
	// Whoever has just typed it knows it.
	state.config.passphrase_try_after = e2eeNowUnix() + ACCOUNT_PASSPHRASE_TRY_SECONDS
	switch use {
	case .None, .Protect:
	case .Try:
		State_saveConfig(state)
	case .Remove:
		return State_removeDevice(state, device)
	case .RemoveLost:
		return State_removeLostDevice(state, device, since)
	case .Replace:
		return State_replaceChosenDevice(state)
	case .BecomeDevice:
		if state.ownDevices.copyServerID != 0 {
			return State_answerCopyQuestion(state, true)
		}
		return State_becomeDevice(state)
	case .AddAgain:
		return State_becomeDevice(state)
	case .Join:
		return State_joinDeviceLists(state)
	case .RemoveGone:
		return State_signGoneRemovals(state)
	}
	return .Done
}

// One list that says what all the newest ones say (plan 5.4).
@(private = "file")
State_joinDeviceLists :: proc(state: ^State) -> DeviceChange {
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	if err := Config_joinDeviceLists(&next, deviceNow()); err != .None {
		return deviceChangeOf(err)
	}
	if !State_changeDevices(state, &next) {
		return .NotSaved
	}
	State_shareOwnChange(state)
	return .Done
}

// A job for the account of this profile: opens the account key with the passphrase of now, or takes
// it from here, and with a new passphrase locks it with that. The strings are cloned.
State_newAccountKeyJob :: proc(
	state: ^State,
	passphrase: string,
	newPassphrase := "",
	backupPath := "",
) -> ^AccountKeyJob {
	job := new(AccountKeyJob)
	job.accountKey, _ = common.identityPublicKeyFromHex(state.config.public_key)
	job.locked = state.config.lockedKey
	job.passphrase = strings.clone(passphrase)
	job.newPassphrase = strings.clone(newPassphrase)
	job.backupPath = strings.clone(backupPath)
	if len(backupPath) == 0 && !Config_hasPassphrase(state.config) {
		job.privateKey, _ = Config_accountPrivateKey(state.config)
	}
	job.lockedAt = Config_nextLockedAt(state.config, deviceNow())
	form := &state.passphrase
	job.parameters = form.parameters == {} ? KEY_BACKUP_ARGON2ID : form.parameters
	return job
}

State_startAccountKeyJob :: proc(state: ^State, job: ^AccountKeyJob) {
	job.wake = state.networkWake
	job.wakeData = state.networkWakeData
	state.passphrase.job = job
	job.thread = thread.create_and_start_with_data(job, accountKeyJobRun, context)
	if job.thread == nil {
		// No thread to be had: the window waits instead.
		accountKeyJobWork(job)
		sync.atomic_store(&job.done, true)
	}
}

// What the user asked for, once a job has ended: the new locked key is taken, or the account key
// used. problem is static, "" when it worked.
State_finishAccountKeyJob :: proc(
	state: ^State,
	job: ^AccountKeyJob,
) -> (
	change: DeviceChange,
	problem: string,
) {
	if job.err != .None {
		return .NotPossible, State_accountKeyErrorText(state, job.err, len(job.backupPath) > 0)
	}
	if job.newLocked != {} {
		switch State_takeLockedKey(state, job.newLocked) {
		case .Taken:
			return .Done, ""
		case .NotSaved:
			return .NotSaved, DEVICE_CHANGE_NOT_SAVED_TEXT
		case .NotNew, .Refused:
			return .NotPossible, ACCOUNT_PASSPHRASE_OTHER_TEXT
		}
	}
	change = State_useAccountKey(state, &job.privateKey, job.use, job.device, job.since)
	return change, deviceChangeText(change)
}
