package client

import "../common"
import "core:fmt"
import "ui"

// What Settings → Devices shows of a passphrase that was set on another computer and that this one
// has not taken (#463): a part of the list while that is so, and the page for a user who did not
// set it. What they say and do is in offered_key.odin.
//
// Widget IDs, for the UI script: passphrase-not-mine in the list; not-mine-remove with the row's
// number, not-mine-new-account, not-mine-it-was-me and not-mine-back on the page.

// Whether the user wants to see what there is to do.
viewOfferedKeyNote :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (show: bool) {
	offered, answer := Config_offeredKey(state.config)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	switch answer {
	case .None:
		return false
	case .Open:
		note :=
			"A new passphrase was set on another computer. Say above whether it was you. Until then " +
			"it does not work here."
		serverSettingsWrapped(ctx, column, note, ctx.theme.warning)
		_ = ui.cutTop(column, labelGap * 2)
	case .Refused:
		note := fmt.tprintf(
			"A new passphrase was set on another computer%s. You said that it was not you, so it " +
			"does not work here.",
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
	serverSettingsWrapped(ctx, column, NOT_MINE_ABOUT, theme.fg)
	_ = ui.cutTop(column, sectionGap)

	serverSettingsWrapped(ctx, column, NOT_MINE_REMOVE_TEXT, theme.fg)
	if State_accountKeyIsMissing(state) {
		serverSettingsWrapped(ctx, column, NOT_MINE_MISSING_TEXT, theme.warning)
	}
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
	for text, index in NOT_MINE_STEPS {
		_ = ui.cutTop(column, sectionGap)
		serverSettingsWrapped(ctx, column, text, theme.fg)
		if index != NOT_MINE_NEW_ACCOUNT_STEP {
			continue
		}
		_ = ui.cutTop(column, labelGap)
		buttons := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		id := ui.idOf("not-mine-new-account")
		if serverSettingsButton(ctx, &buttons, id, NEW_ACCOUNT_BUTTON, .Plain) {
			State_askNewAccount(state)
			ui.requestFrame(ctx)
			return false
		}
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
