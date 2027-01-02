package client

import "../common"
import "core:fmt"
import "ui"

// Settings → Devices (#86 MD5) and the notice about this account's computers above the panes. What
// they say and do is in devices_window.odin.
//
// Widget IDs, for the UI script: devices-add, devices-rename and devices-remove with the row's
// number, devices-name, devices-name-save, devices-name-cancel, devices-choose with the row's
// number, devices-choose-confirm, devices-lost, devices-past; the notice's buttons are
// device-notice with a number (OwnDeviceAnswer). Those of the pages about a removal are in
// view_removal.odin, and those of a new account in view_new_account.odin.

DEVICES_INTRO ::
	"You can use your account on up to five computers. Each one has keys of its own. The names are " +
	"only for you: no server and none of your contacts gets them."

DEVICES_CHOICE_TEXT ::
	"At once the one that goes can no longer sign in or read new messages. That cannot be undone: " +
	"to use it again, you add it like a new one. If it was lost or stolen, say so afterwards under " +
	"Removed computers…"

@(private = "file")
DevicesAction :: enum u8 {
	None,
	AskName,
	AskRemove,
	Add,
	Pick,
	Replace,
	SaveName,
	Back,
	Notice,
	Passphrase, // PassphraseListAction
	Lost,
	Removed,
	AskNewAccount,
	NewAccount, // Back to its page
}

@(private = "file")
DevicesClick :: struct {
	action: DevicesAction,
	device: common.DevicePublicKeyBytes,
	answer: OwnDeviceAnswer,
	about:  PassphraseListAction,
}

viewDevices :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) {
	form := &state.devices
	if form.page == .Kept {
		// It scrolls by itself.
		if viewKept(state, ctx, area) {
			State_devicesShowPage(state, .List)
			ui.requestFrame(ctx)
		}
		return
	}
	scrollID := ui.idOf("settings-devices")
	if form.scrollToTop {
		form.scrollToTop = false
		ui.scrollToTop(ctx, scrollID)
	}
	offset := ui.scrollBegin(ctx, scrollID, area, form.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	notice := State_ownDeviceNotice(state)
	click: DevicesClick
	switch form.page {
	case .List:
		click = viewDevicesList(state, ctx, &column, notice)
	case .Rename:
		click.action = viewDevicesName(state, ctx, &column)
	case .Remove:
		if viewDevicesRemoval(state, ctx, &column) {
			click.action = .Back
		}
	case .LockedOut:
		viewLockedOut(state, ctx, &column)
	case .Removed:
		if viewRemovedDevices(state, ctx, &column) {
			click.action = .Back
		}
	case .Add:
		if viewAddComputer(state, ctx, &column, scrollID, area) {
			click.action = .Back
		}
	case .Protect, .Passphrase:
		if viewAccountPassphrase(state, ctx, &column) {
			click.action = .Back
		}
	case .OldFiles:
		if viewOldKeyFiles(state, ctx, &column) {
			click.action = .Back
		}
	case .Lost:
		if viewLost(state, ctx, &column) {
			click.action = .Back
		}
	case .Tell:
		if viewTellMembers(state, ctx, &column) {
			click.action = .Lost
		}
	case .NotMine:
		if viewNotMine(state, ctx, &column) {
			click.action = .Back
		}
	case .NewAccount:
		if viewNewAccount(state, ctx, &column) {
			click.action = .Back
		}
	case .NewAccountBackup:
		if viewNewAccountBackup(state, ctx, &column, scrollID, area) {
			click.action = .NewAccount
		}
	case .NewAccountDone:
		if viewNewAccountDone(state, ctx, &column) {
			click.action = .Back
		}
	case .Delete:
		if viewDeleteEverything(state, ctx, &column) {
			click.action = .Back
		}
	case .Kept:
	}
	contentH := column.y + ui.dp(ctx, SETTINGS_SECTION_GAP) - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != form.contentH {
		form.contentH = contentH
		ui.requestFrame(ctx)
	}

	switch click.action {
	case .None:
		return
	case .AskName:
		State_devicesAskName(state, click.device)
	case .AskRemove:
		State_devicesAskRemove(state, click.device)
	case .Pick:
		form.chosen = click.device
	case .Replace:
		State_devicesReplaceChosen(state)
	case .SaveName:
		State_devicesSaveName(state)
	case .Add:
		State_devicesAdd(state)
	case .Back:
		State_devicesShowPage(state, .List)
	case .Lost:
		State_devicesShowPage(state, .Lost)
	case .Removed:
		State_devicesShowPage(state, .Removed)
	case .AskNewAccount:
		State_askNewAccount(state)
	case .NewAccount:
		State_devicesShowPage(state, .NewAccount)
	case .Notice:
		State_answerDeviceNotice(state, notice, click.answer)
	case .Passphrase:
		switch click.about {
		case .None:
		case .Protect:
			State_askNewPassphrase(state)
		case .Try:
			State_askPassphrase(state, .Try)
		case .Files:
			State_devicesShowPage(state, .OldFiles)
		case .NotMine:
			State_showNotMine(state)
		}
	}
	ui.requestFrame(ctx)
}

@(private = "file")
viewDevicesList :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	notice: OwnDeviceNotice,
) -> (
	click: DevicesClick,
) {
	form := &state.devices
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	if len(form.done) > 0 {
		serverSettingsWrapped(ctx, column, form.done, theme.success)
		_ = ui.cutTop(column, sectionGap)
	}
	if len(form.problem) > 0 {
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
		_ = ui.cutTop(column, sectionGap)
	}
	if notice.kind != .None {
		if answer := viewDeviceNotice(ctx, column, notice, true); answer != .None {
			click = {
				action = .Notice,
				answer = answer,
			}
		}
		_ = ui.cutTop(column, sectionGap)
	}
	if State_devicesAsksWhich(state) {
		if choice := viewDevicesChoice(state, ctx, column); choice.action != .None {
			click = choice
		}
		return
	}

	serverSettingsLabel(ctx, column, "Your computers")
	serverSettingsWrapped(ctx, column, DEVICES_INTRO, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)
	rows := buildDeviceRows(state)
	// A computer that was removed signs nothing for the account.
	isRemoved := State_ownDeviceStanding(state) == .Removed
	canRemove := len(rows) > 1 && !isRemoved
	for row, index in rows {
		if action := viewDeviceRow(ctx, column, row, index, canRemove); action != .None {
			click = {
				action = action,
				device = row.deviceKey,
			}
		}
		_ = ui.cutTop(column, labelGap * 2)
	}
	if isRemoved {
		_ = ui.cutTop(column, labelGap)
		if viewNewAccountSection(ctx, column) {
			click.action = .AskNewAccount
		}
		return
	}
	_ = ui.cutTop(column, labelGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if serverSettingsButton(ctx, &row, ui.idOf("devices-add"), "Add a computer…", .Primary) {
		click.action = .Add
	}
	if State_hasLostToShow(state) &&
	   serverSettingsButton(
		   ctx,
		   &row,
		   ui.idOf("devices-lost"),
		   "What a lost computer did…",
		   .Plain,
	   ) {
		click.action = .Lost
	}
	if len(buildRemovedDeviceRows(state)) > 0 {
		_ = ui.cutTop(column, labelGap)
		row = ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		label :: "Removed computers…"
		if serverSettingsButton(ctx, &row, ui.idOf("devices-past"), label, .Plain) {
			click.action = .Removed
		}
	}
	_ = ui.cutTop(column, sectionGap)
	if about := viewPassphraseSection(state, ctx, column); about != .None {
		click = {
			action = .Passphrase,
			about  = about,
		}
	}
	// The last thing on the page: nobody needs it every day.
	_ = ui.cutTop(column, sectionGap)
	if viewNewAccountSection(ctx, column) {
		click.action = .AskNewAccount
	}
	return
}

// One computer: its name with what is known of it below, and its buttons at the right.
@(private = "file")
viewDeviceRow :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	row: DeviceRowView,
	index: int,
	canRemove: bool,
) -> (
	action: DevicesAction,
) {
	theme := ctx.theme
	lineH := ui.lineHeight(ctx)
	buttonW := ui.dp(ctx, 88)
	gap := ui.dp(ctx, PANEL_PADDING)
	buttonsW := buttonW * 2 + gap
	textW := column.w - buttonsW - gap
	aboutH := ui.wrappedTextHeight(ctx, row.about, textW)
	hintH := len(row.hint) > 0 ? ui.wrappedTextHeight(ctx, row.hint, textW) : 0
	area := ui.cutTop(column, max(ui.dp(ctx, ROW_HEIGHT), lineH + aboutH + hintH))
	buttons := ui.cutRight(&area, buttonsW)
	buttons.h = ui.dp(ctx, ROW_HEIGHT)
	_ = ui.cutRight(&area, gap)
	ui.labelFitted(ctx, ui.cutTop(&area, lineH), row.title, theme.fg, .Bold)
	ui.wrappedLabel(ctx, ui.cutTop(&area, aboutH), row.about, theme.fgMuted)
	if hintH > 0 {
		ui.wrappedLabel(ctx, ui.cutTop(&area, hintH), row.hint, theme.warning)
	}
	if ui.button(
		ctx,
		ui.idOf("devices-rename", index),
		ui.cutLeft(&buttons, buttonW),
		"Rename…",
		{align = .Center, background = theme.hover},
	) {
		action = .AskName
	}
	_ = ui.cutLeft(&buttons, gap)
	// This one is removed on another computer.
	if canRemove && !row.isThis {
		if ui.button(
			ctx,
			ui.idOf("devices-remove", index),
			ui.cutLeft(&buttons, buttonW),
			"Remove…",
			{align = .Center, background = theme.hover, color = theme.danger},
		) {
			action = .AskRemove
		}
	}
	return
}

// Which one do you not use any more? A click picks one, and the button below removes it. It comes
// by itself, and its button does nothing before one is picked.
@(private = "file")
viewDevicesChoice :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	click: DevicesClick,
) {
	chosen, hasChosen := state.devices.chosen.?
	for row, index in buildDeviceRows(state) {
		// A copy still has the keys of the computer that it is a copy of. What is on the list is
		// that other one.
		title := row.isThis ? "The computer that this one is a copy of" : row.title
		id := ui.idOf("devices-choose", index)
		isChosen := hasChosen && chosen == row.deviceKey
		// The whole name: two may differ only in the last letters, and no page asks again.
		if adminCheckbox(ctx, column, id, title, isChosen, true, isWhole = true) {
			click = {
				action = .Pick,
				device = row.deviceKey,
			}
		}
		if !row.isThis {
			about := column^
			_ = ui.cutLeft(&about, adminCheckboxLabelInset(ctx))
			aboutH := ui.wrappedTextHeight(ctx, row.about, about.w)
			about.h = aboutH
			ui.wrappedLabel(ctx, about, row.about, ctx.theme.fgMuted)
			_ = ui.cutTop(column, aboutH)
		}
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	serverSettingsWrapped(ctx, column, DEVICES_CHOICE_TEXT, ctx.theme.fgMuted)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	style := hasChosen ? ServerSettingsButtonStyle.DangerArmed : .Inactive
	label :: "Remove it and use this computer"
	if serverSettingsButton(ctx, &row, ui.idOf("devices-choose-confirm"), label, style) &&
	   hasChosen {
		click.action = .Replace
	}
	return
}

@(private = "file")
viewDevicesName :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	action: DevicesAction,
) {
	form := &state.devices
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	serverSettingsLabel(ctx, column, "What do you call this computer?")
	fieldID := ui.idOf("devices-name")
	field := ui.cutTop(column, ui.textInputHeight(ctx, fieldID, form.name[:], column.w))
	placeholder := "e.g. Laptop"
	if serverSettingsField(ctx, field, fieldID, &form.name, placeholder, DEVICE_NAME_MAX_BYTES) {
		action = .SaveName
	}
	_ = ui.cutTop(column, labelGap)
	note := "Only you see this name, on all of your computers. No server can read it."
	serverSettingsWrapped(ctx, column, note, ctx.theme.fgMuted)
	if len(form.problem) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.problem, ctx.theme.danger)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if serverSettingsButton(ctx, &row, ui.idOf("devices-name-save"), "Save", .Primary) {
		action = .SaveName
	}
	if serverSettingsButton(ctx, &row, ui.idOf("devices-name-cancel"), "Cancel", .Plain) {
		action = .Back
	}
	return
}

// ── The notice ───────────────────────────────────────────────────

@(private = "file")
DEVICE_NOTICE_BUTTONS_MAX :: 3

@(private = "file")
DeviceNoticeButton :: struct {
	answer: OwnDeviceAnswer,
	text:   string,
}

// On the page itself the way there has no button.
@(private = "file")
deviceNoticeButtons :: proc(
	notice: OwnDeviceNotice,
	inSettings: bool,
) -> (
	buttons: [dynamic; DEVICE_NOTICE_BUTTONS_MAX]DeviceNoticeButton,
) {
	switch notice.kind {
	case .None:
	case .Removed:
		if notice.needsNew {
			append(&buttons, DeviceNoticeButton{.NewAccount, "Make a new account…"})
		} else if notice.canReturn {
			append(&buttons, DeviceNoticeButton{.AddAgain, "Add this computer again"})
		}
		append(&buttons, DeviceNoticeButton{.ReadKept, "Keep my messages and read them…"})
		append(&buttons, DeviceNoticeButton{.DeleteAll, "Delete everything on this computer…"})
	case .Returnable:
		append(&buttons, DeviceNoticeButton{.AddAgain, "Add this computer again"})
		append(&buttons, DeviceNoticeButton{.ReadKept, "Read my messages…"})
	case .Offered:
		append(&buttons, DeviceNoticeButton{.ItWasMe, "Yes, it was me"})
		append(&buttons, DeviceNoticeButton{.No, "No, it was not me"})
	case .WhichGoes:
		if !inSettings {
			append(&buttons, DeviceNoticeButton{.Choose, "Choose…"})
		}
	case .Copy:
		append(&buttons, DeviceNoticeButton{.Yes, "Yes, make this one a device of its own"})
		append(&buttons, DeviceNoticeButton{.No, "No, this is the only one"})
	case .BecameDevice:
		append(&buttons, DeviceNoticeButton{.ShowDevices, inSettings ? "OK" : "See your devices"})
		append(&buttons, DeviceNoticeButton{.OtherIsGone, "The other one no longer exists"})
	case .Added, .NewKey:
		append(&buttons, DeviceNoticeButton{.ItWasMe, "It was me"})
		append(&buttons, DeviceNoticeButton{.RemoveIt, "Remove it…"})
	case .PlaceFree, .Join, .Gone:
		append(&buttons, DeviceNoticeButton{.EnterPassphrase, "Enter the passphrase…"})
	case .Protect:
		append(&buttons, DeviceNoticeButton{.Protect, "Set a passphrase…"})
		if !notice.stays {
			append(&buttons, DeviceNoticeButton{.NotNow, "Not now"})
		}
	case .Changed:
		append(&buttons, DeviceNoticeButton{.NotNow, "OK"})
	case .KeyMissing:
		append(&buttons, DeviceNoticeButton{.Protect, "Choose a key backup…"})
		append(&buttons, DeviceNoticeButton{.NotNow, "Not now"})
	case .Elsewhere:
		if !inSettings {
			append(&buttons, DeviceNoticeButton{.ShowDevices, "See your devices"})
		}
		append(&buttons, DeviceNoticeButton{.NotNow, "Not now"})
	case .OldFiles:
		append(&buttons, DeviceNoticeButton{.ShowFiles, "Show them"})
		append(&buttons, DeviceNoticeButton{.NotNow, "Later"})
	case .Try:
		append(&buttons, DeviceNoticeButton{.Try, "Try it…"})
		append(&buttons, DeviceNoticeButton{.NotNow, "Later"})
	case .Lost:
		append(&buttons, DeviceNoticeButton{.ShowLost, "Show it…"})
	case .LostMarks:
		append(&buttons, DeviceNoticeButton{.ShowLost, "Show it…"})
		append(&buttons, DeviceNoticeButton{.NotNow, "OK"})
	}
	return
}

// How many rows the buttons take: one that does not fit beside the others begins the next.
buttonRows :: proc(widths: []f32, width, gap: f32) -> (rows: f32) {
	x: f32 = 0
	for buttonW in widths {
		if rows == 0 || x + gap + buttonW > width {
			rows += 1
			x = buttonW
		} else {
			x += gap + buttonW
		}
	}
	return
}

// The notice in a box along the top of area, and its answers. It comes by itself, so its buttons
// wait a moment (ui/guard.odin). Returns what was clicked.
@(private = "file")
viewDeviceNotice :: proc(
	ctx: ^ui.Context,
	area: ^ui.Rect,
	notice: OwnDeviceNotice,
	inSettings: bool,
) -> (
	answer: OwnDeviceAnswer,
) {
	theme := ctx.theme
	padding := ui.dp(ctx, COMPOSER_PADDING)
	gap := ui.dp(ctx, PANEL_PADDING)
	accentW := ui.dp(ctx, 3)
	inset := inSettings ? 0 : padding
	textW := area.w - inset * 2 - padding * 2 - accentW
	buttons := deviceNoticeButtons(notice, inSettings)
	widths: [DEVICE_NOTICE_BUTTONS_MAX]f32
	for button, index in buttons {
		size := ui.textSize(ui.textGet(ctx, 0, .Bold, button.text)).x
		widths[index] = min(size + ui.dp(ctx, theme.padding * 4), textW)
	}
	rows := buttonRows(widths[:len(buttons)], textW, gap)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	titleH := ui.wrappedTextHeight(ctx, notice.title, textW, .Bold)
	textH := ui.wrappedTextHeight(ctx, notice.text, textW)
	box := ui.cutTop(area, titleH + textH + rows * (rowH + gap) + padding + inset * 2)
	box = ui.shrinkXY(box, inset, 0)
	box.y += inset
	box.h -= inset * 2
	ui.fillRoundedRect(ctx, box, ui.dp(ctx, theme.cornerRadius), theme.elevated)
	accent := theme.warning
	#partial switch notice.kind {
	case .BecameDevice, .PlaceFree, .Try:
		accent = theme.primary
	}
	ui.fillRect(ctx, ui.Rect{box.x, box.y, accentW, box.h}, accent)

	content := ui.shrinkXY(box, padding, padding / 2)
	_ = ui.cutLeft(&content, accentW)
	ui.wrappedLabel(ctx, ui.cutTop(&content, titleH), notice.title, theme.fg, .Bold)
	ui.wrappedLabel(ctx, ui.cutTop(&content, textH), notice.text, theme.fg)
	// Of the offered key two bytes of its signature: another copy is another question.
	guard := ui.idOf(
		"device-notice-guard",
		int(notice.kind),
		int(notice.device[0]),
		int(notice.offered[len(notice.offered) - 1]),
		int(notice.offered[len(notice.offered) - 20]),
	)
	ui.beginGuard(ctx, guard)
	defer ui.endGuard(ctx)
	row: ui.Rect
	for button, index in buttons {
		if index == 0 || row.w < widths[index] {
			_ = ui.cutTop(&content, gap)
			row = ui.cutTop(&content, rowH)
		}
		rect := ui.cutLeft(&row, widths[index])
		_ = ui.cutLeft(&row, gap)
		options := ui.ButtonOptions {
			align      = .Center,
			font       = .Bold,
			background = theme.hover,
		}
		if ui.button(ctx, ui.idOf("device-notice", int(button.answer)), rect, button.text, options) {
			answer = button.answer
		}
	}
	return
}

// The notice above the sidebar and the pane, over the whole width: it is about the account, and
// not about the server that is shown. Settings → Devices has it as well.
viewOwnDeviceNotice :: proc(state: ^State, ctx: ^ui.Context, area: ^ui.Rect) {
	notice := State_ownDeviceNotice(state)
	if notice.kind == .None {
		return
	}
	if answer := viewDeviceNotice(ctx, area, notice, false); answer != .None {
		State_answerDeviceNotice(state, notice, answer)
		ui.requestFrame(ctx)
	}
}
