package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// The statements that find out what became of a message, an edit or a delete whose answer was lost
// (#329, database_unknown_outcomes.odin), against a migrated schema of their own
// (HAYCHAT_DATABASE_SQL_TEST=1). Where something was stored, the answer has to be the one that was
// lost: the tests keep that one and compare. The readers and the files are named exactly.

// Runs request (which it takes) and returns its result as text.
@(private = "file")
outcomeSQLTestRun :: proc(conn: pg.Conn, request: common.DatabaseQueryRequest) -> string {
	defer IPC__database_query_request_deinit(request)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	assert(response.success, fmt.tprintf("expected the statement to run: %s", response.message))
	return fmt.tprintf("%v", response.result)
}

@(private = "file")
outcomeSQLTestRoom :: proc(
	conn: pg.Conn,
	kind: common.UnknownOutcomeKind,
	actor, room: int,
	id: common.ClientMessageID,
	messageID := 0,
) -> string {
	return outcomeSQLTestRun(
		conn,
		common.DatabaseUnknownOutcomeRequest {
			kind = kind,
			actorUserId = actor,
			roomId = room,
			messageId = messageID,
			clientMessageId = id,
		},
	)
}

@(private = "file")
outcomeSQLTestDirect :: proc(
	conn: pg.Conn,
	kind: common.UnknownOutcomeKind,
	actor, peer: int,
	id: common.ClientMessageID,
	messageID := 0,
) -> string {
	return outcomeSQLTestRun(
		conn,
		common.DatabaseUnknownOutcomeRequest {
			kind = kind,
			actorUserId = actor,
			peerUserId = peer,
			messageId = messageID,
			clientMessageId = id,
		},
	)
}

@(private = "file")
outcomeSQLTestID :: proc(conn: pg.Conn, query: string) -> int {
	value := databaseAdminTestValue(conn, query)
	id, ok := databaseParseTestInt(value)
	assert(ok, fmt.tprintf("expected an ID, got %q from %s", value, query))
	return id
}

@(private = "file")
outcomeSQLTestExpect :: proc(got, expected, what: string, loc := #caller_location) {
	assert(got == expected, fmt.tprintf("%s: expected\n%s, got\n%s", what, expected, got), loc)
}

@(private = "file")
OUTCOME_NOT_POSTED :: common.DatabasePostRoomChatMessageResult {
	isMember  = true,
	notStored = true,
}

@(private = "file")
OUTCOME_NOT_SENT :: common.DatabasePostDirectMessageResult {
	outcome = .NotStored,
}

// Only the outcome and the IDs: nothing that was read leaves with a change that was not applied.
@(private = "file")
outcomeSQLTestRefusal :: proc(
	outcome: common.MessageChangeOutcome,
	senderID := 0,
	recipientID := 0,
) -> string {
	return fmt.tprintf(
		"%v",
		common.DatabaseQueryResult(
			common.DatabaseMessageChangeResult {
				outcome = outcome,
				senderId = senderID,
				recipientId = recipientID,
			},
		),
	)
}

@(test)
testRoomMessageOutcomesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "room_outcomes")
	alice := databaseAdminTestUser(conn, "outcome-alice")
	bob := databaseAdminTestUser(conn, "outcome-bob")
	carol := databaseAdminTestUser(conn, "outcome-carol")
	// An invite room From join; carol comes after the message, and never hears of it.
	room := outcomeSQLTestID(
		conn,
		"INSERT INTO rooms (name, access, history_visibility) VALUES ('outcome', 2, 1) " +
		"RETURNING id::text",
	)
	other := outcomeSQLTestID(
		conn,
		"INSERT INTO rooms (name, access, history_visibility) VALUES ('other', 2, 1) " +
		"RETURNING id::text",
	)
	databaseDefaultRoomTestExec(
		conn,
		"fill the rooms",
		fmt.tprintf(
			"INSERT INTO room_members (room_id, user_id, joined_at) VALUES " +
			"(%d, %d, now() - interval '1 hour'), (%d, %d, now() - interval '1 hour'), " +
			"(%d, %d, now() - interval '1 hour')",
			room,
			alice,
			room,
			bob,
			other,
			alice,
		),
	)
	blob: common.AttachmentBlobID
	hash: common.AttachmentSHA256
	for &value in blob {
		value = 0xa1
	}
	for &value in hash {
		value = 0x0b
	}
	databaseDefaultRoomTestExec(
		conn,
		"upload a file",
		fmt.tprintf(
			"INSERT INTO attachments (blob_id, owner_user_id, room_id, encrypted, state, size, " +
			"received, sha256, completed_at) VALUES (decode(repeat('a1', 16), 'hex'), %d, %d, " +
			"false, 1, 5, 5, decode(repeat('0b', 32), 'hex'), now())",
			alice,
			room,
		),
	)

	// A message with a file, which its insert binds: the answer is the one that was lost.
	request := databaseTestPlainRoomPost(room, alice, strings.clone("with a file"))
	id := request.clientMessageId
	append(
		&request.attachments,
		common.AttachmentRef {
			blobId = blob,
			size = 5,
			sha256 = hash,
			name = strings.clone("a.txt"),
			mediaType = strings.clone("text/plain"),
		},
	)
	lost := outcomeSQLTestRun(conn, request)
	assert(
		strings.contains(lost, "with a file") &&
		strings.contains(lost, "a.txt") &&
		strings.contains(lost, fmt.tprintf("recipientUserIDs = [%d, %d]", alice, bob)),
		fmt.tprintf("expected the message stored for alice and bob, got %s", lost),
	)
	databaseDefaultRoomTestExec(
		conn,
		"add carol",
		fmt.tprintf(
			"INSERT INTO room_members (room_id, user_id, joined_at) VALUES " +
			"(%d, %d, now() + interval '1 hour')",
			room,
			carol,
		),
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .PostRoom, alice, room, id),
		lost,
		"the message that was stored",
	)

	// Nobody else's message, no other room's and none that was not stored.
	notPosted := fmt.tprintf("%v", common.DatabaseQueryResult(OUTCOME_NOT_POSTED))
	unknown := databaseTestClientMessageID()
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .PostRoom, alice, room, unknown),
		notPosted,
		"a message that was not stored",
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .PostRoom, bob, room, id),
		notPosted,
		"bob's question about alice's message",
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .PostRoom, alice, other, id),
		notPosted,
		"another room",
	)

	// An edit: also when another one came after it, whose text is what readers are told then.
	messageID := outcomeSQLTestID(conn, "SELECT id::text FROM chat_messages")
	change := common.DatabaseMessageChangeRequest {
		action                  = .EditRoom,
		actorUserId             = alice,
		roomId                  = room,
		messageId               = messageID,
		originalClientMessageId = id,
		signature               = DATABASE_TEST_SIGNATURE,
	}
	first := databaseTestClientMessageID()
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .EditRoom, alice, room, first, messageID),
		outcomeSQLTestRefusal(.NotApplied, alice),
		"an edit that was not stored",
	)
	change.clientMessageId = first
	change.content = strings.clone("the first edit")
	lost = outcomeSQLTestRun(conn, change)
	assert(strings.contains(lost, "the first edit"), fmt.tprintf("expected an edit, got %s", lost))
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .EditRoom, alice, room, first, messageID),
		lost,
		"the edit that was stored",
	)
	change.clientMessageId = databaseTestClientMessageID()
	change.content = strings.clone("the second edit")
	lost = outcomeSQLTestRun(conn, change)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .EditRoom, alice, room, first, messageID),
		lost,
		"an edit with a later one",
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .EditRoom, alice, room, id, messageID),
		outcomeSQLTestRefusal(.NotApplied, alice),
		"the message's own ID, which is no edit's",
	)
	edited := outcomeSQLTestRoom(conn, .PostRoom, alice, room, id)
	assert(
		strings.contains(edited, "with a file") && strings.contains(edited, "the second edit"),
		fmt.tprintf("expected an edited message with its latest edit, got %s", edited),
	)

	// A delete, with the file it removed.
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .DeleteRoom, alice, room, id, messageID),
		outcomeSQLTestRefusal(.NotApplied, alice),
		"a delete that was not stored",
	)
	change.action = .DeleteRoom
	change.clientMessageId = {}
	change.content = ""
	lost = outcomeSQLTestRun(conn, change)
	assert(
		strings.contains(lost, "removedBlobs = [[161, "),
		fmt.tprintf("expected a delete that removed the file, got %s", lost),
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .DeleteRoom, alice, room, id, messageID),
		lost,
		"the delete that was stored",
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .EditRoom, alice, room, first, messageID),
		outcomeSQLTestRefusal(.Deleted, alice),
		"an edit of a message that was deleted since",
	)
	gone := outcomeSQLTestRoom(conn, .PostRoom, alice, room, id)
	assert(
		strings.contains(gone, "deleted = true") &&
		!strings.contains(gone, "with a file") &&
		!strings.contains(gone, "a.txt"),
		fmt.tprintf("expected a tombstone without its text and file, got %s", gone),
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .DeleteRoom, alice, room, id, messageID + 1000),
		outcomeSQLTestRefusal(.NotFound),
		"a delete of a message that is not there",
	)
}

// Who asks what became of an edit or a delete learns no more than the statement itself would have
// told: a message that somebody could not have changed is not there for them, whether it exists,
// was deleted or neither. What somebody did change is named to them also when they no longer may.
//
// Every account asks about every message, and the ordinary statements, each under a savepoint, say
// who could have changed it.
@(test)
testRoomOutcomesAreForWhoAskedAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "room_outcome_askers")
	// From join: whoever comes after the messages reads none of them.
	room := outcomeSQLTestID(
		conn,
		"INSERT INTO rooms (name, access, history_visibility) VALUES ('askers', 2, 1) " +
		"RETURNING id::text",
	)
	guards := outcomeSQLTestID(
		conn,
		"INSERT INTO server_roles (name, permissions) VALUES ('guards', 0) RETURNING id::text",
	)
	databaseDefaultRoomTestExec(
		conn,
		"let the guards moderate the room",
		fmt.tprintf(
			"INSERT INTO room_role_permissions (room_id, role_id, permissions) " +
			"VALUES (%d, %d, %d)",
			room,
			guards,
			common.roomPermissionsMask({.ManageMessages}),
		),
	)
	Asker :: enum {
		Author,
		Leaver,
		Returner,
		Banned,
		Member,
		Outsider,
		Late,
		Guard,
		OtherGuard,
		LateGuard,
		FormerGuard,
		OutsideGuard,
		OutsideAdmin,
		LateAdmin,
	}
	users: [Asker]int
	for asker in Asker {
		users[asker] = databaseAdminTestUser(conn, fmt.tprintf("asker-%d", int(asker)))
		#partial switch asker {
		case .Guard, .OtherGuard, .LateGuard, .FormerGuard, .OutsideGuard:
			databaseDefaultRoomTestExec(
				conn,
				"make a guard",
				fmt.tprintf(
					"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d)",
					users[asker],
					guards,
				),
			)
		case .OutsideAdmin, .LateAdmin:
			databaseAdminTestGrant(conn, users[asker])
		}
		#partial switch asker {
		case .Outsider, .OutsideGuard, .OutsideAdmin:
			continue
		}
		databaseDefaultRoomTestExec(
			conn,
			"join the room",
			fmt.tprintf(
				"INSERT INTO room_members (room_id, user_id, joined_at) VALUES " +
				"(%d, %d, now() %s interval '1 hour')",
				room,
				users[asker],
				asker == .Late || asker == .LateGuard || asker == .LateAdmin ? "+" : "-",
			),
		)
	}

	// Each is a message of sender, deleted by deletedBy when that is another one than nobody.
	Message :: struct {
		sender:  Asker,
		deleter: Maybe(Asker),
		id:      int,
		ref:     common.ClientMessageID,
		lost:    string, // The delete's answer
	}
	messages := [?]Message {
		{sender = .Author},
		{sender = .Author, deleter = .Author},
		{sender = .Author, deleter = .FormerGuard},
		{sender = .Leaver},
		{sender = .Leaver, deleter = .Leaver},
		{sender = .Returner},
		{sender = .Banned},
		{sender = .OtherGuard},
	}
	change :: proc(
		action: common.DatabaseMessageChangeAction,
		actor, room: int,
		message: Message,
		signed: bool,
	) -> common.DatabaseMessageChangeRequest {
		return {
			action = action,
			actorUserId = actor,
			roomId = room,
			messageId = message.id,
			originalClientMessageId = message.ref,
			clientMessageId = action == .EditRoom ? databaseTestClientMessageID() : {},
			content = action == .EditRoom ? strings.clone("edited") : "",
			signature = signed ? DATABASE_TEST_SIGNATURE : {},
			moderation = !signed,
		}
	}
	// The leaver and the returner read none of these any more when the lookups come.
	withoutLeavers :: proc(answer: string, users: [Asker]int) -> string {
		result, replaced := strings.replace(
			answer,
			fmt.tprintf(
				"readerUserIds = [%d, %d, %d, ",
				users[.Author],
				users[.Leaver],
				users[.Returner],
			),
			fmt.tprintf("readerUserIds = [%d, ", users[.Author]),
			1,
			context.temp_allocator,
		)
		assert(replaced, fmt.tprintf("expected the two among the readers of %s", answer))
		// There is a change number for each reader, all 0 in this room.
		result, replaced = strings.replace(
			result,
			"previousChangeIds = [0, 0, ",
			"previousChangeIds = [",
			1,
			context.temp_allocator,
		)
		assert(replaced, fmt.tprintf("expected a change number for both in %s", answer))
		return result
	}
	for &message in messages {
		post := databaseTestPlainRoomPost(room, users[message.sender], strings.clone("a message"))
		message.ref = post.clientMessageId
		outcomeSQLTestRun(conn, post)
		message.id = outcomeSQLTestID(conn, "SELECT max(id)::text FROM chat_messages")
		deleter, isDeleted := message.deleter.?
		if !isDeleted {
			continue
		}
		message.lost = outcomeSQLTestRun(
			conn,
			change(.DeleteRoom, users[deleter], room, message, deleter == message.sender),
		)
		message.lost = withoutLeavers(message.lost, users)
		assert(
			strings.contains(message.lost, "outcome = \"Applied\""),
			fmt.tprintf("expected the message deleted, got %s", message.lost),
		)
	}
	// The leaver made an edit too, and its answer was lost.
	stored := change(.EditRoom, users[.Leaver], room, messages[3], true)
	storedID := stored.clientMessageId
	lostEdit := withoutLeavers(outcomeSQLTestRun(conn, stored), users)
	databaseDefaultRoomTestExec(
		conn,
		"what changed since",
		fmt.tprintf(
			"DELETE FROM user_server_roles WHERE user_id = %d; " +
			"UPDATE users SET banned_at = now() WHERE id = %d; " +
			"DELETE FROM room_members WHERE room_id = %d AND user_id = %d; " +
			"UPDATE room_members SET joined_at = now() + interval '1 hour' WHERE user_id = %d",
			users[.FormerGuard],
			users[.Banned],
			room,
			users[.Leaver],
			users[.Returner],
		),
	)
	outcomeSQLTestExpect(
		outcomeSQLTestRoom(conn, .EditRoom, users[.Leaver], room, storedID, messages[3].id),
		lostEdit,
		"the edit of somebody who left since",
	)

	// What the ordinary statement would have said, and nothing of it stays.
	could :: proc(conn: pg.Conn, request: common.DatabaseMessageChangeRequest) -> bool {
		databaseDefaultRoomTestExec(conn, "begin the question", "SAVEPOINT question")
		response := databaseExecuteRequest(conn, request)
		defer IPC__database_query_response_deinit(response)
		defer IPC__database_query_request_deinit(request)
		changed, ok := response.result.(common.DatabaseMessageChangeResult)
		assert(response.success && ok, fmt.tprintf("expected an answer: %s", response.message))
		databaseDefaultRoomTestExec(conn, "end the question", "ROLLBACK TO SAVEPOINT question")
		return changed.outcome == .Applied || changed.outcome == .Deleted
	}
	nothing := outcomeSQLTestRefusal(.NotFound)
	found: [common.UnknownOutcomeKind]int
	for asker in Asker {
		for message in messages {
			deleter, isDeleted := message.deleter.?
			refusal := outcomeSQLTestRefusal(
				isDeleted ? .Deleted : .NotApplied,
				users[message.sender],
			)
			actor := users[asker]

			mayEdit := could(conn, change(.EditRoom, actor, room, message, true))
			found[.EditRoom] += int(mayEdit)
			unknown := databaseTestClientMessageID()
			outcomeSQLTestExpect(
				outcomeSQLTestRoom(conn, .EditRoom, actor, room, unknown, message.id),
				mayEdit ? refusal : nothing,
				fmt.tprintf("%v asks about an edit of %v", asker, message),
			)

			expected := nothing
			if isDeleted && deleter == asker {
				expected = message.lost
			} else if could(conn, change(.DeleteRoom, actor, room, message, true)) ||
			   could(conn, change(.DeleteRoom, actor, room, message, false)) {
				expected = refusal
				found[.DeleteRoom] += 1
			}
			outcomeSQLTestExpect(
				outcomeSQLTestRoom(conn, .DeleteRoom, actor, room, {}, message.id),
				expected,
				fmt.tprintf("%v asks about a delete of %v", asker, message),
			)
		}
	}
	// The author: three edits and the two deletes that were not theirs. The guard: all but the
	// other guard's message, who may delete their own too, and the admins all of them.
	assert(
		found[.EditRoom] == 4 && found[.DeleteRoom] == 2 + 7 + 8 + 2 * 8,
		fmt.tprintf("expected the messages found for those who may change them, got %v", found),
	)
}

// An admin's removal of a file, and the registration mode.
@(test)
testAdminOutcomesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "admin_outcomes")
	admin := databaseAdminTestUser(conn, "outcome-admin")
	databaseAdminTestGrant(conn, admin)
	alice := databaseAdminTestUser(conn, "outcome-owner")
	bob := databaseAdminTestUser(conn, "outcome-reader")
	room := outcomeSQLTestID(
		conn,
		"INSERT INTO rooms (name, access, history_visibility) VALUES ('files', 2, 1) " +
		"RETURNING id::text",
	)
	databaseDefaultRoomTestExec(
		conn,
		"fill the room",
		fmt.tprintf(
			"INSERT INTO room_members (room_id, user_id, joined_at) VALUES " +
			"(%d, %d, now() - interval '1 hour'), (%d, %d, now() - interval '1 hour')",
			room,
			alice,
			room,
			bob,
		),
	)
	outcomeSQLTestRun(conn, databaseTestPlainRoomPost(room, alice, strings.clone("two files")))
	messageID := outcomeSQLTestID(conn, "SELECT id::text FROM chat_messages")
	databaseDefaultRoomTestExec(
		conn,
		"bind files to it",
		fmt.tprintf(
			"INSERT INTO attachments (blob_id, owner_user_id, room_id, encrypted, state, size, " +
			"received, sha256, chat_message_id, completed_at, bound_at, position, name, " +
			"media_type) SELECT decode(repeat(b.hex, 16), 'hex'), %d, %d, false, 2, 5, 5, " +
			"decode(repeat('0b', 32), 'hex'), %d, now(), now(), b.position, b.hex, 'text/plain' " +
			"FROM (VALUES ('a1', 0), ('b2', 1)) AS b(hex, position); " +
			"UPDATE chat_messages SET attachment_count = 2 WHERE id = %d",
			alice,
			room,
			messageID,
			messageID,
		),
	)
	removed, kept: common.AttachmentBlobID
	for index in 0 ..< len(removed) {
		removed[index], kept[index] = 0xa1, 0xb2
	}
	lookup :: proc(conn: pg.Conn, actor: int, blobID: common.AttachmentBlobID) -> string {
		return outcomeSQLTestRun(
			conn,
			common.DatabaseUnknownOutcomeRequest {
				kind = .RemoveFile,
				actorUserId = actor,
				blobId = blobID,
			},
		)
	}
	notFound := fmt.tprintf(
		"%v",
		common.DatabaseQueryResult(
			common.DatabaseAttachmentResult{action = .Remove, outcome = .NotFound},
		),
	)
	outcomeSQLTestExpect(lookup(conn, admin, removed), notFound, "a removal that was not stored")
	lost := outcomeSQLTestRun(
		conn,
		common.DatabaseAttachmentRequest {
			action = .Remove,
			userId = admin,
			blobId = removed,
			reason = strings.clone("spam"),
		},
	)
	assert(
		strings.contains(lost, "outcome = \"Applied\"") &&
		strings.contains(lost, fmt.tprintf("readerUserIds = [%d, %d]", alice, bob)),
		fmt.tprintf("expected the file removed for alice and bob, got %s", lost),
	)
	outcomeSQLTestExpect(lookup(conn, admin, removed), lost, "the removal that was stored")
	outcomeSQLTestExpect(lookup(conn, admin, kept), notFound, "the other file")
	outcomeSQLTestExpect(lookup(conn, alice, removed), notFound, "another account's removal")
	// The author's delete of the message removes the other file, which was no admin's doing.
	databaseDefaultRoomTestExec(
		conn,
		"remove the other file with its message",
		fmt.tprintf(
			"UPDATE attachments SET state = 3, removal_kind = 4, removed_at = now(), " +
			"removed_by_user_id = %d WHERE name = 'b2'",
			admin,
		),
	)
	outcomeSQLTestExpect(lookup(conn, admin, kept), notFound, "a file deleted with its message")

	mode :: proc(conn: pg.Conn, actor: int, asked: common.RegistrationMode) -> string {
		return outcomeSQLTestRun(
			conn,
			common.DatabaseUnknownOutcomeRequest {
				kind = .RegistrationMode,
				actorUserId = actor,
				registrationMode = asked,
			},
		)
	}
	is :: proc(mode: common.RegistrationMode, changed: bool) -> string {
		return fmt.tprintf(
			"%v",
			common.DatabaseQueryResult(
				common.DatabaseRegistrationModeResult {
					allowed = true,
					changed = changed,
					mode = mode,
				},
			),
		)
	}
	outcomeSQLTestExpect(
		mode(conn, admin, .InviteOnly),
		is(.Open, false),
		"a mode that was not stored",
	)
	lost = outcomeSQLTestRun(
		conn,
		common.DatabaseRegistrationModeRequest{actorUserId = admin, mode = .InviteOnly},
	)
	outcomeSQLTestExpect(lost, is(.InviteOnly, true), "the new mode")
	outcomeSQLTestExpect(mode(conn, admin, .InviteOnly), lost, "the mode that was stored")
	refused := common.DatabaseRegistrationModeRequest{actorUserId = alice, mode = .InviteOnly}
	outcomeSQLTestExpect(
		mode(conn, alice, .InviteOnly),
		outcomeSQLTestRun(conn, refused),
		"somebody who is no admin and asked for the mode there is",
	)
}

@(test)
testDirectMessageOutcomesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "direct_outcomes")
	_, serverKey, serverOK := common.generateIdentityKeyPair()
	assert(serverOK, "expected a server key")
	alice := databaseTestAccount(conn, "outcome-dm-alice")
	bob := databaseTestAccount(conn, "outcome-dm-bob")
	carol := databaseAdminTestUser(conn, "outcome-dm-carol")

	// Sealed: the envelope comes back byte for byte.
	id := databaseTestClientMessageID()
	lost := outcomeSQLTestRun(
		conn,
		serverTestSignedBy(
			common.DatabasePostDirectMessageRequest {
				senderId = alice.userID,
				recipientId = bob.userID,
				clientMessageId = id,
				envelope = serverTestDirectEnvelope(serverKey, alice, bob, id, "sealed"),
				serverIdentityPublicKey = serverKey,
				senderIdentityPublicKey = alice.identityPublicKey,
			},
			alice.identityPrivateKey,
		),
	)
	assert(
		strings.contains(lost, "outcome = \"Stored\"") && strings.contains(lost, "envelope = ["),
		fmt.tprintf("expected the envelope stored, got %s", lost),
	)
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .PostDirect, alice.userID, bob.userID, id),
		lost,
		"the sealed message that was stored",
	)

	// Signed, with an edit and a delete.
	plainID := databaseTestClientMessageID()
	lost = outcomeSQLTestRun(
		conn,
		common.DatabasePostDirectMessageRequest {
			senderId = alice.userID,
			recipientId = bob.userID,
			content = strings.clone("in the clear"),
			clientMessageId = plainID,
			signature = DATABASE_TEST_SIGNATURE,
		},
	)
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .PostDirect, alice.userID, bob.userID, plainID),
		lost,
		"the message that was stored",
	)
	notSent := fmt.tprintf("%v", common.DatabaseQueryResult(OUTCOME_NOT_SENT))
	unknown := databaseTestClientMessageID()
	Question :: struct {
		actor, peer: int,
		id:          common.ClientMessageID,
	}
	for question in ([]Question {
			{alice.userID, bob.userID, unknown},
			{bob.userID, alice.userID, plainID},
			{alice.userID, carol, plainID},
		}) {
		outcomeSQLTestExpect(
			outcomeSQLTestDirect(conn, .PostDirect, question.actor, question.peer, question.id),
			notSent,
			"a message that was not stored, or not by the one who asks to that person",
		)
	}

	messageID := outcomeSQLTestID(conn, "SELECT max(id)::text FROM direct_messages")
	editID := databaseTestClientMessageID()
	change := common.DatabaseMessageChangeRequest {
		action                  = .EditDirect,
		actorUserId             = alice.userID,
		peerUserId              = bob.userID,
		messageId               = messageID,
		originalClientMessageId = plainID,
		clientMessageId         = editID,
		signature               = DATABASE_TEST_SIGNATURE,
	}
	notApplied := outcomeSQLTestRefusal(.NotApplied, alice.userID, bob.userID)
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .EditDirect, alice.userID, bob.userID, editID, messageID),
		notApplied,
		"an edit that was not stored",
	)
	change.content = strings.clone("in the clear, edited")
	lost = outcomeSQLTestRun(conn, change)
	assert(strings.contains(lost, "edited"), fmt.tprintf("expected an edit, got %s", lost))
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .EditDirect, alice.userID, bob.userID, editID, messageID),
		lost,
		"the edit that was stored",
	)
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .DeleteDirect, alice.userID, bob.userID, plainID, messageID),
		notApplied,
		"a delete that was not stored",
	)
	databaseDefaultRoomTestExec(
		conn,
		"bind a file to the message",
		fmt.tprintf(
			"INSERT INTO attachments (blob_id, owner_user_id, peer_user_id, encrypted, state, " +
			"size, received, sha256, direct_message_id, completed_at, bound_at, position, name, " +
			"media_type) VALUES (decode(repeat('d4', 16), 'hex'), %d, %d, false, 2, 5, 5, " +
			"decode(repeat('0e', 32), 'hex'), %d, now(), now(), 0, 'd.txt', 'text/plain'); " +
			"UPDATE direct_messages SET attachment_count = 1 WHERE id = %d",
			alice.userID,
			bob.userID,
			messageID,
			messageID,
		),
	)
	change.action = .DeleteDirect
	change.clientMessageId = {}
	change.content = ""
	lost = outcomeSQLTestRun(conn, change)
	assert(
		strings.contains(lost, "removedBlobs = [[212, "),
		fmt.tprintf("expected a delete that removed the file, got %s", lost),
	)
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .DeleteDirect, alice.userID, bob.userID, plainID, messageID),
		lost,
		"the delete that was stored",
	)
	outcomeSQLTestExpect(
		outcomeSQLTestDirect(conn, .EditDirect, alice.userID, bob.userID, editID, messageID),
		outcomeSQLTestRefusal(.Deleted, alice.userID, bob.userID),
		"an edit of a message that was deleted since",
	)
	gone := outcomeSQLTestDirect(conn, .PostDirect, alice.userID, bob.userID, plainID)
	assert(
		strings.contains(gone, "deleted = true") && !strings.contains(gone, "d.txt"),
		fmt.tprintf("expected a tombstone without its file, got %s", gone),
	)
}

// Protocol 53: whoever hears late of an encrypted message, an edit or a delete gets the change
// numbers of the answer that was lost, also when more was written since: its own, and for each
// reader what that one may know came before it. Without a transaction around it, because now()
// stands still in one and a From join room compares times.
@(test)
testOutcomesKeepTheirChangeNumbersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "outcome_numbers")
	_ = schema
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	_, serverKey, serverOK := common.generateIdentityKeyPair()
	assert(serverOK, "expected a server key")
	alice := databaseTestAccount(conn, "numbers-alice")
	bob := databaseTestAccount(conn, "numbers-bob")
	late := databaseAdminTestUser(conn, "numbers-late")

	// room: 0 for the direct conversation of alice and bob.
	World :: struct {
		conn:       pg.Conn,
		serverKey:  common.IdentityPublicKeyBytes,
		alice, bob: ServerTestAccount,
		room:       int,
	}
	Sent :: struct {
		id:   int,
		ref:  common.ClientMessageID,
		lost: string,
	}
	post :: proc(world: World, sender, recipient: ServerTestAccount) -> (sent: Sent) {
		if world.room == 0 {
			sent.ref = databaseTestClientMessageID()
			sent.lost = outcomeSQLTestRun(
				world.conn,
				serverTestSignedBy(
					common.DatabasePostDirectMessageRequest {
						senderId = sender.userID,
						recipientId = recipient.userID,
						clientMessageId = sent.ref,
						envelope = serverTestDirectEnvelope(
							world.serverKey,
							sender,
							recipient,
							sent.ref,
							"sealed",
						),
						serverIdentityPublicKey = world.serverKey,
						senderIdentityPublicKey = sender.identityPublicKey,
					},
					sender.identityPrivateKey,
				),
			)
			sent.id = outcomeSQLTestID(world.conn, "SELECT max(id)::text FROM direct_messages")
			return
		}
		request := databaseTestPlainRoomPost(world.room, sender.userID, "")
		request.signature = {}
		request.sealed = make([]u8, 3)
		request.sealed[0] = 2
		request.epoch = 2
		request.chainId = common.ChainID(databaseTestClientMessageID())
		request = databaseTestOnChain(world.conn, request)
		sent.ref = request.clientMessageId
		sent.lost = outcomeSQLTestRun(world.conn, request)
		sent.id = outcomeSQLTestID(world.conn, "SELECT max(id)::text FROM chat_messages")
		return
	}
	// The author edits or deletes: ref names the edit. The other side counts in a direct
	// conversation only.
	change :: proc(
		world: World,
		author, other: ServerTestAccount,
		message: Sent,
		edit: bool,
	) -> Sent {
		request := common.DatabaseMessageChangeRequest {
			action                  = edit ? .EditRoom : .DeleteRoom,
			actorUserId             = author.userID,
			roomId                  = world.room,
			messageId               = message.id,
			originalClientMessageId = message.ref,
			signature               = edit ? {} : DATABASE_TEST_SIGNATURE,
			serverIdentityPublicKey = world.serverKey,
			senderIdentityPublicKey = author.identityPublicKey,
		}
		if edit {
			request.clientMessageId = databaseTestClientMessageID()
		}
		if world.room == 0 {
			request.action = edit ? .EditDirect : .DeleteDirect
			request.peerUserId = other.userID
			if edit {
				request.sealed = serverTestDirectEnvelope(
					world.serverKey,
					author,
					other,
					request.clientMessageId,
					"edited",
					message.ref,
				)
			}
		} else if edit {
			request.sealed = make([]u8, 3)
			request.sealed[0] = 2
			request.epoch = 2
			request.chainId = common.ChainID(databaseTestClientMessageID())
			databaseTestStoreChain(
				world.conn,
				world.room,
				author.userID,
				request.epoch,
				request.chainId,
			)
		}
		ref := request.clientMessageId
		request = serverTestSignedBy(request, author.identityPrivateKey)
		return {message.id, ref, outcomeSQLTestRun(world.conn, request)}
	}
	lookup :: proc(world: World, room: common.UnknownOutcomeKind, sent: Sent) -> string {
		id := room == .PostRoom ? 0 : sent.id
		if world.room > 0 {
			return outcomeSQLTestRoom(
				world.conn,
				room,
				world.alice.userID,
				world.room,
				sent.ref,
				id,
			)
		}
		direct := common.UnknownOutcomeKind.PostDirect
		#partial switch room {
		case .EditRoom:
			direct = .EditDirect
		case .DeleteRoom:
			direct = .DeleteDirect
		}
		return outcomeSQLTestDirect(
			world.conn,
			direct,
			world.alice.userID,
			world.bob.userID,
			sent.ref,
			id,
		)
	}
	// What a result says between two of its words.
	between :: proc(text, open, close: string) -> string {
		start := strings.index(text, open)
		assert(start >= 0, fmt.tprintf("expected %q in %s", open, text))
		rest := text[start + len(open):]
		end := strings.index(rest, close)
		assert(end >= 0, fmt.tprintf("expected %q in %s", close, rest))
		return rest[:end]
	}

	room := outcomeSQLTestID(
		conn,
		"INSERT INTO rooms (name, access, history_visibility, encrypted, log_version) " +
		"VALUES ('numbers', 3, 1, true, 2) RETURNING id::text",
	)
	join :: proc(conn: pg.Conn, room, user: int) {
		databaseDefaultRoomTestExec(
			conn,
			"join the room",
			fmt.tprintf(
				"INSERT INTO room_members (room_id, user_id, joined_at) " +
				"VALUES (%d, %d, clock_timestamp())",
				room,
				user,
			),
		)
	}
	join(conn, room, alice.userID)
	join(conn, room, bob.userID)
	for world in ([]World{{conn, serverKey, alice, bob, room}, {conn, serverKey, alice, bob, 0}}) {
		place := world.room > 0 ? "room" : "direct"
		early := post(world, alice, bob)
		if world.room > 0 {
			join(conn, room, late)
		}
		// What late may know begins with this one.
		message := post(world, alice, bob)
		if world.room > 0 {
			numbers := between(message.lost, "previousChangeIds = [", "]")
			assert(
				strings.has_suffix(numbers, ", 0") && !strings.has_prefix(numbers, "0"),
				fmt.tprintf("expected late to be told of nothing before it, got %s", numbers),
			)
		}
		assert(
			!strings.contains(message.lost, "changeId = 0,") &&
			!strings.contains(message.lost, "change = MessageChange{id = 0,"),
			fmt.tprintf("expected a change number, got %s", message.lost),
		)
		post(world, bob, alice)
		outcomeSQLTestExpect(lookup(world, .PostRoom, message), message.lost, place)

		// An edit of what late cannot read, and one of what late can.
		for original in ([]Sent{early, message}) {
			edit := change(world, alice, bob, original, true)
			// Bob writes and edits, so that there is newer of every kind from both sides.
			change(world, bob, alice, post(world, bob, alice), true)
			outcomeSQLTestExpect(lookup(world, .EditRoom, edit), edit.lost, place)
			if original != message {
				continue
			}
			// The message itself is announced with its own numbers, and the edit that readers
			// missed with the edit's.
			got := lookup(world, .PostRoom, message)
			if world.room > 0 {
				for name in ([]string{"changeId = ", "previousChangeIds = "}) {
					end := name == "changeId = " ? "," : "]"
					outcomeSQLTestExpect(
						between(got, name, end),
						between(message.lost, name, end),
						"the message's numbers",
					)
				}
				outcomeSQLTestExpect(
					between(got, "editChangeId = ", ","),
					between(edit.lost, "changeId = ", ","),
					"the missed edit's number",
				)
				outcomeSQLTestExpect(
					between(got, "previousEditChangeIds = ", "]"),
					between(edit.lost, "previousChangeIds = ", "]"),
					"the numbers before the missed edit",
				)
			} else {
				outcomeSQLTestExpect(
					between(got, " change = ", "}"),
					between(message.lost, " change = ", "}"),
					"the message's numbers",
				)
				previous := between(edit.lost, "previousChangeIds = [", ",")
				outcomeSQLTestExpect(
					between(got, "editChange = MessageChange{", "}"),
					fmt.tprintf(
						"id = %s, previousId = %s",
						between(edit.lost, "changeId = ", ","),
						previous,
					),
					"the missed edit's numbers",
				)
			}
		}
		deleted := change(world, alice, bob, message, false)
		change(world, bob, alice, post(world, bob, alice), true)
		outcomeSQLTestExpect(lookup(world, .DeleteRoom, deleted), deleted.lost, place)
	}
}
