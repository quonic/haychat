package ui

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import SDL "vendor:sdl3"

// A single-line input for a passphrase. It edits a caller-owned buffer in place like textInput
// and differs in what it lets out:
//
// - It draws one bullet per character and never hands the text itself to the text cache, the
//   automation records (a ui-script's screenshots, waits and results) or the clipboard: there is
//   no copy and no cut, only paste.
// - The buffer never moves while it is edited, so no outgrown copy stays on the heap: it gets
//   its full size of maxBytes on first use, and what an edit leaves behind the text is wiped.
//   So are the event and clipboard copies the text arrived in.
// - Moving and deleting by word does not stop at words, which would show where they end.
//
// The caller wipes the buffer when it is done (wipePassword).

PASSWORD_BULLET :: "•"

passwordInputHeight :: proc(ctx: ^Context) -> f32 {
	return lineHeight(ctx) + textInputPadding(ctx).y * 2
}

// Whether the input that has keyboard focus is a password input. Between frames, while events
// are handled, this is what the user is typing into.
hasPasswordFocus :: proc(ctx: ^Context) -> bool {
	return ctx.textInputWanted && ctx.textInputSecret
}

// Empties buf and wipes everything it ever held.
wipePassword :: proc(buf: ^[dynamic]u8) {
	if cap(buf) > 0 {
		crypto.zero_explicit(raw_data(buf^), cap(buf))
	}
	clear(buf)
}

// Draws the input in r. maxBytes must be positive and the same in every frame.
passwordInput :: proc(
	ctx: ^Context,
	id: ID,
	r: Rect,
	buf: ^[dynamic]u8,
	placeholder: string,
	maxBytes: int,
) -> (
	result: TextInputResult,
) {
	passwordReserve(buf, maxBytes)
	padding := textInputPadding(ctx)
	inner := shrinkXY(r, padding.x, padding.y)

	own :: proc(ctx: ^Context, id: ID, buf: []u8) {
		if ctx.editOwner != id {
			ctx.editOwner = id
			ctx.edit = TextEditState{len(buf), len(buf)}
		}
	}
	focused := hasFocus(ctx, id)
	if focused {
		own(ctx, id, buf[:])
	}
	if ctx.editOwner == id {
		TextEdit_clamp(&ctx.edit, buf[:])
	}

	it := interact(ctx, id, r)
	if it.hovered {
		ctx.wantCursor = .TEXT
	}
	if it.pressed || it.held {
		text, scrollX := passwordText(ctx, id, buf[:], inner.w)
		at := textOffsetAtPoint(ctx, text, Vec2{ctx.input.mousePos.x - inner.x + scrollX, 0})
		offset := passwordByteOffset(buf[:], at / len(PASSWORD_BULLET))
		if it.pressed {
			takeFocus(ctx, id)
			focused = true
			own(ctx, id, buf[:])
			if ctx.input.clickCount >= 2 {
				TextEdit_selectAll(&ctx.edit, buf[:])
			} else {
				TextEdit_setCaret(&ctx.edit, offset, keyHasShift(SDL.GetModState()))
			}
		} else if ctx.input.clickCount < 2 {
			TextEdit_setCaret(&ctx.edit, offset, true)
			requestFrame(ctx)
		}
		ctx.caretBlinkStartMS = ctx.nowMS
	}

	// The text inputs' context menu, which finds nothing to cut or copy here.
	if contextMenuRequested(ctx, id, r) {
		takeFocus(ctx, id)
		focused = true
		own(ctx, id, buf[:])
		ctx.textMenu.requested = id
		ctx.textMenu.requestFrame = ctx.frame
		ctx.textMenu.watched = id
	}
	if ctx.textMenu.watched == id {
		ctx.textMenu.facts = {}
		ctx.textMenu.factsFrame = ctx.frame
	}
	if ctx.textMenu.command != .None && ctx.textMenu.commandID == id {
		command := ctx.textMenu.command
		ctx.textMenu.command = .None
		takeFocus(ctx, id)
		focused = true
		own(ctx, id, buf[:])
		if command == .Paste {
			result.changed ||= passwordPaste(&ctx.edit, buf, maxBytes)
		}
		ctx.caretBlinkStartMS = ctx.nowMS
	}

	if focused {
		ctx.textInputWanted = true
		ctx.textInputSecret = true
		keys := passwordHandleKeys(ctx, buf, maxBytes)
		result.changed ||= keys.changed
		result.submitted = keys.submitted
		result.entered = keys.entered
		result.escaped = keys.escaped
	}

	radius := dp(ctx, ctx.theme.cornerRadius)
	fillRoundedRect(ctx, r, radius, focused ? ctx.theme.primary : ctx.theme.border)
	fillRoundedRect(ctx, shrink(r, max(1, dp(ctx, 1))), radius, ctx.theme.surface)
	pushClip(ctx, inner)
	defer popClip(ctx)
	text, scrollX := passwordText(ctx, id, buf[:], inner.w)
	origin := wholePixel({inner.x - scrollX, inner.y})
	if focused && TextEdit_hasSelection(ctx.edit) {
		lo, hi := TextEdit_selectionRange(ctx.edit)
		from, to := passwordBulletOffset(buf[:], lo), passwordBulletOffset(buf[:], hi)
		fillTextRange(ctx, text, origin, from, to, ctx.theme.selection)
	}
	if len(buf) == 0 {
		automationText(ctx, inner, placeholder)
		drawText(ctx, textGet(ctx, 0, .Regular, placeholder), origin, ctx.theme.fgMuted)
	} else {
		drawText(ctx, text, origin, ctx.theme.fg)
	}
	if focused {
		phase := (ctx.nowMS - ctx.caretBlinkStartMS) / CARET_BLINK_MS
		caret := caretRect(ctx, text, passwordBulletOffset(buf[:], ctx.edit.caret))
		if phase % 2 == 0 {
			fillRect(
				ctx,
				Rect{origin.x + caret.x, origin.y + caret.y, caret.w, caret.h},
				ctx.theme.fg,
			)
		}
		requestFrameAt(ctx, ctx.caretBlinkStartMS + (phase + 1) * CARET_BLINK_MS)
	}
	return
}

// Gives buf its full size before anything is typed, so inserting never reallocates it.
@(private)
passwordReserve :: proc(buf: ^[dynamic]u8, maxBytes: int) {
	if cap(buf) >= maxBytes {
		return
	}
	grown := make([dynamic]u8, len(buf), maxBytes)
	copy(grown[:], buf[:])
	wipePassword(buf)
	delete(buf^)
	buf^ = grown
}

// Wipes what an edit left between the text's end and the buffer's.
@(private = "file")
passwordWipeTail :: proc(buf: ^[dynamic]u8) {
	if tail := cap(buf) - len(buf); tail > 0 {
		crypto.zero_explicit(mem.ptr_offset(raw_data(buf^), len(buf)), tail)
	}
}

// The laid out bullets, and how far they are scrolled left so that the caret is in view.
@(private = "file")
passwordText :: proc(
	ctx: ^Context,
	id: ID,
	buf: []u8,
	width: f32,
) -> (
	text: Text,
	scrollX: f32,
) {
	count := utf8.rune_count(buf)
	bullets := strings.repeat(PASSWORD_BULLET, count, context.temp_allocator)
	text = textGet(ctx, hashString(u64(id), "password"), .Regular, bullets)
	if ctx.editOwner == id && len(buf) > 0 {
		caret := caretRect(ctx, text, passwordBulletOffset(buf, ctx.edit.caret))
		scrollX = max(0, caret.x + caret.w - width)
	}
	return
}

// The byte offset in the bullets that stands for offset in the text.
@(private = "file")
passwordBulletOffset :: proc(buf: []u8, offset: int) -> int {
	return utf8.rune_count(buf[:clamp(offset, 0, len(buf))]) * len(PASSWORD_BULLET)
}

// The byte offset of the text's character number index.
@(private = "file")
passwordByteOffset :: proc(buf: []u8, index: int) -> int {
	offset := 0
	for _ in 0 ..< index {
		_, size := utf8.decode_rune(buf[offset:])
		offset += size
	}
	return min(offset, len(buf))
}

// Inserts text at the caret and wipes it, so it must not be a constant.
@(private = "file")
passwordInsert :: proc(
	st: ^TextEditState,
	buf: ^[dynamic]u8,
	text: string,
	maxBytes: int,
) -> bool {
	if len(text) == 0 {
		return false
	}
	// A line break often comes along with a copied passphrase and is not part of it. Control
	// characters are dropped in place, so there is no second copy.
	bytes := transmute([]u8)text
	kept := 0
	for character in bytes {
		if character >= 0x20 && character != 0x7f {
			bytes[kept] = character
			kept += 1
		}
	}
	// Nothing left to insert changes nothing: it must not delete what is selected.
	changed := kept > 0 && TextEdit_insert(st, buf, text[:kept], maxBytes)
	crypto.zero_explicit(raw_data(bytes), len(bytes))
	return changed
}

@(private = "file")
passwordPaste :: proc(st: ^TextEditState, buf: ^[dynamic]u8, maxBytes: int) -> bool {
	raw := SDL.GetClipboardText()
	if raw == nil {
		return false
	}
	defer SDL.free(raw)
	// passwordInsert wipes SDL's copy. The clipboard keeps its own.
	changed := passwordInsert(st, buf, string(cstring(raw)), maxBytes)
	passwordWipeTail(buf)
	return changed
}

@(private)
passwordHandleKeys :: proc(
	ctx: ^Context,
	buf: ^[dynamic]u8,
	maxBytes: int,
) -> (
	result: TextInputResult,
) {
	for event in ctx.input.events {
		switch e in event {
		case string:
			result.changed |= passwordInsert(&ctx.edit, buf, e, maxBytes)
		case KeyPress:
			result = passwordHandleKey(&ctx.edit, buf, e, maxBytes, result)
		}
		ctx.caretBlinkStartMS = ctx.nowMS
	}
	passwordWipeTail(buf)
	return
}

@(private = "file")
passwordHandleKey :: proc(
	st: ^TextEditState,
	buf: ^[dynamic]u8,
	event: KeyPress,
	maxBytes: int,
	before: TextInputResult,
) -> (
	result: TextInputResult,
) {
	result = before
	ctrl := keyHasCtrl(event.mod)
	shift := keyHasShift(event.mod)
	switch event.key {
	case SDL.K_LEFT:
		if ctrl {
			TextEdit_setCaret(st, 0, shift)
		} else {
			TextEdit_moveLeft(st, buf[:], false, shift)
		}
	case SDL.K_RIGHT:
		if ctrl {
			TextEdit_setCaret(st, len(buf), shift)
		} else {
			TextEdit_moveRight(st, buf[:], false, shift)
		}
	case SDL.K_HOME, SDL.K_UP:
		TextEdit_setCaret(st, 0, shift)
	case SDL.K_END, SDL.K_DOWN:
		TextEdit_setCaret(st, len(buf), shift)
	case SDL.K_BACKSPACE:
		if ctrl && !TextEdit_hasSelection(st^) {
			st.anchor = 0
			result.changed |= TextEdit_deleteSelection(st, buf)
		} else {
			result.changed |= TextEdit_deleteBackward(st, buf, false)
		}
	case SDL.K_DELETE:
		if ctrl && !TextEdit_hasSelection(st^) {
			st.anchor = len(buf)
			result.changed |= TextEdit_deleteSelection(st, buf)
		} else {
			result.changed |= TextEdit_deleteForward(st, buf, false)
		}
	case SDL.K_RETURN, SDL.K_KP_ENTER:
		result.entered = true
		result.submitted ||= len(buf) > 0
	case SDL.K_A:
		if ctrl {
			TextEdit_selectAll(st, buf[:])
		}
	case SDL.K_V:
		if ctrl {
			result.changed |= passwordPaste(st, buf, maxBytes)
		}
	case SDL.K_ESCAPE:
		TextEdit_setCaret(st, st.caret, false)
		result.escaped = true
	}
	return
}
