package client

import "core:strings"
import "core:testing"

// #380: which names Windows gets in its long form. On a real share: testSavedFileKeepsItsMark.
@(test)
testWindowsShareName :: proc(t: ^testing.T) {
	// Makes every name below that has it at least 260 characters long.
	filler := strings.repeat("n", 250, context.temp_allocator)
	Case :: struct {
		given, expected: string,
	}
	cases := [?]Case {
		{`\\host\share\%s`, `\\?\UNC\host\share\%s`},
		{`//host/share/%s`, `\\?\UNC\host\share\%s`},
		{`\/host\share/a/%s`, `\\?\UNC\host\share\a\%s`},
		{`\\host\share\%s:Zone.Identifier`, `\\?\UNC\host\share\%s:Zone.Identifier`},
		// What Windows would take out of the name.
		{`\\host\\share\%s`, `\\?\UNC\host\share\%s`},
		{`\\host\share\\a\.\/%s`, `\\?\UNC\host\share\a\%s`},
		{`\\host\share\.hidden\a..b\%s.part`, `\\?\UNC\host\share\.hidden\a..b\%s.part`},
		// Left to Windows, which then refuses them.
		{`\\host\share\a\..\%s`, `\\host\share\a\..\%s`},
		{`//host/share/a/../%s`, `\\host/share/a/../%s`},
		{`\\host\share\a.\%s`, `\\host\share\a.\%s`},
		{`\\host\share\a \%s`, `\\host\share\a \%s`},
		{`\\host\share\%s.`, `\\host\share\%s.`},
		{`\\host\share\%s.:Zone.Identifier`, `\\host\share\%s.:Zone.Identifier`},
		{`\\host\share\%s :Zone.Identifier`, `\\host\share\%s :Zone.Identifier`},
		{`\\host\.\share\%s`, `\\host\.\share\%s`},
		// Not on a share, or in the long form already.
		{`\\?\UNC\host\share\%s`, `\\?\UNC\host\share\%s`},
		{`\\?\C:\folder\%s`, `\\?\C:\folder\%s`},
		{`\\.\pipe\folder\%s`, `\\.\pipe\folder\%s`},
		{`//./pipe/folder/%s`, `//./pipe/folder/%s`},
		{`C:\folder\file\%s`, `C:\folder\file\%s`},
		{`\folder\folder\%s`, `\folder\folder\%s`},
		{`\\\host\share\%s`, `\\\host\share\%s`},
		{`folder\\folder\%s`, `folder\\folder\%s`},
		// Short ones: core:os takes // for a disk from 248 bytes on.
		{`\\host\share\a\..\b/c`, `\\host\share\a\..\b/c`},
		{`//host/share/a`, `\\host/share/a`},
		{`\\`, `\\`},
		{`\\?`, `\\?`},
		{``, ``},
	}
	for entry in cases {
		given, _ := strings.replace(entry.given, "%s", filler, 1, context.temp_allocator)
		expected, _ := strings.replace(entry.expected, "%s", filler, 1, context.temp_allocator)
		testExpectString(t, windowsShareName(given), expected, entry.given)
	}

	// 260 UTF-16 units are the first that Windows refuses, however many bytes they have.
	SHARE :: `\\host\share\`
	for character in ([]string{"n", "é", "語", "😀"}) {
		units := 2 if character == "😀" else 1
		count := (259 - len(SHARE)) / units
		padding := strings.repeat("n", 259 - len(SHARE) - count * units, context.temp_allocator)
		name := strings.repeat(character, count, context.temp_allocator)
		fits := strings.concatenate({SHARE, padding, name}, context.temp_allocator)
		testExpectString(t, windowsShareName(fits), fits, "259 units")
		given := strings.concatenate({SHARE, "n", padding, name}, context.temp_allocator)
		expected := strings.concatenate(
			{`\\?\UNC\host\share\n`, padding, name},
			context.temp_allocator,
		)
		testExpectString(t, windowsShareName(given), expected, "260 units")
	}
}
