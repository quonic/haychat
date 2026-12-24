package common

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// quoteName without what nameInText puts around a name from right to left.
@(private = "file")
quotedPlain :: proc(name: string) -> string {
	plain, _ := strings.remove_all(quoteName(name), "\u2068", context.temp_allocator)
	plain, _ = strings.remove_all(plain, "\u2069", context.temp_allocator)
	return plain
}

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
		{"variation selectors", {{0xfe00, 0xfe0f}, {0xe0100, 0xe01ef}}},
		{"joiners", {{0x200c, 0x200d}}},
		{"annotations", {{0xfff0, 0xfffb}}},
		{"shorthand and music", {{0x1bca0, 0x1bca3}, {0x1d159, 0x1d159}, {0x1d173, 0x1d17a}}},
		{"hieroglyph format", {{0x13430, 0x1343f}}},
		{"no characters", {{0xfdd0, 0xfdef}, {0xfffe, 0xffff}, {0x1fffe, 0x1ffff}}},
		{"private use", {{0xe000, 0xf8ff}, {0xf0000, 0xf00ff}, {0x10ff00, 0x10ffff}}},
		{"tags", {{0xe0000, 0xe007f}, {0xe0fff, 0xe0fff}}},
		{"a keycap and skin colors", {{0x20e3, 0x20e3}, {0x1f3fb, 0x1f3ff}}},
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
	for plane in rune(0) ..= 16 {
		for last in ([]rune{0xfffe, 0xffff}) {
			name := fmt.tprintf("a%rb", plane << 16 + last)
			testing.expectf(t, nameHasHiddenCharacters(name), "expected %q found", name)
		}
	}
	// What puts one letter under another shows nothing after one of another script.
	for stacker in NAME_STACKERS {
		name := fmt.tprintf("a%rb", stacker[0])
		testing.expectf(t, nameHasHiddenCharacters(name), "expected %q found", name)
	}
	// The characters around the ranges.
	around := []rune {
		0x20, 0x7e, 0xa0, 0xac, 0xae, 0x034e, 0x0350, 0x061b, 0x061d, 0x115e, 0x1161, 0x17b3,
		0x17b6, 0x180a, 0x1810, 0x200a, 0x2010, 0x2027, 0x202f, 0x205f, 0x2070, 0x27ff, 0x2801,
		0x3163, 0x3165, 0xfdff, 0xfe10, 0xfefe, 0xff00, 0xff9f, 0xffa1, 0xffef, 0xfffc, 0xfffd,
		0x1bc9f, 0x1bca4, 0x1d158, 0x1d15a, 0x1d172, 0x1d17b, 0xdfffd, 0xe1000, 0xd7ff, 0xf900,
		0xfdcf, 0xfdf0, 0x1342f, 0x13440, 0x1fffd, 0x20000, 0xefffd, 0x20e2, 0x20e4, 0x1f3fa,
		0x1f400,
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
		"👩🏽\u200d🤝\u200d👨🏻",
		"Al 👍🏿!",
		"\u261d🏻\u261d\ufe0f🏼\u261d\ufe0e🏽",
		"👍🏾👍🏾\u0301",
		"👋🏽 🧑🏽 🫱🏻 🕴🏽",
		"علی\u200cرضا",
		"क्\u200dष",
		"र्\u200cष",
		"র\u200d্য",
		"ශ්\u200dරී",
		"نام\u200cه",
		"می\u200cخواهم",
		"\u1820\u200c\u1820",
		"\u2764\ufe0f Home",
		"\u2764\ufe0e",
		"1\ufe0f\u20e3",
		"#\ufe0f\u20e3",
		"*\u20e3 1\u20e3\u0301",
		"👁\ufe0f\u200d🗨\ufe0f",
		"❤\ufe0f\u200d🔥",
		england,
		scotland + " Al",
		england + wales,
		"\U0001f3f4 Al",
	}
	for name in names {
		testing.expectf(t, !nameHasHiddenCharacters(name), "expected %s taken", name)
		testing.expect_value(t, quotedPlain(name), fmt.tprintf(`"%s"`, name))
	}

	refused := [][2]string {
		{"\u200d", `"\u200d"`},
		{"\u200dAl", `"\u200dAl"`},
		{"Al\u200c", `"Al\u200c"`},
		{"👨\u200d", `"👨\u200d"`},
		// Where they change nothing, so that two names would look the same (#304).
		{"gen\u200ceral", `"gen\u200ceral"`},
		{"Al\u200dice", `"Al\u200dice"`},
		{"admin\ufe0f", `"admin\ufe0f"`},
		{"a\ufe0edmin", `"a\ufe0edmin"`},
		{"山\u200d田", `"山\u200d田"`},
		{"한\u200c국", `"한\u200c국"`},
		{"ди\u200cма", `"ди\u200cма"`},
		{"שׁ\u200cל", `"שׁ\u200cל"`},
		{"ก\u200cข", `"ก\u200cข"`},
		{"1\ufe0f", `"1\ufe0f"`},
		{"1\ufe0e\u20e3", `"1\ufe0e\u20e3"`},
		{"1\ufe0f2", `"1\ufe0f2"`},
		{"👨\u200dAl", `"👨\u200dAl"`},
		{"Al\u200d👨", `"Al\u200d👨"`},
		{"👨\u0301\u200d👩", "\"👨\u0301" + `\u200d👩"`},
		{"👨\u200c👩", `"👨\u200c👩"`},
		{"\U0001f3f3\ufe0fl\ufe0f", "\"\U0001f3f3\ufe0fl" + `\ufe0f"`},
		// Persian: dal does not join the next letter anyway, and the hamza no letter at all.
		{"د\u200cن", `"د\u200cن"`},
		{"ن\u200cء", `"ن\u200cء"`},
		{"ن\u200dن", `"ن\u200dن"`},
		{"ن\u200ca", `"ن\u200ca"`},
		{"a\u200cن", `"a\u200cن"`},
		// Without a virama, with one of another script, and before a letter of another one.
		{"क\u200dष", `"क\u200dष"`},
		{"ক্\u200dष", "\"ক্" + `\u200dष"`},
		{"a्\u200dष", "\"a्" + `\u200dष"`},
		{"ক\u200c্ষ", `"ক\u200c\u09cdষ"`},
		// Before a virama only right after a letter.
		{"রা\u200d্য", "\"রা" + `\u200d\u09cdয"`},
		{"১\u200d্য", `"১\u200d\u09cdয"`},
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
			testing.expect_value(t, quotedPlain(entry[0]), entry[1])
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
		// From right to left, with nothing in it that ends the isolate.
		{"אבי", "\"\u2068אבי\u2069\""},
		{"אב\"\u2069י", "\"\u2068אב\\\"\\u2069י\u2069\""},
		{"5\u200f", "\"\u20685\\u200f\u2069\""},
	}
	for entry in cases {
		testing.expect_value(t, quoteName(entry[0]), entry[1])
	}
	for mark in "ʺ˝ˮ˶ײ״“”„‟″‶❝❞〃〝〞〟＂" {
		quoted := quoteName(fmt.tprintf("a%rb", mark))
		// Two of them are Hebrew's.
		inside := nameInText(fmt.tprintf("a\\%rb", mark))
		testing.expect_value(t, quoted, fmt.tprintf("\"%s\"", inside))
	}
}

@(test)
testNameInText :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for name in ([?]string{"", "Zoë", "हिन्दी 5", "山田", "👩\u200d💻"}) {
		same := nameInText(name)
		testing.expect(t, raw_data(same) == raw_data(name), "expected the name itself")
		testing.expect_value(t, len(same), len(name))
	}
	// Hebrew, Arabic and its forms, Syriac, N'Ko, Adlam, Phoenician, and one letter among others
	names := [?]string{"אבי", "سارة", "\ufb1d", "\ufe8d", "ܐ", "ߊ", "𞤀", "𐤀", "abc א 5", "٣"}
	for name in names {
		isolated := fmt.tprintf("\u2068%s\u2069", name)
		testing.expect_value(t, nameInText(name), isolated)
		testing.expect_value(t, nameInText(isolated), isolated)
		testing.expect_value(t, textCleaned(isolated), isolated)
		testing.expect(t, len(nameProblem(isolated)) > 0, "expected no name with an isolate")
		copied := textWithoutIsolates(fmt.tprintf("%s added %s", isolated, isolated))
		testing.expect_value(t, copied, fmt.tprintf("%s added %s", name, name))
	}
	// The marks that turn a text without a letter. A new name has none, a file's may.
	for name in ([?]string{"5\u200f", "\u200f5", "\u200e5", "a\u061c5.pdf"}) {
		isolated := fmt.tprintf("\u2068%s\u2069", name)
		testing.expect_value(t, nameInText(name), isolated)
		testing.expect_value(t, textCleaned(isolated), isolated)
	}
	// Nothing in an old name ends the isolate or starts another.
	testing.expect_value(t, nameInText("אב\u2069\u202eי\u2068"), "\u2068אבי\u2069")
	testing.expect_value(t, namesInText({"bob", "אבי", "mira"}), "bob, \u2068אבי\u2069, mira")
	testing.expect_value(t, namesInText({}), "")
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
		"\u8fbb\ufe00\u3007",
		// Khmer, one with a mark before the stacker; Burmese, one with a mark before it too; Tai
		// Tham; Meetei Mayek with letters of its two blocks; Mongolian with a form, with its vowel
		// separator and with both.
		"ខ្មែរ",
		"ម៉្យាង",
		"စက္ကူ",
		"အင်္ဂလိပ်",
		"\u1a20\u1a60\u1a21",
		"\uabc0\uaaf6\uabc1",
		"\uaae2\uaaf6\uabc1",
		"\u182d\u180b\u1820",
		"\u182d\u180e\u1820",
		"\u1828\u180b\u180e\u1820",
		"a\u0301\u0301\u0301\u0301b\u0301\u0301\u0301\u0301",
	}
	for name in taken {
		testing.expectf(t, nameIsClear(name), "expected %s taken", name)
		testing.expect_value(t, nameCleaned(name), name)
		testing.expect_value(t, textCleaned(name), name)
		testing.expect_value(t, quotedPlain(name), fmt.tprintf(`"%s"`, name))
	}
	// Each with what is left of it as a name, and how a sentence quotes it.
	refused := [][3]string {
		{"a\u0301\u0301\u0301\u0301\u0301\u0301b", "a\u0301\u0301\u0301\u0301b", ""},
		{"\u0301Al", "Al", `"\u0301Al"`},
		{"Al \u0301x", "Al x", `"Al \u0301x"`},
		{"a\u0301\u0301\u0301\u0301\u200d\u0301b", "a\u0301\u0301\u0301\u0301b", ""},
		{"Al\U000e0100", "Al", `"Al\U000e0100"`},
		{"Al\ufe00", "Al", `"Al\ufe00"`},
		{"Al\u180b", "Al", `"Al\u180b"`},
		{"葛\u180b", "葛", `"葛\u180b"`},
		{"葛\ufe03", "葛", `"葛\ufe03"`},
		{"adm\u17d2in", "admin", `"adm\u17d2in"`},
		{"adm\u1039in", "admin", `"adm\u1039in"`},
		{"ខ្", "ខ", `"ខ\u17d2"`},
		{"ខ្a", "ខa", `"ខ\u17d2a"`},
		{"ខ \u17d2ម", "ខ ម", `"ខ \u17d2ម"`},
		{"a្ម", "aម", `"a\u17d2ម"`},
		{"១្ម", "១ម", `"១\u17d2ម"`},
		{"ខ្១", "ខ១", `"ខ\u17d2១"`},
		{"ខ្្ម", "ខម", `"ខ\u17d2\u17d2ម"`},
		// Cherokee and Ethiopic letters are between the two blocks of Meetei Mayek.
		{"\uab7a\uaaf6\uab83\uab7a", "\uab7a\uab83\uab7a", ""},
		{"\uabc0\uaaf6\uab01", "\uabc0\uab01", ""},
		{"\u1828\u180e\u180e\u1820", "\u1828\u180e\u1820", ""},
		{"\u1828\u180e\u180b\u1820", "\u1828\u180e\u1820", ""},
		{"葛\U000e0100\u180e", "葛\U000e0100", ""},
		{"Al\uf8ff", "Al", `"Al\uf8ff"`},
		{"\U000e0100葛", "葛", `"\U000e0100葛"`},
		{"葛\U000e0100\U000e0101", "葛\U000e0100", "\"葛\U000e0100" + `\U000e0101"`},
		{"Al\xffx", "Alx", `"Al\xffx"`},
		// A keycap only on a digit, # or *, once, and nothing between them but U+FE0F (#347).
		{"Bob\u20e3", "Bob", `"Bob\u20e3"`},
		{"B\u20e3ob", "Bob", `"B\u20e3ob"`},
		{"\u20e3Al", "Al", `"\u20e3Al"`},
		{"1 \u20e3", "1", `"1 \u20e3"`},
		{"👩\u20e3", "👩", `"👩\u20e3"`},
		{"❤\ufe0f\u20e3", "❤\ufe0f", "\"❤\ufe0f" + `\u20e3"`},
		{"\u0663\u20e3", "\u0663", "\"\u0663" + `\u20e3"`}, // An Arabic digit has none.
		{"1\u20e3\u20e3", "1\u20e3", "\"1\u20e3" + `\u20e3"`},
		{"1\u0301\u20e3", "1\u0301", "\"1\u0301" + `\u20e3"`},
		{"1\ufe0e\u20e3", "1", `"1\ufe0e\u20e3"`},
		{"1\u200b\u20e3", "1", `"1\u200b\u20e3"`},
		// A skin color only on an emoji that takes one, once, and right after it or its style.
		{"Bob🏽", "Bob", `"Bob\U0001f3fd"`},
		{"B🏽ob", "Bob", `"B\U0001f3fdob"`},
		{"🏽Al", "Al", `"\U0001f3fdAl"`},
		{"Al 🏽", "Al", `"Al \U0001f3fd"`},
		{"1🏽", "1", `"1\U0001f3fd"`},
		{"🦀🏽", "🦀", `"🦀\U0001f3fd"`},
		{"❤\ufe0f🏽", "❤\ufe0f", "\"❤\ufe0f" + `\U0001f3fd"`},
		{"👩🏽🏻", "👩🏽", `"👩🏽\U0001f3fb"`},
		{"👩 🏽", "👩", `"👩 \U0001f3fd"`},
		{"👩\u0301🏽", "👩\u0301", "\"👩\u0301" + `\U0001f3fd"`},
		{"👩\u200d🏽", "👩", `"👩\u200d\U0001f3fd"`},
		{"👩\u200b🏽", "👩", `"👩\u200b\U0001f3fd"`},
		// A style for an emoji that has only one is out of its place, and so is what is behind it.
		{"👋\ufe0f🏽", "👋", `"👋\ufe0f\U0001f3fd"`},
		{"🦀🏽\u200d🚀", "🦀🚀", `"🦀\U0001f3fd\u200d🚀"`},
		{"Al\xe2\x80", "Al", `"Al\xe2\x80"`},
	}
	for entry in refused {
		testing.expectf(t, !nameIsClear(entry[0]), "expected %q refused", entry[0])
		testing.expect_value(t, nameProblem(entry[0]), NAME_HIDDEN_MESSAGE)
		testing.expect_value(t, nameCleaned(entry[0]), entry[1])
		if len(entry[2]) > 0 {
			testing.expect_value(t, quotedPlain(entry[0]), entry[2])
		}
	}
	// U+FFFD itself is a character like any other.
	testing.expect(t, nameIsClear("Al\ufffd"), "expected U+FFFD taken")
}

// A display name has two characters or more, counted as PostgreSQL's char_length counts them: an
// accent of its own, a form selector and a skin color each count, and one that is out of place makes
// the name no name.
@(test)
testNicknameIsValid :: proc(t: ^testing.T) {
	valid := []string {
		"Al",
		"李明",
		"Zoë",
		"e\u0301",
		"葛\U000e0100",
		"❤\ufe0f",
		"👋🏽",
		"🇫🇷",
		strings.repeat("a", NICKNAME_MAX_BYTES, context.temp_allocator),
	}
	for name in valid {
		testing.expectf(t, nicknameIsValid(name), "expected %q taken", name)
		testing.expect(t, len(name) >= NICKNAME_MIN_BYTES, name)
	}
	invalid := []string {
		"",
		"A",
		"é",
		"李",
		"👩",
		"李\u200b",
		"A\u200d",
		"A🏽",
		"\u0301a",
		"A ",
		" ",
		"  ",
		strings.repeat("a", NICKNAME_MAX_BYTES + 1, context.temp_allocator),
		strings.repeat("明", 11, context.temp_allocator),
	}
	for name in invalid {
		testing.expectf(t, !nicknameIsValid(name), "expected %q refused", name)
	}
}

@(test)
testNameCleaned :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"Al B", "Al B"},
		{"  Al \u200b  B\u202e ", "Al B"},
		{"Al\nB\u0000", "AlB"},
		{"山田\u3000 太郎", "山田\u3000太郎"},
		{"Al\u200dice\u200d", "Alice"},
		{"علی\u200cرضا\u200c", "علی\u200cرضا"},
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
		"a", "1", "葛", "👩", "\U0001f3f4", "\u2764", "\u0646", "\u0915", "\u094d", "\u1781",
		"\u17d2", "\u1820", "\u180b", "\u180e", " ", "\u3000", "\u0301", "\u20e3", "\u200c",
		"\u200d",
		"#", "👍", "🦀", "🏽", "🏿",
		"\ufe0f", "\ufe00", "\U000e0100", "\u200b", "\u202e", "\u2066", "\u200f", "\n", "\t",
		"\xff",
		"\xe2\x80",
		"\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f",
	}
	for _ in 0 ..< 20_000 {
		builder := strings.builder_make(context.temp_allocator)
		count := rand.int_max(12)
		for _ in 0 ..< count {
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
		reason := reasonNormalized(name)
		if reasonNormalized(reason) != reason || textShows(reason) != (len(reason) > 0) {
			testing.expectf(t, false, "the reason %q became %q", name, reason)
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
		// What nameInText puts around a name stays, closed and with no other in it.
		{"\u2068אבי\u2069 (5)", "\u2068אבי\u2069 (5)", "\u2068אבי\u2069 (5)"},
		{"\u2068\u2068אבי\u2069\u2069 5", "\u2068אבי\u2069 5", "\u2068אבי\u2069 5"},
		{"\u2068\u202eא\u202c\u2069", "\u2068א\u2069", "\u2068א\u2069"},
		{"\u2068אבי 5", "אבי 5", "אבי 5"},
		{"אבי\u2069 5", "אבי 5", "אבי 5"},
		{"\u2068א\nב\u2069", "א ב", "א\nב"},
		{"\u2068א\u2067ב\u2069", "אב", "אב"},
		// A square of its own beside most emoji
		{"Bob\u20e3 1\u20e3 🦀🏽", "Bob 1\u20e3 🦀🏽", "Bob 1\u20e3 🦀🏽"},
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
		// Nothing but the marks stays at the ends, however the spaces lie between them.
		{"\u200e \u200fspam…\u200f \u200e \u200b", "\u200e\u200fspam…\u200f\u200e"},
		{"\u0301 spam \u0301", "spam"},
		{"\u0301", ""},
		{"ന\u200d ", "ന\u200d"},
		{"\u2068אבי\u2069 (5)", "אבי (5)"},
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
		strings.contains(string(pattern), `\U000efffe-\U0010ffff\u200c\u200d\ufe0e\ufe0f]|`),
		"expected the joiners and the style selectors",
	)
}
