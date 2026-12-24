package common

import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// What somebody else reads as a name (of a person, a room, a role or a server) or as a reason or
// a note (#304). Some characters leave no mark of their own but make a name look like another
// one, or turn the text around it on the same line. Message text is not meant, and stays as it is.
//
// Names are short, and people are known by them, so the rule is strict (nameIsClear): what
// somebody types is refused with nameProblem's sentence, by the client and by the server. Only the
// display name at sign-in is cleaned instead (nameCleaned), so that nobody is locked out by the
// name they had yesterday. The server also compares display names without what does not show
// (nameHiddenPattern): between "Al" and "ice" a joiner does nothing one can see.
//
// Reasons, notes and descriptions are cleaned, never refused (reasonNormalized): nothing that one
// can see goes, and a refusal would name a character that the writer cannot find. Text copied from
// a page in Thai or Khmer has U+200B between its words, for instance. Writing from right to left
// needs only its letters and the three direction marks (U+200E, U+200F, U+061C), which move the
// punctuation next to them and no more. Everything that opens a stretch of text in another
// direction goes, closed or not: then nobody has to count which is closed where, and an override,
// which shows a word backwards, does no good even when it is closed.
//
// Stored names and reasons may be older than the rule. The client draws every text but messages
// through textCleaned (ui.textGet), so they show without what is hidden in them.
//
// Some of these characters belong in names all the same, where they do their work, and NameReader
// knows where that is:
//
// - The joiner and the non-joiner (U+200D, U+200C), between two characters that show: they make
//   one emoji of several, and shape letters in Persian, Hindi and other scripts.
// - U+FE0E and U+FE0F after a character that shows: they choose between its text and emoji style.
// - U+E0100 to U+E01EF after a Han character: they choose between its forms, which some Japanese
//   family names need.
// - Tag characters, in the flags of England, Scotland and Wales only.
//
// Refused though somebody may have it in a name: a joiner at the end of a word (old Malayalam
// text; today's has letters of their own for that).

// Accents and other marks on one character, more than any script stacks in a name. A longer
// stack draws over the lines above and below.
NAME_MARKS_MAX :: 4

// What never shows, wherever it stands: Unicode's Default_Ignorable_Code_Point (version 17) but
// for the joiners and U+FE0E and U+FE0F, and what else leaves no mark or turns the text.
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
	Mark, // Drawn on the character before it
	Space,
	Joiner,
	StyleSelector,
	FormSelector, // U+E0100 to U+E01EF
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
	case 0xe0100 ..= 0xe01ef:
		return .FormSelector
	}
	for range in NAME_HIDDEN_RANGES {
		if character >= range[0] && character <= range[1] {
			return .Hidden
		}
	}
	if unicode.is_nonspacing_mark(character) || unicode.is_enclosing_mark(character) {
		return .Mark
	}
	return .Shown
}

@(private = "file")
characterIsHan :: proc(character: rune) -> bool {
	switch character {
	case 0x3400 ..= 0x4dbf, 0x4e00 ..= 0x9fff, 0xf900 ..= 0xfaff, 0x20000 ..= 0x3ffff:
		return true
	}
	return false
}

// Reads a name character by character, a flag made of tag characters as one.
@(private = "file")
NameReader :: struct {
	rest:      string,
	before:    NameCharacter, // the one before rest; Hidden at the start and after a misplaced one
	character: rune, // the same one
	marks:     int, // on the last character that shows
}

@(private = "file")
NamePart :: struct {
	text:        string,
	character:   rune, // the first in text
	kind:        NameCharacter, // Hidden also for what is out of its place, or a mark too many
	misplaced:   bool, // Hidden only for where it stands
	invalid:     bool, // a byte that is not UTF-8, Hidden
	secondSpace: bool, // a space right after a space
}

@(private = "file")
NameReader_next :: proc(reader: ^NameReader) -> (part: NamePart, ok: bool) {
	if len(reader.rest) == 0 {
		return
	}
	character, size := utf8.decode_rune_in_string(reader.rest)
	if character == 0x1f3f4 { // the black flag
		for flag in NAME_TAG_FLAGS {
			if strings.has_prefix(reader.rest, flag) {
				size = len(flag)
			}
		}
	}
	part = {
		text      = reader.rest[:size],
		character = character,
		kind      = nameCharacterOf(character),
		invalid   = character == utf8.RUNE_ERROR && size == 1,
	}
	reader.rest = reader.rest[size:]
	inPlace := true
	switch part.kind {
	case .Hidden:
	case .Shown:
		reader.marks = 0
		if part.invalid {
			part.kind = .Hidden
		}
	case .Mark:
		inPlace =
			reader.before != .Hidden && reader.before != .Space && reader.marks < NAME_MARKS_MAX
		reader.marks += 1
	case .Space:
		part.secondSpace = reader.before == .Space
	case .Joiner:
		next, nextSize := utf8.decode_rune_in_string(reader.rest)
		nextKind := nameCharacterOf(next)
		if nextSize == 0 || next == utf8.RUNE_ERROR && nextSize == 1 {
			nextKind = .Hidden
		}
		inPlace =
			(nextKind == .Shown || nextKind == .Mark && reader.marks < NAME_MARKS_MAX) &&
			reader.before != .Hidden &&
			reader.before != .Space &&
			reader.before != .Joiner
	case .StyleSelector:
		inPlace = reader.before == .Shown || reader.before == .Mark
	case .FormSelector:
		inPlace = reader.before == .Shown && characterIsHan(reader.character)
	}
	if !inPlace {
		part.kind = .Hidden
		part.misplaced = true
	}
	reader.before = part.kind
	reader.character = character
	return part, true
}

// Whether name has a character that does not show, or that turns the text around it, or more marks
// on one character than NAME_MARKS_MAX, or a byte that is not UTF-8.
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

// Whether name reads as it is written: what every name that somebody else reads must be.
nameIsClear :: proc(name: string) -> bool {
	return nameSpacesAreClear(name) && !nameHasHiddenCharacters(name)
}

// What is wrong with a name that is not clear, as a sentence for whoever typed it, "" for nothing.
nameProblem :: proc(name: string) -> string {
	switch {
	case nameHasHiddenCharacters(name):
		return NAME_HIDDEN_MESSAGE
	case !nameSpacesAreClear(name):
		return NAME_SPACES_MESSAGE
	}
	return ""
}

// Whether name may be a display name: clear, and neither too short nor too long.
nicknameIsValid :: proc(name: string) -> bool {
	return(
		len(name) <= NICKNAME_MAX_BYTES &&
		utf8.rune_count_in_string(name) >= NICKNAME_MIN_CHARACTERS &&
		nameIsClear(name) \
	)
}

NAME_HIDDEN_MESSAGE ::
	"The name contains a character that does not show, or too many accents on one letter. " +
	"Delete the name and type it again."
NAME_SPACES_MESSAGE :: "A name cannot have two spaces in a row, or one at either end."

// name without what makes it unclear: nameIsClear, or "" when nothing is left.
nameCleaned :: proc(name: string, allocator := context.temp_allocator) -> string {
	builder := strings.builder_make(0, len(name), allocator)
	reader := NameReader {
		rest = name,
	}
	space := ""
	for part in NameReader_next(&reader) {
		#partial switch part.kind {
		case .Hidden:
		case .Space:
			if len(space) == 0 {
				space = part.text
			}
		case:
			if strings.builder_len(builder) > 0 {
				strings.write_string(&builder, space)
			}
			space = ""
			strings.write_string(&builder, part.text)
		}
	}
	return strings.to_string(builder)
}

// A regular expression for PostgreSQL that matches every character that shows nothing by itself.
// The server compares display names without them (DATABASE_NAME_KEY_OPEN_SQL).
nameHiddenPattern :: proc(allocator := context.allocator) -> cstring {
	builder := strings.builder_make(allocator)
	strings.write_byte(&builder, '[')
	for range in NAME_HIDDEN_RANGES {
		// PostgreSQL has no null characters.
		fmt.sbprintf(&builder, "\\U%08x-\\U%08x", max(1, int(range[0])), int(range[1]))
	}
	strings.write_string(&builder, "\\u200c\\u200d\\ufe0e\\ufe0f]")
	pattern, _ := strings.to_cstring(&builder)
	return pattern
}

// What a part of a text, not of a name, is drawn and stored as: usually itself.
@(private = "file")
textPart :: proc(part: NamePart, lines: bool) -> string {
	switch part.character {
	case '\n':
		return "\n" if lines else " "
	case '\t', 0x2028, 0x2029:
		// Unicode's own line separators never become a line break: a ban's reason is one line of
		// the server's log, and is checked for line breaks before it is cleaned.
		return " "
	case 0x200e, 0x200f, 0x061c: // the direction marks
		return part.text
	}
	switch {
	case part.invalid:
		return "\ufffd"
	case part.kind != .Hidden:
		return part.text
	case part.misplaced && nameCharacterOf(part.character) != .Mark:
		// Harmless in a text, and old Malayalam ends words with a joiner.
		return part.text
	}
	return ""
}

// text without the characters that leave no mark or turn the text after them, and without marks
// stacked higher than NAME_MARKS_MAX. Without lines, a line break is a space. It is text itself
// when there is nothing to change.
textCleaned :: proc(
	text: string,
	lines := false,
	allocator := context.temp_allocator,
) -> string {
	plain := true
	for index in 0 ..< len(text) {
		plain &&= text[index] >= 0x20 && text[index] < 0x7f
	}
	if plain {
		return text
	}
	reader := NameReader {
		rest = text,
	}
	for part in NameReader_next(&reader) {
		if textPart(part, lines) != part.text {
			plain = true
			break
		}
	}
	if !plain {
		return text
	}
	builder := strings.builder_make(0, len(text), allocator)
	reader = {
		rest = text,
	}
	for part in NameReader_next(&reader) {
		strings.write_string(&builder, textPart(part, lines))
	}
	return strings.to_string(builder)
}

// Whether anything in text can be seen.
textShows :: proc(text: string) -> bool {
	for character in text {
		if kind := nameCharacterOf(character); kind == .Shown || kind == .Mark {
			return true
		}
	}
	return false
}

// A reason, note or description as the server keeps it: textCleaned with its lines, without the
// spaces around it, and "" when it shows nothing, so that a required reason cannot be filled with
// invisible characters.
reasonNormalized :: proc(reason: string, allocator := context.temp_allocator) -> string {
	if !textShows(reason) {
		return ""
	}
	isAround :: proc(character: rune) -> bool {
		#partial switch nameCharacterOf(character) {
		case .Space:
			return true
		case .Hidden:
			return character != 0x200e && character != 0x200f && character != 0x061c
		}
		return false
	}
	trimmed := strings.trim_right_proc(strings.trim_left_proc(reason, isAround), isAround)
	cleaned := textCleaned(trimmed, true, allocator)
	if raw_data(cleaned) == raw_data(trimmed) {
		return strings.clone(trimmed, allocator)
	}
	return cleaned
}

// Makes an owned reason, note or description what the server keeps of it. The old text is wiped,
// and no other copy is made: a sign-up reason is wiped when it is freed (#189).
normalizeReason :: proc(reason: ^string) {
	normalized := reasonNormalized(reason^, context.allocator)
	wipeAndDeleteString(reason)
	reason^ = normalized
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
		case part.invalid:
			fmt.sbprintf(&builder, "\\x%02x", part.text[0])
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
