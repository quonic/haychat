package systemfont

import "core:strings"

// Whether a font is worth looking for to show char. Control characters and those that only steer
// others (joiners, variation selectors, direction marks) draw nothing, private use characters mean
// something only in the font they were made for, and U+FFFD stands for bytes that are no text.
characterIsWanted :: proc(char: rune) -> bool {
	switch char {
	case 0 ..= 0x1f, 0x7f ..= 0x9f, 0xad, 0x34f, 0x61c, 0x115f ..= 0x1160, 0x17b4 ..= 0x17b5:
		return false
	case 0x180b ..= 0x180f, 0x200b ..= 0x200f, 0x2028 ..= 0x202e, 0x2060 ..= 0x206f, 0x3164:
		return false
	case 0xd800 ..= 0xf8ff, 0xfdd0 ..= 0xfdef, 0xfe00 ..= 0xfe0f, 0xfeff, 0xffa0:
		return false
	case 0xfff0 ..= 0xfffb, 0xfffd, 0x1bca0 ..= 0x1bca3, 0x1d173 ..= 0x1d17a:
		return false
	case 0xe0000 ..= max(rune):
		return false
	}
	return char & 0xfffe != 0xfffe // The last two of every plane are no characters.
}

// Whether char belongs to a script that is written from left to right with signs around its letters
// that are characters of their own: those of India and Southeast Asia, Thai, Tibetan and so on.
scriptHasMarks :: proc(char: rune) -> bool {
	switch char {
	case 0x900 ..= 0x109f, 0x1700 ..= 0x17ff, 0x1900 ..= 0x1c7f:
		return true
	case 0xa800 ..= 0xa82f, 0xa880 ..= 0xa95f, 0xa980 ..= 0xaaff, 0xabc0 ..= 0xabff:
		return true
	case 0x11000 ..= 0x11fff:
		return true
	}
	return false
}

// The language whose fonts to prefer for char: its own, han for the Chinese characters that
// several languages share, and Any for every other script, which has one way to be written.
languageOf :: proc(char: rune, han: Language) -> Language {
	switch char {
	case 0x3040 ..= 0x30ff, 0x31f0 ..= 0x31ff, 0xff66 ..= 0xff9f, 0x1aff0 ..= 0x1b16f:
		return .Japanese
	case 0x1100 ..= 0x11ff, 0x3130 ..= 0x318f, 0xa960 ..= 0xa97f, 0xac00 ..= 0xd7ff:
		return .Korean
	case 0x3100 ..= 0x312f, 0x31a0 ..= 0x31bf:
		return .ChineseTraditional // Bopomofo
	case 0x2e80 ..= 0x303f, 0x31c0 ..= 0x31ef, 0x3200 ..= 0x9fff, 0xf900 ..= 0xfaff:
		return han
	case 0xfe30 ..= 0xfe4f, 0xff00 ..= 0xffef, 0x20000 ..= 0x3ffff:
		return han
	}
	return .Any
}

// The language of the user's that writes Chinese characters, by the first of their locales
// ("ja_JP", "zh-Hant-TW") that names one; else simplified Chinese, which most of them are.
languageOfLocales :: proc(locales: []string) -> Language {
	for locale in locales {
		lower := strings.to_lower(locale, context.temp_allocator)
		switch {
		case strings.has_prefix(lower, "ja"):
			return .Japanese
		case strings.has_prefix(lower, "ko"):
			return .Korean
		case strings.has_prefix(lower, "zh"):
			for part in ([]string{"hant", "tw", "hk", "mo"}) {
				if strings.contains(lower, part) {
					return .ChineseTraditional
				}
			}
			return .ChineseSimplified
		}
	}
	return .ChineseSimplified
}
