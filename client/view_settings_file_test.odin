#+feature dynamic-literals
package client

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// The settings file section and the confirmation of an import as they are drawn and clicked
// (view_settings_file.odin), on SDL's software renderer: no window and no video driver. The clock
// is the test's.

@(private = "file")
SettingsViewTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	state:    ^State,
}

// A window that is too low for the whole tab.
@(private = "file")
SettingsViewTest_init :: proc(test: ^SettingsViewTest, state: ^State) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(1000, 560, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)
	test.ctx.input.mouseInWindow = true
	test.state = state
}

@(private = "file")
SettingsViewTest_destroy :: proc(test: ^SettingsViewTest) {
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

// One pass of the UI loop.
@(private = "file")
SettingsViewTest_frame :: proc(test: ^SettingsViewTest) {
	State_pollFileDialogs(test.state)
	ui.beginFrame(&test.ctx)
	if test.state.settingsOpen {
		viewSettings(test.state, &test.ctx, {0, 0, 1000, 560})
	}
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

@(private = "file")
SettingsViewTest_shows :: proc(test: ^SettingsViewTest, text: string) -> bool {
	for drawn in test.ctx.automation.texts {
		if strings.contains(ui.Automation_text(test.ctx.automation, drawn), text) {
			return true
		}
	}
	return false
}

// Scrolls down from the top until id is in view, which every control must come into.
@(private = "file")
SettingsViewTest_reach :: proc(
	test: ^SettingsViewTest,
	id: string,
	loc := #caller_location,
) -> ui.Rect {
	for notches in ([]f32{0, 100}) {
		test.ctx.input.mousePos = {500, 300}
		test.ctx.input.wheel.y = notches
		SettingsViewTest_frame(test)
	}
	for _ in 0 ..< 100 {
		if rect, ok := ui.Automation_findWidget(test.ctx.automation, ui.idOf(id)); ok {
			return rect
		}
		test.ctx.input.wheel.y = -1
		SettingsViewTest_frame(test)
		SettingsViewTest_frame(test)
	}
	panic(fmt.tprintf("expected %s in view after scrolling", id), loc)
}

@(private = "file")
SettingsViewTest_click :: proc(test: ^SettingsViewTest, id: string, loc := #caller_location) {
	at := ui.rectCentre(SettingsViewTest_reach(test, id, loc))
	for down in ([]bool{true, false}) {
		event: SDL.Event
		event.button = SDL.MouseButtonEvent {
			type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
			button = SDL.BUTTON_LEFT,
			down   = down,
			clicks = 1,
			x      = at.x,
			y      = at.y,
		}
		_ = ui.handleEvent(&test.ctx, &event)
		test.ctx.input.mousePos = at
		SettingsViewTest_frame(test)
	}
	// The section scrolls to what it has to say.
	for _ in 0 ..< 3 {
		SettingsViewTest_frame(test)
	}
}

// The same for Import, once it takes clicks.
@(private = "file")
SettingsViewTest_import :: proc(test: ^SettingsViewTest, loc := #caller_location) {
	SettingsViewTest_reach(test, "settings-import-confirm", loc)
	_ = ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	SettingsViewTest_click(test, "settings-import-confirm", loc)
}

@(test)
testSettingsFileView :: proc(t: ^testing.T) {
	dir := configTestCreateTempDir("haychat_settings_view")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "settings.json"})
	config := testConfigWithServers(
		{Server{id = 1, name = "Home", host = "home.example", port = 12345}},
	)
	defer Config_deinit(&config)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	test: SettingsViewTest
	SettingsViewTest_init(&test, &state)
	defer SettingsViewTest_destroy(&test)
	State_openSettings(&state)
	SettingsViewTest_frame(&test)

	// Export says what the file tells, and where it went, without scrolling to it.
	SettingsViewTest_reach(&test, "settings-export")
	testing.expect(
		t,
		SettingsViewTest_shows(&test, "whom you muted"),
		"expected the section to say what the file reveals",
	)
	FileDialogQueue_setNextSavePath(State_fileDialogs(&state), path)
	SettingsViewTest_click(&test, "settings-export")
	testing.expect(t, SettingsViewTest_shows(&test, "Saved to "), "expected the path in view")
	testing.expect(t, os.exists(path), "expected the file")

	// A file with a change, a name, a new server and one that is not taken.
	text := `{"format": "haychat-settings", "version": 1, "display_name": "Alice", ` +
		`"voice_input_gain": 2, "servers": [` +
		`{"host": "new.example", "port": 4000, "name": "home.example"}, ` +
		`{"host": "home.example", "port": 12345, "pinned_server_public_key": "` +
		`00000000000000000000000000000000000000000000000000000000000000ff"}]}`
	assert(os.write_entire_file(path, transmute([]u8)text) == nil, "expected the file written")
	FileDialogQueue_pushPicked(state.fileDialogs, path)
	SettingsViewTest_frame(&test)
	SettingsViewTest_frame(&test)
	testing.expect(t, state.settingsFile.confirming, "expected the confirmation")
	for line in ([]string{"Import these settings?", "Input gain: 200% (now 100%)"}) {
		testing.expectf(t, SettingsViewTest_shows(&test, line), "expected %q at the top", line)
	}
	SettingsViewTest_reach(&test, "settings-import-names")
	line := `Your name: "Alice" (now "Tester")`
	testing.expect(t, SettingsViewTest_shows(&test, line), "expected the name")
	SettingsViewTest_reach(&test, "settings-import-servers")
	line = "new.example:4000, no key: HayChat trusts the first one it sees, named "
	testing.expect(t, SettingsViewTest_shows(&test, line), "expected the address first")
	SettingsViewTest_reach(&test, "settings-import-confirm")
	line = "has no key of it yet"
	testing.expect(t, SettingsViewTest_shows(&test, line), "expected the reason")

	// Cancel changes nothing.
	SettingsViewTest_click(&test, "settings-import-servers")
	testing.expect(t, .AddServers in state.settingsFile.options, "expected the box ticked")
	SettingsViewTest_click(&test, "settings-import-cancel")
	testing.expect(t, !state.settingsFile.confirming, "expected the settings back")
	testing.expect_value(t, State_voiceSettings(&state).inputGain, 1)
	testing.expect_value(t, len(state.config.servers), 1)

	// Import without a box leaves the server and the name; with it, the server is added.
	State_settingsFileChoose(&state, path)
	SettingsViewTest_import(&test)
	testing.expect(t, SettingsViewTest_shows(&test, "settings are imported"), "expected a notice")
	testing.expect_value(t, State_voiceSettings(&state).inputGain, 2)
	testing.expect_value(t, len(state.config.servers), 1)
	testing.expect_value(t, state.config.display_name, "Tester")
	State_settingsFileChoose(&state, path)
	SettingsViewTest_import(&test)
	testing.expect(t, state.settingsFile.confirming, "expected Import inactive without a box")
	SettingsViewTest_click(&test, "settings-import-servers")
	SettingsViewTest_click(&test, "settings-import-confirm")
	testing.expect_value(t, len(state.config.servers), 2)
	testing.expect_value(t, state.config.servers[1].port, 4000)

	// A refused file says why, at the buttons.
	State_settingsFileChoose(&state, configTestJoinPath({dir, "missing.json"}))
	SettingsViewTest_frame(&test)
	SettingsViewTest_frame(&test)
	SettingsViewTest_frame(&test)
	testing.expect(t, SettingsViewTest_shows(&test, "could not be read"), "expected the reason")

	// The first run has no such section.
	first := Config{}
	fresh := State_initFromConfig(first)
	defer State_deinit(&fresh)
	State_openSettings(&fresh)
	test.state = &fresh
	SettingsViewTest_frame(&test)
	SettingsViewTest_frame(&test)
	testing.expect(t, !State_settingsFileShown(&fresh), "expected no settings file on first run")
	testing.expect(t, !SettingsViewTest_shows(&test, "Settings file"), "expected no section")
	SettingsViewTest_reach(&test, "settings-restore-keys")
}

// #311: the confirmation takes the page's place by itself once the file dialog has closed, so a
// click that was meant for the page does not import. Nor does one, or the second half of a double
// click, that meets what the import would do since the settings changed.
@(test)
testSettingsImportHoldsClicksBack :: proc(t: ^testing.T) {
	dir := configTestCreateTempDir("haychat_settings_guard")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "settings.json"})
	text := `{"format": "haychat-settings", "version": 1, "voice_input_gain": 2}`
	assert(os.write_entire_file(path, transmute([]u8)text) == nil, "expected the file written")
	config := testConfigWithServers(
		{Server{id = 1, name = "Home", host = "home.example", port = 12345}},
	)
	defer Config_deinit(&config)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	test: SettingsViewTest
	SettingsViewTest_init(&test, &state)
	defer SettingsViewTest_destroy(&test)
	State_openSettings(&state)
	SettingsViewTest_frame(&test)
	held :: proc(t: ^testing.T, test: ^SettingsViewTest, gain: f32, loc := #caller_location) {
		SettingsViewTest_click(test, "settings-import-confirm", loc)
		testing.expect(
			t,
			test.state.settingsFile.confirming &&
			State_voiceSettings(test.state).inputGain == gain,
			"expected the click held back",
			loc = loc,
		)
	}

	FileDialogQueue_pushPicked(State_fileDialogs(&state), path)
	held(t, &test, 1)
	_ = ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS - 1)
	held(t, &test, 1)

	// Cancel changes nothing, so it needs no moment.
	SettingsViewTest_click(&test, "settings-import-cancel")
	testing.expect(t, !state.settingsFile.confirming, "expected Cancel at once")

	// The settings change while the question is on screen: Import shows the new one instead, and
	// that one takes no click for a moment either.
	State_settingsFileChoose(&state, path)
	settings := State_voiceSettings(&state)
	settings.inputGain = 0.5
	State_applyVoiceSettings(&state, settings)
	SettingsViewTest_import(&test)
	testing.expect(
		t,
		SettingsViewTest_shows(&test, "Input gain: 200% (now 50%)"),
		"expected the new question",
	)
	held(t, &test, 0.5)
	SettingsViewTest_import(&test)
	testing.expect(
		t,
		!state.settingsFile.confirming && State_voiceSettings(&state).inputGain == 2,
		"expected the import after a moment",
	)
}
