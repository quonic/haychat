package ui

import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "../../common"
import "../bidi"
import "../systemfont/testfont"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Texts with letters from right to left (#333), with a font whose characters are all of one width:
// a line is a row of cells, and the test says for itself which character is in which.

@(private = "file")
INTER :: #load("../assets/fonts/InterVariable.ttf")
@(private = "file")
CELL :: 10
// Of a cell's width the ink is all but this at each side.
@(private = "file")
SIDE :: 2

@(private = "file")
TWEMOJI :: #load("../assets/fonts/Twemoji-Mozilla.ttf")

@(private = "file")
BothWays_init :: proc(test: ^FontsTest) {
	FontsTest_init(test, enable = false, more = {'א', 'ב', 'ג', 'ד', 'ה', 'ש', 'ع', 'س', '٣'})
}

// A line of a text: which characters are in its cells from left to right, by their place in chars.
@(private = "file")
CellLine :: struct {
	first, end, next: int, // Characters: those that are drawn, and where the next line begins
	left:             int, // The cell of the first one from the left
	order:            []int,
	base:             u8,
}

@(private = "file")
Cells :: struct {
	chars:   []rune,
	offsets: []int, // Of each character, and the text's length
	levels:  []u8,
	lines:   []CellLine,
}

// Lines end where they would if every letter were a Latin one. Each character has a level, and L2
// goes over the characters of a line, not over runs.
@(private = "file")
cellsOf :: proc(ctx: ^Context, str: string, width: int, fillsWidth: bool) -> (cells: Cells) {
	allocator := context.allocator // Of what textGet keeps
	context.allocator = context.temp_allocator
	cells.chars = utf8.string_to_runes(str)
	count := len(cells.chars)
	offsets := make([dynamic]int)
	latin := strings.builder_make()
	for char, offset in str {
		append(&offsets, offset)
		strings.write_byte(&latin, char == ' ' || char == '\n' ? u8(char) : 'x')
	}
	append(&offsets, len(str))
	cells.offsets = offsets[:]

	cells.levels = make([]u8, count)
	bases := make([]u8, count + 1)
	start := 0
	for index in 0 ..= count {
		if index < count && cells.chars[index] != '\n' {
			continue
		}
		runs, base := bidi.paragraphRuns(str[offsets[start]:offsets[index]])
		for run in runs {
			for &level, char in cells.levels[start:index] {
				at := offsets[start + char] - offsets[start]
				level = at >= run.start && at < run.end ? run.level : level
			}
		}
		for &entry in bases[start:index + 1] {
			entry = base
		}
		start = index + 1
	}

	context.allocator = allocator
	text := textGet(ctx, 99, .Regular, strings.to_string(latin), f32(width * CELL))
	pieces := textPieces(ctx, text.entry)
	context.allocator = context.temp_allocator
	lines := make([dynamic]CellLine)
	widest := 0
	for piece, index in pieces {
		line := CellLine {
			first = int(piece.start),
			end   = int(piece.end),
			next  = textPieceNext(text.entry, index),
			base  = bases[piece.start],
		}
		line.order = make([]int, line.end - line.first)
		bidi.visualOrder(cells.levels[line.first:line.end], line.order)
		widest = max(widest, len(line.order))
		append(&lines, line)
	}
	for &line in lines {
		if line.base == 1 {
			line.left = (fillsWidth && width > 0 ? width : widest) - len(line.order)
		}
	}
	cells.lines = lines[:]
	return
}

// The characters of the lines as they are seen, a line for each.
@(private = "file")
seen :: proc(cells: Cells) -> string {
	result := strings.builder_make(context.temp_allocator)
	for line, index in cells.lines {
		if index > 0 {
			strings.write_byte(&result, '\n')
		}
		for _ in 0 ..< line.left {
			strings.write_byte(&result, '_')
		}
		for place in line.order {
			strings.write_rune(&result, cells.chars[line.first + place])
		}
	}
	return strings.to_string(result)
}

@(private = "file")
BothWaysCase :: struct {
	str:   string,
	width: int, // Letters that fit on a line; 0: any
	seen:  string, // As seen; "_": nothing
	field: string, // In a field, where that is another
}

// What is on the screen, by hand. Editors show these lines backwards or not, so the letters are
// numbered: a is 1 and א (alef) is 1, b and ב (bet) are 2.
@(test)
testBothWaysAreSeenInOrder :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)

	cases := [?]BothWaysCase {
		{"a \u05d0\u05d1 b", 0, "a \u05d1\u05d0 b", ""},
		{"\u05d0\u05d1 12 \u05d2", 0, "\u05d2 12 \u05d1\u05d0", ""},
		{"\u05d0\u05d1 ab 12", 0, "ab 12 \u05d1\u05d0", ""},
		{"a (\u05d0\u05d1) 12", 0, "a (\u05d1\u05d0) 12", ""},
		{"\u05d0\u05d1!", 0, "!\u05d1\u05d0", ""},
		{"\u05d0  \u05d1", 0, "\u05d1  \u05d0", ""},
		{"\u05d0  1  \u05d1", 0, "\u05d1  1  \u05d0", ""},
		{"\u05d0\u05d1 ", 0, "\u05d1\u05d0", ""},
		// Lines from right to left end at the right: of the longest line, in a field of the field.
		{"\u05d0\u05d1 \u05d2", 3, "\u05d1\u05d0\n_\u05d2", "_\u05d1\u05d0\n__\u05d2"},
		{"abc\n\u05d0", 5, "abc\n__\u05d0", "abc\n____\u05d0"},
		{"\u05d0\u05d1\u05d2\nab", 5, "\u05d2\u05d1\u05d0\nab", "__\u05d2\u05d1\u05d0\nab"},
		{"\u05d0\n\n1", 5, "\u05d0\n\n1", "____\u05d0\n\n1"},
		// A line's end cuts a run: what comes first is on the first line.
		{"a \u05d0\u05d1 \u05d2\u05d3", 4, "a \u05d1\u05d0\n\u05d3\u05d2", ""},
		{"\u05d0 ab cd", 4, "ab \u05d0\n__cd", ""},
	}
	for entry in cases {
		for inField in ([?]bool{false, true}) {
			cells := cellsOf(&test.ctx, entry.str, entry.width, inField)
			want := inField && len(entry.field) > 0 ? entry.field : entry.seen
			if inField && entry.width > 0 && len(entry.field) == 0 {
				continue
			}
			testing.expectf(t, seen(cells) == want, "%q: %q, not %q", entry.str, seen(cells), want)
			expectCells(t, &test, entry.str, entry.width, inField, cells)
		}
	}
	free_all(context.temp_allocator)
}

// Any text: what is drawn in each cell, where the caret stands before each character, what a click
// on every pixel reaches and what a selection covers.
@(test)
testBothWaysAreWhereTheirCellsAre :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)

	parts := [?]string {
		"a", "b", "ab", "א", "ב", "אב", "גדה", "ע", "س", "1", "23", "٣", "-", ".", ",", "(", ")",
		"!", " ", " ", " ", " ", "  ", "\n", "\n",
	}
	both: int
	for _ in 0 ..< 600 {
		str := strings.builder_make(context.temp_allocator)
		count := rand.int_range(1, 20)
		for _ in 0 ..< count {
			strings.write_string(&str, rand.choice(parts[:]))
		}
		text := strings.to_string(str)
		width := rand.int_range(0, 14)
		fillsWidth := rand.int_max(2) == 0
		cells := cellsOf(&test.ctx, text, width, fillsWidth)
		expectCells(t, &test, text, width, fillsWidth, cells)
		both += int(bidi.hasRightToLeft(text))
		free_all(context.temp_allocator)
	}
	testing.expectf(t, both > 300, "expected most texts to go both ways, got %d", both)
}

@(private = "file")
expectCells :: proc(
	t: ^testing.T,
	test: ^FontsTest,
	str: string,
	width: int,
	fillsWidth: bool,
	cells: Cells,
	loc := #caller_location,
) {
	ctx := &test.ctx
	wrapW := f32(width * CELL)
	text := textGet(ctx, 1, .Regular, str, wrapW, fillsWidth = fillsWidth)
	name := fmt.tprintf("%q in %d, in a field: %v", str, width, fillsWidth)
	pieces := textPieces(ctx, text.entry)
	lines := int(pieces[len(pieces) - 1].line) + 1
	if !testing.expectf(t, lines == len(cells.lines), "%s: %d lines", name, lines, loc = loc) {
		return
	}
	// Some bytes to select
	lo := rand.int_max(len(cells.chars))
	hi := rand.int_range(lo, len(cells.chars)) + 1
	lit := frameOf(test, text, 0, 0)
	selected := frameOf(test, text, cells.offsets[lo], cells.offsets[hi])

	for line, number in cells.lines {
		y := f32(number) * text.entry.layout.lineSkip + lineHeight(ctx) / 2
		if y > 190 {
			break // Below the surface
		}
		last := line.first
		for place, cell in line.order {
			char := line.first + place
			left := (line.left + cell) * CELL
			middle := f32(left + CELL / 2)
			goesLeft := cells.levels[char] & 1 != 0
			isLit := lit[int(y) * 700 + int(middle)].r > 0
			testing.expectf(
				t,
				isLit == (cells.chars[char] != ' '),
				"%s: line %d, cell %d is lit: %v",
				name,
				number,
				cell,
				isLit,
				loc = loc,
			)
			isSelected := selected[int(y) * 700 + int(middle)].b > 0
			testing.expectf(
				t,
				isSelected == (char >= lo && char < hi),
				"%s: characters %d to %d are selected, and %d is: %v",
				name,
				lo,
				hi,
				char,
				isSelected,
				loc = loc,
			)
			begins, ends := f32(left), f32(left + CELL)
			if goesLeft {
				begins, ends = ends, begins
			}
			expectCaret(t, ctx, text, cells.offsets[char], begins, number, name, loc)
			if char == line.end - 1 {
				// Behind the last one, also behind the spaces that are not drawn. Where a word is
				// cut, that place is the next line's.
				isLast := number == len(cells.lines) - 1
				for offset in cells.offsets[line.end:line.next + int(isLast)] {
					expectCaret(t, ctx, text, offset, ends, number, name, loc)
				}
			}
			for x in left + 1 ..< left + CELL {
				// Clicks on other texts are SDL3_ttf's (testLinesAreThoseOfSDL).
				if abs(f32(x) - middle) < 2 || !text.entry.bothWays {
					continue
				}
				after := (f32(x) > middle) != goesLeft ? 1 : 0
				offset := textOffsetAtPoint(ctx, text, {f32(x), y})
				testing.expectf(
					t,
					offset == cells.offsets[char + after],
					"%s: a click at %d of line %d is at byte %d, not %d",
					name,
					x,
					number,
					offset,
					cells.offsets[char + after],
					loc = loc,
				)
			}
			last = char
		}
		if len(line.order) > 0 {
			// Beside the line
			left, right := f32(line.left * CELL), f32((line.left + len(line.order)) * CELL)
			start, end := cells.offsets[line.first], cells.offsets[line.next]
			beforeLine, behindLine := left - 3, right + 3
			if line.base == 1 {
				beforeLine, behindLine = behindLine, beforeLine
			}
			newline := str[end - 1] == '\n'
			end -= int(newline)
			testing.expect_value(t, textOffsetAtPoint(ctx, text, {beforeLine, y}), start, loc)
			offset, atLineEnd := textOffsetAtPoint(ctx, text, {behindLine, y})
			testing.expect_value(t, offset, end, loc)
			// Its caret stays on that line, where the next one begins at the same byte.
			testing.expect_value(t, atLineEnd, !newline && number < len(cells.lines) - 1, loc)
			caret := caretRect(ctx, text, offset, atLineEnd)
			testing.expect(t, abs(caret.y + caret.h / 2 - y) < caret.h / 2, loc = loc)
		}
	}
}

// The first line's height of a frame with a text, in red, and its bytes from lo to hi on blue.
@(private = "file")
frameOf :: proc(test: ^FontsTest, text: Text, lo, hi: int) -> [][4]u8 {
	ctx := &test.ctx
	beginFrame(ctx)
	fillRect(ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
	if lo < hi {
		fillTextRange(ctx, text, {}, lo, hi, {0, 0, 255, 255})
	} else {
		drawText(ctx, text, {}, {255, 0, 0, 255})
	}
	endFrame(ctx)
	return FontsTest_pixels(test, 0, 0, 700, 200)
}

@(private = "file")
expectCaret :: proc(
	t: ^testing.T,
	ctx: ^Context,
	text: Text,
	offset: int,
	x: f32,
	line: int,
	name: string,
	loc := #caller_location,
) {
	caret := caretRect(ctx, text, offset)
	inside := text.entry.wrapW == 0 || !text.entry.bothWays
	inside ||= caret.x >= 0 && caret.x + caret.w <= f32(text.entry.wrapW)
	testing.expectf(
		t,
		abs(caret.x - x) <= SIDE && caret.y == f32(line) * text.entry.layout.lineSkip && inside,
		"%s: the caret at byte %d is at %v, not at %v on line %d",
		name,
		offset,
		caret,
		x,
		line,
		loc = loc,
	)
}

// Left goes forward in a paragraph from right to left. One press moves by one character, whatever
// way it goes, so the caret gets from one end to the other and back.
@(test)
testArrowsGoThroughBothWays :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)

	Case :: struct {
		str:     string,
		forward: SDL.Keycode,
	}
	cases := [?]Case {
		{"ab 12", SDL.K_RIGHT},
		{"ab אב 12", SDL.K_RIGHT},
		{"אב גד", SDL.K_LEFT},
		{"אב ab 12 (גד) ", SDL.K_LEFT},
	}
	for entry in cases {
		buf := make([dynamic]u8, context.temp_allocator)
		append(&buf, entry.str)
		back: SDL.Keycode = entry.forward == SDL.K_LEFT ? SDL.K_RIGHT : SDL.K_LEFT
		inputFrame(&test, &buf, SDL.K_HOME)
		testing.expect_value(t, test.ctx.edit.caret, 0)
		for _, offset in entry.str {
			testing.expectf(
				t,
				test.ctx.edit.caret == offset,
				"%q: the caret is at %d on its way through %d",
				entry.str,
				test.ctx.edit.caret,
				offset,
			)
			inputFrame(&test, &buf, entry.forward)
		}
		testing.expect_value(t, test.ctx.edit.caret, len(entry.str))
		#reverse for _, offset in entry.str {
			inputFrame(&test, &buf, back)
			testing.expect_value(t, test.ctx.edit.caret, offset)
		}
	}

	// By words, and with Shift, by the same rule. Home and End are the line's in either.
	FIRST :: "אב גד"
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, FIRST + "\nהא")
	inputFrame(&test, &buf, SDL.K_HOME, SDL.KMOD_CTRL)
	inputFrame(&test, &buf, SDL.K_LEFT, SDL.KMOD_CTRL | SDL.KMOD_SHIFT)
	lo, hi := TextEdit_selectionRange(test.ctx.edit)
	testing.expectf(t, lo == 0 && hi >= 4, "expected a word selected, got %d to %d", lo, hi)
	inputFrame(&test, &buf, SDL.K_END)
	testing.expect_value(t, test.ctx.edit.caret, len(FIRST))
	inputFrame(&test, &buf, SDL.K_HOME)
	testing.expect_value(t, test.ctx.edit.caret, 0)
	inputFrame(&test, &buf, SDL.K_DOWN)
	testing.expect_value(t, test.ctx.edit.caret, len(FIRST) + 1)
	inputFrame(&test, &buf, SDL.K_UP)
	testing.expect_value(t, test.ctx.edit.caret, 0)

	// Where the next paragraph goes the other way, a held key turns back, as in Qt's fields.
	clear(&buf)
	append(&buf, "אב\nab")
	for offset in ([?]int{2, 4, 5, 4, 5}) {
		inputFrame(&test, &buf, SDL.K_LEFT)
		testing.expect_value(t, test.ctx.edit.caret, offset)
	}
}

// Marks higher than the font's letters take room above the first line, which is none of its own:
// neither for the mouse nor for the keys that go from line to line.
@(test)
testHighMarksPushTheLinesDown :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	HIGH :: "אe\u0301\u0302\u0303\u0304\u0306"
	text := textGet(ctx, 0, .Regular, HIGH + "\nאb", 0, .Message)
	top, lineSkip := text.entry.layout.top, text.entry.layout.lineSkip
	testing.expectf(t, top > 2, "expected marks above the line, got %v", top)
	for y, line in ([?]f32{top + lineSkip - 1, top + lineSkip + 1}) {
		offset := textOffsetAtPoint(ctx, text, {1000, y})
		testing.expectf(t, (offset > len(HIGH)) == (line == 1), "at %v: byte %d", y, offset)
	}

	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, HIGH + "\nאb")
	inputFrame(&test, &buf, SDL.K_HOME, SDL.KMOD_CTRL)
	for offset in ([?]int{len(HIGH) + 1, len(buf), len(buf)}) {
		inputFrame(&test, &buf, SDL.K_DOWN)
		testing.expect_value(t, test.ctx.edit.caret, offset)
	}
	inputFrame(&test, &buf, SDL.K_HOME)
	for _ in 0 ..< 2 {
		inputFrame(&test, &buf, SDL.K_UP)
		testing.expect_value(t, test.ctx.edit.caret, 0)
	}

	// Nor has the last line another one below it because marks hang out of it.
	deep := make([dynamic]u8, context.temp_allocator)
	append(&deep, "אg\u0323\u0323\u0323b")
	inputFrame(&test, &deep, SDL.K_HOME)
	inputFrame(&test, &deep, SDL.K_DOWN)
	testing.expect_value(t, test.ctx.edit.caret, len(deep))
}

// Up and Down always get on: also where one character is on both lines, here a line break with a
// joiner behind it, and people that are one character, but have no picture in common and are wider
// together than the field.
@(test)
testUpAndDownPassLongCharacters :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)
	edit := &test.ctx.edit

	MEN :: "👨‍👨‍👨‍👨"
	for str in ([?]string{"א\r\n\u200dב", "a\r\n\u200db", "a" + MEN + "b", "א" + MEN + "\nב"}) {
		buf := make([dynamic]u8, context.temp_allocator)
		append(&buf, str)
		for width in ([?]f32{30, 50, 200}) {
			inputFrame(&test, &buf, SDL.K_HOME, SDL.KMOD_CTRL, width)
			for start := 0; start <= len(str); start = nextGraphemeBoundary(str, start) {
				for key in ([?]SDL.Keycode{SDL.K_DOWN, SDL.K_UP}) {
					edit^ = TextEditState_at(start)
					inputFrame(&test, &buf, key, width = width)
					isOn := key == SDL.K_DOWN ? edit.caret > start : edit.caret < start
					isOn ||= start == (key == SDL.K_DOWN ? len(str) : 0)
					isWhole := prevGraphemeBoundary(str, edit.caret + 1) == edit.caret
					isWhole ||= edit.caret == len(str)
					testing.expectf(
						t,
						isOn && isWhole,
						"%q in %v: %v from %d to %d",
						str,
						width,
						key == SDL.K_DOWN ? "down" : "up",
						start,
						edit.caret,
					)
				}
				if start == len(str) {
					break
				}
			}
		}
	}
}

@(private = "file")
INPUT :: ID(7)
@(private = "file")
INPUT_RECT :: Rect{0, 0, 200, 100}

// A frame of a field that has the focus, with one key pressed or none (0).
@(private = "file")
inputFrame :: proc(
	test: ^FontsTest,
	buf: ^[dynamic]u8,
	key: SDL.Keycode = 0,
	mod: SDL.Keymod = {},
	width: f32 = 0, // Of the text, else INPUT_RECT's
) {
	ctx := &test.ctx
	rect := INPUT_RECT
	if width > 0 {
		rect.w = width + 2 * textInputPadding(ctx).x
	}
	beginFrame(ctx)
	if ctx.focus != INPUT {
		focusTextInput(ctx, INPUT)
	}
	clear(&ctx.input.events) // As the client does before it takes the next ones.
	if key != 0 {
		append(&ctx.input.events, KeyPress{key = key, mod = mod})
	}
	_ = textInput(ctx, INPUT, rect, buf)
	endFrame(ctx)
}

// A field's text begins at the right, and what an input method composes has a line under it that
// is as wide as its letters, also where these are in two places.
@(test)
testFieldsShowWhatIsComposed :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx
	ctx.theme.fg = {255, 255, 255, 255}
	ctx.theme.surface = {0, 0, 0, 255}
	padding := textInputPadding(ctx)
	right := int(INPUT_RECT.w - padding.x)

	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, "אב")
	inputFrame(&test, &buf)
	ctx.preedit = strings.clone("ab")
	inputFrame(&test, &buf)
	// The cells from the right: א, ב, b, a.
	underline := int(padding.y + f32(TTF_height(ctx))) - 1
	pixels := FontsTest_pixels(&test, 0, 0, 200, 100)
	for x in right - 6 * CELL ..< right {
		lit := pixels[underline * 200 + x].r > 128
		cell := (right - 1 - x) / CELL
		above := pixels[(underline - 1) * 200 + x].r > 128 // Only the caret is as high.
		testing.expectf(t, !above || x == right - 2 * CELL, "a thick line at %d", x)
		// The caret stands behind what is composed.
		if x % CELL == right % CELL && !lit {
			continue
		}
		isUnder := cell == 2 || cell == 3
		isCaret := lit && abs(x - (right - 2 * CELL)) <= 1
		testing.expectf(t, lit == isUnder || isCaret, "at %d, cell %d: %v", x, cell, lit)
	}
}

// The font's height, which a line's boxes have.
@(private = "file")
TTF_height :: proc(ctx: ^Context) -> int {
	text := textGet(ctx, 0, .Regular, "a")
	return int(caretRect(ctx, text, 0).h)
}

// A sentence with a name in an isolate, a file's name and an emoji: the characters that are not
// drawn take no cell, and the picture two.
@(test)
testIsolatesAndEmojiKeepTheirPlace :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	// The font has pictures of the two characters, which are never drawn.
	more := [?]rune{'א', 'ב', '\u2068', '\u2069'}
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, more = more[:])
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	// "אב (5)" would show the number on the name's other side.
	name := common.nameInText("אב")
	text := FontsTest_frameWrapped(&test, fmt.tprintf("%s (5)", name), 0)
	alone := caretRect(ctx, text, len(name)).x
	testing.expectf(t, abs(alone - 2 * CELL) <= SIDE, "expected the name first, got %v", alone)
	five := caretRect(ctx, text, len(name) + len(" (5")).x
	testing.expectf(t, abs(five - 5 * CELL) <= SIDE, "expected the 5 behind it, got %v", five)

	// Everything is where it is without them.
	plain := [?]string{"a", "אב", "b(5)b ", "בא", "b"}
	isolated := plain
	isolated[1], isolated[3] = common.nameInText(plain[1]), common.nameInText(plain[3])
	places: [2][len(plain)]f32
	for parts, index in ([?][]string{plain[:], isolated[:]}) {
		str := strings.concatenate(parts, context.temp_allocator)
		text = textGet(ctx, 0, .Regular, str, 0, .Message)
		at: int
		for part, number in parts {
			letter := at + (len(part) - len(plain[number])) / 2 // The part's first one
			places[index][number] = caretRect(ctx, text, letter).x
			at += len(part)
		}
	}
	testing.expect_value(t, places[1], places[0])

	for emoji in ([?]string{"👍", "👩‍💻", "🇩🇪"}) {
		EMOJI :: 2 * CELL
		text = FontsTest_frameWrapped(&test, emoji, 0)
		picture := slice.clone(FontsTest_pixels(&test, 0, 0, EMOJI, 25), context.temp_allocator)
		str := fmt.tprintf("א%sב", emoji)
		text = FontsTest_frameWrapped(&test, str, 0)
		before, after := len("א"), len("א") + len(emoji)
		// It goes the way of the letters around it, but for flags, which are letters to Unicode.
		goesRight := emoji == "🇩🇪"
		left := int(caretRect(ctx, text, goesRight ? before : after).x)
		testing.expectf(t, abs(left - CELL) <= SIDE, "expected a letter before it, got %d", left)
		pixels := FontsTest_pixels(&test, left, 0, EMOJI, 25)
		testing.expectf(t, slice.equal(pixels, picture), "expected %q between the letters", emoji)
		testing.expectf(t, isColored(pixels), "expected %q in color", emoji)
		// The caret and the mouse see one character.
		for x in 1 ..< EMOJI {
			if x != EMOJI / 2 {
				offset := textOffsetAtPoint(ctx, text, {f32(left + x), 5})
				isAfter := (x > EMOJI / 2) == goesRight
				testing.expect_value(t, offset, isAfter ? after : before)
			}
		}
	}
}

@(private = "file")
isColored :: proc(pixels: [][4]u8) -> bool {
	for pixel in pixels {
		if pixel.r != pixel.g || pixel.g != pixel.b {
			return true
		}
	}
	return false
}

// SDL3_ttf loses what only a fallback has of a text's last letter. So what goes from right to left
// has the font of its script first. Both of the glyphs are as wide and in the same place, so their
// number tells.
@(test)
testPointsOfTheLastLetterAreDrawn :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	Case :: struct {
		str:    string,
		glyphs: int, // In the pieces from right to left
		others: int,
	}
	cases := [?]Case {
		{"ש", 1, 0},
		{"ש\u05bc", 2, 0},
		{"a ש\u05bc", 2, 1},
		{"ש\u05bcש\u05bc a 1", 4, 2},
		// What goes the other way has the embedded font first here, and another character behind
		// its last letter, also where spaces or a NUL are there.
		{"ש\u05bc न\u0947", 2, 2},
		{"न\u0947  ש\u05bc", 2, 2},
		{"न\u0947\x00 ש\u05bc", 2, 2},
		{"न\u0947 \x00 ש\u05bc", 2, 2},
	}
	for entry in cases {
		FontsTest_settle(&test, entry.str)
		clearTextCaches(ctx) // The same line may be of another case.
		text := FontsTest_frameWrapped(&test, entry.str, 0)
		testing.expect(t, text.entry.rightFont != ctx.fonts[.Regular], "expected its own font")
		glyphs: [2]int
		for piece in textPieces(ctx, text.entry) {
			if line := lineText(ctx, text.entry, piece); line != nil {
				for op in line.internal.ops[:line.internal.num_ops] {
					glyphs[goesLeft(piece) ? 0 : 1] += int(op.cmd == .COPY)
				}
			}
		}
		isAll := glyphs == {entry.glyphs, entry.others}
		testing.expectf(t, isAll, "expected all of %q, got %d", entry.str, glyphs)
	}
}

// Only fonts of what goes from right to left count for that, and a piece in another font stands on
// the line of the others: the test's boxes and Inter's "H" have their feet there.
@(test)
testAFontFromRightToLeftIsOnTheLine :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	str := "H \u4e00 ש"
	FontsTest_settle(&test, str)
	text := FontsTest_frameWrapped(&test, str, 0)
	entry := text.entry
	testing.expect(t, entry.rightFont != ctx.fonts[.Regular], "expected the letter's own font")
	testing.expect(t, card(entry.systemFonts) == 2, "expected two fonts")
	pieces := textPieces(ctx, entry)
	last := pieces[len(pieces) - 1]
	ends := [?][2]int{{0, int(caretRect(ctx, text, 1).x)}, {int(last.x), int(last.x + last.width)}}
	feet: [len(ends)]int
	for end, index in ends {
		width := end[1] - end[0]
		for pixel, at in FontsTest_pixels(&test, end[0], 0, width, 60) {
			feet[index] = pixel.r > 128 ? at / width : feet[index]
		}
	}
	testing.expect(t, feet[0] > 0 && feet == feet[0], fmt.tprintf("feet at %v", feet))
}

// What stands behind a message is behind its last line's right end, wherever its text ends.
@(test)
testMarkersAreBehindTheLastLine :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	placeOf :: proc(ctx: ^Context, str: string) -> Rect {
		units := [?]TranscriptUnit{{key = 1, text = str, marker = "(e)", markerID = ID(5)}}
		beginFrame(ctx)
		result := transcript(ctx, ID(4), {0, 0, 200, 200}, units[:], track = ID(5))
		endFrame(ctx)
		return result.trackedRect
	}
	latin := placeOf(ctx, "abcd\nabc")
	for str in ([?]string{"אבגד\n1 א", "אב\nab1", "abcd\nab א", "אב\n(א)"}) {
		testing.expectf(t, latin.w > 0 && placeOf(ctx, str).y == latin.y, "%q: not beside", str)
	}
	// The last line ends where the longest does, not where its own letters would.
	cases := [?]string{"abc\nא", "abcd\nab א", "אבגד\nא"}
	for str, index in cases {
		expected := latin.x + (index > 0 ? CELL : 0)
		x := placeOf(ctx, str).x
		testing.expectf(t, abs(x - expected) <= SIDE, "%q: at %v, not %v", str, x, expected)
	}
}

@(test)
testLongNamesAreCutAtTheirEnd :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)

	Case :: struct {
		str:    string,
		cells:  int,
		fitted: string,
	}
	cases := [?]Case {
		{"abcdef", 4, "abc…"},
		{"אבגדהא", 4, "אבג…"},
		{"אב cd", 4, "אב…"},
		{"ab גדה", 5, "ab ג…"},
		{"אבג", 1, "…"},
		{"אבג", 0, "…"},
	}
	for entry in cases {
		fitted := textFitted(&test.ctx, .Regular, entry.str, f32(entry.cells * CELL))
		testing.expectf(
			t,
			fitted == entry.fitted,
			"expected %q in %d cells, got %q",
			entry.fitted,
			entry.cells,
			fitted,
		)
	}

	// The parts of a line take more room beside each other than SDL3_ttf counts for all of it.
	inter: FontsTest
	FontsTest_init(&inter, enable = false, letters = INTER)
	defer FontsTest_destroy(&inter)
	str := strings.repeat("jא", 60, context.temp_allocator)
	for room in ([?]f32{100, 500, 700}) {
		fitted := textFitted(&inter.ctx, .Regular, str, room)
		width := textSize(textGet(&inter.ctx, 0, .Regular, fitted)).x
		testing.expectf(t, width <= room + 1 && width > room - 20, "%v wide in %v", width, room)
	}
}

// HarfBuzz shapes a text by its first letter's script, so each script is a run of its own, with
// the signs behind it. SDL3_ttf stops at a NUL, and spaces before that are at a run's end as well.
@(test)
testScriptsFromRightToLeftAreRunsOfTheirOwn :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	BothWays_init(&test)
	defer FontsTest_destroy(&test)

	Case :: struct {
		str:  string,
		runs: []string,
	}
	cases := [?]Case {
		{"אב عس", {"אב", " ", "عس"}},
		{"אב.عא", {"אב.", "ع", "א"}},
		{"(עב) א\u0301ב", {"(עב) א\u0301ב"}},
		{" ع\u064e א", {" ", "ع\u064e", " ", "א"}},
		{"אב \x00ג", {"אב", " ", "\x00ג"}},
		// Signs of many scripts, wherever they are: the first is inside of an Arabic word.
		{"ع\u0640س", {"ع\u0640س"}},
		{"ع\u0640\u0640 אב", {"ع\u0640\u0640", " ", "אב"}},
		{"ع\u200fس؟ ב؟", {"ع\u200fس؟", " ", "ב؟"}},
		{"\u200f؟אب", {"\u200f؟א", "ب"}},
	}
	for entry in cases {
		text := textGet(&test.ctx, 0, .Regular, entry.str, 0, .Message)
		runs := make([dynamic]string, context.temp_allocator)
		for run in text.entry.layout.runs {
			append(&runs, entry.str[run.start:run.end])
		}
		testing.expectf(t, slice.equal(runs[:], entry.runs), "%q: got %q", entry.str, runs)
	}

	// Of all letters from right to left only those of another script end a word.
	common, others: int
	for char in rune(0x80) ..= 0x1ffff {
		if class := bidi.classOf(char); class != .R && class != .AL {
			continue
		}
		script: [5]u8
		ttf.TagToString(ttf.GetGlyphScript(u32(char)), raw_data(&script), len(script))
		str := fmt.tprintf("ع%rع", char)
		runs := len(textGet(&test.ctx, 0, .Regular, str, 0, .Message).entry.layout.runs)
		expected := 1
		switch string(script[:4]) {
		case "Arab":
		case "Zyyy", "Zinh", "Zzzz":
			common += 1
		case:
			expected = 3
			others += 1
		}
		testing.expectf(t, runs == expected, "U+%X of %s: %d runs", char, script[:4], runs)
		clearTextCaches(&test.ctx)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, common > 3 && others > 1000, "got %d and %d", common, others)
}

// A sentence puts a name into an isolate (common.nameInText) whenever the text would go both ways
// with it.
@(test)
testNamesThatGoBothWaysAreIsolated :: proc(t: ^testing.T) {
	count: int
	for char in rune(0x80) ..= 0x1ffff {
		if char >= 0xd800 && char < 0xe000 {
			continue
		}
		bytes, size := utf8.encode_rune(char)
		name := string(bytes[:size])
		if !bidi.hasRightToLeft(name) {
			continue
		}
		count += 1
		testing.expectf(t, common.nameInText(name) != name, "expected U+%X isolated", char)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, count > 1000, "expected the letters of many scripts, got %d", count)
}

// What the pieces of a line take, what is drawn of them, the size that the text says and the width
// at which it wraps, all held against each other. Letters of a real font are as wide as they like,
// some reach out of their place ("j"), and the room at the right of a letter from right to left is
// not in SDL3_ttf's width.
@(test)
testLinesAreAsWideAsTheySay :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	// The first one has no letter from right to left and draws a box for each, the other one has
	// room at both sides of every letter.
	hebrew := [?]rune{'א', 'ב', 'ג', 'ד', 'ה', 'ש', '\u0301'}
	for letters in ([?][]u8{INTER, nil}) {
		test: FontsTest
		FontsTest_init(&test, enable = false, letters = letters, more = hebrew[:])
		defer FontsTest_destroy(&test)
		for str in ([?]string{"word אבגד ", "x אב: אב. ", "x אב (ab) ", "א, a ", "א.a", "jא"}) {
			long := strings.repeat(str, 40, context.temp_allocator)
			for width in ([?]f32{0, 590, 100, 33}) {
				expectWholeWidth(t, &test, long, width)
			}
		}
		for str in ([?]string{"\u0301אב", "א\u0301", "a\u0301א", "\x00אב", "אב \x00ב a", "אa\x00"}) {
			expectWholeWidth(t, &test, str, 0)
			expectWholeWidth(t, &test, str, 20)
		}
		parts := [?]string {
			"a", "j", "W", "fi", "word", "א", "ב", "אב", "שדהג", "1", "23", ".", ",", ":", "(", ")",
			"!", " ", " ", " ", " ", "  ", "\n", "e\u0301", "א\u0301", "\u200f",
			"ش", "عر", "\x00",
		}
		for _ in 0 ..< 1500 {
			str := strings.builder_make(context.temp_allocator)
			count := rand.int_range(1, 40)
			for _ in 0 ..< count {
				strings.write_string(&str, rand.choice(parts[:]))
			}
			width := rand.int_max(4) == 0 ? 0 : rand.int_range(5, 300)
			expectWholeWidth(t, &test, strings.to_string(str), f32(width))
		}
	}
}

// Characters that do not show take no room from the others, whatever SDL3_ttf says of them, also
// where a mark behind one has no letter to stand on. The places of a run are in order.
@(test)
testWhatDoesNotShowTakesNoRoom :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	hidden := [?]string {
		"\u061c", "\u200b", "\u200d", "\u200e", "\u200f", "\u202a", "\u202c", "\u2067", "\u2069",
	}
	parts := [?]string{"1", "a", "א", "ש", "一", "\u05b0", "\u05bc", "\u2028", " ", "e\u0301"}
	for part in parts {
		FontsTest_settle(&test, part)
	}
	for _ in 0 ..< 3000 {
		str := strings.builder_make(context.temp_allocator)
		count := rand.int_range(1, 14)
		for _ in 0 ..< count {
			strings.write_string(&str, rand.choice(rand.int_max(3) == 0 ? hidden[:] : parts[:]))
		}
		name := strings.trim_right_space(strings.to_string(str))
		text := textGet(ctx, 0, .Regular, name, 0, .Message)
		if text.entry.bothWays {
			last: TextPlace
			for place in text.entry.layout.places {
				char, _ := utf8.decode_rune_in_string(name[place.offset:])
				inOrder := place.from >= last.from && place.to >= max(last.to, place.from)
				hasRoom := place.to > place.from || (char != 'א' && char != '一')
				testing.expectf(t, inOrder && hasRoom, "%q: %v behind %v", name, place, last)
				last = place
			}
			expectWholeWidth(t, &test, name, 0)
		}
		clearTextCaches(ctx)
		free_all(context.temp_allocator)
	}
}

// An Arabic letter has another shape where a line's end cuts its word. Here either all but those in
// the middle of a word are wide, so that a cut makes a line much wider, or only those.
@(test)
testCutWordsFitTheirLines :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	// HarfBuzz takes these for a letter's shapes in a font that says nothing about shapes.
	WORD :: "ببببببببببببببببببببببببببببببببببببببببببببببببببببببب"
	forms := [?]rune{'ب', '\ufe8f', '\ufe90', '\ufe91', '\ufe92'} // The last one is the middle's.
	WIDE :: 30
	NARROW :: 5
	for narrow in ([?][]rune{forms[4:], forms[:4]}) {
		test: FontsTest
		letters := testfont.build(forms[:], 1500, narrow = narrow)
		defer delete(letters)
		FontsTest_init(&test, enable = false, letters = letters)
		defer FontsTest_destroy(&test)
		ctx := &test.ctx
		wide := len(narrow) == 1
		for wrapW in ([?]f32{120, 100, 92}) {
			text := textGet(ctx, 0, .Regular, WORD, wrapW, .Message)
			pieces := textPieces(ctx, text.entry)
			testing.expectf(t, len(pieces) > 2, "expected many lines, got %d", len(pieces))
			for piece, index in pieces {
				count := (piece.end - piece.start) / 2
				expected := wide ? 2 * WIDE + (count - 2) * NARROW : 2 * NARROW + (count - 2) * WIDE
				if count < 2 {
					expected = wide ? WIDE : NARROW
				}
				testing.expect_value(t, piece.width, expected)
				// As many letters as fit, but for the room that is won by a cut
				isFull := index == len(pieces) - 1 || piece.width + NARROW > i32(wrapW)
				testing.expectf(t, isFull || !wide, "%v on a line of %v", piece.width, wrapW)
				for offset := piece.start; offset < piece.end; offset += 2 {
					caret := caretRect(ctx, text, int(offset)).x
					isInside := caret >= f32(piece.x) && caret <= f32(piece.x + piece.width)
					testing.expectf(t, isInside, "the caret at %d is at %v", offset, caret)
				}
			}
			expectWholeWidth(t, &test, WORD, wrapW)
		}
	}
}

// A letter alone on a line may reach further down than any in the whole word: the text is as high
// as it is drawn, but only at a width that cuts the word there.
@(test)
testCutLettersHaveRoomBelow :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	forms := [?]rune{'ب', '\ufe8f', '\ufe90', '\ufe91', '\ufe92'} // The second one: alone
	letters := testfont.build(
		forms[:],
		1500,
		allocator = context.temp_allocator,
		ascent = 600, // Less than the letters are high
		foot = 600,
		deep = forms[1:2],
	)
	test: FontsTest
	FontsTest_init(&test, enable = false, letters = letters)
	defer FontsTest_destroy(&test)
	heights: [4]f32
	for wrapW, index in ([?]f32{0, 90, 60, 0}) { // Room for three letters of four, and for two
		text := FontsTest_frameWrapped(&test, "بببب", wrapW)
		pieces := textPieces(&test.ctx, text.entry)
		lines := int(pieces[len(pieces) - 1].line) + 1
		testing.expect_value(t, lines, wrapW > 0 ? 2 : 1)
		last := 0
		for pixel, at in FontsTest_pixels(&test, 0, 0, 200, 100) {
			last = pixel.r > 128 ? at / 200 + 1 : last
		}
		heights[index] = textSize(text).y - f32(lines - 1) * text.entry.layout.lineSkip
		testing.expectf(t, f32(last) <= textSize(text).y, "%d of %v", last, textSize(text).y)
	}
	testing.expect_value(t, heights[2], heights[0])
	testing.expect_value(t, heights[3], heights[0])
	testing.expect(t, heights[1] > heights[0], "expected more room below")
}

@(private = "file")
expectWholeWidth :: proc(
	t: ^testing.T,
	test: ^FontsTest,
	str: string,
	wrapW: f32,
	loc := #caller_location,
) {
	ctx := &test.ctx
	defer clearTextCaches(ctx)
	text := textGet(ctx, 0, .Regular, str, wrapW, .Message)
	if !text.entry.bothWays {
		return
	}
	name := fmt.tprintf("%q at %v", str[:min(len(str), 60)], wrapW)
	size := i32(textSize(text).x)
	pieces := textPieces(ctx, text.entry)
	widest: i32
	end: int
	for first := 0; first < len(pieces); first = end {
		_, end = textLinePieces(pieces, first)
		line := slice.clone(pieces[first:end], context.temp_allocator)
		slice.sort_by(line, proc(a, b: TextPiece) -> bool {
			return a.x < b.x || a.x == b.x && a.width < b.width
		})
		x := line[0].x
		clusters: int
		for piece in line {
			testing.expectf(t, piece.x == x, "%s: at %d, not %d", name, piece.x, x, loc = loc)
			x += piece.width
			clusters += len(piecePlaces(text.entry, piece))
			drawn := lineText(ctx, text.entry, piece)
			if drawn == nil {
				continue
			}
			ink: i32
			_ = ttf.GetTextSize(drawn, &ink, nil)
			// A part of a run is measured with the rest of it, in fractions of a pixel.
			testing.expectf(
				t,
				ink <= piece.width + 1,
				"%s: %d drawn on %d, bytes %d to %d",
				name,
				ink,
				piece.width,
				piece.start,
				piece.end,
				loc = loc,
			)
		}
		// A letter that is wider than all lines are to be is alone on its line, at the left.
		outside := x > size && (clusters > 1 || line[0].x > 0 || wrapW == 0)
		testing.expectf(
			t,
			line[0].x >= 0 && !outside,
			"%s: a line from %d to %d of %d",
			name,
			line[0].x,
			x,
			size,
			loc = loc,
		)
		widest = max(widest, x - line[0].x)
	}
	if wrapW == 0 {
		// With the spaces at the end of a label, which are not drawn.
		spaces: i32
		if letters := strings.trim_right(str, " "); !strings.contains(str, "\n") {
			end: i32
			for place in text.entry.layout.places {
				spaces += int(place.offset) >= len(letters) ? place.to - end : 0
				end = place.to
			}
		}
		widest += spaces
		isSize := widest == size || widest == 0 && size == 1 // Nothing on several lines
		testing.expectf(t, isSize, "%s: %d wide, says %d", name, widest, size, loc = loc)
	}
	// Nor is a caret outside.
	for offset in 0 ..= len(str) {
		caret := caretRect(ctx, text, offset)
		testing.expectf(
			t,
			caret.x >= 0 && caret.x <= f32(size),
			"%s: the caret of byte %d is at %v of %d",
			name,
			offset,
			caret.x,
			size,
			loc = loc,
		)
	}
}
