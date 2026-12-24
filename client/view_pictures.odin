package client

import "../common"
import "core:slice"
import "core:time"
import "picturehost"
import "ui"
import SDL "vendor:sdl3"

// Draws a message's pictures (#142, picture_show.odin) in the transcript, tells pictures.odin which
// ones are in view, and gives the keyboard a way to a message's files. Widget IDs for GUI
// automation, rooms first and direct conversations second (server ID, room ID or the peer's user
// ID, message ID, the file's index), beside those of a file card (view_attachments.odin), which a
// picture has as well:
//
// - room-file-picture / dm-file-picture: the picture itself, once it is drawn;
// - room-file-picture-loading / dm-file-picture-loading and room-file-picture-failed /
//   dm-file-picture-failed: the plate while it loads, and when it says why there is no picture;
// - room-file-picture-waiting / dm-file-picture-waiting: the plate with the button
//   room-file-picture-show / dm-file-picture-show;
// - room-file-picture-larger / dm-file-picture-larger: a picture that does not move, to be clicked
//   for the larger view (view_picture_large.odin);
// - room-file-picture-pause / dm-file-picture-pause and room-file-picture-play /
//   dm-file-picture-play: a GIF that plays and one that stands still, to be clicked.

// On a GIF and in its menu: what a click does.
PICTURE_MOTION_TEXTS := [PictureMotion]string {
	.None    = "",
	.Plays   = "Pause GIF",
	.Stands  = "Play GIF",
	.Flashes = "Play flashing GIF",
}

// The file of a conversation the keyboard is on (viewFilePickKeys).
FilePick :: struct {
	active: bool,
	ref:    AttachmentFileRef,
	reveal: bool, // scroll it into view
	menu:   bool, // open its menu once it is there
}

// ── Pictures ─────────────────────────────────────────────────────

@(private = "file")
pictureWidgetID :: proc(ref: AttachmentFileRef, room, direct: string) -> ui.ID {
	return ui.idOf(
		ref.kind == .Room ? room : direct,
		ref.serverID,
		ref.conversationID,
		ref.messageID,
		ref.index,
	)
}

// The part of a transcript card that a picture's row draws (temp).
transcriptPicture :: proc(row: PictureRow, ref: AttachmentFileRef) -> ^ui.TranscriptPicture {
	result := new(ui.TranscriptPicture, context.temp_allocator)
	result.space = {row.width, row.height}
	switch row.state {
	case .Shown:
		result.id = pictureWidgetID(ref, "room-file-picture", "dm-file-picture")
		result.texture = (^SDL.Texture)(row.surface.handle)
		width, height := pictureFitSpace(
			row.surface.realWidth,
			row.surface.realHeight,
			row.width,
			row.height,
		)
		result.textureSize = {width, height}
		result.pixelSize = {f32(row.surface.width), f32(row.surface.height)}
		result.clickText = PICTURE_MOTION_TEXTS[row.motion]
		switch row.motion {
		case .None:
			result.clickID = pictureWidgetID(
				ref,
				"room-file-picture-larger",
				"dm-file-picture-larger",
			)
		case .Plays:
			result.clickID = pictureWidgetID(
				ref,
				"room-file-picture-pause",
				"dm-file-picture-pause",
			)
			result.clickHidden = true
		case .Stands, .Flashes:
			result.clickID = pictureWidgetID(ref, "room-file-picture-play", "dm-file-picture-play")
		}
	case .Loading:
		result.id = pictureWidgetID(ref, "room-file-picture-loading", "dm-file-picture-loading")
		result.text = row.text
	case .Problem:
		result.id = pictureWidgetID(ref, "room-file-picture-failed", "dm-file-picture-failed")
		result.text = row.text
	case .Waiting:
		result.id = pictureWidgetID(ref, "room-file-picture-waiting", "dm-file-picture-waiting")
		result.text = row.text
		result.buttonID = pictureWidgetID(ref, "room-file-picture-show", "dm-file-picture-show")
	}
	return result
}

// At the start of a frame: nothing is in view until a transcript says so.
viewPicturesBeginFrame :: proc(state: ^State, ctx: ^ui.Context) {
	clear(&state.pictures.drawn)
	clear(&state.pictures.halfInView)
	state.pictures.scale = ctx.scale
}

// After a transcript was drawn: its pictures that are in view or near it.
viewTranscriptPictures :: proc(
	state: ^State,
	result: ui.TranscriptResult,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) {
	note :: proc(refs: ^[dynamic]AttachmentFileRef, keys: []u64, conversation: AttachmentFileRef) {
		for key in keys {
			ref := conversation
			messageID, slot := transcriptUnitDecode(key)
			ref.messageID = messageID
			ref.index = slot - TRANSCRIPT_SLOT_FIRST_CARD
			append(refs, ref)
		}
	}
	conversation := AttachmentFileRef {
		serverID       = serverID,
		kind           = kind,
		conversationID = conversationID,
	}
	note(&state.pictures.drawn, result.nearPictures, conversation)
	seen := &state.pictures.halfInView
	before := len(seen)
	note(seen, result.seenPictures, conversation)
	for ref, index in seen[before:] {
		if load := State_picture(state, ref); load != nil {
			load.top = result.seenTops[index] / state.pictures.scale
		}
	}
}

// Once per turn of the loop, after its frame: the pictures that frame drew are in view, and none
// are while nobody can see the window. watched says that the user works in the window and that
// nothing covers the chat, without which no GIF plays. Returns how long until something is to be
// done, 0 when the view already shows something else, or -1.
State_updatePicturesInView :: proc(
	state: ^State,
	windowShown: bool,
	watched: bool,
	now: time.Tick,
) -> time.Duration {
	if large := &state.pictures.large; large.open {
		// It covers the chat, whose pictures stay in view for when it closes.
		if !slice.contains(state.pictures.drawn[:], large.ref) {
			append(&state.pictures.drawn, large.ref)
		}
		clear(&state.pictures.halfInView)
		append(&state.pictures.halfInView, large.ref)
	}
	State_setPicturesInView(state, windowShown ? state.pictures.drawn[:] : nil, now)
	State_updatePlayingPictures(state, windowShown && watched, now)
	if state.pictures.news {
		return 0
	}
	wait := State_picturesWait(state, now)
	players := State_picturesPlayersWait(state, now)
	if players >= 0 && (wait < 0 || players < wait) {
		wait = players
	}
	return wait
}

// ── The keyboard ─────────────────────────────────────────────────

// Before a conversation's composer is drawn, whatever has the keyboard: Alt+Up goes to the
// conversation's newest file, and again to the one before it, Alt+Down back. On a file, Enter opens
// the larger view of a picture that is there, and otherwise does what its button does (Show
// picture, Save… or Cancel), Shift+F10 or the menu key opens its menu,
// and Esc leaves it. Any other key leaves it too and goes where it always goes, so typing goes on
// in the composer, where the focus stays.
viewFilePickKeys :: proc(
	state: ^State,
	ctx: ^ui.Context,
	lines: []TranscriptLine,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) {
	pick := &state.filePick
	if pick.active {
		input := &ctx.input
		here :=
			pick.ref.serverID == serverID &&
			pick.ref.kind == kind &&
			pick.ref.conversationID == conversationID
		if !here ||
		   filePickCard(lines, pick.ref) == nil ||
		   input.mousePressed[.Left] ||
		   input.mousePressed[.Right] {
			pick^ = {}
		}
	}
	if len(ctx.preedit) > 0 {
		// The keys belong to the input method.
		return
	}
	for index := 0; index < len(ctx.input.events); {
		key, isKey := ctx.input.events[index].(ui.KeyPress)
		if !isKey {
			pick^ = {}
			index += 1
			continue
		}
		if !viewFilePickKey(state, ctx, key, lines, {serverID, kind, conversationID, 0, 0, 0}) {
			index += 1
			continue
		}
		ordered_remove(&ctx.input.events, index)
		ui.requestFrame(ctx)
	}
}

// Handles one key. Returns whether it was one of the pick's.
@(private = "file")
viewFilePickKey :: proc(
	state: ^State,
	ctx: ^ui.Context,
	key: ui.KeyPress,
	lines: []TranscriptLine,
	conversation: AttachmentFileRef,
) -> bool {
	pick := &state.filePick
	alt := key.mod & SDL.KMOD_ALT != {}
	shift := key.mod & SDL.KMOD_SHIFT != {}
	other := key.mod & (SDL.KMOD_CTRL | SDL.KMOD_GUI) != {}
	if alt && !shift && !other && (key.key == SDL.K_UP || key.key == SDL.K_DOWN) {
		ref, found := filePickStep(
			lines,
			pick.active ? pick.ref : conversation,
			pick.active,
			key.key == SDL.K_UP,
		)
		switch {
		case found:
			State_closeEditHistory(state)
			pick^ = {
				active = true,
				ref    = ref,
				reveal = true,
			}
		case pick.active && key.key == SDL.K_DOWN:
			// Past the newest one.
			pick^ = {}
		case !pick.active:
			return false
		}
		return true
	}
	if !pick.active {
		return false
	}
	switch key.key {
	case SDL.K_LSHIFT, SDL.K_RSHIFT, SDL.K_LCTRL, SDL.K_RCTRL, SDL.K_LALT, SDL.K_RALT:
		return false
	case SDL.K_ESCAPE:
		pick^ = {}
		// Held a little longer it must not go on to cancel an inline edit
		// (viewEditHistoryBeginFrame).
		state.editHistoryEscHeld = true
		return true
	case SDL.K_RETURN, SDL.K_KP_ENTER:
		if !alt && !shift && !other {
			if !key.repeat {
				if !State_openLargePicture(state, pick.ref) {
					viewFileCardAction(state, ctx, filePickCard(lines, pick.ref)^, pick.ref)
				}
			}
			return true
		}
	case SDL.K_F10:
		if shift && !alt && !other {
			pick.menu = true
			pick.reveal = true
			return true
		}
	case SDL.K_APPLICATION, SDL.K_MENU:
		pick.menu = true
		pick.reveal = true
		return true
	}
	pick^ = {}
	return false
}

@(private = "file")
filePickCard :: proc(lines: []TranscriptLine, ref: AttachmentFileRef) -> ^FileCardView {
	for line in lines {
		if line.messageID != ref.messageID {
			continue
		}
		for &card in line.cards {
			if card.index == ref.index {
				return &card
			}
		}
	}
	return nil
}

// The file before (older) or after the one from names, in the order they stand in; without one,
// the newest.
filePickStep :: proc(
	lines: []TranscriptLine,
	from: AttachmentFileRef,
	hasFrom: bool,
	older: bool,
) -> (
	next: AttachmentFileRef,
	found: bool,
) {
	next = from
	passed := false
	for line in lines {
		for card in line.cards {
			if hasFrom && line.messageID == from.messageID && card.index == from.index {
				if older {
					return
				}
				passed = true
				continue
			}
			if older || passed {
				next.messageID = line.messageID
				next.index = card.index
				found = true
				if passed {
					return
				}
			}
		}
	}
	return
}

// The card the transcript follows (ui.transcript's track), 0 without one, and whether to scroll it
// into view.
viewFilePickCard :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> (
	cardID: ui.ID,
	reveal: bool,
) {
	pick := &state.filePick
	if !pick.active ||
	   pick.ref.serverID != serverID ||
	   pick.ref.kind != kind ||
	   pick.ref.conversationID != conversationID {
		return
	}
	return fileCardID(pick.ref), pick.reveal
}

// After the transcript was drawn: a menu the keyboard asked for opens at the file.
viewFilePickDrawn :: proc(state: ^State, ctx: ^ui.Context, result: ui.TranscriptResult) {
	pick := &state.filePick
	if !pick.active || !result.trackedShown {
		return
	}
	pick.reveal = false
	if pick.menu {
		pick.menu = false
		ref := pick.ref
		rect := result.trackedRect
		State_requestContextMenu(
			state,
			AttachmentMenuTarget {
				ref.serverID,
				ref.kind,
				ref.conversationID,
				ref.messageID,
				ref.index,
			},
			{rect.x + ui.dp(ctx, PANEL_PADDING), max(rect.y, 0) + ui.dp(ctx, PANEL_PADDING)},
		)
	}
}

// ── Settings → General ───────────────────────────────────────────

SETTINGS_PICTURES_LABEL :: "Load pictures automatically"
SETTINGS_PICTURES_NOTE ::
	"Pictures of up to 10 MB load as you scroll to them, and larger ones when you ask. So the " +
	"server can tell that you are at the screen and which messages you look at. Off, every " +
	"picture has a button."
#assert(PICTURE_AUTO_BYTES_MAX == 10 * 1024 * 1024)
SETTINGS_PICTURES_PLAY_LABEL :: "Play GIFs"
SETTINGS_PICTURES_PLAY_NOTE ::
	"GIFs play while they are in view and you work in this window. A click on one stops it or " +
	"lets it play. One that flashes more than three times a second stops by itself."
SETTINGS_PICTURES_PLAY_REDUCED :: "Your desktop is set to reduce motion."

PictureSettingsClick :: enum u8 {
	None,
	Load,
	Play,
}

// The switches, and why there are no pictures on this computer when there are none. They apply at
// once. Returns which one was clicked.
viewPictureSettings :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
) -> (
	clicked: PictureSettingsClick,
) {
	settingsLabel(ctx, column, "Pictures")
	if adminCheckbox(
		ctx,
		column,
		ui.idOf("settings-pictures-load"),
		SETTINGS_PICTURES_LABEL,
		Config_pictureAutoLoad(state.config),
		true,
	) {
		clicked = .Load
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	settingsWrapped(ctx, column, SETTINGS_PICTURES_NOTE, ctx.theme.fgMuted)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	if adminCheckbox(
		ctx,
		column,
		ui.idOf("settings-pictures-play"),
		SETTINGS_PICTURES_PLAY_LABEL,
		State_picturesPlay(state),
		true,
	) {
		clicked = .Play
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	settingsWrapped(ctx, column, SETTINGS_PICTURES_PLAY_NOTE, ctx.theme.fgMuted)
	if state.pictures.motionReduced {
		settingsWrapped(ctx, column, SETTINGS_PICTURES_PLAY_REDUCED, ctx.theme.fgMuted)
	}
	#partial switch status := State_pictureStatusNow(state); status {
	case .NotChecked, .Checking, .Ready:
	case:
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		settingsWrapped(ctx, column, picturehost.STATUS_TEXTS[status], ctx.theme.warning)
	}
	return clicked
}
