package client

// Headless picture commands (#142; docs/testing-harness.md "Pictures"). A headless client has no
// view, so nothing loads by itself until picture-view says that the newest messages of a
// conversation are in view. What pictures.odin does then is printed as picture_loaded,
// picture_failed and picture_dropped, and `pictures` lists all there is with the SHA-256 of the
// bytes in memory. Those events come from comparing State.pictures with what was printed last, so
// they tell what is really held.
//
// After picture-decode on, the pictures in view are decoded as well (picture_show.odin). A digest
// of the pixels takes the place of the window's texture, and is printed as picture_shown.

import "../common"
import "core:crypto/hash"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:time"

HEADLESS_PICTURE_VIEW_MESSAGES :: 20

@(private = "file")
HeadlessPicture :: struct {
	ref:    AttachmentFileRef,
	blobID: common.AttachmentBlobID,
	status: PictureStatus,
	shown:  rawptr, // PictureSurface.handle
}

// What a client without a window keeps of a decoded picture.
@(private = "file")
HeadlessPictureSurface :: struct {
	sha256: [sha2.DIGEST_SIZE_256]u8, // of the pixels: R, G, B and alpha, row after row
}

HeadlessPictures :: struct {
	viewing:        bool,
	kind:           common.ReadMarkerKind,
	serverID:       int,
	conversationID: int,
	messages:       int,
	printed:        [dynamic]HeadlessPicture,
}

HeadlessPictures_deinit :: proc(pictures: ^HeadlessPictures) {
	delete(pictures.printed)
	pictures^ = {}
}

@(private = "file")
HeadlessPictureEventJSON :: struct {
	event:      string,
	serverID:   int,
	roomID:     int,
	peerUserID: int,
	messageID:  int,
	index:      int,
	blobID:     string,
	size:       int, // of the file in memory
	sha256:     string, // the same
	was:        string `json:"was,omitempty"`, // picture_dropped: loading, loaded, queued or failed
	error:      string `json:"error,omitempty"`,
}

@(private = "file")
HeadlessPictureShownJSON :: struct {
	event:      string,
	serverID:   int,
	roomID:     int,
	peerUserID: int,
	messageID:  int,
	index:      int,
	blobID:     string,
	width:      int, // as decoded: fitted into the space that the message reserves
	height:     int,
	realWidth:  int, // the picture's own size, as shown
	realHeight: int,
	animated:   bool, // more than one picture, of which this is the first
	sha256:     string, // of the pixels
}

@(private = "file")
HeadlessPictureJSON :: struct {
	roomID:     int,
	peerUserID: int,
	messageID:  int,
	index:      int,
	blobID:     string,
	inView:     bool,
	rule:       string,
	status:     string, // none, queued, loading, loaded or failed
	asked:      bool,
	bytes:      u64,
	total:      u64,
	sha256:     string,
	error:      string,
}

@(private = "file")
HeadlessPicturesJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	decoder:  string, // picturehost.Status
	autoLoad: bool,
	pictures: []HeadlessPictureJSON,
}

@(private = "file")
HeadlessPictureCommandJSON :: struct {
	ok:         bool,
	cmd:        string,
	serverID:   int,
	roomID:     int,
	peerUserID: int,
	on:         bool,
}

@(private = "file")
HEADLESS_PICTURE_RULES := [PictureRule]string {
	.None     = "none",
	.TooLarge = "too_large",
	.Ask      = "ask",
	.Auto     = "auto",
}

@(private = "file")
HEADLESS_PICTURE_STATUSES := [PictureStatus]string {
	.Queued  = "queued",
	.Loading = "loading",
	.Loaded  = "loaded",
	.Failed  = "failed",
}

// ROOM_ID or @USER_ID.
@(private = "file")
headlessPictureConversation :: proc(
	text: string,
) -> (
	kind: common.ReadMarkerKind,
	conversationID: int,
	ok: bool,
) {
	kind = .Room
	number := text
	if strings.has_prefix(text, "@") {
		kind = .Direct
		number = text[1:]
	}
	conversationID, ok = headlessParseNumber(number)
	return kind, conversationID, ok && conversationID > 0
}

@(private = "file")
headlessPictureSides :: proc(ref: AttachmentFileRef) -> (roomID, peerUserID: int) {
	if ref.kind == .Room {
		return ref.conversationID, 0
	}
	return 0, ref.conversationID
}

@(private = "file")
headlessPictureSHA256 :: proc(data: []u8) -> string {
	if len(data) == 0 {
		return ""
	}
	digest := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	return headlessHex(digest, context.temp_allocator)
}

// Every file of the conversation's newest messages (temp), as if the window showed them.
@(private = "file")
headlessPictureRefs :: proc(harness: ^HeadlessHarness) -> []AttachmentFileRef {
	pictures := &harness.pictures
	refs := make([dynamic]AttachmentFileRef, context.temp_allocator)
	if !pictures.viewing {
		return nil
	}
	ref := AttachmentFileRef {
		serverID       = pictures.serverID,
		kind           = pictures.kind,
		conversationID = pictures.conversationID,
	}
	add :: proc(
		refs: ^[dynamic]AttachmentFileRef,
		ref: AttachmentFileRef,
		messages: []$T,
		count: int,
	) {
		for entry in messages[max(0, len(messages) - count):] {
			for _, index in entry.files {
				file := ref
				file.messageID = entry.id
				file.index = index
				append(refs, file)
			}
		}
	}
	state := &harness.state
	if pictures.kind == .Room {
		cacheIndex := State_serverRoomCacheIndex(state^, pictures.serverID)
		if cacheIndex < 0 {
			return nil
		}
		cache := &state.server_room_caches[cacheIndex]
		roomIndex := ServerRoomCache_roomCacheIndex(cache^, pictures.conversationID)
		if roomIndex >= 0 {
			add(&refs, ref, cache.roomCaches[roomIndex].messages[:], pictures.messages)
		}
		return refs[:]
	}
	cacheIndex := State_serverDirectCacheIndex(state^, pictures.serverID)
	if cacheIndex < 0 {
		return nil
	}
	for conversation in state.serverDirectCaches[cacheIndex].caches {
		if conversation.peerUserID == pictures.conversationID {
			add(&refs, ref, conversation.messages[:], pictures.messages)
		}
	}
	return refs[:]
}

@(private = "file")
headlessWritePictureEvent :: proc(
	harness: ^HeadlessHarness,
	kind: HeadlessEventKind,
	picture: HeadlessPicture,
	load: ^PictureLoad = nil,
) {
	roomID, peerUserID := headlessPictureSides(picture.ref)
	blobID := picture.blobID
	line := HeadlessPictureEventJSON {
		event      = HEADLESS_EVENT_NAMES[kind],
		serverID   = picture.ref.serverID,
		roomID     = roomID,
		peerUserID = peerUserID,
		messageID  = picture.ref.messageID,
		index      = picture.ref.index,
		blobID     = headlessHex(blobID[:], context.temp_allocator),
	}
	if load != nil {
		line.size = len(load.data)
		line.sha256 = headlessPictureSHA256(load.data)
		line.error = load.error
	} else {
		line.was = HEADLESS_PICTURE_STATUSES[picture.status]
	}
	headlessWriteJSON(harness, line)
	headlessRecordEvent(harness, kind)
}

@(private = "file")
headlessWritePictureShown :: proc(harness: ^HeadlessHarness, load: ^PictureLoad) {
	roomID, peerUserID := headlessPictureSides(load.ref)
	surface := (^HeadlessPictureSurface)(load.surface.handle)
	headlessWriteJSON(
		harness,
		HeadlessPictureShownJSON {
			event = HEADLESS_EVENT_NAMES[.PictureShown],
			serverID = load.ref.serverID,
			roomID = roomID,
			peerUserID = peerUserID,
			messageID = load.ref.messageID,
			index = load.ref.index,
			blobID = headlessHex(load.blobID[:], context.temp_allocator),
			width = load.surface.width,
			height = load.surface.height,
			realWidth = load.surface.realWidth,
			realHeight = load.surface.realHeight,
			animated = load.animated,
			sha256 = headlessHex(surface.sha256[:], context.temp_allocator),
		},
	)
	headlessRecordEvent(harness, .PictureShown)
}

// One turn of the pictures, as the UI loop makes it, and what it changed.
headlessPollPictures :: proc(harness: ^HeadlessHarness) {
	state := &harness.state
	now := time.tick_now()
	State_setPicturesInView(state, headlessPictureRefs(harness), now)
	State_pollPictures(state, now)
	printed := &harness.pictures.printed
	for index := len(printed) - 1; index >= 0; index -= 1 {
		before := printed[index]
		if load := State_picture(state, before.ref); load == nil || load.blobID != before.blobID {
			headlessWritePictureEvent(harness, .PictureDropped, before)
			ordered_remove(printed, index)
		}
	}
	for &load in state.pictures.loads {
		known: ^HeadlessPicture
		for &before in printed {
			if before.ref == load.ref {
				known = &before
				break
			}
		}
		if known == nil {
			append(printed, HeadlessPicture{ref = load.ref, blobID = load.blobID})
			known = &printed[len(printed) - 1]
		}
		if known.status != load.status {
			known.status = load.status
			#partial switch load.status {
			case .Loaded:
				headlessWritePictureEvent(harness, .PictureLoaded, known^, &load)
			case .Failed:
				headlessWritePictureEvent(harness, .PictureFailed, known^, &load)
			}
		}
		if known.shown != load.surface.handle {
			known.shown = load.surface.handle
			if known.shown != nil {
				headlessWritePictureShown(harness, &load)
			}
		}
	}
}

@(private = "file")
headlessWritePictureCommand :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	kind: common.ReadMarkerKind,
	conversationID: int,
	on: bool,
) {
	roomID, peerUserID := headlessPictureSides({kind = kind, conversationID = conversationID})
	headlessWriteJSON(
		harness,
		HeadlessPictureCommandJSON {
			ok = true,
			cmd = command.name,
			serverID = harness.state.selected_server_id,
			roomID = roomID,
			peerUserID = peerUserID,
			on = on,
		},
	)
}

// picture-view ROOM_ID|@USER_ID|off [MESSAGES]
headlessCommandPictureView :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	pictures := &harness.pictures
	if command.args[0] == "off" && command.argCount == 1 {
		pictures.viewing = false
		headlessWritePictureCommand(harness, command, .Room, 0, false)
		return
	}
	kind, conversationID, ok := headlessPictureConversation(command.args[0])
	messages := HEADLESS_PICTURE_VIEW_MESSAGES
	if ok && command.argCount > 1 {
		messages, ok = headlessParseNumber(command.args[1])
	}
	if !ok {
		headlessWriteError(
			harness,
			command.name,
			"usage: picture-view ROOM_ID|@USER_ID|off [MESSAGES]",
		)
		return
	}
	pictures.viewing = true
	pictures.kind = kind
	pictures.serverID = harness.state.selected_server_id
	pictures.conversationID = conversationID
	pictures.messages = messages
	headlessWritePictureCommand(harness, command, kind, conversationID, true)
}

// picture-show ROOM_ID|@USER_ID MESSAGE_ID INDEX
headlessCommandPictureShow :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	kind, conversationID, ok := headlessPictureConversation(command.args[0])
	messageID, messageOK := headlessParseNumber(command.args[1])
	index, indexOK := headlessParseNumber(
		command.args[2],
		common.ATTACHMENTS_PER_MESSAGE_MAX - 1,
	)
	if !ok || !messageOK || !indexOK {
		headlessWriteError(
			harness,
			command.name,
			"usage: picture-show ROOM_ID|@USER_ID MESSAGE_ID INDEX",
		)
		return
	}
	ref := AttachmentFileRef {
		serverID       = harness.state.selected_server_id,
		kind           = kind,
		conversationID = conversationID,
		messageID      = messageID,
		index          = index,
	}
	if problem := State_showPicture(&harness.state, ref); len(problem) > 0 {
		headlessWriteError(harness, command.name, problem)
		return
	}
	headlessWritePictureCommand(harness, command, kind, conversationID, true)
}

// picture-auto on|off, or picture-auto ROOM_ID|@USER_ID on|off
headlessCommandPictureAuto :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	word := command.args[command.argCount - 1]
	on := word == "on"
	kind, conversationID, ok := common.ReadMarkerKind.Room, 0, true
	if command.argCount > 1 {
		kind, conversationID, ok = headlessPictureConversation(command.args[0])
	}
	if !ok || (!on && word != "off") {
		headlessWriteError(harness, command.name, "usage: picture-auto [ROOM_ID|@USER_ID] on|off")
		return
	}
	state := &harness.state
	if conversationID == 0 {
		State_setPictureAutoLoad(state, on)
	} else if !State_setPicturesLoadHere(
		state,
		state.selected_server_id,
		kind,
		conversationID,
		on,
	) {
		headlessWriteError(harness, command.name, "Failed to store the choice")
		return
	}
	headlessWritePictureCommand(harness, command, kind, conversationID, on)
}

// picture-decode on|off
headlessCommandPictureDecode :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	on := command.args[0] == "on"
	if !on && command.args[0] != "off" {
		headlessWriteError(harness, command.name, "usage: picture-decode on|off")
		return
	}
	surfaces: PictureSurfaces
	if on {
		surfaces.create = proc(data: rawptr, pixels: []u8, width, height: int) -> rawptr {
			surface := new(HeadlessPictureSurface)
			hash.hash_bytes_to_buffer(.SHA256, pixels, surface.sha256[:])
			return surface
		}
		surfaces.destroy = proc(data: rawptr, handle: rawptr) {
			free(handle)
		}
	}
	State_usePictureSurfaces(&harness.state, surfaces)
	headlessWritePictureCommand(harness, command, .Room, 0, on)
}

// pictures: every file in view, then the pictures that are there and out of view.
headlessCommandPictures :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	refs := make([dynamic]AttachmentFileRef, context.temp_allocator)
	append(&refs, ..headlessPictureRefs(harness))
	inView := len(refs)
	for load in state.pictures.loads {
		listed := false
		for ref in refs[:inView] {
			listed ||= ref == load.ref
		}
		if !listed {
			append(&refs, load.ref)
		}
	}
	list := make([dynamic]HeadlessPictureJSON, context.temp_allocator)
	for ref, index in refs {
		file, ok := State_attachmentFile(state, ref)
		if !ok {
			continue
		}
		roomID, peerUserID := headlessPictureSides(ref)
		line := HeadlessPictureJSON {
			roomID     = roomID,
			peerUserID = peerUserID,
			messageID  = ref.messageID,
			index      = ref.index,
			blobID     = headlessHex(file.blobId[:], context.temp_allocator),
			inView     = index < inView,
			rule       = HEADLESS_PICTURE_RULES[State_pictureRule(state, ref)],
			status     = "none",
		}
		if load := State_picture(state, ref); load != nil {
			line.status = HEADLESS_PICTURE_STATUSES[load.status]
			line.asked = load.asked
			line.bytes = load.bytes
			line.total = load.total
			line.sha256 = headlessPictureSHA256(load.data)
			line.error = load.error
		}
		append(&list, line)
	}
	headlessWriteJSON(
		harness,
		HeadlessPicturesJSON {
			ok = true,
			cmd = command.name,
			serverID = state.selected_server_id,
			decoder = fmt.tprint(State_pictureDecoderStatus(state)),
			autoLoad = Config_pictureAutoLoad(state.config),
			pictures = list[:],
		},
	)
}
