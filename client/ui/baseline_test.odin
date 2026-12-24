package ui

import "core:slice"
import "core:strings"
import "core:testing"
import "../systemfont/testfont"
import ttf "vendor:sdl3/ttf"

// Letters of all fonts stand on one line (#391). The letters of the tests' fonts are boxes that
// stand on their font's baseline and are equally high, so whatever a text is drawn with, it has to
// light the rows that an "a" of the embedded font does.

// The embedded font's in the tests here: with less or more room above its letters than the
// system's fonts have, which is 800.
@(private = "file")
ASCENTS :: [?]int{600, 1000}

@(private = "file")
TWEMOJI :: #load("../assets/fonts/Twemoji-Mozilla.ttf")

@(private = "file")
INTER :: #load("../assets/fonts/InterVariable.ttf")

@(private = "file")
WHITE :: Color{255, 255, 255, 255}

@(private = "file")
Baseline_init :: proc(test: ^FontsTest, ascent: int, emoji: []u8 = nil) {
	characters := make([dynamic]rune, context.temp_allocator)
	for char in rune(' ') ..= '~' {
		append(&characters, char)
	}
	append(&characters, '…')
	letters := testfont.build(
		characters[:],
		TEST_EMBEDDED_ADVANCE,
		allocator = context.temp_allocator,
		ascent = ascent,
	)
	FontsTest_init(test, emoji = emoji, letters = letters)
}

// The rows that are lit in the columns from x to before end, false if some lit column has others.
@(private = "file")
litRows :: proc(test: ^FontsTest, x, end: int) -> (top, bottom: int, same: bool) {
	HEIGHT :: 80
	width := end - x
	pixels := FontsTest_pixels(test, x, 0, width, HEIGHT)
	top, same = -1, true
	for column in 0 ..< width {
		first, last := -1, -1
		for row in 0 ..< HEIGHT {
			if pixels[row * width + column].r > 128 {
				first = first < 0 ? row : first
				last = row
			}
		}
		if first < 0 {
			continue
		}
		if top < 0 {
			top, bottom = first, last
		}
		same &&= first == top && last == bottom
	}
	return
}

// Lays a line out as the other kind of SDL3_ttf does than the one that is installed: letters of
// fallbacks on the ascent of the text's first font instead of their own, or the reverse.
@(private = "file")
layLineOtherwise :: proc(text: ^ttf.Text) {
	data := text.internal
	if data.num_clusters == 0 {
		return
	}
	above := i32(lineAbove(text))
	first := ttf.GetFontAscent(data.font)
	top, bottom: i32 = 0, ttf.GetFontHeight(data.font)
	letters := data.ops[:data.num_ops]
	for &letter in letters {
		move := first - ttf.GetFontAscent(letter.copy.glyph_font)
		letter.copy.dst.y += (installedKeepsAscents ? move : -move) - above
		top = min(top, letter.copy.dst.y)
		bottom = max(bottom, letter.copy.dst.y + letter.copy.dst.h)
	}
	for &letter in letters {
		letter.copy.dst.y -= top
	}
	for &cluster in data.clusters[:data.num_clusters] {
		cluster.rect.y = -top
	}
	data.h = bottom - top
}

@(private = "file", thread_local)
installedKeepsAscents: bool

// With a letter of one system font, with two scripts, which the embedded font leads, with one that
// its own font leads, alone and with letters that this one lacks, and from right to left.
@(private = "file")
MIXED := [?]string{"a\u4e00", "\u4e00", "aกาb न", "नम", "aनम b", "กา.", "aשb", "ש", "ש\u4e00ก न"}

@(test)
testLettersOfAllFontsStandOnOneLine :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	defer layLineTestHook = nil
	for ascent in ASCENTS {
		pictures: [2][len(MIXED)][][4]u8
		for &picture, library in pictures {
			layLineTestHook = library == 0 ? nil : layLineOtherwise
			test: FontsTest
			Baseline_init(&test, ascent)
			defer FontsTest_destroy(&test)
			ctx := &test.ctx
			FontsTest_settle(&test, ..MIXED[:])
			if library == 0 {
				installedKeepsAscents = ctx.systemFonts.ownAscents
			}
			keeps := library == 0 ? installedKeepsAscents : !installedKeepsAscents
			testing.expect_value(t, ctx.systemFonts.ownAscents, keeps)

			plain := FontsTest_frameWrapped(&test, "a", 0)
			top, bottom, _ := litRows(&test, 0, 2000)
			size, caret := textSize(plain).y, caretRect(ctx, plain, 0)
			for str, index in MIXED {
				text := FontsTest_frameWrapped(&test, str, 0)
				first, last, same := litRows(&test, 0, 2000)
				testing.expectf(
					t,
					same && first == top && last == bottom,
					"%d, %q: rows %d to %d, not %d to %d",
					ascent,
					str,
					first,
					last,
					top,
					bottom,
				)
				// It is as high as any other, and so are its carets and selections.
				testing.expect_value(t, textSize(text).y, size)
				testing.expect_value(t, textHeight(ctx, text), textHeight(ctx, plain))
				for _, offset in str {
					at := caretRect(ctx, text, offset)
					testing.expect_value(t, [2]f32{at.y, at.h}, [2]f32{caret.y, caret.h})
					if !text.entry.bothWays {
						hit := textOffsetAtPoint(ctx, text, {at.x + 1, at.y + at.h / 2})
						testing.expect_value(t, hit, offset)
					}
				}
				box := pieceRangeBox(ctx, text.entry, textPieces(ctx, text.entry)[0], 0, 1)
				testing.expect_value(t, [2]f32{box.y, box.h}, [2]f32{caret.y, caret.h})
				picture[index] = slice.clone(FontsTest_pixels(&test, 0, 0, 200, 80))
			}
		}
		for str, index in MIXED {
			same := slice.equal(pictures[0][index], pictures[1][index])
			testing.expectf(t, same, "%d, %q: another picture with the other library", ascent, str)
			delete(pictures[0][index])
			delete(pictures[1][index])
		}
	}
}

// A letter that reaches above or below its line makes a text higher, so nothing cuts it off, and an
// emoji is where it is beside the embedded font's letters.
@(test)
testWhatReachesOutHasRoom :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	for ascent in ASCENTS {
		test: FontsTest
		Baseline_init(&test, ascent, TWEMOJI)
		defer FontsTest_destroy(&test)
		ctx := &test.ctx

		texts := [?]string{"a\u5e95", "\u5e95 न", "न\u5e95ก", "ש\u5e95", "a\na\u5e95", "ש\n\u5e95"}
		FontsTest_settle(&test, ..texts[:])
		for str in texts {
			text := FontsTest_frameWrapped(&test, str, 0)
			pixels := FontsTest_pixels(&test, 0, 0, 200, 100)
			last: int
			for pixel, at in pixels {
				last = pixel.r > 128 ? at / 200 : last
			}
			size, plain := textSize(text).y, textSize(textGet(ctx, 0, .Regular, "a")).y
			testing.expectf(t, size > plain, "%d, %q: expected more room", ascent, str)
			testing.expectf(t, f32(last) == size - 1, "%d, %q: %d of %v", ascent, str, last, size)
			testing.expect(t, textHeight(ctx, text) >= size, "expected a field with that room")
		}

		pictures: [2][][4]u8
		for str, index in ([?]string{"a👍", "न👍"}) {
			FontsTest_settle(&test, str)
			text := FontsTest_frameWrapped(&test, str, 0)
			x := int(caretRect(ctx, text, len(str) - len("👍")).x)
			pictures[index] = FontsTest_pixels(&test, x, 0, 24, 40)
		}
		testing.expectf(t, slice.equal(pictures[0], pictures[1]), "%d: an emoji moved", ascent)
	}
}

// A text is as high with the system's fonts as it was while they were looked for, so nothing moves
// when they come. Two things need more room then: letters that reach out of a line, and the lines
// of a text led by a font of the system that wants them further from each other. The message one
// reads stays where it is.
@(test)
testRowsStayWhenFontsCome :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	for ascent in ASCENTS {
		test: FontsTest
		Baseline_init(&test, ascent)
		defer FontsTest_destroy(&test)
		ctx := &test.ctx

		// Of each text in one line, and between two others with the room that its font wants
		// between lines taken off.
		heightsOf :: proc(
			t: ^testing.T,
			test: ^FontsTest,
		) -> (
			heights: [len(MIXED)][2]f32,
			missing: int,
		) {
			ctx := &test.ctx
			beginFrame(ctx)
			for str, index in MIXED {
				lines := strings.concatenate({"a\n", str, " a a a a\na"}, context.temp_allocator)
				one := textGet(ctx, 0, .Regular, str)
				wrapped := textGet(ctx, 60, .Regular, lines, 0, .Message)
				pieces := textPieces(ctx, wrapped.entry)
				wanted := wrapped.entry.layout.lineSkip - lineHeight(ctx)
				if wrapped.entry.leadFont == ctx.fonts[.Regular] {
					testing.expect_value(t, wanted, 0)
				}
				wanted *= f32(pieces[len(pieces) - 1].line)
				heights[index] = {textHeight(ctx, one), textHeight(ctx, wrapped) - wanted}
				missing += int(one.entry.missesFonts)
			}
			endFrame(ctx)
			return
		}
		before, missing := heightsOf(t, &test)
		testing.expect_value(t, missing, len(MIXED))
		FontsTest_settle(&test, ..MIXED[:])
		after: [len(MIXED)][2]f32
		after, missing = heightsOf(t, &test)
		testing.expect_value(t, missing, 0)
		testing.expect_value(t, after, before)

		// Each other message has a letter that reaches below its line.
		units: [40]TranscriptUnit
		for &unit, index in units {
			unit = {key = u64(index + 1), text = index % 2 == 0 && index < 20 ? "\u5e95" : "a"}
			unit.color = WHITE
		}
		chat :: proc(test: ^FontsTest, units: []TranscriptUnit) -> (contentH: f32, view: [][4]u8) {
			ctx := &test.ctx
			beginFrame(ctx)
			fillRect(ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
			_ = transcript(ctx, ID(4), {0, 0, 300, 100}, units)
			endFrame(ctx)
			return scrollState(ctx, ID(4)).contentH, FontsTest_pixels(test, 0, 0, 200, 100)
		}
		_, _ = chat(&test, units[:])
		scroll := scrollState(ctx, ID(4))
		scroll.pendingDelta = lineHeight(ctx) * 25.5 - scroll.offset
		height, view := chat(&test, units[:])
		testing.expect(t, !scroll.stick && ctx.systemFonts.loader.waiting, "expected a look back")
		for _ in 0 ..< 100 {
			if !ctx.systemFonts.loader.waiting {
				break
			}
			FontsTest_answer(&test)
			_, _ = chat(&test, units[:])
		}
		higher, same := chat(&test, units[:])
		testing.expectf(t, higher > height, "%d: expected more room, %v high", ascent, higher)
		testing.expectf(t, slice.equal(view, same), "%d: what one reads moved", ascent)
	}
}

// A row for a label is often no higher than a line, and letters that reach out of that are not cut
// off. One that hangs far below it is, before it covers the rows around it.
@(test)
testLabelsHaveRoomForTheirLetters :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	rowsOf :: proc(test: ^FontsTest, str: string, r: Rect) -> (rows: [100]int) {
		ctx := &test.ctx
		beginFrame(ctx)
		fillRect(ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
		label(ctx, r, str, WHITE)
		endFrame(ctx)
		for pixel, at in FontsTest_pixels(test, 0, 0, 200, len(rows)) {
			rows[at / 200] += int(pixel.r > 0)
		}
		return
	}
	line := lineHeight(ctx)
	row := Rect{0, 40, 200, line}
	higher := Rect{0, 20, 200, line + 40}
	ctx.theme.fontSize = 15
	rooms := [?][2]f32{{1, 2}, {1.25, 3}, {1.5, 3}, {2, 4}}
	for pair in rooms {
		testing.expect(t, setScale(ctx, 3) && setScale(ctx, pair[0]), "expected this size")
		// Fewer cut off letters of Telugu, Kannada and Burmese, more touch the rows around it.
		testing.expect_value(t, labelRoom(lineHeight(ctx)), pair[1])
	}
	line = lineHeight(ctx)
	row, higher = Rect{0, 40, 400, line}, Rect{0, 20, 400, line + 40}
	TALL :: "\u1ec2 \u1eac" // Vietnamese letters with two marks
	testing.expect(t, textSize(textGet(ctx, 0, .Regular, TALL)).y > line, "expected more room")
	testing.expect_value(t, rowsOf(&test, TALL, row), rowsOf(&test, TALL, higher))

	FontsTest_destroy(&test)
	letters := testfont.build({'e'}, 500, allocator = context.temp_allocator, foot = 1500)
	FontsTest_init(&test, enable = false, letters = letters)
	line = lineHeight(ctx)
	room := labelRoom(line)
	testing.expect_value(t, room, 2)
	for y in ([?]f32{40, 40.25, 40.5, 40.75}) {
		rows := rowsOf(&test, "e", {0, y, 200, line})
		first, last := -1, -1
		for count, at in rows {
			first = count > 0 && first < 0 ? at : first
			last = count > 0 ? at + 1 : last
		}
		testing.expectf(t, f32(first) - (y - room) < 1, "from %d, the row is at %v", first, y)
		testing.expectf(t, y + line + room - f32(last) < 1, "to %d, the row is at %v", last, y)
		isNear := f32(first) >= y - room && f32(last) <= y + line + room
		testing.expectf(t, isNear, "ink from %d to %d, the row begins at %v", first, last, y)
	}
}

// A first character that does not show has no place, and so says nothing of where its line is.
@(test)
testAFirstCharacterMayNotShow :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	HIDDEN :: "\u200b\u200d"
	for ascent in ([?]int{0, 600}) { // 0: Inter, with letters that have marks above the line
		test: FontsTest
		if ascent == 0 {
			FontsTest_init(&test, letters = INTER)
		} else {
			Baseline_init(&test, ascent)
		}
		defer FontsTest_destroy(&test)
		texts := [?]string{"\u1ec2gjp ש", "\u1ec2gjp \u4e00", "a\u4e00", "ש\u4e00", "न\u4e00"}
		FontsTest_settle(&test, ..texts[:])
		for str in texts {
			hidden := strings.concatenate({HIDDEN, str}, context.temp_allocator)
			plain := FontsTest_frameWrapped(&test, str, 0)
			before := FontsTest_pixels(&test, 0, 0, 200, 80)
			text := FontsTest_frameWrapped(&test, hidden, 0)
			after := FontsTest_pixels(&test, 0, 0, 200, 80)
			testing.expect_value(t, text.entry.layout.top, plain.entry.layout.top)
			testing.expect_value(t, textSize(text), textSize(plain))
			testing.expectf(t, slice.equal(before, after), "%d, %q: another picture", ascent, str)
		}
	}
}

// With a font whose lines are much lower than the embedded one's, and letters that are higher than
// both: carets and clicks go by the embedded one's all the same, also where no letter is.
@(test)
testCaretsAreAsHighAsTheLine :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	Baseline_init(&test, 500)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx
	LOW :: "\u0d2e"
	texts := [?]string{LOW + "\n", LOW + "\n" + LOW, LOW + " \u061f", "\u200e\u034fa" + LOW}
	FontsTest_settle(&test, ..texts[:])
	line := lineHeight(ctx)
	for str, index in texts {
		text := FontsTest_frameWrapped(&test, str, 0)
		testing.expect_value(t, text.entry.bothWays, index == 2)
		isLed := text.entry.leadFont != ctx.fonts[.Regular]
		testing.expectf(t, isLed, "%q: expected its script's font first", str)
		testing.expect(t, f32(ttf.GetFontHeight(text.entry.leadFont)) < line / 2, "expected it low")
		for offset := 0; offset <= len(str); offset = nextGraphemeBoundary(str, offset) {
			testing.expect_value(t, caretRect(ctx, text, offset).h, line)
			if offset == len(str) {
				break
			}
		}
	}
	// The first two do not show, and one of them has an empty box in the corner that no click hits.
	text := FontsTest_frameWrapped(&test, texts[3], 0)
	at := caretRect(ctx, text, len(texts[3]))
	hit := textOffsetAtPoint(ctx, text, {at.x - 2, at.h / 2})
	testing.expect_value(t, hit, len(texts[3]))
}

// Where the system's font has the room above its letters that the embedded one has, both kinds of
// SDL3_ttf do the same, and it says nothing about which one this is.
@(test)
testEqualFontsTellNothing :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	Baseline_init(&test, 800)
	defer FontsTest_destroy(&test)
	FontsTest_settle(&test, "a\u4e00")
	testing.expect(t, test.ctx.systemFonts.fonts[0].font != nil, "expected a font of the system")
	testing.expect(t, !test.ctx.systemFonts.ownAscents, "expected no answer")
}

// SDL3_ttf lays the lines it keeps out again when one of their fonts gets a fallback, as the font
// of a script does once it leads a text.
@(test)
testKeptLinesStayOnTheLine :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	for ascent in ASCENTS {
		test: FontsTest
		Baseline_init(&test, ascent)
		defer FontsTest_destroy(&test)

		TWO :: "aกา न"
		FontsTest_settle(&test, TWO)
		_ = FontsTest_frameWrapped(&test, TWO, 0)
		before := slice.clone(FontsTest_pixels(&test, 0, 0, 200, 80), context.temp_allocator)
		text := FontsTest_frameWrapped(&test, "न", 0)
		leads := text.entry.leadFont != test.ctx.fonts[.Regular]
		testing.expect(t, leads, "expected Devanagari's font first")
		_ = FontsTest_frameWrapped(&test, TWO, 0)
		after := FontsTest_pixels(&test, 0, 0, 200, 80)
		testing.expectf(t, slice.equal(before, after), "%d: expected no letter moved", ascent)
	}
}

// Lines in a font that needs more room between them than the embedded one get that, and what is
// selected of them has no gaps. All other lines are as far from each other as ever.
@(test)
testSelectedLinesHaveNoGaps :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	for ascent in ASCENTS {
		test: FontsTest
		Baseline_init(&test, ascent)
		defer FontsTest_destroy(&test)
		ctx := &test.ctx

		STR :: "नम\nनम\nनम"
		FontsTest_settle(&test, "नम")
		beginFrame(ctx)
		fillRect(ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
		text := textGet(ctx, 0, .Regular, STR, 0, .Message)
		fillTextRange(ctx, text, {}, 0, len(STR), WHITE)
		endFrame(ctx)
		top, bottom, _ := litRows(&test, 0, 10)
		pixels := FontsTest_pixels(&test, 5, 0, 1, 200)
		for row in top ..= bottom {
			testing.expectf(t, pixels[row].r > 128, "%d: a gap at row %d", ascent, row)
		}
		height := lineHeight(ctx)
		skip := max(height, f32(ttf.GetFontLineSkip(text.entry.leadFont)))
		testing.expect_value(t, text.entry.layout.lineSkip, skip)
		testing.expect_value(t, f32(bottom - top + 1), 2 * skip + height)
	}
}
