package client

import "../common"
import "base:runtime"
import "core:fmt"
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
// - Passphrases live in the form's buffers (ui.passwordInput) while Settings → Keys is on
//   screen, and in a job until it is done with them.

KeyBackupPhase :: enum u8 {
	Idle,
	Exporting, // a job derives the key and writes the file
	Opening, // a job reads the file, derives the key and opens it
	Confirming, // an opened backup waits for the confirmation
}

KeyBackupJobKind :: enum u8 {
	Export,
	Open,
}

@(private = "file")
KeyBackupJob :: struct {
	kind:       KeyBackupJobKind,
	passphrase: string, // owned, wiped as soon as the job is done with it
	path:       string, // owned
	parameters: KeyBackupParameters, // Export
	contents:   KeyBackupContents, // owned: what Export writes, what Open read
	err:        KeyBackupError,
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
	// Servers with saved contacts that are no longer in the list, so there is no name to show.
	unlistedServers: int,
	// Messages of the account that goes are kept on this device (#85), and go with it.
	messagesKept:    bool,
}

KeyBackupConfirmation_deinit :: proc(confirmation: ^KeyBackupConfirmation) {
	KeyBackupContents_deinit(&confirmation.contents)
	for loss in confirmation.losses {
		delete(loss.account)
		delete(loss.server)
		delete(loss.address)
	}
	delete(confirmation.losses)
	confirmation^ = {}
}

// Where the section says how it went.
KeyBackupResult :: enum u8 {
	None,
	Export, // exportedPath or exportError
	Import, // importError
}

KeyBackupForm :: struct {
	phase:            KeyBackupPhase,
	job:              ^KeyBackupJob,
	// ui.passwordInput's buffers.
	exportPassphrase: [dynamic]u8,
	exportRepeat:     [dynamic]u8,
	importPassphrase: [dynamic]u8,
	importPath:       string, // owned: the chosen file
	confirmation:     KeyBackupConfirmation, // Confirming
	exportedPath:     string, // owned: where the last export went
	exportError:      string, // owned
	importError:      string, // owned
	// The keys of this account were just restored: Settings → Keys says so, with the warning
	// about the old installation (decision 3).
	restored:         bool,
	// Tests set cheaper ones; zero is KEY_BACKUP_ARGON2ID.
	parameters:       KeyBackupParameters,
	contentH:         f32, // the section's height as last drawn, for its scrollbar
	// The section shows something else now, to be read from the top (viewKeyBackup).
	scrollToTop:      bool,
	// What was just said, to be brought into view: it is at the end of a form that can be longer
	// than the window.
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
@(private = "file")
setResult :: proc(form: ^KeyBackupForm, text: ^string, value: string) {
	setText(text, value)
	form.scrollTo = .None
	if len(value) > 0 {
		form.scrollTo = text == &form.importError ? .Import : .Export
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
	case .Export:
		job.err = keyBackupWriteFile(&job.contents, job.passphrase, job.parameters, job.path)
		KeyBackupContents_deinit(&job.contents)
	case .Open:
		job.err = keyBackupReadFile(job.path, job.passphrase, &job.contents)
	}
	common.wipeAndDeleteString(&job.passphrase)
}

@(private = "file")
State_keyBackupStart :: proc(state: ^State, job: ^KeyBackupJob, phase: KeyBackupPhase) {
	job.wake = state.networkWake
	job.wakeData = state.networkWakeData
	state.keyBackup.job = job
	state.keyBackup.phase = phase
	job.thread = thread.create_and_start_with_data(job, keyBackupJobRun, context)
	if job.thread == nil {
		// No thread to be had: the window waits instead.
		keyBackupJobWork(job)
		sync.atomic_store(&job.done, true)
	}
}

@(private = "file")
keyBackupJobFree :: proc(job: ^KeyBackupJob) {
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
	}
	common.wipeAndDeleteString(&job.passphrase)
	delete(job.path)
	KeyBackupContents_deinit(&job.contents)
	free(job)
}

// ── Settings → Keys ──────────────────────────────────────────────

// Whether the section is on screen: Settings' Keys tab, or the first run's restore, which is
// the same tab without the others.
State_keyBackupShown :: proc(state: ^State) -> bool {
	return state.settingsOpen && state.settings.tab == .Keys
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
// dropped too (State_pollKeyBackup).
State_keyBackupForget :: proc(state: ^State) {
	form := &state.keyBackup
	job, phase, parameters := form.job, form.phase, form.parameters
	form.job = nil
	KeyBackupForm_deinit(form)
	form.job = job
	form.phase = job != nil ? phase : .Idle
	form.parameters = parameters
}

// Whether State_keyBackupForget has anything to do.
@(private = "file")
keyBackupFormHolds :: proc(form: KeyBackupForm) -> bool {
	return(
		cap(form.exportPassphrase) > 0 ||
		cap(form.exportRepeat) > 0 ||
		cap(form.importPassphrase) > 0 ||
		len(form.importPath) > 0 ||
		form.phase == .Confirming ||
		len(form.exportedPath) > 0 ||
		len(form.exportError) > 0 ||
		len(form.importError) > 0 ||
		form.restored \
	)
}

// The UI loop calls this once per pass. Takes a finished job's result, and wipes the passphrases
// and an opened backup once the section has left the screen, however that happened. Returns
// whether the window needs a new frame.
State_pollKeyBackup :: proc(state: ^State) -> bool {
	form := &state.keyBackup
	shown := State_keyBackupShown(state)
	if !shown && keyBackupFormHolds(form^) {
		State_keyBackupForget(state)
	}
	if form.job == nil || !sync.atomic_load(&form.job.done) {
		return false
	}
	job := form.job
	form.job = nil
	form.phase = .Idle
	defer keyBackupJobFree(job)
	if !shown {
		return true
	}
	switch job.kind {
	case .Export:
		if job.err != .None {
			setResult(form, &form.exportError, keyBackupErrorText(job.err))
			return true
		}
		setResult(form, &form.exportedPath, job.path)
		ui.wipePassword(&form.exportPassphrase)
		ui.wipePassword(&form.exportRepeat)
	case .Open:
		if job.err != .None {
			setResult(form, &form.importError, keyBackupErrorText(job.err))
			return true
		}
		ui.wipePassword(&form.importPassphrase)
		KeyBackupConfirmation_deinit(&form.confirmation)
		form.confirmation = State_keyBackupConfirmation(state, &job.contents)
		form.phase = .Confirming
		// What is lost comes first. The page is longer than a small window, and Restore… was at
		// the end of the one before.
		form.scrollToTop = true
	}
	return true
}

// ── Export ───────────────────────────────────────────────────────

KEY_BACKUP_PASSPHRASES_DIFFER_MESSAGE :: "The two passphrases are not the same."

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
	loaded := make([dynamic]^KeyStore, 0, len(state.e2ee), context.temp_allocator)
	for &server in state.e2ee {
		append(&loaded, &server.store)
	}
	failed: string
	err, failed = keyBackupCollect(contents, state.config, loaded[:], state.keyStoreDir)
	if err == .StoreUnreadable || err == .BadNames {
		return err, fmt.tprintf("%s (%s)", keyBackupErrorText(err), failed)
	}
	return err, keyBackupErrorText(err)
}

// Why the export form is not ready to ask for a file (static), or "".
State_keyBackupExportProblem :: proc(state: ^State) -> string {
	form := &state.keyBackup
	if err := keyBackupCheckPassphrase(string(form.exportPassphrase[:])); err != .None {
		return keyBackupErrorText(err)
	}
	if string(form.exportPassphrase[:]) != string(form.exportRepeat[:]) {
		return KEY_BACKUP_PASSPHRASES_DIFFER_MESSAGE
	}
	return ""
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
	setResult(form, &form.exportError, State_keyBackupExportProblem(state))
	if len(form.exportError) > 0 {
		return
	}
	if !keyBackupExportPathIsAllowed(path, State_profileDir(state)) {
		setResult(form, &form.exportError, keyBackupErrorText(.RefusedPath))
		return
	}
	job := new(KeyBackupJob)
	job.kind = .Export
	if _, message := State_collectKeyBackup(state, &job.contents); len(message) > 0 {
		setResult(form, &form.exportError, message)
		keyBackupJobFree(job)
		return
	}
	job.parameters = form.parameters == {} ? KEY_BACKUP_ARGON2ID : form.parameters
	job.passphrase = strings.clone(string(form.exportPassphrase[:]))
	job.path = strings.clone(path)
	State_keyBackupStart(state, job, .Exporting)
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
	if !State_keyBackupShown(state) {
		return
	}
	saving := answer.kind == .SaveKeyBackup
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

// Restore…: opens the chosen file with the form's passphrase. Nothing changes yet.
State_keyBackupOpen :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Idle {
		return
	}
	setResult(form, &form.importError, "")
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
	if !keyBackupProfileIsUsed(state.config, state.keyStoreDir) {
		confirmation.fresh = true
		return
	}
	identity, identityOK := common.identityPublicKeyFromHex(state.config.public_key)
	confirmation.sameAccount =
		identityOK && identity == keyBackupIdentity(&confirmation.contents)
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
		confirmation.messagesKept = profileHasMessageCache(State_profileDir(state))
	}
	return
}

// Cancel, and Export the current keys first: the opened backup goes, the chosen file stays.
State_keyBackupCancel :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Confirming {
		return
	}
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

// Goes on with the restore, once the box is ticked.
State_keyBackupConfirm :: proc(state: ^State) {
	form := &state.keyBackup
	if form.phase != .Confirming || !form.confirmation.accepted {
		return
	}
	contents := form.confirmation.contents
	form.confirmation.contents = {}
	defer KeyBackupContents_deinit(&contents)
	State_keyBackupCancel(state)
	State_keyBackupRestore(state, &contents)
}

// Imports contents and shows the outcome in Settings → Keys.
@(private = "file")
State_keyBackupRestore :: proc(state: ^State, contents: ^KeyBackupContents) {
	if err := State_applyKeyBackup(state, contents); err != .None {
		setResult(&state.keyBackup, &state.keyBackup.importError, keyBackupErrorText(err))
		return
	}
	// Not State_selectSettingsTab, which a backup without a server would leave on General:
	// the first run then goes on after the note.
	State_openSettings(state, .Keys)
	state.keyBackup.restored = true
	state.keyBackup.scrollToTop = true
}

// The directory config.json is in, borrowed from state.keyStoreDir; "" for a state that keeps
// nothing on disk.
State_profileDir :: proc(state: ^State) -> string {
	separators := "/\\" when ODIN_OS == .Windows else "/"
	end := strings.last_index_any(state.keyStoreDir, separators)
	return end > 0 ? state.keyStoreDir[:end] : ""
}

// Puts an opened backup into the profile and the client. Every session is closed first. On an
// error the profile, on disk and in memory, is the old one, and its servers connect again. On
// success state holds nothing of the old account; what was running runs again as the new one.
State_applyKeyBackup :: proc(state: ^State, contents: ^KeyBackupContents) -> KeyBackupError {
	// Its own copy: State_replaceProfile frees the string it is borrowed from.
	profileDir := strings.clone(State_profileDir(state))
	defer delete(profileDir)
	if len(profileDir) == 0 {
		return .ProfileWriteFailed
	}
	wasRunning := state.networkWorker != nil
	State_disconnectAll(state)
	// The cache may be moved away: its files are closed, and the key stores written.
	State_messageCacheStop(state)

	locked := profileLockHeldByProcess()
	next, err := keyBackupInstall(contents, state.config, profileDir, locked)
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
	return err
}

// Stops the network and ends every session, as if each server had gone. Each is due to connect
// again at once when the network starts.
@(private = "file")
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
}

// Builds state again from config, as at the start of the process, and keeps what belongs to the
// process and not to the account: how to wake the UI loop, the window's focus, the global
// push-to-talk monitor, the frame store and the texture caches the window draws from, the file
// dialogs that may still be open, the link hand-off, whether messages are cached, and what the
// harness set up. Everything else goes with State_deinit, so a field added to State is dropped
// unless it is named here. The network must be stopped. Takes keyStoreDir.
@(private = "file")
State_replaceProfile :: proc(state: ^State, config: Config, keyStoreDir: string) {
	// Both write through the frame store, which stays.
	State_voiceShutdown(state)
	State_videoPreviewStop(state)

	kept := State {
		networkWake            = state.networkWake,
		networkWakeData        = state.networkWakeData,
		persistConfig          = state.persistConfig,
		windowFocused          = state.windowFocused,
		fileDialogs            = state.fileDialogs,
		linkHandoffWatch       = state.linkHandoffWatch,
		linkHandoffPolledAt    = state.linkHandoffPolledAt,
		recordDirectNotes      = state.recordDirectNotes,
		recordMessageEditNotes = state.recordMessageEditNotes,
		recordRoomLogNotes     = state.recordRoomLogNotes,
		roomLogChanged         = state.roomLogChanged,
		recordRoomChainNotes   = state.recordRoomChainNotes,
		e2eeNowOverrideMS      = state.e2eeNowOverrideMS,
		roomChainNowOverrideMS = state.roomChainNowOverrideMS,
		roomChainForgeForwards = state.roomChainForgeForwards,
	}
	muted, deafened := state.voice.muted, state.voice.deafened
	microphone := state.voice.microphone
	globalPushToTalk := state.voice.globalPushToTalk
	engineTemplate := state.voice.engineTemplate
	recordVoiceNotes := state.voice.e2ee.recordNotes
	store := state.video.store
	recordVideoNotes, videoNow := state.video.recordNotes, state.video.nowOverrideMS
	caches := state.videoUI.caches
	parameters := state.keyBackup.parameters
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

	state.networkWake = kept.networkWake
	state.networkWakeData = kept.networkWakeData
	state.persistConfig = kept.persistConfig
	state.windowFocused = kept.windowFocused
	state.fileDialogs = kept.fileDialogs
	state.linkHandoffWatch = kept.linkHandoffWatch
	state.linkHandoffPolledAt = kept.linkHandoffPolledAt
	state.recordDirectNotes = kept.recordDirectNotes
	state.recordMessageEditNotes = kept.recordMessageEditNotes
	state.recordRoomLogNotes = kept.recordRoomLogNotes
	state.roomLogChanged = kept.roomLogChanged
	state.recordRoomChainNotes = kept.recordRoomChainNotes
	state.e2eeNowOverrideMS = kept.e2eeNowOverrideMS
	state.roomChainNowOverrideMS = kept.roomChainNowOverrideMS
	state.roomChainForgeForwards = kept.roomChainForgeForwards
	state.voice.muted, state.voice.deafened = muted, deafened
	state.voice.microphone = microphone
	state.voice.globalPushToTalk = globalPushToTalk
	State_setVoiceEngineTemplate(state, engineTemplate)
	VoiceEngineConfig_deleteStrings(&engineTemplate)
	state.voice.e2ee.recordNotes = recordVoiceNotes
	state.video.store = store
	state.video.recordNotes, state.video.nowOverrideMS = recordVideoNotes, videoNow
	state.videoUI.caches = caches
	state.keyBackup.parameters = parameters
	state.keyStoreDir = keyStoreDir
	// State_applyKeyBackup says which directory it is now.
	state.messageCacheDir = messageCacheDir
	state.messageCache.recordNotes = recordCacheNotes
}
