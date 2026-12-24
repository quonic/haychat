package common

import "core:fmt"
import "core:strings"

// The text of names that somebody else may have chosen: of people, rooms, roles and servers.
// Some characters leave no mark of their own but make a name look like another one, or turn the
// text around it on the same line. Message text is not meant: writing from right to left, and
// some scripts and emoji, need them there.

// Whether character is one of those: a control character, one that sets the direction of the text
// around it, one without a width, or a line separator.
nameCharacterIsHidden :: proc(character: rune) -> bool {
	switch character {
	case 0 ..< 0x20, 0x7f ..= 0x9f:
		return true
	case 0x061c, 0x200b ..= 0x200f, 0x2028 ..= 0x202e, 0x2060 ..= 0x2069, 0xfeff:
		return true
	}
	return false
}

nameHasHiddenCharacters :: proc(name: string) -> bool {
	for character in name {
		if nameCharacterIsHidden(character) {
			return true
		}
	}
	return false
}

// name in quotation marks, for a sentence. Nothing in it can end the quotation or hide: a
// quotation mark and a backslash get a backslash, and a hidden character is spelled out.
quoteName :: proc(name: string, allocator := context.temp_allocator) -> string {
	builder := strings.builder_make(allocator)
	strings.write_byte(&builder, '"')
	for character in name {
		switch {
		case character == '"' || character == '\\':
			strings.write_byte(&builder, '\\')
			strings.write_rune(&builder, character)
		case nameCharacterIsHidden(character):
			fmt.sbprintf(&builder, "\\u%04x", int(character))
		case:
			strings.write_rune(&builder, character)
		}
	}
	strings.write_byte(&builder, '"')
	return strings.to_string(builder)
}
