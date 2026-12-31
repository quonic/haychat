package client

// The call's picture-in-picture (#225): while you are in a call and the main pane shows something
// else, one stream of the call goes on in a small picture over it (view_video_pip.odin). This file
// says which stream, where, and what is done about it; State_videoSetViewing (video_state.odin)
// keeps that one subscribed while the others pause (V11).
//
// It shows, of what this client receives: the focused stream, else the newest screen, else the
// camera of whoever speaks. A screen nobody clicked Watch on is not among them (V5: nothing of it
// is sent before that), nor is a camera that waits for Show video, nor anything of one's own.
//
// It is gone while the call's own room is shown, once the call or the last such stream ended, and
// where it does not fit. Its close button hides it until the call's room was shown again or a call
// was joined (not by a reconnect); video_picture_in_picture turns it off for good.

import "ui"

VIDEO_PIP_WIDTH :: 240
// At most this share of the area it lies in, in both directions, and gone below the smallest width.
VIDEO_PIP_AREA_SHARE :: f32(0.45)
VIDEO_PIP_MIN_WIDTH :: 88
VIDEO_PIP_MARGIN :: 12
// A camera stays for at least this long before another speaker's takes its place.
VIDEO_PIP_HOLD_MS :: 4000

// The top right is where a transcript has the least: its text starts at the left, and what is new
// is at the bottom, next to the composer.
VideoPipCorner :: enum u8 {
	TopRight,
	TopLeft,
	BottomRight,
	BottomLeft,
}

VideoPipState :: struct {
	shown:     bool,
	// The stream it shows, or showed last, and since when (the UI's clock).
	key:       VideoStreamKey,
	sinceMS:   u64,
	// When another speaker's camera may take its place; 0 while none waits.
	dueMS:     u64,
	// Hidden by its close button.
	closed:    bool,
	corner:    VideoPipCorner,
	// Where it may lie, as the view that has the main pane says in every frame.
	area:      ui.Rect,
	// The left button went down on it: where, and where in it. dragging once it has moved.
	pressedAt: ui.Vec2,
	grab:      ui.Vec2,
	dragging:  bool,
}

// Which of tiles is shown, an index or -1. current is what is shown now, since sinceMS. dueMS says
// when to ask again, 0 for not until something changes. Pure.
videoPipChoose :: proc(
	tiles: []VideoTile,
	layout: ^VideoLayoutState,
	current: VideoStreamKey,
	sinceMS, nowMS: u64,
) -> (
	chosen: int,
	dueMS: u64,
) {
	focused := videoLayoutFocusIndex(layout, tiles)
	screen, shown, speaker, camera := -1, -1, -1, -1
	for &tile, index in tiles {
		if tile.isSelf || tile.needsWatch {
			continue
		}
		if index == focused {
			return index, 0
		}
		if tile.key.kind == .Screen {
			if screen < 0 || tile.startedAt >= tiles[screen].startedAt {
				screen = index
			}
			continue
		}
		if tile.key == current {
			shown = index
		}
		if tile.speaking && speaker < 0 {
			speaker = index
		}
		if camera < 0 {
			camera = index
		}
	}
	switch {
	case screen >= 0:
		return screen, 0
	case shown < 0:
		return speaker >= 0 ? speaker : camera, 0
	case speaker < 0 || tiles[shown].speaking:
		return shown, 0
	case nowMS < sinceMS + VIDEO_PIP_HOLD_MS:
		return shown, sinceMS + VIDEO_PIP_HOLD_MS
	}
	return speaker, 0
}

// The room the main pane shows (V11): the selected one, or roomID 0 for a direct conversation, and
// server -1 as well for a settings screen or a form.
State_videoShownRoom :: proc(state: ^State) -> (serverID, roomID: int) {
	switch {
	case state.settingsOpen,
	     State_serverSettingsVisible(state),
	     State_roomEditorVisible(state),
	     State_signUpVisible(state):
		return -1, 0
	case state.selected_dm_peer_id != 0:
		return state.selected_server_id, 0
	}
	return state.selected_server_id, state.selected_channel_id
}

// Whether the main pane shows the room of the call.
@(private = "file")
State_videoShowsCall :: proc(state: ^State) -> bool {
	serverID, roomID := State_videoShownRoom(state)
	voice := &state.voice
	return voice.status == .Joined && voice.serverID == serverID && voice.roomID == roomID
}

// viewApp calls it at the start of every frame: decides what the picture-in-picture shows, and
// returns that stream, or {}. windowSeen is false while the window is minimized or covered.
State_videoPipUpdate :: proc(state: ^State, windowSeen: bool, nowMS: u64) -> VideoStreamKey {
	pip := &state.videoUI.pip
	pip.shown = false
	pip.dueMS = 0
	if State_videoShowsCall(state) {
		pip.closed = false
		return {}
	}
	if state.voice.status != .Joined || pip.closed || !windowSeen {
		return {}
	}
	if !Config_videoPip(state.config) {
		return {}
	}
	tiles := buildVideoTiles(state, state.voice.serverID, state.voice.roomID)
	chosen, dueMS := videoPipChoose(tiles, &state.videoUI.layout, pip.key, pip.sinceMS, nowMS)
	if chosen < 0 {
		return {}
	}
	if pip.key != tiles[chosen].key {
		pip.key = tiles[chosen].key
		pip.sinceMS = nowMS
	}
	pip.shown = true
	pip.dueMS = dueMS
	return pip.key
}

// What the picture-in-picture draws. ok is false when there is none, also when what was clicked in
// this frame shows the call's room, or ended the call or the stream.
State_videoPipTile :: proc(state: ^State) -> (tile: VideoTile, ok: bool) {
	pip := &state.videoUI.pip
	if !pip.shown || State_videoShowsCall(state) {
		return {}, false
	}
	for candidate in buildVideoTiles(state, pip.key.serverID, pip.key.roomID) {
		if candidate.key == pip.key && !candidate.needsWatch {
			return candidate, true
		}
	}
	return {}, false
}

State_videoPipSetArea :: proc(state: ^State, area: ui.Rect) {
	state.videoUI.pip.area = area
}

// Its close button.
State_videoPipClose :: proc(state: ^State) {
	state.videoUI.pip.closed = true
}

// A click on it: the call's room, in place of whatever the window shows.
State_videoPipOpenCall :: proc(state: ^State) {
	key := state.videoUI.pip.key
	State_closeSettings(state)
	if state.selected_server_id != key.serverID {
		State_switchToServer(state, key.serverID)
	}
	State_switchToChannel(state, key.serverID, key.roomID)
}

// ── Where it lies (pure) ──────────────────────────────────────────

// Its size in area, in pixels, with a bar of height barH over the picture. ok is false where it
// would be too small to be of use.
videoPipSize :: proc(area: ui.Rect, scale, barH: f32) -> (size: ui.Vec2, ok: bool) {
	width := min(
		VIDEO_PIP_WIDTH * scale,
		area.w * VIDEO_PIP_AREA_SHARE,
		(area.h * VIDEO_PIP_AREA_SHARE - barH) * VIDEO_TILE_ASPECT,
	)
	if width < VIDEO_PIP_MIN_WIDTH * scale {
		return {}, false
	}
	return {f32(int(width)), f32(int(width / VIDEO_TILE_ASPECT)) + barH}, true
}

videoPipCornerRect :: proc(
	area: ui.Rect,
	size: ui.Vec2,
	margin: f32,
	corner: VideoPipCorner,
) -> ui.Rect {
	left, top := area.x + margin, area.y + margin
	right, bottom := area.x + area.w - margin - size.x, area.y + area.h - margin - size.y
	switch corner {
	case .TopRight:
		return {right, top, size.x, size.y}
	case .TopLeft:
		return {left, top, size.x, size.y}
	case .BottomRight:
		return {right, bottom, size.x, size.y}
	case .BottomLeft:
	}
	return {left, bottom, size.x, size.y}
}

// While it is dragged: with its corner at p, but never out of area.
videoPipDragRect :: proc(area: ui.Rect, size: ui.Vec2, p: ui.Vec2) -> ui.Rect {
	return {
		clamp(p.x, area.x, max(area.x, area.x + area.w - size.x)),
		clamp(p.y, area.y, max(area.y, area.y + area.h - size.y)),
		size.x,
		size.y,
	}
}

// The corner that it goes to when it is let go at rect.
videoPipNearestCorner :: proc(area: ui.Rect, rect: ui.Rect) -> VideoPipCorner {
	at, middle := ui.rectCentre(rect), ui.rectCentre(area)
	if at.x < middle.x {
		return at.y < middle.y ? .TopLeft : .BottomLeft
	}
	return at.y < middle.y ? .TopRight : .BottomRight
}
