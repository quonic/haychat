package systemfont

// The fixed list of fonts that every Windows installation has, for finder_windows.odin; for every
// system, so that its tests run on Linux too.

import "core:os"
import "core:path/filepath"
import "core:strings"
import "vendor:sdl3/ttf"

ListedFont :: struct {
	regular:  string, // File names in the fonts directory
	bold:     string, // Empty without one
	language: Language, // Asked first for characters that several languages share
}

// In this order for a character that no language prefers: the interface's own font, the one for
// each group of scripts, and the ones with symbols and historic scripts last. Files with several
// fonts in them have the one for the interface first.
WINDOWS_FONTS := [?]ListedFont {
	{regular = "segoeui.ttf", bold = "segoeuib.ttf"}, // Hebrew, Arabic, Armenian, Georgian
	{regular = "msyh.ttc", bold = "msyhbd.ttc", language = .ChineseSimplified},
	{regular = "msjh.ttc", bold = "msjhbd.ttc", language = .ChineseTraditional},
	{regular = "YuGothM.ttc", bold = "YuGothB.ttc", language = .Japanese},
	{regular = "msgothic.ttc", language = .Japanese},
	{regular = "malgun.ttf", bold = "malgunbd.ttf", language = .Korean},
	{regular = "LeelawUI.ttf", bold = "LeelaUIb.ttf"}, // Thai, Lao, Khmer
	{regular = "Nirmala.ttc"}, // India's scripts and Sinhala, since Windows 11 24H2
	{regular = "Nirmala.ttf", bold = "NirmalaB.ttf"},
	{regular = "ebrima.ttf", bold = "ebrimabd.ttf"}, // Ethiopic, N'Ko, Tifinagh, Vai
	{regular = "gadugi.ttf", bold = "gadugib.ttf"}, // Cherokee, Canadian syllabics
	{regular = "mmrtext.ttf", bold = "mmrtextb.ttf"}, // Myanmar
	{regular = "himalaya.ttf"}, // Tibetan
	{regular = "monbaiti.ttf"}, // Mongolian
	{regular = "msyi.ttf"}, // Yi
	{regular = "mvboli.ttf"}, // Thaana
	{regular = "taile.ttf", bold = "taileb.ttf"},
	{regular = "ntailu.ttf", bold = "ntailub.ttf"},
	{regular = "phagspa.ttf", bold = "phagspab.ttf"},
	{regular = "javatext.ttf"},
	{regular = "simsun.ttc"},
	{regular = "simsunb.ttf"}, // Rare Chinese characters
	{regular = "SimsunExtG.ttf"},
	{regular = "mingliub.ttc"},
	{regular = "SansSerifCollection.ttf"}, // Many small scripts, since Windows 11
	{regular = "seguisym.ttf"},
	{regular = "seguihis.ttf"},
	{regular = "cambria.ttc"}, // Its other font, Cambria Math, has the same characters.
}

@(private = "file")
PROBE_SIZE :: 12

@(private)
FontList :: struct {
	directory: string, // Owned
	fonts:     []ListedFont,
	probes:    []^ttf.Font, // The regular files, to ask for their characters; nil: not there
	opened:    bool,
}

// A Finder that knows no more than fonts, in directory, of which it takes ownership.
@(private)
listFinder :: proc(directory: string, fonts: []ListedFont) -> Finder {
	list := new(FontList)
	list^ = {
		directory = directory,
		fonts     = fonts,
		probes    = make([]^ttf.Font, len(fonts)),
	}
	return {list, listFind, listDestroy}
}

@(private)
listDestroy :: proc(data: rawptr) {
	list := (^FontList)(data)
	for probe in list.probes {
		closeFont(probe)
	}
	delete(list.probes)
	delete(list.directory)
	free(list)
}

@(private)
listFind :: proc(
	data: rawptr,
	char: rune,
	language: Language,
	bold: bool,
) -> (
	file: FontFile,
	ok: bool,
) {
	list := (^FontList)(data)
	if !list.opened {
		list.opened = true
		for font, index in list.fonts {
			list.probes[index] = openFont({listPath(list, font.regular), 0}, PROBE_SIZE)
		}
	}
	found := -1
	for font, index in list.fonts {
		if list.probes[index] == nil || !ttf.FontHasGlyph(list.probes[index], u32(char)) {
			continue
		}
		if language != .Any && font.language == language {
			found = index
			break
		}
		if found < 0 {
			found = index
		}
	}
	if found < 0 {
		return {}, false
	}
	if bold && list.fonts[found].bold != "" {
		path := listPath(list, list.fonts[found].bold)
		if os.exists(path) {
			return {path, 0}, true
		}
	}
	return {listPath(list, list.fonts[found].regular), 0}, true
}

@(private = "file")
listPath :: proc(list: ^FontList, name: string) -> string {
	return strings.concatenate(
		{list.directory, filepath.SEPARATOR_STRING, name},
		context.temp_allocator,
	)
}
