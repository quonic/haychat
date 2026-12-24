package ui

import "core:strings"
import "core:sync"
import "core:unicode"
import "core:unicode/utf8"
import "../bidi"
import "../systemfont"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// The system's fonts behind the embedded ones (#309). textGet looks for characters that no open
// font has whenever a text is laid out for the first time or changes. What a frame misses is
// asked for at its end, one request at a time, of client/systemfont, which finds and opens the
// fonts on a thread of its own; until its answer (updateSystemFonts) the characters are boxes.
//
// Other people decide which characters there are, so what they can make the client open is
// limited, for one text and altogether. A full table gives a font up for another only once no
// text of the last frame is drawn with it.

SYSTEM_FONTS_MAX :: 64
// A text with so many asks for no more: the rest stays boxes. Only one that shows off scripts gets
// there. The last answer can take it over the limit, by systemfont.ANSWER_FONTS_MAX less one.
SYSTEM_FONTS_PER_TEXT_MAX :: 16

SystemFontSet :: bit_set[0 ..< SYSTEM_FONTS_MAX;u64]

SystemFont :: struct {
	font:          ^ttf.Font, // nil: free
	fontID:        FontID, // The font it stands behind
	leads:         bool, // It has the embedded fonts behind it, for texts it is the first font of
	standInWidth:  i32, // In those (standInWidth)
	lastUsedFrame: u64,
}

SystemFonts :: struct {
	enabled:    bool,
	loader:     systemfont.Loader,
	fonts:      [SYSTEM_FONTS_MAX]SystemFont,
	// The embedded fonts once more, for those that have a system font behind them: without any,
	// to tell which characters are their own.
	embedded:   [FontID]^ttf.Font,
	// SDL3_ttf puts a letter that only a fallback has on that font's own ascent, not on that of the
	// text's first font (levelLine). Up to 3.2.2 it does.
	ownAscents: bool,
	generation: u32, // Changes with fonts
	nowhere:    []u64, // A bit for every character that no font of the system has
	wanted:     systemfont.Request, // What this frame missed, for wantedFont
	wantedFont: FontID,
	askedFont:  FontID,
}

// Lets text use the system's fonts. wake is called on another thread when there is something for
// updateSystemFonts to do. ctx must stay where it is.
enableSystemFonts :: proc(
	ctx: ^Context,
	finder: systemfont.Finder,
	wake: proc(data: rawptr) = nil,
	wakeData: rawptr = nil,
) {
	ctx.systemFonts.loader = {
		finder   = finder,
		language = userLanguage(),
		wake     = wake,
		wakeData = wakeData,
	}
	ctx.systemFonts.enabled = true
	// What is laid out already is looked at again.
	ctx.systemFonts.generation += 1
}

@(private = "file")
userLanguage :: proc() -> systemfont.Language {
	count: i32
	locales := SDL.GetPreferredLocales(&count)
	defer SDL.free(locales)
	names := make([dynamic]string, context.temp_allocator)
	for index in 0 ..< count {
		locale := locales[index]
		parts := [?]string{string(locale.language), "-", string(locale.country)}
		append(&names, strings.concatenate(parts[:], context.temp_allocator))
	}
	return systemfont.languageOfLocales(names[:])
}

@(private)
destroySystemFonts :: proc(ctx: ^Context) {
	fonts := &ctx.systemFonts
	if fonts.enabled {
		if fonts.loader.waiting {
			// It may take seconds: nobody has to look at the window meanwhile.
			_ = SDL.HideWindow(ctx.window)
		}
		systemfont.Loader_stop(&fonts.loader)
	}
	delete(fonts.nowhere)
	fonts^ = {}
}

// Closes the system's fonts with the embedded ones, whose size they have. They are looked for
// again when a text needs them. The caller holds systemfont.openCloseMutex.
@(private)
closeSystemFonts :: proc(ctx: ^Context) {
	fonts := &ctx.systemFonts
	for &slot in fonts.fonts {
		if slot.font != nil {
			ttf.CloseFont(slot.font)
		}
		slot = {}
	}
	for &font in fonts.embedded {
		if font != nil {
			ttf.CloseFont(font)
		}
		font = nil
	}
	clear(&fonts.wanted.chars)
	fonts.generation += 1
}

// Whether a text laid out before has to be looked at again: its fonts have changed, or it misses
// characters that can be asked for now.
@(private)
systemFontsStale :: proc(ctx: ^Context, entry: ^TextEntry) -> bool {
	fonts := &ctx.systemFonts
	if entry.fontsGeneration != fonts.generation {
		return true
	}
	return entry.missesFonts && !fonts.loader.waiting && systemFontSlot(ctx) >= 0
}

// Finds the system fonts that a text is drawn with, and wants more for what it misses.
@(private)
systemFontsScan :: proc(ctx: ^Context, entry: ^TextEntry) {
	fonts := &ctx.systemFonts
	entry.fontsGeneration = fonts.generation
	entry.systemFonts = {}
	entry.missesFonts = false
	if !fonts.enabled {
		systemFontLead(ctx, entry, {}, {})
		return
	}
	mayAsk := !fonts.loader.waiting && systemFontSlot(ctx) >= 0
	missing: [dynamic; systemfont.REQUEST_CHARS_MAX]rune
	marked: MarkedScript
	right: SystemFontSet
	scan: for char in entry.str {
		if char < 0x80 || embeddedHas(ctx, entry.font, char) {
			continue
		}
		for slot, index in fonts.fonts {
			if slot.font != nil &&
			   slot.fontID == entry.font &&
			   ttf.FontHasGlyph(slot.font, u32(char)) {
				entry.systemFonts += {index}
				MarkedScript_add(&marked, char)
				// The vowel signs of India have a class of their own, and go with their letters.
				if entry.bothWays &&
				   bidi.classOf(char) != .L &&
				   !systemfont.scriptHasMarks(char) {
					right += {index}
				}
				continue scan
			}
		}
		if len(missing) < cap(missing) &&
		   systemfont.characterIsWanted(char) &&
		   !nowhereHas(fonts, char) {
			append(&missing, char)
		}
	}
	systemFontLead(ctx, entry, marked, right)
	if len(missing) == 0 || card(entry.systemFonts) >= SYSTEM_FONTS_PER_TEXT_MAX {
		return
	}
	entry.missesFonts = true
	if !mayAsk || (len(fonts.wanted.chars) > 0 && fonts.wantedFont != entry.font) {
		return // In a later frame
	}
	fonts.wantedFont = entry.font
	add: for char in missing {
		for wanted in fonts.wanted.chars {
			if wanted == char {
				continue add
			}
		}
		if len(fonts.wanted.chars) == cap(fonts.wanted.chars) {
			break
		}
		append(&fonts.wanted.chars, char)
	}
}

// The one script with vowel signs and other marks (systemfont.scriptHasMarks) in a text.
@(private = "file")
MarkedScript :: struct {
	tag:    u32, // ISO 15924, as SDL3_ttf has it; 0: none
	block:  rune, // Of the last letter
	others: bool, // There is a second one
}

@(private = "file")
MarkedScript_add :: proc(script: ^MarkedScript, char: rune) {
	if !systemfont.scriptHasMarks(char) || !unicode.is_letter(char) || script.block == char >> 7 {
		return
	}
	script.block = char >> 7
	tag := ttf.GetGlyphScript(u32(char))
	script.others |= script.tag != 0 && script.tag != tag
	script.tag = tag
}

// SDL3_ttf shapes a line with the text's font and what that lacks with the fallbacks, and there
// it loses the marks of the last letter of a line: "नमस्ते" would end without its vowel. So a text
// with one such script has the script's font first and the embedded ones behind it (what helps the
// others is in newText). The script is said, because by itself HarfBuzz goes by the first letter
// of a line, which may be a Latin one. What the script's font has besides, it draws too: Latin
// letters and digits, and the symbols that are emoji as well, which are then not in color.
//
// The pieces from right to left have a font of their own, for the same reason: right are the fonts
// of what can be in them, and with more than one the embedded font stays the first.
@(private = "file")
systemFontLead :: proc(
	ctx: ^Context,
	entry: ^TextEntry,
	marked: MarkedScript,
	right: SystemFontSet,
) {
	font := ctx.fonts[entry.font]
	script: u32
	entry.standInWidth = ctx.standInWidths[entry.font]
	if marked.tag != 0 && !marked.others && card(entry.systemFonts) == 1 {
		for index in entry.systemFonts {
			slot := systemFontAsFirst(ctx, index)
			entry.standInWidth = slot.standInWidth
			font = slot.font
			script = marked.tag
		}
	}
	entry.leadFont = font
	entry.script = script
	entry.height = ttf.GetFontHeight(ctx.fonts[entry.font])
	entry.ascent = ttf.GetFontAscent(ctx.fonts[entry.font])
	entry.ownAscents = ctx.systemFonts.ownAscents
	entry.rightFont = font
	if card(right) == 1 {
		for index in right {
			slot := systemFontAsFirst(ctx, index)
			// All of a text has the same stand-ins, or none.
			if slot.standInWidth == entry.standInWidth {
				entry.rightFont = slot.font
			}
		}
	}
}

// A font of the system with the embedded ones behind it.
@(private = "file")
systemFontAsFirst :: proc(ctx: ^Context, index: int) -> ^SystemFont {
	slot := &ctx.systemFonts.fonts[index]
	if !slot.leads {
		slot.leads = true
		emoji := ctx.emojiFonts[slot.fontID]
		// The ones that have no fallbacks themselves: SDL3_ttf would follow a circle.
		_ = ttf.AddFallbackFont(slot.font, ctx.systemFonts.embedded[slot.fontID])
		if emoji != nil {
			_ = ttf.AddFallbackFont(slot.font, emoji)
		}
		slot.standInWidth = standInWidth(ctx, slot.font, emoji)
	}
	return slot
}

@(private = "file")
embeddedHas :: proc(ctx: ^Context, fontID: FontID, char: rune) -> bool {
	alone := ctx.systemFonts.embedded[fontID]
	if alone == nil {
		return ttf.FontHasGlyph(ctx.fonts[fontID], u32(char))
	}
	emoji := ctx.emojiFonts[fontID]
	return(
		ttf.FontHasGlyph(alone, u32(char)) ||
		(emoji != nil && ttf.FontHasGlyph(emoji, u32(char))) \
	)
}

// A free slot, else that of the font unused for longest, else -1 where the last frame drew with
// every one of them.
@(private = "file")
systemFontSlot :: proc(ctx: ^Context) -> int {
	oldest := -1
	for slot, index in ctx.systemFonts.fonts {
		if slot.font == nil {
			return index
		}
		if slot.lastUsedFrame + 1 < ctx.frame &&
		   (oldest < 0 || slot.lastUsedFrame < ctx.systemFonts.fonts[oldest].lastUsedFrame) {
			oldest = index
		}
	}
	return oldest
}

// Marks the fonts of a text as used in this frame.
@(private)
systemFontsUse :: proc(ctx: ^Context, used: SystemFontSet) {
	for index in used {
		ctx.systemFonts.fonts[index].lastUsedFrame = ctx.frame
	}
}

// Asks for what the frame missed.
@(private)
systemFontsAsk :: proc(ctx: ^Context) {
	fonts := &ctx.systemFonts
	if len(fonts.wanted.chars) == 0 {
		return
	}
	fonts.wanted.size = ctx.theme.fontSize * ctx.scale
	fonts.wanted.bold = fonts.wantedFont == .Bold
	fonts.askedFont = fonts.wantedFont
	_ = systemfont.Loader_ask(&fonts.loader, fonts.wanted)
	clear(&fonts.wanted.chars)
}

// Takes the fonts that have been found, if any: call it between frames. True when a new frame is
// due.
updateSystemFonts :: proc(ctx: ^Context) -> bool {
	fonts := &ctx.systemFonts
	if !fonts.enabled {
		return false
	}
	answer, ok := systemfont.Loader_take(&fonts.loader)
	if !ok {
		return false
	}
	for char in answer.nowhere {
		if fonts.nowhere == nil {
			fonts.nowhere = make([]u64, (int(max(rune)) + 64) / 64)
		}
		fonts.nowhere[char / 64] |= 1 << uint(char % 64)
	}
	if len(answer.fonts) == 0 {
		return true // The next frame may ask for the rest of what it misses.
	}
	clearLineTexts(ctx)
	main := ctx.fonts[fonts.askedFont]
	embedded := &fonts.embedded[fonts.askedFont]
	if embedded^ == nil {
		sync.guard(&systemfont.openCloseMutex)
		embedded^ = openEmbeddedFont(ctx, fonts.askedFont)
	}
	added: SystemFontSet
	for font in answer.fonts {
		index := embedded^ != nil ? systemFontSlot(ctx) : -1
		// The display's scale has changed since, or everything is in use.
		if answer.request.size != ctx.theme.fontSize * ctx.scale || index < 0 {
			systemfont.closeFont(font)
			continue
		}
		slot := &fonts.fonts[index]
		if slot.font != nil {
			forgetShapedText(ctx.fonts[slot.fontID])
			systemfont.closeFont(slot.font)
		}
		slot^ = {font = font, fontID = fonts.askedFont, lastUsedFrame = ctx.frame}
		_ = ttf.AddFallbackFont(main, font)
		added += {index}
	}
	forgetShapedText(main)
	for index in added {
		font := fonts.fonts[index].font
		fonts.ownAscents ||= fallbackKeepsAscent(main, font, answer.request.chars[:])
	}
	fonts.generation += 1
	return true
}

// Whether SDL3_ttf puts a letter that a font has only from this fallback where the fallback alone
// has it. chars are some that no other font of it has. By looking, not by the library's version: a
// distribution may have mended an older one.
@(private = "file")
fallbackKeepsAscent :: proc(font, fallback: ^ttf.Font, chars: []rune) -> bool {
	// How far below the line's top the picture of a letter begins.
	topOf :: proc(font, from: ^ttf.Font, char: rune) -> (top: i32, ok: bool) {
		bytes, size := utf8.encode_rune(char)
		text := ttf.CreateText(nil, font, raw_data(bytes[:]), uint(size))
		if text == nil {
			return
		}
		defer ttf.DestroyText(text)
		if !layLine(text) || text.internal.num_ops != 1 {
			return
		}
		letter := text.internal.ops[0].copy
		return letter.dst.y - i32(lineAbove(text)), letter.glyph_font == from
	}

	if ttf.GetFontAscent(font) == ttf.GetFontAscent(fallback) {
		return false // Both are the same.
	}
	for char in chars {
		alone, isAlone := topOf(fallback, fallback, char)
		behind, isBehind := topOf(font, fallback, char)
		if isAlone && isBehind {
			return alone == behind
		}
	}
	return false
}

// SDL3_ttf 3.2 lays texts out again when a font gets or loses a fallback, but out of two caches of
// the font that know nothing of it: the last strings it shaped, with pointers to the fonts of
// their glyphs, and the pictures of its glyphs, by such pointers. Only a change of how the font is
// drawn empties both.
@(private = "file")
forgetShapedText :: proc(font: ^ttf.Font) {
	hinting := ttf.GetFontHinting(font)
	ttf.SetFontHinting(font, hinting == .MONO ? .NORMAL : .MONO)
	ttf.SetFontHinting(font, hinting)
}

@(private = "file")
nowhereHas :: proc(fonts: ^SystemFonts, char: rune) -> bool {
	return fonts.nowhere != nil && fonts.nowhere[char / 64] & (1 << uint(char % 64)) != 0
}
