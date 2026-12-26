package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The attachments UI (attachments plan F4, attachment_ui.odin): chips and the send gate, the
// names a save suggests (D19), the file cards' states and failure texts, the Remove attachment
// confirmation (admins), Admin → Storage, the card's context menu, and the file dialog queue
// automation answers through.

@(private = "file")
UI_TEST_SERVER :: ATTACHMENT_TEST_SERVER

@(private = "file")
uiTestChip :: proc(
	state: ^State,
	roomID, peerUserID, transferID: int,
	status: ComposerFileStatus,
	encrypted := false,
) {
	append(
		&state.composerFiles,
		ComposerFile {
			serverID = UI_TEST_SERVER,
			roomID = roomID,
			peerUserID = peerUserID,
			transferID = transferID,
			name = strings.clone(fmt.tprintf("file-%d.txt", transferID)),
			fileSize = 2048,
			total = 2048,
			status = status,
			encrypted = encrypted,
		},
	)
}

@(test)
testSuggestedSaveNamesAreSanitized :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	cases := [?][2]string {
		{"notes.txt", "notes.txt"},
		{"../../etc/passwd", "_.._etc_passwd"},
		{"a\\b/c.txt", "a_b_c.txt"},
		{"C:\\boot.ini", "C__boot.ini"},
		{".bashrc", "bashrc"},
		{"...hidden.", "hidden"},
		{"  spaced  ", "spaced"},
		{"line\nbreak\x7f.txt", "line_break_.txt"},
		{"what?*<>|\".txt", "what______.txt"},
		{"CON", "_CON"},
		{"con.txt", "_con.txt"},
		{"Lpt9.tar.gz", "_Lpt9.tar.gz"},
		{"COM0", "_COM0"},
		{"console.txt", "console.txt"},
		{"nul .txt", "_nul .txt"},
		{"", "attachment"},
		{"....", "attachment"},
		{"héllo wörld.pdf", "héllo wörld.pdf"},
		{"photo\u202egnp.exe", "photognp.exe"},
		{"\u200b.\u200bexe", "exe"},
	}
	for entry in cases {
		got := attachmentSuggestedSaveName(entry[0])
		assert(
			got == entry[1],
			fmt.tprintf("expected %q to be offered as %q, got %q", entry[0], entry[1], got),
		)
	}
	long := strings.repeat("é", 200, context.temp_allocator)
	cut := attachmentSuggestedSaveName(long)
	assert(
		len(cut) <= common.ATTACHMENT_NAME_MAX_BYTES && len(cut) % 2 == 0,
		fmt.tprintf("expected a long name cut at a character boundary, got %d bytes", len(cut)),
	)
}

// Also times core:time cannot hold, and a text that is no time.
@(test)
testRemovalTimesReachEveryYear :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	cases := [?][2]string {
		{"2026-12-24 09:05:59.123456+00", "2026-12-24 09:05 UTC"},
		{"2026-12-24 09:05:59+02:30", "2026-12-24 06:35 UTC"},
		{"1970-01-01 00:00:00+00", "1970-01-01 00:00 UTC"},
		{"1969-12-31 23:59:59+00", "1969-12-31 23:59 UTC"},
		{"2000-02-29 12:00:00+00", "2000-02-29 12:00 UTC"},
		{"1600-02-29 23:15:00+00", "1600-02-29 23:15 UTC"},
		{"0001-01-01 00:00:00+00", "0001-01-01 00:00 UTC"},
		{"2300-03-01 00:30:00+01", "2300-02-28 23:30 UTC"},
		{"9999-12-31 23:59:59+00", "9999-12-31 23:59 UTC"},
		{"infinity", "infinity"},
	}
	for entry in cases {
		got := attachmentRemovalTimeText(entry[0])
		assert(
			got == entry[1],
			fmt.tprintf("expected %q shown as %q, got %q", entry[0], entry[1], got),
		)
	}
	// A key backup's file may name any second at all.
	for seconds in ([?]i64{min(i64), -62_135_596_801, 253_402_300_800, max(i64)}) {
		got := formatUnixTimeUTC(seconds)
		assert(
			got == "an unknown time",
			fmt.tprintf("expected second %d of no year from 1 to 9999, got %q", seconds, got),
		)
	}
}

@(test)
testComposerSendGateWaitsForUploads :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	file :: proc(status: ComposerFileStatus, encrypted := false) -> ^ComposerFile {
		result := new(ComposerFile, context.temp_allocator)
		result^ = ComposerFile {
			status    = status,
			encrypted = encrypted,
		}
		return result
	}
	blocked, reason := composerSendGate(nil, false)
	assert(!blocked && reason == "", "expected no files to leave Send alone")
	ready := []^ComposerFile{file(.Ready), file(.Ready)}
	blocked, reason = composerSendGate(ready, false)
	assert(!blocked, "expected finished uploads to allow Send")
	one := []^ComposerFile{file(.Ready), file(.Uploading)}
	blocked, reason = composerSendGate(one, false)
	assert(
		blocked && reason == "Waiting for 1 upload to finish…",
		fmt.tprintf("expected one upload waited for, got %q", reason),
	)
	two := []^ComposerFile{file(.Uploading), file(.Uploading), file(.Failed)}
	blocked, reason = composerSendGate(two, false)
	assert(
		blocked && reason == "Waiting for 2 uploads to finish…",
		fmt.tprintf("expected uploads to come before failures, got %q", reason),
	)
	failed := []^ComposerFile{file(.Ready), file(.Failed)}
	blocked, reason = composerSendGate(failed, false)
	assert(
		blocked && reason == "Remove the file that could not be uploaded to send",
		fmt.tprintf("expected a failed upload to keep Send shut, got %q", reason),
	)
	// A failure that a retry may fix says so; a file without its path cannot be tried again.
	again := []^ComposerFile{file(.Failed), file(.Failed)}
	again[0].retry = .Again
	blocked, reason = composerSendGate(again, false)
	assert(
		blocked && reason == "Remove the files that could not be uploaded to send",
		fmt.tprintf("expected no Retry named without a path, got %q", reason),
	)
	again[0].path = "/tmp/a.txt"
	blocked, reason = composerSendGate(again, false)
	assert(
		blocked && reason == "Retry or remove the files that could not be uploaded to send",
		fmt.tprintf("expected Retry named, got %q", reason),
	)
	blocked, reason = composerSendGate(again[:1], false)
	assert(
		blocked && reason == "Retry or remove the file that could not be uploaded to send",
		fmt.tprintf("expected Retry named for one file, got %q", reason),
	)
	// A photo whose details could not be found asks its question before any Retry.
	again[1].retry = .AsItIs
	blocked, reason = composerSendGate(again, false)
	assert(
		blocked && reason == PHOTO_DETAILS_GATE_TEXT,
		fmt.tprintf("expected the photo's question, got %q", reason),
	)
	// Several messages may have given their files back to one draft.
	many: [common.ATTACHMENTS_PER_MESSAGE_MAX + 1]^ComposerFile
	for &slot in many {
		slot = file(.Ready)
	}
	blocked, reason = composerSendGate(many[:], false)
	assert(
		blocked && strings.has_prefix(reason, ATTACHMENT_FILES_MAX_TEXT),
		fmt.tprintf("expected five files kept back, got %q", reason),
	)
	blocked, reason = composerSendGate(many[1:], false)
	assert(!blocked, "expected four files to allow Send")
	// The DM switch changed after the upload: the file has the wrong encryption.
	sealed := []^ComposerFile{file(.Ready, encrypted = true)}
	blocked, reason = composerSendGate(sealed, false)
	assert(
		blocked && reason == "A file was uploaded encrypted; remove it and attach it again",
		fmt.tprintf("expected an encrypted upload refused for a plaintext message, got %q", reason),
	)
	blocked, reason = composerSendGate(ready, true)
	assert(
		blocked && reason == "A file was uploaded unencrypted; remove it and attach it again",
		fmt.tprintf("expected a plaintext upload refused for a sealed message, got %q", reason),
	)
}

@(test)
testComposerChipsFollowTheirUploads :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	server := testDirectServer(UI_TEST_SERVER)
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	testPrepareRoomSend(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	State_serverConnection(&state, UI_TEST_SERVER).attachmentLimits = {
		enabled  = true,
		maxBytes = 4,
	}
	dir := configTestCreateTempDir("haychat_attachment_chips")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/five.bin", dir)
	assert(
		os.write_entire_file_from_bytes(path, transmute([]u8)string("12345"), os.perm(0o600)) ==
		nil,
		"expected a file",
	)

	// Too large for the server's limit: refused before the upload, kept as a failed chip.
	reason := State_composerAddFile(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0, path)
	assert(reason == "", fmt.tprintf("expected the file added as a chip, got %q", reason))
	chips := State_composerFiles(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		len(chips) == 1 &&
		chips[0].status == .Failed &&
		chips[0].error == common.ATTACHMENT_TOO_LARGE_MESSAGE &&
		chips[0].name == "five.bin" &&
		chips[0].fileSize == 5,
		fmt.tprintf("expected a failed chip saying the file is too large, got %v", chips),
	)
	view := buildComposerAttachmentsView(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		view.showAttach &&
		view.canAttach &&
		len(view.chips) == 1 &&
		view.chips[0].failed &&
		view.chips[0].detail == common.ATTACHMENT_TOO_LARGE_MESSAGE &&
		view.sendBlocked,
		fmt.tprintf("expected the failed chip to keep Send shut, got %v", view),
	)
	// Another conversation's draft does not see it.
	assert(
		len(State_composerFiles(&state, UI_TEST_SERVER, 2, 0)) == 0 &&
		len(State_composerFiles(&state, UI_TEST_SERVER, 0, ATTACHMENT_TEST_PEER)) == 0,
		"expected chips to belong to their conversation",
	)
	assert(
		!State_composerSend(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0),
		"expected Send refused while a file failed",
	)
	State_composerRemoveFile(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0, 0)
	assert(
		len(State_composerFiles(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)) == 0,
		"expected the chip removed",
	)

	// Transfer events move onto the chip they belong to.
	uiTestChip(&state, common.GENERAL_ROOM_ID, 0, 7, .Uploading)
	uiTestChip(&state, common.GENERAL_ROOM_ID, 0, 8, .Uploading)
	progress := ClientTransferEvent {
		kind      = .Progress,
		direction = .Upload,
		id        = 7,
		serverID  = UI_TEST_SERVER,
		bytes     = 1024,
		total     = 2048,
	}
	State_attachmentUITransferEvent(&state, &progress)
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		len(view.chips) == 2 &&
		view.chips[0].progress == 0.5 &&
		view.chips[0].detail == "50% of 2.0 KB" &&
		view.chips[1].progress == 0 &&
		view.sendBlocked &&
		view.gateReason == "Waiting for 2 uploads to finish…",
		fmt.tprintf("expected the first chip half done, got %v", view),
	)
	done := ClientTransferEvent {
		kind      = .Done,
		direction = .Upload,
		id        = 7,
		serverID  = UI_TEST_SERVER,
		hasBlobId = true,
		bytes     = 2048,
		total     = 2048,
	}
	done.blobId[0] = 0x77
	State_attachmentUITransferEvent(&state, &done)
	failure := ClientTransferEvent {
		kind      = .Error,
		direction = .Upload,
		id        = 8,
		serverID  = UI_TEST_SERVER,
		message   = common.ATTACHMENT_QUOTA_MESSAGE,
	}
	State_attachmentUITransferEvent(&state, &failure)
	chips = State_composerFiles(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		chips[0].status == .Ready &&
		chips[0].hasBlobId &&
		chips[0].blobId[0] == 0x77 &&
		chips[1].status == .Failed &&
		chips[1].error == common.ATTACHMENT_QUOTA_MESSAGE,
		fmt.tprintf("expected one chip ready and one failed, got %v", chips),
	)
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		view.chips[0].detail == "2.0 KB" &&
		view.chips[0].progress < 0 &&
		view.gateReason == "Remove the file that could not be uploaded to send",
		fmt.tprintf("expected the failure to keep Send shut, got %v", view),
	)
	State_composerRemoveFile(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0, 1)
	blocked, _ := State_composerSendGate(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(!blocked, "expected Send open once the failed chip is gone")

	// Four files at most: a fifth is refused with the reason, and nothing is added.
	uiTestChip(&state, common.GENERAL_ROOM_ID, 0, 9, .Ready)
	uiTestChip(&state, common.GENERAL_ROOM_ID, 0, 10, .Ready)
	uiTestChip(&state, common.GENERAL_ROOM_ID, 0, 11, .Ready)
	fifth := State_composerAddFile(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0, path)
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		fifth == ATTACHMENT_FILES_MAX_TEXT &&
		len(view.chips) == 4 &&
		!view.canAttach &&
		view.attachReason == ATTACHMENT_FILES_MAX_TEXT,
		fmt.tprintf("expected a fifth file refused, got %q and %v", fifth, view),
	)

	// Without AttachFiles the paperclip is disabled with the reason, and nothing is added.
	room := State_roomSummary(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID)
	if room != nil {
		room.myPermissions = {.SendMessages}
		denied := State_composerAddFile(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0, path)
		assert(
			denied == common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE,
			fmt.tprintf("expected files refused without AttachFiles, got %q", denied),
		)
	}
	// The transfer worker stops (a reconfigure): uploads still running fail, and their transfer
	// IDs, which a new worker hands out again, no longer match anything.
	uiTestChip(&state, 0, ATTACHMENT_TEST_PEER, 12, .Uploading)
	State_stopTransfers(&state)
	dmChips := State_composerFiles(&state, UI_TEST_SERVER, 0, ATTACHMENT_TEST_PEER)
	assert(
		len(dmChips) == 1 &&
		dmChips[0].status == .Failed &&
		dmChips[0].transferID == 0 &&
		dmChips[0].error == "The connection was lost; try again",
		fmt.tprintf("expected the running upload failed by the stop, got %v", dmChips),
	)
	// Attachments off: no paperclip at all.
	State_serverConnection(&state, UI_TEST_SERVER).attachmentLimits = {}
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, 0, ATTACHMENT_TEST_PEER)
	assert(!view.showAttach && !view.canAttach, "expected no paperclip while attachments are off")
}

// #140: Retry is offered by reason.
@(test)
testUploadRetryIsDecidedByReason :: proc(t: ^testing.T) {
	_ = t
	cases := [?]struct {
		message: string,
		retry:   ComposerFileRetry,
	} {
		{"connection lost", .Resume},
		{NOT_CONNECTED_MESSAGE, .Resume},
		{common.ATTACHMENT_TOO_MANY_UPLOADS_MESSAGE, .Resume},
		{common.ATTACHMENT_ALREADY_ACTIVE_MESSAGE, .Resume},
		{common.ATTACHMENT_TOO_LARGE_MESSAGE, .No},
		{common.ATTACHMENT_QUOTA_MESSAGE, .No},
		{common.ATTACHMENTS_DISABLED_MESSAGE, .No},
		{common.ATTACHMENT_NOT_MEMBER_MESSAGE, .No},
		{common.ATTACHMENT_UNKNOWN_RECIPIENT_MESSAGE, .No},
		{common.ATTACHMENT_ENCRYPTION_MISMATCH_MESSAGE, .No},
		{common.DIRECT_MESSAGE_RESTRICTED_MESSAGE, .No},
		{"The file is empty", .No},
		{ATTACHMENT_RETURNED_GONE_TEXT, .No},
		{"Cannot read the file", .Again},
		{common.ATTACHMENT_RATE_MESSAGE, .Again},
		{common.ATTACHMENT_STORAGE_FULL_MESSAGE, .Again},
		{common.ATTACHMENT_STORAGE_ERROR_MESSAGE, .Again},
		{common.ATTACHMENT_MISMATCH_MESSAGE, .Again},
		{common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE, .Again},
		{ATTACHMENT_UPLOAD_STOPPED_TEXT, .Again},
		{PHOTO_CHANGED_MESSAGE, .Again},
		{PHOTO_DETAILS_UNREADABLE_MESSAGE, .AsItIs},
	}
	for entry in cases {
		assert(
			attachmentUploadRetry(entry.message) == entry.retry,
			fmt.tprintf("expected %v for %q", entry.retry, entry.message),
		)
	}
}

// A connected state in GENERAL and room 2, which both take files, with a file to attach.
@(private = "file")
uiTestRoomsState :: proc(directory: string) -> (state: State, path: string) {
	state = testUpdateStateForServer(testDirectServer(UI_TEST_SERVER))
	testPrepareRoomSend(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	State_serverConnection(&state, UI_TEST_SERVER).attachmentLimits = {
		enabled  = true,
		maxBytes = 1000,
	}
	uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, {common.GENERAL_ROOM_ID, 2})
	path = fmt.tprintf("%s/notes.txt", directory)
	assert(os.write_entire_file(path, "12345") == nil, "expected a file")
	return
}

// The server's list of the rooms this account is in, with its permissions there.
uiTestListRooms :: proc(
	state: ^State,
	permissions: common.RoomPermissions,
	roomIDs: []int,
	roomType := common.RoomType.ChatAndVoice,
	serverID := UI_TEST_SERVER,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .RoomListReceived,
		serverID = serverID,
	}
	for roomID in roomIDs {
		append(
			&event.rooms,
			common.RoomSummary {
				id = roomID,
				name = strings.clone("room"),
				roomType = roomType,
				myPermissions = permissions,
			},
		)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// #140: a failed chip offers Retry while that can help, and Retry starts the same file again
// with every check made again.
@(test)
testRetryChecksTheFileAgain :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	directory := configTestCreateTempDir("haychat_attachment_retry")
	defer os.remove_all(directory)
	state, path := uiTestRoomsState(directory)
	defer State_deinit(&state)
	room := common.GENERAL_ROOM_ID
	chip :: proc(state: ^State) -> (^ComposerFile, ComposerChipView) {
		files := State_composerFiles(state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
		view := buildComposerAttachmentsView(state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
		assert(len(files) == 1 && len(view.chips) == 1, "expected one chip")
		return files[0], view.chips[0]
	}

	assert(os.remove(path) == nil, "expected the file removed")
	State_composerAddFile(&state, UI_TEST_SERVER, room, 0, path)
	file, view := chip(&state)
	assert(
		view.failed && view.canRetry && view.detail == "Cannot read the file",
		fmt.tprintf("expected a chip that can be tried again, got %v", view),
	)
	// The file is there now, but too large: another try could not help.
	large: [2000]u8
	assert(os.write_entire_file(path, large[:]) == nil, "expected the large file")
	State_composerRetryFile(&state, UI_TEST_SERVER, room, 0, 0)
	file, view = chip(&state)
	assert(
		file.fileSize == 2000 &&
		view.detail == common.ATTACHMENT_TOO_LARGE_MESSAGE &&
		!view.canRetry,
		fmt.tprintf("expected the size checked again, got %v", view),
	)
	// Without the button nothing starts, also when the file would fit now.
	assert(os.write_entire_file(path, "12345") == nil, "expected the small file")
	State_composerRetryFile(&state, UI_TEST_SERVER, room, 0, 0)
	file, view = chip(&state)
	assert(
		file.fileSize == 2000 && view.detail == common.ATTACHMENT_TOO_LARGE_MESSAGE,
		fmt.tprintf("expected the chip without Retry left as it was, got %v", view),
	)
	State_composerRemoveFile(&state, UI_TEST_SERVER, room, 0, 0)

	// It fits: the checks pass, and only the transfer worker is missing in this test.
	State_composerAddFile(&state, UI_TEST_SERVER, room, 0, path)
	file, view = chip(&state)
	assert(
		view.detail == NOT_CONNECTED_MESSAGE && view.canRetry,
		fmt.tprintf("expected the upload to fail for the worker only, got %v", view),
	)
	// No Retry while it could not start: no connection, or a room that takes no files.
	connection := State_serverConnection(&state, UI_TEST_SERVER)
	connection.status = .Disconnected
	_, view = chip(&state)
	assert(!view.canRetry, "expected no Retry without a connection")
	connection.status = .Established
	uiTestListRooms(&state, {.SendMessages}, {room, 2})
	_, view = chip(&state)
	assert(!view.canRetry, "expected no Retry without AttachFiles")
	uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, {room, 2})
	_, view = chip(&state)
	assert(view.canRetry, "expected Retry back with AttachFiles")
	// A file a refused message gave back has no path here to upload.
	file, _ = chip(&state)
	delete(file.path)
	file.path = ""
	_, view = chip(&state)
	assert(!view.canRetry, "expected no Retry without the file's path")
}

// #140: the chips follow what the account may do in their room.
@(test)
testChipsFollowTheirRoomsRights :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	directory := configTestCreateTempDir("haychat_attachment_rights")
	defer os.remove_all(directory)
	state, _ := uiTestRoomsState(directory)
	defer State_deinit(&state)
	general := common.GENERAL_ROOM_ID
	sent := sentTestUpload(&state, UI_TEST_SERVER, general, 0, 0x51, "sent.txt", false)
	other := sentTestUpload(&state, UI_TEST_SERVER, 2, 0, 0x52, "other.txt", false)
	State_composerReturnFiles(&state, UI_TEST_SERVER, general, 0, {{sent, "sent.txt"}})
	State_composerReturnFiles(&state, UI_TEST_SERVER, 2, 0, {{other, "other.txt"}})
	uiTestChip(&state, general, 0, 31, .Uploading)
	append(
		&state.attachmentPendingUploads,
		PendingAttachmentUpload{transferID = 31, serverID = UI_TEST_SERVER, roomID = general},
	)

	// Without AttachFiles the finished file stays in view and the gate says why, before Send;
	// the running upload is stopped.
	uiTestListRooms(&state, {.SendMessages}, {general, 2})
	view := buildComposerAttachmentsView(&state, UI_TEST_SERVER, general, 0)
	wanted := common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE + "; remove the files to send"
	assert(
		len(view.chips) == 2 &&
		!view.chips[0].failed &&
		view.chips[1].detail == ATTACHMENT_UPLOAD_STOPPED_TEXT &&
		view.sendBlocked &&
		view.gateReason == wanted &&
		len(state.attachmentPendingUploads) == 0,
		fmt.tprintf("expected the chips kept back with the reason, got %v", view),
	)
	// With the right back only the stopped one is in the way.
	uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, {general, 2})
	State_composerRemoveFile(&state, UI_TEST_SERVER, general, 0, 1)
	blocked, reason := State_composerSendGate(&state, UI_TEST_SERVER, general, 0)
	assert(!blocked, fmt.tprintf("expected Send open again, got %q", reason))
	// A lost connection is no reason to give files up.
	State_serverConnection(&state, UI_TEST_SERVER).status = .Disconnected
	blocked, _ = State_composerSendGate(&state, UI_TEST_SERVER, general, 0)
	assert(!blocked, "expected the files kept for the reconnect")
	State_serverConnection(&state, UI_TEST_SERVER).status = .Established

	// A room made voice-only by an edit: the chips are in view under the note.
	uiTestChip(&state, general, 0, 32, .Uploading)
	edited := common.RoomSummary {
		id       = general,
		name     = strings.clone("room"),
		roomType = .Voice,
	}
	State_roomEdited(&state, UI_TEST_SERVER, general, &edited)
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, general, 0)
	assert(
		len(view.chips) == 2 &&
		view.chips[1].detail == ATTACHMENT_UPLOAD_STOPPED_TEXT &&
		view.heldNote == "2 attached files wait here until you can send again",
		fmt.tprintf("expected both chips held, got %v", view),
	)
	State_composerRemoveFile(&state, UI_TEST_SERVER, general, 0, 1)
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, general, 0)
	assert(
		view.heldNote == "1 attached file waits here until you can send again",
		fmt.tprintf("expected one chip held, got %q", view.heldNote),
	)

	// An admin may attach anywhere; the right goes with the role (ServerAccountUpdated).
	uiTestListRooms(&state, {.SendMessages}, {general, 2})
	connection := State_serverConnection(&state, UI_TEST_SERVER)
	connection.isAdmin = true
	blocked, reason = State_composerSendGate(&state, UI_TEST_SERVER, general, 0)
	assert(!blocked, fmt.tprintf("expected an admin's file accepted, got %q", reason))
	uiTestChip(&state, general, 0, 33, .Uploading)
	revoked := ClientTransportRuntimeEvent {
		kind     = .AccountUpdated,
		serverID = UI_TEST_SERVER,
		nickname = strings.clone("tester"),
	}
	State_applyRuntimeEvent(&state, &revoked)
	ClientTransportRuntimeEvent_deinit(&revoked)
	view = buildComposerAttachmentsView(&state, UI_TEST_SERVER, general, 0)
	assert(
		len(view.chips) == 2 &&
		view.chips[1].detail == ATTACHMENT_UPLOAD_STOPPED_TEXT &&
		view.gateReason == wanted,
		fmt.tprintf("expected the upload stopped with the role gone, got %v", view),
	)
	State_composerRemoveFile(&state, UI_TEST_SERVER, general, 0, 1)

	// Out of room 2: its draft is gone, and so are its files. The other room's stay.
	uiTestListRooms(&state, common.ROOM_PERMISSIONS_DEFAULT, {general})
	assert(
		len(state.composerFiles) == 1 &&
		state.composerFiles[0].blobId == sent &&
		State_findUploadedAttachment(&state, UI_TEST_SERVER, other) == nil &&
		State_findUploadedAttachment(&state, UI_TEST_SERVER, sent) != nil,
		fmt.tprintf("expected only the left room's file gone, got %v", state.composerFiles),
	)
}

// #140: a removed server takes its chips, uploads, saves and open dialog with it, and nothing
// of another server's.
@(test)
testRemovedServerForgetsItsFiles :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	OTHER_SERVER :: UI_TEST_SERVER + 1
	state := testUpdateStateForServer(testDirectServer(UI_TEST_SERVER))
	defer State_deinit(&state)
	for serverID, index in ([?]int{UI_TEST_SERVER, OTHER_SERVER}) {
		blobId := sentTestUpload(&state, serverID, 0, 5, u8(0x61 + index), "a.txt", true)
		State_composerReturnFiles(&state, serverID, 0, 5, {{blobId, "a.txt"}})
		// One without a chip: a queued message's, or one on its way.
		_ = sentTestUpload(&state, serverID, 0, 5, u8(0x71 + index), "queued.txt", true)
		append(
			&state.attachmentPendingUploads,
			PendingAttachmentUpload {
				transferID = 1 + index,
				serverID = serverID,
				name = strings.clone("b.txt"),
				mediaType = strings.clone("text/plain"),
			},
		)
		append(
			&state.attachmentSaves,
			AttachmentSave {
				file = {serverID, .Direct, 5, 40, 0, 0},
				status = .Saved,
				path = strings.clone("/tmp/a.txt"),
			},
		)
	}
	state.attachmentRemoveDialog = {
		open = true,
		file = {UI_TEST_SERVER, .Direct, 5, 40, 0, 0},
		name = strings.clone("a.txt"),
	}
	State_attachmentsForgetServer(&state, UI_TEST_SERVER)
	assert(
		len(state.composerFiles) == 1 &&
		state.composerFiles[0].serverID == OTHER_SERVER &&
		len(state.attachmentUploads) == 2 &&
		state.attachmentUploads[0].serverID == OTHER_SERVER &&
		state.attachmentUploads[1].serverID == OTHER_SERVER &&
		len(state.attachmentPendingUploads) == 1 &&
		state.attachmentPendingUploads[0].serverID == OTHER_SERVER &&
		len(state.attachmentSaves) == 1 &&
		state.attachmentSaves[0].file.serverID == OTHER_SERVER &&
		!state.attachmentRemoveDialog.open,
		"expected only the other server's files left",
	)
	state.attachmentRemoveDialog = {
		open = true,
		file = {OTHER_SERVER, .Direct, 5, 40, 0, 0},
		name = strings.clone("a.txt"),
	}
	State_attachmentsForgetServer(&state, UI_TEST_SERVER)
	assert(state.attachmentRemoveDialog.open, "expected the other server's dialog left open")
}

// Removing a server in the settings takes its files along (State_reconfigureNetwork).
@(test)
testReconfigureForgetsARemovedServersFiles :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	state := testUpdateStateForServer(testDirectServer(UI_TEST_SERVER))
	defer State_deinit(&state)
	testApplyConnected(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	blobId := sentTestUpload(&state, UI_TEST_SERVER, 0, 5, 0x63, "a.txt", true)
	State_composerReturnFiles(&state, UI_TEST_SERVER, 0, 5, {{blobId, "a.txt"}})
	Server_deinit(&state.config.servers[0])
	clear(&state.config.servers)
	State_reconfigureNetwork(&state)
	assert(
		len(state.composerFiles) == 0 && len(state.attachmentUploads) == 0,
		"expected the removed server's chip and file key gone",
	)
}

// #140: "Saved as" and a failure stay while the user is in the conversation, and go once they
// were seen and the user is elsewhere; an error is not dropped before it could be read.
@(test)
testFinishedSavesGoOnceTheConversationIsLeft :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	state := testUpdateStateForServer(testDirectServer(UI_TEST_SERVER))
	defer State_deinit(&state)
	general := common.GENERAL_ROOM_ID
	save :: proc(
		state: ^State,
		kind: common.ReadMarkerKind,
		conversationID, messageID: int,
		status: AttachmentSaveStatus,
	) -> AttachmentFileRef {
		ref := AttachmentFileRef{UI_TEST_SERVER, kind, conversationID, messageID, 0, 0}
		append(
			&state.attachmentSaves,
			AttachmentSave{file = ref, status = status, path = strings.clone("/tmp/a.txt")},
		)
		return ref
	}
	has :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
		return State_attachmentSave(state, ref) != nil
	}
	saved := save(&state, .Room, general, 1, .Saved)
	failed := save(&state, .Room, general, 2, .Failed)
	running := save(&state, .Room, general, 3, .Saving)
	// The same number as the room's ID, but a direct conversation, not visited yet.
	direct := save(&state, .Direct, general, 1, .Saved)
	now := u64(1_000)
	State_settleAttachmentSaves(&state, now)
	now += 9_000
	State_settleAttachmentSaves(&state, now)
	assert(
		has(&state, saved) && has(&state, failed) && has(&state, direct),
		"expected nothing dropped while the user is in the room",
	)
	// The settings over the room are no visit elsewhere, and hide the error.
	state.settingsOpen = true
	State_settleAttachmentSaves(&state, now)
	now += 60_000
	State_settleAttachmentSaves(&state, now)
	assert(has(&state, saved) && has(&state, failed), "expected the settings to drop nothing")
	state.settingsOpen = false
	State_settleAttachmentSaves(&state, now)

	// To the direct conversation: the result is dropped, the error was seen for 9 seconds only.
	state.selected_dm_peer_id = general
	State_settleAttachmentSaves(&state, now)
	assert(
		!has(&state, saved) && has(&state, failed) && has(&state, running) && has(&state, direct),
		"expected only the seen result dropped",
	)
	now += 60_000
	State_settleAttachmentSaves(&state, now)
	assert(has(&state, failed), "expected the unread error to wait for the next visit")
	state.selected_dm_peer_id = 0
	State_settleAttachmentSaves(&state, now)
	assert(!has(&state, direct), "expected the direct conversation's result dropped when left")
	now += 1_000
	state.selected_channel_id = 2
	State_settleAttachmentSaves(&state, now)
	assert(!has(&state, failed), "expected the error dropped after ten seconds in view")

	// A save that ends while the user is elsewhere is still there for the visit.
	State_attachmentSave(&state, running).status = .Saved
	State_settleAttachmentSaves(&state, now)
	State_settleAttachmentSaves(&state, now + 60_000)
	assert(has(&state, running), "expected the unseen result kept")
}

@(test)
testFileCardsShowTheirSaves :: proc(t: ^testing.T) {
	testHoldLock(t, &e2eeSendBridgeTestMutex, proc() {
		e2eeFetchBridge = ClientServerTransport_fetchUserKeys
	})
	e2eeFetchBridge = attachmentTestFetchBridge
	defer free_all(context.temp_allocator)
	server := testDirectServer(UI_TEST_SERVER)
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	testPrepareRoomSend(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	serverKey, peerKey := testMessageSigner(&state, UI_TEST_SERVER, ATTACHMENT_TEST_PEER)
	refs := attachmentTestRefs()
	attachmentTestDeliver(&state, 40, "", peerKey, serverKey, refs[:], refs[:])
	entry := attachmentTestEntry(&state, 40)
	assert(entry != nil && len(entry.files) == 2, "expected the message with its two files")

	ref := AttachmentFileRef{UI_TEST_SERVER, .Room, common.GENERAL_ROOM_ID, 40, 0, 0}
	cards := buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		len(cards) == 2 &&
		cards[0].state == .Idle &&
		cards[0].detail == "1000 bytes · text/plain" &&
		cards[0].canSave &&
		!cards[0].canCancel,
		fmt.tprintf("expected two idle cards with Save…, got %v", cards),
	)
	// A message with only files is drawn as its cards (D15): the room view keeps no text.
	view := buildRoomView(&state)
	foundLine := false
	for line in view.lines {
		if line.messageID == 40 {
			foundLine = true
			assert(
				line.content == "" && len(line.cards) == 2 && !line.filesChanged,
				fmt.tprintf("expected a files-only line, got %v", line),
			)
		}
	}
	assert(foundLine, "expected the message in the room view")

	// Save…: the dialog is open, the suggested name is the sanitized one.
	name, beginError := State_beginAttachmentSave(&state, ref)
	assert(beginError == "" && name == "a.txt", fmt.tprintf("expected a.txt, got %q %q", name, beginError))
	_, again := State_beginAttachmentSave(&state, ref)
	assert(again != "", "expected a second Save… refused while the dialog is open")
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[0].state == .Choosing && !cards[0].canSave && cards[1].state == .Idle,
		fmt.tprintf("expected only the first card choosing, got %v", cards),
	)
	// Closed without a choice: the card is as before.
	State_attachmentSaveDialogClosed(&state, ref)
	assert(State_attachmentSave(&state, ref) == nil, "expected a cancelled dialog to leave no save")

	// Chosen, but no transfer worker in a test: the card shows why.
	_, _ = State_beginAttachmentSave(&state, ref)
	State_attachmentSaveChosen(&state, ref, "/tmp/haychat-test-a.txt")
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[0].state == .Failed && cards[0].status == NOT_CONNECTED_MESSAGE && cards[0].canSave,
		fmt.tprintf("expected the save to fail without a worker, got %v", cards[0]),
	)

	// Saving, with progress and Cancel, then each ending.
	save := State_attachmentSave(&state, ref)
	save.status = .Saving
	save.transferID = 21
	progress := ClientTransferEvent {
		kind      = .Progress,
		direction = .Download,
		id        = 21,
		serverID  = UI_TEST_SERVER,
		bytes     = 250,
		total     = 1000,
	}
	State_attachmentUITransferEvent(&state, &progress)
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[0].state == .Saving &&
		cards[0].status == "Saving… 25%" &&
		cards[0].progress == 0.25 &&
		cards[0].canCancel &&
		!cards[0].canSave,
		fmt.tprintf("expected the card saving with Cancel, got %v", cards[0]),
	)
	changed := ClientTransferEvent {
		kind      = .Error,
		direction = .Download,
		id        = 21,
		serverID  = UI_TEST_SERVER,
		message   = common.ATTACHMENT_CHANGED_MESSAGE,
	}
	State_attachmentUITransferEvent(&state, &changed)
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[0].state == .Failed && cards[0].status == common.ATTACHMENT_CHANGED_MESSAGE,
		fmt.tprintf("expected the D19 sentence, got %v", cards[0]),
	)
	// A file the server cannot find (its row kept, its file gone: #132) reads as unavailable.
	save = State_attachmentSave(&state, ref)
	save.status = .Saving
	notFound := ClientTransferEvent {
		kind      = .Error,
		direction = .Download,
		id        = 21,
		serverID  = UI_TEST_SERVER,
		message   = common.ATTACHMENT_NOT_FOUND_MESSAGE,
	}
	State_attachmentUITransferEvent(&state, &notFound)
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[0].state == .Failed && cards[0].status == ATTACHMENT_UNAVAILABLE_TEXT,
		fmt.tprintf("expected \"Attachment unavailable\", got %v", cards[0]),
	)
	save = State_attachmentSave(&state, ref)
	save.status = .Saving
	delete(save.path)
	save.path = strings.clone("/home/me/Downloads/a.txt")
	finished := ClientTransferEvent {
		kind      = .Done,
		direction = .Download,
		id        = 21,
		serverID  = UI_TEST_SERVER,
		bytes     = 1000,
		total     = 1000,
	}
	State_attachmentUITransferEvent(&state, &finished)
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[0].state == .Saved && cards[0].status == "Saved as a.txt" && cards[0].canSave,
		fmt.tprintf("expected the card saved, got %v", cards[0]),
	)
	delete(save.path)
	save.path = strings.clone("/home/me/Downloads/\u05d0.txt")
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(cards[0].status == "Saved as \u2068\u05d0.txt\u2069", "expected the name kept apart")
	// Cancel ends the save without a failure.
	save = State_attachmentSave(&state, ref)
	save.status = .Saving
	State_cancelAttachmentSave(&state, ref)
	assert(State_attachmentSave(&state, ref) == nil, "expected Cancel without a worker to drop it")

	// The worker's failures, as a card says them.
	assert(
		attachmentSaveErrorText(common.ATTACHMENT_NOT_FOUND_MESSAGE) == ATTACHMENT_UNAVAILABLE_TEXT,
		"expected a missing file to read as unavailable",
	)
	assert(
		attachmentSaveErrorText(common.ATTACHMENT_REMOVED_MESSAGE) ==
		common.ATTACHMENT_REMOVED_MESSAGE,
		"expected the removal sentence unchanged",
	)
	assert(
		attachmentSaveErrorText("cannot create the file") == "Cannot create the file",
		"expected other reasons with a capital letter",
	)

	// A removed file: its card says so and offers no Save…; the menu's Save… is disabled.
	removed := ClientTransportRuntimeEvent {
		kind              = .AttachmentRemoved,
		serverID          = UI_TEST_SERVER,
		attachmentRemoved = {
			blobId = refs[1].blobId,
			roomId = common.GENERAL_ROOM_ID,
			kind = .Admin,
		},
	}
	State_applyRuntimeEvent(&state, &removed)
	ClientTransportRuntimeEvent_deinit(&removed)
	cards = buildFileCardViews(
		&state,
		UI_TEST_SERVER,
		.Room,
		common.GENERAL_ROOM_ID,
		40,
		entry.files[:],
	)
	assert(
		cards[1].state == .Removed &&
		cards[1].status == common.ATTACHMENT_REMOVED_MESSAGE &&
		!cards[1].canSave,
		fmt.tprintf("expected the removed card, got %v", cards[1]),
	)
	_, removedSave := State_beginAttachmentSave(
		&state,
		AttachmentFileRef{UI_TEST_SERVER, .Room, common.GENERAL_ROOM_ID, 40, 1, 0},
	)
	assert(removedSave == common.ATTACHMENT_REMOVED_MESSAGE, "expected a removed file not saved")

	// The card's context menu: Save… and Copy file name; Remove attachment… for admins only.
	State_openContextMenu(
		&state,
		AttachmentMenuTarget{UI_TEST_SERVER, .Room, common.GENERAL_ROOM_ID, 40, 0},
		{},
	)
	menu := buildContextMenu(&state, {})
	assert(
		menu.visible &&
		len(menu.entries) == 2 &&
		menu.entries[0].action == .SaveAttachment &&
		menu.entries[0].enabled &&
		menu.entries[1].action == .CopyFileName,
		fmt.tprintf("expected Save… and Copy file name for a member, got %v", menu.entries),
	)
	effect := State_runContextMenuAction(&state, .CopyFileName, {})
	assert(effect.copyText == "a.txt", fmt.tprintf("expected the file name copied, got %q", effect.copyText))
	State_serverConnection(&state, UI_TEST_SERVER).isAdmin = true
	State_openContextMenu(
		&state,
		AttachmentMenuTarget{UI_TEST_SERVER, .Room, common.GENERAL_ROOM_ID, 40, 1},
		{},
	)
	menu = buildContextMenu(&state, {})
	assert(
		len(menu.entries) == 3 &&
		!menu.entries[0].enabled &&
		menu.entries[2].action == .RemoveAttachment &&
		!menu.entries[2].enabled,
		fmt.tprintf("expected a removed file's Save… and Remove disabled, got %v", menu.entries),
	)
	State_closeContextMenu(&state)
	// A file the message does not have closes the menu.
	State_openContextMenu(
		&state,
		AttachmentMenuTarget{UI_TEST_SERVER, .Room, common.GENERAL_ROOM_ID, 40, 2},
		{},
	)
	menu = buildContextMenu(&state, {})
	assert(!menu.visible, "expected a menu on a missing file to close")
	State_closeContextMenu(&state)
}

@(test)
testRemoveAttachmentConfirmation :: proc(t: ^testing.T) {
	testHoldLock(t, &e2eeSendBridgeTestMutex, proc() {
		e2eeFetchBridge = ClientServerTransport_fetchUserKeys
	})
	e2eeFetchBridge = attachmentTestFetchBridge
	defer free_all(context.temp_allocator)
	server := testDirectServer(UI_TEST_SERVER)
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	testPrepareRoomSend(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	serverKey, peerKey := testMessageSigner(&state, UI_TEST_SERVER, ATTACHMENT_TEST_PEER)
	refs := attachmentTestRefs()
	attachmentTestDeliver(&state, 41, "with files", peerKey, serverKey, refs[:], refs[:])
	ref := AttachmentFileRef{UI_TEST_SERVER, .Room, common.GENERAL_ROOM_ID, 41, 0, 0}

	// Not an admin: the confirmation does not open.
	assert(!State_openAttachmentRemoveDialog(&state, ref), "expected members not to remove files")
	State_serverConnection(&state, UI_TEST_SERVER).isAdmin = true
	assert(State_openAttachmentRemoveDialog(&state, ref), "expected an admin's confirmation")
	view := buildAttachmentRemoveDialogView(&state)
	assert(
		view.visible &&
		!view.done &&
		view.title == ATTACHMENT_REMOVE_TITLE &&
		strings.contains(view.text, "a.txt") &&
		view.status == "",
		fmt.tprintf("expected the confirmation for a.txt, got %v", view),
	)
	// A reason with a control character is refused before anything is sent.
	append(&state.attachmentRemoveDialog.reason, "spam\x01")
	State_submitAttachmentRemoveDialog(&state)
	view = buildAttachmentRemoveDialogView(&state)
	assert(
		!state.attachmentRemoveDialog.sent &&
		view.statusError &&
		view.status == common.ATTACHMENT_REMOVE_REASON_INVALID_MESSAGE,
		fmt.tprintf("expected the reason refused, got %v", view),
	)
	// The server's answer, as the admin request tracker holds it (a submit that went out
	// clears the local refusal first).
	delete(state.attachmentRemoveDialog.error)
	state.attachmentRemoveDialog.error = ""
	state.attachmentRemoveDialog.sent = true
	state.adminRequest = AdminRequestState {
		serverID = UI_TEST_SERVER,
		action   = .RemoveAttachment,
		blobID   = refs[0].blobId,
		pending  = true,
	}
	view = buildAttachmentRemoveDialogView(&state)
	assert(view.busy && view.status == "Waiting for the server…", "expected the dialog waiting")
	state.adminRequest.pending = false
	state.adminRequest.error = strings.clone(common.ATTACHMENT_NOT_FOUND_MESSAGE)
	view = buildAttachmentRemoveDialogView(&state)
	assert(
		view.statusError && view.status == common.ATTACHMENT_NOT_FOUND_MESSAGE && !view.done,
		fmt.tprintf("expected the refusal shown, got %v", view),
	)
	delete(state.adminRequest.error)
	state.adminRequest.error = ""
	state.adminRequest.result = strings.clone("Removed the attachment")
	view = buildAttachmentRemoveDialogView(&state)
	assert(view.done, "expected the dialog done once the server removed the file")
	State_closeAttachmentRemoveDialog(&state)
	assert(!state.attachmentRemoveDialog.open, "expected the dialog closed")
	// The file is already removed: the confirmation does not open.
	removed := ClientTransportRuntimeEvent {
		kind              = .AttachmentRemoved,
		serverID          = UI_TEST_SERVER,
		attachmentRemoved = {blobId = refs[0].blobId, roomId = common.GENERAL_ROOM_ID},
	}
	State_applyRuntimeEvent(&state, &removed)
	ClientTransportRuntimeEvent_deinit(&removed)
	assert(!State_openAttachmentRemoveDialog(&state, ref), "expected no removal of a removed file")
}

@(test)
testAdminStorageView :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	server := testDirectServer(UI_TEST_SERVER)
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	testApplyConnected(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	view := buildAdminStorageView(&state, UI_TEST_SERVER)
	assert(!view.hasUsage && !view.pending, "expected nothing before the server answered")
	users := ClientTransportRuntimeEvent {
		kind     = .UserListReceived,
		serverID = UI_TEST_SERVER,
	}
	append(&users.users, common.UserSummary{id = 77, nickname = strings.clone("bob")})
	State_applyRuntimeEvent(&state, &users)
	ClientTransportRuntimeEvent_deinit(&users)
	usage := ClientTransportRuntimeEvent {
		kind = .AttachmentUsageReceived,
		serverID = UI_TEST_SERVER,
		attachmentUsage = {usedBytes = 3 * 1024 * 1024, freeBytesKnown = false},
	}
	append(&usage.attachmentUsage.accounts, common.AttachmentAccountUsage{77, 2 * 1024 * 1024, 2})
	append(
		&usage.attachmentUsage.accounts,
		common.AttachmentAccountUsage{ATTACHMENT_TEST_SELF, 1024 * 1024, 1},
	)
	append(&usage.attachmentUsage.accounts, common.AttachmentAccountUsage{99, 10, 1})
	State_applyRuntimeEvent(&state, &usage)
	ClientTransportRuntimeEvent_deinit(&usage)
	view = buildAdminStorageView(&state, UI_TEST_SERVER)
	assert(
		view.hasUsage &&
		view.used == "3.0 MB" &&
		view.capacity == "No limit" &&
		view.free == ADMIN_STORAGE_UNKNOWN_TEXT &&
		len(view.accounts) == 3,
		fmt.tprintf("expected the totals with unknown free space, got %v", view),
	)
	assert(
		view.accounts[0].label == "bob" &&
		view.accounts[0].bytes == "2.0 MB" &&
		view.accounts[0].count == "2 files" &&
		strings.has_suffix(view.accounts[1].label, "(you)") &&
		view.accounts[1].count == "1 file" &&
		view.accounts[2].label == "User 99",
		fmt.tprintf("expected the accounts named from the user list, got %v", view.accounts),
	)
	connection := State_serverConnection(&state, UI_TEST_SERVER)
	connection.attachmentUsage.capacityBytes = 1024 * 1024 * 1024
	connection.attachmentUsage.freeBytes = 512 * 1024 * 1024
	connection.attachmentUsage.freeBytesKnown = true
	view = buildAdminStorageView(&state, UI_TEST_SERVER)
	assert(
		view.capacity == "1.0 GB" && view.free == "512.0 MB",
		fmt.tprintf("expected capacity and free space, got %v", view),
	)
	assert(view.pager.pageCount == 1, "expected no pager for three accounts")

	// #140: a long list comes a page at a time, like the Members table's.
	for index in 0 ..< 42 {
		append(
			&connection.attachmentUsage.accounts,
			common.AttachmentAccountUsage{1000 + index, 1, 1},
		)
	}
	view = buildAdminStorageView(&state, UI_TEST_SERVER)
	assert(
		len(view.accounts) == ADMIN_STORAGE_PAGE_SIZE &&
		view.accounts[0].label == "bob" &&
		view.pager.pageLabel == "Page 1 of 3",
		fmt.tprintf("expected the first of three pages, got %v", view.pager),
	)
	State_setAdminStoragePage(&state, 2)
	view = buildAdminStorageView(&state, UI_TEST_SERVER)
	assert(
		len(view.accounts) == 5 &&
		view.accounts[0].userID == 1000 + 37 &&
		view.accounts[4].userID == 1000 + 41 &&
		view.pager.pageLabel == "Page 3 of 3",
		fmt.tprintf("expected the last five accounts, got %v", view.accounts),
	)
	// The next answer is shorter: the last page there is.
	resize(&connection.attachmentUsage.accounts, 21)
	view = buildAdminStorageView(&state, UI_TEST_SERVER)
	assert(
		len(view.accounts) == 1 && view.pager.page == 1 && view.pager.pageCount == 2,
		fmt.tprintf("expected the page clamped, got %v", view.pager),
	)
}

@(test)
testFileDialogQueueAnswers :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	queue := FileDialogQueue_create()
	FileDialogQueue_pushPicked(queue, "/tmp/a.txt")
	FileDialogQueue_pushPicked(queue, "/tmp/b c.txt")
	answers := FileDialogQueue_take(queue)
	assert(
		len(answers) == 1 &&
		answers[0].kind == .Open &&
		answers[0].target.current &&
		len(answers[0].paths) == 2 &&
		answers[0].paths[1] == "/tmp/b c.txt",
		fmt.tprintf("expected the picks as one answer for the composer on screen, got %v", answers),
	)
	for &answer in answers {
		FileDialogAnswer_deinit(&answer)
	}
	delete(answers)
	again := FileDialogQueue_take(queue)
	assert(len(again) == 0, "expected the picks taken once")
	delete(again)
	_, none := FileDialogQueue_takeNextSavePath(queue)
	assert(!none, "expected no save answer before save-path")
	FileDialogQueue_setNextSavePath(queue, "/tmp/first")
	FileDialogQueue_setNextSavePath(queue, "/tmp/out.bin")
	path, ok := FileDialogQueue_takeNextSavePath(queue)
	assert(ok && path == "/tmp/out.bin", fmt.tprintf("expected the last save-path, got %q", path))
	delete(path)
	_, twice := FileDialogQueue_takeNextSavePath(queue)
	assert(!twice, "expected a save-path answer used once")
	FileDialogQueue_pushPicked(queue, "/tmp/left.txt")
	assert(FileDialogQueue_destroy(queue), "expected the queue freed with no dialog open")
}

@(test)
testPickedFilesGoToTheComposerOnScreen :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	server := testDirectServer(UI_TEST_SERVER)
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	testPrepareRoomSend(&state, UI_TEST_SERVER, ATTACHMENT_TEST_SELF)
	State_serverConnection(&state, UI_TEST_SERVER).attachmentLimits = {
		enabled  = true,
		maxBytes = 1,
	}
	State_switchToChannel(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID)
	serverID, roomID, peerUserID, ok := State_currentComposer(&state)
	assert(
		ok && serverID == UI_TEST_SERVER && roomID == common.GENERAL_ROOM_ID && peerUserID == 0,
		fmt.tprintf("expected #general on screen, got %d %d %d", serverID, roomID, peerUserID),
	)
	FileDialogQueue_pushPicked(State_fileDialogs(&state), "/nonexistent/picked.txt")
	assert(State_pollFileDialogs(&state), "expected the pick applied")
	chips := State_composerFiles(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(
		len(chips) == 1 &&
		chips[0].name == "picked.txt" &&
		chips[0].status == .Failed &&
		chips[0].error == "Cannot read the file",
		fmt.tprintf("expected an unreadable pick as a failed chip, got %v", chips),
	)
	// A dropped file goes the same way.
	State_dropFile(&state, "/nonexistent/dropped.txt")
	chips = State_composerFiles(&state, UI_TEST_SERVER, common.GENERAL_ROOM_ID, 0)
	assert(len(chips) == 2 && chips[1].name == "dropped.txt", "expected the dropped file's chip")
	assert(!State_pollFileDialogs(&state), "expected nothing more to apply")
}

@(test)
testTranscriptUnitKeysRoundTrip :: proc(t: ^testing.T) {
	_ = t
	for messageID in ([?]int{0, 1, 41, 1 << 40, -1, -7}) {
		for slot in 0 ..< 8 {
			gotID, gotSlot := transcriptUnitDecode(transcriptUnitKey(messageID, slot))
			assert(
				gotID == messageID && gotSlot == slot,
				fmt.tprintf("expected %d/%d back, got %d/%d", messageID, slot, gotID, gotSlot),
			)
		}
	}
}
