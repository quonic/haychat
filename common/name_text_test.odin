package common

import "core:fmt"
import "core:testing"

@(test)
testNameHasHiddenCharacters :: proc(t: ^testing.T) {
	plain := []string{"", "Home", "Zoë", "हिन्दी", "עברית", "日本語", "e\u0301", "\u2764\ufe0f", "a b"}
	for name in plain {
		testing.expectf(t, !nameHasHiddenCharacters(name), "expected %s taken", name)
	}
	ranges := [][2]rune {
		{0, 0x1f},
		{0x7f, 0x9f},
		{0x061c, 0x061c},
		{0x200b, 0x200f},
		{0x2028, 0x202e},
		{0x2060, 0x2069},
		{0xfeff, 0xfeff},
	}
	for range in ranges {
		for character in range[0] ..= range[1] {
			name := fmt.tprintf("a%rb", character)
			testing.expectf(t, nameHasHiddenCharacters(name), "expected U+%04X found", character)
		}
	}
	// The characters around the ranges.
	for character in ([]rune{0x20, 0x7e, 0xa0, 0x200a, 0x2010, 0x2027, 0x202f, 0x205f, 0x206a}) {
		testing.expectf(t, !nameCharacterIsHidden(character), "U+%04X", character)
	}
}

@(test)
testQuoteName :: proc(t: ^testing.T) {
	testing.expect_value(t, quoteName(""), `""`)
	testing.expect_value(t, quoteName("Zoë हिन्दी"), `"Zoë हिन्दी"`)
	testing.expect_value(t, quoteName(`Home", key AAAA`), `"Home\", key AAAA"`)
	testing.expect_value(t, quoteName(`Home\`), `"Home\\"`)
	testing.expect_value(t, quoteName("a\u202eb\nc\ufeff"), `"a\u202eb\u000ac\ufeff"`)
}
