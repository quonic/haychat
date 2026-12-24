package common

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// The text of names that somebody else may have chosen: of people, rooms, roles and servers.
// Some characters leave no mark of their own but make a name look like another one, or turn the
// text around it on the same line. Message text is not meant: writing from right to left, and
// some scripts and emoji, need them there.
//
// Three of these characters belong in names all the same, where they do their work, and
// NameReader knows where that is:
//
// - The joiner and the non-joiner (U+200D, U+200C), between two characters that show: they make
//   one emoji of several, and shape letters in Persian, Hindi and other scripts.
// - U+FE0E and U+FE0F after a character that shows: they choose between its text and emoji style.
// - Tag characters, in the flags of England, Scotland and Wales only.
//
// For #304: between two letters that do not join ("Al" and "ice") a joiner still does nothing one
// can see, nor does U+FE0F after most letters, so a rule that keeps two people from having the
// same name must compare names without them. Refused here though somebody may have them in a name:
// a joiner at the end of a word (old Malayalam text; today's has letters of their own for that),
// and U+E0100 to U+E01EF, which choose between forms of one Japanese character: #304 should allow
// those after a Han character.

// What never shows, wherever it stands: Unicode's Default_Ignorable_Code_Point (version 17) but
// for the four characters above, and what else leaves no mark or turns the text.
@(private = "file", rodata)
NAME_HIDDEN_RANGES := [?][2]rune {
	{0x0000, 0x001f}, // control characters
	{0x007f, 0x009f},
	{0x00ad, 0x00ad}, // soft hyphen
	{0x034f, 0x034f},
	{0x061c, 0x061c}, // direction
	{0x115f, 0x1160}, // Hangul fillers
	{0x17b4, 0x17b5},
	{0x180b, 0x180f}, // Mongolian selectors
	{0x200b, 0x200b},
	{0x200e, 0x200f}, // direction
	{0x2028, 0x202e}, // line separators, direction
	{0x2060, 0x206f}, // direction among them
	{0x2800, 0x2800}, // a Braille cell without a dot
	{0x3164, 0x3164}, // Hangul filler
	{0xfe00, 0xfe0d}, // variation selectors
	{0xfeff, 0xfeff},
	{0xffa0, 0xffa0}, // Hangul filler
	{0xfff0, 0xfffb}, // annotations at the end
	{0x1bca0, 0x1bca3}, // shorthand controls
	{0x1d173, 0x1d17a}, // music controls
	{0xe0000, 0xe0fff}, // tags, more variation selectors
}

@(private = "file", rodata)
NAME_TAG_FLAGS := [?]string {
	"\U0001f3f4\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f", // England
	"\U0001f3f4\U000e0067\U000e0062\U000e0073\U000e0063\U000e0074\U000e007f", // Scotland
	"\U0001f3f4\U000e0067\U000e0062\U000e0077\U000e006c\U000e0073\U000e007f", // Wales
}

@(private = "file")
NameCharacter :: enum u8 {
	Hidden,
	Shown,
	Space,
	Joiner,
	StyleSelector,
}

@(private = "file")
nameCharacterOf :: proc(character: rune) -> NameCharacter {
	switch character {
	case 0x20, 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x202f, 0x205f, 0x3000: // Unicode's Zs
		return .Space
	case 0x200c, 0x200d:
		return .Joiner
	case 0xfe0e, 0xfe0f:
		return .StyleSelector
	}
	for range in NAME_HIDDEN_RANGES {
		if character >= range[0] && character <= range[1] {
			return .Hidden
		}
	}
	return .Shown
}

// Reads a name character by character, a flag made of tag characters as one.
@(private = "file")
NameReader :: struct {
	rest:   string,
	before: NameCharacter, // the one before rest; Hidden at the start and after a misplaced one
}

@(private = "file")
NamePart :: struct {
	text:        string,
	character:   rune, // the first in text
	kind:        NameCharacter, // Hidden also for a joiner or selector that is out of its place
	secondSpace: bool, // a space right after a space
}

@(private = "file")
NameReader_next :: proc(reader: ^NameReader) -> (part: NamePart, ok: bool) {
	if len(reader.rest) == 0 {
		return
	}
	character, size := utf8.decode_rune_in_string(reader.rest)
	for flag in NAME_TAG_FLAGS {
		if strings.has_prefix(reader.rest, flag) {
			size = len(flag)
		}
	}
	part = {
		text      = reader.rest[:size],
		character = character,
		kind      = nameCharacterOf(character),
	}
	reader.rest = reader.rest[size:]
	#partial switch part.kind {
	case .Space:
		part.secondSpace = reader.before == .Space
	case .Joiner:
		next, nextSize := utf8.decode_rune_in_string(reader.rest)
		if (reader.before != .Shown && reader.before != .StyleSelector) ||
		   nextSize == 0 ||
		   nameCharacterOf(next) != .Shown {
			part.kind = .Hidden
		}
	case .StyleSelector:
		if reader.before != .Shown {
			part.kind = .Hidden
		}
	}
	reader.before = part.kind
	return part, true
}

// Whether name has a character that does not show, or that turns the text around it.
nameHasHiddenCharacters :: proc(name: string) -> bool {
	reader := NameReader {
		rest = name,
	}
	for part in NameReader_next(&reader) {
		if part.kind == .Hidden {
			return true
		}
	}
	return false
}

// Whether the spaces in name, of whatever width, can be seen for what they are: none at an end,
// and no two in a row, which could push what follows out of sight or apart from the name.
nameSpacesAreClear :: proc(name: string) -> bool {
	reader := NameReader {
		rest = name,
	}
	last := NameCharacter.Space
	for part in NameReader_next(&reader) {
		if part.kind == .Space && last == .Space {
			return false
		}
		last = part.kind
	}
	return len(name) == 0 || last != .Space
}

// Whether character looks like the quotation mark: what Unicode's confusables.txt has for it, and
// the other double quotation marks.
@(private = "file")
looksLikeQuotationMark :: proc(character: rune) -> bool {
	switch character {
	case '"',
	     0x02ba, 0x02dd, 0x02ee, 0x02f6,
	     0x05f2, 0x05f4, // Yiddish double yod, Hebrew gershayim
	     0x1425, 0x1cd3,
	     0x201c ..= 0x201f,
	     0x2033, 0x2036,
	     0x275d, 0x275e, 0x2760,
	     0x2e42,
	     0x3003, 0x301d ..= 0x301f,
	     0xff02,
	     0x1f676 ..= 0x1f678:
		return true
	}
	return false
}

// Whether character is one half of a quotation mark: two in a row look like one.
@(private = "file")
looksLikeApostrophe :: proc(character: rune) -> bool {
	switch character {
	case '\'', '`', 0xb4, 0x02b9, 0x02bc, 0x2018, 0x2019, 0x201b, 0x2032, 0x2035, 0xff07:
		return true
	}
	return false
}

// name in quotation marks, for a sentence. Nothing in it can look like the end of the quotation
// or turn the text around it: what looks like a quotation mark, and a backslash, get a backslash,
// and a hidden character, a space that is not the plain one and one after another are spelled
// out. Joiners and selectors in their place stay, so that the name reads as it does elsewhere.
quoteName :: proc(name: string, allocator := context.temp_allocator) -> string {
	builder := strings.builder_make(allocator)
	strings.write_byte(&builder, '"')
	reader := NameReader {
		rest = name,
	}
	before: rune
	for part in NameReader_next(&reader) {
		character := part.character
		otherSpace := part.kind == .Space && (character != ' ' || part.secondSpace)
		halves := looksLikeApostrophe(before) && looksLikeApostrophe(character)
		switch {
		case part.kind == .Hidden || otherSpace:
			fmt.sbprintf(&builder, character > 0xffff ? "\\U%08x" : "\\u%04x", int(character))
		case character == '\\' || halves || looksLikeQuotationMark(character):
			strings.write_byte(&builder, '\\')
			fallthrough
		case:
			strings.write_string(&builder, part.text)
		}
		before = character
	}
	strings.write_byte(&builder, '"')
	return strings.to_string(builder)
}
