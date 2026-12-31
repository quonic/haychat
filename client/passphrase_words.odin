package client

import "core:crypto"
import "core:strings"
import "ui"

// The passphrase that HayChat suggests for a key backup that carries the account to another
// computer (#86, docs/plan/2026-12-24-multi-device.md 4.2 and 11.1): random words from the EFF's
// long list (assets/words). The file has the account key in the clear inside, and five words out of
// 7776 keep it from whoever finds the file.

@(private = "file")
PASSPHRASE_WORD_LIST :: #load("assets/words/eff-long-wordlist.txt", string)

PASSPHRASE_WORDS :: 5
PASSPHRASE_WORD_COUNT :: 7776

// Fills passphrase, a buffer of ui.passwordInput, with new words between single spaces. Nothing of
// them is anywhere else. Whoever shows them does it as a ui.TextKind.Secret, so that the UI keeps
// them only for as long as they are on screen.
suggestPassphrase :: proc(passphrase: ^[dynamic]u8) {
	ui.wipePassword(passphrase)
	// Its full size at once: growing it later would leave a copy.
	reserve(passphrase, KEY_BACKUP_PASSPHRASE_MAX_BYTES)
	for index in 0 ..< PASSPHRASE_WORDS {
		if index > 0 {
			append(passphrase, ' ')
		}
		append(passphrase, passphraseWord(randomWordIndex()))
	}
}

// Every word is as likely as any other: numbers beyond the last whole multiple are drawn again.
@(private = "file")
randomWordIndex :: proc() -> int {
	LIMIT :: (1 << 16) / PASSPHRASE_WORD_COUNT * PASSPHRASE_WORD_COUNT
	for {
		bytes: [2]u8
		crypto.rand_bytes(bytes[:])
		if number := int(bytes[0]) << 8 | int(bytes[1]); number < LIMIT {
			return number % PASSPHRASE_WORD_COUNT
		}
	}
}

// The word on line index of the list, from 0.
@(private)
passphraseWord :: proc(index: int) -> string {
	rest := PASSPHRASE_WORD_LIST
	for _ in 0 ..< index {
		_, _ = strings.split_lines_iterator(&rest)
	}
	word, _ := strings.split_lines_iterator(&rest)
	return word
}
