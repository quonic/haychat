package client

// Pictures in memory (#142, docs/plan/2026-12-24-image-previews.md sections 5 and 6): which of the
// conversation's pictures are downloaded, when, and when they go again. Nothing here looks into a
// file, which only the decoder does (client/picturehost, on its own process), and nothing reaches
// the disk. Decoding them and what the screen keeps is picture_show.odin.
//
// - The view says which files are in view or near it (State_setPicturesInView). There is no queue
//   of its own: State_pollPictures picks the next one from the view each time, the newest message
//   first, so a picture that leaves the view before its turn is forgotten by itself. One the user
//   asked for (State_showPicture) comes before all of them and waits also out of view.
// - State_pictureRule says whether a file loads by itself, waits for the user, or is none of ours.
//   It is asked again at every poll: one that may no longer load by itself stops loading. A
//   picture that is there stays.
// - At most PICTURES_AT_ONCE per server come at once, and none starts while a file is being saved,
//   so Save… keeps its slots and its pace (attachment_transfer.odin has the rest of that).
// - The bytes (PICTURES_BYTES_MAX for all) are the file as sent, checked against its message and
//   decrypted. When room is needed, the picture longest out of view goes. One in view goes only
//   for a picture the user asked for. A failed one is remembered, so that it is not downloaded
//   again each time it scrolls past, and at most PICTURES_MAX are kept, whatever their size.
// - Every poll looks each picture's message up again, and State_dropPicture wipes one whose file
//   is not there any more: removed by an admin or missing on the server, its message deleted or
//   hidden, the room left or deleted, the server removed, the account banned. So whatever takes a
//   file from its message (State_attachmentRemoved, a history page, a room list) takes the picture
//   too, without knowing of pictures.

import "../common"
import "core:strings"
import "core:time"
import "picture"
import "picturehost"

// What loads by itself, as stored on the server. The user may ask for up to
// picture.FILE_BYTES_MAX.
PICTURE_AUTO_BYTES_MAX :: 10 * 1024 * 1024
PICTURES_AT_ONCE :: 2
PICTURES_BYTES_MAX :: 64 * 1024 * 1024
// Loading, loaded and failed ones together. More than any window shows.
PICTURES_MAX :: 512
// Scrolling past starts nothing.
PICTURE_IN_VIEW_TIME :: 150 * time.Millisecond
// After a download that ended for a reason that passes.
PICTURE_RETRY_PAUSE :: time.Second

PICTURE_NOT_ONE_MESSAGE :: "This file is not a picture HayChat can show"
PICTURE_TOO_LARGE_MESSAGE :: "This picture is too large to show"

PictureRule :: enum u8 {
	None, // no picture, or its file is gone: a file card
	TooLarge,
	Ask, // the user loads it with a button
	Auto,
}

PictureStatus :: enum u8 {
	Queued, // asked for, and waiting for its turn
	Loading,
	Loaded,
	Failed, // for good, until the user asks again
}

// The space a picture is decoded for, in pixels of the screen.
PictureBox :: struct {
	width:  int,
	height: int,
}

PictureLoad :: struct {
	ref:        AttachmentFileRef,
	blobID:     common.AttachmentBlobID,
	status:     PictureStatus,
	asked:      bool,
	transferID: int,
	fileSize:   int, // what it takes, or will take, of PICTURES_BYTES_MAX
	bytes:      u64, // how much of total, as stored, has arrived
	total:      u64,
	data:       []u8, // the file, once Loaded (owned, wiped)
	error:      string, // owned
	lastInView: u64, // Pictures.viewChanges when it was last in view, or asked for
	// Decoded (picture_show.odin). It goes with the file.
	surface:    PictureSurface,
	decodedFor: PictureBox, // what surface was asked for; {} without one
	// It arrived and cannot be shown. There is no point in asking again.
	unreadable: bool,
	// A GIF with more than one picture (picture_play.odin): what the user said, why it stands
	// still, whether it may flash, whether it is one of those that play, and what plays it.
	animated:   bool,
	choice:     PictureChoice,
	clicked:    u64, // Pictures.clicks when they said it last
	still:      PictureStill,
	mayFlash:   bool,
	plays:      bool,
	player:     ^PicturePlayer,
	shown:      PictureShown,
	restarted:  bool, // its player crashed after it had played well for long
	seenSince:  Maybe(time.Tick), // since when at least half of it has been in view
	top:        f32, // where it was in the window then, in points
}

@(private = "file")
PictureInView :: struct {
	ref:   AttachmentFileRef,
	since: time.Tick,
}

Pictures :: struct {
	view:            [dynamic]PictureInView,
	viewChanges:     u64,
	loads:           [dynamic]PictureLoad,
	// Starts with the first picture there is to load, and checks that the decoder is locked down.
	// It never moves while its thread runs, hence the pointer.
	host:            ^picturehost.Host,
	statusOverride:  Maybe(picturehost.Status), // tests
	knownStatus:     picturehost.Status, // at the last poll
	rowsReserved:    bool, // State_pictureRowsReserved
	decoder:         PictureDecoder, // the host, or a test
	surfaces:        PictureSurfaces,
	drawn:           [dynamic]AttachmentFileRef, // by the last frame, in view or near it
	halfInView:      [dynamic]AttachmentFileRef, // at least half of each, the lowest first
	large:           LargePicture, // the larger view
	motionReduced:   bool, // the desktop's setting (client/motion)
	motionAwaited:   bool, // it has not been read yet
	clicks:          u64, // on GIFs
	playedAt:        time.Tick, // the frame that GIFs last changed for
	drawing:         PictureDrawing,
	counting:        PictureCounting,
	flashing:        [dynamic]common.AttachmentSHA256, // GIFs that were stopped for it
	jobs:            [dynamic]PictureJob,
	scale:           f32, // of the display, for PictureBox; 0 is 1
	strikes:         [dynamic]PictureStrike,
	retryAfterPause: bool,
	pausedUntil:     time.Tick,
	settingsChanged: bool, // the config is to be saved (State_pictureNoteOwnMessage)
	news:            bool, // the view shows something else since the last poll
}

Pictures_deinit :: proc(pictures: ^Pictures) {
	// First: its thread reads the files that are being decoded.
	if pictures.host != nil {
		picturehost.Host_destroy(pictures.host)
		free(pictures.host)
	}
	for &job in pictures.jobs {
		common.wipeAndDeleteBytes(&job.file)
	}
	clear(&pictures.jobs)
	picturesForgetLargeSurface(pictures)
	for &load in pictures.loads {
		PictureLoad_deinit(pictures, &load)
	}
	delete(pictures.jobs)
	delete(pictures.loads)
	delete(pictures.view)
	delete(pictures.drawn)
	delete(pictures.halfInView)
	delete(pictures.strikes)
	delete(pictures.flashing)
	if pictures.counting.worker != nil {
		PictureFlashWorker_destroy(pictures.counting.worker)
	}
	pictures^ = {}
}

@(private = "file")
PictureLoad_deinit :: proc(pictures: ^Pictures, load: ^PictureLoad) {
	picturesForgetSurface(pictures, load)
	picturesReleaseFile(pictures, load)
	delete(load.error)
	load^ = {}
}

// ── What loads ───────────────────────────────────────────────────

// The media type is the sender's word. The decoder goes by the first bytes and never hears it.
@(private = "file")
pictureMediaType :: proc(mediaType: string) -> bool {
	switch mediaType {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return true
	}
	return false
}

// Whether this account sent the picture: its message carries this profile's own signature.
@(private = "file")
State_pictureIsOwn :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
	_, isOwn := State_pictureSender(state, ref)
	return isOwn
}

// What may happen with the file ref names, by itself or at all.
State_pictureRule :: proc(state: ^State, ref: AttachmentFileRef) -> PictureRule {
	file, ok := State_attachmentFile(state, ref)
	switch {
	case !ok || file.removed || !pictureMediaType(file.mediaType):
		return .None
	case file.fileSize == 0 || file.fileSize > picture.FILE_BYTES_MAX,
	     // The sender says so (protocol 52); one who understates it is found out by the decoder.
	     picture.sizeIsOverLimits(int(file.width), int(file.height)):
		return .TooLarge
	case !Config_pictureAutoLoad(state.config),
	     file.storedSize > PICTURE_AUTO_BYTES_MAX,
	     // Someone reported it (#267): whoever handles the report decides whether to look.
	     ref.reportID > 0,
	     // The conversation's rules are about pictures of others.
	     !State_picturesLoadHere(state, ref.serverID, ref.kind, ref.conversationID) &&
	     !State_pictureIsOwn(state, ref),
	     State_pictureSenderHasStruck(state, ref):
		return .Ask
	}
	return .Auto
}

// Whether pictures can be shown on this computer. The first call starts the check of the decoder;
// the UI loop is woken when it has an answer.
State_pictureDecoderStatus :: proc(state: ^State) -> picturehost.Status {
	pictures := &state.pictures
	if status, ok := pictures.statusOverride.?; ok {
		return status
	}
	if pictures.host == nil {
		pictures.host = new(picturehost.Host)
		pictures.decoder = pictureDecoderOf(pictures.host)
		picturehost.Host_init(
			pictures.host,
			{wake = state.networkWake, wakeUserdata = state.networkWakeData},
		)
		picturehost.Host_check(pictures.host)
	}
	status, _ := picturehost.Host_status(pictures.host)
	return status
}

// ── For the view and the harness ─────────────────────────────────

// The files that are in view or within one window height of it, in any order; none while the
// window is hidden or minimised. Borrowed.
State_setPicturesInView :: proc(state: ^State, refs: []AttachmentFileRef, now: time.Tick) {
	pictures := &state.pictures
	same := len(refs) == len(pictures.view)
	for index := 0; same && index < len(refs); index += 1 {
		same = pictures.view[index].ref == refs[index]
	}
	if same {
		return
	}
	next := make([dynamic]PictureInView, 0, len(refs))
	for ref in refs {
		since := now
		for before in pictures.view {
			if before.ref == ref {
				since = before.since
				break
			}
		}
		append(&next, PictureInView{ref = ref, since = since})
	}
	delete(pictures.view)
	pictures.view = next
	pictures.viewChanges += 1
	for &load in pictures.loads {
		if picturesInView(pictures, load.ref) {
			load.lastInView = pictures.viewChanges
		}
	}
}

// Loads the picture because the user asked for it, whatever the rules for its conversation say.
// Tries a failed one again. Returns "" or why not (static).
State_showPicture :: proc(state: ^State, ref: AttachmentFileRef) -> string {
	#partial switch State_pictureRule(state, ref) {
	case .None:
		return PICTURE_NOT_ONE_MESSAGE
	case .TooLarge:
		return PICTURE_TOO_LARGE_MESSAGE
	}
	pictures := &state.pictures
	load := State_picture(state, ref)
	if load == nil {
		file, _ := State_attachmentFile(state, ref)
		load = picturesAppend(pictures, ref, file^)
	}
	load.asked = true
	load.lastInView = pictures.viewChanges
	if load.status == .Failed {
		load.status = .Queued
		load.unreadable = false
		load.bytes = 0
		delete(load.error)
		load.error = ""
	}
	return ""
}

// What there is of the file ref names, or nil. Valid until the next call that changes pictures.
State_picture :: proc(state: ^State, ref: AttachmentFileRef) -> ^PictureLoad {
	for &load in state.pictures.loads {
		// The message first: a frame asks this for every picture of the conversation.
		if load.ref.messageID == ref.messageID && load.ref == ref {
			return &load
		}
	}
	return nil
}

// The file's bytes when they are in memory (borrowed): Save… writes these.
State_pictureBytes :: proc(state: ^State, ref: AttachmentFileRef) -> []u8 {
	load := State_picture(state, ref)
	return load != nil && load.status == .Loaded ? load.data : nil
}

// Drops what has to go, takes what was decoded, starts what may start, and saves the config when
// an own message changed it. For every turn of the UI loop: without pictures it does nothing.
// Returns whether something changed that the view shows.
State_pollPictures :: proc(state: ^State, now: time.Tick) -> bool {
	pictures := &state.pictures
	if pictures.settingsChanged {
		pictures.settingsChanged = false
		State_saveConfig(state)
	}
	changed := pictures.news
	pictures.news = false
	for index := len(pictures.loads) - 1; index >= 0; index -= 1 {
		load := &pictures.loads[index]
		if !State_pictureMayStay(state, load^) {
			State_dropPicture(state, index)
			changed = true
		}
	}
	if State_checkLargePicture(state) {
		changed = true
	}
	if State_pictureStatusNow(state) != pictures.knownStatus {
		pictures.knownStatus = State_pictureStatusNow(state)
		changed = true
	}
	if State_takeDecodedPictures(state, now) {
		changed = true
	}
	State_decodePictures(state, now)
	return State_startPictures(state, now) || changed
}

// How long until State_pollPictures has something to start that no event announces, or -1.
State_picturesWait :: proc(state: ^State, now: time.Tick) -> time.Duration {
	pictures := &state.pictures
	wait := time.tick_diff(now, pictures.pausedUntil)
	if wait <= 0 {
		wait = -1
	}
	if rests := State_largePictureRests(state, now); rests > 0 && (wait < 0 || rests < wait) {
		wait = rests
	}
	for shown in pictures.view {
		left := PICTURE_IN_VIEW_TIME - time.tick_diff(shown.since, now)
		if left > 0 && (wait < 0 || left < wait) {
			wait = left
		}
	}
	return wait
}

// Starts downloads. Returns whether any started.
@(private = "file")
State_startPictures :: proc(state: ^State, now: time.Tick) -> (changed: bool) {
	pictures := &state.pictures
	if pictures.retryAfterPause {
		pictures.retryAfterPause = false
		pictures.pausedUntil = time.tick_add(now, PICTURE_RETRY_PAUSE)
	}
	if time.tick_diff(now, pictures.pausedUntil) > 0 {
		return changed
	}
	for {
		ref, asked, found := State_nextPicture(state, now)
		if !found || !State_startPicture(state, ref, asked) {
			return changed
		}
		changed = true
	}
}

// ── Transfers ────────────────────────────────────────────────────

// Takes the news of a download into memory (State_popTransferEvent), and the bytes with it.
State_pictureTransferEvent :: proc(state: ^State, event: ^ClientTransferEvent) {
	pictures := &state.pictures
	for &load, index in pictures.loads {
		if load.status != .Loading ||
		   load.transferID != event.id ||
		   load.ref.serverID != event.serverID {
			continue
		}
		pictures.news = true
		switch event.kind {
		case .Progress:
			load.bytes = event.bytes
		case .Done:
			load.status = .Loaded
			load.bytes = event.bytes
			load.data = event.data
			event.data = nil
		case .Error:
			if kind, removed := event.removed.?; removed {
				State_pictureFileRemoved(state, load, kind)
			}
			if !pictureErrorPasses(event.message) {
				load.status = .Failed
				load.error = strings.clone(event.message)
				return
			}
			pictures.retryAfterPause = true
			pictureWaitAgain(pictures, index)
		}
		return
	}
}

// The server refused a picture because its file was removed. The notice of that goes only to who is
// connected, so a message that was here before a reconnect, or came from the message cache (#85),
// may not know. It says so now, and the next poll drops the picture as after a notice. "Attachment
// not found" is not that: a server that misses its file directory says so too.
@(private = "file")
State_pictureFileRemoved :: proc(
	state: ^State,
	load: PictureLoad,
	kind: common.AttachmentRemovalKind,
) {
	ref := load.ref
	if ref.reportID > 0 {
		if file, ok := State_attachmentFile(state, ref); ok && file.blobId == load.blobID {
			file.removed = true
			file.removalKind = kind
		}
		return
	}
	notice := common.ServerAttachmentRemovedPayload {
		blobId = load.blobID,
		kind   = kind,
	}
	if ref.kind == .Room {
		notice.roomId = ref.conversationID
		notice.chatMessageId = ref.messageID
	} else {
		notice.senderId = ref.conversationID
		notice.directMessageId = ref.messageID
	}
	State_attachmentRemoved(state, ref.serverID, notice)
}

// The transfer worker is gone and its downloads with it. Another one starts with the first
// download, and its transfer IDs start from 1.
State_picturesTransfersStopped :: proc(state: ^State) {
	pictures := &state.pictures
	for index := len(pictures.loads) - 1; index >= 0; index -= 1 {
		if pictures.loads[index].status == .Loading {
			pictureWaitAgain(pictures, index)
		}
	}
}

// A download that ended without a fault of the picture. In view it starts again by itself, so only
// one the user asked for stays in the list.
@(private = "file")
pictureWaitAgain :: proc(pictures: ^Pictures, index: int) {
	load := &pictures.loads[index]
	if load.asked {
		load.status = .Queued
		load.transferID = 0
		load.bytes = 0
		return
	}
	PictureLoad_deinit(pictures, load)
	ordered_remove(&pictures.loads, index)
}

@(private = "file")
pictureErrorPasses :: proc(message: string) -> bool {
	switch message {
	case GAVE_WAY_MESSAGE,
	     NOT_CONNECTED_MESSAGE,
	     CONNECTION_LOST_MESSAGE,
	     common.ATTACHMENT_TOO_MANY_DOWNLOADS_MESSAGE:
		return true
	}
	return false
}

// ── The next one ─────────────────────────────────────────────────

picturesInView :: proc(pictures: ^Pictures, ref: AttachmentFileRef) -> bool {
	for shown in pictures.view {
		if shown.ref == ref {
			return true
		}
	}
	return false
}

@(private = "file")
State_pictureMayStay :: proc(state: ^State, load: PictureLoad) -> bool {
	file, ok := State_attachmentFile(state, load.ref)
	if !ok || file.removed || file.blobId != load.blobID {
		return false
	}
	connection := State_serverConnectionIndex(state^, load.ref.serverID)
	if connection < 0 || state.serverConnections[connection].failureKind == .Banned {
		return false
	}
	return load.status != .Loading || load.asked || State_pictureRule(state, load.ref) == .Auto
}

// Stops a picture's download and wipes its bytes.
@(private = "file")
State_dropPicture :: proc(state: ^State, index: int) {
	load := &state.pictures.loads[index]
	if load.status == .Loading && state.transferWorker != nil {
		ClientTransferWorker_cancelTransfer(
			state.transferWorker,
			load.ref.serverID,
			load.transferID,
		)
	}
	PictureLoad_deinit(&state.pictures, load)
	ordered_remove(&state.pictures.loads, index)
}

// The picture to start now: one the user asked for, first come first served, otherwise the newest
// one in view.
@(private = "file")
State_nextPicture :: proc(
	state: ^State,
	now: time.Tick,
) -> (
	next: AttachmentFileRef,
	asked: bool,
	found: bool,
) {
	pictures := &state.pictures
	for load in pictures.loads {
		if load.status == .Queued &&
		   State_pictureCanStart(state, load.ref) &&
		   picturesRoomFor(pictures, load.fileSize, true) {
			return load.ref, true, true
		}
	}
	for shown in pictures.view {
		if time.tick_diff(shown.since, now) < PICTURE_IN_VIEW_TIME ||
		   (found && !pictureIsNewer(shown.ref, next)) ||
		   State_picture(state, shown.ref) != nil ||
		   State_pictureRule(state, shown.ref) != .Auto {
			continue
		}
		file, _ := State_attachmentFile(state, shown.ref)
		if State_pictureCanStart(state, shown.ref) &&
		   picturesRoomFor(pictures, int(file.fileSize), false) {
			next = shown.ref
			found = true
		}
	}
	return
}

// The files of one message start in its order.
pictureIsNewer :: proc(ref, than: AttachmentFileRef) -> bool {
	if ref.messageID != than.messageID {
		return ref.messageID > than.messageID
	}
	return ref.index < than.index
}

// Whether the server has a slot for another picture now.
@(private = "file")
State_pictureCanStart :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
	if !State_isServerConnected(state, ref.serverID) {
		return false
	}
	running := 0
	for load in state.pictures.loads {
		if load.ref.serverID == ref.serverID && load.status == .Loading {
			running += 1
		}
	}
	saving :=
		state.transferWorker != nil &&
		ClientTransferWorker_isSaving(state.transferWorker, ref.serverID)
	return running < PICTURES_AT_ONCE && !saving
}

@(private = "file")
picturesAppend :: proc(
	pictures: ^Pictures,
	ref: AttachmentFileRef,
	file: MessageFile,
) -> ^PictureLoad {
	append(
		&pictures.loads,
		PictureLoad {
			ref = ref,
			blobID = file.blobId,
			fileSize = int(file.fileSize),
			total = file.storedSize,
			lastInView = pictures.viewChanges,
		},
	)
	return &pictures.loads[len(pictures.loads) - 1]
}

@(private = "file")
State_startPicture :: proc(state: ^State, ref: AttachmentFileRef, asked: bool) -> bool {
	if State_pictureDecoderStatus(state) != .Ready {
		return false
	}
	worker := State_transferWorker(state)
	if worker == nil {
		return false
	}
	pictures := &state.pictures
	file, _ := State_attachmentFile(state, ref)
	picturesMakeRoom(pictures, int(file.fileSize), asked)
	load := State_picture(state, ref)
	if load == nil {
		load = picturesAppend(pictures, ref, file^)
	}
	load.status = .Loading
	load.transferID = ClientTransferWorker_downloadToMemory(
		worker,
		ref.serverID,
		file.blobId,
		MessageFile_expect(file^),
	)
	return true
}

// ── Memory ───────────────────────────────────────────────────────

// Whether a picture may be dropped for another one. Only one the user asked for takes the place of
// one in view: otherwise two that do not fit together would take turns for ever. One that is being
// decoded gives nothing back yet.
@(private = "file")
pictureCanGo :: proc(pictures: ^Pictures, load: PictureLoad, forAsked: bool) -> bool {
	return(
		(load.status == .Loaded || load.status == .Failed) &&
		picturesJobOf(pictures, load.ref) == nil &&
		(forAsked || !picturesInView(pictures, load.ref)) \
	)
}

// What a picture takes of PICTURES_BYTES_MAX and of PICTURES_MAX. One that waits takes nothing:
// the user asked for each of those, and it is dropped for no other.
@(private = "file")
pictureTakes :: proc(load: PictureLoad) -> (bytes, count: int) {
	switch load.status {
	case .Queued:
	case .Loading, .Loaded:
		return load.fileSize, 1
	case .Failed:
		return 0, 1
	}
	return 0, 0
}

// Whether another picture of size bytes fits, once everything that can go has gone.
picturesRoomFor :: proc(pictures: ^Pictures, size: int, asked: bool) -> bool {
	takenBytes, taken := size, 1
	for load in pictures.loads {
		if !pictureCanGo(pictures, load, asked) {
			bytes, count := pictureTakes(load)
			takenBytes += bytes
			taken += count
		}
	}
	return takenBytes <= PICTURES_BYTES_MAX && taken <= PICTURES_MAX
}

// Drops what has been out of view longest until another picture of size bytes fits.
// picturesRoomFor said it can.
@(private = "file")
picturesMakeRoom :: proc(pictures: ^Pictures, size: int, asked: bool) {
	for {
		takenBytes, taken := size, 1
		// Of all that can go, and of those that give bytes back.
		oldest, oldestLoaded := -1, -1
		for load, index in pictures.loads {
			bytes, count := pictureTakes(load)
			takenBytes += bytes
			taken += count
			if !pictureCanGo(pictures, load, asked) {
				continue
			}
			if oldest < 0 || load.lastInView < pictures.loads[oldest].lastInView {
				oldest = index
			}
			if load.status == .Loaded &&
			   (oldestLoaded < 0 ||
					   load.lastInView < pictures.loads[oldestLoaded].lastInView) {
				oldestLoaded = index
			}
		}
		if takenBytes > PICTURES_BYTES_MAX {
			oldest = oldestLoaded
		} else if taken <= PICTURES_MAX {
			return
		}
		if oldest < 0 {
			return
		}
		PictureLoad_deinit(pictures, &pictures.loads[oldest])
		ordered_remove(&pictures.loads, oldest)
	}
}
