package ui

import SDL "vendor:sdl3"

// A picture in the transcript: a card (TranscriptCard) with a picture instead of the icon and the
// lines of text. On top is a plate with a frame around the space the picture gets, and under it
// one line, as wide as the plate, with the file's name, its size or what a save says, and the
// card's buttons. Beside a small picture, what a save says is after the buttons. The frame
// is there in every state, so nothing in a picture can pass for a part of the window, and the row
// is as high while the picture loads, or when it cannot be shown, as with it.

// Logical points: what is around the picture, and the least a plate takes, which has to hold a
// button or a sentence.
TRANSCRIPT_PICTURE_MARGIN :: 4
TRANSCRIPT_PICTURE_MIN_WIDTH :: 240
TRANSCRIPT_PICTURE_MIN_HEIGHT :: 60
@(private = "file")
TRANSCRIPT_PICTURE_LINE_GAP :: 2
// Exactly behind the picture: a transparent one can be read on it whether it is drawn in black or
// in white.
TRANSCRIPT_PICTURE_BACKGROUND :: Color{0x75, 0x75, 0x75, 0xff}
// TranscriptResult.cardAction of the button in a picture's place, and of the picture itself.
TRANSCRIPT_PICTURE_BUTTON :: TRANSCRIPT_CARD_MAX_ACTIONS
TRANSCRIPT_PICTURE_CLICK :: TRANSCRIPT_PICTURE_BUTTON + 1

TranscriptPicture :: struct {
	id:          ID, // of what the plate shows now, for automation
	// The space it gets, in logical points. Only a narrow transcript makes it smaller.
	space:       Vec2,
	// Drawn in the middle of the space at this size (logical points, inside space). Borrowed.
	texture:     ^SDL.Texture,
	textureSize: Vec2,
	pixelSize:   Vec2, // the texture's own
	// What a click on it does. A text for it is on its corner, always or only while the pointer or
	// the keyboard is on the picture. 0 when a click does nothing.
	clickID:     ID,
	clickText:   string,
	clickHidden: bool,
	// Without a texture: a sentence, or a button with it (buttonID).
	text:        string,
	buttonID:    ID,
}

@(private)
TranscriptPictureLayout :: struct {
	plate:  Rect, // relative to the row
	space:  Rect, // the picture's, inside the plate
	line:   Rect,
	beside: Rect, // what is left of the row after the line
	shrink: f32, // the space's size against what it asked for
	size:   Vec2, // of the row
}

@(private)
transcriptPictureLayout :: proc(
	ctx: ^Context,
	picture: ^TranscriptPicture,
	wrapW: f32,
) -> (
	layout: TranscriptPictureLayout,
) {
	margin := dp(ctx, TRANSCRIPT_PICTURE_MARGIN)
	rowW := min(wrapW, dp(ctx, TRANSCRIPT_CARD_MAX_WIDTH) + margin * 2)
	spaceW, spaceH := dp(ctx, max(picture.space.x, 1)), dp(ctx, max(picture.space.y, 1))
	layout.shrink = clamp((rowW - margin * 2) / spaceW, 0, 1)
	width, height := spaceW * layout.shrink, spaceH * layout.shrink
	plate := wholePixel(
		{
			min(max(width + margin * 2, dp(ctx, TRANSCRIPT_PICTURE_MIN_WIDTH)), rowW),
			max(height + margin * 2, dp(ctx, TRANSCRIPT_PICTURE_MIN_HEIGHT)),
		},
	)
	layout.plate = {0, 0, plate.x, plate.y}
	layout.space = {(plate.x - width) / 2, (plate.y - height) / 2, width, height}
	lineY := plate.y + dp(ctx, TRANSCRIPT_PICTURE_LINE_GAP)
	layout.line = {0, lineY, plate.x, transcriptCardButtonHeight(ctx)}
	besideX := plate.x + dp(ctx, ctx.theme.padding)
	layout.beside = {besideX, lineY, max(rowW - besideX, 0), layout.line.h}
	layout.size = {rowW, lineY + layout.line.h}
	return
}

// Draws a picture in the middle of space, on the gray of its transparent parts. size is what it is
// to take, pixelSize what the texture has. Returns where it is.
drawPicture :: proc(
	ctx: ^Context,
	texture: ^SDL.Texture,
	pixelSize, size: Vec2,
	space: Rect,
) -> Rect {
	size := Vec2{min(size.x, space.w), min(size.y, space.h)}
	// Decoded for this very size, give or take what rounding did: one to one is sharp.
	if off := size - pixelSize; abs(off.x) <= 1 && abs(off.y) <= 1 {
		size = pixelSize
	}
	middle := wholePixel({space.x + (space.w - size.x) / 2, space.y + (space.h - size.y) / 2})
	target := Rect{middle.x, middle.y, max(size.x, 1), max(size.y, 1)}
	fillRect(ctx, target, TRANSCRIPT_PICTURE_BACKGROUND)
	rect := toFRect(target)
	_ = SDL.RenderTexture(ctx.renderer, texture, nil, &rect)
	return target
}

// Draws the row at position. Returns the index of the button clicked, TRANSCRIPT_PICTURE_BUTTON
// or TRANSCRIPT_PICTURE_CLICK, or -1.
@(private)
transcriptDrawPicture :: proc(ctx: ^Context, card: ^TranscriptCard, row: Rect) -> int {
	picture := card.picture
	layout := transcriptPictureLayout(ctx, picture, row.w)
	at :: proc(row, rect: Rect) -> Rect {
		return {row.x + rect.x, row.y + rect.y, rect.w, rect.h}
	}
	plate := at(row, layout.plate)
	space := at(row, layout.space)
	radius := dp(ctx, ctx.theme.cornerRadius)
	border := max(1, dp(ctx, 1))
	fillRoundedRect(ctx, plate, radius, card.selected ? ctx.theme.primary : ctx.theme.border)
	if card.selected {
		border = max(2, dp(ctx, 2))
	}
	fillRoundedRect(ctx, shrink(plate, border), radius, ctx.theme.elevated)
	automationWidget(ctx, card.id, row)

	clicked := -1
	switch {
	case picture.texture != nil:
		size := picture.textureSize * ctx.scale * layout.shrink
		target := drawPicture(ctx, picture.texture, picture.pixelSize, size, space)
		automationWidget(ctx, picture.id, target)
		if picture.clickID != 0 {
			// The whole space, so that a small picture and the text beside it are one thing.
			interaction := interact(ctx, picture.clickID, shrink(plate, border))
			if interaction.hovered {
				ctx.wantCursor = .POINTER
			}
			if interaction.clicked {
				clicked = TRANSCRIPT_PICTURE_CLICK
			}
			seen := !picture.clickHidden || interaction.hovered || card.selected
			if seen && len(picture.clickText) > 0 {
				padding := dp(ctx, 4)
				textW := textSize(textGet(ctx, 0, .Bold, picture.clickText)).x
				corner := Rect {
					plate.x + dp(ctx, TRANSCRIPT_PICTURE_MARGIN) + padding,
					plate.y + dp(ctx, TRANSCRIPT_PICTURE_MARGIN) + padding,
					textW + padding * 3,
					lineHeight(ctx, .Bold) + padding,
				}
				fillRoundedRect(ctx, corner, radius, ctx.theme.elevated)
				label(ctx, corner, picture.clickText, ctx.theme.fg, .Bold, .Center)
			}
		}
	case picture.buttonID != 0:
		padding := dp(ctx, ctx.theme.padding)
		buttonH := transcriptCardButtonHeight(ctx)
		width := textSize(textGet(ctx, 0, .Bold, picture.text)).x + padding * 3
		width = min(width, plate.w - dp(ctx, TRANSCRIPT_PICTURE_MARGIN) * 2)
		rect := Rect {
			plate.x + (plate.w - width) / 2,
			plate.y + (plate.h - buttonH) / 2,
			width,
			buttonH,
		}
		options := ButtonOptions {
			align      = .Center,
			font       = .Bold,
			background = ctx.theme.hover,
		}
		automationWidget(ctx, picture.id, plate)
		if button(ctx, picture.buttonID, rect, picture.text, options) {
			clicked = TRANSCRIPT_PICTURE_BUTTON
		}
	case:
		inner := shrink(plate, dp(ctx, TRANSCRIPT_PICTURE_MARGIN))
		width := textSize(textGet(ctx, 0, .Regular, picture.text)).x
		if width <= inner.w {
			label(ctx, inner, picture.text, ctx.theme.fgMuted, .Regular, .Center)
		} else {
			// In a narrow window it takes two lines.
			height := wrappedTextHeight(ctx, picture.text, inner.w)
			top := max((inner.h - height) / 2, 0)
			text := Rect{inner.x, inner.y + top, inner.w, inner.h - top}
			wrappedLabel(ctx, text, picture.text, ctx.theme.fgMuted)
		}
		automationWidget(ctx, picture.id, plate)
	}

	line := at(row, layout.line)
	if action := transcriptCardButtons(ctx, card, &line); action >= 0 {
		clicked = action
	}
	gap := dp(ctx, ctx.theme.padding)
	name, note, noteColor := card.title, card.detail, ctx.theme.fgMuted
	statusInLine := false
	if len(card.status) > 0 {
		// By the layout alone, so that it stays in one place while the buttons change.
		if layout.beside.w > layout.line.w * 2 / 3 {
			labelFitted(ctx, at(row, layout.beside), card.status, card.statusColor)
		} else {
			note, noteColor, statusInLine = card.status, card.statusColor, true
		}
	}
	// A long name gives way to its size, down to a third of the line, and to a long status wholly.
	room := line.w - textSize(textGet(ctx, 0, .Regular, note)).x - gap
	if room < line.w / 3 {
		room = statusInLine ? 0 : line.w / 3
	}
	if room > 0 {
		nameW := min(textSize(textGet(ctx, 0, .Regular, name)).x, room)
		labelFitted(ctx, cutLeft(&line, nameW), name, ctx.theme.fgMuted)
		_ = cutLeft(&line, gap)
	}
	labelFitted(ctx, line, note, noteColor)
	return clicked
}
