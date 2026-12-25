package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// ManageMessages (protocol 45, #154) against a migrated schema of its own
// (HAYCHAT_DATABASE_SQL_TEST=1): who may delete whose room message without a signature, the
// shared fragment behind it (DATABASE_MODERATES_ROOM_MESSAGES_*), and who may grant the room
// permission to whom.

@(private = "file")
moderationTestExec :: proc(conn: pg.Conn, label: string, query: string) {
	databaseDefaultRoomTestExec(conn, label, query)
}

@(private = "file")
moderationTestID :: proc(conn: pg.Conn, query: string) -> int {
	value := databaseAdminTestValue(conn, query)
	id, ok := databaseParseTestInt(value)
	assert(ok, fmt.tprintf("expected an ID from %s, got %q", query, value))
	return id
}

@(private = "file")
moderationTestRole :: proc(
	conn: pg.Conn,
	name: string,
	permissions: common.ServerPermissions = {},
) -> int {
	return moderationTestID(
		conn,
		fmt.tprintf(
			"INSERT INTO server_roles (name, permissions) VALUES ('%s', %d) RETURNING id::text",
			name,
			common.serverPermissionsMask(permissions),
		),
	)
}

// An account holding roles and in rooms.
@(private = "file")
moderationTestUser :: proc(
	conn: pg.Conn,
	nickname: string,
	roles: []int = nil,
	rooms: []int = nil,
) -> int {
	user := databaseAdminTestUser(conn, nickname)
	for role in roles {
		moderationTestExec(
			conn,
			"hold a role",
			fmt.tprintf(
				"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d)",
				user,
				role,
			),
		)
	}
	for room in rooms {
		moderationTestExec(
			conn,
			"join a room",
			fmt.tprintf("INSERT INTO room_members (room_id, user_id) VALUES (%d, %d)", room, user),
		)
	}
	return user
}

@(private = "file")
moderationTestRoom :: proc(conn: pg.Conn, name: string, history := 2, encrypted := false) -> int {
	return moderationTestID(
		conn,
		fmt.tprintf(
			"INSERT INTO rooms (name, access, history_visibility, encrypted, log_version) " +
			"VALUES ('%s', 2, %d, %v, %d) RETURNING id::text",
			name,
			history,
			encrypted,
			encrypted ? 1 : 0,
		),
	)
}

@(private = "file")
moderationTestGrant :: proc(
	conn: pg.Conn,
	room, role: int,
	permissions: common.RoomPermissions,
) {
	moderationTestExec(
		conn,
		"grant room permissions to a role",
		fmt.tprintf(
			"INSERT INTO room_role_permissions (room_id, role_id, permissions) " +
			"VALUES (%d, %d, %d)",
			room,
			role,
			common.roomPermissionsMask(permissions),
		),
	)
}

// Posts a message, a sealed one with sealed, and returns its ID.
@(private = "file")
moderationTestPost :: proc(conn: pg.Conn, room, sender: int, sealed := false) -> int {
	request := databaseTestPlainRoomPost(room, sender, "hello")
	if sealed {
		request.content = ""
		request.signature = {}
		request.sealed = []u8{1, 2, 3}
		request.epoch = 1
		request.chainId[0] = 9
		request = databaseTestOnChain(conn, request)
	}
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	posted, ok := response.result.(common.DatabasePostRoomChatMessageResult)
	assert(
		response.success && ok && posted.storedMessage.id > 0,
		fmt.tprintf("expected the message stored: %s %v", response.message, posted),
	)
	return posted.storedMessage.id
}

// What the delete statement decided, its readers in the temp allocator.
@(private = "file")
ModerationTestDelete :: struct {
	outcome:  common.MessageChangeOutcome,
	senderId: int,
	signed:   bool,
	readers:  string,
	blobs:    int,
}

@(private = "file")
moderationTestDelete :: proc(
	conn: pg.Conn,
	actor, room, message: int,
	signed := false,
) -> ModerationTestDelete {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseMessageChangeRequest {
			action = .DeleteRoom,
			actorUserId = actor,
			roomId = room,
			messageId = message,
			originalClientMessageId = signed ? databaseTestClientMessageID() : {},
			signature = signed ? DATABASE_TEST_SIGNATURE : {},
			moderation = !signed,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseMessageChangeResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the delete statement to run: %s", response.message),
	)
	readers := strings.builder_make(context.temp_allocator)
	for userID, index in result.readerUserIds {
		fmt.sbprintf(&readers, index > 0 ? ",%d" : "%d", userID)
	}
	return ModerationTestDelete {
		outcome = result.outcome,
		senderId = result.senderId,
		signed = result.deletion.signature != {},
		readers = strings.to_string(readers),
		blobs = len(result.removedBlobs),
	}
}

@(private = "file")
moderationTestSetGrants :: proc(
	conn: pg.Conn,
	actor, room: int,
	everyone: common.RoomPermissions,
	grants: []common.RoomRoleGrant,
) -> (
	outcome: common.DatabaseRoomPermissionsOutcome,
	mine: common.RoomPermissions,
) {
	roles := make([dynamic]common.RoomRoleGrant, 0, len(grants))
	append(&roles, ..grants)
	request := common.DatabaseRoomPermissionsRequest {
		action      = .Set,
		actorUserId = actor,
		roomId      = room,
		everyone    = everyone,
		roles       = roles,
	}
	defer IPC__database_query_request_deinit(request)
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomPermissionsResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the grants statement to run: %s", response.message),
	)
	return result.outcome, result.myPermissions
}

// The everyone grant the room's Permissions page gets.
@(private = "file")
moderationTestFetchEveryone :: proc(conn: pg.Conn, actor, room: int) -> common.RoomPermissions {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseRoomPermissionsRequest{action = .Fetch, actorUserId = actor, roomId = room},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseRoomPermissionsResult)
	assert(
		response.success && ok && result.outcome == .Applied,
		fmt.tprintf("expected the grants listed: %s %v", response.message, result),
	)
	return result.everyone
}

// Who may delete whose message without a signature. Every case runs under a savepoint, so each
// starts from the same rooms, grants and messages.
@(test)
testMessageModerationAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "message_moderation")
	hall := moderationTestRoom(conn, "mod-hall")
	attic := moderationTestRoom(conn, "mod-attic")
	vault := moderationTestRoom(conn, "mod-vault", encrypted = true)
	porch := moderationTestRoom(conn, "mod-porch", history = 1)

	serverMods := moderationTestRole(conn, "server-mods", {.ManageMessages})
	hallMods := moderationTestRole(conn, "hall-mods")
	atticMods := moderationTestRole(conn, "attic-mods")
	greeters := moderationTestRole(conn, "greeters")
	moderationTestGrant(conn, hall, hallMods, {.ManageMessages})
	moderationTestGrant(conn, vault, hallMods, {.ManageMessages})
	moderationTestGrant(conn, attic, atticMods, {.ManageMessages})
	moderationTestGrant(conn, hall, greeters, {.EditRoom, .ManageMembers})

	everywhere := []int{hall, attic, vault, porch}
	alice := moderationTestUser(conn, "mod-alice", rooms = everywhere)
	bob := moderationTestUser(conn, "mod-bob", rooms = everywhere)
	chief := moderationTestUser(conn, "mod-chief", rooms = everywhere)
	databaseAdminTestGrant(conn, chief)
	outsideAdmin := moderationTestUser(conn, "mod-outside-admin")
	databaseAdminTestGrant(conn, outsideAdmin)
	serverMod := moderationTestUser(conn, "mod-server", {serverMods}, {hall, attic, vault})
	serverModOutside := moderationTestUser(conn, "mod-server-outside", {serverMods})
	hallMod := moderationTestUser(conn, "mod-hall-mod", {hallMods}, {hall, attic, vault})
	hallModOutside := moderationTestUser(conn, "mod-hall-outside", {hallMods}, {attic})
	atticMod := moderationTestUser(conn, "mod-attic-mod", {atticMods}, {hall, attic})
	twoRoles := moderationTestUser(conn, "mod-two-roles", {greeters, hallMods}, {hall})
	greeter := moderationTestUser(conn, "mod-greeter", {greeters}, {hall})

	inHall := moderationTestPost(conn, hall, alice)
	inAttic := moderationTestPost(conn, attic, alice)
	chiefInHall := moderationTestPost(conn, hall, chief)
	modInHall := moderationTestPost(conn, hall, serverMod)
	serverPeer := moderationTestUser(conn, "mod-server-peer", {greeters, serverMods}, {hall})
	peerInHall := moderationTestPost(conn, hall, serverPeer)
	hallModInHall := moderationTestPost(conn, hall, hallMod)
	greeterInHall := moderationTestPost(conn, hall, greeter)
	sealed := moderationTestPost(conn, vault, alice, sealed = true)
	tombstone := moderationTestPost(conn, hall, alice)

	// The porch is a From join room: these were sent before the server moderator came, one of
	// them by an admin and one deleted since.
	early := moderationTestPost(conn, porch, alice)
	chiefEarly := moderationTestPost(conn, porch, chief)
	earlyTombstone := moderationTestPost(conn, porch, alice)
	moderationTestExec(
		conn,
		"date the porch",
		fmt.tprintf(
			"UPDATE chat_messages SET created_at = clock_timestamp() - interval '1 hour' " +
			"WHERE room_id = %d; " +
			"UPDATE room_members SET joined_at = clock_timestamp() - interval '2 hours' " +
			"WHERE room_id = %d; " +
			"INSERT INTO room_members (room_id, user_id, joined_at) VALUES " +
			"(%d, %d, clock_timestamp() - interval '1 minute')",
			porch,
			porch,
			porch,
			serverMod,
		),
	)
	late := moderationTestPost(conn, porch, alice)
	moderationTestExec(
		conn,
		"date the late message after the join",
		fmt.tprintf("UPDATE chat_messages SET created_at = clock_timestamp() WHERE id = %d", late),
	)
	for message in ([]int{tombstone, earlyTombstone}) {
		room := message == tombstone ? hall : porch
		assert(
			moderationTestDelete(conn, chief, room, message).outcome == .Applied,
			"expected the admin's tombstone",
		)
	}

	Case :: struct {
		what:    string,
		actor:   int,
		room:    int,
		message: int,
		signed:  bool,
		outcome: common.MessageChangeOutcome,
	}
	missing := late + 1000
	cases := [?]Case {
		{"an admin", chief, hall, inHall, false, .Applied},
		{"an admin outside the room", outsideAdmin, hall, inHall, false, .Applied},
		{"an admin on another admin's", outsideAdmin, hall, chiefInHall, false, .Applied},
		{"an admin outside a From join room", outsideAdmin, porch, early, false, .Applied},
		{"a plain member", bob, hall, inHall, false, .NotModerator},
		{"the author without a signature", alice, hall, inHall, false, .NotModerator},

		{"the server permission", serverMod, hall, inHall, false, .Applied},
		{"the server permission in another room", serverMod, attic, inAttic, false, .Applied},
		{"the server permission, own message", serverMod, hall, modInHall, false, .Applied},
		{"the server permission outside", serverModOutside, hall, inHall, false, .NotMember},
		{"the server permission, no such room", serverMod, 999_999, inHall, false, .NotMember},
		{"the server permission, no such message", serverMod, hall, missing, false, .NotFound},
		{"a message of another room", serverMod, hall, inAttic, false, .NotFound},
		{"a tombstone", serverMod, hall, tombstone, false, .Deleted},
		{"a signature that is not the author's", serverMod, hall, inHall, true, .NotAuthor},

		{"the room permission", hallMod, hall, inHall, false, .Applied},
		{"the room permission elsewhere", hallMod, attic, inAttic, false, .NotModerator},
		{"the room permission outside", hallModOutside, hall, inHall, false, .NotMember},
		{"another room's role", atticMod, hall, inHall, false, .NotModerator},
		{"another room's role there", atticMod, attic, inAttic, false, .Applied},
		{"one of two roles", twoRoles, hall, inHall, false, .Applied},
		{"other room permissions", greeter, hall, inHall, false, .NotModerator},

		// Only messages of people who rank below the moderator (protocol 47): the roles were made
		// in the order server-mods, hall-mods, attic-mods, greeters, highest first.
		{"the server permission on an admin's", serverMod, hall, chiefInHall, false, .Outranked},
		{"the room permission on an admin's", hallMod, hall, chiefInHall, false, .Outranked},
		{"the same rank by one of two roles", serverMod, hall, peerInHall, false, .Outranked},
		{"a higher rank", hallMod, hall, modInHall, false, .Outranked},
		{"a lower rank, server permission", serverMod, hall, hallModInHall, false, .Applied},
		{"a lower rank, room permission", hallMod, hall, greeterInHall, false, .Applied},
		{"the rank without the permission", atticMod, hall, greeterInHall, false, .NotModerator},
		{"the room permission, own message", hallMod, hall, hallModInHall, false, .Applied},

		// Before the join a message reads as one that does not exist, whoever sent it and
		// whether it was deleted.
		{"a newcomer, a later message", serverMod, porch, late, false, .Applied},
		{"a newcomer, an older one", serverMod, porch, early, false, .NotFound},
		{"a newcomer, an admin's older one", serverMod, porch, chiefEarly, false, .NotFound},
		{"a newcomer, an older tombstone", serverMod, porch, earlyTombstone, false, .NotFound},

		{"the server permission, encrypted", serverMod, vault, sealed, false, .Applied},
		{"the room permission, encrypted", hallMod, vault, sealed, false, .Applied},
		{"an admin outside, encrypted", outsideAdmin, vault, sealed, false, .Applied},
		{"a plain member, encrypted", bob, vault, sealed, false, .NotModerator},
	}
	for c in cases {
		moderationTestExec(conn, "savepoint", "SAVEPOINT moderation_case")
		deleted := moderationTestDelete(conn, c.actor, c.room, c.message, c.signed)
		assert(
			deleted.outcome == c.outcome && !deleted.signed,
			fmt.tprintf("%s: expected %v, got %v", c.what, c.outcome, deleted),
		)
		gone := databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT COALESCE((SELECT deleted_by_user_id = %d AND delete_signature IS NULL " +
				"AND content = '' AND sealed IS NULL FROM chat_messages WHERE id = %d), " +
				"false)::text",
				c.actor,
				c.message,
			),
		)
		assert(
			(gone == "true") == (c.outcome == .Applied),
			fmt.tprintf("%s: expected the row to follow the outcome, got %s", c.what, gone),
		)
		moderationTestExec(conn, "roll back", "ROLLBACK TO SAVEPOINT moderation_case")
	}

	// The fragment alone, on columns as another statement would use it: exactly the admins and
	// the members who hold the permission.
	fragment := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT string_agg(u.id::text, ',' ORDER BY u.id) FROM users u CROSS JOIN rooms r " +
			"WHERE r.id = %d AND %su.id%sr.id%s",
			hall,
			DATABASE_MODERATES_ROOM_MESSAGES_OPEN_SQL,
			DATABASE_MODERATES_ROOM_MESSAGES_ROOM_SQL,
			DATABASE_MODERATES_ROOM_MESSAGES_CLOSE_SQL,
		),
	)
	assert(
		fragment ==
		fmt.tprintf(
			"%d,%d,%d,%d,%d,%d",
			chief,
			outsideAdmin,
			serverMod,
			hallMod,
			twoRoles,
			serverPeer,
		),
		fmt.tprintf("expected the hall's moderators, got %s", fragment),
	)

	// The permission taken away between two deletes, by each way it can go.
	again := moderationTestPost(conn, hall, alice)
	Loss :: struct {
		what:  string,
		actor: int,
		query: string,
	}
	losses := [?]Loss {
		{
			"the role's server permission",
			serverMod,
			fmt.tprintf("UPDATE server_roles SET permissions = 0 WHERE id = %d", serverMods),
		},
		{
			"the server role itself",
			serverMod,
			fmt.tprintf("DELETE FROM user_server_roles WHERE user_id = %d", serverMod),
		},
		{
			"the room's grant",
			hallMod,
			fmt.tprintf("DELETE FROM room_role_permissions WHERE role_id = %d", hallMods),
		},
	}
	for loss in losses {
		moderationTestExec(conn, "savepoint", "SAVEPOINT moderation_loss")
		moderationTestExec(conn, loss.what, loss.query)
		outcome := moderationTestDelete(conn, loss.actor, hall, again).outcome
		assert(
			outcome == .NotModerator,
			fmt.tprintf("without %s: expected a refusal, got %v", loss.what, outcome),
		)
		moderationTestExec(conn, "roll back", "ROLLBACK TO SAVEPOINT moderation_loss")
	}

	// D8: the message's file becomes a tombstone of the kind MessageDeleted, which blames
	// nobody, and the removal log names the moderator. Everyone who read the message hears.
	moderationTestExec(
		conn,
		"a file on the message",
		fmt.tprintf(
			"INSERT INTO attachments (blob_id, owner_user_id, room_id, encrypted, state, size, " +
			"received, sha256, chat_message_id, completed_at, bound_at, position, name, " +
			"media_type) VALUES (decode(repeat('d4', 16), 'hex'), %d, %d, false, 2, 5, 5, " +
			"decode(repeat('0b', 32), 'hex'), %d, now(), now(), 0, 'a.txt', 'text/plain'); " +
			"UPDATE chat_messages SET attachment_count = 1 WHERE id = %d",
			alice,
			hall,
			again,
			again,
		),
	)
	withFile := moderationTestDelete(conn, hallMod, hall, again)
	members := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT string_agg(user_id::text, ',' ORDER BY user_id) FROM room_members " +
			"WHERE room_id = %d",
			hall,
		),
	)
	assert(
		withFile.outcome == .Applied &&
		withFile.senderId == alice &&
		withFile.blobs == 1 &&
		withFile.readers == members,
		fmt.tprintf("expected the file removed and %s told, got %v", members, withFile),
	)
	file := databaseAdminTestValue(
		conn,
		"SELECT a.state || ':' || a.removal_kind || ':' || a.removed_by_user_id || ':' || " +
		"r.removed_by_user_id || ':' || r.reason FROM attachments a " +
		"JOIN attachment_removals r ON r.blob_id = a.blob_id",
	)
	assert(
		file ==
		fmt.tprintf(
			"3:%d:%d:%d:%s",
			int(common.AttachmentRemovalKind.MessageDeleted),
			hallMod,
			hallMod,
			DATABASE_MESSAGE_DELETED_REMOVAL_REASON,
		),
		fmt.tprintf("expected the moderator in the removal log, got %s", file),
	)
}

// ManageMessages in rooms' grants: for roles only, and granted only by who holds it. What the
// grants statement and a new room answer as the requester's own set follows the server
// permission.
@(test)
testManageMessagesGrantsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "manage_messages_grants")
	room := moderationTestRoom(conn, "grants-room")
	helpers := moderationTestRole(conn, "grants-helpers")
	editors := moderationTestRole(conn, "grants-editors")
	builders := moderationTestRole(conn, "grants-builders", {.ManageRooms})
	serverMods := moderationTestRole(conn, "grants-mods", {.ManageMessages})
	moderationTestGrant(conn, room, editors, {.EditRoom})
	admin := moderationTestUser(conn, "grants-admin")
	databaseAdminTestGrant(conn, admin)
	editor := moderationTestUser(conn, "grants-editor", {editors}, {room})
	builder := moderationTestUser(conn, "grants-builder", {builders}, {room})
	editorMod := moderationTestUser(conn, "grants-editor-mod", {editors, serverMods}, {room})
	builderMod := moderationTestUser(conn, "grants-builder-mod", {builders, serverMods}, {room})

	everyone := common.ROOM_PERMISSIONS_DEFAULT
	stored := proc(conn: pg.Conn, room: int) -> string {
		return databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT (SELECT everyone_permissions FROM rooms WHERE id = %d) || '/' || " +
				"(SELECT string_agg(permissions::text, ',' ORDER BY role_id) " +
				"FROM room_role_permissions WHERE room_id = %d)",
				room,
				room,
			),
		)
	}

	// Never for everyone, not even from an admin, and nothing else of the request applies.
	for actor in ([]int{admin, editorMod}) {
		outcome, _ := moderationTestSetGrants(
			conn,
			actor,
			room,
			everyone + {.ManageMessages},
			{{editors, {.EditRoom}}, {helpers, {.EditRoom}}},
		)
		assert(
			outcome == .NotForEveryone,
			fmt.tprintf("expected no Manage messages for everyone, got %v", outcome),
		)
	}
	assert(
		stored(conn, room) == "115/8",
		fmt.tprintf("expected the refused grants to change nothing, got %s", stored(conn, room)),
	)

	// Granted only by who holds it: EditRoom and ManageRooms alone do not give it.
	grants := []common.RoomRoleGrant{{editors, {.EditRoom}}, {helpers, {.ManageMessages}}}
	for actor in ([]int{editor, builder}) {
		outcome, _ := moderationTestSetGrants(conn, actor, room, everyone, grants)
		assert(
			outcome == .NotGrantable,
			fmt.tprintf("expected Manage messages not grantable, got %v", outcome),
		)
	}
	outcome, mine := moderationTestSetGrants(conn, editorMod, room, everyone, grants)
	assert(
		outcome == .Applied && mine == everyone + {.EditRoom, .ManageMessages},
		fmt.tprintf("expected a holder to grant it and keep its own, got %v %v", outcome, mine),
	)
	assert(
		stored(conn, room) == "115/128,8",
		fmt.tprintf("expected the helpers' grant stored, got %s", stored(conn, room)),
	)
	// An editor without it changes other grants around it, but cannot take it away.
	outcome, _ = moderationTestSetGrants(
		conn,
		editor,
		room,
		everyone,
		{{editors, {.EditRoom}}, {helpers, {.EditRoom, .ManageMessages}}},
	)
	assert(outcome == .Applied, fmt.tprintf("expected other grants to change, got %v", outcome))
	outcome, _ = moderationTestSetGrants(conn, editor, room, everyone, {{editors, {.EditRoom}}})
	assert(
		outcome == .NotGrantable,
		fmt.tprintf("expected the grant kept from an editor without it, got %v", outcome),
	)

	// Written into the everyone grant with SQL it gives nobody anything, the page does not see
	// it, and the next save drops it, also one by an editor who may not grant it.
	outcome, _ = moderationTestSetGrants(conn, admin, room, everyone, {{editors, {.EditRoom}}})
	assert(outcome == .Applied, fmt.tprintf("expected the helpers' grant gone, got %v", outcome))
	plain := moderationTestUser(conn, "grants-plain", {}, {room})
	message := moderationTestPost(conn, room, builder)
	moderationTestExec(
		conn,
		"write Manage messages into the everyone grant",
		fmt.tprintf(
			"UPDATE rooms SET everyone_permissions = everyone_permissions | 128 WHERE id = %d",
			room,
		),
	)
	deleted := moderationTestDelete(conn, plain, room, message)
	assert(
		deleted.outcome == .NotModerator,
		fmt.tprintf("expected no moderation from the everyone grant, got %v", deleted),
	)
	listed := moderationTestFetchEveryone(conn, editor, room)
	assert(
		listed == everyone,
		fmt.tprintf("expected the page to get what counts, got %v", listed),
	)
	outcome, mine = moderationTestSetGrants(conn, editor, room, listed, {{editors, {.EditRoom}}})
	assert(
		outcome == .Applied && mine == everyone + {.EditRoom},
		fmt.tprintf("expected the save to go through, got %v %v", outcome, mine),
	)
	assert(
		stored(conn, room) == "115/8",
		fmt.tprintf("expected the save to drop the bit, got %s", stored(conn, room)),
	)

	// A new room's creator hears of it at once.
	creators := [?]struct {
		user:  int,
		holds: bool,
	}{{builder, false}, {builderMod, true}}
	for creator in creators {
		request := common.DatabaseCreateRoomRequest {
			creatorUserId     = creator.user,
			name              = fmt.aprintf("made-by-%d", creator.user),
			description       = strings.clone(""),
			roomType          = .ChatAndVoice,
			access            = .MemberInvite,
			historyVisibility = .Full,
			creatorJoins      = true,
		}
		defer IPC__database_query_request_deinit(request)
		response := databaseExecuteRequest(conn, request)
		defer IPC__database_query_response_deinit(response)
		made, ok := response.result.(common.DatabaseRoomMutationResult)
		assert(
			response.success &&
			ok &&
			made.changed &&
			(.ManageMessages in made.room.myPermissions) == creator.holds,
			fmt.tprintf("expected the creator's own set, got %v", made.room.myPermissions),
		)
	}
}
