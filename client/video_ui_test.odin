#+feature dynamic-literals
package client

// The video UI (#208): the grid and focus layouts, the call area's visibility and tiles, the
// wanted quality from drawn sizes, redraw pacing, the voice bar's toggles, the tile menu, the
// Admin → Video form and the UI script's video commands. No window: surfaces are stood in for
// by VideoTextureCache_recordDrawn on caches without a renderer.

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

TEST_VIDEO_UI_SELF_USER_ID :: 3

// A state signed in on serverID with a video session bound (no threads) to roomID, joined to
// its voice. testVideoUIStateEnd resets voice before State_deinit.
testVideoUIState :: proc(serverID, roomID: int) -> State {
	server := Server {
		id   = serverID,
		name = fmt.tprintf("Video UI %d", serverID),
		host = "localhost",
		port = 1,
	}
	state := testUpdateStateForServer(server)
	testApplyConnected(&state, serverID, TEST_VIDEO_UI_SELF_USER_ID)
	index := State_selectedTransportIndexForServerID(state, serverID)
	transport := &state.serverTransports[index]
	transport.connection.status = .Established
	transport.transport.phase = .Established
	transport.sessionGeneration = 1
	session := new(VideoSession)
	session.transport = transport
	session.serverID = serverID
	session.roomID = roomID
	session.selfUserID = TEST_VIDEO_UI_SELF_USER_ID
	session.allocator = context.allocator
	transport.video = {session = session, roomID = roomID, sessionGeneration = 1}
	state.video.session = session
	state.voice.status = .Joined
	state.voice.serverID = serverID
	state.voice.roomID = roomID
	return state
}

testVideoUIStateEnd :: proc(state: ^State) {
	state.voice.status = .Idle
	state.voice.serverID = 0
	state.voice.roomID = 0
	State_deinit(state)
}

testVideoUIStreams :: proc(
	state: ^State,
	serverID, roomID: int,
	streams: ..common.VideoStreamInfo,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .VideoStreamsReceived,
		serverID = serverID,
		roomID   = roomID,
	}
	for stream in streams {
		append(&event.videoStreams, stream)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

testVideoUIUseStub :: proc() {
	sync.mutex_lock(&videoControlTestLock)
	videoControlTestCount = 0
	sync.mutex_unlock(&videoControlTestLock)
	videoControlSendBridge = videoControlSendBridgeTestStub
}

testVideoUIRestore :: proc() {
	videoControlSendBridge = ClientServerTransport_sendVideoControl
}

// The Subscribe requests sent so far, as qualities in order.
testVideoUISubscribes :: proc(
	userID: int,
	kind: common.VideoStreamKind,
	allocator := context.temp_allocator,
) -> []common.VideoQuality {
	sync.mutex_lock(&videoControlTestLock)
	defer sync.mutex_unlock(&videoControlTestLock)
	found := make([dynamic]common.VideoQuality, 0, 8, allocator)
	count := min(videoControlTestCount, VIDEO_CONTROL_TEST_CAPACITY)
	for request in videoControlTestRequests[:count] {
		if request.kind == .Subscribe && request.userID == userID && request.streamKind == kind {
			append(&found, request.quality)
		}
	}
	return found[:]
}

@(private = "file")
testRectInside :: proc(inner, outer: ui.Rect) -> bool {
	slack := f32(0.01)
	return(
		inner.x >= outer.x - slack &&
		inner.y >= outer.y - slack &&
		inner.x + inner.w <= outer.x + outer.w + slack &&
		inner.y + inner.h <= outer.y + outer.h + slack \
	)
}

@(private = "file")
testRectsOverlap :: proc(a, b: ui.Rect) -> bool {
	return a.x < b.x + b.w - 0.01 && b.x < a.x + a.w - 0.01 && a.y < b.y + b.h - 0.01 &&
		b.y < a.y + a.h - 0.01
}

// ── Layouts ───────────────────────────────────────────────────────

// Every count from 1 to 12 in a 16:9 and a tall area: 16:9 tiles inside the area that never
// overlap, as large as the best column count allows.
@(test)
testVideoGridLayoutKeepsTilesInsideAndNearSixteenNine :: proc(t: ^testing.T) {
	areas := [2]ui.Rect{{10, 20, 1600, 900}, {0, 0, 500, 1200}}
	gap := f32(8)
	for area in areas {
		for count in 1 ..= 12 {
			rects := make([]ui.Rect, count, context.temp_allocator)
			shape := videoGridLayout(count, area, gap, rects)
			assert(shape.columns * shape.rows >= count, "expected room for every tile")
			assert(
				shape.columns * (shape.rows - 1) < count,
				fmt.tprintf("expected no empty row for %d tiles", count),
			)
			aspect := shape.tileW / shape.tileH
			assert(
				abs(aspect - VIDEO_TILE_ASPECT) < 0.001,
				fmt.tprintf("expected 16:9 tiles, got %f", aspect),
			)
			for rect, index in rects {
				assert(
					testRectInside(rect, area),
					fmt.tprintf("expected tile %d of %d inside the area: %v", index, count, rect),
				)
				for other in rects[index + 1:] {
					assert(!testRectsOverlap(rect, other), "expected tiles not to overlap")
				}
			}
			// No other column count gives larger tiles.
			for columns in 1 ..= count {
				rows := (count + columns - 1) / columns
				w := min(
					(area.w - gap * f32(columns - 1)) / f32(columns),
					(area.h - gap * f32(rows - 1)) / f32(rows) * VIDEO_TILE_ASPECT,
				)
				assert(w <= shape.tileW + 0.01, "expected the largest tiles")
			}
		}
	}
	// One tile fills a 16:9 area; two side by side; four as 2 × 2.
	rects: [4]ui.Rect
	one := videoGridLayout(1, ui.Rect{0, 0, 1600, 900}, 8, rects[:])
	assert(one.columns == 1 && one.tileW == 1600 && one.tileH == 900, "expected one full tile")
	two := videoGridLayout(2, ui.Rect{0, 0, 1600, 900}, 8, rects[:])
	assert(two.columns == 2 && two.rows == 1 && two.tileW == 796, "expected two side by side")
	four := videoGridLayout(4, ui.Rect{0, 0, 1600, 900}, 8, rects[:])
	assert(four.columns == 2 && four.rows == 2, "expected 2 × 2")
	// Three tiles: the short last row is centred.
	three := videoGridLayout(3, ui.Rect{0, 0, 1600, 900}, 8, rects[:])
	assert(three.columns == 2 && three.rows == 2, "expected 2 × 2 for three")
	middle := rects[2].x + rects[2].w / 2
	assert(abs(middle - 800) < 0.01, fmt.tprintf("expected the third centred, at %f", middle))
	// Nothing to lay out.
	none := videoGridLayout(0, ui.Rect{0, 0, 100, 100}, 8, rects[:])
	assert(none.columns == 0, "expected no grid for no tiles")
	empty := videoGridLayout(2, ui.Rect{0, 0, 0, 100}, 8, rects[:])
	assert(empty.columns == 0, "expected no grid in an empty area")
}

// Focus: the stage on top, the others in a strip under it no taller than its cap.
@(test)
testVideoFocusLayoutStageAndStrip :: proc(t: ^testing.T) {
	area := ui.Rect{0, 0, 1280, 720}
	rects: [8]ui.Rect
	alone := videoFocusLayout(0, area, 8, 120, rects[:])
	assert(alone.stage == area, "expected the stage to take the area alone")
	shape := videoFocusLayout(3, area, 8, 120, rects[:])
	assert(shape.strip.h == 120, fmt.tprintf("expected the strip capped, got %f", shape.strip.h))
	assert(shape.stage.h == 720 - 120 - 8, "expected the stage above the strip")
	assert(shape.tileH <= shape.strip.h, "expected strip tiles inside the strip")
	assert(abs(shape.tileW / shape.tileH - VIDEO_TILE_ASPECT) < 0.01, "expected 16:9 strip tiles")
	for rect, index in rects[:3] {
		assert(testRectInside(rect, shape.strip), "expected the tile inside the strip")
		if index > 0 {
			assert(rect.x > rects[index - 1].x, "expected the strip left to right")
		}
	}
	// Many small tiles shrink to fit the width.
	many := videoFocusLayout(8, ui.Rect{0, 0, 600, 720}, 8, 120, rects[:])
	assert(rects[7].x + rects[7].w <= 600.01, "expected eight tiles inside a narrow strip")
	assert(many.tileW * 8 + 8 * 7 <= 600.01, "expected the tiles shrunk to the width")
	// A short area: the strip takes its share, not its cap.
	short := videoFocusLayout(1, ui.Rect{0, 0, 800, 200}, 8, 120, rects[:])
	assert(abs(short.strip.h - 200 * VIDEO_STRIP_SHARE) < 0.01, "expected the strip's share")
}

// The placements: Grid for every tile, or one Stage and the rest Strip; a focused stream that
// left falls back to the grid.
@(test)
testVideoLayoutPlacements :: proc(t: ^testing.T) {
	layout: VideoLayoutState
	defer VideoLayoutState_deinit(&layout)
	tiles := []VideoTile {
		{key = {1, 2, 7, .Camera}},
		{key = {1, 2, 8, .Screen}},
		{key = {1, 2, 3, .Camera}, isSelf = true},
	}
	area := ui.Rect{0, 0, 1280, 720}
	videoLayoutPlace(&layout, tiles, area, 8, 120)
	assert(len(layout.placements) == 3, "expected a placement per tile")
	for placement in layout.placements {
		assert(placement.kind == .Grid, "expected the grid")
	}
	layout.mode = .Focus
	layout.focused = tiles[1].key
	videoLayoutPlace(&layout, tiles, area, 8, 120)
	assert(layout.placements[0].kind == .Stage, "expected the stage first")
	assert(layout.placements[0].key == tiles[1].key, "expected the focused stream on the stage")
	assert(
		layout.placements[1].kind == .Strip && layout.placements[2].kind == .Strip,
		"expected the others in the strip",
	)
	layout.focused = {1, 2, 99, .Camera}
	videoLayoutPlace(&layout, tiles, area, 8, 120)
	assert(layout.mode == .Grid, "expected the grid once the focused stream left")
	assert(layout.placements[0].kind == .Grid, "expected grid placements")
	videoLayoutPlace(&layout, nil, area, 8, 120)
	assert(len(layout.placements) == 0, "expected nothing placed for no tiles")
}

// ── Wanted quality ────────────────────────────────────────────────

@(test)
testVideoWantedQualityFromDrawnSizes :: proc(t: ^testing.T) {
	quality, change := videoWantedQuality(.Camera, false, true, 640, 0)
	assert(change && quality == .Full, "expected Full for a wide tile")
	quality, change = videoWantedQuality(.Camera, false, true, VIDEO_FULL_QUALITY_MIN_WIDTH_PX, 0)
	assert(change && quality == .Low, "expected Low at the threshold")
	quality, change = videoWantedQuality(.Camera, false, true, 321, 0)
	assert(change && quality == .Full, "expected Full just above it")
	quality, change = videoWantedQuality(.Camera, false, true, 0, VIDEO_UNDRAWN_PAUSE_MS - 1)
	assert(!change, "expected no change before the pause")
	quality, change = videoWantedQuality(.Camera, false, true, 0, VIDEO_UNDRAWN_PAUSE_MS)
	assert(change && quality == .Paused, "expected Paused after two seconds")
	// Screens are opt-in (V5): Off until watched, then by size.
	quality, change = videoWantedQuality(.Screen, false, true, 900, 0)
	assert(change && quality == .Off, "expected an unwatched screen Off")
	quality, change = videoWantedQuality(.Screen, true, true, 900, 0)
	assert(change && quality == .Full, "expected a watched screen Full")
	quality, change = videoWantedQuality(.Screen, true, true, 0, VIDEO_UNDRAWN_PAUSE_MS)
	assert(change && quality == .Paused, "expected a watched screen off screen Paused")
	// With video_receive_cameras off a camera is opt-in too.
	quality, change = videoWantedQuality(.Camera, false, false, 900, 0)
	assert(change && quality == .Off, "expected a camera not shown automatically Off")
	quality, change = videoWantedQuality(.Camera, true, false, 200, 0)
	assert(change && quality == .Low, "expected a shown camera by size")
}

// The placement layer over State: what a surface drew becomes Subscribe requests (after the
// debounce), a stream that left the screen pauses after two seconds, a screen the user stopped
// watching goes Off at once.
@(test)
testVideoUpdateWantedFollowsTheSurfaces :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	state := testVideoUIState(420, 2)
	defer testVideoUIStateEnd(&state)
	state.video.nowOverrideMS = 1000
	cache: VideoTextureCache
	defer VideoTextureCache_destroy(&cache)
	State_videoAddCache(&state, &cache)

	camera := common.VideoStreamInfo{userId = 7, kind = .Camera, codec = .VP9, fps = 15}
	screen := common.VideoStreamInfo{userId = 8, kind = .Screen, codec = .VP9, fps = 15}
	testVideoUIStreams(&state, 420, 2, camera, screen)
	cameraKey := VideoStreamKey{420, 2, 7, .Camera}
	screenKey := VideoStreamKey{420, 2, 8, .Screen}

	// Frame 1: the camera drawn 640 wide, the screen's Watch tile drawn too.
	VideoTextureCache_beginFrame(&cache, 1, 10_000)
	VideoTextureCache_recordDrawn(&cache, cameraKey, 640, 360, 15)
	assert(State_videoUpdateWanted(&state, 10_000) == -1, "expected no pause pending")
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	sent := testVideoUISubscribes(7, .Camera)
	assert(len(sent) == 1 && sent[0] == .Full, fmt.tprintf("expected Full, got %v", sent))
	assert(len(testVideoUISubscribes(8, .Screen)) == 0, "expected the screen left Off")
	visible, fps := VideoTextureCache_visible(&cache)
	assert(visible && fps == 15, "expected the frame to count as visible at 15 fps")

	// Frame 2: a small tile asks for Low.
	VideoTextureCache_beginFrame(&cache, 2, 10_100)
	VideoTextureCache_recordDrawn(&cache, cameraKey, 200, 112)
	_ = State_videoUpdateWanted(&state, 10_100)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	sent = testVideoUISubscribes(7, .Camera)
	assert(len(sent) == 2 && sent[1] == .Low, fmt.tprintf("expected Low, got %v", sent))

	// Frame 3 draws nothing (another pane): the quality stays for two seconds, then Paused.
	VideoTextureCache_beginFrame(&cache, 3, 10_200)
	wait := State_videoUpdateWanted(&state, 10_200)
	assert(
		wait == VIDEO_UNDRAWN_PAUSE_MS - 100,
		fmt.tprintf("expected the pause due, got %d", wait),
	)
	assert(state.videoUI.drawnVisible == false, "expected nothing visible")
	_ = State_videoUpdateWanted(&state, 10_100 + VIDEO_UNDRAWN_PAUSE_MS)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	sent = testVideoUISubscribes(7, .Camera)
	assert(len(sent) == 3 && sent[2] == .Paused, fmt.tprintf("expected Paused, got %v", sent))

	// Watch the screen (Full at once, and focused); stop watching: Off at once.
	assert(State_videoWatchTile(&state, screenKey), "expected Watch")
	assert(State_videoIsFocused(&state, screenKey), "expected watching a screen to focus it")
	sent = testVideoUISubscribes(8, .Screen)
	assert(len(sent) == 1 && sent[0] == .Full, "expected the screen at Full")
	VideoTextureCache_beginFrame(&cache, 4, 13_000)
	VideoTextureCache_recordDrawn(&cache, screenKey, 1200, 675)
	_ = State_videoUpdateWanted(&state, 13_000)
	assert(State_videoStopWatchingTile(&state, screenKey), "expected Stop watching")
	assert(!State_videoIsFocused(&state, screenKey), "expected the grid again")
	_ = State_videoUpdateWanted(&state, 13_000)
	sent = testVideoUISubscribes(8, .Screen)
	assert(len(sent) == 2 && sent[1] == .Off, fmt.tprintf("expected Off, got %v", sent))
	// Drawing its Watch tile keeps it Off.
	VideoTextureCache_beginFrame(&cache, 5, 13_100)
	VideoTextureCache_recordDrawn(&cache, screenKey, 1200, 675)
	_ = State_videoUpdateWanted(&state, 13_100)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	assert(len(testVideoUISubscribes(8, .Screen)) == 2, "expected the screen to stay Off")

	// A stream the server no longer lists drops its track.
	testVideoUIStreams(&state, 420, 2, screen)
	_ = State_videoUpdateWanted(&state, 13_200)
	assert(len(state.videoUI.tracks) == 1, "expected the camera's track gone")
	// A texture not drawn for VIDEO_TEXTURE_IDLE_MS is forgotten.
	VideoTextureCache_beginFrame(&cache, 6, 13_100 + VIDEO_TEXTURE_IDLE_MS)
	assert(len(cache.entries) == 0, "expected idle entries freed")
}

// A camera that is never drawn (the user looks at another room the whole time) pauses two
// seconds after it appeared.
@(test)
testVideoNeverDrawnStreamPauses :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	state := testVideoUIState(421, 2)
	defer testVideoUIStateEnd(&state)
	state.video.nowOverrideMS = 1000
	testVideoUIStreams(&state, 421, 2, common.VideoStreamInfo{userId = 7, kind = .Camera})
	assert(State_videoUpdateWanted(&state, 5000) == VIDEO_UNDRAWN_PAUSE_MS, "expected a pause due")
	_ = State_videoUpdateWanted(&state, 5000 + VIDEO_UNDRAWN_PAUSE_MS)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(&state)
	sent := testVideoUISubscribes(7, .Camera)
	assert(len(sent) == 1 && sent[0] == .Paused, fmt.tprintf("expected Paused, got %v", sent))
}

// Redraws: only for visible video, at most at the fastest visible stream's rate and never
// above 60 a second.
@(test)
testVideoRedrawPacing :: proc(t: ^testing.T) {
	assert(videoRedrawIntervalMS(15) == 66, "expected 15 fps every 66 ms")
	assert(videoRedrawIntervalMS(120) == 16, "expected the 60 Hz cap")
	assert(videoRedrawIntervalMS(0) == 33, "expected the default rate for an unknown one")
	redraw, wait := videoRedrawDecision(true, false, 30, 0, 1000)
	assert(!redraw && wait == -1, "expected hidden video never to redraw")
	redraw, wait = videoRedrawDecision(false, true, 30, 0, 1000)
	assert(!redraw && wait == -1, "expected nothing without a new picture")
	redraw, wait = videoRedrawDecision(true, true, 15, 1000, 1030)
	assert(!redraw && wait == 36, fmt.tprintf("expected to wait 36 ms, got %d", wait))
	redraw, wait = videoRedrawDecision(true, true, 15, 1000, 1066)
	assert(redraw && wait == 0, "expected a redraw once the interval passed")
}

// ── Call area and tiles ───────────────────────────────────────────

@(test)
testVideoCallAreaVisibility :: proc(t: ^testing.T) {
	state := testVideoUIState(422, 2)
	defer testVideoUIStateEnd(&state)
	assert(!videoCallAreaVisible(&state, 422, 2), "expected no call area without video")
	testVideoUIStreams(&state, 422, 2, common.VideoStreamInfo{userId = 7, kind = .Camera})
	assert(videoCallAreaVisible(&state, 422, 2), "expected the call area with a stream")
	assert(!videoCallAreaVisible(&state, 422, 3), "expected none in another room")
	assert(!videoCallAreaVisible(&state, 423, 2), "expected none on another server")
	testVideoUIStreams(&state, 422, 2)
	assert(!videoCallAreaVisible(&state, 422, 2), "expected none once the stream ended")
	state.video.local[.Camera].status = .Starting
	assert(videoCallAreaVisible(&state, 422, 2), "expected the call area while sharing")
	state.voice.status = .Joining
	assert(!videoCallAreaVisible(&state, 422, 2), "expected none until voice is joined")
	state.voice.status = .Joined
	state.video.local[.Camera].status = .Off
	assert(videoCallAreaHeight(600, false) == 600, "expected all of a voice-only pane")
	assert(
		abs(videoCallAreaHeight(600, true) - 600 * VIDEO_CALL_AREA_SHARE) < 0.01,
		"expected 55% of a chat and voice pane",
	)
}

// Tiles: other people's streams in the server's order (an unwatched screen with Watch, a
// camera's note), then the self view; with cameras not received automatically a camera tile
// asks to be shown.
@(test)
testVideoTilesFromTheStreams :: proc(t: ^testing.T) {
	state := testVideoUIState(424, 2)
	defer testVideoUIStateEnd(&state)
	testVideoUIStreams(
		&state,
		424,
		2,
		common.VideoStreamInfo{userId = 8, kind = .Screen, fps = 15},
		common.VideoStreamInfo{userId = TEST_VIDEO_UI_SELF_USER_ID, kind = .Camera},
		common.VideoStreamInfo{userId = 7, kind = .Camera, fps = 30},
	)
	state.video.local[.Camera].status = .Starting
	tiles := buildVideoTiles(&state, 424, 2)
	assert(len(tiles) == 3, fmt.tprintf("expected three tiles, got %d", len(tiles)))
	assert(tiles[0].key == VideoStreamKey{424, 2, 8, .Screen}, "expected the screen first")
	assert(tiles[0].needsWatch && tiles[0].watchLabel == VIDEO_WATCH_SCREEN_LABEL, "Watch")
	assert(tiles[0].label == "User 8's screen", fmt.tprintf("got %q", tiles[0].label))
	assert(tiles[1].key.userID == 7 && !tiles[1].needsWatch, "expected the camera shown")
	assert(tiles[1].fps == 30, "expected the camera's rate")
	assert(tiles[2].isSelf && tiles[2].label == "You", "expected the self view last")
	assert(tiles[2].note == VIDEO_LOCAL_STARTING_NOTE, "expected the self view starting")
	assert(len(buildVideoTiles(&state, 424, 3)) == 0, "expected no tiles in another room")

	Config_setVideoReceiveCameras(&state.config, false)
	tiles = buildVideoTiles(&state, 424, 2)
	assert(tiles[1].needsWatch && tiles[1].watchLabel == VIDEO_SHOW_CAMERA_LABEL, "Show video")
	state.video.local[.Camera].status = .Off
}

// The tile menu: Focus or Back to grid, Watch or Stop watching for a screen, and the voice
// entries for someone else; nothing for a gone stream.
@(test)
testVideoTileContextMenu :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	state := testVideoUIState(425, 2)
	defer testVideoUIStateEnd(&state)
	testVideoUIStreams(&state, 425, 2, common.VideoStreamInfo{userId = 8, kind = .Screen})
	screenKey := VideoStreamKey{425, 2, 8, .Screen}
	State_openContextMenu(&state, VideoTileMenuTarget{425, 2, 8, .Screen}, {})
	view := buildContextMenu(&state, {})
	assert(view.visible, "expected the tile's menu")
	assert(view.entries[0].action == .VideoFocus, "expected Focus first")
	assert(view.entries[1].action == .VideoWatch, "expected Watch for an unwatched screen")
	assert(view.entries[2].action == .MuteForMe, "expected Mute for me")
	assert(view.entries[3].action == .Volume && view.entries[3].slider, "expected the volume")
	_ = State_runContextMenuAction(&state, .VideoWatch, {})
	assert(State_videoIsFocused(&state, screenKey), "expected Watch to focus the screen")

	State_openContextMenu(&state, VideoTileMenuTarget{425, 2, 8, .Screen}, {})
	view = buildContextMenu(&state, {})
	assert(view.entries[0].action == .VideoUnfocus, "expected Back to grid on the focused tile")
	assert(view.entries[1].action == .VideoStopWatching, "expected Stop watching")
	_ = State_runContextMenuAction(&state, .VideoStopWatching, {})
	assert(!State_videoIsFocused(&state, screenKey), "expected the grid after Stop watching")
	sub := State_videoSubscription(&state, screenKey)
	assert(sub != nil && !sub.watched && sub.wanted == .Off, "expected the screen Off")

	State_openContextMenu(&state, VideoTileMenuTarget{425, 2, 9, .Camera}, {})
	view = buildContextMenu(&state, {})
	assert(!view.visible, "expected no menu for a stream that is not listed")
	State_closeContextMenu(&state)
}

// Protocol 58 (#230): what somebody whose video a moderator stopped reads in the voice bar, and
// that a share which was to come back after a reconnect is given up with the one refusal.
@(test)
testStoppedVideoSaysWhy :: proc(t: ^testing.T) {
	state := testVideoUIState(427, 2)
	defer testVideoUIStateEnd(&state)
	Case :: struct {
		kind: ClientTransportRuntimeEventKind,
		text: string,
	}
	for testCase in ([?]Case {
			{
				.VideoStreamEnded,
				"A moderator stopped your video. You can share again in 10 minutes. Reason: no",
			},
			{
				.VideoStartRejected,
				"A moderator stopped your video. You can share again in 9 minutes. Reason: no",
			},
		}) {
		// Both kinds, wanted: running, or on their way back after a re-join.
		for &local in state.video.local {
			local.wanted = true
		}
		for kind in common.VideoStreamKind {
			event := ClientTransportRuntimeEvent {
				kind      = testCase.kind,
				serverID  = 427,
				roomID    = 2,
				videoKind = kind,
				message   = strings.clone(testCase.text),
			}
			State_applyRuntimeEvent(&state, &event)
			ClientTransportRuntimeEvent_deinit(&event)
			local := state.video.local[kind]
			assert(
				!local.wanted && local.status == .Off && local.sender == nil,
				fmt.tprintf("expected %v given up after %v", kind, testCase.kind),
			)
		}
		view := buildVoiceBarView(&state)
		assert(
			view.showVideo && view.videoError == testCase.text,
			fmt.tprintf("expected %q in the voice bar, got %q", testCase.text, view.videoError),
		)
	}
}

// ── Voice bar ─────────────────────────────────────────────────────

@(test)
testVoiceBarVideoButtonStates :: proc(t: ^testing.T) {
	off := voiceBarVideoButton(.Camera, .Off, true, "")
	assert(off.label == VIDEO_CAMERA_BUTTON_LABEL && off.enabled && !off.active, "camera off")
	refused := voiceBarVideoButton(.Screen, .Off, false, VIDEO_SCREEN_OFF_MESSAGE)
	assert(
		!refused.enabled && refused.reason == VIDEO_SCREEN_OFF_MESSAGE,
		"expected a greyed toggle with the reason",
	)
	opening := voiceBarVideoButton(.Screen, .Opening, false, "ignored")
	assert(
		opening.active && opening.busy && opening.enabled && opening.reason == "",
		"expected an opening share to be cancellable",
	)
	assert(opening.label == VIDEO_SCREEN_STARTING_LABEL, "expected the starting label")
	live := voiceBarVideoButton(.Camera, .Live, true, "")
	assert(live.active && !live.busy && live.label == VIDEO_CAMERA_ON_LABEL, "camera live")

	// Through State: not in voice, then the server's switch.
	state := testVideoUIState(426, 2)
	defer testVideoUIStateEnd(&state)
	state.voice.status = .Idle
	buttons := buildVoiceBarVideoButtons(&state)
	assert(buttons[.Camera].reason == VIDEO_NOT_IN_VOICE_MESSAGE, "expected not in voice")
	state.voice.status = .Joined
	settings := common.VIDEO_SETTINGS_DEFAULT
	settings.cameraEnabled = false
	State_videoSettingsChanged(&state, 426, settings)
	buttons = buildVoiceBarVideoButtons(&state)
	assert(
		!buttons[.Camera].enabled && buttons[.Camera].reason == VIDEO_CAMERA_OFF_MESSAGE,
		fmt.tprintf("expected the camera off, got %q", buttons[.Camera].reason),
	)
	view := buildVoiceBarView(&state)
	assert(view.showVideo, "expected the toggles while joined")
	state.voice.status = .Joining
	view = buildVoiceBarView(&state)
	assert(!view.showVideo, "expected no toggles while joining")
	state.voice.status = .Joined
}

// The open picker follows the monitors, and a click right after a change is not taken for the
// monitor that came under the pointer.
@(test)
testVideoMonitorPickerFollowsTheMonitors :: proc(t: ^testing.T) {
	_ = t
	state: State
	defer delete(state.videoUI.monitors)
	state.videoUI.monitors = testPickerMonitors(0, 640)
	assert(State_videoPickerSettled(&state, 1), "a list that never changed")
	State_videoSetPickerMonitors(&state, testPickerMonitors(0, 640), 1000)
	assert(State_videoPickerSettled(&state, 1000), "the same list again")
	State_videoSetPickerMonitors(&state, testPickerMonitors(640, 0), 2000)
	assert(state.videoUI.monitors[0].output == 641, "the new list is shown")
	assert(!State_videoPickerSettled(&state, 2000 + VIDEO_PICKER_SETTLE_MS - 1), "too soon")
	assert(State_videoPickerSettled(&state, 2000 + VIDEO_PICKER_SETTLE_MS), "settled")
	read :: proc(
		allocator := context.allocator,
	) -> (
		monitors: [dynamic]VideoScreenMonitor,
		driver: string,
		ok: bool,
	) {
		return testPickerMonitors(0), "x11", true
	}
	assert(State_videoRefreshMonitorPicker(&state, 5000, read) == 0, "closed: never")
	state.videoUI.pickerOpen = true
	state.videoUI.monitorsDriver = "windows"
	assert(State_videoRefreshMonitorPicker(&state, 5000, read) == 0, "SDL's list is right there")
	state.videoUI.monitorsDriver = "x11"
	NEXT :: 5000 + VIDEO_PICKER_REFRESH_MS
	assert(State_videoRefreshMonitorPicker(&state, 5000, read) == NEXT, "just listed")
	assert(State_videoRefreshMonitorPicker(&state, NEXT - 1, read) == NEXT, "not yet")
	assert(len(state.videoUI.monitors) == 2, "the list of the start")
	assert(
		State_videoRefreshMonitorPicker(&state, NEXT, read) == NEXT + VIDEO_PICKER_REFRESH_MS,
		"and again",
	)
	assert(len(state.videoUI.monitors) == 1, "read again after a second")
	assert(!State_videoPickerSettled(&state, NEXT), "that was a change")
}

// Monitors at these places, each with its place + 1 as its output.
@(private = "file")
testPickerMonitors :: proc(xs: ..int) -> (monitors: [dynamic]VideoScreenMonitor) {
	for x, index in xs {
		append(&monitors, VideoScreenMonitor{index = index, x = x, output = uint(x + 1)})
	}
	return
}

// From the click on a row to what the share opens: that row's output, not its number. Nobody is in
// a call here, so no share starts.
@(test)
testVideoMonitorPickerSharesTheRowsOutput :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	surface := SDL.CreateSurface(800, 600, .RGBA32)
	defer SDL.DestroySurface(surface)
	renderer := SDL.CreateSoftwareRenderer(surface)
	assert(renderer != nil, "expected a software renderer")
	defer SDL.DestroyRenderer(renderer)
	ctx: ui.Context
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&ctx, nil, renderer, fonts), "expected the UI context")
	defer ui.destroy(&ctx)
	ui.enableAutomation(&ctx)
	ui.Automation_holdClock(ctx.automation)
	ui.Automation_advanceClock(ctx.automation, 10)
	state: State
	defer State_deinit(&state)
	state.videoUI.monitors = testPickerMonitors(0, 640)
	state.videoUI.pickerOpen = true
	state.videoUI.monitorsDriver = "x11"

	frame :: proc(state: ^State, ctx: ^ui.Context) {
		ui.beginFrame(ctx)
		viewMonitorPicker(state, ctx)
		ui.endFrame(ctx)
		ui.Input_reset(&ctx.input)
	}
	click :: proc(state: ^State, ctx: ^ui.Context) {
		row, found := ui.Automation_findWidget(ctx.automation, ui.idOf("video-monitor", 1))
		assert(found, "the second monitor's row")
		ctx.input.mouseInWindow = true
		ctx.input.mousePos = {row.x + row.w / 2, row.y + row.h / 2}
		frame(state, ctx)
		ctx.input.mouseDown[.Left], ctx.input.mousePressed[.Left] = true, true
		frame(state, ctx)
		ctx.input.mouseDown[.Left], ctx.input.mouseReleased[.Left] = false, true
		frame(state, ctx)
	}
	frame(&state, &ctx)
	frame(&state, &ctx)
	assert(state.videoUI.monitorsReadMS == ctx.nowMS, "the open picker keeps its list new")
	assert(ctx.nextDeadlineMS == ctx.nowMS + VIDEO_PICKER_REFRESH_MS, "and wakes for it")

	State_videoSetPickerMonitors(&state, testPickerMonitors(640, 1280), ctx.nowMS)
	click(&state, &ctx)
	assert(state.videoUI.pickerOpen && !state.video.screenDisplaySet, "too soon for this row")
	ui.Automation_advanceClock(ctx.automation, VIDEO_PICKER_SETTLE_MS)
	click(&state, &ctx)
	assert(!state.videoUI.pickerOpen, "the click counts now")
	assert(state.video.screenOutput == 1281, "the row's output")
	spec, ok := State_videoScreenSpec(&state, .X11)
	assert(ok && spec.kind == .ScreenX11 && spec.output == 1281, fmt.tprintf("got %v", spec))

	// The next share without the picker is of the primary monitor again.
	State_videoClearScreenDisplay(&state)
	spec, ok = State_videoScreenSpec(&state, .X11)
	assert(ok && spec.output == 0 && spec.display == -1, fmt.tprintf("got %v", spec))

	// The choice itself, without the view.
	state.videoUI.monitors = testPickerMonitors(0, 640)
	assert(!State_videoShareMonitor(&state, 1), "not in a call: no share")
	assert(state.video.screenOutput == 641, "the row's output")
}

// The picker lists monitors only where the client names them (X11, DXGI), not on the portal.
@(test)
testVideoScreenBackendListsMonitors :: proc(t: ^testing.T) {
	assert(videoScreenBackendListsMonitors(.X11), "expected X11 to list monitors")
	assert(videoScreenBackendListsMonitors(.DXGI), "expected Windows to list monitors")
	assert(!videoScreenBackendListsMonitors(.Portal), "expected the portal's own picker")
	assert(!videoScreenBackendListsMonitors(.None), "expected nothing without a backend")
}

// ── Admin → Video ─────────────────────────────────────────────────

@(test)
testVideoAdminFormValidation :: proc(t: ^testing.T) {
	form: VideoAdminForm
	defer VideoAdminForm_deinit(&form)
	VideoAdminForm_load(&form, 1, common.VIDEO_SETTINGS_DEFAULT)
	settings, errorText := videoAdminParse(&form)
	assert(errorText == "", fmt.tprintf("expected the defaults to parse, got %q", errorText))
	assert(settings == common.VIDEO_SETTINGS_DEFAULT, "expected the defaults back")

	setField :: proc(form: ^VideoAdminForm, field: VideoAdminField, text: string) {
		clear(&form.fields[field])
		append(&form.fields[field], text)
	}
	// Every field at both bounds parses; one past either is refused with its label.
	for field in VideoAdminField {
		low, high := videoAdminFieldBounds(field)
		VideoAdminForm_load(&form, 1, common.VIDEO_SETTINGS_DEFAULT)
		setField(&form, field, fmt.tprintf("%d", low))
		_, errorText = videoAdminParse(&form)
		assert(errorText == "", fmt.tprintf("expected %v = %d accepted: %q", field, low, errorText))
		setField(&form, field, fmt.tprintf("%d", high))
		parsed, highError := videoAdminParse(&form)
		assert(highError == "", fmt.tprintf("expected %v = %d accepted", field, high))
		assert(videoAdminFieldValue(parsed, field) == high, "expected the value stored")
		setField(&form, field, fmt.tprintf("%d", high + 1))
		_, errorText = videoAdminParse(&form)
		assert(
			errorText ==
			fmt.tprintf(
				"%s must be a whole number from %d to %d.",
				VIDEO_ADMIN_FIELD_LABELS[field],
				low,
				high,
			),
			fmt.tprintf("expected %v above its bound refused, got %q", field, errorText),
		)
		if low > 0 {
			setField(&form, field, fmt.tprintf("%d", low - 1))
			_, errorText = videoAdminParse(&form)
			assert(len(errorText) > 0, fmt.tprintf("expected %v below its bound refused", field))
		}
		setField(&form, field, "")
		_, errorText = videoAdminParse(&form)
		assert(len(errorText) > 0, "expected an empty field refused")
	}
	// Design 4.1's bounds.
	low, high := videoAdminFieldBounds(.MaxStreamsPerRoom)
	assert(low == 0 && high == 1000, "expected streams 0..1000")
	low, high = videoAdminFieldBounds(.MaxTotalKbps)
	assert(low == 0 && high == 10_000_000, "expected total 0..10000000")
	low, high = videoAdminFieldBounds(.ScreenKbps)
	assert(low == 100 && high == 50_000, "expected per-stream 100..50000")
	low, high = videoAdminFieldBounds(.CameraWidth)
	assert(low == 160 && high == 3840, "expected width 160..3840")
	low, high = videoAdminFieldBounds(.ScreenHeight)
	assert(low == 120 && high == 2160, "expected height 120..2160")
	low, high = videoAdminFieldBounds(.CameraFps)
	assert(low == 1 && high == 60, "expected fps 1..60")
	// The switches come through.
	VideoAdminForm_load(&form, 1, common.VIDEO_SETTINGS_DEFAULT)
	form.screenEnabled = false
	settings, _ = videoAdminParse(&form)
	assert(!settings.screenEnabled && settings.cameraEnabled, "expected the switches")
}

// The form follows the server: loaded once, reloaded on a change while it holds no edits, kept
// while it does, and reloaded once the server took what Save sent.
@(test)
testVideoAdminFormFollowsTheServer :: proc(t: ^testing.T) {
	state := testVideoUIState(427, 2)
	defer testVideoUIStateEnd(&state)
	State_videoSettingsChanged(&state, 427, common.VIDEO_SETTINGS_DEFAULT)
	State_videoAdminSync(&state, 427)
	form := &state.videoUI.admin
	assert(form.loaded && form.base == common.VIDEO_SETTINGS_DEFAULT, "expected the defaults")
	changed := common.VIDEO_SETTINGS_DEFAULT
	changed.maxStreamsPerRoom = 4
	State_videoSettingsChanged(&state, 427, changed)
	State_videoAdminSync(&state, 427)
	assert(string(form.fields[.MaxStreamsPerRoom][:]) == "4", "expected the server's change")
	clear(&form.fields[.MaxStreamsPerRoom])
	append(&form.fields[.MaxStreamsPerRoom], "6")
	form.dirty = true
	again := changed
	again.maxTotalKbps = 5000
	State_videoSettingsChanged(&state, 427, again)
	State_videoAdminSync(&state, 427)
	assert(string(form.fields[.MaxStreamsPerRoom][:]) == "6", "expected the edit kept")
	// What Save sends comes back as ServerVideoSettings: the form takes it.
	form.sent = again
	form.sent.maxStreamsPerRoom = 6
	form.hasSent = true
	State_videoSettingsChanged(&state, 427, form.sent)
	State_videoAdminSync(&state, 427)
	assert(!form.dirty && !form.hasSent, "expected the form clean once the server took it")
	assert(form.base.maxStreamsPerRoom == 6, "expected the new base")
}

// ── UI script ─────────────────────────────────────────────────────

@(test)
testUIScriptParsesVideoCommands :: proc(t: ^testing.T) {
	command, isCommand, err := uiScriptParseLine("video-source camera pattern:640x360@15", 1)
	defer delete(command.text)
	assert(isCommand && err == "", fmt.tprintf("expected video-source to parse: %q", err))
	assert(command.kind == .VideoSource && command.videoKind == .Camera, "expected the camera")
	assert(command.text == "pattern:640x360@15", "expected the spec")
	_, _, err = uiScriptParseLine("video-source microphone pattern", 2)
	assert(len(err) > 0, "expected an unknown kind refused")
	_, _, err = uiScriptParseLine("video-source screen nonsense:1", 3)
	assert(len(err) > 0, "expected a bad spec refused")
	waitID, waitIsCommand, waitErr := uiScriptParseLine("wait-id 9000 video-tile 1 1 7 0", 4)
	defer delete(waitID.text)
	assert(waitIsCommand && waitErr == "", fmt.tprintf("expected wait-id to parse: %q", waitErr))
	assert(waitID.kind == .WaitID && waitID.timeoutMS == 9000, "expected the timeout first")
	assert(waitID.text == "video-tile" && waitID.idCount == 4, "expected the name and four IDs")
	assert(waitID.ids[2] == 7 && waitID.ids[3] == 0, "expected the IDs in order")
	_, _, err = uiScriptParseLine("wait-id video-tile 1", 5)
	assert(len(err) > 0, "expected wait-id without a timeout refused")

	// It sets the spec the next start opens, like the harness's command.
	state := testVideoUIState(428, 2)
	defer testVideoUIStateEnd(&state)
	assert(State_videoSetSourceSpec(&state, .Camera, "pattern:320x180@10"), "expected the spec")
	assert(state.video.local[.Camera].spec == "pattern:320x180@10", "expected it stored")
	assert(!State_videoSetSourceSpec(&state, .Camera, "bogus"), "expected a bad spec refused")
	assert(state.video.local[.Camera].spec == "pattern:320x180@10", "expected the old one kept")
}

// The caption and the stage's hint sit on the picture as drawn (#212): a letterboxed picture's
// own rectangle, the tile when the picture is too narrow for a name, never outside the tile.
@(test)
testVideoCaptionAreaFollowsTheDrawnPicture :: proc(t: ^testing.T) {
	tile := ui.Rect{0, 0, 1000, 400}
	// A 16:9 picture fitted into a wide stage: pillarboxed, 711 wide.
	drawn := ui.Rect{144, 0, 711, 400}
	area := videoCaptionArea(tile, drawn, 120)
	assert(area == drawn, fmt.tprintf("expected the drawn picture, got %v", area))
	// A tall picture narrower than the minimum: the tile's width, the picture's height.
	tall := ui.Rect{460, 0, 80, 400}
	area = videoCaptionArea(tile, tall, 120)
	assert(area == ui.Rect{0, 0, 1000, 400}, fmt.tprintf("expected the tile's width, got %v", area))
	// Rounding past the tile is cut off.
	over := ui.Rect{-1, 50, 1002, 300}
	area = videoCaptionArea(tile, over, 120)
	assert(area == ui.Rect{0, 50, 1000, 300}, fmt.tprintf("expected it in the tile, got %v", area))
	// Nothing left: the tile.
	area = videoCaptionArea(tile, ui.Rect{2000, 0, 10, 10}, 0)
	assert(area == tile, fmt.tprintf("expected the tile for a picture outside it, got %v", area))
}

// #413: a window nobody sees pauses every stream, in the call's room and in the picture-in-picture,
// after VIDEO_UNSEEN_PAUSE_MS and not sooner, and nothing is drawn for a picture then. Whoever
// comes back has them again at once.
@(test)
testVideoPausesInAWindowNobodySees :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	for flag in ([?]SDL.WindowFlag{.HIDDEN, .MINIMIZED, .OCCLUDED}) {
		testing.expectf(t, !windowIsSeen({.RESIZABLE, flag}), "expected %v not seen", flag)
	}
	testing.expect(t, windowIsSeen({.RESIZABLE, .INPUT_FOCUS}), "expected it seen")
	testing.expect(t, windowIsSeen({.RESIZABLE}), "expected it seen without the focus")

	state := testVideoUIState(453, 2)
	defer testVideoUIStateEnd(&state)
	state.video.nowOverrideMS = 1000
	cache: VideoTextureCache
	defer VideoTextureCache_destroy(&cache)
	State_videoAddCache(&state, &cache)
	key := VideoStreamKey{453, 2, 7, .Camera}
	// One pass of the loop, with a frame that shows the stream, and what was asked for by its end:
	// no debounce passes here.
	pass :: proc(
		state: ^State,
		cache: ^VideoTextureCache,
		key: VideoStreamKey,
		seen: bool,
		nowMS: u64,
	) -> (
		quality: common.VideoQuality,
		dueMS: u64,
	) {
		VideoTextureCache_beginFrame(cache, cache.frame + 1, nowMS)
		dueMS = State_videoUpdateViewing(state, seen, nowMS)
		VideoTextureCache_recordDrawn(cache, key, 240, 135)
		_ = State_videoUpdateWanted(state, nowMS)
		State_videoTick(state)
		sent := testVideoUISubscribes(key.userID, key.kind)
		return len(sent) > 0 ? sent[len(sent) - 1] : State_videoServerDefault(key.kind), dueMS
	}
	camera := common.VideoStreamInfo {
		userId = 7,
		kind   = .Camera,
		codec  = .VP9,
		fps    = 15,
	}
	testVideoUIStreams(&state, 453, 2, camera)
	state.selected_server_id = 453
	// The call's room, then another one, where the picture-in-picture shows it.
	for roomID, round in ([2]int{2, 9}) {
		state.selected_channel_id = roomID
		start := u64(10_000 * (round + 1))
		expect :: proc(
			t: ^testing.T,
			roomID: int,
			what: string,
			got, want: common.VideoQuality,
			gotDue, wantDue: u64,
			loc := #caller_location,
		) {
			testing.expectf(
				t,
				got == want && gotDue == wantDue,
				"room %d, %s: expected %v and a frame at %d, got %v and %d",
				roomID,
				what,
				want,
				wantDue,
				got,
				gotDue,
				loc = loc,
			)
		}
		_, _ = pass(&state, &cache, key, true, start)
		state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
		got, due := pass(&state, &cache, key, true, start + 100)
		expect(t, roomID, "seen", got, .Low, due, 0)
		pauseAt := start + 200 + VIDEO_UNSEEN_PAUSE_MS
		got, due = pass(&state, &cache, key, false, start + 200)
		expect(t, roomID, "just gone", got, .Low, due, pauseAt)
		got, due = pass(&state, &cache, key, false, pauseAt - 1)
		expect(t, roomID, "almost", got, .Low, due, pauseAt)
		testing.expect(t, state.videoUI.drawnVisible, "expected pictures drawn until then")
		// Back in time: the next absence counts from its own beginning.
		_, _ = pass(&state, &cache, key, true, pauseAt)
		got, due = pass(&state, &cache, key, false, pauseAt + 1)
		expect(t, roomID, "gone again", got, .Low, due, pauseAt + 1 + VIDEO_UNSEEN_PAUSE_MS)
		got, due = pass(&state, &cache, key, false, pauseAt + 1 + VIDEO_UNSEEN_PAUSE_MS)
		expect(t, roomID, "gone for long", got, .Paused, due, 0)
		testing.expect(t, !state.videoUI.drawnVisible, "expected no frame for a picture")
		// Passes of the loop without a frame: the stream is still wanted, for the return.
		_ = State_videoUpdateWanted(&state, start + 8900)
		State_videoTick(&state)
		got, due = pass(&state, &cache, key, true, start + 9000)
		expect(t, roomID, "back", got, .Low, due, 0)
		testing.expect(t, state.videoUI.drawnVisible, "expected pictures drawn again")
	}
}
