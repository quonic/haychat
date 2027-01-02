package client

// Video in the window (#89 design 9, #208): the call area above a room's transcript (grid and
// focused stage), its tiles, the monitor picker of the Screen button, Settings → Video and Server
// settings → Admin → Video. The view models are video_layout.odin and video_ui.odin; pictures
// come through viewVideoSurface (video_surface.odin) with the window's texture cache, which
// every procedure here takes as a parameter (never a global), so another window can draw the
// same streams. Clicks call the State actions after drawing.
//
// Widget IDs for GUI automation (server and room ID, then the user ID and the stream kind,
// 0 camera and 1 screen): video-tile, video-watch; video-sound (server, room and user ID) for the
// sign of a screen's sound; the picker's video-monitor (the monitor's index), video-monitor-sound
// and video-monitor-cancel; the voice bar's voice-camera, voice-screen and voice-screen-sound;
// Settings → Video's video-camera-device (index, -1 for the default), video-preview,
// video-camera-resolution (0 360p, 1 480p, 2 720p), video-camera-fps (15, 30),
// video-screen-resolution (0 720p, 1 1080p, 2 native), video-screen-fps (5, 15, 30),
// video-receive-cameras, video-pip-switch; Admin → Video's admin-video-camera, admin-video-screen,
// admin-video-field (server ID, then the VideoAdminField value), admin-video-save and
// admin-video-revert (server ID).

import "../common"
import "core:fmt"
import "ui"
import SDL "vendor:sdl3"

VIDEO_CALL_AREA_PADDING :: 8
VIDEO_TILE_GAP :: 8
VIDEO_TILE_CAPTION_HEIGHT :: 24
VIDEO_SPEAKING_RING :: 2
VIDEO_WATCH_BUTTON_WIDTH :: 120
VIDEO_PICKER_WIDTH :: 420
VIDEO_PREVIEW_WIDTH :: 360
// Drawn on the focused stage, so the way back is visible.
VIDEO_STAGE_HINT :: "Click or press Esc for the grid"
// Behind text drawn over a picture: the caption bar, and on the stage the hint.
VIDEO_LABEL_BACKDROP :: ui.Color{0, 0, 0, 150}

// Draws the call area into area for roomID: the room's tiles in the layout the user chose.
viewCallArea :: proc(
	state: ^State,
	ctx: ^ui.Context,
	cache: ^VideoTextureCache,
	area: ui.Rect,
	serverID, roomID: int,
) {
	ui.fillRect(ctx, area, ctx.theme.bg)
	tiles := buildVideoTiles(state, serverID, roomID)
	layout := &state.videoUI.layout
	inner := ui.shrink(area, ui.dp(ctx, VIDEO_CALL_AREA_PADDING))
	videoLayoutPlace(
		layout,
		tiles,
		inner,
		ui.dp(ctx, VIDEO_TILE_GAP),
		ui.dp(ctx, VIDEO_STRIP_MAX_HEIGHT),
	)
	// Esc on the focused stage returns to the grid (a menu or dialog takes the keys first).
	if layout.mode == .Focus {
		for event in ctx.input.events {
			if key, isKey := event.(ui.KeyPress); isKey && !key.repeat && key.key == SDL.K_ESCAPE {
				if State_messageEditIn(state, serverID, .Room, roomID) == nil {
					State_videoUnfocus(state)
					ui.requestFrame(ctx)
				}
			}
		}
	}
	clickedTile := -1
	watchTile := -1
	ui.pushClip(ctx, area)
	for placement in layout.placements {
		index := -1
		for tile, tileIndex in tiles {
			if tile.key == placement.key {
				index = tileIndex
			}
		}
		if index < 0 {
			continue
		}
		clicked, watch := viewVideoTile(state, ctx, cache, placement, &tiles[index])
		if clicked {
			clickedTile = index
		}
		if watch {
			watchTile = index
		}
	}
	ui.popClip(ctx)
	switch {
	case watchTile >= 0:
		State_videoWatchTile(state, tiles[watchTile].key)
	case clickedTile >= 0:
		State_videoTileClicked(state, tiles[clickedTile].key)
	}
}

// One tile: the picture (or Watch), the caption with the name and mute marks, a ring while the
// user speaks. Returns a click on the tile and on its Watch button.
@(private = "file")
viewVideoTile :: proc(
	state: ^State,
	ctx: ^ui.Context,
	cache: ^VideoTextureCache,
	placement: VideoPlacement,
	tile: ^VideoTile,
) -> (
	clicked: bool,
	watch: bool,
) {
	r := placement.rect
	if r.w < 2 || r.h < 2 {
		return
	}
	key := tile.key
	radius := ui.dp(ctx, ctx.theme.cornerRadius)
	ui.fillRoundedRect(ctx, r, radius, ctx.theme.surface)
	picture := ui.shrink(r, ui.dp(ctx, 1))
	// Where the caption and the hint go: the picture as drawn. A letterboxed picture (the
	// stage, a screen) is narrower or shorter than its tile, and text in the black bars beside
	// it would sit on no backdrop while the picture's own edge runs under it.
	shown := picture
	if tile.needsWatch {
		ui.fillRect(ctx, picture, ctx.theme.elevated)
		buttonW := min(ui.dp(ctx, VIDEO_WATCH_BUTTON_WIDTH), picture.w - ui.dp(ctx, 8))
		buttonH := min(ui.dp(ctx, ROW_HEIGHT), picture.h - ui.dp(ctx, 4))
		button := ui.Rect {
			picture.x + (picture.w - buttonW) / 2,
			picture.y + (picture.h - buttonH) / 2,
			buttonW,
			buttonH,
		}
		watch = ui.button(
			ctx,
			ui.idOf("video-watch", key.serverID, key.roomID, key.userID, int(key.kind)),
			button,
			tile.watchLabel,
			{
				align = .Center,
				font = .Bold,
				color = ctx.theme.onPrimary,
				background = ctx.theme.primary,
			},
		)
	} else {
		fit := VideoSurfaceFit.Fill
		if key.kind == .Screen || placement.kind == .Stage {
			fit = .Fit
		}
		surface := viewVideoSurface(ctx, cache, picture, key, fit, tile.note, tile.fps)
		if surface.hasPicture && fit == .Fit {
			shown = videoCaptionArea(picture, surface.target, ui.dp(ctx, VIDEO_WATCH_BUTTON_WIDTH))
		}
	}

	// The caption along the bottom of the picture: name, then mute or deafen.
	captionH := min(ui.dp(ctx, VIDEO_TILE_CAPTION_HEIGHT), shown.h / 3)
	caption := ui.Rect{shown.x, shown.y + shown.h - captionH, shown.w, captionH}
	ui.fillRect(ctx, caption, VIDEO_LABEL_BACKDROP)
	text := ui.shrinkXY(caption, ui.dp(ctx, 6), 0)
	marks := ""
	if tile.deafened {
		marks = "deafened"
	} else if tile.muted {
		marks = "muted"
	}
	if len(marks) > 0 {
		width := ui.textSize(ui.textGet(ctx, 0, .Regular, marks)).x
		ui.label(ctx, ui.cutRight(&text, width), marks, ctx.theme.danger)
		_ = ui.cutRight(&text, ui.dp(ctx, 6))
	}
	signClicked := viewSoundSign(state, ctx, &text, tile)
	if tile.sound == .TooMany {
		// It explains itself where there is room; else the sign does when the pointer rests on it.
		note := soundHearingNote(.TooMany)
		pad := ui.dp(ctx, 6)
		noteH := ui.wrappedTextHeight(ctx, note, shown.w - pad * 2) + pad
		if noteH * 2 < shown.h - captionH && !tile.needsWatch {
			box := ui.Rect{shown.x, caption.y - noteH, shown.w, noteH}
			ui.fillRect(ctx, box, VIDEO_LABEL_BACKDROP)
			ui.wrappedLabel(ctx, ui.shrinkXY(box, pad, pad / 2), note, ctx.theme.fg)
		}
	}
	ui.label(ctx, text, tile.label, ctx.theme.fg, tile.isSelf ? .Bold : .Regular)
	if placement.kind == .Stage && !tile.needsWatch {
		hintW := ui.textSize(ui.textGet(ctx, 0, .Regular, VIDEO_STAGE_HINT)).x
		hintW += ui.dp(ctx, 12)
		hintH := ui.lineHeight(ctx) + ui.dp(ctx, 4)
		hint := ui.Rect{shown.x + ui.dp(ctx, 6), shown.y + ui.dp(ctx, 6), hintW, hintH}
		if hint.w < shown.w && hint.h * 3 < shown.h {
			ui.fillRoundedRect(ctx, hint, ui.dp(ctx, 4), VIDEO_LABEL_BACKDROP)
			ui.label(ctx, hint, VIDEO_STAGE_HINT, ctx.theme.fg, align = .Center)
		}
	}
	if tile.speaking {
		ring := max(1, ui.dp(ctx, VIDEO_SPEAKING_RING))
		for step in 0 ..< int(ring) {
			ui.strokeRect(ctx, ui.shrink(r, f32(step)), ctx.theme.success)
		}
	}

	// After the Watch button and the sign, which take their own press first.
	id := ui.idOf("video-tile", key.serverID, key.roomID, key.userID, int(key.kind))
	it := ui.interact(ctx, id, r)
	if it.hovered {
		ctx.wantCursor = .POINTER
	}
	clicked = it.clicked && !watch && !signClicked
	if ui.contextMenuRequested(ctx, id, r) {
		State_requestContextMenu(
			state,
			VideoTileMenuTarget{key.serverID, key.roomID, key.userID, key.kind},
			ctx.input.mousePos,
		)
	}
	return
}

// The sign for a screen's sound at the right of text, a tile's caption or the picture-in-picture's
// bar, which loses its width. true when a click turned the sound off or on.
viewSoundSign :: proc(
	state: ^State,
	ctx: ^ui.Context,
	text: ^ui.Rect,
	tile: ^VideoTile,
) -> (
	clicked: bool,
) {
	sign := soundSign(tile.sound, tile.isSelf)
	if len(sign.icon) == 0 {
		return false
	}
	shown := sign.icon
	width := ui.textSize(ui.textGet(ctx, 0, .Regular, shown)).x
	if len(sign.word) > 0 {
		long := fmt.tprintf("%s %s", sign.icon, sign.word)
		longW := ui.textSize(ui.textGet(ctx, 0, .Regular, long)).x
		// The name keeps half of the caption.
		if longW * 2 <= text.w {
			shown, width = long, longW
		}
	}
	pad := ui.dp(ctx, 4)
	rect := ui.cutRight(text, width + pad * 2)
	_ = ui.cutRight(text, ui.dp(ctx, 2))
	id := ui.idOf("video-sound", tile.key.serverID, tile.key.roomID, tile.key.userID)
	// A light picture shines through the caption, and the grey waves that tell 🔊 from 🔇 would be
	// lost on it.
	plate := ctx.theme.bg
	if sign.click {
		it := ui.interact(ctx, id, rect)
		clicked = it.clicked
		if it.hovered {
			ctx.wantCursor = .POINTER
			plate = ctx.theme.pressed
		}
	} else {
		// A click is the tile's.
		ui.automationWidget(ctx, id, rect)
	}
	ui.fillRoundedRect(ctx, rect, ui.dp(ctx, 4), plate)
	ui.label(ctx, rect, shown, ctx.theme.fg, align = .Center)
	ui.tooltip(ctx, id, rect, sign.hint)
	if clicked {
		State_soundSignClicked(state, tile.key.serverID, tile.key.userID)
		ui.requestFrame(ctx)
	}
	return clicked
}

// Where a tile's caption and hint go when its picture is letterboxed into picture at drawn:
// the drawn picture, unless it is narrower than minWidth (a tall picture on a wide stage),
// when the caption keeps the tile's width so the name still fits. Pure.
videoCaptionArea :: proc(picture, drawn: ui.Rect, minWidth: f32) -> ui.Rect {
	shown := drawn
	if shown.w < minWidth {
		shown.x = picture.x
		shown.w = picture.w
	}
	// Never outside the tile (rounding).
	left := max(shown.x, picture.x)
	top := max(shown.y, picture.y)
	right := min(shown.x + shown.w, picture.x + picture.w)
	bottom := min(shown.y + shown.h, picture.y + picture.h)
	if right - left < 1 || bottom - top < 1 {
		return picture
	}
	return ui.Rect{left, top, right - left, bottom - top}
}

// The monitor picker of the Screen button (X11 and Windows): a dialog listing videoScreenMonitors.
// Drawn last, over everything.
viewMonitorPicker :: proc(state: ^State, ctx: ^ui.Context) {
	videoUI := &state.videoUI
	if !videoUI.pickerOpen {
		return
	}
	if dueMS := State_videoRefreshMonitorPicker(state, ctx.nowMS); dueMS != 0 {
		ui.requestFrameAt(ctx, dueMS)
	}
	overlayID := ui.idOf("video-monitor-picker")
	if ui.overlayPressedOutside(ctx, overlayID) {
		State_videoCloseMonitorPicker(state)
		return
	}
	for event in ui.overlayEvents(ctx, overlayID) {
		if key, isKey := event.(ui.KeyPress); isKey && key.key == SDL.K_ESCAPE {
			State_videoCloseMonitorPicker(state)
			return
		}
	}
	padding := ui.dp(ctx, PANEL_PADDING * 2)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	gap := ui.dp(ctx, ROW_SPACING)
	window := ctx.windowRect
	width := min(ui.dp(ctx, VIDEO_PICKER_WIDTH), window.w - padding * 2)
	count := len(videoUI.monitors)
	soundProblem := State_soundProblem(state)
	soundNote := soundProblem == .None ? SOUND_SHARES_TEXT : soundProblemText(soundProblem)
	soundNoteW := width - padding * 2 - adminCheckboxLabelInset(ctx)
	soundNoteH := ui.wrappedTextHeight(ctx, soundNote, soundNoteW)
	height := padding * 2 + rowH * 3 + f32(count) * (rowH + gap) + ui.dp(ctx, PANEL_PADDING)
	height += soundNoteH + ui.dp(ctx, PANEL_PADDING)
	rect := ui.Rect {
		window.x + (window.w - width) / 2,
		window.y + max((window.h - height) / 2, 0),
		width,
		height,
	}
	ui.beginOverlay(ctx, overlayID, rect)
	defer ui.endOverlay(ctx)
	ui.fillRoundedRect(ctx, rect, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.elevated)
	ui.strokeRect(ctx, rect, ctx.theme.border)
	content := ui.shrink(rect, padding)
	ui.label(ctx, ui.cutTop(&content, rowH), "Share which screen?", ctx.theme.fg, .Bold)
	// Above the screens, because a click on one of them shares it.
	soundClicked := adminCheckbox(
		ctx,
		&content,
		ui.idOf("video-monitor-sound"),
		SOUND_SHARE_LABEL,
		videoUI.sound.pickerShares && soundProblem == .None,
		soundProblem == .None,
	)
	soundRow := ui.cutTop(&content, soundNoteH)
	_ = ui.cutLeft(&soundRow, adminCheckboxLabelInset(ctx))
	ui.wrappedLabel(ctx, soundRow, soundNote, ctx.theme.fgMuted)
	_ = ui.cutTop(&content, ui.dp(ctx, PANEL_PADDING))
	chosen := -1
	for &monitor, index in videoUI.monitors {
		name := VideoScreenMonitor_name(&monitor)
		if len(name) == 0 {
			name = fmt.tprintf("Screen %d", index + 1)
		}
		text := fmt.tprintf(
			"%s  (%d×%d%s)",
			common.nameInText(name),
			monitor.width,
			monitor.height,
			monitor.primary ? ", primary" : "",
		)
		row := ui.cutTop(&content, rowH)
		if ui.button(ctx, ui.idOf("video-monitor", index), row, text) &&
		   State_videoPickerSettled(state, ctx.nowMS) {
			chosen = index
		}
		_ = ui.cutTop(&content, gap)
	}
	_ = ui.cutTop(&content, ui.dp(ctx, PANEL_PADDING))
	buttons := ui.cutTop(&content, rowH)
	cancelled := serverSettingsButton(
		ctx,
		&buttons,
		ui.idOf("video-monitor-cancel"),
		"Cancel",
		.Plain,
	)
	switch {
	case chosen >= 0:
		_ = State_videoShareMonitor(state, chosen)
	case soundClicked:
		videoUI.sound.pickerShares = !videoUI.sound.pickerShares
		ui.requestFrame(ctx)
	case cancelled:
		State_videoCloseMonitorPicker(state)
	}
}

// ── Settings → Video ──────────────────────────────────────────────

@(private = "file")
videoSettingsChoice :: proc(
	ctx: ^ui.Context,
	row: ^ui.Rect,
	id: ui.ID,
	text: string,
	selected: bool,
	width: f32,
) -> bool {
	options := ui.ButtonOptions {
		align    = .Center,
		selected = selected,
		color    = selected ? ctx.theme.fg : ctx.theme.fgMuted,
	}
	clicked := ui.button(ctx, id, ui.cutLeft(row, width), text, options)
	_ = ui.cutLeft(row, ui.dp(ctx, PANEL_PADDING))
	return clicked
}

@(private = "file")
videoSettingsLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

@(private = "file")
videoSettingsWrapped :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string, color: ui.Color) {
	if len(text) == 0 {
		return
	}
	height := ui.wrappedTextHeight(ctx, text, column.w)
	ui.wrappedLabel(ctx, ui.cutTop(column, height), text, color)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

// Settings → Video: the camera (device, live preview, resolution and rate), the screen's
// resolution and rate, and receiving cameras automatically. Changes apply to the next start.
viewVideoSettings :: proc(
	state: ^State,
	ctx: ^ui.Context,
	cache: ^VideoTextureCache,
	area: ui.Rect,
) {
	videoUI := &state.videoUI
	camera := Config_videoCameraSettings(state.config)
	screen := Config_videoScreenSettings(state.config)
	receive := Config_videoReceiveCameras(state.config)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	scrollID := ui.idOf("settings-video")
	offset := ui.scrollBegin(ctx, scrollID, area, videoUI.settingsContentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y

	// Camera device: the default, then every camera SDL lists.
	videoSettingsLabel(ctx, &column, "Camera")
	videoSettingsWrapped(ctx, &column, videoUI.cameraNote, ctx.theme.warning)
	deviceClicked := -2
	{
		row := ui.cutTop(&column, rowH)
		selected := len(camera.device) == 0
		options := ui.ButtonOptions {
			selected = selected,
			color    = selected ? ctx.theme.fg : ctx.theme.fgMuted,
		}
		if ui.button(ctx, ui.idOf("video-camera-device", -1), row, "System default", options) {
			deviceClicked = -1
		}
		_ = ui.cutTop(&column, ui.dp(ctx, ROW_SPACING))
	}
	for device, index in videoUI.cameraDevices {
		row := ui.cutTop(&column, rowH)
		selected := device.name == camera.device
		options := ui.ButtonOptions {
			selected = selected,
			color    = selected ? ctx.theme.fg : ctx.theme.fgMuted,
		}
		if ui.button(ctx, ui.idOf("video-camera-device", index), row, device.name, options) {
			deviceClicked = index
		}
		_ = ui.cutTop(&column, ui.dp(ctx, ROW_SPACING))
	}
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))

	// The live preview: the running camera's self view, or a preview source while asked for.
	previewKey, selfView := State_videoPreviewUsesSelfView(state)
	showing := selfView || videoUI.previewRunning
	previewClicked := false
	if !selfView {
		row := ui.cutTop(&column, rowH)
		text := videoUI.previewRunning ? "Hide preview" : "Show preview"
		previewClicked = serverSettingsButton(ctx, &row, ui.idOf("video-preview"), text, .Plain)
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	videoSettingsWrapped(ctx, &column, videoUI.previewError, ctx.theme.danger)
	if showing {
		if !selfView {
			previewKey = VIDEO_PREVIEW_KEY
		}
		width := min(column.w, ui.dp(ctx, VIDEO_PREVIEW_WIDTH))
		box := ui.cutTop(&column, width / VIDEO_TILE_ASPECT)
		box.w = width
		fps := videoUI.preview.fps
		if selfView {
			fps = camera.fps
		}
		_ = viewVideoSurface(ctx, cache, box, previewKey, .Fit, "", fps)
		if selfView {
			_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			videoSettingsWrapped(
				ctx,
				&column,
				"Your camera is on in voice: this is what others see.",
				ctx.theme.fgMuted,
			)
		}
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	_ = ui.cutTop(&column, sectionGap)

	choiceW := ui.dp(ctx, 96)
	cameraResolution := camera.resolution
	cameraFps := camera.fps
	videoSettingsLabel(ctx, &column, "Camera resolution")
	{
		row := ui.cutTop(&column, rowH)
		for text, resolution in VIDEO_CAMERA_RESOLUTION_VALUES {
			id := ui.idOf("video-camera-resolution", int(resolution))
			if videoSettingsChoice(ctx, &row, id, text, resolution == camera.resolution, choiceW) {
				cameraResolution = resolution
			}
		}
	}
	_ = ui.cutTop(&column, sectionGap)
	videoSettingsLabel(ctx, &column, "Camera frame rate")
	{
		row := ui.cutTop(&column, rowH)
		for fps in ([2]int{VIDEO_CAMERA_FPS_LOW, VIDEO_CAMERA_DEFAULT_FPS}) {
			text := fmt.tprintf("%d fps", fps)
			id := ui.idOf("video-camera-fps", fps)
			if videoSettingsChoice(ctx, &row, id, text, fps == camera.fps, choiceW) {
				cameraFps = fps
			}
		}
	}
	_ = ui.cutTop(&column, sectionGap)

	screenResolution := screen.resolution
	screenFps := screen.fps
	videoSettingsLabel(ctx, &column, "Screen sharing resolution")
	{
		row := ui.cutTop(&column, rowH)
		for resolution in VideoScreenResolution {
			id := ui.idOf("video-screen-resolution", int(resolution))
			text := videoScreenResolutionName(resolution)
			if text == "native" {
				text = "Native"
			}
			if videoSettingsChoice(ctx, &row, id, text, resolution == screen.resolution, choiceW) {
				screenResolution = resolution
			}
		}
	}
	_ = ui.cutTop(&column, sectionGap)
	videoSettingsLabel(ctx, &column, "Screen sharing frame rate")
	{
		row := ui.cutTop(&column, rowH)
		for fps in VIDEO_SCREEN_FPS_CHOICES {
			text := fmt.tprintf("%d fps", fps)
			id := ui.idOf("video-screen-fps", fps)
			if videoSettingsChoice(ctx, &row, id, text, fps == screen.fps, choiceW) {
				screenFps = fps
			}
		}
	}
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	videoSettingsWrapped(
		ctx,
		&column,
		"Changes apply the next time you turn your camera on or share your screen. The " +
		"server's limits always win.",
		ctx.theme.fgMuted,
	)
	_ = ui.cutTop(&column, sectionGap)

	videoSettingsLabel(ctx, &column, "Receiving")
	receiveClicked := adminCheckbox(
		ctx,
		&column,
		ui.idOf("video-receive-cameras"),
		"Show cameras automatically",
		receive,
		true,
	)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	videoSettingsWrapped(
		ctx,
		&column,
		"Off: a camera tile shows Show video until you click it. Screen shares always wait " +
		"for Watch.",
		ctx.theme.fgMuted,
	)
	_ = ui.cutTop(&column, sectionGap)

	pip := Config_videoPip(state.config)
	videoSettingsLabel(ctx, &column, "Away from the call")
	pipClicked := adminCheckbox(
		ctx,
		&column,
		ui.idOf("video-pip-switch"),
		"Show a small picture of the call",
		pip,
		true,
	)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	videoSettingsWrapped(
		ctx,
		&column,
		"While you look at another room, a direct message or settings during a call. Drag it to " +
		"another corner, or click it to go back to the call.",
		ctx.theme.fgMuted,
	)
	_ = ui.cutTop(&column, sectionGap)

	contentH := column.y - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != videoUI.settingsContentH {
		videoUI.settingsContentH = contentH
		ui.requestFrame(ctx)
	}

	// After drawing: these replace the config strings and lists drawn above.
	switch {
	case deviceClicked >= -1:
		device := ""
		if deviceClicked >= 0 {
			device = videoUI.cameraDevices[deviceClicked].name
		}
		next := camera
		next.device = device
		State_videoCameraSettingsChanged(state, next)
	case cameraResolution != camera.resolution || cameraFps != camera.fps:
		next := camera
		next.resolution = cameraResolution
		next.fps = cameraFps
		State_videoCameraSettingsChanged(state, next)
	case screenResolution != screen.resolution || screenFps != screen.fps:
		State_videoScreenSettingsChanged(state, {resolution = screenResolution, fps = screenFps})
	case receiveClicked:
		State_videoSetReceiveCameras(state, !receive)
	case pipClicked:
		State_videoSetPip(state, !pip)
	case previewClicked:
		if videoUI.previewRunning {
			State_videoPreviewStop(state)
		} else {
			_ = State_videoPreviewStart(state)
		}
	}
}

// ── Server settings → Admin → Video ───────────────────────────────

// What Admin → Video asks for this frame.
VideoAdminAction :: enum u8 {
	None,
	Save,
	Revert,
}

// Admin → Video (admins, design 4.1 and 9.1): the three switches and every limit, saved with
// ClientAdminSetVideoSettings. Draws into column; the caller runs the action after drawing.
viewAdminVideo :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
) -> VideoAdminAction {
	State_videoAdminSync(state, serverID)
	form := &state.videoUI.admin
	action := VideoAdminAction.None
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), "Video", ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	if adminCheckbox(
		ctx,
		column,
		ui.idOf("admin-video-camera", serverID),
		"Allow camera video",
		form.cameraEnabled,
		true,
	) {
		form.cameraEnabled = !form.cameraEnabled
		form.dirty = true
	}
	if adminCheckbox(
		ctx,
		column,
		ui.idOf("admin-video-screen", serverID),
		"Allow screen sharing",
		form.screenEnabled,
		true,
	) {
		form.screenEnabled = !form.screenEnabled
		form.dirty = true
	}
	if adminCheckbox(
		ctx,
		column,
		ui.idOf("admin-video-sound", serverID),
		"Allow sound with a shared screen",
		form.screenSoundEnabled,
		true,
	) {
		form.screenSoundEnabled = !form.screenSoundEnabled
		form.dirty = true
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	labelW := min(column.w * 0.6, ui.dp(ctx, 300))
	for field in VideoAdminField {
		line := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
		labelRect := ui.cutLeft(&line, labelW)
		ui.label(ctx, labelRect, VIDEO_ADMIN_FIELD_LABELS[field], ctx.theme.fg)
		id := ui.idOf("admin-video-field", serverID, int(field))
		buffer := &form.fields[field]
		result := ui.textInput(ctx, id, line, buffer, "", 8)
		for index := len(buffer) - 1; index >= 0; index -= 1 {
			if buffer[index] < '0' || buffer[index] > '9' {
				ordered_remove(buffer, index)
			}
		}
		if result.changed {
			form.dirty = true
		}
		if result.submitted {
			action = .Save
		}
		_ = ui.cutTop(column, ui.dp(ctx, ROW_SPACING))
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	serverSettingsWrapped(
		ctx,
		column,
		"0 streams lets nobody start one. A lower limit keeps running streams; turning a kind " +
		"off ends its streams at once.",
		ctx.theme.fgMuted,
	)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	if len(form.error) > 0 {
		serverSettingsWrapped(ctx, column, form.error, ctx.theme.danger)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	} else if request := &state.adminRequest;
	   request.serverID == serverID && request.action == .SetVideoSettings {
		text := request.pending ? "Saving…" : request.error
		color := ctx.theme.danger
		if !request.pending && len(request.error) == 0 {
			text = form.dirty ? "" : "Saved."
			color = ctx.theme.fgMuted
		}
		if request.pending {
			color = ctx.theme.fgMuted
		}
		if len(text) > 0 {
			serverSettingsWrapped(ctx, column, text, color)
			_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		}
	}
	row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT + 4))
	if serverSettingsButton(ctx, &row, ui.idOf("admin-video-save", serverID), "Save", .Primary) {
		action = .Save
	}
	if form.dirty &&
	   serverSettingsButton(ctx, &row, ui.idOf("admin-video-revert", serverID), "Revert", .Plain) {
		action = .Revert
	}
	viewAdminVideoLoad(state, ctx, column, serverID)
	return action
}

// Admin → Video's current load (protocol 37, #237): streams, viewers, the budget in use, what
// the relay sent, and whether the budget lowers targets. Refreshed by State_videoLoadTick.
@(private = "file")
viewAdminVideoLoad :: proc(state: ^State, ctx: ^ui.Context, column: ^ui.Rect, serverID: int) {
	view := buildAdminVideoLoadView(state, serverID)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), "Current load", ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	if !view.hasLoad {
		text := view.pending ? "Asking the server…" : "The server has not reported its load yet."
		serverSettingsWrapped(ctx, column, text, ctx.theme.fgMuted)
		return
	}
	labelW := min(column.w * 0.35, ui.dp(ctx, 140))
	for fact in view.facts {
		line := ui.cutTop(column, ui.lineHeight(ctx) + ui.dp(ctx, 4))
		ui.label(ctx, ui.cutLeft(&line, labelW), fact[0], ctx.theme.fgMuted)
		ui.pushClip(ctx, line)
		ui.label(ctx, line, fact[1], ctx.theme.fg)
		ui.popClip(ctx)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	color := view.scaling ? ctx.theme.warning : ctx.theme.fgMuted
	serverSettingsWrapped(ctx, column, view.scalingText, color)
}

// Runs Admin → Video's action after the screen was drawn.
runVideoAdminAction :: proc(state: ^State, action: VideoAdminAction) {
	switch action {
	case .None:
	case .Save:
		_ = State_videoAdminSave(state)
	case .Revert:
		State_videoAdminRevert(state)
	}
}

// ── Voice bar toggles ─────────────────────────────────────────────

// Draws the Camera and Screen toggles into row (two halves). Returns which was clicked. A right
// click on Screen opens its menu.
viewVoiceBarVideoButtons :: proc(
	state: ^State,
	ctx: ^ui.Context,
	row: ui.Rect,
) -> (
	cameraClicked, screenClicked: bool,
) {
	buttons := buildVoiceBarVideoButtons(state)
	gap := ui.dp(ctx, 4)
	row := row
	camera := ui.cutLeft(&row, (row.w - gap) / 2)
	_ = ui.cutLeft(&row, gap)
	cameraClicked = viewVoiceBarToggle(ctx, ui.idOf("voice-camera"), camera, buttons[.Camera])
	screenID := ui.idOf("voice-screen")
	screenClicked = viewVoiceBarToggle(ctx, screenID, row, buttons[.Screen])
	if ui.contextMenuRequested(ctx, screenID, row) {
		State_requestContextMenu(
			state,
			ShareScreenMenuTarget{state.voice.serverID, state.voice.roomID},
			ctx.input.mousePos,
		)
	}
	return
}

// One toggle: selected while it is on, grey while it cannot start.
viewVoiceBarToggle :: proc(
	ctx: ^ui.Context,
	id: ui.ID,
	rect: ui.Rect,
	button: VoiceBarVideoButton,
) -> bool {
	options := ui.ButtonOptions {
		align      = .Center,
		selected   = button.active,
		background = button.active ? ctx.theme.selected : ctx.theme.hover,
		color      = button.enabled ? ctx.theme.fg : ctx.theme.fgMuted,
	}
	if button.active && !button.busy {
		options.color = ctx.theme.success
	}
	clicked := ui.button(ctx, id, rect, button.label, options)
	if len(button.reason) > 0 {
		ui.tooltip(ctx, id, rect, button.reason)
	}
	return clicked && button.enabled
}
