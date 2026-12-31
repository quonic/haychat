package ui

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "../bidi"
import ttf "vendor:sdl3/ttf"

// Where the lines of a text end and what they are drawn with (#342). SDL3_ttf wraps texts too, but
// for every line it shapes all of the rest again, so a layout took time by the square of the
// length, and the text it makes takes some 200 bytes for each character, in view or not. So each
// paragraph is shaped here once, as one endless line. The places of its characters (TextPlace) are
// kept, lines are cut from them at any width, and SDL3_ttf has a text only for each line that is
// drawn or clicked at (lineText).
//
// A text with letters from right to left (#333) goes in both directions. Each of its paragraphs is
// split into runs of one direction (client/bidi), which are shaped one by one. Places are counted
// the way a run is read, so that lines are cut from them as from any others. Then the parts of a
// line are put beside each other in the order in which they are seen: a line has several pieces.
// All other texts have one piece for each line and nothing of this.
//
// Other people write these texts. What is kept is limited altogether, not for each of them:
// whatever is beyond is made again when it is needed.

// Of places and pieces, in bytes: some 250 messages of 4,000 letters, or 80 of those that need the
// most of it, with a piece for each letter (testTextBench). If a page has more, not even those of
// one frame stay, and every new width shapes all of it again: half a second a frame for 400
// messages of 2,000 lines.
TEXT_LAYOUTS_MAX :: 16 * 1024 * 1024
// Of texts for lines, in bytes of what they say, of which each takes some 200. Lines that the last
// frame needed stay, however many. A window of 3840 by 2160 has room for 50,000 letters.
LINE_TEXTS_MAX :: 128 * 1024
// How often a line with a cut word is laid out again with fewer letters because it is too wide.
@(private = "file")
CUT_TRIES_MAX :: 4
// What a line of one letter takes, as such bytes.
@(private = "file")
LINE_TEXT_OVERHEAD :: 4

// A cluster, which no line end tears apart, on the endless line of its paragraph.
TextPlace :: struct {
	offset:   i32,
	// In pixels from the paragraph's begin, as it is read; to is where the next one begins, or the
	// ink's end
	from, to: i32,
}

// A part of a paragraph that goes in one direction. The runs of a paragraph are all of it.
TextRun :: struct {
	start, end: i32, // In bytes
	using way:  TextWay,
}

TextWay :: struct {
	level: u8, // Of client/bidi. Odd: from right to left
	base:  u8, // The paragraph's
	// Only the spaces before or behind a run from right to left. SDL3_ttf 3.2 would draw them on
	// the wrong side, so it gets the run without them.
	blank: bool,
}

// A part of a line that goes in one direction. They are in the order of the text: x says which one
// is further to the left. The first one to begin on a line begins the line.
TextPiece :: struct {
	start, end: i32, // In bytes, without the spaces and the newline at a line's end
	line:       i32,
	x:          i32,
	width:      i32, // Only of a text that goes both ways
	using way:  TextWay,
}

TextLayout :: struct {
	size:      Vec2, // As SDL3_ttf counts it: without an empty line after the last newline
	height:    f32, // With it
	lineSkip:  f32,
	rowHeight: f32, // Of the highest line, which may be more than the way to the next one
	// Room above the first line for marks that are higher than its letters, only of a text that
	// goes both ways. In others SDL3_ttf puts such a line further down by itself, but here the
	// pieces of a line have to stay beside each other. No text draws over what is above it.
	top:       f32,
	shaped:    bool, // rowHeight, top, width and lineSkip are known
	placed:    bool, // So are runs and places, which may be none: a NUL is not shaped
	width:     i32, // Unwrapped
	runs:      []TextRun, // Only of a text that goes both ways
	places:    []TextPlace, // Only of such a text and of one that wraps
	pieces:    []TextPiece, // nil: to be laid out again
	endCaret:  Rect, // caretRect's at the end, where it was asked for
	hasEnd:    bool,
	lastRight: f32, // Where the last line ends on the right, of a text that goes both ways
}

// How SDL3_ttf draws a piece.
LineStyle :: struct {
	font:      ^ttf.Font,
	script:    u32, // 0: its guess
	direction: ttf.Direction,
}

// SDL3_ttf's text of one piece, by what is drawn.
LineKey :: struct {
	using style: LineStyle,
	str:         string, // The text's own
}

LineText :: struct {
	text:          ^ttf.Text,
	lastUsedFrame: u64,
	isSecret:      bool, // TextKind.Secret
}

// Lays out a text: one that is new or was changed (layoutReset), whose lines have another width
// now, or are not kept any more.
@(private)
layoutText :: proc(ctx: ^Context, entry: ^TextEntry) {
	layout := &entry.layout
	if !layout.shaped || ((entry.wrapW > 0 || entry.bothWays) && !layout.placed) {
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
	delete(layout.runs)
	delete(layout.places)
	delete(layout.pieces)
	layout.runs = nil
	layout.places = nil
	layout.pieces = nil
	layout.placed = false
}

// For a text whose string or fonts are others now.
@(private)
layoutReset :: proc(ctx: ^Context, layout: ^TextLayout) {
	layoutForget(ctx, layout)
	layout^ = {}
}

@(private = "file")
layoutSize :: proc(layout: TextLayout) -> int {
	return(
		len(layout.runs) * size_of(TextRun) +
		len(layout.places) * size_of(TextPlace) +
		len(layout.pieces) * size_of(TextPiece) \
	)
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

// The piece that a byte belongs to, a space at a line's end to the one before it. Where a wrapped
// line ends and the next one begins at this byte, it is the next one's, or with atLineEnd the last
// of the first one.
@(private)
textPieceAt :: proc(
	ctx: ^Context,
	entry: ^TextEntry,
	offset: int,
	atLineEnd := false,
) -> (
	index: int,
) {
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
	if atLineEnd && low > 0 && pieces[low - 1].line < pieces[low].line {
		end, wraps := textLineEnd(entry, low - 1)
		if wraps && end == offset {
			return low - 1
		}
	}
	return low
}

// Where the line ends whose last piece this is: behind the spaces there and before a newline. It
// wraps if the text goes on without one; the next line then begins at the same byte.
@(private)
textLineEnd :: proc(entry: ^TextEntry, index: int) -> (end: int, wraps: bool) {
	next := textPieceNext(entry, index)
	end = next
	for end > int(entry.layout.pieces[index].end) && !isLineSpace(entry.str[end - 1]) {
		end -= 1 // "\n", "\r" or both
	}
	return end, end == next && index + 1 < len(entry.layout.pieces)
}

// Where the next piece begins: this one's bytes with those that are not drawn.
@(private)
textPieceNext :: proc(entry: ^TextEntry, index: int) -> int {
	pieces := entry.layout.pieces
	return index + 1 < len(pieces) ? int(pieces[index + 1].start) : len(entry.str)
}

// The pieces of the line that a piece is on: from first to before end.
@(private)
textLinePieces :: proc(pieces: []TextPiece, index: int) -> (first, end: int) {
	first, end = index, index + 1
	for first > 0 && pieces[first - 1].line == pieces[index].line {
		first -= 1
	}
	for end < len(pieces) && pieces[end].line == pieces[index].line {
		end += 1
	}
	return
}

// The first piece of a line.
@(private)
textLineFirst :: proc(pieces: []TextPiece, line: int) -> int {
	low, high := 0, len(pieces)
	for low < high {
		middle := (low + high) / 2
		if int(pieces[middle].line) < line {
			low = middle + 1
		} else {
			high = middle
		}
	}
	return low
}

// The first place that is not before a byte.
@(private)
textPlaceFrom :: proc(places: []TextPlace, offset: i32) -> int {
	low, high := 0, len(places)
	for low < high {
		middle := (low + high) / 2
		if places[middle].offset < offset {
			low = middle + 1
		} else {
			high = middle
		}
	}
	return low
}

// The places on a piece, of a text that keeps them.
@(private)
piecePlaces :: proc(entry: ^TextEntry, piece: TextPiece) -> []TextPlace {
	places := entry.layout.places
	return places[textPlaceFrom(places, piece.start):textPlaceFrom(places, piece.end)]
}

@(private)
goesLeft :: proc(way: TextWay) -> bool {
	return way.level & 1 != 0
}

@(private)
lineStyle :: proc(entry: ^TextEntry, way: TextWay) -> LineStyle {
	if goesLeft(way) && !way.blank {
		return {entry.rightFont, 0, .RTL}
	}
	return {entry.leadFont, entry.script, .LTR}
}

// SDL3_ttf's text of a piece, nil where nothing is drawn.
@(private)
lineText :: proc(ctx: ^Context, entry: ^TextEntry, piece: TextPiece) -> ^ttf.Text {
	str := beforeNUL(entry.laidOut[piece.start:piece.end])
	if piece.blank || len(str) == 0 {
		return nil
	}
	key := LineKey{lineStyle(entry, piece), str}
	if line, found := &ctx.lineTexts[key]; found {
		line.lastUsedFrame = ctx.frame
		line.isSecret = entry.isSecret
		if line.text.internal.needs_layout_update {
			levelLine(ctx.engine, entry, key.style, line.text) // One of its fonts got a fallback.
		}
		return line.text
	}
	text := newText(ctx.engine, entry, key.style, str)
	if text == nil {
		return nil
	}
	key.str = string(text.text[:len(str)])
	ctx.lineTexts[key] = {text, ctx.frame, entry.isSecret}
	ctx.lineTextsSize += len(str) + LINE_TEXT_OVERHEAD
	return text
}

@(private)
evictLineTexts :: proc(ctx: ^Context, maxIdleFrames: u64) {
	maxIdle := ctx.lineTextsSize > LINE_TEXTS_MAX ? 1 : maxIdleFrames
	stale := make([dynamic]LineKey, context.temp_allocator)
	for key, line in ctx.lineTexts {
		if ctx.frame - line.lastUsedFrame > (line.isSecret ? 0 : maxIdle) {
			append(&stale, key)
		}
	}
	for key in stale {
		ctx.lineTextsSize -= len(key.str) + LINE_TEXT_OVERHEAD
		_, line := delete_key(&ctx.lineTexts, key)
		destroyLineText(line.text) // And the key's string
	}
}

@(private)
clearLineTexts :: proc(ctx: ^Context) {
	for _, line in ctx.lineTexts {
		destroyLineText(line.text)
	}
	clear(&ctx.lineTexts)
	ctx.lineTextsSize = 0
}

// As textFree: SDL3_ttf does not wipe what it frees.
@(private = "file")
destroyLineText :: proc(text: ^ttf.Text) {
	mem.zero_explicit(text.text, len(cstring(text.text)))
	ttf.DestroyText(text)
}

// SDL3_ttf's text of str, which is a part of the entry's laidOut. What may be behind it in the text
// (LAST_CHARACTER) does not belong to it, but is one cluster with the last letter in a font that
// has no space.
@(private = "file")
newText :: proc(
	engine: ^ttf.TextEngine,
	entry: ^TextEntry,
	style: LineStyle,
	str: string,
) -> ^ttf.Text {
	str := str
	// Of the last letter of a text SDL3_ttf 3.2 loses the marks that only a fallback has, also with
	// spaces behind it. So another character goes there, one that does not show.
	LAST_CHARACTER :: "\u200b"
	letters := trimLineEnd(str)
	if entry.systemFonts != {} &&
	   style.direction == .LTR &&
	   len(letters) > 0 &&
	   letters[len(letters) - 1] >= 0x80 {
		last := letters[prevGraphemeBoundary(letters, len(letters)):]
		_, size := utf8.decode_rune_in_string(last)
		// HarfBuzz takes the last vowel of Thai and Lao apart, into a mark and a letter.
		if size < len(last) || last == "\u0e33" || last == "\u0eb3" {
			str = strings.concatenate({str, LAST_CHARACTER}, context.temp_allocator)
		}
	}
	text := ttf.CreateText(engine, style.font, raw_data(str), uint(len(str)))
	if text != nil {
		// SDL3_ttf 3.2 guesses it from a line's first two glyphs, and is wrong where both belong to
		// one cluster: a flag, a Hindi syllable, "e" and an accent.
		_ = ttf.SetTextDirection(text, style.direction)
		if style.script != 0 {
			_ = ttf.SetTextScript(text, style.script)
		}
		levelLine(engine, entry, style, text)
	}
	return text
}

// Puts all letters of a text with fonts of the system on one baseline, that of the embedded font.
// SDL3_ttf's is that of the text's first font, which may be one of the system, and up to 3.2.2 it
// puts the letters of each fallback on a baseline of their own (SystemFonts.ownAscents). Letters
// that are then above the line push all of it down (lineAbove), and it ends below the lowest one,
// as SDL3_ttf has it.
@(private = "file")
levelLine :: proc(
	engine: ^ttf.TextEngine,
	entry: ^TextEntry,
	style: LineStyle,
	text: ^ttf.Text,
) {
	if entry.systemFonts == {} {
		return
	}
	_ = ttf.SetTextEngine(text, nil) // It draws the letters where they are when it gets them.
	defer ttf.SetTextEngine(text, engine)
	if !layLine(text) {
		return
	}
	data := text.internal
	letters := data.ops[:data.num_ops]
	above := i32(lineAbove(text))
	top, bottom: i32 = 0, entry.height
	for &letter in letters {
		font := entry.ownAscents ? letter.copy.glyph_font : style.font
		place := &letter.copy.dst
		place.y += entry.ascent - ttf.GetFontAscent(font) - above
		top = min(top, place.y)
		bottom = max(bottom, place.y + place.h)
	}
	for &letter in letters {
		letter.copy.dst.y -= top
	}
	for &cluster in data.clusters[:data.num_clusters] {
		if cluster.rect.h > 0 { // Else nothing of it shows (appendPlaces).
			cluster.rect.y = -top
			cluster.rect.h = entry.height
		}
	}
	data.h = bottom - top
}

// Changes a line to how another version of SDL3_ttf would lay it out. Only test builds ask it.
@(private, thread_local)
layLineTestHook: proc(text: ^ttf.Text)

// Has SDL3_ttf lay a line out.
@(private)
layLine :: proc(text: ^ttf.Text) -> bool {
	laid := ttf.UpdateText(text)
	when ODIN_TEST {
		if laid && layLineTestHook != nil {
			layLineTestHook(text)
		}
	}
	return laid
}

// The runs of a text that goes both ways, of all its paragraphs.
@(private = "file")
textRuns :: proc(str: string) -> []TextRun {
	result: [dynamic]TextRun
	end, next: int
	for start := 0; start <= len(str); start = next {
		end, next = paragraphEnd(str, start)
		paragraph := str[start:end]
		found, base := bidi.paragraphRuns(paragraph, context.temp_allocator)
		if found == nil && len(paragraph) > 0 {
			append(&result, TextRun{i32(start), i32(end), {}})
		}
		for run in found {
			way := TextWay {
				level = run.level,
				base  = base,
			}
			if !goesLeft(way) {
				append(&result, TextRun{i32(start + run.start), i32(start + run.end), way})
				continue
			}
			blank := way
			blank.blank = true
			partEnd: int
			for partStart := run.start; partStart < run.end; partStart = partEnd {
				partEnd = scriptEnd(paragraph, partStart, run.end)
				first, last := withoutSpaces(paragraph, partStart, partEnd)
				parts := [?]TextRun {
					{i32(start + partStart), i32(start + first), blank},
					{i32(start + first), i32(start + last), way},
					{i32(start + last), i32(start + partEnd), blank},
				}
				for part in parts {
					if part.start < part.end {
						append(&result, part)
					}
				}
			}
		}
	}
	runtime.shrink(&result)
	return result[:]
}

// Where the script changes in a run from right to left. HarfBuzz shapes a text by the rules of its
// first letter's script, and by those of Hebrew the letters of Arabic are not joined. Letters that
// many scripts have, as the tatweel inside of an Arabic word, go with those around them. A NUL,
// where SDL3_ttf stops, ends such a part too, so that the spaces before it are at its end.
@(private = "file")
scriptEnd :: proc(str: string, start, end: int) -> int {
	// In ISO 15924, those that HarfBuzz passes over too
	COMMON :: 0x5a797979 // "Zyyy"
	INHERITED :: 0x5a696e68 // "Zinh"
	UNKNOWN :: 0x5a7a7a7a // "Zzzz"
	script: u32
	for char, index in str[start:end] {
		if char == 0 && index > 0 {
			return start + index
		}
		if class := bidi.classOf(char); class != .R && class != .AL {
			continue
		}
		own := ttf.GetGlyphScript(u32(char))
		if own == COMMON || own == INHERITED || own == UNKNOWN {
			continue
		}
		if script != 0 && own != script {
			return start + index
		}
		script = own
	}
	return end
}

// A run without the spaces at both ends of it. One that has a mark on it is none.
@(private = "file")
withoutSpaces :: proc(str: string, start, end: int) -> (first, last: int) {
	first = start
	for first < end && isLineSpace(str[first]) && graphemeEnd(str, first) == first + 1 {
		first += 1
	}
	return first, first + len(trimLineEnd(str[first:end]))
}

// Measures each paragraph, and finds the places of its characters where it is to be wrapped or
// goes both ways.
@(private = "file")
shapeText :: proc(ctx: ^Context, entry: ^TextEntry) {
	layout := &entry.layout
	str := entry.laidOut
	layoutForget(ctx, layout)
	layout.shaped = true
	layout.placed = entry.wrapW > 0 || entry.bothWays
	layout.rowHeight = lineHeight(ctx, entry.font)
	// The first font's may need more: its script has marks above and below its letters.
	layout.lineSkip = max(layout.rowHeight, f32(ttf.GetFontLineSkip(entry.leadFont)))
	layout.width = 0
	layout.runs = entry.bothWays ? textRuns(entry.str) : nil
	runs := layout.runs
	places: [dynamic]TextPlace
	end, next := paragraphEnd(str, 0)
	single := next > len(str)
	for start := 0; start <= len(str); start = next {
		end, next = paragraphEnd(str, start)
		// Without the spaces at the end of a line, but for one alone: a label ends in one where
		// something follows it.
		shown := single ? str[start:end] : trimLineEnd(str[start:end])
		shownEnd := i32(start + len(shown))
		if !entry.bothWays {
			layout.width = max(
				layout.width,
				shapeRun(
					entry,
					layout,
					{i32(start), shownEnd, {}},
					0,
					entry.wrapW > 0 ? &places : nil,
				),
			)
			continue
		}
		width: i32
		for len(runs) > 0 && int(runs[0].start) < end {
			run := runs[0]
			run.end = min(run.end, shownEnd)
			width += shapeRun(entry, layout, run, width, &places)
			runs = runs[1:]
		}
		layout.width = max(layout.width, width)
	}
	layout.rowHeight += layout.top
	runtime.shrink(&places)
	layout.places = places[:]
	ctx.textLayoutsSize += len(layout.runs) * size_of(TextRun) + len(places) * size_of(TextPlace)
}

// The width of a run that begins at this place, and into places its clusters. The layout learns how
// high it is.
@(private = "file")
shapeRun :: proc(
	entry: ^TextEntry,
	layout: ^TextLayout,
	run: TextRun,
	at: i32,
	places: ^[dynamic]TextPlace,
) -> (
	width: i32,
) {
	if run.start >= run.end {
		return 0
	}
	str := beforeNUL(entry.laidOut[run.start:run.end])
	if str == "" {
		return 0
	}
	style := lineStyle(entry, run)
	text := newText(nil, entry, style, str)
	if text == nil {
		return 0
	}
	defer destroyLineText(text)
	height: i32
	_ = ttf.GetTextSize(text, &width, &height)
	if entry.bothWays {
		above := lineAbove(text)
		layout.top = max(layout.top, above)
		layout.rowHeight = max(layout.rowHeight, f32(height) - above)
	} else {
		layout.rowHeight = max(layout.rowHeight, f32(height))
	}
	if places != nil {
		first := len(places)
		appendPlaces(places, entry, style, text, run.start, i32(len(str)), at)
		if entry.bothWays && first < len(places) {
			width = fitRun(places[first:], at)
		}
	}
	return
}

// Has the places of a run begin at its own place and end where the next run begins, and returns the
// width between: that of all its characters, from pen to pen, but never less than what SDL3_ttf
// draws. Its own width of a text from right to left ends with the ink of the first letter, without
// the room that this has at its right.
@(private = "file")
fitRun :: proc(places: []TextPlace, at: i32) -> (width: i32) {
	room := max(at - places[0].from, 0)
	from, to := at, at
	for &place, index in places {
		if index > 0 {
			from = max(from, place.from + room) // A mark may be before its letter,
		}
		to = max(to, from, place.to + room) // and what does not show in the middle of one.
		place.from, place.to = from, to
	}
	return to - at
}

// How far down SDL3_ttf puts a line because a mark on it is higher than the font's letters.
@(private)
lineAbove :: proc(text: ^ttf.Text) -> f32 {
	if ttf.UpdateText(text) {
		for cluster in text.internal.clusters[:text.internal.num_clusters] {
			if cluster.rect.h > 0 { // Else nothing of it shows (appendPlaces).
				return f32(cluster.rect.y)
			}
		}
	}
	return 0
}

// SDL3_ttf says where the ink of each cluster is. A line's width counts from pen to pen. All of it
// is in whole pixels, so a line may be drawn one pixel wider or narrower than it is taken for here,
// and two where a sign at its end has another shape before the next word, as Inter's "W<".
@(private = "file")
appendPlaces :: proc(
	places: ^[dynamic]TextPlace,
	entry: ^TextEntry,
	style: LineStyle,
	text: ^ttf.Text,
	start, size, at: i32,
) {
	spaceWidth :: proc(font: ^ttf.Font, char: u8) -> (width: i32) {
		_ = ttf.GetGlyphMetrics(font, u32(char), nil, nil, nil, nil, &width)
		return
	}

	data := text.internal
	first := len(places)
	reserve(places, first + int(data.num_clusters))
	// It does not say where spaces with nothing behind them are: they are counted from the end.
	str := entry.laidOut[start:start + size]
	letters := trimLineEnd(str)
	end := at + data.w
	for index in len(letters) ..< len(str) {
		end -= spaceWidth(style.font, str[index])
	}
	for cluster in data.clusters[:data.num_clusters] {
		if cluster.length > 0 && int(cluster.offset) < len(letters) {
			from, to := cluster.rect.x, cluster.rect.x + cluster.rect.w
			if style.direction == .RTL {
				from, to = data.w - to, data.w - from
			}
			if cluster.rect.h == 0 { // Nothing of it shows, and SDL3_ttf has no place for it.
				from = len(places) > first ? places[len(places) - 1].to - at : 0
				to = from
			}
			append(places, TextPlace{start + cluster.offset, at + from, at + to})
		}
	}
	added := places[first:]
	for &place in added {
		if place.from == place.to {
			continue // Not drawn, as U+2069, whatever picture its font has
		}
		char, _ := utf8.decode_rune_in_string(entry.laidOut[place.offset:])
		minX, maxX, advance: i32
		if ttf.GetGlyphMetrics(style.font, u32(char), &minX, &maxX, nil, nil, &advance) &&
		   maxX > minX {
			// A bracket from right to left is drawn as the other one of its pair.
			atRight := style.direction == .RTL && !bidi.isMirrored(char)
			place.from -= atRight ? advance - maxX : minX
		}
	}
	for &place, index in added {
		next := index + 1 < len(added) ? added[index + 1].from : end
		place.to = max(place.to, next)
	}
	for index in len(letters) ..< len(str) {
		width := spaceWidth(style.font, str[index])
		append(places, TextPlace{start + i32(index), end, end + width})
		end += width
	}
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
	runs := layout.runs
	lines: int
	cutBottom: f32 // A letter may also reach further down where its word is cut.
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
		room := entry.wrapW
		tries := 0
		for {
			fitting := lineFits(paragraph, str[:end], room)
			to := fitting < len(paragraph) ? int(paragraph[fitting].offset) : end
			shown := trimLineEnd(str[from:to])
			line := TextPiece {
				start = i32(from),
				end   = i32(from + len(shown)),
				line  = i32(lines),
			}
			if entry.bothWays {
				first, runsBefore := len(pieces), runs
				width, asPlaced, cutHeight := appendPieces(
					entry,
					&pieces,
					line,
					&runs,
					paragraph[:fitting],
				)
				excess := width - entry.wrapW
				if entry.wrapW > 0 && excess > 0 && fitting > 1 && tries < CUT_TRIES_MAX {
					// The letters at which a word is cut are wider than they were in it.
					tries += 1
					room = max(min(room, asPlaced) - excess, 1)
					resize(&pieces, first)
					runs = runsBefore
					continue
				}
				cutBottom = max(cutBottom, f32(lines) * layout.lineSkip + cutHeight)
			} else {
				append(&pieces, line)
			}
			room = entry.wrapW
			tries = 0
			lines += 1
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
	if entry.bothWays {
		alignLines(entry)
	}

	line := lineHeight(ctx, entry.font)
	layout.size = {}
	layout.height = line
	if len(str) == 0 || (lines == 1 && layout.width == 0) {
		return
	}
	bottom := layout.top + f32(lines - 1) * layout.lineSkip
	bottom += f32(entry.height)
	if lines > 1 && int(pieces[len(pieces) - 1].start) == len(str) {
		lines -= 1
	}
	width := max(layout.width, 1)
	if entry.wrapW > 0 {
		width = lines > 1 ? entry.wrapW : min(width, entry.wrapW)
	}
	height := layout.rowHeight + f32(lines - 1) * layout.lineSkip
	layout.size = {f32(width), max(height, layout.top + cutBottom)}
	layout.height = max(layout.size.y, bottom, line)
}

// The pieces of a line, from those runs that are on it and the places on it: beside each other in
// the order in which they are seen. Runs that end on the line are taken off. Returns how wide the
// line is, how wide it would be if no word were cut, and how high its cut parts are.
@(private = "file")
appendPieces :: proc(
	entry: ^TextEntry,
	pieces: ^[dynamic]TextPiece,
	line: TextPiece,
	runs: ^[]TextRun,
	places: []TextPlace,
) -> (
	width, asPlaced: i32,
	cutHeight: f32,
) {
	first := len(pieces)
	// The spaces at the end of the line before
	for len(runs) > 0 && runs[0].end <= line.start && runs[0].start < line.start {
		runs^ = runs[1:]
	}
	at: int
	for len(runs) > 0 && runs[0].start < line.end {
		run := runs[0]
		piece := line
		piece.start = max(run.start, line.start)
		piece.end = min(run.end, line.end)
		piece.way = run.way
		begin := at
		for at < len(places) && places[at].offset < piece.end {
			at += 1
		}
		if begin < at {
			// As in the whole run. Where a mark has no letter before it on the line, or has another
			// font than that, SDL3_ttf may draw a part of a run wider than this.
			piece.width = places[at - 1].to - places[begin].from
			asPlaced += piece.width
			if cutsWord(entry, run, piece) {
				height: f32
				piece.width, height = cutWidth(entry, piece)
				cutHeight = max(cutHeight, height)
			}
		}
		append(pieces, piece)
		if run.end > line.end {
			break // It goes on in the next line.
		}
		runs^ = runs[1:]
	}
	added := pieces[first:]
	if len(added) == 0 {
		empty := line
		if len(runs) > 0 && runs[0].start <= line.start {
			empty.level, empty.base = runs[0].base, runs[0].base
		}
		append(pieces, empty)
		return 0, 0, 0
	}
	levels := make([]u8, len(added), context.temp_allocator)
	order := make([]int, len(added), context.temp_allocator)
	for piece, index in added {
		levels[index] = piece.level
	}
	bidi.visualOrder(levels, order)
	for index in order {
		added[index].x = width
		width += added[index].width
	}
	return
}

// Whether a line ends or begins with this piece inside of a word.
@(private = "file")
cutsWord :: proc(entry: ^TextEntry, run: TextRun, piece: TextPiece) -> bool {
	str := entry.laidOut
	return(
		(piece.start > run.start && !isLineSpace(str[piece.start - 1])) ||
		(piece.end < run.end && !isLineSpace(str[piece.end])) \
	)
}

// The width and height of a piece by itself. An Arabic letter has another shape where its word is
// cut, which may be much wider or reach further down, and others lose what kerning took off. The
// places of the letters stay those in the whole word, so a caret inside of such a piece may be off
// by as much.
@(private = "file")
cutWidth :: proc(entry: ^TextEntry, piece: TextPiece) -> (width: i32, height: f32) {
	places := make([dynamic]TextPlace, context.temp_allocator)
	alone: TextLayout // The text's own holds for each width, this piece only for one.
	width = shapeRun(entry, &alone, {piece.start, piece.end, piece.way}, 0, &places)
	return width, alone.rowHeight
}

// Puts the paragraphs from right to left at the right edge: that of the field that the text fills
// (textGet), else that of the text's own longest line, so that a short message stays beside the
// name of its sender.
@(private = "file")
alignLines :: proc(entry: ^TextEntry) {
	rightOf :: proc(pieces: []TextPiece) -> (right: i32) {
		for piece in pieces {
			right = max(right, piece.x + piece.width)
		}
		return
	}
	pieces := entry.layout.pieces
	edge := entry.fillsWidth && entry.wrapW > 0 ? entry.wrapW : rightOf(pieces)
	if entry.wrapW > 0 {
		edge = min(edge, entry.wrapW) // A letter may be wider than the lines are to be.
	}
	end: int
	for first := 0; first < len(pieces); first = end {
		_, end = textLinePieces(pieces, first)
		line := pieces[first:end]
		if line[0].base & 1 != 0 {
			left := max(edge - rightOf(line), 0)
			for &piece in line {
				piece.x += left
			}
		}
		entry.layout.lastRight = f32(rightOf(line))
	}
}

// How many of the clusters go on a line of this width (0: any) that begins with the first, in a
// paragraph that ends where str does: up to the last space where the next word does not fit, else
// as many as fit, at least one. Spaces at the end need not fit, since they are not drawn.
@(private = "file")
lineFits :: proc(places: []TextPlace, str: string, wrapW: i32) -> int {
	if len(places) == 0 || wrapW <= 0 {
		return len(places)
	}
	first := places[0]
	afterSpace := 0
	for place, index in places {
		next := index + 1 < len(places) ? int(places[index + 1].offset) : len(str)
		if trimLineEnd(str[place.offset:next]) == "" { // A space with an accent is none.
			afterSpace = index + 1
			continue
		}
		if place.to - first.from > wrapW && index > 0 {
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

// What SDL3_ttf draws of a text: it stops at a NUL.
@(private = "file")
beforeNUL :: proc(str: string) -> string {
	return strings.truncate_to_byte(str, 0)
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
