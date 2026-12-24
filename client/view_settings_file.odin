package client

import "core:fmt"
import "ui"

// Settings → General's settings file (#68): its two buttons, and the confirmation of an import,
// which takes the place of the whole tab while it is asked. State and actions are in
// settings_file_state.odin.
//
// Widget IDs, for the UI script: settings-export, settings-import; settings-import-servers and
// settings-import-names (the boxes), settings-import-confirm, settings-import-cancel.

SETTINGS_FILE_INTRO ::
	"Your voice, video and server settings in one file, to use them on another computer or to go " +
	"back to them later. Anybody who reads the file sees which servers you use and whom you " +
	"muted there. It does not hold your account: that is a key backup, under Keys."
SETTINGS_FILE_SERVERS_WARNING ::
	"Whoever made the file chose these addresses and the keys HayChat will trust there. Add them " +
	"only from a file you made yourself."
SETTINGS_FILE_NAMES_WARNING ::
	"This renames your account on the servers that use the name. If another account has the name " +
	"on a server, that server does not let you in until you change it."
SETTINGS_FILE_NOTHING_TEXT :: "Nothing in this file differs from your settings."

SettingsFileAction :: enum u8 {
	None,
	Export,
	Choose,
	ToggleServers,
	ToggleNames,
	Import,
	Cancel,
}

State_settingsFileAct :: proc(state: ^State, ctx: ^ui.Context, action: SettingsFileAction) {
	switch action {
	case .None:
		return
	case .Export:
		State_requestSettingsExport(state, ctx.window)
	case .Choose:
		State_requestSettingsFile(state, ctx.window)
	case .ToggleServers:
		State_settingsImportToggle(state, .AddServers)
	case .ToggleNames:
		State_settingsImportToggle(state, .TakeNames)
	case .Import:
		State_settingsImportConfirm(state)
	case .Cancel:
		State_settingsImportCancel(state)
	}
	ui.requestFrame(ctx)
}

@(private = "file")
settingsFileLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

viewSettingsFile :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	form: SettingsFileForm,
) -> (
	action: SettingsFileAction,
) {
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	settingsFileLabel(ctx, column, "Settings file")
	serverSettingsWrapped(ctx, column, SETTINGS_FILE_INTRO, ctx.theme.fgMuted)
	_ = ui.cutTop(column, labelGap * 2)
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if serverSettingsButton(ctx, &row, ui.idOf("settings-export"), "Export settings…", .Plain) {
		action = .Export
	}
	if serverSettingsButton(ctx, &row, ui.idOf("settings-import"), "Import settings…", .Plain) {
		action = .Choose
	}
	if len(form.error) > 0 || len(form.notice) > 0 {
		_ = ui.cutTop(column, labelGap)
		serverSettingsWrapped(ctx, column, form.error, ctx.theme.danger)
		serverSettingsWrapped(ctx, column, form.notice, ctx.theme.success)
	}
	return
}

// What the Import button would do, for its guard: what other lines say is another question.
@(private = "file")
settingsImportGuard :: proc(summary: SettingsFileSummary) -> ui.ID {
	hash := u64(ui.idOf("settings-import-guard"))
	for lines, section in summary {
		hash = u64(ui.idOf("section", int(hash), int(section)))
		for line in lines {
			hash = ui.hashString(hash, line)
		}
	}
	return ui.ID(hash)
}

// What an import does. A server that is not in the list, and a name, each wait for a box of
// their own below the lines that say which, so nothing is connected to, and nobody is renamed,
// by the Import button alone. All of this appears by itself, when the file dialog has closed or
// when the settings changed under it, so Import takes no click for a moment (ui/guard.odin).
viewSettingsImport :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect) {
	form := &state.settingsFile
	theme := ctx.theme
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	action := SettingsFileAction.None

	title := "Import these settings?"
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold)), title, theme.fg, .Bold)
	_ = ui.cutTop(column, sectionGap)
	if len(form.notice) > 0 {
		serverSettingsWrapped(ctx, column, form.notice, theme.warning)
		_ = ui.cutTop(column, sectionGap)
	}
	if !SettingsFileSummary_doesAnything(form.summary, ~{}) {
		serverSettingsWrapped(ctx, column, SETTINGS_FILE_NOTHING_TEXT, theme.fg)
		_ = ui.cutTop(column, sectionGap)
	}
	titles := [SettingsFileSection]string {
		.Changes    = "Changes",
		.Names      = "Names",
		.NewServers = "Servers that are not in your list",
		.Skipped    = "Not taken from the file",
	}
	for lines, section in form.summary {
		if len(lines) == 0 {
			continue
		}
		settingsFileLabel(ctx, column, titles[section])
		for line in lines {
			serverSettingsWrapped(ctx, column, fmt.tprintf("•  %s", line), theme.fg)
			_ = ui.cutTop(column, labelGap)
		}
		#partial switch section {
		case .Names:
			serverSettingsWrapped(ctx, column, SETTINGS_FILE_NAMES_WARNING, theme.fgMuted)
			_ = ui.cutTop(column, labelGap)
			boxID, ticked := ui.idOf("settings-import-names"), .TakeNames in form.options
			if adminCheckbox(ctx, column, boxID, "Take these names", ticked, true) {
				action = .ToggleNames
			}
		case .NewServers:
			serverSettingsWrapped(ctx, column, SETTINGS_FILE_SERVERS_WARNING, theme.warning)
			_ = ui.cutTop(column, labelGap)
			boxID, ticked := ui.idOf("settings-import-servers"), .AddServers in form.options
			text := "Add these servers and connect to them"
			if adminCheckbox(ctx, column, boxID, text, ticked, true) {
				action = .ToggleServers
			}
		}
		_ = ui.cutTop(column, sectionGap)
	}

	ready := SettingsFileSummary_doesAnything(form.summary, form.options)
	style := ready ? ServerSettingsButtonStyle.Primary : ServerSettingsButtonStyle.Inactive
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	importID := ui.idOf("settings-import-confirm")
	ui.beginGuard(ctx, settingsImportGuard(form.summary))
	if serverSettingsButton(ctx, &row, importID, "Import", style) && ready {
		action = .Import
	}
	ui.endGuard(ctx)
	if serverSettingsButton(ctx, &row, ui.idOf("settings-import-cancel"), "Cancel", .Plain) {
		action = .Cancel
	}
	// Last: it frees the lines drawn above.
	State_settingsFileAct(state, ctx, action)
}
