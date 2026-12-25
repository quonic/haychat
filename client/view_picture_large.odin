package client

import "core:fmt"
import "ui"
import SDL "vendor:sdl3"

// Draws the larger view of a picture (#142, picture_large.odin): a cover over the whole window, a
// bar of HayChat's own at the top, and the picture below it, never enlarged. The bar is always
// there and no picture reaches into it, so none can pass for a window of HayChat (P25).
//
// Esc, Close or a click beside the picture closes it, Left and Right or the arrows go to the
// conversation's other pictures that are in memory, and Space or a click on a GIF stops it or lets
// it play. Widget IDs for GUI automation (server ID, room ID or the peer's user ID, message ID, the
// file's index): picture-large is the picture, once there is one, and picture-large-decoded as well
// when it is no longer the chat's that stands in. The bar's have none of that:
// picture-large-close, picture-large-save, picture-large-cancel, picture-large-play,
// picture-large-older and picture-large-newer.

@(private = "file")
LARGE_PICTURE_COVER :: ui.Color{0x08, 0x09, 0x0b, 0xf2}
@(private = "file")
LARGE_PICTURE_MARGIN :: 12

@(private = "file")
largePictureOverlayID :: proc() -> ui.ID {
	return ui.idOf("picture-large-view")
}

// For the UI loop, between frames: whether something other than the larger view covers the chat, or
// the larger view itself is covered.
viewPicturesAreCovered :: proc(state: ^State, ctx: ^ui.Context) -> bool {
	if state.pictures.large.open {
		return !ui.overlayIsOnTop(ctx, largePictureOverlayID())
	}
	return ui.modalDrawn(ctx)
}

viewLargePicture :: proc(state: ^State, ctx: ^ui.Context) {
	large := &state.pictures.large
	if !large.open {
		return
	}
	large.screen = viewScreenSize(ctx)
	view, ok := buildLargePictureView(state)
	if !ok {
		return // the next poll closes it
	}
	overlayID := largePictureOverlayID()
	for event in ui.overlayEvents(ctx, overlayID) {
		key, isKey := event.(ui.KeyPress)
		if !isKey || !viewLargePictureKey(state, key, view) {
			continue
		}
		ui.requestFrame(ctx)
		// What it changed is drawn in this frame. One without the cover would show the chat for a
		// moment, and the next key or click would go there.
		view, ok = buildLargePictureView(state)
		if !ok {
			return // Esc has closed it
		}
	}

	window := ctx.windowRect
	ui.beginOverlay(ctx, overlayID, window)
	defer ui.endOverlay(ctx)
	ui.fillRect(ctx, window, LARGE_PICTURE_COVER)
	area := window
	bar := ui.cutTop(&area, ui.dp(ctx, HEADER_HEIGHT))
	ui.fillRect(ctx, bar, ctx.theme.surface)
	ui.divider(ctx, ui.cutTop(&area, max(1, ui.dp(ctx, 1))))
	// After the picture: its buttons can close the view or go on, and the picture's surface goes
	// with that.
	defer viewLargePictureBar(state, ctx, ui.shrinkXY(bar, ui.dp(ctx, 16), 0), view)

	ui.pushClip(ctx, area)
	defer ui.popClip(ctx)
	space := ui.shrink(area, ui.dp(ctx, LARGE_PICTURE_MARGIN))
	surface := view.surface
	if surface.handle == nil {
		large.drawn = {}
		ui.label(ctx, space, PICTURE_LOADING_TEXT, ctx.theme.fgMuted, align = .Center)
	} else {
		width, height := pictureFitSpace(
			surface.realWidth,
			surface.realHeight,
			space.w / ctx.scale,
			space.h / ctx.scale,
		)
		large.drawn = {width, height}
		rect := ui.drawPicture(
			ctx,
			(^SDL.Texture)(surface.handle),
			{f32(surface.width), f32(surface.height)},
			{width * ctx.scale, height * ctx.scale},
			space,
		)
		large.top = rect.y / ctx.scale
		ref := view.ref
		id :: proc(name: string, ref: AttachmentFileRef) -> ui.ID {
			return ui.idOf(name, ref.serverID, ref.conversationID, ref.messageID, ref.index)
		}
		if !view.waits {
			ui.automationWidget(ctx, id("picture-large-decoded", ref), rect)
		}
		it := ui.interact(ctx, id("picture-large", ref), rect)
		if view.motion != .None {
			if it.hovered {
				ctx.wantCursor = .POINTER
			}
			if it.clicked {
				State_togglePicture(state, ref)
				ui.requestFrame(ctx)
			}
		}
	}
	// Last: the picture has taken the presses on it. A double click on a small picture in the chat
	// opens the view, and its second half lands here: it must not close it again.
	ui.beginGuard(ctx, ui.idOf("picture-large-guard"))
	defer ui.endGuard(ctx)
	if ui.interact(ctx, ui.idOf("picture-large-cover"), area).clicked {
		State_closeLargePicture(state)
		ui.requestFrame(ctx)
	}
}

// Handles one key. Returns whether it changed anything.
@(private = "file")
viewLargePictureKey :: proc(state: ^State, key: ui.KeyPress, view: LargePictureView) -> bool {
	if key.mod & (SDL.KMOD_CTRL | SDL.KMOD_SHIFT | SDL.KMOD_ALT | SDL.KMOD_GUI) != {} {
		return false
	}
	switch key.key {
	case SDL.K_ESCAPE:
		State_closeLargePicture(state)
		// Held a little longer it must not go on to what is under the view.
		state.editHistoryEscHeld = true
		return true
	case SDL.K_LEFT, SDL.K_RIGHT:
		// One picture for each press. A held key would show 25 to 30 a second, and dark and bright
		// ones in turn would flash over the whole window, which nothing counts.
		return !key.repeat && viewLargePictureStep(state, key.key == SDL.K_LEFT)
	case SDL.K_SPACE:
		if view.motion != .None && !key.repeat {
			State_togglePicture(state, view.ref)
			return true
		}
	}
	return false
}

@(private = "file")
viewLargePictureStep :: proc(state: ^State, older: bool) -> bool {
	ref, found := State_largePictureBeside(state, older)
	if !found || !State_openLargePicture(state, ref) {
		return false
	}
	if state.filePick.active {
		// The keyboard is on it when the view closes.
		state.filePick = {
			active = true,
			ref    = ref,
			reveal = true,
		}
	}
	return true
}

@(private = "file")
viewLargePictureBar :: proc(
	state: ^State,
	ctx: ^ui.Context,
	bar: ui.Rect,
	view: LargePictureView,
) {
	bar := bar
	button :: proc(ctx: ^ui.Context, bar: ^ui.Rect, id: string, text: string, on := true) -> bool {
		textW := ui.textSize(ui.textGet(ctx, 0, .Regular, text)).x
		slot := ui.cutRight(bar, textW + ui.dp(ctx, ctx.theme.padding * 3))
		_ = ui.cutRight(bar, ui.dp(ctx, PANEL_PADDING))
		height := ui.dp(ctx, ROW_HEIGHT)
		rect := ui.Rect{slot.x, slot.y + (slot.h - height) / 2, slot.w, height}
		if !on {
			ui.label(ctx, rect, text, ctx.theme.border, align = .Center)
			return false
		}
		options := ui.ButtonOptions {
			align      = .Center,
			background = ctx.theme.hover,
		}
		return ui.button(ctx, ui.idOf(id), rect, text, options)
	}
	card, ref := view.card, view.ref
	changed := false
	if button(ctx, &bar, "picture-large-close", "Close") {
		State_closeLargePicture(state)
		changed = true
	}
	if card.canSave && button(ctx, &bar, "picture-large-save", "Save…") {
		viewSaveAttachment(state, ctx, ref)
		changed = true
	} else if card.canCancel && button(ctx, &bar, "picture-large-cancel", "Cancel") {
		State_cancelAttachmentSave(state, ref)
		changed = true
	}
	if view.motion != .None &&
	   button(ctx, &bar, "picture-large-play", PICTURE_MOTION_TEXTS[view.motion]) {
		State_togglePicture(state, ref)
		changed = true
	}
	if view.hasOlder || view.hasNewer {
		if button(ctx, &bar, "picture-large-newer", "›", view.hasNewer) {
			changed |= viewLargePictureStep(state, false)
		}
		if button(ctx, &bar, "picture-large-older", "‹", view.hasOlder) {
			changed |= viewLargePictureStep(state, true)
		}
	}
	if changed {
		ui.requestFrame(ctx)
	}

	// Who sent it, what it is called, and what its Save… says. The names are other people's words,
	// so each has a place of its own that it cannot leave.
	name :: proc(ctx: ^ui.Context, bar: ^ui.Rect, text: string, share: f32, font: ui.FontID) {
		width := ui.textSize(ui.textGet(ctx, 0, font, text)).x
		slot := ui.cutLeft(bar, min(width, bar.w * share))
		ui.labelFitted(ctx, slot, text, ctx.theme.fg, font)
		_ = ui.cutLeft(bar, ui.dp(ctx, 12))
	}
	name(ctx, &bar, view.sender, 0.35, .Bold)
	name(ctx, &bar, card.title, 0.6, .Regular)
	text, color := card.detail, ctx.theme.fgMuted
	switch {
	case len(card.status) > 0:
		text = card.status
		#partial switch card.state {
		case .Saved:
			color = ctx.theme.success
		case .Failed:
			color = ctx.theme.danger
		}
	case view.failed:
		text = fmt.tprintf("%s · %s", card.detail, LARGE_PICTURE_FAILED_TEXT)
	}
	ui.labelFitted(ctx, bar, text, color)
}

// The display the window is on, in pixels, or the window where that is larger or nobody knows.
@(private = "file")
viewScreenSize :: proc(ctx: ^ui.Context) -> PictureBox {
	size := PictureBox{int(ctx.windowRect.w), int(ctx.windowRect.h)}
	if ctx.window == nil {
		return size
	}
	mode := SDL.GetDesktopDisplayMode(SDL.GetDisplayForWindow(ctx.window))
	if mode != nil {
		size.width = max(size.width, int(f32(mode.w) * mode.pixel_density))
		size.height = max(size.height, int(f32(mode.h) * mode.pixel_density))
	}
	return size
}
