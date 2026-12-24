package client

import "../common"
import "ui"
import SDL "vendor:sdl3"

// Draws the edit and delete UI from message_edit_ui.odin (#76 M3). Widget IDs for GUI
// automation, rooms first and direct conversations second (server ID, then the room ID or the
// peer's user ID):
//
// - the inline edit field: room-edit-input / dm-edit-input, and the bar's ×: room-edit-cancel /
//   dm-edit-cancel (server, conversation);
// - a message's "(edited)" marker: room-edited / dm-edited (server, conversation, message ID),
//   and its open history: edit-history (message ID);
// - the Delete message… confirmation: message-delete-dialog (the overlay),
//   message-delete-confirm and message-delete-cancel (server);
// - the menu entries: menu-item with the ContextMenuAction value (EditMessage, DeleteMessage,
//   AdminDeleteMessage).

MESSAGE_DELETE_DIALOG_WIDTH :: 460
EDIT_HISTORY_WIDTH :: 380
// The share of the window's height the history may take before its rows scroll.
EDIT_HISTORY_MAX_HEIGHT_SHARE :: 0.7

@(private = "file")
editWidgetName :: proc(kind: common.ReadMarkerKind, room, direct: string) -> string {
	return kind == .Room ? room : direct
}

// The inline edit's field ID in a conversation.
messageEditInputID :: proc(
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> ui.ID {
	name := editWidgetName(kind, "room-edit-input", "dm-edit-input")
	return ui.idOf(name, serverID, conversationID)
}

// Draws the inline edit in the composer's place when one is open in this conversation: the
// "Editing message" bar with its ×, the status, and the edit field. Returns false (drawing
// nothing) when no edit is open here, so the caller draws its composer.
viewMessageEditComposer :: proc(
	state: ^State,
	ctx: ^ui.Context,
	area: ^ui.Rect,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> bool {
	State_messageEditPoll(state)
	editor := State_messageEditIn(state, serverID, kind, conversationID)
	if editor == nil {
		return false
	}
	padding := ui.dp(ctx, COMPOSER_PADDING)
	inputID := messageEditInputID(serverID, kind, conversationID)
	if editor.focusPending {
		editor.focusPending = false
		ui.focusTextInput(ctx, inputID)
	}
	inputW := area.w - padding * 2
	inputH := ui.textInputHeight(ctx, inputID, editor.text[:], inputW)
	inputRect := ui.shrink(ui.cutBottom(area, inputH + padding * 2), padding)
	result := ui.textInput(
		ctx,
		inputID,
		inputRect,
		&editor.text,
		MESSAGE_EDIT_PLACEHOLDER,
		common.CHAT_MESSAGE_MAX_BYTES,
	)

	if len(editor.status) > 0 {
		statusH := ui.wrappedTextHeight(ctx, editor.status, inputW)
		statusArea := ui.cutBottom(area, statusH)
		color := editor.statusError ? ctx.theme.danger : ctx.theme.fgMuted
		ui.wrappedLabel(ctx, ui.shrinkXY(statusArea, padding, 0), editor.status, color)
	}

	// The bar: a strip over the field with what is going on and how to leave it.
	barH := ui.dp(ctx, ROW_HEIGHT)
	bar := ui.shrinkXY(ui.cutBottom(area, barH), padding, 0)
	radius := ui.dp(ctx, ctx.theme.cornerRadius)
	ui.fillRoundedRect(ctx, bar, radius, ctx.theme.surface)
	content := ui.shrinkXY(bar, ui.dp(ctx, PANEL_PADDING), 0)
	cancelRect := ui.cutRight(&content, barH)
	cancelClicked := ui.button(
		ctx,
		ui.idOf(
			editWidgetName(kind, "room-edit-cancel", "dm-edit-cancel"),
			serverID,
			conversationID,
		),
		cancelRect,
		"×",
		{align = .Center, color = ctx.theme.fgMuted},
	)
	titleW := ui.textSize(ui.textGet(ctx, 0, .Bold, MESSAGE_EDIT_BAR_TITLE)).x
	ui.label(ctx, ui.cutLeft(&content, titleW), MESSAGE_EDIT_BAR_TITLE, ctx.theme.primary, .Bold)
	_ = ui.cutLeft(&content, ui.dp(ctx, PANEL_PADDING * 2))
	ui.label(ctx, content, MESSAGE_EDIT_BAR_HINT, ctx.theme.fgMuted)

	// After drawing: each may close the editor.
	switch {
	case cancelClicked || result.escaped:
		State_cancelMessageEdit(state)
		ui.requestFrame(ctx)
	case result.entered:
		State_submitMessageEdit(state)
		ui.requestFrame(ctx)
	}
	return true
}

// After a conversation's composer was drawn, with its result: Up in the empty composer edits
// this account's newest editable message there.
viewComposerEditKeys :: proc(
	state: ^State,
	ctx: ^ui.Context,
	result: ui.TextInputResult,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) {
	if result.upInEmpty {
		if len(State_editNewestOwnMessage(state, serverID, kind, conversationID)) == 0 {
			ui.requestFrame(ctx)
		}
	}
}

// Gives the composer the keyboard back after an inline edit closed (a save or a cancel).
// Called before the composer is drawn.
viewComposerRefocus :: proc(state: ^State, ctx: ^ui.Context, inputID: ui.ID) {
	editor := &state.messageEditComposer
	if editor.active || !editor.refocusComposer {
		return
	}
	editor.refocusComposer = false
	ui.focusTextInput(ctx, inputID)
}

// ── Delete confirmation ──────────────────────────────────────────

// The Delete message… confirmation: a modal in the middle of the window. Esc, Cancel or a click
// outside closes it; it closes by itself once the tombstone arrived.
viewMessageDeleteDialog :: proc(state: ^State, ctx: ^ui.Context) {
	view := buildMessageDeleteDialogView(state)
	if view.done {
		State_closeMessageDeleteDialog(state)
		ui.requestFrame(ctx)
		return
	}
	if !view.visible {
		return
	}
	serverID := view.serverID
	overlayID := ui.idOf("message-delete-dialog", serverID)
	if ui.overlayPressedOutside(ctx, overlayID) {
		State_closeMessageDeleteDialog(state)
		return
	}
	submitted := false
	for event in ui.overlayEvents(ctx, overlayID) {
		key, isKey := event.(ui.KeyPress)
		if !isKey {
			continue
		}
		switch key.key {
		case SDL.K_ESCAPE:
			State_closeMessageDeleteDialog(state)
			return
		case SDL.K_RETURN, SDL.K_KP_ENTER:
			submitted = true
		}
	}

	padding := ui.dp(ctx, PANEL_PADDING * 2)
	window := ctx.windowRect
	width := min(ui.dp(ctx, MESSAGE_DELETE_DIALOG_WIDTH), window.w - padding * 2)
	textW := width - padding * 2
	rowH := ui.dp(ctx, ROW_HEIGHT)
	gap := ui.dp(ctx, PANEL_PADDING)
	textH := ui.wrappedTextHeight(ctx, view.text, textW)
	statusH := len(view.status) > 0 ? ui.wrappedTextHeight(ctx, view.status, textW) : 0
	height := padding * 2 + rowH + gap + textH + gap + statusH + gap + rowH
	rect := ui.Rect {
		window.x + (window.w - width) / 2,
		window.y + max((window.h - height) / 2, 0),
		width,
		height,
	}
	ui.beginOverlay(ctx, overlayID, rect)
	defer ui.endOverlay(ctx)
	radius := ui.dp(ctx, ctx.theme.cornerRadius)
	ui.fillRoundedRect(ctx, rect, radius, ctx.theme.elevated)
	ui.strokeRect(ctx, rect, ctx.theme.border)
	content := ui.shrink(rect, padding)
	ui.label(ctx, ui.cutTop(&content, rowH), view.title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&content, gap)
	ui.wrappedLabel(ctx, ui.cutTop(&content, textH), view.text, ctx.theme.fgMuted)
	_ = ui.cutTop(&content, gap)
	if statusH > 0 {
		color := view.statusError ? ctx.theme.danger : ctx.theme.fgMuted
		ui.wrappedLabel(ctx, ui.cutTop(&content, statusH), view.status, color)
	}
	_ = ui.cutTop(&content, gap)
	row := ui.cutTop(&content, rowH)
	deleteText := view.busy ? "Deleting…" : "Delete"
	confirmClicked := serverSettingsButton(
		ctx,
		&row,
		ui.idOf("message-delete-confirm", serverID),
		deleteText,
		.DangerArmed,
	)
	cancelClicked := serverSettingsButton(
		ctx,
		&row,
		ui.idOf("message-delete-cancel", serverID),
		"Cancel",
		.Plain,
	)
	switch {
	case cancelClicked:
		State_closeMessageDeleteDialog(state)
	case (confirmClicked || submitted) && !view.busy:
		State_submitMessageDeleteDialog(state)
	}
	ui.requestFrame(ctx)
}

// ── Edit history ─────────────────────────────────────────────────

// The "(edited)" marker of a message, a widget in its conversation's transcript.
editMarkerID :: proc(
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> ui.ID {
	return ui.idOf(
		editWidgetName(kind, "room-edited", "dm-edited"),
		serverID,
		conversationID,
		messageID,
	)
}

// The scroll area of the open history. A history opened again starts at its top.
@(private = "file")
editHistoryScrollID :: proc(popover: EditHistoryPopover) -> ui.ID {
	return ui.idOf("edit-history-scroll", popover.serial)
}

// Before a conversation's composer is drawn, whatever has the keyboard: Ctrl+Up opens the
// history of the message being edited, or of the newest edited message in lines, and again of
// the next older one; Ctrl+Down goes back to a newer one. The keys are taken from the widgets
// (in the composer Ctrl+Up only does what Up does), the focus stays where it is.
viewEditHistoryKeys :: proc(
	state: ^State,
	ctx: ^ui.Context,
	lines: []TranscriptLine,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) {
	if len(ctx.preedit) > 0 {
		// The keys belong to the input method.
		return
	}
	for index := 0; index < len(ctx.input.events); {
		key, isKey := ctx.input.events[index].(ui.KeyPress)
		if !isKey ||
		   (key.key != SDL.K_UP && key.key != SDL.K_DOWN) ||
		   !ui.keyHasCtrl(key.mod) ||
		   key.mod & (SDL.KMOD_SHIFT | SDL.KMOD_ALT | SDL.KMOD_GUI) != {} {
			index += 1
			continue
		}
		popover := &state.editHistory
		open := popover.open && popover.pinned
		current := open ? popover.messageID : 0
		messageID, found := editHistoryStep(lines, current, key.key == SDL.K_UP)
		editor := State_messageEditIn(state, serverID, kind, conversationID)
		if !open && found && editor != nil && editHistoryMarked(lines, editor.messageID) {
			messageID = editor.messageID
		}
		if !found && !open {
			index += 1
			continue
		}
		ordered_remove(&ctx.input.events, index)
		if found {
			State_openEditHistory(
				state,
				serverID,
				kind,
				conversationID,
				messageID,
				{},
				pinned = true,
			)
			popover.reveal = true
			ui.requestFrame(ctx)
		}
	}
}

// The marker the transcript of a conversation follows (ui.transcript's track), 0 when no
// history is open there, and whether to scroll it into view.
viewEditHistoryMarker :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> (
	markerID: ui.ID,
	reveal: bool,
) {
	popover := &state.editHistory
	if !popover.open ||
	   popover.serverID != serverID ||
	   popover.kind != kind ||
	   popover.conversationID != conversationID {
		return
	}
	return editMarkerID(serverID, kind, conversationID, popover.messageID), popover.reveal
}

// After a transcript was drawn in area: resting on a message's "(edited)" for
// MESSAGE_EDIT_HISTORY_HOVER_MS opens its history, a click pins it open (a second click on the
// same marker closes it). A popover for another conversation closes, and an open one follows
// its marker when the transcript moves.
viewTranscriptEditMarker :: proc(
	state: ^State,
	ctx: ^ui.Context,
	result: ui.TranscriptResult,
	area: ui.Rect,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) {
	popover := &state.editHistory
	if popover.open &&
	   (popover.serverID != serverID ||
			   popover.kind != kind ||
			   popover.conversationID != conversationID) {
		State_closeEditHistory(state)
	}
	if popover.open {
		popover.seenFrame = ctx.frame
		if result.trackedShown {
			popover.anchor = result.trackedRect
		} else if popover.reveal {
			// No room to show the marker: a point at the transcript's top.
			popover.anchor = {area.x, area.y, 0, 0}
		}
		popover.reveal = false
	}
	if !result.markerHovered {
		return
	}
	messageID, _ := transcriptUnitDecode(result.markerKey)
	markerID := editMarkerID(serverID, kind, conversationID, messageID)
	same := popover.open && popover.messageID == messageID
	if result.markerClicked {
		if same && popover.pinned {
			State_closeEditHistory(state)
		} else {
			State_openEditHistory(
				state,
				serverID,
				kind,
				conversationID,
				messageID,
				result.markerRect,
				pinned = true,
			)
			popover.seenFrame = ctx.frame
		}
		ui.requestFrame(ctx)
		return
	}
	if same {
		_ = ui.hoverHeld(ctx, markerID, result.markerRect, 0)
		return
	}
	if popover.open && popover.pinned {
		// Passing over another marker does not replace a history the user pinned.
		return
	}
	if state.filePick.active {
		// Nor does a pointer that lies there take a file from the keyboard. A click does.
		return
	}
	if ui.hoverHeld(ctx, markerID, result.markerRect, MESSAGE_EDIT_HISTORY_HOVER_MS) {
		State_openEditHistory(
			state,
			serverID,
			kind,
			conversationID,
			messageID,
			result.markerRect,
			pinned = false,
		)
		popover.seenFrame = ctx.frame
		ui.requestFrame(ctx)
	}
}

// At the start of the frame, before any widget: the wheel over the history, its title too,
// scrolls its rows; a pinned history closes on a press outside it and takes the keys that belong
// to it from the focused widget: Esc closes it, and the arrows and Page Up and Page Down scroll
// it when it is longer than its popover. Everything else still goes to the widgets, so typing
// continues in the composer or the inline edit.
viewEditHistoryBeginFrame :: proc(state: ^State, ctx: ^ui.Context) {
	popover := &state.editHistory
	input := &ctx.input
	if popover.open {
		inside := input.mouseInWindow && ui.contains(popover.rect, input.mousePos)
		onMarker := input.mouseInWindow && ui.contains(popover.anchor, input.mousePos)
		if input.mousePressed[.Left] && inside {
			popover.pressed = true
		} else if !input.mouseDown[.Left] {
			popover.pressed = false
		}
		if inside && input.wheel.y != 0 {
			step := ui.dp(ctx, ui.SCROLL_WHEEL_STEP)
			ui.scrollBy(ctx, editHistoryScrollID(popover^), -input.wheel.y * step)
			input.wheel.y = 0
		}
		if popover.pinned &&
		   (input.mousePressed[.Left] || input.mousePressed[.Right]) &&
		   !inside &&
		   !onMarker {
			State_closeEditHistory(state)
		}
	}
	for index := 0; index < len(input.events); {
		key, isKey := input.events[index].(ui.KeyPress)
		if !isKey || !viewEditHistoryKey(state, ctx, key) {
			index += 1
			continue
		}
		ordered_remove(&input.events, index)
	}
}

// Handles one key for the open history. Returns whether it was one of its keys.
@(private = "file")
viewEditHistoryKey :: proc(state: ^State, ctx: ^ui.Context, key: ui.KeyPress) -> bool {
	popover := &state.editHistory
	if key.key == SDL.K_ESCAPE && !key.repeat {
		state.editHistoryEscHeld = false
	}
	if !popover.open || !popover.pinned {
		// Esc held a little longer than it took to close the history must not go on to cancel
		// the inline edit under it.
		return key.key == SDL.K_ESCAPE && state.editHistoryEscHeld
	}
	if key.mod & (SDL.KMOD_CTRL | SDL.KMOD_SHIFT | SDL.KMOD_ALT | SDL.KMOD_GUI) != {} {
		return false
	}
	if key.key == SDL.K_ESCAPE {
		State_closeEditHistory(state)
		state.editHistoryEscHeld = true
		ui.requestFrame(ctx)
		return true
	}
	scrollID := editHistoryScrollID(popover^)
	scroll := ui.scrollState(ctx, scrollID)
	if ui.scrollMaxOffset(scroll.contentH, scroll.viewH) <= 0 {
		return false
	}
	page := max(scroll.viewH - ui.lineHeight(ctx), ui.lineHeight(ctx))
	switch key.key {
	case SDL.K_UP:
		ui.scrollBy(ctx, scrollID, -ui.lineHeight(ctx))
	case SDL.K_DOWN:
		ui.scrollBy(ctx, scrollID, ui.lineHeight(ctx))
	case SDL.K_PAGEUP:
		ui.scrollBy(ctx, scrollID, -page)
	case SDL.K_PAGEDOWN:
		ui.scrollBy(ctx, scrollID, page)
	case:
		return false
	}
	return true
}

// The open history, drawn on top of the frame next to its marker. Its rows scroll when they do
// not fit; the pointer reaches nothing under it. One that was opened by hovering closes as soon
// as the pointer is on neither the marker nor the popover. It is built from State every frame,
// so the list arriving and a sealed edit that opens later (each wakes the loop) show up at once.
viewEditHistoryPopover :: proc(state: ^State, ctx: ^ui.Context) {
	popover := &state.editHistory
	if !popover.open {
		return
	}
	if popover.seenFrame != ctx.frame || ui.overlayDrawn(ctx) {
		// Its transcript is not on screen (another conversation, Settings, a form), or a dialog
		// asks something first.
		State_closeEditHistory(state)
		return
	}
	input := &ctx.input
	if !popover.pinned && !popover.pressed {
		inside := input.mouseInWindow && ui.contains(popover.rect, input.mousePos)
		onMarker := input.mouseInWindow && ui.contains(popover.anchor, input.mousePos)
		if !inside && !onMarker {
			State_closeEditHistory(state)
			ui.requestFrame(ctx)
			return
		}
	}
	view := buildEditHistoryView(state, popover^)
	if !view.visible {
		State_closeEditHistory(state)
		ui.requestFrame(ctx)
		return
	}

	padding := ui.dp(ctx, PANEL_PADDING)
	gap := ui.dp(ctx, 4)
	window := ui.shrink(ctx.windowRect, gap)
	width := min(ui.dp(ctx, EDIT_HISTORY_WIDTH), window.w - padding * 2)
	// The scrollbar gets the space right of the text whether it is needed or not, so the rows
	// do not wrap differently once there are more of them.
	textW := width - padding * 2 - ui.dp(ctx, ctx.theme.scrollbarW)
	lineH := ui.lineHeight(ctx)

	// The title, and what is said about the whole history, stay above the rows.
	headH := padding + lineH + gap
	if len(view.failedNote) > 0 {
		headH += lineH
	}
	if view.loading {
		headH += lineH
	}
	rowHeights := make([]f32, len(view.rows), context.temp_allocator)
	rowsH: f32
	for row, index in view.rows {
		rowHeights[index] = editHistoryRowHeight(ctx, row, textW)
		rowsH += rowHeights[index] + (index > 0 ? gap : 0)
	}
	height := min(headH + rowsH + padding, window.h * EDIT_HISTORY_MAX_HEIGHT_SHARE)
	rect := editHistoryRect(window, popover.anchor, width, height)
	popover.rect = rect

	ui.beginOverlay(ctx, ui.idOf("edit-history", popover.messageID), rect, modal = false)
	defer ui.endOverlay(ctx)
	radius := ui.dp(ctx, ctx.theme.cornerRadius)
	ui.fillRoundedRect(ctx, rect, radius, ctx.theme.border)
	ui.fillRoundedRect(ctx, ui.shrink(rect, max(1, ui.dp(ctx, 1))), radius, ctx.theme.elevated)
	area := rect
	head := ui.shrinkXY(ui.cutTop(&area, headH), padding, 0)
	_ = ui.cutTop(&head, padding)
	title := ui.cutTop(&head, lineH)
	if popover.pinned {
		ui.label(ctx, title, MESSAGE_EDIT_HISTORY_HINT, ctx.theme.fgMuted, .Regular, .Right)
	}
	ui.label(ctx, title, MESSAGE_EDIT_HISTORY_TITLE, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&head, gap)
	if len(view.failedNote) > 0 {
		ui.label(ctx, ui.cutTop(&head, lineH), view.failedNote, ctx.theme.warning)
	}
	if view.loading {
		ui.label(ctx, ui.cutTop(&head, lineH), MESSAGE_EDIT_HISTORY_LOADING, ctx.theme.fgMuted)
	}

	_ = ui.cutBottom(&area, padding)
	scrollID := editHistoryScrollID(popover^)
	offset := ui.scrollBegin(ctx, scrollID, area, rowsH)
	y := area.y - offset
	for row, index in view.rows {
		rowRect := ui.Rect{area.x + padding, y, textW, rowHeights[index]}
		y += rowHeights[index] + gap
		if ui.intersect(rowRect, area).h > 0 {
			viewEditHistoryRow(ctx, rowRect, row)
		}
	}
	ui.scrollEnd(ctx, scrollID, area)
	// A press on the history is its own: it does not take the keyboard from the composer, as a
	// press on empty space would.
	_ = ui.interact(ctx, ui.idOf("edit-history", popover.messageID), rect)
}

@(private = "file")
editHistoryRowHeight :: proc(ctx: ^ui.Context, row: EditHistoryRow, textW: f32) -> f32 {
	height := ui.lineHeight(ctx)
	if len(row.content) > 0 {
		height += ui.wrappedTextHeight(ctx, row.content, textW, kind = .Message)
	}
	if len(row.note) > 0 {
		height += ui.lineHeight(ctx)
	}
	if len(row.detail) > 0 {
		height += ui.wrappedTextHeight(ctx, row.detail, textW)
	}
	return height
}

// One version: its name at the left (the one shown in the transcript in the primary colour) and
// its time at the right, then its text, or the note and why it failed.
@(private = "file")
viewEditHistoryRow :: proc(ctx: ^ui.Context, r: ui.Rect, row: EditHistoryRow) {
	content := r
	lineH := ui.lineHeight(ctx)
	heading := ui.cutTop(&content, lineH)
	headingColor := row.shown ? ctx.theme.primary : ctx.theme.fgMuted
	ui.label(ctx, heading, row.time, ctx.theme.fgMuted, .Regular, .Right)
	ui.label(ctx, heading, row.label, headingColor, .Bold)
	if len(row.content) > 0 {
		height := ui.wrappedTextHeight(ctx, row.content, r.w, kind = .Message)
		text := ui.cutTop(&content, height)
		ui.wrappedLabel(ctx, text, row.content, ctx.theme.fg, kind = .Message)
	}
	if len(row.note) > 0 {
		color := row.failed ? ctx.theme.warning : ctx.theme.fgMuted
		ui.label(ctx, ui.cutTop(&content, lineH), row.note, color, .Italic)
	}
	if len(row.detail) > 0 {
		ui.wrappedLabel(ctx, content, row.detail, ctx.theme.fgMuted)
	}
}
