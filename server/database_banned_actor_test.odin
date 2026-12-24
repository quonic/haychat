package server

import "../common"
import "core:fmt"
import "core:os"
import "core:testing"
import "pg"

// Requests of an account that was banned while they waited in the database queue (#113), against
// a migrated schema of its own (HAYCHAT_DATABASE_SQL_TEST=1): every statement that asks what its
// requester may do, once as they were a moment before the ban, when it goes through, and once
// right after it, when it must do and tell nothing. A new action with a permission, a rank or a
// room membership to check belongs in bannedActorTestRows.

@(private = "file")
BannedActorTestKind :: enum {
	Admin,
	Moderator, // Every permission a role can hold, the highest rank below admin
	Member, // No role; a member of the rooms
}

@(private = "file")
BannedActorTestAccount :: struct {
	userID:     int,
	privateKey: common.IdentityPrivateKeyBytes,
	publicKey:  common.IdentityPublicKeyBytes,
}

@(private = "file")
BannedActorTestWorld :: struct {
	serverKey:      common.IdentityPublicKeyBytes,
	actors:         [BannedActorTestKind]BannedActorTestAccount,
	messages:       [BannedActorTestKind]int, // One of each actor's own, in the room
	messageIDs:     [BannedActorTestKind]common.ClientMessageID,
	// Without roles: in the room, in none, banned already.
	regular:        BannedActorTestAccount,
	stranger:       int,
	banned:         int,
	helpers, aides: int, // Roles below the moderator's; regular holds helpers
	room:           int, // Member invite
	vault:          int, // Encrypted, Member invite; the actors are members and managers
	vaultVersion:   int,
	vaultHash:      common.RoomLogHash,
	regularMessage: int, // regular's message in the room
	regularID:      common.ClientMessageID,
	blob:           common.AttachmentBlobID, // regular's file, uploaded to the room
	invite:         int, // The admin's
	ownInvite:      int, // The moderator's
	orphanInvite:   int, // Of an account that is gone
	application:    int, // A pending sign-up request
	// regular's direct message to each actor, and a report about another message of regular's in
	// the room (#267).
	directs:        [BannedActorTestKind]int,
	directIDs:      [BannedActorTestKind]common.ClientMessageID,
	report:         int,
}

@(private = "file")
BannedActorTestRow :: struct {
	what:    string,
	kinds:   bit_set[BannedActorTestKind],
	request: common.DatabaseQueryRequest,
	// Changes nothing, so only the answers tell a permitted request from a refused one.
	reads:   bool,
}

@(private = "file")
bannedActorTestAccount :: proc(
	conn: pg.Conn,
	nickname: string,
	roles: ..int,
) -> (
	account: BannedActorTestAccount,
) {
	ok: bool
	account.privateKey, account.publicKey, ok = common.generateIdentityKeyPair()
	assert(ok, "expected test identity key generation to succeed")
	account.userID = databaseHierarchyTestUser(conn, nickname, ..roles)
	keyHex := common.encodeBytesToHex(account.publicKey[:])
	defer delete(keyHex)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET public_key = decode('%s', 'hex') WHERE id = %d",
			keyHex,
			account.userID,
		),
	)
	return
}

// The vault's next log entry, signed by actor, in the temp allocator.
@(private = "file")
bannedActorTestLogEntry :: proc(
	w: ^BannedActorTestWorld,
	action: common.RoomLogAction,
	actor, target: BannedActorTestAccount,
) -> []u8 {
	entry := common.RoomLogEntry {
		roomID            = w.vault,
		version           = w.vaultVersion + 1,
		prevHash          = w.vaultHash,
		action            = action,
		actorUserID       = actor.userID,
		targetUserID      = target.userID,
		targetIdentityKey = target.publicKey,
		createdAt         = 1_731_600_000,
	}
	managers: [len(BannedActorTestKind)]common.RoomLogManager
	if action == .Create {
		for account, kind in w.actors {
			managers[int(kind)] = {account.userID, account.publicKey}
		}
		entry.settings = {
			access            = .MemberInvite,
			historyVisibility = .FromJoin,
			creatorJoins      = true,
			managers          = managers[:],
		}
	}
	assert(
		common.signRoomLogEntry(&entry, w.serverKey, actor.privateKey) == .None,
		"expected the test entry to sign",
	)
	buffer: [common.ROOM_LOG_ENTRY_MAX_BYTES]u8
	n, err := common.encodeRoomLogEntry(entry, buffer[:])
	assert(err == .None, fmt.tprintf("expected the test entry to encode, got %v", err))
	data := make([]u8, n, context.temp_allocator)
	copy(data, buffer[:n])
	return data
}

// Runs a request of the setup and returns its answer, which the caller frees.
@(private = "file")
bannedActorTestRun :: proc(
	conn: pg.Conn,
	what: string,
	request: common.DatabaseQueryRequest,
) -> common.DatabaseQueryResponse {
	response := databaseExecuteRequest(conn, request)
	assert(response.success, fmt.tprintf("%s: expected it to run: %s", what, response.message))
	return response
}

@(private = "file")
bannedActorTestPost :: proc(
	conn: pg.Conn,
	room, sender: int,
) -> (
	messageID: int,
	clientMessageID: common.ClientMessageID,
) {
	request := databaseTestPlainRoomPost(room, sender, "before the ban")
	response := bannedActorTestRun(conn, "a message", request)
	defer IPC__database_query_response_deinit(response)
	posted := response.result.(common.DatabasePostRoomChatMessageResult)
	return posted.storedMessage.id, request.clientMessageId
}

@(private = "file")
bannedActorTestAppend :: proc(
	conn: pg.Conn,
	w: ^BannedActorTestWorld,
	action: common.RoomLogAction,
	target: BannedActorTestAccount,
) {
	entry := bannedActorTestLogEntry(w, action, w.actors[.Admin], target)
	response := bannedActorTestRun(
		conn,
		"a log entry",
		common.DatabaseAppendRoomLogRequest {
			actorUserId = w.actors[.Admin].userID,
			roomId = w.vault,
			entry = entry,
			serverIdentityPublicKey = w.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result := response.result.(common.DatabaseAppendRoomLogResult)
	assert(result.outcome == .Applied, fmt.tprintf("expected the %v, got %v", action, result))
	w.vaultVersion += 1
	w.vaultHash = common.hashRoomLogEntry(entry)
}

@(private = "file")
bannedActorTestWorld :: proc(conn: pg.Conn) -> (w: BannedActorTestWorld) {
	_, serverKey, keyOK := common.generateIdentityKeyPair()
	assert(keyOK, "expected the server's test key")
	w.serverKey = serverKey

	mods := databaseHierarchyTestRole(conn, "ban-mods", common.SERVER_PERMISSIONS_ASSIGNABLE)
	w.helpers = databaseHierarchyTestRole(conn, "ban-helpers", {.KickMembers})
	w.aides = databaseHierarchyTestRole(conn, "ban-aides")
	adminRole := databaseRoleTestAdminRoleID(conn)
	// Another admin, so that none of the actions meets the last admin's guard.
	databaseHierarchyTestUser(conn, "ban-other-admin", adminRole)
	w.actors = {
		.Admin     = bannedActorTestAccount(conn, "ban-admin", adminRole),
		.Moderator = bannedActorTestAccount(conn, "ban-mod", mods),
		.Member    = bannedActorTestAccount(conn, "ban-member"),
	}
	w.regular = bannedActorTestAccount(conn, "ban-regular", w.helpers)
	w.stranger = databaseHierarchyTestUser(conn, "ban-stranger")
	w.banned = databaseHierarchyTestUser(conn, "ban-banned")

	w.room = databaseHierarchyTestID(
		conn,
		"INSERT INTO rooms (name, access) VALUES ('ban-room', 2) RETURNING id::text",
	)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET banned_at = now(), ban_reason = 'before' WHERE id = %d; " +
			"INSERT INTO room_members (room_id, user_id, joined_at) " +
			"SELECT %d, u.id, now() - interval '1 day' FROM users u WHERE u.id IN (%d, %d, %d, %d)",
			w.banned,
			w.room,
			w.actors[.Admin].userID,
			w.actors[.Moderator].userID,
			w.actors[.Member].userID,
			w.regular.userID,
		),
	)
	for account, kind in w.actors {
		w.messages[kind], w.messageIDs[kind] = bannedActorTestPost(conn, w.room, account.userID)
	}
	w.regularMessage, w.regularID = bannedActorTestPost(conn, w.room, w.regular.userID)

	assert(common.generateRandomBytes(w.blob[:]), "expected a random blob ID")
	for action in ([?]common.DatabaseAttachmentAction{.Begin, .Finish}) {
		begun := bannedActorTestRun(
			conn,
			"the file",
			common.DatabaseAttachmentRequest {
				action = action,
				userId = w.regular.userID,
				blobId = w.blob,
				roomId = w.room,
				size = 100,
				sha256 = {0 = 1},
				maxBytes = 1_000_000,
			},
		)
		defer IPC__database_query_response_deinit(begun)
		assert(
			begun.result.(common.DatabaseAttachmentResult).outcome == .Applied,
			fmt.tprintf("expected the file's %v to go through", action),
		)
	}

	created := bannedActorTestRun(
		conn,
		"the encrypted room",
		common.DatabaseCreateRoomRequest {
			creatorUserId = w.actors[.Admin].userID,
			name = "ban-vault",
			roomType = .ChatAndVoice,
			access = .MemberInvite,
			historyVisibility = .FromJoin,
			creatorJoins = true,
			encrypted = true,
		},
	)
	defer IPC__database_query_response_deinit(created)
	w.vault = created.result.(common.DatabaseRoomMutationResult).room.id
	bannedActorTestAppend(conn, &w, .Create, w.actors[.Admin])
	bannedActorTestAppend(conn, &w, .Add, w.actors[.Moderator])
	bannedActorTestAppend(conn, &w, .Add, w.actors[.Member])

	invite :: proc(conn: pg.Conn, code: int, creator: string) -> int {
		return databaseHierarchyTestID(
			conn,
			fmt.tprintf(
				"INSERT INTO invites (code_hash, created_by_user_id) " +
				"VALUES (decode(repeat('%02x', 32), 'hex'), %s) RETURNING id::text",
				code,
				creator,
			),
		)
	}
	w.invite = invite(conn, 10, fmt.tprintf("%d", w.actors[.Admin].userID))
	w.ownInvite = invite(conn, 11, fmt.tprintf("%d", w.actors[.Moderator].userID))
	w.orphanInvite = invite(conn, 12, "NULL")
	w.application = databaseHierarchyTestID(
		conn,
		fmt.tprintf(
			"INSERT INTO registration_requests (public_key, nickname, reason, invite_id) " +
			"VALUES (decode(repeat('0b', 32), 'hex'), 'ban-applicant', 'hello', %d) " +
			"RETURNING id::text",
			w.invite,
		),
	)

	for account, kind in w.actors {
		request := common.DatabasePostDirectMessageRequest {
			senderId                = w.regular.userID,
			recipientId             = account.userID,
			content                 = "before the ban",
			clientMessageId         = databaseTestClientMessageID(),
			signature               = DATABASE_TEST_SIGNATURE,
			serverIdentityPublicKey = w.serverKey,
			senderIdentityPublicKey = w.regular.publicKey,
		}
		response := bannedActorTestRun(conn, "a direct message", request)
		defer IPC__database_query_response_deinit(response)
		posted := response.result.(common.DatabasePostDirectMessageResult)
		assert(posted.outcome == .Stored, fmt.tprintf("expected it stored, got %v", posted.outcome))
		w.directs[kind], w.directIDs[kind] = posted.storedMessage.id, request.clientMessageId
	}
	reported, reportedID := bannedActorTestPost(conn, w.room, w.regular.userID)
	filed := bannedActorTestRun(
		conn,
		"a report",
		bannedActorTestReport(&w, .Member, .Room, w.room, reported, reportedID),
	)
	defer IPC__database_query_response_deinit(filed)
	w.report = filed.result.(common.DatabaseReportMessageResult).reportId
	assert(w.report > 0, "expected the world's report filed")
	return
}

// kind's report of a plaintext message, whose text and signature the server has itself.
@(private = "file")
bannedActorTestReport :: proc(
	w: ^BannedActorTestWorld,
	reporter: BannedActorTestKind,
	kind: common.MessageEditsKind,
	conversation, message: int,
	id: common.ClientMessageID,
) -> common.DatabaseReportMessageRequest {
	return {
		reporterId = w.actors[reporter].userID,
		kind = kind,
		conversationId = conversation,
		messageId = message,
		originalClientMessageId = id,
		clientMessageId = id,
		serverIdentityPublicKey = w.serverKey,
	}
}

// Every request that asks what its account may do, from the actor of kind.
@(private = "file")
bannedActorTestRows :: proc(
	w: ^BannedActorTestWorld,
	kind: BannedActorTestKind,
) -> []BannedActorTestRow {
	ADMIN :: bit_set[BannedActorTestKind]{.Admin}
	ROLES :: bit_set[BannedActorTestKind]{.Admin, .Moderator}
	EVERYONE :: bit_set[BannedActorTestKind]{.Admin, .Moderator, .Member}
	actor := w.actors[kind]
	id := actor.userID
	regular := w.regular.userID
	roleIDs :: proc(ids: ..int) -> [dynamic]int {
		list := make([dynamic]int, 0, len(ids), context.temp_allocator)
		append(&list, ..ids)
		return list
	}
	grants := make([dynamic]common.RoomRoleGrant, 0, 1, context.temp_allocator)
	append(&grants, common.RoomRoleGrant{roleId = w.aides, permissions = {.SendMessages}})
	newBlob := w.blob
	newBlob[0] ~= 0xff
	settings := common.VIDEO_SETTINGS_DEFAULT
	settings.maxStreamsPerRoom = 3

	User :: common.DatabaseAdminUserRequest
	Role :: common.DatabaseRoleRequest
	Member :: common.DatabaseRoomMemberActionRequest
	Change :: common.DatabaseMessageChangeRequest
	rows := make([dynamic]BannedActorTestRow, context.temp_allocator)
	add :: proc(
		rows: ^[dynamic]BannedActorTestRow,
		what: string,
		kinds: bit_set[BannedActorTestKind],
		request: common.DatabaseQueryRequest,
		reads := false,
	) {
		append(rows, BannedActorTestRow{what, kinds, request, reads})
	}

	// Accounts.
	add(&rows, "make an admin", ADMIN,
		User{action = .SetRole, actorUserId = id, targetUserId = regular, isAdmin = true})
	add(&rows, "rename", ROLES,
		User{action = .Rename, actorUserId = id, targetUserId = regular, nickname = "ban-new",
			locked = true})
	add(&rows, "kick", ROLES,
		User{action = .Kick, actorUserId = id, targetUserId = regular, reason = "spam"})
	add(&rows, "ban", ROLES,
		User{action = .Ban, actorUserId = id, targetUserId = regular, banned = true,
			reason = "spam", serverIdentityPublicKey = w.serverKey})
	add(&rows, "unban", ROLES, User{action = .Ban, actorUserId = id, targetUserId = w.banned})
	add(&rows, "unban oneself", {},
		User{action = .Ban, actorUserId = id, targetUserId = id})
	add(&rows, "restrict", ADMIN,
		User{action = .SetRestricted, actorUserId = id, targetUserId = regular, restricted = true})

	// Roles.
	add(&rows, "create a role", ROLES,
		Role{action = .Save, actorUserId = id, name = "ban-fresh", permissions = {.KickMembers}})
	add(&rows, "edit a role", ROLES,
		Role{action = .Save, actorUserId = id, roleId = w.helpers, name = "ban-helpers",
			permissions = {.KickMembers, .RenameMembers}})
	add(&rows, "delete a role", ROLES,
		Role{action = .Delete, actorUserId = id, roleId = w.helpers})
	add(&rows, "move a role", ROLES,
		Role{action = .Move, actorUserId = id, roleId = w.helpers, belowRoleId = w.aides})
	add(&rows, "give a role", ROLES,
		Role{action = .SetUserRoles, actorUserId = id, targetUserId = regular,
			roleIds = roleIDs(w.helpers, w.aides)})

	// What admins and holders of Ban people read.
	add(&rows, "the moderation log", ADMIN,
		common.DatabaseModerationRequest{action = .Log, actorUserId = id, limit = 50}, true)
	add(&rows, "the bans", ROLES,
		common.DatabaseModerationRequest{action = .Bans, actorUserId = id, limit = 50}, true)

	// Registration.
	add(&rows, "the registration mode", ADMIN,
		common.DatabaseRegistrationModeRequest{actorUserId = id, mode = .InviteOnly})
	add(&rows, "create an invite", ROLES,
		common.DatabaseInviteRequest{action = .Create, actorUserId = id, codeHash = {0 = 13},
			expiresInSeconds = 3600, maxUses = 1})
	add(&rows, "list the invites", ROLES,
		common.DatabaseInviteRequest{action = .List, actorUserId = id}, true)
	add(&rows, "revoke an invite", ADMIN,
		common.DatabaseInviteRequest{action = .Revoke, actorUserId = id, inviteId = w.invite})
	add(&rows, "revoke the moderator's invite", ROLES,
		common.DatabaseInviteRequest{action = .Revoke, actorUserId = id, inviteId = w.ownInvite})
	add(&rows, "revoke an invite of nobody", ADMIN,
		common.DatabaseInviteRequest{action = .Revoke, actorUserId = id,
			inviteId = w.orphanInvite})
	add(&rows, "list the sign-up requests", ROLES,
		common.DatabaseRegistrationRequestsRequest{action = .List, actorUserId = id}, true)
	add(&rows, "approve a sign-up request", ROLES,
		common.DatabaseRegistrationRequestsRequest{action = .Decide, actorUserId = id,
			requestId = w.application, approve = true})

	// Rooms, their grants and their members.
	add(&rows, "create a room", ROLES,
		common.DatabaseCreateRoomRequest{creatorUserId = id, name = "ban-new-room",
			roomType = .ChatAndVoice, access = .AdminInvite, historyVisibility = .FromJoin,
			creatorJoins = true})
	add(&rows, "edit a room", ROLES,
		common.DatabaseEditRoomRequest{actorUserId = id, roomId = w.room, name = "ban-renamed",
			roomType = .ChatAndVoice, access = .MemberInvite})
	add(&rows, "delete a room", ROLES,
		common.DatabaseDeleteRoomRequest{actorUserId = id, roomId = w.room})
	add(&rows, "read a room's grants", ROLES,
		common.DatabaseRoomPermissionsRequest{action = .Fetch, actorUserId = id, roomId = w.room},
		true)
	add(&rows, "change a room's grants", ROLES,
		common.DatabaseRoomPermissionsRequest{action = .Set, actorUserId = id, roomId = w.room,
			everyone = {.SendMessages}, roles = grants})
	add(&rows, "list every room", ROLES,
		common.DatabaseAdminRoomListRequest{actorUserId = id}, true)
	add(&rows, "add a member", EVERYONE,
		Member{action = .Add, actorUserId = id, roomId = w.room, targetUserId = w.stranger})
	add(&rows, "remove a member", ROLES,
		Member{action = .Remove, actorUserId = id, roomId = w.room, targetUserId = regular})
	add(&rows, "leave a room", EVERYONE,
		Member{action = .Leave, actorUserId = id, roomId = w.room, targetUserId = id})
	add(&rows, "read a room's members", EVERYONE,
		Member{action = .Fetch, actorUserId = id, roomId = w.room}, true)

	// The encrypted room's member list.
	add(&rows, "add to the log", EVERYONE,
		common.DatabaseAppendRoomLogRequest{actorUserId = id, roomId = w.vault,
			entry = bannedActorTestLogEntry(w, .Add, actor, w.regular),
			serverIdentityPublicKey = w.serverKey})
	add(&rows, "remove from the log as the server", ROLES,
		Member{action = .Remove, actorUserId = id, roomId = w.vault,
			targetUserId = w.actors[kind == .Member ? .Moderator : .Member].userID,
			serverIdentityPublicKey = w.serverKey})
	add(&rows, "the status of the log", ADMIN,
		common.DatabaseRoomLogRepairRequest{action = .Status, actorUserId = id, roomId = w.vault,
			serverIdentityPublicKey = w.serverKey}, true)

	// Messages and files.
	add(&rows, "send a message", EVERYONE, databaseTestPlainRoomPost(w.room, id, "queued"))
	add(&rows, "edit a message", EVERYONE,
		Change{action = .EditRoom, actorUserId = id, roomId = w.room, messageId = w.messages[kind],
			originalClientMessageId = w.messageIDs[kind],
			clientMessageId = databaseTestClientMessageID(), content = "edited",
			signature = DATABASE_TEST_SIGNATURE})
	add(&rows, "delete another's message", ROLES,
		Change{action = .DeleteRoom, actorUserId = id, roomId = w.room,
			messageId = w.regularMessage, originalClientMessageId = w.regularID,
			moderation = true})
	add(&rows, "report a room's message", EVERYONE,
		bannedActorTestReport(w, kind, .Room, w.room, w.regularMessage, w.regularID))
	add(&rows, "report a direct message", EVERYONE,
		bannedActorTestReport(w, kind, .Direct, regular, w.directs[kind], w.directIDs[kind]))
	add(&rows, "list the reports", ROLES,
		common.DatabaseListMessageReportsRequest{actorUserId = id}, true)
	add(&rows, "count the reports", ROLES,
		common.DatabaseListMessageReportsRequest{actorUserId = id, countOnly = true}, true)
	add(&rows, "close a report", ROLES,
		common.DatabaseCloseMessageReportRequest{actorUserId = id, reportId = w.report})
	add(&rows, "begin an upload", EVERYONE,
		common.DatabaseAttachmentRequest{action = .Begin, userId = id, blobId = newBlob,
			roomId = w.room, size = 100, maxBytes = 1_000_000})
	add(&rows, "remove a file", ADMIN,
		common.DatabaseAttachmentRequest{action = .Remove, userId = id, blobId = w.blob})
	add(&rows, "the storage use", ADMIN,
		common.DatabaseAttachmentRequest{action = .Usage, userId = id}, true)
	add(&rows, "the removed files", ADMIN,
		common.DatabaseAttachmentRequest{action = .Removals, userId = id, limit = 50}, true)
	add(&rows, "the video settings", ADMIN,
		common.DatabaseVideoSettingsRequest{set = true, actorUserId = id, settings = settings})
	return rows[:]
}

// Every row of every table of the schema, but the sequences.
@(private = "file")
bannedActorTestFingerprint :: proc(conn: pg.Conn) -> string {
	return databaseAdminTestValue(
		conn,
		"SELECT md5(string_agg(table_name || md5(query_to_xml(format(" +
		"'SELECT * FROM %I t ORDER BY t::text', table_name), true, false, '')::text), ',' " +
		"ORDER BY table_name)) FROM information_schema.tables " +
		"WHERE table_schema = current_schema()",
	)
}

@(test)
testBannedActorsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "banned_actor")
	w := bannedActorTestWorld(conn)

	// Runs one request; the answer as text, without what is random or the time.
	run :: proc(conn: pg.Conn, row: BannedActorTestRow) -> (answer: string, changed: bool) {
		before := bannedActorTestFingerprint(conn)
		response := databaseExecuteRequest(conn, row.request)
		defer IPC__database_query_response_deinit(response)
		assert(
			response.success,
			fmt.tprintf("%s: expected it to run: %s", row.what, response.message),
		)
		return fmt.tprintf("%v", response.result), bannedActorTestFingerprint(conn) != before
	}
	for actor, kind in w.actors {
		for row in bannedActorTestRows(&w, kind) {
			what := fmt.tprintf("%v: %s", kind, row.what)
			databaseHierarchyTestExec(conn, "SAVEPOINT banned_row")
			permitted, changed := run(conn, row)
			allowed := kind in row.kinds
			assert(
				changed == (allowed && !row.reads),
				fmt.tprintf("%s: changed %v before the ban: %s", what, changed, permitted),
			)
			databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT banned_row")
			databaseHierarchyTestExec(
				conn,
				fmt.tprintf("UPDATE users SET banned_at = now() WHERE id = %d", actor.userID),
			)
			refused, changedAfter := run(conn, row)
			assert(!changedAfter, fmt.tprintf("%s: a banned account's: %s", what, refused))
			assert(
				!allowed || refused != permitted,
				fmt.tprintf("%s: a banned account was answered: %s", what, refused),
			)
			databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT banned_row")
		}
		free_all(context.temp_allocator)
	}
}

// The other side of the same fragments: what an account holds as a target is what its roles
// say, banned or not. The router keeps it for changes made in SQL, and an unban announces it.
@(test)
testBannedTargetsKeepTheirRolesAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "banned_target")
	PERMISSIONS :: common.ServerPermissions{.KickMembers, .ManageRooms}
	keepers := databaseHierarchyTestRole(conn, "ban-keepers", PERMISSIONS)
	helpers := databaseHierarchyTestRole(conn, "ban-helpers", {.BanMembers})
	admin := databaseHierarchyTestUser(conn, "ban-admin", databaseRoleTestAdminRoleID(conn))
	keeper := databaseHierarchyTestUser(conn, "ban-keeper", keepers)
	helper := databaseHierarchyTestUser(conn, "ban-helper", helpers)

	held :: proc(conn: pg.Conn, userID: int) -> common.ServerPermissions {
		response := databaseExecuteRequest(conn, common.DatabaseKnownAccountsRequest{})
		defer IPC__database_query_response_deinit(response)
		assert(response.success, fmt.tprintf("expected the accounts: %s", response.message))
		for account in response.result.(common.DatabaseKnownAccountsResult).accounts {
			if account.userId == userID {
				return account.permissions
			}
		}
		assert(false, fmt.tprintf("expected account %d", userID))
		return {}
	}
	ban := common.DatabaseAdminUserRequest {
		action       = .Ban,
		actorUserId  = admin,
		targetUserId = keeper,
		banned       = true,
	}
	assert(held(conn, keeper) == PERMISSIONS, "expected the role's permissions")
	banned := databaseAdminTestExpect(conn, ban, .Applied, "the ban")
	assert(
		banned.permissions == PERMISSIONS && held(conn, keeper) == PERMISSIONS,
		fmt.tprintf("expected a banned account reported with its roles, got %v", banned),
	)
	// Its rank still protects it from someone below.
	unban := ban
	unban.banned = false
	unban.actorUserId = helper
	databaseAdminTestExpect(conn, unban, .Outranked, "the unban by someone below")
	unban.actorUserId = admin
	unbanned := databaseAdminTestExpect(conn, unban, .Applied, "the unban")
	assert(
		unbanned.permissions == PERMISSIONS,
		fmt.tprintf("expected the unban to report the permissions, got %v", unbanned),
	)
}
