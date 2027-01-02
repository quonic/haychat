package client

// Headless key backups (#84; docs/testing-harness.md "Key Backups"): key-export writes this
// profile's backup, key-export-keys one without the messages (#85), key-import puts one into the
// profile and goes on as its account, key-add-messages only adds its messages. They do what
// Settings → Keys does (key_backup_state.odin), but derive the key on this thread: a script waits
// for the answer anyway, and the network worker keeps the sessions serviced meanwhile. Adding
// messages is a job as in the window, since it may wait for the servers: a key_messages event says
// when it is done, also after a key-import over the same account.
//
// The passphrase is the rest of the command's line. No JSON line ever carries it, and the copies
// of the line are wiped when it has been handled (headlessReadStdin, headlessMain).

import "../common"
import "core:fmt"

HeadlessKeyBackupJSON :: struct {
	ok:                bool,
	cmd:               string,
	path:              string,
	// The account in the backup.
	identityPublicKey: string,
	servers:           int,
	stores:            int, // key stores: servers whose contacts the backup keeps
	// Messages (#85): null without any in the backup.
	messages:          Maybe(HeadlessKeyBackupMessagesJSON),
}

HeadlessKeyBackupMessagesJSON :: struct {
	conversations: int,
	bytes:         i64,
	// key-export: conversations whose files did not open. key-import: parts that did not.
	unreadable:    int,
}

HeadlessKeyMessagesJSON :: struct {
	event:    string,
	error:    string, // Why it stopped early; what was added before stays
	messages: int, // Added
	edits:    int,
	present:  int,
	removed:  int,
	refused:  int,
	skipped:  int, // Conversations that were left out
	damaged:  bool,
	text:     string, // What Settings → Keys says
}

@(private = "file")
headlessWriteKeyBackup :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	contents: ^KeyBackupContents,
	messages: Maybe(HeadlessKeyBackupMessagesJSON),
) {
	identity := common.identityPublicKeyToHex(keyBackupIdentity(contents))
	defer delete(identity)
	headlessWriteJSON(
		harness,
		HeadlessKeyBackupJSON {
			ok = true,
			cmd = command.name,
			path = command.args[0],
			identityPublicKey = identity,
			servers = len(contents.servers),
			stores = len(contents.stores),
			messages = messages,
		},
	)
}

headlessCommandKeyExport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessKeyExport(harness, command, true)
}

headlessCommandKeyExportKeys :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessKeyExport(harness, command, false)
}

@(private = "file")
headlessKeyExport :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	withMessages: bool,
) {
	path, passphrase := command.args[0], command.args[1]
	state := &harness.state
	if !keyBackupExportPathIsAllowed(path, State_profileDir(state)) {
		headlessWriteError(harness, command.name, keyBackupErrorText(.RefusedPath))
		return
	}
	if !Config_hasPassphrase(state.config) {
		// As in the window: the account's first file gives it its passphrase.
		problem := keyBackupErrorText(keyBackupCheckPassphrase(passphrase))
		if len(problem) == 0 {
			problem = headlessUseAccountKey(harness, .Protect, newPassphrase = passphrase)
		}
		if len(problem) > 0 {
			headlessWriteError(harness, command.name, problem)
			return
		}
	}
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	if _, message := State_collectKeyBackup(state, &contents); len(message) > 0 {
		headlessWriteError(harness, command.name, message)
		return
	}
	parameters := state.keyBackup.parameters
	if parameters == {} {
		parameters = KEY_BACKUP_ARGON2ID
	}
	export: KeyBackupMessageExport
	if withMessages {
		export.worker = State_messageCacheWorker(state)
	}
	messages := &export if export.worker != nil else nil
	err := keyBackupWriteFile(&contents, passphrase, parameters, path, messages)
	if err != .None {
		headlessWriteError(harness, command.name, State_accountKeyErrorText(state, err, false))
		return
	}
	State_noteKeyBackup(state, path, contents.lockedKey)
	written: Maybe(HeadlessKeyBackupMessagesJSON)
	if export.conversations + export.skipped > 0 {
		written = HeadlessKeyBackupMessagesJSON{export.conversations, export.bytes, export.skipped}
	}
	headlessWriteKeyBackup(harness, command, &contents, written)
}

// Reads the backup at path, and its messages once. device-passphrase has the account's passphrase
// for a file that has another one.
@(private = "file")
headlessReadKeyBackup :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	contents: ^KeyBackupContents,
) -> (
	messages: Maybe(HeadlessKeyBackupMessagesJSON),
	err: KeyBackupError,
) {
	keyBackupReadFile(command.args[0], command.args[1], contents) or_return
	accountErr := keyBackupOpenAccountKey(contents, harness.accountPassphrase)
	common.wipeAndDeleteString(&harness.accountPassphrase)
	if accountErr != .None {
		return nil, accountErr
	}
	if !contents.messages.present {
		return nil, .None
	}
	keyBackupCheckMessages(&contents.messages, nil) or_return
	summary := contents.messages.summary
	return HeadlessKeyBackupMessagesJSON {
			summary.conversations,
			summary.bytes,
			summary.damaged + int(summary.isCut),
		},
		.None
}

// Only adds the messages this profile lacks; a key_messages event follows.
headlessCommandKeyAddMessages :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	state := &harness.state
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	messages, err := headlessReadKeyBackup(harness, command, &contents)
	if err == .None {
		confirmation := State_keyBackupConfirmation(state, &contents)
		defer KeyBackupConfirmation_deinit(&confirmation)
		contents = confirmation.contents
		confirmation.contents = {}
		if !confirmation.sameAccount {
			err = .OtherAccount
		} else if state.keyBackup.job != nil {
			err = .Busy
		} else {
			err = State_keyBackupStartAdd(state, &contents)
		}
	}
	if err != .None {
		headlessWriteError(harness, command.name, keyBackupErrorText(err))
		return
	}
	headlessWriteKeyBackup(harness, command, &contents, messages)
}

// Goes on with a job that adds messages, and says what became of it.
headlessPollKeyBackup :: proc(harness: ^HeadlessHarness) {
	State_pollKeyBackup(&harness.state)
	added := &harness.state.keyBackup.added
	if !added.isDone {
		return
	}
	skipped := 0
	for count in added.result.skipped {
		skipped += count
	}
	headlessWriteJSON(
		harness,
		HeadlessKeyMessagesJSON {
			event = HEADLESS_EVENT_NAMES[.KeyMessages],
			error = keyBackupErrorText(added.err),
			messages = added.result.messages,
			edits = added.result.edits,
			present = added.result.present,
			removed = added.result.removed,
			refused = added.result.refused,
			skipped = skipped,
			damaged = added.result.isDamaged,
			text = keyBackupAddedText(added^),
		},
	)
	added^ = {}
	headlessRecordEvent(harness, .KeyMessages)
}

// Without a second confirmation: the script is the confirmation. The sessions of the old account
// end without a disconnected event, and the restored one's servers connect as at the start.
//
// The computer that wrote the backup stays a device of the account, or is removed with
// key-import-gone and key-import-lost, as the user would say in the window (#86).
headlessCommandKeyImport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessKeyImport(harness, command, {})
}

headlessCommandKeyImportGone :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	headlessKeyImport(harness, command, {writerIsGone = true})
}

headlessCommandKeyImportLost :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	headlessKeyImport(harness, command, {writerIsLost = true})
}

@(private = "file")
headlessKeyImport :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	devices: KeyBackupDevices,
) {
	state := &harness.state
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	messages, err := headlessReadKeyBackup(harness, command, &contents)
	devices := devices
	if devices.writerIsLost {
		devices.since = keyBackupLostSince(contents)
	}
	if err == .None {
		err = State_importKeyBackup(state, &contents, devices)
	}
	if err != .None {
		headlessWriteError(harness, command.name, keyBackupErrorText(err))
		return
	}
	headlessForgetAccount(harness)
	headlessWriteKeyBackup(harness, command, &contents, messages)
	if state.networkWorker == nil {
		State_startNetwork(state) // --offline ends here
	}
	fmt.eprintln("[Info] The profile now holds the backup's account")
}

// What the old account's sessions left for `wait` and for later lines is not the new one's.
headlessForgetAccount :: proc(harness: ^HeadlessHarness) {
	harness.pendingEvents = {}
	clear(&harness.connectAttempts)
	clear(&harness.owedDirectMessages)
	clear(&harness.owedRoomMessages)
}
