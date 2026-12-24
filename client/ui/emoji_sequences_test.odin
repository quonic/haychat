package ui

import "core:hash"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "../../common"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Emoji of several characters with the real emoji font, beside the fonts of system_fonts_test.odin,
// whose Latin letters are half as wide as an emoji.

@(private = "file")
TWEMOJI :: #load("../assets/fonts/Twemoji-Mozilla.ttf")
@(private = "file")
INTER :: #load("../assets/fonts/InterVariable.ttf")
@(private = "file")
EMOJI_WIDTH :: 20
@(private = "file")
LETTER_WIDTH :: 10

// Every kind of sequence that is one picture.
@(private = "file", rodata)
EMOJI_SEQUENCES := [?]string {
	"👍🏽", // a skin color
	"🇩🇪",
	"👩‍💻",
	"👨‍👩‍👧‍👦",
	"👩🏻‍❤️‍💋‍👨🏼",
	"1️⃣",
	"#⃣", // without the style selector that belongs in it
	"🏴\U000e0067\U000e0062\U000e0073\U000e0063\U000e0074\U000e007f", // Scotland
	"☺️",
}

// What the frame shows of one emoji by itself.
@(private = "file")
drawnAlone :: proc(test: ^FontsTest, str: string) -> [][4]u8 {
	text := FontsTest_frameWrapped(test, str, 0)
	return FontsTest_pixels(test, 0, 0, EMOJI_WIDTH, int(textSize(text).y))
}

// Draws parts and expects each sequence among them to look as it does alone, and the caret, the
// mouse and the selection to go by it as they do by an emoji of one character in its place.
@(private = "file")
expectLikePlain :: proc(
	t: ^testing.T,
	test: ^FontsTest,
	sequence: string,
	alone: [][4]u8,
	parts: []string,
	wrapW: f32 = 0,
	loc := #caller_location,
) {
	PLAIN :: "🦀"
	ctx := &test.ctx
	plainParts := slice.clone(parts, context.temp_allocator)
	for &part in plainParts {
		part = part == sequence ? PLAIN : part
	}
	plainStr := strings.concatenate(plainParts, context.temp_allocator)
	plain := textGet(ctx, 0, .Regular, plainStr, wrapW, .Message)
	str := strings.concatenate(parts, context.temp_allocator)
	text := FontsTest_frameWrapped(test, str, wrapW)
	testing.expectf(
		t,
		textSize(text) == textSize(plain),
		"expected %q in %v, got %v",
		str,
		textSize(plain),
		textSize(text),
		loc = loc,
	)

	start, plainStart: int
	for part, index in parts {
		end, plainEnd := start + len(part), plainStart + len(plainParts[index])
		defer start, plainStart = end, plainEnd
		if part != sequence {
			continue
		}
		testing.expectf(
			t,
			caretRect(ctx, text, start) == caretRect(ctx, plain, plainStart) &&
			caretRect(ctx, text, end) == caretRect(ctx, plain, plainEnd),
			"expected the caret around byte %d to %d of %q where it is in %q",
			start,
			end,
			str,
			plainStr,
			loc = loc,
		)
		count: i32
		boxes := ttf.GetTextSubStringsForRange(text.ptr, i32(start), i32(len(part)), &count)
		defer SDL.free(boxes)
		if !testing.expect(t, count > 0, "expected a box to select", loc = loc) {
			continue
		}
		box := boxes[count - 1].rect // After one for the end of the line before, without a width
		testing.expectf(
			t,
			box.w == EMOJI_WIDTH && (count == 1 || boxes[0].rect.w == 0),
			"expected byte %d of %q as wide as an emoji, got %v",
			start,
			str,
			box,
			loc = loc,
		)
		h := len(alone) / EMOJI_WIDTH
		testing.expectf(
			t,
			slice.equal(FontsTest_pixels(test, int(box.x), int(box.y), EMOJI_WIDTH, h), alone),
			"expected the picture at byte %d of %q as it is alone",
			start,
			str,
			loc = loc,
		)
		y := f32(box.y + 5)
		testing.expect_value(t, textOffsetAtPoint(text, {f32(box.x + 5), y}), start, loc)
		testing.expect_value(t, textOffsetAtPoint(text, {f32(box.x + 15), y}), end, loc)
	}
}

@(test)
testEmojiSequencesAreOnePicture :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, emoji = TWEMOJI)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx
	FontsTest_settle(&test, "न")

	for str in EMOJI_SEQUENCES {
		alone := drawnAlone(&test, str)
		_, first := utf8.decode_rune_in_string(str)
		testing.expectf(
			t,
			str == "☺️" || !slice.equal(alone, drawnAlone(&test, str[:first])),
			"expected %q to be another picture than its first character",
			str,
		)
		// Among them after a newline and in a text led by a script's font.
		for before in ([?]string{"", "ab", str, "\n", "न"}) {
			for after in ([?]string{"", "cd", str, "\n"}) {
				expectLikePlain(t, &test, str, alone, {before, str, after})
			}
		}
	}
}

// Where a line ends, and where a text is cut to fit, goes by the pictures.
@(test)
testEmojiSequencesWrapAndFit :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, emoji = TWEMOJI)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	for str in EMOJI_SEQUENCES {
		alone := drawnAlone(&test, str)
		five := []string{str, str, str, str, str}
		expectLikePlain(t, &test, str, alone, five, 3 * EMOJI_WIDTH + 5)
		words := []string{"abc ", str, " def ", str, str, " ghi", str}
		for width in 4 ..= 14 {
			expectLikePlain(t, &test, str, alone, words, f32(width * LETTER_WIDTH + 5))
		}

		// A line narrower than an emoji tears it apart, below an empty one. It is still whole.
		for width in 4 ..= 14 {
			_ = FontsTest_frameWrapped(&test, str, f32(width))
			line := int(lineHeight(ctx))
			torn := FontsTest_pixels(&test, 0, line, EMOJI_WIDTH, len(alone) / EMOJI_WIDTH)
			testing.expectf(t, slice.equal(torn, alone), "expected all of %q in %d", str, width)
		}

		whole := strings.concatenate(five, context.temp_allocator)
		text := textGet(ctx, 0, .Regular, whole, 3 * EMOJI_WIDTH + 5, .Message)
		testing.expect_value(t, textHeight(ctx, text), 2 * lineHeight(ctx))
		fitted := textFitted(ctx, .Regular, whole, 3 * EMOJI_WIDTH + LETTER_WIDTH + 5)
		expected := strings.concatenate({whole[:3 * len(str)], "…"}, context.temp_allocator)
		testing.expect_value(t, fitted, expected)
	}
}

// A sequence that the emoji font does not have is a picture for each part, all of one character to
// the caret.
@(test)
testUnknownEmojiSequences :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, emoji = TWEMOJI)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	Unknown :: struct {
		str:   string,
		parts: []string,
	}
	unknown := [?]Unknown {
		{"👩‍🦀", {"👩", "🦀"}},
		{"👩🏽‍🦀🏽", {"👩🏽", "🦀", "🏽"}},
		{"👨‍👩‍👧‍🦀", {"👨", "👩", "👧", "🦀"}},
		{"🇽🇽", {"🇽", "🇽"}},
		{"🏴\U000e0075\U000e0073\U000e0074\U000e0078\U000e007f", {"🏴"}}, // Texas
	}
	for sequence in unknown {
		for after in ([?]string{"", "cd"}) {
			whole := strings.concatenate({"ab", sequence.str, after}, context.temp_allocator)
			end := 2 + len(sequence.str)
			for part, index in sequence.parts {
				alone := drawnAlone(&test, part)
				text := FontsTest_frameWrapped(&test, whole, 0)
				x := 2 * LETTER_WIDTH + index * EMOJI_WIDTH
				testing.expectf(
					t,
					slice.equal(
						FontsTest_pixels(&test, x, 0, EMOJI_WIDTH, len(alone) / EMOJI_WIDTH),
						alone,
					),
					"expected %q as picture %d of %q",
					part,
					index,
					whole,
				)
				for step in 0 ..< 4 {
					offset := textOffsetAtPoint(text, {f32(x + step * 5), 5})
					testing.expectf(
						t,
						offset == 2 || offset == end,
						"expected no caret inside of %q, got one at byte %d",
						whole,
						offset,
					)
				}
			}
			crabs := strings.repeat("🦀", len(sequence.parts), context.temp_allocator)
			plain := strings.concatenate({"ab", crabs, after}, context.temp_allocator)
			testing.expect_value(
				t,
				caretRect(ctx, textGet(ctx, 0, .Regular, whole, 0, .Message), end),
				caretRect(
					ctx,
					textGet(ctx, 0, .Regular, plain, 0, .Message),
					len(plain) - len(after),
				),
			)
		}
	}

	// A part that only a font of the system has comes from there.
	FLUTE :: "👩‍\U0001fa88"
	testing.expect(t, !isEmoji(ctx, .Regular, '\U0001fa88'), "expected no flute in the emoji font")
	FontsTest_settle(&test, FLUTE)
	text := FontsTest_frameWrapped(&test, FLUTE, 0)
	testing.expect_value(t, textSize(text).x, EMOJI_WIDTH + 20)
	flute := FontsTest_pixels(&test, EMOJI_WIDTH + 5, 8, 10, 5)
	testing.expect(
		t,
		slice.all_of(flute, [4]u8{255, 0, 0, 255}),
		"expected the system font's character in the text's color",
	)
}

// The part of a frame with only str in it that one emoji and what is on it can reach.
@(private = "file")
drawnWhole :: proc(test: ^FontsTest, str: string) -> [][4]u8 {
	_ = FontsTest_frameWrapped(test, strings.concatenate({"  ", str}, context.temp_allocator), 0)
	return FontsTest_pixels(test, 0, 0, 250, 50)
}

// Names may differ in nothing but a mark on an emoji (common.nameProblem allows it): both the mark
// and the picture show.
@(test)
testMarksOnEmojiAreDrawn :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)

	bases := [?]string {
		"☺\ufe0f", "❤\ufe0f", "👍", "👍🏽", "🇩🇪", "👩\u200d💻", "1\ufe0f\u20e3", "👩\u200d🦀", "🧿",
	}
	SLASH :: "\u0338" // The one that goes over the picture
	marks := [?]string{"\u0301", "\u0308", SLASH, "\u20dd", "\u0301\u0308"}
	for base in bases {
		plain := drawnWhole(&test, base)
		marked: [len(marks)][][4]u8
		for mark, index in marks {
			str := strings.concatenate({base, mark}, context.temp_allocator)
			testing.expect_value(t, common.nameProblem(str), "")
			marked[index] = drawnWhole(&test, str)
			for other, otherIndex in marked[:index] {
				testing.expectf(
					t,
					!slice.equal(marked[index], other),
					"expected %q to differ from the same with %q",
					str,
					marks[otherIndex],
				)
			}
			if index > 2 {
				continue // It needs a higher line.
			}
			lit, kept, more: int
			for pixel, place in plain {
				lit += int(pixel != {0, 0, 0, 255})
				kept += int(pixel != {0, 0, 0, 255} && marked[index][place] == pixel)
				more += int(pixel == {0, 0, 0, 255} && marked[index][place] != pixel)
			}
			testing.expectf(
				t,
				mark == SLASH ? lit - kept > 15 : more > 0 && kept * 10 > lit * 9,
				"expected the picture of %q below a mark in %q, got %d of %d pixels and %d more",
				base,
				str,
				kept,
				lit,
				more,
			)
		}
	}
	// The text's font has this one, but not in color.
	testing.expect_value(t, textLaidOut(&test.ctx, .Regular, "❤\u0301"), "❤\u0301")
}

// What is left of an emoji without what is known not to show: two that have the same left may look
// the same.
@(private = "file")
emojiShown :: proc(cluster: string) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for char in cluster {
		switch char {
		case '\u034f', 0xe0020 ..= 0xe007f: // Nothing shows them. A region without a flag is a 🏴.
		case '\ufe0e', '\ufe0f': // Of nearly every emoji there is only the picture.
		case '\u200d': // Emoji that make no picture together stand side by side, joined or not.
		case '\u20e3': // The emoji font has it without a picture: a space but on a digit, once.
		case:
			strings.write_rune(&builder, char)
		}
	}
	return strings.to_string(builder)
}

// Whatever people make of an emoji, it looks like another only where that is known.
@(test)
testEmojiLookDifferent :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)

	bases := [?]string{"👩", "🦀", "☺", "❤", "👍", "🇩", "🇪", "🏴", "1\ufe0f\u20e3", "#\u20e3"}
	more := [?]string {
		"👩", "💻", "🇩", "🇪", "🏽", "🏻", "\u200d", "\u200d", "\ufe0f", "\ufe0e", "\u20e3", "\u0301",
		"\u0301", "\u0308", "\u20dd", "\u034f", "\U000e0067",
	}
	seen: map[u64]string
	defer {
		for _, str in seen {
			delete(str)
		}
		delete(seen)
	}
	for _ in 0 ..< 3000 {
		builder := strings.builder_make(context.temp_allocator)
		strings.write_string(&builder, rand.choice(bases[:]))
		for _ in 0 ..< rand.int_max(6) {
			strings.write_string(&builder, rand.choice(more[:]))
		}
		str := strings.to_string(builder)
		str = str[:graphemeEnd(str, 0)]
		drawn := hash.fnv64a(slice.to_bytes(drawnWhole(&test, str)))
		if other, found := seen[drawn]; found {
			testing.expectf(
				t,
				emojiShown(str) == emojiShown(other),
				"expected %q to look different from %q",
				str,
				other,
			)
		} else {
			seen[drawn] = strings.clone(str)
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, len(seen) > 200, "expected many different emoji, got %d", len(seen))
}

// Two names that common.nameProblem allows look the same only where that is known: a joiner that
// joins nothing and the style that an emoji has anyway show nothing. No keycap or skin color is
// left that only makes a gap (#347).
@(test)
testClearNamesLookDifferent :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, emoji = TWEMOJI, letters = INTER)
	defer FontsTest_destroy(&test)

	pieces := [?]string {
		"Bob", "a", "1", "#", "👩", "👍", "\u261d", "🦀", "❤", "\u20e3", "\u20e3", "🏽", "🏿", "\ufe0f",
		"\u200d",
	}
	seen: map[u64]string
	defer {
		for _, str in seen {
			delete(str)
		}
		delete(seen)
	}
	shown :: proc(name: string) -> string {
		left, _ := strings.remove_all(name, "\ufe0f", context.temp_allocator)
		left, _ = strings.remove_all(left, "\u200d", context.temp_allocator)
		return left
	}
	for _ in 0 ..< 6000 {
		builder := strings.builder_make(context.temp_allocator)
		for _ in 0 ..= rand.int_max(4) {
			strings.write_string(&builder, rand.choice(pieces[:]))
		}
		name := strings.to_string(builder)
		if len(common.nameProblem(name)) == 0 {
			drawn := hash.fnv64a(slice.to_bytes(drawnWhole(&test, name)))
			if other, found := seen[drawn]; found {
				testing.expectf(
					t,
					shown(name) == shown(other),
					"expected %q to look different from %q",
					name,
					other,
				)
			} else {
				seen[drawn] = strings.clone(name)
			}
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, len(seen) > 200, "expected many different names, got %d", len(seen))
}

// Without stand-ins, texts are laid out and drawn as they are: where the text's font has them, or
// that of the script that leads the text, or SDL3_ttf draws emoji itself, which looks the same from
// here (standInWidth).
@(test)
testNoStandInsThatWouldShow :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	STR :: "👍🏽 🇩🇪 ☺\ufe0f"
	for stand in ([?]rune{'\U0001f9ff', '\u23eb'}) {
		test: FontsTest
		FontsTest_init(&test, emoji = TWEMOJI, more = {stand})
		defer FontsTest_destroy(&test)
		testing.expect_value(t, test.ctx.standInWidths[.Regular], 0)
		text := FontsTest_frameWrapped(&test, STR, 0)
		testing.expect_value(t, string(cstring(text.ptr.text)), STR)
	}

	test: FontsTest
	FontsTest_init(&test, emoji = TWEMOJI)
	defer FontsTest_destroy(&test)
	testing.expect_value(t, test.ctx.standInWidths[.Regular], EMOJI_WIDTH)
	// Thai's font has none of the stand-ins, Telugu's has one.
	for script in ([?]string{"ก", "త"}) {
		str := strings.concatenate({STR, script}, context.temp_allocator)
		before := textGet(&test.ctx, 7, .Regular, str)
		testing.expect(t, string(cstring(before.ptr.text)) != str, "expected stand-ins without the font")
		FontsTest_settle(&test, str)
		text := textGet(&test.ctx, 7, .Regular, str)
		testing.expect(
			t,
			ttf.GetTextFont(text.ptr) != test.ctx.fonts[.Regular],
			"expected the script's font first",
		)
		laidOut := string(cstring(text.ptr.text))
		thai := script == "ก"
		testing.expect(t, (laidOut != str) == thai, "expected stand-ins with Thai only")
		// The same object goes back to the embedded font.
		text = textGet(&test.ctx, 7, .Regular, STR)
		testing.expect(t, string(cstring(text.ptr.text)) != STR, "expected stand-ins again")
	}
}

// Whatever people write, what is laid out is as long as the text, and only sequences are touched.
@(test)
testTextLaidOutKeepsItsLength :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, emoji = TWEMOJI)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	same := [?]string {
		"",
		"plain 1 2 #",
		"👍 🦀",
		"©️ ™️", // The text's font has them, and in the emoji font they are nearly black.
		"☺\ufe0e", // This is to be text.
		"©\u0301",
		"नमस्ते",
		"\u200d\ufe0f\u20e3",
	}
	for str in same {
		testing.expect_value(t, textLaidOut(ctx, .Regular, str), str)
	}

	pieces := [?]string {
		"👩", "🦀", "☺", "🏽", "🏻", "🇩", "🇪", "🇽", "🏴", "\U000e0067", "\U000e007f", "\u200d",
		"\u200d", "\u200d", "\ufe0f", "\ufe0e", "\u20e3", "\u0301", "\u0903", "1", "#", "a", " ",
		"\n", "©", "❤", "\U0001fa88", "न", "\xff",
	}
	for _ in 0 ..< 3000 {
		builder := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< rand.int_range(1, 12) {
			strings.write_string(&builder, rand.choice(pieces[:]))
		}
		str := strings.to_string(builder)
		laidOut := textLaidOut(ctx, .Regular, str)
		// The caret can stand before and after each character that a person sees.
		text := textGet(ctx, 1, .Regular, str, 0, .Message)
		sequences := false
		for start := 0; start < len(str); start = graphemeEnd(str, start) {
			end := graphemeEnd(str, start)
			sequences ||= isEmojiSequence(ctx, .Regular, str[start:end])
			if laidOut[start:end] == str[start:end] || strings.has_suffix(str[:start], "\u200d") {
				continue // HarfBuzz joins an emoji to anything before the joiner.
			}
			sub: ttf.SubString
			_ = ttf.GetTextSubString(text.ptr, i32(start), &sub)
			testing.expectf(
				t,
				int(sub.offset) == start,
				"expected a cluster at byte %d of %q, got one at %d",
				start,
				str,
				sub.offset,
			)
		}
		testing.expectf(
			t,
			(laidOut != str) == sequences && len(laidOut) == len(str),
			"expected stand-ins of the same length for the sequences in %q",
			str,
		)
		free_all(context.temp_allocator)
	}
}
