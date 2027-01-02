package client

// UI script mode: `client --ui-script FILE` opens the real window and drives it from a script,
// so an agent can click, type, press keys, wait for text, and capture screenshots without any
// OS-level input injection. Input travels the same path as real input: the interpreter runs on
// the UI thread between frames and pushes synthetic SDL events, which the loop in app.odin
// hands to ui.handleEvent. Lookups read the strings and widget rects the ui package records
// while automation is enabled (client/ui/automation.odin). Results leave as one JSON line per
// command on stdout, like the headless harness (headless.odin). See docs/testing-harness.md.

import "../common"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "ui"
import SDL "vendor:sdl3"

UI_SCRIPT_FLAG :: "--ui-script"
UI_SCRIPT_EXIT_OK :: 0
UI_SCRIPT_EXIT_USAGE :: 1
UI_SCRIPT_EXIT_FAILED :: 3
UI_SCRIPT_DEFAULT_TIMEOUT_MS :: 5000
UI_SCRIPT_MAX_COUNT :: 1000
// How far one scroll command may turn the wheel, in notches either way.
UI_SCRIPT_MAX_SCROLL_NOTCHES :: 100
UI_SCRIPT_SCROLL_USAGE ::
	"usage: scroll X Y N (N wheel notches, -100 to 100, positive scrolls down)"
UI_SCRIPT_SCROLL_UNTIL_USAGE ::
	"usage: scroll-until \"TEXT\" X Y N [TIMEOUT_MS] or scroll-until \"TEXT\" \"OVER\" N " +
	"[TIMEOUT_MS] (N notches per turn, -100 to 100)"
UI_SCRIPT_MAX_IDS :: 4
UI_SCRIPT_MAX_WINDOW_SIZE :: 16384
// Longest the loop sleeps while a script runs, so waits and timeouts are checked promptly.
UI_SCRIPT_TICK_MS :: 10
// Frames drawn after an input command before the next command runs: one applies the input,
// the next settles hover and press state (see ui.endFrame).
UI_SCRIPT_SETTLE_FRAMES :: 2
UI_SCRIPT_USAGE ::
	"usage: client --ui-script FILE [--name NAME] [--server HOST:PORT] [--config-dir DIR]\n" +
	"                           [--window WxH]\n" +
	"  --ui-script FILE       run the window from FILE (one command per line, # comments)\n" +
	"  --name NAME            display name (2 characters to 32 bytes); saved to the profile\n" +
	"  --server HOST:PORT     the profile's only server; saved to the profile\n" +
	"  --config-dir DIR       config root for this profile (like XDG_CONFIG_HOME)\n" +
	"  --window WxH           window size in window coordinates (default 1280x800)\n" +
	"Set SDL_VIDEO_DRIVER=offscreen to run without a display."

// ── Options ───────────────────────────────────────────────────────

UIScriptOptions :: struct {
	scriptPath:   string, // Borrowed from the argument list
	profile:      HeadlessOptions,
	windowWidth:  i32,
	windowHeight: i32,
}

uiScriptRequested :: proc(args: []string) -> bool {
	for arg in args {
		if arg == UI_SCRIPT_FLAG || strings.has_prefix(arg, UI_SCRIPT_FLAG + "=") {
			return true
		}
	}
	return false
}

// Parses WxH, e.g. 1280x800. Sizes below the window minimum are rejected because SDL would
// enlarge the window and screenshots would not have the asked-for size.
uiScriptParseWindowSize :: proc(value: string) -> (width, height: i32, ok: bool) {
	separator := strings.index_any(value, "xX")
	if separator <= 0 {
		return 0, 0, false
	}
	w, wOK := headlessParseNumber(value[:separator], UI_SCRIPT_MAX_WINDOW_SIZE)
	h, hOK := headlessParseNumber(value[separator + 1:], UI_SCRIPT_MAX_WINDOW_SIZE)
	if !wOK || !hOK || w < WINDOW_MIN_WIDTH || h < WINDOW_MIN_HEIGHT {
		return 0, 0, false
	}
	return i32(w), i32(h), true
}

// Takes --ui-script and --window, and hands every other argument to the headless option
// parser, so --name, --server and --config-dir behave exactly as in headless mode. Returns a
// static error message on failure.
uiScriptParseOptions :: proc(args: []string) -> (options: UIScriptOptions, err: string) {
	options.windowWidth = WINDOW_DEFAULT_WIDTH
	options.windowHeight = WINDOW_DEFAULT_HEIGHT
	shared := make([dynamic]string, 0, len(args), context.temp_allocator)
	for index := 0; index < len(args); index += 1 {
		arg := args[index]
		flag := arg
		value := ""
		hasValue := false
		if equals := strings.index_byte(arg, '='); equals > 0 && strings.has_prefix(arg, "--") {
			flag = arg[:equals]
			value = arg[equals + 1:]
			hasValue = true
		}
		switch flag {
		case UI_SCRIPT_FLAG, "--window":
		case HEADLESS_FLAG, "--connect-timeout":
			return {}, "--headless and --connect-timeout do not apply to --ui-script"
		case:
			append(&shared, arg)
			continue
		}
		if !hasValue {
			if index + 1 >= len(args) {
				return {}, "missing value for an option"
			}
			index += 1
			value = args[index]
		}
		if flag == UI_SCRIPT_FLAG {
			if len(value) == 0 {
				return {}, "--ui-script needs a script file"
			}
			options.scriptPath = value
		} else {
			width, height, ok := uiScriptParseWindowSize(value)
			if !ok {
				return {}, "--window must be WxH, at least 800x480 and at most 16384x16384"
			}
			options.windowWidth = width
			options.windowHeight = height
		}
	}
	if len(options.scriptPath) == 0 {
		return {}, "--ui-script needs a script file"
	}
	profile, profileErr := headlessParseOptions(shared[:])
	if len(profileErr) > 0 {
		return {}, profileErr
	}
	options.profile = profile
	return options, ""
}

// ── Script language ───────────────────────────────────────────────

UIScriptCommandKind :: enum u8 {
	Wait,
	WaitText,
	WaitCount,
	AssertText,
	Click,
	ClickAt,
	ClickID,
	Type,
	Key,
	Screenshot,
	Quit,
	RightClick,
	RightClickAt,
	RightClickID,
	WaitGone,
	Scroll,
	ScrollUntil,
	// Attachments (F4): native dialogs cannot be driven, so these answer them.
	AttachFile,
	SavePath,
	DropFile,
	// #76 M3: move the pointer without pressing (an edit history popover opens on hover).
	Hover,
	HoverAt,
	HoverID,
	// Video (#208): the source the next camera or screen start opens, like the harness's
	// video-source (pattern sources, so no real camera or screen is used), and a wait for a
	// widget (a stream's tile) to be drawn.
	VideoSource,
	// #226: the same for the sound of a shared screen. Never the computer's own.
	SoundSource,
	WaitID,
	// #136: keeps the server's answers to key fetches back, so that a direct conversation
	// stays at "Setting up encryption…" for as long as the script needs.
	HoldKeys,
	// #311: a click that does not wait until a button that appeared by itself is ready, and the
	// clock its delay goes by.
	ClickNow,
	ClockHold,
	ClockAdvance,
	ClockRun,
}

UI_SCRIPT_COMMAND_NAMES := [UIScriptCommandKind]string {
	.Wait         = "wait",
	.WaitText     = "wait-text",
	.WaitCount    = "wait-count",
	.AssertText   = "assert-text",
	.Click        = "click",
	.ClickAt      = "click",
	.ClickID      = "click-id",
	.Type         = "type",
	.Key          = "key",
	.Screenshot   = "screenshot",
	.Quit         = "quit",
	.RightClick   = "right-click",
	.RightClickAt = "right-click",
	.RightClickID = "right-click-id",
	.WaitGone     = "wait-gone",
	.Scroll       = "scroll",
	.ScrollUntil  = "scroll-until",
	.AttachFile   = "attach-file",
	.SavePath     = "save-path",
	.DropFile     = "drop-file",
	.Hover        = "hover",
	.HoverAt      = "hover",
	.HoverID      = "hover-id",
	.VideoSource  = "video-source",
	.SoundSource  = "sound-source",
	.WaitID       = "wait-id",
	.HoldKeys     = "hold-keys",
	.ClickNow     = "click-now",
	.ClockHold    = "clock",
	.ClockAdvance = "clock",
	.ClockRun     = "clock",
}

UIScriptKey :: struct {
	scancode: SDL.Scancode,
	key:      SDL.Keycode,
	mod:      SDL.Keymod,
}

UIScriptCommand :: struct {
	kind:      UIScriptCommandKind,
	line:      int, // 1-based line in the script file
	text:      string, // Owned: the TEXT, NAME, FILE or SPEC argument, or the key's name
	over:      string, // Owned: scroll-until's OVER, the drawn text the wheel turns over, or ""
	count:     int, // wait-count: how many times the text must be drawn; scroll: the notches
	// wait, clock advance: the duration; wait-text, wait-count, scroll-until, and click and
	// click-id on a button that is held back: the timeout
	timeoutMS: int,
	x, y:      f32, // click X Y, right-click X Y and scroll(-until) X Y N, in window coordinates
	ids:       [UI_SCRIPT_MAX_IDS]int, // click-id, right-click-id: the integers after the name
	idCount:   int,
	key:       UIScriptKey,
	// video-source: the stream kind.
	videoKind: common.VideoStreamKind,
}

uiScriptDeleteCommands :: proc(commands: ^[dynamic]UIScriptCommand) {
	for &command in commands {
		common.wipeAndDeleteString(&command.text)
		delete(command.over)
	}
	delete(commands^)
	commands^ = nil
}

UIScriptToken :: struct {
	text:   string, // Temp-allocated when quoted (escapes resolved), otherwise borrowed
	quoted: bool,
}

// Splits a line into words and "quoted strings". A quoted string may hold spaces and the
// escapes \" \\ \n \t. A # that starts a word outside quotes begins a comment.
uiScriptTokenize :: proc(line: string) -> (tokens: [dynamic]UIScriptToken, err: string) {
	tokens = make([dynamic]UIScriptToken, context.temp_allocator)
	index := 0
	for index < len(line) {
		c := line[index]
		if c == ' ' || c == '\t' || c == '\r' {
			index += 1
			continue
		}
		if c == '#' {
			break
		}
		if c != '"' {
			start := index
			for index < len(line) && line[index] != ' ' && line[index] != '\t' &&
			    line[index] != '\r' {
				if line[index] == '"' {
					return tokens, "a quote must start a word"
				}
				index += 1
			}
			append(&tokens, UIScriptToken{line[start:index], false})
			continue
		}

		builder := strings.builder_make(context.temp_allocator)
		index += 1
		closed := false
		for index < len(line) {
			c = line[index]
			index += 1
			if c == '"' {
				closed = true
				break
			}
			if c != '\\' {
				strings.write_byte(&builder, c)
				continue
			}
			if index >= len(line) {
				break
			}
			escaped := line[index]
			index += 1
			switch escaped {
			case '"', '\\':
				strings.write_byte(&builder, escaped)
			case 'n':
				strings.write_byte(&builder, '\n')
			case 't':
				strings.write_byte(&builder, '\t')
			case:
				return tokens, "unknown escape in a quoted string (use \\\" \\\\ \\n \\t)"
			}
		}
		if !closed {
			return tokens, "unterminated quoted string"
		}
		if index < len(line) && line[index] != ' ' && line[index] != '\t' && line[index] != '\r' {
			return tokens, "a closing quote must end a word"
		}
		append(&tokens, UIScriptToken{strings.to_string(builder), true})
	}
	return tokens, ""
}

@(private = "file")
uiScriptParseTimeout :: proc(tokens: []UIScriptToken, index: int) -> (int, bool) {
	if index >= len(tokens) {
		return UI_SCRIPT_DEFAULT_TIMEOUT_MS, true
	}
	if tokens[index].quoted {
		return 0, false
	}
	return headlessParseNumber(tokens[index].text, HEADLESS_MAX_WAIT_MS)
}

@(private = "file")
uiScriptParseCoordinate :: proc(token: UIScriptToken) -> (f32, bool) {
	if token.quoted {
		return 0, false
	}
	value, ok := strconv.parse_f32(token.text)
	return value, ok && value >= 0 && value <= UI_SCRIPT_MAX_WINDOW_SIZE
}

// Parses one script line. isCommand is false for blank and comment lines. command.text is
// allocated with context.allocator.
uiScriptParseLine :: proc(
	line: string,
	lineNumber: int,
) -> (
	command: UIScriptCommand,
	isCommand: bool,
	err: string,
) {
	tokens, tokenErr := uiScriptTokenize(line)
	if len(tokenErr) > 0 {
		return {}, false, tokenErr
	}
	if len(tokens) == 0 {
		return {}, false, ""
	}
	if tokens[0].quoted {
		return {}, false, "a line must start with a command name"
	}
	command.line = lineNumber
	args := tokens[1:]
	text, over := "", ""
	ok := true
	switch tokens[0].text {
	case "wait":
		command.kind = .Wait
		ok = len(args) == 1 && !args[0].quoted
		if ok {
			command.timeoutMS, ok = headlessParseNumber(args[0].text, HEADLESS_MAX_WAIT_MS)
		}
		if !ok {
			return {}, false, "usage: wait MS (at most 600000)"
		}
	case "wait-text", "assert-text":
		command.kind = tokens[0].text == "wait-text" ? .WaitText : .AssertText
		command.count = 1
		maxArgs := command.kind == .WaitText ? 2 : 1
		ok = len(args) >= 1 && len(args) <= maxArgs && len(args[0].text) > 0
		if ok && command.kind == .WaitText {
			command.timeoutMS, ok = uiScriptParseTimeout(args, 1)
		}
		if !ok {
			if command.kind == .AssertText {
				return {}, false, "usage: assert-text \"TEXT\""
			}
			return {}, false, "usage: wait-text \"TEXT\" [TIMEOUT_MS]"
		}
		text = args[0].text
	case "wait-gone":
		command.kind = .WaitGone
		ok = len(args) >= 1 && len(args) <= 2 && len(args[0].text) > 0
		if ok {
			command.timeoutMS, ok = uiScriptParseTimeout(args, 1)
		}
		if !ok {
			return {}, false, "usage: wait-gone \"TEXT\" [TIMEOUT_MS]"
		}
		text = args[0].text
	case "wait-count":
		command.kind = .WaitCount
		ok = len(args) >= 2 && len(args) <= 3 && !args[0].quoted && len(args[1].text) > 0
		if ok {
			command.count, ok = headlessParseNumber(args[0].text, UI_SCRIPT_MAX_COUNT)
			ok = ok && command.count > 0
		}
		if ok {
			command.timeoutMS, ok = uiScriptParseTimeout(args, 2)
		}
		if !ok {
			return {}, false, "usage: wait-count N \"TEXT\" [TIMEOUT_MS] (N from 1 to 1000)"
		}
		text = args[1].text
	case "click", "right-click", "hover":
		name := tokens[0].text
		switch len(args) {
		case 1:
			switch name {
			case "right-click":
				command.kind = .RightClick
			case "hover":
				command.kind = .Hover
			case:
				command.kind = .Click
				command.timeoutMS = UI_SCRIPT_DEFAULT_TIMEOUT_MS
			}
			ok = len(args[0].text) > 0
			text = args[0].text
		case 2:
			switch name {
			case "right-click":
				command.kind = .RightClickAt
			case "hover":
				command.kind = .HoverAt
			case:
				command.kind = .ClickAt
			}
			xOK, yOK: bool
			command.x, xOK = uiScriptParseCoordinate(args[0])
			command.y, yOK = uiScriptParseCoordinate(args[1])
			ok = xOK && yOK
		case:
			ok = false
		}
		if !ok {
			return {}, false, fmt.tprintf("usage: %s \"TEXT\" or %s X Y", name, name)
		}
	case "scroll":
		command.kind = .Scroll
		ok = len(args) == 3 && !args[2].quoted
		if ok {
			xOK, yOK, nOK: bool
			command.x, xOK = uiScriptParseCoordinate(args[0])
			command.y, yOK = uiScriptParseCoordinate(args[1])
			command.count, nOK = strconv.parse_int(args[2].text, 10)
			ok =
				xOK &&
				yOK &&
				nOK &&
				command.count != 0 &&
				abs(command.count) <= UI_SCRIPT_MAX_SCROLL_NOTCHES
		}
		if !ok {
			return {}, false, UI_SCRIPT_SCROLL_USAGE
		}
	case "scroll-until":
		// Turns the wheel N notches at a time until TEXT is drawn, and then until it is in the
		// middle of the view (uiScriptScrollTurn), for widgets whose place on a long screen
		// depends on how much the server lists above them.
		// OVER, always quoted, names a drawn text instead of a point, for a scroll area whose
		// own place is not known either (a popover next to a message).
		command.kind = .ScrollUntil
		overText := len(args) >= 2 && args[1].quoted
		// Where N is; TIMEOUT_MS may follow.
		last := overText ? 2 : 3
		ok = len(args) > last && len(args) <= last + 2 && len(args[0].text) > 0
		ok &&= !args[last].quoted
		if ok && overText {
			over = args[1].text
			ok = len(over) > 0
		} else if ok {
			xOK, yOK: bool
			command.x, xOK = uiScriptParseCoordinate(args[1])
			command.y, yOK = uiScriptParseCoordinate(args[2])
			ok = xOK && yOK
		}
		if ok {
			command.count, ok = strconv.parse_int(args[last].text, 10)
			ok &&= command.count != 0 && abs(command.count) <= UI_SCRIPT_MAX_SCROLL_NOTCHES
		}
		if ok {
			command.timeoutMS, ok = uiScriptParseTimeout(args, last + 1)
		}
		if !ok {
			return {}, false, UI_SCRIPT_SCROLL_UNTIL_USAGE
		}
		text = args[0].text
	case "click-id", "right-click-id", "hover-id":
		name := tokens[0].text
		switch name {
		case "right-click-id":
			command.kind = .RightClickID
		case "hover-id":
			command.kind = .HoverID
		case:
			command.kind = .ClickID
			command.timeoutMS = UI_SCRIPT_DEFAULT_TIMEOUT_MS
		}
		ok = len(args) >= 1 && len(args) <= 1 + UI_SCRIPT_MAX_IDS && len(args[0].text) > 0
		for index := 1; ok && index < len(args); index += 1 {
			value, valueOK := strconv.parse_int(args[index].text, 10)
			ok = valueOK && !args[index].quoted
			command.ids[command.idCount] = value
			command.idCount += 1
		}
		if !ok {
			return {}, false, fmt.tprintf(
				"usage: %s NAME [INTEGER...] (at most 4 integers)",
				name,
			)
		}
		text = args[0].text
	case "type":
		command.kind = .Type
		ok = len(args) == 1 && len(args[0].text) > 0 && strings.index_byte(args[0].text, 0) < 0
		if !ok {
			return {}, false, "usage: type \"TEXT\""
		}
		text = args[0].text
	case "key":
		command.kind = .Key
		ok = len(args) == 1 && !args[0].quoted
		if ok {
			command.key, ok = uiScriptParseKey(args[0].text)
		}
		if !ok {
			return {}, false, "usage: key [Shift+|Ctrl+|Alt+|Gui+]NAME (see the key table)"
		}
		text = args[0].text
	case "screenshot":
		command.kind = .Screenshot
		file := len(args) == 1 ? args[0].text : ""
		ok = len(file) > 4 && strings.equal_fold(file[len(file) - 4:], ".bmp")
		if !ok {
			return {}, false, "usage: screenshot FILE.bmp (screenshots are written as BMP)"
		}
		text = args[0].text
	case "attach-file", "save-path", "drop-file":
		// One path, quoted when it has spaces: a file to attach to the composer on screen as
		// if picked in the open dialog, the answer to the next Save…, or a file dropped on the
		// window (SDL_EVENT_DROP_FILE).
		switch tokens[0].text {
		case "attach-file":
			command.kind = .AttachFile
		case "save-path":
			command.kind = .SavePath
		case:
			command.kind = .DropFile
		}
		ok = len(args) == 1 && len(args[0].text) > 0 && strings.index_byte(args[0].text, 0) < 0
		if !ok {
			return {}, false, fmt.tprintf("usage: %s PATH", tokens[0].text)
		}
		text = args[0].text
	case "video-source":
		command.kind = .VideoSource
		ok = len(args) == 2 && !args[0].quoted
		if ok {
			command.videoKind, ok = headlessParseVideoKind(args[0].text)
		}
		if ok {
			_, ok = videoParseSourceSpec(args[1].text)
		}
		if !ok {
			return {}, false, "usage: video-source camera|screen SPEC (see the harness's specs)"
		}
		text = args[1].text
	case "sound-source":
		command.kind = .SoundSource
		ok = len(args) == 1 && len(args[0].text) > 0
		if ok {
			spec: SoundSourceSpec
			spec, ok = soundParseSourceSpec(args[0].text)
			ok &&= spec.kind != .System
		}
		if !ok {
			return {}, false, "usage: sound-source tone:HZ[:HZ][:AMP]|file:PATH|none"
		}
		text = args[0].text
	case "hold-keys":
		command.kind = .HoldKeys
		ok = len(args) == 1 && (args[0].text == "on" || args[0].text == "off")
		if !ok {
			return {}, false, "usage: hold-keys on|off"
		}
		text = args[0].text
	case "click-now":
		command.kind = .ClickNow
		if len(args) != 1 || len(args[0].text) == 0 {
			return {}, false, "usage: click-now \"TEXT\""
		}
		text = args[0].text
	case "clock":
		// The UI's clock only: the script's own waits and timeouts, the network and every
		// other timer go on.
		ok = len(args) > 0
		switch ok ? args[0].text : "" {
		case "hold":
			command.kind = .ClockHold
			ok = len(args) == 1
		case "run":
			command.kind = .ClockRun
			ok = len(args) == 1
		case "advance":
			command.kind = .ClockAdvance
			ok = len(args) == 2 && !args[1].quoted
			if ok {
				command.timeoutMS, ok = headlessParseNumber(args[1].text, HEADLESS_MAX_WAIT_MS)
			}
		case:
			ok = false
		}
		if !ok {
			return {}, false, "usage: clock hold, clock advance MS or clock run"
		}
		text = args[0].text
	case "wait-id":
		// wait-id TIMEOUT_MS NAME [INTEGER...]: the timeout first, since the IDs are integers.
		command.kind = .WaitID
		ok = len(args) >= 2 && len(args) <= 2 + UI_SCRIPT_MAX_IDS && !args[0].quoted
		if ok {
			command.timeoutMS, ok = headlessParseNumber(args[0].text, HEADLESS_MAX_WAIT_MS)
		}
		ok &&= len(args[1].text) > 0
		for index := 2; ok && index < len(args); index += 1 {
			value, valueOK := strconv.parse_int(args[index].text, 10)
			ok = valueOK && !args[index].quoted
			command.ids[command.idCount] = value
			command.idCount += 1
		}
		if !ok {
			return {}, false, "usage: wait-id TIMEOUT_MS NAME [INTEGER...] (at most 4 integers)"
		}
		text = args[1].text
	case "quit":
		command.kind = .Quit
		if len(args) != 0 {
			return {}, false, "usage: quit"
		}
	case:
		return {}, false, "unknown command"
	}
	command.text = strings.clone(text)
	command.over = strings.clone(over)
	return command, true, ""
}

// Parses a whole script. On error nothing is returned and errLine names the offending line.
uiScriptParse :: proc(
	source: string,
) -> (
	commands: [dynamic]UIScriptCommand,
	errLine: int,
	err: string,
) {
	remaining := source
	lineNumber := 0
	for line in strings.split_lines_iterator(&remaining) {
		lineNumber += 1
		command, isCommand, lineErr := uiScriptParseLine(line, lineNumber)
		if len(lineErr) > 0 {
			uiScriptDeleteCommands(&commands)
			return nil, lineNumber, lineErr
		}
		if isCommand {
			append(&commands, command)
		}
	}
	return commands, 0, ""
}

// ── Keys ──────────────────────────────────────────────────────────

UIScriptKeyName :: struct {
	name:     string,
	scancode: SDL.Scancode,
	key:      SDL.Keycode,
}

// The keys a script can press, matched without regard to case. Letters are here for
// shortcuts such as Ctrl+A; text is typed with `type`.
UI_SCRIPT_KEYS := [?]UIScriptKeyName {
	{"Return", .RETURN, SDL.K_RETURN},
	{"Enter", .RETURN, SDL.K_RETURN},
	{"Escape", .ESCAPE, SDL.K_ESCAPE},
	{"Tab", .TAB, SDL.K_TAB},
	{"Backspace", .BACKSPACE, SDL.K_BACKSPACE},
	{"Delete", .DELETE, SDL.K_DELETE},
	{"Space", .SPACE, SDL.K_SPACE},
	{"Up", .UP, SDL.K_UP},
	{"Down", .DOWN, SDL.K_DOWN},
	{"Left", .LEFT, SDL.K_LEFT},
	{"Right", .RIGHT, SDL.K_RIGHT},
	{"Home", .HOME, SDL.K_HOME},
	{"End", .END, SDL.K_END},
	{"PageUp", .PAGEUP, SDL.K_PAGEUP},
	{"PageDown", .PAGEDOWN, SDL.K_PAGEDOWN},
	{"Menu", .APPLICATION, SDL.K_APPLICATION},
	{"F10", .F10, SDL.K_F10},
	{"A", .A, SDL.K_A},
	{"C", .C, SDL.K_C},
	{"V", .V, SDL.K_V},
	{"X", .X, SDL.K_X},
}

UIScriptModifierName :: struct {
	name: string,
	mod:  SDL.Keymod,
}

UI_SCRIPT_MODIFIERS := [?]UIScriptModifierName {
	{"Shift", SDL.KMOD_LSHIFT},
	{"Ctrl", SDL.KMOD_LCTRL},
	{"Alt", SDL.KMOD_LALT},
	// The ui package reads the GUI (Command) key as Ctrl on macOS.
	{"Gui", SDL.KMOD_LGUI},
	{"Cmd", SDL.KMOD_LGUI},
}

// Parses a key name with optional modifiers, e.g. Return, Shift+Return or ctrl+a.
uiScriptParseKey :: proc(name: string) -> (key: UIScriptKey, ok: bool) {
	rest := name
	for {
		plus := strings.index_byte(rest, '+')
		if plus < 0 {
			break
		}
		modifier := rest[:plus]
		found := false
		for entry in UI_SCRIPT_MODIFIERS {
			if strings.equal_fold(entry.name, modifier) {
				key.mod += entry.mod
				found = true
				break
			}
		}
		if !found {
			return {}, false
		}
		rest = rest[plus + 1:]
	}
	for entry in UI_SCRIPT_KEYS {
		if strings.equal_fold(entry.name, rest) {
			key.scancode = entry.scancode
			key.key = entry.key
			return key, true
		}
	}
	return {}, false
}

// ── Interpreter ───────────────────────────────────────────────────

UIScriptResultJSON :: struct {
	ok:       bool,
	cmd:      string,
	line:     int,
	text:     string `json:"text,omitempty"`,
	name:     string `json:"name,omitempty"`,
	key:      string `json:"key,omitempty"`,
	file:     string `json:"file,omitempty"`,
	// Maybe, because omitempty leaves only nil unions out, never a zero number.
	x:        Maybe(f32) `json:"x,omitempty"`,
	y:        Maybe(f32) `json:"y,omitempty"`,
	ms:       Maybe(int) `json:"ms,omitempty"`,
	waitedMS: Maybe(int) `json:"waitedMS,omitempty"`,
	// How many frames the window has drawn since it opened.
	frame:    Maybe(u64) `json:"frame,omitempty"`,
	error:    string `json:"error,omitempty"`,
}

UIScriptDoneJSON :: struct {
	event:   string,
	failed:  int,
	skipped: int,
}

// Runs a parsed script against the window, one step per loop iteration. The script stops at
// the first failed command; the rest count as skipped.
UIScriptRunner :: struct {
	commands:         []UIScriptCommand, // Borrowed
	out:              io.Writer, // JSON lines only
	index:            int,
	commandStarted:   bool,
	commandStartMS:   u64,
	captureRequested: bool,
	// The next command waits until the UI has drawn this frame, so input already pushed has
	// been handled and its effects are on screen.
	settleUntilFrame: u64,
	// Text of the last pushed TEXT_INPUT event. SDL keeps only the pointer, so it lives until
	// the frames after the push have handled it.
	pendingText:      cstring,
	// The path of the last pushed DROP_FILE event, kept like pendingText.
	pendingDrop:      cstring,
	// Where attach-file and save-path answer the file dialogs (set by runApp; borrowed).
	dialogs:          ^FileDialogQueue,
	// The window's state during a step, for video-source, sound-source and hold-keys
	// (UIScriptRunner_step's; borrowed).
	state:            ^State,
	failed:           int,
	skipped:          int,
	finished:         bool,
	exitCode:         int,
}

UIScriptRunner_deinit :: proc(runner: ^UIScriptRunner) {
	uiScriptForgetPendingText(runner)
	delete(runner.pendingDrop)
	runner.pendingDrop = nil
}

@(private = "file")
uiScriptWriteJSON :: proc(runner: ^UIScriptRunner, value: any) {
	data, err := json.marshal(value)
	if err != nil {
		fmt.eprintln("[Error] Failed to encode JSON output:", err)
		return
	}
	defer delete(data)
	// One write per line, so a reader never sees half a line.
	line := make([]u8, len(data) + 1)
	defer delete(line)
	copy(line, data)
	line[len(data)] = '\n'
	_, _ = io.write(runner.out, line)
}

// Typed text may be a passphrase (#84), so it is wiped like one.
@(private = "file")
uiScriptForgetPendingText :: proc(runner: ^UIScriptRunner) {
	if runner.pendingText != nil {
		text := transmute([]u8)string(runner.pendingText)
		crypto.zero_explicit(raw_data(text), len(text))
	}
	delete(runner.pendingText)
	runner.pendingText = nil
}

// What a result says instead of the text a type command typed into a password input.
UI_SCRIPT_HIDDEN_TEXT :: "(hidden)"

// hideTyped leaves out what a type command types: it goes, or may go, into a password input.
uiScriptResult :: proc(command: ^UIScriptCommand, hideTyped: bool) -> UIScriptResultJSON {
	result := UIScriptResultJSON {
		ok   = true,
		cmd  = UI_SCRIPT_COMMAND_NAMES[command.kind],
		line = command.line,
	}
	switch command.kind {
	case .WaitText,
	     .WaitCount,
	     .WaitGone,
	     .AssertText,
	     .Click,
	     .ClickNow,
	     .RightClick,
	     .ScrollUntil,
	     .Hover:
		result.text = command.text
	case .Type:
		result.text = hideTyped ? UI_SCRIPT_HIDDEN_TEXT : command.text
	case .ClickID, .RightClickID, .HoverID, .WaitID:
		result.name = command.text
	case .VideoSource, .SoundSource, .HoldKeys, .ClockHold, .ClockRun:
		result.text = command.text
	case .ClockAdvance:
		result.text = command.text
		result.ms = command.timeoutMS
	case .Key:
		result.key = command.text
	case .Screenshot, .AttachFile, .SavePath, .DropFile:
		result.file = command.text
	case .Wait:
		result.ms = command.timeoutMS
	case .ClickAt, .RightClickAt, .Scroll, .Quit, .HoverAt:
	}
	return result
}

@(private = "file")
uiScriptFinish :: proc(runner: ^UIScriptRunner) {
	if runner.finished {
		return
	}
	runner.finished = true
	runner.exitCode = runner.failed > 0 ? UI_SCRIPT_EXIT_FAILED : UI_SCRIPT_EXIT_OK
	uiScriptWriteJSON(
		runner,
		UIScriptDoneJSON {
			event = "ui_script_done",
			failed = runner.failed,
			skipped = runner.skipped,
		},
	)
}

@(private = "file")
uiScriptAdvance :: proc(runner: ^UIScriptRunner, result: UIScriptResultJSON) {
	uiScriptWriteJSON(runner, result)
	runner.index += 1
	runner.commandStarted = false
	runner.captureRequested = false
}

@(private = "file")
uiScriptFail :: proc(runner: ^UIScriptRunner, result: UIScriptResultJSON, message: string) {
	result := result
	result.ok = false
	result.error = message
	uiScriptWriteJSON(runner, result)
	runner.failed += 1
	runner.skipped = len(runner.commands) - runner.index - 1
	runner.index = len(runner.commands)
	uiScriptFinish(runner)
}

// Ends a script that did not get to finish, e.g. because the window was closed.
UIScriptRunner_stop :: proc(runner: ^UIScriptRunner, message: string) {
	if runner.finished {
		return
	}
	if runner.index < len(runner.commands) {
		// The command did not run, so what it would have typed into is unknown.
		uiScriptFail(runner, uiScriptResult(&runner.commands[runner.index], true), message)
	} else {
		uiScriptFinish(runner)
	}
}

@(private = "file")
uiScriptPushEvent :: proc(event: ^SDL.Event) -> bool {
	if !SDL.PushEvent(event) {
		fmt.eprintln("[Error] SDL_PushEvent failed:", SDL.GetError())
		return false
	}
	return true
}

// Moves the pointer to p (window coordinates) and clicks a button there (the left one unless
// button says otherwise).
@(private = "file")
uiScriptPushClick :: proc(window: ^SDL.Window, p: ui.Vec2, button: u8 = SDL.BUTTON_LEFT) -> bool {
	windowID := SDL.GetWindowID(window)
	motion: SDL.Event
	motion.motion = SDL.MouseMotionEvent {
		type     = .MOUSE_MOTION,
		windowID = windowID,
		x        = p.x,
		y        = p.y,
	}
	press: SDL.Event
	press.button = SDL.MouseButtonEvent {
		type     = .MOUSE_BUTTON_DOWN,
		windowID = windowID,
		button   = button,
		down     = true,
		clicks   = 1,
		x        = p.x,
		y        = p.y,
	}
	release := press
	release.button.type = .MOUSE_BUTTON_UP
	release.button.down = false
	return uiScriptPushEvent(&motion) && uiScriptPushEvent(&press) && uiScriptPushEvent(&release)
}

// Moves the pointer to p without pressing anything (hover).
@(private = "file")
uiScriptPushMotion :: proc(window: ^SDL.Window, p: ui.Vec2) -> bool {
	motion: SDL.Event
	motion.motion = SDL.MouseMotionEvent {
		type     = .MOUSE_MOTION,
		windowID = SDL.GetWindowID(window),
		x        = p.x,
		y        = p.y,
	}
	return uiScriptPushEvent(&motion)
}

// Moves the pointer to p and turns the wheel by notches (positive scrolls the content down,
// which SDL reports as a negative y).
@(private = "file")
uiScriptPushWheel :: proc(window: ^SDL.Window, p: ui.Vec2, notches: int) -> bool {
	windowID := SDL.GetWindowID(window)
	motion: SDL.Event
	motion.motion = SDL.MouseMotionEvent {
		type     = .MOUSE_MOTION,
		windowID = windowID,
		x        = p.x,
		y        = p.y,
	}
	wheel: SDL.Event
	wheel.wheel = SDL.MouseWheelEvent {
		type      = .MOUSE_WHEEL,
		windowID  = windowID,
		y         = -f32(notches),
		integer_y = -i32(notches),
		direction = .NORMAL,
		mouse_x   = p.x,
		mouse_y   = p.y,
	}
	return uiScriptPushEvent(&motion) && uiScriptPushEvent(&wheel)
}

// The mouse button a click command presses.
@(private = "file")
uiScriptButton :: proc(kind: UIScriptCommandKind) -> u8 {
	#partial switch kind {
	case .RightClick, .RightClickAt, .RightClickID:
		return SDL.BUTTON_RIGHT
	}
	return SDL.BUTTON_LEFT
}

@(private = "file")
uiScriptPushKey :: proc(window: ^SDL.Window, key: UIScriptKey) -> bool {
	press: SDL.Event
	press.key = SDL.KeyboardEvent {
		type     = .KEY_DOWN,
		windowID = SDL.GetWindowID(window),
		scancode = key.scancode,
		key      = key.key,
		mod      = key.mod,
		down     = true,
	}
	release := press
	release.key.type = .KEY_UP
	release.key.down = false
	return uiScriptPushEvent(&press) && uiScriptPushEvent(&release)
}

@(private = "file")
uiScriptPushText :: proc(runner: ^UIScriptRunner, window: ^SDL.Window, text: string) -> bool {
	uiScriptForgetPendingText(runner)
	runner.pendingText = strings.clone_to_cstring(text)
	event: SDL.Event
	event.text = SDL.TextInputEvent {
		type     = .TEXT_INPUT,
		windowID = SDL.GetWindowID(window),
		text     = runner.pendingText,
	}
	return uiScriptPushEvent(&event)
}

// Drops path on the window as SDL does for a file dragged onto it.
@(private = "file")
uiScriptPushDrop :: proc(runner: ^UIScriptRunner, window: ^SDL.Window, path: string) -> bool {
	delete(runner.pendingDrop)
	runner.pendingDrop = strings.clone_to_cstring(path)
	event: SDL.Event
	event.drop = SDL.DropEvent {
		type     = .DROP_FILE,
		windowID = SDL.GetWindowID(window),
		data     = runner.pendingDrop,
	}
	return uiScriptPushEvent(&event)
}

// Converts a rect the ui recorded (render pixels) to the window coordinates of its centre.
@(private = "file")
uiScriptWindowPoint :: proc(ctx: ^ui.Context, r: ui.Rect) -> ui.Vec2 {
	density := ctx.pixelDensity > 0 ? ctx.pixelDensity : 1
	return ui.rectCentre(r) / density
}

// The next turn of scroll-until over area, in notches of the wheel, or done: its text is in the
// middle, or as near to it as the page goes. step is a notch in render pixels.
//
// A text is first seen at the view's edge, with the button under it or the line over it still
// out of view. Which of them depends on where the page stood and on when the server's list
// arrived, so what a script did next worked on one day and not on another. Brought to the middle,
// text has what is around it in view as well. At the page's end the search turns back: a list
// that arrives late may put text above what is in view by then.
uiScriptScrollTurn :: proc(
	automation: ^ui.Automation,
	command: ^UIScriptCommand,
	area: ui.ScrollArea,
	step: f32,
) -> (
	notches: int,
	done: bool,
) {
	text, found := ui.Automation_findTextInArea(automation, command.text, area.rect)
	if found {
		distance := ui.rectCentre(text).y - ui.rectCentre(area.rect).y
		distance = clamp(distance, -area.offset, area.maxOffset - area.offset)
		// Rounded down, so that it ends within a notch and never goes back and forth.
		limit := UI_SCRIPT_MAX_SCROLL_NOTCHES
		notches = clamp(int(distance / step), -limit, limit)
		return notches, notches == 0
	}
	if ui.Automation_countText(automation, command.text) > 0 {
		// Not in this area, so the wheel does not move it.
		return 0, true
	}
	if command.count > 0 ? area.offset >= area.maxOffset : area.offset <= 0 {
		command.count = -command.count
	}
	return command.count, false
}

// Whether a click on r has to wait: the button there appeared by itself a moment ago and is held
// back (ui/guard.odin), like for a user who sees it disabled. Fails the command, and returns true
// as well, when it has waited for too long.
@(private = "file")
uiScriptAwaitReady :: proc(
	runner: ^UIScriptRunner,
	ctx: ^ui.Context,
	result: UIScriptResultJSON,
	r: ui.Rect,
	elapsed: int,
) -> bool {
	if !ui.Automation_heldAt(ctx.automation, ui.rectCentre(r)) {
		return false
	}
	timeoutMS := runner.commands[runner.index].timeoutMS
	if elapsed >= timeoutMS {
		message := fmt.tprintf("timed out after %d ms: the button is held back", timeoutMS)
		uiScriptFail(runner, result, message)
	}
	return true
}

// Runs the current command as far as it can go without blocking. Called by the UI loop once
// per iteration, between frames; it never draws.
UIScriptRunner_step :: proc(
	runner: ^UIScriptRunner,
	ctx: ^ui.Context,
	window: ^SDL.Window,
	state: ^State = nil,
) {
	runner.state = state
	defer runner.state = nil
	// Whatever the script clicks or the profile remembers, it never opens the computer's own sound:
	// that is what no source means, and sound-source refuses `system`.
	if state != nil && len(state.video.local[.ScreenSound].spec) == 0 {
		_ = State_soundSetSourceSpec(state, "none")
	}
	if runner.finished {
		return
	}
	if ctx.frame < runner.settleUntilFrame {
		ui.requestFrame(ctx)
		return
	}
	uiScriptForgetPendingText(runner)
	if runner.pendingDrop != nil {
		delete(runner.pendingDrop)
		runner.pendingDrop = nil
	}
	if runner.index >= len(runner.commands) {
		uiScriptFinish(runner)
		return
	}

	command := &runner.commands[runner.index]
	now := u64(SDL.GetTicks())
	if !runner.commandStarted {
		runner.commandStarted = true
		runner.commandStartMS = now
	}
	elapsed := int(now - runner.commandStartMS)
	result := uiScriptResult(command, ui.hasPasswordFocus(ctx))
	result.frame = ctx.frame
	automation := ctx.automation
	pushed := false
	pushOK := true

	switch command.kind {
	case .Wait:
		if elapsed >= command.timeoutMS {
			uiScriptAdvance(runner, result)
		}
	case .WaitText, .WaitCount:
		drawn := ui.Automation_countText(automation, command.text)
		if drawn >= command.count {
			result.waitedMS = elapsed
			uiScriptAdvance(runner, result)
		} else if elapsed >= command.timeoutMS {
			uiScriptFail(
				runner,
				result,
				fmt.tprintf(
					"timed out after %d ms: drawn %d time(s), wanted %d",
					command.timeoutMS,
					drawn,
					command.count,
				),
			)
		}
	case .WaitGone:
		drawn := ui.Automation_countText(automation, command.text)
		if drawn == 0 {
			result.waitedMS = elapsed
			uiScriptAdvance(runner, result)
		} else if elapsed >= command.timeoutMS {
			uiScriptFail(
				runner,
				result,
				fmt.tprintf(
					"timed out after %d ms: still drawn %d time(s)",
					command.timeoutMS,
					drawn,
				),
			)
		}
	case .AssertText:
		if ui.Automation_countText(automation, command.text) > 0 {
			uiScriptAdvance(runner, result)
		} else {
			uiScriptFail(runner, result, "the text is not drawn in the current frame")
		}
	case .Click, .ClickNow, .RightClick:
		rect, found := ui.Automation_findText(automation, command.text)
		if !found {
			uiScriptFail(runner, result, "no drawn text equals TEXT in the current frame")
			return
		}
		if command.kind == .Click && uiScriptAwaitReady(runner, ctx, result, rect, elapsed) {
			return
		}
		point := uiScriptWindowPoint(ctx, rect)
		result.x, result.y = point.x, point.y
		pushOK = uiScriptPushClick(window, point, uiScriptButton(command.kind))
		pushed = true
	case .ClickID, .RightClickID:
		id := ui.idOf(command.text, ..command.ids[:command.idCount])
		rect, found := ui.Automation_findWidget(automation, id)
		if !found {
			uiScriptFail(runner, result, "no widget with that ID is on screen in the current frame")
			return
		}
		if command.kind == .ClickID && uiScriptAwaitReady(runner, ctx, result, rect, elapsed) {
			return
		}
		point := uiScriptWindowPoint(ctx, rect)
		result.x, result.y = point.x, point.y
		pushOK = uiScriptPushClick(window, point, uiScriptButton(command.kind))
		pushed = true
	case .Hover:
		rect, found := ui.Automation_findText(automation, command.text)
		if !found {
			uiScriptFail(runner, result, "no drawn text equals TEXT in the current frame")
			return
		}
		point := uiScriptWindowPoint(ctx, rect)
		result.x, result.y = point.x, point.y
		pushOK = uiScriptPushMotion(window, point)
		pushed = true
	case .HoverID:
		id := ui.idOf(command.text, ..command.ids[:command.idCount])
		rect, found := ui.Automation_findWidget(automation, id)
		if !found {
			uiScriptFail(runner, result, "no widget with that ID is on screen in the current frame")
			return
		}
		point := uiScriptWindowPoint(ctx, rect)
		result.x, result.y = point.x, point.y
		pushOK = uiScriptPushMotion(window, point)
		pushed = true
	case .HoverAt:
		result.x, result.y = command.x, command.y
		pushOK = uiScriptPushMotion(window, ui.Vec2{command.x, command.y})
		pushed = true
	case .ClickAt, .RightClickAt:
		result.x, result.y = command.x, command.y
		point := ui.Vec2{command.x, command.y}
		pushOK = uiScriptPushClick(window, point, uiScriptButton(command.kind))
		pushed = true
	case .Scroll:
		result.x, result.y = command.x, command.y
		pushOK = uiScriptPushWheel(window, ui.Vec2{command.x, command.y}, command.count)
		pushed = true
	case .ScrollUntil:
		point := ui.Vec2{command.x, command.y}
		overShown := true
		if len(command.over) > 0 {
			rect: ui.Rect
			rect, overShown = ui.Automation_findText(automation, command.over)
			point = uiScriptWindowPoint(ctx, rect)
		}
		if overShown {
			result.x, result.y = point.x, point.y
		}
		shown := ui.Automation_countText(automation, command.text) > 0
		notches, done := command.count, shown
		if len(command.over) == 0 {
			density := ctx.pixelDensity > 0 ? ctx.pixelDensity : 1
			area, found := ui.Automation_scrollAreaAt(
				automation,
				point * density,
				ctx.overlay.nextID,
				ctx.overlay.next,
			)
			if found {
				step := ui.dp(ctx, ui.SCROLL_WHEEL_STEP)
				notches, done = uiScriptScrollTurn(automation, command, area, step)
			}
		}
		if done || shown && elapsed >= command.timeoutMS {
			result.waitedMS = elapsed
			uiScriptAdvance(runner, result)
		} else if !overShown {
			uiScriptFail(runner, result, "no drawn text equals OVER in the current frame")
		} else if elapsed >= command.timeoutMS {
			uiScriptFail(
				runner,
				result,
				fmt.tprintf(
					"timed out after %d ms: the text never came into view",
					command.timeoutMS,
				),
			)
		} else if !uiScriptPushWheel(window, point, notches) {
			uiScriptFail(runner, result, "SDL could not queue the input event")
		} else {
			// The same command runs again once the turn is drawn and settled.
			runner.settleUntilFrame = ctx.frame + UI_SCRIPT_SETTLE_FRAMES
			ui.requestFrame(ctx)
		}
	case .Type:
		pushOK = uiScriptPushText(runner, window, command.text)
		pushed = true
	case .Key:
		pushOK = uiScriptPushKey(window, command.key)
		pushed = true
	case .Screenshot:
		if !runner.captureRequested {
			runner.captureRequested = true
			ui.requestCapture(ctx, command.text)
			return
		}
		status, message := ui.captureResult(ctx)
		#partial switch status {
		case .Done:
			uiScriptAdvance(runner, result)
		case .Failed:
			uiScriptFail(runner, result, fmt.tprintf("could not write the screenshot: %s", message))
		case:
			ui.requestFrame(ctx)
		}
	case .AttachFile, .SavePath:
		if runner.dialogs == nil {
			uiScriptFail(runner, result, "the window has no file dialog queue")
			return
		}
		if command.kind == .AttachFile {
			FileDialogQueue_pushPicked(runner.dialogs, command.text)
		} else {
			FileDialogQueue_setNextSavePath(runner.dialogs, command.text)
		}
		uiScriptAdvance(runner, result)
		// The loop takes the pick after this step; the next command sees its chip.
		runner.settleUntilFrame = ctx.frame + UI_SCRIPT_SETTLE_FRAMES
		ui.requestFrame(ctx)
	case .DropFile:
		pushOK = uiScriptPushDrop(runner, window, command.text)
		pushed = true
	case .VideoSource:
		if runner.state == nil {
			uiScriptFail(runner, result, "the window has no state")
			return
		}
		if !State_videoSetSourceSpec(runner.state, command.videoKind, command.text) {
			uiScriptFail(runner, result, "the video source spec does not parse")
			return
		}
		uiScriptAdvance(runner, result)
	case .SoundSource:
		if runner.state == nil {
			uiScriptFail(runner, result, "the window has no state")
			return
		}
		if !State_soundSetSourceSpec(runner.state, command.text) {
			uiScriptFail(runner, result, "the sound source spec does not parse")
			return
		}
		uiScriptAdvance(runner, result)
	case .HoldKeys:
		if runner.state == nil {
			uiScriptFail(runner, result, "the window has no state")
			return
		}
		State_holdUserKeys(runner.state, command.text == "on")
		uiScriptAdvance(runner, result)
		runner.settleUntilFrame = ctx.frame + UI_SCRIPT_SETTLE_FRAMES
		ui.requestFrame(ctx)
	case .ClockHold, .ClockAdvance, .ClockRun:
		#partial switch command.kind {
		case .ClockHold:
			ui.Automation_holdClock(automation)
		case .ClockRun:
			ui.Automation_runClock(automation)
		case:
			if !ui.Automation_advanceClock(automation, u64(command.timeoutMS)) {
				uiScriptFail(runner, result, "the clock runs: hold it first")
				return
			}
		}
		uiScriptAdvance(runner, result)
		runner.settleUntilFrame = ctx.frame + UI_SCRIPT_SETTLE_FRAMES
		ui.requestFrame(ctx)
	case .WaitID:
		id := ui.idOf(command.text, ..command.ids[:command.idCount])
		if _, found := ui.Automation_findWidget(automation, id); found {
			result.waitedMS = elapsed
			uiScriptAdvance(runner, result)
		} else if elapsed >= command.timeoutMS {
			uiScriptFail(
				runner,
				result,
				fmt.tprintf(
					"timed out after %d ms: no widget with that ID was drawn",
					command.timeoutMS,
				),
			)
		}
	case .Quit:
		uiScriptAdvance(runner, result)
		runner.skipped = len(runner.commands) - runner.index
		uiScriptFinish(runner)
	}

	if pushed {
		if !pushOK {
			uiScriptFail(runner, result, "SDL could not queue the input event")
			return
		}
		uiScriptAdvance(runner, result)
		runner.settleUntilFrame = ctx.frame + UI_SCRIPT_SETTLE_FRAMES
		ui.requestFrame(ctx)
	}
}

// ── Entry point ───────────────────────────────────────────────────

// Prepares the profile like the headless harness does: --name and --server are saved to it
// (uiScriptMain already applied --config-dir and took the profile lock). A profile without a
// name or server is allowed: the window then opens the first-run screen, which a script can
// fill in.
@(private = "file")
uiScriptPrepareProfile :: proc(runner: ^UIScriptRunner, options: HeadlessOptions) -> bool {
	config, configErr := loadConfig()
	defer Config_deinit(&config)
	defer ConfigError_deinit(&configErr)
	if configErr.kind != .None {
		uiScriptWriteJSON(
			runner,
			UIScriptResultJSON{ok = false, cmd = "start", error = ConfigError_text(configErr)},
		)
		return false
	}
	if _, hasKeys := Config_deviceKey(config); !hasKeys || len(config.public_key) == 0 {
		fmt.eprintln("[Error] Could not load or create the client config and identity key")
		return false
	}
	if headlessApplyOptions(&config, options) {
		saveConfig(config)
	}
	return true
}

uiScriptMain :: proc(args: []string) -> int {
	// stdout carries only JSON lines; route the client's diagnostics to stderr.
	jsonOut := os.stdout
	os.stdout = os.stderr
	defer os.stdout = jsonOut

	options, optionsErr := uiScriptParseOptions(args)
	if len(optionsErr) > 0 {
		fmt.eprintln("[Error]", optionsErr)
		fmt.eprintln(UI_SCRIPT_USAGE)
		return UI_SCRIPT_EXIT_USAGE
	}
	source, readErr := os.read_entire_file_from_path(options.scriptPath, context.allocator)
	if readErr != nil {
		fmt.eprintln("[Error] Cannot read the script", options.scriptPath, readErr)
		return UI_SCRIPT_EXIT_USAGE
	}
	commands, errLine, parseErr := uiScriptParse(string(source))
	// The script's typed text may hold a passphrase.
	common.wipeAndDeleteBytes(&source)
	defer uiScriptDeleteCommands(&commands)

	runner := UIScriptRunner {
		commands = commands[:],
		out      = os.to_writer(jsonOut),
	}
	defer UIScriptRunner_deinit(&runner)
	if len(parseErr) > 0 {
		// Nothing runs when any line is bad, so a typo cannot leave half a scenario done.
		uiScriptWriteJSON(
			&runner,
			UIScriptResultJSON {
				ok = false,
				cmd = "parse",
				line = errLine,
				error = parseErr,
			},
		)
		return UI_SCRIPT_EXIT_USAGE
	}
	if len(options.profile.configDir) > 0 && !headlessUseConfigDir(options.profile.configDir) {
		return UI_SCRIPT_EXIT_USAGE
	}
	// One client per profile (#81), before anything reads or writes it.
	#partial switch result := profileLockTakeForProcess(); result {
	case .InUse, .NotAllowed:
		err := profileLockError(result)
		defer ConfigError_deinit(&err)
		uiScriptWriteJSON(
			&runner,
			UIScriptResultJSON{ok = false, cmd = "start", error = ConfigError_text(err)},
		)
		return UI_SCRIPT_EXIT_USAGE
	case .AlreadyRunning:
		uiScriptWriteJSON(
			&runner,
			UIScriptResultJSON{ok = false, cmd = "start", error = PROFILE_LOCK_HELD_MESSAGE},
		)
		return UI_SCRIPT_EXIT_USAGE
	}
	if !uiScriptPrepareProfile(&runner, options.profile) {
		return UI_SCRIPT_EXIT_USAGE
	}
	appOptions := AppOptions {
		script       = &runner,
		windowWidth  = options.windowWidth,
		windowHeight = options.windowHeight,
	}
	if !runApp(appOptions) {
		return UI_SCRIPT_EXIT_USAGE
	}
	return runner.exitCode
}
