package ui

import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Emoji of several characters with the real emoji font, beside the fonts of system_fonts_test.odin,
// whose Latin letters are half as wide as an emoji.

@(private = "file")
TWEMOJI :: #load("../assets/fonts/Twemoji-Mozilla.ttf")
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
		"👍\u0301",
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
