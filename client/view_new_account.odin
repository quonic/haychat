package client

import "../common"
import "core:fmt"
import "ui"

// Make a new account… (#468), as it is drawn: the part of Settings → Devices that leads there, the
// page that says what stays and what goes, and the one after it. What they do is in
// new_account.odin. The page that saves the old account is the export's (view_key_backup.odin).
//
// The texts are for somebody who does not know what a key is. The button that the eye finds saves
// the old account. Going on without that needs the box, which is apart from the button below it, as
// on the restore's page.
//
// Widget IDs, for the UI script: devices-new-account in the list; new-account-name,
// new-account-backup, new-account-accept, new-account-confirm, new-account-cancel;
// new-account-done.

NEW_ACCOUNT_BUTTON :: "Make a new account…"
NEW_ACCOUNT_SECTION_TEXT ::
	"You need one if somebody else can use yours, or if nobody knows its passphrase any more. You " +
	"start again with it as somebody new."

NEW_ACCOUNT_TITLE :: "Make a new account on this computer?"
NEW_ACCOUNT_STAYS := [?]string {
	"•  Your servers. HayChat connects to them with the new account at once. If one asks for an invite " +
	"code, its admin can give you one.",
	"•  Your settings.",
}
NEW_ACCOUNT_GOES := [?]string {
	"•  Your old account, with its passphrase and the check marks of your contacts.",
	"•  The encrypted messages of the old account. The new one cannot read them.",
	"•  Your roles and rooms on the servers, until an admin gives them to the new account.",
	"•  A call that is running, and everything that is not sent yet.",
}
NEW_ACCOUNT_ADMIN_TEXT ::
	"You are an admin on %s. The new account is not. If nobody else is an admin there, make somebody " +
	"an admin first who can give it back to you."
NEW_ACCOUNT_OTHERS_TEXT ::
	"This is only about this computer. Your other computers keep the old account, and this one is " +
	"taken off their list."
NEW_ACCOUNT_OTHERS_KEEP_TEXT ::
	"This is only about this computer. Your other computers keep the old account, and still have this " +
	"one on their list. Remove it there afterwards, under Settings → Devices."
NEW_ACCOUNT_NAME_NOTE ::
	"Your old account keeps its name on the servers, so the new one needs another."
NEW_ACCOUNT_SAME_NAME_TEXT ::
	"This is the name of your old account. A server where that one still has it does not let the new " +
	"one in."
NEW_ACCOUNT_BACKUP_NOTE ::
	"Without a backup nobody can give you the old account and its messages back."
NEW_ACCOUNT_ACCEPT_TEXT :: "I accept that the old account is gone from this computer"

NEW_ACCOUNT_DONE_TITLE :: "You have a new account on this computer."
NEW_ACCOUNT_CALL_TEXT ::
	"Now call the person who runs your server (an admin), so that they hear or see that it is you, " +
	"and can give this account the roles and rooms of the old one."
NEW_ACCOUNT_TELL_NAME_TEXT :: "Tell them the name of your new account: %s."
// Not that the admin should ban it: with "Has a new account…" they do that too, and an account that
// was banned before has lost its encrypted rooms (#467).
NEW_ACCOUNT_STRANGER_TEXT ::
	"If somebody else can use the old account, tell the admin that as well, and tell your friends, " +
	"by voice or camera too."
NEW_ACCOUNT_STILL_LISTED_TEXT ::
	"Your other computers still have this one on their list. Remove it there, under Settings → " +
	"Devices."
NEW_ACCOUNT_OLD_FILE_TEXT ::
	"Your old account is saved in %s. To read the old messages, restore the file on a computer that " +
	"does not have the new account. Here it would take the place of the new account."

// The notice while there is none (State_newAccountIsMissing).
NEW_ACCOUNT_MISSING_TITLE :: "This computer has no new account yet."
NEW_ACCOUNT_MISSING_TEXT ::
	"It has left your old account, and cannot sign in. Try again to make the new one. The messages " +
	"that are on it stay here until then."

// The part of the list. Returns whether the button was clicked.
viewNewAccountSection :: proc(ctx: ^ui.Context, column: ^ui.Rect) -> bool {
	serverSettingsLabel(ctx, column, "A new account")
	serverSettingsWrapped(ctx, column, NEW_ACCOUNT_SECTION_TEXT, ctx.theme.fgMuted)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	id := ui.idOf("devices-new-account")
	return serverSettingsButton(ctx, &row, id, NEW_ACCOUNT_BUTTON, .Plain)
}

// DevicesPage.NewAccount. Returns whether the page is done with.
viewNewAccount :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (back: bool) {
	form := &state.newAccount
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	buttonH := ui.dp(ctx, ROW_HEIGHT + 4)
	isBusy := State_newAccountIsBusy(state)
	removalHeading(ctx, column, NEW_ACCOUNT_TITLE)
	if len(form.failure) > 0 {
		// It can come by itself, and the page opens at its top.
		serverSettingsWrapped(ctx, column, form.failure, theme.danger)
		_ = ui.cutTop(column, sectionGap)
	}

	serverSettingsLabel(ctx, column, "What stays")
	for text in NEW_ACCOUNT_STAYS {
		serverSettingsWrapped(ctx, column, text, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	_ = ui.cutTop(column, labelGap)
	serverSettingsLabel(ctx, column, "What goes")
	for text in NEW_ACCOUNT_GOES {
		serverSettingsWrapped(ctx, column, text, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	_ = ui.cutTop(column, labelGap)
	if servers := State_newAccountAdminServers(state); len(servers) > 0 {
		admin := fmt.tprintf(NEW_ACCOUNT_ADMIN_TEXT, servers)
		serverSettingsWrapped(ctx, column, admin, theme.warning)
		_ = ui.cutTop(column, sectionGap)
	}
	if State_newAccountHasOthers(state) && State_ownDeviceStanding(state) == .Active {
		others := NEW_ACCOUNT_OTHERS_KEEP_TEXT
		if State_newAccountCanLeave(state) {
			others = NEW_ACCOUNT_OTHERS_TEXT
		}
		serverSettingsWrapped(ctx, column, others, theme.fg)
		_ = ui.cutTop(column, sectionGap)
	}

	serverSettingsLabel(ctx, column, "The name of the new account")
	nameID := ui.idOf("new-account-name")
	field := ui.cutTop(column, ui.textInputHeight(ctx, nameID, form.name[:], column.w))
	maxBytes :: common.NICKNAME_MAX_BYTES
	serverSettingsField(ctx, field, nameID, &form.name, "", maxBytes)
	_ = ui.cutTop(column, labelGap)
	name := string(form.name[:])
	if name == state.config.display_name {
		serverSettingsWrapped(ctx, column, NEW_ACCOUNT_SAME_NAME_TEXT, theme.warning)
	} else {
		serverSettingsWrapped(ctx, column, NEW_ACCOUNT_NAME_NOTE, theme.fgMuted)
	}
	for server in state.config.servers {
		if len(server.display_name) == 0 {
			continue
		}
		own := fmt.tprintf(
			"On %s you had a name of its own. The new account is %s there.",
			common.nameInText(server.name),
			common.nameInText(newAccountNameOn(server, name)),
		)
		serverSettingsWrapped(ctx, column, own, theme.fgMuted)
	}
	_ = ui.cutTop(column, sectionGap)

	// The page can come from a button that was at the same place.
	ui.beginGuard(ctx, ui.idOf("new-account-guard", len(form.backup) > 0 ? 1 : 0))
	if len(form.backup) > 0 {
		saved := fmt.tprintf("The old account is saved in %s", form.backup)
		serverSettingsWrapped(ctx, column, saved, theme.success)
		viewKeyBackupSkipped(ctx, column, form.skipped)
	} else {
		row := ui.cutTop(column, buttonH)
		style := isBusy ? ServerSettingsButtonStyle.Inactive : .Primary
		id := ui.idOf("new-account-backup")
		if serverSettingsButton(ctx, &row, id, "Back up the old account first…", style) {
			State_newAccountAskBackup(state)
			ui.requestFrame(ctx)
		}
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, NEW_ACCOUNT_BACKUP_NOTE, theme.fgMuted)
	}
	_ = ui.cutTop(column, sectionGap)
	acceptID := ui.idOf("new-account-accept")
	accept :: NEW_ACCOUNT_ACCEPT_TEXT
	if adminCheckbox(ctx, column, acceptID, accept, form.accepted, !isBusy, isWhole = true) {
		form.accepted = !form.accepted
		ui.requestFrame(ctx)
	}
	_ = ui.cutTop(column, ui.dp(ctx, PANEL_PADDING))
	row := ui.cutTop(column, buttonH)
	isReady := form.accepted && !isBusy
	style := isReady ? ServerSettingsButtonStyle.DangerArmed : .Inactive
	confirmID := ui.idOf("new-account-confirm")
	isConfirmed := serverSettingsButton(ctx, &row, confirmID, "Make the new account", style)
	ui.endGuard(ctx)
	if isBusy {
		ui.label(ctx, row, "One moment…", theme.fgMuted)
	} else if serverSettingsButton(ctx, &row, ui.idOf("new-account-cancel"), "Cancel", .Plain) {
		back = true
	}
	if len(form.problem) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
	}
	if isConfirmed && isReady {
		State_confirmNewAccount(state)
		ui.requestFrame(ctx)
	}
	return
}

// DevicesPage.NewAccountDone: what there is to do now. Returns whether the page is done with.
viewNewAccountDone :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> bool {
	made := &state.newAccount.made
	theme := ctx.theme
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	removalHeading(ctx, column, NEW_ACCOUNT_DONE_TITLE)
	serverSettingsWrapped(ctx, column, NEW_ACCOUNT_CALL_TEXT, theme.fg)
	_ = ui.cutTop(column, sectionGap)
	serverSettingsWrapped(ctx, column, newAccountNamesText(state.config), theme.fg)
	_ = ui.cutTop(column, sectionGap)
	serverSettingsWrapped(ctx, column, NEW_ACCOUNT_STRANGER_TEXT, theme.fg)
	_ = ui.cutTop(column, sectionGap)
	if made.isStillListed {
		serverSettingsWrapped(ctx, column, NEW_ACCOUNT_STILL_LISTED_TEXT, theme.warning)
		_ = ui.cutTop(column, sectionGap)
	}
	if len(made.backup) > 0 {
		saved := fmt.tprintf(NEW_ACCOUNT_OLD_FILE_TEXT, made.backup)
		serverSettingsWrapped(ctx, column, saved, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
	}
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	// It comes by itself, at the place of the button that was clicked.
	ui.beginGuard(ctx, ui.idOf("new-account-done-guard"))
	defer ui.endGuard(ctx)
	return serverSettingsButton(ctx, &row, ui.idOf("new-account-done"), "Done", .Primary)
}

// What an admin finds the account by in a list. In the temporary allocator.
@(private = "file")
newAccountNamesText :: proc(config: Config) -> string {
	name := common.nameInText(config.display_name)
	text := fmt.tprintf(NEW_ACCOUNT_TELL_NAME_TEXT, name)
	for server in config.servers {
		if len(server.display_name) > 0 {
			text = fmt.tprintf(
				"%s On %s it is %s.",
				text,
				common.nameInText(server.name),
				common.nameInText(server.display_name),
			)
		}
	}
	return text
}
