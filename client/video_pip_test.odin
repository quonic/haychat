#+feature dynamic-literals
package client

// The call's picture-in-picture (#225): which stream it shows, what stays subscribed for it, where
// it lies, and the picture itself in the whole window, drawn and clicked on SDL's software
// renderer. No pictures come: what is drawn is the placeholder.

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

@(private = "file")
testPipCamera :: proc(userID: int, speaking := false) -> VideoTile {
	return {key = {1, 2, userID, .Camera}, speaking = speaking}
}

@(private = "file")
testPipScreen :: proc(userID: int, startedAt: i64) -> VideoTile {
	return {key = {1, 2, userID, .Screen}, startedAt = startedAt, watched = true}
}

@(test)
testVideoPipChoosesTheStream :: proc(t: ^testing.T) {
	expect :: proc(
		t: ^testing.T,
		tiles: []VideoTile,
		layout: VideoLayoutState,
		current: int,
		sinceMS: u64,
		wantUser: int,
		wantDueMS: u64 = 0,
		loc := #caller_location,
	) {
		layout := layout
		key := VideoStreamKey{1, 2, current, .Camera}
		chosen, dueMS := videoPipChoose(tiles, &layout, key, sinceMS, 10_000)
		user := chosen < 0 ? 0 : tiles[chosen].key.userID
		testing.expect_value(t, user, wantUser, loc)
		testing.expect_value(t, dueMS, wantDueMS, loc)
	}
	grid: VideoLayoutState
	own := testPipCamera(3, true)
	own.isSelf = true
	unwatched := testPipScreen(9, 99)
	unwatched.needsWatch = true

	// Nobody, one's own, and what was never watched: no picture.
	expect(t, {}, grid, 0, 0, 0)
	expect(t, {unwatched, own}, grid, 0, 0, 0)
	ownFocused := VideoLayoutState {
		mode    = .Focus,
		focused = own.key,
	}
	expect(t, {testPipCamera(7), own}, ownFocused, 0, 0, 7)

	// The focused stream comes first, then the newest screen, then a camera.
	focused := VideoLayoutState {
		mode    = .Focus,
		focused = {1, 2, 7, .Camera},
	}
	all := []VideoTile {
		testPipScreen(5, 20),
		testPipScreen(6, 30),
		testPipScreen(4, 10),
		unwatched,
		testPipCamera(7),
		testPipCamera(8, true),
	}
	expect(t, all, focused, 8, 0, 7)
	expect(t, all, grid, 8, 0, 6)
	// Focused, but its sender left; and a focus that the user has left.
	focused.focused.userID = 77
	expect(t, all, focused, 8, 0, 6)

	// Whoever speaks, or the first camera while nobody does.
	quiet := []VideoTile{testPipCamera(7), testPipCamera(8), own}
	one := []VideoTile{testPipCamera(7), testPipCamera(8, true), own}
	both := []VideoTile{testPipCamera(7, true), testPipCamera(8, true), own}
	expect(t, quiet, grid, 0, 0, 7)
	expect(t, one, grid, 0, 0, 8)
	// Nobody speaks, or the shown one does too: it stays.
	expect(t, quiet, grid, 8, 0, 8)
	expect(t, both, grid, 8, 0, 8)
	// Another one speaks: after VIDEO_PIP_HOLD_MS, and it says when that is.
	expect(t, one, grid, 7, 10_000 - VIDEO_PIP_HOLD_MS + 1, 7, 10_001)
	expect(t, one, grid, 7, 10_000 - VIDEO_PIP_HOLD_MS, 8)
	// The shown one's camera went off: at once.
	expect(t, one, grid, 77, 9_999, 8)
}

@(test)
testVideoPipPlace :: proc(t: ^testing.T) {
	margin := f32(12)
	cases := [?]struct {
		area:  ui.Rect,
		scale: f32,
		width: f32, // 0: none
	} {
		{{304, 48, 976, 680}, 1, 240},
		{{304, 48, 496, 360}, 1, 223}, // The smallest window
		{{456, 72, 1464, 1000}, 1.5, 360},
		{{456, 72, 344, 330}, 1.5, 154}, // The smallest window, on X11 and Windows at 150 %
		{{304, 48, 900, 170}, 1, 93}, // A composer and chips that leave little
		{{304, 48, 900, 150}, 1, 0},
		{{}, 1, 0},
	}
	for entry in cases {
		size, ok := videoPipSize(entry.area, entry.scale, 24 * entry.scale)
		testing.expect_value(t, ok, entry.width > 0)
		testing.expect_value(t, size.x, entry.width)
		if !ok {
			continue
		}
		for corner in VideoPipCorner {
			rect := videoPipCornerRect(entry.area, size, margin, corner)
			testing.expectf(
				t,
				ui.intersect(rect, entry.area) == rect,
				"expected %v inside %v, got %v",
				corner,
				entry.area,
				rect,
			)
			testing.expect_value(t, videoPipNearestCorner(entry.area, rect), corner)
		}
		for p in ([]ui.Vec2{{-500, -500}, {5000, 5000}}) {
			rect := videoPipDragRect(entry.area, size, p)
			testing.expectf(t, ui.intersect(rect, entry.area) == rect, "dragged out: %v", rect)
		}
	}
}

@(private = "file")
testPipLastQuality :: proc(userID: int, kind: common.VideoStreamKind) -> common.VideoQuality {
	sent := testVideoUISubscribes(userID, kind)
	return len(sent) > 0 ? sent[len(sent) - 1] : State_videoServerDefault(kind)
}

// One pass of the UI loop without a window: what the frame decides, draws (width pixels wide) and
// asks the server for, then the debounce.
@(private = "file")
testPipPass :: proc(
	state: ^State,
	cache: ^VideoTextureCache,
	nowMS: u64,
	width: f32 = 240,
	windowSeen := true,
) -> VideoStreamKey {
	VideoTextureCache_beginFrame(cache, cache.frame + 1, nowMS)
	key := State_videoPipUpdate(state, windowSeen, nowMS)
	serverID, roomID := State_videoShownRoom(state)
	State_videoSetViewing(state, serverID, roomID, key)
	if key != {} {
		VideoTextureCache_recordDrawn(cache, key, width, width / VIDEO_TILE_ASPECT)
	}
	_ = State_videoUpdateWanted(state, nowMS)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(state)
	return key
}

// While another room is shown, the one stream stays subscribed at the quality its size asks for,
// and the others pause (V11). It follows the choice, and pauses too when nothing shows it.
@(test)
testVideoPipKeepsOneStreamSubscribed :: proc(t: ^testing.T) {
	testHoldLock(t, &voiceControlSendBridgeTestMutex, testPipVoiceRestore)
	voiceControlTestCount = 0
	voiceControlTestReturnValue = true
	voiceControlSendBridge = voiceControlSendBridgeTestStub
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	state := testVideoUIState(450, 2)
	defer testVideoUIStateEnd(&state)
	state.video.nowOverrideMS = 1000
	cache: VideoTextureCache
	defer VideoTextureCache_destroy(&cache)
	State_videoAddCache(&state, &cache)
	camera := common.VideoStreamInfo{userId = 7, kind = .Camera, codec = .VP9, fps = 15}
	other := common.VideoStreamInfo{userId = 8, kind = .Camera, codec = .VP9, fps = 15}
	screen := common.VideoStreamInfo{userId = 8, kind = .Screen, codec = .VP9, startedAt = 5}
	testVideoUIStreams(&state, 450, 2, camera, other, screen)
	cameraKey := VideoStreamKey{450, 2, 7, .Camera}
	otherKey := VideoStreamKey{450, 2, 8, .Camera}
	screenKey := VideoStreamKey{450, 2, 8, .Screen}
	expect :: proc(
		t: ^testing.T,
		what: string,
		camera, other, screen: common.VideoQuality,
		loc := #caller_location,
	) {
		got := [3]common.VideoQuality {
			testPipLastQuality(7, .Camera),
			testPipLastQuality(8, .Camera),
			testPipLastQuality(8, .Screen),
		}
		want := [3]common.VideoQuality{camera, other, screen}
		testing.expectf(t, got == want, "%s: expected %v, got %v", what, want, got, loc = loc)
	}

	// The call's room: no picture-in-picture, whatever is shown there.
	state.selected_server_id = 450
	state.selected_channel_id = 2
	testing.expect_value(t, testPipPass(&state, &cache, 10_000), VideoStreamKey{})
	// Another room. The screen was never watched, so nothing of it is asked for (V5).
	state.selected_channel_id = 9
	testing.expect_value(t, testPipPass(&state, &cache, 10_100), cameraKey)
	expect(t, "another room", .Low, .Paused, .Off)
	// It stays while it is shown, long after the others would have paused.
	testing.expect_value(t, testPipPass(&state, &cache, 15_000), cameraKey)
	expect(t, "still there", .Low, .Paused, .Off)
	// A large scale makes it as large as a tile that asks for Full.
	_ = testPipPass(&state, &cache, 15_100, 360)
	expect(t, "drawn large", .Full, .Paused, .Off)
	_ = testPipPass(&state, &cache, 15_200)

	// A screen that is watched takes its place, a focused stream that of the screen.
	testing.expect(t, State_videoWatch(&state, screenKey), "expected Watch")
	testing.expect_value(t, testPipPass(&state, &cache, 16_000), screenKey)
	expect(t, "a watched screen", .Paused, .Paused, .Low)
	State_videoFocus(&state, otherKey)
	testing.expect_value(t, testPipPass(&state, &cache, 17_000), otherKey)
	expect(t, "a focused camera", .Paused, .Low, .Paused)
	// Its sender leaves: the next best.
	testVideoUIStreams(&state, 450, 2, camera)
	testing.expect_value(t, testPipPass(&state, &cache, 18_000), cameraKey)
	testing.expect_value(t, testPipLastQuality(7, .Camera), common.VideoQuality.Low)
	testVideoUIStreams(&state, 450, 2, camera, other)

	// A window that nobody sees, settings with it turned off, and its close button.
	State_videoUnfocus(&state)
	testing.expect_value(
		t,
		testPipPass(&state, &cache, 19_000, windowSeen = false),
		VideoStreamKey{},
	)
	expect(t, "minimized", .Paused, .Paused, .Paused)
	testing.expect_value(t, testPipPass(&state, &cache, 20_000), cameraKey)
	Config_setVideoPip(&state.config, false)
	testing.expect_value(t, testPipPass(&state, &cache, 21_000), VideoStreamKey{})
	testing.expect_value(t, testPipLastQuality(7, .Camera), common.VideoQuality.Paused)
	Config_setVideoPip(&state.config, true)
	testing.expect_value(t, testPipPass(&state, &cache, 22_000), cameraKey)
	State_videoPipClose(&state)
	testing.expect_value(t, testPipPass(&state, &cache, 23_000), VideoStreamKey{})
	testing.expect_value(t, testPipLastQuality(7, .Camera), common.VideoQuality.Paused)
	// Closed is closed in other rooms too, until the call's room was shown.
	state.selected_channel_id = 10
	testing.expect_value(t, testPipPass(&state, &cache, 24_000), VideoStreamKey{})
	state.selected_channel_id = 2
	testing.expect_value(t, testPipPass(&state, &cache, 25_000), VideoStreamKey{})
	state.selected_channel_id = 10
	testing.expect_value(t, testPipPass(&state, &cache, 26_000), cameraKey)

	// A re-join after a lost connection is the same call: closed stays closed.
	State_videoPipClose(&state)
	state.voice.wantVoiceRoomID = 2
	state.voice.status = .Idle
	State_voiceConnected(&state, 450)
	testing.expect_value(t, state.voice.status, VoiceSessionStatus.Joining)
	testing.expect_value(t, testPipPass(&state, &cache, 27_000), VideoStreamKey{})
	state.voice.status = .Joined
	testing.expect_value(t, testPipPass(&state, &cache, 28_000), VideoStreamKey{})
	state.videoUI.pip.closed = false
	testing.expect_value(t, testPipPass(&state, &cache, 28_500), cameraKey)
	// Chosen for this frame, in which a click then shows the call's room: not drawn there.
	_, drawn := State_videoPipTile(&state)
	testing.expect(t, drawn, "expected it drawn in the other room")
	state.selected_channel_id = 2
	_, drawn = State_videoPipTile(&state)
	testing.expect(t, !drawn, "expected none over the call's room in the same frame")
	state.selected_channel_id = 10
	// The last stream ends.
	testVideoUIStreams(&state, 450, 2)
	testing.expect_value(t, testPipPass(&state, &cache, 29_000), VideoStreamKey{})

	// Joining a call is another call: what was closed was the picture of the one before.
	if voiceTestOpusAvailable(t) {
		State_videoPipClose(&state)
		testing.expect(t, State_joinVoice(&state, 450, 3), "expected the join to go out")
		testing.expect(t, !state.videoUI.pip.closed, "expected a new call to show it again")
	}
}

@(private = "file")
testPipVoiceRestore :: proc() {
	voiceControlSendBridge = ClientServerTransport_sendVoiceControl
}

@(private = "file")
PipViewTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	state:    ^State,
}

@(private = "file")
PipViewTest_init :: proc(test: ^PipViewTest, state: ^State, size: [2]i32, scale: f32) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(size.x, size.y, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	assert(ui.setScale(&test.ctx, scale), "expected the fonts at that scale")
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)
	test.ctx.input.mouseInWindow = true
	test.state = state
}

@(private = "file")
PipViewTest_destroy :: proc(test: ^PipViewTest) {
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

@(private = "file")
PipViewTest_frame :: proc(test: ^PipViewTest) {
	ui.beginFrame(&test.ctx)
	viewApp(test.state, &test.ctx)
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

// Where the picture and its close button are; ok is false without one.
@(private = "file")
PipViewTest_find :: proc(test: ^PipViewTest) -> (picture, close: ui.Rect, ok: bool) {
	pictureOK, closeOK: bool
	picture, pictureOK = ui.Automation_findWidget(test.ctx.automation, ui.idOf("video-pip"))
	close, closeOK = ui.Automation_findWidget(test.ctx.automation, ui.idOf("video-pip-close"))
	return picture, close, pictureOK && closeOK
}

@(private = "file")
PipViewTest_button :: proc(test: ^PipViewTest, at: ui.Vec2, down: bool, button: u8 = 1) {
	event: SDL.Event
	event.button = SDL.MouseButtonEvent {
		type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
		button = button,
		down   = down,
		clicks = 1,
		x      = at.x,
		y      = at.y,
	}
	_ = ui.handleEvent(&test.ctx, &event)
	PipViewTest_frame(test)
}

@(private = "file")
PipViewTest_click :: proc(test: ^PipViewTest, at: ui.Vec2, button: u8 = 1) {
	PipViewTest_button(test, at, true, button)
	PipViewTest_button(test, at, false, button)
	PipViewTest_frame(test)
}

// The guard's time passes, so that it takes clicks.
@(private = "file")
PipViewTest_ready :: proc(test: ^PipViewTest) {
	PipViewTest_frame(test)
	_ = ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	PipViewTest_frame(test)
}

// The picture in the whole window, at the usual and at the smallest size: over the other room, away
// from the composer, with the pointer kept from what is under it and the keyboard left alone.
@(test)
testVideoPipInTheWindow :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	windows := [?]struct {
		size:  [2]i32,
		scale: f32,
	}{{{1280, 800}, 1}, {{800, 480}, 1}, {{800, 480}, 1.5}, {{1920, 1200}, 1.5}}
	for window in windows {
		state := testVideoUIState(451, 2)
		defer testVideoUIStateEnd(&state)
		test: PipViewTest
		PipViewTest_init(&test, &state, window.size, window.scale)
		defer PipViewTest_destroy(&test)
		ctx := &test.ctx
		what := fmt.tprintf("%v at %v", window.size, window.scale)
		testVideoUIStreams(
			&state,
			451,
			2,
			common.VideoStreamInfo{userId = 7, kind = .Camera, codec = .VP9, fps = 15},
		)
		state.selected_server_id = 451
		state.selected_channel_id = 9
		inputID := ui.idOf("room-input", 451, 9)

		PipViewTest_frame(&test)
		picture, close, shown := PipViewTest_find(&test)
		testing.expectf(t, shown, "%s: expected the picture over the other room", what)
		input, inputOK := ui.Automation_findWidget(ctx.automation, inputID)
		testing.expectf(t, inputOK, "%s: expected the composer", what)
		testing.expectf(
			t,
			picture.x + picture.w <= f32(window.size.x) && picture.y + picture.h < input.y,
			"%s: expected %v in the window and over the composer at %v",
			what,
			picture,
			input,
		)
		// Typing goes on: the composer has the focus, also after a click on the picture's button.
		ctx.focus = inputID
		// A click that was on its way when it appeared leaves nothing.
		PipViewTest_click(&test, ui.rectCentre(picture))
		testing.expect_value(t, state.selected_channel_id, 9)
		testing.expectf(t, ctx.focus == inputID, "%s: expected the focus kept", what)
		PipViewTest_ready(&test)

		// The wheel and the right button on it reach nothing.
		ctx.input.mousePos = ui.rectCentre(picture)
		ctx.input.wheel.y = 1
		ui.beginFrame(ctx)
		viewApp(&state, ctx)
		testing.expectf(t, ctx.input.wheel.y == 1, "%s: expected the wheel untouched", what)
		ui.endFrame(ctx)
		ui.Input_reset(&ctx.input)
		PipViewTest_click(&test, ui.rectCentre(picture), SDL.BUTTON_RIGHT)
		testing.expectf(t, !ui.modalDrawn(ctx), "%s: expected no menu from under it", what)

		// Dragged down to the left: the nearest corner, and still in the other room.
		from := ui.rectCentre(picture)
		PipViewTest_button(&test, from, true)
		ctx.input.mousePos = {state.videoUI.pip.area.x + 10, f32(window.size.y) - 5}
		PipViewTest_frame(&test)
		PipViewTest_frame(&test)
		testing.expectf(t, state.videoUI.pip.dragging, "%s: expected it dragged", what)
		PipViewTest_button(&test, ctx.input.mousePos, false)
		PipViewTest_frame(&test)
		testing.expect_value(t, state.videoUI.pip.corner, VideoPipCorner.BottomLeft)
		testing.expect_value(t, state.selected_channel_id, 9)
		moved, _, _ := PipViewTest_find(&test)
		testing.expectf(
			t,
			moved.x < picture.x && moved.y > picture.y && moved.y + moved.h < input.y,
			"%s: expected it at the bottom left, over the composer: %v",
			what,
			moved,
		)

		// The close button hides it, also in the next room.
		_, close, _ = PipViewTest_find(&test)
		PipViewTest_click(&test, ui.rectCentre(close))
		_, _, shown = PipViewTest_find(&test)
		testing.expectf(t, !shown && state.videoUI.pip.closed, "%s: expected it hidden", what)
		testing.expect_value(t, state.selected_channel_id, 9)
		testing.expectf(t, ctx.focus == inputID, "%s: expected the focus kept", what)

		// After the call's room it is back, over the settings too, and a click goes to the call.
		state.selected_channel_id = 2
		PipViewTest_frame(&test)
		_, _, shown = PipViewTest_find(&test)
		testing.expectf(t, !shown, "%s: expected none over the call's own room", what)
		State_openSettings(&state)
		PipViewTest_ready(&test)
		picture, _, shown = PipViewTest_find(&test)
		testing.expectf(t, shown, "%s: expected it over the settings", what)
		PipViewTest_click(&test, ui.rectCentre(picture))
		testing.expectf(
			t,
			!state.settingsOpen && state.selected_channel_id == 2,
			"%s: expected the call's room",
			what,
		)
		_, _, shown = PipViewTest_find(&test)
		testing.expectf(t, !shown, "%s: expected it gone there", what)
		free_all(context.temp_allocator)
	}
}

// Who speaks, and what else is on screen: another speaker's camera comes when it is due, with no
// event that would bring a frame. The ring leaves the picture its size, a long name leaves what
// says that it is a screen, and a picture's larger view hides it.
@(test)
testVideoPipDrawsWhoSpeaks :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	state := testVideoUIState(452, 2)
	defer testVideoUIStateEnd(&state)
	engine := new(VoiceEngine)
	defer free(engine)
	state.voice.engine = engine
	defer state.voice.engine = nil
	room := VoiceRoomParticipants {
		serverID = 452,
		roomID   = 2,
	}
	for userID in 7 ..= 8 {
		name := strings.clone(fmt.tprintf("somebody-with-a-very-long-name-%d", userID))
		append(&room.participants, common.VoiceParticipant{userId = userID, nickname = name})
	}
	append(&state.voice.roomParticipants, room)
	speaks :: proc(engine: ^VoiceEngine, userID: u32) {
		engine.published.speakerCount = 1
		engine.published.speakers[0] = {
			userID   = userID,
			speaking = true,
		}
	}
	test: PipViewTest
	PipViewTest_init(&test, &state, {1280, 800}, 1)
	defer PipViewTest_destroy(&test)
	pip := &state.videoUI.pip
	streams := [3]common.VideoStreamInfo {
		{userId = 7, kind = .Camera, codec = .VP9, fps = 15},
		{userId = 8, kind = .Camera, codec = .VP9, fps = 15},
		{userId = 8, kind = .Screen, codec = .VP9, fps = 15},
	}
	testVideoUIStreams(&state, 452, 2, ..streams[:2])
	state.selected_server_id = 452
	state.selected_channel_id = 9

	PipViewTest_frame(&test)
	testing.expect_value(t, pip.key.userID, 7)
	quiet, _, _ := VideoTextureCache_drawn(State_videoMainCache(&state), pip.key)
	speaks(engine, 7)
	PipViewTest_frame(&test)
	tile, _ := State_videoPipTile(&state)
	testing.expect(t, tile.speaking, "expected the shown one to speak")
	speaking, _, _ := VideoTextureCache_drawn(State_videoMainCache(&state), pip.key)
	testing.expect(t, quiet > 0, "expected a picture drawn")
	testing.expect_value(t, speaking, quiet)

	// Once the guard, which asks for a frame as well, has let it go.
	PipViewTest_ready(&test)
	speaks(engine, 8)
	PipViewTest_frame(&test)
	testing.expect_value(t, pip.key.userID, 7)
	testing.expect_value(t, pip.dueMS, pip.sinceMS + VIDEO_PIP_HOLD_MS)
	testing.expect_value(t, test.ctx.nextDeadlineMS, pip.dueMS)
	_ = ui.Automation_advanceClock(test.ctx.automation, VIDEO_PIP_HOLD_MS)
	PipViewTest_frame(&test)
	testing.expect_value(t, pip.key.userID, 8)

	// Both of user 8, at the same width: only the screen says so.
	bar :: proc(test: ^PipViewTest) -> string {
		picture, close, _ := PipViewTest_find(test)
		area := ui.Rect{picture.x, close.y, picture.w - close.w, close.h}
		automation := test.ctx.automation
		for drawn in automation.texts {
			if ui.contains(area, ui.rectCentre(drawn.rect)) {
				return ui.Automation_text(automation, drawn)
			}
		}
		return ""
	}
	text := bar(&test)
	testing.expectf(
		t,
		strings.has_prefix(text, "somebody") && strings.has_suffix(text, "…"),
		"expected the camera's name shortened, got %q",
		text,
	)
	testVideoUIStreams(&state, 452, 2, ..streams[:])
	_ = State_videoWatch(&state, {452, 2, 8, .Screen})
	PipViewTest_frame(&test)
	text = bar(&test)
	testing.expectf(
		t,
		strings.has_prefix(text, "somebody") && strings.has_suffix(text, "…'s screen"),
		"expected the screen named as one, got %q",
		text,
	)

	// The larger view of a picture covers the window.
	_, _, shown := PipViewTest_find(&test)
	testing.expect(t, shown, "expected the picture before")
	state.pictures.large.open = true
	PipViewTest_frame(&test)
	_, _, shown = PipViewTest_find(&test)
	testing.expect(t, !shown, "expected none under a picture's larger view")
	state.pictures.large.open = false
}

// video_picture_in_picture: on when unset, only off is stored, and a clone keeps it.
@(test)
testVideoPipConfigKey :: proc(t: ^testing.T) {
	config: Config
	defer Config_deinit(&config)
	testing.expect(t, Config_videoPip(config), "expected it on by default")
	Config_setVideoPip(&config, false)
	clone := Config_clone(config)
	defer Config_deinit(&clone)
	testing.expect(t, !Config_videoPip(clone), "expected off kept in a clone")
	Config_setVideoPip(&config, true)
	testing.expect_value(t, config.video_picture_in_picture, nil)
}
