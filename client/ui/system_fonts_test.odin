package ui

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../systemfont"
import "../systemfont/testfont"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// The system's fonts in texts, with fonts of the tests' own (testfont) on SDL's software renderer:
// no test depends on what is installed. A font's characters are as wide as its advance says, so
// a text's width tells which font it is drawn with.

// FreeType opens and closes fonts of one library: one test at a time.
@(private = "file")
ttfTestMutex: sync.Mutex

// Until the end of the test, also where an assert ends it: a sync.guard would then keep the other
// tests waiting for ever.
@(private)
ttfTestAlone :: proc(t: ^testing.T) {
	sync.lock(&ttfTestMutex)
	testing.cleanup(t, proc(_: rawptr) {
		sync.unlock(&ttfTestMutex)
	}, nil)
}

@(private = "file")
TEST_FONT_SIZE :: 20
// What the embedded fonts draw everything with, boxes for what they do not have too.
@(private)
TEST_EMBEDDED_ADVANCE :: 500

// The system's font of every character from here on has this advance and one more for each, in
// steps that are a pixel at the test's size.
@(private = "file")
TEST_FIRST_CHAR :: '\u4e00'
// This one reaches below the line.
@(private)
TEST_DEEP_CHAR :: '\u5e95'
// A letter of Malayalam, whose script has marks. Its font has Arabic's question mark too, and its
// lines are only 6 pixels high.
@(private)
TEST_LOW_CHAR :: '\u0d2e'
@(private = "file")
TEST_FIRST_ADVANCE :: 1000

@(private)
FontsTest :: struct {
	surface:   ^SDL.Surface,
	renderer:  ^SDL.Renderer,
	ctx:       Context,
	embedded:  []u8,
	emoji:     []u8,
	directory: string,
	asked:     int, // How often a character was looked for
}

// letters is an embedded font instead of the tests' own, more what that has besides its own.
@(private)
FontsTest_init :: proc(
	test: ^FontsTest,
	enable := true,
	emoji: []u8 = nil,
	letters: []u8 = nil,
	size := [2]i32{2000, 200},
	more: ..rune,
) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(size.x, size.y, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	characters := make([dynamic]rune, context.temp_allocator)
	for char in rune(' ') ..= '~' {
		append(&characters, char)
	}
	append(&characters, '©', '…')
	append(&characters, ..more)
	slice.sort(characters[:])
	if letters != nil {
		test.embedded = slice.clone(letters)
	} else {
		test.embedded = testfont.build(characters[:], TEST_EMBEDDED_ADVANCE)
	}
	if emoji != nil {
		test.emoji = slice.clone(emoji)
	} else {
		test.emoji = testfont.build({'\U0001f980'}, TEST_EMBEDDED_ADVANCE)
	}
	data := FontData{test.embedded, test.embedded, test.embedded, test.emoji}
	assert(init(&test.ctx, nil, test.renderer, data), "expected the UI context")
	test.ctx.theme.fontSize = TEST_FONT_SIZE
	assert(setScale(&test.ctx, 2) && setScale(&test.ctx, 1), "expected the fonts in this size")

	err: os.Error
	test.directory, err = os.make_directory_temp("", "haychat-ui-fonts-*", context.allocator)
	assert(err == nil, "expected a temporary directory")
	if enable {
		enableSystemFonts(&test.ctx, {data = test, find = fontsTestFind})
	}
}

@(private)
FontsTest_destroy :: proc(test: ^FontsTest) {
	destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
	delete(test.embedded)
	delete(test.emoji)
	_ = os.remove_all(test.directory)
	delete(test.directory)
	free_all(context.temp_allocator)
}

// A font for each Chinese character, one for Devanagari and an "a", one for Thai, one for Lao, one
// for Malayalam with little room above its letters, one for Bengali
// and Tamil together, one for Telugu and the emoji of emoji_sequences.odin, one for a Hebrew letter
// and its point, and none for Georgian.
@(private = "file")
fontsTestFind :: proc(
	data: rawptr,
	char: rune,
	language: systemfont.Language,
	bold: bool,
) -> (
	file: systemfont.FontFile,
	ok: bool,
) {
	test := (^FontsTest)(data)
	sync.atomic_add(&test.asked, 1)
	characters := []rune{char}
	advance := fontsTestAdvance(char) + (bold ? 500 : 0)
	ascent, foot := 800, 0
	switch char {
	case 'न', 'म', 'े':
		characters = {'a', 'न', 'म', 'े'}
	case 'ก', 'า', '\u0e33', '\u0e4d': // The last two: a vowel, and the mark that is a part of it
		characters = {'ก', '\u0e32', '\u0e33', '\u0e4d'}
	case 'ກ', '\u0eb2', '\u0eb3', '\u0ecd':
		characters = {'ກ', '\u0eb2', '\u0eb3', '\u0ecd'}
	case '\u061f', TEST_LOW_CHAR:
		characters = {'\u061f', TEST_LOW_CHAR}
		ascent = 100
	case 'ক', 'க':
		characters = {'ক', 'க'}
	case 'త':
		characters = {'త', '\U0001f9ff'}
	case 'ש', '\u05bc':
		characters = {'\u05bc', 'ש'}
	case TEST_DEEP_CHAR:
		foot = 500
	case 'ა' ..= 'ჰ':
		return {}, false
	}
	name := fmt.tprintf("%s/%x-%v.ttf", test.directory, int(characters[len(characters) - 1]), bold)
	if !os.exists(name) {
		testfont.write(name, characters, advance, bold, ascent, foot)
	}
	return {path = name}, true
}

@(private = "file")
fontsTestAdvance :: proc(char: rune) -> int {
	if char >= TEST_FIRST_CHAR && char < TEST_FIRST_CHAR + 100 {
		return TEST_FIRST_ADVANCE + int(char - TEST_FIRST_CHAR) * 1000 / TEST_FONT_SIZE
	}
	return TEST_FIRST_ADVANCE
}

// Count characters from first, none of which has a font with another one.
@(private = "file")
fontsTestText :: proc(first, count: int) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for index in first ..< first + count {
		strings.write_rune(&builder, TEST_FIRST_CHAR + rune(index))
	}
	return strings.to_string(builder)
}

// The width of a text whose characters all have their fonts.
@(private = "file")
fontsTestWidth :: proc(str: string, scale := 1) -> (width: f32) {
	for char in str {
		width += f32(fontsTestAdvance(char) * TEST_FONT_SIZE * scale / 1000)
	}
	return
}

@(private = "file")
FontsTest_frame :: proc(test: ^FontsTest, texts: ..string) {
	ctx := &test.ctx
	beginFrame(ctx)
	fillRect(ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
	for str, index in texts {
		drawText(ctx, textGet(ctx, 0, .Regular, str), {0, f32(index * 25)}, {255, 255, 255, 255})
	}
	endFrame(ctx)
	assert(SDL.FlushRenderer(test.renderer), "expected the frame drawn")
}

// Draws the texts until nothing more is asked for, as the client's loop does.
@(private)
FontsTest_settle :: proc(test: ^FontsTest, texts: ..string) {
	for _ in 0 ..< 100 {
		FontsTest_frame(test, ..texts)
		if !test.ctx.systemFonts.loader.waiting {
			return
		}
		FontsTest_answer(test)
	}
	assert(false, "expected the texts to have what fonts they can get")
}

// As FontsTest_settle, with a text in bold and nothing else.
@(private = "file")
FontsTest_settleBold :: proc(test: ^FontsTest, text: string) {
	for _ in 0 ..< 100 {
		beginFrame(&test.ctx)
		_ = FontsTest_width(test, text, .Bold)
		endFrame(&test.ctx)
		if !test.ctx.systemFonts.loader.waiting {
			return
		}
		FontsTest_answer(test)
	}
	assert(false, "expected the text to have what fonts it can get")
}

@(private)
FontsTest_answer :: proc(test: ^FontsTest) {
	start := time.tick_now()
	for !updateSystemFonts(&test.ctx) {
		assert(time.tick_since(start) < 30 * time.Second, "expected an answer")
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
FontsTest_width :: proc(test: ^FontsTest, str: string, font := FontID.Regular) -> f32 {
	return textSize(textGet(&test.ctx, 0, font, str)).x
}

@(private = "file")
FontsTest_open :: proc(test: ^FontsTest) -> (count: int) {
	for slot in test.ctx.systemFonts.fonts {
		count += int(slot.font != nil)
	}
	return
}

@(private = "file")
FontsTest_asked :: proc(test: ^FontsTest) -> int {
	return sync.atomic_load(&test.asked)
}

// Whether the frame shows anything right of x in the first line.
@(private = "file")
FontsTest_litFrom :: proc(test: ^FontsTest, x: int) -> bool {
	for y in 0 ..< 25 {
		row := ([^]u32)(uintptr(test.surface.pixels) + uintptr(y * int(test.surface.pitch)))
		for column in x ..< 2000 {
			if row[column] != row[1999] {
				return true
			}
		}
	}
	return false
}

@(test)
testSystemFontsTakeThePlaceOfBoxes :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test)
	defer FontsTest_destroy(&test)

	text := fontsTestText(3, 2)
	latin := "plain"
	FontsTest_frame(&test, text, latin)
	box := f32(TEST_EMBEDDED_ADVANCE * TEST_FONT_SIZE / 1000)
	testing.expect_value(t, FontsTest_width(&test, text), 2 * box)
	testing.expect(t, !FontsTest_litFrom(&test, int(2 * box)), "expected two boxes at first")

	FontsTest_settle(&test, text, latin)
	testing.expect_value(t, FontsTest_width(&test, text), fontsTestWidth(text))
	testing.expect(
		t,
		FontsTest_litFrom(&test, int(fontsTestWidth(text)) - 10),
		"expected the characters drawn as wide as they are",
	)
	testing.expect_value(t, FontsTest_width(&test, latin), 5 * box)
	testing.expect_value(t, FontsTest_open(&test), 2)
	testing.expect_value(t, FontsTest_asked(&test), 2)

	// Another text with one of them has it at once, and in bold it is a bold font's.
	testing.expect_value(
		t,
		FontsTest_width(&test, fontsTestText(3, 1)),
		fontsTestWidth(fontsTestText(3, 1)),
	)
	testing.expect_value(t, FontsTest_asked(&test), 2)
	FontsTest_settleBold(&test, text)
	testing.expect_value(t, FontsTest_asked(&test), 4)
	testing.expect_value(t, FontsTest_width(&test, text, .Bold), fontsTestWidth(text) + 2 * box)
	testing.expect_value(t, FontsTest_width(&test, text), fontsTestWidth(text))

	// An emoji is the client's own, and what a frame misses in two styles is asked for in turn.
	FontsTest_settle(&test, text, "\U0001f980")
	testing.expect_value(t, FontsTest_asked(&test), 4)
	regular, bold := fontsTestText(10, 1), fontsTestText(11, 1)
	beginFrame(&test.ctx)
	_, _ = FontsTest_width(&test, regular), FontsTest_width(&test, bold, .Bold)
	endFrame(&test.ctx)
	FontsTest_answer(&test)
	testing.expect_value(t, FontsTest_asked(&test), 5)
	testing.expect_value(t, FontsTest_width(&test, regular), fontsTestWidth(regular))
	testing.expect_value(t, FontsTest_width(&test, bold, .Bold), box)

	// An answer for a size that has changed since is of no use.
	assert(setScale(&test.ctx, 2), "expected the fonts in another size")
	FontsTest_frame(&test, text)
	assert(setScale(&test.ctx, 1), "expected the fonts in the first size")
	FontsTest_answer(&test)
	testing.expect_value(t, FontsTest_open(&test), 0)
	FontsTest_settle(&test, text)
	testing.expect_value(t, FontsTest_width(&test, text), fontsTestWidth(text))

	// The fonts go with the display's scale, and come back in the new size.
	assert(setScale(&test.ctx, 2), "expected the fonts in another size")
	testing.expect_value(t, FontsTest_open(&test), 0)
	FontsTest_settle(&test, text)
	testing.expect_value(t, FontsTest_width(&test, text), fontsTestWidth(text, 2))
}

// What no font has stays a box and is looked for once, and nothing is without a finder.
@(test)
testSystemFontsWithoutAFont :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	box := f32(TEST_EMBEDDED_ADVANCE * TEST_FONT_SIZE / 1000)
	{
		test: FontsTest
		FontsTest_init(&test)
		defer FontsTest_destroy(&test)
		// Control characters and joiners are not looked for at all.
		FontsTest_settle(&test, "აბ\u200d\u202e")
		testing.expect_value(t, FontsTest_asked(&test), 2)
		FontsTest_settle(&test, "აბ", "ბა ა")
		FontsTest_settle(&test, "აბ", "ბა ა")
		testing.expect_value(t, FontsTest_asked(&test), 2)
		testing.expect_value(t, FontsTest_width(&test, "აბ"), 2 * box)
		testing.expect_value(t, FontsTest_open(&test), 0)
		// Not after the fonts went, either.
		assert(setScale(&test.ctx, 2), "expected the fonts in another size")
		FontsTest_settle(&test, "აბ")
		testing.expect_value(t, FontsTest_asked(&test), 2)
	}
	{
		test: FontsTest
		FontsTest_init(&test, enable = false)
		defer FontsTest_destroy(&test)
		text := fontsTestText(0, 3)
		for _ in 0 ..< 3 {
			FontsTest_frame(&test, text)
			testing.expect(t, !updateSystemFonts(&test.ctx), "expected no fonts")
		}
		testing.expect_value(t, FontsTest_width(&test, text), 3 * box)
	}
}

// Whatever people write, only so many fonts are open, for one text and altogether, and what is
// drawn has its fonts again as soon as there is room.
@(test)
testSystemFontsHaveALimit :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test)
	defer FontsTest_destroy(&test)

	many := fontsTestText(0, SYSTEM_FONTS_PER_TEXT_MAX + 10)
	FontsTest_settle(&test, many)
	testing.expect_value(t, FontsTest_open(&test), SYSTEM_FONTS_PER_TEXT_MAX)
	asked := FontsTest_asked(&test)
	for _ in 0 ..< 5 {
		FontsTest_settle(&test, many)
	}
	testing.expect_value(t, FontsTest_asked(&test), asked)

	// As many texts as fill the table, each with fonts of its own, and one more.
	texts: [SYSTEM_FONTS_MAX / SYSTEM_FONTS_PER_TEXT_MAX + 1]string
	for &text, index in texts {
		text = fontsTestText(index * SYSTEM_FONTS_PER_TEXT_MAX, SYSTEM_FONTS_PER_TEXT_MAX)
	}
	last := len(texts) - 1
	FontsTest_settle(&test, ..texts[:last])
	testing.expect_value(t, FontsTest_open(&test), SYSTEM_FONTS_MAX)
	for text in texts[:last] {
		testing.expect_value(t, FontsTest_width(&test, text), fontsTestWidth(text))
	}
	asked = FontsTest_asked(&test)
	for _ in 0 ..< 5 {
		FontsTest_settle(&test, ..texts[:])
	}
	testing.expect_value(t, FontsTest_asked(&test), asked)
	testing.expect_value(t, FontsTest_open(&test), SYSTEM_FONTS_MAX)
	testing.expect(
		t,
		FontsTest_width(&test, texts[last]) < fontsTestWidth(texts[last]),
		"expected boxes while every font is in use",
	)

	// Fonts go to what is drawn, again and again, and every text comes out right.
	for round in 0 ..< len(texts) * 2 {
		shown := make([dynamic]string, context.temp_allocator)
		for text, index in texts {
			if index != round % len(texts) {
				append(&shown, text)
			}
		}
		// A frame without the one that is left out, whose fonts are then free.
		FontsTest_frame(&test, ..shown[:])
		FontsTest_settle(&test, ..shown[:])
		testing.expect_value(t, FontsTest_open(&test), SYSTEM_FONTS_MAX)
		for text in shown {
			testing.expect_value(t, FontsTest_width(&test, text), fontsTestWidth(text))
		}
	}

	// A text in bold takes the places of the text that went first, which is boxes again.
	FontsTest_frame(&test, ..texts[1:last])
	for _ in 0 ..< 3 {
		FontsTest_frame(&test) // Every font is free now.
	}
	FontsTest_settleBold(&test, texts[0])
	testing.expect_value(t, FontsTest_open(&test), SYSTEM_FONTS_MAX)
	box := f32(TEST_EMBEDDED_ADVANCE * TEST_FONT_SIZE / 1000)
	for text, index in texts {
		width := fontsTestWidth(text)
		if index == 0 || index == last {
			width = SYSTEM_FONTS_PER_TEXT_MAX * box
		}
		testing.expect_value(t, FontsTest_width(&test, text), width)
	}
}

// A text of one script with vowel signs is laid out by that script's font, so that its last ones
// are not lost, and any other by the embedded one.
@(test)
testSystemFontsLeadTextsOfOneScript :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test)
	defer FontsTest_destroy(&test)
	leads :: proc(test: ^FontsTest, str: string) -> bool {
		text := textGet(&test.ctx, 7, .Regular, str)
		return text.entry.leadFont != test.ctx.fonts[.Regular]
	}
	script :: proc(test: ^FontsTest, str: string) -> u32 {
		return textGet(&test.ctx, 7, .Regular, str).entry.script
	}

	FontsTest_settle(&test, "नमे", "กา", fontsTestText(0, 1), "ক")
	testing.expect(t, leads(&test, "नमे"), "expected Devanagari's font first")
	testing.expect_value(t, script(&test, "नमे"), ttf.GetGlyphScript('न'))
	testing.expect(t, leads(&test, "ok: กา"), "expected Thai's font first, also after Latin")
	testing.expect_value(t, script(&test, "ok: กา"), ttf.GetGlyphScript('ก'))
	// The Latin letters are the embedded font's.
	box := f32(TEST_EMBEDDED_ADVANCE * TEST_FONT_SIZE / 1000)
	testing.expect_value(t, FontsTest_width(&test, "ok: ก"), 4 * box + TEST_FONT_SIZE)

	// So is a text cut to its width: this font's "a" is wider than the embedded one's.
	testing.expect_value(t, textFitted(&test.ctx, .Regular, "नaaaa", 7 * box), "नaa…")

	testing.expect(t, leads(&test, "ক"), "expected Bengali's font first")
	// The last one has two scripts in one font.
	others := [?]string{"plain", "नमे กา", fontsTestText(0, 1), "न" + "\u4e00", "ক க"}
	for other in others {
		testing.expectf(t, !leads(&test, other), "expected the embedded font first in %q", other)
		testing.expect_value(t, script(&test, other), 0)
	}
	testing.expect(t, leads(&test, "म"), "expected Devanagari's font first again")
}

// SDL3_ttf loses the marks of a text's last letter where the font has another one before it, as in
// a text with letters of two system fonts.
@(test)
testTheLastLetterIsWhole :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test)
	defer FontsTest_destroy(&test)
	glyphsOf :: proc(test: ^FontsTest, str: string) -> (glyphs: int) {
		text := FontsTest_frameWrapped(test, str, 0)
		for piece in textPieces(&test.ctx, text.entry) {
			line := lineText(&test.ctx, text.entry, piece)
			for op in line.internal.ops[:line.internal.num_ops] {
				glyphs += int(op.cmd == .COPY)
			}
		}
		return
	}
	// The vowels of the first two are one character each, but have two glyphs.
	for word in ([?]string{"ก\u0e33", "ກ\u0eb3", "न\u0947"}) {
		last := fmt.tprintf("%s %s", fontsTestText(0, 1), word)
		FontsTest_settle(&test, last)
		glyphs := glyphsOf(&test, last)
		inside := glyphsOf(&test, fmt.tprintf("%sa", last)) - 1
		testing.expectf(t, glyphs == inside && glyphs > 2, "%q: %d of %d", last, glyphs, inside)
	}
}

// The part of the surface that the last frame drew here.
@(private)
FontsTest_pixels :: proc(test: ^FontsTest, x, y, w, h: int) -> [][4]u8 {
	pixels := make([dynamic][4]u8, context.temp_allocator)
	for line in y ..< y + h {
		row := ([^][4]u8)(uintptr(test.surface.pixels) + uintptr(line * int(test.surface.pitch)))
		append(&pixels, ..row[x:x + w])
	}
	return pixels[:]
}

// A frame with one text in red, wrapped at this width.
@(private)
FontsTest_frameWrapped :: proc(test: ^FontsTest, str: string, wrapW: f32) -> Text {
	ctx := &test.ctx
	beginFrame(ctx)
	fillRect(ctx, {0, 0, 2000, 200}, {0, 0, 0, 255})
	text := textGet(ctx, 0, .Regular, str, wrapW, .Message)
	drawText(ctx, text, {}, {255, 0, 0, 255})
	endFrame(ctx)
	assert(SDL.FlushRenderer(test.renderer), "expected the frame drawn")
	return text
}

// Every character is drawn once, on whatever line it is: SDL3_ttf draws them in the text's color
// and drawColorGlyphs the emoji that it leaves out.
@(test)
testWrappedTextsAreDrawnOnce :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, emoji = #load("../assets/fonts/Twemoji-Mozilla.ttf"))
	defer FontsTest_destroy(&test)

	// The second one is in the emoji font too, but the text's own font comes first.
	Plain :: struct {
		str:   string,
		wrapW: f32,
	}
	plain := [?]Plain{{fontsTestText(0, 6), 75}, {"© ab © ©", 55}, {"नमे नमे नमे", 130}}
	for text in plain {
		FontsTest_settle(&test, text.str)
		drawn := FontsTest_frameWrapped(&test, text.str, text.wrapW)
		height := int(textSize(drawn).y)
		line := height / 2
		testing.expectf(
			t,
			height == 2 * int(lineHeight(&test.ctx)),
			"expected %q on two lines, got a height of %d",
			text.str,
			height,
		)
		for y in ([?]int{0, line}) {
			red, other: int
			for pixel in FontsTest_pixels(&test, 0, y, 2000, line) {
				red += int(pixel.r > 0)
				other += int(pixel.g > 0 || pixel.b > 0)
			}
			testing.expectf(
				t,
				red > 0 && other == 0,
				"expected only red in %q from y = %d, got %d red pixels and %d others",
				text.str,
				y,
				red,
				other,
			)
		}
		testing.expect_value(t, len(test.ctx.emojiTextures), 0)
	}

	// Drawn twice, the soft edges of an emoji would be harder.
	EMOJI :: "\U0001f980"
	alone := FontsTest_frameWrapped(&test, EMOJI, 0)
	size := textSize(alone)
	w, h := int(size.x), int(size.y)
	expected := FontsTest_pixels(&test, 0, 0, w, h)
	colors: int
	for pixel in expected {
		colors += int(pixel.g > 0 || pixel.b > 0)
	}
	testing.expect(t, colors > 0, "expected an emoji in its own colors")
	wrapped := [?]Plain {
		{EMOJI + "ab cd " + EMOJI + " efgh", 65},
		{EMOJI + "\n" + "a" + EMOJI + "\n" + "abcdefgh" + EMOJI, 0},
		{"न " + EMOJI + " न " + EMOJI, 60},
	}
	for text in wrapped {
		FontsTest_settle(&test, text.str)
		drawn := FontsTest_frameWrapped(&test, text.str, text.wrapW)
		testing.expectf(
			t,
			textSize(drawn).y > lineHeight(&test.ctx),
			"expected more than one line in %q",
			text.str,
		)
		for char, offset in text.str {
			if char != '\U0001f980' {
				continue
			}
			at := caretRect(&test.ctx, drawn, offset)
			testing.expectf(
				t,
				slice.equal(FontsTest_pixels(&test, int(at.x), int(at.y), w, h), expected),
				"expected the emoji at byte %d of %q as it is alone",
				offset,
				text.str,
			)
		}
	}
}
