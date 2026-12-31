package ui

import SDL "vendor:sdl3"

// An overlay is drawn on top of everything else (a context menu, for example) and is modal
// while it is open:
//
// - The rect it had in the previous frame blocks the pointer for every widget drawn outside
//   it: mouseOver returns false for them while the pointer is inside that rect, so a click on
//   an overlay item never also reaches the row under it, and the wheel never scrolls a list
//   under it. The previous frame's rect is used because the widgets under the overlay are
//   drawn before it.
// - A press outside that rect is reported to the overlay (overlayPressedOutside) so it can
//   close. A left press is consumed there: it never reaches the widget under the pointer. A
//   right press is not, so a context menu can reopen on what was right-clicked.
// - Keyboard input goes to the overlay (overlayEvents) instead of the focused widget, so
//   Enter in a menu never also submits the text field under it.
//
// An overlay that is not drawn in a frame is closed from the next frame on. Draw overlays
// last in the frame, after every widget they cover.
//
// An overlay that is not modal (beginOverlay's modal = false, a popover) only covers what is
// under its rect: the pointer is blocked there, but a press outside it still reaches the widget
// under the pointer, and the keyboard stays with the focused widget.
//
// Of several overlays drawn in one frame the last one counts. The others are under it like
// everything else: a dialog that opens by itself while the user has one open waits below it.
//
// A panel (beginPanel) lies between the two: over the screen and under every overlay. It stays
// open while menus and dialogs come and go, so it is not one of the overlays, of which only the
// last counts. Its rect of the previous frame keeps the pointer (clicks of every button, hovering
// and the wheel) from what is under it; the keyboard and presses beside it are not its business.
// There is one panel at most, drawn after the screen and before the overlays.

OverlayState :: struct {
	id:           ID, // The overlay drawn last frame, 0 when none
	block:        Rect, // Its rect, which blocks the pointer this frame
	blocking:     bool,
	popover:      bool, // Not modal: it leaves the keyboard and the presses outside it
	nextID:       ID, // The overlay drawn this frame
	next:         Rect,
	nextPopover:  bool,
	drawing:      bool, // Between beginOverlay and endOverlay
	pressOutside: bool, // A button went down outside block this frame
	events:       [dynamic]InputEvent, // This frame's keyboard input, taken from the widgets
}

PanelState :: struct {
	block:   Rect, // Where the last frame drew the panel, which blocks the pointer this frame
	nextID:  ID, // The panel drawn this frame, 0 when none
	next:    Rect,
	drawing: bool, // Between beginPanel and endPanel
}

// Whether the overlay drawn last frame, at block, keeps the pointer at p from the widgets
// under it; onTop says that its own are being drawn. Pure, for tests.
overlayBlocks :: proc(block: Rect, blocking: bool, onTop: bool, p: Vec2) -> bool {
	return blocking && !onTop && contains(block, p)
}

// Whether the widgets drawn now are in the overlay that the last frame showed on top. When
// several are drawn, the last one covers the others, and they take no pointer through it.
@(private)
overlayOnTop :: proc(ctx: ^Context) -> bool {
	return ctx.overlay.drawing && overlayWasOpen(ctx, ctx.overlay.nextID)
}

// Called by beginFrame once input for the frame is complete.
@(private)
overlayBeginFrame :: proc(ctx: ^Context) {
	panel := &ctx.panel
	panel.block = panel.nextID != 0 ? panel.next : {}
	panel.nextID = 0
	panel.next = {}
	panel.drawing = false
	overlay := &ctx.overlay
	overlay.id = overlay.nextID
	overlay.block = overlay.next
	overlay.blocking = overlay.nextID != 0
	overlay.popover = overlay.nextPopover
	overlay.nextID = 0
	overlay.next = {}
	overlay.nextPopover = false
	overlay.drawing = false
	overlay.pressOutside = false
	clear(&overlay.events)
	if !overlay.blocking {
		return
	}
	input := &ctx.input
	pressed := input.mousePressed[.Left] || input.mousePressed[.Right] ||
		input.mousePressed[.Middle]
	if pressed && !(input.mouseInWindow && contains(overlay.block, input.mousePos)) {
		overlay.pressOutside = true
		if !overlay.popover && input.mousePressed[.Left] {
			ctx.pressConsumed = true
		}
	}
	if overlay.popover {
		return
	}
	append(&overlay.events, ..input.events[:])
	clear(&input.events)
}

// Starts drawing an overlay with this rect. Widgets drawn until endOverlay are not blocked by
// the overlay and are not clipped by whatever the caller had pushed.
beginOverlay :: proc(ctx: ^Context, id: ID, r: Rect, modal := true) {
	overlay := &ctx.overlay
	overlay.drawing = true
	overlay.nextID = id
	overlay.next = r
	overlay.nextPopover = !modal
	append(&ctx.clipStack, ctx.windowRect)
	_ = SDL.SetRenderClipRect(ctx.renderer, nil)
}

endOverlay :: proc(ctx: ^Context) {
	ctx.overlay.drawing = false
	popClip(ctx)
}

// Starts drawing the panel with this rect (see the top of the file). Widgets drawn until endPanel
// are over the screen, and an overlay still keeps the pointer from them.
beginPanel :: proc(ctx: ^Context, id: ID, r: Rect) {
	ctx.panel.drawing = true
	ctx.panel.nextID = id
	ctx.panel.next = r
	append(&ctx.clipStack, ctx.windowRect)
	_ = SDL.SetRenderClipRect(ctx.renderer, nil)
}

endPanel :: proc(ctx: ^Context) {
	ctx.panel.drawing = false
	popClip(ctx)
}

// Whether the panel keeps the pointer at p from the widgets drawn now.
@(private)
panelBlocks :: proc(ctx: ^Context, p: Vec2) -> bool {
	return !ctx.panel.drawing && !ctx.overlay.drawing && contains(ctx.panel.block, p)
}

// The overlay or panel that the widgets drawn now are in, 0 for the screen.
@(private)
layerDrawn :: proc(ctx: ^Context) -> ID {
	if ctx.overlay.drawing {
		return ctx.overlay.nextID
	}
	return ctx.panel.drawing ? ctx.panel.nextID : 0
}

// Whether an overlay was already drawn this frame. There is only one at a time (the last one
// drawn), so a popover gives way to a dialog that is drawn before it.
overlayDrawn :: proc(ctx: ^Context) -> bool {
	return ctx.overlay.nextID != 0
}

// Whether the last frame drew an overlay that takes all input. For the caller, between frames.
modalDrawn :: proc(ctx: ^Context) -> bool {
	return ctx.overlay.nextID != 0 && !ctx.overlay.nextPopover
}

// Whether the overlay with id is what the user has before them: the last one that the last frame
// drew. For the caller, between frames.
overlayIsOnTop :: proc(ctx: ^Context, id: ID) -> bool {
	return ctx.overlay.nextID == id
}

// Whether the overlay with id was open in the previous frame. A new overlay is not, so the
// press that opened it never counts as a press outside it.
overlayWasOpen :: proc(ctx: ^Context, id: ID) -> bool {
	return ctx.overlay.blocking && ctx.overlay.id == id
}

// Whether a button went down outside the overlay with id this frame (see the top of the file).
overlayPressedOutside :: proc(ctx: ^Context, id: ID) -> bool {
	return overlayWasOpen(ctx, id) && ctx.overlay.pressOutside
}

// The keyboard input the overlay with id took from the widgets this frame.
overlayEvents :: proc(ctx: ^Context, id: ID) -> []InputEvent {
	if !overlayWasOpen(ctx, id) {
		return nil
	}
	return ctx.overlay.events[:]
}

// Whether the right button went down over r this frame, inside the current clip and not under
// an overlay. Only the first widget that asks gets a given press, so nested areas do not both
// open a menu. The caller records what was right-clicked and opens its menu at
// ctx.input.mousePos. r is recorded for automation under id, like interact does.
contextMenuRequested :: proc(ctx: ^Context, id: ID, r: Rect) -> bool {
	automationWidget(ctx, id, r)
	if !ctx.input.mousePressed[.Right] || ctx.rightPressTaken || !mouseOver(ctx, r) {
		return false
	}
	ctx.rightPressTaken = true
	return true
}

// Hands the keyboard input the overlay with id took back to the widgets drawn inside it, so a
// text field in a dialog can be typed into. Call it between beginOverlay and endOverlay, before
// those widgets, after reading any keys the overlay itself handles (Escape).
overlayKeyboardToWidgets :: proc(ctx: ^Context, id: ID) {
	if !overlayWasOpen(ctx, id) {
		return
	}
	append(&ctx.input.events, ..ctx.overlay.events[:])
	clear(&ctx.overlay.events)
}
