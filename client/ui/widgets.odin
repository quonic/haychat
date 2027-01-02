package ui

import "core:math"
import SDL "vendor:sdl3"

SCROLL_WHEEL_STEP :: 48 // Logical points per wheel notch
SCROLLBAR_MIN_THUMB :: 24

Align :: enum u8 {
	Left,
	Center,
	Right,
}

// Draws a single line of text vertically centered in r and clipped to it (drawSingleLine).
label :: proc(
	ctx: ^Context,
	r: Rect,
	str: string,
	color: Color,
	font: FontID = .Regular,
	align: Align = .Left,
) {
	if len(str) == 0 || r.w <= 0 || r.h <= 0 {
		return
	}
	text := textGet(ctx, 0, font, str)
	x := r.x
	switch align {
	case .Left:
	case .Center:
		x += (r.w - textSize(text).x) / 2
	case .Right:
		x += r.w - textSize(text).x
	}
	automationText(ctx, r, text.str)
	drawSingleLine(ctx, r, x, text, color, font)
}

// Letters of some scripts reach out of a line at its top or bottom, and a label's row is often no
// higher than that. This is by how many pixels they may leave it: about an eighth of a line, 2, 3,
// 3 and 4 at 100, 125, 150 and 200 %, which is what Telugu, Kannada and Burmese need. A name with
// many marks on one letter gets no further over the names above and below it.
@(private)
labelRoom :: proc(line: f32) -> f32 {
	return math.floor((line + 1) / 8)
}

@(private = "file")
drawSingleLine :: proc(ctx: ^Context, r: Rect, x: f32, text: Text, color: Color, font: FontID) {
	line := lineHeight(ctx, font)
	height := max(textSize(text).y, line)
	top, bottom := r.y, r.y + r.h
	if room := min(math.ceil((height - r.h) / 2), labelRoom(line)); room > 0 {
		// Whole pixels: a clip rounds to more (applyClip).
		top, bottom = math.ceil(top - room), math.floor(bottom + room)
	}
	pushClip(ctx, {r.x, top, r.w, bottom - top})
	drawText(ctx, text, {x, r.y + (r.h - height) / 2}, color)
	popClip(ctx)
}

// A single line like label, but text wider than r ends in "…" instead of being cut mid letter.
// Automation still finds it by its whole text.
labelFitted :: proc(
	ctx: ^Context,
	r: Rect,
	str: string,
	color: Color,
	font: FontID = .Regular,
) {
	if len(str) == 0 || r.w <= 0 || r.h <= 0 {
		return
	}
	text := textGet(ctx, 0, font, str)
	automationText(ctx, r, text.str)
	if textSize(text).x > r.w {
		text = textGet(ctx, 0, font, textFitted(ctx, font, text.str, r.w))
	}
	drawSingleLine(ctx, r, r.x, text, color, font)
}

// Measures text wrapped to width, for laying out multi-line labels.
wrappedTextHeight :: proc(
	ctx: ^Context,
	str: string,
	width: f32,
	font: FontID = .Regular,
	kind := TextKind.Sentence,
) -> f32 {
	return textHeight(ctx, textGet(ctx, 0, font, str, width, kind))
}

// Draws text wrapped to the width of r, starting at its top.
wrappedLabel :: proc(
	ctx: ^Context,
	r: Rect,
	str: string,
	color: Color,
	font: FontID = .Regular,
	kind := TextKind.Sentence,
) {
	if len(str) == 0 {
		return
	}
	text := textGet(ctx, 0, font, str, r.w, kind)
	automationText(ctx, r, text.str)
	pushClip(ctx, r)
	drawText(ctx, text, Vec2{r.x, r.y}, color)
	popClip(ctx)
}

// A one pixel line along the top of r.
divider :: proc(ctx: ^Context, r: Rect) {
	fillRect(ctx, Rect{r.x, r.y, r.w, max(1, dp(ctx, 1))}, ctx.theme.border)
}

ButtonOptions :: struct {
	selected:   bool,
	align:      Align,
	font:       FontID,
	color:      Maybe(Color), // Label color; the theme foreground by default
	background: Maybe(Color), // Fill for a filled button; hover and press lighten it
}

// A flat button that highlights on hover. Returns true when clicked. It looks disabled while it
// is held back (guard.odin).
button :: proc(
	ctx: ^Context,
	id: ID,
	r: Rect,
	text: string,
	options: ButtonOptions = {},
) -> bool {
	it := interact(ctx, id, r)
	options := options
	if guardHolds(ctx) {
		options.color = ctx.theme.fgMuted
		if options.background != nil {
			options.background = ctx.theme.hover
		}
	}
	radius := dp(ctx, ctx.theme.cornerRadius)
	if it.hovered {
		ctx.wantCursor = .POINTER
	}
	if fill, filled := options.background.?; filled {
		fillRoundedRect(ctx, r, radius, fill)
		if it.hovered {
			// A translucent white overlay keeps the fill's hue while showing feedback.
			fillRoundedRect(ctx, r, radius, Color{255, 255, 255, it.held ? 56 : 28})
		}
	} else {
		background := Color{}
		if options.selected {
			background = ctx.theme.selected
		}
		if it.hovered {
			background = it.held ? ctx.theme.pressed : ctx.theme.hover
		}
		fillRoundedRect(ctx, r, radius, background)
	}
	color := options.color.? or_else ctx.theme.fg
	label(ctx, shrinkXY(r, dp(ctx, ctx.theme.padding), 0), text, color, options.font, options.align)
	return it.clicked
}

// Whether the pointer has rested on anchor for delayMS, with no button held. Until then it
// asks for a frame at the moment the delay ends, so the caller sees it without new input. One
// widget owns the hover at a time (the one under the pointer), shared with tooltips.
hoverHeld :: proc(ctx: ^Context, id: ID, anchor: Rect, delayMS: u64) -> bool {
	if !mouseOver(ctx, anchor) || ctx.active != 0 {
		return false
	}
	ctx.hoverSeen = true
	if ctx.hoverOwner != id {
		ctx.hoverOwner = id
		ctx.hoverStartMS = ctx.nowMS
	}
	showAt := ctx.hoverStartMS + delayMS
	if ctx.nowMS >= showAt {
		return true
	}
	requestFrameAt(ctx, showAt)
	return false
}

CHECKBOX_SIZE :: 16

// The square of a checkbox, CHECKBOX_SIZE wide. The row around it takes the click.
checkboxMark :: proc(ctx: ^Context, box: Rect, checked, enabled: bool) {
	radius := dp(ctx, 3)
	fillRoundedRect(ctx, box, radius, enabled ? ctx.theme.fgMuted : ctx.theme.border)
	inner := shrink(box, max(1, dp(ctx, 2)))
	fillRoundedRect(ctx, inner, radius, checked ? ctx.theme.primary : ctx.theme.elevated)
}

// Shows text next to anchor after the pointer has rested on it for a moment.
tooltip :: proc(ctx: ^Context, id: ID, anchor: Rect, text: string) {
	if hoverHeld(ctx, id, anchor, TOOLTIP_DELAY_MS) {
		ctx.tooltip = TooltipRequest{text, anchor}
	}
}

// Draws the frame's tooltip on top of everything else, kept inside the window.
drawTooltip :: proc(ctx: ^Context) {
	if len(ctx.tooltip.text) == 0 {
		return
	}
	text := textGet(ctx, 0, .Regular, ctx.tooltip.text, kind = .Lines)
	size := textSize(text)
	padding := dp(ctx, 6)
	anchor := ctx.tooltip.anchor
	box := Rect {
		anchor.x + anchor.w + dp(ctx, 6),
		anchor.y + (anchor.h - size.y) / 2 - padding,
		size.x + padding * 2,
		size.y + padding * 2,
	}
	box.x = clamp(box.x, 0, max(0, ctx.windowRect.w - box.w))
	box.y = clamp(box.y, 0, max(0, ctx.windowRect.h - box.h))
	_ = SDL.SetRenderClipRect(ctx.renderer, nil)
	fillRoundedRect(ctx, box, dp(ctx, ctx.theme.cornerRadius), ctx.theme.border)
	fillRoundedRect(
		ctx,
		shrink(box, max(1, dp(ctx, 1))),
		dp(ctx, ctx.theme.cornerRadius),
		ctx.theme.elevated,
	)
	drawText(ctx, text, Vec2{box.x + padding, box.y + padding}, ctx.theme.fg)
}

@(private = "file")
scrollThumbRect :: proc(ctx: ^Context, scroll: ^ScrollState, r: Rect) -> (Rect, bool) {
	maxOffset := scrollMaxOffset(scroll.contentH, scroll.viewH)
	if maxOffset <= 0 || r.h <= 0 {
		return {}, false
	}
	width := dp(ctx, ctx.theme.scrollbarW)
	thumbH := min(r.h, max(dp(ctx, SCROLLBAR_MIN_THUMB), r.h * r.h / scroll.contentH))
	thumbY := r.y + (r.h - thumbH) * scroll.offset / maxOffset
	return Rect{r.x + r.w - width - dp(ctx, 2), thumbY, width, thumbH}, true
}

// Begins a scrolling region over r whose content is contentH pixels tall. Returns the offset
// to subtract from content positions, in whole pixels: a touchpad scrolls by fractions, and lines
// that lie on different fractions of a pixel would each jump to the next one at another moment.
// Areas that follow the bottom pass their items (see scrollResolve). Every scrollBegin must be
// matched by scrollEnd.
scrollBegin :: proc(
	ctx: ^Context,
	id: ID,
	r: Rect,
	contentH: f32,
	items: []ScrollItem = nil,
	followBottom := false,
) -> f32 {
	scroll := scrollState(ctx, id)
	delta := scroll.pendingDelta
	scroll.pendingDelta = 0
	if ctx.input.wheel.y != 0 && mouseOver(ctx, r) {
		delta -= ctx.input.wheel.y * dp(ctx, SCROLL_WHEEL_STEP)
		// One area takes it: of areas within each other the outer one, whose scrollBegin runs
		// first.
		ctx.input.wheel.y = 0
	}
	scrollResolve(scroll, items, contentH, r.h, delta, followBottom)
	automationScrollArea(ctx, r, scroll.offset, scrollMaxOffset(contentH, r.h))

	// The thumb is handled before the content so a drag on it is not taken by a widget below.
	if thumb, hasThumb := scrollThumbRect(ctx, scroll, r); hasThumb {
		thumbID := ID(hashString(u64(id), "scrollbar"))
		grabArea := Rect{thumb.x - dp(ctx, 4), thumb.y, thumb.w + dp(ctx, 6), thumb.h}
		it := interact(ctx, thumbID, grabArea)
		if it.pressed {
			ctx.scrollDragGrab = ctx.input.mousePos.y - thumb.y
		}
		if it.held {
			track := r.h - thumb.h
			if track > 0 {
				maxOffset := scrollMaxOffset(scroll.contentH, scroll.viewH)
				target := (ctx.input.mousePos.y - ctx.scrollDragGrab - r.y) / track * maxOffset
				scroll.pendingDelta = clamp(target, 0, maxOffset) - scroll.offset
				if scroll.pendingDelta != 0 {
					requestFrame(ctx)
				}
			}
		}
	}

	pushClip(ctx, r)
	return math.round(scroll.offset)
}

scrollEnd :: proc(ctx: ^Context, id: ID, r: Rect) {
	popClip(ctx)
	scroll := scrollState(ctx, id)
	if thumb, hasThumb := scrollThumbRect(ctx, scroll, r); hasThumb {
		thumbID := ID(hashString(u64(id), "scrollbar"))
		color := ctx.theme.scrollbar
		if ctx.active == thumbID {
			color = ctx.theme.fgMuted
		}
		fillRoundedRect(ctx, thumb, thumb.w / 2, color)
	}
}

// Shows a scroll area from its start. Called before its scrollBegin, already in this frame.
scrollToTop :: proc(ctx: ^Context, id: ID) {
	scroll := scrollState(ctx, id)
	scroll.offset = 0
	scroll.pendingDelta = 0
}

// Moves a scroll area by delta pixels on the next frame.
scrollBy :: proc(ctx: ^Context, id: ID, delta: f32) {
	scroll := scrollState(ctx, id)
	scroll.pendingDelta += delta
	requestFrame(ctx)
}
