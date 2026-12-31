package client

// Draws the call's picture-in-picture (#225, video_pip.odin) on the UI's panel, over the screen and
// under menus and dialogs (ui/overlay.odin).
//
// Widget IDs for GUI automation: video-pip (the picture; a click goes to the call),
// video-pip-close, and video-pip-stream, which says what it shows as video-tile does (server, room
// and user ID, then 0 for a camera and 1 for a screen).

import "core:fmt"
import "ui"

VIDEO_PIP_BAR_HEIGHT :: 24
// How far the pointer moves with the button down before a click becomes a drag.
VIDEO_PIP_DRAG_START :: 6

// After the screen was drawn, before every overlay.
viewVideoPip :: proc(state: ^State, ctx: ^ui.Context) {
	pip := &state.videoUI.pip
	tile, shown := State_videoPipTile(state)
	barH := ui.dp(ctx, VIDEO_PIP_BAR_HEIGHT)
	size, fits := videoPipSize(pip.area, ctx.scale, barH)
	// A picture's larger view covers the window, so nobody sees it there.
	if !shown || !fits || state.pictures.large.open {
		pip.dragging = false
		return
	}
	if pip.dueMS != 0 {
		ui.requestFrameAt(ctx, pip.dueMS)
	}
	mouse := ctx.input.mousePos
	rect := videoPipCornerRect(pip.area, size, ui.dp(ctx, VIDEO_PIP_MARGIN), pip.corner)
	if pip.dragging {
		rect = videoPipDragRect(pip.area, size, mouse - pip.grab)
	}
	videoLayoutPlacePip(&state.videoUI.layout, pip.key, rect)

	id := ui.idOf("video-pip")
	ui.beginPanel(ctx, id, rect)
	defer ui.endPanel(ctx)
	// It comes by itself when somebody starts a camera: a click that was meant for the message
	// under it must not leave the room.
	ui.beginGuard(ctx, id)
	defer ui.endGuard(ctx)

	key := tile.key
	ui.automationWidget(
		ctx,
		ui.idOf("video-pip-stream", key.serverID, key.roomID, key.userID, int(key.kind)),
		rect,
	)
	line := max(1, ui.dp(ctx, 1))
	ui.fillRect(ctx, rect, tile.speaking ? ctx.theme.success : ctx.theme.border)
	picture := ui.shrink(rect, tile.speaking ? max(1, ui.dp(ctx, VIDEO_SPEAKING_RING)) : line)
	bar := ui.cutTop(&picture, barH)
	fit := key.kind == .Screen ? VideoSurfaceFit.Fit : .Fill
	cache := State_videoMainCache(state)
	_ = viewVideoSurface(ctx, cache, picture, key, fit, tile.note, tile.fps)

	ui.fillRect(ctx, bar, ctx.theme.elevated)
	closeRect := ui.cutRight(&bar, bar.h)
	closeClicked := ui.button(ctx, ui.idOf("video-pip-close"), closeRect, "×", {align = .Center, font = .Bold})

	it := ui.interact(ctx, id, rect)
	switch {
	case it.pressed:
		pip.pressedAt = mouse
		pip.grab = mouse - {rect.x, rect.y}
	case it.held && !pip.dragging:
		moved := mouse - pip.pressedAt
		pip.dragging = max(abs(moved.x), abs(moved.y)) >= ui.dp(ctx, VIDEO_PIP_DRAG_START)
	}
	dropped := pip.dragging && (!it.held || ctx.input.mouseReleased[.Left])

	text := tile.label
	switch {
	case pip.dragging:
		ctx.wantCursor = .MOVE
	case ui.mouseOver(ctx, closeRect):
		text = "Hide"
	case it.hovered:
		ctx.wantCursor = .POINTER
		text = fmt.tprintf("Go to %s", voiceRoomPlaceText(state, key.serverID, key.roomID))
	}
	ui.label(ctx, ui.shrinkXY(bar, ui.dp(ctx, 6), 0), text, ctx.theme.fg)

	switch {
	case dropped:
		pip.corner = videoPipNearestCorner(pip.area, rect)
		pip.dragging = false
		ui.requestFrame(ctx)
	case closeClicked:
		State_videoPipClose(state)
		ui.requestFrame(ctx)
	case it.clicked && !pip.dragging:
		State_videoPipOpenCall(state)
		ui.requestFrame(ctx)
	}
}
