package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Files kept for a message report (#316, database_held_files.odin) against a migrated schema of
// their own (HAYCHAT_DATABASE_SQL_TEST=1). Each test runs in one transaction, in which now() is
// one moment: time passes by moving held_until back.

HELD_TEST_SIZE :: 100

// Gives a room message, or sender's direct message to recipient, a file and the signature over
// it. The blob's ID is made of fill alone, so that two runs name the same.
@(private = "file")
heldTestAttach :: proc(
	world: ReportTestWorld,
	message: ^ReportTestMessage,
	sender: ReportTestAccount,
	fill: u8,
	recipient := 0,
) -> common.AttachmentBlobID {
	ref := common.AttachmentRef {
		size      = HELD_TEST_SIZE,
		name      = "proof.txt",
		mediaType = "text/plain",
	}
	for &value in ref.blobId {
		value = fill
	}
	for &value in ref.sha256 {
		value = 0x0b
	}
	blob := ref.blobId
	signed: bool
	if message.kind == .Room {
		message.signature, signed = common.signPlaintextRoomMessage(
			common.PlaintextRoomMessageFields {
				serverIdentityPublicKey = world.serverKey,
				roomID = message.conversationID,
				senderUserID = sender.id,
				clientMessageID = message.original,
			},
			message.content,
			serverTestSigningKey(sender.privateKey),
			{ref},
		)
	} else {
		message.signature, signed = common.signPlaintextDirectMessage(
			common.PlaintextDirectMessageFields {
				serverIdentityPublicKey = world.serverKey,
				senderUserID = sender.id,
				recipientUserID = recipient,
				clientMessageID = message.original,
			},
			message.content,
			serverTestSigningKey(sender.privateKey),
			{ref},
		)
	}
	assert(signed, "expected the message signed with its file")
	place := fmt.tprintf("%d, NULL", message.conversationID)
	column := "chat_message_id"
	if message.kind == .Direct {
		place = fmt.tprintf(
			"NULL, (SELECT recipient_user_id FROM direct_messages WHERE id = %d)",
			message.messageID,
		)
		column = "direct_message_id"
	}
	reportTestExec(
		world,
		"INSERT INTO attachments (blob_id, owner_user_id, room_id, peer_user_id, encrypted, " +
		"state, size, received, sha256, %s, completed_at, bound_at, position, name, " +
		"media_type) VALUES (decode('%s', 'hex'), %d, %s, false, 2, %d, %d, " +
		"decode(repeat('0b', 32), 'hex'), %d, now(), now(), 0, 'proof.txt', 'text/plain')",
		column,
		reportTestHex(blob[:]),
		sender.id,
		place,
		HELD_TEST_SIZE,
		HELD_TEST_SIZE,
		message.messageID,
	)
	return blob
}

@(private = "file")
heldTestIDs :: proc(blobs: []common.AttachmentBlobID) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for &blob, index in blobs {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		fmt.sbprintf(&builder, "%02x", blob[0])
	}
	return strings.to_string(builder)
}

// A delete's answer: its outcome, readers, the files that read removed and those held.
@(private = "file")
heldTestDelete :: proc(
	world: ReportTestWorld,
	message: ReportTestMessage,
	actor: int,
	recipient := 0,
	moderation := false,
) -> string {
	room := message.kind == .Room
	said := heldTestChanged(
		world,
		common.DatabaseMessageChangeRequest {
			action = room ? .DeleteRoom : .DeleteDirect,
			actorUserId = actor,
			roomId = room ? message.conversationID : 0,
			peerUserId = recipient,
			messageId = message.messageID,
			originalClientMessageId = message.original,
			signature = moderation ? {} : DATABASE_TEST_SIGNATURE,
			moderation = moderation,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	// The same when the answer was lost and the router asks later (#329): it must not delete then
	// what the delete kept.
	heldTestIs(
		heldTestChanged(
			world,
			common.DatabaseUnknownOutcomeRequest {
				kind = room ? .DeleteRoom : .DeleteDirect,
				actorUserId = actor,
				roomId = room ? message.conversationID : 0,
				peerUserId = recipient,
				messageId = message.messageID,
			},
		),
		said,
		"a delete that is looked up",
	)
	return said
}

@(private = "file")
heldTestChanged :: proc(
	world: ReportTestWorld,
	request: common.DatabaseQueryRequest,
) -> string {
	response := databaseExecuteRequest(world.conn, request)
	defer IPC__database_query_response_deinit(response)
	changed, ok := response.result.(common.DatabaseMessageChangeResult)
	assert(response.success && ok, response.message)
	return fmt.tprintf(
		"%v removed=%s held=%s",
		changed.outcome,
		heldTestIDs(changed.removedBlobs[:]),
		heldTestIDs(changed.heldBlobs[:]),
	)
}

// Closes a report: the outcome and the files that go with it, "41 Admin" for one that its sender
// removed by hand.
@(private = "file")
heldTestClose :: proc(world: ReportTestWorld, actor, reportID: int) -> string {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseCloseMessageReportRequest{actorUserId = actor, reportId = reportID},
	)
	defer IPC__database_query_response_deinit(response)
	closed, ok := response.result.(common.DatabaseCloseMessageReportResult)
	assert(response.success && ok, response.message)
	builder := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&builder, "%v released=", closed.outcome)
	for blob, index in closed.releasedBlobs {
		fmt.sbprintf(&builder, "%s%02x", index > 0 ? "," : "", blob.blobId[0])
		if blob.removalKind != .MessageDeleted {
			fmt.sbprintf(&builder, " %v", blob.removalKind)
		}
	}
	return strings.to_string(builder)
}

// What a download by user answers: "Applied", "Removed MessageDeleted", "NotFound".
@(private = "file")
heldTestDownload :: proc(
	world: ReportTestWorld,
	user: int,
	blob: common.AttachmentBlobID,
) -> string {
	check := attachmentSQLTestAction(world.conn, .DownloadCheck, user, blob)
	if check.outcome == .Removed {
		return fmt.tprintf("Removed %v", check.removalKind)
	}
	return fmt.tprintf("%v", check.outcome)
}

// Remove attachment by user: its answer to the router, which is the same when it was lost and the
// router asks later (#329).
@(private = "file")
heldTestRemove :: proc(
	world: ReportTestWorld,
	user: int,
	blob: common.AttachmentBlobID,
	reason := "",
) -> string {
	result := attachmentSQLTestRemove(world.conn, user, blob, reason)
	said := heldTestRemovalText(result)
	if result.outcome == .Applied {
		heldTestIs(heldTestRemoval(world, user, blob), said, "a removal that is looked up")
	}
	return said
}

@(private = "file")
heldTestRemovalText :: proc(result: common.DatabaseAttachmentResult) -> string {
	removal := result.removal
	return fmt.tprintf(
		"%v owner=%d readers=%v %v kept=%v",
		result.outcome,
		removal.ownerUserId,
		removal.readerUserIds[:],
		removal.kind,
		removal.kept,
	)
}

// What the router hears when it looks up user's removal of blob, whose answer was lost.
@(private = "file")
heldTestRemoval :: proc(
	world: ReportTestWorld,
	user: int,
	blob: common.AttachmentBlobID,
) -> string {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseUnknownOutcomeRequest {
			kind = .RemoveFile,
			actorUserId = user,
			blobId = blob,
		},
	)
	defer IPC__database_query_response_deinit(response)
	found, ok := response.result.(common.DatabaseAttachmentResult)
	assert(response.success && ok, response.message)
	return heldTestRemovalText(found)
}

// The file of report in the list of actor: "there", "kept KIND" when it is there for the report
// alone, "gone KIND", "none" or "no report".
@(private = "file")
heldTestListed :: proc(world: ReportTestWorld, actor, reportID: int, closed := false) -> string {
	response, listed := reportTestList(world, actor, closed)
	defer IPC__database_query_response_deinit(response)
	for entry in listed.entries {
		if entry.id != reportID {
			continue
		}
		if len(entry.attachments) == 0 {
			return "none"
		}
		file := entry.attachments[0]
		if !file.removed && file.removalKind == .Unknown {
			return "there"
		}
		return fmt.tprintf("%s %v", file.removed ? "gone" : "kept", file.removalKind)
	}
	return "no report"
}

// The files the hourly pass lists, and whether the startup scan would keep blob's.
@(private = "file")
heldTestPass :: proc(world: ReportTestWorld) -> string {
	result := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .TombstoneFiles, limit = 1000},
	)
	ids := make([dynamic]common.AttachmentBlobID, context.temp_allocator)
	for blob in result.blobs {
		append(&ids, blob.blobId)
	}
	return heldTestIDs(ids[:])
}

@(private = "file")
heldTestKept :: proc(world: ReportTestWorld, blob: common.AttachmentBlobID) -> bool {
	ids := make([dynamic]common.AttachmentBlobID, context.temp_allocator)
	append(&ids, blob)
	result := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .Known, blobIds = ids},
	)
	assert(len(result.blobs) == 1, "expected the row found")
	return result.blobs[0].held
}

// Moves the end of blob's hold by an interval.
@(private = "file")
heldTestMove :: proc(world: ReportTestWorld, blob: common.AttachmentBlobID, by: string) {
	blob := blob
	reportTestExec(
		world,
		"UPDATE attachments SET held_until = held_until + interval '%s' " +
		"WHERE blob_id = decode('%s', 'hex')",
		by,
		reportTestHex(blob[:]),
	)
}

@(private = "file")
heldTestIs :: proc(got, expected, what: string, loc := #caller_location) {
	assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got), loc)
}

// The statements' number of days is the constant the texts and the log use.
@(test)
testHeldFilesUseTheConstant :: proc(t: ^testing.T) {
	_ = t
	days := fmt.tprintf("interval '%d days'", common.MESSAGE_REPORT_FILES_KEPT_DAYS)
	heldTestIs(DATABASE_REPORTED_FILES_KEPT_SQL, days, "the longest hold")
}

// Who gets the file of a message its sender deleted while a report about it was open: those who
// handle the report at the time of the download, and nobody else, the sender least of all.
@(test)
testHeldFilesAreForTheHandlersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "held_handlers")
	room := reportTestRoom(world, "held")
	alice := reportTestAccount(world, "hh-alice", []int{room})
	bob := reportTestAccount(world, "hh-bob", []int{room})
	carol := reportTestAccount(world, "hh-carol", []int{room})
	moderator := reportTestAccount(world, "hh-moderator", []int{room})
	role := reportTestModerates(world, room, moderator.id)
	outsider := reportTestAccount(world, "hh-outsider")
	admin := reportTestAccount(world, "hh-admin", admin = true)

	inRoom := reportTestPostRoom(world, room, alice, "in the room")
	roomBlob := heldTestAttach(world, &inRoom, alice, 0x11)
	direct := reportTestPostDirect(world, alice, bob, "directly")
	directBlob := heldTestAttach(world, &direct, alice, 0x12, bob.id)
	roomReport := reportTestExpect(world, inRoom, bob.id, .Filed, "the room message")
	directReport := reportTestExpect(world, direct, bob.id, .Filed, "the direct message")

	heldTestIs(
		heldTestDelete(world, inRoom, alice.id),
		"Applied removed=11 held=11",
		"a reported room message",
	)
	heldTestIs(
		heldTestDelete(world, direct, alice.id, bob.id),
		"Applied removed=12 held=12",
		"a reported direct message",
	)
	assert(heldTestKept(world, roomBlob), "expected the startup scan to keep the file")
	heldTestIs(heldTestPass(world), "", "the hourly pass")
	heldTestIs(
		reportTestHeldDays(world, roomBlob),
		"30",
		"the days until the file goes at the latest",
	)

	GONE :: "Removed MessageDeleted"
	KEPT :: "kept MessageDeleted"
	Check :: struct {
		user:         int,
		room, direct: string,
		what:         string,
	}
	for check in ([]Check {
			{admin.id, "Applied", "Applied", "an admin"},
			{moderator.id, "Applied", "NotFound", "who moderates the room"},
			{alice.id, GONE, GONE, "the sender"},
			{bob.id, GONE, GONE, "the reporter"},
			{carol.id, GONE, "NotFound", "a member"},
			{outsider.id, "NotFound", "NotFound", "somebody else"},
		}) {
		heldTestIs(heldTestDownload(world, check.user, roomBlob), check.room, check.what)
		heldTestIs(heldTestDownload(world, check.user, directBlob), check.direct, check.what)
	}
	heldTestIs(heldTestListed(world, admin.id, roomReport.id), KEPT, "the room report")
	heldTestIs(heldTestListed(world, admin.id, directReport.id), KEPT, "the direct report")
	heldTestIs(heldTestListed(world, moderator.id, roomReport.id), KEPT, "the moderator's")

	// It follows what the account may do at the time of the download.
	reportTestExec(world, "UPDATE users SET banned_at = now() WHERE id = %d", admin.id)
	heldTestIs(heldTestDownload(world, admin.id, roomBlob), "NotFound", "a banned admin")
	reportTestExec(world, "UPDATE users SET banned_at = NULL WHERE id = %d", admin.id)
	reportTestExec(world, "DELETE FROM user_server_roles WHERE role_id = %d", role)
	heldTestIs(
		heldTestDownload(world, moderator.id, roomBlob),
		GONE,
		"a moderator whose role is gone",
	)
	// An admin who is the reported account handles no report about itself.
	databaseAdminTestGrant(world.conn, alice.id)
	heldTestIs(heldTestDownload(world, alice.id, roomBlob), GONE, "the sender as an admin")
	heldTestIs(heldTestDownload(world, alice.id, directBlob), GONE, "the sender as an admin")
}

// The whole days until blob's file goes.
@(private = "file")
reportTestHeldDays :: proc(world: ReportTestWorld, blob: common.AttachmentBlobID) -> string {
	blob := blob
	return databaseAdminTestValue(
		world.conn,
		fmt.tprintf(
			"SELECT extract(day FROM held_until - removed_at)::text FROM attachments " +
			"WHERE blob_id = decode('%s', 'hex')",
			reportTestHex(blob[:]),
		),
	)
}

// Which deletes hold a file: the sender's own, while a report that lists it is open, so one of the
// original. Nothing else does, and a file that went never comes back.
@(test)
testHeldFilesNeedAnOpenReportAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "held_reports")
	room := reportTestRoom(world, "held")
	alice := reportTestAccount(world, "hr-alice", []int{room})
	bob := reportTestAccount(world, "hr-bob", []int{room})
	carol := reportTestAccount(world, "hr-carol", []int{room})
	moderator := reportTestAccount(world, "hr-moderator", []int{room})
	reportTestModerates(world, room, moderator.id)
	admin := reportTestAccount(world, "hr-admin", admin = true)
	GONE :: "gone MessageDeleted"
	KEPT :: "kept MessageDeleted"

	// The delete comes first: the report is about a message without files.
	early := reportTestPostRoom(world, room, alice, "deleted first")
	earlyBlob := heldTestAttach(world, &early, alice, 0x21)
	other := reportTestPostRoom(world, room, alice, "another reported one")
	reportTestExpect(world, other, bob.id, .Filed, "another message")
	heldTestIs(
		heldTestDelete(world, early, alice.id),
		"Applied removed=21 held=",
		"a message without a report",
	)
	earlyReport := reportTestExpect(world, early, bob.id, .Filed, "a deleted message")
	heldTestIs(heldTestListed(world, admin.id, earlyReport.id), GONE, "a report after the delete")
	heldTestIs(
		heldTestDownload(world, admin.id, earlyBlob),
		"Removed MessageDeleted",
		"a report after the delete",
	)
	assert(!heldTestKept(world, earlyBlob), "expected the startup scan to delete the file")

	// A moderator's delete, also as the answer to a report, takes the files.
	moderated := reportTestPostRoom(world, room, alice, "moderated")
	heldTestAttach(world, &moderated, alice, 0x22)
	moderatedReport := reportTestExpect(world, moderated, bob.id, .Filed, "to be moderated")
	heldTestIs(
		heldTestDelete(world, moderated, moderator.id, moderation = true),
		"Applied removed=22 held=",
		"a moderator's delete",
	)
	heldTestIs(heldTestListed(world, admin.id, moderatedReport.id), GONE, "a moderator's delete")

	// But not a moderator's delete of their own message: that is the sender's.
	own := reportTestPostRoom(world, room, moderator, "a moderator's own")
	heldTestAttach(world, &own, moderator, 0x23)
	ownReport := reportTestExpect(world, own, bob.id, .Filed, "a moderator's message")
	heldTestIs(
		heldTestDelete(world, own, moderator.id, moderation = true),
		"Applied removed=23 held=23",
		"a reported moderator's own delete, as a moderator",
	)
	heldTestIs(heldTestListed(world, admin.id, ownReport.id), KEPT, "a moderator's own delete")

	// A closed report holds nothing.
	closed := reportTestPostRoom(world, room, alice, "closed before")
	heldTestAttach(world, &closed, alice, 0x24)
	closedReport := reportTestExpect(world, closed, bob.id, .Filed, "to be closed")
	heldTestIs(heldTestClose(world, admin.id, closedReport.id), "Applied released=", "a close")
	heldTestIs(
		heldTestDelete(world, closed, alice.id),
		"Applied removed=24 held=",
		"a message whose report is closed",
	)

	// The report of an edit lists no file, so it holds none: nobody could open it.
	edited := reportTestPostRoom(world, room, alice, "before the edit")
	editedBlob := heldTestAttach(world, &edited, alice, 0x25)
	edit := reportTestEdit(world, edited, alice, bob, "after the edit")
	editReport := reportTestExpect(world, edit, bob.id, .Filed, "an edit")
	heldTestIs(
		heldTestDelete(world, edited, alice.id),
		"Applied removed=25 held=",
		"a message with a reported edit alone",
	)
	heldTestIs(heldTestListed(world, admin.id, editReport.id), "none", "the report of an edit")
	heldTestIs(
		heldTestDownload(world, admin.id, editedBlob),
		"NotFound",
		"a file no report lists",
	)
	assert(!heldTestKept(world, editedBlob), "expected the startup scan to delete the file")
	directly := reportTestPostDirect(world, alice, bob, "before the edit")
	heldTestAttach(world, &directly, alice, 0x26, bob.id)
	directEdit := reportTestEdit(world, directly, alice, bob, "after the edit")
	reportTestExpect(world, directEdit, bob.id, .Filed, "an edit of a direct message")
	heldTestIs(
		heldTestDelete(world, directly, alice.id, bob.id),
		"Applied removed=26 held=",
		"a direct message with a reported edit alone",
	)

	// With the original reported beside the edit, that report holds them, and only that one.
	both := reportTestPostRoom(world, room, alice, "before the edit")
	bothBlob := heldTestAttach(world, &both, alice, 0x27)
	bothEdit := reportTestEdit(world, both, alice, bob, "after the edit")
	bothEditReport := reportTestExpect(world, bothEdit, bob.id, .Filed, "the edit")
	first := reportTestExpect(world, both, bob.id, .Filed, "the original")
	heldTestIs(
		heldTestDelete(world, both, alice.id),
		"Applied removed=27 held=27",
		"a message whose original and edit are reported",
	)
	heldTestIs(heldTestListed(world, admin.id, bothEditReport.id), "none", "the edit's report")
	// Somebody else reports the original while its files are held for that one: they are there.
	second := reportTestExpect(world, both, carol.id, .Filed, "the original afterwards")
	heldTestIs(heldTestListed(world, admin.id, second.id), KEPT, "the original afterwards")
	heldTestIs(heldTestDownload(world, admin.id, bothBlob), "Applied", "the original's file")
	// And they stay until the last of these two is closed, although the edit's is open still.
	heldTestIs(heldTestClose(world, admin.id, second.id), "Applied released=", "the first of two")
	heldTestIs(
		heldTestListed(world, admin.id, second.id, closed = true),
		KEPT,
		"a closed report beside an open one",
	)
	heldTestIs(
		heldTestDownload(world, admin.id, bothBlob),
		"Applied",
		"a closed report beside an open one",
	)
	heldTestIs(
		heldTestClose(world, admin.id, first.id),
		"Applied released=27",
		"the last report of the original, with the edit's open",
	)
	heldTestIs(
		heldTestListed(world, admin.id, first.id, closed = true),
		GONE,
		"both reports of the original closed",
	)
	heldTestIs(
		heldTestDownload(world, admin.id, bothBlob),
		"Removed MessageDeleted",
		"both reports of the original closed",
	)
	assert(!heldTestKept(world, bothBlob), "expected the startup scan to delete the file")
	heldTestIs(
		heldTestClose(world, admin.id, first.id),
		"AlreadyClosed released=",
		"closing twice",
	)
	heldTestIs(
		heldTestClose(world, admin.id, bothEditReport.id),
		"Applied released=",
		"the edit's report",
	)
	// Reported once more, the message has no file any more.
	again := reportTestExpect(world, both, bob.id, .Filed, "a report after the close")
	heldTestIs(heldTestListed(world, admin.id, again.id), GONE, "a report after the close")
	heldTestIs(heldTestClose(world, admin.id, again.id), "Applied released=", "its close")
}

// The other ends of a hold: its 30 days, a report closed in SQL, an admin's Remove attachment,
// the operator's helper, a missing file, and the room.
@(test)
testHeldFilesEndAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "held_ends")
	room := reportTestRoom(world, "held")
	alice := reportTestAccount(world, "he-alice", []int{room})
	bob := reportTestAccount(world, "he-bob", []int{room})
	admin := reportTestAccount(world, "he-admin", admin = true)
	GONE :: "Removed MessageDeleted"

	held :: proc(
		world: ReportTestWorld,
		room: int,
		alice, bob: ReportTestAccount,
		fill: u8,
		editToo := false,
	) -> (
		common.AttachmentBlobID,
		int,
	) {
		message := reportTestPostRoom(world, room, alice, "held")
		blob := heldTestAttach(world, &message, alice, fill)
		if editToo {
			edit := reportTestEdit(world, message, alice, bob, "edited")
			reportTestExpect(world, edit, bob.id, .Filed, "its edit")
		}
		report := reportTestExpect(world, message, bob.id, .Filed, "a held message")
		heldTestIs(
			heldTestDelete(world, message, alice.id),
			fmt.tprintf("Applied removed=%02x held=%02x", fill, fill),
			"a held message",
		)
		return blob, report.id
	}

	// 30 days, with the report still open.
	late, lateReport := held(world, room, alice, bob, 0x31)
	heldTestMove(world, late, "-30 days")
	heldTestIs(heldTestDownload(world, admin.id, late), GONE, "after 30 days")
	heldTestIs(
		heldTestListed(world, admin.id, lateReport),
		"gone MessageDeleted",
		"after 30 days",
	)
	assert(!heldTestKept(world, late), "expected the startup scan to delete the file")
	heldTestIs(heldTestPass(world), "31", "the pass after 30 days")
	// Its answer may have been lost: a day long the pass lists it again, then the hold is
	// forgotten. The limit is for the newest tombstones and never leaves a hold out.
	heldTestMove(world, late, "-2 hours")
	heldTestIs(heldTestPass(world), "31", "the next pass")
	heldTestIs(
		databaseAdminTestValue(
			world.conn,
			"SELECT (now() - max(held_until))::text FROM attachments",
		),
		"02:00:00",
		"since when the hold is over, after the next pass",
	)
	heldTestMove(world, late, "-2 days")
	none := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .TombstoneFiles, limit = 1},
	)
	assert(
		len(none.blobs) == 1 && none.blobs[0].blobId == late,
		fmt.tprintf("expected the ended hold in every pass, got %v", none.blobs),
	)
	heldTestIs(
		databaseAdminTestValue(
			world.conn,
			"SELECT count(*)::text FROM attachments WHERE held_until IS NOT NULL",
		),
		"0",
		"holds left after two days",
	)
	heldTestIs(heldTestPass(world), "31", "an ordinary tombstone from then on")

	// Closed in SQL, which tells the server nothing. The report of its edit, which stays open, is
	// no reason to keep the file.
	sql, sqlReport := held(world, room, alice, bob, 0x32, editToo = true)
	reportTestExec(
		world,
		"UPDATE message_reports SET closed_at = now() WHERE id = %d",
		sqlReport,
	)
	heldTestIs(
		heldTestClose(world, admin.id, sqlReport),
		"AlreadyClosed released=",
		"a close that changes nothing",
	)
	// The router would not know that it has a file to delete, so that is left to the pass.
	heldTestIs(heldTestDownload(world, admin.id, sql), "Applied", "before the pass")
	heldTestIs(heldTestPass(world), "32,31", "a report closed in SQL")
	heldTestIs(heldTestDownload(world, admin.id, sql), GONE, "a report closed in SQL")

	// An admin removes the file: at once, with nobody to tell.
	removed, removedReport := held(world, room, alice, bob, 0x33)
	refused := attachmentSQLTestRemove(world.conn, bob.id, removed)
	assert(refused.outcome == .NotAdmin, "expected no one but an admin to remove it")
	reportTestExec(
		world,
		"UPDATE attachments SET removed_at = removed_at - interval '3 hours' " +
		"WHERE blob_id = decode('%s', 'hex')",
		reportTestHex(removed[:]),
	)
	// Looked up after a lost answer (#329), also by an admin who removed nothing.
	NOT_REMOVED :: "NotFound owner=0 readers=[] Unknown kept=false"
	other := reportTestAccount(world, "he-other", admin = true)
	heldTestIs(heldTestRemoval(world, admin.id, removed), NOT_REMOVED, "before the removal")
	result := attachmentSQLTestRemove(world.conn, admin.id, removed, "seen enough")
	heldTestIs(
		heldTestRemoval(world, admin.id, removed),
		fmt.tprintf("Applied owner=%d readers=[] MessageDeleted kept=false", alice.id),
		"the removal of a held file, looked up",
	)
	heldTestIs(heldTestRemoval(world, other.id, removed), NOT_REMOVED, "another admin's")
	assert(
		result.outcome == .Applied &&
		result.removal.ownerUserId == alice.id &&
		result.removal.kind == .MessageDeleted &&
		!result.removal.kept &&
		len(result.removal.readerUserIds) == 0,
		fmt.tprintf("expected the held file removed without a word, got %v", result),
	)
	// Its row goes on saying that its sender deleted it, and when.
	heldTestIs(
		databaseAdminTestValue(
			world.conn,
			fmt.tprintf(
				"SELECT (removed_by_user_id = owner_user_id) || ' ' || (now() - removed_at) " +
				"FROM attachments WHERE blob_id = decode('%s', 'hex')",
				reportTestHex(removed[:]),
			),
		),
		"true 03:00:00",
		"who deleted the removed file, and when",
	)
	heldTestIs(heldTestDownload(world, admin.id, removed), GONE, "a removed file")
	heldTestIs(
		heldTestListed(world, admin.id, removedReport),
		"gone MessageDeleted",
		"a removed file",
	)
	heldTestIs(heldTestPass(world), "32,33,31", "a removed file in the next pass")
	assert(
		attachmentSQLTestRemove(world.conn, admin.id, removed).outcome == .NotFound,
		"expected it removed once",
	)
	heldTestIs(
		attachmentSQLTestLogRow(world.conn, removed),
		fmt.tprintf("%d/%d/seen enough/%d/false/false/%d/-/proof.txt", alice.id, admin.id, room, 3),
		"the removal log",
	)

	// The operator's helper.
	helped, _ := held(world, room, alice, bob, 0x34)
	heldTestIs(attachmentSQLTestRunHelper(world.conn, helped, "Court order"), "", "the helper")
	heldTestIs(heldTestDownload(world, admin.id, helped), GONE, "after the helper")
	heldTestIs(heldTestDownload(world, bob.id, helped), GONE, "a reader after the helper")
	assert(!heldTestKept(world, helped), "expected the file to go")
	heldTestIs(
		attachmentSQLTestLogRow(world.conn, helped),
		fmt.tprintf("%d/-/Court order/%d/false/false/%d/-/proof.txt", alice.id, room, 4),
		"the helper's row",
	)
	assert(
		strings.contains(
			attachmentSQLTestRunHelper(world.conn, helped, ""),
			"already removed",
		),
		"expected the helper to remove it once",
	)

	// A file somebody deleted from the disk.
	missing, missingReport := held(world, room, alice, bob, 0x35)
	marked := attachmentSQLTestAction(world.conn, .MarkMissing, 0, missing)
	assert(
		marked.outcome == .Applied && len(marked.removal.readerUserIds) == 0,
		fmt.tprintf("expected the missing file marked without a word, got %v", marked),
	)
	heldTestIs(
		heldTestListed(world, admin.id, missingReport),
		"gone MessageDeleted",
		"a missing file",
	)

	// The room takes its messages, and with them its files.
	last, lastReport := held(world, room, alice, bob, 0x36)
	reportTestExec(world, "DELETE FROM rooms WHERE id = %d", room)
	assert(
		strings.contains(heldTestPass(world), "36"),
		"expected the next pass to list a file whose room is gone",
	)
	reportTestExec(world, "UPDATE attachments SET created_at = now() - interval '2 hours'")
	swept := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .Sweep, pendingHours = 24, limit = 100},
	)
	assert(len(swept.blobs) == 6, fmt.tprintf("expected every row swept, got %v", swept.blobs))
	heldTestIs(heldTestDownload(world, admin.id, last), "NotFound", "a deleted room")
	heldTestIs(heldTestListed(world, admin.id, lastReport), "gone Missing", "a deleted room")
}

// An admin who is reported removes a file of their own message with Remove attachment: it is held
// as by a delete of the message, by the same rule and until the same ends.
@(test)
testHeldFilesOfOnesOwnRemovalAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "held_own")
	room := reportTestRoom(world, "held")
	loud := reportTestAccount(world, "ho-loud", []int{room}, admin = true)
	// Two who report, since one may only so often in an hour.
	bob := reportTestAccount(world, "ho-bob", []int{room})
	carol := reportTestAccount(world, "ho-carol", []int{room})
	boss := reportTestAccount(world, "ho-boss", admin = true)
	moderator := reportTestAccount(world, "ho-moderator", []int{room})
	reportTestModerates(world, room, moderator.id)
	GONE :: "Removed Admin"
	KEPT :: "kept Admin"

	// A message of loud's with a file, the report of it and, when asked for, one of its edit.
	post :: proc(
		world: ReportTestWorld,
		room: int,
		loud: ReportTestAccount,
		reporters: [2]ReportTestAccount,
		fill: u8,
		original := true,
		edit := false,
	) -> (
		message: ReportTestMessage,
		blob: common.AttachmentBlobID,
		report, editReport: int,
	) {
		by := reporters[fill % 2]
		message = reportTestPostRoom(world, room, loud, "with a file")
		blob = heldTestAttach(world, &message, loud, fill)
		if original {
			report = reportTestExpect(world, message, by.id, .Filed, "the original").id
		}
		if edit {
			edited := reportTestEdit(world, message, loud, by, "edited")
			editReport = reportTestExpect(world, edited, by.id, .Filed, "the edit").id
		}
		return
	}
	reporters := [2]ReportTestAccount{bob, carol}
	// The answers to a removal of a room message's file by its owner.
	readers := []int{loud.id, bob.id, carol.id, moderator.id}
	removal := fmt.tprintf("Applied owner=%d readers=%v Admin", loud.id, readers)
	kept := fmt.tprintf("%s kept=true", removal)
	unkept := fmt.tprintf("%s kept=false", removal)

	// Who gets the file: the other admin, outside the room too, and nobody else. A moderator
	// handles no report about an admin.
	message, blob, report, _ := post(world, room, loud, reporters, 0x61)
	heldTestIs(heldTestRemove(world, loud.id, blob, "a mistake"), kept, "a reported file")
	heldTestIs(reportTestHeldDays(world, blob), "30", "the days until it goes at the latest")
	for account, index in ([]ReportTestAccount{boss, loud, bob, moderator}) {
		heldTestIs(
			heldTestDownload(world, account.id, blob),
			index == 0 ? "Applied" : GONE,
			"a download",
		)
	}
	heldTestIs(heldTestListed(world, boss.id, report), KEPT, "the report")
	assert(heldTestKept(world, blob), "expected the startup scan to keep the file")
	heldTestIs(heldTestPass(world), "", "the hourly pass")
	// The log has it as any removal, which its owner reads.
	logged := databaseAdminTestValue(
		world.conn,
		"SELECT count(*) || ' ' || bool_or(held)::text FROM attachment_removals",
	)
	heldTestIs(logged, "1 false", "the removal log")
	// Removed again by its owner it is not there, and deleted with its message the first counts.
	NOT_THERE :: "NotFound owner=0 readers=[] Unknown kept=false"
	heldTestIs(heldTestRemove(world, loud.id, blob), NOT_THERE, "a second removal")
	heldTestMove(world, blob, "-1 day")
	heldTestIs(
		heldTestDelete(world, message, loud.id),
		"Applied removed= held=",
		"a delete after the removal",
	)
	heldTestIs(reportTestHeldDays(world, blob), "29", "the days after the delete")
	heldTestIs(heldTestListed(world, boss.id, report), KEPT, "the report after the delete")
	heldTestIs(heldTestClose(world, boss.id, report), "Applied released=61 Admin", "the last close")
	heldTestIs(heldTestDownload(world, boss.id, blob), GONE, "after the last close")
	heldTestIs(
		heldTestListed(world, boss.id, report, closed = true),
		"gone Admin",
		"after the last close",
	)
	assert(!heldTestKept(world, blob), "expected the startup scan to delete the file")
	heldTestIs(heldTestPass(world), "61", "the pass after the last close")

	// The other way round: the delete holds it, and the removal finds nothing.
	message, blob, report, _ = post(world, room, loud, reporters, 0x62)
	heldTestIs(heldTestDelete(world, message, loud.id), "Applied removed=62 held=62", "a delete")
	heldTestMove(world, blob, "-1 day")
	heldTestIs(heldTestRemove(world, loud.id, blob), NOT_THERE, "a removal after the delete")
	heldTestIs(heldTestRemoval(world, loud.id, blob), NOT_THERE, "the same looked up")
	heldTestIs(reportTestHeldDays(world, blob), "29", "the days after the removal")
	heldTestIs(heldTestClose(world, boss.id, report), "Applied released=62", "its close")

	// Two versions are reported, and only the original's report lists the file. It stays as long
	// as that one is open, whatever becomes of the other.
	for editFirst, index in ([]bool{true, false}) {
		editReport: int
		fill := u8(0x63 + index)
		_, blob, report, editReport = post(world, room, loud, reporters, fill, edit = true)
		released := fmt.tprintf("Applied released=%02x Admin", fill)
		heldTestIs(heldTestRemove(world, loud.id, blob), kept, "two versions reported")
		heldTestIs(heldTestListed(world, boss.id, editReport), "none", "the edit's report")
		if editFirst {
			heldTestIs(
				heldTestClose(world, boss.id, editReport),
				"Applied released=",
				"the edit's report, with the original's open",
			)
			heldTestIs(heldTestDownload(world, boss.id, blob), "Applied", "one left")
		}
		heldTestIs(
			heldTestClose(world, boss.id, report),
			released,
			"the original's report, with the edit's open or closed",
		)
		heldTestIs(heldTestDownload(world, boss.id, blob), GONE, "the original's report closed")
	}
	_, blob, _, _ = post(world, room, loud, reporters, 0x65, original = false, edit = true)
	heldTestIs(heldTestRemove(world, loud.id, blob), unkept, "only an edit reported")
	assert(!heldTestKept(world, blob), "expected no hold for the report of an edit")

	// Nothing is held without an open report, nor by another hand than the owner's.
	_, blob, _, _ = post(world, room, loud, reporters, 0x66, original = false)
	heldTestIs(heldTestRemove(world, loud.id, blob), unkept, "a file nobody reported")
	_, blob, report, _ = post(world, room, loud, reporters, 0x67)
	heldTestIs(heldTestClose(world, boss.id, report), "Applied released=", "a close before")
	heldTestIs(heldTestRemove(world, loud.id, blob), unkept, "a file whose report is closed")
	_, blob, report, _ = post(world, room, loud, reporters, 0x68)
	heldTestIs(heldTestRemove(world, boss.id, blob), unkept, "another admin's removal")
	heldTestIs(heldTestListed(world, boss.id, report), "gone Admin", "another admin's removal")
	_, blob, report, _ = post(world, room, loud, reporters, 0x69)
	heldTestIs(attachmentSQLTestRunHelper(world.conn, blob, "Court order"), "", "the helper")
	heldTestIs(heldTestListed(world, boss.id, report), "gone Operator", "the helper's removal")
	_, blob, report, _ = post(world, room, loud, reporters, 0x6a)
	missing := attachmentSQLTestAction(world.conn, .MarkMissing, 0, blob)
	assert(
		missing.outcome == .Applied && !missing.removal.kept,
		fmt.tprintf("expected a missing file not kept, got %v", missing),
	)
	heldTestIs(heldTestListed(world, boss.id, report), "gone Missing", "a missing file")

	// The other ends: 30 days, another admin, the helper, and a file that is missing.
	_, blob, report, _ = post(world, room, loud, reporters, 0x6b)
	heldTestIs(heldTestRemove(world, loud.id, blob), kept, "to be kept for 30 days")
	heldTestMove(world, blob, "-30 days")
	heldTestIs(heldTestDownload(world, boss.id, blob), GONE, "after 30 days")
	heldTestIs(heldTestListed(world, boss.id, report), "gone Admin", "after 30 days")
	assert(!heldTestKept(world, blob), "expected the startup scan to delete the file")
	assert(
		strings.contains(heldTestPass(world), "6b"),
		"expected the pass to delete the file after 30 days",
	)
	for end, index in ([]string{"another admin", "the helper", "a missing file"}) {
		_, blob, report, _ = post(world, room, loud, reporters, u8(0x6c + index))
		heldTestIs(heldTestRemove(world, loud.id, blob), kept, end)
		switch index {
		case 0:
			heldTestIs(
				heldTestRemove(world, boss.id, blob, "seen enough"),
				fmt.tprintf("Applied owner=%d readers=[] Admin kept=false", loud.id),
				end,
			)
		case 1:
			heldTestIs(attachmentSQLTestRunHelper(world.conn, blob, "Court order"), "", end)
		case 2:
			missing = attachmentSQLTestAction(world.conn, .MarkMissing, 0, blob)
			heldTestIs(
				heldTestRemovalText(missing),
				fmt.tprintf("Applied owner=%d readers=[] Admin kept=false", loud.id),
				end,
			)
		}
		heldTestIs(heldTestDownload(world, boss.id, blob), GONE, end)
		heldTestIs(heldTestListed(world, boss.id, report), "gone Admin", end)
		assert(!heldTestKept(world, blob), end)
		// Its owner's removal is still found when its answer was lost, now with nothing kept.
		heldTestIs(heldTestRemoval(world, loud.id, blob), unkept, end)
	}

	// Another admin deletes the message: what its sender removed before stays for the report.
	message, blob, report, _ = post(world, room, loud, reporters, 0x6f)
	heldTestIs(heldTestRemove(world, loud.id, blob), kept, "before another admin's delete")
	heldTestIs(
		heldTestDelete(world, message, boss.id, moderation = true),
		"Applied removed= held=",
		"another admin's delete",
	)
	heldTestIs(heldTestListed(world, boss.id, report), KEPT, "after another admin's delete")
	heldTestIs(heldTestClose(world, boss.id, report), "Applied released=6f Admin", "its close")
}

// An answer to a delete or a removal without what only the router hears: whether files stay.
@(private = "file")
heldTestHeard :: proc(said: string) -> string {
	for mark in ([]string{" held=", " kept="}) {
		if at := strings.index(said, mark); at >= 0 {
			return said[:at]
		}
	}
	return said
}

// Everything the sender can ask after deleting their messages or removing files of them, as text
// without IDs that differ from run to run. loud is an admin, who sees the most.
@(private = "file")
heldTestSendersView :: proc(
	builder: ^strings.Builder,
	world: ReportTestWorld,
	room: int,
	loud, friend: ReportTestAccount,
	blobs: []common.AttachmentBlobID,
) {
	for blob in blobs {
		fmt.sbprintln(builder, "download", heldTestDownload(world, loud.id, blob))
		fmt.sbprintln(builder, "a reader", heldTestDownload(world, friend.id, blob))
		for action in ([]common.DatabaseAttachmentAction{.Resume, .Finish, .Abandon, .DeleteNew}) {
			result := attachmentSQLTestAction(world.conn, action, loud.id, blob, HELD_TEST_SIZE)
			fmt.sbprintln(builder, action, result.outcome)
		}
		fmt.sbprintln(
			builder,
			"remove",
			heldTestHeard(heldTestRemove(world, loud.id, blob, "mine")),
			heldTestHeard(heldTestRemoval(world, loud.id, blob)),
		)
	}
	signedIn := databaseIdentityTestResolve(world.conn, "ht-loud", loud.publicKey)
	assert(signedIn.userId == loud.id, "expected the sender signed in")
	fmt.sbprintln(builder, "used at sign-in", signedIn.attachmentUsedBytes)

	usage := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .Usage, userId = loud.id, limit = 100},
	)
	fmt.sbprintln(builder, "storage", usage.usedBytes, usage.accounts[:])
	removals := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .Removals, userId = loud.id, limit = 50},
	)
	fmt.sbprintln(builder, "removed files", len(removals.removals), removals.hasMore)
	for entry in removals.removals {
		// With its ID, but without its time. Only another admin's removal of a kept file takes an
		// ID that the sender can miss (DATABASE_ATTACHMENT_REMOVALS_SQL), and nothing is removed
		// after that one here.
		shown := entry
		shown.removedAt = ""
		fmt.sbprintln(builder, "removed file", shown)
	}

	history := databaseExecuteRequest(
		world.conn,
		common.DatabaseRoomHistoryRequest{roomId = room, userId = loud.id, limit = 50},
	)
	messages, historyOK := history.result.(common.DatabaseRoomHistoryResult)
	assert(history.success && historyOK, history.message)
	for message in messages.messages {
		fmt.sbprintln(
			builder,
			"history",
			message.id,
			message.deleted,
			len(message.content),
			message.attachments[:],
		)
	}
	IPC__database_query_response_deinit(history)
	reports := databaseExecuteRequest(
		world.conn,
		common.DatabaseListMessageReportsRequest{actorUserId = loud.id},
	)
	listed, listedOK := reports.result.(common.DatabaseListMessageReportsResult)
	assert(reports.success && listedOK, reports.message)
	fmt.sbprintln(builder, "reports", listed.openCount, len(listed.entries))
	IPC__database_query_response_deinit(reports)

	// Uploads up to the last byte of a quota and of the hourly limit, and one byte more.
	Limit :: struct {
		size:           u64,
		quota, perHour: i64,
	}
	for limit in ([]Limit {
			{HELD_TEST_SIZE, HELD_TEST_SIZE, 0},
			{HELD_TEST_SIZE + 1, HELD_TEST_SIZE, 0},
			{HELD_TEST_SIZE, 0, i64(len(blobs) + 1) * HELD_TEST_SIZE},
			{HELD_TEST_SIZE + 1, 0, i64(len(blobs) + 1) * HELD_TEST_SIZE},
		}) {
		databaseDefaultRoomTestExec(world.conn, "savepoint", "SAVEPOINT upload")
		upload := attachmentSQLTestRun(
			world.conn,
			common.DatabaseAttachmentRequest {
				action = .Begin,
				userId = loud.id,
				blobId = {0 = 0x7f},
				roomId = room,
				size = limit.size,
				maxBytes = 1_000_000,
				quotaBytes = limit.quota,
				bytesPerHour = limit.perHour,
			},
		)
		fmt.sbprintln(builder, "upload", limit, upload.outcome)
		databaseDefaultRoomTestExec(world.conn, "undo", "ROLLBACK TO SAVEPOINT upload")
	}
}

// One sender's life with or without reports about them, as they see it at every step.
@(private = "file")
heldTestStory :: proc(t: ^testing.T, reported: bool) -> string {
	world := reportTestWorld(t, reported ? "held_told" : "held_untold")
	room := reportTestRoom(world, "held")
	loud := reportTestAccount(world, "ht-loud", []int{room}, admin = true)
	friend := reportTestAccount(world, "ht-friend", []int{room})
	boss := reportTestAccount(world, "ht-boss", admin = true)
	// Two messages are deleted, two lose their file by hand, and one first the one, then the other.
	STORIES :: 5
	messages: [STORIES]ReportTestMessage
	blobs: [STORIES]common.AttachmentBlobID
	reports: [STORIES]ReportTestFiled
	for index in 0 ..< STORIES {
		fill := u8(0x41 + index)
		if index % 2 == 0 {
			messages[index] = reportTestPostRoom(world, room, loud, "in the room")
			blobs[index] = heldTestAttach(world, &messages[index], loud, fill)
		} else {
			messages[index] = reportTestPostDirect(world, loud, friend, "directly")
			blobs[index] = heldTestAttach(world, &messages[index], loud, fill, friend.id)
		}
		if reported {
			reports[index] = reportTestExpect(
				world,
				messages[index],
				friend.id,
				.Filed,
				"a message with a file",
			)
		}
	}
	builder := strings.builder_make(context.temp_allocator)
	for index in 0 ..< 2 {
		said := heldTestDelete(world, messages[index], loud.id, index == 1 ? friend.id : 0)
		expected := fmt.tprintf("Applied removed=4%d held=", index + 1)
		if reported {
			expected = fmt.tprintf("%s4%d", expected, index + 1)
		}
		heldTestIs(said, expected, "a delete")
		fmt.sbprintln(&builder, "deleted", heldTestHeard(said))
	}
	for index in 2 ..< STORIES {
		said := heldTestRemove(world, loud.id, blobs[index], "a mistake")
		heldTestIs(
			said,
			fmt.tprintf(
				"Applied owner=%d readers=%v Admin kept=%v",
				loud.id,
				[]int{loud.id, friend.id},
				reported,
			),
			"a removal of one's own file",
		)
		fmt.sbprintln(&builder, "removed", heldTestHeard(said))
	}
	heldTestSendersView(&builder, world, room, loud, friend, blobs[:])
	said := heldTestDelete(world, messages[4], loud.id)
	heldTestIs(said, "Applied removed= held=", "a delete after the removal")
	fmt.sbprintln(&builder, "after the delete", heldTestHeard(said))
	heldTestSendersView(&builder, world, room, loud, friend, blobs[:])

	// The one who handles the reports looks at the storage: held files count, for the capacity.
	usage := attachmentSQLTestRun(
		world.conn,
		common.DatabaseAttachmentRequest{action = .Usage, userId = boss.id, limit = 100},
	)
	kept := reported ? STORIES * HELD_TEST_SIZE : 0
	assert(
		int(usage.usedBytes) == kept && len(usage.accounts) == 0,
		fmt.tprintf("expected held files in the total and with no account, got %v", usage),
	)
	for full in ([]bool{false, true}) {
		upload := attachmentSQLTestRun(
			world.conn,
			common.DatabaseAttachmentRequest {
				action = .Begin,
				userId = friend.id,
				blobId = {0 = full ? 0x7e : 0x7d},
				roomId = room,
				size = HELD_TEST_SIZE,
				maxBytes = 1_000_000,
				capacityBytes = i64(HELD_TEST_SIZE + kept),
			},
		)
		assert(
			upload.outcome == (full ? .CapacityExceeded : .Applied),
			fmt.tprintf("expected the capacity to count held files, got %v", upload.outcome),
		)
	}
	reportTestExec(world, "DELETE FROM attachments WHERE owner_user_id = %d", friend.id)

	// Two of them go by another admin's hand, the others with their reports.
	for index in ([]int{0, 2}) {
		said = heldTestRemove(world, boss.id, blobs[index], "seen enough")
		expected := "NotFound owner=0 readers=[] Unknown kept=false"
		if reported {
			expected = fmt.tprintf(
				"Applied owner=%d readers=[] %s kept=false",
				loud.id,
				index == 0 ? "MessageDeleted" : "Admin",
			)
		}
		heldTestIs(said, expected, "another admin's removal of a file that is gone")
	}
	fmt.sbprintln(&builder, "after an admin removed two")
	heldTestSendersView(&builder, world, room, loud, friend, blobs[:])
	if reported {
		log := attachmentSQLTestRun(
			world.conn,
			common.DatabaseAttachmentRequest{action = .Removals, userId = boss.id, limit = 50},
		)
		assert(len(log.removals) == 5, "expected every removal in the other admins' log")
		for released, index in ([]string{"", "42", "", "44 Admin", "45 Admin"}) {
			heldTestIs(
				heldTestClose(world, boss.id, reports[index].id),
				fmt.tprintf("Applied released=%s", released),
				"a close",
			)
		}
	}
	fmt.sbprintln(&builder, "after the close")
	heldTestSendersView(&builder, world, room, loud, friend, blobs[:])
	heldTestPass(world)
	fmt.sbprintln(&builder, "after the hourly pass")
	heldTestSendersView(&builder, world, room, loud, friend, blobs[:])
	// The next story's migrations wait for the lock this transaction holds.
	reportTestExec(world, "ROLLBACK")
	return strings.to_string(builder)
}

// Nothing tells a reported sender: whatever they ask, at any time, they get the very answers of
// somebody nobody reported, also with a quota that is full to the last byte and as an admin.
@(test)
testHeldFilesTellTheSenderNothingAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	untold := heldTestStory(t, false)
	told := heldTestStory(t, true)
	assert(
		strings.contains(untold, "Applied") && strings.contains(untold, "QuotaExceeded"),
		"expected uploads that pass and that do not",
	)
	if told == untold {
		return
	}
	left, right := untold, told
	for line in strings.split_lines_iterator(&left) {
		other, _ := strings.split_lines_iterator(&right)
		assert(
			line == other,
			fmt.tprintf("a reported sender can tell: %q instead of %q", other, line),
		)
	}
	assert(false, "a reported sender gets more answers")
}
