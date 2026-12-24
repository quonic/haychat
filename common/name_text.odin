package common

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// The text of names that somebody else may have chosen: of people, rooms, roles and servers.
// Some characters leave no mark of their own but make a name look like another one, or turn the
// text around it on the same line. Message text is not meant: writing from right to left, and
// some scripts and emoji, need them there.

// The joiner and the non-joiner (U+200D, U+200C) have no width either, but names need them: they
// make one emoji of several, and shape letters in Persian, Hindi and other scripts. They are fine
// between two characters, where they do that work. For #304: between two letters that do not join
// ("Al" and "ice") they still do nothing one can see, so a rule that keeps two people from having
// the same name must compare names without them. Old Malayalam text also ends words with a joiner,
// which is refused here; today's has letters of their own for that.

@(private = "file")
nameCharacterIsJoiner :: proc(character: rune) -> bool {
	return character == '\u200c' || character == '\u200d'
}

// Whether character is hidden wherever it stands: a control character, one that sets the
// direction of the text around it, one without a width, or a line separator.
@(private = "file")
nameCharacterIsHidden :: proc(character: rune) -> bool {
	switch character {
	case 0 ..< 0x20, 0x7f ..= 0x9f:
		return true
	case 0x061c, 0x200b, 0x200e, 0x200f, 0x2028 ..= 0x202e, 0x2060 ..= 0x2069, 0xfeff:
		return true
	}
	return false
}

// Whether character, which stands at the byte offset at of name, is hidden there. A joiner is
// unless a character that is no joiner and not hidden itself stands on each side.
@(private = "file")
nameHidesAt :: proc(name: string, at: int, character: rune) -> bool {
	if !nameCharacterIsJoiner(character) {
		return nameCharacterIsHidden(character)
	}
	before, beforeSize := utf8.decode_last_rune_in_string(name[:at])
	after, afterSize := utf8.decode_rune_in_string(name[at + utf8.rune_size(character):])
	if beforeSize == 0 || afterSize == 0 {
		return true
	}
	for neighbour in ([2]rune{before, after}) {
		if nameCharacterIsJoiner(neighbour) || nameCharacterIsHidden(neighbour) {
			return true
		}
	}
	return false
}

nameHasHiddenCharacters :: proc(name: string) -> bool {
	for character, at in name {
		if nameHidesAt(name, at, character) {
			return true
		}
	}
	return false
}

// name in quotation marks, for a sentence. Nothing in it can end the quotation or turn the text
// around it: a quotation mark and a backslash get a backslash, and a hidden character is spelled
// out. Joiners in their place stay, so that the name reads as it does elsewhere.
quoteName :: proc(name: string, allocator := context.temp_allocator) -> string {
	builder := strings.builder_make(allocator)
	strings.write_byte(&builder, '"')
	for character, at in name {
		switch {
		case character == '"' || character == '\\':
			strings.write_byte(&builder, '\\')
			strings.write_rune(&builder, character)
		case nameHidesAt(name, at, character):
			fmt.sbprintf(&builder, "\\u%04x", int(character))
		case:
			strings.write_rune(&builder, character)
		}
	}
	strings.write_byte(&builder, '"')
	return strings.to_string(builder)
}
