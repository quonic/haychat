package client

import "../common"
import "core:fmt"
import "ui"

// Delete everything on this computer (#86 MD6): the question, a page of Settings → Devices, and
// how it went, which takes the whole window because there is no account any more. What it does is
// in delete_everything.odin.
//
// Widget IDs, for the UI script: delete-everything, delete-cancel, delete-again and delete-close.

DELETE_EVERYTHING_TEXT ::
	"HayChat deletes all that it has here: your messages, your account's keys and the settings. " +
	"That cannot be undone, and messages that are only on this computer are lost."
DELETE_EVERYTHING_WARNING ::
	"If you did not remove this computer yourself, delete nothing. Somebody else then has your " +
	"account's key, and what is here may be all that you have left."
DELETE_EVERYTHING_REST_TEXT ::
	"Files that you saved from messages stay. The disk may also still have parts of what was " +
	"deleted, so before this computer goes to somebody else, erase the whole disk."
// Also when HayChat knows of none: a computer does not note the file that it was added with.
DELETE_EVERYTHING_BACKUPS_TEXT ::
	"Key backup files stay too, also the one that this computer was added with. They have your " +
	"account's key in them, so delete them yourself."
DELETE_EVERYTHING_FILES_TEXT :: "HayChat knows where these are:"
DELETE_EVERYTHING_OLD_CONFIG_TEXT ::
	"The settings file of a very old HayChat is still there. It has an account's key in it, and " +
	"HayChat would start with it again. Delete it yourself:"
DELETE_EVERYTHING_FAILED_TEXT ::
	"HayChat could not delete these. Close other programs that may have them open, and try again. " +
	"If you close HayChat, it goes on with this at its next start."

// The question. Returns whether it is done with.
viewDeleteEverything :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	back: bool,
) {
	form := &state.devices
	theme := ctx.theme
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	if !State_canDeleteEverything(state) {
		// It was added again in the meantime.
		return true
	}
	removalHeading(ctx, column, "Delete everything on this computer?")
	serverSettingsWrapped(ctx, column, DELETE_EVERYTHING_WARNING, theme.warning)
	_ = ui.cutTop(column, sectionGap)
	serverSettingsWrapped(ctx, column, deleteEverythingAccountText(state), theme.fg)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	serverSettingsWrapped(ctx, column, DELETE_EVERYTHING_TEXT, theme.fg)
	_ = ui.cutTop(column, sectionGap)
	serverSettingsWrapped(ctx, column, DELETE_EVERYTHING_REST_TEXT, theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)
	viewFilesWithKey(state, ctx, column)
	if len(form.problem) > 0 {
		serverSettingsWrapped(ctx, column, form.problem, theme.danger)
		_ = ui.cutTop(column, sectionGap)
	}
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	// Not with the second half of the click that opened it.
	ui.beginGuard(ctx, ui.idOf("delete-guard"))
	id := ui.idOf("delete-everything")
	confirmed := serverSettingsButton(ctx, &row, id, "Delete everything", .DangerArmed)
	ui.endGuard(ctx)
	if confirmed {
		form.problem = State_deleteEverything(state)
		ui.requestFrame(ctx)
		return false
	}
	return serverSettingsButton(ctx, &row, ui.idOf("delete-cancel"), "Cancel", .Plain)
}

// Where the account goes on. In the temporary allocator.
@(private = "file")
deleteEverythingAccountText :: proc(state: ^State) -> string {
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	devices := State_activeDevices(state, &buffer)
	names := make([dynamic]string, context.temp_allocator)
	for device in devices {
		if title := State_deviceTitle(state, device.deviceKey); title != DEVICE_WITHOUT_NAME {
			append(&names, title)
		}
	}
	switch {
	case len(names) == len(devices):
		others := namesInShortText(names[:])
		return fmt.tprintf("Your account stays on %s.", others)
	case len(devices) == 1:
		return "Your account stays on your other computer."
	}
	return fmt.tprintf("Your account stays on your %d other computers.", len(devices))
}

@(private = "file")
viewFilesWithKey :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) {
	everything := &state.everything
	serverSettingsWrapped(ctx, column, DELETE_EVERYTHING_BACKUPS_TEXT, ctx.theme.warning)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	if len(everything.files) > 0 {
		viewPaths(ctx, column, DELETE_EVERYTHING_FILES_TEXT, everything.files[:])
	}
	if len(everything.oldConfig) > 0 {
		viewPaths(ctx, column, DELETE_EVERYTHING_OLD_CONFIG_TEXT, {everything.oldConfig})
	}
}

@(private = "file")
viewPaths :: proc(ctx: ^ui.Context, column: ^ui.Rect, about: string, paths: []string) {
	serverSettingsWrapped(ctx, column, about, ctx.theme.warning)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	for path in paths {
		serverSettingsWrapped(ctx, column, pathInOneLine(path), ctx.theme.fg)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
}

// How it went. Takes the window (viewApp).
viewDeleted :: proc(state: ^State, ctx: ^ui.Context, r: ui.Rect) {
	everything := &state.everything
	theme := ctx.theme
	ui.fillRect(ctx, r, theme.surface)
	padding := ui.dp(ctx, 24)
	width := min(r.w - padding * 2, ui.dp(ctx, SETTINGS_COLUMN_WIDTH))
	area := ui.Rect{r.x + (r.w - width) / 2, r.y + ui.dp(ctx, 56), width, r.h - ui.dp(ctx, 80)}
	scrollID := ui.idOf("deleted")
	offset := ui.scrollBegin(ctx, scrollID, area, everything.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	defer {
		contentH := column.y + ui.dp(ctx, SETTINGS_SECTION_GAP) - top
		ui.scrollEnd(ctx, scrollID, area)
		if contentH != everything.contentH {
			everything.contentH = contentH
			ui.requestFrame(ctx)
		}
	}
	if everything.job != nil {
		removalHeading(ctx, &column, "Deleting everything…")
		return
	}
	deletion := &everything.deletion
	if deletion.failed {
		removalHeading(ctx, &column, "Some files are still there.")
		viewPaths(ctx, &column, DELETE_EVERYTHING_FAILED_TEXT, restTexts(deletion^, true))
	} else {
		removalHeading(ctx, &column, "Everything that HayChat had on this computer is deleted.")
	}
	if others := restTexts(deletion^, false); len(others) > 0 {
		viewPaths(ctx, &column, "HayChat left these where they are:", others)
	}
	viewFilesWithKey(state, ctx, &column)
	serverSettingsWrapped(ctx, &column, DELETE_EVERYTHING_REST_TEXT, theme.fgMuted)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	row := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
	// They take the place of the button that deletes.
	ui.beginGuard(ctx, ui.idOf("deleted-guard"))
	defer ui.endGuard(ctx)
	if deletion.failed &&
	   serverSettingsButton(ctx, &row, ui.idOf("delete-again"), "Try again", .Primary) {
		State_deleteEverythingAgain(state)
		ui.requestFrame(ctx)
	}
	style := deletion.failed ? ServerSettingsButtonStyle.Plain : .Primary
	if serverSettingsButton(ctx, &row, ui.idOf("delete-close"), "Close HayChat", style) {
		everything.closes = true
		ui.requestFrame(ctx)
	}
}

// Those that could not be deleted, or the others. In the temporary allocator.
@(private = "file")
restTexts :: proc(deletion: ProfileDeletion, failed: bool) -> []string {
	texts := make([dynamic]string, context.temp_allocator)
	for rest in deletion.rest {
		if (rest.kind == .NotDeleted) == failed {
			append(&texts, ProfileRest_text(rest))
		}
	}
	if more := failed ? deletion.moreFailed : deletion.moreOthers; more > 0 {
		append(&texts, fmt.tprintf("and %d more", more))
	}
	return texts[:]
}
