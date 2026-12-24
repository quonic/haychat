package ui

import "core:mem"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Pure editing operations on a UTF-8 byte buffer. Offsets are byte offsets that always sit on
// grapheme cluster boundaries after an edit, so a caret never splits an emoji or accent.

TextEditState :: struct {
	caret:  int,
	anchor: int, // Other end of the selection; equal to caret when nothing is selected
	// Where a wrapped line ends and the next one begins at the same byte: the caret is at the
	// first one's end. Any other move, and typing, ends that.
	atLineEnd: bool,
	// Up and Down go to this x, also behind a shorter line. Ends in the same way.
	column:    Maybe(f32),
}

// The caret at offset, with nothing selected.
TextEditState_at :: proc(offset: int) -> TextEditState {
	return {caret = offset, anchor = offset}
}

TextEdit_hasSelection :: proc(st: TextEditState) -> bool {
	return st.caret != st.anchor
}

TextEdit_selectionRange :: proc(st: TextEditState) -> (lo, hi: int) {
	return min(st.caret, st.anchor), max(st.caret, st.anchor)
}

TextEdit_selectedText :: proc(buf: []u8, st: TextEditState) -> string {
	lo, hi := TextEdit_selectionRange(st)
	return string(buf[lo:hi])
}

TextEdit_setCaret :: proc(
	st: ^TextEditState,
	offset: int,
	extend: bool,
	atLineEnd := false,
	column: Maybe(f32) = nil,
) {
	st.caret = offset
	st.atLineEnd = atLineEnd
	st.column = column
	if !extend {
		st.anchor = offset
	}
}

// size bytes went into the buffer from outside, in front of offset from: a caret or selection
// end at or after it stays with its text.
TextEdit_inserted :: proc(st: ^TextEditState, from, size: int) {
	if st.caret >= from {
		TextEdit_setCaret(st, st.caret + size, true)
	}
	if st.anchor >= from {
		st.anchor += size
	}
}

TextEdit_selectAll :: proc(st: ^TextEditState, buf: []u8) {
	TextEdit_setCaret(st, 0, false)
	TextEdit_setCaret(st, len(buf), true)
}

// Keeps both ends inside the buffer and on rune boundaries. The buffer can change between
// frames (for example when a send clears it), so callers clamp before every use.
TextEdit_clamp :: proc(st: ^TextEditState, buf: []u8) {
	st.caret = runeStartAtOrBefore(buf, clamp(st.caret, 0, len(buf)))
	st.anchor = runeStartAtOrBefore(buf, clamp(st.anchor, 0, len(buf)))
}

runeStartAtOrBefore :: proc(buf: []u8, offset: int) -> int {
	offset := offset
	for offset > 0 && offset < len(buf) && !utf8.rune_start(buf[offset]) {
		offset -= 1
	}
	return offset
}

// The end of the grapheme that starts at start. Odin's iterator begins anew for each one: going on
// after a control character, such as a newline, it splits a flag or a joined emoji that follows.
graphemeEnd :: proc(str: string, start: int) -> int {
	it := utf8.decode_grapheme_iterator_make(str[start:])
	grapheme, _, _ := utf8.decode_grapheme_iterate(&it)
	return start + len(grapheme)
}

// Returns the start of the grapheme after offset, or len(str) at the end.
nextGraphemeBoundary :: proc(str: string, offset: int) -> int {
	end := 0
	for end <= offset && end < len(str) {
		end = graphemeEnd(str, end)
	}
	return end
}

// Returns the start of the grapheme before offset, or 0 at the start.
prevGraphemeBoundary :: proc(str: string, offset: int) -> int {
	previous := 0
	for start := 0; start < min(offset, len(str)); start = graphemeEnd(str, start) {
		previous = start
	}
	return previous
}

isWordRune :: proc(r: rune) -> bool {
	return r == '_' || unicode.is_letter(r) || unicode.is_digit(r)
}

// Moves past any non-word runes, then past the following word.
nextWordBoundary :: proc(str: string, offset: int) -> int {
	offset := offset
	for offset < len(str) {
		r, size := utf8.decode_rune_in_string(str[offset:])
		if isWordRune(r) {
			break
		}
		offset += size
	}
	for offset < len(str) {
		r, size := utf8.decode_rune_in_string(str[offset:])
		if !isWordRune(r) {
			break
		}
		offset += size
	}
	return offset
}

// Moves back past any non-word runes, then back to the start of the preceding word.
prevWordBoundary :: proc(str: string, offset: int) -> int {
	offset := offset
	for offset > 0 {
		r, size := utf8.decode_last_rune_in_string(str[:offset])
		if isWordRune(r) {
			break
		}
		offset -= size
	}
	for offset > 0 {
		r, size := utf8.decode_last_rune_in_string(str[:offset])
		if !isWordRune(r) {
			break
		}
		offset -= size
	}
	return offset
}

// Returns the word, whitespace run, or single grapheme under offset, for double-click selection,
// and at a line's end what is before it.
wordBounds :: proc(str: string, offset: int) -> (lo, hi: int) {
	if len(str) == 0 {
		return 0, 0
	}
	offset := runeStartAtOrBefore(transmute([]u8)str, clamp(offset, 0, len(str)))
	if offset == len(str) || (str[offset] == '\n' && offset > 0 && str[offset - 1] != '\n') {
		offset = prevGraphemeBoundary(str, offset)
	}
	r, _ := utf8.decode_rune_in_string(str[offset:])
	class := runeClass(r)
	if class == .Other {
		return offset, nextGraphemeBoundary(str, offset)
	}
	lo, hi = offset, offset
	for lo > 0 {
		previous, size := utf8.decode_last_rune_in_string(str[:lo])
		if runeClass(previous) != class {
			break
		}
		lo -= size
	}
	for hi < len(str) {
		next, size := utf8.decode_rune_in_string(str[hi:])
		if runeClass(next) != class {
			break
		}
		hi += size
	}
	return
}

@(private = "file")
RuneClass :: enum {
	Word,
	Space,
	Other,
}

@(private = "file")
runeClass :: proc(r: rune) -> RuneClass {
	if isWordRune(r) {
		return .Word
	}
	if r != '\n' && unicode.is_space(r) {
		return .Space
	}
	return .Other
}

TextEdit_moveLeft :: proc(st: ^TextEditState, buf: []u8, byWord, extend: bool) {
	if TextEdit_hasSelection(st^) && !extend {
		lo, _ := TextEdit_selectionRange(st^)
		TextEdit_setCaret(st, lo, false)
		return
	}
	str := string(buf)
	target := byWord ? prevWordBoundary(str, st.caret) : prevGraphemeBoundary(str, st.caret)
	TextEdit_setCaret(st, target, extend)
}

TextEdit_moveRight :: proc(st: ^TextEditState, buf: []u8, byWord, extend: bool) {
	if TextEdit_hasSelection(st^) && !extend {
		_, hi := TextEdit_selectionRange(st^)
		TextEdit_setCaret(st, hi, false)
		return
	}
	str := string(buf)
	target := byWord ? nextWordBoundary(str, st.caret) : nextGraphemeBoundary(str, st.caret)
	TextEdit_setCaret(st, target, extend)
}

// The buffers hold drafts and invite codes, which their owners wipe before they free or clear
// them (#197). Two things would leave text where that does not reach: growing, which gives the
// old block back as it is, and removing, which leaves the moved bytes behind the new end.
@(private = "file")
textEditReserve :: proc(buf: ^[dynamic]u8, capacity: int) {
	if cap(buf) >= capacity {
		return
	}
	allocator := buf.allocator.procedure != nil ? buf.allocator : context.allocator
	grown, err := make([dynamic]u8, len(buf), max(capacity, 2 * cap(buf)), allocator)
	if err != nil {
		return
	}
	copy(grown[:], buf[:])
	mem.zero_explicit(raw_data(buf^), len(buf))
	delete(buf^)
	buf^ = grown
}

@(private = "file")
textEditRemove :: proc(buf: ^[dynamic]u8, lo, hi: int) {
	size := len(buf)
	remove_range(buf, lo, hi)
	mem.zero_explicit(raw_data(raw_data(buf^)[len(buf):size]), size - len(buf))
}

// Removes the selection, if any. Returns true when the buffer changed.
TextEdit_deleteSelection :: proc(st: ^TextEditState, buf: ^[dynamic]u8) -> bool {
	if !TextEdit_hasSelection(st^) {
		return false
	}
	lo, hi := TextEdit_selectionRange(st^)
	textEditRemove(buf, lo, hi)
	TextEdit_setCaret(st, lo, false)
	return true
}

TextEdit_deleteBackward :: proc(st: ^TextEditState, buf: ^[dynamic]u8, byWord: bool) -> bool {
	if TextEdit_deleteSelection(st, buf) {
		return true
	}
	if st.caret == 0 {
		return false
	}
	str := string(buf[:])
	lo := byWord ? prevWordBoundary(str, st.caret) : prevGraphemeBoundary(str, st.caret)
	textEditRemove(buf, lo, st.caret)
	TextEdit_setCaret(st, lo, false)
	return true
}

TextEdit_deleteForward :: proc(st: ^TextEditState, buf: ^[dynamic]u8, byWord: bool) -> bool {
	if TextEdit_deleteSelection(st, buf) {
		return true
	}
	if st.caret >= len(buf) {
		return false
	}
	str := string(buf[:])
	hi := byWord ? nextWordBoundary(str, st.caret) : nextGraphemeBoundary(str, st.caret)
	textEditRemove(buf, st.caret, hi)
	TextEdit_setCaret(st, st.caret, false)
	return true
}

// Replaces the selection with text. Text that would grow the buffer past maxBytes is cut at
// the last grapheme boundary that fits; maxBytes <= 0 means unlimited. Returns true when the
// buffer changed.
TextEdit_insert :: proc(
	st: ^TextEditState,
	buf: ^[dynamic]u8,
	text: string,
	maxBytes: int,
) -> bool {
	changed := TextEdit_deleteSelection(st, buf)
	text := text
	if maxBytes > 0 {
		room := max(0, maxBytes - len(buf))
		if len(text) > room {
			// The grapheme containing byte `room` starts at or before it, so this always fits.
			text = text[:prevGraphemeBoundary(text, room + 1)]
		}
	}
	if len(text) == 0 {
		return changed
	}
	textEditReserve(buf, len(buf) + len(text))
	inject_at(buf, st.caret, ..transmute([]u8)text)
	TextEdit_setCaret(st, st.caret + len(text), false)
	return true
}

// Inserts typed or pasted text at the caret (sanitizeInsertText), replacing the selection. When
// nothing of it is left (a clipboard with an image, a typed control character), nothing changes:
// it must not delete what is selected.
TextEdit_insertCleaned :: proc(
	st: ^TextEditState,
	buf: ^[dynamic]u8,
	text: string,
	allowNewlines: bool,
	maxBytes: int,
) -> bool {
	cleaned := sanitizeInsertText(text, allowNewlines)
	return len(cleaned) > 0 && TextEdit_insert(st, buf, cleaned, maxBytes)
}

// Prepares pasted or typed text for insertion: line endings become \n (or spaces when
// newlines are not allowed), tabs become four spaces, and other control characters are dropped.
sanitizeInsertText :: proc(
	text: string,
	allowNewlines: bool,
	allocator := context.temp_allocator,
) -> string {
	builder := strings.builder_make(0, len(text), allocator)
	previousWasCR := false
	for r in text {
		switch {
		case r == '\r':
			strings.write_byte(&builder, allowNewlines ? '\n' : ' ')
		case r == '\n':
			if !previousWasCR {
				strings.write_byte(&builder, allowNewlines ? '\n' : ' ')
			}
		case r == '\t':
			strings.write_string(&builder, "    ")
		case r < 0x20 || r == 0x7f:
		// Drop other control characters.
		case:
			strings.write_rune(&builder, r)
		}
		previousWasCR = r == '\r'
	}
	return strings.to_string(builder)
}
