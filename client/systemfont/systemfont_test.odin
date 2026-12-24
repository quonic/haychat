package systemfont

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "testfont"
import "vendor:sdl3/ttf"

// A directory with fonts of the test's own. In the temp allocator.
@(private)
testDirectory :: proc() -> string {
	directory, err := os.make_directory_temp("", "haychat-fonts-*", context.temp_allocator)
	assert(err == nil, "expected a temporary directory")
	return directory
}

@(private)
testPath :: proc(directory, name: string) -> string {
	return strings.concatenate({directory, "/", name}, context.temp_allocator)
}

@(private = "file")
fileName :: proc(path: string) -> string {
	return path[strings.last_index_any(path, "/\\") + 1:]
}

@(test)
testCharacterIsWanted :: proc(t: ^testing.T) {
	for char in "中אعกनྐ한\u0301\U00020BB7€▓" {
		testing.expectf(t, characterIsWanted(char), "expected a font looked for for %U", char)
	}
	// Tab, delete, soft hyphen, joiners, a direction mark, a variation selector, private use,
	// the replacement character, a non-character, tags.
	for char in "\t\x7f\u00ad\u200b\u200d\u202e\u2060\ufe0f\ue000\ufffd\ufffe\U0001ffff\U000e0041" {
		testing.expectf(t, !characterIsWanted(char), "expected no font looked for for %U", char)
	}
}

@(test)
testLanguageOf :: proc(t: ^testing.T) {
	testing.expect_value(t, languageOf('か', .ChineseSimplified), Language.Japanese)
	testing.expect_value(t, languageOf('한', .ChineseSimplified), Language.Korean)
	testing.expect_value(t, languageOf('ㄅ', .Japanese), Language.ChineseTraditional)
	for char in "中。，豈𠮷" {
		testing.expect_value(t, languageOf(char, .Korean), Language.Korean)
	}
	for char in "אกA€" {
		testing.expect_value(t, languageOf(char, .Japanese), Language.Any)
	}
}

@(test)
testLanguageOfLocales :: proc(t: ^testing.T) {
	Case :: struct {
		locales:  []string,
		language: Language,
	}
	cases := [?]Case {
		{{}, .ChineseSimplified},
		{{"en-US"}, .ChineseSimplified},
		{{"en-US", "ja-JP", "zh-CN"}, .Japanese},
		{{"ko-"}, .Korean},
		{{"zh-CN"}, .ChineseSimplified},
		{{"zh-TW"}, .ChineseTraditional},
		{{"zh_HK"}, .ChineseTraditional},
		{{"zh-Hant-MO"}, .ChineseTraditional},
	}
	for test in cases {
		testing.expect_value(t, languageOfLocales(test.locales), test.language)
	}
	free_all(context.temp_allocator)
}

@(test)
testScriptHasMarks :: proc(t: ^testing.T) {
	for char in "नেกລཀမខꦏ𑀓" {
		testing.expectf(t, scriptHasMarks(char), "expected marks for %U", char)
	}
	// Right to left, or without marks.
	for char in "aאعߊ中か한አ" {
		testing.expectf(t, !scriptHasMarks(char), "expected no marks for %U", char)
	}
}

// Windows' way: which file of a list, by character, language and weight.
@(test)
testListFinder :: proc(t: ^testing.T) {
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	directory := testDirectory()
	defer os.remove_all(directory)
	testfont.write(testPath(directory, "ui.ttf"), {'א'}, 500)
	testfont.write(testPath(directory, "uibold.ttf"), {'א'}, 500, bold = true)
	testfont.write(testPath(directory, "zh.ttf"), {'中', '们'}, 500)
	testfont.write(testPath(directory, "ja.ttf"), {'か', '中'}, 500)
	testfont.write(testPath(directory, "symbols.ttf"), {'♞', 'か'}, 500)
	fonts := [?]ListedFont {
		{regular = "ui.ttf", bold = "uibold.ttf"},
		{regular = "gone.ttf", bold = "gonetoo.ttf"},
		{regular = "zh.ttf", bold = "gonetoo.ttf", language = .ChineseSimplified},
		{regular = "ja.ttf", language = .Japanese},
		{regular = "symbols.ttf"},
	}
	finder := listFinder(strings.clone(directory), fonts[:])
	defer finder.destroy(finder.data)
	Case :: struct {
		char:     rune,
		language: Language,
		bold:     bool,
		name:     string, // Empty: none
	}
	cases := [?]Case {
		{'א', .Any, false, "ui.ttf"},
		{'א', .Any, true, "uibold.ttf"},
		{'中', .ChineseSimplified, false, "zh.ttf"},
		{'中', .ChineseSimplified, true, "zh.ttf"}, // Its bold file is not there.
		{'中', .Japanese, false, "ja.ttf"},
		{'中', .Korean, false, "zh.ttf"}, // The first that has it
		{'们', .Japanese, false, "zh.ttf"}, // The preferred one has not.
		{'か', .Japanese, true, "ja.ttf"},
		{'♞', .Any, false, "symbols.ttf"},
		{'\u0378', .Any, false, ""},
	}
	for test in cases {
		file, found := finder.find(finder.data, test.char, test.language, test.bold)
		testing.expectf(
			t,
			found == (test.name != "") && fileName(file.path) == test.name,
			"expected %q for %v, got %q",
			test.name,
			test,
			file.path,
		)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
waitForAnswer :: proc(loader: ^Loader) -> Answer {
	for _ in 0 ..< 5000 {
		if answer, ok := Loader_take(loader); ok {
			return answer
		}
		time.sleep(time.Millisecond)
	}
	panic("expected an answer within five seconds")
}

@(private = "file")
closeAnswer :: proc(answer: ^Answer) {
	for font in answer.fonts {
		closeFont(font)
	}
}

@(test)
testLoader :: proc(t: ^testing.T) {
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	directory := testDirectory()
	defer os.remove_all(directory)
	testfont.write(testPath(directory, "zh.ttf"), {'中', '国'}, 1000)
	testfont.write(testPath(directory, "ja.ttf"), {'か', '中'}, 900)
	testfont.write(testPath(directory, "he.ttf"), {'א'}, 500)
	fonts := [?]ListedFont {
		{regular = "zh.ttf", language = .ChineseSimplified},
		{regular = "ja.ttf", language = .Japanese},
		{regular = "he.ttf"},
	}
	woken: int
	loader := Loader {
		finder   = listFinder(strings.clone(directory), fonts[:]),
		language = .ChineseSimplified,
		wake     = proc(data: rawptr) {sync.atomic_add((^int)(data), 1)},
		wakeData = &woken,
	}
	_, ok := Loader_take(&loader)
	testing.expect(t, !ok, "expected no answer without a question")
	testing.expect(t, loader.thread == nil, "expected no thread before the first question")

	// One font for the two Chinese characters, one for the Hebrew one, none for the last.
	request := Request {
		size = 20,
	}
	append(&request.chars, '中', '国', 'א', '\u0378')
	testing.expect(t, Loader_ask(&loader, request), "expected the question taken")
	testing.expect(t, !Loader_ask(&loader, request), "expected one question at a time")
	answer := waitForAnswer(&loader)
	testing.expect_value(t, len(answer.fonts), 2)
	testing.expect(t, ttf.FontHasGlyph(answer.fonts[0], '国'), "expected the Chinese font first")
	testing.expect(t, ttf.FontHasGlyph(answer.fonts[1], 'א'), "expected the Hebrew font")
	testing.expect_value(t, ttf.GetFontSize(answer.fonts[0]), 20)
	testing.expect_value(t, ttf.GetFontHinting(answer.fonts[0]), ttf.Hinting.LIGHT) // For its speed
	testing.expect(t, len(answer.nowhere) == 1 && answer.nowhere[0] == '\u0378', "expected one")
	closeAnswer(&answer)

	// Beside Japanese letters, a Chinese character is a Japanese one.
	clear(&request.chars)
	append(&request.chars, '中', 'か')
	testing.expect(t, Loader_ask(&loader, request), "expected the next question taken")
	answer = waitForAnswer(&loader)
	testing.expect_value(t, len(answer.fonts), 1)
	testing.expect(t, ttf.FontHasGlyph(answer.fonts[0], 'か'), "expected the Japanese font")
	closeAnswer(&answer)

	// An answer that nobody took goes with the loader.
	_ = Loader_ask(&loader, request)
	for _ in 0 ..< 5000 {
		if sync.atomic_load(&woken) == 3 {
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&woken), 3)
	Loader_stop(&loader)

	// One that was never asked frees its finder too.
	loader.finder = listFinder(strings.clone(directory), fonts[:])
	Loader_stop(&loader)
	free_all(context.temp_allocator)
}

// A request cannot open more than ANSWER_FONTS_MAX fonts, and what a finder says is not believed.
@(test)
testLoaderLimits :: proc(t: ^testing.T) {
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	directory := testDirectory()
	defer os.remove_all(directory)
	request := Request {
		size = 12,
	}
	for index in 0 ..< ANSWER_FONTS_MAX + 4 {
		char := rune(0x4e00 + index)
		append(&request.chars, char)
		testfont.write(testPath(directory, fmt.tprintf("%d.ttf", index)), {char}, 500)
	}
	Files :: struct {
		directory: string,
		asked:     int,
	}
	files := Files {
		directory = directory,
	}
	// A file for every character; the first is said to be in another one, the second in none.
	find :: proc(data: rawptr, char: rune, language: Language, bold: bool) -> (FontFile, bool) {
		files := (^Files)(data)
		files.asked += 1
		index := int(char) - 0x4e00
		name := index == 0 ? "5.ttf" : index == 1 ? "gone.ttf" : fmt.tprintf("%d.ttf", index)
		return {testPath(files.directory, name), 0}, true
	}
	loader := Loader {
		finder = {data = &files, find = find},
	}
	_ = Loader_ask(&loader, request)
	answer := waitForAnswer(&loader)
	testing.expect_value(t, len(answer.fonts), ANSWER_FONTS_MAX)
	testing.expect_value(t, len(answer.nowhere), 2)
	testing.expect_value(t, files.asked, ANSWER_FONTS_MAX + 2)
	closeAnswer(&answer)
	Loader_stop(&loader)
	free_all(context.temp_allocator)
}

// Whoever quits waits for one character at most, not for the rest of a request.
@(test)
testLoaderStopsWithinARequest :: proc(t: ^testing.T) {
	Search :: struct {
		loader: Loader,
		asked:  int,
	}
	search: Search
	search.loader.finder = {
		data = &search,
		find = proc(data: rawptr, char: rune, language: Language, bold: bool) -> (FontFile, bool) {
			search := (^Search)(data)
			sync.atomic_add(&search.asked, 1)
			for _ in 0 ..< 5000 {
				sync.lock(&search.loader.mutex)
				stopping := search.loader.stopping
				sync.unlock(&search.loader.mutex)
				if stopping {
					break
				}
				time.sleep(time.Millisecond)
			}
			return {}, false
		},
	}
	request: Request
	append(&request.chars, '中', '国', 'א')
	_ = Loader_ask(&search.loader, request)
	for sync.atomic_load(&search.asked) == 0 {
		time.sleep(time.Millisecond)
	}
	Loader_stop(&search.loader)
	testing.expect_value(t, search.asked, 1)
}
