package ui

import SDL "vendor:sdl3"

// Holds back the buttons of something that appeared by itself (a link's question, a banner about
// a changed key), so that a click that was meant for what was there before does not answer it.
//
// Such buttons are drawn between beginGuard and endGuard. For GUARD_MS from the moment the first
// frame with them is on screen the widgets in between take no press, and buttons look disabled:
//
// - id names what the buttons act on. Under another id (a second link, another key) it is another
//   question, and is held back again. So is one that was off the screen for a frame, and one in
//   an overlay that another overlay covered.
// - A press counts by when its series of clicks began, not by when it is handled: the second half
//   of a double click that began too early does not count either, however late it comes. After an
//   ignored press the buttons stay disabled for another GUARD_MS, so they never look ready while
//   they ignore a click.
// - A button that was pressed before and is still held down is let go.
// - They all start again when the window gets the focus. Whatever brought it to the front, a click
//   that was meant for the window that was there must not answer a question that was open before
//   (#311: on Windows the system does it by itself when another program's window closes). A click
//   that itself brings the window there does not count either; the user sees that and clicks again.
//
// What the user opened needs no guard, except where the second half of a double click would close
// it again, and neither does a button that changes nothing (Cancel).
// Buttons cannot be reached with the keyboard. A dialog that takes a key for a button inside a
// guard must ask guardHolds first and leave repeated presses out.

GUARD_MS :: 500

@(private)
Guard :: struct {
	frame:   u64, // The last frame it was drawn in
	fresh:   bool, // Its time starts once this frame is on screen
	untilMS: u64,
}

// The guard between beginGuard and endGuard.
@(private)
GuardScope :: struct {
	id:      ID, // 0 outside
	untilMS: u64,
}

// The time that the UI goes by, in milliseconds. A script can stop it (automation.odin).
clockMS :: proc(ctx: ^Context) -> u64 {
	return automationClock(ctx, u64(SDL.GetTicks()))
}

beginGuard :: proc(ctx: ^Context, id: ID) {
	_, guard, isNew, _ := map_entry(&ctx.guards, id)
	if isNew || (ctx.overlay.drawing && !overlayOnTop(ctx)) {
		guard.fresh = true
	}
	guard.frame = ctx.frame
	ctx.guardScope = {id, guard.fresh ? NO_DEADLINE : guard.untilMS}
}

endGuard :: proc(ctx: ^Context) {
	ctx.guardScope = {}
}

// Whether the widgets drawn now are held back. False outside a guard.
guardHolds :: proc(ctx: ^Context) -> bool {
	return ctx.guardScope.id != 0 && ctx.nowMS < ctx.guardScope.untilMS
}

// Holds everything guarded back again, from the next frame on (handleEvent).
@(private)
restartGuards :: proc(ctx: ^Context) {
	for _, &guard in ctx.guards {
		guard.fresh = true
	}
	requestFrame(ctx)
}

// Called by interact for each widget: whether it is held back. over says that the pointer is on
// it; a press there that does not count ends here.
@(private)
guardInteract :: proc(ctx: ^Context, id: ID, over: bool) -> bool {
	scope := &ctx.guardScope
	if scope.id == 0 {
		return false
	}
	pressed := over && ctx.input.mousePressed[.Left] && !ctx.pressConsumed
	if pressed && ctx.pressBeganMS < scope.untilMS {
		ctx.pressConsumed = true
		if guard, ok := &ctx.guards[scope.id]; ok && !guard.fresh {
			guard.untilMS = max(guard.untilMS, ctx.nowMS + GUARD_MS)
			scope.untilMS = guard.untilMS
		}
	}
	held := guardHolds(ctx)
	if held && ctx.active == id {
		ctx.active = 0
	}
	return held
}

// Called by endFrame once the frame is on screen: starts the time of what it showed for the first
// time, asks for the frame in which the buttons are ready, and forgets what was not drawn.
@(private)
guardsEndFrame :: proc(ctx: ^Context) {
	if len(ctx.guards) == 0 {
		return
	}
	now := clockMS(ctx)
	gone := make([dynamic]ID, context.temp_allocator)
	for id, &guard in ctx.guards {
		if guard.frame != ctx.frame {
			append(&gone, id)
			continue
		}
		if guard.fresh {
			guard.fresh = false
			guard.untilMS = now + GUARD_MS
		}
		if ctx.nowMS < guard.untilMS {
			requestFrameAt(ctx, guard.untilMS)
		}
	}
	for id in gone {
		delete_key(&ctx.guards, id)
	}
}
