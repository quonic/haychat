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
// keys-confirm-cancel; settings-restore-keys (first run). Add a computer… has the export's, and
// keys-other-words, keys-own-passphrase, keys-add-computer-done.

KEY_BACKUP_EXPORT_INTRO ::
	"Your account is a set of keys that only this computer has. If they are lost, nobody can " +
	"give the account back, not even the server's admins. A backup is one file with these " +
	"keys, your servers and the contacts you verified, sealed with a passphrase."
KEY_BACKUP_MESSAGES_NOTE ::
	"The encrypted messages this computer keeps, so that another one can show them too. Files " +
	"that were sent with them are not in the backup."
// When the box is not ticked.
KEY_BACKUP_WITHOUT_OWN_MESSAGES_NOTE ::
	"A computer that you set up with this file will not have your encrypted messages."
KEY_BACKUP_PASSPHRASE_NOTE ::
	"At least 12 characters; a few unrelated words work well. Nobody can reset it, so keep it " +
	"somewhere safe."
KEY_BACKUP_EXPORTED_NOTE ::
	"Keep a copy away from this computer. Whoever has the file and its passphrase has your " +
	"account."
KEY_BACKUP_IMPORT_INTRO ::
	"Puts the account of a backup into this copy of HayChat, in place of the one it has now."
KEY_BACKUP_FIRST_RUN_INTRO ::
	"Puts the account of a backup into this copy of HayChat: its keys, its servers and the " +
	"contacts you verified."
KEY_BACKUP_ADD_NOTE ::
	"Nothing else changes: your keys, your servers and the contacts you have stay as they are " +
	"here. Each message is checked against the contacts this computer knows, and people it has " +
	"not met yet are looked up on the server. What was deleted here stays deleted."
// What a restore over the same account does (keyBackupKeepLearned).
KEY_BACKUP_SAME_ACCOUNT_NOTE ::
	"This is the account this profile already has, so no account is lost. Your keys, names and " +
	"servers are the backup's again: servers you added since then are forgotten. What this " +
	"computer knows of your contacts and encrypted rooms stays."
KEY_BACKUP_WITHOUT_MESSAGES_NOTE ::
	"You can restore the rest of the backup. HayChat then keeps no encrypted messages here until " +
	"storage.key can be used again. Once it can, start HayChat again, open this backup once more " +
	"and choose \"Only add the messages this computer lacks\"."
KEY_BACKUP_STAGING_NOTE ::
	"The account changes when this is done. If you leave this page before, nothing is restored."
KEY_BACKUP_OLD_INSTALL_WARNING ::
	"If a copy of HayChat with the same keys is still installed elsewhere, stop using it. Two " +
	"copies of one account do not know of each other: a contact you verify in one, or whose " +
	"new key you accept there, stays unknown to the other. And if your encryption key changed " +
	"after the backup was made, your contacts cannot write to you once the other copy connects."
KEY_BACKUP_OWN_ONLY_WARNING ::
	"Restore only a backup you made yourself. Whoever made it has the same keys: they can sign " +
	"in as this account and read what is sent to it."

@(private = "file")
keysLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

// Draws a labelled passphrase input. Returns true when Enter was pressed in it.
@(private = "file")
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
	if form.phase == .Confirming {
		action = viewKeyBackupConfirmation(ctx, &column, &form.confirmation, form.asked)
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
	if form.suggested {
		keysLabel(ctx, column, "Its passphrase. Write it down.")
		words := string(form.exportPassphrase[:])
		height := ui.wrappedTextHeight(ctx, words, column.w, .Bold)
		ui.wrappedLabel(ctx, ui.cutTop(column, height), words, theme.fg, .Bold)
		_ = ui.cutTop(column, labelGap * 2)
		choices := ui.cutTop(column, buttonH)
		otherID, ownID := ui.idOf("keys-other-words"), ui.idOf("keys-own-passphrase")
		if serverSettingsButton(ctx, &choices, otherID, "Other words", .Plain) {
			action = .OtherWords
		}
		if serverSettingsButton(ctx, &choices, ownID, "Choose my own", .Plain) {
			action = .OwnPassphrase
		}
	} else {
		entered = keysPassphrase(
			ctx,
			column,
			ui.idOf("keys-export-passphrase"),
			"Passphrase",
			&form.exportPassphrase,
		)
		serverSettingsWrapped(ctx, column, KEY_BACKUP_PASSPHRASE_NOTE, theme.fgMuted)
	}
	_ = ui.cutTop(column, sectionGap)
	entered |= keysPassphrase(
		ctx,
		column,
		ui.idOf("keys-export-repeat"),
		form.suggested ? "Type the five words" : "Passphrase again",
		&form.exportRepeat,
	)
	_ = ui.cutTop(column, labelGap)
	if bytes := State_keyBackupMessageBytes(state); bytes > 0 {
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
	row: ui.Rect
	action := viewKeyBackupExport(state, ctx, column, &row, "Choose where to save it…")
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
@(private = "file")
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
			"Your keys are restored. You are %s again, on %s.",
			common.nameInText(state.config.display_name),
			keyBackupServerCount(len(state.config.servers)),
		)
		serverSettingsWrapped(ctx, column, note, theme.success)
		_ = ui.cutTop(column, labelGap)
		// Above the warning, which fills a small window alone and is not to be scrolled away.
		action = viewKeyBackupConfirmed(state, ctx, column, scrollID, area)
		serverSettingsWrapped(ctx, column, KEY_BACKUP_OLD_INSTALL_WARNING, theme.warning)
		_ = ui.cutTop(column, sectionGap)
		// Alone, so the warning is read: the forms are back the next time. It comes by itself,
		// and a click that was meant for the page before must not close it.
		row := ui.cutTop(column, buttonH)
		ui.beginGuard(ctx, ui.idOf("keys-done-guard", 1))
		if serverSettingsButton(ctx, &row, ui.idOf("keys-done"), "Done", .Primary) {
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

// "1 server", "3 servers", temp-allocated.
@(private = "file")
keyBackupServerCount :: proc(count: int) -> string {
	return fmt.tprintf("%d %s", count, count == 1 ? "server" : "servers")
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
@(private = "file")
viewKeyBackupConfirmation :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	confirmation: ^KeyBackupConfirmation,
	asked: int,
) -> (
	action: KeysAction,
) {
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
	if canAdd {
		row := ui.cutTop(column, buttonH)
		label :: "Only add the messages this computer lacks"
		if serverSettingsButton(ctx, &row, ui.idOf("keys-add-messages"), label, .Primary) {
			action = .AddOnly
		}
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, KEY_BACKUP_ADD_NOTE, theme.fgMuted)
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
	if accepted {
		style = confirmation.fresh ? .Primary : .DangerArmed
	}
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm"), confirmText, style) && accepted {
		action = .ConfirmRestore
	}
	ui.endGuard(ctx)
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm-cancel"), "Cancel", .Plain) {
		action = .Cancel
	}
	return
}
