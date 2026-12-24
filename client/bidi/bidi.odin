// The Unicode Bidirectional Algorithm (UAX #9): which parts of a paragraph read from right to left,
// and in which order the parts of a line stand from left to right (#333). It knows nothing of fonts
// or pixels. The names of the standard's rules (P2, X1, W1 and so on) are beside the code that
// follows them, and bidi_test.odin runs Unicode's own two test files against it.
//
// The levels it works with: 0 is text from left to right, 1 text from right to left, and every part
// that lies in another one and reads the other way has a level more. Even levels read from left to
// right, odd ones from right to left.
//
// paragraphRuns, which the client's texts go through, departs from the standard twice. Both keep
// other people's messages readable, and docs/user-guide.md tells users of them:
//
//   1. A paragraph without a right-to-left letter reads in the order of its bytes. Otherwise the
//      characters that only steer the direction could put its words and numbers into another order,
//      and no text without such letters needs them.
//   2. The two characters that turn letters around (U+202D and U+202E, the overrides) only put
//      their text into the other direction, as U+202A and U+202B do. Nobody writes with them; they
//      are used to show a word that is not there, as "exe.png" for a file named "gnp.exe".
//
// Other people write these texts, so the time and the memory grow with the length of a text and
// with nothing else in it.
package bidi

import "base:runtime"
import "core:slice"
import "core:unicode/utf8"

// The Bidi_Class of a character, by its short names.
Class :: enum u8 {
	L, // Letters from left to right
	R, // From right to left
	AL, // Of Arabic
	EN, // Digits
	ES,
	ET,
	AN, // Arabic digits
	CS,
	NSM, // Marks
	BN, // Shows nothing
	B, // Ends a paragraph
	S, // Tab
	WS,
	ON,
	LRE,
	LRO,
	RLE,
	RLO,
	PDF,
	LRI,
	RLI,
	FSI,
	PDI,
}
Classes :: bit_set[Class;u32]

// The characters from first to last have this class.
ClassRange :: struct {
	first, last: rune,
	class:       Class,
}

// The two characters of a pair have the same closing one. Two pairs that Unicode counts as the same
// (U+2329 and U+3008) have the same one too.
Bracket :: struct {
	char, closing: rune,
	opens:         bool,
}

// The deepest level that an embedding or isolate gets (BD2), and the most brackets that are open at
// once (BD16).
DEPTH_MAX :: 125
BRACKETS_MAX :: 63

@(private)
RIGHT_TO_LEFT :: Classes{.R, .AL, .AN}
@(private)
ISOLATES :: Classes{.LRI, .RLI, .FSI}
// What X9 takes out: it has no place in the order and goes with what is before it.
@(private)
REMOVED :: Classes{.LRE, .RLE, .LRO, .RLO, .PDF, .BN}
@(private)
NEUTRALS :: Classes{.B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI}

// A part of a paragraph that reads in one direction, in bytes.
Run :: struct {
	start, end: int,
	level:      u8,
}

// The runs of a paragraph in the order of its bytes, and the paragraph's own level: 1 if its first
// letter reads from right to left. nil, as for most texts, if it has no letter from right to left:
// all of it reads from left to right then. A run ends only between graphemes. The spaces at the
// paragraph's end have the paragraph's level (L1); those at the end of a line that ends earlier are
// not looked at here. paragraph has no line breaks. The caller owns the runs.
paragraphRuns :: proc(
	paragraph: string,
	allocator := context.allocator,
) -> (
	runs: []Run,
	base: u8,
) {
	if !hasRightToLeft(paragraph) {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	count := utf8.rune_count_in_string(paragraph)
	text := Text {
		chars   = make([]rune, count, context.temp_allocator),
		classes = make([]Class, count, context.temp_allocator),
	}
	at := 0
	for char in paragraph {
		class := classOf(char)
		#partial switch class {
		case .LRO:
			class = .LRE
		case .RLO:
			class = .RLE
		}
		text.chars[at], text.classes[at] = char, class
		at += 1
	}
	resolveLevels(&text)
	resetLevels(text.levels, text.classes, text.base)

	found := make([dynamic]Run, allocator)
	at = 0
	for start := 0; start < len(paragraph); {
		end := graphemeEnd(paragraph, start)
		if last := len(found) - 1; last >= 0 && found[last].level == text.levels[at] {
			found[last].end = end
		} else {
			append(&found, Run{start, end, text.levels[at]})
		}
		at += utf8.rune_count_in_string(paragraph[start:end])
		start = end
	}
	shrink(&found)
	return found[:], text.base
}

// Whether a text has a letter from right to left or an Arabic digit. The two marks that only steer
// the direction (U+200F, U+061C) are none.
hasRightToLeft :: proc(text: string) -> bool {
	for char in text {
		// The first of them is U+0590.
		if char >= 0x590 && char != 0x200f && char != 0x61c && classOf(char) in RIGHT_TO_LEFT {
			return true
		}
	}
	return false
}

// L2: order says for each place of a line, from left to right, which of its parts stands there.
// levels are those of the line's parts (characters or runs) in the order of the text.
visualOrder :: proc(levels: []u8, order: []int) {
	highest, lowestOdd := u8(0), max(u8)
	for level, index in levels {
		order[index] = index
		highest = max(highest, level)
		if level & 1 != 0 {
			lowestOdd = min(lowestOdd, level)
		}
	}
	for level := highest; level >= lowestOdd; level -= 1 {
		for start := 0; start < len(levels); {
			end := start
			for end < len(levels) && levels[end] >= level {
				end += 1
			}
			// The parts from start to end are still in the places from start to end.
			slice.reverse(order[start:end])
			start = end + 1
		}
	}
}

classOf :: proc(char: rune) -> Class {
	low, high := 0, len(CLASS_RANGES)
	for low < high {
		middle := (low + high) / 2
		range := CLASS_RANGES[middle]
		switch {
		case char < range.first:
			high = middle
		case char > range.last:
			low = middle + 1
		case:
			return range.class
		}
	}
	return .L
}

@(private)
bracketOf :: proc(char: rune) -> (bracket: Bracket, ok: bool) {
	compare :: proc(bracket: Bracket, char: rune) -> slice.Ordering {
		return slice.cmp(bracket.char, char)
	}
	index := slice.binary_search_by(BRACKETS[:], char, compare) or_return
	return BRACKETS[index], true
}

// Odin's iterator begins anew for each grapheme, as in client/ui/text_edit.odin.
@(private)
graphemeEnd :: proc(str: string, start: int) -> int {
	it := utf8.decode_grapheme_iterator_make(str[start:])
	grapheme, _, _ := utf8.decode_grapheme_iterate(&it)
	return start + len(grapheme)
}
