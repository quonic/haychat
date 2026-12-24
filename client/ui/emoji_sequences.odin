package ui

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Emoji that are several characters (#341): flags, skin colors, keycaps, and emoji joined into one,
// such as a woman at a computer. Which of them are one picture only the emoji font knows, but
// SDL3_ttf 3.2 asks the text's font first and gives the emoji font no more than the characters
// that one lacks, often one by one. So 👩‍💻 would be as wide as two or three pictures.
//
// A text is therefore laid out with stand-ins (textLaidOut): for each picture one character that
// only the emoji font has, and then characters without a width up to the length in bytes of what
// it stands for. So every offset into the text is one into what is laid out too, and the caret, the
// selection and the wrapping are right by themselves. drawColorGlyphs draws the pictures, from the
// text itself. Marks that the emoji font lacks, such as an accent, stay as they are behind the
// stand-in and are drawn over the picture by the font that has them: two names that differ in one
// must not look the same.

// In four bytes and in three. Not used where another font has them (standInWidth).
@(private = "file")
STAND_IN: string : "\U0001f9ff"
@(private = "file")
STAND_IN_SHORT: string : "\u23eb"
// Characters that belong to the one before them and have no width, in three bytes and in two.
@(private = "file")
FILLER: string : "\ufe0f"
@(private = "file")
FILLER_SHORT: string : "\u034f"

@(private = "file")
JOINER :: '\u200d'
@(private = "file")
TEXT_STYLE :: '\ufe0e'
@(private = "file")
EMOJI_STYLE :: '\ufe0f'
@(private = "file")
KEYCAP :: '\u20e3'

// How wide a stand-in is in a text that has font first, 0 where there can be none: only the emoji
// font may have it, and SDL3_ttf must leave its picture to drawColorGlyphs. 3.2 does. One that
// draws emoji itself would draw the stand-ins.
@(private)
standInWidth :: proc(ctx: ^Context, font: ^ttf.Font, emoji: ^ttf.Font) -> i32 {
	BOTH: string : STAND_IN + STAND_IN_SHORT
	for char in BOTH {
		if emoji == nil || !ttf.FontHasGlyph(emoji, u32(char)) {
			return 0
		}
	}
	text := ttf.CreateText(ctx.engine, font, raw_data(BOTH), len(BOTH))
	if text == nil {
		return 0
	}
	defer ttf.DestroyText(text)
	width: i32
	if !ttf.UpdateText(text) ||
	   text.internal.num_ops > 0 ||
	   !ttf.GetStringSize(emoji, raw_data(STAND_IN), len(STAND_IN), &width, nil) {
		return 0
	}
	return width
}

// The bytes at the start of a laid out text that are a stand-in, 0 if there is none.
@(private)
standInSize :: proc(laidOut: string) -> int {
	size: int
	switch {
	case strings.has_prefix(laidOut, STAND_IN):
		size = len(STAND_IN)
	case strings.has_prefix(laidOut, STAND_IN_SHORT):
		size = len(STAND_IN_SHORT)
	case:
		return 0
	}
	for {
		switch {
		case strings.has_prefix(laidOut[size:], FILLER):
			size += len(FILLER)
		case strings.has_prefix(laidOut[size:], FILLER_SHORT):
			size += len(FILLER_SHORT)
		case:
			return size
		}
	}
}

// What SDL3_ttf lays out for str where stand-ins have a width, in as many bytes: str itself, or in
// the temp allocator.
@(private)
textLaidOut :: proc(ctx: ^Context, font: FontID, str: string) -> string {
	result: strings.Builder
	copied := 0
	end: int
	for start := 0; start < len(str); start = end {
		end = graphemeEnd(str, start)
		if !isEmojiSequence(ctx, font, str[start:end]) {
			continue
		}
		if copied == 0 {
			result = strings.builder_make(0, len(str), context.temp_allocator)
		}
		strings.write_string(&result, str[copied:start])
		writeStandIns(ctx, font, &result, str[start:end])
		copied = end
	}
	if copied == 0 {
		return str
	}
	strings.write_string(&result, str[copied:])
	// They always are as long. If not, other people's text must not end the client.
	return len(result.buf) == len(str) ? strings.to_string(result) : str
}

// Whether a grapheme is to be drawn from the emoji font as a whole or in several pictures.
@(private)
isEmojiSequence :: proc(ctx: ^Context, font: FontID, cluster: string) -> bool {
	run := cluster[:emojiRun(ctx, font, cluster)]
	if len(run) == 0 {
		return false
	}
	first, size := utf8.decode_rune_in_string(cluster)
	if first < 0x80 {
		last, _ := utf8.decode_last_rune_in_string(run)
		return last == KEYCAP && isOnePicture(ctx, font, run)
	}
	marked := false
	for char in cluster[size:] {
		switch char {
		case JOINER, EMOJI_STYLE, 0x1f1e6 ..= 0x1f1ff, 0x1f3fb ..= 0x1f3ff:
			return true
		case 0xe0020 ..= 0xe007f: // The letters of a region's flag
			return true
		case TEXT_STYLE:
		case:
			marked = true
		}
	}
	return marked && isDrawnInColor(ctx, font, first)
}

// The bytes at the start of str that are the emoji font's to draw, in one picture or several.
@(private = "file")
emojiRun :: proc(ctx: ^Context, font: FontID, str: string) -> int {
	first, size := utf8.decode_rune_in_string(str)
	switch first {
	case '0' ..= '9', '#', '*':
	case '©', '®', '™', '▪':
		return 0 // Nearly black in the emoji font. The text's font has them.
	case:
		if !isEmoji(ctx, font, first) || staysWithLast(first) {
			return 0
		}
	}
	for char, offset in str[size:] {
		switch char {
		case JOINER, TEXT_STYLE, EMOJI_STYLE, 0xe0020 ..= 0xe007f:
			continue
		case KEYCAP:
			if first < 0x80 {
				return size + offset + utf8.rune_size(KEYCAP)
			}
		case '©', '®', '™', '▪':
		case:
			if isEmoji(ctx, font, char) {
				continue
			}
		}
		return size + offset
	}
	return len(str)
}

// Characters that are part of the picture before them.
@(private = "file")
staysWithLast :: proc(char: rune) -> bool {
	switch char {
	case JOINER, 0xe0020 ..= 0xe007f:
		return true
	}
	return unicode.is_nonspacing_mark(char) || unicode.is_enclosing_mark(char)
}

// Whether of a text's fonts only the emoji font has char.
@(private = "file")
isDrawnInColor :: proc(ctx: ^Context, font: FontID, char: rune) -> bool {
	type: ttf.ImageType
	SDL.DestroySurface(ttf.GetGlyphImage(ctx.fonts[font], u32(char), &type))
	return type == .COLOR
}

// What the emoji font is given to draw str, in the temp allocator: without what it lacks, for which
// it would draw a box.
@(private)
emojiPicture :: proc(ctx: ^Context, font: FontID, str: string) -> string {
	builder := strings.builder_make(0, len(str) + len(FILLER), context.temp_allocator)
	last: rune
	for char in str {
		if char == KEYCAP && last > 0 && last < 0x80 {
			strings.write_string(&builder, FILLER + "\u20e3") // Without the style it is none.
		} else if char < 0x80 || isEmoji(ctx, font, char) {
			strings.write_rune(&builder, char)
		}
		last = char
	}
	return strings.to_string(builder)
}

@(private = "file")
isOnePicture :: proc(ctx: ^Context, font: FontID, run: string) -> bool {
	width: i32
	picture := emojiPicture(ctx, font, run)
	return(
		ttf.GetStringSize(ctx.emojiFonts[font], raw_data(picture), len(picture), &width, nil) &&
		width > 0 &&
		width <= ctx.standInWidths[font] \
	)
}

@(private = "file")
writeStandIns :: proc(ctx: ^Context, font: FontID, to: ^strings.Builder, cluster: string) {
	for rest := cluster; len(rest) > 0; {
		size := emojiRun(ctx, font, rest)
		if size > 0 {
			writeEmojiRun(ctx, font, to, rest[:size])
		} else {
			char: rune
			char, size = utf8.decode_rune_in_string(rest)
			if char == JOINER {
				writeFillers(to, size) // It would make one cluster of what is around it.
			} else {
				strings.write_string(to, rest[:size]) // Another font may have it.
			}
		}
		rest = rest[size:]
	}
}

// A sequence that the emoji font does not have is taken apart: at its joiners, so that a skin color
// stays with its hand, and where that is not enough, into characters. Each part is a cluster to
// SDL3_ttf and to drawColorGlyphs.
@(private = "file")
writeEmojiRun :: proc(ctx: ^Context, font: FontID, to: ^strings.Builder, run: string) {
	if isOnePicture(ctx, font, run) {
		writeStandIn(to, len(run))
		return
	}
	for part := run; len(part) > 0; {
		end := len(part)
		joined := false
		for char, offset in part {
			if joined && !staysWithLast(char) {
				end = offset
				break
			}
			joined |= char == JOINER
		}
		if isOnePicture(ctx, font, part[:end]) {
			writeStandIn(to, end)
		} else {
			writeCharacters(to, part[:end])
		}
		part = part[end:]
	}
}

@(private = "file")
writeCharacters :: proc(to: ^strings.Builder, part: string) {
	for rest := part; len(rest) > 0; {
		_, size := utf8.decode_rune_in_string(rest)
		end := len(rest)
		for char, offset in rest[size:] {
			if !staysWithLast(char) {
				end = size + offset
				break
			}
		}
		writeStandIn(to, end)
		rest = rest[end:]
	}
}

@(private = "file")
writeStandIn :: proc(to: ^strings.Builder, size: int) {
	// Pictures have 3 bytes, 4, or 6 and more: no filler is a single one.
	stand := size == 3 ? STAND_IN_SHORT : STAND_IN
	strings.write_string(to, stand)
	writeFillers(to, size - len(stand))
}

@(private = "file")
writeFillers :: proc(to: ^strings.Builder, size: int) {
	for left := size; left > 0; {
		filler := left == 2 || left == 4 ? FILLER_SHORT : FILLER
		strings.write_string(to, filler)
		left -= len(filler)
	}
}
