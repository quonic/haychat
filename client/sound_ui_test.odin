package client

// What a shared screen's sound shows and what its buttons do (#226): who shares it, and who
// listens. Streams are set by hand, without threads; sound_state_test.odin has the real ones.

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(private = "file")
SoundUITest :: struct {
	t:        ^testing.T,
	state:    State,
	serverID: int,
}

// A client in voice in room 2 of serverID with a test source, and no screen yet.
@(private = "file")
SoundUITest_init :: proc(test: ^SoundUITest, t: ^testing.T, serverID: int) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	testVideoUIUseStub()
	test.t = t
	test.serverID = serverID
	test.state = testVideoUIState(serverID, 2)
	session := test.state.video.session
	session.sound.session = session
	session.sound.allocator = context.allocator
	State_videoSettingsChanged(&test.state, serverID, common.VIDEO_SETTINGS_DEFAULT)
	State_soundSetPlayed(&test.state, true)
	testing.expect(t, State_soundSetSourceSpec(&test.state, "none"), "a source")
}

@(private = "file")
SoundUITest_deinit :: proc(test: ^SoundUITest) {
	testVideoUIStateEnd(&test.state)
}

// The own screen is on its way to the server.
@(private = "file")
soundUITestScreenStarts :: proc(test: ^SoundUITest) {
	screen := &test.state.video.local[.Screen]
	screen.wanted = true
	screen.status = .Starting
}

// The server has the screen, and the sound if it is wanted.
@(private = "file")
soundUITestGoLive :: proc(test: ^SoundUITest) {
	test.state.video.local[.Screen].status = .Live
	if test.state.video.local[.ScreenSound].wanted {
		test.state.video.local[.ScreenSound].status = .Live
	}
}

// The next frame, and what the voice bar says above its buttons.
@(private = "file")
soundUITestFrame :: proc(test: ^SoundUITest, nowMS: u64, windowSeen := true) -> SoundBarNote {
	_ = State_videoUpdateViewing(&test.state, windowSeen, nowMS)
	return buildVoiceBarView(&test.state).sound
}

@(private = "file")
soundUITestShareSettings :: proc(test: ^SoundUITest, enabled: bool) {
	settings := common.VIDEO_SETTINGS_DEFAULT
	settings.screenSoundEnabled = enabled
	State_videoSettingsChanged(&test.state, test.serverID, settings)
}

@(private = "file")
soundUITestShares :: proc(test: ^SoundUITest, userIDs: ..int) {
	streams := make([dynamic]common.VideoStreamInfo, context.temp_allocator)
	for userID in userIDs {
		append(
			&streams,
			common.VideoStreamInfo {
				userId = userID,
				kind = .ScreenSound,
				codec = .Opus,
				temporalLayers = 1,
				streamSessionId = {0 = 1, 1 = u8(userID)},
			},
			common.VideoStreamInfo{userId = userID, kind = .Screen, codec = .VP9, fps = 15},
		)
	}
	testVideoUIStreams(&test.state, test.serverID, 2, ..streams[:])
}

@(private = "file")
soundUITestTile :: proc(test: ^SoundUITest, userID: int, loc := #caller_location) -> VideoTile {
	for tile in buildVideoTiles(&test.state, test.serverID, 2) {
		if tile.key.userID == userID && tile.key.kind == .Screen {
			return tile
		}
	}
	testing.expectf(test.t, false, "no screen of user %d", userID, loc = loc)
	return {}
}

// The button is there while a screen is shared, and says whether the sound goes out; grey, it says
// why it cannot.
@(test)
testSoundButtonSaysWhetherItGoesOut :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 451)
	defer SoundUITest_deinit(&test)
	state := &test.state
	button := soundBarButton(state)
	testing.expect_value(t, button, VoiceBarVideoButton{})
	soundUITestScreenStarts(&test)
	button = soundBarButton(state)
	testing.expect_value(t, button.label, SOUND_BUTTON_LABEL)
	testing.expect(t, button.enabled && !button.active, "off")
	testing.expect(t, strings.contains(button.reason, "hears everything"), "what it would do")

	State_soundChoose(state, true)
	button = soundBarButton(state)
	testing.expect_value(t, button.label, SOUND_STARTING_LABEL)
	testing.expect(t, button.active && button.busy, "on its way")
	soundUITestGoLive(&test)
	button = soundBarButton(state)
	testing.expect_value(t, button.label, SOUND_ON_LABEL)
	testing.expect(t, button.active && !button.busy, "it goes out")
	testing.expect(t, strings.contains(button.reason, "hears everything"), "and who hears it")
	// The connection broke: nothing goes out until it is back.
	state.video.local[.ScreenSound].status = .Off
	button = soundBarButton(state)
	testing.expect_value(t, button.label, SOUND_STARTING_LABEL)

	// The server ends the sound: off, grey and explained, while the screen goes on.
	event := ClientTransportRuntimeEvent {
		kind      = .VideoStreamEnded,
		serverID  = 451,
		roomID    = 2,
		videoKind = .ScreenSound,
		message   = strings.clone("Sharing sound is turned off on this server"),
	}
	soundUITestShareSettings(&test, false)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	button = soundBarButton(state)
	testing.expect(t, !button.enabled && !button.active, "off and grey")
	testing.expect_value(t, button.label, SOUND_BUTTON_LABEL)
	testing.expect_value(t, button.reason, soundProblemText(.ServerOff))
	view := buildVoiceBarView(state)
	testing.expect_value(t, view.videoError, "Sharing sound is turned off on this server")
	testing.expect(t, soundUITestFrame(&test, 10).text == "", "said once, not twice")
	testing.expect_value(t, state.video.local[.Screen].status, VideoLocalStatus.Live)
	// What the server did is not the user's choice.
	share, chosen := Config_shareSound(state.config)
	testing.expect(t, share && chosen, "the choice stays")
	// A click on it does nothing.
	State_soundToggle(state)
	testing.expect(t, !State_soundIsShared(state) && !state.videoUI.sound.asking, "grey")
}

// The first click ever asks, a yes is kept, and nobody is asked again.
@(test)
testSoundAsksBeforeTheFirstTime :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 452)
	defer SoundUITest_deinit(&test)
	state := &test.state
	soundUITestScreenStarts(&test)
	State_soundComeAlong(state)
	soundUITestGoLive(&test)
	testing.expect_value(t, soundUITestFrame(&test, 10), SoundBarNote{})
	State_soundToggle(state)
	note := soundUITestFrame(&test, 20)
	testing.expect(t, note.asks && note.text == SOUND_SHARES_TEXT, "the question")
	for word in ([]string{"everything", "notifications", "other calls", "HayChat"}) {
		testing.expectf(t, strings.contains(note.text, word), "it does not say %q", word)
	}
	testing.expect(t, !State_soundIsShared(state), "nothing goes out before the answer")
	_, chosen := Config_shareSound(state.config)
	testing.expect(t, !chosen, "and nothing is kept")
	// The button takes the question back, like Cancel.
	State_soundToggle(state)
	testing.expect_value(t, soundUITestFrame(&test, 30), SoundBarNote{})
	State_soundToggle(state)
	// So does the end of the screen.
	State_videoStop(state, .Screen)
	testing.expect_value(t, soundUITestFrame(&test, 40), SoundBarNote{})
	soundUITestScreenStarts(&test)
	soundUITestGoLive(&test)
	testing.expect_value(t, soundUITestFrame(&test, 50), SoundBarNote{})

	state.video.local[.Screen].status = .Starting // no thread in this test
	State_soundToggle(state)
	State_soundChoose(state, true)
	testing.expect(t, State_soundIsShared(state), "yes")
	testing.expect_value(t, soundUITestFrame(&test, 60), SoundBarNote{})
	share: bool
	share, chosen = Config_shareSound(state.config)
	testing.expect(t, share && chosen, "the yes is kept")
	State_soundToggle(state)
	share, chosen = Config_shareSound(state.config)
	testing.expect(t, !State_soundIsShared(state) && !share && chosen, "off, and kept")
	State_soundToggle(state)
	testing.expect(t, State_soundIsShared(state) && !state.videoUI.sound.asking, "asked again")
}

// With the next screen the sound comes along, and a note says so for a while: once the sound goes
// out, in a window that somebody sees, and only for that start.
@(test)
testSoundComesAlongAndSaysSo :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 453)
	defer SoundUITest_deinit(&test)
	state := &test.state
	sound := &state.video.local[.ScreenSound]
	state.config.share_sound = true
	soundUITestScreenStarts(&test)
	State_soundComeAlong(state)
	testing.expect(t, State_soundIsShared(state), "expected the last choice")
	testing.expect_value(t, soundUITestFrame(&test, 1000), SoundBarNote{})
	state.video.local[.Screen].status = .Live
	testing.expect_value(t, soundUITestFrame(&test, 2000), SoundBarNote{})
	sound.status = .Live
	testing.expect_value(t, soundUITestFrame(&test, 3000, false), SoundBarNote{})
	came := SoundBarNote {
		text   = SOUND_CAME_ALONG_TEXT,
		offers = true,
	}
	testing.expect_value(t, soundUITestFrame(&test, 9000), came)
	testing.expect_value(t, State_videoUpdateViewing(state, true, 9001), 9000 + SOUND_NOTICE_MS)
	testing.expect_value(t, soundUITestFrame(&test, 9000 + SOUND_NOTICE_MS - 1), came)
	testing.expect_value(t, soundUITestFrame(&test, 9000 + SOUND_NOTICE_MS), SoundBarNote{})
	// Gone and back with the connection: no second note.
	sound.status, state.video.local[.Screen].status = .Off, .Off
	_ = soundUITestFrame(&test, 30_000)
	soundUITestGoLive(&test)
	testing.expect_value(t, soundUITestFrame(&test, 31_000), SoundBarNote{})

	// Turn off takes the note away, and the sound, and is kept.
	State_videoStop(state, .Screen)
	_ = soundUITestFrame(&test, 32_000)
	soundUITestScreenStarts(&test)
	State_soundComeAlong(state)
	soundUITestGoLive(&test)
	testing.expect_value(t, soundUITestFrame(&test, 33_000), came)
	State_soundChoose(state, false)
	testing.expect_value(t, soundUITestFrame(&test, 33_010), SoundBarNote{})
	share, chosen := Config_shareSound(state.config)
	testing.expect(t, !State_soundIsShared(state) && !share && chosen, "off, and kept")
	// From then on a screen comes without.
	State_videoStop(state, .Screen)
	_ = soundUITestFrame(&test, 34_000)
	soundUITestScreenStarts(&test)
	State_soundComeAlong(state)
	soundUITestGoLive(&test)
	testing.expect_value(t, soundUITestFrame(&test, 35_000), SoundBarNote{})
	testing.expect(t, !State_soundIsShared(state), "without")
}

// Who shared sound the last time and cannot now is told, once.
@(test)
testSoundThatDoesNotComeAlong :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 454)
	defer SoundUITest_deinit(&test)
	state := &test.state
	state.config.share_sound = true
	soundUITestShareSettings(&test, false)
	soundUITestScreenStarts(&test)
	State_soundComeAlong(state)
	testing.expect(t, !State_soundIsShared(state), "it cannot")
	testing.expect_value(t, soundUITestFrame(&test, 1000), SoundBarNote{})
	soundUITestGoLive(&test)
	note := soundUITestFrame(&test, 2000)
	want := fmt.tprintf("%s %s", SOUND_MISSING_TEXT, soundProblemText(.ServerOff))
	testing.expect_value(t, note, SoundBarNote{text = want})
	testing.expect_value(t, soundUITestFrame(&test, 2000 + SOUND_NOTICE_MS), SoundBarNote{})
	// Where nothing is in the way any more, it is for the user to turn it on: nothing goes out by
	// itself in the middle of a share.
	soundUITestShareSettings(&test, true)
	testing.expect_value(t, soundUITestFrame(&test, 20_000), SoundBarNote{})
	testing.expect(t, !State_soundIsShared(state), "nothing starts by itself")
	free_all(context.temp_allocator)
}

// The fifth who shares sound is told that not everybody may hear it.
@(test)
testSoundCrowdIsToldToTheFifth :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 455)
	defer SoundUITest_deinit(&test)
	state := &test.state
	soundUITestScreenStarts(&test)
	State_soundChoose(state, true)
	soundUITestGoLive(&test)
	soundUITestShares(&test, 11, 12, 13, TEST_VIDEO_UI_SELF_USER_ID)
	testing.expect_value(t, soundUITestFrame(&test, 10), SoundBarNote{})
	soundUITestShares(&test, 11, 12, 13, TEST_VIDEO_UI_SELF_USER_ID, 14)
	testing.expect_value(t, soundUITestFrame(&test, 20), SoundBarNote{text = SOUND_CROWD_TEXT})
	state.video.local[.ScreenSound].status = .Starting
	State_soundChoose(state, false)
	testing.expect_value(t, soundUITestFrame(&test, 30), SoundBarNote{})
}

// The picker's box: the last choice, kept when a screen is chosen and not before. Who never chose
// and leaves it empty has still chosen nothing.
@(test)
testSoundInTheMonitorPicker :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 456)
	defer SoundUITest_deinit(&test)
	state := &test.state
	soundUITestScreenStarts(&test)
	State_soundPicked(state)
	_, chosen := Config_shareSound(state.config)
	testing.expect(t, !chosen && !State_soundIsShared(state), "nothing chosen")
	state.videoUI.sound.pickerShares = true
	State_soundPicked(state)
	share: bool
	share, chosen = Config_shareSound(state.config)
	testing.expect(t, share && chosen && State_soundIsShared(state), "ticked")
	soundUITestGoLive(&test)
	testing.expect_value(t, soundUITestFrame(&test, 10), SoundBarNote{})
	State_videoStop(state, .Screen)
	_ = soundUITestFrame(&test, 20)
	testing.expect(t, state.videoUI.sound.pickerShares, "an open picker keeps its box")

	// Where it cannot be, the empty grey box is no choice.
	soundUITestShareSettings(&test, false)
	soundUITestScreenStarts(&test)
	state.videoUI.sound.pickerShares = false
	State_soundPicked(state)
	share, _ = Config_shareSound(state.config)
	testing.expect(t, share, "the choice stays")
}

// A window to click in, 800x480, without a display.
@(private = "file")
SoundUITestWindow :: struct {
	test:     ^SoundUITest,
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
}

@(private = "file")
SoundUITestWindow_init :: proc(window: ^SoundUITestWindow, test: ^SoundUITest) {
	window.test = test
	testing.expect(test.t, ttf.Init(), "expected SDL_ttf")
	window.surface = SDL.CreateSurface(800, 480, .RGBA32)
	window.renderer = SDL.CreateSoftwareRenderer(window.surface)
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	ok := ui.init(&window.ctx, nil, window.renderer, fonts)
	testing.expect(test.t, ok, "expected the UI context")
	ui.enableAutomation(&window.ctx)
	ui.Automation_holdClock(window.ctx.automation)
	ui.Automation_advanceClock(window.ctx.automation, 1000)
}

@(private = "file")
SoundUITestWindow_deinit :: proc(window: ^SoundUITestWindow) {
	ui.destroy(&window.ctx)
	SDL.DestroyRenderer(window.renderer)
	SDL.DestroySurface(window.surface)
	ttf.Quit()
}

@(private = "file")
SoundUITestWindow_frame :: proc(window: ^SoundUITestWindow) {
	ctx, state := &window.ctx, &window.test.state
	ui.beginFrame(ctx)
	_ = State_videoUpdateViewing(state, true, ctx.nowMS)
	sidebar := ui.Rect{0, 0, 240, 480}
	viewVoiceBar(state, ctx, &sidebar)
	viewMonitorPicker(state, ctx)
	ui.endFrame(ctx)
	ui.Input_reset(&ctx.input)
}

// Clicks the widget once it has been there for a while (ui/guard.odin).
@(private = "file")
SoundUITestWindow_click :: proc(
	window: ^SoundUITestWindow,
	name: string,
	loc := #caller_location,
) {
	ctx := &window.ctx
	SoundUITestWindow_frame(window)
	ui.Automation_advanceClock(ctx.automation, ui.GUARD_MS + 1)
	SoundUITestWindow_frame(window)
	at, found := ui.Automation_findWidget(ctx.automation, ui.idOf(name))
	testing.expectf(window.test.t, found, "no %s", name, loc = loc)
	ctx.input.mouseInWindow = true
	ctx.input.mousePos = {at.x + at.w / 2, at.y + at.h / 2}
	SoundUITestWindow_frame(window)
	ctx.input.mouseDown[.Left], ctx.input.mousePressed[.Left] = true, true
	ctx.pressBeganMS = ui.clockMS(ctx)
	SoundUITestWindow_frame(window)
	ctx.input.mouseDown[.Left], ctx.input.mouseReleased[.Left] = false, true
	SoundUITestWindow_frame(window)
	SoundUITestWindow_frame(window)
}

@(private = "file")
SoundUITestWindow_shows :: proc(window: ^SoundUITestWindow, name: string) -> bool {
	SoundUITestWindow_frame(window)
	_, found := ui.Automation_findWidget(window.ctx.automation, ui.idOf(name))
	return found
}

// The box in the window: a click changes it and shares nothing, and a grey one takes no click.
@(test)
testSoundPickerBoxTakesClicks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test: SoundUITest
	SoundUITest_init(&test, t, 457)
	defer SoundUITest_deinit(&test)
	state := &test.state
	window: SoundUITestWindow
	SoundUITestWindow_init(&window, &test)
	defer SoundUITestWindow_deinit(&window)
	state.videoUI.pickerOpen = true
	state.videoUI.monitorsDriver = "windows" // not read again
	append(&state.videoUI.monitors, VideoScreenMonitor{width = 640, height = 360})
	box :: "video-monitor-sound"
	SoundUITestWindow_click(&window, box)
	testing.expect(t, state.videoUI.sound.pickerShares, "ticked")
	testing.expect(t, state.videoUI.pickerOpen && !State_soundIsShared(state), "no more than that")
	SoundUITestWindow_click(&window, box)
	testing.expect(t, !state.videoUI.sound.pickerShares, "and empty again")
	soundUITestShareSettings(&test, false)
	SoundUITestWindow_frame(&window)
	testing.expect(t, !SoundUITestWindow_shows(&window, box), "grey")
}

// The button and what it asks, in the window.
@(test)
testSoundButtonInTheVoiceBar :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test: SoundUITest
	SoundUITest_init(&test, t, 462)
	defer SoundUITest_deinit(&test)
	state := &test.state
	window: SoundUITestWindow
	SoundUITestWindow_init(&window, &test)
	defer SoundUITestWindow_deinit(&window)
	button :: "voice-screen-sound"
	testing.expect(t, !SoundUITestWindow_shows(&window, button), "no screen, no button")
	mute, _ := ui.Automation_findWidget(window.ctx.automation, ui.idOf("voice-mute"))
	soundUITestScreenStarts(&test)
	testing.expect(t, SoundUITestWindow_shows(&window, button), "expected the button")
	SoundUITestWindow_click(&window, button)
	testing.expect(t, SoundUITestWindow_shows(&window, "voice-sound-share"), "the question")
	SoundUITestWindow_click(&window, "voice-sound-cancel")
	testing.expect(t, !SoundUITestWindow_shows(&window, "voice-sound-share"), "taken back")
	testing.expect(t, !State_soundIsShared(state), "nothing goes out")
	SoundUITestWindow_click(&window, button)
	SoundUITestWindow_click(&window, "voice-sound-share")
	testing.expect(t, State_soundIsShared(state), "it goes out")
	testing.expect(t, !SoundUITestWindow_shows(&window, "voice-sound-share"), "answered")
	still, _ := ui.Automation_findWidget(window.ctx.automation, ui.idOf("voice-mute"))
	testing.expect_value(t, still, mute)
	SoundUITestWindow_click(&window, button)
	testing.expect(t, !State_soundIsShared(state), "off")
	// The note of the next screen.
	State_videoStop(state, .Screen)
	SoundUITestWindow_frame(&window)
	state.config.share_sound = true
	soundUITestScreenStarts(&test)
	State_soundComeAlong(state)
	soundUITestGoLive(&test)
	SoundUITestWindow_click(&window, "voice-sound-off")
	testing.expect(t, !State_soundIsShared(state), "turned off")
	testing.expect(t, !SoundUITestWindow_shows(&window, "voice-sound-off"), "the note is gone")
}

// The menu of the button Screen: the same choice before and during a share.
@(test)
testSoundInTheScreenMenu :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 458)
	defer SoundUITest_deinit(&test)
	state := &test.state
	entries :: proc(state: ^State) -> []ContextMenuEntry {
		return buildContextMenu(state, {}).entries
	}
	click :: proc(state: ^State) {
		_ = State_runContextMenuAction(state, .ShareSound, {})
	}
	State_openContextMenu(state, ShareScreenMenuTarget{458, 2}, {})
	testing.expect_value(t, len(entries(state)), 2)
	testing.expect(t, entries(state)[0].checkbox && !entries(state)[0].checked, "an empty box")
	testing.expect(t, entries(state)[1].note, "and what it means")
	testing.expect_value(t, entries(state)[1].label, SOUND_SHARES_TEXT)
	// Before there is a screen it is the choice for the next one.
	click(state)
	testing.expect(t, entries(state)[0].checked && !State_soundIsShared(state), "ticked")
	soundUITestScreenStarts(&test)
	testing.expect(t, !entries(state)[0].checked, "this screen has no sound")
	click(state)
	testing.expect(t, entries(state)[0].checked && State_soundIsShared(state), "it does now")
	click(state)
	testing.expect(t, !entries(state)[0].checked && !State_soundIsShared(state), "and not now")
	State_videoStop(state, .Screen)

	// Where it cannot be: grey with the reason, but what is ticked can be cleared.
	soundUITestShareSettings(&test, false)
	testing.expect(t, !entries(state)[0].enabled, "grey")
	testing.expect_value(t, entries(state)[1].label, soundProblemText(.ServerOff))
	state.config.share_sound = true
	testing.expect(t, entries(state)[0].enabled && entries(state)[0].checked, "can be cleared")
	click(state)
	testing.expect(t, !entries(state)[0].checked && !entries(state)[0].enabled, "cleared")
	// The menu goes with the call.
	state.voice.status = .Joining
	testing.expect(t, !buildContextMenu(state, {}).visible, "no call, no menu")
	state.voice.status = .Joined
	State_closeContextMenu(state)
}

// A tile says whether its sound is heard, and a click on the sign turns it off and on, before the
// screen is watched too. The own one says that the others hear it.
@(test)
testSoundSignOnATile :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 459)
	defer SoundUITest_deinit(&test)
	state := &test.state
	soundUITestShares(&test, 7, TEST_VIDEO_UI_SELF_USER_ID)
	testing.expect_value(t, soundUITestTile(&test, 7).sound, SoundHearing.NotWatching)
	State_soundSignClicked(state, 459, 7)
	testing.expect_value(t, soundUITestTile(&test, 7).sound, SoundHearing.Muted)
	_ = State_videoWatch(state, {459, 2, 7, .Screen})
	testing.expect_value(t, soundUITestTile(&test, 7).sound, SoundHearing.Muted)
	State_soundSignClicked(state, 459, 7)
	testing.expect_value(t, soundUITestTile(&test, 7).sound, SoundHearing.Heard)
	state.voice.deafened = true
	testing.expect_value(t, soundUITestTile(&test, 7).sound, SoundHearing.Deafened)
	state.voice.deafened = false
	// The own tile goes by what this client sends, not by the server's list.
	state.video.local[.Screen].status = .Live
	own := soundUITestTile(&test, TEST_VIDEO_UI_SELF_USER_ID)
	testing.expect(t, own.isSelf && own.sound == .None, "nothing goes out")
	testing.expect_value(t, soundSign(own.sound, true).icon, "")
	state.video.local[.ScreenSound].status = .Live
	own = soundUITestTile(&test, TEST_VIDEO_UI_SELF_USER_ID)
	sign := soundSign(own.sound, own.isSelf)
	testing.expect(t, sign.icon == SOUND_ON_ICON && !sign.click, "the others hear it")
	state.video.local[.ScreenSound].status, state.video.local[.Screen].status = .Off, .Off

	for hearing in SoundHearing {
		sign = soundSign(hearing, false)
		#partial switch hearing {
		case .None, .NotPlayed:
			testing.expectf(t, sign == {}, "%v: %v", hearing, sign)
			continue
		case .Heard, .NotWatching:
			testing.expectf(t, sign.icon == SOUND_ON_ICON && sign.click, "%v", hearing)
		case .Muted:
			testing.expect(t, sign.icon == SOUND_OFF_ICON && sign.click, "a click turns it on")
		case:
			testing.expectf(t, sign.icon == SOUND_OFF_ICON && !sign.click, "%v", hearing)
		}
		testing.expectf(t, len(sign.hint) > 0, "%v has no words", hearing)
	}
}

// The menus have a mute and a volume for the screen below the voice's: while there is a sound, and
// after it as long as something is set.
@(test)
testSoundInTheUsersMenus :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test: SoundUITest
	SoundUITest_init(&test, t, 460)
	defer SoundUITest_deinit(&test)
	state := &test.state
	target := VideoTileMenuTarget{460, 2, 7, .Screen}
	has :: proc(state: ^State, label: string) -> (at: int) {
		for entry, index in buildContextMenu(state, {}).entries {
			if entry.label == label {
				return index
			}
		}
		return -1
	}
	testVideoUIStreams(state, 460, 2, common.VideoStreamInfo{userId = 7, kind = .Screen})
	State_openContextMenu(state, target, {})
	testing.expect_value(t, has(state, "Screen volume: 100 %"), -1)
	testing.expect_value(t, has(state, "Mute screen for me"), -1)
	soundUITestShares(&test, 7)
	voice, screen := has(state, "Volume: 100 %"), has(state, "Screen volume: 100 %")
	testing.expectf(t, voice >= 0 && screen > voice, "the voice at %d, %d", voice, screen)
	// Each slider has its own volume.
	testing.expect(t, State_setContextMenuVolume(state, .ScreenVolume, 0.5, true), "the screen's")
	testing.expect(t, State_setContextMenuVolume(state, .Volume, 1.5, true), "the voice's")
	testing.expect(t, has(state, "Screen volume: 50 %") >= 0, "the screen's stays")
	testing.expect(t, has(state, "Volume: 150 %") >= 0, "the voice's too")
	_ = State_runContextMenuAction(state, .MuteScreenForMe, {})
	_, muted := State_soundUser(state, 460, 7)
	_, voiceMuted := State_userVoice(state, 460, 7)
	testing.expect(t, muted && !voiceMuted, "the screen alone")
	// The sound is over; what is set can still be changed.
	testVideoUIStreams(state, 460, 2, common.VideoStreamInfo{userId = 7, kind = .Screen})
	State_openContextMenu(state, target, {})
	testing.expect(t, has(state, "Unmute screen for me") >= 0, "the mute is still set")
	_ = State_runContextMenuAction(state, .UnmuteScreenForMe, {})
	_ = State_soundSetVolume(state, 460, 7, 1)
	State_openContextMenu(state, target, {})
	testing.expect_value(t, has(state, "Mute screen for me"), -1)
	State_closeContextMenu(state)
}

// The list of a room's users marks who shares sound, whether this client watches or not.
@(test)
testSoundInTheUserList :: proc(t: ^testing.T) {
	test: SoundUITest
	SoundUITest_init(&test, t, 461)
	defer SoundUITest_deinit(&test)
	event := ClientTransportRuntimeEvent {
		kind     = .VoiceParticipants,
		serverID = 461,
		roomID   = 2,
	}
	for userID in ([]int{TEST_VIDEO_UI_SELF_USER_ID, 7, 8}) {
		append(
			&event.voiceParticipants,
			common.VoiceParticipant{userId = userID, nickname = strings.clone("somebody")},
		)
	}
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	soundUITestShares(&test, 7)
	rows := buildVoiceParticipantRows(&test.state, 461, 2)
	testing.expect_value(t, len(rows), 3)
	for row in rows {
		testing.expectf(t, row.sharesSound == (row.userID == 7), "user %d", row.userID)
	}
}

// A UI script sets a test source, and never the computer's own sound.
@(test)
testUIScriptSoundSource :: proc(t: ^testing.T) {
	command, isCommand, err := uiScriptParseLine("sound-source tone:440", 1)
	defer delete(command.text)
	testing.expect(t, isCommand && err == "" && command.kind == .SoundSource, err)
	testing.expect_value(t, command.text, "tone:440")
	for line in ([]string{"sound-source system", "sound-source", "sound-source music"}) {
		_, _, err = uiScriptParseLine(line, 2)
		testing.expectf(t, len(err) > 0, "%q was taken", line)
	}
}
