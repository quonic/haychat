package common

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(test)
testNameHasHiddenCharacters :: proc(t: ^testing.T) {
	plain := []string {
		"",
		"Home",
		"Zoë",
		"हिन्दी",
		"עברית",
		"日本語",
		"한국어",
		"e\u0301",
		"a b",
		"a\u3000b", // a space shows
	}
	for name in plain {
		testing.expectf(t, !nameHasHiddenCharacters(name), "expected %s taken", name)
	}

	Class :: struct {
		what:   string,
		ranges: [][2]rune,
	}
	classes := []Class {
		{"control characters", {{0, 0x1f}, {0x7f, 0x9f}}},
		{"direction", {{0x061c, 0x061c}, {0x200e, 0x200f}, {0x202a, 0x202e}, {0x2066, 0x2069}}},
		{"line separators", {{0x2028, 0x2029}}},
		{"no width", {{0x200b, 0x200b}, {0x2060, 0x2065}, {0x206a, 0x206f}, {0xfeff, 0xfeff}}},
		{"soft hyphen and joiners of marks", {{0xad, 0xad}, {0x034f, 0x034f}}},
		{"Hangul fillers", {{0x115f, 0x1160}, {0x3164, 0x3164}, {0xffa0, 0xffa0}}},
		{"Khmer and Mongolian", {{0x17b4, 0x17b5}, {0x180b, 0x180f}}},
		{"empty Braille cell", {{0x2800, 0x2800}}},
		{"variation selectors", {{0xfe00, 0xfe0d}, {0xe0100, 0xe01ef}}},
		{"annotations", {{0xfff0, 0xfffb}}},
		{"shorthand and music", {{0x1bca0, 0x1bca3}, {0x1d173, 0x1d17a}}},
		{"tags", {{0xe0000, 0xe007f}, {0xe0fff, 0xe0fff}}},
	}
	for class in classes {
		for range in class.ranges {
			for character in range[0] ..= range[1] {
				name := fmt.tprintf("a%rb", character)
				hidden := nameHasHiddenCharacters(name)
				testing.expectf(t, hidden, "%s: expected U+%04X found", class.what, character)
			}
		}
	}
	// The characters around the ranges.
	around := []rune {
		0x20, 0x7e, 0xa0, 0xac, 0xae, 0x034e, 0x0350, 0x061b, 0x061d, 0x115e, 0x1161, 0x17b3,
		0x17b6, 0x180a, 0x1810, 0x200a, 0x2010, 0x2027, 0x202f, 0x205f, 0x2070, 0x27ff, 0x2801,
		0x3163, 0x3165, 0xfdff, 0xfe10, 0xfefe, 0xff00, 0xff9f, 0xffa1, 0xffef, 0xfffc, 0xfffd,
		0x1bc9f, 0x1bca4, 0x1d172, 0x1d17b, 0xdffff, 0xe1000,
	}
	for character in around {
		name := fmt.tprintf("a%rb", character)
		testing.expectf(t, !nameHasHiddenCharacters(name), "expected U+%04X taken", character)
	}
}

// Joiners, the emoji style selectors and tag characters are part of a name where they do their
// work, and nowhere else.
@(test)
testNameCharactersInTheirPlace :: proc(t: ^testing.T) {
	england :: "\U0001f3f4\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f"
	scotland :: "\U0001f3f4\U000e0067\U000e0062\U000e0073\U000e0063\U000e0074\U000e007f"
	wales :: "\U0001f3f4\U000e0067\U000e0062\U000e0077\U000e006c\U000e0073\U000e007f"
	names := []string {
		"👨\u200d👩\u200d👧\u200d👦",
		"Zoë 🏳\ufe0f\u200d🌈",
		"👩🏽\u200d🚀",
		"علی\u200cرضا",
		"क्\u200dष",
		"র\u200d্য",
		"a\u200db\u200cc",
		"\u2764\ufe0f Home",
		"\u2764\ufe0e",
		"1\ufe0f\u20e3",
		"❤\ufe0f\u200d🔥",
		england,
		scotland + " Al",
		england + wales,
		"\U0001f3f4 Al",
	}
	for name in names {
		testing.expectf(t, !nameHasHiddenCharacters(name), "expected %s taken", name)
		testing.expect_value(t, quoteName(name), fmt.tprintf(`"%s"`, name))
	}

	refused := [][2]string {
		{"\u200d", `"\u200d"`},
		{"\u200dAl", `"\u200dAl"`},
		{"Al\u200c", `"Al\u200c"`},
		{"👨\u200d", `"👨\u200d"`},
		{"A\u200d\u200dl", `"A\u200d\u200dl"`},
		{"A\u200c\u200dl", `"A\u200c\u200dl"`},
		{"A\u200d\u200b\u200dl", `"A\u200d\u200b\u200dl"`},
		{"A\u202e\u200dl", `"A\u202e\u200dl"`},
		// Between two spaces it would hide that there are two.
		{"A \u200d l", `"A \u200d l"`},
		{"A\u200d l", `"A\u200d l"`},
		{"A\u200d\ufe0fl", `"A\u200d\ufe0fl"`},
		{"\ufe0fAl", `"\ufe0fAl"`},
		{"A \ufe0fl", `"A \ufe0fl"`},
		{"❤\ufe0f\ufe0f", "\"❤\ufe0f" + `\ufe0f"`},
		// A flag that is not one of the three, and one that is not finished.
		{"\U0001f3f4\U000e0075\U000e007f", `"🏴\U000e0075\U000e007f"`},
		{england[:len(england) - 4], ""},
	}
	for entry in refused {
		testing.expectf(t, nameHasHiddenCharacters(entry[0]), "expected %s refused", entry[1])
		if len(entry[1]) > 0 {
			testing.expect_value(t, quoteName(entry[0]), entry[1])
		}
	}
}

@(test)
testNameSpacesAreClear :: proc(t: ^testing.T) {
	for name in ([]string{"", "Al", "Al B", "The Old Home", "山田\u3000太郎", "Al\u00a0B"}) {
		testing.expectf(t, nameSpacesAreClear(name), "expected %q taken", name)
	}
	for space in ([]rune{0x20, 0xa0, 0x1680, 0x2000, 0x2007, 0x200a, 0x202f, 0x205f, 0x3000}) {
		names := []string {
			fmt.tprintf("%r", space),
			fmt.tprintf("%rAl", space),
			fmt.tprintf("Al%r", space),
			fmt.tprintf("Al %rB", space),
			fmt.tprintf("Al%r B", space),
		}
		for name in names {
			testing.expectf(t, !nameSpacesAreClear(name), "expected %q refused", name)
		}
	}
}

@(test)
testQuoteName :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"", `""`},
		{"Zoë हिन्दी", `"Zoë हिन्दी"`},
		{"O'Brien’s", `"O'Brien’s"`},
		{`Home", key AAAA`, `"Home\", key AAAA"`},
		{`Home\`, `"Home\\"`},
		{"a\u202eb\nc\ufeff", `"a\u202eb\u000ac\ufeff"`},
		{"a\u00adb\u3164", `"a\u00adb\u3164"`},
		// What looks like the quotation mark, also two halves of one.
		{"Home＂ Nothing else", `"Home\＂ Nothing else"`},
		{"Home'' b", `"Home'\' b"`},
		{"Home’′ b", `"Home’\′ b"`},
		// Spaces that would push the rest away, or are not what they seem.
		{"Home   b", `"Home \u0020\u0020b"`},
		{"山田\u3000太郎", `"山田\u3000太郎"`},
		{"a\u00a0b \u2003c", `"a\u00a0b \u2003c"`},
	}
	for entry in cases {
		testing.expect_value(t, quoteName(entry[0]), entry[1])
	}
	for mark in "ʺ˝ˮ˶ײ״“”„‟″‶❝❞〃〝〞〟＂" {
		quoted := quoteName(fmt.tprintf("a%rb", mark))
		testing.expect_value(t, quoted, fmt.tprintf("\"a\\%rb\"", mark))
	}
}

@(test)
testNameMarksAndForms :: proc(t: ^testing.T) {
	// Vietnamese, Hebrew with points, Tibetan, Bengali with a mark after a joiner, a keycap, and
	// one form of a character in a Japanese family name.
	taken := []string {
		"Nguye\u0302\u0303n",
		"שִׁיר",
		"བསྒྲུབས",
		"র\u200d্যাব",
		"1\ufe0f\u20e3",
		"葛\U000e0100城",
		"辻\U000e0101",
		"a\u0301\u0301\u0301\u0301b\u0301\u0301\u0301\u0301",
	}
	for name in taken {
		testing.expectf(t, nameIsClear(name), "expected %s taken", name)
		testing.expect_value(t, nameCleaned(name), name)
		testing.expect_value(t, textCleaned(name), name)
		testing.expect_value(t, quoteName(name), fmt.tprintf(`"%s"`, name))
	}
	// Each with what is left of it as a name, and how a sentence quotes it.
	refused := [][3]string {
		{"a\u0301\u0301\u0301\u0301\u0301\u0301b", "a\u0301\u0301\u0301\u0301b", ""},
		{"\u0301Al", "Al", `"\u0301Al"`},
		{"Al \u0301x", "Al x", `"Al \u0301x"`},
		{"a\u0301\u0301\u0301\u0301\u200d\u0301b", "a\u0301\u0301\u0301\u0301b", ""},
		{"Al\U000e0100", "Al", `"Al\U000e0100"`},
		{"\U000e0100葛", "葛", `"\U000e0100葛"`},
		{"葛\U000e0100\U000e0101", "葛\U000e0100", "\"葛\U000e0100" + `\U000e0101"`},
		{"Al\xffx", "Alx", `"Al\xffx"`},
		{"Al\xe2\x80", "Al", `"Al\xe2\x80"`},
	}
	for entry in refused {
		testing.expectf(t, !nameIsClear(entry[0]), "expected %q refused", entry[0])
		testing.expect_value(t, nameProblem(entry[0]), NAME_HIDDEN_MESSAGE)
		testing.expect_value(t, nameCleaned(entry[0]), entry[1])
		if len(entry[2]) > 0 {
			testing.expect_value(t, quoteName(entry[0]), entry[2])
		}
	}
	// U+FFFD itself is a character like any other.
	testing.expect(t, nameIsClear("Al\ufffd"), "expected U+FFFD taken")
}

@(test)
testNameCleaned :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"Al B", "Al B"},
		{"  Al \u200b  B\u202e ", "Al B"},
		{"Al\nB\u0000", "AlB"},
		{"山田\u3000 太郎", "山田\u3000太郎"},
		{"Al\u200dice\u200d", "Al\u200dice"},
		{" \u200b\u2800\u3164 ", ""},
		{"", ""},
	}
	for entry in cases {
		testing.expect_value(t, nameCleaned(entry[0]), entry[1])
	}
	testing.expect_value(t, nameProblem("Al B"), "")
	testing.expect_value(t, nameProblem("Al  B"), NAME_SPACES_MESSAGE)

	// Whatever comes in, what is left is a name that somebody could have typed.
	pieces := []string {
		"a", "葛", "👩", "\U0001f3f4", " ", "\u3000", "\u0301", "\u20e3", "\u200c", "\u200d",
		"\ufe0f", "\U000e0100", "\u200b", "\u202e", "\u2066", "\u200f", "\n", "\t", "\xff",
		"\xe2\x80",
		"\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f",
	}
	for _ in 0 ..< 20_000 {
		builder := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< rand.int_max(12) {
			strings.write_string(&builder, rand.choice(pieces))
		}
		name := strings.to_string(builder)
		cleaned := nameCleaned(name)
		if !nameIsClear(cleaned) || nameIsClear(name) && cleaned != name {
			testing.expectf(t, false, "%q became %q", name, cleaned)
			return
		}
		text := textCleaned(name, true)
		if !utf8.valid_string(text) || textCleaned(text, true) != text {
			testing.expectf(t, false, "the text %q became %q", name, text)
			return
		}
		free_all(context.temp_allocator)
	}
}

@(test)
testTextCleaned :: proc(t: ^testing.T) {
	// Each with what is left on one line, and with its lines.
	cases := [][3]string {
		{"spam", "spam", "spam"},
		{"one\ntwo\tthree", "one two three", "one\ntwo three"},
		{"one\r\ntwo\u2028three\u2029four", "one two three four", "one\ntwo three four"},
		// Stretches in another direction go, closed or not; the marks stay.
		{"\u202enab\u202c \u2067x\u2069 \u202b5", "nab x 5", "nab x 5"},
		{"\u200fשלום\u200e (!)", "\u200fשלום\u200e (!)", "\u200fשלום\u200e (!)"},
		{"ภาษา\u200bไทย", "ภาษาไทย", "ภาษาไทย"},
		{"می\u200cخواهم  نه", "می\u200cخواهم  نه", "می\u200cخواهم  نه"},
		{"ന\u200d a\ufe0f", "ന\u200d a\ufe0f", "ന\u200d a\ufe0f"},
		{"a\xffb", "a\ufffdb", "a\ufffdb"},
		{"\x1b[31m", "[31m", "[31m"},
		{"\u0301", "", ""},
		{
			"a\u0301\u0301\u0301\u0301\u0301b",
			"a\u0301\u0301\u0301\u0301b",
			"a\u0301\u0301\u0301\u0301b",
		},
	}
	for entry in cases {
		testing.expect_value(t, textCleaned(entry[0]), entry[1])
		testing.expect_value(t, textCleaned(entry[0], true), entry[2])
	}
	// Nothing is allocated for a text that stays as it is.
	text := "Zoë – 日本語"
	testing.expect(t, raw_data(textCleaned(text)) == raw_data(text), "expected the text itself")

	reasons := [][2]string {
		{"", ""},
		{"  \u200b\u202e\u2800 \u200f\n", ""},
		{" \u200b spam \n", "spam"},
		{"one\ntwo", "one\ntwo"},
		{"\u200fשלום.\u200f", "\u200fשלום.\u200f"},
	}
	for entry in reasons {
		testing.expect_value(t, reasonNormalized(entry[0]), entry[1])
	}
}

// The pattern is run by PostgreSQL in server.testLookAlikeNamesAgainstPostgreSQL.
@(test)
testNameHiddenPattern :: proc(t: ^testing.T) {
	pattern := nameHiddenPattern(context.temp_allocator)
	testing.expect(
		t,
		strings.has_prefix(string(pattern), `[\U00000001-\U0000001f\U0000007f-\U0000009f`),
		"expected the ranges without the null character",
	)
	testing.expect(
		t,
		strings.has_suffix(string(pattern), `\U000e0000-\U000e0fff\u200c\u200d\ufe0e\ufe0f]`),
		"expected the joiners and the style selectors",
	)
}
