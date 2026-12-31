package client

import "core:strings"
import "core:testing"

// The words that HayChat suggests as a passphrase (passphrase_words.odin).

// The list is whole: as many words as the odds are calculated with, all different, and none that
// somebody could write down in two ways.
@(test)
testPassphraseWordList :: proc(t: ^testing.T) {
	seen := make(map[string]bool, context.temp_allocator)
	for index in 0 ..< PASSPHRASE_WORD_COUNT {
		word := passphraseWord(index)
		testing.expectf(t, len(word) >= 3 && len(word) <= 9, "%d: %q", index, word)
		testing.expectf(t, !seen[word], "expected %q once", word)
		for character in word {
			isPlain := character == '-' || (character >= 'a' && character <= 'z')
			testing.expectf(t, isPlain, "expected no %v in %q", character, word)
		}
		seen[word] = true
	}
	testing.expect_value(t, passphraseWord(0), "abacus")
	testing.expect_value(t, passphraseWord(PASSPHRASE_WORD_COUNT - 1), "zoom")
	testing.expect_value(t, passphraseWord(PASSPHRASE_WORD_COUNT), "")
}

// A suggestion is five of them, long enough to be taken, and another one each time.
@(test)
testPassphraseSuggestion :: proc(t: ^testing.T) {
	words := make(map[string]bool, context.temp_allocator)
	for index in 0 ..< PASSPHRASE_WORD_COUNT {
		words[passphraseWord(index)] = true
	}
	passphrase: [dynamic]u8
	defer delete(passphrase)
	last := ""
	for _ in 0 ..< 200 {
		suggestPassphrase(&passphrase)
		text := string(passphrase[:])
		parts := strings.split(text, " ", context.temp_allocator)
		testing.expect_value(t, len(parts), PASSPHRASE_WORDS)
		for part in parts {
			testing.expectf(t, words[part], "expected %q in the list", part)
		}
		testing.expect_value(t, keyBackupCheckPassphrase(text), KeyBackupError.None)
		testing.expectf(t, text != last, "expected other words than %q", text)
		last = strings.clone(text, context.temp_allocator)
		testing.expect_value(t, cap(passphrase), KEY_BACKUP_PASSPHRASE_MAX_BYTES)
	}
}
