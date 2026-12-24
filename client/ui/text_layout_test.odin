package ui

import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Texts wrapped by HayChat beside the same ones wrapped by SDL3_ttf, which is what it used to
// draw.

@(private = "file")
TWEMOJI :: #load("../assets/fonts/Twemoji-Mozilla.ttf")
@(private = "file")
INTER :: #load("../assets/fonts/InterVariable.ttf")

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

// The same text as SDL3_ttf wraps it.
@(private = "file")
wrappedBySDL :: proc(ctx: ^Context, text: Text) -> ^ttf.Text {
	entry := text.entry
	str := entry.laidOut
	whole := ttf.CreateText(ctx.engine, entry.leadFont, raw_data(str), uint(len(str)))
	_ = ttf.SetTextDirection(whole, entry.direction)
	_ = ttf.SetTextWrapWidth(whole, entry.wrapW)
	assert(ttf.UpdateText(whole), "expected SDL3_ttf to lay the text out")
	return whole
}

// The bytes of the lines of such a text.
@(private = "file")
linesOfSDL :: proc(whole: ^ttf.Text) -> [][2]i32 {
	lines := make([dynamic][2]i32, context.temp_allocator)
	data := whole.internal
	for cluster in data.clusters[:data.num_clusters] {
		if int(cluster.line_index) >= len(lines) {
			append(&lines, [2]i32{cluster.offset, cluster.offset})
		}
		lines[cluster.line_index][1] = max(lines[cluster.line_index][1], cluster.offset)
	}
	return lines[:]
}

@(private = "file")
drawnFrame :: proc(test: ^FontsTest, text: Text, whole: ^ttf.Text) -> [][4]u8 {
	fillRect(&test.ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
	if whole != nil {
		_ = ttf.SetTextColor(whole, 255, 0, 0, 255)
		_ = ttf.DrawRendererText(whole, 0, 0)
	} else {
		drawText(&test.ctx, text, {}, {255, 0, 0, 255})
	}
	assert(SDL.FlushRenderer(test.renderer), "expected the frame drawn")
	return FontsTest_pixels(test, 0, 0, 700, 200)
}

// Where SDL3_ttf ends the same lines, everything is where it has it: every pixel, the caret at
// every byte, and what a click and a selection reach.
@(test)
testLinesAreThoseOfSDL :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	beginFrame(ctx) // For the clip
	texts, same, ends, others: int
	for round in 0 ..< 400 {
		str := randomWords(rand.int_range(1, 30))
		text := textGet(ctx, 1, .Regular, str, f32(rand.int_range(60, 600)), .Message)
		entry := text.entry
		whole := wrappedBySDL(ctx, text)
		defer ttf.DestroyText(whole)
		lines := linesOfSDL(whole)
		equal := len(lines) == len(entry.layout.pieces)
		for line, index in lines {
			equal &&= line[0] == entry.layout.pieces[index].start
			for piece, at in entry.layout.pieces {
				if piece.start == line[0] {
					ends += 1
					next := index + 1 < len(lines) ? int(lines[index + 1][0]) : len(str)
					if ours := textPieceNext(entry, at); ours != next {
						others += 1
						wide: i32
						_ = ttf.GetTextSize(lineText(ctx, entry, piece), &wide, nil)
						fmt.println(entry.wrapW, wide, ours > next ? "later" : "earlier", str[piece.start:piece.end], "|", str[line[0]:next])
					}
				}
			}
		}
		texts += 1
		if !equal {
			continue
		}
		same += 1
		loc := fmt.tprintf("%q in %d", str, entry.wrapW)

		w, h: i32
		_ = ttf.GetTextSize(whole, &w, &h)
		testing.expectf(t, textSize(text) == {f32(w), f32(h)}, "%s: %v is not %v, %v", loc, textSize(text), w, h)

		entry.mayHaveEmoji = false // SDL3_ttf leaves them out.
		drawn := slice.clone(drawnFrame(&test, text, nil), context.temp_allocator)
		testing.expectf(t, slice.equal(drawn, drawnFrame(&test, text, whole)), "%s: drawn otherwise", loc)

		sub: ttf.SubString
		for offset in 0 ..= len(str) {
			_ = ttf.GetTextSubString(whole, i32(offset), &sub)
			index := textPieceAt(ctx, entry, offset)
			if index > 0 && int(entry.layout.pieces[index - 1].end) == offset {
				continue // Where a word is torn SDL3_ttf says now one line and now the other.
			}
			caret := caretRect(ctx, text, offset)
			testing.expectf(t, caret.x == f32(sub.rect.x) && caret.y == f32(sub.rect.y) && caret.h == f32(sub.rect.h), "%s: caret at %d is %v, not %v", loc, offset, caret, sub.rect)
		}
		for _ in 0 ..< 50 {
			p := Vec2{f32(rand.int_range(-20, 650)), f32(rand.int_range(-20, int(h) + 20))}
			_ = ttf.GetTextSubStringForPoint(whole, i32(p.x), i32(p.y), &sub)
			offset := int(sub.offset)
			if offset == len(str) && p.x < f32(sub.rect.x) {
				continue // SDL3_ttf takes a gap between two letters of the last line for the end.
			}
			if sub.length > 0 && p.x > f32(sub.rect.x) + f32(sub.rect.w) / 2 {
				offset += int(sub.length)
			}
			testing.expectf(t, textOffsetAtPoint(ctx, text, p) == offset, "%s: click at %v is %d, not %d", loc, p, textOffsetAtPoint(ctx, text, p), offset)

			lo := prevGraphemeBoundary(str, rand.int_max(len(str)) + 1)
			hi := nextGraphemeBoundary(str, rand.int_range(lo, len(str)))
			index := textPieceAt(ctx, entry, lo)
			if index > 0 && int(entry.layout.pieces[index - 1].end) == lo {
				continue
			}
			count: i32
			boxes := ttf.GetTextSubStringsForRange(whole, i32(lo), i32(hi - lo), &count)
			defer SDL.free(boxes)
			reached := 0
			for piece, index in entry.layout.pieces {
				if int(piece.start) >= hi || textPieceNext(entry, index) <= lo {
					continue
				}
				box := pieceRangeBox(ctx, entry, piece, lo, hi)
				rect := boxes[min(reached, int(count) - 1)].rect
				reached += 1
				testing.expectf(t, box.y == f32(rect.y) && (rect.w == 0 || box.x == f32(rect.x) && box.w == f32(rect.w)), "%s: selected %d to %d is %v, not %v", loc, lo, hi, box, rect)
			}
			testing.expectf(t, reached == int(count), "%s: selected %d to %d is %d lines, not %d", loc, lo, hi, reached, count)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("texts", texts, "same", same, "ends", ends, "others", others)
}
