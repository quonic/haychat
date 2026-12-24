#+build linux
package systemfont

// fontconfig, which knows the fonts of a Linux system and the user's preferences among them. It is
// loaded at runtime, so a system without it still starts the client, which then shows boxes for
// what its own fonts do not have, as it does where no font has a character.

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:strings"

FONTCONFIG_LIBRARY :: "libfontconfig.so.1"

@(private)
FcConfig :: struct {}
@(private)
FcPattern :: struct {}
@(private)
FcCharSet :: struct {}

@(private = "file")
FC_MATCH_PATTERN :: 0
@(private = "file")
FC_RESULT_MATCH :: 0
@(private = "file")
FC_WEIGHT_REGULAR :: 80
@(private = "file")
FC_WEIGHT_BOLD :: 200
// What an index has in its upper 16 bits for a variable font as a whole, not one instance of it.
@(private = "file")
FC_INDEX_VARIABLE :: 0x8000

// Field names are the C names without the "Fc" prefix (dynlib.initialize_symbols).
@(private)
FontconfigSymbols :: struct {
	PatternCreate:     proc "c" () -> ^FcPattern,
	PatternDestroy:    proc "c" (pattern: ^FcPattern),
	PatternAddString:  proc "c" (pattern: ^FcPattern, object, value: cstring) -> b32,
	PatternAddInteger: proc "c" (pattern: ^FcPattern, object: cstring, value: c.int) -> b32,
	PatternAddBool:    proc "c" (pattern: ^FcPattern, object: cstring, value: b32) -> b32,
	PatternAddCharSet: proc "c" (
		pattern: ^FcPattern,
		object: cstring,
		value: ^FcCharSet,
	) -> b32,
	PatternGetString:  proc "c" (
		pattern: ^FcPattern,
		object: cstring,
		n: c.int,
		value: ^cstring,
	) -> c.int,
	PatternGetInteger: proc "c" (
		pattern: ^FcPattern,
		object: cstring,
		n: c.int,
		value: ^c.int,
	) -> c.int,
	PatternGetCharSet: proc "c" (
		pattern: ^FcPattern,
		object: cstring,
		n: c.int,
		value: ^^FcCharSet,
	) -> c.int,
	CharSetCreate:     proc "c" () -> ^FcCharSet,
	CharSetDestroy:    proc "c" (set: ^FcCharSet),
	CharSetAddChar:    proc "c" (set: ^FcCharSet, char: u32) -> b32,
	CharSetHasChar:    proc "c" (set: ^FcCharSet, char: u32) -> b32,
	ConfigSubstitute:  proc "c" (config: ^FcConfig, pattern: ^FcPattern, kind: c.int) -> b32,
	DefaultSubstitute: proc "c" (pattern: ^FcPattern),
	FontMatch:         proc "c" (
		config: ^FcConfig,
		pattern: ^FcPattern,
		result: ^c.int,
	) -> ^FcPattern,
	ConfigCreate:      proc "c" () -> ^FcConfig, // Only tests make a configuration of their own
	ConfigDestroy:     proc "c" (config: ^FcConfig),
	ConfigAppFontAddFile: proc "c" (config: ^FcConfig, file: cstring) -> b32,
	__handle:          dynlib.Library,
}

@(private)
Fontconfig :: struct {
	using symbols: FontconfigSymbols,
	config:        ^FcConfig, // nil: the system's, loaded with the first search
	tried:         bool,
	loaded:        bool,
}

systemFinder :: proc() -> Finder {
	return {new(Fontconfig), fontconfigFind, fontconfigDestroy}
}

@(private)
fontconfigLoad :: proc(fontconfig: ^Fontconfig, library: string = FONTCONFIG_LIBRARY) -> bool {
	if fontconfig.tried {
		return fontconfig.loaded
	}
	fontconfig.tried = true
	_, fontconfig.loaded = dynlib.initialize_symbols(&fontconfig.symbols, library, "Fc")
	if !fontconfig.loaded {
		fmt.eprintfln(
			"[Warning] %s could not be loaded; characters that HayChat's own fonts do not have " +
			"show as boxes",
			library,
		)
	}
	return fontconfig.loaded
}

@(private)
fontconfigDestroy :: proc(data: rawptr) {
	fontconfig := (^Fontconfig)(data)
	// The library stays loaded, and its fonts with it: something else in this process may use it.
	if fontconfig.config != nil {
		fontconfig.ConfigDestroy(fontconfig.config)
	}
	free(fontconfig)
}

@(private)
fontconfigFind :: proc(
	data: rawptr,
	char: rune,
	language: Language,
	bold: bool,
) -> (
	file: FontFile,
	ok: bool,
) {
	fontconfig := (^Fontconfig)(data)
	if !fontconfigLoad(fontconfig) {
		return {}, false
	}
	wanted := fontconfig.CharSetCreate()
	defer fontconfig.CharSetDestroy(wanted)
	fontconfig.CharSetAddChar(wanted, u32(char))

	pattern := fontconfig.PatternCreate()
	defer fontconfig.PatternDestroy(pattern)
	fontconfig.PatternAddString(pattern, "family", "sans-serif")
	fontconfig.PatternAddCharSet(pattern, "charset", wanted)
	fontconfig.PatternAddInteger(pattern, "weight", bold ? FC_WEIGHT_BOLD : FC_WEIGHT_REGULAR)
	fontconfig.PatternAddBool(pattern, "scalable", true)
	// SDL3_ttf leaves some kinds of colour glyphs blank; the client has its own emoji.
	fontconfig.PatternAddBool(pattern, "color", false)
	// The instances of a variable font (Regular, Bold), not the font as a whole, whose own weight
	// may be the thinnest.
	fontconfig.PatternAddBool(pattern, "variable", false)
	switch language {
	case .Any: // fontconfig takes the language from the environment.
	case .ChineseSimplified:
		fontconfig.PatternAddString(pattern, "lang", "zh-cn")
	case .ChineseTraditional:
		fontconfig.PatternAddString(pattern, "lang", "zh-tw")
	case .Japanese:
		fontconfig.PatternAddString(pattern, "lang", "ja")
	case .Korean:
		fontconfig.PatternAddString(pattern, "lang", "ko")
	}
	fontconfig.ConfigSubstitute(fontconfig.config, pattern, FC_MATCH_PATTERN)
	fontconfig.DefaultSubstitute(pattern)

	// The best match has the character wherever a font does, but there is always a best match.
	result: c.int
	match := fontconfig.FontMatch(fontconfig.config, pattern, &result)
	if match == nil {
		return {}, false
	}
	defer fontconfig.PatternDestroy(match)
	chars: ^FcCharSet
	path: cstring
	index: c.int
	if fontconfig.PatternGetCharSet(match, "charset", 0, &chars) != FC_RESULT_MATCH ||
	   !fontconfig.CharSetHasChar(chars, u32(char)) ||
	   fontconfig.PatternGetString(match, "file", 0, &path) != FC_RESULT_MATCH {
		return {}, false
	}
	_ = fontconfig.PatternGetInteger(match, "index", 0, &index)
	if index >> 16 == FC_INDEX_VARIABLE {
		index &= 0xffff
	}
	return {strings.clone_from_cstring(path, context.temp_allocator), i64(index)}, true
}
