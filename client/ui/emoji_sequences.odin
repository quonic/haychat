package ui

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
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
// text itself.

// In four bytes and in three. No font of a script that leads a text (systemFontLead) has them.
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
EMOJI_STYLE :: '\ufe0f'
@(private = "file")
KEYCAP :: '\u20e3'

// What SDL3_ttf lays out for str, in as many bytes: str itself, or in the temp allocator.
@(private)
textLaidOut :: proc(ctx: ^Context, font: FontID, str: string) -> string {
	emoji := ctx.emojiFonts[font]
	stand, _ := utf8.decode_rune_in_string(STAND_IN)
	short, _ := utf8.decode_rune_in_string(STAND_IN_SHORT)
	if !isEmoji(ctx, font, stand) || !isEmoji(ctx, font, short) {
		return str
	}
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
	first, size := utf8.decode_rune_in_string(cluster)
	switch first {
	case '0' ..= '9', '#', '*':
		last, _ := utf8.decode_last_rune_in_string(cluster)
		return last == KEYCAP && isOnePicture(ctx, font, cluster)
	case '©', '®', '™', '▪':
		return false // Nearly black in the emoji font. The text's font has them.
	}
	if !isEmoji(ctx, font, first) || staysWithLast(first) {
		return false
	}
	joined := false
	for char in cluster[size:] {
		switch char {
		case JOINER, EMOJI_STYLE, KEYCAP, 0x1f1e6 ..= 0x1f1ff, 0x1f3fb ..= 0x1f3ff:
			joined = true
		case 0xe0020 ..= 0xe007f: // The letters of a region's flag
			joined = true
		}
	}
	return joined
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

// What the emoji font is given to draw str, in the temp allocator: without the marks that it lacks,
// for which it would draw a box. Not ok where it lacks more.
@(private)
emojiPicture :: proc(ctx: ^Context, font: FontID, str: string) -> (picture: string, ok: bool) {
	builder := strings.builder_make(0, len(str) + len(FILLER), context.temp_allocator)
	last: rune
	for char in str {
		switch {
		case char == KEYCAP && last > 0 && last < 0x80:
			strings.write_string(&builder, FILLER + "\u20e3") // Without the style it is none.
		case char < 0x80 || isEmoji(ctx, font, char):
			strings.write_rune(&builder, char)
		case !staysWithLast(char):
			return "", false
		}
		last = char
	}
	return strings.to_string(builder), true
}

@(private = "file")
isOnePicture :: proc(ctx: ^Context, font: FontID, str: string) -> bool {
	one, width: i32
	emoji := ctx.emojiFonts[font]
	picture, ok := emojiPicture(ctx, font, str)
	_ = ttf.GetStringSize(emoji, raw_data(STAND_IN), len(STAND_IN), &one, nil)
	return(
		ok &&
		len(str) >= len(STAND_IN_SHORT) && // Not a joined "©", which has only two bytes.
		picture != "" && // SDL3_ttf would look for a null byte.
		ttf.GetStringSize(emoji, raw_data(picture), len(picture), &width, nil) &&
		width > 0 &&
		width <= one \
	)
}

// A sequence that the emoji font does not have is taken apart: at its joiners, so that a skin color
// stays with its hand, and where that is not enough, into characters. Each part is a cluster to
// SDL3_ttf and to drawColorGlyphs.
@(private = "file")
writeStandIns :: proc(ctx: ^Context, font: FontID, to: ^strings.Builder, cluster: string) {
	if isOnePicture(ctx, font, cluster) {
		writeStandIn(to, len(cluster))
		return
	}
	for part := cluster; len(part) > 0; {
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
			writeCharacters(ctx, font, to, part[:end])
		}
		part = part[end:]
	}
}

@(private = "file")
writeCharacters :: proc(ctx: ^Context, font: FontID, to: ^strings.Builder, part: string) {
	for rest := part; len(rest) > 0; {
		first, size := utf8.decode_rune_in_string(rest)
		end := len(rest)
		for char, offset in rest[size:] {
			if !staysWithLast(char) {
				end = size + offset
				break
			}
		}
		if isEmoji(ctx, font, first) && end >= len(STAND_IN_SHORT) {
			writeStandIn(to, end)
		} else {
			// Another font may have it.
			strings.write_string(to, rest[:size])
			writeFillers(to, end - size)
		}
		rest = rest[end:]
	}
}

@(private = "file")
writeStandIn :: proc(to: ^strings.Builder, size: int) {
	// No filler is a single byte.
	stand := size == 3 || size == 5 ? STAND_IN_SHORT : STAND_IN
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
