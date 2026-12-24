package client

// Headless key backups (#84; docs/testing-harness.md "Key Backups"): key-export writes this
// profile's backup, key-import puts one into the profile and goes on as its account. Both do
// what Settings → Keys does (key_backup_state.odin), but derive the key on this thread: a script
// waits for the answer anyway, and the network worker keeps the sessions serviced meanwhile.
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
	deviceID:          string, // key-import: the profile's new one
}

@(private = "file")
headlessWriteKeyBackup :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	contents: ^KeyBackupContents,
	deviceID: string,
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
			deviceID = deviceID,
		},
	)
}

headlessCommandKeyExport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	path, passphrase := command.args[0], command.args[1]
	state := &harness.state
	if !keyBackupExportPathIsAllowed(path, State_profileDir(state)) {
		headlessWriteError(harness, command.name, keyBackupErrorText(.RefusedPath))
		return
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
	if err := keyBackupWriteFile(&contents, passphrase, parameters, path); err != .None {
		headlessWriteError(harness, command.name, keyBackupErrorText(err))
		return
	}
	headlessWriteKeyBackup(harness, command, &contents, "")
}

// Without a second confirmation: the script is the confirmation. The sessions of the old account
// end without a disconnected event, and the restored one's servers connect as at the start.
headlessCommandKeyImport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	path, passphrase := command.args[0], command.args[1]
	state := &harness.state
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err := keyBackupReadFile(path, passphrase, &contents)
	if err == .None {
		err = State_applyKeyBackup(state, &contents)
	}
	if err != .None {
		headlessWriteError(harness, command.name, keyBackupErrorText(err))
		return
	}
	// What the old account's sessions left for `wait` and for later lines is not the new one's.
	harness.pendingEvents = {}
	clear(&harness.connectAttempts)
	clear(&harness.owedDirectMessages)
	clear(&harness.owedRoomMessages)
	headlessWriteKeyBackup(harness, command, &contents, state.config.device_id)
	if state.networkWorker == nil {
		State_startNetwork(state) // --offline ends here
	}
	fmt.eprintln("[Info] The profile now holds the backup's account")
}
