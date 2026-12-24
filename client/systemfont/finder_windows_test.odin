#+build windows
package systemfont

import "core:testing"
import "vendor:sdl3/ttf"

// WINDOWS_FONTS on a real Windows (docs/windows-vm.md): each script has its font there.
@(test)
testWindowsFonts :: proc(t: ^testing.T) {
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	finder := systemFinder()
	defer finder.destroy(finder.data)
	for char in "中們か한אعກกខनதකአߊᏣမཀᠮꀀހᥐᦀꡀꦏ𠮷♞𓀀∰ա" {
		for bold in ([]bool{false, true}) {
			language := languageOf(char, .ChineseSimplified)
			file, found := finder.find(finder.data, char, language, bold)
			testing.expectf(t, found, "expected a font with %U", char)
			font := openFont(file, 15)
			has := ttf.FontHasGlyph(font, u32(char))
			testing.expectf(t, has, "%U is not in %q", char, file.path)
			closeFont(font)
		}
	}
	free_all(context.temp_allocator)
}
