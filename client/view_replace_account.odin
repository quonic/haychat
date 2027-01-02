package client

import "../common"
import "ui"

// The panel under a member's row that puts somebody's new account in the place of this old one
// (protocol 62, #467, replace_account.odin): choose the account, see what would change, and what
// was done.
//
// Widget IDs, all with the server ID and then the old account's: admin-member-new-account (the
// row's button); admin-new-account-search, admin-new-account-choice (then the account's ID),
// admin-new-account-previous, admin-new-account-next, admin-new-account-close (Cancel, and Close
// after the change); admin-new-account-confirm, admin-new-account-back; admin-new-account-add
// (then the room's ID).

ReplaceAccountActionKind :: enum u8 {
	None,
	Toggle, // The row's button
	Choose,
	Page,
	Back,
	Confirm,
	Close,
	AddToRoom,
}

ReplaceAccountAction :: struct {
	kind:   ReplaceAccountActionKind,
	userID: int, // The old account's, for Choose the new one's
	page:   int,
	roomID: int,
}

// "Has a new account…", at the right end of the line with the member's name.
viewReplaceAccountButton :: proc(
	ctx: ^ui.Context,
	line: ^ui.Rect,
	member: AdminMemberRow,
	serverID: int,
) -> (
	action: ReplaceAccountAction,
) {
	control := member.controls.newAccount
	if control.hidden {
		return
	}
	width := ui.textSize(ui.textGet(ctx, 0, .Regular, control.label)).x
	width += ui.dp(ctx, ctx.theme.padding * 3)
	rect := ui.cutRight(line, min(width, line.w))
	_ = ui.cutRight(line, ui.dp(ctx, PANEL_PADDING))
	id := ui.idOf("admin-member-new-account", serverID, member.userID)
	if adminButton(ctx, &rect, id, control) {
		action = {kind = .Toggle, userID = member.userID}
	}
	return
}

// Draws the open panel of member's row.
viewReplaceAccountPanel :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	member: AdminMemberRow,
	serverID: int,
) -> (
	action: ReplaceAccountAction,
) {
	view := member.newAccountView
	padding := ui.dp(ctx, PANEL_PADDING * 1.5)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	innerW := column.w - padding * 2
	heightOf :: proc(ctx: ^ui.Context, text: string, width, gap: f32) -> f32 {
		return len(text) > 0 ? ui.wrappedTextHeight(ctx, text, width) + gap : 0
	}

	// The box is drawn first, so its height is added up first, in the order of what follows.
	boxH := padding * 2 + ui.lineHeight(ctx, .Bold) + labelGap
	searchID := ui.idOf("admin-new-account-search", serverID, member.userID)
	form := &state.serverSettings.newAccount
	searchH := ui.textInputHeight(ctx, searchID, form.search[:], innerW)
	switch view.stage {
	case .Choose:
		boxH += heightOf(ctx, view.note, innerW, labelGap) + searchH + labelGap
		boxH += f32(len(view.choices)) * rowH + heightOf(ctx, view.emptyNote, innerW, labelGap)
		if view.pager.pageCount > 1 {
			boxH += rowH
		}
	case .Check, .Done:
		boxH += ui.lineHeight(ctx) + labelGap
		boxH += heightOf(ctx, view.adminText, innerW, labelGap)
		for text in view.lines {
			boxH += heightOf(ctx, text, innerW, labelGap)
		}
		if view.canConfirm {
			boxH += heightOf(ctx, REPLACE_ACCOUNT_CARE_TEXT, innerW, labelGap) + labelGap
		}
		boxH += heightOf(ctx, view.roomsNote, innerW, labelGap)
		for room in view.rooms {
			boxH += replaceAccountRoomHeight(ctx, room, innerW)
		}
		boxH += heightOf(ctx, view.warning, innerW, labelGap)
	}
	boxH += heightOf(ctx, view.status, innerW, labelGap) + labelGap + rowH

	inner := adminBox(ctx, column, boxH)
	text :: proc(ctx: ^ui.Context, inner: ^ui.Rect, text: string, color: ui.Color) {
		if len(text) > 0 {
			serverSettingsWrapped(ctx, inner, text, color)
			_ = ui.cutTop(inner, ui.dp(ctx, SETTINGS_LABEL_GAP))
		}
	}
	ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx, .Bold)), view.title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&inner, labelGap)
	switch view.stage {
	case .Choose:
		text(ctx, &inner, view.note, ctx.theme.fgMuted)
		input := serverSettingsInput(
			ctx,
			ui.cutTop(&inner, searchH),
			searchID,
			&form.search,
			"Search by name",
			ADMIN_MEMBERS_SEARCH_MAX_BYTES,
		)
		if input.changed {
			State_replaceAccountSearchChanged(state)
			ui.requestFrame(ctx)
		}
		_ = ui.cutTop(&inner, labelGap)
		for choice in view.choices {
			row := ui.cutTop(&inner, rowH)
			if viewReplaceAccountChoice(ctx, row, choice, serverID, member.userID) {
				action = {kind = .Choose, userID = choice.userID}
			}
		}
		text(ctx, &inner, view.emptyNote, ctx.theme.fgMuted)
		if view.pager.pageCount > 1 {
			line := ui.cutTop(&inner, rowH)
			previousID := ui.idOf("admin-new-account-previous", serverID, member.userID)
			nextID := ui.idOf("admin-new-account-next", serverID, member.userID)
			if page, clicked := viewAdminPager(ctx, &line, view.pager, previousID, nextID);
			   clicked {
				action = {kind = .Page, page = page}
			}
		}
	case .Check, .Done:
		account := ui.cutTop(&inner, ui.lineHeight(ctx))
		ui.pushClip(ctx, account)
		ui.label(ctx, account, view.account, ctx.theme.fg)
		ui.popClip(ctx)
		_ = ui.cutTop(&inner, labelGap)
		text(ctx, &inner, view.adminText, ctx.theme.warning)
		for line in view.lines {
			text(ctx, &inner, line, ctx.theme.fgMuted)
		}
		if view.canConfirm {
			_ = ui.cutTop(&inner, labelGap)
			text(ctx, &inner, REPLACE_ACCOUNT_CARE_TEXT, ctx.theme.fg)
		}
		text(ctx, &inner, view.roomsNote, ctx.theme.fg)
		for room in view.rooms {
			if viewReplaceAccountRoom(ctx, &inner, room, serverID, member.userID) {
				action = {kind = .AddToRoom, roomID = room.roomID}
			}
		}
		text(ctx, &inner, view.warning, ctx.theme.warning)
	}
	text(ctx, &inner, view.status, view.isError ? ctx.theme.danger : ctx.theme.fgMuted)
	_ = ui.cutTop(&inner, labelGap)

	buttons := ui.cutTop(&inner, rowH)
	waiting := view.pending ? "Waiting for the server…" : ""
	if view.stage == .Check {
		// It comes up where the account was clicked, perhaps twice.
		confirmID := ui.idOf("admin-new-account-confirm", serverID, member.userID)
		if view.canConfirm {
			ui.beginGuard(ctx, ui.idOf("admin-new-account-guard", member.userID, form.newUserID))
			if serverSettingsButton(ctx, &buttons, confirmID, "Replace account", .DangerArmed) {
				action = {kind = .Confirm}
			}
			ui.endGuard(ctx)
		}
		backID := ui.idOf("admin-new-account-back", serverID, member.userID)
		if serverSettingsButton(ctx, &buttons, backID, "Back", .Plain, waiting) {
			action = {kind = .Back}
		}
		return
	}
	closeID := ui.idOf("admin-new-account-close", serverID, member.userID)
	label := view.stage == .Done ? "Close" : "Cancel"
	if serverSettingsButton(ctx, &buttons, closeID, label, .Plain, waiting) {
		action = {kind = .Close}
	}
	return
}

// One account to choose: its name, and at the right whether it is online and when it was made.
@(private = "file")
viewReplaceAccountChoice :: proc(
	ctx: ^ui.Context,
	row: ui.Rect,
	choice: ReplaceAccountChoice,
	serverID, oldUserID: int,
) -> bool {
	id := ui.idOf("admin-new-account-choice", serverID, oldUserID, choice.userID)
	clicked := ui.button(ctx, id, row, "", ui.ButtonOptions{align = .Left})
	line := row
	pad := ui.dp(ctx, ctx.theme.padding)
	_ = ui.cutLeft(&line, pad)
	_ = ui.cutRight(&line, pad)
	detailW := ui.textSize(ui.textGet(ctx, 0, .Regular, choice.detail)).x
	if len(choice.detail) > 0 {
		ui.label(ctx, ui.cutRight(&line, detailW), choice.detail, ctx.theme.fgMuted)
		_ = ui.cutRight(&line, pad)
	}
	ui.pushClip(ctx, line)
	ui.label(ctx, line, choice.label, ctx.theme.fg)
	ui.popClip(ctx)
	return clicked
}

@(private = "file")
replaceAccountRoomTextWidth :: proc(
	ctx: ^ui.Context,
	room: ReplaceAccountRoomRow,
	width: f32,
) -> f32 {
	if room.add.hidden {
		return width
	}
	buttonW := ui.textSize(ui.textGet(ctx, 0, .Regular, room.add.label)).x
	return width - buttonW - ui.dp(ctx, ctx.theme.padding * 3 + PANEL_PADDING)
}

@(private = "file")
replaceAccountRoomHeight :: proc(ctx: ^ui.Context, room: ReplaceAccountRoomRow, width: f32) -> f32 {
	textH := ui.wrappedTextHeight(ctx, room.text, replaceAccountRoomTextWidth(ctx, room, width))
	return max(textH, room.add.hidden ? 0 : ui.dp(ctx, ROW_HEIGHT)) + ui.dp(ctx, SETTINGS_LABEL_GAP)
}

// An encrypted room that is left to do, with "Add" where this admin can. True when it was clicked.
@(private = "file")
viewReplaceAccountRoom :: proc(
	ctx: ^ui.Context,
	inner: ^ui.Rect,
	room: ReplaceAccountRoomRow,
	serverID, oldUserID: int,
) -> (
	clicked: bool,
) {
	textW := replaceAccountRoomTextWidth(ctx, room, inner.w)
	row := ui.cutTop(inner, replaceAccountRoomHeight(ctx, room, inner.w))
	_ = ui.cutBottom(&row, ui.dp(ctx, SETTINGS_LABEL_GAP))
	textRect := ui.cutLeft(&row, textW)
	textH := ui.wrappedTextHeight(ctx, room.text, textW)
	_ = ui.cutTop(&textRect, (textRect.h - textH) / 2)
	ui.wrappedLabel(ctx, textRect, room.text, ctx.theme.fgMuted)
	_ = ui.cutLeft(&row, ui.dp(ctx, PANEL_PADDING))
	button := ui.cutTop(&row, ui.dp(ctx, ROW_HEIGHT))
	id := ui.idOf("admin-new-account-add", serverID, oldUserID, room.roomID)
	return adminButton(ctx, &button, id, room.add)
}

// Runs what the button or the panel asked for.
runReplaceAccountAction :: proc(state: ^State, serverID: int, action: ReplaceAccountAction) {
	form := &state.serverSettings.newAccount
	switch action.kind {
	case .None:
	case .Toggle:
		if form.oldUserID == action.userID {
			State_closeReplaceAccount(state)
		} else {
			State_openReplaceAccount(state, serverID, action.userID)
		}
	case .Choose:
		State_chooseReplaceAccount(state, action.userID)
	case .Page:
		form.page = max(0, action.page)
	case .Back:
		State_forgetReplaceAccountChoice(state)
	case .Confirm:
		State_confirmReplaceAccount(state)
	case .Close:
		State_closeReplaceAccount(state)
	case .AddToRoom:
		State_addReplaceAccountToRoom(state, action.roomID)
	}
}
