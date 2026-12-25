package client

// The larger view of a picture (#142, docs/plan/2026-12-24-image-previews.md section 7, P18): one
// picture of the conversation over the whole window. view_picture_large.odin draws it.
//
// - It shows only what the chat shows already: State_openLargePicture takes a picture that is
//   there, and it closes as soon as that goes, whatever took it (State_checkLargePicture, in every
//   poll). So nothing here loads a file or asks a rule.
// - It is decoded once more, for the whole screen, so that a larger window needs no new decoding.
//   Until then, and when that fails, the chat's picture is shown larger. One the chat shows with
//   every pixel it has is not decoded again.
// - Its surface is the only one beside PICTURE_SURFACES_BYTES_MAX: at most
//   PICTURE_LARGE_WIDTH_MAX x PICTURE_LARGE_HEIGHT_MAX x 4 bytes, freed when the view closes or
//   goes to another picture.
// - The host reads a file until it has answered, so there is one job for a picture at a time
//   (picturesJobOf), whichever of the two it is for.
// - While it is open it is the only GIF that may play (picture_play.odin), from the beginning once
//   it has its own surface, for which it stands still. Its flashes are counted at the size it has
//   here.

import "core:time"
import "picturehost"

PICTURE_LARGE_WIDTH_MAX :: 3840
PICTURE_LARGE_HEIGHT_MAX :: 2160
// Before the chat's pictures (picturehost.Job.priority).
PICTURE_LARGE_PRIORITY :: 1

LargePicture :: struct {
	open:       bool,
	ref:        AttachmentFileRef,
	screen:     PictureBox, // of the display the window is on, in pixels (the view says so)
	surface:    PictureSurface,
	decodedFor: PictureBox, // what surface was asked for; {} without one
	failed:     bool, // it could not be decoded that large: not tried again
	// How large it is on screen, and how far down in the window, in points (the view says so).
	drawn:      [2]f32,
	top:        f32,
}

// ── For the view ─────────────────────────────────────────────────

// Shows a picture of the chat larger. False when the chat does not show it.
State_openLargePicture :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
	load := State_picture(state, ref)
	if load == nil || !pictureCanBeLarger(load^) {
		return false
	}
	large := &state.pictures.large
	if large.open && large.ref == ref {
		return true
	}
	screen := large.screen
	State_closeLargePicture(state)
	large^ = {
		open   = true,
		ref    = ref,
		screen = screen,
	}
	state.pictures.news = true
	return true
}

State_closeLargePicture :: proc(state: ^State) {
	pictures := &state.pictures
	if !pictures.large.open {
		return
	}
	picturesForgetLargeSurface(pictures)
	for job in pictures.jobs {
		if job.large {
			pictures.decoder.cancel(pictures.decoder.data, job.id)
		}
	}
	pictures.large = {
		screen = pictures.large.screen,
	}
	pictures.news = true
}

// The conversation's picture before (older) or after the one that is open, in the order of the
// chat. Only those that the chat has shown and that are still in memory.
State_largePictureBeside :: proc(
	state: ^State,
	older: bool,
) -> (
	ref: AttachmentFileRef,
	found: bool,
) {
	large := &state.pictures.large
	if !large.open {
		return
	}
	for load in state.pictures.loads {
		if !pictureCanBeLarger(load) ||
		   !pictureSameConversation(load.ref, large.ref) ||
		   pictureComesBefore(load.ref, large.ref) != older ||
		   load.ref == large.ref {
			continue
		}
		if !found || pictureComesBefore(load.ref, ref) != older {
			ref = load.ref
			found = true
		}
	}
	return
}

@(private = "file")
pictureCanBeLarger :: proc(load: PictureLoad) -> bool {
	return load.status == .Loaded && load.surface.handle != nil
}

@(private = "file")
pictureSameConversation :: proc(a, b: AttachmentFileRef) -> bool {
	return(
		a.serverID == b.serverID &&
		a.kind == b.kind &&
		a.conversationID == b.conversationID &&
		a.reportID == b.reportID \
	)
}

@(private = "file")
pictureComesBefore :: proc(a, b: AttachmentFileRef) -> bool {
	return a.messageID != b.messageID ? a.messageID < b.messageID : a.index < b.index
}

// ── For the poll ─────────────────────────────────────────────────

// Closes the view when its picture is not there any more, or the window shows something else than
// its conversation. Returns whether it did.
State_checkLargePicture :: proc(state: ^State) -> bool {
	large := &state.pictures.large
	if !large.open {
		return false
	}
	load := State_picture(state, large.ref)
	serverID, roomID, peerUserID, shown := State_currentComposer(state)
	// 0 when the window shows one of the other kind.
	conversationID := large.ref.kind == .Room ? roomID : peerUserID
	if load != nil &&
	   load.status == .Loaded &&
	   shown &&
	   serverID == large.ref.serverID &&
	   conversationID == large.ref.conversationID {
		return false
	}
	State_closeLargePicture(state)
	return true
}

// Hands the picture to the decoder when it is to be decoded for the screen.
State_decodeLargePicture :: proc(state: ^State, now: time.Tick) {
	pictures := &state.pictures
	large := &pictures.large
	if !State_largePictureIsWanted(state) ||
	   State_largePictureRests(state, now) > 0 ||
	   picturesJobOf(pictures, large.ref) != nil {
		return
	}
	box := pictureLargeBox(large.screen)
	job := picturehost.Job {
		mode      = .Show,
		file      = State_picture(state, large.ref).data,
		boxWidth  = box.width,
		boxHeight = box.height,
		priority  = PICTURE_LARGE_PRIORITY,
	}
	id := pictures.decoder.submit(pictures.decoder.data, job)
	append(&pictures.jobs, PictureJob{id = id, ref = large.ref, box = box, large = true})
}

// How long a GIF has to stand still before the view's own picture may replace what is there, the
// chat's or one for another screen, or 0. That happens as soon as it is decoded, and no count of
// the flashes has that change.
State_largePictureRests :: proc(state: ^State, now: time.Tick) -> time.Duration {
	if !State_largePictureIsWanted(state) {
		return 0
	}
	return PictureLoad_shownLately(State_picture(state, state.pictures.large.ref)^, now)
}

// Whether the view waits for a picture of its own.
State_largePictureIsWanted :: proc(state: ^State) -> bool {
	large := &state.pictures.large
	if !large.open || large.failed || large.screen == {} {
		return false
	}
	load := State_picture(state, large.ref)
	if load == nil || load.status != .Loaded {
		return false
	}
	small := load.surface
	hasEveryPixel :=
		small.handle != nil && small.width == small.realWidth && small.height == small.realHeight
	return !hasEveryPixel && large.decodedFor != pictureLargeBox(large.screen)
}

// What the screen can show, at most PICTURE_LARGE_WIDTH_MAX x PICTURE_LARGE_HEIGHT_MAX, or that
// upright.
pictureLargeBox :: proc(screen: PictureBox) -> PictureBox {
	width, height := PICTURE_LARGE_WIDTH_MAX, PICTURE_LARGE_HEIGHT_MAX
	if screen.height > screen.width {
		width, height = height, width
	}
	return {clamp(screen.width, 1, width), clamp(screen.height, 1, height)}
}

State_largePictureDecoded :: proc(state: ^State, job: PictureJob, result: picturehost.Result) {
	pictures := &state.pictures
	large := &pictures.large
	if result.outcome == .Crashed || result.outcome == .TimedOut {
		State_pictureStrike(state, State_picture(state, job.ref)^)
	}
	if !large.open || large.ref != job.ref {
		return
	}
	#partial switch result.outcome {
	case .Cancelled, .Unavailable:
		return // nothing about the picture
	case .Shown:
		if pictures.surfaces.create == nil {
			return
		}
		if !pictureResultFits(job.box, result) {
			break
		}
		if surface, made := picturesMakeSurface(pictures, result); made {
			picturesForgetLargeSurface(pictures)
			large.surface = surface
			large.decodedFor = job.box
			return
		}
	}
	large.failed = true
}

// Its pixels, and the player that changes them.
picturesForgetLargeSurface :: proc(pictures: ^Pictures) {
	large := &pictures.large
	for &load in pictures.loads {
		if load.player != nil && load.player.large {
			picturesEndPlayer(pictures, &load)
		}
	}
	if large.surface.handle != nil {
		pictures.surfaces.destroy(pictures.surfaces.data, large.surface.handle)
	}
	large.surface = {}
	large.decodedFor = {}
}

// Whether the view shows this picture.
picturesIsLarge :: proc(pictures: ^Pictures, ref: AttachmentFileRef) -> bool {
	return pictures.large.open && pictures.large.ref == ref
}

// ── What the bar says ────────────────────────────────────────────

LARGE_PICTURE_FAILED_TEXT :: "This picture could not be shown sharper"

LargePictureView :: struct {
	ref:      AttachmentFileRef,
	sender:   string,
	card:     FileCardView, // the file's name, its size, and what its Save… says
	motion:   PictureMotion,
	surface:  PictureSurface, // the best there is; none for a moment while the chat's is replaced
	waits:    bool, // for its own
	hasOlder: bool,
	hasNewer: bool,
	failed:   bool,
}

// False when there is no picture to show.
buildLargePictureView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: LargePictureView,
	ok: bool,
) {
	large := &state.pictures.large
	load := State_picture(state, large.ref)
	if !large.open || load == nil {
		return
	}
	ref := large.ref
	files, _, _ := State_messageFiles(
		state,
		ref.serverID,
		ref.kind == .Room ? ref.conversationID : 0,
		ref.kind == .Direct ? ref.conversationID : 0,
		ref.messageID,
	)
	cards := buildFileCardViews(
		state,
		ref.serverID,
		ref.kind,
		ref.conversationID,
		ref.messageID,
		files,
		allocator,
	)
	if ref.index >= len(cards) {
		return
	}
	senderID, _ := State_pictureSender(state, ref)
	view = {
		ref     = ref,
		sender  = State_e2eeUserName(state, ref.serverID, senderID, allocator),
		card    = cards[ref.index],
		motion  = State_pictureMotion(state, load^),
		surface = large.surface.handle != nil ? large.surface : load.surface,
		waits   = State_largePictureIsWanted(state),
		failed  = large.failed,
	}
	_, view.hasOlder = State_largePictureBeside(state, true)
	_, view.hasNewer = State_largePictureBeside(state, false)
	return view, true
}
