package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "picture"

// Pictures in memory (#142, pictures.odin): which ones load by themselves, in what order, and
// when they go. The transfer worker here has no thread: what State_pollPictures asks of it stays
// in its queue, and the tests answer with the events it would send. attachment_transfer_test.odin
// has the real one. picture_show_test.odin uses these helpers too.

@(private = "file")
SERVER_ID :: 1420
@(private = "file")
SELF :: 50
@(private = "file")
PEER :: 51
@(private = "file")
ROOM :: 7
@(private = "file")
MEGABYTE :: 1024 * 1024

picturesTestState :: proc(rooms := []int{ROOM}, access := common.RoomAccess.MemberInvite) -> State {
	state := testUpdateStateForServer(testDirectServer(SERVER_ID))
	testPrepareRoomSend(&state, SERVER_ID, SELF)
	uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, rooms, serverID = SERVER_ID)
	for &room in State_serverRoomCache(&state, SERVER_ID).rooms {
		room.access = access
	}
	State_serverConnection(&state, SERVER_ID).registrationMode = .Open
	KeyStore_setPin(
		&State_e2eeServer(&state, SERVER_ID).store,
		{userID = PEER, identityPublicKey = {0 = 5}},
	)
	state.pictures.statusOverride = .Ready
	state.transferWorker = new(ClientTransferWorker)
	state.transferWorker.nextID = 1
	return state
}

picturesTestBlob :: proc(messageID, index: int) -> common.AttachmentBlobID {
	return {0 = u8(messageID), 1 = u8(messageID >> 8), 2 = u8(index), 15 = 1}
}

// An open report with a picture of 100 bytes.
picturesTestReport :: proc(state: ^State, reportID: int) {
	row := MessageReportRow {
		files = make([dynamic]MessageFile),
	}
	row.entry.id = reportID
	append(
		&row.files,
		MessageFile{storedSize = 100, fileSize = 100, mediaType = strings.clone("image/png")},
	)
	append(&State_messageReports(state, SERVER_ID).lists[0].rows, row)
}

picturesTestRef :: proc(
	messageID: int,
	index := 0,
	kind := common.ReadMarkerKind.Room,
) -> AttachmentFileRef {
	return {
		serverID = SERVER_ID,
		kind = kind,
		conversationID = kind == .Room ? ROOM : PEER,
		messageID = messageID,
		index = index,
	}
}

// A shown message with files of these sizes. Messages come in the order of their IDs.
picturesTestMessage :: proc(
	state: ^State,
	messageID: int,
	sizes: []u64,
	mediaType := "image/png",
	kind := common.ReadMarkerKind.Room,
) {
	files := make([dynamic]MessageFile)
	for size, index in sizes {
		append(
			&files,
			MessageFile {
				blobId = picturesTestBlob(messageID, index),
				storedSize = size,
				fileSize = size,
				name = strings.clone("meme"),
				mediaType = strings.clone(mediaType),
			},
		)
	}
	if kind == .Direct {
		entry := DirectMessageEntry {
			files = files,
			security = {protection = .Signed},
		}
		entry.id = messageID
		append(&testDirectCache(state, SERVER_ID, PEER).messages, entry)
		return
	}
	entry := RoomMessageEntry {
		files = files,
		security = {protection = .Plain},
	}
	entry.id = messageID
	room := ServerRoomCache_roomCache(State_serverRoomCache(state, SERVER_ID), ROOM)
	append(&room.messages, entry)
}

// A room's loaded message.
picturesTestEntry :: proc(state: ^State, messageID: int) -> ^RoomMessageEntry {
	room := ServerRoomCache_roomCache(State_serverRoomCache(state, SERVER_ID), ROOM)
	for &message in room.messages {
		if message.id == messageID {
			return &message
		}
	}
	return nil
}

// One poll long after everything in view came into it, and without a pause left.
picturesTestPoll :: proc(state: ^State) {
	State_pollPictures(state, time.tick_add(time.tick_now(), time.Hour))
}

picturesTestStatus :: proc(state: ^State, messageID: int, index := 0) -> string {
	load := State_picture(state, picturesTestRef(messageID, index))
	return load == nil ? "-" : fmt.tprint(load.status)
}

picturesTestExpect :: proc(
	state: ^State,
	messageIDs: []int,
	statuses: []string,
	loc := #caller_location,
) {
	for messageID, index in messageIDs {
		got := picturesTestStatus(state, messageID)
		assert(
			got == statuses[index],
			fmt.tprintf("expected picture %d %s, got %s", messageID, statuses[index], got),
			loc,
		)
	}
}

// Answers a running download with its bytes, or with an error.
picturesTestAnswer :: proc(state: ^State, messageID: int, message := "", index := 0) {
	load := State_picture(state, picturesTestRef(messageID, index))
	event := ClientTransferEvent {
		kind     = message == "" ? .Done : .Error,
		serverID = SERVER_ID,
		id       = load.transferID,
		message  = strings.clone(message),
		toMemory = true,
	}
	if message == "" {
		event.data = make([]u8, load.fileSize)
	}
	State_pictureTransferEvent(state, &event)
	ClientTransferEvent_deinit(&event)
}

// The downloads asked of the worker, and the transfers it was told to stop, since the last call.
picturesTestAsked :: proc(state: ^State) -> (started, cancelled: int) {
	for command in state.transferWorker.commands {
		#partial switch command.kind {
		case .Download:
			assert(command.toMemory && command.expect.set, "expected a checked download to memory")
			started += 1
		case .Cancel:
			cancelled += 1
		}
	}
	clear(&state.transferWorker.commands)
	return
}

picturesTestView :: proc(state: ^State, messageIDs: []int) {
	refs := make([dynamic]AttachmentFileRef, context.temp_allocator)
	for messageID in messageIDs {
		append(&refs, picturesTestRef(messageID))
	}
	State_setPicturesInView(state, refs[:], time.tick_now())
}

// What may load by itself, what waits for the user, and what is no picture.
@(test)
testPictureRules :: proc(t: ^testing.T) {
	state := picturesTestState()
	defer State_deinit(&state)
	picturesTestMessage(&state, 1, {1, PICTURE_AUTO_BYTES_MAX, PICTURE_AUTO_BYTES_MAX + 1})
	picturesTestMessage(&state, 2, {picture.FILE_BYTES_MAX, picture.FILE_BYTES_MAX + 1, 0})
	rule :: proc(
		state: ^State,
		messageID, index: int,
		kind := common.ReadMarkerKind.Room,
	) -> PictureRule {
		return State_pictureRule(state, picturesTestRef(messageID, index, kind))
	}
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.Auto)
	testing.expect_value(t, rule(&state, 1, 1), PictureRule.Auto)
	testing.expect_value(t, rule(&state, 1, 2), PictureRule.Ask)
	testing.expect_value(t, rule(&state, 1, 3), PictureRule.None)
	testing.expect_value(t, rule(&state, 2, 0), PictureRule.Ask)
	testing.expect_value(t, rule(&state, 2, 1), PictureRule.TooLarge)
	testing.expect_value(t, rule(&state, 2, 2), PictureRule.TooLarge)
	// Its sender says how large it is (protocol 52): one that cannot be shown is not fetched.
	cache := ServerRoomCache_roomCache(State_serverRoomCache(&state, SERVER_ID), ROOM)
	stated := &cache.messages[0].files[0]
	stated.width, stated.height = 5000, 5000
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.Auto)
	stated.height = 5001
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.TooLarge)
	stated.width, stated.height = 0, 0
	types := [?]struct {
		name: string,
		rule: PictureRule,
	} {
		{"image/jpeg", .Auto},
		{"image/gif", .Auto},
		{"image/webp", .Auto},
		{"image/svg+xml", .None},
		{"image/PNG", .None},
		{"text/plain", .None},
		{"", .None},
	}
	for type, index in types {
		picturesTestMessage(&state, 10 + index, {100}, type.name)
		testing.expectf(
			t,
			rule(&state, 10 + index, 0) == type.rule,
			"expected %q to be %v",
			type.name,
			type.rule,
		)
	}

	// The switch in Settings holds everywhere.
	State_setPictureAutoLoad(&state, false)
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.Ask)
	State_setPictureAutoLoad(&state, true)

	// A Public room, but only while anyone can sign up, and not once the user chose it.
	room := State_roomSummary(&state, SERVER_ID, ROOM)
	connection := State_serverConnection(&state, SERVER_ID)
	for access in common.RoomAccess {
		room.access = access
		for mode in common.RegistrationMode {
			connection.registrationMode = mode
			open := access == .Public && mode == .Open
			testing.expectf(
				t,
				rule(&state, 1, 0) == (open ? .Ask : .Auto),
				"expected a button only in a Public room of an Open server, not %v and %v",
				access,
				mode,
			)
		}
	}
	room.access = .Public
	connection.registrationMode = .Open
	testing.expect(t, State_setPicturesLoadHere(&state, SERVER_ID, .Room, ROOM, true))
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.Auto)
	testing.expect_value(t, rule(&state, 1, 2), PictureRule.Ask) // its size, still
	State_setPictureAutoLoad(&state, false)
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.Ask)
	State_setPictureAutoLoad(&state, true)
	State_roomDeleted(&state, SERVER_ID, ROOM)
	server, _ := State_serverConfig(&state, SERVER_ID)
	testing.expect_value(t, len(server.picture_rooms), 0)
	testing.expect_value(t, rule(&state, 1, 0), PictureRule.None)
	// A room or a server the client knows nothing of could be open to anybody.
	for unknown in ([?][2]int{{SERVER_ID, ROOM + 1}, {SERVER_ID + 1, ROOM}}) {
		testing.expectf(
			t,
			State_pictureRoomIsOpenToAll(&state, unknown[0], unknown[1]) &&
			!State_picturesLoadHere(&state, unknown[0], .Room, unknown[1]),
			"expected no pictures in the unknown room %v",
			unknown,
		)
	}

	// What this account sent itself loads there too, but by every other rule.
	picturesTestMessage(&state, 30, {100, PICTURE_AUTO_BYTES_MAX + 1})
	uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, {ROOM}, serverID = SERVER_ID)
	State_roomSummary(&state, SERVER_ID, ROOM).access = .Public
	testing.expect_value(t, rule(&state, 30, 0), PictureRule.Ask)
	picturesTestEntry(&state, 30).isOwn = true
	testing.expect_value(t, rule(&state, 30, 0), PictureRule.Auto)
	testing.expect_value(t, rule(&state, 30, 1), PictureRule.Ask)
	State_setPictureAutoLoad(&state, false)
	testing.expect_value(t, rule(&state, 30, 0), PictureRule.Ask)
	State_setPictureAutoLoad(&state, true)

	// The file of a report (#267) waits for whoever handles it, wherever it was sent.
	picturesTestReport(&state, 5)
	for kind in common.ReadMarkerKind {
		reported := picturesTestRef(1, 0, kind)
		reported.reportID = 5
		State_setPicturesLoadHere(&state, SERVER_ID, kind, reported.conversationID, true)
		testing.expect_value(t, State_pictureRule(&state, reported), PictureRule.Ask)
		State_setPicturesLoadHere(&state, SERVER_ID, kind, reported.conversationID, false)
	}

	// A direct conversation needs the mark.
	picturesTestMessage(&state, 1, {100}, kind = .Direct)
	testing.expect_value(t, rule(&state, 1, 0, .Direct), PictureRule.Ask)
	testing.expect(t, State_setPicturesLoadHere(&state, SERVER_ID, .Direct, PEER, true))
	testing.expect_value(t, rule(&state, 1, 0, .Direct), PictureRule.Auto)
	testing.expect(t, State_setPicturesLoadHere(&state, SERVER_ID, .Direct, PEER, false))
	testing.expect_value(t, rule(&state, 1, 0, .Direct), PictureRule.Ask)
	testDirectCache(&state, SERVER_ID, PEER).messages[0].isOwn = true
	testing.expect_value(t, rule(&state, 1, 0, .Direct), PictureRule.Auto)
}

// Two at once, the newest message first and its files in order. What leaves the view before its
// turn is not loaded, what is running then goes on, and nothing starts while a file is saved.
@(test)
testPicturesLoadNewestFirst :: proc(t: ^testing.T) {
	_ = t
	state := picturesTestState()
	defer State_deinit(&state)
	for messageID in 1 ..= 6 {
		picturesTestMessage(&state, messageID, {100, 100})
	}
	now := time.tick_now()
	refs := [?]AttachmentFileRef {
		picturesTestRef(2),
		picturesTestRef(5, 1),
		picturesTestRef(5),
		picturesTestRef(4),
		picturesTestRef(3),
	}
	State_setPicturesInView(&state, refs[:], now)
	State_pollPictures(&state, time.tick_add(now, PICTURE_IN_VIEW_TIME - 1))
	assert(len(state.pictures.loads) == 0, "expected nothing started for a glimpse")
	// A new row does not start the others' time again.
	more := [?]AttachmentFileRef {
		refs[0],
		refs[1],
		refs[2],
		refs[3],
		refs[4],
		picturesTestRef(6),
	}
	State_setPicturesInView(&state, more[:], time.tick_add(now, 100 * time.Millisecond))
	State_pollPictures(&state, time.tick_add(now, PICTURE_IN_VIEW_TIME))
	picturesTestExpect(&state, {6, 5, 4, 3, 2}, {"-", "Loading", "-", "-", "-"})
	assert(picturesTestStatus(&state, 5, 1) == "Loading", "expected both files of message 5")
	started, _ := picturesTestAsked(&state)
	assert(started == 2, fmt.tprintf("expected two downloads, got %d", started))

	picturesTestAnswer(&state, 5)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {6, 5, 4, 3, 2}, {"Loading", "Loaded", "-", "-", "-"})

	// 4 scrolls away unloaded. 6 does too, and is finished all the same.
	picturesTestView(&state, {2, 3})
	picturesTestAnswer(&state, 5, index = 1)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {6, 4, 3, 2}, {"Loading", "-", "Loading", "-"})
	_, cancelled := picturesTestAsked(&state)
	assert(cancelled == 0, "expected the running download left alone")

	append(&state.transferWorker.saves, {serverID = SERVER_ID, id = 99})
	picturesTestAnswer(&state, 3)
	picturesTestAnswer(&state, 6)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {6, 3, 2}, {"Loaded", "Loaded", "-"})
	clear(&state.transferWorker.saves)
	State_serverConnection(&state, SERVER_ID).status = .Disconnected
	picturesTestPoll(&state)
	picturesTestExpect(&state, {2}, {"-"})
	State_serverConnection(&state, SERVER_ID).status = .Established
	state.pictures.statusOverride = .NotLockedDown
	picturesTestPoll(&state)
	picturesTestExpect(&state, {2}, {"-"})
	state.pictures.statusOverride = .Ready
	picturesTestPoll(&state)
	picturesTestExpect(&state, {2}, {"Loading"})
}

// The user's own request goes first and past the conversation's rules, but not past the largest
// size. It waits out of view as well.
@(test)
testPicturesAskedFor :: proc(t: ^testing.T) {
	state := picturesTestState(access = .Public)
	defer State_deinit(&state)
	picturesTestMessage(&state, 1, {20 * MEGABYTE})
	picturesTestMessage(&state, 2, {100})
	picturesTestMessage(&state, 3, {picture.FILE_BYTES_MAX + 1})
	picturesTestMessage(&state, 4, {100}, "text/plain")
	picturesTestView(&state, {1, 2, 3, 4})
	picturesTestPoll(&state)
	testing.expect_value(t, len(state.pictures.loads), 0)
	testing.expect_value(
		t,
		State_showPicture(&state, picturesTestRef(3)),
		PICTURE_TOO_LARGE_MESSAGE,
	)
	testing.expect_value(t, State_showPicture(&state, picturesTestRef(4)), PICTURE_NOT_ONE_MESSAGE)
	testing.expect_value(t, State_showPicture(&state, picturesTestRef(5)), PICTURE_NOT_ONE_MESSAGE)

	State_serverConnection(&state, SERVER_ID).status = .Disconnected
	testing.expect_value(t, State_showPicture(&state, picturesTestRef(1)), "")
	picturesTestView(&state, {})
	picturesTestPoll(&state)
	picturesTestExpect(&state, {1, 2}, {"Queued", "-"})
	State_serverConnection(&state, SERVER_ID).status = .Established
	picturesTestPoll(&state)
	picturesTestExpect(&state, {1, 2}, {"Loading", "-"})
	// It does not count as an answer to anybody, and as no choice for the room.
	server, _ := State_serverConfig(&state, SERVER_ID)
	testing.expect_value(t, len(server.picture_rooms), 0)
	picturesTestAnswer(&state, 1, common.ATTACHMENT_CHANGED_MESSAGE)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {1}, {"Failed"})
	testing.expect_value(t, State_showPicture(&state, picturesTestRef(1)), "")
	picturesTestPoll(&state)
	picturesTestExpect(&state, {1}, {"Loading"})
}

// The rules hold while a picture loads too: a room that becomes open to all stops the downloads
// nobody asked for. A picture that is there stays, and one that waits comes when they allow it.
@(test)
testPicturesFollowTheRules :: proc(t: ^testing.T) {
	_ = t
	state := picturesTestState(access = .Public)
	defer State_deinit(&state)
	connection := State_serverConnection(&state, SERVER_ID)
	for messageID in 1 ..= 4 {
		picturesTestMessage(&state, messageID, {100})
	}
	picturesTestView(&state, {1, 2, 3, 4})
	picturesTestPoll(&state)
	picturesTestExpect(&state, {4, 3}, {"-", "-"})
	connection.registrationMode = .InviteOnly
	picturesTestPoll(&state)
	picturesTestExpect(&state, {4, 3, 2}, {"Loading", "Loading", "-"})
	picturesTestAnswer(&state, 4)
	picturesTestPoll(&state)
	assert(State_showPicture(&state, picturesTestRef(2)) == "", "expected a running one asked for")
	picturesTestAsked(&state)

	connection.registrationMode = .Open
	picturesTestPoll(&state)
	picturesTestExpect(&state, {4, 3, 2, 1}, {"Loaded", "-", "Loading", "-"})
	started, cancelled := picturesTestAsked(&state)
	assert(
		started == 0 && cancelled == 1,
		fmt.tprintf("expected one download stopped, got %d, and %d started", cancelled, started),
	)
	// The stopped one may still have finished: nobody is there to take it.
	late := ClientTransferEvent {
		kind     = .Done,
		serverID = SERVER_ID,
		id       = 2,
		toMemory = true,
		data     = make([]u8, 100),
	}
	State_pictureTransferEvent(&state, &late)
	assert(late.data != nil, "expected the late bytes left to be wiped")
	ClientTransferEvent_deinit(&late)
	picturesTestExpect(&state, {3}, {"-"})
}

// What passes is tried again after a pause, what does not is remembered.
@(test)
testPictureFailures :: proc(t: ^testing.T) {
	passing := [?]string {
		GAVE_WAY_MESSAGE,
		NOT_CONNECTED_MESSAGE,
		CONNECTION_LOST_MESSAGE,
		common.ATTACHMENT_TOO_MANY_DOWNLOADS_MESSAGE,
	}
	for message in passing {
		state := picturesTestState()
		defer State_deinit(&state)
		picturesTestMessage(&state, 1, {100})
		picturesTestMessage(&state, 2, {100})
		assert(State_showPicture(&state, picturesTestRef(1)) == "", "expected it asked for")
		picturesTestView(&state, {2})
		picturesTestPoll(&state)
		picturesTestAnswer(&state, 1, message)
		picturesTestAnswer(&state, 2, message)
		picturesTestExpect(&state, {1, 2}, {"Queued", "-"})
		now := time.tick_add(time.tick_now(), time.Hour)
		State_pollPictures(&state, now)
		State_pollPictures(&state, time.tick_add(now, PICTURE_RETRY_PAUSE - 1))
		picturesTestExpect(&state, {1, 2}, {"Queued", "-"})
		State_pollPictures(&state, time.tick_add(now, PICTURE_RETRY_PAUSE))
		picturesTestExpect(&state, {1, 2}, {"Loading", "Loading"})

		// With the worker its downloads are gone as well.
		State_picturesTransfersStopped(&state)
		picturesTestExpect(&state, {1, 2}, {"Queued", "-"})
	}
	state := picturesTestState()
	defer State_deinit(&state)
	picturesTestMessage(&state, 1, {100})
	picturesTestView(&state, {1})
	picturesTestPoll(&state)
	picturesTestAnswer(&state, 1, common.ATTACHMENT_CHANGED_MESSAGE)
	picturesTestPoll(&state)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {1}, {"Failed"})
	testing.expect_value(
		t,
		State_picture(&state, picturesTestRef(1)).error,
		common.ATTACHMENT_CHANGED_MESSAGE,
	)
}

// 64 MB for all: the picture longest out of view goes first, one in view only for a picture the
// user asked for, and a picture that does not fit is not started.
@(test)
testPicturesKeepToTheirMemory :: proc(t: ^testing.T) {
	_ = t
	state := picturesTestState()
	defer State_deinit(&state)
	for messageID in 1 ..= 9 {
		picturesTestMessage(&state, messageID, {10 * MEGABYTE})
	}
	picturesTestMessage(&state, 10, {30 * MEGABYTE})
	load :: proc(state: ^State, messageID: int) {
		picturesTestView(state, {messageID})
		picturesTestPoll(state)
		picturesTestAnswer(state, messageID)
	}
	for messageID in ([?]int{2, 1, 3, 4, 5, 6}) {
		load(&state, messageID)
	}
	// 2 is seen again, so 1 has been away longest.
	picturesTestView(&state, {2})
	load(&state, 7)
	picturesTestExpect(
		&state,
		{1, 2, 3, 4, 5, 6, 7},
		{"-", "Loaded", "Loaded", "Loaded", "Loaded", "Loaded", "Loaded"},
	)
	// Six are in view and fill the memory: a seventh waits, and takes the place of none.
	picturesTestView(&state, {2, 3, 4, 5, 6, 7, 8})
	picturesTestPoll(&state)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {2, 3, 7, 8}, {"Loaded", "Loaded", "Loaded", "-"})
	picturesTestView(&state, {3, 4, 5, 6, 7, 8})
	picturesTestPoll(&state)
	picturesTestExpect(&state, {2, 3, 7, 8}, {"-", "Loaded", "Loaded", "Loading"})
	// Asked for: what is in view goes too, but not a download that runs.
	assert(State_showPicture(&state, picturesTestRef(10)) == "", "expected a large one asked for")
	picturesTestPoll(&state)
	picturesTestExpect(&state, {8, 10}, {"Loading", "Loading"})
	held := 0
	for loaded in state.pictures.loads {
		held += loaded.fileSize
	}
	assert(
		held == 60 * MEGABYTE,
		fmt.tprintf("expected 60 MB kept of 64, got %d MB", held / MEGABYTE),
	)
}

// Tiny pictures end somewhere too, and so do failed ones: PICTURES_MAX are kept, and the one
// longest out of view goes first. Until then a failed one is not asked for again.
@(test)
testPicturesAreCounted :: proc(t: ^testing.T) {
	state := picturesTestState()
	defer State_deinit(&state)
	EXTRA :: 6
	for messageID in 1 ..= PICTURES_MAX + EXTRA {
		picturesTestMessage(&state, messageID, {1})
	}
	for messageID in 1 ..= PICTURES_MAX {
		picturesTestView(&state, {messageID})
		picturesTestPoll(&state)
		// 1, 2 and every other one after them fail.
		fails := messageID <= 2 || messageID % 2 == 0
		picturesTestAnswer(&state, messageID, fails ? common.ATTACHMENT_CHANGED_MESSAGE : "")
	}
	picturesTestAsked(&state)
	picturesTestView(&state, {2})
	picturesTestPoll(&state)
	started, _ := picturesTestAsked(&state)
	testing.expect_value(t, started, 0)
	testing.expect_value(t, len(state.pictures.loads), PICTURES_MAX)
	picturesTestExpect(&state, {1, 2, 3}, {"Failed", "Failed", "Loaded"})

	// 2 was seen again, so 1 goes, and then 3 and 4, whether they loaded or not.
	for messageID in PICTURES_MAX + 1 ..= PICTURES_MAX + 3 {
		picturesTestView(&state, {messageID})
		picturesTestPoll(&state)
		picturesTestAnswer(&state, messageID)
		testing.expect_value(t, len(state.pictures.loads), PICTURES_MAX)
	}
	picturesTestExpect(&state, {1, 2, 3, 4, 5, 6}, {"-", "Failed", "-", "-", "Loaded", "Failed"})

	// One in view makes no room, unless the user asks. What only waits takes none.
	all := make([dynamic]int, context.temp_allocator)
	for load in state.pictures.loads {
		append(&all, load.ref.messageID)
	}
	append(&all, PICTURES_MAX + 4)
	picturesTestView(&state, all[:])
	picturesTestPoll(&state)
	picturesTestExpect(&state, {PICTURES_MAX + 4}, {"-"})
	State_serverConnection(&state, SERVER_ID).status = .Disconnected
	State_showPicture(&state, picturesTestRef(PICTURES_MAX + 5))
	State_showPicture(&state, picturesTestRef(PICTURES_MAX + 6))
	picturesTestPoll(&state)
	testing.expect_value(t, len(state.pictures.loads), PICTURES_MAX + 2)
	State_serverConnection(&state, SERVER_ID).status = .Established
	picturesTestPoll(&state)
	picturesTestExpect(&state, {PICTURES_MAX + 5, PICTURES_MAX + 6}, {"Loading", "Loading"})
	testing.expect_value(t, len(state.pictures.loads), PICTURES_MAX)
}

// A failed picture gives back no bytes, so it does not go for them.
@(test)
testFailedPicturesStayWhenBytesAreNeeded :: proc(t: ^testing.T) {
	_ = t
	state := picturesTestState()
	defer State_deinit(&state)
	picturesTestMessage(&state, 1, {1})
	for messageID in 2 ..= 8 {
		picturesTestMessage(&state, messageID, {10 * MEGABYTE})
	}
	for messageID in 1 ..= 8 {
		picturesTestView(&state, {messageID})
		picturesTestPoll(&state)
		picturesTestAnswer(
			&state,
			messageID,
			messageID == 1 ? common.ATTACHMENT_CHANGED_MESSAGE : "",
		)
	}
	picturesTestExpect(&state, {1, 2, 3, 8}, {"Failed", "-", "Loaded", "Loaded"})
}

@(private = "file")
PicturesTestLoss :: enum {
	RemovedByAdmin,
	MessageDeleted,
	MessageHidden,
	RoomDeleted,
	RoomLeft,
	Banned,
	ServerRemoved,
	OtherFile,
}

// However a file goes from its message, or its message from the conversation, the picture goes
// from memory with the next poll, wiped, and a download of it is stopped.
@(test)
testPicturesAreDropped :: proc(t: ^testing.T) {
	_ = t
	for loss in PicturesTestLoss {
		state := picturesTestState()
		defer State_deinit(&state)
		for messageID in 1 ..= 3 {
			picturesTestMessage(&state, messageID, {100})
		}
		picturesTestView(&state, {1, 2})
		assert(State_showPicture(&state, picturesTestRef(2)) == "", "expected one asked for")
		picturesTestPoll(&state)
		picturesTestAnswer(&state, 1)
		picturesTestAsked(&state)
		picturesTestPoll(&state)
		picturesTestExpect(&state, {1, 2}, {"Loaded", "Loading"})

		messages := ServerRoomCache_roomCache(
			State_serverRoomCache(&state, SERVER_ID),
			ROOM,
		).messages[:]
		switch loss {
		case .RemovedByAdmin:
			for messageID in 1 ..= 2 {
				ref := common.AttachmentRef {
					blobId = picturesTestBlob(messageID, 0),
					size   = 100,
				}
				append(&messages[messageID - 1].attachments, ref)
				State_attachmentRemoved(
					&state,
					SERVER_ID,
					{blobId = ref.blobId, roomId = ROOM, chatMessageId = messageID, kind = .Admin},
				)
			}
		case .MessageDeleted:
			for messageID in 1 ..= 2 {
				event := ClientTransportRuntimeEvent {
					kind            = .MessageDeleted,
					editKind        = .Room,
					serverID        = SERVER_ID,
					roomID          = ROOM,
					messageID       = messageID,
					messageDeletion = {deletedAt = strings.clone("t")},
				}
				State_applyRuntimeEvent(&state, &event)
				ClientTransportRuntimeEvent_deinit(&event)
			}
		case .MessageHidden:
			messages[0].security.protection = .Hidden
			messages[1].security.protection = .Hidden
		case .RoomDeleted:
			State_roomDeleted(&state, SERVER_ID, ROOM)
		case .RoomLeft:
			uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, {8}, serverID = SERVER_ID)
		case .Banned:
			event := ClientTransportRuntimeEvent {
				kind        = .SessionEnded,
				serverID    = SERVER_ID,
				failureKind = .Banned,
			}
			State_applyRuntimeEvent(&state, &event)
			ClientTransportRuntimeEvent_deinit(&event)
		case .ServerRemoved:
			State_settingsRemoveServer(&state, SERVER_ID)
		case .OtherFile:
			messages[0].files[0].blobId[3] = 1
			messages[1].files[0].blobId[3] = 1
		}
		_, cancelled := picturesTestAsked(&state)
		data := State_picture(&state, picturesTestRef(1)).data
		assert(len(data) == 100, "expected the bytes there until the poll")
		State_setPicturesInView(&state, {}, time.tick_now())
		assert(
			State_pollPictures(&state, time.tick_now()),
			fmt.tprintf("expected the poll to report %v", loss),
		)
		assert(
			len(state.pictures.loads) == 0,
			fmt.tprintf("expected no picture left after %v, got %v", loss, state.pictures.loads[:]),
		)
		if state.transferWorker != nil {
			_, more := picturesTestAsked(&state)
			assert(
				cancelled + more >= 1,
				fmt.tprintf("expected the download stopped after %v", loss),
			)
		}
	}
}

// A file that was removed while this client was away: the server refuses it, and that is all the
// client hears of it. The picture goes like one whose notice came, and is not asked for again. Any
// other refusal says nothing about the file.
@(test)
testRefusedPicturesAreDropped :: proc(t: ^testing.T) {
	refuse :: proc(
		state: ^State,
		ref: AttachmentFileRef,
		message: string,
		removed: Maybe(common.AttachmentRemovalKind),
	) {
		event := ClientTransferEvent {
			kind     = .Error,
			serverID = SERVER_ID,
			id       = State_picture(state, ref).transferID,
			message  = strings.clone(message),
			toMemory = true,
			removed  = removed,
		}
		State_pictureTransferEvent(state, &event)
		ClientTransferEvent_deinit(&event)
	}
	for asked in ([]bool{false, true}) {
		for removal in common.AttachmentRemovalKind {
			state := picturesTestState()
			defer State_deinit(&state)
			State_setPicturesLoadHere(&state, SERVER_ID, .Direct, PEER, true)
			row := MessageReportRow {
				files = make([dynamic]MessageFile),
			}
			row.entry.id = 5
			append(
				&row.files,
				MessageFile {
					blobId = picturesTestBlob(1, 0),
					storedSize = 100,
					fileSize = 100,
					mediaType = strings.clone("image/png"),
				},
			)
			append(&State_messageReports(&state, SERVER_ID).lists[0].rows, row)
			picturesTestMessage(&state, 1, {100, 100})
			picturesTestMessage(&state, 1, {100, 100}, kind = .Direct)
			reported := picturesTestRef(1)
			reported.reportID = 5
			refs := [?]AttachmentFileRef {
				picturesTestRef(1, 1),
				picturesTestRef(1, 1, .Direct),
				reported,
			}
			for ref in refs {
				if ref.reportID > 0 && !asked {
					continue // never by itself
				}
				State_setPicturesInView(&state, {ref}, time.tick_now())
				if asked {
					testing.expect_value(t, State_showPicture(&state, ref), "")
				}
				picturesTestPoll(&state)
				started, _ := picturesTestAsked(&state)
				testing.expect_value(t, started, 1)
				refuse(&state, ref, common.attachmentRemovedMessage(removal), removal)
				picturesTestPoll(&state)
				started, _ = picturesTestAsked(&state)
				testing.expectf(
					t,
					State_picture(&state, ref) == nil && started == 0,
					"expected no picture of a file removed as %v, asked %v: %v",
					removal,
					asked,
					ref,
				)
				file, _ := State_attachmentFile(&state, ref)
				testing.expect(t, file.removed && file.removalKind == removal)
				testing.expect_value(
					t,
					State_showPicture(&state, ref),
					PICTURE_NOT_ONE_MESSAGE,
				)
				// The message's other file is still there.
				if ref.reportID == 0 {
					first := ref
					first.index = 0
					file, _ = State_attachmentFile(&state, first)
					testing.expect(t, !file.removed)
				}
			}
		}
	}

	state := picturesTestState()
	defer State_deinit(&state)
	picturesTestMessage(&state, 1, {100})
	picturesTestView(&state, {1})
	picturesTestPoll(&state)
	refuse(&state, picturesTestRef(1), common.ATTACHMENT_NOT_FOUND_MESSAGE, nil)
	picturesTestPoll(&state)
	picturesTestExpect(&state, {1}, {"Failed"})
	file, _ := State_attachmentFile(&state, picturesTestRef(1))
	testing.expect(t, !file.removed, "expected the file kept: it may be back")
}

// The harness's commands and events (headless_pictures.odin), from a view to a picture that goes.
@(test)
testHeadlessPictureCommands :: proc(t: ^testing.T) {
	builder := strings.builder_make()
	harness := HeadlessHarness {
		state    = picturesTestState(),
		out      = strings.to_writer(&builder),
		commands = HEADLESS_COMMANDS[:],
		running  = true,
	}
	defer testHeadlessHarnessDeinit(&harness, &builder)
	state := &harness.state
	state.selected_server_id = SERVER_ID
	picturesTestMessage(state, 1, {4})
	picturesTestMessage(state, 2, {PICTURE_AUTO_BYTES_MAX + 1})
	run :: proc(harness: ^HeadlessHarness, builder: ^strings.Builder, line: string) -> string {
		headlessHandleLine(harness, line)
		return testHeadlessTakeOutput(builder)
	}
	for line in ([?]string {
			"picture-view",
			"picture-view x",
			"picture-view 0",
			"picture-view @",
			"picture-view off 3",
			"picture-view 7 x",
			"picture-show 7 1",
			"picture-show 7 1 4",
			"picture-auto",
			"picture-auto maybe",
			"picture-auto 7",
			"picture-auto x on",
		}) {
		output := run(&harness, &builder, line)
		assert(
			strings.contains(output, `{"ok":false,`) && strings.contains(output, "usage: picture-"),
			fmt.tprintf("expected %q refused with its usage, got %s", line, output),
		)
	}

	testExpectString(
		t,
		run(&harness, &builder, "picture-view 7 1"),
		`{"ok":true,"cmd":"picture-view","serverID":1420,"roomID":7,"peerUserID":0,"on":true}` +
		"\n",
		"the view's result",
	)
	headlessPollPictures(&harness)
	testing.expect_value(t, len(state.pictures.view), 1)
	run(&harness, &builder, "picture-view 7")
	headlessPollPictures(&harness)
	testing.expect_value(t, len(state.pictures.view), 2)

	picturesTestPoll(state)
	picturesTestAnswer(state, 1)
	headlessPollPictures(&harness)
	output := testHeadlessTakeOutput(&builder)
	// The SHA-256 of four zero bytes.
	SHA :: "df3f619804a92fdb4057192dc43dd748ea778adc52bc498ce80524c014b81119"
	testExpectString(
		t,
		output,
		`{"event":"picture_loaded","serverID":1420,"roomID":7,"peerUserID":0,"messageID":1,` +
		`"index":0,"blobID":"01000000000000000000000000000001","size":4,"sha256":"` +
		SHA +
		`"}` +
		"\n",
		"the loaded picture",
	)
	output = run(&harness, &builder, "pictures")
	testing.expect(
		t,
		strings.contains(output, `"decoder":"Ready","autoLoad":true`) &&
		strings.contains(output, `"inView":true,"rule":"auto","status":"loaded"`) &&
		strings.contains(output, `"inView":true,"rule":"ask","status":"none"`),
		fmt.tprintf("expected one loaded and one waiting picture, got %s", output),
	)

	run(&harness, &builder, "picture-show 7 2 0")
	picturesTestPoll(state)
	picturesTestAnswer(state, 2, "File hash does not match")
	headlessPollPictures(&harness)
	output = testHeadlessTakeOutput(&builder)
	testing.expect(
		t,
		strings.has_prefix(output, `{"event":"picture_failed",`) &&
		strings.contains(output, `"error":"File hash does not match"`),
		fmt.tprintf("expected a failed picture, got %s", output),
	)

	files, _, _ := State_messageFiles(state, SERVER_ID, ROOM, 0, 1)
	files[0].removed = true
	headlessPollPictures(&harness)
	output = testHeadlessTakeOutput(&builder)
	testing.expect(
		t,
		strings.has_prefix(output, `{"event":"picture_dropped",`) &&
		strings.contains(output, `"messageID":1,`) &&
		strings.contains(output, `"was":"loaded"`),
		fmt.tprintf("expected the removed picture dropped, got %s", output),
	)

	run(&harness, &builder, "picture-auto off")
	testing.expect(t, !Config_pictureAutoLoad(state.config), "expected the setting off")
	run(&harness, &builder, "picture-auto @51 on")
	testing.expect(
		t,
		State_picturesLoadHere(state, SERVER_ID, .Direct, PEER),
		"expected the person's pictures on",
	)
	run(&harness, &builder, "picture-view off")
	headlessPollPictures(&harness)
	testing.expect_value(t, len(state.pictures.view), 0)
}
