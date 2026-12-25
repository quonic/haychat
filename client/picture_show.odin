package client

// Decoded pictures and what a message shows of them (#142,
// docs/plan/2026-12-24-image-previews.md sections 3, 4 and 6). pictures.odin has the files.
//
// - A picture that is in view and in memory is decoded by a process of its own
//   (client/picturehost), PICTURE_DECODES_AT_ONCE at a time, the newest message first, for the
//   space its message reserves (pictureSpace) at the display's scale. So a sender who states a
//   small size gets a small picture, and nobody gets more than the largest one takes.
// - What comes back is kept where it is shown: State_usePictureSurfaces names who makes and frees
//   that, the window's textures (picture_texture.odin) or the harness's hashes. Without one nothing
//   is decoded. Surfaces take PICTURE_SURFACES_BYTES_MAX for all; the one longest out of view goes
//   first. Each goes with its file, whatever takes that.
// - The host reads a file's bytes until it has answered. A picture that goes while it is decoded
//   leaves them in its PictureJob, which wipes them then.
// - One that cannot be decoded is not tried again. Three from one sender in one conversation that
//   made the decoder crash or hang, and that sender's pictures there wait for the user until the
//   client starts again (P26). Everybody else's go on.
// - State_pictureRow says what a message shows in a picture's place. The space follows from the
//   message alone, so the row keeps its height from "Loading picture…" to the picture or to the
//   reason there is none (P27).

import "../common"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"
import "picture"
import "picturehost"

PICTURE_DECODES_AT_ONCE :: picturehost.SHOW_SLOTS
PICTURE_SURFACES_BYTES_MAX :: 64 * 1024 * 1024
// Pictures of one sender in one conversation that may crash or hang the decoder.
PICTURE_STRIKES_MAX :: 3

// The most a picture takes in the chat, in points, and what one gets whose message states no size.
PICTURE_SPACE_WIDTH_MAX :: 460
PICTURE_SPACE_HEIGHT_MAX :: 320
PICTURE_SPACE_HEIGHT_UNKNOWN :: 240

PICTURE_BROKEN_MESSAGE :: "This picture could not be shown"
PICTURE_NEEDS_WEBP_MESSAGE :: "WebP pictures need libwebp"
PICTURE_LOADING_TEXT :: "Loading picture…"

// ── Where decoded pictures are kept ──────────────────────────────

PictureSurface :: struct {
	handle:     rawptr, // PictureSurfaces.create's; nil for none
	width:      int, // of its pixels
	height:     int,
	// The picture's own size, upright. The decoder says so: only for the shape on screen.
	realWidth:  int,
	realHeight: int,
}

PictureSurfaces :: struct {
	data:    rawptr,
	// pixels holds width * height * 4 bytes, red, green, blue, alpha, and is the caller's. nil
	// when it cannot be kept.
	create:  proc(data: rawptr, pixels: []u8, width, height: int) -> rawptr,
	// Other pixels for the same picture, of the same size. False when that failed.
	update:  proc(data: rawptr, handle: rawptr, pixels: []u8, width, height: int) -> bool,
	destroy: proc(data: rawptr, handle: rawptr),
}

// The picture host as this file uses it.
PictureDecoder :: struct {
	data:   rawptr,
	submit: proc(data: rawptr, job: picturehost.Job) -> picturehost.JobID,
	next:   proc(data: rawptr, id: picturehost.JobID),
	cancel: proc(data: rawptr, id: picturehost.JobID),
	take:   proc(data: rawptr) -> (picturehost.Result, bool),
}

// While the host may read the picture's file: until it has answered, or sent a GIF's first picture.
PictureJob :: struct {
	id:   picturehost.JobID,
	ref:  AttachmentFileRef,
	box:  PictureBox,
	// The first picture of a GIF that is to play (picture_play.odin), not a still one.
	plays: bool,
	// For the larger view (picture_large.odin), not for the chat.
	large: bool,
	// The picture is gone: its bytes, which the host may still read (owned, wiped).
	gone: bool,
	file: []u8,
}

// A picture that made its decoder crash or hang.
PictureStrike :: struct {
	serverID:       int,
	kind:           common.ReadMarkerKind,
	conversationID: int,
	senderID:       int,
	blobID:         common.AttachmentBlobID,
}

pictureDecoderOf :: proc(host: ^picturehost.Host) -> PictureDecoder {
	return {
		data = host,
		submit = proc(data: rawptr, job: picturehost.Job) -> picturehost.JobID {
			return picturehost.Host_submit((^picturehost.Host)(data), job)
		},
		next = proc(data: rawptr, id: picturehost.JobID) {
			picturehost.Host_next((^picturehost.Host)(data), id)
		},
		cancel = proc(data: rawptr, id: picturehost.JobID) {
			picturehost.Host_cancel((^picturehost.Host)(data), id)
		},
		take = proc(data: rawptr) -> (picturehost.Result, bool) {
			return picturehost.Host_take((^picturehost.Host)(data))
		},
	}
}

// From now on decoded pictures go to surfaces; those kept so far are freed and decoded again as
// they come into view. {} before what holds them goes away: nothing new is decoded then, and what
// the decoder still answers is thrown away.
State_usePictureSurfaces :: proc(state: ^State, surfaces: PictureSurfaces) {
	State_pictureSurfacesLost(state)
	state.pictures.surfaces = surfaces
	state.pictures.large.failed = false
}

// The graphics device was reset or lost, and its textures with it. The files are still in memory.
State_pictureSurfacesLost :: proc(state: ^State) {
	picturesForgetLargeSurface(&state.pictures)
	for &load in state.pictures.loads {
		picturesForgetSurface(&state.pictures, &load)
	}
}

picturesForgetSurface :: proc(pictures: ^Pictures, load: ^PictureLoad) {
	picturesEndPlayer(pictures, load)
	if load.surface.handle != nil {
		pictures.surfaces.destroy(pictures.surfaces.data, load.surface.handle)
	}
	load.surface = {}
	load.decodedFor = {}
}

// Wipes the file's bytes, at once or as soon as the host has answered.
picturesReleaseFile :: proc(pictures: ^Pictures, load: ^PictureLoad) {
	if job := picturesJobOf(pictures, load.ref); job != nil {
		pictures.decoder.cancel(pictures.decoder.data, job.id)
		job.gone = true
		job.file = load.data
		load.data = nil
	}
	common.wipeAndDeleteBytes(&load.data)
}

// The job that decodes the picture now, or nil.
picturesJobOf :: proc(pictures: ^Pictures, ref: AttachmentFileRef) -> ^PictureJob {
	for &job in pictures.jobs {
		if !job.gone && job.ref == ref {
			return &job
		}
	}
	return nil
}

@(private = "file")
pictureSurfaceBytes :: proc(width, height: int) -> int {
	return width * height * 4
}

// ── Space ────────────────────────────────────────────────────────

// The space a picture gets in the chat, in points: the size its message states, where a pixel is a
// point, shrunk to the most there is. Nothing but the message decides it.
pictureSpace :: proc(file: MessageFile) -> (width, height: f32) {
	if file.width == 0 || file.height == 0 {
		return PICTURE_SPACE_WIDTH_MAX, PICTURE_SPACE_HEIGHT_UNKNOWN
	}
	return pictureFitSpace(
		int(file.width),
		int(file.height),
		PICTURE_SPACE_WIDTH_MAX,
		PICTURE_SPACE_HEIGHT_MAX,
	)
}

// A picture of this many pixels fitted into a space in points. It never grows, and never gets
// thinner than a point.
pictureFitSpace :: proc(
	pixelWidth, pixelHeight: int,
	spaceWidth, spaceHeight: f32,
) -> (
	width, height: f32,
) {
	width, height = f32(max(pixelWidth, 1)), f32(max(pixelHeight, 1))
	shrink := min(1, spaceWidth / width, spaceHeight / height)
	return clamp(width * shrink, 1, max(spaceWidth, 1)),
		clamp(height * shrink, 1, max(spaceHeight, 1))
}

@(private = "file")
pictureBoxFor :: proc(file: MessageFile, scale: f32) -> PictureBox {
	scale := scale > 0 ? scale : 1
	width, height := pictureSpace(file)
	return {
		clamp(int(math.ceil(width * scale)), 1, picture.BOX_SIDE_MAX),
		clamp(int(math.ceil(height * scale)), 1, picture.BOX_SIDE_MAX),
	}
}

// ── Decoding (State_pollPictures) ────────────────────────────────

// State_pictureDecoderStatus without starting anything.
State_pictureStatusNow :: proc(state: ^State) -> picturehost.Status {
	pictures := &state.pictures
	if status, ok := pictures.statusOverride.?; ok {
		return status
	}
	if pictures.host == nil {
		return .NotChecked
	}
	status, _ := picturehost.Host_status(pictures.host)
	return status
}

// Hands the next pictures to the decoder.
State_decodePictures :: proc(state: ^State, now: time.Tick) {
	pictures := &state.pictures
	if pictures.surfaces.create == nil || State_pictureStatusNow(state) != .Ready {
		return
	}
	State_decodeLargePicture(state, now)
	for {
		decoding := 0
		for job in pictures.jobs {
			decoding += int(!job.plays)
		}
		if decoding >= PICTURE_DECODES_AT_ONCE {
			return
		}
		next: ^PictureLoad
		box: PictureBox
		for shown in pictures.view {
			if time.tick_diff(shown.since, now) < PICTURE_IN_VIEW_TIME ||
			   (next != nil && !pictureIsNewer(shown.ref, next.ref)) {
				continue
			}
			load := State_picture(state, shown.ref)
			if load == nil ||
			   load.status != .Loaded ||
			   picturesJobOf(pictures, load.ref) != nil ||
			   !State_pictureMayBeShown(state, load^) {
				continue
			}
			file, _ := State_attachmentFile(state, load.ref)
			wanted := pictureBoxFor(file^, pictures.scale)
			if load.decodedFor != wanted && picturesSurfaceRoomFor(pictures, wanted) {
				next = load
				box = wanted
			}
		}
		if next == nil {
			return
		}
		job := picturehost.Job {
			mode      = .Show,
			file      = next.data,
			boxWidth  = box.width,
			boxHeight = box.height,
		}
		id := pictures.decoder.submit(pictures.decoder.data, job)
		append(&pictures.jobs, PictureJob{id = id, ref = next.ref, box = box})
	}
}

// One that is shown stays when the rules change. One that is not shown yet needs their word, or
// the user's.
@(private = "file")
State_pictureMayBeShown :: proc(state: ^State, load: PictureLoad) -> bool {
	return(
		load.asked ||
		load.surface.handle != nil ||
		State_pictureRule(state, load.ref) == .Auto \
	)
}

// Takes what the decoder has finished. Returns whether the view shows something else now.
State_takeDecodedPictures :: proc(state: ^State, now: time.Tick) -> (changed: bool) {
	pictures := &state.pictures
	for pictures.decoder.take != nil {
		result, ok := pictures.decoder.take(pictures.decoder.data)
		if !ok {
			return
		}
		defer common.wipeAndDeleteBytes(&result.pixels)
		plays := true
		for &job, index in pictures.jobs {
			if job.id != result.id {
				continue
			}
			plays = job.plays
			if job.gone {
				common.wipeAndDeleteBytes(&job.file)
			} else if job.large {
				State_largePictureDecoded(state, job, result)
				changed = true
			} else if !plays {
				State_pictureDecoded(state, State_picture(state, job.ref), job.box, result)
				changed = true
			}
			ordered_remove(&pictures.jobs, index)
			break
		}
		if !plays {
			continue
		}
		// What comes for a player that has ended meanwhile is thrown away.
		for &load in pictures.loads {
			if load.player != nil && load.player.id == result.id {
				changed |= State_playerAnswered(state, &load, &result, now)
				break
			}
		}
	}
	return
}

@(private = "file")
State_pictureDecoded :: proc(
	state: ^State,
	load: ^PictureLoad,
	box: PictureBox,
	result: picturehost.Result,
) {
	pictures := &state.pictures
	problem: string
	switch result.outcome {
	case .Shown:
		if pictures.surfaces.create == nil {
			// What draws the pictures went away while this one was being decoded. It is decoded
			// again once there is something to give it to.
			break
		}
		if !pictureResultFits(box, result) {
			problem = PICTURE_BROKEN_MESSAGE
			break
		}
		picturesForgetSurface(pictures, load)
		picturesMakeSurfaceRoom(pictures, len(result.pixels))
		surface, made := picturesMakeSurface(pictures, result)
		if !made {
			problem = PICTURE_BROKEN_MESSAGE
			break
		}
		load.surface = surface
		load.decodedFor = box
		load.animated = result.animated
		if load.animated && load.still == .None && State_pictureIsKnownToFlash(state, load.ref) {
			load.still = .Flashes
		}
	case .TooLarge:
		problem = PICTURE_TOO_LARGE_MESSAGE
	case .MissingLibrary:
		problem = PICTURE_NEEDS_WEBP_MESSAGE
	case .Crashed, .TimedOut:
		State_pictureStrike(state, load^)
		problem = PICTURE_BROKEN_MESSAGE
	case .Failed, .NotAPicture:
		problem = PICTURE_BROKEN_MESSAGE
	case .Cancelled, .Unavailable:
	// Nothing about the picture. State_pictureRow says so when there are none any more.
	}
	if len(problem) > 0 {
		picturesForgetSurface(pictures, load)
		common.wipeAndDeleteBytes(&load.data)
		load.status = .Failed
		load.unreadable = true
		load.error = strings.clone(problem)
	}
}

// Whether a picture is what was asked for. The host has checked all of this. Nothing else stands
// between a decoder in someone's hands and the graphics driver, so it is checked where the pixels
// are handed over too.
pictureResultFits :: proc(box: PictureBox, result: picturehost.Result) -> bool {
	return(
		result.width >= 1 &&
		result.width <= box.width &&
		result.height >= 1 &&
		result.height <= box.height &&
		len(result.pixels) == pictureSurfaceBytes(result.width, result.height) \
	)
}

picturesMakeSurface :: proc(
	pictures: ^Pictures,
	result: picturehost.Result,
) -> (
	surface: PictureSurface,
	made: bool,
) {
	surface = {
		handle     = pictures.surfaces.create(
			pictures.surfaces.data,
			result.pixels,
			result.width,
			result.height,
		),
		width      = result.width,
		height     = result.height,
		realWidth  = result.realWidth,
		realHeight = result.realHeight,
	}
	return surface, surface.handle != nil
}

// ── Senders whose pictures do harm (P26) ─────────────────────────

// Who sent the message a picture belongs to, and whether it carries this profile's own signature.
State_pictureSender :: proc(
	state: ^State,
	ref: AttachmentFileRef,
) -> (
	senderID: int,
	isOwn: bool,
) {
	if ref.kind == .Room {
		cacheIndex := State_serverRoomCacheIndex(state^, ref.serverID)
		if cacheIndex < 0 {
			return
		}
		cache := &state.server_room_caches[cacheIndex]
		roomIndex := ServerRoomCache_roomCacheIndex(cache^, ref.conversationID)
		if roomIndex < 0 {
			return
		}
		messages := cache.roomCaches[roomIndex].messages[:]
		index := attachmentMessageIndex(messages, ref.messageID)
		if index < 0 {
			return
		}
		return messages[index].senderId, messages[index].isOwn
	}
	cacheIndex := State_serverDirectCacheIndex(state^, ref.serverID)
	if cacheIndex < 0 {
		return
	}
	for &conversation in state.serverDirectCaches[cacheIndex].caches {
		if conversation.peerUserID == ref.conversationID {
			messages := conversation.messages[:]
			index := attachmentMessageIndex(messages, ref.messageID)
			if index < 0 {
				return
			}
			return messages[index].senderId, messages[index].isOwn
		}
	}
	return
}

State_pictureStrike :: proc(state: ^State, load: PictureLoad) {
	senderID, _ := State_pictureSender(state, load.ref)
	strike := PictureStrike {
		serverID       = load.ref.serverID,
		kind           = load.ref.kind,
		conversationID = load.ref.conversationID,
		senderID       = senderID,
		blobID         = load.blobID,
	}
	for known in state.pictures.strikes {
		if known == strike {
			return
		}
	}
	// The user can go on asking for more of them, one at a time.
	if !State_pictureSenderHasStruck(state, load.ref) {
		append(&state.pictures.strikes, strike)
	}
}

// Whether the pictures of this one's sender wait for the user, here and until the client ends.
State_pictureSenderHasStruck :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
	strikes := state.pictures.strikes[:]
	if len(strikes) < PICTURE_STRIKES_MAX {
		return false
	}
	senderID, _ := State_pictureSender(state, ref)
	count := 0
	for strike in strikes {
		if strike.serverID == ref.serverID &&
		   strike.kind == ref.kind &&
		   strike.conversationID == ref.conversationID &&
		   strike.senderID == senderID {
			count += 1
		}
	}
	return count >= PICTURE_STRIKES_MAX
}

// ── Memory for surfaces ──────────────────────────────────────────

// Whether a surface for box fits beside what is in view and what is being decoded. Everything that
// a window shows does, unless its screen is larger than any there is; then the rest keeps saying
// that it loads.
@(private = "file")
picturesSurfaceRoomFor :: proc(pictures: ^Pictures, box: PictureBox) -> bool {
	taken := pictureSurfaceBytes(box.width, box.height)
	for job in pictures.jobs {
		if !job.plays && !job.large {
			taken += pictureSurfaceBytes(job.box.width, job.box.height)
		}
	}
	for load in pictures.loads {
		if load.surface.handle != nil && picturesInView(pictures, load.ref) {
			taken += pictureSurfaceBytes(load.surface.width, load.surface.height)
		}
	}
	return taken <= PICTURE_SURFACES_BYTES_MAX
}

// Frees what has been out of view longest until another surface of size bytes fits.
@(private = "file")
picturesMakeSurfaceRoom :: proc(pictures: ^Pictures, size: int) {
	for {
		taken := size
		oldest: ^PictureLoad
		for &load in pictures.loads {
			if load.surface.handle == nil {
				continue
			}
			taken += pictureSurfaceBytes(load.surface.width, load.surface.height)
			if oldest == nil || load.lastInView < oldest.lastInView {
				oldest = &load
			}
		}
		if taken <= PICTURE_SURFACES_BYTES_MAX || oldest == nil {
			return
		}
		picturesForgetSurface(pictures, oldest)
	}
}

// ── What a message shows ─────────────────────────────────────────

// Show picture. Why it cannot is in the chat's status line.
State_showPictureOrSay :: proc(state: ^State, ref: AttachmentFileRef) {
	if problem := State_showPicture(state, ref); len(problem) > 0 {
		State_setChatStatus(state, problem)
	}
}

PictureRowState :: enum u8 {
	Waiting, // for the user: Show picture
	Loading,
	Shown,
	Problem,
}

// What a click on a picture that is shown does, and its label with it.
PictureMotion :: enum u8 {
	None, // nothing: it is no GIF, or one that cannot be played
	Plays, // stops it. Also for one that moves only once it is in view.
	Stands, // plays it
	Flashes, // the same, and the label says what it does
}

// What stands in a picture's place. Text is static, temp or borrowed from State.
PictureRow :: struct {
	state:    PictureRowState,
	// In points, and the same in every state.
	width:    f32,
	height:   f32,
	text:     string, // Loading and Problem; what the button says when Waiting
	surface:  PictureSurface, // Shown
	motion:   PictureMotion, // the same
	// The menu offers to load it: it waits, or its download failed.
	canShow:  bool,
}

State_pictureMotion :: proc(state: ^State, load: PictureLoad) -> PictureMotion {
	if !load.animated || load.still == .Broken {
		return .None
	}
	if !State_pictureWantsToPlay(state, load) {
		return load.still == .Flashes ? .Flashes : .Stands
	}
	if load.plays {
		return .Plays
	}
	// It has no place while as many others play as may, and so it seems for a moment when it has
	// just come into view.
	playing := 0
	for other in state.pictures.loads {
		playing += int(other.plays)
	}
	return playing >= PICTURES_PLAYING_MAX ? .Stands : .Plays
}

// Whether messages keep a picture's space for their pictures. They do from the moment the window
// opens, while the decoder is still being checked, so that nothing moves when it is found ready;
// and they go on when it fails later. Where there are no pictures, all files are file cards.
State_pictureRowsReserved :: proc(state: ^State) -> bool {
	pictures := &state.pictures
	#partial switch State_pictureStatusNow(state) {
	case .Checking:
		return true
	case .Ready:
		pictures.rowsReserved = true
	}
	return pictures.rowsReserved
}

// What the message shows for the file ref names. False when that is a file card: it is no picture,
// or it is gone.
State_pictureRow :: proc(
	state: ^State,
	ref: AttachmentFileRef,
	allocator := context.temp_allocator,
) -> (
	row: PictureRow,
	ok: bool,
) {
	rule := State_pictureRule(state, ref)
	if rule == .None {
		return
	}
	ok = true
	file, _ := State_attachmentFile(state, ref)
	row.width, row.height = pictureSpace(file^)
	if rule == .TooLarge {
		row.state = .Problem
		row.text = PICTURE_TOO_LARGE_MESSAGE
		return
	}
	status := State_pictureStatusNow(state)
	connected := State_isServerConnected(state, ref.serverID)
	load := State_picture(state, ref)
	switch {
	case load != nil && load.surface.handle != nil:
		row.state = .Shown
		row.surface = load.surface
		row.motion = State_pictureMotion(state, load^)
	case status != .Ready && status != .Checking:
		row.state = .Problem
		row.text = PICTURE_BROKEN_MESSAGE
	case load != nil && load.status == .Failed:
		row.state = .Problem
		row.text = attachmentSaveErrorText(load.error)
		row.canShow = !load.unreadable
	case load != nil && load.status == .Loaded && State_pictureMayBeShown(state, load^):
		row.state = .Loading
		row.text = PICTURE_LOADING_TEXT
	case load != nil && load.status == .Loading:
		row.state = .Loading
		row.text = PICTURE_LOADING_TEXT
		if load.bytes > 0 && load.total > 0 {
			row.text = fmt.aprintf(
				"%s %d%%",
				PICTURE_LOADING_TEXT,
				min(load.bytes * 100 / load.total, 100),
				allocator = allocator,
			)
		}
	case load != nil && load.status == .Queued, load == nil && rule == .Auto:
		row.state = .Loading
		row.text = PICTURE_LOADING_TEXT
		if !connected {
			row.text = "Not connected"
		} else if load == nil &&
		   picturesInView(&state.pictures, ref) &&
		   !picturesRoomFor(&state.pictures, int(file.fileSize), false) {
			// Those in view hold all the memory there is for pictures. The user decides which.
			row.state = .Waiting
		}
	case:
		row.state = .Waiting
	}
	if row.state == .Waiting {
		row.canShow = true
		row.text = fmt.aprintf(
			"Show picture (%s)",
			attachmentSizeText(file.fileSize),
			allocator = allocator,
		)
	}
	return
}
