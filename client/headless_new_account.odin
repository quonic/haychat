package client

// Headless new account (#468; docs/testing-harness.md "New Account"): new-account does what Make a
// new account… in Settings → Devices does (new_account.odin). It takes a moment, because the
// servers hear first that this computer leaves the old account, so an event says what came of it.

import "core:fmt"

HeadlessNewAccountJSON :: struct {
	event:             string,
	error:             string, // Why there is no new account, or ""
	// The account that the profile has now.
	identityPublicKey: string,
	// The old account's other computers may still have this one on their list.
	isStillListed:     bool,
}

// Without a second confirmation, and without a backup: the script is the confirmation.
headlessCommandNewAccount :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	if State_newAccountIsBusy(state) {
		headlessWriteError(harness, command.name, "a new account is being made")
		return
	}
	State_openDevices(state)
	State_askNewAccount(state)
	form := &state.newAccount
	clear(&form.name)
	append(&form.name, command.args[0])
	form.accepted = true
	State_confirmNewAccount(state)
	if len(form.problem) > 0 {
		headlessWriteError(harness, command.name, form.problem)
		State_closeSettings(state)
		return
	}
	headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
}

// Goes on with it, and says what became of it.
headlessPollNewAccount :: proc(harness: ^HeadlessHarness) {
	state := &harness.state
	wasBusy := State_newAccountIsBusy(state)
	State_pollNewAccount(state)
	if !wasBusy || State_newAccountIsBusy(state) {
		return
	}
	made := state.newAccount.made
	if made.err == .None {
		headlessForgetAccount(harness)
	}
	headlessWriteJSON(
		harness,
		HeadlessNewAccountJSON {
			event = HEADLESS_EVENT_NAMES[.NewAccount],
			error = keyBackupErrorText(made.err),
			identityPublicKey = state.config.public_key,
			isStillListed = made.isStillListed,
		},
	)
	headlessRecordEvent(harness, .NewAccount)
	State_closeSettings(state)
	if made.err == .None && state.networkWorker == nil {
		State_startNetwork(state) // --offline ends here
	}
	fmt.eprintln("[Info] The profile has a new account:", made.err == .None)
}
