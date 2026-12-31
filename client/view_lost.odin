package client

import "core:fmt"
import "ui"

// The pages of Settings → Devices about a lost computer (#86 MD6), and the strip above the room
// that this computer writes nothing in. What they say and do is in lost_window.odin.
//
// Widget IDs, for the UI script: lost-stay, lost-undo and lost-tell with the number of the
// question, lost-all, lost-compare and lost-read with the number of the contact, lost-read-all,
// lost-back; tell-text, tell-send and tell-cancel; the strip's buttons are room-lost with a number
// (RoomLostAction).

viewLost :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (isBack: bool) {
	form := &state.devices
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	heading := "What a lost computer did"
	ui.labelFitted(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), heading, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	if len(form.done) > 0 {
		serverSettingsWrapped(ctx, column, form.done, theme.success)
		_ = ui.cutTop(column, sectionGap)
	}
	if len(form.problem) > 0 {
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
		_ = ui.cutTop(column, sectionGap)
	}

	places := buildLostPlaces(state)
	action: RoomLostAction
	clicked: RoomLostPlace
	allMayStay := false
	if len(places) > 0 {
		serverSettingsLabel(ctx, column, "In encrypted rooms")
		serverSettingsWrapped(ctx, column, DEVICES_LOST_ROOMS_TEXT, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
		// The question changes under the pointer once the log does (ui/guard.odin).
		ui.beginGuard(ctx, ui.idOf("lost-guard", lostPlacesNumber(places[:])))
		openCount := 0
		for view in places {
			openCount += int(view.place.status == .Open)
		}
		if openCount > 1 {
			row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
			label :: "All of these may stay"
			allMayStay = serverSettingsButton(ctx, &row, ui.idOf("lost-all"), label, .Plain)
			_ = ui.cutTop(column, sectionGap)
		}
		for view, index in places {
			if chosen := viewLostPlace(ctx, column, view, index); chosen != .None {
				action, clicked = chosen, view.place
			}
			_ = ui.cutTop(column, sectionGap)
		}
		ui.endGuard(ctx)
	}

	marks := buildLostMarks(state)
	compared, read: Maybe(LostMarkView)
	if len(marks) > 0 {
		serverSettingsLabel(ctx, column, "Contacts to compare again")
		serverSettingsWrapped(ctx, column, DEVICES_LOST_MARKS_TEXT, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
		for view, index in marks {
			serverSettingsWrapped(ctx, column, view.text, theme.fg)
			_ = ui.cutTop(column, labelGap)
			row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
			if serverSettingsButton(
				ctx,
				&row,
				ui.idOf("lost-compare", index),
				"Compare…",
				.Primary,
			) {
				compared = view
			}
			if serverSettingsButton(ctx, &row, ui.idOf("lost-read", index), "OK", .Plain) {
				read = view
			}
			_ = ui.cutTop(column, sectionGap)
		}
	}
	if len(places) == 0 && len(marks) == 0 {
		serverSettingsWrapped(ctx, column, DEVICES_LOST_NOTHING_TEXT, theme.fgMuted)
		_ = ui.cutTop(column, sectionGap)
	}
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	isBack = serverSettingsButton(ctx, &row, ui.idOf("lost-back"), "Back", .Plain)
	allRead := false
	if len(marks) > 1 {
		label :: "OK for all contacts"
		allRead = serverSettingsButton(ctx, &row, ui.idOf("lost-read-all"), label, .Plain)
	}

	switch {
	case allMayStay:
		State_answerAllRoomsLost(state)
		State_roomLogsTick(state)
	case action != .None:
		form.done, form.problem = "", ""
		State_runRoomLost(state, action, clicked)
	case compared != nil:
		mark := compared.?
		State_openVerifyDialog(state, mark.serverID, mark.userID)
	case read != nil:
		mark := read.?
		State_lostMarksRead(state, mark.serverID, mark.userID)
	case allRead:
		State_lostMarksRead(state)
	case:
		return isBack
	}
	ui.requestFrame(ctx)
	return isBack
}

// Another number once other questions stand there.
@(private = "file")
lostPlacesNumber :: proc(places: []LostPlaceView) -> (number: int) {
	for view in places {
		place := view.place
		for value in ([?]int{place.serverID, place.roomID, place.userID}) {
			number = number * 31 + value
		}
	}
	return number
}

// What the lost computer did, what becomes of the answer, and the two answers.
@(private = "file")
viewLostPlace :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: LostPlaceView,
	index: int,
) -> (
	action: RoomLostAction,
) {
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	serverSettingsWrapped(ctx, column, view.text, theme.fg)
	if len(view.answer) > 0 {
		color := view.place.status == .Undo ? theme.warning : theme.fgMuted
		serverSettingsWrapped(ctx, column, view.answer, color)
	}
	_ = ui.cutTop(column, labelGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	// What the user has answered already does nothing when it is clicked again.
	stayStyle, undoStyle := ServerSettingsButtonStyle.Plain, ServerSettingsButtonStyle.Danger
	#partial switch view.place.status {
	case .Stays:
		stayStyle = .Inactive
	case .Undo:
		undoStyle = .Inactive
	}
	if serverSettingsButton(ctx, &row, ui.idOf("lost-stay", index), view.stayText, stayStyle) &&
	   view.place.status != .Stays {
		action = .Stay
	}
	if len(view.undoText) > 0 &&
	   serverSettingsButton(ctx, &row, ui.idOf("lost-undo", index), view.undoText, undoStyle) &&
	   view.place.status != .Undo {
		action = .Undo
	}
	if len(view.tellText) > 0 {
		_ = ui.cutTop(column, labelGap)
		row = ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		if serverSettingsButton(
			ctx,
			&row,
			ui.idOf("lost-tell", index),
			view.tellText,
			.Primary,
		) {
			action = .Tell
		}
	}
	return
}

// The message to the members. isDone: back to the questions.
viewTellMembers :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) -> (isDone: bool) {
	form := &state.devices
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	members := State_roomMembersToTell(state, form.tellServerID, form.tellRoomID)
	room := State_roomNameInText(state, form.tellServerID, form.tellRoomID)
	heading := fmt.tprintf("Write to the members of %s", room)
	ui.labelFitted(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), heading, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	serverSettingsWrapped(
		ctx,
		column,
		State_membersInText(state, form.tellServerID, members[:]),
		theme.fg,
	)
	_ = ui.cutTop(column, labelGap)
	serverSettingsWrapped(ctx, column, DEVICES_TELL_TEXT, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)
	id := ui.idOf("tell-text")
	field := ui.cutTop(column, ui.textInputHeight(ctx, id, form.message[:], column.w))
	// Enter alone sends nothing: this goes to several people.
	_ = ui.textInput(ctx, id, field, &form.message, "What should they know?", TELL_TEXT_MAX_BYTES)
	if len(form.problem) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
	}
	_ = ui.cutTop(column, sectionGap)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	label := len(members) == 1 ? "Send it" : fmt.tprintf("Send it to %d members", len(members))
	send := serverSettingsButton(ctx, &row, ui.idOf("tell-send"), label, .Primary)
	isDone = serverSettingsButton(ctx, &row, ui.idOf("tell-cancel"), "Cancel", .Plain)
	if send {
		State_tellMembersConfirm(state)
		ui.requestFrame(ctx)
	}
	return isDone
}

// Why this computer writes nothing in the room, with what the user can do about it, along the top
// of area.
viewRoomLostStrip :: proc(
	state: ^State,
	ctx: ^ui.Context,
	area: ^ui.Rect,
	serverID, roomID: int,
) {
	strip := buildRoomLostStrip(state, serverID, roomID)
	if len(strip.text) == 0 {
		return
	}
	theme := ctx.theme
	padding := ui.dp(ctx, COMPOSER_PADDING)
	gap := ui.dp(ctx, PANEL_PADDING)
	accentW := ui.dp(ctx, 3)
	textW := area.w - padding * 4 - accentW
	textH := ui.wrappedTextHeight(ctx, strip.text, textW)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	widths: [ROOM_LOST_BUTTONS_MAX]f32
	for button, index in strip.buttons {
		size := ui.textSize(ui.textGet(ctx, 0, .Bold, button.text)).x
		widths[index] = min(size + padding * 2, textW)
	}
	rows := buttonRows(widths[:len(strip.buttons)], textW, gap)
	outer := ui.cutTop(area, textH + rows * (rowH + gap) + padding * 3)
	box := ui.shrinkXY(outer, padding, 0)
	box.y += padding
	box.h -= padding
	ui.fillRoundedRect(ctx, box, ui.dp(ctx, theme.cornerRadius), theme.elevated)
	ui.fillRect(ctx, ui.Rect{box.x, box.y, accentW, box.h}, theme.warning)
	content := ui.shrinkXY(box, padding, padding / 2)
	_ = ui.cutLeft(&content, accentW)
	ui.wrappedLabel(ctx, ui.cutTop(&content, textH), strip.text, theme.fg)
	question := strip.place.question
	ui.beginGuard(
		ctx,
		ui.idOf("room-lost-guard", serverID, roomID, question.userID, int(question.status)),
	)
	action: RoomLostAction
	row: ui.Rect
	for button, index in strip.buttons {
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
			color      = button.action == .Undo ? theme.danger : theme.fg,
		}
		id := ui.idOf("room-lost", int(button.action))
		if ui.button(ctx, id, rect, button.text, options) {
			action = button.action
		}
	}
	ui.endGuard(ctx)
	if action != .None {
		State_runRoomLost(state, action, strip.place)
		ui.requestFrame(ctx)
	}
}
