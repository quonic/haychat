package client

import "../common"
import "core:fmt"
import "core:strings"
import "ui"

// Settings → Keys (#84): exporting this profile's keys, restoring a backup, and the
// confirmation of a restore, which takes the section's place while it is asked. The first-run
// screen shows the same section, without the tabs, behind Restore from a key backup…. State and
// actions are in key_backup_state.odin.
//
// Widget IDs, for the UI script: keys-export-passphrase, keys-export-repeat, keys-export,
// keys-export-messages (its box), keys-choose, keys-import-passphrase, keys-restore, keys-stop,
// keys-done; keys-add-messages, keys-confirm-export, keys-accept (the box), keys-confirm,
// keys-confirm-cancel, keys-writer-gone, keys-writer-in-use, keys-replace with a number;
// settings-restore-keys (first run). Add a computer… has the export's, and
// keys-other-words, keys-own-passphrase, keys-add-computer-done. The backup before a new account
// has the same, and new-account-go-on.

KEY_BACKUP_EXPORT_INTRO ::
	"Your account is a set of keys that only your computers have. If they are lost, nobody " +
	"can give the account back, not even the server's admins. A backup is one file with these " +
	"keys, your servers and the contacts you verified, sealed with a passphrase."
KEY_BACKUP_MESSAGES_NOTE ::
	"The encrypted messages this computer keeps, so that another one can show them too. Files " +
	"that were sent with them are not in the backup."
// When the box is not ticked.
KEY_BACKUP_WITHOUT_OWN_MESSAGES_NOTE ::
	"A computer that you set up with this file will not have your encrypted messages."
KEY_BACKUP_PASSPHRASE_NOTE ::
	"The one that HayChat asks for when you add or remove a computer. It opens the file, too."
KEY_BACKUP_FIRST_PASSPHRASE_NOTE ::
	"From now on this is the one passphrase of your account. It opens this file and every later " +
	"one, and HayChat asks for it when you add or remove a computer. Nobody can reset it."
KEY_BACKUP_EXPORTED_NOTE ::
	"Keep a copy away from this computer. Whoever has the file and its passphrase has your " +
	"account."
KEY_BACKUP_IMPORT_INTRO ::
	"Puts the account of a backup into this copy of HayChat, in place of the one it has now. A " +
	"backup of the account that is here can add the messages this computer lacks."
KEY_BACKUP_FIRST_RUN_INTRO ::
	"Puts the account of a backup into this copy of HayChat: its keys, its servers and the " +
	"contacts you verified."
KEY_BACKUP_ADD_NOTE ::
	"Nothing else changes: your keys, your servers and the contacts you have stay as they are " +
	"here. Each message is checked against the contacts this computer knows, and people it has " +
	"not met yet are looked up on the server. What was deleted here stays deleted."
// What a restore over the same account does (keyBackupKeepLearned).
KEY_BACKUP_SAME_ACCOUNT_NOTE ::
	"This is the account this profile already has, so no account is lost. Names and servers are " +
	"the backup's again: servers you added since then are forgotten. What this computer knows of " +
	"your contacts and encrypted rooms stays."
KEY_BACKUP_ACTIVE_NOTE ::
	"This computer is already a device of this account, so there is nothing to restore."
KEY_BACKUP_ACTIVE_WITHOUT_MESSAGES_NOTE :: "The backup has no messages in it."
KEY_BACKUP_WRITER_QUESTION :: "Is the computer this backup came from still in use?"
KEY_BACKUP_REPLACE_QUESTION ::
	"Your account is already on five computers. Which one do you not use any more?"
// Whoever lost another computer must not call this one lost: that cannot be taken back.
KEY_BACKUP_WRITER_ONLY_NOTE ::
	"This is about that computer only. If you lost another one, answer for this one what is true, " +
	"and remove the other one after the restore, under Settings → Devices."
KEY_BACKUP_WRITER_GOES_NOTE ::
	"The computer it came from is removed from your account once its messages are here. If another " +
	"one is gone too, remove it under Settings → Devices."
KEY_BACKUP_DONE_WITH_FILE_NOTE ::
	"The file has done its work. Keep it as your backup, or delete it."
KEY_BACKUP_WITHOUT_MESSAGES_NOTE ::
	"You can restore the rest of the backup. HayChat then keeps no encrypted messages here until " +
	"storage.key can be used again. Once it can, start HayChat again, open this backup once more " +
	"and choose \"Only add the messages this computer lacks\"."
KEY_BACKUP_STAGING_NOTE ::
	"The account changes when this is done. If you leave this page before, nothing is restored."
KEY_BACKUP_OWN_ONLY_WARNING ::
	"Restore only a backup you made yourself. Whoever made it has the same keys: they can sign " +
	"in as this account and read what is sent to it."

keysLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

// Draws a labelled passphrase input. Returns true when Enter was pressed in it.
keysPassphrase :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	id: ui.ID,
	label: string,
	buffer: ^[dynamic]u8,
) -> bool {
	keysLabel(ctx, column, label)
	rect := ui.cutTop(column, ui.passwordInputHeight(ctx))
	result := ui.passwordInput(ctx, id, rect, buffer, "", KEY_BACKUP_PASSPHRASE_MAX_BYTES)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	return result.submitted
}

// Scrolls to what an export or import came to, drawn from top to bottom, when it was just said: at
// a large scale it is not in what a small window shows. Once, and not at all when it is in view.
@(private = "file")
keysShowResult :: proc(
	ctx: ^ui.Context,
	form: ^KeyBackupForm,
	result: KeyBackupResult,
	scrollID: ui.ID,
	area: ui.Rect,
	top, bottom: f32,
) {
	if form.scrollTo != result {
		return
	}
	pending := true
	adminScrollIntoView(ctx, form.contentH, scrollID, area, top, bottom, &pending)
	if !pending {
		form.scrollTo = .None
	}
}

@(private = "file")
KeysAction :: enum u8 {
	None,
	Export,
	Choose,
	Restore,
	Done,
	ToggleMessages,
	Stop,
	AddOnly,
	ConfirmRestore,
	ExportFirst,
	Accept,
	Cancel,
	OtherWords,
	OwnPassphrase,
	WriterGone,
	WriterInUse,
	Replace, // with a computer
	Unlock,
}

viewKeyBackup :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) {
	form := &state.keyBackup
	scrollID := ui.idOf("settings-keys")
	if form.scrollToTop {
		// Here, before anything is drawn or clicked, whichever way the section changed: a
		// finished job changes it between two frames (State_pollKeyBackup).
		form.scrollToTop = false
		ui.scrollToTop(ctx, scrollID)
	}
	offset := ui.scrollBegin(ctx, scrollID, area, form.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))

	action := KeysAction.None
	replaced: common.DevicePublicKeyBytes
	if form.phase == .Confirming {
		action, replaced = viewKeyBackupConfirmation(state, ctx, &column, scrollID, area)
	} else if form.phase == .Unlocking {
		action = viewKeyBackupUnlocking(state, ctx, &column)
	} else {
		action = viewKeyBackupForms(state, ctx, &column, scrollID, area)
	}
	contentH := column.y + ui.dp(ctx, SETTINGS_SECTION_GAP) - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != form.contentH {
		form.contentH = contentH
		ui.requestFrame(ctx)
	}

	// Actions run last: they change what was drawn above.
	switch action {
	case .None:
		return
	case .Export, .ToggleMessages, .Stop, .OtherWords, .OwnPassphrase:
		State_keyBackupExportAct(state, ctx, action)
	case .Choose:
		State_requestKeyBackupFile(state, ctx.window)
	case .Restore:
		State_keyBackupOpen(state)
	case .Done:
		if State_needsFirstRunSetup(state.config) {
			State_closeKeyRestore(state)
		} else if lost, isLost := state.keyBackup.restoredFrom.lost.?; isLost {
			State_openDevices(state)
			State_showLockedOut(state, lost)
			state.devices.asksOthers = true
		} else {
			State_closeSettings(state)
		}
	case .AddOnly:
		State_keyBackupAddOnly(state)
	case .Accept:
		State_keyBackupToggleAccepted(state)
	case .ConfirmRestore:
		State_keyBackupConfirm(state)
	case .ExportFirst:
		State_keyBackupCancel(state)
		form.scrollToTop = true // the export is the first thing in the section
	case .Cancel:
		State_keyBackupCancel(state)
	case .WriterGone:
		State_keyBackupAnswerWriter(state, .Gone)
	case .WriterInUse:
		State_keyBackupAnswerWriter(state, .InUse)
	case .Replace:
		State_keyBackupChooseRemoved(state, replaced)
	case .Unlock:
		State_keyBackupUnlock(state)
	}
	ui.requestFrame(ctx)
}

// What a running job does, how far it is, and Stop; in row, next to the button that began it.
@(private = "file")
viewKeyBackupProgress :: proc(
	state: ^State,
	ctx: ^ui.Context,
	row: ^ui.Rect,
	text: string,
) -> (
	action: KeysAction,
) {
	percent := State_keyBackupPercent(state)
	line := text
	if percent >= 0 {
		line = fmt.tprintf("%s %d %%", text, percent)
	}
	// Nothing to stop for before that: a second at most.
	phase := state.keyBackup.phase
	if percent >= 0 || phase == .Adding {
		// It comes by itself, and must not take the second half of the click that began this.
		ui.beginGuard(ctx, ui.idOf("keys-stop-guard", int(phase)))
		if serverSettingsButton(ctx, row, ui.idOf("keys-stop"), "Stop", .Plain) {
			action = .Stop
		}
		ui.endGuard(ctx)
	}
	ui.label(ctx, row^, line, ctx.theme.fgMuted)
	ui.requestFrameAt(ctx, ctx.nowMS + KEY_BACKUP_PROGRESS_MS)
	return
}

@(private = "file")
KEY_BACKUP_PROGRESS_MS :: 200

// What goes on after a confirmation, and what became of it, where the page begins: that is what is
// in view then. It takes no place otherwise.
@(private = "file")
viewKeyBackupConfirmed :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	scrollID: ui.ID,
	area: ui.Rect,
) -> (
	action: KeysAction,
) {
	form := &state.keyBackup
	top := column.y
	if form.phase == .Adding || form.phase == .Staging {
		doing := "Adding the backup's messages…"
		if form.phase == .Staging {
			doing = "Writing the backup's messages…"
		}
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		form.addingOutOfView = ui.intersect(row, area).h <= 0
		action = viewKeyBackupProgress(state, ctx, &row, doing)
		if form.phase == .Staging {
			_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			serverSettingsWrapped(ctx, column, KEY_BACKUP_STAGING_NOTE, ctx.theme.fgMuted)
		}
	} else if form.confirmedFailed && len(form.importError) > 0 {
		serverSettingsWrapped(ctx, column, form.importError, ctx.theme.danger)
	} else if form.added.isDone {
		color := ctx.theme.fg
		if form.added.err != .None {
			color = ctx.theme.danger
		} else if form.added.result.messages > 0 {
			color = ctx.theme.success
		}
		serverSettingsWrapped(ctx, column, keyBackupAddedText(form.added), color)
	} else {
		return
	}
	isNew := form.scrollTo == .Confirmed
	keysShowResult(ctx, form, .Confirmed, scrollID, area, top, column.y)
	if form.added.isDone && !form.added.isSeen {
		isWhole := top >= area.y && column.y <= area.y + area.h
		form.added.isSeen = isWhole || (isNew && form.scrollTo == .None)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	return
}

// The passphrase twice, or the suggested words and the same typed once; what goes into the file;
// and in row the button that asks where to save it.
@(private = "file")
viewKeyBackupExport :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	row: ^ui.Rect,
	buttonText: string,
	beforeNewAccount := false,
) -> (
	action: KeysAction,
) {
	form := &state.keyBackup
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	buttonH := ui.dp(ctx, ROW_HEIGHT + 4)
	busy := form.phase != .Idle
	entered := false
	heading := "Your account's passphrase"
	if beforeNewAccount {
		heading = "The old account's passphrase"
	}
	if Config_hasPassphrase(state.config) {
		id := ui.idOf("keys-export-passphrase")
		entered = keysPassphrase(ctx, column, id, heading, &form.exportPassphrase)
		note := beforeNewAccount ? NEW_ACCOUNT_PASSPHRASE_NOTE : KEY_BACKUP_PASSPHRASE_NOTE
		serverSettingsWrapped(ctx, column, note, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
	} else if refusal := State_newPassphraseRefusal(state); len(refusal) > 0 {
		// The file would give the account its passphrase, so there is nothing to type here.
		serverSettingsWrapped(ctx, column, refusal, theme.warning)
		_ = ui.cutTop(column, sectionGap)
		row^ = ui.cutTop(column, buttonH)
		return
	} else {
		choice: NewPassphraseChoice
		choice, entered = viewNewPassphrase(
			ctx,
			column,
			{
				fresh = &form.exportPassphrase,
				repeat = &form.exportRepeat,
				suggested = form.suggested,
				heading = heading,
				freshID = ui.idOf("keys-export-passphrase"),
				repeatID = ui.idOf("keys-export-repeat"),
				otherID = ui.idOf("keys-other-words"),
				ownID = ui.idOf("keys-own-passphrase"),
			},
		)
		if choice != .None {
			action = choice == .OtherWords ? .OtherWords : .OwnPassphrase
		}
		_ = ui.cutTop(column, labelGap)
		note := beforeNewAccount ? NEW_ACCOUNT_PASSPHRASE_NOTE : KEY_BACKUP_FIRST_PASSPHRASE_NOTE
		serverSettingsWrapped(ctx, column, note, theme.fgMuted)
		if beforeNewAccount && State_newAccountHasOthers(state) {
			serverSettingsWrapped(ctx, column, NEW_ACCOUNT_OTHERS_ASK_NOTE, theme.fgMuted)
		}
		_ = ui.cutTop(column, sectionGap)
	}
	// Before a new account they always go along.
	if bytes := State_keyBackupMessageBytes(state); bytes > 0 && !beforeNewAccount {
		label := fmt.tprintf("Include my messages (%s)", attachmentSizeText(u64(bytes)))
		boxID := ui.idOf("keys-export-messages")
		if adminCheckbox(ctx, column, boxID, label, !form.leaveOutMessages, !busy) {
			action = .ToggleMessages
		}
		_ = ui.cutTop(column, labelGap)
		if form.leaveOutMessages {
			note :: KEY_BACKUP_WITHOUT_OWN_MESSAGES_NOTE
			serverSettingsWrapped(ctx, column, note, theme.warning)
		} else {
			serverSettingsWrapped(ctx, column, KEY_BACKUP_MESSAGES_NOTE, theme.fgMuted)
		}
		_ = ui.cutTop(column, sectionGap)
	}
	row^ = ui.cutTop(column, buttonH)
	style := busy ? ServerSettingsButtonStyle.Plain : .Primary
	if serverSettingsButton(ctx, row, ui.idOf("keys-export"), buttonText, style) || entered {
		action = .Export
	}
	if form.phase == .Exporting {
		action = viewKeyBackupProgress(state, ctx, row, "Writing the backup…")
	}
	return
}

// What the export's part of a page was clicked for.
@(private = "file")
State_keyBackupExportAct :: proc(state: ^State, ctx: ^ui.Context, action: KeysAction) {
	#partial switch action {
	case .Export:
		State_requestKeyBackupExport(state, ctx.window)
	case .ToggleMessages:
		state.keyBackup.leaveOutMessages = !state.keyBackup.leaveOutMessages
	case .Stop:
		State_keyBackupStop(state)
	case .OtherWords:
		State_keyBackupSuggest(state)
	case .OwnPassphrase:
		State_keyBackupOwnPassphrase(state)
	}
}

ADD_COMPUTER_FILE_STEP ::
	"1. HayChat writes a file with your account, your contacts and your messages%s. It is locked " +
	"with a passphrase."
ADD_COMPUTER_CARRY_STEP :: "2. Take the file to the other computer, on a USB stick for instance."
ADD_COMPUTER_RESTORE_STEP ::
	"3. Start HayChat there and choose \"Restore from a key backup…\". You need the passphrase."
ADD_COMPUTER_WARNING ::
	"Whoever has this file and the passphrase has your account. Never give both to anybody, and " +
	"never send them the same way. Nobody from HayChat will ask for them."
ADD_COMPUTER_SAVED_NOTE ::
	"Take it to the other computer, start HayChat there and choose \"Restore from a key " +
	"backup…\". When it asks whether the old computer is still in use, answer \"Yes, keep " +
	"both\". Use the file soon: what is written before you do can be missing there."

// Settings → Devices → Add a computer…: the export of a key backup with the words that it needs
// there (plan 11.1). Returns whether the page is done with.
viewAddComputer :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	scrollID: ui.ID,
	area: ui.Rect,
) -> (
	back: bool,
) {
	form := &state.keyBackup
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	title := ui.cutTop(column, ui.lineHeight(ctx, .Bold))
	ui.label(ctx, title, "Use your account on another computer", theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	if len(form.exportedPath) > 0 {
		saved := fmt.tprintf("Saved to %s", form.exportedPath)
		serverSettingsWrapped(ctx, column, saved, theme.success)
		viewKeyBackupSkipped(ctx, column, form.exportedSkipped)
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, ADD_COMPUTER_SAVED_NOTE, theme.fg)
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, ADD_COMPUTER_WARNING, theme.warning)
		_ = ui.cutTop(column, sectionGap)
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		// It comes by itself when the file is written.
		ui.beginGuard(ctx, ui.idOf("keys-add-computer-guard"))
		defer ui.endGuard(ctx)
		return serverSettingsButton(ctx, &row, ui.idOf("keys-add-computer-done"), "Done", .Primary)
	}
	size := ""
	if bytes := State_keyBackupMessageBytes(state); bytes > 0 && !form.leaveOutMessages {
		size = fmt.tprintf(" (%s)", attachmentSizeText(u64(bytes)))
	}
	fileStep := fmt.tprintf(ADD_COMPUTER_FILE_STEP, size)
	for step in ([]string{fileStep, ADD_COMPUTER_CARRY_STEP, ADD_COMPUTER_RESTORE_STEP}) {
		serverSettingsWrapped(ctx, column, step, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	serverSettingsWrapped(ctx, column, ADD_COMPUTER_WARNING, theme.warning)
	_ = ui.cutTop(column, sectionGap)
	return viewExportInDevices(state, ctx, column, scrollID, area)
}

NEW_ACCOUNT_BACKUP_TEXT ::
	"HayChat writes a file with your old account, its contacts and its messages. It is locked with " +
	"a passphrase. With the file and the passphrase you can read the old messages later, on a " +
	"computer that does not have the new account."
NEW_ACCOUNT_PASSPHRASE_NOTE :: "The file opens only with this passphrase. Nobody can reset it."
// It becomes the old account's first passphrase (offered_key.odin asks there).
NEW_ACCOUNT_OTHERS_ASK_NOTE ::
	"Your other computers will ask whether it was you who set a new passphrase. Say yes there."
NEW_ACCOUNT_BACKUP_SAVED_TEXT ::
	"Keep the file, and do not forget its passphrase. Whoever has both has the old account."

// Settings → Devices → Make a new account… → Back up the old account first…. Returns whether the
// page is done with.
viewNewAccountBackup :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	scrollID: ui.ID,
	area: ui.Rect,
) -> (
	back: bool,
) {
	form := &state.keyBackup
	theme := ctx.theme
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	removalHeading(ctx, column, "Back up the old account")
	if len(form.exportedPath) == 0 {
		serverSettingsWrapped(ctx, column, NEW_ACCOUNT_BACKUP_TEXT, theme.fg)
		_ = ui.cutTop(column, sectionGap)
		return viewExportInDevices(state, ctx, column, scrollID, area, beforeNewAccount = true)
	}
	saved := fmt.tprintf("Saved to %s", form.exportedPath)
	serverSettingsWrapped(ctx, column, saved, theme.success)
	viewKeyBackupSkipped(ctx, column, form.exportedSkipped)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	serverSettingsWrapped(ctx, column, NEW_ACCOUNT_BACKUP_SAVED_TEXT, theme.fg)
	_ = ui.cutTop(column, sectionGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	// It comes by itself when the file is written.
	ui.beginGuard(ctx, ui.idOf("new-account-backup-guard"))
	defer ui.endGuard(ctx)
	return serverSettingsButton(ctx, &row, ui.idOf("new-account-go-on"), "Go on", .Primary)
}

// The export's fields and buttons on a page of Settings → Devices, and why it did not work. Returns
// whether the user wants to go back.
@(private = "file")
viewExportInDevices :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	scrollID: ui.ID,
	area: ui.Rect,
	beforeNewAccount := false,
) -> (
	back: bool,
) {
	form := &state.keyBackup
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	row: ui.Rect
	button :: "Choose where to save it…"
	action := viewKeyBackupExport(state, ctx, column, &row, button, beforeNewAccount)
	if form.phase != .Exporting {
		back = serverSettingsButton(ctx, &row, ui.idOf("keys-done"), "Cancel", .Plain)
	}
	resultTop := column.y
	if len(form.exportError) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.exportError, theme.danger)
	} else if form.phase != .Idle && form.phase != .Exporting {
		_ = ui.cutTop(column, labelGap)
		busy := "HayChat is still busy with a backup. Look at Settings → Keys."
		serverSettingsWrapped(ctx, column, busy, theme.warning)
	}
	keysShowResult(ctx, form, .Export, scrollID, area, resultTop, column.y)
	if action != .None {
		State_keyBackupExportAct(state, ctx, action)
		ui.requestFrame(ctx)
	}
	return
}

// Conversations that did not read, and are not in the backup.
viewKeyBackupSkipped :: proc(ctx: ^ui.Context, column: ^ui.Rect, count: int) {
	if count > 0 {
		skipped := fmt.tprintf(
			"The kept messages of %d %s could not be read and are not in it.",
			count,
			count == 1 ? "conversation" : "conversations",
		)
		serverSettingsWrapped(ctx, column, skipped, ctx.theme.warning)
	}
}

@(private = "file")
viewKeyBackupForms :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	scrollID: ui.ID,
	area: ui.Rect,
) -> (
	action: KeysAction,
) {
	form := &state.keyBackup
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	buttonH := ui.dp(ctx, ROW_HEIGHT + 4)
	firstRun := State_needsFirstRunSetup(state.config)
	busy := form.phase != .Idle
	mainStyle := busy ? ServerSettingsButtonStyle.Plain : ServerSettingsButtonStyle.Primary

	if form.restored {
		note := fmt.tprintf(
			"This computer is now a device of your account. You are %s here, on %s.",
			common.nameInText(state.config.display_name),
			keyBackupServerCount(len(state.config.servers)),
		)
		serverSettingsWrapped(ctx, column, note, theme.success)
		_ = ui.cutTop(column, labelGap)
		// Above the rest, which fills a small window alone and is not to be scrolled away.
		action = viewKeyBackupConfirmed(state, ctx, column, scrollID, area)
		serverSettingsWrapped(ctx, column, keyBackupRestoredText(form.restoredFrom), theme.fg)
		_ = ui.cutTop(column, labelGap)
		if form.restoredFrom.writerIsGone {
			serverSettingsWrapped(ctx, column, KEY_BACKUP_WRITER_GOES_NOTE, theme.fg)
			_ = ui.cutTop(column, labelGap)
		}
		serverSettingsWrapped(ctx, column, KEY_BACKUP_DONE_WITH_FILE_NOTE, theme.fg)
		_ = ui.cutTop(column, sectionGap)
		// Alone, so it is read: the forms are back the next time. It comes by itself,
		// and a click that was meant for the page before must not close it.
		row := ui.cutTop(column, buttonH)
		ui.beginGuard(ctx, ui.idOf("keys-done-guard", 1))
		done := form.restoredFrom.lost == nil ? "Done" : "Go on"
		if serverSettingsButton(ctx, &row, ui.idOf("keys-done"), done, .Primary) {
			action = .Done
		}
		ui.endGuard(ctx)
		return
	}

	action = viewKeyBackupConfirmed(state, ctx, column, scrollID, area)

	// A first run has nothing worth a backup yet, unless its servers were all removed.
	if !firstRun || keyBackupProfileIsUsed(state.config, state.keyStoreDir) {
		keysLabel(ctx, column, "Back up your keys")
		serverSettingsWrapped(ctx, column, KEY_BACKUP_EXPORT_INTRO, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
		row: ui.Rect
		if export := viewKeyBackupExport(state, ctx, column, &row, "Export…"); export != .None {
			action = export
		}
		resultTop := column.y
		if len(form.exportError) > 0 {
			_ = ui.cutTop(column, labelGap)
			serverSettingsWrapped(ctx, column, form.exportError, theme.danger)
		} else if len(form.exportedPath) > 0 {
			_ = ui.cutTop(column, labelGap)
			saved := fmt.tprintf("Saved to %s", form.exportedPath)
			serverSettingsWrapped(ctx, column, saved, theme.success)
			viewKeyBackupSkipped(ctx, column, form.exportedSkipped)
			serverSettingsWrapped(ctx, column, KEY_BACKUP_EXPORTED_NOTE, theme.fgMuted)
		}
		keysShowResult(ctx, form, .Export, scrollID, area, resultTop, column.y)
		_ = ui.cutTop(column, sectionGap)
		ui.divider(ctx, ui.cutTop(column, ui.dp(ctx, 4)))
		_ = ui.cutTop(column, sectionGap)
	}

	keysLabel(ctx, column, "Restore a backup")
	intro: string = firstRun ? KEY_BACKUP_FIRST_RUN_INTRO : KEY_BACKUP_IMPORT_INTRO
	serverSettingsWrapped(ctx, column, intro, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)
	keysLabel(ctx, column, "Backup file")
	fileRow := ui.cutTop(column, buttonH)
	if serverSettingsButton(ctx, &fileRow, ui.idOf("keys-choose"), "Choose file…", .Plain) {
		action = .Choose
	}
	if len(form.importPath) == 0 {
		ui.label(ctx, fileRow, "No file chosen", theme.fgMuted)
	} else {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.importPath, theme.fg)
	}
	_ = ui.cutTop(column, sectionGap)
	entered := keysPassphrase(
		ctx,
		column,
		ui.idOf("keys-import-passphrase"),
		"Its passphrase",
		&form.importPassphrase,
	)
	_ = ui.cutTop(column, labelGap)
	row := ui.cutTop(column, buttonH)
	if serverSettingsButton(ctx, &row, ui.idOf("keys-restore"), "Restore…", mainStyle) || entered {
		action = .Restore
	}
	doneText := firstRun ? "Back" : "Done"
	if form.phase == .Staging {
		// Leaving gives the restore up: not with the second half of the click that confirmed it.
		ui.beginGuard(ctx, ui.idOf("keys-done-guard", 0))
	}
	if serverSettingsButton(ctx, &row, ui.idOf("keys-done"), doneText, .Plain) {
		action = .Done
	}
	ui.endGuard(ctx)
	if form.phase == .Opening {
		action = viewKeyBackupProgress(state, ctx, &row, "Opening the backup…")
	}
	resultTop := column.y
	if len(form.importError) > 0 && !form.confirmedFailed {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.importError, theme.danger)
	}
	keysShowResult(ctx, form, .Import, scrollID, area, resultTop, column.y)
	return
}

// The file is open, and the account key in it has another passphrase.
@(private = "file")
viewKeyBackupUnlocking :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	action: KeysAction,
) {
	form := &state.keyBackup
	theme := ctx.theme
	title :: "One more passphrase"
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), title, theme.fg, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	about ::
		"The file is open, but the account in it is locked with another passphrase: the one that " +
		"your account had when the file was made."
	serverSettingsWrapped(ctx, column, about, theme.fg)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	id := ui.idOf("keys-import-passphrase")
	label :: "Your account's passphrase"
	if keysPassphrase(ctx, column, id, label, &form.importPassphrase) {
		action = .Unlock
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if serverSettingsButton(ctx, &row, ui.idOf("keys-restore"), "Go on", .Primary) {
		action = .Unlock
	}
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm-cancel"), "Cancel", .Plain) {
		action = .Cancel
	}
	if len(form.importError) > 0 {
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(ctx, column, form.importError, theme.danger)
	}
	return
}

// "1 server", "3 servers", temp-allocated.
@(private = "file")
keyBackupServerCount :: proc(count: int) -> string {
	return fmt.tprintf("%d %s", count, count == 1 ? "server" : "servers")
}

// What a restored computer has, temp-allocated or static.
@(private = "file")
keyBackupRestoredText :: proc(from: KeyBackupRestored) -> string {
	if !from.hasMessages {
		return(
			"It has everything from now on. The file had no encrypted messages in it: the ones " +
			"from before are here only if your servers still have them." \
		)
	}
	return fmt.tprintf(
		"It has your messages up to %s, and everything from now on.",
		formatUnixTimeUTC(from.madeAt),
	)
}

// A backup's server as HayChat will connect to it, temp-allocated. The host is what the backup
// says, and may be made to look like another one: anything but plain ASCII is spelled out.
keyBackupServerAddress :: proc(server: KeyBackupServer) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for character in transmute([]u8)serverLabel(server.host, server.port, context.temp_allocator) {
		if character > 0x20 && character < 0x7f {
			strings.write_byte(&builder, character)
		} else {
			fmt.sbprintf(&builder, "\\x%02x", character)
		}
	}
	return strings.to_string(builder)
}

// The confirmation: what is lost, where HayChat will connect, and saving the current keys first
// as the button that stands out. The box and the button below it are apart and have the same
// place and size whether the box is ticked or not (KeyBackupConfirmation.accepted).
//
// It opens by itself, when a job is done. Everything on it but Cancel is held back for a moment
// (ui/guard.odin), and again when it asks something else: asked is another number then.
//
// Whoever restores says what became of the computer that wrote the backup, and which one goes when
// there are five (#86); replaced is the one that was just picked. On a computer of the backup's own
// account there is nothing to restore: the page only adds the messages.
@(private = "file")
viewKeyBackupConfirmation :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	scrollID: ui.ID,
	area: ui.Rect,
) -> (
	action: KeysAction,
	replaced: common.DevicePublicKeyBytes,
) {
	confirmation := &state.keyBackup.confirmation
	asked := state.keyBackup.asked
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	buttonH := ui.dp(ctx, ROW_HEIGHT + 4)
	contents := &confirmation.contents
	canAdd := keyBackupCanAdd(confirmation^)
	title := "Replace this profile's account?"
	acceptText := "I accept that these accounts are lost"
	confirmText := "Replace the account"
	if confirmation.fresh {
		title = "Restore this backup?"
		acceptText = "I made this backup myself"
		confirmText = "Restore the backup"
	} else if confirmation.sameAccount {
		title = canAdd ? "Use this backup?" : "Go back to this backup?"
		acceptText = "I accept that newer names and servers are forgotten"
		confirmText = "Restore the backup"
	}
	if confirmation.withoutMessages {
		title = "Restore without the messages?"
		confirmText = "Restore without the messages"
	}

	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), title, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	if confirmation.withoutMessages {
		reason := keyBackupErrorText(.StorageKeyUnusable)
		serverSettingsWrapped(ctx, column, reason, theme.danger)
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, KEY_BACKUP_WITHOUT_MESSAGES_NOTE, theme.fg)
		_ = ui.cutTop(column, sectionGap)
	}
	about := fmt.tprintf("The backup was made on %s.", formatUnixTimeUTC(contents.createdAt))
	if len(contents.displayName) > 0 {
		about = fmt.tprintf(
			"%s It holds the account %s.",
			about,
			common.nameInText(contents.displayName),
		)
	}
	serverSettingsWrapped(ctx, column, about, theme.fgMuted)
	if messages := contents.messages; messages.present {
		_ = ui.cutTop(column, labelGap)
		held := fmt.tprintf(
			"It holds the messages of %d encrypted %s (%s).",
			messages.summary.conversations,
			messages.summary.conversations == 1 ? "conversation" : "conversations",
			attachmentSizeText(u64(messages.summary.bytes)),
		)
		serverSettingsWrapped(ctx, column, held, theme.fgMuted)
		if !keyBackupMessagesAreWhole(messages.summary) && !confirmation.withoutMessages {
			damaged :: "A part of these messages is damaged. All that can be read is used."
			serverSettingsWrapped(ctx, column, damaged, theme.warning)
		}
	}
	_ = ui.cutTop(column, sectionGap)

	ui.beginGuard(ctx, ui.idOf("keys-confirm-guard", asked))
	if confirmation.isActive {
		serverSettingsWrapped(ctx, column, KEY_BACKUP_ACTIVE_NOTE, theme.fg)
		_ = ui.cutTop(column, labelGap)
		if canAdd {
			if viewKeyBackupAddOnly(ctx, column) {
				action = .AddOnly
			}
		} else {
			note :: KEY_BACKUP_ACTIVE_WITHOUT_MESSAGES_NOTE
			serverSettingsWrapped(ctx, column, note, theme.fg)
		}
		_ = ui.cutTop(column, sectionGap)
		ui.endGuard(ctx)
		row := ui.cutTop(column, buttonH)
		if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm-cancel"), "Cancel", .Plain) {
			action = .Cancel
		}
		return
	}
	if canAdd {
		if viewKeyBackupAddOnly(ctx, column) {
			action = .AddOnly
		}
		_ = ui.cutTop(column, sectionGap)
		ui.divider(ctx, ui.cutTop(column, ui.dp(ctx, 4)))
		_ = ui.cutTop(column, sectionGap)
		text :=
			"Or go back to the backup. " +
			KEY_BACKUP_SAME_ACCOUNT_NOTE +
			" The backup's messages are added as well."
		serverSettingsWrapped(ctx, column, text, theme.fg)
		_ = ui.cutTop(column, sectionGap)
	} else if confirmation.sameAccount {
		serverSettingsWrapped(ctx, column, KEY_BACKUP_SAME_ACCOUNT_NOTE, theme.fg)
		_ = ui.cutTop(column, sectionGap)
	} else if !confirmation.fresh {
		text :=
			"This profile then loses the accounts it has now. Without a backup of its current " +
			"keys, nobody can give them back:"
		serverSettingsWrapped(ctx, column, text, theme.danger)
		_ = ui.cutTop(column, labelGap)
		for loss in confirmation.losses {
			line := fmt.tprintf(
				"•  %s on %s",
				common.nameInText(loss.account),
				common.nameInText(loss.server),
			)
			if loss.address != loss.server {
				line = fmt.tprintf("%s (%s)", line, loss.address)
			}
			serverSettingsWrapped(ctx, column, line, theme.fg)
			_ = ui.cutTop(column, labelGap)
		}
		if confirmation.unlistedServers > 0 {
			line := fmt.tprintf(
				"•  the accounts on %s no longer in your list",
				keyBackupServerCount(confirmation.unlistedServers),
			)
			serverSettingsWrapped(ctx, column, line, theme.fg)
			_ = ui.cutTop(column, labelGap)
		}
		if confirmation.messagesKept {
			line := "The messages kept on this device are deleted with them."
			serverSettingsWrapped(ctx, column, line, theme.fg)
		}
		_ = ui.cutTop(column, sectionGap)
	}

	if len(contents.servers) == 0 {
		serverSettingsWrapped(ctx, column, "There is no server in the backup.", theme.fg)
	} else {
		serverSettingsWrapped(ctx, column, "HayChat will connect to:", theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	for server in contents.servers {
		address := keyBackupServerAddress(server)
		line := fmt.tprintf("•  %s", address)
		if len(server.name) > 0 && server.name != address {
			// Called a name: whoever made the backup chose it, and it may read like an address.
			line = fmt.tprintf("%s, named \"%s\"", line, common.nameInText(server.name))
		}
		serverSettingsWrapped(ctx, column, line, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	_ = ui.cutTop(column, labelGap)
	serverSettingsWrapped(ctx, column, KEY_BACKUP_OWN_ONLY_WARNING, theme.warning)
	_ = ui.cutTop(column, sectionGap)
	if answer, device := viewKeyBackupQuestions(state, ctx, column); answer != .None {
		action, replaced = answer, device
	}

	if !confirmation.fresh {
		row := ui.cutTop(column, buttonH)
		exportID := ui.idOf("keys-confirm-export")
		style := canAdd ? ServerSettingsButtonStyle.Plain : .Primary
		if serverSettingsButton(ctx, &row, exportID, "Export the current keys first", style) {
			action = .ExportFirst
		}
		_ = ui.cutTop(column, ui.dp(ctx, PANEL_PADDING))
	}
	accepted := confirmation.accepted
	if adminCheckbox(ctx, column, ui.idOf("keys-accept"), acceptText, accepted, true) {
		action = .Accept
	}
	_ = ui.cutTop(column, ui.dp(ctx, PANEL_PADDING))
	row := ui.cutTop(column, buttonH)
	style := ServerSettingsButtonStyle.Inactive
	isReady := keyBackupIsAnswered(confirmation^)
	if isReady {
		style = confirmation.fresh ? .Primary : .DangerArmed
	}
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm"), confirmText, style) && isReady {
		action = .ConfirmRestore
	}
	ui.endGuard(ctx)
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm-cancel"), "Cancel", .Plain) {
		action = .Cancel
	}
	// It was confirmed, and nothing could be restored yet.
	if form := &state.keyBackup; len(form.importError) > 0 {
		resultTop := column.y
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.importError, theme.danger)
		keysShowResult(ctx, form, .Import, scrollID, area, resultTop, column.y)
	}
	return
}

// Only add the messages this computer lacks, and what that does. Returns whether it was clicked.
@(private = "file")
viewKeyBackupAddOnly :: proc(ctx: ^ui.Context, column: ^ui.Rect) -> (clicked: bool) {
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	label :: "Only add the messages this computer lacks"
	clicked = serverSettingsButton(ctx, &row, ui.idOf("keys-add-messages"), label, .Primary)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	serverSettingsWrapped(ctx, column, KEY_BACKUP_ADD_NOTE, ctx.theme.fgMuted)
	return
}

// What the restore asks about the account's computers, with nothing preselected, and how old the
// file is. A click changes only what is below it.
@(private = "file")
viewKeyBackupQuestions :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	action: KeysAction,
	replaced: common.DevicePublicKeyBytes,
) {
	confirmation := &state.keyBackup.confirmation
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	if age := keyBackupAgeText(confirmation.age); len(age) > 0 {
		text := fmt.tprintf(
			"This file is %s old. Messages from %s can be missing here. If your other computer " +
			"still works, make a new file there first.",
			age,
			age == "1 day" ? "that day" : fmt.tprintf("these %s", age),
		)
		serverSettingsWrapped(ctx, column, text, theme.warning)
		_ = ui.cutTop(column, sectionGap)
	}
	if confirmation.asksWriter {
		serverSettingsWrapped(ctx, column, KEY_BACKUP_WRITER_QUESTION, theme.fg)
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, State_keyBackupWriterText(state, confirmation), theme.fg)
		_ = ui.cutTop(column, labelGap)
		isGone, isInUse := confirmation.writer == .Gone, confirmation.writer == .InUse
		goneID, inUseID := ui.idOf("keys-writer-gone"), ui.idOf("keys-writer-in-use")
		gone :: "No, it is gone"
		if adminCheckbox(ctx, column, goneID, gone, isGone, true) {
			action = .WriterGone
		}
		if adminCheckbox(ctx, column, inUseID, "Yes, keep both", isInUse, true) {
			action = .WriterInUse
		}
		_ = ui.cutTop(column, sectionGap)
		if isGone {
			viewKeyBackupWriterGone(ctx, column, confirmation)
		}
	}
	if keyBackupNeedsRoom(confirmation^) &&
	   (!confirmation.asksWriter || confirmation.writer != .None) {
		serverSettingsWrapped(ctx, column, KEY_BACKUP_REPLACE_QUESTION, theme.fg)
		_ = ui.cutTop(column, labelGap)
		chosen, hasChosen := confirmation.removed.?
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		for device, index in KeyBackupConfirmation_replaceable(confirmation, &buffer) {
			title := fmt.tprintf(
				"%s, added on %s",
				State_keyBackupDeviceTitle(state, &confirmation.contents, device.deviceKey),
				messageDeviceDate(device.addedAt),
			)
			id := ui.idOf("keys-replace", index)
			isChosen := hasChosen && chosen == device.deviceKey
			if adminCheckbox(ctx, column, id, title, isChosen, true) {
				action, replaced = .Replace, device.deviceKey
			}
		}
		_ = ui.cutTop(column, sectionGap)
	}
	if confirmation.removed != nil {
		serverSettingsWrapped(ctx, column, DEVICES_CHOICE_TEXT, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
	}
	return
}

// The computer that wrote the backup is gone, and was perhaps stolen: then the restore locks it
// out.
@(private = "file")
viewKeyBackupWriterGone :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	confirmation: ^KeyBackupConfirmation,
) {
	removal := &confirmation.removal
	viewRemovalWhy(ctx, column, removal, "Yes")
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	serverSettingsWrapped(ctx, column, KEY_BACKUP_WRITER_ONLY_NOTE, ctx.theme.warning)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	switch removal.why {
	case .Unanswered:
		return
	case .Unused:
		serverSettingsWrapped(ctx, column, DEVICE_REMOVAL_TEXT, ctx.theme.fg)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(ctx, column, DEVICE_REMOVAL_SELL_TEXT, ctx.theme.fg)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
		return
	case .Lost:
		serverSettingsWrapped(ctx, column, DEVICE_REMOVAL_LOST_TEXT, ctx.theme.fg)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	}
	note := ""
	if since := keyBackupLostSince(confirmation.contents); since != 0 {
		note = fmt.tprintf(
			"HayChat then goes by the day on which you made this file there: %s.",
			localDayText(confirmation.contents.createdAt),
		)
	}
	viewRemovalDay(ctx, column, removal, note)
	if _, problem := DeviceRemoval_since(removal^); len(problem) > 0 {
		serverSettingsWrapped(ctx, column, problem, ctx.theme.danger)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	}
}
