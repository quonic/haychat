package ui

import SDL "vendor:sdl3"

// A read-only, selectable list of wrapped text units that follows new content at the bottom.
// Selection works across units like a text document: drag to select, double-click for a word,
// triple-click for a whole unit, Ctrl+A to select everything, and Ctrl+C to copy.

@(private = "file")
UnitLayout :: struct {
	text:   Text,
	badge:  Text,
	marker: Text,
	// Where the marker sits, relative to the unit's top-left.
	markerAt: Vec2,
	y, h:   f32,
}

TRANSCRIPT_DRAG_SCROLL_STEP :: 12 // Logical points per frame while drag-selecting past an edge
TRANSCRIPT_CARD_MAX_WIDTH :: 460 // Logical points
TRANSCRIPT_CARD_PROGRESS_HEIGHT :: 4

// What happened in the transcript this frame. A right press on a unit is reported with that
// unit's key, so the caller can open a context menu for it; a press between units or below
// the last one is not reported.
TranscriptResult :: struct {
	contextMenu:   bool,
	unitKey:       u64,
	// The transcript's selected text when the right press came, in the temp allocator, or ""
	// when nothing in this transcript is selected.
	selectionText: string,
	// A card's button was clicked: the card unit's key and the action's index,
	// TRANSCRIPT_PICTURE_BUTTON or TRANSCRIPT_PICTURE_CLICK.
	cardClicked:   bool,
	cardKey:       u64,
	cardAction:    int,
	// The pointer is over a unit's marker (markerKey, drawn at markerRect), and whether the
	// left button went down on it this frame (the press goes to the marker, not the
	// selection).
	markerHovered: bool,
	markerClicked: bool,
	markerKey:     u64,
	markerRect:    Rect,
	// The marker or card the caller follows (transcript's track) is in view, at trackedRect.
	trackedShown:  bool,
	trackedRect:   Rect,
	// The keys of the pictures in view or within the transcript's height of it, in the temp
	// allocator.
	nearPictures:  []u64,
	// The same for the pictures of which half is in view, or that fill half of the view, the
	// lowest first, and where the top of each is.
	seenPictures:  []u64,
	seenTops:      []f32,
}

// Where a marker of size markerSize goes after text: on its last line after a gap when it fits
// in wrapW, else at the start of a line of its own under the text. Also returns the height the
// unit needs. Pure apart from reading the laid out text.
@(private = "file")
transcriptMarkerPlace :: proc(
	ctx: ^Context,
	text: Text,
	markerSize: Vec2,
	wrapW: f32,
) -> (
	at: Vec2,
	height: f32,
) {
	height = textHeight(ctx, text)
	if len(text.str) == 0 {
		return {}, max(height, markerSize.y)
	}
	end := caretRect(ctx, text, len(text.str))
	gap := dp(ctx, 6)
	if end.x + gap + markerSize.x <= wrapW {
		// Bottom-aligned with the line, so a smaller marker font would still sit on it.
		return Vec2{end.x + gap, end.y + max(0, end.h - markerSize.y)}, height
	}
	return Vec2{0, height}, height + markerSize.y
}

@(private)
transcriptCardButtonHeight :: proc(ctx: ^Context) -> f32 {
	return lineHeight(ctx) + dp(ctx, 10)
}

// The size of a card. Its height: a title line, a detail line, the status line and the progress
// bar when there are any, with padding around.
@(private = "file")
transcriptCardSize :: proc(ctx: ^Context, card: ^TranscriptCard, wrapW: f32) -> Vec2 {
	if card.picture != nil {
		return transcriptPictureLayout(ctx, card.picture, wrapW).size
	}
	padding := dp(ctx, ctx.theme.padding)
	height := lineHeight(ctx, .Bold) + lineHeight(ctx)
	if len(card.status) > 0 {
		height += lineHeight(ctx)
	}
	if card.showProgress {
		height += dp(ctx, TRANSCRIPT_CARD_PROGRESS_HEIGHT) + dp(ctx, 4)
	}
	return {
		min(wrapW, dp(ctx, TRANSCRIPT_CARD_MAX_WIDTH)),
		max(height, transcriptCardButtonHeight(ctx)) + padding * 2,
	}
}

// Draws a card's buttons at the right end of row and cuts them off it. Returns the index of the
// one clicked, or -1.
@(private)
transcriptCardButtons :: proc(ctx: ^Context, card: ^TranscriptCard, row: ^Rect) -> int {
	padding := dp(ctx, ctx.theme.padding)
	buttonH := transcriptCardButtonHeight(ctx)
	clicked := -1
	for index := card.actionCount - 1; index >= 0; index -= 1 {
		action := card.actions[index]
		width := textSize(textGet(ctx, 0, .Bold, action.label)).x + padding * 3
		slot := cutRight(row, width)
		_ = cutRight(row, padding / 2)
		buttonRect := Rect{slot.x, slot.y + (slot.h - buttonH) / 2, slot.w, buttonH}
		options := ButtonOptions {
			align      = .Center,
			font       = .Bold,
			background = ctx.theme.hover,
		}
		if action.primary {
			options.background = ctx.theme.primary
			options.color = ctx.theme.onPrimary
		}
		if button(ctx, action.id, buttonRect, action.label, options) {
			clicked = index
		}
	}
	return clicked
}

// Draws a card at rect and its buttons. Returns the index of the button clicked, or -1.
@(private = "file")
transcriptDrawCard :: proc(ctx: ^Context, card: ^TranscriptCard, rect: Rect) -> int {
	if card.picture != nil {
		return transcriptDrawPicture(ctx, card, rect)
	}
	radius := dp(ctx, ctx.theme.cornerRadius)
	border := card.selected ? max(2, dp(ctx, 2)) : max(1, dp(ctx, 1))
	fillRoundedRect(ctx, rect, radius, card.selected ? ctx.theme.primary : ctx.theme.border)
	fillRoundedRect(ctx, shrink(rect, border), radius, ctx.theme.surface)
	automationWidget(ctx, card.id, rect)
	padding := dp(ctx, ctx.theme.padding)
	inner := shrink(rect, padding)
	clicked := transcriptCardButtons(ctx, card, &inner)
	if len(card.icon) > 0 {
		iconW := lineHeight(ctx) * 2
		iconRect := cutLeft(&inner, iconW)
		_ = cutLeft(&inner, padding)
		label(ctx, iconRect, card.icon, ctx.theme.fgMuted, .Regular, .Center)
	}
	pushClip(ctx, inner)
	defer popClip(ctx)
	titleColor := card.muted ? ctx.theme.fgMuted : ctx.theme.fg
	label(ctx, cutTop(&inner, lineHeight(ctx, .Bold)), card.title, titleColor, .Bold)
	label(ctx, cutTop(&inner, lineHeight(ctx)), card.detail, ctx.theme.fgMuted)
	if len(card.status) > 0 {
		label(ctx, cutTop(&inner, lineHeight(ctx)), card.status, card.statusColor)
	}
	if card.showProgress {
		_ = cutTop(&inner, dp(ctx, 4))
		bar := cutTop(&inner, dp(ctx, TRANSCRIPT_CARD_PROGRESS_HEIGHT))
		levelMeter(ctx, bar, card.progress, {color = ctx.theme.primary})
	}
	return clicked
}

// track names the marker (TranscriptUnit.markerID) or the card (TranscriptCard.id) whose place the
// result reports, and reveal scrolls it into view this frame.
transcript :: proc(
	ctx: ^Context,
	id: ID,
	r: Rect,
	units: []TranscriptUnit,
	emptyText: string = "",
	track: ID = 0,
	reveal := false,
) -> (
	result: TranscriptResult,
) {
	padding := dp(ctx, ctx.theme.padding)
	paddingX := padding * 2
	scrollbarSpace := dp(ctx, ctx.theme.scrollbarW + 4)
	wrapW := max(1, r.w - paddingX - scrollbarSpace)

	// Lay out every unit so the content height and scroll anchors are known before drawing.
	layouts := make([]UnitLayout, len(units), context.temp_allocator)
	items := make([]ScrollItem, len(units), context.temp_allocator)
	y := padding
	for unit, index in units {
		y += dp(ctx, unit.gapBefore)
		if unit.card != nil {
			height := transcriptCardSize(ctx, unit.card, wrapW).y
			layouts[index] = UnitLayout{y = y, h = height}
			items[index] = ScrollItem{unit.key, y, height}
			y += height
			continue
		}
		// A badge takes its width (and a gap) off the unit's wrap width.
		badge: Text
		unitWrapW := wrapW
		if len(unit.badge) > 0 {
			badge = textGet(ctx, 0, .Regular, unit.badge)
			unitWrapW = max(1, wrapW - textSize(badge).x - padding)
		}
		text := textGet(ctx, hashInt(u64(id), int(unit.key)), unit.font, unit.text, unitWrapW)
		textH := textHeight(ctx, text)
		marker: Text
		markerAt: Vec2
		if len(unit.marker) > 0 {
			marker = textGet(ctx, 0, .Regular, unit.marker)
			markerAt, textH = transcriptMarkerPlace(ctx, text, textSize(marker), unitWrapW)
		}
		height := max(textH, textHeight(ctx, badge))
		layouts[index] = UnitLayout{text, badge, marker, markerAt, y, height}
		items[index] = ScrollItem{unit.key, y, height}
		y += height
	}
	contentH := y + padding

	focused := hasFocus(ctx, id)
	inputRect := Rect{r.x, r.y, r.w - scrollbarSpace, r.h}
	if reveal && track != 0 {
		for unit, index in units {
			layout := layouts[index]
			trackedY, trackedH := layout.y, layout.h
			if unit.card == nil {
				if unit.markerID != track || len(unit.marker) == 0 {
					continue
				}
				trackedY += layout.markerAt.y
				trackedH = textSize(layout.marker).y
			} else if unit.card.id != track {
				continue
			}
			// Resolved first, so the change starts from where this frame would have drawn.
			scroll := scrollState(ctx, id)
			scrollResolve(scroll, items, contentH, r.h, 0, true)
			// With the padding, so it does not end up right on the edge.
			scroll.pendingDelta = scrollRevealDelta(
				scroll.offset,
				r.h,
				trackedY - padding,
				trackedH + padding * 2,
			)
		}
	}
	offset := scrollBegin(ctx, id, r, contentH, items, followBottom = true)
	origin := Vec2{r.x + paddingX, r.y - offset}
	clip := currentClip(ctx)

	// Cards go first: their buttons take a press before the transcript's selection does.
	overCard := false
	nearPictures := make([dynamic]u64, context.temp_allocator)
	seenPictures := make([dynamic]u64, context.temp_allocator)
	seenTops := make([dynamic]f32, context.temp_allocator)
	for unit, index in units {
		if unit.card == nil {
			continue
		}
		layout := layouts[index]
		top := origin.y + layout.y
		if unit.card.picture != nil && top + layout.h >= r.y - r.h && top <= r.y + r.h * 2 {
			append(&nearPictures, unit.key)
		}
		if top + layout.h < clip.y || top > clip.y + clip.h {
			continue
		}
		cardRect := Rect{origin.x, top, transcriptCardSize(ctx, unit.card, wrapW).x, layout.h}
		if track != 0 && unit.card.id == track {
			result.trackedShown = true
			result.trackedRect = cardRect
		}
		if unit.card.picture != nil {
			plate := transcriptPictureLayout(ctx, unit.card.picture, wrapW).plate
			seen := intersect({origin.x, top, plate.w, plate.h}, clip).h
			if seen >= min(plate.h, clip.h) / 2 {
				inject_at(&seenPictures, 0, unit.key)
				inject_at(&seenTops, 0, top)
			}
		}
		overCard ||= mouseOver(ctx, cardRect)
		if action := transcriptDrawCard(ctx, unit.card, cardRect); action >= 0 {
			result.cardClicked = true
			result.cardKey = unit.key
			result.cardAction = action
		}
	}

	result.nearPictures = nearPictures[:]
	result.seenPictures = seenPictures[:]
	result.seenTops = seenTops[:]

	// Markers go before the selection too: a press on one opens what it stands for.
	overMarker := false
	for unit, index in units {
		if len(unit.marker) == 0 || unit.card != nil {
			continue
		}
		layout := layouts[index]
		top := origin.y + layout.y
		if top + layout.h < clip.y || top > clip.y + clip.h {
			continue
		}
		size := textSize(layout.marker)
		markerRect := Rect{origin.x + layout.markerAt.x, top + layout.markerAt.y, size.x, size.y}
		automationWidget(ctx, unit.markerID, markerRect)
		if track != 0 && unit.markerID == track {
			result.trackedShown = true
			result.trackedRect = markerRect
		}
		if !mouseOver(ctx, markerRect) {
			continue
		}
		overMarker = true
		result.markerHovered = true
		result.markerKey = unit.key
		result.markerRect = markerRect
		if ctx.input.mousePressed[.Left] && !ctx.pressConsumed {
			ctx.pressConsumed = true
			result.markerClicked = true
		}
	}

	it := interact(ctx, id, inputRect)
	if it.hovered && !overCard {
		ctx.wantCursor = .TEXT
	}
	if overMarker {
		ctx.wantCursor = .POINTER
	}

	if len(units) == 0 && len(emptyText) > 0 {
		emptyRow := Rect{r.x + paddingX, r.y + padding, r.w - paddingX * 2, lineHeight(ctx)}
		label(ctx, emptyRow, emptyText, ctx.theme.fgMuted)
	}

	if it.pressed && len(units) > 0 {
		takeFocus(ctx, id)
		focused = true
		position := transcriptHitTest(ctx, units, layouts, origin, ctx.input.mousePos)
		extend := keyHasShift(SDL.GetModState()) && ctx.selection.ownerID == id
		switch {
		case ctx.input.clickCount >= 3:
			ctx.selection = TranscriptSelection {
				ownerID = id,
				anchor  = {position.unitKey, 0},
				focus   = {position.unitKey, len(unitText(units, position.unitKey))},
			}
		case ctx.input.clickCount == 2:
			lo, hi := wordBounds(unitText(units, position.unitKey), position.offset)
			ctx.selection = TranscriptSelection {
				ownerID = id,
				anchor  = {position.unitKey, lo},
				focus   = {position.unitKey, hi},
			}
		case extend:
			ctx.selection.focus = position
		case:
			ctx.selection = TranscriptSelection {
				ownerID = id,
				anchor  = position,
				focus   = position,
			}
		}
	} else if it.held && !it.pressed && len(units) > 0 && ctx.input.clickCount < 2 {
		// Dragging past the top or bottom edge keeps selecting and scrolls the transcript.
		mouse := ctx.input.mousePos
		step := dp(ctx, TRANSCRIPT_DRAG_SCROLL_STEP)
		if mouse.y < r.y {
			scrollBy(ctx, id, -step)
		} else if mouse.y > r.y + r.h {
			scrollBy(ctx, id, step)
		}
		ctx.selection.focus = transcriptHitTest(ctx, units, layouts, origin, mouse)
		requestFrame(ctx)
	}

	if contextMenuRequested(ctx, id, inputRect) {
		localY := ctx.input.mousePos.y - origin.y
		for layout, index in layouts {
			if localY >= layout.y && localY < layout.y + layout.h {
				result.contextMenu = true
				result.unitKey = units[index].key
				break
			}
		}
		if result.contextMenu && ctx.selection.ownerID == id {
			result.selectionText = transcriptSelectionText(units, ctx.selection)
		}
	}

	if focused {
		for event in ctx.input.events {
			key, isKey := event.(KeyPress)
			if !isKey || !keyHasCtrl(key.mod) {
				continue
			}
			switch key.key {
			case SDL.K_A:
				if len(units) > 0 {
					last := units[len(units) - 1]
					ctx.selection = TranscriptSelection {
						ownerID = id,
						anchor  = {units[0].key, 0},
						focus   = {last.key, len(last.text)},
					}
				}
			case SDL.K_C:
				if ctx.selection.ownerID == id {
					if text := transcriptSelectionText(units, ctx.selection); len(text) > 0 {
						setClipboardText(text)
					}
				}
			}
		}
	}

	hasSelection := ctx.selection.ownerID == id
	for unit, index in units {
		if unit.card != nil {
			continue
		}
		layout := layouts[index]
		top := origin.y + layout.y
		if top + layout.h < clip.y || top > clip.y + clip.h {
			continue
		}
		position := Vec2{origin.x, top}
		if hasSelection {
			if lo, hi, selected := transcriptUnitSelection(units, ctx.selection, index); selected {
				fillTextRange(ctx, layout.text, position, lo, hi, ctx.theme.selection)
			}
		}
		drawText(ctx, layout.text, position, unit.color)
		if ctx.automation != nil {
			drawn := Rect{position.x, position.y, max(1, textSize(layout.text).x), layout.h}
			automationText(ctx, drawn, unit.text)
		}
		if len(unit.marker) > 0 {
			markerPosition := position + layout.markerAt
			drawText(ctx, layout.marker, markerPosition, unit.markerColor)
			if ctx.automation != nil {
				markerSize := textSize(layout.marker)
				drawn := Rect {
					markerPosition.x,
					markerPosition.y,
					max(1, markerSize.x),
					markerSize.y,
				}
				automationText(ctx, drawn, unit.marker)
			}
		}
		if len(unit.badge) > 0 {
			badgeSize := textSize(layout.badge)
			badgePosition := Vec2{origin.x + wrapW - badgeSize.x, top}
			drawText(ctx, layout.badge, badgePosition, unit.badgeColor)
			if ctx.automation != nil {
				drawn := Rect{badgePosition.x, top, max(1, badgeSize.x), badgeSize.y}
				automationText(ctx, drawn, unit.badge)
			}
		}
	}

	scrollEnd(ctx, id, r)
	return
}

@(private = "file")
unitText :: proc(units: []TranscriptUnit, key: u64) -> string {
	index := transcriptUnitIndex(units, key)
	return index >= 0 ? units[index].text : ""
}

// Maps a point to the nearest text position. Points above or below all units clamp to the
// start or end of the transcript, and points in the gap between units go to the next unit.
@(private = "file")
transcriptHitTest :: proc(
	ctx: ^Context,
	units: []TranscriptUnit,
	layouts: []UnitLayout,
	origin: Vec2,
	p: Vec2,
) -> TranscriptPos {
	if len(units) == 0 {
		return {}
	}
	localY := p.y - origin.y
	if localY < layouts[0].y {
		return TranscriptPos{units[0].key, 0}
	}
	for layout, index in layouts {
		if localY < layout.y {
			return TranscriptPos{units[index].key, 0}
		}
		if localY < layout.y + layout.h {
			if units[index].card != nil {
				return TranscriptPos{units[index].key, 0}
			}
			local := Vec2{max(0, p.x - origin.x), localY - layout.y}
			return TranscriptPos{units[index].key, textOffsetAtPoint(ctx, layout.text, local)}
		}
	}
	last := units[len(units) - 1]
	return TranscriptPos{last.key, len(last.text)}
}
