package bidi

import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

// Unicode's two tests of the algorithm and the files that tables.odin is made from, where Fedora's
// package unicode-ucd puts them. The tests that read them are skipped with a warning without it,
// unless HAYCHAT_REQUIRE_BIDI_TESTS=1 (check.sh sets it) makes that a failure.
UNICODE_FOLDER :: "/usr/share/unicode/ucd/"
BIDI_TEST_REQUIRE_ENV :: "HAYCHAT_REQUIRE_BIDI_TESTS"

// Every case that Unicode gives in classes, for a paragraph that goes to the right, to the left or
// by its first letter: 770,241 of them.
@(test)
testUnicodeCasesByClass :: proc(t: ^testing.T) {
	file, version, found := unicodeFile(t, "BidiTest.txt")
	if !found {
		return
	}
	defer delete(file)
	levels, order: string
	count, wrong := 0, 0
	rest := file
	for line in strings.split_lines_iterator(&rest) {
		switch {
		case line == "" || line[0] == '#':
		case strings.has_prefix(line, "@Levels:"):
			levels = line[len("@Levels:"):]
		case strings.has_prefix(line, "@Reorder:"):
			order = line[len("@Reorder:"):]
		case line[0] == '@': // Unicode may add others.
		case:
			names, _, bases := strings.partition(line, ";")
			classes := make([dynamic]Class, context.temp_allocator)
			for name in strings.fields_iterator(&names) {
				append(&classes, classNamed(t, name))
			}
			set, isNumber := strconv.parse_uint(strings.trim_space(bases), 16)
			testing.expect(t, isNumber, line)
			for base, bit in ([?]int{-1, 0, 1}) {
				if set & (1 << uint(bit)) == 0 {
					continue
				}
				text := Text {
					classes = classes[:],
				}
				resolveLevels(&text, base)
				count += 1
				if !lineIsAs(&text, levels, order) {
					wrong += 1
					if wrong <= 5 {
						hint := versionHint(version)
						log.errorf("%s, base %d: %v%s", line, base, text.levels, hint)
					}
				}
			}
		}
		free_all(context.temp_allocator)
	}
	hint := versionHint(version)
	testing.expectf(t, count > 700_000 && wrong == 0, "%d of %d are wrong%s", wrong, count, hint)
}

// Unicode's cases in characters, 91,707 of them: brackets, and what classOf says. Those that a
// paragraph of a message can have go through paragraphRuns too.
@(test)
testUnicodeCasesByCharacter :: proc(t: ^testing.T) {
	file, version, found := unicodeFile(t, "BidiCharacterTest.txt")
	if !found {
		return
	}
	defer delete(file)
	count, wrong, paragraphs := 0, 0, 0
	rest := file
	for line in strings.split_lines_iterator(&rest) {
		if line == "" || line[0] == '#' {
			continue
		}
		fields := strings.split(line, ";", context.temp_allocator)
		str := strings.builder_make(context.temp_allocator)
		chars := make([dynamic]rune, context.temp_allocator)
		classes := make([dynamic]Class, context.temp_allocator)
		for code in strings.fields_iterator(&fields[0]) {
			char, _ := strconv.parse_int(code, 16)
			append(&chars, rune(char))
			append(&classes, classOf(rune(char)))
			strings.write_rune(&str, rune(char))
		}
		base, _ := strconv.parse_int(fields[1])
		wantBase, _ := strconv.parse_int(fields[2])
		text := Text {
			chars   = chars[:],
			classes = classes[:],
		}
		resolveLevels(&text, base == 2 ? -1 : base)
		count += 1
		isRight := int(text.base) == wantBase && lineIsAs(&text, fields[3], fields[4])
		if isRight && isPlainParagraph(strings.to_string(str)) {
			// The paragraph's level is not to choose there.
			runs, ownBase := paragraphRuns(strings.to_string(str), context.temp_allocator)
			if int(ownBase) == wantBase {
				paragraphs += 1
				isRight = runsAreAs(runs, strings.to_string(str), fields[3])
			}
		}
		if !isRight {
			wrong += 1
			if wrong <= 5 {
				log.errorf("%s: base %d, %v%s", line, text.base, text.levels, versionHint(version))
			}
		}
		free_all(context.temp_allocator)
	}
	hint := versionHint(version)
	testing.expectf(t, count > 90_000 && wrong == 0, "%d of %d are wrong%s", wrong, count, hint)
	testing.expectf(t, paragraphs > 1000, "only %d went through paragraphRuns", paragraphs)
}

// tables.odin says what the package's files say. With files of another version it only warns: they
// have more characters, and that is no mistake.
@(test)
testTablesAreUnicodes :: proc(t: ^testing.T) {
	file, version, found := unicodeFile(t, "extracted/DerivedBidiClass.txt")
	if !found {
		return
	}
	defer delete(file)
	characters, _, hasCharacters := unicodeFile(t, "UnicodeData.txt")
	defer delete(characters)
	brackets, _, hasBrackets := unicodeFile(t, "BidiBrackets.txt")
	defer delete(brackets)

	want := make([]Class, utf8.MAX_RUNE + 1)
	defer delete(want)
	// First the lines for characters that have no other one. Of these, later ones are for a part
	// of what earlier ones are for.
	for prefix in ([?]string{"# @missing: ", ""}) {
		rest := file
		for line in strings.split_lines_iterator(&rest) {
			if !strings.has_prefix(line, prefix) || prefix == "" && (line == "" || line[0] == '#') {
				continue
			}
			codes, _, name := strings.partition(line[len(prefix):], ";")
			name, _, _ = strings.partition(name, "#")
			first, _, last := strings.partition(strings.trim_space(codes), "..")
			from, isCode := strconv.parse_int(first, 16)
			testing.expect(t, isCode, line)
			to := strconv.parse_int(last, 16) or_else from
			class := classNamed(t, strings.trim_space(name))
			for &entry in want[from:to + 1] {
				entry = class
			}
		}
	}
	others, example := 0, 0
	for class, char in want {
		if classOf(rune(char)) != class {
			others += 1
			example = char
		}
	}

	// Which of them a reader can see. Of a range there are two lines, for its first and its last
	// character.
	shown := make([]bool, len(want))
	defer delete(shown)
	first := 0
	rest := characters
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.split_n(line, ";", 4, context.temp_allocator)
		char, _ := strconv.parse_int(fields[0], 16)
		if !strings.has_suffix(fields[1], ", Last>") {
			first = char
		}
		for &entry, offset in shown[first:char + 1] {
			entry = fields[2] != "Cf" && want[first + offset] in RIGHT_TO_LEFT
		}
	}
	for isShown, char in shown {
		if hasCharacters && isShownRightToLeft(rune(char)) != isShown {
			others += 1
			example = char
		}
	}

	bracketCount := 0
	rest = brackets
	for line in strings.split_lines_iterator(&rest) {
		if line == "" || line[0] == '#' {
			continue
		}
		fields := strings.split(line, ";", context.temp_allocator)
		char, _ := strconv.parse_int(fields[0], 16)
		other, _ := strconv.parse_int(strings.trim_space(fields[1]), 16)
		opens := strings.has_prefix(fields[2], " o")
		want := Bracket{rune(char), rune(opens ? other : char), opens}
		if want.closing == 0x232a {
			want.closing = 0x3009
		}
		bracketCount += 1
		if bracket, ok := bracketOf(rune(char)); !ok || bracket != want {
			others += 1
			example = char
		}
	}
	if !hasBrackets { // unicodeFile has said so.
		bracketCount = len(BRACKETS)
	}
	if others == 0 && bracketCount == len(BRACKETS) {
		return
	}
	message := fmt.tprintf(
		"tables.odin has another entry for %d characters, such as U+%04X, and %d of %d brackets",
		others,
		example,
		len(BRACKETS),
		bracketCount,
	)
	if version == UNICODE_VERSION {
		log.error(message)
	} else {
		log.warnf("%s%s", message, versionHint(version))
	}
}

// What a failure says when the files are of another version than the table.
@(test)
testAnotherVersionIsNamed :: proc(t: ^testing.T) {
	testing.expect_value(t, versionHint(UNICODE_VERSION), "")
	hint := versionHint("99.1.0")
	for part in ([?]string{"99.1.0", UNICODE_VERSION, "bidi-tables.py"}) {
		testing.expect(t, strings.contains(hint, part), hint)
	}
}

RunCase :: struct {
	text: string,
	runs: string, // Each run's text and its level
	base: u8,
}

@(test)
testParagraphRuns :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, time.Minute)
	cases := [?]RunCase {
		{"", "", 0},
		{"hello, world 12", "", 0},
		{"שלום", "[שלום]1", 1},
		{"abc אבג", "[abc ]0[אבג]1", 0},
		{"אבג abc", "[אבג ]1[abc]2", 1},
		// Digits stand in the text from right to left, but are read from left to right.
		{"אבג 123 דה", "[אבג ]1[123]2[ דה]1", 1},
		{"abc אבג 12 def", "[abc ]0[אבג ]1[12]2[ def]0", 0},
		{"١-٢", "[١]2[-]1[٢]2", 0},
		// Brackets and signs between and beside them
		{"אב (cd) גד", "[אב (]1[cd]2[) גד]1", 1},
		{"ab (אב) cd!", "[ab (]0[אב]1[) cd!]0", 0},
		{"אבג!", "[אבג!]1", 1},
		// Spaces at the end and before a tab are the paragraph's.
		{"abc אבג  ", "[abc ]0[אבג]1[  ]0", 0},
		{"abc אב \tגד", "[abc ]0[אב]1[ \t]0[גד]1", 0},
		// A name in an isolate leaves the text around it as it is.
		{"\u2068אבג\u2069: 12", "[\u2068]0[אבג]1[\u2069: 12]0", 0},
		{"אבג: 12", "[אבג: ]1[12]2", 1},
		// The mark counts beside letters.
		{"\u200fabc אבג", "[\u200f]1[abc]2[ אבג]1", 1},
		// U+2029 ends an isolate and an embedding, but neither the paragraph nor its level.
		{"א\u2067ב\u2029\u2069a", "[א\u2067]1[ב]3[\u2029\u2069]1[a]2", 1},
		{"א\u202bב\u2029גa", "[א\u202b]1[ב]3[\u2029ג]1[a]2", 1},
		// Bytes that are no text
		{"a\xff אב\xd7", "[a\xff ]0[אב]1[\xd7]0", 0},
	}
	for entry in cases {
		runs, base := paragraphRuns(entry.text)
		defer delete(runs)
		str := strings.builder_make(context.temp_allocator)
		for run in runs {
			fmt.sbprintf(&str, "[%s]%d", entry.text[run.start:run.end], run.level)
		}
		testing.expectf(
			t,
			strings.to_string(str) == entry.runs && base == entry.base,
			"%q: %q in a paragraph of level %d",
			entry.text,
			strings.to_string(str),
			base,
		)
	}
}

// The departures from the standard that the package's comment names.
@(test)
testDeparturesFromTheStandard :: proc(t: ^testing.T) {
	// 1. Without a letter from right to left there is one order, whatever steers. U+05FF and
	// U+1EEFF are not assigned; U+0600, U+070F and U+08E2 are format characters.
	unseen := [?]rune {
		0x5ff, 0x600, 0x61c, 0x70f, 0x8e2, 0x200e, 0x200f, 0x202a, 0x202b, 0x202d, 0x202e, 0x2067,
		0x2068, 0x1eeff,
	}
	for char in unseen {
		text := fmt.tprintf("1 %v2 - exe.png", char)
		runs, base := paragraphRuns(text)
		testing.expectf(t, runs == nil && base == 0, "U+%04X: %v", char, runs)
	}
	// 2. An override is an embedding: the letters keep their own direction.
	overrides := [?][2]rune{{0x202d, 0x202a}, {0x202e, 0x202b}}
	for pair in overrides {
		for format in ([?]string{"א %vgnp.exe\u202c b", "a %vאבג 12\u202c", "%v%[0]va א"}) {
			runs, base := paragraphRuns(fmt.tprintf(format, pair[0]))
			defer delete(runs)
			wantRuns, wantBase := paragraphRuns(fmt.tprintf(format, pair[1]))
			defer delete(wantRuns)
			testing.expectf(t, base == wantBase && len(runs) == len(wantRuns), "%v", runs)
			for run, index in runs {
				testing.expect_value(t, run, wantRuns[index])
			}
		}
	}
	text := "א \u202egnp.exe"
	runs, _ := paragraphRuns(text)
	defer delete(runs)
	last := runs[len(runs) - 1]
	testing.expect_value(t, text[last.start:last.end], "gnp.exe")
	testing.expect(t, last.level & 1 == 0, "an override turned letters around")
	// 3. The direction of the first letter is for all of the text.
	for char in ([?]rune{0x1c, 0x1e, 0x85, 0x2029}) {
		ended := fmt.tprintf("א%vb 12!", char)
		endedRuns, base := paragraphRuns(ended)
		defer delete(endedRuns)
		end := endedRuns[len(endedRuns) - 1]
		testing.expectf(t, base == 1, "U+%04X: base %d", char, base)
		testing.expect_value(t, ended[end.start:end.end], "!")
		testing.expect_value(t, end.level, 1)
	}
}

// Texts of what other people could make up: the runs hold the whole text in its order, neighbours
// have other levels, and no grapheme is in two of them.
@(test)
testRunsHoldTheWholeText :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 2 * time.Minute)
	parts := [?]string {
		"a", "z", " ", "  ", "\t", "1", "23", "٣", "א", "ב", "ش", "%", "-", ",", "!", "(", ")", "[",
		"]", "e\u0301", "\u0301", "\u0bbe", "\u200d", "\u200c", "\ufe0f", "👩", "👩\u200d⚕\ufe0f",
		"🏻", "🇩", "🇪", "1\ufe0f\u20e3", "\u0600", "\u061c", "\u200e", "\u200f", "\u202a", "\u202b",
		"\u202c", "\u202d", "\u202e", "\u2066", "\u2067", "\u2068", "\u2069", "\u2029", "한", "ᄒ",
		"ᅡ", "\xff", "\xd7", "\u2329", "\u3009",
	}
	for _ in 0 ..< 20_000 {
		str := strings.builder_make(context.temp_allocator)
		count := rand.int_max(24) // Odin asks for the end of a loop again each time.
		for _ in 0 ..< count {
			strings.write_string(&str, rand.choice(parts[:]))
		}
		text := strings.to_string(str)
		runs, base := paragraphRuns(text, context.temp_allocator)
		if runs == nil {
			testing.expectf(t, !hasRightToLeft(text) && base == 0, "%q", text)
			free_all(context.temp_allocator)
			continue
		}
		at, grapheme := 0, 0
		for run, index in runs {
			for grapheme < run.start {
				grapheme = graphemeEnd(text, grapheme)
			}
			isRight := run.start == at && run.end > at && grapheme == at
			isRight &&= index == 0 || runs[index - 1].level != run.level
			isRight &&= run.level >= base && run.level <= DEPTH_MAX + 1
			testing.expectf(t, isRight, "%q: %v", text, runs)
			at = run.end
		}
		testing.expectf(t, at == len(text) && base <= 1, "%q: %v", text, runs)
		free_all(context.temp_allocator)
	}
}

// Any order of classes gives every character a level, in a time that ends.
@(test)
testAnyClassesHaveLevels :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 2 * time.Minute)
	for _ in 0 ..< 50_000 {
		text := Text {
			classes = make([]Class, 1 + rand.int_max(20), context.temp_allocator),
		}
		for &class in text.classes {
			// Mostly what steers: with every class alike, few isolates have an end.
			class = rand.choice_enum(Class)
			if rand.int_max(2) == 0 {
				class = rand.choice([]Class{.LRI, .RLI, .FSI, .PDI, .RLE, .PDF, .B, .R})
			}
		}
		resolveLevels(&text)
		for level, index in text.levels {
			isRight := level >= text.base && level <= DEPTH_MAX + 1
			testing.expectf(t, isRight, "%v: %v at %d", text.classes, text.levels, index)
		}
		free_all(context.temp_allocator)
	}
}

// All of these take two seconds together. If a rule looked at the whole text again for each of its
// characters, each would take minutes.
@(test)
testHostileTextsTakeTimeByTheirLength :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 5 * time.Minute)
	SIZE :: 400_000
	brackets := strings.repeat("(", BRACKETS_MAX, context.temp_allocator)
	closing := strings.repeat(")", BRACKETS_MAX, context.temp_allocator)
	parts := [?]string {
		"aא",
		"א1 (abc) ",
		"\u202bא",
		"\u202a\u202b\u202cא",
		"\u2068",
		"\u2068א\u2069",
		"\u2067א\u2066a",
		"(א)a",
		"[(])א",
		"(\u0301",
		"%",
		" ",
		"1,",
		fmt.tprintf("%s1%sא", brackets, closing),
	}
	for part in parts {
		repeated := strings.repeat(part, SIZE / len(part))
		defer delete(repeated)
		text := strings.concatenate({"א", repeated, "1"})
		defer delete(text)
		runs, base := paragraphRuns(text)
		defer delete(runs)
		testing.expect_value(t, base, 1)
		testing.expect_value(t, runs[len(runs) - 1].end, len(text))
	}
}

@(test)
testVisualOrder :: proc(t: ^testing.T) {
	cases := [?]struct {
		levels: []u8,
		order:  []int,
	} {
		{{}, {}},
		{{0, 0}, {0, 1}},
		{{0, 1, 0}, {0, 1, 2}},
		{{1, 1, 1}, {2, 1, 0}},
		{{1, 2, 1}, {2, 1, 0}},
		{{1, 2, 2, 1}, {3, 1, 2, 0}},
		{{0, 1, 2, 1, 0}, {0, 3, 2, 1, 4}},
		{{2, 3, 4, 3, 2, 1}, {5, 0, 3, 2, 1, 4}},
		{{126, 125}, {1, 0}},
	}
	for entry in cases {
		order := make([]int, len(entry.levels), context.temp_allocator)
		visualOrder(entry.levels, order)
		for place, index in order {
			testing.expectf(t, place == entry.order[index], "%v: %v", entry.levels, order)
		}
	}
}

// A file of the package and the version of Unicode that it names, a part of its text.
@(private = "file")
unicodeFile :: proc(t: ^testing.T, name: string) -> (text, version: string, found: bool) {
	path := strings.concatenate({UNICODE_FOLDER, name}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		if os.get_env(BIDI_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
			testing.fail_now(t, fmt.tprintf("%s is required (%s=1)", path, BIDI_TEST_REQUIRE_ENV))
		}
		log.warnf("skipped: %s: %v (set %s=1 to require it)", path, err, BIDI_TEST_REQUIRE_ENV)
		return
	}
	text = string(data)
	// "# BidiTest-18.0.0.txt"
	_, _, version = strings.partition(text[:strings.index_byte(text, '\n')], "-")
	return text, strings.trim_suffix(version, ".txt"), true
}

// What a failure adds if the file is of another version than the table.
@(private = "file")
versionHint :: proc(version: string) -> string {
	if version == UNICODE_VERSION {
		return ""
	}
	return fmt.tprintf(
		"; the file is of Unicode %s and client/bidi/tables.odin of %s: run " +
		"dev/tools/bidi-tables.py before you look for a mistake in the algorithm",
		version,
		UNICODE_VERSION,
	)
}

@(private = "file")
classNamed :: proc(t: ^testing.T, name: string) -> Class {
	switch name {
	case "Left_To_Right":
		return .L
	case "Right_To_Left":
		return .R
	case "Arabic_Letter":
		return .AL
	case "European_Terminator":
		return .ET
	case "Boundary_Neutral":
		return .BN
	}
	class, ok := reflect.enum_from_name(Class, name)
	testing.expectf(t, ok, "no class %q", name)
	return class
}

// Whether a line of the whole text has these levels and this order, as Unicode writes them: "x" for
// a character that has no level, and those left out of the order.
@(private = "file")
lineIsAs :: proc(text: ^Text, wantLevels, wantOrder: string) -> bool {
	resetLevels(text.levels, text.classes, text.base)
	kept := make([dynamic]u8, context.temp_allocator)
	places := make([dynamic]int, context.temp_allocator)
	want := strings.fields(wantLevels, context.temp_allocator)
	if len(want) != len(text.levels) {
		return false
	}
	for level, index in text.levels {
		if want[index] == "x" {
			continue
		}
		if number, _ := strconv.parse_int(want[index]); number != int(level) {
			return false
		}
		append(&kept, level)
		append(&places, index)
	}
	order := make([]int, len(kept), context.temp_allocator)
	visualOrder(kept[:], order)
	want = strings.fields(wantOrder, context.temp_allocator)
	if len(want) != len(order) {
		return false
	}
	for place, index in order {
		if number, _ := strconv.parse_int(want[index]); number != places[place] {
			return false
		}
	}
	return true
}

// Whether neither departure from the standard is for this text.
@(private = "file")
isPlainParagraph :: proc(text: string) -> bool {
	return hasRightToLeft(text) && !strings.contains_any(text, "\u202d\u202e")
}

@(private = "file")
runsAreAs :: proc(runs: []Run, text, wantLevels: string) -> bool {
	want := strings.fields(wantLevels, context.temp_allocator)
	at, char := 0, 0
	for _, offset in text {
		if runs[at].end == offset {
			at += 1
		}
		level, isLevel := strconv.parse_int(want[char])
		if isLevel && level != int(runs[at].level) {
			return false
		}
		char += 1
	}
	return true
}
