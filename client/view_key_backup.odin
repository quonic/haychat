package client

import "core:fmt"
import "ui"

// Settings → Keys (#84): exporting this profile's keys, restoring a backup, and the second
// confirmation of a restore, which takes the section's place while it is asked. The first-run
// screen shows the same section, without the tabs, behind Restore from a key backup…. State and
// actions are in key_backup_state.odin.
//
// Widget IDs, for the UI script: keys-export-passphrase, keys-export-repeat, keys-export,
// keys-choose, keys-import-passphrase, keys-restore, keys-done; keys-confirm-export,
// keys-confirm, keys-confirm-cancel; settings-restore-keys (first run).

KEY_BACKUP_EXPORT_INTRO ::
	"Your account is a set of keys that only this computer has. If they are lost, nobody can " +
	"give the account back, not even the server's admins. A backup is one file with these " +
	"keys, your servers and the contacts you verified, sealed with a passphrase. It holds no " +
	"messages: those are on the servers."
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
KEY_BACKUP_OLD_INSTALL_WARNING ::
	"If a copy of HayChat with the same keys is still installed elsewhere, stop using it. Two " +
	"copies of one account do not know of each other: a contact you verify in one, or whose " +
	"new key you accept there, stays unknown to the other."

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

@(private = "file")
KeysAction :: enum u8 {
	None,
	Export,
	Choose,
	Restore,
	Done,
	ConfirmRestore,
	ExportFirst,
	Cancel,
}

viewKeyBackup :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) {
	form := &state.keyBackup
	scrollID := ui.idOf("settings-keys")
	offset := ui.scrollBegin(ctx, scrollID, area, form.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))

	action := KeysAction.None
	if form.phase == .Confirming {
		action = viewKeyBackupConfirmation(ctx, &column, &form.confirmation)
	} else {
		action = viewKeyBackupForms(state, ctx, &column)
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
	case .Export:
		State_requestKeyBackupExport(state, ctx.window)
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
	case .ConfirmRestore:
		State_keyBackupConfirm(state)
	case .ExportFirst, .Cancel:
		State_keyBackupCancel(state)
	}
	if form.phase == .Confirming || action == .ConfirmRestore || action == .ExportFirst {
		ui.scrollBy(ctx, scrollID, -form.contentH)
	}
	ui.requestFrame(ctx)
}

@(private = "file")
viewKeyBackupForms :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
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
			state.config.display_name,
			keyBackupServerCount(len(state.config.servers)),
		)
		serverSettingsWrapped(ctx, column, note, theme.success)
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, KEY_BACKUP_OLD_INSTALL_WARNING, theme.warning)
		_ = ui.cutTop(column, sectionGap)
		// Alone, so the warning is read: the forms are back the next time.
		row := ui.cutTop(column, buttonH)
		if serverSettingsButton(ctx, &row, ui.idOf("keys-done"), "Done", .Primary) {
			action = .Done
		}
		return
	}

	// A first run has nothing worth a backup yet, unless its servers were all removed.
	if !firstRun || keyBackupProfileIsUsed(state.config, state.keyStoreDir) {
		keysLabel(ctx, column, "Back up your keys")
		serverSettingsWrapped(ctx, column, KEY_BACKUP_EXPORT_INTRO, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
		entered := keysPassphrase(
			ctx,
			column,
			ui.idOf("keys-export-passphrase"),
			"Passphrase",
			&form.exportPassphrase,
		)
		serverSettingsWrapped(ctx, column, KEY_BACKUP_PASSPHRASE_NOTE, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
		entered |= keysPassphrase(
			ctx,
			column,
			ui.idOf("keys-export-repeat"),
			"Passphrase again",
			&form.exportRepeat,
		)
		_ = ui.cutTop(column, labelGap)
		row := ui.cutTop(column, buttonH)
		exportID := ui.idOf("keys-export")
		if serverSettingsButton(ctx, &row, exportID, "Export…", mainStyle) || entered {
			action = .Export
		}
		if form.phase == .Exporting {
			ui.label(ctx, row, "Writing the backup…", theme.fgMuted)
		}
		if len(form.exportError) > 0 {
			_ = ui.cutTop(column, labelGap)
			serverSettingsWrapped(ctx, column, form.exportError, theme.danger)
		} else if len(form.exportedPath) > 0 {
			_ = ui.cutTop(column, labelGap)
			saved := fmt.tprintf("Saved to %s", form.exportedPath)
			serverSettingsWrapped(ctx, column, saved, theme.success)
			serverSettingsWrapped(ctx, column, KEY_BACKUP_EXPORTED_NOTE, theme.fgMuted)
		}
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
	if serverSettingsButton(ctx, &row, ui.idOf("keys-done"), doneText, .Plain) {
		action = .Done
	}
	if form.phase == .Opening {
		ui.label(ctx, row, "Opening the backup…", theme.fgMuted)
	}
	if len(form.importError) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.importError, theme.danger)
	}
	return
}

// "1 server", "3 servers", temp-allocated.
@(private = "file")
keyBackupServerCount :: proc(count: int) -> string {
	return fmt.tprintf("%d %s", count, count == 1 ? "server" : "servers")
}

// The second confirmation: what is lost, and saving it first as the button that stands out.
@(private = "file")
viewKeyBackupConfirmation :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	confirmation: ^KeyBackupConfirmation,
) -> (
	action: KeysAction,
) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	buttonH := ui.dp(ctx, ROW_HEIGHT + 4)
	contents := &confirmation.contents
	same := confirmation.sameAccount
	made := formatUnixTimeUTC(contents.createdAt)

	title := same ? "Go back to this backup?" : "Replace this profile's account?"
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), title, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	about := fmt.tprintf(
		"The backup was made on %s. It holds the account %s and %s.",
		made,
		contents.displayName,
		keyBackupServerCount(len(contents.servers)),
	)
	serverSettingsWrapped(ctx, column, about, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)
	if same {
		text :=
			"This is the account this profile already has, so no account is lost. Contacts you " +
			"verified and servers you added since then are forgotten."
		serverSettingsWrapped(ctx, column, text, theme.fg)
	} else {
		text :=
			"This profile then loses the accounts it has now. Without a backup of its current " +
			"keys, nobody can give them back:"
		serverSettingsWrapped(ctx, column, text, theme.danger)
		_ = ui.cutTop(column, labelGap)
		for loss in confirmation.losses {
			line := fmt.tprintf("•  %s on %s", loss.account, loss.server)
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
		}
	}
	_ = ui.cutTop(column, sectionGap)

	firstRow := ui.cutTop(column, buttonH)
	exportID := ui.idOf("keys-confirm-export")
	if serverSettingsButton(ctx, &firstRow, exportID, "Export the current keys first", .Primary) {
		action = .ExportFirst
	}
	_ = ui.cutTop(column, ui.dp(ctx, PANEL_PADDING))
	row := ui.cutTop(column, buttonH)
	confirmText := same ? "Restore the backup" : "Replace the account"
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm"), confirmText, .DangerArmed) {
		action = .ConfirmRestore
	}
	if serverSettingsButton(ctx, &row, ui.idOf("keys-confirm-cancel"), "Cancel", .Plain) {
		action = .Cancel
	}
	return
}
