package client

import "ui"

// Moderation log (admins, protocol 47, #113, moderation.odin), after Removed files: every action
// on an account or a role, newest first. Widget IDs (server ID): admin-moderation-refresh and
// admin-moderation-more.

ModerationLogAction :: enum u8 {
	None,
	Refresh,
	LoadMore,
}

// Each entry is when, what happened in one sentence, and what changed and the reason under it,
// all wrapped, so that nothing is cut off in a small window.
viewModerationLog :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
) -> ModerationLogAction {
	view := buildModerationLogView(state, serverID)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	action := ModerationLogAction.None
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
			action = .Refresh
		}
		ui.label(ctx, header, "Moderation log", ctx.theme.fgMuted, .Bold)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	if !view.loaded {
		text := view.pending ? "Asking the server…" : "Click Refresh to see the moderation log."
		serverSettingsWrapped(ctx, column, text, ctx.theme.fgMuted)
		return action
	}
	if len(view.rows) == 0 {
		serverSettingsWrapped(ctx, column, "Nothing has been done yet.", ctx.theme.fgMuted)
		return action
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
		if adminButton(
			ctx,
			&moreRow,
			ui.idOf("admin-moderation-more", serverID),
			moreControl,
		) {
			action = .LoadMore
		}
	}
	return action
}
