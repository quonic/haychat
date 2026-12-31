package client

import "../common"
import "ui"

// The messages on a computer that was removed from the account (#86 MD6, kept_messages.odin): a
// page of Settings → Devices with the conversations, and one of them in its place.
//
// Widget IDs, for the UI script: kept-open with the row's number, kept-back, kept-older and
// kept-list.

KEPT_INTRO ::
	"HayChat keeps the messages that are on this computer until you delete them. Here are its " +
	"encrypted rooms and direct messages. Messages of rooms that are not encrypted, and files that " +
	"were sent, are only on the server."
KEPT_EMPTY_TEXT :: "There are no encrypted messages on this computer."
KEPT_FAILED_TEXT ::
	"HayChat cannot read these messages. The file is damaged, or its key (storage.key) is not on " +
	"this computer any more."

// Returns whether the page is done with.
viewKept :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) -> (back: bool) {
	if !State_canReadKept(state) {
		// It is on the account again.
		return true
	}
	progress := State_pollKept(state)
	if progress == .None {
		return viewKeptList(state, ctx, area)
	}
	viewKeptConversation(state, ctx, area, progress)
	return false
}

@(private = "file")
viewKeptList :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) -> (back: bool) {
	kept := &state.kept
	scrollID := ui.idOf("kept")
	offset := ui.scrollBegin(ctx, scrollID, area, kept.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	removalHeading(ctx, &column, "The messages on this computer")
	none := len(kept.conversations) == 0
	serverSettingsWrapped(ctx, &column, none ? KEPT_EMPTY_TEXT : KEPT_INTRO, ctx.theme.fgMuted)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	opened := -1
	for conversation, index in kept.conversations {
		if index > 0 && len(state.config.servers) > 1 {
			_ = ui.cutTop(&column, ui.dp(ctx, ROW_SPACING))
		}
		row := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
		title := State_keptTitle(state, conversation)
		if ui.button(ctx, ui.idOf("kept-open", index), row, title) {
			opened = index
		}
		if server, ok := State_serverConfig(state, conversation.serverID);
		   ok && len(state.config.servers) > 1 {
			row = ui.cutTop(&column, ui.lineHeight(ctx))
			_ = ui.cutLeft(&row, ui.dp(ctx, ctx.theme.padding))
			ui.labelFitted(ctx, row, server.name, ctx.theme.fgMuted)
		}
	}
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	row := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
	back = serverSettingsButton(ctx, &row, ui.idOf("kept-back"), "Back", .Plain)
	contentH := column.y + ui.dp(ctx, SETTINGS_SECTION_GAP) - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != kept.contentH {
		kept.contentH = contentH
		ui.requestFrame(ctx)
	}
	if opened >= 0 {
		State_openKept(state, opened)
		ui.requestFrame(ctx)
	}
	return
}

@(private = "file")
viewKeptConversation :: proc(
	state: ^State,
	ctx: ^ui.Context,
	area: ui.Rect,
	progress: KeptProgress,
) {
	kept := &state.kept
	index, _ := kept.selected.?
	area := area
	_ = ui.cutTop(&area, ui.dp(ctx, SETTINGS_LABEL_GAP))
	title := State_keptTitle(state, kept.conversations[index])
	ui.labelFitted(ctx, ui.cutTop(&area, ui.lineHeight(ctx, .Bold)), title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&area, ui.dp(ctx, SETTINGS_LABEL_GAP))
	row := ui.cutTop(&area, ui.dp(ctx, ROW_HEIGHT + 4))
	leave := serverSettingsButton(ctx, &row, ui.idOf("kept-list"), "Back to the list", .Plain)
	if KeptMessages_hasOlder(kept^) &&
	   progress == .Ready &&
	   serverSettingsButton(ctx, &row, ui.idOf("kept-older"), "Load older messages", .Plain) {
		State_openOlderKept(state)
		ui.requestFrame(ctx)
	}
	_ = ui.cutTop(&area, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	emptyText := ""
	switch progress {
	case .None, .Reading:
		emptyText = "Reading the messages…"
	case .Failed:
		serverSettingsWrapped(ctx, &area, KEPT_FAILED_TEXT, ctx.theme.danger)
	case .Ready:
		emptyText = "There is no message here that can be read."
	}
	if progress != .Failed {
		key := kept.conversations[index].key
		kind := key.kind == .Room ? common.ReadMarkerKind.Room : .Direct
		serverID := kept.conversations[index].serverID
		units := transcriptUnits(ctx, buildKeptLines(state), serverID, kind, key.id)
		id := ui.idOf("kept-transcript", serverID, int(key.kind), key.id)
		_ = ui.transcript(ctx, id, area, units, emptyText)
	}
	if leave {
		KeptMessages_close(kept)
		ui.requestFrame(ctx)
	}
}
