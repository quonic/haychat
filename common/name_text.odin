package common

import "core:fmt"
import "core:slice"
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
// A name in Hebrew or Arabic turns the text beside it by its letters alone: a number after it goes
// to its other side, and two of them in a row change places. So a sentence of ours has each name
// through nameInText, which puts the two characters of an isolate around such a one (#333). This
// pair is the one thing of its kind that textCleaned keeps, closed and with no other in it. It
// cannot tell who wrote one: a file's name or an old name keeps a pair of its own too, which moves
// nothing outside of it.
//
// Some of these characters belong in names all the same, where they do their work, and NameReader
// knows where that is:
//
// - The joiner and the non-joiner (U+200D, U+200C), where they change what is drawn
//   (joinerIsInPlace): the joiner makes one emoji of several, the non-joiner keeps two letters of
//   Arabic and the scripts that join like it apart, and beside a virama both choose how India's
//   scripts tie two letters together.
// - U+FE0E and U+FE0F after a character that has a text and an emoji style, which they choose
//   between; after a digit, # or * only U+FE0F, and only in a keycap.
// - U+20E3, which makes a keycap of a digit, # or *, and the skin colors (U+1F3FB to U+1F3FF)
//   after an emoji that takes one, each right after it or after its U+FE0F or U+FE0E. Elsewhere
//   the client has no picture for them (#347).
// - U+E0100 to U+E01EF and U+FE00 to U+FE02 after a Han character, and U+180B to U+180F after a
//   Mongolian letter: they choose between its forms. Some Japanese family names need that.
// - What puts one letter under another in Khmer, Burmese and some others (NAME_STACKERS), between
//   two letters of its script.
// - Tag characters, in the flags of England, Scotland and Wales only.
//
// Two names can still look the same where such a character may do something but does not with the
// font at hand: a joiner between two emoji that make no picture together or beside a virama that
// ties nothing, or a style or form that the character has anyway.
//
// Refused though somebody may have it in a name: a joiner at the end of a word (old Malayalam
// text; today's has letters of their own for that), and a non-joiner after a letter that joins no
// letter after it anyway (typed in some Persian words, where it draws nothing).

// Accents and other marks on one character, more than any script stacks in a name. A longer
// stack draws over the lines above and below.
NAME_MARKS_MAX :: 4

// What never shows, wherever it stands: Unicode's Default_Ignorable_Code_Point (version 17) but
// for the joiners and U+FE0E and U+FE0F, and what else leaves no mark, turns the text or means
// nothing that two people could agree on.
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
	{0xe000, 0xf8ff}, // private use
	{0xfdd0, 0xfdef}, // no characters
	{0xfe00, 0xfe0d}, // variation selectors
	{0xfeff, 0xfeff},
	{0xffa0, 0xffa0}, // Hangul filler
	{0xfff0, 0xfffb}, // annotations at the end
	{0xfffe, 0xffff}, // no characters, like the last two of every plane
	{0x13430, 0x1343f}, // how hieroglyphs are put together
	{0x1bca0, 0x1bca3}, // shorthand controls
	{0x1d159, 0x1d159}, // a note without a head
	{0x1d173, 0x1d17a}, // music controls
	{0x1fffe, 0x1ffff},
	{0x2fffe, 0x2ffff},
	{0x3fffe, 0x3ffff},
	{0x4fffe, 0x4ffff},
	{0x5fffe, 0x5ffff},
	{0x6fffe, 0x6ffff},
	{0x7fffe, 0x7ffff},
	{0x8fffe, 0x8ffff},
	{0x9fffe, 0x9ffff},
	{0xafffe, 0xaffff},
	{0xbfffe, 0xbffff},
	{0xcfffe, 0xcffff},
	{0xdfffe, 0xdffff},
	{0xe0000, 0xe0fff}, // tags, more variation selectors
	{0xefffe, 0x10ffff}, // private use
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
	FormSelector, // of a Han character or a Mongolian letter
	Stacker, // in NAME_STACKERS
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
	case 0xe0100 ..= 0xe01ef, 0xfe00 ..= 0xfe02, 0x180b ..= 0x180f:
		return .FormSelector
	}
	for stacker in NAME_STACKERS {
		if character == stacker[0] {
			return .Stacker
		}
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

@(private = "file")
takesKeycap :: proc(character: rune) -> bool {
	switch character {
	case '0' ..= '9', '#', '*':
		return true
	}
	return false
}

// Whether both are in the same block of 128 characters, as the letters and signs of one of
// India's scripts are.
@(private = "file")
charactersShareBlock :: proc(a, b: rune) -> bool {
	return a >> 7 == b >> 7
}

// Whether a joiner changes anything between base with its marks, the last of which is before (or
// base itself), and next.
@(private = "file")
joinerIsInPlace :: proc(joiner, base, before, next: rune) -> bool {
	switch {
	case slice.contains(NAME_VIRAMAS[:], before):
		return(
			charactersShareBlock(base, before) &&
			charactersShareBlock(before, next) &&
			unicode.is_letter(next) \
		)
	case joiner == 0x200d && slice.contains(NAME_VIRAMAS[:], next):
		// Bengali ra before the sign of ya
		return before == base && charactersShareBlock(before, next) && unicode.is_letter(before)
	case joiner == 0x200c:
		return(
			nameInRanges(NAME_JOINING_LETTERS[:], base) &&
			(nameInRanges(NAME_JOINING_LETTERS[:], next) ||
					nameInRanges(NAME_ENDING_LETTERS[:], next)) \
		)
	}
	return(
		(before == base || before == 0xfe0f) &&
		(unicode.is_emoji_extended_pictographic(base) || unicode.is_emoji_modifier(base)) &&
		unicode.is_emoji_extended_pictographic(next) \
	)
}

// Whether letter is one of the script that stacker belongs to.
@(private = "file")
stackerHasLetter :: proc(stacker, letter: rune) -> bool {
	for row in NAME_STACKERS {
		if stacker == row[0] && letter >= row[1] && letter <= row[2] {
			return unicode.is_letter(letter)
		}
	}
	return false
}

// What nameInText puts around a name, U+2068 and U+2069.
@(private = "file")
ISOLATE_START :: "\u2068"
@(private = "file")
ISOLATE_END :: "\u2069"

// Whether the isolate that starts before rest ends in its line, before anything like it.
@(private = "file")
isolateEnds :: proc(rest: string) -> bool {
	for character in rest {
		switch character {
		case 0x2069:
			return true
		case 0x2066 ..= 0x2068, '\n':
			return false
		}
	}
	return false
}

// Reads a name character by character, a flag made of tag characters as one.
@(private = "file")
NameReader :: struct {
	rest:      string,
	before:    NameCharacter, // the one before rest; Hidden at the start and after a misplaced one
	character: rune, // the same one
	base:      rune, // the last one that shows and is no mark
	marks:     int, // on base
	isolates:  bool, // behind the start of an isolate that ends, and before its end
}

@(private = "file")
NamePart :: struct {
	text:        string,
	character:   rune, // the first in text
	kind:        NameCharacter, // Hidden also for what is out of its place, or a mark too many
	misplaced:   bool, // Hidden only for where it stands
	invalid:     bool, // a byte that is not UTF-8, Hidden
	secondSpace: bool, // a space right after a space
	isolates:    bool, // one of the two characters of an isolate, Hidden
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
	next, _ := utf8.decode_rune_in_string(reader.rest) // no letter, mark or emoji at the end
	// With nothing but its style between them
	followsBase := reader.before == .Shown || reader.before == .StyleSelector
	inPlace := true
	switch part.kind {
	case .Hidden:
		switch character {
		case 0x2068:
			reader.isolates = isolateEnds(reader.rest)
			part.isolates = reader.isolates
		case 0x2069:
			part.isolates = reader.isolates
			reader.isolates = false
		}
	case .Shown:
		if unicode.is_emoji_modifier(character) {
			inPlace = followsBase && nameInRanges(NAME_SKIN_COLORED[:], reader.base)
		}
		reader.marks = 0
		reader.base = character
		if part.invalid {
			part.kind = .Hidden
		}
	case .Mark:
		inPlace =
			reader.before != .Hidden && reader.before != .Space && reader.marks < NAME_MARKS_MAX
		if character == 0x20e3 {
			inPlace &&= followsBase && takesKeycap(reader.base)
		}
		reader.marks += 1
	case .Space:
		part.secondSpace = reader.before == .Space
	case .Joiner:
		#partial switch reader.before {
		case .Shown, .Mark, .StyleSelector:
			inPlace = joinerIsInPlace(character, reader.base, reader.character, next)
		case:
			inPlace = false
		}
	case .StyleSelector:
		inPlace = reader.before == .Shown
		if takesKeycap(reader.character) {
			inPlace &&= character == 0xfe0f && next == 0x20e3
		} else {
			inPlace &&= nameInRanges(NAME_BOTH_STYLES[:], reader.character)
		}
	case .FormSelector:
		inPlace = reader.before == .Shown
		if character >= 0x180b && character <= 0x180f {
			// The vowel separator (U+180E) also follows the selector of the letter before it.
			inPlace ||=
				character == 0x180e &&
				reader.before == .FormSelector &&
				reader.character != 0x180e
			inPlace &&= reader.base >= 0x1820 && reader.base <= 0x18aa
		} else {
			inPlace &&= characterIsHan(reader.character)
		}
	case .Stacker:
		inPlace =
			(reader.before == .Shown || reader.before == .Mark) &&
			stackerHasLetter(character, reader.base) &&
			stackerHasLetter(character, next)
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

// Whether name may be a display name: clear, and neither too short nor too long. Characters are
// counted as the database counts them, so a letter with a combining accent is two.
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

// A regular expression for PostgreSQL that matches every character that shows nothing by itself,
// and U+20E3 and the skin colors where they are out of their place. The server compares display
// names without them (DATABASE_NAME_KEY_OPEN_SQL).
nameHiddenPattern :: proc(allocator := context.allocator) -> cstring {
	writeRanges :: proc(builder: ^strings.Builder, ranges: [][2]rune) {
		for range in ranges {
			// PostgreSQL has no null characters.
			fmt.sbprintf(builder, "\\U%08x-\\U%08x", max(1, int(range[0])), int(range[1]))
		}
	}
	SKIN_COLOR :: "[\\U0001f3fb-\\U0001f3ff]"
	// Only behind these does a skin color follow a style that is in its place.
	bothStyles := make([dynamic][2]rune, context.temp_allocator)
	for colored in NAME_SKIN_COLORED {
		for styled in NAME_BOTH_STYLES {
			first, last := max(colored[0], styled[0]), min(colored[1], styled[1])
			if first <= last {
				append(&bothStyles, [2]rune{first, last})
			}
		}
	}
	builder := strings.builder_make(allocator)
	strings.write_byte(&builder, '[')
	writeRanges(&builder, NAME_HIDDEN_RANGES[:])
	strings.write_string(&builder, "\\u200c\\u200d\\ufe0e\\ufe0f]")
	// Looks back only from behind the character: PostgreSQL would do it at every one otherwise.
	strings.write_string(&builder, "|\\u20e3(?<![0-9#*]\\ufe0f?\\u20e3)|" + SKIN_COLOR + "(?<![")
	writeRanges(&builder, NAME_SKIN_COLORED[:])
	strings.write_string(&builder, "]" + SKIN_COLOR + ")(?<![")
	writeRanges(&builder, bothStyles[:])
	strings.write_string(&builder, "][\\ufe0e\\ufe0f]" + SKIN_COLOR + ")")
	pattern, _ := strings.to_cstring(&builder)
	return pattern
}

// What a part of a text, not of a name, is drawn and stored as: usually itself. Isolates are for
// what is drawn only: nothing that somebody writes needs one.
@(private = "file")
textPart :: proc(part: NamePart, lines, isolates: bool) -> string {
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
	case part.kind != .Hidden || part.isolates && isolates:
		return part.text
	case part.misplaced && nameCharacterOf(part.character) != .Mark:
		// Harmless in a text, and old Malayalam ends words with a joiner.
		return part.text
	}
	return ""
}

// text without the characters that leave no mark or turn the text after them, and without marks
// stacked higher than NAME_MARKS_MAX. What nameInText puts around a name stays. Without lines, a
// line break is a space. It is text itself when there is nothing to change.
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
		if textPart(part, lines, true) != part.text {
			plain = true
			break
		}
	}
	if !plain {
		return text
	}
	builder := strings.builder_make(0, len(text), allocator)
	writeTextCleaned(&builder, text, lines, true)
	return strings.to_string(builder)
}

@(private = "file")
writeTextCleaned :: proc(builder: ^strings.Builder, text: string, lines, isolates: bool) {
	reader := NameReader {
		rest = text,
	}
	for part in NameReader_next(&reader) {
		strings.write_string(builder, textPart(part, lines, isolates))
	}
}

// Whether anything in text can be seen, if only a mark with no character under it.
textShows :: proc(text: string) -> bool {
	for character in text {
		#partial switch nameCharacterOf(character) {
		case .Shown, .Mark, .Stacker:
			return true
		}
	}
	return false
}

// A reason, note or description as the server keeps it: textCleaned with its lines, without the
// spaces around it, and "" when it shows nothing but marks, so that a required reason cannot be
// filled with invisible characters.
reasonNormalized :: proc(reason: string, allocator := context.temp_allocator) -> string {
	// From the first to the last character that shows, with what belongs to the last one.
	first, last := len(reason), 0
	for character, index in reason {
		_, size := utf8.decode_rune_in_string(reason[index:])
		#partial switch nameCharacterOf(character) {
		case .Shown:
			first = min(first, index)
			last = index + size
		case .Space, .Hidden:
		case:
			if last == index {
				last += size
			}
		}
	}
	if first >= last {
		return ""
	}
	// Direction marks at the ends stay: they decide on which side the punctuation is drawn.
	writeDirectionMarks :: proc(builder: ^strings.Builder, text: string) {
		for character in text {
			if character == 0x200e || character == 0x200f || character == 0x061c {
				strings.write_rune(builder, character)
			}
		}
	}
	builder := strings.builder_make(0, len(reason), allocator)
	writeDirectionMarks(&builder, reason[:first])
	writeTextCleaned(&builder, reason[first:last], true, false)
	writeDirectionMarks(&builder, reason[last:])
	return strings.to_string(builder)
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

// A name, or anything else short that somebody else chose, for a sentence or a line of ours that
// has more in it. With letters from right to left it gets an isolate around it, so that it and what
// is beside it stay in their places; otherwise it is name itself. Not for a name that stands alone,
// nor for the log and the fields of the harness's answers, which have the plain name.
nameInText :: proc(name: string, allocator := context.temp_allocator) -> string {
	if !turnsTextBeside(name) {
		return name
	}
	builder := strings.builder_make(0, len(name) + len(ISOLATE_START + ISOLATE_END), allocator)
	strings.write_string(&builder, ISOLATE_START)
	// Nothing in it ends the isolate, and a name that has been here before keeps one.
	writeTextCleaned(&builder, name, false, false)
	strings.write_string(&builder, ISOLATE_END)
	return strings.to_string(builder)
}

// "alice, bob" for a sentence, each name through nameInText.
namesInText :: proc(names: []string, allocator := context.temp_allocator) -> string {
	builder := strings.builder_make(allocator)
	for name, index in names {
		if index > 0 {
			strings.write_string(&builder, ", ")
		}
		strings.write_string(&builder, nameInText(name))
	}
	return strings.to_string(builder)
}

// text, a sentence of ours, as it is copied: without what nameInText put around the names in it,
// which nobody sees and a field for a name refuses. In the temp allocator.
textWithoutIsolates :: proc(text: string) -> string {
	result, _ := strings.remove_all(text, ISOLATE_START, context.temp_allocator)
	result, _ = strings.remove_all(result, ISOLATE_END, context.temp_allocator)
	return result
}

// Whether a text may move what stands beside it: with a character of the blocks that Unicode keeps
// for scripts from right to left, or one of the two marks that do as much without being seen. A new
// name cannot have such a mark, but a file's name or an old one may.
@(private)
turnsTextBeside :: proc(text: string) -> bool {
	for character in text {
		switch character {
		case 0x200e, 0x200f:
			return true
		case 0x0590 ..= 0x08ff, 0xfb1d ..= 0xfdff, 0xfe70 ..= 0xfefe:
			return true
		case 0x10800 ..= 0x10fff, 0x1e800 ..= 0x1efff:
			return true
		}
	}
	return false
}

// name in quotation marks, for a sentence. Nothing in it can look like the end of the quotation
// or turn the text around it: what looks like a quotation mark, and a backslash, get a backslash,
// and a hidden character, a space that is not the plain one and one after another are spelled
// out. Joiners and selectors in their place stay, so that the name reads as it does elsewhere. A
// name from right to left has its isolate (nameInText) between the quotation marks.
quoteName :: proc(name: string, allocator := context.temp_allocator) -> string {
	builder := strings.builder_make(allocator)
	isolated := turnsTextBeside(name)
	strings.write_string(&builder, isolated ? `"` + ISOLATE_START : `"`)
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
	strings.write_string(&builder, isolated ? ISOLATE_END + `"` : `"`)
	return strings.to_string(builder)
}
