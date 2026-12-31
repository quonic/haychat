package client

import "../common"
import "core:fmt"
import "ui"

// The first-run and settings screen. On first run it fills the window and asks only for a
// display name and one server; later it opens from the rail's gear button, lists the
// configured servers (each opens its own Server settings, view_server_settings.odin, where
// its address, label and key are changed or it is removed) and adds new ones, and exports and
// imports a settings file (view_settings_file.odin).

SETTINGS_COLUMN_WIDTH :: 480
SETTINGS_PORT_WIDTH :: 104
SETTINGS_SECTION_GAP :: 20
SETTINGS_LABEL_GAP :: 6
SETTINGS_INVITE_CODE_LABEL :: "I have an invite code"
SETTINGS_INVITE_CODE_NOTE ::
	"The server then shows its sign-up screen, where you enter the code, even if anyone may " +
	"sign up there."
SETTINGS_RESTORE_KEYS_LABEL :: "Restore from a key backup…"
SETTINGS_PHOTO_DETAILS_LABEL :: "Remove location and camera details from photos"
SETTINGS_PHOTO_DETAILS_NOTE ::
	"PNG, JPEG, GIF and WebP pictures are sent without the place, time, camera and comments " +
	"stored in them. The files on your disk stay as they are."
SETTINGS_PHOTO_DETAILS_OTHERS ::
	"Other files, HEIC photos and videos too, are sent with everything in them. A change here " +
	"applies to the files you attach from now on."

settingsLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

settingsWrapped :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string, color: ui.Color) {
	height := ui.wrappedTextHeight(ctx, text, column.w)
	ui.wrappedLabel(ctx, ui.cutTop(column, height), text, color)
}

// Draws a single-line field. Returns true when Enter was pressed in it.
@(private = "file")
settingsField :: proc(
	ctx: ^ui.Context,
	r: ui.Rect,
	id: ui.ID,
	buffer: ^[dynamic]u8,
	placeholder: string,
	maxBytes: int,
) -> bool {
	result := ui.textInput(ctx, id, r, buffer, placeholder, maxBytes)
	// These fields are single line; Shift+Enter would otherwise insert a newline.
	for index := len(buffer) - 1; index >= 0; index -= 1 {
		if buffer[index] == '\n' || buffer[index] == '\r' {
			ordered_remove(buffer, index)
		}
	}
	return result.submitted
}

// The Files tab (#287).
@(private = "file")
viewFilesSettings :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) {
	column := area
	settingsLabel(ctx, &column, "Photos")
	clicked := adminCheckbox(
		ctx,
		&column,
		ui.idOf("settings-photo-details"),
		SETTINGS_PHOTO_DETAILS_LABEL,
		Config_removePhotoDetails(state.config),
		true,
	)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	settingsWrapped(ctx, &column, SETTINGS_PHOTO_DETAILS_NOTE, ctx.theme.fgMuted)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	settingsWrapped(ctx, &column, SETTINGS_PHOTO_DETAILS_OTHERS, ctx.theme.fgMuted)
	if clicked {
		State_toggleRemovePhotoDetails(state)
	}
}

viewSettings :: proc(state: ^State, ctx: ^ui.Context, r: ui.Rect) {
	ui.fillRect(ctx, r, ctx.theme.surface)
	firstRun := State_needsFirstRunSetup(state.config)
	form := &state.settings

	padding := ui.dp(ctx, 24)
	width := min(r.w - padding * 2, ui.dp(ctx, SETTINGS_COLUMN_WIDTH))
	column := ui.Rect{r.x + (r.w - width) / 2, r.y + ui.dp(ctx, 56), width, r.h - ui.dp(ctx, 80)}
	ui.pushClip(ctx, r)
	defer ui.popClip(ctx)

	rowH := ui.dp(ctx, ROW_HEIGHT)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	title := firstRun ? "Welcome to HayChat" : "Settings"
	ui.label(ctx, ui.cutTop(&column, ui.lineHeight(ctx, .Bold) * 1.5), title, ctx.theme.fg, .Bold)
	if !firstRun {
		// Tabs: General (name and servers), Voice, Video, Keys, Files, Storage and Devices. Voice,
		// video and file settings apply as they change.
		tabs := ui.cutTop(&column, rowH)
		tabGap := ui.dp(ctx, 4)
		tabCount := f32(len(SettingsTab))
		// Each is as wide as its label, and all share what is left of the row.
		labelW: [SettingsTab]f32
		spare := min(tabs.w, ui.dp(ctx, 112) * tabCount) - tabGap * (tabCount - 1)
		for text, tab in SETTINGS_TAB_LABELS {
			labelW[tab] = ui.textSize(ui.textGet(ctx, 0, .Bold, text)).x
			spare -= labelW[tab]
		}
		clickedTab := form.tab
		for tab in SettingsTab {
			text := SETTINGS_TAB_LABELS[tab]
			tabOptions := ui.ButtonOptions {
				align    = .Center,
				selected = form.tab == tab,
				color    = form.tab == tab ? ctx.theme.fg : ctx.theme.fgMuted,
				font     = .Bold,
			}
			tabID := ui.idOf("settings-tab", int(tab))
			tabRect := ui.cutLeft(&tabs, labelW[tab] + spare / tabCount)
			if ui.button(ctx, tabID, tabRect, text, tabOptions) {
				clickedTab = tab
			}
			_ = ui.cutLeft(&tabs, tabGap)
		}
		ui.divider(ctx, ui.cutTop(&column, ui.dp(ctx, 4)))
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
		if clickedTab != form.tab {
			State_selectSettingsTab(state, clickedTab)
		}
		State_videoPipSetArea(state, {r.x, column.y, r.w, r.y + r.h - column.y})
		if form.tab == .Voice {
			viewVoiceSettings(state, ctx, column)
			return
		}
		if form.tab == .Video {
			viewVideoSettings(state, ctx, State_videoMainCache(state), column)
			return
		}
		if form.tab == .Files {
			viewFilesSettings(state, ctx, column)
			return
		}
		if form.tab == .Storage {
			viewStorage(state, ctx, column)
			return
		}
		if form.tab == .Devices {
			viewDevices(state, ctx, column)
			return
		}
	}
	// On first run too (#84): a new computer gets its account back before it makes one.
	if form.tab == .Keys {
		viewKeyBackup(state, ctx, column)
		return
	}
	// General, and the confirmation of an import in its place (#68).
	scrollID := ui.idOf("settings-general")
	// What a click below asks for is for the next frame, which shows something else.
	scroll := form.scroll
	form.scroll = .Stay
	if scroll == .Top {
		ui.scrollToTop(ctx, scrollID)
	}
	area := column
	offset := ui.scrollBegin(ctx, scrollID, area, form.contentH)
	column = {area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	if state.settingsFile.confirming && !firstRun {
		viewSettingsImport(state, ctx, &column)
	} else {
		viewGeneralSettings(state, ctx, &column, firstRun)
	}
	contentH := column.y + sectionGap - top
	ui.scrollEnd(ctx, scrollID, area)
	if scroll == .End {
		ui.scrollBy(ctx, scrollID, contentH)
	}
	if contentH != form.contentH {
		form.contentH = contentH
		ui.requestFrame(ctx)
	}
}

// The display name, the server list, and at the end the settings file; on first run the name, one
// server, and the way to a key backup.
@(private = "file")
viewGeneralSettings :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect, firstRun: bool) {
	form := &state.settings
	rowH := ui.dp(ctx, ROW_HEIGHT)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	intro :=
		"Changing your name reconnects to every server that has no name of its own. A " +
		"server's address, label and name for that server alone are in its own settings."
	if firstRun {
		intro = "Choose the name other people will see, then the server to connect to."
	}
	settingsWrapped(ctx, column, intro, ctx.theme.fgMuted)
	_ = ui.cutTop(column, sectionGap)

	submitted := false
	inputW := column.w
	settingsLabel(ctx, column, "Display name")
	nameID := ui.idOf("settings-name")
	nameRect := ui.cutTop(column, ui.textInputHeight(ctx, nameID, form.displayName[:], inputW))
	nameMax := DISPLAY_NAME_MAX_BYTES
	if settingsField(ctx, nameRect, nameID, &form.displayName, "e.g. alice", nameMax) {
		submitted = true
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	settingsWrapped(
		ctx,
		column,
		"At least 2 characters, at most 32 bytes (accented letters and emoji take 2 to 4 bytes). " +
		"A server reserves a name for the first device that uses it.",
		ctx.theme.fgMuted,
	)
	_ = ui.cutTop(column, sectionGap)

	// The server list: each row opens that server's own settings.
	openServerID := 0
	if !firstRun {
		settingsLabel(ctx, column, "Servers")
		for server in state.config.servers {
			row := ui.cutTop(column, rowH)
			name := common.nameInText(server.name)
			text := fmt.tprintf("%s   %s:%d  ›", name, server.host, server.port)
			serverButtonID := ui.idOf("settings-server", server.id)
			if ui.button(ctx, serverButtonID, row, text) {
				openServerID = server.id
			}
			ui.tooltip(ctx, serverButtonID, row, "Server settings")
			_ = ui.cutTop(column, ui.dp(ctx, ROW_SPACING))
		}
		_ = ui.cutTop(column, sectionGap)
	}

	addressTitle := firstRun ? "Server" : "Add a server"
	settingsLabel(ctx, column, addressTitle)
	hostID := ui.idOf("settings-host", form.editingServerID)
	portID := ui.idOf("settings-port", form.editingServerID)
	gap := ui.dp(ctx, PANEL_PADDING)
	portW := ui.dp(ctx, SETTINGS_PORT_WIDTH)
	fieldH := ui.textInputHeight(ctx, hostID, form.serverHost[:], inputW - portW - gap)
	fields := ui.cutTop(column, fieldH)
	portRect := ui.cutRight(&fields, portW)
	_ = ui.cutRight(&fields, gap)
	hostPlaceholder := "Host name or IP address, e.g. chat.example.com"
	hostMax := SERVER_HOST_MAX_BYTES
	if settingsField(ctx, fields, hostID, &form.serverHost, hostPlaceholder, hostMax) {
		submitted = true
	}
	if settingsField(ctx, portRect, portID, &form.serverPort, "Port", SERVER_PORT_MAX_BYTES) {
		submitted = true
	}
	if !firstRun && form.editingServerID == 0 {
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		hint := "Leave the host empty to only save your name."
		settingsWrapped(ctx, column, hint, ctx.theme.fgMuted)
	}
	// Protocol 25: on a server where anyone may sign up, the first connection would make a
	// plain account before Server settings' Use an invite code could be turned on.
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	inviteCodeClicked := adminCheckbox(
		ctx,
		column,
		ui.idOf("settings-invite-code", form.editingServerID),
		SETTINGS_INVITE_CODE_LABEL,
		form.useInviteCode,
		true,
	)
	settingsWrapped(ctx, column, SETTINGS_INVITE_CODE_NOTE, ctx.theme.fgMuted)

	if len(form.error) > 0 {
		_ = ui.cutTop(column, ui.dp(ctx, PANEL_PADDING))
		settingsWrapped(ctx, column, form.error, ctx.theme.danger)
	}
	_ = ui.cutTop(column, sectionGap)

	buttons := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	buttonW := ui.dp(ctx, 120)
	applyText := firstRun ? "Connect" : "Save"
	applyOptions := ui.ButtonOptions {
		align      = .Center,
		font       = .Bold,
		color      = ctx.theme.onPrimary,
		background = ctx.theme.primary,
	}
	applyRect := ui.cutLeft(&buttons, buttonW)
	if ui.button(ctx, ui.idOf("settings-apply"), applyRect, applyText, applyOptions) {
		submitted = true
	}
	closeClicked := false
	if !firstRun {
		_ = ui.cutLeft(&buttons, gap)
		cancelOptions := ui.ButtonOptions {
			align      = .Center,
			background = ctx.theme.hover,
		}
		closeClicked = ui.button(
			ctx,
			ui.idOf("settings-cancel"),
			ui.cutLeft(&buttons, buttonW),
			"Cancel",
			cancelOptions,
		)
	}
	restoreClicked := false
	if firstRun {
		_ = ui.cutTop(column, sectionGap)
		settingsLabel(ctx, column, "Already have an account?")
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		restoreClicked = serverSettingsButton(
			ctx,
			&row,
			ui.idOf("settings-restore-keys"),
			SETTINGS_RESTORE_KEYS_LABEL,
			.Plain,
		)
	}

	fileAction := SettingsFileAction.None
	picturesClicked := PictureSettingsClick.None
	if !firstRun {
		_ = ui.cutTop(column, sectionGap)
		ui.divider(ctx, ui.cutTop(column, ui.dp(ctx, 4)))
		_ = ui.cutTop(column, sectionGap)
		picturesClicked = viewPictureSettings(state, ctx, column)
		_ = ui.cutTop(column, sectionGap)
		fileAction = viewSettingsFile(ctx, column, state.settingsFile)
	}

	// Actions run last: they can reallocate the server list drawn above.
	switch {
	case inviteCodeClicked:
		State_toggleSettingsInviteCode(state)
	case submitted:
		State_applySettings(state)
	case closeClicked:
		State_closeSettings(state)
	case restoreClicked:
		State_openKeyRestore(state)
	case picturesClicked == .Load:
		State_setPictureAutoLoad(state, !Config_pictureAutoLoad(state.config))
	case picturesClicked == .Play:
		State_setPicturesPlay(state, !State_picturesPlay(state))
	case fileAction != .None:
		State_settingsFileAct(state, ctx, fileAction)
	case openServerID != 0:
		State_openServerSettings(state, openServerID)
	}
}
