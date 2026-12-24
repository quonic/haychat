package ui

import "core:c"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import "../../common"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

// Cached texts. Shaping is the expensive part of drawing one, so a text stays laid out
// (text_layout.odin) for as long as its widget keeps asking for it.

TEXT_CACHE_MAX_IDLE_FRAMES :: 300
TEXT_CACHE_MAX_ENTRIES :: 4096

TextEntry :: struct {
	str:             string, // Owned
	laidOut:         string, // What SDL3_ttf gets for it: str, or with stand-ins, then owned
	font:            FontID,
	wrapW:           i32,
	direction:       ttf.Direction,
	mayHaveEmoji:    bool,
	layout:          TextLayout,
	lastUsedFrame:   u64,
	lastDrawnFrame:  u64, // Or clicked at
	// system_fonts.odin:
	leadFont:        ^ttf.Font, // The first of those it is drawn with
	script:          u32, // 0: SDL3_ttf's guess
	standInWidth:    i32, // With leadFont
	systemFonts:     SystemFontSet, // The ones it is drawn with
	missesFonts:     bool, // Characters that a font may still be found for
	fontsGeneration: u32, // SystemFonts.generation when the two were found out
}

EmojiTexture :: struct {
	texture:       ^SDL.Texture,
	w, h:          f32,
	lastUsedFrame: u64,
}

// A laid out text for the current frame. str is borrowed from the cache entry.
Text :: struct {
	entry: ^TextEntry, // nil: none
	str:   string,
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

// Returns a laid out text. key identifies the widget part that owns the text, so a
// changing string updates one entry instead of creating a new one per edit. A key of 0 uses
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
	entry := ctx.texts[key]
	changed := entry == nil || entry.font != font || entry.str != str
	if entry == nil {
		entry = new(TextEntry)
		ctx.texts[key] = entry
	}
	entry.lastUsedFrame = ctx.frame
	widthChanged := entry.wrapW != wrap
	entry.wrapW = wrap
	if changed {
		entry.font = font
		textFree(entry)
		entry.str = strings.clone(str)
		entry.laidOut = entry.str
		entry.mayHaveEmoji = mayHaveEmoji(ctx, font, str)
		entry.direction = textDirection(str)
	}
	if changed || systemFontsStale(ctx, entry) {
		before := entry.systemFonts
		systemFontsScan(ctx, entry)
		// Fonts that came or went do not concern a text without any of them.
		changed ||= before + entry.systemFonts != {}
	}
	if changed {
		textSetLaidOut(ctx, entry)
		layoutReset(ctx, &entry.layout)
	}
	if changed || widthChanged {
		layoutText(ctx, entry)
	}
	systemFontsUse(ctx, entry.systemFonts)
	return Text{entry, entry.str}
}

@(private = "file")
textSetLaidOut :: proc(ctx: ^Context, entry: ^TextEntry) {
	if raw_data(entry.laidOut) != raw_data(entry.str) {
		delete(entry.laidOut)
	}
	entry.laidOut = entry.str
	if entry.mayHaveEmoji && entry.standInWidth > 0 {
		laidOut := textLaidOut(ctx, entry.font, entry.str)
		if raw_data(laidOut) != raw_data(entry.str) {
			entry.laidOut = strings.clone(laidOut)
		}
	}
}

@(private = "file")
textFree :: proc(entry: ^TextEntry) {
	if raw_data(entry.laidOut) != raw_data(entry.str) {
		delete(entry.laidOut)
	}
	delete(entry.str)
	entry.str = ""
	entry.laidOut = ""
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
	return text.entry != nil ? text.entry.layout.size : {}
}

// Height of laid out text, counting a trailing empty line (after a final newline) that
// textSize leaves out. Empty text still occupies one line.
textHeight :: proc(ctx: ^Context, text: Text) -> f32 {
	return text.entry != nil ? text.entry.layout.height : lineHeight(ctx)
}

// The start of str that fits in width with an ellipsis after it, cut between graphemes. In the
// temp allocator.
textFitted :: proc(ctx: ^Context, font: FontID, str: string, width: f32) -> string {
	ELLIPSIS :: "…"
	room := width - textSize(textGet(ctx, 0, font, ELLIPSIS)).x
	whole := textGet(ctx, 0, font, str)
	fitted: c.size_t
	if room > 0 {
		_ = ttf.MeasureString(
			whole.entry.leadFont,
			ttfString(whole.entry.laidOut),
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
	entry := text.entry
	if entry == nil {
		return
	}
	pos := wholePixel(pos)
	clip := currentClip(ctx)
	for piece in textPieces(ctx, entry) {
		at := pos + piecePlace(entry, piece)
		if at.y + entry.layout.rowHeight < clip.y {
			continue
		}
		if at.y > clip.y + clip.h {
			break
		}
		line := lineText(ctx, entry, piece)
		if line == nil {
			continue
		}
		if entry.mayHaveEmoji {
			drawColorGlyphs(ctx, entry, piece, line, at) // Before the marks on them
		}
		_ = ttf.SetTextColor(line, color.r, color.g, color.b, color.a)
		_ = ttf.DrawRendererText(line, at.x, at.y)
	}
}

@(private = "file")
piecePlace :: proc(entry: ^TextEntry, piece: TextPiece) -> Vec2 {
	return {f32(piece.x), f32(piece.line) * entry.layout.lineSkip}
}

// SDL3_ttf 3.2's renderer text engine lays out color glyphs (emoji) but emits no draw
// operation for them, so they render as blank space. Emoji with no glyph operation, and those
// with a stand-in, whose operations are those of the marks on it, are rendered here through the
// surface renderer, which does support color glyphs. If a later SDL3_ttf draws them itself, there
// are no stand-ins (standInWidth), every cluster has an operation and this does nothing.
@(private = "file")
drawColorGlyphs :: proc(
	ctx: ^Context,
	entry: ^TextEntry,
	piece: TextPiece,
	line: ^ttf.Text,
	at: Vec2,
) {
	if !ttf.UpdateText(line) {
		return
	}
	data := line.internal
	str := entry.str[piece.start:piece.end]
	laidOut := entry.laidOut[piece.start:piece.end]
	drawn := make([]bool, len(str), context.temp_allocator) // At which bytes SDL3_ttf draws
	for &op in data.ops[:data.num_ops] {
		if op.cmd == .COPY && int(op.copy.text_offset) < len(drawn) {
			drawn[op.copy.text_offset] = true
		}
	}
	for cluster in data.clusters[:data.num_clusters] {
		offset := int(cluster.offset)
		// The last one may go on behind the line (newText).
		length := min(int(cluster.length), len(str) - offset)
		if length <= 0 || cluster.rect.w <= 0 {
			continue
		}
		width := f32(cluster.rect.w)
		standIn := entry.standInWidth > 0 ? standInSize(laidOut[offset:]) : 0
		if standIn > 0 {
			length = standIn // Without the marks on it
			width = f32(entry.standInWidth)
		} else {
			r, _ := utf8.decode_rune_in_string(laidOut[offset:])
			if drawn[offset] || !isEmoji(ctx, entry.font, r) {
				continue
			}
		}
		glyph := emojiTexture(ctx, entry.font, str[offset:offset + length])
		if glyph == nil || glyph.texture == nil {
			continue
		}
		rect := cluster.rect
		room := Vec2{width, f32(rect.h)} - {glyph.w, glyph.h}
		corner := wholePixel(at + {f32(rect.x), f32(rect.y)} + room / 2)
		target := SDL.FRect{corner.x, corner.y, glyph.w, glyph.h}
		_ = SDL.RenderTexture(ctx.renderer, glyph.texture, nil, &target)
	}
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

@(private = "file")
textDestroy :: proc(ctx: ^Context, entry: ^TextEntry) {
	layoutForget(ctx, &entry.layout)
	textFree(entry)
	free(entry)
}

clearTextCaches :: proc(ctx: ^Context) {
	for _, entry in ctx.texts {
		textDestroy(ctx, entry)
	}
	clear(&ctx.texts)
	clearLineTexts(ctx)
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
		_, entry := delete_key(&ctx.texts, key)
		textDestroy(ctx, entry)
	}
	evictLineTexts(ctx, TEXT_CACHE_MAX_IDLE_FRAMES)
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

// SDL3_ttf's box of a cluster of a piece, or at its end. The piece may be empty.
@(private = "file")
pieceBox :: proc(
	ctx: ^Context,
	entry: ^TextEntry,
	piece: TextPiece,
	offset: i32,
) -> (
	box: Rect,
	toLeft: bool,
) {
	sub: ttf.SubString
	line := lineText(ctx, entry, piece)
	// Not by what lineText may have put behind the last letter, but by that.
	atEnd := entry.direction == .LTR && offset > 0 && piece.start + offset == piece.end
	at := atEnd ? offset - 1 : offset
	if line == nil || !ttf.GetTextSubString(line, at, &sub) || sub.rect.h == 0 {
		sub.rect.h = ttf.GetFontHeight(entry.leadFont)
	}
	if atEnd {
		sub.rect.x += sub.rect.w
		sub.rect.w = 0
	}
	return toRect(sub.rect, piecePlace(entry, piece)), ttf.Direction(sub.flags.direction) == .RTL
}

// Returns the caret position for byte offset in text, relative to the text origin.
caretRect :: proc(ctx: ^Context, text: Text, offset: int) -> Rect {
	entry := text.entry
	if entry == nil {
		return Rect{0, 0, max(1, dp(ctx, 1)), lineHeight(ctx)}
	}
	atEnd := offset >= len(entry.str)
	if atEnd && entry.layout.hasEnd {
		return entry.layout.endCaret
	}
	piece := textPieces(ctx, entry)[textPieceAt(ctx, entry, offset)]
	// Behind the spaces at a line's end it stands before them, and so inside of the field.
	box, toLeft := pieceBox(ctx, entry, piece, min(i32(offset), piece.end) - piece.start)
	if toLeft {
		box.x += box.w // A right-to-left cluster starts at its right edge.
	}
	box.w = max(1, dp(ctx, 1))
	if atEnd {
		entry.layout.endCaret = box
		entry.layout.hasEnd = true
	}
	return box
}

// Returns the byte offset nearest to point p (relative to the text origin), choosing the
// side of the cluster under p that p is closer to.
textOffsetAtPoint :: proc(ctx: ^Context, text: Text, p: Vec2) -> int {
	entry := text.entry
	if entry == nil {
		return 0
	}
	pieces := textPieces(ctx, entry)
	index := clamp(int(math.floor(p.y / entry.layout.lineSkip)), 0, len(pieces) - 1)
	offset := pieceOffsetAtPoint(ctx, entry, index, p.x)
	if entry.mayHaveEmoji {
		// Between the pictures of one sequence (writeStandIns) there is no place for a caret.
		start := prevGraphemeBoundary(text.str, offset + 1)
		end := nextGraphemeBoundary(text.str, start)
		if start < offset && offset < end {
			return offset - start < end - offset ? start : end
		}
	}
	return offset
}

@(private = "file")
pieceOffsetAtPoint :: proc(ctx: ^Context, entry: ^TextEntry, index: int, x: f32) -> int {
	piece := entry.layout.pieces[index]
	line := lineText(ctx, entry, piece)
	if line == nil {
		return x > 0 ? textPieceNext(entry, index) : int(piece.start)
	}
	sub: ttf.SubString
	x := x - f32(piece.x)
	middle := ttf.GetFontHeight(entry.leadFont) / 2
	if !ttf.GetTextSubStringForPoint(line, i32(x), middle, &sub) {
		return int(piece.start)
	}
	offset := min(int(piece.start + sub.offset), int(piece.end)) // Not behind the line (newText)
	if x <= f32(sub.rect.x) + f32(sub.rect.w) / 2 {
		return offset
	}
	// Beside a line is behind the space or newline at its end.
	atEnd := offset == int(piece.end)
	return atEnd ? textPieceNext(entry, index) : min(offset + int(sub.length), int(piece.end))
}

// The bytes of the line that offset is on, up to where the next one begins.
textLineAt :: proc(ctx: ^Context, text: Text, offset: int) -> (lo, hi: int) {
	if text.entry == nil {
		return 0, 0
	}
	index := textPieceAt(ctx, text.entry, offset)
	return int(text.entry.layout.pieces[index].start), textPieceNext(text.entry, index)
}

// Fills the boxes covering bytes [lo, hi) of text as drawText draws it at origin.
fillTextRange :: proc(ctx: ^Context, text: Text, origin: Vec2, lo, hi: int, color: Color) {
	entry := text.entry
	if entry == nil || hi <= lo {
		return
	}
	origin := wholePixel(origin)
	clip := currentClip(ctx)
	pieces := textPieces(ctx, entry)
	for index in textPieceAt(ctx, entry, lo) ..< len(pieces) {
		top := origin.y + piecePlace(entry, pieces[index]).y
		if int(pieces[index].start) >= hi || top > clip.y + clip.h {
			break
		}
		if top + entry.layout.rowHeight >= clip.y {
			box := pieceRangeBox(ctx, entry, pieces[index], lo, hi)
			fillRect(ctx, {origin.x + box.x, origin.y + box.y, box.w, box.h}, color)
		}
	}
}

// The box around those of bytes [lo, hi) that are in a piece.
@(private)
pieceRangeBox :: proc(ctx: ^Context, entry: ^TextEntry, piece: TextPiece, lo, hi: int) -> Rect {
	from := max(i32(lo), piece.start) - piece.start
	to := min(i32(hi), piece.end) - piece.start
	box: Rect
	if from < to {
		if line := lineText(ctx, entry, piece); line != nil {
			count: i32
			boxes := ttf.GetTextSubStringsForRange(line, from, to - from, &count)
			if boxes != nil && count > 0 {
				box = toRect(boxes[0].rect, piecePlace(entry, piece))
			}
			SDL.free(boxes)
		}
	}
	if box.w == 0 {
		// A selected newline, or space at a line's end, has no width: a sliver makes the
		// selection read as continuous, inside of the text's width.
		box, _ = pieceBox(ctx, entry, piece, max(from, to))
		box.w = dp(ctx, 4)
		if entry.wrapW > 0 {
			box.x = max(0, min(box.x, f32(entry.wrapW) - box.w))
		}
	}
	return box
}

@(private = "file")
toRect :: proc(rect: SDL.Rect, at: Vec2) -> Rect {
	return {at.x + f32(rect.x), at.y + f32(rect.y), f32(rect.w), f32(rect.h)}
}
