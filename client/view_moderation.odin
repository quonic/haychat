package client

import "ui"

// Moderation log (admins, protocol 47, #113, moderation.odin), after Removed files: every action
// on an account or a role, newest first, or those about one person or by them (#303). Widget IDs
// (server ID, then the choice's): admin-moderation-refresh, admin-moderation-search,
// admin-moderation-person (user ID), admin-moderation-side (ModerationLogSide),
// admin-moderation-everybody and admin-moderation-more.

ModerationLogActionKind :: enum u8 {
	None,
	Refresh,
	LoadMore,
	ShowPerson, // userID and side
	ShowEverybody,
}

ModerationLogAction :: struct {
	kind:   ModerationLogActionKind,
	userID: int,
	side:   ModerationLogSide,
}

// Each entry is when, what happened in one sentence, and what changed and the reason under it,
// all wrapped, so that nothing is cut off in a small window.
viewModerationLog :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
) -> (
	action: ModerationLogAction,
) {
	view := buildModerationLogView(state, serverID)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	{
		header := ui.cutTop(column, rowH)
		refreshControl := AdminControl {
			label   = view.pending ? "Refreshing…" : "Refresh",
			enabled = !view.pending,
		}
		refreshW := ui.textSize(ui.textGet(ctx, 0, .Regular, refreshControl.label)).x
		refreshW += ui.dp(ctx, ctx.theme.padding * 3)
		refreshRect := header
		_ = ui.cutLeft(&refreshRect, header.w - refreshW)
		refreshID := ui.idOf("admin-moderation-refresh", serverID)
		if adminButton(ctx, &refreshRect, refreshID, refreshControl) {
			action.kind = .Refresh
		}
		ui.label(ctx, header, "Moderation log", ctx.theme.fgMuted, .Bold)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	if filterAction := viewModerationLogFilter(state, ctx, column, view, serverID);
	   filterAction.kind != .None {
		action = filterAction
	}
	if !view.loaded {
		text := view.pending ? "Asking the server…" : "Click Refresh to see the moderation log."
		serverSettingsWrapped(ctx, column, text, ctx.theme.fgMuted)
		return
	}
	if len(view.rows) == 0 {
		serverSettingsWrapped(ctx, column, view.emptyNote, ctx.theme.fgMuted)
		return
	}
	for row in view.rows {
		ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), row.time, ctx.theme.fgMuted)
		titleH := ui.wrappedTextHeight(ctx, row.title, column.w, .Bold)
		ui.wrappedLabel(ctx, ui.cutTop(column, titleH), row.title, ctx.theme.fg, .Bold)
		for detail in row.details {
			serverSettingsWrapped(ctx, column, detail, ctx.theme.fg)
		}
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	}
	if view.hasMore {
		moreRow := ui.cutTop(column, rowH)
		moreControl := AdminControl {
			label   = view.pending ? "Loading…" : "Load more",
			enabled = !view.pending,
		}
		if adminButton(ctx, &moreRow, ui.idOf("admin-moderation-more", serverID), moreControl) {
			action.kind = .LoadMore
		}
	}
	return
}

// The search for a person with the accounts it finds, or, once one is picked, who it is and
// which side of their entries to show.
@(private = "file")
viewModerationLogFilter :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: ModerationLogView,
	serverID: int,
) -> (
	action: ModerationLogAction,
) {
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	defer _ = ui.cutTop(column, labelGap * 2)
	if view.personID > 0 {
		serverSettingsWrapped(ctx, column, view.filterText, ctx.theme.fg)
		_ = ui.cutTop(column, labelGap)
		if side := viewChoiceRow(ctx, column, "admin-moderation-side", serverID, view.sides);
		   side >= 0 {
			action = {
				kind   = .ShowPerson,
				userID = view.personID,
				side   = ModerationLogSide(side),
			}
		}
		_ = ui.cutTop(column, labelGap)
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT))
		everybodyID := ui.idOf("admin-moderation-everybody", serverID)
		control := AdminControl{label = "Show everybody", enabled = true}
		if adminButton(ctx, &row, everybodyID, control) {
			action = {kind = .ShowEverybody}
		}
		return
	}
	search := &state.serverSettings.moderationSearch
	searchID := ui.idOf("admin-moderation-search", serverID)
	row := ui.cutTop(column, ui.textInputHeight(ctx, searchID, search[:], column.w))
	input := serverSettingsInput(
		ctx,
		row,
		searchID,
		search,
		"Search for a person",
		ADMIN_MEMBERS_SEARCH_MAX_BYTES,
	)
	if input.changed {
		// The accounts of this frame were found with the text before the change.
		ui.requestFrame(ctx)
	}
	if len(view.people) > 0 {
		_ = ui.cutTop(column, labelGap)
		if userID := viewChoiceRow(
			ctx,
			column,
			"admin-moderation-person",
			serverID,
			view.people,
		); userID > 0 {
			action = {kind = .ShowPerson, userID = userID}
		}
	}
	if len(view.peopleNote) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, view.peopleNote, ctx.theme.fgMuted)
	}
	return
}

// What was clicked. Returns why nothing was asked of the server, or "".
runModerationLogAction :: proc(
	state: ^State,
	serverID: int,
	action: ModerationLogAction,
) -> string {
	switch action.kind {
	case .None:
		return ""
	case .Refresh:
	case .LoadMore:
		return State_requestMoreModerationLog(state, serverID)
	case .ShowPerson:
		State_setModerationLogFilter(
			state,
			serverID,
			action.side == .About ? {targetUserId = action.userID} : {actorUserId = action.userID},
		)
		// Show everybody starts with an empty search again.
		clear(&state.serverSettings.moderationSearch)
	case .ShowEverybody:
		State_setModerationLogFilter(state, serverID, {})
	}
	return State_requestModerationLog(state, serverID)
}
