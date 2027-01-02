package client

// Draws the call's picture-in-picture (#225, video_pip.odin) on the UI's panel, over the screen and
// under menus and dialogs (ui/overlay.odin).
//
// Widget IDs for GUI automation: video-pip (the picture; a click goes to the call),
// video-pip-close, and video-pip-stream, which says what it shows as video-tile does (server, room
// and user ID, then 0 for a camera and 1 for a screen). The sign of a screen's sound is the tile's,
// video-sound.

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
	// A picture's larger view covers the window, so nobody sees it there. A stream that is chosen
	// but not drawn, then or where it does not fit, still comes until State_videoUpdateWanted
	// pauses it like every stream that left the screen, after VIDEO_UNDRAWN_PAUSE_MS.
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
	ui.fillRect(ctx, rect, ctx.theme.border)
	picture := ui.shrink(rect, max(1, ui.dp(ctx, 1)))
	bar := ui.cutTop(&picture, barH)
	fit := key.kind == .Screen ? VideoSurfaceFit.Fit : .Fill
	cache := State_videoMainCache(state)
	_ = viewVideoSurface(ctx, cache, picture, key, fit, tile.note, tile.fps)

	ui.fillRect(ctx, bar, ctx.theme.elevated)
	closeRect := ui.cutRight(&bar, bar.h)
	closeClicked := ui.button(ctx, ui.idOf("video-pip-close"), closeRect, "×", {align = .Center, font = .Bold})

	signClicked := viewSoundSign(state, ctx, &bar, &tile)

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

	textRect := ui.shrinkXY(bar, ui.dp(ctx, 6), 0)
	text := videoPipLabel(ctx, tile, textRect.w)
	switch {
	case pip.dragging:
		ctx.wantCursor = .MOVE
	case ui.mouseOver(ctx, closeRect):
		text = "Hide"
	case it.hovered:
		ctx.wantCursor = .POINTER
		text = fmt.tprintf("Go to %s", voiceRoomPlaceText(state, key.serverID, key.roomID))
	}
	ui.label(ctx, textRect, text, ctx.theme.fg)
	// Over the picture, as in the call area, which keeps its size when somebody speaks.
	if tile.speaking {
		for step in 0 ..< int(max(1, ui.dp(ctx, VIDEO_SPEAKING_RING))) {
			ui.strokeRect(ctx, ui.shrink(rect, f32(step)), ctx.theme.success)
		}
	}

	switch {
	case dropped:
		pip.corner = videoPipNearestCorner(pip.area, rect)
		pip.dragging = false
		ui.requestFrame(ctx)
	case closeClicked:
		State_videoPipClose(state)
		ui.requestFrame(ctx)
	case it.clicked && !pip.dragging && !signClicked:
		State_videoPipOpenCall(state)
		ui.requestFrame(ctx)
	}
}

// The tile's caption in width pixels. A long name is shortened, not what says that it is a screen.
@(private = "file")
videoPipLabel :: proc(ctx: ^ui.Context, tile: VideoTile, width: f32) -> string {
	if ui.textSize(ui.textGet(ctx, 0, .Regular, tile.label)).x <= width {
		return tile.label
	}
	kind := tile.key.kind
	ending := ui.textSize(ui.textGet(ctx, 0, .Regular, videoTileLabel("", kind, false))).x
	return videoTileLabel(ui.textFitted(ctx, .Regular, tile.name, width - ending), kind, false)
}
