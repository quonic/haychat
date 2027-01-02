package client

// Video layout and its view models (#89 design 9.1-9.2, V5, V7, V11, #208). The video UI is
// three layers with narrow interfaces:
//
//   1. the frame store (video_frames.odin): decoded pictures by VideoStreamKey;
//   2. surfaces (video_surface.odin): a VideoTextureCache per SDL renderer and
//      viewVideoSurface, which draws one stream into a rectangle and records the size;
//   3. the layout (this file): VideoLayoutState says where each stream is placed. The call
//      area (view_video.odin) reads it and draws each placement through viewVideoSurface.
//
// The picture-in-picture (#225, video_pip.odin) is one more placement (PiP), and pop-out windows (a
// follow-up) will be another (PopOut), drawn by another surface: the engine, the wire and the
// server do not change. Everything here is pure (State in, plain values out), so tests check it
// without a window.

import "../common"
import "core:fmt"
import "ui"

// Tiles keep this shape (design 9.1).
VIDEO_TILE_ASPECT :: f32(16.0 / 9.0)
// A chat and voice room gives the call area this share of the main pane above the transcript.
VIDEO_CALL_AREA_SHARE :: f32(0.55)
// The largest drawn width that still asks for Low; anything wider asks for Full (design 9.2).
VIDEO_FULL_QUALITY_MIN_WIDTH_PX :: 320
// A stream no surface drew for this long while in voice is paused (V11, design 9.2).
VIDEO_UNDRAWN_PAUSE_MS :: 2000
// The focused layout's strip of small tiles under the stage: its share of the call area's
// height, at most VIDEO_STRIP_MAX_HEIGHT points.
VIDEO_STRIP_SHARE :: f32(0.22)
VIDEO_STRIP_MAX_HEIGHT :: 120

// Where a stream is shown. The call area draws Grid, Stage and Strip; PiP is the picture over
// other rooms and screens (videoLayoutPlacePip). PopOut is reserved for its follow-up (9.2):
// nothing makes it yet.
VideoPlacementKind :: enum u8 {
	Grid,
	Stage,
	Strip,
	PopOut,
	PiP,
}

VideoLayoutMode :: enum u8 {
	Grid,
	Focus,
}

// One stream placed somewhere this frame. rect is in the drawing surface's pixels; window is
// the window slot a PopOut placement will name (0: the main window).
VideoPlacement :: struct {
	key:    VideoStreamKey,
	kind:   VideoPlacementKind,
	rect:   ui.Rect,
	window: int,
}

// What the user chose: the grid, or one stream large on the stage. placements is rebuilt by
// each layout pass (videoLayoutPlace) and read by the surfaces that draw it.
VideoLayoutState :: struct {
	mode:       VideoLayoutMode,
	focused:    VideoStreamKey,
	placements: [dynamic]VideoPlacement,
}

VideoLayoutState_deinit :: proc(layout: ^VideoLayoutState) {
	delete(layout.placements)
	layout^ = {}
}

// ── Tiles (view model) ────────────────────────────────────────────

// One stream of the call area.
VideoTile :: struct {
	key:          VideoStreamKey,
	// Allocated with the view allocator, or borrowed from State.
	label:        string,
	// Whose it is, as label has it; empty for one's own.
	name:         string,
	isSelf:       bool,
	// A screen nobody watched yet (V5), or a camera with video_receive_cameras off: a button
	// instead of the picture.
	needsWatch:   bool,
	watchLabel:   string,
	// Screens and cameras the user clicked Watch on (Stop watching in the menu).
	watched:      bool,
	muted:        bool,
	deafened:     bool,
	speaking:     bool,
	// Shown instead of a picture: "Waiting for key", "Waiting for video", a local stream
	// starting. Static strings.
	note:         string,
	// What the stream says it sends (frames per second), for redraw pacing; 0 unknown.
	fps:          int,
	// When the server says that the stream began (0 for one's own).
	startedAt:    i64,
	// A screen's sound (#226), .None for one without.
	sound:        SoundHearing,
}

VIDEO_WATCH_SCREEN_LABEL :: "Watch"
VIDEO_SHOW_CAMERA_LABEL :: "Show video"
VIDEO_LOCAL_STARTING_NOTE :: "Starting…"
VIDEO_LOCAL_OPENING_NOTE :: "Choose what to share in your desktop's dialog"

// The tile's caption: the user's name, and for a screen "NAME's screen".
videoTileLabel :: proc(
	name: string,
	kind: common.VideoStreamKind,
	isSelf: bool,
	allocator := context.temp_allocator,
) -> string {
	if isSelf {
		return kind == .Screen ? "Your screen" : "You"
	}
	if kind == .Screen {
		return fmt.aprintf("%s's screen", common.nameInText(name), allocator = allocator)
	}
	return name
}

// A user's name from the directory, or "User N".
@(private = "file")
videoUserName :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> string {
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		if known := ServerDirectCache_peerNickname(&state.serverDirectCaches[index], userID);
		   len(known) > 0 {
			return known
		}
	}
	return userLabel("", userID, allocator)
}

// The call area's tiles for roomID: every stream the server lists, other people's first in
// the server's order, then this client's own (self view) last. Your own streams come from
// state.video.local while they start, before the server lists them.
buildVideoTiles :: proc(
	state: ^State,
	serverID, roomID: int,
	allocator := context.temp_allocator,
) -> []VideoTile {
	session := state.video.session
	if session == nil || session.serverID != serverID || session.roomID != roomID {
		return nil
	}
	selfUserID := session.selfUserID
	tiles := make([dynamic]VideoTile, 0, 8, allocator)
	participants := buildVoiceParticipantRows(state, serverID, roomID, allocator)
	receiveCameras := Config_videoReceiveCameras(state.config)
	for stream in State_videoRoomStreams(state, serverID, roomID) {
		if stream.userId == selfUserID || stream.kind not_in VIDEO_PICTURE_KINDS {
			continue
		}
		key := VideoStreamKey{serverID, roomID, stream.userId, stream.kind}
		tile := VideoTile {
			key = key,
			fps = stream.fps,
			startedAt = stream.startedAt,
		}
		name := ""
		for row in participants {
			if row.userID == stream.userId {
				name = row.label
				tile.muted = row.muted
				tile.deafened = row.deafened
				tile.speaking = row.speaking
			}
		}
		if len(name) == 0 {
			name = videoUserName(state, serverID, stream.userId, allocator)
		}
		tile.name = name
		tile.label = videoTileLabel(name, stream.kind, false, allocator)
		if sub := State_videoSubscription(state, key); sub != nil {
			tile.watched = sub.watched
		}
		switch stream.kind {
		case .Screen:
			tile.needsWatch = !tile.watched
			tile.watchLabel = VIDEO_WATCH_SCREEN_LABEL
			tile.sound = soundTileHearing(state, serverID, roomID, stream.userId)
		case .Camera:
			tile.needsWatch = !receiveCameras && !tile.watched
			tile.watchLabel = VIDEO_SHOW_CAMERA_LABEL
		case .ScreenSound: // not reached: it has no tile
		}
		if !tile.needsWatch {
			tile.note = State_videoStreamNote(state, key)
		}
		append(&tiles, tile)
	}
	// Self view: screen before camera, like other people's tiles sort below.
	for kind in ([2]common.VideoStreamKind{.Screen, .Camera}) {
		local := &state.video.local[kind]
		if local.status == .Off {
			continue
		}
		tile := VideoTile {
			key = VideoStreamKey{serverID, roomID, selfUserID, kind},
			label = videoTileLabel("", kind, true, allocator),
			isSelf = true,
			muted = state.voice.muted,
			deafened = state.voice.deafened,
		}
		for row in participants {
			if row.userID == selfUserID {
				tile.speaking = row.speaking
			}
		}
		switch local.status {
		case .Opening:
			tile.note = VIDEO_LOCAL_OPENING_NOTE
		case .Starting:
			tile.note = VIDEO_LOCAL_STARTING_NOTE
		case .Live, .Off:
		}
		if local.sender != nil {
			tile.fps = int(local.sender.sender.encoderConfig.fps)
		}
		if kind == .Screen && state.video.local[.ScreenSound].status == .Live {
			tile.sound = .Heard // by the others
		}
		append(&tiles, tile)
	}
	return tiles[:]
}

// ── Call area visibility ──────────────────────────────────────────

// Whether the main pane, showing roomID on serverID, gets a call area: this client is in that
// room's voice and the room has a stream or this client shares one (design 9.1). With no
// video the room looks as it does without video.
videoCallAreaVisible :: proc(state: ^State, serverID, roomID: int) -> bool {
	voice := &state.voice
	if voice.status != .Joined || voice.serverID != serverID || voice.roomID != roomID {
		return false
	}
	session := state.video.session
	if session == nil || session.serverID != serverID || session.roomID != roomID {
		return false
	}
	if len(State_videoRoomStreams(state, serverID, roomID)) > 0 {
		return true
	}
	for local in state.video.local {
		if local.status != .Off {
			return true
		}
	}
	return false
}

// The call area's height in a main pane of height paneH: all of it in a voice-only room,
// VIDEO_CALL_AREA_SHARE of it above the transcript in a chat and voice room.
videoCallAreaHeight :: proc(paneH: f32, allowsChat: bool) -> f32 {
	if !allowsChat {
		return max(paneH, 0)
	}
	return max(paneH * VIDEO_CALL_AREA_SHARE, 0)
}

// ── Grid and focus layouts (pure) ─────────────────────────────────

// The grid that makes count tiles of shape aspect largest inside area, gap apart.
VideoGridShape :: struct {
	columns: int,
	rows:    int,
	tileW:   f32,
	tileH:   f32,
}

videoGridShape :: proc(
	count: int,
	area: ui.Rect,
	gap: f32,
	aspect := VIDEO_TILE_ASPECT,
) -> VideoGridShape {
	best := VideoGridShape{}
	if count <= 0 || area.w <= 0 || area.h <= 0 || aspect <= 0 {
		return best
	}
	for columns in 1 ..= count {
		rows := (count + columns - 1) / columns
		availableW := (area.w - gap * f32(columns - 1)) / f32(columns)
		availableH := (area.h - gap * f32(rows - 1)) / f32(rows)
		if availableW <= 0 || availableH <= 0 {
			continue
		}
		tileW := min(availableW, availableH * aspect)
		if tileW > best.tileW {
			best = {columns = columns, rows = rows, tileW = tileW, tileH = tileW / aspect}
		}
	}
	return best
}

// Lays count tiles out as a grid centred in area (a short last row centred too) into rects,
// which must hold count. Returns the shape.
videoGridLayout :: proc(
	count: int,
	area: ui.Rect,
	gap: f32,
	rects: []ui.Rect,
	aspect := VIDEO_TILE_ASPECT,
) -> VideoGridShape {
	shape := videoGridShape(count, area, gap, aspect)
	if shape.columns == 0 {
		return shape
	}
	gridH := shape.tileH * f32(shape.rows) + gap * f32(shape.rows - 1)
	top := area.y + (area.h - gridH) / 2
	for index in 0 ..< min(count, len(rects)) {
		row := index / shape.columns
		column := index % shape.columns
		inRow := min(shape.columns, count - row * shape.columns)
		rowW := shape.tileW * f32(inRow) + gap * f32(inRow - 1)
		left := area.x + (area.w - rowW) / 2
		rects[index] = ui.Rect {
			left + f32(column) * (shape.tileW + gap),
			top + f32(row) * (shape.tileH + gap),
			shape.tileW,
			shape.tileH,
		}
	}
	return shape
}

// The focused layout: the stage on top, the others small tiles in a strip under it.
// stripMax is the strip's largest height in pixels. With no others the stage takes the area.
VideoFocusShape :: struct {
	stage: ui.Rect,
	strip: ui.Rect,
	tileW: f32,
	tileH: f32,
}

videoFocusLayout :: proc(
	others: int,
	area: ui.Rect,
	gap: f32,
	stripMax: f32,
	rects: []ui.Rect,
	aspect := VIDEO_TILE_ASPECT,
) -> VideoFocusShape {
	shape := VideoFocusShape {
		stage = area,
	}
	if others <= 0 || area.w <= 0 || area.h <= 0 {
		return shape
	}
	stripH := min(area.h * VIDEO_STRIP_SHARE, stripMax)
	shape.stage = ui.Rect{area.x, area.y, area.w, max(area.h - stripH - gap, 0)}
	shape.strip = ui.Rect{area.x, area.y + area.h - stripH, area.w, stripH}
	tileW := min(stripH * aspect, (area.w - gap * f32(others - 1)) / f32(others))
	tileW = max(tileW, 0)
	shape.tileW = tileW
	shape.tileH = min(stripH, tileW / aspect)
	rowW := tileW * f32(others) + gap * f32(others - 1)
	left := area.x + (area.w - rowW) / 2
	top := shape.strip.y + (stripH - shape.tileH) / 2
	for index in 0 ..< min(others, len(rects)) {
		rects[index] = ui.Rect{left + f32(index) * (tileW + gap), top, tileW, shape.tileH}
	}
	return shape
}

// The focused stream, if the layout is in Focus and it is still one of tiles; else the grid.
videoLayoutFocusIndex :: proc(layout: ^VideoLayoutState, tiles: []VideoTile) -> int {
	if layout.mode != .Focus {
		return -1
	}
	for tile, index in tiles {
		if tile.key == layout.focused {
			return index
		}
	}
	return -1
}

// Rebuilds layout.placements for tiles in area: Grid placements, or one Stage and the rest
// Strip while a tile is focused. A focused stream that left falls back to the grid.
videoLayoutPlace :: proc(
	layout: ^VideoLayoutState,
	tiles: []VideoTile,
	area: ui.Rect,
	gap, stripMax: f32,
) {
	clear(&layout.placements)
	if len(tiles) == 0 {
		return
	}
	rects := make([]ui.Rect, len(tiles), context.temp_allocator)
	focus := videoLayoutFocusIndex(layout, tiles)
	if focus < 0 {
		if layout.mode == .Focus {
			layout.mode = .Grid
			layout.focused = {}
		}
		_ = videoGridLayout(len(tiles), area, gap, rects)
		for tile, index in tiles {
			append(
				&layout.placements,
				VideoPlacement{key = tile.key, kind = .Grid, rect = rects[index]},
			)
		}
		return
	}
	shape := videoFocusLayout(len(tiles) - 1, area, gap, stripMax, rects)
	append(
		&layout.placements,
		VideoPlacement{key = tiles[focus].key, kind = .Stage, rect = shape.stage},
	)
	stripIndex := 0
	for tile, index in tiles {
		if index == focus {
			continue
		}
		append(
			&layout.placements,
			VideoPlacement{key = tile.key, kind = .Strip, rect = rects[stripIndex]},
		)
		stripIndex += 1
	}
}

// The only placement while the call area is not on screen: key in the picture-in-picture at rect.
// What is focused stays, for the way back.
videoLayoutPlacePip :: proc(layout: ^VideoLayoutState, key: VideoStreamKey, rect: ui.Rect) {
	clear(&layout.placements)
	append(&layout.placements, VideoPlacement{key = key, kind = .PiP, rect = rect})
}

// ── Wanted quality from drawn sizes (design 9.2) ──────────────────

// What the placement layer asks for one subscription. visibleWidth is the largest width in
// pixels any surface drew the stream at in its latest frame (0: not on screen now);
// sinceDrawnMS how long ago a surface last drew it (or since it appeared, if never). change is
// false when nothing should be sent: a stream that just left the screen keeps its quality for
// VIDEO_UNDRAWN_PAUSE_MS, so scrolling or a quick look elsewhere does not restart it.
videoWantedQuality :: proc(
	kind: common.VideoStreamKind,
	watched, receiveCameras: bool,
	visibleWidth: f32,
	sinceDrawnMS: i64,
) -> (
	quality: common.VideoQuality,
	change: bool,
) {
	if kind not_in VIDEO_PICTURE_KINDS {
		return .Off, false // nothing that is drawn says anything about sound
	}
	optIn := kind == .Screen || !receiveCameras
	if optIn && !watched {
		return .Off, true
	}
	if visibleWidth > 0 {
		return visibleWidth > VIDEO_FULL_QUALITY_MIN_WIDTH_PX ? .Full : .Low, true
	}
	if sinceDrawnMS >= VIDEO_UNDRAWN_PAUSE_MS {
		return .Paused, true
	}
	return .Off, false
}

// ── Voice bar buttons (view model) ────────────────────────────────

// The voice bar's Camera, Screen or Sound (soundBarButton) toggle.
VoiceBarVideoButton :: struct {
	label:   string, // Static
	// The local stream is on (or opening, or starting): the toggle is drawn selected.
	active:  bool,
	// Opening or Starting: the label ends with "…".
	busy:    bool,
	// A click does something: stop when active, start when the gates allow.
	enabled: bool,
	// Shown while the pointer rests on it: why it cannot start ("" when it can, or while active),
	// and what Sound does. Static or temp.
	reason:  string,
}

VIDEO_CAMERA_BUTTON_LABEL :: "Camera"
VIDEO_CAMERA_ON_LABEL :: "Camera on"
VIDEO_CAMERA_STARTING_LABEL :: "Camera…"
VIDEO_SCREEN_BUTTON_LABEL :: "Screen"
VIDEO_SCREEN_ON_LABEL :: "Sharing"
VIDEO_SCREEN_STARTING_LABEL :: "Screen…"

// One toggle from the local stream's status and State_videoCanStart's answer.
voiceBarVideoButton :: proc(
	kind: common.VideoStreamKind,
	status: VideoLocalStatus,
	canStart: bool,
	reason: string,
) -> VoiceBarVideoButton {
	button := VoiceBarVideoButton{}
	switch status {
	case .Off:
		button.label = kind == .Screen ? VIDEO_SCREEN_BUTTON_LABEL : VIDEO_CAMERA_BUTTON_LABEL
		button.enabled = canStart
		if !canStart {
			button.reason = reason
		}
	case .Opening, .Starting:
		button.label = kind == .Screen ? VIDEO_SCREEN_STARTING_LABEL : VIDEO_CAMERA_STARTING_LABEL
		button.active = true
		button.busy = true
		button.enabled = true
	case .Live:
		button.label = kind == .Screen ? VIDEO_SCREEN_ON_LABEL : VIDEO_CAMERA_ON_LABEL
		button.active = true
		button.enabled = true
	}
	return button
}

// Both toggles for the joined voice session (shown only while joined). Sound's entry stays empty:
// it has a row of its own.
buildVoiceBarVideoButtons :: proc(state: ^State) -> [common.VideoStreamKind]VoiceBarVideoButton {
	buttons: [common.VideoStreamKind]VoiceBarVideoButton
	for kind in VIDEO_PICTURE_KINDS {
		ok, reason := State_videoCanStart(state, kind)
		buttons[kind] = voiceBarVideoButton(kind, state.video.local[kind].status, ok, reason)
	}
	return buttons
}
