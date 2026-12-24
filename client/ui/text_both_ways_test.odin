package ui

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "../bidi"

// Texts with letters from right to left (#333), with a font whose characters are all of one width:
// a line is a row of cells, and the test says for itself which character is in which.

@(private = "file")
CELL :: 10
// Of a cell's width the ink is all but this at each side.
@(private = "file")
SIDE :: 2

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
		"a", "b", "ab", "א", "ב", "אב", "גדה", "ע", "س", "1", "23", "٣", "-", ".", ",", "(", ")", "!",
		" ", " ", " ", " ", "  ", "\n", "\n",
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
			if line.base == 1 {
				start, end = end, start
			}
			testing.expect_value(t, textOffsetAtPoint(ctx, text, {left - 3, y}), start, loc)
			testing.expect_value(t, textOffsetAtPoint(ctx, text, {right + 3, y}), end, loc)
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
