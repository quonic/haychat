package ui

import "core:c"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "../../common"
import "../bidi"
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
	fillsWidth:      bool, // Its paragraphs from right to left end at wrapW
	bothWays:        bool, // It has letters from right to left (bidi.hasRightToLeft)
	mayHaveEmoji:    bool,
	isSecret:        bool, // TextKind.Secret
	layout:          TextLayout,
	lastUsedFrame:   u64,
	lastDrawnFrame:  u64, // Or clicked at
	// system_fonts.odin:
	leadFont:        ^ttf.Font, // The first of those it is drawn with
	script:          u32, // 0: SDL3_ttf's guess
	standInWidth:    i32, // With leadFont and rightFont
	rightFont:       ^ttf.Font, // As leadFont, for its pieces from right to left
	// Of its lines, and from their top to their baseline: the embedded font's, whatever they are
	// drawn with (levelLine)
	height, ascent:  i32,
	ownAscents:      bool, // SystemFonts.ownAscents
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
	// A passphrase that has to be read, exactly as it is. The first frame that does not draw it
	// wipes it from the caches (evictTextCaches).
	Secret,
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
//
// A paragraph whose first letter is one from right to left ends at the right: at that of the text's
// longest line, or with fillsWidth, as in a field, at wrapW.
textGet :: proc(
	ctx: ^Context,
	key: u64,
	font: FontID,
	str: string,
	wrapW: f32 = 0,
	kind := TextKind.Sentence,
	fillsWidth := false,
) -> Text {
	wrap := wrapW > 0 ? i32(wrapW) : 0
	key, str := key, str
	if key == 0 {
		if kind == .Sentence || kind == .Lines {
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
	entry.isSecret = kind == .Secret
	widthChanged := entry.wrapW != wrap || entry.fillsWidth != fillsWidth
	entry.wrapW = wrap
	entry.fillsWidth = fillsWidth
	if changed {
		entry.font = font
		textFree(entry)
		entry.str = strings.clone(str)
		entry.laidOut = entry.str
		entry.mayHaveEmoji = mayHaveEmoji(ctx, font, str)
		entry.bothWays = bidi.hasRightToLeft(str)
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

// A text may be a message or a passphrase, so nothing of it stays in the freed memory.
@(private = "file")
textFree :: proc(entry: ^TextEntry) {
	if raw_data(entry.laidOut) != raw_data(entry.str) {
		mem.zero_explicit(raw_data(entry.laidOut), len(entry.laidOut))
		delete(entry.laidOut)
	}
	mem.zero_explicit(raw_data(entry.str), len(entry.str))
	delete(entry.str)
	entry.str = ""
	entry.laidOut = ""
}

// SDL3_ttf keeps the last strings that it laid out with a font, eight in 3.2, and has no call that
// drops them. So others take their places: as long as the secret, and two more than there are
// places, so that they also take the memory that it had.
@(private = "file")
fontForget :: proc(font: ^ttf.Font, length: int) {
	if length == 0 {
		return
	}
	str := make([]u8, length, context.temp_allocator)
	for digit in u8('0') ..= u8('9') {
		mem.set(raw_data(str), digit, length)
		width, height: i32
		_ = ttf.GetStringSize(font, raw_data(str), uint(length), &width, &height)
	}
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
	if whole.entry.bothWays {
		fitted = len(whole.str)
		_ = textPieces(ctx, whole.entry)
		for place in whole.entry.layout.places {
			if f32(place.to) > room {
				fitted = c.size_t(place.offset)
				break
			}
		}
	} else if room > 0 {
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
		if entry.bothWays {
			at.y -= lineAbove(line)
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
	return {f32(piece.x), entry.layout.top + f32(piece.line) * entry.layout.lineSkip}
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
		if ctx.frame - entry.lastUsedFrame > (entry.isSecret ? 0 : maxIdle) {
			append(&staleTexts, key)
		}
	}
	for key in staleTexts {
		_, entry := delete_key(&ctx.texts, key)
		if entry.isSecret {
			fontForget(ctx.fonts[entry.font], len(entry.str))
		}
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

// SDL3_ttf's box of a cluster of a line that goes only from left to right, or at its end. The line
// may be empty.
@(private = "file")
pieceBox :: proc(ctx: ^Context, entry: ^TextEntry, piece: TextPiece, offset: i32) -> Rect {
	sub: ttf.SubString
	line := lineText(ctx, entry, piece)
	// Not by what lineText may have put behind the last letter, but by that.
	atEnd := offset > 0 && piece.start + offset == piece.end
	at := atEnd ? offset - 1 : offset
	if line == nil || !ttf.GetTextSubString(line, at, &sub) || sub.rect.h == 0 {
		sub.rect.h = entry.height
	}
	if atEnd {
		sub.rect.x += sub.rect.w
		sub.rect.w = 0
	}
	return toRect(sub.rect, piecePlace(entry, piece))
}

// Of a text that goes both ways: where the character at a byte of a piece begins the way it is
// read, or where the piece ends. All pieces of a line are as high as the line.
@(private = "file")
pieceEdge :: proc(entry: ^TextEntry, piece: TextPiece, offset: i32) -> f32 {
	x: i32 // From where the piece begins the way it is read
	if places := piecePlaces(entry, piece); offset >= piece.end {
		x = piece.width
	} else if index := textPlaceFrom(places, offset + 1) - 1; index > 0 {
		// The places in a cut word may take more than it does (cutWidth).
		x = min(places[index].from - places[0].from, piece.width)
	}
	return f32(goesLeft(piece) ? piece.x + piece.width - x : piece.x + x)
}

@(private = "file")
pieceEdgeBox :: proc(entry: ^TextEntry, piece: TextPiece, x, width: f32) -> Rect {
	y := piecePlace(entry, piece).y
	return {x, y, width, f32(entry.height)}
}

// Returns the caret position for byte offset in text, relative to the text origin. Between two
// letters of other directions it stands where the second one begins, on a line's end behind the
// last one: there is one caret, and it says where the next letter goes only in one of the two.
// Where a wrapped line ends and the next one begins at the same byte, it is at the next one's
// begin, or with atLineEnd (textOffsetAtPoint, textLineAt) at the first one's end.
caretRect :: proc(ctx: ^Context, text: Text, offset: int, atLineEnd := false) -> Rect {
	entry := text.entry
	if entry == nil {
		return Rect{0, 0, max(1, dp(ctx, 1)), lineHeight(ctx)}
	}
	atEnd := offset >= len(entry.str)
	if atEnd && entry.layout.hasEnd {
		return entry.layout.endCaret
	}
	index := textPieceAt(ctx, entry, offset, atLineEnd)
	piece := entry.layout.pieces[index]
	// Behind the spaces at a line's end it stands before them, and so inside of the field.
	at := min(i32(offset), piece.end)
	width := max(1, dp(ctx, 1))
	box: Rect
	if entry.bothWays {
		box = pieceEdgeBox(entry, piece, pieceEdge(entry, piece, at), width)
		if entry.wrapW > 0 {
			box.x = max(0, min(box.x, f32(entry.wrapW) - width)) // Nor behind the right edge
		}
	} else {
		box = pieceBox(ctx, entry, piece, at - piece.start)
		box.w = width
	}
	if atEnd {
		entry.layout.endCaret = box
		entry.layout.hasEnd = true
	}
	return box
}

// The caret's box behind the text's last line, at its right end also where that is not the end of
// the text: what follows the text goes there.
textLastLineEnd :: proc(ctx: ^Context, text: Text) -> Rect {
	box := caretRect(ctx, text, len(text.str))
	if text.entry != nil && text.entry.bothWays {
		box.x = text.entry.layout.lastRight
	}
	return box
}

// Returns the byte offset nearest to point p (relative to the text origin), choosing the
// side of the cluster under p that p is closer to. atLineEnd says that the next line begins there
// too, and that p is at the end of the one before it.
textOffsetAtPoint :: proc(
	ctx: ^Context,
	text: Text,
	p: Vec2,
) -> (
	offset: int,
	atLineEnd: bool,
) #optional_ok {
	entry := text.entry
	if entry == nil {
		return 0, false
	}
	pieces := textPieces(ctx, entry)
	lines := int(pieces[len(pieces) - 1].line) + 1
	y := p.y - entry.layout.top
	line := clamp(int(math.floor(y / entry.layout.lineSkip)), 0, lines - 1)
	last := line // Its last piece
	if entry.bothWays {
		first := textLineFirst(pieces, line)
		_, last = textLinePieces(pieces, first)
		last -= 1
		offset = lineOffsetAtPoint(entry, first, p.x)
	} else {
		offset = pieceOffsetAtPoint(ctx, entry, line, p.x)
	}
	if entry.mayHaveEmoji {
		// Between the pictures of one sequence (writeStandIns) there is no place for a caret.
		start := prevGraphemeBoundary(text.str, offset + 1)
		end := nextGraphemeBoundary(text.str, start)
		if start < offset && offset < end {
			offset = offset - start < end - offset ? start : end
		}
	}
	end, wraps := textLineEnd(entry, last)
	return offset, wraps && offset == end
}

@(private = "file")
pieceOffsetAtPoint :: proc(ctx: ^Context, entry: ^TextEntry, index: int, x: f32) -> int {
	piece := entry.layout.pieces[index]
	line := lineText(ctx, entry, piece)
	end, _ := textLineEnd(entry, index)
	if line == nil {
		return x > 0 ? end : int(piece.start)
	}
	sub: ttf.SubString
	x := x - f32(piece.x)
	middle := entry.height / 2
	if !ttf.GetTextSubStringForPoint(line, i32(x), middle, &sub) {
		return int(piece.start)
	}
	offset := min(int(piece.start + sub.offset), int(piece.end)) // Not behind the line (newText)
	if x <= f32(sub.rect.x) + f32(sub.rect.w) / 2 {
		return offset
	}
	// Beside a line is behind the spaces at its end.
	return offset == int(piece.end) ? end : min(offset + int(sub.length), int(piece.end))
}

// As pieceOffsetAtPoint, on the line of a text that goes both ways whose first piece this is.
@(private = "file")
lineOffsetAtPoint :: proc(entry: ^TextEntry, index: int, x: f32) -> int {
	pieces := entry.layout.pieces
	first, end := textLinePieces(pieces, index)
	left, right := pieces[first].x, pieces[first].x
	for piece in pieces[first:end] {
		left = min(left, piece.x)
		right = max(right, piece.x + piece.width)
	}
	if x < f32(left) || x >= f32(right) {
		// Beside a line is before it or behind it, by the paragraph's direction.
		if (x < f32(left)) == (pieces[first].base & 1 == 0) {
			return int(pieces[first].start)
		}
		lineEnd, _ := textLineEnd(entry, end - 1)
		return lineEnd
	}
	for piece in pieces[first:end] {
		at := x - f32(piece.x)
		if at < 0 || at >= f32(piece.width) {
			continue
		}
		if goesLeft(piece) {
			at = f32(piece.width) - at
		}
		places := piecePlaces(entry, piece)
		for place, number in places {
			end, next := piece.width, piece.end
			if number + 1 < len(places) {
				end, next = places[number + 1].from - places[0].from, places[number + 1].offset
			}
			if at < f32(end) {
				middle := f32(place.from - places[0].from + end) / 2
				return int(at < middle ? place.offset : next)
			}
		}
		return int(piece.end)
	}
	return int(pieces[first].start)
}

// The bytes of the line that offset is on, without a newline at its end, and whether it wraps: then
// the next line begins at hi too. atLineEnd is as in caretRect.
textLineAt :: proc(
	ctx: ^Context,
	text: Text,
	offset: int,
	atLineEnd := false,
) -> (
	lo, hi: int,
	wraps: bool,
) {
	if text.entry == nil {
		return
	}
	index := textPieceAt(ctx, text.entry, offset, atLineEnd)
	pieces := text.entry.layout.pieces
	first, end := textLinePieces(pieces, index)
	hi, wraps = textLineEnd(text.entry, end - 1)
	return int(pieces[first].start), hi, wraps
}

// Whether the paragraph that offset is in reads from right to left.
textGoesLeftAt :: proc(ctx: ^Context, text: Text, offset: int) -> bool {
	if text.entry == nil || !text.entry.bothWays {
		return false
	}
	index := textPieceAt(ctx, text.entry, offset)
	return text.entry.layout.pieces[index].base & 1 != 0
}

// Fills the boxes covering bytes [lo, hi) of text as drawText draws it at origin, or with a
// thickness only so much of them at the bottom, as a line under the text.
fillTextRange :: proc(
	ctx: ^Context,
	text: Text,
	origin: Vec2,
	lo, hi: int,
	color: Color,
	thickness: f32 = 0,
) {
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
			if thickness > 0 {
				box = {box.x, box.y + box.h - thickness, box.w, thickness}
			} else if pieces[index].line < pieces[len(pieces) - 1].line {
				box.h = max(box.h, entry.layout.lineSkip) // Up to the next line
			}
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
	if entry.bothWays {
		x := pieceEdge(entry, piece, piece.start + from)
		if from < to {
			other := pieceEdge(entry, piece, piece.start + to)
			return pieceEdgeBox(entry, piece, min(x, other), abs(other - x))
		}
		// See below. Only a line's last piece has something behind it that is not drawn.
		width := dp(ctx, 4)
		x -= goesLeft(piece) ? width : 0
		if entry.wrapW > 0 {
			x = min(x, f32(entry.wrapW) - width)
		}
		return pieceEdgeBox(entry, piece, max(x, 0), width)
	}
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
		box = pieceBox(ctx, entry, piece, max(from, to))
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
