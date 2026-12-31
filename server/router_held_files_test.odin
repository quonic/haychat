package server

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// What the router does with files that stay for a message report (#316, database_held_files.odin):
// they are spared by the storage worker, and nothing of it reaches a client. Which files stay is
// the statements' (database_held_files_test.odin); here it comes from their results. The startup
// scan's part is in router_attachment_orphan_scan_test.odin.

// The sender (42) on peer 1, a reader (43) on peer 2 and a handler of the report (44) on peer 3.
@(private = "file")
HeldRouterTest :: struct {
	h:          RouterTestHarness,
	transports: [3]common.TransportState,
	peers:      [3]RouterTestPeer,
	senderKey:  common.IdentityPrivateKeyBytes,
}

@(private = "file")
heldRouterBegin :: proc() -> ^HeldRouterTest {
	test := new(HeldRouterTest)
	test.h = modTestHarness()
	for index in 0 ..< len(test.peers) {
		peerID := u32(index + 1)
		test.peers[index] = {peerID, &test.transports[index]}
		test.h.state.connectedPeers[peerID] = true
		test.transports[index] = routerCompleteHandshake(
			&test.h,
			peerID,
			42 + index,
			isAdmin = index == 2,
			identityPrivateKeyOut = index == 0 ? &test.senderKey : nil,
		)
		presence := routerChangeTestCollect(&test.h, test.peers[:index + 1])
		RouterChangeTestMessages_deinit(&presence)
	}
	routerChangeTestDropQueries(&test.h)
	return test
}

@(private = "file")
heldRouterEnd :: proc(test: ^HeldRouterTest) {
	for &transport in test.transports {
		common.TransportState_deinit(&transport)
	}
	routerTestHarness_deinit(&test.h)
	free(test)
}

// Everything the clients were sent since, byte for byte. Temp.
@(private = "file")
heldRouterSent :: proc(test: ^HeldRouterTest) -> string {
	messages := routerChangeTestCollect(&test.h, test.peers[:])
	defer RouterChangeTestMessages_deinit(&messages)
	builder := strings.builder_make(context.temp_allocator)
	for message in messages {
		fmt.sbprintfln(&builder, "%d %v %x", message.peerID, message.messageType, message.payload)
	}
	return strings.to_string(builder)
}

// The files the storage worker was told to delete, in one command or none.
@(private = "file")
heldRouterDeleted :: proc(test: ^HeldRouterTest) -> string {
	msg, err := IPC_Client_poll(test.h.pm.config.storageEndpoint)
	if err != nil {
		return "nothing"
	}
	command := msg.(StorageCommand)
	request, isDelete := command.request.(StorageDeleteBlobs)
	assert(isDelete, fmt.tprintf("expected files deleted, got %v", command.request))
	defer StorageRequest_deinit(command.request)
	modTestExpectNoStorage(&test.h, "expected one storage command")
	builder := strings.builder_make(context.temp_allocator)
	for blob in request.blobs {
		assert(blob.state == .Removed, "expected Removed blobs")
		fmt.sbprintf(&builder, "%02x", blob.blobId[0])
	}
	return strings.to_string(builder)
}

// A delete by the sender of a message with the files 10 and 40, one of which the handler is
// downloading: what the clients get, and which files go.
@(private = "file")
heldRouterDelete :: proc(
	direct: bool,
	held: []common.AttachmentBlobID,
) -> (
	sent, deleted: string,
) {
	test := heldRouterBegin()
	defer heldRouterEnd(test)
	h := &test.h
	first, second := modTestBlob(0x10), modTestBlob(0x40)
	modTestStartDownload(h, test.peers[:], &test.transports[2], 3, first)

	original := common.ClientMessageID{0 = 0x11}
	fields := common.MessageChangeFields {
		serverIdentityPublicKey = h.state.serverIdentityPublicKey,
		conversationID          = direct ? 43 : 1,
		senderUserID            = 42,
		original                = original,
	}
	signingKey := serverTestSigningKey(test.senderKey)
	signed: bool
	if direct {
		payload := common.ClientDeleteDirectMessagePayload {
			peerUserId              = 43,
			messageId               = 700,
			originalClientMessageId = original,
			signer                  = serverTestSigner(test.senderKey),
		}
		payload.signature, signed = common.signDirectMessageDelete(fields, signingKey)
		routerTestSendSealed(h, &test.transports[0], 1, .ClientDeleteDirectMessage, payload)
	} else {
		payload := common.ClientDeleteRoomMessagePayload {
			roomId                  = 1,
			messageId               = 700,
			originalClientMessageId = original,
			signer                  = serverTestSigner(test.senderKey),
		}
		payload.signature, signed = common.signRoomMessageDelete(fields, signingKey)
		routerTestSendSealed(h, &test.transports[0], 1, .ClientDeleteRoomMessage, payload)
	}
	assert(signed, "expected the delete signed")
	query := routerPollDatabaseQuery(h)
	_, isChange := query.request.(common.DatabaseMessageChangeRequest)
	assert(isChange, fmt.tprintf("expected the delete, got %v", query.request))
	IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		databaseSuccess(
			common.DatabaseMessageChangeResult {
				outcome = .Applied,
				senderId = 42,
				recipientId = direct ? 43 : 0,
				deletion = {deletedAt = strings.clone("then")},
				readerUserIds = slice.clone_to_dynamic([]int{42, 43}),
				removedBlobs = slice.clone_to_dynamic([]common.AttachmentBlobID{first, second}),
				heldBlobs = slice.clone_to_dynamic(held),
			},
		),
	)
	assert(len(h.state.attachments.downloads) == 0, "expected every download ended")
	return heldRouterSent(test), heldRouterDeleted(test)
}

// The sender deletes a reported message: its files stay on the disk, and that is all. Everybody,
// the handler with a download under way too, gets the bytes they get for any deleted message.
@(test)
testRouterHeldFilesStayAndNobodyIsTold :: proc(t: ^testing.T) {
	routerTestLock(t)
	first, second := modTestBlob(0x10), modTestBlob(0x40)
	for direct in ([]bool{false, true}) {
		plain, deleted := heldRouterDelete(direct, nil)
		assert(
			deleted == "1040" &&
			strings.count(plain, "ServerAttachmentRemoved") == 4 &&
			strings.count(plain, "3 ServerAttachmentRefused") == 1,
			fmt.tprintf("expected both files gone and all told, got %s and %s", deleted, plain),
		)
		for held in ([][]common.AttachmentBlobID{{first}, {second}, {first, second}}) {
			sent, left := heldRouterDelete(direct, held)
			expected := len(held) == 2 ? "nothing" : held[0] == first ? "40" : "10"
			assert(
				left == expected,
				fmt.tprintf("expected %s deleted beside %v, got %s", expected, held, left),
			)
			assert(sent == plain, fmt.tprintf("expected\n%s, got\n%s", plain, sent))
		}
	}
}

// The last open report about a deleted message is closed: what stayed for it goes, and a download
// through it ends. Handlers hear of the close alone, as ever, and nobody else hears anything.
@(test)
testRouterClosedReportReleasesItsFiles :: proc(t: ^testing.T) {
	routerTestLock(t)
	close :: proc(
		outcome: common.MessageReportCloseOutcome,
		released: []common.AttachmentBlobID,
		kind := common.AttachmentRemovalKind.MessageDeleted,
	) -> (
		sent, deleted: string,
		downloads: int,
	) {
		test := heldRouterBegin()
		defer heldRouterEnd(test)
		h := &test.h
		modTestStartDownload(h, test.peers[:], &test.transports[2], 3, modTestBlob(0x10))
		routerTestSendSealed(
			h,
			&test.transports[2],
			3,
			.ClientCloseMessageReport,
			common.ClientCloseMessageReportPayload{reportId = 9},
		)
		blobs := make([dynamic]common.DatabaseAttachmentBlob)
		for blob in released {
			append(&blobs, common.DatabaseAttachmentBlob{blob, .Removed, kind, false})
		}
		query := routerPollDatabaseQuery(h)
		_, isClose := query.request.(common.DatabaseCloseMessageReportRequest)
		assert(isClose, fmt.tprintf("expected the close, got %v", query.request))
		IPC__database_query_request_deinit(query.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			databaseSuccess(
				common.DatabaseCloseMessageReportResult {
					outcome = outcome,
					closedAt = strings.clone(outcome == .Applied ? "then" : ""),
					handlerUserIds = slice.clone_to_dynamic([]int{44}),
					releasedBlobs = blobs,
				},
			),
		)
		downloads = len(h.state.attachments.downloads)
		return heldRouterSent(test), heldRouterDeleted(test), downloads
	}
	kept, nothing, running := close(.Applied, nil)
	assert(
		nothing == "nothing" && running == 1 && strings.count(kept, "\n") == 1,
		fmt.tprintf("expected only the handler told of the close, got %s and %s", nothing, kept),
	)
	sent, deleted, left := close(.Applied, {modTestBlob(0x10), modTestBlob(0x40)})
	refused, _ := strings.replace(sent, kept, "", 1, context.temp_allocator)
	assert(
		deleted == "1040" &&
		left == 0 &&
		len(refused) < len(sent) &&
		strings.count(refused, "\n") == 1 &&
		strings.has_prefix(refused, "3 ServerAttachmentRefused"),
		fmt.tprintf("expected both files gone and the download ended, got %s: %s", deleted, sent),
	)
	// A file that its sender removed by hand is refused with that reason, not with the message's.
	byHand, _, _ := close(.Applied, {modTestBlob(0x10)}, .Admin)
	admin := fmt.tprintf("%x", transmute([]u8)string(common.ATTACHMENT_REMOVED_MESSAGE))
	admin = strings.trim(admin, "[]")
	assert(
		strings.contains(byHand, admin) && !strings.contains(sent, admin),
		fmt.tprintf("expected the reason of the removal, got %s", byHand),
	)
}

// Remove attachment on a file that stays for a report: the file goes and its download ends, but
// nobody is told, since everybody else has seen it go with the message.
@(test)
testRouterRemovalOfAHeldFileIsQuiet :: proc(t: ^testing.T) {
	routerTestLock(t)
	test := heldRouterBegin()
	defer heldRouterEnd(test)
	h := &test.h
	blob := modTestBlob(0x10)
	modTestStartDownload(h, test.peers[:], &test.transports[2], 3, blob)
	routerTestSendSealed(
		h,
		&test.transports[2],
		3,
		.ClientAdminRemoveAttachment,
		common.ClientAdminRemoveAttachmentPayload{blobId = blob, reason = "seen enough"},
	)
	query := routerPollDatabaseQuery(h)
	IPC__database_query_request_deinit(query.request)
	modTestAnswerRemove(
		h,
		query.request_id,
		.Applied,
		common.DatabaseAttachmentRemoval {
			ownerUserId = 42,
			roomId = 1,
			senderId = 42,
			chatMessageId = 700,
			kind = .MessageDeleted,
		},
		{},
	)
	sent := heldRouterSent(test)
	assert(
		heldRouterDeleted(test) == "10" &&
		strings.count(sent, "\n") == 2 &&
		strings.contains(sent, "3 ServerAttachmentRefused") &&
		strings.contains(sent, "3 ServerAdminActionResult"),
		fmt.tprintf("expected the file gone and only the admin told, got %s", sent),
	)
}

// An admin (44) removes a file of their own message, which a handler of a report about it is
// downloading: what the clients get, and which file goes. lost: the statement's answer was lost
// with the database connection, and the router looks it up afterwards (#329).
@(private = "file")
heldRouterRemove :: proc(kept, lost: bool) -> (sent, deleted: string) {
	test := heldRouterBegin()
	defer heldRouterEnd(test)
	h := &test.h
	blob := modTestBlob(0x10)
	modTestStartDownload(h, test.peers[:], &test.transports[1], 2, blob)
	routerTestSendSealed(
		h,
		&test.transports[2],
		3,
		.ClientAdminRemoveAttachment,
		common.ClientAdminRemoveAttachmentPayload{blobId = blob, reason = "a mistake"},
	)
	query := routerPollDatabaseQuery(h)
	IPC__database_query_request_deinit(query.request)
	if lost {
		mainLoopHandleMessage(&h.pm, &h.state, DatabaseConnectionChanged{connected = false})
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			databaseErrorResponse(strings.clone(DATABASE_ANSWER_LOST_MESSAGE)),
		)
		mainLoopHandleMessage(&h.pm, &h.state, DatabaseConnectionChanged{connected = true})
		query = routerPollDatabaseQuery(h)
		lookup, isLookup := query.request.(common.DatabaseUnknownOutcomeRequest)
		assert(
			isLookup && lookup == {kind = .RemoveFile, actorUserId = 44, blobId = blob},
			fmt.tprintf("expected the removal looked up, got %v", query.request),
		)
	}
	modTestAnswerRemove(
		h,
		query.request_id,
		.Applied,
		common.DatabaseAttachmentRemoval {
			ownerUserId = 44,
			roomId = 1,
			senderId = 44,
			chatMessageId = 700,
			kind = .Admin,
			kept = kept,
		},
		{42, 44},
	)
	assert(len(h.state.attachments.downloads) == 0, "expected every download ended")
	return heldRouterSent(test), heldRouterDeleted(test)
}

// A reported admin removes a file of their own: it stays on the disk, and everybody, that admin
// too, gets the bytes they get for a file nobody reported.
@(test)
testRouterOwnRemovalOfAReportedFileTellsNobody :: proc(t: ^testing.T) {
	routerTestLock(t)
	for lost in ([]bool{false, true}) {
		plain, deleted := heldRouterRemove(false, lost)
		assert(
			deleted == "10" &&
			strings.count(plain, "ServerAttachmentRemoved") == 2 &&
			strings.count(plain, "2 ServerAttachmentRefused") == 1 &&
			strings.count(plain, "3 ServerAdminActionResult") == 1,
			fmt.tprintf("expected the file gone and all told, got %s and %s", deleted, plain),
		)
		sent, left := heldRouterRemove(true, lost)
		assert(left == "nothing", fmt.tprintf("expected the file left alone, got %s", left))
		assert(sent == plain, fmt.tprintf("expected\n%s, got\n%s", plain, sent))
	}
}
