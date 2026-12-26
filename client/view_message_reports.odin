package client

import "../common"
import "core:fmt"
import "ui"
import SDL "vendor:sdl3"

// Draws message reports from message_report_ui.odin (#267). Widget IDs for GUI automation:
//
// - the menu entry: menu-item with ContextMenuAction.ReportMessage;
// - the dialog: message-report-dialog (the overlay), message-report-older and
//   message-report-newer (the versions of an edited message), message-report-reason,
//   message-report-send and message-report-cancel, which reads Close once filed (server);
// - Admin → Reports: admin-reports-open and admin-reports-closed (the two lists),
//   admin-reports-refresh and admin-reports-more (server); for one report (server, report ID)
//   admin-report-close, admin-report-delete, admin-report-kick, admin-report-ban, and in the
//   Close form admin-report-note, admin-report-close-confirm and admin-report-close-cancel; for
//   one file (server, report ID, the file's index) admin-report-file-save,
//   admin-report-file-cancel and admin-report-file-remove.

MESSAGE_REPORT_DIALOG_WIDTH :: 480
// Lines of the reported message the dialog shows before it cuts the rest off.
MESSAGE_REPORT_PREVIEW_LINES :: 6

@(private = "file")
statusToneColor :: proc(ctx: ^ui.Context, tone: AdminStatusTone) -> ui.Color {
	switch tone {
	case .Success:
		return ctx.theme.success
	case .Error:
		return ctx.theme.danger
	case .Warning:
		return ctx.theme.warning
	case .None, .Pending:
	}
	return ctx.theme.fgMuted
}

// Somebody's words in a box of their own: never joined with HayChat's, so nothing in them (a
// right-to-left override, line breaks) reaches the text around them, as in the transcript.
@(private = "file")
quotedText :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string, maxHeight: f32) {
	padding := ui.dp(ctx, PANEL_PADDING)
	width := column.w - padding * 2
	height := min(ui.wrappedTextHeight(ctx, text, width, kind = .Message), maxHeight)
	box := ui.cutTop(column, height + padding * 2)
	ui.fillRoundedRect(ctx, box, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.surface)
	ui.wrappedLabel(ctx, ui.shrink(box, padding), text, ctx.theme.fg, kind = .Message)
}

@(private = "file")
quotedTextHeight :: proc(ctx: ^ui.Context, text: string, width, maxHeight: f32) -> f32 {
	padding := ui.dp(ctx, PANEL_PADDING)
	height := ui.wrappedTextHeight(ctx, text, width - padding * 2, kind = .Message)
	return min(height, maxHeight) + padding * 2
}

// ── The dialog ───────────────────────────────────────────────────

// The Report message… dialog: a modal in the middle of the window. Esc, Cancel or a click
// outside closes it. Enter in the reason does not send: a report cannot be taken back.
viewMessageReportDialog :: proc(state: ^State, ctx: ^ui.Context) {
	State_messageReportDialogPoll(state)
	view := buildMessageReportDialogView(state)
	if !view.visible {
		return
	}
	dialog := &state.messageReportDialog
	serverID := view.serverID
	overlayID := ui.idOf("message-report-dialog", serverID)
	if ui.overlayPressedOutside(ctx, overlayID) {
		State_closeMessageReportDialog(state)
		return
	}
	for event in ui.overlayEvents(ctx, overlayID) {
		if key, isKey := event.(ui.KeyPress); isKey && key.key == SDL.K_ESCAPE {
			State_closeMessageReportDialog(state)
			return
		}
	}

	padding := ui.dp(ctx, PANEL_PADDING * 2)
	gap := ui.dp(ctx, PANEL_PADDING)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	lineH := ui.lineHeight(ctx)
	window := ctx.windowRect
	width := min(ui.dp(ctx, MESSAGE_REPORT_DIALOG_WIDTH), window.w - padding * 2)
	textW := width - padding * 2
	previewMax := lineH * MESSAGE_REPORT_PREVIEW_LINES
	reasonID := ui.idOf("message-report-reason", serverID)
	inputH := ui.textInputHeight(ctx, reasonID, dialog.reason[:], textW)
	textH := ui.wrappedTextHeight(ctx, view.text, textW, kind = .Lines)
	statusH := len(view.status) > 0 ? ui.wrappedTextHeight(ctx, view.status, textW) + gap : 0
	hasPreview := !view.filed && len(view.preview) > 0
	hasVersions := !view.filed && (len(view.versionLabel) > 0 || view.hasOlder)
	height := padding * 2 + rowH + gap + textH + gap + rowH
	if hasPreview {
		height += quotedTextHeight(ctx, view.preview, textW, previewMax) + gap
	}
	if hasVersions {
		height += rowH + ui.wrappedTextHeight(ctx, view.versionNote, textW) + gap
	}
	if !view.filed {
		height += lineH + inputH + gap + statusH
	}
	rect := ui.Rect {
		window.x + (window.w - width) / 2,
		window.y + max((window.h - height) / 2, 0),
		width,
		height,
	}
	ui.beginOverlay(ctx, overlayID, rect)
	defer ui.endOverlay(ctx)
	ui.overlayKeyboardToWidgets(ctx, overlayID)
	ui.fillRoundedRect(ctx, rect, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.elevated)
	ui.strokeRect(ctx, rect, ctx.theme.border)
	content := ui.shrink(rect, padding)
	ui.label(ctx, ui.cutTop(&content, rowH), view.title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&content, gap)

	step := 0
	if hasVersions {
		line := ui.cutTop(&content, rowH)
		if adminButton(
			ctx,
			&line,
			ui.idOf("message-report-older", serverID),
			AdminControl{label = "‹ Older", enabled = view.hasOlder && !view.busy},
		) {
			step = -1
		}
		if adminButton(
			ctx,
			&line,
			ui.idOf("message-report-newer", serverID),
			AdminControl{label = "Newer ›", enabled = view.hasNewer && !view.busy},
		) {
			step = 1
		}
		ui.label(ctx, line, view.versionLabel, ctx.theme.fg)
		serverSettingsWrapped(ctx, &content, view.versionNote, ctx.theme.fgMuted)
		_ = ui.cutTop(&content, gap)
	}
	if hasPreview {
		quotedText(ctx, &content, view.preview, previewMax)
		_ = ui.cutTop(&content, gap)
	}
	textColor := view.filed ? statusToneColor(ctx, view.statusTone) : ctx.theme.fgMuted
	ui.wrappedLabel(ctx, ui.cutTop(&content, textH), view.text, textColor, kind = .Lines)
	_ = ui.cutTop(&content, gap)

	if !view.filed {
		ui.label(ctx, ui.cutTop(&content, lineH), "Reason (optional)", ctx.theme.fgMuted)
		if !dialog.focused {
			dialog.focused = true
			ui.focusTextInput(ctx, reasonID)
		}
		_ = serverSettingsInput(
			ctx,
			ui.cutTop(&content, inputH),
			reasonID,
			&dialog.reason,
			"What is wrong with it",
			common.MESSAGE_REPORT_TEXT_MAX_BYTES,
		)
		_ = ui.cutTop(&content, gap)
		if statusH > 0 {
			ui.wrappedLabel(
				ctx,
				ui.cutTop(&content, statusH - gap),
				view.status,
				statusToneColor(ctx, view.statusTone),
			)
			_ = ui.cutTop(&content, gap)
		}
	}
	row := ui.cutTop(&content, rowH)
	sendClicked := false
	if !view.filed {
		sendClicked = serverSettingsButton(
			ctx,
			&row,
			ui.idOf("message-report-send", serverID),
			view.busy ? "Reporting…" : "Report",
			.DangerArmed,
		)
	}
	cancelClicked := serverSettingsButton(
		ctx,
		&row,
		ui.idOf("message-report-cancel", serverID),
		view.filed ? "Close" : "Cancel",
		.Plain,
	)
	switch {
	case cancelClicked:
		State_closeMessageReportDialog(state)
	case step != 0:
		State_messageReportDialogStep(state, step)
	case sendClicked && !view.busy && view.canReport:
		State_submitMessageReportDialog(state)
	}
	ui.requestFrame(ctx)
}

// ── Admin → Reports ──────────────────────────────────────────────

MessageReportsActionKind :: enum u8 {
	None,
	ShowOpen,
	ShowClosed,
	Refresh,
	LoadMore,
	OpenClose,
	CancelClose,
	SubmitClose,
	DeleteMessage,
	Kick,
	Ban,
	Unban,
	SaveFile,
	CancelFile,
	RemoveFile,
}

// What the page asks for this frame, run after everything is drawn (it can replace the rows).
MessageReportsAction :: struct {
	kind:     MessageReportsActionKind,
	reportID: int,
	userID:   int,
	index:    int,
}

viewMessageReports :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
	area: ui.Rect,
	scrollID: ui.ID,
) -> (
	action: MessageReportsAction,
) {
	view := buildMessageReportsView(state, serverID)
	if !view.visible {
		return
	}
	rowH := ui.dp(ctx, ROW_HEIGHT)
	{
		line := ui.cutTop(column, rowH)
		titleW := ui.textSize(ui.textGet(ctx, 0, .Bold, "Reports")).x + ui.dp(ctx, PANEL_PADDING)
		ui.label(ctx, ui.cutLeft(&line, titleW), "Reports", ctx.theme.fgMuted, .Bold)
		if view.openCount > 0 {
			adminBadge(ctx, &line, messageReportsBadgeText(view.openCount), ctx.theme.danger)
		}
	}
	{
		line := ui.cutTop(column, rowH)
		tabs := [2]struct {
			label:  string,
			id:     ui.ID,
			shown:  bool,
			action: MessageReportsActionKind,
		} {
			{"Open", ui.idOf("admin-reports-open", serverID), !view.showClosed, .ShowOpen},
			{"Closed", ui.idOf("admin-reports-closed", serverID), view.showClosed, .ShowClosed},
		}
		for tab in tabs {
			width := ui.textSize(ui.textGet(ctx, 0, .Regular, tab.label)).x
			width += ui.dp(ctx, ctx.theme.padding * 3)
			rect := ui.cutLeft(&line, width)
			_ = ui.cutLeft(&line, ui.dp(ctx, PANEL_PADDING / 2))
			options := ui.ButtonOptions {
				align    = .Center,
				selected = tab.shown,
			}
			if ui.button(ctx, tab.id, rect, tab.label, options) && !tab.shown {
				action.kind = tab.action
			}
		}
		if adminButton(
			ctx,
			&line,
			ui.idOf("admin-reports-refresh", serverID),
			AdminControl {
				label = view.pending ? "Refreshing…" : "Refresh",
				enabled = !view.pending,
			},
		) {
			action.kind = .Refresh
		}
	}
	serverSettingsWrapped(ctx, column, MESSAGE_REPORTS_PAGE_NOTE, ctx.theme.fgMuted)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	if len(view.error) > 0 {
		serverSettingsWrapped(ctx, column, view.error, ctx.theme.danger)
	}
	switch {
	case !view.loaded:
		asking := view.pending || view.waiting
		text := asking ? "Asking the server…" : "Click Refresh to see the reports."
		serverSettingsWrapped(ctx, column, text, ctx.theme.fgMuted)
	case len(view.rows) == 0:
		text := view.showClosed ? "No closed reports." : "No open reports."
		serverSettingsWrapped(ctx, column, text, ctx.theme.fgMuted)
	}
	page := &State_messageReports(state, serverID).page
	// Reports come and go by themselves, which puts another one's buttons under the pointer.
	listHash := ui.hashString(0, "admin-reports-guard")
	for row in view.rows {
		listHash = ui.hashInt(listHash, row.reportID)
	}
	guard := ui.ID(listHash)
	for row in view.rows {
		rowTop := column.y
		if clicked := viewMessageReportRow(state, ctx, column, serverID, row, guard);
		   clicked.kind != .None {
			action = clicked
		}
		// Close report… may open its form below the window's edge.
		if row.closing && page.scrollTo {
			form := &state.serverSettings
			adminScrollIntoView(
				ctx,
				form.contentH,
				scrollID,
				area,
				rowTop,
				column.y,
				&page.scrollTo,
			)
		}
	}
	if view.hasMore {
		line := ui.cutTop(column, rowH)
		if adminButton(
			ctx,
			&line,
			ui.idOf("admin-reports-more", serverID),
			AdminControl {
				label = view.pending ? "Loading…" : "Load more",
				enabled = !view.pending,
			},
		) {
			action.kind = .LoadMore
		}
	}
	return
}

// guard holds back the buttons that do something (ui/guard.odin).
@(private = "file")
viewMessageReportRow :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
	row: MessageReportRowView,
	guard: ui.ID,
) -> (
	action: MessageReportsAction,
) {
	reportID := row.reportID
	rowH := ui.dp(ctx, ROW_HEIGHT)
	lineH := ui.lineHeight(ctx) + ui.dp(ctx, 4)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	ui.divider(ctx, ui.cutTop(column, max(1, ui.dp(ctx, 1))))
	_ = ui.cutTop(column, labelGap)
	{
		line := ui.cutTop(column, lineH)
		timeW := ui.textSize(ui.textGet(ctx, 0, .Regular, row.time)).x + ui.dp(ctx, 8)
		ui.label(ctx, ui.cutRight(&line, timeW), row.time, ctx.theme.fgMuted, align = .Right)
		ui.pushClip(ctx, line)
		ui.label(ctx, line, row.place, ctx.theme.fg, .Bold)
		ui.popClip(ctx)
	}
	serverSettingsWrapped(ctx, column, row.people, ctx.theme.fg)
	serverSettingsWrapped(ctx, column, row.verdict, statusToneColor(ctx, row.verdictTone))
	if row.showText {
		_ = ui.cutTop(column, labelGap)
		if len(row.text) > 0 {
			quotedText(ctx, column, row.text, max(f32))
		} else {
			serverSettingsWrapped(ctx, column, "(no text)", ctx.theme.fgMuted)
		}
	}
	serverSettingsWrapped(ctx, column, row.version, ctx.theme.fgMuted)
	serverSettingsWrapped(ctx, column, row.filesNote, ctx.theme.danger)
	serverSettingsWrapped(ctx, column, row.keptNote, ctx.theme.fgMuted)
	for file in row.files {
		line := ui.cutTop(column, rowH)
		if file.canSave {
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-report-file-save", serverID, reportID, file.index),
				AdminControl{label = "Save…", enabled = true},
			) {
				action = {kind = .SaveFile, reportID = reportID, index = file.index}
			}
		} else if file.canCancel {
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-report-file-cancel", serverID, reportID, file.index),
				AdminControl{label = "Cancel", enabled = true},
			) {
				action = {kind = .CancelFile, reportID = reportID, index = file.index}
			}
		}
		if row.removeFiles && file.state != .Removed {
			ui.beginGuard(ctx, guard)
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-report-file-remove", serverID, reportID, file.index),
				AdminControl{label = "Remove…", enabled = true},
				danger = true,
			) {
				action = {kind = .RemoveFile, reportID = reportID, index = file.index}
			}
			ui.endGuard(ctx)
		}
		// The name is somebody else's text: a label of its own.
		nameW := min(ui.textSize(ui.textGet(ctx, 0, .Regular, file.title)).x, line.w / 2)
		nameRect := ui.cutLeft(&line, nameW)
		ui.pushClip(ctx, nameRect)
		ui.label(ctx, nameRect, file.title, ctx.theme.fg)
		ui.popClip(ctx)
		_ = ui.cutLeft(&line, ui.dp(ctx, PANEL_PADDING))
		detail := len(file.status) > 0 ? file.status : file.detail
		ui.label(ctx, line, detail, file.state == .Failed ? ctx.theme.danger : ctx.theme.fgMuted)
	}
	if len(row.reason) > 0 {
		_ = ui.cutTop(column, labelGap)
		ui.label(ctx, ui.cutTop(column, lineH), "Reason", ctx.theme.fgMuted)
		serverSettingsWrapped(ctx, column, row.reason, ctx.theme.fg, .Lines)
	}
	if len(row.closedText) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, row.closedText, ctx.theme.fgMuted)
		serverSettingsWrapped(ctx, column, row.note, ctx.theme.fg, .Lines)
	}

	line := ui.cutTop(column, rowH)
	ui.beginGuard(ctx, guard)
	if len(row.close.label) > 0 {
		// Kept in place while its form is open, so no other button moves under the pointer.
		control := row.close
		control.enabled &&= !row.closing
		if adminButton(ctx, &line, ui.idOf("admin-report-close", serverID, reportID), control) {
			action = {kind = .OpenClose, reportID = reportID}
		}
	}
	if len(row.deleteMessage.label) > 0 {
		if adminButton(
			ctx,
			&line,
			ui.idOf("admin-report-delete", serverID, reportID),
			row.deleteMessage,
			danger = true,
		) {
			action = {kind = .DeleteMessage, reportID = reportID}
		}
	}
	// Without labels for an account the directory does not list.
	if len(row.kick.label) > 0 {
		if adminButton(
			ctx,
			&line,
			ui.idOf("admin-report-kick", serverID, reportID),
			row.kick,
			danger = true,
		) {
			action = {kind = .Kick, reportID = reportID, userID = row.senderID}
		}
		if adminButton(
			ctx,
			&line,
			ui.idOf("admin-report-ban", serverID, reportID),
			row.ban,
			danger = !row.unban,
		) {
			action = {
				kind     = row.unban ? .Unban : .Ban,
				reportID = reportID,
				userID   = row.senderID,
			}
		}
	}
	ui.endGuard(ctx)
	serverSettingsWrapped(ctx, column, row.deleteWarning, statusToneColor(ctx, .Warning))
	serverSettingsWrapped(ctx, column, row.error, ctx.theme.danger)
	if row.closing {
		if clicked := viewMessageReportCloseForm(state, ctx, column, serverID, row, guard);
		   clicked.kind != .None {
			action = clicked
		}
	}
	_ = ui.cutTop(column, labelGap * 2)
	return
}

// Close report…: an optional note for the other people who handle reports.
@(private = "file")
viewMessageReportCloseForm :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
	row: MessageReportRowView,
	guard: ui.ID,
) -> (
	action: MessageReportsAction,
) {
	page := &State_messageReports(state, serverID).page
	reportID := row.reportID
	noteID := ui.idOf("admin-report-note", serverID, reportID)
	if !page.noteFocused {
		page.noteFocused = true
		ui.focusTextInput(ctx, noteID)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	serverSettingsWrapped(
		ctx,
		column,
		fmt.tprintf(
			"Note (optional): kept with the report for others who handle them. A closed report " +
			"is deleted after %d days, and cannot be opened again.",
			common.MESSAGE_REPORTS_RETENTION_DAYS,
		),
		ctx.theme.fgMuted,
	)
	inputH := ui.textInputHeight(ctx, noteID, page.note[:], column.w)
	submitted := serverSettingsField(
		ctx,
		ui.cutTop(column, inputH),
		noteID,
		&page.note,
		"What was done about it",
		common.MESSAGE_REPORT_TEXT_MAX_BYTES,
	)
	serverSettingsWrapped(ctx, column, row.closeError, ctx.theme.danger)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	line := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT))
	ui.beginGuard(ctx, guard)
	if adminButton(
		   ctx,
		   &line,
		   ui.idOf("admin-report-close-confirm", serverID, reportID),
		   AdminControl {
			   label = row.closeBusy ? "Closing…" : "Close report",
			   enabled = !row.closeBusy,
		   },
	   ) ||
	   submitted {
		action = {kind = .SubmitClose, reportID = reportID}
	}
	ui.endGuard(ctx)
	if adminButton(
		ctx,
		&line,
		ui.idOf("admin-report-close-cancel", serverID, reportID),
		AdminControl{label = "Cancel", enabled = true},
	) {
		action = {kind = .CancelClose, reportID = reportID}
	}
	return
}

// Runs what the page asked for. Returns why a request could not go out, for the settings screen's
// error line.
runMessageReportsAction :: proc(
	state: ^State,
	ctx: ^ui.Context,
	serverID: int,
	action: MessageReportsAction,
) -> string {
	reports := State_messageReports(state, serverID)
	if action.kind == .None || reports == nil {
		return ""
	}
	file := AttachmentFileRef {
		serverID = serverID,
		reportID = action.reportID,
		index    = action.index,
	}
	unverified := false
	if row, _ := State_messageReportRow(state, serverID, action.reportID); row != nil {
		unverified = row.check != .Verified
		// The same reference buildMessageReportsView gives the file's card.
		direct := row.entry.kind == .Direct
		file.kind = direct ? .Direct : .Room
		file.conversationID = direct ? row.entry.senderId : row.entry.roomId
		file.messageID = row.entry.messageId
	}
	ui.requestFrame(ctx)
	switch action.kind {
	case .None:
	case .ShowOpen, .ShowClosed:
		return State_showMessageReports(state, serverID, action.kind == .ShowClosed)
	case .Refresh:
		return State_requestMessageReports(state, serverID, reports.page.showClosed)
	case .LoadMore:
		return State_requestMoreMessageReports(state, serverID, reports.page.showClosed)
	case .OpenClose:
		State_openMessageReportClose(state, serverID, action.reportID)
	case .CancelClose:
		State_cancelMessageReportClose(state, serverID)
	case .SubmitClose:
		State_submitMessageReportClose(state, serverID)
	case .DeleteMessage:
		State_pressDeleteReportedMessage(state, serverID, action.reportID)
	case .Kick:
		State_openAdminConfirm(state, serverID, .Kick, action.userID, unverified)
	case .Ban:
		State_openAdminConfirm(state, serverID, .Ban, action.userID, unverified)
	case .Unban:
		State_adminUnban(state, serverID, action.userID)
	case .SaveFile:
		viewSaveAttachment(state, ctx, file)
	case .CancelFile:
		State_cancelAttachmentSave(state, file)
	case .RemoveFile:
		State_openAttachmentRemoveDialog(state, file)
	}
	return ""
}
