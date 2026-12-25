package server

import "../common"
import "core:crypto/mlkem"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// Requests of an account that was banned while they waited in the database queue (#113), against
// a migrated schema of its own (HAYCHAT_DATABASE_SQL_TEST=1): every statement that acts for an
// account, once as they were a moment before the ban, when it goes through, and once right after
// it, when it must do and tell nothing. A new action belongs in bannedActorTestRows, also one that
// asks for no permission, such as a direct message.

@(private = "file")
BannedActorTestKind :: enum {
	Admin,
	Moderator, // Every permission a role can hold, the highest rank below admin
	Member, // No role; a member of the rooms
}

@(private = "file")
EVERYONE :: bit_set[BannedActorTestKind]{.Admin, .Moderator, .Member}

@(private = "file")
BannedActorTestAccount :: struct {
	userID:     int,
	privateKey: common.IdentityPrivateKeyBytes,
	publicKey:  common.IdentityPublicKeyBytes,
	// Published, so that what is sealed to them is stored. The parsed ML-KEM key does not last as
	// long as the world (bannedActorTestKEMKey).
	encryption: common.EncryptionPublicKeyBytes,
	kem:        common.KEMPublicKeyBytes,
	keyID:      common.EncryptionKeyID,
}

@(private = "file")
BannedActorTestMessage :: struct {
	id:              int,
	clientMessageID: common.ClientMessageID,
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
	// Encrypted, Member invite, Full history; the actors are members and managers.
	vault:          int,
	vaultVersion:   int,
	vaultHash:      common.RoomLogHash,
	// Of the vault, one per actor: a chain that the next actor sent to this one alone.
	envelopes:      [BannedActorTestKind]int,
	// Between each actor and regular: the actor's own, plaintext and sealed, and regular's answer.
	directs:        [BannedActorTestKind]BannedActorTestMessage,
	sealedDirects:  [BannedActorTestKind]BannedActorTestMessage,
	answers:        [BannedActorTestKind]BannedActorTestMessage,
	regularMessage: int, // regular's message in the room
	regularID:      common.ClientMessageID,
	blob:           common.AttachmentBlobID, // regular's file, uploaded to the room
	invite:         int, // The admin's
	ownInvite:      int, // The moderator's
	orphanInvite:   int, // Of an account that is gone
	application:    int, // A pending sign-up request
	report:         int, // About another message of regular's in the room (#267)
}

@(private = "file")
BannedActorTestRow :: struct {
	what:    string,
	kinds:   bit_set[BannedActorTestKind],
	request: common.DatabaseQueryRequest,
	// Changes nothing, so only the answers tell a permitted request from a refused one.
	reads:   bool,
	// Part of the refused answer, for the requests that ask for no permission: which of the
	// refusals that clients know it is.
	refusal: string,
	// A request about regular, as the other side of a direct message or the author of a reported
	// one: a ban of that account changes nothing.
	peer:    bool,
}

@(private = "file")
bannedActorTestNext :: proc(kind: BannedActorTestKind) -> BannedActorTestKind {
	return BannedActorTestKind((int(kind) + 1) % len(BannedActorTestKind))
}

@(private = "file")
bannedActorTestKEMKey :: proc(account: BannedActorTestAccount) -> ^mlkem.Encapsulation_Key {
	bytes := account.kem
	key := new(mlkem.Encapsulation_Key, context.temp_allocator)
	assert(mlkem.encapsulation_key_set_bytes(key, .ML_KEM_768, bytes[:]), "expected an ML-KEM key")
	return key
}

// A direct message sealed by sender to recipient, in the temp allocator.
@(private = "file")
bannedActorTestSeal :: proc(
	w: ^BannedActorTestWorld,
	sender, recipient: BannedActorTestAccount,
	clientMessageID: common.ClientMessageID,
) -> []u8 {
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealDirectMessage(
		common.DirectMessageAADFields {
			serverIdentityPublicKey = w.serverKey,
			senderUserID = sender.userID,
			recipientUserID = recipient.userID,
			senderIdentityPublicKey = sender.publicKey,
			recipientIdentityPublicKey = recipient.publicKey,
			clientMessageID = clientMessageID,
		},
		"sealed",
		{
			{sender.userID, sender.encryption, bannedActorTestKEMKey(sender)},
			{recipient.userID, recipient.encryption, bannedActorTestKEMKey(recipient)},
		},
		serverTestSigningKey(sender.privateKey),
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the test message to seal, got %v", err))
	return buffer[:n]
}

@(private = "file")
bannedActorTestDirect :: proc(
	w: ^BannedActorTestWorld,
	sender, recipient: BannedActorTestAccount,
	sealed := false,
) -> common.DatabasePostDirectMessageRequest {
	request := common.DatabasePostDirectMessageRequest {
		senderId        = sender.userID,
		recipientId     = recipient.userID,
		clientMessageId = databaseTestClientMessageID(),
	}
	if sealed {
		request.envelope = bannedActorTestSeal(w, sender, recipient, request.clientMessageId)
		request.serverIdentityPublicKey = w.serverKey
		request.senderIdentityPublicKey = sender.publicKey
		request = serverTestSignedBy(request, sender.privateKey)
	} else {
		request.content = "a word"
		request.signature = DATABASE_TEST_SIGNATURE
	}
	return request
}

@(private = "file")
bannedActorTestPostDirect :: proc(
	conn: pg.Conn,
	w: ^BannedActorTestWorld,
	sender, recipient: BannedActorTestAccount,
	sealed := false,
) -> BannedActorTestMessage {
	request := bannedActorTestDirect(w, sender, recipient, sealed)
	response := bannedActorTestRun(conn, "a direct message", request)
	defer IPC__database_query_response_deinit(response)
	posted := response.result.(common.DatabasePostDirectMessageResult)
	assert(posted.outcome == .Stored, fmt.tprintf("expected it stored, got %v", posted.outcome))
	return {posted.storedMessage.id, request.clientMessageId}
}

// The chain that the next actor sends to kind.
@(private = "file")
bannedActorTestChain :: proc(kind: BannedActorTestKind) -> common.ChainID {
	return {0 = u8(kind) + 1}
}

// An envelope of the vault for one recipient, in the temp allocator. The statement reads of it only
// whom and which key the wrap names: the router checked the rest.
@(private = "file")
bannedActorTestEnvelope :: proc(
	w: ^BannedActorTestWorld,
	sender, recipient: BannedActorTestKind,
	chainID: common.ChainID,
	forwarderID := 0,
) -> common.DatabaseStoreRoomKeyEnvelopeRequest {
	CORE :: 40
	account := w.actors[recipient]
	storing := w.actors[sender]
	for actor in w.actors {
		if actor.userID == forwarderID {
			storing = actor
		}
	}
	envelope := make([]u8, CORE + common.ENVELOPE_V3_WRAP_SIZE, context.temp_allocator)
	serverTestWrapV3(envelope[CORE:], account.userID, account.keyID, 0)
	return {
		senderId = w.actors[sender].userID,
		roomId = w.vault,
		epoch = w.vaultVersion,
		chainId = chainID,
		envelope = envelope,
		coreLength = CORE,
		forwarderId = forwarderID,
		logHash = w.vaultHash,
		deviceKey = common.DevicePublicKeyBytes(w.actors[sender].publicKey),
		sessionDeviceKey = common.DevicePublicKeyBytes(storing.publicKey),
		signer = serverTestSigner(storing.privateKey),
	}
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
	keys := serverTestKeys()
	databaseTestPublishKeys(conn, account.userID, keys)
	account.encryption = keys.encryption.publicKey
	account.kem = keys.kemPublicKey
	account.keyID = keys.keyID
	return
}

// The vault's next log entry, signed by actor, in the temp allocator.
@(private = "file")
bannedActorTestLogEntry :: proc(
	w: ^BannedActorTestWorld,
	action: common.RoomLogAction,
	actor, target: BannedActorTestAccount,
) -> []u8 {
	entry := common.RoomLogDeviceEntry {
		base = {
			roomID            = w.vault,
			version           = w.vaultVersion + 1,
			prevHash          = w.vaultHash,
			action            = action,
			actorUserID       = actor.userID,
			actorIdentityKey  = actor.publicKey,
			targetUserID      = target.userID,
			targetIdentityKey = target.publicKey,
			createdAt         = 1_731_600_000,
		},
	}
	managers: [len(BannedActorTestKind)]common.RoomLogManager
	managerLists: [len(BannedActorTestKind)]common.DeviceListHash
	if action == .Create {
		for account, kind in w.actors {
			managers[int(kind)] = {account.userID, account.publicKey}
		}
		entry.settings = {
			access            = .MemberInvite,
			historyVisibility = .Full,
			creatorJoins      = true,
			managers          = managers[:],
		}
		entry.managerLists = managerLists[:]
	}
	assert(
		common.signRoomLogDeviceEntry(&entry, w.serverKey, actor.privateKey) == .None,
		"expected the test entry to sign",
	)
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	n, err := common.encodeRoomLogDeviceEntry(entry, buffer[:])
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
			deviceKey = common.DevicePublicKeyBytes(w.actors[.Admin].publicKey),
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
			historyVisibility = .Full,
			creatorJoins = true,
			encrypted = true,
		},
	)
	defer IPC__database_query_response_deinit(created)
	w.vault = created.result.(common.DatabaseRoomMutationResult).room.id
	bannedActorTestAppend(conn, &w, .Create, w.actors[.Admin])
	bannedActorTestAppend(conn, &w, .Add, w.actors[.Moderator])
	bannedActorTestAppend(conn, &w, .Add, w.actors[.Member])

	for account, kind in w.actors {
		stored := bannedActorTestRun(
			conn,
			"a room key",
			bannedActorTestEnvelope(
				&w,
				bannedActorTestNext(kind),
				kind,
				bannedActorTestChain(kind),
			),
		)
		defer IPC__database_query_response_deinit(stored)
		result := stored.result.(common.DatabaseStoreRoomKeyEnvelopeResult)
		assert(result.outcome == .Stored, fmt.tprintf("expected a room key, got %v", result))
		w.envelopes[kind] = result.stored.id
		w.directs[kind] = bannedActorTestPostDirect(conn, &w, account, w.regular)
		w.sealedDirects[kind] = bannedActorTestPostDirect(conn, &w, account, w.regular, true)
		w.answers[kind] = bannedActorTestPostDirect(conn, &w, w.regular, account)
	}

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

	reported: BannedActorTestMessage
	reported.id, reported.clientMessageID = bannedActorTestPost(conn, w.room, w.regular.userID)
	filed := bannedActorTestRun(
		conn,
		"a report",
		bannedActorTestReport(&w, .Member, .Room, w.room, reported),
	)
	defer IPC__database_query_response_deinit(filed)
	w.report = filed.result.(common.DatabaseReportMessageResult).reportId
	assert(w.report > 0, "expected the world's report filed")
	return
}

// reporter's report of a plaintext message, whose text and signature the server has itself.
@(private = "file")
bannedActorTestReport :: proc(
	w: ^BannedActorTestWorld,
	reporter: BannedActorTestKind,
	kind: common.MessageEditsKind,
	conversation: int,
	message: BannedActorTestMessage,
) -> common.DatabaseReportMessageRequest {
	return {
		reporterId = w.actors[reporter].userID,
		kind = kind,
		conversationId = conversation,
		messageId = message.id,
		originalClientMessageId = message.clientMessageID,
		clientMessageId = message.clientMessageID,
		serverIdentityPublicKey = w.serverKey,
	}
}

// Every request that acts for its account, from the actor of kind.
@(private = "file")
bannedActorTestRows :: proc(
	w: ^BannedActorTestWorld,
	kind: BannedActorTestKind,
) -> []BannedActorTestRow {
	ADMIN :: bit_set[BannedActorTestKind]{.Admin}
	ROLES :: bit_set[BannedActorTestKind]{.Admin, .Moderator}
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
		append(rows, BannedActorTestRow{what, kinds, request, reads, "", false})
	}
	// A request that asks for no permission, so that everyone's goes through.
	open :: proc(
		rows: ^[dynamic]BannedActorTestRow,
		what: string,
		refusal: string,
		request: common.DatabaseQueryRequest,
		reads := false,
		peer := false,
	) {
		append(rows, BannedActorTestRow{what, EVERYONE, request, reads, refusal, peer})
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
			deviceKey = common.DevicePublicKeyBytes(actor.publicKey),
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
	open(&rows, "report a room's message", "NotFound",
		bannedActorTestReport(w, kind, .Room, w.room, {w.regularMessage, w.regularID}),
		peer = true)
	open(&rows, "report a direct message", "NotFound",
		bannedActorTestReport(w, kind, .Direct, regular, w.answers[kind]), peer = true)
	add(&rows, "list the reports", ROLES,
		common.DatabaseListMessageReportsRequest{actorUserId = id}, true)
	add(&rows, "count the reports", ROLES,
		common.DatabaseListMessageReportsRequest{actorUserId = id, countOnly = true}, true)
	add(&rows, "close a report", ROLES,
		common.DatabaseCloseMessageReportRequest{actorUserId = id, reportId = w.report})
	open(&rows, "delete one's own message", "NotMember",
		Change{action = .DeleteRoom, actorUserId = id, roomId = w.room,
			messageId = w.messages[kind], originalClientMessageId = w.messageIDs[kind],
			signature = DATABASE_TEST_SIGNATURE})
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

	// Direct messages with regular.
	open(&rows, "send a direct message", "UnknownRecipient",
		bannedActorTestDirect(w, actor, w.regular), peer = true)
	open(&rows, "send a sealed direct message", "UnknownRecipient",
		bannedActorTestDirect(w, actor, w.regular, true), peer = true)
	open(&rows, "edit a direct message", "NotFound",
		Change{action = .EditDirect, actorUserId = id, peerUserId = regular,
			messageId = w.directs[kind].id,
			originalClientMessageId = w.directs[kind].clientMessageID,
			clientMessageId = databaseTestClientMessageID(), content = "edited",
			signature = DATABASE_TEST_SIGNATURE}, peer = true)
	editID := databaseTestClientMessageID()
	open(&rows, "edit a sealed direct message", "InvalidEnvelope",
		Change{action = .EditDirect, actorUserId = id, peerUserId = regular,
			messageId = w.sealedDirects[kind].id,
			originalClientMessageId = w.sealedDirects[kind].clientMessageID,
			clientMessageId = editID,
			sealed = bannedActorTestSeal(w, actor, w.regular, editID),
			serverIdentityPublicKey = w.serverKey, senderIdentityPublicKey = actor.publicKey,
			deviceKey = common.DevicePublicKeyBytes(actor.publicKey),
			signer = serverTestSigner(actor.privateKey)},
		peer = true)
	open(&rows, "read a direct message's edits", "NotFound",
		Change{action = .FetchDirectEdits, actorUserId = id, peerUserId = regular,
			messageId = w.directs[kind].id}, reads = true, peer = true)
	open(&rows, "delete a direct message", "NotFound",
		Change{action = .DeleteDirect, actorUserId = id, peerUserId = regular,
			messageId = w.directs[kind].id,
			originalClientMessageId = w.directs[kind].clientMessageID,
			signature = DATABASE_TEST_SIGNATURE}, peer = true)
	open(&rows, "begin an upload to an account", "UnknownRecipient",
		common.DatabaseAttachmentRequest{action = .Begin, userId = id, blobId = newBlob,
			recipientUserId = regular, size = 100, maxBytes = 1_000_000}, peer = true)
	open(&rows, "mark a conversation read", "allowed = false",
		common.DatabaseMarkReadRequest{userId = id, kind = .Direct, conversationId = regular,
			messageId = w.answers[kind].id}, peer = true)
	open(&rows, "mark a room read", "allowed = false",
		common.DatabaseMarkReadRequest{userId = id, kind = .Room, conversationId = w.room,
			messageId = w.regularMessage})

	// Keys.
	open(&rows, "publish an encryption key", "stored = false",
		common.DatabasePublishEncryptionKeyRequest{
			deviceKey = common.DevicePublicKeyBytes(actor.publicKey),
			bundle = {userId = id, identityPublicKey = actor.publicKey,
				createdAt = 1_800_000_000,
				kemAlgorithm = .MLKEM768, bundleVersion = common.KEY_BUNDLE_VERSION_DEVICE}})
	next := bannedActorTestNext(kind)
	open(&rows, "send a room key", "NotMember",
		bannedActorTestEnvelope(w, kind, next, {0 = 0xff}))
	open(&rows, "pass on a room key", "NotMember",
		bannedActorTestEnvelope(w, next, bannedActorTestNext(next), bannedActorTestChain(kind),
			forwarderID = id))
	open(&rows, "reject a room key", "rejected = false",
		common.DatabaseRejectRoomKeyEnvelopeRequest{userId = id, envelopeId = w.envelopes[kind],
			reader = {deviceKey = common.DevicePublicKeyBytes(actor.publicKey)}})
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
	ban :: proc(conn: pg.Conn, userID: int) {
		databaseHierarchyTestExec(
			conn,
			fmt.tprintf("UPDATE users SET banned_at = now() WHERE id = %d", userID),
		)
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
			if row.peer {
				ban(conn, w.regular.userID)
				answered, changedBeside := run(conn, row)
				assert(
					changedBeside == changed && (!row.reads || answered == permitted),
					fmt.tprintf("%s: with the other side banned: %s", what, answered),
				)
				databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT banned_row")
			}
			ban(conn, actor.userID)
			refused, changedAfter := run(conn, row)
			assert(!changedAfter, fmt.tprintf("%s: a banned account's: %s", what, refused))
			assert(
				!allowed || refused != permitted,
				fmt.tprintf("%s: a banned account was answered: %s", what, refused),
			)
			assert(
				strings.contains(refused, row.refusal),
				fmt.tprintf("%s: expected %s, got %s", what, row.refusal, refused),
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
