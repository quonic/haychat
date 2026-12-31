package ui

import _ "../testhost"
import "core:fmt"
import "core:strings"
import "core:testing"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

@(test)
testCutsSplitRectsWithoutOverflow :: proc(t: ^testing.T) {
	r := Rect{0, 0, 100, 50}
	left := cutLeft(&r, 30)
	testing.expect(t, left == Rect{0, 0, 30, 50}, "expected cutLeft to return the left strip")
	testing.expect(t, r == Rect{30, 0, 70, 50}, "expected cutLeft to shrink the source")

	bottom := cutBottom(&r, 10)
	testing.expect(t, bottom == Rect{30, 40, 70, 10}, "expected cutBottom to return the bottom")
	testing.expect(t, r == Rect{30, 0, 70, 40}, "expected cutBottom to shrink the height")

	tooMuch := cutTop(&r, 1000)
	testing.expectf(t, tooMuch.h == 40 && r.h == 0, "expected cuts to clamp, got %v", tooMuch)
	testing.expect(t, shrink(Rect{0, 0, 4, 4}, 10).w == 0, "expected shrink to stop at zero")
}

@(test)
testTextEditStepsWholeGraphemes :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	append(&buf, "a👍🏽é")
	st := TextEditState{caret = len(buf), anchor = len(buf)}

	TextEdit_moveLeft(&st, buf[:], false, false)
	testing.expectf(t, st.caret == 1 + 8, "expected caret before é, got %d", st.caret)
	TextEdit_moveLeft(&st, buf[:], false, false)
	testing.expectf(t, st.caret == 1, "expected the skin-tone emoji as one step, got %d", st.caret)

	TextEdit_moveRight(&st, buf[:], false, true)
	testing.expect(
		t,
		TextEdit_selectedText(buf[:], st) == "👍🏽",
		"expected shift-right to select the whole emoji",
	)

	TextEdit_deleteBackward(&st, &buf, false)
	testing.expectf(t, string(buf[:]) == "aé", "expected selection delete, got %q", string(buf[:]))
	TextEdit_setCaret(&st, len(buf), false)
	TextEdit_deleteBackward(&st, &buf, false)
	testing.expectf(t, string(buf[:]) == "a", "expected é removed whole, got %q", string(buf[:]))
}

@(test)
testGraphemesStayWholeAfterNewlines :: proc(t: ^testing.T) {
	parts := [?]string {
		"x", "\n", "🇩🇪", "\n", "👩‍💻", "\r\n", "👨‍👩‍👧‍👦", "👍🏽", "\n", "1️⃣", "\xff", "🇫🇷",
	}
	str := strings.concatenate(parts[:], context.temp_allocator)
	start := 0
	for part in parts {
		end := start + len(part)
		for offset in start ..< end {
			testing.expect_value(t, nextGraphemeBoundary(str, offset), end)
			testing.expect_value(t, prevGraphemeBoundary(str, offset + 1), start)
		}
		start = end
	}
	testing.expect_value(t, nextGraphemeBoundary(str, len(str) + 1), len(str))
	testing.expect_value(t, prevGraphemeBoundary(str, 0), 0)
	testing.expect_value(t, prevGraphemeBoundary("", 5), 0)
	testing.expect_value(t, nextGraphemeBoundary("", 0), 0)
}

@(test)
testTextEditWordMovementAndDeletion :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	append(&buf, "hello, big world")
	st := TextEditState{caret = len(buf), anchor = len(buf)}

	TextEdit_moveLeft(&st, buf[:], true, false)
	testing.expectf(t, st.caret == 11, "expected start of 'world', got %d", st.caret)
	TextEdit_moveLeft(&st, buf[:], true, false)
	testing.expectf(t, st.caret == 7, "expected start of 'big', got %d", st.caret)
	TextEdit_moveRight(&st, buf[:], true, false)
	testing.expectf(t, st.caret == 10, "expected end of 'big', got %d", st.caret)

	TextEdit_setCaret(&st, len(buf), false)
	TextEdit_deleteBackward(&st, &buf, true)
	testing.expectf(t, string(buf[:]) == "hello, big ", "got %q", string(buf[:]))
	TextEdit_setCaret(&st, 0, false)
	TextEdit_deleteForward(&st, &buf, true)
	testing.expectf(t, string(buf[:]) == ", big ", "got %q", string(buf[:]))
}

// Text put in front from outside moves what comes after it: a caret or selection end before it
// stays where it is.
@(test)
testTextEditInsertedMovesOnlyWhatFollows :: proc(t: ^testing.T) {
	st := TextEditState {
		caret  = 5,
		anchor = 2,
	}
	TextEdit_inserted(&st, 3, 4)
	testing.expectf(
		t,
		st.caret == 9 && st.anchor == 2,
		"expected only the caret moved, got %d and %d",
		st.caret,
		st.anchor,
	)
	TextEdit_inserted(&st, 2, 1)
	testing.expectf(
		t,
		st.caret == 10 && st.anchor == 3,
		"expected both moved, got %d and %d",
		st.caret,
		st.anchor,
	)
}

@(test)
testTextEditInsertReplacesSelectionAndRespectsLimit :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	append(&buf, "hello world")
	st := TextEditState{caret = 11, anchor = 6}

	TextEdit_insert(&st, &buf, "there", 0)
	testing.expectf(t, string(buf[:]) == "hello there", "got %q", string(buf[:]))
	testing.expect(t, st.caret == 11 && st.anchor == 11, "expected caret after the insert")

	// Only one byte of room: the two-byte é must not be split.
	TextEdit_insert(&st, &buf, "é", 12)
	testing.expectf(t, string(buf[:]) == "hello there", "expected no split, got %q", buf[:])
	TextEdit_insert(&st, &buf, "!é", 12)
	testing.expectf(t, string(buf[:]) == "hello there!", "expected partial insert, got %q", buf[:])
}

@(test)
testTextEditInsertingNothingKeepsTheSelection :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	append(&buf, "hello world")
	st := TextEditState{caret = 11, anchor = 6}

	// Pasted without a text on the clipboard, and typed control characters.
	for text in ([?]string{"", "\x01", "\x1b\x7f"}) {
		for allowNewlines in ([?]bool{true, false}) {
			testing.expectf(
				t,
				!TextEdit_insertCleaned(&st, &buf, text, allowNewlines, 0),
				"expected no change from %q",
				text,
			)
			testing.expectf(t, string(buf[:]) == "hello world", "expected no change, got %q", buf[:])
			testing.expect(t, st.caret == 11 && st.anchor == 6, "expected the selection kept")
		}
	}

	testing.expect(
		t,
		TextEdit_insertCleaned(&st, &buf, "you\r\nthere", true, 0),
		"expected a change",
	)
	testing.expectf(t, string(buf[:]) == "hello you\nthere", "got %q", buf[:])
	free_all(context.temp_allocator)
}

// An input that held several lines is one line high again when its text is cleared (sent).
@(test)
testTextHeightShrinksWhenTheTextIsCleared :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	assert(ttf.Init(), "expected SDL3_ttf to start")
	defer ttf.Quit()
	ctx: Context
	fontData := #load("../assets/fonts/InterVariable.ttf")
	stream := SDL.IOFromConstMem(raw_data(fontData), uint(len(fontData)))
	ctx.fonts[.Regular] = ttf.OpenFontIO(stream, true, 16)
	assert(ctx.fonts[.Regular] != nil, "expected the font to open")
	defer ttf.CloseFont(ctx.fonts[.Regular])
	defer {
		clearTextCaches(&ctx)
		delete(ctx.texts)
	}

	// The draft's buffer keeps the old bytes behind its new length of 0.
	buf: [dynamic]u8
	defer delete(buf)
	append(&buf, "one\ntwo\nthree\nfour\x00")
	line := lineHeight(&ctx)
	four := textHeight(&ctx, textGet(&ctx, 1, .Regular, string(buf[:len(buf) - 1]), 200))
	testing.expectf(t, four > line * 3, "expected four lines of %v, got %v", line, four)
	clear(&buf)
	cleared := textHeight(&ctx, textGet(&ctx, 1, .Regular, string(buf[:]), 200))
	testing.expectf(t, cleared == line, "expected one line (%v) again, got %v", line, cleared)
	created := textHeight(&ctx, textGet(&ctx, 2, .Regular, string(buf[:]), 200))
	testing.expectf(t, created == line, "expected one line (%v) at first, got %v", line, created)
}

// #304: a label is drawn, measured and found without what does not show or turns the text, a
// message and what is being typed exactly as they are.
@(test)
testTextIsCleanedByKind :: proc(t: ^testing.T) {
	assert(ttf.Init(), "expected SDL3_ttf to start")
	defer ttf.Quit()
	ctx: Context
	fontData := #load("../assets/fonts/InterVariable.ttf")
	stream := SDL.IOFromConstMem(raw_data(fontData), uint(len(fontData)))
	ctx.fonts[.Regular] = ttf.OpenFontIO(stream, true, 16)
	assert(ctx.fonts[.Regular] != nil, "expected the font to open")
	defer ttf.CloseFont(ctx.fonts[.Regular])
	defer {
		clearTextCaches(&ctx)
		delete(ctx.texts)
		free_all(context.temp_allocator)
	}

	SENT :: "Ban al\u200bice\u202e?\nNo"
	testing.expect_value(t, textGet(&ctx, 0, .Regular, SENT).str, "Ban alice? No")
	testing.expect_value(t, textGet(&ctx, 0, .Regular, SENT, 0, .Lines).str, "Ban alice?\nNo")
	testing.expect_value(t, textGet(&ctx, 0, .Regular, SENT, 0, .Message).str, SENT)
	testing.expect_value(t, textGet(&ctx, 1, .Regular, SENT).str, SENT)
	// What common.nameInText puts around a name takes no room.
	for name in ([?]string{"alice", "אבי"}) {
		plain := textSize(textGet(&ctx, 0, .Regular, fmt.tprintf("Ban %s?", name)))
		isolated := textGet(&ctx, 0, .Regular, fmt.tprintf("Ban \u2068%s\u2069?", name))
		testing.expect_value(t, textSize(isolated), plain)
	}
	oneLine := wrappedTextHeight(&ctx, "Ban alice? No", 1000)
	testing.expect_value(t, wrappedTextHeight(&ctx, SENT, 1000), oneLine)
	lines := wrappedTextHeight(&ctx, SENT, 1000, kind = .Lines)
	testing.expect(t, lines > oneLine, "expected the line break kept where it belongs")
}

@(test)
testWordBoundsSelectsWordsAndSpaces :: proc(t: ^testing.T) {
	str := "say hello  there"
	lo, hi := wordBounds(str, 6)
	testing.expectf(t, str[lo:hi] == "hello", "expected the word, got %q", str[lo:hi])
	lo, hi = wordBounds(str, 9)
	testing.expectf(t, str[lo:hi] == "  ", "expected the space run, got %q", str[lo:hi])
	lo, hi = wordBounds("ab cd\n\nef", 5) // Beside the first line
	assert(lo == 3 && hi == 5, "expected the first line's last word")
	lo, hi = wordBounds(str, len(str))
	testing.expectf(t, str[lo:hi] == "there", "expected the last word, got %q", str[lo:hi])
}

@(test)
testSanitizeInsertTextNormalizesControlCharacters :: proc(t: ^testing.T) {
	result := sanitizeInsertText("a\r\nb\rc\td\x01", true)
	testing.expectf(t, result == "a\nb\nc    d", "got %q", result)
	singleLine := sanitizeInsertText("a\nb", false)
	testing.expectf(t, singleLine == "a b", "got %q", singleLine)
	free_all(context.temp_allocator)
}

@(test)
testScrollFollowsBottomUntilUserScrollsUp :: proc(t: ^testing.T) {
	s: ScrollState
	items := []ScrollItem{{1, 0, 50}, {2, 50, 50}, {3, 100, 50}}
	scrollResolve(&s, items, 150, 100, 0, true)
	testing.expectf(t, s.offset == 50, "expected a new area to start at the end, got %v", s.offset)

	grown := []ScrollItem{{1, 0, 50}, {2, 50, 50}, {3, 100, 50}, {4, 150, 50}}
	scrollResolve(&s, grown, 200, 100, 0, true)
	testing.expectf(t, s.offset == 100, "expected new content to stay pinned, got %v", s.offset)

	scrollResolve(&s, grown, 200, 100, -40, true)
	testing.expect(t, !s.stick, "expected scrolling up to unpin")
	testing.expectf(t, s.offset == 60, "expected offset 60, got %v", s.offset)

	scrollResolve(&s, grown, 200, 100, 100, true)
	testing.expect(t, s.stick, "expected scrolling back to the end to pin again")
}

@(test)
testScrollKeepsAnchorWhenHistoryIsPrepended :: proc(t: ^testing.T) {
	s: ScrollState
	items := []ScrollItem{{10, 0, 50}, {11, 50, 50}, {12, 100, 50}}
	scrollResolve(&s, items, 150, 100, 0, true)
	scrollResolve(&s, items, 150, 100, -30, true)
	testing.expectf(t, s.offset == 20, "expected offset 20, got %v", s.offset)

	// An older page arrives above everything that was loaded.
	prepended := []ScrollItem{{8, 0, 50}, {9, 50, 50}, {10, 100, 50}, {11, 150, 50}, {12, 200, 50}}
	scrollResolve(&s, prepended, 250, 100, 0, true)
	testing.expectf(
		t,
		s.offset == 120,
		"expected the same message to stay in view after a prepend, got %v",
		s.offset,
	)
}

@(test)
testTranscriptSelectionTextJoinsUnitsInOrder :: proc(t: ^testing.T) {
	units := []TranscriptUnit {
		{key = 1, text = "User 42", copySep = ": "},
		{key = 2, text = "hello there", copySep = "\n"},
		{key = 3, text = "You", copySep = ": "},
		{key = 4, text = "hi", copySep = "\n"},
	}
	// Anchor after focus: the drag went upward.
	sel := TranscriptSelection {
		anchor = {unitKey = 3, offset = 3},
		focus = {unitKey = 2, offset = 6},
	}
	text := transcriptSelectionText(units, sel)
	testing.expectf(t, text == "there\nYou", "got %q", text)

	lo, hi, ok := transcriptUnitSelection(units, sel, 2)
	testing.expect(t, ok && lo == 0 && hi == 3, "expected the whole middle unit to be selected")
	_, _, ok = transcriptUnitSelection(units, sel, 0)
	testing.expect(t, !ok, "expected units outside the range to be unselected")

	missing := TranscriptSelection {
		anchor = {unitKey = 99},
		focus = {unitKey = 2},
	}
	testing.expect(
		t,
		transcriptSelectionText(units, missing) == "",
		"expected a selection whose unit disappeared to copy nothing",
	)
	free_all(context.temp_allocator)
}

@(test)
testAutomationFindsDrawnTextOnWidgetsFirst :: proc(t: ^testing.T) {
	automation := new(Automation)
	defer Automation_destroy(automation)
	window := Rect{0, 0, 800, 600}

	// A sidebar row (a button) and a header that repeats its label, drawn after it.
	rowID := idOf("channel", 1, 1)
	row := Rect{70, 60, 200, 30}
	Automation_recordWidget(automation, rowID, row, window)
	Automation_recordText(automation, shrinkXY(row, 8, 0), window, "# general")
	Automation_recordText(automation, Rect{320, 10, 300, 30}, window, "# general")
	Automation_recordText(automation, Rect{320, 50, 300, 30}, window, "hello")

	found, ok := Automation_findText(automation, "# general")
	assert(ok, "expected '# general' to be found")
	assert(contains(row, rectCentre(found)), "expected the sidebar row, not the later header")
	found, ok = Automation_findText(automation, "hello")
	assert(ok && found == Rect{320, 50, 300, 30}, "expected text off widgets as a fallback")
	_, ok = Automation_findText(automation, "missing")
	assert(!ok, "expected an undrawn text not to be found")
	assert(Automation_countText(automation, "# general") == 2, "expected two '# general'")

	widget, widgetOK := Automation_findWidget(automation, idOf("channel", 1, 1))
	assert(widgetOK && widget == row, "expected the widget rect by its idOf name")
	_, widgetOK = Automation_findWidget(automation, idOf("channel", 1, 2))
	assert(!widgetOK, "expected another ID not to match")

	Automation_clearFrame(automation)
	assert(Automation_countText(automation, "hello") == 0, "expected a new frame to start empty")
}

@(test)
testAutomationSkipsClippedTextAndKeepsVisiblePart :: proc(t: ^testing.T) {
	automation := new(Automation)
	defer Automation_destroy(automation)
	list := Rect{0, 100, 200, 100}

	// A row scrolled out of the list is not on screen.
	Automation_recordText(automation, Rect{0, 20, 200, 30}, list, "hidden")
	// A row half out of the list keeps only its visible part.
	Automation_recordText(automation, Rect{0, 180, 200, 40}, list, "edge")
	Automation_recordWidget(automation, 7, Rect{0, 0, 10, 10}, list)

	assert(Automation_countText(automation, "hidden") == 0, "expected clipped text dropped")
	edge, ok := Automation_findText(automation, "edge")
	assert(ok && edge == Rect{0, 180, 200, 20}, "expected the visible part of the row")
	assert(len(automation.widgets) == 0, "expected a clipped widget dropped")
	assert(len(automation.textBytes) == len("edge"), "expected only recorded text copied")
}

@(test)
testRangeFractionClampsAndHandlesEmptyRanges :: proc(t: ^testing.T) {
	testing.expect(t, rangeFraction(-45, -80, 0) == 35.0 / 80.0, "expected -45 in -80..0 at 35/80")
	testing.expect(t, rangeFraction(-100, -80, 0) == 0, "expected values below the range at 0")
	testing.expect(t, rangeFraction(10, -80, 0) == 1, "expected values above the range at 1")
	testing.expect(t, rangeFraction(5, 3, 3) == 0, "expected an empty range to give 0")
}

@(test)
testSliderValueAtMapsSnapsAndClamps :: proc(t: ^testing.T) {
	track := Rect{100, 0, 200, 10}
	value := sliderValueAt(track, 200, 0, 2, 0)
	testing.expectf(t, value == 1, "expected the middle of 0..2 to be 1, got %v", value)
	value = sliderValueAt(track, 151, -80, 0, 1)
	testing.expectf(t, value == -60, "expected a quarter of -80..0 snapped to -60, got %v", value)
	value = sliderValueAt(track, 0, 12000, 64000, 1000)
	testing.expectf(t, value == 12000, "expected left of the track to clamp to low, got %v", value)
	value = sliderValueAt(track, 1000, 12000, 64000, 1000)
	testing.expectf(t, value == 64000, "expected right of the track to clamp, got %v", value)
	value = sliderValueAt(Rect{0, 0, 0, 10}, 5, 1, 2, 0)
	testing.expectf(t, value == 1, "expected an empty track to give low, got %v", value)
}

@(test)
testMenuPlaceKeepsTheMenuInsideTheWindow :: proc(t: ^testing.T) {
	window := Rect{0, 0, 800, 600}
	size := Vec2{200, 120}

	placed := menuPlace(Vec2{100, 50}, size, window)
	assert(placed == Rect{100, 50, 200, 120}, "expected the top-left corner at the anchor")

	placed = menuPlace(Vec2{700, 50}, size, window)
	testing.expectf(t, placed.x == 500, "expected a flip to the left of the anchor, got %v", placed)

	placed = menuPlace(Vec2{100, 550}, size, window)
	testing.expectf(t, placed.y == 430, "expected a flip above the anchor, got %v", placed)

	placed = menuPlace(Vec2{790, 590}, size, window)
	testing.expectf(t, placed == Rect{590, 470, 200, 120}, "expected both flips, got %v", placed)

	// Flipping would cross the other edge: the menu is clamped inside instead.
	placed = menuPlace(Vec2{150, 550}, Vec2{200, 580}, window)
	testing.expectf(t, placed.y == 0 && placed.x == 150, "expected clamped at the top: %v", placed)

	// Larger than the window: pinned to its top-left corner.
	placed = menuPlace(Vec2{400, 300}, Vec2{900, 700}, window)
	testing.expectf(t, placed.x == 0 && placed.y == 0, "expected pinned at the corner: %v", placed)

	offset := Rect{64, 0, 400, 300}
	placed = menuPlace(Vec2{70, 10}, Vec2{500, 50}, offset)
	testing.expectf(t, placed.x == 64, "expected clamped to the bounds' left edge, got %v", placed)
}

@(test)
testOverlayBlocksOnlyWidgetsUnderIt :: proc(t: ^testing.T) {
	block := Rect{100, 100, 200, 150}
	assert(overlayBlocks(block, true, false, Vec2{150, 150}), "expected the pointer on it blocked")
	assert(!overlayBlocks(block, true, false, Vec2{50, 150}), "expected outside it not blocked")
	assert(!overlayBlocks(block, true, true, Vec2{150, 150}), "expected its own widgets free")
	assert(!overlayBlocks(block, false, false, Vec2{150, 150}), "expected no block without one")
}

// The frame start with an overlay open: the pointer over it is kept from the widgets under it,
// a left press outside it is consumed and reported, and the keyboard goes to the overlay.
@(test)
testOverlayFrameStartTakesInputFromTheWidgetsUnderIt :: proc(t: ^testing.T) {
	ctx: Context
	defer delete(ctx.input.events)
	defer delete(ctx.overlay.events)
	overlayID := idOf("menu", 1)
	ctx.overlay.nextID = overlayID
	ctx.overlay.next = Rect{100, 100, 200, 150}
	ctx.input.mouseInWindow = true
	ctx.input.mousePos = Vec2{150, 150}
	ctx.input.wheel = Vec2{0, 1}
	append(&ctx.input.events, KeyPress{key = SDL.K_RETURN})
	overlayBeginFrame(&ctx)

	assert(overlayWasOpen(&ctx, overlayID), "expected last frame's overlay open")
	assert(!overlayWasOpen(&ctx, idOf("menu", 2)), "expected a new overlay not counted as open")
	assert(!mouseOver(&ctx, Rect{0, 0, 800, 600}), "expected the row under the menu blocked")
	assert(!contextMenuRequested(&ctx, idOf("row"), Rect{0, 0, 800, 600}), "expected no menu")
	assert(len(ctx.input.events) == 0, "expected the keyboard taken from the widgets")
	assert(len(overlayEvents(&ctx, overlayID)) == 1, "expected the overlay to get the key")
	assert(!ctx.pressConsumed && !overlayPressedOutside(&ctx, overlayID), "expected no press")

	// The overlay closed (nothing drew it this frame): the next frame blocks nothing.
	ctx.input.mousePressed[.Left] = true
	overlayBeginFrame(&ctx)
	assert(mouseOver(&ctx, Rect{0, 0, 800, 600}), "expected nothing blocked once it closed")
	assert(!ctx.pressConsumed, "expected a press with no overlay left to the widgets")

	// Open again, then a left press outside it.
	ctx.overlay.nextID = overlayID
	ctx.overlay.next = Rect{100, 100, 200, 150}
	ctx.input.mousePos = Vec2{20, 20}
	overlayBeginFrame(&ctx)
	assert(ctx.pressConsumed, "expected the press outside consumed")
	assert(overlayPressedOutside(&ctx, overlayID), "expected the press outside reported")

	// A right press outside is reported but left to the widget under it, so a menu can reopen
	// there; only the first widget asking gets it.
	ctx.pressConsumed = false
	ctx.rightPressTaken = false
	ctx.input.mousePressed = {}
	ctx.input.mousePressed[.Right] = true
	ctx.overlay.nextID = overlayID
	ctx.overlay.next = Rect{100, 100, 200, 150}
	overlayBeginFrame(&ctx)
	assert(!ctx.pressConsumed && overlayPressedOutside(&ctx, overlayID), "expected reported")
	assert(contextMenuRequested(&ctx, idOf("row"), Rect{0, 0, 50, 50}), "expected the row's menu")
	assert(!contextMenuRequested(&ctx, idOf("list"), Rect{0, 0, 800, 600}), "expected one taker")
}

// A popover (not modal) blocks the pointer over it, but a press beside it reaches the widgets
// and the keyboard stays with them.
@(test)
testPopoverLeavesTheKeyboardAndOtherPresses :: proc(t: ^testing.T) {
	ctx: Context
	defer delete(ctx.input.events)
	defer delete(ctx.overlay.events)
	popoverID := idOf("popover", 1)
	open :: proc(ctx: ^Context, id: ID, modal: bool) {
		ctx.overlay.nextID = id
		ctx.overlay.next = Rect{100, 100, 200, 150}
		ctx.overlay.nextPopover = !modal
	}
	open(&ctx, popoverID, false)
	assert(overlayDrawn(&ctx), "expected an overlay drawn in this frame")
	ctx.input.mouseInWindow = true
	ctx.input.mousePos = Vec2{150, 150}
	append(&ctx.input.events, KeyPress{key = SDL.K_RETURN})
	overlayBeginFrame(&ctx)
	assert(!overlayDrawn(&ctx), "expected none drawn yet in the next frame")
	assert(!mouseOver(&ctx, Rect{0, 0, 800, 600}), "expected what is under it blocked")
	assert(
		len(ctx.input.events) == 1 && len(overlayEvents(&ctx, popoverID)) == 0,
		"expected the keyboard left to the focused widget",
	)

	open(&ctx, popoverID, false)
	ctx.input.mousePos = Vec2{20, 20}
	ctx.input.mousePressed[.Left] = true
	overlayBeginFrame(&ctx)
	assert(!ctx.pressConsumed, "expected a press beside it left to the widgets")
	assert(overlayPressedOutside(&ctx, popoverID), "expected it reported all the same")

	// The next overlay is modal again: that is the default, not what the last one was.
	open(&ctx, idOf("menu", 1), true)
	overlayBeginFrame(&ctx)
	assert(ctx.pressConsumed && len(ctx.input.events) == 0, "expected a menu to take both")
}

// A panel keeps every button and the wheel from what is under it, whatever overlay is open, and
// leaves the keyboard and presses beside it alone. An overlay over it takes the pointer from it.
@(test)
testPanelLiesBetweenTheScreenAndTheOverlays :: proc(t: ^testing.T) {
	ctx: Context
	defer delete(ctx.input.events)
	defer delete(ctx.overlay.events)
	window := Rect{0, 0, 800, 600}
	open :: proc(ctx: ^Context, menu: bool) {
		ctx.panel.nextID = idOf("panel")
		ctx.panel.next = Rect{100, 100, 200, 150}
		if menu {
			ctx.overlay.nextID = idOf("menu")
			ctx.overlay.next = Rect{250, 200, 200, 200}
		}
		overlayBeginFrame(ctx)
	}
	ctx.input.mouseInWindow = true
	ctx.input.mousePos = Vec2{150, 150}
	ctx.input.mousePressed[.Right] = true
	append(&ctx.input.events, KeyPress{key = SDL.K_RETURN})
	open(&ctx, false)
	testing.expect(t, !mouseOver(&ctx, window), "expected what is under it blocked")
	testing.expect(t, !contextMenuRequested(&ctx, idOf("row"), window), "expected no menu there")
	testing.expect(t, len(ctx.input.events) == 1, "expected the keyboard left alone")
	testing.expect(t, !ctx.pressConsumed, "expected the press left to the panel")
	testing.expect_value(t, layerDrawn(&ctx), 0)
	ctx.panel.drawing = true
	ctx.panel.nextID = idOf("panel")
	testing.expect(t, mouseOver(&ctx, window), "expected its own widgets to have the pointer")
	testing.expect_value(t, layerDrawn(&ctx), idOf("panel"))
	ctx.panel.drawing = false
	ctx.input.mousePos = Vec2{50, 150}
	testing.expect(t, mouseOver(&ctx, window), "expected what is beside it free")

	// A menu opened beside the pointer: a right press or the wheel on the panel stays there.
	ctx.input.mousePos = Vec2{150, 150}
	open(&ctx, true)
	testing.expect(t, !mouseOver(&ctx, window), "expected it to block beside an open menu too")
	// Where the menu lies over the panel, only the menu has the pointer.
	ctx.input.mousePos = Vec2{270, 220}
	ctx.panel.drawing = true
	testing.expect(t, !mouseOver(&ctx, window), "expected the menu to take it from the panel")
	ctx.panel.drawing = false
	ctx.overlay.drawing = true
	ctx.overlay.nextID = idOf("menu")
	testing.expect(t, mouseOver(&ctx, window), "expected the menu's items free")
	testing.expect_value(t, layerDrawn(&ctx), idOf("menu"))

	// Not drawn any more: nothing is blocked from the next frame on.
	ctx.panel.nextID, ctx.overlay.nextID = 0, 0
	overlayBeginFrame(&ctx)
	testing.expect(t, mouseOver(&ctx, window), "expected nothing blocked once it is gone")
}

// Whether anybody sees the window decides what a frame asks for, so each change of it needs one.
@(test)
testWindowSeenOrNotAsksForAFrame :: proc(t: ^testing.T) {
	ctx: Context
	kinds := [?]SDL.EventType {
		.WINDOW_MINIMIZED,
		.WINDOW_RESTORED,
		.WINDOW_OCCLUDED,
		.WINDOW_EXPOSED,
		.WINDOW_HIDDEN,
		.WINDOW_SHOWN,
	}
	for kind in kinds {
		event: SDL.Event
		event.type = kind
		testing.expectf(t, handleEvent(&ctx, &event), "expected a frame after %v", kind)
	}
}

@(test)
testScrollRevealMovesAsLittleAsPossible :: proc(t: ^testing.T) {
	cases := [?]struct {
		offset, viewH, y, h, expected: f32,
	} {
		{100, 200, 150, 20, 0}, // In view
		{100, 200, 60, 20, -40}, // Above: its top at the view's top
		{100, 200, 400, 20, 120}, // Below: its bottom at the view's bottom
		{100, 200, 290, 20, 10}, // Cut by the bottom edge
		{100, 200, 400, 300, 300}, // Taller than the view: its top
	}
	for testCase in cases {
		delta := scrollRevealDelta(testCase.offset, testCase.viewH, testCase.y, testCase.h)
		testing.expectf(t, delta == testCase.expected, "expected %v, got %v", testCase, delta)
	}
}

@(test)
testTextCutEndsBetweenCharacters :: proc(t: ^testing.T) {
	cases := [?]struct {
		str:      string,
		size:     int,
		expected: string,
	} {
		{"hello", 9, "hello"},
		{"hello", 5, "hello"},
		{"hello", 3, "hel"},
		{"one two", 4, "one"},
		{"aéé", 4, "aé"},
		{"a👨‍👩‍👧b", 8, "a"},
		{"hello", 0, ""},
	}
	for testCase in cases {
		cut := textCut(testCase.str, testCase.size)
		testing.expectf(
			t,
			cut == testCase.expected,
			"expected %q cut at %d to be %q, got %q",
			testCase.str,
			testCase.size,
			testCase.expected,
			cut,
		)
	}
}

@(test)
testMenuHighlightSkipsDisabledItemsAndWraps :: proc(t: ^testing.T) {
	enabled := []bool{true, false, true, true}
	testing.expect(t, menuMoveHot(enabled, -1, 1) == 0, "expected Down to start at the first")
	testing.expect(t, menuMoveHot(enabled, -1, -1) == 3, "expected Up to start at the last")
	testing.expect(t, menuMoveHot(enabled, 0, 1) == 2, "expected the disabled item skipped")
	testing.expect(t, menuMoveHot(enabled, 3, 1) == 0, "expected Down to wrap to the top")
	testing.expect(t, menuMoveHot(enabled, 0, -1) == 3, "expected Up to wrap to the bottom")
	testing.expect(t, menuMoveHot(enabled, 0, 2) == 3, "expected two moves in one frame")
	testing.expect(t, menuMoveHot([]bool{false, false}, -1, 1) == -1, "expected none to land on")
	testing.expect(t, menuMoveHot(nil, -1, 1) == -1, "expected an empty menu to stay empty")
}

// The frame a password input would see: keys and typed text, in order.
@(private = "file")
passwordFrame :: proc(ctx: ^Context, buf: ^[dynamic]u8, events: ..InputEvent) -> TextInputResult {
	clear(&ctx.input.events)
	append(&ctx.input.events, ..events)
	return passwordHandleKeys(ctx, buf, 64)
}

// How many bytes of the whole buffer, past its text too, are not zero.
@(private = "file")
passwordBytesLeft :: proc(buf: [dynamic]u8) -> (count: int) {
	for value in raw_data(buf)[:cap(buf)] {
		count += value != 0 ? 1 : 0
	}
	return
}

@(test)
testPasswordInputWipesWhatItNoLongerHolds :: proc(t: ^testing.T) {
	ctx: Context
	defer delete(ctx.input.events)
	buf: [dynamic]u8
	defer delete(buf)
	append(&buf, "ab")
	passwordReserve(&buf, 64)
	testing.expect(t, string(buf[:]) == "ab", "expected reserving to keep the text")
	ctx.edit = TextEditState_at(2)
	at := raw_data(buf)

	typed := strings.clone("correct horse\r\n", context.temp_allocator)
	result := passwordFrame(&ctx, &buf, typed)
	testing.expect(t, result.changed, "expected typing to report a change")
	testing.expectf(
		t,
		string(buf[:]) == "abcorrect horse",
		"expected the line break dropped, got %d bytes",
		len(buf),
	)
	testing.expect(
		t,
		strings.trim_left(typed, "\x00") == "",
		"expected the event's copy of the text wiped",
	)

	// Shorter text leaves no tail behind, however it became shorter.
	backspace := KeyPress {
		key = SDL.K_BACKSPACE,
	}
	_ = passwordFrame(&ctx, &buf, backspace, backspace)
	testing.expect(t, string(buf[:]) == "abcorrect hor", "expected two characters deleted")
	testing.expect(t, passwordBytesLeft(buf) == len(buf), "expected nothing after the text")

	// Ctrl+C and Ctrl+X do nothing, so neither can put the passphrase on the clipboard.
	selectAll := KeyPress {
		key = SDL.K_A,
		mod = SDL.KMOD_CTRL,
	}
	cut := KeyPress {
		key = SDL.K_X,
		mod = SDL.KMOD_CTRL,
	}
	result = passwordFrame(&ctx, &buf, selectAll, cut)
	testing.expect(t, !result.changed && len(buf) == 13, "expected Ctrl+X to leave the text")
	// Nor does a line break alone, which is dropped, delete what is selected.
	result = passwordFrame(&ctx, &buf, strings.clone("\r\n", context.temp_allocator))
	testing.expect(t, !result.changed && len(buf) == 13, "expected nothing typed to change nothing")

	// Ctrl+Backspace deletes to the start, not to a word's start, which would show the words.
	end := KeyPress {
		key = SDL.K_END,
	}
	wordBack := KeyPress {
		key = SDL.K_BACKSPACE,
		mod = SDL.KMOD_CTRL,
	}
	_ = passwordFrame(&ctx, &buf, end, wordBack)
	testing.expect(t, len(buf) == 0, "expected Ctrl+Backspace to delete everything before it")
	testing.expect(t, passwordBytesLeft(buf) == 0, "expected an empty buffer to hold nothing")

	typed = strings.clone("0123456789", context.temp_allocator)
	_ = passwordFrame(&ctx, &buf, typed)
	for _ in 0 ..< 20 {
		_ = passwordFrame(&ctx, &buf, strings.clone("0123456789", context.temp_allocator))
	}
	testing.expectf(t, len(buf) == 64, "expected the text to stop at 64 bytes, got %d", len(buf))
	testing.expect(t, raw_data(buf) == at, "expected the buffer never to move")
	wipePassword(&buf)
	testing.expect(t, len(buf) == 0 && passwordBytesLeft(buf) == 0, "expected a wiped buffer")
}

@(test)
testPasswordFocusKeepsNoComposedText :: proc(t: ^testing.T) {
	ctx: Context
	defer delete(ctx.preedit)
	event: SDL.Event
	event.edit = SDL.TextEditingEvent {
		type = .TEXT_EDITING,
		text = "half a word",
	}
	ctx.textInputWanted = true
	_ = handleEvent(&ctx, &event)
	testing.expect(t, ctx.preedit == "half a word", "expected a text input to keep the preedit")
	ctx.textInputSecret = true
	testing.expect(t, hasPasswordFocus(&ctx), "expected the password input to have focus")
	_ = handleEvent(&ctx, &event)
	testing.expect(t, ctx.preedit == "", "expected a password input to keep no preedit")
}

// A picture in memory for a window, for the guards (guard.odin): two buttons, a clock the test
// moves, and frames that go through beginFrame and endFrame like the real ones.
@(private = "file")
GuardedWindow :: struct {
	using ctx:    Context,
	surface:      ^SDL.Surface, // What the renderer draws into
	guard:        ID, // The guard doIt is in; 0 draws it without one
	underOverlay: bool, // Another overlay covers the one with doIt
	doIt, cancel: int, // How often each was clicked
}

@(private = "file")
GUARDED_DO_IT :: Rect{0, 0, 100, 40}
@(private = "file")
GUARDED_CANCEL :: Rect{200, 0, 100, 40}

@(private = "file")
GuardedWindow_init :: proc(window: ^GuardedWindow) {
	window.surface = SDL.CreateSurface(400, 300, .RGBA8888)
	window.renderer = SDL.CreateSoftwareRenderer(window.surface)
	assert(window.renderer != nil, "expected a renderer that needs no screen")
	enableAutomation(&window.ctx)
	Automation_holdClock(window.automation)
	window.guard = idOf("question", 1)
}

@(private = "file")
GuardedWindow_destroy :: proc(window: ^GuardedWindow) {
	SDL.DestroyRenderer(window.renderer)
	SDL.DestroySurface(window.surface)
	Automation_destroy(window.automation)
	delete(window.guards)
	delete(window.clipStack)
	delete(window.input.events)
	delete(window.overlay.events)
}

@(private = "file")
GuardedWindow_frame :: proc(window: ^GuardedWindow) {
	ctx := &window.ctx
	beginFrame(ctx)
	beginOverlay(ctx, idOf("dialog"), Rect{0, 0, 400, 300})
	if window.guard != 0 {
		beginGuard(ctx, window.guard)
	}
	window.doIt += interact(ctx, idOf("do-it"), GUARDED_DO_IT).clicked ? 1 : 0
	endGuard(ctx)
	window.cancel += interact(ctx, idOf("cancel"), GUARDED_CANCEL).clicked ? 1 : 0
	endOverlay(ctx)
	if window.underOverlay {
		beginOverlay(ctx, idOf("menu"), Rect{0, 0, 400, 300})
		endOverlay(ctx)
	}
	endFrame(ctx)
	Input_reset(&ctx.input)
}

@(private = "file")
GuardedWindow_button :: proc(window: ^GuardedWindow, r: Rect, down: bool, clicks := 1) {
	p := rectCentre(r)
	event: SDL.Event
	event.button = SDL.MouseButtonEvent {
		type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
		button = SDL.BUTTON_LEFT,
		down   = down,
		clicks = u8(clicks),
		x      = p.x,
		y      = p.y,
	}
	window.input.mouseInWindow = true
	_ = handleEvent(&window.ctx, &event)
	GuardedWindow_frame(window)
}

// Presses and releases on r, each drawn in a frame of its own. clicks is SDL's count: 2 for the
// second half of a double click.
@(private = "file")
GuardedWindow_click :: proc(window: ^GuardedWindow, r: Rect, clicks := 1) {
	GuardedWindow_button(window, r, true, clicks)
	GuardedWindow_button(window, r, false, clicks)
}

@(private = "file")
GuardedWindow_held :: proc(window: ^GuardedWindow) -> bool {
	return Automation_heldAt(window.automation, rectCentre(GUARDED_DO_IT))
}

@(test)
testGuardHoldsBackWhatAppearedByItself :: proc(t: ^testing.T) {
	window: GuardedWindow
	GuardedWindow_init(&window)
	defer GuardedWindow_destroy(&window)
	advance :: proc(window: ^GuardedWindow, ms: u64) {
		assert(Automation_advanceClock(window.automation, ms), "expected the clock held")
	}

	GuardedWindow_frame(&window)
	testing.expect(t, GuardedWindow_held(&window), "expected the button held back at first")
	shownMS := clockMS(&window.ctx)
	testing.expectf(
		t,
		window.nextDeadlineMS == shownMS + GUARD_MS,
		"expected a frame asked for at %d, got %d",
		shownMS + GUARD_MS,
		window.nextDeadlineMS,
	)
	advance(&window, GUARD_MS - 1)
	GuardedWindow_click(&window, GUARDED_DO_IT)
	testing.expect(t, window.doIt == 0, "expected a click just before the end ignored")
	GuardedWindow_click(&window, GUARDED_CANCEL)
	testing.expect(t, window.cancel == 1, "expected Cancel to work at once")

	// The ignored click held it back for as long again, and it says so.
	advance(&window, GUARD_MS - 1)
	GuardedWindow_frame(&window)
	testing.expect(t, GuardedWindow_held(&window), "expected the click to extend the delay")
	advance(&window, 1)
	GuardedWindow_frame(&window)
	testing.expect(t, !GuardedWindow_held(&window), "expected it ready after the delay")
	testing.expect(t, window.nextDeadlineMS == NO_DEADLINE, "expected no more frames asked for")

	// Neither the rest of a series of clicks that began too early counts, however late.
	GuardedWindow_click(&window, GUARDED_DO_IT, clicks = 2)
	testing.expect(t, window.doIt == 0 && GuardedWindow_held(&window), "expected no double click")
	advance(&window, GUARD_MS)
	GuardedWindow_frame(&window)
	GuardedWindow_click(&window, GUARDED_DO_IT)
	testing.expectf(t, window.doIt == 1, "expected a new click to count, got %d", window.doIt)
}

// Pressed before it was held back, or while it was, and released after: neither is a click.
@(test)
testGuardIgnoresAButtonThatWasAlreadyDown :: proc(t: ^testing.T) {
	window: GuardedWindow
	GuardedWindow_init(&window)
	defer GuardedWindow_destroy(&window)
	GuardedWindow_frame(&window)
	GuardedWindow_button(&window, GUARDED_DO_IT, true)
	_ = Automation_advanceClock(window.automation, 10 * GUARD_MS)
	GuardedWindow_frame(&window)
	GuardedWindow_button(&window, GUARDED_DO_IT, false)
	testing.expect(t, window.doIt == 0, "expected a release after the delay not to be a click")

	GuardedWindow_button(&window, GUARDED_DO_IT, true)
	testing.expect(t, window.active == idOf("do-it"), "expected the button pressed")
	restartGuards(&window.ctx)
	testing.expect(t, window.needsFrame, "expected the restart to ask for a frame")
	GuardedWindow_frame(&window)
	testing.expect(t, window.active == 0, "expected the restart to let the button go")
	_ = Automation_advanceClock(window.automation, GUARD_MS)
	GuardedWindow_frame(&window)
	GuardedWindow_button(&window, GUARDED_DO_IT, false)
	testing.expect(t, window.doIt == 0, "expected its release not to be a click either")
}

@(test)
testGuardStartsAgainForAnotherQuestion :: proc(t: ^testing.T) {
	window: GuardedWindow
	GuardedWindow_init(&window)
	defer GuardedWindow_destroy(&window)
	ready :: proc(window: ^GuardedWindow) {
		GuardedWindow_frame(window)
		_ = Automation_advanceClock(window.automation, GUARD_MS)
		GuardedWindow_frame(window)
		assert(!GuardedWindow_held(window), "expected it ready")
	}

	ready(&window)
	GuardedWindow_frame(&window)
	testing.expect(t, !GuardedWindow_held(&window), "expected the same question to stay ready")
	window.guard = idOf("question", 2)
	GuardedWindow_frame(&window)
	testing.expect(t, GuardedWindow_held(&window), "expected a second question held back")

	ready(&window)
	restartGuards(&window.ctx)
	GuardedWindow_frame(&window)
	testing.expect(t, GuardedWindow_held(&window), "expected a restart to hold it back")

	// Gone for a frame, in which nothing with a guard is drawn, and there again.
	ready(&window)
	window.guard = 0
	GuardedWindow_frame(&window)
	testing.expect(t, len(window.guards) == 0, "expected what is gone forgotten")
	testing.expect(t, !GuardedWindow_held(&window), "expected no delay outside a guard")
	window.guard = idOf("question", 2)
	GuardedWindow_frame(&window)
	testing.expect(t, GuardedWindow_held(&window), "expected it held back when it came back")
}

// The window came to the front, whatever brought it there: a click that was meant for what was in
// its place does not answer a question that was ready.
@(test)
testGuardStartsAgainWithTheFocus :: proc(t: ^testing.T) {
	window: GuardedWindow
	GuardedWindow_init(&window)
	defer GuardedWindow_destroy(&window)
	focus :: proc(window: ^GuardedWindow) -> bool {
		event: SDL.Event
		event.type = .WINDOW_FOCUS_GAINED
		return handleEvent(&window.ctx, &event)
	}
	ready :: proc(window: ^GuardedWindow) {
		GuardedWindow_frame(window)
		_ = Automation_advanceClock(window.automation, GUARD_MS)
		GuardedWindow_frame(window)
		assert(!GuardedWindow_held(window), "expected it ready")
	}

	// The click that brings the window to the front comes with the focus, in one frame.
	ready(&window)
	testing.expect(t, focus(&window), "expected the focus to ask for a frame")
	GuardedWindow_click(&window, GUARDED_DO_IT)
	testing.expect(
		t,
		window.doIt == 0 && GuardedWindow_held(&window),
		"expected the click with the focus not to count",
	)

	// A little later.
	ready(&window)
	_ = focus(&window)
	GuardedWindow_frame(&window)
	_ = Automation_advanceClock(window.automation, GUARD_MS - 1)
	GuardedWindow_click(&window, GUARDED_DO_IT)
	testing.expect(t, window.doIt == 0, "expected a click soon after the focus not to count")

	// Pressed before the focus came, released after.
	ready(&window)
	GuardedWindow_button(&window, GUARDED_DO_IT, true)
	_ = focus(&window)
	GuardedWindow_button(&window, GUARDED_DO_IT, false)
	testing.expect(t, window.doIt == 0, "expected a press before the focus not to count")

	// Cancel works at once, and the question once it was there for a while.
	_ = focus(&window)
	GuardedWindow_click(&window, GUARDED_CANCEL)
	testing.expect(t, window.cancel == 1, "expected Cancel to work at once")
	ready(&window)
	GuardedWindow_click(&window, GUARDED_DO_IT)
	testing.expect(t, window.doIt == 1, "expected a click after the delay to count")
}

// Two overlays in one frame: only the last one, which covers the other, takes the pointer. The
// covered one is held back once it is on top.
@(test)
testGuardWaitsWhileItsDialogIsCovered :: proc(t: ^testing.T) {
	window: GuardedWindow
	GuardedWindow_init(&window)
	defer GuardedWindow_destroy(&window)
	window.underOverlay = true
	GuardedWindow_frame(&window)
	_ = Automation_advanceClock(window.automation, 10 * GUARD_MS)
	GuardedWindow_frame(&window)
	GuardedWindow_click(&window, GUARDED_DO_IT)
	GuardedWindow_click(&window, GUARDED_CANCEL)
	testing.expect(
		t,
		window.doIt == 0 && window.cancel == 0,
		"expected no click through the overlay on top",
	)
	window.underOverlay = false
	GuardedWindow_frame(&window)
	GuardedWindow_frame(&window)
	testing.expect(t, GuardedWindow_held(&window), "expected it held back once it is on top")
	GuardedWindow_click(&window, GUARDED_DO_IT)
	_ = Automation_advanceClock(window.automation, GUARD_MS)
	GuardedWindow_frame(&window)
	testing.expect(t, window.doIt == 0, "expected a click too early ignored")
	GuardedWindow_click(&window, GUARDED_DO_IT)
	testing.expect(t, window.doIt == 1, "expected a later one to count")
}

// A script asks whether the button it is about to click is held back. What was drawn over the
// button in its own layer (the chip around it) does not answer for it, and a button under a
// dialog does not answer for the dialog's.
@(test)
testAutomationFindsAHeldButton :: proc(t: ^testing.T) {
	_ = t
	automation: Automation
	defer {
		delete(automation.widgets)
	}
	clip := Rect{0, 0, 200, 200}
	button := Rect{10, 10, 20, 20}
	centre := rectCentre(button)
	assert(!Automation_heldAt(&automation, centre), "expected nothing held where nothing is")
	Automation_recordWidget(&automation, ID(1), button, clip, true)
	Automation_recordWidget(&automation, ID(2), {0, 0, 100, 100}, clip)
	assert(Automation_heldAt(&automation, centre), "expected the button inside the chip held")
	assert(!Automation_heldAt(&automation, {50, 50}), "expected the chip around it not held")
	Automation_recordWidget(&automation, ID(3), button, clip, false, ID(9))
	assert(!Automation_heldAt(&automation, centre), "expected the dialog's button to answer")
	Automation_recordWidget(&automation, ID(4), button, clip, true, ID(9))
	assert(Automation_heldAt(&automation, centre), "expected the dialog's held button to answer")
}
