package ui

import "core:strings"
import SDL "vendor:sdl3"

// Automation support for scripted UI drivers (the client's --ui-script mode). While
// ctx.automation is set, every frame records the strings its widgets draw and the rects that
// widgets hit-test, so a driver can find "the button labelled X" and click its centre, wait
// until a text appears, or capture the rendered frame. With ctx.automation nil (the normal
// app) every hook is a single nil check.

// One string drawn in the last frame. rect is the visible part of the area it was drawn in,
// in render pixels; the string lives in Automation.textBytes at [offset, offset + length).
DrawnText :: struct {
	offset: int,
	length: int,
	rect:   Rect,
}

// The visible hit-test area a widget passed to interact in the last frame, in render pixels.
WidgetRect :: struct {
	id:      ID,
	rect:    Rect,
	held:    bool, // Held back: it appeared by itself a moment ago (guard.odin)
	overlay: ID, // The overlay or panel it was drawn in, 0 for none
}

// A scroll area drawn in the last frame: its visible part, how far it is scrolled and how far it
// can be, in render pixels.
ScrollArea :: struct {
	rect:      Rect,
	offset:    f32,
	maxOffset: f32,
	overlay:   ID, // The overlay or panel it was drawn in, 0 for none
}

CaptureStatus :: enum u8 {
	None,
	Pending, // Taken at the end of the next frame, before it is presented
	Done,
	Failed,
}

Automation :: struct {
	// Per-frame records, cleared at the start of every frame. The strings are copied because
	// widgets often draw temp-allocated text that is freed before a driver looks at it.
	textBytes:     [dynamic]u8,
	texts:         [dynamic]DrawnText,
	widgets:       [dynamic]WidgetRect,
	scrollAreas:   [dynamic]ScrollArea,
	capturePath:   string, // Owned
	captureStatus: CaptureStatus,
	captureError:  string, // Owned
	// The clock a script controls: the UI's time is SDL's plus clockOffsetMS, or clockHeldMS
	// while it stands still.
	clockHeld:     bool,
	clockHeldMS:   u64,
	clockOffsetMS: i64,
}

// Turns recording on. destroy frees it.
enableAutomation :: proc(ctx: ^Context) {
	if ctx.automation == nil {
		ctx.automation = new(Automation)
	}
}

Automation_destroy :: proc(automation: ^Automation) {
	if automation == nil {
		return
	}
	delete(automation.textBytes)
	delete(automation.texts)
	delete(automation.widgets)
	delete(automation.scrollAreas)
	delete(automation.capturePath)
	delete(automation.captureError)
	free(automation)
}

Automation_clearFrame :: proc(automation: ^Automation) {
	clear(&automation.textBytes)
	clear(&automation.texts)
	clear(&automation.widgets)
	clear(&automation.scrollAreas)
}

// Records str as drawn in r, clipped to clip. Text that is entirely clipped away (scrolled out
// of a list, for example) is not on screen and is not recorded.
Automation_recordText :: proc(automation: ^Automation, r: Rect, clip: Rect, str: string) {
	visible := intersect(r, clip)
	if len(str) == 0 || visible.w <= 0 || visible.h <= 0 {
		return
	}
	offset := len(automation.textBytes)
	append(&automation.textBytes, str)
	append(&automation.texts, DrawnText{offset, len(str), visible})
}

Automation_recordWidget :: proc(
	automation: ^Automation,
	id: ID,
	r: Rect,
	clip: Rect,
	held := false,
	overlay: ID = 0,
) {
	visible := intersect(r, clip)
	if visible.w <= 0 || visible.h <= 0 {
		return
	}
	append(&automation.widgets, WidgetRect{id, visible, held, overlay})
}

Automation_recordScrollArea :: proc(
	automation: ^Automation,
	r: Rect,
	clip: Rect,
	offset, maxOffset: f32,
	overlay: ID = 0,
) {
	visible := intersect(r, clip)
	if visible.w <= 0 || visible.h <= 0 {
		return
	}
	append(&automation.scrollAreas, ScrollArea{visible, offset, maxOffset, overlay})
}

Automation_text :: proc(automation: ^Automation, drawn: DrawnText) -> string {
	return string(automation.textBytes[drawn.offset:drawn.offset + drawn.length])
}

// Returns how many times text was drawn in the last frame.
Automation_countText :: proc(automation: ^Automation, text: string) -> int {
	count := 0
	for drawn in automation.texts {
		if Automation_text(automation, drawn) == text {
			count += 1
		}
	}
	return count
}

rectCentre :: proc(r: Rect) -> Vec2 {
	return Vec2{r.x + r.w / 2, r.y + r.h / 2}
}

@(private = "file")
Automation_overWidget :: proc(automation: ^Automation, p: Vec2) -> bool {
	for widget in automation.widgets {
		if contains(widget.rect, p) {
			return true
		}
	}
	return false
}

// Finds where to click to hit the widget showing text: the centre of the most recently drawn
// occurrence that lies on a widget, so a sidebar row wins over a header that repeats its
// label. Falls back to the most recent occurrence when none lies on a widget.
Automation_findText :: proc(automation: ^Automation, text: string) -> (Rect, bool) {
	fallback := -1
	#reverse for drawn, index in automation.texts {
		if Automation_text(automation, drawn) != text {
			continue
		}
		if Automation_overWidget(automation, rectCentre(drawn.rect)) {
			return drawn.rect, true
		}
		if fallback < 0 {
			fallback = index
		}
	}
	if fallback < 0 {
		return {}, false
	}
	return automation.texts[fallback].rect, true
}

// The scroll area that a turn of the wheel at p moves. An overlay keeps the wheel from what is
// under it, and of areas within each other the outer one, drawn first, takes it. A panel does so
// too, which this does not know: a script's scroll-until has to point beside it.
Automation_scrollAreaAt :: proc(
	automation: ^Automation,
	p: Vec2,
	topOverlay: ID,
	topRect: Rect,
) -> (
	ScrollArea,
	bool,
) {
	overlay := topOverlay != 0 && contains(topRect, p) ? topOverlay : 0
	for area in automation.scrollAreas {
		if area.overlay == overlay && contains(area.rect, p) {
			return area, true
		}
	}
	return {}, false
}

// The occurrence of text in area that is nearest to its middle. Of the same button in many rows
// it stays the one that was scrolled to while others come into view.
Automation_findTextInArea :: proc(
	automation: ^Automation,
	text: string,
	area: Rect,
) -> (
	nearest: Rect,
	found: bool,
) {
	middle := rectCentre(area).y
	for drawn in automation.texts {
		if Automation_text(automation, drawn) != text || !contains(area, rectCentre(drawn.rect)) {
			continue
		}
		distance := abs(rectCentre(drawn.rect).y - middle)
		if !found || distance < abs(rectCentre(nearest).y - middle) {
			nearest, found = drawn.rect, true
		}
	}
	return
}

// Whether a press at p would do nothing because the widget there is held back (guard.odin). What
// was drawn last there says which overlay is on top. Within it any widget counts: a button takes
// its press before the row or chip around it, which may be drawn after it.
Automation_heldAt :: proc(automation: ^Automation, p: Vec2) -> bool {
	overlay: ID
	found := false
	#reverse for widget in automation.widgets {
		if !contains(widget.rect, p) {
			continue
		}
		if !found {
			overlay = widget.overlay
			found = true
		}
		if widget.held && widget.overlay == overlay {
			return true
		}
	}
	return false
}

// Stops the UI's clock where it is, so that nothing times out however slow the machine is.
Automation_holdClock :: proc(automation: ^Automation) {
	if !automation.clockHeld {
		automation.clockHeldMS = u64(i64(SDL.GetTicks()) + automation.clockOffsetMS)
		automation.clockHeld = true
	}
}

// Moves a clock that is held on by ms. False when it is not.
Automation_advanceClock :: proc(automation: ^Automation, ms: u64) -> bool {
	if automation.clockHeld {
		automation.clockHeldMS += ms
	}
	return automation.clockHeld
}

// Lets the clock run on from where it stands.
Automation_runClock :: proc(automation: ^Automation) {
	if automation.clockHeld {
		automation.clockOffsetMS = i64(automation.clockHeldMS) - i64(SDL.GetTicks())
		automation.clockHeld = false
	}
}

// What the UI's clock shows for SDL's time ms.
@(private)
automationClock :: proc(ctx: ^Context, ms: u64) -> u64 {
	automation := ctx.automation
	if automation == nil {
		return ms
	}
	if automation.clockHeld {
		return automation.clockHeldMS
	}
	return u64(i64(ms) + automation.clockOffsetMS)
}

// Finds the most recently drawn hit-test area of the widget with id.
Automation_findWidget :: proc(automation: ^Automation, id: ID) -> (Rect, bool) {
	#reverse for widget in automation.widgets {
		if widget.id == id {
			return widget.rect, true
		}
	}
	return {}, false
}

// Asks for the next frame to be written to path as a BMP file before it is presented. The
// result is read with captureResult once that frame has been drawn.
requestCapture :: proc(ctx: ^Context, path: string) {
	automation := ctx.automation
	if automation == nil {
		return
	}
	delete(automation.capturePath)
	delete(automation.captureError)
	automation.capturePath = strings.clone(path)
	automation.captureError = ""
	automation.captureStatus = .Pending
	requestFrame(ctx)
}

// Returns the state of the last requested capture. message is borrowed and set on failure.
captureResult :: proc(ctx: ^Context) -> (status: CaptureStatus, message: string) {
	if ctx.automation == nil {
		return .None, ""
	}
	return ctx.automation.captureStatus, ctx.automation.captureError
}

// Reads back the finished frame. Called by endFrame before RenderPresent, because the back
// buffer is undefined after presenting.
@(private)
automationCapture :: proc(ctx: ^Context) {
	automation := ctx.automation
	if automation.captureStatus != .Pending {
		return
	}
	automation.captureStatus = .Failed
	surface := SDL.RenderReadPixels(ctx.renderer, nil)
	if surface == nil {
		automation.captureError = strings.clone_from_cstring(SDL.GetError())
		return
	}
	defer SDL.DestroySurface(surface)
	path := strings.clone_to_cstring(automation.capturePath, context.temp_allocator)
	if !SDL.SaveBMP(surface, path) {
		automation.captureError = strings.clone_from_cstring(SDL.GetError())
		return
	}
	automation.captureStatus = .Done
}

// Hooks for the widgets. Each costs one nil check while automation is off.

@(private)
automationText :: #force_inline proc(ctx: ^Context, r: Rect, str: string) {
	if ctx.automation != nil {
		Automation_recordText(ctx.automation, r, currentClip(ctx), str)
	}
}

@(private)
automationScrollArea :: #force_inline proc(ctx: ^Context, r: Rect, offset, maxOffset: f32) {
	if ctx.automation != nil {
		overlay := layerDrawn(ctx)
		clip := currentClip(ctx)
		Automation_recordScrollArea(ctx.automation, r, clip, offset, maxOffset, overlay)
	}
}

automationWidget :: #force_inline proc(ctx: ^Context, id: ID, r: Rect) {
	if ctx.automation != nil {
		overlay := layerDrawn(ctx)
		held := guardHolds(ctx)
		Automation_recordWidget(ctx.automation, id, r, currentClip(ctx), held, overlay)
	}
}
