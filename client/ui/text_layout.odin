package ui

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import ttf "vendor:sdl3/ttf"

// Where the lines of a text end and what they are drawn with (#342). SDL3_ttf wraps texts too, but
// for every line it shapes all of the rest again, so a layout took time by the square of the
// length, and the text it makes takes some 200 bytes for each character, in view or not. So each
// paragraph is shaped here once, as one endless line. The places of its characters (TextPlace) are
// kept, lines are cut from them at any width, and SDL3_ttf has a text only for each line that is
// drawn or clicked at (lineText).
//
// Other people write these texts. What is kept is limited altogether, not for each of them:
// whatever is beyond is made again when it is needed.

// Of places and pieces, in bytes: some 250 messages of 4,000 letters. If a page has more, not even
// those of one frame stay, and every new width shapes all of it again: half a second a frame for
// 400 messages of 2,000 lines.
TEXT_LAYOUTS_MAX :: 16 * 1024 * 1024
// Of texts for lines, in bytes of what they say, of which each takes some 200. Lines that the last
// frame needed stay, however many. A window of 3840 by 2160 has room for 50,000 letters.
LINE_TEXTS_MAX :: 128 * 1024
// What a line of one letter takes, as such bytes.
@(private = "file")
LINE_TEXT_OVERHEAD :: 4

// A cluster, which no line end tears apart, on the endless line of its paragraph.
TextPlace :: struct {
	offset:      i32,
	left, right: i32, // In pixels; right is where the next one begins, or the ink's end
}

// A part of a line that goes in one direction. As long as there is no bidirectional text (#333),
// each line has one.
TextPiece :: struct {
	start, end: i32, // In bytes, without the spaces and the newline at a line's end
	line:       i32,
	x:          i32,
}

TextLayout :: struct {
	size:      Vec2, // As SDL3_ttf counts it: without an empty line after the last newline
	height:    f32, // With it
	lineSkip:  f32,
	rowHeight: f32, // Of the highest line, which may be more than the way to the next one
	shaped:    bool, // rowHeight, width and lineSkip are known
	width:     i32, // Unwrapped
	places:    []TextPlace, // Only of a text that wraps; nil: to be shaped again
	pieces:    []TextPiece, // nil: to be laid out again
	endCaret:  Rect, // caretRect's at the end, where it was asked for
	hasEnd:    bool,
}

// SDL3_ttf's text of one line, by what is drawn.
LineKey :: struct {
	font:      ^ttf.Font,
	script:    u32,
	direction: ttf.Direction,
	str:       string, // The text's own
}

LineText :: struct {
	text:          ^ttf.Text,
	lastUsedFrame: u64,
}

// Lays out a text: one that is new or was changed (layoutReset), whose lines have another width
// now, or are not kept any more.
@(private)
layoutText :: proc(ctx: ^Context, entry: ^TextEntry) {
	layout := &entry.layout
	if !layout.shaped || (entry.wrapW > 0 && layout.places == nil) {
		shapeText(ctx, entry)
	}
	layoutLines(ctx, entry)
	if ctx.textLayoutsSize <= TEXT_LAYOUTS_MAX {
		return
	}
	for _, other in ctx.texts {
		// One that was drawn is likely to be again.
		if other != entry && other.lastDrawnFrame + 1 < ctx.frame {
			layoutForget(ctx, &other.layout)
		}
	}
}

// The places and lines of a text go, its size stays.
@(private)
layoutForget :: proc(ctx: ^Context, layout: ^TextLayout) {
	ctx.textLayoutsSize -= layoutSize(layout^)
	delete(layout.places)
	delete(layout.pieces)
	layout.places = nil
	layout.pieces = nil
}

// For a text whose string or fonts are others now.
@(private)
layoutReset :: proc(ctx: ^Context, layout: ^TextLayout) {
	layoutForget(ctx, layout)
	layout^ = {}
}

@(private = "file")
layoutSize :: proc(layout: TextLayout) -> int {
	return len(layout.places) * size_of(TextPlace) + len(layout.pieces) * size_of(TextPiece)
}

// The pieces of a text that is about to be drawn or clicked at.
@(private)
textPieces :: proc(ctx: ^Context, entry: ^TextEntry) -> []TextPiece {
	entry.lastDrawnFrame = ctx.frame
	if entry.layout.pieces == nil {
		layoutText(ctx, entry)
	}
	return entry.layout.pieces
}

// The piece that a byte belongs to, a space at a line's end to the one before it.
@(private)
textPieceAt :: proc(ctx: ^Context, entry: ^TextEntry, offset: int) -> (index: int) {
	pieces := textPieces(ctx, entry)
	low, high := 0, len(pieces)
	for low + 1 < high {
		middle := (low + high) / 2
		if int(pieces[middle].start) <= offset {
			low = middle
		} else {
			high = middle
		}
	}
	return low
}

// Where the next piece begins: this one's bytes with those that are not drawn.
@(private)
textPieceNext :: proc(entry: ^TextEntry, index: int) -> int {
	pieces := entry.layout.pieces
	return index + 1 < len(pieces) ? int(pieces[index + 1].start) : len(entry.str)
}

// SDL3_ttf's text of a piece, nil where nothing is drawn.
@(private)
lineText :: proc(ctx: ^Context, entry: ^TextEntry, piece: TextPiece) -> ^ttf.Text {
	str := entry.laidOut[piece.start:piece.end]
	if len(str) == 0 || str[0] == 0 {
		return nil
	}
	key := LineKey{entry.leadFont, entry.script, entry.direction, str}
	if line, found := &ctx.lineTexts[key]; found {
		line.lastUsedFrame = ctx.frame
		return line.text
	}
	text := newText(ctx.engine, entry, str)
	if text == nil {
		return nil
	}
	key.str = string(text.text[:len(str)])
	ctx.lineTexts[key] = {text, ctx.frame}
	ctx.lineTextsSize += len(str) + LINE_TEXT_OVERHEAD
	return text
}

@(private)
evictLineTexts :: proc(ctx: ^Context, maxIdleFrames: u64) {
	maxIdle := ctx.lineTextsSize > LINE_TEXTS_MAX ? 1 : maxIdleFrames
	stale := make([dynamic]LineKey, context.temp_allocator)
	for key, line in ctx.lineTexts {
		if ctx.frame - line.lastUsedFrame > maxIdle {
			append(&stale, key)
		}
	}
	for key in stale {
		ctx.lineTextsSize -= len(key.str) + LINE_TEXT_OVERHEAD
		_, line := delete_key(&ctx.lineTexts, key)
		ttf.DestroyText(line.text) // And the key's string
	}
}

@(private)
clearLineTexts :: proc(ctx: ^Context) {
	for _, line in ctx.lineTexts {
		ttf.DestroyText(line.text)
	}
	clear(&ctx.lineTexts)
	ctx.lineTextsSize = 0
}

// SDL3_ttf's text of str, which is a part of the entry's laidOut. What may be behind it in the text
// (LAST_CHARACTER) does not belong to it, but is one cluster with the last letter in a font that
// has no space.
@(private = "file")
newText :: proc(engine: ^ttf.TextEngine, entry: ^TextEntry, str: string) -> ^ttf.Text {
	str := str
	// Of the last letter of a text SDL3_ttf 3.2 loses the marks that only a fallback has. So
	// another character goes behind it, one that does not show.
	LAST_CHARACTER :: "\u200b"
	if entry.systemFonts != {} && entry.direction == .LTR && str[len(str) - 1] >= 0x80 {
		last := str[prevGraphemeBoundary(str, len(str)):]
		if _, size := utf8.decode_rune_in_string(last); size < len(last) {
			str = strings.concatenate({str, LAST_CHARACTER}, context.temp_allocator)
		}
	}
	text := ttf.CreateText(engine, entry.leadFont, raw_data(str), uint(len(str)))
	if text != nil {
		_ = ttf.SetTextDirection(text, entry.direction)
		if entry.script != 0 {
			_ = ttf.SetTextScript(text, entry.script)
		}
	}
	return text
}

// Measures each paragraph, and finds the places of its characters where it is to be wrapped.
@(private = "file")
shapeText :: proc(ctx: ^Context, entry: ^TextEntry) {
	layout := &entry.layout
	str := entry.laidOut
	layout.shaped = true
	layout.lineSkip = f32(ttf.GetFontLineSkip(entry.leadFont))
	layout.rowHeight = layout.lineSkip
	layout.width = 0
	places: [dynamic]TextPlace
	end, next := paragraphEnd(str, 0)
	single := next > len(str)
	for start := 0; start <= len(str); start = next {
		end, next = paragraphEnd(str, start)
		// Without the spaces at the end of a line, but for one alone: a label ends in one where
		// something follows it.
		shown := single ? str[start:end] : trimLineEnd(str[start:end])
		if len(shown) == 0 || shown[0] == 0 {
			continue
		}
		text := newText(nil, entry, shown)
		if text == nil {
			continue
		}
		defer ttf.DestroyText(text)
		w, h: i32
		_ = ttf.GetTextSize(text, &w, &h)
		layout.width = max(layout.width, w)
		layout.rowHeight = max(layout.rowHeight, f32(h))
		if entry.wrapW > 0 {
			appendPlaces(&places, entry, text, start, len(shown))
		}
	}
	runtime.shrink(&places)
	layout.places = places[:]
	ctx.textLayoutsSize += len(places) * size_of(TextPlace)
}

// SDL3_ttf says where the ink of each cluster is. A line's width counts from pen to pen. All of it
// is in whole pixels, so a line may be drawn one pixel wider or narrower than it is taken for here.
@(private = "file")
appendPlaces :: proc(
	places: ^[dynamic]TextPlace,
	entry: ^TextEntry,
	text: ^ttf.Text,
	start, size: int,
) {
	data := text.internal
	first := len(places)
	reserve(places, first + int(data.num_clusters))
	for cluster in data.clusters[:data.num_clusters] {
		if cluster.length > 0 && int(cluster.offset) < size {
			rect := cluster.rect
			append(places, TextPlace{i32(start) + cluster.offset, rect.x, rect.x + rect.w})
		}
	}
	added := places[first:]
	if len(added) == 0 {
		return
	}
	if goesLeft(added) {
		for &place, index in added {
			place.left = min(place.left, index + 1 < len(added) ? added[index + 1].right : 0)
		}
		return
	}
	for &place in added {
		char, _ := utf8.decode_rune_in_string(entry.laidOut[place.offset:])
		minX, maxX: i32
		if ttf.GetGlyphMetrics(entry.leadFont, u32(char), &minX, &maxX, nil, nil, nil) &&
		   maxX > minX {
			place.left -= minX
		}
	}
	for &place, index in added {
		next := index + 1 < len(added) ? added[index + 1].left : data.w
		place.right = max(place.right, next)
	}
}

@(private = "file")
goesLeft :: proc(places: []TextPlace) -> bool {
	return places[len(places) - 1].left < places[0].left
}

// Cuts the paragraphs into lines, and says how large the text is with them.
@(private = "file")
layoutLines :: proc(ctx: ^Context, entry: ^TextEntry) {
	layout := &entry.layout
	str := entry.laidOut
	ctx.textLayoutsSize -= len(layout.pieces) * size_of(TextPiece)
	delete(layout.pieces)
	layout.hasEnd = false
	pieces: [dynamic]TextPiece
	places := layout.places
	next: int
	for start := 0; start <= len(str); start = next {
		end: int
		end, next = paragraphEnd(str, start)
		count := 0
		for count < len(places) && int(places[count].offset) < end {
			count += 1
		}
		paragraph := places[:count]
		places = places[count:]
		from := start
		for {
			fitting := lineFits(paragraph, str[:end], entry.wrapW)
			to := fitting < len(paragraph) ? int(paragraph[fitting].offset) : end
			shown := trimLineEnd(str[from:to])
			append(&pieces, TextPiece{i32(from), i32(from + len(shown)), i32(len(pieces)), 0})
			paragraph = paragraph[fitting:]
			from = to
			if len(paragraph) == 0 {
				break
			}
		}
	}
	runtime.shrink(&pieces)
	layout.pieces = pieces[:]
	ctx.textLayoutsSize += len(pieces) * size_of(TextPiece)

	lines := len(pieces)
	line := lineHeight(ctx, entry.font)
	layout.size = {}
	layout.height = line
	if len(str) == 0 || (lines == 1 && layout.width == 0) {
		return
	}
	bottom := f32(lines - 1) * layout.lineSkip + f32(ttf.GetFontHeight(entry.leadFont))
	if lines > 1 && int(pieces[lines - 1].start) == len(str) {
		lines -= 1
	}
	width := max(layout.width, 1)
	if entry.wrapW > 0 {
		width = lines > 1 ? entry.wrapW : min(width, entry.wrapW)
	}
	layout.size = {f32(width), layout.rowHeight + f32(lines - 1) * layout.lineSkip}
	layout.height = max(layout.size.y, bottom, line)
}

// How many of the clusters go on a line of this width (0: any) that begins with the first, in a
// paragraph that ends where str does: up to the last space where the next word does not fit, else
// as many as fit, at least one. Spaces at the end need not fit, since they are not drawn.
@(private = "file")
lineFits :: proc(places: []TextPlace, str: string, wrapW: i32) -> int {
	if len(places) == 0 || wrapW <= 0 {
		return len(places)
	}
	left := goesLeft(places)
	first := places[0]
	afterSpace := 0
	for place, index in places {
		next := index + 1 < len(places) ? int(places[index + 1].offset) : len(str)
		if trimLineEnd(str[place.offset:next]) == "" { // A space with an accent is none.
			afterSpace = index + 1
			continue
		}
		width := left ? first.right - place.left : place.right - first.left
		if width > wrapW && index > 0 {
			return afterSpace > 0 ? afterSpace : index
		}
	}
	return len(places)
}

// Where the paragraph that begins at start ends, and where the next one begins: behind the text if
// there is none.
@(private = "file")
paragraphEnd :: proc(str: string, start: int) -> (end, next: int) {
	at := strings.index_any(str[start:], "\r\n")
	if at < 0 {
		return len(str), len(str) + 1
	}
	end = start + at
	return end, end + (strings.has_prefix(str[end:], "\r\n") ? 2 : 1)
}

@(private = "file")
trimLineEnd :: proc(str: string) -> string {
	end := len(str)
	for end > 0 && isLineSpace(str[end - 1]) {
		end -= 1
	}
	return str[:end]
}

@(private = "file")
isLineSpace :: proc(char: u8) -> bool {
	return char == ' ' || char == '\t'
}
