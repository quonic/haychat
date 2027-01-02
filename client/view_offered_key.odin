package client

import "../common"
import "core:fmt"
import "ui"

// What Settings → Devices shows of a passphrase that was set on another computer and that this one
// has not taken (#463): a part of the list while that is so, and the page for a user who did not
// set it. What they say and do is in offered_key.odin.
//
// Widget IDs, for the UI script: passphrase-not-mine in the list; not-mine-remove with the row's
// number, not-mine-it-was-me and not-mine-back on the page.

// Whether the user wants to see what there is to do.
viewOfferedKeyNote :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (show: bool) {
	offered, answer := Config_offeredKey(state.config)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	switch answer {
	case .None:
		return false
	case .Open:
		note :=
			"Another computer has a new one. Until you have said above whether it was you who set " +
			"it, your account's key stays on this computer without a passphrase."
		if State_accountKeyIsMissing(state) {
			note = "Another computer has a new one. Say above whether it was you who set it."
		} else if Config_hasPassphrase(state.config) {
			note =
				"Another computer has a new one. Until you have said above whether it was you who " +
				"set it, the one from before goes on counting on this computer."
		}
		serverSettingsWrapped(ctx, column, note, ctx.theme.warning)
		_ = ui.cutTop(column, labelGap * 2)
	case .Refused:
		note := fmt.tprintf(
			"You said that it was not you who set the passphrase that came from another computer%s. " +
			"This computer did not take it.",
			offeredKeyDayText(offered),
		)
		serverSettingsWrapped(ctx, column, note, ctx.theme.warning)
		_ = ui.cutTop(column, labelGap * 2)
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		id := ui.idOf("passphrase-not-mine")
		show = serverSettingsButton(ctx, &row, id, "What you have to do…", .Primary)
		_ = ui.cutTop(column, labelGap * 2)
	}
	return
}

// DevicesPage.NotMine. Returns whether the page is done with.
viewNotMine :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (back: bool) {
	offered, answer := Config_offeredKey(state.config)
	if answer != .Refused {
		// It was the user after all, or there is another question now: the list has that.
		return true
	}
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	removalHeading(ctx, column, NOT_MINE_TITLE)
	about := State_accountKeyIsMissing(state) ? NOT_MINE_ABOUT_MISSING : NOT_MINE_ABOUT
	serverSettingsWrapped(ctx, column, about, theme.fg)
	_ = ui.cutTop(column, sectionGap)

	serverSettingsWrapped(ctx, column, NOT_MINE_REMOVE_TEXT, theme.fg)
	_ = ui.cutTop(column, labelGap)
	hasOthers := false
	for row, index in buildDeviceRows(state) {
		if row.isThis {
			continue
		}
		hasOthers = true
		_ = ui.cutTop(column, labelGap)
		ui.labelFitted(ctx, ui.cutTop(column, ui.lineHeight(ctx)), row.title, theme.fg, .Bold)
		serverSettingsWrapped(ctx, column, row.about, theme.fgMuted)
		if len(row.hint) > 0 {
			serverSettingsWrapped(ctx, column, row.hint, theme.warning)
		}
		_ = ui.cutTop(column, labelGap)
		buttons := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		id := ui.idOf("not-mine-remove", index)
		if serverSettingsButton(ctx, &buttons, id, "Remove…", .Danger) {
			State_devicesAskRemove(state, row.deviceKey, .Lost)
			ui.requestFrame(ctx)
			return false
		}
	}
	if !hasOthers {
		serverSettingsWrapped(ctx, column, NOT_MINE_NO_OTHER_TEXT, theme.fgMuted)
	}
	for text in ([3]string{NOT_MINE_ACCOUNT_TEXT, NOT_MINE_CONTACTS_TEXT, NOT_MINE_BAN_TEXT}) {
		_ = ui.cutTop(column, sectionGap)
		serverSettingsWrapped(ctx, column, text, theme.fg)
	}
	_ = ui.cutTop(column, sectionGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	back = serverSettingsButton(ctx, &row, ui.idOf("not-mine-back"), "Back", .Primary)
	// The button that was clicked to come here can have been at the same place.
	ui.beginGuard(ctx, ui.idOf("not-mine-guard"))
	isMine := serverSettingsButton(
		ctx,
		&row,
		ui.idOf("not-mine-it-was-me"),
		"It was me after all",
		.Plain,
	)
	ui.endGuard(ctx)
	if len(state.devices.problem) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, state.devices.problem, theme.danger)
	}
	if isMine {
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		devices := State_activeDevices(state, &buffer)
		device, _ := State_offeredKeyDevice(state, offered, devices)
		change := State_offeredKeyWasMine(state, offered, device)
		if change == .Done {
			State_devicesShowPage(state, .List)
		}
		state.devices.problem = deviceChangeText(change)
		ui.requestFrame(ctx)
	}
	return
}
