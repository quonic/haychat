package ui

import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(private = "file")
TWEMOJI :: #load("../assets/fonts/Twemoji-Mozilla.ttf")
@(private = "file")
INTER :: #load("../assets/fonts/InterVariable.ttf")

// How wide the tests' own font draws everything.
@(private = "file")
LETTER :: 10

@(private = "file")
WORDS := [?]string {
	"the", "message", "a", "window", "quickly", "of", "AVATAR", "Toronto", "difficult", "office",
	"and", "waffle", "Yes,", "LTAV", "(what?)", "1,234.50", "room", "is", "server", "To", "we",
	"internationalization", "I'll", "flight", "👍", "🇩🇪", "👩‍💻", "Ünïcödé", "e\u0301te\u0301",
}

@(private = "file")
SEPARATORS := [?]string{" ", " ", " ", " ", " ", " ", " ", " ", " ", " ", "  ", "\n", "\n\n", " \n"}

@(private = "file")
randomWords :: proc(count: int) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for index in 0 ..< count {
		if index > 0 {
			strings.write_string(&builder, rand.choice(SEPARATORS[:]))
		}
		strings.write_string(&builder, rand.choice(WORDS[:]))
	}
	return strings.to_string(builder)
}

// The same text as SDL3_ttf wraps it, which is what HayChat drew before.
@(private = "file")
wrappedBySDL :: proc(ctx: ^Context, entry: ^TextEntry) -> ^ttf.Text {
	str := entry.laidOut
	whole := ttf.CreateText(ctx.engine, entry.leadFont, raw_data(str), uint(len(str)))
	_ = ttf.SetTextDirection(whole, .LTR)
	_ = ttf.SetTextWrapWidth(whole, entry.wrapW)
	assert(ttf.UpdateText(whole), "expected SDL3_ttf to lay the text out")
	return whole
}

// Where the lines of such a text begin.
@(private = "file")
linesOfSDL :: proc(whole: ^ttf.Text) -> []int {
	lines := make([dynamic]int, context.temp_allocator)
	data := whole.internal
	for cluster in data.clusters[:data.num_clusters] {
		if int(cluster.line_index) >= len(lines) {
			append(&lines, int(cluster.offset))
		}
	}
	return lines[:]
}

@(private = "file")
Comparison :: struct {
	t:     ^testing.T,
	test:  ^FontsTest,
	text:  Text,
	whole: ^ttf.Text, // SDL3_ttf's
	name:  string,
}

// Where SDL3_ttf ends the same lines, everything is where it has it: every pixel, the caret at
// every character, and what a click and a selection reach. A line ends elsewhere only where one
// more word fits, but not the space or newline behind it, which nobody sees, or where a letter fits
// but for a pixel.
@(test)
testLinesAreThoseOfSDL :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	beginFrame(ctx) // For the clip
	same: int
	for _ in 0 ..< 300 {
		str := randomWords(rand.int_range(1, 30))
		text := textGet(ctx, 1, .Regular, str, f32(rand.int_range(60, 600)), .Message)
		both := Comparison {
			t     = t,
			test  = &test,
			text  = text,
			whole = wrappedBySDL(ctx, text.entry),
			name  = fmt.tprintf("%q in %d", str, text.entry.wrapW),
		}
		defer ttf.DestroyText(both.whole)
		if expectLines(both) {
			same += 1
			expectPixels(both)
			expectCarets(both)
			for _ in 0 ..< 50 {
				expectClick(both)
				expectSelection(both)
			}
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, same > 100, "expected most texts with the same lines, got %d", same)
}

// Whether all lines are the same.
@(private = "file")
expectLines :: proc(both: Comparison) -> bool {
	lines := linesOfSDL(both.whole)
	pieces := both.text.entry.layout.pieces
	str := both.text.entry.laidOut
	same := len(lines) == len(pieces)
	at: int
	for start, index in lines {
		for at < len(pieces) && int(pieces[at].start) < start {
			at += 1
		}
		if at == len(pieces) || int(pieces[at].start) != start {
			continue
		}
		next := index + 1 < len(lines) ? lines[index + 1] : len(str)
		ours := textPieceNext(both.text.entry, at)
		if ours == next {
			continue
		}
		same = false
		width :: proc(entry: ^TextEntry, str: string) -> (width: i32) {
			_ = ttf.GetStringSize(entry.leadFont, raw_data(str), uint(len(str)), &width, nil)
			return
		}
		shown := width(both.text.entry, str[start:pieces[at].end])
		shorter := width(both.text.entry, str[start:min(ours, next)])
		longer := width(both.text.entry, str[start:max(ours, next)])
		room := both.text.entry.wrapW
		testing.expectf(
			both.t,
			ours > next ? shown <= room + 1 && longer > room : longer >= room,
			"%s: the line from byte %d ends at %d, not %d, and is %d wide, not %d",
			both.name,
			start,
			ours,
			next,
			ours > next ? longer : shorter,
			ours > next ? shorter : longer,
		)
	}
	return same
}

@(private = "file")
expectPixels :: proc(both: Comparison) {
	w, h: i32
	_ = ttf.GetTextSize(both.whole, &w, &h)
	size := Vec2{f32(w), f32(h)}
	ours := textSize(both.text)
	testing.expectf(both.t, ours == size, "%s: %v, not %v", both.name, ours, size)

	// SDL3_ttf leaves the emoji out.
	mayHaveEmoji := both.text.entry.mayHaveEmoji
	both.text.entry.mayHaveEmoji = false
	defer both.text.entry.mayHaveEmoji = mayHaveEmoji
	drawn: [2][][4]u8
	for &pixels, index in drawn {
		fillRect(&both.test.ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
		if index == 0 {
			drawText(&both.test.ctx, both.text, {}, {255, 0, 0, 255})
		} else {
			_ = ttf.SetTextColor(both.whole, 255, 0, 0, 255)
			_ = ttf.DrawRendererText(both.whole, 0, 0)
		}
		assert(SDL.FlushRenderer(both.test.renderer), "expected the text drawn")
		pixels = FontsTest_pixels(both.test, 0, 0, 700, 200)
	}
	testing.expectf(both.t, slice.equal(drawn[0], drawn[1]), "%s: other pixels", both.name)
}

// Whether a word was torn before this byte. There SDL3_ttf says now the one line and now the
// other.
@(private = "file")
isTorn :: proc(both: Comparison, offset: int) -> bool {
	index := textPieceAt(&both.test.ctx, both.text.entry, offset)
	return index > 0 && int(both.text.entry.layout.pieces[index - 1].end) == offset
}

@(private = "file")
expectCarets :: proc(both: Comparison) {
	for offset := 0; ; offset = nextGraphemeBoundary(both.text.str, offset) {
		sub: ttf.SubString
		_ = ttf.GetTextSubString(both.whole, i32(offset), &sub)
		expected := Rect{f32(sub.rect.x), f32(sub.rect.y), 1, f32(sub.rect.h)}
		caret := caretRect(&both.test.ctx, both.text, offset)
		testing.expectf(
			both.t,
			caret == expected || isTorn(both, offset),
			"%s: the caret at byte %d is %v, not %v",
			both.name,
			offset,
			caret,
			expected,
		)
		if offset == len(both.text.str) {
			return
		}
	}
}

@(private = "file")
expectClick :: proc(both: Comparison) {
	h := int(textSize(both.text).y)
	p := Vec2{f32(rand.int_range(-20, 650)), f32(rand.int_range(-20, h + 20))}
	sub: ttf.SubString
	_ = ttf.GetTextSubStringForPoint(both.whole, i32(p.x), i32(p.y), &sub)
	expected := int(sub.offset)
	if expected == len(both.text.str) && p.x < f32(sub.rect.x) {
		return // It takes a gap between two letters of the last line for the end.
	}
	if p.x > f32(sub.rect.x) + f32(sub.rect.w) / 2 {
		expected += int(sub.length)
	}
	offset := textOffsetAtPoint(&both.test.ctx, both.text, p)
	// Beside a line it is behind the newline there, so on the next line.
	if expected > 0 && both.text.str[expected - 1] == '\n' && offset == expected - 1 {
		expected = offset
	}
	testing.expectf(
		both.t,
		offset == expected,
		"%s: a click at %v is at byte %d, not %d",
		both.name,
		p,
		offset,
		expected,
	)
}

@(private = "file")
expectSelection :: proc(both: Comparison) {
	str := both.text.str
	lo := prevGraphemeBoundary(str, rand.int_max(len(str)) + 1)
	hi := nextGraphemeBoundary(str, rand.int_range(lo, len(str)))
	if isTorn(both, lo) {
		return
	}
	count: i32
	boxes := ttf.GetTextSubStringsForRange(both.whole, i32(lo), i32(hi - lo), &count)
	defer SDL.free(boxes)
	lines: int
	for piece, index in both.text.entry.layout.pieces {
		if int(piece.start) >= hi || textPieceNext(both.text.entry, index) <= lo {
			continue
		}
		box := pieceRangeBox(&both.test.ctx, both.text.entry, piece, lo, hi)
		rect := boxes[min(lines, int(count) - 1)].rect
		lines += 1
		testing.expectf(
			both.t,
			box.y == f32(rect.y) &&
			(rect.w == 0 || (box.x == f32(rect.x) && box.w == f32(rect.w))),
			"%s: bytes %d to %d are selected at %v, not %v",
			both.name,
			lo,
			hi,
			box,
			rect,
		)
	}
	testing.expectf(
		both.t,
		lines == int(count),
		"%s: bytes %d to %d are selected on %d lines, not %d",
		both.name,
		lo,
		hi,
		lines,
		count,
	)
}

// The lines of a text as they are drawn.
@(private = "file")
linesOf :: proc(ctx: ^Context, text: Text) -> []string {
	lines := make([dynamic]string, context.temp_allocator)
	for piece in textPieces(ctx, text.entry) {
		append(&lines, text.str[piece.start:piece.end])
	}
	return lines[:]
}

@(test)
testLinesEndAtSpacesAndNewlines :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	Case :: struct {
		str:     string,
		letters: int, // Fit on a line; 0: any
		lines:   []string,
	}
	cases := [?]Case {
		{"", 5, {""}},
		{"ab cd", 0, {"ab cd"}},
		{"ab cd", 5, {"ab cd"}},
		{"ab cd", 4, {"ab", "cd"}},
		// What is not drawn need not fit.
		{"ab cd ef", 5, {"ab cd", "ef"}},
		{"ab cd    ef", 5, {"ab cd", "ef"}},
		{"ab cd   ", 5, {"ab cd"}},
		{"ab cd\nef", 5, {"ab cd", "ef"}},
		{"ab cd \t \nef", 5, {"ab cd", "ef"}},
		// But for one at the start of a line it is.
		{"  ab", 3, {"", "ab"}},
		{" ab\n cd", 3, {" ab", " cd"}},
		// A word that is too long is torn, behind the space before it.
		{"abcdefgh", 3, {"abc", "def", "gh"}},
		{"ab cdefgh ij", 4, {"ab", "cdef", "gh", "ij"}},
		{"abc", 1, {"a", "b", "c"}},
		{"\n", 5, {"", ""}},
		{"a\n\nb\n", 5, {"a", "", "b", ""}},
		{"a\r\nb\rc\n\rd", 5, {"a", "b", "c", "", "d"}},
		{"a\r\nb\rc", 0, {"a", "b", "c"}},
		// SDL3_ttf shows nothing of a text that begins with a null byte.
		{"a\n\x00b\nc", 5, {"a", "\x00b", "c"}},
	}
	for test in cases {
		width := f32(test.letters * LETTER)
		text := textGet(ctx, 0, .Regular, test.str, width, .Message)
		lines := linesOf(ctx, text)
		testing.expectf(
			t,
			slice.equal(lines, test.lines),
			"expected %q in %v as %q, got %q",
			test.str,
			width,
			test.lines,
			lines,
		)
		height := f32(len(lines)) * lineHeight(ctx)
		testing.expect_value(t, textHeight(ctx, text), height)
		ends := len(lines) > 1 && lines[len(lines) - 1] == ""
		if len(test.str) > 0 {
			testing.expect_value(t, textSize(text).y, height - (ends ? lineHeight(ctx) : 0))
		}
	}

	// Narrower than a letter, each line has one.
	text := textGet(ctx, 0, .Regular, "ab c", 3, .Message)
	testing.expect(t, slice.equal(linesOf(ctx, text), []string{"a", "b", "c"}), "one on each line")
}

// The caret behind the spaces at a line's end, and their selection, are inside of the width.
@(test)
testSpacesAtALinesEndStayInside :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	STR :: "ab cd    ef  "
	WIDTH :: 5 * LETTER
	// Of a letter's width the ink is all but this at each side.
	SIDE :: 2
	beginFrame(ctx)
	text := textGet(ctx, 0, .Regular, STR, WIDTH, .Message)
	testing.expect_value(t, textSize(text), Vec2{WIDTH, 2 * lineHeight(ctx)})
	for offset in 0 ..= len(STR) {
		caret := caretRect(ctx, text, offset)
		testing.expect_value(t, caret.y, offset < 9 ? 0 : lineHeight(ctx))
		letters := offset < 9 ? offset : offset - 9
		length := offset < 9 ? 5 : 2
		x := length * LETTER - SIDE
		if letters < length {
			x = letters * LETTER + (text.str[offset] == ' ' ? 0 : SIDE)
		}
		testing.expect_value(t, caret.x, f32(x))
		lo, hi, wraps := textLineAt(ctx, text, offset)
		testing.expect_value(t, [2]int{lo, hi}, offset < 9 ? [2]int{0, 9} : [2]int{9, len(STR)})
		testing.expect_value(t, wraps, offset < 9)
	}
	for lo in 0 ..< len(STR) {
		for hi in lo + 1 ..= len(STR) {
			for piece, index in text.entry.layout.pieces {
				if int(piece.start) >= hi || textPieceNext(text.entry, index) <= lo {
					continue
				}
				box := pieceRangeBox(ctx, text.entry, piece, lo, hi)
				testing.expectf(
					t,
					box.w > 0 && box.x >= 0 && box.x + box.w <= WIDTH,
					"expected the selection of bytes %d to %d in the text's width, got %v",
					lo,
					hi,
					box,
				)
			}
		}
	}
	// A click beside a line is behind them, and its caret on that line, not on the next one.
	offset, atLineEnd := textOffsetAtPoint(ctx, text, {WIDTH + 5, 5})
	testing.expect(t, offset == 9 && atLineEnd, "expected the first line's end")
	caret := caretRect(ctx, text, offset, atLineEnd)
	testing.expect_value(t, [2]f32{caret.x, caret.y}, [2]f32{WIDTH - SIDE, 0})
	offset, atLineEnd = textOffsetAtPoint(ctx, text, {WIDTH + 5, 30})
	testing.expect(t, offset == len(STR) && !atLineEnd, "expected the text's end")
	offset, atLineEnd = textOffsetAtPoint(ctx, text, {WIDTH - SIDE - 1, 5})
	testing.expect(t, offset == 5 && !atLineEnd, "expected the place behind the last letter")
}

// The caret of a field as its keys and clicks move it, over short and long lines, wrapped ones and
// ones with a newline. (#333)
@(test)
testCaretStaysOnItsLine :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	FIELD :: ID(3)
	padding := textInputPadding(ctx)
	rect := Rect{0, 0, 8 * LETTER + 2 * padding.x, 600}
	frame :: proc(
		ctx: ^Context,
		rect: Rect,
		buf: ^[dynamic]u8,
		key: SDL.Keycode,
		x: f32,
		line: int,
	) {
		Input_reset(&ctx.input)
		beginFrame(ctx)
		if ctx.focus != FIELD {
			focusTextInput(ctx, FIELD)
		}
		padding := textInputPadding(ctx)
		if key != 0 {
			append(&ctx.input.events, KeyPress{key = key})
		} else {
			ctx.input.mouseInWindow = true
			ctx.input.mousePos = padding + {x * LETTER, (f32(line) + 0.5) * lineHeight(ctx)}
			ctx.input.mousePressed[.Left] = true
			ctx.input.clickCount = 1
		}
		_ = textInput(ctx, FIELD, rect, buf)
		endFrame(ctx)
	}
	Step :: struct {
		key:     SDL.Keycode, // 0: a click
		x:       f32, // In letters
		line:    int,
		caret:   int, // Then the caret is at this byte
		column:  int, // and drawn in this column
		onLine:  int, // of this line
	}
	Case :: struct {
		str:   string,
		steps: []Step,
	}
	cases := [?]Case {
		// Lines with a newline: "ab", "abcdef", "", "abcd"
		{
			"ab\nabcdef\n\nabcd",
			{
				{0, 7.5, 0, 2, 2, 0},
				{SDL.K_DOWN, 0, 0, 5, 2, 1},
				{SDL.K_END, 0, 0, 9, 6, 1},
				{SDL.K_UP, 0, 0, 2, 2, 0},
				{SDL.K_DOWN, 0, 0, 9, 6, 1}, // The column stays, over shorter lines too.
				{SDL.K_DOWN, 0, 0, 10, 0, 2},
				{SDL.K_DOWN, 0, 0, 15, 4, 3},
				{SDL.K_UP, 0, 0, 10, 0, 2},
				{SDL.K_UP, 0, 0, 9, 6, 1},
				{SDL.K_LEFT, 0, 0, 8, 5, 1}, // Now it is another one.
				{SDL.K_UP, 0, 0, 2, 2, 0},
				{SDL.K_DOWN, 0, 0, 8, 5, 1},
				{0, 7.5, 2, 10, 0, 2},
			},
		},
		// Wrapped at spaces: "abc ", "abcdefgh ", "ab"
		{
			"abc abcdefgh ab",
			{
				{0, 7.5, 0, 4, 3, 0},
				{SDL.K_END, 0, 0, 4, 3, 0},
				{SDL.K_HOME, 0, 0, 0, 0, 0},
				{SDL.K_END, 0, 0, 4, 3, 0},
				{SDL.K_RIGHT, 0, 0, 5, 1, 1},
				{SDL.K_LEFT, 0, 0, 4, 0, 1},
				{SDL.K_END, 0, 0, 13, 8, 1},
				{SDL.K_UP, 0, 0, 4, 3, 0},
				{SDL.K_DOWN, 0, 0, 12, 8, 1}, // On the last letter, not beside it
				{SDL.K_DOWN, 0, 0, 15, 2, 2},
				{SDL.K_UP, 0, 0, 12, 8, 1},
				{SDL.K_END, 0, 0, 13, 8, 1},
				{SDL.K_BACKSPACE, 0, 0, 12, 0, 2}, // One word, which is cut there
			},
		},
		// Wrapped in a word: "abcdefgh", "ijk"
		{
			"abcdefghijk",
			{
				{0, 7.9, 0, 8, 8, 0},
				{SDL.K_DOWN, 0, 0, 11, 3, 1},
				{SDL.K_UP, 0, 0, 8, 8, 0},
				{SDL.K_HOME, 0, 0, 0, 0, 0},
				{SDL.K_END, 0, 0, 8, 8, 0},
				{SDL.K_DELETE, 0, 0, 8, 0, 1},
				{0, 0.1, 1, 8, 0, 1},
				{SDL.K_END, 0, 0, 10, 2, 1},
			},
		},
	}
	for entry in cases {
		buf := make([dynamic]u8, context.temp_allocator)
		append(&buf, entry.str)
		for step, index in entry.steps {
			frame(ctx, rect, &buf, step.key, step.x, step.line)
			text := textGet(ctx, 0, .Regular, string(buf[:]), 8 * LETTER, .Message)
			caret := caretRect(ctx, text, ctx.edit.caret, ctx.edit.atLineEnd)
			column := int(caret.x + 2) / LETTER
			line := int(caret.y / lineHeight(ctx) + 0.5)
			testing.expectf(
				t,
				ctx.edit.caret == step.caret && column == step.column && line == step.onLine,
				"%q, step %d: the caret is at byte %d, column %d of line %d, not at %d, %d of %d",
				entry.str,
				index,
				ctx.edit.caret,
				column,
				line,
				step.caret,
				step.column,
				step.onLine,
			)
		}
	}
}

// Messages of the longest allowed length that others may send: none takes long to lay out, tears a
// character or leaves its width.
@(test)
testHostileTextsAreLaidOut :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	SIZE :: 4000
	// Far more than any of them takes, and far less than those of many lines took before.
	LIMIT :: 500 * time.Millisecond
	units := [?]string {
		"a\n", "\n", "\r", " ", "a ", "a", "W", "\u200d", "\u0301", "e\u0301", "©\u200d", "👩\u200d",
		"👍🏽\u20e3", "😀\u20e3", " \u0301", "🇩🇪", "\x00", "a\x00", "消", "ب", "\u202e", "\xff",
		"a" + "\u0301\u0302\u0303\u0304\u0305\u0306\u0307\u0308\u0309\u030a",
		"\x00א", "א\x00", "א\x00 ", "א\na\x00", "אع", "א\u0301", "\u0301א",
	}
	for unit, index in units {
		str := strings.repeat(unit, SIZE / len(unit), context.temp_allocator)
		for width in ([?]f32{590, 300, 5}) {
			start := time.tick_now()
			text := textGet(ctx, u64(index + 1), .Regular, str, width, .Message)
			took := time.tick_since(start)
			testing.expectf(t, took < LIMIT, "expected %q sooner than in %v", unit, took)
			expectWholeLines(t, ctx, text)
		}
		// Nothing of another width stays, also of a text that has nothing to be placed.
		alone := strings.concatenate({unit, "א"}, context.temp_allocator)
		for each in ([?]string{str, alone, "\x00א"}) {
			_ = textGet(ctx, u64(index + 1), .Regular, each, 590, .Message)
			kept := ctx.textLayoutsSize
			for width in ([?]f32{300, 200, 590}) {
				_ = textGet(ctx, u64(index + 1), .Regular, each, width, .Message)
			}
			testing.expectf(t, ctx.textLayoutsSize == kept, "%q: more is kept", unit)
		}
		FontsTest_frameWrapped(&test, str, 590)
		free_all(context.temp_allocator)
	}
}

// Every byte is on a line or a space or newline behind one, no character is on two, and what is
// wider than the text is one character.
@(private)
expectWholeLines :: proc(t: ^testing.T, ctx: ^Context, text: Text, loc := #caller_location) {
	str := text.str
	boundaries := make([]bool, len(str) + 1, context.temp_allocator)
	boundaries[len(str)] = true
	for start := 0; start < len(str); start = graphemeEnd(str, start) {
		boundaries[start] = true
	}
	// Many pictures with joiners between them are one character, but not one picture.
	oneCharacter := graphemeEnd(str, 0) == len(str)
	at: int
	for piece, index in textPieces(ctx, text.entry) {
		start, end := int(piece.start), int(piece.end)
		next := textPieceNext(text.entry, index)
		testing.expect_value(t, start, at, loc)
		testing.expect(t, strings.trim(str[end:next], " \t\r\n") == "", "all drawn", loc = loc)
		testing.expect(t, boundaries[start] || oneCharacter, "torn", loc = loc)
		w: i32
		if line := lineText(ctx, text.entry, piece); line != nil {
			_ = ttf.GetTextSize(line, &w, nil)
		}
		shown := strings.truncate_to_byte(str[start:end], 0) // SDL3_ttf stops there.
		one := graphemeEnd(str, start) >= start + len(shown) || oneCharacter
		testing.expectf(
			t,
			w <= text.entry.wrapW + 1 || one,
			"expected %q in %d, got %d",
			str[start:end],
			text.entry.wrapW,
			w,
			loc = loc,
		)
		at = next
	}
	testing.expect_value(t, at, len(str), loc)
}

// The kept places and lines are limited altogether, and come back when they are needed.
@(test)
testLayoutsAreLimited :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx
	kept :: proc(ctx: ^Context) -> (size: int) {
		for _, entry in ctx.texts {
			size += len(entry.layout.places) * size_of(TextPlace)
			size += len(entry.layout.pieces) * size_of(TextPiece)
			size += len(entry.layout.runs) * size_of(TextRun)
		}
		return
	}

	lines := strings.repeat("a\n", 1990, context.temp_allocator)
	first := fmt.tprint("first", lines)
	size := textSize(FontsTest_frameWrapped(&test, first, 500))
	before := FontsTest_pixels(&test, 0, 0, 100, 200)
	perText := kept(ctx)
	count := TEXT_LAYOUTS_MAX / perText + 50
	for index in 0 ..< count {
		// Every other one goes both ways, and keeps somewhat more.
		str := fmt.tprint(index, index % 2 == 0 ? "" : "\u05d0", lines)
		if index % 20 == 0 {
			_ = FontsTest_frameWrapped(&test, str, 500)
		} else {
			_ = textGet(ctx, 0, .Regular, str, 500, .Message)
		}
		assert(ctx.textLayoutsSize == kept(ctx), "expected the size of what is kept")
		assert(ctx.textLayoutsSize <= TEXT_LAYOUTS_MAX + 2 * perText, "expected the limit kept")
	}

	text := textGet(ctx, 0, .Regular, first, 500, .Message)
	testing.expect(t, text.entry.layout.pieces == nil, "expected the first one's lines gone")
	testing.expect_value(t, textSize(text), size)
	testing.expect(t, text.entry.layout.pieces == nil, "expected no lines for its size alone")
	_ = FontsTest_frameWrapped(&test, first, 500)
	testing.expect(
		t,
		slice.equal(FontsTest_pixels(&test, 0, 0, 100, 200), before),
		"expected it drawn as before",
	)
	testing.expect_value(t, ctx.textLayoutsSize, kept(ctx))

	clearTextCaches(ctx)
	testing.expect_value(t, ctx.textLayoutsSize, 0)
	testing.expect_value(t, ctx.lineTextsSize, 0)
}

// SDL3_ttf has a text only for the lines that are drawn. They stay while they are, also where they
// are more than the limit, and go soon after.
@(test)
testOnlyDrawnLinesHaveTexts :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	lines := make([dynamic]string, context.temp_allocator)
	for index in 0 ..< 1000 {
		append(&lines, fmt.tprint(index))
	}
	str := strings.join(lines[:], "\n", context.temp_allocator)
	inView := int(200 / lineHeight(ctx))
	for y in ([?]f32{0, -5000}) {
		beginFrame(ctx)
		drawText(ctx, textGet(ctx, 0, .Regular, str, 500, .Message), {0, y}, {255, 255, 255, 255})
		endFrame(ctx)
		testing.expectf(
			t,
			len(ctx.lineTexts) >= inView && len(ctx.lineTexts) <= inView + 2,
			"expected texts for %d lines in view, got %d",
			inView,
			len(ctx.lineTexts),
		)
		clearTextCaches(ctx)
	}

	// Each on one line.
	LENGTH :: 4000
	texts := make([dynamic]string, context.temp_allocator)
	for index in 0 ..< LINE_TEXTS_MAX / LENGTH + 10 {
		digit := fmt.tprint(index % 10)
		append(&texts, strings.repeat(digit, LENGTH + index, context.temp_allocator))
	}
	frame :: proc(ctx: ^Context, texts: []string) {
		beginFrame(ctx)
		for str in texts {
			drawText(ctx, textGet(ctx, 0, .Regular, str), {}, {255, 255, 255, 255})
		}
		endFrame(ctx)
	}
	frame(ctx, texts[:])
	made := make(map[^ttf.Text]bool, context.temp_allocator)
	for _, line in ctx.lineTexts {
		made[line.text] = true
	}
	testing.expect_value(t, len(made), len(texts))
	testing.expect(t, ctx.lineTextsSize > LINE_TEXTS_MAX, "expected more than the limit")
	for _ in 0 ..< 3 {
		frame(ctx, texts[:])
		testing.expect_value(t, len(ctx.lineTexts), len(texts))
		for _, line in ctx.lineTexts {
			testing.expect(t, line.text in made, "expected no line made again")
		}
	}
	for _ in 0 ..< 3 {
		frame(ctx, texts[:2])
	}
	testing.expect_value(t, len(ctx.lineTexts), 2)
	testing.expect_value(t, ctx.lineTextsSize, 2 * LENGTH + 1 + 2 * 4)
}

// A mark that only a font of the system has is drawn at a line's end as it is before other text,
// and the caret, a click and a selection do not see what is behind it for that.
@(test)
testMarksAtALinesEndAreDrawn :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, emoji = TWEMOJI)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	MARKED :: "a\u0903"
	FontsTest_settle(&test, MARKED)
	text := FontsTest_frameWrapped(&test, MARKED + "a", 0)
	first := text.entry.leadFont == ctx.fonts[.Regular]
	testing.expect(t, first, "expected the client's own font first")
	width := int(textSize(text).x) - LETTER
	testing.expectf(t, width > LETTER, "expected a mark that takes room, got %d", width - LETTER)
	line := int(lineHeight(ctx))
	expected := FontsTest_pixels(&test, 0, 0, width, line)
	marked := pieceRangeBox(ctx, text.entry, text.entry.layout.pieces[0], 0, len(MARKED))
	for wrapW in ([?]int{0, width}) {
		for str in ([?]string{MARKED, MARKED + "\nb", MARKED + " bb"}) {
			text = FontsTest_frameWrapped(&test, str, f32(wrapW))
			if str == MARKED || wrapW > 0 {
				testing.expect_value(t, int(textSize(text).x), width)
			}
			testing.expectf(
				t,
				slice.equal(FontsTest_pixels(&test, 0, 0, width, line), expected),
				"expected the mark in %q",
				str,
			)
			end := marked.x + marked.w
			if str[len(MARKED):] != " bb" || wrapW > 0 {
				testing.expect_value(t, caretRect(ctx, text, len(MARKED)).x, end)
			}
			testing.expect_value(t, textOffsetAtPoint(ctx, text, {end - 2, 5}), len(MARKED))
			expectClicksInside(t, ctx, text)
			// Beside the line is behind its spaces and before a newline.
			lineEnd, _ := textLineEnd(text.entry, 0)
			testing.expect_value(t, textOffsetAtPoint(ctx, text, {200, 5}), lineEnd)
			box := pieceRangeBox(ctx, text.entry, text.entry.layout.pieces[0], 0, len(MARKED))
			testing.expect_value(t, box, marked)
		}
	}
	text = textGet(ctx, 0, .Regular, MARKED + "\nbbbbbb", f32(width), .Message)
	lines := []string{MARKED, "bbbb", "bb"}
	testing.expect(t, slice.equal(linesOf(ctx, text), lines), "expected the next line's own width")

	// Led by a font without a space, where that is one cluster with the emoji before it.
	for str in ([?]string{"ก ☺︎", "త ☺️", "త 👍\u0301"}) {
		before := strings.concatenate({str, "a"}, context.temp_allocator)
		FontsTest_settle(&test, before)
		text = FontsTest_frameWrapped(&test, before, 0)
		at := caretRect(ctx, text, len(str)).x
		pixels := FontsTest_pixels(&test, 0, 0, int(at), line)
		text = FontsTest_frameWrapped(&test, str, 0)
		testing.expectf(
			t,
			slice.equal(FontsTest_pixels(&test, 0, 0, int(at), line), pixels),
			"expected all of %q",
			str,
		)
		expectClicksInside(t, ctx, text)
		testing.expect_value(t, textOffsetAtPoint(ctx, text, {200, 5}), len(str))
	}
}

// Every pixel of the lines and beside them: a click is at a place where a character begins or the
// text ends.
@(private = "file")
expectClicksInside :: proc(t: ^testing.T, ctx: ^Context, text: Text, loc := #caller_location) {
	boundaries := make([]bool, len(text.str) + 1, context.temp_allocator)
	boundaries[len(text.str)] = true
	for start := 0; start < len(text.str); start = graphemeEnd(text.str, start) {
		boundaries[start] = true
	}
	for index in 0 ..< len(textPieces(ctx, text.entry)) {
		y := (f32(index) + 0.5) * text.entry.layout.lineSkip
		for x in -5 ..= int(textSize(text).x) + 20 {
			offset := textOffsetAtPoint(ctx, text, {f32(x), y})
			testing.expectf(
				t,
				offset <= len(text.str) && boundaries[offset],
				"expected a click at %d, line %d of %q in %d elsewhere than at byte %d",
				x,
				index,
				text.str,
				text.entry.wrapW,
				offset,
				loc = loc,
			)
		}
	}
}

// Where a line begins inside of a character, a click beside it does not put the caret there.
@(test)
testClicksStayBetweenCharacters :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	beginFrame(ctx)
	for str in ([?]string{" \u200c👍", "👩\u200d👩\u200d👩", "a \u200d👍\u20e3 \u200c"}) {
		for width in 2 ..= 40 {
			text := textGet(ctx, 0, .Regular, str, f32(width), .Message)
			expectClicksInside(t, ctx, text)
		}
	}
}

// Fonts that arrive are for the texts that miss them, not for a page of others.
@(test)
testNewFontsLeaveOtherTextsAlone :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	other := textGet(ctx, 1, .Regular, "ab cd ef", 50).entry
	places := raw_data(other.layout.places)
	missing := textGet(ctx, 2, .Regular, "\u4e10 \u4e11", 500).entry
	width := missing.layout.size.x
	FontsTest_settle(&test, "\u4e10", "\u4e11")
	_ = textGet(ctx, 1, .Regular, "ab cd ef", 50)
	_ = textGet(ctx, 2, .Regular, "\u4e10 \u4e11", 500)
	testing.expect(t, raw_data(other.layout.places) == places, "expected it not laid out again")
	testing.expect(t, missing.layout.size.x > width, "expected the characters of the new fonts")
}
