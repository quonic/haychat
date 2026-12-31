package client

import "core:fmt"
import "ui"

// The pages of Settings → Devices about taking a computer off the account (#86 MD6). What they say
// and do is in removal_window.odin.
//
// Widget IDs, for the UI script: remove-lost, remove-unused, remove-no-day, remove-day,
// remove-day-text, devices-remove-confirm and devices-remove-cancel, with the ones of the
// passphrase (view_account_passphrase.odin); contacts-text, contacts-send and contacts-later;
// others-remove with the number of the row, after a restore; removed-lost and removed-tell with the
// number of the row, and removed-back.

// The page that asks. Returns whether it is done with.
viewDevicesRemoval :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	back: bool,
) {
	form := &state.devices
	ask := &state.passphrase
	removal := &form.removal
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	title := State_deviceTitle(state, form.device)
	if title == DEVICE_WITHOUT_NAME {
		title = "this device"
	}
	heading := "Remove %s?"
	if removal.isAgain {
		heading = "Since when was %s lost?"
	} else if removal.isLater {
		heading = "Was %s lost or stolen?"
	}
	removalHeading(ctx, column, fmt.tprintf(heading, title))
	rows := removal.isLater ? buildRemovedDeviceRows(state) : buildDeviceRows(state)
	for row in rows {
		if row.deviceKey == form.device {
			serverSettingsWrapped(ctx, column, row.about, theme.fgMuted)
			_ = ui.cutTop(column, sectionGap)
		}
	}

	if removal.isLater {
		about := removal.isAgain ? DEVICE_LOST_AGAIN_TEXT : DEVICE_LOST_LATER_TEXT
		serverSettingsWrapped(ctx, column, about, theme.fg)
	} else {
		if viewRemovalWhy(ctx, column, removal, "Yes, or I do not know it") {
			form.problem = ""
		}
		viewWhatRemovalDoes(state, ctx, column, removal.why)
	}
	_ = ui.cutTop(column, sectionGap)
	entered := false
	if removal.why == .Lost {
		changed: bool
		changed, entered = viewRemovalDay(ctx, column, removal)
		if changed {
			form.problem = ""
		}
	}
	action := PassphraseAction.None
	if removal.why != .Unanswered && State_removalNeedsPassphrase(state) {
		typed: bool
		action, typed = viewPassphraseOfNow(state, ctx, column, "Your account's passphrase")
		entered |= typed
	}
	for problem in ([2]string{form.problem, ask.problem}) {
		if len(problem) > 0 {
			serverSettingsWrapped(ctx, column, problem, theme.danger)
			_ = ui.cutTop(column, sectionGap)
		}
	}

	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	style := ServerSettingsButtonStyle.DangerArmed
	if removal.why == .Unanswered || ask.job != nil {
		style = .Inactive
	}
	label := "Remove it"
	if removal.isAgain {
		label = "Save"
	} else if removal.isLater {
		label = "It was lost or stolen"
	}
	// Not with the second half of the click that opened it.
	ui.beginGuard(ctx, ui.idOf("devices-remove-guard", int(form.device[0])))
	if serverSettingsButton(ctx, &row, ui.idOf("devices-remove-confirm"), label, style) {
		entered = true
	}
	ui.endGuard(ctx)
	if ask.job != nil {
		ui.label(ctx, row, "One moment…", theme.fgMuted)
	} else if serverSettingsButton(ctx, &row, ui.idOf("devices-remove-cancel"), "Cancel", .Plain) {
		return true
	}
	if action != .None {
		runPassphraseAction(state, ctx, action)
	} else if entered {
		State_devicesRemove(state)
		ui.requestFrame(ctx)
	}
	return false
}

// What happens at the click, and what can still be changed afterwards.
@(private = "file")
viewWhatRemovalDoes :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	why: RemovalWhy,
) {
	if why == .Unanswered {
		return
	}
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	_ = ui.cutTop(column, labelGap)
	about := why == .Lost ? DEVICE_REMOVAL_LOST_TEXT : DEVICE_REMOVAL_TEXT
	serverSettingsWrapped(ctx, column, about, theme.fg)
	if servers := State_serversNotToldText(state); len(servers) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, servers, theme.warning)
	}
	if why == .Lost {
		return
	}
	_ = ui.cutTop(column, labelGap)
	serverSettingsWrapped(ctx, column, DEVICE_REMOVAL_SELL_TEXT, theme.fg)
	if State_isOnlyOneAfterwards(state) {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, DEVICE_ONLY_ONE_TEXT, theme.warning)
	}
}

// Was it lost or stolen? Whether that was answered now. Also asked by a restore
// (view_key_backup.odin).
viewRemovalWhy :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	removal: ^DeviceRemoval,
	yes: string,
) -> (
	changed: bool,
) {
	serverSettingsLabel(ctx, column, "Was it lost or stolen?")
	isLost, isUnused := removal.why == .Lost, removal.why == .Unused
	if removalChoice(ctx, column, "remove-lost", yes, isLost) {
		removal.why = .Lost
		changed = true
	}
	no :: "No, I do not use it any more"
	if removalChoice(ctx, column, "remove-unused", no, isUnused) {
		removal.why = .Unused
		changed = true
	}
	return
}

// Since when? unknownNote says what counts when the user does not know. entered is Enter in the
// field.
viewRemovalDay :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	removal: ^DeviceRemoval,
	unknownNote := "",
) -> (
	changed, entered: bool,
) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	serverSettingsLabel(ctx, column, "Since when might somebody else have had it?")
	if removalChoice(ctx, column, "remove-no-day", "I do not know", !removal.isDay) {
		removal.isDay = false
		changed = true
	}
	if removalChoice(ctx, column, "remove-day", "Since this day:", removal.isDay) {
		removal.isDay = true
		changed = true
	}
	note := len(unknownNote) > 0 ? unknownNote : DEVICE_LOST_NO_DAY_NOTE
	if removal.isDay {
		note = DEVICE_LOST_DAY_NOTE
		_ = ui.cutTop(column, labelGap)
		id := ui.idOf("remove-day-text")
		field := ui.cutTop(column, ui.textInputHeight(ctx, id, removal.day[:], column.w))
		entered = serverSettingsField(ctx, field, id, &removal.day, "2027-01-03", 16)
	}
	_ = ui.cutTop(column, labelGap)
	serverSettingsWrapped(ctx, column, note, theme.fgMuted)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	return
}

removalHeading :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	height := ui.wrappedTextHeight(ctx, text, column.w, .Bold)
	ui.wrappedLabel(ctx, ui.cutTop(column, height), text, ctx.theme.fg, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
}

// One of two answers. Whether it was clicked.
@(private = "file")
removalChoice :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	id, label: string,
	isChosen: bool,
) -> bool {
	if adminCheckbox(ctx, column, ui.idOf(id), label, isChosen, true) {
		ui.requestFrame(ctx)
		return true
	}
	return false
}

// What there is to know after a computer was lost, and a message to the user's contacts.
viewLockedOut :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) {
	form := &state.devices
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	title := State_deviceTitle(state, form.device)
	if title == DEVICE_WITHOUT_NAME {
		title = "The device"
	}
	// As it is now: the page is drawn again when a server has answered.
	isLockedOut := State_deviceIsLockedOut(state, form.device)
	heading := isLockedOut ? "%s is locked out." : "%s is removed from your account."
	removalHeading(ctx, column, fmt.tprintf(heading, title))
	about := isLockedOut ? DEVICE_LOCKED_OUT_TEXT : DEVICE_NOT_LOCKED_OUT_TEXT
	serverSettingsWrapped(ctx, column, about, theme.fg)
	for servers in ([2]string{State_serversNotToldText(state), State_serversToConfirmText(state)}) {
		if len(servers) > 0 {
			_ = ui.cutTop(column, labelGap)
			serverSettingsWrapped(ctx, column, servers, theme.warning)
		}
	}
	_ = ui.cutTop(column, sectionGap)
	warning := State_deviceRemovalWarning(state, form.device)
	serverSettingsWrapped(ctx, column, warning, theme.warning)
	_ = ui.cutTop(column, sectionGap)
	if State_isOnlyOneAfterwards(state) {
		serverSettingsWrapped(ctx, column, DEVICE_ONLY_ONE_NOW_TEXT, theme.warning)
		_ = ui.cutTop(column, sectionGap)
	}

	if form.asksOthers {
		viewOthersGone(state, ctx, column)
		if form.page != .LockedOut {
			return
		}
	}

	contacts := State_contactsToTell(state)
	if len(contacts) == 0 {
		if len(State_serversNotToldText(state)) > 0 {
			serverSettingsWrapped(ctx, column, DEVICE_LOST_TELL_LATER_TEXT, theme.fg)
			_ = ui.cutTop(column, sectionGap)
		}
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		if serverSettingsButton(ctx, &row, ui.idOf("contacts-later"), "Go on", .Primary) {
			form.asksOthers = false
			State_devicesAfterLost(state)
			ui.requestFrame(ctx)
		}
		return
	}
	serverSettingsLabel(ctx, column, "Tell your contacts now?")
	who := fmt.tprintf(
		"When you send it, this goes to %s as a direct message from you. Until then, a dishonest " +
		"server could keep from them that the computer was removed.",
		State_contactsInText(state, contacts[:]),
	)
	serverSettingsWrapped(ctx, column, who, theme.fg)
	_ = ui.cutTop(column, labelGap)
	id := ui.idOf("contacts-text")
	field := ui.cutTop(column, ui.textInputHeight(ctx, id, form.message[:], column.w))
	// Enter alone sends nothing: this goes to several people.
	_ = ui.textInput(ctx, id, field, &form.message, "What should they know?", TELL_TEXT_MAX_BYTES)
	if len(form.problem) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
	}
	_ = ui.cutTop(column, sectionGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	label := "Send it"
	if len(contacts) > 1 {
		label = fmt.tprintf("Send it to %d contacts", len(contacts))
	}
	// It takes the place of the button that removes.
	ui.beginGuard(ctx, ui.idOf("contacts-guard", int(form.device[0])))
	send := serverSettingsButton(ctx, &row, ui.idOf("contacts-send"), label, .Primary)
	later := serverSettingsButton(ctx, &row, ui.idOf("contacts-later"), "Not now", .Plain)
	ui.endGuard(ctx)
	switch {
	case send:
		State_tellContacts(state)
	case later:
		State_devicesAfterLost(state)
	case:
		return
	}
	form.asksOthers &&= form.page == .LockedOut
	ui.requestFrame(ctx)
}

// After a restore: which other computers the account has. The file knows only those from before it
// was made, and the others come with the first sign-in, while the page is open.
@(private = "file")
viewOthersGone :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	serverSettingsLabel(ctx, column, "Is another computer gone too?")
	rows := buildDeviceRows(state)
	hasOthers := false
	for row in rows {
		hasOthers ||= !row.isThis
	}
	if hasOthers {
		serverSettingsWrapped(ctx, column, DEVICES_OTHERS_TEXT, theme.fg)
		_ = ui.cutTop(column, labelGap)
	}
	for row, index in rows {
		if row.isThis {
			continue
		}
		ui.labelFitted(ctx, ui.cutTop(column, ui.lineHeight(ctx)), row.title, theme.fg, .Bold)
		serverSettingsWrapped(ctx, column, row.about, theme.fgMuted)
		_ = ui.cutTop(column, labelGap)
		buttons := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		if serverSettingsButton(ctx, &buttons, ui.idOf("others-remove", index), "Remove…", .Plain) {
			State_devicesAskRemove(state, row.deviceKey)
			ui.requestFrame(ctx)
			return
		}
		_ = ui.cutTop(column, labelGap)
	}
	if !State_hasHeardOfDevices(state) {
		serverSettingsWrapped(ctx, column, DEVICES_OTHERS_AWAITED_TEXT, theme.warning)
	} else if !hasOthers {
		serverSettingsWrapped(ctx, column, DEVICES_OTHERS_NONE_TEXT, theme.fgMuted)
	}
	_ = ui.cutTop(column, sectionGap)
}

// The computers that are off the account. Returns whether the page is done with.
viewRemovedDevices :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	back: bool,
) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	removalHeading(ctx, column, "Removed computers")
	about :: "Has one of them been lost or stolen, or was it already? Then say so here."
	serverSettingsWrapped(ctx, column, about, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)
	for row, index in buildRemovedDeviceRows(state) {
		ui.labelFitted(ctx, ui.cutTop(column, ui.lineHeight(ctx)), row.title, theme.fg, .Bold)
		serverSettingsWrapped(ctx, column, row.about, theme.fgMuted)
		_ = ui.cutTop(column, labelGap)
		buttons := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		label := row.isLost ? "Another day…" : "It was lost or stolen…"
		if serverSettingsButton(ctx, &buttons, ui.idOf("removed-lost", index), label, .Plain) {
			State_devicesAskRemove(state, row.deviceKey, .Lost)
			ui.requestFrame(ctx)
		}
		tellID := ui.idOf("removed-tell", index)
		if row.isLost &&
		   serverSettingsButton(ctx, &buttons, tellID, "Tell your contacts…", .Plain) {
			State_showLockedOut(state, row.deviceKey)
			ui.requestFrame(ctx)
		}
		_ = ui.cutTop(column, sectionGap)
	}
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	return serverSettingsButton(ctx, &row, ui.idOf("removed-back"), "Back", .Plain)
}
