package client

import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

@(test)
testUIScriptTokenizerHandlesQuotesEscapesAndComments :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tokens, err := uiScriptTokenize(`click "# general"   # the channel, not a comment`)
	assert(err == "", "expected a valid line")
	assert(len(tokens) == 2, "expected the command and one quoted argument")
	assert(tokens[1].text == "# general" && tokens[1].quoted, "expected # kept inside quotes")

	tokens, err = uiScriptTokenize(`type "say \"hi\"\tthen\\go\n"`)
	assert(err == "", "expected escapes to parse")
	assert(tokens[1].text == "say \"hi\"\tthen\\go\n", "expected escapes resolved")

	tokens, err = uiScriptTokenize("  # only a comment")
	assert(err == "" && len(tokens) == 0, "expected a comment line to have no tokens")
	tokens, err = uiScriptTokenize(`type ""`)
	assert(err == "" && len(tokens) == 2 && tokens[1].text == "", "expected an empty string")

	_, err = uiScriptTokenize(`type "unterminated`)
	assert(err == "unterminated quoted string", "expected an unterminated quote rejected")
	_, err = uiScriptTokenize(`type "bad \q escape"`)
	assert(len(err) > 0, "expected an unknown escape rejected")
	_, err = uiScriptTokenize(`type "glued"word`)
	assert(err == "a closing quote must end a word", "expected text after a quote rejected")
	_, err = uiScriptTokenize(`type mid"quote"`)
	assert(err == "a quote must start a word", "expected a quote inside a word rejected")
}

@(test)
testUIScriptParsesEveryCommand :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := strings.join(
		{
			"# a scenario",
			"",
			"wait 250",
			`wait-text "# general"`,
			`wait-text "Loading" 1500`,
			`wait-count 2 bob 9000`,
			`click "# general"`,
			"click 120 48.5",
			"click-id dm-input 1 7",
			`type "hello there"`,
			"key Shift+Return",
			"screenshot shots/01-general.BMP",
			`assert-text "hello there"`,
			"quit # done",
		},
		"\n",
		context.temp_allocator,
	)
	commands, errLine, err := uiScriptParse(source)
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0, "expected the script to parse")
	assert(len(commands) == 12, "expected comments and blank lines skipped")

	assert(commands[0].kind == .Wait && commands[0].timeoutMS == 250, "expected wait 250")
	assert(commands[0].line == 3, "expected 1-based line numbers counting skipped lines")
	assert(commands[1].kind == .WaitText && commands[1].text == "# general", "expected wait-text")
	assert(commands[1].timeoutMS == UI_SCRIPT_DEFAULT_TIMEOUT_MS, "expected the default timeout")
	assert(commands[2].timeoutMS == 1500, "expected an explicit wait-text timeout")
	assert(commands[3].kind == .WaitCount && commands[3].count == 2, "expected wait-count 2")
	assert(commands[3].text == "bob" && commands[3].timeoutMS == 9000, "expected bare text")
	assert(commands[4].kind == .Click && commands[4].text == "# general", "expected click text")
	assert(commands[5].kind == .ClickAt, "expected two numbers to click coordinates")
	assert(commands[5].x == 120 && commands[5].y == 48.5, "expected the coordinates")
	assert(commands[6].kind == .ClickID && commands[6].text == "dm-input", "expected click-id")
	assert(commands[6].idCount == 2 && commands[6].ids[1] == 7, "expected click-id integers")
	assert(commands[7].kind == .Type && commands[7].text == "hello there", "expected type")
	assert(commands[8].kind == .Key && commands[8].key.key == SDL.K_RETURN, "expected Return")
	assert(commands[8].key.mod == SDL.KMOD_LSHIFT, "expected Shift held")
	assert(commands[9].kind == .Screenshot, "expected a .BMP name accepted in any case")
	assert(commands[10].kind == .AssertText, "expected assert-text")
	assert(commands[11].kind == .Quit, "expected quit with a trailing comment")
}

@(test)
testUIScriptRejectsBadLinesWithTheirLineNumber :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	BadLine :: struct {
		line:  string,
		error: string,
	}
	CLOCK_USAGE :: "usage: clock hold, clock advance MS or clock run"
	cases := []BadLine {
		{"jump 3", "unknown command"},
		{`"click" here`, "a line must start with a command name"},
		{"wait", "usage: wait MS (at most 600000)"},
		{"wait soon", "usage: wait MS (at most 600000)"},
		{"wait 600001", "usage: wait MS (at most 600000)"},
		{`wait-text`, `usage: wait-text "TEXT" [TIMEOUT_MS]`},
		{`wait-text "a" "5"`, `usage: wait-text "TEXT" [TIMEOUT_MS]`},
		{`wait-text "a" 5 6`, `usage: wait-text "TEXT" [TIMEOUT_MS]`},
		{`wait-count 0 "a"`, `usage: wait-count N "TEXT" [TIMEOUT_MS] (N from 1 to 1000)`},
		{`assert-text "a" 100`, `usage: assert-text "TEXT"`},
		{"click", `usage: click "TEXT" or click X Y`},
		{"click 1 2 3", `usage: click "TEXT" or click X Y`},
		{`click "1" 2`, `usage: click "TEXT" or click X Y`},
		{"click -5 2", `usage: click "TEXT" or click X Y`},
		{"click-id", "usage: click-id NAME [INTEGER...] (at most 4 integers)"},
		{"click-id a x", "usage: click-id NAME [INTEGER...] (at most 4 integers)"},
		{"click-id a 1 2 3 4 5", "usage: click-id NAME [INTEGER...] (at most 4 integers)"},
		{`type ""`, `usage: type "TEXT"`},
		{`type "a" "b"`, `usage: type "TEXT"`},
		{"key Hyper+Return", "usage: key [Shift+|Ctrl+|Alt+|Gui+]NAME (see the key table)"},
		{"key F13", "usage: key [Shift+|Ctrl+|Alt+|Gui+]NAME (see the key table)"},
		{"screenshot shot.png", "usage: screenshot FILE.bmp (screenshots are written as BMP)"},
		{"click-now 1 2", `usage: click-now "TEXT"`},
		{"clock", CLOCK_USAGE},
		{"clock stop", CLOCK_USAGE},
		{"clock hold 5", CLOCK_USAGE},
		{"clock advance", CLOCK_USAGE},
		{"clock advance -5", CLOCK_USAGE},
		{"clock run 5", CLOCK_USAGE},
		{"quit now", "usage: quit"},
	}
	for bad in cases {
		source := strings.concatenate({"wait 1\n# comment\n", bad.line}, context.temp_allocator)
		commands, errLine, err := uiScriptParse(source)
		assert(commands == nil, "expected no commands from a script with a bad line")
		testing.expectf(t, err == bad.error, "%q: expected %q, got %q", bad.line, bad.error, err)
		testing.expectf(t, errLine == 3, "%q: expected line 3, got %d", bad.line, errLine)
	}
}

@(test)
testUIScriptKeyTableMapsNamesAndModifiers :: proc(t: ^testing.T) {
	key, ok := uiScriptParseKey("Return")
	assert(ok && key.scancode == .RETURN && key.key == SDL.K_RETURN, "expected Return")
	assert(key.mod == {}, "expected no modifiers on a bare key")
	key, ok = uiScriptParseKey("escape")
	assert(ok && key.key == SDL.K_ESCAPE, "expected key names to ignore case")
	key, ok = uiScriptParseKey("ctrl+shift+a")
	assert(ok && key.key == SDL.K_A, "expected the key after modifiers")
	assert(key.mod == SDL.KMOD_LCTRL + SDL.KMOD_LSHIFT, "expected both modifiers")
	assert(ui.keyHasCtrl(key.mod) || ODIN_OS == .Darwin, "expected the ui to read Ctrl")
	assert(ui.keyHasShift(key.mod), "expected the ui to read Shift")

	for entry in UI_SCRIPT_KEYS {
		parsed, parsedOK := uiScriptParseKey(entry.name)
		testing.expectf(t, parsedOK && parsed.key == entry.key, "expected %s to parse", entry.name)
		// The scancode and keycode of one row must name the same key on a US layout.
		testing.expectf(
			t,
			SDL.Keycode(SDL.SCANCODE_TO_KEYCODE(entry.scancode)) == entry.key ||
			entry.key < 0x80,
			"expected %s scancode and keycode to agree",
			entry.name,
		)
	}

	_, ok = uiScriptParseKey("Shift+")
	assert(!ok, "expected a modifier without a key rejected")
	_, ok = uiScriptParseKey("Shift")
	assert(!ok, "expected a lone modifier rejected")
	_, ok = uiScriptParseKey("Meta+Return")
	assert(!ok, "expected an unknown modifier rejected")
}

@(test)
testUIScriptOptionsShareTheHeadlessParser :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	options, err := uiScriptParseOptions(
		{
			"--ui-script",
			"smoke.uis",
			"--name=alice",
			"--server",
			"127.0.0.1:12345",
			"--config-dir",
			"/tmp/p",
			"--window=1024x640",
		},
	)
	assert(err == "", "expected the options to parse")
	assert(options.scriptPath == "smoke.uis", "expected the script path")
	assert(options.profile.name == "alice", "expected --name through the headless parser")
	assert(options.profile.hasServer && options.profile.serverPort == 12345, "expected --server")
	assert(options.profile.configDir == "/tmp/p", "expected --config-dir")
	assert(options.windowWidth == 1024 && options.windowHeight == 640, "expected --window")

	options, err = uiScriptParseOptions({"--ui-script=s.uis"})
	assert(err == "", "expected the script flag alone to be enough")
	assert(options.windowWidth == WINDOW_DEFAULT_WIDTH, "expected the default window width")

	_, err = uiScriptParseOptions({"--name", "alice"})
	assert(err == "--ui-script needs a script file", "expected a missing script rejected")
	_, err = uiScriptParseOptions({"--ui-script", "s", "--window", "640x480"})
	assert(len(err) > 0, "expected a window below the minimum size rejected")
	_, err = uiScriptParseOptions({"--ui-script", "s", "--window", "wide"})
	assert(len(err) > 0, "expected a malformed window size rejected")
	_, err = uiScriptParseOptions({"--ui-script", "s", "--name", "a"})
	assert(strings.has_prefix(err, "--name must have at least 2"), "expected headless validation")
	_, err = uiScriptParseOptions({"--ui-script", "s", "--connect-timeout", "5"})
	assert(len(err) > 0, "expected headless-only options rejected")
	_, err = uiScriptParseOptions({"--ui-script", "s", "--bogus"})
	assert(err == "unknown argument", "expected unknown arguments rejected")
	assert(uiScriptRequested({"--name", "a", "--ui-script=x"}), "expected the = form detected")
	assert(!uiScriptRequested({"--headless"}), "expected no script mode without the flag")
}

@(test)
testUIScriptParsesRightClicks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := `right-click "# general"` + "\nright-click 120 48.5\nright-click-id channel 1 2\n"
	commands, errLine, err := uiScriptParse(source)
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0 && len(commands) == 3, "expected three right-clicks")
	assert(commands[0].kind == .RightClick && commands[0].text == "# general", "expected text")
	assert(commands[1].kind == .RightClickAt && commands[1].x == 120, "expected coordinates")
	assert(commands[1].y == 48.5, "expected the y coordinate")
	assert(commands[2].kind == .RightClickID && commands[2].text == "channel", "expected an ID")
	assert(commands[2].idCount == 2 && commands[2].ids[1] == 2, "expected the ID's integers")
	assert(UI_SCRIPT_COMMAND_NAMES[.RightClickID] == "right-click-id", "expected the JSON name")

	bad := [?][2]string {
		{"right-click", `usage: right-click "TEXT" or right-click X Y`},
		{"right-click 1 2 3", `usage: right-click "TEXT" or right-click X Y`},
		{"right-click-id", "usage: right-click-id NAME [INTEGER...] (at most 4 integers)"},
		{"right-click-id a b", "usage: right-click-id NAME [INTEGER...] (at most 4 integers)"},
	}
	for entry in bad {
		lines, _, lineErr := uiScriptParse(entry[0])
		assert(lines == nil, "expected nothing parsed from a bad line")
		testing.expectf(t, lineErr == entry[1], "%q: got %q", entry[0], lineErr)
	}
}

// #76 M3: hover moves the pointer without pressing, by drawn text, widget ID or point.
@(test)
testUIScriptParsesHovers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := `hover "(edited)"` + "\nhover 120 48.5\nhover-id room-edited 1 1 42\n"
	commands, errLine, err := uiScriptParse(source)
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0 && len(commands) == 3, "expected three hovers")
	assert(commands[0].kind == .Hover && commands[0].text == "(edited)", "expected text")
	assert(commands[1].kind == .HoverAt && commands[1].x == 120, "expected coordinates")
	assert(commands[1].y == 48.5, "expected the y coordinate")
	assert(commands[2].kind == .HoverID && commands[2].text == "room-edited", "expected an ID")
	assert(commands[2].idCount == 3 && commands[2].ids[2] == 42, "expected the ID's integers")
	assert(UI_SCRIPT_COMMAND_NAMES[.Hover] == "hover", "expected the JSON name")
	assert(UI_SCRIPT_COMMAND_NAMES[.HoverID] == "hover-id", "expected the JSON name")

	bad := [?][2]string {
		{"hover", `usage: hover "TEXT" or hover X Y`},
		{"hover 1 2 3", `usage: hover "TEXT" or hover X Y`},
		{"hover-id", "usage: hover-id NAME [INTEGER...] (at most 4 integers)"},
		{"hover-id a b", "usage: hover-id NAME [INTEGER...] (at most 4 integers)"},
	}
	for entry in bad {
		lines, _, lineErr := uiScriptParse(entry[0])
		assert(lines == nil, "expected nothing parsed from a bad line")
		testing.expectf(t, lineErr == entry[1], "%q: got %q", entry[0], lineErr)
	}
}

@(test)
testUIScriptParsesWaitGone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	commands, errLine, err := uiScriptParse("wait-gone \"Join voice\"\nwait-gone gone 2500\n")
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0 && len(commands) == 2, "expected two wait-gone commands")
	assert(commands[0].kind == .WaitGone && commands[0].text == "Join voice", "expected text")
	assert(
		commands[0].timeoutMS == UI_SCRIPT_DEFAULT_TIMEOUT_MS,
		"expected the default timeout",
	)
	assert(commands[1].text == "gone" && commands[1].timeoutMS == 2500, "expected a timeout")
	assert(UI_SCRIPT_COMMAND_NAMES[.WaitGone] == "wait-gone", "expected the JSON name")
	for line in ([]string{"wait-gone", "wait-gone a b", "wait-gone a 1 2"}) {
		lines, _, lineErr := uiScriptParse(line)
		assert(lines == nil, "expected nothing parsed from a bad line")
		testing.expectf(
			t,
			lineErr == `usage: wait-gone "TEXT" [TIMEOUT_MS]`,
			"%q: got %q",
			line,
			lineErr,
		)
	}
}

@(test)
testUIScriptParsesScroll :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	commands, errLine, err := uiScriptParse("scroll 640 400 5\nscroll 10.5 20 -3\n")
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0 && len(commands) == 2, "expected two scroll commands")
	assert(commands[0].kind == .Scroll && commands[0].x == 640, "expected the x coordinate")
	assert(commands[0].y == 400 && commands[0].count == 5, "expected y and five notches down")
	assert(commands[1].x == 10.5 && commands[1].count == -3, "expected three notches up")
	assert(UI_SCRIPT_COMMAND_NAMES[.Scroll] == "scroll", "expected the JSON name")
	bad := []string{"scroll", "scroll 1 2", "scroll 1 2 0", "scroll 1 2 101", `scroll 1 2 "3"`}
	for line in bad {
		lines, _, lineErr := uiScriptParse(line)
		assert(lines == nil, "expected nothing parsed from a bad line")
		testing.expectf(t, lineErr == UI_SCRIPT_SCROLL_USAGE, "%q: got %q", line, lineErr)
	}
}

@(test)
testUIScriptParsesScrollUntil :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	commands, errLine, err := uiScriptParse(
		"scroll-until \"New role…\" 640 400 3\nscroll-until Roles 10 20 -2 9000\n",
	)
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0 && len(commands) == 2, "expected two scroll-until commands")
	assert(commands[0].kind == .ScrollUntil, "expected scroll-until")
	assert(commands[0].text == "New role…", "expected the text to look for")
	assert(commands[0].x == 640 && commands[0].y == 400, "expected the coordinates")
	assert(
		commands[0].count == 3 && commands[0].timeoutMS == UI_SCRIPT_DEFAULT_TIMEOUT_MS,
		"expected three notches a turn and the default timeout",
	)
	assert(
		commands[1].count == -2 && commands[1].timeoutMS == 9000,
		"expected two notches up and a 9000 ms timeout",
	)
	assert(UI_SCRIPT_COMMAND_NAMES[.ScrollUntil] == "scroll-until", "expected the JSON name")
	assert(commands[0].over == "" && commands[1].over == "", "expected a point, not a text")
	overCommands, _, overErr := uiScriptParse(
		"scroll-until \"Edit 20\" \"Edit history\" 2\nscroll-until Roles \"Admin\" -1 7000\n",
	)
	defer uiScriptDeleteCommands(&overCommands)
	assert(overErr == "" && len(overCommands) == 2, "expected two scroll-until over a text")
	assert(
		overCommands[0].text == "Edit 20" &&
		overCommands[0].over == "Edit history" &&
		overCommands[0].count == 2 &&
		overCommands[0].timeoutMS == UI_SCRIPT_DEFAULT_TIMEOUT_MS,
		"expected the wheel turned over the drawn text",
	)
	assert(
		overCommands[1].over == "Admin" &&
		overCommands[1].count == -1 &&
		overCommands[1].timeoutMS == 7000,
		"expected one notch up over the text and a 7000 ms timeout",
	)
	bad := []string {
		"scroll-until",
		"scroll-until Roles 1 2",
		"scroll-until Roles 1 2 0",
		"scroll-until Roles 1 2 101",
		`scroll-until Roles 1 2 "3"`,
		`scroll-until "" 1 2 3`,
		"scroll-until Roles 1 2 3 4 5",
		`scroll-until Roles "Admin"`,
		`scroll-until Roles "" 2`,
		`scroll-until Roles "Admin" 0`,
		`scroll-until Roles "Admin" "2"`,
		`scroll-until Roles "Admin" 2 3000 1`,
	}
	for line in bad {
		lines, _, lineErr := uiScriptParse(line)
		assert(lines == nil, "expected nothing parsed from a bad line")
		testing.expectf(t, lineErr == UI_SCRIPT_SCROLL_UNTIL_USAGE, "%q: got %q", line, lineErr)
	}
}

// Attachments (F4): the commands that answer the native file dialogs and drop a file.
// A settings page like Admin → Reports, on SDL's software renderer: reports of a message, a note
// under it and a button under that, between other sections. They come late, as from a server.
@(private = "file")
ScrollPageTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	late:     int, // The frames until the reports arrive
}

@(private = "file")
SCROLL_PAGE_VIEW :: ui.Rect{200, 60, 600, 500}
@(private = "file")
SCROLL_PAGE_REPORTS :: 8
@(private = "file")
SCROLL_PAGE_REPORT_H :: 110

@(private = "file")
ScrollPageTest_init :: proc(test: ^ScrollPageTest, scale: f32) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(1000, 600, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
	test.ctx.scale = scale
	test.ctx.input.mouseInWindow = true
	test.ctx.input.mousePos = {500, 300}
}

@(private = "file")
ScrollPageTest_destroy :: proc(test: ^ScrollPageTest) {
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

// One frame of the page, after a turn of the wheel by notches (positive scrolls down).
@(private = "file")
ScrollPageTest_frame :: proc(test: ^ScrollPageTest, notches := 0) {
	ctx := &test.ctx
	line :: proc(ctx: ^ui.Context, y: f32, text: string) {
		ui.label(ctx, {SCROLL_PAGE_VIEW.x, y, 300, 20}, text, {255, 255, 255, 255})
	}
	ctx.input.wheel.y -= f32(notches)
	ui.beginFrame(ctx)
	// The same words where the wheel does not move them.
	line(ctx, 10, "Reports")
	reportsH := f32(test.late > 0 ? 0 : SCROLL_PAGE_REPORTS * SCROLL_PAGE_REPORT_H)
	id := ui.idOf("scroll-page")
	offset := ui.scrollBegin(ctx, id, SCROLL_PAGE_VIEW, 1000 + reportsH + 3000)
	top := SCROLL_PAGE_VIEW.y - offset
	line(ctx, top, "Top")
	for index in 0 ..< (test.late > 0 ? 0 : SCROLL_PAGE_REPORTS) {
		y := top + 1000 + f32(index) * SCROLL_PAGE_REPORT_H
		line(ctx, y, "Message")
		line(ctx, y + 50, index == 0 ? "Note" : "Another note")
		line(ctx, y + 80, "Kick…")
	}
	line(ctx, top + 1000 + reportsH + 2980, "Bottom")
	ui.scrollEnd(ctx, id, SCROLL_PAGE_VIEW)
	ui.endFrame(ctx)
	ui.Input_reset(&ctx.input)
	test.late -= 1
}

// Runs a scroll-until to its end. False when it takes more turns than there are to the page's end
// and back.
@(private = "file")
ScrollPageTest_until :: proc(test: ^ScrollPageTest, text: string, count: int) -> bool {
	command := UIScriptCommand{kind = .ScrollUntil, text = text, count = count}
	ScrollPageTest_frame(test)
	for _ in 0 ..< 400 {
		area, found := ui.Automation_scrollAreaAt(
			test.ctx.automation,
			test.ctx.input.mousePos,
			test.ctx.overlay.nextID,
			test.ctx.overlay.next,
		)
		assert(found, "expected the page's scroll area at the pointer")
		step := ui.dp(&test.ctx, ui.SCROLL_WHEEL_STEP)
		notches, done := uiScriptScrollTurn(test.ctx.automation, &command, area, step)
		if done {
			return true
		}
		ScrollPageTest_frame(test, notches)
	}
	return false
}

@(private = "file")
ScrollPageTest_centreOf :: proc(test: ^ScrollPageTest, text: string) -> f32 {
	rect, found := ui.Automation_findTextInArea(test.ctx.automation, text, SCROLL_PAGE_VIEW)
	return found ? ui.rectCentre(rect).y : -1
}

// What is around the text is in view too, wherever the page stood before and however late the
// list with it arrived.
@(test)
testUIScriptScrollUntilBringsTheTextToTheMiddle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test: ScrollPageTest
	ScrollPageTest_init(&test, 1)
	defer ScrollPageTest_destroy(&test)
	middle := ui.rectCentre(SCROLL_PAGE_VIEW).y
	for scale in ([]f32{1, 1.5}) {
		test.ctx.scale = scale
		for start := 0; start < 4300; start += 61 {
			for count in ([]int{2, -2}) {
				test.late = start % 3 == 0 ? 0 : start % 90
				scroll := ui.scrollState(&test.ctx, ui.idOf("scroll-page"))
				scroll.offset = f32(start)
				done := ScrollPageTest_until(&test, "Note", count)
				testing.expectf(t, done, "from %d by %d: never came to an end", start, count)
				off := ScrollPageTest_centreOf(&test, "Note") - middle
				step := f32(ui.SCROLL_WHEEL_STEP) * scale
				testing.expectf(t, abs(off) < step, "from %d: %v off the middle", start, off)
				messages := ui.Automation_countText(test.ctx.automation, "Message")
				kicks := ui.Automation_countText(test.ctx.automation, "Kick…")
				around := messages > 0 && kicks > 0
				testing.expectf(t, around, "from %d by %d: not all in view", start, count)
			}
		}
	}
}

// The runner itself, whose turns go through SDL's event queue: it turns the wheel by what
// uiScriptScrollTurn says, not by N, and goes on after the text is first seen.
@(test)
testUIScriptRunnerScrollsTheTextToTheMiddle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	assert(SDL.InitSubSystem({.EVENTS}), "expected SDL's event queue")
	defer SDL.QuitSubSystem({.EVENTS})
	test: ScrollPageTest
	ScrollPageTest_init(&test, 1)
	defer ScrollPageTest_destroy(&test)
	middle := ui.rectCentre(SCROLL_PAGE_VIEW).y
	// Five notches at a time, so that a turn too many leaves the text out of view again.
	for start in 0 ..< 5 {
		test.late = start == 4 ? 40 : 0
		ui.scrollState(&test.ctx, ui.idOf("scroll-page")).offset = f32(start * 48)
		ScrollPageTest_frame(&test)
		commands, _, err := uiScriptParse(`scroll-until "Note" 500 300 5 60000`)
		defer uiScriptDeleteCommands(&commands)
		assert(err == "", "expected the script parsed")
		output := strings.builder_make(context.temp_allocator)
		runner := UIScriptRunner{commands = commands[:], out = strings.to_writer(&output)}
		defer UIScriptRunner_deinit(&runner)
		turns := 0
		for _ in 0 ..< 1000 {
			UIScriptRunner_step(&runner, &test.ctx, nil)
			if runner.finished {
				break
			}
			events: [8]SDL.Event
			count := SDL.PeepEvents(&events[0], 8, .GETEVENT, .MOUSE_MOTION, .MOUSE_WHEEL)
			for &event in events[:max(count, 0)] {
				turns += int(event.type == .MOUSE_WHEEL)
				_ = ui.handleEvent(&test.ctx, &event)
			}
			ScrollPageTest_frame(&test)
		}
		assert(runner.finished && runner.failed == 0, "expected scroll-until to succeed")
		off := ScrollPageTest_centreOf(&test, "Note") - middle
		testing.expectf(t, abs(off) < ui.SCROLL_WHEEL_STEP, "start %d: %v off", start, off)
		// At most five to see it, and one to the middle; a late list is passed first.
		testing.expectf(t, start == 4 || turns <= 6, "start %d: %d turns", start, turns)
		testing.expectf(t, start != 4 || turns > 6, "start %d: not late", start)
	}
}

@(test)
testUIScriptScrollUntilStopsWhereThePageDoes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test: ScrollPageTest
	ScrollPageTest_init(&test, 1)
	defer ScrollPageTest_destroy(&test)
	assert(ScrollPageTest_until(&test, "Bottom", 3), "expected the last line found")
	assert(ScrollPageTest_until(&test, "Top", 3), "expected the first line found from the end")
	assert(ScrollPageTest_centreOf(&test, "Top") < 100, "expected it at the page's top")
	assert(ScrollPageTest_until(&test, "Reports", 3), "expected a text beside the page to do")
	assert(ScrollPageTest_centreOf(&test, "Top") > 0, "expected the page left where it was")
	// Of a button that every row has, the first that comes into view, not the last on the page.
	assert(ScrollPageTest_until(&test, "Kick…", 1), "expected a row's button")
	assert(ScrollPageTest_centreOf(&test, "Note") > 0, "expected the first row's")
	assert(!ScrollPageTest_until(&test, "Nowhere", 5), "expected no end without the text")
}

@(test)
testAutomationScrollAreaTakesTheWheelLikeThePage :: proc(t: ^testing.T) {
	_ = t
	automation: ui.Automation
	defer delete(automation.scrollAreas)
	window := ui.Rect{0, 0, 1000, 600}
	ui.Automation_recordScrollArea(&automation, {0, 0, 1000, 600}, window, 10, 90)
	ui.Automation_recordScrollArea(&automation, {100, 100, 200, 200}, window, 0, 50)
	ui.Automation_recordScrollArea(&automation, {600, 100, 200, 2000}, window, 5, 70, 7)
	ui.Automation_recordScrollArea(&automation, {0, 700, 1000, 100}, window, 0, 50)
	assert(len(automation.scrollAreas) == 3, "expected an area out of view left out")
	area, found := ui.Automation_scrollAreaAt(&automation, {150, 150}, 0, {})
	assert(found && area.offset == 10, "expected the outer area of two")
	dialog := ui.Rect{500, 50, 400, 500}
	area, found = ui.Automation_scrollAreaAt(&automation, {650, 150}, 7, dialog)
	assert(found && area.offset == 5, "expected the dialog's area")
	assert(area.rect.h == 500, "expected only what is in view of it")
	area, found = ui.Automation_scrollAreaAt(&automation, {150, 150}, 7, dialog)
	assert(found && area.offset == 10, "expected the page's beside the dialog")
	_, found = ui.Automation_scrollAreaAt(&automation, {510, 60}, 7, dialog)
	assert(!found, "expected no area where the dialog does not scroll")
}

@(test)
testUIScriptParsesFileDialogCommands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := strings.join(
		{
			"attach-file /tmp/notes.txt",
			`attach-file "/tmp/with space.txt"`,
			"save-path /tmp/out.bin",
			"drop-file /tmp/dropped.png",
		},
		"\n",
		context.temp_allocator,
	)
	commands, errLine, err := uiScriptParse(source)
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0, "expected every file command to parse")
	assert(len(commands) == 4, "expected four commands")
	assert(
		commands[0].kind == .AttachFile && commands[0].text == "/tmp/notes.txt",
		"expected attach-file and its path",
	)
	assert(commands[1].text == "/tmp/with space.txt", "expected a quoted path with a space")
	assert(commands[2].kind == .SavePath && commands[2].text == "/tmp/out.bin", "expected save-path")
	assert(commands[3].kind == .DropFile, "expected drop-file")
	for line in ([?]string{"attach-file", "save-path a b", `drop-file ""`}) {
		_, _, lineErr := uiScriptParseLine(line, 1)
		assert(
			strings.has_prefix(lineErr, "usage: "),
			"expected a missing or extra path refused with the usage",
		)
	}
}

@(test)
testUIScriptResultsHideTypedPassphrases :: proc(t: ^testing.T) {
	command := UIScriptCommand {
		kind = .Type,
		text = "correct horse battery",
	}
	testing.expect(
		t,
		uiScriptResult(&command, false).text == command.text,
		"expected a result to say what was typed into an ordinary input",
	)
	hidden := uiScriptResult(&command, true)
	testing.expectf(
		t,
		hidden.ok && hidden.text == UI_SCRIPT_HIDDEN_TEXT,
		"expected a result not to say what was typed into a password input, got %v",
		hidden,
	)
}

// #136: hold-keys takes on or off.
@(test)
testUIScriptParsesHoldKeys :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	commands, errLine, err := uiScriptParse("hold-keys on\nhold-keys off")
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && errLine == 0 && len(commands) == 2, "expected both commands to parse")
	assert(
		commands[0].kind == .HoldKeys && commands[0].text == "on" && commands[1].text == "off",
		"expected hold-keys on and off",
	)
	for line in ([?]string{"hold-keys", "hold-keys maybe", "hold-keys on off"}) {
		_, _, lineErr := uiScriptParseLine(line, 1)
		testing.expectf(t, lineErr == "usage: hold-keys on|off", "%q: got %q", line, lineErr)
	}
}

@(test)
testUIScriptParsesClicksOnHeldButtonsAndTheClock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lines := []string {
		"clock hold",
		`click-now "Join"`,
		"clock advance 500",
		`click "Join"`,
		"click-id link-confirm",
		`right-click "Join"`,
		"clock run",
	}
	source := strings.join(lines, "\n", context.temp_allocator)
	commands, _, err := uiScriptParse(source)
	defer uiScriptDeleteCommands(&commands)
	assert(err == "" && len(commands) == len(lines), "expected every line to parse")
	kinds := []UIScriptCommandKind {
		.ClockHold,
		.ClickNow,
		.ClockAdvance,
		.Click,
		.ClickID,
		.RightClick,
		.ClockRun,
	}
	for kind, index in kinds {
		testing.expectf(t, commands[index].kind == kind, "%q: wrong command", lines[index])
	}
	assert(commands[1].text == "Join", "expected the text to click")
	assert(commands[2].timeoutMS == 500, "expected the milliseconds")
	// Only these two wait for a button that is held back.
	assert(commands[3].timeoutMS == UI_SCRIPT_DEFAULT_TIMEOUT_MS, "expected click to wait")
	assert(commands[4].timeoutMS == UI_SCRIPT_DEFAULT_TIMEOUT_MS, "expected click-id to wait")
	assert(commands[1].timeoutMS == 0, "expected click-now not to wait")
	result := uiScriptResult(&commands[2], false)
	assert(result.cmd == "clock" && result.text == "advance", "expected what the clock did")
	assert(result.ms == 500, "expected the milliseconds in the result")
}
