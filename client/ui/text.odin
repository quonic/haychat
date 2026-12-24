package ui

import "core:c"
import "core:strings"
import "core:unicode/utf8"
import "../../common"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Cached TTF_Text objects. Shaping and wrapping are the expensive part of drawing text, so a
// text object is reused for as long as its widget keeps asking for it.

TEXT_CACHE_MAX_IDLE_FRAMES :: 300
TEXT_CACHE_MAX_ENTRIES :: 4096

TextEntry :: struct {
	text:          ^ttf.Text,
	str:           string, // Owned copy of the laid out string
	font:          FontID,
	wrapW:         i32,
	mayHaveEmoji:  bool,
	lastUsedFrame: u64,
	// system_fonts.odin:
	standInWidth:    i32, // With the font it has first
	systemFonts:     SystemFontSet, // The ones it is drawn with
	missesFonts:     bool, // Characters that a font may still be found for
	fontsGeneration: u32, // SystemFonts.generation when the two were found out
}

EmojiTexture :: struct {
	texture:       ^SDL.Texture,
	w, h:          f32,
	lastUsedFrame: u64,
}

// A laid out text object for the current frame. str is borrowed from the cache entry.
Text :: struct {
	ptr:          ^ttf.Text,
	str:          string,
	font:         FontID,
	mayHaveEmoji: bool,
	standInWidth: i32, // 0: laid out as it is, without stand-ins (textLaidOut)
}

// What a text drawn with key 0 is (textGet), which says what is taken out of it first.
TextKind :: enum u8 {
	// HayChat's words, with names in them that somebody else chose. Without the characters that
	// do not show or that turn the text around them (common.textCleaned), a line break is a space:
	// a name cannot reach out of its place, however old or from whatever server it is (#304).
	Sentence,
	// The same, but line breaks stay: a text of several paragraphs, or somebody's reason or note
	// in a place of its own.
	Lines,
	// What somebody wrote in a message, in a place of its own: exactly that.
	Message,
}

// The string as SDL3_ttf takes it. To SDL3_ttf a length of 0 means null-terminated, so an
// empty string must point at a null byte: the pointer of an emptied buffer still has the old
// text behind it, which SDL3_ttf would lay out again, reading on until it meets a null byte.
@(private = "file")
ttfString :: proc(str: string) -> [^]u8 {
	if len(str) == 0 {
		return raw_data(string("\x00"))
	}
	return raw_data(str)
}

// Returns a laid out text object. key identifies the widget part that owns the text, so a
// changing string updates one object instead of creating a new one per edit. A key of 0 uses
// the string itself as the key. wrapW <= 0 wraps only at newlines.
//
// Everything but messages and what is being typed is drawn with key 0, which is what makes this
// the one place that keeps names from showing as something else: such a text is cleaned as kind
// says. A text with a key is not, since offsets into it are used: its caller cleans it.
textGet :: proc(
	ctx: ^Context,
	key: u64,
	font: FontID,
	str: string,
	wrapW: f32 = 0,
	kind := TextKind.Sentence,
) -> Text {
	wrap := wrapW > 0 ? i32(wrapW) : 0
	key, str := key, str
	if key == 0 {
		if kind != .Message {
			str = common.textCleaned(str, kind == .Lines)
		}
		key = hashString(hashInt(u64(font) + 1, int(wrap)), str)
	}
	entry, found := &ctx.texts[key]
	if !found {
		text := ttf.CreateText(ctx.engine, ctx.fonts[font], ttfString(str), uint(len(str)))
		if text == nil {
			return Text{font = font}
		}
		_ = ttf.SetTextDirection(text, textDirection(str))
		_ = ttf.SetTextWrapWidth(text, wrap)
		ctx.texts[key] = TextEntry {
			text          = text,
			str           = strings.clone(str),
			font          = font,
			wrapW         = wrap,
			mayHaveEmoji  = mayHaveEmoji(ctx, font, str),
			lastUsedFrame = ctx.frame,
		}
		entry = &ctx.texts[key]
		return textWithFonts(ctx, entry, true)
	}
	entry.lastUsedFrame = ctx.frame
	changed := entry.font != font || entry.str != str
	entry.font = font // systemFontsScan sets the text's.
	if entry.str != str {
		entry.mayHaveEmoji = mayHaveEmoji(ctx, font, str)
		_ = ttf.SetTextDirection(entry.text, textDirection(str))
		delete(entry.str)
		entry.str = strings.clone(str)
	}
	if entry.wrapW != wrap {
		_ = ttf.SetTextWrapWidth(entry.text, wrap)
		entry.wrapW = wrap
	}
	return textWithFonts(ctx, entry, changed)
}

// Gives a text its fonts and what is laid out for it with them, where either may be another now.
@(private = "file")
textWithFonts :: proc(ctx: ^Context, entry: ^TextEntry, changed: bool) -> Text {
	if changed || systemFontsStale(ctx, entry) {
		systemFontsScan(ctx, entry)
		laidOut := entry.str
		if entry.mayHaveEmoji && entry.standInWidth > 0 {
			laidOut = textLaidOut(ctx, entry.font, entry.str)
		}
		_ = ttf.SetTextString(entry.text, ttfString(laidOut), uint(len(laidOut)))
	}
	systemFontsUse(ctx, entry.systemFonts)
	return Text{entry.text, entry.str, entry.font, entry.mayHaveEmoji, entry.standInWidth}
}

// SDL3_ttf 3.2 guesses from a line's first two glyphs whether it goes to the left, and is wrong
// where both belong to one cluster: a flag, a Hindi syllable, "e" and an accent. The caret and the
// mouse would then be off, so it is told, unless there is text that does go to the left.
@(private = "file")
textDirection :: proc(str: string) -> ttf.Direction {
	for char in str {
		switch char {
		case 0x590 ..= 0x8ff, 0xfb1d ..= 0xfdff, 0xfe70 ..= 0xfefe:
			return .INVALID
		case 0x10800 ..= 0x10fff, 0x1e800 ..= 0x1efff:
			return .INVALID
		}
	}
	return .LTR
}

// Whether the emoji font has any character of str. It may still be the text font's to draw: "©".
@(private = "file")
mayHaveEmoji :: proc(ctx: ^Context, font: FontID, str: string) -> bool {
	for char in str {
		if isEmoji(ctx, font, char) {
			return true
		}
	}
	return false
}

// The emoji font has the digits too, for keycaps.
@(private)
isEmoji :: proc(ctx: ^Context, font: FontID, char: rune) -> bool {
	emoji := ctx.emojiFonts[font]
	return char >= 0x80 && emoji != nil && ttf.FontHasGlyph(emoji, u32(char))
}

textSize :: proc(text: Text) -> Vec2 {
	w, h: c.int
	if text.ptr != nil {
		_ = ttf.GetTextSize(text.ptr, &w, &h)
	}
	return Vec2{f32(w), f32(h)}
}

// Height of laid out text, counting a trailing empty line (after a final newline) that
// GetTextSize leaves out. Empty text still occupies one line.
textHeight :: proc(ctx: ^Context, text: Text) -> f32 {
	height := textSize(text).y
	if text.ptr != nil && len(text.str) > 0 {
		sub: ttf.SubString
		if ttf.GetTextSubString(text.ptr, c.int(len(text.str)), &sub) {
			height = max(height, f32(sub.rect.y + sub.rect.h))
		}
	}
	return max(height, lineHeight(ctx, text.font))
}

// The start of str that fits in width with an ellipsis after it, cut between graphemes. In the
// temp allocator.
textFitted :: proc(ctx: ^Context, font: FontID, str: string, width: f32) -> string {
	ELLIPSIS :: "…"
	room := width - textSize(textGet(ctx, 0, font, ELLIPSIS)).x
	whole := textGet(ctx, 0, font, str)
	fitted: c.size_t
	if room > 0 && whole.ptr != nil {
		_ = ttf.MeasureString(
			ttf.GetTextFont(whole.ptr),
			whole.ptr.text, // Not whole.str, see textLaidOut.
			c.size_t(len(whole.str)),
			c.int(room),
			nil,
			&fitted,
		)
	}
	cut := textCut(whole.str, int(fitted))
	return strings.concatenate({cut, ELLIPSIS}, context.temp_allocator)
}

// At most size bytes of str, ending between graphemes and without a trailing space.
textCut :: proc(str: string, size: int) -> string {
	if size >= len(str) {
		return str
	}
	return strings.trim_right_space(str[:prevGraphemeBoundary(str, size + 1)])
}

// Draws text at the whole pixel nearest to pos. What belongs to it (a selection, a caret) goes by
// that pixel too.
drawText :: proc(ctx: ^Context, text: Text, pos: Vec2, color: Color) {
	if text.ptr == nil {
		return
	}
	pos := wholePixel(pos)
	if text.mayHaveEmoji {
		drawColorGlyphs(ctx, text, pos) // Before the marks on them
	}
	_ = ttf.SetTextColor(text.ptr, color.r, color.g, color.b, color.a)
	_ = ttf.DrawRendererText(text.ptr, pos.x, pos.y)
}

// SDL3_ttf 3.2's renderer text engine lays out color glyphs (emoji) but emits no draw
// operation for them, so they render as blank space. Emoji with no glyph operation, and those
// with a stand-in, whose operations are those of the marks on it, are rendered here through the
// surface renderer, which does support color glyphs. If a later SDL3_ttf draws them itself, there
// are no stand-ins (standInWidth), every cluster has an operation and this does nothing.
@(private = "file")
drawColorGlyphs :: proc(ctx: ^Context, text: Text, pos: Vec2) {
	if !ttf.UpdateText(text.ptr) || text.ptr.internal.num_clusters == 0 {
		return
	}
	data := text.ptr.internal
	str := text.str
	laidOut := string(text.ptr.text[:len(str)])
	drawn := drawnClusters(data, len(str))
	clip := currentClip(ctx)
	for cluster in data.clusters[:data.num_clusters] {
		offset := int(cluster.offset)
		length := int(cluster.length)
		if length == 0 || cluster.rect.w <= 0 || offset + length > len(str) {
			continue
		}
		dest := Rect {
			pos.x + f32(cluster.rect.x),
			pos.y + f32(cluster.rect.y),
			f32(cluster.rect.w),
			f32(cluster.rect.h),
		}
		standIn := text.standInWidth > 0 ? standInSize(laidOut[offset:]) : 0
		if standIn > 0 {
			// Without the marks on it. Where a line is narrower than an emoji, it may have been
			// torn apart: the picture is that of the whole.
			length = standIn
			dest.w = f32(text.standInWidth)
		} else {
			r, _ := utf8.decode_rune_in_string(laidOut[offset:])
			if drawn[offset] || !isEmoji(ctx, text.font, r) {
				continue
			}
		}
		if intersect(dest, clip).h <= 0 {
			continue
		}
		glyph := emojiTexture(ctx, text.font, str[offset:offset + length])
		if glyph == nil || glyph.texture == nil {
			continue
		}
		corner := wholePixel({dest.x + (dest.w - glyph.w) / 2, dest.y + (dest.h - glyph.h) / 2})
		target := SDL.FRect{corner.x, corner.y, glyph.w, glyph.h}
		_ = SDL.RenderTexture(ctx.renderer, glyph.texture, nil, &target)
	}
}

// The bytes of a text of this size at which a cluster begins that SDL3_ttf draws. A cluster's
// offset counts from the start of the text, that of an operation from the start of its line, and
// which line that is only its place tells.
@(private = "file")
drawnClusters :: proc(data: ^ttf.TextData, size: int) -> []bool {
	lines := make([dynamic]ttf.SubString, context.temp_allocator) // The first cluster of each
	for cluster in data.clusters[:data.num_clusters] {
		if len(lines) == 0 || cluster.line_index != lines[len(lines) - 1].line_index {
			append(&lines, cluster)
		}
	}
	drawn := make([]bool, size + 1, context.temp_allocator)
	line := 0
	for &op in data.ops[:data.num_ops] {
		if op.cmd != .COPY {
			continue
		}
		middle := op.copy.dst.y + op.copy.dst.h / 2
		for line + 1 < len(lines) && middle >= lines[line + 1].rect.y {
			line += 1
		}
		for line > 0 && middle < lines[line].rect.y {
			line -= 1
		}
		offset := int(lines[line].offset + op.copy.text_offset)
		if offset >= 0 && offset < len(drawn) {
			drawn[offset] = true
		}
	}
	return drawn
}

@(private = "file")
emojiTexture :: proc(ctx: ^Context, font: FontID, cluster: string) -> ^EmojiTexture {
	key := strings.concatenate({font == .Bold ? "b" : "r", cluster}, context.temp_allocator)
	if glyph, found := &ctx.emojiTextures[key]; found {
		glyph.lastUsedFrame = ctx.frame
		return glyph
	}
	glyph := EmojiTexture {
		lastUsedFrame = ctx.frame,
	}
	// By the emoji font itself, not as a fallback: it has to see a sequence as a whole.
	picture := emojiPicture(ctx, font, cluster)
	surface := ttf.RenderText_Blended(
		ctx.emojiFonts[font],
		ttfString(picture),
		uint(len(picture)),
		SDL.Color{255, 255, 255, 255},
	)
	if surface != nil {
		glyph.texture = SDL.CreateTextureFromSurface(ctx.renderer, surface)
		glyph.w = f32(surface.w)
		glyph.h = f32(surface.h)
		SDL.DestroySurface(surface)
	}
	// Failures are cached too, so a glyph that cannot render is not retried every frame.
	ctx.emojiTextures[strings.clone(key)] = glyph
	return &ctx.emojiTextures[key]
}

clearTextCaches :: proc(ctx: ^Context) {
	for _, entry in ctx.texts {
		ttf.DestroyText(entry.text)
		delete(entry.str)
	}
	clear(&ctx.texts)
	for key, glyph in ctx.emojiTextures {
		if glyph.texture != nil {
			SDL.DestroyTexture(glyph.texture)
		}
		delete(key)
	}
	clear(&ctx.emojiTextures)
}

evictTextCaches :: proc(ctx: ^Context) {
	maxIdle := u64(TEXT_CACHE_MAX_IDLE_FRAMES)
	if len(ctx.texts) > TEXT_CACHE_MAX_ENTRIES {
		maxIdle = 1
	}
	// Keys are collected first because deleting while iterating a map is not safe.
	staleTexts := make([dynamic]u64, context.temp_allocator)
	for key, entry in ctx.texts {
		if ctx.frame - entry.lastUsedFrame > maxIdle {
			append(&staleTexts, key)
		}
	}
	for key in staleTexts {
		entry := ctx.texts[key]
		ttf.DestroyText(entry.text)
		delete(entry.str)
		delete_key(&ctx.texts, key)
	}
	staleGlyphs := make([dynamic]string, context.temp_allocator)
	for key, glyph in ctx.emojiTextures {
		if ctx.frame - glyph.lastUsedFrame > TEXT_CACHE_MAX_IDLE_FRAMES {
			append(&staleGlyphs, key)
		}
	}
	for key in staleGlyphs {
		glyph := ctx.emojiTextures[key]
		if glyph.texture != nil {
			SDL.DestroyTexture(glyph.texture)
		}
		ownedKey, _ := delete_key(&ctx.emojiTextures, key)
		delete(ownedKey)
	}
}

// Returns the caret position for byte offset in text, relative to the text origin.
caretRect :: proc(ctx: ^Context, text: Text, offset: int) -> Rect {
	sub: ttf.SubString
	if text.ptr != nil && ttf.GetTextSubString(text.ptr, c.int(offset), &sub) {
		x := f32(sub.rect.x)
		// A right-to-left cluster starts at its right edge.
		if ttf.Direction(sub.flags.direction) == .RTL {
			x += f32(sub.rect.w)
		}
		return Rect{x, f32(sub.rect.y), max(1, dp(ctx, 1)), f32(sub.rect.h)}
	}
	return Rect{0, 0, max(1, dp(ctx, 1)), lineHeight(ctx, text.font)}
}

// Returns the byte offset nearest to point p (relative to the text origin), choosing the
// side of the cluster under p that p is closer to.
textOffsetAtPoint :: proc(text: Text, p: Vec2) -> int {
	sub: ttf.SubString
	if text.ptr == nil || !ttf.GetTextSubStringForPoint(text.ptr, c.int(p.x), c.int(p.y), &sub) {
		return 0
	}
	offset := int(sub.offset)
	if sub.length > 0 && p.x > f32(sub.rect.x) + f32(sub.rect.w) / 2 {
		offset += int(sub.length)
	}
	if text.mayHaveEmoji {
		// Between the pictures of one sequence (writeStandIns) there is no place for a caret.
		start := prevGraphemeBoundary(text.str, offset + 1)
		end := nextGraphemeBoundary(text.str, start)
		if start < offset && offset < end {
			return offset - start < end - offset ? start : end
		}
	}
	return offset
}

// Fills the boxes covering bytes [lo, hi) of text as drawText draws it at origin.
fillTextRange :: proc(ctx: ^Context, text: Text, origin: Vec2, lo, hi: int, color: Color) {
	if text.ptr == nil || hi <= lo {
		return
	}
	count: c.int
	rects := ttf.GetTextSubStringsForRange(text.ptr, c.int(lo), c.int(hi - lo), &count)
	if rects == nil {
		return
	}
	defer SDL.free(rects)
	origin := wholePixel(origin)
	for index in 0 ..< count {
		sub := rects[index]
		width := f32(sub.rect.w)
		// Selected newlines have no width; show a sliver so the selection reads as continuous.
		if width == 0 {
			width = dp(ctx, 4)
		}
		fillRect(
			ctx,
			Rect{origin.x + f32(sub.rect.x), origin.y + f32(sub.rect.y), width, f32(sub.rect.h)},
			color,
		)
	}
}
