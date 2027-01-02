package client

import "../common"
import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "ui"
import SDL "vendor:sdl3"

// Key backups in the running client (#84): Settings → Keys, the first-run screen's restore, and
// what the harness's key-export and key-import share with them. key_backup.odin has the file,
// key_backup_profile.odin the profile on disk.
//
// - Deriving the key from the passphrase takes 0.1 to 1.2 s and 64 MiB (key_backup.odin), so
//   the window runs it on its own thread (KeyBackupJob), one job at a time, and takes the result
//   in State_pollKeyBackup. The job owns copies of everything it reads, so nothing it does
//   touches State.
// - An opened backup stops at Confirming, which shows the servers HayChat will connect to with it
//   and, in a profile that has been in use, what is lost (KeyBackupConfirmation).
//   State_keyBackupConfirm goes on once the user has accepted that, in a step of its own.
// - State_applyKeyBackup puts an opened backup into the profile and the client: every session
//   ends, the disk changes (keyBackupInstall), and State is built again from the new config.
//   Nothing of the old account can be forgotten that way: State_deinit frees, and wipes, every
//   field there is, and only what belongs to the process is carried over (State_replaceProfile).
// - The messages in a backup (#85) are written and read by the job as well, which can take a
//   while: it says how far it is, and can be stopped (KeyBackupProgress). For another account's
//   the job stages them before State_applyKeyBackup. For this profile's own account they are
//   added to what is here (message_cache_import.odin), instead of a restore or after one, and
//   that job goes on when Settings are closed.
// - Passphrases live in the form's buffers (ui.passwordInput) while Settings → Keys is on
//   screen, and in a job until it is done with them.

KeyBackupPhase :: enum u8 {
	Idle,
	Exporting, // a job derives the key and writes the file
	Opening, // a job reads the file, derives the key and opens it
	Unlocking, // an opened backup waits for the passphrase of the account key in it
	Confirming, // an opened backup waits for the confirmation
	Staging, // the restore is confirmed, and a job writes the backup's messages next to cache
	Adding, // a job adds the backup's messages to the cache
}

KeyBackupJobKind :: enum u8 {
	Lock, // Before the first Export: the account gets the passphrase of the file
	Export,
	Open,
	Unlock, // After Open, when the account key in the file has another passphrase
	Stage,
	Add,
}

@(private = "file")
KeyBackupJob :: struct {
	kind:       KeyBackupJobKind,
	passphrase: string, // owned, wiped as soon as the job is done with it
	path:       string, // owned
	parameters: KeyBackupParameters, // Export
	account:    ^AccountKeyJob, // Lock, owned
	noMessages: bool, // Lock: for the Export that follows
	// Export before this computer gets a new account: what takes it off this one's list
	// (newAccountSignRemoval). Owned.
	leaves:     bool,
	removal:    string,
	// owned: what Export writes, what Open read and Stage goes on with; Add needs its messages
	contents:   KeyBackupContents,
	devices:    KeyBackupDevices, // Stage
	err:        KeyBackupError,
	progress:   KeyBackupProgress,
	// Export with messages, Stage and Add: whose files they read or write.
	worker:     ^MessageCacheWorker,
	export:     KeyBackupMessageExport,
	// Stage and Add: where the backup's messages are written, and its random part. The directory
	// goes with the job, unless an import took it over. Both owned.
	directory:  string,
	importID:   string,
	add:        MessageCacheImport,
	thread:     ^thread.Thread,
	done:       bool, // atomic, set last
	wake:       NetworkWorkerEventQueuedProc,
	wakeData:   rawptr,
}

// An account that an import takes away from this profile.
KeyBackupLoss :: struct {
	account: string, // owned: its name on that server
	server:  string, // owned: the server's name in the list
	address: string, // owned: host, and port unless it is the default
}

// Is the computer this backup came from still in use? Neither answer is preselected.
KeyBackupWriterAnswer :: enum u8 {
	None,
	Gone, // No, it is gone
	InUse, // Yes, keep both
}

// What the confirmation shows, and the opened backup it is about.
KeyBackupConfirmation :: struct {
	contents:        KeyBackupContents, // owned
	// Nobody has used this profile, so nothing is lost.
	fresh:           bool,
	// The box above the button that goes on is ticked. The button does nothing before, so no
	// number of clicks in one place, and no key held down, gets through the page: ticking and
	// going on are two places, and neither moves (viewKeyBackupConfirmation).
	accepted:        bool,
	// The backup holds this profile's own account: no account is lost, but contacts and marks
	// go back to what they were when the backup was made.
	sameAccount:     bool,
	losses:          [dynamic]KeyBackupLoss,
	// This computer is one of the account's already. A restore would only make another one of it,
	// so there is only "Only add the messages this computer lacks" (#86).
	isActive:        bool,
	// The computer that wrote the backup is on the account's list, so the user says whether it is
	// still in use.
	asksWriter:      bool,
	writer:          KeyBackupWriterAnswer,
	removal:         DeviceRemoval, // Gone: what became of it
	// The account is on five computers, as far as the backup and this profile know, and the user
	// says which one this one takes the place of. known has the computers.
	isFull:          bool,
	removed:         Maybe(common.DevicePublicKeyBytes),
	known:           common.KnownDeviceLists,
	// How long ago the backup was made, in seconds, when a restore depends on that.
	age:             i64,
	// Servers with saved contacts that are no longer in the list, so there is no name to show.
	unlistedServers: int,
	// Messages of the account that goes are kept on this device (#85), and go with it.
	messagesKept:    bool,
	// The backup's messages cannot be kept here (StorageKeyUnusable): it is asked again whether to
	// restore the rest.
	withoutMessages: bool,
}

// What the last Add job did.
KeyBackupAdded :: struct {
	isDone: bool,
	isSeen: bool, // It was in view, and is dropped with the rest of the section
	err:    KeyBackupError,
	result: MessageCacheImportResult,
}

// What the page after a restore says of the backup.
KeyBackupRestored :: struct {
	madeAt:       i64, // Unix seconds
	hasMessages:  bool,
	// The computer that wrote it is not used any more, and is going to be removed.
	writerIsGone: bool,
	// Or it was lost and is locked out by now. The page about that comes next.
	lost:         Maybe(common.DevicePublicKeyBytes),
}

KeyBackupConfirmation_deinit :: proc(confirmation: ^KeyBackupConfirmation) {
	KeyBackupContents_deinit(&confirmation.contents)
	for loss in confirmation.losses {
		delete(loss.account)
		delete(loss.server)
		delete(loss.address)
	}
	delete(confirmation.losses)
	delete(confirmation.removal.day)
	common.KnownDeviceLists_deinit(&confirmation.known)
	confirmation^ = {}
}

// Where the section says how it went.
KeyBackupResult :: enum u8 {
	None,
	Export, // exportedPath or exportError
	Import, // importError
	Confirmed, // where the page begins: added, or importError with confirmedFailed
}

KeyBackupForm :: struct {
	phase:            KeyBackupPhase,
	job:              ^KeyBackupJob,
	// ui.passwordInput's buffers.
	exportPassphrase: [dynamic]u8,
	exportRepeat:     [dynamic]u8,
	importPassphrase: [dynamic]u8,
	importPath:       string, // owned: the chosen file
	confirmation:     KeyBackupConfirmation, // Confirming, and in Unlocking its contents
	// How many confirmations there were: each is a question of its own (viewKeyBackupConfirmation).
	asked:            int,
	// exportPassphrase has words that HayChat suggested, and they are on screen.
	suggested:        bool,
	// Without the messages of this device: the box was unticked.
	leaveOutMessages: bool,
	exportedPath:     string, // owned: where the last export went
	exportedSkipped:  int, // conversations that did not read, and are not in it
	exportError:      string, // owned
	importError:      string, // owned
	// importError is about what the user confirmed: it is shown at the top of the section, where
	// the page is after the confirmation.
	confirmedFailed:  bool,
	// The keys of this account were just restored: Settings → Keys says so, with the warning
	// about the old installation (decision 3).
	restored:         bool,
	restoredFrom:     KeyBackupRestored,
	added:            KeyBackupAdded,
	// The user scrolled away from the line that says how far adding is, or never saw it.
	addingOutOfView:  bool,
	// Tests set cheaper ones; zero is KEY_BACKUP_ARGON2ID.
	parameters:       KeyBackupParameters,
	addPatience:      time.Duration, // MessageCacheImport.patience
	contentH:         f32, // the section's height as last drawn, for its scrollbar
	// The section shows something else now, to be read from the top (viewKeyBackup).
	scrollToTop:      bool,
	// What was just said, to be brought into view once: the section can be longer than the window.
	scrollTo:         KeyBackupResult,
}

// Waits for a running job, so nothing of it outlives State.
KeyBackupForm_deinit :: proc(form: ^KeyBackupForm) {
	if form.job != nil {
		keyBackupJobFree(form.job)
	}
	ui.wipePassword(&form.exportPassphrase)
	ui.wipePassword(&form.exportRepeat)
	ui.wipePassword(&form.importPassphrase)
	delete(form.exportPassphrase)
	delete(form.exportRepeat)
	delete(form.importPassphrase)
	delete(form.importPath)
	KeyBackupConfirmation_deinit(&form.confirmation)
	delete(form.exportedPath)
	delete(form.exportError)
	delete(form.importError)
	form^ = {}
}

@(private = "file")
setText :: proc(text: ^string, value: string) {
	delete(text^)
	text^ = strings.clone(value)
}

// Says value in text, one of the form's results, and has it shown. "" takes back what was said.
// What was confirmed says it in another place (State_keyBackupConfirmedFailed).
@(private = "file")
setResult :: proc(form: ^KeyBackupForm, text: ^string, value: string) {
	setText(text, value)
	isImport := text == &form.importError
	if isImport {
		form.confirmedFailed = false
	}
	form.scrollTo = .None
	if len(value) > 0 {
		form.scrollTo = isImport ? .Import : .Export
	}
}

// ── The job ──────────────────────────────────────────────────────

@(private = "file")
keyBackupJobRun :: proc(data: rawptr) {
	job := (^KeyBackupJob)(data)
	common.setThreadName("hc-keybackup")
	// As in ClientNetworkWorker_run: a thread started with an explicit context leaves its temp
	// allocator to us.
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
	keyBackupJobWork(job)
	wake, wakeData := job.wake, job.wakeData
	sync.atomic_store(&job.done, true)
	// The UI thread joins this one before it frees the job, so waking it last is safe.
	if wake != nil {
		wake(wakeData)
	}
}

@(private = "file")
keyBackupJobWork :: proc(job: ^KeyBackupJob) {
	switch job.kind {
	case .Lock:
		accountKeyJobWork(job.account)
		job.err = job.account.err
		return // The passphrase is needed once more
	case .Export:
		job.export.worker = job.worker
		job.err = keyBackupWriteFile(
			&job.contents,
			job.passphrase,
			job.parameters,
			job.path,
			&job.export if job.worker != nil else nil,
			&job.progress,
		)
		if job.leaves && job.err == .None {
			job.removal = newAccountSignRemoval(job.contents)
		}
		KeyBackupContents_deinit(&job.contents)
	case .Open:
		job.err = keyBackupReadFile(job.path, job.passphrase, &job.contents)
		if job.err == .None && job.contents.messages.present {
			job.err = keyBackupCheckMessages(&job.contents.messages, &job.progress)
		}
	case .Unlock:
		job.err = keyBackupOpenAccountKey(&job.contents, job.passphrase)
	case .Stage:
		job.err = keyBackupJobStage(job)
	case .Add:
		job.err = MessageCacheImport_run(&job.add)
	}
	common.wipeAndDeleteString(&job.passphrase)
}

@(private = "file")
keyBackupJobStage :: proc(job: ^KeyBackupJob) -> KeyBackupError {
	storageKey, ok := MessageCacheWorker_storageKey(job.worker, make = true)
	defer crypto.zero_explicit(&storageKey, size_of(storageKey))
	if !ok {
		return .StorageKeyUnusable
	}
	staged := keyBackupStageMessages(
		&job.contents.messages,
		job.directory,
		storageKey,
		&job.progress,
	) or_return
	// The user confirmed what was found before, and this takes the place of what is here.
	if keyBackupMessagesAreFewer(staged, job.contents.messages.summary) {
		return .BackupChanged
	}
	return .None
}

@(private = "file")
State_keyBackupStart :: proc(state: ^State, job: ^KeyBackupJob, phase: KeyBackupPhase) {
	job.wake = state.networkWake
	job.wakeData = state.networkWakeData
	state.keyBackup.job = job
	state.keyBackup.phase = phase
	job.thread = thread.create_and_start_with_data(job, keyBackupJobRun, context)
	if job.thread == nil {
		if job.kind == .Add {
			// It would wait for this thread.
			job.err = .NoThread
		} else {
			// No thread to be had: the window waits instead.
			keyBackupJobWork(job)
		}
		sync.atomic_store(&job.done, true)
	}
}

// A new job of kind with messages, in a directory of its own (keyBackupStagedCachePath); nil
// when messages cannot be kept here. contents is what the job takes, when it is not nil.
@(private = "file")
State_keyBackupNewStagingJob :: proc(
	state: ^State,
	kind: KeyBackupJobKind,
	contents: ^KeyBackupContents,
) -> (
	job: ^KeyBackupJob,
	err: KeyBackupError,
) {
	profileDir := State_profileDir(state)
	worker := State_messageCacheWorker(state)
	if worker == nil || len(profileDir) == 0 {
		return nil, .ProfileWriteFailed
	}
	importID, ok := newRandomName()
	if !ok {
		return nil, .NoRandomness
	}
	job = new(KeyBackupJob)
	job.kind = kind
	job.worker = worker
	job.importID = importID
	job.directory = keyBackupStagedCachePath(profileDir, importID)
	job.contents = contents^
	contents^ = {}
	return job, .None
}

@(private = "file")
keyBackupJobStop :: proc(job: ^KeyBackupJob) {
	sync.atomic_store(&job.progress.cancelled, true)
}

@(private = "file")
keyBackupJobJoin :: proc(job: ^KeyBackupJob) {
	// An export goes on to its end: whoever asked for a backup and then quits has one.
	if job.kind != .Export && job.kind != .Lock {
		keyBackupJobStop(job)
	}
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
		job.thread = nil
	}
}

@(private = "file")
keyBackupJobFree :: proc(job: ^KeyBackupJob) {
	keyBackupJobJoin(job)
	if len(job.directory) > 0 && os.exists(job.directory) {
		os.remove_all(job.directory)
	}
	common.wipeAndDeleteString(&job.passphrase)
	if job.account != nil {
		accountKeyJobFree(job.account)
	}
	delete(job.path)
	delete(job.directory)
	delete(job.importID)
	delete(job.removal)
	MessageCacheImport_deinit(&job.add)
	KeyBackupContents_deinit(&job.contents)
	free(job)
}

// The message cache's worker is about to end (State_messageCacheStop): a job that uses it ends
// first. Its result is still taken by State_pollKeyBackup.
State_keyBackupLeaveWorker :: proc(state: ^State) {
	if job := state.keyBackup.job; job != nil && job.worker != nil {
		keyBackupJobJoin(job)
		job.worker = nil
	}
}

// Stop, next to a running job's progress.
State_keyBackupStop :: proc(state: ^State) {
	if job := state.keyBackup.job; job != nil {
		keyBackupJobStop(job)
	}
}

// How far the running job is, in percent; -1 while nobody knows.
State_keyBackupPercent :: proc(state: ^State) -> int {
	job := state.keyBackup.job
	if job == nil {
		return -1
	}
	total := sync.atomic_load(&job.progress.total)
	if total <= 0 {
		return -1
	}
	return int(clamp(sync.atomic_load(&job.progress.done) * 100 / total, 0, 100))
}

// ── Settings → Keys ──────────────────────────────────────────────

// Whether the section is on screen: Settings' Keys tab, or the first run's restore, which is
// the same tab without the others. Add a computer… (Settings → Devices), and the backup before this
// computer gets a new account, are its export with other words around it.
State_keyBackupShown :: proc(state: ^State) -> bool {
	return state.settingsOpen && (state.settings.tab == .Keys || State_exportsInDevices(state))
}

State_exportsInDevices :: proc(state: ^State) -> bool {
	return(
		state.settingsOpen &&
		state.settings.tab == .Devices &&
		(state.devices.page == .Add || state.devices.page == .NewAccountBackup) \
	)
}

// Shows the section from the first-run screen, which has no tabs, and the way back.
State_openKeyRestore :: proc(state: ^State) {
	state.settings.tab = .Keys
}

State_closeKeyRestore :: proc(state: ^State) {
	state.settings.tab = .General
	State_keyBackupForget(state)
}

// Drops what the section holds, except a running job, which ends by itself. Its result is then
// dropped too (State_pollKeyBackup), but an export is finished, and messages go on being added:
// what became of that waits for the next time the section is on screen.
State_keyBackupForget :: proc(state: ^State) {
	form := &state.keyBackup
	kept := KeyBackupForm {
		job         = form.job,
		phase       = form.job != nil ? form.phase : .Idle,
		asked       = form.asked,
		added       = form.added.isSeen ? {} : form.added,
		parameters  = form.parameters,
		addPatience = form.addPatience,
	}
	form.job = nil
	KeyBackupForm_deinit(form)
	form^ = kept
	if job := form.job; job != nil && (job.kind == .Open || job.kind == .Stage) {
		keyBackupJobStop(job)
	}
}

// Whether State_keyBackupForget has anything to do.
@(private = "file")
keyBackupFormHolds :: proc(form: KeyBackupForm) -> bool {
	return(
		cap(form.exportPassphrase) > 0 ||
		cap(form.exportRepeat) > 0 ||
		cap(form.importPassphrase) > 0 ||
		form.suggested ||
		len(form.importPath) > 0 ||
		form.phase == .Confirming ||
		form.phase == .Unlocking ||
		len(form.exportedPath) > 0 ||
		len(form.exportError) > 0 ||
		len(form.importError) > 0 ||
		form.leaveOutMessages ||
		form.added.isSeen ||
		form.restored \
	)
}

// The UI loop calls this once per pass. Takes a finished job's result, answers one that asks what
// this computer knows, and wipes the passphrases and an opened backup once the section has left
// the screen, however that happened. Returns whether the window needs a new frame.
State_pollKeyBackup :: proc(state: ^State) -> bool {
	form := &state.keyBackup
	shown := State_keyBackupShown(state)
	if !shown {
		if keyBackupFormHolds(form^) {
			State_keyBackupForget(state)
		}
		// What became of adding, if nobody saw it, is in view the next time.
		form.addingOutOfView = false
		if form.added.isDone && !form.added.isSeen {
			form.scrollTo = .Confirmed
		}
	}
	if form.job == nil {
		return false
	}
	if !sync.atomic_load(&form.job.done) {
		if form.job.kind == .Add {
			State_messageCacheImportAnswer(state, &form.job.add)
		}
		return false
	}
	job := form.job
	form.job = nil
	form.phase = .Idle
	defer keyBackupJobFree(job)
	if job.kind == .Add {
		form.added = {
			isDone = true,
			err    = job.err,
			result = job.add.result,
		}
		// Adding takes its time, and the rest of the section can be used meanwhile. Whoever is
		// not looking at how far it is goes on reading: the result waits, unseen.
		if !form.addingOutOfView {
			form.scrollTo = .Confirmed
		}
		// The cache's worker did not write them, so nothing else says that the sizes changed.
		State_storageFilesChanged(state)
		return true
	}
	if job.kind == .Lock {
		// Also for whoever has left the page: both are done, or neither.
		State_keyBackupLocked(state, job)
		return true
	}
	if job.kind == .Export && job.err == .None {
		State_noteKeyBackup(state, job.path, job.contents.lockedKey)
	}
	if !shown {
		return true
	}
	// The job looks for Stop only between two pieces, and may have been past the last one, or done:
	// nothing is in the profile yet, so Stop still holds.
	if (job.kind == .Open || job.kind == .Stage) && keyBackupIsCancelled(&job.progress) {
		job.err = .Cancelled
	}
	switch job.kind {
	case .Lock:
	case .Export:
		if job.err != .None {
			// One that does not open the account key is not the account's.
			setResult(form, &form.exportError, State_accountKeyErrorText(state, job.err, false))
			return true
		}
		if job.leaves && state.devices.page == .NewAccountBackup {
			State_newAccountBackedUp(state, job.path, job.export.skipped, &job.removal)
		}
		setResult(form, &form.exportedPath, job.path)
		form.exportedSkipped = job.export.skipped
		ui.wipePassword(&form.exportPassphrase)
		ui.wipePassword(&form.exportRepeat)
		form.suggested = false
	case .Open:
		if job.err != .None {
			setResult(form, &form.importError, keyBackupErrorText(job.err))
			return true
		}
		ui.wipePassword(&form.importPassphrase)
		if job.contents.identityPrivateKey == {} {
			State_keyBackupAskAccount(state, &job.contents)
			return true
		}
		State_keyBackupAsk(state, &job.contents)
	case .Unlock:
		ui.wipePassword(&form.importPassphrase)
		if job.err != .None {
			State_keyBackupAskAccount(state, &job.contents)
			setResult(form, &form.importError, accountKeyErrorText(job.err, false))
			return true
		}
		State_keyBackupAsk(state, &job.contents)
	case .Stage:
		#partial switch job.err {
		case .None:
			State_keyBackupFinishStage(state, job)
		case .StorageKeyUnusable:
			// The profile refuses the backup's messages, not its keys: whoever has only this
			// backup needs a way to the account.
			State_keyBackupAsk(state, &job.contents, withoutMessages = true)
			State_keyBackupAnswerAgain(state, job.devices)
		case:
			State_keyBackupConfirmedFailed(state, job.err)
		}
	case .Add:
	}
	return true
}

// The file is open, but the account key in it has another passphrase. Takes contents.
@(private = "file")
State_keyBackupAskAccount :: proc(state: ^State, contents: ^KeyBackupContents) {
	form := &state.keyBackup
	KeyBackupConfirmation_deinit(&form.confirmation)
	form.confirmation.contents = contents^
	contents^ = {}
	form.phase = .Unlocking
	form.scrollToTop = true
}

// That passphrase was typed.
State_keyBackupUnlock :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Unlocking {
		return
	}
	setResult(form, &form.importError, "")
	job := new(KeyBackupJob)
	job.kind = .Unlock
	job.passphrase = strings.clone(string(form.importPassphrase[:]))
	job.contents = form.confirmation.contents
	form.confirmation.contents = {}
	State_keyBackupStart(state, job, .Opening)
}

// Opens the confirmation. Takes contents.
@(private = "file")
State_keyBackupAsk :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
	withoutMessages := false,
) {
	form := &state.keyBackup
	KeyBackupConfirmation_deinit(&form.confirmation)
	form.confirmation = State_keyBackupConfirmation(state, contents)
	form.confirmation.withoutMessages = withoutMessages
	form.asked += 1
	form.phase = .Confirming
	// What is lost comes first. The page is longer than a small window, and Restore… was at the
	// end of the one before.
	form.scrollToTop = true
}

// Installs what a Stage job wrote. State_applyKeyBackup deletes it itself when it fails, and may
// be using it where it is when it does not (keyStoreDirForProfile).
@(private = "file")
State_keyBackupFinishStage :: proc(state: ^State, job: ^KeyBackupJob) {
	delete(job.directory)
	job.directory = ""
	State_keyBackupRestore(state, &job.contents, job.devices, job.importID)
}

// What the last Add job did, for the user (temp-allocated).
keyBackupAddedText :: proc(added: KeyBackupAdded) -> string {
	reason := keyBackupErrorText(added.err)
	#partial switch added.err {
	case .None:
		return messageCacheImportText(added.result)
	case .ProfileWriteFailed:
		reason = "The messages could not be saved."
	case .ReadFailed:
		reason = "The backup could not be read."
	}
	if added.result.messages + added.result.edits == 0 {
		return reason
	}
	return fmt.tprintf("%s %s", reason, messageCacheImportText(added.result))
}

// ── Export ───────────────────────────────────────────────────────

KEY_BACKUP_PASSPHRASES_DIFFER_MESSAGE :: "The two passphrases are not the same."
ACCOUNT_KEY_MISSING_EXPORT_TEXT ::
	"The file account.dat in HayChat's folder is missing or damaged, and your account's key was " +
	"in it. Settings → Devices says what you can do."

// Everything a backup of this profile holds, as it is now. contents must be empty; on an error
// it is empty again and message (temp-allocated) says why.
State_collectKeyBackup :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
) -> (
	err: KeyBackupError,
	message: string,
) {
	// Every store the client did not load is read from the disk.
	State_waitForKeyStores(state)
	// But one that could not be written there, of a server that was removed, from here.
	stores := make([dynamic]^KeyStore, context.temp_allocator)
	append(&stores, ..State_keyStores(state))
	unsaved := make([]KeyStore, len(state.unsavedKeyStores), context.temp_allocator)
	defer for &store in unsaved {
		KeyStore_deinit(&store)
	}
	for write, index in state.unsavedKeyStores {
		if State_hasKeyStoreOf(state, write.serverKey) {
			continue
		}
		unsaved[index] = keyStoreParse(write.data, write.serverKey)
		append(&stores, &unsaved[index])
	}
	failed: string
	err, failed = keyBackupCollect(contents, state.config, stores[:], state.keyStoreDir)
	if err == .StoreUnreadable || err == .BadNames {
		return err, fmt.tprintf("%s (%s)", keyBackupErrorText(err), failed)
	}
	return err, keyBackupErrorText(err)
}

@(private = "file")
State_hasKeyStoreOf :: proc(state: ^State, serverKey: common.IdentityPublicKeyBytes) -> bool {
	for server in state.e2ee {
		if server.store.loaded && server.store.serverPublicKey == serverKey {
			return true
		}
	}
	return false
}

// Other words: a passphrase that HayChat suggests, for the user to write down and type once.
// Only for the first one: an account with a passphrase uses that.
State_keyBackupSuggest :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Idle || Config_hasPassphrase(state.config) {
		return
	}
	suggestPassphrase(&form.exportPassphrase)
	ui.wipePassword(&form.exportRepeat)
	form.suggested = true
	setResult(form, &form.exportError, "")
}

// Choose my own: the user types both.
State_keyBackupOwnPassphrase :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	ui.wipePassword(&form.exportPassphrase)
	ui.wipePassword(&form.exportRepeat)
	form.suggested = false
	setResult(form, &form.exportError, "")
}

// Why the export form is not ready to ask for a file (static), or "".
State_keyBackupExportProblem :: proc(state: ^State) -> string {
	form := &state.keyBackup
	if !Config_hasPassphrase(state.config) {
		if refusal := State_newPassphraseRefusal(state); len(refusal) > 0 {
			return refusal
		}
		fresh, repeat := form.exportPassphrase[:], form.exportRepeat[:]
		return newPassphraseProblem(fresh, repeat, form.suggested)
	}
	if State_accountKeyIsMissing(state) {
		return ACCOUNT_KEY_MISSING_EXPORT_TEXT
	}
	return len(form.exportPassphrase) == 0 ? "Type your account's passphrase first." : ""
}

// Export…, once the form is ready: shows why it is not, else asks where to save. window is nil
// in tests.
State_requestKeyBackupExport :: proc(state: ^State, window: ^SDL.Window) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	setResult(form, &form.exportedPath, "")
	setResult(form, &form.exportError, State_keyBackupExportProblem(state))
	if len(form.exportError) > 0 {
		return
	}
	dialogs := State_fileDialogs(state)
	if path, ok := FileDialogQueue_takeNextSavePath(dialogs); ok {
		defer delete(path)
		State_keyBackupExportTo(state, path)
		return
	}
	reason := fileDialogShowSave(
		dialogs,
		window,
		{},
		keyBackupSuggestedName(time.now()),
		.SaveKeyBackup,
	)
	setResult(form, &form.exportError, reason)
}

// The profile remembers the file (Config.key_backups), and that its passphrase, the account's, was
// known.
State_noteKeyBackup :: proc(state: ^State, path: string, locked: LockedAccountKey) {
	state.config.passphrase_try_after = e2eeNowUnix() + ACCOUNT_PASSPHRASE_TRY_SECONDS
	Config_noteKeyBackup(&state.config, path, deviceNow(), LockedAccountKey_lockedAt(locked))
	State_saveConfig(state)
}

// "haychat-keys-2026-12-24.hckeys", temp-allocated.
keyBackupSuggestedName :: proc(now: time.Time) -> string {
	year, month, day := time.date(now)
	return fmt.tprintf("haychat-keys-%04d-%02d-%02d.hckeys", year, int(month), day)
}

// Starts writing the backup to path with the form's passphrase, which is checked again: the
// form may have changed behind the file dialog.
State_keyBackupExportTo :: proc(state: ^State, path: string) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	setResult(form, &form.exportedPath, "")
	form.exportedSkipped = 0
	setResult(form, &form.exportError, State_keyBackupExportProblem(state))
	if len(form.exportError) > 0 {
		return
	}
	if !keyBackupExportPathIsAllowed(path, State_profileDir(state)) {
		setResult(form, &form.exportError, keyBackupErrorText(.RefusedPath))
		return
	}
	job := new(KeyBackupJob)
	job.passphrase = strings.clone(string(form.exportPassphrase[:]))
	job.path = strings.clone(path)
	job.parameters = form.parameters == {} ? KEY_BACKUP_ARGON2ID : form.parameters
	// The page before a new account has no box for it: that file is all that is left of them.
	job.noMessages = form.leaveOutMessages && state.devices.page != .NewAccountBackup
	if Config_hasPassphrase(state.config) {
		State_keyBackupExport(state, job)
		return
	}
	// One passphrase for the account and its files (key_backup.odin).
	job.kind = .Lock
	job.account = State_newAccountKeyJob(state, "", job.passphrase)
	job.account.parameters = job.parameters
	State_keyBackupStart(state, job, .Exporting)
}

// Writes the file at job.path, with the account's passphrase. Takes job.
@(private = "file")
State_keyBackupExport :: proc(state: ^State, job: ^KeyBackupJob) {
	job.kind = .Export
	job.leaves = state.devices.page == .NewAccountBackup
	if _, message := State_collectKeyBackup(state, &job.contents); len(message) > 0 {
		setResult(&state.keyBackup, &state.keyBackup.exportError, message)
		keyBackupJobFree(job)
		return
	}
	if !job.noMessages {
		job.worker = State_messageCacheWorker(state)
	}
	State_keyBackupStart(state, job, .Exporting)
}

// The account key is locked: the profile takes that, and then the file is written.
@(private = "file")
State_keyBackupLocked :: proc(state: ^State, locked: ^KeyBackupJob) {
	form := &state.keyBackup
	if locked.err != .None {
		setResult(form, &form.exportError, State_accountKeyErrorText(state, locked.err, false))
		return
	}
	// If another computer was faster, its passphrase counts, and the export says so.
	if State_takeLockedKey(state, locked.account.newLocked) == .NotSaved {
		setResult(form, &form.exportError, DEVICE_CHANGE_NOT_SAVED_TEXT)
		return
	}
	job := new(KeyBackupJob)
	job.passphrase, locked.passphrase = locked.passphrase, ""
	job.path, locked.path = locked.path, ""
	job.parameters = locked.parameters
	job.noMessages = locked.noMessages
	State_keyBackupExport(state, job)
}

// How many bytes of messages an export would take along; 0 without any, or before the sizes are
// known (State_messageCacheRequestUsage).
State_keyBackupMessageBytes :: proc(state: ^State) -> (bytes: i64) {
	for usage in state.messageCache.usage {
		bytes += usage.bytes
	}
	return
}

// ── Import ───────────────────────────────────────────────────────

// Choose file…: the answer goes to State_keyBackupChoose. window is nil in tests.
State_requestKeyBackupFile :: proc(state: ^State, window: ^SDL.Window) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	reason := fileDialogShowOpen(State_fileDialogs(state), window, {}, .OpenKeyBackup)
	setResult(form, &form.importError, reason)
}

// The file to restore from was picked, or dropped on the window.
State_keyBackupChoose :: proc(state: ^State, path: string) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	setText(&form.importPath, path)
	setResult(form, &form.importError, "")
}

// A key backup dialog closed, or automation picked a file for the section on screen.
State_keyBackupDialogAnswered :: proc(state: ^State, answer: ^FileDialogAnswer) {
	form := &state.keyBackup
	saving := answer.kind == .SaveKeyBackup
	if !saving && State_passphraseChoosesBackup(state) {
		if len(answer.error) > 0 {
			state.passphrase.problem = "The file dialog could not open."
		} else if len(answer.paths) > 0 {
			State_passphraseChooseBackup(state, answer.paths[0])
		}
		return
	}
	if !State_keyBackupShown(state) {
		return
	}
	if len(answer.error) > 0 {
		reason := fmt.tprintf("The file dialog could not open: %s", answer.error)
		setResult(form, saving ? &form.exportError : &form.importError, reason)
		return
	}
	if len(answer.paths) == 0 {
		return // cancelled
	}
	if saving {
		State_keyBackupExportTo(state, answer.paths[0])
	} else {
		State_keyBackupChoose(state, answer.paths[0])
	}
}

// What was confirmed did not work.
@(private = "file")
State_keyBackupConfirmedFailed :: proc(state: ^State, err: KeyBackupError) {
	form := &state.keyBackup
	setText(&form.importError, keyBackupErrorText(err))
	form.confirmedFailed = true
	form.scrollTo = .Confirmed
}

// Restore…: opens the chosen file with the form's passphrase. Nothing changes yet.
State_keyBackupOpen :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	setResult(form, &form.importError, "")
	form.added = {}
	if len(form.importPath) == 0 {
		setResult(form, &form.importError, "Choose the backup file first.")
		return
	}
	// One that is too short cannot have made a backup, so there is nothing to wait for.
	if err := keyBackupCheckPassphrase(string(form.importPassphrase[:])); err != .None {
		setResult(form, &form.importError, keyBackupErrorText(err))
		return
	}
	job := new(KeyBackupJob)
	job.kind = .Open
	job.passphrase = strings.clone(string(form.importPassphrase[:]))
	job.path = strings.clone(form.importPath)
	State_keyBackupStart(state, job, .Opening)
}

// What importing contents^ would do. Takes contents^ (it is cleared).
State_keyBackupConfirmation :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
) -> (
	confirmation: KeyBackupConfirmation,
) {
	confirmation.contents = contents^
	contents^ = {}
	State_waitForKeyStores(state)
	hasMessages := profileHasMessageCache(State_profileDir(state))
	if !hasMessages && !keyBackupProfileIsUsed(state.config, state.keyStoreDir) {
		confirmation.fresh = true
		State_keyBackupConfirmDevices(state, &confirmation)
		return
	}
	confirmation.sameAccount = keyBackupIsSameAccount(&confirmation.contents, state.config)
	State_keyBackupConfirmDevices(state, &confirmation)
	listed := make([dynamic]string, 0, len(state.config.servers), context.temp_allocator)
	for server in state.config.servers {
		if len(server.pinned_server_public_key) == 0 {
			continue // never reached, so no account there
		}
		append(&listed, server.pinned_server_fingerprint)
		if confirmation.sameAccount {
			continue
		}
		// The name the server knows, which an admin may have set, else the one it was given.
		account := Server_displayName(server, state.config)
		if index := State_serverConnectionIndex(state^, server.id); index >= 0 {
			if nickname := state.serverConnections[index].nickname; len(nickname) > 0 {
				account = nickname
			}
		}
		append(
			&confirmation.losses,
			KeyBackupLoss {
				account = strings.clone(account),
				server = strings.clone(server.name),
				address = serverLabel(server.host, server.port),
			},
		)
	}
	if !confirmation.sameAccount {
		confirmation.unlistedServers = keyBackupUnlistedStores(state.keyStoreDir, listed[:])
		confirmation.messagesKept = hasMessages
	}
	return
}

// What the restore asks about the account's computers.
@(private = "file")
State_keyBackupConfirmDevices :: proc(state: ^State, confirmation: ^KeyBackupConfirmation) {
	contents := &confirmation.contents
	confirmation.isActive =
		confirmation.sameAccount && State_ownDeviceStanding(state) == .Active
	// What this profile knows of its own account comes first: it may know better which computer
	// has the account key's place (common.KnownDeviceLists.successor).
	if confirmation.sameAccount {
		confirmation.known, _ = Config_deviceLists(state.config)
	} else {
		confirmation.known = common.KnownDeviceLists_init(contents.accountKey)
	}
	known := &confirmation.known
	for list in contents.deviceLists {
		common.KnownDeviceLists_learn(known, list)
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	active := common.activeDevices(known.accountKey, known.devices[:], &buffer)
	confirmation.isFull = len(active) >= common.DEVICES_ACTIVE_MAX
	// An account without a list is on the computer whose key is the account key.
	confirmation.asksWriter = len(known.devices) == 0
	writer := common.KnownDeviceLists_currentDevice(known, contents.device)
	for device in active {
		confirmation.asksWriter ||= device.deviceKey == writer
	}
	confirmation.asksWriter &&= !confirmation.isActive
	if !confirmation.isActive {
		confirmation.age = max(0, time.time_to_unix(time.now()) - contents.createdAt)
	}
}

// The computers that this one can take the place of, oldest first. The one that wrote the backup is
// not among them, since the user just said that it is in use. In the front of buffer.
KeyBackupConfirmation_replaceable :: proc(
	confirmation: ^KeyBackupConfirmation,
	buffer: ^[common.DEVICES_ACTIVE_MAX]common.DeviceEntry,
) -> []common.DeviceEntry {
	known := &confirmation.known
	devices := common.activeDevices(known.accountKey, known.devices[:], buffer)
	writer := common.KnownDeviceLists_currentDevice(known, confirmation.contents.device)
	count := 0
	for device in devices {
		if !confirmation.asksWriter || device.deviceKey != writer {
			devices[count] = device
			count += 1
		}
	}
	slice.sort_by(devices[:count], proc(a, b: common.DeviceEntry) -> bool {
		return a.addedAt < b.addedAt
	})
	return devices[:count]
}

// What the user calls a computer of the backup's account, there or here. Temporary or static.
State_keyBackupDeviceTitle :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
	deviceKey: common.DevicePublicKeyBytes,
) -> string {
	if title := State_deviceTitle(state, deviceKey); title != DEVICE_WITHOUT_NAME {
		return title
	}
	for device in contents.devices {
		if device.deviceKey == deviceKey && len(device.name) > 0 {
			return common.nameInText(device.name)
		}
	}
	return DEVICE_WITHOUT_NAME
}

// Which computer the file came from, as well as that can be told: the user may have had several
// since, and it is not always the last one. Temporary.
State_keyBackupWriterText :: proc(
	state: ^State,
	confirmation: ^KeyBackupConfirmation,
) -> string {
	contents, known := &confirmation.contents, &confirmation.known
	writer := common.KnownDeviceLists_currentDevice(known, contents.device)
	title := State_keyBackupDeviceTitle(state, contents, contents.device)
	if title == DEVICE_WITHOUT_NAME {
		title = State_keyBackupDeviceTitle(state, contents, writer)
	}
	made := localDayText(contents.createdAt)
	isNamed := title != DEVICE_WITHOUT_NAME
	is := isNamed ? fmt.tprintf("It is %s", title) : "It has no name"
	added := messageDeviceDate(common.KnownDeviceLists_deviceKnownSince(known, writer))
	if len(added) == 0 {
		return fmt.tprintf("%s. The file was made on %s.", is, made)
	}
	joined := isNamed ? ", added" : " and was added"
	return fmt.tprintf("%s%s on %s. The file was made on %s.", is, joined, added, made)
}

// "5 weeks", for a file that is older than a day; "" for one that is not. Temporary or static.
keyBackupAgeText :: proc(age: i64) -> string {
	days := age / DEVICE_DAY_SECONDS
	switch {
	case days < 1:
		return ""
	case days == 1:
		return "1 day"
	case days < 14:
		return fmt.tprintf("%d days", days)
	case days < 9 * 7:
		return fmt.tprintf("%d weeks", days / 7)
	case days < 2 * 365:
		return fmt.tprintf("%d months", days / 30)
	}
	return fmt.tprintf("%d years", days / 365)
}

// Whether the user has to say which computer this one takes the place of.
keyBackupNeedsRoom :: proc(confirmation: KeyBackupConfirmation) -> bool {
	return confirmation.isFull && confirmation.writer != .Gone && !confirmation.isActive
}

// Whether the restore can go on: the box is ticked, and there is an answer to every question.
keyBackupIsAnswered :: proc(confirmation: KeyBackupConfirmation) -> bool {
	return(
		confirmation.accepted &&
		!confirmation.isActive &&
		(!confirmation.asksWriter || confirmation.writer != .None) &&
		(confirmation.writer != .Gone || keyBackupWriterIsExplained(confirmation)) &&
		(!keyBackupNeedsRoom(confirmation) || confirmation.removed != nil) \
	)
}

// Whether the user has said what became of the computer that is gone, and since when.
@(private = "file")
keyBackupWriterIsExplained :: proc(confirmation: KeyBackupConfirmation) -> bool {
	_, problem := DeviceRemoval_since(confirmation.removal)
	return confirmation.removal.why != .Unanswered && len(problem) == 0
}

// From when on somebody else may have had the computer that wrote the backup, if the user does not
// know: right after they wrote this file on it. What is in the file counts then, like everything
// else that is restored from it.
keyBackupLostSince :: proc(contents: KeyBackupContents) -> u64 {
	madeAt := contents.createdAt
	return madeAt > 0 && madeAt < e2eeNowUnix() ? u64(madeAt) + 1 : 0
}

// Is the computer this backup came from still in use?
State_keyBackupAnswerWriter :: proc(state: ^State, answer: KeyBackupWriterAnswer) {
	form := &state.keyBackup
	if form.phase != .Confirming || !form.confirmation.asksWriter {
		return
	}
	form.confirmation.writer = answer
	form.confirmation.removed = nil
	DeviceRemoval_begin(&form.confirmation.removal, .Unanswered)
}

// What was said about the computers before stays said when the rest is asked again.
@(private = "file")
State_keyBackupAnswerAgain :: proc(state: ^State, devices: KeyBackupDevices) {
	isGone := devices.writerIsGone || devices.writerIsLost
	State_keyBackupAnswerWriter(state, isGone ? .Gone : .InUse)
	confirmation := &state.keyBackup.confirmation
	if isGone {
		DeviceRemoval_begin(&confirmation.removal, devices.writerIsLost ? .Lost : .Unused)
		if devices.since != keyBackupLostSince(confirmation.contents) {
			DeviceRemoval_setDay(&confirmation.removal, devices.since)
		}
	}
	if deviceKey, isRemoved := devices.removed.?; isRemoved {
		State_keyBackupChooseRemoved(state, deviceKey)
	}
}

// Which one do you not use any more?
State_keyBackupChooseRemoved :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) {
	if form := &state.keyBackup; form.phase == .Confirming {
		form.confirmation.removed = deviceKey
	}
}

// Cancel, and Export the current keys first: the opened backup goes, the chosen file stays.
State_keyBackupCancel :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Confirming && form.phase != .Unlocking {
		return
	}
	if form.phase == .Unlocking {
		ui.wipePassword(&form.importPassphrase)
	}
	setResult(form, &form.importError, "")
	KeyBackupConfirmation_deinit(&form.confirmation)
	form.phase = .Idle
}

// The box was clicked.
State_keyBackupToggleAccepted :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase == .Confirming {
		form.confirmation.accepted = !form.confirmation.accepted
	}
}

// Goes on with the restore, once the box is ticked and the questions have answers.
State_keyBackupConfirm :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Confirming || !keyBackupIsAnswered(form.confirmation) {
		return
	}
	// Everything that was typed and answered stays, for the next try.
	setResult(form, &form.importError, "")
	if err := State_keyBackupCheckOwnFiles(state, &form.confirmation.contents); err != .None {
		setResult(form, &form.importError, keyBackupErrorText(err))
		return
	}
	devices: KeyBackupDevices
	if form.confirmation.writer == .Gone {
		removal := form.confirmation.removal
		devices.writerIsLost = removal.why == .Lost
		devices.writerIsGone = !devices.writerIsLost
		devices.since, _ = DeviceRemoval_since(removal)
		if devices.writerIsLost && !removal.isDay {
			devices.since = keyBackupLostSince(form.confirmation.contents)
		}
	}
	if keyBackupNeedsRoom(form.confirmation) {
		devices.removed = form.confirmation.removed
	}
	contents := form.confirmation.contents
	form.confirmation.contents = {}
	defer KeyBackupContents_deinit(&contents)
	if form.confirmation.withoutMessages {
		KeyBackupMessages_drop(&contents.messages)
	}
	State_keyBackupCancel(state)
	form.scrollToTop = true // another page: what comes of it is said where that begins
	if !State_keyBackupStages(state, &contents) {
		State_keyBackupRestore(state, &contents, devices)
		return
	}
	job, jobErr := State_keyBackupNewStagingJob(state, .Stage, &contents)
	if jobErr != .None {
		State_keyBackupConfirmedFailed(state, jobErr)
		return
	}
	job.devices = devices
	State_keyBackupStart(state, job, .Staging)
}

// Only add the messages this computer lacks: nothing else of the backup is used.
State_keyBackupAddOnly :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Confirming || !keyBackupCanAdd(form.confirmation) {
		return
	}
	messages: KeyBackupContents
	messages.messages = form.confirmation.contents.messages
	form.confirmation.contents.messages = {}
	defer KeyBackupContents_deinit(&messages)
	State_keyBackupCancel(state)
	form.scrollToTop = true
	if err := State_keyBackupStartAdd(state, &messages); err != .None {
		State_keyBackupConfirmedFailed(state, err)
	}
}

keyBackupCanAdd :: proc(confirmation: KeyBackupConfirmation) -> bool {
	return confirmation.sameAccount && confirmation.contents.messages.present
}

// Whether the messages in contents come into the profile together with its keys. The profile's
// own account keeps the messages it has, and gets the backup's afterwards, one by one.
@(private = "file")
State_keyBackupStages :: proc(state: ^State, contents: ^KeyBackupContents) -> bool {
	return(
		contents.messages.present &&
		len(state.messageCacheDir) > 0 &&
		!keyBackupIsSameAccount(contents, state.config) \
	)
}

// Starts adding the messages in contents, and takes them.
State_keyBackupStartAdd :: proc(state: ^State, contents: ^KeyBackupContents) -> KeyBackupError {
	taken: KeyBackupContents
	taken.messages = contents.messages
	contents.messages = {}
	defer KeyBackupContents_deinit(&taken)
	if !taken.messages.present {
		return .NoMessages
	}
	job := State_keyBackupNewStagingJob(state, .Add, &taken) or_return
	job.add = {
		worker    = job.worker,
		messages  = &job.contents.messages,
		directory = job.directory,
		progress  = &job.progress,
		wake      = state.networkWake,
		wakeData  = state.networkWakeData,
		patience  = state.keyBackup.addPatience,
	}
	state.keyBackup.added = {}
	state.keyBackup.addingOutOfView = false
	State_keyBackupStart(state, job, .Adding)
	return .None
}

// Imports contents and shows the outcome in Settings → Keys. importID names its messages, when
// they are staged.
@(private = "file")
State_keyBackupRestore :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
	devices: KeyBackupDevices,
	importID := "",
) {
	restoredFrom := KeyBackupRestored {
		madeAt       = contents.createdAt,
		hasMessages  = contents.messages.present,
		writerIsGone = devices.writerIsGone,
	}
	writer := contents.device
	err := State_applyKeyBackup(state, contents, importID, devices)
	if err != .None {
		State_keyBackupConfirmedFailed(state, err)
		return
	}
	// Not State_selectSettingsTab, which a backup without a server would leave on General:
	// the first run then goes on after the note.
	State_openSettings(state, .Keys)
	if devices.writerIsLost {
		restoredFrom.lost = Config_currentDevice(state.config, writer)
	}
	state.keyBackup.restored = true
	state.keyBackup.restoredFrom = restoredFrom
	state.keyBackup.scrollToTop = true
}

// The same without a window (headless_key_backup.odin): stages the messages on this thread.
// contents keeps everything but its messages.
State_importKeyBackup :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
	devices := KeyBackupDevices{},
) -> KeyBackupError {
	if state.keyBackup.job != nil {
		return .Busy
	}
	if !State_keyBackupStages(state, contents) {
		return State_applyKeyBackup(state, contents, "", devices)
	}
	job := State_keyBackupNewStagingJob(state, .Stage, contents) or_return
	defer {
		contents^ = job.contents
		job.contents = {}
		keyBackupJobFree(job)
	}
	keyBackupJobStage(job) or_return
	delete(job.directory)
	job.directory = ""
	return State_applyKeyBackup(state, &job.contents, job.importID, devices)
}

// The directory config.json is in, borrowed from state.keyStoreDir; "" for a state that keeps
// nothing on disk.
State_profileDir :: proc(state: ^State) -> string {
	separators := "/\\" when ODIN_OS == .Windows else "/"
	end := strings.last_index_any(state.keyStoreDir, separators)
	return end > 0 ? state.keyStoreDir[:end] : ""
}

// An error while a restore of contents cannot have all that this computer learned since the backup:
// it reads that from the profile's files (keyBackupKeepLearned). Waits only for a moment.
@(private = "file")
State_keyBackupCheckOwnFiles :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
) -> KeyBackupError {
	keyBackupCheckOwnFiles(contents, state.config, State_profileDir(state)) or_return
	return State_keyBackupSaveStores(state, contents)
}

// Writes the key stores whose files lack something that is in memory, before a restore of contents
// over the same account reads them. On Windows a program that has such a file open can let others
// read it and not replace it (#452). Then the file looks fine, and the client's last save failed.
//
// What failed is known (State.unsavedKeyStores) and is written first. The stores are compared as
// well, for what changed and was not saved yet. A file that is held and lacks nothing is no reason
// to stop.
//
// When the list has a server twice, its two stores have one file, and that counts as it is, with
// the last write that failed (keyBackupStoreIsShared): nobody can tell here which of the two knows
// more, and writing either could take away what the other one wrote.
@(private = "file")
State_keyBackupSaveStores :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
) -> KeyBackupError {
	if !keyBackupIsSameAccount(contents, state.config) {
		return .None
	}
	// The worker writes none after this, so none of an older state comes over these.
	State_waitForKeyStores(state)
	if !State_writeUnsavedKeyStores(state) {
		return .ProfileFileUnsaved
	}
	stores := State_keyStores(state)
	for store, index in stores {
		if !store.loaded ||
		   !store.writable ||
		   keyBackupStoreIsShared(stores, index) ||
		   KeyStore_isOnDisk(store^) {
			continue
		}
		if ok, reason := State_writeKeyStoreNow(state, store, {.Flush, .Patient}); !ok {
			fmt.println("[Warning] Nothing was restored:", reason, store.path)
			return .ProfileFileUnsaved
		}
	}
	return .None
}

// The key stores that the client has in memory, also those that are not loaded. Borrowed, until the
// next server is added, in the temporary allocator.
@(private = "file")
State_keyStores :: proc(state: ^State) -> []^KeyStore {
	stores := make([]^KeyStore, len(state.e2ee), context.temp_allocator)
	for &server, index in state.e2ee {
		stores[index] = &server.store
	}
	return stores
}

// Puts an opened backup into the profile and the client. Every session is closed first. On an
// error the profile, on disk and in memory, is the old one, and its servers connect again. On
// success state holds nothing of the old account; what was running runs again as the new one.
//
// importID names the backup's messages when they are staged (keyBackupInstall). Otherwise the
// messages of a backup of this very account are added to the ones here by a job that starts now,
// checked one by one like all others: the profile's own stay whatever the backup says.
//
// devices is what the user said about the account's computers. A computer that is one of them
// already is left as it is (AlreadyActive).
State_applyKeyBackup :: proc(
	state: ^State,
	contents: ^KeyBackupContents,
	importID := "",
	devices := KeyBackupDevices{},
) -> KeyBackupError {
	if keyBackupIsSameAccount(contents, state.config) &&
	   State_ownDeviceStanding(state) == .Active {
		return .AlreadyActive
	}
	// Its own copy: State_replaceProfile frees the string it is borrowed from.
	profileDir := strings.clone(State_profileDir(state))
	defer delete(profileDir)
	if len(profileDir) == 0 {
		return .ProfileWriteFailed
	}
	// Before the sessions end. Each file is looked at again when it is read.
	State_keyBackupCheckOwnFiles(state, contents) or_return
	if keyBackupIsSameAccount(contents, state.config) && !State_lookForLockedKey(state) {
		return .ProfileWriteFailed
	}
	wasRunning := state.networkWorker != nil
	State_disconnectAll(state)
	// The cache may be moved away: its files are closed, and the key stores written.
	State_messageCacheStop(state)

	locked := profileLockHeldByProcess()
	addsMessages :=
		contents.messages.present &&
		len(state.messageCacheDir) > 0 &&
		!State_keyBackupStages(state, contents)
	next: Config
	// Again, for what the end of the sessions changed.
	err := State_keyBackupSaveStores(state, contents)
	if err == .None {
		next, err = keyBackupInstall(
			contents,
			state.config,
			profileDir,
			locked,
			importID,
			devices,
		)
	}
	if err == .None {
		defer Config_deinit(&next)
		// Usually the same directory again (keyStoreDirForProfile).
		State_replaceProfile(state, next, keyStoreDirForProfile(profileDir, next))
	}
	if len(state.messageCacheDir) > 0 {
		delete(state.messageCacheDir)
		state.messageCacheDir = messageCacheDirForProfile(profileDir, state.config)
	}
	if wasRunning {
		State_startNetwork(state, state.networkWake, state.networkWakeData)
	}
	State_voiceResumeAfterReconfigure(state)
	if err == .None && addsMessages {
		if addErr := State_keyBackupStartAdd(state, contents); addErr != .None {
			state.keyBackup.added = {
				isDone = true,
				err    = addErr,
			}
			state.keyBackup.scrollTo = .Confirmed
		}
	}
	return err
}

// Stops the network and ends every session, as if each server had gone. Each is due to connect
// again at once when the network starts.
State_disconnectAll :: proc(state: ^State) {
	State_stopNetwork(state)
	for &transport in state.serverTransports {
		ClientServerTransport_requestConnect(&transport, {})
		index := State_serverConnectionIndex(state^, transport.serverID)
		if index < 0 || state.serverConnections[index].status == .Failed {
			continue
		}
		event := ClientTransportRuntimeEvent {
			kind     = .Disconnected,
			serverID = transport.serverID,
		}
		defer ClientTransportRuntimeEvent_deinit(&event)
		State_connectionLost(state, &event)
	}
	// The caller may put other key stores in their place.
	State_e2eeSaveDueStores(state)
}

// Builds state again from config, as at the start of the process, and keeps what belongs to the
// process and not to the account: how to wake the UI loop, the window's focus, the global
// push-to-talk monitor, the frame store and the texture caches the window draws from, the file
// dialogs that may still be open, the link hand-off, whether messages are cached, and what the
// harness set up. Everything else goes with State_deinit, so a field added to State is dropped
// unless it is named here. The network must be stopped. Takes keyStoreDir.
State_replaceProfile :: proc(state: ^State, config: Config, keyStoreDir: string) {
	// Their files were replaced, or are about to be deleted.
	State_forgetUnsavedKeyStores(state)
	// Both write through the frame store, which stays.
	State_voiceShutdown(state)
	State_videoPreviewStop(state)

	process := state.process
	muted, deafened := state.voice.muted, state.voice.deafened
	microphone := state.voice.microphone
	globalPushToTalk := state.voice.globalPushToTalk
	engineTemplate := state.voice.engineTemplate
	recordVoiceNotes := state.voice.e2ee.recordNotes
	store := state.video.store
	recordVideoNotes, videoNow := state.video.recordNotes, state.video.nowOverrideMS
	caches := state.videoUI.caches
	parameters, addPatience := state.keyBackup.parameters, state.keyBackup.addPatience
	accountParameters := state.passphrase.parameters
	messageCacheDir, recordCacheNotes := state.messageCacheDir, state.messageCache.recordNotes
	// What moves over must not be freed.
	state.fileDialogs = nil
	state.linkHandoffWatch = false
	state.voice.globalPushToTalk = nil
	state.voice.microphone = {}
	state.voice.engineTemplate = {}
	state.video.store = nil
	state.videoUI.caches = nil
	state.messageCacheDir = ""

	State_deinit(state)
	state^ = State_initFromConfig(config)

	state.process = process
	state.voice.muted, state.voice.deafened = muted, deafened
	state.voice.microphone = microphone
	state.voice.globalPushToTalk = globalPushToTalk
	State_setVoiceEngineTemplate(state, engineTemplate)
	VoiceEngineConfig_deleteStrings(&engineTemplate)
	state.voice.e2ee.recordNotes = recordVoiceNotes
	state.video.store = store
	state.video.recordNotes, state.video.nowOverrideMS = recordVideoNotes, videoNow
	state.videoUI.caches = caches
	state.keyBackup.parameters, state.keyBackup.addPatience = parameters, addPatience
	state.passphrase.parameters = accountParameters
	state.keyStoreDir = keyStoreDir
	// State_applyKeyBackup says which directory it is now.
	state.messageCacheDir = messageCacheDir
	state.messageCache.recordNotes = recordCacheNotes
}
