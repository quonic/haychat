package client

import "../common"
import "core:fmt"
import "ui"

// The pages of Settings → Devices about the account's passphrase (#86 MD6), and its part of the
// list. What they say and do is in passphrase_window.odin.
//
// Widget IDs, for the UI script: passphrase-protect, passphrase-try, passphrase-files and
// passphrase-not-mine (view_offered_key.odin) in the list; passphrase-current, passphrase-new,
// passphrase-repeat, passphrase-other-words, passphrase-own, passphrase-forgotten,
// passphrase-choose, passphrase-confirm and passphrase-cancel on the pages;
// passphrase-files-deleted and passphrase-files-back.

ACCOUNT_PASSPHRASE_INTRO ::
	"Your account is a key that is on each of your computers. Without a passphrase, whoever " +
	"steals one of them has your account for good. HayChat asks for the passphrase only when you " +
	"add or remove a computer and when you write a key backup."
ACCOUNT_PASSPHRASE_RESET_NOTE :: "Nobody can reset it."
ACCOUNT_PASSPHRASE_OWN_NOTE ::
	"At least 12 characters. Whoever steals one of your computers can try passphrases for years. " +
	"Five random words hold, a name with a year does not."
ACCOUNT_PASSPHRASE_CHANGE_NOTE ::
	"Your other computers ask you once whether it was you, and then use the new one. On a computer " +
	"that was stolen " +
	"before, and in older key backups, the old passphrase goes on opening your account."
ACCOUNT_PASSPHRASE_FORGOTTEN_NOTE ::
	"Nobody can reset it. But a key backup that you made with another passphrase still opens your " +
	"account with that one, and then you can set a new passphrase here."
ACCOUNT_KEY_MISSING_NOTE ::
	"The file account.dat in HayChat's folder is missing or damaged, and your account's key was " +
	"in it. If you have another computer, it gives the key back when both are running. A key " +
	"backup has it too. The passphrase that you set here can be the one you have."
ACCOUNT_PASSPHRASE_WITHOUT_BACKUP_NOTE ::
	"Without such a file you can go on using your account on the computers that it is on. It can " +
	"no longer add or remove any."
ACCOUNT_REMOVAL_WITHOUT_BACKUP_NOTE ::
	"A key backup that you made with another passphrase still opens your account with that one. " +
	"Without such a file nobody can remove a computer. If it was stolen, make a new account, and " +
	"ask an admin to ban this one."
ACCOUNT_PASSPHRASE_PENDING_NOTE ::
	"Your account has a passphrase. The key that is still on this computer without one is deleted " +
	"as soon as HayChat has signed in to a server."
// A passphrase that was set on another computer, and State_newPassphraseRefusal.
ACCOUNT_PASSPHRASE_STUCK_NOTE ::
	"Your account has a passphrase, but its key stays on this computer without one. This computer " +
	"would need a key of its own, and your account has had 64 of them, which is as many as it can " +
	"have. If you can do without this computer, remove it on another one and delete HayChat's " +
	"folder here."

PassphraseAction :: enum u8 {
	None,
	Confirm,
	OtherWords,
	Own,
	Forgotten,
	NotForgotten,
	Choose,
	Back,
}

// ── In the list of the computers ─────────────────────────────────

PassphraseListAction :: enum u8 {
	None,
	Protect,
	Try,
	Files,
	NotMine,
}

viewPassphraseSection :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	action: PassphraseListAction,
) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	hasPassphrase := Config_hasPassphrase(state.config)
	serverSettingsLabel(ctx, column, "Your account's passphrase")
	note := ACCOUNT_PASSPHRASE_INTRO
	color := theme.fgMuted
	if State_accountKeyIsMissing(state) {
		note, color = ACCOUNT_KEY_MISSING_TEXT, theme.warning
	} else if hasPassphrase && !Config_isLocked(state.config) {
		note = ACCOUNT_PASSPHRASE_PENDING_NOTE
		if len(State_newPassphraseRefusal(state)) > 0 {
			note, color = ACCOUNT_PASSPHRASE_STUCK_NOTE, theme.warning
		}
	} else if hasPassphrase {
		note =
			"HayChat asks for it when you add or remove a computer, and when you write a key " +
			"backup. " +
			ACCOUNT_PASSPHRASE_RESET_NOTE
	}
	serverSettingsWrapped(ctx, column, note, color)
	_ = ui.cutTop(column, labelGap * 2)
	if viewOfferedKeyNote(state, ctx, column) {
		action = .NotMine
	}
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	protectID := ui.idOf("passphrase-protect")
	if !hasPassphrase {
		if serverSettingsButton(ctx, &row, protectID, "Protect this account…", .Primary) {
			action = .Protect
		}
		return
	}
	if State_accountKeyIsMissing(state) {
		if serverSettingsButton(ctx, &row, protectID, "Choose a key backup…", .Primary) {
			action = .Protect
		}
		return
	}
	if serverSettingsButton(ctx, &row, protectID, "Change it…", .Plain) {
		action = .Protect
	}
	if serverSettingsButton(ctx, &row, ui.idOf("passphrase-try"), "Try it…", .Plain) {
		action = .Try
	}
	if len(State_olderKeyBackups(state)) > 0 || len(State_oldConfigWithKey(state)) > 0 {
		if serverSettingsButton(ctx, &row, ui.idOf("passphrase-files"), "Old files…", .Plain) {
			action = .Files
		}
	}
	return
}

// ── The two pages ────────────────────────────────────────────────

// DevicesPage.Protect and DevicesPage.Passphrase. Returns whether the page is done with.
viewAccountPassphrase :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	back: bool,
) {
	form := &state.passphrase
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	isNew := state.devices.page == .Protect
	title, about := passphrasePageText(state)
	titleH := ui.wrappedTextHeight(ctx, title, column.w, .Bold)
	ui.wrappedLabel(ctx, ui.cutTop(column, titleH), title, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	serverSettingsWrapped(ctx, column, about, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)

	if len(state.devices.problem) > 0 {
		// Of what the user did before HayChat came to this page by itself.
		serverSettingsWrapped(ctx, column, state.devices.problem, theme.danger)
		_ = ui.cutTop(column, sectionGap)
	} else if len(state.devices.done) > 0 {
		serverSettingsWrapped(ctx, column, state.devices.done, theme.success)
		_ = ui.cutTop(column, sectionGap)
	}
	action := PassphraseAction.None
	entered := false
	if Config_hasPassphrase(state.config) {
		label := isNew ? "Your passphrase now" : "Your passphrase"
		action, entered = viewPassphraseOfNow(state, ctx, column, label)
	}
	if isNew {
		choice, repeated := viewNewPassphrase(
			ctx,
			column,
			{
				fresh = &form.fresh,
				repeat = &form.repeat,
				suggested = form.suggested,
				heading = Config_hasPassphrase(state.config) ? "The new one" : "Your passphrase",
				freshID = ui.idOf("passphrase-new"),
				repeatID = ui.idOf("passphrase-repeat"),
				otherID = ui.idOf("passphrase-other-words"),
				ownID = ui.idOf("passphrase-own"),
			},
		)
		entered |= repeated
		if choice != .None {
			action = choice == .OtherWords ? .OtherWords : .Own
		}
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, ACCOUNT_PASSPHRASE_RESET_NOTE, theme.warning)
		_ = ui.cutTop(column, sectionGap)
	}

	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	style := form.job != nil ? ServerSettingsButtonStyle.Plain : .Primary
	button := passphraseButtonText(state)
	confirmID := ui.idOf("passphrase-confirm")
	if serverSettingsButton(ctx, &row, confirmID, button, style) || entered {
		action = .Confirm
	}
	if form.job != nil {
		ui.label(ctx, row, "One moment…", theme.fgMuted)
	} else if serverSettingsButton(ctx, &row, ui.idOf("passphrase-cancel"), "Cancel", .Plain) {
		action = .Back
	}
	if len(form.problem) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
	}

	if action == .Confirm {
		State_passphraseConfirm(state)
	}
	runPassphraseAction(state, ctx, action)
	return action == .Back
}

// The passphrase of now under label, or a key backup and the passphrase that this one opens with.
// entered is Enter in the field. The caller does what action says once the page is drawn.
viewPassphraseOfNow :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	label: string,
) -> (
	action: PassphraseAction,
	entered: bool,
) {
	form := &state.passphrase
	if form.fromBackup {
		action = viewPassphraseBackup(state, ctx, column)
	}
	entered = keysPassphrase(
		ctx,
		column,
		ui.idOf("passphrase-current"),
		form.fromBackup ? "The passphrase of that file" : label,
		&form.current,
	)
	if !State_accountKeyIsMissing(state) {
		if forgotten := viewPassphraseForgotten(ctx, column, form.fromBackup);
		   forgotten != .None {
			action = forgotten
		}
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	return
}

// What a click on a page with a passphrase does, except for its button and the way back.
runPassphraseAction :: proc(state: ^State, ctx: ^ui.Context, action: PassphraseAction) {
	switch action {
	case .None:
		return
	case .Confirm, .Back:
	case .OtherWords:
		State_passphraseSuggest(state)
	case .Own:
		State_passphraseOwn(state)
	case .Forgotten:
		State_passphraseForgotten(state, true)
	case .NotForgotten:
		State_passphraseForgotten(state, false)
	case .Choose:
		State_requestPassphraseBackup(state, ctx.window)
	}
	ui.requestFrame(ctx)
}

// Temporary or static.
@(private = "file")
passphrasePageText :: proc(state: ^State) -> (title, about: string) {
	form := &state.passphrase
	other := State_deviceTitle(state, form.device)
	if other == DEVICE_WITHOUT_NAME {
		other = form.use == .RemoveGone ? "the computer that you do not use any more" : "this device"
	}
	switch form.use {
	case .None:
	case .Protect:
		if !Config_hasPassphrase(state.config) {
			return "Protect this account", ACCOUNT_PASSPHRASE_INTRO
		}
		if State_accountKeyIsMissing(state) {
			return "Take your account's key from a key backup", ACCOUNT_KEY_MISSING_NOTE
		}
		if form.fromBackup {
			return "Set a new passphrase", ACCOUNT_PASSPHRASE_FORGOTTEN_NOTE
		}
		return "Change your account's passphrase", ACCOUNT_PASSPHRASE_CHANGE_NOTE
	case .Try:
		return "Do you still know your account's passphrase?",
			"Type it here. Nothing happens but that HayChat says whether it is the right one."
	case .Remove, .RemoveLost: // view_removal.odin
	case .RemoveGone:
		return fmt.tprintf("Remove %s?", other), "This needs your account's passphrase."
	case .Replace:
		return "Use this computer in the place of the other one?",
			"This needs your account's passphrase."
	case .BecomeDevice, .AddAgain:
		return "Add this computer to your account?", "This needs your account's passphrase."
	case .Join:
		return "Your account needs its passphrase once.",
			"Its computers were changed in several places at the same time. With the passphrase " +
			"HayChat brings that together."
	}
	return "Your account's passphrase", "This needs your account's passphrase."
}

@(private = "file")
passphraseButtonText :: proc(state: ^State) -> string {
	switch state.passphrase.use {
	case .None, .Join, .Remove, .RemoveLost:
	case .Protect:
		return Config_hasPassphrase(state.config) ? "Set the new one" : "Protect this account"
	case .Try:
		return "Try it"
	case .RemoveGone:
		return "Remove"
	case .Replace:
		return "Remove it and use this computer"
	case .BecomeDevice, .AddAgain:
		return "Add this computer"
	}
	return "Go on"
}

// The way for somebody who has forgotten it, and back.
@(private = "file")
viewPassphraseForgotten :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	isForgotten: bool,
) -> PassphraseAction {
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	label := isForgotten ? "I know it after all" : "I do not know it any more"
	if serverSettingsButton(ctx, &row, ui.idOf("passphrase-forgotten"), label, .Plain) {
		return isForgotten ? .NotForgotten : .Forgotten
	}
	return .None
}

// Which key backup, for somebody who has forgotten the passphrase.
@(private = "file")
viewPassphraseBackup :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	action: PassphraseAction,
) {
	theme := ctx.theme
	note := ACCOUNT_PASSPHRASE_WITHOUT_BACKUP_NOTE
	if state.devices.page == .Remove {
		note = ACCOUNT_REMOVAL_WITHOUT_BACKUP_NOTE
	}
	serverSettingsWrapped(ctx, column, note, theme.fgMuted)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	keysLabel(ctx, column, "Backup file")
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if serverSettingsButton(ctx, &row, ui.idOf("passphrase-choose"), "Choose file…", .Plain) {
		action = .Choose
	}
	if path := state.passphrase.backupPath; len(path) == 0 {
		ui.label(ctx, row, "No file chosen", theme.fgMuted)
	} else {
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(ctx, column, path, theme.fg)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	return
}

// ── A new passphrase ─────────────────────────────────────────────

NewPassphraseChoice :: enum u8 {
	None,
	OtherWords,
	Own,
}

NewPassphraseView :: struct {
	fresh:     ^[dynamic]u8,
	repeat:    ^[dynamic]u8,
	suggested: bool, // fresh has words that are shown, and the user types them once
	heading:   string,
	freshID:   ui.ID,
	repeatID:  ui.ID,
	otherID:   ui.ID,
	ownID:     ui.ID,
}

// The suggested words and the same typed once, or a passphrase of the user's own twice. entered is
// Enter in one of the fields.
viewNewPassphrase :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: NewPassphraseView,
) -> (
	choice: NewPassphraseChoice,
	entered: bool,
) {
	theme := ctx.theme
	if view.suggested {
		keysLabel(ctx, column, fmt.tprintf("%s. Write it down.", view.heading))
		words := string(view.fresh[:])
		height := ui.wrappedTextHeight(ctx, words, column.w, .Bold, .Secret)
		ui.wrappedLabel(ctx, ui.cutTop(column, height), words, theme.fg, .Bold, .Secret)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP) * 2)
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		if serverSettingsButton(ctx, &row, view.otherID, "Other words", .Plain) {
			choice = .OtherWords
		}
		if serverSettingsButton(ctx, &row, view.ownID, "Choose my own", .Plain) {
			choice = .Own
		}
	} else {
		entered = keysPassphrase(ctx, column, view.freshID, view.heading, view.fresh)
		serverSettingsWrapped(ctx, column, ACCOUNT_PASSPHRASE_OWN_NOTE, theme.fgMuted)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	again := view.suggested ? "Type the five words" : "The same again"
	entered |= keysPassphrase(ctx, column, view.repeatID, again, view.repeat)
	return
}

// ── Old files ────────────────────────────────────────────────────

// Which files still open the account without the passphrase of now. Returns whether the page is
// done with.
viewOldKeyFiles :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (back: bool) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	title :: "These files can still open your account"
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), title, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	backups := State_olderKeyBackups(state)
	if len(backups) > 0 {
		about :: "They open with the passphrase that you gave them then:"
		serverSettingsWrapped(ctx, column, about, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	for backup in backups {
		line := fmt.tprintf("•  %s (%s)", backup.path, messageDeviceDate(backup.made_at))
		serverSettingsWrapped(ctx, column, line, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	if path := State_oldConfigWithKey(state); len(path) > 0 {
		about :: "And this one, from a very old HayChat, without any passphrase:"
		serverSettingsWrapped(ctx, column, about, theme.fg)
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, fmt.tprintf("•  %s", path), theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	advice ::
		"Delete them, and make a new key backup. There may be more: files that you copied, files " +
		"that another computer wrote, and backups of this whole computer."
	_ = ui.cutTop(column, labelGap)
	serverSettingsWrapped(ctx, column, advice, theme.fg)
	_ = ui.cutTop(column, sectionGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if len(backups) > 0 {
		label :: "They are deleted"
		id := ui.idOf("passphrase-files-deleted")
		if serverSettingsButton(ctx, &row, id, label, .Primary) {
			State_forgetOlderKeyBackups(state)
			back = true
		}
	}
	if serverSettingsButton(ctx, &row, ui.idOf("passphrase-files-back"), "Back", .Plain) {
		back = true
	}
	return
}
